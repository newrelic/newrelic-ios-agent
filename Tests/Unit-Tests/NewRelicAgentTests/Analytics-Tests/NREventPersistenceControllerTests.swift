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
    /// session every `makeRecord` event is recorded under. Each call is a sweep: it starts a new
    /// agent lifetime first, since a controller only sweeps once per lifetime.
    private func recoverForHarvest(_ controller: NREventPersistenceController? = nil,
                                   excludingSessionId: String? = nil) -> [[String: Any]] {
        let target = controller ?? sut!
        target.resetRecoveryForNewAgentLifetime()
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
    // this sweep can run again mid-process -- after an `agentShutdown` and re-init on
    // foreground -- while an earlier,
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

    // MARK: - The live session (its events are still in the live buffer)

    func testRecoverSkipsEventsOfTheLiveSession() {
        sessionStore.writeSessionManifest(sessionId: "session-A", realAgentId: 7, sessionStartMs: 1, appVersion: Self.appVersion)
        eventStore.store(makeRecord(uuid: "uuid-a", sessionId: "session-A"))
        eventStore.synchronize()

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

    func testRecoverBeforeTheLiveSessionHasAManifestSkipsNothing() {
        eventStore.store(makeRecord(uuid: "uuid-old", sessionId: "old-launch"))
        eventStore.synchronize()
        XCTAssertNil(sessionStore.liveSessionId)

        XCTAssertEqual(recoverForHarvest().count, 1)
    }

    func testRecoveringAsAFreshLaunchDoesNotSkipTheLiveSession() {
        sessionStore.writeSessionManifest(sessionId: "session-A", realAgentId: 7, sessionStartMs: 1, appVersion: Self.appVersion)
        eventStore.store(makeRecord(uuid: "uuid-a", sessionId: "session-A"))
        eventStore.synchronize()

        sut.recoverPersistedEventsStagingAsFreshLaunchForTesting()
        let batch = sut.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7)
        XCTAssertEqual(batch.eventUUIDs, ["uuid-a"])
    }

    func testResetLiveStateForTestingForgetsTheLiveSession() {
        sessionStore.writeSessionManifest(sessionId: "session-A", realAgentId: 7, sessionStartMs: 1)
        sessionStore.resetLiveStateForTesting()
        XCTAssertNil(sessionStore.liveSessionId)
    }

    // MARK: - Once per agent lifetime

    // `onSessionStart` also runs on startNewSessionForUserId: and the 4-hour restart. The
    // sweep doesn't re-read the disk for those.
    func testRecoverSweepsOnlyOncePerAgentLifetime() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "old-launch"))
        eventStore.synchronize()
        sut.recoverPersistedEventsStagingForHarvest()

        eventStore.store(makeRecord(uuid: "uuid-2", sessionId: "old-launch"))
        eventStore.synchronize()
        sut.recoverPersistedEventsStagingForHarvest()   // a repeat session start in the same lifetime

        let batch = sut.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7)
        XCTAssertEqual(batch.eventUUIDs, ["uuid-1"], "the second sweep must not have read the disk")
        XCTAssertEqual(eventStore.fetchAll().count, 2)
    }

    func testRecoverSweepsAgainAfterTheAgentLifetimeIsReset() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-A"))
        eventStore.synchronize()
        sut.recoverPersistedEventsStagingForHarvest()
        _ = sut.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7)   // never added to a harvest

        // agentShutdown drops the live buffer; the next init's sweep is the only way to send them.
        sut.resetRecoveryForNewAgentLifetime()
        sut.recoverPersistedEventsStagingForHarvest()
        let batch = sut.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7)
        XCTAssertEqual(batch.eventUUIDs, ["uuid-1"])
    }

    func testRecoverWithTheFlagDisabledDoesNotUseUpTheLifetimesSweep() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-A"))
        eventStore.synchronize()

        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        sut.recoverPersistedEventsStagingForHarvest()
        NRMAFlags.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)

        sut.recoverPersistedEventsStagingForHarvest()
        XCTAssertEqual(sut.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7).eventUUIDs, ["uuid-1"])
    }

    func testPurgeAllStartsANewAgentLifetime() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-A"))
        eventStore.synchronize()
        sut.recoverPersistedEventsStagingForHarvest()

        sut.purgeAll()
        eventStore.store(makeRecord(uuid: "uuid-2", sessionId: "session-B"))
        eventStore.synchronize()
        sut.recoverPersistedEventsStagingForHarvest()

        XCTAssertEqual(sut.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7).eventUUIDs, ["uuid-2"],
                       "nothing staged before the purge may survive it")
    }

    // MARK: - Flag gating of the confirmation path

    func testPendingConfirmationIsInertWhenTheFlagIsDisabled() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()

        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        sut.markEventsPendingConfirmation(eventUUIDs: ["uuid-1"])
        sut.markRecoveredEventsPendingConfirmation(eventUUIDs: ["uuid-1"])
        sut.confirmLastRecoveryHarvestSucceeded()
        eventStore.synchronize()

        NRMAFlags.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        sut.confirmLastRecoveryHarvestSucceeded()   // nothing was marked, so nothing is deleted
        eventStore.synchronize()
        XCTAssertEqual(eventStore.fetchAll().count, 1)
    }

    func testTakeIsEmptyWhenTheFlagIsDisabled() {
        eventStore.store(makeRecord(uuid: "uuid-1", sessionId: "session-1"))
        eventStore.synchronize()
        sut.recoverPersistedEventsStagingForHarvest()

        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        XCTAssertTrue(sut.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7).events.isEmpty)

        NRMAFlags.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        XCTAssertEqual(sut.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: 7).events.count, 1,
                       "the staged event is still there once the flag is back")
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
        target.resetRecoveryForNewAgentLifetime()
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

// MARK: - Delivery guarantees
//
// End-to-end checks of what the collector receives, across whole app lifetimes: every event is
// delivered exactly once, nothing is added to it or changed, and nothing is lost. `FakeAppProcess`
// drives the controller the way NewRelicAgentInternal, NRMAAnalytics, NRMAEventManager and
// NRMAHarvester do, so a bug in how those calls fit together shows up here.

/// What the collector received. Events are identified by the "id" attribute they were recorded with.
fileprivate final class FakeCollector {
    private(set) var received: [[String: Any]] = []
    /// Handed to offline storage instead, which uploads them separately.
    private(set) var offlineStored: [[String: Any]] = []

    func receive(_ events: [[String: Any]]) { received += events }
    func store(offline events: [[String: Any]]) { offlineStored += events }

    var ids: [Int] { received.compactMap { ($0["id"] as? NSNumber)?.intValue } }
    func count(of id: Int) -> Int { ids.filter { $0 == id }.count }
    /// Times `id` reached either the collector or offline storage.
    func deliveryCount(of id: Int) -> Int {
        count(of: id) + offlineStored.filter { ($0["id"] as? NSNumber)?.intValue == id }.count
    }
}

/// One run of the app: a controller, its stores and the live buffer / harvest data around them.
/// `relaunch()` is a new process over the same cache folder.
fileprivate final class FakeAppProcess {
    enum Outcome {
        case success
        case failure           // the harvest data is kept for the next attempt
        case offlineStored     // handed to offline storage: delivered elsewhere, and confirmed
    }

    static let appVersion = "1.0"

    let storePath: String
    let collector: FakeCollector
    let agentId: UInt64
    let eventStore: NRFileEventStore
    let manifestStore: NRSessionManifestStore
    let sessionStore: NRSessionStore
    let controller: NREventPersistenceController

    private(set) var sessionId = ""
    private(set) var isConnected = false
    /// Exactly what was handed to the controller for each event id.
    private(set) var recordedEvents: [Int: [String: Any]] = [:]
    /// Recorded and not yet pulled for a harvest -- NRMAEventManager's / EventManager's buffer.
    private var buffer: [[String: Any]] = []
    private var bufferUUIDs: [String] = []
    /// NRMAHarvester.harvestData: lives and dies with the harvester.
    private var harvestData: [[String: Any]] = []
    /// Events in `harvestData` that came from the live buffer, as opposed to recovered ones.
    private(set) var freshEventsInHarvestData = 0

    /// The agent ID persisted by an earlier connect (NRMA_getAgentId): 0 on a first-ever launch.
    private var storedAgentId: UInt64

    init(storePath: String, collector: FakeCollector, agentId: UInt64 = 7, storedAgentId: UInt64 = 0) {
        self.storePath = storePath
        self.collector = collector
        self.agentId = agentId
        self.storedAgentId = storedAgentId
        eventStore = NRFileEventStore(storePath: storePath)
        manifestStore = NRSessionManifestStore(storePath: storePath)
        sessionStore = NRSessionStore(manifestStore: manifestStore)
        controller = NREventPersistenceController(eventStore: eventStore, sessionStore: sessionStore)
    }

    private static var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// NewRelicAgentInternal -onSessionStart: write the manifest, then sweep.
    func startSession(attributes: [String: Any] = [:],
                      privateAttributes: [String: Any] = [:],
                      recordingBeforeTheSweep earlyEventIds: [Int] = [],
                      pendingCrashSessionId: String? = nil) {
        sessionId = "session-\(UUID().uuidString)"
        sessionStore.writeSessionManifest(sessionId: sessionId, realAgentId: storedAgentId,
                                          sessionStartMs: Self.nowMs, appVersion: Self.appVersion)
        for (name, value) in attributes {
            sessionStore.setSessionAttribute(name: name, value: value, isPrivate: false)
        }
        for (name, value) in privateAttributes {
            sessionStore.setSessionAttribute(name: name, value: value, isPrivate: true)
        }
        sessionStore.flushPendingSessionAttributes()
        earlyEventIds.forEach { record($0) }
        controller.performRetentionSweep(nowMs: Self.nowMs)
        controller.recoverPersistedEventsStagingForHarvest(excludingSessionId: pendingCrashSessionId)
        controller.pruneFinishedSessions(excludingSessionId: pendingCrashSessionId)
    }

    /// NewRelicAgentInternal -startNewSessionForUserId: (what `setUserId:` triggers): harvest what the
    /// old session recorded, start a new session in the same agent lifetime, then set or remove the
    /// userId. The attribute is applied only after the new session's manifest exists, as in the agent.
    func changeSession(userId: String?, harvestNowOutcome: Outcome = .success) {
        harvest(harvestNowOutcome)
        startSession()
        if let userId {
            sessionStore.setSessionAttribute(name: "userId", value: userId, isPrivate: false)
        } else {
            _ = sessionStore.removeSessionAttribute(name: "userId", isPrivate: false)
        }
        sessionStore.flushPendingSessionAttributes()
    }

    /// NRMAHarvester: connect settles on a data_token, then the staged events are added to harvestData.
    func connect() {
        isConnected = true
        storedAgentId = agentId
        sessionStore.updateLiveSessionRealAgentId(agentId)
        let batch = controller.takeRecoveredEventsForHarvest(appVersion: Self.appVersion, realAgentId: agentId)
        harvestData += batch.events
        controller.markRecoveredEventsPendingConfirmation(eventUUIDs: batch.eventUUIDs)
    }

    @discardableResult
    func record(_ id: Int, attributes extra: [String: Any] = [:]) -> String {
        let uuid = "uuid-\(id)"
        var json: [String: Any] = ["id": id,
                                   "eventType": "Mobile",
                                   "timestamp": Self.nowMs,
                                   "sessionId": sessionId]
        json.merge(extra) { _, new in new }
        recordedEvents[id] = json
        buffer.append(json)
        bufferUUIDs.append(uuid)
        controller.recordEvent(eventUUID: uuid, eventType: "Mobile", timestampMs: (json["timestamp"] as? Int64) ?? Self.nowMs,
                               attributes: json, sessionId: sessionId)
        return uuid
    }

    /// The live buffer evicts an event. False when it isn't in the buffer (already harvested).
    @discardableResult
    func evict(_ id: Int) -> Bool {
        guard let index = buffer.firstIndex(where: { ($0["id"] as? Int) == id }) else { return false }
        controller.discardPersistedEvent(eventUUID: bufferUUIDs[index])
        buffer.remove(at: index)
        bufferUUIDs.remove(at: index)
        return true
    }

    /// The start of a harvest: events leave the buffer for the harvest data and are marked pending.
    func beginHarvest() {
        controller.markEventsPendingConfirmation(eventUUIDs: bufferUUIDs)
        harvestData += buffer
        freshEventsInHarvestData += buffer.count
        buffer = []
        bufferUUIDs = []
    }

    func finishHarvest(_ outcome: Outcome) {
        switch outcome {
        case .success:
            collector.receive(harvestData)
            harvestData = []
            freshEventsInHarvestData = 0
            controller.confirmLastRecoveryHarvestSucceeded()
        case .offlineStored:
            collector.store(offline: harvestData)
            harvestData = []
            freshEventsInHarvestData = 0
            controller.confirmLastRecoveryHarvestSucceeded()
        case .failure:
            break
        }
    }

    func harvest(_ outcome: Outcome) {
        beginHarvest()
        finishHarvest(outcome)
    }

    /// The events of a request that is on the wire: what the collector gets if it completes.
    func takeHarvestDataForDelivery() -> [[String: Any]] { harvestData }

    /// NRMAHarvestController +deinitialize: the harvest data is gone, sent or not.
    func stopHarvester() {
        harvestData = []
        freshEventsInHarvestData = 0
        controller.releaseRecoveredPendingConfirmation()
    }

    /// agentShutdown (backgrounded), then the agent starting again on foreground.
    func shutdownAndReinitialize() {
        stopHarvester()
        buffer = []
        bufferUUIDs = []
        controller.resetRecoveryForNewAgentLifetime()
        isConnected = false
        startSession()
        connect()
    }

    /// Everything queued so far reaches the disk -- what a kill leaves behind.
    func settle() {
        sessionStore.flushPendingSessionAttributes()
        manifestStore.synchronize()
        eventStore.synchronize()
    }

    /// Kills this process and starts another over the same cache folder.
    func relaunch() -> FakeAppProcess {
        settle()
        return FakeAppProcess(storePath: storePath, collector: collector, agentId: agentId, storedAgentId: storedAgentId)
    }

    /// A fresh launch that connects and sends everything it has.
    func relaunchAndDrain() -> FakeAppProcess {
        let next = relaunch()
        next.startSession()
        next.connect()
        next.harvest(.success)
        return next
    }
}

final class NREventDeliveryGuaranteeTests: XCTestCase {

    fileprivate var storePath: String!
    fileprivate var collector: FakeCollector!

    override func setUp() {
        super.setUp()
        NRMAFlags.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        storePath = NSTemporaryDirectory().appending("NREventDeliveryGuaranteeTests-\(UUID().uuidString)")
        collector = FakeCollector()
    }

    override func tearDown() {
        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        try? FileManager.default.removeItem(atPath: storePath)
        super.tearDown()
    }

    fileprivate func launch() -> FakeAppProcess {
        let process = FakeAppProcess(storePath: storePath, collector: collector)
        process.startSession()
        return process
    }

    private func assertDeliveredExactlyOnce(_ ids: [Int], file: StaticString = #filePath, line: UInt = #line) {
        for id in ids {
            XCTAssertEqual(collector.count(of: id), 1, "event \(id) must reach the collector exactly once", file: file, line: line)
        }
        XCTAssertEqual(Set(collector.ids), Set(ids), "only the expected events may be delivered", file: file, line: line)
        XCTAssertEqual(collector.ids.count, ids.count, file: file, line: line)
    }

    private func assertCacheHoldsNoEvents(_ process: FakeAppProcess, file: StaticString = #filePath, line: UInt = #line) {
        process.settle()
        XCTAssertTrue(process.eventStore.fetchAll().isEmpty, "a delivered event must not stay on disk", file: file, line: line)
    }

    // MARK: Exactly once

    func testEventsOfACrashedLaunchAreDeliveredExactlyOnceByTheNextLaunch() {
        let first = launch()
        first.connect()
        (1...5).forEach { first.record($0) }

        let second = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3, 4, 5])

        let third = second.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3, 4, 5])
        assertCacheHoldsNoEvents(third)
    }

    func testEventsRecordedBeforeTheFirstConnectAreStillDelivered() {
        let first = launch()
        first.record(1)            // before connect: the session's agent ID is still 0
        first.connect()
        first.record(2)

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2])
    }

    func testAnEventThatWasSentIsNeverSentAgainByALaterLaunch() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.harvest(.success)
        first.record(4)

        let second = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3, 4])
        _ = second.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3, 4])
    }

    func testFailedHarvestsKeepEventsUntilOneSucceeds() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.harvest(.failure)
        first.record(4)
        first.harvest(.failure)
        XCTAssertTrue(collector.ids.isEmpty)

        first.harvest(.success)
        assertDeliveredExactlyOnce([1, 2, 3, 4])

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3, 4])
    }

    func testKilledAfterAFailedHarvestTheNextLaunchDeliversTheEventsOnce() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.harvest(.failure)

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3])
    }

    func testKilledMidHarvestTheNextLaunchDeliversTheEventsOnce() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.beginHarvest()      // the request is in flight when the process dies

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3])
    }

    func testAnOfflineStoredHarvestIsNotRecoveredAgain() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.harvest(.offlineStored)

        let second = first.relaunchAndDrain()
        XCTAssertTrue(collector.ids.isEmpty, "offline storage owns these now; recovering them too would send them twice")
        assertCacheHoldsNoEvents(second)
    }

    func testRecoveredEventsThatNeverLeftTheHarvesterAreDeliveredOnceAfterAReinitialize() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }

        let second = first.relaunch()
        second.startSession()
        second.connect()          // recovered into the harvest data...
        second.stopHarvester()    // ...which is thrown away before it uploads
        second.harvest(.success)  // a harvest that confirms must not delete what never went out
        XCTAssertTrue(collector.ids.isEmpty)
        second.settle()
        XCTAssertEqual(second.eventStore.fetchAll().count, 3, "unsent recovered events stay on disk")

        second.shutdownAndReinitialize()
        second.harvest(.success)
        assertDeliveredExactlyOnce([1, 2, 3])
        assertCacheHoldsNoEvents(second)
    }

    func testEventsStagedButNotYetTakenAreDeliveredOnceAcrossAReinitialize() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }

        let second = first.relaunch()
        second.startSession()     // staged, the connect hasn't happened yet
        second.shutdownAndReinitialize()
        second.harvest(.success)
        assertDeliveredExactlyOnce([1, 2, 3])
    }

    // The agent can record an event between writing this session's manifest and the sweep.
    func testAnEventRecordedByTheNewSessionBeforeTheSweepIsNotSentTwice() {
        let first = launch()
        first.connect()
        first.record(1)

        let second = first.relaunch()
        second.startSession(recordingBeforeTheSweep: [2])
        second.connect()
        second.harvest(.success)
        assertDeliveredExactlyOnce([1, 2])
    }

    // A harvest that succeeds while recovered events are staged but not yet taken confirms only
    // what it carried.
    func testAHarvestThatSucceedsBeforeTheConnectDoesNotDeleteStagedEvents() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }

        let second = first.relaunch()
        second.startSession()     // staged
        second.record(4)
        second.harvest(.success)  // confirms before the connect has taken the staged events
        XCTAssertEqual(collector.ids, [4])

        second.connect()
        second.harvest(.success)
        assertDeliveredExactlyOnce([1, 2, 3, 4])
    }

    func testRepeatedSessionStartsInOneLifetimeDoNotDuplicateOrDropLiveEvents() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.startSession()      // startNewSessionForUserId: / the 4-hour restart
        first.record(4)
        first.startSession()
        first.record(5)
        first.harvest(.success)
        assertDeliveredExactlyOnce([1, 2, 3, 4, 5])

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3, 4, 5])
    }

    // A sweep after a reinitialize must not stage an event whose harvest has not resolved yet:
    // it is on its way to the collector, and staging it too would send it a second time.
    func testAnEventWhoseHarvestIsStillInFlightIsNotStagedAgainBySweep() {
        let first = launch()
        first.connect()
        first.record(1)
        first.beginHarvest()      // the request is out

        first.controller.resetRecoveryForNewAgentLifetime()
        first.startSession()      // a later session start sweeps; the event's session is no longer live
        first.connect()
        first.finishHarvest(.success)
        first.harvest(.success)
        assertDeliveredExactlyOnce([1])
    }

    func testEventsRecordedWhileAHarvestIsInFlightAreNotConfirmedByIt() {
        let first = launch()
        first.connect()
        first.record(1)
        first.beginHarvest()
        first.record(2)           // after the harvest took its events
        first.finishHarvest(.success)
        XCTAssertEqual(collector.ids, [1])

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2])
    }

    func testAnEvictedEventIsNeverResurrectedByRecovery() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.evict(2)

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 3])
    }

    func testACrashedSessionsEventsGoToTheCrashReportAndNowhereElse() {
        let oldest = launch()
        oldest.connect()
        oldest.record(10)

        let crashed = oldest.relaunch()
        crashed.startSession()
        crashed.connect()
        let crashedSessionId = crashed.sessionId
        crashed.record(1)
        crashed.record(2)

        let next = crashed.relaunch()
        next.startSession(pendingCrashSessionId: crashedSessionId)
        next.connect()
        next.harvest(.success)
        XCTAssertEqual(collector.ids, [10], "the pending crash's session is left for the crash report")

        collector.receive(next.controller.claimPersistedEvents(forCrashSessionId: crashedSessionId))
        assertDeliveredExactlyOnce([10, 1, 2])

        _ = next.relaunchAndDrain()
        assertDeliveredExactlyOnce([10, 1, 2])
    }

    // MARK: Session change (setUserId)

    func testChangingTheUserDoesNotDuplicateOrDropEvents() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.changeSession(userId: "bob")
        XCTAssertEqual(Set(collector.ids), [1, 2, 3], "harvestNow sends the old session's events")
        first.record(4)
        first.changeSession(userId: "carol")
        first.record(5)
        first.harvest(.success)
        assertDeliveredExactlyOnce([1, 2, 3, 4, 5])

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3, 4, 5])
    }

    // The old session's events were held by a failed harvestNow; a later success sends them once.
    func testEventsHeldByAFailedHarvestNowSurviveTheSessionChange() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.changeSession(userId: "bob", harvestNowOutcome: .failure)
        first.record(4)
        XCTAssertTrue(collector.ids.isEmpty)
        first.harvest(.success)
        assertDeliveredExactlyOnce([1, 2, 3, 4])

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3, 4])
    }

    func testKilledAfterAFailedHarvestNowTheNextLaunchDeliversBothSessionsOnce() {
        let first = launch()
        first.connect()
        first.record(1)
        first.changeSession(userId: "bob", harvestNowOutcome: .failure)
        first.record(2)

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2])
    }

    func testRecoveredEventsKeepTheUserOfTheSessionTheyWereRecordedIn() {
        let first = FakeAppProcess(storePath: storePath, collector: collector)
        first.startSession(attributes: ["userId": "alice"])
        first.connect()
        first.record(1)
        first.changeSession(userId: "bob", harvestNowOutcome: .failure)   // 1 stays on disk
        first.record(2)
        first.changeSession(userId: nil, harvestNowOutcome: .failure)
        first.record(3)

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3])
        func userId(of id: Int) -> String? {
            collector.received.first { ($0["id"] as? NSNumber)?.intValue == id }?["userId"] as? String
        }
        XCTAssertEqual(userId(of: 1), "alice")
        XCTAssertEqual(userId(of: 2), "bob", "a crash right after setUserId must still attribute the new user")
        XCTAssertNil(userId(of: 3), "setUserId:nil must reach the new session's manifest")
    }

    func testTheNewSessionsManifestCarriesTheUserIdAndOtherSessionAttributes() {
        let first = FakeAppProcess(storePath: storePath, collector: collector)
        first.startSession(attributes: ["plan": "free"], privateAttributes: ["osName": "iOS"])
        first.connect()
        first.changeSession(userId: "bob")
        first.settle()
        let saved = first.sessionStore.attributes(forSessionId: first.sessionId)
        XCTAssertEqual(saved?["userId"] as? String, "bob")
        XCTAssertEqual(saved?["plan"] as? String, "free")
        XCTAssertEqual(saved?["osName"] as? String, "iOS")
    }

    // After a session change the live session is the new one, so a reinitialize's sweep recovers
    // what the new session recorded, and only that.
    func testTheNewSessionIsTheLiveOneForALaterReinitializesSweep() {
        let first = launch()
        first.connect()
        first.record(1)
        first.changeSession(userId: "bob")        // 1 goes out
        first.record(2)                           // still in the live buffer
        first.shutdownAndReinitialize()           // the buffer is gone; the disk copy must come back
        first.harvest(.success)
        assertDeliveredExactlyOnce([1, 2])
        assertCacheHoldsNoEvents(first)
    }

    func testTheSweepDoesNotRunAgainOnASessionChange() {
        let first = launch()
        first.connect()
        first.record(1)
        first.changeSession(userId: "bob", harvestNowOutcome: .failure)   // 1 is held, pending
        first.record(2)

        // If the change re-swept, the old session's disk copy of 1 would be staged and sent twice.
        first.connect()
        first.harvest(.success)
        assertDeliveredExactlyOnce([1, 2])
    }

    // MARK: Not lost

    // The harvester is stopped while it holds events pulled from the live buffer (a failed harvest
    // keeps them until it succeeds). Reaches production through backgrounding, setUserId and the
    // 4-hour restart.
    //
    // ACCEPTED LOSS: the events stay pending for a harvest that no longer exists, so the sweep
    // skips them and the new harvester's first success deletes them unsent. Releasing them would
    // send them twice if a request in flight at teardown still succeeds, and a lost event is
    // preferred to a duplicate. This pins both halves: never sent twice, and not stranded on disk.
    func testEventsHeldByAFailedHarvestAreNeverSentTwiceWhenTheHarvesterIsStopped() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.harvest(.failure)

        first.shutdownAndReinitialize()
        first.harvest(.success)   // the new harvester's first success confirms

        let third = first.relaunchAndDrain()
        for id in 1...3 {
            XCTAssertLessThanOrEqual(collector.deliveryCount(of: id), 1, "event \(id) must never be sent twice")
        }
        assertCacheHoldsNoEvents(third)
    }

    // A request in flight when the harvester stops may still succeed. Its events must not be
    // staged again by the sweep, or they would reach the collector twice.
    func testAnInFlightHarvestThatSucceedsAfterTheHarvesterIsStoppedIsNotSentAgain() {
        let first = launch()
        first.connect()
        (1...3).forEach { first.record($0) }
        first.beginHarvest()      // the request is out
        let inFlight = first.takeHarvestDataForDelivery()

        first.shutdownAndReinitialize()
        collector.receive(inFlight)   // the request completes after teardown
        first.harvest(.success)

        _ = first.relaunchAndDrain()
        assertDeliveredExactlyOnce([1, 2, 3])
    }

    // MARK: Randomized lifetimes

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    /// Random sequences of recording, harvests (succeeding, failing, offline), evictions, harvester
    /// stops, reinitializes, new sessions and kills. Afterwards clean launches drain everything.
    /// Each recorded event must then have reached the collector or offline storage exactly once,
    /// unless it was evicted from the live buffer first.
    func testRandomLifetimesDeliverEveryEventExactlyOnce() {
        for seed in 1...40 {
            var rng = SeededGenerator(state: UInt64(seed))
            let path = NSTemporaryDirectory().appending("NREventDeliveryFuzz-\(seed)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(atPath: path) }
            let fuzzCollector = FakeCollector()

            // A launch connects before its first event, as the explicit test above covers the other order.
            func newLaunch(after previous: FakeAppProcess?) -> FakeAppProcess {
                let process = previous?.relaunch() ?? FakeAppProcess(storePath: path, collector: fuzzCollector)
                process.startSession()
                process.connect()
                return process
            }

            var process = newLaunch(after: nil)
            var nextId = 1
            var recorded = Set<Int>(), evicted = Set<Int>()
            var log: [String] = []

            for _ in 0..<150 {
                switch Int.random(in: 0..<15, using: &rng) {
                case 0...4:
                    process.record(nextId)
                    recorded.insert(nextId); log.append("record \(nextId)"); nextId += 1
                case 5:
                    process.connect(); log.append("connect")
                case 6:
                    process.harvest(.success); log.append("harvest success")
                case 7:
                    process.harvest(.failure); log.append("harvest failure")
                case 8:
                    process.harvest(.offlineStored); log.append("harvest offline")
                case 9:
                    if let id = recorded.subtracting(evicted).randomElement(using: &rng), process.evict(id) {
                        evicted.insert(id); log.append("evict \(id)")
                    }
                // Not while a failed harvest still holds events: the accepted loss above.
                case 10:
                    if process.freshEventsInHarvestData == 0 { process.stopHarvester(); log.append("stop harvester") }
                case 11:
                    if process.freshEventsInHarvestData == 0 { process.shutdownAndReinitialize(); log.append("shutdown + reinit") }
                case 12:
                    process.startSession(); log.append("new session")
                case 13:
                    let userId = Bool.random(using: &rng) ? "user-\(Int.random(in: 0..<3, using: &rng))" : nil
                    // A failed harvestNow is left out: it hits the accepted loss above.
                    process.changeSession(userId: userId,
                                          harvestNowOutcome: Bool.random(using: &rng) ? .success : .offlineStored)
                    log.append("set user \(userId ?? "nil")")
                default:
                    process = newLaunch(after: process); log.append("kill + relaunch")
                }
            }

            process = newLaunch(after: process)
            process.harvest(.success)
            process = newLaunch(after: process)
            process.harvest(.success)

            let context = "seed \(seed): " + log.joined(separator: ", ")
            for id in recorded {
                let expected = evicted.contains(id) ? 0 : 1
                XCTAssertEqual(fuzzCollector.deliveryCount(of: id), expected,
                               "event \(id) was delivered \(fuzzCollector.deliveryCount(of: id)) time(s), expected \(expected). \(context)")
            }
        }
    }
}

// MARK: - Payload fidelity
//
// What reaches the collector for a recovered event is what was recorded: nothing dropped, nothing
// changed, and nothing added except the attributes of the session it was recorded in.

final class NREventPayloadFidelityTests: XCTestCase {

    fileprivate var storePath: String!
    fileprivate var collector: FakeCollector!

    override func setUp() {
        super.setUp()
        NRMAFlags.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        storePath = NSTemporaryDirectory().appending("NREventPayloadFidelityTests-\(UUID().uuidString)")
        collector = FakeCollector()
    }

    override func tearDown() {
        NRMAFlags.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_EventPersistence)
        try? FileManager.default.removeItem(atPath: storePath)
        super.tearDown()
    }

    /// What goes on the wire: the event serialized with sorted keys.
    private func wireJSON(_ event: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }

    private static let richAttributes: [String: Any] = [
        "string": "héllo 🌍 \"quoted\" \\ back\nnewline\ttab",
        "emptyString": "",
        "int": 42,
        "negative": -7,
        "zero": 0,
        "bigInt": Int64(9_007_199_254_740_993),   // past what a Double holds exactly
        "double": 3.14159,
        "tiny": 1.5e-9,
        "huge": 1.5e300,
        "true": true,
        "false": false,
        "array": [1, "two", [3, 4], ["five": 5]],
        "nested": ["a": ["b": ["c": "d"]]],
        "name": "MyEvent"
    ]

    /// Records `attributes` in one launch and returns what the next launch sends for it.
    private func recoveredEvent(attributes: [String: Any],
                                firstLaunch: (FakeAppProcess) -> Void = { _ in }) -> (original: [String: Any], recovered: [String: Any]) {
        let first = FakeAppProcess(storePath: storePath, collector: collector)
        first.startSession()
        firstLaunch(first)
        first.connect()
        first.record(1, attributes: attributes)
        let original = first.recordedEvents[1]!
        _ = first.relaunchAndDrain()
        XCTAssertEqual(collector.received.count, 1)
        return (original, collector.received.first ?? [:])
    }

    func testARecoveredEventIsIdenticalToWhatWasRecorded() {
        let (original, recovered) = recoveredEvent(attributes: Self.richAttributes)
        XCTAssertEqual(wireJSON(recovered), wireJSON(original))
        XCTAssertEqual(Set(recovered.keys), Set(original.keys), "nothing may be added or removed")
    }

    func testBooleanAttributesStayBooleans() {
        let (_, recovered) = recoveredEvent(attributes: ["flag": true, "other": false, "one": 1, "zero": 0])
        let wire = wireJSON(recovered)
        XCTAssertTrue(wire.contains("\"flag\":true"), wire)
        XCTAssertTrue(wire.contains("\"other\":false"), wire)
        XCTAssertTrue(wire.contains("\"one\":1"), wire)
        XCTAssertTrue(wire.contains("\"zero\":0"), wire)
    }

    func testTheTimestampKeepsItsMillisecondPrecision() {
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000) - 123_456
        let (_, recovered) = recoveredEvent(attributes: ["timestamp": timestamp])
        XCTAssertEqual((recovered["timestamp"] as? NSNumber)?.int64Value, timestamp)
    }

    func testARecoveredEventCarriesNoBookkeepingFields() {
        let (original, recovered) = recoveredEvent(attributes: ["custom": "value"])
        let added = Set(recovered.keys).subtracting(original.keys)
        XCTAssertTrue(added.isEmpty, "unexpected keys on a recovered event: \(added)")
        for internalKey in ["eventUUID", "uuid", "schemaVersion", "realAgentId", "appVersion"] {
            XCTAssertNil(recovered[internalKey])
        }
    }

    func testARecoveredEventGainsOnlyItsOriginSessionsAttributes() {
        let first = FakeAppProcess(storePath: storePath, collector: collector)
        first.startSession(attributes: ["plan": "free", "region": "eu"], privateAttributes: ["osName": "iOS"])
        first.connect()
        first.record(1, attributes: ["region": "us", "custom": "value"])   // the event's own value wins
        let original = first.recordedEvents[1]!

        let second = first.relaunch()
        second.startSession(attributes: ["plan": "pro", "other": "x"], privateAttributes: ["osName": "tvOS"])
        second.connect()
        second.harvest(.success)

        let recovered = collector.received.first ?? [:]
        var expected = original
        expected["plan"] = "free"
        expected["osName"] = "iOS"
        XCTAssertEqual(wireJSON(recovered), wireJSON(expected))
        XCTAssertNil(recovered["other"], "the running session's attributes belong to the running session's events")
    }

    func testARecoveredEventIsTheSameNoMatterHowManyTimesItIsRecovered() {
        let first = FakeAppProcess(storePath: storePath, collector: collector)
        first.startSession(attributes: ["plan": "free"])
        first.connect()
        first.record(1, attributes: Self.richAttributes)
        let original = first.recordedEvents[1]!

        let second = first.relaunch()
        second.startSession(attributes: ["plan": "pro"])
        var payloads: [String] = []
        for _ in 0..<3 {
            second.controller.resetRecoveryForNewAgentLifetime()
            second.controller.recoverPersistedEventsStagingForHarvest()
            // taken but never added to a harvest, so the next sweep stages it again
            let batch = second.controller.takeRecoveredEventsForHarvest(appVersion: FakeAppProcess.appVersion, realAgentId: 7)
            XCTAssertEqual(batch.events.count, 1)
            payloads.append(wireJSON(batch.events[0]))
        }
        XCTAssertEqual(Set(payloads).count, 1, "recovery must not accumulate changes")
        var expected = original
        expected["plan"] = "free"
        XCTAssertEqual(payloads[0], wireJSON(expected))
    }

    func testACrashReportsEventsMatchWhatRecoveryWouldHaveSent() {
        let first = FakeAppProcess(storePath: storePath, collector: collector)
        first.startSession(attributes: ["plan": "free"], privateAttributes: ["osName": "iOS"])
        first.connect()
        let crashedSessionId = first.sessionId
        first.record(1, attributes: Self.richAttributes)
        first.startSession(attributes: ["plan": "free"], privateAttributes: ["osName": "iOS"])   // an ordinary later session
        first.record(2, attributes: Self.richAttributes)

        let second = first.relaunch()
        second.startSession(pendingCrashSessionId: crashedSessionId)
        second.connect()
        second.harvest(.success)
        let claimed = second.controller.claimPersistedEvents(forCrashSessionId: crashedSessionId)
        XCTAssertEqual(claimed.count, 1)
        XCTAssertEqual(collector.received.count, 1)

        func comparable(_ event: [String: Any]) -> String {
            var copy = event
            for key in ["id", "timestamp", "sessionId"] { copy.removeValue(forKey: key) }
            return wireJSON(copy)
        }
        XCTAssertEqual(comparable(claimed[0]), comparable(collector.received[0]),
                       "the two paths must build the same event from the same data")
    }

    func testEventsAreNotChangedByBeingPersistedWhileTheyAreStillSentNormally() {
        // The live path's own copy is untouched: persisting must not mutate what gets harvested.
        let first = FakeAppProcess(storePath: storePath, collector: collector)
        first.startSession(attributes: ["plan": "free"])
        first.connect()
        first.record(1, attributes: Self.richAttributes)
        let original = first.recordedEvents[1]!
        first.harvest(.success)
        XCTAssertEqual(wireJSON(collector.received[0]), wireJSON(original))
    }
}
