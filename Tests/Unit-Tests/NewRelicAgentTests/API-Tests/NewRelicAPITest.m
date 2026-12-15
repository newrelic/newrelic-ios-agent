//
//  NewRelicAPITest.m
//  NewRelicAgent
//
//  Created by Bryce Buchanan on 4/11/17.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>
#import "NewRelic.h"
#import <OCMock/OCMock.h>
#import "NRMAAnalytics.h"
#import "NewRelicAgentInternal.h"
#import "NRMAFlags.h"
@interface NewRelicAPITest : XCTestCase
@property(strong) NRMAAnalytics* analyticsController; //will auto-nil if released (yay)
@property(strong) id mockAgentInternal;
@end

@implementation NewRelicAPITest

- (void)setUp {
    [super setUp];
    self.analyticsController = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    self.mockAgentInternal = [OCMockObject niceMockForClass:[NewRelicAgentInternal class]];

    [[[[self.mockAgentInternal stub] classMethod] andReturn:self.mockAgentInternal] sharedInstance];

    // Resolve at call time so a test can swap self.analyticsController after setUp.
    __weak typeof(self) weakSelf = self;
    [[[self.mockAgentInternal stub] andDo:^(NSInvocation* invocation) {
        NRMAAnalytics* analytics = weakSelf.analyticsController;
        [invocation setReturnValue:&analytics];
    }] analyticsController];
    // Put setup code here. This method is called before the invocation of each test method in the class.
}

- (void)tearDown {
    [self.mockAgentInternal stopMocking];
    // Put teardown code here. This method is called after the invocation of each test method in the class.
    [super tearDown];
}

- (void) testRecordCustomEventWithName {
    XCTAssertTrue([NewRelic recordCustomEvent:@"asdf"
                                   attributes:nil]);
    XCTAssertTrue([NewRelic recordCustomEvent:@"asdf"
                                         name:nil
                                   attributes:nil]);
    XCTAssertTrue([NewRelic recordCustomEvent:@"asdf"
                                         name:@"blah"
                                   attributes:@{@"name":@"unblah"}]);
}


// Records one event through the public API under the requested event system and returns the single
// serialized event, minus the keys that legitimately differ run to run.
- (NSDictionary*) eventFromPublicAPIWithNewEventSystem:(BOOL)useNewSystem {
    if (useNewSystem) {
        [NRMAFlags enableFeatures:NRFeatureFlag_NewEventSystem];
    } else {
        [NRMAFlags disableFeatures:NRFeatureFlag_NewEventSystem];
    }
    [NRMAAnalytics clearDuplicationStores];

    // The mock agent returns whatever self.analyticsController is. Recreate it so it is built
    // for the event system selected above.
    self.analyticsController = [[NRMAAnalytics alloc] initWithSessionStartTimeMS:0];

    NSDictionary* attributes = @{@"stringKey": @"value", @"intKey": @42, @"boolKey": @YES};
    XCTAssertTrue([NewRelic recordCustomEvent:@"MyCustomEvent"
                                         name:@"MyName"
                                   attributes:attributes]);

    NSArray* decode = [NSJSONSerialization JSONObjectWithData:[[self.analyticsController analyticsJSONString] dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];
    XCTAssertEqual(decode.count, 1u);

    NSMutableDictionary* event = [decode.firstObject mutableCopy];
    [event removeObjectsForKeys:@[@"timestamp", @"sessionElapsedTime", @"timeSinceLoad"]];
    return event;
}

- (void) testRecordCustomEventWithNameMatchesAcrossEventSystems {
    NSDictionary* legacy = [self eventFromPublicAPIWithNewEventSystem:NO];
    NSDictionary* modern = [self eventFromPublicAPIWithNewEventSystem:YES];

    XCTAssertEqualObjects(modern[@"eventType"], @"MyCustomEvent");
    XCTAssertEqualObjects(modern[@"name"], @"MyName");
    XCTAssertNil(modern[@"category"]);
    XCTAssertEqualObjects(modern, legacy);

    [NRMAFlags enableFeatures:NRFeatureFlag_NewEventSystem];
}


@end
