//
//  NRMAViewContextPersistenceTests.swift
//  NewRelicAgent
//
//  Covers the referrer state that survives a crash: currentViewInstanceId in referrerAttributes
//  (needed so a decorated crash/request/handled-exception event can join back to the exact view
//  instance, not just its name), and the disk-backed snapshot a crash report is decorated from on
//  next launch, since NRMAViewContext's in-memory state does not survive the crash itself.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

final class NRMAViewContextPersistenceTests: XCTestCase {

    private var context: NRMAViewContext!

    override func setUp() {
        super.setUp()
        NRMAViewContext.clearPersistedReferrerAttributes()
        context = NRMAViewContext()
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
    }

    override func tearDown() {
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        NRMAViewContext.clearPersistedReferrerAttributes()
        context = nil
        super.tearDown()
    }

    // MARK: - referrerAttributes exposes currentViewInstanceId

    func testReferrerAttributesIncludesCurrentViewInstanceId() {
        context.transition(toView: "Dashboard", instanceId: "ID-DASH", appearTime: CFAbsoluteTimeGetCurrent())

        let attrs = context.referrerAttributes()

        XCTAssertEqual(attrs["currentViewInstanceId"] as? String, "ID-DASH")
    }

    func testReferrerAttributesOmitsCurrentViewInstanceIdWhenNoViewIsCurrent() {
        let attrs = context.referrerAttributes()

        XCTAssertNil(attrs["currentViewInstanceId"])
    }

    // MARK: - persisted state survives past this instance

    func testPersistedReferrerAttributesReflectsLastTransition() {
        context.transition(toView: "Dashboard", instanceId: "ID-DASH", appearTime: CFAbsoluteTimeGetCurrent())
        context.transition(toView: "Charts", instanceId: "ID-CHARTS", appearTime: CFAbsoluteTimeGetCurrent())

        let persisted = NRMAViewContext.persistedReferrerAttributes()

        XCTAssertEqual(persisted?["currentView"], "Charts")
        XCTAssertEqual(persisted?["currentViewInstanceId"], "ID-CHARTS")
        XCTAssertEqual(persisted?["previousView"], "Dashboard")
        XCTAssertEqual(persisted?["previousViewInstanceId"], "ID-DASH")
    }

    func testPersistedReferrerAttributesIsNilWhenNothingWasEverPersisted() {
        XCTAssertNil(NRMAViewContext.persistedReferrerAttributes())
    }

    func testClearPersistedReferrerAttributesRemovesWhatWasWritten() {
        context.transition(toView: "Dashboard", instanceId: "ID-DASH", appearTime: CFAbsoluteTimeGetCurrent())
        XCTAssertNotNil(NRMAViewContext.persistedReferrerAttributes())

        NRMAViewContext.clearPersistedReferrerAttributes()

        XCTAssertNil(NRMAViewContext.persistedReferrerAttributes())
    }

    func testManualViewTransitionIsAlsoPersisted() {
        context.setCurrentManualView("Cart", viewClass: nil, uiFramework: nil, attributes: nil)

        let persisted = NRMAViewContext.persistedReferrerAttributes()

        XCTAssertEqual(persisted?["currentView"], "Cart")
    }

    // MARK: - mergeReferrerAttributes(into:) (shared by breadcrumbs, MobileRequest,
    // MARK:   MobileRequestError, and Handled Exceptions per IDD §5.5/§11 Q7)

    func testMergeReferrerAttributesReturnsAttributesUnchangedWhenNoMobileViewsFlagEnabled() throws {
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        let attributes: [String: Any] = ["custom": "value"]

        let merged = try XCTUnwrap(NRMAViewContext.mergeReferrerAttributes(into: attributes))

        XCTAssertEqual(merged as NSDictionary, attributes as NSDictionary)
    }

    func testMergeReferrerAttributesReturnsNilUnchangedWhenNoMobileViewsFlagEnabled() {
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)

        XCTAssertNil(NRMAViewContext.mergeReferrerAttributes(into: nil))
    }

    func testMergeReferrerAttributesAddsCurrentViewWhenEnabledAndViewIsSet() {
        NRMAViewContext.shared.transition(toView: "MergeTestView",
                                          instanceId: "MERGE-1",
                                          appearTime: CFAbsoluteTimeGetCurrent())

        let merged = NRMAViewContext.mergeReferrerAttributes(into: ["custom": "value"])

        XCTAssertEqual(merged?["custom"] as? String, "value")
        XCTAssertEqual(merged?["currentView"] as? String, "MergeTestView")
        XCTAssertEqual(merged?["currentViewInstanceId"] as? String, "MERGE-1")
    }

    func testMergeReferrerAttributesAgentOwnedKeyWinsOverCallerSuppliedValue() {
        NRMAViewContext.shared.transition(toView: "OverrideTestView",
                                          instanceId: "MERGE-2",
                                          appearTime: CFAbsoluteTimeGetCurrent())

        let merged = NRMAViewContext.mergeReferrerAttributes(into: ["currentView": "CallerSuppliedNonsense"])

        XCTAssertEqual(merged?["currentView"] as? String, "OverrideTestView")
    }
}
