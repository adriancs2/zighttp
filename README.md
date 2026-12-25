# zighttp

> **A fast, zero-dependency, synchronous HTTP/1.1 web server and baseline toolkit for Zig. Built-in RFC 9112 wire parser, classic Request/Response API (explicit or ambient), and OS-polled idle-connection parking. Standard library only (Zig 0.17.1).**

---

No heavy framework. No async runtime. No external packages. Just pure Zig and the standard library:

```zig
const std = @import("std");
const zighttp = @import("zighttp");
const Request = zighttp.Request;
const Response = zighttp.Response;

pub fn main(init: std.process.Init) !void {
    // Starts the server on 127.0.0.1:8080 and handles incoming requests
    try zighttp.WebApp.run(init.gpa, init.io, 8080, onRequest);
}

fn onRequest() anyerror!void {
    const path = Request.path();

    if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/home")) {
        try renderHome();
    } else {
        try renderNotFound();
    }
}

fn renderHome() !void {
    const html =
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\    <meta charset="UTF-8">
        \\    <meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\    <title>Welcome - zighttp</title>
        \\</head>
        \\<body>
        \\    <main>
        \\        <h1>Welcome to zighttp!</h1>
        \\        <p>Hello World!</p>
        \\    </main>
        \\</body>
        \\</html>
    ;
    try Response.write(html);
}

fn renderNotFound() !void {
    Response.setStatusCode(404);
    try Response.write("<h1>404 Not Found</h1><p>The page you are looking for does not exist.</p>");
}
```

Run it, open `http://127.0.0.1:8080/`, and your native web server is live.

---

## Install

In your project folder (one created with `zig init`, for example), add zighttp to `build.zig.zon`:

```sh
zig fetch --save "git+https://github.com/adriancs2/zighttp#v0.1.1"
```

Then make it importable in `build.zig`, after the line that creates `exe`:

```zig
const zighttp = b.dependency("zighttp", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zighttp", zighttp.module("zighttp"));
```

Paste the example above into `src/main.zig` and run `zig build run`. To upgrade later, run `zig fetch --save` again with the newer tag.

---

## What is zighttp?

`zighttp` is a self-contained HTTP/1.1 web server and web baseline library for Zig, ported from the three-tier architecture of [cshttp](https://github.com/adriancs2/cshttp) (C#) and [rusthttp](https://github.com/adriancs2/rusthttp) (Rust).

It packs a **strict RFC 9112 wire parser**, a **zero-copy chunked decoder**, a **classic Request/Response web toolkit**, and a **synchronous multi-threaded server with OS-polled idle connection parking** into a zero-dependency Zig package.

### Why use it?
- **Zero Dependencies:** Pure Zig (`std` only). Compiles into a single fast native executable.
- **Strict RFC 9112 / RFC 9110 Protocol Layer:** Defends against request smuggling (`TE+CL`, conflicting `Content-Length`, bare CR/LF, obs-fold, `#` fragments, `@` userinfo, invalid `Host` headers) and is verified by 90,000+ mutation fuzz iterations with zero memory leaks.
- **Two API Flavours:** Choose **explicit** (`fn route(ctx: *zighttp.HttpContext) !void`) or **ambient** (`Request.*` / `Response.*` backed by `threadlocal` storage).
- **No Framework Lock-In:** Path routing, HTML composition, sessions, and database access stay in your own plain Zig code.
- **Testable Without Sockets:** Build an `HttpContext` from raw bytes with `HttpContext.fromRaw(...)` and test handlers fully in memory under `std.testing.allocator`.

---

## Core Foundations: The Universal Web APIs

Everything on the web is built on a small set of primitives. `zighttp` gives you direct access to all of them (shown below in explicit `*HttpContext` style; ambient `Request.*` / `Response.*` equivalents are available for every operation):

### 1. Manual Path Routing
Inspect the decoded path and method using plain Zig `if` / `std.mem.eql`:
```zig
const path = ctx.request.path();
if (std.mem.eql(u8, path, "/books")) {
    try handleBooks(ctx);
}
```

### 2. URL Query Parameters (`queryString`)
Read values from `/greet?name=Alice`:
```zig
const name = ctx.request.queryString().get("name") orelse "World";
```

### 3. Form Submissions (`form`)
Read `POST` form data from both `application/x-www-form-urlencoded` and `multipart/form-data`:
```zig
if (ctx.request.isPost()) {
    const author = ctx.request.form().getOrEmpty("author");
    const tags = try ctx.request.form().getValues(ctx.allocator, "tag");
    defer ctx.allocator.free(tags);
}
```

### 4. Cookies (`cookies` & `setCookie`)
Read incoming cookies and issue `Set-Cookie` headers with `HttpOnly`, `Secure`, `SameSite`, and `Max-Age`:
```zig
const sid = ctx.request.cookies().get("ssid");

try ctx.response.setCookie(.{
    .name = "ssid",
    .value = "abc123",
    .http_only = true,
    .same_site = .lax,
    .max_age = 3600 * 24,
});

// Delete a cookie:
try ctx.response.setCookie(zighttp.HttpCookie.expired("old_cookie"));
```

### 5. Raw Payloads & JSON APIs (`bodyText` & `bodyBytes`)
Read raw request bodies directly without stream boilerplate:
```zig
const json_text = ctx.request.bodyText();
const raw_bytes = ctx.request.bodyBytes();
```

### 6. HTTP Status Codes & Headers
```zig
ctx.response.status_code = 201;
try ctx.response.setContentType("application/json; charset=utf-8");
try ctx.response.setCacheControl("no-store");
try ctx.response.setHeader("X-Request-Id", "req-42");
```

### 7. Buffered Text & Binary Output (`write` & `writeBytes`)
Responses are buffered by default and sent with an exact `Content-Length`:
```zig
try ctx.response.write("{\"success\":true}");
try ctx.response.writeBytes(png_bytes);
```

### 8. Chunked Streaming (`flush`)
Call `flush()` to send headers immediately and stream output as `Transfer-Encoding: chunked`:
```zig
try ctx.response.setContentType("text/plain; charset=utf-8");
try ctx.response.write("step 1\n");
try ctx.response.flush();
try ctx.response.write("step 2\n");
```

### 9. File Streaming (`transmitFile` & `static_files`)
Stream files from disk in 64 KB chunks without loading the whole file into memory, or enable `options.static_root = "wwwroot"` for automatic `ETag`, `Last-Modified`, `304 Not Modified`, and `Range` (`206` / `416`) support. Files and folders whose name starts with `.` (`.env`, `.git`) are not served, except `.well-known`. Keep only public files in this folder:
```zig
try ctx.response.setContentType("image/png");
try ctx.response.transmitFile("wwwroot/images/logo.png");
```

### 10. File Uploads (`files`)
Built-in RFC 7578 multipart parser for single or multiple file uploads:
```zig
if (ctx.request.files().get("avatar")) |file| {
    if (try file.safeFileName(ctx.allocator)) |safe_name| {
        defer ctx.allocator.free(safe_name);
        // A folder of its own (it must exist), so an upload can never overwrite the app's files.
        const virtual = try std.fmt.allocPrint(ctx.allocator, "~/App_Data/uploads/{s}", .{safe_name});
        defer ctx.allocator.free(virtual);
        const dest = try ctx.request.mapPath(ctx.allocator, virtual);
        defer ctx.allocator.free(dest);
        try file.saveAs(ctx.io, dest);
    }
}
```

### 11. Redirection (`redirect` & `redirectPermanent`)
```zig
try ctx.response.redirect("/home");               // 302 Found
try ctx.response.redirectPermanent("/new-page");  // 301 Moved Permanently
```

### 12. Safe Virtual Path Resolution (`mapPath`)
Resolves `~/App_Data/app.db` under `content_root` while stripping `..` and drive prefixes:
```zig
const db_path = try ctx.request.mapPath(ctx.allocator, "~/App_Data/app.db");
defer ctx.allocator.free(db_path);
```

### 13. HTML & URL Encoding (`zighttp.utility`)
```zig
const safe_html = try zighttp.utility.htmlEncode(ctx.allocator, untrusted);
defer ctx.allocator.free(safe_html);

const safe_url = try zighttp.utility.urlEncode(ctx.allocator, "search query");
defer ctx.allocator.free(safe_url);
```

---

## Quick Start & Examples

Requires **Zig 0.17.1**.

```sh
# Run all unit, integration, and 90,000+ mutation fuzz tests
zig build test --summary all

# Build all example executables
zig build

# Run the full-featured web development demo (http://127.0.0.1:8080/)
zig build run-demo_site

# Run minimal explicit or ambient examples
zig build run-explicit_style
zig build run-ambient_style
```

---

## Documentation

- [Proposed Web Application Architecture for zighttp](docs/architecture.md): Complete guide to structuring server-rendered Zig web applications (routing, sessions, HTML composing, static assets, security, caching, and background jobs).
- [Specification & Three-Tier Technical Reference](docs/specification.md): Tier 1 (`wire`), Tier 2 (`web`), Tier 3 (`server`) inventory, RFC 9112 / RFC 9110 coverage tables, and security defences.
- [How zighttp Handles Connections](docs/connection-handling.md): Engineering guide to the idle-connection parking lot, the 64-worker dam, database connection pools, sync vs async trade-offs, SSE, and background jobs.

---

## License

The Unlicense (Public Domain). Free and unencumbered software released into the public domain for any commercial or non-commercial use.
