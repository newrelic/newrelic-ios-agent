//
//  NetworkScenario.swift
//  ExpensesTracker
//
//  The catalog of HTTP request variations the Network Requests screen runs. Each scenario issues real
//  traffic (or, for the manual API, a real report) that should surface as MobileRequest or
//  MobileRequestError events, and records a `NetworkScenario` custom event describing what it saw, so the
//  agent's data can be checked against an independent record:
//
//      SELECT * FROM MobileRequest, MobileRequestError
//        WHERE appName = 'ExpensesTracker' AND `X-ExpensesTracker-Scenario` IS NOT NULL SINCE 1 hour ago
//      SELECT * FROM NetworkScenario SINCE 1 hour ago
//
//  The categories:
//
//    URLSession APIs     every task factory, completion vs delegate vs async/await, the three session
//                        kinds, plus Combine, NSURLConnection and WKWebView
//    HTTP methods        GET HEAD POST PUT PATCH DELETE OPTIONS, a custom verb, and three POST body encodings
//    Status codes        2xx, 3xx without a Location, 4xx, 5xx, and a unique-URL 404
//    Redirects           each redirect status, a chain, a loop, and a redirect the delegate refuses
//    Payloads            response sizes from 0 B to 10 MB, a close-delimited body, uploads, content types
//    Headers & URLs      tracked headers, GraphQL, query strings, fragments, credentials in the URL, a
//                        long URL, URL obfuscation rules, and distributed tracing headers
//    Network failures    each URLError the agent maps to a MobileRequestError
//    Manual API          noticeNetworkRequest / noticeNetworkFailure in every overload
//    Concurrency         parallel bursts, dependent chains, a repeated URL, and a mixed burst
//    External hosts      real public APIs — jsonplaceholder.typicode.com, dummyjson.com, httpbin.org and
//                        postman-echo.com (the Android app's host) — the only scenarios needing internet
//
//  Scenario ids are stable: they are accessibility identifiers, header values and custom-event
//  attributes, so renaming one breaks the LambdaTest spec and any saved NRQL.
//

import Foundation
import NewRelic

struct NetworkScenario {

    enum Category: String, CaseIterable {
        case apiStyles   = "URLSession APIs"
        case methods     = "HTTP Methods"
        case statuses    = "Status Codes"
        case redirects   = "Redirects"
        case payloads    = "Payloads & Content Types"
        case headers     = "Headers, URLs & Tracing"
        case failures    = "Network Failures"
        case manual      = "Manual Reporting API"
        case concurrency = "Concurrency & Repetition"
        case external    = "External Hosts (needs internet)"

        var slug: String {
            switch self {
            case .apiStyles:   return "api"
            case .methods:     return "method"
            case .statuses:    return "status"
            case .redirects:   return "redirect"
            case .payloads:    return "payload"
            case .headers:     return "header"
            case .failures:    return "failure"
            case .manual:      return "manual"
            case .concurrency: return "concurrency"
            case .external:    return "external"
            }
        }
    }

    enum Expectation {
        case status(Int)
        case error(Int)
        /// TLS and ATS failures surface as one of several codes depending on OS version.
        case anyError
        /// Manual API calls: there is no response to observe, only the report itself.
        case reported

        func isMet(by outcome: NetworkOutcome) -> Bool {
            switch self {
            case .status(let code): return outcome.errorCode == nil && outcome.statusCode == code
            case .error(let code):  return outcome.errorCode == code
            case .anyError:         return outcome.errorCode != nil
            case .reported:         return true
            }
        }

        var label: String {
            switch self {
            case .status(let code): return "HTTP \(code)"
            case .error(let code):  return "error \(code)"
            case .anyError:         return "an error"
            case .reported:         return "reported"
            }
        }
    }

    let id: String
    let category: Category
    let title: String
    let expectation: Expectation
    let action: (NetworkScenarioRunner, String) async -> NetworkOutcome

    init(_ id: String,
         _ category: Category,
         _ title: String,
         expect expectation: Expectation,
         _ action: @escaping (NetworkScenarioRunner, String) async -> NetworkOutcome) {
        self.id = id
        self.category = category
        self.title = title
        self.expectation = expectation
        self.action = action
    }

    // MARK: - Running

    /// Runs the scenario and records what it observed as a `NetworkScenario` custom event.
    func run(from screen: String) async -> NetworkOutcome {
        let outcome = await action(NetworkScenarioRunner.shared, id)
        var attributes: [String: Any] = [
            "scenario": id,
            "category": category.slug,
            "title": title,
            "expected": expectation.label,
            "matched": expectation.isMet(by: outcome),
            "duration_ms": outcome.durationMs,
            "request_count": outcome.requestCount,
            "bytes_sent": outcome.bytesSent,
            "bytes_received": outcome.bytesReceived,
            "screen": screen
        ]
        if let statusCode = outcome.statusCode { attributes["status_code"] = statusCode }
        if let errorCode = outcome.errorCode { attributes["error_code"] = errorCode }
        if let note = outcome.note { attributes["note"] = note }
        NewRelic.recordCustomEvent("NetworkScenario", attributes: attributes)
        appLog("[NetworkScenario] \(expectation.isMet(by: outcome) ? "PASS" : "MISS") \(id) → \(outcome.summary)"
               + (expectation.isMet(by: outcome) ? "" : " (expected \(expectation.label))"))
        return outcome
    }

    static func scenarios(in category: Category) -> [NetworkScenario] {
        all.filter { $0.category == category }
    }
}

// MARK: - The catalog

extension NetworkScenario {

    typealias R = NetworkScenarioRunner

    /// Request body used by the upload and POST scenarios.
    private static let ledgerJSON = Data(#"{"amount":42,"purpose":"Coffee","note":"network lab"}"#.utf8)

    static let all: [NetworkScenario] =
        apiStyles + methods + statuses + redirects + payloads + headers + failures + manual + concurrency + external

    // MARK: URLSession APIs

    private static let apiStyles: [NetworkScenario] = [
        .init("api.dataTask.request.completion", .apiStyles, "dataTask(with: URLRequest) + completion", expect: .status(200)) { r, id in
            await r.dataTask(R.request("/net/echo/\(id)", scenario: id))
        },
        .init("api.dataTask.url.completion", .apiStyles, "dataTask(with: URL) + completion", expect: .status(200)) { r, id in
            await r.dataTask(R.localURL("/net/echo/\(id)"))
        },
        .init("api.dataTask.request.delegate", .apiStyles, "dataTask(with: URLRequest) + delegate", expect: .status(200)) { r, id in
            await r.delegateDataTask(R.request("/net/echo/\(id)", scenario: id))
        },
        .init("api.dataTask.url.delegate", .apiStyles, "dataTask(with: URL) + delegate", expect: .status(200)) { r, id in
            await r.delegateDataTask(R.localURL("/net/echo/\(id)"))
        },
        .init("api.session.shared", .apiStyles, "URLSession.shared", expect: .status(200)) { r, id in
            await r.dataTask(R.request("/net/echo/\(id)", scenario: id), session: r.sharedSession)
        },
        .init("api.session.ephemeral", .apiStyles, "Ephemeral session", expect: .status(200)) { r, id in
            await r.dataTask(R.request("/net/echo/\(id)", scenario: id), session: r.ephemeralSession)
        },
        .init("api.async.dataForRequest", .apiStyles, "async data(for: URLRequest)", expect: .status(200)) { r, id in
            await r.asyncData(for: R.request("/net/echo/\(id)", scenario: id))
        },
        .init("api.async.dataFromURL", .apiStyles, "async data(from: URL)", expect: .status(200)) { r, id in
            await r.asyncData(from: R.localURL("/net/echo/\(id)"))
        },
        .init("api.async.dataShared", .apiStyles, "async data(for:) on URLSession.shared", expect: .status(200)) { r, id in
            await r.asyncData(for: R.request("/net/echo/\(id)", scenario: id), session: r.sharedSession)
        },
        .init("api.async.bytes", .apiStyles, "async bytes(for:) streaming", expect: .status(200)) { r, id in
            await r.asyncBytes(for: R.request("/net/bytes/65536", scenario: id))
        },
        .init("api.uploadTask.data.completion", .apiStyles, "uploadTask(with:from: Data) + completion", expect: .status(200)) { r, id in
            await r.uploadTask(R.request("/net/echo/\(id)", scenario: id, method: "POST", contentType: "application/json"),
                               from: ledgerJSON)
        },
        .init("api.uploadTask.file.completion", .apiStyles, "uploadTask(with:fromFile:) + completion", expect: .status(200)) { r, id in
            await r.uploadTask(R.request("/net/echo/\(id)", scenario: id, method: "POST", contentType: "application/octet-stream"),
                               fromFileWith: R.payload(16 * 1024))
        },
        .init("api.uploadTask.data.delegate", .apiStyles, "uploadTask(with:from: Data) + delegate", expect: .status(200)) { r, id in
            await r.delegateUploadTask(R.request("/net/echo/\(id)", scenario: id, method: "POST", contentType: "application/json"),
                                       from: ledgerJSON)
        },
        .init("api.uploadTask.file.delegate", .apiStyles, "uploadTask(with:fromFile:) + delegate", expect: .status(200)) { r, id in
            await r.delegateUploadTask(R.request("/net/echo/\(id)", scenario: id, method: "PUT", contentType: "application/octet-stream"),
                                       fromFileWith: R.payload(16 * 1024))
        },
        .init("api.uploadTask.streamed", .apiStyles, "uploadTask(withStreamedRequest:)", expect: .status(200)) { r, id in
            await r.delegateStreamedUpload(R.request("/net/echo/\(id)", scenario: id, method: "POST", contentType: "application/octet-stream"),
                                           body: R.payload(32 * 1024))
        },
        .init("api.async.uploadData", .apiStyles, "async upload(for:from: Data)", expect: .status(200)) { r, id in
            await r.asyncUpload(for: R.request("/net/echo/\(id)", scenario: id, method: "POST", contentType: "application/json"),
                                from: ledgerJSON)
        },
        .init("api.async.uploadFile", .apiStyles, "async upload(for:fromFile:)", expect: .status(200)) { r, id in
            await r.asyncUpload(for: R.request("/net/echo/\(id)", scenario: id, method: "POST", contentType: "application/octet-stream"),
                                fromFileWith: R.payload(16 * 1024))
        },
        .init("api.downloadTask.request.completion", .apiStyles, "downloadTask(with: URLRequest) + completion", expect: .status(200)) { r, id in
            await r.downloadTask(R.request("/net/bytes/131072", scenario: id))
        },
        .init("api.downloadTask.url.completion", .apiStyles, "downloadTask(with: URL) + completion", expect: .status(200)) { r, _ in
            await r.downloadTask(R.localURL("/net/bytes/131073"))
        },
        .init("api.downloadTask.delegate", .apiStyles, "downloadTask(with:) + delegate", expect: .status(200)) { r, id in
            await r.delegateDownloadTask(R.request("/net/bytes/131074", scenario: id))
        },
        .init("api.async.download", .apiStyles, "async download(for:)", expect: .status(200)) { r, id in
            await r.asyncDownload(for: R.request("/net/bytes/131075", scenario: id))
        },
        .init("api.combine.dataTaskPublisher", .apiStyles, "Combine dataTaskPublisher", expect: .status(200)) { r, id in
            await r.combineDataTask(R.request("/net/echo/\(id)", scenario: id))
        },
        .init("api.nsurlconnection", .apiStyles, "NSURLConnection.sendAsynchronousRequest (legacy)", expect: .status(200)) { r, id in
            await r.urlConnection(R.request("/net/echo/\(id)", scenario: id))
        },
        .init("api.wkwebview", .apiStyles, "WKWebView page load", expect: .status(200)) { r, _ in
            await r.webViewLoad(R.localURL("/net/content/html"))
        }
    ]

    // MARK: HTTP methods

    private static let methods: [NetworkScenario] = {
        var list: [NetworkScenario] = ["GET", "HEAD", "PUT", "PATCH", "DELETE", "OPTIONS"].map { method -> NetworkScenario in
            let expected = method == "OPTIONS" ? 204 : 200
            let body = ["PUT", "PATCH"].contains(method) ? ledgerJSON : nil
            return .init("method.\(method.lowercased())", .methods, method, expect: .status(expected)) { r, id in
                await r.dataTask(R.request("/net/echo/\(id)", scenario: id, method: method, body: body,
                                           contentType: body == nil ? nil : "application/json"))
            }
        }
        list += [
            .init("method.post.json", .methods, "POST application/json", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/echo/\(id)", scenario: id, method: "POST", body: ledgerJSON,
                                           contentType: "application/json"))
            },
            .init("method.post.form", .methods, "POST x-www-form-urlencoded", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/echo/\(id)", scenario: id, method: "POST",
                                           body: Data("amount=42&purpose=Coffee&note=network+lab".utf8),
                                           contentType: "application/x-www-form-urlencoded"))
            },
            .init("method.post.multipart", .methods, "POST multipart/form-data", expect: .status(200)) { r, id in
                let boundary = "ExpensesTrackerBoundary"
                let body = Data("""
                --\(boundary)\r
                Content-Disposition: form-data; name="purpose"\r
                \r
                Receipt\r
                --\(boundary)\r
                Content-Disposition: form-data; name="file"; filename="receipt.bin"\r
                Content-Type: application/octet-stream\r
                \r
                \(String(repeating: "r", count: 4096))\r
                --\(boundary)--\r

                """.utf8)
                return await r.dataTask(R.request("/net/echo/\(id)", scenario: id, method: "POST", body: body,
                                                  contentType: "multipart/form-data; boundary=\(boundary)"))
            },
            .init("method.post.empty", .methods, "POST with no body", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/echo/\(id)", scenario: id, method: "POST"))
            },
            .init("method.custom", .methods, "Custom verb (PURGE)", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/echo/\(id)", scenario: id, method: "PURGE"))
            }
        ]
        return list
    }()

    // MARK: Status codes

    private static let statuses: [NetworkScenario] = {
        let codes = [200, 201, 202, 203, 204, 206, 304,
                     400, 401, 403, 404, 405, 408, 409, 410, 413, 418, 422, 429,
                     500, 501, 502, 503, 504]
        var list: [NetworkScenario] = codes.map { code in
            .init("status.\(code)", .statuses,
                  "\(code) \(HTTPURLResponse.localizedString(forStatusCode: code).capitalized)",
                  expect: .status(code)) { r, id in
                await r.dataTask(R.request("/net/status/\(code)", scenario: id))
            }
        }
        list.append(.init("status.404.unique", .statuses, "404 on a unique URL (new fingerprint each run)", expect: .status(404)) { r, id in
            await r.dataTask(R.request("/net/status/404/\(UUID().uuidString)", scenario: id))
        })
        list.append(.init("status.500.async", .statuses, "500 via async data(for:)", expect: .status(500)) { r, id in
            await r.asyncData(for: R.request("/net/status/500", scenario: id))
        })
        list.append(.init("status.503.delegate", .statuses, "503 via delegate session", expect: .status(503)) { r, id in
            await r.delegateDataTask(R.request("/net/status/503", scenario: id))
        })
        return list
    }()

    // MARK: Redirects

    private static let redirects: [NetworkScenario] = {
        var list: [NetworkScenario] = [301, 302, 303, 307, 308].map { code in
            .init("redirect.\(code)", .redirects, "\(code) → 200", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/redirect/\(code)/1", scenario: id))
            }
        }
        list += [
            .init("redirect.303.post", .redirects, "POST → 303 (becomes GET)", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/redirect/303/1", scenario: id, method: "POST", body: ledgerJSON,
                                           contentType: "application/json"))
            },
            .init("redirect.307.post", .redirects, "POST → 307 (stays POST, body resent)", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/redirect/307/1", scenario: id, method: "POST", body: ledgerJSON,
                                           contentType: "application/json"))
            },
            .init("redirect.chain", .redirects, "Chain of 4 redirects", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/redirect/302/4", scenario: id))
            },
            .init("redirect.blocked", .redirects, "Redirect refused by delegate (302 is final)", expect: .status(302)) { r, id in
                await r.delegateDataTaskBlockingRedirects(R.request("/net/redirect/302/1", scenario: id))
            },
            .init("redirect.loop", .redirects, "Redirect loop (too many redirects)", expect: .error(NSURLErrorHTTPTooManyRedirects)) { r, id in
                await r.dataTask(R.request("/net/redirect-loop/0", scenario: id))
            }
        ]
        return list
    }()

    // MARK: Payloads & content types

    private static let payloads: [NetworkScenario] = {
        let sizes: [(String, Int)] = [("1 KB", 1024), ("64 KB", 64 * 1024), ("1 MB", 1024 * 1024), ("10 MB", 10 * 1024 * 1024)]
        var list: [NetworkScenario] = [
            .init("payload.response.empty", .payloads, "Empty 200 response (Content-Length: 0)", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/content/empty", scenario: id))
            }
        ]
        list += sizes.map { label, size in
            .init("payload.response.\(size)", .payloads, "\(label) response", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/bytes/\(size)", scenario: id))
            }
        }
        list += [
            .init("payload.response.chunked", .payloads, "256 KB with no Content-Length (close-delimited)", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/chunked/262144", scenario: id))
            },
            .init("payload.request.1mb", .payloads, "1 MB request body", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/echo/\(id)", scenario: id, method: "POST", body: R.payload(1024 * 1024),
                                           contentType: "application/octet-stream"))
            },
            .init("payload.request.5mb.upload", .payloads, "5 MB uploadTask body", expect: .status(200)) { r, id in
                await r.uploadTask(R.request("/net/echo/\(id)", scenario: id, method: "POST", contentType: "application/octet-stream"),
                                   from: R.payload(5 * 1024 * 1024))
            }
        ]
        list += ["json", "text", "html", "xml", "png", "octet"].map { kind in
            .init("payload.content.\(kind)", .payloads, "Content-Type: \(kind)", expect: .status(200)) { r, id in
                await r.dataTask(R.request("/net/content/\(kind)", scenario: id))
            }
        }
        return list
    }()

    // MARK: Headers, URLs & tracing

    private static let headers: [NetworkScenario] = [
        .init("header.tracked", .headers, "Tracked custom header (X-Request-ID)", expect: .status(200)) { r, id in
            await r.dataTask(R.request("/net/echo/\(id)", scenario: id,
                                       headers: [R.requestIDHeader: UUID().uuidString]))
        },
        .init("header.graphql", .headers, "GraphQL query with Apollo headers", expect: .status(200)) { r, id in
            await r.dataTask(graphQLRequest(id: id, operation: "LedgerTotals", type: "query", errors: false))
        },
        .init("header.graphql.mutation", .headers, "GraphQL mutation with Apollo headers", expect: .status(200)) { r, id in
            await r.dataTask(graphQLRequest(id: id, operation: "AddExpense", type: "mutation", errors: false))
        },
        .init("header.graphql.errors", .headers, "GraphQL 200 carrying an errors array", expect: .status(200)) { r, id in
            await r.dataTask(graphQLRequest(id: id, operation: "BrokenQuery", type: "query", errors: true))
        },
        .init("header.query", .headers, "Query string with encoded and unicode values", expect: .status(200)) { r, id in
            var components = URLComponents(url: R.localURL("/net/echo/\(id)"), resolvingAgainstBaseURL: false)!
            components.queryItems = [
                URLQueryItem(name: "category", value: "café & dining"),
                URLQueryItem(name: "amount", value: "42.50"),
                URLQueryItem(name: "tags", value: "a,b,c"),
                URLQueryItem(name: "emoji", value: "💸"),
                URLQueryItem(name: "empty", value: "")
            ]
            return await r.dataTask(R.request(components.url!, scenario: id))
        },
        .init("header.fragment", .headers, "URL with a #fragment", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "\(LedgerStubServer.baseURL)/net/echo/\(id)?view=full#section-2")!, scenario: id))
        },
        .init("header.credentials", .headers, "Credentials in the URL (user:pass@host)", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "http://ledger-user:s3cr3t@127.0.0.1:\(LedgerStubServer.port)/net/echo/\(id)")!,
                                       scenario: id))
        },
        .init("header.longURL", .headers, "Very long URL (~4 KB query)", expect: .status(200)) { r, id in
            let filler = String(repeating: "abcdefghij", count: 400)
            return await r.dataTask(R.request(URL(string: "\(LedgerStubServer.baseURL)/net/echo/\(id)?q=\(filler)")!, scenario: id))
        },
        .init("header.obfuscated", .headers, "URL rewritten by setURLRegexRules", expect: .status(200)) { r, id in
            var outcome = await r.dataTask(R.request("/net/account/88123456/card/4111111111111111", scenario: id))
            outcome.note = "reported as /net/account/REDACTED/card/REDACTED"
            return outcome
        },
        .init("header.dt.injected", .headers, "Distributed tracing headers injected by the agent", expect: .status(200)) { r, id in
            await echoWithTraceNote(r, R.request("/net/echo/\(id)", scenario: id))
        },
        .init("header.dt.appSupplied", .headers, "App-supplied traceparent (generateDistributedTracingHeaders)", expect: .status(200)) { r, id in
            let generated = NewRelic.generateDistributedTracingHeaders()
            return await echoWithTraceNote(r, R.request("/net/echo/\(id)", scenario: id, headers: generated))
        },
        .init("header.dt.foreign", .headers, "Foreign traceparent from another vendor", expect: .status(200)) { r, id in
            await echoWithTraceNote(r, R.request("/net/echo/\(id)", scenario: id, headers: [
                "traceparent": "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
                "tracestate": "othervendor=t61rcWkgMzE"
            ]))
        },
        .init("header.cachePolicy", .headers, "reloadIgnoringLocalAndRemoteCacheData", expect: .status(200)) { r, id in
            var request = R.request("/net/content/json", scenario: id)
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            return await r.dataTask(request)
        }
    ]

    private static func graphQLRequest(id: String, operation: String, type: String, errors: Bool) -> URLRequest {
        let query = type == "mutation"
            ? "mutation \(operation) { addExpense(amount: 42) { id } }"
            : "query \(operation) { ledger { total currency } }"
        let body = try? JSONSerialization.data(withJSONObject: ["operationName": operation, "query": query])
        return R.request(errors ? "/net/graphql?errors=1" : "/net/graphql", scenario: id, method: "POST", body: body,
                         contentType: "application/json",
                         headers: [
                            "X-APOLLO-OPERATION-NAME": operation,
                            "X-APOLLO-OPERATION-TYPE": type,
                            "X-APOLLO-OPERATION-ID": "\(operation.lowercased())-\(type)-v1"
                         ])
    }

    /// Runs an echo request and notes which tracing headers the server received.
    private static func echoWithTraceNote(_ r: NetworkScenarioRunner, _ request: URLRequest) async -> NetworkOutcome {
        let started = Date()
        do {
            let (data, response) = try await r.defaultSession.data(for: request)
            var outcome = NetworkOutcome.from(data: data, response: response, error: nil, started: started)
            let echoed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let received = (echoed?["headers"] as? [String: String]) ?? [:]
            let present = ["traceparent", "tracestate", "newrelic"].filter { received[$0] != nil }
            outcome.note = present.isEmpty ? "no trace headers" : "server got " + present.joined(separator: ", ")
            if let traceparent = received["traceparent"] {
                outcome.note! += " (\(traceparent.prefix(20))…)"
            }
            return outcome
        } catch {
            return .from(data: nil, response: nil, error: error, started: started)
        }
    }

    // MARK: Network failures

    private static let failures: [NetworkScenario] = [
        .init("failure.connectionRefused", .failures, "Connection refused (closed port)", expect: .error(NSURLErrorCannotConnectToHost)) { r, id in
            await r.dataTask(R.request(URL(string: "http://127.0.0.1:9/net/echo")!, scenario: id, timeout: 10))
        },
        .init("failure.dns", .failures, "Unresolvable host (.invalid)", expect: .error(NSURLErrorCannotFindHost)) { r, id in
            await r.dataTask(R.request(URL(string: "https://expensestracker-ledger.invalid/api/records")!, scenario: id, timeout: 10))
        },
        .init("failure.timeout", .failures, "Request timeout (1s against a 4s response)", expect: .error(NSURLErrorTimedOut)) { r, id in
            await r.dataTask(R.request("/net/delay/4000", scenario: id, timeout: 1))
        },
        .init("failure.timeout.async", .failures, "Request timeout via async data(for:)", expect: .error(NSURLErrorTimedOut)) { r, id in
            await r.asyncData(for: R.request("/net/delay/4000", scenario: id, timeout: 1))
        },
        .init("failure.cancelled", .failures, "Cancelled after 200ms", expect: .error(NSURLErrorCancelled)) { r, id in
            await r.cancelledDataTask(R.request("/net/delay/3000", scenario: id), after: 0.2)
        },
        .init("failure.connectionLost", .failures, "Server hangs up mid-body", expect: .error(NSURLErrorNetworkConnectionLost)) { r, id in
            await r.dataTask(R.request("/net/drop", scenario: id))
        },
        .init("failure.tls", .failures, "TLS handshake against a plain-HTTP port", expect: .anyError) { r, id in
            await r.dataTask(R.request(URL(string: "https://127.0.0.1:\(LedgerStubServer.port)/net/echo")!, scenario: id, timeout: 10))
        },
        .init("failure.ats", .failures, "Plain HTTP blocked by App Transport Security", expect: .anyError) { r, id in
            await r.dataTask(R.request(URL(string: "http://example.com/expenses")!, scenario: id, timeout: 10))
        },
        .init("failure.unsupportedScheme", .failures, "Unsupported URL scheme", expect: .error(NSURLErrorUnsupportedURL)) { r, id in
            await r.dataTask(R.request(URL(string: "expensestracker://ledger/records")!, scenario: id))
        },
        .init("failure.delegate", .failures, "Connection refused via delegate session", expect: .error(NSURLErrorCannotConnectToHost)) { r, id in
            await r.delegateDataTask(R.request(URL(string: "http://127.0.0.1:9/net/echo")!, scenario: id, timeout: 10))
        },
        .init("failure.download", .failures, "Download task that loses its connection", expect: .error(NSURLErrorNetworkConnectionLost)) { r, id in
            await r.downloadTask(R.request("/net/drop", scenario: id))
        }
    ]

    // MARK: Manual reporting API

    private static let manualURL = URL(string: "https://api.expensestracker.example/v1/ledger")!

    private static let manual: [NetworkScenario] = [
        .init("manual.request.timer", .manual, "noticeNetworkRequest (NRTimer) 200", expect: .reported) { _, id in
            let timer = NRTimer()
            try? await Task.sleep(nanoseconds: 120_000_000)
            timer.stop()
            let body = Data(#"{"ok":true}"#.utf8)
            NewRelic.noticeNetworkRequest(for: manualURL.appendingPathComponent(id), httpMethod: "GET", with: timer,
                                          responseHeaders: ["Content-Type": "application/json"], statusCode: 200,
                                          bytesSent: 0, bytesReceived: UInt(body.count), responseData: body,
                                          traceHeaders: nil, andParams: nil)
            return manualOutcome(status: 200, ms: Int(timer.timeElapsedInMilliSeconds()))
        },
        .init("manual.request.times", .manual, "noticeNetworkRequest (start/end ms) 201", expect: .reported) { _, id in
            let end = Date().timeIntervalSince1970 * 1000
            NewRelic.noticeNetworkRequest(for: manualURL.appendingPathComponent(id), httpMethod: "POST",
                                          startTime: end - 340, endTime: end,
                                          responseHeaders: ["Content-Type": "application/json"], statusCode: 201,
                                          bytesSent: UInt(ledgerJSON.count), bytesReceived: 64, responseData: Data(),
                                          traceHeaders: nil, andParams: nil)
            return manualOutcome(status: 201, ms: 340)
        },
        .init("manual.request.serverError", .manual, "noticeNetworkRequest 500 with response body", expect: .reported) { _, id in
            let body = Data(#"{"error":"ledger unavailable","code":"E_LEDGER_DOWN"}"#.utf8)
            NewRelic.noticeNetworkRequest(for: manualURL.appendingPathComponent(id), httpMethod: "GET", with: NRTimer(),
                                          responseHeaders: ["Content-Type": "application/json"], statusCode: 500,
                                          bytesSent: 0, bytesReceived: UInt(body.count), responseData: body,
                                          traceHeaders: nil, andParams: nil)
            return manualOutcome(status: 500, ms: 0)
        },
        .init("manual.request.404", .manual, "noticeNetworkRequest 404", expect: .reported) { _, id in
            NewRelic.noticeNetworkRequest(for: manualURL.appendingPathComponent(id), httpMethod: "DELETE", with: NRTimer(),
                                          responseHeaders: [:], statusCode: 404, bytesSent: 0, bytesReceived: 0,
                                          responseData: Data(), traceHeaders: nil, andParams: nil)
            return manualOutcome(status: 404, ms: 0)
        },
        .init("manual.request.traced", .manual, "noticeNetworkRequest with generateDistributedTracingContext", expect: .reported) { _, id in
            let context = NewRelic.generateDistributedTracingContext()
            NewRelic.noticeNetworkRequest(for: manualURL.appendingPathComponent(id), httpMethod: "GET", with: NRTimer(),
                                          responseHeaders: [:], statusCode: 200, bytesSent: 0, bytesReceived: 128,
                                          responseData: Data(), traceHeaders: context, andParams: nil)
            var outcome = manualOutcome(status: 200, ms: 0)
            outcome.note = "trace.id \(context["trace.id"] ?? "?")"
            return outcome
        },
        .init("manual.request.params", .manual, "noticeNetworkRequest with params (tracked headers)", expect: .reported) { _, id in
            NewRelic.noticeNetworkRequest(for: manualURL.appendingPathComponent(id), httpMethod: "GET", with: NRTimer(),
                                          responseHeaders: [:], statusCode: 200, bytesSent: 0, bytesReceived: 32,
                                          responseData: Data(), traceHeaders: nil,
                                          andParams: [R.scenarioHeader: id, R.requestIDHeader: UUID().uuidString])
            return manualOutcome(status: 200, ms: 0)
        },
        .init("manual.failure.timer", .manual, "noticeNetworkFailure (NRTimer) timed out", expect: .reported) { _, id in
            let timer = NRTimer()
            try? await Task.sleep(nanoseconds: 80_000_000)
            timer.stop()
            NewRelic.noticeNetworkFailure(for: manualURL.appendingPathComponent(id), httpMethod: "GET", with: timer,
                                          andFailureCode: NSURLErrorTimedOut)
            return manualOutcome(error: NSURLErrorTimedOut, ms: Int(timer.timeElapsedInMilliSeconds()))
        },
        .init("manual.failure.times", .manual, "noticeNetworkFailure (start/end ms) cannot find host", expect: .reported) { _, id in
            let end = Date().timeIntervalSince1970 * 1000
            NewRelic.noticeNetworkFailure(for: manualURL.appendingPathComponent(id), httpMethod: "POST",
                                          startTime: end - 500, endTime: end, andFailureCode: NSURLErrorCannotFindHost)
            return manualOutcome(error: NSURLErrorCannotFindHost, ms: 500)
        },
        .init("manual.failure.traced", .manual, "noticeNetworkFailure with trace headers", expect: .reported) { _, id in
            let context = NewRelic.generateDistributedTracingContext()
            NewRelic.noticeNetworkFailure(for: manualURL.appendingPathComponent(id), httpMethod: "GET", with: NRTimer(),
                                          traceHeaders: context, andFailureCode: NSURLErrorCannotConnectToHost)
            var outcome = manualOutcome(error: NSURLErrorCannotConnectToHost, ms: 0)
            outcome.note = "trace.id \(context["trace.id"] ?? "?")"
            return outcome
        },
        .init("manual.failure.tracedTimes", .manual, "noticeNetworkFailure (start/end ms) with trace headers", expect: .reported) { _, id in
            let context = NewRelic.generateDistributedTracingContext()
            let end = Date().timeIntervalSince1970 * 1000
            NewRelic.noticeNetworkFailure(for: manualURL.appendingPathComponent(id), httpMethod: "PUT",
                                          startTime: end - 250, endTime: end,
                                          traceHeaders: context, andFailureCode: NSURLErrorSecureConnectionFailed)
            return manualOutcome(error: NSURLErrorSecureConnectionFailed, ms: 250)
        },
        .init("manual.failure.badServerResponse", .manual, "noticeNetworkFailure bad server response", expect: .reported) { _, id in
            NewRelic.noticeNetworkFailure(for: manualURL.appendingPathComponent(id), httpMethod: "GET", with: NRTimer(),
                                          andFailureCode: NSURLErrorBadServerResponse)
            return manualOutcome(error: NSURLErrorBadServerResponse, ms: 0)
        }
    ]

    private static func manualOutcome(status: Int? = nil, error: Int? = nil, ms: Int) -> NetworkOutcome {
        var outcome = NetworkOutcome()
        outcome.statusCode = status
        outcome.errorCode = error
        outcome.durationMs = ms
        outcome.note = "manual"
        return outcome
    }

    // MARK: Concurrency & repetition

    private static let concurrency: [NetworkScenario] = [
        .init("concurrency.parallel20", .concurrency, "20 requests in parallel", expect: .status(200)) { r, id in
            await burst(count: 20) { index in
                await r.dataTask(R.request("/net/delay/\(50 + index * 10)", scenario: id))
            }
        },
        .init("concurrency.parallelMixed", .concurrency, "Mixed parallel burst (2xx, 3xx, 4xx, 5xx, failure)", expect: .reported) { r, id in
            let requests = [
                R.request("/net/echo/\(id)", scenario: id),
                R.request("/net/status/404", scenario: id),
                R.request("/net/status/500", scenario: id),
                R.request(URL(string: "http://127.0.0.1:9/")!, scenario: id, timeout: 5),
                R.request("/net/bytes/65536", scenario: id),
                R.request("/net/redirect/302/2", scenario: id)
            ]
            return await burst(count: requests.count) { index in await r.dataTask(requests[index]) }
        },
        .init("concurrency.sequential", .concurrency, "5 dependent requests in sequence", expect: .status(200)) { r, id in
            let started = Date()
            var last = NetworkOutcome()
            var received = 0
            for step in 1...5 {
                last = await r.dataTask(R.request("/net/echo/\(id)?step=\(step)", scenario: id))
                received += last.bytesReceived
                guard last.statusCode == 200 else { break }
            }
            last.requestCount = 5
            last.bytesReceived = received
            last.durationMs = NetworkOutcome.elapsed(since: started)
            return last
        },
        .init("concurrency.repeated", .concurrency, "Same URL 10 times (aggregation)", expect: .status(200)) { r, id in
            let started = Date()
            var last = NetworkOutcome()
            for _ in 0..<10 {
                last = await r.dataTask(R.request("/net/echo/repeated", scenario: id))
            }
            last.requestCount = 10
            last.durationMs = NetworkOutcome.elapsed(since: started)
            return last
        },
        .init("concurrency.slow", .concurrency, "Slow 3s response", expect: .status(200)) { r, id in
            await r.dataTask(R.request("/net/delay/3000", scenario: id))
        },
        .init("concurrency.ledgerReload", .concurrency, "Ledger reload (the app's own GETs)", expect: .reported) { _, _ in
            let started = Date()
            await LedgerStore.shared.reload()
            var outcome = NetworkOutcome()
            outcome.requestCount = RecordKind.allCases.count
            outcome.durationMs = NetworkOutcome.elapsed(since: started)
            outcome.note = "LedgerStore"
            return outcome
        }
    ]

    /// Runs `count` requests concurrently. The outcome is the first non-200 seen, or the last 200.
    private static func burst(count: Int, _ make: @escaping (Int) async -> NetworkOutcome) async -> NetworkOutcome {
        let started = Date()
        let outcomes = await withTaskGroup(of: NetworkOutcome.self) { group in
            for index in 0..<count {
                group.addTask { await make(index) }
            }
            var collected: [NetworkOutcome] = []
            for await outcome in group { collected.append(outcome) }
            return collected
        }
        var outcome = outcomes.first { $0.statusCode != 200 } ?? outcomes.last ?? NetworkOutcome()
        let statuses = outcomes.map { $0.statusCode.map(String.init) ?? "err \($0.errorCode ?? 0)" }
        outcome.requestCount = count
        outcome.bytesReceived = outcomes.reduce(0) { $0 + $1.bytesReceived }
        outcome.durationMs = NetworkOutcome.elapsed(since: started)
        outcome.note = Dictionary(grouping: statuses, by: { $0 })
            .map { "\($0.value.count)× \($0.key)" }
            .sorted()
            .joined(separator: ", ")
        return outcome
    }

    // MARK: External hosts

    private static let external: [NetworkScenario] = [
        .init("external.get", .external, "GET postman-echo.com/get", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://postman-echo.com/get?source=expensestracker-ios")!, scenario: id, timeout: 20))
        },
        .init("external.post", .external, "POST postman-echo.com/post", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://postman-echo.com/post")!, scenario: id, method: "POST",
                                       body: ledgerJSON, contentType: "application/json", timeout: 20))
        },
        .init("external.async", .external, "async data(for:) postman-echo.com/headers", expect: .status(200)) { r, id in
            await r.asyncData(for: R.request(URL(string: "https://postman-echo.com/headers")!, scenario: id, timeout: 20))
        },
        .init("external.404", .external, "postman-echo.com/status/404", expect: .status(404)) { r, id in
            await r.dataTask(R.request(URL(string: "https://postman-echo.com/status/404")!, scenario: id, timeout: 20))
        },
        .init("external.500", .external, "postman-echo.com/status/500", expect: .status(500)) { r, id in
            await r.dataTask(R.request(URL(string: "https://postman-echo.com/status/500")!, scenario: id, timeout: 20))
        },
        .init("external.delay", .external, "postman-echo.com/delay/2", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://postman-echo.com/delay/2")!, scenario: id, timeout: 20))
        },
        .init("external.jsonplaceholder.get", .external, "GET jsonplaceholder /posts/1", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://jsonplaceholder.typicode.com/posts/1")!, scenario: id, timeout: 20))
        },
        .init("external.jsonplaceholder.post", .external, "POST jsonplaceholder /posts", expect: .status(201)) { r, id in
            await r.asyncData(for: R.request(URL(string: "https://jsonplaceholder.typicode.com/posts")!, scenario: id, method: "POST", body: ledgerJSON, contentType: "application/json", timeout: 20))
        },
        .init("external.jsonplaceholder.put", .external, "PUT jsonplaceholder /posts/1", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://jsonplaceholder.typicode.com/posts/1")!, scenario: id, method: "PUT", body: ledgerJSON, contentType: "application/json", timeout: 20))
        },
        .init("external.jsonplaceholder.patch", .external, "PATCH jsonplaceholder /posts/1 (delegate)", expect: .status(200)) { r, id in
            await r.delegateDataTask(R.request(URL(string: "https://jsonplaceholder.typicode.com/posts/1")!, scenario: id, method: "PATCH", body: ledgerJSON, contentType: "application/json", timeout: 20))
        },
        .init("external.jsonplaceholder.delete", .external, "DELETE jsonplaceholder /posts/1", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://jsonplaceholder.typicode.com/posts/1")!, scenario: id, method: "DELETE", timeout: 20))
        },
        .init("external.jsonplaceholder.large", .external, "jsonplaceholder /photos (~1 MB JSON)", expect: .status(200)) { r, id in
            await r.asyncData(for: R.request(URL(string: "https://jsonplaceholder.typicode.com/photos")!, scenario: id, timeout: 30))
        },
        .init("external.dummyjson.search", .external, "dummyjson product search", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://dummyjson.com/products/search?q=phone&limit=5")!, scenario: id, timeout: 20))
        },
        .init("external.dummyjson.delay", .external, "dummyjson with a 1.5 s server delay", expect: .status(200)) { r, id in
            await r.asyncData(for: R.request(URL(string: "https://dummyjson.com/products?limit=3&delay=1500")!, scenario: id, timeout: 20))
        },
        .init("external.dummyjson.404", .external, "dummyjson /http/404", expect: .status(404)) { r, id in
            await r.dataTask(R.request(URL(string: "https://dummyjson.com/http/404")!, scenario: id, timeout: 20))
        },
        .init("external.httpbin.redirect", .external, "httpbin 3-hop redirect", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://httpbin.org/redirect/3")!, scenario: id, timeout: 20))
        },
        .init("external.httpbin.bytes", .external, "httpbin 100 KB download task", expect: .status(200)) { r, id in
            await r.downloadTask(R.request(URL(string: "https://httpbin.org/bytes/102400?seed=7")!, scenario: id, timeout: 20))
        },
        .init("external.httpbin.upload", .external, "httpbin 64 KB upload task", expect: .status(200)) { r, id in
            await r.uploadTask(R.request(URL(string: "https://httpbin.org/post")!, scenario: id, method: "POST", contentType: "application/octet-stream", timeout: 30), from: R.payload(64 * 1024))
        },
        .init("external.httpbin.503", .external, "httpbin /status/503", expect: .status(503)) { r, id in
            await r.dataTask(R.request(URL(string: "https://httpbin.org/status/503")!, scenario: id, timeout: 20))
        },
        .init("external.httpbin.timeout", .external, "httpbin /delay/5 with a 2 s timeout", expect: .error(NSURLErrorTimedOut)) { r, id in
            await r.dataTask(R.request(URL(string: "https://httpbin.org/delay/5")!, scenario: id, timeout: 2))
        },
        .init("external.gzip", .external, "postman-echo.com/gzip (Content-Encoding: gzip)", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://postman-echo.com/gzip")!, scenario: id, timeout: 20))
        },
        .init("external.deflate", .external, "postman-echo.com/deflate (Content-Encoding: deflate)", expect: .status(200)) { r, id in
            await r.dataTask(R.request(URL(string: "https://postman-echo.com/deflate")!, scenario: id, timeout: 20))
        }
    ]
}
