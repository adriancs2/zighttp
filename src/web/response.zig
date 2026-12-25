//! `HttpResponse`: buffered by default (`Content-Length`), streamable with `flush()` (`chunked`).

const std = @import("std");
const wire = @import("../wire.zig");
const HttpCookie = @import("cookies.zig").HttpCookie;
const utility = @import("utility.zig");

pub const ResponseOptions = struct {
    /// `0` for HTTP/1.0 clients (no chunked encoding), `1` for HTTP/1.1.
    http_minor: u8 = 1,
    /// HEAD request: send headers only.
    head_request: bool = false,
    /// Whether the connection may stay open after this response.
    keep_alive: bool = true,
    /// Value of the `Server` header, or `null` to omit.
    server_header: ?[]const u8 = "zighttp",
};

/// In-memory output buffer for testing handlers without a socket.
pub const MemorySink = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) MemorySink {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemorySink) void {
        self.buf.deinit(self.allocator);
    }

    pub fn contents(self: *const MemorySink) []const u8 {
        return self.buf.items;
    }

    pub fn text(self: *const MemorySink) []const u8 {
        return self.buf.items;
    }

    pub fn writeAll(self: *MemorySink, data: []const u8) !void {
        try self.buf.appendSlice(self.allocator, data);
    }
};

/// Pluggable output target for `HttpResponse` (either in-memory or a socket callback).
pub const OutputSink = union(enum) {
    memory: *MemorySink,
    callback: struct {
        ctx: *anyopaque,
        writeFn: *const fn (ctx: *anyopaque, data: []const u8) anyerror!void,
    },

    pub fn writeAll(self: OutputSink, data: []const u8) !void {
        switch (self) {
            .memory => |m| try m.writeAll(data),
            .callback => |cb| try cb.writeFn(cb.ctx, data),
        }
    }
};

pub const HttpResponse = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    status_code: u16 = 200,
    status_description: ?[]const u8 = null,
    content_type: []const u8 = "text/html; charset=utf-8",
    content_type_owned: bool = false,
    cache_control: ?[]const u8 = null,
    cache_control_owned: bool = false,

    headers: wire.HttpHeaders = .empty,
    cookies: std.ArrayList(HttpCookie) = .empty,
    buffer: std.ArrayList(u8) = .empty,
    sink: OutputSink,
    opts: ResponseOptions,

    headers_written: bool = false,
    chunked: bool = false,
    ended: bool = false,
    completed: bool = false,
    keep_alive_flag: bool = true,
    io_failed: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, sink: OutputSink, opts: ResponseOptions) HttpResponse {
        return .{
            .allocator = allocator,
            .io = io,
            .sink = sink,
            .opts = opts,
            .keep_alive_flag = opts.keep_alive,
        };
    }

    pub fn deinit(self: *HttpResponse) void {
        if (self.content_type_owned) self.allocator.free(self.content_type);
        if (self.cache_control_owned) {
            if (self.cache_control) |cc| self.allocator.free(cc);
        }
        self.headers.deinit(self.allocator);
        for (self.cookies.items) |*c| c.deinitOwned(self.allocator);
        self.cookies.deinit(self.allocator);
        self.buffer.deinit(self.allocator);
    }

    pub fn setContentType(self: *HttpResponse, ct: []const u8) !void {
        if (self.headers_written) return;
        const dup = try self.allocator.dupe(u8, ct);
        if (self.content_type_owned) self.allocator.free(self.content_type);
        self.content_type = dup;
        self.content_type_owned = true;
    }

    pub fn setCacheControl(self: *HttpResponse, cc: []const u8) !void {
        if (self.headers_written) return;
        const dup = try self.allocator.dupe(u8, cc);
        if (self.cache_control_owned) {
            if (self.cache_control) |old| self.allocator.free(old);
        }
        self.cache_control = dup;
        self.cache_control_owned = true;
    }

    // ---- body ----

    pub fn write(self: *HttpResponse, s: []const u8) !void {
        try self.writeBytes(s);
    }

    pub fn writeBytes(self: *HttpResponse, b: []const u8) !void {
        if (!self.ended and !self.completed) {
            try self.buffer.appendSlice(self.allocator, b);
        }
    }

    pub fn clear(self: *HttpResponse) void {
        self.buffer.clearRetainingCapacity();
    }

    pub fn bufferedLen(self: *const HttpResponse) usize {
        return self.buffer.items.len;
    }

    /// Stops accepting further body content. Does not unwind the handler; return right after.
    pub fn end(self: *HttpResponse) void {
        self.ended = true;
    }

    pub fn isEnded(self: *const HttpResponse) bool {
        return self.ended;
    }

    // ---- headers and cookies ----

    /// Sets a header, replacing earlier values. `Content-Type` is the same as `setContentType`.
    pub fn setHeader(self: *HttpResponse, name: []const u8, value: []const u8) !void {
        if (self.headers_written) return;
        if (std.ascii.eqlIgnoreCase(name, "content-type")) return self.setContentType(value);
        try self.headers.set(self.allocator, name, value);
    }

    /// Adds a header, keeping earlier values. `Content-Type` is the same as `setContentType`.
    pub fn appendHeader(self: *HttpResponse, name: []const u8, value: []const u8) !void {
        if (self.headers_written) return;
        if (std.ascii.eqlIgnoreCase(name, "content-type")) return self.setContentType(value);
        try self.headers.add(self.allocator, name, value);
    }

    pub fn removeHeader(self: *HttpResponse, name: []const u8) void {
        if (!self.headers_written) {
            self.headers.remove(self.allocator, name);
        }
    }

    pub fn clearHeaders(self: *HttpResponse) void {
        if (!self.headers_written) {
            self.headers.clear(self.allocator);
            for (self.cookies.items) |*c| c.deinitOwned(self.allocator);
            self.cookies.clearRetainingCapacity();
        }
    }

    /// Adds a cookie, replacing any existing one with the same name and path. Invalid names are dropped.
    pub fn setCookie(self: *HttpResponse, cookie: HttpCookie) !void {
        if (self.headers_written or !cookie.isValid()) return;
        var i: usize = 0;
        while (i < self.cookies.items.len) {
            const c = &self.cookies.items[i];
            const same_name = std.mem.eql(u8, c.name, cookie.name);
            const same_path = optEql(c.path, cookie.path);
            if (same_name and same_path) {
                var removed = self.cookies.orderedRemove(i);
                removed.deinitOwned(self.allocator);
            } else {
                i += 1;
            }
        }
        const owned = try cookie.clone(self.allocator);
        try self.cookies.append(self.allocator, owned);
    }

    // ---- redirects ----

    pub fn redirect(self: *HttpResponse, url: []const u8) !void {
        try self.redirectWith(302, url);
    }

    pub fn redirectPermanent(self: *HttpResponse, url: []const u8) !void {
        try self.redirectWith(301, url);
    }

    fn redirectWith(self: *HttpResponse, status: u16, url: []const u8) !void {
        if (self.headers_written) return;
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.allocator);
        for (url) |b| {
            if (b != '\r' and b != '\n' and b != 0) {
                try clean.append(self.allocator, b);
            }
        }
        self.status_code = status;
        self.buffer.clearRetainingCapacity();
        try self.setHeader("Location", clean.items);
        try self.setContentType("text/html; charset=utf-8");
        const href = try utility.htmlAttributeEncode(self.allocator, clean.items);
        defer self.allocator.free(href);
        try self.write("<html><body>Object moved to <a href=\"");
        try self.write(href);
        try self.write("\">here</a>.</body></html>");
        self.end();
    }

    // ---- state ----

    pub fn headersWritten(self: *const HttpResponse) bool {
        return self.headers_written;
    }

    pub fn isCompleted(self: *const HttpResponse) bool {
        return self.completed;
    }

    pub fn keepAlive(self: *const HttpResponse) bool {
        return self.keep_alive_flag and !self.io_failed;
    }

    pub fn closeConnection(self: *HttpResponse) void {
        if (!self.headers_written) {
            self.keep_alive_flag = false;
        }
    }

    pub fn isClientDisconnected(self: *const HttpResponse) bool {
        return self.io_failed;
    }

    // ---- sending ----

    /// Sends buffered bytes immediately; first call sends headers and switches to chunked (HTTP/1.1)
    /// or close-delimited (HTTP/1.0).
    pub fn flush(self: *HttpResponse) !void {
        if (self.completed) return;
        if (!self.headers_written) {
            self.chunked = self.opts.http_minor >= 1 and self.bodyAllowed();
            if (!self.chunked) {
                self.keep_alive_flag = false;
            }
            try self.sendHead(null);
        }
        if (self.buffer.items.len > 0) {
            try self.sendBody(self.buffer.items);
            self.buffer.clearRetainingCapacity();
        }
    }

    /// Sends a whole file (`Content-Length` framing) and completes the response.
    /// Folders and paths that are not valid UTF-8 give `error.FileNotFound`.
    pub fn transmitFile(self: *HttpResponse, path: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(path)) return error.FileNotFound;
        const file = if (std.fs.path.isAbsolute(path))
            try std.Io.Dir.openFileAbsolute(self.io, path, .{})
        else
            try std.Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        const st = try file.stat(self.io);
        if (st.kind != .file) return error.FileNotFound;
        try self.transmitOpenFileRange(file, 0, st.size);
    }

    /// Sends `length` bytes of `path` starting at `offset` and completes the response.
    pub fn transmitFileRange(self: *HttpResponse, path: []const u8, offset: u64, length: u64) !void {
        if (!std.unicode.utf8ValidateSlice(path)) return error.FileNotFound;
        const file = if (std.fs.path.isAbsolute(path))
            try std.Io.Dir.openFileAbsolute(self.io, path, .{})
        else
            try std.Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        try self.transmitOpenFileRange(file, offset, length);
    }

    fn transmitOpenFileRange(self: *HttpResponse, file: std.Io.File, offset: u64, length: u64) !void {
        if (self.completed or self.ended) return;
        var chunk_buf: [64 * 1024]u8 = undefined;

        if (!self.headers_written) {
            const pre_len: u64 = self.buffer.items.len;
            try self.sendHead(pre_len + length);
            const send_body = !self.opts.head_request and self.bodyAllowed();
            if (send_body) {
                // The connection can only be reused once every announced byte was sent (the file may
                // be shorter than expected, or reading it may fail).
                const keep_alive = self.keep_alive_flag;
                self.keep_alive_flag = false;
                if (self.buffer.items.len > 0) {
                    try self.rawWrite(self.buffer.items);
                }
                var pos = offset;
                var rem = length;
                while (rem > 0) {
                    const want: usize = @intCast(@min(rem, chunk_buf.len));
                    const n = try file.readPositionalAll(self.io, chunk_buf[0..want], pos);
                    if (n == 0) break;
                    try self.rawWrite(chunk_buf[0..n]);
                    pos += n;
                    rem -= n;
                }
                self.keep_alive_flag = keep_alive and rem == 0;
            }
            self.buffer.clearRetainingCapacity();
            self.completed = true;
        } else {
            if (self.buffer.items.len > 0) {
                try self.sendBody(self.buffer.items);
                self.buffer.clearRetainingCapacity();
            }
            var pos = offset;
            var rem = length;
            while (rem > 0) {
                const want: usize = @intCast(@min(rem, chunk_buf.len));
                const n = try file.readPositionalAll(self.io, chunk_buf[0..want], pos);
                if (n == 0) break;
                try self.sendBody(chunk_buf[0..n]);
                pos += n;
                rem -= n;
            }
        }
    }

    /// Finishes the response (headers + body if buffered, or remaining + terminating chunk if streaming).
    pub fn complete(self: *HttpResponse) !void {
        if (self.completed) return;
        self.completed = true;
        const send_body = !self.opts.head_request and self.bodyAllowed();
        if (!self.headers_written) {
            const len: ?u64 = if (self.bodyAllowed()) self.buffer.items.len else null;
            try self.sendHead(len);
            if (send_body and self.buffer.items.len > 0) {
                try self.rawWrite(self.buffer.items);
            }
            self.buffer.clearRetainingCapacity();
        } else {
            if (self.buffer.items.len > 0) {
                try self.sendBody(self.buffer.items);
                self.buffer.clearRetainingCapacity();
            }
            if (self.chunked and send_body) {
                try self.rawWrite("0\r\n\r\n");
            }
        }
    }

    /// Used by the server when a handler returns an error.
    pub fn failWith500(self: *HttpResponse) void {
        if (!self.headers_written) {
            self.status_code = 500;
            self.status_description = null;
            self.clearHeaders();
            self.buffer.clearRetainingCapacity();
            self.setContentType("text/plain; charset=utf-8") catch {};
            self.ended = false;
            self.write("500 Internal Server Error") catch {};
            self.keep_alive_flag = false;
        } else {
            // Partial body already sent: do not send terminating chunk so client sees truncation.
            self.completed = true;
            self.keep_alive_flag = false;
        }
    }

    fn bodyAllowed(self: *const HttpResponse) bool {
        return !wire.forbidsBody(self.status_code);
    }

    fn sendHead(self: *HttpResponse, content_length: ?u64) !void {
        var h: wire.HttpHeaders = .empty;
        defer h.deinit(self.allocator);

        // A header the application set itself wins over the built-in one.
        if (self.opts.server_header) |srv| {
            if (!self.headers.contains("Server")) try h.add(self.allocator, "Server", srv);
        }
        var date_buf: [29]u8 = undefined;
        const now_secs = std.Io.Clock.real.now(self.io).toSeconds();
        try h.add(self.allocator, "Date", wire.formatHttpDate(now_secs, &date_buf));

        if (self.bodyAllowed()) {
            if (self.content_type.len > 0) {
                try h.add(self.allocator, "Content-Type", self.content_type);
            }
            if (self.chunked) {
                try h.add(self.allocator, "Transfer-Encoding", "chunked");
            } else if (content_length) |n| {
                var len_buf: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&len_buf, "{d}", .{n}) catch unreachable;
                try h.add(self.allocator, "Content-Length", s);
            }
        }
        if (self.cache_control) |cc| {
            if (!self.headers.contains("Cache-Control")) try h.add(self.allocator, "Cache-Control", cc);
        }
        for (self.headers.items()) |hdr| {
            const managed = std.ascii.eqlIgnoreCase(hdr.name, "content-length") or
                std.ascii.eqlIgnoreCase(hdr.name, "transfer-encoding") or
                std.ascii.eqlIgnoreCase(hdr.name, "connection") or
                std.ascii.eqlIgnoreCase(hdr.name, "date");
            if (!managed) {
                try h.add(self.allocator, hdr.name, hdr.value);
            }
        }
        for (self.cookies.items) |*c| {
            const val = try c.toHeaderValue(self.allocator);
            defer self.allocator.free(val);
            try h.add(self.allocator, "Set-Cookie", val);
        }
        if (!self.keep_alive_flag) {
            try h.add(self.allocator, "Connection", "close");
        } else if (self.opts.http_minor == 0) {
            try h.add(self.allocator, "Connection", "keep-alive");
        }

        const reason = self.status_description orelse wire.reasonPhrase(self.status_code);
        var head_buf: std.ArrayList(u8) = .empty;
        defer head_buf.deinit(self.allocator);
        try wire.writeHead(self.allocator, &head_buf, self.status_code, reason, &h);
        self.headers_written = true;
        try self.rawWrite(head_buf.items);
    }

    fn sendBody(self: *HttpResponse, data: []const u8) !void {
        if (data.len == 0 or self.opts.head_request or !self.bodyAllowed()) return;
        if (self.chunked) {
            var hdr_buf: [32]u8 = undefined;
            const prefix = std.fmt.bufPrint(&hdr_buf, "{X}\r\n", .{data.len}) catch unreachable;
            try self.rawWrite(prefix);
            try self.rawWrite(data);
            try self.rawWrite("\r\n");
        } else {
            try self.rawWrite(data);
        }
    }

    fn rawWrite(self: *HttpResponse, data: []const u8) !void {
        if (self.io_failed) return error.BrokenPipe;
        if (data.len == 0) return;
        self.sink.writeAll(data) catch |err| {
            self.io_failed = true;
            return err;
        };
    }
};

fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}
