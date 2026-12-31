//
//  NRMAViewContextChurnTests.swift
//  NewRelicAgent
//
//  SwiftUI TabView churn: the incoming tab appears, disappears 8-16ms later, then appears again with
//  a new identity. Synthesis of the uncovered view is no longer gated on a 100ms minimum dwell, so
//  each tab switch yields an extra `reappeared` row, deliberately; these tests keep a threshold out.
//
//  Also pins the stack leak: synthesis used to replace the uncovered entry's instanceId (the key
//  removeVisibleViewLocked matches, known only to the producer) with a fresh UUID, stranding it to be
//  resurrected later and steal the next screen's referrer (ChartsView, 3.3s after the tab bar left).
//
//  Each test uses its own NRMAViewContext so a leaked entry cannot cross into the next case.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

// Captures completed manual visits (tests have no analytics controller).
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

    // monotonicNow() is the context's view clock; wall-clock time has a different epoch.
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

    func testResurrectedViewIsStillRemovableByItsOriginalInstanceId() {
        appear("Dashboard", instance: "ID-DASH")
        appear("Charts", instance: "ID-CHARTS")

        context.viewDidDisappearNamed("Charts", instanceId: "ID-CHARTS")
        XCTAssertEqual(currentView(), "Dashboard",
                       "the uncovered screen must become current -- this is the synthesis working")

        // Removal by the original id; a replaced key would strand Dashboard, to resurface below.
        context.viewDidDisappearNamed("Dashboard", instanceId: "ID-DASH")

        appear("Profile", instance: "ID-PROF")
        context.viewDidDisappearNamed("Profile", instanceId: "ID-PROF")

        XCTAssertEqual(currentView(), "Profile",
                       "a screen removed by its original instanceId must not be resurrected later")
    }

    // MARK: - Synthesis is not gated on how long the view was visible

    func testDisappearanceImmediatelyAfterAppearingStillSynthesizes() {
        appear("Dashboard", instance: "ID-DASH")

        appear("Form", instance: "ID-FORM-1")
        context.viewDidDisappearNamed("Form", instanceId: "ID-FORM-1")

        XCTAssertEqual(currentView(), "Dashboard",
                       "a brief visit must synthesize like any other -- no dwell threshold suppresses it")
        XCTAssertEqual(previousView(), "Form",
                       "and the screen just left is its referrer")
    }

    // Past the old 100ms dwell, so a reintroduced guard cannot pass by treating both cases alike.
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

    // The uncovered visit is still open and its producer reports it under its original id; a fresh
    // UUID gave the next screen a previousViewInstanceId no event carries (10 of 20 NRTestApp visits).
    func testResurfacedScreenIsCurrentUnderItsOwnInstanceId() {
        appear("Dashboard", instance: "ID-DASH")
        appear("Charts", instance: "ID-CHARTS")

        context.viewDidDisappearNamed("Charts", instanceId: "ID-CHARTS")

        XCTAssertEqual(context.referrerAttributes()["currentViewInstanceId"] as? String, "ID-DASH")
    }

    // MARK: - Controller departures: covered vs leaving
    //
    // UIKit sends viewDidDisappear: before the next viewDidAppear: (the reverse of SwiftUI), so a top
    // disappearing says nothing about what is visible next. Inside a SwiftUI NavigationView both push
    // and pop used to "uncover" the outer host (AutoPushedDetailScreen's referrer: SwiftUIContentView).

    // Push: the covered screen stays the referrer for what appears next.
    func testCoveredDepartureDoesNotResurfaceWhatIsBeneath() {
        appear("List", instance: "ID-LIST")
        appear("Demo", instance: "ID-DEMO")

        context.viewDidDisappearNamed("Demo", instanceId: "ID-DEMO", departure: .covered)
        appear("Detail", instance: "ID-DETAIL")

        XCTAssertEqual(previousView(), "Demo")
        XCTAssertEqual(context.referrerAttributes()["previousViewInstanceId"] as? String, "ID-DEMO")
    }

    // Pop: the uncovered controller's viewDidAppear: follows in the same turn and must see the screen
    // just left as referrer, not something further down the stack.
    func testLeavingDepartureYieldsToARealAppearance() {
        appear("List", instance: "ID-LIST")
        appear("Detail", instance: "ID-DETAIL")

        context.viewDidDisappearNamed("Detail", instanceId: "ID-DETAIL", departure: .leaving)
        appear("Demo", instance: "ID-DEMO-2")
        drainMainQueue()

        XCTAssertEqual(currentView(), "Demo")
        XCTAssertEqual(previousView(), "Detail")
    }

    // Pop to something that will not re-announce itself (untracked NavigationView root, presenter of a
    // dismissed sheet): the screen beneath resurfaces once nothing else appeared.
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

    // A manual view's event is emitted when its visit ends; an automatic screen replacing it used to
    // drop the event while still naming it as previousView (NRTestApp "Checkout", ExpensesTracker "Side Menu").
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
        XCTAssertEqual(context.referrerAttributes()["previousView"] as? String, "Side Menu")
        XCTAssertEqual(context.referrerAttributes()["previousViewInstanceId"] as? String, manualId)
    }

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

    // Automatic-to-automatic is reported by the tracker, not the context.
    func testAutomaticTransitionsRecordNothingThemselves() {
        let context = NRMARecordingViewContext()
        context.transition(toView: "A", instanceId: "ID-A", appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")
        context.transition(toView: "B", instanceId: "ID-B", appearTime: NRMAViewContext.monotonicNow(), platform: "UIKit")

        XCTAssertEqual(context.recorded.count, 0)
    }

    // MARK: - A manual view reports the class and framework it was set with

    // Emitted after the next screen is current, the event must still describe the manual view.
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

    // No class: reported as its name. No framework: passed on as none (the emitter writes "Manual").
    func testManualViewWithNoClassReportsItsName() {
        let context = NRMARecordingViewContext()
        context.setCurrentManualView("Cart", viewClass: "", uiFramework: nil, attributes: nil)

        context.flushCurrentManualViewOnBackground()

        XCTAssertEqual(context.recorded.first?["viewClass"], "Cart")
        XCTAssertEqual(context.recorded.first?["uiFramework"], "")
    }

    // MARK: - A view replacing itself keeps its referrer

    // TabView's re-appearance under a new identity must not make Form its own previousView.
    func testViewReplacingItselfKeepsItsReferrer() {
        appear("Dashboard", instance: "ID-DASH")
        appear("Form", instance: "ID-FORM-1")
        appear("Form", instance: "ID-FORM-2")

        XCTAssertEqual(currentView(), "Form")
        XCTAssertEqual(previousView(), "Dashboard",
                       "a new instance of the same screen must not overwrite the referrer with itself")
    }
}
