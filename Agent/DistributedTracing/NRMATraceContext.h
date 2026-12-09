//
//  NRMATraceContext.h
//  Agent
//
//  Created on 12/23/20.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "NRMAPayload.h"

typedef enum trustedAccountKeys: NSUInteger {
    NRTraceContext,
    W3CTraceContext
} AccountType;

@interface NRMATraceContext : NSObject

@property (strong) NSString*   accountId;
@property (strong) NSString*   appId;
// Should match parentId
@property (strong) NSString*   spanId;
@property (strong) NSString*   traceId;
@property          long long   timestamp;
@property          AccountType trustedAccount;
@property          NSString*   trustedAccountKeyString;

// For optional/not supported fields
@property (strong) NSString*   TRACE_FIELD_UNUSED;

- (id) initWithNRMAPayload: (NRMAPayload*)payload;

- (void) setTrustedAccountKey: (AccountType) trustedAccount;

@end
