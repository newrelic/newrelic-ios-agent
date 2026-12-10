//
//  NRMASupportMetricHelper.m
//  Agent
//
//  Created by Chris Dillard on 7/12/22.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "NRMASupportMetricHelper.h"
#import "NewRelicInternalUtils.h"
#import "NRMAMeasurements.h"
#import "NRMATaskQueue.h"
#import "NRMAFlags.h"
#import "NRMAStartTimer.h"

@implementation NRMASupportMetricHelper

static NSMutableArray<NRMAMetric *> *deferredMetrics;

+ (void) initialize {
    deferredMetrics = [NSMutableArray array];
}

// The value _additionalValue being non-nil means that this is a Data Usage Supportability Metric.
+ (void) enqueueDataUseMetric:(NSString*)subDestination size:(long)size received:(long)received {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];
    
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:kNRMABytesOutSupportabilityFormatString, nativePlatform, platform, kNRMACollectorDest, subDestination]
                                                             value:[NSNumber numberWithLongLong:size]
                                                             scope:@""
                                                   produceUnscoped:YES
                                                   additionalValue:[NSNumber numberWithLongLong:received]]];
    }

}

+ (void) enqueueFeatureFlagMetric:(BOOL)enabled features:(NRMAFeatureFlags)features {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    for (NSString *name in [NRMAFlags namesForFlags:features]) {
        NSString* featureFlagString = [NSString stringWithFormat:@"Supportability/Mobile/%@/%@/API/%@/%@",
                                       nativePlatform, kPlatformPlaceholder, enabled ? @"enableFeature" : @"disableFeature", name];
        @synchronized (deferredMetrics) {
            [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:featureFlagString
                                                                  value:[NSNumber numberWithLongLong:1]
                                                                  scope:@""
                                                        produceUnscoped:YES
                                                        additionalValue:nil]];
        }
    }
}

+ (void) enqueueInstallMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAAppInstallMetric
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueMaxPayloadSizeLimitMetric:(NSString*)endpoint {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];

    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat: kNRMAMaxPayloadSizeLimitSupportabilityFormatString, nativePlatform, platform, kNRMACollectorDest, endpoint]
                                                              value:@1
                                                              scope:nil]];
    }

}

+ (void) enqueueOfflinePayloadMetric:(long)size {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];
    
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat: kNRMAOfflineSupportabilityFormatString, nativePlatform, platform, kNRMACollectorDest]
                                                              value:[NSNumber numberWithLongLong:size]
                                                              scope:nil]];
    }
}

+ (void) enqueueUpgradeMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAAppUpgradeMetric
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueStopAgentMetric {
    NSString* metricString = [NSString stringWithFormat:kNRMAStopAgentMetricFormatString, [NewRelicInternalUtils osName], kPlatformPlaceholder];
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:metricString
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueConfigurationUpdateMetric {
    NSString* metricString = [NSString stringWithFormat:kNRMAConfigurationUpdated, [NewRelicInternalUtils osName], kPlatformPlaceholder];
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:metricString
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueRateLimitBackoffMetric:(NSTimeInterval)backoffSeconds {
    NSString* metricString = [NSString stringWithFormat:kNRMARateLimitBackoffMetricFormatString, [NewRelicInternalUtils osName], kPlatformPlaceholder];
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:metricString
                                                              value:[NSNumber numberWithDouble:backoffSeconds]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

+ (void) enqueueMaxBufferTimeConfiguration:(unsigned int)seconds {
    NSString* nativePlatform = [NewRelicInternalUtils osName];

    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:@"Supportability/Mobile/%@/API/setMaxBufferTime", nativePlatform]
                                                              value:[NSNumber numberWithUnsignedInt:seconds]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

+ (void) enqueue4HourSessionRestartMetric {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];

    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:kNRMAMaxDurationSessionRestartMetric,
                                                                      nativePlatform, platform]
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueBufferPoolSizeConfiguration:(unsigned int)size {
    NSString* nativePlatform = [NewRelicInternalUtils osName];

    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:@"Supportability/Mobile/%@/API/setMaxEventPoolSize", nativePlatform]
                                                              value:[NSNumber numberWithUnsignedInt:size]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

// Logging
+ (void) enqueueLogSuccessMetric:(long)size {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];

    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:kNRMALoggingMetricSuccessfulSize, nativePlatform, platform]
                                                              value:[NSNumber numberWithLongLong:size]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }

}

+ (void) enqueueLogFailedMetric {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];
    
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat: kNRMALoggingMetricFailedUpload, nativePlatform, platform]
                                                             value:@1
                                                             scope:nil]];
    }
}

// End Logging

// Session Replay
+ (void) enqueueSessionReplaySuccessMetric:(long)size {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];
    
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:kNRMASessionReplayMetricSuccessfulSize, nativePlatform, platform]
                                                              value:[NSNumber numberWithLongLong:size]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

+ (void) enqueueSessionReplayFailedMetric {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];
    
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat: kNRMASessionReplayMetricFailedUpload, nativePlatform, platform]
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueSessionReplayURLTooLargeMetric {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];


    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat: kNRMASessionReplayMetricURLTooLarge, nativePlatform, platform]
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueSessionReplayExternalEventsInvalidMetric {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];


    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat: kNRMASessionReplayMetricExternalEventsInvalid, nativePlatform, platform]
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueSessionReplayExternalEventsStorageFailedMetric {
    NSString* nativePlatform = [NewRelicInternalUtils osName];
    NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];

    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat: kNRMASessionReplayMetricExternalEventsStorageFailed, nativePlatform, platform]
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueSessionReplayConfigEnabledMetric:(BOOL)enabled {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMASessionReplayConfigEnabled
                                                              value:[NSNumber numberWithBool:enabled]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

+ (void) enqueueSessionReplayConfigSamplingRateMetric:(double)samplingRate {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMASessionReplayConfigSamplingRate
                                                              value:[NSNumber numberWithDouble:samplingRate]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

+ (void) enqueueSessionReplayConfigErrorSamplingRateMetric:(double)errorSamplingRate {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMASessionReplayConfigErrorSamplingRate
                                                              value:[NSNumber numberWithDouble:errorSamplingRate]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

// End Session Replay

// JS Error
+ (void) enqueueJSErrorUploadTimeMetric:(double)milliseconds {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAJSErrorMetricUploadTime
                                                              value:[NSNumber numberWithDouble:milliseconds]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

+ (void) enqueueJSErrorUploadTimeoutMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAJSErrorMetricUploadTimeout
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueJSErrorUploadThrottledMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAJSErrorMetricUploadThrottled
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueJSErrorFailedUploadMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAJSErrorMetricFailedUpload
                                                              value:@1
                                                              scope:nil]];
    }
}

// End JS Error

// Retry
+ (void) enqueueRetrySuccessMetric:(NSString*)endpoint {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:kNRMARetrySuccessMetricFormatString, endpoint]
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueRetryFailedMetric:(NSString*)endpoint {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:kNRMARetryFailedMetricFormatString, endpoint]
                                                              value:@1
                                                              scope:nil]];
    }
}

// End Retry

// KMP Detection (Kotlin Multiplatform)
+ (void) enqueueKMMDetectionMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAKMMDetectionMetric
                                                              value:@1
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

// End KMP Detection

// Custom collector addresses
+ (NSString*) platformString {
    return [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];
}

+ (void) enqueueCustomCollectorAddressMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:kNRMACustomCollectorAddressMetricFormatString, [NRMASupportMetricHelper platformString]]
                                                              value:@1
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}

+ (void) enqueueCustomCrashCollectorAddressMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:kNRMACustomCrashCollectorAddressMetricFormatString, [NRMASupportMetricHelper platformString]]
                                                              value:@1
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:nil]];
    }
}
// End custom collector addresses

// Events (queue lifecycle) supportability metrics -- Android parity (NR-478730)
+ (void) enqueueEventAddedMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAEventAddedMetric
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueEventOverflowMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAEventOverflowMetric
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueEventEvictedMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAEventEvictedMetric
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueEventQueueSizeExceededMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAEventQueueSizeExceededMetric
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueEventQueueTimeExceededMetric {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAEventQueueTimeExceededMetric
                                                              value:@1
                                                              scope:nil]];
    }
}

+ (void) enqueueEventRecordedMetric:(NSUInteger)recorded evicted:(NSUInteger)evicted {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAEventRecordedMetric
                                                              value:[NSNumber numberWithUnsignedInteger:recorded]
                                                              scope:@""
                                                    produceUnscoped:YES
                                                    additionalValue:[NSNumber numberWithUnsignedInteger:evicted]]];
    }
}

+ (void) enqueueEventSizeUncompressedMetric:(long)size {
    @synchronized (deferredMetrics) {
        [deferredMetrics addObject:[[NRMAMetric alloc] initWithName:kNRMAEventSizeUncompressedMetric
                                                              value:[NSNumber numberWithLong:size]
                                                              scope:nil]];
    }
}

+ (void) processDeferredMetrics {
    // Handle any deferred app start metrics
    if ([[NRMAStartTimer sharedInstance] appLaunchDuration] != 0) {
        [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:NRMA_METRIC_APP_LAUNCH_COLD
                                                        value:[NSNumber numberWithDouble:[[NRMAStartTimer sharedInstance] appLaunchDuration]]
                                                        scope:@""
                                              produceUnscoped:YES
                                              additionalValue:nil]];
        [NRMAStartTimer sharedInstance].appLaunchDuration = 0;
    }

    if ([[NRMAStartTimer sharedInstance] appResumeDuration] != 0) {
        [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:NRMA_METRIC_APP_LAUNCH_RESUME
                                                        value:[NSNumber numberWithDouble:[[NRMAStartTimer sharedInstance] appResumeDuration]]
                                                        scope:@""
                                              produceUnscoped:YES
                                              additionalValue:nil]];
        [NRMAStartTimer sharedInstance].appResumeDuration = 0;
    }

    // Handle any deferred supportability metrics.
    @synchronized (deferredMetrics) {
        for (NRMAMetric *metric in deferredMetrics) {
            NSString* platform = [NewRelicInternalUtils stringFromNRMAApplicationPlatform:[NRMAAgentConfiguration connectionInformation].deviceInformation.platform];
            NSString *deferredMetricName = metric.name;

            if ([metric.name containsString:kPlatformPlaceholder]) {
                deferredMetricName = [metric.name stringByReplacingOccurrencesOfString:kPlatformPlaceholder withString:platform];
            }

            [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:deferredMetricName
                                                            value:metric.value
                                                            scope:@""
                                                  produceUnscoped:YES
                                                  additionalValue:metric.additionalValue]];
        }

        [deferredMetrics removeAllObjects];
    }
}

@end
