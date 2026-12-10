//
//  NRMobileViewFeatureFlagGateTests.swift
//  NewRelicAgent
//
//  AutomaticMobileViews is the master switch for the SwiftUI modifiers (NRMobileViewGate in
//  NRViewModifier.swift); attaching .NRMobileView(...) once sent MobileView events with the flag off.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

final class NRMobileViewFeatureFlagGateTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // Off by default; start and end each test in that state.
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
    }

    override func tearDown() {
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        super.tearDown()
    }

    func testSwiftUIViewIsNotRecordedWhenAutomaticMobileViewsDisabled() {
        XCTAssertFalse(NRMobileViewGate.isFeatureEnabled,
                       "AutomaticMobileViews must be reported disabled after disableFeatures:")
        XCTAssertFalse(NRMobileViewGate.shouldRecord(viewName: "CheckoutView"),
                       "SwiftUI MobileView must NOT record while AutomaticMobileViews is disabled")
    }

    func testSwiftUIViewIsRecordedWhenAutomaticMobileViewsEnabled() {
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)

        XCTAssertTrue(NRMobileViewGate.isFeatureEnabled,
                      "AutomaticMobileViews must be reported enabled after enableFeatures:")
        XCTAssertTrue(NRMobileViewGate.shouldRecord(viewName: "CheckoutView"),
                      "SwiftUI MobileView must record while AutomaticMobileViews is enabled")
    }

    // The flag is the only customer switch (no `ignored:` opt-out; see NRMobileViewGate.shouldRecord).
    func testSystemContainersAreStillSkippedWhenEnabled() {
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)

        XCTAssertFalse(NRMobileViewGate.shouldRecord(viewName: "UITabBarController"),
                       "the agent's own class-prefix skip list is not a customer-facing opt-out, and stays")
    }
}
