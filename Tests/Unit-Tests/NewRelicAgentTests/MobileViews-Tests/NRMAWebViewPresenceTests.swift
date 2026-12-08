//
//  NRMAWebViewPresenceTests.swift
//  NewRelicAgent
//
//  containsWebView / isFullScreenWebView on MobileView events: what counts as a visible web view, the
//  content area its coverage is measured against, and the accumulation across a visit that lets a web
//  view added or expanded after viewDidAppear: still count.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
import UIKit
import WebKit
import ObjectiveC
@testable import NewRelic

final class NRMAWebViewPresenceTests: XCTestCase {

    private var window: UIWindow!
    private var screen: UIViewController!

    override func setUp() {
        super.setUp()
        NRMAWebViewPresence.installWindowObservers()

        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        // A hidden window hides everything in it, which would make every "not visible" case pass for the
        // wrong reason.
        window.isHidden = false
        screen = UIViewController()
        window.rootViewController = screen
        screen.view.frame = window.bounds
        screen.view.layoutIfNeeded()
    }

    override func tearDown() {
        // Any visit a failed test left open would keep the observer's fast path off for the rest.
        _ = NRMAWebViewPresence.endVisit(for: screen)
        window.rootViewController = nil
        window.isHidden = true
        window = nil
        screen = nil
        super.tearDown()
    }

    @discardableResult
    private func webView(at frame: CGRect, in parent: UIView) -> WKWebView {
        let webView = WKWebView(frame: frame, configuration: WKWebViewConfiguration())
        parent.addSubview(webView)
        return webView
    }

    /// The screen's content area in its own view's coordinates. The bundle runs hosted, so a window's
    /// root controller gets the device's real status-bar inset; geometry is laid out from this rather than
    /// assumed.
    private func contentRect() -> CGRect {
        screen.view.bounds.inset(by: screen.view.safeAreaInsets)
    }

    private func child(at frame: CGRect, of parent: UIViewController) -> UIViewController {
        let child = UIViewController()
        parent.addChild(child)
        child.view.frame = frame
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)
        return child
    }

    private func visit(of controller: UIViewController) -> NRMAWebViewPresence {
        NRMAWebViewPresence.beginVisit(for: controller)
        return NRMAWebViewPresence.endVisit(for: controller)
    }

    // MARK: - Native screens

    func testANativeScreenReportsNoWebView() {
        let label = UILabel(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        screen.view.addSubview(label)

        let presence = visit(of: screen)

        XCTAssertFalse(presence.containsWebView)
        XCTAssertFalse(presence.isFullScreenWebView)
    }

    func testAControllerWithNoVisitReportsNoWebView() {
        webView(at: window.bounds, in: screen.view)

        let presence = NRMAWebViewPresence.endVisit(for: screen)

        XCTAssertFalse(presence.containsWebView)
        XCTAssertFalse(presence.isFullScreenWebView)
        XCTAssertFalse(NRMAWebViewPresence.endVisit(for: nil).containsWebView)
    }

    // MARK: - Full-screen web views

    func testAWebViewFillingTheScreenIsFullScreen() {
        webView(at: window.bounds, in: screen.view)

        let presence = visit(of: screen)

        XCTAssertTrue(presence.containsWebView)
        XCTAssertTrue(presence.isFullScreenWebView)
    }

    // The web view starts below a 200 pt bar: under 80% of the view, but all of the content area.
    // Measured against the view it would miss the threshold; against the content area it is the whole
    // screen.
    func testAWebViewBelowABarIsMeasuredAgainstTheContentArea() {
        screen.additionalSafeAreaInsets = UIEdgeInsets(top: 200, left: 0, bottom: 0, right: 0)
        screen.view.layoutIfNeeded()
        let content = contentRect()
        XCTAssertLessThan(content.size.height / screen.view.bounds.size.height, NRMAWebViewPresence.fullScreenCoverage,
                          "precondition: the web view is under 80% of the whole view")

        webView(at: content, in: screen.view)

        // A nil content area reads as zero height, as CGRectNull's did.
        XCTAssertEqual(NRMAWebViewPresence.contentAreaInWindow(screen)?.size.height ?? 0, content.size.height,
                       accuracy: 0.5)
        XCTAssertTrue(visit(of: screen).isFullScreenWebView)
    }

    // NRTestApp's WebViewController shape, inside a real navigation controller, on an iPad-sized
    // landscape window.
    func testAWebViewUnderARealNavigationBarIsFullScreenInLandscapeIPad() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1366, height: 1024))
        window.isHidden = false
        let web = UIViewController()
        let nav = UINavigationController(rootViewController: web)
        window.rootViewController = nav
        nav.view.layoutIfNeeded()
        let webView = self.webView(at: .zero, in: web.view)
        webView.frame = web.view.bounds.inset(by: web.view.safeAreaInsets)

        let presence = visit(of: web)

        XCTAssertTrue(presence.containsWebView)
        XCTAssertTrue(presence.isFullScreenWebView)
        window.rootViewController = nil
        window.isHidden = true
    }

    // MARK: - Embedded web content

    func testASmallBannerIsWebContentButNotFullScreen() {
        webView(at: CGRect(x: 0, y: 600, width: 400, height: 200), in: screen.view)

        let presence = visit(of: screen)

        XCTAssertTrue(presence.containsWebView)
        XCTAssertFalse(presence.isFullScreenWebView)
    }

    // Four quarter-screen web views cover the whole screen between them, but the threshold applies to one.
    func testSeveralSmallWebViewsDoNotAddUpToFullScreen() {
        let content = contentRect()
        let quarter = content.size.height / 4
        for i in 0..<4 {
            webView(at: CGRect(x: 0, y: content.origin.y + quarter * CGFloat(i), width: 400, height: quarter),
                    in: screen.view)
        }

        let measurement = NRMAWebViewPresence.measureWebViews(in: screen)
        XCTAssertTrue(measurement.containsWebView)
        XCTAssertEqual(measurement.largestCoverage, 0.25, accuracy: 0.001)
        XCTAssertFalse(visit(of: screen).isFullScreenWebView)
    }

    func testTheThresholdIsEightyPercentOfTheContentArea() {
        let content = contentRect()
        var frame = content
        frame.size.height = floor(content.size.height * 0.79)
        let webView = self.webView(at: frame, in: screen.view)
        XCTAssertFalse(visit(of: screen).isFullScreenWebView, "79%")

        frame.size.height = ceil(content.size.height * 0.80)
        webView.frame = frame
        XCTAssertTrue(visit(of: screen).isFullScreenWebView, "80%")
    }

    // MARK: - Web content inside a child controller

    func testAParentEmbeddingAFullSizeWebChildIsFullScreen() {
        let child = self.child(at: CGRect(x: 0, y: 0, width: 400, height: 720), of: screen)
        webView(at: child.view.bounds, in: child.view)

        NRMAWebViewPresence.beginVisit(for: screen)
        NRMAWebViewPresence.beginVisit(for: child)
        let childPresence = NRMAWebViewPresence.endVisit(for: child)
        let parentPresence = NRMAWebViewPresence.endVisit(for: screen)

        XCTAssertTrue(parentPresence.containsWebView)
        XCTAssertTrue(parentPresence.isFullScreenWebView, "90% of the parent's content area")
        XCTAssertTrue(childPresence.isFullScreenWebView)
        XCTAssertFalse(NRMAMobileViewTracker.isTopLevelController(child))
    }

    // The parent shows web content, but only through a half-height child. The child's own event is
    // measured against the child, which the web view fills.
    func testEachControllerIsMeasuredAgainstItsOwnContentArea() {
        let child = self.child(at: CGRect(x: 0, y: 400, width: 400, height: 400), of: screen)
        webView(at: child.view.bounds, in: child.view)

        let parent = visit(of: screen)
        let own = visit(of: child)

        XCTAssertTrue(parent.containsWebView)
        XCTAssertFalse(parent.isFullScreenWebView)
        XCTAssertTrue(own.isFullScreenWebView)
    }

    // MARK: - Changes during the visit

    // Added after the visit opened: the window-move observer credits it, with no further sample taken.
    func testAWebViewAddedDuringTheVisitIsCounted() {
        NRMAWebViewPresence.beginVisit(for: screen)
        XCTAssertFalse(NRMAWebViewPresence.measureWebViews(in: screen).containsWebView, "precondition: none at appear")

        let webView = self.webView(at: CGRect(x: 0, y: 0, width: 400, height: 800), in: screen.view)
        // Gone again before the visit ends; it was still on screen during it.
        webView.removeFromSuperview()

        let presence = NRMAWebViewPresence.endVisit(for: screen)
        XCTAssertTrue(presence.containsWebView)
        XCTAssertTrue(presence.isFullScreenWebView)
    }

    // The disappear sample (viewWillDisappear: in the tracker) sees the expanded size.
    func testAWebViewExpandedDuringTheVisitIsFullScreen() {
        let webView = self.webView(at: CGRect(x: 0, y: 600, width: 400, height: 200), in: screen.view)
        NRMAWebViewPresence.beginVisit(for: screen)

        webView.frame = window.bounds
        NRMAWebViewPresence.sample(screen)
        webView.frame = CGRect(x: 0, y: 600, width: 400, height: 200)

        XCTAssertTrue(NRMAWebViewPresence.endVisit(for: screen).isFullScreenWebView)
    }

    // Removing the expanded web view samples it on the way out of the window.
    func testAnExpandedWebViewIsSampledAsItLeavesTheWindow() {
        let webView = self.webView(at: CGRect(x: 0, y: 600, width: 400, height: 200), in: screen.view)
        NRMAWebViewPresence.beginVisit(for: screen)

        webView.frame = window.bounds
        webView.removeFromSuperview()

        XCTAssertTrue(NRMAWebViewPresence.endVisit(for: screen).isFullScreenWebView)
    }

    func testNothingIsCreditedToAControllerWithNoVisitInProgress() {
        webView(at: window.bounds, in: screen.view)
        NRMAWebViewPresence.sample(screen)

        XCTAssertFalse(NRMAWebViewPresence.endVisit(for: screen).containsWebView)
    }

    // Two producers reporting one controller -- two .NRMobileView modifiers in one host -- share the
    // accumulator; the first to end must not take it away from the second.
    func testNestedVisitsShareOneAccumulator() {
        NRMAWebViewPresence.beginVisit(for: screen)
        NRMAWebViewPresence.beginVisit(for: screen)
        let webView = self.webView(at: window.bounds, in: screen.view)

        XCTAssertTrue(NRMAWebViewPresence.endVisit(for: screen).containsWebView)
        webView.removeFromSuperview()
        XCTAssertTrue(NRMAWebViewPresence.endVisit(for: screen).containsWebView)
        XCTAssertFalse(NRMAWebViewPresence.endVisit(for: screen).containsWebView, "detached")
    }

    // MARK: - Web views that do not count

    func testAHiddenWebViewIsIgnored() {
        webView(at: window.bounds, in: screen.view).isHidden = true
        XCTAssertFalse(visit(of: screen).containsWebView)
    }

    func testAWebViewInsideAHiddenContainerIsIgnored() {
        let container = UIView(frame: window.bounds)
        container.isHidden = true
        screen.view.addSubview(container)
        webView(at: container.bounds, in: container)

        XCTAssertFalse(visit(of: screen).containsWebView)
    }

    func testATransparentWebViewIsIgnored() {
        webView(at: window.bounds, in: screen.view).alpha = 0
        XCTAssertFalse(visit(of: screen).containsWebView)
    }

    func testAWebViewOutsideTheWindowIsIgnored() {
        webView(at: CGRect(x: 400, y: 0, width: 400, height: 800), in: screen.view)
        XCTAssertFalse(visit(of: screen).containsWebView)
    }

    // Scrolled out of a clipping scroll view: inside the window's bounds geometrically, but not visible.
    func testAWebViewClippedAwayByItsScrollViewIsIgnored() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        scroll.contentSize = CGSize(width: 400, height: 2000)
        screen.view.addSubview(scroll)
        webView(at: CGRect(x: 0, y: 1000, width: 400, height: 300), in: scroll)

        XCTAssertFalse(visit(of: screen).containsWebView)

        scroll.contentOffset = CGPoint(x: 0, y: 900)
        XCTAssertTrue(visit(of: screen).containsWebView)
    }

    func testAControllerNotInAWindowHasNoWebView() {
        let detached = UIViewController()
        webView(at: CGRect(x: 0, y: 0, width: 400, height: 800), in: detached.view)

        XCTAssertFalse(NRMAWebViewPresence.measureWebViews(in: detached).containsWebView)
        XCTAssertNil(NRMAWebViewPresence.contentAreaInWindow(detached))
    }

    // MARK: - References, flags, cost

    func testTheAgentKeepsNoReferenceToAWebView() {
        weak var weakWebView: WKWebView?
        autoreleasepool {
            NRMAWebViewPresence.beginVisit(for: screen)
            let webView = self.webView(at: window.bounds, in: screen.view)
            weakWebView = webView
            NRMAWebViewPresence.sample(screen)
            webView.removeFromSuperview()
        }
        // WebKit itself lets go of a removed web view on a later run loop turn.
        var turn = 0
        while turn < 20 && weakWebView != nil {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            turn += 1
        }
        XCTAssertNil(weakWebView)
        XCTAssertTrue(NRMAWebViewPresence.endVisit(for: screen).containsWebView)
    }

    func testTheAgentKeepsNoReferenceToAControllerMidVisit() {
        weak var weakController: UIViewController?
        autoreleasepool {
            let controller = UIViewController()
            weakController = controller
            webView(at: CGRect(x: 0, y: 0, width: 100, height: 100), in: controller.view)
            NRMAWebViewPresence.beginVisit(for: controller)
        }
        XCTAssertNil(weakController)
    }

    // Detection is Mobile Views' own: with web view instrumentation off it still works, and installing it
    // does not install that instrumentation's WKWebView initializer.
    func testDetectionIsIndependentOfWebViewInstrumentation() {
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_WebViewInstrumentation)
        guard let initMethod = class_getInstanceMethod(WKWebView.self,
                                                       #selector(WKWebView.init(frame:configuration:))) else {
            return XCTFail("WKWebView has no -initWithFrame:configuration:")
        }
        let before = method_getImplementation(initMethod)

        NRMAWebViewPresence.installWindowObservers()
        webView(at: window.bounds, in: screen.view)

        XCTAssertTrue(visit(of: screen).isFullScreenWebView)
        XCTAssertEqual(method_getImplementation(initMethod), before)
    }

    // A deep native hierarchy: what a visit's appear or disappear sample costs.
    func testMeasuringADeepHierarchyIsCheap() {
        let root: UIView = screen.view
        var parent = root
        for i in 0..<1000 {
            let view = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
            // Half nested, half siblings: deep and wide.
            (i % 2 != 0 ? parent : root).addSubview(view)
            if i % 2 == 0 { parent = view }
        }
        webView(at: CGRect(x: 0, y: 0, width: 400, height: 100), in: parent)

        let iterations = 200
        let start = CACurrentMediaTime()
        for _ in 0..<iterations {
            XCTAssertTrue(NRMAWebViewPresence.measureWebViews(in: screen).containsWebView)
        }
        let perSampleMs = (CACurrentMediaTime() - start) * 1000.0 / Double(iterations)
        NSLog("NRMAWebViewPresence.measureWebViews, 1000-view hierarchy: %.3f ms per sample", perSampleMs)
        // Loose: an unoptimized simulator build on a shared CI host. The budget on device is 1 ms a visit.
        XCTAssertLessThan(perSampleMs, 5.0)
    }
}
