//
//  NRMAAsyncURLSessionHelper.swift
//  Agent
//
//  Copyright © 2026 New Relic. All rights reserved.
//

import Foundation

// Runs Swift async URLSession calls for Objective-C tests. URLSession creates these tasks without
// going through the -dataTaskWithRequest: family the agent swizzles, so only the -setState:
// instrumentation sees them.
@objc(NRMAAsyncURLSessionHelper)
final class NRMAAsyncURLSessionHelper: NSObject {

    @objc(dataForRequest:session:completion:)
    static func data(for request: URLRequest, session: URLSession, completion: @escaping () -> Void) {
        guard #available(iOS 15.0, tvOS 15.0, *) else {
            completion()
            return
        }
        Task {
            _ = try? await session.data(for: request)
            completion()
        }
    }

    @objc(uploadForRequest:body:session:completion:)
    static func upload(for request: URLRequest, body: Data, session: URLSession, completion: @escaping () -> Void) {
        guard #available(iOS 15.0, tvOS 15.0, *) else {
            completion()
            return
        }
        Task {
            _ = try? await session.upload(for: request, from: body)
            completion()
        }
    }
}
