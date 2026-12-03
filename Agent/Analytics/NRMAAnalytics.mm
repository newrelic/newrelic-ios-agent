//  Copyright © 2023 New Relic. All rights reserved.

#import "NRMAAnalytics.h"
#import <Analytics/PersistentStore.hpp>
#import <Utilities/Value.hpp>
#import <Utilities/Number.hpp>
#import <Utilities/String.hpp>
#import <Utilities/Boolean.hpp>
#import "NRMALoggerBridge.hpp"
#import <NewRelic/NewRelic-Swift.h>

#import "NRLogger.h"
#import "NRMAJSON.h"
#import "NRMAHarvestableAnalytics.h"
#import <iomanip>
#import <exception>
#import <libkern/OSAtomic.h>
#import "NRMAHarvestController.h"
#import "NRMABool.h"
#import <Utilities/LibLogger.hpp>
#import "NRConstants.h"
#import "NewRelicInternalUtils.h"
#import "NRMAFlags.h"
#import "NRMANetworkRequestData+CppInterface.h"
#import "NRMANetworkResponseData+CppInterface.h"
#import "NewRelicAgentInternal.h"
#import "NRMAEventManager.h"
#import "NRMASupportMetricHelper.h"

#import "Constants.h"
#import "NRMAEventManager.h"
#import "NRMACustomEvent.h"
#import "NRMARequestEvent.h"
#import "NRMAInteractionEvent.h"
#import "NRMAUserActionEvent.h"
#import "NRMAPayload.h"
#import "NRMANetworkErrorEvent.h"
#import "NRMASAM.h"
#import "NRMAAttributeValidator.h"
#import "NRMASessionEvent.h"

//******************* THIS FILE HAS ARC DISABLED *******************
// TODO: RE-ENABLE ARC WHEN THE C++ IS REMOVED

using namespace NewRelic;
@implementation NRMAAnalytics
{
    BOOL _sessionWillEnd;
    BOOL _newSession;

    NSRegularExpression* __eventTypeRegex;
    
    NRMAEventManager *_eventManager;
    NRMASAM *_sessionAttributeManager;
    NSDate *_sessionStartTime;
    id<AttributeValidatorProtocol> _attributeValidator;
}

// File name of the legacy attribute duplication store. Nothing writes it any more; it is only read
// (then deleted) by +migrateLegacyAttributeStore.
static const char *const kLegacyAttributeDupStoreName = "attributeDupStore.txt";

- (void) setMaxEventBufferSize:(unsigned int) size {
    [NRMAAgentConfiguration setMaxEventBufferSize:size];
    [_eventManager setMaxEventBufferSize:size];
}
- (NSUInteger) getMaxEventBufferSize {
    return [_eventManager getMaxEventBufferSize];
}
- (void) setMaxEventBufferTime:(unsigned int)seconds
{
    [NRMAAgentConfiguration setMaxEventBufferTime:seconds];
    [_eventManager setMaxEventBufferTimeInSeconds:seconds];
}
- (NSUInteger) getMaxEventBufferTime {
    return [_eventManager getMaxEventBufferTimeInSeconds];
}

- (NSUInteger) getEventsRecordedCount {
    return [_eventManager getEventsRecordedCount];
}

- (NSUInteger) getEventsEvictedCount {
    return [_eventManager getEventsEvictedCount];
}

- (id) initWithSessionStartTimeMS:(long long) sessionStartTime {
    self = [super init];
    if(self){
        
        if(__has_feature(cxx_exceptions)) {
            LibLogger::setLogger(std::make_shared<NewRelic::NRMALoggerBridge>(NewRelic::NRMALoggerBridge()));
        }

        // Session attributes are validated by NRMASAM and owned/persisted by NRSessionStore.
        _attributeValidator = [[NRMAAttributeValidator alloc] init];
        _sessionAttributeManager = [[NRMASAM alloc] initWithAttributeValidator:_attributeValidator];

        _eventManager = [[NRMAEventManager alloc] init];

        //__kNRMA_RA_upgradeFrom and __kNRMA_RA_install are only valid for one session
        //and will be set shortly after the initialization of NRMAAnalytics.
        //They can be removed now and it shouldn't interfere with the generation
        //of these attributes if it should occur.
        NSDictionary* dictionary = [_sessionAttributeManager currentSessionAttributes];
        if (dictionary[kNRMA_RA_upgradeFrom]) {
            [_sessionAttributeManager removeNRSessionAttributeNamed:kNRMA_RA_upgradeFrom];
        }
        if (dictionary[@(kNRMASecureUDIDIsNilNotification.UTF8String)]) {
            [_sessionAttributeManager removeNRSessionAttributeNamed:kNRMASecureUDIDIsNilNotification];
        }
        if (dictionary[@(kNRMADeviceChangedAttribute.UTF8String)]) {
            [_sessionAttributeManager removeNRSessionAttributeNamed:kNRMADeviceChangedAttribute];
        }
        if (dictionary[kNRMA_RA_install]) {
            [_sessionAttributeManager removeNRSessionAttributeNamed:kNRMA_RA_install];
        }
        if (dictionary[kNRMA_RA_hasReplay]) {
            [_sessionAttributeManager removeNRSessionAttributeNamed:kNRMA_RA_hasReplay];
        }

        //session duration is only valid for one session. This metric should be removed
        //after the persistent attributes are loaded.
        if (dictionary[kNRMA_RA_sessionDuration]) {
            [_sessionAttributeManager removeNRSessionAttributeNamed:kNRMA_RA_sessionDuration];
        }
        // SessionStartTime is passed in as milliseconds. In the agent, when used,
        // the NSDate time interval is multiplied by 1000 to get milliseconds.
        // Tests will pass it in as 0, hence the check.
        // When libMobileAgent finally goes away, this can simply be initialized with the NSDate
        // the NewRelicAgentInternal initializes with.
        [self setSessionStartTime:sessionStartTime];
        [_sessionStartTime retain];
    }
    return self;
}

- (void)setSessionStartTime:(long long)sessionStartTime {
    if(sessionStartTime == 0) {
        _sessionStartTime = [NSDate dateWithTimeIntervalSince1970:sessionStartTime];
    } else {
        _sessionStartTime = [NSDate dateWithTimeIntervalSince1970:(sessionStartTime/1000)];
    }
}

- (void) dealloc {
    [__eventTypeRegex release];
    [_eventManager release];
    [_sessionAttributeManager release];
    [_attributeValidator release];
    [_sessionStartTime release];

    [super dealloc];
}

- (BOOL) addInteractionEvent:(NSString*)name
         interactionDuration:(double)duration_secs {
    if(name == nil || name.length == 0){return NO;}
    NRMAInteractionEvent *event = [[NRMAInteractionEvent alloc] initWithTimestamp:[NRMAAnalytics currentTimeMillis]
                                            sessionElapsedTimeInSeconds:[[NSDate date] timeIntervalSinceDate:_sessionStartTime] name:name category:@"Interaction"
                                                 withAttributeValidator:_attributeValidator];
    [event addAttribute:kNRMA_RA_InteractionDuration value:@(duration_secs)];

    return [_eventManager addEvent:[event autorelease]];
}

- (BOOL) addNetworkRequestEvent:(NRMANetworkRequestData *)requestData
                  withResponse:(NRMANetworkResponseData *)responseData
               withNRMAPayload:(NRMAPayload *)payload {
    if ([NRMAFlags shouldEnableNetworkRequestEvents]) {
        return [self addRequestEvent:requestData withResponse:responseData withNRMAPayload:payload];
    }
    return NO;
}

- (BOOL)addRequestEvent:(NRMANetworkRequestData *)requestData
           withResponse:(NRMANetworkResponseData *)responseData
            withNRMAPayload:(NRMAPayload *)payload {

    @try {
        NSString* distributedTracingId = @"";
        NSString* traceId = @"";
        bool addDistributedTracing = false;
        if (payload != nil) {
            distributedTracingId = payload.id;
            traceId = payload.traceId;
            addDistributedTracing = payload.dtEnabled;
        }
        
        NSTimeInterval sessionDuration_sec = [[NSDate date] timeIntervalSinceDate:_sessionStartTime];
        
        NRMARequestEvent *event = [[NRMARequestEvent alloc] initWithTimestamp:[NRMAAnalytics currentTimeMillis] sessionElapsedTimeInSeconds:sessionDuration_sec payload:payload withAttributeValidator:_attributeValidator];
        if (event == nil) {
            return false;
        }
        
        NSString* requestUrl = requestData.requestUrl;
        NSString* requestDomain = requestData.requestDomain;
        NSString* requestPath = requestData.requestPath;
        NSString* requestMethod = requestData.requestMethod;
        NSString* connectionType = requestData.connectionType;
        NSNumber* bytesSent = @(requestData.bytesSent);
        NSString* contentType = requestData.contentType;
        NSNumber *responseTime = @(responseData.timeInSeconds);
        NSNumber* bytesReceived = @(responseData.bytesReceived);
        NSNumber* statusCode = @(responseData.statusCode);
        
        if (requestUrl.length == 0) {
            NRLOG_AGENT_WARNING(@"Unable to add NetworkEvent with empty URL.");
            return false;
        }
        
        [event addAttribute:kNRMA_Attrib_requestUrl value:requestUrl];
        [event addAttribute:kNRMA_Attrib_responseTime value:responseTime];
        
        if (addDistributedTracing) {
            if (distributedTracingId.length > 0) {
                [event addAttribute:kNRMA_Attrib_dtGuid value:distributedTracingId];
                [event addAttribute:kNRMA_Attrib_dtId value:distributedTracingId];
            }
            if (traceId.length > 0) {
                [event addAttribute:kNRMA_Attrib_dtTraceId value:traceId];
                [event addAttribute:kNRMA_Attrib_traceId value:traceId];
            }
        }
        
        if (requestDomain.length > 0) {
            [event addAttribute:kNRMA_Attrib_requestDomain value:requestDomain];
        }
        
        if (requestPath.length > 0) {
            [event addAttribute:kNRMA_Attrib_requestPath value:requestPath];
        }
        
        if (requestMethod.length > 0) {
            [event addAttribute:kNRMA_Attrib_requestMethod value:requestMethod];
        }
        
        if ((connectionType.length > 0)) {
            [event addAttribute:kNRMA_Attrib_connectionType value:connectionType];
        }
        
        if (![bytesReceived isEqual: @(0)]) {
            [event addAttribute:kNRMA_Attrib_bytesReceived value:bytesReceived];
        }
        
        if (![bytesSent isEqual: @(0)]) {
            [event addAttribute:kNRMA_Attrib_bytesSent value:bytesSent];
        }
        
        if (![statusCode isEqual: @(0)]) {
            [event addAttribute:kNRMA_Attrib_statusCode value:statusCode];
        }
        
        if (contentType.length > 0) {
            [event addAttribute:kNRMA_Attrib_contentType value:contentType];
        }
        
        if (requestData.trackedHeaders.count > 0) {
            for(NSString* key in requestData.trackedHeaders.allKeys) {
                [event addAttribute:key value:requestData.trackedHeaders[key]];
            }
        }
        
        return [_eventManager addEvent:[event autorelease]];
    } @catch (NSException *exception) {
        NRLOG_AGENT_ERROR(@"Failed to add Network Event.: %@", exception.reason);
    }
}

- (BOOL)addNetworkErrorEvent:(NRMANetworkRequestData *)requestData
                withResponse:(NRMANetworkResponseData *)responseData
                 withNRMAPayload:(NRMAPayload*)payload {
    if ([NRMAFlags shouldEnableRequestErrorEvents]) {
        NRMANetworkErrorEvent *event = (NRMANetworkErrorEvent*)[self createErrorEvent:requestData withResponse:responseData withNRMAPayload:payload];
        if(event == nil){ return NO; }
        [event addAttribute:kNRMA_Attrib_errorType value:kNRMA_Val_errorType_Network];
            
        return [_eventManager addEvent:[event autorelease]];
    }
    return NO;
}

- (BOOL) addHTTPErrorEvent:(NRMANetworkRequestData *)requestData
            withResponse:(NRMANetworkResponseData *)responseData
            withNRMAPayload:(NRMAPayload *)payload {
    if ([NRMAFlags shouldEnableRequestErrorEvents]) {
        NRMANetworkErrorEvent *event = (NRMANetworkErrorEvent*)[self createErrorEvent:requestData withResponse:responseData withNRMAPayload:payload];
        if(event == nil){ return NO; }
        [event addAttribute:kNRMA_Attrib_errorType value:kNRMA_Val_errorType_HTTP];

        return [_eventManager addEvent:[event autorelease]];
    }
    return NO;
}

- (id<NRMAAnalyticEventProtocol>)createErrorEvent:(NRMANetworkRequestData *)requestData
           withResponse:(NRMANetworkResponseData *)responseData
             withNRMAPayload:(NRMAPayload *)payload {
    @try {
        NSString* distributedTracingId = @"";
        NSString* traceId = @"";
        bool addDistributedTracing = false;
        if (payload != nil) {
            distributedTracingId = payload.id;
            traceId = payload.traceId;
            addDistributedTracing = payload.dtEnabled;
        }
        
        NSTimeInterval sessionDuration_sec = [[NSDate date] timeIntervalSinceDate:_sessionStartTime];
        
        NSString* requestUrl = requestData.requestUrl;
        NSString* requestDomain = requestData.requestDomain;
        NSString* requestPath = requestData.requestPath;
        NSString* requestMethod = requestData.requestMethod;
        NSString* connectionType = requestData.connectionType;
        NSNumber* bytesSent = @(requestData.bytesSent);
        NSString* contentType = requestData.contentType;
        NSString* appDataHeader = responseData.appDataHeader;
        NSString* encodedResponseBody = responseData.encodedResponseBody;
        NSString* networkErrorMessage = responseData.errorMessage;
        NSNumber* networkErrorCode = @(responseData.networkErrorCode);
        NSNumber *responseTime = @(responseData.timeInSeconds);
        NSNumber* bytesReceived = @(responseData.bytesReceived);
        NSNumber* statusCode = @(responseData.statusCode);
        
        if (requestUrl.length == 0) {
            NRLOG_AGENT_WARNING(@"Unable to add NetworkEvent with empty URL.");
            return nil;
        }
        
        NRMANetworkErrorEvent *event = [[NRMANetworkErrorEvent alloc] initWithTimestamp:[NRMAAnalytics currentTimeMillis] sessionElapsedTimeInSeconds:sessionDuration_sec encodedResponseBody:encodedResponseBody appDataHeader:appDataHeader payload:payload withAttributeValidator:_attributeValidator];
        if (event == nil) {
            return nil;
        }
        
        [event addAttribute:kNRMA_Attrib_requestUrl value:requestUrl];
        [event addAttribute:kNRMA_Attrib_responseTime value:responseTime];
        
        if (addDistributedTracing) {
            if (distributedTracingId.length > 0) {
                [event addAttribute:kNRMA_Attrib_dtGuid value:distributedTracingId];
                [event addAttribute:kNRMA_Attrib_dtId value:distributedTracingId];
            }
            if (traceId.length > 0) {
                [event addAttribute:kNRMA_Attrib_dtTraceId value:traceId];
                [event addAttribute:kNRMA_Attrib_traceId value:traceId];
            }
        }
        
        if (requestDomain.length > 0) {
            [event addAttribute:kNRMA_Attrib_requestDomain value:requestDomain];
        }
        
        if (requestPath.length > 0) {
            [event addAttribute:kNRMA_Attrib_requestPath value:requestPath];
        }
        
        if (requestMethod.length > 0) {
            [event addAttribute:kNRMA_Attrib_requestMethod value:requestMethod];
        }
        
        if (connectionType.length > 0) {
            [event addAttribute:kNRMA_Attrib_connectionType value:connectionType];
        }
        
        if (![bytesReceived isEqual: @(0)]) {
            [event addAttribute:kNRMA_Attrib_bytesReceived value:bytesReceived];
        }
        
        if (![bytesSent isEqual: @(0)]) {
            [event addAttribute:kNRMA_Attrib_bytesSent value:bytesSent];
        }
        
        if (encodedResponseBody.length > 0) {
            [event addAttribute:kNRMA_Attrib_networkError value:networkErrorMessage];
        }
        
        if (![networkErrorCode isEqual: @(0)]) {
            [event addAttribute:kNRMA_Attrib_networkErrorCode value:networkErrorCode];
        }
        
        if (networkErrorMessage.length > 0) {
            [event addAttribute:kNRMA_Attrib_networkError value:networkErrorMessage];
        }
        
        if (![statusCode isEqual: @(0)]) {
            [event addAttribute:kNRMA_Attrib_statusCode value:statusCode];
        }
        
        if (contentType.length > 0) {
            [event addAttribute:kNRMA_Attrib_contentType value:contentType];
        }
        
        if (requestData.trackedHeaders.count > 0) {
            for(NSString* key in requestData.trackedHeaders.allKeys) {
                [event addAttribute:key value:requestData.trackedHeaders[key]];
            }
        }
        
        return event;
    } @catch (NSException *exception) {
        NRLOG_AGENT_ERROR(@"Failed to add Network Event.: %@", exception.reason);
    }
}

- (BOOL) setLastInteraction:(NSString*)name {
    return [_sessionAttributeManager setLastInteraction:name];
}

- (BOOL) setNRSessionAttribute:(NSString*)name value:(id)value {
    return [_sessionAttributeManager setNRSessionAttribute:name value:value];
}

- (BOOL) setSessionAttribute:(NSString*)name value:(id)value persistent:(BOOL)isPersistent {
    // All values are persisted.
    return [_sessionAttributeManager setSessionAttribute:name value:value];
}

- (BOOL) setSessionAttribute:(NSString*)name value:(id)value {
    return [_sessionAttributeManager setSessionAttribute:name value:value];
}

- (BOOL) setUserId:(NSString *)userId {
    return [_sessionAttributeManager setUserId:userId];
}

- (BOOL) removeSessionAttributeNamed:(NSString*)name {
    return [_sessionAttributeManager removeSessionAttributeNamed:name];
}

- (BOOL) removeNRSessionAttributeNamed:(NSString*)name {
    return [_sessionAttributeManager removeNRSessionAttributeNamed:name];
}

- (BOOL) removeAllSessionAttributes {
    return [_sessionAttributeManager removeAllSessionAttributes];
}

- (BOOL) addEventNamed:(NSString*)name withAttributes:(NSDictionary*)attributes {
    if(name == nil || name.length == 0){return NO;}
    NRMACustomEvent *event = [[NRMACustomEvent alloc] initWithEventType:name
                                                              timestamp:[NRMAAnalytics currentTimeMillis]
                                            sessionElapsedTimeInSeconds:[[NSDate date] timeIntervalSinceDate:_sessionStartTime]
                                                 withAttributeValidator:_attributeValidator];
    [attributes enumerateKeysAndObjectsUsingBlock:^(id  _Nonnull key, id  _Nonnull obj, BOOL * _Nonnull stop) {
        [event addAttribute:key value:obj];
    }];
    
    return [_eventManager addEvent:[event autorelease]];

}

- (BOOL) addBreadcrumb:(NSString*)name
        withAttributes:(NSDictionary*)attributes {
    if(!name.length) {
        NRLOG_AGENT_ERROR(@"Breadcrumb must be named.");
        return NO;
    }
    NRMACustomEvent *event = [[NRMACustomEvent alloc] initWithEventType:kNRMA_RET_mobileBreadcrumb
                                                              timestamp:[NRMAAnalytics currentTimeMillis]
                                            sessionElapsedTimeInSeconds:[[NSDate date] timeIntervalSinceDate:_sessionStartTime]
                                                 withAttributeValidator:_attributeValidator];
    if (event == nil) {
        NRLOG_AGENT_ERROR(@"Unable to create breadcrumb event");
        return NO;
    }
    
    [event addAttribute:kNRMA_Attrib_name value:name]; // Add the name as an attribute
    
    [attributes enumerateKeysAndObjectsUsingBlock:^(id  _Nonnull key, id  _Nonnull obj, BOOL * _Nonnull stop) {
        [event addAttribute:key value:obj];
    }];
    
    return [_eventManager addEvent:[event autorelease]];

}


- (BOOL) addCustomEvent:(NSString*)eventType
         withAttributes:(NSDictionary*)attributes {
    try {
        if (!__eventTypeRegex) {
            NSError* error = nil;
            __eventTypeRegex = [[NSRegularExpression alloc] initWithPattern:@"^[\\p{L}\\p{Nd} _:.]+$"
                                                                     options:NSRegularExpressionUseUnicodeWordBoundaries
                                                                       error:&error];
            if (error != nil) {
                NRLOG_AGENT_ERROR(@"addCustomEvent failed with error: %@",error);
                return false;
            }
        }

        NSArray* textCheckingResults = [__eventTypeRegex matchesInString:eventType
                                                                 options:NSMatchingReportCompletion
                                                                   range:NSMakeRange(0, eventType.length)];

        if (!(textCheckingResults.count > 0 && ((NSTextCheckingResult*)textCheckingResults[0]).range.length == eventType.length)) {
            NRLOG_AGENT_ERROR(@"Failed to add event type: %@. EventType is may only contain word characters, numbers, spaces, colons, underscores, and periods.",eventType);
            return NO;
        }

        // Reserved event types belong to the agent.
        for (NSString* reserved in [NRMAAnalytics reservedEventTypes]) {
            if ([reserved isEqualToString:eventType]) {
                NRLOG_AGENT_ERROR(@"Failed to add event type: %@. \"%@\" is reserved for use by the agent.", eventType, reserved);
                return NO;
            }
        }

        NRMACustomEvent* event = [[NRMACustomEvent alloc] initWithEventType:eventType
                                                                  timestamp:[NRMAAnalytics currentTimeMillis]
                                                sessionElapsedTimeInSeconds:[[NSDate date] timeIntervalSinceDate:_sessionStartTime] withAttributeValidator:_attributeValidator];
        [attributes enumerateKeysAndObjectsUsingBlock:^(id  _Nonnull key, id  _Nonnull obj, BOOL * _Nonnull stop) {
            [event addAttribute:key value:obj];
        }];
        return [_eventManager addEvent:[event autorelease]];
        

    } catch (std::exception& e){
        NRLOG_AGENT_ERROR(@"Failed to add event: %s",e.what());
        return NO;
    } catch (...) {
        NRLOG_AGENT_ERROR(@"Failed to add event named: %@.\nPossible due to reserved word conflict.",eventType);
        return NO;
    }
    return NO;
}

- (BOOL)recordUserAction:(NRMAUserAction *)userAction {
    if (userAction == nil) { return NO; };
    NRMAUserActionEvent* event = [[NRMAUserActionEvent alloc] initWithTimestamp:[NRMAAnalytics currentTimeMillis]
                                                    sessionElapsedTimeInSeconds:[[NSDate date] timeIntervalSinceDate:_sessionStartTime]
                                                                       category:kNRMA_RET_userAction withAttributeValidator:_attributeValidator];

    if (userAction.associatedMethod.length > 0) {
        [event addAttribute:kNRMA_RA_methodExecuted value:userAction.associatedMethod];
    }

    if (userAction.associatedClass.length > 0) {
        [event addAttribute:kNRMA_RA_targetObject value:userAction.associatedClass];
    }

    if (userAction.elementLabel.length > 0) {
        [event addAttribute:kNRMA_RA_label value:userAction.elementLabel];
    }

    if ((userAction.accessibilityId.length > 0)) {
        [event addAttribute:kNRMA_RA_accessibility value:userAction.accessibilityId];
    }

    if ((userAction.interactionCoordinates.length > 0)) {
        [event addAttribute:kNRMA_RA_touchCoordinates value:userAction.interactionCoordinates];
    }

    if ((userAction.actionType.length > 0)) {
        [event addAttribute:kNMRA_RA_actionType value:userAction.actionType];
    }

    if ((userAction.elementFrame.length > 0)) {
        [event addAttribute:kNRMA_RA_frame value:userAction.elementFrame];
    }

    NSString* deviceOrientation = [NewRelicInternalUtils deviceOrientation];
    if (deviceOrientation.length > 0) {
        [event addAttribute:kNRMA_RA_orientation value:deviceOrientation];
    }

    return [_eventManager addEvent:[event autorelease]];

    return false;
}

- (BOOL) incrementSessionAttribute:(NSString*)name value:(NSNumber*)number {
    return [_sessionAttributeManager incrementSessionAttribute:name value:number];
}

- (BOOL) incrementSessionAttribute:(NSString*)name value:(NSNumber*)number persistent:(BOOL)persistent {
    return [_sessionAttributeManager incrementSessionAttribute:name value:number];
}

- (NSString*) analyticsJSONString {
    NSError *error = nil;
    return [_eventManager getEventJSONStringWithError:&error clearEvents:true];

}

- (NSString*) sessionAttributeJSONString {
    return [_sessionAttributeManager sessionAttributeJSONString];
}


// One-time upgrade path from the old C++ analytics: session attributes used to be duplicated into
// a file-backed attribute store. Import the last session from it, keyed by the sessionId it
// recorded, then delete the file. Call once at startup, before NRMASAM is created.
+ (void) migrateLegacyAttributeStore {
    @try {
        NSDictionary *dictionary = [self legacyDuplicatedAttributes];
        NSString *sessionId = dictionary[@"sessionId"];
        if ([sessionId isKindOfClass:[NSString class]] && sessionId.length > 0) {
            [[NRSessionStore shared] importLegacySessionWithSessionId:sessionId
                                                         lastUpdateMs:(int64_t)([[NSDate date] timeIntervalSince1970] * 1000.0)
                                                    sessionAttributes:dictionary
                                                    privateAttributes:@{}];
        }
        // Only once the attributes are safely imported: the store's file is now stale.
        [self removeStaleLegacyStoreFiles:@[@"attributeDupStore.txt", @"attributeDupStore.txt.bak"]];
    } @catch (NSException *exception) {
        NRLOG_AGENT_VERBOSE(@"Failed to migrate legacy attribute store: %@", exception.reason);
    }

    // Nothing reads or writes the old events files any more (events persist under nr_event_cache/).
    // Their contents aren't migrated: they only ever fed a crash report's event list.
    [self removeStaleLegacyStoreFiles:@[@"eventsStore.txt", @"eventsStore.txt.bak",
                                        @"eventsDupStore.txt", @"eventsDupStore.txt.bak"]];
}

// The attributes in the legacy duplication store, as a dictionary. Empty if there is no store.
+ (NSDictionary *) legacyDuplicatedAttributes {
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    try {
        PersistentStore<std::string, BaseValue> store{kLegacyAttributeDupStoreName,
                                                      [NewRelicInternalUtils getStorePath].UTF8String,
                                                      &NewRelic::Value::createValue};
        for (const auto& entry : store.load()) {
            const auto& value = entry.second;
            if (!value) { continue; }
            NSString *key = @(entry.first.c_str());
            switch (value->getCategory()) {
                case BaseValue::Category::STRING:
                    attributes[key] = @(dynamic_cast<NewRelic::String*>(value.get())->getValue().c_str());
                    break;
                case BaseValue::Category::NUMBER:
                    attributes[key] = @(dynamic_cast<NewRelic::Number*>(value.get())->doubleValue());
                    break;
                case BaseValue::Category::BOOLEAN:
                    attributes[key] = @(dynamic_cast<NewRelic::Boolean*>(value.get())->getValue());
                    break;
                default:
                    break;
            }
        }
    } catch (std::exception& e) {
        NRLOG_AGENT_VERBOSE(@"Failed to read legacy attribute store: %s", e.what());
    } catch (...) {
        NRLOG_AGENT_VERBOSE(@"Failed to read legacy attribute store.");
    }
    return attributes;
}

+ (void) removeStaleLegacyStoreFiles:(NSArray<NSString *> *)filenames {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *storePath = [NewRelicInternalUtils getStorePath];
    for (NSString *filename in filenames) {
        NSString *path = [storePath stringByAppendingPathComponent:filename];
        if ([fileManager fileExistsAtPath:path]) {
            NSError *error = nil;
            if (![fileManager removeItemAtPath:path error:&error]) {
                NRLOG_AGENT_VERBOSE(@"Failed to remove stale legacy store file %@: %@", filename, error.localizedDescription);
            }
        }
    }
}

+ (void) clearDuplicationStores
{
    [self removeStaleLegacyStoreFiles:@[@"attributeDupStore.txt", @"attributeDupStore.txt.bak"]];
}


- (void) clearLastSessionsAnalytics {
    [_sessionAttributeManager removeAllSessionAndPrivateAttributes];
    [_eventManager empty];
    [_eventManager resetTimestamp];

}

//Harvest Aware methods

- (void) sessionWillEnd {
    _sessionWillEnd = YES;

    [self endSessionReusable];
}

- (void) newSession {
    _newSession = YES;
    [self endSessionReusable];
}

- (void) newSessionWithStartTime:(long long)sessionStartTime {
    [self setSessionStartTime:sessionStartTime];
    [self newSession];
}

- (void) endSessionReusable {
    if(![self addSessionEndAttribute]) { //has exception handling within
        NRLOG_AGENT_ERROR(@"failed to add session end attribute.");
    }

    if(![self addSessionEvent]) { //has exception handling within
        NRLOG_AGENT_ERROR(@"failed to add a session event");
    }

}

- (void) onHarvestBefore {
    NSTimeInterval currentTimeMs = [NRMAAnalytics currentTimeMillis];
    BOOL queueTimeExceeded = [_eventManager didReachMaxQueueTime:currentTimeMs];
    BOOL queueTimeExceededForMetric = [_eventManager didExceedMaxQueueTime:currentTimeMs];

    if (queueTimeExceededForMetric) {
        [NRMASupportMetricHelper enqueueEventQueueTimeExceededMetric];
    }

    if (_sessionWillEnd || _newSession || queueTimeExceeded) {
        _newSession = NO;
        [self handleHarvest];
    }

    // Event retention is gated on the flag inside the controller; session manifests are
    // refreshed and swept regardless.
    [[NREventPersistenceController shared] performRetentionSweepWithNowMs:(int64_t)currentTimeMs];
    NSString *sessionId = [[NewRelicAgentInternal sharedInstance] currentSessionId];
    if (sessionId.length > 0) {
        [[NRSessionStore shared] refreshSessionManifestWithSessionId:sessionId
                                                               nowMs:(int64_t)currentTimeMs];
    }
}

- (void) onHarvestSuccess {
    if ([NRMAFlags shouldEnableEventPersistence]) {
        [[NREventPersistenceController shared] confirmLastRecoveryHarvestSucceeded];
    }
}

-(void) handleHarvest {
    NRMAHarvestableAnalytics* harvestableAnalytics = [[NRMAHarvestableAnalytics alloc] initWithAttributeJSON:[self sessionAttributeJSONString]
                                                                                                    EventJSON:[self analyticsJSONString]];

    [NRMAHarvestController addHarvestableAnalytics:harvestableAnalytics];
    [harvestableAnalytics release];
}

- (BOOL) addSessionEndAttribute {

    NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:_sessionStartTime];

    if (![_sessionAttributeManager setNRSessionAttribute:kNRMA_RA_sessionDuration value:@(elapsed)]) {
        NRLOG_AGENT_ERROR(@"failed to add session end attribute.");
        return NO;
    }

    return YES;
}

- (BOOL) addSessionEvent {
    NRMASessionEvent *event = [[NRMASessionEvent alloc] initWithTimestamp:[NRMAAnalytics currentTimeMillis]
                                              sessionElapsedTimeInSeconds:[[NSDate date] timeIntervalSinceDate:_sessionStartTime]
                                                                 category:@"Session" withAttributeValidator:_attributeValidator];

    return [_eventManager addEvent:[event autorelease]];
}

- (id<AttributeValidatorProtocol>) getAttributeValidator {
    return _attributeValidator;
}

#pragma mark Static helpers.

+ (int64_t) currentTimeMillis {
    double timestamp = [[NSDate date] timeIntervalSince1970];
    int64_t timeInMilisInt64 = (int64_t)(timestamp * 1000);
    return timeInMilisInt64;
}

/*
 * Event types reserved for the agent; -addCustomEvent: rejects them.
 */
+ (NSArray<NSString*>*) reservedEventTypes {
    return @[kNRMA_RET_mobile,
             kNRMA_RET_mobileCrash,
             kNRMA_RET_mobileRequest,
             kNRMA_RET_mobileRequestError,
             kNRMA_RET_mobileSession,
             kNRMA_RET_mobileBreadcrumb];
}

+ (NSArray<NSString*>*) reservedKeywords {
    return [NSArray arrayWithObjects:
            kNRMA_RA_eventType,
            kNRMA_RA_type,
            kNRMA_RA_timestamp,
            kNRMA_RA_category,
            kNRMA_RA_accountId,
            kNRMA_RA_appId,
            kNRMA_RA_appName,
            kNRMA_RA_appBuild,
            kNRMA_RA_uuid,
            kNRMA_RA_sessionDuration,
            kNRMA_RA_osName,
            kNRMA_RA_osVersion,
            kNRMA_RA_osMajorVersion,
            kNRMA_RA_deviceManufacturer,
            kNRMA_RA_deviceModel,
            kNRMA_RA_carrier,
            kNRMA_RA_newRelicVersion,
            kNRMA_RA_memUsageMb,
            kNRMA_RA_sessionId,
            kNRMA_RA_install,
            kNRMA_RA_upgradeFrom,
            kNRMA_RA_platform,
            kNRMA_RA_platformVersion,
            kNRMA_RA_lastInteraction,
            kNRMA_RA_hasReplay
        ,nil];
}

+ (NSArray<NSString*>*) reservedPrefixes {
    return [NSArray arrayWithObjects:
            kNRMA_RP_newRelic,
            kNRMA_RP_nr,
            nil];
}

@end
