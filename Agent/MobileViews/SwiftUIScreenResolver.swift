//
//  SwiftUIScreenResolver.swift
//  Agent
//
//  Decides whether a SwiftUI hosting controller is a screen and what it is called. Hosting
//  controllers are UIViewControllers, so `NRMAMobileViewTracker` already observes their lifecycle;
//  it excludes them by class-name prefix (`excludedViewClassPrefixes`) unless this resolver vouches.
//
//  The class name cannot supply `viewName`: on iOS 27 every dynamically presented host erases its
//  content type (only the app root keeps it), so the type is recovered from inside the erasure box:
//
//    NavigationView push          UIHostingController<RootView>
//    NavigationStack destination  NavigationStackHostingController<AnyView>
//    sheet / cover                PresentationHostingController<AnyView>
//    TabView tab                  TabHostingController          (no generic parameter)
//    app root                     UIHostingController<AppRootView>
//
//  A host is a screen only if it is navigation-participating AND its content type resolves:
//  hosts also exist below screen granularity (a navigation title's Text gets one). An unresolved
//  type emits nothing rather than a placeholder `viewName`, which would pollute every aggregate on
//  view name; `SwiftUIScreenResolverTests` asserts the unwrap so a SwiftUI storage change is caught.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import Foundation
#if canImport(UIKit) && canImport(SwiftUI) && !os(watchOS)
import UIKit
import SwiftUI

internal struct SwiftUIScreenIdentity {
    /// Simple type name, e.g. "CheckoutScreen".
    let viewName: String
    /// Module-qualified, e.g. "MyApp.CheckoutScreen", matching the UIKit producer's
    /// `NRMAMobileViewTracker.demangledName(of:fullName: true)`.
    let viewClass: String
}

internal enum SwiftUIScreenResolver {

    // MARK: - Tuning
    //
    // Walks run on the main thread inside viewDidAppear:, so each is bounded by depth and node count.
    // Real content sits a few nodes from the root, so the bounds are generous.

    private static let maxDepth = 12
    private static let maxNodes = 256

    /// On iOS 27 the root view is two hops away (controller → `host` → `AnyView`).
    private static let rootSearchMaxDepth = 4
    private static let rootSearchMaxNodes = 128

    /// The route scan cannot prune to the view chain (a route is not a view), hence larger bounds.
    private static let routeSearchMaxDepth = 10
    private static let routeSearchMaxNodes = 512

    // MARK: - Is this a SwiftUI host?

    /// Any SwiftUI hosting controller (`UIHostingController`, `NavigationStack…`, `Presentation…`,
    /// `TabHostingController`). Matched by name because the set of classes differs by OS version.
    internal static func isSwiftUIHost(_ controller: UIViewController) -> Bool {
        String(describing: type(of: controller)).contains("HostingController")
    }

    // MARK: - Is it navigated to?

    /// True when the host is a child of a navigation/tab container or was presented modally. This
    /// keeps decorative hosts (e.g. a navigation title's) out.
    internal static func isNavigationParticipating(_ controller: UIViewController) -> Bool {
        isNavigationParticipating(parent: controller.parent,
                                  presenter: controller.presentingViewController)
    }

    /// The rule on its inputs, so tests can cover the modal branch: `presentingViewController` is
    /// readonly and a real presentation cannot complete in a test bundle with no active scene.
    internal static func isNavigationParticipating(parent: UIViewController?,
                                                  presenter: UIViewController?) -> Bool {
        // Sheets, covers and popovers are presented, not children.
        if presenter != nil { return true }

        guard let parent = parent else { return false }
        return isNavigationContainer(parent)
    }

    internal static func isNavigationContainer(_ controller: UIViewController) -> Bool {
        if controller is UINavigationController || controller is UITabBarController { return true }

        // SwiftUI's private containers do not inherit from UIKit's: UIKitNavigationController backs
        // NavigationView/NavigationStack; UIKitTabBarController and TabHostingController back TabView.
        let name = String(describing: type(of: controller))
        return name.contains("NavigationController")
            || name.contains("TabBarController")
            || name.contains("TabHostingController")
    }

    // MARK: - What is it called?

    /// The host's screen identity, or `nil` (emit nothing) when its content is only SwiftUI/agent
    /// types, the type cannot be recovered, or it carries `.NRMobileView(...)`. Does not check
    /// navigation participation; `automaticScreen` composes the two.
    ///
    /// `ignoringModifier`: for the modifier naming itself after a host that may visibly carry it
    /// (`Screen().padding().NRMobileView()`). `acceptingSoleAppBranch`: see `stackRootIdentity`.
    internal static func screenIdentity(for controller: UIViewController,
                                        ignoringModifier: Bool = false,
                                        acceptingSoleAppBranch: Bool = false) -> SwiftUIScreenIdentity? {
        guard let root = rootViewValue(of: controller) else { return nil }

        let outcome = resolveContentType(from: root, stopAtModifier: !ignoringModifier,
                                         acceptingSoleAppBranch: acceptingSoleAppBranch)
        // The modifier carries a name and attributes this resolver cannot know; reporting the host
        // too would double-count the screen.
        if outcome.isExplicitlyInstrumented { return nil }

        if let qualified = outcome.qualifiedTypeName {
            return identity(forQualifiedName: qualified)
        }

        // The only identity for a `navigationDestination(for:)` destination or `.popover` body,
        // neither of which stores its view.
        if let destination = outcome.lazyDestinationTypeName {
            return identity(forQualifiedName: destination)
        }

        // Last resort when no app view type is stored: a tab host holds only its tag; a lazy
        // destination may be an unnameable `_ConditionalContent<A, B>` with its route alongside; a
        // screen whose body is a NavigationStack leaves only the stack's inner content in the host.
        return routeIdentity(from: root)
    }

    // MARK: - Route / tag identity

    /// Names a screen after the shallowest app-module enum reachable from its content (a route or
    /// tab tag). Case name only: associated values (`TestRoute.listing(id: "L-1006")`) would mint a
    /// new `viewName` per value.
    private static func routeIdentity(from root: Any) -> SwiftUIScreenIdentity? {
        var queue: [(value: Any, depth: Int)] = [(root, 0)]
        var visited = 0

        // This scan reaches foreign enums in quantity, so first-match would be an accident of
        // traversal order: the app's own module wins, a linked package's enum is only a fallback.
        var fromOtherModule: String?

        while !queue.isEmpty {
            let (value, depth) = queue.removeFirst()
            visited += 1
            if visited > routeSearchMaxNodes { break }

            let mirror = Mirror(reflecting: value)
            let qualified = String(reflecting: type(of: value))

            if mirror.displayStyle == .enum,
               isAppModuleType(qualified),
               let caseName = enumCaseName(of: value, mirror: mirror) {
                // Shaped like a qualified type name so `simpleName` strips the module as usual.
                let qualifiedCase = qualified + "." + caseName

                if isMainBundleModuleType(qualified) {
                    return identity(forQualifiedName: qualifiedCase)
                }
                if fromOtherModule == nil { fromOtherModule = qualifiedCase }
            }

            guard depth < routeSearchMaxDepth else { continue }
            for child in mirror.children {
                queue.append((child.value, depth + 1))
            }
        }

        guard let fallback = fromOtherModule else { return nil }
        return identity(forQualifiedName: fallback)
    }

    /// A case with associated values reflects as one child labelled with the case name; one without
    /// has no children and is read from its description, truncated at "(" so no value survives.
    private static func enumCaseName(of value: Any, mirror: Mirror) -> String? {
        if let label = mirror.children.first?.label, !label.isEmpty {
            return label
        }
        let described = String(describing: value)
        let name = described.prefix { $0 != "(" }
        return name.isEmpty ? nil : String(name)
    }

    // MARK: - Reflection

    /// The host's root view: the first `View` found by shallow BFS. iOS 27's `UIHostingController`
    /// has no `rootView` stored property, and the one it has (`host`) has been renamed before.
    ///
    /// - The root lives on `UIHostingController`, but every erasing host is a subclass and
    ///   `Mirror.children` shows only the immediate class, so `superclassMirror` must be walked.
    /// - `Optional: View where Wrapped: View`, so a nil optional passes `is any View`.
    ///   `NavigationStackHostingController.pendingContent` (normally nil) is reached before the
    ///   inherited root and must be skipped.
    private static func rootViewValue(of controller: UIViewController) -> Any? {
        var queue: [(value: Any, depth: Int)] = [(controller, 0)]
        var visited = 0

        while !queue.isEmpty {
            let (value, depth) = queue.removeFirst()
            visited += 1
            if visited > rootSearchMaxNodes { return nil }

            let mirror = Mirror(reflecting: value)

            if depth > 0, value is any View, !isNilOptional(mirror) { return value }
            guard depth < rootSearchMaxDepth else { continue }

            for child in mirror.children {
                queue.append((child.value, depth + 1))
            }
            var superclass = mirror.superclassMirror
            while let superMirror = superclass {
                for child in superMirror.children {
                    queue.append((child.value, depth + 1))
                }
                superclass = superMirror.superclassMirror
            }
        }
        return nil
    }

    private static func isNilOptional(_ mirror: Mirror) -> Bool {
        mirror.displayStyle == .optional && mirror.children.isEmpty
    }

    private struct ContentTypeOutcome {
        var qualifiedTypeName: String?
        /// Separate so a stored app view always outranks a type read from a generic parameter.
        var lazyDestinationTypeName: String?
        var isExplicitlyInstrumented = false
    }

    /// Finds the app's view type past erasure boxes (`AnyView` → `AnyViewStorage<T>` → `T`) and
    /// modifiers (`ModifiedContent<Content, Modifier>` → `Content`).
    ///
    /// Descends only into `View`s plus the erasure/conditional storage hops. That pruning is required
    /// for correctness: a blind walk reaches sibling hosting views, a back-reference to the controller
    /// and presentation bookkeeping (any of which can lead to another screen's type), and buries the
    /// real content past the node budget.
    ///
    /// Runs to completion rather than stopping at the first app view, because the `.NRMobileView`
    /// marker sits in the modifier position, after the content it wraps.
    private static func resolveContentType(from root: Any, stopAtModifier: Bool,
                                           acceptingSoleAppBranch: Bool = false) -> ContentTypeOutcome {
        var outcome = ContentTypeOutcome()
        var queue: [(value: Any, depth: Int)] = [(root, 0)]
        var visited = 0

        while !queue.isEmpty {
            let (value, depth) = queue.removeFirst()
            if depth > maxDepth { continue }
            visited += 1
            if visited > maxNodes { break }

            let qualified = String(reflecting: type(of: value))

            // Matched on type names: a ViewModifier is never descended into, but it appears in the
            // enclosing ModifiedContent's generic parameters.
            if stopAtModifier, isExplicitInstrumentationMarker(qualified) {
                outcome.isExplicitlyInstrumented = true
                return outcome
            }

            // A lazy wrapper is never itself the screen (that would report "LazyView<MyApp.Detail>");
            // the type it builds exists only in its generic parameters.
            if let destination = lazyDestinationTypeName(from: qualified,
                                                         acceptingSoleAppBranch: acceptingSoleAppBranch) {
                if outcome.lazyDestinationTypeName == nil {
                    outcome.lazyDestinationTypeName = destination
                }
            } else if outcome.qualifiedTypeName == nil, isAppViewType(qualified, value: value) {
                // BFS: the shallowest app type wins, so a screen embedding another reports as itself.
                outcome.qualifiedTypeName = qualified
            }

            for child in Mirror(reflecting: value).children {
                let childName = String(reflecting: type(of: child.value))
                guard child.value is any View
                        || isErasureStorage(childName)
                        || isConditionalStorage(childName) else { continue }
                queue.append((child.value, depth + 1))
            }
        }

        return outcome
    }

    /// `AnyView`'s content box is a class, not a view; without this hop every erased screen (every
    /// NavigationStack destination and sheet) would dead-end.
    private static func isErasureStorage(_ qualifiedName: String) -> Bool {
        qualifiedName.contains("AnyViewStorage")
    }

    /// `if`/`else` compiles to `_ConditionalContent`, whose `Storage` enum holds only the branch on
    /// screen, so descending is safe (unlike its generic parameters). Needed for window roots such as
    /// SyncUps' `if isTesting { EmptyView() } else { AppView(...) }`.
    private static func isConditionalStorage(_ qualifiedName: String) -> Bool {
        qualifiedName.contains("_ConditionalContent<") && qualifiedName.hasSuffix(">.Storage")
    }

    // MARK: - Type classification

    /// The module this file compiles into, so agent types are excluded even in a repackaged build.
    private static let agentModule: String = {
        let own = String(reflecting: SwiftUIScreenIdentity.self)
        return own.components(separatedBy: ".").first ?? "NewRelic"
    }()

    /// Platform modules, which never contain app screens. A denylist because app screens may live in
    /// any module. `__C` (C/ObjC imports) matters most: a TabView tab's content is out of
    /// reflection's reach, so the route scan walks on and would otherwise name every tab after the
    /// first foreign enum it reaches (`__C.CoreSystem.CoreSystem`).
    private static let systemModules: Set<String> = [
        "__C", "Swift", "SwiftUI", "SwiftUICore", "AttributeGraph",
        "Foundation", "CoreFoundation", "ObjectiveC", "Darwin", "Dispatch", "os",
        "_Concurrency", "_StringProcessing", "Observation", "Combine",
        "UIKit", "QuartzCore", "CoreGraphics", "CoreText", "CoreImage",
        "CoreData", "CoreLocation", "CoreMedia", "AVFoundation", "MapKit", "WebKit",
        "Photos", "PhotosUI", "StoreKit", "SwiftData", "Charts", "Network", "Security",
        "CloudKit", "UserNotifications", "Metal", "MetalKit", "SpriteKit", "SceneKit",
    ]

    /// The type belongs to the app (including its packages), not the platform or the agent.
    internal static func isAppModuleType(_ qualifiedName: String) -> Bool {
        guard let module = moduleName(of: qualifiedName) else { return false }
        return !systemModules.contains(module) && module != agentModule
    }

    /// The type is in the app's own module rather than a linked package; the route scan's tie-break.
    internal static func isMainBundleModuleType(_ qualifiedName: String) -> Bool {
        guard let module = moduleName(of: qualifiedName),
              let mainModule = mainBundleModule else { return false }
        return module == mainModule
    }

    private static func moduleName(of qualifiedName: String) -> String? {
        guard qualifiedName.contains("."),
              let module = qualifiedName.components(separatedBy: ".").first,
              !module.isEmpty else { return nil }
        return module
    }

    /// Session Replay wrappers, rejected by name too for builds that compile the agent into the app
    /// module.
    private static func isAgentWrapperType(_ qualifiedName: String) -> Bool {
        qualifiedName.contains("MaskedContainerView")
            || qualifiedName.contains("NRConditionalMaskView")
            || qualifiedName.contains("NRMaskedViewRepresentable")
    }

    /// The app's module, derived from the executable name as Swift derives it from a product name.
    /// Settable for tests. Only a preference between routes: screens in packages must still resolve.
    internal static var mainBundleModule: String? = defaultMainBundleModule()

    private static func defaultMainBundleModule() -> String? {
        guard let executable = Bundle.main.executableURL?.deletingPathExtension().lastPathComponent,
              !executable.isEmpty else { return nil }
        return String(executable.map { ($0.isLetter || $0.isNumber) ? $0 : "_" })
    }

    /// Matched by simple name: they are private types whose module path has changed between releases.
    private static let lazyDestinationWrappers: Set<String> = ["LazyView", "ParameterizedLazyView"]

    /// The app view type a lazy wrapper would build, read from its last generic parameter. It stores
    /// a closure (`() -> Content`, `(Route) -> Content`) reflection cannot see through.
    ///
    /// Matches the leading type only: `ModifiedContent<ParameterizedLazyView<…>, SomeModifier>`
    /// contains the wrapper name but its last argument is a modifier.
    ///
    /// A `_ConditionalContent` destination names both branches and cannot say which is showing, so it
    /// yields nil unless `acceptingSoleAppBranch` and exactly one branch is an app type.
    internal static func lazyDestinationTypeName(from qualifiedName: String,
                                                 acceptingSoleAppBranch: Bool = false) -> String? {
        guard let open = qualifiedName.firstIndex(of: "<"), qualifiedName.hasSuffix(">") else {
            return nil
        }

        let head = String(qualifiedName[qualifiedName.startIndex..<open])
        let wrapper = head.components(separatedBy: ".").last ?? head
        guard lazyDestinationWrappers.contains(wrapper) else { return nil }

        let inner = String(qualifiedName[qualifiedName.index(after: open)..<qualifiedName.index(before: qualifiedName.endIndex)])
        guard let last = topLevelTypeArguments(of: inner).last else { return nil }

        let candidate = last.trimmingCharacters(in: .whitespaces)

        if candidate.contains("_ConditionalContent") {
            guard acceptingSoleAppBranch, isConditionalContentType(candidate) else { return nil }
            let appBranches = conditionalBranches(of: candidate).filter {
                isAppModuleType($0) && !isAgentWrapperType($0)
            }
            return appBranches.count == 1 ? appBranches[0] : nil
        }
        guard isAppModuleType(candidate), !isAgentWrapperType(candidate) else { return nil }

        return candidate
    }

    /// The type itself is a `_ConditionalContent`, not merely containing one in its parameters.
    private static func isConditionalContentType(_ qualifiedName: String) -> Bool {
        guard let open = qualifiedName.firstIndex(of: "<") else { return false }
        let head = String(qualifiedName[qualifiedName.startIndex..<open])
        return (head.components(separatedBy: ".").last ?? head) == "_ConditionalContent"
    }

    /// Leaf branches, flattening the nesting `if / else if / else` compiles to.
    private static func conditionalBranches(of qualifiedName: String) -> [String] {
        guard isConditionalContentType(qualifiedName),
              let open = qualifiedName.firstIndex(of: "<"), qualifiedName.hasSuffix(">") else {
            return [qualifiedName]
        }
        let inner = String(qualifiedName[qualifiedName.index(after: open)..<qualifiedName.index(before: qualifiedName.endIndex)])
        return topLevelTypeArguments(of: inner).flatMap {
            conditionalBranches(of: $0.trimmingCharacters(in: .whitespaces))
        }
    }

    /// Splits at top-level commas only, so a generic route (`Dictionary<String, Int>`) stays whole.
    private static func topLevelTypeArguments(of arguments: String) -> [String] {
        var result: [String] = []
        var depth = 0
        var current = ""

        for character in arguments {
            switch character {
            case "<": depth += 1; current.append(character)
            case ">": depth -= 1; current.append(character)
            case "," where depth == 0:
                result.append(current)
                current = ""
            default: current.append(character)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func isExplicitInstrumentationMarker(_ qualifiedName: String) -> Bool {
        qualifiedName.contains("NRMobileViewModifier")
    }

    /// Plausibly an app screen: a `View` (rejects the state/storage values a mirror walk turns up), in
    /// an app module, and not an agent wrapper.
    private static func isAppViewType(_ qualifiedName: String, value: Any) -> Bool {
        value is any View && isAppModuleType(qualifiedName) && !isAgentWrapperType(qualifiedName)
    }

    // MARK: - Hosts owned by .NRMobileView

    /// Marks a host as owned by `.NRMobileView(...)` so automatic collection skips it. Needed because
    /// the marker check in `resolveContentType` sees only a stored modifier (call site); inside the
    /// computed `body` it is never stored.
    ///
    /// The modifier's view reaches the window when the push starts, ~0.5 s before the host's
    /// `viewDidAppear:`, which is the only point the tracker checks this.
    internal static func claimForModifier(_ controller: UIViewController) {
        guard isSwiftUIHost(controller) else { return }
        objc_setAssociatedObject(controller, &modifierClaimKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    internal static func isClaimedByModifier(_ controller: UIViewController) -> Bool {
        (objc_getAssociatedObject(controller, &modifierClaimKey) as? Bool) ?? false
    }

    private static var modifierClaimKey: UInt8 = 0

    /// The name `.NRMobileView()` takes from its own type, or `nil` to defer to the host's name. At a
    /// call site that type is the screen; inside `body` it is the modifier chain (observed as a
    /// ~1.5 KB `ModifiedContent<…>` viewName), so only app types are accepted.
    internal static func modifierDefaultName(for type: Any.Type) -> String? {
        let qualified = String(reflecting: type)
        guard isAppModuleType(qualified), !isAgentWrapperType(qualified) else { return nil }
        return simpleName(from: qualified)
    }

    // MARK: - Producer entry point

    /// The tracker's decision: a navigation-participating, unclaimed host whose content resolves.
    internal static func automaticScreen(for controller: UIViewController) -> SwiftUIScreenIdentity? {
        guard isSwiftUIHost(controller),
              isNavigationParticipating(controller),
              !isClaimedByModifier(controller) else { return nil }
        return screenIdentity(for: controller) ?? stackRootIdentity(for: controller)
    }

    /// Names a NavigationStack's root host (the stack controller's first child) after the host
    /// enclosing the stack. The root host is the right one to report (it disappears and reappears
    /// around pushes like a UIKit root) but stores no app type: SwiftUI passes the root as variadic
    /// children, so reflection sees only `_VariadicView.Tree<_VStackLayout, _VariadicView_Children>`.
    /// Without this, apps whose top-level view is a NavigationStack (SyncUps, isowords) never report
    /// their home screen, and every screen opened from it gets a stale referrer.
    ///
    /// Skipped when the enclosing host is itself reported or claimed by `.NRMobileView`: its visit
    /// already spans the root.
    ///
    /// A SwiftUI `App` window root holds `LazyView<_ConditionalContent<EmptyView, AppView>>` (SyncUps).
    /// The branch on screen contains this stack, so it is an app type, hence `acceptingSoleAppBranch`.
    private static func stackRootIdentity(for controller: UIViewController) -> SwiftUIScreenIdentity? {
        // Navigation controllers only: a TabView's first tab is also a first child.
        guard let stack = controller.parent,
              stack is UINavigationController
                || String(describing: type(of: stack)).contains("NavigationController"),
              stack.children.first === controller else { return nil }

        var ancestor = stack.parent
        while let candidate = ancestor, !isSwiftUIHost(candidate) {
            ancestor = candidate.parent
        }
        guard let enclosing = ancestor,
              !isClaimedByModifier(enclosing),
              automaticScreen(for: enclosing) == nil else { return nil }

        return screenIdentity(for: enclosing, acceptingSoleAppBranch: true)
    }

    /// Strips the outermost module only, ignoring dots in generic parameters ("MyApp.Settings.Row" →
    /// "Settings.Row"). Must agree with `NRMAMobileViewTracker.stripOuterModule(_:)` so both producers
    /// name a screen the same.
    private static func simpleName(from qualifiedName: String) -> String {
        var depth = 0
        for (offset, character) in qualifiedName.enumerated() {
            switch character {
            case "<": depth += 1
            case ">": if depth > 0 { depth -= 1 }
            case "." where depth == 0:
                return stripCompilerContexts(from: String(qualifiedName.dropFirst(offset + 1)))
            default: break
            }
        }
        return stripCompilerContexts(from: qualifiedName)
    }

    /// Removes every "(unknown context at $…)." segment emitted for private or function-scope types
    /// ("MyApp.(unknown context at $10945b7b4).SettingsRow"). The address changes per build, so left
    /// in, one screen becomes a new identity every release. Applied to `viewClass` too, which IDD
    /// §6.1 requires to be a stable qualified name.
    private static func stripCompilerContexts(from name: String) -> String {
        guard name.contains("(unknown context") else { return name }

        var result = name
        while let start = result.range(of: "(unknown context at "),
              let close = result.range(of: ").", range: start.upperBound..<result.endIndex) {
            result.replaceSubrange(start.lowerBound..<close.upperBound, with: "")
        }
        return result
    }

    /// The one place identities are minted, so both names get the same normalisation.
    private static func identity(forQualifiedName qualifiedName: String) -> SwiftUIScreenIdentity {
        SwiftUIScreenIdentity(viewName: simpleName(from: qualifiedName),
                              viewClass: stripCompilerContexts(from: qualifiedName))
    }
}

#endif
