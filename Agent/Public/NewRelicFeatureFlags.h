//
//  New Relic for Mobile -- iOS edition
//
//  See:
//    https://docs.newrelic.com/docs/mobile-monitoring for information
//    https://docs.newrelic.com/docs/release-notes/mobile-release-notes/xcframework-release-notes/ for release notes
//
//  Copyright © 2023 New Relic. All rights reserved.
//  See https://docs.newrelic.com/docs/licenses/ios-agent-licenses for license details
//

#import <Foundation/Foundation.h>

/*!
 NRMAFeatureFlags
 
 These flags are used to identify New Relic features.

- NRFeatureFlag_InteractionTracing
   Enable (default) or disable interaction tracing.

- NRFeatureFlag_SwiftInteractionTracing
   Disabled by default. Beware: enabling this feature may cause your swift application to crash.
   please read https://docs.newrelic.com/docs/mobile-monitoring/new-relic-mobile/getting-started/enabling-interaction-tracing-swift
   before enabling this feature.

- NRFeatureFlag_CrashReporting 
   Enabled by default. Enable or disable New Relic's crash reporter.

- NRFeatureFlag_HandledExceptionEvents
   Enabled by default. Controls capture of handled exceptions via 'recordHandledException:' API.

- NRFeatureFlag_JSErrorEvents
   Enabled by default. Controls capture of JavaScript errors via 'recordJavascriptError:' API.

- NRFeatureFlag_NSURLSessionInstrumentation
   Enable (default) or disable flag for instrumentation of NSURLSessions.
   Currently only instruments network activity dispatched with
   NSURLSessionDataTasks and NSURLSessionUploadTasks.

- NRFeatureFlag_HttpResponseBodyCapture
   Enable (default) or disable HTTP response body capture for HTTP errors.
   New Relic only captures the response bodies of HTTP errors.

- NRFeatureFlag_WebViewInstrumentation
   Enable (default) or disable automatic instrumentation of WKWebView.

- NRFeatureFlag_DefaultInteractions
   Enabled by default. This flag is used to only disable the default Interactions
   New Relic will trace. Default interactions are started when a view controller is displayed
   and are titled "Displayed <ViewControllerName>". This flag is associated with
   NRFeatureFlag_InteractionTracing, but acts as a subset of functionality on that feature.

 // Do not use flag ExperimentalNetworkingInstrumentation please.
- NRFeatureFlag_ExperimentalNetworkingInstrumentation
   Disabled by default. Enables experimental networking instrumentation. This
   feature may decrease the stability of applications.
 
 - NRFeatureFlag_DistributedTracing
    Enabled by default. Enables distributed tracing support for network
    requests.

 // Do not use flag GestureInstrumentation please.
 - NRFeatureFlag_GestureInstrumentation
    Disabled by default.

 - NRFeatureFlag_AppStartMetrics
    Enable (default) or disable flag for automatic calculation of app start metrics. Cold and Hot(Resume) start times only.
    Note: App Launch start are not reported when using Simulators or during debugging.
 
 - NRFeatureFlag_FedRampEnabled
    When enabled, defaults the collector and crash collector to use FedRamp compliant endpoints

 - NRFeatureFlag_SwiftAsyncURLSessionSupport
    Disabled by default. Enable or disable (default) flag for automatic instrumentation of async URLSession functions in Swift.

 - NRFeatureFlag_LogReporting
    Disabled by default. Enable or disable (default) flag to enable log forwarding of logs passed to NewRelic.log* functions.
 
 - NRFeatureFlag_OfflineStorage
    Enabled by default. Enable (default) or disable flag to enable the storage of offline payloads.

 - NRFeatureFlag_AutomaticMobileViews
    Disabled by default. Records a MobileView event per visit to a UIViewController or a SwiftUI view
    using the .NRMobileView() modifier, sent when the view stops being visible, with viewName,
    viewClass, viewInstanceId, previousView, loadTimeMs and timeVisibleMs (milliseconds).

 - NRFeatureFlag_ManualMobileViews
    Disabled by default. Enables [NewRelic setCurrentView:viewClass:uiFramework:attributes:] and
    beginViewLoad, e.g. for React Native screens that would otherwise collapse into one host controller.
    Independent of NRFeatureFlag_AutomaticMobileViews. Either flag enables markViewTiming: /
    recordViewTiming:milliseconds: and the currentView / previousView attributes on breadcrumbs.

 - NRFeatureFlag_AutomaticSwiftUIViews
    Disabled by default. Also records SwiftUI screens (navigation destinations, sheets, tabs, app root)
    that lack the .NRMobileView() modifier. Requires NRFeatureFlag_AutomaticMobileViews.
*/


typedef NS_OPTIONS(unsigned long long, NRMAFeatureFlags){
    NRFeatureFlag_InteractionTracing                    = 1 << 1,
    NRFeatureFlag_SwiftInteractionTracing               = 1 << 2, // Disabled by default
    NRFeatureFlag_CrashReporting                        = 1 << 3,
    NRFeatureFlag_NSURLSessionInstrumentation           = 1 << 4,
    NRFeatureFlag_HttpResponseBodyCapture               = 1 << 5,
    NRFeatureFlag_WebViewInstrumentation                = 1 << 7,
    NRFeatureFlag_RequestErrorEvents                    = 1 << 8,
    NRFeatureFlag_NetworkRequestEvents                  = 1 << 9,
    NRFeatureFlag_HandledExceptionEvents                = 1 << 10,
    NRFeatureFlag_DefaultInteractions                   = 1 << 12,
    // Do not use flag ExperimentalNetworkingInstrumentation please.
    NRFeatureFlag_ExperimentalNetworkingInstrumentation = 1 << 13, // Disabled by default. Do not use please.
    NRFeatureFlag_DistributedTracing                    = 1 << 14,
    // Do not use flag GestureInstrumentation please.
    NRFeatureFlag_GestureInstrumentation                = 1 << 15, // Disabled by default. Do not use please.
    NRFeatureFlag_AppStartMetrics                       = 1 << 16,
    NRFeatureFlag_FedRampEnabled                        = 1 << 17, // Disabled by default
    NRFeatureFlag_SwiftAsyncURLSessionSupport           = 1 << 18, // Disabled by default
    NRFeatureFlag_LogReporting                          = 1 << 19, // Disabled by default
    NRFeatureFlag_NewEventSystem                        = 1 << 20, // Disabled by default
    NRFeatureFlag_OfflineStorage                        = 1 << 21, // Disabled by default
    NRFeatureFlag_BackgroundReporting                   = 1 << 22, // Disabled by default
    NRFeatureFlag_AutoCollectLogs                       = 1 << 23, // Disabled by default
    NRFeatureFlag_JSErrorEvents                         = 1 << 24, // Enabled by default
    NRFeatureFlag_AutomaticMobileViews                  = 1 << 25, // Disabled by default
    NRFeatureFlag_ManualMobileViews                     = 1 << 26, // Disabled by default
    NRFeatureFlag_AutomaticSwiftUIViews                 = 1 << 27, // Disabled by default
};
