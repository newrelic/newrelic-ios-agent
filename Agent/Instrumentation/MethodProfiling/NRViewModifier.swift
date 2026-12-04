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

/// Feature-flag gate for the SwiftUI MobileView producers.
///
/// MobileView collection is opt-in via `NRFeatureFlag_AutomaticMobileViews`. The UIKit producer is
/// gated at swizzle-install time (see `-[NewRelicAgentInternal initialize]`) and the manual
/// `setCurrentView:` producer is gated at its API boundary (see
/// `+[NewRelic setCurrentView:viewClass:uiFramework:attributes:]`).
/// The SwiftUI modifiers below are compiled into the host app's view tree, so they must consult the
/// flag at emit time — otherwise merely attaching `.NRMobileView(...)` would send data even with the
/// feature disabled, which is the bug this gate closes. Keeping the decision here means the flag is a
/// true master switch for every SwiftUI entry point (`NRMobileView`, `NRMobileDestination`,
/// `NRMobileSheet`, `NRMobileFullScreenCover`, `NRMobilePopover`, `NRMobileNavigationLink`,
/// `NRMobileTabTracking`).
internal enum NRMobileViewGate {

    /// The master switch for SwiftUI MobileView collection.
    static var isFeatureEnabled: Bool {
        NRMAFlags.shouldEnableAutomaticMobileViews()
    }

    /// Whether a MobileView event should be recorded for this view: only when the feature flag is
    /// enabled and the view's name is not on the skip list (system hosts and containers, which are
    /// not screens).
    ///
    /// There is no per-view opt-out. `.NRMobileView(ignored: true)` used to be one, and it made the
    /// modifier mean two opposite things at the same call site -- an attached modifier that reports
    /// nothing is indistinguishable from an absent one in the data, and the way to not track a
    /// screen is to not attach the modifier to it.
    static func shouldRecord(viewName: String) -> Bool {
        guard isFeatureEnabled else { return false }
        if NRMA_ShouldSkipViewName(viewName) { return false }
        return true
    }
}

/// NRMobileViewModifier emits one MobileView custom event per visit, on disappear.
/// Tracks loadTimeMs (onAppear - modifier init), timeVisibleMs (disappear - appear), and
/// viewInstanceId per appearance, matching the UIKit NRMAMobileViewTracker schema.
///
/// onAppear does the bookkeeping -- it makes the view current in the shared context, measures the
/// construction interval and captures the referrer -- and holds those facts in @State until
/// onDisappear, which is the only site that emits. A visit is not describable before it ends:
/// timeVisibleMs is only knowable then.
@available(iOS 13, tvOS 13, *)
internal struct NRMobileViewModifier: SwiftUI.ViewModifier {

    /// The caller's name, or the modifier's own type name where that names a screen. `nil` when the
    /// modifier was applied inside `body` with no `name:` -- see `SwiftUIScreenResolver.modifierDefaultName`
    /// -- in which case the screen is named after its hosting controller once that is found.
    let declaredName: String?
    let declaredClass: String?
    let customAttributes: [String: Any]?

    /// The host-derived identity, for a modifier with no declared name.
    @State private var hostName: String?
    @State private var hostClass: String?
    /// An appearance that could not open a visit yet because no name was known. The host is found a
    /// few milliseconds after onAppear; the visit is opened then, but timed from here.
    @State private var pendingAppearTime: Double?

    private var viewName: String? { declaredName ?? hostName }
    private var viewClass: String? { declaredClass ?? hostClass }

    /// Monotonic seconds, from `NRMAViewContext.monotonicNow()`. Never `Date` — see that method for
    /// why a wall-clock step surfaces here as a fabricated 0 ms rather than as an obvious error.
    @State private var appearTime: Double?
    @State private var instanceId: String?
    /// True once this identity has been through an appear/disappear cycle. Not reported -- it is
    /// how the load outcome tells "SwiftUI preserved this view" from "this view was rebuilt".
    @State private var hasAppearedBefore: Bool = false

    /// The construction outcome measured at onAppear, held until the event is emitted.
    @State private var loadOutcome: NRViewLoadOutcome?
    /// The referrer as of this appearance. Captured at onAppear because by onDisappear the shared
    /// context has moved on -- its "previous view" is then this screen itself.
    @State private var referrerName: String?
    @State private var referrerInstanceId: String?

#if !os(watchOS)
    /// The hosting controller, once found, for the visit's web view and top-level attributes.
    @State private var host = NRMobileViewHostRef()
#endif

    // Approximation of "load time": modifier creation → onAppear.
    //
    // The approximation breaks for any view SwiftUI *constructs* long before it *shows*. TabView is
    // the clearest case: it builds every tab's content struct up front to resolve the tab items, so a
    // tab the user selects five minutes later reports a five-minute load. Container views that
    // build their children eagerly behave the same way. `hasAppearedBefore` (below) keeps a view
    // SwiftUI preserved from reporting a load at all.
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
                // A visit that never opened (its host was never found) has nothing to report.
                pendingAppearTime = nil
                closeVisit(at: NRMAViewContext.monotonicNow())

                // Marks this identity as one SwiftUI preserved: the next onAppear on this same @State
                // is a re-appearance with nothing rebuilt, so it reports no construction start.
                hasAppearedBefore = true
                // The referrer outlives a visit closed at backgrounding, because the re-opened visit
                // was reached from the same place. It does not outlive a real disappearance.
                referrerName = nil
                referrerInstanceId = nil
            }
            .modifier(NRMobileViewBackgroundBridge(
                onBackground: { closeVisit(at: NRMAViewContext.monotonicNow(), departure: .background) },
                onForeground: { reopenVisit(at: NRMAViewContext.monotonicNow()) }))
    }

    /// The hosting controller this view is shown in, reported when the view reaches a window.
    ///
    /// Two jobs. The host is claimed, so automatic SwiftUI collection does not report the same screen
    /// a second time. And a modifier with no name of its own is named after the screen the host holds,
    /// then opens the visit its appearance had to leave pending.
    private func hostFound(_ host: AnyObject) {
#if !os(watchOS)
        guard let host = host as? UIViewController else { return }
        SwiftUIScreenResolver.claimForModifier(host)

        // Placed now, while the host is in the hierarchy -- by onDisappear a popped host has no parent.
        self.host.controller = host
        self.host.isTopLevel = NRMA_IsTopLevelController(host)
        if appearTime != nil { beginWebViewTracking() }

        guard declaredName == nil else { return }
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
#endif
    }

    /// Opens a visit that appeared at `now`. From onAppear, or from `hostFound` for a visit that had
    /// to wait for its name -- the foreground path goes through `reopenVisit(at:)`, which has no
    /// construction to time and no referrer to look up.
    private func openVisit(at now: Double) {
        guard let viewName = viewName else { return }
        // Master switch: emit (and touch the shared view context) only when the
        // AutomaticMobileViews feature flag is enabled and this view is trackable.
        guard NRMobileViewGate.shouldRecord(viewName: viewName) else { return }

        let id = UUID().uuidString
        appearTime = now
        instanceId = id

        // Construction start: modifier init → onAppear, and only on a genuine first
        // construction.
        //
        // `hasAppearedBefore` lives in @State, so it is `true` here precisely when SwiftUI
        // preserved this view's identity — which means the view was *not* rebuilt and has no
        // construction to time. (Had it been rebuilt, @State would have reset and this would
        // read `false`.)
        var loadStart: NSNumber?
        var unavailableReason: String?
        var loadTimeMs: Double = 0

        if hasAppearedBefore {
            unavailableReason = "notRebuilt"
        } else {
            loadStart  = NSNumber(value: modifierCreatedAt)
            loadTimeMs = NRMAViewContext.millisecondsBetween(modifierCreatedAt, and: now)
        }
        let loadIsMeasurable = (loadStart != nil)

        // Make this view current in the shared context so it becomes the referrer for the
        // next view and for breadcrumbs recorded while it is visible. The load start rides
        // along because it is the origin both timeToInitialDisplay and every
        // markViewTiming: on this screen are measured from.
        NRMAViewContext.sharedInstance().transition(
            toView: viewName,
            instanceId: id,
            appearTime: now,
            loadStartTime: loadStart,
            platform: "SwiftUI")

        // The load outcome is a single value rather than two independent attributes, so
        // loadTimeMs and loadTimeUnavailableReason cannot both be written or both be missed. An
        // absent loadTimeMs is recorded with its reason, so it is diagnosable in NRDB rather
        // than looking like the attribute was never implemented.
        //
        // Held rather than emitted: it rides on the single event this visit produces when
        // the view goes away.
        loadOutcome = loadIsMeasurable
            ? .measured(loadTimeMs)
            : .unavailable(unavailableReason.flatMap { NRViewLoadOutcome.Reason(rawValue: $0) }
                           ?? .noConstructionObserved)

        // The referrer for *this* appearance, read straight after the transition above made
        // this view current. Read at emit time it would name whatever replaced this screen.
        let referrer = NRMAViewContext.sharedInstance().previousViewAttributes()
        referrerName       = referrer["previousView"] as? String
        referrerInstanceId = referrer["previousViewInstanceId"] as? String

        // The out-of-the-box baseline, so MobileViewTiming dashboards populate with no
        // customer instrumentation and customer marks such as timeToFullDisplay share its
        // origin. Derived from the load start and appear time the transition above recorded,
        // not from a number passed in here, so the baseline and those marks cannot end up
        // measured from different instants. No-ops on its own when no construction start was
        // vouched for, which is the same condition that withheld loadTimeMs.
        NRMAViewTiming.sharedInstance().recordInitialDisplayForCurrentView()

        beginWebViewTracking()
        noteOpenVisit()
    }

    /// Hands the shared context the event this visit would send if it ended now, so a crash before it
    /// ends still reports it. Web content seen so far: a web view added later is not reflected.
    private func noteOpenVisit() {
        guard let viewName = viewName, let appeared = appearTime, let id = instanceId else { return }
        let attributes = MobileViewRecord(viewName: viewName,
                                          viewClass: viewClass ?? viewName,
                                          instanceId: id,
                                          framework: .swiftUI,
                                          referrer: .explicit(name: referrerName,
                                                              instanceId: referrerInstanceId),
                                          load: loadOutcome,
                                          timeVisibleMs: nil,
                                          composition: webViewsSoFar(),
                                          custom: customAttributes).attributes()
        NRMAViewContext.sharedInstance().noteOpenVisit(id, appearTime: appeared, eventAttributes: attributes)
    }

    /// Ends the current visit and records its one event.
    ///
    /// Two callers, and the difference between them is why this is a method rather than the body of
    /// `onDisappear`. `onDisappear` means "this view is gone"; the background bridge means "the app
    /// is gone, with this view still on screen". The visit ended either way, and ended at `endTime`.
    ///
    /// A no-op when there is no open visit: the view never appeared, or a background flush already
    /// closed this one and no foreground has re-opened it. That is what keeps a background followed
    /// by a real `onDisappear` from reporting the same visit twice.
    ///
    /// `departure` is `.background` from the background bridge: the context then leaves current and
    /// previous view as they are instead of uncovering whatever this view sat on, so which SwiftUI view
    /// hears the notification first cannot change what background events and a crash are decorated with.
    private func closeVisit(at endTime: Double, departure: NRMAViewDeparture = .unknown) {
        guard let viewName = viewName else { return }
        // Master switch: honor the AutomaticMobileViews feature flag here too, so a view
        // never emits an event while the feature is disabled.
        guard NRMobileViewGate.shouldRecord(viewName: viewName) else { return }

        guard let appeared = appearTime, let id = instanceId else { return }

        // timeVisibleMs: the appearance that opened this visit → whatever ended it.
        let timeVisibleMs = NRMAViewContext.millisecondsBetween(appeared, and: endTime)

        // The whole visit, in one event: identity and referrer from the appearance, loadTimeMs
        // measured then, timeVisibleMs measured now.
        //
        // Emitted however brief the visible lifetime was. SwiftUI delivers an
        // appear/disappear pair milliseconds apart on every TabView switch; those pairs are
        // reported like any other rather than being suppressed or labelled by the agent.
        MobileViewRecord(viewName: viewName,
                         viewClass: viewClass ?? viewName,
                         instanceId: id,
                         framework: .swiftUI,
                         referrer: .explicit(name: referrerName,
                                             instanceId: referrerInstanceId),
                         load: loadOutcome,
                         timeVisibleMs: timeVisibleMs,
                         composition: endWebViewTracking(),
                         custom: customAttributes).emit()

        // Tell the shared context this instance is gone, so whatever this view was covering
        // becomes current again -- popping a NavigationStack back to a view does not re-fire its
        // onAppear, so nothing else would. Called before `instanceId` is cleared, since that is
        // the key the visible stack is keyed by.
        NRMAViewContext.sharedInstance().viewDidDisappearNamed(viewName, instanceId: id, departure: departure)

        // Clearing the appear time is what marks the visit closed, so a later onDisappear for
        // a view already flushed at background finds nothing to report.
        appearTime = nil
        instanceId = nil
        loadOutcome = nil
    }

    /// Starts a new visit for a view that is still on screen after the app came back.
    ///
    /// SwiftUI does not re-fire `onAppear` on foregrounding -- from its point of view the view never
    /// went anywhere -- so without this the time the user spends here after returning belongs to no
    /// visit, and the shared context's visible stack keeps a hole where this view still is.
    ///
    /// Nothing was rebuilt, so there is no construction to time: `notRebuilt`, the same outcome a
    /// preserved identity reports. The referrer is the one captured when the view really appeared.
    private func reopenVisit(at startTime: Double) {
        guard let viewName = viewName else { return }
        guard NRMobileViewGate.shouldRecord(viewName: viewName) else { return }
        // Only re-open what backgrounding closed. A view that was already gone must stay gone.
        guard appearTime == nil, instanceId == nil else { return }

        let id = UUID().uuidString
        appearTime  = startTime
        instanceId  = id
        loadOutcome = .unavailable(.notRebuilt)
        beginWebViewTracking()

        NRMAViewContext.sharedInstance().transition(
            toView: viewName,
            instanceId: id,
            appearTime: startTime,
            loadStartTime: nil,
            platform: "SwiftUI")
        noteOpenVisit()
    }

    /// Starts sampling the host's view tree for this visit, once both the visit and the host exist --
    /// whichever arrives second calls this to effect.
    ///
    /// Samples the whole host, so two `.NRMobileView` modifiers in one host see the same web views. A
    /// representable wrapping a WKWebView is found the same way a UIKit subview is.
    private func beginWebViewTracking() {
#if !os(watchOS)
        guard let controller = host.controller, !host.tracksWebViews else { return }
        host.tracksWebViews = true
        NRMAWebViewPresence.beginVisit(for: controller)
#endif
    }

    /// What this visit showed. A host never found reports a native, top-level screen: nothing else was
    /// observed, and a modifier is most often on a navigated-to screen.
    ///
    /// isTopLevelView is reported but does not keep an embedded host out of the shared view context, as
    /// it does for UIKit: a modifier with a declared name opens its visit at onAppear, usually before
    /// its host has been found.
    /// What this visit has shown so far, without ending it.
    private func webViewsSoFar() -> NRViewComposition {
#if os(watchOS)
        return NRViewComposition(containsWebView: false, isFullScreenWebView: false, isTopLevelView: true)
#else
        let presence = host.tracksWebViews ? NRMAWebViewPresence.presenceSoFar(for: host.controller) : nil
        return NRViewComposition(containsWebView: presence?.containsWebView ?? false,
                                 isFullScreenWebView: presence?.isFullScreenWebView ?? false,
                                 isTopLevelView: host.isTopLevel)
#endif
    }

    private func endWebViewTracking() -> NRViewComposition {
#if os(watchOS)
        return NRViewComposition(containsWebView: false, isFullScreenWebView: false, isTopLevelView: true)
#else
        let presence = host.tracksWebViews ? NRMAWebViewPresence.endVisit(for: host.controller) : nil
        host.tracksWebViews = false
        return NRViewComposition(containsWebView: presence?.containsWebView ?? false,
                                 isFullScreenWebView: presence?.isFullScreenWebView ?? false,
                                 isTopLevelView: host.isTopLevel)
#endif
    }
}

#if !os(watchOS)
/// The modifier's hosting controller, held weakly so the agent never keeps a screen alive. A class so
/// the reference survives SwiftUI re-creating the modifier value.
private final class NRMobileViewHostRef {
    weak var controller: UIViewController?
    var isTopLevel = true
    /// This visit attached a web view accumulator to `controller`, so it is detached exactly once.
    var tracksWebViews = false
}
#endif

/// Delivers the hosting controller a MobileView modifier's content is shown in.
///
/// SwiftUI gives a modifier no handle on its host, so a zero-size, hidden UIKit view is placed behind
/// the content and walks the responder chain once it reaches a window -- which happens as the host's
/// push or presentation *starts*, well before the host's own `viewDidAppear:`. On watchOS this is the
/// identity modifier: there are no hosting controllers to claim.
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

/// Delivers app background / foreground to the MobileView modifier.
///
/// A separate modifier rather than two `onReceive` calls inline, because the notifications only exist
/// off watchOS and `#if` inside a `some View` chain does not compose cleanly. On watchOS this is the
/// identity modifier: nothing observes backgrounding, so a watchOS SwiftUI view's last visit of a
/// session still goes unreported.
@available(iOS 13, tvOS 13, *)
private struct NRMobileViewBackgroundBridge: SwiftUI.ViewModifier {

    let onBackground: () -> Void
    let onForeground: () -> Void

    func body(content: Content) -> some View {
#if os(watchOS)
        content
#else
        content
            // didEnterBackground, not willResignActive: the app being *fully* backgrounded is what
            // ends a visit. Resigning active covers interruptions the user comes straight back from
            // -- a notification banner, Control Center, an incoming call -- and treating those as
            // the end of a visit would split one screen view into several.
            .onReceive(NotificationCenter.default.publisher(
                for: UIApplication.didEnterBackgroundNotification)) { _ in onBackground() }
            .onReceive(NotificationCenter.default.publisher(
                for: UIApplication.willEnterForegroundNotification)) { _ in onForeground() }
#endif
    }
}

/// Attach this modifier to SwiftUI views to emit MobileView events.
/// Enable via NRFeatureFlag_AutomaticMobileViews.
///
/// - Parameters:
///   - name: Display name for the view. Defaults to the type the modifier is attached to when that
///     is one of the app's views (`CheckoutScreen().NRMobileView()`), and otherwise -- typically
///     inside `body`, where that type is SwiftUI's modifier chain -- to the screen its hosting
///     controller holds, the name automatic SwiftUI collection would give it.
///   - attributes: Optional custom attributes merged into the MobileView event emitted
///     for this view. Reserved keys (viewClass, viewName, viewInstanceId, previousView,
///     previousViewInstanceId, uiFramework, loadTimeMs, loadTimeUnavailableReason, timeVisibleMs) are
///     dropped.
///
/// To not track a screen, do not attach this modifier to it. There is no `ignored` parameter: an
/// attached modifier that reports nothing looks exactly like an absent one in the data, so it was a
/// way to write instrumentation that appeared to work and did not.
@available(iOS 13, tvOS 13, *)
public extension SwiftUI.View {
    func NRMobileView(name: String? = nil,
                      attributes: [String: Any]? = nil) -> some View {
        // Inside `body`, `self` is the modifier chain the body built, and its type named the screen
        // "ModifiedContent<ModifiedContent<…ScrollView<…" -- a ~1.5 KB viewName. Only an app type is
        // taken as the name; otherwise the modifier is named after its host once it is on screen.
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
//
//    // NavigationStack / NavigationLink + navigationDestination(for:)
//    @available(iOS 16.0, tvOS 16.0, watchOS 9.0, *)
//    func NRMobileDestination<D: Hashable, C: View>(
//        for data: D.Type,
//        name: @escaping (D) -> String = { String(describing: $0) },
//        @ViewBuilder destination: @escaping (D) -> C
//    ) -> some View {
//        return navigationDestination(for: D.self) { value in
//            destination(value).NRMobileView(name: name(value))
//        }
//        
//    }
//    
//    // sheet(isPresented:)
//    func NRMobileSheet<C: View>(
//        isPresented: Binding<Bool>,
//        name: String,
//        onDismiss: (() -> Void)? = nil,
//        @ViewBuilder content: @escaping () -> C
//    ) -> some View {
//        sheet(isPresented: isPresented, onDismiss: onDismiss) {
//            content().NRMobileView(name: name)
//        }
//    }
//    
//    // sheet(item:)
//    func NRMobileSheet<Item: Identifiable, C: View>(
//        item: Binding<Item?>,
//        name: @escaping (Item) -> String = { String(describing: $0) },
//        onDismiss: (() -> Void)? = nil,
//        @ViewBuilder content: @escaping (Item) -> C
//    ) -> some View {
//        sheet(item: item, onDismiss: onDismiss) { value in
//            content(value).NRMobileView(name: name(value))
//        }
//    }
//    
//    // Same shape for .fullScreenCover and .popover
//    func NRMobileFullScreenCover<C: View>(
//        isPresented: Binding<Bool>, name: String,
//        onDismiss: (() -> Void)? = nil,
//        @ViewBuilder content: @escaping () -> C
//    ) -> some View {
//        fullScreenCover(isPresented: isPresented, onDismiss: onDismiss) {
//            content().NRMobileView(name: name)
//        }
//    }
//    #if os(iOS) || targetEnvironment(macCatalyst)
//    func NRMobilePopover<C: View>(
//        isPresented: Binding<Bool>, name: String,
//        attachmentAnchor: PopoverAttachmentAnchor = .rect(.bounds),
//        arrowEdge: Edge = .top,
//        @ViewBuilder content: @escaping () -> C
//    ) -> some View {
//        popover(isPresented: isPresented, attachmentAnchor: attachmentAnchor) {
//            content().NRMobileView(name: name)
//        }
//    }
//    #endif
//}
//
//// NavigationLink helper (value-less destination form).
//// Uses the pre-iOS 16 NavigationLink(destination:label:) initializer so the
//// wrapper is usable anywhere NavigationLink is, not just in iOS 16 stacks.
//@available(iOS 13, tvOS 13, *)
//public struct NRMobileNavigationLink<Label: View, Destination: View>: View {
//    let name: String
//    @ViewBuilder let destination: () -> Destination
//    @ViewBuilder let label: () -> Label
//
//    public init(
//        name: String,
//        @ViewBuilder destination: @escaping () -> Destination,
//        @ViewBuilder label: @escaping () -> Label
//    ) {
//        self.name = name
//        self.destination = destination
//        self.label = label
//    }
//
//    public var body: some View {
//        NavigationLink(destination: destination().NRMobileView(name: name)) {
//            label()
//        }
//    }
//}
//
//// TabView tracking
//@available(iOS 15, tvOS 15, *)
//public extension SwiftUI.View {
//    func NRMobileTabTracking<Tag: Hashable>(
//        selection: Binding<Tag>,
//        name: @escaping (Tag) -> String = { String(describing: $0) }
//    ) -> some View {
//        modifier(NRMobileTabTrackingModifier(selection: selection, name: name))
//    }
//}
//
//@available(iOS 15, tvOS 15, *)
//private struct NRMobileTabTrackingModifier<Tag: Hashable>: ViewModifier {
//    @Binding var selection: Tag
//    let name: (Tag) -> String
//
//    /// The tab currently reported as selected. Needed to close it out when the selection moves on --
//    /// without it a tab has an appear event and never a disappear, so its time on screen is
//    /// unknowable.
//    @State private var openTabName: String?
//    @State private var openTabInstance: String?
//    /// Monotonic seconds, from `NRMAViewContext.monotonicNow()`.
//    @State private var openTabSince: Double?
//    /// The tab that was open before this one -- the referrer, captured when the switch happened
//    /// because the single event is emitted later, once this tab is closed out.
//    @State private var openTabReferrer: String?
//
//
//    func body(content: Content) -> some View {
//        content
//            .task(id: selection) {
//                // Master switch: don't track tab switches while AutomaticMobileViews is disabled.
//                guard NRMobileViewGate.isFeatureEnabled else { return }
//
//                // Reported as soon as the selection changes. There is no settling delay: flicking
//                // through tabs to reach a distant one records every tab passed through, because the
//                // agent no longer decides which selections were "real" on the customer's behalf.
//                let now = NRMAViewContext.monotonicNow()
//                let id = UUID().uuidString
//                let viewName = name(selection)
//
//                // Make the tab current *before* closing the previous one: the new tab then lands on
//                // top of the visible stack, so the outgoing tab is buried by the time it is removed
//                // and cannot uncover a phantom re-appearance. The referrer is the tab just left,
//                // carried on that tab's own event rather than read from the context at emit time.
//                // loadStartTime is nil: selecting a tab constructs nothing, so there is no
//                // construction start to time. That withholds the timeToInitialDisplay baseline for
//                // tab switches and makes marks on a tab measure from the appear instant.
//                NRMAViewContext.sharedInstance().transition(
//                    toView: viewName,
//                    instanceId: id,
//                    appearTime: now,
//                    loadStartTime: nil,
//                    platform: "SwiftUI")
//
//                let outgoingTab = openTabName
//                closeOpenTab(at: now)
//
//                openTabName     = viewName
//                openTabInstance = id
//                openTabSince    = now
//                openTabReferrer = outgoingTab
//            }
//            // The whole TabView going away must still close the tab that was open, or the last tab of
//            // every session silently loses its timeVisibleMs.
//            .onDisappear {
//                guard NRMobileViewGate.isFeatureEnabled else { return }
//                closeOpenTab(at: NRMAViewContext.monotonicNow())
//                openTabName     = nil
//                openTabInstance = nil
//                openTabSince    = nil
//                openTabReferrer = nil
//            }
//    }
//
//    /// Emits the event for whichever tab is currently open.
//    private func closeOpenTab(at when: Double) {
//        guard let priorName = openTabName,
//              let priorId = openTabInstance,
//              let priorSince = openTabSince else { return }
//
//        let timeVisibleMs = NRMAViewContext.millisecondsBetween(priorSince, and: when)
//
//        // No loadTimeMs: selecting a tab constructs nothing measurable, so the pair is omitted
//        // rather than zeroed and the reason is recorded instead.
//        MobileViewRecord(viewName: priorName,
//                         viewClass: String(describing: Tag.self),
//                         instanceId: priorId,
//                         platform: .swiftUI,
//                         referrer: .explicit(name: openTabReferrer, instanceId: nil),
//                         load: .unavailable(.noConstructionObserved),
//                         timeVisibleMs: timeVisibleMs,
//                         navigationKind: "tab").emit()
//
//        NRMAViewContext.sharedInstance().viewDidDisappearNamed(priorName, instanceId: priorId)
//    }
//}
//
#endif
