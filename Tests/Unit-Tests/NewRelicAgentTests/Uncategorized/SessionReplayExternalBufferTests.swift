//
//  SessionReplayExternalBufferTests.swift
//  NewRelicAgent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import XCTest
@testable import NewRelic

final class SessionReplayExternalBufferTests: XCTestCase {
    private var directory: URL!
    private var buffer: SessionReplayExternalBuffer!
    private var provided: [ExternalReplayUploadMetadata] = []
    private var storageFailures = 0

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionReplayExternalBufferTests-\(UUID().uuidString)")
        provided = []
        storageFailures = 0
        buffer = makeBuffer()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeBuffer() -> SessionReplayExternalBuffer {
        return SessionReplayExternalBuffer(directory: directory,
                                           onStorageFailure: { [weak self] in self?.storageFailures += 1 }) { [weak self] metadata in
            self?.provided.append(metadata)
            return URL(string: "https://test.invalid/recovered")
        }
    }

    @discardableResult
    private func append(_ events: String...) -> ExternalReplayAppendResult {
        return buffer.append(Data(rrwebBatch(events).utf8), sessionId: "s1", isFirstChunk: true)
    }

    @discardableResult
    private func append(session: String, _ events: String...) -> ExternalReplayAppendResult {
        return buffer.append(Data(rrwebBatch(events).utf8), sessionId: session, isFirstChunk: true)
    }

    private func file(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent(path).path) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func payloadTimestamps(_ chunk: ExternalReplayChunk) throws -> [Int] {
        let events = try XCTUnwrap(JSONSerialization.jsonObject(with: gunzipForTests(chunk.payload)) as? [[String: Any]])
        return events.map { ($0["timestamp"] as? Int) ?? -1 }
    }

    // MARK: - Appending

    func testBatchesBeforeTheFirstMetaAreDropped() {
        XCTAssertEqual(append(rrwebEvent(3, 1), rrwebEvent(3, 2)), .appended(kept: 0, droppedBeforeMeta: 2))
        XCTAssertNil(buffer.openSessionId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("s1").path))
    }

    func testABatchThatHoldsAMetaIsKeptWhole() {
        XCTAssertEqual(append(rrwebEvent(3, 1), rrwebEvent(4, 2), rrwebEvent(2, 2)), .appended(kept: 3, droppedBeforeMeta: 0))
        XCTAssertEqual(buffer.openSessionId, "s1")
        XCTAssertEqual(file("s1/frame_0.json"), rrwebBatch([rrwebEvent(3, 1), rrwebEvent(4, 2), rrwebEvent(2, 2)]))
    }

    func testInvalidBatchesAreRejected() {
        for batch in ["not json", "{}", "[1,2]", #"[{"type":4}]"#, #"[{"timestamp":1}]"#, "\u{FEFF}" + rrwebBatch([rrwebEvent(4, 1)])] {
            XCTAssertEqual(buffer.append(Data(batch.utf8), sessionId: "s1", isFirstChunk: true), .invalid, batch)
        }
        XCTAssertNil(buffer.openSessionId)
    }

    // The upload URL converts timestamps to Int, which stops the app for a value outside Int's range.
    func testTimestampsOutsideTheMillisecondRangeAreInvalid() {
        for timestamp in ["1e19", "-1e19", "99999999999999999999", "1e15", "-1"] {
            let batch = #"[{"type":4,"timestamp":\#(timestamp),"data":{}}]"#
            XCTAssertEqual(buffer.append(Data(batch.utf8), sessionId: "s1", isFirstChunk: true), .invalid, timestamp)
        }
        XCTAssertEqual(append(rrwebEvent(4, 1_731_783_600_000)), .appended(kept: 1, droppedBeforeMeta: 0))
    }

    func testEachBatchIsOneFile() {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        append(rrwebEvent(3, 2))
        append(rrwebEvent(3, 3), rrwebEvent(4, 4), rrwebEvent(2, 4))
        XCTAssertEqual(file("s1/frame_0.json"), rrwebBatch([rrwebEvent(4, 1), rrwebEvent(2, 1)]))
        XCTAssertEqual(file("s1/frame_1.json"), rrwebBatch([rrwebEvent(3, 2)]))
        XCTAssertEqual(file("s1/frame_2.json"), rrwebBatch([rrwebEvent(3, 3), rrwebEvent(4, 4), rrwebEvent(2, 4)]))
    }

    func testEventBytesAreKeptAsSent() {
        let odd = #"{"timestamp":1,"type":4,"data":{"href":"http:\/\/x","w":1.0,"t":"€"}}"#
        append(odd)
        XCTAssertEqual(file("s1/frame_0.json"), "[" + odd + "]")
    }

    func testWhitespaceAroundTheArrayIsTrimmed() {
        let padded = " \n" + rrwebBatch([rrwebEvent(4, 1)]) + "\t\r\n"
        XCTAssertEqual(buffer.append(Data(padded.utf8), sessionId: "s1", isFirstChunk: true), .appended(kept: 1, droppedBeforeMeta: 0))
        XCTAssertEqual(file("s1/frame_0.json"), rrwebBatch([rrwebEvent(4, 1)]))
    }

    func testAnEmptyBatchWritesNothing() {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        XCTAssertEqual(buffer.append(Data("[]".utf8), sessionId: "s1", isFirstChunk: true), .appended(kept: 0, droppedBeforeMeta: 0))
        XCTAssertNil(file("s1/frame_1.json"))
    }

    func testURLFileDescribesEverythingOnDisk() {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        append(rrwebEvent(4, 4), rrwebEvent(2, 4), rrwebEvent(3, 5))
        XCTAssertEqual(file("s1_upload_url.txt"), "https://test.invalid/recovered")
        let onDisk = ["s1/frame_0.json", "s1/frame_1.json"].map { file($0)!.utf8.count }.reduce(0, +)
        XCTAssertEqual(provided.last, ExternalReplayUploadMetadata(uncompressedSize: onDisk, firstTimestamp: 1, lastTimestamp: 5,
                                                                   isFirstChunk: true, isGZipped: true, hasMeta: true))
    }

    func testURLFileSaysWhetherTheBufferHoldsAMeta() {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        XCTAssertEqual(provided.last?.hasMeta, true)
        _ = buffer.takeChunk(final: false, isFirstChunk: true)
        append(rrwebEvent(3, 2))
        XCTAssertEqual(provided.last?.hasMeta, false)
    }

    func testResetRequiresANewMeta() {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        buffer.reset()
        XCTAssertNil(buffer.openSessionId)
        XCTAssertEqual(append(rrwebEvent(3, 2)), .appended(kept: 0, droppedBeforeMeta: 1))
    }

    func testANewSessionNeedsItsOwnMeta() {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        XCTAssertEqual(append(session: "s2", rrwebEvent(3, 2)), .appended(kept: 0, droppedBeforeMeta: 1))
        XCTAssertNotNil(file("s1/frame_0.json"))      // left for recovery
        XCTAssertNotNil(file("s1_upload_url.txt"))
        XCTAssertEqual(append(session: "s2", rrwebEvent(4, 3), rrwebEvent(2, 3)), .appended(kept: 2, droppedBeforeMeta: 0))
        XCTAssertEqual(buffer.sessionId, "s2")
        XCTAssertNotNil(file("s2/frame_0.json"))
    }

    func testAFailedWriteClosesTheStream() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("s1")
        XCTAssertTrue(FileManager.default.createFile(atPath: blocker.path, contents: Data()))   // a file where the folder goes
        XCTAssertEqual(append(rrwebEvent(4, 1), rrwebEvent(2, 1)), .appended(kept: 0, droppedBeforeMeta: 0))
        XCTAssertEqual(storageFailures, 1)
        XCTAssertNil(buffer.openSessionId)
        XCTAssertNil(buffer.sessionId)
        try FileManager.default.removeItem(at: blocker)
        XCTAssertEqual(append(rrwebEvent(3, 2)), .appended(kept: 0, droppedBeforeMeta: 1))
        XCTAssertEqual(append(rrwebEvent(4, 3), rrwebEvent(2, 3)), .appended(kept: 2, droppedBeforeMeta: 0))
    }

    // As a full disk can: the marker is written, then the batch's own write fails.
    func testAFailedFirstWriteRemovesTheFolderItCreated() {
        struct DiskFull: Error {}
        buffer = SessionReplayExternalBuffer(directory: directory,
                                             onStorageFailure: { [weak self] in self?.storageFailures += 1 },
                                             urlProvider: { _ in URL(string: "https://test.invalid/recovered") },
                                             writeBatch: { _, _ in throw DiskFull() })
        XCTAssertEqual(append(rrwebEvent(4, 1), rrwebEvent(2, 1)), .appended(kept: 0, droppedBeforeMeta: 0))
        XCTAssertEqual(storageFailures, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("s1").path))
    }

    // MARK: - Taking chunks

    func testRegularTakeSendsEverythingAndKeepsTheStreamOpen() throws {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1), rrwebEvent(3, 2))
        append(rrwebEvent(3, 3))
        let chunk = try XCTUnwrap(buffer.takeChunk(final: false, isFirstChunk: true))
        XCTAssertEqual(try payloadTimestamps(chunk), [1, 1, 2, 3])
        XCTAssertEqual(chunk.metadata.firstTimestamp, 1)
        XCTAssertEqual(chunk.metadata.lastTimestamp, 3)
        XCTAssertNil(file("s1/frame_0.json"))
        XCTAssertNil(file("s1_upload_url.txt"))
        XCTAssertEqual(buffer.openSessionId, "s1")
        XCTAssertEqual(append(rrwebEvent(3, 4)), .appended(kept: 1, droppedBeforeMeta: 0))
        XCTAssertEqual(file("s1/frame_0.json"), rrwebBatch([rrwebEvent(3, 4)]))
    }

    func testAfterATakeANewSessionStillNeedsItsOwnMeta() {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        _ = buffer.takeChunk(final: false, isFirstChunk: true)
        XCTAssertEqual(append(session: "s2", rrwebEvent(3, 2)), .appended(kept: 0, droppedBeforeMeta: 1))
    }

    func testATakeOfAnEmptyBufferSendsNothing() {
        XCTAssertNil(buffer.takeChunk(final: false, isFirstChunk: true))
    }

    func testABatchThatCantBeReadIsDroppedAndReported() throws {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        append(rrwebEvent(3, 2))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("s1/frame_0.json"))
        XCTAssertEqual(try payloadTimestamps(XCTUnwrap(buffer.takeChunk(final: false, isFirstChunk: true))), [2])
        XCTAssertEqual(storageFailures, 1)
    }

    func testFinalTakeSendsEverythingAndClosesTheStream() throws {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        append(rrwebEvent(3, 2))
        XCTAssertEqual(try payloadTimestamps(XCTUnwrap(buffer.takeChunk(final: true, isFirstChunk: true))), [1, 1, 2])
        XCTAssertNil(buffer.openSessionId)
        XCTAssertNil(file("s1_upload_url.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("s1").path))
        XCTAssertEqual(append(rrwebEvent(3, 3)), .appended(kept: 0, droppedBeforeMeta: 1))
    }

    func testChunksSayWhetherTheyHoldAMeta() {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        XCTAssertEqual(buffer.takeChunk(final: false, isFirstChunk: true)?.metadata.hasMeta, true)
        append(rrwebEvent(3, 2))
        XCTAssertEqual(buffer.takeChunk(final: false, isFirstChunk: false)?.metadata.hasMeta, false)
    }

    func testEventsAreNotReordered() throws {
        append(rrwebEvent(4, 10), rrwebEvent(2, 10), rrwebEvent(3, 5))
        let chunk = try XCTUnwrap(buffer.takeChunk(final: true, isFirstChunk: false))
        XCTAssertEqual(try payloadTimestamps(chunk), [10, 10, 5])
        XCTAssertEqual(chunk.metadata.lastTimestamp, 5)
    }

    // As native sends each harvest: one upload, even over the reporter's 1,000,000 bytes after gzip.
    func testATakeOverTheLimitStillGoesOutAsOneUpload() throws {
        for t in 1...4 { append(rrwebEvent(4, t), rrwebEvent(2, t, #"{"t":"\#(randomText(400_000))"}"#)) }
        let chunk = try XCTUnwrap(buffer.takeChunk(final: true, isFirstChunk: true))
        XCTAssertEqual(try payloadTimestamps(chunk), (1...4).flatMap { [$0, $0] })
        XCTAssertGreaterThan(chunk.payload.count, 1_000_000)   // the reporter drops it and counts the max-payload metric
    }

    // MARK: - Trimming

    func testTrimKeepsTheNewestMetaAtOrBeforeTheCutoff() throws {
        append(rrwebEvent(4, 0), rrwebEvent(2, 0))
        append(rrwebEvent(4, 10_000), rrwebEvent(2, 10_000))
        append(rrwebEvent(3, 20_000))
        append(rrwebEvent(4, 26_000), rrwebEvent(2, 26_000))
        append(rrwebEvent(3, 30_000))
        buffer.trim(keepingAtLeast: 15_000)                          // cutoff 15 000: the Meta at 10 000
        XCTAssertNil(file("s1/frame_0.json"))
        XCTAssertNotNil(file("s1/frame_1.json"))
        let chunk = try XCTUnwrap(buffer.takeChunk(final: false, isFirstChunk: true))
        XCTAssertEqual(try payloadTimestamps(chunk), [10_000, 10_000, 20_000, 26_000, 26_000, 30_000])
    }

    func testTrimWithoutAMetaBeforeTheCutoffKeepsEverything() throws {
        append(rrwebEvent(4, 20_000), rrwebEvent(2, 20_000))
        append(rrwebEvent(3, 40_000))
        buffer.trim(keepingAtLeast: 15_000)                          // cutoff 25 000: only the Meta at 20 000
        let chunk = try XCTUnwrap(buffer.takeChunk(final: false, isFirstChunk: true))
        XCTAssertEqual(try payloadTimestamps(chunk), [20_000, 20_000, 40_000])
    }

    func testTrimRewritesTheURLFileForTheKeptBatches() {
        append(rrwebEvent(4, 0), rrwebEvent(2, 0))
        append(rrwebEvent(4, 10_000), rrwebEvent(2, 10_000))
        append(rrwebEvent(3, 30_000))
        buffer.trim(keepingAtLeast: 15_000)
        let onDisk = ["s1/frame_1.json", "s1/frame_2.json"].map { file($0)!.utf8.count }.reduce(0, +)
        XCTAssertEqual(provided.last, ExternalReplayUploadMetadata(uncompressedSize: onDisk, firstTimestamp: 10_000, lastTimestamp: 30_000,
                                                                   isFirstChunk: true, isGZipped: true, hasMeta: true))
    }

    func testDiscardDeletesTheSessionsFilesAndRequiresANewMeta() {
        append(rrwebEvent(4, 1), rrwebEvent(2, 1))
        buffer.discard()
        XCTAssertNil(file("s1/frame_0.json"))
        XCTAssertNil(file("s1_upload_url.txt"))
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(append(rrwebEvent(3, 2)), .appended(kept: 0, droppedBeforeMeta: 1))
    }

    // Runs the real recovery path over files the buffer wrote, as after a crash.
    func testCrashRecoveryUploadsTheBufferFromItsFirstMeta() throws {
        let frames = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SessionReplayFrames")
        let session = "recovery-\(UUID().uuidString)"
        let url = "https://test.invalid/recovered/\(session)"
        let crashed = SessionReplayExternalBuffer(directory: frames, onStorageFailure: {}) { _ in URL(string: url) }
        _ = crashed.append(Data(rrwebBatch([rrwebEvent(4, 1), rrwebEvent(2, 1), rrwebEvent(3, 2), rrwebEvent(4, 3)]).utf8),
                           sessionId: session, isFirstChunk: true)
        _ = crashed.append(Data(rrwebBatch([rrwebEvent(2, 3)]).utf8), sessionId: session, isFirstChunk: true)

        let reporter = CapturingSessionReplayReporter(applicationToken: "test-token", url: "mobile-collector.newrelic.com" as NSString)
        let manager = SessionReplayManager(reporter: reporter, url: "mobile-collector.newrelic.com" as NSString)
        manager.checkForPreviousSessionFiles()
        _ = manager.isManuallyActive()   // a replay-queue barrier: recovery has run

        let recovered = try XCTUnwrap(reporter.uploads.first { $0.url.absoluteString == url })
        let events = try XCTUnwrap(JSONSerialization.jsonObject(with: gunzipForTests(recovered.sessionReplayFramesData)) as? [[String: Any]])
        XCTAssertEqual(events.map { $0["type"] as? Int }, [4, 2, 3, 4, 2])
        XCTAssertFalse(FileManager.default.fileExists(atPath: frames.appendingPathComponent(session).path))
    }

    // A crash between a take's two deletes, the folder's and then its URL file's, leaves only the URL file.
    // Recovery has nothing to upload for it, and deletes it.
    func testCrashRecoveryDeletesAURLFileWhoseFolderIsGone() throws {
        let frames = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SessionReplayFrames")
        let session = "recovery-\(UUID().uuidString)"
        let url = "https://test.invalid/recovered/\(session)"
        let urlFile = frames.appendingPathComponent("\(session)_upload_url.txt")
        addTeardownBlock { try? FileManager.default.removeItem(at: urlFile) }
        let crashed = SessionReplayExternalBuffer(directory: frames, onStorageFailure: {}) { _ in URL(string: url) }
        _ = crashed.append(Data(rrwebBatch([rrwebEvent(4, 1), rrwebEvent(2, 1)]).utf8), sessionId: session, isFirstChunk: true)
        try FileManager.default.removeItem(at: frames.appendingPathComponent(session))
        XCTAssertTrue(FileManager.default.fileExists(atPath: urlFile.path))

        let reporter = CapturingSessionReplayReporter(applicationToken: "test-token", url: "mobile-collector.newrelic.com" as NSString)
        let manager = SessionReplayManager(reporter: reporter, url: "mobile-collector.newrelic.com" as NSString)
        manager.checkForPreviousSessionFiles()
        _ = manager.isManuallyActive()
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlFile.path))
        XCTAssertNil(reporter.uploads.first { $0.url.absoluteString == url })
    }

    /// A buffer in the real frames folder, left as a crash would leave it after an upload: its files start with diffs.
    private func crashedBufferAfterAnUpload() -> (session: String, url: String, metadata: [ExternalReplayUploadMetadata], frames: URL) {
        let frames = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SessionReplayFrames")
        let session = "recovery-\(UUID().uuidString)"
        let url = "https://test.invalid/recovered/\(session)"
        var metadata: [ExternalReplayUploadMetadata] = []
        let crashed = SessionReplayExternalBuffer(directory: frames, onStorageFailure: {}) { provided in
            metadata.append(provided)
            return URL(string: url)
        }
        _ = crashed.append(Data(rrwebBatch([rrwebEvent(4, 1), rrwebEvent(2, 1)]).utf8), sessionId: session, isFirstChunk: true)
        _ = crashed.takeChunk(final: false, isFirstChunk: true)
        _ = crashed.append(Data(rrwebBatch([rrwebEvent(3, 2)]).utf8), sessionId: session, isFirstChunk: false)
        _ = crashed.append(Data(rrwebBatch([rrwebEvent(3, 3)]).utf8), sessionId: session, isFirstChunk: false)
        return (session, url, metadata, frames)
    }

    // The folder decides, not the launch: the next launch may not use an external capture source.
    func testCrashRecoveryUploadsTheExternalBufferFromItsFirstEvent() throws {
        for externalCaptureSource in [true, false] {
            let crashed = crashedBufferAfterAnUpload()
            let reporter = CapturingSessionReplayReporter(applicationToken: "test-token", url: "mobile-collector.newrelic.com" as NSString)
            let manager = SessionReplayManager(reporter: reporter, url: "mobile-collector.newrelic.com" as NSString)
            manager.externalCaptureSource = externalCaptureSource
            manager.checkForPreviousSessionFiles()
            _ = manager.isManuallyActive()
            let recovered = try XCTUnwrap(reporter.uploads.first { $0.url.absoluteString == crashed.url },
                                          "externalCaptureSource \(externalCaptureSource)")
            let events = try XCTUnwrap(JSONSerialization.jsonObject(with: gunzipForTests(recovered.sessionReplayFramesData)) as? [[String: Any]])
            XCTAssertEqual(events.map { $0["timestamp"] as? Int }, [2, 3], "externalCaptureSource \(externalCaptureSource)")
            XCTAssertEqual(crashed.metadata.last?.hasMeta, false)
            XCTAssertEqual(crashed.metadata.last?.isFirstChunk, false)
            XCTAssertFalse(FileManager.default.fileExists(atPath: crashed.frames.appendingPathComponent(crashed.session).path))
        }
    }

    // A folder native capture wrote, as a crash on a version of the app that captured natively leaves it.
    // Recovery still skips its files until one holds a FullSnapshot, even with an external capture source.
    func testNativeFoldersStillStartAtAFullSnapshot() throws {
        let frames = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SessionReplayFrames")
        let session = "recovery-\(UUID().uuidString)"
        let url = "https://test.invalid/recovered/\(session)"
        let folder = frames.appendingPathComponent(session)
        let urlFile = frames.appendingPathComponent("\(session)_upload_url.txt")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: urlFile)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = [rrwebBatch([rrwebEvent(3, 1)]), rrwebBatch([rrwebEvent(4, 2), rrwebEvent(2, 2)]), rrwebBatch([rrwebEvent(3, 3)])]
        for (index, contents) in files.enumerated() {
            try contents.write(to: folder.appendingPathComponent("frame_\(index).json"), atomically: true, encoding: .utf8)
        }
        try url.write(to: urlFile, atomically: true, encoding: .utf8)

        let reporter = CapturingSessionReplayReporter(applicationToken: "test-token", url: "mobile-collector.newrelic.com" as NSString)
        let manager = SessionReplayManager(reporter: reporter, url: "mobile-collector.newrelic.com" as NSString)
        manager.externalCaptureSource = true
        manager.checkForPreviousSessionFiles()
        _ = manager.isManuallyActive()
        let recovered = try XCTUnwrap(reporter.uploads.first { $0.url.absoluteString == url })
        let events = try XCTUnwrap(JSONSerialization.jsonObject(with: gunzipForTests(recovered.sessionReplayFramesData)) as? [[String: Any]])
        XCTAssertEqual(events.map { $0["timestamp"] as? Int }, [2, 2, 3])
    }
}
