//
//  NetworkScenarioRunner.swift
//  ExpensesTracker
//
//  The engine behind the Network Requests screen: one method per way an iOS app can issue an HTTP
//  request, each returning a NetworkOutcome. NetworkScenario's catalog combines these with the
//  LedgerStubServer /net routes to cover every API style, method, status, payload and failure.
//
//  Why so many entry points for "make a request": the agent instruments each one separately. It
//  swizzles the URLSession task factories (data/upload, with and without a completion handler), wraps
//  session delegates, hooks -[NSURLSessionTask resume], and with SwiftAsyncURLSessionSupport on also
//  hooks -setState: for the async/await APIs. NSURLConnection and WKWebView have instrumentation of their
//  own. A request that works through one path says nothing about the others.
//
//  Every request carries an X-ExpensesTracker-Scenario header with the scenario's id. NewRelicConfig adds
//  it to the agent's tracked headers, so each MobileRequest / MobileRequestError event can be matched back
//  to the scenario that issued it. The URL-only APIs cannot carry a header, so their URLs carry the id in
//  the path instead (/net/echo/<id>).
//

import Combine
import Foundation
import NewRelic
import WebKit

/// What one scenario observed. `statusCode` and `errorCode` are what the agent should have recorded.
struct NetworkOutcome {
    var statusCode: Int?
    var errorCode: Int?
    var bytesSent = 0
    var bytesReceived = 0
    var requestCount = 1
    var durationMs = 0
    var note: String?

    var summary: String {
        var parts: [String] = []
        if requestCount > 1 { parts.append("\(requestCount) requests") }
        if let statusCode { parts.append("HTTP \(statusCode)") }
        if let errorCode { parts.append("error \(errorCode)") }
        if statusCode == nil && errorCode == nil { parts.append("reported") }
        parts.append("\(durationMs)ms")
        if bytesReceived > 0 { parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytesReceived), countStyle: .binary)) }
        if let note { parts.append(note) }
        return parts.joined(separator: " · ")
    }

    static func from(data: Data?, response: URLResponse?, error: Error?, sent: Int = 0, started: Date) -> NetworkOutcome {
        var outcome = NetworkOutcome()
        outcome.statusCode = (response as? HTTPURLResponse)?.statusCode
        if let error {
            outcome.errorCode = (error as NSError).code
            outcome.statusCode = nil
        }
        outcome.bytesSent = sent
        outcome.bytesReceived = data?.count ?? 0
        outcome.durationMs = Self.elapsed(since: started)
        return outcome
    }

    static func elapsed(since started: Date) -> Int {
        Int(Date().timeIntervalSince(started) * 1000)
    }
}

final class NetworkScenarioRunner {

    static let shared = NetworkScenarioRunner()
    static let scenarioHeader = "X-ExpensesTracker-Scenario"
    static let requestIDHeader = "X-Request-ID"

    /// Distinct sessions, because the agent treats them differently: `.shared` is created before
    /// instrumentation can intercept its construction, a configured session goes through the swizzled
    /// sessionWithConfiguration:delegate:delegateQueue:, and an ephemeral one has no cache or cookie store.
    let sharedSession = URLSession.shared
    let defaultSession = URLSession(configuration: .default)
    let ephemeralSession = URLSession(configuration: .ephemeral)
    private let delegateDriver = DelegateDriver()
    private(set) lazy var delegateSession = URLSession(configuration: .default,
                                                       delegate: delegateDriver,
                                                       delegateQueue: delegateDriver.queue)

    private init() {}

    // MARK: - Building requests

    static func localURL(_ path: String) -> URL {
        URL(string: "\(LedgerStubServer.baseURL)\(path)")!
    }

    static func request(_ url: URL,
                        scenario: String,
                        method: String = "GET",
                        body: Data? = nil,
                        contentType: String? = nil,
                        headers: [String: String] = [:],
                        timeout: TimeInterval = 30) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(scenario, forHTTPHeaderField: scenarioHeader)
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = body
        return request
    }

    static func request(_ path: String,
                        scenario: String,
                        method: String = "GET",
                        body: Data? = nil,
                        contentType: String? = nil,
                        headers: [String: String] = [:],
                        timeout: TimeInterval = 30) -> URLRequest {
        request(localURL(path), scenario: scenario, method: method, body: body,
                contentType: contentType, headers: headers, timeout: timeout)
    }

    static func payload(_ count: Int) -> Data {
        Data(repeating: UInt8(ascii: "x"), count: count)
    }

    // MARK: - Completion-handler task factories

    /// dataTask(with: URLRequest, completionHandler:) — the most common shape in shipping apps.
    func dataTask(_ request: URLRequest, session: URLSession? = nil) async -> NetworkOutcome {
        let session = session ?? defaultSession
        let started = Date()
        return await withCheckedContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                continuation.resume(returning: .from(data: data, response: response, error: error,
                                                     sent: request.httpBody?.count ?? 0, started: started))
            }.resume()
        }
    }

    /// dataTask(with: URL, completionHandler:) — instrumented separately from the URLRequest form since
    /// iOS 13, when it stopped calling through to it.
    func dataTask(_ url: URL, session: URLSession? = nil) async -> NetworkOutcome {
        let session = session ?? defaultSession
        let started = Date()
        return await withCheckedContinuation { continuation in
            session.dataTask(with: url) { data, response, error in
                continuation.resume(returning: .from(data: data, response: response, error: error, started: started))
            }.resume()
        }
    }

    func uploadTask(_ request: URLRequest, from body: Data) async -> NetworkOutcome {
        let started = Date()
        return await withCheckedContinuation { continuation in
            defaultSession.uploadTask(with: request, from: body) { data, response, error in
                continuation.resume(returning: .from(data: data, response: response, error: error,
                                                     sent: body.count, started: started))
            }.resume()
        }
    }

    func uploadTask(_ request: URLRequest, fromFileWith body: Data) async -> NetworkOutcome {
        let file = Self.temporaryFile(containing: body)
        defer { try? FileManager.default.removeItem(at: file) }
        let started = Date()
        return await withCheckedContinuation { continuation in
            defaultSession.uploadTask(with: request, fromFile: file) { data, response, error in
                continuation.resume(returning: .from(data: data, response: response, error: error,
                                                     sent: body.count, started: started))
            }.resume()
        }
    }

    func downloadTask(_ request: URLRequest) async -> NetworkOutcome {
        let started = Date()
        return await withCheckedContinuation { continuation in
            defaultSession.downloadTask(with: request) { location, response, error in
                var outcome = NetworkOutcome.from(data: nil, response: response, error: error, started: started)
                outcome.bytesReceived = Self.fileSize(location)
                continuation.resume(returning: outcome)
            }.resume()
        }
    }

    func downloadTask(_ url: URL) async -> NetworkOutcome {
        let started = Date()
        return await withCheckedContinuation { continuation in
            defaultSession.downloadTask(with: url) { location, response, error in
                var outcome = NetworkOutcome.from(data: nil, response: response, error: error, started: started)
                outcome.bytesReceived = Self.fileSize(location)
                continuation.resume(returning: outcome)
            }.resume()
        }
    }

    // MARK: - Delegate-driven tasks (no completion handler)

    func delegateDataTask(_ request: URLRequest) async -> NetworkOutcome {
        await delegateDriver.run(delegateSession.dataTask(with: request), sent: request.httpBody?.count ?? 0)
    }

    func delegateDataTask(_ url: URL) async -> NetworkOutcome {
        await delegateDriver.run(delegateSession.dataTask(with: url))
    }

    func delegateUploadTask(_ request: URLRequest, from body: Data) async -> NetworkOutcome {
        await delegateDriver.run(delegateSession.uploadTask(with: request, from: body), sent: body.count)
    }

    func delegateUploadTask(_ request: URLRequest, fromFileWith body: Data) async -> NetworkOutcome {
        let file = Self.temporaryFile(containing: body)
        defer { try? FileManager.default.removeItem(at: file) }
        return await delegateDriver.run(delegateSession.uploadTask(with: request, fromFile: file), sent: body.count)
    }

    /// uploadTask(withStreamedRequest:). Content-Length is set explicitly: without it URLSession sends the
    /// stream chunked, which LedgerStubServer (Swifter) cannot parse.
    func delegateStreamedUpload(_ request: URLRequest, body: Data) async -> NetworkOutcome {
        var streamed = request
        streamed.httpBody = nil
        streamed.httpBodyStream = InputStream(data: body)
        streamed.setValue("\(body.count)", forHTTPHeaderField: "Content-Length")
        let task = delegateSession.uploadTask(withStreamedRequest: streamed)
        delegateDriver.registerStreamBody(body, for: task)
        return await delegateDriver.run(task, sent: body.count)
    }

    func delegateDownloadTask(_ request: URLRequest) async -> NetworkOutcome {
        await delegateDriver.run(delegateSession.downloadTask(with: request))
    }

    /// A data task whose delegate refuses to follow the redirect, so the 3xx itself is the final response.
    func delegateDataTaskBlockingRedirects(_ request: URLRequest) async -> NetworkOutcome {
        let task = delegateSession.dataTask(with: request)
        delegateDriver.blockRedirects(for: task)
        return await delegateDriver.run(task)
    }

    // MARK: - async/await (needs NRFeatureFlag_SwiftAsyncURLSessionSupport)

    func asyncData(for request: URLRequest, session: URLSession? = nil) async -> NetworkOutcome {
        let session = session ?? defaultSession
        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            return .from(data: data, response: response, error: nil, sent: request.httpBody?.count ?? 0, started: started)
        } catch {
            return .from(data: nil, response: nil, error: error, started: started)
        }
    }

    func asyncData(from url: URL) async -> NetworkOutcome {
        let started = Date()
        do {
            let (data, response) = try await defaultSession.data(from: url)
            return .from(data: data, response: response, error: nil, started: started)
        } catch {
            return .from(data: nil, response: nil, error: error, started: started)
        }
    }

    /// bytes(for:) — the streaming async API; the body arrives as an AsyncSequence rather than a Data.
    func asyncBytes(for request: URLRequest) async -> NetworkOutcome {
        let started = Date()
        do {
            let (bytes, response) = try await defaultSession.bytes(for: request)
            var count = 0
            for try await _ in bytes { count += 1 }
            var outcome = NetworkOutcome.from(data: nil, response: response, error: nil, started: started)
            outcome.bytesReceived = count
            return outcome
        } catch {
            return .from(data: nil, response: nil, error: error, started: started)
        }
    }

    func asyncUpload(for request: URLRequest, from body: Data) async -> NetworkOutcome {
        let started = Date()
        do {
            let (data, response) = try await defaultSession.upload(for: request, from: body)
            return .from(data: data, response: response, error: nil, sent: body.count, started: started)
        } catch {
            return .from(data: nil, response: nil, error: error, started: started)
        }
    }

    func asyncUpload(for request: URLRequest, fromFileWith body: Data) async -> NetworkOutcome {
        let file = Self.temporaryFile(containing: body)
        defer { try? FileManager.default.removeItem(at: file) }
        let started = Date()
        do {
            let (data, response) = try await defaultSession.upload(for: request, fromFile: file)
            return .from(data: data, response: response, error: nil, sent: body.count, started: started)
        } catch {
            return .from(data: nil, response: nil, error: error, started: started)
        }
    }

    func asyncDownload(for request: URLRequest) async -> NetworkOutcome {
        let started = Date()
        do {
            let (location, response) = try await defaultSession.download(for: request)
            var outcome = NetworkOutcome.from(data: nil, response: response, error: nil, started: started)
            outcome.bytesReceived = Self.fileSize(location)
            try? FileManager.default.removeItem(at: location)
            return outcome
        } catch {
            return .from(data: nil, response: nil, error: error, started: started)
        }
    }

    // MARK: - Other client stacks

    /// Combine's dataTaskPublisher, which builds its task internally.
    func combineDataTask(_ request: URLRequest) async -> NetworkOutcome {
        let started = Date()
        return await withCheckedContinuation { continuation in
            var cancellable: AnyCancellable?
            var delivered = false
            cancellable = defaultSession.dataTaskPublisher(for: request).sink(
                receiveCompletion: { completion in
                    if case .failure(let error) = completion, !delivered {
                        delivered = true
                        continuation.resume(returning: .from(data: nil, response: nil, error: error, started: started))
                    }
                    _ = cancellable
                    cancellable = nil
                },
                receiveValue: { data, response in
                    guard !delivered else { return }
                    delivered = true
                    continuation.resume(returning: .from(data: data, response: response, error: nil, started: started))
                }
            )
        }
    }

    /// NSURLConnection is deprecated, but the agent still instruments it and older SDKs inside apps still
    /// call it. Marked deprecated itself so the call inside does not warn.
    @available(iOS, deprecated: 9.0, message: "Exercises the agent's NSURLConnection instrumentation on purpose")
    func urlConnection(_ request: URLRequest) async -> NetworkOutcome {
        let started = Date()
        return await withCheckedContinuation { continuation in
            NSURLConnection.sendAsynchronousRequest(request, queue: .main) { response, data, error in
                continuation.resume(returning: .from(data: data, response: response, error: error, started: started))
            }
        }
    }

    /// A WKWebView page load, which the agent reports through its navigation-delegate instrumentation
    /// rather than through URLSession. The view is never shown; it only has to exist until the load ends.
    @MainActor
    func webViewLoad(_ url: URL) async -> NetworkOutcome {
        let started = Date()
        let loader = WebViewLoader()
        let error = await loader.load(url)
        var outcome = NetworkOutcome()
        outcome.durationMs = NetworkOutcome.elapsed(since: started)
        if let error {
            outcome.errorCode = (error as NSError).code
        } else {
            outcome.statusCode = loader.statusCode
        }
        outcome.note = "WKWebView"
        return outcome
    }

    // MARK: - Starting a task and abandoning it

    func cancelledDataTask(_ request: URLRequest, after delay: TimeInterval) async -> NetworkOutcome {
        let started = Date()
        return await withCheckedContinuation { continuation in
            let task = defaultSession.dataTask(with: request) { data, response, error in
                continuation.resume(returning: .from(data: data, response: response, error: error, started: started))
            }
            task.resume()
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { task.cancel() }
        }
    }

    // MARK: - Files

    private static func temporaryFile(containing data: Data) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString).bin")
        try? data.write(to: url)
        return url
    }

    fileprivate static func fileSize(_ url: URL?) -> Int {
        guard let url, let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int else {
            return 0
        }
        return size
    }
}

// MARK: - Delegate session

/// The delegate for `delegateSession`. Collects each task's response and body and resumes the caller when
/// the task completes. Callbacks arrive on `queue`, a serial queue, but `run` is called from anywhere, so
/// the per-task state is behind a lock.
private final class DelegateDriver: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate {

    let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "ExpensesTracker.NetworkScenarioRunner.delegate"
        return queue
    }()

    private struct TaskState {
        var continuation: CheckedContinuation<NetworkOutcome, Never>?
        var started = Date()
        var sent = 0
        var received = 0
        var streamBody: Data?
        var blocksRedirects = false
    }

    private let lock = NSLock()
    private var states: [Int: TaskState] = [:]

    func registerStreamBody(_ body: Data, for task: URLSessionTask) {
        update(task) { $0.streamBody = body }
    }

    func blockRedirects(for task: URLSessionTask) {
        update(task) { $0.blocksRedirects = true }
    }

    func run(_ task: URLSessionTask, sent: Int = 0) async -> NetworkOutcome {
        await withCheckedContinuation { continuation in
            update(task) { state in
                state.continuation = continuation
                state.started = Date()
                state.sent = sent
            }
            task.resume()
        }
    }

    private func update(_ task: URLSessionTask, _ change: (inout TaskState) -> Void) {
        lock.lock()
        var state = states[task.taskIdentifier] ?? TaskState()
        change(&state)
        states[task.taskIdentifier] = state
        lock.unlock()
    }

    private func state(of task: URLSessionTask) -> TaskState? {
        lock.lock()
        defer { lock.unlock() }
        return states[task.taskIdentifier]
    }

    // URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        update(dataTask) { $0.received += data.count }
    }

    // URLSessionDownloadDelegate — the file is deleted when this returns, so it is measured here.

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let size = NetworkScenarioRunner.fileSize(location)
        update(downloadTask) { $0.received = size }
    }

    // URLSessionTaskDelegate

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        completionHandler(state(of: task)?.streamBody.map { InputStream(data: $0) })
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(state(of: task)?.blocksRedirects == true ? nil : request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let state = states.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let state, let continuation = state.continuation else { return }

        var outcome = NetworkOutcome()
        if let error {
            outcome.errorCode = (error as NSError).code
        } else {
            outcome.statusCode = (task.response as? HTTPURLResponse)?.statusCode
        }
        outcome.bytesSent = state.sent
        outcome.bytesReceived = state.received
        outcome.durationMs = NetworkOutcome.elapsed(since: state.started)
        continuation.resume(returning: outcome)
    }
}

// MARK: - WKWebView

@MainActor
private final class WebViewLoader: NSObject, WKNavigationDelegate {

    private let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    private var continuation: CheckedContinuation<Error?, Never>?
    private(set) var statusCode: Int?

    func load(_ url: URL) async -> Error? {
        webView.navigationDelegate = self
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            webView.load(URLRequest(url: url))
        }
    }

    private func finish(_ error: Error?) {
        continuation?.resume(returning: error)
        continuation = nil
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        statusCode = (navigationResponse.response as? HTTPURLResponse)?.statusCode
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(error)
    }
}
