//
//  NRMAMobileViewTrackerTests.swift
//  NewRelicAgent
//
//  The two questions the UIKit producer asks before it opens a visit for a controller: is this a
//  class that is never a screen, and is the controller's view actually on screen.
//
//  The second exists because UIKit's viewDidAppear: does not mean "the user can see this". A child
//  controller parked off-screen -- ExpensesTracker's side-menu drawer, constrained to leading =
//  -width until it is opened -- receives viewDidAppear: along with its parent. It was reported as
//  one 66-second visit per Home visit while the user saw it for about a second, and as the most
//  recent appearance it became the referrer of the next tab switch.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
import UIKit
@testable import NewRelic

// A customer's own container: a plain UIViewController that embeds children.
@objc(NRMATestDashboardContainer) final class NRMATestDashboardContainer: UIViewController {}

// A customer's navigation controller subclass -- the norm in real apps, not the exception.
@objc(NRMATestAppNavigationController) final class NRMATestAppNavigationController: UINavigationController {}

final class NRMAMobileViewTrackerTests: XCTestCase {

    private var window: UIWindow!
    private var root: UIViewController!

    override func setUp() {
        super.setUp()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        // A window is hidden until shown, and a hidden window hides everything in it -- which would make
        // every "not on screen" case below pass for the wrong reason.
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

    /// A child whose view sits at `frame` in the root's coordinate space.
    private func child(at frame: CGRect) -> UIViewController {
        let child = UIViewController()
        root.addChild(child)
        child.view.frame = frame
        root.view.addSubview(child.view)
        child.didMove(toParent: root)
        return child
    }

    // MARK: - Visibility

    func testAControllerFillingTheWindowIsOnScreen() {
        XCTAssertTrue(NRMAMobileViewTracker.isControllerViewOnScreen(root))
    }

    func testAChildInsideTheWindowIsOnScreen() {
        XCTAssertTrue(NRMAMobileViewTracker.isControllerViewOnScreen(child(at: CGRect(x: 0, y: 400, width: 400, height: 400))))
    }

    // The drawer: parked entirely to the left of the window.
    func testAChildParkedOffScreenIsNotOnScreen() {
        XCTAssertFalse(NRMAMobileViewTracker.isControllerViewOnScreen(child(at: CGRect(x: -280, y: 0, width: 280, height: 800))))
    }

    // Half-open drawer, or a card peeking in: any visible area counts.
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

    // The logout confirmation in ExpensesTracker was reported as a 10-second visit named
    // "UIAlertController". An alert interrupts a screen; it is not one.
    func testAlertControllerIsNotAScreen() {
        XCTAssertTrue(NRMAMobileViewTracker.shouldSkipViewName("UIAlertController"))
    }

    // WebKit attaches Screen Time's controllers inside every WKWebView. Observed in NRTestApp: each visit
    // to its web view screen was followed by an "STWebpageController" visit that became the next screen's
    // previousView.
    func testScreenTimeWebControllersAreNotScreens() {
        XCTAssertTrue(NRMAMobileViewTracker.shouldSkipViewName("STWebpageController"))
        XCTAssertTrue(NRMAMobileViewTracker.shouldSkipViewName("STWebRemoteViewController"))
    }

    func testAnAppControllerIsStillAScreen() {
        XCTAssertFalse(NRMAMobileViewTracker.shouldSkipViewName("CheckoutViewController"))
    }

    // MARK: - isTopLevelView

    @discardableResult
    private func embed(_ child: UIViewController, in parent: UIViewController) -> UIViewController {
        parent.addChild(child)
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)
        return child
    }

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

    // A presented controller has no parent; a presented navigation stack's root has only the stack.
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

    // ExpensesTracker's Home: a screen that embeds a UITabBarController and a side-menu drawer. The tabs
    // are screens -- they sit in a tab container's slots -- while the drawer is part of Home.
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
