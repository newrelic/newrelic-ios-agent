//
//  NRMAViewTiming.swift
//  NewRelicAgent
//
//  MobileViewTiming: timings that are only knowable *after* a view has appeared.
//
//  The MobileView event carries loadTimeMs, but loadTimeMs is fixed at viewDidAppear — so a screen
//  that renders a spinner in 80ms and real content in 900ms reports 80ms. Time to Full Display and
//  Time to Interactive cannot ride that event at all, because they are not known when its visit
//  starts. This type streams them as separate "MobileViewTiming" events instead, modelled on
//  browser's PageViewTiming: one event per timing, sent as soon as its value is known.
//
//  Each event carries viewInstanceId, which joins it back to the specific MobileView *visit* that
//  produced it, and previousView, which makes timings queryable by route rather than only by
//  destination screen.
//
//  This type owns admission policy -- what is allowed to be recorded, and how often. The event's
//  attribute names live in MobileViewEmitter.swift, which owns the MobileViewTiming schema.
//
//  Objective-C reaches this through NRMAMobileViews.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

@_implementationOnly import NewRelicPrivate
import Foundation

/// Immutable copy of the current-view state.
///
/// NRMAViewContext guards its state with a non-recursive lock, and emitting an event while holding
/// that lock risks both priority inversion and lock-order deadlock against the harvester. So the flow
/// is always: take the lock, copy into one of these, release the lock, then emit.
internal struct NRMAViewTimingSnapshot {
    var viewName: String?
    var viewInstanceId: String?
    var previousView: String?

    /// When the current view became visible. The fallback zero point for `markTiming(named:)`, used
    /// only when no construction start is available.
    var appearTime: CFAbsoluteTime

    /// When the runtime began building the current view: the preferred zero point for
    /// `markTiming(named:)` and the only origin timeToInitialDisplay can be measured from. Nil when the
    /// producer could not vouch for a construction start — nothing was built, or the agent started
    /// mid-construction.
    var loadStartTime: CFAbsoluteTime?

    /// False when no view is current, in which case `appearTime` is meaningless.
    var hasCurrentView: Bool
}

internal final class NRMAViewTiming {

    static let shared = NRMAViewTiming()

    /// The agent-owned timing: construction start → the moment the screen became visible. Reserved:
    /// the public API rejects it so the out-of-the-box series stays comparable across apps.
    static let initialDisplayName = "timeToInitialDisplay"

    /// Maximum *customer* timings recorded per view instance. The default event buffer holds 1000
    /// events, so an unguarded markViewTiming: inside cellForRowAtIndexPath: would evict the
    /// customer's own real events. Agent-owned timings do not count against this.
    static let maxPerViewInstance = 16

    /// Longest accepted timing name, to bound attribute cardinality.
    static let maxNameLength = 128

    /// Largest accepted duration (10 minutes). Catches the seconds-passed-where-milliseconds-expected
    /// mistake instead of recording it as a ten-hour view load.
    static let maxMilliseconds: Double = 10 * 60 * 1000

    // Cap bucket for timings recorded with no view current. A view instance's bucket stops mattering
    // when the view goes away; this one never does, so `resetUnattributedCapForNewSession()` empties
    // it at each session start. Nothing else does: it is exempt from eviction below.
    private static let unattributedBucket = "__nrma_unattributed__"

    // Upper bound on tracked view-instance buckets. Every visited view instance would otherwise be
    // remembered for the life of the process. Oldest-inserted buckets are evicted first: they belong to
    // views the user has long since left, so re-admitting them to the cap costs nothing real.
    private static let maxTrackedBuckets = 64

    private let lock = NRMAUnfairLock()          // guards the three below
    private var buckets: [String: Int] = [:]
    private var bucketOrder: [String] = []        // insertion order, for eviction
    private var warnedAboutCap = false

    /// A fresh instance with its own cap state. Used by tests so cap counters cannot leak between
    /// cases; production code uses `shared`.
    init() {}

    // MARK: - Gate

    // Timing rides the MobileViews flags rather than introducing a flag of its own: a timing with no
    // view to attach to is not useful, and this is the same condition recordBreadcrumb: uses to decide
    // whether to stamp referrer attributes.
    private var isEnabled: Bool { NRMobileViewEmitter.isViewTrackingEnabled }

    // MARK: - Public API entry points

    /// Records `name` measured from the current view's construction start to now — the same origin
    /// timeToInitialDisplay uses, so the resulting row encloses the baseline rather than sitting beside
    /// it and `name - timeToInitialDisplay` is a valid interval.
    ///
    /// Falls back to the appear time when the producer could not vouch for a construction start. Which
    /// of the two a row used is not stamped on the timing event; it is recoverable from the
    /// `MobileView` event for the same `viewInstanceId`, which carries `loadTimeMs` exactly when a
    /// construction start was vouched for and `loadTimeUnavailableReason` when it was not.
    ///
    /// Returns false when view tracking is disabled, when no view is current (no zero point exists at
    /// all), or when the timing fails validation or the per-view cap.
    @discardableResult
    func markTiming(named name: String) -> Bool {
        guard isEnabled else { return false }

        let snapshot = NRMAViewContext.shared.snapshotForTiming()
        let now = NRMAViewContext.monotonicNow()

        // No current view means no zero point. Emitting a duration measured from an unknown start is
        // worse than emitting nothing, because it looks like real data in an aggregate.
        guard snapshot.hasCurrentView else {
            NRLOG_AGENT_WARNING("markViewTiming:\"\(name)\" ignored: no view is currently being tracked. "
                                + "Use recordViewTiming:milliseconds: to supply the duration yourself.")
            return false
        }

        return emitTiming(named: name,
                          milliseconds: milliseconds(forMarkAgainst: snapshot, at: now),
                          snapshot: snapshot,
                          agentOwned: false)
    }

    /// Records `name` with a caller-supplied duration. Unlike `markTiming(named:)`, this succeeds with
    /// no view current — the row simply lands without view identity.
    @discardableResult
    func recordTiming(named name: String, milliseconds: Double) -> Bool {
        guard isEnabled else { return false }

        return emitTiming(named: name,
                          milliseconds: milliseconds,
                          snapshot: NRMAViewContext.shared.snapshotForTiming(),
                          agentOwned: false)
    }

    // MARK: - Agent-owned emission

    /// Emits the out-of-the-box `timeToInitialDisplay` row for the view that just became current:
    /// construction start → appear, both read from the shared view context.
    ///
    /// Deliberately takes no duration. An earlier form accepted the `loadTimeMs` the producer had
    /// already computed, which meant the baseline and customer marks derived from two separate code
    /// paths that agreed only by convention — and they drifted, onto origins that made the headline
    /// `timeToFullDisplay - timeToInitialDisplay` subtraction change sign. Reading both origins from the
    /// one place they are stored makes that drift unrepresentable.
    ///
    /// No-ops unless a view is current and its producer vouched for a construction start, so the caller
    /// does not have to repeat that test. Exempt from the reserved-name check and from the customer cap:
    /// the baseline must never be the row that gets dropped.
    func recordInitialDisplayForCurrentView() {
        guard isEnabled else { return }

        let snapshot = NRMAViewContext.shared.snapshotForTiming()
        guard snapshot.hasCurrentView, snapshot.viewName?.isEmpty == false else { return }

        // No vouched construction start means there is nothing to time: the screen resurfaced without
        // being rebuilt, the agent started mid-construction, or this is a manual view whose customer
        // never called beginViewLoad. A placeholder here would be a real value in every percentile, so
        // the row is simply absent.
        guard let loadStart = snapshot.loadStartTime else { return }

        emitTiming(named: Self.initialDisplayName,
                   milliseconds: NRMAViewContext.millisecondsBetween(loadStart, and: snapshot.appearTime),
                   snapshot: snapshot,
                   agentOwned: true)
    }

    // MARK: - Session lifecycle

    /// Empties the cap bucket shared by timings recorded with no view current. Called at session start,
    /// the only point that bucket reopens.
    func resetUnattributedCapForNewSession() {
        lock.withLock { _ = buckets.removeValue(forKey: Self.unattributedBucket) }
    }

    // MARK: - Emission

    @discardableResult
    private func emitTiming(named name: String, milliseconds: Double, snapshot: NRMAViewTimingSnapshot,
                            agentOwned: Bool) -> Bool {
        // `attributes(forTimingNamed:...)` is the admission gate: it validates the name and duration,
        // applies the per-view-instance cap, and returns nil to mean "do not record". The attributes it
        // hands back are the timing record's own, so there is exactly one definition of this event's
        // shape.
        guard let attributes = attributes(forTimingNamed: name, milliseconds: milliseconds,
                                          snapshot: snapshot, agentOwned: agentOwned) else { return false }
        return NRMobileViewEmitter.emitTiming(attributes)
    }

    // MARK: - Decision layer

    /// The duration a mark against `snapshot` reports if taken at `now`.
    ///
    /// Exposed for the same reason `attributes(forTimingNamed:...)` is: the property that matters —
    /// that a mark *encloses* the baseline rather than sitting beside it, so subtracting them yields the
    /// interval the screen looked finished but was not — is arithmetic, and asserting it should not
    /// require a running agent or a harvester.
    func milliseconds(forMarkAgainst snapshot: NRMAViewTimingSnapshot, at now: CFAbsoluteTime) -> Double {
        // Construction start when the producer vouched for one, so this row shares its origin with
        // timeToInitialDisplay and encloses it -- that is what makes subtracting the two meaningful.
        // Otherwise the appear time, which is the only origin available for that view.
        //
        // Which one was used is not stamped here. It is recoverable from the MobileView event for this
        // viewInstanceId: loadTimeMs is present exactly when a construction start was vouched for.
        NRMAViewContext.millisecondsBetween(snapshot.loadStartTime ?? snapshot.appearTime, and: now)
    }

    /// Validates and caps a timing, returning the attributes to emit, or nil if it must be dropped.
    /// Separated from emission so it is testable without an agent or harvester. Counts a non-nil result
    /// against the cap, so calling this is not free of side effects.
    func attributes(forTimingNamed name: String, milliseconds: Double, snapshot: NRMAViewTimingSnapshot,
                    agentOwned: Bool) -> [String: Any]? {
        guard isValidName(name, agentOwned: agentOwned),
              isValidDuration(milliseconds, name: name) else { return nil }

        // Agent-owned rows bypass the cap: a customer marking in a loop must not be able to suppress
        // the out-of-the-box baseline.
        if !agentOwned && !admitTiming(for: snapshot) { return nil }

        return ViewTimingRecord(timingName: name,
                                durationMs: milliseconds,
                                viewName: snapshot.viewName,
                                viewInstanceId: snapshot.viewInstanceId,
                                previousView: snapshot.previousView).attributes()
    }

    // MARK: - Validation

    private func isValidName(_ name: String, agentOwned: Bool) -> Bool {
        // UTF-16 length, as the Objective-C API this backs has always measured it.
        let length = name.utf16.count
        if length == 0 {
            NRLOG_AGENT_WARNING("View timing ignored: name must not be empty.")
            return false
        }
        if length > Self.maxNameLength {
            NRLOG_AGENT_WARNING("View timing \"\(name)\" ignored: name exceeds \(Self.maxNameLength) characters.")
            return false
        }
        if !agentOwned && name == Self.initialDisplayName {
            NRLOG_AGENT_WARNING("View timing \"\(name)\" ignored: that name is recorded by the agent and is "
                                + "reserved. Choose another name.")
            return false
        }
        return true
    }

    private func isValidDuration(_ milliseconds: Double, name: String) -> Bool {
        // Finite first: a NaN reaching NRDB silently poisons every average() and percentile() computed
        // over this event type, and comparisons against NaN are all false so a range check alone would
        // let it through.
        guard milliseconds.isFinite else {
            NRLOG_AGENT_WARNING("View timing \"\(name)\" ignored: duration is not a finite number.")
            return false
        }
        if milliseconds < 0 {
            NRLOG_AGENT_WARNING("View timing \"\(name)\" ignored: duration \(String(format: "%.1f", milliseconds)) is negative.")
            return false
        }
        if milliseconds > Self.maxMilliseconds {
            NRLOG_AGENT_WARNING("View timing \"\(name)\" ignored: duration \(String(format: "%.1f", milliseconds))ms "
                                + "exceeds the \(String(format: "%.0f", Self.maxMilliseconds))ms limit. "
                                + "Durations are milliseconds, not seconds.")
            return false
        }
        return true
    }

    // MARK: - Capping

    /// Returns whether this timing is within its bucket's cap, counting it if so.
    private func admitTiming(for snapshot: NRMAViewTimingSnapshot) -> Bool {
        let viewInstanceId = snapshot.viewInstanceId ?? ""
        let isUnattributed = viewInstanceId.isEmpty
        let key = isUnattributed ? Self.unattributedBucket : viewInstanceId

        let (admitted, shouldWarn): (Bool, Bool) = lock.withLock {
            if buckets[key] == nil {
                buckets[key] = 0
                if !isUnattributed {
                    bucketOrder.append(key)
                    // Evict oldest-inserted buckets so a long session cannot accumulate one per visited
                    // view.
                    while bucketOrder.count > Self.maxTrackedBuckets {
                        buckets.removeValue(forKey: bucketOrder.removeFirst())
                    }
                }
            }

            let count = buckets[key] ?? 0
            if count < Self.maxPerViewInstance {
                buckets[key] = count + 1
                return (true, false)
            }
            if !warnedAboutCap {
                warnedAboutCap = true
                return (false, true)
            }
            return (false, false)
        }

        // Logged outside the lock: NRLogger can take locks of its own, and this one is non-recursive.
        if shouldWarn {
            NRLOG_AGENT_WARNING("View timing dropped: more than \(Self.maxPerViewInstance) timings recorded for a "
                                + "single view. Later timings for this view are ignored. Are you calling "
                                + "markViewTiming: from a cell or a loop?")
        }
        return admitted
    }
}
