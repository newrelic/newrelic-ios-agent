//
//  ScreenTraffic.swift
//  ExpensesTracker
//
//  The HTTP traffic each screen sends when it appears (NR-663461). It exists to exercise how the agent
//  attributes MobileRequest / MobileRequestError events to views — `currentView` and
//  `currentViewInstanceId` — which the HTTP Requests "By view" UI (NR-600323) is built on.
//
//  Every request carries two tracked headers (NewRelicConfig adds both to the agent's tracked headers):
//
//      X-ExpensesTracker-Screen     the ViewName of the screen that sent it ("App Launch" before any view)
//      X-ExpensesTracker-Scenario   "screen.<screen>.<n>", stable per call
//
//  so attribution can be checked straight from NRDB: wherever `currentView` differs from the screen
//  header, the agent credited the request to some other view.
//
//      SELECT count(*) FROM MobileRequest, MobileRequestError
//        WHERE `X-ExpensesTracker-Screen` IS NOT NULL
//        FACET `X-ExpensesTracker-Screen`, currentView SINCE 1 hour ago
//
//  The plans are fixed — same hosts, paths, methods, bodies and styles on every appearance — so two
//  LambdaTest runs that walk the same screens send the same requests. Response times from the public
//  hosts naturally vary; nothing else does.
//
//  Hosts, so domain breakdowns have several rows:
//
//      jsonplaceholder.typicode.com   REST CRUD (posts, users, comments, todos, photos)
//      dummyjson.com                  products, carts, auth; `delay=` gives a server-side delay
//      httpbin.org                    statuses, redirects, sized bytes, delays, PNG, uploads
//      postman-echo.com               the host the Android ExpensesTracker app uses
//      127.0.0.1 (LedgerStubServer)   the ledger itself, and the connection-refused failure
//
//  Two attribution edge cases are deliberate:
//
//    * App Launch — `sendLaunchTraffic()` runs from didFinishLaunching, before any view exists. One request
//      is local and usually finishes before the Splash appears; the other is remote and usually does not.
//    * Splash → next screen — the Splash sends a request with a 3 s server delay and moves on after about
//      1.3 s, so it finishes on Login (or Home, when already signed in). The agent stamps `currentView`
//      at completion, so this is the request whose screen header and currentView should disagree.
//

import Foundation
import NewRelic

enum ScreenTraffic {

    static let screenHeader = "X-ExpensesTracker-Screen"
    static let launchScreen = "App Launch"

    // MARK: - Plan types

    enum Host: String {
        case jsonPlaceholder = "https://jsonplaceholder.typicode.com"
        case dummyJSON       = "https://dummyjson.com"
        case httpbin         = "https://httpbin.org"
        case postmanEcho     = "https://postman-echo.com"
        case ledger          = "http://127.0.0.1:8081"
        /// Nothing listens on port 9 (discard), so connecting is refused immediately.
        case refused         = "http://127.0.0.1:9"
    }

    /// The URLSession API a call goes through. Only URLRequest-based APIs, so every call carries the
    /// screen header.
    enum Style: String {
        case completion, async, delegate, upload, delegateUpload, download, delegateDownload, combine, cancelled
    }

    struct Call {
        let host: Host
        let method: String
        let path: String
        var style: Style = .completion
        /// Request body size in bytes; 0 sends no body. Ignored when `json` is set.
        var bodyBytes = 0
        /// An exact JSON body, for endpoints that validate what they are sent.
        var json: String?
        var timeout: TimeInterval = 30
    }

    enum Step {
        case one(Call)
        /// All at once.
        case parallel([Call])
        /// One after another, each waiting for the last.
        case sequence([Call])
    }

    // MARK: - Sending

    /// Sends the screen's plan in the background. Called each time the screen appears.
    static func send(for view: ViewName) {
        send(plan(for: view), screen: view.rawValue)
    }

    /// The pre-first-view edge case; see the header comment.
    static func sendLaunchTraffic() {
        send([
            .parallel([
                Call(host: .ledger, method: "GET", path: "/net/echo/launch-config"),
                Call(host: .dummyJSON, method: "GET", path: "/products/category-list", style: .async)
            ])
        ], screen: launchScreen)
    }

    private static func send(_ steps: [Step], screen: String) {
        guard !steps.isEmpty else { return }
        Task.detached {
            var index = 0
            for step in steps {
                switch step {
                case .one(let call):
                    index += 1
                    await perform(call, screen: screen, index: index)
                case .sequence(let calls):
                    for call in calls {
                        index += 1
                        await perform(call, screen: screen, index: index)
                    }
                case .parallel(let calls):
                    let first = index + 1
                    index += calls.count
                    await withTaskGroup(of: Void.self) { group in
                        for (offset, call) in calls.enumerated() {
                            group.addTask { await perform(call, screen: screen, index: first + offset) }
                        }
                    }
                }
            }
        }
    }

    private static func perform(_ call: Call, screen: String, index: Int) async {
        let runner = NetworkScenarioRunner.shared
        let slug = screen.lowercased().replacingOccurrences(of: " ", with: "-")
        let scenario = "screen.\(slug).\(index)"
        let body = call.json.map { Data($0.utf8) } ?? (call.bodyBytes > 0 ? Self.body(call.bodyBytes) : nil)
        let request = NetworkScenarioRunner.request(
            URL(string: call.host.rawValue + call.path)!,
            scenario: scenario,
            method: call.method,
            body: call.style == .upload || call.style == .delegateUpload ? nil : body,
            contentType: body == nil ? nil : "application/json",
            headers: [screenHeader: screen],
            timeout: call.timeout
        )

        let outcome: NetworkOutcome
        switch call.style {
        case .completion:       outcome = await runner.dataTask(request)
        case .async:            outcome = await runner.asyncData(for: request)
        case .delegate:         outcome = await runner.delegateDataTask(request)
        case .upload:           outcome = await runner.uploadTask(request, from: body ?? Data())
        case .delegateUpload:   outcome = await runner.delegateUploadTask(request, from: body ?? Data())
        case .download:         outcome = await runner.downloadTask(request)
        case .delegateDownload: outcome = await runner.delegateDownloadTask(request)
        case .combine:          outcome = await runner.combineDataTask(request)
        case .cancelled:        outcome = await runner.cancelledDataTask(request, after: 0.3)
        }
        appLog("[ScreenTraffic] \(screen) #\(index) \(call.method) \(call.host.rawValue)\(call.path) "
               + "[\(call.style.rawValue)] → \(outcome.summary)")
    }

    /// A JSON body of exactly `count` bytes, so request sizes are fixed.
    private static func body(_ count: Int) -> Data {
        let prefix = #"{"source":"expensestracker-ios","padding":""#
        let suffix = #""}"#
        let padding = max(0, count - prefix.utf8.count - suffix.utf8.count)
        return Data((prefix + String(repeating: "x", count: padding) + suffix).utf8)
    }

    // MARK: - The plans

    // swiftlint:disable:next function_body_length
    static func plan(for view: ViewName) -> [Step] {
        switch view {
        case .splash:
            return [
                .one(Call(host: .jsonPlaceholder, method: "GET", path: "/users/1")),
                // Outlives the Splash: see the header comment.
                .one(Call(host: .dummyJSON, method: "GET", path: "/products?limit=5&delay=3000", style: .async))
            ]

        case .login:
            return [
                .one(Call(host: .httpbin, method: "GET", path: "/get")),
                .sequence([
                    // dummyjson's public demo account.
                    Call(host: .dummyJSON, method: "POST", path: "/auth/login",
                         json: #"{"username":"emilys","password":"emilyspass","expiresInMins":5}"#),
                    Call(host: .httpbin, method: "GET", path: "/status/401")
                ])
            ]

        case .registration:
            return [
                .one(Call(host: .jsonPlaceholder, method: "POST", path: "/users", style: .delegate, bodyBytes: 512)),
                .one(Call(host: .httpbin, method: "GET", path: "/status/409"))
            ]

        case .forgotPassword:
            return [
                .one(Call(host: .postmanEcho, method: "POST", path: "/post", style: .upload, bodyBytes: 1024)),
                .one(Call(host: .httpbin, method: "GET", path: "/delay/1", style: .async))
            ]

        case .home:
            return [
                .parallel([
                    Call(host: .dummyJSON, method: "GET", path: "/users/1", style: .async),
                    Call(host: .jsonPlaceholder, method: "GET", path: "/posts?userId=1"),
                    Call(host: .dummyJSON, method: "GET", path: "/carts/user/1", style: .delegate),
                    Call(host: .httpbin, method: "GET", path: "/uuid")
                ])
            ]

        case .dashboard:
            return [
                .parallel([
                    Call(host: .dummyJSON, method: "GET", path: "/products?limit=10", style: .async),
                    Call(host: .jsonPlaceholder, method: "GET", path: "/todos?userId=1"),
                    Call(host: .httpbin, method: "GET", path: "/bytes/16384?seed=1", style: .download),
                    Call(host: .ledger, method: "GET", path: "/income", style: .async)
                ]),
                .sequence([
                    Call(host: .httpbin, method: "GET", path: "/redirect/2"),
                    Call(host: .postmanEcho, method: "GET", path: "/status/500"),
                    Call(host: .jsonPlaceholder, method: "GET", path: "/photos", style: .async)
                ])
            ]

        case .income:
            return [
                .sequence([
                    Call(host: .jsonPlaceholder, method: "GET", path: "/posts/1"),
                    Call(host: .jsonPlaceholder, method: "PUT", path: "/posts/1", style: .async, bodyBytes: 256),
                    Call(host: .jsonPlaceholder, method: "PATCH", path: "/posts/1", style: .async, bodyBytes: 64)
                ]),
                .one(Call(host: .httpbin, method: "GET", path: "/status/404"))
            ]

        case .expense:
            return [
                .parallel([
                    Call(host: .dummyJSON, method: "POST", path: "/carts/add", style: .delegate,
                         json: #"{"userId":1,"products":[{"id":1,"quantity":2},{"id":7,"quantity":1}]}"#),
                    Call(host: .dummyJSON, method: "DELETE", path: "/carts/1", style: .delegate),
                    Call(host: .httpbin, method: "GET", path: "/status/503", style: .delegate)
                ]),
                // Times out: 2 s allowed, 5 s to respond.
                .one(Call(host: .httpbin, method: "GET", path: "/delay/5", timeout: 2))
            ]

        case .addRecord:
            return [
                .one(Call(host: .httpbin, method: "POST", path: "/post", style: .upload, bodyBytes: 32 * 1024)),
                .one(Call(host: .dummyJSON, method: "GET", path: "/products/categories", style: .async))
            ]

        case .updateRecord:
            return [
                .sequence([
                    Call(host: .dummyJSON, method: "PATCH", path: "/products/1", style: .async, bodyBytes: 96),
                    Call(host: .jsonPlaceholder, method: "DELETE", path: "/posts/1")
                ]),
                .one(Call(host: .refused, method: "GET", path: "/ledger/sync", timeout: 10))
            ]

        case .sideMenu:
            return [
                .one(Call(host: .jsonPlaceholder, method: "GET", path: "/users/1/albums")),
                // Cancelled 300 ms in, long before the 3 s delay ends.
                .one(Call(host: .httpbin, method: "GET", path: "/delay/3", style: .cancelled))
            ]

        case .testMenu:
            return [
                .one(Call(host: .postmanEcho, method: "GET", path: "/get?menu=newrelic", style: .combine))
            ]

        case .networkRequests:
            return [
                .one(Call(host: .postmanEcho, method: "GET", path: "/headers", style: .async)),
                .one(Call(host: .httpbin, method: "GET", path: "/redirect-to?url=%2Fget"))
            ]

        case .swiftUIExpenseList:
            return [
                .parallel([
                    Call(host: .dummyJSON, method: "GET", path: "/products?limit=20", style: .async),
                    Call(host: .httpbin, method: "GET", path: "/image/png", style: .delegateDownload)
                ]),
                .sequence([
                    Call(host: .jsonPlaceholder, method: "GET", path: "/comments?postId=1", style: .async),
                    Call(host: .jsonPlaceholder, method: "GET", path: "/comments?postId=2", style: .async)
                ])
            ]

        case .swiftUIExpenseDetail:
            return [
                .one(Call(host: .dummyJSON, method: "GET", path: "/products/1", style: .async)),
                .parallel([
                    Call(host: .httpbin, method: "GET", path: "/bytes/262144?seed=2", style: .download),
                    Call(host: .postmanEcho, method: "GET", path: "/delay/1", style: .async)
                ])
            ]

        case .swiftUIAddExpense:
            return [
                .one(Call(host: .dummyJSON, method: "POST", path: "/products/add", style: .async, bodyBytes: 200)),
                .one(Call(host: .httpbin, method: "POST", path: "/anything", style: .delegateUpload, bodyBytes: 4096)),
                .one(Call(host: .postmanEcho, method: "GET", path: "/status/422", style: .async))
            ]
        }
    }
}
