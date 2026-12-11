//
//  LedgerStubServer+NetworkLab.swift
//  ExpensesTracker
//
//  The routes behind the Network Requests screen (NetworkRequestsViewController). Each one exists to make
//  the agent record one particular shape of request: a status, a redirect, a payload size, a content
//  type, or a way for the connection to fail. Like the ledger routes they are served in-process, so every
//  outcome is deterministic and none depends on a third-party host being up.
//
//  Routes (any method unless stated):
//
//      /net/echo[/:tag]                 → 200 with a JSON echo of the method, path, query, body size and
//                                         the tracing headers the agent added. HEAD gets headers only;
//                                         OPTIONS gets 204 with an Allow header.
//      GET /net/status/:code[/:nonce]   → that status, with a body unless the status forbids one
//                                         (1xx, 204, 304). Content-Length is always set, unlike
//                                         /simulate/status, which closes the connection to end the body.
//      /net/redirect/:code/:hops        → :hops redirects of type :code (301/302/303/307/308), then echo
//      GET /net/redirect-loop/:n        → redirects to itself forever; URLSession gives up after 16
//      GET /net/delay/:ms               → 200 after :ms
//      GET /net/bytes/:count            → :count bytes of application/octet-stream, Content-Length set
//      GET /net/chunked/:count          → :count bytes in 8 pieces with no Content-Length, so the body
//                                         is delimited by the connection closing
//      GET /net/content/:kind           → json | text | html | xml | png | octet | empty
//      GET /net/drop                    → promises 4096 bytes, sends 16, and hangs up (-1005)
//      GET /net/account/:id/card/:card  → 200; the URL carries "sensitive" digits that the URL regex
//                                         rules in NewRelicConfig rewrite before the agent reports it
//      POST /net/graphql                → a GraphQL-shaped response; `?errors=1` returns 200 with an
//                                         `errors` array, which is how GraphQL reports failure
//

import Foundation
import UIKit

extension LedgerStubServer {

    func registerNetworkLabRoutes() {
        let echo: (HttpRequest) -> HttpResponse = { request in
            switch request.method {
            case "HEAD":
                return Self.respond(200, headers: ["X-Echo-Method": "HEAD"], body: nil)
            case "OPTIONS":
                return Self.respond(204, headers: ["Allow": "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"],
                                    body: nil)
            default:
                return Self.respond(200, json: Self.echoPayload(for: request))
            }
        }
        server["/net/echo"] = echo
        server["/net/echo/:tag"] = echo

        let status: (HttpRequest) -> HttpResponse = { request in
            let code = Int(request.params[":code"] ?? "") ?? 500
            let forbidsBody = (100..<200).contains(code) || code == 204 || code == 304
            return Self.respond(code,
                                headers: ["X-Simulated-Status": "\(code)"],
                                body: forbidsBody ? nil : Data("{\"status\":\(code)}".utf8),
                                contentType: "application/json")
        }
        server.GET["/net/status/:code"] = status
        server.GET["/net/status/:code/:nonce"] = status

        // Any method: the 303 and 307 scenarios POST to it to show which redirects keep the method.
        server["/net/redirect/:code/:hops"] = { request in
            let code = Int(request.params[":code"] ?? "") ?? 302
            let hops = Int(request.params[":hops"] ?? "") ?? 1
            let location = hops > 1
                ? "\(LedgerStubServer.baseURL)/net/redirect/\(code)/\(hops - 1)"
                : "\(LedgerStubServer.baseURL)/net/echo/redirected"
            return Self.respond(code, headers: ["Location": location], body: nil)
        }

        server.GET["/net/redirect-loop/:n"] = { request in
            let next = (Int(request.params[":n"] ?? "") ?? 0) + 1
            return Self.respond(302,
                                headers: ["Location": "\(LedgerStubServer.baseURL)/net/redirect-loop/\(next)"],
                                body: nil)
        }

        server.GET["/net/delay/:ms"] = { request in
            let milliseconds = Int(request.params[":ms"] ?? "") ?? 1000
            Thread.sleep(forTimeInterval: Double(milliseconds) / 1000)
            return Self.respond(200, json: ["delayed_ms": milliseconds])
        }

        server.GET["/net/bytes/:count"] = { request in
            let count = min(Int(request.params[":count"] ?? "") ?? 1024, 50 * 1024 * 1024)
            return Self.respond(200, headers: [:], body: Self.filler(count), contentType: "application/octet-stream")
        }

        server.GET["/net/chunked/:count"] = { request in
            let count = min(Int(request.params[":count"] ?? "") ?? 8192, 10 * 1024 * 1024)
            let body = Self.filler(count)
            let pieceSize = max(1, count / 8)
            // .raw without a Content-Length: Swifter closes the connection after the writer returns, which
            // is what ends the body for the client.
            return .raw(200, "OK", ["Content-Type": "application/octet-stream"]) { writer in
                var offset = 0
                while offset < body.count {
                    let end = min(offset + pieceSize, body.count)
                    try writer.write(body.subdata(in: offset..<end))
                    offset = end
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }

        let png = Self.samplePNG()
        server.GET["/net/content/:kind"] = { request in
            switch request.params[":kind"] ?? "" {
            case "json":
                return Self.respond(200, json: ["kind": "json", "items": [1, 2, 3], "nested": ["ok": true]])
            case "text":
                return Self.respond(200, headers: [:], body: Data("plain text body\n".utf8),
                                    contentType: "text/plain; charset=utf-8")
            case "html":
                return Self.respond(200, headers: [:],
                                    body: Data("<!doctype html><html><body><h1>ExpensesTracker</h1></body></html>".utf8),
                                    contentType: "text/html; charset=utf-8")
            case "xml":
                return Self.respond(200, headers: [:],
                                    body: Data("<?xml version=\"1.0\"?><ledger><record amount=\"1\"/></ledger>".utf8),
                                    contentType: "application/xml")
            case "png":
                return Self.respond(200, headers: [:], body: png, contentType: "image/png")
            case "octet":
                return Self.respond(200, headers: [:], body: Self.filler(2048), contentType: "application/octet-stream")
            case "empty":
                return Self.respond(200, headers: [:], body: Data(), contentType: "application/json")
            default:
                return Self.respond(404, json: ["error": "unknown content kind"])
            }
        }

        server.GET["/net/drop"] = { _ in
            .raw(200, "OK", ["Content-Type": "application/octet-stream", "Content-Length": "4096"]) { writer in
                try writer.write(Self.filler(16))
                // Returning closes the socket 4080 bytes short of what was promised.
            }
        }

        server.GET["/net/account/:id/card/:card"] = { request in
            Self.respond(200, json: ["account": "received", "path": request.path])
        }

        server.POST["/net/graphql"] = { request in
            let operation = request.headers["x-apollo-operation-name"] ?? "unknown"
            let wantsErrors = request.queryParams.contains { $0.0 == "errors" && $0.1 == "1" }
            if wantsErrors {
                return Self.respond(200, json: [
                    "data": NSNull(),
                    "errors": [["message": "Simulated resolver failure", "path": [operation]]]
                ])
            }
            return Self.respond(200, json: [
                "data": ["ledger": ["operation": operation, "total": 4970, "currency": "USD"]]
            ])
        }
    }

    // MARK: - Response helpers

    /// A response with an explicit Content-Length, for any status. Swifter's typed cases only cover a
    /// handful of statuses and some of them omit the length, which would leave the body delimited by the
    /// connection closing — a different shape of response from the one most scenarios mean to send.
    fileprivate static func respond(_ code: Int,
                                    headers: [String: String],
                                    body: Data?,
                                    contentType: String? = nil) -> HttpResponse {
        var allHeaders = headers
        allHeaders["Content-Length"] = "\(body?.count ?? 0)"
        if let contentType, body != nil {
            allHeaders["Content-Type"] = contentType
        }
        let writer: ((HttpResponseBodyWriter) throws -> Void)? = body.map { data in
            { try $0.write(data) }
        }
        return .raw(code, HTTPURLResponse.localizedString(forStatusCode: code).capitalized, allHeaders, writer)
    }

    fileprivate static func respond(_ code: Int, json: Any) -> HttpResponse {
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data("{}".utf8)
        return respond(code, headers: [:], body: data, contentType: "application/json")
    }

    /// What the server actually received. The tracing headers are echoed so a scenario can show that the
    /// agent injected them (or, for an excluded host, that it did not).
    private static func echoPayload(for request: HttpRequest) -> [String: Any] {
        let interestingHeaders = ["traceparent", "tracestate", "newrelic",
                                  "x-expensestracker-scenario", "x-request-id",
                                  "content-type", "content-length", "user-agent"]
        var headers: [String: String] = [:]
        for name in interestingHeaders {
            if let value = request.headers[name] { headers[name] = value }
        }
        return [
            "method": request.method,
            "path": request.path,
            "query": Dictionary(request.queryParams, uniquingKeysWith: { _, last in last }),
            "body_bytes": request.body.count,
            "headers": headers
        ]
    }

    private static func filler(_ count: Int) -> Data {
        let pattern = Array("expensestracker-".utf8)
        var bytes = [UInt8](repeating: 0, count: count)
        for index in 0..<count {
            bytes[index] = pattern[index % pattern.count]
        }
        return Data(bytes)
    }

    private static func samplePNG() -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32))
        let image = renderer.image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        return image.pngData() ?? Data()
    }
}
