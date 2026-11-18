//
//  OnDeviceJSCRuntime.swift
//  Yattee
//
//  tvOS has no WebKit: runs the bundled YouTube.js (ondevice.js) in a plain JSContext with
//  Web API polyfills (ondevice-jsc-polyfills.js, see ondevice-js/README-jsc.md). Same interface as
//  the WKWebView runtime. Also holds the fetch bridge both runtimes share.
//

import Foundation

// MARK: - fetch bridge

enum OnDeviceFetch {
    /// Performs one `fetch` for YouTube.js. `request` is `{url, method, headers, body}`; bodies in and out are base64
    /// so binary payloads survive the bridge. Returns `{status, headers, body}`.
    nonisolated static func perform(_ request: [String: Any]) async throws -> [String: any Sendable] {
        guard let urlString = request["url"] as? String, let url = URL(string: urlString) else {
            throw APIError.invalidRequest
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request["method"] as? String ?? "GET"
        for (field, value) in request["headers"] as? [String: String] ?? [:] {
            urlRequest.setValue(value, forHTTPHeaderField: field)
        }
        if let encoded = request["body"] as? String {
            urlRequest.httpBody = Data(base64Encoded: encoded)
        }
        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for case let (field as String, value as String) in http?.allHeaderFields ?? [:] {
            // URLSession already decoded the body, so these no longer describe it.
            if ["content-encoding", "content-length"].contains(field.lowercased()) { continue }
            headers[field] = value
        }
        return ["status": http?.statusCode ?? 200, "headers": headers, "body": data.base64EncodedString()]
    }
}

#if !canImport(WebKit)
import JavaScriptCore

/// All JSContext access happens on the main actor; JS callbacks (timers, fetch replies) are delivered there too.
@MainActor
final class OnDeviceJSRuntime {
    static let shared = OnDeviceJSRuntime()

    /// Kept for the app's lifetime so YouTube.js keeps its session and player script cached.
    private var context: JSContext?
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var nextCallID = 1
    private var timers: [Int: Task<Void, Never>] = [:]
    private var nextTimerID = 1

    func search(query: String, page: Int) async throws -> Data {
        try await call("search", [query, page])
    }

    func video(id: String) async throws -> Data {
        try await call("video", [id])
    }

    /// Calls `YT.<function>(...arguments)`; the dictionary values are passed in sorted key order.
    func invoke(_ function: String, _ arguments: [String: any Sendable]) async throws -> Data {
        try await call(function, arguments.keys.sorted().map { arguments[$0]! })
    }

    // MARK: - Private

    private func call(_ function: String, _ arguments: [Any]) async throws -> Data {
        let context = try loadedContext()
        let id = nextCallID
        nextCallID += 1
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            context.objectForKeyedSubscript("__ytCall").call(withArguments: [id, function, arguments])
        }
    }

    private func finish(_ id: Int, result: JSValue, error: JSValue) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        if !error.isNull, !error.isUndefined {
            continuation.resume(throwing: APIError.serverError(error.toString() ?? "On-device source failed"))
        } else if result.isString, let json = result.toString() {
            continuation.resume(returning: Data(json.utf8))
        } else {
            continuation.resume(throwing: APIError.decodingError("On-device source returned no data"))
        }
    }

    private func loadedContext() throws -> JSContext {
        if let context { return context }
        let scripts = try ["ondevice-jsc-polyfills", "ondevice"].map { name in
            guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
                  let source = try? String(contentsOf: url, encoding: .utf8) else {
                throw APIError.unknown("\(name).js is missing from the app bundle")
            }
            return (url, source)
        }
        guard let context = JSContext() else { throw APIError.unknown("Could not create a JavaScript context") }
        context.exceptionHandler = { _, exception in
            LoggingService.shared.error("On-device JS exception: \(exception?.toString() ?? "?")", category: .api)
        }
        installNatives(in: context)
        for (url, source) in scripts {
            context.evaluateScript(source, withSourceURL: url)
        }
        context.evaluateScript("""
            globalThis.__ytCall = (id, fn, args) => YT[fn](...args).then(
                (r) => __ytDone(id, r, null), (e) => __ytDone(id, null, String(e?.message ?? e)))
            """)
        guard context.objectForKeyedSubscript("YT").isObject else {
            throw APIError.unknown("On-device source failed to start")
        }
        self.context = context
        return context
    }

    // MARK: - Natives

    // JSC invokes these blocks synchronously on the thread evaluating JS, which is always the main actor here.
    private func installNatives(in context: JSContext) {
        let log: @convention(block) () -> Void = {
            let message = (JSContext.currentArguments() ?? []).compactMap { ($0 as? JSValue)?.toString() }.joined(separator: " ")
            LoggingService.shared.debug("On-device JS: \(message)", category: .api)
        }
        let console = JSValue(newObjectIn: context)
        for level in ["log", "info", "warn", "error", "debug"] {
            console?.setObject(log, forKeyedSubscript: level as NSString)
        }
        context.setObject(console, forKeyedSubscript: "console" as NSString)

        let setTimeout: @convention(block) (JSValue, Double) -> Int = { [weak self] function, milliseconds in
            MainActor.assumeIsolated {
                guard let self else { return 0 }
                let id = self.nextTimerID
                self.nextTimerID += 1
                nonisolated(unsafe) let function = function
                nonisolated(unsafe) let extra = Array((JSContext.currentArguments() ?? []).dropFirst(2))
                let delay = milliseconds.isNaN ? 0 : max(0, milliseconds)
                self.timers[id] = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard !Task.isCancelled, self?.timers.removeValue(forKey: id) != nil else { return }
                    function.call(withArguments: extra)
                }
                return id
            }
        }
        let clearTimeout: @convention(block) (Int) -> Void = { [weak self] id in
            MainActor.assumeIsolated { self?.timers.removeValue(forKey: id)?.cancel() }
        }
        context.setObject(setTimeout, forKeyedSubscript: "setTimeout" as NSString)
        context.setObject(clearTimeout, forKeyedSubscript: "clearTimeout" as NSString)

        let randomBytes: @convention(block) (Int) -> [UInt8] = { count in
            (0..<count).map { _ in UInt8.random(in: .min ... .max) }
        }
        context.setObject(randomBytes, forKeyedSubscript: "__randomBytes" as NSString)

        let nativeFetch: @convention(block) (JSValue, JSValue, JSValue) -> Void = { request, resolve, reject in
            nonisolated(unsafe) let request = request.toDictionary() as? [String: Any] ?? [:]
            nonisolated(unsafe) let resolve = resolve
            nonisolated(unsafe) let reject = reject
            Task { @MainActor in
                do {
                    let response = try await OnDeviceFetch.perform(request)
                    resolve.call(withArguments: [response])
                } catch {
                    reject.call(withArguments: [error.localizedDescription])
                }
            }
        }
        context.setObject(nativeFetch, forKeyedSubscript: "__nativeFetch" as NSString)

        let done: @convention(block) (Int, JSValue, JSValue) -> Void = { [weak self] id, result, error in
            MainActor.assumeIsolated { self?.finish(id, result: result, error: error) }
        }
        context.setObject(done, forKeyedSubscript: "__ytDone" as NSString)
    }
}
#endif
