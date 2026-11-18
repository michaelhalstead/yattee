# JavaScriptCore polyfills (tvOS)

tvOS has no WKWebView, so `OnDeviceJSCRuntime.swift` runs `ondevice.js` in a plain `JSContext`.
`jsc-polyfills.js` supplies the Web APIs it needs (URL, fetch, AbortController, structuredClone,
TextEncoder/Decoder, atob/btoa, crypto, Event/EventTarget, navigator) and a `webkit.messageHandlers.ytFetch`
shim over the native `__nativeFetch`, so `ondevice.js` runs unmodified. No DOM: BotGuard is unavailable, so
tvOS gets HD adaptive URLs from the VISIONOS client (no PO token).

The bundle's dependencies are deliberately not in `package.json`; only the built output is committed.
To rebuild `Yattee/Resources/ondevice-jsc-polyfills.js`:

```sh
mkdir /tmp/jsc-polyfills && cp jsc-polyfills.js /tmp/jsc-polyfills/ && cd /tmp/jsc-polyfills
npm init -y && npm install core-js@3.51.0 whatwg-fetch@3.6.20 abortcontroller-polyfill@1.7.8 esbuild@0.28.2
npx esbuild jsc-polyfills.js --bundle --format=iife --platform=browser --target=safari18 --minify \
  --banner:js='globalThis.self=globalThis;globalThis.global=globalThis;' \
  --outfile=<repo>/Yattee/Resources/ondevice-jsc-polyfills.js
```
