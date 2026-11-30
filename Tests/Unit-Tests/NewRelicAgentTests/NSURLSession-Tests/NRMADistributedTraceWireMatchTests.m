//
//  NRMADistributedTraceWireMatchTests.m
//  Agent
//
//  Copyright © 2026 New Relic. All rights reserved.
//
//  The MobileRequest event must carry the trace.id and guid that went out on the wire in the
//  traceparent header, or the backend trace it started can't be found from the event.
//

#import <XCTest/XCTest.h>
#import <OCMock/OCMock.h>
#import "NRMAURLSessionOverride.h"
#import "NewRelicAgentInternal.h"
#import "NRMAAppToken.h"
#import "NRMAHarvestController.h"
#import "NRTestConstants.h"
#import "NRMAFlags.h"

// Answers every request with an empty 200 and records the headers the request was sent with:
// the headers CFNetwork would have put on the wire.
@interface NRMAWireHeaderRecordingProtocol : NSURLProtocol
+ (NSDictionary<NSString*, NSString*>*) headersForPath:(NSString*)path;
+ (void) reset;
@end

static NSMutableDictionary<NSString*, NSDictionary<NSString*, NSString*>*>* __wireHeaders;

@implementation NRMAWireHeaderRecordingProtocol

+ (void) reset {
    @synchronized (self) {
        __wireHeaders = [NSMutableDictionary new];
    }
}

+ (NSDictionary<NSString*, NSString*>*) headersForPath:(NSString*)path {
    @synchronized (self) {
        return __wireHeaders[path];
    }
}

+ (BOOL) canInitWithRequest:(NSURLRequest*)request {
    return [request.URL.host isEqualToString:@"dt-wire-match.test"];
}

+ (NSURLRequest*) canonicalRequestForRequest:(NSURLRequest*)request {
    return request;
}

- (void) startLoading {
    @synchronized ([NRMAWireHeaderRecordingProtocol class]) {
        __wireHeaders[self.request.URL.path] = self.request.allHTTPHeaderFields ?: @{};
    }

    NSHTTPURLResponse* response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
                                                              statusCode:200
                                                             HTTPVersion:@"HTTP/1.1"
                                                            headerFields:@{@"Content-Type": @"application/json"}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:[@"{}" dataUsingEncoding:NSUTF8StringEncoding]];
    [self.client URLProtocolDidFinishLoading:self];
}

- (void) stopLoading {
}

@end

// Implemented in NRMAAsyncURLSessionHelper.swift.
@protocol NRMAAsyncURLSessionHelper
+ (void) dataForRequest:(NSURLRequest*)request session:(NSURLSession*)session completion:(void (^)(void))completion;
+ (void) uploadForRequest:(NSURLRequest*)request body:(NSData*)body session:(NSURLSession*)session completion:(void (^)(void))completion;
@end

@interface NRMADistributedTraceWireMatchTests : XCTestCase <NSURLSessionDataDelegate>
@property(strong) id mockNewRelicInternals;
@property(strong) NewRelicAgentInternal* agent;
@property(strong) NSURLSession* delegateSession;
@property(strong) NSURLSession* plainSession;
@property(strong) NSMutableSet<NSString*>* finishedPaths;
@end

@implementation NRMADistributedTraceWireMatchTests

- (void) setUp {
    [super setUp];
    [NRMAFlags enableFeatures:NRFeatureFlag_NetworkRequestEvents | NRFeatureFlag_DistributedTracing];
    [NRMAFlags disableFeatures:NRFeatureFlag_NewEventSystem | NRFeatureFlag_SwiftAsyncURLSessionSupport];

    [NRMAWireHeaderRecordingProtocol reset];
    [NSURLProtocol registerClass:[NRMAWireHeaderRecordingProtocol class]];

    self.mockNewRelicInternals = [OCMockObject mockForClass:[NewRelicAgentInternal class]];
    self.agent = [[NewRelicAgentInternal alloc] init];
    [[[[self.mockNewRelicInternals stub] classMethod] andReturn:self.agent] sharedInstance];

    NRMAAgentConfiguration* config = [[NRMAAgentConfiguration alloc] initWithAppToken:[[NRMAAppToken alloc] initWithApplicationToken:kNRMA_ENABLED_STAGING_APP_TOKEN]
                                                                     collectorAddress:KNRMA_TEST_COLLECTOR_HOST
                                                                         crashAddress:nil];
    [NRMAHarvestController initialize:config];
    NRMAHarvesterConfiguration* harvesterConfig = [NRMAHarvesterConfiguration defaultHarvesterConfiguration];
    [harvesterConfig setTrusted_account_key:@"777"];
    harvesterConfig.account_id = 1234567;
    harvesterConfig.application_id = 1234567;
    [[[NRMAHarvestController harvestController] harvester] configureHarvester:harvesterConfig];

    self.finishedPaths = [NSMutableSet new];
}

- (void) tearDown {
    [self.delegateSession invalidateAndCancel];
    [self.plainSession invalidateAndCancel];
    [NRMAURLSessionOverride deinstrument];
    [NSURLProtocol unregisterClass:[NRMAWireHeaderRecordingProtocol class]];
    [self.mockNewRelicInternals stopMocking];
    [NRMAFlags disableFeatures:NRFeatureFlag_NewEventSystem | NRFeatureFlag_SwiftAsyncURLSessionSupport];
    [super tearDown];
}

// Instrumentation is installed after the flags for the test are set, since -beginInstrumentation
// reads NRFeatureFlag_SwiftAsyncURLSessionSupport.
- (void) instrumentWithNewEventSystem:(BOOL)newEventSystem swiftAsync:(BOOL)swiftAsync {
    if (newEventSystem) { [NRMAFlags enableFeatures:NRFeatureFlag_NewEventSystem]; }
    if (swiftAsync) { [NRMAFlags enableFeatures:NRFeatureFlag_SwiftAsyncURLSessionSupport]; }

    self.agent.analyticsController = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0.0];
    [NRMAURLSessionOverride beginInstrumentation];

    NSURLSessionConfiguration* configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.protocolClasses = @[[NRMAWireHeaderRecordingProtocol class]];
    self.delegateSession = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:nil];
    self.plainSession = [NSURLSession sessionWithConfiguration:configuration];
}

- (void) URLSession:(NSURLSession*)session task:(NSURLSessionTask*)task didCompleteWithError:(NSError*)error {
    @synchronized (self.finishedPaths) {
        [self.finishedPaths addObject:task.originalRequest.URL.path];
    }
}

- (NSURL*) urlForPath:(NSString*)path {
    return [NSURL URLWithString:[@"http://dt-wire-match.test" stringByAppendingString:path]];
}

- (NSMutableURLRequest*) postRequestForPath:(NSString*)path {
    NSMutableURLRequest* request = [NSMutableURLRequest requestWithURL:[self urlForPath:path]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    return request;
}

- (NSDictionary*) requestEventForPath:(NSString*)path {
    NSDate* timeout = [NSDate dateWithTimeIntervalSinceNow:10];
    while ([timeout timeIntervalSinceNow] > 0) {
        NSString* json = [self.agent.analyticsController analyticsJSONString];
        NSArray* events = json ? [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
        for (NSDictionary* event in events) {
            if ([event[@"eventType"] isEqualToString:@"MobileRequest"] &&
                [event[@"requestPath"] isEqualToString:path]) {
                return event;
            }
        }
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    return nil;
}

- (void) assertEventForPath:(NSString*)path matchesWireIn:(NSString*)scenario {
    NSDictionary* event = [self requestEventForPath:path];
    NSDictionary* wire = [NRMAWireHeaderRecordingProtocol headersForPath:path];
    NSArray<NSString*>* traceParent = [wire[@"traceparent"] componentsSeparatedByString:@"-"];

    NSLog(@"NRDTWIRE %@ | wire traceparent=%@ | event trace.id=%@ guid=%@ id=%@",
          scenario, wire[@"traceparent"], event[@"trace.id"], event[@"guid"], event[@"id"]);

    XCTAssertNotNil(event, @"%@: no MobileRequest event", scenario);
    XCTAssertEqual(traceParent.count, 4, @"%@: no traceparent on the wire", scenario);
    if (traceParent.count != 4 || event == nil) { return; }

    XCTAssertEqualObjects(event[@"trace.id"], traceParent[1], @"%@: event trace.id differs from the wire", scenario);
    XCTAssertEqualObjects(event[@"guid"], traceParent[2], @"%@: event guid differs from the wire", scenario);
}

- (void) waitForPath:(NSString*)path {
    NSDate* timeout = [NSDate dateWithTimeIntervalSinceNow:10];
    while ([timeout timeIntervalSinceNow] > 0) {
        @synchronized (self.finishedPaths) {
            if ([self.finishedPaths containsObject:path]) { return; }
        }
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
}

- (void) runSwiftAsyncScenariosNamed:(NSString*)prefix {
    Class<NRMAAsyncURLSessionHelper> helper = (Class<NRMAAsyncURLSessionHelper>)NSClassFromString(@"NRMAAsyncURLSessionHelper");
    XCTAssertNotNil(helper);
    NSString* path;
    XCTestExpectation* done;

    // URLSession.data(for:)
    path = [NSString stringWithFormat:@"/%@/swift-async-data", prefix];
    done = [self expectationWithDescription:path];
    [helper dataForRequest:[self postRequestForPath:path] session:self.plainSession completion:^{ [done fulfill]; }];
    [self waitForExpectations:@[done] timeout:10];
    [self assertEventForPath:path matchesWireIn:path];

    // URLSession.upload(for:from:)
    path = [NSString stringWithFormat:@"/%@/swift-async-upload", prefix];
    done = [self expectationWithDescription:path];
    [helper uploadForRequest:[self postRequestForPath:path]
                        body:[@"{\"a\":1}" dataUsingEncoding:NSUTF8StringEncoding]
                     session:self.plainSession
                  completion:^{ [done fulfill]; }];
    [self waitForExpectations:@[done] timeout:10];
    [self assertEventForPath:path matchesWireIn:path];
}

- (void) runAllScenariosNamed:(NSString*)prefix {
    NSString* path;
    XCTestExpectation* done;

    // dataTaskWithRequest: on a delegate session (the Alamofire pattern).
    path = [NSString stringWithFormat:@"/%@/data-delegate", prefix];
    [[self.delegateSession dataTaskWithRequest:[self postRequestForPath:path]] resume];
    [self waitForPath:path];
    [self assertEventForPath:path matchesWireIn:path];

    // dataTaskWithRequest:completionHandler:
    path = [NSString stringWithFormat:@"/%@/data-completion", prefix];
    done = [self expectationWithDescription:path];
    [[self.plainSession dataTaskWithRequest:[self postRequestForPath:path]
                          completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) { [done fulfill]; }] resume];
    [self waitForExpectations:@[done] timeout:10];
    [self assertEventForPath:path matchesWireIn:path];

    // dataTaskWithURL:completionHandler:
    path = [NSString stringWithFormat:@"/%@/url-completion", prefix];
    done = [self expectationWithDescription:path];
    [[self.plainSession dataTaskWithURL:[self urlForPath:path]
                      completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) { [done fulfill]; }] resume];
    [self waitForExpectations:@[done] timeout:10];
    [self assertEventForPath:path matchesWireIn:path];

    // uploadTaskWithRequest:fromData:completionHandler:
    path = [NSString stringWithFormat:@"/%@/upload-completion", prefix];
    done = [self expectationWithDescription:path];
    [[self.plainSession uploadTaskWithRequest:[self postRequestForPath:path]
                                     fromData:[@"{\"a\":1}" dataUsingEncoding:NSUTF8StringEncoding]
                            completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) { [done fulfill]; }] resume];
    [self waitForExpectations:@[done] timeout:10];
    [self assertEventForPath:path matchesWireIn:path];

    // uploadTaskWithRequest:fromData: on a delegate session (Alamofire's upload path).
    path = [NSString stringWithFormat:@"/%@/upload-delegate", prefix];
    [[self.delegateSession uploadTaskWithRequest:[self postRequestForPath:path]
                                        fromData:[@"{\"a\":1}" dataUsingEncoding:NSUTF8StringEncoding]] resume];
    [self waitForPath:path];
    [self assertEventForPath:path matchesWireIn:path];
}

- (void) testOldEventSystem {
    [self instrumentWithNewEventSystem:NO swiftAsync:NO];
    [self runAllScenariosNamed:@"old"];
}

- (void) testOldEventSystemSwiftAsync {
    [self instrumentWithNewEventSystem:NO swiftAsync:YES];
    [self runAllScenariosNamed:@"old-async"];
    [self runSwiftAsyncScenariosNamed:@"old-async"];
}

- (void) testNewEventSystem {
    [self instrumentWithNewEventSystem:YES swiftAsync:NO];
    [self runAllScenariosNamed:@"new"];
}

- (void) testNewEventSystemSwiftAsync {
    [self instrumentWithNewEventSystem:YES swiftAsync:YES];
    [self runAllScenariosNamed:@"new-async"];
    [self runSwiftAsyncScenariosNamed:@"new-async"];
}

@end
