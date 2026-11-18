// Web API surface ondevice.js needs when it runs in a plain JavaScriptCore context (tvOS has no WKWebView).
// Native globals provided by OnDeviceJSCRuntime.swift: console, setTimeout, clearTimeout, __randomBytes, __nativeFetch.
// Build: see README-jsc.md. `self`/`global` aliases come from the esbuild banner so they exist before core-js loads.
import 'core-js/actual/url';
import 'core-js/actual/url-search-params';
import 'whatwg-fetch';
import 'core-js/actual/structured-clone';
import 'abortcontroller-polyfill/dist/abortcontroller-polyfill-only';
const b64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
globalThis.btoa ??= (s) => { let o = ''; for (let i = 0; i < s.length; i += 3) { const a = s.charCodeAt(i), b = s.charCodeAt(i + 1), c = s.charCodeAt(i + 2); o += b64[a >> 2] + b64[((a & 3) << 4) | (b >> 4 || 0)] + (isNaN(b) ? '=' : b64[((b & 15) << 2) | (c >> 6 || 0)]) + (isNaN(c) ? '=' : b64[c & 63]); } return o; };
globalThis.atob ??= (s) => { s = s.replace(/[^A-Za-z0-9+/]/g, ''); let o = '', bits = 0, n = 0; for (const ch of s) { bits = (bits << 6) | b64.indexOf(ch); n += 6; if (n >= 8) { n -= 8; o += String.fromCharCode((bits >> n) & 255); } } return o; };
globalThis.crypto ??= { getRandomValues: (a) => { const r = __randomBytes(a.byteLength); new Uint8Array(a.buffer, a.byteOffset, a.byteLength).set(r); return a; } };
class Event { constructor(type, init = {}) { this.type = type; this.detail = init.detail; this.defaultPrevented = false; } preventDefault() { this.defaultPrevented = true; } }
class CustomEvent extends Event {}
class EventTarget { #l = new Map(); addEventListener(t, f) { (this.#l.get(t) ?? this.#l.set(t, new Set()).get(t)).add(f); } removeEventListener(t, f) { this.#l.get(t)?.delete(f); } dispatchEvent(e) { for (const f of [...(this.#l.get(e.type) ?? [])]) typeof f === 'function' ? f.call(this, e) : f.handleEvent(e); return !e.defaultPrevented; } }
globalThis.Event ??= Event; globalThis.CustomEvent ??= CustomEvent; globalThis.EventTarget ??= EventTarget;
globalThis.navigator ??= { userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.6 Safari/605.1.15', language: 'en-US', languages: ['en-US'] };
// Same contract as OnDeviceJSRuntime's ytFetch message handler: {url,method,headers,body(b64)} -> {status,headers,body(b64)}
globalThis.webkit = { messageHandlers: { ytFetch: { postMessage: (req) => new Promise((res, rej) => __nativeFetch(req, res, (e) => rej(new Error(e)))) } } };
globalThis.TextEncoder ??= class { get encoding() { return 'utf-8'; } encode(s = '') { const b = unescape(encodeURIComponent(s)); const a = new Uint8Array(b.length); for (let i = 0; i < b.length; i++) a[i] = b.charCodeAt(i); return a; } };
globalThis.TextDecoder ??= class { constructor(l = 'utf-8') { this.encoding = l; } decode(v) { if (!v) return ''; const a = v instanceof Uint8Array ? v : new Uint8Array(v.buffer ?? v, v.byteOffset ?? 0, v.byteLength); let o = '', i = 0; const cp = []; while (i < a.length) { let c = a[i++]; if (c >= 0xf0) c = ((c & 7) << 18) | ((a[i++] & 63) << 12) | ((a[i++] & 63) << 6) | (a[i++] & 63); else if (c >= 0xe0) c = ((c & 15) << 12) | ((a[i++] & 63) << 6) | (a[i++] & 63); else if (c >= 0xc0) c = ((c & 31) << 6) | (a[i++] & 63); cp.push(c); if (cp.length > 8192) { o += String.fromCodePoint(...cp); cp.length = 0; } } return o + String.fromCodePoint(...cp); } };
// whatwg-fetch can't arrayBuffer() a string/URLSearchParams body without Blob; encode it instead.
// Its text() on a byte body decodes Latin-1 (mojibake); decode UTF-8. json() goes through text().
for (const C of [Request, Response]) { const ab = C.prototype.arrayBuffer, tx = C.prototype.text; C.prototype.arrayBuffer = function () { return this._bodyArrayBuffer || typeof this._bodyText !== 'string' ? ab.call(this) : this.text().then((t) => new TextEncoder().encode(t).buffer); }; C.prototype.text = function () { return this._bodyArrayBuffer ? ab.call(this).then((b) => new TextDecoder().decode(new Uint8Array(b))) : tx.call(this); }; }
