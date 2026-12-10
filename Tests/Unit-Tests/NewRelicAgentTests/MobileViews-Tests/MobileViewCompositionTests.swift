//
//  MobileViewCompositionTests.swift
//  NewRelicAgent
//
//  containsWebView, isFullScreenWebView, isTopLevelView: schema output, plus the SwiftUI cases
//  (a WKWebView in a UIViewRepresentable; hosting controllers in the parent chain).
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
import SwiftUI
import WebKit
@testable import NewRelic

private struct WebRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { WKWebView(frame: .zero) }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct WebScreen: View {
    var body: some View {
        WebRepresentable().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct NativeScreen: View {
    var body: some View {
        VStack {
            Text("Checkout")
            Button("Pay") {}
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct BannerScreen: View {
    var body: some View {
        VStack(spacing: 0) {
            Color.clear
            WebRepresentable().frame(height: 120)
        }
    }
}

final class MobileViewCompositionTests: XCTestCase {

    private var window: UIWindow!

    override func setUp() {
        super.setUp()
        NRMAWebViewPresence.installWindowObservers()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.isHidden = false
    }

    override func tearDown() {
        window.rootViewController = nil
        window.isHidden = true
        window = nil
        super.tearDown()
    }

    private func record(composition: NRViewComposition?, custom: [String: Any]? = nil) -> [String: Any] {
        MobileViewRecord(viewName: "CheckoutView",
                         viewClass: "MyApp.CheckoutView",
                         instanceId: "instance-1",
                         framework: .uiKit,
                         composition: composition,
                         custom: custom).attributes()
    }

    // MARK: - Schema

    // Automatic producers always write all three, false included, so `WHERE containsWebView IS false`
    // matches native screens.
    func testANativeVisitWritesAllThreeAsBooleans() {
        let attrs = record(composition: NRViewComposition(containsWebView: false,
                                                          isFullScreenWebView: false,
                                                          isTopLevelView: true))

        XCTAssertEqual(attrs["containsWebView"] as? NSNumber, NSNumber(value: false))
        XCTAssertEqual(attrs["isFullScreenWebView"] as? NSNumber, NSNumber(value: false))
        XCTAssertEqual(attrs["isTopLevelView"] as? NSNumber, NSNumber(value: true))
        // CFBoolean, not 0/1, so JSON gets true/false.
        XCTAssertTrue(CFGetTypeID(attrs["containsWebView"] as CFTypeRef) == CFBooleanGetTypeID())
    }

    func testAFullScreenWebViewImpliesContainsWebView() {
        let attrs = record(composition: NRViewComposition(containsWebView: false,
                                                          isFullScreenWebView: true,
                                                          isTopLevelView: true))

        XCTAssertEqual(attrs["containsWebView"] as? Bool, true)
        XCTAssertEqual(attrs["isFullScreenWebView"] as? Bool, true)
    }

    // Manual view: the agent never saw the screen.
    func testNoCompositionOmitsAllThree() {
        let attrs = record(composition: nil)

        XCTAssertNil(attrs["containsWebView"])
        XCTAssertNil(attrs["isFullScreenWebView"])
        XCTAssertNil(attrs["isTopLevelView"])
    }

    func testCustomAttributesCannotOverrideThem() {
        let attrs = record(composition: NRViewComposition(containsWebView: false,
                                                          isFullScreenWebView: false,
                                                          isTopLevelView: false),
                           custom: ["containsWebView": true, "isTopLevelView": true, "isFullScreenWebView": true])

        XCTAssertEqual(attrs["containsWebView"] as? Bool, false)
        XCTAssertEqual(attrs["isFullScreenWebView"] as? Bool, false)
        XCTAssertEqual(attrs["isTopLevelView"] as? Bool, false)
    }

    func testCustomAttributesDropTheKeysOnAManualView() {
        let attrs = record(composition: nil, custom: ["containsWebView": true])
        XCTAssertNil(attrs["containsWebView"])
    }

    // NRMAMobileViewTracker sets its measured composition on the record it builds.
    func testAUIKitRecordCarriesTheComposition() {
        var record = MobileViewRecord(viewName: "WebViewController",
                                      viewClass: nil,
                                      instanceId: "instance-1",
                                      framework: .uiKit)
        record.composition = NRViewComposition(containsWebView: true,
                                               isFullScreenWebView: true,
                                               isTopLevelView: false)

        let attrs = record.attributes()
        XCTAssertEqual(attrs["containsWebView"] as? Bool, true)
        XCTAssertEqual(attrs["isFullScreenWebView"] as? Bool, true)
        XCTAssertEqual(attrs["isTopLevelView"] as? Bool, false)
    }

    func testAManualRecordOmitsAllThree() {
        let record = NRMAViewContext.manualRecord(name: "Route",
                                                  viewClass: nil,
                                                  uiFramework: nil,
                                                  instanceId: "instance-1",
                                                  previousView: nil,
                                                  previousViewInstanceId: nil,
                                                  customAttrs: nil)

        XCTAssertNil(record.attributes()["containsWebView"])
    }

    // MARK: - SwiftUI representables

    private func host<V: View>(_ view: V) -> UIHostingController<V> {
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        return host
    }

    private func visit(_ controller: UIViewController) -> NRMAWebViewPresence {
        NRMAWebViewPresence.beginVisit(for: controller)
        return NRMAWebViewPresence.endVisit(for: controller)
    }

    func testASwiftUIScreenWrappingAWebViewIsFullScreen() {
        let presence = visit(host(WebScreen()))

        XCTAssertTrue(presence.containsWebView)
        XCTAssertTrue(presence.isFullScreenWebView)
    }

    func testASwiftUIScreenWithAWebBannerContainsAWebView() {
        let presence = visit(host(BannerScreen()))

        XCTAssertTrue(presence.containsWebView)
        XCTAssertFalse(presence.isFullScreenWebView)
    }

    func testASwiftUIScreenWithNoWebViewReportsNeither() {
        let presence = visit(host(NativeScreen()))

        XCTAssertFalse(presence.containsWebView)
        XCTAssertFalse(presence.isFullScreenWebView)
    }

    // MARK: - isTopLevelView with SwiftUI hosts

    // A NavigationStack destination's host sits in a navigation controller's slot.
    func testAHostInANavigationStackIsTopLevel() {
        let destination = UIHostingController(rootView: NativeScreen())
        _ = UINavigationController(rootViewController: destination)

        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(destination))
    }

    // A representable's controller inside an unreported host (content only SwiftUI's own types, so
    // the resolver names nothing): the host is transparent; the stack decides.
    func testAUIKitChildOfAnUnreportedHostIsPlacedByTheStackAboveIt() {
        let child = embedChild(in: UIHostingController(rootView: AnyView(Text("just text"))))

        XCTAssertTrue(NRMAMobileViewTracker.isTopLevelController(child))
    }

    // Inside a host that resolves to an app screen, the child is part of that screen.
    func testAUIKitChildOfAReportedHostIsNotTopLevel() {
        let child = embedChild(in: UIHostingController(rootView: NativeScreen()))

        XCTAssertFalse(NRMAMobileViewTracker.isTopLevelController(child))
    }

    private func embedChild<Content: View>(in host: UIHostingController<Content>) -> UIViewController {
        _ = UINavigationController(rootViewController: host)
        let child = UIViewController()
        host.addChild(child)
        host.view.addSubview(child.view)
        child.didMove(toParent: host)
        return child
    }

    // A SwiftUI card embedded in a UIKit screen is part of that screen.
    func testAHostEmbeddedInAUIKitScreenIsNotTopLevel() {
        let screen = UIViewController()
        let card = UIHostingController(rootView: NativeScreen())
        screen.addChild(card)
        screen.view.addSubview(card.view)
        card.didMove(toParent: screen)

        XCTAssertFalse(NRMAMobileViewTracker.isTopLevelController(card))
    }
}
