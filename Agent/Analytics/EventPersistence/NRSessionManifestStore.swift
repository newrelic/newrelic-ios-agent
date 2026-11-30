//
//  NRSessionManifestStore.swift
//  Agent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import Foundation
@_implementationOnly import NewRelicPrivate

/// File-per-session persisted store for `NRSessionManifest`s, under
/// `<storePath>/nr_session_manifest/`. Looked up directly by filename
/// (`<sessionId>.json`) -- O(1), no index needed since `NREventRecord.sessionId`
/// is exactly the lookup key.
///
/// Shares one serial queue for all reads/writes/deletes so retention eviction
/// can never race a concurrent write for the same manifest.
final class NRSessionManifestStore {

    private let directoryURL: URL
    private let queue = DispatchQueue(label: "com.newrelic.eventpersistence.manifeststore")

    init(storePath: String) {
        directoryURL = URL(fileURLWithPath: storePath).appendingPathComponent("nr_session_manifest", isDirectory: true)
        NREventPersistenceFileSupport.prepareProtectedDirectory(at: directoryURL)
    }

    private func fileURL(forSessionId sessionId: String) -> URL {
        directoryURL.appendingPathComponent("\(sessionId).json")
    }

    func store(_ manifest: NRSessionManifest) {
        queue.async { [directoryURL] in
            guard let data = try? NRMAJSON.data(withJSONObject: manifest.dictionaryRepresentation, options: []) else {
                NRLOG_AGENT_ERROR("NREventPersistence: failed to serialize session manifest \(manifest.sessionId)")
                return
            }
            let url = directoryURL.appendingPathComponent("\(manifest.sessionId).json")
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                NRLOG_AGENT_ERROR("NREventPersistence: failed to write session manifest \(manifest.sessionId): \(error)")
            }
        }
    }

    func manifest(forSessionId sessionId: String) -> NRSessionManifest? {
        queue.sync {
            NRSessionManifestStore.readManifest(at: fileURL(forSessionId: sessionId))
        }
    }

    /// The most recently updated manifest, optionally skipping the live session. Used to
    /// restore the previous session's attributes at launch.
    func latestManifest(excludingSessionId: String? = nil) -> NRSessionManifest? {
        queue.sync {
            let contents = (try? FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)) ?? []
            return contents
                .filter { $0.pathExtension == "json" && $0.deletingPathExtension().lastPathComponent != excludingSessionId }
                .compactMap { NRSessionManifestStore.readManifest(at: $0) }
                .max { $0.lastUpdateMs < $1.lastUpdateMs }
        }
    }

    /// Removes every manifest. Used by tests.
    func deleteAll() {
        queue.sync {
            let contents = (try? FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)) ?? []
            for url in contents where url.pathExtension == "json" {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func delete(sessionId: String) {
        queue.async { [directoryURL] in
            try? FileManager.default.removeItem(at: directoryURL.appendingPathComponent("\(sessionId).json"))
        }
    }

    /// Blocks until every store/delete/evict enqueued before this call has
    /// finished. Used by tests.
    func synchronize() {
        queue.sync {}
    }

    /// Evicts a manifest once unreferenced by any live event and older than the
    /// retention cap, then evicts the oldest remaining non-live manifests (by
    /// `lastUpdateMs`) if still over `maxCount`. Live sessions are never evicted.
    func evictManifests(olderThanMs maxAgeMs: Int64, nowMs: Int64, liveSessionIds: Set<String>, maxCount: Int) {
        queue.async { [directoryURL] in
            let fileManager = FileManager.default
            guard let contents = try? fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) else {
                return
            }

            var survivingNonLive: [(url: URL, lastUpdateMs: Int64)] = []
            var liveCount = 0

            for url in contents where url.pathExtension == "json" {
                let sessionId = url.deletingPathExtension().lastPathComponent
                if liveSessionIds.contains(sessionId) {
                    liveCount += 1
                    continue
                }
                guard let manifest = NRSessionManifestStore.readManifest(at: url) else {
                    try? fileManager.removeItem(at: url) // corrupt, unreferenced -- safe to drop
                    continue
                }
                if nowMs - manifest.lastUpdateMs > maxAgeMs {
                    try? fileManager.removeItem(at: url)
                    continue
                }
                survivingNonLive.append((url, manifest.lastUpdateMs))
            }

            let overflow = (liveCount + survivingNonLive.count) - maxCount
            guard overflow > 0 else { return }
            survivingNonLive.sort { $0.lastUpdateMs < $1.lastUpdateMs }
            for entry in survivingNonLive.prefix(overflow) {
                try? fileManager.removeItem(at: entry.url)
            }
        }
    }

    private static func readManifest(at url: URL) -> NRSessionManifest? {
        guard let data = try? Data(contentsOf: url),
              let dict = try? NRMAJSON.jsonObject(with: data, options: []) as? [String: Any],
              let manifest = NRSessionManifest(dictionary: dict) else {
            return nil
        }
        return manifest
    }
}
