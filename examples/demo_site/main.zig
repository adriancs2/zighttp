//! Full-featured web development demo for zighttp.
//!
//! Demonstrates:
//! - Manual routing & explicit HTML composing with `htmlEncode`
//! - Static files (`wwwroot/css/site.css`, `wwwroot/js/demo.js`) with ETag / 304 / Range
//! - Query strings (`/hello?name=...`)
//! - URL-encoded forms & multi-value checkboxes (`/form`)
//! - Multipart file uploads with `safeFileName()` (`/upload`)
//! - Cookies: read, set (`HttpOnly`, `SameSite=Lax`), delete (`/cookies`)
//! - Raw JSON body echo API (`/api/echo`)
//! - Chunked streaming response via `flush()` (`/stream`)
//! - 302 Redirect (`/redirect`)
//! - Mixing explicit `*HttpContext` with ambient `Request.*` / `Response.*` (`/ambient`)

const std = @import("std");
const zighttp = @import("zighttp");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var srv = try zighttp.HttpServer.bind(allocator, io, .{
        .bindings = &.{"127.0.0.1:8080"},
        .workers = 64,
        .static_root = "examples/demo_site/wwwroot",
        .content_root = "examples/demo_site",
        .log = zighttp.defaultLog,
    });
    std.debug.print("Demo website ready at http://127.0.0.1:8080/\n", .{});
    try srv.run(route);
}

fn route(ctx: *zighttp.HttpContext) anyerror!void {
    const path = ctx.request.path();

    if (std.mem.eql(u8, path, "/")) {
        try homePage(ctx);
    } else if (std.mem.eql(u8, path, "/hello")) {
        try helloPage(ctx);
    } else if (std.mem.eql(u8, path, "/form")) {
        try formPage(ctx);
    } else if (std.mem.eql(u8, path, "/upload")) {
        try uploadPage(ctx);
    } else if (std.mem.eql(u8, path, "/cookies")) {
        try cookiesPage(ctx);
    } else if (std.mem.eql(u8, path, "/api/echo")) {
        try apiEcho(ctx);
    } else if (std.mem.eql(u8, path, "/stream")) {
        try streamPage(ctx);
    } else if (std.mem.eql(u8, path, "/redirect")) {
        try ctx.response.redirect("/?from=redirect");
    } else if (std.mem.eql(u8, path, "/ambient")) {
        try zighttp.ambient.enter(ctx, ambientDemo);
    } else {
        ctx.response.status_code = 404;
        try renderLayout(ctx, "404 Not Found", "<h2>404 Not Found</h2><p>No route matched this path. <a href=\"/\">Back home</a>.</p>");
    }
}

fn renderLayout(ctx: *zighttp.HttpContext, title: []const u8, body_html: []const u8) !void {
    const a = ctx.allocator;
    const safe_title = try zighttp.utility.htmlEncode(a, title);
    defer a.free(safe_title);

    const html = try std.fmt.allocPrint(a,
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\  <meta charset="utf-8">
        \\  <meta name="viewport" content="width=device-width, initial-scale=1">
        \\  <title>{s} - zighttp demo</title>
        \\  <link rel="stylesheet" href="/css/site.css">
        \\</head>
        \\<body>
        \\  <header class="topbar">
        \\    <a class="brand" href="/">zighttp</a>
        \\    <nav>
        \\      <a href="/">Home</a>
        \\      <a href="/hello?name=Zig">Query</a>
        \\      <a href="/form">Form</a>
        \\      <a href="/upload">Upload</a>
        \\      <a href="/cookies">Cookies</a>
        \\      <a href="/stream">Stream</a>
        \\      <a href="/ambient?msg=ambient+works">Ambient</a>
        \\      <a href="/redirect">Redirect</a>
        \\    </nav>
        \\  </header>
        \\  <main class="container">
        \\{s}
        \\  </main>
        \\  <script src="/js/demo.js" defer></script>
        \\</body>
        \\</html>
    , .{ safe_title, body_html });
    defer a.free(html);
    try ctx.response.write(html);
}

fn homePage(ctx: *zighttp.HttpContext) !void {
    const a = ctx.allocator;
    const visits_str = ctx.request.cookies().get("visits") orelse "0";
    const visits = (std.fmt.parseInt(u64, visits_str, 10) catch 0) + 1;
    var vbuf: [32]u8 = undefined;
    const next_visits = std.fmt.bufPrint(&vbuf, "{d}", .{visits}) catch "1";
    try ctx.response.setCookie(.{
        .name = "visits",
        .value = next_visits,
        .http_only = true,
        .same_site = .lax,
        .max_age = 3600 * 24,
    });

    const from_note = if (ctx.request.queryString().get("from")) |f|
        try std.fmt.allocPrint(a, "<div class=\"banner\">Arrived via 302 redirect from <code>{s}</code>.</div>", .{f})
    else
        try a.dupe(u8, "");
    defer a.free(from_note);

    const safe_ip = try zighttp.utility.htmlEncode(a, ctx.request.userHostAddress());
    defer a.free(safe_ip);
    const safe_ua = try zighttp.utility.htmlEncode(a, ctx.request.userAgent());
    defer a.free(safe_ua);

    const body = try std.fmt.allocPrint(a,
        \\{s}
        \\<h1>zighttp Web Development Demo</h1>
        \\<p class="lead">Zero-dependency, synchronous HTTP/1.1 web server &amp; baseline toolkit in Zig 0.17.1.</p>
        \\<div class="grid">
        \\  <div class="card">
        \\    <h3>Request Info</h3>
        \\    <p><strong>Visits cookie:</strong> {s}</p>
        \\    <p><strong>Client IP:</strong> <code>{s}</code></p>
        \\    <p><strong>User-Agent:</strong> <code>{s}</code></p>
        \\  </div>
        \\  <div class="card">
        \\    <h3>Interactive JSON API</h3>
        \\    <p>Tests raw body reading (<code>bodyText()</code>) and JSON responses.</p>
        \\    <input id="json-input" type="text" value="Hello from fetch()" aria-label="Message">
        \\    <button type="button" id="btn-echo">POST /api/echo</button>
        \\    <pre id="echo-out"></pre>
        \\  </div>
        \\</div>
    , .{ from_note, next_visits, safe_ip, safe_ua });
    defer a.free(body);
    try renderLayout(ctx, "Home", body);
}

fn helloPage(ctx: *zighttp.HttpContext) !void {
    const a = ctx.allocator;
    const name = ctx.request.queryString().get("name") orelse "World";
    const safe = try zighttp.utility.htmlEncode(a, name);
    defer a.free(safe);

    const body = try std.fmt.allocPrint(a,
        \\<h2>Query String Demo</h2>
        \\<p>Hello, <strong>{s}</strong>!</p>
        \\<form method="get" action="/hello" class="card">
        \\  <label>Name: <input name="name" value="{s}"></label>
        \\  <button type="submit">Say Hello</button>
        \\</form>
    , .{ safe, safe });
    defer a.free(body);
    try renderLayout(ctx, "Query String", body);
}

fn formPage(ctx: *zighttp.HttpContext) !void {
    const a = ctx.allocator;
    var result_html: []u8 = try a.dupe(u8, "");
    defer a.free(result_html);

    if (ctx.request.isPost()) {
        const name = try zighttp.utility.htmlEncode(a, ctx.request.form().getOrEmpty("name"));
        defer a.free(name);
        const tags = try ctx.request.form().getValues(a, "tag");
        defer a.free(tags);

        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(a);
        for (tags, 0..) |t, i| {
            if (i > 0) try joined.appendSlice(a, ", ");
            const st = try zighttp.utility.htmlEncode(a, t);
            defer a.free(st);
            try joined.appendSlice(a, st);
        }

        a.free(result_html);
        result_html = try std.fmt.allocPrint(a,
            \\<div class="banner">Submitted <strong>{s}</strong> with tags: <code>{s}</code></div>
        , .{ name, joined.items });
    }

    const body = try std.fmt.allocPrint(a,
        \\<h2>URL-Encoded Form Demo</h2>
        \\{s}
        \\<form method="post" action="/form" class="card">
        \\  <label>Your name: <input name="name" value="Adrian"></label>
        \\  <div class="checks">
        \\    <label><input type="checkbox" name="tag" value="zig" checked> zig</label>
        \\    <label><input type="checkbox" name="tag" value="http" checked> http</label>
        \\    <label><input type="checkbox" name="tag" value="zero-dep"> zero-dep</label>
        \\  </div>
        \\  <button type="submit">Submit POST</button>
        \\</form>
    , .{result_html});
    defer a.free(body);
    try renderLayout(ctx, "Form POST", body);
}

fn uploadPage(ctx: *zighttp.HttpContext) !void {
    const a = ctx.allocator;
    var result_html: []u8 = try a.dupe(u8, "");
    defer a.free(result_html);

    if (ctx.request.isPost()) {
        const title = try zighttp.utility.htmlEncode(a, ctx.request.form().getOrEmpty("title"));
        defer a.free(title);
        if (ctx.request.files().get("file")) |f| {
            const safe_opt = try f.safeFileName(a);
            defer if (safe_opt) |s| a.free(s);
            const safe_name = try zighttp.utility.htmlEncode(a, safe_opt orelse "(unnamed)");
            defer a.free(safe_name);
            const ct = try zighttp.utility.htmlEncode(a, f.content_type);
            defer a.free(ct);
            const preview_len = @min(f.data.len, 200);
            const preview = try zighttp.utility.htmlEncode(a, f.data[0..preview_len]);
            defer a.free(preview);

            a.free(result_html);
            result_html = try std.fmt.allocPrint(a,
                \\<div class="banner">
                \\  <p><strong>Title:</strong> {s}</p>
                \\  <p><strong>Safe file name:</strong> <code>{s}</code> ({d} bytes, <code>{s}</code>)</p>
                \\  <pre>{s}</pre>
                \\</div>
            , .{ title, safe_name, f.contentLength(), ct, preview });
        } else {
            a.free(result_html);
            result_html = try a.dupe(u8, "<div class=\"banner\">No file received.</div>");
        }
    }

    const body = try std.fmt.allocPrint(a,
        \\<h2>Multipart File Upload Demo</h2>
        \\{s}
        \\<form method="post" action="/upload" enctype="multipart/form-data" class="card">
        \\  <label>Title: <input name="title" value="My Upload"></label>
        \\  <label>File: <input type="file" name="file"></label>
        \\  <button type="submit">Upload</button>
        \\</form>
    , .{result_html});
    defer a.free(body);
    try renderLayout(ctx, "File Upload", body);
}

fn cookiesPage(ctx: *zighttp.HttpContext) !void {
    const a = ctx.allocator;
    if (ctx.request.isPost()) {
        const action = ctx.request.form().getOrEmpty("action");
        if (std.mem.eql(u8, action, "set")) {
            const val = ctx.request.form().getOrEmpty("theme");
            try ctx.response.setCookie(.{
                .name = "theme",
                .value = if (val.len > 0) val else "dark",
                .http_only = true,
                .same_site = .lax,
                .max_age = 3600,
            });
        } else if (std.mem.eql(u8, action, "clear")) {
            try ctx.response.setCookie(zighttp.HttpCookie.expired("theme"));
        }
        try ctx.response.redirect("/cookies");
        return;
    }

    const theme = try zighttp.utility.htmlEncode(a, ctx.request.cookies().get("theme") orelse "(not set)");
    defer a.free(theme);
    const body = try std.fmt.allocPrint(a,
        \\<h2>Cookies Demo</h2>
        \\<p>Current <code>theme</code> cookie: <strong>{s}</strong></p>
        \\<form method="post" action="/cookies" class="card">
        \\  <input type="hidden" name="action" value="set">
        \\  <label>Theme value: <input name="theme" value="dark"></label>
        \\  <button type="submit">Set Cookie</button>
        \\</form>
        \\<form method="post" action="/cookies" class="card">
        \\  <input type="hidden" name="action" value="clear">
        \\  <button type="submit">Delete Cookie</button>
        \\</form>
    , .{theme});
    defer a.free(body);
    try renderLayout(ctx, "Cookies", body);
}

fn apiEcho(ctx: *zighttp.HttpContext) !void {
    if (!ctx.request.isPost()) {
        ctx.response.status_code = 405;
        try ctx.response.setHeader("Allow", "POST");
        try ctx.response.write("POST required");
        return;
    }
    try ctx.response.setContentType("application/json; charset=utf-8");
    try ctx.response.setCacheControl("no-store");
    const raw = ctx.request.bodyText();
    var len_buf: [64]u8 = undefined;
    const prefix = std.fmt.bufPrint(&len_buf, "{{\"success\":true,\"bytes\":{d},\"echo\":", .{raw.len}) catch unreachable;
    try ctx.response.write(prefix);
    try ctx.response.write(if (raw.len > 0) raw else "null");
    try ctx.response.write("}");
}

fn streamPage(ctx: *zighttp.HttpContext) !void {
    try ctx.response.setContentType("text/plain; charset=utf-8");
    try ctx.response.setCacheControl("no-store");
    try ctx.response.write("Streaming chunked response from zighttp:\n");
    try ctx.response.flush();

    for (1..6) |step| {
        ctx.io.sleep(.fromMilliseconds(250), .awake) catch {};
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "  step {d}/5 completed\n", .{step}) catch unreachable;
        try ctx.response.write(line);
        ctx.response.flush() catch return; // stop if client disconnected
    }
    try ctx.response.write("Done!\n");
}

fn ambientDemo() anyerror!void {
    const Request = zighttp.Request;
    const Response = zighttp.Response;
    const msg = Request.query("msg");
    const raw_display = if (msg.len > 0) msg else "(pass ?msg=hello)";
    const ctx = zighttp.ambient.current();
    const safe = try zighttp.utility.htmlEncode(ctx.allocator, raw_display);
    defer ctx.allocator.free(safe);

    try Response.setContentType("text/html; charset=utf-8");
    try Response.write("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><link rel=\"stylesheet\" href=\"/css/site.css\"></head><body><main class=\"container\"><h2>Ambient Request/Response Demo</h2><p>Read without passing <code>ctx</code>: <code>");
    try Response.write(safe);
    try Response.write("</code></p><p><a href=\"/\">Back home</a></p></main></body></html>");
}
