//
//  NRMAViewContext.swift
//  NewRelicAgent
//
//  Thread-safe current view and referrer (previous view), shared by every view producer so
//  breadcrumbs and MobileView events agree on currentView / previousView:
//
//    - UIViewController swizzling  (NRMAMobileViewTracker, gated by AutomaticMobileViews)
//    - SwiftUI .NRMobileView       (NRViewModifier, gated by AutomaticMobileViews)
//    - +[NewRelic setCurrentView:] (gated by ManualMobileViews)
//
//  Each producer emits one MobileView event per visit, when the view goes away. Objective-C reaches
//  this through NRMAMobileViews.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

@_implementationOnly import NewRelicPrivate
import Foundation
import os

/// Why an automatically tracked view went away (`NRMAViewContext.viewDidDisappearNamed`).
internal enum NRMAViewDeparture {
    /// SwiftUI's order (incoming onAppear before outgoing onDisappear): leaving the top immediately
    /// resurfaces what it covered.
    case unknown
    /// Pushed past, or covered by a full-screen presentation or tab switch. Uncovers nothing; the view
    /// stays the referrer for what appears next.
    case covered
    /// Popped or dismissed. What it uncovers becomes current only if no real appearance arrives first:
    /// the uncovered controller's own viewDidAppear: normally follows in the same main-queue turn.
    case leaving
    /// The app went to the background with this view on screen. The visit ends but nothing replaces
    /// the view: current and previous view stay as they are, whatever order producers close in, so
    /// background events and a crash name the screen the user left on.
    case background
}

internal class NRMAViewContext {

    static let shared = NRMAViewContext()

    // Referrer keys handed to breadcrumbs, requests and the MobileView producers. The MobileView
    // event's own attribute names belong to MobileViewEmitter.swift.
    private static let previousViewKey   = NRViewAttribute.previousView
    private static let previousViewIdKey = NRViewAttribute.previousViewInstanceId
    private static let currentViewKey    = "currentView"
    private static let currentViewIdKey  = "currentViewInstanceId"

    // Crash-decoration file: the referrer keys at top level, plus the visits open at the last write,
    // each its event attributes and appear time.
    private static let persistedOpenVisitsKey       = "openVisits"
    private static let persistedVisitEventKey       = "event"
    private static let persistedVisitAppearEpochKey = "appearEpochMs"

    // A missed disappearance (deallocated without onDisappear, agent started mid-session) would
    // otherwise grow the stack for the session and resurface dead screens. Oldest go first.
    private static let maxVisibleViews = 32

    /// A view believed on screen. Held oldest-first; the last is topmost.
    private final class VisibleView {
        let name: String
        let instanceId: String
        let platform: String?
        var appearTime: CFAbsoluteTime
        /// This visit's event minus timeVisibleMs (`transition`'s `openVisitEvent`).
        var openVisitEvent: [String: Any]?
        /// When the visit opened, in epoch ms. Unlike `appearTime`, a resurface does not move it.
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

    // Guards all state below. Non-recursive; never held while an event is recorded or the file written.
    private let lock = NRMAUnfairLock()

    private var currentViewName: String?
    private var currentViewInstanceId: String?
    private var currentViewAppearTime: CFAbsoluteTime = 0
    private var currentViewSource: Source = .none

    // Tracked apart from "current" because backgrounding closes the visit but keeps the view current.
    // A closed visit is never reported again and takes no timing marks.
    private var currentVisitOpen = false

    // When the runtime began building the current view; nil if unvouched. With the appear time, the
    // origin of every MobileViewTiming row on this view, kept under one lock so baseline and customer
    // marks cannot drift onto different axes.
    private var currentViewLoadStartTime: CFAbsoluteTime?

    // Set by `beginManualViewLoad()`, consumed by the next `setCurrentManualView`.
    private var pendingManualLoadStart: CFAbsoluteTime?

    private var previousViewName: String?
    private var previousViewInstanceId: String?

    // The current manual view's setCurrentView: arguments, held for its event, which is emitted only
    // when its visit closes. Nil while an automatic view is current: its producer reports its own.
    private var currentViewClass: String?
    private var currentUIFramework: String?
    private var currentViewCustomAttributes: [String: Any]?

    // The open manual visit's event minus timeVisibleMs, and its open time in epoch ms, for a crash.
    private var manualOpenVisitEvent: [String: Any]?
    private var manualAppearEpochMs: Double = 0

    // Automatic views appeared and not yet disappeared, oldest first. Only decides what a
    // disappearance uncovers; `currentViewName` owns referrer stamping.
    private var visibleViews: [VisibleView] = []

    // Bumped by every real transition. A deferred `.leaving` resurface runs only if it has not moved.
    private var transitionGeneration: UInt = 0

    /// A fresh context. Production uses `shared`; tests make their own so state cannot leak.
    init() {}

    /// Restores `init()` state on `shared`, which several suites drive. Tests only. Bumps the
    /// generation so a resurface queued by a previous case does nothing.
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

    /// The clock for every view timestamp: CLOCK_UPTIME_RAW seconds, unaffected by NTP or the user
    /// changing the clock, and paused during sleep (sleep is not time on screen). Wall clock is not
    /// acceptable: a backwards step yields a negative interval that `millisecondsBetween` floors to a
    /// fake 0 ms load, skewing every percentile. Values are process-relative; persisted state is
    /// converted to epoch first (`epochMs(forMonotonic:)`).
    static func monotonicNow() -> CFAbsoluteTime {
        if let clockOverride = clockOverride { return clockOverride() }
        return CFAbsoluteTime(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / CFAbsoluteTime(NSEC_PER_SEC)
    }

    /// Seconds to milliseconds, floored at 0: the one conversion for loadTimeMs and timeVisibleMs.
    /// Both arguments must come from `monotonicNow()`.
    static func millisecondsBetween(_ start: CFAbsoluteTime, and end: CFAbsoluteTime) -> Double {
        let ms = (end - start) * 1000.0
        return ms > 0 ? ms : 0
    }

    /// A monotonic instant as epoch ms, for state that outlives the process. Exact over an open visit:
    /// the monotonic clock pauses only in sleep, which never happens with the app in the foreground.
    private static func epochMs(forMonotonic monotonic: CFAbsoluteTime) -> Double {
        let nowEpochMs = Date().timeIntervalSince1970 * 1000.0
        return nowEpochMs - millisecondsBetween(monotonic, and: monotonicNow())
    }

    /// `loadStart`, or nil if it precedes `appear` by more than `NRMAViewTiming.maxMilliseconds`. Such a
    /// view was built long before shown (a preloaded tab): its baseline and every mark from that start
    /// would be rejected, so marks measure from appear instead.
    private static func vouchedLoadStart(_ loadStart: CFAbsoluteTime?, appear: CFAbsoluteTime) -> CFAbsoluteTime? {
        guard let loadStart = loadStart,
              millisecondsBetween(loadStart, and: appear) <= NRMAViewTiming.maxMilliseconds else { return nil }
        return loadStart
    }

    /// Strings and numbers only: any other value type fails the whole plist write, referrer included.
    private static func plistSafe(_ attributes: [String: Any]) -> [String: Any] {
        attributes.filter { $0.value is String || $0.value is NSNumber }
    }

    // MARK: - Automatic producers (UIKit swizzle / SwiftUI modifier)

    /// Makes automatically tracked view `name` current; the old current view becomes its referrer.
    /// `platform` names the producer that saw it. Timestamps come from `monotonicNow()`.
    ///
    /// `loadStartTime`, the construction start, is the shared origin of the `timeToInitialDisplay`
    /// baseline and every `markViewTiming:` on this view, so `timeToFullDisplay - timeToInitialDisplay`
    /// is the time the screen looked finished but was not (marks anchored at appear would flip that
    /// difference's sign by screen). Pass nil when nothing was built (re-appearance, tab selection) or
    /// the agent started mid-construction; an unvouched start counts as nil. Then no baseline row is
    /// emitted, marks measure from `appearTime`, and the MobileView event has no `loadTimeMs`.
    ///
    /// `openVisitEvent` returns the event this visit would send if it ended now (minus timeVisibleMs),
    /// persisted with the transition in one write so a crash during the visit still reports it
    /// (`crashedVisitEvents`). Called after `name` is current, with the lock released, so it can read
    /// `previousViewAttributes()`. Forgotten when the visit closes.
    func transition(toView name: String,
                    instanceId: String,
                    appearTime: CFAbsoluteTime,
                    loadStartTime: CFAbsoluteTime? = nil,
                    platform: String? = nil,
                    openVisitEvent: (() -> [String: Any]?)? = nil) {
        guard !name.isEmpty else { return }

        let closed: ManualVisit? = lock.withLock {
            // A manual view this screen replaces has ended its visit, so it is reported here.
            let closed = openManualVisitLocked()

            // A new instance of the same screen (SwiftUI on a tab switch) keeps its referrer rather
            // than becoming its own previousView.
            if currentViewName != name {
                previousViewName       = currentViewName
                previousViewInstanceId = currentViewInstanceId
            }
            currentViewName       = name
            currentViewInstanceId = instanceId
            currentViewAppearTime = appearTime
            // Always assigned, so an unvouched transition clears the previous view's start.
            currentViewLoadStartTime = Self.vouchedLoadStart(loadStartTime, appear: appearTime)
            currentViewSource = .automatic
            currentVisitOpen  = true
            transitionGeneration &+= 1
            currentViewClass            = nil
            currentUIFramework          = nil
            currentViewCustomAttributes = nil
            manualOpenVisitEvent        = nil
            pushVisibleViewLocked(name: name, instanceId: instanceId, appearTime: appearTime, platform: platform)
            return closed
        }
        if let event = openVisitEvent?(), !event.isEmpty {
            let safe = Self.plistSafe(event)
            let appearEpochMs = Self.epochMs(forMonotonic: appearTime)
            lock.withLock {
                guard let entry = visibleViews.first(where: { $0.instanceId == instanceId }) else { return }
                entry.openVisitEvent = safe
                entry.appearEpochMs  = appearEpochMs
            }
        }
        persistCurrentReferrerState()

        if let closed = closed { report(closed, endingAt: appearTime) }
    }

    // MARK: - Visible-view stack (lock held)

    private func pushVisibleViewLocked(name: String, instanceId: String, appearTime: CFAbsoluteTime,
                                       platform: String?) {
        guard !instanceId.isEmpty else { return }

        // A repeated appearance replaces its entry; a duplicate could later resurface itself.
        _ = removeVisibleViewLocked(instanceId)

        visibleViews.append(VisibleView(name: name, instanceId: instanceId, platform: platform,
                                        appearTime: appearTime))
        if visibleViews.count > Self.maxVisibleViews {
            visibleViews.removeFirst(visibleViews.count - Self.maxVisibleViews)
        }
    }

    /// Removes `instanceId`'s entry wherever it sits; returns its former index, or nil if untracked.
    private func removeVisibleViewLocked(_ instanceId: String) -> Int? {
        guard !instanceId.isEmpty,
              let index = visibleViews.firstIndex(where: { $0.instanceId == instanceId }) else { return nil }
        visibleViews.remove(at: index)
        return index
    }

    // MARK: - Re-appearance synthesis

    /// Records that an automatic view instance is gone and, per `departure`, makes what it covered
    /// current again. Emits no event: a screen becoming visible again is not a completed visit.
    ///
    /// Exists for SwiftUI: popping a NavigationStack back to a view does not re-fire its `onAppear`,
    /// so otherwise the next screen would name a dismissed sheet as its previousView. A SwiftUI view
    /// popped back to therefore gets no event for that second visit, since its onDisappear already
    /// fired. A real UIKit `viewDidAppear:` supersedes whatever this infers.
    ///
    /// The instance is removed wherever it sits, and only a change of the top resurfaces anything:
    /// SwiftUI reports a pushed-past view's `onDisappear` after the incoming `onAppear`, so it is
    /// already buried, and a pop delivers disappearances batched and out of order.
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

            if departure == .background {
                if currentViewInstanceId == instanceId {
                    currentVisitOpen = false
                }
                return .backgrounded(closedOpenVisit: closedOpenVisit)
            }

            // After removal, it was on top iff it sat at the new end of the array.
            let wasTop = (removedIndex != nil && removedIndex == visibleViews.count)

            var resurfaced = false
            if wasTop && departure == .unknown {
                resurfaced = resurfaceTopLocked(afterDepartureOf: name, instanceId: instanceId)
            }
            return .departed(wasTop: wasTop, resurfaced: resurfaced, closedOpenVisit: closedOpenVisit,
                             generation: transitionGeneration)
        }

        switch outcome {
        case .backgrounded(let closedOpenVisit):
            if closedOpenVisit { persistCurrentReferrerState() }

        case .departed(let wasTop, let resurfaced, let closedOpenVisit, let generation):
            if resurfaced || closedOpenVisit { persistCurrentReferrerState() }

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

    /// Makes the top of the visible stack current again after `name` left it. Lock held.
    private func resurfaceTopLocked(afterDepartureOf name: String, instanceId: String) -> Bool {
        guard let uncovered = visibleViews.last, currentViewSource == .automatic else { return false }
        // A same-name resurrection (a view replaced by another instance of itself) would be an edge
        // from a screen to itself.
        guard !uncovered.name.isEmpty, uncovered.name != name else { return false }

        // Marks on the resurfaced screen measure from the departure. There is no minimum dwell: a
        // short-lived appear/disappear pair resurfaces like any other.
        uncovered.appearTime = Self.monotonicNow()

        previousViewName       = name
        previousViewInstanceId = instanceId
        currentViewName        = uncovered.name
        // Entries are on the stack only while their visit is open, so this is the id the uncovered
        // visit's eventual event carries, and a referrer naming it joins.
        currentViewInstanceId  = uncovered.instanceId
        currentViewAppearTime  = uncovered.appearTime
        // Not rebuilt: no baseline row, and marks use the appear time.
        currentViewLoadStartTime = nil
        currentViewSource      = .automatic
        currentVisitOpen       = true
        return true
    }

    // MARK: - Manual producer (+[NewRelic setCurrentView:viewClass:uiFramework:attributes:])

    /// An open manual visit, captured under the lock and reported after it is released.
    private struct ManualVisit {
        let name: String
        let instanceId: String?
        let appear: CFAbsoluteTime
        let referrer: String?
        let referrerId: String?
        let viewClass: String?
        let uiFramework: String?
        let custom: [String: Any]?
    }

    /// The current view's visit, if it is an open manual one. A visit closed at background was
    /// already reported. Lock held.
    private func openManualVisitLocked() -> ManualVisit? {
        guard currentViewSource == .manual, currentVisitOpen,
              let name = currentViewName, !name.isEmpty else { return nil }
        return ManualVisit(name: name,
                           instanceId: currentViewInstanceId,
                           appear: currentViewAppearTime,
                           referrer: previousViewName,
                           referrerId: previousViewInstanceId,
                           viewClass: currentViewClass,
                           uiFramework: currentUIFramework,
                           custom: currentViewCustomAttributes)
    }

    private func report(_ visit: ManualVisit, endingAt end: CFAbsoluteTime) {
        recordMobileView(visit.name,
                         viewClass: visit.viewClass,
                         uiFramework: visit.uiFramework,
                         instanceId: visit.instanceId ?? "",
                         previousView: visit.referrer,
                         previousViewInstanceId: visit.referrerId,
                         timeVisibleMs: Self.millisecondsBetween(visit.appear, and: end),
                         customAttrs: visit.custom)
    }

    /// Marks the construction start of the next manual view, the origin automatic producers get from
    /// viewDidLoad / modifier init. Without it a manual view has no baseline: setCurrentView: is called
    /// once the screen shows, so the baseline would always be 0, indistinguishable from an instant load.
    /// Consumed by the next `setCurrentManualView`, and vouched for only within
    /// `NRMAViewTiming.maxMilliseconds`. A second call replaces the pending start.
    func beginManualViewLoad() {
        guard NRMAFlags.shouldEnableManualMobileViews() else { return }
        let now = Self.monotonicNow()
        lock.withLock { pendingManualLoadStart = now }
    }

    /// Makes `name` current (browser route-change model) and emits the outgoing view's event if it was
    /// an open manual visit; automatic views close via their own disappearance. `name` emits nothing
    /// until the next setCurrentView:, a background flush or an automatic screen closes it out;
    /// `viewClass`, `uiFramework` and `attributes` ride on that event. An empty `viewClass` reports
    /// `name`; an empty `uiFramework` reports "Manual". Gated by the manual flag whatever framework it
    /// declares.
    func setCurrentManualView(_ name: String, viewClass: String?, uiFramework: String?,
                              attributes: [String: Any]?) {
        guard !name.isEmpty else { return }
        let now = Self.monotonicNow()
        let newInstanceId = UUID().uuidString
        let storedClass = (viewClass?.isEmpty == false) ? viewClass : name

        let (outgoing, referrer, referrerId): (ManualVisit?, String?, String?) = lock.withLock {
            let outgoing = openManualVisitLocked()

            previousViewName       = currentViewName
            previousViewInstanceId = currentViewInstanceId
            currentViewName        = name
            currentViewInstanceId  = newInstanceId
            currentViewAppearTime  = now
            currentViewClass            = storedClass
            currentUIFramework          = uiFramework
            currentViewCustomAttributes = attributes

            currentViewLoadStartTime = Self.vouchedLoadStart(pendingManualLoadStart, appear: now)
            pendingManualLoadStart = nil

            currentViewSource    = .manual
            currentVisitOpen     = true
            transitionGeneration &+= 1
            manualOpenVisitEvent = nil
            return (outgoing, previousViewName, previousViewInstanceId)
        }

        // Built outside the lock: it goes through the shared schema.
        let openVisitEvent = Self.plistSafe(
            Self.manualRecord(name: name,
                              viewClass: storedClass,
                              uiFramework: uiFramework,
                              instanceId: newInstanceId,
                              previousView: referrer,
                              previousViewInstanceId: referrerId,
                              customAttrs: attributes).attributes())
        lock.withLock {
            // Unless something replaced or closed it meanwhile.
            if currentViewInstanceId == newInstanceId && currentVisitOpen {
                manualOpenVisitEvent = openVisitEvent
                manualAppearEpochMs  = Self.epochMs(forMonotonic: now)
            }
        }
        persistCurrentReferrerState()

        if let outgoing = outgoing { report(outgoing, endingAt: now) }

        NRMAViewTiming.shared.recordInitialDisplayForCurrentView()
    }

    /// On app background, emits and closes the current manual view's open visit; otherwise only the
    /// next setCurrentView:, which may never come, would. The view stays current under the reported
    /// instance id, so background events, a crash, and the next screen's previousView name it. It is
    /// not re-opened on foreground: the agent knows only that the customer last named it, not that it
    /// is still up. Automatic producers flush their own (`NRMAMobileViewTracker`, the SwiftUI modifier).
    func flushCurrentManualViewOnBackground() {
        let now = Self.monotonicNow()

        let flushed: ManualVisit? = lock.withLock {
            guard let visit = openManualVisitLocked() else { return nil }
            // Previous view is untouched; what belonged only to the visit goes with it.
            currentVisitOpen            = false
            manualOpenVisitEvent        = nil
            currentViewLoadStartTime    = nil
            currentViewClass            = nil
            currentUIFramework          = nil
            currentViewCustomAttributes = nil
            return visit
        }
        guard let flushed = flushed else { return }

        report(flushed, endingAt: now)
        persistCurrentReferrerState()
    }

    /// A manual visit's event minus timeVisibleMs: sent when the visit ends, or reported by a crash
    /// before then.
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
                         // Gated by the manual flag, whatever toolkit `uiFramework` names.
                         framework: .manual,
                         declaredFramework: uiFramework,
                         // The referrer captured when setCurrentView: made this view current.
                         referrer: .captured(name: previousView, instanceId: previousViewInstanceId),
                         custom: customAttrs)
    }

    /// Emits one completed manual visit; reserved keys are dropped from `customAttrs`. Tests override
    /// it to observe what would be emitted.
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

    /// currentView, currentViewInstanceId, previousView, previousViewInstanceId for non-view events,
    /// keys with values only. Empty if no view is set.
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

    /// previousView and previousViewInstanceId (keys with values only) for MobileView events. Read it
    /// when the view appears and hold it: by emit time the current view is whatever replaced it.
    func previousViewAttributes() -> [String: Any] {
        lock.withLock {
            var attrs: [String: Any] = [:]
            if let value = previousViewName, !value.isEmpty       { attrs[Self.previousViewKey] = value }
            if let value = previousViewInstanceId, !value.isEmpty { attrs[Self.previousViewIdKey] = value }
            return attrs
        }
    }

    /// `attributes` with `referrerAttributes()` merged in, agent keys winning. Returned unchanged (nil
    /// stays nil) unless a Mobile Views flag is on and a view is set. Used by breadcrumbs,
    /// MobileRequest, MobileRequestError, handled exceptions and Session Replay.
    static func mergeReferrerAttributes(into attributes: [String: Any]?) -> [String: Any]? {
        guard NRMobileViewEmitter.isViewTrackingEnabled else { return attributes }
        let referrer = shared.referrerAttributes()
        guard !referrer.isEmpty else { return attributes }
        return (attributes ?? [:]).merging(referrer) { _, agentOwned in agentOwned }
    }

    // MARK: - Crash-time referrer recovery

    // Documents, not Caches: Caches can be purged before the crash report (which lives there) is
    // processed. SessionReplayFrames uses Documents for the same reason.
    private static var persistedReferrerStateFilePath: String? {
        guard let documents = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
        else { return nil }
        return (documents as NSString).appendingPathComponent(kNRMA_LastKnownView_fileName)
    }

    // The previous launch's file, moved into memory before this launch first writes its own. Crash
    // processing runs asynchronously at startup and can lose the race to the first view appearing, so
    // it reads this copy, never the live file.
    private static let launchStateLock = NRMAUnfairLock()
    private static var previousLaunchCaptured = false
    private static var previousLaunchState: [String: Any]?

    /// Once per process: moves the persisted file into `previousLaunchState` and deletes it, so a clean
    /// exit never leaves a view for a later crash to be misattributed to.
    private static func capturePreviousLaunchState() {
        launchStateLock.withLock {
            guard !previousLaunchCaptured else { return }
            previousLaunchCaptured = true
            previousLaunchState = persistedState()
            if let path = persistedReferrerStateFilePath { try? FileManager.default.removeItem(atPath: path) }
        }
    }

    /// Makes the next capture run again, as on a fresh launch. Tests only.
    static func resetPreviousLaunchCaptureForTesting() {
        launchStateLock.withLock {
            previousLaunchCaptured = false
            previousLaunchState = nil
        }
    }

    private static var capturedPreviousLaunchState: [String: Any]? {
        capturePreviousLaunchState()
        return launchStateLock.withLock { previousLaunchState }
    }

    // Held from snapshot to write, so writes reach disk in snapshot order: a manual setCurrentView: off
    // the main thread would otherwise race a main-thread transition and could leave the older state.
    // Taken before `lock`, never inside it.
    private let persistLock = NRMAUnfairLock()

    // Written synchronously after every transition and visit close: a crash-time hook could not capture
    // this without the signal-handler reentrancy hazard this design avoids.
    private func persistCurrentReferrerState() {
        Self.capturePreviousLaunchState()
        persistLock.withLock { writeReferrerStateLocked() }
    }

    private func writeReferrerStateLocked() {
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

    private static func persistedState() -> [String: Any]? {
        guard let path = persistedReferrerStateFilePath else { return nil }
        return NSDictionary(contentsOfFile: path) as? [String: Any]
    }

    /// `referrerAttributes()` as this launch last persisted it. Nil if nothing was persisted.
    static func persistedReferrerAttributes() -> [String: String]? {
        referrerAttributes(in: persistedState())
    }

    /// `persistedReferrerAttributes()` as the previous launch left it, for its crash report. Nil if it
    /// persisted nothing (crash before any view appeared) or after `discardPreviousLaunchState()`, and
    /// when neither Mobile Views flag is on, as for `crashedVisitEvents`.
    static func previousLaunchReferrerAttributes() -> [String: String]? {
        guard NRMobileViewEmitter.isViewTrackingEnabled else { return nil }
        return referrerAttributes(in: capturedPreviousLaunchState)
    }

    /// Drops the previous launch's state once its crash (if any) has been processed.
    static func discardPreviousLaunchState() {
        capturePreviousLaunchState()
        launchStateLock.withLock { previousLaunchState = nil }
    }

    private static func referrerAttributes(in persisted: [String: Any]?) -> [String: String]? {
        let state = persisted ?? [:]
        var referrer: [String: String] = [:]
        for key in [currentViewKey, currentViewIdKey, previousViewKey, previousViewIdKey] {
            if let value = state[key] as? String, !value.isEmpty { referrer[key] = value }
        }
        return referrer.isEmpty ? nil : referrer
    }

    /// MobileView events for the visits open at the crash, each ended at `crashTimeMs` (epoch ms): its
    /// `timestamp` and the end of its `timeVisibleMs`. `sessionStartMs` gives `timeSinceLoad`, omitted
    /// when not positive. Visits whose `viewInstanceId` already has a MobileView in `events` are left
    /// out. Empty when neither Mobile Views flag is on. Reads this launch's file unless
    /// `fromPreviousLaunch`, which crash processing passes.
    static func crashedVisitEvents(endingAt crashTimeMs: Double,
                                   sessionStartMs: Double,
                                   excludingEventsIn events: [Any]?,
                                   fromPreviousLaunch: Bool = false) -> [[String: Any]] {
        guard NRMobileViewEmitter.isViewTrackingEnabled else { return [] }
        let state = fromPreviousLaunch ? capturedPreviousLaunchState : persistedState()
        guard let openVisits = state?[persistedOpenVisitsKey] as? [Any], !openVisits.isEmpty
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

    /// Deletes this launch's persisted file. Tests only; production clears via `capturePreviousLaunchState()`.
    static func clearPersistedReferrerAttributes() {
        guard let path = persistedReferrerStateFilePath else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    // MARK: - Timing

    /// The current view, its two timing origins (load start, appear) and referrer, copied so
    /// MobileViewTiming records events with `lock` released.
    func snapshotForTiming() -> NRMAViewTimingSnapshot {
        lock.withLock {
            NRMAViewTimingSnapshot(viewName: currentViewName,
                                   viewInstanceId: currentViewInstanceId,
                                   previousView: previousViewName,
                                   appearTime: currentViewAppearTime,
                                   loadStartTime: currentViewLoadStartTime,
                                   // A visit closed at background leaves nothing to measure from, and
                                   // time since appear would include the background.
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

/// A non-recursive `os_unfair_lock`, heap-allocated because one stored inline in a Swift class may be
/// moved, which the lock does not permit.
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
