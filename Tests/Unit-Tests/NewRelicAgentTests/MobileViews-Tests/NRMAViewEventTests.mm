//
//  NRMAViewEventTests.mm
//  NewRelicAgent
//
//  The built-in view event in both event systems. MobileView/MobileViewTiming are reserved types:
//  the old (C++) system's AnalyticsController::newCustomEvent rejects them, so -recordCustomEvent:
//  dropped every one under the default config (NRFeatureFlag_NewEventSystem is off by default).
//
//  Copyright © 2026 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>
#import <Analytics/EventManager.hpp>
#import <Analytics/EventDeserializer.hpp>
#import <Analytics/ViewEvent.hpp>
#import <Analytics/Constants.hpp>
#import <sstream>
#import "NRMAViewEvent.h"
#import "Constants.h"

@interface NRMAViewEventTests : XCTestCase
@end

static NewRelic::AttributeValidator AcceptAllValidator() {
    return {[](const char*){return true;}, [](const char*){return true;}, [](const char*){return true;}};
}

@implementation NRMAViewEventTests

#pragma mark - New event system: NRMAViewEvent

- (NRMAViewEvent *)eventOfType:(NSString *)eventType {
    return [[NRMAViewEvent alloc] initWithEventType:eventType
                                         timestamp:1788909568307
                       sessionElapsedTimeInSeconds:5.25
                            withAttributeValidator:nil];
}

- (void)testMobileViewEventCarriesItsEventType {
    NSDictionary *json = [[self eventOfType:kNRMA_RET_mobileView] JSONObject];

    XCTAssertEqualObjects(json[kNRMA_RA_eventType], @"MobileView");
}

- (void)testViewTimingEventCarriesItsEventType {
    NSDictionary *json = [[self eventOfType:kNRMA_RET_mobileViewTiming] JSONObject];

    XCTAssertEqualObjects(json[kNRMA_RA_eventType], @"MobileViewTiming");
}

- (void)testAttributesAndTimestampsAreCarried {
    NRMAViewEvent *event = [self eventOfType:kNRMA_RET_mobileView];
    [event addAttribute:@"viewName" value:@"CheckoutView"];
    [event addAttribute:@"loadTimeMs" value:@(123.5)];

    NSDictionary *json = [event JSONObject];
    XCTAssertEqualObjects(json[@"viewName"], @"CheckoutView");
    XCTAssertEqualObjects(json[@"loadTimeMs"], @(123.5));
    XCTAssertEqualObjects(json[kNRMA_RA_timestamp], @(1788909568307));
}

// Offline storage uses NSSecureCoding; decoding fails unless NRMAViewEvent is in
// +[PersistentEventStore classList].
- (void)testSecureCodingRoundTripPreservesEventType {
    NRMAViewEvent *event = [self eventOfType:kNRMA_RET_mobileViewTiming];
    [event addAttribute:@"timingName" value:@"timeToInitialDisplay"];

    NSError *error = nil;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:event
                                        requiringSecureCoding:YES
                                                        error:&error];
    XCTAssertNil(error);
    XCTAssertNotNil(data);

    NRMAViewEvent *decoded = [NSKeyedUnarchiver unarchivedObjectOfClass:[NRMAViewEvent class]
                                                              fromData:data
                                                                 error:&error];
    XCTAssertNil(error);
    XCTAssertEqualObjects(decoded.eventType, @"MobileViewTiming");
    XCTAssertEqualObjects([decoded JSONObject][@"timingName"], @"timeToInitialDisplay");
}

#pragma mark - Old event system: C++ ViewEvent

- (void)testCppViewEventGeneratesItsEventType {
    NewRelic::AttributeValidator validator = AcceptAllValidator();
    auto event = NewRelic::EventManager::newViewEvent(__kNRMA_RET_mobileView,
                                                     1788909568307,
                                                     5.25,
                                                     validator);
    XCTAssertTrue(event != nullptr);

    auto json = event->generateJSONObject();
    std::stringstream rendered;
    rendered << *json;
    std::string out = rendered.str();

    XCTAssertTrue(out.find("\"MobileView\"") != std::string::npos, "event type must be on the wire");
}

// Without a deserializer branch MobileView falls through to deserializeCustomEvent and returns a CustomEvent.
- (void)testCppViewEventSurvivesSerializationRoundTrip {
    NewRelic::AttributeValidator validator = AcceptAllValidator();

    for (const char *eventType : {__kNRMA_RET_mobileView, __kNRMA_RET_mobileViewTiming}) {
        auto event = NewRelic::EventManager::newViewEvent(eventType,
                                                         1788909568307,
                                                         5.25,
                                                         validator);
        event->addAttribute("viewName", "CheckoutView");

        std::stringstream serialized;
        serialized << *event;

        auto restored = NewRelic::EventDeserializer::deserialize(serialized);
        XCTAssertTrue(restored != nullptr);
        XCTAssertEqual(restored->getEventType(), std::string(eventType));

        std::stringstream rendered;
        rendered << *(restored->generateJSONObject());
        std::string out = rendered.str();

        XCTAssertTrue(out.find("CheckoutView") != std::string::npos,
                      "attributes must survive the round trip");
    }
}

@end
