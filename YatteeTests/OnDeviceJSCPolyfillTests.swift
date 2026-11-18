//
//  OnDeviceJSCPolyfillTests.swift
//  Yattee
//
//  Checks that response bodies from the tvOS JavaScriptCore fetch polyfill decode as UTF-8.
//

import Foundation
import JavaScriptCore
import Testing

@Suite("OnDevice JSC polyfills")
struct OnDeviceJSCPolyfillTests {
    @Test("Response.text() decodes UTF-8 bytes")
    func responseTextIsUTF8() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Yattee/Resources/ondevice-jsc-polyfills.js")
        let ctx = try #require(JSContext())
        ctx.evaluateScript(try String(contentsOf: url, encoding: .utf8))
        let sample = "café ñandú 東京 😀 Beyoncé ’“”"
        ctx.setObject(sample, forKeyedSubscript: "sample" as NSString)
        // whatwg-fetch settles synchronously-resolved promises in the microtask queue, drained before evaluateScript returns.
        ctx.evaluateScript("new Response(new TextEncoder().encode(sample)).text().then(t => { globalThis.out = t })")
        #expect(ctx.objectForKeyedSubscript("out").toString() == sample)
    }
}
