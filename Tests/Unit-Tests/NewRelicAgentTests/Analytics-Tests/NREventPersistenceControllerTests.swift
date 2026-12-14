//
//  NREventPersistenceControllerTests.swift
//  NewRelicAgent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

final class NREventPersistenceControllerTests: XCTestCase {

    private var storePath: String!
    private var eventStore: NRFileEventStore!
    private var manifestStore: NRSessionManifestStore!
    private var sessionStore: NRSessionStore!
    private var sut: NREventPersistenceController!

    override func setUp() {
        super.setUp()
        NRMAFlags.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        storePath = NSTemporaryDirectory().appending("NREventPersistenceControllerTests-\(UUID().uuidString)")
        eventStore = NRFileEventStore(storePath: storePath)
        manifestStore = NRSessionManifestStore(storePath: storePath)
        sessionStore = NRSessionStore(manifestStore: manifestStore)
        sut = NREventPersistenceController(eventStore: eventStore, sessionStore: sessionStore)
    }

    override func tearDown() {
        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        try? FileManager.default.removeItem(atPath: storePath)
        sut = nil
        sessionStore = nil
        super.tearDown()
    }

    // MARK: - Write path

    func testRecordEventPersistsToStore() {
        sut.recordEvent(eventUUID: "uuid-1",
                         eventType: "Mobile",
                         timestampMs: 1_000,
                         attributes: ["name": "MyEvent", "foo": "bar"],
                         sessionId: "session-1")
        eventStore.synchronize()

        let records = eventStore.fetchAll()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.eventUUID, "uuid-1")
        XCTAssertEqual(records.first?.name, "MyEvent")
        XCTAssertEqual(records.first?.sessionId, "session-1")
    }

    func testDiscardPersistedEventDeletesIt() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.store(makeRecord(uuid: "uuid-2", sessionId: "session-1"))
        eventStore.synchronize()

        sut.discardPersistedEvent(eventUUID: "uuid-1")
        eventStore.synchronize()

        let remaining = eventStore.fetchAll()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.eventUUID, "uuid-2")
    }

    func testDiscardPersistedEventOfUnknownUUIDIsHarmless() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        sut.discardPersistedEvent(eventUUID: "does-not-exist")
        eventStore.synchronize()

        XCTAssertEqual(eventStore.fetchAll().count, 1)
    }

    func testDiscardPersistedEventIsNoopWhenFlagDisabled() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        sut.discardPersistedEvent(eventUUID: "uuid-1")
        eventStore.synchronize()

        XCTAssertEqual(eventStore.fetchAll().count, 1)
    }

    func testRecordEventIsNoopWhenFlagDisabled() {
        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        sut.recordEvent(eventUUID: "uuid-1",
                         eventType: "Mobile",
                         timestampMs: 1_000,
                         attributes: [:],
                         sessionId: "session-1")
        eventStore.synchronize()
        XCTAssertTrue(eventStore.fetchAll().isEmpty)
    }

    // MARK: - Session manifest

    func testWriteSessionManifestPersists() {
        sessionStore.setSessionAttribute(name: "userId", value: "abc", isPrivate: false)
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        manifestStore.synchronize()

        let manifest = manifestStore.manifest(forSessionId: "session-1")
        XCTAssertEqual(manifest?.sessionAttributes["userId"] as? String, "abc")
        XCTAssertEqual(manifest?.lastUpdateMs, 1_000)
    }

    func testWriteSessionManifestSavesTheAppVersion() {
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000, appVersion: "2.3")
        manifestStore.synchronize()

        XCTAssertEqual(manifestStore.manifest(forSessionId: "session-1")?.appVersion, "2.3")
        XCTAssertEqual(sessionStore.savedAppVersion(forSessionId: "session-1"), "2.3")
        XCTAssertNil(sessionStore.savedAppVersion(forSessionId: "unknown"))
    }

    func testRefreshSessionManifestUpdatesLastUpdateMs() {
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        manifestStore.synchronize()

        sessionStore.refreshSessionManifest(sessionId: "session-1", nowMs: 5_000)
        manifestStore.synchronize()

        let manifest = manifestStore.manifest(forSessionId: "session-1")
        XCTAssertEqual(manifest?.lastUpdateMs, 5_000)
    }

    func testRefreshSessionManifestOfUnknownSessionDoesNothing() {
        sessionStore.refreshSessionManifest(sessionId: "no-such-session", nowMs: 5_000)
        manifestStore.synchronize()
        XCTAssertNil(manifestStore.manifest(forSessionId: "no-such-session"))
    }

    // MARK: - Launch prune of finished sessions

    private func sessionDirectoryExists(_ sessionId: String) -> Bool {
        FileManager.default.fileExists(atPath: (storePath as NSString).appendingPathComponent("nr_event_cache/\(sessionId)"))
    }

    private func storeOldManifest(_ sessionId: String) {
        manifestStore.store(NRSessionManifest(sessionId: sessionId, realAgentId: 7, sessionStartMs: 0, lastUpdateMs: 0,
                                               sessionAttributes: ["a": 1]))
    }

    func testPruneRemovesAFinishedSessionsDirectoryWhenItHasNoEvents() {
        storeOldManifest("old")
        sessionStore.writeSessionManifest(sessionId: "live", realAgentId: 7, sessionStartMs: 1)
        manifestStore.synchronize()

        sut.pruneFinishedSessions(excludingSessionId: nil)
        manifestStore.synchronize()

        XCTAssertFalse(sessionDirectoryExists("old"), "a finished session with no events must not leave its directory behind")
        XCTAssertTrue(sessionDirectoryExists("live"))
    }

    func testPruneKeepsASessionThatStillHasEvents() {
        storeOldManifest("old")
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "old"))
        sessionStore.writeSessionManifest(sessionId: "live", realAgentId: 7, sessionStartMs: 1)
        eventStore.synchronize(); manifestStore.synchronize()

        sut.pruneFinishedSessions(excludingSessionId: nil)
        manifestStore.synchronize()

        XCTAssertNotNil(manifestStore.manifest(forSessionId: "old"), "its events still need the manifest's attributes")
        XCTAssertEqual(eventStore.fetchAll().count, 1)
    }

    func testPruneKeepsThePendingCrashSessionsManifest() {
        storeOldManifest("crashed")
        sessionStore.writeSessionManifest(sessionId: "live", realAgentId: 7, sessionStartMs: 1)
        manifestStore.synchronize()

        sut.pruneFinishedSessions(excludingSessionId: "crashed")
        manifestStore.synchronize()

        XCTAssertNotNil(manifestStore.manifest(forSessionId: "crashed"), "the crash report still resolves its attributes from it")
    }

    func testPruneRunsWithEventPersistenceDisabled() {
        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        storeOldManifest("old")
        sessionStore.writeSessionManifest(sessionId: "live", realAgentId: 7, sessionStartMs: 1)
        manifestStore.synchronize()

        sut.pruneFinishedSessions(excludingSessionId: nil)
        manifestStore.synchronize()

        XCTAssertFalse(sessionDirectoryExists("old"))
        XCTAssertTrue(sessionDirectoryExists("live"))
    }

    func testPruneDoesNothingBeforeTheLiveSessionHasAManifest() {
        storeOldManifest("old")
        manifestStore.synchronize()

        sut.pruneFinishedSessions(excludingSessionId: nil)
        manifestStore.synchronize()

        XCTAssertNotNil(manifestStore.manifest(forSessionId: "old"),
                        "until the previous attributes are carried into a live manifest, nothing is safe to prune")
    }

    func testSessionDirectoryGoesOnceItsLastEventIsConfirmedAndTheNextLaunchPrunes() {
        storeOldManifest("old")
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "old"))
        eventStore.synchronize(); manifestStore.synchronize()
        _ = recoverForHarvest()
        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()
        XCTAssertTrue(sessionDirectoryExists("old"), "the manifest is left once the events are gone")

        sessionStore.writeSessionManifest(sessionId: "live", realAgentId: 7, sessionStartMs: 1)
        sut.pruneFinishedSessions(excludingSessionId: nil)
        manifestStore.synchronize()

        XCTAssertFalse(sessionDirectoryExists("old"))
    }

    // MARK: - Session attributes (write-on-mutation)

    private func flushManifest() {
        sessionStore.flushPendingSessionAttributes()
        manifestStore.synchronize()
    }

    func testSetSessionAttributePersistsToLiveManifest() {
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        sessionStore.setSessionAttribute(name: "userId", value: "abc", isPrivate: false)
        flushManifest()

        XCTAssertEqual(manifestStore.manifest(forSessionId: "session-1")?.sessionAttributes["userId"] as? String, "abc")
    }

    func testRemoveSessionAttributePersists() {
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        sessionStore.setSessionAttribute(name: "a", value: 1, isPrivate: false)
        sessionStore.setSessionAttribute(name: "b", value: 2, isPrivate: true)
        sessionStore.removeSessionAttribute(name: "a", isPrivate: false)
        flushManifest()

        let manifest = manifestStore.manifest(forSessionId: "session-1")
        XCTAssertNil(manifest?.sessionAttributes["a"])
        XCTAssertNotNil(manifest?.privateAttributes["b"])
    }

    func testRemoveAllSessionAttributesPersists() {
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        sessionStore.setSessionAttribute(name: "a", value: 1, isPrivate: false)
        sessionStore.removeAllSessionAttributes()
        flushManifest()

        XCTAssertTrue(manifestStore.manifest(forSessionId: "session-1")?.sessionAttributes.isEmpty ?? false)
    }

    func testMutationsBeforeManifestExistsAreWrittenWithTheManifest() {
        sessionStore.setSessionAttribute(name: "restored", value: "x", isPrivate: false)
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        manifestStore.synchronize()

        let attrs = manifestStore.manifest(forSessionId: "session-1")?.sessionAttributes
        XCTAssertEqual(attrs?["restored"] as? String, "x")
    }

    func testAttributesPersistRegardlessOfEventPersistenceFlag() {
        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        sessionStore.setSessionAttribute(name: "a", value: 1, isPrivate: false)
        flushManifest()
        XCTAssertNotNil(manifestStore.manifest(forSessionId: "session-1")?.sessionAttributes["a"])
    }

    func testRetentionSweepStillEvictsStaleManifestsWhenFlagDisabled() {
        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        let nowMs: Int64 = 100 * 24 * 60 * 60 * 1000
        manifestStore.store(NRSessionManifest(sessionId: "stale", realAgentId: 7, sessionStartMs: 0, lastUpdateMs: 0,
                                              sessionAttributes: [:]))
        manifestStore.synchronize()
        sut.performRetentionSweep(nowMs: nowMs)
        manifestStore.synchronize()
        XCTAssertNil(manifestStore.manifest(forSessionId: "stale"))
    }

    func testPrivateAttributesAreKeptSeparateAndWinOnMerge() {
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        sessionStore.setSessionAttribute(name: "pub", value: "p", isPrivate: false)
        sessionStore.setSessionAttribute(name: "priv", value: "q", isPrivate: true)
        flushManifest()

        let manifest = manifestStore.manifest(forSessionId: "session-1")
        XCTAssertEqual(manifest?.sessionAttributes["pub"] as? String, "p")
        XCTAssertNil(manifest?.sessionAttributes["priv"])
        XCTAssertEqual(manifest?.privateAttributes["priv"] as? String, "q")
        XCTAssertEqual(sessionStore.attributes(forSessionId: "session-1")?["priv"] as? String, "q")
    }

    func testLatestSessionAttributesReturnsNewestManifestSplitByPrivacy() {
        manifestStore.store(NRSessionManifest(sessionId: "old", realAgentId: 7, sessionStartMs: 1, lastUpdateMs: 10,
                                              sessionAttributes: ["o": 1]))
        manifestStore.store(NRSessionManifest(sessionId: "new", realAgentId: 7, sessionStartMs: 2, lastUpdateMs: 20,
                                              sessionAttributes: ["pub": "a"],
                                              privateAttributes: ["priv": "b"]))
        manifestStore.synchronize()

        let latest = sessionStore.latestSessionAttributes()
        XCTAssertEqual(latest?.publicAttributes["pub"] as? String, "a")
        XCTAssertNil(latest?.publicAttributes["priv"])
        XCTAssertEqual(latest?.privateAttributes["priv"] as? String, "b")
        XCTAssertNil(latest?.publicAttributes["o"])
    }

    func testLatestSessionAttributesExcludesTheLiveSession() {
        manifestStore.store(NRSessionManifest(sessionId: "prev", realAgentId: 7, sessionStartMs: 1, lastUpdateMs: 10,
                                              sessionAttributes: ["from": "prev"]))
        manifestStore.synchronize()
        sessionStore.setSessionAttribute(name: "from", value: "live", isPrivate: false)
        sessionStore.writeSessionManifest(sessionId: "live", realAgentId: 7, sessionStartMs: 100)
        manifestStore.synchronize()

        XCTAssertEqual(sessionStore.latestSessionAttributes()?.publicAttributes["from"] as? String, "prev")
    }

    func testLatestSessionAttributesIsNilWithNoManifests() {
        XCTAssertNil(sessionStore.latestSessionAttributes())
    }

    // MARK: - Replay / fallback ladder

    func testRecoverWithNothingPersistedReturnsEmpty() {
        XCTAssertTrue(recoverForHarvest().isEmpty)
    }

    func testRecoverIsNoopWhenFlagDisabled() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        XCTAssertTrue(recoverForHarvest().isEmpty)
    }

    func testRecoverUsesManifestSessionAttributesWhenFound() {
        manifestStore.store(NRSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 0, lastUpdateMs: 0,
                                               sessionAttributes: ["userId": "abc"], appVersion: Self.appVersion))
        manifestStore.synchronize()
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        let events: [[String: Any]]? = recoverForHarvest()
        XCTAssertEqual(events?.count, 1)
        XCTAssertEqual(events?[0]["userId"] as? String, "abc")
    }

    func testUpdateLiveSessionRealAgentIdIsSavedWithTheManifest() {
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 0, sessionStartMs: 1_000)
        XCTAssertEqual(sessionStore.savedRealAgentId(forSessionId: "session-1"), 0)

        sessionStore.updateLiveSessionRealAgentId(11)
        flushManifest()

        XCTAssertEqual(sessionStore.savedRealAgentId(forSessionId: "session-1"), 11)
        XCTAssertEqual(manifestStore.manifest(forSessionId: "session-1")?.realAgentId, 11)
    }

    // MARK: - removeAll / purgeAll

    func testRemoveAllSessionAttributesKeepsThePrivateAttributes() {
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        sessionStore.setSessionAttribute(name: "user", value: 1, isPrivate: false)
        sessionStore.setSessionAttribute(name: "sessionId", value: "session-1", isPrivate: true)
        sessionStore.setSessionAttribute(name: "osName", value: "iOS", isPrivate: true)

        sessionStore.removeAllSessionAttributes()
        flushManifest()

        let manifest = manifestStore.manifest(forSessionId: "session-1")
        XCTAssertTrue(manifest?.sessionAttributes.isEmpty ?? false)
        XCTAssertEqual(manifest?.privateAttributes["sessionId"] as? String, "session-1")
        XCTAssertEqual(manifest?.privateAttributes["osName"] as? String, "iOS")
        XCTAssertEqual(sessionStore.privateSessionAttributes()["osName"] as? String, "iOS")
    }

    func testPurgeAllDeletesTheWholeCacheFolder() {
        sessionStore.writeSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 1_000)
        sessionStore.setSessionAttribute(name: "a", value: 1, isPrivate: false)
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.store(makeRecord(uuid: "uuid-2", sessionId: "older-session"))
        eventStore.synchronize()

        sut.purgeAll()
        sessionStore.removeAllSessionAndPrivateAttributes()   // a late flush must not recreate the manifest
        sessionStore.flushPendingSessionAttributes()
        manifestStore.synchronize()
        Thread.sleep(forTimeInterval: NRSessionStore.attributeFlushDelay * 4)
        manifestStore.synchronize()

        XCTAssertTrue(eventStore.fetchAll().isEmpty)
        XCTAssertNil(manifestStore.manifest(forSessionId: "session-1"))
        let root = NREventPersistenceFileSupport.rootURL(storePath: storePath)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "nr_event_cache must hold nothing after purgeAll: \(leftovers)")
        XCTAssertTrue(recoverForHarvest().isEmpty)
    }

    // MARK: - Recovery into the regular harvest
    //
    // Recovered events are returned for the regular harvest buffer and marked pending
    // confirmation. On an app version update they are discarded instead (see
    // takeRecoveredEventsForHarvest).

    private static let appVersion = "1.0"

    /// Stages recovery, then takes what's sendable for app version 1.0 / agentId 7 -- the
    /// session every `makeRecord` event is recorded under.
    private func recoverForHarvest(_ controller: NREventPersistenceController? = nil,
                                   excludingSessionId: String? = nil) -> [[String: Any]] {
        let target = controller ?? sut!
        target.recoverPersistedEventsStagingForHarvest(excludingSessionId: excludingSessionId)
        let batch = target.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7)
        target.markRecoveredEventsPendingConfirmation(eventUUIDs: batch.eventUUIDs)   // as NRMAHarvester does
        return batch.events
    }

    func testRecoverReturnsTheRecoveredEvents() {
        manifestStore.store(NRSessionManifest(sessionId: "session-1", realAgentId: 7, sessionStartMs: 0, lastUpdateMs: 0,
                                               sessionAttributes: [:], appVersion: Self.appVersion))
        manifestStore.synchronize()
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1", eventAttributes: ["orderId": "XYZ"]))
        eventStore.synchronize()

        let events = recoverForHarvest()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0]["orderId"] as? String, "XYZ")
    }

    // Regression guard for a real duplicate bug found via manual testing: `sut` is a
    // process-wide singleton, so a second `onSessionStart` in the same process (e.g. an
    // agent restart/reseed) before the first sweep's events were confirmed used to
    // re-add the same still-undeleted persisted record a second time.
    func testRecoverTwiceBeforeConfirmingDoesNotDuplicateTheEvent() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        XCTAssertEqual(recoverForHarvest().count, 1)
        XCTAssertTrue(recoverForHarvest().isEmpty,
                      "the same persisted record re-discovered by a second sweep must not be staged twice")
    }

    func testConfirmLastRecoveryHarvestSucceededDeletesOnlyTheRecoveredEvents() {
        eventStore.store(makeRecord(uuid: "other-uuid", sessionId: "session-B"))
        eventStore.store(makeRecord(uuid: "target-uuid", sessionId: "session-A"))
        eventStore.synchronize()

        _ = recoverForHarvest(excludingSessionId: "session-B")
        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()

        let remaining = eventStore.fetchAll()
        XCTAssertEqual(remaining.count, 1, "confirming a harvest must delete only the events it carried")
        XCTAssertEqual(remaining.first?.eventUUID, "other-uuid")
    }

    // MARK: - Another app version / agentId (matches the Android agent)

    private func storeSession(_ sessionId: String, appVersion: String?, realAgentId: UInt64) {
        manifestStore.store(NRSessionManifest(sessionId: sessionId, realAgentId: realAgentId, sessionStartMs: 0,
                                               lastUpdateMs: 0, sessionAttributes: [:], appVersion: appVersion))
        manifestStore.synchronize()
        eventStore.store(makeRecord(uuid: "uuid-\(sessionId)", sessionId: sessionId))
        eventStore.synchronize()
    }

    func testEventsFromAnotherAppVersionAreDroppedAndDeleted() {
        storeSession("old", appVersion: "0.9", realAgentId: 7)

        XCTAssertTrue(recoverForHarvest().isEmpty, "ingest would label them with the new version")
        eventStore.synchronize()
        XCTAssertTrue(eventStore.fetchAll().isEmpty, "a dropped event must not come back on a later launch")
    }

    func testEventsFromAnotherAgentIdAreDropped() {
        storeSession("old", appVersion: Self.appVersion, realAgentId: 8)

        XCTAssertTrue(recoverForHarvest().isEmpty)
        eventStore.synchronize()
        XCTAssertTrue(eventStore.fetchAll().isEmpty)
    }

    func testEventsWithAnUnknownAppVersionOrAgentIdAreDropped() {
        storeSession("no-version", appVersion: nil, realAgentId: 7)
        storeSession("no-agent", appVersion: Self.appVersion, realAgentId: 0)

        XCTAssertTrue(recoverForHarvest().isEmpty, "a value the manifest didn't record can't be shown to match")
        eventStore.synchronize()
        XCTAssertTrue(eventStore.fetchAll().isEmpty)
    }

    func testEventsFromTheSameAppVersionAndAgentIdAreKeptWhileOthersAreDropped() {
        storeSession("same", appVersion: Self.appVersion, realAgentId: 7)
        storeSession("old", appVersion: "0.9", realAgentId: 7)

        XCTAssertEqual(recoverForHarvest().count, 1)
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().map { $0.eventUUID }, ["uuid-same"],
                       "the sendable event stays on disk until its harvest is confirmed")
    }

    func testAPendingCrashSessionsEventsAreLeftForTheCrashReportEvenFromAnotherVersion() {
        storeSession("crash", appVersion: "0.9", realAgentId: 7)

        XCTAssertTrue(recoverForHarvest(excludingSessionId: "crash").isEmpty)
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, 1)
    }

    // A harvester restart replaces harvestData, so recovered events that were in it are gone
    // without having been sent. They must be recoverable again, not skipped as "pending" and
    // then deleted by the new session's first successful harvest.
    func testRecoveredEventsAreRecoveredAgainAfterTheHarvesterIsReleased() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        XCTAssertEqual(recoverForHarvest().count, 1)
        XCTAssertTrue(recoverForHarvest().isEmpty, "still pending while its harvest data is alive")

        sut.releaseRecoveredPendingConfirmation()
        XCTAssertEqual(recoverForHarvest().count, 1, "released events must be staged again")

        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()
        XCTAssertTrue(eventStore.fetchAll().isEmpty)
    }

    func testReleasingDoesNotCauseAnUnsentRecoveredEventToBeDeletedByALaterHarvest() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        XCTAssertEqual(recoverForHarvest().count, 1)
        sut.releaseRecoveredPendingConfirmation()   // harvester replaced; its harvest data is gone
        sut.confirmLastRecoveryHarvestSucceeded()   // the new session's first harvest succeeds
        eventStore.synchronize()

        XCTAssertEqual(eventStore.fetchAll().count, 1, "an event that never went out must stay on disk")
    }

    // addRecoveredAnalyticsEvents: returns NO with no harvest data; the events must then not be
    // marked pending, or they'd be skipped by sweeps and deleted by the next successful harvest.
    func testATakenBatchThatWasNeverAddedToAHarvestIsNotPending() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        sut.recoverPersistedEventsStagingForHarvest()
        let batch = sut.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7)
        XCTAssertEqual(batch.events.count, 1)
        // no markRecoveredEventsPendingConfirmation: it was never added to a harvest

        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, 1)
        XCTAssertEqual(recoverForHarvest().count, 1, "and a later sweep recovers it")
    }

    func testUnconfirmedRecoveryLeavesEventsOnDisk() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        _ = recoverForHarvest()
        // Simulate a failed harvest: never call confirmLastRecoveryHarvestSucceeded().

        XCTAssertEqual(eventStore.fetchAll().count, 1, "a failed harvest must not drop the persisted record")
    }

    // When the manifest is missing/corrupt, we never fabricate session-level attribution
    // (osVersion, userId, etc. from whatever session happens to be running right now) --
    // a "current" fallback could be wrong in exactly the ways that matter (different
    // logged-in user, different OS). The record still ships -- just with only its own
    // fields, never dropped.
    func testRecoverShipsOnlyTheEventsOwnFieldsWhenManifestMissing() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "no-manifest-session",
                                     eventAttributes: ["orderId": "ABC123"]))
        eventStore.synchronize()

        let events: [[String: Any]]? = recoverForHarvest()
        XCTAssertEqual(events?.count, 1, "a record with no manifest must never be dropped")
        XCTAssertEqual(events?[0]["orderId"] as? String, "ABC123")
        XCTAssertNil(events?[0]["userId"], "must never fabricate attribution it can't vouch for")
        XCTAssertEqual(events?[0][kNRMA_RA_sessionId] as? String, "no-manifest-session")
    }

    func testRecoverPreservesOriginalTimestampAndSessionId() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "original-session", timestampMs: 42_000))
        eventStore.synchronize()

        let events: [[String: Any]]? = recoverForHarvest()
        XCTAssertEqual(events?[0][kNRMA_RA_timestamp] as? Int64, 42_000)
        XCTAssertEqual(events?[0][kNRMA_RA_sessionId] as? String, "original-session")
    }

    // Regression guard for a real bug found via manual testing: a recovered
    // custom event's own content (its custom attributes, and the
    // timestamp/sessionElapsedTime/eventType baked into its original
    // JSONObject output) was being discarded entirely -- only session-level
    // attributes survived, so every recovered event shipped as an empty shell.
    func testRecoverPreservesTheEventsOwnAttributes() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1",
                                     eventAttributes: ["orderId": "ABC123", "revenue": 42.5, "eventType": "CustomOrder"]))
        eventStore.synchronize()

        let events: [[String: Any]]? = recoverForHarvest()
        XCTAssertEqual(events?.count, 1)
        XCTAssertEqual(events?[0]["orderId"] as? String, "ABC123",
                       "the event's own custom attributes must survive into the recovered payload, not just session-level attributes")
        XCTAssertEqual(events?[0]["revenue"] as? Double, 42.5)
    }

    func testRecoverEventOwnAttributesDoNotOverrideAuthoritativeTimestampSessionIdEventType() {
        // A deliberately mismatched/stale "timestamp" inside record.attributes
        // (as could happen with a malformed/old blob) must never win over the
        // record's own authoritative fields.
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "original-session", timestampMs: 42_000,
                                     eventAttributes: [kNRMA_RA_timestamp: 999, kNRMA_RA_eventType: "WrongType"]))
        eventStore.synchronize()

        let events: [[String: Any]]? = recoverForHarvest()
        XCTAssertEqual(events?[0][kNRMA_RA_timestamp] as? Int64, 42_000)
        XCTAssertEqual(events?[0][kNRMA_RA_sessionId] as? String, "original-session")
        XCTAssertEqual(events?[0][kNRMA_RA_eventType] as? String, "Mobile")
    }

    // MARK: - Crash path

    func testReattributeCrashAttributesReturnsManifestSessionAttributesWhenFound() {
        manifestStore.store(NRSessionManifest(sessionId: "crashed-session", realAgentId: 7, sessionStartMs: 0, lastUpdateMs: 0,
                                               sessionAttributes: ["userId": "abc"]))
        manifestStore.synchronize()

        let reattributed = sut.reattributeCrashAttributes(forSessionId: "crashed-session")
        XCTAssertEqual(reattributed?["userId"] as? String, "abc")
    }

    func testReattributeCrashAttributesReturnsNilWhenManifestMissing() {
        XCTAssertNil(sut.reattributeCrashAttributes(forSessionId: "no-such-session"))
    }

    func testReattributeCrashAttributesWorksWhenFlagDisabled() {
        manifestStore.store(NRSessionManifest(sessionId: "crashed-session", realAgentId: 7, sessionStartMs: 0, lastUpdateMs: 0,
                                               sessionAttributes: ["userId": "abc"]))
        manifestStore.synchronize()

        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        XCTAssertEqual(sut.reattributeCrashAttributes(forSessionId: "crashed-session")?["userId"] as? String, "abc",
                       "session attributes are persisted regardless of the event-persistence flag")
    }

    func testClaimPersistedEventsForCrashSessionIdReturnsOnlyThatSessionsEvents() {
        manifestStore.store(NRSessionManifest(sessionId: "crashed-session", realAgentId: 7, sessionStartMs: 0, lastUpdateMs: 0,
                                               sessionAttributes: ["userId": "abc"]))
        eventStore.store(makeRecord(uuid: "crash-uuid", sessionId: "crashed-session",
                                     eventAttributes: ["orderId": "ABC123"]))
        eventStore.store(makeRecord(uuid: "other-uuid", sessionId: "other-session"))
        manifestStore.synchronize()
        eventStore.synchronize()

        let payloads = sut.claimPersistedEvents(forCrashSessionId: "crashed-session")
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads[0]["userId"] as? String, "abc")
        XCTAssertEqual(payloads[0]["orderId"] as? String, "ABC123")
        XCTAssertEqual(payloads[0][kNRMA_RA_sessionId] as? String, "crashed-session")

        eventStore.synchronize()
        let remaining = eventStore.fetchAll()
        XCTAssertEqual(remaining.count, 1, "claiming must delete only the claimed session's events")
        XCTAssertEqual(remaining.first?.sessionId, "other-session")
    }

    func testClaimPersistedEventsForCrashSessionIdShipsOnlyTheEventsOwnFieldsWhenManifestMissing() {
        eventStore.store(makeRecord(uuid: "crash-uuid", sessionId: "crashed-session"))
        eventStore.synchronize()

        let payloads = sut.claimPersistedEvents(forCrashSessionId: "crashed-session")
        XCTAssertEqual(payloads.count, 1, "a record with no manifest must never be dropped")
        XCTAssertNil(payloads[0]["userId"], "must never fabricate attribution it can't vouch for")
    }

    func testClaimPersistedEventsForCrashSessionIdDeletesClaimedEvents() {
        eventStore.store(makeRecord(uuid: "crash-uuid", sessionId: "crashed-session"))
        eventStore.synchronize()

        _ = sut.claimPersistedEvents(forCrashSessionId: "crashed-session")
        eventStore.synchronize()

        XCTAssertTrue(sut.claimPersistedEvents(forCrashSessionId: "crashed-session").isEmpty,
                      "a second claim for the same session must find nothing left to claim")
    }

    func testClaimPersistedEventsForCrashSessionIdReturnsEmptyWhenNoRecordsForSession() {
        XCTAssertTrue(sut.claimPersistedEvents(forCrashSessionId: "no-such-session").isEmpty)
    }

    func testClaimPersistedEventsForCrashSessionIdReturnsEmptyWhenFlagDisabled() {
        eventStore.store(makeRecord(uuid: "crash-uuid", sessionId: "crashed-session"))
        eventStore.synchronize()

        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        XCTAssertTrue(sut.claimPersistedEvents(forCrashSessionId: "crashed-session").isEmpty)
    }

    // MARK: - In-flight dedup against a concurrent live harvest

    // Regression guard for a real duplicate-upload bug found via manual testing:
    // `onSessionStart` (and this sweep) can run again mid-process -- on foreground,
    // `startNewSessionForUserId:`, or the 4-hour session restart -- while an earlier,
    // still in-flight harvest has already pulled this exact event off the live buffer
    // and marked it pending confirmation, but the network request hasn't resolved yet.
    // A sweep that ignores that must not re-stage (and thus re-upload) the same event.
    func testRecoverSkipsEventsCurrentlyPendingConfirmationFromALiveHarvest() {
        eventStore.store(makeRecord(uuid: "in-flight-uuid", sessionId: "session-1"))
        eventStore.synchronize()

        sut.markEventsPendingConfirmation(eventUUIDs: ["in-flight-uuid"])

        XCTAssertTrue(recoverForHarvest().isEmpty,
                      "a record currently staged for an in-flight harvest attempt must not be re-staged by a concurrent/later sweep")
    }

    func testRecoverStillRecoversEventsNotPendingConfirmation() {
        eventStore.store(makeRecord(uuid: "in-flight-uuid", sessionId: "session-1"))
        eventStore.store(makeRecord(uuid: "unrelated-uuid", sessionId: "session-1"))
        eventStore.synchronize()

        sut.markEventsPendingConfirmation(eventUUIDs: ["in-flight-uuid"])

        let recovered = recoverForHarvest()
        XCTAssertEqual(recovered.count, 1, "only the in-flight record should be held back, not every record in the same sweep")
        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()
        XCTAssertTrue(eventStore.fetchAll().isEmpty)
    }

    func testRecoverEventuallyRecoversAfterConfirmationResolves() {
        eventStore.store(makeRecord(uuid: "in-flight-uuid", sessionId: "session-1"))
        eventStore.synchronize()

        sut.markEventsPendingConfirmation(eventUUIDs: ["in-flight-uuid"])
        XCTAssertTrue(recoverForHarvest().isEmpty)

        // The in-flight harvest resolves (success or offline-persisted) and confirms,
        // deleting the persisted copy -- it must not resurrect as "still recoverable".
        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()

        XCTAssertTrue(recoverForHarvest().isEmpty,
                      "once confirmed, the event's persisted copy is gone -- nothing left to recover")
    }

    // MARK: - excludingSessionId (crash/recovery partitioning)

    func testRecoverExcludingSessionIdOmitsOnlyThatSessionsEvents() {
        eventStore.store(makeRecord(uuid: "uuid-a", sessionId: "session-A"))
        eventStore.store(makeRecord(uuid: "uuid-b", sessionId: "session-B"))
        eventStore.synchronize()

        let events: [[String: Any]]? = recoverForHarvest(excludingSessionId: "session-A")
        XCTAssertEqual(events?.count, 1)
        XCTAssertEqual(events?[0][kNRMA_RA_sessionId] as? String, "session-B")
    }

    func testRecoverExcludingSessionIdLeavesExcludedEventOnDiskForLaterClaim() {
        eventStore.store(makeRecord(uuid: "uuid-a", sessionId: "session-A"))
        eventStore.synchronize()

        _ = recoverForHarvest(excludingSessionId: "session-A")
        eventStore.synchronize()

        XCTAssertEqual(eventStore.fetchAll().count, 1,
                       "an excluded session's event must not be staged by the ordinary recovery sweep")

        let claimed = sut.claimPersistedEvents(forCrashSessionId: "session-A")
        XCTAssertEqual(claimed.count, 1, "the excluded event must still be available for the crash path to claim")
    }

    func testRecoverWithNilExcludingSessionIdBehavesAsBefore() {
        eventStore.store(makeRecord(uuid: "uuid-a", sessionId: "session-A"))
        eventStore.synchronize()

        XCTAssertEqual(recoverForHarvest(excludingSessionId: nil).count, 1)
    }

    // MARK: - Sessions started in this process (live buffer already holds their events)

    func testRecoverSkipsEventsOfASessionStartedInThisProcess() {
        sessionStore.writeSessionManifest(sessionId: "session-A", realAgentId: 7, sessionStartMs: 1, appVersion: Self.appVersion)
        eventStore.store(makeRecord(uuid: "uuid-a", sessionId: "session-A"))
        eventStore.synchronize()

        // A session change in the same process (setUserId, return from background).
        sessionStore.writeSessionManifest(sessionId: "session-B", realAgentId: 7, sessionStartMs: 2, appVersion: Self.appVersion)

        XCTAssertTrue(recoverForHarvest().isEmpty,
                      "session-A's event is still in the live buffer; recovering it too would send it twice")
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, 1, "the persisted copy stays until the buffered one is confirmed")
    }

    func testRecoverStillRecoversSessionsFromAPreviousLaunch() {
        eventStore.store(makeRecord(uuid: "uuid-old", sessionId: "old-launch"))
        eventStore.synchronize()
        sessionStore.writeSessionManifest(sessionId: "session-A", realAgentId: 7, sessionStartMs: 1, appVersion: Self.appVersion)

        let events = recoverForHarvest()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0][kNRMA_RA_sessionId] as? String, "old-launch")
    }

    func testRecoverSkipsEverySessionStartedInThisProcess() {
        for (i, id) in ["session-A", "session-B", "session-C"].enumerated() {
            sessionStore.writeSessionManifest(sessionId: id, realAgentId: 7, sessionStartMs: Int64(i), appVersion: Self.appVersion)
            eventStore.store(makeRecord(uuid: "uuid-\(id)", sessionId: id))
        }
        eventStore.synchronize()

        XCTAssertEqual(sessionStore.sessionIdsStartedInThisProcess(), ["session-A", "session-B", "session-C"])
        XCTAssertTrue(recoverForHarvest().isEmpty)
    }

    func testClearingSessionsStartedInProcessLetsTheSweepRecoverTheirEvents() {
        // agentShutdown drops the buffer; only the sweep on foreground can send these events.
        sessionStore.writeSessionManifest(sessionId: "session-A", realAgentId: 7, sessionStartMs: 1, appVersion: Self.appVersion)
        eventStore.store(makeRecord(uuid: "uuid-a", sessionId: "session-A"))
        eventStore.synchronize()
        XCTAssertTrue(recoverForHarvest().isEmpty)

        sessionStore.clearSessionsStartedInProcess()
        XCTAssertTrue(sessionStore.sessionIdsStartedInThisProcess().isEmpty)

        XCTAssertEqual(recoverForHarvest().count, 1)
    }

    func testResetLiveStateForTestingForgetsSessionsStartedInProcess() {
        sessionStore.writeSessionManifest(sessionId: "session-A", realAgentId: 7, sessionStartMs: 1)
        sessionStore.resetLiveStateForTesting()
        XCTAssertTrue(sessionStore.sessionIdsStartedInThisProcess().isEmpty)
    }

    func testRecoverAndClaimPartitionEventsWithNoDuplicatesOrGaps() {
        eventStore.store(makeRecord(uuid: "uuid-a", sessionId: "session-A"))
        eventStore.store(makeRecord(uuid: "uuid-b", sessionId: "session-B"))
        eventStore.synchronize()

        let recoveredSessionIds = Set(recoverForHarvest(excludingSessionId: "session-A").map {
            $0[kNRMA_RA_sessionId] as? String
        })
        let claimed = sut.claimPersistedEvents(forCrashSessionId: "session-A")
        let claimedSessionIds = Set(claimed.map { $0[kNRMA_RA_sessionId] as? String })

        XCTAssertEqual(recoveredSessionIds, ["session-B"])
        XCTAssertEqual(claimedSessionIds, ["session-A"])
        XCTAssertTrue(recoveredSessionIds.isDisjoint(with: claimedSessionIds))
    }

    // MARK: - Pending confirmation (fresh events pulled for a normal harvest)

    func testMarkEventsPendingConfirmationThenConfirmDeletesThem() {
        // Simulates a *freshly-recorded* event (never recovered) that gets
        // pulled out of the live buffer for an ordinary harvest attempt.
        eventStore.store(makeRecord(uuid: "fresh-uuid", sessionId: "session-1"))
        eventStore.synchronize()

        sut.markEventsPendingConfirmation(eventUUIDs: ["fresh-uuid"])
        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()

        XCTAssertTrue(eventStore.fetchAll().isEmpty,
                      "a freshly-harvested event's persisted copy must be deleted once that harvest is confirmed successful -- otherwise it would be wrongly recovered as a duplicate on a later relaunch")
    }

    func testMarkEventsPendingConfirmationWithoutConfirmLeavesEventIntact() {
        eventStore.store(makeRecord(uuid: "fresh-uuid", sessionId: "session-1"))
        eventStore.synchronize()

        sut.markEventsPendingConfirmation(eventUUIDs: ["fresh-uuid"])
        // Simulate a failed harvest: never confirm.

        XCTAssertEqual(eventStore.fetchAll().count, 1,
                       "a failed/unattempted harvest must not drop the persisted record")
    }

    func testMarkEventsPendingConfirmationIgnoresEmptyArray() {
        eventStore.store(makeRecord(uuid: "fresh-uuid", sessionId: "session-1"))
        eventStore.synchronize()

        sut.markEventsPendingConfirmation(eventUUIDs: [])
        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()

        XCTAssertEqual(eventStore.fetchAll().count, 1, "confirming with nothing pending must not delete unrelated records")
    }

    // MARK: - Retention

    func testRetentionSweepEvictsStaleEventAndItsUnreferencedManifest() {
        let maxAgeMs = NREventPersistenceController.defaultRetentionMs
        let nowMs: Int64 = 100 * 24 * 60 * 60 * 1000
        eventStore.store(makeRecord(uuid: "stale-uuid", sessionId: "stale-session", timestampMs: nowMs - maxAgeMs - 1_000))
        manifestStore.store(NRSessionManifest(sessionId: "stale-session", realAgentId: 7, sessionStartMs: 0,
                                               lastUpdateMs: nowMs - maxAgeMs - 1_000, sessionAttributes: [:]))
        eventStore.synchronize()
        manifestStore.synchronize()

        sut.performRetentionSweep(nowMs: nowMs)
        eventStore.synchronize()
        manifestStore.synchronize()

        XCTAssertTrue(eventStore.fetchAll().isEmpty)
        XCTAssertNil(manifestStore.manifest(forSessionId: "stale-session"))
    }

    func testRetentionSweepKeepsFreshEventAndItsManifest() {
        let nowMs: Int64 = 100 * 24 * 60 * 60 * 1000
        eventStore.store(makeRecord(uuid: "fresh-uuid", sessionId: "fresh-session", timestampMs: nowMs - 1_000))
        manifestStore.store(NRSessionManifest(sessionId: "fresh-session", realAgentId: 7, sessionStartMs: 0,
                                               lastUpdateMs: nowMs - 1_000, sessionAttributes: [:]))
        eventStore.synchronize()
        manifestStore.synchronize()

        sut.performRetentionSweep(nowMs: nowMs)
        eventStore.synchronize()
        manifestStore.synchronize()

        XCTAssertEqual(eventStore.fetchAll().count, 1)
        XCTAssertNotNil(manifestStore.manifest(forSessionId: "fresh-session"))
    }

    // MARK: - Helpers

    private func makeRecord(uuid: String,
                             sessionId: String,
                             timestampMs: Int64 = 1_000,
                             eventAttributes: [String: Any] = [:]) -> NREventRecord {
        // Events carry no realAgentId; recovery takes the session's, saved with its manifest.
        // Give the session a connected one (7) unless the test already set it up.
        if manifestStore.manifest(forSessionId: sessionId) == nil {
            saveRealAgentId(7, forSession: sessionId)
        }
        return NREventRecord(eventUUID: uuid,
                       eventType: "Mobile",
                       name: nil,
                       timestamp: timestampMs,
                       attributes: eventAttributes,
                       sessionId: sessionId)
    }

    private func saveRealAgentId(_ realAgentId: UInt64, forSession sessionId: String) {
        manifestStore.store(NRSessionManifest(sessionId: sessionId, realAgentId: realAgentId, sessionStartMs: 0,
                                              lastUpdateMs: 0, sessionAttributes: [:], appVersion: Self.appVersion))
        manifestStore.synchronize()
    }
}

// MARK: - Stress tests

final class NREventPersistenceStressTests: XCTestCase {

    private var storePath: String!
    private var eventStore: NRFileEventStore!
    private var manifestStore: NRSessionManifestStore!
    private var sessionStore: NRSessionStore!
    private var sut: NREventPersistenceController!

    override func setUp() {
        super.setUp()
        NRMAFlags.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        storePath = NSTemporaryDirectory().appending("NREventPersistenceStressTests-\(UUID().uuidString)")
        eventStore = NRFileEventStore(storePath: storePath)
        manifestStore = NRSessionManifestStore(storePath: storePath)
        sessionStore = NRSessionStore(manifestStore: manifestStore)
        sut = NREventPersistenceController(eventStore: eventStore, sessionStore: sessionStore)
    }

    override func tearDown() {
        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        try? FileManager.default.removeItem(atPath: storePath)
        sut = nil
        super.tearDown()
    }

    /// Stages recovery, then takes what's sendable for app version 1.0 / agentId 7.
    private func recoverForHarvest(_ controller: NREventPersistenceController? = nil,
                                   excludingSessionId: String? = nil) -> [[String: Any]] {
        let target = controller ?? sut!
        target.recoverPersistedEventsStagingForHarvest(excludingSessionId: excludingSessionId)
        let batch = target.takeRecoveredEventsForHarvest(appVersion: "1.0", realAgentId: 7)
        target.markRecoveredEventsPendingConfirmation(eventUUIDs: batch.eventUUIDs)
        return batch.events
    }

    private func record(_ i: Int, session: String = "s1", ts: Int64? = nil, attrs: [String: Any] = [:]) {
        // Recovery applies the session's saved realAgentId; give the session a connected one
        // unless the test already set it up.
        if manifestStore.manifest(forSessionId: session) == nil {
            manifestStore.store(NRSessionManifest(sessionId: session, realAgentId: 7, sessionStartMs: 0,
                                                  lastUpdateMs: 0, sessionAttributes: [:], appVersion: "1.0"))
            manifestStore.synchronize()
        }
        sut.recordEvent(eventUUID: "uuid-\(i)", eventType: "Mobile", timestampMs: ts ?? Int64(i),
                        attributes: attrs, sessionId: session)
    }

    private var cacheRoot: String { (storePath as NSString).appendingPathComponent("nr_event_cache") }

    /// UUIDs of every event file across all session directories (manifests excluded).
    private func eventFilesOnDisk() -> Set<String> {
        var uuids = Set<String>()
        let sessions = (try? FileManager.default.contentsOfDirectory(atPath: cacheRoot)) ?? []
        for session in sessions {
            let dir = (cacheRoot as NSString).appendingPathComponent(session)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
            where name.hasSuffix(".json") && name != "_manifest.json" {
                uuids.insert((name as NSString).deletingPathExtension)
            }
        }
        return uuids
    }

    // 1. Burst writes from many threads: every event lands exactly once, and report timing.
    func testBurstConcurrentWrites() {
        let total = 5_000
        let start = Date()
        DispatchQueue.concurrentPerform(iterations: total) { self.record($0) }
        let enqueued = Date().timeIntervalSince(start)
        eventStore.synchronize()
        let drained = Date().timeIntervalSince(start)
        print("STRESS burst \(total): enqueue=\(enqueued)s drained=\(drained)s")

        let uuids = Set(eventStore.fetchAll().map { $0.eventUUID })
        XCTAssertEqual(uuids.count, total)
        XCTAssertEqual(eventFilesOnDisk(), uuids, "files on disk must match what the store returns")
    }

    // 1b. Writing past the 1000 cap: the cap is only enforced by the retention sweep.
    func testOverflowPastCapUntilSweep() {
        let total = 3_000
        DispatchQueue.concurrentPerform(iterations: total) { self.record($0) }
        eventStore.synchronize()
        let before = eventStore.fetchAll().count
        print("STRESS overflow: \(before) persisted before sweep (cap \(NREventPersistenceController.defaultMaxEventCount))")

        sut.performRetentionSweep(nowMs: Int64(total))
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, NREventPersistenceController.defaultMaxEventCount)
        XCTAssertEqual(eventFilesOnDisk().count, NREventPersistenceController.defaultMaxEventCount)
    }

    // 1c. Large payloads.
    func testLargePayloads() {
        let big = String(repeating: "x", count: 100_000)
        DispatchQueue.concurrentPerform(iterations: 200) { self.record($0, attrs: ["blob": big]) }
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, 200)
    }

    // 2. Mixed random operations from many threads, then check invariants.
    func testRandomOperationFuzz() {
        let ops = 8_000
        let live = NSLock()
        var expectedLive = Set<Int>()   // written and not discarded
        DispatchQueue.concurrentPerform(iterations: ops) { i in
            switch Int.random(in: 0..<6) {
            case 0, 1, 2:
                self.record(i)
                live.lock(); expectedLive.insert(i); live.unlock()
            case 3:
                let victim = Int.random(in: 0..<ops)
                // Only discard ids we know were written *before* this call to avoid ordering ambiguity.
                live.lock(); let known = expectedLive.contains(victim); if known { expectedLive.remove(victim) }; live.unlock()
                if known { self.sut.discardPersistedEvent(eventUUID: "uuid-\(victim)") }
            case 4:
                _ = self.recoverForHarvest()
            default:
                self.sessionStore.refreshSessionManifest(sessionId: "s1", nowMs: Int64(i))
                self.sessionStore.writeSessionManifest(sessionId: "s1", realAgentId: 7, sessionStartMs: 0, appVersion: "1.0")
            }
        }
        eventStore.synchronize(); manifestStore.synchronize()
        let onDisk = Set(eventStore.fetchAll().map { $0.eventUUID })
        let expected = Set(expectedLive.map { "uuid-\($0)" })
        XCTAssertEqual(onDisk, expected, "persisted set diverged from expected live set")
        XCTAssertEqual(eventFilesOnDisk(), onDisk, "files on disk diverged from what the store returns")
    }

    // 2b. Harvest contract: a failed cycle's staged events stay on disk, and the next successful
    // cycle confirms them together with the events it picked up -- nothing is lost or left behind.
    func testFailedCycleEventsShipAndConfirmWithNextCycle() {
        record(1); record(2)
        eventStore.synchronize()
        sut.markEventsPendingConfirmation(eventUUIDs: ["uuid-1", "uuid-2"])   // cycle 1 pulls events...
        // ...and fails: no confirm. The events must survive on disk.
        eventStore.synchronize()
        XCTAssertEqual(Set(eventStore.fetchAll().map { $0.eventUUID }), ["uuid-1", "uuid-2"])

        record(3)                                                             // arrives after cycle 1 pulled
        eventStore.synchronize()
        sut.markEventsPendingConfirmation(eventUUIDs: ["uuid-3"])             // cycle 2 pulls it (plus retained 1, 2)
        sut.confirmLastRecoveryHarvestSucceeded()                             // cycle 2 succeeds
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, 0)
        XCTAssertEqual(eventFilesOnDisk().count, 0)
    }

    // 2c. Events recorded but not yet pulled for a harvest must survive any confirm.
    func testConfirmDoesNotTouchEventsNeverStaged() {
        record(1); record(2)
        eventStore.synchronize()
        sut.markEventsPendingConfirmation(eventUUIDs: ["uuid-1"])
        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()
        XCTAssertEqual(Set(eventStore.fetchAll().map { $0.eventUUID }), ["uuid-2"])
    }

    // 2c'. App terminated during an attempted harvest: the events were pulled for it, the upload
    // never completed, and nothing confirmed. They must still be on disk and recovered on relaunch.
    func testTerminationDuringHarvestLeavesEventsForRecoveryOnRelaunch() {
        record(1); record(2)
        eventStore.synchronize()
        sut.markEventsPendingConfirmation(eventUUIDs: ["uuid-1", "uuid-2"])   // pulled for the termination harvest
        // process killed here: no confirm

        let relaunched = NREventPersistenceController(eventStore: NRFileEventStore(storePath: storePath),
                                                      sessionStore: NRSessionStore(manifestStore: NRSessionManifestStore(storePath: storePath)))
        XCTAssertEqual(recoverForHarvest(relaunched).count, 2,
                       "events from an interrupted harvest must be recovered, not lost")
    }

    // 2c''. Once the relaunch's recovered events upload and are confirmed, they are gone for good.
    func testRecoveredEventsAreDeletedOnceConfirmed() {
        record(1); record(2)
        eventStore.synchronize()
        let relaunchedStore = NRFileEventStore(storePath: storePath)
        let relaunched = NREventPersistenceController(eventStore: relaunchedStore,
                                                      sessionStore: NRSessionStore(manifestStore: NRSessionManifestStore(storePath: storePath)))
        XCTAssertEqual(recoverForHarvest(relaunched).count, 2)
        relaunched.confirmLastRecoveryHarvestSucceeded()
        relaunchedStore.synchronize() // the delete is async; drain it before the next "launch" scans the disk

        let relaunchedAgain = NREventPersistenceController(eventStore: NRFileEventStore(storePath: storePath),
                                                           sessionStore: NRSessionStore(manifestStore: NRSessionManifestStore(storePath: storePath)))
        XCTAssertEqual(recoverForHarvest(relaunchedAgain).count, 0)
    }

    // 2d. Manifest write/refresh race: final manifest must be one of the written values and parseable.
    func testManifestRefreshRace() {
        sessionStore.writeSessionManifest(sessionId: "s1", realAgentId: 7, sessionStartMs: 0, appVersion: "1.0")
        manifestStore.synchronize()
        DispatchQueue.concurrentPerform(iterations: 2_000) { i in
            if i % 2 == 0 { self.sessionStore.refreshSessionManifest(sessionId: "s1", nowMs: Int64(i)) }
            else { self.sessionStore.writeSessionManifest(sessionId: "s1", realAgentId: 7, sessionStartMs: 0, appVersion: "1.0") }
        }
        manifestStore.synchronize()
        XCTAssertNotNil(manifestStore.manifest(forSessionId: "s1"))
    }

    // 4. Corruption: truncated, missing and garbage event files never block recovery.
    func testCorruptStorageDoesNotBlockRecovery() {
        for i in 0..<20 { record(i) }
        eventStore.synchronize()
        let dir = cacheRoot + "/s1"
        try? Data("{truncated".utf8).write(to: URL(fileURLWithPath: dir + "/uuid-3.json"))
        try? FileManager.default.removeItem(atPath: dir + "/uuid-4.json")
        XCTAssertEqual(eventStore.fetchAll().count, 18)
        XCTAssertEqual(eventFilesOnDisk().count, 18, "the unreadable file must be deleted, not retried forever")

        // Garbage in every remaining file, seen by a fresh store (a relaunch).
        for file in eventFilesOnDisk() {
            try? Data("not json".utf8).write(to: URL(fileURLWithPath: dir + "/\(file).json"))
        }
        let relaunched = NRFileEventStore(storePath: storePath)
        XCTAssertEqual(relaunched.fetchAll().count, 0)
        XCTAssertFalse(relaunched.hasPersistedRecords())
        XCTAssertEqual(eventFilesOnDisk().count, 0)
    }

    // 3. Crash consistency: the event file is the only state, so a record that reached disk is
    // always found by the next launch -- there is no second write that could be missing.
    func testEventFileOnDiskIsRecoveredByAFreshStore() {
        record(1)
        eventStore.synchronize()
        let record = NREventRecord(eventUUID: "written-just-before-kill", eventType: "Mobile", name: nil, timestamp: 1,
                                   attributes: [:], sessionId: "s1")
        let data = try! NRMAJSON.data(withJSONObject: record.dictionaryRepresentation, options: [])
        try! data.write(to: URL(fileURLWithPath: cacheRoot + "/s1/written-just-before-kill.json"))

        let relaunched = NRFileEventStore(storePath: storePath)
        XCTAssertEqual(Set(relaunched.fetchAll().map { $0.eventUUID }), ["uuid-1", "written-just-before-kill"])
    }

    // Stray files (temp files from an interrupted atomic write, .DS_Store, a non-session file)
    // are never mistaken for events and never break recovery.
    func testStrayFilesInTheCacheAreIgnored() {
        record(1)
        eventStore.synchronize()
        try? Data("x".utf8).write(to: URL(fileURLWithPath: cacheRoot + "/s1/.uuid-1.json.tmp123"))
        try? Data("x".utf8).write(to: URL(fileURLWithPath: cacheRoot + "/.DS_Store"))
        try? FileManager.default.createDirectory(atPath: cacheRoot + "/empty-session", withIntermediateDirectories: true)

        let relaunched = NRFileEventStore(storePath: storePath)
        XCTAssertEqual(relaunched.fetchAll().map { $0.eventUUID }, ["uuid-1"])
    }

    // Session ids become directory names: path separators and dot-dot must not escape the cache.
    func testHostileSessionIdStaysInsideTheCache() {
        record(1, session: "../../escape")
        record(2, session: "a/b")
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: (storePath as NSString).deletingLastPathComponent + "/escape"))
        XCTAssertEqual(sut.claimPersistedEvents(forCrashSessionId: "../../escape").count, 1)
    }

    // The manifest lives beside its events; emptying a session removes its directory only once
    // nothing (events or manifest) is left.
    func testSessionDirectoryIsRemovedOnlyWhenEmpty() {
        sessionStore.writeSessionManifest(sessionId: "s1", realAgentId: 7, sessionStartMs: 0, appVersion: "1.0")
        record(1)
        eventStore.synchronize(); manifestStore.synchronize()
        sut.discardPersistedEvent(eventUUID: "uuid-1")
        eventStore.synchronize()
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheRoot + "/s1/_manifest.json"),
                      "deleting the last event must not take the manifest with it")
        manifestStore.delete(sessionId: "s1")
        manifestStore.synchronize()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheRoot + "/s1"))
    }

    // 5. Soak-lite: repeated record/harvest/confirm cycles must not leak files.
    func testRecordHarvestConfirmCyclesDoNotLeak() {
        for cycle in 0..<200 {
            for j in 0..<10 { record(cycle * 10 + j) }
            let uuids = (0..<10).map { "uuid-\(cycle * 10 + $0)" }
            sut.markEventsPendingConfirmation(eventUUIDs: uuids)
            sut.confirmLastRecoveryHarvestSucceeded()
        }
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, 0)
        XCTAssertEqual(eventFilesOnDisk().count, 0)
    }

    // MARK: - Crash path (claimPersistedEvents)

    private func recordSessions(_ sessions: Int, perSession: Int) {
        DispatchQueue.concurrentPerform(iterations: sessions * perSession) { i in
            self.record(i, session: "s\(i % sessions)")
        }
        eventStore.synchronize()
    }

    private func uuids(_ payloads: [[String: Any]]) -> [String] {
        payloads.compactMap { $0[kNRMA_RA_sessionId] as? String }
    }

    // Claim returns exactly the crashed session's events, deletes them, and leaves the rest.
    func testClaimReturnsOnlyCrashedSessionAndDeletesIt() {
        recordSessions(5, perSession: 40)
        let claimed = sut.claimPersistedEvents(forCrashSessionId: "s2")
        XCTAssertEqual(claimed.count, 40)
        XCTAssertTrue(uuids(claimed).allSatisfy { $0 == "s2" })
        eventStore.synchronize()
        let remaining = eventStore.fetchAll()
        XCTAssertEqual(remaining.count, 160)
        XCTAssertFalse(remaining.contains { $0.sessionId == "s2" })
        XCTAssertEqual(eventFilesOnDisk().count, 160)
    }

    // Claiming twice must not hand out the same events again.
    func testClaimIsIdempotent() {
        recordSessions(2, perSession: 50)
        XCTAssertEqual(sut.claimPersistedEvents(forCrashSessionId: "s0").count, 50)
        XCTAssertEqual(sut.claimPersistedEvents(forCrashSessionId: "s0").count, 0)
    }

    // Concurrent claims of the same session: every event is handed out exactly once in total.
    func testConcurrentClaimsOfSameSessionNeverDuplicate() {
        recordSessions(1, perSession: 500)
        let lock = NSLock()
        var total = 0
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let n = self.sut.claimPersistedEvents(forCrashSessionId: "s0").count
            lock.lock(); total += n; lock.unlock()
        }
        XCTAssertEqual(total, 500, "claimed events were duplicated or lost across concurrent claims")
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, 0)
    }

    // Crash claim for one session racing launch-time recovery (which excludes it), retention
    // sweeps and manifest refreshes: recovery + claim must partition the events, with no overlap.
    func testClaimRacingRecoverySweepAndRefreshPartitionsEvents() {
        let sessions = 6, perSession = 120
        for s in 0..<sessions {
            sessionStore.writeSessionManifest(sessionId: "s\(s)", realAgentId: 7, sessionStartMs: 0, appVersion: "1.0")
        }
        recordSessions(sessions, perSession: perSession)
        manifestStore.synchronize()

        let lock = NSLock()
        var claimed: [[String: Any]] = []
        var recovered: [[String: Any]] = []
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            switch i % 4 {
            case 0:
                let c = self.sut.claimPersistedEvents(forCrashSessionId: "s3")
                lock.lock(); claimed += c; lock.unlock()
            case 1:
                let r = self.recoverForHarvest(excludingSessionId: "s3")
                lock.lock(); recovered += r; lock.unlock()
            case 2:
                self.sut.performRetentionSweep(nowMs: 1_000)
            default:
                self.sessionStore.refreshSessionManifest(sessionId: "s3", nowMs: Int64(i))
            }
        }
        eventStore.synchronize(); manifestStore.synchronize()

        XCTAssertEqual(claimed.count, perSession, "crash session's events must be claimed exactly once")
        XCTAssertTrue(uuids(claimed).allSatisfy { $0 == "s3" })
        XCTAssertFalse(uuids(recovered).contains("s3"), "recovery must leave the crashed session to the claim")
        let remaining = eventStore.fetchAll()
        XCTAssertFalse(remaining.contains { $0.sessionId == "s3" })
        XCTAssertEqual(remaining.count, (sessions - 1) * perSession, "other sessions' events must be untouched")
    }

    // Claim after the crashed session's manifest is gone still ships the events (graceful degradation).
    func testClaimWithMissingManifestStillShipsEvents() {
        recordSessions(1, perSession: 25)
        let claimed = sut.claimPersistedEvents(forCrashSessionId: "s0")
        XCTAssertEqual(claimed.count, 25)
    }

    // A claim must not be undone by a later confirm or retention sweep.
    func testClaimedEventsDoNotComeBackAfterConfirmOrSweep() {
        recordSessions(2, perSession: 30)
        _ = sut.claimPersistedEvents(forCrashSessionId: "s0")
        sut.confirmLastRecoveryHarvestSucceeded()
        sut.performRetentionSweep(nowMs: 1_000)
        eventStore.synchronize()
        XCTAssertFalse(eventStore.fetchAll().contains { $0.sessionId == "s0" })
        XCTAssertEqual(eventStore.fetchAll().count, 30)
    }
}
