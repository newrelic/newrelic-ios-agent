//
//  NREventPersistenceFileSupport.swift
//  Agent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import Foundation

/// Shared directory-protection setup for the event-persistence stores, so
/// `NRFileEventStore` and `NRSessionManifestStore` don't each reimplement it.
enum NREventPersistenceFileSupport {

    /// Creates `url` (if needed) with Session Replay's file-protection level, and
    /// excludes it from iCloud/iTunes backup (data here must not outlive the 7-day cap).
    static func prepareProtectedDirectory(at url: URL) {
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
        } catch {
            NRLOG_AGENT_ERROR("NREventPersistence: failed to create directory at \(url.path): \(error)")
            return
        }

        var excludedURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        do {
            try excludedURL.setResourceValues(resourceValues)
        } catch {
            NRLOG_AGENT_WARNING("NREventPersistence: failed to exclude \(url.path) from backup: \(error)")
        }
    }

    // MARK: - Layout
    //
    // <storePath>/nr_event_cache/<sessionId>/<eventUUID>.json   one file per event
    // <storePath>/nr_event_cache/<sessionId>/_manifest.json     that session's manifest
    //
    // The files are the only state: there is no index to keep consistent with them, so a crash
    // can never leave an event the store doesn't know about.

    /// The one serial queue for every read/write/delete in the cache, shared by both stores:
    /// they work in the same session directories, so one queue means a write can never land after
    /// -- and resurrect -- a delete, and eviction can never race a write, across event files and
    /// manifests alike. Neither store calls the other from inside a block, so `sync` here can't
    /// deadlock.
    static let ioQueue = DispatchQueue(label: "com.newrelic.eventpersistence.io")

    static let rootDirectoryName = "nr_event_cache"
    static let manifestFileName = "_manifest.json"

    static func rootURL(storePath: String) -> URL {
        URL(fileURLWithPath: storePath).appendingPathComponent(rootDirectoryName, isDirectory: true)
    }

    private static let safeNameCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-_")
        return set
    }()

    /// Ids become path components, so percent-encode anything that isn't alphanumeric, `-` or
    /// `_` (this also neutralizes `/` and `..`).
    static func encodedName(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: safeNameCharacters) ?? ""
    }

    static func decodedName(_ name: String) -> String {
        name.removingPercentEncoding ?? name
    }

    /// Removes `url` only if it is an empty directory. A session directory holds both event files
    /// and the manifest, so each store may only remove it once the other's files are gone too;
    /// POSIX `rmdir` fails on a non-empty one.
    static func removeDirectoryIfEmpty(_ url: URL) {
        _ = rmdir(url.path)
    }
}
