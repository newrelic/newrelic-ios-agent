//
//  NREventPersistenceController.swift
//  Agent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import Foundation
@_implementationOnly import NewRelicPrivate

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
    @objc(recordEventWithEventUUID:eventType:timestampMs:attributes:sessionId:realAgentId:)
    public func recordEvent(eventUUID: String,
                             eventType: String,
                             timestampMs: Int64,
                             attributes: [String: Any],
                             sessionId: String,
                             realAgentId: UInt64) {
        guard NRMAFlags.shouldEnableEventPersistence() else { return }
        let record = NREventRecord(eventUUID: eventUUID,
                                    eventType: eventType,
                                    name: attributes[kNRMA_Attrib_name] as? String,
                                    timestamp: timestampMs,
                                    attributes: attributes,
                                    sessionId: sessionId,
                                    realAgentId: realAgentId)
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

    /// Recovers every persisted event (resolving attributes via `resolveAttributes`) and
    /// returns per-event JSON ready for `NRMAHarvestController +addRecoveredAnalyticsEvents:`.
    /// `excludingSessionId` skips that session's events, left for the crash path to claim instead.
    @discardableResult
    @objc(recoverPersistedEventsStagingForHarvestExcludingSessionId:)
    public func recoverPersistedEventsStagingForHarvest(excludingSessionId: String? = nil) -> [[String: Any]] {
        guard NRMAFlags.shouldEnableEventPersistence() else { return [] }
        guard eventStore.hasPersistedRecords() else { return [] }
        let records = eventStore.fetchAll().filter { $0.sessionId != excludingSessionId }
        guard !records.isEmpty else { return [] }
        NRLOG_AGENT_VERBOSE("NREventPersistence: recovering \(records.count) persisted event(s) from a previous session")

        var payloads: [[String: Any]] = []
        var stagedUUIDs: [String] = []
        for record in records {
            // Session-level attributes first, then the event's own JSONObject output on top
            // (custom attributes + its own timestamp/eventType) -- otherwise a recovered
            // custom event would ship as an empty shell.
            var json = resolveAttributes(for: record)
            for (key, value) in record.attributes {
                json[key] = value
            }
            // Re-assert in case record.attributes was corrupt/stale.
            json[kNRMA_RA_timestamp] = record.timestamp
            json[kNRMA_RA_eventType] = record.eventType
            json[kNRMA_RA_sessionId] = record.sessionId
            payloads.append(json)
            stagedUUIDs.append(record.eventUUID)
        }

        stateLock.lock()
        pendingConfirmationUUIDs.formUnion(stagedUUIDs)
        stateLock.unlock()

        return payloads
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
        let uuids = pendingConfirmationUUIDs
        pendingConfirmationUUIDs.removeAll()
        stateLock.unlock()
        eventStore.delete(eventUUIDs: Array(uuids))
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
}
