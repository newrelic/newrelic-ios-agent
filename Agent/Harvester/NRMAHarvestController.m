//
//  NRHarvest.m
//  NewRelicAgent
//
//  Created by Bryce Buchanan on 9/3/13.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "NRMAHarvestController.h"
#import "NRMAExceptionHandler.h"
#import "NewRelicInternalUtils.h"
#import "NRMASupportMetricHelper.h"
#import "NRMAJSON.h"
#import "NRMADataToken.h"
#import "NRMAAgentConfiguration.h"
#import "NRMAConnectInformation.h"
#import "NRMADeviceInformation.h"
#import <NewRelic/NewRelic-Swift.h>

// Same JSON array shape as NRMAHarvestData.JSONObject, scoped to one bucket of recovered
// events -- everything else is sent empty. Kept in ObjC, not Swift: it must subclass
// NRMAHarvestableArray, which Swift can't expose publicly since it's only visible via
// an @_implementationOnly import.
@interface NRMARecoveredEventsUpload : NRMAHarvestableArray
@property(nonatomic, strong) NRMADataToken* dataToken;
@property(nonatomic, strong) NSArray* events;
- (instancetype) initWithDataToken:(NRMADataToken*)dataToken events:(NSArray*)events;
@end

@implementation NRMARecoveredEventsUpload
- (instancetype) initWithDataToken:(NRMADataToken*)dataToken events:(NSArray*)events
{
    self = [super init];
    if (self) {
        self.dataToken = dataToken;
        self.events = events ?: @[];
    }
    return self;
}

- (id) JSONObject
{
    NSMutableArray* jsonArray = [[NSMutableArray alloc] init];
    [jsonArray addObject:[self.dataToken JSONObject]];
    [jsonArray addObject:[[NRMAAgentConfiguration connectionInformation].deviceInformation JSONObject]];
    [jsonArray addObject:@0]; // harvestTimeDelta
    [jsonArray addObject:@[]]; // httpTransactions
    [jsonArray addObject:@[]]; // metrics
    [jsonArray addObject:@[]]; // EMPTY NODE required by spec (historically HTTPErrors)
    [jsonArray addObject:@[]]; // activityTraces
    [jsonArray addObject:@[]]; // agent health node
    // No analyticsAttributes: the events already carry their own resolved attributes,
    // and this request's attributes must not be this session's.
    [jsonArray addObject:@{}];
    [jsonArray addObject:self.events];
    return jsonArray;
}
@end

#ifdef __cplusplus
extern "C" {
#endif
static NRMAHarvestController* __harvestController;
static NRMAAgentConfiguration* __agentConfiguration;

// Dedicated lock objects for the three independent critical sections below. These
// must be distinct, private instances rather than NSString literals: identical
// compile-time string literals are coalesced into a single shared object across the
// entire binary, so a literal-based lock can silently collide with the same literal
// used anywhere else (and previously all three shared one literal). They are created
// once in +initialize, before any other message to this class can use them.
//
// Lock ordering invariant: the initialization lock is always the OUTERMOST lock.
// Any method that needs both acquires NRMAHarvestControllerInitializationLock first,
// then an accessor lock (or a controller-instance lock) — never the reverse. The
// accessor locks are leaf locks and are never held across acquisition of another.
static NSObject* NRMAHarvestConfigAccessorLock;
static NSObject* NRMAHarvestControllerInitializationLock;
static NSObject* NRMAHarvestControllerAccessorLock;

@interface NRMAHarvestController()
@property(strong, atomic) NSMutableArray* harvestAwareList;
@property(strong, atomic) NRMAHarvester* harvester;
@property(strong, atomic) NRMAHarvestTimer* harvestTimer;
@end

@implementation NRMAHarvestController

// Objective-C runtime class initializer. This is distinct from +initialize: below
// (a different selector, the agent's harvest-controller setup entry point). The
// runtime guarantees this runs exactly once, before the class receives any other
// message, so the lock objects are always non-nil by the time a critical section
// references them.
+ (void) initialize
{
    if (self == [NRMAHarvestController class]) {
        NRMAHarvestConfigAccessorLock = [[NSObject alloc] init];
        NRMAHarvestControllerInitializationLock = [[NSObject alloc] init];
        NRMAHarvestControllerAccessorLock = [[NSObject alloc] init];
    }
}

- (instancetype) init
{
    self = [super init];
    if (self) {
        self.harvestAwareList = [[NSMutableArray alloc] init];
    }
    return self;
}

- (void) dealloc
{
    self.harvestAwareList = nil;
    self.harvester = nil;
    [self.harvestTimer stop];
    self.harvestTimer = nil;
}

- (void) deinitialize
{
    [self.harvestTimer stop];
    self.harvestTimer = nil;
}

+ (NRMAHarvestController*) harvestController
{
    @synchronized(NRMAHarvestControllerAccessorLock) {
        return __harvestController;
    }
}

+ (void) setHarvestController:(NRMAHarvestController*)harvestController
{
    @synchronized(NRMAHarvestControllerAccessorLock) {
        __harvestController = harvestController;
    }
}

+ (NRMAAgentConfiguration*) agentConfiguration
{
    @synchronized(NRMAHarvestConfigAccessorLock) {
        return __agentConfiguration;
    }
}

+ (void) setAgentConfiguration:(NRMAAgentConfiguration*)agentConfig
{
    @synchronized(NRMAHarvestConfigAccessorLock) {
        __agentConfiguration = agentConfig;
    }
}

+ (void) setPeriod:(long long)period
{
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    if (controller) {
        controller.harvestTimer.period = period;
    }
}

+ (void) deinitialize
{
    // Serialize teardown on the initialization lock so it cannot interleave with
    // +initialize: (which holds the same lock). +stop calls this while already
    // holding the lock and @synchronized is recursive, so the reentrant acquire is
    // safe; meanwhile +recovery's direct call now gets the same mutual exclusion
    // against a concurrent +initialize: that the single shared lock used to provide.
    @synchronized(NRMAHarvestControllerInitializationLock) {
        NRMAHarvestController* controller = [NRMAHarvestController harvestController];
        if (controller) {
            [controller deinitialize];
        }
        [self setHarvestController:nil];
        [self setAgentConfiguration:nil];
    }
}

+ (void) initialize:(NRMAAgentConfiguration*)configuration
{
    @synchronized(NRMAHarvestControllerInitializationLock) {
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
        @try {
#endif
            [self setHarvestController:[[NRMAHarvestController alloc] init]];
            NRMAHarvestController* controller = [NRMAHarvestController harvestController];
            [self setAgentConfiguration:configuration];

            // Guard against an unexpected allocation failure. Messaging nil is
            // harmless in Objective-C, but bailing out keeps the intent explicit
            // and avoids silently building a half-initialized harvest pipeline.
            if (controller == nil) {
                NRLOG_AGENT_ERROR(@"initialize: harvest controller is nil; skipping harvester configuration.");
                return;
            }

            @synchronized(controller) {
                [controller createHarvester];

                // Capture a single strong local reference to the harvester so it
                // cannot be deallocated mid-configuration if stop/recovery runs on
                // another thread, and so every message below targets the same live
                // object instead of re-reading the property (which could otherwise
                // return a stale/torn-down pointer and crash in objc_msgSend).
                // This mirrors the hardening already in place in +start.
                NRMAHarvester* harvester = [controller harvester];
                if (harvester == nil) {
                    NRLOG_AGENT_ERROR(@"initialize: harvester is nil after createHarvester; skipping configuration.");
                    return;
                }

                [harvester setAgentConfiguration:configuration];
                NRMAHarvesterConfiguration* harvestConfiguration = [harvester fetchHarvestConfiguration];
                if (harvestConfiguration == nil) {
                    harvestConfiguration = [NRMAHarvesterConfiguration defaultHarvesterConfiguration];
                    NRLOG_AGENT_VERBOSE(@"config: defaultHarvesterConfiguration set.");
                }
                [harvester configureHarvester:harvestConfiguration];
            }
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
        } @catch (NSException* exception) {
            [NRMAExceptionHandler logException:exception
                                         class:NSStringFromClass([self class])
                                      selector:NSStringFromSelector(_cmd)];
        }
#endif
    }
}


+ (void) recovery
{
    // Capture the harvest-aware list and config BEFORE tearing down, since
    // stop/deinitialize will nil out the controller.
    NRMAHarvestController* oldController = [self harvestController];
    NSArray* harvestAwareList = nil;
    if (oldController != nil) {
        harvestAwareList = [oldController.harvestAwareList copy];
    }
    NRMAAgentConfiguration* config = [self agentConfiguration];

    [NRMAHarvestController stop];
    [NRMAHarvestController deinitialize];

    if (config == nil) {
        return;
    }

    [NRMAHarvestController initialize:config];
    for (id<NRMAHarvestAware> obj in harvestAwareList) {
        [[self harvestController] addHarvestAwareObject:obj];
    }

    [NRMAHarvestController start];
}


+ (void) start
{
    static dispatch_queue_t harvestQueue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        harvestQueue = dispatch_queue_create("harvesterQueue", NULL);
    });

    dispatch_async(harvestQueue, ^{
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
        @try {
#endif
            NRMAHarvestController* controller = [NRMAHarvestController harvestController];
            if (controller == nil) {
                return;
            }
            // Capture a strong local reference to the harvester so it cannot be
            // deallocated mid-cycle if stop/recovery runs on another thread.
            NRMAHarvester* harvester = nil;
            @synchronized(controller) {
                harvester = [controller harvester];
            }
            if (harvester == nil) {
                return;
            }
            @synchronized(controller) {
                [[controller harvestTimer] start];
                if ([harvester currentState] == NRMA_HARVEST_UNINITIALIZED) {
                    [harvester execute];
                }
                if ([harvester currentState] == NRMA_HARVEST_DISCONNECTED) {
                    [harvester execute];
                }
            }
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
        } @catch (NSException* exception) {
            [NRMAExceptionHandler logException:exception
                                         class:NSStringFromClass([self class])
                                      selector:NSStringFromSelector(_cmd)];

            //attempt to recover
            [NRMAHarvestController recovery];
        }
#endif
    });
}

+ (void) stop
{
    @synchronized(NRMAHarvestControllerInitializationLock) {
        NRLOG_AGENT_VERBOSE(@"Harvester timer stopped");
        [NRMAHarvestController deinitialize];
    }
}

- (void) addHarvestAwareObject:(id<NRMAHarvestAware>)harvestAware
{
    if (self.harvester == nil) {
        @synchronized(self.harvestAwareList) {
            [self.harvestAwareList addObject:harvestAware];
        }
    } else {
        [self.harvester addHarvestAwareObject:harvestAware];
    }
}

- (void) removeHarvestAwareObject:(id<NRMAHarvestAware>)harvestAware
{
    if (self.harvester == nil) {
        @synchronized(self.harvestAwareList) {
            [self.harvestAwareList removeObject:harvestAware];
        }
    } else {
        [self.harvester removeHarvestAwareObject:harvestAware];
    }
}

- (void) createHarvester
{
    self.harvester = [[NRMAHarvester alloc] init];
    @synchronized(self.harvestAwareList) {
        for (id<NRMAHarvestAware> aware in self.harvestAwareList) {
            [self addHarvestAwareObject:aware];
        }
    }
    self.harvestTimer = [[NRMAHarvestTimer alloc] initWithHarvester:self.harvester];
}

+ (NRMAHarvesterConfiguration*) configuration
{
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    NRMAHarvester* harvester = [controller harvester];
    return [harvester harvesterConfiguration];
}

+ (NRMAHarvestData*) harvestData
{
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    NRMAHarvester* harvester = [controller harvester];
    return [harvester harvestData];
}

+ (BOOL) shouldCollectTraces
{
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    NRMAHarvester* harvester = [controller harvester];
    NRMAHarvestData* harvestData = [harvester harvestData];
    NRMAHarvesterConfiguration* configuration = [NRMAHarvestController configuration];

    if (harvestData == nil || configuration == nil)
        return YES;

    // todo: use fine grained AT capture rules later.
    return harvestData.activityTraces.count < configuration.at_capture.maxTotalTraceCount;
}

+ (BOOL) shouldNotCollectTraces
{
    BOOL shouldNotCollect = YES;
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    @try {
#endif
        shouldNotCollect = ![self shouldCollectTraces];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    } @catch (NSException* exception) {
        [NRMAExceptionHandler logException:exception
                                     class:NSStringFromClass([self class])
                                  selector:NSStringFromSelector(_cmd)];
    }
#endif

    return shouldNotCollect;
}


#pragma mark - harvest aware interface

+ (void) addHarvestListener:(id<NRMAHarvestAware>)obj
{
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    if (controller) {
        [controller addHarvestAwareObject:obj];
    }
}

+ (void) removeHarvestListener:(id<NRMAHarvestAware>)obj
{
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    if (controller) {
        [controller removeHarvestAwareObject:obj];
    }
}

#pragma mark - private
// Private method for testing.

+ (BOOL) harvestNow
{
        [NRMAHarvestController start];
        return YES;
}

#pragma  mark - Harvest Data Interface

+ (void) addHarvestableHTTPTransaction:(NRMAHarvestableHTTPTransaction*)transaction
{
    NRMAHarvestData* harvestData = [[self class] harvestData];
    if (harvestData == nil) return;
    @synchronized(harvestData) {
        [harvestData.httpTransactions add:transaction];
    }
}

+ (void) addNamedValue:(NRMANamedValueMeasurement*)measurement {

    NRMAHarvestData* harvestData = [[self class] harvestData];
    if (harvestData == nil) return;

    NRMANamedValueMeasurement* namedValue = (NRMANamedValueMeasurement*)measurement;

    NSRange exclusiveRange = [measurement.name rangeOfString:@"/ExclusiveTime"
                                                     options:NSBackwardsSearch];
    if (exclusiveRange.location != NSNotFound && measurement.name.length == exclusiveRange.length + exclusiveRange.location) {
        NSString* name = [measurement.name substringWithRange:NSMakeRange(0, exclusiveRange.location)];
        @synchronized(harvestData) {
            [harvestData.metrics addExclusiveTime:namedValue.value
                                        forMetric:name
                                        withScope:namedValue.scope];
        }
    } else {
        @synchronized(harvestData) {
            [harvestData.metrics addValue:namedValue.value
                                forMetric:namedValue.name
                                withScope:namedValue.scope
                          additionalValue:namedValue.additionalValue];
        }
    }

}

+ (void) addHarvestableAnalytics:(NRMAHarvestableAnalytics*)analytics
{
    NRMAHarvestData* harvestData = [[self class] harvestData];
    if (harvestData == nil) return;
    @synchronized(harvestData) {
        if (analytics.events.count > 0) {
            NSError *error = nil;
            NSData *eventsData = [NRMAJSON dataWithJSONObject:analytics.events options:0 error:&error];
            if (eventsData != nil) {
                [NRMASupportMetricHelper enqueueEventSizeUncompressedMetric:eventsData.length];
            }
        }
        [harvestData.analyticsEvents addEvents:analytics.events];
        harvestData.analyticsAttributes = analytics.sessionAttributes;
    }
}

+ (void) addRecoveredAnalyticsEvents:(NSArray*)events
{
    if (events.count == 0) return;
    NRMAHarvestData* harvestData = [[self class] harvestData];
    if (harvestData == nil) return;
    @synchronized(harvestData) {
        NSError *error = nil;
        NSData *eventsData = [NRMAJSON dataWithJSONObject:events options:0 error:&error];
        if (eventsData != nil) {
            [NRMASupportMetricHelper enqueueEventSizeUncompressedMetric:eventsData.length];
        }
        [harvestData.analyticsEvents addEvents:events];
    }
}

+ (void) addHarvestableActivity:(NRMAHarvestableActivity*)activity
{
    NRMAHarvestData* harvestData = [[self class] harvestData];
    if (harvestData == nil) return;
    @synchronized(harvestData) {
        [harvestData.activityTraces addActivityTraces:activity];
    }
}

+ (void) uploadRecoveredAnalyticsEvents:(NSArray*)events
                              eventUUIDs:(NSArray*)eventUUIDs
                         clusterAgentId:(long long)clusterAgentId
                             realAgentId:(long long)realAgentId
{
    if (events.count == 0) return;
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    NRMAHarvester* harvester = [controller harvester];
    if (harvester == nil) {
        NRLOG_AGENT_ERROR(@"uploadRecoveredAnalyticsEvents: harvester unavailable; leaving %lu event(s) persisted for a later launch.", (unsigned long)events.count);
        return;
    }

    // clusterAgentId is invariant across app versions, so this session's value is fine; it comes
    // from the caller because harvestData.dataToken isn't set until the session transitions to
    // connected, after this runs. realAgentId must be the one these events were recorded under.
    NRMADataToken* dataToken = [[NRMADataToken alloc] init];
    dataToken.clusterAgentId = clusterAgentId;
    dataToken.realAgentId = realAgentId;

    NRMARecoveredEventsUpload* upload = [[NRMARecoveredEventsUpload alloc] initWithDataToken:dataToken events:events];

    NRLOG_AGENT_VERBOSE(@"Uploading %lu recovered event(s) under originating realAgentId %lld, distinct from this session's.", (unsigned long)events.count, realAgentId);

    NRMAHarvestResponse* response = [[harvester connection] sendData:upload];

    if (!response.isError) {
        [[NREventPersistenceController shared] confirmGroupedRecoveryUploadSucceededWithEventUUIDs:eventUUIDs];
    } else {
        NRLOG_AGENT_VERBOSE(@"Recovered-events upload failed (status %d); leaving %lu event(s) persisted for a later launch.", response.statusCode, (unsigned long)events.count);
    }
}

+ (void) setMaxOfflineStorageSize:(NSUInteger) size {
    NRMAHarvestController* controller = [NRMAHarvestController harvestController];
    NRMAHarvester* harvester = [controller harvester];
    if (harvester) {
        [harvester setMaxOfflineStorageSize:size];
    }
}
@end

#ifdef __cplusplus
}
#endif
