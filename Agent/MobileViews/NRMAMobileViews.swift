//
//  NRMAMobileViews.swift
//  NewRelicAgent
//
//  The Objective-C entry points into Mobile Views.
//
//  Mobile Views is written in Swift and its types are internal. The agent's Objective-C -- the public
//  NewRelic API, the agent lifecycle, and the analytics, handled-exception and crash paths that stamp
//  the referrer -- reaches it through this one class, which holds no logic of its own beyond the flag
//  gates those call sites used to repeat.
//
//  Public only because a framework's Objective-C can see nothing in Swift that is not; it is not part
//  of the agent's supported API.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

@_implementationOnly import NewRelicPrivate
import Foundation

/// :nodoc:
@objc(NRMAMobileViews)
public final class NRMAMobileViews: NSObject {

    private override init() {}

    // MARK: - Agent lifecycle (NewRelicAgentInternal)

    /// Installs the UIViewController lifecycle tracking when NRFeatureFlag_AutomaticMobileViews is on.
    @objc public static func startAutomaticTracking() {
        guard NRMAFlags.shouldEnableAutomaticMobileViews() else { return }
        NRMAMobileViewTracker.shared.start()
    }

    /// Closes out every view that is still on screen, so the screen the user left the app on is
    /// reported at all. A MobileView event describes a completed visit and nothing else marks this
    /// moment as one: no view controller callback and no SwiftUI onDisappear fires when an app is
    /// backgrounded. Both automatic producers re-open these visits when the app comes back.
    @objc public static func applicationDidEnterBackground() {
        if NRMAFlags.shouldEnableManualMobileViews() {
            NRMAViewContext.shared.flushCurrentManualViewOnBackground()
        }
        if NRMAFlags.shouldEnableAutomaticMobileViews() {
            NRMAMobileViewTracker.shared.flushOpenVisitsOnBackground()
        }
    }

    /// Re-opens the visits `applicationDidEnterBackground()` closed. Call on the main thread, where the
    /// view producers live. A no-op when nothing is on screen (the first foreground of a launch).
    @objc public static func applicationWillEnterForeground() {
        guard NRMAFlags.shouldEnableAutomaticMobileViews() else { return }
        NRMAMobileViewTracker.shared.reopenOpenVisitsOnForeground()
    }

    /// Reopens the cap shared by view timings recorded with no view current.
    @objc public static func sessionDidStart() {
        NRMAViewTiming.shared.resetUnattributedCapForNewSession()
    }

    // MARK: - Public API (+[NewRelic ...])

    /// `+[NewRelic setCurrentView:viewClass:uiFramework:attributes:]`. SPA / route-change model: closes
    /// out the previous manual view (emitting its timeVisibleMs) and makes `name` current.
    @objc(setCurrentView:viewClass:uiFramework:attributes:)
    public static func setCurrentView(_ name: String, viewClass: String?, uiFramework: String?,
                                      attributes: [String: Any]?) {
        guard NRMAFlags.shouldEnableManualMobileViews() else {
            NRLOG_AGENT_VERBOSE("setCurrentView: ignored because NRFeatureFlag_ManualViews is disabled.")
            return
        }
        guard !name.isEmpty else {
            NRLOG_AGENT_VERBOSE("setCurrentView: ignored because name must be a non-empty string.")
            return
        }
        NRMAViewContext.shared.setCurrentManualView(name, viewClass: viewClass, uiFramework: uiFramework,
                                                    attributes: attributes)
    }

    /// `+[NewRelic beginViewLoad]`. The ManualViews flag gate lives with the state this writes, so a
    /// begin recorded while the feature is off cannot be consumed by a later setCurrentView:.
    @objc public static func beginViewLoad() {
        NRMAViewContext.shared.beginManualViewLoad()
    }

    /// `+[NewRelic markViewTiming:]`. Validation, capping and the flag gate live in NRMAViewTiming.
    @objc(markViewTiming:)
    public static func markViewTiming(_ name: String) -> Bool {
        NRMAViewTiming.shared.markTiming(named: name)
    }

    /// `+[NewRelic recordViewTiming:milliseconds:]`.
    @objc(recordViewTiming:milliseconds:)
    public static func recordViewTiming(_ name: String, milliseconds: Double) -> Bool {
        NRMAViewTiming.shared.recordTiming(named: name, milliseconds: milliseconds)
    }

    // MARK: - Referrer (breadcrumbs, requests, handled exceptions)

    /// `attributes` with the current/previous view referrer merged in, agent-owned keys winning. Returns
    /// `attributes` unchanged (nil stays nil) unless a Mobile Views flag is on and a view is current.
    @objc(mergeReferrerAttributesInto:)
    public static func mergeReferrerAttributes(into attributes: [String: Any]?) -> [String: Any]? {
        NRMAViewContext.mergeReferrerAttributes(into: attributes)
    }

    // MARK: - Crash reports (processed on next launch)

    /// The crashed session's last known currentView / previousView, read back from disk. Nil if none
    /// was persisted.
    @objc public static func persistedReferrerAttributes() -> [String: String]? {
        NRMAViewContext.persistedReferrerAttributes()
    }

    /// The MobileView events of the visits still open at the crash, each ended at `crashTimeMs` (epoch
    /// milliseconds). Visits that already have a MobileView in `events` are left out.
    @objc(crashedVisitEventsEndingAt:sessionStartMs:excludingEventsIn:)
    public static func crashedVisitEvents(endingAt crashTimeMs: Double, sessionStartMs: Double,
                                          excludingEventsIn events: [Any]?) -> [[String: Any]] {
        NRMAViewContext.crashedVisitEvents(endingAt: crashTimeMs, sessionStartMs: sessionStartMs,
                                           excludingEventsIn: events)
    }

    /// Deletes the persisted view state. Call once at startup, after a pending crash has read it.
    @objc public static func clearPersistedReferrerAttributes() {
        NRMAViewContext.clearPersistedReferrerAttributes()
    }
}
