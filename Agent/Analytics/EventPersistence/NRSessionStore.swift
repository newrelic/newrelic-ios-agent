//
//  NRSessionStore.swift
//  Agent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import Foundation
@_implementationOnly import NewRelicPrivate

/// Owns the live session's identity and attributes and persists them as the session's
/// manifest on every attribute change (coalesced). Independent of the event-persistence
/// feature flag: session attributes are always persisted; only *events* are flag-gated.
@objc(NRSessionStore)
@objcMembers
public final class NRSessionStore: NSObject {

    @objc public static let shared = NRSessionStore()

    /// Hard retention cap, in milliseconds -- 7 days.
    static let defaultRetentionMs: Int64 = 7 * 24 * 60 * 60 * 1000
    static let defaultMaxSessionManifestCount: Int = 32
    static let attributeFlushDelay: TimeInterval = 0.025

    private struct LiveSession {
        let sessionId: String
        var realAgentId: UInt64
        let appVersion: String?
        let sessionStartMs: Int64
        var lastUpdateMs: Int64
    }

    private let manifestStore: NRSessionManifestStore
    private let flushQueue = DispatchQueue(label: "com.newrelic.sessionstore.attributeflush")

    // Guarded by `stateLock`. Never call out of this class while holding it, except to
    // enqueue onto `manifestStore` (async, so ordering matches state changes).
    private let stateLock = NSLock()
    private var liveSession: LiveSession?
    private var liveAttributes: [String: Any] = [:]
    private var livePrivateAttributes: [String: Any] = [:]
    private var flushScheduled = false
    private var sessionIdsStartedInProcess: Set<String> = []

    public override convenience init() {
        self.init(manifestStore: NRSessionManifestStore(storePath: NewRelicInternalUtils.getStorePath()))
    }

    /// Testable entry point -- lets tests inject a store rooted at a temp directory.
    init(manifestStore: NRSessionManifestStore) {
        self.manifestStore = manifestStore
        super.init()
    }

    // MARK: - Session lifecycle

    /// Writes this session's manifest at session start, from whatever attributes are already
    /// live (restored from the previous session or set since launch).
    @objc(writeSessionManifestWithSessionId:realAgentId:sessionStartMs:appVersion:)
    public func writeSessionManifest(sessionId: String, realAgentId: UInt64, sessionStartMs: Int64, appVersion: String? = nil) {
        stateLock.lock()
        defer { stateLock.unlock() }
        sessionIdsStartedInProcess.insert(sessionId)
        liveSession = LiveSession(sessionId: sessionId,
                                  realAgentId: realAgentId,
                                  appVersion: appVersion,
                                  sessionStartMs: sessionStartMs,
                                  lastUpdateMs: sessionStartMs)
        storeLiveManifestLocked()
    }

    /// Every session started in this process since launch (or the last
    /// `clearSessionsStartedInProcess`). Their events are still in the live buffer, so the
    /// recovery sweep must not stage them too or each would be sent twice.
    @objc public func sessionIdsStartedInThisProcess() -> Set<String> {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionIdsStartedInProcess
    }

    /// Forgets the sessions started in this process. For agent shutdown: the buffer is
    /// discarded with the analytics controller, so those sessions' persisted events are
    /// only recoverable by the sweep.
    @objc public func clearSessionsStartedInProcess() {
        stateLock.lock()
        sessionIdsStartedInProcess.removeAll()
        stateLock.unlock()
    }

    /// Saves the connected agent ID with the live session's manifest, once connect succeeds.
    /// The session may have been started (and events recorded) before the first connect, with
    /// an ID of 0; recovery reads this value back to stamp those events.
    @objc(updateLiveSessionRealAgentId:)
    public func updateLiveSessionRealAgentId(_ realAgentId: UInt64) {
        guard realAgentId > 0 else { return }
        stateLock.lock()
        defer { stateLock.unlock() }
        guard var live = liveSession, live.realAgentId != realAgentId else { return }
        live.realAgentId = realAgentId
        liveSession = live
        storeLiveManifestLocked()
    }

    /// The agent ID last saved with `sessionId`'s manifest. 0 when unknown (the session never
    /// connected, or its manifest is gone).
    @objc(savedRealAgentIdForSessionId:)
    public func savedRealAgentId(forSessionId sessionId: String) -> UInt64 {
        stateLock.lock()
        if let live = liveSession, live.sessionId == sessionId {
            let id = live.realAgentId
            stateLock.unlock()
            return id
        }
        stateLock.unlock()
        return manifestStore.manifest(forSessionId: sessionId)?.realAgentId ?? 0
    }

    /// The app version saved with `sessionId`'s manifest. Nil when unknown (no manifest, or one
    /// written by an agent that didn't record it).
    @objc(savedAppVersionForSessionId:)
    public func savedAppVersion(forSessionId sessionId: String) -> String? {
        stateLock.lock()
        if let live = liveSession, live.sessionId == sessionId {
            let version = live.appVersion
            stateLock.unlock()
            return version
        }
        stateLock.unlock()
        return manifestStore.manifest(forSessionId: sessionId)?.appVersion
    }

    /// Bumps `lastUpdateMs` on each harvest tick, so a manifest's retention can be judged
    /// independently of the events referencing it.
    @objc(refreshSessionManifestWithSessionId:nowMs:)
    public func refreshSessionManifest(sessionId: String, nowMs: Int64) {
        stateLock.lock()
        if var live = liveSession, live.sessionId == sessionId {
            live.lastUpdateMs = nowMs
            liveSession = live
            storeLiveManifestLocked()
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        guard var manifest = manifestStore.manifest(forSessionId: sessionId) else { return }
        manifest.lastUpdateMs = nowMs
        manifestStore.store(manifest)
    }

    // MARK: - Live attributes (single source of truth)
    //
    // The public and private maps below are the one in-memory copy of the session's
    // attributes; `NRMASAM` validates and delegates here. Each mutation schedules a coalesced
    // manifest write. Safe to call before the session's manifest exists -- it's written once
    // `writeSessionManifest` runs.

    /// Sets (or replaces) one attribute, with no limit. Public attributes that need the
    /// count limit go through `updatePublicAttribute`.
    @objc(setSessionAttributeNamed:value:isPrivate:)
    public func setSessionAttribute(name: String, value: Any, isPrivate: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if isPrivate {
            livePrivateAttributes[name] = value
        } else {
            liveAttributes[name] = value
        }
        scheduleFlushLocked()
    }

    /// Atomically replaces a public attribute with `transform(existing)`. A nil result leaves
    /// it unchanged and returns false, as does creating a *new* attribute while already at
    /// `maxCount`. `transform` runs under the store's lock, so it must be quick and must not
    /// call back into the agent.
    @objc(updatePublicAttributeNamed:maxCount:transform:)
    public func updatePublicAttribute(name: String, maxCount: Int, transform: (Any?) -> Any?) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        let existing = liveAttributes[name]
        if existing == nil && liveAttributes.count >= maxCount { return false }
        guard let newValue = transform(existing) else { return false }
        liveAttributes[name] = newValue
        scheduleFlushLocked()
        return true
    }

    /// Returns whether the attribute existed.
    @objc(removeSessionAttributeNamed:isPrivate:)
    @discardableResult
    public func removeSessionAttribute(name: String, isPrivate: Bool) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        let removed = isPrivate ? livePrivateAttributes.removeValue(forKey: name)
                                : liveAttributes.removeValue(forKey: name)
        guard removed != nil else { return false }
        scheduleFlushLocked()
        return true
    }

    /// Clears the user's (public) attributes only. The agent's own private attributes
    /// (sessionId, osName, deviceModel, appBuild...) are kept -- they describe the session,
    /// not the user's data, and are saved with every event.
    @objc public func removeAllSessionAttributes() {
        stateLock.lock()
        defer { stateLock.unlock() }
        liveAttributes.removeAll()
        scheduleFlushLocked()
    }

    /// Clears the public and the agent's private attributes. For agent shutdown only.
    @objc public func removeAllSessionAndPrivateAttributes() {
        stateLock.lock()
        defer { stateLock.unlock() }
        liveAttributes.removeAll()
        livePrivateAttributes.removeAll()
        scheduleFlushLocked()
    }

    /// Snapshots of the live session's attributes.
    @objc public func publicSessionAttributes() -> [String: Any] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return liveAttributes
    }

    @objc public func privateSessionAttributes() -> [String: Any] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return livePrivateAttributes
    }

    /// Public and private merged; private wins on a name clash.
    @objc public func allSessionAttributes() -> [String: Any] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return liveAttributes.merging(livePrivateAttributes) { _, privateValue in privateValue }
    }

    /// Writes any pending attribute changes now rather than waiting out the coalescing delay.
    @objc public func flushPendingSessionAttributes() {
        stateLock.lock()
        flushScheduled = false
        storeLiveManifestLocked()
        stateLock.unlock()
    }

    private func scheduleFlushLocked() {
        guard liveSession != nil, !flushScheduled else { return }
        flushScheduled = true
        flushQueue.asyncAfter(deadline: .now() + NRSessionStore.attributeFlushDelay) { [weak self] in
            self?.flushPendingSessionAttributes()
        }
    }

    private func storeLiveManifestLocked() {
        guard let live = liveSession else { return }
        manifestStore.store(NRSessionManifest(sessionId: live.sessionId,
                                              realAgentId: live.realAgentId,
                                              sessionStartMs: live.sessionStartMs,
                                              lastUpdateMs: live.lastUpdateMs,
                                              sessionAttributes: liveAttributes,
                                              privateAttributes: livePrivateAttributes,
                                              appVersion: live.appVersion))
    }

    // MARK: - Reads

    /// Public and private attributes merged, for any session. The live session is answered
    /// from memory (the disk copy may lag by the coalescing delay). Nil when no manifest exists.
    @objc(attributesForSessionId:)
    public func attributes(forSessionId sessionId: String) -> [String: Any]? {
        stateLock.lock()
        if let live = liveSession, live.sessionId == sessionId {
            let merged = liveAttributes.merging(livePrivateAttributes) { _, privateValue in privateValue }
            stateLock.unlock()
            return merged
        }
        stateLock.unlock()
        return manifestStore.manifest(forSessionId: sessionId)?.allAttributes
    }

    /// The most recent previous session's attributes, split public/private, or nil when no
    /// manifest exists (callers fall back to the legacy attribute files).
    @objc public func latestSessionAttributes() -> NRPersistedSessionAttributes? {
        stateLock.lock()
        let liveId = liveSession?.sessionId
        stateLock.unlock()
        guard let manifest = manifestStore.latestManifest(excludingSessionId: liveId) else { return nil }
        return NRPersistedSessionAttributes(publicAttributes: manifest.sessionAttributes,
                                            privateAttributes: manifest.privateAttributes)
    }

    // MARK: - Test support

    /// Forgets the live session and its attributes without touching disk -- what a fresh
    /// process launch looks like. Tests only.
    @objc public func resetLiveStateForTesting() {
        stateLock.lock()
        liveSession = nil
        liveAttributes = [:]
        livePrivateAttributes = [:]
        sessionIdsStartedInProcess.removeAll()
        stateLock.unlock()
    }

    /// Forgets the live session so nothing is written for it again, and waits for writes
    /// already queued. The caller then deletes the cache folder (`NREventPersistenceController.purgeAll`).
    func discardLiveSession() {
        stateLock.lock()
        liveSession = nil
        liveAttributes = [:]
        livePrivateAttributes = [:]
        stateLock.unlock()
        manifestStore.synchronize()
    }

    /// Deletes every persisted manifest. Tests only.
    @objc public func deleteAllManifestsForTesting() {
        manifestStore.deleteAll()
    }

    // MARK: - Legacy migration

    /// Imports a session recorded by the pre-manifest attribute files, unless manifests
    /// already exist. Blocks until the manifest is on disk so the caller can then delete the
    /// legacy files without risking the only copy.
    @objc(importLegacySessionWithSessionId:lastUpdateMs:sessionAttributes:privateAttributes:)
    public func importLegacySession(sessionId: String,
                                    lastUpdateMs: Int64,
                                    sessionAttributes: [String: Any],
                                    privateAttributes: [String: Any]) {
        guard manifestStore.latestManifest() == nil else { return }
        manifestStore.store(NRSessionManifest(sessionId: sessionId,
                                              realAgentId: 0,
                                              sessionStartMs: lastUpdateMs,
                                              lastUpdateMs: lastUpdateMs,
                                              sessionAttributes: sessionAttributes,
                                              privateAttributes: privateAttributes))
        manifestStore.synchronize()
    }

    // MARK: - Retention

    /// Removes the manifests of every session except the live one and `protectedSessionIds`.
    /// For launch, once the previous session's attributes have been carried into the live
    /// session's manifest, so a finished session doesn't leave its directory behind.
    func removeFinishedManifests(protectedSessionIds: Set<String>) {
        stateLock.lock()
        var keep = protectedSessionIds
        if let liveId = liveSession?.sessionId { keep.insert(liveId) }
        let hasLiveSession = liveSession != nil
        stateLock.unlock()
        // Without a live manifest the previous session's attributes may not have been carried
        // over yet, so there's nothing safe to prune against.
        guard hasLiveSession else { return }
        manifestStore.deleteManifests(keeping: keep)
    }

    /// Evicts manifests past the 7-day cap, then the oldest past the count cap. Never evicts
    /// the live session or any in `protectedSessionIds` (sessions that still have persisted events).
    func evictManifests(nowMs: Int64, protectedSessionIds: Set<String>) {
        stateLock.lock()
        var protected = protectedSessionIds
        if let liveId = liveSession?.sessionId { protected.insert(liveId) }
        stateLock.unlock()
        manifestStore.evictManifests(olderThanMs: NRSessionStore.defaultRetentionMs,
                                     nowMs: nowMs,
                                     liveSessionIds: protected,
                                     maxCount: NRSessionStore.defaultMaxSessionManifestCount)
    }
}

/// A previous session's attributes, split the way `NRMASAM` stores them.
@objc(NRPersistedSessionAttributes)
public final class NRPersistedSessionAttributes: NSObject {
    @objc public let publicAttributes: [String: Any]
    @objc public let privateAttributes: [String: Any]

    init(publicAttributes: [String: Any], privateAttributes: [String: Any]) {
        self.publicAttributes = publicAttributes
        self.privateAttributes = privateAttributes
    }
}
