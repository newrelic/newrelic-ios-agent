//
//  NRMAViewTimingTests.swift
//  NewRelicAgent
//
//  Unit tests for NRMAViewTiming — the validation, capping, and attribute-mapping layer behind
//  +[NewRelic markViewTiming:] and +[NewRelic recordViewTiming:milliseconds:].
//
//  These tests drive the decision layer (attributes(forTimingNamed:...)) rather than the emit path,
//  so they need neither a running agent nor a harvester. The emit wrapper on top of it is a single
//  call to NRMobileViewEmitter.emitTiming(_:).
//
//  See docs/superpowers/specs/2026-08-28-mobileview-timing-design.md
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

final class NRMAViewTimingTests: XCTestCase {

    // MARK: - Fake clock

    // Stands in for NRMAViewContext.monotonicNow() so a test can let time pass without sleeping.
    private static var fakeNow: CFAbsoluteTime = 0

    private func useFakeClock(_ start: CFAbsoluteTime) {
        Self.fakeNow = start
        NRMAViewContext.clockOverride = { NRMAViewTimingTests.fakeNow }
    }

    private func restoreClock() {
        NRMAViewContext.clockOverride = nil
    }

    private var timing: NRMAViewTiming!   // fresh instance per test, so cap state never leaks between tests

    override func setUp() {
        super.setUp()
        timing = NRMAViewTiming()
        // Timing rides the MobileViews flags. Most tests need it on.
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
    }

    override func tearDown() {
        restoreClock()
        // Both MobileViews flags are opt-in; restore the default so we don't leak flag state.
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        timing = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func snapshotWithView() -> NRMAViewTimingSnapshot {
        let appear = NRMAViewContext.monotonicNow()
        return NRMAViewTimingSnapshot(viewName: "ProductDetail",
                                      viewInstanceId: "INSTANCE-1",
                                      previousView: "SearchResults",
                                      appearTime: appear,
                                      loadStartTime: appear - 0.300,
                                      hasCurrentView: true)
    }

    /// A view whose producer could not vouch for a construction start: a resurfaced screen, a tab
    /// selection, or a manual view with no beginViewLoad.
    private func snapshotWithViewLackingLoadStart() -> NRMAViewTimingSnapshot {
        NRMAViewTimingSnapshot(viewName: "ProductDetail",
                               viewInstanceId: "INSTANCE-2",
                               previousView: "SearchResults",
                               appearTime: NRMAViewContext.monotonicNow(),
                               loadStartTime: nil,
                               hasCurrentView: true)
    }

    private func snapshotWithoutView() -> NRMAViewTimingSnapshot {
        NRMAViewTimingSnapshot(viewName: nil,
                               viewInstanceId: nil,
                               previousView: nil,
                               appearTime: 0,
                               loadStartTime: nil,
                               hasCurrentView: false)
    }

    // MARK: - Attribute mapping

    // The join to MobileView is the whole point: viewInstanceId must survive onto the timing event.
    func testTimingCarriesViewIdentityAndRoute() {
        let attrs = timing.attributes(forTimingNamed: "timeToFullDisplay",
                                      milliseconds: 842,
                                      snapshot: snapshotWithView(),
                                      agentOwned: false)

        XCTAssertNotNil(attrs, "a valid mark against a current view must produce attributes")
        XCTAssertEqual(attrs?["timingName"] as? String, "timeToFullDisplay")
        XCTAssertEqual(attrs?["durationMs"] as? Double, 842)
        XCTAssertEqual(attrs?["viewName"] as? String, "ProductDetail")
        XCTAssertEqual(attrs?["viewInstanceId"] as? String, "INSTANCE-1",
                       "viewInstanceId is what joins MobileViewTiming back to its MobileView visit")
        XCTAssertEqual(attrs?["previousView"] as? String, "SearchResults",
                       "previousView makes timings queryable by route, not only by destination")
    }

    // A caller-supplied duration with no view current still lands; it is simply unattributed.
    func testTimingWithoutCurrentViewOmitsViewKeys() {
        let attrs = timing.attributes(forTimingNamed: "timeToFirstByte",
                                      milliseconds: 214,
                                      snapshot: snapshotWithoutView(),
                                      agentOwned: false)

        XCTAssertNotNil(attrs, "a caller-supplied duration is valid even with no current view")
        XCTAssertEqual(attrs?["durationMs"] as? Double, 214)
        XCTAssertNil(attrs?["viewName"], "no view is current, so viewName must be absent rather than empty")
        XCTAssertNil(attrs?["viewInstanceId"])
    }

    // MARK: - Reserved names

    // timeToInitialDisplay is the agent's OOTB series; customer writes to it would make it incomparable.
    func testReservedInitialDisplayNameIsRejectedFromPublicAPI() {
        let attrs = timing.attributes(forTimingNamed: "timeToInitialDisplay",
                                      milliseconds: 120,
                                      snapshot: snapshotWithView(),
                                      agentOwned: false)

        XCTAssertNil(attrs, "customers must not be able to write the agent-owned timeToInitialDisplay series")
    }

    func testReservedInitialDisplayNameIsAllowedForAgentOwnedEmission() {
        let attrs = timing.attributes(forTimingNamed: "timeToInitialDisplay",
                                      milliseconds: 120,
                                      snapshot: snapshotWithView(),
                                      agentOwned: true)

        XCTAssertNotNil(attrs, "the agent's own OOTB baseline must be able to use the reserved name")
        XCTAssertEqual(attrs?["timingName"] as? String, "timeToInitialDisplay")
    }

    // MARK: - Name validation

    func testEmptyNameIsRejected() {
        XCTAssertNil(timing.attributes(forTimingNamed: "",
                                       milliseconds: 100,
                                       snapshot: snapshotWithView(),
                                       agentOwned: false))
    }

    func testOverlongNameIsRejected() {
        let tooLong = String(repeating: "x", count: NRMAViewTiming.maxNameLength + 1)

        XCTAssertNil(timing.attributes(forTimingNamed: tooLong,
                                       milliseconds: 100,
                                       snapshot: snapshotWithView(),
                                       agentOwned: false),
                     "names beyond the length limit are rejected to bound attribute cardinality")
    }

    func testNameAtLengthLimitIsAccepted() {
        let atLimit = String(repeating: "x", count: NRMAViewTiming.maxNameLength)

        XCTAssertNotNil(timing.attributes(forTimingNamed: atLimit,
                                          milliseconds: 100,
                                          snapshot: snapshotWithView(),
                                          agentOwned: false),
                        "the limit itself is valid; only names past it are rejected")
    }

    // MARK: - Value validation

    // A single NaN poisons every average() and percentile() computed over the event type.
    func testNaNDurationIsRejected() {
        XCTAssertNil(timing.attributes(forTimingNamed: "timeToFullDisplay",
                                       milliseconds: .nan,
                                       snapshot: snapshotWithView(),
                                       agentOwned: false),
                     "NaN must never reach NRDB: it silently poisons every aggregate over the event type")
    }

    func testInfiniteDurationIsRejected() {
        XCTAssertNil(timing.attributes(forTimingNamed: "timeToFullDisplay",
                                       milliseconds: .infinity,
                                       snapshot: snapshotWithView(),
                                       agentOwned: false))
    }

    func testNegativeDurationIsRejected() {
        XCTAssertNil(timing.attributes(forTimingNamed: "timeToFullDisplay",
                                       milliseconds: -1,
                                       snapshot: snapshotWithView(),
                                       agentOwned: false))
    }

    func testZeroDurationIsAccepted() {
        XCTAssertNotNil(timing.attributes(forTimingNamed: "timeToFullDisplay",
                                          milliseconds: 0,
                                          snapshot: snapshotWithView(),
                                          agentOwned: false),
                        "zero is a legitimate measurement, unlike a negative one")
    }

    // Catches the seconds-passed-where-ms-expected mistake rather than recording a 10-hour view load.
    func testDurationAboveCeilingIsRejected() {
        XCTAssertNil(timing.attributes(forTimingNamed: "timeToFullDisplay",
                                       milliseconds: NRMAViewTiming.maxMilliseconds + 1,
                                       snapshot: snapshotWithView(),
                                       agentOwned: false))
    }

    // MARK: - Per-view-instance cap

    // The default event buffer holds 1000 events; an unguarded mark in cellForRowAt would evict real data.
    func testCustomerTimingsAreCappedPerViewInstance() {
        let snapshot = snapshotWithView()

        for i in 0..<NRMAViewTiming.maxPerViewInstance {
            let attrs = timing.attributes(forTimingNamed: "mark\(i)",
                                          milliseconds: 100,
                                          snapshot: snapshot,
                                          agentOwned: false)
            XCTAssertNotNil(attrs, "mark \(i) is within the cap and must be accepted")
        }

        XCTAssertNil(timing.attributes(forTimingNamed: "oneTooMany",
                                       milliseconds: 100,
                                       snapshot: snapshot,
                                       agentOwned: false),
                     "the mark past the cap must be dropped")
    }

    func testCapIsPerViewInstanceNotGlobal() {
        let first = snapshotWithView()
        for i in 0..<NRMAViewTiming.maxPerViewInstance {
            _ = timing.attributes(forTimingNamed: "mark\(i)",
                                  milliseconds: 100,
                                  snapshot: first,
                                  agentOwned: false)
        }

        let second = NRMAViewTimingSnapshot(viewName: "Checkout",
                                            viewInstanceId: "INSTANCE-2",
                                            previousView: "ProductDetail",
                                            appearTime: NRMAViewContext.monotonicNow(),
                                            loadStartTime: NRMAViewContext.monotonicNow() - 0.100,
                                            hasCurrentView: true)

        XCTAssertNotNil(timing.attributes(forTimingNamed: "timeToFullDisplay",
                                          milliseconds: 100,
                                          snapshot: second,
                                          agentOwned: false),
                        "exhausting one view's cap must not silence the next view the user visits")
    }

    // The OOTB baseline must never be the row that gets dropped.
    func testAgentOwnedTimingIsNotSubjectToCustomerCap() {
        let snapshot = snapshotWithView()
        for i in 0..<NRMAViewTiming.maxPerViewInstance {
            _ = timing.attributes(forTimingNamed: "mark\(i)",
                                  milliseconds: 100,
                                  snapshot: snapshot,
                                  agentOwned: false)
        }

        XCTAssertNotNil(timing.attributes(forTimingNamed: "timeToInitialDisplay",
                                          milliseconds: 120,
                                          snapshot: snapshot,
                                          agentOwned: true),
                        "a customer exhausting the cap must not suppress the agent's own baseline row")
    }

    // MARK: - Unattributed cap

    private func fillCap(for snapshot: NRMAViewTimingSnapshot) {
        for i in 0..<NRMAViewTiming.maxPerViewInstance {
            _ = timing.attributes(forTimingNamed: "mark\(i)",
                                  milliseconds: 100,
                                  snapshot: snapshot,
                                  agentOwned: false)
        }
    }

    func testUnattributedCapReopensOnSessionStart() {
        let snapshot = snapshotWithoutView()
        fillCap(for: snapshot)
        XCTAssertNil(timing.attributes(forTimingNamed: "timeToFirstByte",
                                       milliseconds: 214,
                                       snapshot: snapshot,
                                       agentOwned: false),
                     "precondition: the unattributed bucket is full")

        timing.resetUnattributedCapForNewSession()

        XCTAssertNotNil(timing.attributes(forTimingNamed: "timeToFirstByte",
                                          milliseconds: 214,
                                          snapshot: snapshot,
                                          agentOwned: false),
                        "each session starts with an empty unattributed bucket")
    }

    func testUnattributedCapStaysFullForTheRestOfTheSession() {
        useFakeClock(1000)
        let snapshot = snapshotWithoutView()
        fillCap(for: snapshot)

        Self.fakeNow += 60 * 60   // an hour later, same session

        XCTAssertNil(timing.attributes(forTimingNamed: "timeToFirstByte",
                                       milliseconds: 214,
                                       snapshot: snapshot,
                                       agentOwned: false),
                     "only a session start reopens the unattributed bucket")
    }

    func testUnattributedCapStaysFullAsViewBucketsAreEvicted() {
        let unattributed = snapshotWithoutView()
        fillCap(for: unattributed)

        // Enough view instances to push every older bucket out of cap bookkeeping.
        for i in 0..<100 {
            let visit = NRMAViewTimingSnapshot(viewName: "Feed",
                                               viewInstanceId: "VISIT-\(i)",
                                               previousView: nil,
                                               appearTime: NRMAViewContext.monotonicNow(),
                                               loadStartTime: nil,
                                               hasCurrentView: true)
            _ = timing.attributes(forTimingNamed: "timeToFullDisplay", milliseconds: 100, snapshot: visit, agentOwned: false)
        }

        XCTAssertNil(timing.attributes(forTimingNamed: "timeToFirstByte",
                                       milliseconds: 214,
                                       snapshot: unattributed,
                                       agentOwned: false),
                     "only a session start reopens the unattributed bucket")
    }

    // MARK: - Public API gating

    // markViewTiming measures from the current view's appear time; with no view there is no zero point.
    //
    // NRMAViewContext is a shared singleton, so this drives it to a known state rather than assuming
    // the suite left it empty: setting a manual view makes the context's current view manual whatever
    // it was before, and flushing it closes that view's visit. The view stays current, but a closed
    // visit has no zero point to measure from, so a mark has nothing to attach to. Going through the
    // context directly rather than +[NewRelic setCurrentView:] keeps the test independent of whether an
    // agent is running.
    func testMarkWithNoCurrentViewIsRejected() {
        NRMAViewContext.shared.setCurrentManualView("TransientView", viewClass: nil, uiFramework: nil, attributes: nil)
        NRMAViewContext.shared.flushCurrentManualViewOnBackground()

        XCTAssertFalse(timing.markTiming(named: "timeToFullDisplay"),
                       "with no current view there is no zero point; reporting a wrong number is worse than none")
    }

    func testMarkIsRejectedWhenBothMobileViewFlagsAreDisabled() {
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)

        XCTAssertFalse(timing.markTiming(named: "timeToFullDisplay"),
                       "view timing must be gated by the same flags that gate MobileView collection")
        XCTAssertFalse(timing.recordTiming(named: "timeToFirstByte", milliseconds: 214),
                       "the caller-supplied path must honor the same gate")
    }

    // MARK: - Timing origin: the shared axis

    // The headline property of the whole feature. A mark must be measured from the same instant the
    // baseline is, so it *encloses* the baseline and the difference is the interval during which the
    // screen looked finished but was not. Measured from appear instead, a mark sits *beside* the
    // baseline and the subtraction changes sign depending on how long the screen took to build.
    func testMarkEnclosesTheBaselineRatherThanSittingBesideIt() throws {
        let snapshot = snapshotWithView()                 // load start 300ms before appear
        let markedAt = snapshot.appearTime + 0.500        // marked 500ms after appear

        let mark = timing.milliseconds(forMarkAgainst: snapshot, at: markedAt)
        let loadStart = try XCTUnwrap(snapshot.loadStartTime)
        let baseline = NRMAViewContext.millisecondsBetween(loadStart, and: snapshot.appearTime)

        XCTAssertEqual(baseline, 300.0, accuracy: 1.0, "timeToInitialDisplay is construction → appear")
        XCTAssertEqual(mark, 800.0, accuracy: 1.0,
                       "the mark must span construction → now, not appear → now")
        XCTAssertEqual(mark - baseline, 500.0, accuracy: 1.0,
                       "timeToFullDisplay - timeToInitialDisplay is the post-appear interval")
        XCTAssertGreaterThan(mark, baseline,
                             "a mark can never be shorter than the baseline it encloses")
    }

    // When no construction start exists the mark still lands, but it says so, because a series that
    // silently mixes the two origins understates every appear-anchored row by the build time.
    // With no construction start there is no baseline row for this visit either, so the fallback cannot
    // be silently subtracted from one. Which origin a row used is recoverable from the MobileView appear
    // event for the same viewInstanceId: loadTimeMs is present exactly when a start was vouched for.
    func testMarkWithoutConstructionStartFallsBackToAppear() {
        let snapshot = snapshotWithViewLackingLoadStart()
        let markedAt = snapshot.appearTime + 0.500

        let mark = timing.milliseconds(forMarkAgainst: snapshot, at: markedAt)

        XCTAssertEqual(mark, 500.0, accuracy: 1.0, "with no construction start, appear is the origin")
    }

    // MARK: - Where the construction start comes from

    func testProducerVouchedConstructionStartReachesTheSnapshot() throws {
        let context = NRMAViewContext()
        let appear = NRMAViewContext.monotonicNow()

        context.transition(toView: "ProductDetail",
                           instanceId: "ID-1",
                           appearTime: appear,
                           loadStartTime: appear - 0.250,
                           platform: "UIKit")

        let snapshot = context.snapshotForTiming()
        XCTAssertNotNil(snapshot.loadStartTime)
        let loadStart = try XCTUnwrap(snapshot.loadStartTime)
        XCTAssertEqual(NRMAViewContext.millisecondsBetween(loadStart, and: snapshot.appearTime),
                       250.0, accuracy: 1.0)
    }

    func testTransitionWithNoVouchedStartHasNone() {
        let context = NRMAViewContext()

        context.transition(toView: "ProductDetail",
                           instanceId: "ID-1",
                           appearTime: NRMAViewContext.monotonicNow(),
                           loadStartTime: nil,
                           platform: "UIKit")

        XCTAssertNil(context.snapshotForTiming().loadStartTime,
                       "no vouched start means no baseline row and appear-anchored marks")
    }

    // A controller whose view was loaded long before it appeared -- a preloaded tab -- would otherwise
    // report the whole gap: a baseline above the timing ceiling, which is rejected, and marks that all
    // exceed it too. Past the ceiling the start is not vouched for, so marks fall back to appear.
    func testConstructionStartMoreThanTenMinutesBeforeAppearIsNotVouchedFor() {
        let context = NRMAViewContext()

        context.transition(toView: "ProductDetail",
                           instanceId: "ID-1",
                           appearTime: 1000.0,
                           loadStartTime: 399.999,
                           platform: "UIKit")

        XCTAssertNil(context.snapshotForTiming().loadStartTime)
    }

    // Same boundary as every timing: 600000 ms is accepted, so a baseline at the limit still lands.
    func testConstructionStartExactlyTenMinutesBeforeAppearIsVouchedFor() {
        let context = NRMAViewContext()

        context.transition(toView: "ProductDetail",
                           instanceId: "ID-1",
                           appearTime: 1000.0,
                           loadStartTime: 400.0,
                           platform: "UIKit")

        XCTAssertNotNil(context.snapshotForTiming().loadStartTime)
    }

    // The leak this guards against would be silent and wrong in the worst way: marks on a screen with no
    // construction start would be measured from whenever the *previous* screen started building.
    func testTransitionWithNoVouchedStartDoesNotInheritThePreviousViewsStart() {
        let context = NRMAViewContext()
        let first = NRMAViewContext.monotonicNow()

        context.transition(toView: "SearchResults",
                           instanceId: "ID-1",
                           appearTime: first,
                           loadStartTime: first - 0.400,
                           platform: "UIKit")
        context.transition(toView: "ProductDetail",
                           instanceId: "ID-2",
                           appearTime: first + 0.100,
                           loadStartTime: nil,
                           platform: "UIKit")

        XCTAssertNil(context.snapshotForTiming().loadStartTime,
                       "a view with no construction start must not adopt the previous view's")
    }

    // MARK: - Manual views

    func testManualViewHasNoConstructionStartWithoutBeginViewLoad() {
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        let context = NRMAViewContext()

        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        XCTAssertNil(context.snapshotForTiming().loadStartTime,
                       "setCurrentView: is called once the screen is already up, so load start and "
                       + "appear coincide; a zero baseline is a real value in every percentile")
    }

    func testBeginViewLoadGivesAManualViewAConstructionStart() throws {
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        let context = NRMAViewContext()

        context.beginManualViewLoad()
        Thread.sleep(forTimeInterval: 0.050)
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        let snapshot = context.snapshotForTiming()
        XCTAssertNotNil(snapshot.loadStartTime, "beginViewLoad is how a manual view earns a baseline")
        let loadStart = try XCTUnwrap(snapshot.loadStartTime)
        XCTAssertGreaterThan(NRMAViewContext.millisecondsBetween(loadStart, and: snapshot.appearTime),
                             40.0, "the baseline must span the declared load, not be a zero placeholder")
    }

    func testBeginViewLoadIsConsumedAfterAMultiSecondLoad() throws {
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        let context = NRMAViewContext()
        useFakeClock(1000)

        context.beginManualViewLoad()
        Self.fakeNow += 6.0   // a six-second load
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        let snapshot = context.snapshotForTiming()
        XCTAssertNotNil(snapshot.loadStartTime, "the next setCurrentView: consumes the declared start")
        let loadStart = try XCTUnwrap(snapshot.loadStartTime)
        XCTAssertEqual(NRMAViewContext.millisecondsBetween(loadStart, and: snapshot.appearTime),
                       6000.0, accuracy: 1.0)
    }

    func testBeginViewLoadMoreThanTenMinutesBeforeTheSetIsNotVouchedFor() {
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        let context = NRMAViewContext()
        useFakeClock(1000)

        context.beginManualViewLoad()
        Self.fakeNow += 600.001
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        XCTAssertNil(context.snapshotForTiming().loadStartTime)
    }

    func testBeginViewLoadIsIgnoredWhenManualViewsAreDisabled() {
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        let context = NRMAViewContext()

        context.beginManualViewLoad()
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        context.setCurrentManualView("Checkout", viewClass: nil, uiFramework: nil, attributes: nil)

        XCTAssertNil(context.snapshotForTiming().loadStartTime,
                       "a start recorded while the feature was off must not be consumed later")
    }
}
