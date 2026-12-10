//
//  NRMAViewContextPersistenceTests.swift
//  NewRelicAgent
//
//  Referrer state a crash needs: currentViewInstanceId (joins decorated events to the exact visit),
//  and the on-disk snapshot the next launch decorates the crash from (memory does not survive it).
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

    func testTransitionPersistsItsOpenVisitEventBuiltAfterTheReferrerMoved() {
        context.transition(toView: "List", instanceId: "ID-LIST", appearTime: NRMAViewContext.monotonicNow())

        var referrerSeen: String?
        context.transition(toView: "Detail", instanceId: "ID-DETAIL", appearTime: NRMAViewContext.monotonicNow(),
                           openVisitEvent: {
            referrerSeen = self.context.previousViewAttributes()[NRViewAttribute.previousView] as? String
            return [NRViewAttribute.viewName: "Detail", NRViewAttribute.viewInstanceId: "ID-DETAIL"]
        })

        XCTAssertEqual(referrerSeen, "List")
        let crashed = NRMAViewContext.crashedVisitEvents(endingAt: Date().timeIntervalSince1970 * 1000,
                                                         sessionStartMs: 0, excludingEventsIn: nil)
        XCTAssertEqual(crashed.compactMap { $0[NRViewAttribute.viewInstanceId] as? String }, ["ID-DETAIL"])
    }

    // Writes from several threads land in the order their snapshots were taken, so the file ends on
    // the state memory ends on.
    func testConcurrentManualViewsLeaveTheFileMatchingMemory() {
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            context.setCurrentManualView("Screen\(i)", viewClass: nil, uiFramework: nil, attributes: nil)
        }

        let inMemory = context.referrerAttributes()
        let persisted = NRMAViewContext.persistedReferrerAttributes()
        XCTAssertEqual(persisted?["currentView"], inMemory["currentView"] as? String)
        XCTAssertEqual(persisted?["currentViewInstanceId"], inMemory["currentViewInstanceId"] as? String)
        XCTAssertEqual(persisted?["previousView"], inMemory["previousView"] as? String)
    }

    // MARK: - previous launch's state (crash processing races this launch's first view)

    private func writePreviousLaunchFile(currentView: String, openVisitId: String) throws {
        let documents = try XCTUnwrap(NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first)
        let path = (documents as NSString).appendingPathComponent("NRMALastKnownView.plist")
        let state: NSDictionary = [
            "currentView": currentView,
            "currentViewInstanceId": openVisitId,
            "openVisits": [["event": [NRViewAttribute.viewName: currentView, NRViewAttribute.viewInstanceId: openVisitId],
                            "appearEpochMs": NSNumber(value: 1_000)]]
        ]
        XCTAssertTrue(state.write(toFile: path, atomically: true))
        NRMAViewContext.resetPreviousLaunchCaptureForTesting()
    }

    func testCrashReadsPreviousLaunchEvenAfterThisLaunchsFirstTransition() throws {
        try writePreviousLaunchFile(currentView: "OldScreen", openVisitId: "ID-OLD")

        context.transition(toView: "NewScreen", instanceId: "ID-NEW", appearTime: CFAbsoluteTimeGetCurrent())

        XCTAssertEqual(NRMAViewContext.previousLaunchReferrerAttributes()?["currentView"], "OldScreen")
        XCTAssertEqual(NRMAViewContext.persistedReferrerAttributes()?["currentView"], "NewScreen")
        let crashed = NRMAViewContext.crashedVisitEvents(endingAt: 5_000, sessionStartMs: 0, excludingEventsIn: nil,
                                                         fromPreviousLaunch: true)
        XCTAssertEqual(crashed.compactMap { $0[NRViewAttribute.viewInstanceId] as? String }, ["ID-OLD"])
    }

    func testDiscardPreviousLaunchStateKeepsThisLaunchsFile() throws {
        try writePreviousLaunchFile(currentView: "OldScreen", openVisitId: "ID-OLD")
        context.transition(toView: "NewScreen", instanceId: "ID-NEW", appearTime: CFAbsoluteTimeGetCurrent())

        NRMAViewContext.discardPreviousLaunchState()

        XCTAssertNil(NRMAViewContext.previousLaunchReferrerAttributes())
        XCTAssertEqual(NRMAViewContext.persistedReferrerAttributes()?["currentView"], "NewScreen")
    }

    func testPreviousLaunchReferrerIsNilWithMobileViewsOff() throws {
        try writePreviousLaunchFile(currentView: "OldScreen", openVisitId: "ID-OLD")
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)

        XCTAssertNil(NRMAViewContext.previousLaunchReferrerAttributes())
        XCTAssertTrue(NRMAViewContext.crashedVisitEvents(endingAt: 5_000, sessionStartMs: 0, excludingEventsIn: nil,
                                                         fromPreviousLaunch: true).isEmpty)
    }

    func testDiscardWithNoViewThisLaunchDeletesPreviousLaunchFile() throws {
        try writePreviousLaunchFile(currentView: "OldScreen", openVisitId: "ID-OLD")

        NRMAViewContext.discardPreviousLaunchState()

        XCTAssertNil(NRMAViewContext.persistedReferrerAttributes())
        XCTAssertNil(NRMAViewContext.previousLaunchReferrerAttributes())
    }

    // MARK: - mergeReferrerAttributes(into:): breadcrumbs, requests, request errors, handled exceptions (IDD §5.5, §11 Q7)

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
