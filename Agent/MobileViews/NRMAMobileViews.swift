//
//  NRMAMobileViews.swift
//  NewRelicAgent
//
//  The agent's Objective-C entry point into Mobile Views (whose Swift types are internal): the public
//  NewRelic API, agent lifecycle, and the analytics, handled-exception and crash paths that stamp the
//  referrer. No logic beyond flag gates. Public only so framework Objective-C can see it; not
//  supported API.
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

    /// Closes the open manual and `NRMAMobileViewTracker` visits; no callback ends them at
    /// backgrounding, so the last screen would go unreported. SwiftUI modifiers handle their own.
    @objc public static func applicationDidEnterBackground() {
        if NRMAFlags.shouldEnableManualMobileViews() {
            NRMAViewContext.shared.flushCurrentManualViewOnBackground()
        }
        if NRMAFlags.shouldEnableAutomaticMobileViews() {
            NRMAMobileViewTracker.shared.flushOpenVisitsOnBackground()
        }
    }

    /// Re-opens the tracker visits closed at background (manual views stay closed). Main thread
    /// only. A no-op when nothing is on screen (first foreground of a launch).
    @objc public static func applicationWillEnterForeground() {
        guard NRMAFlags.shouldEnableAutomaticMobileViews() else { return }
        NRMAMobileViewTracker.shared.reopenOpenVisitsOnForeground()
    }

    /// Reopens the cap shared by view timings recorded with no view current.
    @objc public static func sessionDidStart() {
        NRMAViewTiming.shared.resetUnattributedCapForNewSession()
    }

    // MARK: - Public API (+[NewRelic ...])

    /// `+[NewRelic setCurrentView:viewClass:uiFramework:attributes:]`. Route-change model: emits the
    /// previous manual view and makes `name` current.
    @objc(setCurrentView:viewClass:uiFramework:attributes:)
    public static func setCurrentView(_ name: String, viewClass: String?, uiFramework: String?,
                                      attributes: [String: Any]?) {
        guard NRMAFlags.shouldEnableManualMobileViews() else {
            NRLOG_AGENT_VERBOSE("setCurrentView: ignored because NRFeatureFlag_ManualMobileViews is disabled.")
            return
        }
        guard !name.isEmpty else {
            NRLOG_AGENT_VERBOSE("setCurrentView: ignored because name must be a non-empty string.")
            return
        }
        NRMAViewContext.shared.setCurrentManualView(name, viewClass: viewClass, uiFramework: uiFramework,
                                                    attributes: attributes)
    }

    /// `+[NewRelic beginViewLoad]`. Flag-gated in NRMAViewContext, next to the state it writes, so a
    /// begin recorded while ManualViews is off cannot be consumed by a later setCurrentView:.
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

    /// Merges the current/previous view referrer into `attributes`, agent keys winning. Unchanged (nil
    /// stays nil) unless a Mobile Views flag is on and a view is current.
    @objc(mergeReferrerAttributesInto:)
    public static func mergeReferrerAttributes(into attributes: [String: Any]?) -> [String: Any]? {
        NRMAViewContext.mergeReferrerAttributes(into: attributes)
    }

    // MARK: - Crash reports (processed on next launch)

    /// The previous launch's last currentView / previousView, or nil. Never this launch's, however
    /// early it is called.
    @objc public static func previousLaunchReferrerAttributes() -> [String: String]? {
        NRMAViewContext.previousLaunchReferrerAttributes()
    }

    /// MobileView events for the previous launch's visits open at its crash, ended at `crashTimeMs`
    /// (epoch ms), excluding visits that already have one in `events`.
    @objc(crashedVisitEventsEndingAt:sessionStartMs:excludingEventsIn:)
    public static func crashedVisitEvents(endingAt crashTimeMs: Double, sessionStartMs: Double,
                                          excludingEventsIn events: [Any]?) -> [[String: Any]] {
        NRMAViewContext.crashedVisitEvents(endingAt: crashTimeMs, sessionStartMs: sessionStartMs,
                                           excludingEventsIn: events, fromPreviousLaunch: true)
    }

    /// Drops the previous launch's view state. Call once at startup, after a pending crash has read it.
    @objc public static func discardPreviousLaunchState() {
        NRMAViewContext.discardPreviousLaunchState()
    }
}
