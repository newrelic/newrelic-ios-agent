//
//  NRMAWKNavigationDelegateBaseTest.m
//  NewRelicAgent
//
//  Created by Austin Washington on 7/26/17.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>
#import "NRMAWKWebViewNavigationDelegate.h"
#import "NRTimer.h"
#import <WebKit/WebKit.h>
#import "NRMAWKFakeNavigationAction.h"
#import "NRMATaskQueue.h"
#import "NRMeasurementConsumerHelper.h"
#import "NRMAMeasurements.h"
#import "NRMAHTTPTransactionMeasurement.h"
#import "NRMAWebViewSupportability.h"
#import "NRMANamedValueMeasurement.h"
#import "NRConstants.h"

@interface NRMATaskQueue (tests)
+ (void) clear;
+ (dispatch_queue_t) dispatchQueue;
@end

// The consumer helper appends on the NRMATaskQueue dispatch queue, and the queue's 1s
// timer can do so at any moment, so enumerating consumedMeasurements directly on the
// main thread can throw "Collection was mutated while being enumerated". Copy it there.
static NSArray* NRMAWKSnapshotMeasurements(NRMAMeasurementConsumerHelper* helper) {
    __block NSArray* measurements;
    dispatch_sync([NRMATaskQueue dispatchQueue], ^{
        measurements = [helper.consumedMeasurements copy];
    });
    return measurements;
}

// Spins the main run loop until condition() is true or timeout passes. Returns the final
// value of condition().
static BOOL NRMAWKSpinUntil(NSTimeInterval timeout, BOOL (^condition)(void)) {
    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!condition() && [NSDate.date compare:deadline] == NSOrderedAscending) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    return condition();
}

@interface NRMAWKNavigationDelegateWithDelegateFunctions : NSObject <WKNavigationDelegate>
@end

@interface NRMAWKNavigationDelegateWithOldDelegateFunction : NSObject <WKNavigationDelegate>
@end

// Implements the optional webViewWebContentProcessDidTerminate: callback. Used to
// reproduce the crash that occurs when WebKit caches respondsToSelector: == YES while
// this delegate is alive, the delegate is then deallocated (the proxy holds it weakly),
// and WebKit later fires the cached callback against the orphaned proxy.
@interface NRMAWKNavigationDelegateWithTerminateFunction : NSObject <WKNavigationDelegate>
@property(nonatomic) BOOL didTerminateCalled;
@end

@interface NRWKNavigationDelegateBase ()
- (instancetype) initWithOriginalDelegate:(NSObject<WKNavigationDelegate>* __nullable __weak)delegate;
+ (NSURL*) navigationURL:(WKNavigation*) nav;
+ (NSURL*) currentURLForWebView:(WKWebView*) webView;
+ (NRTimer*) navigationTimer:(WKNavigation*) nav;
+ (void) navigation:(WKNavigation*)nav setURL:(NSURL*)url;
+ (void) navigation:(WKNavigation*)nav setTimer:(NRTimer*)timer;
@end

// These tests call the agent's navigation-delegate proxies directly, the way WebKit would,
// and never load a page. Each WKWebView that loads launches a WebContent process, which has
// taken up to 18s to launch on a loaded CI runner, and a real load records its own HTTP
// measurement beside the one under test. Calling the proxies directly also keeps the tests
// independent of whether a WKWebView -navigationDelegate swizzle is installed in the process.
@interface NRMAWKNavigationDelegateBaseTest : XCTestCase <WKNavigationDelegate>
@property(strong) NRTimer* timer;
@property(strong) NSURL* url;
@property(strong) WKNavigation* web;
@property(strong) NRMAWKWebViewNavigationDelegate* navBase;

@property(strong) NRMAWKWebViewNavigationDelegate* navBaseWithDelegateFunction;
@property(strong) NRMAWKNavigationDelegateWithDelegateFunctions* delegateFunctions;
@property(strong) NRMAWKWebViewNavigationDelegate* navBaseWithOldDelegateFunction;
@property(strong) NRMAWKNavigationDelegateWithOldDelegateFunction* oldDelegateFunction;
@property(strong) WKNavigation* navigationItem;

@property(strong) NRMAMeasurementConsumerHelper* helper;

// Created on first use; see -webView.
@property(nonatomic, strong) WKWebView* webView;

@end

@implementation NRMAWKNavigationDelegateBaseTest

- (void)setUp {
    [super setUp];
    self.navBase = [[NRMAWKWebViewNavigationDelegate alloc] initWithOriginalDelegate:self];
    self.web = [[WKNavigation alloc] init];
    // Unique per test, so a measurement recorded late by an earlier test can't match.
    self.url = [NSURL URLWithString:[NSString stringWithFormat:@"http://localhost/%@", NSUUID.UUID.UUIDString]];
    self.timer = [[NRTimer alloc] init];

    self.delegateFunctions = [[NRMAWKNavigationDelegateWithDelegateFunctions alloc] init];
    self.navBaseWithDelegateFunction = [[NRMAWKWebViewNavigationDelegate alloc] initWithOriginalDelegate:_delegateFunctions];
    self.navigationItem = [[WKNavigation alloc]init];

    self.oldDelegateFunction = [[NRMAWKNavigationDelegateWithOldDelegateFunction alloc] init];
    self.navBaseWithOldDelegateFunction = [[NRMAWKWebViewNavigationDelegate alloc] initWithOriginalDelegate:_oldDelegateFunction];

    [NRMATaskQueue clear];

    self.helper = [[NRMAMeasurementConsumerHelper alloc] initWithType:NRMAMT_HTTPTransaction];
    [NRMAMeasurements initializeMeasurements];
    [NRMAMeasurements addMeasurementConsumer:self.helper];
}

- (void)tearDown {
    [NRMAMeasurements removeMeasurementConsumer:self.helper];
    self.helper = nil;
    [NRMAMeasurements shutdown];

    // XCTest keeps this test case instance (and so these properties) alive after the test
    // ends, so release the web view and its WebContent process now.
    self.webView = nil;

    [super tearDown];
}

// A plain WKWebView: never loaded, with no navigation delegate, so WebKit never calls into
// the proxies on its own. The agent still needs a real one, because it reads the URL
// through WKWebView's own -URL implementation.
- (WKWebView*) webView {
    if (_webView == nil) {
        _webView = [[WKWebView alloc] init];
    }
    return _webView;
}

- (id<WKNavigationDelegate>) nav:(NRMAWKWebViewNavigationDelegate*)proxy {
    return (id<WKNavigationDelegate>)proxy;
}

- (void) testNilParameterPassing {
    @autoreleasepool {
        XCTAssertNoThrow([NRWKNavigationDelegateBase navigation:nil setURL:_url], @"");
        XCTAssertNil([NRWKNavigationDelegateBase navigationURL:_web]);

        XCTAssertNoThrow([NRWKNavigationDelegateBase navigation:nil setTimer:_timer], @"");
        XCTAssertNil([NRWKNavigationDelegateBase navigationTimer:_web]);
    }
}

- (void) testImpersonation {
    @autoreleasepool {
        XCTAssertTrue([self.navBase isKindOfClass:[self class]]);
        XCTAssertTrue([self.navBase isKindOfClass:[NRWKNavigationDelegateBase class]]);
    }
}

- (void) testDecidePolicyForNavigationAction {
    NSURLRequest* url = [[NSURLRequest alloc] initWithURL:self.url];

    NRMAWKFakeNavigationAction *testAction = [[NRMAWKFakeNavigationAction alloc] initWith:url];

    [[self nav:self.navBase] webView:self.webView decidePolicyForNavigationAction:(WKNavigationAction *)testAction decisionHandler:^(WKNavigationActionPolicy policy){
        [testAction decisionHandler:policy];
    }];

    XCTAssertEqual(testAction.receivedPolicy, WKNavigationActionPolicyAllow);

    if (@available(iOS 13.0, *)) {
        [[self nav:self.navBase] webView:self.webView decidePolicyForNavigationAction:(WKNavigationAction *)testAction preferences:[[WKWebpagePreferences alloc] init] decisionHandler:^(WKNavigationActionPolicy policy, WKWebpagePreferences* preference){
            [testAction decisionHandler:policy];
        }];
        XCTAssertEqual(testAction.receivedPolicy, WKNavigationActionPolicyAllow);
    }
}

- (void) testDidReceiveAuthenticationChallenge {
    NSURLRequest* url = [[NSURLRequest alloc] initWithURL:self.url];

    NRMAWKFakeURLAuthenticationChallenge *testChallenge = [[NRMAWKFakeURLAuthenticationChallenge alloc] initWith:url];

    [[self nav:self.navBase] webView:self.webView didReceiveAuthenticationChallenge:[[NSURLAuthenticationChallenge alloc] init] completionHandler:^(NSURLSessionAuthChallengeDisposition disposition, NSURLCredential *credential){
        [testChallenge completionHandler:disposition withCredential:credential];
    }];

    XCTAssertNil(testChallenge.credential);
    XCTAssertEqual(testChallenge.authenticationChallengeDisposition, NSURLSessionAuthChallengePerformDefaultHandling);
}

- (void) testDecidePolicyForNavigationResponse {
    NSURLRequest* url = [[NSURLRequest alloc] initWithURL:self.url];

    NRMAWKFakeNavigationResponse *testResponse = [[NRMAWKFakeNavigationResponse alloc] initWith:url];

    [[self nav:self.navBase] webView:self.webView decidePolicyForNavigationResponse:(WKNavigationResponse *)testResponse decisionHandler:^(WKNavigationResponsePolicy policy){
        [testResponse decisionHandler:policy];
    }];

    XCTAssertEqual(testResponse.receivedPolicy, WKNavigationResponsePolicyAllow);
}

- (void) testDecidePolicyForNavigationActionWithDelegateFunctions {
    NSURLRequest* url = [[NSURLRequest alloc] initWithURL:self.url];

    NRMAWKFakeNavigationAction *testAction = [[NRMAWKFakeNavigationAction alloc] initWith:url];

    [[self nav:self.navBaseWithDelegateFunction] webView:self.webView decidePolicyForNavigationAction:(WKNavigationAction *)testAction decisionHandler:^(WKNavigationActionPolicy policy){
        [testAction decisionHandler:policy];
    }];

    XCTAssertEqual(testAction.receivedPolicy, WKNavigationActionPolicyAllow);

    if (@available(iOS 13.0, *)) {
        [[self nav:self.navBaseWithDelegateFunction] webView:self.webView decidePolicyForNavigationAction:(WKNavigationAction *)testAction preferences:[[WKWebpagePreferences alloc] init] decisionHandler:^(WKNavigationActionPolicy policy, WKWebpagePreferences* preference){
            [testAction decisionHandler:policy];
        }];
        XCTAssertEqual(testAction.receivedPolicy, WKNavigationActionPolicyAllow);
    }
}

- (void) testDecidePolicyForNavigationActionWithOldDelegateFunction {
    NSURLRequest* url = [[NSURLRequest alloc] initWithURL:self.url];

    NRMAWKFakeNavigationAction *testAction = [[NRMAWKFakeNavigationAction alloc] initWith:url];

    if (@available(iOS 13.0, *)) {
        [[self nav:self.navBaseWithOldDelegateFunction] webView:self.webView decidePolicyForNavigationAction:(WKNavigationAction *)testAction preferences:[[WKWebpagePreferences alloc] init] decisionHandler:^(WKNavigationActionPolicy policy, WKWebpagePreferences* preference){
            [testAction decisionHandler:policy];
        }];
        XCTAssertEqual(testAction.receivedPolicy, WKNavigationActionPolicyCancel);
    }
}

- (void) testDidReceiveAuthenticationChallengeWithDelegateFunctions {
    NSURLRequest* url = [[NSURLRequest alloc] initWithURL:self.url];

    NRMAWKFakeURLAuthenticationChallenge *testChallenge = [[NRMAWKFakeURLAuthenticationChallenge alloc] initWith:url];

    [[self nav:self.navBaseWithDelegateFunction] webView:self.webView didReceiveAuthenticationChallenge:[[NSURLAuthenticationChallenge alloc] init] completionHandler:^(NSURLSessionAuthChallengeDisposition disposition, NSURLCredential *credential){
        [testChallenge completionHandler:disposition withCredential:credential];
    }];

    XCTAssertNil(testChallenge.credential);
    XCTAssertEqual(testChallenge.authenticationChallengeDisposition, NSURLSessionAuthChallengePerformDefaultHandling);
}

- (void) testDecidePolicyForNavigationResponseWithDelegateFunctions {
    NSURLRequest* url = [[NSURLRequest alloc] initWithURL:self.url];

    NRMAWKFakeNavigationResponse *testResponse = [[NRMAWKFakeNavigationResponse alloc] initWith:url];

    [[self nav:self.navBaseWithDelegateFunction] webView:self.webView decidePolicyForNavigationResponse:(WKNavigationResponse *)testResponse decisionHandler:^(WKNavigationResponsePolicy policy){
        [testResponse decisionHandler:policy];
    }];

    XCTAssertEqual(testResponse.receivedPolicy, WKNavigationResponsePolicyAllow);
}

// Reproduces NR-414430 / the 7.7.0 crash:
// "-[NRMAWKWebViewNavigationDelegate webViewWebContentProcessDidTerminate:]: unrecognized selector".
// WebKit caches respondsToSelector: == YES while the real delegate is alive, the real
// delegate is later deallocated (the proxy holds it weakly), and WebKit fires the cached
// callback against the orphaned proxy. The proxy must absorb the message, not crash.
- (void) testWebContentProcessDidTerminateAfterRealDelegateDeallocated {
    NRMAWKWebViewNavigationDelegate* proxy;
    @autoreleasepool {
        NRMAWKNavigationDelegateWithTerminateFunction* realDelegate = [[NRMAWKNavigationDelegateWithTerminateFunction alloc] init];
        proxy = [[NRMAWKWebViewNavigationDelegate alloc] initWithOriginalDelegate:realDelegate];
        // WebKit caches this == YES at delegate-assignment time, while realDelegate is alive.
        XCTAssertTrue([proxy respondsToSelector:@selector(webViewWebContentProcessDidTerminate:)]);
        realDelegate = nil;
    }

    // The weak realDelegate has now been zeroed by the deallocation above.
    XCTAssertNil(proxy.realDelegate);

    // WebKit fires the cached callback. With the bug this throws an unrecognized-selector
    // NSInvalidArgumentException via the message-forwarding fall-through.
    id<WKNavigationDelegate> nav = (id<WKNavigationDelegate>)proxy;
    XCTAssertNoThrow([nav webViewWebContentProcessDidTerminate:self.webView]);
}

// Guards the happy path: while the real delegate is alive, an optional callback that only
// the real delegate implements must still be forwarded to it.
- (void) testWebContentProcessDidTerminateForwardsToLiveDelegate {
    NRMAWKNavigationDelegateWithTerminateFunction* realDelegate = [[NRMAWKNavigationDelegateWithTerminateFunction alloc] init];
    NRMAWKWebViewNavigationDelegate* proxy = [[NRMAWKWebViewNavigationDelegate alloc] initWithOriginalDelegate:realDelegate];

    id<WKNavigationDelegate> nav = (id<WKNavigationDelegate>)proxy;
    XCTAssertNoThrow([nav webViewWebContentProcessDidTerminate:self.webView]);
    XCTAssertTrue(realDelegate.didTerminateCalled);
}

- (void)testWebViewLoadTimeMetric {
    id<WKNavigationDelegate> nav = [self nav:self.navBaseWithDelegateFunction];
    [self startNavigationWithDelegate:nav];

    [nav webView:self.webView didFinishNavigation:self.navigationItem];

    [self assertMeasurementWithStatusCode:200 errorCode:0];
}

- (void)testWebViewLoadFailedProvisionalNavigationMetric {
    id<WKNavigationDelegate> nav = [self nav:self.navBaseWithDelegateFunction];
    [self startNavigationWithDelegate:nav];

    NSError* error = [self createNSError];
    [nav webView:self.webView didFailProvisionalNavigation:self.navigationItem withError:error];

    [self assertMeasurementWithStatusCode:0 errorCode:(int)error.code];
}

- (void)testWebViewLoadDidFailNavigationMetric {
    id<WKNavigationDelegate> nav = [self nav:self.navBaseWithDelegateFunction];
    [self startNavigationWithDelegate:nav];

    NSError* error = [self createNSError];
    [nav webView:self.webView didFailNavigation:self.navigationItem withError:error];

    [self assertMeasurementWithStatusCode:0 errorCode:(int)error.code];
}

// Plays the start of a main-frame navigation to self.url the way WebKit would: the agent
// captures the URL in decidePolicyForNavigationAction: and attaches it, with a timer, to
// the navigation in didStartProvisionalNavigation:.
- (void) startNavigationWithDelegate:(id<WKNavigationDelegate>)nav {
    NRMAWKFakeNavigationAction* action = [[NRMAWKFakeNavigationAction alloc] initWith:[NSURLRequest requestWithURL:self.url]];
    [nav webView:self.webView decidePolicyForNavigationAction:(WKNavigationAction*)action decisionHandler:^(WKNavigationActionPolicy policy) {
        [action decisionHandler:policy];
    }];
    XCTAssertEqual(action.receivedPolicy, WKNavigationActionPolicyAllow);
    XCTAssertEqualObjects([NRWKNavigationDelegateBase currentURLForWebView:self.webView], self.url,
                          @"The agent didn't capture the main-frame URL from decidePolicyForNavigationAction:");

    [nav webView:self.webView didStartProvisionalNavigation:self.navigationItem];
    XCTAssertEqualObjects([NRWKNavigationDelegateBase navigationURL:self.navigationItem], self.url);
    XCTAssertNotNil([NRWKNavigationDelegateBase navigationTimer:self.navigationItem]);
}

// The agent records the measurement asynchronously (a global-queue hop, then the
// NRMATaskQueue), which can take well over a second on a loaded CI runner, so poll for it
// rather than sleeping a fixed interval. On timeout, report what did arrive.
- (void) assertMeasurementWithStatusCode:(int)statusCode errorCode:(int)errorCode {
    NSString* url = self.url.absoluteString;
    __block NRMAHTTPTransactionMeasurement* found = nil;
    NRMAWKSpinUntil(30.0, ^BOOL{
        for (NRMAHTTPTransactionMeasurement* measurement in NRMAWKSnapshotMeasurements(self.helper)) {
            if ([measurement.url isEqualToString:url] &&
                measurement.statusCode == statusCode &&
                measurement.errorCode == errorCode) {
                found = measurement;
                return YES;
            }
        }
        return NO;
    });

    if (found == nil) {
        NSMutableArray* seen = [NSMutableArray array];
        for (NRMAHTTPTransactionMeasurement* measurement in NRMAWKSnapshotMeasurements(self.helper)) {
            [seen addObject:[NSString stringWithFormat:@"%@ status=%d error=%d",
                             measurement.url, measurement.statusCode, measurement.errorCode]];
        }
        XCTFail(@"No HTTP transaction measurement for %@ status=%d error=%d within 30s. Consumed: %@",
                url, statusCode, errorCode, seen);
    }
}

- (NSError*) createNSError {
    return [NSError errorWithDomain:@"some_domain" code:100 userInfo:@{
                                                        NSLocalizedDescriptionKey:@"Something went wrong"
                                                        }];
}
@end

@implementation NRMAWKNavigationDelegateWithDelegateFunctions
#pragma mark Delegate Functions

- (void) webView:(WKWebView*)webView didStartProvisionalNavigation:(WKNavigation*)navigation {}
- (void) webView:(WKWebView*)webView didFinishNavigation:(WKNavigation*)navigation {}
- (void) webView:(WKWebView*)webView didFailProvisionalNavigation:(WKNavigation*)navigation withError:(NSError*)error {}
- (void) webView:(WKWebView*)webView didFailNavigation:(WKNavigation*)navigation withError:(NSError*)error {}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
    decisionHandler(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction preferences:(WKWebpagePreferences *)preferences decisionHandler:(void (^)(WKNavigationActionPolicy, WKWebpagePreferences *))decisionHandler API_AVAILABLE(ios(13.0))
{
    decisionHandler(WKNavigationActionPolicyAllow, preferences);
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler
{
    decisionHandler(WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)webView didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition disposition, NSURLCredential *credential))completionHandler {
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

@end

@implementation NRMAWKNavigationDelegateWithOldDelegateFunction
#pragma mark Delegate Functions

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
    decisionHandler(WKNavigationActionPolicyCancel);
}

@end

@implementation NRMAWKNavigationDelegateWithTerminateFunction
#pragma mark Delegate Functions

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    self.didTerminateCalled = YES;
}

@end

// ---------------------------------------------------------------------------
#pragma mark - NRMAWebViewBrowserAgentDetectionTests

@interface NRMAWebViewBrowserAgentDetectionTests : XCTestCase
@property (strong) NRMAMeasurementConsumerHelper *helper;
@end

@implementation NRMAWebViewBrowserAgentDetectionTests

- (void)setUp {
    [super setUp];
    [NRMATaskQueue clear];
    self.helper = [[NRMAMeasurementConsumerHelper alloc] initWithType:NRMAMT_NamedValue];
    [NRMAMeasurements initializeMeasurements];
    [NRMAMeasurements addMeasurementConsumer:self.helper];
}

- (void)tearDown {
    [NRMAMeasurements removeMeasurementConsumer:self.helper];
    self.helper = nil;
    [NRMAMeasurements shutdown];
    [super tearDown];
}

- (BOOL)browserAgentMetricRecorded {
    for (NRMANamedValueMeasurement *m in NRMAWKSnapshotMeasurements(self.helper)) {
        if ([m.name isEqualToString:kNRMAWebViewBrowserAgentDetectedMetric]) {
            return YES;
        }
    }
    return NO;
}

// Evaluates script in webView until it returns expected or timeout passes. A page counts
// as ready only when its script can see what the test put there: -isLoading can still be
// NO right after -loadHTMLString:baseURL:, before WebKit has begun the load.
- (BOOL)waitForWebView:(WKWebView *)webView
              toReturn:(NSString *)expected
            fromScript:(NSString *)script
               timeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while ([NSDate.date compare:deadline] == NSOrderedAscending) {
        __block BOOL finished = NO;
        __block id result = nil;
        [webView evaluateJavaScript:script completionHandler:^(id value, NSError *error) {
            result = value;
            finished = YES;
        }];
        NRMAWKSpinUntil([deadline timeIntervalSinceNow], ^BOOL{ return finished; });
        if ([result isEqual:expected]) {
            return YES;
        }
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    return NO;
}

- (void)testDetectionRecordsMetricWhenBrowserAgentPresent {
    // A non-zero frame keeps the WebView from being treated as having nothing to display.
    WKWebView *webView = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    [webView loadHTMLString:@"<html><body><script>window.newrelic = {}</script></body></html>" baseURL:nil];

    // CI runners (e.g. GitHub Actions macOS) can be slow to spin up WebKit's WebContent
    // process on a cold start (launches of over 20s have been seen there), so give the
    // initial load a generous timeout rather than the ~5s that's plenty locally.
    XCTAssertTrue([self waitForWebView:webView toReturn:@"object" fromScript:@"typeof window.newrelic" timeout:60.0],
                  @"The page never defined window.newrelic");

    [NRMAWebViewSupportability startBrowserAgentDetection:webView];

    // Poll until the specific browser agent metric arrives (ignore other NRMANamedValueMeasurements
    // such as memory/CPU produced by NRMANamedValueProducer while the run loop spins). Give this a
    // generous deadline too: each evaluateJavaScript: round-trip in NRMAWebViewSupportability's own
    // polling can itself be slow on a loaded-down CI runner, pushing out its 8-attempt/2s budget.
    BOOL found = NRMAWKSpinUntil(15.0, ^BOOL{
        [NRMATaskQueue synchronousDequeue];
        return [self browserAgentMetricRecorded];
    });

    XCTAssertTrue(found, @"Browser agent detection metric should be recorded");
}

- (void)testDetectionDoesNotRecordMetricWhenBrowserAgentAbsent {
    // Use an unloaded WKWebView — it has no JavaScript context that could define
    // window.newrelic, eliminating the unreliable page-load wait and any chance of
    // picking up injected scripts.  evaluateJavaScript: on an unloaded WebView either
    // errors immediately (our handler returns early) or evaluates to false; neither
    // path records the metric.
    WKWebView *webView = [[WKWebView alloc] init];

    [NRMAWebViewSupportability startBrowserAgentDetection:webView];

    // Spin long enough for all 8 polling attempts to exhaust (8 × 250 ms = 2 s).
    NRMAWKSpinUntil(2.5, ^BOOL{
        [NRMATaskQueue synchronousDequeue];
        return NO;
    });

    XCTAssertFalse([self browserAgentMetricRecorded], @"Browser agent detection metric should not be recorded when browser agent is absent");
}

- (void)testDetectionDoesNotRetainWebView {
    __weak WKWebView *weakRef = nil;

    @autoreleasepool {
        WKWebView *webView = [[WKWebView alloc] init];
        weakRef = webView;
        [NRMAWebViewSupportability startBrowserAgentDetection:webView];
        // webView's only strong owner goes out of scope here
    }

    // Spin the run loop to let any in-flight dispatch_after blocks fire and release.
    // The blocks capture weakWebView weakly, so they cannot keep the WKWebView alive.
    // WebKit can hold its own reference briefly while tearing the view down, so allow
    // more than one turn of the run loop for that before failing.
    BOOL released = NRMAWKSpinUntil(5.0, ^BOOL{ return weakRef == nil; });

    XCTAssertTrue(released, @"Detection polling must not hold a strong reference to WKWebView");
}

@end
