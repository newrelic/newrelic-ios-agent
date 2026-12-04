//
//  NRMAViewContextBackgroundCrashTests.m
//  NewRelicAgent
//
//  NR-638111: what currentView / previousView events carry once the app is backgrounded, and what a
//  crash that happens while backgrounded is decorated with on next launch.
//
//  Background ends every open visit, so each screen's MobileView event is sent and its timeVisibleMs
//  leaves out the time spent in the background. Ending the visit must not change which screen the
//  view context names, though. Requests, request errors, handled exceptions and breadcrumbs recorded
//  in the background, and a crash in the background, all describe the screen the user left the app
//  on. That is the screen they were last looking at, and the instance id of the visit that just
//  closed, which joins back to its MobileView event.
//
//  Each case goes through the entry points the agent itself calls:
//    - -simulateDidEnterBackground does what -[NewRelicAgentInternal applicationDidEnterBackground]
//      does for Mobile Views: the manual flush, then the UIKit flush.
//    - -simulateWillEnterForeground does what -applicationWillEnterForeground does.
//    - +persistedReferrerAttributes is exactly what NRMAExceptionHandlerManager merges into the
//      MobileCrash session attributes on next launch.
//    - +mergeReferrerAttributesInto: is exactly what MobileRequest, MobileRequestError, handled
//      exceptions and breadcrumbs are decorated through.
//
//  Copyright © 2026 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "NRMAViewContext.h"
#import "NRMAViewTiming.h"
#import "NRMAMobileViewTracker.h"
#import "NRMAFlags.h"
#import "NewRelic.h"

// Captures the manual producer's events instead of sending them to an analytics controller that
// tests do not have.
@interface NRMAViewContext (BackgroundCrashRecordingHook)
- (void)recordMobileView:(NSString *)name
               viewClass:(nullable NSString *)viewClass
             uiFramework:(nullable NSString *)uiFramework
              instanceId:(NSString *)instanceId
            previousView:(nullable NSString *)previousView
  previousViewInstanceId:(nullable NSString *)previousViewInstanceId
             timeVisible:(nullable NSNumber *)timeVisibleMs
             customAttrs:(nullable NSDictionary<NSString *, id> *)customAttrs;
@end

@interface NRMABackgroundRecordingViewContext : NRMAViewContext
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *recorded;
@end

@implementation NRMABackgroundRecordingViewContext
- (void)recordMobileView:(NSString *)name
               viewClass:(NSString *)viewClass
             uiFramework:(NSString *)uiFramework
              instanceId:(NSString *)instanceId
            previousView:(NSString *)previousView
  previousViewInstanceId:(NSString *)previousViewInstanceId
             timeVisible:(NSNumber *)timeVisibleMs
             customAttrs:(NSDictionary<NSString *, id> *)customAttrs {
    if (!self.recorded) { self.recorded = [NSMutableArray array]; }
    [self.recorded addObject:@{ @"viewName": name ?: @"",
                                @"viewInstanceId": instanceId ?: @"",
                                @"previousView": previousView ?: @"",
                                @"previousViewInstanceId": previousViewInstanceId ?: @"" }];
}
@end

// Plain screens, named by class the way the UIKit producer names them.
@interface NRMABgListScreen : UIViewController
@end
@implementation NRMABgListScreen
@end

@interface NRMABgDetailScreen : UIViewController
@end
@implementation NRMABgDetailScreen
@end

@interface NRMABgSheetScreen : UIViewController
@end
@implementation NRMABgSheetScreen
@end

@interface NRMAViewContextBackgroundCrashTests : XCTestCase
@end

// The UIKit producer is UIViewController swizzling, which is process-wide and installed once. Left in
// place it would open visits for every controller later suites put in a window -- they do not expect
// a tracker, and NRMAWebViewPresenceTests fails. So this class installs the tracker's lifecycle
// methods for its own run only and hands UIKit's back afterwards.
static const NSUInteger kNRMABgLifecycleCount = 4;
static SEL NRMABgLifecycle(NSUInteger i) {
    switch (i) {
        case 0:  return @selector(viewDidLoad);
        case 1:  return @selector(viewDidAppear:);
        case 2:  return @selector(viewWillDisappear:);
        default: return @selector(viewDidDisappear:);
    }
}
static IMP sUIKitIMP[4];
static IMP sTrackerIMP[4];

static void NRMABgInstall(IMP *imps) {
    for (NSUInteger i = 0; i < kNRMABgLifecycleCount; i++) {
        method_setImplementation(class_getInstanceMethod([UIViewController class], NRMABgLifecycle(i)), imps[i]);
    }
}

@implementation NRMAViewContextBackgroundCrashTests {
    UIWindow *_window;
    NSMutableArray<UIViewController *> *_shown;
}

+ (void)setUp {
    [super setUp];
    IMP before[4];
    for (NSUInteger i = 0; i < kNRMABgLifecycleCount; i++) {
        before[i] = method_getImplementation(class_getInstanceMethod([UIViewController class], NRMABgLifecycle(i)));
    }
    [[NRMAMobileViewTracker sharedInstance] start];
    for (NSUInteger i = 0; i < kNRMABgLifecycleCount; i++) {
        IMP now = method_getImplementation(class_getInstanceMethod([UIViewController class], NRMABgLifecycle(i)));
        // start is once per process. On a repeat run it changes nothing, and the tracker's methods are
        // the ones captured the first time.
        if (now != before[i]) { sUIKitIMP[i] = before[i]; sTrackerIMP[i] = now; }
    }
    if (sTrackerIMP[0]) { NRMABgInstall(sTrackerIMP); }
}

+ (void)tearDown {
    if (sUIKitIMP[0]) { NRMABgInstall(sUIKitIMP); }
    [super tearDown];
}

- (void)setUp {
    [super setUp];
    [NewRelic enableFeatures:NRFeatureFlag_AutomaticMobileViews | NRFeatureFlag_ManualMobileViews];
    [self resetSharedContext];
    [NRMAViewContext clearPersistedReferrerAttributes];

    _window = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 400, 800)];
    _window.hidden = NO;
    _shown = [NSMutableArray array];
}

- (void)tearDown {
    // Leave nothing on the tracker's on-screen list for the next case.
    for (UIViewController *vc in _shown.reverseObjectEnumerator) {
        [vc.view removeFromSuperview];
    }
    _shown = nil;
    _window = nil;
    [self resetSharedContext];
    [NRMAViewContext clearPersistedReferrerAttributes];
    [NewRelic disableFeatures:NRFeatureFlag_AutomaticMobileViews | NRFeatureFlag_ManualMobileViews];
    [super tearDown];
}

// The UIKit producer reports to the shared context, which other suites also drive, so it is
// returned to its initial state rather than replaced.
- (void)resetSharedContext {
    NRMAViewContext *context = [NRMAViewContext sharedInstance];
    for (NSString *key in @[ @"_currentViewName", @"_currentViewInstanceId",
                             @"_previousViewName", @"_previousViewInstanceId",
                             @"_currentViewClass", @"_currentUIFramework",
                             @"_currentViewCustomAttributes" ]) {
        [context setValue:nil forKey:key];
    }
    [context setValue:@0 forKey:@"_currentViewSource"];
    [context setValue:[NSMutableArray array] forKey:@"_visibleViews"];
}

#pragma mark - Driving the producers

// Adding a controller's view to a visible window is enough: UIKit sends viewDidAppear: itself, and
// removing it sends viewDidDisappear:. Calling those directly as well would report every screen twice.
- (__kindof UIViewController *)appear:(Class)screenClass {
    NSUInteger before = [[[NRMAViewContext sharedInstance] valueForKey:@"_visibleViews"] count];
    UIViewController *vc = [[screenClass alloc] init];
    vc.view.frame = _window.bounds;
    [_window addSubview:vc.view];
    [_shown addObject:vc];
    NSUInteger after = [[[NRMAViewContext sharedInstance] valueForKey:@"_visibleViews"] count];
    XCTAssertEqual(after, before + 1, @"expected exactly one appearance of %@", screenClass);
    return vc;
}

// Pushed past: still loaded, no longer visible.
- (void)cover:(UIViewController *)vc {
    [vc.view removeFromSuperview];
    [_shown removeObject:vc];
}

- (void)simulateDidEnterBackground {
    // Same calls, same order, as -[NewRelicAgentInternal applicationDidEnterBackground].
    [[NRMAViewContext sharedInstance] flushCurrentManualViewOnBackground];
    [[NRMAMobileViewTracker sharedInstance] flushOpenVisitsOnBackground];
}

- (void)simulateWillEnterForeground {
    [[NRMAMobileViewTracker sharedInstance] reopenOpenVisitsOnForeground];
}

- (NSDictionary *)live {
    return [[NRMAViewContext sharedInstance] referrerAttributes];
}

// What a MobileRequest recorded right now would be decorated with.
- (NSDictionary *)requestDecoration {
    return [NRMAViewContext mergeReferrerAttributesInto:@{}] ?: @{};
}

#pragma mark - UIKit: one screen on top (List pushed to Detail)

- (void)testUIKitSingleScreenBackgroundKeepsCurrentAndPreviousView {
    UIViewController *list = [self appear:[NRMABgListScreen class]];
    [self cover:list];
    [self appear:[NRMABgDetailScreen class]];
    NSDictionary *before = [self live];

    [self simulateDidEnterBackground];

    XCTAssertEqualObjects([self live], before, @"background changed the view context");
    XCTAssertEqualObjects([self requestDecoration][@"currentView"], @"NRMABgDetailScreen");
    XCTAssertEqualObjects([self requestDecoration][@"previousView"], @"NRMABgListScreen");
}

- (void)testUIKitSingleScreenCrashAfterBackgroundReportsScreenLeftOn {
    UIViewController *list = [self appear:[NRMABgListScreen class]];
    [self cover:list];
    [self appear:[NRMABgDetailScreen class]];
    NSDictionary *before = [self live];

    [self simulateDidEnterBackground];

    XCTAssertEqualObjects([NRMAViewContext persistedReferrerAttributes], before);
}

#pragma mark - UIKit: two screens open at once (a sheet over Detail)

// A page sheet does not end the visit of the screen beneath it, so both are open at background.
- (void)testUIKitSheetBackgroundKeepsTheSheetCurrent {
    [self appear:[NRMABgDetailScreen class]];
    [self appear:[NRMABgSheetScreen class]];
    NSDictionary *before = [self live];
    XCTAssertEqualObjects(before[@"currentView"], @"NRMABgSheetScreen");
    XCTAssertEqualObjects(before[@"previousView"], @"NRMABgDetailScreen");

    [self simulateDidEnterBackground];

    XCTAssertEqualObjects([self live][@"currentView"], @"NRMABgSheetScreen",
                          @"background made the screen under the sheet current: %@", [self live]);
    XCTAssertEqualObjects([self live][@"previousView"], @"NRMABgDetailScreen",
                          @"background made the sheet its own screen's referrer: %@", [self live]);
    XCTAssertEqualObjects([self live][@"currentViewInstanceId"], before[@"currentViewInstanceId"]);
}

- (void)testUIKitSheetRequestInBackgroundIsDecoratedWithTheSheet {
    [self appear:[NRMABgDetailScreen class]];
    [self appear:[NRMABgSheetScreen class]];

    [self simulateDidEnterBackground];

    XCTAssertEqualObjects([self requestDecoration][@"currentView"], @"NRMABgSheetScreen",
                          @"%@", [self requestDecoration]);
}

- (void)testUIKitSheetCrashAfterBackgroundReportsTheSheet {
    [self appear:[NRMABgDetailScreen class]];
    [self appear:[NRMABgSheetScreen class]];
    NSDictionary *before = [self live];

    [self simulateDidEnterBackground];

    XCTAssertEqualObjects([NRMAViewContext persistedReferrerAttributes], before,
                          @"next-launch MobileCrash would carry %@", [NRMAViewContext persistedReferrerAttributes]);
}

- (void)testUIKitSheetForegroundReopensTheSheetWithANewVisit {
    [self appear:[NRMABgDetailScreen class]];
    [self appear:[NRMABgSheetScreen class]];
    NSString *closedVisit = [self live][@"currentViewInstanceId"];

    [self simulateDidEnterBackground];
    [self simulateWillEnterForeground];

    XCTAssertEqualObjects([self live][@"currentView"], @"NRMABgSheetScreen");
    XCTAssertEqualObjects([self live][@"previousView"], @"NRMABgDetailScreen");
    XCTAssertNotNil([self live][@"currentViewInstanceId"]);
    XCTAssertNotEqualObjects([self live][@"currentViewInstanceId"], closedVisit,
                             @"foreground must open a new visit");
}

#pragma mark - UIKit: the visit really is over

// A mark is measured from the start of the current visit. In the background there is none: the visit
// ended when the app left, its event is already sent, and a mark now would count background time.
- (void)testMarkInBackgroundHasNoOpenVisitToMeasureFrom {
    [self appear:[NRMABgDetailScreen class]];

    [self simulateDidEnterBackground];

    XCTAssertFalse([[NRMAViewContext sharedInstance] snapshotForTiming].hasCurrentView,
                   @"a timing mark in the background would attach to a visit that has already ended");
}

#pragma mark - Manual setCurrentView:

- (void)testManualBackgroundKeepsCurrentAndPreviousView {
    NRMABackgroundRecordingViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Cart" viewClass:nil uiFramework:nil attributes:nil];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:nil attributes:nil];
    NSDictionary *before = [context referrerAttributes];

    [context flushCurrentManualViewOnBackground];

    XCTAssertEqualObjects([context referrerAttributes], before,
                          @"background changed the view context to %@", [context referrerAttributes]);
    // The visit itself was still reported, under the id the context keeps naming.
    XCTAssertEqual(context.recorded.count, 2u);
    XCTAssertEqualObjects(context.recorded.lastObject[@"viewName"], @"Checkout");
    XCTAssertEqualObjects(context.recorded.lastObject[@"viewInstanceId"], before[@"currentViewInstanceId"]);
}

- (void)testManualCrashAfterBackgroundReportsLastView {
    NRMABackgroundRecordingViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Cart" viewClass:nil uiFramework:nil attributes:nil];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:nil attributes:nil];
    NSDictionary *before = [context referrerAttributes];

    [context flushCurrentManualViewOnBackground];

    XCTAssertEqualObjects([NRMAViewContext persistedReferrerAttributes], before,
                          @"next-launch MobileCrash would carry %@", [NRMAViewContext persistedReferrerAttributes]);
}

// After a round trip through the background, the next manual screen was still navigated to from the
// one the user left on.
- (void)testManualNextViewAfterBackgroundKeepsItsReferrer {
    NRMABackgroundRecordingViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:nil attributes:nil];
    NSString *checkoutVisit = [context referrerAttributes][@"currentViewInstanceId"];

    [context flushCurrentManualViewOnBackground];
    [context setCurrentManualView:@"Receipt" viewClass:nil uiFramework:nil attributes:nil];

    XCTAssertEqualObjects([context referrerAttributes][@"previousView"], @"Checkout",
                          @"%@", [context referrerAttributes]);
    XCTAssertEqualObjects([context referrerAttributes][@"previousViewInstanceId"], checkoutVisit);
}

- (void)testManualVisitClosedAtBackgroundIsNotReportedAgain {
    NRMABackgroundRecordingViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:nil attributes:nil];

    [context flushCurrentManualViewOnBackground];
    [context flushCurrentManualViewOnBackground];
    [context setCurrentManualView:@"Receipt" viewClass:nil uiFramework:nil attributes:nil];
    [context transitionToView:@"Home" instanceId:@"ID-HOME"
                   appearTime:[NRMAViewContext monotonicNow] platform:@"UIKit"];

    NSArray *names = [context.recorded valueForKey:@"viewName"];
    XCTAssertEqualObjects(names, (@[ @"Checkout", @"Receipt" ]), @"one event per visit");
}

- (void)testAutomaticScreenAfterBackgroundNamesTheManualViewAsReferrer {
    NRMABackgroundRecordingViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:nil attributes:nil];

    [context flushCurrentManualViewOnBackground];
    [context transitionToView:@"Home" instanceId:@"ID-HOME"
                   appearTime:[NRMAViewContext monotonicNow] platform:@"UIKit"];

    XCTAssertEqualObjects([context referrerAttributes][@"previousView"], @"Checkout",
                          @"%@", [context referrerAttributes]);
    XCTAssertEqual(context.recorded.count, 1u, @"the closed visit was reported again: %@", context.recorded);
}

#pragma mark - SwiftUI: each view hears the background notification on its own

// Every .NRMobileView modifier closes its own visit from its own didEnterBackground subscription, in an
// order the agent does not control. A sheet and the view it covers must end the same either way.
- (void)assertSwiftUISheetBackgroundClosingSheetFirst:(BOOL)sheetFirst {
    NRMABackgroundRecordingViewContext *context = [NRMABackgroundRecordingViewContext new];
    CFAbsoluteTime now = [NRMAViewContext monotonicNow];
    [context transitionToView:@"Settings" instanceId:@"ID-SETTINGS" appearTime:now platform:@"SwiftUI"];
    [context transitionToView:@"EditProfile" instanceId:@"ID-EDIT" appearTime:now platform:@"SwiftUI"];
    NSDictionary *before = [context referrerAttributes];

    if (sheetFirst) {
        [context viewDidDisappearNamed:@"EditProfile" instanceId:@"ID-EDIT" departure:NRMAViewDepartureBackground];
        [context viewDidDisappearNamed:@"Settings" instanceId:@"ID-SETTINGS" departure:NRMAViewDepartureBackground];
    } else {
        [context viewDidDisappearNamed:@"Settings" instanceId:@"ID-SETTINGS" departure:NRMAViewDepartureBackground];
        [context viewDidDisappearNamed:@"EditProfile" instanceId:@"ID-EDIT" departure:NRMAViewDepartureBackground];
    }
    [self drainMainQueue];

    XCTAssertEqualObjects([context referrerAttributes], before, @"sheetFirst=%d", sheetFirst);
    XCTAssertEqualObjects([NRMAViewContext persistedReferrerAttributes], before, @"sheetFirst=%d", sheetFirst);
    XCTAssertFalse([context snapshotForTiming].hasCurrentView);
}

- (void)testSwiftUISheetBackgroundClosingTheSheetFirst {
    [self assertSwiftUISheetBackgroundClosingSheetFirst:YES];
}

- (void)testSwiftUISheetBackgroundClosingThePresenterFirst {
    [self assertSwiftUISheetBackgroundClosingSheetFirst:NO];
}

#pragma mark - Crash in the foreground

// +persistedReferrerAttributes is what the next launch's MobileCrash carries, read at the instant the
// process died.

- (void)testForegroundCrashOnPushedScreen {
    UIViewController *list = [self appear:[NRMABgListScreen class]];
    [self cover:list];
    [self appear:[NRMABgDetailScreen class]];

    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];
    XCTAssertEqualObjects(crash, [self live]);
    XCTAssertEqualObjects(crash[@"currentView"], @"NRMABgDetailScreen");
    XCTAssertEqualObjects(crash[@"previousView"], @"NRMABgListScreen");
}

- (void)testForegroundCrashWithSheetUp {
    [self appear:[NRMABgDetailScreen class]];
    [self appear:[NRMABgSheetScreen class]];

    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];
    XCTAssertEqualObjects(crash[@"currentView"], @"NRMABgSheetScreen");
    XCTAssertEqualObjects(crash[@"previousView"], @"NRMABgDetailScreen");
}

// A page sheet's presenter gets no viewDidAppear: when the sheet goes; the context resurfaces it on
// the next main-queue turn.
- (void)testForegroundCrashAfterSheetDismissed {
    NRMAViewContext *context = [NRMABackgroundRecordingViewContext new];
    CFAbsoluteTime now = [NRMAViewContext monotonicNow];
    [context transitionToView:@"Detail" instanceId:@"ID-D" appearTime:now platform:@"UIKit"];
    [context transitionToView:@"Sheet" instanceId:@"ID-S" appearTime:now platform:@"UIKit"];

    [context viewDidDisappearNamed:@"Sheet" instanceId:@"ID-S" departure:NRMAViewDepartureLeaving];
    NSDictionary *sameTurn = [NRMAViewContext persistedReferrerAttributes];
    [self drainMainQueue];
    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];

    XCTAssertEqualObjects(sameTurn[@"currentView"], @"Sheet", @"a crash in the dismissal's own turn");
    XCTAssertEqualObjects(crash[@"currentView"], @"Detail");
    XCTAssertEqualObjects(crash[@"currentViewInstanceId"], @"ID-D");
    XCTAssertEqualObjects(crash[@"previousView"], @"Sheet");
}

- (void)testForegroundCrashAfterPop {
    NRMAViewContext *context = [NRMABackgroundRecordingViewContext new];
    CFAbsoluteTime now = [NRMAViewContext monotonicNow];
    [context transitionToView:@"List" instanceId:@"ID-L" appearTime:now platform:@"UIKit"];
    [context viewDidDisappearNamed:@"List" instanceId:@"ID-L" departure:NRMAViewDepartureCovered];
    [context transitionToView:@"Detail" instanceId:@"ID-D" appearTime:now platform:@"UIKit"];

    [context viewDidDisappearNamed:@"Detail" instanceId:@"ID-D" departure:NRMAViewDepartureLeaving];
    [context transitionToView:@"List" instanceId:@"ID-L2" appearTime:now platform:@"UIKit"];
    [self drainMainQueue];

    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];
    XCTAssertEqualObjects(crash[@"currentView"], @"List");
    XCTAssertEqualObjects(crash[@"currentViewInstanceId"], @"ID-L2");
    XCTAssertEqualObjects(crash[@"previousView"], @"Detail");
    XCTAssertEqualObjects(crash[@"previousViewInstanceId"], @"ID-D");
}

// A transition happens at viewDidAppear:, so a screen that dies while it is being built is not yet
// the current view.
- (void)testCrashWhileNextScreenLoadsNamesTheScreenBeforeIt {
    [self appear:[NRMABgListScreen class]];
    UIViewController *detail = [NRMABgDetailScreen new];
    [detail loadViewIfNeeded];

    XCTAssertEqualObjects([NRMAViewContext persistedReferrerAttributes][@"currentView"], @"NRMABgListScreen");
}

- (void)testForegroundCrashOnManualView {
    NRMAViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Cart" viewClass:nil uiFramework:nil attributes:nil];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:nil attributes:nil];

    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];
    XCTAssertEqualObjects(crash, [context referrerAttributes]);
    XCTAssertEqualObjects(crash[@"currentView"], @"Checkout");
    XCTAssertEqualObjects(crash[@"previousView"], @"Cart");
}

- (void)testForegroundCrashOnAutomaticScreenAfterManualView {
    NRMAViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:nil attributes:nil];
    [context transitionToView:@"Home" instanceId:@"ID-HOME" appearTime:[NRMAViewContext monotonicNow] platform:@"UIKit"];

    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];
    XCTAssertEqualObjects(crash[@"currentView"], @"Home");
    XCTAssertEqualObjects(crash[@"previousView"], @"Checkout");
}

#pragma mark - Crash after returning to the foreground

- (void)testCrashAfterForegroundCarriesTheReopenedVisit {
    [self appear:[NRMABgDetailScreen class]];
    NSString *closedVisit = [self live][@"currentViewInstanceId"];

    [self simulateDidEnterBackground];
    [self simulateWillEnterForeground];

    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];
    XCTAssertEqualObjects(crash, [self live]);
    XCTAssertNotEqualObjects(crash[@"currentViewInstanceId"], closedVisit);
}

- (void)testCrashAfterForegroundWithSheetReportsTheSheet {
    [self appear:[NRMABgDetailScreen class]];
    [self appear:[NRMABgSheetScreen class]];

    [self simulateDidEnterBackground];
    [self simulateWillEnterForeground];

    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];
    XCTAssertEqualObjects(crash[@"currentView"], @"NRMABgSheetScreen", @"%@", crash);
    XCTAssertEqualObjects(crash[@"previousView"], @"NRMABgDetailScreen", @"%@", crash);
}

// Foreground re-opens nothing for a manual view: it is current again only when the app next calls
// setCurrentView:.
- (void)testManualCrashAfterForegroundReportsTheManualView {
    NRMAViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Cart" viewClass:nil uiFramework:nil attributes:nil];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:nil attributes:nil];

    [context flushCurrentManualViewOnBackground];
    [self simulateWillEnterForeground];

    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];
    XCTAssertEqualObjects(crash[@"currentView"], @"Checkout", @"%@", crash);
    XCTAssertEqualObjects(crash[@"previousView"], @"Cart", @"%@", crash);
}

#pragma mark - The crashed visit's MobileView, sent with the crash on next launch

// What NRMACrashDataWriter appends to the crash's events, for a crash `afterMs` from now.
- (NSArray<NSDictionary *> *)crashedVisitsAfter:(double)afterMs events:(NSArray *)events {
    double crashMs = [[NSDate date] timeIntervalSince1970] * 1000.0 + afterMs;
    return [NRMAViewContext crashedVisitEventsEndingAt:crashMs sessionStartMs:crashMs - 60000 excludingEventsIn:events];
}

- (NSArray<NSDictionary *> *)crashedVisitsAfter:(double)afterMs {
    return [self crashedVisitsAfter:afterMs events:nil];
}

- (void)testCrashedUIKitVisitIsSentAndJoinsTheCrash {
    UIViewController *list = [self appear:[NRMABgListScreen class]];
    [self cover:list];
    [self appear:[NRMABgDetailScreen class]];
    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];

    NSArray<NSDictionary *> *visits = [self crashedVisitsAfter:1500];

    XCTAssertEqual(visits.count, 1u, @"%@", visits);
    NSDictionary *visit = visits.firstObject;
    XCTAssertEqualObjects(visit[@"eventType"], @"MobileView");
    XCTAssertEqualObjects(visit[@"viewName"], @"NRMABgDetailScreen");
    XCTAssertEqualObjects(visit[@"viewInstanceId"], crash[@"currentViewInstanceId"]);
    XCTAssertEqualObjects(visit[@"previousView"], @"NRMABgListScreen");
    XCTAssertEqualObjects(visit[@"previousViewInstanceId"], crash[@"previousViewInstanceId"]);
    XCTAssertEqualObjects(visit[@"uiFramework"], @"UIKit");
    XCTAssertEqualObjects(visit[@"isTopLevelView"], @YES);
    XCTAssertNotNil(visit[@"loadTimeMs"]);
    XCTAssertEqualWithAccuracy([visit[@"timeVisibleMs"] doubleValue], 1500, 100);
    XCTAssertEqualWithAccuracy([visit[@"timeSinceLoad"] doubleValue], 60, 0.01);
}

- (void)testCrashWithSheetUpSendsBothOpenVisits {
    [self appear:[NRMABgDetailScreen class]];
    [self appear:[NRMABgSheetScreen class]];
    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];

    NSArray<NSDictionary *> *visits = [self crashedVisitsAfter:500];

    XCTAssertEqualObjects([visits valueForKey:@"viewName"], (@[ @"NRMABgDetailScreen", @"NRMABgSheetScreen" ]));
    XCTAssertEqualObjects(visits.lastObject[@"viewInstanceId"], crash[@"currentViewInstanceId"]);
    XCTAssertEqualObjects(visits.firstObject[@"viewInstanceId"], crash[@"previousViewInstanceId"]);
}

- (void)testVisitThatEndedBeforeTheCrashIsNotSentAgain {
    UIViewController *list = [self appear:[NRMABgListScreen class]];
    [self cover:list];

    XCTAssertEqualObjects([self crashedVisitsAfter:0], @[], @"List's visit already sent its event");
}

- (void)testCrashInBackgroundSendsNoVisit {
    [self appear:[NRMABgDetailScreen class]];
    [self appear:[NRMABgSheetScreen class]];

    [self simulateDidEnterBackground];

    XCTAssertEqualObjects([self crashedVisitsAfter:0], @[], @"background already sent every visit");
}

- (void)testCrashAfterForegroundSendsTheReopenedVisit {
    [self appear:[NRMABgDetailScreen class]];
    [self simulateDidEnterBackground];
    [self simulateWillEnterForeground];

    NSArray<NSDictionary *> *visits = [self crashedVisitsAfter:0];

    XCTAssertEqual(visits.count, 1u);
    XCTAssertEqualObjects(visits.firstObject[@"viewInstanceId"], [self live][@"currentViewInstanceId"]);
    XCTAssertEqualObjects(visits.firstObject[@"loadTimeUnavailableReason"], @"noConstructionObserved");
}

- (void)testCrashedVisitAlreadyAmongTheCrashEventsIsNotSentTwice {
    [self appear:[NRMABgDetailScreen class]];
    NSString *visit = [self live][@"currentViewInstanceId"];

    NSArray *events = @[ @{ @"eventType": @"MobileView", @"viewInstanceId": visit } ];

    XCTAssertEqualObjects([self crashedVisitsAfter:0 events:events], @[]);
}

- (void)testCrashedManualVisitIsSent {
    NRMAViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Cart" viewClass:nil uiFramework:nil attributes:nil];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:@"ReactNative"
                       attributes:@{ @"step": @2, @"when": [NSDate date] }];
    NSDictionary *crash = [NRMAViewContext persistedReferrerAttributes];

    NSArray<NSDictionary *> *visits = [self crashedVisitsAfter:250];

    XCTAssertEqual(visits.count, 1u, @"%@", visits);
    NSDictionary *visit = visits.firstObject;
    XCTAssertEqualObjects(visit[@"viewName"], @"Checkout");
    XCTAssertEqualObjects(visit[@"viewClass"], @"Checkout");
    XCTAssertEqualObjects(visit[@"uiFramework"], @"ReactNative");
    XCTAssertEqualObjects(visit[@"viewInstanceId"], crash[@"currentViewInstanceId"]);
    XCTAssertEqualObjects(visit[@"previousView"], @"Cart");
    XCTAssertEqualObjects(visit[@"step"], @2);
    XCTAssertNil(visit[@"when"], @"a value a plist cannot hold is dropped, not the whole file");
    XCTAssertEqualWithAccuracy([visit[@"timeVisibleMs"] doubleValue], 250, 100);
}

- (void)testManualVisitClosedAtBackgroundIsNotSentWithTheCrash {
    NRMAViewContext *context = [NRMABackgroundRecordingViewContext new];
    [context setCurrentManualView:@"Checkout" viewClass:nil uiFramework:nil attributes:nil];

    [context flushCurrentManualViewOnBackground];

    XCTAssertEqualObjects([self crashedVisitsAfter:0], @[]);
    XCTAssertEqualObjects([NRMAViewContext persistedReferrerAttributes][@"currentView"], @"Checkout");
}

- (void)testCrashedVisitIsNotSentWithMobileViewsOff {
    [self appear:[NRMABgDetailScreen class]];

    [NewRelic disableFeatures:NRFeatureFlag_AutomaticMobileViews | NRFeatureFlag_ManualMobileViews];

    XCTAssertEqualObjects([self crashedVisitsAfter:0], @[]);
}

// The open visits share the file with the referrer, and only the referrer decorates the crash.
- (void)testOpenVisitsStayOutOfTheCrashAttributes {
    [self appear:[NRMABgDetailScreen class]];

    XCTAssertEqualObjects([NRMAViewContext persistedReferrerAttributes], [self live]);
}

// A file written by an agent without open visits, read by one with them.
- (void)testReferrerOnlyFileStillDecoratesTheCrash {
    NSDictionary *referrer = @{ @"currentView": @"Detail", @"currentViewInstanceId": @"ID-D" };
    NSString *path = [[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject]
                      stringByAppendingPathComponent:@"NRMALastKnownView.plist"];
    [referrer writeToFile:path atomically:YES];

    XCTAssertEqualObjects([NRMAViewContext persistedReferrerAttributes], referrer);
    XCTAssertEqualObjects([self crashedVisitsAfter:0], @[]);
}

- (void)drainMainQueue {
    XCTestExpectation *drained = [self expectationWithDescription:@"main queue drained"];
    dispatch_async(dispatch_get_main_queue(), ^{ [drained fulfill]; });
    [self waitForExpectations:@[drained] timeout:1.0];
}

@end
