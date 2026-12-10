//
//  NRMAWebViewPresence.swift
//  NewRelicAgent
//
//  containsWebView / isFullScreenWebView for MobileView events. A web page loads after
//  viewDidAppear:, so a "fast" loadTimeMs can be a blank frame; these let queries separate native
//  screens, native screens embedding web content, and web pages in a native frame.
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
    /// Includes web views inside embedded child controllers.
    var containsWebView = false
    /// Largest share (0...1) of the content area covered by any *one* web view.
    var largestCoverage: CGFloat = 0
}

/**
 * Web content seen across one visit: each attribute is true if any sample during the visit had it,
 * so a web view added or expanded after appear still counts. Samples, all on the main thread, at:
 *
 *   - visit open (viewDidAppear:, or a foreground re-open),
 *   - viewWillDisappear: (by viewDidDisappear: the view has usually left the window),
 *   - visit close, if the view is still in a window (a background flush),
 *   - a WKWebView moving into or out of a window under the controller's view.
 *
 * Not on layout: a web view that grows and shrinks between samples is reported at its sampled sizes.
 * No strong references: the accumulator is an associated object on the controller and keeps numbers.
 */
internal final class NRMAWebViewPresence {

    /// Content-area share one web view must cover to count as full screen. Web views do not add up.
    static let fullScreenCoverage: CGFloat = 0.8

    // UIKit's no-touch alpha threshold; treated as not shown. A fading-in web view is caught later.
    private static let minimumVisibleAlpha: CGFloat = 0.01

    private static let associationKey = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

    // Live accumulators, so the window-move observer can return at once when nothing is tracked.
    // Counted by accumulator lifetime so a controller deallocated mid-visit cannot leave it raised.
    // Locked because that release can be off-main; everything else here is main-only.
    private static let liveLock = NRMAUnfairLock()
    private static var liveAccumulators = 0

    private(set) var containsWebView = false
    private(set) var largestCoverage: CGFloat = 0
    private var openCount = 0
    /// Attached to a controller, not a snapshot copy.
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

    /// Starts a visit and takes the first sample. Nests: producers sharing a controller share one
    /// accumulator, dropped by the last `endVisit(for:)`.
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

    /// Samples a controller with a visit in progress. Called from every viewWillDisappear:, so
    /// untracked controllers return before any traversal.
    static func sample(_ controller: UIViewController) {
        guard let presence = Self.presence(on: controller) else { return }
        presence.add(measureWebViews(in: controller))
    }

    /// The visit so far, without sampling or ending it. No visit (or nil) reports no web content.
    static func presenceSoFar(for controller: UIViewController?) -> NRMAWebViewPresence {
        Self.presence(on: controller)?.snapshot() ?? NRMAWebViewPresence()
    }

    /// Takes a last sample (if still in a window) and returns the visit. No visit (or nil) reports none.
    static func endVisit(for controller: UIViewController?) -> NRMAWebViewPresence {
        guard let controller = controller, let presence = Self.presence(on: controller) else {
            return NRMAWebViewPresence()
        }

        presence.add(measureWebViews(in: controller))

        presence.openCount -= 1
        if presence.openCount > 0 {
            // Another producer's visit is still open.
            return presence.snapshot()
        }
        objc_setAssociatedObject(controller, associationKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return presence
    }

    // MARK: - Measuring

    /// Looked up at runtime: the agent does not link WebKit, and tvOS has no WKWebView.
    private static let webViewClass: AnyClass? = NSClassFromString("WKWebView")

    private static func area(_ rect: CGRect) -> CGFloat {
        (rect.isNull || rect.isEmpty) ? 0 : rect.width * rect.height
    }

    /// The visible part of `view` in window coordinates; nil if it or an ancestor is hidden or
    /// transparent, it is not in a window, or it is fully clipped by a clipping ancestor or the window.
    /// Walks up per web view found, since web views are rare.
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

    /// `controller`'s view bounds minus safe area, in window coordinates; nil when not in a window.
    /// The safe area excludes overlaid nav/tab/tool bars, status bar and home indicator, so coverage
    /// holds on iPhone, iPad and landscape alike.
    static func contentAreaInWindow(_ controller: UIViewController) -> CGRect? {
        guard let view = controller.viewIfLoaded, let window = view.window else { return nil }

        var content = view.bounds.inset(by: view.safeAreaInsets)
        content = view.convert(content, to: nil)
        content = content.intersection(window.bounds)
        return area(content) > 0 ? content : nil
    }

    /// 0...1.
    private static func coverage(of visible: CGRect, in content: CGRect?) -> CGFloat {
        guard let content = content else { return 0 }
        let contentArea = area(content)
        guard contentArea > 0 else { return 0 }
        return min(1.0, area(visible.intersection(content)) / contentArea)
    }

    /// Depth-first; skips hidden or transparent subtrees. Does not descend into a web view: its
    /// internals are thousands of nodes and hold no separate web content.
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

    /// Measures `controller`'s view tree now; empty when not in a window. Only visible WKWebViews (and
    /// subclasses) count: SFSafariViewController and ASWebAuthenticationSession have none in the app's
    /// tree, and UIWebView is not one.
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

        // Replaced on WKWebView only. Where it does not override a selector, the original is UIView's.
        let willMoveSelector = #selector(UIView.willMove(toWindow:))
        let willMove: @convention(block) (UIView, UIWindow?) -> Void = { webView, newWindow in
            // Before the move, while still where the user saw it.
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

    /// Idempotent; a no-op where WebKit is not loaded. Independent of
    /// NRFeatureFlag_WebViewInstrumentation: adds no navigation delegate, network or supportability
    /// instrumentation.
    static func installWindowObservers() {
        _ = installObservers
    }

    /// The controller whose root view is `view`, if any.
    private static func controllerOwning(_ view: UIView) -> UIViewController? {
        guard let controller = view.next as? UIViewController, controller.viewIfLoaded === view else { return nil }
        return controller
    }

    /// Credits a web view to every ancestor controller with a visit in progress (embedded child and
    /// embedding screen alike), each against its own content area.
    private static func noteWebView(_ webView: UIView) {
        guard liveLock.withLock({ liveAccumulators }) > 0, Thread.isMainThread else { return }
        guard let visible = visibleRectInWindow(webView) else { return }

        var node: UIView? = webView
        while let current = node {
            if let owner = controllerOwning(current), let presence = presence(on: owner) {
                presence.add(NRMAWebViewMeasurement(
                    containsWebView: true, largestCoverage: coverage(of: visible, in: contentAreaInWindow(owner))))
            }
            node = current.superview
        }
    }
}

#endif
