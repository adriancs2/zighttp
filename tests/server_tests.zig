//! Tier 3 integration tests: real TCP sockets against a running zighttp server.

const std = @import("std");
const zighttp = @import("zighttp");
const poller = zighttp.server.poller;
const HttpContext = zighttp.HttpContext;
const HttpServer = zighttp.HttpServer;
const ServerOptions = zighttp.ServerOptions;
const Request = zighttp.Request;
const Response = zighttp.Response;

fn testOptions() ServerOptions {
    return .{
        .bindings = &.{"127.0.0.1:0"},
        .workers = 8,
        .keep_alive_timeout_ms = 2000,
        .header_timeout_ms = 2000,
        .io_timeout_ms = 5000,
        .max_body_bytes = 1024 * 1024,
    };
}

fn app(ctx: *HttpContext) anyerror!void {
    const p = ctx.request.path();
    if (std.mem.eql(u8, p, "/")) {
        try ctx.response.write("home");
    } else if (std.mem.eql(u8, p, "/echo")) {
        try ctx.response.write(ctx.request.httpMethod());
        try ctx.response.write(":");
        try ctx.response.write(ctx.request.bodyText());
    } else if (std.mem.eql(u8, p, "/form")) {
        try ctx.response.write(ctx.request.form().getOrEmpty("name"));
        try ctx.response.write("|");
        try ctx.response.write(ctx.request.form().getOrEmpty("tel"));
    } else if (std.mem.eql(u8, p, "/upload")) {
        if (ctx.request.files().get("file")) |f| {
            var buf: [256]u8 = undefined;
            const s = try std.fmt.bufPrint(&buf, "{s}:{d}", .{ f.file_name, f.contentLength() });
            try ctx.response.write(s);
        } else {
            try ctx.response.write("none");
        }
    } else if (std.mem.eql(u8, p, "/stream")) {
        try ctx.response.setContentType("text/plain");
        for (0..3) |i| {
            var buf: [32]u8 = undefined;
            const s = try std.fmt.bufPrint(&buf, "chunk{d};", .{i});
            try ctx.response.write(s);
            try ctx.response.flush();
        }
    } else if (std.mem.eql(u8, p, "/fail")) {
        return error.SimulatedHandlerFailure;
    } else {
        ctx.response.status_code = 404;
        try ctx.response.write("nf");
    }
}

const Resp = struct {
    allocator: std.mem.Allocator,
    status: u16,
    head: []u8,
    body: []u8,

    fn deinit(self: *Resp) void {
        self.allocator.free(self.head);
        self.allocator.free(self.body);
    }
};

fn connect(addr: poller.IpAddr) !poller.TcpStream {
    const s = try poller.TcpStream.connect(addr);
    poller.setReadTimeoutMs(s.handle, 5000);
    return s;
}

fn consumeFront(buf: *std.ArrayList(u8), count: usize) void {
    if (count == 0) return;
    if (count >= buf.items.len) {
        buf.clearRetainingCapacity();
        return;
    }
    const rem = buf.items.len - count;
    std.mem.copyForwards(u8, buf.items[0..rem], buf.items[count..]);
    buf.items.len = rem;
}

fn readResponse(allocator: std.mem.Allocator, s: *poller.TcpStream, pending: *std.ArrayList(u8), head_request: bool) !Resp {
    var tmp: [8192]u8 = undefined;
    var head_end: usize = 0;
    while (true) {
        if (std.mem.indexOf(u8, pending.items, "\r\n\r\n")) |idx| {
            head_end = idx;
            break;
        }
        switch (poller.readBlocking(s.handle, &tmp, 5000)) {
            .data => |n| try pending.appendSlice(allocator, tmp[0..n]),
            else => return error.ConnectionClosedBeforeHead,
        }
    }
    const head = try allocator.dupe(u8, pending.items[0..head_end]);
    errdefer allocator.free(head);
    consumeFront(pending, head_end + 4);

    const status = try std.fmt.parseInt(u16, head[9..12], 10);
    if (head_request or status == 204 or status == 304 or status == 100) {
        return .{ .allocator = allocator, .status = status, .head = head, .body = try allocator.alloc(u8, 0) };
    }

    var content_len: ?usize = null;
    var is_chunked = false;
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_len = try std.fmt.parseInt(usize, val, 10);
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and std.ascii.eqlIgnoreCase(val, "chunked")) {
            is_chunked = true;
        }
    }

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);

    if (content_len) |n| {
        while (pending.items.len < n) {
            switch (poller.readBlocking(s.handle, &tmp, 5000)) {
                .data => |r| try pending.appendSlice(allocator, tmp[0..r]),
                else => return error.ClosedMidBody,
            }
        }
        try body.appendSlice(allocator, pending.items[0..n]);
        consumeFront(pending, n);
    } else if (is_chunked) {
        var dec = zighttp.wire.ChunkedDecoder.init();
        while (true) {
            const used = try dec.feed(allocator, pending.items, &body);
            consumeFront(pending, used);
            if (dec.isDone()) break;
            switch (poller.readBlocking(s.handle, &tmp, 5000)) {
                .data => |r| try pending.appendSlice(allocator, tmp[0..r]),
                else => break,
            }
        }
    } else {
        try body.appendSlice(allocator, pending.items);
        pending.clearRetainingCapacity();
        while (true) {
            switch (poller.readBlocking(s.handle, &tmp, 2000)) {
                .data => |r| try body.appendSlice(allocator, tmp[0..r]),
                else => break,
            }
        }
    }

    return .{
        .allocator = allocator,
        .status = status,
        .head = head,
        .body = try body.toOwnedSlice(allocator),
    };
}

fn singleRequest(allocator: std.mem.Allocator, addr: poller.IpAddr, raw: []const u8) !Resp {
    var s = try connect(addr);
    defer s.close();
    try poller.writeAll(s.handle, raw);
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(allocator);
    return readResponse(allocator, &s, &pending, std.mem.startsWith(u8, raw, "HEAD"));
}

test "simple GET, Server and Date headers" {
    const a = std.testing.allocator;
    var srv = try HttpServer.bind(a, std.testing.io, testOptions());
    const h = try srv.start(app);
    defer h.stop();

    var r = try singleRequest(a, h.localAddr(), "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expectEqualStrings("home", r.body);
    try std.testing.expect(std.mem.indexOf(u8, r.head, "Server: zighttp") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.head, "Date: ") != null);
}

test "keep-alive reuses connection and pipelining works" {
    const a = std.testing.allocator;
    var srv = try HttpServer.bind(a, std.testing.io, testOptions());
    const h = try srv.start(app);
    defer h.stop();

    var s = try connect(h.localAddr());
    defer s.close();
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(a);

    for (0..3) |_| {
        try poller.writeAll(s.handle, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
        var r = try readResponse(a, &s, &pending, false);
        defer r.deinit();
        try std.testing.expectEqualStrings("home", r.body);
    }

    try poller.writeAll(
        s.handle,
        "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 3\r\n\r\nabc" ++
            "GET / HTTP/1.1\r\nHost: t\r\n\r\n" ++
            "GET /missing HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n",
    );
    {
        var r1 = try readResponse(a, &s, &pending, false);
        defer r1.deinit();
        try std.testing.expectEqualStrings("POST:abc", r1.body);
    }
    {
        var r2 = try readResponse(a, &s, &pending, false);
        defer r2.deinit();
        try std.testing.expectEqualStrings("home", r2.body);
    }
    {
        var r3 = try readResponse(a, &s, &pending, false);
        defer r3.deinit();
        try std.testing.expectEqual(@as(u16, 404), r3.status);
        try std.testing.expect(std.mem.indexOf(u8, r3.head, "Connection: close") != null);
    }
}

test "form post, chunked request, Expect 100-continue, streaming" {
    const a = std.testing.allocator;
    var srv = try HttpServer.bind(a, std.testing.io, testOptions());
    const h = try srv.start(app);
    defer h.stop();
    const addr = h.localAddr();

    {
        const body = "name=Jane+Doe&tel=012%2034";
        const raw = try std.fmt.allocPrint(a, "POST /form HTTP/1.1\r\nHost: t\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        defer a.free(raw);
        var r = try singleRequest(a, addr, raw);
        defer r.deinit();
        try std.testing.expectEqualStrings("Jane Doe|012 34", r.body);
    }

    {
        var r = try singleRequest(a, addr, "POST /echo HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n");
        defer r.deinit();
        try std.testing.expectEqualStrings("POST:Wikipedia", r.body);
    }

    {
        var s = try connect(addr);
        defer s.close();
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(a);
        try poller.writeAll(s.handle, "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n");
        var interim = try readResponse(a, &s, &pending, false);
        defer interim.deinit();
        try std.testing.expectEqual(@as(u16, 100), interim.status);
        try poller.writeAll(s.handle, "hello");
        var final = try readResponse(a, &s, &pending, false);
        defer final.deinit();
        try std.testing.expectEqual(@as(u16, 200), final.status);
        try std.testing.expectEqualStrings("POST:hello", final.body);
    }

    {
        var r = try singleRequest(a, addr, "GET /stream HTTP/1.1\r\nHost: t\r\n\r\n");
        defer r.deinit();
        try std.testing.expect(std.mem.indexOf(u8, r.head, "Transfer-Encoding: chunked") != null);
        try std.testing.expectEqualStrings("chunk0;chunk1;chunk2;", r.body);
    }
}

test "smuggling 400, body too large 413, handler error 500, HEAD" {
    const a = std.testing.allocator;
    var srv = try HttpServer.bind(a, std.testing.io, testOptions());
    const h = try srv.start(app);
    defer h.stop();
    const addr = h.localAddr();

    {
        var r = try singleRequest(a, addr, "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n");
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 400), r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.head, "Connection: close") != null);
    }
    {
        var r = try singleRequest(a, addr, "POST /echo HTTP/1.1\r\nHost: t\r\nContent-Length: 99999999\r\n\r\n");
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 413), r.status);
    }
    {
        var r = try singleRequest(a, addr, "GET /fail HTTP/1.1\r\nHost: t\r\n\r\n");
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 500), r.status);
        var ok = try singleRequest(a, addr, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
        defer ok.deinit();
        try std.testing.expectEqualStrings("home", ok.body);
    }
    {
        var r = try singleRequest(a, addr, "HEAD / HTTP/1.1\r\nHost: t\r\n\r\n");
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.head, "Content-Length: 4") != null);
        try std.testing.expectEqual(@as(usize, 0), r.body.len);
    }
}

test "ambient server" {
    const a = std.testing.allocator;
    var srv = try HttpServer.bind(a, std.testing.io, testOptions());
    const h = try srv.startAmbient(struct {
        fn handle() anyerror!void {
            if (std.mem.eql(u8, Request.path(), "/hi")) {
                try Response.write("hi ");
                try Response.write(Request.query("name"));
            } else {
                Response.setStatusCode(404);
            }
        }
    }.handle);
    defer h.stop();

    var r1 = try singleRequest(a, h.localAddr(), "GET /hi?name=Bo HTTP/1.1\r\nHost: t\r\n\r\n");
    defer r1.deinit();
    try std.testing.expectEqualStrings("hi Bo", r1.body);

    var r2 = try singleRequest(a, h.localAddr(), "GET /x HTTP/1.1\r\nHost: t\r\n\r\n");
    defer r2.deinit();
    try std.testing.expectEqual(@as(u16, 404), r2.status);
}

test "idle connections do not hold workers (parking lot)" {
    const a = std.testing.allocator;
    var opts = testOptions();
    opts.workers = 2;
    opts.keep_alive_timeout_ms = 10_000;
    opts.header_timeout_ms = 10_000;

    var srv = try HttpServer.bind(a, std.testing.io, opts);
    const h = try srv.start(app);
    defer h.stop();
    const addr = h.localAddr();

    var silent: [10]poller.TcpStream = undefined;
    for (&silent) |*s| s.* = try connect(addr);
    defer for (&silent) |*s| s.close();

    var idle: [4]poller.TcpStream = undefined;
    for (&idle) |*s| {
        s.* = try connect(addr);
        try poller.writeAll(s.handle, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(a);
        var r = try readResponse(a, s, &pending, false);
        defer r.deinit();
        try std.testing.expectEqualStrings("home", r.body);
    }
    defer for (&idle) |*s| s.close();

    var r = try singleRequest(a, addr, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    defer r.deinit();
    try std.testing.expectEqualStrings("home", r.body);

    try poller.writeAll(idle[0].handle, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(a);
    var r2 = try readResponse(a, &idle[0], &pending, false);
    defer r2.deinit();
    try std.testing.expectEqualStrings("home", r2.body);
}

test "over max_connections gets 503 and slow header gets 408" {
    const a = std.testing.allocator;
    {
        var opts = testOptions();
        opts.max_connections = 2;
        var srv = try HttpServer.bind(a, std.testing.io, opts);
        const h = try srv.start(app);
        defer h.stop();
        const addr = h.localAddr();

        var c1 = try connect(addr);
        defer c1.close();
        var c2 = try connect(addr);
        defer c2.close();
        try std.testing.io.sleep(.fromMilliseconds(100), .awake);

        var r = try singleRequest(a, addr, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 503), r.status);
    }

    {
        var opts = testOptions();
        opts.header_timeout_ms = 300;
        var srv = try HttpServer.bind(a, std.testing.io, opts);
        const h = try srv.start(app);
        defer h.stop();

        var s = try connect(h.localAddr());
        defer s.close();
        try poller.writeAll(s.handle, "GET / HTTP/1.1\r\nHost: t\r\n");
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(a);
        var r = try readResponse(a, &s, &pending, false);
        defer r.deinit();
        try std.testing.expectEqual(@as(u16, 408), r.status);
    }
}

test "static files: ETag, 304, Range 206/416, and path traversal guard" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const dir_path = ".zig-cache/zighttp-static-test";
    const css_dir = ".zig-cache/zighttp-static-test/css";
    const css_file = ".zig-cache/zighttp-static-test/css/site.css";
    try std.Io.Dir.cwd().createDirPath(io, css_dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = css_file, .data = "0123456789" });

    var opts = testOptions();
    opts.static_root = dir_path;
    var srv = try HttpServer.bind(a, io, opts);
    const h = try srv.start(app);
    defer h.stop();
    const addr = h.localAddr();

    // 200 + Content-Type + ETag
    var r1 = try singleRequest(a, addr, "GET /css/site.css HTTP/1.1\r\nHost: t\r\n\r\n");
    defer r1.deinit();
    try std.testing.expectEqual(@as(u16, 200), r1.status);
    try std.testing.expectEqualStrings("0123456789", r1.body);
    try std.testing.expect(std.mem.indexOf(u8, r1.head, "Content-Type: text/css") != null);

    var etag: []const u8 = "";
    var lines = std.mem.splitSequence(u8, r1.head, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "ETag: ")) {
            etag = line[6..];
            break;
        }
    }
    try std.testing.expect(etag.len > 0);

    // 304 Not Modified
    const cond_req = try std.fmt.allocPrint(a, "GET /css/site.css HTTP/1.1\r\nHost: t\r\nIf-None-Match: {s}\r\n\r\n", .{etag});
    defer a.free(cond_req);
    var r2 = try singleRequest(a, addr, cond_req);
    defer r2.deinit();
    try std.testing.expectEqual(@as(u16, 304), r2.status);

    // 206 Partial Content
    var r3 = try singleRequest(a, addr, "GET /css/site.css HTTP/1.1\r\nHost: t\r\nRange: bytes=2-5\r\n\r\n");
    defer r3.deinit();
    try std.testing.expectEqual(@as(u16, 206), r3.status);
    try std.testing.expectEqualStrings("2345", r3.body);
    try std.testing.expect(std.mem.indexOf(u8, r3.head, "Content-Range: bytes 2-5/10") != null);

    // 416 Range Not Satisfiable
    var r4 = try singleRequest(a, addr, "GET /css/site.css HTTP/1.1\r\nHost: t\r\nRange: bytes=50-\r\n\r\n");
    defer r4.deinit();
    try std.testing.expectEqual(@as(u16, 416), r4.status);

    // Path traversal falls through to app -> 404
    var r5 = try singleRequest(a, addr, "GET /css/..%2f..%2fsecret HTTP/1.1\r\nHost: t\r\n\r\n");
    defer r5.deinit();
    try std.testing.expectEqual(@as(u16, 404), r5.status);
}

fn mapUrlHandler(ctx: *HttpContext) anyerror!void {
    // A handler that maps the URL itself must not reach a private folder either.
    const p = ctx.request.path();
    if (std.mem.startsWith(u8, p, "/js/")) {
        const file = try ctx.request.mapPath(ctx.allocator, p);
        defer ctx.allocator.free(file);
        if (ctx.response.transmitFile(file)) |_| return else |_| {}
    }
    ctx.response.status_code = 404;
}

test "private files cannot be reached" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/zighttp-private-test";
    inline for (.{ "/wwwroot/js", "/wwwroot/.git", "/wwwroot/.well-known", "/app_data" }) |d| try cwd.createDirPath(io, root ++ d);
    inline for (.{ "/wwwroot/js/site.js", "/wwwroot/.well-known/token" }) |f| try cwd.writeFile(io, .{ .sub_path = root ++ f, .data = "ok" });
    inline for (.{ "/app_data/config.json", "/wwwroot/.env", "/wwwroot/.git/config", "/wwwroot/js/.hidden.js" }) |f| {
        try cwd.writeFile(io, .{ .sub_path = root ++ f, .data = "TOP SECRET" });
    }

    var opts = testOptions();
    opts.content_root = root;
    opts.static_root = root ++ "/wwwroot";
    var srv = try HttpServer.bind(a, io, opts);
    const h = try srv.start(mapUrlHandler);
    defer h.stop();
    const addr = h.localAddr();

    inline for (.{ "/js/site.js", "/.well-known/token" }) |p| {
        var r = try singleRequest(a, addr, "GET " ++ p ++ " HTTP/1.1\r\nHost: t\r\n\r\n");
        defer r.deinit();
        try std.testing.expectEqualStrings("ok", r.body);
    }
    inline for (.{
        "/.env",                              "/.git/config",                      "/js/.hidden.js",
        "/js/%2ehidden.js",                   "/%2egit/config",                    "/js/..%2fapp_data/config.json",
        "/js/%2e%2e/app_data/config.json",    "/js/../app_data/config.json",       "/js/..%5capp_data/config.json",
        "/js/%2e%2e%5capp_data/config.json",  "/js/..%20/app_data/config.json",    "/js/...%2fapp_data/config.json",
        "/js/%2f..%2fapp_data/config.json",   "/js/..%2f..%2fapp_data/config.json", "/js/..%20/..%20/app_data/config.json",
    }) |p| {
        var r = try singleRequest(a, addr, "GET " ++ p ++ " HTTP/1.1\r\nHost: t\r\n\r\n");
        defer r.deinit();
        errdefer std.debug.print("path: {s}\n", .{p});
        try std.testing.expectEqual(@as(u16, 404), r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.body, "SECRET") == null);
    }
}