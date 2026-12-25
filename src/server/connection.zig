//! One connection's lifecycle: read request -> run handler -> send response -> keep-alive or park.

const std = @import("std");
const wire = @import("../wire.zig");
const web = @import("../web.zig");
const poller = @import("poller.zig");
const ServerOptions = @import("options.zig").ServerOptions;

pub const Handler = *const fn (*web.HttpContext) anyerror!void;

pub const Shared = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    options: ServerOptions,
    parser: wire.ParserOptions,
    handler: Handler,
    stopping: std.atomic.Value(bool),
    live: std.atomic.Value(usize),
    use_parking: bool,

    pub fn isStopping(self: *const Shared) bool {
        return self.stopping.load(.seq_cst);
    }

    pub fn log(self: *const Shared, msg: []const u8) void {
        if (self.options.log) |log_fn| {
            log_fn(msg);
        }
    }
};

pub const Conn = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: poller.TcpStream,
    peer_str: []u8,
    buf: std.ArrayList(u8) = .empty,
    served: usize = 0,
    head_started_ns: ?i64 = null,
    last_active_ns: i64,
    live: *std.atomic.Value(usize),

    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        stream: poller.TcpStream,
        live: *std.atomic.Value(usize),
    ) !*Conn {
        _ = live.fetchAdd(1, .seq_cst);
        errdefer _ = live.fetchSub(1, .seq_cst);

        poller.setNoDelay(stream.handle);
        var pbuf: [64]u8 = undefined;
        const peer_str = try allocator.dupe(u8, stream.peer.formatBuf(&pbuf));
        errdefer allocator.free(peer_str);

        const c = try allocator.create(Conn);
        c.* = .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
            .peer_str = peer_str,
            .last_active_ns = nowNs(io),
            .live = live,
        };
        return c;
    }

    pub fn destroy(self: *Conn) void {
        self.stream.close();
        self.buf.deinit(self.allocator);
        self.allocator.free(self.peer_str);
        _ = self.live.fetchSub(1, .seq_cst);
        self.allocator.destroy(self);
    }

    pub fn deadlineNs(self: *const Conn, header_timeout_ms: u64, keep_alive_timeout_ms: u64) i64 {
        const hdr_ns: i64 = @intCast(header_timeout_ms * std.time.ns_per_ms);
        const ka_ns: i64 = @intCast(keep_alive_timeout_ms * std.time.ns_per_ms);
        if (self.head_started_ns) |t| return t + hdr_ns;
        if (self.served == 0) return self.last_active_ns + hdr_ns;
        return self.last_active_ns + ka_ns;
    }
};

pub const Outcome = union(enum) {
    closed,
    park: *Conn,
};

pub fn nowNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn readIntoBuf(c: *Conn, blocking: bool, timeout_ms: u32) enum { data, timeout, closed } {
    var tmp: [16 * 1024]u8 = undefined;
    const status = if (blocking)
        poller.readBlocking(c.stream.handle, &tmp, timeout_ms)
    else
        poller.readNow(c.stream.handle, &tmp);

    switch (status) {
        .data => |n| {
            c.buf.appendSlice(c.allocator, tmp[0..n]) catch return .closed;
            return .data;
        },
        .timeout => return .timeout,
        .closed => return .closed,
    }
}

pub fn reject(allocator: std.mem.Allocator, io: std.Io, stream: *poller.TcpStream, status: u16, msg: []const u8) void {
    const resp = wire.simpleResponse(allocator, status, msg, true) catch return;
    defer allocator.free(resp);
    poller.writeAll(stream.handle, resp) catch {};
    closeGracefully(io, stream);
}

fn closeGracefully(io: std.Io, stream: *poller.TcpStream) void {
    stream.shutdownWrite();
    var sink: [4096]u8 = undefined;
    const deadline = nowNs(io) + 500 * std.time.ns_per_ms;
    while (nowNs(io) < deadline) {
        switch (poller.readBlocking(stream.handle, &sink, 150)) {
            .data => {},
            .timeout, .closed => break,
        }
    }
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

const SocketSinkCtx = struct {
    handle: poller.SocketHandle,

    fn writeFn(ptr: *anyopaque, data: []const u8) anyerror!void {
        const self: *SocketSinkCtx = @ptrCast(@alignCast(ptr));
        try poller.writeAll(self.handle, data);
    }
};

pub fn serve(c: *Conn, shared: *Shared) Outcome {
    const opts = &shared.options;
    const parking = shared.use_parking;
    const io_timeout_ms: u32 = @intCast(@min(opts.io_timeout_ms, std.math.maxInt(u32)));
    poller.setWriteTimeoutMs(c.stream.handle, io_timeout_ms);

    while (true) {
        // ---- 1. Request head ----
        var head: wire.HttpRequestHead = undefined;
        var consumed: usize = 0;
        while (true) {
            const parsed = wire.parseHead(c.allocator, c.buf.items, shared.parser) catch {
                reject(c.allocator, c.io, &c.stream, 500, "Out of memory");
                c.destroy();
                return .closed;
            };
            switch (parsed) {
                .complete => |ok| {
                    head = ok.head;
                    consumed = ok.consumed;
                    break;
                },
                .err => |e| {
                    reject(c.allocator, c.io, &c.stream, e.status, e.message);
                    c.destroy();
                    return .closed;
                },
                .incomplete => {
                    if (shared.isStopping() and c.buf.items.len == 0) {
                        c.destroy();
                        return .closed;
                    }
                    const now = nowNs(c.io);
                    const deadline = c.deadlineNs(opts.header_timeout_ms, opts.keep_alive_timeout_ms);
                    if (now >= deadline) {
                        if (c.buf.items.len == 0) {
                            if (readIntoBuf(c, false, 0) == .data) {
                                c.head_started_ns = now;
                                continue;
                            }
                        }
                        if (c.buf.items.len > 0) {
                            reject(c.allocator, c.io, &c.stream, 408, "Request timeout");
                        }
                        c.destroy();
                        return .closed;
                    }
                    const wait_ms: u32 = @intCast(@min(@divTrunc(deadline - now, std.time.ns_per_ms) + 1, 1000));
                    const r = if (parking) readIntoBuf(c, false, 0) else readIntoBuf(c, true, wait_ms);
                    switch (r) {
                        .data => {
                            if (c.head_started_ns == null) c.head_started_ns = nowNs(c.io);
                        },
                        .timeout => {
                            if (parking) return .{ .park = c };
                        },
                        .closed => {
                            c.destroy();
                            return .closed;
                        },
                    }
                },
            }
        }
        consumeFront(&c.buf, consumed);

        // ---- 2. Request body ----
        const body: []u8 = switch (head.body_kind) {
            .none => c.allocator.alloc(u8, 0) catch {
                head.deinit(c.allocator);
                c.destroy();
                return .closed;
            },
            .content_length => |n_u64| blk: {
                if (n_u64 > opts.max_body_bytes) {
                    head.deinit(c.allocator);
                    reject(c.allocator, c.io, &c.stream, 413, "Request body too large");
                    c.destroy();
                    return .closed;
                }
                const n: usize = @intCast(n_u64);
                if (head.expect_continue and c.buf.items.len < n) {
                    poller.writeAll(c.stream.handle, "HTTP/1.1 100 Continue\r\n\r\n") catch {};
                }
                while (c.buf.items.len < n) {
                    switch (readIntoBuf(c, true, io_timeout_ms)) {
                        .data => {},
                        .timeout => {
                            head.deinit(c.allocator);
                            reject(c.allocator, c.io, &c.stream, 408, "Request timeout");
                            c.destroy();
                            return .closed;
                        },
                        .closed => {
                            head.deinit(c.allocator);
                            c.destroy();
                            return .closed;
                        },
                    }
                }
                const dup = c.allocator.dupe(u8, c.buf.items[0..n]) catch {
                    head.deinit(c.allocator);
                    c.destroy();
                    return .closed;
                };
                consumeFront(&c.buf, n);
                break :blk dup;
            },
            .chunked => blk: {
                if (head.expect_continue and c.buf.items.len == 0) {
                    poller.writeAll(c.stream.handle, "HTTP/1.1 100 Continue\r\n\r\n") catch {};
                }
                var dec = wire.ChunkedDecoder.init();
                var body_buf: std.ArrayList(u8) = .empty;
                while (true) {
                    const used = dec.feed(c.allocator, c.buf.items, &body_buf) catch |err| {
                        body_buf.deinit(c.allocator);
                        head.deinit(c.allocator);
                        const msg = dec.err_msg orelse if (err == error.OutOfMemory) "Out of memory" else "Malformed chunked body";
                        reject(c.allocator, c.io, &c.stream, 400, msg);
                        c.destroy();
                        return .closed;
                    };
                    consumeFront(&c.buf, used);
                    if (body_buf.items.len > opts.max_body_bytes) {
                        body_buf.deinit(c.allocator);
                        head.deinit(c.allocator);
                        reject(c.allocator, c.io, &c.stream, 413, "Request body too large");
                        c.destroy();
                        return .closed;
                    }
                    if (dec.isDone()) break;
                    switch (readIntoBuf(c, true, io_timeout_ms)) {
                        .data => {},
                        .timeout => {
                            body_buf.deinit(c.allocator);
                            head.deinit(c.allocator);
                            reject(c.allocator, c.io, &c.stream, 408, "Request timeout");
                            c.destroy();
                            return .closed;
                        },
                        .closed => {
                            body_buf.deinit(c.allocator);
                            head.deinit(c.allocator);
                            c.destroy();
                            return .closed;
                        },
                    }
                }
                break :blk body_buf.toOwnedSlice(c.allocator) catch {
                    body_buf.deinit(c.allocator);
                    head.deinit(c.allocator);
                    c.destroy();
                    return .closed;
                };
            },
        };

        // ---- 3. Build HttpContext ----
        const keep_alive = head.keep_alive and
            (c.served + 1 < opts.max_requests_per_connection) and
            !shared.isStopping();
        const resp_opts = web.ResponseOptions{
            .http_minor = head.version_minor,
            .head_request = std.mem.eql(u8, head.method, "HEAD"),
            .keep_alive = keep_alive,
            .server_header = opts.server_header,
        };

        var sink_ctx = SocketSinkCtx{ .handle = c.stream.handle };
        const sink = web.OutputSink{
            .callback = .{
                .ctx = &sink_ctx,
                .writeFn = SocketSinkCtx.writeFn,
            },
        };
        const req = web.HttpRequest.init(c.allocator, head, body, c.peer_str, opts.content_root) catch {
            head.deinit(c.allocator);
            c.allocator.free(body);
            c.destroy();
            return .closed;
        };
        const resp = web.HttpResponse.init(c.allocator, c.io, sink, resp_opts);
        var ctx = web.HttpContext.init(c.allocator, c.io, req, resp);
        defer ctx.deinit();

        // ---- 4. Static files, then handler ----
        const served_static = if (opts.static_root) |root|
            web.static_files.tryServe(&ctx, root)
        else
            false;

        if (!served_static) {
            shared.handler(&ctx) catch |err| {
                var log_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&log_buf, "handler error on {s} {s}: {s}", .{
                    ctx.request.httpMethod(),
                    ctx.request.rawUrl(),
                    @errorName(err),
                }) catch "handler error";
                // Never lose an error silently: use stderr when the application set no log.
                if (shared.options.log == null) std.debug.print("[zighttp] {s}\n", .{msg}) else shared.log(msg);
                ctx.response.failWith500();
            };
        }

        // ---- 5. Finish ----
        ctx.response.complete() catch {};
        c.served += 1;
        c.last_active_ns = nowNs(c.io);
        c.head_started_ns = if (c.buf.items.len == 0) null else c.last_active_ns;

        if (!ctx.response.keepAlive() or shared.isStopping()) {
            if (!ctx.response.isClientDisconnected()) {
                closeGracefully(c.io, &c.stream);
            }
            c.destroy();
            return .closed;
        }
    }
}
