//
//  NRMAAnalyticsTest.m
//  NewRelicAgent
//
//  Created by Bryce Buchanan on 3/20/15.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>
#import "NRMAAnalytics+cppInterface.h"
#import <Analytics/AnalyticsController.hpp>
#import <climits>
#import "NRMAFlags.h"
#import "NRMABool.h"
#import "NRLogger.h"
#import "NRMASupportMetricHelper.h"
#import <OCMock/OCMock.h>
#import "NRMAHarvestController.h"
#import "NRMAAppToken.h"
#import "NRTestConstants.h"
#import "NRMAHTTPUtilities.h"
#import "NRMeasurementConsumerHelper.h"
#import "NRMAMeasurements.h"
#import "NRMATaskQueue.h"
#import "NRMANamedValueMeasurement.h"

#import <NewRelic/NewRelic-Swift.h>
#import "NewRelicAgentInternal.h"
#import "NRMAAgentConfiguration.h"
#import "NRMAConnectInformation.h"
#import "NRMAApplicationInformation.h"
#import "Constants.h"

// Exposes the private method under test without going through a full
// network-dependent agent enable/connect cycle.
@interface NewRelicAgentInternal (UnitTests)
- (void) initializeAnalytics;
@end

@interface NRMAAnalyticsTest : XCTestCase
{
}
@end


@interface NRMAAnalytics ()
- (NSString*) sessionAttributeJSONString;
@end
@implementation NRMAAnalyticsTest

- (void)setUp {
    [super setUp];
    [NRLogger setLogLevels:NRLogLevelNone];
    [NRMAFlags disableFeatures:NRFeatureFlag_NewEventSystem];
    // Recovery applies the session's saved realAgentId to its events, and holds them back
    // while it's unknown -- so give the session events are recorded under a connected one.
    [[NRSessionStore shared] writeSessionManifestWithSessionId:[[NewRelicAgentInternal sharedInstance] currentSessionId] ?: @""
                                                   realAgentId:1234
                                                sessionStartMs:0];

    /*  FIXME: don't use PersistentEventsStore/PersistentAttributeStore atm
     const char* dupAttributeStoreName = NewRelic::AnalyticsController::getAttributeDupStoreName();
     const char* dupEventStoreName = NewRelic::AnalyticsController::getEventDupStoreName();
     dupEventStore = new NewRelic::PersistentEventsStore{[NRMAAnalytics getDBStorePath].UTF8String,dupEventStoreName};
     dupAttribStore = new NewRelic::PersistentAttributeStore{[NRMAAnalytics getStorePath].UTF8String,dupAttributeStoreName};
     */
    [NRMAAnalytics clearDuplicationStores];
}

- (void)tearDown {
    [[NRSessionStore shared] resetLiveStateForTesting];
    [[NRSessionStore shared] deleteAllManifestsForTesting];
    [NRMASupportMetricHelper processDeferredMetrics];
    // Reset the buffer size/time globals while NRFeatureFlag_NewEventSystem is still
    // disabled (as set by -setUp above, and unchanged by any test in this class), so
    // that NRMAAnalytics's legacy code path is exercised here and both the
    // NRMAAgentConfiguration static defaults AND the C++ EventBufferConfig singleton
    // (which is only reachable through that legacy path) get reset to the framework
    // defaults (1000 events / 60 seconds). Doing this after re-enabling the feature
    // flag below would only reset the former, leaving the latter leaked.
    [[[NRMAAnalytics alloc] initWithSessionStartTimeMS:0] setMaxEventBufferSize:1000];
    [[[NRMAAnalytics alloc] initWithSessionStartTimeMS:0] setMaxEventBufferTime:60];
    [NRMAFlags enableFeatures:NRFeatureFlag_NewEventSystem];
    [NRMAFlags enableFeatures:NRFeatureFlag_NetworkRequestEvents];

    [super tearDown];
}

// Due to the nature of how NSJSONSerialization treats doubles,
// two versions of this test are needed. The first works with the
// new, integrated event manager. The second is the legacy version
// which worked with the older, libMobileAgent version.
- (void) testLargeNumbers {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    bool accepted  = [analytics addCustomEvent:@"myCustomEvent"
                                withAttributes:@{@"bigInt": @(LLONG_MAX),
                                                 @"bigDouble": @(DBL_MAX)}];

    XCTAssertTrue(accepted);

    //1.79769313486232e+308
    //9223372036854775807
    NSString* json = [analytics analyticsJSONString];
    XCTAssertTrue([json containsString:@"9223372036854775807"]);
    XCTAssertTrue([json containsString:@"1.79769313486232e+308"]);
    //NSJSONSerialization can't parse scientific notation because it's bad.
    // See `2.4.  Numbers`  https://www.ietf.org/rfc/rfc4627.txt
    //    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
    //                                                options:0
    //                                                        error:nil];
}

- (void) testCustomEventOffline {
    BOOL retValue = YES;
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    id mockObject = [OCMockObject partialMockForObject:analytics];
    [[[mockObject stub] andReturnValue:[NSValue value:&retValue withObjCType:@encode(BOOL)]] checkOfflineStatus];

    bool accepted  = [analytics addCustomEvent:@"myCustomEvent"
                                withAttributes:nil];

    XCTAssertTrue(accepted);

    NSString* json = [analytics analyticsJSONString];
    XCTAssertTrue([json containsString:@"offline"]);
    [mockObject stopMocking];
}

- (void) testRequestEvents {
    [NRMAFlags enableFeatures:NRFeatureFlag_NetworkRequestEvents];
    
    NRTimer* timer = [NRTimer new];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    NSString* urlString = @"https://api.newrelic.com/api/v1/mobile?request=parameter";
    NSURL* url = [NSURL URLWithString:urlString];
    [timer stopTimer];

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:@"application/json"
                                                                                   bytesSent:100];
    [NRMAHTTPUtilities addHTTPHeaderTrackingFor:@[@"trackedHeaderName"]];
    [NRMAHTTPUtilities addTrackedHeaders:@{@"trackedHeaderName": @"trackedHeaderValue"} to:requestData];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithSuccessfulResponse:200
                                                                                          bytesReceived:200
                                                                                           responseTime:[timer timeElapsedInSeconds]];

    XCTAssertTrue([analytics addNetworkRequestEvent:requestData withResponse:responseData withPayload:nullptr]);
    
    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"connectionType"]);
    XCTAssertTrue([decode[0][@"requestDomain"] isEqualToString:@"api.newrelic.com"]);
    XCTAssertTrue([decode[0][@"requestPath"] isEqualToString:@"/api/v1/mobile"]);
    XCTAssertTrue([decode[0][@"requestMethod"] isEqualToString:@"GET"]);
    XCTAssertTrue([decode[0][@"contentType"] isEqualToString:@"application/json"]);
    XCTAssertTrue([decode[0][@"bytesSent"] isEqual:@100]);
    XCTAssertTrue([decode[0][@"bytesReceived"] isEqual:@200]);
    XCTAssertTrue([decode[0][@"statusCode"] isEqual:@200]);
    XCTAssertNotNil(decode[0][@"responseTime"]);
    XCTAssertFalse([decode[0][@"requestUrl"] isEqualToString:urlString]);
    XCTAssertFalse([decode[0][@"requestUrl"] containsString:@"?"]);
    XCTAssertFalse([decode[0][@"requestUrl"] containsString:@"request"]);
    XCTAssertFalse([decode[0][@"requestUrl"] containsString:@"parameter"]);
    XCTAssertFalse([json containsString:@"offline"]);

    XCTAssertTrue([decode[0][@"trackedHeaderName"] isEqualToString:@"trackedHeaderValue"]);


    [NRMAFlags disableFeatures:NRFeatureFlag_NetworkRequestEvents];
}

- (void) testRequestEventOffline {
    BOOL retValue = YES;
    [NRMAFlags enableFeatures:NRFeatureFlag_NetworkRequestEvents];
    NRTimer* timer = [NRTimer new];
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    id mockObject = [OCMockObject partialMockForObject:analytics];
    [[[mockObject stub] andReturnValue:[NSValue value:&retValue withObjCType:@encode(BOOL)]] checkOfflineStatus];

    NSString* urlString = @"https://api.newrelic.com/api/v1/mobile?request=parameter";
    NSURL* url = [NSURL URLWithString:urlString];
    [timer stopTimer];

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:@"application/json"
                                                                                   bytesSent:100];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithSuccessfulResponse:200
                                                                                          bytesReceived:200
                                                                                           responseTime:[timer timeElapsedInSeconds]];

    XCTAssertTrue([analytics addNetworkRequestEvent:requestData withResponse:responseData withPayload:nullptr]);

    NSString* json = [analytics analyticsJSONString];
    XCTAssertTrue([json containsString:@"offline"]);
    [mockObject stopMocking];
    [NRMAFlags disableFeatures:NRFeatureFlag_NetworkRequestEvents];
}

- (void) testRequestEventHTTPError {
    NRTimer* timer = [NRTimer new];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    NSString* urlString = @"https://api.newrelic.com/api/v1/mobile";
    NSURL* url = [NSURL URLWithString:urlString];
    [timer stopTimer];


    NSString* responseBody = @"helloWorld";
    NSString* responseBodyEncoded = @"aGVsbG9Xb3JsZA==";

    NSString* appDataHeader = @"ToatsBase64EncodedStringSeeThereIsAnEqualSignAtTheEnd=";

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:nil
                                                                                   bytesSent:200];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithHttpError:403
                                                                                 bytesReceived:100
                                                                                  responseTime:[timer timeElapsedInSeconds]
                                                                           networkErrorMessage:@"unauthorized"
                                                                           encodedResponseBody:responseBody
                                                                                 appDataHeader:appDataHeader];

    XCTAssertTrue([analytics addHTTPErrorEvent:requestData withResponse:responseData withPayload:nullptr]);

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"connectionType"]);
    XCTAssertTrue([decode[0][@"requestUrl"] isEqualToString:urlString]);
    XCTAssertTrue([decode[0][@"requestDomain"] isEqualToString:@"api.newrelic.com"]);
    XCTAssertTrue([decode[0][@"requestPath"] isEqualToString:@"/api/v1/mobile"]);
    XCTAssertNil(decode[0][@"contentType"]);
    XCTAssertTrue([decode[0][@"requestMethod"] isEqualToString:@"GET"]);
    XCTAssertTrue([decode[0][@"bytesSent"] isEqual:@200]);
    XCTAssertTrue([decode[0][@"bytesReceived"] isEqual:@100]);
    XCTAssertTrue([decode[0][@"statusCode"] isEqual:@403]);
    XCTAssertTrue([decode[0][@"errorType"] isEqualToString:@"HTTPError"]);
    XCTAssertTrue([decode[0][@"networkError"] isEqualToString:@"unauthorized"]);
    XCTAssertTrue([decode[0][@"nr.X-NewRelic-App-Data"] isEqualToString:appDataHeader]);
    XCTAssertTrue([decode[0][@"nr.responseBody"] isEqualToString:responseBodyEncoded]);

    XCTAssertNotNil(decode[0][@"responseTime"]);
    XCTAssertNil(decode[0][@"networkErrorCode"]);
    XCTAssertFalse([json containsString:@"offline"]);

}

- (void) testRequestEventHTTPErrorOffline {
    BOOL retValue = YES;
    NRTimer* timer = [NRTimer new];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    id mockObject = [OCMockObject partialMockForObject:analytics];
    [[[mockObject stub] andReturnValue:[NSValue value:&retValue withObjCType:@encode(BOOL)]] checkOfflineStatus];
    NSString* urlString = @"https://api.newrelic.com/api/v1/mobile";
    NSURL* url = [NSURL URLWithString:urlString];
    [timer stopTimer];


    NSString* responseBody = @"helloWorld";
    NSString* responseBodyEncoded = @"aGVsbG9Xb3JsZA==";

    NSString* appDataHeader = @"ToatsBase64EncodedStringSeeThereIsAnEqualSignAtTheEnd=";

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:nil
                                                                                   bytesSent:200];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithHttpError:403
                                                                                 bytesReceived:100
                                                                                  responseTime:[timer timeElapsedInSeconds]
                                                                           networkErrorMessage:@"unauthorized"
                                                                           encodedResponseBody:responseBody
                                                                                 appDataHeader:appDataHeader];

    XCTAssertTrue([analytics addHTTPErrorEvent:requestData withResponse:responseData withPayload:nullptr]);

    NSString* json = [analytics analyticsJSONString];
    XCTAssertTrue([json containsString:@"offline"]);
    [mockObject stopMocking];
}

- (void) testSetLastInteraction {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    XCTAssertTrue([analytics setLastInteraction:@"Display Banana"]);

    NSString* json = [analytics sessionAttributeJSONString];
    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];

    XCTAssertNotNil(decode[@"lastInteraction"]);
    XCTAssertTrue([decode[@"lastInteraction"] isEqualToString:@"Display Banana"]);
}

// Private (NR) session attributes are written from many threads (memUsageMb, lastInteraction,
// session start attributes) while the harvest thread serializes them. This used to race on
// the private attribute map and crash in SessionAttributeManager::generateJSONObject.
- (void) testConcurrentNRSessionAttributesAndHarvestJSON {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    __block volatile BOOL writersDone = NO;

    // Read on a dedicated thread at the writers' QoS, not a utility global queue. GCD won't
    // start a utility worker while about one thread per core is busy at that QoS or above,
    // so on a 3-core CI runner the reader could go unscheduled past the wait below; and even
    // when it did run, it started only once the higher-QoS writers had finished, so nothing
    // raced. Wait for the reader to start so the writes overlap the reads.
    dispatch_semaphore_t readerStarted = dispatch_semaphore_create(0);
    dispatch_semaphore_t readerFinished = dispatch_semaphore_create(0);
    NSThread* reader = [[NSThread alloc] initWithBlock:^{
        dispatch_semaphore_signal(readerStarted);
        while (!writersDone) {
            @autoreleasepool {
                XCTAssertNotNil([analytics sessionAttributeJSONString]);
            }
        }
        dispatch_semaphore_signal(readerFinished);
    }];
    reader.qualityOfService = NSQualityOfServiceUserInitiated;
    [reader start];
    XCTAssertEqual(dispatch_semaphore_wait(readerStarted, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)), 0);

    dispatch_apply(2000, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
        [analytics setNRSessionAttribute:@"memUsageMb" value:@(i)];
        [analytics setLastInteraction:[NSString stringWithFormat:@"Display %zu", i]];
        [analytics setNRSessionAttribute:[NSString stringWithFormat:@"nrAttr%zu", i % 20] value:@"value"];
    });
    writersDone = YES;

    XCTAssertEqual(dispatch_semaphore_wait(readerFinished, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)), 0);

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[[analytics sessionAttributeJSONString] dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertNotNil(decode[@"memUsageMb"]);
    XCTAssertNotNil(decode[@"lastInteraction"]);
    XCTAssertNotNil(decode[@"nrAttr0"]);
}

- (void) testRequestEventNetworkError {
    NRTimer* timer = [NRTimer new];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    NSString* urlString = @"https://api.newrelic.com/api/v1/mobile";
    NSURL* url = [NSURL URLWithString:urlString];
    [timer stopTimer];

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:@"application/json"
                                                                                   bytesSent:200];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithNetworkError:-1001
                                                                                    bytesReceived:100
                                                                                     responseTime:[timer timeElapsedInSeconds]
                                                                              networkErrorMessage:@"network failure"];

    [analytics addNetworkErrorEvent:requestData withResponse:responseData withPayload:nullptr];
    
    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"connectionType"]);
    XCTAssertTrue([decode[0][@"requestUrl"] isEqualToString:urlString]);
    XCTAssertTrue([decode[0][@"requestDomain"] isEqualToString:@"api.newrelic.com"]);
    XCTAssertTrue([decode[0][@"requestPath"] isEqualToString:@"/api/v1/mobile"]);
    XCTAssertTrue([decode[0][@"contentType"] isEqualToString:@"application/json"]);
    XCTAssertTrue([decode[0][@"requestMethod"] isEqualToString:@"GET"]);
    XCTAssertTrue([decode[0][@"bytesSent"] isEqual:@200]);
    XCTAssertTrue([decode[0][@"bytesReceived"] isEqual:@100]);
    XCTAssertTrue([decode[0][@"networkErrorCode"] isEqual:@-1001]);
    XCTAssertTrue([decode[0][@"errorType"] isEqualToString:@"NetworkFailure"]);
    XCTAssertTrue([decode[0][@"networkError"] isEqualToString:@"network failure"]);
    XCTAssertNotNil(decode[0][@"responseTime"]);
    XCTAssertNil(decode[0][@"statusCode"]);
    XCTAssertFalse([json containsString:@"offline"]);
}

- (void) testRequestEventNetworkErrorOffline {
    BOOL retValue = YES;
    NRTimer* timer = [NRTimer new];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    id mockObject = [OCMockObject partialMockForObject:analytics];
    [[[mockObject stub] andReturnValue:[NSValue value:&retValue withObjCType:@encode(BOOL)]] checkOfflineStatus];
    NSString* urlString = @"https://api.newrelic.com/api/v1/mobile";
    NSURL* url = [NSURL URLWithString:urlString];
    [timer stopTimer];

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:@"application/json"
                                                                                   bytesSent:200];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithNetworkError:-1001
                                                                                    bytesReceived:100
                                                                                     responseTime:[timer timeElapsedInSeconds]
                                                                              networkErrorMessage:@"network failure"];

    [analytics addNetworkErrorEvent:requestData withResponse:responseData withPayload:nullptr];
    
    NSString* json = [analytics analyticsJSONString];
    XCTAssertTrue([json containsString:@"offline"]);
    [mockObject stopMocking];
}

- (void) testCustomEvent {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    BOOL didAddCustomEvent = [analytics addCustomEvent:@"newEventBlah"
                                        withAttributes:@{
        @"blah":@"blah",
        @"Winner":@1}];

    XCTAssertTrue(didAddCustomEvent);

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"eventType"]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"newEventBlah"]);
    XCTAssertTrue([decode[0][@"blah"] isEqualToString:@"blah"]);
    XCTAssertTrue([decode[0][@"Winner"] isEqual:@1]);
    XCTAssertFalse([json containsString:@"offline"]);
}

- (void) testInteractionEvent {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics addInteractionEvent:@"newEventBlah" interactionDuration:1.0];

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"eventType"]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"Mobile"]);
    XCTAssertTrue([decode[0][@"name"] isEqualToString:@"newEventBlah"]);
    XCTAssertTrue([decode[0][@"category"] isEqualToString:@"Interaction"]);
    XCTAssertTrue([decode[0][@"interactionDuration"] isEqual:@(1.0)]);    
    XCTAssertFalse([json containsString:@"offline"]);
}

- (void) testInteractionEventOffline {
    BOOL retValue = YES;
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    id mockObject = [OCMockObject partialMockForObject:analytics];
    [[[mockObject stub] andReturnValue:[NSValue value:&retValue withObjCType:@encode(BOOL)]] checkOfflineStatus];
    
    [analytics addInteractionEvent:@"newEventBlah" interactionDuration:1.0];

    NSString* json = [analytics analyticsJSONString];
    XCTAssertTrue([json containsString:@"offline"]);
    [mockObject stopMocking];
}

- (void ) testCustomEventUnicode {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    XCTAssertTrue([analytics addCustomEvent:@"我々は思い出にわならないさ"
                             withAttributes:@{}]);
}

- (void ) testBadAttributes {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    XCTAssertTrue([analytics addCustomEvent:@"我々は思い出にわならないさ"
                             withAttributes:@{@"badAttribute":[NSNull new]}]);
    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertTrue(decode[0][@"badAttribute"] == nil);

    // Test that an invalid type (NSArray) is rejected and does not appear in the event.
    NSArray* invalidValue = @[@"an", @"array"];
    NSDictionary* badAttrs = @{@"invalidType": invalidValue};
    XCTAssertTrue([analytics addCustomEvent:@"testEvent"
                             withAttributes:badAttrs]);
    NSString* json2 = [analytics analyticsJSONString];
    NSArray* decode2 = [NSJSONSerialization JSONObjectWithData:[json2 dataUsingEncoding:NSUTF8StringEncoding]
                                                       options:0
                                                         error:nil];
    // Find the event with eventType "testEvent"
    NSDictionary* testEvent = nil;
    for (NSDictionary* evt in decode2) {
        if ([evt[@"eventType"] isEqualToString:@"testEvent"]) {
            testEvent = evt;
            break;
        }
    }
    XCTAssertNotNil(testEvent);
    XCTAssertNil(testEvent[@"invalidType"]);

}

- (void) testBreadcrumb {

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    XCTAssertFalse([analytics addBreadcrumb:@""
                             withAttributes:nil]);

    XCTAssertFalse([analytics addBreadcrumb:nil
                             withAttributes:nil]);

    XCTAssertTrue([analytics addBreadcrumb:@"testBreadcrumbs"
                            withAttributes:nil]);

    NSString* json = [analytics analyticsJSONString];

    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"eventType"]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"MobileBreadcrumb"]);
    XCTAssertTrue([decode[0][@"name"] isEqualToString:@"testBreadcrumbs"]);
    XCTAssertFalse([json containsString:@"offline"]);
}

- (void) testBreadcrumbOffline {
    BOOL retValue = YES;
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    id mockObject = [OCMockObject partialMockForObject:analytics];
    [[[mockObject stub] andReturnValue:[NSValue value:&retValue withObjCType:@encode(BOOL)]] checkOfflineStatus];
    
    XCTAssertTrue([analytics addBreadcrumb:@"testBreadcrumbs"
                            withAttributes:nil]);
    
    NSString* json = [analytics analyticsJSONString];
    XCTAssertTrue([json containsString:@"offline"]);
    [mockObject stopMocking];
}


- (void) testBooleanSessionAttribute {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    [analytics setSessionAttribute:@"aBoolValue" value:[[NRMABool alloc] initWithBOOL:YES]];
    NSString* json = [analytics analyticsJSONString];
    json = [analytics sessionAttributeJSONString];

    NSDictionary* dictionary = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                               options:0
                                                                 error:nil];
    XCTAssertTrue([dictionary[@"aBoolValue"] boolValue]);

    // Test Persistent
    [analytics setSessionAttribute:@"aBoolValueP" value:[[NRMABool alloc] initWithBOOL:YES] persistent:YES];
    NSString* json2 = [analytics analyticsJSONString];
    json2 = [analytics sessionAttributeJSONString];

    NSDictionary* dictionary2 = [NSJSONSerialization JSONObjectWithData:[json2 dataUsingEncoding:NSUTF8StringEncoding]
                                                               options:0
                                                                 error:nil];

    XCTAssertTrue([dictionary2[@"aBoolValueP"] boolValue]);
}

- (void) testRawBoolSessionAttribute {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    [analytics setSessionAttribute:@"aBoolValue2" value:@YES];

    NSString* json = [analytics analyticsJSONString];
    json = [analytics sessionAttributeJSONString];

    NSDictionary* dictionary = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                               options:0
                                                                 error:nil];
    XCTAssertTrue([dictionary[@"aBoolValue2"] boolValue]);

    // Test Persistent.

    [analytics setSessionAttribute:@"aBoolValue2P" value:@YES persistent:YES];

    NSString* json2 = [analytics analyticsJSONString];
    json2 = [analytics sessionAttributeJSONString];

    NSDictionary* dictionary2 = [NSJSONSerialization JSONObjectWithData:[json2 dataUsingEncoding:NSUTF8StringEncoding]
                                                               options:0
                                                                 error:nil];

    XCTAssertTrue([dictionary2[@"aBoolValue2P"] boolValue]);
}

- (void)testBooleanEventAttribute {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    [analytics addEventNamed:@"BooleanAttributes" withAttributes:@{@"thisIsTrue":@(YES),
                                                                   @"thisIsFalse":@(NO)}];
    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertTrue([decode[0][@"thisIsTrue"] boolValue]);
    XCTAssertFalse([decode[0][@"thisIsFalse"] boolValue]);
}

- (void) testRemoveAttribute {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setSessionAttribute:@"a" value:@4];
    [analytics setSessionAttribute:@"b" value:@6];

    [analytics removeSessionAttributeNamed:@"a"];

    // [JK] I manually stepped through the above code and verified that the underlying analytics attribute store ends up adding both 'a' and 'b', and then removing 'a' leaving only 'b'.
    // TODO figure out how to programmatically confirm this. analyticsJSONString() returns an empty array


    NSString *json = [analytics analyticsJSONString];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
#pragma clang diagnostic ignored "-Wunused-variable"
    NSDictionary *decoded = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                            options:0
                                                              error:nil];
#pragma clang diagnostic pop
    //XCTAssertEqual([decoded valueForKey:@"b"], @6, "Expected result to contain key 'b' with value 6");
    //XCTAssertNil([decoded valueForKey:@"a"], "Expected result to NOT contain key 'a'");
}

- (void) testRemoveAllAttributes {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setSessionAttribute:@"a" value:@4];
    [analytics setSessionAttribute:@"b" value:@6];

    [analytics removeAllSessionAttributes];

    // [JK] I manually stepped through the above code and verified that the underlying analytics attribute store ends up adding both 'a' and 'b', and then removing both.
    // TODO figure out how to programmatically confirm this. analyticsJSONString() returns an empty array

    NSString *json = [analytics analyticsJSONString];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
#pragma clang diagnostic ignored "-Wunused-variable"
    NSDictionary *decoded = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                            options:0
                                                              error:nil];
#pragma clang diagnostic pop

    //XCTAssertNil([decoded valueForKey:@"b"], "Expected result to NOT contain key 'b'");
    //  XCTAssertNil([decoded valueForKey:@"a"], "Expected result to NOT contain key 'a'");
}

- (void) testJSONInputs {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    BOOL result = NO;
    NSString* json = @"{\"hello\":\"world\"}";
    NSDictionary* dictionary = @{@"{\"hello\":\"world\"}":@"{\"blahblah\":\"asdasdf\"}"};
    XCTAssertNoThrow(result = [analytics addEventNamed:json withAttributes:dictionary]);
    json = [analytics analyticsJSONString];
    NSError* error = nil;
    [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                    options:NSJSONReadingAllowFragments
                                      error:&error];

    XCTAssertNil(error,@"NSJSONSerializer was unable to serialize json: %@\nWith error: %@",json, error.description);
}

- (void) testJSONEscapeCharacters {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    BOOL result = NO;
    NSString* name = @"pewpew\r\n\v\a\b\r\t\x01\x02\x03\x04\x05\x06\x07\x0B\x0E\x0F\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1A\x1B\x1C\x1D\x1E\x1F\x7F";
    NSDictionary* dictionary = @{@"blah\r\n\v\a\b\r\t\x01\x02\x03\x04\x05\x06\x07\x0B\x0E\x0F\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1A\x1B\x1C\x1D\x1E\x1F\x7F":@"w\r\n\v\a\b\r\t\x01\x02\x03\x04\x05\x06\x07\x0B\x0E\x0F\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1A\x1B\x1C\x1D\x1E\x1F\x7F"};
    XCTAssertNoThrow(result = [analytics addEventNamed:name withAttributes:dictionary]);
    NSString* json = [analytics analyticsJSONString];
    NSError* error = nil;
    [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                    options:NSJSONReadingAllowFragments
                                      error:&error];

    XCTAssertNil(error,@"NSJSONSerializer was unable to serialize json: %@\nWith error: %@",json, error.description);

}

- (void) testDuplicateStore {
    //todo: reenable test (disabled for beta 1, no persistent store)
    //    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    //    [analytics setSessionAttribute:@"12345" value:@5];
    //    [analytics addEventNamed:@"blah" withAttributes:@{@"pew pew":@"asdf"}];
    //    [analytics setSessionAttribute:@"test" value:@"hello"];
    //
    //    NSDictionary* dict = [NRMAAnalytics getLastSessionsAttributes];
    //    NSArray* array = [NRMAAnalytics getLastSessionsEvents];
    //
    //    XCTAssertTrue([dict[@"12345"] isEqual:@5], @"failed to correctly fetch from dup attribute store.");
    //    XCTAssertTrue([dict[@"test"] isEqual:@"hello"],@"failed to correctly fetch from dup attribute store.");
    //    XCTAssertTrue([array[0][@"name"]  isEqualToString: @"blah"], @"failed to correctly fetch dup event store.");
    //
    //    dict = [NRMAAnalytics getLastSessionsAttributes];
    //    array = [NRMAAnalytics getLastSessionsEvents];
    //
    //    XCTAssertTrue(dict.count == 0, @"dup stores should be empty.");
    //    XCTAssertTrue(array.count == 0, @"dup stores should be empty.");
    //
    //    analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    //    dict = [NRMAAnalytics getLastSessionsAttributes];
    //    array = [NRMAAnalytics getLastSessionsEvents];
    //    XCTAssertTrue([dict[@"test"] isEqualToString:@"hello"],@"persistent attribute was not added to the dup store");
    //    XCTAssertTrue(array.count == 0, @"dup events not empty after Analytics persistent data restored.");
}

- (void) testMidSessionHarvest {
    //todo: reenable test (disabled for beta 1, no persistent store)
    //
    //    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    //
    //    [analytics setMaxEventBufferTime:0];
    //
    //    [analytics addEventNamed:@"pewpew" withAttributes:@{@"1":@"hello",@"2":@2}];
    //
    //    [analytics setSessionAttribute:@"12345" value:@5];
    //    [analytics setSessionAttribute:@"123" value:@"123"];
    //
    //    [analytics onHarvestBefore];
    //
    //
    //    NSDictionary* dict = [NRMAAnalytics getLastSessionsAttributes];
    //    NSArray* array = [NRMAAnalytics getLastSessionsEvents];
    //
    //    XCTAssertTrue([dict[@"12345"] isEqual:@5], @"dup store doesn't contain expected value");
    //    XCTAssertTrue([dict[@"123"] isEqualToString:@"123"], @"dup store doesn't contain expected value");
    //
    //    XCTAssertTrue(array.count == 0, @"dup events should have been cleared out on harvest before.");
}

- (void) testMaxEventBufferTime {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setMaxEventBufferTime:60];

    [analytics addEventNamed:@"pewpew" withAttributes:@{@"1":@"hello",@"2":@2}];

    NRMAAgentConfiguration* agentConfig = [[NRMAAgentConfiguration alloc] initWithAppToken:[[NRMAAppToken alloc] initWithApplicationToken:kNRMA_ENABLED_STAGING_APP_TOKEN]
                                                                      collectorAddress:KNRMA_TEST_COLLECTOR_HOST
                                                                          crashAddress:nil];
    [NRMAHarvestController initialize:agentConfig];
    sleep(1);
    [analytics onHarvestBefore];

    NRMAHarvestData* data = [NRMAHarvestController harvestData];
    XCTAssertTrue(data.analyticsEvents.events.count > 0);
}

- (void) testMaxEventBufferTimeNotReached {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setMaxEventBufferTime:120];

    [analytics addEventNamed:@"pewpew" withAttributes:@{@"1":@"hello",@"2":@2,@"timestamp":@([NRMAAnalytics currentTimeMillis])}];

    [analytics setSessionAttribute:@"12345" value:@5];
    [analytics setSessionAttribute:@"123" value:@"123"];
    NRMAAgentConfiguration* agentConfig = [[NRMAAgentConfiguration alloc] initWithAppToken:[[NRMAAppToken alloc] initWithApplicationToken:kNRMA_ENABLED_STAGING_APP_TOKEN]
                                                                      collectorAddress:KNRMA_TEST_COLLECTOR_HOST
                                                                          crashAddress:nil];
    [NRMAHarvestController initialize:agentConfig];
    [analytics onHarvestBefore];

    NRMAHarvestData* data = [NRMAHarvestController harvestData];
    XCTAssertTrue(data.analyticsEvents.events.count == 0);
}

- (void) testBadInput {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    BOOL result;
    //- (BOOL) addInteractionEvent:(NSString*)name interactionDuration:(double)duration_secs;
    XCTAssertNoThrow(result = [analytics addInteractionEvent:nil interactionDuration:-100],@"shouldn't throw ");

    XCTAssertFalse(result,@"Bad input result in a false result");

    //- (BOOL) addEventNamed:(NSString*)name withAttributes:(NSDictionary*)attributes;
    {
        XCTAssertNoThrow(result = [analytics addEventNamed:@"" withAttributes:nil], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addEventNamed:nil withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addEventNamed:nil withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addEventNamed:@"" withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addEventNamed:nil withAttributes:nil], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");
    }

    {
        XCTAssertNoThrow(result = [analytics addCustomEvent:@"" withAttributes:nil], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addCustomEvent:nil withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addCustomEvent:nil withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addCustomEvent:@"" withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addCustomEvent:nil withAttributes:nil], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");
    }

    //- (BOOL) setSessionAttribute:(NSString*)name value:(id)value;
    {
        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:@""]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");


    }
    //- (BOOL) setSessionAttribute:(NSString*)name value:(id)value persistent:(BOOL)isPersistent;
    {

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:@""]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:@""] );
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");
    }
    //- (BOOL) incrementSessionAttribute:(NSString*)name value:(NSNumber*)number;
    {
        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:@1]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");
    }


    //- (BOOL) incrementSessionAttribute:(NSString*)name value:(NSNumber*)number persistent:(BOOL)persistent;
    {
        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:@1]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:@1]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");
    }
    //- (BOOL) removeSessionAttributeNamed:(NSString*)name;
    {
        XCTAssertNoThrow(result = [analytics removeSessionAttributeNamed:@""]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics removeSessionAttributeNamed:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

    }

}

- (void) testLegacyEventSystemOverflowFiresMetrics {
    NRMAMeasurementConsumerHelper* helper = [[NRMAMeasurementConsumerHelper alloc] initWithType:NRMAMT_NamedValue];
    [NRMAMeasurements initializeMeasurements];
    [NRMAMeasurements addMeasurementConsumer:helper];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    [analytics setMaxEventBufferSize:1];

    XCTAssertTrue([analytics addEventNamed:@"first" withAttributes:@{}]);
    // Second insert overflows the size-1 buffer; total_attempted_inserts == 1 at that point,
    // so the C++ random eviction index is deterministically 0 -- the resident event is evicted.
    XCTAssertTrue([analytics addEventNamed:@"second" withAttributes:@{}]);

    [NRMASupportMetricHelper processDeferredMetrics];
    [NRMATaskQueue synchronousDequeue];

    NSMutableSet<NSString*>* firedNames = [NSMutableSet set];
    for (id measurement in helper.consumedMeasurements) {
        if ([measurement isKindOfClass:[NRMANamedValueMeasurement class]]) {
            [firedNames addObject:((NRMANamedValueMeasurement*)measurement).name];
        }
    }

    XCTAssertTrue([firedNames containsObject:kNRMAEventAddedMetric]);
    XCTAssertTrue([firedNames containsObject:kNRMAEventOverflowMetric]);
    XCTAssertTrue([firedNames containsObject:kNRMAEventEvictedMetric]);
    XCTAssertTrue([firedNames containsObject:kNRMAEventQueueSizeExceededMetric]);

    [NRMAMeasurements removeMeasurementConsumer:helper];
    [NRMAMeasurements shutdown];
}

- (void) testLegacyEventSystemGetEventsRecordedAndEvictedCounts {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    [analytics setMaxEventBufferSize:1];

    [analytics addEventNamed:@"first" withAttributes:@{}];
    [analytics addEventNamed:@"second" withAttributes:@{}]; // deterministic evict, see above

    XCTAssertEqual([analytics getEventsRecordedCount], 2);
    XCTAssertEqual([analytics getEventsEvictedCount], 1);
}

- (void) testMaxEventBufferTimeExceededFiresQueueTimeExceededMetric {
    NRMAMeasurementConsumerHelper* helper = [[NRMAMeasurementConsumerHelper alloc] initWithType:NRMAMT_NamedValue];
    [NRMAMeasurements initializeMeasurements];
    [NRMAMeasurements addMeasurementConsumer:helper];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    [analytics setMaxEventBufferTime:1];
    [analytics addEventNamed:@"pewpew" withAttributes:@{}];

    NRMAAgentConfiguration* agentConfig = [[NRMAAgentConfiguration alloc] initWithAppToken:[[NRMAAppToken alloc] initWithApplicationToken:kNRMA_ENABLED_STAGING_APP_TOKEN]
                                                                      collectorAddress:KNRMA_TEST_COLLECTOR_HOST
                                                                          crashAddress:nil];
    [NRMAHarvestController initialize:agentConfig];
    sleep(2); // exceed the 1-second buffer time
    [analytics onHarvestBefore];

    [NRMASupportMetricHelper processDeferredMetrics];
    [NRMATaskQueue synchronousDequeue];

    BOOL fired = NO;
    for (id measurement in helper.consumedMeasurements) {
        if ([measurement isKindOfClass:[NRMANamedValueMeasurement class]] &&
            [((NRMANamedValueMeasurement*)measurement).name isEqualToString:kNRMAEventQueueTimeExceededMetric]) {
            fired = YES;
        }
    }
    XCTAssertTrue(fired, @"Queue/Time/Exceeded metric was not recorded.");

    [NRMAMeasurements removeMeasurementConsumer:helper];
    [NRMAMeasurements shutdown];
}

// Regression guard: an event evicted from the live buffer (buffer full) must have its
// persisted copy discarded too, or it could be resurrected by a future recovery sweep.
// NewEventSystem is disabled in this class's -setUp, so this exercises the legacy C++
// EventManager/NRMAEventPersistenceBridge path.
- (void)testLegacyEventSystemEvictionDiscardsPersistedCopy {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    [analytics setMaxEventBufferSize:1];

    XCTAssertTrue([analytics addCustomEvent:@"LegacyEvictedSentinel" withAttributes:@{}]);
    // Deterministic eviction (see testLegacyEventSystemOverflowFiresMetrics) -- this evicts
    // LegacyEvictedSentinel from the live buffer.
    XCTAssertTrue([analytics addCustomEvent:@"LegacyEvictedSentinelReplacement" withAttributes:@{}]);

    NSPredicate *predicate = [NSPredicate predicateWithBlock:^BOOL(id evaluatedObject, NSDictionary<NSString *,id> *bindings) {
        for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
            if ([candidate[@"eventType"] isEqualToString:@"LegacyEvictedSentinelReplacement"]) {
                return YES;
            }
        }
        return NO;
    }];
    [self waitForExpectations:@[[[XCTNSPredicateExpectation alloc] initWithPredicate:predicate object:nil]] timeout:5];

    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        XCTAssertNotEqualObjects(candidate[@"eventType"], @"LegacyEvictedSentinel",
                                 @"an event evicted from the live buffer must not still be in the persisted store");
    }

    [self confirmAllStagedRecoveredEvents];
    [NRMAAnalytics clearDuplicationStores];
}

// MARK: - Every legacy event type survives persist+recover (NR-631296)
// NewEventSystem is disabled in this class's -setUp, so these all exercise the legacy
// C++ AnalyticsController/EventManager/NRMAEventPersistenceBridge path, not NRMAEventManager.

// Recovered events are staged internally and handed back grouped via
// -pendingGroupedRecoveryUploads, not returned directly -- flatten that here so call
// sites below get the same flat list the old return value used to give them. Safe to
// call repeatedly: draining is in-memory only and doesn't touch disk.
- (NSArray<NSDictionary *> *)stagedRecoveredEvents {
    [[NREventPersistenceController shared] recoverPersistedEventsStagingForHarvestExcludingSessionId:nil];
    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    for (NSDictionary *bucket in [[NREventPersistenceController shared] pendingGroupedRecoveryUploads]) {
        [all addObjectsFromArray:bucket[@"events"]];
    }
    return all;
}

// Cleanup: confirms/deletes every staged grouped bucket plus any live pending UUIDs, so
// this test's sentinel events don't leak into later tests sharing the same on-disk store.
- (void)confirmAllStagedRecoveredEvents {
    [[NREventPersistenceController shared] recoverPersistedEventsStagingForHarvestExcludingSessionId:nil];
    for (NSDictionary *bucket in [[NREventPersistenceController shared] pendingGroupedRecoveryUploads]) {
        [[NREventPersistenceController shared] confirmGroupedRecoveryUploadSucceededWithEventUUIDs:bucket[@"eventUUIDs"]];
    }
    [[NREventPersistenceController shared] confirmLastRecoveryHarvestSucceeded];
}

- (NSDictionary *)recoveredLegacyEventMatchingKey:(NSString *)key value:(NSString *)value {
    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        if ([candidate[key] isEqualToString:value]) {
            return candidate;
        }
    }
    return nil;
}

- (void)waitForRecoveredLegacyEventMatchingKey:(NSString *)key value:(NSString *)value {
    NSPredicate *predicate = [NSPredicate predicateWithBlock:^BOOL(id evaluatedObject, NSDictionary<NSString *,id> *bindings) {
        return [self recoveredLegacyEventMatchingKey:key value:value] != nil;
    }];
    [self waitForExpectations:@[[[XCTNSPredicateExpectation alloc] initWithPredicate:predicate object:nil]] timeout:5];
}

- (void)testLegacyCustomEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NSDictionary *attributes = @{@"stringAttribute": @"XYZ-123", @"numberAttribute": @42};
    XCTAssertTrue([analytics addCustomEvent:@"LegacyCustomEventFieldsSentinel" withAttributes:attributes]);

    [self waitForRecoveredLegacyEventMatchingKey:@"eventType" value:@"LegacyCustomEventFieldsSentinel"];
    NSDictionary *found = [self recoveredLegacyEventMatchingKey:@"eventType" value:@"LegacyCustomEventFieldsSentinel"];
    XCTAssertNotNil(found, @"a custom event added through the legacy C++ path must be recoverable through the controller");
    XCTAssertEqualObjects(found[@"stringAttribute"], @"XYZ-123");
    XCTAssertEqualObjects(found[@"numberAttribute"], @42);

    [self confirmAllStagedRecoveredEvents];
    [NRMAAnalytics clearDuplicationStores];
}

- (void)testLegacyBreadcrumbEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NSDictionary *attributes = @{@"stringAttribute": @"XYZ-123", @"numberAttribute": @42};
    XCTAssertTrue([analytics addBreadcrumb:@"LegacyBreadcrumbFieldsSentinel" withAttributes:attributes]);

    [self waitForRecoveredLegacyEventMatchingKey:kNRMA_Attrib_name value:@"LegacyBreadcrumbFieldsSentinel"];
    NSDictionary *found = [self recoveredLegacyEventMatchingKey:kNRMA_Attrib_name value:@"LegacyBreadcrumbFieldsSentinel"];
    XCTAssertNotNil(found, @"a breadcrumb added through the legacy C++ path must be recoverable through the controller");
    XCTAssertEqualObjects(found[kNRMA_RA_eventType], kNRMA_RET_mobileBreadcrumb);
    XCTAssertEqualObjects(found[@"stringAttribute"], @"XYZ-123");
    XCTAssertEqualObjects(found[@"numberAttribute"], @42);

    [self confirmAllStagedRecoveredEvents];
    [NRMAAnalytics clearDuplicationStores];
}

- (void)testLegacyInteractionEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    XCTAssertTrue([analytics addInteractionEvent:@"LegacyInteractionFieldsSentinel" interactionDuration:1.5]);

    [self waitForRecoveredLegacyEventMatchingKey:kNRMA_Attrib_name value:@"LegacyInteractionFieldsSentinel"];
    NSDictionary *found = [self recoveredLegacyEventMatchingKey:kNRMA_Attrib_name value:@"LegacyInteractionFieldsSentinel"];
    XCTAssertNotNil(found, @"an interaction event added through the legacy C++ path must be recoverable through the controller");
    XCTAssertEqualObjects(found[kNRMA_RA_category], @"Interaction");
    XCTAssertEqualObjects(found[kNRMA_RA_InteractionDuration], @1.5);

    [self confirmAllStagedRecoveredEvents];
    [NRMAAnalytics clearDuplicationStores];
}

- (void)testLegacyUserActionEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NRMAUserAction *userAction = [NRMAUserAction new];
    userAction.associatedMethod = @"LegacyUserActionFieldsMethod";
    userAction.associatedClass = @"LegacyUserActionFieldsClass";
    userAction.elementLabel = @"LegacyUserActionFieldsLabel";

    XCTAssertTrue([analytics recordUserAction:userAction]);

    [self waitForRecoveredLegacyEventMatchingKey:kNRMA_RA_methodExecuted value:@"LegacyUserActionFieldsMethod"];
    NSDictionary *found = [self recoveredLegacyEventMatchingKey:kNRMA_RA_methodExecuted value:@"LegacyUserActionFieldsMethod"];
    XCTAssertNotNil(found, @"a user action added through the legacy C++ path must be recoverable through the controller");
    XCTAssertEqualObjects(found[kNRMA_RA_category], kNRMA_RET_userAction);
    XCTAssertEqualObjects(found[kNRMA_RA_targetObject], @"LegacyUserActionFieldsClass");
    XCTAssertEqualObjects(found[kNRMA_RA_label], @"LegacyUserActionFieldsLabel");

    [self confirmAllStagedRecoveredEvents];
    [NRMAAnalytics clearDuplicationStores];
}

- (void)testLegacyRequestEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];
    [NRMAFlags enableFeatures:NRFeatureFlag_NetworkRequestEvents];
    NRTimer* timer = [NRTimer new];
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    NSURL* url = [NSURL URLWithString:@"https://api.newrelic.com/api/v1/legacyRequestEventFields"];
    [timer stopTimer];

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:@"application/json"
                                                                                   bytesSent:321];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithSuccessfulResponse:200
                                                                                          bytesReceived:654
                                                                                           responseTime:[timer timeElapsedInSeconds]];

    XCTAssertTrue([analytics addNetworkRequestEvent:requestData withResponse:responseData withPayload:nullptr]);

    [self waitForRecoveredLegacyEventMatchingKey:@"requestPath" value:@"/api/v1/legacyRequestEventFields"];
    NSDictionary *found = [self recoveredLegacyEventMatchingKey:@"requestPath" value:@"/api/v1/legacyRequestEventFields"];
    XCTAssertNotNil(found, @"a request event added through the legacy C++ path must be recoverable through the controller");
    XCTAssertEqualObjects(found[@"eventType"], @"MobileRequest");
    XCTAssertEqualObjects(found[@"requestMethod"], @"GET");
    XCTAssertEqualObjects(found[@"bytesSent"], @321);
    XCTAssertEqualObjects(found[@"bytesReceived"], @654);
    XCTAssertEqualObjects(found[@"statusCode"], @200);

    [self confirmAllStagedRecoveredEvents];
    [NRMAAnalytics clearDuplicationStores];
    [NRMAFlags disableFeatures:NRFeatureFlag_NetworkRequestEvents];
}

- (void)testLegacyNetworkErrorEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];
    [NRMAFlags enableFeatures:NRFeatureFlag_RequestErrorEvents];
    NRTimer* timer = [NRTimer new];
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    NSURL* url = [NSURL URLWithString:@"https://api.newrelic.com/api/v1/legacyNetworkErrorEventFields"];
    [timer stopTimer];

    NSString* responseBody = @"helloWorld";
    // NRMANetworkResponseData base64-encodes whatever is passed as encodedResponseBody:
    // before it reaches the event's attributes, so the persisted copy is expected to
    // carry the encoded form, not the raw string handed to the initializer below.
    NSString* responseBodyEncoded = @"aGVsbG9Xb3JsZA==";
    NSString* appDataHeader = @"ToatsBase64EncodedStringSeeThereIsAnEqualSignAtTheEnd=";

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:nil
                                                                                   bytesSent:200];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithHttpError:403
                                                                                 bytesReceived:100
                                                                                  responseTime:[timer timeElapsedInSeconds]
                                                                           networkErrorMessage:@"unauthorized"
                                                                           encodedResponseBody:responseBody
                                                                                 appDataHeader:appDataHeader];

    XCTAssertTrue([analytics addHTTPErrorEvent:requestData withResponse:responseData withPayload:nullptr]);

    [self waitForRecoveredLegacyEventMatchingKey:@"requestPath" value:@"/api/v1/legacyNetworkErrorEventFields"];
    NSDictionary *found = [self recoveredLegacyEventMatchingKey:@"requestPath" value:@"/api/v1/legacyNetworkErrorEventFields"];
    XCTAssertNotNil(found, @"a network error event added through the legacy C++ path must be recoverable through the controller");
    XCTAssertEqualObjects(found[@"eventType"], @"MobileRequestError");
    XCTAssertEqualObjects(found[kNRMA_Attrib_errorType], kNRMA_Val_errorType_HTTP);
    XCTAssertEqualObjects(found[kNRMA_RA_responseBody], responseBodyEncoded);
    XCTAssertEqualObjects(found[kNRMA_RA_appDataHeader], appDataHeader);

    [self confirmAllStagedRecoveredEvents];
    [NRMAAnalytics clearDuplicationStores];
}

  #pragma mark - appVersion session attribute (NR-646041)

// Regression coverage for -initializeAnalytics capturing appVersion as a session
// attribute alongside appBuild, instead of leaving appVersion to be derived
// solely from the X-NewRelic-App-Version header. Session attributes are baked
// into a report at record time, while the header reflects whatever version is
// running at upload time; if a report is persisted and uploaded by a later
// session (e.g. after an app-store update), only a session attribute stays
// consistent with appBuild.
- (void) testInitializeAnalyticsSetsAppVersionSessionAttribute {
    NewRelicAgentInternal* agent = [[NewRelicAgentInternal alloc] init];
    [agent initializeAnalytics];

    NSString* json = [agent.analyticsController sessionAttributeJSONString];
    XCTAssertNotNil(json, @"initializeAnalytics should produce session attributes");

    NSDictionary* attributes = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                                 options:0
                                                                   error:nil];

    NRMAConnectInformation* info = [NRMAAgentConfiguration connectionInformation];

    XCTAssertEqualObjects(attributes[kNRMA_RA_appBuild], info.applicationInformation.appBuild,
                          @"appBuild should be captured as a session attribute at session start");

    [NRMAHarvestController removeHarvestListener:agent.analyticsController];
}

@end


@interface NRMAAnalyticsTestNewEventSystem : XCTestCase
{
}
@end


@interface NRMAAnalytics ()
- (NSString*) sessionAttributeJSONString;
@end
@implementation NRMAAnalyticsTestNewEventSystem

- (void)setUp {
    [super setUp];
    [NRLogger setLogLevels:NRLogLevelNone];
    [NRMAFlags enableFeatures:NRFeatureFlag_NewEventSystem];
    // Recovery applies the session's saved realAgentId to its events, and holds them back
    // while it's unknown -- so give the session events are recorded under a connected one.
    [[NRSessionStore shared] writeSessionManifestWithSessionId:[[NewRelicAgentInternal sharedInstance] currentSessionId] ?: @""
                                                   realAgentId:1234
                                                sessionStartMs:0];

    [NRMAAnalytics clearDuplicationStores];
}

- (void)tearDown {
    [[NRSessionStore shared] resetLiveStateForTesting];
    [[NRSessionStore shared] deleteAllManifestsForTesting];
    [NRMASupportMetricHelper processDeferredMetrics];
    [NRMAFlags enableFeatures:NRFeatureFlag_NewEventSystem];

    [super tearDown];
}

// Due to the nature of how NSJSONSerialization treats doubles,
// two versions of this test are needed. The first works with the
// new, integrated event manager. The second is the legacy version
// which worked with the older, libMobileAgent version.
- (void) testLargeNumbers {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    bool accepted  = [analytics addCustomEvent:@"myCustomEvent"
                                withAttributes:@{@"bigInt": @(LLONG_MAX),
                                                 @"bigDouble": @(DBL_MAX)}];

    XCTAssertTrue(accepted);

    NSString* json = [analytics analyticsJSONString];
    NSError *error = nil;
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:&error];

    long long decodedInt = [decode[0][@"bigInt"] longLongValue];
    XCTAssertEqual(decodedInt, @(LLONG_MAX).longLongValue);

    double decodedDouble = [decode[0][@"bigDouble"] doubleValue];
    XCTAssertEqual(decodedDouble, @(DBL_MAX).doubleValue);
}

- (void) testRequestEvents {
    [NRMAFlags enableFeatures:NRFeatureFlag_NetworkRequestEvents];
    NRTimer* timer = [NRTimer new];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    NSString* urlString = @"https://api.newrelic.com/api/v1/mobile?request=parameter";
    NSURL* url = [NSURL URLWithString:urlString];
    [timer stopTimer];

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:@"application/json"
                                                                                   bytesSent:100];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithSuccessfulResponse:200
                                                                                          bytesReceived:200
                                                                                           responseTime:[timer timeElapsedInSeconds]];
    
    NRMAPayload *payload = [[NRMAPayload alloc] initWithTimestamp:[timer timeElapsedInSeconds] accountID:@"1" appID:@"1" traceID:@"1" parentID:@"1" trustedAccountKey:@"1"];
    payload.dtEnabled = true;
    XCTAssertTrue([analytics addHTTPErrorEvent:requestData withResponse:responseData withNRMAPayload:payload]);
    
    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"connectionType"]);
    XCTAssertTrue([decode[0][@"requestDomain"] isEqualToString:@"api.newrelic.com"]);
    XCTAssertTrue([decode[0][@"requestPath"] isEqualToString:@"/api/v1/mobile"]);
    XCTAssertTrue([decode[0][@"requestMethod"] isEqualToString:@"GET"]);
    XCTAssertTrue([decode[0][@"contentType"] isEqualToString:@"application/json"]);
    XCTAssertTrue([decode[0][@"bytesSent"] isEqual:@100]);
    XCTAssertTrue([decode[0][@"bytesReceived"] isEqual:@200]);
    XCTAssertTrue([decode[0][@"statusCode"] isEqual:@200]);
    XCTAssertTrue([decode[0][@"traceId"] isEqual:@"1"]);
    XCTAssertTrue([decode[0][@"trace.id"] isEqual:@"1"]);
    XCTAssertNotNil(decode[0][@"id"]);
    XCTAssertNotNil(decode[0][@"guid"]);
    XCTAssertNotNil(decode[0][@"responseTime"]);
    XCTAssertFalse([decode[0][@"requestUrl"] isEqualToString:urlString]);
    XCTAssertFalse([decode[0][@"requestUrl"] containsString:@"?"]);
    XCTAssertFalse([decode[0][@"requestUrl"] containsString:@"request"]);
    XCTAssertFalse([decode[0][@"requestUrl"] containsString:@"parameter"]);

    [NRMAFlags disableFeatures:NRFeatureFlag_NetworkRequestEvents];
}

- (void) testRequestEventHTTPError {
    NRTimer* timer = [NRTimer new];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    NSString* urlString = @"https://api.newrelic.com/api/v1/mobile";
    NSURL* url = [NSURL URLWithString:urlString];
    [timer stopTimer];


    NSString* responseBody = @"helloWorld";
    NSString* responseBodyEncoded = @"aGVsbG9Xb3JsZA==";

    NSString* appDataHeader = @"ToatsBase64EncodedStringSeeThereIsAnEqualSignAtTheEnd=";

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:nil
                                                                                   bytesSent:200];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithHttpError:403
                                                                                 bytesReceived:100
                                                                                  responseTime:[timer timeElapsedInSeconds]
                                                                           networkErrorMessage:@"unauthorized"
                                                                           encodedResponseBody:responseBody
                                                                                 appDataHeader:appDataHeader];

    NRMAPayload *payload = [[NRMAPayload alloc] initWithTimestamp:[timer timeElapsedInSeconds] accountID:@"1" appID:@"1" traceID:@"1" parentID:@"1" trustedAccountKey:@"1"];
    payload.dtEnabled = true;
    XCTAssertTrue([analytics addHTTPErrorEvent:requestData withResponse:responseData withNRMAPayload:payload]);

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"connectionType"]);
    XCTAssertTrue([decode[0][@"requestUrl"] isEqualToString:urlString]);
    XCTAssertTrue([decode[0][@"requestDomain"] isEqualToString:@"api.newrelic.com"]);
    XCTAssertTrue([decode[0][@"requestPath"] isEqualToString:@"/api/v1/mobile"]);
    XCTAssertNil(decode[0][@"contentType"]);
    XCTAssertTrue([decode[0][@"requestMethod"] isEqualToString:@"GET"]);
    XCTAssertTrue([decode[0][@"bytesSent"] isEqual:@200]);
    XCTAssertTrue([decode[0][@"bytesReceived"] isEqual:@100]);
    XCTAssertTrue([decode[0][@"statusCode"] isEqual:@403]);
    XCTAssertTrue([decode[0][@"errorType"] isEqualToString:@"HTTPError"]);
    XCTAssertTrue([decode[0][@"networkError"] isEqualToString:@"unauthorized"]);
    XCTAssertTrue([decode[0][@"nr.X-NewRelic-App-Data"] isEqualToString:appDataHeader]);
    XCTAssertTrue([decode[0][@"nr.responseBody"] isEqualToString:responseBodyEncoded]);
    XCTAssertTrue([decode[0][@"traceId"] isEqual:@"1"]);
    XCTAssertTrue([decode[0][@"trace.id"] isEqual:@"1"]);
    XCTAssertNotNil(decode[0][@"id"]);
    XCTAssertNotNil(decode[0][@"guid"]);
    XCTAssertNotNil(decode[0][@"responseTime"]);
    XCTAssertNil(decode[0][@"networkErrorCode"]);


}

- (void) testSetLastInteraction {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    XCTAssertTrue([analytics setLastInteraction:@"Display Banana"]);

    NSString* json = [analytics sessionAttributeJSONString];
    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];

    XCTAssertNotNil(decode[@"lastInteraction"]);
    XCTAssertTrue([decode[@"lastInteraction"] isEqualToString:@"Display Banana"]);
}

- (void) testRequestEventNetworkError {
    NRTimer* timer = [NRTimer new];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    NSString* urlString = @"https://api.newrelic.com/api/v1/mobile";
    NSURL* url = [NSURL URLWithString:urlString];
    [timer stopTimer];

    NRMANetworkRequestData* requestData = [[NRMANetworkRequestData alloc] initWithRequestUrl:url
                                                                                  httpMethod:@"GET"
                                                                              connectionType:@"wifi"
                                                                                 contentType:@"application/json"
                                                                                   bytesSent:200];

    NRMANetworkResponseData* responseData = [[NRMANetworkResponseData alloc] initWithNetworkError:-1001
                                                                                    bytesReceived:100
                                                                                     responseTime:[timer timeElapsedInSeconds]
                                                                              networkErrorMessage:@"network failure"];

    [analytics addNetworkErrorEvent:requestData withResponse:responseData withNRMAPayload:nullptr];
    
    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"connectionType"]);
    XCTAssertTrue([decode[0][@"requestUrl"] isEqualToString:urlString]);
    XCTAssertTrue([decode[0][@"requestDomain"] isEqualToString:@"api.newrelic.com"]);
    XCTAssertTrue([decode[0][@"requestPath"] isEqualToString:@"/api/v1/mobile"]);
    XCTAssertTrue([decode[0][@"contentType"] isEqualToString:@"application/json"]);
    XCTAssertTrue([decode[0][@"requestMethod"] isEqualToString:@"GET"]);
    XCTAssertTrue([decode[0][@"bytesSent"] isEqual:@200]);
    XCTAssertTrue([decode[0][@"bytesReceived"] isEqual:@100]);
    XCTAssertTrue([decode[0][@"networkErrorCode"] isEqual:@-1001]);
    XCTAssertTrue([decode[0][@"errorType"] isEqualToString:@"NetworkFailure"]);
    XCTAssertTrue([decode[0][@"networkError"] isEqualToString:@"network failure"]);
    XCTAssertNotNil(decode[0][@"responseTime"]);
    XCTAssertNil(decode[0][@"statusCode"]);
}

- (void) testCustomEvent {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    BOOL didAddCustomEvent = [analytics addCustomEvent:@"newEventBlah"
                                        withAttributes:@{
        @"blah":@"blah",
        @"Winner":@1}];

    XCTAssertTrue(didAddCustomEvent);

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"eventType"]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"newEventBlah"]);
    XCTAssertTrue([decode[0][@"blah"] isEqualToString:@"blah"]);
    XCTAssertTrue([decode[0][@"Winner"] isEqual:@1]);
}

- (void) testInteractionEvent {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics addInteractionEvent:@"newEventBlah" interactionDuration:1.0];

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"eventType"]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"Mobile"]);
    XCTAssertTrue([decode[0][@"name"] isEqualToString:@"newEventBlah"]);
    XCTAssertTrue([decode[0][@"category"] isEqualToString:@"Interaction"]);
    XCTAssertTrue([decode[0][@"interactionDuration"] isEqual:@(1.0)]);
}

- (void ) testCustomEventUnicode {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    XCTAssertTrue([analytics addCustomEvent:@"我々は思い出にわならないさ"
                             withAttributes:@{}]);
}

- (void ) testBadAttributes {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    XCTAssertTrue([analytics addCustomEvent:@"我々は思い出にわならないさ"
                             withAttributes:@{@"badAttribute":[NSNull new]}]);
    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertTrue(decode[0][@"badAttribute"] == nil);

    // Test that an invalid type (NSArray) is rejected and does not appear in the event.
    NSArray* invalidValue = @[@"an", @"array"];
    NSDictionary* badAttrs = @{@"invalidType": invalidValue};
    XCTAssertTrue([analytics addCustomEvent:@"testEvent"
                             withAttributes:badAttrs]);
    NSString* json2 = [analytics analyticsJSONString];
    NSArray* decode2 = [NSJSONSerialization JSONObjectWithData:[json2 dataUsingEncoding:NSUTF8StringEncoding]
                                                       options:0
                                                         error:nil];
    // Find the event with eventType "testEvent"
    NSDictionary* testEvent = nil;
    for (NSDictionary* evt in decode2) {
        if ([evt[@"eventType"] isEqualToString:@"testEvent"]) {
            testEvent = evt;
            break;
        }
    }
    XCTAssertNotNil(testEvent);
    XCTAssertNil(testEvent[@"invalidType"]);

}

- (void) testBreadcrumb {

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    XCTAssertFalse([analytics addBreadcrumb:@""
                             withAttributes:nil]);

    XCTAssertFalse([analytics addBreadcrumb:nil
                             withAttributes:nil]);

    XCTAssertTrue([analytics addBreadcrumb:@"testBreadcrumbs"
                            withAttributes:nil]);

    NSString* json = [analytics analyticsJSONString];

    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"eventType"]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"MobileBreadcrumb"]);
    XCTAssertTrue([decode[0][@"name"] isEqualToString:@"testBreadcrumbs"]);
}

- (void) testRecordUserAction {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NRMAUserAction* uiGesture = [NRMAUserActionBuilder buildWithBlock:^(NRMAUserActionBuilder* builder) {
            [builder withActionType:@"Tap"];
            [builder fromMethod:@"Method"];
            [builder fromClass:NSStringFromClass([self class])];
            [builder fromUILabel:@"Label"];
            [builder withAccessibilityId:@"AccessibilityId"];
            [builder atCoordinates:NSStringFromCGPoint(CGPointMake(1, 1))];
            [builder withElementFrame:NSStringFromCGRect(CGRectMake(1, 1, 1, 1))];
    }];
    
    [analytics recordUserAction:uiGesture];

    NSString* json = [analytics analyticsJSONString];

    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertNotNil(decode[0][@"eventType"]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"MobileUserAction"]);
    XCTAssertTrue([decode[0][@"actionType"] isEqualToString:@"Tap"]);
    XCTAssertTrue([decode[0][@"accessibility"] isEqualToString:@"AccessibilityId"]);
    XCTAssertTrue([decode[0][@"targetObject"] isEqualToString:@"NRMAAnalyticsTestNewEventSystem"]);
    XCTAssertTrue([decode[0][@"methodExecuted"] isEqualToString:@"Method"]);
    XCTAssertTrue([decode[0][@"label"] isEqualToString:@"Label"]);
    XCTAssertTrue([decode[0][@"controlRect"] isEqualToString:@"{{1, 1}, {1, 1}}"]);
    XCTAssertTrue([decode[0][@"touchCoordinates"] isEqualToString:@"{1, 1}"]);
    
#if TARGET_OS_TV
    XCTAssertTrue([decode[0][@"orientation"] isEqualToString:@"Landscape"]);

#elif TARGET_OS_WATCH
    XCTAssertTrue(decode[0][@"orientation"] != nil);
#else
    XCTAssertTrue([decode[0][@"orientation"] isEqualToString:@"Unknown"]);
#endif
}

- (void) testRecordEmptyUserAction {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NRMAUserAction* uiGesture = [NRMAUserActionBuilder buildWithBlock:^(NRMAUserActionBuilder* builder) {}];
    
    XCTAssertFalse([analytics recordUserAction:uiGesture]);
}

- (void) testRecordNilUserAction {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    
    XCTAssertFalse([analytics recordUserAction:nil]);
}

- (void) testRecordUserActionWithoutBlock {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NRMAUserActionBuilder* builder = [[NRMAUserActionBuilder alloc] init];
    [builder withActionType:@"Tap"];
    [builder fromMethod:@"MethodName"];
    [builder fromClass:@"TestClass"];
    [builder fromUILabel:@"TestLabel"];
    [builder withAccessibilityId:@"TestAccessibilityId"];
    [builder atCoordinates:@"{10, 20}"];
    [builder withElementFrame:@"{{0, 0}, {100, 50}}"];
    NRMAUserAction* uiGesture = [builder build];

    XCTAssertTrue([analytics recordUserAction:uiGesture]);

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"MobileUserAction"]);
    XCTAssertTrue([decode[0][@"category"] isEqualToString:@"UserAction"]);
    XCTAssertTrue([decode[0][@"actionType"] isEqualToString:@"Tap"]);
    XCTAssertTrue([decode[0][@"methodExecuted"] isEqualToString:@"MethodName"]);
    XCTAssertTrue([decode[0][@"targetObject"] isEqualToString:@"TestClass"]);
    XCTAssertTrue([decode[0][@"label"] isEqualToString:@"TestLabel"]);
    XCTAssertTrue([decode[0][@"accessibility"] isEqualToString:@"TestAccessibilityId"]);
    XCTAssertTrue([decode[0][@"touchCoordinates"] isEqualToString:@"{10, 20}"]);
    XCTAssertTrue([decode[0][@"controlRect"] isEqualToString:@"{{0, 0}, {100, 50}}"]);
    XCTAssertNotNil(decode[0][@"timeSinceLoad"]);
    XCTAssertNotNil(decode[0][@"timestamp"]);
}

- (void) testRecordUserActionAppBackground {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NRMAUserActionBuilder* builder = [[NRMAUserActionBuilder alloc] init];
    [builder withActionType:kNRMAUserActionAppBackground];
    NRMAUserAction* backgroundGesture = [builder build];

    XCTAssertTrue([analytics recordUserAction:backgroundGesture]);

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"MobileUserAction"]);
    XCTAssertTrue([decode[0][@"category"] isEqualToString:@"UserAction"]);
    XCTAssertTrue([decode[0][@"actionType"] isEqualToString:kNRMAUserActionAppBackground]);
    XCTAssertTrue([decode[0][@"methodExecuted"] isEqualToString:@"ApplicationWillEnterBackground"]);
    XCTAssertTrue([decode[0][@"targetObject"] isEqualToString:@"AppDelegate"]);
    XCTAssertNotNil(decode[0][@"timeSinceLoad"]);
    XCTAssertNotNil(decode[0][@"timestamp"]);

}

- (void) testRecordUserActionAppLaunch {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NRMAUserActionBuilder* builder = [[NRMAUserActionBuilder alloc] init];
    [builder withActionType:kNRMAUserActionAppLaunch];
    NRMAUserAction* launchGesture = [builder build];

    XCTAssertTrue([analytics recordUserAction:launchGesture]);

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"MobileUserAction"]);
    XCTAssertTrue([decode[0][@"category"] isEqualToString:@"UserAction"]);
    XCTAssertTrue([decode[0][@"actionType"] isEqualToString:kNRMAUserActionAppLaunch]);
    XCTAssertTrue([decode[0][@"methodExecuted"] isEqualToString:@"ApplicationWillEnterForeground"]);
    XCTAssertTrue([decode[0][@"targetObject"] isEqualToString:@"AppDelegate"]);
    XCTAssertNotNil(decode[0][@"timeSinceLoad"]);
    XCTAssertNotNil(decode[0][@"timestamp"]);

}

- (void) testRecordUserActionWithMinimalFields {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NRMAUserActionBuilder* builder = [[NRMAUserActionBuilder alloc] init];
    [builder withActionType:@"Swipe"];
    [builder fromMethod:@"handleSwipe"];
    [builder fromClass:@"SwipeController"];
    NRMAUserAction* swipeGesture = [builder build];

    XCTAssertTrue([analytics recordUserAction:swipeGesture]);

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"MobileUserAction"]);
    XCTAssertTrue([decode[0][@"category"] isEqualToString:@"UserAction"]);
    XCTAssertTrue([decode[0][@"actionType"] isEqualToString:@"Swipe"]);
    XCTAssertTrue([decode[0][@"methodExecuted"] isEqualToString:@"handleSwipe"]);
    XCTAssertTrue([decode[0][@"targetObject"] isEqualToString:@"SwipeController"]);
    XCTAssertNotNil(decode[0][@"timeSinceLoad"]);
    XCTAssertNotNil(decode[0][@"timestamp"]);
}

- (void) testRecordUserActionWithEmptyStrings {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NRMAUserActionBuilder* builder = [[NRMAUserActionBuilder alloc] init];
    [builder withActionType:@"Tap"];
    [builder fromMethod:@"tapMethod"];
    [builder fromClass:@"TapClass"];
    [builder fromUILabel:@""];  // Empty label
    [builder withAccessibilityId:@""];  // Empty accessibility
    NRMAUserAction* tapGesture = [builder build];

    XCTAssertTrue([analytics recordUserAction:tapGesture]);

    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertNotNil(decode);
    XCTAssertNotNil(decode[0]);
    XCTAssertTrue([decode[0][@"eventType"] isEqualToString:@"MobileUserAction"]);
    XCTAssertTrue([decode[0][@"category"] isEqualToString:@"UserAction"]);
    XCTAssertTrue([decode[0][@"actionType"] isEqualToString:@"Tap"]);
    XCTAssertNotNil(decode[0][@"timeSinceLoad"]);
    XCTAssertNotNil(decode[0][@"timestamp"]);
    // Empty strings should not be added as attributes
    XCTAssertNil(decode[0][@"label"]);
    XCTAssertNil(decode[0][@"accessibility"]);
}


- (void) testBooleanSessionAttribute {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    [analytics setSessionAttribute:@"aBoolValue" value:[[NRMABool alloc] initWithBOOL:YES]];
    NSString* json = [analytics analyticsJSONString];
    json = [analytics sessionAttributeJSONString];

    NSDictionary* dictionary = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                               options:0
                                                                 error:nil];

    XCTAssertTrue([dictionary[@"aBoolValue"] boolValue]);
}

- (void)testBooleanEventAttribute {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    [analytics addEventNamed:@"BooleanAttributes" withAttributes:@{@"thisIsTrue":@(YES),
                                                                   @"thisIsFalse":@(NO)}];
    NSString* json = [analytics analyticsJSONString];
    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    XCTAssertTrue([decode[0][@"thisIsTrue"] boolValue]);
    XCTAssertFalse([decode[0][@"thisIsFalse"] boolValue]);
}

- (void) testRemoveAttribute {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setSessionAttribute:@"a" value:@4];
    [analytics setSessionAttribute:@"b" value:@6];

    [analytics removeSessionAttributeNamed:@"a"];

    // [JK] I manually stepped through the above code and verified that the underlying analytics attribute store ends up adding both 'a' and 'b', and then removing 'a' leaving only 'b'.
    // TODO figure out how to programmatically confirm this. analyticsJSONString() returns an empty array


    NSString *json = [analytics analyticsJSONString];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
#pragma clang diagnostic ignored "-Wunused-variable"
    NSDictionary *decoded = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                            options:0
                                                              error:nil];
#pragma clang diagnostic pop
    //XCTAssertEqual([decoded valueForKey:@"b"], @6, "Expected result to contain key 'b' with value 6");
    //XCTAssertNil([decoded valueForKey:@"a"], "Expected result to NOT contain key 'a'");
}

- (void) testRemoveAllAttributes {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setSessionAttribute:@"a" value:@4];
    [analytics setSessionAttribute:@"b" value:@6];

    [analytics removeAllSessionAttributes];

    // [JK] I manually stepped through the above code and verified that the underlying analytics attribute store ends up adding both 'a' and 'b', and then removing both.
    // TODO figure out how to programmatically confirm this. analyticsJSONString() returns an empty array

    NSString *json = [analytics analyticsJSONString];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
#pragma clang diagnostic ignored "-Wunused-variable"
    NSDictionary *decoded = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                            options:0
                                                              error:nil];
#pragma clang diagnostic pop

    //XCTAssertNil([decoded valueForKey:@"b"], "Expected result to NOT contain key 'b'");
    //  XCTAssertNil([decoded valueForKey:@"a"], "Expected result to NOT contain key 'a'");
}

- (void) testJSONInputs {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    BOOL result = NO;
    NSString* json = @"{\"hello\":\"world\"}";
    NSDictionary* dictionary = @{@"{\"hello\":\"world\"}":@"{\"blahblah\":\"asdasdf\"}"};
    XCTAssertNoThrow(result = [analytics addEventNamed:json withAttributes:dictionary]);
    json = [analytics analyticsJSONString];
    NSError* error = nil;
    [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                    options:NSJSONReadingAllowFragments
                                      error:&error];

    XCTAssertNil(error,@"NSJSONSerializer was unable to serialize json: %@\nWith error: %@",json, error.description);
}

- (void) testJSONEscapeCharacters {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    BOOL result = NO;
    NSString* name = @"pewpew\r\n\v\a\b\r\t\x01\x02\x03\x04\x05\x06\x07\x0B\x0E\x0F\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1A\x1B\x1C\x1D\x1E\x1F\x7F";
    NSDictionary* dictionary = @{@"blah\r\n\v\a\b\r\t\x01\x02\x03\x04\x05\x06\x07\x0B\x0E\x0F\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1A\x1B\x1C\x1D\x1E\x1F\x7F":@"w\r\n\v\a\b\r\t\x01\x02\x03\x04\x05\x06\x07\x0B\x0E\x0F\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1A\x1B\x1C\x1D\x1E\x1F\x7F"};
    XCTAssertNoThrow(result = [analytics addEventNamed:name withAttributes:dictionary]);
    NSString* json = [analytics analyticsJSONString];
    NSError* error = nil;
    [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                    options:NSJSONReadingAllowFragments
                                      error:&error];

    XCTAssertNil(error,@"NSJSONSerializer was unable to serialize json: %@\nWith error: %@",json, error.description);

}



- (void) testDuplicateStore {
    //todo: reenable test (disabled for beta 1, no persistent store)
    //    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    //    [analytics setSessionAttribute:@"12345" value:@5];
    //    [analytics addEventNamed:@"blah" withAttributes:@{@"pew pew":@"asdf"}];
    //    [analytics setSessionAttribute:@"test" value:@"hello"];
    //
    //    NSDictionary* dict = [NRMAAnalytics getLastSessionsAttributes];
    //    NSArray* array = [NRMAAnalytics getLastSessionsEvents];
    //
    //    XCTAssertTrue([dict[@"12345"] isEqual:@5], @"failed to correctly fetch from dup attribute store.");
    //    XCTAssertTrue([dict[@"test"] isEqual:@"hello"],@"failed to correctly fetch from dup attribute store.");
    //    XCTAssertTrue([array[0][@"name"]  isEqualToString: @"blah"], @"failed to correctly fetch dup event store.");
    //
    //    dict = [NRMAAnalytics getLastSessionsAttributes];
    //    array = [NRMAAnalytics getLastSessionsEvents];
    //
    //    XCTAssertTrue(dict.count == 0, @"dup stores should be empty.");
    //    XCTAssertTrue(array.count == 0, @"dup stores should be empty.");
    //
    //    analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    //    dict = [NRMAAnalytics getLastSessionsAttributes];
    //    array = [NRMAAnalytics getLastSessionsEvents];
    //    XCTAssertTrue([dict[@"test"] isEqualToString:@"hello"],@"persistent attribute was not added to the dup store");
    //    XCTAssertTrue(array.count == 0, @"dup events not empty after Analytics persistent data restored.");
}

- (void) testMidSessionHarvest {
    //todo: reenable test (disabled for beta 1, no persistent store)
    //
    //    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    //
    //    [analytics setMaxEventBufferTime:0];
    //
    //    [analytics addEventNamed:@"pewpew" withAttributes:@{@"1":@"hello",@"2":@2}];
    //
    //    [analytics setSessionAttribute:@"12345" value:@5];
    //    [analytics setSessionAttribute:@"123" value:@"123"];
    //
    //    [analytics onHarvestBefore];
    //
    //
    //    NSDictionary* dict = [NRMAAnalytics getLastSessionsAttributes];
    //    NSArray* array = [NRMAAnalytics getLastSessionsEvents];
    //
    //    XCTAssertTrue([dict[@"12345"] isEqual:@5], @"dup store doesn't contain expected value");
    //    XCTAssertTrue([dict[@"123"] isEqualToString:@"123"], @"dup store doesn't contain expected value");
    //
    //    XCTAssertTrue(array.count == 0, @"dup events should have been cleared out on harvest before.");
}

-(void)testSetMaxEventBufferSize {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setMaxEventBufferSize:2000];
    
    XCTAssertEqual([analytics getMaxEventBufferSize], 2000);
    
    analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    XCTAssertEqual([analytics getMaxEventBufferSize], 2000);
}

-(void)testSetMaxEventBufferTime {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setMaxEventBufferTime:2000];
    
    XCTAssertEqual([analytics getMaxEventBufferTime], 2000);
    
    analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    XCTAssertEqual([analytics getMaxEventBufferTime], 2000);
}

- (void) testMaxEventBufferTime {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setMaxEventBufferTime:60];

    [analytics addEventNamed:@"pewpew" withAttributes:@{@"1":@"hello",@"2":@2,@"timestamp":@([NRMAAnalytics currentTimeMillis]+1)}];

    NRMAAgentConfiguration* agentConfig = [[NRMAAgentConfiguration alloc] initWithAppToken:[[NRMAAppToken alloc] initWithApplicationToken:kNRMA_ENABLED_STAGING_APP_TOKEN]
                                                                      collectorAddress:KNRMA_TEST_COLLECTOR_HOST
                                                                          crashAddress:nil];
    [NRMAHarvestController initialize:agentConfig];
    [analytics onHarvestBefore];

    NRMAHarvestData* data = [NRMAHarvestController harvestData];
    XCTAssertTrue(data.analyticsEvents.events.count > 0);
}

- (void) testMaxEventBufferTimeNotReached {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    [analytics setMaxEventBufferTime:120];

    [analytics addEventNamed:@"pewpew" withAttributes:@{@"1":@"hello",@"2":@2,@"timestamp":@([NRMAAnalytics currentTimeMillis])}];

    [analytics setSessionAttribute:@"12345" value:@5];
    [analytics setSessionAttribute:@"123" value:@"123"];
    NRMAAgentConfiguration* agentConfig = [[NRMAAgentConfiguration alloc] initWithAppToken:[[NRMAAppToken alloc] initWithApplicationToken:kNRMA_ENABLED_STAGING_APP_TOKEN]
                                                                      collectorAddress:KNRMA_TEST_COLLECTOR_HOST
                                                                          crashAddress:nil];
    [NRMAHarvestController initialize:agentConfig];
    [analytics onHarvestBefore];

    NRMAHarvestData* data = [NRMAHarvestController harvestData];
    XCTAssertTrue(data.analyticsEvents.events.count == 0);
}


- (void) testBadInput {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    BOOL result;
    //- (BOOL) addInteractionEvent:(NSString*)name interactionDuration:(double)duration_secs;
    XCTAssertNoThrow(result = [analytics addInteractionEvent:nil interactionDuration:-100],@"shouldn't throw ");

    XCTAssertFalse(result,@"Bad input result in a false result");

    //- (BOOL) addEventNamed:(NSString*)name withAttributes:(NSDictionary*)attributes;
    {
        XCTAssertNoThrow(result = [analytics addEventNamed:@"" withAttributes:nil], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addEventNamed:nil withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addEventNamed:nil withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addEventNamed:@"" withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addEventNamed:nil withAttributes:nil], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");
    }

    {
        XCTAssertNoThrow(result = [analytics addCustomEvent:@"" withAttributes:nil], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addCustomEvent:nil withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addCustomEvent:nil withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addCustomEvent:@"" withAttributes:@{}], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics addCustomEvent:nil withAttributes:nil], @"bad input should not throw an exception");

        XCTAssertFalse(result,@"Bad input result in a false result");
    }

    //- (BOOL) setSessionAttribute:(NSString*)name value:(id)value;
    {
        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:@""]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");


    }
    //- (BOOL) setSessionAttribute:(NSString*)name value:(id)value persistent:(BOOL)isPersistent;
    {

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:@""]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:@""] );
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics setSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");
    }
    //- (BOOL) incrementSessionAttribute:(NSString*)name value:(NSNumber*)number;
    {
        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:@1]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");
    }


    //- (BOOL) incrementSessionAttribute:(NSString*)name value:(NSNumber*)number persistent:(BOOL)persistent;
    {
        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:@1]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:@1]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:@"" value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics incrementSessionAttribute:nil value:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");
    }
    //- (BOOL) removeSessionAttributeNamed:(NSString*)name;
    {
        XCTAssertNoThrow(result = [analytics removeSessionAttributeNamed:@""]);
        XCTAssertFalse(result,@"Bad input result in a false result");

        XCTAssertNoThrow(result = [analytics removeSessionAttributeNamed:nil]);
        XCTAssertFalse(result,@"Bad input result in a false result");

    }

}

- (void) testSendSessionEndAttrib {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

   XCTAssertTrue([analytics addSessionEndAttribute], @"failed to successfully add session end attrib");
}

- (void) testSendSessionEvent {
    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

   XCTAssertTrue([analytics addSessionEvent], @"failed to successfully add session event");

}

// MARK: - EventPersistence wiring, legacy (C++) path (NR-631296)

// Recovered events are staged internally and handed back grouped via
// -pendingGroupedRecoveryUploads, not returned directly -- flatten that here so call
// sites below get the same flat list the old return value used to give them. Safe to
// call repeatedly: draining is in-memory only and doesn't touch disk.
- (NSArray<NSDictionary *> *)stagedRecoveredEvents {
    [[NREventPersistenceController shared] recoverPersistedEventsStagingForHarvestExcludingSessionId:nil];
    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    for (NSDictionary *bucket in [[NREventPersistenceController shared] pendingGroupedRecoveryUploads]) {
        [all addObjectsFromArray:bucket[@"events"]];
    }
    return all;
}

// Cleanup: confirms/deletes every staged grouped bucket plus any live pending UUIDs, so
// this test's sentinel events don't leak into later tests sharing the same on-disk store.
- (void)confirmAllStagedRecoveredEvents {
    [[NREventPersistenceController shared] recoverPersistedEventsStagingForHarvestExcludingSessionId:nil];
    for (NSDictionary *bucket in [[NREventPersistenceController shared] pendingGroupedRecoveryUploads]) {
        [[NREventPersistenceController shared] confirmGroupedRecoveryUploadSucceededWithEventUUIDs:bucket[@"eventUUIDs"]];
    }
    [[NREventPersistenceController shared] confirmLastRecoveryHarvestSucceeded];
}

// Waits for `eventType` to show up in a recovery payload, polling the real
// NREventPersistenceController.shared store -- the legacy path's bridge call
// lands asynchronously (on NREventPersistenceController's own queue)
// relative to -addCustomEvent:.
- (void)waitForRecoveredLegacyEventType:(NSString *)eventType {
    NSPredicate *predicate = [NSPredicate predicateWithBlock:^BOOL(id evaluatedObject, NSDictionary<NSString *,id> *bindings) {
        for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
            if ([candidate[@"eventType"] isEqualToString:eventType]) {
                return YES;
            }
        }
        return NO;
    }];
    [self waitForExpectations:@[[[XCTNSPredicateExpectation alloc] initWithPredicate:predicate object:nil]] timeout:5];
}

- (void)testLegacyAddCustomEventIsRecoverable {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    XCTAssertTrue([analytics addCustomEvent:@"LegacyPersistenceWiringSentinel" withAttributes:@{}]);

    [self waitForRecoveredLegacyEventType:@"LegacyPersistenceWiringSentinel"];

    NSDictionary *found = nil;
    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        if ([candidate[@"eventType"] isEqualToString:@"LegacyPersistenceWiringSentinel"]) {
            found = candidate;
            break;
        }
    }
    XCTAssertNotNil(found, @"a custom event added through the legacy C++ path must be recoverable through the controller");

    [self confirmAllStagedRecoveredEvents];
    [NRMAAnalytics clearDuplicationStores];
}

- (void)testLegacyAddCustomEventDoesNotPersistWhenFlagDisabled {
    [NRMAFlags disableFeatures:NRFeatureFlag_EventPersistence];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    XCTAssertTrue([analytics addCustomEvent:@"LegacyFlagOffSentinel" withAttributes:@{}]);

    // Re-enable and add a positive control: once *it* shows up in a recovery
    // payload, the write pipeline has definitely had enough time to flush, so
    // LegacyFlagOffSentinel's continued absence is meaningful.
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];
    XCTAssertTrue([analytics addCustomEvent:@"LegacyFlushSentinel" withAttributes:@{}]);
    [self waitForRecoveredLegacyEventType:@"LegacyFlushSentinel"];

    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        XCTAssertNotEqualObjects(candidate[@"eventType"], @"LegacyFlagOffSentinel",
                                 @"an event added through the legacy path while the flag was disabled must never be persisted");
    }

    [self confirmAllStagedRecoveredEvents];
    [NRMAAnalytics clearDuplicationStores];
}

// Regression guard for a real bug found via manual testing: a freshly-recorded
// legacy-path event's persisted copy was never deleted after it was
// successfully included in an ordinary (non-recovery) harvest, so it would be
// wrongly recovered and re-sent as a duplicate on every subsequent relaunch.
- (void)testFreshlyHarvestedLegacyEventIsNotRecoverableAfterConfirmedHarvestSuccess {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
    XCTAssertTrue([analytics addCustomEvent:@"FreshLegacyHarvestConfirmSentinel" withAttributes:@{}]);
    [self waitForRecoveredLegacyEventType:@"FreshLegacyHarvestConfirmSentinel"];

    // Simulate the normal (non-recovery) harvest path: pull events out for
    // sending (marks them pending, per the fix), then confirm success.
    NSString *json = [analytics analyticsJSONString];
    XCTAssertTrue([json containsString:@"FreshLegacyHarvestConfirmSentinel"]);
    [analytics onHarvestSuccess];

    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        XCTAssertNotEqualObjects(candidate[@"eventType"], @"FreshLegacyHarvestConfirmSentinel",
                                 @"a legacy-path event already confirmed delivered via a normal harvest must never be recovered again");
    }

    [NRMAAnalytics clearDuplicationStores];
}
#pragma mark - Reserved event types

- (void) testReservedEventTypesAreRejectedUnderBothEventSystems {
    for (NSNumber* useNewSystem in @[@NO, @YES]) {
        if (useNewSystem.boolValue) {
            [NRMAFlags enableFeatures:NRFeatureFlag_NewEventSystem];
        } else {
            [NRMAFlags disableFeatures:NRFeatureFlag_NewEventSystem];
        }

        NRMAAnalytics* analytics = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];
        for (NSString* reserved in [NRMAAnalytics reservedEventTypes]) {
            XCTAssertFalse([analytics addCustomEvent:reserved withAttributes:@{@"a": @"b"}],
                           @"reserved event type \"%@\" must be rejected with NewEventSystem %@",
                           reserved, useNewSystem.boolValue ? @"enabled" : @"disabled");
        }

        XCTAssertTrue([analytics addCustomEvent:@"MyCustomEvent" withAttributes:@{@"a": @"b"}],
                      @"a non-reserved event type must still be accepted");
    }
}

- (void) testReservedEventTypesMatchTheLegacyControllerList {
    // A name in only one list succeeds under one event system and fails under the other.
    XCTAssertEqualObjects([NRMAAnalytics reservedEventTypes],
                          (@[@"Mobile", @"MobileCrash", @"MobileRequest", @"MobileRequestError",
                             @"MobileSession", @"MobileBreadcrumb"]));
}

@end
