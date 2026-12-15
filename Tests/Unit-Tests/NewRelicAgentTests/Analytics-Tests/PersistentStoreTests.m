//
//  PersistentStoreTests.m
//  Agent_Tests
//
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>

#import "PersistentEventStore.h"

@interface PersistentStoreTests : XCTestCase
@end

@implementation PersistentStoreTests {
    NSString *_path;
}

- (void)setUp {
    [super setUp];
    _path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"PersistentStoreTests-%@", [NSUUID UUID].UUIDString]];
}

- (void)tearDown {
    [[NSFileManager defaultManager] removeItemAtPath:_path error:nil];
    [super tearDown];
}

- (void)testReadsALegacyArchive {
    NSDictionary *attributes = @{@"name": @"value", @"count": @5};
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:attributes requiringSecureCoding:YES error:nil];
    XCTAssertTrue([data writeToFile:_path atomically:YES]);

    XCTAssertEqualObjects([PersistentEventStore getLastSessionEventsFromFilename:_path], attributes);
}

- (void)testMissingFileReturnsEmptyDictionary {
    XCTAssertEqualObjects([PersistentEventStore getLastSessionEventsFromFilename:_path], @{});
}

- (void)testCorruptFileReturnsEmptyDictionary {
    XCTAssertTrue([[@"not an archive" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:_path atomically:YES]);

    XCTAssertEqualObjects([PersistentEventStore getLastSessionEventsFromFilename:_path], @{});
}

@end
