//
//  MainCoordinator.swift
//  NRTestApp
//
//  Created by Mike Bruin on 1/12/23.
//

import UIKit
import SwiftUI

// Using the coordinator pattern for navigation
class MainCoordinator: Coordinator {
    var navigationController: UINavigationController

    init(navigationController: UINavigationController) {
        self.navigationController = navigationController
    }

    // Called at the start of the application
    func start() {
        let vc = ViewControllerProvider.viewController
        vc.coordinator = self

        navigationController.pushViewController(vc, animated: false)
    }

    func showImageViewController(image: UIImage) {
#if os(iOS)
        if #available(iOS 14.0, *) {
            let swiftUIImageView = ImageFullScreen(image: image)
            let imageViewController = UIHostingController(rootView: swiftUIImageView)
            navigationController.pushViewController(imageViewController, animated: true)
        }
#endif
    }

    func showUtilitiesViewController() {
        let utilitiesViewController = ViewControllerProvider.utilitiesViewController
        navigationController.pushViewController(utilitiesViewController, animated: true)
    }

    func showWebViewController() {
#if os(iOS)
        let webViewController = ViewControllerProvider.webViewController
        navigationController.pushViewController(webViewController, animated: true)
#endif
    }

    func showTextMaskingController() {
#if os(iOS)

        let webViewController = ViewControllerProvider.textMaskingViewController
        navigationController.pushViewController(webViewController, animated: true)
        #endif
    }

    func showCollectionController() {
        let collectionViewController = ViewControllerProvider.collectionViewController
        navigationController.pushViewController(collectionViewController, animated: true)
    }

    func showInfiniteScrollController() {
        let infiniteViewController = ViewControllerProvider.infiniteViewController
        navigationController.pushViewController(infiniteViewController, animated: true)
    }

    func showInfiniteImageScrollController() {
        let infiniteViewController = ViewControllerProvider.infiniteImageViewController
        navigationController.pushViewController(infiniteViewController, animated: true)
    }

    func showDiffTestController() {
        let diffTestViewController = ViewControllerProvider.diffTestViewController
        navigationController.pushViewController(diffTestViewController, animated: true)
    }
    
    func showSwiftUITabBar() {
#if os(iOS)
        if #available(iOS 18.0, *) {
            let swiftUIView = SwiftUITabBar()
            let swiftUIViewController = UIHostingController(rootView: swiftUIView)
            navigationController.pushViewController(swiftUIViewController, animated: true)
        } else {
            // Fallback on earlier versions
        }
#endif
    }

    func showPerformanceContentView() {
#if os(iOS)
        if #available(iOS 15.0, *) {
            if #available(iOS 17.0, *) {
                let swiftUIView = PerformanceContentView()
                let swiftUIViewController = UIHostingController(rootView: swiftUIView)
                navigationController.pushViewController(swiftUIViewController, animated: true)
                
            } else {
                // Fallback on earlier versions
            }
        }
#endif
    }

    func showConfidentialController() {
        let confidentialViewController = ViewControllerProvider.confidentialViewController
        navigationController.pushViewController(confidentialViewController, animated: true)
    }

    func showSwiftUITestView() {
#if os(iOS)
        if #available(iOS 15.0, *) {
            let swiftUIView = SwiftUIContentView()
            let swiftUIViewController = UIHostingController(rootView: swiftUIView)
            navigationController.pushViewController(swiftUIViewController, animated: true)
        }
#endif
    }
    
    // Pushes the SwiftUI masking page directly (skipping the SwiftUI list) for unattended runs.
    func showSwiftUIMaskingView() {
#if os(iOS)
        if #available(iOS 15.0, *) {
            navigationController.pushViewController(UIHostingController(rootView: MaskingView()), animated: true)
        }
#endif
    }

    func showSwiftUICustomerView() {
#if os(iOS)
        if #available(iOS 15.0, *) {
            if #available(iOS 16.0, *) {
                let swiftUIView = ClaimFormView()
                let swiftUIViewController = UIHostingController(rootView: swiftUIView)
                navigationController.pushViewController(swiftUIViewController, animated: true)
            } else {
                // Fallback on earlier versions
            }
        }
#endif
    }

    func showSwiftUIViewRepresentableTestView() {
#if os(iOS)
        if #available(iOS 15.0, *) {
            let swiftUIView = SwiftUIViewRepresentableTestView()
            let swiftUIViewController = UIHostingController(rootView: swiftUIView)
            navigationController.pushViewController(swiftUIViewController, animated: true)
        }
#endif
    }

    func showAttributedTextTestViewController() {
        let attributedTextTestViewController = ViewControllerProvider.attributedTextTestViewController
        navigationController.pushViewController(attributedTextTestViewController, animated: true)
    }

    func showDateTimePickerViewController() {
#if os(iOS)
        let dateTimePickerViewController = ViewControllerProvider.dateTimePickerViewController
        navigationController.pushViewController(dateTimePickerViewController, animated: true)
#endif
    }
    
    func showTintedImagesViewController() {
#if os(iOS)
        let tintedImagesViewController = ViewControllerProvider.tintedImagesViewController
        navigationController.pushViewController(tintedImagesViewController, animated: true)
#endif
    }

    func showWebViewTerminationCrashReproViewController() {
#if os(iOS)
        navigationController.pushViewController(ViewControllerProvider.webViewTerminationCrashReproViewController, animated: true)
#endif
    }

    func showSignOutCrashReproViewController() {
#if os(iOS)
        let signOutVC = ViewControllerProvider.signOutCrashReproViewController
        navigationController.pushViewController(signOutVC, animated: true)
#endif
    }

    func recordEventBatchWithInvalidAttributes() {
        enum SomeEnum {
            case someCase
        }
        NewRelic.enableFeatures([.NRFeatureFlag_NewEventSystem])

        let didRecordInvalid = NewRelic.recordCustomEvent("invalidEvent", attributes: [
            "attribute": SomeEnum.someCase
        ])
        let didRecordValid = NewRelic.recordCustomEvent("validEvent", attributes: [
            "attribute": "good attribute"
        ])

        print("Did drecord invalid? \(didRecordInvalid ? "Y" : "N")")
        print("Did drecord valid? \(didRecordValid ? "Y" : "N")")
    }

    func showSwitchTestViewController() {
#if os(iOS)
        let switchTestViewController = ViewControllerProvider.switchTestViewController
        navigationController.pushViewController(switchTestViewController, animated: true)
#endif
    }

    func showMapViewController() {
        let mapViewController = ViewControllerProvider.mapViewController
        navigationController.pushViewController(mapViewController, animated: true)
    }

    func showCaptureViewer() {
        let vc = UIHostingController(rootView: CaptureViewerView())
        navigationController.pushViewController(vc, animated: true)
    }

    func showMobileViewAttributesViewController() {
        let vc = ViewControllerProvider.mobileViewAttributesViewController
        navigationController.pushViewController(vc, animated: true)
    }

    func showMobileViewTimingViewController() {
        let vc = ViewControllerProvider.mobileViewTimingViewController
        navigationController.pushViewController(vc, animated: true)
    }

    func showMobileViewNilNameViewController() {
        let vc = ViewControllerProvider.mobileViewNilNameViewController
        navigationController.pushViewController(vc, animated: true)
    }

    func showViewsAndInteractionsViewController() {
        let vc = ViewControllerProvider.viewsAndInteractionsViewController
        navigationController.pushViewController(vc, animated: true)
    }

#if os(iOS)
    func showMobileViewModalsViewController() {
        let vc = ViewControllerProvider.mobileViewModalsViewController
        navigationController.pushViewController(vc, animated: true)
    }

    func showMobileViewRestartedViewController() {
        let vc = ViewControllerProvider.mobileViewRestartedViewController
        navigationController.pushViewController(vc, animated: true)
    }
#endif

}
