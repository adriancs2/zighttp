//! Randomized mutation fuzzing & security stress tests ported from cshttp.Tests/FuzzTests.cs
//! and ServerTests.cs. Seeds are fixed so any failure is 100% reproducible, and Zig's
//! `std.testing.allocator` verifies zero memory leaks across all iterations.

const std = @import("std");
const zighttp = @import("zighttp");
const wire = zighttp.wire;
const web = zighttp.web;
const poller = zighttp.server.poller;

const seeds = [_][]const u8{
    "GET / HTTP/1.1\r\nHost: a\r\n\r\n",
    "GET /path/to?x=1&y=%20 HTTP/1.1\r\nHost: example.com:80\r\nUser-Agent: fuzz\r\nCookie: a=1; b=2\r\nAccept: */*\r\n\r\n",
    "POST /form HTTP/1.1\r\nHost: h\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 7\r\n\r\na=1&b=2",
    "POST /up HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
    "HEAD /x HTTP/1.0\r\nConnection: keep-alive\r\n\r\n",
    "OPTIONS * HTTP/1.1\r\nHost: h\r\n\r\n",
    "GET http://proxy.example/abs?q HTTP/1.1\r\nHost: other\r\nExpect: 100-continue\r\n\r\n",
};

const tokens = [_][]const u8{
    "\r", "\n", "\r\n", " ", "\t", ":", "\x00", "%", ",", ";", "\x80", "\xff", "chunked",
    "Content-Length: 5\r\n", "Transfer-Encoding: chunked\r\n", "Host: x\r\n", "HTTP/1.1", "\r\n\r\n", "--", "=", "&",
};

fn mutate(allocator: std.mem.Allocator, rnd: std.Random, src: []const u8) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(allocator);
    try b.appendSlice(allocator, src);

    const ops = rnd.intRangeLessThan(usize, 1, 5);
    for (0..ops) |_| {
        const op = rnd.intRangeLessThan(u8, 0, 6);
        const pos = if (b.items.len == 0) 0 else rnd.intRangeLessThan(usize, 0, b.items.len);
        switch (op) {
            0 => {
                if (b.items.len > 0) b.items[pos] = rnd.int(u8);
            },
            1 => {
                const tok = tokens[rnd.intRangeLessThan(usize, 0, tokens.len)];
                try b.insertSlice(allocator, pos, tok);
            },
            2 => {
                if (b.items.len > 0) {
                    const count = @min(b.items.len - pos, rnd.intRangeLessThan(usize, 1, 8));
                    const tail_len = b.items.len - (pos + count);
                    std.mem.copyForwards(u8, b.items[pos .. pos + tail_len], b.items[pos + count ..]);
                    b.items.len -= count;
                }
            },
            3 => {
                if (b.items.len > 0) {
                    const len = @min(b.items.len - pos, rnd.intRangeLessThan(usize, 1, 20));
                    const dup = try allocator.dupe(u8, b.items[pos .. pos + len]);
                    defer allocator.free(dup);
                    try b.insertSlice(allocator, pos, dup);
                }
            },
            4 => {
                b.items.len = pos;
            },
            5 => {
                try b.insert(allocator, pos, rnd.int(u8));
            },
            else => unreachable,
        }
    }
    return b.toOwnedSlice(allocator);
}

fn isAllowedError(status: u16) bool {
    return switch (status) {
        400, 414, 417, 431, 501, 505 => true,
        else => false,
    };
}

test "core: every byte prefix of valid request head is incomplete" {
    const a = std.testing.allocator;
    const raw = "POST /x HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\nX-A:  v  \r\n\r\n";
    for (0..raw.len) |i| {
        const out = try wire.parseHead(a, raw[0..i], .{});
        try std.testing.expect(out == .incomplete);
    }
    var full = try wire.parseHead(a, raw, .{});
    switch (full) {
        .complete => |*c| {
            defer c.head.deinit(a);
            try std.testing.expectEqualStrings("v", c.head.headers.get("X-A").?);
            try std.testing.expectEqual(wire.BodyKind{ .content_length = 3 }, c.head.body_kind);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "fuzz: 40,000 mutated request heads never leak, crash, or break invariants" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(20261019);
    const rnd = prng.random();

    var complete_count: usize = 0;
    var error_count: usize = 0;

    for (0..40_000) |_| {
        const seed = seeds[rnd.intRangeLessThan(usize, 0, seeds.len)];
        const input = try mutate(a, rnd, seed);
        defer a.free(input);

        var res = try wire.parseHead(a, input, .{});
        switch (res) {
            .incomplete => {},
            .err => |e| {
                error_count += 1;
                try std.testing.expect(isAllowedError(e.status));
            },
            .complete => |*c| {
                defer c.head.deinit(a);
                complete_count += 1;
                try std.testing.expect(c.consumed > 0 and c.consumed <= input.len);
                if (c.head.version_minor >= 1) {
                    try std.testing.expect(c.head.headers.countOf("Host") == 1);
                }
                if (c.head.body_kind == .chunked) {
                    try std.testing.expect(!c.head.headers.contains("Content-Length"));
                }
                // Any strict prefix of a valid complete head must be `.incomplete`.
                const p = rnd.intRangeLessThan(usize, 0, c.consumed);
                const pr = try wire.parseHead(a, input[0..p], .{});
                if (pr != .incomplete) {
                    if (pr == .complete) {
                        var h2 = pr.complete.head;
                        h2.deinit(a);
                    }
                    return error.PrefixWasNotIncomplete;
                }
            },
        }
    }
    try std.testing.expect(complete_count > 1000 and error_count > 1000);
}

test "fuzz: 30,000 mutated chunked bodies never crash or overread + 200 random round trips" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(77);
    const rnd = prng.random();

    const chunk_seeds = [_][]const u8{
        "5\r\nhello\r\n0\r\n\r\n",
        "a;x=1\r\n0123456789\r\n1\r\nz\r\n0\r\nT: v\r\n\r\n",
        "0\r\n\r\n",
    };

    for (0..30_000) |_| {
        const seed = chunk_seeds[rnd.intRangeLessThan(usize, 0, chunk_seeds.len)];
        const input = try mutate(a, rnd, seed);
        defer a.free(input);

        var d = wire.ChunkedDecoder.init();
        var pos: usize = 0;
        var guard: usize = 0;
        while (pos <= input.len and guard < 10_000) : (guard += 1) {
            const avail = @min(input.len - pos, rnd.intRangeLessThan(usize, 1, 8));
            const r = d.decode(input[pos .. pos + avail]);
            try std.testing.expect(r.consumed <= avail);
            if (r.status == .data) {
                try std.testing.expect(r.slice.len > 0 and r.slice.len <= avail);
            }
            pos += r.consumed;
            if (r.status == .complete or r.status == .err) break;
            if (r.status == .need_more_data and pos >= input.len) break;
        }
        try std.testing.expect(guard < 10_000);
    }

    // 200 randomized chunked round trips
    for (0..200) |_| {
        const data_len = rnd.intRangeLessThan(usize, 0, 2000);
        const data = try a.alloc(u8, data_len);
        defer a.free(data);
        rnd.bytes(data);

        var enc: std.ArrayList(u8) = .empty;
        defer enc.deinit(a);
        var p: usize = 0;
        while (p < data.len) {
            const n = @min(data.len - p, rnd.intRangeLessThan(usize, 1, 300));
            var hdr: [32]u8 = undefined;
            const prefix = std.fmt.bufPrint(&hdr, "{x}\r\n", .{n}) catch unreachable;
            try enc.appendSlice(a, prefix);
            try enc.appendSlice(a, data[p .. p + n]);
            try enc.appendSlice(a, "\r\n");
            p += n;
        }
        try enc.appendSlice(a, "0\r\n\r\n");

        var dec = wire.ChunkedDecoder.init();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        var pos: usize = 0;
        while (!dec.isDone()) {
            const avail = @min(enc.items.len - pos, rnd.intRangeLessThan(usize, 1, 120));
            const used = try dec.feed(a, enc.items[pos .. pos + avail], &out);
            pos += used;
        }
        try std.testing.expectEqual(enc.items.len, pos);
        try std.testing.expectEqualSlices(u8, data, out.items);
    }
}

test "fuzz: 10,000 mutated multipart bodies and 10,000 URL/cookie/HTML inputs" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(99);
    const rnd = prng.random();

    const mp_seed =
        "--Bnd\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" ++
        "--Bnd\r\nContent-Disposition: form-data; name=\"f\"; filename=\"x.txt\"\r\nContent-Type: text/plain\r\n\r\nfile data\r\n" ++
        "--Bnd--\r\n";

    for (0..10_000) |_| {
        const input = try mutate(a, rnd, mp_seed);
        defer a.free(input);
        var form: web.NameValueCollection = .empty;
        defer form.deinit(a);
        var files: web.FileCollection = .empty;
        defer files.deinit(a);
        web.multipart.parse(a, input, "Bnd", &form, &files) catch {};
    }

    const alphabet = "%+&=;a1 \"\\\r\n#xX;&";
    for (0..10_000) |_| {
        const len = rnd.intRangeLessThan(usize, 0, 32);
        var buf: [32]u8 = undefined;
        for (0..len) |k| buf[k] = alphabet[rnd.intRangeLessThan(usize, 0, alphabet.len)];
        const s = buf[0..len];

        var q = try web.url_encoding.parseUrlEncoded(a, s);
        q.deinit(a);

        var c: web.NameValueCollection = .empty;
        try web.cookies.parseCookieHeader(a, s, &c);
        c.deinit(a);

        const enc = try web.utility.urlEncode(a, s);
        defer a.free(enc);
        const dec = try web.utility.urlDecode(a, enc);
        defer a.free(dec);
        try std.testing.expectEqualStrings(s, dec);

        const html = try web.utility.htmlEncode(a, s);
        defer a.free(html);
    }
}

fn fuzzHandler(ctx: *zighttp.HttpContext) anyerror!void {
    const p = ctx.request.path();
    if (std.mem.eql(u8, p, "/hello")) {
        try ctx.response.write("hello");
    } else if (std.mem.eql(u8, p, "/echo")) {
        try ctx.response.write(ctx.request.bodyText());
    } else {
        ctx.response.status_code = 404;
        try ctx.response.write("nf");
    }
}

test "server: 1-byte-at-a-time delivery, TLS garbage on plain port, 13 path-traversal attacks" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const dir = ".zig-cache/zighttp-sec-test";
    const sub = ".zig-cache/zighttp-sec-test/static";
    try std.Io.Dir.cwd().createDirPath(io, sub);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/secret.txt", .data = "TOP SECRET" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sub ++ "/site.css", .data = "ok" });

    var srv = try zighttp.HttpServer.bind(a, io, .{
        .bindings = &.{"127.0.0.1:0"},
        .workers = 8,
        .static_root = sub,
        .header_timeout_ms = 2000,
        .keep_alive_timeout_ms = 2000,
    });
    const h = try srv.start(fuzzHandler);
    defer h.stop();
    const addr = h.localAddr();

    // 1. One byte at a time TCP delivery
    {
        var s = try poller.TcpStream.connect(addr);
        defer s.close();
        const req = "POST /echo HTTP/1.1\r\nHost: h\r\nContent-Length: 11\r\n\r\nhello world";
        for (req) |b| {
            try poller.writeAll(s.handle, &.{b});
        }
        var resp: [1024]u8 = undefined;
        var total: usize = 0;
        while (total < resp.len) {
            switch (poller.readBlocking(s.handle, resp[total..], 2000)) {
                .data => |n| {
                    total += n;
                    if (std.mem.indexOf(u8, resp[0..total], "hello world") != null) break;
                },
                else => break,
            }
        }
        try std.testing.expect(std.mem.indexOf(u8, resp[0..total], "200 OK") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp[0..total], "hello world") != null);
    }

    // 2. TLS ClientHello garbage on plain HTTP port -> 400
    {
        var s = try poller.TcpStream.connect(addr);
        defer s.close();
        try poller.writeAll(s.handle, "\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03\r\n\r\n");
        var resp: [512]u8 = undefined;
        const r = poller.readBlocking(s.handle, &resp, 2000);
        try std.testing.expect(r == .data);
        try std.testing.expect(std.mem.startsWith(u8, resp[0..r.data], "HTTP/1.1 400"));
    }

    // 3. 13 path-traversal attacks must never leak secret.txt
    const attacks = [_][]const u8{
        "/../secret.txt",
        "/%2e%2e/secret.txt",
        "/..%2fsecret.txt",
        "/..%5csecret.txt",
        "/sub/../../secret.txt",
        "/site.css%00.png",
        "/%2fetc%2fpasswd",
        "/C:%5cWindows%5cwin.ini",
        "/..%c0%afsecret.txt",
        "//../secret.txt",
        "/./../secret.txt",
        "/..\\secret.txt",
        "/%2e%2e%2fsecret.txt",
    };
    for (attacks) |atk| {
        var s = try poller.TcpStream.connect(addr);
        defer s.close();
        const raw = try std.fmt.allocPrint(a, "GET {s} HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n", .{atk});
        defer a.free(raw);
        try poller.writeAll(s.handle, raw);
        var resp: [1024]u8 = undefined;
        const r = poller.readBlocking(s.handle, &resp, 2000);
        try std.testing.expect(r == .data);
        const text = resp[0..r.data];
        try std.testing.expect(std.mem.indexOf(u8, text, "TOP SECRET") == null);
        try std.testing.expect(std.mem.startsWith(u8, text, "HTTP/1.1 404") or std.mem.startsWith(u8, text, "HTTP/1.1 400"));
    }

    // 4. 8 concurrent threads firing mutated requests at live server; server stays healthy
    const ThreadCtx = struct {
        addr: poller.IpAddr,
        seed: u64,
        allocator: std.mem.Allocator,
    };
    const worker = struct {
        fn run(ctx: ThreadCtx) void {
            var p = std.Random.DefaultPrng.init(ctx.seed);
            const r = p.random();
            var sink: [512]u8 = undefined;
            for (0..30) |_| {
                const seed = seeds[r.intRangeLessThan(usize, 0, seeds.len)];
                const input = mutate(ctx.allocator, r, seed) catch continue;
                defer ctx.allocator.free(input);
                var s = poller.TcpStream.connect(ctx.addr) catch continue;
                defer s.close();
                poller.writeAll(s.handle, input) catch {};
                _ = poller.readBlocking(s.handle, &sink, 200);
            }
        }
    }.run;

    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, idx| {
        t.* = try std.Thread.spawn(.{}, worker, .{ThreadCtx{
            .addr = addr,
            .seed = 1000 + idx,
            .allocator = a,
        }});
    }
    for (&threads) |*t| t.join();

    // Server must still respond 200 hello after the storm
    {
        var s = try poller.TcpStream.connect(addr);
        defer s.close();
        try poller.writeAll(s.handle, "GET /hello HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n");
        var resp: [512]u8 = undefined;
        var total: usize = 0;
        while (total < resp.len) {
            switch (poller.readBlocking(s.handle, resp[total..], 2000)) {
                .data => |n| total += n,
                else => break,
            }
        }
        try std.testing.expect(std.mem.indexOf(u8, resp[0..total], "200 OK") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp[0..total], "hello") != null);
    }
}
