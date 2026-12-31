//
//  SessionReplayReporterReferrerAttributesTests.swift
//  NewRelicAgent
//
//  The four referrer attributes on a SessionReplay chunk (as on MobileRequest, MobileRequestError,
//  MobileBreadcrumb, handled exceptions). Tests addReferrerAttributes(to:), since uploadURL() also
//  needs a harvester configuration (see SessionReplayHarvestEndToEndTests).
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

final class SessionReplayReporterReferrerAttributesTests: XCTestCase {

    override func setUp() {
        super.setUp()
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
    }

    override func tearDown() {
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        super.tearDown()
    }

    /// Callers pass names unique per test, so a view a previous test left current can't satisfy the assertions.
    private func navigate(from previous: String, to current: String) {
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        NewRelic.setCurrentView(previous, viewClass: previous, uiFramework: "Manual", attributes: nil)
        NewRelic.setCurrentView(current, viewClass: current, uiFramework: "Manual", attributes: nil)
    }

    func testStampsCurrentAndPreviousViewWhenMobileViewsEnabled() {
        navigate(from: "SRCartScreen", to: "SRCheckoutScreen")

        var attributes: [String: String] = ["entityGuid": "guid"]
        SessionReplayReporter.addReferrerAttributes(to: &attributes)

        XCTAssertEqual(attributes["currentView"], "SRCheckoutScreen")
        XCTAssertEqual(attributes["previousView"], "SRCartScreen")
        XCTAssertFalse(attributes["currentViewInstanceId"]?.isEmpty ?? true)
        XCTAssertFalse(attributes["previousViewInstanceId"]?.isEmpty ?? true)
        XCTAssertNotEqual(attributes["currentViewInstanceId"], attributes["previousViewInstanceId"])
        XCTAssertEqual(attributes["entityGuid"], "guid")
    }

    func testAddsNothingWhenBothMobileViewsFlagsAreDisabled() {
        navigate(from: "SRGatedCartScreen", to: "SRGatedCheckoutScreen")
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)

        var attributes: [String: String] = ["entityGuid": "guid"]
        SessionReplayReporter.addReferrerAttributes(to: &attributes)

        XCTAssertEqual(attributes, ["entityGuid": "guid"])
    }

    /// Session attributes are copied in first; a customer `currentView` must not mask the agent's.
    func testAgentReferrerWinsOverSessionAttributeOfTheSameName() {
        navigate(from: "SROverrideCartScreen", to: "SROverrideCheckoutScreen")

        var attributes: [String: String] = ["currentView": "customer-supplied"]
        SessionReplayReporter.addReferrerAttributes(to: &attributes)

        XCTAssertEqual(attributes["currentView"], "SROverrideCheckoutScreen")
    }
}
