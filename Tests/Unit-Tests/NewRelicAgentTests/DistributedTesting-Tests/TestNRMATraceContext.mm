//
//  TestNRMATraceContext.mm
//  Agent_Tests
//
//  Created on 1/7/21.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>

#include <memory>
#import "NRMATraceContext.h"

@interface TestNRMATraceContext : XCTestCase
//std::unique_ptr<NewRelic::Connectivity::Payload>&)payload;
@end

@implementation TestNRMATraceContext

- (void)setUp {
    // Put setup code here. This method is called before the invocation of each test method in the class.
}

- (void)tearDown {
    // Put teardown code here. This method is called after the invocation of each test method in the class.
}

- (void)testContextWhenNRMAPayloadProvided {
    NSString* accountStr = @"accountForTesting";
    NSString* appIdStd = @"appIdForTesting";
    NSString* spanId = @"17172750e6ff8549";
    NSString* traceId = @"spanIdForTesting";
    long long timestamp = 1609970157093;
    NRMAPayload* payload = [[NRMAPayload alloc] initWithTimestamp:timestamp accountID:accountStr appID:appIdStd traceID:traceId parentID:spanId trustedAccountKey:@"1"];

    NRMATraceContext *traceContext = [[NRMATraceContext alloc] initWithNRMAPayload: payload];
    
    XCTAssert([accountStr isEqualToString: traceContext.accountId]);
    XCTAssert([appIdStd isEqualToString: traceContext.appId]);
    XCTAssert([traceId isEqualToString: traceContext.traceId]);
    XCTAssert([payload.id isEqualToString: traceContext.spanId]);

    XCTAssertEqual(timestamp, traceContext.timestamp);
}

- (void)testContextWhenNoPayload {
    // arrange
    // act
    NRMATraceContext *traceContext = [[NRMATraceContext alloc] init];
    
    // assert
    XCTAssert([traceContext.accountId isEqualToString: @""]);
    XCTAssert([traceContext.appId isEqualToString: @""]);
    XCTAssert([traceContext.traceId isEqualToString: @"00000000000000000000000000000000"]);
    XCTAssert([traceContext.spanId isEqualToString: @"0000000000000000"]);
    XCTAssertEqual(traceContext.timestamp, 0);
    XCTAssertEqual(traceContext.trustedAccount, NRTraceContext);
}
@end
