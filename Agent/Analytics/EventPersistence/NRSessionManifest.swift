//
//  NRSessionManifest.swift
//  Agent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import Foundation

/// Per-session snapshot of session attributes. Looked up by `sessionId` at
/// replay time to resolve the final attribute set for a recovered
/// `NREventRecord`. Mirrors the Android agent's `SessionManifest`.
struct NRSessionManifest {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let sessionId: String
    let realAgentId: UInt64
    /// Epoch milliseconds.
    let sessionStartMs: Int64
    /// Epoch milliseconds -- refreshed on every harvest tick so a manifest's
    /// own retention can be judged independently of any event referencing it.
    var lastUpdateMs: Int64
    /// Public (user-set) session attributes.
    var sessionAttributes: [String: Any]
    /// Private (`NRSession`) attributes, kept apart so a later session restores each to the
    /// right bucket.
    var privateAttributes: [String: Any]
    /// The app version the session ran under. Never sent: ingest takes the version from the
    /// data_token, so this only lets a later launch recognise events from another app version.
    /// Nil when written by an agent that didn't record it.
    var appVersion: String?

    /// Public and private merged the way payloads see them; private wins on a name clash.
    var allAttributes: [String: Any] {
        sessionAttributes.merging(privateAttributes) { _, privateValue in privateValue }
    }

    init(sessionId: String,
         realAgentId: UInt64,
         sessionStartMs: Int64,
         lastUpdateMs: Int64,
         sessionAttributes: [String: Any],
         privateAttributes: [String: Any] = [:],
         appVersion: String? = nil,
         schemaVersion: Int = NRSessionManifest.currentSchemaVersion) {
        self.schemaVersion = schemaVersion
        self.sessionId = sessionId
        self.realAgentId = realAgentId
        self.sessionStartMs = sessionStartMs
        self.lastUpdateMs = lastUpdateMs
        self.sessionAttributes = sessionAttributes
        self.privateAttributes = privateAttributes
        self.appVersion = appVersion
    }

    init?(dictionary: [String: Any]) {
        guard let sessionId = dictionary["sessionId"] as? String,
              let sessionStartMsNumber = dictionary["sessionStartMs"] as? NSNumber else {
            return nil
        }
        self.schemaVersion = (dictionary["schemaVersion"] as? NSNumber)?.intValue ?? NRSessionManifest.currentSchemaVersion
        self.sessionId = sessionId
        self.realAgentId = (dictionary["realAgentId"] as? NSNumber)?.uint64Value ?? 0
        self.sessionStartMs = sessionStartMsNumber.int64Value
        self.lastUpdateMs = (dictionary["lastUpdateMs"] as? NSNumber)?.int64Value ?? sessionStartMsNumber.int64Value
        self.sessionAttributes = (dictionary["sessionAttributes"] as? [String: Any]) ?? [:]
        self.privateAttributes = (dictionary["privateAttributes"] as? [String: Any]) ?? [:]
        self.appVersion = dictionary["appVersion"] as? String
    }

    var dictionaryRepresentation: [String: Any] {
        var dictionary: [String: Any] = [
            "schemaVersion": schemaVersion,
            "sessionId": sessionId,
            "realAgentId": realAgentId,
            "sessionStartMs": sessionStartMs,
            "lastUpdateMs": lastUpdateMs,
            "sessionAttributes": sessionAttributes,
            "privateAttributes": privateAttributes
        ]
        if let appVersion = appVersion {
            dictionary["appVersion"] = appVersion
        }
        return dictionary
    }
}
