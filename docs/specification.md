# Specification and Technical Reference

[<- Back to README](../README.md)

`zighttp` is organized into three clean, zero-dependency tiers (`wire`, `web`, `server`). Its protocol layer (`zighttp.wire`) and server (`zighttp.server`) are designed and tested against **RFC 9112** (*HTTP/1.1*), **RFC 9110** (*HTTP Semantics*), **RFC 3986** (*URI*), **RFC 6265** (*Cookies*), **RFC 7578** (*multipart/form-data*), and the **WHATWG URL** standard.

Every rule marked ✅ is verified by the automated test suite (`tests/wire_tests.zig`, `tests/web_tests.zig`, `tests/server_tests.zig`, and `tests/fuzz_tests.zig` with 90,000+ deterministic mutation fuzz iterations under `std.testing.allocator`). Coverage is project-verified against the RFC texts; it has not been certified by an external conformance suite.

---

## Contents

1. [Three-tier architecture & file inventory](#1-three-tier-architecture--file-inventory)
2. [RFC 9112: message syntax and framing](#2-rfc-9112-message-syntax-and-framing)
3. [RFC 9110: semantics applied by the server](#3-rfc-9110-semantics-applied-by-the-server)
4. [Where zighttp is stricter than required](#4-where-zighttp-is-stricter-than-required)
5. [Not implemented](#5-not-implemented)
6. [Feature list](#6-feature-list)
7. [Verification and fuzzing coverage](#7-verification-and-fuzzing-coverage)

---

## 1. Three-tier architecture & file inventory

```text
+----------------------------------------------------------------------+
|                    YOUR ZIG APPLICATION CODE                         |
|           (Explicit *HttpContext or Ambient Request/Response)        |
+----------------------------------+-----------------------------------+
                                   |
                                   v
+----------------------------------------------------------------------+
| TIER 3: zighttp.server  (src/server/)                                |
|  * Standalone synchronous HTTP/1.1 server (HttpServer, WebApp)       |
|  * Native Winsock2 (WSAPoll) on Windows, std.posix (poll) on Unix    |
|  * Single-thread idle parking lot + fixed worker pool + 503 spillway |
+----------------------------------+-----------------------------------+
                                   |
                                   v
+----------------------------------------------------------------------+
| TIER 2: zighttp.web  (src/web/)                                      |
|  * HttpContext, HttpRequest, HttpResponse, NameValueCollection       |
|  * Lazy query string, urlencoded & multipart forms, cookies, files   |
|  * Static files (ETag, 304, 206/416 ranges), threadlocal ambient API |
+----------------------------------+-----------------------------------+
                                   |
                                   v
+----------------------------------------------------------------------+
| TIER 1: zighttp.wire  (src/wire/)                                    |
|  * Pure RFC 9112 resumable request-head parser (zero I/O)            |
|  * Zero-copy incremental ChunkedDecoder, comptime char tables        |
|  * Stack-allocated IMF-fixdate formatter, injection-safe writer      |
+----------------------------------------------------------------------+
```

### File inventory

| Tier | Files | Role |
|---|---|---|
| **Tier 1 (`src/wire/`)** | `chars.zig`, `headers.zig`, `date.zig`, `parser.zig`, `chunked.zig`, `writer.zig` | Pure HTTP/1.1 parsing, smuggling defences, zero-copy chunked decoding, response head serialization |
| **Tier 2 (`src/web/`)** | `collections.zig`, `url_encoding.zig`, `utility.zig`, `cookies.zig`, `multipart.zig`, `request.zig`, `response.zig`, `context.zig`, `ambient.zig`, `static_files.zig` | Web development baseline objects, lazy parsing, static file serving, in-memory testing (`HttpContext.fromRaw`) |
| **Tier 3 (`src/server/`)** | `options.zig`, `poller.zig`, `connection.zig`, `parking.zig`, `http_server.zig`, `webapp.zig` | Native TCP/UDP sockets, OS readiness polling, idle connection parking lot, worker pool, graceful shutdown |

---

## 2. RFC 9112: message syntax and framing

### Message format (§2)

| Section | Rule | `zighttp` |
|---|---|---|
| §2.2 | Ignore leading empty lines before the request line | ✅ capped at `max_empty_lines` (default 8; `400` beyond 8) |
| §2.2 | Reject bare CR | ✅ rejected with `400` |
| §2.2 | Bare LF as a line terminator | ✅ rejected with `400` by default; optional `allow_bare_lf` switch |
| §2.3 | Server sends its own highest supported version | ✅ every response starts `HTTP/1.1` |
| §2.3 (RFC 9110 §2.5) | Later minor version (`HTTP/1.2`+) handled as `HTTP/1.1` | ✅ treated as HTTP/1.1 (including `Host` requirement) |
| §2.3 | Unsupported major version (`HTTP/2.0`, `HTTP/0.9`) | ✅ `505 HTTP Version Not Supported` |
| §2.3 | Malformed version string | ✅ `400` |

### Request line and target (§3)

| Section | Rule | `zighttp` |
|---|---|---|
| §3 | Request line is `method SP request-target SP HTTP-version` | ✅ exact single space between parts |
| §3.1 | Method is a token (`tchar` comptime table) | ✅ otherwise `400` |
| §3 | Request target longer than limit | ✅ `414 URI Too Long` (default 8 KB) |
| §3.2 | Fragment (`#`) in request target | ✅ rejected with `400` |
| §3.2.1 | origin-form: `/path?query` | ✅ |
| §3.2.2 | absolute-form: `http://host/path?query` | ✅ accepted; `@` userinfo rejected (`400`) |
| §3.2.2 | Absolute-form authority overrides received `Host` header | ✅ exposed as `head.host` and replaces `Host` in `headers` |
| §3.2.3 | authority-form (`CONNECT`) | ✅ not implemented: `501 Not Implemented` |
| §3.2.4 | asterisk-form `*` only for `OPTIONS` | ✅ other methods get `400` |
| §3.2 | HTTP/1.1 request without `Host`, or with multiple `Host` headers | ✅ `400` |
| §3.2 (RFC 3986) | `Host` syntax validation | ✅ validated against RFC 3986 host/port table (`400`) |

### Status line (§4) & Field syntax (§5)

| Section | Rule | `zighttp` |
|---|---|---|
| §4 | `HTTP-version SP status-code SP [reason-phrase]` | ✅ standard phrases; custom reason sanitized against control chars |
| §5.1 | No whitespace between field name and colon | ✅ `400` |
| §5.1 | Field name is a token | ✅ otherwise `400` |
| §5.1 | Leading/trailing OWS trimmed from field values | ✅ trimmed |
| §5.1 (RFC 9110 §5.5) | Field values contain no CR, LF, NUL, DEL, or controls except HTAB | ✅ requests: `400`; responses: invalid headers dropped |
| §5.2 | Obsolete line folding (`obs-fold`) | ✅ rejected with `400` |
| (RFC 6585) | Too many or too large header fields | ✅ `431` (defaults: 32 KB head, 100 headers) |

### Message body and framing (§6)

| Section | Rule | `zighttp` |
|---|---|---|
| §6.1 | `Transfer-Encoding` in HTTP/1.0 request | ✅ `400` and close |
| §6.1 | `chunked` applied more than once | ✅ `400` and close |
| §6.1 / RFC 9110 §15.6.2 | Valid framing with unsupported transfer coding (e.g. `gzip, chunked`) | ✅ `501 Not Implemented` |
| §6.3 rule 3 | Both `Transfer-Encoding` and `Content-Length` (request smuggling) | ✅ `400` and close |
| §6.3 rule 4 | `Transfer-Encoding` where `chunked` is not final | ✅ `400` and close |
| §6.3 rule 5 | Invalid `Content-Length`, or conflicting values | ✅ `400` and close; identical list (`5, 5`) accepted |
| §6.3 rule 6 | Neither header: no body | ✅ `BodyKind.none` |
| §6.3 | Body larger than `max_body_bytes` | ✅ `413` (default 30 MB) |

### Transfer codings (§7) & Connection management (§9)

| Section | Rule | `zighttp` |
|---|---|---|
| §7.1 | Incremental chunked decoding (hex size, CRLF, zero-size last chunk) | ✅ zero-copy `ChunkedDecoder.decode()` |
| §7.1.1 | Chunk extensions (`;name=value`) | ✅ byte-validated and ignored |
| §7.1.2 | Trailer section | ✅ token/byte-validated, bounded to 16 KB, discarded |
| §7.1 | Malformed chunk framing | ✅ `400` and close; chunk-size lines bounded to 4 KB |
| §6.1 | Never send `Transfer-Encoding` to HTTP/1.0 client | ✅ flushed HTTP/1.0 responses are close-delimited |
| §9.3 | HTTP/1.1 persistent by default; `Connection: close` ends persistence | ✅ |
| §9.3 | HTTP/1.0 persists only with `Connection: keep-alive` | ✅ |
| §9.3.2 | Pipelined requests answered in order | ✅ |
| §9.5 | Idle connections closed after timeout | ✅ `keep_alive_timeout_ms` (default 5 s) |
| §9.6 | Graceful close: half-close write side, drain briefly | ✅ `shutdownWrite()` + drain up to 500 ms |

### Response framing (§6, RFC 9110 §6.4.1)

| Rule | `zighttp` |
|---|---|
| Complete responses carry `Content-Length` | ✅ default buffered mode |
| Streamed responses use `Transfer-Encoding: chunked` (HTTP/1.1) | ✅ after `flush()` |
| No body or framing for `1xx`, `204`, `304` | ✅ omitted |
| `HEAD`: same headers as `GET`, no body bytes | ✅ `Content-Length` preserved, body omitted |

---

## 3. RFC 9110: semantics applied by the server

| Section | Rule | `zighttp` |
|---|---|---|
| §10.1.1 | `Expect: 100-continue` | ✅ sends `HTTP/1.1 100 Continue` before reading body |
| §10.1.1 | Unsupported expectation | ✅ `417 Expectation Failed` |
| §6.6.1 | `Date` header in responses | ✅ 29-byte stack-allocated IMF-fixdate |
| §10.2.4 | `Server` header | ✅ `zighttp` by default; configurable or removable (`null`) |
| §15.5.9 | Slow or incomplete request head | ✅ `408` (`header_timeout_ms`, default 10 s) |
| §15.6.4 | Server overloaded beyond `max_connections` | ✅ `503 Service Unavailable` |
| §8.8 / §13.1.2 | `ETag`, `Last-Modified`, `If-None-Match`, `If-Modified-Since` (static files) | ✅ `304 Not Modified` |
| §14 | `Range: bytes=` (static files) | ✅ single range `206` with `Content-Range`; unsatisfiable `416`; multi-range sends full file |
| §15.4 | Redirects | ✅ `301` / `302` with sanitized `Location` |
| RFC 6265 | `Cookie` parsing & `Set-Cookie` | ✅ `Path`, `Domain`, `Max-Age`, `Expires`, `Secure`, `HttpOnly`, `SameSite`, percent-encoded values |
| RFC 7578 | `multipart/form-data` | ✅ fields & file uploads, quoted parameters, preamble |
| WHATWG URL | `application/x-www-form-urlencoded` | ✅ `+` as space, percent-decoding |

---

## 4. Where zighttp is stricter than required

`zighttp` chooses the strict option wherever RFC 9112 allows leniency, eliminating parser differentials between proxies and backend servers:

| Case | RFC allows | `zighttp` |
|---|---|---|
| Leading empty lines (§2.2) | Ignore empty lines | Capped at 8 (`400` beyond 8) |
| Bare LF as line terminator (§2.2) | Recipient *may* accept | Rejects with `400` by default (`allow_bare_lf = false`) |
| Multiple spaces / tabs in request line (§3) | Recipient *may* accept | Requires exact single space |
| Fragment `#` in target (§3.2) | Must not be sent | Rejects with `400` |
| Deprecated `user@` in absolute-form (RFC 9110 §4.2.4) | Should reject | Rejects with `400` |
| Obsolete line folding (§5.2) | Reject or replace with spaces | Rejects with `400` |
| `Transfer-Encoding` + `Content-Length` (§6.3) | Process with TE, or reject | Rejects (`400`) and closes |
| Control chars in response headers | Forbids CR/LF/NUL | Drops any header containing `< 0x20` (except `\t`) or `0x7F` |

---

## 5. Not implemented

| Feature | Behaviour |
|---|---|
| `CONNECT` / authority-form targets (§3.2.3) | `501 Not Implemented` |
| `Upgrade` / `101 Switching Protocols` (WebSocket, h2c) | Not supported; handled as normal HTTP/1.1 |
| Transfer codings other than `chunked` (`gzip`, `deflate`) | `501 Not Implemented` |
| Response trailer fields | Not sent |
| Multiple byte ranges in one response | Full file is sent instead |
| `X-Forwarded-*` automatic interpretation | Headers are readable via `ctx.request.header(...)`, not auto-applied |
| HTTP/2, HTTP/3, TLS (HTTPS) | Out of scope: run behind Nginx, Caddy, or IIS as a reverse proxy |

---

## 6. Feature list

- **Protocol (`zighttp.wire`):** Zero-dependency RFC 9112 parser, comptime character tables, zero-copy incremental `ChunkedDecoder`, smuggling defences, configurable limits (`400`, `408`, `413`, `414`, `417`, `431`, `501`, `503`, `505`), stack-allocated IMF-fixdate, header-injection guard.
- **Server (`zighttp.server`):** Synchronous handlers on fixed worker pool (default 64), OS-polled idle-connection parking lot (`WSAPoll` on Windows, `poll` on POSIX), `max_connections` `503` spillway (default 10,000), static file serving before handlers, graceful shutdown, handler error isolation (`500`).
- **Web toolkit (`zighttp.web`):** Explicit `*HttpContext` or `threadlocal` ambient `Request`/`Response`, lazy query/form/file/cookie parsing, multipart uploads (`safeFileName`, `saveAs`), buffered and chunked streaming (`flush`), file range streaming (`transmitFileRange`), static files (`ETag`/`304`/`206`/`416`/path-traversal guard), HTML/URL encoding, in-memory handler testing (`HttpContext.fromRaw`).

---

## 7. Verification and fuzzing coverage

Run `zig build test --summary all`:
- **`tests/wire_tests.zig`:** RFC 9112 / 9110 parser, smuggling matrix, limits, chunked decoder, HTTP dates.
- **`tests/web_tests.zig`:** Query strings, URL-encoded forms, multipart uploads, cookies, streaming, redirects, header-injection blocking, ambient API.
- **`tests/server_tests.zig`:** Live TCP socket tests covering keep-alive, pipelining, `100-continue`, chunked bodies & streaming, parking lot with 14 idle connections on 2 workers, `503` spillway, `408` slowloris, handler error recovery, and static file `ETag`/`304`/`206`/`416`/traversal protection.
- **`tests/fuzz_tests.zig`:** 40,000 mutated request heads (with prefix-resumability verification), 30,000 mutated chunked bodies + 200 random chunked round trips, 10,000 mutated multipart bodies, 10,000 URL/cookie/HTML fuzz cases, 1-byte-at-a-time TCP delivery, TLS garbage on plain port, 13 path-traversal attacks, and 8-thread live-server mutation fuzzing, all checked for **0 memory leaks** by `std.testing.allocator`.

---

[<- Back to README](../README.md)
