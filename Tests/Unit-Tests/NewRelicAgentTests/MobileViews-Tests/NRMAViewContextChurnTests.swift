//
//  NRMAViewContextChurnTests.swift
//  NewRelicAgent
//
//  How NRMAViewContext behaves under the rapid appear/disappear pattern SwiftUI produces on a
//  TabView switch: onAppear for the incoming tab, onDisappear for that same view 8-16ms later, then
//  onAppear again with a new identity.
//
//  The context used to suppress re-appearance synthesis when the departing view had been visible for
//  less than a 100ms minimum dwell, on the grounds that such a pair was construction churn and
//  synthesizing from it manufactured a back-navigation the user never performed. That threshold has
//  been removed: the agent no longer decides which appearances were real, so a disappearance
//  synthesizes from whatever it uncovered however briefly the departing view was on screen. The
//  consequence is an extra `reappeared` row per tab switch, which is deliberate -- these tests pin it
//  so it cannot be reintroduced as a threshold by accident.
//
//  Also covers the stack-leak bug found alongside it: synthesizing a re-appearance overwrote the
//  uncovered entry's instanceId with a fresh UUID, but that id is the key removeVisibleViewLocked
//  matches on and only the producer knows it. The entry became unremovable, so a screen the user had
//  left could be "uncovered" and resurrected minutes later, stealing the referrer of whatever
//  appeared next. Observed: ChartsView resurrected 3.3s after the tab bar was dismissed, twice.
//
//  Each test drives its own NRMAViewContext instance rather than the singleton, so a leaked stack
//  entry cannot cross from one case into the next -- which is the very failure mode under test.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

// Overrides the context's own reporting hook for a completed manual visit, so a test can capture what
// it reports rather than it going to an analytics controller that tests do not have.
private final class NRMARecordingViewContext: NRMAViewContext {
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
                         "viewClass": viewClass ?? "",
                         "uiFramework": uiFramework ?? "",
                         "viewInstanceId": instanceId,
                         "previousView": previousView ?? ""])
    }
}

final class NRMAViewContextChurnTests: XCTestCase {

    private var context: NRMAViewContext!

    override func setUp() {
        super.setUp()
        context = NRMAViewContext()
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
    }

    override func tearDown() {
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        context = nil
        super.tearDown()
    }

    // MARK: - Helpers

    // appearTime comes from monotonicNow() because that is the clock the context documents for every
    // view timestamp; a wall-clock value has an unrelated epoch and is not interchangeable with it.
    private func appear(_ name: String, instance instanceId: String) {
        context.transition(toView: name,
                           instanceId: instanceId,
                           appearTime: NRMAViewContext.monotonicNow(),
                           platform: "SwiftUI")
    }

    private func currentView() -> String? {
        context.referrerAttributes()["currentView"] as? String
    }

    private func previousView() -> String? {
        context.referrerAttributes()["previousView"] as? String
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1.0)
    }

    // MARK: - The stack must not leak resurrected entries

    // After a screen is resurrected by synthesis, its own later disappearance must still remove it.
    func testResurrectedViewIsStillRemovableByItsOriginalInstanceId() {
        appear("Dashboard", instance: "ID-DASH")
        appear("Charts", instance: "ID-CHARTS")

        // Charts going away uncovers Dashboard, which synthesizes a re-appearance.
        context.viewDidDisappearNamed("Charts", instanceId: "ID-CHARTS")
        XCTAssertEqual(currentView(), "Dashboard",
                       "the uncovered screen must become current -- this is the synthesis working")

        // Dashboard now really goes away, reporting the id it was pushed with. If synthesis replaced
        // that key, this removal silently does nothing and the entry is stranded.
        context.viewDidDisappearNamed("Dashboard", instanceId: "ID-DASH")

        // Nothing should remain to uncover. A stranded Dashboard would resurface here instead of
        // Profile staying current.
        appear("Profile", instance: "ID-PROF")
        context.viewDidDisappearNamed("Profile", instanceId: "ID-PROF")

        XCTAssertEqual(currentView(), "Profile",
                       "a screen removed by its original instanceId must not be resurrected later")
    }

    // MARK: - Synthesis is not gated on how long the view was visible

    // The observed TabView pattern: the incoming tab appears and vanishes within milliseconds. With no
    // minimum dwell, that disappearance synthesizes from what it uncovered like any other.
    func testDisappearanceImmediatelyAfterAppearingStillSynthesizes() {
        appear("Dashboard", instance: "ID-DASH")

        appear("Form", instance: "ID-FORM-1")
        // No delay: Form is gone within milliseconds, exactly as SwiftUI reports it.
        context.viewDidDisappearNamed("Form", instanceId: "ID-FORM-1")

        XCTAssertEqual(currentView(), "Dashboard",
                       "a brief visit must synthesize like any other -- no dwell threshold suppresses it")
        XCTAssertEqual(previousView(), "Form",
                       "and the screen just left is its referrer")
    }

    // The same for a view that was on screen long enough that no threshold would ever have applied, so
    // a reintroduced guard cannot pass this suite by making both cases behave alike.
    func testDisappearanceAfterDwellingStillSynthesizes() {
        appear("Dashboard", instance: "ID-DASH")
        appear("Form", instance: "ID-FORM")

        Thread.sleep(forTimeInterval: 0.15)
        context.viewDidDisappearNamed("Form", instanceId: "ID-FORM")

        XCTAssertEqual(currentView(), "Dashboard",
                       "popping back to a SwiftUI view still needs the synthesized appearance")
        XCTAssertEqual(previousView(), "Form",
                       "and the screen just left is its referrer")
    }

    // MARK: - A resurfaced screen keeps its visit's instance id

    // The uncovered entry is a visit that is still open: its producer will report it, under the id it
    // was pushed with. Making it current under a fresh UUID gave the next screen a
    // previousViewInstanceId that no event carries -- observed on 10 of 20 NRTestApp visits.
    func testResurfacedScreenIsCurrentUnderItsOwnInstanceId() {
        appear("Dashboard", instance: "ID-DASH")
        appear("Charts", instance: "ID-CHARTS")

        context.viewDidDisappearNamed("Charts", instanceId: "ID-CHARTS")

        XCTAssertEqual(context.referrerAttributes()["currentViewInstanceId"] as? String, "ID-DASH")
    }

    // MARK: - Controller departures: covered vs leaving
    //
    // A view controller reports viewDidDisappear: *before* the next screen's viewDidAppear:, the reverse
    // of SwiftUI's onAppear/onDisappear. So "the top disappeared" says nothing about what is visible
    // next. Inside a SwiftUI NavigationView the outer host stays on the stack underneath, and both a
    // push and a pop "uncovered" it -- AutoPushedDetailScreen reported SwiftUIContentView as its
    // referrer instead of the screen it was pushed from, and so did every return to that screen.

    // Push: the departing screen is only covered, so it is still the referrer for what appears next.
    func testCoveredDepartureDoesNotResurfaceWhatIsBeneath() {
        appear("List", instance: "ID-LIST")
        appear("Demo", instance: "ID-DEMO")

        context.viewDidDisappearNamed("Demo", instanceId: "ID-DEMO", departure: .covered)
        appear("Detail", instance: "ID-DETAIL")

        XCTAssertEqual(previousView(), "Demo")
        XCTAssertEqual(context.referrerAttributes()["previousViewInstanceId"] as? String, "ID-DEMO")
    }

    // Pop: the uncovered controller's own viewDidAppear: follows in the same main-queue turn, and it
    // must see the screen just left as its referrer, not whatever the stack held further down.
    func testLeavingDepartureYieldsToARealAppearance() {
        appear("List", instance: "ID-LIST")
        appear("Detail", instance: "ID-DETAIL")

        context.viewDidDisappearNamed("Detail", instanceId: "ID-DETAIL", departure: .leaving)
        appear("Demo", instance: "ID-DEMO-2")
        drainMainQueue()

        XCTAssertEqual(currentView(), "Demo")
        XCTAssertEqual(previousView(), "Detail")
    }

    // Pop to something that will not re-announce itself (an untracked NavigationView root, a presenter
    // under a dismissed sheet): the screen beneath does become current, once nothing else has.
    func testLeavingDepartureResurfacesWhenNothingAppears() {
        appear("List", instance: "ID-LIST")
        appear("Detail", instance: "ID-DETAIL")

        context.viewDidDisappearNamed("Detail", instanceId: "ID-DETAIL", departure: .leaving)
        drainMainQueue()

        XCTAssertEqual(currentView(), "List")
        XCTAssertEqual(context.referrerAttributes()["currentViewInstanceId"] as? String, "ID-LIST")
        XCTAssertEqual(previousView(), "Detail")
    }

    // MARK: - A manual view replaced by an automatic screen is reported

    // A manual view's event is emitted when its visit ends. That used to happen only when another
    // setCurrentView: replaced it (or a background flush found it still current) -- an automatic screen
    // appearing overwrote it silently, so the visit was never reported, and yet the new screen still
    // named it as previousView under an id no event carried. Seen as NRTestApp's "Checkout" and
    // ExpensesTracker's "Side Menu".
    func testManualViewReplacedByAnAutomaticScreenIsReported() {
        let context = NRMARecordingViewContext()
        context.transition(toView: "Dashboard", instanceId: "ID-DASH",
                           appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")
        context.setCurrentManualView("Side Menu", viewClass: nil, uiFramework: nil, attributes: nil)
        let manualId = context.referrerAttributes()["currentViewInstanceId"] as? String

        context.transition(toView: "Income", instanceId: "ID-INCOME",
                           appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")

        XCTAssertEqual(context.recorded.count, 1)
        XCTAssertEqual(context.recorded.first?["viewName"], "Side Menu")
        XCTAssertEqual(context.recorded.first?["viewInstanceId"], manualId)
        XCTAssertEqual(context.recorded.first?["previousView"], "Dashboard")
        // And the screen that replaced it names that very visit as its referrer.
        XCTAssertEqual(context.referrerAttributes()["previousView"] as? String, "Side Menu")
        XCTAssertEqual(context.referrerAttributes()["previousViewInstanceId"] as? String, manualId)
    }

    // Once closed out by the automatic screen, the manual visit is over: nothing reports it again.
    func testManualViewClosedByAnAutomaticScreenIsNotReportedTwice() {
        let context = NRMARecordingViewContext()
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)
        context.transition(toView: "Home", instanceId: "ID-HOME",
                           appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")
        context.transition(toView: "Detail", instanceId: "ID-DETAIL",
                           appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")
        context.flushCurrentManualViewOnBackground()

        XCTAssertEqual(context.recorded.count, 1, "one visit, one event: \(context.recorded)")
    }

    // An automatic screen replacing an automatic screen is the tracker's business, not the context's.
    func testAutomaticTransitionsRecordNothingThemselves() {
        let context = NRMARecordingViewContext()
        context.transition(toView: "A", instanceId: "ID-A", appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")
        context.transition(toView: "B", instanceId: "ID-B", appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")

        XCTAssertEqual(context.recorded.count, 0)
    }

    // MARK: - A manual view reports the class and framework it was set with

    // The event for a manual view is emitted by whatever ends its visit, after the next screen is
    // already current. It must still describe the manual view, not the screen that replaced it.
    func testManualViewReplacedByAnAutomaticScreenReportsItsOwnClassAndFramework() {
        let context = NRMARecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: "CartScreen", uiFramework: "ReactNative", attributes: nil)

        context.transition(toView: "Income", instanceId: "ID-INCOME",
                           appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")

        XCTAssertEqual(context.recorded.count, 1)
        XCTAssertEqual(context.recorded.first?["viewClass"], "CartScreen")
        XCTAssertEqual(context.recorded.first?["uiFramework"], "ReactNative")
    }

    func testManualViewReplacedByAnotherReportsItsOwnClassAndFramework() {
        let context = NRMARecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: "CartScreen", uiFramework: "ReactNative", attributes: nil)

        context.setCurrentManualView("Checkout", viewClass: "CheckoutScreen", uiFramework: "Flutter", attributes: nil)

        XCTAssertEqual(context.recorded.count, 1)
        XCTAssertEqual(context.recorded.first?["viewName"], "Cart")
        XCTAssertEqual(context.recorded.first?["viewClass"], "CartScreen")
        XCTAssertEqual(context.recorded.first?["uiFramework"], "ReactNative")
    }

    func testBackgroundFlushReportsTheManualViewsClassAndFramework() {
        let context = NRMARecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: "CartScreen", uiFramework: "ReactNative", attributes: nil)

        context.flushCurrentManualViewOnBackground()

        XCTAssertEqual(context.recorded.count, 1)
        XCTAssertEqual(context.recorded.first?["viewClass"], "CartScreen")
        XCTAssertEqual(context.recorded.first?["uiFramework"], "ReactNative")
    }

    // A manual view with no class of its own is identified by its name. No framework is passed on as
    // none; the emitter reports that as "Manual".
    func testManualViewWithNoClassReportsItsName() {
        let context = NRMARecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: "", uiFramework: nil, attributes: nil)

        context.flushCurrentManualViewOnBackground()

        XCTAssertEqual(context.recorded.first?["viewClass"], "Cart")
        XCTAssertEqual(context.recorded.first?["uiFramework"], "")
    }

    // MARK: - A view replacing itself keeps its referrer

    // The second half of the TabView pattern: Form appears again with a new identity. It must not
    // become its own previousView, which would draw a navigation from a screen to itself.
    func testViewReplacingItselfKeepsItsReferrer() {
        appear("Dashboard", instance: "ID-DASH")
        appear("Form", instance: "ID-FORM-1")
        appear("Form", instance: "ID-FORM-2")

        XCTAssertEqual(currentView(), "Form")
        XCTAssertEqual(previousView(), "Dashboard",
                       "a new instance of the same screen must not overwrite the referrer with itself")
    }
}
