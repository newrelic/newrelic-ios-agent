//
//  NRMAMobileViewTracker.swift
//  NewRelicAgent
//
//  MobileViews: automatic UIViewController lifecycle tracking. Reports view lifecycle facts to
//  MobileViewRecord, which owns the MobileView schema, and updates NRMAViewContext so breadcrumbs and
//  MobileView events carry a consistent currentView / previousView referrer.
//
//  Objective-C reaches this through NRMAMobileViews.
//
//  Copyright © 2024 New Relic. All rights reserved.
//

@_implementationOnly import NewRelicPrivate
import Foundation

#if !os(watchOS)
import UIKit
import ObjectiveC
#endif

/**
 * NRMAMobileViewTracker swizzles UIViewController lifecycle methods to automatically record
 * MobileView events.
 *
 * Attributes emitted on each MobileView event:
 *   viewClass       (String) — Fully-qualified demangled class name, e.g. "MyApp.ProductViewController"
 *   viewName        (String) — Simple display name, e.g. "ProductViewController"; customisable (see below)
 *   viewInstanceId  (String) — UUID unique to this single visible lifetime of the view
 *   loadTimeMs      (Double, milliseconds) — viewDidLoad → viewDidAppear
 *   timeVisibleMs   (Double, milliseconds) — viewDidAppear → viewDidDisappear
 *   containsWebView     (Bool) — a visible WKWebView was in the view tree at some point in the visit
 *   isFullScreenWebView (Bool) — one such web view covered ≥ 80% of the content area (see
 *                                NRMAWebViewPresence); implies containsWebView
 *   isTopLevelView      (Bool) — a screen in its own right, not a child embedded in another tracked
 *                                screen (see `isTopLevelController(_:)`)
 *
 * The three booleans are always written, so `WHERE containsWebView IS false` matches every native
 * screen. They are not written on manual (setCurrentView:) events: the agent never sees those screens.
 *
 * ─── Customising viewName ────────────────────────────────────────────────────
 *
 * No protocol adoption or header import required. Just implement nrMobileViewName on any
 * UIViewController subclass and it will be picked up automatically.
 *
 * Objective-C:
 *   - (nullable NSString *)nrMobileViewName { return @"Product Detail"; }
 *
 * Swift (no 'override' — there is no base implementation to override):
 *   @objc func nrMobileViewName() -> String? { "Product Detail" }
 *
 * Return values:
 *   - non-empty string → used as viewName.
 *   - empty string ""  → falls back to the demangled class name.
 *   - nil              → falls back to the demangled class name.
 *
 * The hook renames a view; it cannot suppress one. Returning nil used to mean "ignore this view
 * entirely", which made the natural Swift shape -- compute a name, return nil when there is nothing
 * better -- silently drop the screen. Whether views are collected at all is decided by the
 * NRFeatureFlag_AutomaticMobileViews flag.
 *
 * ─── Custom attributes ───────────────────────────────────────────────────────
 *
 * Optionally implement nrMobileViewAttributes to attach extra attributes to every MobileView event
 * emitted for the view. Reserved keys (viewClass, viewName, viewInstanceId, previousView,
 * previousViewInstanceId, uiFramework, loadTimeMs, loadTimeUnavailableReason, timeVisibleMs,
 * containsWebView, isFullScreenWebView, isTopLevelView) are dropped.
 *
 * Objective-C:
 *   - (nullable NSDictionary<NSString *, id> *)nrMobileViewAttributes {
 *       return @{ @"productId": @42, @"section": @"detail" };
 *   }
 *
 * Swift:
 *   @objc func nrMobileViewAttributes() -> [String: Any]? {
 *       ["productId": 42, "section": "detail"]
 *   }
 * ─────────────────────────────────────────────────────────────────────────────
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
        // Plain UITabBarController was missing while UIKitTabBarController (the SwiftUI-backed
        // container on newer OSes) and UINavigationController were both here -- an omission, not a
        // decision. It is a container, not a screen: a tab switch is reported by the child view
        // controllers' own viewDidAppear:/viewDidDisappear:, so tracking the container adds no
        // signal. It did add harm. Because UIKit fires the outgoing tab's viewDidDisappear:
        // *before* the incoming tab's viewDidAppear:, the container sat underneath on the visible
        // stack and was "uncovered" on every switch -- synthesizing a re-appearance of the tab bar
        // itself, and making it the previousView of the incoming tab instead of the tab left
        // behind. A user's own UITabBarController subclass has its own class name and is
        // unaffected.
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
        // An alert or action sheet interrupts a screen; it is not one. Reported, a logout
        // confirmation became a visit of its own and the referrer of the screen after it.
        "UIAlertController",
        "NotifyingMulticolumnSplitViewController",
        "_UIContextMenu",
        // Screen Time's controllers, which WebKit attaches inside every WKWebView. Reported, each
        // web screen was followed by an STWebpageController "visit" with no parent of its own,
        // which then became the previousView of whatever screen the user went to next.
        "STWebpageController",
        "STWebRemoteViewController",
    ]

    /// True when `viewName` (or a class name) is one the agent never reports.
    static func shouldSkipViewName(_ viewName: String) -> Bool {
        excludedViewClassPrefixes.contains { viewName.hasPrefix($0) }
    }

    static func shouldSkipClass(_ cls: AnyClass) -> Bool {
        shouldSkipViewName(NSStringFromClass(cls))
    }

    // MARK: - Swift name demangling

    /// Strips the outermost module prefix from a (possibly generic) type name.
    ///
    /// Scans for the first '.' at angle-bracket depth 0, which is the module separator. This avoids
    /// the "trailing >" bug caused by finding a '.' inside generic params.
    ///
    ///   "NRTestApp.ProductViewController"            → "ProductViewController"
    ///   "SwiftUI.UIHostingController<NRTestApp.Foo>" → "UIHostingController<NRTestApp.Foo>"
    ///   "UIViewController"                           → "UIViewController"  (no dot → unchanged)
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

    /// Returns the demangled type name for `cls`.
    ///
    /// - fullName true  → "ModuleName.ClassName"  (viewClass attribute)
    /// - fullName false → "ClassName"             (viewName attribute)
    ///
    /// Handles three cases:
    ///   1. Mangled Swift names (_Tt…): demangled via swift_demangle, then module-stripped if needed.
    ///   2. Already-demangled module-qualified names (e.g. "NRTestApp.Foo" returned directly by newer
    ///      Swift runtimes): module-stripped without demangling step.
    ///   3. Plain ObjC names ("UIViewController"): returned as-is.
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

        // Strip outermost module prefix for the simple viewName. Works on both swift_demangle output
        // and names already returned demangled by the runtime (e.g. "NRTestApp.TextMaskingViewController").
        return fullName ? qualified : stripOuterModule(qualified)
    }

#if !os(watchOS)

    // MARK: - Per-visit state

    /// What the tracker knows about one controller, held as an associated object on it.
    private final class VisitState {
        /// Set at viewDidLoad; the construction start loadTimeMs is measured from. Cleared when the
        /// visit closes, so a screen the user returns to -- not rebuilt -- has nothing to time.
        var loadTimestamp: CFAbsoluteTime?
        /// Set when a visit opens and cleared when it closes; its presence is what "a visit is open" means.
        var appearTimestamp: CFAbsoluteTime?
        /// Fresh UUID for each visible lifetime.
        var instanceId: String?
        /// The referrer as of this appearance (previousView / previousViewInstanceId). Captured at
        /// viewDidAppear: and held until the single event is emitted at viewDidDisappear:, because by
        /// then the shared context's "previous view" is this screen itself and whatever replaced it is
        /// current -- reading the referrer at emit time would name the wrong screen.
        var referrer: [String: Any]?
        /// The resolved SwiftUI screen for a hosting controller. Cached rather than re-resolved so the
        /// emitted event cannot report a different viewName than the appearance it describes -- and so
        /// the mirror walk in the resolver runs once per screen instead of once per appearance.
        var swiftUIScreen: SwiftUIScreenIdentity?
        /// Whether this visit is a top-level screen, decided at viewDidAppear: and held for the visit
        /// (and across a background flush and re-open) so the event and the context bookkeeping agree.
        var isTopLevel: Bool?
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

    /*
     * Controllers believed to be on screen: appeared and not yet disappeared.
     *
     * The per-visit facts live as associated objects on the controllers themselves, which is enough for
     * viewDidAppear:/viewDidDisappear: -- each call already has the controller in hand. Backgrounding
     * does not: the app is going away with views still on screen, and there is no lifecycle callback
     * per controller to hang the close-out on (neither viewDidDisappear: nor viewWillDisappear: fires
     * when an app is backgrounded). So the set has to be enumerable, which is what this is for.
     *
     * Held weakly and in appear order. Weakly because a controller must not be kept alive by the agent
     * observing it; in order because the foreground path re-pushes these onto the shared view context's
     * visible stack, and the stack is meaningful only bottom-up -- pushing them in a different order
     * would make the wrong screen current.
     *
     * Mutated from viewDidAppear:/viewDidDisappear: and read by the background/foreground handlers. All
     * of those are main-thread in practice; the lock is here because "in practice" is not a guarantee
     * worth a corrupted array, and it is never held while an event is recorded.
     */
    private struct WeakController {
        weak var controller: UIViewController?
    }

    private static let onScreenLock = NRMAUnfairLock()
    private static var onScreen: [WeakController] = []

    private static func markOnScreen(_ controller: UIViewController) {
        onScreenLock.withLock {
            // Drop any existing entry first, so a repeated appearance moves the controller to the top
            // rather than leaving a stale duplicate lower down. Deallocated entries are swept on the way.
            onScreen.removeAll { $0.controller == nil || $0.controller === controller }
            onScreen.append(WeakController(controller: controller))
        }
    }

    private static func markOffScreen(_ controller: UIViewController) {
        onScreenLock.withLock {
            onScreen.removeAll { $0.controller == nil || $0.controller === controller }
        }
    }

    /// Snapshot of the on-screen controllers, oldest first. Strong references for the duration of the
    /// caller's loop, so a controller cannot be deallocated halfway through being reported.
    private static func onScreenControllers() -> [UIViewController] {
        onScreenLock.withLock { onScreen.compactMap { $0.controller } }
    }

    // MARK: - Helpers

    /*
     * True when some part of the controller's view is actually visible: it is in a window, neither it
     * nor any ancestor is hidden, and it overlaps the window's bounds.
     *
     * viewDidAppear: alone does not say that. UIKit delivers it to every child of an appearing parent,
     * including one parked off-screen until the user reveals it -- a side-menu drawer constrained to
     * leading = -width. Treated as appeared, such a drawer was reported as visible for as long as its
     * parent was, and as the most recent appearance it became the referrer of whatever appeared next.
     *
     * Alpha is deliberately not consulted: a screen that fades its content in from alpha 0 in
     * viewDidAppear: is being shown, not hidden, and would be dropped.
     */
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

    /**
     * Resolves the display name for a view controller, honoring the optional nrMobileViewName hook.
     *
     * Always names the view. A nil or empty return from the hook falls back to the demangled class
     * name; there is no return value that opts a view out. Nil used to mean "ignore this view", so a
     * hook that computes its name and returns nil when it has nothing better -- the natural shape for
     * an optional-returning Swift method -- silently dropped the screen instead of naming it after its
     * class. Screens are reported or not by the AutomaticMobileViews flag, which is one decision the
     * customer makes once, rather than per view controller in code the agent cannot see.
     */
    private static func viewName(for controller: UIViewController) -> String {
        let selector = NSSelectorFromString("nrMobileViewName")
        if controller.responds(to: selector),
           let custom = controller.perform(selector)?.takeUnretainedValue() as? String,
           !custom.isEmpty {
            return custom
        }
        // Demangled simple name, e.g. "ProductDetailViewController"
        return demangledName(of: objcClass(of: controller), fullName: false)
    }

    /// Custom attributes from the optional nrMobileViewAttributes hook, or nil. Attributes are merged
    /// into emitted MobileView events; reserved keys are dropped.
    private static func customAttributes(for controller: UIViewController) -> [String: Any]? {
        let selector = NSSelectorFromString("nrMobileViewAttributes")
        guard controller.responds(to: selector) else { return nil }
        return controller.perform(selector)?.takeUnretainedValue() as? [String: Any]
    }

    // MARK: - Automatic SwiftUI screens

    /**
     * True when this controller is a SwiftUI hosting controller and automatic SwiftUI collection is on.
     *
     * The looser of the two gates. Used by viewDidLoad, which must record a construction start
     * *before* the host has a parent -- at that point it cannot yet be known whether the host will
     * turn out to be a navigated-to screen, and a timestamp on a host that never becomes one is
     * harmless.
     */
    private static func isAutomaticSwiftUIHost(_ controller: UIViewController) -> Bool {
        NRMAFlags.shouldEnableAutomaticSwiftUIViews() && SwiftUIScreenResolver.isSwiftUIHost(controller)
    }

    /**
     * The resolved screen for a SwiftUI host, or nil when this host is not a screen.
     *
     * nil covers every "emit nothing" case the resolver owns: a decorative sub-host such as the one
     * SwiftUI creates for a navigation title, a content type that could not be recovered from inside
     * AnyView, and a view already carrying .NRMobileView(...) -- which owns its own reporting.
     */
    private static func swiftUIScreen(for controller: UIViewController) -> SwiftUIScreenIdentity? {
        guard isAutomaticSwiftUIHost(controller) else { return nil }

        if let cached = visitState(of: controller)?.swiftUIScreen { return cached }

        let resolved = SwiftUIScreenResolver.automaticScreen(for: controller)
        if let resolved = resolved {
            ensureVisitState(of: controller).swiftUIScreen = resolved
        }
        return resolved
    }

    /**
     * The name a controller reports under, or nil when it is not a screen the agent reports: a system
     * container or host, or a SwiftUI host the resolver does not vouch for. Also returns the resolved
     * SwiftUI screen, if any.
     *
     * The one definition of "tracked", shared by viewDidAppear: and by the top-level walk, so a parent
     * is judged by the same rule its own appearance was.
     */
    private static func trackedViewName(of controller: UIViewController)
        -> (viewName: String, swiftUIScreen: SwiftUIScreenIdentity?)? {
        // A SwiftUI host reports as a screen only when the resolver vouches for it. Resolved first
        // because it is what lifts the class-prefix exclusion that would otherwise drop every
        // hosting controller.
        let screen = swiftUIScreen(for: controller)

        if screen == nil && shouldSkipClass(objcClass(of: controller)) { return nil }

        let viewName = screen?.viewName ?? self.viewName(for: controller)
        if shouldSkipViewName(viewName) { return nil }
        return (viewName, screen)
    }

    /*
     * A container whose children are the screens: navigation, tab bar, split view and page controllers,
     * subclasses included, and SwiftUI's private equivalents (the same rule the SwiftUI resolver uses to
     * decide a host was navigated to).
     *
     * Subclasses count because nearly every app subclasses UINavigationController or UITabBarController;
     * judged by class name instead, every screen in such an app would read as embedded in its own
     * navigation stack.
     */
    private static func isNavigationContainer(_ controller: UIViewController) -> Bool {
        controller is UISplitViewController
            || controller is UIPageViewController
            || SwiftUIScreenResolver.isNavigationContainer(controller)
    }

    /*
     * True when `controller` is a screen in its own right; false when it is embedded in another screen
     * the agent reports. The isTopLevelView attribute.
     *
     * Walks up the parent chain to the first ancestor that decides it. A navigation container (see
     * above) means `controller` fills one of its screen slots: top level. A tracked controller means
     * `controller` was embedded with addChild(_:), directly or through a customer's own container: not
     * top level. Anything else -- a SwiftUI host that is not a screen, a system host the agent excludes
     * -- is transparent and the walk continues. No parent at all, as for a modal root, is top level.
     *
     * Stopping at the *first* navigation container rather than requiring every ancestor to be one is
     * deliberate. Apps commonly put their whole navigation inside a root container of their own: a
     * drawer, a custom chrome, or (ExpensesTracker's Home) a screen that embeds a UITabBarController. The
     * stricter rule would mark every screen in such an app as embedded and empty its navigation flow.
     *
     * An embedded controller's visit is reported, but never becomes the shared context's current view:
     * it is never the previousView of another screen, and its own event carries no previousView.
     */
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
        // SwiftUI hosts are excluded by class prefix for the UIKit path, but under automatic SwiftUI
        // collection their construction start is exactly what makes loadTimeMs measurable, so they are
        // let through here. Their class-derived viewName is a generic modifier stack and is not
        // consulted: whether this host is a screen, and what it is called, is decided at appear time
        // once it has a parent.
        if isAutomaticSwiftUIHost(controller) {
            ensureVisitState(of: controller).loadTimestamp = NRMAViewContext.monotonicNow()
            return
        }

        if shouldSkipClass(objcClass(of: controller)) { return }
        if shouldSkipViewName(viewName(for: controller)) { return }

        ensureVisitState(of: controller).loadTimestamp = NRMAViewContext.monotonicNow()
    }

    private static func viewDidAppear(_ controller: UIViewController) {
        guard let (viewName, swiftUIScreen) = trackedViewName(of: controller) else { return }

        // Appeared, but not where the user can see it. No visit is opened, so its viewDidDisappear:
        // finds nothing to close, and it never sits on the visible stack to be "uncovered" later.
        guard isControllerViewOnScreen(controller) else { return }

        let state = ensureVisitState(of: controller)
        let appearTime = NRMAViewContext.monotonicNow()
        state.appearTimestamp = appearTime
        // Fresh UUID for this single visible-lifetime instance
        let uuid = UUID().uuidString
        state.instanceId = uuid

        // Read back rather than passed down because viewDidLoad may never have run for this
        // appearance. Read *before* the transition: the load start is part of what the transition
        // records, because it is the origin both the timeToInitialDisplay baseline and every
        // markViewTiming: on this screen resolve against.
        //
        // Absent on every appearance after the first: viewDidLoad fires once per load, and the
        // visit closing clears it. A screen the user returns to was not rebuilt, so it has nothing to
        // time.
        //
        // viewDidLoad → viewDidAppear is the construction-to-visible boundary. A controller whose
        // `view` was touched early -- a preloaded tab, an eagerly-built container child -- reports
        // everything since that load, up to NRMAViewTiming.maxMilliseconds. Past that the start is not
        // vouched for.
        let loadTimestamp = state.loadTimestamp

        // An embedded child still gets its own visit and event, but stays out of the shared context:
        // it never becomes the current view, so it is never the previousView of the next screen,
        // breadcrumbs and timing marks recorded while it is visible belong to the screen embedding it,
        // and it cannot be "uncovered" when something above it goes away. Its event carries no
        // referrer.
        let topLevel = isTopLevelController(controller)
        state.isTopLevel = topLevel

        // Enumerable from outside a lifecycle callback, which is what backgrounding needs: it must
        // close out every visit that is still open, and no per-controller callback fires for it.
        markOnScreen(controller)

        // Web content seen during the visit, sampled now and until the visit ends.
        NRMAWebViewPresence.beginVisit(for: controller)

        guard topLevel else { return }

        // Make this view current in the shared context so it becomes the referrer for the next view
        // and for breadcrumbs recorded while it is visible. The platform is the toolkit that observed
        // this view: a resolved SwiftUI host reports "SwiftUI" so its events are indistinguishable
        // from what the .NRMobileView modifier produces for the same screen -- consumers should not be
        // able to tell which producer saw it.
        NRMAViewContext.shared.transition(toView: viewName,
                                          instanceId: uuid,
                                          appearTime: appearTime,
                                          loadStartTime: loadTimestamp,
                                          platform: uiFramework(for: swiftUIScreen).rawValue)

        // No event is emitted here. One MobileView event is recorded per visit, at
        // viewDidDisappear:, because a visit cannot be described until it has ended -- timeVisibleMs
        // is only knowable then. What an appearance *does* know is captured instead: the referrer
        // below, and the construction start read above (the load timestamp survives until the visit
        // closes and loadTimeMs is computed from it).
        //
        // Stashed now rather than read at emit time: the transition above just made this view
        // current, so the context's previous view is this appearance's referrer only until the next
        // screen appears.
        let referrer = NRMAViewContext.shared.previousViewAttributes()
        state.referrer = referrer.isEmpty ? nil : referrer
        noteOpenVisit(controller, swiftUIScreen: swiftUIScreen)

        // The out-of-the-box baseline, so MobileViewTiming dashboards populate with no customer
        // instrumentation and customer marks such as timeToFullDisplay share its origin. Derived from
        // the load start and appear time the transition above recorded rather than from a number
        // passed in here, so the baseline and those marks cannot end up measured from different
        // instants. No-ops on its own when no construction start was vouched for.
        NRMAViewTiming.shared.recordInitialDisplayForCurrentView()
    }

    /*
     * The event for `controller`'s open visit, all but timeVisibleMs and the screen composition: what
     * the visit ending reports, and what a crash before then reports for it. Nil when no visit is open.
     */
    private static func openVisitRecord(_ controller: UIViewController,
                                        swiftUIScreen: SwiftUIScreenIdentity?) -> MobileViewRecord? {
        guard let state = visitState(of: controller),
              let appearTimestamp = state.appearTimestamp,
              let instanceId = state.instanceId else { return nil }

        let load: NRViewLoadOutcome
        if let loadTimestamp = state.loadTimestamp {
            load = .measured(NRMAViewContext.millisecondsBetween(loadTimestamp, and: appearTimestamp))
        } else {
            // No construction start was observed.
            load = .unavailable(.noConstructionObserved)
        }

        return MobileViewRecord(
            // viewName: the resolved SwiftUI screen name, or the simple demangled name (or custom
            // override) for UIKit, e.g. "ProductDetailViewController"
            viewName: swiftUIScreen?.viewName ?? viewName(for: controller),
            // viewClass: fully-qualified demangled name, e.g. "MyApp.ProductDetailViewController"
            viewClass: swiftUIScreen?.viewClass ?? demangledName(of: objcClass(of: controller), fullName: true),
            instanceId: instanceId,
            framework: uiFramework(for: swiftUIScreen),
            // The referrer this screen appeared from, captured back at viewDidAppear:.
            referrer: .captured(name: state.referrer?[NRViewAttribute.previousView] as? String,
                                instanceId: state.referrer?[NRViewAttribute.previousViewInstanceId] as? String),
            load: load,
            custom: customAttributes(for: controller))
    }

    /*
     * Hands the shared context the event `controller`'s visit, just opened, would send if it ended now,
     * so a crash before it ends still reports it. Web content seen so far, which for most screens is all
     * they show: a web view added later in the visit is not reflected.
     */
    private static func noteOpenVisit(_ controller: UIViewController, swiftUIScreen: SwiftUIScreenIdentity?) {
        guard var record = openVisitRecord(controller, swiftUIScreen: swiftUIScreen),
              let appearTimestamp = visitState(of: controller)?.appearTimestamp else { return }
        let web = NRMAWebViewPresence.presenceSoFar(for: controller)
        record.composition = NRViewComposition(containsWebView: web.containsWebView,
                                               isFullScreenWebView: web.isFullScreenWebView,
                                               isTopLevelView: visitIsTopLevel(controller))
        // No name, no event: nothing is kept for a crash to report.
        guard !record.viewName.isEmpty else { return }
        NRMAViewContext.shared.noteOpenVisit(record.instanceId, appearTime: appearTimestamp,
                                             eventAttributes: record.attributes())
    }

    /*
     * Ends the visit `controller` is in: records its one MobileView event and drops it from the shared
     * view context's visible stack.
     *
     * Two callers, and the difference between them is why this is a function rather than the body of
     * viewDidDisappear:. The lifecycle callback means "this screen is gone". The background handler
     * means "the app is gone, with this screen still on it" -- the visit has ended either way, and
     * ended at `endTime`, but only the first should stop treating the controller as on screen.
     *
     * A no-op when there is no open visit to end: viewDidAppear: was never observed for this instance
     * (the agent started mid-session, or the view was skipped on appear), or the visit was already
     * closed out by a background flush and no foreground has re-opened it.
     */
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

        // An embedded child never joined the visible-view stack (see viewDidAppear:), so it has nothing
        // to leave.
        if topLevel {
            // Drop this instance from the visible-view stack. For UIKit this is bookkeeping rather than
            // a fix: viewDidAppear: fires on pop, so the uncovered screen reports a real appearance
            // moments from now, which supersedes anything synthesized here. Keeping the stack accurate
            // matters because a UIKit controller can be what a *SwiftUI* view was covering.
            NRMAViewContext.shared.viewDidDisappearNamed(record.viewName, instanceId: record.instanceId,
                                                         departure: departure)
        }

        // Clear per-instance timing so stale data isn't carried forward. Clearing the appear timestamp
        // is also what marks the visit closed, so a later viewDidDisappear: for a controller already
        // flushed at background finds nothing to report rather than emitting the visit twice.
        //
        // The referrer is deliberately kept: if the app is foregrounded with this screen still up, the
        // re-opened visit was still reached from the same place, and re-reading the context then would
        // name this screen as its own referrer.
        state.loadTimestamp   = nil
        state.appearTimestamp = nil
        state.instanceId      = nil
    }

    /*
     * Starts a new visit for a controller that is still on screen after the app came back.
     *
     * Backgrounding ended the previous visit, and nothing re-announces a screen on the way back in:
     * neither viewDidAppear: nor viewWillAppear: fires when an app is foregrounded, because from
     * UIKit's point of view the screen never went anywhere. Without this the time the user spends on
     * that screen after returning belongs to no visit at all, and the shared context's visible stack
     * has a hole where this screen used to be -- so the next screen to appear would report whatever is
     * left underneath as its referrer.
     *
     * No construction start: nothing was built or laid out, the app was merely resumed. That is the
     * same shape as any other visit with no observed load, so `loadTimeMs` is omitted and the reason
     * recorded rather than a zero being invented.
     */
    private static func reopenVisit(_ controller: UIViewController, swiftUIScreen: SwiftUIScreenIdentity?,
                                    startTime: CFAbsoluteTime) {
        // Only re-open what a background flush closed. A controller whose visit is somehow still open
        // must be left alone: overwriting its appear timestamp would strand that visit -- no event for
        // it, and its entry stuck on the visible stack for another disappearance to resurrect.
        if visitState(of: controller)?.appearTimestamp != nil { return }

        let viewName = swiftUIScreen?.viewName ?? self.viewName(for: controller)
        if shouldSkipViewName(viewName) { return }

        let state = ensureVisitState(of: controller)
        let uuid = UUID().uuidString
        state.appearTimestamp = startTime
        state.instanceId      = uuid

        NRMAWebViewPresence.beginVisit(for: controller)

        // Top-level-ness is kept from the appearance: nothing about the controller's place moved while
        // the app was away.
        guard visitIsTopLevel(controller) else { return }

        NRMAViewContext.shared.transition(toView: viewName,
                                          instanceId: uuid,
                                          appearTime: startTime,
                                          loadStartTime: nil,
                                          platform: uiFramework(for: swiftUIScreen).rawValue)
        noteOpenVisit(controller, swiftUIScreen: swiftUIScreen)
    }

    /*
     * Why a controller's viewDidDisappear: fired: it is leaving (popped, or dismissed -- itself or any
     * container above it), or it is only covered (pushed past, under a full-screen presentation, a tab
     * switched away from).
     *
     * The shared context needs the difference because this callback arrives *before* the next screen's
     * viewDidAppear:. Treating every disappearance of the top screen as a return to what was beneath it
     * made the screen beneath the referrer of the very push that covered the departing one. Inside a
     * SwiftUI NavigationView the outer host is always beneath, so every pushed screen, and every return
     * to one, named the enclosing list as its previousView.
     */
    private static func departure(of controller: UIViewController) -> NRMAViewDeparture {
        var node: UIViewController? = controller
        while let current = node {
            if current.isMovingFromParent || current.isBeingDismissed { return .leaving }
            node = current.parent
        }
        return .covered
    }

    /*
     * The disappear sample for containsWebView / isFullScreenWebView. Taken here, not in
     * viewDidDisappear:, because by then a popped or covered controller's view has normally left the
     * window and there is nothing left to measure. A no-op for a controller with no visit in progress.
     *
     * An interactive pop the user abandons fires this without a viewDidDisappear:; the sample then just
     * counts as one more look during a visit that goes on.
     */
    private static func viewWillDisappear(_ controller: UIViewController) {
        NRMAWebViewPresence.sample(controller)
    }

    private static func viewDidDisappear(_ controller: UIViewController) {
        // Read from the cache viewDidAppear: populated, so the event names the screen as it was when it
        // appeared even if the host's content has since changed.
        let swiftUIScreen = self.swiftUIScreen(for: controller)

        if swiftUIScreen == nil && shouldSkipClass(objcClass(of: controller)) { return }

        // Off the on-screen list before the close-out, and unconditionally: a controller that
        // disappeared while the app was backgrounded has no visit left to close, but it must still not
        // be re-opened when the app comes back.
        markOffScreen(controller)

        closeVisit(controller, swiftUIScreen: swiftUIScreen, endTime: NRMAViewContext.monotonicNow(),
                   departure: departure(of: controller))

        // The referrer outlives a background-flushed visit (see closeVisit), but not a real
        // disappearance -- the next appearance of this controller gets its own, and is placed afresh.
        if let state = visitState(of: controller) {
            state.referrer   = nil
            state.isTopLevel = nil
        }
    }

    // MARK: - Swizzling

    private typealias VoidIMP     = @convention(c) (AnyObject, Selector) -> Void
    private typealias AnimatedIMP = @convention(c) (AnyObject, Selector, Bool) -> Void

    // Original implementations, set once during swizzle setup.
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
            // Sampled before the original runs, while the view is still where the user saw it.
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

        // Web views added or removed during a visit. Mobile Views' own observer, installed whether or
        // not NRFeatureFlag_WebViewInstrumentation is on, and it turns none of that on.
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

    /**
     * Ends the visit of every view that is currently on screen, recording one MobileView event each.
     *
     * Call when the app is fully backgrounded. A MobileView event describes a completed visit, and no
     * UIViewController callback marks that moment: viewDidDisappear: does not fire when an app is
     * backgrounded, so without this the screen the user was on when they left the app -- the last
     * screen of most sessions -- reports nothing at all.
     *
     * `timeVisibleMs` on these events therefore ends at backgrounding rather than at a navigation. The
     * event is otherwise ordinary and carries no marker saying so.
     *
     * Pair with `reopenOpenVisitsOnForeground()`, or those screens stay closed for the rest of the
     * session.
     */
    func flushOpenVisitsOnBackground() {
#if !os(watchOS)
        // One instant for every view, so two screens that were on screen together report the same end.
        let now = NRMAViewContext.monotonicNow()

        // Background: no close-out here uncovers anything, so the view the user left on stays current
        // whatever order these close in. Unwinding the visible stack instead would make a sheet's
        // presenter current with the sheet as its previousView, and background requests and a crash in
        // the background would name the screen beneath the one the user was on.
        for controller in Self.onScreenControllers().reversed() {
            Self.closeVisit(controller, swiftUIScreen: Self.swiftUIScreen(for: controller), endTime: now,
                            departure: .background)
        }
        // The controllers stay on the on-screen list: they are still on screen, and the app coming back
        // must be able to re-open them.
#endif
    }

    /**
     * Starts a new visit for every view still on screen, after `flushOpenVisitsOnBackground()` closed
     * theirs.
     *
     * Call when the app is foregrounded. Foregrounding fires no per-controller appearance callback --
     * UIKit never took the screen away -- so a visit closed at background would otherwise never
     * re-open: the user's time on that screen after returning would belong to no visit, and the shared
     * view context's visible stack would keep a hole where the screen still on the display used to be.
     *
     * Each re-opened visit gets a fresh `viewInstanceId` and no `loadTimeMs`: nothing was rebuilt, the
     * app was resumed. One screen either side of a background therefore reports two visits, which is
     * the cost of both halves being measured.
     */
    func reopenOpenVisitsOnForeground() {
#if !os(watchOS)
        let now = NRMAViewContext.monotonicNow()

        // Oldest first, the mirror image of the flush: the last one pushed is the one the user is
        // looking at, and it must end up on top of the visible stack and current.
        for controller in Self.onScreenControllers() {
            Self.reopenVisit(controller, swiftUIScreen: Self.swiftUIScreen(for: controller), startTime: now)
        }
#endif
    }
}
