//! `HttpRequest`: everything the client sent, parsed lazily and cached.

const std = @import("std");
const wire = @import("../wire.zig");
const NameValueCollection = @import("collections.zig").NameValueCollection;
const cookies_mod = @import("cookies.zig");
const multipart = @import("multipart.zig");
const FileCollection = multipart.FileCollection;
const url_encoding = @import("url_encoding.zig");

pub const HttpRequest = struct {
    allocator: std.mem.Allocator,
    head: wire.HttpRequestHead,
    body: []u8,
    remote_addr: []u8,
    content_root: []u8,

    decoded_path: ?[]u8 = null,
    query_cache: ?NameValueCollection = null,
    form_parsed: bool = false,
    form_cache: NameValueCollection = .empty,
    files_cache: FileCollection = .empty,
    cookies_cache: ?NameValueCollection = null,

    pub fn init(
        allocator: std.mem.Allocator,
        head: wire.HttpRequestHead,
        body: []u8,
        remote_addr: []const u8,
        content_root: []const u8,
    ) !HttpRequest {
        const peer = try allocator.dupe(u8, remote_addr);
        errdefer allocator.free(peer);
        const root = try allocator.dupe(u8, content_root);
        return .{
            .allocator = allocator,
            .head = head,
            .body = body,
            .remote_addr = peer,
            .content_root = root,
        };
    }

    pub fn deinit(self: *HttpRequest) void {
        self.head.deinit(self.allocator);
        self.allocator.free(self.body);
        self.allocator.free(self.remote_addr);
        self.allocator.free(self.content_root);
        if (self.decoded_path) |p| self.allocator.free(p);
        if (self.query_cache) |*q| q.deinit(self.allocator);
        if (self.form_parsed) {
            self.form_cache.deinit(self.allocator);
            self.files_cache.deinit(self.allocator);
        }
        if (self.cookies_cache) |*c| c.deinit(self.allocator);
    }

    /// Builds a request from raw HTTP bytes without a socket. Handy in tests.
    /// `Host` is not required here, and Content-Length / chunked bodies are decoded automatically.
    pub fn parse(allocator: std.mem.Allocator, raw: []const u8) !HttpRequest {
        const outcome = try wire.parseHead(allocator, raw, .{ .require_host = false });
        var head: wire.HttpRequestHead = undefined;
        var consumed: usize = 0;
        switch (outcome) {
            .complete => |c| {
                head = c.head;
                consumed = c.consumed;
            },
            .incomplete => return error.IncompleteRequest,
            .err => return error.InvalidRequest,
        }
        errdefer head.deinit(allocator);

        const rest = raw[consumed..];
        const body: []u8 = switch (head.body_kind) {
            .none => try allocator.alloc(u8, 0),
            .content_length => |n_u64| blk: {
                const n: usize = @intCast(n_u64);
                if (rest.len < n) return error.IncompleteRequest;
                break :blk try allocator.dupe(u8, rest[0..n]);
            },
            .chunked => blk: {
                var dec = wire.ChunkedDecoder.init();
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                _ = try dec.feed(allocator, rest, &out);
                if (!dec.isDone()) return error.IncompleteRequest;
                break :blk try out.toOwnedSlice(allocator);
            },
        };
        errdefer allocator.free(body);

        return HttpRequest.init(allocator, head, body, "", ".");
    }

    pub fn httpMethod(self: *const HttpRequest) []const u8 {
        return self.head.method;
    }

    pub fn isGet(self: *const HttpRequest) bool {
        return std.mem.eql(u8, self.head.method, "GET");
    }

    pub fn isPost(self: *const HttpRequest) bool {
        return std.mem.eql(u8, self.head.method, "POST");
    }

    pub fn isHead(self: *const HttpRequest) bool {
        return std.mem.eql(u8, self.head.method, "HEAD");
    }

    pub fn rawUrl(self: *const HttpRequest) []const u8 {
        return self.head.target;
    }

    pub fn rawPath(self: *const HttpRequest) []const u8 {
        return self.head.path;
    }

    pub fn host(self: *const HttpRequest) []const u8 {
        return self.head.host;
    }

    /// Decoded path (percent-decoded, `+` kept literal). Cached on the request.
    pub fn path(self: *HttpRequest) []const u8 {
        if (self.decoded_path == null) {
            self.decoded_path = url_encoding.urlPathDecode(self.allocator, self.head.path) catch return self.head.path;
        }
        return self.decoded_path.?;
    }

    pub fn queryStringRaw(self: *const HttpRequest) []const u8 {
        return self.head.query;
    }

    pub fn queryString(self: *HttpRequest) *const NameValueCollection {
        if (self.query_cache == null) {
            self.query_cache = url_encoding.parseUrlEncoded(self.allocator, self.head.query) catch .empty;
        }
        return &self.query_cache.?;
    }

    pub fn form(self: *HttpRequest) *const NameValueCollection {
        self.ensureFormParsed();
        return &self.form_cache;
    }

    pub fn files(self: *HttpRequest) *const FileCollection {
        self.ensureFormParsed();
        return &self.files_cache;
    }

    fn ensureFormParsed(self: *HttpRequest) void {
        if (self.form_parsed) return;
        self.form_parsed = true;
        const ct = self.contentType();
        var parts = std.mem.splitScalar(u8, ct, ';');
        const mime = std.mem.trim(u8, parts.next() orelse "", " \t");
        if (std.ascii.eqlIgnoreCase(mime, "application/x-www-form-urlencoded")) {
            self.form_cache = url_encoding.parseUrlEncoded(self.allocator, self.body) catch .empty;
        } else if (multipart.boundaryFromContentType(ct)) |boundary| {
            multipart.parse(self.allocator, self.body, boundary, &self.form_cache, &self.files_cache) catch {};
        }
    }

    pub fn cookies(self: *HttpRequest) *const NameValueCollection {
        if (self.cookies_cache == null) {
            var c: NameValueCollection = .empty;
            for (self.head.headers.items()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "cookie")) {
                    cookies_mod.parseCookieHeader(self.allocator, h.value, &c) catch {};
                }
            }
            self.cookies_cache = c;
        }
        return &self.cookies_cache.?;
    }

    pub fn headers(self: *const HttpRequest) *const wire.HttpHeaders {
        return &self.head.headers;
    }

    pub fn header(self: *const HttpRequest, name: []const u8) ?[]const u8 {
        return self.head.headers.get(name);
    }

    pub fn contentType(self: *const HttpRequest) []const u8 {
        return self.header("content-type") orelse "";
    }

    pub fn contentLength(self: *const HttpRequest) usize {
        return self.body.len;
    }

    pub fn bodyBytes(self: *const HttpRequest) []const u8 {
        return self.body;
    }

    pub fn bodyText(self: *const HttpRequest) []const u8 {
        return self.body;
    }

    /// Looks `key` up in query string, then form, then cookies.
    pub fn item(self: *HttpRequest, key: []const u8) ?[]const u8 {
        if (self.queryString().get(key)) |v| return v;
        if (self.form().get(key)) |v| return v;
        return self.cookies().get(key);
    }

    pub fn userHostAddress(self: *const HttpRequest) []const u8 {
        return self.remote_addr;
    }

    pub fn userAgent(self: *const HttpRequest) []const u8 {
        return self.header("user-agent") orelse "";
    }

    pub fn urlReferrer(self: *const HttpRequest) ?[]const u8 {
        return self.header("referer");
    }

    pub fn keepAlive(self: *const HttpRequest) bool {
        return self.head.keep_alive;
    }

    pub fn contentRoot(self: *const HttpRequest) []const u8 {
        return self.content_root;
    }

    /// Maps `~/App_Data/x.db` or `/App_Data/x.db` under `content_root`.
    /// Drops `..`, `.`, empty segments, drive prefixes and invalid UTF-8 so the result stays inside
    /// and can be opened.
    /// It does not know which of your folders are private: serve public files from
    /// `static_root`, a folder that holds nothing else.
    /// Caller owns the returned path slice.
    pub fn mapPath(self: *const HttpRequest, allocator: std.mem.Allocator, virtual_path: []const u8) ![]u8 {
        var rel = virtual_path;
        while (rel.len > 0 and (rel[0] == '~' or rel[0] == '/' or rel[0] == '\\')) {
            rel = rel[1..];
        }
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(allocator);
        try parts.append(allocator, self.content_root);

        var it = std.mem.tokenizeAny(u8, rel, "/\\");
        while (it.next()) |seg| {
            // ".", ".." and, because Windows strips trailing dots and spaces, ".. " and the like.
            if (std.mem.trimEnd(u8, seg, ". ").len == 0) continue;
            if (std.mem.indexOfScalar(u8, seg, ':') != null) continue;
            // On Windows, std panics when it is asked to open a path that is not valid UTF-8.
            if (!std.unicode.utf8ValidateSlice(seg)) continue;
            try parts.append(allocator, seg);
        }
        return std.fs.path.join(allocator, parts.items);
    }
};
