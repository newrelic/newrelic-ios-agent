//
//  NRMAMobileViewTrackerTests.swift
//  NewRelicAgent
//
//  Before opening a visit the UIKit producer asks: is this class never a screen, and is the view
//  actually on screen? The latter because viewDidAppear: is not "visible": ExpensesTracker's
//  off-screen side-menu drawer (leading = -width until opened) got viewDidAppear: with its parent,
//  was reported as a 66s visit per Home visit, and became the next tab switch's referrer.
//  Also isTopLevelView placement.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
import UIKit
@testable import NewRelic

// A customer's own container: a plain UIViewController that embeds children.
@objc(NRMATestDashboardContainer) final class NRMATestDashboardContainer: UIViewController {}

// A customer's navigation subclass (the norm in real apps).
@objc(NRMATestAppNavigationController) final class NRMATestAppNavigationController: UINavigationController {}

final class NRMAMobileViewTrackerTests: XCTestCase {

    private var window: UIWindow!
    private var root: UIViewController!

    override func setUp() {
        super.setUp()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        // Otherwise the hidden window makes every "not on screen" case pass for the wrong reason.
        window.isHidden = false
        root = UIViewController()
        root.view.frame = window.bounds
        window.addSubview(root.view)
    }

    override func tearDown() {
        root.view.removeFromSuperview()
        root = nil
        window = nil
        super.tearDown()
    }

    /// A child of `root` at `frame` in root's coordinates.
    private func child(at frame: CGRect) -> UIViewController {
        let child = UIViewController()
        child.view.frame = frame
        return embed(child, in: root)
    }

    @discardableResult
    private func embed(_ child: UIViewController, in parent: UIViewController) -> UIViewController {
        parent.addChild(child)
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)
        return child
    }

    // MARK: - Visibility

    func testAControllerFillingTheWindowIsOnScreen() {
        XCTAssertTrue(NRMAMobileViewTracker.isControllerViewOnScreen(root))
    }

    func testAChildInsideTheWindowIsOnScreen() {
        XCTAssertTrue(NRMAMobileViewTracker.isControllerViewOnScreen(child(at: CGRect(x: 0, y: 400, width: 400, height: 400))))
    }

    // The drawer, parked left of the window.
    func testAChildParkedOffScreenIsNotOnScreen() {
        XCTAssertFalse(NRMAMobileViewTracker.isControllerViewOnScreen(child(at: CGRect(x: -280, y: 0, width: 280, height: 800))))
    }

    // Any visible area counts (half-open drawer, peeking card).
    func testAChildPartlyInsideTheWindowIsOnScreen() {
        XCTAssertTrue(NRMAMobileViewTracker.isControllerViewOnScreen(child(at: CGRect(x: -140, y: 0, width: 280, height: 800))))
    }

    func testAHiddenChildIsNotOnScreen() {
        let child = self.child(at: CGRect(x: 0, y: 0, width: 400, height: 400))
        child.view.isHidden = true
        XCTAssertFalse(NRMAMobileViewTracker.isControllerViewOnScreen(child))
    }

    func testAChildInsideAHiddenContainerIsNotOnScreen() {
        let child = self.child(at: CGRect(x: 0, y: 0, width: 400, height: 400))
        root.view.isHidden = true
        XCTAssertFalse(NRMAMobileViewTracker.isControllerViewOnScreen(child))
    }

    func testAControllerWithNoWindowIsNotOnScreen() {
        let detached = UIViewController()
        _ = detached.view
        XCTAssertFalse(NRMAMobileViewTracker.isControllerViewOnScreen(detached))
    }

    // MARK: - Classes that are never screens

    // ExpensesTracker's logout alert was reported as a 10s "UIAlertController" visit.
    func testAlertControllerIsNotAScreen() {
        XCTAssertTrue(NRMAMobileViewTracker.shouldSkipViewName("UIAlertController"))
    }

    // WebKit attaches Screen Time controllers inside every WKWebView; in NRTestApp an
    // "STWebpageController" visit followed each web view visit and became the next previousView.
    func testScreenTimeWebControllersAreNotScreens() {
        XCTAssertTrue(NRMAMobileViewTracker.shouldSkipViewName("STWebpageController"))
        XCTAssertTrue(NRMAMobileViewTracker.shouldSkipViewName("STWebRemoteViewController"))
    }

    func testAnAppControllerIsStillAScreen() {
        XCTAssertFalse(NRMAMobileViewTracker.shouldSkipViewName("CheckoutViewController"))
    }

    // MARK: - isTopLevelView

    func testAPushedScreenIsTopLevel() {
        let root = UIViewController()
        let pushed = UIViewController()
        let nav = UINavigationController(rootViewController: root)
        nav.pushViewController(pushed, animated: false)

        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(root))
        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(pushed))
    }

    func testATabRootIsTopLevel() {
        let first = UIViewController()
        let inStack = UIViewController()
        let tabs = UITabBarController()
        tabs.viewControllers = [first, UINavigationController(rootViewController: inStack)]

        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(first))
        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(inStack))
    }

    func testASplitViewColumnIsTopLevel() {
        let primary = UIViewController()
        let secondary = UIViewController()
        let split = UISplitViewController()
        split.viewControllers = [primary, secondary]

        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(primary))
        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(secondary))
    }

    // No parent, or only a presented navigation stack.
    func testAModalRootIsTopLevel() {
        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(UIViewController()))

        let root = UIViewController()
        _ = UINavigationController(rootViewController: root)
        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(root))
    }

    func testAPageIsTopLevel() {
        let page = UIViewController()
        let pager = UIPageViewController(transitionStyle: .scroll,
                                         navigationOrientation: .horizontal,
                                         options: nil)
        pager.setViewControllers([page], direction: .forward, animated: false, completion: nil)

        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(page))
    }

    func testAChildEmbeddedWithAddChildIsNotTopLevel() {
        let card = embed(UIViewController(), in: root)
        XCTAssertFalse(NRMAMobileViewTracker.isTopLevelController(card))
    }

    func testAChildOfACustomersContainerIsNotTopLevel() {
        let container = NRMATestDashboardContainer()
        let card = embed(UIViewController(), in: container)
        let nested = embed(UIViewController(), in: card)

        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(container))
        XCTAssertFalse(NRMAMobileViewTracker.isTopLevelController(card))
        XCTAssertFalse(NRMAMobileViewTracker.isTopLevelController(nested))
    }

    func testAScreenInACustomersNavigationSubclassIsTopLevel() {
        let root = UIViewController()
        _ = NRMATestAppNavigationController(rootViewController: root)
        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(root))
    }

    // ExpensesTracker's Home embeds a UITabBarController and a drawer: tabs fill container slots
    // (screens); the drawer is part of Home.
    func testATabInsideAScreensEmbeddedTabBarIsTopLevelButItsDrawerIsNot() {
        let home = NRMATestDashboardContainer()
        _ = NRMATestAppNavigationController(rootViewController: home)
        let dashboard = UIViewController()
        let tabs = UITabBarController()
        tabs.viewControllers = [dashboard]
        embed(tabs, in: home)
        let sideMenu = embed(UIViewController(), in: home)

        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(home))
        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(dashboard))
        XCTAssertFalse(NRMAMobileViewTracker.isTopLevelController(sideMenu))
    }
}
