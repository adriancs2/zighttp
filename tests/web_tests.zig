//! Tier 2 tests: request/response objects, forms, multipart, cookies, streaming, ambient API (no sockets).

const std = @import("std");
const zighttp = @import("zighttp");
const HttpRequest = zighttp.HttpRequest;
const HttpContext = zighttp.HttpContext;
const HttpCookie = zighttp.HttpCookie;
const ambient = zighttp.ambient;
const Request = zighttp.Request;
const Response = zighttp.Response;

fn splitResponse(text: []const u8) struct { head: []const u8, body: []const u8 } {
    const idx = std.mem.indexOf(u8, text, "\r\n\r\n").?;
    return .{ .head = text[0..idx], .body = text[idx + 4 ..] };
}

test "query string is decoded" {
    const a = std.testing.allocator;
    var req = try HttpRequest.parse(a, "GET /s?q=zig+http&x=%E2%9C%93&empty HTTP/1.1\r\n\r\n");
    defer req.deinit();

    try std.testing.expectEqualStrings("zig http", req.queryString().getOrEmpty("q"));
    try std.testing.expectEqualStrings("\xE2\x9C\x93", req.queryString().getOrEmpty("x"));
    try std.testing.expect(req.queryString().contains("empty"));
    try std.testing.expectEqualStrings("", req.queryString().getOrEmpty("missing"));
}

test "request host and ambient host" {
    const a = std.testing.allocator;
    var req = try HttpRequest.parse(a, "GET http://proxy-target.example/x HTTP/1.1\r\nHost: other\r\n\r\n");
    defer req.deinit();
    try std.testing.expectEqualStrings("proxy-target.example", req.host());
    try std.testing.expectEqualStrings("proxy-target.example", req.header("host").?);

    var raw = try HttpContext.fromRaw(a, std.testing.io, "GET / HTTP/1.1\r\nHost: site.example\r\n\r\n");
    defer raw.deinit();
    const h = ambient.enter(&raw.ctx, struct {
        fn run() []const u8 {
            return Request.host();
        }
    }.run);
    try std.testing.expectEqualStrings("site.example", h);
}

test "path is decoded but plus is kept" {
    const a = std.testing.allocator;
    var req = try HttpRequest.parse(a, "GET /my%20doc+1.txt HTTP/1.1\r\n\r\n");
    defer req.deinit();
    try std.testing.expectEqualStrings("/my doc+1.txt", req.path());
    try std.testing.expectEqualStrings("/my%20doc+1.txt", req.rawPath());
}

test "urlencoded form post" {
    const a = std.testing.allocator;
    const body = "name=Jane+Doe&tel=0123&tag=a&tag=b";
    const raw = try std.fmt.allocPrint(a, "POST /signup HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    defer a.free(raw);

    var req = try HttpRequest.parse(a, raw);
    defer req.deinit();
    try std.testing.expectEqualStrings("Jane Doe", req.form().getOrEmpty("name"));
    try std.testing.expectEqualStrings("0123", req.form().getOrEmpty("tel"));
    const tags = try req.form().getValues(a, "tag");
    defer a.free(tags);
    try std.testing.expectEqual(@as(usize, 2), tags.len);
    try std.testing.expectEqualStrings("a", tags[0]);
    try std.testing.expectEqualStrings("b", tags[1]);
    try std.testing.expect(req.files().isEmpty());
}

test "form is empty for JSON body" {
    const a = std.testing.allocator;
    var req = try HttpRequest.parse(a, "POST / HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 9\r\n\r\n{\"a\":\"b\"}");
    defer req.deinit();
    try std.testing.expect(req.form().isEmpty());
    try std.testing.expectEqualStrings("{\"a\":\"b\"}", req.bodyText());
}

fn buildMultipartRequest(a: std.mem.Allocator) ![]u8 {
    const b = "----zighttpBoundary42";
    const body =
        "--" ++ b ++ "\r\n" ++
        "Content-Disposition: form-data; name=\"title\"\r\n\r\n" ++
        "My holiday\r\n" ++
        "--" ++ b ++ "\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"C:\\\\photos\\\\beach; 1.txt\"\r\n" ++
        "Content-Type: text/plain\r\n\r\n" ++
        "line one\r\nline two\r\n" ++
        "--" ++ b ++ "\r\n" ++
        "Content-Disposition: form-data; name=\"empty\"; filename=\"\"\r\n" ++
        "Content-Type: application/octet-stream\r\n\r\n" ++
        "\r\n" ++
        "--" ++ b ++ "--\r\n";
    return std.fmt.allocPrint(a, "POST /upload HTTP/1.1\r\nContent-Type: multipart/form-data; boundary={s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ b, body.len, body });
}

test "multipart fields and files" {
    const a = std.testing.allocator;
    const raw = try buildMultipartRequest(a);
    defer a.free(raw);

    var req = try HttpRequest.parse(a, raw);
    defer req.deinit();

    try std.testing.expectEqualStrings("My holiday", req.form().getOrEmpty("title"));
    const f = req.files().get("file").?;
    try std.testing.expectEqualStrings("C:\\photos\\beach; 1.txt", f.file_name);
    const safe = (try f.safeFileName(a)).?;
    defer a.free(safe);
    try std.testing.expectEqualStrings("beach; 1.txt", safe);
    try std.testing.expectEqualStrings("text/plain", f.content_type);
    try std.testing.expectEqualStrings("line one\r\nline two", f.data);

    const empty = req.files().get("empty").?;
    try std.testing.expectEqual(@as(usize, 0), empty.contentLength());
    try std.testing.expectEqual(@as(?[]u8, null), try empty.safeFileName(a));
}

test "chunked request body" {
    const a = std.testing.allocator;
    var req = try HttpRequest.parse(a, "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n");
    defer req.deinit();
    try std.testing.expectEqualStrings("hello world", req.bodyText());
}

test "cookies and item precedence" {
    const a = std.testing.allocator;
    var req = try HttpRequest.parse(a, "GET /?id=from-query HTTP/1.1\r\nCookie: id=from-cookie; theme=\"dark\"\r\nCookie: lang=en\r\n\r\n");
    defer req.deinit();
    try std.testing.expectEqualStrings("dark", req.cookies().get("theme").?);
    try std.testing.expectEqualStrings("en", req.cookies().get("lang").?);
    try std.testing.expectEqualStrings("from-query", req.item("id").?);
    try std.testing.expectEqualStrings("dark", req.item("theme").?);
    try std.testing.expect(req.item("nope") == null);
}

test "mapPath stays inside content root" {
    const a = std.testing.allocator;
    var req = try HttpRequest.parse(a, "GET / HTTP/1.1\r\n\r\n");
    defer req.deinit();
    const p1 = try req.mapPath(a, "~/App_Data/x.db");
    defer a.free(p1);
    const expected1 = try std.fs.path.join(a, &.{ ".", "App_Data", "x.db" });
    defer a.free(expected1);
    try std.testing.expectEqualStrings(expected1, p1);

    const p2 = try req.mapPath(a, "/../../etc/passwd");
    defer a.free(p2);
    const expected2 = try std.fs.path.join(a, &.{ ".", "etc", "passwd" });
    defer a.free(expected2);
    try std.testing.expectEqualStrings(expected2, p2);

    // Drive letters and ".." (also with the trailing space Windows strips) are dropped, not followed.
    const expected3 = try std.fs.path.join(a, &.{ ".", "js", "x.json" });
    defer a.free(expected3);
    for ([_][]const u8{ "/js/../x.json", "/js/D:/x.json", "/js\\..\\x.json", "/js/.. /x.json", "/js/.../x.json" }) |p| {
        const mapped = try req.mapPath(a, p);
        defer a.free(mapped);
        try std.testing.expectEqualStrings(expected3, mapped);
    }
}

test "paths and file names that are not valid UTF-8 are errors, not panics" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bad = "x\xe0\x80\xae.txt";
    var raw = try HttpContext.fromRaw(a, io, "GET / HTTP/1.1\r\n\r\n");
    defer raw.deinit();
    try std.testing.expectError(error.FileNotFound, raw.ctx.response.transmitFile(bad));
    try std.testing.expectError(error.FileNotFound, raw.ctx.response.transmitFileRange(bad, 0, 1));
    try std.testing.expectError(error.FileNotFound, raw.ctx.response.transmitFile("src")); // a folder

    const mapped = try raw.ctx.request.mapPath(a, "/js/" ++ bad);
    defer a.free(mapped);
    try std.testing.expect(std.unicode.utf8ValidateSlice(mapped));

    const body = "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"" ++ bad ++ "\"\r\n\r\nhi\r\n--B--\r\n";
    const post = try std.fmt.allocPrint(a, "POST / HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=B\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    defer a.free(post);
    var req = try HttpRequest.parse(a, post);
    defer req.deinit();
    const file = req.files().get("f").?;
    try std.testing.expectEqual(@as(?[]u8, null), try file.safeFileName(a));
    try std.testing.expectError(error.BadPathName, file.saveAs(io, bad));
}

test "managed headers are sent once" {
    const a = std.testing.allocator;
    var raw = try HttpContext.fromRaw(a, std.testing.io, "GET / HTTP/1.1\r\n\r\n");
    defer raw.deinit();
    try raw.ctx.response.setCacheControl("private");
    try raw.ctx.response.setHeader("content-type", "application/json");
    try raw.ctx.response.setHeader("Cache-Control", "no-store");
    try raw.ctx.response.setHeader("Server", "mine");
    try raw.ctx.response.write("{}");
    try raw.ctx.response.complete();
    const text = raw.sink.text();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "ontent-") - std.mem.count(u8, text, "ontent-Length"));
    try std.testing.expect(std.mem.indexOf(u8, text, "Content-Type: application/json\r\n") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "Cache-Control: "));
    try std.testing.expect(std.mem.indexOf(u8, text, "Cache-Control: no-store\r\n") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "Server: "));
    try std.testing.expect(std.mem.indexOf(u8, text, "Server: mine\r\n") != null);
}

test "a file shorter than announced closes the connection" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const path = ".zig-cache/zighttp-short.txt";
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "0123456789" });

    var whole = try HttpContext.fromRaw(a, io, "GET / HTTP/1.1\r\n\r\n");
    defer whole.deinit();
    try whole.ctx.response.transmitFile(path);
    try std.testing.expect(whole.ctx.response.keepAlive());

    var short = try HttpContext.fromRaw(a, io, "GET / HTTP/1.1\r\n\r\n");
    defer short.deinit();
    try short.ctx.response.transmitFileRange(path, 0, 100);
    try std.testing.expect(!short.ctx.response.keepAlive());
}

test "buffered response uses Content-Length" {
    const a = std.testing.allocator;
    var raw = try HttpContext.fromRaw(a, std.testing.io, "GET / HTTP/1.1\r\n\r\n");
    defer raw.deinit();
    try raw.ctx.response.write("Hello ");
    try raw.ctx.response.write("world");
    try raw.ctx.response.complete();

    const parts = splitResponse(raw.sink.text());
    try std.testing.expect(std.mem.startsWith(u8, parts.head, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, parts.head, "Content-Length: 11") != null);
    try std.testing.expect(std.mem.indexOf(u8, parts.head, "Content-Type: text/html; charset=utf-8") != null);
    try std.testing.expect(std.mem.indexOf(u8, parts.head, "Transfer-Encoding") == null);
    try std.testing.expectEqualStrings("Hello world", parts.body);
}

test "flush switches to chunked" {
    const a = std.testing.allocator;
    var raw = try HttpContext.fromRaw(a, std.testing.io, "GET / HTTP/1.1\r\n\r\n");
    defer raw.deinit();
    try raw.ctx.response.write("part 1\n");
    try raw.ctx.response.flush();
    try std.testing.expect(raw.ctx.response.headersWritten());
    raw.ctx.response.status_code = 500; // ignored after headers sent
    try raw.ctx.response.write("part 2\n");
    try raw.ctx.response.complete();

    const parts = splitResponse(raw.sink.text());
    try std.testing.expect(std.mem.startsWith(u8, parts.head, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.indexOf(u8, parts.head, "Transfer-Encoding: chunked") != null);
    try std.testing.expectEqualStrings("7\r\npart 1\n\r\n7\r\npart 2\n\r\n0\r\n\r\n", parts.body);
}

test "HTTP/1.0 flush closes instead of chunking" {
    const a = std.testing.allocator;
    var raw = try HttpContext.fromRaw(a, std.testing.io, "GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n");
    defer raw.deinit();
    try raw.ctx.response.write("a");
    try raw.ctx.response.flush();
    try raw.ctx.response.write("b");
    try raw.ctx.response.complete();

    const parts = splitResponse(raw.sink.text());
    try std.testing.expect(std.mem.indexOf(u8, parts.head, "Connection: close") != null);
    try std.testing.expect(std.mem.indexOf(u8, parts.head, "chunked") == null);
    try std.testing.expectEqualStrings("ab", parts.body);
    try std.testing.expect(!raw.ctx.response.keepAlive());
}

test "redirect, cookies, and header injection blocking" {
    const a = std.testing.allocator;
    var raw = try HttpContext.fromRaw(a, std.testing.io, "POST /login HTTP/1.1\r\n\r\n");
    defer raw.deinit();
    try raw.ctx.response.write("ignored");
    try raw.ctx.response.setCookie(.{ .name = "ssid", .value = "abc", .http_only = true, .same_site = .lax });
    try raw.ctx.response.setCookie(.{ .name = "ssid", .value = "def" }); // replaces first
    try raw.ctx.response.setCookie(.{ .name = "bad name", .value = "x" }); // dropped
    try raw.ctx.response.setHeader("X-Evil", "a\r\nSet-Cookie: pwned=1");
    try raw.ctx.response.redirect("/dashboard\r\nX-Injected: 1");
    try raw.ctx.response.write("after end: ignored");
    try raw.ctx.response.complete();

    const parts = splitResponse(raw.sink.text());
    try std.testing.expect(std.mem.startsWith(u8, parts.head, "HTTP/1.1 302 Found"));
    try std.testing.expect(std.mem.indexOf(u8, parts.head, "Location: /dashboardX-Injected: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, parts.head, "pwned") == null);
    try std.testing.expect(std.mem.indexOf(u8, parts.head, "Set-Cookie: ssid=def; Path=/") != null);
    try std.testing.expect(std.mem.indexOf(u8, parts.body, "Object moved") != null);
    try std.testing.expect(std.mem.indexOf(u8, parts.body, "ignored") == null);
}

test "cookie value encoding and expired cookie" {
    const a = std.testing.allocator;
    const c = HttpCookie{ .name = "n", .value = "a b;c", .max_age = 60, .secure = true };
    const hdr = try c.toHeaderValue(a);
    defer a.free(hdr);
    try std.testing.expectEqualStrings("n=a%20b%3Bc; Path=/; Max-Age=60; Secure", hdr);

    const exp = HttpCookie.expired("n");
    const ehdr = try exp.toHeaderValue(a);
    defer a.free(ehdr);
    try std.testing.expect(std.mem.indexOf(u8, ehdr, "Max-Age=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, ehdr, "Expires=Thu, 01 Jan 1970 00:00:00 GMT") != null);
}

test "HEAD and 204 responses omit body" {
    const a = std.testing.allocator;
    {
        var raw = try HttpContext.fromRaw(a, std.testing.io, "HEAD / HTTP/1.1\r\n\r\n");
        defer raw.deinit();
        try raw.ctx.response.write("12345");
        try raw.ctx.response.complete();
        const parts = splitResponse(raw.sink.text());
        try std.testing.expect(std.mem.indexOf(u8, parts.head, "Content-Length: 5") != null);
        try std.testing.expectEqualStrings("", parts.body);
    }
    {
        var raw = try HttpContext.fromRaw(a, std.testing.io, "GET / HTTP/1.1\r\n\r\n");
        defer raw.deinit();
        raw.ctx.response.status_code = 204;
        try raw.ctx.response.write("should not be sent");
        try raw.ctx.response.complete();
        const parts = splitResponse(raw.sink.text());
        try std.testing.expect(std.mem.startsWith(u8, parts.head, "HTTP/1.1 204 No Content"));
        try std.testing.expect(std.mem.indexOf(u8, parts.head, "Content-Length") == null);
        try std.testing.expectEqualStrings("", parts.body);
    }
}

test "ambient Request and Response" {
    const a = std.testing.allocator;
    var raw = try HttpContext.fromRaw(a, std.testing.io, "GET /hi?name=Ann HTTP/1.1\r\nCookie: a=1\r\n\r\n");
    defer raw.deinit();

    try std.testing.expect(!ambient.isActive());
    try ambient.enter(&raw.ctx, struct {
        fn run() !void {
            try std.testing.expect(ambient.isActive());
            try std.testing.expectEqualStrings("/hi", Request.path());
            try std.testing.expectEqualStrings("Ann", Request.query("name"));
            try std.testing.expectEqualStrings("1", Request.cookie("a").?);
            Response.setStatusCode(201);
            try Response.write("Hello ");
            try Response.write(Request.query("name"));
        }
    }.run);
    try std.testing.expect(!ambient.isActive());
    try std.testing.expectEqual(@as(u16, 201), raw.ctx.response.status_code);
    try raw.ctx.response.complete();
    try std.testing.expect(std.mem.endsWith(u8, raw.sink.text(), "Hello Ann"));
}
