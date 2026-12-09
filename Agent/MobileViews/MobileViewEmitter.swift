//
//  MobileViewEmitter.swift
//  Agent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

@_implementationOnly import NewRelicPrivate
import Foundation

// MARK: - Schema

/// Every attribute name the MobileView / MobileViewTiming schemas use.
internal enum NRViewAttribute {
    static let viewClass                 = "viewClass"
    static let viewName                  = "viewName"
    static let viewInstanceId            = "viewInstanceId"
    static let previousView              = "previousView"
    static let previousViewInstanceId    = "previousViewInstanceId"
    static let uiFramework               = "uiFramework"
    static let loadTimeMs                = "loadTimeMs"
    static let loadTimeUnavailableReason = "loadTimeUnavailableReason"
    static let timeVisibleMs             = "timeVisibleMs"
    static let containsWebView           = "containsWebView"
    static let isFullScreenWebView       = "isFullScreenWebView"
    static let isTopLevelView            = "isTopLevelView"
    static let timingName                = "timingName"
    static let durationMs                = "durationMs"

    /// The MobileView schema (IDD §5.3). Customer attributes can never set these, even on an event
    /// that does not write the key.
    static let reservedForMobileView: Set<String> = [
        viewClass, viewName, viewInstanceId, previousView, previousViewInstanceId,
        uiFramework, loadTimeMs, loadTimeUnavailableReason, timeVisibleMs,
        containsWebView, isFullScreenWebView, isTopLevelView,
    ]
}

/// The UI toolkit that observed the view; nil on the record when the producer does not know.
/// Also picks the gating flag, so a manual view stays `.manual` whatever toolkit its caller
/// declared (that goes in `MobileViewRecord.declaredFramework`).
internal enum NRViewFramework: String {
    case uiKit   = "UIKit"
    case swiftUI = "SwiftUI"
    case manual  = "Manual"
}

/// Whether a view's construction-to-visible interval could be trusted. A sum type because exactly
/// one of `loadTimeMs` / `loadTimeUnavailableReason` is written.
internal enum NRViewLoadOutcome {
    case measured(Double)                 // milliseconds
    case unavailable(Reason)

    internal enum Reason: String {
        /// setCurrentView without beginLoad
        case noLoadStartDeclared
        /// No construction start observed, or it was over NRMAViewTiming.maxMilliseconds before appear.
        case noConstructionObserved
        /// SwiftUI preserved the view's identity: nothing was rebuilt to time.
        case notRebuilt
    }
}

/// Where `previousView` / `previousViewInstanceId` come from.
internal enum NRViewReferrer {
    case none
    /// Captured by the producer at appear time: by emit (end of visit) the view context has moved on.
    case explicit(name: String?, instanceId: String?)

    /// `.none` unless `name` is non-empty: an instance id without a view name is not a referrer.
    static func captured(name: String?, instanceId: String?) -> NRViewReferrer {
        guard let name = name, !name.isEmpty else { return .none }
        return .explicit(name: name, instanceId: instanceId)
    }
}

/// What the agent saw of one visit's view tree. Every automatic producer supplies one, so
/// `WHERE containsWebView IS false` matches every native screen. Manual views have none: the agent
/// never sees the customer's screen, so `false` would be a claim it cannot make.
internal struct NRViewComposition {
    /// A visible web view was in the tree at some point during the visit.
    var containsWebView: Bool
    /// One web view covered the content area (see NRMAWebViewPresence) at some point during the visit.
    var isFullScreenWebView: Bool
    /// Not a child embedded in another tracked screen.
    var isTopLevelView: Bool
}

// MARK: - Records

/// One MobileView event: one per visit, emitted when the view goes away, since `timeVisibleMs` is
/// unknown before then. The producer captures load and referrer at appear, and owns all timing
/// state (timestamps, associated objects, locks); this type owns the event's shape.
internal struct MobileViewRecord {
    var viewName: String
    var viewClass: String?
    var instanceId: String
    var framework: NRViewFramework?
    /// The toolkit passed to setCurrentView: ("ReactNative", ...), written as `uiFramework` instead
    /// of "Manual". Ignored unless `framework` is `.manual`.
    var declaredFramework: String?
    var referrer: NRViewReferrer = .none
    /// nil omits both loadTimeMs and loadTimeUnavailableReason.
    var load: NRViewLoadOutcome?
    /// Milliseconds on screen, reported however short; filtering brief visits is left to queries.
    var timeVisibleMs: Double?
    /// nil omits containsWebView, isFullScreenWebView and isTopLevelView.
    var composition: NRViewComposition?
    var custom: [String: Any]?

    /// Reserved keys are dropped from `custom` (from `nrMobileViewAttributes` or setCurrentView:).
    internal func attributes() -> [String: Any] {
        var attrs: [String: Any] = (custom ?? [:]).filter {
            !NRViewAttribute.reservedForMobileView.contains($0.key)
        }

        switch referrer {
        case .none:
            break
        case .explicit(let name, let instanceId):
            if let name = name, !name.isEmpty {
                attrs[NRViewAttribute.previousView] = name
            }
            if let instanceId = instanceId, !instanceId.isEmpty {
                attrs[NRViewAttribute.previousViewInstanceId] = instanceId
            }
        }

        attrs[NRViewAttribute.viewName]       = viewName
        attrs[NRViewAttribute.viewInstanceId] = instanceId

        if let viewClass = viewClass, !viewClass.isEmpty {
            attrs[NRViewAttribute.viewClass] = viewClass
        }
        // Omitted when unknown, never defaulted.
        if let framework = framework {
            if framework == .manual, let declared = declaredFramework, !declared.isEmpty {
                attrs[NRViewAttribute.uiFramework] = declared
            } else {
                attrs[NRViewAttribute.uiFramework] = framework.rawValue
            }
        }

        // An untrusted loadTimeMs is omitted, not zeroed, so it cannot drag percentiles down; the
        // reason makes the omission diagnosable in NRDB.
        switch load {
        case .none:
            break
        case .some(.measured(let ms)) where ms <= NRMAViewTiming.maxMilliseconds:
            attrs[NRViewAttribute.loadTimeMs] = NSNumber(value: ms)
        case .some(.measured):
            // Over the limit, NRMAViewContext does not vouch for the start, so there is no baseline.
            attrs[NRViewAttribute.loadTimeUnavailableReason] =
                NRViewLoadOutcome.Reason.noConstructionObserved.rawValue
        case .some(.unavailable(let reason)):
            attrs[NRViewAttribute.loadTimeUnavailableReason] = reason.rawValue
        }

        if let timeVisibleMs = timeVisibleMs {
            attrs[NRViewAttribute.timeVisibleMs] = NSNumber(value: timeVisibleMs)
        }

        if let composition = composition {
            // Enforced here for every producer: a full-screen web view implies containsWebView.
            let isFullScreen = composition.isFullScreenWebView
            attrs[NRViewAttribute.containsWebView] = NSNumber(value: composition.containsWebView || isFullScreen)
            attrs[NRViewAttribute.isFullScreenWebView] = NSNumber(value: isFullScreen)
            attrs[NRViewAttribute.isTopLevelView] = NSNumber(value: composition.isTopLevelView)
        }

        return attrs
    }

    @discardableResult
    internal func emit() -> Bool {
        guard NRMobileViewEmitter.isEnabled(for: framework) else { return false }
        return NRMobileViewEmitter.send(attributes(), timing: false)
    }
}

/// One MobileViewTiming event. Shares `viewName` / `viewInstanceId` meaning with MobileView; the
/// schemas are otherwise free to diverge.
internal struct ViewTimingRecord {
    var timingName: String
    var durationMs: Double
    var viewName: String?
    var viewInstanceId: String?
    var previousView: String?

    internal func attributes() -> [String: Any] {
        var attrs: [String: Any] = [
            NRViewAttribute.timingName:  timingName,
            NRViewAttribute.durationMs: NSNumber(value: durationMs),
        ]
        // Absent, never empty-string.
        if let viewName = viewName, !viewName.isEmpty {
            attrs[NRViewAttribute.viewName] = viewName
        }
        if let viewInstanceId = viewInstanceId, !viewInstanceId.isEmpty {
            attrs[NRViewAttribute.viewInstanceId] = viewInstanceId
        }
        if let previousView = previousView, !previousView.isEmpty {
            attrs[NRViewAttribute.previousView] = previousView
        }
        return attrs
    }
}

// MARK: - Transport

/// The single place view data leaves the agent.
internal enum NRMobileViewEmitter {

    internal static var isViewTrackingEnabled: Bool {
        NRMAFlags.shouldEnableAutomaticMobileViews() || NRMAFlags.shouldEnableManualMobileViews()
    }

    /// Manual views are gated by the manual flag, everything else by the automatic flag (a nil
    /// framework only comes from an automatic producer).
    internal static func isEnabled(for framework: NRViewFramework?) -> Bool {
        framework == .manual
            ? NRMAFlags.shouldEnableManualMobileViews()
            : NRMAFlags.shouldEnableAutomaticMobileViews()
    }

    /// Emits `ViewTimingRecord.attributes()` that NRMAViewTiming admitted. Either flag suffices.
    internal static func emitTiming(_ attributes: [String: Any]) -> Bool {
        guard isViewTrackingEnabled else { return false }
        return send(attributes, timing: true)
    }

    /// Calls NRMAAnalytics directly: `+[NewRelic recordCustomEvent:]` refuses these reserved event
    /// types. So the shutdown check that path does is repeated here.
    internal static func send(_ attributes: [String: Any], timing: Bool) -> Bool {
        guard let agent = NewRelicAgentInternal.sharedInstance(), !agent.isShutdown,
              let analytics = agent.analyticsController else { return false }

        return timing
            ? analytics.addViewTimingEvent(attributes: attributes)
            : analytics.addMobileViewEvent(attributes: attributes)
    }
}
