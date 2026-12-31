//
//  NRMAViewTimingTests.swift
//  NewRelicAgent
//
//  NRMAViewTiming: validation, capping and attribute mapping behind +[NewRelic markViewTiming:] and
//  +[NewRelic recordViewTiming:milliseconds:]. Tests drive attributes(forTimingNamed:...) directly, so
//  need no running agent or harvester; the emit path on top is one NRMobileViewEmitter.emitTiming(_:) call.
//
//  See docs/specs/2026-09-02-mobile-views-idd.md
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

final class NRMAViewTimingTests: XCTestCase {

    // MARK: - Fake clock

    // Stands in for NRMAViewContext.monotonicNow() so time can pass without sleeping.
    private static var fakeNow: CFAbsoluteTime = 0

    private func useFakeClock(_ start: CFAbsoluteTime) {
        Self.fakeNow = start
        NRMAViewContext.clockOverride = { NRMAViewTimingTests.fakeNow }
    }

    private func restoreClock() {
        NRMAViewContext.clockOverride = nil
    }

    private var timing: NRMAViewTiming!   // fresh per test so cap state never leaks

    override func setUp() {
        super.setUp()
        timing = NRMAViewTiming()
        // Timing is gated by the MobileViews flags.
        NewRelic.enableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
    }

    override func tearDown() {
        restoreClock()
        // Both flags are opt-in; restore the default.
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_AutomaticMobileViews)
        NewRelic.disableFeatures(NRMAFeatureFlags.NRFeatureFlag_ManualMobileViews)
        timing = nil
        super.tearDown()
    }

    // MARK: - Helpers

    /// A customer (non-agent-owned) timing against `snapshot`, defaulting to `snapshotWithView()`.
    private func attributes(_ name: String, ms: Double, snapshot: NRMAViewTimingSnapshot? = nil,
                       agentOwned: Bool = false) -> [String: Any]? {
        timing.attributes(forTimingNamed: name, milliseconds: ms,
                          snapshot: snapshot ?? snapshotWithView(), agentOwned: agentOwned)
    }

    /// Records `maxPerViewInstance` customer timings against `snapshot`.
    private func fillCap(for snapshot: NRMAViewTimingSnapshot) {
        for i in 0..<NRMAViewTiming.maxPerViewInstance {
            _ = attributes("mark\(i)", ms: 100, snapshot: snapshot)
        }
    }

    private func snapshotWithView() -> NRMAViewTimingSnapshot {
        let appear = NRMAViewContext.monotonicNow()
        return NRMAViewTimingSnapshot(viewName: "ProductDetail",
                                      viewInstanceId: "INSTANCE-1",
                                      previousView: "SearchResults",
                                      appearTime: appear,
                                      loadStartTime: appear - 0.300,
                                      hasCurrentView: true)
    }

    /// No vouched construction start: a resurfaced screen, a tab selection, or a manual view with no
    /// beginViewLoad.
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

    func testTimingCarriesViewIdentityAndRoute() {
        let attrs = attributes("timeToFullDisplay", ms: 842)

        XCTAssertNotNil(attrs, "a valid mark against a current view must produce attributes")
        XCTAssertEqual(attrs?["timingName"] as? String, "timeToFullDisplay")
        XCTAssertEqual(attrs?["durationMs"] as? Double, 842)
        XCTAssertEqual(attrs?["viewName"] as? String, "ProductDetail")
        XCTAssertEqual(attrs?["viewInstanceId"] as? String, "INSTANCE-1",
                       "viewInstanceId is what joins MobileViewTiming back to its MobileView visit")
        XCTAssertEqual(attrs?["previousView"] as? String, "SearchResults",
                       "previousView makes timings queryable by route, not only by destination")
    }

    func testTimingWithoutCurrentViewOmitsViewKeys() {
        let attrs = attributes("timeToFirstByte", ms: 214, snapshot: snapshotWithoutView())

        XCTAssertNotNil(attrs, "a caller-supplied duration is valid even with no current view")
        XCTAssertEqual(attrs?["durationMs"] as? Double, 214)
        XCTAssertNil(attrs?["viewName"], "no view is current, so viewName must be absent rather than empty")
        XCTAssertNil(attrs?["viewInstanceId"])
    }

    // MARK: - Reserved names

    func testReservedInitialDisplayNameIsRejectedFromPublicAPI() {
        XCTAssertNil(attributes("timeToInitialDisplay", ms: 120),
                     "customers must not be able to write the agent-owned timeToInitialDisplay series")
    }

    func testReservedInitialDisplayNameIsAllowedForAgentOwnedEmission() {
        let attrs = attributes("timeToInitialDisplay", ms: 120, agentOwned: true)

        XCTAssertNotNil(attrs, "the agent's own OOTB baseline must be able to use the reserved name")
        XCTAssertEqual(attrs?["timingName"] as? String, "timeToInitialDisplay")
    }

    // MARK: - Standard names (IDD §6.3)

    func testStandardNameConstantsMatchTheCrossPlatformStringsAndAreAccepted() {
        // Every agent sends these exact strings; a changed value splits the cross-platform series.
        let expected = [(NRMAViewTimingNameTimeToFullDisplay, "timeToFullDisplay"),
                        (NRMAViewTimingNameTimeToInteractive, "timeToInteractive"),
                        (NRMAViewTimingNameLoadMore, "loadMore")]

        for (constant, value) in expected {
            XCTAssertEqual(constant, value)
            XCTAssertEqual(attributes(constant, ms: 100)?["timingName"] as? String, value,
                           "standard names are not reserved: customers record them")
        }
    }

    // MARK: - Name validation

    func testEmptyNameIsRejected() {
        XCTAssertNil(attributes("", ms: 100))
    }

    func testOverlongNameIsRejected() {
        let tooLong = String(repeating: "x", count: NRMAViewTiming.maxNameLength + 1)

        XCTAssertNil(attributes(tooLong, ms: 100),
                     "names beyond the length limit are rejected to bound attribute cardinality")
    }

    func testNameAtLengthLimitIsAccepted() {
        let atLimit = String(repeating: "x", count: NRMAViewTiming.maxNameLength)

        XCTAssertNotNil(attributes(atLimit, ms: 100),
                        "the limit itself is valid; only names past it are rejected")
    }

    // MARK: - Value validation

    func testNaNDurationIsRejected() {
        XCTAssertNil(attributes("timeToFullDisplay", ms: .nan),
                     "NaN must never reach NRDB: it silently poisons every aggregate over the event type")
    }

    func testInfiniteDurationIsRejected() {
        XCTAssertNil(attributes("timeToFullDisplay", ms: .infinity))
    }

    func testNegativeDurationIsRejected() {
        XCTAssertNil(attributes("timeToFullDisplay", ms: -1))
    }

    func testZeroDurationIsAccepted() {
        XCTAssertNotNil(attributes("timeToFullDisplay", ms: 0),
                        "zero is a legitimate measurement, unlike a negative one")
    }

    // The 10-minute ceiling rejects unit mistakes rather than recording a 10-hour view load.
    func testDurationAboveCeilingIsRejected() {
        XCTAssertNil(attributes("timeToFullDisplay", ms: NRMAViewTiming.maxMilliseconds + 1))
    }

    // MARK: - Per-view-instance cap
    //
    // The default event buffer holds 1000 events; an unguarded mark in cellForRowAt would evict real data.

    func testCustomerTimingsAreCappedPerViewInstance() {
        let snapshot = snapshotWithView()

        for i in 0..<NRMAViewTiming.maxPerViewInstance {
            XCTAssertNotNil(attributes("mark\(i)", ms: 100, snapshot: snapshot),
                            "mark \(i) is within the cap and must be accepted")
        }

        XCTAssertNil(attributes("oneTooMany", ms: 100, snapshot: snapshot),
                     "the mark past the cap must be dropped")
    }

    func testCapIsPerViewInstanceNotGlobal() {
        fillCap(for: snapshotWithView())

        let second = NRMAViewTimingSnapshot(viewName: "Checkout",
                                            viewInstanceId: "INSTANCE-2",
                                            previousView: "ProductDetail",
                                            appearTime: NRMAViewContext.monotonicNow(),
                                            loadStartTime: NRMAViewContext.monotonicNow() - 0.100,
                                            hasCurrentView: true)

        XCTAssertNotNil(attributes("timeToFullDisplay", ms: 100, snapshot: second),
                        "exhausting one view's cap must not silence the next view the user visits")
    }

    func testAgentOwnedTimingIsNotSubjectToCustomerCap() {
        let snapshot = snapshotWithView()
        fillCap(for: snapshot)

        XCTAssertNotNil(attributes("timeToInitialDisplay", ms: 120, snapshot: snapshot, agentOwned: true),
                        "a customer exhausting the cap must not suppress the agent's own baseline row")
    }

    // MARK: - Unattributed cap (only a session start reopens it)

    func testUnattributedCapReopensOnSessionStart() {
        let snapshot = snapshotWithoutView()
        fillCap(for: snapshot)
        XCTAssertNil(attributes("timeToFirstByte", ms: 214, snapshot: snapshot),
                     "precondition: the unattributed bucket is full")

        timing.resetUnattributedCapForNewSession()

        XCTAssertNotNil(attributes("timeToFirstByte", ms: 214, snapshot: snapshot),
                        "each session starts with an empty unattributed bucket")
    }

    func testUnattributedCapStaysFullForTheRestOfTheSession() {
        useFakeClock(1000)
        let snapshot = snapshotWithoutView()
        fillCap(for: snapshot)

        Self.fakeNow += 60 * 60   // an hour later, same session

        XCTAssertNil(attributes("timeToFirstByte", ms: 214, snapshot: snapshot),
                     "only a session start reopens the unattributed bucket")
    }

    func testUnattributedCapStaysFullAsViewBucketsAreEvicted() {
        let unattributed = snapshotWithoutView()
        fillCap(for: unattributed)

        // More visits than the tracked-bucket limit, so every older view bucket is evicted.
        for i in 0..<100 {
            let visit = NRMAViewTimingSnapshot(viewName: "Feed",
                                               viewInstanceId: "VISIT-\(i)",
                                               previousView: nil,
                                               appearTime: NRMAViewContext.monotonicNow(),
                                               loadStartTime: nil,
                                               hasCurrentView: true)
            _ = attributes("timeToFullDisplay", ms: 100, snapshot: visit)
        }

        XCTAssertNil(attributes("timeToFirstByte", ms: 214, snapshot: unattributed),
                     "only a session start reopens the unattributed bucket")
    }

    // MARK: - Public API gating

    // NRMAViewContext is a shared singleton, so force a known state: set a manual view, then flush it.
    // The view stays current but its visit is closed, leaving no zero point to mark from. Uses the
    // context directly, not +[NewRelic setCurrentView:], so no running agent is needed.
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

    // The feature's headline property: a mark is measured from the baseline's origin, so it encloses
    // the baseline and the difference is the time the screen looked done but was not. Measured from
    // appear, the subtraction would change sign with build time.
    func testMarkEnclosesTheBaselineRatherThanSittingBesideIt() throws {
        let snapshot = snapshotWithView()                 // load start 300ms before appear
        let markedAt = snapshot.appearTime + 0.500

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

    // Such a visit has no baseline row to be wrongly subtracted from, and the origin is recoverable:
    // the visit's MobileView event has loadTimeMs exactly when a start was vouched for.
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

    // A view loaded long before it appeared (a preloaded tab) would report the whole gap, so its
    // baseline and every mark would exceed the ceiling and be rejected. Past the ceiling the start is
    // not vouched for and marks fall back to appear.
    func testConstructionStartMoreThanTenMinutesBeforeAppearIsNotVouchedFor() {
        let context = NRMAViewContext()

        context.transition(toView: "ProductDetail",
                           instanceId: "ID-1",
                           appearTime: 1000.0,
                           loadStartTime: 399.999,
                           platform: "UIKit")

        XCTAssertNil(context.snapshotForTiming().loadStartTime)
    }

    // Same boundary as every timing: exactly 600000 ms is accepted.
    func testConstructionStartExactlyTenMinutesBeforeAppearIsVouchedFor() {
        let context = NRMAViewContext()

        context.transition(toView: "ProductDetail",
                           instanceId: "ID-1",
                           appearTime: 1000.0,
                           loadStartTime: 400.0,
                           platform: "UIKit")

        XCTAssertNotNil(context.snapshotForTiming().loadStartTime)
    }

    // A leak would silently measure marks from when the previous screen started building.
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
        let loadStart = try XCTUnwrap(snapshot.loadStartTime, "beginViewLoad is how a manual view earns a baseline")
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
        let loadStart = try XCTUnwrap(snapshot.loadStartTime, "the next setCurrentView: consumes the declared start")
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
