//
//  NRMAWKWebViewInstrumentationTests.m
//  Agent_Tests
//
//  Copyright © 2026 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import "NRMAWKWebViewInstrumentation.h"
#import "NRMAWKWebViewNavigationDelegate.h"

@interface NRWKNavigationDelegateBase ()
- (instancetype) initWithOriginalDelegate:(NSObject<WKNavigationDelegate>* __nullable __weak)delegate;
@end

@interface NRMAWKInstrumentationTestDelegate : NSObject <WKNavigationDelegate>
@end

@implementation NRMAWKInstrumentationTestDelegate
- (void) webView:(WKWebView*)webView didStartProvisionalNavigation:(WKNavigation*)navigation {}
@end

// Autoreleases its sentinel when it is deallocated. Attached to a web view as an associated
// object, it is deallocated from inside WKWebView's own -dealloc, so the sentinel stands in
// for the objects WebKit autoreleases while tearing a web view down.
@interface NRMAWKAutoreleasingSentinelOwner : NSObject
@property(strong) NSObject* sentinel;
@end

@implementation NRMAWKAutoreleasingSentinelOwner
- (void) dealloc {
    CFAutorelease(CFBridgingRetain(_sentinel));
}
@end

static char kNRMAWKSentinelOwnerKey;

@interface NRMAWKWebViewInstrumentationTests : XCTestCase
@end

@implementation NRMAWKWebViewInstrumentationTests

- (void) setUp {
    [super setUp];
    [NRMAWKWebViewInstrumentation instrument];
}

- (void) tearDown {
    [NRMAWKWebViewInstrumentation deinstrument];
    [super tearDown];
}

// Objects autoreleased while a web view is deallocated must live until the caller's
// autorelease pool drains, as they do without the agent (see the agent's dealloc replacement
// in NRMAWKWebViewInstrumentation.m for what WebKit does with them).
- (void) testObjectsAutoreleasedDuringDeallocOutliveTheDealloc {
    __weak WKWebView* weakWebView = nil;
    __weak NSObject* weakSentinel = nil;

    @autoreleasepool { // the caller's pool, e.g. the run loop's
        WKWebView* webView = nil;
        @autoreleasepool {
            // Drain anything WebKit autoreleases while creating the web view, and let the
            // run loop turn once so WebKit drops the reference it holds until then, so that
            // releasing it below deallocates it right away.
            webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:[WKWebViewConfiguration new]];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
            NRMAWKAutoreleasingSentinelOwner* owner = [NRMAWKAutoreleasingSentinelOwner new];
            NSObject* sentinel = [NSObject new];
            owner.sentinel = sentinel;
            weakSentinel = sentinel;
            objc_setAssociatedObject(webView, &kNRMAWKSentinelOwnerKey, owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            weakWebView = webView;
        }

        webView = nil;
        XCTAssertNil(weakWebView, @"Precondition: releasing the web view should deallocate it immediately");

        XCTAssertNotNil(weakSentinel,
                        @"An object autoreleased during -[WKWebView dealloc] was freed before the caller's autorelease pool drained");
    }

    XCTAssertNil(weakSentinel, @"The sentinel should be freed once the caller's pool drains");
}

// Assigning one of the agent's own navigation-delegate wrappers must not make that wrapper
// its own real delegate: its respondsToSelector: asks its real delegate, so it would recurse
// until the stack overflowed. WebKit calls respondsToSelector: as soon as a delegate is set.
- (void) testSettingAnAgentWrapperAsNavigationDelegateKeepsItsRealDelegate {
    WKWebView* webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:[WKWebViewConfiguration new]];
    NRMAWKInstrumentationTestDelegate* appDelegate = [NRMAWKInstrumentationTestDelegate new];
    NRMAWKWebViewNavigationDelegate* wrapper = [[NRMAWKWebViewNavigationDelegate alloc] initWithOriginalDelegate:appDelegate];

    webView.navigationDelegate = (id<WKNavigationDelegate>)wrapper;

    XCTAssertEqual(wrapper.realDelegate, appDelegate);
    XCTAssertEqual(webView.navigationDelegate, appDelegate,
                   @"The getter should return the app's delegate, not an agent wrapper");
    XCTAssertTrue([(id)webView.navigationDelegate respondsToSelector:@selector(webView:didStartProvisionalNavigation:)]);
}

@end
