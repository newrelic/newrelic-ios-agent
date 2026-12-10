//
// NRConstants
// NewRelic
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
#ifndef __NRCONSTANTS_H
#define __NRCONSTANTS_H
#ifdef __cplusplus
extern "C" {
#endif


// NRMAApplicationPlatform is an enum defining a list of possible
// platforms used to build the application.
    typedef NS_ENUM(NSUInteger, NRMAApplicationPlatform) {
        NRMAPlatform_Native,
        NRMAPlatform_Cordova,
        NRMAPlatform_PhoneGap,
        NRMAPlatform_Xamarin,
        NRMAPlatform_Unity,
        NRMAPlatform_Appcelerator,
        NRMAPlatform_ReactNative,
        NRMAPlatform_Flutter,
        NRMAPlatform_Capacitor,
        NRMAPlatform_MAUI,
        NRMAPlatform_Unreal
    };

// these constants are paired with enum values of NRMAApplicationPlatform
// they are used to convert the enum value to a human readable name.
// to update these values, look to NewRelicInternalUtils.m to add additional
// translations.
#define kNRMAPlatformString_Native       @"Native"
#define kNRMAPlatformString_Cordova      @"Cordova"
#define kNRMAPlatformString_PhoneGap     @"PhoneGap"
#define kNRMAPlatformString_Xamarin      @"Xamarin"
#define kNRMAPlatformString_Unity        @"Unity"
#define kNRMAPlatformString_Appcelerator @"Appcelerator"
#define kNRMAPlatformString_ReactNative  @"ReactNative"
#define kNRMAPlatformString_Flutter      @"Flutter"
#define kNRMAPlatformString_Capacitor    @"Capacitor"
#define kNRMAPlatformString_MAUI         @"MAUI"
#define kNRMAPlatformString_Unreal       @"Unreal"


//Custom Trace Types
enum NRTraceType {
    NRTraceTypeNone,
    NRTraceTypeViewLoading,
    NRTraceTypeLayout,
    NRTraceTypeDatabase,
    NRTraceTypeImages,
    NRTraceTypeJson,
    NRTraceTypeNetwork
};

typedef NSString * SessionReplayMaskingMode NS_STRING_ENUM;

static SessionReplayMaskingMode const SessionReplayMaskingModeDefault = @"default";
static SessionReplayMaskingMode const SessionReplayMaskingModeCustom = @"custom";

#define X_APP_LICENSE_KEY_REQUEST_HEADER        @"X-App-License-Key"

#define kNRNetworkStatusDidChangeNotification @"com.newrelic.networkstatus.changed"
#define kNRCarrierNameDidUpdateNotification   @"com.newrelic.carrierName.changed"
#define kNRMemoryUsageDidChangeNotification   @"com.newrelic.memoryusage.changed"

// Posted on the main thread with +[NewRelic sessionReplayConfiguration] as userInfo
#define kNRSessionReplayConfigurationDidChangeNotification @"com.newrelic.sessionReplay.configuration.changed"

// Posted on the main thread once per new session, right before the
// kNRSessionReplayConfigurationDidChangeNotification for its resolved configuration.
// userInfo: @"sessionId", the new session's id, and @"config", +[NewRelic sessionReplayConfiguration]
#define kNRSessionReplaySessionDidStartNotification @"com.newrelic.sessionReplay.session.started"

// Returned by +[NewRelic recordSessionReplayEvents:]
#define kNRSessionReplayIngestAccepted        @"accepted"
#define kNRSessionReplayIngestDroppedDisabled @"dropped_disabled"
#define kNRSessionReplayIngestDroppedInvalid  @"dropped_invalid"

#define kNRMAAnalyticsInitializedNotification @"com.newrelic.analytics.initialized"
#define kNRMAAnalyticsControllerKey           @"AnalyticsController"


//Unique installs/upgrades
#define kNRMADidGenerateNewUDIDNotification   @"com.newrelic.UDID.new"

#define kNRMAVendorIDAttribute                @"nr.vendorID"

#define kNRMASecureUDIDIsNilNotification      @"com.newrelic.SecureUDID.returnedNil"
#define kNRMANoSecureUDIDAttribute            @"nr.noSecureUDID"
#define kNRMAAppInstallMetric                 @"Mobile/App/Install"
#define kNRMADeviceChangedAttribute           @"nr.deviceDidChange"

#define kNRMADidChangeAppVersionNotification  @"com.newrelic.app.version.change"
#define kNRMADeviceDidChangeNotification      @"com.newrelic.device.didChange"

#define kNRMAAppUpgradeMetric                 @"Mobile/App/Upgrade"
#define kNRMALastVersionKey                   @"lastVersion"
#define kNRMACurrentVersionKey                @"currentVersion"
    
//Custom Metric Units
typedef NSString NRMetricUnit;

#define kNRMetricUnitPercent            (NRMetricUnit*)@"%"
#define kNRMetricUnitBytes              (NRMetricUnit*)@"bytes"
#define kNRMetricUnitSeconds            (NRMetricUnit*)@"sec"
#define kNRMetricUnitsBytesPerSecond    (NRMetricUnit*)(@"bytes/second")
#define kNRMetricUnitsOperations        (NRMetricUnit*)@"op"



#define kNRMASecondsPerMillisecond      0.001

//Metrics Constants
#define kNRSupportabilityPrefix          @"Supportability/MobileAgent"
#define kNRMAMetricActivityNetworkPrefix @"Mobile/Activity/Network"
#define kNRAgentHealthPrefix             @"Supportability/AgentHealth"
#define kNRMASessionStartMetric          @"Session/Start"
#define kNRMAMaxDurationSessionRestartMetric   @"Supportability/Mobile/%@/%@/Session/MaxDurationRestart"

// NativePlatform, Platform,
#define kNRMAStopAgentMetricFormatString @"Supportability/Mobile/%@/%@/API/shutdown"

#define kNRMAUUIDOverridden              @"Supportability/Mobile/iOS/UUID/Overridden"

// Defines Format string where 4 arguments are NativePlatform, Platform, Destination and DestinationSubArea.
#define kNRMABytesOutSupportabilityFormatString  @"Supportability/Mobile/%@/%@/%@/%@/Output/Bytes"
// Defines Format string where 3 arguments are NativePlatform, Platform, and Destination.
#define kNRMABytesOutSupportabilityRollUpFormatString  @"Supportability/Mobile/%@/%@/%@/Output/Bytes"

// Defines Format string where 4 arguments are NativePlatform, Platform, Destination and Endpoint.
#define kNRMAMaxPayloadSizeLimitSupportabilityFormatString  @"Supportability/Mobile/%@/%@/%@/MaxPayloadSizeLimit/%@"
#define kNRMAMaxPayloadSizeLimit         1000000 // bytes
#define kNRMAMaxLogPayloadSizeLimit      700000 // bytes

#define kNRMAOfflineSupportabilityFormatString  @"Supportability/Mobile/%@/%@/%@/OfflinePayload/bytes"

// Format string where the 1 argument is Platform.
#define kNRMACustomCollectorAddressMetricFormatString @"Supportability/Mobile/iOS/%@/API/usingCollectorAddress/Custom"
#define kNRMACustomCrashCollectorAddressMetricFormatString @"Supportability/Mobile/iOS/%@/API/usingCrashCollectorAddress/Custom"

// KMP Detection (Kotlin Multiplatform)
#define kNRMAKMMDetectionMetric @"Supportability/Mobile/iOS/HybridPlatform/KMP"

#define kNRMAWebViewBrowserAgentDetectedMetric @"Supportability/Mobile/iOS/WebView/BrowserAgentDetected"

#define kNRMABytesOutConnectAPIString     @"/connect/Output/Bytes"
#define kNRMABytesOutDataAPIString        @"/data/Output/Bytes"
#define kNRMABytesOutFAPIString           @"/f/Output/Bytes"
#define kNRMABytesOutMobileCrashAPIString @"/mobile_crash/Output/Bytes"

#define kNRSupportabilityDistributedTracing @"Supportability/TraceContext"

#define kNRMAMetricSuffixCount           @"Count"
#define kNRMAMetricSuffixTime            @"Time"

#define kNRMAExceptionHandlerHijackedMetric kNRAgentHealthPrefix @"/Hijacked/ExceptionHandler"

#define kNRMAConfigurationUpdated        @"Supportability/Mobile/%@/%@/Configuration/Updated"

// NativePlatform, Platform — emitted when a 429/rate-limit response triggers harvest upload backoff.
#define kNRMARateLimitBackoffMetricFormatString @"Supportability/Mobile/%@/%@/Collector/RateLimit/Backoff"

//Network info cache constants
#define kNRCarrierNameCacheLifetime     50 // milliseconds
#define kNRWanTypeCacheLifetime         25 // milliseconds
#define kNRNetworkStatusCacheLifetime   25 // milliseconds

// UserActions
#define kNRMAUserActionAppLaunch        @"AppLaunch"
#define kNRMAUserActionAppBackground    @"AppBackground"
#define kNRMAUserActionTap              @"Tap"

#define kNRDeviceIDReplacementMaxLength 40

#define kNRMAContentEncodingHeader      @"Content-Encoding"
#define kNRMAGZipHeader                 @"deflate"
#define kNRMAIdentityHeader             @"identity"
#define kNRMAActualSizeHeader           @"actual-size"
#define kNRMACollectorDest              @"Collector"

#define kPlatformPlaceholder            @"[PLATFORM]"
#define NRMA_METRIC_APP_LAUNCH_COLD        @"AppLaunch/Cold"
#define NRMA_METRIC_APP_LAUNCH_RESUME      @"AppLaunch/Hot"

// Logging
#define kNRMALoggingMetric kNRAgentHealthPrefix @"/%@/%@/LogReporting"
#define kNRMALoggingMetricFailedUpload    kNRMALoggingMetric @"/FailedUpload"
#define kNRMALoggingMetricSuccessfulSize    kNRMALoggingMetric @"/Size/Uncompressed"

// Session Replay
#define kNRMASessionReplay kNRAgentHealthPrefix @"/%@/%@/SessionReplay"
#define kNRMASessionReplayMetricFailedUpload    kNRMASessionReplay @"/FailedUpload"
#define kNRMASessionReplayMetricURLTooLarge       kNRMASessionReplay @"/UrlTooLarge"
#define kNRMASessionReplayMetricExternalEventsInvalid kNRMASessionReplay @"/ExternalEvents/Invalid"
#define kNRMASessionReplayMetricExternalEventsStorageFailed kNRMASessionReplay @"/ExternalEvents/StorageFailed"
#define kNRMASessionReplayMetricSuccessfulSize    kNRMASessionReplay @"/Size/Uncompressed"

// Session Replay Configuration
#define kNRMASessionReplayConfigEnabled              @"Supportability/Mobile/iOS/Config/SessionReplay/Enabled"
#define kNRMASessionReplayConfigSamplingRate         @"Supportability/Mobile/iOS/Config/SessionReplay/SamplingRate/Value"
#define kNRMASessionReplayConfigErrorSamplingRate    @"Supportability/Mobile/iOS/Config/SessionReplay/ErrorSamplingRate/Value"

// JS Error
#define kNRMAJSError kNRAgentHealthPrefix @"/JSError"
#define kNRMAJSErrorMetricUploadTime        kNRMAJSError @"/UploadTime"
#define kNRMAJSErrorMetricUploadTimeout     kNRMAJSError @"/UploadTimeOut"
#define kNRMAJSErrorMetricUploadThrottled   kNRMAJSError @"/UploadThrottled"
#define kNRMAJSErrorMetricFailedUpload      kNRMAJSError @"/FailedUpload"

// Crash
// Emitted when a cached crash report is permanently rejected by the collector
// (HTTP 400/403) and therefore deleted instead of being retried. Uses the
// AgentHealth prefix so the full name matches the Android agent's
// SUPPORTABILITY_CRASH_UPLOAD_REJECTED_DEVICE_OFFLINE metric
// ("Supportability/AgentHealth/Crash/Offline/Rejected") for cross-platform parity.
#define kNRMACrashOfflineRejectedMetric     kNRAgentHealthPrefix @"/Crash/Offline/Rejected"

// Retry - emitted by each endpoint's own bounded retry loop.
// Endpoint, e.g. "f", "JSError", "SessionReplay", "LogReporting".
#define kNRMARetrySuccessMetricFormatString kNRAgentHealthPrefix @"/%@/Retry/Success"
#define kNRMARetryFailedMetricFormatString  kNRAgentHealthPrefix @"/%@/Retry/Failed"

// Events (queue lifecycle) — matches the Android agent's MetricNames.SUPPORTABILITY_EVENT_*
// constants for cross-platform parity (NR-478730). Flat literal names (no platform
// placeholder substitution), unlike most Supportability metrics in this file, so the
// names are byte-for-byte identical to Android's.
#define kNRMAEventAddedMetric               @"Supportability/Events/Added"
#define kNRMAEventOverflowMetric            @"Supportability/Events/Overflow"
#define kNRMAEventEvictedMetric             @"Supportability/Events/Evicted"
#define kNRMAEventRecordedMetric            @"Supportability/Events/Recorded"
#define kNRMAEventQueueSizeExceededMetric   @"Supportability/Events/Queue/Size/Exceeded"
#define kNRMAEventQueueTimeExceededMetric   @"Supportability/Events/Queue/Time/Exceeded"
#define kNRMAEventSizeUncompressedMetric    @"Supportability/Events/Size/Uncompressed"

#define NRMAHandledRequestKey @"NRMAHandledRequest"

// Network Failure Codes
enum NRNetworkFailureCode {
        NRURLErrorUnknown = -1,
        NRURLErrorCancelled = -999,
        NRURLErrorBadURL = -1000,
        NRURLErrorTimedOut = -1001,
        NRURLErrorUnsupportedURL = -1002,
        NRURLErrorCannotFindHost = -1003,
        NRURLErrorCannotConnectToHost = -1004,
        NRURLErrorDataLengthExceedsMaximum = -1103,
        NRURLErrorNetworkConnectionLost = -1005,
        NRURLErrorDNSLookupFailed = -1006,
        NRURLErrorHTTPTooManyRedirects = -1007,
        NRURLErrorResourceUnavailable = -1008,
        NRURLErrorNotConnectedToInternet = -1009,
        NRURLErrorRedirectToNonExistentLocation = -1010,
        NRURLErrorBadServerResponse = -1011,
        NRURLErrorUserCancelledAuthentication = -1012,
        NRURLErrorUserAuthenticationRequired = -1013,
        NRURLErrorZeroByteResource = -1014,
        NRURLErrorCannotDecodeRawData = -1015,
        NRURLErrorCannotDecodeContentData = -1016,
        NRURLErrorCannotParseResponse = -1017,
        NRURLErrorInternationalRoamingOff = -1018,
        NRURLErrorCallIsActive = -1019,
        NRURLErrorDataNotAllowed = -1020,
        NRURLErrorRequestBodyStreamExhausted = -1021,
        NRURLErrorFileDoesNotExist = -1100,
        NRURLErrorFileIsDirectory = -1101,
        NRURLErrorNoPermissionsToReadFile = -1102,
        NRURLErrorSecureConnectionFailed = -1200,
        NRURLErrorServerCertificateHasBadDate = -1201,
        NRURLErrorServerCertificateUntrusted = -1202,
        NRURLErrorServerCertificateHasUnknownRoot = -1203,
        NRURLErrorServerCertificateNotYetValid = -1204,
        NRURLErrorClientCertificateRejected = -1205,
        NRURLErrorClientCertificateRequired = -1206,
        NRURLErrorCannotLoadFromNetwork = -2000,
        NRURLErrorCannotCreateFile = -3000,
        NRURLErrorCannotOpenFile = -3001,
        NRURLErrorCannotCloseFile = -3002,
        NRURLErrorCannotWriteToFile = -3003,
        NRURLErrorCannotRemoveFile = -3004,
        NRURLErrorCannotMoveFile = -3005,
        NRURLErrorDownloadDecodingFailedMidStream = -3006,
        NRURLErrorDownloadDecodingFailedToComplete = -3007
};


#ifdef __cplusplus
}
#endif
#endif
