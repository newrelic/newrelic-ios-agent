//
//  MobileViewEmitterTests.swift
//  NewRelicAgent
//
//  Covers the schema MobileViewEmitter.swift owns. Before it existed, each of the nine
//  emission sites assembled its own attribute dictionary, and they disagreed:
//  `navigationKind` reached only the tab producers, `agentName` only some, and the
//  loadTimeMs-vs-loadTimeUnavailableReason rule was reimplemented four times.
//
//  A record describes one whole visit, emitted when the view goes away. There is no appear/disappear
//  pair and no `appeared` flag: `loadTimeMs` and the referrer are captured at appear time by the
//  producer and handed to the record it builds at the end.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

final class MobileViewEmitterTests: XCTestCase {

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

    private func visitRecord(load: NRViewLoadOutcome? = nil,
                             custom: [String: Any]? = nil) -> MobileViewRecord {
        MobileViewRecord(viewName: "CheckoutView",
                         viewClass: "MyApp.CheckoutView",
                         instanceId: "instance-1",
                         framework: .swiftUI,
                         load: load,
                         custom: custom)
    }

    // MARK: - Identity

    func testARecordWritesTheIdentityAttributes() {
        let attrs = visitRecord().attributes()

        XCTAssertEqual(attrs["viewName"] as? String, "CheckoutView")
        XCTAssertEqual(attrs["viewClass"] as? String, "MyApp.CheckoutView")
        XCTAssertEqual(attrs["viewInstanceId"] as? String, "instance-1")
        XCTAssertEqual(attrs["uiFramework"] as? String, "SwiftUI")
    }

    // MobileView is one event per visit now, emitted when the view goes away. `appeared` was the
    // flag that told the two halves apart; with one event it carries no information, so it is not
    // written at all rather than written as a constant.
    func testNoRecordWritesTheAppearedFlag() {
        var record = visitRecord(load: .measured(10))
        record.timeVisibleMs = 500

        XCTAssertNil(record.attributes()["appeared"],
                     "one event per visit means `appeared` carries no information")
    }

    // `restarted` is retired for the same reason plus one of its own: it described the view
    // *instance*, so it answered "has this object been on screen before" rather than "has the user
    // seen this screen before", which is what anyone reading it assumed.
    func testNoRecordWritesTheRestartedFlag() {
        var record = visitRecord(load: .measured(10))
        record.timeVisibleMs = 500

        XCTAssertNil(record.attributes()["restarted"])
    }

    // An absent platform must read as absent, not as an empty string.
    func testNilPlatformOmitsUiPlatformRatherThanEmittingEmptyString() {
        var record = visitRecord()
        record.framework = nil

        XCTAssertNil(record.attributes()["uiFramework"])
    }

    // A manual view is labelled with the framework its caller passed to setCurrentView:, so a React
    // Native screen facets as ReactNative rather than as a generic manual view.
    func testAManualRecordWritesTheFrameworkItsCallerDeclared() {
        var record = visitRecord()
        record.framework = .manual
        record.declaredFramework = "ReactNative"

        XCTAssertEqual(record.attributes()["uiFramework"] as? String, "ReactNative")
    }

    func testAManualRecordThatDeclaresNoFrameworkWritesManual() {
        for declared in [nil, ""] as [String?] {
            var record = visitRecord()
            record.framework = .manual
            record.declaredFramework = declared

            XCTAssertEqual(record.attributes()["uiFramework"] as? String, "Manual")
        }
    }

    // Only the manual producer takes a framework from its caller; an automatic one reports what it observed.
    func testADeclaredFrameworkIsIgnoredOnAnAutomaticRecord() {
        var record = visitRecord()
        record.declaredFramework = "ReactNative"

        XCTAssertEqual(record.attributes()["uiFramework"] as? String, "SwiftUI")
    }

    // MARK: - The loadTimeMs rule

    func testMeasuredLoadWritesLoadTimeAndNotTheReason() {
        let attrs = visitRecord(load: .measured(123.5)).attributes()

        XCTAssertEqual(attrs["loadTimeMs"] as? NSNumber, NSNumber(value: 123.5))
        XCTAssertNil(attrs["loadTimeUnavailableReason"],
                     "loadTimeMs and loadTimeUnavailableReason are mutually exclusive")
    }

    func testUnavailableLoadWritesTheReasonAndNotLoadTime() {
        let attrs = visitRecord(load: .unavailable(.notRebuilt)).attributes()

        XCTAssertEqual(attrs["loadTimeUnavailableReason"] as? String, "notRebuilt")
        XCTAssertNil(attrs["loadTimeMs"],
                     "loadTimeMs is omitted rather than zeroed, so it cannot drag percentiles to 0")
    }

    // Above the timing ceiling the producer's construction start is not vouched for, so no baseline
    // timing is emitted either. loadTimeMs must not claim what the baseline refused.
    func testMeasuredLoadAboveTenMinutesIsReportedAsNoConstructionObserved() {
        let attrs = visitRecord(load: .measured(600_001)).attributes()

        XCTAssertNil(attrs["loadTimeMs"])
        XCTAssertEqual(attrs["loadTimeUnavailableReason"] as? String, "noConstructionObserved")
    }

    func testMeasuredLoadOfExactlyTenMinutesIsWritten() {
        let attrs = visitRecord(load: .measured(600_000)).attributes()

        XCTAssertEqual(attrs["loadTimeMs"] as? NSNumber, NSNumber(value: 600_000))
        XCTAssertNil(attrs["loadTimeUnavailableReason"])
    }

    func testNoLoadOutcomeOmitsBothKeys() {
        let attrs = visitRecord(load: nil).attributes()

        XCTAssertNil(attrs["loadTimeMs"])
        XCTAssertNil(attrs["loadTimeUnavailableReason"])
    }

    func testEveryUnavailableReasonKeepsItsWireString() {
        // These strings are already in customers' NRQL, so they are part of the contract.
        XCTAssertEqual(NRViewLoadOutcome.Reason.noLoadStartDeclared.rawValue, "noLoadStartDeclared")
        XCTAssertEqual(NRViewLoadOutcome.Reason.noConstructionObserved.rawValue, "noConstructionObserved")
        XCTAssertEqual(NRViewLoadOutcome.Reason.notRebuilt.rawValue, "notRebuilt")
    }

    // MARK: - timeVisibleMs

    // The emitter used to classify a visit shorter than a 100ms minimum dwell as `churn`, so
    // consumers could exclude it with `WHERE churn IS NULL`. That threshold is gone: a brief
    // visit is reported with its real duration and nothing else, and whether it counts as a
    // screen view is the consumer's decision rather than one the agent makes.
    func testAShortLifetimeIsReportedVerbatimAndNotClassified() {
        for framework in [NRViewFramework.uiKit, .swiftUI, .manual] {
            var record = visitRecord()
            record.framework = framework
            record.timeVisibleMs = 1

            let attrs = record.attributes()
            XCTAssertEqual(attrs["timeVisibleMs"] as? NSNumber, NSNumber(value: 1.0),
                           "\(framework.rawValue) must report the lifetime it observed")
            XCTAssertNil(attrs["churn"],
                         "\(framework.rawValue) must not reintroduce a churn classification")
        }
    }

    // A zero-millisecond visit is the extreme of the same rule: still an event, still no
    // threshold applied. Distinguishable from "not measured" because the key is present.
    func testAZeroLifetimeStillReportsTimeVisible() {
        var record = visitRecord()
        record.timeVisibleMs = 0

        let attrs = record.attributes()
        XCTAssertEqual(attrs["timeVisibleMs"] as? NSNumber, NSNumber(value: 0.0))
        XCTAssertNil(attrs["churn"])
    }

    func testNoTimeVisibleOmitsTimeVisible() {
        let attrs = visitRecord().attributes()

        XCTAssertNil(attrs["timeVisibleMs"])
        XCTAssertNil(attrs["churn"])
    }

    // MARK: - Retired attributes

    func testNoRecordWritesNavigationKind() {
        XCTAssertNil(visitRecord().attributes()["navigationKind"])
    }

    // MARK: - Referrer

    func testExplicitReferrerIsWritten() {
        var record = visitRecord()
        record.referrer = .explicit(name: "CartView", instanceId: "instance-0")

        let attrs = record.attributes()
        XCTAssertEqual(attrs["previousView"] as? String, "CartView")
        XCTAssertEqual(attrs["previousViewInstanceId"] as? String, "instance-0")
    }

    func testEmptyExplicitReferrerIsOmitted() {
        var record = visitRecord()
        record.referrer = .explicit(name: "", instanceId: "")

        let attrs = record.attributes()
        XCTAssertNil(attrs["previousView"])
        XCTAssertNil(attrs["previousViewInstanceId"])
    }

    func testNoReferrerWritesNeitherKey() {
        let attrs = visitRecord().attributes()

        XCTAssertNil(attrs["previousView"])
        XCTAssertNil(attrs["previousViewInstanceId"])
    }

    // MARK: - Customer attributes

    func testCustomerAttributesArePreserved() {
        let attrs = visitRecord(custom: ["cartValue": 42, "tier": "gold"]).attributes()

        XCTAssertEqual(attrs["cartValue"] as? Int, 42)
        XCTAssertEqual(attrs["tier"] as? String, "gold")
    }

    // The schema has to be stable no matter what an app returns from nrMobileViewAttributes.
    func testCustomerAttributesCannotOverrideReservedKeys() {
        let hostile: [String: Any] = [
            "viewName":       "spoofed",
            "viewClass":      "spoofed",
            "viewInstanceId": "spoofed",
            "uiFramework":     "spoofed",
            "loadTimeMs":       NSNumber(value: 999),
        ]
        let attrs = visitRecord(load: .measured(10), custom: hostile).attributes()

        XCTAssertEqual(attrs["viewName"] as? String, "CheckoutView")
        XCTAssertEqual(attrs["viewClass"] as? String, "MyApp.CheckoutView")
        XCTAssertEqual(attrs["viewInstanceId"] as? String, "instance-1")
        XCTAssertEqual(attrs["uiFramework"] as? String, "SwiftUI")
        XCTAssertEqual(attrs["loadTimeMs"] as? NSNumber, NSNumber(value: 10))
    }

    // A reserved key this event leaves unset stays unset: a manual view has no loadTimeMs of its own,
    // and a customer-supplied one must not stand in for it.
    func testCustomerAttributesCannotSupplyAReservedKeyTheEventLeavesUnset() {
        let reservedButUnset = ["viewClass", "uiFramework", "loadTimeMs", "loadTimeUnavailableReason",
                                "timeVisibleMs", "previousView", "previousViewInstanceId"]
        var hostile: [String: Any] = ["tier": "gold"]
        for key in reservedButUnset { hostile[key] = "spoofed" }
        let record = MobileViewRecord(viewName: "CheckoutView",
                                      instanceId: "instance-1",
                                      custom: hostile)

        let attrs = record.attributes()

        for key in reservedButUnset {
            XCTAssertNil(attrs[key], "\(key) is reserved")
        }
        XCTAssertEqual(attrs["tier"] as? String, "gold")
    }

    // MARK: - Gate

    func testAutomaticProducersAreGatedByTheAutomaticFlag() {
        XCTAssertFalse(NRMobileViewEmitter.isEnabled(for: .uiKit))
        XCTAssertFalse(NRMobileViewEmitter.isEnabled(for: .swiftUI))

        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        XCTAssertTrue(NRMobileViewEmitter.isEnabled(for: .uiKit))
        XCTAssertTrue(NRMobileViewEmitter.isEnabled(for: .swiftUI))
        // The manual API is a separate opt-in and must not ride along.
        XCTAssertFalse(NRMobileViewEmitter.isEnabled(for: .manual))
    }

    func testManualProducerIsGatedByTheManualFlag() {
        XCTAssertFalse(NRMobileViewEmitter.isEnabled(for: .manual))

        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        XCTAssertTrue(NRMobileViewEmitter.isEnabled(for: .manual))
        XCTAssertFalse(NRMobileViewEmitter.isEnabled(for: .uiKit))
    }

    // A record with no platform can only have come from an automatic producer.
    func testPlatformlessRecordIsGatedByTheAutomaticFlag() {
        XCTAssertFalse(NRMobileViewEmitter.isEnabled(for: nil))

        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        XCTAssertTrue(NRMobileViewEmitter.isEnabled(for: nil))
    }

    func testViewTrackingIsEnabledByEitherFlag() {
        XCTAssertFalse(NRMobileViewEmitter.isViewTrackingEnabled)

        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        XCTAssertTrue(NRMobileViewEmitter.isViewTrackingEnabled,
                      "Timing rows describe a view, so either producer being on is enough")
    }

    // MARK: - Timing records

    func testTimingRecordWritesNameAndValue() {
        let attrs = ViewTimingRecord(timingName: "timeToInitialDisplay",
                                     durationMs: 250.5,
                                     viewName: "CheckoutView",
                                     viewInstanceId: "instance-1",
                                     previousView: "CartView").attributes()

        XCTAssertEqual(attrs["timingName"] as? String, "timeToInitialDisplay")
        XCTAssertEqual(attrs["durationMs"] as? NSNumber, NSNumber(value: 250.5))
        XCTAssertEqual(attrs["viewName"] as? String, "CheckoutView")
        XCTAssertEqual(attrs["viewInstanceId"] as? String, "instance-1")
        XCTAssertEqual(attrs["previousView"] as? String, "CartView")
    }

    func testNeitherRecordCarriesAgentName() {
        XCTAssertNil(visitRecord().attributes()["agentName"])
        XCTAssertNil(ViewTimingRecord(timingName: "custom",
                                      durationMs: 1,
                                      viewName: "CheckoutView",
                                      viewInstanceId: "instance-1",
                                      previousView: nil).attributes()["agentName"])
    }

    // An absent view must read as absent, not as an empty string.
    func testTimingRecordOmitsEmptyOptionalFields() {
        let attrs = ViewTimingRecord(timingName: "custom",
                                     durationMs: 1,
                                     viewName: "",
                                     viewInstanceId: nil,
                                     previousView: "").attributes()

        XCTAssertNil(attrs["viewName"])
        XCTAssertNil(attrs["viewInstanceId"])
        XCTAssertNil(attrs["previousView"])
        XCTAssertEqual(attrs["timingName"] as? String, "custom")
    }

    // MARK: - Producer paths

    // What the Objective-C facade used to map onto the record, now built by each producer directly.

    private func manualRecord(uiFramework: String?,
                              previousView: String? = nil,
                              previousViewInstanceId: String? = nil) -> MobileViewRecord {
        NRMAViewContext.manualRecord(name: "CartScreen",
                                     viewClass: nil,
                                     uiFramework: uiFramework,
                                     instanceId: "instance-1",
                                     previousView: previousView,
                                     previousViewInstanceId: previousViewInstanceId,
                                     customAttrs: nil)
    }

    // The UIKit producer (NRMAMobileViewTracker) builds the same record type the SwiftUI producers do,
    // so it writes exactly the same schema.
    func testAUIKitRecordMapsOntoTheSameSchema() {
        let record = MobileViewRecord(viewName: "CheckoutView",
                                      viewClass: "MyApp.CheckoutViewController",
                                      instanceId: "instance-1",
                                      framework: .uiKit,
                                      load: .measured(88),
                                      custom: ["tier": "gold"])
        let attrs = record.attributes()

        XCTAssertEqual(attrs["viewName"] as? String, "CheckoutView")
        XCTAssertEqual(attrs["viewClass"] as? String, "MyApp.CheckoutViewController")
        XCTAssertEqual(attrs["uiFramework"] as? String, "UIKit")
        XCTAssertEqual(attrs["loadTimeMs"] as? NSNumber, NSNumber(value: 88))
        XCTAssertEqual(attrs["tier"] as? String, "gold")
    }

    // The manual producer's entry point refuses an empty name, so no visit -- and no event -- is
    // ever opened for it.
    func testTheManualAPIRejectsAnEmptyViewName() {
        NRMAViewContext.shared.resetForTesting()
        defer { NRMAViewContext.shared.resetForTesting() }
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)

        NRMAMobileViews.setCurrentView("", viewClass: nil, uiFramework: nil, attributes: nil)

        XCTAssertNil(NRMAViewContext.shared.referrerAttributes()["currentView"],
                     "a view with no name must not produce an event")
    }

    // The manual producer passes on whatever framework its caller declared.
    func testAManualViewsFrameworkIsWrittenVerbatim() {
        XCTAssertEqual(manualRecord(uiFramework: "ReactNative").attributes()["uiFramework"] as? String,
                       "ReactNative")
    }

    func testAManualViewThatDeclaresNoFrameworkWritesManual() {
        XCTAssertEqual(manualRecord(uiFramework: nil).attributes()["uiFramework"] as? String, "Manual")
    }

    // The flag gates the producer, not the label: a manual view that declares UIKit must still be
    // dropped while only automatic tracking is on.
    func testAManualViewIsGatedByTheManualFlagWhateverItDeclares() {
        let framework = manualRecord(uiFramework: "UIKit").framework

        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        XCTAssertFalse(NRMobileViewEmitter.isEnabled(for: framework))

        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        XCTAssertTrue(NRMobileViewEmitter.isEnabled(for: framework))
    }

    // Every producer hands over the referrer it captured at appear time; a captured one that names a
    // view is written as given.
    func testACapturedReferrerIsWritten() {
        var record = visitRecord()
        record.referrer = .captured(name: "CartView", instanceId: "instance-0")

        let attrs = record.attributes()
        XCTAssertEqual(attrs["previousView"] as? String, "CartView")
        XCTAssertEqual(attrs["previousViewInstanceId"] as? String, "instance-0")

        let manual = manualRecord(uiFramework: nil, previousView: "CartView",
                                  previousViewInstanceId: "instance-0").attributes()
        XCTAssertEqual(manual["previousView"] as? String, "CartView")
        XCTAssertEqual(manual["previousViewInstanceId"] as? String, "instance-0")
    }

    // An instance id with no view name is not a referrer.
    func testACapturedReferrerWithNoNameWritesNeitherKey() {
        var record = visitRecord()
        record.referrer = .captured(name: nil, instanceId: "instance-0")

        let attrs = record.attributes()
        XCTAssertNil(attrs["previousView"])
        XCTAssertNil(attrs["previousViewInstanceId"])
    }
}
