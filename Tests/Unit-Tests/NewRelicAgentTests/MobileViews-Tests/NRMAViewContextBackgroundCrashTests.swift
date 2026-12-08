//
//  NRMAViewContextBackgroundCrashTests.swift
//  NewRelicAgent
//
//  NR-638111: what currentView / previousView events carry once the app is backgrounded, and what a
//  crash that happens while backgrounded is decorated with on next launch.
//
//  Background ends every open visit, so each screen's MobileView event is sent and its timeVisibleMs
//  leaves out the time spent in the background. Ending the visit must not change which screen the
//  view context names, though. Requests, request errors, handled exceptions and breadcrumbs recorded
//  in the background, and a crash in the background, all describe the screen the user left the app
//  on. That is the screen they were last looking at, and the instance id of the visit that just
//  closed, which joins back to its MobileView event.
//
//  Each case goes through the entry points the agent itself calls:
//    - simulateDidEnterBackground() does what -[NewRelicAgentInternal applicationDidEnterBackground]
//      does for Mobile Views: the manual flush, then the UIKit flush.
//    - simulateWillEnterForeground() does what -applicationWillEnterForeground does.
//    - NRMAViewContext.persistedReferrerAttributes() is exactly what NRMAExceptionHandlerManager
//      merges into the MobileCrash session attributes on next launch.
//    - NRMAViewContext.mergeReferrerAttributes(into:) is exactly what MobileRequest,
//      MobileRequestError, handled exceptions and breadcrumbs are decorated through.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
import UIKit
import ObjectiveC
@testable import NewRelic

// Captures the manual producer's events instead of sending them to an analytics controller that
// tests do not have.
final class NRMABackgroundRecordingViewContext: NRMAViewContext {
    var recorded: [[String: String]] = []

    override func recordMobileView(_ name: String,
                                   viewClass: String?,
                                   uiFramework: String?,
                                   instanceId: String,
                                   previousView: String?,
                                   previousViewInstanceId: String?,
                                   timeVisibleMs: Double?,
                                   customAttrs: [String: Any]?) {
        recorded.append(["viewName": name,
                         "viewInstanceId": instanceId,
                         "previousView": previousView ?? "",
                         "previousViewInstanceId": previousViewInstanceId ?? ""])
    }
}

// Plain screens, named by class the way the UIKit producer names them. The explicit runtime names keep
// viewName and viewClass free of the test module's prefix.
@objc(NRMABgListScreen) final class NRMABgListScreen: UIViewController {}
@objc(NRMABgDetailScreen) final class NRMABgDetailScreen: UIViewController {}
@objc(NRMABgSheetScreen) final class NRMABgSheetScreen: UIViewController {}

final class NRMAViewContextBackgroundCrashTests: XCTestCase {

    // The UIKit producer is UIViewController swizzling, which is process-wide and installed once. Left
    // in place it would open visits for every controller later suites put in a window -- they do not
    // expect a tracker, and NRMAWebViewPresenceTests fails. So this class installs the tracker's
    // lifecycle methods for its own run only and hands UIKit's back afterwards.
    private static let lifecycleSelectors: [Selector] = [
        #selector(UIViewController.viewDidLoad),
        #selector(UIViewController.viewDidAppear(_:)),
        #selector(UIViewController.viewWillDisappear(_:)),
        #selector(UIViewController.viewDidDisappear(_:)),
    ]
    private static var uiKitIMPs: [IMP?] = [nil, nil, nil, nil]
    private static var trackerIMPs: [IMP?] = [nil, nil, nil, nil]

    private static func lifecycleMethod(_ index: Int) -> Method {
        class_getInstanceMethod(UIViewController.self, lifecycleSelectors[index])!
    }

    private static func install(_ imps: [IMP?]) {
        for (index, imp) in imps.enumerated() {
            if let imp = imp { method_setImplementation(lifecycleMethod(index), imp) }
        }
    }

    override class func setUp() {
        super.setUp()
        let before = lifecycleSelectors.indices.map { method_getImplementation(lifecycleMethod($0)) }
        NRMAMobileViewTracker.shared.start()
        for index in lifecycleSelectors.indices {
            let now = method_getImplementation(lifecycleMethod(index))
            // start() is once per process. On a repeat run it changes nothing, and the tracker's
            // methods are the ones captured the first time.
            if now != before[index] {
                uiKitIMPs[index] = before[index]
                trackerIMPs[index] = now
            }
        }
        if trackerIMPs[0] != nil { install(trackerIMPs) }
    }

    override class func tearDown() {
        if uiKitIMPs[0] != nil { install(uiKitIMPs) }
        super.tearDown()
    }

    private var window: UIWindow!
    private var shown: [UIViewController] = []

    override func setUp() {
        super.setUp()
        NewRelic.enableFeatures([.NRFeatureFlag_AutomaticMobileViews, .NRFeatureFlag_ManualMobileViews])
        resetSharedContext()
        NRMAViewContext.clearPersistedReferrerAttributes()

        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.isHidden = false
        shown = []
    }

    override func tearDown() {
        // Leave nothing on the tracker's on-screen list for the next case.
        for vc in shown.reversed() {
            vc.view.removeFromSuperview()
        }
        shown = []
        window = nil
        resetSharedContext()
        NRMAViewContext.clearPersistedReferrerAttributes()
        NewRelic.disableFeatures([.NRFeatureFlag_AutomaticMobileViews, .NRFeatureFlag_ManualMobileViews])
        super.tearDown()
    }

    // The UIKit producer reports to the shared context, which other suites also drive, so it is
    // returned to its initial state rather than replaced.
    private func resetSharedContext() {
        NRMAViewContext.shared.resetForTesting()
    }

    // MARK: - Driving the producers

    // Adding a controller's view to a visible window is enough: UIKit sends viewDidAppear: itself, and
    // removing it sends viewDidDisappear:. Calling those directly as well would report every screen twice.
    @discardableResult
    private func appear(_ screenClass: UIViewController.Type) -> UIViewController {
        let before = NRMAViewContext.shared.visibleViewCountForTesting
        let vc = (screenClass as NSObject.Type).init() as! UIViewController
        vc.view.frame = window.bounds
        window.addSubview(vc.view)
        shown.append(vc)
        let after = NRMAViewContext.shared.visibleViewCountForTesting
        XCTAssertEqual(after, before + 1, "expected exactly one appearance of \(screenClass)")
        return vc
    }

    // Pushed past: still loaded, no longer visible.
    private func cover(_ vc: UIViewController) {
        vc.view.removeFromSuperview()
        shown.removeAll { $0 === vc }
    }

    private func simulateDidEnterBackground() {
        // Same calls, same order, as -[NewRelicAgentInternal applicationDidEnterBackground].
        NRMAViewContext.shared.flushCurrentManualViewOnBackground()
        NRMAMobileViewTracker.shared.flushOpenVisitsOnBackground()
    }

    private func simulateWillEnterForeground() {
        NRMAMobileViewTracker.shared.reopenOpenVisitsOnForeground()
    }

    private func live() -> [String: Any] {
        NRMAViewContext.shared.referrerAttributes()
    }

    // What a MobileRequest recorded right now would be decorated with.
    private func requestDecoration() -> [String: Any] {
        NRMAViewContext.mergeReferrerAttributes(into: [:]) ?? [:]
    }

    // Bridged, so dictionaries compare the way XCTAssertEqualObjects compared them.
    private func bridged(_ dictionary: [String: Any]) -> NSDictionary {
        dictionary as NSDictionary
    }

    private func bridged(_ dictionary: [String: String]?) -> NSDictionary? {
        dictionary.map { $0 as NSDictionary }
    }

    // MARK: - UIKit: one screen on top (List pushed to Detail)

    func testUIKitSingleScreenBackgroundKeepsCurrentAndPreviousView() {
        let list = appear(NRMABgListScreen.self)
        cover(list)
        appear(NRMABgDetailScreen.self)
        let before = live()

        simulateDidEnterBackground()

        XCTAssertEqual(bridged(live()), bridged(before), "background changed the view context")
        XCTAssertEqual(requestDecoration()["currentView"] as? String, "NRMABgDetailScreen")
        XCTAssertEqual(requestDecoration()["previousView"] as? String, "NRMABgListScreen")
    }

    func testUIKitSingleScreenCrashAfterBackgroundReportsScreenLeftOn() {
        let list = appear(NRMABgListScreen.self)
        cover(list)
        appear(NRMABgDetailScreen.self)
        let before = live()

        simulateDidEnterBackground()

        XCTAssertEqual(bridged(NRMAViewContext.persistedReferrerAttributes()), bridged(before))
    }

    // MARK: - UIKit: two screens open at once (a sheet over Detail)

    // A page sheet does not end the visit of the screen beneath it, so both are open at background.
    func testUIKitSheetBackgroundKeepsTheSheetCurrent() {
        appear(NRMABgDetailScreen.self)
        appear(NRMABgSheetScreen.self)
        let before = live()
        XCTAssertEqual(before["currentView"] as? String, "NRMABgSheetScreen")
        XCTAssertEqual(before["previousView"] as? String, "NRMABgDetailScreen")

        simulateDidEnterBackground()

        XCTAssertEqual(live()["currentView"] as? String, "NRMABgSheetScreen",
                       "background made the screen under the sheet current: \(live())")
        XCTAssertEqual(live()["previousView"] as? String, "NRMABgDetailScreen",
                       "background made the sheet its own screen's referrer: \(live())")
        XCTAssertEqual(live()["currentViewInstanceId"] as? String, before["currentViewInstanceId"] as? String)
    }

    func testUIKitSheetRequestInBackgroundIsDecoratedWithTheSheet() {
        appear(NRMABgDetailScreen.self)
        appear(NRMABgSheetScreen.self)

        simulateDidEnterBackground()

        XCTAssertEqual(requestDecoration()["currentView"] as? String, "NRMABgSheetScreen",
                       "\(requestDecoration())")
    }

    func testUIKitSheetCrashAfterBackgroundReportsTheSheet() {
        appear(NRMABgDetailScreen.self)
        appear(NRMABgSheetScreen.self)
        let before = live()

        simulateDidEnterBackground()

        XCTAssertEqual(bridged(NRMAViewContext.persistedReferrerAttributes()), bridged(before),
                       "next-launch MobileCrash would carry \(String(describing: NRMAViewContext.persistedReferrerAttributes()))")
    }

    func testUIKitSheetForegroundReopensTheSheetWithANewVisit() {
        appear(NRMABgDetailScreen.self)
        appear(NRMABgSheetScreen.self)
        let closedVisit = live()["currentViewInstanceId"] as? String

        simulateDidEnterBackground()
        simulateWillEnterForeground()

        XCTAssertEqual(live()["currentView"] as? String, "NRMABgSheetScreen")
        XCTAssertEqual(live()["previousView"] as? String, "NRMABgDetailScreen")
        XCTAssertNotNil(live()["currentViewInstanceId"])
        XCTAssertNotEqual(live()["currentViewInstanceId"] as? String, closedVisit,
                          "foreground must open a new visit")
    }

    // MARK: - UIKit: the visit really is over

    // A mark is measured from the start of the current visit. In the background there is none: the visit
    // ended when the app left, its event is already sent, and a mark now would count background time.
    func testMarkInBackgroundHasNoOpenVisitToMeasureFrom() {
        appear(NRMABgDetailScreen.self)

        simulateDidEnterBackground()

        XCTAssertFalse(NRMAViewContext.shared.snapshotForTiming().hasCurrentView,
                       "a timing mark in the background would attach to a visit that has already ended")
    }

    // MARK: - Manual setCurrentView:

    func testManualBackgroundKeepsCurrentAndPreviousView() {
        let context = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: nil, uiFramework: nil, attributes: nil)
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)
        let before = context.referrerAttributes()

        context.flushCurrentManualViewOnBackground()

        XCTAssertEqual(bridged(context.referrerAttributes()), bridged(before),
                       "background changed the view context to \(context.referrerAttributes())")
        // The visit itself was still reported, under the id the context keeps naming.
        XCTAssertEqual(context.recorded.count, 2)
        XCTAssertEqual(context.recorded.last?["viewName"], "Checkout")
        XCTAssertEqual(context.recorded.last?["viewInstanceId"], before["currentViewInstanceId"] as? String)
    }

    func testManualCrashAfterBackgroundReportsLastView() {
        let context = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: nil, uiFramework: nil, attributes: nil)
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)
        let before = context.referrerAttributes()

        context.flushCurrentManualViewOnBackground()

        XCTAssertEqual(bridged(NRMAViewContext.persistedReferrerAttributes()), bridged(before),
                       "next-launch MobileCrash would carry \(String(describing: NRMAViewContext.persistedReferrerAttributes()))")
    }

    // After a round trip through the background, the next manual screen was still navigated to from the
    // one the user left on.
    func testManualNextViewAfterBackgroundKeepsItsReferrer() {
        let context = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)
        let checkoutVisit = context.referrerAttributes()["currentViewInstanceId"] as? String

        context.flushCurrentManualViewOnBackground()
        context.setCurrentManualView("Receipt", viewClass: nil, uiFramework: nil, attributes: nil)

        XCTAssertEqual(context.referrerAttributes()["previousView"] as? String, "Checkout",
                       "\(context.referrerAttributes())")
        XCTAssertEqual(context.referrerAttributes()["previousViewInstanceId"] as? String, checkoutVisit)
    }

    func testManualVisitClosedAtBackgroundIsNotReportedAgain() {
        let context = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        context.flushCurrentManualViewOnBackground()
        context.flushCurrentManualViewOnBackground()
        context.setCurrentManualView("Receipt", viewClass: nil, uiFramework: nil, attributes: nil)
        context.transition(toView: "Home", instanceId: "ID-HOME",
                           appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")

        let names = context.recorded.map { $0["viewName"] }
        XCTAssertEqual(names, ["Checkout", "Receipt"], "one event per visit")
    }

    func testAutomaticScreenAfterBackgroundNamesTheManualViewAsReferrer() {
        let context = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        context.flushCurrentManualViewOnBackground()
        context.transition(toView: "Home", instanceId: "ID-HOME",
                           appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")

        XCTAssertEqual(context.referrerAttributes()["previousView"] as? String, "Checkout",
                       "\(context.referrerAttributes())")
        XCTAssertEqual(context.recorded.count, 1, "the closed visit was reported again: \(context.recorded)")
    }

    // MARK: - SwiftUI: each view hears the background notification on its own

    // Every .NRMobileView modifier closes its own visit from its own didEnterBackground subscription, in an
    // order the agent does not control. A sheet and the view it covers must end the same either way.
    private func assertSwiftUISheetBackgroundClosingSheetFirst(_ sheetFirst: Bool) {
        let context = NRMABackgroundRecordingViewContext()
        let now = NRMAViewContext.monotonicNow()
        context.transition(toView: "Settings", instanceId: "ID-SETTINGS", appearTime: now, platform: "SwiftUI")
        context.transition(toView: "EditProfile", instanceId: "ID-EDIT", appearTime: now, platform: "SwiftUI")
        let before = context.referrerAttributes()

        if sheetFirst {
            context.viewDidDisappearNamed("EditProfile", instanceId: "ID-EDIT", departure: .background)
            context.viewDidDisappearNamed("Settings", instanceId: "ID-SETTINGS", departure: .background)
        } else {
            context.viewDidDisappearNamed("Settings", instanceId: "ID-SETTINGS", departure: .background)
            context.viewDidDisappearNamed("EditProfile", instanceId: "ID-EDIT", departure: .background)
        }
        drainMainQueue()

        let label = "sheetFirst=\(sheetFirst ? 1 : 0)"
        XCTAssertEqual(bridged(context.referrerAttributes()), bridged(before), label)
        XCTAssertEqual(bridged(NRMAViewContext.persistedReferrerAttributes()), bridged(before), label)
        XCTAssertFalse(context.snapshotForTiming().hasCurrentView)
    }

    func testSwiftUISheetBackgroundClosingTheSheetFirst() {
        assertSwiftUISheetBackgroundClosingSheetFirst(true)
    }

    func testSwiftUISheetBackgroundClosingThePresenterFirst() {
        assertSwiftUISheetBackgroundClosingSheetFirst(false)
    }

    // MARK: - Crash in the foreground

    // NRMAViewContext.persistedReferrerAttributes() is what the next launch's MobileCrash carries, read at
    // the instant the process died.

    func testForegroundCrashOnPushedScreen() {
        let list = appear(NRMABgListScreen.self)
        cover(list)
        appear(NRMABgDetailScreen.self)

        let crash = NRMAViewContext.persistedReferrerAttributes()
        XCTAssertEqual(bridged(crash), bridged(live()))
        XCTAssertEqual(crash?["currentView"], "NRMABgDetailScreen")
        XCTAssertEqual(crash?["previousView"], "NRMABgListScreen")
    }

    func testForegroundCrashWithSheetUp() {
        appear(NRMABgDetailScreen.self)
        appear(NRMABgSheetScreen.self)

        let crash = NRMAViewContext.persistedReferrerAttributes()
        XCTAssertEqual(crash?["currentView"], "NRMABgSheetScreen")
        XCTAssertEqual(crash?["previousView"], "NRMABgDetailScreen")
    }

    // A page sheet's presenter gets no viewDidAppear: when the sheet goes; the context resurfaces it on
    // the next main-queue turn.
    func testForegroundCrashAfterSheetDismissed() {
        let context: NRMAViewContext = NRMABackgroundRecordingViewContext()
        let now = NRMAViewContext.monotonicNow()
        context.transition(toView: "Detail", instanceId: "ID-D", appearTime: now, platform: "UIKit")
        context.transition(toView: "Sheet", instanceId: "ID-S", appearTime: now, platform: "UIKit")

        context.viewDidDisappearNamed("Sheet", instanceId: "ID-S", departure: .leaving)
        let sameTurn = NRMAViewContext.persistedReferrerAttributes()
        drainMainQueue()
        let crash = NRMAViewContext.persistedReferrerAttributes()

        XCTAssertEqual(sameTurn?["currentView"], "Sheet", "a crash in the dismissal's own turn")
        XCTAssertEqual(crash?["currentView"], "Detail")
        XCTAssertEqual(crash?["currentViewInstanceId"], "ID-D")
        XCTAssertEqual(crash?["previousView"], "Sheet")
    }

    func testForegroundCrashAfterPop() {
        let context: NRMAViewContext = NRMABackgroundRecordingViewContext()
        let now = NRMAViewContext.monotonicNow()
        context.transition(toView: "List", instanceId: "ID-L", appearTime: now, platform: "UIKit")
        context.viewDidDisappearNamed("List", instanceId: "ID-L", departure: .covered)
        context.transition(toView: "Detail", instanceId: "ID-D", appearTime: now, platform: "UIKit")

        context.viewDidDisappearNamed("Detail", instanceId: "ID-D", departure: .leaving)
        context.transition(toView: "List", instanceId: "ID-L2", appearTime: now, platform: "UIKit")
        drainMainQueue()

        let crash = NRMAViewContext.persistedReferrerAttributes()
        XCTAssertEqual(crash?["currentView"], "List")
        XCTAssertEqual(crash?["currentViewInstanceId"], "ID-L2")
        XCTAssertEqual(crash?["previousView"], "Detail")
        XCTAssertEqual(crash?["previousViewInstanceId"], "ID-D")
    }

    // A transition happens at viewDidAppear:, so a screen that dies while it is being built is not yet
    // the current view.
    func testCrashWhileNextScreenLoadsNamesTheScreenBeforeIt() {
        appear(NRMABgListScreen.self)
        let detail = NRMABgDetailScreen()
        detail.loadViewIfNeeded()

        XCTAssertEqual(NRMAViewContext.persistedReferrerAttributes()?["currentView"], "NRMABgListScreen")
    }

    func testForegroundCrashOnManualView() {
        let context: NRMAViewContext = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: nil, uiFramework: nil, attributes: nil)
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        let crash = NRMAViewContext.persistedReferrerAttributes()
        XCTAssertEqual(bridged(crash), bridged(context.referrerAttributes()))
        XCTAssertEqual(crash?["currentView"], "Checkout")
        XCTAssertEqual(crash?["previousView"], "Cart")
    }

    func testForegroundCrashOnAutomaticScreenAfterManualView() {
        let context: NRMAViewContext = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)
        context.transition(toView: "Home", instanceId: "ID-HOME", appearTime: NRMAViewContext.monotonicNow(),
                           platform: "UIKit")

        let crash = NRMAViewContext.persistedReferrerAttributes()
        XCTAssertEqual(crash?["currentView"], "Home")
        XCTAssertEqual(crash?["previousView"], "Checkout")
    }

    // MARK: - Crash after returning to the foreground

    func testCrashAfterForegroundCarriesTheReopenedVisit() {
        appear(NRMABgDetailScreen.self)
        let closedVisit = live()["currentViewInstanceId"] as? String

        simulateDidEnterBackground()
        simulateWillEnterForeground()

        let crash = NRMAViewContext.persistedReferrerAttributes()
        XCTAssertEqual(bridged(crash), bridged(live()))
        XCTAssertNotEqual(crash?["currentViewInstanceId"], closedVisit)
    }

    func testCrashAfterForegroundWithSheetReportsTheSheet() {
        appear(NRMABgDetailScreen.self)
        appear(NRMABgSheetScreen.self)

        simulateDidEnterBackground()
        simulateWillEnterForeground()

        let crash = NRMAViewContext.persistedReferrerAttributes()
        XCTAssertEqual(crash?["currentView"], "NRMABgSheetScreen", "\(String(describing: crash))")
        XCTAssertEqual(crash?["previousView"], "NRMABgDetailScreen", "\(String(describing: crash))")
    }

    // Foreground re-opens nothing for a manual view: it is current again only when the app next calls
    // setCurrentView:.
    func testManualCrashAfterForegroundReportsTheManualView() {
        let context: NRMAViewContext = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: nil, uiFramework: nil, attributes: nil)
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        context.flushCurrentManualViewOnBackground()
        simulateWillEnterForeground()

        let crash = NRMAViewContext.persistedReferrerAttributes()
        XCTAssertEqual(crash?["currentView"], "Checkout", "\(String(describing: crash))")
        XCTAssertEqual(crash?["previousView"], "Cart", "\(String(describing: crash))")
    }

    // MARK: - The crashed visit's MobileView, sent with the crash on next launch

    // What NRMACrashDataWriter appends to the crash's events, for a crash `afterMs` from now.
    private func crashedVisits(after afterMs: Double, events: [Any]? = nil) -> [[String: Any]] {
        let crashMs = Date().timeIntervalSince1970 * 1000.0 + afterMs
        return NRMAViewContext.crashedVisitEvents(endingAt: crashMs, sessionStartMs: crashMs - 60000,
                                                  excludingEventsIn: events)
    }

    func testCrashedUIKitVisitIsSentAndJoinsTheCrash() {
        let list = appear(NRMABgListScreen.self)
        cover(list)
        appear(NRMABgDetailScreen.self)
        let crash = NRMAViewContext.persistedReferrerAttributes()

        let visits = crashedVisits(after: 1500)

        XCTAssertEqual(visits.count, 1, "\(visits)")
        let visit = visits.first ?? [:]
        XCTAssertEqual(visit["eventType"] as? String, "MobileView")
        XCTAssertEqual(visit["viewName"] as? String, "NRMABgDetailScreen")
        XCTAssertEqual(visit["viewInstanceId"] as? String, crash?["currentViewInstanceId"])
        XCTAssertEqual(visit["previousView"] as? String, "NRMABgListScreen")
        XCTAssertEqual(visit["previousViewInstanceId"] as? String, crash?["previousViewInstanceId"])
        XCTAssertEqual(visit["uiFramework"] as? String, "UIKit")
        XCTAssertEqual(visit["isTopLevelView"] as? NSNumber, NSNumber(value: true))
        XCTAssertNotNil(visit["loadTimeMs"])
        XCTAssertEqual((visit["timeVisibleMs"] as? NSNumber)?.doubleValue ?? 0, 1500, accuracy: 100)
        XCTAssertEqual((visit["timeSinceLoad"] as? NSNumber)?.doubleValue ?? 0, 60, accuracy: 0.01)
    }

    func testCrashWithSheetUpSendsBothOpenVisits() {
        appear(NRMABgDetailScreen.self)
        appear(NRMABgSheetScreen.self)
        let crash = NRMAViewContext.persistedReferrerAttributes()

        let visits = crashedVisits(after: 500)

        XCTAssertEqual(visits.map { $0["viewName"] as? String }, ["NRMABgDetailScreen", "NRMABgSheetScreen"])
        XCTAssertEqual(visits.last?["viewInstanceId"] as? String, crash?["currentViewInstanceId"])
        XCTAssertEqual(visits.first?["viewInstanceId"] as? String, crash?["previousViewInstanceId"])
    }

    func testVisitThatEndedBeforeTheCrashIsNotSentAgain() {
        let list = appear(NRMABgListScreen.self)
        cover(list)

        XCTAssertEqual(crashedVisits(after: 0) as NSArray, NSArray(), "List's visit already sent its event")
    }

    func testCrashInBackgroundSendsNoVisit() {
        appear(NRMABgDetailScreen.self)
        appear(NRMABgSheetScreen.self)

        simulateDidEnterBackground()

        XCTAssertEqual(crashedVisits(after: 0) as NSArray, NSArray(), "background already sent every visit")
    }

    func testCrashAfterForegroundSendsTheReopenedVisit() {
        appear(NRMABgDetailScreen.self)
        simulateDidEnterBackground()
        simulateWillEnterForeground()

        let visits = crashedVisits(after: 0)

        XCTAssertEqual(visits.count, 1)
        XCTAssertEqual(visits.first?["viewInstanceId"] as? String, live()["currentViewInstanceId"] as? String)
        XCTAssertEqual(visits.first?["loadTimeUnavailableReason"] as? String, "noConstructionObserved")
    }

    func testCrashedVisitAlreadyAmongTheCrashEventsIsNotSentTwice() throws {
        appear(NRMABgDetailScreen.self)
        let visit = try XCTUnwrap(live()["currentViewInstanceId"] as? String)

        let events: [Any] = [["eventType": "MobileView", "viewInstanceId": visit]]

        XCTAssertEqual(crashedVisits(after: 0, events: events) as NSArray, NSArray())
    }

    func testCrashedManualVisitIsSent() {
        let context: NRMAViewContext = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: nil, uiFramework: nil, attributes: nil)
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: "ReactNative",
                                     attributes: ["step": NSNumber(value: 2), "when": NSDate()])
        let crash = NRMAViewContext.persistedReferrerAttributes()

        let visits = crashedVisits(after: 250)

        XCTAssertEqual(visits.count, 1, "\(visits)")
        let visit = visits.first ?? [:]
        XCTAssertEqual(visit["viewName"] as? String, "Checkout")
        XCTAssertEqual(visit["viewClass"] as? String, "Checkout")
        XCTAssertEqual(visit["uiFramework"] as? String, "ReactNative")
        XCTAssertEqual(visit["viewInstanceId"] as? String, crash?["currentViewInstanceId"])
        XCTAssertEqual(visit["previousView"] as? String, "Cart")
        XCTAssertEqual(visit["step"] as? NSNumber, NSNumber(value: 2))
        XCTAssertNil(visit["when"], "a value a plist cannot hold is dropped, not the whole file")
        XCTAssertEqual((visit["timeVisibleMs"] as? NSNumber)?.doubleValue ?? 0, 250, accuracy: 100)
    }

    func testManualVisitClosedAtBackgroundIsNotSentWithTheCrash() {
        let context: NRMAViewContext = NRMABackgroundRecordingViewContext()
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        context.flushCurrentManualViewOnBackground()

        XCTAssertEqual(crashedVisits(after: 0) as NSArray, NSArray())
        XCTAssertEqual(NRMAViewContext.persistedReferrerAttributes()?["currentView"], "Checkout")
    }

    func testCrashedVisitIsNotSentWithMobileViewsOff() {
        appear(NRMABgDetailScreen.self)

        NewRelic.disableFeatures([.NRFeatureFlag_AutomaticMobileViews, .NRFeatureFlag_ManualMobileViews])

        XCTAssertEqual(crashedVisits(after: 0) as NSArray, NSArray())
    }

    // The open visits share the file with the referrer, and only the referrer decorates the crash.
    func testOpenVisitsStayOutOfTheCrashAttributes() {
        appear(NRMABgDetailScreen.self)

        XCTAssertEqual(bridged(NRMAViewContext.persistedReferrerAttributes()), bridged(live()))
    }

    // A file written by an agent without open visits, read by one with them.
    func testReferrerOnlyFileStillDecoratesTheCrash() {
        let referrer = ["currentView": "Detail", "currentViewInstanceId": "ID-D"]
        let documents = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first!
        let path = (documents as NSString).appendingPathComponent("NRMALastKnownView.plist")
        (referrer as NSDictionary).write(toFile: path, atomically: true)

        XCTAssertEqual(NRMAViewContext.persistedReferrerAttributes(), referrer)
        XCTAssertEqual(crashedVisits(after: 0) as NSArray, NSArray())
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1.0)
    }
}
