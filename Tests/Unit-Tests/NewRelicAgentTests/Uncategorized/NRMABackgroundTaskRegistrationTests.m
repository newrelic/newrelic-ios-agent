//
//  NRMABackgroundTaskRegistrationTests.m
//  NewRelicAgent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>
#import <BackgroundTasks/BackgroundTasks.h>
#import "OCMock/OCMock.h"
#import "NewRelicAgentInternal.h"
#import "NRMASupportMetricHelper.h"

// Regression test: registering a BGTaskScheduler launch handler after the app finished launching
// (e.g. Flutter starting the agent from Dart) throws NSInternalInconsistencyException. The agent
// must swallow it rather than crash the host app.
@interface NRMABackgroundTaskRegistrationTests : XCTestCase
@end

@implementation NRMABackgroundTaskRegistrationTests

- (void) testRegistrationFailureDoesNotThrow {
    id scheduler = [OCMockObject partialMockForObject:[BGTaskScheduler sharedScheduler]];
    [[[scheduler stub] andThrow:[NSException exceptionWithName:NSInternalInconsistencyException
                                                        reason:@"All launch handlers must be registered before application finishes launching"
                                                      userInfo:nil]]
     registerForTaskWithIdentifier:OCMOCK_ANY usingQueue:OCMOCK_ANY launchHandler:OCMOCK_ANY];

    id helper = [OCMockObject mockForClass:[NRMASupportMetricHelper class]];
    [[helper expect] enqueueBackgroundTaskRegistrationFailedMetric];

    NewRelicAgentInternal *agent = [NewRelicAgentInternal alloc];
    __block BOOL registered = YES;
    XCTAssertNoThrow(registered = [agent registerBackgroundTaskHandler]);
    XCTAssertFalse(registered);
    XCTAssertFalse(agent.backgroundTaskRegistered);
    XCTAssertNoThrow([helper verify]);

    [helper stopMocking];
    [scheduler stopMocking];
}

- (void) testRegistrationSuccessReturnsYes {
    id scheduler = [OCMockObject partialMockForObject:[BGTaskScheduler sharedScheduler]];
    [[[scheduler stub] andReturnValue:@YES]
     registerForTaskWithIdentifier:OCMOCK_ANY usingQueue:OCMOCK_ANY launchHandler:OCMOCK_ANY];

    NewRelicAgentInternal *agent = [NewRelicAgentInternal alloc];
    XCTAssertTrue([agent registerBackgroundTaskHandler]);
    XCTAssertTrue(agent.backgroundTaskRegistered);

    [scheduler stopMocking];
}

- (void) testHeartbeatNotScheduledWhenRegistrationFailed {
    id scheduler = [OCMockObject partialMockForObject:[BGTaskScheduler sharedScheduler]];
    [[scheduler reject] submitTaskRequest:OCMOCK_ANY error:[OCMArg anyObjectRef]];

    NewRelicAgentInternal *agent = [NewRelicAgentInternal alloc]; // registration never succeeded
    XCTAssertNoThrow([agent scheduleHeartbeatTask]);
    XCTAssertNoThrow([scheduler verify]);

    [scheduler stopMocking];
}

- (void) testHeartbeatScheduledWhenRegistered {
    id scheduler = [OCMockObject partialMockForObject:[BGTaskScheduler sharedScheduler]];
    [[[scheduler expect] andReturnValue:@YES] submitTaskRequest:OCMOCK_ANY error:[OCMArg anyObjectRef]];

    NewRelicAgentInternal *agent = [NewRelicAgentInternal alloc];
    [agent setValue:@YES forKey:@"backgroundTaskRegistered"];
    [agent scheduleHeartbeatTask];
    XCTAssertNoThrow([scheduler verify]);

    [scheduler stopMocking];
}

@end
