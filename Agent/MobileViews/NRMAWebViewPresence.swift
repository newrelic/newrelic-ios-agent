//
//  NRMAWebViewPresence.swift
//  NewRelicAgent
//
//  MobileViews: whether a screen shows web content, for the containsWebView / isFullScreenWebView
//  attributes on its MobileView event.
//
//  A screen's loadTimeMs and timeVisibleMs mean something different when its content is a web page: the
//  page loads after viewDidAppear:, so a "fast" native load can be a blank frame. These attributes let
//  a query separate native screens, native screens that embed some web content, and web pages in a
//  native frame.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

@_implementationOnly import NewRelicPrivate
import Foundation

#if !os(watchOS)
import UIKit
import ObjectiveC

/// One look at a controller's view tree.
internal struct NRMAWebViewMeasurement: Equatable {
    /// A visible WKWebView is somewhere in the tree, including inside embedded child controllers.
    var containsWebView = false
    /// The largest share, 0...1, of the controller's content area that any *one* of those web views
    /// covers. 0 when there is none.
    var largestCoverage: CGFloat = 0
}

/**
 * What one visit's view tree showed of web content, accumulated across the visit.
 *
 * A MobileView event is written when the visit ends, so the answer does not have to be decided at
 * appear time: a web view added later (lazy loading, a SwiftUI state change) or expanded later still
 * counts. Each attribute is true when it was true at any sample taken during the visit. Samples are
 * taken only at these moments, all on the main thread:
 *
 *   - the visit opening (viewDidAppear:, or a foreground re-open),
 *   - viewWillDisappear: -- by viewDidDisappear: the view has usually left the window,
 *   - the visit closing, if the view is still in a window (a background flush),
 *   - a WKWebView moving into or out of a window under the controller's view.
 *
 * There is no sampling on layout. A web view that expands to full screen and shrinks back between two
 * of those moments is reported by the size it had at them.
 *
 * Nothing here holds a strong reference to a web view or a controller: the accumulator is an
 * associated object on the controller, and a sample keeps only numbers.
 */
internal final class NRMAWebViewPresence {

    /// Share of a controller's content area one web view must cover for the screen to count as a web
    /// page in a native frame. Applies to a single web view: several small ones never add up to a full
    /// screen.
    static let fullScreenCoverage: CGFloat = 0.8

    // UIKit's own threshold: a view at or below this alpha does not receive touches, and is treated
    // here as not shown. A web view fading in is picked up by a later sample.
    private static let minimumVisibleAlpha: CGFloat = 0.01

    private static let associationKey = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

    // Accumulators alive. Lets the window-move observer return immediately while nothing is being
    // tracked. Counted by the accumulator's own lifetime rather than by begin/end, so a controller that
    // is deallocated mid-visit -- no viewDidDisappear: ever comes -- does not leave the count raised
    // forever. Locked because that last release can happen off the main thread; everything else here
    // is main-only.
    private static let liveLock = NRMAUnfairLock()
    private static var liveAccumulators = 0

    private(set) var containsWebView = false
    private(set) var largestCoverage: CGFloat = 0
    private var openCount = 0
    /// Attached to a controller, as opposed to a snapshot handed back by `endVisit(for:)`.
    private var counted = false

    /// Implies containsWebView.
    var isFullScreenWebView: Bool {
        containsWebView && largestCoverage >= Self.fullScreenCoverage
    }

    private init() {}

    deinit {
        if counted { Self.liveLock.withLock { Self.liveAccumulators -= 1 } }
    }

    private func add(_ measurement: NRMAWebViewMeasurement) {
        guard measurement.containsWebView else { return }
        containsWebView = true
        largestCoverage = max(largestCoverage, measurement.largestCoverage)
    }

    private func snapshot() -> NRMAWebViewPresence {
        let copy = NRMAWebViewPresence()
        copy.containsWebView = containsWebView
        copy.largestCoverage = largestCoverage
        return copy
    }

    private static func presence(on controller: UIViewController?) -> NRMAWebViewPresence? {
        guard let controller = controller else { return nil }
        return objc_getAssociatedObject(controller, associationKey) as? NRMAWebViewPresence
    }

    // MARK: - Visits

    /// Starts accumulating for a visit of `controller` and takes the first sample. Calls nest: two
    /// producers reporting the same controller share one accumulator, and it is dropped by the last
    /// `endVisit(for:)`.
    static func beginVisit(for controller: UIViewController) {
        let presence: NRMAWebViewPresence
        if let existing = Self.presence(on: controller) {
            presence = existing
        } else {
            presence = NRMAWebViewPresence()
            presence.counted = true
            liveLock.withLock { liveAccumulators += 1 }
            objc_setAssociatedObject(controller, associationKey, presence, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        presence.openCount += 1
        presence.add(measureWebViews(in: controller))
    }

    /// Adds a sample for a controller with a visit in progress; a no-op otherwise.
    static func sample(_ controller: UIViewController) {
        // Called from every controller's viewWillDisappear:. The early return is what keeps that cheap:
        // no traversal for a controller nothing is tracking.
        guard let presence = Self.presence(on: controller) else { return }
        presence.add(measureWebViews(in: controller))
    }

    /// What the visit in progress for `controller` has shown so far, without sampling or ending it. A
    /// controller with no visit in progress -- or nil -- reports no web content.
    static func presenceSoFar(for controller: UIViewController?) -> NRMAWebViewPresence {
        Self.presence(on: controller)?.snapshot() ?? NRMAWebViewPresence()
    }

    /// Takes a last sample if the view is still in a window and returns what the visit showed. A
    /// controller with no visit in progress -- or nil -- reports no web content.
    static func endVisit(for controller: UIViewController?) -> NRMAWebViewPresence {
        guard let controller = controller, let presence = Self.presence(on: controller) else {
            return NRMAWebViewPresence()
        }

        presence.add(measureWebViews(in: controller))

        presence.openCount -= 1
        if presence.openCount > 0 {
            // Another producer's visit of this controller is still open: report a copy, keep accumulating.
            return presence.snapshot()
        }
        objc_setAssociatedObject(controller, associationKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return presence
    }

    // MARK: - Measuring

    /// Looked up rather than linked: the agent does not link WebKit, and on tvOS there is no WKWebView.
    static let webViewClass: AnyClass? = NSClassFromString("WKWebView")

    private static func area(_ rect: CGRect) -> CGFloat {
        (rect.isNull || rect.isEmpty) ? 0 : rect.width * rect.height
    }

    /// The part of `view` a user can see, in window coordinates, or nil when there is none: it or a
    /// view above it is hidden or transparent, it is not in a window, or every pixel of it is clipped
    /// away -- by an ancestor that clips to bounds (a scroll view scrolled past it), or by the window
    /// edge.
    ///
    /// Walks up rather than being carried down the traversal, because web views are rare and the walk
    /// is only paid for each one found.
    private static func visibleRectInWindow(_ view: UIView) -> CGRect? {
        guard let window = view.window else { return nil }

        var visible = view.convert(view.bounds, to: nil)
        var node: UIView? = view
        while let current = node {
            if current.isHidden || current.alpha <= minimumVisibleAlpha { return nil }
            if current !== view && current.clipsToBounds {
                visible = visible.intersection(current.convert(current.bounds, to: nil))
            }
            if area(visible) == 0 { return nil }
            node = current.superview
        }
        visible = visible.intersection(window.bounds)
        return area(visible) > 0 ? visible : nil
    }

    /// The part of `controller`'s view a user can read content in, in window coordinates: its visible
    /// bounds minus its safe area. The safe area is what removes navigation, tab and tool bars a
    /// container lays over the view, along with the status bar and home indicator, which is why coverage
    /// measured against it holds on iPhone, on iPad and in landscape alike. Nil when the view is not in a
    /// window.
    static func contentAreaInWindow(_ controller: UIViewController) -> CGRect? {
        guard let view = controller.viewIfLoaded, let window = view.window else { return nil }

        var content = view.bounds.inset(by: view.safeAreaInsets)
        content = view.convert(content, to: nil)
        content = content.intersection(window.bounds)
        return area(content) > 0 ? content : nil
    }

    /// Share of `content` that `visible` covers, 0...1.
    private static func coverage(of visible: CGRect, in content: CGRect?) -> CGFloat {
        guard let content = content else { return 0 }
        let contentArea = area(content)
        guard contentArea > 0 else { return 0 }
        return min(1.0, area(visible.intersection(content)) / contentArea)
    }

    /// Depth-first over `view`'s subtree. A hidden or transparent subtree is skipped whole, and a web
    /// view is not descended into: its own scroll and tile views are thousands of nodes deep and none of
    /// them can be another web view the user would recognise as separate content.
    private static func collectWebViews(in view: UIView, webViewClass: AnyClass, content: CGRect?,
                                        into measurement: inout NRMAWebViewMeasurement) {
        if view.isHidden || view.alpha <= minimumVisibleAlpha { return }

        if view.isKind(of: webViewClass) {
            guard let visible = visibleRectInWindow(view) else { return }
            measurement.containsWebView = true
            measurement.largestCoverage = max(measurement.largestCoverage, coverage(of: visible, in: content))
            return
        }

        for subview in view.subviews {
            collectWebViews(in: subview, webViewClass: webViewClass, content: content, into: &measurement)
        }
    }

    /// Measures `controller`'s view tree now. Nothing is found for a controller whose view is not in a
    /// window.
    ///
    /// Only an in-process WKWebView (or subclass) counts. A web view is ignored when it, or any view
    /// above it, is hidden or effectively transparent, or when nothing of it is visible in the window
    /// after clipping. Out-of-process web content -- SFSafariViewController, ASWebAuthenticationSession
    /// -- has no WKWebView in the app's view tree, and the deprecated UIWebView is not a WKWebView.
    static func measureWebViews(in controller: UIViewController) -> NRMAWebViewMeasurement {
        var measurement = NRMAWebViewMeasurement()
        guard let webViewClass = webViewClass, let root = controller.viewIfLoaded, root.window != nil else {
            return measurement
        }
        collectWebViews(in: root, webViewClass: webViewClass, content: contentAreaInWindow(controller),
                        into: &measurement)
        return measurement
    }

    // MARK: - WKWebView window moves

    private typealias WillMoveToWindowIMP = @convention(c) (AnyObject, Selector, UIWindow?) -> Void
    private typealias DidMoveToWindowIMP  = @convention(c) (AnyObject, Selector) -> Void

    private static var originalWillMoveToWindow: UnsafeMutableRawPointer?
    private static var originalDidMoveToWindow: UnsafeMutableRawPointer?

    private static let installObservers: Void = {
        guard let webViewClass = webViewClass else { return }

        // Replaced on WKWebView itself, so the observer never runs for any other view. Where WKWebView
        // does not override a selector, the stored original is UIView's and is called the same way.
        let willMoveSelector = #selector(UIView.willMove(toWindow:))
        let willMove: @convention(block) (UIView, UIWindow?) -> Void = { webView, newWindow in
            // Sampled before the move, while the web view is still where the user saw it.
            if newWindow == nil && webView.window != nil { NRMAWebViewPresence.noteWebView(webView) }
            if let original = NRMAWebViewPresence.originalWillMoveToWindow {
                unsafeBitCast(original, to: WillMoveToWindowIMP.self)(webView, willMoveSelector, newWindow)
            }
        }
        originalWillMoveToWindow = NRMAReplaceInstanceMethod(webViewClass, willMoveSelector,
                                                             imp_implementationWithBlock(willMove))

        let didMoveSelector = #selector(UIView.didMoveToWindow)
        let didMove: @convention(block) (UIView) -> Void = { webView in
            if let original = NRMAWebViewPresence.originalDidMoveToWindow {
                unsafeBitCast(original, to: DidMoveToWindowIMP.self)(webView, didMoveSelector)
            }
            if webView.window != nil { NRMAWebViewPresence.noteWebView(webView) }
        }
        originalDidMoveToWindow = NRMAReplaceInstanceMethod(webViewClass, didMoveSelector,
                                                            imp_implementationWithBlock(didMove))
    }()

    /// Installs the WKWebView window-move observers. Idempotent, and a no-op where WebKit is not loaded
    /// (tvOS, or an app that does not link it).
    ///
    /// Independent of NRFeatureFlag_WebViewInstrumentation: this adds no navigation delegate, network
    /// or supportability instrumentation, and installing it does not enable any.
    static func installWindowObservers() {
        _ = installObservers
    }

    /// The controller whose root view is `view`, if any.
    private static func controllerOwning(_ view: UIView) -> UIViewController? {
        guard let controller = view.next as? UIViewController, controller.viewIfLoaded === view else { return nil }
        return controller
    }

    /// Credits one web view to every controller above it with a visit in progress -- an embedded child
    /// and the screen that embeds it alike -- each measured against its own content area.
    private static func noteWebView(_ webView: UIView) {
        guard liveLock.withLock({ liveAccumulators }) > 0, Thread.isMainThread else { return }
        guard let visible = visibleRectInWindow(webView) else { return }

        var node: UIView? = webView
        while let current = node {
            if let owner = controllerOwning(current), let presence = presence(on: owner) {
                presence.containsWebView = true
                presence.largestCoverage = max(presence.largestCoverage,
                                               coverage(of: visible, in: contentAreaInWindow(owner)))
            }
            node = current.superview
        }
    }
}

#endif
