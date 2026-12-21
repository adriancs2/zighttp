//! Tier 1 tests: HTTP/1.1 request-head parser, smuggling defences, zero-copy chunked decoder, HTTP dates.

const std = @import("std");
const zighttp = @import("zighttp");
const wire = zighttp.wire;

fn expectComplete(raw: []const u8) !struct { head: wire.HttpRequestHead, consumed: usize } {
    const out = try wire.parseHead(std.testing.allocator, raw, .{});
    switch (out) {
        .complete => |c| return .{ .head = c.head, .consumed = c.consumed },
        else => return error.TestUnexpectedResult,
    }
}

fn expectStatus(raw: []const u8) !u16 {
    const out = try wire.parseHead(std.testing.allocator, raw, .{});
    switch (out) {
        .err => |e| return e.status,
        .complete => |*c| {
            var h = c.head;
            h.deinit(std.testing.allocator);
            return error.TestUnexpectedResult;
        },
        .incomplete => return error.TestUnexpectedResult,
    }
}

test "parses simple GET" {
    const raw = "GET /a/b?x=1&y=two HTTP/1.1\r\nHost: example\r\nUser-Agent: t\r\n\r\n";
    var r = try expectComplete(raw);
    defer r.head.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("GET", r.head.method);
    try std.testing.expectEqualStrings("/a/b", r.head.path);
    try std.testing.expectEqualStrings("x=1&y=two", r.head.query);
    try std.testing.expectEqual(@as(u8, 1), r.head.version_minor);
    try std.testing.expect(r.head.keep_alive);
    try std.testing.expectEqual(wire.BodyKind.none, r.head.body_kind);
    try std.testing.expectEqualStrings("t", r.head.headers.get("user-agent").?);
    try std.testing.expectEqual(raw.len, r.consumed);
}

test "incomplete until blank line" {
    const out = try wire.parseHead(std.testing.allocator, "GET / HTTP/1.1\r\nHost: x\r\n", .{});
    try std.testing.expect(out == .incomplete);
}

test "consumed stops at body for pipelining" {
    const raw = "POST /p HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabcGET / HTTP/1.1\r\n";
    var r = try expectComplete(raw);
    defer r.head.deinit(std.testing.allocator);

    try std.testing.expectEqual(wire.BodyKind{ .content_length = 3 }, r.head.body_kind);
    try std.testing.expectEqualStrings("abc", raw[r.consumed .. r.consumed + 3]);
}

test "HTTP/1.0 keep-alive rules" {
    {
        var r = try expectComplete("GET / HTTP/1.0\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expect(!r.head.keep_alive);
    }
    {
        var r = try expectComplete("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expect(r.head.keep_alive);
    }
    {
        var r = try expectComplete("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expect(!r.head.keep_alive);
    }
}

test "absolute-form target and Host override (RFC 9112 section 3.2.2)" {
    {
        var r = try expectComplete("GET http://real.example:8080/x/y?q=1 HTTP/1.1\r\nHost: spoofed.example\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("/x/y", r.head.path);
        try std.testing.expectEqualStrings("q=1", r.head.query);
        try std.testing.expectEqualStrings("real.example:8080", r.head.host);
        try std.testing.expectEqualStrings("real.example:8080", r.head.headers.get("host").?);
        try std.testing.expectEqual(@as(usize, 1), r.head.headers.countOf("host"));
    }
    // Query directly after authority, uppercase scheme
    {
        var r = try expectComplete("GET HTTP://a.example?x=1 HTTP/1.1\r\nHost: b\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("a.example", r.head.host);
        try std.testing.expectEqualStrings("/", r.head.path);
        try std.testing.expectEqualStrings("x=1", r.head.query);
    }
    // Deprecated userinfo rejected (cshttp strictness)
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET http://user:pw@a.example/p HTTP/1.1\r\nHost: b\r\n\r\n"));
    // Empty host rejected; HTTP/1.1 still requires Host header
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET http:///p HTTP/1.1\r\nHost: x\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET http://a.example/p HTTP/1.1\r\n\r\n"));
}

test "rejects fragment, bare LF, bare CR, obs-fold, space before colon" {
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET /p#frag HTTP/1.1\r\nHost: x\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTP/1.1\nHost: x\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTP/1.1\r\nHost: x\rY: z\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTP/1.1\r\nHost: x\r\nX-A: 1\r\n  continued\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTP/1.1\r\nHost : x\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTP/1.1\r\nHost: bad host\r\n\r\n"));
}

test "CONNECT returns 501 and asterisk only for OPTIONS" {
    try std.testing.expectEqual(@as(u16, 501), try expectStatus("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET * HTTP/1.1\r\nHost: x\r\n\r\n"));
    var r = try expectComplete("OPTIONS * HTTP/1.1\r\nHost: x\r\n\r\n");
    defer r.head.deinit(std.testing.allocator);
    try std.testing.expectEqual(wire.TargetForm.asterisk, r.head.target_form);
    try std.testing.expectEqualStrings("*", r.head.path);
}

test "smuggling: TE + CL, conflicting CL, transfer codings" {
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n"));
    {
        var r = try expectComplete("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5, 5\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expectEqual(wire.BodyKind{ .content_length = 5 }, r.head.body_kind);
    }
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: -1\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked, gzip\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked, chunked\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 501), try expectStatus("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n"));
    {
        var r = try expectComplete("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expectEqual(wire.BodyKind.chunked, r.head.body_kind);
    }
}

test "Host rules, versions, Expect, leading empty lines" {
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTP/1.1\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n"));

    // HTTP/1.2+ handled as HTTP/1.1
    {
        var r = try expectComplete("GET / HTTP/1.2\r\nHost: x\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u8, 1), r.head.version_minor);
        try std.testing.expect(r.head.keep_alive);
    }
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTP/1.2\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 505), try expectStatus("GET / HTTP/2.0\r\nHost: x\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 505), try expectStatus("GET / HTTP/0.9\r\nHost: x\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTX/1.1\r\nHost: x\r\n\r\n"));
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("GET / HTTP/1.10\r\nHost: x\r\n\r\n"));

    // Expect
    {
        var r = try expectComplete("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nExpect: 100-continue\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expect(r.head.expect_continue);
    }
    try std.testing.expectEqual(@as(u16, 417), try expectStatus("POST / HTTP/1.1\r\nHost: x\r\nExpect: something\r\n\r\n"));

    // Leading empty lines ignored up to 8, rejected past 8
    {
        var r = try expectComplete("\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n");
        defer r.head.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("GET", r.head.method);
    }
    try std.testing.expectEqual(@as(u16, 400), try expectStatus("\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "size limits: 414 and 431" {
    const a = std.testing.allocator;
    const a9000: [9000]u8 = @splat('a');
    const long_uri = try std.fmt.allocPrint(a, "GET /{s} HTTP/1.1\r\nHost: x\r\n\r\n", .{&a9000});
    defer a.free(long_uri);
    try std.testing.expectEqual(@as(u16, 414), try expectStatus(long_uri));

    const b40000: [40000]u8 = @splat('b');
    const big_hdr = try std.fmt.allocPrint(a, "GET / HTTP/1.1\r\nHost: x\r\nX-Big: {s}\r\n\r\n", .{&b40000});
    defer a.free(big_hdr);
    try std.testing.expectEqual(@as(u16, 431), try expectStatus(big_hdr));
}

test "chunked decoder: whole body, byte-by-byte, malformed" {
    const chunked_input = "7\r\npart 1\n\r\n7;ext=1\r\npart 2\n\r\n0\r\nX-Trailer: yes\r\n\r\nNEXT";
    const a = std.testing.allocator;

    // Whole body
    {
        var d = wire.ChunkedDecoder.init();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        const used = try d.feed(a, chunked_input, &out);
        try std.testing.expect(d.isDone());
        try std.testing.expectEqualStrings("part 1\npart 2\n", out.items);
        try std.testing.expectEqualStrings("NEXT", chunked_input[used..]);
    }

    // Byte by byte
    {
        var d = wire.ChunkedDecoder.init();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        const body = chunked_input[0 .. chunked_input.len - 4];
        for (body) |b| {
            const used = try d.feed(a, &.{b}, &out);
            try std.testing.expectEqual(@as(usize, 1), used);
        }
        try std.testing.expect(d.isDone());
        try std.testing.expectEqualStrings("part 1\npart 2\n", out.items);
    }

    // Malformed
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        var d1 = wire.ChunkedDecoder.init();
        try std.testing.expectError(error.MalformedChunked, d1.feed(a, "zz\r\n", &out));
        var d2 = wire.ChunkedDecoder.init();
        try std.testing.expectError(error.MalformedChunked, d2.feed(a, "3\r\nabcX", &out));
        var d3 = wire.ChunkedDecoder.init();
        try std.testing.expectError(error.MalformedChunked, d3.feed(a, "3\nabc", &out));
        var d4 = wire.ChunkedDecoder.init();
        try std.testing.expectError(error.MalformedChunked, d4.feed(a, "ffffffffffffffffff\r\n", &out));
    }
}

test "HTTP date formatting" {
    var buf: [29]u8 = undefined;
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", wire.formatHttpDate(0, &buf));
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", wire.formatHttpDate(784_111_777, &buf));
}
