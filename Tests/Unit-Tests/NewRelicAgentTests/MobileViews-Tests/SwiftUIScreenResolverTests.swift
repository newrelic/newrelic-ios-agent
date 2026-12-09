//
//  SwiftUIScreenResolverTests.swift
//  NewRelicAgent
//
//  SwiftUIScreenResolver decides whether a UIHostingController is a screen and what it is called,
//  which is what lets SwiftUI MobileViews be collected without `.NRMobileView(...)`.
//
//  A runtime probe of NRTestApp showed dynamic hosts erase their content type: a NavigationView push
//  is `UIHostingController<RootView>`, a NavigationStack destination
//  `NavigationStackHostingController<AnyView>`, a sheet `PresentationHostingController<AnyView>`, a
//  TabView tab a bare `TabHostingController`. Only the statically-typed app root keeps a real name, so
//  viewName must come from reflecting through the erasure box, not from the class name.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
import SwiftUI
@testable import NewRelic

// MARK: - Fixtures
//
// Internal (not private) so they reflect like app views: "Agent_Tests.CheckoutScreen". A private type
// reflects as "Agent_Tests.(unknown context at $…).X"; that form has its own tests.

struct CheckoutScreen: View {
    var body: some View { Text("checkout") }
}

struct ProductScreen: View {
    var body: some View { Text("product") }
}

/// Private on purpose: reproduces the "(unknown context at $…)" reflected name.
private struct PrivateSettingsScreen: View {
    var body: some View { Text("settings") }
}

/// A navigation route. The associated value lets tests prove it never reaches `viewName`.
enum TestRoute {
    case listing(id: String)
    case tour
}

/// A `ViewModifier`, not a `View`, so the route's carrier is not mistaken for the screen. Mirrors how
/// `ParameterizedLazyView` holds the route as a plain child.
struct RouteCarryingModifier: ViewModifier {
    let route: TestRoute
    func body(content: Content) -> some View { content }
}

/// Stand-in for the agent's `NRMobileViewModifier`. Suppression matches the type name, so a type with
/// this name exercises the same path; it does not prove the real modifier is detected.
struct NRMobileViewModifier: ViewModifier {
    func body(content: Content) -> some View { content }
}

/// Stand-in for SwiftUI's `LazyView<Content>` (`.popover` content), matched by name like SwiftUI's
/// other private wrappers. It stores a closure, so the destination exists only as the generic
/// parameter: the probe saw `.popover` report nothing for
/// `SwiftUI.LazyView<NRTestApp.(unknown context at $105e08e98).PopoverDetailView>`.
struct LazyView<Content: View>: View {
    let build: () -> Content
    var body: some View { build() }
}

/// Stand-in for `ParameterizedLazyView<Route, Content>` from `navigationDestination(for:)`. Same
/// closure problem; the probe found `SwiftUI.ParameterizedLazyView<NRTestApp.NavItem, NRTestApp.NavItemDetailView>`.
struct ParameterizedLazyView<Route, Content: View>: View {
    let build: (Route) -> Content
    var body: some View { Text("lazy") }
}

/// An app whose screen is a NavigationStack (TCA's SyncUps, isowords): the root is built in `body`, so
/// this enclosing type is the only app type the agent can reach.
@available(iOS 16, tvOS 16, *)
struct StackAppScreen: View {
    @State var path: [Int]
    init(path: [Int] = []) { _path = State(initialValue: path) }

    var body: some View {
        NavigationStack(path: $path) {
            StackListScreen()
                .navigationDestination(for: Int.self) { _ in StackDetailScreen() }
        }
    }
}

struct StackListScreen: View {
    var body: some View { List { Text("row") } }
}

struct StackDetailScreen: View {
    var body: some View { Text("detail") }
}

/// A top-level TabView with untagged tabs, whose tab hosts store nothing nameable.
struct TabsAppScreen: View {
    var body: some View {
        TabView {
            Text("first").tabItem { Text("1") }
            Text("second").tabItem { Text("2") }
        }
    }
}

/// Stands in for SwiftUI's private host subclasses (`NavigationStackHostingController`,
/// `TabHostingController`, `PresentationHostingController`). It reproduces the two traits a HomeSearch
/// run found that silenced automatic collection app-wide:
///  1. It is a subclass, so `UIHostingController`'s `host` / `_rootView` are reachable only via
///     `superclassMirror`, not `Mirror.children`.
///  2. Its own nil `pendingContent: AnyView?` still satisfies `is any View` (Optional is a View when
///     Wrapped is), so breadth-first search reaches this decoy before the real root.
/// Over AnyView because every erasing idiom the probe saw produced an AnyView host.
@available(iOS 13, tvOS 13, *)
final class StubNavigationStackHostingController: UIHostingController<AnyView> {
    /// Nil and declared first, like the real decoy.
    private var pendingContent: AnyView?
}

@available(iOS 13, tvOS 13, *)
final class SwiftUIScreenResolverTests: XCTestCase {

    // MARK: - Name resolution through type erasure

    // The decisive case: NavigationStack destinations and sheets arrive as AnyView hosts.
    func testResolvesConcreteViewTypeThroughAnyView() {
        let host = UIHostingController(rootView: AnyView(CheckoutScreen()))

        let identity = SwiftUIScreenResolver.screenIdentity(for: host)

        XCTAssertEqual(identity?.viewName, "CheckoutScreen")
    }

    // Matches the UIKit producer's demangledName(of:fullName: true). Suffix only: the test module
    // name is incidental.
    func testResolvedViewClassIsModuleQualified() {
        let host = UIHostingController(rootView: AnyView(CheckoutScreen()))

        let identity = SwiftUIScreenResolver.screenIdentity(for: host)

        XCTAssertTrue(identity?.viewClass.hasSuffix(".CheckoutScreen") == true,
                      "expected a module-qualified name, got \(identity?.viewClass ?? "nil")")
    }

    // The "(unknown context at $…)" address changes per build; left in, one screen would get a new
    // viewName every release.
    func testStripsCompilerContextFromPrivateTypeNames() {
        let host = UIHostingController(rootView: AnyView(PrivateSettingsScreen()))

        let identity = SwiftUIScreenResolver.screenIdentity(for: host)

        XCTAssertEqual(identity?.viewName, "PrivateSettingsScreen")
    }

    // Same path as erased hosts, so viewName does not depend on the presenting idiom.
    func testResolvesConcreteViewTypeWithoutErasure() {
        let host = UIHostingController(rootView: ProductScreen())

        let identity = SwiftUIScreenResolver.screenIdentity(for: host)

        XCTAssertEqual(identity?.viewName, "ProductScreen")
    }

    // App modifiers (.padding(), .navigationTitle()) wrap screens in SwiftUI generics; never report
    // "ModifiedContent".
    func testLooksPastSwiftUIModifierWrappers() {
        let host = UIHostingController(rootView: AnyView(CheckoutScreen().padding()))

        let identity = SwiftUIScreenResolver.screenIdentity(for: host)

        XCTAssertEqual(identity?.viewName, "CheckoutScreen")
    }

    // MARK: - SwiftUI's private hosting-controller subclasses
    //
    // Regression that made automatic collection emit nothing in a real app; see
    // StubNavigationStackHostingController.

    func testResolvesScreenOnAHostingControllerSubclass() {
        let host = StubNavigationStackHostingController(rootView: AnyView(CheckoutScreen()))

        let identity = SwiftUIScreenResolver.screenIdentity(for: host)

        XCTAssertEqual(identity?.viewName, "CheckoutScreen",
                       "the root view of a UIHostingController subclass is reachable only through "
                       + "superclassMirror; without it every SwiftUI navigation idiom resolves to nothing")
    }

    func testNilOptionalViewPropertyIsNotMistakenForTheRootView() {
        let host = StubNavigationStackHostingController(rootView: AnyView(ProductScreen()))

        let identity = SwiftUIScreenResolver.screenIdentity(for: host)

        XCTAssertEqual(identity?.viewName, "ProductScreen")
    }

    // MARK: - Naming from route / tag enums
    //
    // In HomeSearch the screen's view struct is not in the host's stored graph: a tab host holds only
    // its tag enum, a `navigationDestination` host a `ParameterizedLazyView` plus the route. Requiring a
    // `View` app type named nothing app-wide; an app-module enum in the graph is the identity present.

    func testNamesScreenFromRouteEnumWhenNoAppViewTypeIsStored() {
        let host = UIHostingController(
            rootView: AnyView(Text("lazy destination")
                .modifier(RouteCarryingModifier(route: .listing(id: "L-1006")))))

        let identity = SwiftUIScreenResolver.screenIdentity(for: host)

        XCTAssertEqual(identity?.viewName, "TestRoute.listing")
    }

    // Cardinality guard: naming after the value would mint a viewName per listing.
    func testRouteAssociatedValuesNeverReachTheViewName() {
        let host = UIHostingController(
            rootView: AnyView(Text("lazy destination")
                .modifier(RouteCarryingModifier(route: .listing(id: "L-1006")))))

        let name = SwiftUIScreenResolver.screenIdentity(for: host)?.viewName ?? ""

        XCTAssertFalse(name.contains("L-1006"), "associated values must not reach viewName, got \(name)")
    }

    // A payload-free case has no Mirror children, so it reflects differently.
    func testNamesScreenFromRouteCaseWithoutAssociatedValue() {
        let host = UIHostingController(
            rootView: AnyView(Text("lazy destination")
                .modifier(RouteCarryingModifier(route: .tour))))

        XCTAssertEqual(SwiftUIScreenResolver.screenIdentity(for: host)?.viewName, "TestRoute.tour")
    }

    func testStoredAppViewTypeWinsOverRouteEnum() {
        let host = UIHostingController(
            rootView: AnyView(CheckoutScreen()
                .modifier(RouteCarryingModifier(route: .listing(id: "L-1006")))))

        XCTAssertEqual(SwiftUIScreenResolver.screenIdentity(for: host)?.viewName, "CheckoutScreen")
    }

    // MARK: - Unresolvable screens emit nothing (precision over coverage: no placeholder viewName)

    func testReturnsNilWhenContentIsOnlySwiftUIPrimitives() {
        let host = UIHostingController(rootView: AnyView(Text("just text")))

        XCTAssertNil(SwiftUIScreenResolver.screenIdentity(for: host))
    }

    // MARK: - Agent-injected types are never screens
    //
    // Session Replay's MaskedContainerView / NRConditionalMaskView appear inside real host class names.

    func testIgnoresAgentInjectedWrapperTypes() {
        let host = UIHostingController(
            rootView: AnyView(MaskedContainerView(EnvironmentValues()) { Text("x") }))

        XCTAssertNil(SwiftUIScreenResolver.screenIdentity(for: host))
    }

    // MARK: - Modifier suppression
    //
    // `.NRMobileView(...)` wins where present (explicit name, custom attributes); the automatic
    // producer must stand down or the screen reports twice.

    func testSuppressesHostAlreadyCarryingTheMobileViewModifier() {
        let host = UIHostingController(
            rootView: AnyView(CheckoutScreen().modifier(NRMobileViewModifier())))

        XCTAssertNil(SwiftUIScreenResolver.screenIdentity(for: host),
                     "a host instrumented with .NRMobileView must be left to the modifier")
    }

    // MARK: - Navigation participation
    //
    // Only hosts in a navigation role are screens. Hosts also exist at sub-screen granularity (a
    // navigation title's Text gets UIHostingController<MaskedContainerView<Text>>).

    func testDetachedHostIsNotAScreen() {
        let host = UIHostingController(rootView: AnyView(CheckoutScreen()))

        XCTAssertFalse(SwiftUIScreenResolver.isNavigationParticipating(host))
    }

    func testChildOfNavigationControllerIsAScreen() {
        let host = UIHostingController(rootView: AnyView(CheckoutScreen()))
        _ = UINavigationController(rootViewController: host)

        XCTAssertTrue(SwiftUIScreenResolver.isNavigationParticipating(host))
    }

    func testChildOfTabBarControllerIsAScreen() {
        let host = UIHostingController(rootView: AnyView(CheckoutScreen()))
        let tabs = UITabBarController()
        tabs.viewControllers = [host]

        XCTAssertTrue(SwiftUIScreenResolver.isNavigationParticipating(host))
    }

    // A sheet is presented, not a child. Tested via the pure form because a real presentation never
    // completes in a scene-less test bundle; AutoInstrumentedDemoView's sheet covers it in-app.
    func testPresentedHostIsAScreen() {
        XCTAssertTrue(SwiftUIScreenResolver.isNavigationParticipating(parent: nil,
                                                                     presenter: UIViewController()))
    }

    func testHostWithNoParentAndNoPresenterIsNotAScreen() {
        XCTAssertFalse(SwiftUIScreenResolver.isNavigationParticipating(parent: nil, presenter: nil))
    }

    // SwiftUI gives decorative sub-hosts a plain UIViewController parent.
    func testChildOfPlainViewControllerIsNotAScreen() {
        XCTAssertFalse(SwiftUIScreenResolver.isNavigationParticipating(parent: UIViewController(),
                                                                      presenter: nil))
    }

    // MARK: - Naming a lazily-built destination from its wrapper's generic parameter
    //
    // `navigationDestination(for:)` and `.popover` content is a lazy wrapper holding a closure, so the
    // type exists only as a generic parameter. NRTestApp's NavItemDetailView,
    // AutoStackDestinationScreen and PopoverDetailView were on screen with zero events.

    func testNamesScreenFromParameterizedLazyViewGenericParameter() {
        let host = UIHostingController(
            rootView: AnyView(ParameterizedLazyView { (_: TestRoute) in CheckoutScreen() }))

        XCTAssertEqual(SwiftUIScreenResolver.screenIdentity(for: host)?.viewName, "CheckoutScreen")
    }

    func testNamesScreenFromLazyViewGenericParameter() {
        let host = UIHostingController(rootView: AnyView(LazyView { CheckoutScreen() }))

        XCTAssertEqual(SwiftUIScreenResolver.screenIdentity(for: host)?.viewName, "CheckoutScreen")
    }

    // NRTestApp routes on `NavItem` (struct) and AutoInstrumentedDemoView on `String`, which the
    // route/tag fallback cannot name.
    func testNamesScreenFromLazyDestinationWithNonEnumRoute() {
        let host = UIHostingController(
            rootView: AnyView(ParameterizedLazyView { (_: String) in ProductScreen() }))

        XCTAssertEqual(SwiftUIScreenResolver.screenIdentity(for: host)?.viewName, "ProductScreen")
    }

    func testStoredAppViewTypeWinsOverLazyDestinationGeneric() {
        let host = UIHostingController(
            rootView: AnyView(CheckoutScreen().modifier(RouteCarryingModifier(route: .tour))))

        XCTAssertEqual(SwiftUIScreenResolver.screenIdentity(for: host)?.viewName, "CheckoutScreen")
    }

    // MARK: - Lazy destination generic: what must NOT be named

    // A closure with `if` compiles to `_ConditionalContent<A, B>`, which cannot say which branch is
    // showing; naming it would credit the first-written branch.
    func testConditionalLazyDestinationIsNotNamed() {
        XCTAssertNil(SwiftUIScreenResolver.lazyDestinationTypeName(
            from: "SwiftUI.ParameterizedLazyView<MyApp.Route, SwiftUI._ConditionalContent<MyApp.A, MyApp.B>>"))
    }

    // The stack-root path may name a conditional with exactly one app-type branch (the only one that
    // can hold the stack). Elsewhere a conditional stays unnamed.
    func testLazyConditionalWithOneAppBranchIsNamedOnlyWhenAsked() {
        let name = "SwiftUI.LazyView<SwiftUI._ConditionalContent<SwiftUI.EmptyView, MyApp.AppView>>"
        XCTAssertNil(SwiftUIScreenResolver.lazyDestinationTypeName(from: name))
        XCTAssertEqual(SwiftUIScreenResolver.lazyDestinationTypeName(from: name, acceptingSoleAppBranch: true),
                       "MyApp.AppView")
    }

    func testLazyConditionalWithTwoAppBranchesIsNeverNamed() {
        XCTAssertNil(SwiftUIScreenResolver.lazyDestinationTypeName(
            from: "SwiftUI.LazyView<SwiftUI._ConditionalContent<MyApp.A, MyApp.B>>", acceptingSoleAppBranch: true))
    }

    // `if / else if / else` nests conditionals.
    func testLazyConditionalBranchesAreReadThroughNesting() {
        XCTAssertEqual(SwiftUIScreenResolver.lazyDestinationTypeName(
            from: "SwiftUI.LazyView<SwiftUI._ConditionalContent<SwiftUI._ConditionalContent<SwiftUI.EmptyView, SwiftUI.Text>, MyApp.AppView>>",
            acceptingSoleAppBranch: true), "MyApp.AppView")
    }

    // A lazy SwiftUI primitive (e.g. a navigation title's Text) is decoration.
    func testLazyDestinationOverSwiftUIPrimitiveIsNotNamed() {
        XCTAssertNil(SwiftUIScreenResolver.lazyDestinationTypeName(from: "SwiftUI.LazyView<SwiftUI.Text>"))
    }

    // Contains the wrapper's name but its last generic argument is the modifier; a substring match
    // would name every such screen "SomeModifier".
    func testModifiedContentWrappingALazyViewIsNotItselfALazyDestination() {
        XCTAssertNil(SwiftUIScreenResolver.lazyDestinationTypeName(
            from: "SwiftUI.ModifiedContent<SwiftUI.ParameterizedLazyView<MyApp.Route, MyApp.Screen>, SwiftUI.ClearNavigationContextModifier>"))
    }

    // A generic route's inner comma must not split the arguments.
    func testLazyDestinationSplitsGenericArgumentsAtTopLevelOnly() {
        XCTAssertEqual(SwiftUIScreenResolver.lazyDestinationTypeName(
            from: "SwiftUI.ParameterizedLazyView<Swift.Dictionary<Swift.String, Swift.Int>, MyApp.Screen>"),
                       "MyApp.Screen")
    }

    func testLazyDestinationStripsCompilerContextFromViewName() {
        let host = UIHostingController(rootView: AnyView(LazyView { PrivateSettingsScreen() }))

        XCTAssertEqual(SwiftUIScreenResolver.screenIdentity(for: host)?.viewName, "PrivateSettingsScreen")
    }

    // MARK: - Foreign modules are not app screens

    // A TabView tab's content is in SwiftUI's attribute graph, out of reflection's reach, so the
    // route/tag scan named every tab after the first foreign enum it hit, the imported C type
    // `__C.CoreSystem.CoreSystem`, making tabs indistinguishable.
    func testImportedCTypesAreNotAppModuleTypes() {
        XCTAssertFalse(SwiftUIScreenResolver.isAppModuleType("__C.CoreSystem.CoreSystem"))
    }

    func testAppleFrameworkTypesAreNotAppModuleTypes() {
        XCTAssertFalse(SwiftUIScreenResolver.isAppModuleType("UIKit.UIUserInterfaceStyle"))
        XCTAssertFalse(SwiftUIScreenResolver.isAppModuleType("Foundation.ComparisonResult"))
        XCTAssertFalse(SwiftUIScreenResolver.isAppModuleType("CoreGraphics.CGLineCap"))
    }

    // Modularised apps keep screens in packages / frameworks, which must still count.
    func testAppAndThirdPartyModuleTypesAreAppModuleTypes() {
        XCTAssertTrue(SwiftUIScreenResolver.isAppModuleType("MyApp.TestRoute"))
        XCTAssertTrue(SwiftUIScreenResolver.isAppModuleType("DesignSystem.Route"))
    }

    // The route scan reaches several acceptable enums; without preferring the app's own module the
    // winner is breadth-first order. Tested on the predicate because a test bundle cannot host a
    // second module: both fixtures would be "Agent_Tests" and pass on traversal order alone.
    func testAppsOwnModuleIsDistinguishedFromALinkedModule() {
        let previous = SwiftUIScreenResolver.mainBundleModule
        SwiftUIScreenResolver.mainBundleModule = "MyApp"
        defer { SwiftUIScreenResolver.mainBundleModule = previous }

        XCTAssertTrue(SwiftUIScreenResolver.isMainBundleModuleType("MyApp.TestRoute"))
        XCTAssertFalse(SwiftUIScreenResolver.isMainBundleModuleType("DesignSystem.Route"))
    }

    // MARK: - Hosts owned by .NRMobileView
    //
    // The marker check only sees a modifier stored in the graph (call site: `Screen().NRMobileView()`).
    // Inside the computed `body` it is never stored, so host and modifier both reported, the second
    // under a `ModifiedContent<…>` name. The modifier now claims its host at runtime.

    func testHostClaimedByTheModifierIsNotAnAutomaticScreen() {
        let host = UIHostingController(rootView: AnyView(CheckoutScreen()))
        _ = UINavigationController(rootViewController: host)
        XCTAssertNotNil(SwiftUIScreenResolver.automaticScreen(for: host), "precondition: an unclaimed host resolves")

        SwiftUIScreenResolver.claimForModifier(host)

        XCTAssertNil(SwiftUIScreenResolver.automaticScreen(for: host),
                     "a host whose content carries .NRMobileView must be left to the modifier")
    }

    func testClaimingIgnoresControllersThatAreNotSwiftUIHosts() {
        let controller = UIViewController()

        SwiftUIScreenResolver.claimForModifier(controller)

        XCTAssertFalse(SwiftUIScreenResolver.isClaimedByModifier(controller))
    }

    // At a call site the modifier's `self` is the screen.
    func testModifierDefaultNameIsTheAppTypeAtACallSite() {
        XCTAssertEqual(SwiftUIScreenResolver.modifierDefaultName(for: CheckoutScreen.self), "CheckoutScreen")
    }

    // Inside `body` it is the built modifier chain; observed as a ~1.5 KB
    // `ModifiedContent<ModifiedContent<…ScrollView<…` viewName.
    func testModifierDefaultNameIsNilForASwiftUIModifierChain() {
        let chain = ScrollView { Text("x") }.padding().navigationBarTitle("t")

        XCTAssertNil(SwiftUIScreenResolver.modifierDefaultName(for: type(of: chain)))
    }

    func testModifierDefaultNameIsNilForAWrappedAppView() {
        let wrapped = CheckoutScreen().padding()

        XCTAssertNil(SwiftUIScreenResolver.modifierDefaultName(for: type(of: wrapped)),
                     "the leading type is SwiftUI's; naming is left to the host lookup")
    }

    // Without a default name the modifier takes its host's, and that host may carry the modifier
    // visibly, so this lookup must not stop at the marker as automatic resolution does.
    func testIdentityIgnoringTheModifierNamesAnInstrumentedHost() {
        let host = UIHostingController(
            rootView: AnyView(CheckoutScreen().modifier(NRMobileViewModifier())))

        XCTAssertEqual(SwiftUIScreenResolver.screenIdentity(for: host, ignoringModifier: true)?.viewName,
                       "CheckoutScreen")
    }

    // MARK: - viewClass stability

    // viewClass once kept the address viewName dropped, changing every launch (observed:
    // "NRTestApp.(unknown context at $103c6ce48).SheetDetailView"). IDD §6.1 wants a stable name.
    func testViewClassHasNoBuildSpecificCompilerContext() {
        let host = UIHostingController(rootView: AnyView(PrivateSettingsScreen()))

        let viewClass = SwiftUIScreenResolver.screenIdentity(for: host)?.viewClass ?? ""

        XCTAssertFalse(viewClass.contains("unknown context"),
                       "viewClass must not carry a build-specific address, got \(viewClass)")
        XCTAssertEqual(viewClass, "Agent_Tests.PrivateSettingsScreen")
    }

    // MARK: - Conditional content

    // `if`/`else` compiles to `_ConditionalContent`, holding the active branch in a `Storage` enum,
    // not a View; pruning to View values stopped the walk there. Common at the window root (SyncUps:
    // `if isTesting { EmptyView() } else { AppView(...) }`).
    func testResolvesTheActiveBranchOfConditionalContent() {
        let showCheckout = ProcessInfo.processInfo.environment["NR_NO_SUCH_VARIABLE"] != nil
        let host = UIHostingController(rootView: AnyView(Group {
            if showCheckout { CheckoutScreen() } else { ProductScreen() }
        }))

        XCTAssertEqual(SwiftUIScreenResolver.screenIdentity(for: host)?.viewName, "ProductScreen")
    }

    // MARK: - A NavigationStack's root screen
    //
    // The stack root's host (a NavigationStackHostingController, first child of the stack's navigation
    // controller) appears/disappears on push/pop, but stores only
    // `_VariadicView.Tree<_VStackLayout, _VariadicView_Children>`; the root view lives in the view
    // graph. So the home screen was never reported, and screens opened from it took whatever was last
    // reported as referrer. The root is named after the enclosing host's app type instead.
    //
    // Needs a real window: the stack's controllers are built only at layout.

    @available(iOS 16, tvOS 16, *)
    private func hostingHierarchy<Content: View>(_ content: Content) -> (UIWindow, [UIViewController]) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: content)
        window.makeKeyAndVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        return (window, descendants(of: window.rootViewController!))
    }

    /// `controller` and all its children, depth first.
    private func descendants(of controller: UIViewController) -> [UIViewController] {
        [controller] + controller.children.flatMap(descendants(of:))
    }

    @available(iOS 16, tvOS 16, *)
    private func stackHosts(in controllers: [UIViewController]) -> [UIViewController] {
        controllers.filter { String(describing: type(of: $0)).hasPrefix("NavigationStackHostingController") }
    }

    func testNavigationStackRootIsNamedAfterTheEnclosingView() throws {
        guard #available(iOS 16, tvOS 16, *) else { throw XCTSkip("NavigationStack needs iOS 16") }
        let (window, controllers) = hostingHierarchy(StackAppScreen())
        defer { window.isHidden = true }

        let root = try XCTUnwrap(stackHosts(in: controllers).first, "the stack's root host was never built")
        XCTAssertEqual(SwiftUIScreenResolver.automaticScreen(for: root)?.viewName, "StackAppScreen")
    }

    // The SyncUps shape: enclosing view behind a stored conditional.
    func testNavigationStackRootIsNamedThroughConditionalContent() throws {
        guard #available(iOS 16, tvOS 16, *) else { throw XCTSkip("NavigationStack needs iOS 16") }
        let isTesting = ProcessInfo.processInfo.environment["NR_NO_SUCH_VARIABLE"] != nil
        let (window, controllers) = hostingHierarchy(AnyView(Group {
            if isTesting { EmptyView() } else { StackAppScreen() }
        }))
        defer { window.isHidden = true }

        let root = try XCTUnwrap(stackHosts(in: controllers).first, "the stack's root host was never built")
        XCTAssertEqual(SwiftUIScreenResolver.automaticScreen(for: root)?.viewName, "StackAppScreen")
    }

    // The shape the real app had: a SwiftUI `App` window root stores WindowGroup content as a
    // `LazyView` closure, so the type is only a generic parameter (SyncUps:
    // `LazyView<_ConditionalContent<EmptyView, AppView>>`). Conditionals are normally unnameable, but
    // this host contains the stack and only the app-type branch can.
    func testNavigationStackRootIsNamedThroughALazyConditionalWindowRoot() throws {
        guard #available(iOS 16, tvOS 16, *) else { throw XCTSkip("NavigationStack needs iOS 16") }
        let isTesting = ProcessInfo.processInfo.environment["NR_NO_SUCH_VARIABLE"] != nil
        let content: () -> _ConditionalContent<EmptyView, StackAppScreen> = {
            isTesting ? ViewBuilder.buildEither(first: EmptyView()) : ViewBuilder.buildEither(second: StackAppScreen())
        }
        let (window, controllers) = hostingHierarchy(AnyView(LazyView(build: content)))
        defer { window.isHidden = true }

        let root = try XCTUnwrap(stackHosts(in: controllers).first, "the stack's root host was never built")
        XCTAssertEqual(SwiftUIScreenResolver.automaticScreen(for: root)?.viewName, "StackAppScreen")
    }

    // Only the root borrows a name; a pushed destination keeps its own.
    func testPushedDestinationKeepsItsOwnName() throws {
        guard #available(iOS 16, tvOS 16, *) else { throw XCTSkip("NavigationStack needs iOS 16") }
        let (window, controllers) = hostingHierarchy(StackAppScreen(path: [1]))
        defer { window.isHidden = true }

        let hosts = stackHosts(in: controllers)
        XCTAssertEqual(hosts.count, 2, "expected the root and one pushed destination")
        let destination = try XCTUnwrap(hosts.last)
        XCTAssertEqual(SwiftUIScreenResolver.automaticScreen(for: destination)?.viewName, "StackDetailScreen")
    }

    // An enclosing host that is itself reported (here pushed in UIKit) already spans the root; naming
    // the root too would double-report.
    func testNavigationStackRootInsideAReportedScreenIsNotReported() throws {
        guard #available(iOS 16, tvOS 16, *) else { throw XCTSkip("NavigationStack needs iOS 16") }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let outer = UIHostingController(rootView: StackAppScreen())
        window.rootViewController = UINavigationController(rootViewController: outer)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        XCTAssertEqual(SwiftUIScreenResolver.automaticScreen(for: outer)?.viewName, "StackAppScreen")

        let root = try XCTUnwrap(stackHosts(in: descendants(of: outer)).first, "the stack's root host was never built")
        XCTAssertNil(SwiftUIScreenResolver.automaticScreen(for: root))
    }

    // A first tab is also a first child; only a navigation controller's root borrows the enclosing
    // name, or one tab of many would get it.
    func testFirstTabDoesNotBorrowTheEnclosingName() throws {
        guard #available(iOS 16, tvOS 16, *) else { throw XCTSkip("needs iOS 16") }
        let (window, controllers) = hostingHierarchy(TabsAppScreen())
        defer { window.isHidden = true }

        let tabs = controllers.filter { $0.parent.map { String(describing: type(of: $0)).contains("TabBarController") } ?? false }
        XCTAssertFalse(tabs.isEmpty, "the TabView's tab controllers were never built")
        for tab in tabs {
            XCTAssertNotEqual(SwiftUIScreenResolver.automaticScreen(for: tab)?.viewName, "TabsAppScreen")
        }
    }

    // MARK: - Applies only to SwiftUI hosts (UIKit screens stay with the UIKit producer)

    func testPlainViewControllerIsNotASwiftUIHost() {
        XCTAssertFalse(SwiftUIScreenResolver.isSwiftUIHost(UIViewController()))
    }

    func testHostingControllerIsASwiftUIHost() {
        XCTAssertTrue(SwiftUIScreenResolver.isSwiftUIHost(UIHostingController(rootView: Text("x"))))
    }
}
