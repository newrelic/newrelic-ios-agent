//
//  NRMAWKFakeNavigationAction.h
//  Agent
//
//  Created by Mike Bruin on 3/20/23.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <WebKit/WebKit.h>

#pragma mark NRMAWKFakeFrameInfo

// Stands in for WKFrameInfo, which can't be constructed outside WebKit.
@interface NRMAWKFakeFrameInfo : NSObject
@property(getter=isMainFrame) BOOL mainFrame;
@end

#pragma mark NRMAWKFakeNavigationAction

// Answers -request and -targetFrame like a WKNavigationAction, so the agent's
// decidePolicyForNavigationAction: URL capture accepts it. Targets the main frame by default.
@interface NRMAWKFakeNavigationAction : NSObject
@property(strong) NSURLRequest* urlRequest;
@property(strong) NRMAWKFakeFrameInfo* targetFrame;
@property WKNavigationActionPolicy receivedPolicy;

- (NSURLRequest*)request;

- (instancetype)initWith:(NSURLRequest*) request;
- (void)decisionHandler:(WKNavigationActionPolicy) policy;
@end

#pragma mark NRMAWKFakeNavigationResponse

@interface NRMAWKFakeNavigationResponse : NSObject
@property(strong) NSURLRequest* urlRequest;
@property WKNavigationResponsePolicy receivedPolicy;

- (instancetype)initWith:(NSURLRequest*) request;
- (void) decisionHandler:(WKNavigationResponsePolicy) policy;
@end


#pragma mark NRMAWKFakeURLAuthenticationChallenge

@interface NRMAWKFakeURLAuthenticationChallenge : NSObject
@property(strong) NSURLRequest* urlRequest;
@property(strong) NSURLCredential* credential;
@property NSURLSessionAuthChallengeDisposition authenticationChallengeDisposition;

- (instancetype)initWith:(NSURLRequest*) request;
- (void) completionHandler:(NSURLSessionAuthChallengeDisposition)disposition withCredential: (NSURLCredential*)credential;
@end
