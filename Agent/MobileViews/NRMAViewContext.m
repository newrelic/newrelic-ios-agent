//
//  NRMAViewContext.m
//  NewRelicAgent
//
//  Copyright © 2024 New Relic. All rights reserved.
//

#import "NRMAViewContext.h"
#import <os/lock.h>
#import <time.h>
#import "NRMAViewTiming.h"
#import "Constants.h"
#import "NRMAFlags.h"
#import <NewRelic/NewRelic-Swift.h>

// Referrer attribute keys. These are this file's own: they are what -referrerAttributes and
// -previousViewAttributes hand to breadcrumbs, requests and the MobileView producers. The
// MobileView event's own attribute names live in MobileViewEmitter.swift, which owns that schema.
static NSString * const kNRAttr_previousView   = @"previousView";
static NSString * const kNRAttr_previousViewId = @"previousViewInstanceId";
static NSString * const kNRAttr_currentView    = @"currentView";
static NSString * const kNRAttr_currentViewId  = @"currentViewInstanceId";

// The crash-decoration file holds the referrer keys above at its top level, and the visits open at
// the last write under this key: one dictionary per visit, its event attributes and appear time.
static NSString * const kNRMA_PersistedOpenVisits       = @"openVisits";
static NSString * const kNRMA_PersistedVisitEvent       = @"event";
static NSString * const kNRMA_PersistedVisitAppearEpoch = @"appearEpochMs";

// Upper bound on the visible-view stack. A producer can miss a disappearance (a view deallocated
// without SwiftUI calling onDisappear, or the agent starting mid-session), and an unbounded stack
// would then grow for the life of the session and resurface long-dead screens. Oldest entries are
// discarded first; they are the least likely to be what the user is looking at.
static const NSUInteger kNRMAMaxVisibleViews = 32;

// A construction start further back than the longest accepted timing is not vouched for. The view was
// built long before it was shown -- a preloaded tab -- so its baseline would be rejected and so would
// every mark measured from that start. Unvouched, marks measure from appear instead.
static BOOL NRMA_IsVouchedLoadStart(CFAbsoluteTime loadStart, CFAbsoluteTime appear) {
    return [NRMAViewContext millisecondsBetween:loadStart and:appear] <= kNRMAViewTimingMaxMilliseconds;
}

/// One view believed to be on screen. Held oldest-first, so the last element is the topmost.
@interface NRMAVisibleView : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *instanceId;
@property (nonatomic, copy, nullable) NSString *platform;
@property (nonatomic) CFAbsoluteTime appearTime;
/// The event this visit would send if it ended now, without timeVisibleMs (-noteOpenVisit:...).
@property (nonatomic, copy, nullable) NSDictionary<NSString *, id> *openVisitEvent;
/// When the visit opened, in epoch milliseconds. Not `appearTime`, which a resurface moves.
@property (nonatomic) double appearEpochMs;
@end

@implementation NRMAVisibleView
@end

typedef NS_ENUM(NSUInteger, NRMAViewSource) {
    NRMAViewSourceNone = 0,
    NRMAViewSourceAutomatic,
    NRMAViewSourceManual,
};

@implementation NRMAViewContext {
    os_unfair_lock _lock;

    NSString *_currentViewName;
    NSString *_currentViewInstanceId;
    CFAbsoluteTime _currentViewAppearTime;
    NRMAViewSource _currentViewSource;

    // Whether the current view's visit is still in progress. Backgrounding ends the visit but leaves
    // the view current -- it is still the screen the user is on, and what background events and a
    // crash must name -- so "which view is current" and "is its visit open" are tracked apart. A
    // closed visit is never reported again and takes no timing marks.
    BOOL _currentVisitOpen;

    // The instant the runtime began building the current view, and whether the producer vouched for
    // it. Held next to the appear time because the two together are the timing origins every
    // MobileViewTiming row on this view resolves against -- keeping them in one place under one lock
    // is what stops the baseline and customer marks from drifting onto different axes.
    CFAbsoluteTime _currentViewLoadStartTime;
    BOOL _currentViewHasLoadStart;

    // Pending construction start declared by -beginManualViewLoad, consumed by the next
    // -setCurrentManualView:viewClass:uiFramework:attributes:.
    CFAbsoluteTime _pendingManualLoadStart;
    BOOL _hasPendingManualLoadStart;

    NSString *_previousViewName;
    NSString *_previousViewInstanceId;

    // What the customer passed to -setCurrentManualView:viewClass:uiFramework:attributes: for the
    // *current* manual view. Held here because they belong on that view's MobileView event, and that
    // event is not emitted until the view is closed out -- by the next setCurrentView: or by a
    // background flush. Nil while an automatic view is current; its producer reports its own.
    NSString *_currentViewClass;
    NSString *_currentUIFramework;
    NSDictionary<NSString *, id> *_currentViewCustomAttributes;

    // The open manual visit's event without timeVisibleMs, and when it opened in epoch milliseconds:
    // what a crash before the visit closes reports for it on next launch.
    NSDictionary<NSString *, id> *_manualOpenVisitEvent;
    double _manualAppearEpochMs;

    // Views the automatic producers have reported as appeared and not yet as disappeared, oldest
    // first. Only used to decide whether a disappearance uncovered something; _currentViewName
    // above remains the source of truth for referrer stamping.
    NSMutableArray<NRMAVisibleView *> *_visibleViews;

    // Bumped by every real transition, automatic or manual. A deferred resurface (see
    // -viewDidDisappearNamed:instanceId:departure:) runs only if this has not moved since the
    // departure, which is how "no real appearance arrived first" is decided.
    NSUInteger _transitionGeneration;
}

+ (instancetype)sharedInstance {
    static NRMAViewContext *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[NRMAViewContext alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _currentViewSource = NRMAViewSourceNone;
        _visibleViews = [NSMutableArray array];
    }
    return self;
}

#pragma mark - Clock

+ (CFAbsoluteTime)monotonicNow {
    // CLOCK_UPTIME_RAW: monotonic, not adjusted by NTP or by the user changing the clock, and does
    // not advance while the device is asleep. Nanoseconds since an arbitrary process-relative epoch,
    // scaled to seconds so it is interchangeable with the CFAbsoluteTime-typed values these APIs
    // already pass around (both are just doubles of seconds; only the epoch differs, and no view
    // timestamp is ever compared across processes or persisted).
    return (CFAbsoluteTime)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / (CFAbsoluteTime)NSEC_PER_SEC;
}

// A monotonic instant as epoch milliseconds, for state that outlives the process. The monotonic clock
// stops while the device sleeps, which it never does with the app in the foreground, so over an open
// visit the two clocks agree.
static double NRMA_EpochMsForMonotonic(CFAbsoluteTime monotonic) {
    double nowEpochMs = [[NSDate date] timeIntervalSince1970] * 1000.0;
    return nowEpochMs - [NRMAViewContext millisecondsBetween:monotonic and:[NRMAViewContext monotonicNow]];
}

// Only strings and numbers can go in the plist, and one value of any other type would fail the whole
// write: the referrer with it.
static NSDictionary<NSString *, id> *NRMA_PlistSafe(NSDictionary<NSString *, id> *attributes) {
    NSMutableDictionary<NSString *, id> *safe = [NSMutableDictionary dictionaryWithCapacity:attributes.count];
    [attributes enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        if ([key isKindOfClass:[NSString class]]
            && ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]])) {
            safe[key] = value;
        }
    }];
    return safe;
}

#pragma mark - Automatic producers

- (void)transitionToView:(NSString *)name
              instanceId:(NSString *)instanceId
              appearTime:(CFAbsoluteTime)appearTime {
    [self transitionToView:name instanceId:instanceId appearTime:appearTime platform:nil];
}

- (void)transitionToView:(NSString *)name
              instanceId:(NSString *)instanceId
              appearTime:(CFAbsoluteTime)appearTime
                platform:(nullable NSString *)platform {
    [self transitionToView:name
                instanceId:instanceId
                appearTime:appearTime
             loadStartTime:nil
                  platform:platform];
}

- (void)transitionToView:(NSString *)name
              instanceId:(NSString *)instanceId
              appearTime:(CFAbsoluteTime)appearTime
           loadStartTime:(nullable NSNumber *)loadStartTime
                platform:(nullable NSString *)platform {
    if (name.length == 0) { return; }
    os_unfair_lock_lock(&_lock);

    // A manual view this screen replaces has ended its visit, so it is reported here. Before, only the
    // next setCurrentView: (or a background flush that still found it current) did that; an automatic
    // screen overwrote it silently -- the visit was never reported, yet this screen still named it as
    // its previousView, under an id no event carried.
    BOOL closesManualView         = (_currentViewSource == NRMAViewSourceManual && _currentViewName.length > 0
                                     && _currentVisitOpen);
    NSString *manualName          = closesManualView ? _currentViewName : nil;
    NSString *manualInstanceId    = closesManualView ? _currentViewInstanceId : nil;
    CFAbsoluteTime manualAppear   = _currentViewAppearTime;
    NSString *manualReferrer      = closesManualView ? _previousViewName : nil;
    NSString *manualReferrerId    = closesManualView ? _previousViewInstanceId : nil;
    NSString *manualViewClass     = closesManualView ? _currentViewClass : nil;
    NSString *manualUIFramework   = closesManualView ? _currentUIFramework : nil;
    NSDictionary *manualCustom    = closesManualView ? _currentViewCustomAttributes : nil;

    // A view replacing itself (a new instance of the same screen, as SwiftUI produces on a tab
    // switch) keeps the referrer it already had. Shifting it here would make the screen its own
    // previousView, which reads as a navigation from a screen to itself.
    if (![_currentViewName isEqualToString:name]) {
        _previousViewName       = _currentViewName;
        _previousViewInstanceId = _currentViewInstanceId;
    }
    _currentViewName        = [name copy];
    _currentViewInstanceId  = [instanceId copy];
    _currentViewAppearTime  = appearTime;
    // Assigned unconditionally: a transition with no vouched load start must *clear* any start left
    // by the previous view, or marks on this screen would silently measure from the previous one.
    BOOL vouched = loadStartTime && NRMA_IsVouchedLoadStart(loadStartTime.doubleValue, appearTime);
    _currentViewLoadStartTime = vouched ? loadStartTime.doubleValue : 0;
    _currentViewHasLoadStart  = vouched;
    _currentViewSource      = NRMAViewSourceAutomatic;
    _currentVisitOpen       = YES;
    _transitionGeneration++;
    // Automatic producers carry their own class, framework and custom attributes; anything left here
    // belongs to a manual view that is no longer current and must not leak onto this one's event.
    _currentViewClass            = nil;
    _currentUIFramework          = nil;
    _currentViewCustomAttributes = nil;
    _manualOpenVisitEvent        = nil;
    [self pushVisibleViewLocked:name instanceId:instanceId appearTime:appearTime platform:platform];
    os_unfair_lock_unlock(&_lock);
    [self persistCurrentReferrerState];

    if (closesManualView) {
        [self recordMobileView:manualName
                     viewClass:manualViewClass
                   uiFramework:manualUIFramework
                    instanceId:manualInstanceId
                  previousView:manualReferrer
        previousViewInstanceId:manualReferrerId
                   timeVisible:@([NRMAViewContext millisecondsBetween:manualAppear and:appearTime])
                   customAttrs:manualCustom];
    }
}

#pragma mark - Visible-view stack (lock held)

- (void)pushVisibleViewLocked:(NSString *)name
                   instanceId:(NSString *)instanceId
                   appearTime:(CFAbsoluteTime)appearTime
                     platform:(nullable NSString *)platform {
    if (instanceId.length == 0) { return; }

    // A repeated appearance of the same instance replaces the existing entry instead of stacking a
    // duplicate that could later resurface itself.
    [self removeVisibleViewLocked:instanceId];

    NRMAVisibleView *entry = [[NRMAVisibleView alloc] init];
    entry.name       = name;
    entry.instanceId = instanceId;
    entry.platform   = platform;
    entry.appearTime = appearTime;
    [_visibleViews addObject:entry];

    while (_visibleViews.count > kNRMAMaxVisibleViews) {
        [_visibleViews removeObjectAtIndex:0];
    }
}

/// Removes the entry for `instanceId` wherever it sits. Returns NSNotFound if it was not tracked,
/// otherwise the index it occupied, so the caller can tell whether the top changed.
- (NSUInteger)removeVisibleViewLocked:(NSString *)instanceId {
    if (instanceId.length == 0) { return NSNotFound; }
    for (NSUInteger i = 0; i < _visibleViews.count; i++) {
        if ([_visibleViews[i].instanceId isEqualToString:instanceId]) {
            [_visibleViews removeObjectAtIndex:i];
            return i;
        }
    }
    return NSNotFound;
}

#pragma mark - Re-appearance synthesis

- (void)viewDidDisappearNamed:(NSString *)name instanceId:(NSString *)instanceId {
    [self viewDidDisappearNamed:name instanceId:instanceId departure:NRMAViewDepartureUnknown];
}

- (void)viewDidDisappearNamed:(NSString *)name
                   instanceId:(NSString *)instanceId
                    departure:(NRMAViewDeparture)departure {
    if (instanceId.length == 0) { return; }

    os_unfair_lock_lock(&_lock);
    NSUInteger removedIndex = [self removeVisibleViewLocked:instanceId];
    // The visit has sent its event, so a crash from here on must not report it again.
    BOOL closedOpenVisit = (removedIndex != NSNotFound);

    // Backgrounding is not navigation. The view's visit is over, but nothing replaced it: current and
    // previous view are left as they are, so the order in which the producers close their open views
    // cannot make a screen beneath the top one current.
    if (departure == NRMAViewDepartureBackground) {
        if ([_currentViewInstanceId isEqualToString:instanceId]) {
            _currentVisitOpen = NO;
        }
        os_unfair_lock_unlock(&_lock);
        if (closedOpenVisit) { [self persistCurrentReferrerState]; }
        return;
    }

    // After the removal, the departing view was on top precisely when it sat at what is now the end
    // of the array. Anything else means it was buried and nothing was uncovered.
    BOOL wasTop = (removedIndex != NSNotFound && removedIndex == _visibleViews.count);

    BOOL resurfaced = NO;
    NSUInteger generation = _transitionGeneration;
    if (wasTop && departure == NRMAViewDepartureUnknown) {
        resurfaced = [self resurfaceTopAfterDepartureOf:name instanceId:instanceId];
    }
    os_unfair_lock_unlock(&_lock);

    // Captured under the lock and acted on after releasing it: -persistCurrentReferrerState writes
    // to disk, which must not happen while holding this non-recursive lock.
    if (resurfaced || closedOpenVisit) { [self persistCurrentReferrerState]; }

    // A covered view uncovers nothing -- it is still there, underneath whatever covered it, and it
    // remains the referrer for that. A leaving one hands over to whatever the runtime shows next;
    // only if that never announces itself does the screen beneath become current.
    if (!wasTop || departure != NRMAViewDepartureLeaving) { return; }

    NSString *departedName = [name copy];
    NSString *departedInstanceId = [instanceId copy];
    __weak NRMAViewContext *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        NRMAViewContext *strongSelf = weakSelf;
        if (!strongSelf) { return; }
        BOOL didResurface = NO;
        os_unfair_lock_lock(&strongSelf->_lock);
        if (strongSelf->_transitionGeneration == generation) {
            didResurface = [strongSelf resurfaceTopAfterDepartureOf:departedName instanceId:departedInstanceId];
        }
        os_unfair_lock_unlock(&strongSelf->_lock);
        if (didResurface) { [strongSelf persistCurrentReferrerState]; }
    });
}

/// Makes the top of the visible stack current again, after `name` left it. Lock held.
///
/// No event: MobileView is one event per visit, emitted by the producer that owns the view when that
/// view goes away. This observes a screen becoming visible again, not a visit ending, so it has
/// nothing to report -- what it does is keep currentView / previousView truthful, so the *next*
/// view's referrer and any breadcrumb recorded meanwhile name the screen the user is looking at.
///
/// The consequence, accepted deliberately: a SwiftUI view popped back to reports no event for that
/// second visit. SwiftUI does not re-fire its onAppear (the root was never torn down) and its
/// onDisappear already fired, so no producer will ever close it out.
- (BOOL)resurfaceTopAfterDepartureOf:(NSString *)name instanceId:(NSString *)instanceId {
    if (_visibleViews.count == 0 || _currentViewSource != NRMAViewSourceAutomatic) { return NO; }

    NRMAVisibleView *uncovered = _visibleViews.lastObject;
    // Guard against a same-name resurrection (a view replaced by another instance of itself), which
    // would emit an edge from a screen to itself.
    if (uncovered.name.length == 0 || [uncovered.name isEqualToString:name]) { return NO; }

    // The instant the departure was observed. It becomes the appear time of whatever this uncovers,
    // so marks on the resurfaced screen measure from here.
    //
    // How long the departing instance had been on screen is deliberately not consulted: a
    // short-lived appear/disappear pair is reported and synthesized from exactly like any other,
    // with no minimum-dwell threshold suppressing it.
    uncovered.appearTime = [NRMAViewContext monotonicNow];

    _previousViewName       = [name copy];
    _previousViewInstanceId = [instanceId copy];
    _currentViewName        = uncovered.name;
    // The uncovered visit's own id. An entry is on this stack only while its visit is open -- both
    // producers remove it when they close one out -- so this is the id its eventual event carries,
    // and a referrer naming it joins. A fresh UUID here was referenced by the next screen's
    // previousViewInstanceId and by no event at all.
    _currentViewInstanceId  = uncovered.instanceId;
    _currentViewAppearTime  = uncovered.appearTime;
    // A screen resurfacing was never rebuilt, so it has no construction start. Marks on it fall back
    // to the appear time, and it emits no baseline row.
    _currentViewLoadStartTime = 0;
    _currentViewHasLoadStart  = NO;
    _currentViewSource      = NRMAViewSourceAutomatic;
    _currentVisitOpen       = YES;
    return YES;
}

#pragma mark - Manual producer

- (void)beginManualViewLoad {
    if (![NRMAFlags shouldEnableManualMobileViews]) { return; }
    CFAbsoluteTime now = [NRMAViewContext monotonicNow];
    os_unfair_lock_lock(&_lock);
    _pendingManualLoadStart    = now;
    _hasPendingManualLoadStart = YES;
    os_unfair_lock_unlock(&_lock);
}

- (void)setCurrentManualView:(NSString *)name
                   viewClass:(nullable NSString *)viewClass
                 uiFramework:(nullable NSString *)uiFramework
                  attributes:(nullable NSDictionary<NSString *, id> *)attributes {
    if (name.length == 0) { return; }
    CFAbsoluteTime now = [NRMAViewContext monotonicNow];
    NSString *newInstanceId = [[NSUUID UUID] UUIDString];

    // Capture the outgoing (current) view and its referrer, then shift, under one lock.
    os_unfair_lock_lock(&_lock);
    NSString *outgoingName   = _currentViewName;
    NSString *outgoingId     = _currentViewInstanceId;
    CFAbsoluteTime outgoingAppear = _currentViewAppearTime;
    // A manual visit already closed at background was reported then; only an open one is reported here.
    BOOL outgoingWasManual   = (_currentViewSource == NRMAViewSourceManual && _currentVisitOpen);
    NSString *beforeOutgoing = _previousViewName;      // referrer of the outgoing view
    NSString *beforeOutgoingId = _previousViewInstanceId;
    // The outgoing view's own class, framework and attributes, which ride on the event emitted for
    // it below.
    NSString *outgoingClass      = _currentViewClass;
    NSString *outgoingFramework  = _currentUIFramework;
    NSDictionary *outgoingCustom = _currentViewCustomAttributes;

    _previousViewName       = _currentViewName;
    _previousViewInstanceId = _currentViewInstanceId;
    _currentViewName        = [name copy];
    _currentViewInstanceId  = newInstanceId;
    _currentViewAppearTime  = now;
    // Kept until this view is closed out; that is the event they belong on. A view with no class of
    // its own is identified by its name.
    _currentViewClass            = viewClass.length > 0 ? [viewClass copy] : [name copy];
    _currentUIFramework          = [uiFramework copy];
    _currentViewCustomAttributes = [attributes copy];

    BOOL vouched = _hasPendingManualLoadStart && NRMA_IsVouchedLoadStart(_pendingManualLoadStart, now);
    _currentViewLoadStartTime  = vouched ? _pendingManualLoadStart : 0;
    _currentViewHasLoadStart   = vouched;
    _pendingManualLoadStart    = 0;
    _hasPendingManualLoadStart = NO;

    _currentViewSource      = NRMAViewSourceManual;
    _currentVisitOpen       = YES;
    _transitionGeneration++;
    _manualOpenVisitEvent   = nil;
    NSString *storedClass   = _currentViewClass;
    os_unfair_lock_unlock(&_lock);

    // Built outside the lock: it goes through the shared schema in Swift.
    NSDictionary<NSString *, id> *openVisitEvent =
        NRMA_PlistSafe([[NRMAViewContext manualFieldsForView:name
                                                   viewClass:storedClass
                                                 uiFramework:uiFramework
                                                  instanceId:newInstanceId
                                                previousView:outgoingName
                                      previousViewInstanceId:outgoingId
                                                 customAttrs:attributes] eventAttributes]);
    os_unfair_lock_lock(&_lock);
    if ([_currentViewInstanceId isEqualToString:newInstanceId] && _currentVisitOpen) {
        _manualOpenVisitEvent = openVisitEvent;
        _manualAppearEpochMs  = NRMA_EpochMsForMonotonic(now);
    }
    os_unfair_lock_unlock(&_lock);
    [self persistCurrentReferrerState];

    // The only event this call emits: the one for the view being *left*, now that its visit is over
    // and its timeVisibleMs is knowable. The view being set records nothing yet -- it is closed out by
    // the next setCurrentView: or by -flushCurrentManualViewOnBackground.
    //
    // Only if the manual API opened it; auto views close via viewDidDisappear.
    if (outgoingName.length > 0 && outgoingWasManual) {
        double timeVisibleMs = [NRMAViewContext millisecondsBetween:outgoingAppear and:now];
        [self recordMobileView:outgoingName
                     viewClass:outgoingClass
                   uiFramework:outgoingFramework
                    instanceId:outgoingId
                  previousView:beforeOutgoing
        previousViewInstanceId:beforeOutgoingId
                   timeVisible:@(timeVisibleMs)
                   customAttrs:outgoingCustom];
    }

    [[NRMAViewTiming sharedInstance] recordInitialDisplayForCurrentView];
}

- (void)flushCurrentManualViewOnBackground {
    CFAbsoluteTime now = [NRMAViewContext monotonicNow];

    os_unfair_lock_lock(&_lock);
    if (_currentViewSource != NRMAViewSourceManual || _currentViewName.length == 0 || !_currentVisitOpen) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    NSString *name        = _currentViewName;
    NSString *instanceId  = _currentViewInstanceId;
    CFAbsoluteTime appear = _currentViewAppearTime;
    NSString *previous    = _previousViewName;
    NSString *previousId  = _previousViewInstanceId;
    NSString *viewClass   = _currentViewClass;
    NSString *uiFramework = _currentUIFramework;
    NSDictionary *custom  = _currentViewCustomAttributes;

    // The visit is over, but the view is still the one the user left the app on: it stays current, and
    // previous view is untouched. What belonged only to the visit -- its load start, and the class,
    // framework and attributes riding on its event -- goes with it.
    _currentVisitOpen         = NO;
    _manualOpenVisitEvent     = nil;
    _currentViewLoadStartTime = 0;
    _currentViewHasLoadStart  = NO;
    _currentViewClass            = nil;
    _currentUIFramework          = nil;
    _currentViewCustomAttributes = nil;
    os_unfair_lock_unlock(&_lock);

    double timeVisibleMs = [NRMAViewContext millisecondsBetween:appear and:now];
    [self recordMobileView:name
                 viewClass:viewClass
               uiFramework:uiFramework
                instanceId:instanceId
              previousView:previous
    previousViewInstanceId:previousId
               timeVisible:@(timeVisibleMs)
               customAttrs:custom];
    // The visit has sent its event, so a crash in the background must not report it again.
    [self persistCurrentReferrerState];
}

// One manual visit's event, without timeVisibleMs: what -recordMobileView:... sends when the visit
// ends, and what a crash before then reports for it.
+ (NRMAMobileViewFields *)manualFieldsForView:(NSString *)name
                                    viewClass:(nullable NSString *)viewClass
                                  uiFramework:(nullable NSString *)uiFramework
                                   instanceId:(NSString *)instanceId
                                 previousView:(nullable NSString *)previousView
                       previousViewInstanceId:(nullable NSString *)previousViewInstanceId
                                  customAttrs:(nullable NSDictionary<NSString *, id> *)customAttrs {
    NRMAMobileViewFields *fields = [NRMAMobileViewFields new];
    fields.viewName      = name;
    fields.viewClass     = viewClass;
    fields.instanceId    = instanceId ?: @"";
    // Written as declared, but gated by the manual flag rather than by whatever toolkit it names.
    fields.manual        = YES;
    fields.uiFramework   = uiFramework;
    fields.custom        = customAttrs;
    // The manual producer tracks its own navigation, so it names the referrer directly -- and it is
    // the referrer this view was *entered* from, captured when setCurrentView: made it current.
    fields.previousView           = previousView;
    fields.previousViewInstanceId = previousViewInstanceId;
    return fields;
}

// Reports the MobileView for one completed manual visit. The recorder drops reserved keys from
// caller-supplied custom attributes, so the event schema stays stable.
- (void)recordMobileView:(NSString *)name
               viewClass:(nullable NSString *)viewClass
             uiFramework:(nullable NSString *)uiFramework
              instanceId:(NSString *)instanceId
            previousView:(nullable NSString *)previousView
  previousViewInstanceId:(nullable NSString *)previousViewInstanceId
             timeVisible:(nullable NSNumber *)timeVisibleMs
             customAttrs:(nullable NSDictionary<NSString *, id> *)customAttrs {
    NRMAMobileViewFields *fields = [NRMAViewContext manualFieldsForView:name
                                                              viewClass:viewClass
                                                            uiFramework:uiFramework
                                                             instanceId:instanceId
                                                           previousView:previousView
                                                 previousViewInstanceId:previousViewInstanceId
                                                            customAttrs:customAttrs];
    fields.timeVisibleMs = timeVisibleMs;
    [NRMAMobileViewRecorder record:fields];
}

#pragma mark - Referrer accessors

- (NSDictionary<NSString *, id> *)referrerAttributes {
    os_unfair_lock_lock(&_lock);
    NSMutableDictionary<NSString *, id> *attrs = [self referrerAttributesLocked];
    os_unfair_lock_unlock(&_lock);
    return attrs;
}

- (NSMutableDictionary<NSString *, id> *)referrerAttributesLocked {
    NSMutableDictionary<NSString *, id> *attrs = [NSMutableDictionary dictionary];
    if (_currentViewName.length > 0) {
        attrs[kNRAttr_currentView] = _currentViewName;
    }
    if (_currentViewInstanceId.length > 0) {
        attrs[kNRAttr_currentViewId] = _currentViewInstanceId;
    }
    if (_previousViewName.length > 0) {
        attrs[kNRAttr_previousView] = _previousViewName;
    }
    if (_previousViewInstanceId.length > 0) {
        attrs[kNRAttr_previousViewId] = _previousViewInstanceId;
    }
    return attrs;
}

- (NSDictionary<NSString *, id> *)previousViewAttributes {
    NSMutableDictionary<NSString *, id> *attrs = [NSMutableDictionary dictionary];
    os_unfair_lock_lock(&_lock);
    if (_previousViewName.length > 0) {
        attrs[kNRAttr_previousView] = _previousViewName;
    }
    if (_previousViewInstanceId.length > 0) {
        attrs[kNRAttr_previousViewId] = _previousViewInstanceId;
    }
    os_unfair_lock_unlock(&_lock);
    return attrs;
}

+ (nullable NSDictionary<NSString *, id> *)mergeReferrerAttributesInto:(nullable NSDictionary<NSString *, id> *)attributes {
    if (![NRMAFlags shouldEnableAutomaticMobileViews] && ![NRMAFlags shouldEnableManualMobileViews]) {
        return attributes;
    }
    NSDictionary<NSString *, id> *referrer = [[NRMAViewContext sharedInstance] referrerAttributes];
    if (referrer.count == 0) {
        return attributes;
    }
    NSMutableDictionary<NSString *, id> *merged = [NSMutableDictionary dictionaryWithDictionary:attributes ?: @{}];
    [merged addEntriesFromDictionary:referrer];
    return merged;
}

#pragma mark - Crash-time referrer recovery

// Documents, not Caches: the crash report itself lives in Caches, but Caches can be purged before
// the report is ever processed. SessionReplayFrames uses Documents for the same reason -- this file
// has the same survival requirement.
+ (NSString *)persistedReferrerStateFilePath {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *documentsDirectory = paths.firstObject;
    return [documentsDirectory stringByAppendingPathComponent:kNRMA_LastKnownView_fileName];
}

// Called after every transition and every visit that closes, outside the lock: disk I/O must never
// happen while it's held. "Last known", written synchronously on the happy path, is the whole point
// -- there is no crash-time hook that could capture this more precisely without reintroducing the
// signal-handler reentrancy hazard this design exists to avoid.
- (void)persistCurrentReferrerState {
    os_unfair_lock_lock(&_lock);
    NSMutableDictionary<NSString *, id> *state = [self referrerAttributesLocked];
    NSMutableArray<NSDictionary *> *openVisits = [NSMutableArray array];
    for (NRMAVisibleView *entry in _visibleViews) {
        if (entry.openVisitEvent.count == 0) { continue; }
        [openVisits addObject:@{ kNRMA_PersistedVisitEvent: entry.openVisitEvent,
                                 kNRMA_PersistedVisitAppearEpoch: @(entry.appearEpochMs) }];
    }
    if (_currentViewSource == NRMAViewSourceManual && _currentVisitOpen && _manualOpenVisitEvent.count > 0) {
        [openVisits addObject:@{ kNRMA_PersistedVisitEvent: _manualOpenVisitEvent,
                                 kNRMA_PersistedVisitAppearEpoch: @(_manualAppearEpochMs) }];
    }
    os_unfair_lock_unlock(&_lock);

    if (openVisits.count > 0) { state[kNRMA_PersistedOpenVisits] = openVisits; }
    NSString *path = [NRMAViewContext persistedReferrerStateFilePath];
    if (state.count == 0) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        return;
    }
    [state writeToFile:path atomically:YES];
}

- (void)noteOpenVisit:(NSString *)instanceId
           appearTime:(CFAbsoluteTime)appearTime
      eventAttributes:(NSDictionary<NSString *, id> *)eventAttributes {
    if (instanceId.length == 0 || eventAttributes.count == 0) { return; }
    NSDictionary<NSString *, id> *safe = NRMA_PlistSafe(eventAttributes);
    double appearEpochMs = NRMA_EpochMsForMonotonic(appearTime);

    BOOL noted = NO;
    os_unfair_lock_lock(&_lock);
    for (NRMAVisibleView *entry in _visibleViews) {
        if ([entry.instanceId isEqualToString:instanceId]) {
            entry.openVisitEvent = safe;
            entry.appearEpochMs  = appearEpochMs;
            noted = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&_lock);
    if (noted) { [self persistCurrentReferrerState]; }
}

+ (nullable NSDictionary *)persistedState {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:[self persistedReferrerStateFilePath]];
    return [dict isKindOfClass:[NSDictionary class]] ? dict : nil;
}

+ (nullable NSDictionary<NSString *, NSString *> *)persistedReferrerAttributes {
    NSDictionary *state = [self persistedState];
    NSMutableDictionary<NSString *, NSString *> *referrer = [NSMutableDictionary dictionary];
    for (NSString *key in @[ kNRAttr_currentView, kNRAttr_currentViewId,
                             kNRAttr_previousView, kNRAttr_previousViewId ]) {
        id value = state[key];
        if ([value isKindOfClass:[NSString class]] && [value length] > 0) { referrer[key] = value; }
    }
    return referrer.count > 0 ? referrer : nil;
}

+ (NSArray<NSDictionary<NSString *, id> *> *)crashedVisitEventsEndingAt:(double)crashTimeMs
                                                          sessionStartMs:(double)sessionStartMs
                                                       excludingEventsIn:(nullable NSArray *)events {
    if (![NRMAFlags shouldEnableAutomaticMobileViews] && ![NRMAFlags shouldEnableManualMobileViews]) {
        return @[];
    }
    NSArray *openVisits = [self persistedState][kNRMA_PersistedOpenVisits];
    if (![openVisits isKindOfClass:[NSArray class]] || openVisits.count == 0) { return @[]; }

    // A visit can send its event and crash before the file forgets it.
    NSMutableSet<NSString *> *reported = [NSMutableSet set];
    for (NSDictionary *event in events) {
        if ([event isKindOfClass:[NSDictionary class]]
            && [event[kNRMA_RA_eventType] isEqual:kNRMA_RET_mobileView]
            && [event[NRMAMobileViewRecorder.viewInstanceIdAttribute] isKindOfClass:[NSString class]]) {
            [reported addObject:event[NRMAMobileViewRecorder.viewInstanceIdAttribute]];
        }
    }

    NSMutableArray<NSDictionary<NSString *, id> *> *crashed = [NSMutableArray array];
    for (NSDictionary *visit in openVisits) {
        if (![visit isKindOfClass:[NSDictionary class]]) { continue; }
        NSDictionary *attributes = visit[kNRMA_PersistedVisitEvent];
        NSNumber *appearEpochMs  = visit[kNRMA_PersistedVisitAppearEpoch];
        NSString *instanceId     = attributes[NRMAMobileViewRecorder.viewInstanceIdAttribute];
        if (![attributes isKindOfClass:[NSDictionary class]] || ![appearEpochMs isKindOfClass:[NSNumber class]]
            || ![instanceId isKindOfClass:[NSString class]] || [reported containsObject:instanceId]) {
            continue;
        }
        NSMutableDictionary<NSString *, id> *event = [attributes mutableCopy];
        event[kNRMA_RA_eventType]  = kNRMA_RET_mobileView;
        event[kNRMA_RA_timestamp]  = @((long long)crashTimeMs);
        event[NRMAMobileViewRecorder.timeVisibleMsAttribute]    = @(MAX(0.0, crashTimeMs - appearEpochMs.doubleValue));
        if (sessionStartMs > 0) {
            event[kNRMA_RA_sessionElapsedTime] = @(MAX(0.0, (crashTimeMs - sessionStartMs) / 1000.0));
        }
        [crashed addObject:event];
        [reported addObject:instanceId];
    }
    return crashed;
}

+ (void)clearPersistedReferrerAttributes {
    [[NSFileManager defaultManager] removeItemAtPath:[self persistedReferrerStateFilePath] error:nil];
}

#pragma mark - Timing

- (NRMAViewTimingSnapshot *)snapshotForTiming {
    os_unfair_lock_lock(&_lock);
    NSString *name       = _currentViewName;
    NSString *instanceId = _currentViewInstanceId;
    CFAbsoluteTime appear = _currentViewAppearTime;
    CFAbsoluteTime loadStart = _currentViewLoadStartTime;
    BOOL hasLoadStart    = _currentViewHasLoadStart;
    NSString *previous   = _previousViewName;
    // A view whose visit closed at background is still current, but there is no visit left to measure
    // a mark from, and the time since it appeared includes the time in the background.
    BOOL hasCurrent      = (_currentViewName.length > 0 && _currentVisitOpen);

    os_unfair_lock_unlock(&_lock);

    return [[NRMAViewTimingSnapshot alloc] initWithViewName:name
                                            viewInstanceId:instanceId
                                              previousView:previous
                                                appearTime:appear
                                             loadStartTime:loadStart
                                              hasLoadStart:hasLoadStart
                                            hasCurrentView:hasCurrent];
}

+ (double)millisecondsBetween:(CFAbsoluteTime)start and:(CFAbsoluteTime)end {
    double ms = (end - start) * 1000.0;
    return MAX(ms, 0.0);
}

@end
