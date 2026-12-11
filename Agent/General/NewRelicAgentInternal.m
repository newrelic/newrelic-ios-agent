//
//  NewRelicAgentInternal.m
//  NewRelicAgent
//
//  Created by Saxon D'Aubin on 6/12/12.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "NewRelicAgentInternal.h"
#import "NRLogger.h"
#import "NewRelicInternalUtils.h"
#import "NRMAHarvesterConfiguration.h"
#import "NRMAMethodSwizzling.h"
#import "NRMAReachability.h"
#import "NRTimer.h"
#import "NRMAURLSessionOverride.h"
#import "NRMAJSON.h"
#import "NRCustomMetrics+private.h"
#import "NRMANSURLConnectionSupport.h"
#import "NRMAHarvestController.h"
#import "NRMATraceController.h"
#import "NRMAUserActionBuilder.h"
#import <mach/mach_time.h>
#import "NRMALastActivityTraceController.h"
#import "NRMACrashReporterRecorder.h"
#import "NRMAMetric.h"
#import "NRMATaskQueue.h"
#import "NRMAExceptionHandler.h"
#import "NRMAMethodProfiler.h"
#import "NRMACPUVitals.h"
#import "NRMAExceptionHandlerManager.h"
#import "NRMAExceptionMetaDataStore.h"
#import "NRMAInteractionHistoryObjCInterface.h"
#import "NRMAExceptionDataCollectionWrapper.h"
#import "NRMACrashDataUploader.h"
#import "NRMAExceptionhandlerConstants.h"
#import "NRMAApplicationInstrumentation.h"
#import "NRMAGestureRecognizerInstrumentation.h"
#import "NRMATableViewIntrumentation.h"
#import "NRMACollectionViewInstrumentation.h"
#import "NRMAAppUpgradeMetricGenerator.h"
#import "NRMAAppInstallMetricGenerator.h"
#import "NRMAAnalytics.h"
#import "Constants.h"
#import "NRMABool.h"
#import "NRMAWKWebViewInstrumentation.h"
#import "NRMAExceptionHandlerStartupManager.h"
#import "NRMAFlags.h"
#import "NRMAUserAction.h"
#import "NRMAUserActionFacade.h"
#import "NRMAFileCleanup.h"
#import "NRMAAppToken.h"
#import "NRMAUDIDManager.h"
#import "NRMAStartTimer.h"
#import "NRMAUDIDManager.h"
#import "NRMASupportMetricHelper.h"
#import "NRAutoLogCollector.h"
#import "NRMAAttributeValidator.h"
#import "NRMAJSErrorHarvestAdapter.h"

#import <NewRelic/NewRelic-Swift.h>


// Support for teardown and re-setup of the agent within a process lifetime for our test harness
// Enabling this will bypass dispatch_once-style logic and expose more internal state.
// Must be set before calling [NewRelic startWithApplicationToken:...]
BOOL _NRMAAgentTestModeEnabled = NO;

// Use this to verify that we don't execute critical code in the "onbackground" process after we've come back to the foreground.
static BOOL didFireEnterForeground;
static BOOL didFireEnterBackground;

static NRMAURLTransformer* urlTransformer;

@interface NewRelicConnectInfo : NSObject
@property(nonatomic, strong) id dataToken;
@end

@implementation NewRelicConnectInfo
@synthesize dataToken = _dataToken;
@end

@interface NewRelicAgentInternal() {

    // Where we store observed network requests before sending them to New Relic
    NSMutableArray* _transactionDataList;
    double _appLastBackgrounded;
    NSTimeInterval _startTime_ms;

#if !TARGET_OS_TV && !TARGET_OS_WATCH
    SessionReplayManager* _sessionReplay;
#endif
}

// The token sent from the RPM service on connect that is used when sending data.
@property(nonatomic, readonly, strong) id dataToken;
@property(atomic, strong) NSDate* appSessionStartDate;

@property(nonatomic, readonly) BOOL collectNetworkErrors;
@property(nonatomic, assign) BOOL captureNetworkStackTraces;
@property(nonatomic, strong) NRMAAppInstallMetricGenerator* appInstallMetricGenerator;
@property(nonatomic, strong) NRMAAppUpgradeMetricGenerator* appUpgradeMetricGenerator;

#if TARGET_OS_IOS
@property(atomic, strong, nullable) JSErrorController* jsErrorController;
#endif

- (void) applicationWillEnterForeground;
#if !TARGET_OS_WATCH
- (void) applicationWillEnterForeground:(UIApplication*)application;
#endif
- (void) applicationDidEnterBackground;
#if !TARGET_OS_WATCH
- (void) applicationDidEnterBackground:(UIApplication*)application;
#endif
- (BOOL) isDisabled;

@end


// The agent singleton
static NewRelicAgentInternal* _sharedInstance;

@implementation NewRelicAgentInternal

@synthesize enabled = _enabled;
@synthesize dataToken = _dataToken;
@synthesize collectNetworkErrors = _collectNetworkErrors;
@synthesize captureNetworkStackTraces = _captureNetworkStackTraces;

@synthesize lifetimeRequestCount = _lifetimeRequestCount;
@synthesize lifetimeErrorCount = _lifetimeErrorCount;

- (NSDate*) getAppSessionStartDate {
    return self.appSessionStartDate;
}

- (NSString* _Nullable) getUserId {
    return self.userId;
}

+ (NewRelicAgentInternal*) sharedInstance {
    return _sharedInstance;
}

+ (void)setURLTransformer:(NRMAURLTransformer *)transformer {
    [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:kNRSupportabilityPrefix@"/withURLTransformation"
                                                    value:@1
                                                    scope:@""]];
    urlTransformer = transformer;
}

+ (NRMAURLTransformer *)getURLTransformer {
    return urlTransformer;
}
- (void) setMaxEventBufferTime:(unsigned int)seconds {
    if (seconds < kNRMA_MinEventBufferTimeSeconds) {
        NRLOG_AGENT_WARNING(@"setMaxEventBufferTime: value %u is less than the minimum of %u seconds. Defaulting to %u seconds.", seconds, kNRMA_MinEventBufferTimeSeconds, kNRMA_MinEventBufferTimeSeconds);
        seconds = kNRMA_MinEventBufferTimeSeconds;
    } else if (seconds > kNRMA_MaxEventBufferTimeSeconds) {
        NRLOG_AGENT_WARNING(@"setMaxEventBufferTime: value %u is greater than the maximum of %u seconds. Defaulting to %u seconds.", seconds, kNRMA_MaxEventBufferTimeSeconds, kNRMA_MaxEventBufferTimeSeconds);
        seconds = kNRMA_MaxEventBufferTimeSeconds;
    }

    [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:kNRSupportabilityPrefix@"/API/setMaxBufferTime"
                                                    value:@1
                                                    scope:@""]];
    [NRMASupportMetricHelper enqueueMaxBufferTimeConfiguration:seconds];

    
    [self.analyticsController setMaxEventBufferTime:seconds];
    NRLOG_AGENT_DEBUG(@"Event buffer time was set to custom value: %d", seconds);

}
- (void) setMaxEventPoolSize:(unsigned int)size {
    if (size < kNRMA_MinEventPoolSize) {
        NRLOG_AGENT_WARNING(@"setMaxEventPoolSize: value %u is less than the minimum of %u. Defaulting to %u.", size, kNRMA_MinEventPoolSize, kNRMA_MinEventPoolSize);
        size = kNRMA_MinEventPoolSize;
    } else if (size > kNRMA_MaxEventPoolSize) {
        NRLOG_AGENT_WARNING(@"setMaxEventPoolSize: value %u is greater than the recommended maximum of %u.", size, kNRMA_MaxEventPoolSize);
    }

    [NRMASupportMetricHelper enqueueBufferPoolSizeConfiguration:size];
    // TODO clean up references to poolsize/buffersize. Lets pick one and stick with it throughout our code.
    // Note: the name for the metric representing "PoolSize" will change throught the code. Occasianally referenced as 'PoolSize' or 'BufferSize'
    [self.analyticsController setMaxEventBufferSize:size];
    NRLOG_AGENT_DEBUG(@"Event Pool was set to custom value: %d", size);
}
- (void) dealloc {
    NSLog(@"NewRelicAgentInternal -dealloc");
}

- (id) initWithCollectorAddress:(NSString*)collectorAddressIn
            andApplicationToken:(NRMAAppToken*)token {

    return [self initWithCollectorAddress:collectorAddressIn
                    crashCollectorAddress:nil
                      andApplicationToken:token];
}

- (id) initWithCollectorAddress:(NSString*)collectorHost
          crashCollectorAddress:(NSString*)crashCollectorHost
            andApplicationToken:(NRMAAppToken*)token {

    self = [super init];
    if (self) {

        // NOTE: BackgroundReporting is only enabled for iOS 13+.
#if !TARGET_OS_WATCH
        if ([NRMAFlags shouldEnableBackgroundReporting]) {
            if (@available(iOS 13.0, *)) {
                [[BGTaskScheduler sharedScheduler] registerForTaskWithIdentifier:[[NSBundle mainBundle] bundleIdentifier] usingQueue:nil launchHandler:^(__kindof BGTask * _Nonnull task) {
                    [self handleAppRefreshTask: task];
                }];
            }
        }
#endif

        self.userId = NULL;

        [NRMACPUVitals setAppStartCPUTime];
#if TARGET_OS_WATCH
        if([WKExtension sharedExtension].applicationState != WKApplicationStateBackground) {
            didFireEnterForeground = YES;
            didFireEnterBackground = NO;
        }
#else
        if ([UIApplication sharedApplication].applicationState != UIApplicationStateBackground) {
            didFireEnterForeground = YES;
            didFireEnterBackground = NO;
        }
#endif
        self->_agentConfiguration = [[NRMAAgentConfiguration alloc] initWithAppToken:token
                                                                    collectorAddress:collectorHost
                                                                        crashAddress:crashCollectorHost];
        self->_captureNetworkStackTraces = NO;
        // NRMAAppInstallMetricGenerator and NRMAAppUpgradeMetricGenerator must be initialized ASAP to properly capture the generation of the UDID & version change
        self.appInstallMetricGenerator = [NRMAAppInstallMetricGenerator new];
        self.appUpgradeMetricGenerator = [NRMAAppUpgradeMetricGenerator new];

        if ([NRMAFlags shouldEnableAppStartMetrics]) {
            [[NRMAStartTimer sharedInstance] start];
        }

        self->_lifetimeRequestCount = 0;
        self->_lifetimeErrorCount = 0;
        // Before the harvester starts: its connect makes the session replay and log
        // sampling decisions. Later sessions reseed in -sessionStartInitialization.
        [self makeSampleSeeds];
        self.appSessionStartDate = [NSDate date];

        self->_isShutdown = false;
        self->_enabled = ![self isDisabled];
        if (self->_enabled) {
#if TARGET_OS_WATCH
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(applicationDidEnterBackground)
                                                         name:WKApplicationDidEnterBackgroundNotification
                                                       object:nil];
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(applicationWillEnterForeground)
                                                         name:WKApplicationWillEnterForegroundNotification
                                                       object:nil];
#else
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(applicationDidEnterBackground:)
                                                         name:UIApplicationDidEnterBackgroundNotification
                                                       object:[UIApplication sharedApplication]];
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(applicationWillEnterForeground:)
                                                         name:UIApplicationWillEnterForegroundNotification
                                                       object:[UIApplication sharedApplication]];
#endif

#if !TARGET_OS_WATCH
            if ([NRMAFlags shouldEnableBackgroundReporting]) {
                [[UIApplication sharedApplication] setMinimumBackgroundFetchInterval:UIApplicationBackgroundFetchIntervalMinimum];
            }
#endif
            NRLOG_AGENT_INFO(@"Agent enabled");

            // Store Data For Crash Reporter
            if ([NRMAFlags shouldEnableCrashReporting]) {
#if __PTRAUTH_INTRINSICS__
                {
                    NRLOG_AGENT_VERBOSE(@"__PTRAUTH_INTRINSICS__ is enabled. ARM64e crashes will be properly symbolicated.");
                }
#elif __arm64e__
                {
                    NRLOG_AGENT_VERBOSE(@"__arm64e__ detected, but __PTRAUTH_INTRINSICS__ was not enabled. arm64e crashes will not be properly symbolicated.");
                }
#endif
                [NRMAExceptionDataCollectionWrapper startCrashMetaDataMonitors];
                _startTime_ms = NRMAMillisecondTimestamp();
                NRMA_setSessionStartTime([NSString stringWithFormat:@"%lld",
                                          (long long)_startTime_ms].UTF8String);
                NRMA_setAppToken([self->_agentConfiguration.applicationToken.value UTF8String]);
                NRMA_setAppVersion([NRMAAgentConfiguration connectionInformation].applicationInformation.appVersion.UTF8String);
                NSString* appBuild = [NRMAAgentConfiguration connectionInformation].applicationInformation.appBuild;
                if (appBuild.length) {
                    NRMA_setBuild(appBuild.UTF8String);
                }
                NRMA_setAppName([NRMAAgentConfiguration connectionInformation].applicationInformation.appName.UTF8String);
                NRMA_setTempDir(NSTemporaryDirectory().UTF8String);
            }
            [self initialize];
            [self onSessionStart];

            if ([NRMAFlags shouldEnableCrashReporting]) {
                NRMACrashReporterRecorder* crashReportRecorder = [[NRMACrashReporterRecorder alloc] init];
                [NRMAHarvestController addHarvestListener:crashReportRecorder];
            }
        } else {
            NRLOG_AGENT_INFO(@"Agent disabled");
        }
    }
    return self;
}

- (void) didReceiveInteractionCompleteNotification:(NSNotification*)notif {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^() {
        // This prevents a race condition between the the asynchronous behavior of the interaction events and the termination of the application.
        @synchronized(kNRMA_BGFG_MUTEX) {
            NRMAActivityTrace* trace = notif.object;
            [self.analyticsController addInteractionEvent:trace.name
                                      interactionDuration:trace.endTime - trace.startTime];
        }
    });
}

- (BOOL) isDisabled {
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    NRMAHarvester* harvester = [controller harvester];
    return harvester.currentState == NRMA_HARVEST_DISABLED;
}

- (void) destroyAgent {
    [NRMAHarvestController stop];
}

- (void) initialize {
    // Update old files (no more files in the docs folder)
    [NRMAFileCleanup updateDocFileLocations];

    NRMAExceptionHandlerStartupManager* exceptionHandlerStartupManager = [[NRMAExceptionHandlerStartupManager alloc] init];

    // Last session's analytics must be fetched (asynchronously) before instrumentation
    [exceptionHandlerStartupManager fetchLastSessionsAnalytics];
    

    [self initializeInstrumentation];

    if ([NRMAFlags shouldEnableInteractionTracing]) {
        [[NRMAMethodProfiler sharedInstance] startMethodReplacement];
    }

    if ([NRMAFlags shouldEnableCrashReporting]) {
        [exceptionHandlerStartupManager startExceptionHandler:[[NRMACrashDataUploader alloc] initWithCrashCollectorURL:_agentConfiguration.crashCollectorHost
                                                                                                      applicationToken:_agentConfiguration.applicationToken.value
                                                                                                 connectionInformation:[NRMAAgentConfiguration connectionInformation]
                                                                                                                useSSL:self->_agentConfiguration.useSSL]];
    }

    [NRMAHarvestController initialize:self->_agentConfiguration];
    /*
     * NRMAMeasurements must be started before the
     * harvest controller Or else there is a chance the
     * first data post will not have expected system
     * metrics: CPU/System/Utilization,
     * CPU/User/Utilization, CPU/Total/Utilization, and
     * Memory/Used.
     *
     * these metrics are generated in the
     * -onHarvestBefore method, which won't get called if
     * the measurements engine is initialized before the
     * harvestController, but if the measurements are
     * started too late, they will miss the first
     * -onHarvestBefore call of the harvester, and not
     * get posted.
     *
     * Session/Start will not get posted if the
     * measurements engine isn't initialized earlier
     * enough, but doesn't rely on -onHarvestBefore, so
     * it will still be posted if the measurements engine
     * is initialized too early.
     *
     * this is the goldilocks location for the
     * measurements engine initialization, before
     * harvester start, but after harvester
     * initialization.
     */
    [NRMAMeasurements initializeMeasurements];
#if TARGET_OS_WATCH
    if([WKExtension sharedExtension].applicationState != WKApplicationStateBackground) {
        [NRMAHarvestController start];
    }
#else
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateBackground) {
        [NRMAHarvestController start];
    }
#endif
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    // SESSION REPLAY INITIALIZATION
    if (@available(iOS 13.0, *)) {
        SessionReplayReporter *reporter = [[SessionReplayReporter alloc] initWithApplicationToken:_agentConfiguration.applicationToken.value url: [self->_agentConfiguration sessionReplayURL]];
        _sessionReplay = [[SessionReplayManager alloc] initWithReporter:reporter url: [self->_agentConfiguration sessionReplayURL]];
        // Starting replay reads it, and nothing can start replay yet: the harvester reaches the manager
        // through sharedInstance, which is nil until init returns.
        _sessionReplay.externalCaptureSource = [NewRelicAgentInternal sessionReplayExternalCaptureSource];

        if ([self isSessionReplayEnabled]) {
            [_sessionReplay checkForPreviousSessionFiles];
        }
    }
    
    // END SESSION REPLAY INITIALIZATION

#endif
}

// Initialize all of the categories which swizzle into existing classes.
- (void) initializeInstrumentation {
    static dispatch_once_t onceToken = 0;
    if (_NRMAAgentTestModeEnabled) {
        onceToken = 0;
    }
    dispatch_once(&onceToken,
                  ^{
        [NewRelicAgentInternal instrumentWebViews];

        if ([NRMAFlags shouldEnableNSURLSessionInstrumentation]) {
            [NRMAURLSessionOverride beginInstrumentation];
        }

        if ([NRMAFlags shouldEnableGestureInstrumentation]) {
            [self initializeGestureInstrumentation];
        }

        // Instrument NRNSURLConnection if not in 'experimental mode'
        if (![NRMAFlags shouldEnableExperimentalNetworkingInstrumentation]) {
            [NRMANSURLConnectionSupport instrumentNSURLConnection];
        }
    });
}

+ (void) instrumentWebViews {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    if ([NRMAFlags shouldEnableWebViewInstrumentation]) {
        [NRMAWKWebViewInstrumentation instrument];
    }
#endif
}

- (void) initializeGestureInstrumentation {
    if (![NRMAApplicationInstrumentation instrumentUIApplication]) {
        NRLOG_AGENT_VERBOSE(@"Failed to instrument UIApplication -sendAction:...");
    }

#if !TARGET_OS_WATCH
    if (![NRMATableViewIntrumentation instrument]) {
        NRLOG_AGENT_VERBOSE(@"failed to instrument UITableView.");
    }

    if (![NRMACollectionViewInstrumentation instrument]) {
        NRLOG_AGENT_VERBOSE(@"Failed to instrument UICollectionView.");
    }
    if (![NRMAGestureRecognizerInstrumentation instrumentUIGestureRecognizer]) {
        NRLOG_AGENT_VERBOSE(@"Failed to instrument gesture recognizer.");
    }
#endif

}

// De-initialize agent instrumentation
- (void) deinitializeInstrumentation {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    [NRMAWKWebViewInstrumentation deinstrument];
#endif
}

- (double) appBackgroundedTimeInMillis {
    return NanosToMillis(NRMA_NanosecondsFromTimeInterval(self->_appLastBackgrounded));
}

// The lock that should always be used when accessing the transaction data list.
- (id) dataLock {
    return self;
}

- (void) carrierNameNotificationDidUpdate:(NSNotification*)notification {
    [self.analyticsController setNRSessionAttribute:@"carrier"
                                              value:notification.object];
}

- (void) memoryUsageDidUpdate:(NSNotification*)notification {
    [self.analyticsController setNRSessionAttribute:@"memUsageMb"
                                              value:notification.object];
}

static NSString* kNRMAAnalyticsInitializationLock = @"AnalyticsInitializationLock";

- (void) initializeAnalytics {
    @synchronized(kNRMAAnalyticsInitializationLock) {
        // [NRMAAnalytics clearDuplicationStores];
        if(!self.analyticsController) {
            self.analyticsController = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:(long long)([self.appSessionStartDate timeIntervalSince1970] * 1000)];
        } else if(didFireEnterForeground && didFireEnterBackground) {
            // We are coming back to the foreground after having a background stint
            [self.analyticsController newSessionWithStartTime:(long long)([self.appSessionStartDate timeIntervalSince1970] * 1000)];
//            self.analyticsController = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:(long long)([self.appSessionStartDate timeIntervalSince1970] * 1000)];
        }

        // We are coming back to the foreground after having a background stint
    }

    [[NSNotificationCenter defaultCenter] postNotificationName:kNRMAAnalyticsInitializedNotification
                                                        object:nil
                                                      userInfo:@{kNRMAAnalyticsControllerKey:self.analyticsController}];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(carrierNameNotificationDidUpdate:)
                                                 name:kNRCarrierNameDidUpdateNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(memoryUsageDidUpdate:)
                                                 name:kNRMemoryUsageDidChangeNotification
                                               object:nil];

    [self.analyticsController setNRSessionAttribute:kNRMA_RA_uuid
                                              value:[NewRelicInternalUtils deviceId]];
    [self.analyticsController setNRSessionAttribute:kNRMA_RA_osName
                                              value:[NewRelicInternalUtils osName]];

#if TARGET_OS_WATCH
    NSString* systemVersion = [[WKInterfaceDevice currentDevice] systemVersion];
#else
    NSString* systemVersion = [[UIDevice currentDevice] systemVersion];
#endif
    NSArray* versionComponents = [systemVersion componentsSeparatedByString:@"."];
    NSString* majorVersion = @"unknown";
    if (versionComponents.count > 0) {
        majorVersion = versionComponents[0];
    }
    if (systemVersion.length <= 0) {
        systemVersion = @"unknown";
    }

    [self.analyticsController setNRSessionAttribute:kNRMA_RA_osMajorVersion
                                              value:majorVersion];
    [self.analyticsController setNRSessionAttribute:kNRMA_RA_osVersion
                                              value:systemVersion];
    [self.analyticsController setNRSessionAttribute:kNRMA_RA_deviceManufacturer
                                              value:@"Apple Inc."];
    [self.analyticsController setNRSessionAttribute:kNRMA_RA_deviceModel
                                              value:[NewRelicInternalUtils deviceModel]];
    [self.analyticsController setNRSessionAttribute:kNRMA_RA_newRelicVersion
                                              value:[NewRelicInternalUtils agentVersion]];
    NRMAConnectInformation *info = [NRMAAgentConfiguration connectionInformation];
    [self.analyticsController setNRSessionAttribute:kNRMA_RA_appBuild
                                              value:info.applicationInformation.appBuild];
    [self.analyticsController setNRSessionAttribute:kNRMA_RA_platform
                                              value:[NewRelicInternalUtils stringFromNRMAApplicationPlatform:info.deviceInformation.platform]];
    [self.analyticsController setNRSessionAttribute:kNRMA_RA_platformVersion
                                              value:info.deviceInformation.platformVersion ?: info.deviceInformation.agentVersion];

    NSString* vendorId = [NRMAUDIDManager deviceIdentifier];
    if (vendorId.length && ![NRMAFlags shouldSaltDeviceUUID]) {
        // Allows us to compare with UDID. Don't record the vendor Id if the device id is salted.
        [self.analyticsController setNRSessionAttribute:kNRMAVendorIDAttribute
                                                  value:vendorId];
    }


    [NRMAHarvestController addHarvestListener:self.analyticsController];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        // This will trigger the the kNRCarrierNameDidUpdateNotification
        [NewRelicInternalUtils carrierName];
    });
}

- (NSString*) currentSessionId {
    return [self agentConfiguration].sessionIdentifier;
}

- (void) onSessionStart {
    CFUUIDRef uuid = CFUUIDCreate(kCFAllocatorDefault);
    NSString* uuid_String = (__bridge_transfer NSString*)CFUUIDCreateString(kCFAllocatorDefault,
                                                                            uuid);
    self->_agentConfiguration.sessionIdentifier = uuid_String;

    CFRelease(uuid);
    if (self->_agentConfiguration.sessionIdentifier.length > 0) {
        NRMA_setSessionId([self->_agentConfiguration.sessionIdentifier UTF8String]);
    }

    NRMA_setSessionStartTime([NSString stringWithFormat:@"%lld",
                              (long long)NRMAMillisecondTimestamp()].UTF8String);

    NSString* backupStorePath = [NSString stringWithFormat:@"%@",[NewRelicInternalUtils getStorePath]];
    NSError* error = nil;

    [[NSFileManager defaultManager] createDirectoryAtPath:backupStorePath
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:&error];
    if (error) {
        NRLOG_AGENT_ERROR(@"NEWRELIC SETUP - Failed to create store directory: %@",error);
    }

    // Initializing analytics take a while. Take care executing time sensitive code after this point the since initializeAnalytics method will delay its execution.
    [self initializeAnalytics];
    NRMAReachability* r = [NewRelicInternalUtils reachability];
    NRMANetworkStatus status;
    @synchronized(r) {
#if TARGET_OS_WATCH
        status = [NewRelicInternalUtils currentReachabilityStatusTo:[NSURL URLWithString:[NewRelicInternalUtils collectorHostHexURL]]];
#else
        status = [r currentReachabilityStatus];
#endif
    }

    if ([NRMAFlags shouldEnableHandledExceptionEvents]) {
        self.handledExceptionsController = [[NRMAHandledExceptions alloc] initWithAnalyticsController:self.analyticsController
                                                                                     sessionStartTime:self.appSessionStartDate
                                                                                   agentConfiguration:self.agentConfiguration
                                                                                             platform:[NewRelicInternalUtils osName]
                                                                                            sessionId:[self currentSessionId]
                                                                                   attributeValidator:[[NRMAAttributeValidator alloc] init]];

        [NRMAHarvestController addHarvestListener:self.handledExceptionsController];
    }

#if TARGET_OS_IOS
    // Initialize JS Error Controller for Mobile Errors Protocol (iOS only - for React Native)
    if ([NRMAFlags shouldEnableJSErrorEvents]) {
        self.jsErrorController = [[JSErrorController alloc] initWithAnalyticsController:self.analyticsController
                                                                        sessionStartTime:self.appSessionStartDate
                                                                      agentConfiguration:self.agentConfiguration
                                                                                platform:kNRMAPlatformString_ReactNative
                                                                               sessionId:[self currentSessionId]
                                                                      attributeValidator:[[NRMAAttributeValidator alloc] init]];

        if (self.jsErrorController != nil) {

            // Use adapter to bridge Swift controller with harvest protocol
            NRMAJSErrorHarvestAdapter* harvestAdapter = [[NRMAJSErrorHarvestAdapter alloc] initWithController:self.jsErrorController];
            [NRMAHarvestController addHarvestListener:harvestAdapter];
        }
    }
#endif

    [self.analyticsController setNRSessionAttribute:@"sessionId"
                                              value:self->_agentConfiguration.sessionIdentifier];

    // Attempt to upload crash report files (if any exist)
    if ([NRMAFlags shouldEnableCrashReporting]) {
        if (status != NotReachable) { // Because we support offline mode check if we're online before sending the crash reports
            [[NRMAExceptionHandlerManager manager].uploader uploadCrashReports];
        }
    }

    // appInstallMetricGenerator will receive the 'new install' notification
    // before the harvester is setup and before the task queue is set up.
    // by adding the appInstallMetricGenerator to the harvestAwareListener
    // it will be signaled when the harvester is definitively available.
    [NRMAHarvestController addHarvestListener:self.appInstallMetricGenerator];
    [NRMAHarvestController addHarvestListener:self.appUpgradeMetricGenerator];
}

- (void) sessionReplayEndSession {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    // ERROR MODE
   // BOOL isSampled = [self isSessionReplaySampled];
    BOOL isEnabled = [self isSessionReplayEnabled];

    if ((isEnabled) || (_sessionReplay.isManuallyActive && isEnabled) || self->_sessionReplay.isRunning) {

        // ERROR MODE
   // if ((isSampled && isEnabled) || (_sessionReplay.isManuallyActive && isEnabled) || self->_sessionReplay.isRunning) {
        [_sessionReplay endSessionWithHarvest:isEnabled];
    }
#endif
}

- (void) uploadLogsIfSampled {
    NRMAHarvesterConfiguration* configuration = [NRMAHarvestController configuration];
    if (configuration == nil) {
        return;
    }

    BOOL isSampled = self.sampleSeed <= configuration.sampling_rate;
    BOOL isEnabled = configuration.log_reporting_enabled;
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    BOOL sessionReplayOverride = ([_sessionReplay isRunning] && ([_sessionReplay sessionReplayMode] == SessionReplayRecordingModeFull));
#else
    BOOL sessionReplayOverride = NO;
#endif
    // NRLOG_AGENT_VERBOSE(@"logging config: Sampling decision: %d, because seed <= rate: %f <= %f", isSampled, self.sampleSeed, configuration.sampling_rate);
    if (isEnabled && (isSampled || sessionReplayOverride) && [NRMAFlags shouldEnableLogReporting]) {
        // Do log upload
        [NRLogger enqueueLogUpload];
    }
}

- (void) checkAndHandleSessionTimeout {
    if ([[NRMASessionDurationManager shared] hasSessionExceeded]) {
        // Poke the clock so the next few harvests don't re-enqueue while this is pending.
        [[NRMASessionDurationManager shared] updateSessionStartTime:[NSDate date]];
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            if (self->_isShutdown) { return; }
            @synchronized(kNRMA_BGFG_MUTEX) { [self handle4HourSessionRestart]; }
        });
    }
}

- (void) sessionReplayStart {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    // always start session replay if its error or full
    // ERROR MODE
    if ([self isSessionReplayEnabled]) {
        SessionReplayRecordingMode m = [self determineRecordingMode];
        
        NRLOG_AGENT_DEBUG(@"Starting session replay with mode: %@", (m == SessionReplayRecordingModeFull) ? @"Full" : (m == SessionReplayRecordingModeError) ? @"Error" : @"Off");
        
        if (m != SessionReplayRecordingModeOff) {
            
            // Every caller either stopped replay first or may race another start (the harvester's
            // and -sessionReplayStartIfMissed at launch); a running replay keeps its mode.
            [_sessionReplay startIfNotRunningWith:m];

            // Only add hasReplay attribute if starting in full mode
            // For error mode, the attribute will be added when an error occurs
            // With an external capture source, it's added once the source's events are stored
            if (m == SessionReplayRecordingModeFull && !_sessionReplay.externalCaptureSource) {
                @synchronized(kNRMAAnalyticsInitializationLock) {
                    [self.analyticsController setNRSessionAttribute:kNRMA_RA_hasReplay value:[[NRMABool alloc] initWithBOOL:YES]];
                }
            }
        }
        else {
            // Sampled off. Report off, unless capture is still running (e.g. recordReplay()
            // was called before a reconnect re-ran this).
            [_sessionReplay resetRecordingModeIfStopped];
        }
    }
#endif
}

// The harvester starts inside -init, and with a stored configuration it applies the session
// replay config without a network round trip, often before +startWithApplicationToken: has
// assigned _sharedInstance. Its -sessionReplayStart then goes to nil and nothing retries it
// until the next foreground. Called once the agent is reachable; harmless if the harvester's
// start did land or is still queued, since -sessionReplayStart doesn't restart a running replay.
- (void) sessionReplayStartIfMissed {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    // -init doesn't start the harvester on a background launch (silent push, background fetch),
    // so there was no start to miss. The harvester starts replay when the app comes to the
    // foreground; recording now would put a background frame at the start of that replay.
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) {
        return;
    }
    NRMAHarvesterConfiguration* configuration = [NRMAHarvestController configuration];
    // Same check as the harvester's stored-configuration shortcut. Otherwise /connect is
    // still in flight and the harvester applies the collector's config when it returns.
    if (!configuration.isValid
        || ![configuration.application_token isEqualToString:_agentConfiguration.applicationToken.value]) {
        return;
    }
    if (configuration.has_session_replay_config) {
        [self sessionReplayStart];
        // The harvester's configuration post went to nil along with its start.
        [self publishSessionReplayConfiguration];
    }
#endif
}

- (void) sessionReplayDisabled {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    if(_sessionReplay != nil){
        [_sessionReplay stop];
        [_sessionReplay clearAllData];
        [_sessionReplay resetRecordingModeIfStopped];
        @synchronized(kNRMAAnalyticsInitializationLock) {
            [self.analyticsController removeNRSessionAttributeNamed:kNRMA_RA_hasReplay];
        }
    }
#endif
}

- (void) publishSessionReplayConfiguration {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    [_sessionReplay publishSessionConfiguration];
#endif
}

- (BOOL) recordReplay {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    if(![self isSessionReplayEnabled]){
        NRLOG_AGENT_WARNING(@"Session replay is not enabled in the remote config.");
        return false;
    }
    if(_sessionReplay != nil){
        BOOL success = [_sessionReplay manualRecordReplay];
        // With an external capture source, hasReplay waits for the source's events.
        if(success && !_sessionReplay.externalCaptureSource){
            @synchronized(kNRMAAnalyticsInitializationLock) {
                [self.analyticsController setNRSessionAttribute:kNRMA_RA_hasReplay value:[[NRMABool alloc] initWithBOOL:YES]];
            }
        }
        return success;
    }
    NRLOG_AGENT_WARNING(@"Agent is not initialized");
    return false;
#endif
    return false;
}

- (BOOL) pauseReplay {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    if(![self isSessionReplayEnabled]){
        NRLOG_AGENT_WARNING(@"Session replay is not enabled in the remote config.");
        return false;
    }
    if(_sessionReplay != nil){
        return [_sessionReplay manualPauseReplay];
    }
    NRLOG_AGENT_WARNING(@"Agent is not initialized");
    return false;
#endif
    return false;
}

+ (NSDictionary<NSString*, id>*) sessionReplayOffConfiguration {
    return @{ @"enabled": @NO, @"recordingMode": @"off" };
}

#if !TARGET_OS_TV && !TARGET_OS_WATCH
static NSString* NRMASessionReplayRecordingModeName(SessionReplayRecordingMode mode) {
    switch (mode) {
        case SessionReplayRecordingModeFull:  return @"full";
        case SessionReplayRecordingModeError: return @"error";
        default:                              return @"off";
    }
}

// Whether the configuration resolved with session replay enabled, and there's a manager to record it.
- (BOOL) isSessionReplayResolvedAndEnabled:(NRMAHarvesterConfiguration*)config {
    return config != nil && config.has_session_replay_config && config.session_replay_enabled && _sessionReplay != nil;
}
#endif

// Resolved session replay configuration for consumers that produce their own replay
// (e.g. the Flutter agent). Immutable, and safe to read from any thread.
- (NSDictionary<NSString*, id>*) sessionReplayConfiguration {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    NRMAHarvesterConfiguration* config = [NRMAHarvestController configuration];
    if (![self isSessionReplayResolvedAndEnabled:config]) {
        return [NewRelicAgentInternal sessionReplayOffConfiguration];
    }

    SessionReplayMaskingMode maskingMode = config.session_replay_mode;
    if (maskingMode == nil) {
        maskingMode = SessionReplayMaskingModeDefault;
    }

    return @{
        @"enabled":             @YES,
        @"mode":                maskingMode,
        @"recordingMode":       NRMASessionReplayRecordingModeName([_sessionReplay sessionReplayMode]),
        @"maskApplicationText": @(config.session_replay_maskApplicationText),
        @"maskUserInputText":   @(config.session_replay_maskUserInputText),
        @"maskAllImages":       @(config.session_replay_maskAllImages),
        @"maskAllUserTouches":  @(config.session_replay_maskAllUserTouches),
    };
#else
    return [NewRelicAgentInternal sessionReplayOffConfiguration];
#endif
}

// Only cheap checks run on the calling thread. The events are parsed and stored on the replay queue.
- (NSString*) recordSessionReplayEvents:(NSString*)eventsJSON {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    // With native capture on, its harvest clears the folder the events are stored in.
    if (_sessionReplay == nil || !_sessionReplay.externalCaptureSource) {
        return kNRSessionReplayIngestDroppedDisabled;
    }
    // The same check and mode the configuration getter reports.
    SessionReplayRecordingMode mode = [_sessionReplay sessionReplayMode];
    if (![self isSessionReplayResolvedAndEnabled:[NRMAHarvestController configuration]]
        || (mode != SessionReplayRecordingModeFull && mode != SessionReplayRecordingModeError)) {
        return kNRSessionReplayIngestDroppedDisabled;
    }
    if (eventsJSON.length == 0) {
        return kNRSessionReplayIngestDroppedInvalid;
    }
    // Zero for a non-empty string means it can't be encoded as UTF-8.
    NSUInteger utf8Length = [eventsJSON lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (utf8Length == 0) {
        return kNRSessionReplayIngestDroppedInvalid;
    }
    [_sessionReplay recordExternalEvents:eventsJSON];
    return kNRSessionReplayIngestAccepted;
#else
    return kNRSessionReplayIngestDroppedDisabled;
#endif
}

+ (BOOL) sessionReplayExternalCaptureSource {
    return [NRMAAgentConfiguration getPlatform] == NRMAPlatform_Flutter;
}

- (void) sessionReplayStoredExternalEvents {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    @synchronized(kNRMAAnalyticsInitializationLock) {
        [self.analyticsController setNRSessionAttribute:kNRMA_RA_hasReplay value:[[NRMABool alloc] initWithBOOL:YES]];
    }
#endif
}

- (void)sessionReplayOnError:(NSError *_Nullable)error {
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    if (_sessionReplay != nil) {
        [_sessionReplay onError:error];
        // With an external capture source, hasReplay waits for the source's events.
        if (!_sessionReplay.externalCaptureSource) {
            @synchronized(kNRMAAnalyticsInitializationLock) {
                [self.analyticsController setNRSessionAttribute:kNRMA_RA_hasReplay value:[[NRMABool alloc] initWithBOOL:YES]];
            }
        }
    }
#endif
}

#if TARGET_OS_IOS
- (BOOL) recordJavascriptErrorWithName:(NSString*)name
                               message:(NSString*)message
                            stackTrace:(NSString*)stackTrace
                               isFatal:(BOOL)isFatal
                  additionalAttributes:(NSDictionary* _Nullable)additionalAttributes {
    JSErrorController* controller = self.jsErrorController;

    if (controller == nil) {
        NRLOG_AGENT_ERROR(@"JS Error Controller is not initialized. Cannot record JS error.");
        return NO;
    }

    [self sessionReplayOnError:nil];

    [controller recordJSError:name
                     message:message
                  stackTrace:stackTrace
                     isFatal:isFatal
        additionalAttributes:additionalAttributes];

    return YES;
}
#endif

static const NSString *kNRMA_BGFG_MUTEX = @"com.newrelic.bgfg.mutex";
static const NSString *kNRMA_APPLICATION_WILL_TERMINATE =
@"com.newrelic.appWillTerm";

- (void)applicationWillEnterForeground {
    
    if (_isShutdown) {
        return;
    }

#if TARGET_OS_WATCH
    _currentApplicationState = WKApplicationStateActive;
#else
    _currentApplicationState = UIApplicationStateActive;
#endif
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT,
                                             0),
                   ^{
        @synchronized(kNRMA_BGFG_MUTEX) {
            @synchronized(kNRMA_APPLICATION_WILL_TERMINATE) {

                if (didFireEnterForeground == YES) {
                    return;
                }
                didFireEnterForeground = YES;

                if([NRMAFlags shouldEnableBackgroundReporting] && didFireEnterBackground) {
                    [self.analyticsController addCustomEvent:@"Return Harvest" withAttributes:nil];
                    [NewRelicAgentInternal harvestNow];
                }


                /*
                 * NRMAMeasurements must be started before the
                 * harvest controller Or else there is a chance the
                 * first data post will not have expected system
                 * metrics: CPU/System/Utilization,
                 * CPU/User/Utilization, CPU/Total/Utilization, and
                 * Memory/Used.
                 *
                 * these metrics are generated in the
                 * -onHarvestBefore method, which won't get called if
                 * the measurements engine is initialized before the
                 * harvestController, but if the measurements are
                 * started too late, they will miss the first
                 * -onHarvestBefore call of the harvester, and not
                 * get posted.
                 *
                 * Session/Start will not get posted if the
                 * measurements engine isn't initialized earlier
                 * enough, but doesn't rely on -onHarvestBefore, so
                 * it will still be posted if the measurements engine
                 * is initialized too early.
                 *
                 * this is the goldilocks location for the
                 * measurements engine initialization, before
                 * harvester start, but after harvester
                 * initialization.
                 */
                [self sessionStartInitialization];
                didFireEnterBackground = NO;
                
                NRMAUserActionBuilder* builder = [[NRMAUserActionBuilder alloc] init];
                [builder withActionType:kNRMAUserActionAppLaunch];
                NRMAUserAction* backgroundGesture = [builder build];
                [self.analyticsController recordUserAction:backgroundGesture];
            }
        }
    });
}

#if !TARGET_OS_WATCH
- (void) applicationWillEnterForeground:(UIApplication*)application {
    [self applicationWillEnterForeground];
}
#endif

- (void) sessionStartInitialization {

    [self makeSampleSeeds];

    self.appSessionStartDate = [NSDate date];
    [NRMACPUVitals setAppStartCPUTime];

    [NRMAMeasurements shutdown];
    [NRMAHarvestController stop];

    [NRMAHarvestController initialize:self->_agentConfiguration];

    [NRMAMeasurements initializeMeasurements];
    [NRMAHarvestController start];

    // Update session duration manager with new session start time for 4-hour session timeout
    [[NRMASessionDurationManager shared] updateSessionStartTime:self.appSessionStartDate];
    [self onSessionStart];
}

- (void) startNewSessionForUserId:(NSString* _Nullable)userId {
    @synchronized(kNRMA_BGFG_MUTEX) {
        [self.analyticsController newSession];
        [self sessionReplayEndSession];
        [NewRelicAgentInternal harvestNow];
        [self sessionStartInitialization];
        if (userId) {
            [self.analyticsController setSessionAttribute:kNRMA_Attrib_userId
                                                    value:userId
                                               persistent:YES];
        } else {
            [self.analyticsController removeSessionAttributeNamed:kNRMA_Attrib_userId];
        }
    }
}

- (void) handle4HourSessionRestart {
    NRLOG_AGENT_DEBUG(@"Executing 4-hour automatic session restart");

    // End current session (adds sessionDuration attribute and Session event)
    [self.analyticsController newSession];

    // Create Session/Duration metric (matches background behavior)
    NSTimeInterval sessionLength = [[NSDate date] timeIntervalSinceDate:self.appSessionStartDate];
    [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:@"Session/Duration"
                                                    value:[NSNumber numberWithDouble:sessionLength]
                                                    scope:nil]];
    
    // Add supportability metric for tracking
    [NRMASupportMetricHelper enqueue4HourSessionRestartMetric];

    // Trigger harvest to send all pending data before restart
    [[NRMAHarvestController harvestController].harvester execute];
    
    [[NewRelicAgentInternal sharedInstance] sessionReplayEndSession];

    // Restart session: new session ID, new sample seeds, restart harvest
    [self sessionStartInitialization];

    // Restart session replay if enabled
    #if !TARGET_OS_TV && !TARGET_OS_WATCH
    if (@available(iOS 13.0, *)) {
        if ([self isSessionReplayEnabled] && [self isSessionReplaySampled]) {
            [self sessionReplayStart];
        }
    }
    #endif
}

#if !TARGET_OS_WATCH
// Queues a background task to send data to the New Relic service if anything is pending.
static UIBackgroundTaskIdentifier background_task;
#endif

- (void) applicationDidEnterBackground {

    if (_isShutdown) {
        return;
    }

    if (didFireEnterForeground != YES) {
        NRLOG_AGENT_VERBOSE(@"applicationDidEnterBackground called before didEnterForeground called.");
        return;
    }
    // We are leaving the background.
    didFireEnterForeground = NO;
    didFireEnterBackground = YES;

#if TARGET_OS_WATCH
    _currentApplicationState = WKApplicationStateBackground;
#else
    _currentApplicationState = UIApplicationStateBackground;
#endif
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    if (controller) {
        [controller.harvestTimer stop];
    }


    // Disable observers.
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:kNRCarrierNameDidUpdateNotification
                                                  object:nil];

    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:kNRMemoryUsageDidChangeNotification
                                                  object:nil];

    NRLOG_AGENT_INFO(@"applicationDidEnterBackground");
#ifndef  DISABLE_NR_EXCEPTION_WRAPPER
    @try {
#endif
        [NRMATraceController completeActivityTrace];

        [NRMAInteractionHistoryObjCInterface deallocInteractionHistory];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    } @catch (NSException* exception) {
        [NRMAExceptionHandler logException:exception
                                     class:NSStringFromClass([self class])
                                  selector:NSStringFromSelector(_cmd)];
    }
#endif
    // Record the time at which the app goes to the background.
    self->_appLastBackgrounded = mach_absolute_time();
    // Check if the iOS version supports multitasking.
#if TARGET_OS_WATCH
    NSProcessInfo *processInfo = [NSProcessInfo processInfo];
    // Mark the start of the background task
    [processInfo performExpiringActivityWithReason:@"harvestOnAppBackground"
                                        usingBlock:^(BOOL expired) {
        if(expired) {
            NRLOG_AGENT_VERBOSE(@"Unable to send watchOS OnAppBackground harvest - activity expired");
            return;
        }

        @synchronized (kNRMA_BGFG_MUTEX) {
            if(didFireEnterForeground) {
                // Entered foreground before we could finish background harvest
                NRLOG_AGENT_VERBOSE(@"Entered Foreground before background could complete. Bailing out of background logging");
                return;
            }

            @synchronized (kNRMA_APPLICATION_WILL_TERMINATE) {

                NSTimeInterval sessionLength = [[NSDate date] timeIntervalSinceDate:self.appSessionStartDate];
#ifndef DISABLE_NRMA_EXCEPTION_WRAPPER
                @try {
#endif
                    self.gestureFacade = nil;
                    [self.analyticsController sessionWillEnd];
                    [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:@"Session/Duration"
                                                                    value:[NSNumber numberWithDouble:sessionLength] scope:nil]];
#ifndef DISABLE_NRMA_EXCEPTION_WRAPPER
                } @catch (NSException *exception) {
                    [NRMAExceptionHandler logException:exception
                                                 class:NSStringFromClass([self class])
                                              selector:NSStringFromSelector(_cmd)];
                }
#endif
            }
#ifndef DISABLE_NRMA_EXCEPTION_WRAPPER
            @try {
#endif
                NRLOG_AGENT_VERBOSE(@"Harvesting data in background");
                NRMAHarvestController* controller = [NRMAHarvestController harvestController];
                NRMAHarvester* harvester = [controller harvester];
                if (harvester) {
                    [harvester execute];
                }
#ifndef DISABLE_NRMA_EXCEPTION_WRAPPER
            } @catch (NSException *exception) {
                [NRMAExceptionHandler logException:exception
                                             class:NSStringFromClass([NRMAHarvester class])
                                          selector:@"execute"];
            } @finally {
                if ([NRMAFlags shouldEnableBackgroundReporting]) {
                    NRLOG_VERBOSE(@"Not calling agentShutdown since BackgroundInstrumentation is enabled.");
                } else {
                    [self agentShutdown];
                }
            }
#endif
            NRLOG_AGENT_VERBOSE(@"Background Harvest Complete");
        }
    }];

#else

    if ([[UIDevice currentDevice] respondsToSelector:@selector(isMultitaskingSupported)] &&
        [[UIDevice currentDevice] isMultitaskingSupported]) {

        // Current One time background task is dispatched upon going to the background.
        UIApplication* application = [UIApplication sharedApplication];

        // Mark the start of our background task.
        background_task = [application beginBackgroundTaskWithExpirationHandler:^{
            // This handler fires when our remaining background time approaches 0.  We should not get here normally.
            [application endBackgroundTask:background_task];
            background_task = UIBackgroundTaskInvalid;
        }];

        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT,
                                                 0),
                       ^{
            @synchronized(kNRMA_BGFG_MUTEX) {
                if (didFireEnterForeground == YES) {
                    // We set this to NO when we entered the background, if this is YES, then we have entered the foreground before this stuff could fire, so let's cancel doing this.
                    NRLOG_AGENT_VERBOSE(@"entered foreground before background could complete, bailing out of background logging.");
                    return;
                }
                @synchronized(kNRMA_APPLICATION_WILL_TERMINATE) {
        
                    NSTimeInterval sessionLength = [[NSDate date] timeIntervalSinceDate:self.appSessionStartDate];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
                    @try {
                        
                        NRMAUserActionBuilder* builder = [[NRMAUserActionBuilder alloc] init];
                        [builder withActionType:kNRMAUserActionAppBackground];
                        NRMAUserAction* backgroundGesture = [builder build];
                        [self.analyticsController recordUserAction:backgroundGesture];
#endif
                        self.gestureFacade = nil;
                        [self.analyticsController sessionWillEnd];
                        [NRMATaskQueue queue:[[NRMAMetric alloc]        initWithName:@"Session/Duration"
                                                                               value:[NSNumber numberWithDouble:sessionLength]
                                                                               scope:nil]];


#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
                    } @catch (NSException* exception) {
                        [NRMAExceptionHandler        logException:exception
                                                            class:NSStringFromClass([self class])
                                                         selector:NSStringFromSelector(_cmd)];
                    }
#endif
                } // End synchronized block.
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
                @try {
#endif

                    // Currently this is where the actual harvest occurs when we go to background
                    NRLOG_AGENT_VERBOSE(@"Harvesting data in background");
                    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
                    NRMAHarvester* harvester = [controller harvester];
                    if (harvester) {
                        [harvester execute];
                    }

#if !TARGET_OS_TV && !TARGET_OS_WATCH
                    [self sessionReplayEndSession];
#endif
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
                } @catch (NSException* exception) {
                    [NRMAExceptionHandler        logException:exception
                                                        class:NSStringFromClass([NRMAHarvester class])
                                                     selector:@"execute"];
                } @finally {

                    if ([NRMAFlags shouldEnableBackgroundReporting]) {
                        NRLOG_AGENT_VERBOSE(@"Not calling agentShutdown since BackgroundInstrumentation is enabled.");
                    } else {
                        [self agentShutdown];
                    }
                }
#endif

                NRLOG_AGENT_VERBOSE(@"Background harvest complete.");
#if !TARGET_OS_WATCH

                [application endBackgroundTask:background_task];
                // Invalidate the background_task.
                background_task = UIBackgroundTaskInvalid;

                if ([NRMAFlags shouldEnableBackgroundReporting]) {
                    // Schedule the next background harvest.
                    [self scheduleHeartbeatTask];
                }
#endif
            }
        });
    } else {
        [NRMAHarvestController stop];
        NRLOG_AGENT_ERROR(@"Multitasking is not supported.  Clearing data.");
    }
#endif
}

#if !TARGET_OS_WATCH
- (void) applicationDidEnterBackground:(UIApplication*)application {
    [self applicationDidEnterBackground];
}
#endif

- (void) agentShutdown {
    [NRMAMeasurements shutdown];

    [NRMAHarvestController removeHarvestListener:self.analyticsController];
    [NRMAHarvestController removeHarvestListener:self.appInstallMetricGenerator];
    [NRMAHarvestController removeHarvestListener:self.appUpgradeMetricGenerator];
    if ([NRMAFlags shouldEnableHandledExceptionEvents]) {
        [NRMAHarvestController removeHarvestListener:self.handledExceptionsController];
    }

    [NRMAHarvestController stop];
    // Handled exceptions depends on analyticsController destruct first.
    self.handledExceptionsController = nil;

    @synchronized(kNRMAAnalyticsInitializationLock) {
        self.analyticsController = nil;
    }

    [NRMALastActivityTraceController clearLastActivityStamp];
}


void applicationDidEnterBackgroundCF(void) {
    NRLOG_AGENT_VERBOSE(@"applicationDidEnterBackground called before didEnterForeground called.");
    return;
}

#if !TARGET_OS_WATCH
// We only support background fetch in iOS 13+
- (void) scheduleHeartbeatTask {
    if (@available(iOS 13.0, *)) {
        BGAppRefreshTaskRequest *request = [[BGAppRefreshTaskRequest alloc] initWithIdentifier:[[NSBundle mainBundle] bundleIdentifier]];
        request.earliestBeginDate = nil;//[NSDate dateWithTimeIntervalSinceNow:5 * 60];

        NSError *error = nil;

        [[BGTaskScheduler sharedScheduler] submitTaskRequest:request error:&error];

        if (error) {
            NRLOG_AGENT_ERROR(@"Error schedule heartbeat: %@", error);
        }
        else {
            NRLOG_AGENT_VERBOSE(@"Scheduled heartbeat");

        }
    }
}

- (void) handleAppRefreshTask:(BGAppRefreshTask *)task {
    NRLOG_AGENT_VERBOSE(@"handleAppRefreshTask BGAppRefreshTask");
    if (@available(iOS 13.0, *)) {

        // We always reschedule the heartbeat task.
        [self scheduleHeartbeatTask];

        __weak BGAppRefreshTask *weakTask = task;

        [task setExpirationHandler:^{
            __strong BGAppRefreshTask *strongTask = weakTask;
            if (strongTask) {
                [strongTask setTaskCompletedWithSuccess:false];
            }
        }];

        NRMAHarvestController* controller = [NRMAHarvestController harvestController];
        NRMAHarvester* harvester = [controller harvester];
        if (harvester) {
            [harvester execute];
        }

        [task setTaskCompletedWithSuccess:true];
    }
    else {
        NRLOG_AGENT_VERBOSE(@"No background tasks pre iOS 13");

    }

}
#endif
+ (BOOL) harvestNow {
    return [NRMAHarvestController harvestNow];
}

+ (void) shutdown {
    if ([[NewRelicAgentInternal sharedInstance] enabled]) {

        // If shutdown is called when we are already shutdown, do nothing.
        if ([[NewRelicAgentInternal sharedInstance] isShutdown]) {
            NRLOG_AGENT_INFO(@"Agent is shutdown.");
            return;
        }

        NRLOG_AGENT_INFO(@"Shutting down agent for duration of application lifetime.");

        // * CLEAR EXISTING HARVESTABLE DATA *//

        // Clear harvestData
        NRMAHarvestController* controller = [NRMAHarvestController harvestController];
        NRMAHarvester* harvester = [controller harvester];
        NRMAHarvestData* harvestData = [harvester harvestData];
        if (harvestData) {
            [harvestData clear];
        }

        // Clear activity traces
        [NRMATraceController cleanup];

        // Clear stored Events and stored attributes.
        [NRMAAnalytics clearDuplicationStores];
        [[NewRelicAgentInternal sharedInstance].analyticsController clearLastSessionsAnalytics];

        // Clear measurementEngine
        [NRMAMeasurements drain];

        // * PERFORM FINAL SUPPORTABILITY METRIC SEND *//

        // Emit a supportability metric recording events successfully queued vs. evicted
        // for this agent run, matching the Android agent's session-end summary metric.
        NSUInteger eventsRecorded = [[NewRelicAgentInternal sharedInstance].analyticsController getEventsRecordedCount];
        NSUInteger eventsEvicted = [[NewRelicAgentInternal sharedInstance].analyticsController getEventsEvictedCount];
        [NRMASupportMetricHelper enqueueEventRecordedMetric:eventsRecorded evicted:eventsEvicted];

        // If the agent is connected, it should have no problem performing an adhoc harvest right now containing Shutdown support metric.
        [NRMASupportMetricHelper enqueueStopAgentMetric];

        
        [NRMAHarvestController harvestNow];

        // * ACTUAL SHUT DOWN *//

        // Delete stored device ID.
        [NRMAUDIDManager deleteStoredID];

        // Stored device data, Metadata and crash file are cleared when crash upload.
#ifndef  DISABLE_NR_EXCEPTION_WRAPPER
    @try {
#endif
        [NRMATraceController completeActivityTrace];

        [NRMAInteractionHistoryObjCInterface deallocInteractionHistory];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    } @catch (NSException* exception) {
        [NRMAExceptionHandler logException:exception
                                     class:NSStringFromClass([self class])
                                  selector:NSStringFromSelector(_cmd)];
    }
#endif

        // Clear stored user defaults
        if (harvester) {
            [harvester clearStoredConnectionInformation];
            [harvester clearStoredHarvesterConfiguration];
            [harvester clearStoredApplicationIdentifier];
        }

        [[NewRelicAgentInternal sharedInstance] agentShutdown];

        if (controller) {
            [controller.harvestTimer stop];
        }

        // Disable observers.
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                        name:kNRCarrierNameDidUpdateNotification
                                                      object:nil];
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                        name:kNRMemoryUsageDidChangeNotification
                                                      object:nil];
#if !TARGET_OS_WATCH
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                        name:UIApplicationDidEnterBackgroundNotification
                                                      object:[UIApplication sharedApplication]];
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                        name:UIApplicationWillEnterForegroundNotification
                                                      object:[UIApplication sharedApplication]];
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                        name:UIApplicationWillTerminateNotification
                                                      object:[UIApplication sharedApplication]];
#endif
        // # disable logging
        [NRLogger setLogLevels:NRLogLevelNone];
        [NRLogger clearLog];

#if !TARGET_OS_WATCH
        if (background_task != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:background_task];
            // Invalidate the background_task.
            background_task = UIBackgroundTaskInvalid;
        }
#endif
        // NOTE: We are leaving things swizzled in:
        // 1. NRMAURLSessionOverride
        // 2. NRMAMethodProfiler.
        // 3. NRMAWKWebViewInstrumentation.
        // It may be unsafe to attempt de-swizzling everything during runtime.

        // Set permanent shutdown flag.
        [NewRelicAgentInternal sharedInstance].isShutdown = true;

        // * END SHUT DOWN *//
    }
    else {
        NRLOG_AGENT_INFO(@"Failed to shut down agent, its not enabled yet.");
    }
}

+ (void) startWithApplicationToken:(NSString*)appToken
               andCollectorAddress:(NSString*)url {

    if ([NewRelicAgentInternal sharedInstance].isShutdown) {
        NRLOG_AGENT_INFO(@"Agent is shut down for duration of applications lifetime. (This is because shutdown() was called.) Please restart the application and call NewRelic.startWithApplicationToken() to reenable.");
        return;
    }

    [self startWithApplicationToken:appToken
                andCollectorAddress:url
           andCrashCollectorAddress:nil];
}

+ (void) startWithApplicationToken:(NSString*)appToken
               andCollectorAddress:(NSString*)url
          andCrashCollectorAddress:(NSString*)crashCollector {

    static dispatch_once_t onceToken = 0;
    if (_NRMAAgentTestModeEnabled) {
        onceToken = 0;
    }

    if (!appToken.length) {
        NRLOG_AGENT_ERROR(@"appToken must not be nil. Agent start aborted.");
        return;
    }

    if (url.length && ![url isEqualToString:kNRMA_DEFAULT_COLLECTOR_HOST]) {
        NRLOG_AGENT_INFO(@"Using a custom collector address (%@).", url);
        [NRMASupportMetricHelper enqueueCustomCollectorAddressMetric];
    }
    if (crashCollector.length && ![crashCollector isEqualToString:kNRMA_DEFAULT_CRASH_COLLECTOR_HOST]) {
        NRLOG_AGENT_INFO(@"Using a custom crash collector address (%@).", crashCollector);
        [NRMASupportMetricHelper enqueueCustomCrashCollectorAddressMetric];
    }


    dispatch_once(&onceToken,
                  ^{
        _sharedInstance = [[NewRelicAgentInternal alloc] initWithCollectorAddress:url
                                                            crashCollectorAddress:crashCollector
                                                              andApplicationToken:[[NRMAAppToken alloc] initWithApplicationToken:appToken]];

        if ([NewRelicAgentInternal sharedInstance].enabled) {
            NRLOG_AGENT_INFO(@"The New Relic Agent started");
            [_sharedInstance sessionReplayStartIfMissed];
        } else {
            NRLOG_AGENT_INFO(@"The New Relic Agent is disabled");
        }
    });
}

#pragma mark - Session Replay Management

#pragma mark - Masked Elements Management

- (BOOL)isAccessibilityIdentifierMasked:(NSString *)identifier {
    if (identifier.length == 0) {
        return NO;
    }

    NRMAHarvesterConfiguration* config = [NRMAHarvestController configuration];
    if (config == nil) {
        return NO;
    }

    BOOL isMasked = NO;
    @synchronized(config.session_replay_maskedAccessibilityIdentifiers) {
        isMasked = [config.session_replay_maskedAccessibilityIdentifiers containsObject:identifier];
    }
    return isMasked;
}

- (BOOL)isClassNameMasked:(NSString *)className {
    if (className.length == 0) {
        return NO;
    }

    NRMAHarvesterConfiguration* config = [NRMAHarvestController configuration];
    if (config == nil) {
        return NO;
    }

    BOOL isMasked = NO;
    @synchronized(config.session_replay_maskedClassNames) {
        isMasked = [config.session_replay_maskedClassNames containsObject:className];
    }
    return isMasked;
}

#pragma mark - Unmasked Elements Management

- (BOOL)isAccessibilityIdentifierUnmasked:(NSString *)identifier {
    if (identifier.length == 0) {
        return NO;
    }

    NRMAHarvesterConfiguration* config = [NRMAHarvestController configuration];
    if (config == nil) {
        return NO;
    }

    BOOL isUnmasked = NO;
    @synchronized(config.session_replay_unmaskedAccessibilityIdentifiers) {
        isUnmasked = [config.session_replay_unmaskedAccessibilityIdentifiers containsObject:identifier];
    }
    return isUnmasked;
}

- (BOOL)isClassNameUnmasked:(NSString *)className {
    if (className.length == 0) {
        return NO;
    }

    NRMAHarvesterConfiguration* config = [NRMAHarvestController configuration];
    if (config == nil) {
        return NO;
    }

    BOOL isUnmasked = NO;
    @synchronized(config.session_replay_unmaskedClassNames) {
        isUnmasked = [config.session_replay_unmaskedClassNames containsObject:className];
    }
    return isUnmasked;
}


// SANPLING AND ERRORED SESSION SESSION REPLAY

- (void) makeSampleSeeds {
    NRLOG_AGENT_DEBUG(@"config: RESEEDING");

    // generates double numbers between 0.000000 and 100.000000
    self.sampleSeed = ((float)arc4random_uniform(100000001) / 1000000);
    self.sessionReplaySampleSeed = ((float)arc4random_uniform(100000001) / 1000000);
    self.sessionReplayErrorSampleSeed = ((float)arc4random_uniform(100000001) / 1000000);

    NRLOG_AGENT_DEBUG(@"config: newSeed = %f", _sampleSeed);
    NRLOG_AGENT_DEBUG(@"config: sessionReplaySampleSeed = %f", _sessionReplaySampleSeed);
    NRLOG_AGENT_DEBUG(@"config: sessionReplayErrorSampleSeed = %f", _sessionReplayErrorSampleSeed);
}

- (BOOL) isSessionReplaySampled {
    double sampleRate = 100.0;
    if ( [NRMAHarvestController configuration] != nil) {
        sampleRate = [NRMAHarvestController configuration].session_replay_sampling_rate;
    }
    else {
        NRLOG_AGENT_DEBUG(@"isSessionReplaySampled using default rate of 100.0");
    }
    NRLOG_AGENT_DEBUG(@"isSessionReplaySampled session replay config: Sampling decision: %d, because seed <= rate: %f <= %f", (self.sessionReplaySampleSeed <= sampleRate), [[NewRelicAgentInternal sharedInstance] sessionReplaySampleSeed], sampleRate);

    return (self.sessionReplaySampleSeed <= sampleRate);
}

- (BOOL) isSessionReplayErrorSampled {
    double errorSampleRate = 0.0;
    if ( [NRMAHarvestController configuration] != nil) {
        errorSampleRate = [NRMAHarvestController configuration].session_replay_error_sampling_rate;
    }
    else {
        NRLOG_AGENT_DEBUG(@"isSessionReplaErrorSampled using default rate of 100.0");
    }
    NRLOG_AGENT_DEBUG(@"isSessionReplaErrorSampled session replay config: ERROR Sampling decision: %d, because seed <= rate: %f <= %f", (self.sessionReplayErrorSampleSeed <= errorSampleRate), [[NewRelicAgentInternal sharedInstance] sessionReplayErrorSampleSeed], errorSampleRate);

    return (self.sessionReplayErrorSampleSeed <= errorSampleRate);
}

- (BOOL) isSessionReplayEnabled {
    BOOL isEnabled = false;
    if ( [NRMAHarvestController configuration] != nil) {
        isEnabled = [NRMAHarvestController configuration].session_replay_enabled;
    }
    else {
        // NRLOG_AGENT_DEBUG(@"isSessionReplayEnabled using default value of false");
    }
    // NRLOG_AGENT_DEBUG(@"isSessionReplayEnabled using value: %@", isEnabled ? @"true" : @"false");

    return isEnabled;
}

/**
 * Determines the appropriate SessionReplay recording mode based on the sampling configuration.
 *
 * Logic:
 * - If isSampled() is true: use FULL mode (continuous recording and sending)
 * - Else if isErrorSampled() is true: use ERROR mode (buffering only, send on error)
 * - Otherwise: use OFF mode (no recording)
 *
 * @param config The SessionReplayConfiguration with sampling rates
 * @return The determined SessionReplayMode
 */
- (SessionReplayRecordingMode) determineRecordingMode {
    if ([self isSessionReplaySampled]) {
        return SessionReplayRecordingModeFull;
    }
    else if ([self isSessionReplayErrorSampled]) {
        return SessionReplayRecordingModeError;
    }
    else {
        return SessionReplayRecordingModeOff;
    }
}

// END SAMPLING AND ERRORED SESSION SESSION REPLAY

@end
