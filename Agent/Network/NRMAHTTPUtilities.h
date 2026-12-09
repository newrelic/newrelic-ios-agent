//
//  NRMANetworkUtilites.h
//  NewRelicAgent
//
//  Created by Bryce Buchanan on 8/28/14.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "NRMANetworkRequestData.h"
#import "NRMAPayload.h"

#define W3C_DISTRIBUTED_TRACING_STATE_HEADER_KEY               @"tracestate"
#define W3C_DISTRIBUTED_TRACING_PARENT_HEADER_KEY              @"traceparent"

#define kNRMA_ASSOCIATED_PAYLOAD_KEY @"__nrma_associated_payload"

NS_ASSUME_NONNULL_BEGIN
@interface NRMAHTTPUtilities : NSObject
+ (NSMutableURLRequest*) addCrossProcessIdentifier:(NSURLRequest*)request;
+ (NSMutableURLRequest*) makeMutable:(NSURLRequest*)request;
+ (NSMutableURLRequest*) addConnectivityHeaderAndPayload:(NSURLRequest*)request;

+ (NRMAPayload *) generateNRMAPayload;
+ (NSDictionary<NSString*, NSString*> *) generateConnectivityHeadersWithNRMAPayload:(NRMAPayload*)payload;

// The distributed-trace identity of a payload, keyed by the event attribute names the agent
// records it under (id / guid / trace.id). This is the representation a caller should hand back
// through a notice* API's traceHeaders: parameter: it needs no parsing, unlike the W3C headers.
// Mirrors the Android agent's TraceContext -asTraceAttributes.
+ (NSDictionary<NSString*, NSString*> *) traceAttributesWithNRMAPayload:(NRMAPayload*)payload;
+ (void) attachNRMAPayload:(NRMAPayload*)payload to:(id)object;
+ (NRMAPayload* _Nullable) retrieveNRMAPayload:(id)object;
+ (NRMAPayload*) addConnectivityHeaderNRMAPayload:(NSMutableURLRequest*)request;

+ (NSArray*) trackedHeaderFields;
+ (void) addHTTPHeaderTrackingFor:(NSArray *)headers;
+ (void) addTrackedHeaders:(NSDictionary *)headers to:(NRMANetworkRequestData*)requestData;
@end
NS_ASSUME_NONNULL_END
