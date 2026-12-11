//
//  NRMAHavester.m
//  NewRelicAgent
//
//  Created by Bryce Buchanan on 8/27/13.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "NRMAHarvester.h"
#import <math.h>
#import "NRLogger.h"
#import "NRMAMeasurements.h"
#import "NRTimer.h"
#import "NRMAExceptionHandler.h"
#import "NRMATaskQueue.h"

#import "NRMAExceptionMetaDataStore.h"
#import "NRMAMetric.h"
#import "NRConstants.h"
#import "NRMAAppToken.h"
#include <Utilities/Application.hpp>
#import "NRMASupportMetricHelper.h"
#import "NRMAFlags.h"
#import "Constants.h"
#import "NewRelicAgentInternal.h"
#import "NewRelicInternalUtils.h"
#import "NRAutoLogCollector.h"
#import "NRMAHarvestController.h"
#import <NewRelic/NewRelic-Swift.h>

#define kNRSupportabilityResponseCode kNRSupportabilityPrefix @"/Collector/ResponseStatusCodes"

// Rate-limit (HTTP 429) backoff bounds. When the collector does not provide a
// Retry-After header we escalate exponentially from the base, capped at the max.
static const NSTimeInterval kNRMARateLimitBaseBackoffSeconds = 60.0;
static const NSTimeInterval kNRMARateLimitMaxBackoffSeconds  = 600.0;

@interface NRMAHarvester (privateMethods)

- (void) uninitialized;
- (void) disabled;
- (void) connected;
- (void) disconnected;
- (NRMAHarvesterConfiguration*) configureFromCollector:(NRMAHarvestResponse*)response;
- (void) changeState:(NRMAHarvesterState)state;
- (BOOL) stateIn:(NRMAHarvesterState)state,...;
- (void) agentConfiguration:(NRMAAgentConfiguration*)agentConfiguration;
- (void) execute;
@end

@interface NRMAHarvester ()
@property(strong, atomic) NSMutableArray* harvestAwareObjects;
@end

@implementation NRMAHarvester
{
    // Guards `configuration`. Not @synchronized(self): -execute holds that across network calls.
    NSObject* _configurationLock;
}
@synthesize currentState;

- (id) init
{
    self = [super init];
    if (self) {
        _configurationLock = [[NSObject alloc] init];
        currentState = NRMA_HARVEST_UNINITIALIZED;
        connection = [[NRMAHarvesterConnection alloc] init];
        _harvestData = [[NRMAHarvestData alloc] init];
        self.harvestAwareObjects = [[NSMutableArray alloc] init];
        configuration = [self fetchHarvestConfiguration];
    }
    return self;
}

- (void) dealloc
{
    self.harvestAwareObjects = nil;
}

- (NSArray*) getHarvestAwareList
{
    return [self.harvestAwareObjects copy];
}

- (NRMAHarvesterConnection*)connection {
    return connection;
}
- (void) uninitialized
{
    if (_agentConfiguration == nil) {
        NRLOG_AGENT_ERROR(@"Agent configuration unavailable.");
        return;
    }

    NRMAConnectInformation* oldConnectionInfo = [self fetchConnectionInformation];
    NRMAConnectInformation* currentConnectionInfo = [NRMAAgentConfiguration connectionInformation];

    if (oldConnectionInfo!=nil) {
        if (![oldConnectionInfo isEqual:currentConnectionInfo]) {
            // Something changed, let's reconnect by clearing the harvest configs.
            if (![oldConnectionInfo.applicationInformation.appVersion isEqualToString:currentConnectionInfo.applicationInformation.appVersion]) {
                if ([oldConnectionInfo.deviceInformation.model isEqualToString:currentConnectionInfo.deviceInformation.model]) {
                    NRLOG_AGENT_VERBOSE(@"Detected new application version: %@ -> %@", oldConnectionInfo.applicationInformation.appVersion, currentConnectionInfo.applicationInformation.appVersion);
                    [[NSNotificationCenter defaultCenter] postNotificationName:kNRMADidChangeAppVersionNotification
                                                                        object:nil
                                                                      userInfo:@{kNRMACurrentVersionKey:currentConnectionInfo.applicationInformation.appVersion,
                                                                                 kNRMALastVersionKey:oldConnectionInfo.applicationInformation.appVersion}];
                } else {
                    NRLOG_AGENT_VERBOSE(@"detected upgrade, but device model was different.");
                    [[NSNotificationCenter defaultCenter] postNotificationName:kNRMADeviceDidChangeNotification
                                                                        object:nil];
                }
            }
            [self clearStoredHarvesterConfiguration];
        }
    }

    [self saveConnectionInformation:currentConnectionInfo];

    connection.connectionInformation = currentConnectionInfo;

    connection.applicationToken = _agentConfiguration.applicationToken.value;
    connection.collectorHost = _agentConfiguration.collectorHost;
    connection.useSSL = _agentConfiguration.useSSL;
    
    [self transition:NRMA_HARVEST_DISCONNECTED];
    
}
- (NRMAHarvesterConfiguration*) harvesterConfiguration
{
    NRMAHarvesterConfiguration* current;
    @synchronized(_configurationLock) {
        current = configuration;
    }
    return current;
}

- (void) storeConfiguration:(NRMAHarvesterConfiguration*)newConfiguration
{
    @synchronized(_configurationLock) {
        configuration = newConfiguration;
    }
}

- (void) transition:(NRMAHarvesterState)state
{
    // Only allow one transition per cycle.
    if (stateDidChange) {
        NRLOG_AGENT_VERBOSE(@"Ignoring multiple transition: %d",state);
        return;
    }
    
    if (self.currentState == state) {
        return;
    }
    switch (self.currentState) {
        case NRMA_HARVEST_UNINITIALIZED:
            if ([self stateIn:state,NRMA_HARVEST_DISCONNECTED,NRMA_HARVEST_DISABLED,nil])
                break;
            @throw [NSException exceptionWithName:(NSString*)kNRMAIllegalStateException
                                           reason:@"invalid state transition"
                                         userInfo:nil];
            
        case NRMA_HARVEST_DISCONNECTED:
            if ([self stateIn:state,NRMA_HARVEST_UNINITIALIZED,NRMA_HARVEST_CONNECTED,NRMA_HARVEST_DISABLED,nil])
                break;
            @throw [NSException exceptionWithName:(NSString*)kNRMAIllegalStateException
                                           reason:@"invalid state transition"
                                         userInfo:nil];
            
        case NRMA_HARVEST_CONNECTED:
            if ([self stateIn:state,NRMA_HARVEST_DISCONNECTED,NRMA_HARVEST_DISABLED,nil])
                break;
            @throw [NSException exceptionWithName:(NSString*)kNRMAIllegalStateException
                                           reason:@"invalid state transition"
                                         userInfo:nil];
            
        case NRMA_HARVEST_DISABLED:
        default:
            @throw [NSException exceptionWithName:(NSString*)kNRMAIllegalStateException
                                           reason:@"invalid state transition"
                                         userInfo:nil];
            break;
    }
    [self changeState:state];
}

- (void) disabled
{
    
}

- (void) addHarvestAwareObject:(id<NRMAHarvestAware>)harvestAware
{
    if (![harvestAware conformsToProtocol:@protocol(NRMAHarvestAware)]) {
        NRLOG_AGENT_ERROR(@"Attempted to add non-corforming harvest aware object");
        return;
    }
    @synchronized(self.harvestAwareObjects) {
        [self.harvestAwareObjects addObject:harvestAware];
    }
}

- (void) removeHarvestAwareObject:(id<NRMAHarvestAware>)harvestAware
{
    if (!self.harvestAwareObjects) {
        NRLOG_AGENT_DEBUG(@"harvestAwareObjects is nil in removeHarvestAwareObject");
        return;
    }
    @synchronized(self.harvestAwareObjects){
        [self.harvestAwareObjects removeObject:harvestAware];
    }
}

- (void) configureHarvester:(NRMAHarvesterConfiguration*)harvestConfiguration
{
    if (![harvestConfiguration isKindOfClass:[NRMAHarvesterConfiguration class]]) {
        NRLOG_AGENT_ERROR(@"configureHarvester: invalid configuration; skipping.");
        return;
    }

#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    @try {
#endif
        // Snapshot values into strong locals up front so a concurrent reconfigure cannot
        // change them partway through this method.
        long long accountId = harvestConfiguration.account_id;
        long long applicationId = harvestConfiguration.application_id;
        NSString* trustedAccountKey = harvestConfiguration.trusted_account_key;
        NRMADataToken* dataToken = harvestConfiguration.data_token;
        long long serverTimestamp = harvestConfiguration.server_timestamp;
        NSString* crossProcessID = harvestConfiguration.cross_process_id;

        // request_header_map is a `copy` property, so this hands back storage we own.
        NSDictionary* requestHeaders = harvestConfiguration.request_header_map;

        // Keep the NSStrings alive for the lifetime of the setContext call so the C string
        // pointers we hand to ApplicationContext remain valid.
        NSString* accountIdString = [NSString stringWithFormat:@"%lld", accountId];
        NSString* applicationIdString = [NSString stringWithFormat:@"%lld", applicationId];
        NSString* trustedAccountKeyString = [NSString stringWithFormat:@"%@", trustedAccountKey ?: @""];

        const char* accountIdCStr = [accountIdString cStringUsingEncoding:NSUTF8StringEncoding] ?: "";
        const char* applicationIdCStr = [applicationIdString cStringUsingEncoding:NSUTF8StringEncoding] ?: "";
        const char* trustedAccountKeyCStr = [trustedAccountKeyString cStringUsingEncoding:NSUTF8StringEncoding] ?: "";

        NewRelic::Application::getInstance().setContext(NewRelic::ApplicationContext(accountIdCStr,
                                                                                     applicationIdCStr,
                                                                                     trustedAccountKeyCStr));

        // Mutate the shared connection/harvestData state under the same lock that
        // -execute holds, so a reconfigure can never interleave with an in-flight
        // harvest cycle and leave the connection in a half-updated state.
        @synchronized(self) {
            NRMAHarvestData* localHarvestData = self.harvestData;
            if (localHarvestData != nil) {
                localHarvestData.dataToken = dataToken;
            } else {
                NRLOG_AGENT_ERROR(@"configureHarvester: harvestData is nil; skipping data_token assignment.");
            }

            NRMAHarvesterConnection* localConnection = connection;
            if (localConnection != nil) {
                localConnection.serverTimestamp = serverTimestamp;
                localConnection.crossProcessID  = crossProcessID ?: @"";
                localConnection.requestHeadersMap = requestHeaders;
            } else {
                NRLOG_AGENT_ERROR(@"configureHarvester: connection is nil; skipping connection updates.");
            }
        }
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    } @catch (NSException* exception) {
        NRLOG_AGENT_ERROR(@"configureHarvester: caught exception %@: %@", exception.name, exception.reason);
        [NRMAExceptionHandler logException:exception
                                     class:NSStringFromClass([self class])
                                  selector:NSStringFromSelector(_cmd)];
    }
#endif
}

- (NSString *) applicationIdentifierAsString
{
    return [[NRMAAgentConfiguration connectionInformation] toApplicationIdentifier];
}

- (BOOL) mayUseStoredConfiguration
{
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    NSString* storedAppId = [defaults objectForKey:kNRMAApplicationIdentifierKey];
    if (storedAppId && [storedAppId isKindOfClass:[NSString class]]) {
        NSString* runtimeAppId = [self applicationIdentifierAsString];
        return [runtimeAppId isEqualToString:storedAppId];
    } else {
        return NO;
    }
}

- (NRMAHarvesterConfiguration*) fetchHarvestConfiguration
{
    NRMAHarvesterConfiguration* harvestConfiguration = nil;
    if ([self mayUseStoredConfiguration]) {
        NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
        id object = [defaults objectForKey:kNRMAHarvesterConfigurationStoreKey];
        if ([object isKindOfClass:[NSDictionary class]]) {
            harvestConfiguration = [[NRMAHarvesterConfiguration alloc] initWithDictionary:(NSDictionary*)object];
        }
    }
    return harvestConfiguration;
}


- (NRMAConnectInformation*) fetchConnectionInformation
{
    NRMAConnectInformation* connectionInfo = nil;
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    id object = [defaults objectForKey:kNRMAConnectionInformationKey];
    if ([object isKindOfClass:[NSDictionary class]]) {
        connectionInfo = [[NRMAConnectInformation alloc] initWithDictionary:object];
    }
    return connectionInfo;
}

// Adds the events recovered from previous sessions (staged at session start) to the harvest
// data. Only those recorded under this app version and the agentId of `configuration`'s
// data_token are sent; the rest are deleted -- ingest takes appVersion from the data_token.
- (void) addRecoveredEventsForConfiguration:(NRMAHarvesterConfiguration*)configuration
{
    if (![NRMAFlags shouldEnableEventPersistence]) return;
    NREventPersistenceController* persistence = [NREventPersistenceController shared];
    NRRecoveredEventBatch* batch = [persistence takeRecoveredEventsForHarvestWithAppVersion:[NRMAAgentConfiguration connectionInformation].applicationInformation.appVersion ?: @""
                                                                                realAgentId:(uint64_t)configuration.data_token.realAgentId];
    if (batch.events.count == 0) return;
    NRLOG_AGENT_VERBOSE(@"NREventPersistence: adding %lu recovered event(s) to harvest data", (unsigned long)batch.events.count);
    // Pending only once they're in the harvest data -- otherwise they stay recoverable.
    if ([NRMAHarvestController addRecoveredAnalyticsEvents:batch.events]) {
        [persistence markRecoveredEventsPendingConfirmationWithEventUUIDs:batch.eventUUIDs];
    }
}

- (void) saveHarvesterConfiguration:(NRMAHarvesterConfiguration*)harvestConfiguration
{
    NRMA_setAgentId(harvestConfiguration.data_token.realAgentId);
    NRMA_setAccountId(harvestConfiguration.data_token.clusterAgentId);
    // Saved with the session's attributes so events recorded before this connect (stored with
    // realAgentId 0) can be stamped with it on recovery.
    [[NRSessionStore shared] updateLiveSessionRealAgentId:(uint64_t)harvestConfiguration.data_token.realAgentId];

    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    [defaults setValue:[harvestConfiguration asDictionary] forKey:(NSString*)kNRMAHarvesterConfigurationStoreKey];
    [defaults setValue:[self applicationIdentifierAsString] forKey:kNRMAApplicationIdentifierKey];
    [defaults synchronize];
}

- (void) clearStoredConnectionInformation
{
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:kNRMAConnectionInformationKey];
    [defaults synchronize];
}

- (void) saveConnectionInformation:(NRMAConnectInformation*)connectionInformation
{
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    [defaults setValue:[connectionInformation asDictionary] forKey:kNRMAConnectionInformationKey];
    [defaults synchronize];
}

- (void) clearStoredHarvesterConfiguration
{
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    [self harvesterConfiguration].cross_process_id = @"";
    [defaults removeObjectForKey:kNRMAHarvesterConfigurationStoreKey];
    [defaults synchronize];
}

- (void) clearStoredApplicationIdentifier {
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:kNRMAApplicationIdentifierKey];
    [defaults synchronize];
}

- (NSString*) crossProcessID {
    return connection.crossProcessID;
}

- (void) connected
{
    NRTimer* harvestTimer = [[NRTimer alloc] init];

    // Harvest Config is fetched every time harvest is hit.
    NRMAHarvesterConfiguration* harvestConfig = [self fetchHarvestConfiguration];
    
    if (harvestConfig == nil) {
        NRLOG_AGENT_VERBOSE(@"No configuration.");
    }
    else if(![harvestConfig isValid] || ![harvestConfig.application_token isEqualToString:_agentConfiguration.applicationToken.value]) {
        [self clearStoredHarvesterConfiguration];

        [self transition:NRMA_HARVEST_DISCONNECTED];
        // Reconnect performed here.
        [self execute];
        return;
    }
    
    NRLOG_AGENT_VERBOSE(@"Harvester: connected");

    // If we are inside a rate-limit (429) backoff window, pause harvest uploads:
    // skip the upload entirely and retain the buffered data for after the window,
    // rather than blindly resending payloads the collector just rejected.
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.rateLimitBackoffUntil > now) {
        NRLOG_AGENT_VERBOSE(@"Harvester: rate-limit backoff active, skipping upload for %.0f more seconds.", self.rateLimitBackoffUntil - now);
        return;
    }

    NRMAHarvestResponse* response = nil;
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    @try {
#endif
        response = [connection sendData:self.harvestData];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    } @catch (NSException* exception) {
        if ([exception.name isEqualToString:NSInvalidArgumentException]) {
            NRLOG_AGENT_ERROR(@"harvest failed: harvestData == nil. This could just mean there was nothing to harvest.");
            [NRMAExceptionHandler logException:exception
                                         class:NSStringFromClass([connection class])
                                      selector:@"sendData:"];

            // The most likely cause of a crash here is bad json data. Let's clear out that data, and prevent this from happening again.
            [self.harvestData clear];

            return;
        }
    }
#endif
    switch (response.statusCode) {
        case FORBIDDEN:
        case INVALID_AGENT_ID:
            [self clearStoredHarvesterConfiguration];
            [self transition:NRMA_HARVEST_DISCONNECTED];
            // Reconnect performed here.
            [self execute];
            break;
        case UNSUPPORTED_MEDIA_TYPE:
        case ENTITY_TOO_LARGE:
            [self.harvestData clear];
            break;
        case CONFIGURATION_UPDATE:
            // WHEN RECEIVING A 409 status code from the /data endpoint we will PERFORM A CONNECT CALL TO REFRESH THE CONFIG.
            [self clearStoredHarvesterConfiguration];
            [self transition:NRMA_HARVEST_DISCONNECTED];
            // Reconnect performed here.
            [self execute];

            // Send Supportability metric when received 409 to indicate that a config update should happen or send it when actual /connect call finishes which refreshes the data.
            [NRMASupportMetricHelper enqueueConfigurationUpdateMetric];

            break;
        case TOO_MANY_REQUESTS:
            // The collector is rate-limiting us. Arm a backoff window so the next
            // harvest cycles pause instead of resending the just-rejected payload.
            [self handleRateLimitResponse:response];
            break;
        default:
            break;
    }
    //TODO: add addition collector response processing.
    if (response.isError) {
        // failure
        if([self checkOfflineAndPersist:response]) {
            if ([NRMAFlags shouldEnableEventPersistence]) {
                // These events are now durably in offline storage -- confirm so they aren't recovered again.
                [[NREventPersistenceController shared] confirmLastRecoveryHarvestSucceeded];
            }
            // If the harvest was persisted for offline storage clear the harvest.
            [self.harvestData clear];
        } else {
            // On a 429 we deliberately retain the buffer so it can be sent after
            // the backoff window; the backoff guard above prevents an immediate resend.
            self.consecutiveFailureCount += 1;
            [self fireOnHarvestFailure];
        }
    } else {
        // success
        if (self.consecutiveFailureCount > 0) {
            [NRMASupportMetricHelper enqueueRetrySuccessMetric:@"data"];
        }
        self.consecutiveFailureCount = 0;
        // A successful (2xx) harvest clears any active rate-limit backoff.
        [self resetRateLimitBackoff];
        [self.harvestData clear];
        // If there was a successful harvest upload send the persisted offline payloads.
        [connection sendOfflineStorage];
        [self fireOnHarvestSuccess];
    }
    //Supportability/MobileAgent/Collector/Harvest

    [harvestTimer stopTimer];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    @try {
#endif
        NSString *name;
#if TARGET_OS_WATCH
        if ([NewRelicAgentInternal sharedInstance].currentApplicationState == WKApplicationStateBackground) {
            name = kNRSupportabilityPrefix@"/Collector/Harvest/Background";
        }
#else
        if ([NewRelicAgentInternal sharedInstance].currentApplicationState == UIApplicationStateBackground) {
            name = kNRSupportabilityPrefix@"/Collector/Harvest/Background";
        }
#endif
        else {
            name = kNRSupportabilityPrefix@"/Collector/Harvest";
        }
        [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:name
                                                        value:[NSNumber numberWithDouble:harvestTimer.timeElapsedInSeconds]
                                                        scope:@""]];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    } @catch (NSException* exception) {
        [NRMAExceptionHandler logException:exception
                                     class:NSStringFromClass([self class])
                                  selector:NSStringFromSelector(_cmd)];
    }
#endif
    [self fireOnHarvestComplete];
}

- (void) handleRateLimitResponse:(NRMAHarvestResponse*)response {
    NSTimeInterval backoff;
    if (response.retryAfterSeconds > 0) {
        // Honor the server-provided Retry-After interval, bounded by our cap.
        backoff = MIN(response.retryAfterSeconds, kNRMARateLimitMaxBackoffSeconds);
    } else {
        // No Retry-After: escalate exponentially from the base, capped at the max.
        backoff = kNRMARateLimitBaseBackoffSeconds * pow(2.0, (double)self.rateLimitBackoffCount);
        backoff = MIN(backoff, kNRMARateLimitMaxBackoffSeconds);
    }

    self.rateLimitBackoffUntil = [NSDate timeIntervalSinceReferenceDate] + backoff;
    self.rateLimitBackoffCount += 1;

    NRLOG_AGENT_WARNING(@"Harvester: received 429 rate-limit response; pausing harvest uploads for %.0f seconds (attempt %ld).", backoff, (long)self.rateLimitBackoffCount);

    [NRMASupportMetricHelper enqueueRateLimitBackoffMetric:backoff];
}

- (void) resetRateLimitBackoff {
    if (self.rateLimitBackoffUntil != 0 || self.rateLimitBackoffCount != 0) {
        NRLOG_AGENT_VERBOSE(@"Harvester: successful harvest, clearing rate-limit backoff.");
    }
    self.rateLimitBackoffUntil = 0;
    self.rateLimitBackoffCount = 0;
}

- (BOOL) checkOfflineAndPersist:(NRMAHarvestResponse*) response {
    if (![NRMAFlags shouldEnableOfflineStorage]) {
        return false;
    }
    if([NRMAOfflineStorage checkErrorToPersist:response.error]) {
        NSError* error = nil;
        NSData* jsonData = [NRMAJSON dataWithJSONABLEObject:self.harvestData options:0 error:&error];
        if (error) {
            NRLOG_AGENT_ERROR(@"Failed to generate JSON");
            return false;
        }
        [connection.offlineStorage persistDataToDisk:jsonData];
        return true;
    }
    return false;
}

- (void) disconnected
{
    // Handle stored config.
    NRMAHarvesterConfiguration* storedConfiguration = [self fetchHarvestConfiguration];

    // There was no stored config! set a reasonable default.
    if (storedConfiguration == nil) {
        storedConfiguration = [NRMAHarvesterConfiguration defaultHarvesterConfiguration];
    }
    [self storeConfiguration:storedConfiguration];

    [self handleLoggingConfigurationUpdate];

    // If we have a data token (config is valid), then skip the connect call.
    if (configuration.isValid && [configuration.application_token isEqualToString:_agentConfiguration.applicationToken.value]) {
        [self saveHarvesterConfiguration:configuration];
        
        [NRMAMeasurements recordSessionStartMetric];
        [NRMASupportMetricHelper processDeferredMetrics];
        
        [self handleSessionReplayConfigurationUpdate];
        [self flushPersistedHandledExceptions];

        [self addRecoveredEventsForConfiguration:configuration];

        [self transitionToConnected:configuration];
        return;
    } else {
        // Invalidate cross process id for connect call.
        connection.crossProcessID = @"";
        configuration.cross_process_id = @"";
    }
    NRTimer* connectionTimer = [[NRTimer alloc] init];
    
    NRMAHarvestResponse* response;
    
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    @try {
#endif
        response = [connection sendConnect];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    } @catch (NSException* exception) {
        NRLOG_AGENT_ERROR(@"harvest failed: connection failed while disconnecting");
        [NRMAExceptionHandler logException:exception
                                     class:NSStringFromClass([connection class])
                                  selector:@"sendConnect:"];
    }
#endif
    
    if (response == nil) {
        NRLOG_AGENT_ERROR(@"Unable to connect to the collector.");
        return;
    }
    
    if ([response isOK]) {
        NRMAHarvesterConfiguration* collectorConfiguration = [self configureFromCollector:response];
        if (collectorConfiguration == nil) {
            NRLOG_AGENT_ERROR(@"Unable to configure Harvester using Collector Configuration");
            return;
        }
        collectorConfiguration.application_token = connection.applicationToken;
        [self storeConfiguration:collectorConfiguration];
        // Configuration saved here.
        [self saveHarvesterConfiguration:configuration];

        [self handleLoggingConfigurationUpdate];
        [self handleSessionReplayConfigurationUpdate];
        [self flushPersistedHandledExceptions];

        [self addRecoveredEventsForConfiguration:collectorConfiguration];

        [NRMASupportMetricHelper processDeferredMetrics];
        
        [[NewRelicAgentInternal sharedInstance].analyticsController addBreadcrumb:@"Remote configuration changed"
                                                                   withAttributes:nil];

        [self transitionToConnected:configuration];
        
        [connectionTimer stopTimer];

#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
        @try {
#endif
            [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:kNRSupportabilityPrefix@"/Collector/Connect"
                                                            value:[NSNumber numberWithDouble:connectionTimer.timeElapsedInSeconds]
                                                            scope:@""]];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
        } @catch (NSException* exception) {
            [NRMAExceptionHandler logException:exception
                                         class:NSStringFromClass([self class])
                                      selector:NSStringFromSelector(_cmd)];
        }
#endif
        return;
    }
    [connectionTimer stopTimer];
    
    NRLOG_AGENT_VERBOSE(@"Harvest connect response: %d",response.statusCode);
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    @try {
#endif
        [NRMATaskQueue queue:[[NRMAMetric alloc] initWithName:[NSString stringWithFormat:@"%@/%d",kNRSupportabilityResponseCode,response.statusCode]
                                                        value:@1
                                                        scope:@""]];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    } @catch (NSException* exception) {
        [NRMAExceptionHandler logException:exception
                                     class:NSStringFromClass([self class])
                                  selector:NSStringFromSelector(_cmd)];
    }
#endif
    switch ( response.statusCode) {
        case UNAUTHORIZED:
        case INVALID_AGENT_ID:
            break;
        case FORBIDDEN:
            if ([response isDisableCommand]) {
                NRLOG_AGENT_ERROR(@"Collector has commanded Agent to disable.");
                [self transition:NRMA_HARVEST_DISABLED];
                return;
            }
            NRLOG_AGENT_VERBOSE(@"Unexpected Collector response: FORBIDDEN");
            break;
        case UNSUPPORTED_MEDIA_TYPE:
        case ENTITY_TOO_LARGE:
            NRLOG_AGENT_VERBOSE(@"Invalid ConnectionInformation was sent to the Collector.");
            break;
        default:
            NRLOG_AGENT_VERBOSE(@"An unknown error occurred when connecting to the Collector.");
            break;
    }
    
    [self fireOnHarvestFailure];
}

- (void) transitionToConnected:(NRMAHarvesterConfiguration*)_configuration
{
    NRLOG_AGENT_VERBOSE(@"config: transitionToConnected");

    // Nil/type guard: configureFromCollector: returns nil when the collector response
    // is unparseable, and the stored-config path can return a non-config object. Neither
    // should be promoted to CONNECTED.
    if (![_configuration isKindOfClass:[NRMAHarvesterConfiguration class]]) {
        NRLOG_AGENT_ERROR(@"transitionToConnected: invalid configuration; aborting transition.");
        return;
    }

#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    @try {
#endif
        // Called from disconnected.
        [self configureHarvester:_configuration];

        [self transition:NRMA_HARVEST_CONNECTED];
        // Function will immediately send data.
        [self execute];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
    } @catch (NSException* exception) {
        NRLOG_AGENT_ERROR(@"transitionToConnected: caught exception %@: %@", exception.name, exception.reason);
        [NRMAExceptionHandler logException:exception
                                     class:NSStringFromClass([self class])
                                  selector:NSStringFromSelector(_cmd)];
    }
#endif
}

- (NRMAHarvesterConfiguration*) configureFromCollector:(NRMAHarvestResponse*)response
{
    NRMAHarvesterConfiguration* config = nil;
    @try {
        NSError* error = nil;        
        NSData *dataFromResp = [response.responseBody dataUsingEncoding:NSUTF8StringEncoding];

         NRLOG_AGENT_VERBOSE(@"Harvest config: %@", response.responseBody);

        id jsonObject = [NRMAJSON JSONObjectWithData:dataFromResp
                                               options:0
                                               error:&error];
        if (!error) {
            config = [[NRMAHarvesterConfiguration alloc] initWithDictionary:jsonObject];
        }
    }
    @catch (NSException *exception) {
        NRLOG_AGENT_ERROR(@"Unable to parse collector configuration: %@",[exception reason]);
    }
    return config;
}

- (void) changeState:(NRMAHarvesterState)state
{
    NRLOG_AGENT_VERBOSE(@"Harvester changing state: %d -> %d",self.currentState, state);
    currentState = state;
    stateDidChange = YES;
}
- (BOOL) stateIn:(NRMAHarvesterState)state,...
{
    BOOL returnValue = NO;
    va_list args;
    va_start(args, state);
    NRMAHarvesterState legalState;
    
    while ((legalState = va_arg(args, NRMAHarvesterState))) {
        if (state == legalState) {
            returnValue = YES;
        }
    }
    va_end(args);
    
    return returnValue;
    
}

- (void) setAgentConfiguration:(NRMAAgentConfiguration*)agentConfiguration
{
    _agentConfiguration = agentConfiguration;
}

- (void) execute
{
    // This sync will only be triggered when the agent attempts to
    // harvest on a background while the harvest is already running. Otherwise it will be business as usual.
    @synchronized(self) {
        NRLOG_AGENT_VERBOSE(@"Harvester State: %d",self.currentState);
        stateDidChange = NO;
        switch (self.currentState) {
            case NRMA_HARVEST_UNINITIALIZED:
                [self uninitialized];
                break;
            case NRMA_HARVEST_DISCONNECTED:
                [self disconnected];
                break;
            case NRMA_HARVEST_CONNECTED:
                [NRMASupportMetricHelper processDeferredMetrics];

                [self fireOnHarvestBefore];
                [self fireOnHarvest];
                [self connected];

                [[NewRelicAgentInternal sharedInstance] checkAndHandleSessionTimeout];
                break;
            case NRMA_HARVEST_DISABLED:
                [self disabled];
                break;
            default:
                @throw [NSException exceptionWithName:(NSString*)kNRMAIllegalStateException
                                               reason:nil
                                             userInfo:nil];
        }
    }
}

#pragma mark - Harvest Aware

- (void) fireOnHarvestBefore
{
    // Enumerate a snapshot of the listeners: a harvest-aware callback may reentrantly
    // add or remove a listener, which would mutate the array mid-enumeration (a crash).
    // Copying under the lock and iterating the copy also avoids holding the lock while
    // calling out to listener code.
    NSArray* harvestAwareObjectsSnapshot;
    @synchronized(self.harvestAwareObjects) {
        harvestAwareObjectsSnapshot = [self.harvestAwareObjects copy];
    }
    for (id<NRMAHarvestAware> hao in harvestAwareObjectsSnapshot) {
        if ([hao respondsToSelector:@selector(onHarvestBefore)]) {
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            @try {
#endif
                [hao onHarvestBefore];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            } @catch (NSException* exception) {
                [NRMAExceptionHandler logException:exception
                                             class:NSStringFromClass([hao class])
                                          selector:@"onHarvestBefore"];
            }
#endif
        }
    }
}

- (void) fireOnHarvest
{
    // See -fireOnHarvestBefore: iterate a snapshot to stay safe against reentrant
    // listener mutation and to avoid calling out while holding the lock.
    NSArray* harvestAwareObjectsSnapshot;
    @synchronized(self.harvestAwareObjects) {
        harvestAwareObjectsSnapshot = [self.harvestAwareObjects copy];
    }
    for (id<NRMAHarvestAware> hao in harvestAwareObjectsSnapshot) {
        if ([hao respondsToSelector:@selector(onHarvest)]) {
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            @try {
#endif
                [hao onHarvest];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            } @catch (NSException* exception) {
                [NRMAExceptionHandler logException:exception
                                             class:NSStringFromClass([hao class])
                                          selector:@"onHarvest"];
            }
#endif
        }
    }

    [[NewRelicAgentInternal sharedInstance] uploadLogsIfSampled];
}

- (void) fireOnHarvestComplete
{
    // See -fireOnHarvestBefore: iterate a snapshot to stay safe against reentrant
    // listener mutation and to avoid calling out while holding the lock.
    NSArray* harvestAwareObjectsSnapshot;
    @synchronized(self.harvestAwareObjects) {
        harvestAwareObjectsSnapshot = [self.harvestAwareObjects copy];
    }
    for (id<NRMAHarvestAware> hao in harvestAwareObjectsSnapshot) {
        if ([hao respondsToSelector:@selector(onHarvestComplete)]) {
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            @try {
#endif
                [hao onHarvestComplete];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            } @catch (NSException* excep) {
                [NRMAExceptionHandler logException:excep
                                             class:NSStringFromClass([hao class])
                                          selector:@"onHarvestComplete"];
            }
#endif
        }
    }
}

- (void) fireOnHarvestSuccess
{
    // See -fireOnHarvestBefore: iterate a snapshot to stay safe against reentrant
    // listener mutation and to avoid calling out while holding the lock.
    NSArray* harvestAwareObjectsSnapshot;
    @synchronized(self.harvestAwareObjects) {
        harvestAwareObjectsSnapshot = [self.harvestAwareObjects copy];
    }
    for (id<NRMAHarvestAware> hao in harvestAwareObjectsSnapshot) {
        if ([hao respondsToSelector:@selector(onHarvestSuccess)]) {
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            @try {
#endif
                [hao onHarvestSuccess];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            } @catch (NSException* excep) {
                [NRMAExceptionHandler logException:excep
                                             class:NSStringFromClass([hao class])
                                          selector:@"onHarvestSuccess"];
            }
#endif
        }
    }
}

- (void) fireOnHarvestFailure
{
    // See -fireOnHarvestBefore: iterate a snapshot to stay safe against reentrant
    // listener mutation and to avoid calling out while holding the lock.
    NSArray* harvestAwareObjectsSnapshot;
    @synchronized(self.harvestAwareObjects) {
        harvestAwareObjectsSnapshot = [self.harvestAwareObjects copy];
    }
    for (id<NRMAHarvestAware> hao in harvestAwareObjectsSnapshot) {
        if ([hao respondsToSelector:@selector(onHarvestError)]) {
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            @try {
#endif
                [hao onHarvestError];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            } @catch (NSException* exception) {
                [NRMAExceptionHandler logException:exception
                                             class:NSStringFromClass([hao class])
                                          selector:@"onHarvestError"];
            }
#endif
        }
    }
}

- (void) fireOnHarvestStart
{
    // See -fireOnHarvestBefore: iterate a snapshot to stay safe against reentrant
    // listener mutation and to avoid calling out while holding the lock.
    NSArray* harvestAwareObjectsSnapshot;
    @synchronized(self.harvestAwareObjects) {
        harvestAwareObjectsSnapshot = [self.harvestAwareObjects copy];
    }
    for (id<NRMAHarvestAware> hao in harvestAwareObjectsSnapshot) {
        if ([hao respondsToSelector:@selector(onHarvestStart)]) {
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            @try {
#endif
                [hao onHarvestStart];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            } @catch (NSException* exception) {
                [NRMAExceptionHandler logException:exception
                                             class:NSStringFromClass([hao class])
                                          selector:@"onHarvestStart"];
            }
#endif
        }
    }
}

- (void) stop
{
    // See -fireOnHarvestBefore: iterate a snapshot to stay safe against reentrant
    // listener mutation and to avoid calling out while holding the lock.
    NSArray* harvestAwareObjectsSnapshot;
    @synchronized(self.harvestAwareObjects) {
        harvestAwareObjectsSnapshot = [self.harvestAwareObjects copy];
    }
    for (id<NRMAHarvestAware> hao in harvestAwareObjectsSnapshot) {
        if ([hao respondsToSelector:@selector(onHarvestStop)]) {
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            @try {
#endif
                [hao onHarvestStop];
#ifndef  DISABLE_NRMA_EXCEPTION_WRAPPER
            } @catch (NSException* exception) {
                [NRMAExceptionHandler logException:exception
                                             class:NSStringFromClass([hao class])
                                          selector:@"onHarvestStop"];
            }
#endif
        }
    }
}

- (void) setMaxOfflineStorageSize:(NSUInteger) size {
    [connection setMaxOfflineStorageSize:size];
}

- (void) handleLoggingConfigurationUpdate {
    // Code for dynamically enabling or disabling remote logging at runtime based on the state of configuration.log_reporting_enabled and the existing state of NRFlags.NRFeatureFlag_LogReporting

    // This if/else chain should only be entered if log_reporting was found in the config
    if (configuration.has_log_reporting_config) {
        if (configuration.log_reporting_enabled) {
            if ([NRMAFlags shouldEnableAutoCollectLogs] && ![NewRelicInternalUtils isDebuggerAttached]){
                [NRAutoLogCollector redirectStandardOutputAndError];
                // it is required to enable NRLogTargetFile when using LogReporting.
                [NRLogger setLogTargets:NRLogTargetFile];
            } else {
                [NRLogger setLogTargets:NRLogTargetConsole | NRLogTargetFile];
            }
            
            // Parse NSString into NRLogLevel
            NRLogLevels level = [NRLogger stringToLevel: configuration.log_reporting_level];
            [NRLogger setRemoteLogLevel:level];

             NRLOG_AGENT_DEBUG(@"config: Has log reporting ENABLED w/ level = %@",configuration.log_reporting_level);

            [NRMAFlags enableFeatures:NRFeatureFlag_LogReporting];
        }
        // OVERWRITE user selected value for LogReporting.
        else {
             NRLOG_AGENT_DEBUG(@"config: Has log reporting DISABLED");
            if ([NRMAFlags shouldEnableAutoCollectLogs]) {
                [NRAutoLogCollector restoreStandardOutputAndError];
            }
            [NRLogger setLogTargets:NRLogTargetConsole];

            [NRMAFlags disableFeatures:NRFeatureFlag_LogReporting];
        }
    }
    else {
        // No Log Reporting Config Detected, not automating feature flags or logging config.
         NRLOG_AGENT_DEBUG(@"no config: No Config Detected, not automating feature flags or logging config.");
    }
}

- (void) handleSessionReplayConfigurationUpdate {
    // if it was on and now its off stop MSR

    // if it was off and now its on start MSR
    if (configuration.has_session_replay_config) {
        if (configuration.session_replay_enabled) {
            
            NRLOG_AGENT_DEBUG(@"config: Has SESSION REPLAY ENABLED");

            [[NewRelicAgentInternal sharedInstance] sessionReplayStart];
        }
        else {
            NRLOG_AGENT_DEBUG(@"config: SESSION REPLAY DISABLED");
            [[NewRelicAgentInternal sharedInstance] sessionReplayDisabled];
        }
    }
    // No replay config at all, don't mess with replay
    else {
        NRLOG_AGENT_DEBUG(@"no config: No SESSION REPLAY Config Detected.");
        [[NewRelicAgentInternal sharedInstance] sessionReplayDisabled];
    }

}

// Called from both connect-success paths below so persisted Hex reports aren't
// uploaded with info this session's /connect hasn't acknowledged yet.
- (void) flushPersistedHandledExceptions {
    [[NewRelicAgentInternal sharedInstance].handledExceptionsController onHarvest];
}

@end
