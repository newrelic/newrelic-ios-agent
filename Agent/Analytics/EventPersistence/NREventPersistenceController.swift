//
//  NREventPersistenceController.swift
//  Agent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import Foundation
@_implementationOnly import NewRelicPrivate

/// Recovered events cleared for sending, with the UUIDs of their persisted copies.
@objc(NRRecoveredEventBatch)
@objcMembers
public class NRRecoveredEventBatch: NSObject {
    public let events: [[String: Any]]
    public let eventUUIDs: [String]

    init(events: [[String: Any]], eventUUIDs: [String]) {
        self.events = events
        self.eventUUIDs = eventUUIDs
    }
}

/// Coordinates event persistence (`NRFileEventStore`): write, recovery, confirmation, and
/// retention. Session attributes live in `NRSessionStore` and are persisted regardless of the
/// event-persistence flag; this controller only reads them to attribute recovered events.
@objcMembers
public class NREventPersistenceController: NSObject {

    @objc public static let shared = NREventPersistenceController()

    /// Hard retention cap, in milliseconds -- 7 days.
    static let defaultRetentionMs: Int64 = 7 * 24 * 60 * 60 * 1000

    /// Hard count cap, oldest-evicted first.
    static let defaultMaxEventCount: Int = 1000

    private let eventStore: NRFileEventStore
    private let sessionStore: NRSessionStore

    // UUIDs staged for an outgoing harvest, dropped only once that harvest succeeds.
    private var pendingConfirmationUUIDs: Set<String> = []
    // Recovered events awaiting `takeRecoveredEventsForHarvest`, keyed by eventUUID. Carries
    // the app version and agent ID of the session each was recorded under.
    private struct StagedEvent {
        let json: [String: Any]
        let appVersion: String?
        let realAgentId: UInt64
    }
    private var stagedRecovered: [String: StagedEvent] = [:]
    // Recovered events that went into the live harvestData, dropped once a harvest succeeds.
    // Kept apart from `pendingConfirmationUUIDs`: harvestData dies with its harvester, so these
    // are released on harvester stop (`releaseRecoveredPendingConfirmation`) and then recovered
    // again, where a fresh event's pending UUID has no such second chance.
    private var recoveredPendingUUIDs: Set<String> = []
    private let stateLock = NSLock()

    public override convenience init() {
        self.init(eventStore: NRFileEventStore(storePath: NewRelicInternalUtils.getStorePath()),
                   sessionStore: NRSessionStore.shared)
    }

    /// Testable entry point -- lets tests inject stores rooted at a temp
    /// directory instead of the real one.
    init(eventStore: NRFileEventStore, sessionStore: NRSessionStore) {
        self.eventStore = eventStore
        self.sessionStore = sessionStore
        super.init()
    }

    // MARK: - Write path

    /// Persists a freshly-recorded event. No-ops when the feature flag is disabled.
    @objc(recordEventWithEventUUID:eventType:timestampMs:attributes:sessionId:)
    public func recordEvent(eventUUID: String,
                             eventType: String,
                             timestampMs: Int64,
                             attributes: [String: Any],
                             sessionId: String) {
        guard NRMAFlags.shouldEnableEventPersistence() else { return }
        let record = NREventRecord(eventUUID: eventUUID,
                                    eventType: eventType,
                                    name: attributes[kNRMA_Attrib_name] as? String,
                                    timestamp: timestampMs,
                                    attributes: attributes,
                                    sessionId: sessionId)
        eventStore.store(record)
    }

    /// Deletes one persisted event immediately. Called when an event is evicted from the
    /// live buffer, so it isn't resurrected by a later recovery sweep.
    @objc(discardPersistedEventWithEventUUID:)
    public func discardPersistedEvent(eventUUID: String) {
        guard NRMAFlags.shouldEnableEventPersistence() else { return }
        eventStore.delete(eventUUIDs: [eventUUID])
    }

    // MARK: - Replay

    /// Recovers every persisted event (resolving attributes via `resolveAttributes`) and stages
    /// it for `takeRecoveredEventsForHarvest(appVersion:realAgentId:)`, which runs once the
    /// session's connect has settled on its data_token. `excludingSessionId` skips that
    /// session's events, left for the crash path to claim instead.
    @objc(recoverPersistedEventsStagingForHarvestExcludingSessionId:)
    public func recoverPersistedEventsStagingForHarvest(excludingSessionId: String? = nil) {
        guard NRMAFlags.shouldEnableEventPersistence() else { return }
        guard eventStore.hasPersistedRecords() else { return }

        // This sweep can run again mid-process (foreground, startNewSessionForUserId:,
        // 4-hour restart) while an earlier harvest still has one of these events
        // in flight and marked pending, or while it is still staged. Skip those so they don't get staged twice.
        // Safe: pendingConfirmationUUIDs is in-memory only, so a skipped record is
        // still recoverable on the next launch.
        stateLock.lock()
        let inFlightUUIDs = pendingConfirmationUUIDs.union(recoveredPendingUUIDs).union(stagedRecovered.keys)
        stateLock.unlock()

        // Sessions started in this process still have their events in the live buffer, which
        // the next harvest sends; staging them as well would send each one twice.
        let startedHere = sessionStore.sessionIdsStartedInThisProcess()

        let records = eventStore.fetchAll().filter {
            $0.sessionId != excludingSessionId && !startedHere.contains($0.sessionId) && !inFlightUUIDs.contains($0.eventUUID)
        }
        guard !records.isEmpty else { return }
        NRLOG_AGENT_DEBUG("NREventPersistence: recovering \(records.count) persisted event(s) from a previous session")

        var staged: [String: StagedEvent] = [:]
        for record in records {
            // Session attributes first, then the event's own fields on top -- otherwise
            // a recovered custom event would ship as an empty shell.
            var json = resolveAttributes(for: record)
            for (key, value) in record.attributes {
                json[key] = value
            }
            // Re-assert in case record.attributes was corrupt/stale.
            json[kNRMA_RA_timestamp] = record.timestamp
            json[kNRMA_RA_eventType] = record.eventType
            json[kNRMA_RA_sessionId] = record.sessionId
            staged[record.eventUUID] = StagedEvent(json: json,
                                                    appVersion: sessionStore.savedAppVersion(forSessionId: record.sessionId),
                                                    realAgentId: sessionStore.savedRealAgentId(forSessionId: record.sessionId))
        }

        stateLock.lock()
        // Merge, not append -- a record re-discovered by a later sweep overwrites its entry.
        stagedRecovered.merge(staged) { _, new in new }
        stateLock.unlock()
    }

    /// Hands back the staged events that can be sent now, ready for
    /// `NRMAHarvestController +addRecoveredAnalyticsEvents:`; clears the staging. Ingest takes
    /// appVersion from the harvest's data_token, not from any attribute, so an event can only
    /// be sent if its origin session ran the same app version *and* was harvested under the same
    /// agent ID as the running app. Every other event is deleted -- including one whose version
    /// or agent ID is unknown (no manifest, or one that didn't record the version) -- and counted
    /// in the DroppedAppUpdate metric. Mirrors the Android agent.
    ///
    /// The returned events are not yet pending: call `markRecoveredEventsPendingConfirmation`
    /// once they are in the harvest data. Until then a later sweep recovers them again.
    @objc(takeRecoveredEventsForHarvestWithAppVersion:realAgentId:)
    public func takeRecoveredEventsForHarvest(appVersion: String, realAgentId: UInt64) -> NRRecoveredEventBatch {
        stateLock.lock()
        let staged = stagedRecovered
        stagedRecovered.removeAll()
        stateLock.unlock()

        var events: [[String: Any]] = []
        var eventUUIDs: [String] = []
        var droppedUUIDs: [String] = []
        for (uuid, event) in staged {
            if event.appVersion == appVersion, event.realAgentId > 0, event.realAgentId == realAgentId {
                events.append(event.json)
                eventUUIDs.append(uuid)
            } else {
                droppedUUIDs.append(uuid)
            }
        }

        if !droppedUUIDs.isEmpty {
            NRLOG_AGENT_WARNING("NREventPersistence: dropped \(droppedUUIDs.count) persisted event(s) recorded under another app version or agentId")
            NRMASupportMetricHelper.enqueueEventPersistenceDroppedAppUpdateMetric(withCount: UInt(droppedUUIDs.count))
            eventStore.delete(eventUUIDs: droppedUUIDs)
        }
        return NRRecoveredEventBatch(events: events, eventUUIDs: eventUUIDs)
    }

    /// Call once a taken batch is in the harvest data. Its events are then deleted by the next
    /// `confirmLastRecoveryHarvestSucceeded`, and skipped by sweeps until then.
    @objc(markRecoveredEventsPendingConfirmationWithEventUUIDs:)
    public func markRecoveredEventsPendingConfirmation(eventUUIDs: [String]) {
        guard !eventUUIDs.isEmpty else { return }
        stateLock.lock()
        recoveredPendingUUIDs.formUnion(eventUUIDs)
        stateLock.unlock()
    }

    /// Forgets which recovered events were in the harvest data, so the next sweep stages them
    /// again. For when the harvester is stopped or replaced: its harvest data, and any recovered
    /// event not yet sent from it, is gone, but the events are still on disk.
    @objc public func releaseRecoveredPendingConfirmation() {
        stateLock.lock()
        recoveredPendingUUIDs.removeAll()
        stateLock.unlock()
    }

    /// Manifest found -> its sessionAttributes. Missing/corrupt -> empty (graceful
    /// degradation; the record's own fields still ship, never dropped).
    private func resolveAttributes(for record: NREventRecord) -> [String: Any] {
        guard let attributes = sessionStore.attributes(forSessionId: record.sessionId) else {
            NRMASupportMetricHelper.enqueueEventPersistenceManifestMissingMetric()
            return [:]
        }
        NRMASupportMetricHelper.enqueueEventPersistenceReattributedMetric()
        return attributes
    }

    // MARK: - Crash path

    /// Resolves a crash's true session's attributes from its manifest. Independent of the
    /// event-persistence flag (attributes are always persisted); the support metrics are only
    /// emitted when it's on. Returns nil if no manifest is found.
    @objc(reattributeCrashAttributesForSessionId:)
    public func reattributeCrashAttributes(forSessionId crashSessionId: String) -> [String: Any]? {
        let eventPersistenceOn = NRMAFlags.shouldEnableEventPersistence()
        guard let attributes = sessionStore.attributes(forSessionId: crashSessionId) else {
            if eventPersistenceOn { NRMASupportMetricHelper.enqueueEventPersistenceManifestMissingMetric() }
            return nil
        }
        if eventPersistenceOn { NRMASupportMetricHelper.enqueueEventPersistenceReattributedMetric() }
        return attributes
    }

    /// Fetches and deletes every persisted event for `sessionId`, for attaching to a crash report.
    /// The fetch and delete are one atomic step in the store, so concurrent claims never return
    /// the same event twice.
    @discardableResult
    @objc(claimPersistedEventsForCrashSessionId:)
    public func claimPersistedEvents(forCrashSessionId sessionId: String) -> [[String: Any]] {
        guard NRMAFlags.shouldEnableEventPersistence() else { return [] }
        let records = eventStore.claim { $0.sessionId == sessionId }
        guard !records.isEmpty else { return [] }

        var payloads: [[String: Any]] = []
        for record in records {
            var json = resolveAttributes(for: record)
            for (key, value) in record.attributes {
                json[key] = value
            }
            json[kNRMA_RA_timestamp] = record.timestamp
            json[kNRMA_RA_eventType] = record.eventType
            json[kNRMA_RA_sessionId] = record.sessionId
            payloads.append(json)
        }
        return payloads
    }

    // MARK: - Pending confirmation (fresh events pulled for a harvest attempt)

    /// Called when freshly-recorded (not recovered) events are pulled from the live buffer
    /// for an ordinary harvest attempt, so their persisted copies get cleaned up on success
    /// too -- otherwise they'd be wrongly recovered and re-sent on a later relaunch.
    @objc(markEventsPendingConfirmationWithEventUUIDs:)
    public func markEventsPendingConfirmation(eventUUIDs: [String]) {
        guard !eventUUIDs.isEmpty else { return }
        stateLock.lock()
        pendingConfirmationUUIDs.formUnion(eventUUIDs)
        stateLock.unlock()
    }

    // MARK: - Confirmation

    /// Call once the harvest carrying the staged events is confirmed *successful*, not
    /// merely attempted -- a failed or interrupted harvest (including the one at app
    /// termination) must never call this, so its events stay on disk for the next launch.
    ///
    /// Deletes every staged UUID, with no per-harvest identity. That relies on harvests being
    /// serialized (`NRMAHarvester.execute` holds `@synchronized(self)` from payload build to
    /// confirm); overlapping harvests would need per-harvest batches.
    public func confirmLastRecoveryHarvestSucceeded() {
        stateLock.lock()
        let uuids = pendingConfirmationUUIDs.union(recoveredPendingUUIDs)
        pendingConfirmationUUIDs.removeAll()
        recoveredPendingUUIDs.removeAll()
        stateLock.unlock()
        eventStore.delete(eventUUIDs: Array(uuids))
    }

    /// Forgets which events are pending confirmation, so the next sweep sees the disk afresh.
    /// For tests that re-sweep the same store.
    @objc public func clearPendingConfirmationForTesting() {
        stateLock.lock()
        pendingConfirmationUUIDs.removeAll()
        recoveredPendingUUIDs.removeAll()
        stateLock.unlock()
    }

    // MARK: - Purge

    /// Deletes the whole event cache -- every session's events and manifest -- and forgets
    /// anything staged or in flight. For `shutdown`, so nothing from before it is uploaded on a
    /// later start.
    @objc public func purgeAll() {
        stateLock.lock()
        pendingConfirmationUUIDs.removeAll()
        recoveredPendingUUIDs.removeAll()
        stagedRecovered.removeAll()
        stateLock.unlock()
        sessionStore.discardLiveSession()
        eventStore.deleteAll()
    }

    // MARK: - Retention

    /// 7-day age cap plus count cap on events (when the flag is on) and on session manifests
    /// (always -- they're persisted regardless of the flag). Manifests of sessions that still
    /// have persisted events are kept.
    @objc(performRetentionSweepWithNowMs:)
    public func performRetentionSweep(nowMs: Int64) {
        var sessionsWithEvents = Set<String>()
        if NRMAFlags.shouldEnableEventPersistence() {
            eventStore.evictRecords(olderThanMs: NREventPersistenceController.defaultRetentionMs,
                                     nowMs: nowMs,
                                     maxCount: NREventPersistenceController.defaultMaxEventCount)
            sessionsWithEvents = eventStore.sessionIdsWithEvents()
        }
        sessionStore.evictManifests(nowMs: nowMs, protectedSessionIds: sessionsWithEvents)
    }

    /// Launch cleanup: removes the manifest (and so the session directory) of every finished
    /// session that has no persisted events left. Keeps the live session, `excludingSessionId`
    /// (a pending crash, whose report still needs its manifest) and any session that still has
    /// events. Independent of the event-persistence flag -- manifests exist regardless of it.
    @objc(pruneFinishedSessionsExcludingSessionId:)
    public func pruneFinishedSessions(excludingSessionId: String?) {
        var protected = eventStore.sessionIdsWithEvents()
        if let excludingSessionId { protected.insert(excludingSessionId) }
        sessionStore.removeFinishedManifests(protectedSessionIds: protected)
    }
}
