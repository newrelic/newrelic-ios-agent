//
//  NRViewModifier.swift
//  NewRelicAgent
//
//  Created by Mike Bruin on 2/28/23.
//  Copyright © 2023 New Relic. All rights reserved.
//

//
// This is an experimental feature to better track SwiftUI.
//

@_implementationOnly import NewRelicPrivate

#if canImport(SwiftUI)
import SwiftUI
#if !os(watchOS)
import Combine
import UIKit
#endif

@available(iOS 13, tvOS 13, *)
internal struct NRViewModifier: SwiftUI.ViewModifier {
    
    let name: String
    
    @State private var uniqueInteractionTraceIdentifier: String?

    func body(content: Content) -> some View {
        content.onAppear {
            uniqueInteractionTraceIdentifier = NewRelic.startInteraction(withName: name)
        }
        .onDisappear {
            NewRelic.stopCurrentInteraction(uniqueInteractionTraceIdentifier)
        }
    }
}

//
// This is an experimental feature to better track SwiftUI.
//

@available(iOS 13, tvOS 13, *)
public extension SwiftUI.View {
    func NRTrackView(name: String? = nil) -> some View {
        modifier(NRViewModifier(name: name ?? String(describing: type(of: self))))
    }
}

// MARK: - MobileViews: SwiftUI support

/// Emit-time gate for the SwiftUI MobileView modifier. The modifier is compiled into the app's view
/// tree, so without this an attached `.NRMobileView(...)` would send data with
/// `NRFeatureFlag_AutomaticMobileViews` off. (The UIKit producer is gated at install, in
/// `NRMAMobileViews.startAutomaticTracking`; manual views at `NRMAMobileViews.setCurrentView`.)
internal enum NRMobileViewGate {

    static var isFeatureEnabled: Bool {
        NRMAFlags.shouldEnableAutomaticMobileViews()
    }

    /// The flag is on and the name is not a skipped system host or container. There is no per-view
    /// opt-out: to not track a screen, do not attach the modifier.
    static func shouldRecord(viewName: String) -> Bool {
        isFeatureEnabled && !NRMAMobileViewTracker.shouldSkipViewName(viewName)
    }
}

/// Emits one MobileView event per visit, on disappear (timeVisibleMs is only known then), with the
/// same schema as `NRMAMobileViewTracker`. onAppear makes the view current, measures load and captures
/// the referrer into @State for that event.
@available(iOS 13, tvOS 13, *)
internal struct NRMobileViewModifier: SwiftUI.ViewModifier {

    /// The caller's name or the modifier's own app type (`SwiftUIScreenResolver.modifierDefaultName`);
    /// `nil` inside `body` with no `name:`, in which case the host's screen name is used once found.
    let declaredName: String?
    let declaredClass: String?
    let customAttributes: [String: Any]?

    @State private var hostName: String?
    @State private var hostClass: String?
    /// An appearance waiting for a name. The host is found a few ms after onAppear; the visit opens
    /// then but is timed from here.
    @State private var pendingAppearTime: Double?

    private var viewName: String? { declaredName ?? hostName }
    private var viewClass: String? { declaredClass ?? hostClass }

    /// Monotonic seconds from `NRMAViewContext.monotonicNow()`, never `Date` (see that method).
    @State private var appearTime: Double?
    @State private var instanceId: String?
    /// Set after an appear/disappear cycle. Since @State resets on rebuild, true at onAppear means
    /// SwiftUI preserved this view and there is no construction to time.
    @State private var hasAppearedBefore: Bool = false
    /// Backgrounding closed this view's open visit, so foregrounding reopens it. Views still in the graph
    /// but off screen (pushed past, unselected tabs) hear the notifications too and must not reopen.
    @State private var closedByBackground = false

    @State private var loadOutcome: NRViewLoadOutcome?
    /// Captured at onAppear: by onDisappear the context's previous view is this screen itself.
    @State private var referrerName: String?
    @State private var referrerInstanceId: String?

#if !os(watchOS)
    @State private var host = NRMobileViewHostRef()
#endif

    // Load time is approximated as modifier creation → onAppear. Wrong for views built long before
    // shown: TabView builds every tab up front, so a tab first selected after five minutes reports a
    // five-minute load; eager containers behave the same.
    private let modifierCreatedAt = NRMAViewContext.monotonicNow()

    func body(content: Content) -> some View {
        content
            .modifier(NRMobileViewHostBridge(onHost: hostFound))
            .onAppear {
                let now = NRMAViewContext.monotonicNow()
                if viewName != nil {
                    openVisit(at: now)
                } else {
                    pendingAppearTime = now
                }
            }
            .onDisappear {
                // A visit that never opened (host never found) has nothing to report.
                pendingAppearTime = nil
                closedByBackground = false
                closeVisit(at: NRMAViewContext.monotonicNow())

                hasAppearedBefore = true
                // A background close keeps the referrer for the reopened visit; a real disappearance
                // does not.
                referrerName = nil
                referrerInstanceId = nil
            }
            .modifier(NRMobileViewBackgroundBridge(
                onBackground: {
                    if closeVisit(at: NRMAViewContext.monotonicNow(), departure: .background) {
                        closedByBackground = true
                    }
                },
                onForeground: { reopenVisit(at: NRMAViewContext.monotonicNow()) }))
    }

    /// Claims the host so automatic collection does not report this screen twice, and names an
    /// unnamed modifier after the host's screen, opening its pending visit.
    ///
    /// Runs inside `didMoveToWindow()`, which can fall in a SwiftUI update, so it writes no @State:
    /// that waits for the next main-queue turn (`nameFromHost`). The claim cannot wait, since the host's
    /// viewDidAppear: may come first and report the screen automatically too.
    private func hostFound(_ host: AnyObject) {
#if !os(watchOS)
        guard let host = host as? UIViewController else { return }
        SwiftUIScreenResolver.claimForModifier(host)

        // Read now: by onDisappear a popped host has no parent. A reference, so not @State writes.
        self.host.controller = host
        self.host.isTopLevel = NRMAMobileViewTracker.isTopLevelController(host)
        if appearTime != nil { beginWebViewTracking() }

        guard declaredName == nil else { return }
        DispatchQueue.main.async { [weak host] in
            guard let host = host else { return }
            nameFromHost(host)
        }
#endif
    }

#if !os(watchOS)
    /// Names an unnamed modifier after `host`'s screen and opens the visit waiting for it, timed from
    /// its onAppear.
    private func nameFromHost(_ host: UIViewController) {
        if hostName == nil {
            guard let identity = SwiftUIScreenResolver.screenIdentity(for: host, ignoringModifier: true) else {
                NRLOG_AGENT_DEBUG("NRMobileView: could not name this screen from its host; pass name: to report it")
                return
            }
            hostName = identity.viewName
            hostClass = identity.viewClass
        }
        if let pending = pendingAppearTime, appearTime == nil {
            pendingAppearTime = nil
            openVisit(at: pending)
        }
    }
#endif

    /// Opens a visit from onAppear, or from `hostFound` once a name is known. Foregrounding uses
    /// `reopenVisit(at:)`.
    private func openVisit(at now: Double) {
        // onAppear without onDisappear (as UIKit's abandoned pop): the open visit goes on.
        guard appearTime == nil else { return }
        closedByBackground = false
        guard let viewName = viewName else { return }
        guard NRMobileViewGate.shouldRecord(viewName: viewName) else { return }

        let id = UUID().uuidString
        appearTime = now
        instanceId = id

        let loadStart: CFAbsoluteTime? = hasAppearedBefore ? nil : modifierCreatedAt

        // One value, so loadTimeMs and loadTimeUnavailableReason are never both set or both missing.
        loadOutcome = hasAppearedBefore
            ? .unavailable(.notRebuilt)
            : .measured(NRMAViewContext.millisecondsBetween(modifierCreatedAt, and: now))
        beginWebViewTracking()

        // Makes this view the referrer for the next view and for breadcrumbs while visible. The load
        // start is the origin of timeToInitialDisplay and of every markViewTiming: on this screen.
        NRMAViewContext.shared.transition(
            toView: viewName,
            instanceId: id,
            appearTime: now,
            loadStartTime: loadStart,
            platform: NRViewFramework.swiftUI.rawValue,
            openVisitEvent: {
                // Read right after the transition; at emit time it would name whatever replaced
                // this screen.
                let referrer = NRMAViewContext.shared.previousViewAttributes()
                referrerName       = referrer[NRViewAttribute.previousView] as? String
                referrerInstanceId = referrer[NRViewAttribute.previousViewInstanceId] as? String
                return openVisitEvent()
            })

        // Out-of-the-box baseline sharing customer marks' origin. Derived from what the transition
        // recorded, and a no-op when no load start was vouched for.
        NRMAViewTiming.shared.recordInitialDisplayForCurrentView()
    }

    /// The event this visit would send if it ended now, for the context to persist so a crash still
    /// reports it. Web views added after this call are not reflected.
    private func openVisitEvent() -> [String: Any]? {
        guard let viewName = viewName, let id = instanceId else { return nil }
        return record(viewName: viewName, instanceId: id, timeVisibleMs: nil,
                      composition: webViewComposition(endingVisit: false)).attributes()
    }

    private func record(viewName: String, instanceId: String, timeVisibleMs: Double?,
                        composition: NRViewComposition) -> MobileViewRecord {
        MobileViewRecord(viewName: viewName,
                         viewClass: viewClass ?? viewName,
                         instanceId: instanceId,
                         framework: .swiftUI,
                         referrer: .explicit(name: referrerName,
                                             instanceId: referrerInstanceId),
                         load: loadOutcome,
                         timeVisibleMs: timeVisibleMs,
                         composition: composition,
                         custom: customAttributes)
    }

    /// Ends the open visit at `endTime` and emits its event, however brief (TabView switches produce
    /// pairs milliseconds apart). Called by onDisappear (view gone) and the background bridge (app
    /// gone, view still on screen). A no-op with no open visit, so a background close followed by
    /// onDisappear reports once.
    ///
    /// `.background` leaves current/previous view unchanged instead of uncovering what lay beneath, so
    /// which view hears the notification first cannot change what background events and crashes carry.
    /// Returns whether a visit was open to close.
    @discardableResult
    private func closeVisit(at endTime: Double, departure: NRMAViewDeparture = .unknown) -> Bool {
        guard let viewName = viewName else { return false }
        guard NRMobileViewGate.shouldRecord(viewName: viewName) else { return false }

        guard let appeared = appearTime, let id = instanceId else { return false }

        let timeVisibleMs = NRMAViewContext.millisecondsBetween(appeared, and: endTime)
        record(viewName: viewName, instanceId: id, timeVisibleMs: timeVisibleMs,
               composition: webViewComposition(endingVisit: true)).emit()

        // Uncovers the view beneath: popping back in a NavigationStack does not re-fire its onAppear.
        // Must precede clearing `instanceId`, the visible stack's key.
        NRMAViewContext.shared.viewDidDisappearNamed(viewName, instanceId: id, departure: departure)

        // Clearing appearTime marks the visit closed.
        appearTime = nil
        instanceId = nil
        loadOutcome = nil
        return true
    }

    /// Opens a new visit for a view still on screen after foregrounding; SwiftUI does not re-fire
    /// onAppear. Load is `notRebuilt`; the referrer is the one from the original appearance.
    private func reopenVisit(at startTime: Double) {
        guard let viewName = viewName else { return }
        guard NRMobileViewGate.shouldRecord(viewName: viewName) else { return }
        // Only reopen what backgrounding closed.
        guard closedByBackground, appearTime == nil, instanceId == nil else { return }
        closedByBackground = false

        let id = UUID().uuidString
        appearTime  = startTime
        instanceId  = id
        loadOutcome = .unavailable(.notRebuilt)
        beginWebViewTracking()

        NRMAViewContext.shared.transition(
            toView: viewName,
            instanceId: id,
            appearTime: startTime,
            loadStartTime: nil,
            platform: NRViewFramework.swiftUI.rawValue,
            openVisitEvent: { openVisitEvent() })
    }

    /// Starts sampling the whole host for web views (including representables) once both the visit and
    /// the host exist; whichever arrives second triggers it. Modifiers sharing a host see the same web views.
    private func beginWebViewTracking() {
#if !os(watchOS)
        guard let controller = host.controller, !host.tracksWebViews else { return }
        host.tracksWebViews = true
        NRMAWebViewPresence.beginVisit(for: controller)
#endif
    }

    /// What this visit has shown so far, or in total when `endingVisit`. A host never found reports a
    /// native top-level screen. isTopLevelView does not keep an embedded host out of the view context
    /// as it does for UIKit: a named modifier opens its visit before its host is usually found.
    private func webViewComposition(endingVisit: Bool) -> NRViewComposition {
#if os(watchOS)
        return NRViewComposition(containsWebView: false, isFullScreenWebView: false, isTopLevelView: true)
#else
        var presence: NRMAWebViewPresence?
        if host.tracksWebViews {
            presence = endingVisit ? NRMAWebViewPresence.endVisit(for: host.controller)
                                   : NRMAWebViewPresence.presenceSoFar(for: host.controller)
        }
        if endingVisit { host.tracksWebViews = false }
        return NRViewComposition(containsWebView: presence?.containsWebView ?? false,
                                 isFullScreenWebView: presence?.isFullScreenWebView ?? false,
                                 isTopLevelView: host.isTopLevel)
#endif
    }
}

#if !os(watchOS)
/// Weak, so the agent never keeps a screen alive; a class, so it survives SwiftUI re-creating the
/// modifier value.
private final class NRMobileViewHostRef {
    weak var controller: UIViewController?
    var isTopLevel = true
    /// A web view accumulator is attached to `controller`, so it is detached exactly once.
    var tracksWebViews = false
}
#endif

/// Delivers the modifier's hosting controller, which SwiftUI does not expose: a hidden zero-size view
/// behind the content walks the responder chain on reaching a window, as the host's push or
/// presentation starts. Identity on watchOS (no hosting controllers).
@available(iOS 13, tvOS 13, *)
private struct NRMobileViewHostBridge: SwiftUI.ViewModifier {

    let onHost: (AnyObject) -> Void

    func body(content: Content) -> some View {
#if os(watchOS)
        content
#else
        content.background(NRHostingControllerProbe(onHost: onHost))
#endif
    }
}

#if !os(watchOS)
@available(iOS 13, tvOS 13, *)
private struct NRHostingControllerProbe: UIViewRepresentable {
    let onHost: (AnyObject) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.onHost = onHost
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onHost = onHost
    }

    final class ProbeView: UIView {
        var onHost: ((AnyObject) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var responder: UIResponder? = self
            while let current = responder {
                if let controller = current as? UIViewController {
                    onHost?(controller)
                    return
                }
                responder = current.next
            }
        }
    }
}
#endif

/// Delivers app background/foreground to the modifier; a separate modifier because `#if` does not
/// compose inside a `some View` chain. Identity on watchOS, where a view's last visit of a session
/// goes unreported.
@available(iOS 13, tvOS 13, *)
private struct NRMobileViewBackgroundBridge: SwiftUI.ViewModifier {

    let onBackground: () -> Void
    let onForeground: () -> Void

    func body(content: Content) -> some View {
#if os(watchOS)
        content
#else
        content
            // Full backgrounding ends a visit; willResignActive (banners, Control Center, calls)
            // would split one visit into several.
            .onReceive(NotificationCenter.default.publisher(
                for: UIApplication.didEnterBackgroundNotification)) { _ in onBackground() }
            .onReceive(NotificationCenter.default.publisher(
                for: UIApplication.willEnterForegroundNotification)) { _ in onForeground() }
#endif
    }
}

/// Reports this view as a MobileView screen. Requires `NRFeatureFlag_AutomaticMobileViews`.
///
/// To not track a screen, do not attach this modifier. Where it is attached, automatic SwiftUI
/// collection does not also report the screen.
///
/// - Parameters:
///   - name: Defaults to the type the modifier is attached to when that is an app view
///     (`CheckoutScreen().NRMobileView()`); otherwise (typically inside `body`) to the screen its
///     hosting controller holds, as automatic SwiftUI collection would name it.
///   - attributes: Custom attributes added to the MobileView event. Reserved keys are dropped:
///     viewClass, viewName, viewInstanceId, previousView, previousViewInstanceId, uiFramework,
///     loadTimeMs, loadTimeUnavailableReason, timeVisibleMs, containsWebView, isFullScreenWebView,
///     isTopLevelView.
@available(iOS 13, tvOS 13, *)
public extension SwiftUI.View {
    func NRMobileView(name: String? = nil,
                      attributes: [String: Any]? = nil) -> some View {
#if os(watchOS)
        let resolved: String? = name ?? String(describing: type(of: self))
#else
        let resolved: String? = name ?? SwiftUIScreenResolver.modifierDefaultName(for: type(of: self))
#endif
        return modifier(NRMobileViewModifier(
            declaredName:      resolved,
            declaredClass:     resolved,
            customAttributes:  attributes
        ))
    }
}

#endif
