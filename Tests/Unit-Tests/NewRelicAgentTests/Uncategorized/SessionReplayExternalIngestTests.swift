//
//  SessionReplayExternalIngestTests.swift
//  NewRelicAgent
//
//  Copyright © 2026 New Relic. All rights reserved.
//
//  The manager uploading rrweb events from an external replay source with its own replay:
//  at the regular harvest, at pause and at session end, with native capture suppressed.
//

import XCTest
@testable import NewRelic

/// Files external events under a session the test can change.
private final class SessionSwitchingManager: SessionReplayManager {
    var sessionId = "session-a-\(UUID().uuidString)"

    override func currentSessionId() -> String {
        return sessionId
    }
}

final class SessionReplayExternalIngestTests: XCTestCase {
    private var reporter: CapturingSessionReplayReporter!
    private var manager: SessionReplayManager!

    override func setUp() {
        super.setUp()
        reporter = CapturingSessionReplayReporter(applicationToken: "test-token", url: "mobile-collector.newrelic.com" as NSString)
        manager = SessionReplayManager(reporter: reporter, url: "mobile-collector.newrelic.com" as NSString)
        manager.externalCaptureSource = true
        manager.start(with: .full)
        drain()
    }

    override func tearDown() {
        manager.stop()
        manager.clearAllData()
        drain()
        super.tearDown()
    }

    // isManuallyActive() runs a replay-queue sync, so everything queued before it has run.
    private func drain() {
        _ = manager.isManuallyActive()
    }

    private func record(_ events: String...) {
        manager.recordExternalEvents(rrwebBatch(events))
        drain()
    }

    private func uploadedTimestamps(_ index: Int) throws -> [Int] {
        let payload = try gunzipForTests(reporter.uploads[index].sessionReplayFramesData)
        let events = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [[String: Any]])
        return events.map { ($0["timestamp"] as? Int) ?? -1 }
    }

    private func request(for upload: SessionReplayData) -> CapturingSessionReplayReporter.Request? {
        return reporter.requests[upload.url]
    }

    /// Looks through Documents/SessionReplayFrames/*/frame_*.json for a file that starts with the event.
    private func batchFileExists(startingWith event: String) throws -> Bool {
        let frames = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SessionReplayFrames")
        for folder in try FileManager.default.contentsOfDirectory(at: frames, includingPropertiesForKeys: nil) {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.lastPathComponent.hasPrefix("frame_") && file.pathExtension == "json" {
                if let contents = try? String(contentsOf: file), contents.hasPrefix("[" + event) {
                    return true
                }
            }
        }
        return false
    }

    func testRegularHarvestUploadsEverything() throws {
        record(rrwebEvent(4, 1), rrwebEvent(2, 1), rrwebEvent(3, 2))
        record(rrwebEvent(4, 3), rrwebEvent(2, 3))
        manager.harvest(); drain()
        XCTAssertEqual(reporter.uploads.count, 1)
        XCTAssertEqual(try uploadedTimestamps(0), [1, 1, 2, 3, 3])
        let request = try XCTUnwrap(request(for: reporter.uploads[0]))
        XCTAssertTrue(request.isFirstChunk)
        XCTAssertEqual(request.firstTimestamp, 1)
        XCTAssertEqual(request.lastTimestamp, 3)
    }

    func testLaterUploadsAreNotFirstChunk() throws {
        record(rrwebEvent(4, 1), rrwebEvent(2, 1)); record(rrwebEvent(4, 3), rrwebEvent(2, 3))
        manager.harvest(); drain()
        record(rrwebEvent(3, 5))
        manager.harvest(); drain()
        XCTAssertEqual(try uploadedTimestamps(0), [1, 1, 3, 3])
        XCTAssertEqual(try uploadedTimestamps(1), [5])
        XCTAssertEqual(request(for: reporter.uploads[1])?.isFirstChunk, false)
    }

    func testUploadsSayWhetherTheyHoldAMeta() {
        record(rrwebEvent(4, 1), rrwebEvent(2, 1))
        manager.harvest(); drain()
        record(rrwebEvent(3, 2))
        manager.harvest(); drain()
        XCTAssertEqual(reporter.uploads.map { request(for: $0)?.hasMeta }, [true, false])
    }

    func testEventsAfterAHarvestAreKeptWithoutANewMeta() throws {
        record(rrwebEvent(4, 1), rrwebEvent(2, 1))
        manager.harvest(); drain()
        record(rrwebEvent(3, 2))
        XCTAssertTrue(try batchFileExists(startingWith: rrwebEvent(3, 2)))
    }

    func testPauseFlushesEverythingAndRecordNeedsANewMeta() throws {
        record(rrwebEvent(4, 1), rrwebEvent(2, 1), rrwebEvent(3, 2)); record(rrwebEvent(4, 3), rrwebEvent(2, 3))
        XCTAssertTrue(manager.manualPauseReplay())
        XCTAssertEqual(try uploadedTimestamps(0), [1, 1, 2, 3, 3])
        XCTAssertTrue(manager.manualRecordReplay()); drain()
        record(rrwebEvent(3, 4))
        manager.harvest(final: true); drain()
        XCTAssertEqual(reporter.uploads.count, 1)
    }

    func testSessionEndFlushesAndTheNextSessionStartsFirstChunk() throws {
        record(rrwebEvent(4, 1), rrwebEvent(2, 1)); record(rrwebEvent(4, 3), rrwebEvent(2, 3))
        manager.endSession(); drain()
        XCTAssertEqual(try uploadedTimestamps(0), [1, 1, 3, 3])
        manager.start(with: .full); drain()
        record(rrwebEvent(3, 6))                                     // a late diff from the old screen
        record(rrwebEvent(4, 7), rrwebEvent(2, 7)); record(rrwebEvent(4, 8), rrwebEvent(2, 8))
        manager.harvest(); drain()
        XCTAssertEqual(try uploadedTimestamps(1), [7, 7, 8, 8])      // the new session starts at its own Meta
        XCTAssertEqual(request(for: reporter.uploads[1])?.isFirstChunk, true)
    }

    // A reconnect can stop capture, and the session can then change without endSession, so replay
    // starts again with the earlier session's batches still buffered.
    func testAnEarlierSessionsEventsArentUploadedWithTheNextSession() throws {
        let switching = SessionSwitchingManager(reporter: reporter, url: "mobile-collector.newrelic.com" as NSString)
        switching.externalCaptureSource = true
        switching.start(with: .full)
        switching.recordExternalEvents(rrwebBatch([rrwebEvent(4, 1), rrwebEvent(2, 1)]))
        switching.recordExternalEvents(rrwebBatch([rrwebEvent(4, 2), rrwebEvent(2, 2)]))
        switching.stop()
        let earlierSession = switching.sessionId
        switching.sessionId = "session-b-\(UUID().uuidString)"
        switching.start(with: .full)
        switching.recordExternalEvents(rrwebBatch([rrwebEvent(4, 5), rrwebEvent(2, 5)]))
        switching.recordExternalEvents(rrwebBatch([rrwebEvent(4, 6), rrwebEvent(2, 6)]))
        switching.harvest()
        switching.stop()
        XCTAssertEqual(try uploadedTimestamps(0), [5, 5, 6, 6])
        // The earlier session's events stay on disk, for the next launch's recovery under their own URL file.
        let frames = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SessionReplayFrames")
        XCTAssertTrue(FileManager.default.fileExists(atPath: frames.appendingPathComponent("\(earlierSession)/frame_0.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: frames.appendingPathComponent("\(earlierSession)_upload_url.txt").path))
    }

    func testBatchQueuedAfterTheSessionEndedIsDropped() {
        manager.endSession(); drain()
        record(rrwebEvent(4, 1), rrwebEvent(2, 1))
        manager.start(with: .full); drain()
        manager.harvest(final: true); drain()
        XCTAssertTrue(reporter.uploads.isEmpty)
    }

    func testWithoutSuppressionExternalEventsAreIgnored() {
        let native = SessionReplayManager(reporter: reporter, url: "mobile-collector.newrelic.com" as NSString)
        native.start(with: .full); _ = native.isManuallyActive()
        native.recordExternalEvents(rrwebBatch([rrwebEvent(4, 1), rrwebEvent(2, 1)]))
        _ = native.isManuallyActive()
        // Storing a batch builds its crash-recovery URL file, which asks the reporter for a URL.
        XCTAssertTrue(reporter.requests.isEmpty, "nothing was stored")
        native.harvest(final: true); _ = native.isManuallyActive()
        native.stop()
        XCTAssertTrue(reporter.uploads.isEmpty)
    }

    func testInvalidBatchWritesNothing() {
        manager.recordExternalEvents("not json"); drain()
        manager.harvest(final: true); drain()
        XCTAssertTrue(reporter.uploads.isEmpty)
    }

    // MARK: - Error mode

    private func startInErrorMode() {
        manager.stop(); manager.start(with: .error); drain()
    }

    /// Whether Documents/SessionReplayFrames/<path> exists.
    private func framesFileExists(_ path: String) -> Bool {
        let frames = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SessionReplayFrames")
        return FileManager.default.fileExists(atPath: frames.appendingPathComponent(path).path)
    }

    func testErrorModeBuffersWithoutUploading() {
        startInErrorMode()
        record(rrwebEvent(4, 1), rrwebEvent(2, 1))
        manager.harvest(); drain()
        XCTAssertTrue(reporter.uploads.isEmpty)
    }

    func testAnErrorUploadsTheWindowAtTheNextHarvest() throws {
        startInErrorMode()
        record(rrwebEvent(4, 0), rrwebEvent(2, 0))
        record(rrwebEvent(4, 10_000), rrwebEvent(2, 10_000))
        record(rrwebEvent(3, 20_000))
        record(rrwebEvent(4, 26_000), rrwebEvent(2, 26_000))
        record(rrwebEvent(3, 30_000))
        manager.onError(nil); drain(); manager.harvest(); drain()
        let window = try XCTUnwrap(reporter.uploads.first, "the window uploads at the first harvest after the error")
        XCTAssertEqual(try uploadedTimestamps(0), [10_000, 10_000, 20_000, 26_000, 26_000, 30_000])
        XCTAssertEqual(request(for: window)?.isFirstChunk, true)
        record(rrwebEvent(3, 31_000)); manager.harvest(); drain()
        XCTAssertEqual(reporter.uploads.count, 2)
        XCTAssertEqual(try uploadedTimestamps(1), [31_000])
    }

    // The crash handler reads the marker at the next launch: uploads after a crash, clears otherwise.
    func testErrorModeWritesTheMarkerAndAnErrorRemovesIt() {
        startInErrorMode()
        record(rrwebEvent(4, 1), rrwebEvent(2, 1))
        XCTAssertTrue(framesFileExists(".errorMode"))
        manager.onError(nil); drain()
        XCTAssertFalse(framesFileExists(".errorMode"))
    }

    func testSessionEndInErrorModeDeletesTheWindow() {
        startInErrorMode()
        record(rrwebEvent(4, 1), rrwebEvent(2, 1))
        let session = manager.currentSessionId()
        XCTAssertTrue(framesFileExists("\(session)/frame_0.json"))
        manager.endSession(); drain()
        XCTAssertTrue(reporter.uploads.isEmpty)
        XCTAssertFalse(framesFileExists("\(session)/frame_0.json"))
        XCTAssertFalse(framesFileExists("\(session)_upload_url.txt"))
    }

    // A quick background bounce keeps the mode and changes the session without a session end.
    func testASessionChangeInErrorModeDeletesTheEarlierWindow() {
        let switching = SessionSwitchingManager(reporter: reporter, url: "mobile-collector.newrelic.com" as NSString)
        switching.externalCaptureSource = true
        switching.start(with: .error)
        switching.recordExternalEvents(rrwebBatch([rrwebEvent(4, 1), rrwebEvent(2, 1)]))
        _ = switching.isManuallyActive()
        let earlierSession = switching.sessionId
        XCTAssertTrue(framesFileExists("\(earlierSession)/frame_0.json"))
        switching.sessionId = "session-b-\(UUID().uuidString)"
        switching.recordExternalEvents(rrwebBatch([rrwebEvent(4, 2), rrwebEvent(2, 2)]))
        _ = switching.isManuallyActive()
        switching.stop()
        XCTAssertFalse(framesFileExists("\(earlierSession)/frame_0.json"))
        XCTAssertFalse(framesFileExists("\(earlierSession)_upload_url.txt"))
        XCTAssertTrue(framesFileExists("\(switching.sessionId)/frame_0.json"))
    }

    // Native capture's start drops its buffered frames, so a window from before a pause never uploads.
    func testRecordingAfterAPauseInErrorModeDropsTheWindow() throws {
        startInErrorMode()
        record(rrwebEvent(4, 1), rrwebEvent(2, 1))
        let session = manager.currentSessionId()
        _ = manager.manualPauseReplay()
        XCTAssertTrue(framesFileExists("\(session)/frame_0.json"))   // kept while paused, for a crash
        _ = manager.manualRecordReplay(); drain()
        XCTAssertFalse(framesFileExists("\(session)/frame_0.json"))
        record(rrwebEvent(3, 2))                                      // the stream starts again at a Meta
        record(rrwebEvent(4, 3), rrwebEvent(2, 3))
        manager.harvest(); drain()
        XCTAssertEqual(reporter.uploads.count, 1)
        XCTAssertEqual(try uploadedTimestamps(0), [3, 3])
    }

    func testAnErrorInANewSessionDeletesTheEarlierWindow() {
        let switching = SessionSwitchingManager(reporter: reporter, url: "mobile-collector.newrelic.com" as NSString)
        switching.externalCaptureSource = true
        switching.start(with: .error)
        switching.recordExternalEvents(rrwebBatch([rrwebEvent(4, 1), rrwebEvent(2, 1)]))
        _ = switching.isManuallyActive()
        let earlierSession = switching.sessionId
        switching.sessionId = "session-b-\(UUID().uuidString)"
        switching.onError(nil)
        switching.harvest()
        switching.stop()
        XCTAssertTrue(reporter.uploads.isEmpty)
        XCTAssertFalse(framesFileExists("\(earlierSession)/frame_0.json"))
        XCTAssertFalse(framesFileExists("\(earlierSession)_upload_url.txt"))
    }
}
