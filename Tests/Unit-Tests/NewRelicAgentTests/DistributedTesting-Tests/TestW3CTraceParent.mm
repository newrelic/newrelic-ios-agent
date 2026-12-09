//
//  TestW3CTraceParent.m
//  Agent_Tests
//
//  Created on 1/7/21.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>

#import "W3CTraceParent.h"
#import "NRMAHTTPUtilities.h"

@interface TestW3CTraceParent : XCTestCase

@end

@implementation TestW3CTraceParent

- (void)setUp {
    // Put setup code here. This method is called before the invocation of each test method in the class.
}

- (void)tearDown {
    // Put teardown code here. This method is called after the invocation of each test method in the class.
}

- (void)testHeaderStringNRMAPayload {
    NSString* accountStr = @"10816994";
    NSString* appIdStd = @"25789457";
    NSString* spanId = @"17172750e6ff8549";
    NSString* traceId = @"edd7db371b2faa5b";
    long long timestamp = 1609970157093;
    NRMAPayload* payload = [[NRMAPayload alloc] initWithTimestamp:timestamp accountID:accountStr appID:appIdStd traceID:traceId parentID:spanId trustedAccountKey:@"1"];
    payload.id = spanId;
    
    NRMATraceContext *traceContext = [[NRMATraceContext alloc] initWithNRMAPayload: payload];
    
    [traceContext setTrustedAccount:NRTraceContext];
    
    NSString *traceParent = [W3CTraceParent headerFromContext:traceContext];
    NSString *desiredHeader = @"00-edd7db371b2faa5b-17172750e6ff8549-01";
    
    // assert
    XCTAssert([traceParent isEqualToString: desiredHeader]);
}

@end
