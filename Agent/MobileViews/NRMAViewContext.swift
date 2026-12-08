//
//  NRMAViewContext.swift
//  NewRelicAgent
//
//  Thread-safe source of truth for the currently-visible view and the one before it (the
//  "referrer"). All view producers funnel their transitions through here so breadcrumbs and
//  MobileView events can be stamped with a consistent currentView / previousView, regardless
//  of which producer is active. Each producer emits exactly one MobileView event per visit, when
//  the view goes away, and captures the referrer it reads here at appear time -- by emit time the
//  current view is whatever replaced it:
//
//    - Automatic UIViewController swizzling  (NRMAMobileViewTracker, gated by AutomaticViews)
//    - Automatic SwiftUI .NRMobileView       (NRViewModifier, gated by AutomaticViews)
//    - Manual +[NewRelic setCurrentView:]    (gated by ManualViews)
//
//  Objective-C reaches this through NRMAMobileViews.
//
//  Copyright © 2024 New Relic. All rights reserved.
//

@_implementationOnly import NewRelicPrivate
import Foundation
import os

/// Why an automatically tracked view went away. See `NRMAViewContext.viewDidDisappearNamed(_:instanceId:departure:)`.
internal enum NRMAViewDeparture {
    case unknown
    case covered
    case leaving
    /// The app went to the background with this view on screen. Its visit is over, but nothing
    /// replaced it: whatever was current stays current, so events recorded in the background, and a
    /// crash there, still name the screen the user left the app on.
    case background
}

internal class NRMAViewContext {

    static let shared = NRMAViewContext()

    // Referrer attribute keys. These are this type's own: they are what `referrerAttributes()` and
    // `previousViewAttributes()` hand to breadcrumbs, requests and the MobileView producers. The
    // MobileView event's own attribute names live in MobileViewEmitter.swift, which owns that schema.
    static let previousViewKey   = NRViewAttribute.previousView
    static let previousViewIdKey = NRViewAttribute.previousViewInstanceId
    static let currentViewKey    = "currentView"
    static let currentViewIdKey  = "currentViewInstanceId"

    // The crash-decoration file holds the referrer keys above at its top level, and the visits open at
    // the last write under this key: one dictionary per visit, its event attributes and appear time.
    private static let persistedOpenVisitsKey       = "openVisits"
    private static let persistedVisitEventKey       = "event"
    private static let persistedVisitAppearEpochKey = "appearEpochMs"

    // Upper bound on the visible-view stack. A producer can miss a disappearance (a view deallocated
    // without SwiftUI calling onDisappear, or the agent starting mid-session), and an unbounded stack
    // would then grow for the life of the session and resurface long-dead screens. Oldest entries are
    // discarded first; they are the least likely to be what the user is looking at.
    private static let maxVisibleViews = 32

    /// One view believed to be on screen. Held oldest-first, so the last element is the topmost.
    private final class VisibleView {
        let name: String
        let instanceId: String
        let platform: String?
        var appearTime: CFAbsoluteTime
        /// The event this visit would send if it ended now, without timeVisibleMs (`noteOpenVisit`).
        var openVisitEvent: [String: Any]?
        /// When the visit opened, in epoch milliseconds. Not `appearTime`, which a resurface moves.
        var appearEpochMs: Double = 0

        init(name: String, instanceId: String, platform: String?, appearTime: CFAbsoluteTime) {
            self.name = name
            self.instanceId = instanceId
            self.platform = platform
            self.appearTime = appearTime
        }
    }

    private enum Source {
        case none
        case automatic
        case manual
    }

    // Guards every stored property below. Non-recursive, and never held while an event is recorded or
    // the referrer file is written.
    private let lock = NRMAUnfairLock()

    private var currentViewName: String?
    private var currentViewInstanceId: String?
    private var currentViewAppearTime: CFAbsoluteTime = 0
    private var currentViewSource: Source = .none

    // Whether the current view's visit is still in progress. Backgrounding ends the visit but leaves
    // the view current -- it is still the screen the user is on, and what background events and a
    // crash must name -- so "which view is current" and "is its visit open" are tracked apart. A
    // closed visit is never reported again and takes no timing marks.
    private var currentVisitOpen = false

    // The instant the runtime began building the current view, or nil when the producer could not
    // vouch for one. Held next to the appear time because the two together are the timing origins
    // every MobileViewTiming row on this view resolves against -- keeping them in one place under one
    // lock is what stops the baseline and customer marks from drifting onto different axes.
    private var currentViewLoadStartTime: CFAbsoluteTime?

    // Pending construction start declared by `beginManualViewLoad()`, consumed by the next
    // `setCurrentManualView(_:viewClass:uiFramework:attributes:)`.
    private var pendingManualLoadStart: CFAbsoluteTime?

    private var previousViewName: String?
    private var previousViewInstanceId: String?

    // What the customer passed to `setCurrentManualView` for the *current* manual view. Held here
    // because they belong on that view's MobileView event, and that event is not emitted until the
    // view is closed out -- by the next setCurrentView: or by a background flush. Nil while an
    // automatic view is current; its producer reports its own.
    private var currentViewClass: String?
    private var currentUIFramework: String?
    private var currentViewCustomAttributes: [String: Any]?

    // The open manual visit's event without timeVisibleMs, and when it opened in epoch milliseconds:
    // what a crash before the visit closes reports for it on next launch.
    private var manualOpenVisitEvent: [String: Any]?
    private var manualAppearEpochMs: Double = 0

    // Views the automatic producers have reported as appeared and not yet as disappeared, oldest
    // first. Only used to decide whether a disappearance uncovered something; `currentViewName`
    // above remains the source of truth for referrer stamping.
    private var visibleViews: [VisibleView] = []

    // Bumped by every real transition, automatic or manual. A deferred resurface (see
    // `viewDidDisappearNamed(_:instanceId:departure:)`) runs only if this has not moved since the
    // departure, which is how "no real appearance arrived first" is decided.
    private var transitionGeneration: UInt = 0

    /// A fresh context. Production code uses `shared`; tests make their own so state cannot leak.
    init() {}

    /// Returns this context to the state `init()` leaves it in. Tests only: the automatic producers
    /// report to `shared`, which several suites drive, so it is reset between cases rather than
    /// replaced. Bumps the transition generation so a resurface still queued from a previous case does
    /// nothing.
    func resetForTesting() {
        lock.withLock {
            currentViewName = nil
            currentViewInstanceId = nil
            currentViewAppearTime = 0
            currentViewSource = .none
            currentVisitOpen = false
            currentViewLoadStartTime = nil
            pendingManualLoadStart = nil
            previousViewName = nil
            previousViewInstanceId = nil
            currentViewClass = nil
            currentUIFramework = nil
            currentViewCustomAttributes = nil
            manualOpenVisitEvent = nil
            manualAppearEpochMs = 0
            visibleViews = []
            transitionGeneration &+= 1
        }
    }

    /// How many views the automatic producers have reported as on screen. Tests only.
    var visibleViewCountForTesting: Int {
        lock.withLock { visibleViews.count }
    }

    // MARK: - Clock

    /// Replaces the clock. Tests only.
    static var clockOverride: (() -> CFAbsoluteTime)?

    /// The clock every view timestamp must come from: monotonic seconds, unaffected by NTP steps or a
    /// user changing the device clock.
    ///
    /// Wall clock (`CFAbsoluteTimeGetCurrent`, `Date()`) is not acceptable for these measurements. A
    /// backwards adjustment mid-load yields a negative interval, and because `millisecondsBetween`
    /// floors at 0 that surfaces as a *0 ms* load -- a fabricated perfect score, indistinguishable from
    /// a real one and silently dragging every percentile computed over the baseline.
    ///
    /// The values are only meaningful as differences within one process: the epoch is process-relative
    /// and resets across launches. Nothing persists them (only view names and instance ids are written
    /// through to disk), so that is safe.
    ///
    /// Sleep is excluded, which is what the measurements want -- a screen that was visible when the
    /// device slept should not report the sleep as time on screen.
    static func monotonicNow() -> CFAbsoluteTime {
        if let clockOverride = clockOverride { return clockOverride() }
        // CLOCK_UPTIME_RAW: monotonic, not adjusted by NTP or by the user changing the clock, and does
        // not advance while the device is asleep. Nanoseconds since an arbitrary process-relative
        // epoch, scaled to seconds.
        return CFAbsoluteTime(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / CFAbsoluteTime(NSEC_PER_SEC)
    }

    /// Single seconds → milliseconds conversion, floored at 0. All view timing (loadTimeMs,
    /// timeVisibleMs) runs through here so the unit cannot drift between producers. Both arguments
    /// must come from `monotonicNow()`; mixing a wall-clock value in is what the flooring would hide.
    static func millisecondsBetween(_ start: CFAbsoluteTime, and end: CFAbsoluteTime) -> Double {
        let ms = (end - start) * 1000.0
        return ms > 0 ? ms : 0
    }

    /// A monotonic instant as epoch milliseconds, for state that outlives the process. The monotonic
    /// clock stops while the device sleeps, which it never does with the app in the foreground, so over
    /// an open visit the two clocks agree.
    private static func epochMs(forMonotonic monotonic: CFAbsoluteTime) -> Double {
        let nowEpochMs = Date().timeIntervalSince1970 * 1000.0
        return nowEpochMs - millisecondsBetween(monotonic, and: monotonicNow())
    }

    /// A construction start further back than the longest accepted timing is not vouched for. The view
    /// was built long before it was shown -- a preloaded tab -- so its baseline would be rejected and so
    /// would every mark measured from that start. Unvouched, marks measure from appear instead.
    private static func isVouchedLoadStart(_ loadStart: CFAbsoluteTime, appear: CFAbsoluteTime) -> Bool {
        millisecondsBetween(loadStart, and: appear) <= NRMAViewTiming.maxMilliseconds
    }

    /// Only strings and numbers can go in the plist, and one value of any other type would fail the
    /// whole write: the referrer with it.
    private static func plistSafe(_ attributes: [String: Any]) -> [String: Any] {
        attributes.filter { $0.value is String || $0.value is NSNumber }
    }

    // MARK: - Automatic producers (UIKit swizzle / SwiftUI modifier)

    /// Records that an automatically-tracked view `name` (uniquely identified by `instanceId`, first
    /// visible at `appearTime`) is now the current view. The previously-current view becomes the
    /// previous view — the referrer for the new view and for breadcrumbs recorded while it is visible.
    ///
    /// `platform` records which producer saw the appearance.
    ///
    /// `loadStartTime` is the instant the runtime began building this screen: the shared origin for
    /// *both* the agent's `timeToInitialDisplay` baseline and every customer `markViewTiming:` on this
    /// view. Anchoring them together is what makes `timeToFullDisplay - timeToInitialDisplay` a valid
    /// subtraction: the two series measure from one instant, so the difference is the interval during
    /// which the screen looked finished but was not. Anchoring marks at `appearTime` instead makes them
    /// *adjacent* to the baseline rather than enclosing it, and the subtraction changes sign depending
    /// on the screen.
    ///
    /// Pass nil when the producer cannot vouch for a construction start -- nothing was built (a
    /// re-appearance, a tab selection), or the agent started mid-construction. A start more than
    /// `NRMAViewTiming.maxMilliseconds` before `appearTime` is treated as nil. Then no baseline row is
    /// emitted and marks fall back to `appearTime` -- which also means such a view has no baseline for a
    /// mark to be wrongly subtracted from. Whether a given visit had a construction start is
    /// recoverable from its `MobileView` event, which carries `loadTimeMs` exactly when one was vouched
    /// for.
    ///
    /// Timestamps are monotonic seconds from `monotonicNow()`.
    func transition(toView name: String,
                    instanceId: String,
                    appearTime: CFAbsoluteTime,
                    loadStartTime: CFAbsoluteTime? = nil,
                    platform: String? = nil) {
        guard !name.isEmpty else { return }

        // A manual view this screen replaces has ended its visit, so it is reported here. Before, only
        // the next setCurrentView: (or a background flush that still found it current) did that; an
        // automatic screen overwrote it silently -- the visit was never reported, yet this screen
        // still named it as its previousView, under an id no event carried.
        struct ClosedManualVisit {
            let name: String
            let instanceId: String?
            let appear: CFAbsoluteTime
            let referrer: String?
            let referrerId: String?
            let viewClass: String?
            let uiFramework: String?
            let custom: [String: Any]?
        }

        let closed: ClosedManualVisit? = lock.withLock {
            var closed: ClosedManualVisit?
            if currentViewSource == .manual, let manualName = currentViewName, !manualName.isEmpty,
               currentVisitOpen {
                closed = ClosedManualVisit(name: manualName,
                                           instanceId: currentViewInstanceId,
                                           appear: currentViewAppearTime,
                                           referrer: previousViewName,
                                           referrerId: previousViewInstanceId,
                                           viewClass: currentViewClass,
                                           uiFramework: currentUIFramework,
                                           custom: currentViewCustomAttributes)
            }

            // A view replacing itself (a new instance of the same screen, as SwiftUI produces on a
            // tab switch) keeps the referrer it already had. Shifting it here would make the screen
            // its own previousView, which reads as a navigation from a screen to itself.
            if currentViewName != name {
                previousViewName       = currentViewName
                previousViewInstanceId = currentViewInstanceId
            }
            currentViewName       = name
            currentViewInstanceId = instanceId
            currentViewAppearTime = appearTime
            // Assigned unconditionally: a transition with no vouched load start must *clear* any start
            // left by the previous view, or marks on this screen would silently measure from the
            // previous one.
            if let loadStartTime = loadStartTime,
               Self.isVouchedLoadStart(loadStartTime, appear: appearTime) {
                currentViewLoadStartTime = loadStartTime
            } else {
                currentViewLoadStartTime = nil
            }
            currentViewSource = .automatic
            currentVisitOpen  = true
            transitionGeneration &+= 1
            // Automatic producers carry their own class, framework and custom attributes; anything
            // left here belongs to a manual view that is no longer current and must not leak onto this
            // one's event.
            currentViewClass            = nil
            currentUIFramework          = nil
            currentViewCustomAttributes = nil
            manualOpenVisitEvent        = nil
            pushVisibleViewLocked(name: name, instanceId: instanceId, appearTime: appearTime, platform: platform)
            return closed
        }
        persistCurrentReferrerState()

        if let closed = closed {
            recordMobileView(closed.name,
                             viewClass: closed.viewClass,
                             uiFramework: closed.uiFramework,
                             instanceId: closed.instanceId ?? "",
                             previousView: closed.referrer,
                             previousViewInstanceId: closed.referrerId,
                             timeVisibleMs: Self.millisecondsBetween(closed.appear, and: appearTime),
                             customAttrs: closed.custom)
        }
    }

    // MARK: - Visible-view stack (lock held)

    private func pushVisibleViewLocked(name: String, instanceId: String, appearTime: CFAbsoluteTime,
                                       platform: String?) {
        guard !instanceId.isEmpty else { return }

        // A repeated appearance of the same instance replaces the existing entry instead of stacking a
        // duplicate that could later resurface itself.
        _ = removeVisibleViewLocked(instanceId)

        visibleViews.append(VisibleView(name: name, instanceId: instanceId, platform: platform,
                                        appearTime: appearTime))
        if visibleViews.count > Self.maxVisibleViews {
            visibleViews.removeFirst(visibleViews.count - Self.maxVisibleViews)
        }
    }

    /// Removes the entry for `instanceId` wherever it sits. Returns nil if it was not tracked,
    /// otherwise the index it occupied, so the caller can tell whether the top changed.
    private func removeVisibleViewLocked(_ instanceId: String) -> Int? {
        guard !instanceId.isEmpty,
              let index = visibleViews.firstIndex(where: { $0.instanceId == instanceId }) else { return nil }
        visibleViews.remove(at: index)
        return index
    }

    // MARK: - Re-appearance synthesis

    /// Records that an automatically-tracked view instance is no longer visible, and makes whatever it
    /// was covering current again.
    ///
    /// SwiftUI is the reason this exists. `onDisappear` fires when a NavigationStack pushes past a
    /// view, but popping back to that view does *not* fire its `onAppear` again -- the root was never
    /// torn down -- so nothing tells the agent the screen is visible again. Without this, the next
    /// screen to appear reports a dismissed sheet as its `previousView`. UIKit does not have the
    /// problem (`viewDidAppear:` fires on pop) and is unaffected: a real appearance supersedes whatever
    /// this inferred.
    ///
    /// No MobileView event comes out of this. It infers that a screen is visible again, which is not a
    /// completed visit, and a completed visit is the only thing MobileView reports. The screen the pop
    /// returned to therefore has no event for that second visit -- SwiftUI will not re-fire its
    /// onAppear and its onDisappear has already fired, so no producer can close it out.
    ///
    /// `instanceId` identifies which visible lifetime ended, and it is removed from wherever it sits in
    /// the stack rather than only from the top. That matters because SwiftUI fires the *incoming*
    /// view's `onAppear` before the *outgoing* view's `onDisappear`, so by the time a push is reported
    /// the departing view is already buried; and because a pop delivers its disappearances batched and
    /// out of order. Only a removal that actually changes the top of the stack synthesizes an event.
    ///
    /// A producer that knows *why* the view went away says so with `departure`. A view controller
    /// does: and it needs to, because it reports viewDidDisappear: before the next screen's
    /// viewDidAppear: -- the reverse of SwiftUI's order that `.unknown` is built around.
    ///
    ///  - `.covered`: pushed past, or covered by a full-screen presentation or a tab switch. Nothing is
    ///    uncovered, and the departing view stays the referrer for what appears next.
    ///  - `.leaving`: popped or dismissed. What it uncovers becomes current only if no real appearance
    ///    arrives first -- the uncovered controller's own viewDidAppear: normally follows in the same
    ///    main-queue turn, and it is the truth.
    ///  - `.unknown`: the SwiftUI behavior above.
    ///  - `.background`: the app was backgrounded. The view leaves the visible stack and, if it was
    ///    current, its visit is marked closed, but current and previous view are left alone and nothing
    ///    is uncovered. The order the producers close their views in therefore does not matter.
    func viewDidDisappearNamed(_ name: String, instanceId: String, departure: NRMAViewDeparture = .unknown) {
        guard !instanceId.isEmpty else { return }

        enum Outcome {
            case backgrounded(closedOpenVisit: Bool)
            case departed(wasTop: Bool, resurfaced: Bool, closedOpenVisit: Bool, generation: UInt)
        }

        let outcome: Outcome = lock.withLock {
            let removedIndex = removeVisibleViewLocked(instanceId)
            // The visit has sent its event, so a crash from here on must not report it again.
            let closedOpenVisit = (removedIndex != nil)

            // Backgrounding is not navigation. The view's visit is over, but nothing replaced it:
            // current and previous view are left as they are, so the order in which the producers
            // close their open views cannot make a screen beneath the top one current.
            if departure == .background {
                if currentViewInstanceId == instanceId {
                    currentVisitOpen = false
                }
                return .backgrounded(closedOpenVisit: closedOpenVisit)
            }

            // After the removal, the departing view was on top precisely when it sat at what is now
            // the end of the array. Anything else means it was buried and nothing was uncovered.
            let wasTop = (removedIndex != nil && removedIndex == visibleViews.count)

            var resurfaced = false
            if wasTop && departure == .unknown {
                resurfaced = resurfaceTopLocked(afterDepartureOf: name, instanceId: instanceId)
            }
            return .departed(wasTop: wasTop, resurfaced: resurfaced, closedOpenVisit: closedOpenVisit,
                             generation: transitionGeneration)
        }

        // Captured under the lock and acted on after releasing it: persisting writes to disk, which
        // must not happen while holding this non-recursive lock.
        switch outcome {
        case .backgrounded(let closedOpenVisit):
            if closedOpenVisit { persistCurrentReferrerState() }
            return

        case .departed(let wasTop, let resurfaced, let closedOpenVisit, let generation):
            if resurfaced || closedOpenVisit { persistCurrentReferrerState() }

            // A covered view uncovers nothing -- it is still there, underneath whatever covered it, and
            // it remains the referrer for that. A leaving one hands over to whatever the runtime shows
            // next; only if that never announces itself does the screen beneath become current.
            guard wasTop, departure == .leaving else { return }

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let didResurface: Bool = self.lock.withLock {
                    guard self.transitionGeneration == generation else { return false }
                    return self.resurfaceTopLocked(afterDepartureOf: name, instanceId: instanceId)
                }
                if didResurface { self.persistCurrentReferrerState() }
            }
        }
    }

    /// Makes the top of the visible stack current again, after `name` left it. Lock held.
    ///
    /// No event: MobileView is one event per visit, emitted by the producer that owns the view when that
    /// view goes away. This observes a screen becoming visible again, not a visit ending, so it has
    /// nothing to report -- what it does is keep currentView / previousView truthful, so the *next*
    /// view's referrer and any breadcrumb recorded meanwhile name the screen the user is looking at.
    ///
    /// The consequence, accepted deliberately: a SwiftUI view popped back to reports no event for that
    /// second visit. SwiftUI does not re-fire its onAppear (the root was never torn down) and its
    /// onDisappear already fired, so no producer will ever close it out.
    private func resurfaceTopLocked(afterDepartureOf name: String, instanceId: String) -> Bool {
        guard let uncovered = visibleViews.last, currentViewSource == .automatic else { return false }
        // Guard against a same-name resurrection (a view replaced by another instance of itself), which
        // would emit an edge from a screen to itself.
        guard !uncovered.name.isEmpty, uncovered.name != name else { return false }

        // The instant the departure was observed. It becomes the appear time of whatever this uncovers,
        // so marks on the resurfaced screen measure from here.
        //
        // How long the departing instance had been on screen is deliberately not consulted: a
        // short-lived appear/disappear pair is reported and synthesized from exactly like any other,
        // with no minimum-dwell threshold suppressing it.
        uncovered.appearTime = Self.monotonicNow()

        previousViewName       = name
        previousViewInstanceId = instanceId
        currentViewName        = uncovered.name
        // The uncovered visit's own id. An entry is on this stack only while its visit is open -- both
        // producers remove it when they close one out -- so this is the id its eventual event carries,
        // and a referrer naming it joins. A fresh UUID here was referenced by the next screen's
        // previousViewInstanceId and by no event at all.
        currentViewInstanceId  = uncovered.instanceId
        currentViewAppearTime  = uncovered.appearTime
        // A screen resurfacing was never rebuilt, so it has no construction start. Marks on it fall
        // back to the appear time, and it emits no baseline row.
        currentViewLoadStartTime = nil
        currentViewSource      = .automatic
        currentVisitOpen       = true
        return true
    }

    // MARK: - Manual producer (+[NewRelic setCurrentView:viewClass:uiFramework:attributes:])

    /// Records that construction of the *next* manually-set view starts now, giving manual views the
    /// construction-start origin the automatic producers get from `viewDidLoad` / modifier init.
    ///
    /// Manual views have no lifecycle the agent can observe: `setCurrentView:` is called at the moment
    /// the screen is already showing, so load start and appear are the same instant and a baseline
    /// derived from them would be identically zero. Rather than emit a zero -- which is a real value in
    /// every percentile and indistinguishable from an instant load -- the baseline is simply absent for
    /// manual views unless the customer marks the start with this method.
    ///
    /// Consumed by the next `setCurrentManualView`, and vouched for only if that set arrives within
    /// `NRMAViewTiming.maxMilliseconds`. Calling it again before a set replaces the pending start.
    func beginManualViewLoad() {
        guard NRMAFlags.shouldEnableManualMobileViews() else { return }
        let now = Self.monotonicNow()
        lock.withLock { pendingManualLoadStart = now }
    }

    /// Sets the current view by name (browser route-change / SPA model). If a manual view is already
    /// current, its MobileView event is emitted now -- that visit has just ended, so its `timeVisibleMs`
    /// is finally knowable. `name` then becomes current and emits nothing yet; `viewClass`,
    /// `uiFramework` and `attributes` are held and ride on its event when the *next* setCurrentView:
    /// (or a background flush, or an automatic screen appearing) closes it out. Auto-tracked views that
    /// happen to be current are left for their own viewDidDisappear to close.
    ///
    /// A nil or empty `viewClass` reports `name` as the class. A nil or empty `uiFramework` reports
    /// "Manual". Either way the event is gated by the manual flag, whatever framework it declares.
    func setCurrentManualView(_ name: String, viewClass: String?, uiFramework: String?,
                              attributes: [String: Any]?) {
        guard !name.isEmpty else { return }
        let now = Self.monotonicNow()
        let newInstanceId = UUID().uuidString

        struct Outgoing {
            let name: String?
            let instanceId: String?
            let appear: CFAbsoluteTime
            let wasManual: Bool
            let referrer: String?
            let referrerId: String?
            let viewClass: String?
            let uiFramework: String?
            let custom: [String: Any]?
        }

        // Capture the outgoing (current) view and its referrer, then shift, under one lock.
        let (outgoing, storedClass): (Outgoing, String?) = lock.withLock {
            let outgoing = Outgoing(name: currentViewName,
                                    instanceId: currentViewInstanceId,
                                    appear: currentViewAppearTime,
                                    // A manual visit already closed at background was reported then;
                                    // only an open one is reported here.
                                    wasManual: currentViewSource == .manual && currentVisitOpen,
                                    referrer: previousViewName,
                                    referrerId: previousViewInstanceId,
                                    // The outgoing view's own class, framework and attributes, which
                                    // ride on the event emitted for it below.
                                    viewClass: currentViewClass,
                                    uiFramework: currentUIFramework,
                                    custom: currentViewCustomAttributes)

            previousViewName       = currentViewName
            previousViewInstanceId = currentViewInstanceId
            currentViewName        = name
            currentViewInstanceId  = newInstanceId
            currentViewAppearTime  = now
            // Kept until this view is closed out; that is the event they belong on. A view with no
            // class of its own is identified by its name.
            currentViewClass            = (viewClass?.isEmpty == false) ? viewClass : name
            currentUIFramework          = uiFramework
            currentViewCustomAttributes = attributes

            if let pending = pendingManualLoadStart, Self.isVouchedLoadStart(pending, appear: now) {
                currentViewLoadStartTime = pending
            } else {
                currentViewLoadStartTime = nil
            }
            pendingManualLoadStart = nil

            currentViewSource    = .manual
            currentVisitOpen     = true
            transitionGeneration &+= 1
            manualOpenVisitEvent = nil
            return (outgoing, currentViewClass)
        }

        // Built outside the lock: it goes through the shared schema.
        let openVisitEvent = Self.plistSafe(
            Self.manualRecord(name: name,
                              viewClass: storedClass,
                              uiFramework: uiFramework,
                              instanceId: newInstanceId,
                              previousView: outgoing.name,
                              previousViewInstanceId: outgoing.instanceId,
                              customAttrs: attributes).attributes())
        lock.withLock {
            if currentViewInstanceId == newInstanceId && currentVisitOpen {
                manualOpenVisitEvent = openVisitEvent
                manualAppearEpochMs  = Self.epochMs(forMonotonic: now)
            }
        }
        persistCurrentReferrerState()

        // The only event this call emits: the one for the view being *left*, now that its visit is over
        // and its timeVisibleMs is knowable. The view being set records nothing yet -- it is closed out
        // by the next setCurrentView: or by `flushCurrentManualViewOnBackground()`.
        //
        // Only if the manual API opened it; auto views close via viewDidDisappear.
        if let outgoingName = outgoing.name, !outgoingName.isEmpty, outgoing.wasManual {
            recordMobileView(outgoingName,
                             viewClass: outgoing.viewClass,
                             uiFramework: outgoing.uiFramework,
                             instanceId: outgoing.instanceId ?? "",
                             previousView: outgoing.referrer,
                             previousViewInstanceId: outgoing.referrerId,
                             timeVisibleMs: Self.millisecondsBetween(outgoing.appear, and: now),
                             customAttrs: outgoing.custom)
        }

        NRMAViewTiming.shared.recordInitialDisplayForCurrentView()
    }

    /// If the current view was set manually and its visit is open, emits its MobileView event (with
    /// timeVisibleMs) and closes the visit. Called on app background so the last manual view produces
    /// an event at all -- it is otherwise closed out only by the next setCurrentView:, which may never
    /// come.
    ///
    /// The view stays current, under the instance id of the visit just reported: requests, handled
    /// exceptions and breadcrumbs recorded in the background, and a crash there, name the screen the
    /// user left the app on, and the next screen names it as its previousView. Only the visit is over,
    /// so nothing reports it again and a timing mark has no visit to attach to.
    ///
    /// Manual views only. The automatic producers close out their own on-screen views at background --
    /// see `NRMAMobileViewTracker.flushOpenVisitsOnBackground()` and the SwiftUI modifier -- and unlike
    /// them, a manual view is not re-opened on foreground: the agent cannot observe that the customer's
    /// screen is still up, only that they last named it. The next setCurrentView: opens the next visit.
    func flushCurrentManualViewOnBackground() {
        let now = Self.monotonicNow()

        struct Flushed {
            let name: String
            let instanceId: String?
            let appear: CFAbsoluteTime
            let previous: String?
            let previousId: String?
            let viewClass: String?
            let uiFramework: String?
            let custom: [String: Any]?
        }

        let flushed: Flushed? = lock.withLock {
            guard currentViewSource == .manual, let name = currentViewName, !name.isEmpty,
                  currentVisitOpen else { return nil }
            let flushed = Flushed(name: name,
                                  instanceId: currentViewInstanceId,
                                  appear: currentViewAppearTime,
                                  previous: previousViewName,
                                  previousId: previousViewInstanceId,
                                  viewClass: currentViewClass,
                                  uiFramework: currentUIFramework,
                                  custom: currentViewCustomAttributes)

            // The visit is over, but the view is still the one the user left the app on: it stays
            // current, and previous view is untouched. What belonged only to the visit -- its load
            // start, and the class, framework and attributes riding on its event -- goes with it.
            currentVisitOpen            = false
            manualOpenVisitEvent        = nil
            currentViewLoadStartTime    = nil
            currentViewClass            = nil
            currentUIFramework          = nil
            currentViewCustomAttributes = nil
            return flushed
        }
        guard let flushed = flushed else { return }

        recordMobileView(flushed.name,
                         viewClass: flushed.viewClass,
                         uiFramework: flushed.uiFramework,
                         instanceId: flushed.instanceId ?? "",
                         previousView: flushed.previous,
                         previousViewInstanceId: flushed.previousId,
                         timeVisibleMs: Self.millisecondsBetween(flushed.appear, and: now),
                         customAttrs: flushed.custom)
        // The visit has sent its event, so a crash in the background must not report it again.
        persistCurrentReferrerState()
    }

    /// One manual visit's event, without timeVisibleMs: what `recordMobileView` sends when the visit
    /// ends, and what a crash before then reports for it.
    static func manualRecord(name: String,
                             viewClass: String?,
                             uiFramework: String?,
                             instanceId: String,
                             previousView: String?,
                             previousViewInstanceId: String?,
                             customAttrs: [String: Any]?) -> MobileViewRecord {
        MobileViewRecord(viewName: name,
                         viewClass: viewClass,
                         instanceId: instanceId,
                         // Written as declared, but gated by the manual flag rather than by whatever
                         // toolkit it names.
                         framework: .manual,
                         declaredFramework: uiFramework,
                         // The manual producer tracks its own navigation, so it names the referrer
                         // directly -- and it is the referrer this view was *entered* from, captured
                         // when setCurrentView: made it current.
                         referrer: .captured(name: previousView, instanceId: previousViewInstanceId),
                         custom: customAttrs)
    }

    /// Reports the MobileView for one completed manual visit. The record drops reserved keys from
    /// caller-supplied custom attributes, so the event schema stays stable.
    ///
    /// Overridden by tests to observe what would be emitted.
    func recordMobileView(_ name: String,
                          viewClass: String?,
                          uiFramework: String?,
                          instanceId: String,
                          previousView: String?,
                          previousViewInstanceId: String?,
                          timeVisibleMs: Double?,
                          customAttrs: [String: Any]?) {
        var record = Self.manualRecord(name: name,
                                       viewClass: viewClass,
                                       uiFramework: uiFramework,
                                       instanceId: instanceId,
                                       previousView: previousView,
                                       previousViewInstanceId: previousViewInstanceId,
                                       customAttrs: customAttrs)
        record.timeVisibleMs = timeVisibleMs
        guard !record.viewName.isEmpty else { return }
        record.emit()
    }

    // MARK: - Referrer accessors

    /// Attributes for breadcrumbs and other non-view events: currentView, currentViewInstanceId,
    /// previousView, previousViewInstanceId (only keys with values are included). Empty if no view is
    /// set.
    func referrerAttributes() -> [String: Any] {
        lock.withLock { referrerAttributesLocked() }
    }

    private func referrerAttributesLocked() -> [String: Any] {
        var attrs: [String: Any] = [:]
        if let value = currentViewName, !value.isEmpty        { attrs[Self.currentViewKey] = value }
        if let value = currentViewInstanceId, !value.isEmpty  { attrs[Self.currentViewIdKey] = value }
        if let value = previousViewName, !value.isEmpty       { attrs[Self.previousViewKey] = value }
        if let value = previousViewInstanceId, !value.isEmpty { attrs[Self.previousViewIdKey] = value }
        return attrs
    }

    /// Attributes for MobileView events, which already carry the current view as viewName:
    /// previousView, previousViewInstanceId (only keys with values are included).
    ///
    /// Read this when a view *appears* and hold the result: a MobileView event is emitted at the end of
    /// a visit, by which point the current view is whatever replaced it and this would name the wrong
    /// screen.
    func previousViewAttributes() -> [String: Any] {
        lock.withLock {
            var attrs: [String: Any] = [:]
            if let value = previousViewName, !value.isEmpty       { attrs[Self.previousViewKey] = value }
            if let value = previousViewInstanceId, !value.isEmpty { attrs[Self.previousViewIdKey] = value }
            return attrs
        }
    }

    /// Merges `referrerAttributes()` into `attributes`, agent-owned referrer keys winning over any
    /// caller-supplied attribute of the same name. Returns `attributes` unchanged (nil stays nil, never
    /// promoted to an empty dictionary) unless at least one Mobile Views flag is enabled and a view is
    /// currently set. Shared by every non-view producer §5.5 requires the referrer plumbing for:
    /// breadcrumbs, MobileRequest, MobileRequestError, Handled Exceptions, and SessionReplay.
    static func mergeReferrerAttributes(into attributes: [String: Any]?) -> [String: Any]? {
        guard NRMobileViewEmitter.isViewTrackingEnabled else { return attributes }
        let referrer = shared.referrerAttributes()
        guard !referrer.isEmpty else { return attributes }
        return (attributes ?? [:]).merging(referrer) { _, agentOwned in agentOwned }
    }

    // MARK: - Crash-time referrer recovery

    // Documents, not Caches: the crash report itself lives in Caches, but Caches can be purged before
    // the report is ever processed. SessionReplayFrames uses Documents for the same reason -- this file
    // has the same survival requirement.
    private static var persistedReferrerStateFilePath: String? {
        guard let documents = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
        else { return nil }
        return (documents as NSString).appendingPathComponent(kNRMA_LastKnownView_fileName)
    }

    // Called after every transition and every visit that closes, outside the lock: disk I/O must never
    // happen while it's held. "Last known", written synchronously on the happy path, is the whole point
    // -- there is no crash-time hook that could capture this more precisely without reintroducing the
    // signal-handler reentrancy hazard this design exists to avoid.
    private func persistCurrentReferrerState() {
        var (state, openVisits): ([String: Any], [[String: Any]]) = lock.withLock {
            let state = referrerAttributesLocked()
            var openVisits: [[String: Any]] = []
            for entry in visibleViews {
                guard let event = entry.openVisitEvent, !event.isEmpty else { continue }
                openVisits.append([Self.persistedVisitEventKey: event,
                                   Self.persistedVisitAppearEpochKey: NSNumber(value: entry.appearEpochMs)])
            }
            if currentViewSource == .manual, currentVisitOpen,
               let event = manualOpenVisitEvent, !event.isEmpty {
                openVisits.append([Self.persistedVisitEventKey: event,
                                   Self.persistedVisitAppearEpochKey: NSNumber(value: manualAppearEpochMs)])
            }
            return (state, openVisits)
        }

        if !openVisits.isEmpty { state[Self.persistedOpenVisitsKey] = openVisits }
        guard let path = Self.persistedReferrerStateFilePath else { return }
        if state.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
            return
        }
        (state as NSDictionary).write(toFile: path, atomically: true)
    }

    /// Keeps the MobileView event the open visit `instanceId` would send if it ended now, without
    /// `timeVisibleMs`, in the file `persistedReferrerAttributes()` reads, so a crash during the visit
    /// can still report it (`crashedVisitEvents`). `appearTime` is when the visit opened, on
    /// `monotonicNow()`'s clock. A no-op unless a `transition` call has put `instanceId` on the visible
    /// stack; the visit is forgotten when it closes.
    func noteOpenVisit(_ instanceId: String, appearTime: CFAbsoluteTime, eventAttributes: [String: Any]) {
        guard !instanceId.isEmpty, !eventAttributes.isEmpty else { return }
        let safe = Self.plistSafe(eventAttributes)
        let appearEpochMs = Self.epochMs(forMonotonic: appearTime)

        let noted: Bool = lock.withLock {
            guard let entry = visibleViews.first(where: { $0.instanceId == instanceId }) else { return false }
            entry.openVisitEvent = safe
            entry.appearEpochMs  = appearEpochMs
            return true
        }
        if noted { persistCurrentReferrerState() }
    }

    private static func persistedState() -> [String: Any]? {
        guard let path = persistedReferrerStateFilePath else { return nil }
        return NSDictionary(contentsOfFile: path) as? [String: Any]
    }

    /// `referrerAttributes()` as of the most recent view transition, read back from disk. Meant for a
    /// crash report processed on next launch: the crashed session's in-memory state is gone, but this
    /// file survives because every transition writes through to it. Nil if nothing was ever persisted
    /// (e.g. the app crashed before any view appeared, or the file was already consumed). Read this
    /// before calling `clearPersistedReferrerAttributes()`.
    static func persistedReferrerAttributes() -> [String: String]? {
        let state = persistedState() ?? [:]
        var referrer: [String: String] = [:]
        for key in [currentViewKey, currentViewIdKey, previousViewKey, previousViewIdKey] {
            if let value = state[key] as? String, !value.isEmpty { referrer[key] = value }
        }
        return referrer.isEmpty ? nil : referrer
    }

    /// The MobileView events of the visits still open when the app crashed, each ended at the crash:
    /// `crashTimeMs` (epoch milliseconds) is its `timestamp` and the end of its `timeVisibleMs`.
    /// `sessionStartMs` gives `timeSinceLoad`, and is omitted when not positive. A visit whose
    /// `viewInstanceId` already has a MobileView in `events` is left out. Empty when neither Mobile Views
    /// flag is on. Reads the same file as `persistedReferrerAttributes()`.
    static func crashedVisitEvents(endingAt crashTimeMs: Double,
                                   sessionStartMs: Double,
                                   excludingEventsIn events: [Any]?) -> [[String: Any]] {
        guard NRMobileViewEmitter.isViewTrackingEnabled else { return [] }
        guard let openVisits = persistedState()?[persistedOpenVisitsKey] as? [Any], !openVisits.isEmpty
        else { return [] }

        let instanceIdKey = NRViewAttribute.viewInstanceId

        // A visit can send its event and crash before the file forgets it.
        var reported = Set<String>()
        for case let event as [String: Any] in events ?? [] {
            if event[kNRMA_RA_eventType] as? String == kNRMA_RET_mobileView,
               let instanceId = event[instanceIdKey] as? String {
                reported.insert(instanceId)
            }
        }

        var crashed: [[String: Any]] = []
        for case let visit as [String: Any] in openVisits {
            guard let attributes = visit[persistedVisitEventKey] as? [String: Any],
                  let appearEpochMs = visit[persistedVisitAppearEpochKey] as? NSNumber,
                  let instanceId = attributes[instanceIdKey] as? String,
                  !reported.contains(instanceId) else { continue }

            var event = attributes
            event[kNRMA_RA_eventType] = kNRMA_RET_mobileView
            event[kNRMA_RA_timestamp] = NSNumber(value: Int64(clampingMilliseconds: crashTimeMs))
            event[NRViewAttribute.timeVisibleMs] = NSNumber(value: max(0.0, crashTimeMs - appearEpochMs.doubleValue))
            if sessionStartMs > 0 {
                event[kNRMA_RA_sessionElapsedTime] = NSNumber(value: max(0.0, (crashTimeMs - sessionStartMs) / 1000.0))
            }
            crashed.append(event)
            reported.insert(instanceId)
        }
        return crashed
    }

    /// Deletes whatever `persistedReferrerAttributes()` would return. Call once at startup -- after a
    /// pending crash has had a chance to read it, if there was one -- so a session that exits cleanly
    /// never leaves behind a view that a crash several sessions later would be wrongly attributed to.
    static func clearPersistedReferrerAttributes() {
        guard let path = persistedReferrerStateFilePath else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    // MARK: - Timing

    /// Immutable copy of the current view, both of its timing origins (load start and appear), and its
    /// referrer, for MobileViewTiming.
    ///
    /// Exists so timing never emits while holding this type's non-recursive lock: callers take a
    /// snapshot, the lock is released here, and only then is an event recorded.
    func snapshotForTiming() -> NRMAViewTimingSnapshot {
        lock.withLock {
            NRMAViewTimingSnapshot(viewName: currentViewName,
                                   viewInstanceId: currentViewInstanceId,
                                   previousView: previousViewName,
                                   appearTime: currentViewAppearTime,
                                   loadStartTime: currentViewLoadStartTime,
                                   // A view whose visit closed at background is still current, but
                                   // there is no visit left to measure a mark from, and the time since
                                   // it appeared includes the time in the background.
                                   hasCurrentView: (currentViewName?.isEmpty == false) && currentVisitOpen)
        }
    }
}

private extension Int64 {
    /// A finite epoch-millisecond value as an integer; 0 for anything that cannot be one.
    init(clampingMilliseconds value: Double) {
        self = (value.isFinite && abs(value) < 9.0e18) ? Int64(value) : 0
    }
}

/// A non-recursive `os_unfair_lock`, heap-allocated so its address is stable (an `os_unfair_lock`
/// stored inline in a Swift class may be moved, which the lock does not permit).
internal final class NRMAUnfairLock {
    private let pointer: os_unfair_lock_t

    init() {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
    }

    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(pointer)
        defer { os_unfair_lock_unlock(pointer) }
        return try body()
    }
}
