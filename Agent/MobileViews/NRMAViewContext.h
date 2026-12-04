//
//  NRMAViewContext.h
//  NewRelicAgent
//
//  Thread-safe source of truth for the currently-visible view and the one before it (the
//  "referrer"). All view producers funnel their transitions through here so breadcrumbs and
//  MobileView events can be stamped with a consistent currentView / previousView, regardless
//  of which producer is active. Each producer emits exactly one MobileView event per visit, when
//  the view goes away, and captures the referrer it reads here at appear time -- by emit time the
//  current view is whatever replaced it:
//
//    - Automatic UIViewController swizzling  (NRMAMobileViewTracker, gated by AutomaticViews)
//    - Automatic SwiftUI .NRMobileView       (NRViewModifier, gated by AutomaticViews)
//    - Manual +[NewRelic setCurrentView:]    (gated by ManualViews)
//
//  Copyright © 2024 New Relic. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>

NS_ASSUME_NONNULL_BEGIN

@class NRMAViewTimingSnapshot;

/// Why an automatically tracked view went away. See -viewDidDisappearNamed:instanceId:departure:.
typedef NS_ENUM(NSInteger, NRMAViewDeparture) {
    NRMAViewDepartureUnknown = 0,
    NRMAViewDepartureCovered,
    NRMAViewDepartureLeaving,
    /// The app went to the background with this view on screen. Its visit is over, but nothing
    /// replaced it: whatever was current stays current, so events recorded in the background, and a
    /// crash there, still name the screen the user left the app on.
    NRMAViewDepartureBackground,
};

@interface NRMAViewContext : NSObject

+ (instancetype)sharedInstance;

#pragma mark - Clock

/// The clock every view timestamp must come from: monotonic seconds, unaffected by NTP steps or a
/// user changing the device clock.
///
/// Wall clock (`CFAbsoluteTimeGetCurrent`, `Date()`) is not acceptable for these measurements. A
/// backwards adjustment mid-load yields a negative interval, and because `millisecondsBetween:and:`
/// floors at 0 that surfaces as a *0 ms* load -- a fabricated perfect score, indistinguishable from
/// a real one and silently dragging every percentile computed over the baseline.
///
/// The values are only meaningful as differences within one process: the epoch is process-relative
/// and resets across launches. Nothing persists them (only view names and instance ids are written
/// through to disk), so that is safe.
///
/// Sleep is excluded, which is what the measurements want -- a screen that was visible when the
/// device slept should not report the sleep as time on screen.
+ (CFAbsoluteTime)monotonicNow;

#pragma mark - Automatic producers (UIKit swizzle / SwiftUI modifier)

/// Records that an automatically-tracked view `name` (uniquely identified by `instanceId`, first
/// visible at `appearTime`) is now the current view. The previously-current view becomes the
/// previous view — the referrer for the new view and for breadcrumbs recorded while it is visible.
///
/// Timestamps are monotonic seconds from `+monotonicNow`.
- (void)transitionToView:(NSString *)name
              instanceId:(NSString *)instanceId
              appearTime:(CFAbsoluteTime)appearTime;

/// As above, recording which producer saw the appearance so a synthesized re-appearance can report
/// the same `uiFramework` the original event did.
- (void)transitionToView:(NSString *)name
              instanceId:(NSString *)instanceId
              appearTime:(CFAbsoluteTime)appearTime
                platform:(nullable NSString *)platform;

/// As above, and carries the instant the runtime began building this screen. Prefer this form.
///
/// `loadStartTime` is the shared origin for *both* the agent's `timeToInitialDisplay` baseline and
/// every customer `markViewTiming:` on this view. Anchoring them together is what makes
/// `timeToFullDisplay - timeToInitialDisplay` a valid subtraction: the two series measure from one
/// instant, so the difference is the interval during which the screen looked finished but was not.
/// Anchoring marks at `appearTime` instead makes them *adjacent* to the baseline rather than
/// enclosing it, and the subtraction changes sign depending on the screen.
///
/// Pass nil when the producer cannot vouch for a construction start -- nothing was built (a
/// re-appearance, a tab selection), or the agent started mid-construction. A start more than
/// `kNRMAViewTimingMaxMilliseconds` before `appearTime` is treated as nil. Then no baseline row is
/// emitted and marks fall back to `appearTime` --
/// which also means such a view has no baseline for a mark to be wrongly subtracted from. Whether a
/// given visit had a construction start is recoverable from its `MobileView` event, which carries
/// `loadTimeMs` exactly when one was vouched for.
- (void)transitionToView:(NSString *)name
              instanceId:(NSString *)instanceId
              appearTime:(CFAbsoluteTime)appearTime
           loadStartTime:(nullable NSNumber *)loadStartTime
                platform:(nullable NSString *)platform;

/// Records that an automatically-tracked view instance is no longer visible, and makes whatever it
/// was covering current again.
///
/// SwiftUI is the reason this exists. `onDisappear` fires when a NavigationStack pushes past a
/// view, but popping back to that view does *not* fire its `onAppear` again -- the root was never
/// torn down -- so nothing tells the agent the screen is visible again. Without this, the next
/// screen to appear reports a dismissed sheet as its `previousView`. UIKit does not have the
/// problem (`viewDidAppear:` fires on pop) and is unaffected: a real appearance supersedes whatever
/// this inferred.
///
/// No MobileView event comes out of this. It infers that a screen is visible again, which is not a
/// completed visit, and a completed visit is the only thing MobileView reports. The screen the pop
/// returned to therefore has no event for that second visit -- SwiftUI will not re-fire its
/// onAppear and its onDisappear has already fired, so no producer can close it out.
///
/// `instanceId` identifies which visible lifetime ended, and it is removed from wherever it sits in
/// the stack rather than only from the top. That matters because SwiftUI fires the *incoming*
/// view's `onAppear` before the *outgoing* view's `onDisappear`, so by the time a push is reported
/// the departing view is already buried; and because a pop delivers its disappearances batched and
/// out of order. Only a removal that actually changes the top of the stack synthesizes an event.
- (void)viewDidDisappearNamed:(NSString *)name instanceId:(NSString *)instanceId;

/// The same, for a producer that knows *why* the view went away. A view controller does: and it
/// needs to say so, because it reports viewDidDisappear: before the next screen's viewDidAppear: --
/// the reverse of SwiftUI's order that the method above is built around.
///
///  - `NRMAViewDepartureCovered`: pushed past, or covered by a full-screen presentation or a tab
///    switch. Nothing is uncovered, and the departing view stays the referrer for what appears next.
///  - `NRMAViewDepartureLeaving`: popped or dismissed. What it uncovers becomes current only if no
///    real appearance arrives first -- the uncovered controller's own viewDidAppear: normally follows
///    in the same main-queue turn, and it is the truth.
///  - `NRMAViewDepartureUnknown`: the method above.
///  - `NRMAViewDepartureBackground`: the app was backgrounded. The view leaves the visible stack and,
///    if it was current, its visit is marked closed, but current and previous view are left alone and
///    nothing is uncovered. The order the producers close their views in therefore does not matter.
- (void)viewDidDisappearNamed:(NSString *)name
                   instanceId:(NSString *)instanceId
                    departure:(NRMAViewDeparture)departure;

#pragma mark - Manual producer (+[NewRelic setCurrentView:viewClass:uiFramework:attributes:])

/// Records that construction of the *next* manually-set view starts now, giving manual views the
/// construction-start origin the automatic producers get from `viewDidLoad` / modifier init.
///
/// Manual views have no lifecycle the agent can observe: `setCurrentView:` is called at the moment
/// the screen is already showing, so load start and appear are the same instant and a baseline
/// derived from them would be identically zero. Rather than emit a zero -- which is a real value in
/// every percentile and indistinguishable from an instant load -- the baseline is simply absent for
/// manual views unless the customer marks the start with this method.
///
/// Consumed by the next `setCurrentManualView:viewClass:uiFramework:attributes:`, and vouched for
/// only if that set arrives within `kNRMAViewTimingMaxMilliseconds`. Calling it again before a set
/// replaces the pending start.
- (void)beginManualViewLoad;

/// Sets the current view by name (browser route-change / SPA model). If a manual view is already
/// current, its MobileView event is emitted now -- that visit has just ended, so its `timeVisibleMs`
/// is finally knowable. `name` then becomes current and emits nothing yet; `viewClass`,
/// `uiFramework` and `attributes` are held and ride on its event when the *next* setCurrentView:
/// (or a background flush, or an automatic screen appearing) closes it out. Auto-tracked views that
/// happen to be current are left for their own viewDidDisappear to close.
///
/// A nil or empty `viewClass` reports `name` as the class. A nil or empty `uiFramework` reports
/// "Manual". Either way the event is gated by the manual flag, whatever framework it declares.
- (void)setCurrentManualView:(NSString *)name
                   viewClass:(nullable NSString *)viewClass
                 uiFramework:(nullable NSString *)uiFramework
                  attributes:(nullable NSDictionary<NSString *, id> *)attributes;

/// If the current view was set manually and its visit is open, emits its MobileView event (with
/// timeVisibleMs) and closes the visit. Called on app background so the last manual view produces an
/// event at all -- it is otherwise closed out only by the next setCurrentView:, which may never come.
///
/// The view stays current, under the instance id of the visit just reported: requests, handled
/// exceptions and breadcrumbs recorded in the background, and a crash there, name the screen the user
/// left the app on, and the next screen names it as its previousView. Only the visit is over, so
/// nothing reports it again and a timing mark has no visit to attach to.
///
/// Manual views only. The automatic producers close out their own on-screen views at background --
/// see -[NRMAMobileViewTracker flushOpenVisitsOnBackground] and the SwiftUI modifier -- and unlike
/// them, a manual view is not re-opened on foreground: the agent cannot observe that the customer's
/// screen is still up, only that they last named it. The next setCurrentView: opens the next visit.
- (void)flushCurrentManualViewOnBackground;

#pragma mark - Referrer accessors

/// Attributes for breadcrumbs and other non-view events: currentView, currentViewInstanceId,
/// previousView, previousViewInstanceId (only keys with values are included). Empty if no view is
/// set.
- (NSDictionary<NSString *, id> *)referrerAttributes;

/// Attributes for MobileView events, which already carry the current view as viewName:
/// previousView, previousViewInstanceId (only keys with values are included).
///
/// Read this when a view *appears* and hold the result: a MobileView event is emitted at the end of
/// a visit, by which point the current view is whatever replaced it and this would name the wrong
/// screen.
- (NSDictionary<NSString *, id> *)previousViewAttributes;

/// Merges `referrerAttributes` into `attributes`, agent-owned referrer keys winning over any
/// caller-supplied attribute of the same name. Returns `attributes` unchanged (nil stays nil, never
/// promoted to an empty dictionary) unless at least one Mobile Views flag is enabled and a view is
/// currently set. Shared by every non-view producer §5.5 requires the referrer plumbing for:
/// breadcrumbs, MobileRequest, MobileRequestError, Handled Exceptions, and SessionReplay.
+ (nullable NSDictionary<NSString *, id> *)mergeReferrerAttributesInto:(nullable NSDictionary<NSString *, id> *)attributes;

#pragma mark - Crash-time referrer recovery

/// `referrerAttributes` as of the most recent view transition, read back from disk. Meant for a
/// crash report processed on next launch: the crashed session's in-memory NRMAViewContext state is
/// gone, but this file survives because every transition writes through to it. Nil if nothing was
/// ever persisted (e.g. the app crashed before any view appeared, or the file was already
/// consumed). Read this before calling +clearPersistedReferrerAttributes.
+ (nullable NSDictionary<NSString *, NSString *> *)persistedReferrerAttributes;

/// Keeps the MobileView event the open visit `instanceId` would send if it ended now, without
/// `timeVisibleMs`, in the file +persistedReferrerAttributes reads, so a crash during the visit can
/// still report it (+crashedVisitEventsEndingAt:sessionStartMs:excludingEventsIn:). `appearTime` is
/// when the visit opened, on +monotonicNow's clock. A no-op unless a -transitionToView: call has put
/// `instanceId` on the visible stack; the visit is forgotten when it closes.
- (void)noteOpenVisit:(NSString *)instanceId
           appearTime:(CFAbsoluteTime)appearTime
      eventAttributes:(NSDictionary<NSString *, id> *)eventAttributes;

/// The MobileView events of the visits still open when the app crashed, each ended at the crash:
/// `crashTimeMs` (epoch milliseconds) is its `timestamp` and the end of its `timeVisibleMs`.
/// `sessionStartMs` gives `timeSinceLoad`, and is omitted when not positive. A visit whose
/// `viewInstanceId` already has a MobileView in `events` is left out. Empty when neither Mobile Views
/// flag is on. Reads the same file as +persistedReferrerAttributes.
+ (NSArray<NSDictionary<NSString *, id> *> *)crashedVisitEventsEndingAt:(double)crashTimeMs
                                                          sessionStartMs:(double)sessionStartMs
                                                       excludingEventsIn:(nullable NSArray *)events;

/// Deletes whatever +persistedReferrerAttributes would return. Call once at startup -- after a
/// pending crash has had a chance to read it, if there was one -- so a session that exits cleanly
/// never leaves behind a view that a crash several sessions later would be wrongly attributed to.
+ (void)clearPersistedReferrerAttributes;

#pragma mark - Timing

/// Immutable copy of the current view, both of its timing origins (load start and appear), and its
/// referrer, for MobileViewTiming.
///
/// Exists so timing never emits while holding this class's non-recursive os_unfair_lock: callers
/// take a snapshot, the lock is released here, and only then is an event recorded.
- (NRMAViewTimingSnapshot *)snapshotForTiming;

/// Single seconds → milliseconds conversion, floored at 0. All view timing (loadTimeMs, timeVisibleMs)
/// runs through here so the unit cannot drift between producers. Both arguments must come from
/// `+monotonicNow`; mixing a wall-clock value in is what the flooring would hide.
+ (double)millisecondsBetween:(CFAbsoluteTime)start and:(CFAbsoluteTime)end;

@end

NS_ASSUME_NONNULL_END
