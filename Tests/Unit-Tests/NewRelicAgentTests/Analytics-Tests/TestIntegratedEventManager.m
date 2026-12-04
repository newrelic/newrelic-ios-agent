//
//  TestIntegratedEventManager.m
//  Agent_Tests
//
//  Created by Steve Malsam on 6/8/23.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>

#import "NRMAEventManager.h"

#import "NRMACustomEvent.h"
#import "NRMAInteractionEvent.h"
#import "NRMASessionEvent.h"
#import "NRMAUserActionEvent.h"
#import "NRMARequestEvent.h"
#import "NRMANetworkErrorEvent.h"
#import "NRMAPayload.h"
#import "Constants.h"
#import "BlockAttributeValidator.h"
#import "NRMAFlags.h"
#import "NewRelicAgentInternal.h"
#import <NewRelic/NewRelic-Swift.h>

@interface TestIntegratedEventManager : XCTestCase {
    NRMAEventManager *sut;
    BlockAttributeValidator *agreeableAttributeValidator;
}
@end

@interface DropAllEventManager : NRMAEventManager
@end
@implementation DropAllEventManager
- (NSUInteger)getEvictionIndex {
    return 9999; // always out of bounds -> forces the "drop incoming event" path
}
@end

// Adds `lateEvent` from another thread the first time the buffer is cleared, as a network
// request finishing mid-harvest would. Any later clear first waits for that insert to land, so a
// drain that clears again after releasing the events lock deterministically wipes it.
@interface ConcurrentInsertEventManager : NRMAEventManager
@property (nonatomic, strong) id<NRMAAnalyticEventProtocol> lateEvent;
- (BOOL)waitForLateEvent;
@end
@implementation ConcurrentInsertEventManager {
    dispatch_group_t _lateInsert;
}
- (void)empty {
    if (self.lateEvent) {
        id<NRMAAnalyticEventProtocol> event = self.lateEvent;
        self.lateEvent = nil;
        _lateInsert = dispatch_group_create();
        dispatch_group_async(_lateInsert, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [self addEvent:event];
        });
    } else if (_lateInsert) {
        [self waitForLateEvent];
    }
    [super empty];
}
- (BOOL)waitForLateEvent {
    return dispatch_group_wait(_lateInsert, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0;
}
@end

@implementation TestIntegratedEventManager

- (void)setUp {

    [NRMAFlags enableFeatures:NRFeatureFlag_NewEventSystem];

    // Recovery applies the session's saved realAgentId to its events and holds them back
    // while it's unknown, so give the session events are recorded under a connected one.
    [[NRSessionStore shared] writeSessionManifestWithSessionId:[[NewRelicAgentInternal sharedInstance] currentSessionId] ?: @""
                                                   realAgentId:1234
                                                sessionStartMs:0];

    // Put setup code here. This method is called before the invocation of each test method in the class.
    sut = [[NRMAEventManager alloc] init];

    if(agreeableAttributeValidator == nil) {
        agreeableAttributeValidator = [[BlockAttributeValidator alloc] initWithNameValidator:^BOOL(NSString *name) {
            return YES;
        } valueValidator:^BOOL(id value) {
            return YES;
        } andEventTypeValidator:^BOOL(NSString *eventType) {
            return YES;
        }];
    }
}

- (void)tearDown {
    // Put teardown code here. This method is called after the invocation of each test method in the class.
    [NRMAFlags disableFeatures:NRFeatureFlag_NewEventSystem];
    [[NRSessionStore shared] resetLiveStateForTesting];
    [[NRSessionStore shared] deleteAllManifestsForTesting];
}

- (void)testRetrieveEventJSON {
    // Given
    NSTimeInterval timestamp = 10;
    unsigned long long elapsedTime = 50;
//    NRMAAnalyticEvent *testEvent = [[NRMAAnalyticEvent alloc] initWithTimestamp:timestamp
    NRMACustomEvent *testEvent = [[NRMACustomEvent alloc] initWithEventType:@"CustomEvent"
                                                                  timestamp:timestamp
                                                sessionElapsedTimeInSeconds:elapsedTime
                                                     withAttributeValidator:agreeableAttributeValidator];
    NSError *error = nil;
    
    // When
    [sut addEvent:testEvent];
    NSString *eventJSONString = [sut getEventJSONStringWithError:&error clearEvents:true];
    
    // Then
    XCTAssertNotNil(eventJSONString, "Event JSON String not properly created");
    
    NSArray *decode = [NSJSONSerialization JSONObjectWithData:[eventJSONString dataUsingEncoding:NSUTF8StringEncoding]
                                                    options:0
                                                      error:nil];
    XCTAssertNotNil(decode[0][@"timestamp"]);
    double retrievedTimestamp = [decode[0][@"timestamp"] doubleValue];
    XCTAssertEqual(retrievedTimestamp, timestamp);
    XCTAssertNotNil(decode[0][@"timeSinceLoad"]);
    unsigned long long retrievedElapsedTime = [decode[0][@"timeSinceLoad"] unsignedLongLongValue];
    XCTAssertEqual(retrievedElapsedTime, elapsedTime);
}

- (void)testMaxBufferSize {
    // Given
    [sut setMaxEventBufferSize:1];
    NRMACustomEvent *customEventOne = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                                       timestamp:3
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    
    NRMACustomEvent *customEevntTwo = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 2"
                                                                       timestamp:5
                                                     sessionElapsedTimeInSeconds:15
                                                          withAttributeValidator:agreeableAttributeValidator];
    
    // When
    [sut addEvent:customEventOne];
    [sut addEvent:customEevntTwo];
    
    // Then
    NSError *error = nil;
    NSString *eventJSONString = [sut getEventJSONStringWithError:&error clearEvents:true];
    NSArray *decode = [NSJSONSerialization JSONObjectWithData:[eventJSONString dataUsingEncoding:NSUTF8StringEncoding]
                                                    options:0
                                                      error:nil];
    XCTAssertEqual(decode.count, 1);
}

- (void)testZeroMaxBufferSize {
    [sut setMaxEventBufferSize:0];
    NRMACustomEvent *customEventOne = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                                       timestamp:3
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    
    [sut addEvent:customEventOne];
    
    NSError *error = nil;
    NSString *eventJSONString = [sut getEventJSONStringWithError:&error clearEvents:true];
    NSArray *decode = [NSJSONSerialization JSONObjectWithData:[eventJSONString dataUsingEncoding:NSUTF8StringEncoding]
                                                    options:0
                                                      error:nil];
    XCTAssertEqual(decode.count, 0);
}

- (void)testNotAgedOutEvents {
    // Given
    [sut setMaxEventBufferTimeInSeconds:NSUIntegerMax];
    NRMACustomEvent *customEventOne = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                                       timestamp:3
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    // When
    [sut addEvent:customEventOne];
    
    // Then
    XCTAssertFalse([sut didReachMaxQueueTime:[[NSDate now] timeIntervalSince1970]]);
}

- (void)testAgedOutEvents {
    // Given
    [sut setMaxEventBufferTimeInSeconds:1];
    NRMACustomEvent *customEventOne = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                                       timestamp:3
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    // When
    [sut addEvent:customEventOne];
    
    // Then
    XCTAssertTrue([sut didReachMaxQueueTime:[[NSDate now] timeIntervalSince1970]]);
}

- (void)testEmptyEvents {
    // Given
    NRMACustomEvent *customEventOne = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                                       timestamp:3
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    
    NRMACustomEvent *customEventTwo = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 2"
                                                                       timestamp:3
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    
    NRMACustomEvent *customEventThree = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 3"
                                                                       timestamp:3
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    
    [sut addEvent:customEventOne];
    [sut addEvent:customEventTwo];
    [sut addEvent:customEventThree];

    NSError *error = nil;
    NSString *eventJSONString = [sut getEventJSONStringWithError:&error clearEvents:true];
    NSArray *decode = [NSJSONSerialization JSONObjectWithData:[eventJSONString dataUsingEncoding:NSUTF8StringEncoding]
                                                    options:0
                                                      error:nil];
    
    XCTAssertEqual(decode.count, 3);
    
    
    [sut empty];
    
    NSString *emptyJSONString = [sut getEventJSONStringWithError:&error clearEvents:true];
    NSArray *emptyDecode = [NSJSONSerialization JSONObjectWithData:[emptyJSONString dataUsingEncoding:NSUTF8StringEncoding]
                                                    options:0
                                                      error:nil];
    XCTAssertEqual(emptyDecode.count, 0);
}

- (void)testEmptyEventsDoesNotResetOldestEventTime {
    // Given
    NRMACustomEvent *customEventOne = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                                       timestamp:1000
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];

    NRMACustomEvent *customEventTwo = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 2"
                                                                       timestamp:1000
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];

    NRMACustomEvent *customEventThree = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 3"
                                                                       timestamp:1000
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    [sut setMaxEventBufferTimeInSeconds:1];

    [sut addEvent:customEventOne];
    [sut addEvent:customEventTwo];
    [sut addEvent:customEventThree];

    XCTAssertTrue([sut didReachMaxQueueTime:2000]);

    // When - empty() is called (during normal harvest)
    [sut empty];

    // Then - timestamp should persist (matching Android behavior)
    XCTAssertTrue([sut didReachMaxQueueTime:2000]);
}

- (void)testResetTimestampResetsOldestEventTime {
    // Given
    NRMACustomEvent *customEventOne = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                                       timestamp:1000
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];

    NRMACustomEvent *customEventTwo = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 2"
                                                                       timestamp:1000
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];

    NRMACustomEvent *customEventThree = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 3"
                                                                       timestamp:1000
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    [sut setMaxEventBufferTimeInSeconds:1];

    [sut addEvent:customEventOne];
    [sut addEvent:customEventTwo];
    [sut addEvent:customEventThree];

    XCTAssertTrue([sut didReachMaxQueueTime:2000]);

    // When - resetTimestamp() is explicitly called (during session clear)
    [sut resetTimestamp];

    // Then - timestamp should be reset
    XCTAssertFalse([sut didReachMaxQueueTime:2000]);
}

-(void)testGettingEventJSONClearsEvents {
    // Given
    NRMACustomEvent *customEventOne = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                                       timestamp:1000
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    
    NRMACustomEvent *customEventTwo = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 2"
                                                                       timestamp:1000
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    
    NRMACustomEvent *customEventThree = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 3"
                                                                       timestamp:1000
                                                     sessionElapsedTimeInSeconds:20
                                                          withAttributeValidator:agreeableAttributeValidator];
    
    [sut addEvent:customEventOne];
    [sut addEvent:customEventTwo];
    [sut addEvent:customEventThree];
    
    // When
    NSError *error = nil;
    NSString *firstJSONEvents = [sut getEventJSONStringWithError:&error clearEvents:YES];
    
    // Then
    NSString *secondJSONEvents = [sut getEventJSONStringWithError:&error clearEvents:YES];
    NSArray *decode = [NSJSONSerialization JSONObjectWithData:[secondJSONEvents dataUsingEncoding:NSUTF8StringEncoding]
                                                    options:0
                                                      error:nil];
    XCTAssertEqual(decode.count, 0);
}

- (void)testAddEventIncrementsRecordedCount {
    NRMACustomEvent *event = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                                timestamp:3
                                              sessionElapsedTimeInSeconds:20
                                                   withAttributeValidator:agreeableAttributeValidator];
    BOOL added = [sut addEvent:event];

    XCTAssertTrue(added);
    XCTAssertEqual([sut getEventsRecordedCount], 1);
    XCTAssertEqual([sut getEventsEvictedCount], 0);
}

- (void)testOverflowEvictsAndIncrementsEvictedCount {
    [sut setMaxEventBufferSize:1];
    NRMACustomEvent *first = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                               timestamp:3
                                             sessionElapsedTimeInSeconds:20
                                                  withAttributeValidator:agreeableAttributeValidator];
    NRMACustomEvent *second = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 2"
                                                                timestamp:5
                                              sessionElapsedTimeInSeconds:15
                                                   withAttributeValidator:agreeableAttributeValidator];

    XCTAssertTrue([sut addEvent:first]);
    // Deterministic: after 1 attempted insert, getEvictionIndex() == arc4random() % 1 == 0,
    // which evicts the only resident event and admits the new one.
    XCTAssertTrue([sut addEvent:second]);

    XCTAssertEqual([sut getEventsRecordedCount], 2);
    XCTAssertEqual([sut getEventsEvictedCount], 1);
}

- (void)testOutOfBoundsEvictionIndexDropsIncomingEventInstead {
    DropAllEventManager *dropSut = [[DropAllEventManager alloc] init];
    [dropSut setMaxEventBufferSize:1];
    NRMACustomEvent *first = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                               timestamp:3
                                             sessionElapsedTimeInSeconds:20
                                                  withAttributeValidator:agreeableAttributeValidator];
    NRMACustomEvent *second = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 2"
                                                                timestamp:5
                                              sessionElapsedTimeInSeconds:15
                                                   withAttributeValidator:agreeableAttributeValidator];

    XCTAssertTrue([dropSut addEvent:first]);
    XCTAssertFalse([dropSut addEvent:second], @"Second event should be dropped, not silently accepted.");

    NSError *error = nil;
    NSString *eventJSONString = [dropSut getEventJSONStringWithError:&error clearEvents:false];
    NSArray *decode = [NSJSONSerialization JSONObjectWithData:[eventJSONString dataUsingEncoding:NSUTF8StringEncoding]
                                                        options:0
                                                          error:nil];
    XCTAssertEqual(decode.count, 1, @"Only the first event should remain in the queue.");

    XCTAssertEqual([dropSut getEventsRecordedCount], 1);
    XCTAssertEqual([dropSut getEventsEvictedCount], 1);
}

// An event added while the buffer is being drained was not in the JSON just produced, so it must
// still be there for the next drain rather than cleared along with the events that were.
- (void)testEventAddedDuringDrainSurvivesForTheNextDrain {
    ConcurrentInsertEventManager *drainSut = [[ConcurrentInsertEventManager alloc] init];
    [drainSut addEvent:[[NRMACustomEvent alloc] initWithEventType:@"Custom Event 1"
                                                        timestamp:3
                                      sessionElapsedTimeInSeconds:20
                                           withAttributeValidator:agreeableAttributeValidator]];
    drainSut.lateEvent = [[NRMACustomEvent alloc] initWithEventType:@"Custom Event 2"
                                                          timestamp:5
                                        sessionElapsedTimeInSeconds:15
                                             withAttributeValidator:agreeableAttributeValidator];

    NSError *error = nil;
    NSArray *firstDrain = [NSJSONSerialization JSONObjectWithData:[[drainSut getEventJSONStringWithError:&error clearEvents:YES] dataUsingEncoding:NSUTF8StringEncoding]
                                                          options:0
                                                            error:nil];
    XCTAssertEqual(firstDrain.count, 1);
    XCTAssertEqualObjects(firstDrain.firstObject[@"eventType"], @"Custom Event 1");
    XCTAssertTrue([drainSut waitForLateEvent], @"the concurrent insert never completed");

    NSArray *secondDrain = [NSJSONSerialization JSONObjectWithData:[[drainSut getEventJSONStringWithError:&error clearEvents:YES] dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertEqual(secondDrain.count, 1, @"the event added mid-drain was cleared without being serialized");
    XCTAssertEqualObjects(secondDrain.firstObject[@"eventType"], @"Custom Event 2");
}

// MARK: - EventPersistence wiring (NR-631296)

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
// NREventPersistenceController.shared store -- the write lands on that
// controller's own internal queue, asynchronously relative to -addEvent:.
- (void)waitForRecoveredEventType:(NSString *)eventType {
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

- (void)testAddEventWithPersistenceEnabledIsRecoverable {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAEventManager *manager = [[NRMAEventManager alloc] init];

    NRMACustomEvent *event = [[NRMACustomEvent alloc] initWithEventType:@"PersistenceWiringSentinel"
                                                                timestamp:12345
                                              sessionElapsedTimeInSeconds:1
                                                   withAttributeValidator:agreeableAttributeValidator];
    XCTAssertTrue([manager addEvent:event]);

    [self waitForRecoveredEventType:@"PersistenceWiringSentinel"];

    NSDictionary *found = nil;
    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        if ([candidate[@"eventType"] isEqualToString:@"PersistenceWiringSentinel"]) {
            found = candidate;
            break;
        }
    }
    XCTAssertNotNil(found, @"the event persisted by addEvent: must be recoverable through the controller");

    [self confirmAllStagedRecoveredEvents];
}

- (void)testAddEventDoesNotPersistWhenFlagDisabled {
    [NRMAFlags disableFeatures:NRFeatureFlag_EventPersistence];

    NRMAEventManager *manager = [[NRMAEventManager alloc] init];

    NRMACustomEvent *event = [[NRMACustomEvent alloc] initWithEventType:@"FlagOffSentinel"
                                                                timestamp:1
                                              sessionElapsedTimeInSeconds:1
                                                   withAttributeValidator:agreeableAttributeValidator];
    XCTAssertTrue([manager addEvent:event]);

    // Re-enable and add a second event as a positive control: once *it*
    // shows up in a recovery payload, the write pipeline has definitely had
    // enough time to flush, so FlagOffSentinel's continued absence is
    // meaningful rather than just "not written yet".
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];
    NRMACustomEvent *sentinel = [[NRMACustomEvent alloc] initWithEventType:@"FlushSentinel"
                                                                   timestamp:2
                                                 sessionElapsedTimeInSeconds:1
                                                      withAttributeValidator:agreeableAttributeValidator];
    XCTAssertTrue([manager addEvent:sentinel]);
    [self waitForRecoveredEventType:@"FlushSentinel"];

    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        XCTAssertNotEqualObjects(candidate[@"eventType"], @"FlagOffSentinel",
                                 @"an event added while the flag was disabled must never be persisted");
    }

    [self confirmAllStagedRecoveredEvents];
}

// Regression guard for a real bug found via manual testing: a freshly-recorded
// event's persisted copy was never deleted after it was successfully included
// in an ordinary (non-recovery) harvest, so it would be wrongly recovered and
// re-sent as a duplicate on every subsequent relaunch.
- (void)testFreshlyHarvestedEventIsNotRecoverableAfterConfirmedHarvestSuccess {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAEventManager *manager = [[NRMAEventManager alloc] init];

    NRMACustomEvent *event = [[NRMACustomEvent alloc] initWithEventType:@"FreshHarvestConfirmSentinel"
                                                                timestamp:1
                                              sessionElapsedTimeInSeconds:1
                                                   withAttributeValidator:agreeableAttributeValidator];
    XCTAssertTrue([manager addEvent:event]);
    [self waitForRecoveredEventType:@"FreshHarvestConfirmSentinel"];

    // Simulate the normal (non-recovery) harvest path: pull the event out for
    // sending (marks it pending, per the fix), then confirm the harvest succeeded.
    NSError *error = nil;
    NSString *json = [manager getEventJSONStringWithError:&error clearEvents:YES];
    XCTAssertTrue([json containsString:@"FreshHarvestConfirmSentinel"]);
    [self confirmAllStagedRecoveredEvents];

    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        XCTAssertNotEqualObjects(candidate[@"eventType"], @"FreshHarvestConfirmSentinel",
                                 @"an event already confirmed delivered via a normal harvest must never be recovered again");
    }
}

// Regression guard: an event evicted from the live buffer (buffer full) must have its
// persisted copy discarded too, or it could be resurrected by a future recovery sweep.
- (void)testEvictedEventDiscardsPersistedCopy {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAEventManager *manager = [[NRMAEventManager alloc] init];
    [manager setMaxEventBufferSize:1];

    NRMACustomEvent *first = [[NRMACustomEvent alloc] initWithEventType:@"EvictedSentinel"
                                                               timestamp:3
                                             sessionElapsedTimeInSeconds:20
                                                  withAttributeValidator:agreeableAttributeValidator];
    NRMACustomEvent *second = [[NRMACustomEvent alloc] initWithEventType:@"EvictedSentinelReplacement"
                                                                timestamp:5
                                              sessionElapsedTimeInSeconds:15
                                                   withAttributeValidator:agreeableAttributeValidator];

    XCTAssertTrue([manager addEvent:first]);
    [self waitForRecoveredEventType:@"EvictedSentinel"];

    // Deterministic eviction (see testOverflowEvictsAndIncrementsEvictedCount) -- this
    // evicts EvictedSentinel from the live buffer.
    XCTAssertTrue([manager addEvent:second]);
    [self waitForRecoveredEventType:@"EvictedSentinelReplacement"];

    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        XCTAssertNotEqualObjects(candidate[@"eventType"], @"EvictedSentinel",
                                 @"an event evicted from the live buffer must not still be in the persisted store");
    }

    [self confirmAllStagedRecoveredEvents];
}

// MARK: - Every event type survives persist+recover

// Finds the first recovered payload of `eventType`. Callers must already have
// waited for it via -waitForRecoveredEventType:.
- (NSDictionary *)recoveredEventOfType:(NSString *)eventType {
    for (NSDictionary *candidate in [self stagedRecoveredEvents]) {
        if ([candidate[@"eventType"] isEqualToString:eventType]) {
            return candidate;
        }
    }
    return nil;
}

// Asserts every base NRMAMobileEvent field (timestamp, sessionElapsedTime, eventType)
// and both custom attributes added by the caller survive persist+recover, regardless
// of concrete event type.
- (void)assertRecoveredEvent:(NSDictionary *)found
                matchesEventType:(NSString *)eventType
                       timestamp:(NSTimeInterval)timestamp
     sessionElapsedTimeInSeconds:(NSTimeInterval)sessionElapsedTimeSeconds
                  stringAttribute:(NSString *)stringAttributeValue
                  numberAttribute:(NSNumber *)numberAttributeValue {
    XCTAssertNotNil(found, @"%@ must be recoverable through the controller", eventType);
    XCTAssertEqualObjects(found[kNRMA_RA_eventType], eventType);
    XCTAssertEqualObjects(found[kNRMA_RA_timestamp], @(timestamp));
    XCTAssertEqualObjects(found[kNRMA_RA_sessionElapsedTime], @(sessionElapsedTimeSeconds));
    XCTAssertEqualObjects(found[@"stringAttribute"], stringAttributeValue);
    XCTAssertEqualObjects(found[@"numberAttribute"], numberAttributeValue);
}

// Regression guard: every concrete event type -- not just NRMACustomEvent, the only
// one every other persistence test exercises -- must survive persist+recover with
// *all* of its fields intact: the base NRMAMobileEvent fields, generic custom
// attributes, and whatever a JSONObject override adds on top for that type.
- (void)testPersistedCustomEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAEventManager *manager = [[NRMAEventManager alloc] init];
    NRMACustomEvent *event = [[NRMACustomEvent alloc] initWithEventType:@"CustomEventFieldsSentinel"
                                                                timestamp:1000
                                              sessionElapsedTimeInSeconds:20
                                                   withAttributeValidator:agreeableAttributeValidator];
    [event addAttribute:@"stringAttribute" value:@"XYZ-123"];
    [event addAttribute:@"numberAttribute" value:@42];
    XCTAssertTrue([manager addEvent:event]);

    [self waitForRecoveredEventType:@"CustomEventFieldsSentinel"];
    NSDictionary *found = [self recoveredEventOfType:@"CustomEventFieldsSentinel"];
    [self assertRecoveredEvent:found
                 matchesEventType:@"CustomEventFieldsSentinel"
                        timestamp:1000
      sessionElapsedTimeInSeconds:20
                   stringAttribute:@"XYZ-123"
                   numberAttribute:@42];

    [self confirmAllStagedRecoveredEvents];
}

- (void)testPersistedInteractionEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAEventManager *manager = [[NRMAEventManager alloc] init];
    NRMAInteractionEvent *event = [[NRMAInteractionEvent alloc] initWithTimestamp:1000
                                                       sessionElapsedTimeInSeconds:20
                                                                              name:@"InteractionEventFieldsName"
                                                                          category:@"InteractionEventFieldsCategory"
                                                            withAttributeValidator:agreeableAttributeValidator];
    event.eventType = @"InteractionEventFieldsSentinel";
    [event addAttribute:@"stringAttribute" value:@"XYZ-123"];
    [event addAttribute:@"numberAttribute" value:@42];
    XCTAssertTrue([manager addEvent:event]);

    [self waitForRecoveredEventType:@"InteractionEventFieldsSentinel"];
    NSDictionary *found = [self recoveredEventOfType:@"InteractionEventFieldsSentinel"];
    [self assertRecoveredEvent:found
                 matchesEventType:@"InteractionEventFieldsSentinel"
                        timestamp:1000
      sessionElapsedTimeInSeconds:20
                   stringAttribute:@"XYZ-123"
                   numberAttribute:@42];
    XCTAssertEqualObjects(found[kNRMA_RA_category], @"InteractionEventFieldsCategory");
    XCTAssertEqualObjects(found[kNRMA_Attrib_name], @"InteractionEventFieldsName");

    [self confirmAllStagedRecoveredEvents];
}

- (void)testPersistedSessionEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAEventManager *manager = [[NRMAEventManager alloc] init];
    NRMASessionEvent *event = [[NRMASessionEvent alloc] initWithTimestamp:1000
                                                sessionElapsedTimeInSeconds:20
                                                                    category:@"SessionEventFieldsCategory"
                                                      withAttributeValidator:agreeableAttributeValidator];
    event.eventType = @"SessionEventFieldsSentinel";
    [event addAttribute:@"stringAttribute" value:@"XYZ-123"];
    [event addAttribute:@"numberAttribute" value:@42];
    XCTAssertTrue([manager addEvent:event]);

    [self waitForRecoveredEventType:@"SessionEventFieldsSentinel"];
    NSDictionary *found = [self recoveredEventOfType:@"SessionEventFieldsSentinel"];
    [self assertRecoveredEvent:found
                 matchesEventType:@"SessionEventFieldsSentinel"
                        timestamp:1000
      sessionElapsedTimeInSeconds:20
                   stringAttribute:@"XYZ-123"
                   numberAttribute:@42];
    XCTAssertEqualObjects(found[kNRMA_RA_category], @"SessionEventFieldsCategory");

    [self confirmAllStagedRecoveredEvents];
}

- (void)testPersistedUserActionEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAEventManager *manager = [[NRMAEventManager alloc] init];
    NRMAUserActionEvent *event = [[NRMAUserActionEvent alloc] initWithTimestamp:1000
                                                      sessionElapsedTimeInSeconds:20
                                                                          category:@"UserActionEventFieldsCategory"
                                                            withAttributeValidator:agreeableAttributeValidator];
    event.eventType = @"UserActionEventFieldsSentinel";
    [event addAttribute:@"stringAttribute" value:@"XYZ-123"];
    [event addAttribute:@"numberAttribute" value:@42];
    XCTAssertTrue([manager addEvent:event]);

    [self waitForRecoveredEventType:@"UserActionEventFieldsSentinel"];
    NSDictionary *found = [self recoveredEventOfType:@"UserActionEventFieldsSentinel"];
    [self assertRecoveredEvent:found
                 matchesEventType:@"UserActionEventFieldsSentinel"
                        timestamp:1000
      sessionElapsedTimeInSeconds:20
                   stringAttribute:@"XYZ-123"
                   numberAttribute:@42];
    XCTAssertEqualObjects(found[kNRMA_RA_category], @"UserActionEventFieldsCategory");

    [self confirmAllStagedRecoveredEvents];
}

// NRMARequestEvent doesn't override -JSONObject -- its `payload` property never rides
// along, by design. This guards the base attributes/eventType it does rely on.
- (void)testPersistedRequestEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAPayload *payload = [[NRMAPayload alloc] initWithTimestamp:1
                                                          accountID:@"1"
                                                              appID:@"1"
                                                            traceID:@"trace-id"
                                                           parentID:@"parent-id"
                                                  trustedAccountKey:@"1"];
    NRMAEventManager *manager = [[NRMAEventManager alloc] init];
    NRMARequestEvent *event = [[NRMARequestEvent alloc] initWithTimestamp:1000
                                                sessionElapsedTimeInSeconds:20
                                                                    payload:payload
                                                      withAttributeValidator:agreeableAttributeValidator];
    event.eventType = @"RequestEventFieldsSentinel";
    [event addAttribute:@"stringAttribute" value:@"XYZ-123"];
    [event addAttribute:@"numberAttribute" value:@42];
    XCTAssertTrue([manager addEvent:event]);

    [self waitForRecoveredEventType:@"RequestEventFieldsSentinel"];
    NSDictionary *found = [self recoveredEventOfType:@"RequestEventFieldsSentinel"];
    [self assertRecoveredEvent:found
                 matchesEventType:@"RequestEventFieldsSentinel"
                        timestamp:1000
      sessionElapsedTimeInSeconds:20
                   stringAttribute:@"XYZ-123"
                   numberAttribute:@42];

    [self confirmAllStagedRecoveredEvents];
}

- (void)testPersistedNetworkErrorEventKeepsItsOwnFields {
    [NRMAFlags enableFeatures:NRFeatureFlag_EventPersistence];

    NRMAPayload *payload = [[NRMAPayload alloc] initWithTimestamp:1
                                                          accountID:@"1"
                                                              appID:@"1"
                                                            traceID:@"trace-id"
                                                           parentID:@"parent-id"
                                                  trustedAccountKey:@"1"];
    NRMAEventManager *manager = [[NRMAEventManager alloc] init];
    NRMANetworkErrorEvent *event = [[NRMANetworkErrorEvent alloc] initWithTimestamp:1000
                                                          sessionElapsedTimeInSeconds:20
                                                                  encodedResponseBody:@"NetworkErrorEventFieldsResponseBody"
                                                                        appDataHeader:@"NetworkErrorEventFieldsAppDataHeader"
                                                                              payload:payload
                                                                withAttributeValidator:agreeableAttributeValidator];
    event.eventType = @"NetworkErrorEventFieldsSentinel";
    [event addAttribute:@"stringAttribute" value:@"XYZ-123"];
    [event addAttribute:@"numberAttribute" value:@42];
    XCTAssertTrue([manager addEvent:event]);

    [self waitForRecoveredEventType:@"NetworkErrorEventFieldsSentinel"];
    NSDictionary *found = [self recoveredEventOfType:@"NetworkErrorEventFieldsSentinel"];
    [self assertRecoveredEvent:found
                 matchesEventType:@"NetworkErrorEventFieldsSentinel"
                        timestamp:1000
      sessionElapsedTimeInSeconds:20
                   stringAttribute:@"XYZ-123"
                   numberAttribute:@42];
    XCTAssertEqualObjects(found[kNRMA_RA_responseBody], @"NetworkErrorEventFieldsResponseBody");
    XCTAssertEqualObjects(found[kNRMA_RA_appDataHeader], @"NetworkErrorEventFieldsAppDataHeader");

    [self confirmAllStagedRecoveredEvents];
}

@end
