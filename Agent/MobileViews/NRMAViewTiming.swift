//
//  NRMAViewTiming.swift
//  NewRelicAgent
//
//  MobileViewTiming: timings knowable only after a view appears, such as Time to Full Display
//  (loadTimeMs is fixed at viewDidAppear, so a spinner at 80ms and content at 900ms reports 80ms).
//  Like browser PageViewTiming: one event per timing, sent once known. viewInstanceId joins it to
//  its MobileView visit; previousView makes it queryable by route.
//
//  This type owns admission (what may be recorded, how often); MobileViewEmitter.swift owns the
//  schema. Objective-C reaches it through NRMAMobileViews.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

@_implementationOnly import NewRelicPrivate
import Foundation

/// Copy of NRMAViewContext's current-view state, taken under its non-recursive lock and emitted
/// after release: emitting under the lock risks priority inversion and lock-order deadlock against
/// the harvester.
internal struct NRMAViewTimingSnapshot {
    var viewName: String?
    var viewInstanceId: String?
    var previousView: String?

    /// Zero point for marks when `loadStartTime` is nil.
    var appearTime: CFAbsoluteTime

    /// Construction start: the preferred zero point for marks and the only one for
    /// timeToInitialDisplay. Nil when not vouched for (nothing was built, or the agent started
    /// mid-construction).
    var loadStartTime: CFAbsoluteTime?

    /// When false, `appearTime` is meaningless.
    var hasCurrentView: Bool
}

internal final class NRMAViewTiming {

    static let shared = NRMAViewTiming()

    /// Agent-owned: construction start → visible. Reserved so the series stays comparable across apps.
    private static let initialDisplayName = "timeToInitialDisplay"

    /// Customer timings per view instance (agent-owned are exempt). The default buffer holds 1000
    /// events, so markViewTiming: in cellForRowAtIndexPath: would otherwise evict real events.
    static let maxPerViewInstance = 16

    /// Bounds attribute cardinality.
    static let maxNameLength = 128

    /// 10 minutes. Catches oversized units (e.g. microseconds passed as milliseconds); seconds passed as
    /// milliseconds come out too small to catch.
    static let maxMilliseconds: Double = 10 * 60 * 1000

    // Cap bucket for timings with no view current. Never evicted; emptied only at session start.
    private static let unattributedBucket = "__nrma_unattributed__"

    // Caps view-instance buckets, which would otherwise grow for the process lifetime. Oldest-inserted
    // are evicted: their views are long gone, so re-admitting them to the cap costs nothing.
    private static let maxTrackedBuckets = 64

    private let lock = NRMAUnfairLock()          // guards the three below
    private var buckets: [String: Int] = [:]
    private var bucketOrder: [String] = []        // insertion order, for eviction
    private var warnedAboutCap = false

    /// For tests, so cap state cannot leak between cases. Production uses `shared`.
    init() {}

    // MARK: - Gate

    // Either MobileViews flag: a timing with no view tracking is not useful. Same condition that gates
    // referrer attributes on breadcrumbs.
    private var isEnabled: Bool { NRMobileViewEmitter.isViewTrackingEnabled }

    // MARK: - Public API entry points

    /// Records `name` from the current view's construction start (timeToInitialDisplay's origin, so
    /// `name - timeToInitialDisplay` is valid) to now, else from its appear time. The origin used is not
    /// stamped; the MobileView with the same `viewInstanceId` has `loadTimeMs` exactly when it was the
    /// construction start, `loadTimeUnavailableReason` otherwise.
    ///
    /// False when tracking is disabled, no view is current, or validation or the cap rejects it.
    @discardableResult
    func markTiming(named name: String) -> Bool {
        guard isEnabled else { return false }

        let snapshot = NRMAViewContext.shared.snapshotForTiming()
        let now = NRMAViewContext.monotonicNow()

        // No zero point. A duration from an unknown start would look like real data in aggregates.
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

    /// Records a caller-supplied duration. With no view current the row has no view identity.
    @discardableResult
    func recordTiming(named name: String, milliseconds: Double) -> Bool {
        guard isEnabled else { return false }

        return emitTiming(named: name,
                          milliseconds: milliseconds,
                          snapshot: NRMAViewContext.shared.snapshotForTiming(),
                          agentOwned: false)
    }

    // MARK: - Agent-owned emission

    /// Emits `timeToInitialDisplay` (construction start → appear) for the view that just became current.
    /// Takes no duration: reading both origins from the view context, as marks do, keeps
    /// `timeToFullDisplay - timeToInitialDisplay` from changing sign.
    ///
    /// No-op without a current view or a vouched construction start. Exempt from the reserved-name check
    /// and the cap, so the baseline is never the row dropped.
    func recordInitialDisplayForCurrentView() {
        guard isEnabled else { return }

        let snapshot = NRMAViewContext.shared.snapshotForTiming()
        guard snapshot.hasCurrentView, snapshot.viewName?.isEmpty == false else { return }

        // Nil when the screen resurfaced unrebuilt, the agent started mid-construction, or a manual
        // view had no beginViewLoad. A placeholder would count in every percentile.
        guard let loadStart = snapshot.loadStartTime else { return }

        emitTiming(named: Self.initialDisplayName,
                   milliseconds: NRMAViewContext.millisecondsBetween(loadStart, and: snapshot.appearTime),
                   snapshot: snapshot,
                   agentOwned: true)
    }

    // MARK: - Session lifecycle

    /// Called at session start.
    func resetUnattributedCapForNewSession() {
        lock.withLock { _ = buckets.removeValue(forKey: Self.unattributedBucket) }
    }

    // MARK: - Emission

    @discardableResult
    private func emitTiming(named name: String, milliseconds: Double, snapshot: NRMAViewTimingSnapshot,
                            agentOwned: Bool) -> Bool {
        guard let attributes = attributes(forTimingNamed: name, milliseconds: milliseconds,
                                          snapshot: snapshot, agentOwned: agentOwned) else { return false }
        return NRMobileViewEmitter.emitTiming(attributes)
    }

    // MARK: - Decision layer

    /// The duration a mark against `snapshot` reports at `now`. Separate so tests can check that a mark
    /// encloses the baseline without an agent or harvester.
    func milliseconds(forMarkAgainst snapshot: NRMAViewTimingSnapshot, at now: CFAbsoluteTime) -> Double {
        NRMAViewContext.millisecondsBetween(snapshot.loadStartTime ?? snapshot.appearTime, and: now)
    }

    /// The admission gate: the attributes to emit, or nil to drop. Testable without an agent or
    /// harvester. A non-nil result counts against the cap.
    func attributes(forTimingNamed name: String, milliseconds: Double, snapshot: NRMAViewTimingSnapshot,
                    agentOwned: Bool) -> [String: Any]? {
        guard isValidName(name, agentOwned: agentOwned),
              isValidDuration(milliseconds, name: name) else { return nil }

        if !agentOwned && !admitTiming(for: snapshot) { return nil }

        return ViewTimingRecord(timingName: name,
                                durationMs: milliseconds,
                                viewName: snapshot.viewName,
                                viewInstanceId: snapshot.viewInstanceId,
                                previousView: snapshot.previousView).attributes()
    }

    // MARK: - Validation

    private func isValidName(_ name: String, agentOwned: Bool) -> Bool {
        // UTF-16, as the Objective-C API measures it.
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
        // NaN passes range checks (all comparisons are false) and poisons every NRDB average/percentile.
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
                                + "Durations are milliseconds, not microseconds.")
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

        // Outside the lock: NRLogger may take locks, and this one is non-recursive.
        if shouldWarn {
            NRLOG_AGENT_WARNING("View timing dropped: more than \(Self.maxPerViewInstance) timings recorded for a "
                                + "single view. Later timings for this view are ignored. Are you calling "
                                + "markViewTiming: from a cell or a loop?")
        }
        return admitted
    }
}
