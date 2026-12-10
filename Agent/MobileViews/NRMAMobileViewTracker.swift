//
//  NRMAMobileViewTracker.swift
//  NewRelicAgent
//
//  MobileViews: automatic UIViewController lifecycle tracking. Feeds MobileViewRecord, which owns the
//  MobileView schema, and NRMAViewContext, the shared referrer. Objective-C reaches this through
//  NRMAMobileViews.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

@_implementationOnly import NewRelicPrivate
import Foundation

#if !os(watchOS)
import UIKit
import ObjectiveC
#endif

/**
 * Swizzles UIViewController lifecycle methods to record MobileView events automatically.
 *
 * Attributes on each event:
 *   viewClass           (String) — demangled, module-qualified, e.g. "MyApp.ProductViewController"
 *   viewName            (String) — simple name, e.g. "ProductViewController"; customisable (below)
 *   viewInstanceId      (String) — UUID for this one visible lifetime
 *   loadTimeMs          (Double) — viewDidLoad → viewDidAppear
 *   timeVisibleMs       (Double) — viewDidAppear → viewDidDisappear
 *   containsWebView     (Bool)   — a visible WKWebView was in the view tree at some point in the visit
 *   isFullScreenWebView (Bool)   — one covered ≥ 80% of the content area (NRMAWebViewPresence);
 *                                  implies containsWebView
 *   isTopLevelView      (Bool)   — not embedded in another tracked screen (`isTopLevelController(_:)`)
 *
 * The booleans are always written, so `WHERE containsWebView IS false` matches every native screen.
 * Manual (setCurrentView:) events never carry them: the agent cannot see those screens.
 *
 * ─── Customising viewName ────────────────────────────────────────────────────
 *
 * Implement nrMobileViewName on any UIViewController subclass; no protocol or import needed. A nil or
 * empty return falls back to the demangled class name: the hook renames a view, it cannot suppress
 * one. Whether views are collected is decided only by NRFeatureFlag_AutomaticMobileViews.
 *
 *   Objective-C:  - (nullable NSString *)nrMobileViewName { return @"Product Detail"; }
 *   Swift (no `override`, there is no base implementation):
 *                 @objc func nrMobileViewName() -> String? { "Product Detail" }
 *
 * ─── Custom attributes ───────────────────────────────────────────────────────
 *
 * Implement nrMobileViewAttributes to add attributes to every event for the view. Reserved keys
 * (viewClass, viewName, viewInstanceId, previousView, previousViewInstanceId, uiFramework,
 * loadTimeMs, loadTimeUnavailableReason, timeVisibleMs, containsWebView, isFullScreenWebView,
 * isTopLevelView) are dropped.
 *
 *   Objective-C:  - (nullable NSDictionary<NSString *, id> *)nrMobileViewAttributes {
 *                     return @{ @"productId": @42, @"section": @"detail" };
 *                 }
 *   Swift:        @objc func nrMobileViewAttributes() -> [String: Any]? {
 *                     ["productId": 42, "section": "detail"]
 *                 }
 */
internal final class NRMAMobileViewTracker {

    static let shared = NRMAMobileViewTracker()

    private init() {}

    // MARK: - Excluded classes

    /// Canonical list of system host/container class-name prefixes that are never a screen.
    static let excludedViewClassPrefixes: [String] = [
        "_UISceneHostingViewController",
        "UISystemKeyboardDockController",
        "UIInputWindowController",
        "UITrackingElementWindowController",
        "UIKitTabBarController",
        // A container: its tabs' own appear/disappear report a switch. Tracked, it became the incoming
        // tab's previousView instead of the tab left behind. App subclasses have their own class names.
        "UITabBarController",
        "TabHostingController",
        "UIHostingController",
        "UINavigationController",
        "NavigationStackHostingController",
        "StyleContextSplitViewNavigationController",
        "PresentationHostingController",
        "UICompatibilityInputViewController",
        "UIPredictionViewController",
        "UISystemInputAssistantViewController",
        "UIKitNavigationController",
        "_UICursorAccessoryViewController",
        // Interrupts a screen; reported, a confirmation alert became a visit and the next screen's referrer.
        "UIAlertController",
        "NotifyingMulticolumnSplitViewController",
        "_UIContextMenu",
        // Screen Time controllers WebKit attaches inside every WKWebView. Reported, each became a
        // parentless visit and the previousView of the next screen.
        "STWebpageController",
        "STWebRemoteViewController",
    ]

    /// True when `viewName` (or a class name) is one the agent never reports.
    static func shouldSkipViewName(_ viewName: String) -> Bool {
        excludedViewClassPrefixes.contains { viewName.hasPrefix($0) }
    }

    private static func shouldSkipClass(_ cls: AnyClass) -> Bool {
        shouldSkipViewName(NSStringFromClass(cls))
    }

    // MARK: - Swift name demangling

    /// Strips the outermost module prefix: up to the first '.' outside angle brackets, so a '.' in
    /// generic parameters is not taken for it.
    ///
    ///   "MyApp.ProductViewController"            → "ProductViewController"
    ///   "SwiftUI.UIHostingController<MyApp.Foo>" → "UIHostingController<MyApp.Foo>"
    ///   "UIViewController"                       → "UIViewController"
    static func stripOuterModule(_ name: String) -> String {
        var depth = 0
        for (offset, character) in name.utf16.enumerated() {
            switch character {
            case 0x3C: depth += 1                                   // "<"
            case 0x3E: if depth > 0 { depth -= 1 }                  // ">"
            case 0x2E where depth == 0:                             // "."
                return String(name.utf16.dropFirst(offset + 1)) ?? name
            default: break
            }
        }
        return name
    }

    private typealias SwiftDemangle = @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?,
                                                       UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?

    private static let swiftDemangle: SwiftDemangle? = {
        // RTLD_DEFAULT
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil }
        return unsafeBitCast(symbol, to: SwiftDemangle.self)
    }()

    /// `cls`'s demangled name: module-qualified when `fullName` (viewClass), else module-stripped
    /// (viewName). Handles mangled Swift names (`_Tt…`, via swift_demangle), names newer runtimes
    /// already return demangled ("MyApp.Foo"), and plain ObjC names (unchanged).
    static func demangledName(of cls: AnyClass, fullName: Bool) -> String {
        let rawName = NSStringFromClass(cls)
        var qualified = rawName

        if rawName.hasPrefix("_Tt"), let demangle = swiftDemangle {
            rawName.withCString { cString in
                if let buffer = demangle(cString, strlen(cString), nil, nil, 0) {
                    qualified = String(cString: buffer)
                    free(buffer)
                }
            }
        }

        return fullName ? qualified : stripOuterModule(qualified)
    }

#if !os(watchOS)

    // MARK: - Per-visit state

    /// What the tracker knows about one controller, held as an associated object on it.
    private final class VisitState {
        /// viewDidLoad time, where loadTimeMs starts. Cleared when the visit closes: a screen the user
        /// returns to was not rebuilt and has nothing to time.
        var loadTimestamp: CFAbsoluteTime?
        /// Non-nil exactly while a visit is open.
        var appearTimestamp: CFAbsoluteTime?
        /// Fresh UUID for each visible lifetime.
        var instanceId: String?
        /// previousView / previousViewInstanceId as of this appearance; see
        /// `NRMAViewContext.previousViewAttributes()` for why it is captured then.
        var referrer: [String: Any]?
        /// Cached so the event names the screen as it appeared, and the resolver's mirror walk runs
        /// once per screen rather than per appearance.
        var swiftUIScreen: SwiftUIScreenIdentity?
        /// The resolver found no screen for this host once it had a parent or presenter, after which
        /// its answer cannot change; cached so viewDidAppear:, viewDidDisappear: and every top-level
        /// walk through this host skip the mirror walk.
        var notASwiftUIScreen = false
        /// Decided at viewDidAppear: and kept for the visit, across a background flush and re-open, so
        /// the event and the context bookkeeping agree.
        var isTopLevel: Bool?
        /// viewWillDisappear: seen during the open visit, viewDidDisappear: not yet.
        var disappearPending = false
    }

    private static let visitStateKey = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

    private static func visitState(of controller: UIViewController) -> VisitState? {
        objc_getAssociatedObject(controller, visitStateKey) as? VisitState
    }

    private static func ensureVisitState(of controller: UIViewController) -> VisitState {
        if let state = visitState(of: controller) { return state }
        let state = VisitState()
        objc_setAssociatedObject(controller, visitStateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return state
    }

    // MARK: - On-screen controllers

    // Controllers appeared and not yet disappeared, so backgrounding can enumerate open visits
    // (`flushOpenVisitsOnBackground()`). Weak, so the agent keeps no controller alive; in appear order,
    // because foregrounding re-pushes them onto the context's visible stack, which is meaningful only
    // bottom-up. Main-thread in practice, locked anyway; never locked while an event is recorded.
    private struct WeakController {
        weak var controller: UIViewController?
    }

    private static let onScreenLock = NRMAUnfairLock()
    private static var onScreen: [WeakController] = []

    private static func markOnScreen(_ controller: UIViewController) {
        onScreenLock.withLock {
            // A repeated appearance moves the controller to the top; deallocated entries are swept.
            onScreen.removeAll { $0.controller == nil || $0.controller === controller }
            onScreen.append(WeakController(controller: controller))
        }
    }

    private static func markOffScreen(_ controller: UIViewController) {
        onScreenLock.withLock {
            onScreen.removeAll { $0.controller == nil || $0.controller === controller }
        }
    }

    /// The on-screen controllers, oldest first, held strongly so none deallocates mid-loop.
    private static func onScreenControllers() -> [UIViewController] {
        onScreenLock.withLock { onScreen.compactMap { $0.controller } }
    }

    // MARK: - Helpers

    /// True when part of the view is visible: in a window, no hidden ancestor, overlapping the window.
    /// viewDidAppear: alone does not mean that: UIKit sends it to every child of an appearing parent,
    /// including a side-menu drawer parked off-screen, which would otherwise count as visible and
    /// become the next screen's referrer. Alpha is ignored: a screen fading in from 0 is being shown.
    static func isControllerViewOnScreen(_ controller: UIViewController) -> Bool {
        guard let view = controller.viewIfLoaded, let window = view.window else { return false }

        var node: UIView? = view
        while let current = node {
            if current.isHidden { return false }
            node = current.superview
        }

        let visible = view.convert(view.bounds, to: nil).intersection(window.bounds)
        return !visible.isNull && visible.width > 0 && visible.height > 0
    }

    /// The nrMobileViewName hook's non-empty result, else the demangled simple class name.
    private static func viewName(for controller: UIViewController) -> String {
        let selector = NSSelectorFromString("nrMobileViewName")
        if controller.responds(to: selector),
           let custom = controller.perform(selector)?.takeUnretainedValue() as? String,
           !custom.isEmpty {
            return custom
        }
        return demangledName(of: objcClass(of: controller), fullName: false)
    }

    /// The nrMobileViewAttributes hook's result, or nil.
    private static func customAttributes(for controller: UIViewController) -> [String: Any]? {
        let selector = NSSelectorFromString("nrMobileViewAttributes")
        guard controller.responds(to: selector) else { return nil }
        return controller.perform(selector)?.takeUnretainedValue() as? [String: Any]
    }

    // MARK: - Automatic SwiftUI screens

    /// The resolved screen for a SwiftUI host, or nil when it is not one: a decorative sub-host (such
    /// as a navigation title's), content unrecoverable from inside AnyView, or a view carrying
    /// .NRMobileView(...), which reports itself.
    private static func swiftUIScreen(for controller: UIViewController) -> SwiftUIScreenIdentity? {
        guard SwiftUIScreenResolver.isSwiftUIHost(controller) else { return nil }

        if let state = visitState(of: controller) {
            if let cached = state.swiftUIScreen { return cached }
            if state.notASwiftUIScreen { return nil }
        }

        let resolved = SwiftUIScreenResolver.automaticScreen(for: controller)
        if let resolved = resolved {
            ensureVisitState(of: controller).swiftUIScreen = resolved
        } else if controller.parent != nil || controller.presentingViewController != nil {
            // Unplaced (at viewDidLoad, or once popped) it is not navigation-participating yet, so
            // a miss then is not final.
            ensureVisitState(of: controller).notASwiftUIScreen = true
        }
        return resolved
    }

    /// The name a controller reports under, with its SwiftUI screen if any; nil for a system container
    /// or host, or an unvouched SwiftUI host. The one definition of "tracked", shared by viewDidAppear:
    /// and the top-level walk so a parent is judged by the rule its own appearance was.
    private static func trackedViewName(of controller: UIViewController)
        -> (viewName: String, swiftUIScreen: SwiftUIScreenIdentity?)? {
        // Resolved first: a vouched SwiftUI screen lifts the class-prefix exclusion on hosting controllers.
        let screen = swiftUIScreen(for: controller)

        if screen == nil && shouldSkipClass(objcClass(of: controller)) { return nil }

        let viewName = screen?.viewName ?? self.viewName(for: controller)
        if shouldSkipViewName(viewName) { return nil }
        return (viewName, screen)
    }

    /// Navigation, tab bar, split view and page controllers, subclasses included (nearly every app
    /// subclasses them), and SwiftUI's private equivalents (`SwiftUIScreenResolver.isNavigationContainer`).
    private static func isNavigationContainer(_ controller: UIViewController) -> Bool {
        controller is UISplitViewController
            || controller is UIPageViewController
            || SwiftUIScreenResolver.isNavigationContainer(controller)
    }

    /// isTopLevelView: false when `controller` is embedded in another tracked screen. Walks up to the
    /// first deciding ancestor: a navigation container means top level; a tracked controller means
    /// embedded via addChild(_:); anything else (a non-screen SwiftUI host, an excluded system host) is
    /// skipped. No parent, as for a modal root, is top level. Stopping at the first container keeps an
    /// app whose navigation sits inside its own root container (a drawer, custom chrome, a screen
    /// embedding a UITabBarController) from reading as entirely embedded.
    static func isTopLevelController(_ controller: UIViewController) -> Bool {
        var ancestor = controller.parent
        while let current = ancestor {
            if isNavigationContainer(current) { return true }
            if trackedViewName(of: current) != nil { return false }
            ancestor = current.parent
        }
        return true
    }

    /// `-[NSObject class]`, which a KVO subclass overrides to report the class it was made from.
    /// `type(of:)` would name the screen "NSKVONotifying_…" instead.
    private static func objcClass(of controller: UIViewController) -> AnyClass {
        (controller.perform(NSSelectorFromString("class"))?.takeUnretainedValue() as? AnyClass)
            ?? type(of: controller)
    }

    private static func visitIsTopLevel(_ controller: UIViewController) -> Bool {
        visitState(of: controller)?.isTopLevel ?? true
    }

    private static func uiFramework(for swiftUIScreen: SwiftUIScreenIdentity?) -> NRViewFramework {
        swiftUIScreen == nil ? .uiKit : .swiftUI
    }

    // MARK: - Lifecycle hooks

    private static func viewDidLoad(_ controller: UIViewController) {
        // SwiftUI hosts skip the exclusions (their class-derived name is a generic modifier stack):
        // their construction start is what makes loadTimeMs measurable, and whether one is a screen is
        // decided at appear, once it has a parent. A timestamp on a host that is not one is harmless.
        if !SwiftUIScreenResolver.isSwiftUIHost(controller) {
            if shouldSkipClass(objcClass(of: controller)) { return }
            if shouldSkipViewName(viewName(for: controller)) { return }
        }
        ensureVisitState(of: controller).loadTimestamp = NRMAViewContext.monotonicNow()
    }

    private static func viewDidAppear(_ controller: UIViewController) {
        if let state = visitState(of: controller), state.appearTimestamp != nil {
            // Abandoned interactive pop: viewWillDisappear:, then viewDidAppear: again, no
            // viewDidDisappear:. The visit goes on; reopening would strand it with no event, a stale
            // stack entry and persisted open visit, a second TTID, and an unbalanced web-view count.
            if state.disappearPending {
                state.disappearPending = false
                NRMAWebViewPresence.sample(controller)
                return
            }
            // Otherwise viewDidDisappear: was missed (an override not calling super): end the stale
            // visit here so this appearance opens a fresh one.
            closeVisit(controller, swiftUIScreen: swiftUIScreen(for: controller),
                       endTime: NRMAViewContext.monotonicNow(), departure: .covered)
            state.referrer   = nil
            state.isTopLevel = nil
        }

        guard let (viewName, swiftUIScreen) = trackedViewName(of: controller) else { return }

        // Not visible to the user: no visit opens, so viewDidDisappear: finds nothing to close and it
        // never sits on the visible stack to be uncovered.
        guard isControllerViewOnScreen(controller) else { return }

        let state = ensureVisitState(of: controller)
        let appearTime = NRMAViewContext.monotonicNow()
        state.appearTimestamp = appearTime
        let uuid = UUID().uuidString
        state.instanceId = uuid

        // Read back because viewDidLoad may not have run for this appearance; absent after the first
        // appearance per load. A controller whose view loaded early (a preloaded tab, an eager child)
        // reports everything since, up to NRMAViewTiming.maxMilliseconds.
        let loadTimestamp = state.loadTimestamp

        // An embedded child gets its own visit and event but stays out of the shared context: never
        // current, so never a previousView or uncovered, and its event has no referrer. Breadcrumbs
        // and marks while it shows belong to the screen embedding it.
        let topLevel = isTopLevelController(controller)
        state.isTopLevel = topLevel

        markOnScreen(controller)

        // Web content is sampled from now until the visit ends.
        NRMAWebViewPresence.beginVisit(for: controller)

        guard topLevel else { return }

        // A resolved SwiftUI host reports platform "SwiftUI", so its events match what the
        // .NRMobileView modifier produces for the same screen.
        NRMAViewContext.shared.transition(toView: viewName,
                                          instanceId: uuid,
                                          appearTime: appearTime,
                                          loadStartTime: loadTimestamp,
                                          platform: uiFramework(for: swiftUIScreen).rawValue,
                                          openVisitEvent: {
            let referrer = NRMAViewContext.shared.previousViewAttributes()
            state.referrer = referrer.isEmpty ? nil : referrer
            return openVisitEvent(controller, swiftUIScreen: swiftUIScreen)
        })

        // The out-of-the-box baseline, so MobileViewTiming populates with no customer code. Derived
        // from the origins the transition recorded, so it shares them with customer marks such as
        // timeToFullDisplay. No-op without a vouched construction start.
        NRMAViewTiming.shared.recordInitialDisplayForCurrentView()
    }

    /// The open visit's event, all but timeVisibleMs and composition; nil when no visit is open.
    private static func openVisitRecord(_ controller: UIViewController,
                                        swiftUIScreen: SwiftUIScreenIdentity?) -> MobileViewRecord? {
        guard let state = visitState(of: controller),
              let appearTimestamp = state.appearTimestamp,
              let instanceId = state.instanceId else { return nil }

        let load: NRViewLoadOutcome
        if let loadTimestamp = state.loadTimestamp {
            load = .measured(NRMAViewContext.millisecondsBetween(loadTimestamp, and: appearTimestamp))
        } else {
            load = .unavailable(.noConstructionObserved)
        }

        return MobileViewRecord(
            viewName: swiftUIScreen?.viewName ?? viewName(for: controller),
            viewClass: swiftUIScreen?.viewClass ?? demangledName(of: objcClass(of: controller), fullName: true),
            instanceId: instanceId,
            framework: uiFramework(for: swiftUIScreen),
            referrer: .captured(name: state.referrer?[NRViewAttribute.previousView] as? String,
                                instanceId: state.referrer?[NRViewAttribute.previousViewInstanceId] as? String),
            load: load,
            custom: customAttributes(for: controller))
    }

    /// The just-opened visit's event, for the context to persist so a crash before it ends still
    /// reports it. Web content is as seen so far, which for most screens is all: a web view added later
    /// is missed. Nil for an unnamed visit, which emits nothing.
    private static func openVisitEvent(_ controller: UIViewController,
                                       swiftUIScreen: SwiftUIScreenIdentity?) -> [String: Any]? {
        guard var record = openVisitRecord(controller, swiftUIScreen: swiftUIScreen) else { return nil }
        let web = NRMAWebViewPresence.presenceSoFar(for: controller)
        record.composition = NRViewComposition(containsWebView: web.containsWebView,
                                               isFullScreenWebView: web.isFullScreenWebView,
                                               isTopLevelView: visitIsTopLevel(controller))
        guard !record.viewName.isEmpty else { return nil }
        return record.attributes()
    }

    /// Ends `controller`'s visit at `endTime`: emits its one event and drops it from the context's
    /// visible stack. Shared by viewDidDisappear: ("this screen is gone") and the background flush
    /// ("the app is gone, screen still up"); only the former takes it off the on-screen list. A no-op
    /// with no open visit: its appearance was never observed (agent started mid-session, view skipped)
    /// or a background flush already closed it.
    private static func closeVisit(_ controller: UIViewController, swiftUIScreen: SwiftUIScreenIdentity?,
                                   endTime: CFAbsoluteTime, departure: NRMAViewDeparture) {
        guard var record = openVisitRecord(controller, swiftUIScreen: swiftUIScreen),
              let state = visitState(of: controller),
              let appearTimestamp = state.appearTimestamp else { return }

        record.timeVisibleMs = NRMAViewContext.millisecondsBetween(appearTimestamp, and: endTime)

        let topLevel = visitIsTopLevel(controller)
        let web = NRMAWebViewPresence.endVisit(for: controller)
        record.composition = NRViewComposition(containsWebView: web.containsWebView,
                                               isFullScreenWebView: web.isFullScreenWebView,
                                               isTopLevelView: topLevel)
        if !record.viewName.isEmpty { record.emit() }

        // Embedded children never joined the stack. For UIKit alone this is bookkeeping (the uncovered
        // screen's own viewDidAppear: follows), but a UIKit controller can be what a SwiftUI view covered.
        if topLevel {
            NRMAViewContext.shared.viewDidDisappearNamed(record.viewName, instanceId: record.instanceId,
                                                         departure: departure)
        }

        // Clearing appearTimestamp closes the visit, so a viewDidDisappear: after a background flush
        // reports nothing. The referrer is kept: a visit re-opened at foreground was reached from the
        // same place, and re-reading the context then would name this screen as its own referrer.
        state.loadTimestamp    = nil
        state.appearTimestamp  = nil
        state.instanceId       = nil
        state.disappearPending = false
    }

    /// Opens a new visit for a controller still on screen at foreground (see
    /// `reopenOpenVisitsOnForeground()`). The app was resumed, not rebuilt, so `loadTimeMs` is omitted
    /// with its reason rather than a zero being invented.
    private static func reopenVisit(_ controller: UIViewController, swiftUIScreen: SwiftUIScreenIdentity?,
                                    startTime: CFAbsoluteTime) {
        // Only re-open what a flush closed: overwriting a still-open visit would strand it, with no
        // event and its stack entry left for another disappearance to resurrect.
        if visitState(of: controller)?.appearTimestamp != nil { return }

        let viewName = swiftUIScreen?.viewName ?? self.viewName(for: controller)
        if shouldSkipViewName(viewName) { return }

        let state = ensureVisitState(of: controller)
        let uuid = UUID().uuidString
        state.appearTimestamp = startTime
        state.instanceId      = uuid

        NRMAWebViewPresence.beginVisit(for: controller)

        // Kept from the appearance: the controller's place did not change while the app was away.
        guard visitIsTopLevel(controller) else { return }

        NRMAViewContext.shared.transition(toView: viewName,
                                          instanceId: uuid,
                                          appearTime: startTime,
                                          loadStartTime: nil,
                                          platform: uiFramework(for: swiftUIScreen).rawValue,
                                          openVisitEvent: { openVisitEvent(controller, swiftUIScreen: swiftUIScreen) })
    }

    /// `.leaving` if it or any ancestor is being popped or dismissed, else `.covered`. The context
    /// needs the difference because viewDidDisappear: precedes the next screen's viewDidAppear:.
    /// Treated as a return to what was beneath, every push inside a SwiftUI NavigationView named the
    /// outer host as its previousView.
    private static func departure(of controller: UIViewController) -> NRMAViewDeparture {
        var node: UIViewController? = controller
        while let current = node {
            if current.isMovingFromParent || current.isBeingDismissed { return .leaving }
            node = current.parent
        }
        return .covered
    }

    /// The disappear sample for containsWebView / isFullScreenWebView, taken here because by
    /// viewDidDisappear: a popped or covered view has normally left the window. No-op without an open
    /// visit. An abandoned interactive pop fires this without viewDidDisappear:; the sample is then
    /// one more look during a visit that goes on.
    private static func viewWillDisappear(_ controller: UIViewController) {
        if let state = visitState(of: controller), state.appearTimestamp != nil { state.disappearPending = true }
        NRMAWebViewPresence.sample(controller)
    }

    private static func viewDidDisappear(_ controller: UIViewController) {
        let swiftUIScreen = self.swiftUIScreen(for: controller)

        if swiftUIScreen == nil && shouldSkipClass(objcClass(of: controller)) { return }

        // Before the close-out and unconditional: a controller that disappeared while backgrounded has
        // no visit to close but must not be re-opened at foreground.
        markOffScreen(controller)

        closeVisit(controller, swiftUIScreen: swiftUIScreen, endTime: NRMAViewContext.monotonicNow(),
                   departure: departure(of: controller))

        // Unlike a background flush, a real disappearance ends the referrer and placement too; the next
        // appearance gets its own.
        if let state = visitState(of: controller) {
            state.referrer   = nil
            state.isTopLevel = nil
        }
    }

    // MARK: - Swizzling

    private typealias VoidIMP     = @convention(c) (AnyObject, Selector) -> Void
    private typealias AnimatedIMP = @convention(c) (AnyObject, Selector, Bool) -> Void

    // Original implementations, set once by installSwizzles.
    private static var originalViewDidLoad: UnsafeMutableRawPointer?
    private static var originalViewDidAppear: UnsafeMutableRawPointer?
    private static var originalViewWillDisappear: UnsafeMutableRawPointer?
    private static var originalViewDidDisappear: UnsafeMutableRawPointer?

    private static func replace(_ selector: Selector, with block: Any) -> UnsafeMutableRawPointer? {
        NRMAReplaceInstanceMethod(UIViewController.self, selector, imp_implementationWithBlock(block))
    }

    private static let installSwizzles: Void = {
        let viewDidLoadSelector = #selector(UIViewController.viewDidLoad)
        let viewDidLoad: @convention(block) (UIViewController) -> Void = { controller in
            if let original = NRMAMobileViewTracker.originalViewDidLoad {
                unsafeBitCast(original, to: VoidIMP.self)(controller, viewDidLoadSelector)
            }
            NRMAMobileViewTracker.viewDidLoad(controller)
        }
        originalViewDidLoad = replace(viewDidLoadSelector, with: viewDidLoad)

        let viewDidAppearSelector = #selector(UIViewController.viewDidAppear(_:))
        let viewDidAppear: @convention(block) (UIViewController, Bool) -> Void = { controller, animated in
            if let original = NRMAMobileViewTracker.originalViewDidAppear {
                unsafeBitCast(original, to: AnimatedIMP.self)(controller, viewDidAppearSelector, animated)
            }
            NRMAMobileViewTracker.viewDidAppear(controller)
        }
        originalViewDidAppear = replace(viewDidAppearSelector, with: viewDidAppear)

        let viewWillDisappearSelector = #selector(UIViewController.viewWillDisappear(_:))
        let viewWillDisappear: @convention(block) (UIViewController, Bool) -> Void = { controller, animated in
            // Before the original runs, while the view is still where the user saw it.
            NRMAMobileViewTracker.viewWillDisappear(controller)
            if let original = NRMAMobileViewTracker.originalViewWillDisappear {
                unsafeBitCast(original, to: AnimatedIMP.self)(controller, viewWillDisappearSelector, animated)
            }
        }
        originalViewWillDisappear = replace(viewWillDisappearSelector, with: viewWillDisappear)

        let viewDidDisappearSelector = #selector(UIViewController.viewDidDisappear(_:))
        let viewDidDisappear: @convention(block) (UIViewController, Bool) -> Void = { controller, animated in
            if let original = NRMAMobileViewTracker.originalViewDidDisappear {
                unsafeBitCast(original, to: AnimatedIMP.self)(controller, viewDidDisappearSelector, animated)
            }
            NRMAMobileViewTracker.viewDidDisappear(controller)
        }
        originalViewDidDisappear = replace(viewDidDisappearSelector, with: viewDidDisappear)

        // Mobile Views' own web-view observer: installed whether or not
        // NRFeatureFlag_WebViewInstrumentation is on, and turns none of that on.
        NRMAWebViewPresence.installWindowObservers()
        NRLOG_AGENT_INFO("[MobileViews] UIViewController lifecycle tracking started.")
    }()

#endif

    // MARK: - Entry points

    /// Installs UIViewController swizzles. Call once during agent startup. Safe to call multiple times.
    func start() {
#if !os(watchOS)
        _ = Self.installSwizzles
#endif
    }

    /// Ends every on-screen view's visit, one MobileView event each. Call when fully backgrounded: no
    /// UIViewController callback fires then, so otherwise the screen the user left on, the last of
    /// most sessions, reports nothing. Its timeVisibleMs ends at backgrounding, unmarked. Pair with
    /// `reopenOpenVisitsOnForeground()`, or those screens stay closed for the session.
    func flushOpenVisitsOnBackground() {
#if !os(watchOS)
        // One instant, so screens visible together report the same end.
        let now = NRMAViewContext.monotonicNow()

        for controller in Self.onScreenControllers().reversed() {
            Self.closeVisit(controller, swiftUIScreen: Self.swiftUIScreen(for: controller), endTime: now,
                            departure: .background)
        }
        // They stay on the on-screen list, still on screen, for the foreground re-open.
#endif
    }

    /// Opens a new visit for every view still on screen after `flushOpenVisitsOnBackground()`. Call at
    /// foreground, which fires no appearance callback (UIKit never took the screen away): otherwise the
    /// time after returning belongs to no visit, and the visible stack has a hole that makes the next
    /// screen name whatever is beneath as its referrer. Each gets a fresh `viewInstanceId` and no
    /// `loadTimeMs`, so one screen either side of a background reports two visits.
    func reopenOpenVisitsOnForeground() {
#if !os(watchOS)
        let now = NRMAViewContext.monotonicNow()

        // Oldest first, so the screen the user sees ends up on top of the visible stack and current.
        for controller in Self.onScreenControllers() {
            Self.reopenVisit(controller, swiftUIScreen: Self.swiftUIScreen(for: controller), startTime: now)
        }
#endif
    }
}
