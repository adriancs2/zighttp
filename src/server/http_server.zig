//! `HttpServer` and `ServerHandle`: multi-threaded HTTP/1.1 server with idle-connection parking.

const std = @import("std");
const wire = @import("../wire.zig");
const web = @import("../web.zig");
const poller = @import("poller.zig");
const connection = @import("connection.zig");
const parking_mod = @import("parking.zig");
const ServerOptions = @import("options.zig").ServerOptions;

pub const Handler = connection.Handler;
pub const AmbientHandler = *const fn () anyerror!void;

var global_ambient_handler: ?AmbientHandler = null;

fn ambientTrampoline(ctx: *web.HttpContext) anyerror!void {
    const h = global_ambient_handler orelse return;
    try web.ambient.enter(ctx, h);
}

pub const HttpServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    options: ServerOptions,
    listeners: std.ArrayList(poller.TcpListener),

    pub fn bind(allocator: std.mem.Allocator, io: std.Io, options: ServerOptions) !HttpServer {
        if (options.bindings.len == 0) return error.NoBindingsConfigured;
        var listeners: std.ArrayList(poller.TcpListener) = .empty;
        errdefer {
            for (listeners.items) |*l| l.close();
            listeners.deinit(allocator);
        }
        for (options.bindings) |binding| {
            const addr = try poller.IpAddr.parse(binding);
            const srv = try poller.TcpListener.bind(addr);
            try listeners.append(allocator, srv);
        }
        return .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .listeners = listeners,
        };
    }

    pub fn localAddr(self: *const HttpServer) poller.IpAddr {
        return self.listeners.items[0].addr;
    }

    pub fn start(self: *HttpServer, handler: Handler) !*ServerHandle {
        return self.startInternal(handler);
    }

    pub fn startAmbient(self: *HttpServer, handler: AmbientHandler) !*ServerHandle {
        global_ambient_handler = handler;
        return self.startInternal(ambientTrampoline);
    }

    pub fn run(self: *HttpServer, handler: Handler) !void {
        const h = try self.start(handler);
        h.wait();
    }

    pub fn runAmbient(self: *HttpServer, handler: AmbientHandler) !void {
        const h = try self.startAmbient(handler);
        h.wait();
    }

    fn startInternal(self: *HttpServer, handler: Handler) !*ServerHandle {
        const allocator = self.allocator;
        const io = self.io;
        const workers_n = @max(self.options.workers, 1);

        const shared = try allocator.create(connection.Shared);
        errdefer allocator.destroy(shared);
        shared.* = .{
            .allocator = allocator,
            .io = io,
            .options = self.options,
            .parser = .{
                .max_head_bytes = self.options.max_head_bytes,
                .max_target_bytes = self.options.max_target_bytes,
            },
            .handler = handler,
            .stopping = std.atomic.Value(bool).init(false),
            .live = std.atomic.Value(usize).init(0),
            .use_parking = self.options.park_idle_connections,
        };

        const work_queue = try allocator.create(parking_mod.WorkQueue);
        errdefer allocator.destroy(work_queue);
        work_queue.* = parking_mod.WorkQueue.init(allocator, io);

        var lot: ?*parking_mod.ParkingLot = null;
        if (self.options.park_idle_connections) {
            lot = parking_mod.ParkingLot.start(
                allocator,
                io,
                self.options.header_timeout_ms,
                self.options.keep_alive_timeout_ms,
                &shared.stopping,
                work_queue,
                self.options.log,
            ) catch blk: {
                shared.use_parking = false;
                break :blk null;
            };
        }

        const handle = try allocator.create(ServerHandle);
        handle.* = .{
            .allocator = allocator,
            .io = io,
            .shared = shared,
            .work_queue = work_queue,
            .parking_lot = lot,
            .listeners = self.listeners,
            .addrs = .empty,
            .workers = .empty,
            .acceptors = .empty,
        };
        self.listeners = .empty;

        for (handle.listeners.items) |l| {
            try handle.addrs.append(allocator, l.addr);
        }

        for (0..workers_n) |_| {
            const t = try std.Thread.spawn(.{}, workerLoop, .{handle});
            try handle.workers.append(allocator, t);
        }

        for (0..handle.listeners.items.len) |idx| {
            const t = try std.Thread.spawn(.{}, acceptorLoop, .{ handle, idx });
            try handle.acceptors.append(allocator, t);
        }

        if (self.options.log) |log_fn| {
            const mode = if (shared.use_parking) "idle parking on" else "blocking";
            for (handle.addrs.items) |a| {
                var abuf: [64]u8 = undefined;
                var msg_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "listening on http://{s} ({d} workers, {s})", .{ a.formatBuf(&abuf), workers_n, mode }) catch "listening";
                log_fn(msg);
            }
        }

        return handle;
    }
};

fn workerLoop(handle: *ServerHandle) void {
    while (handle.work_queue.pop()) |conn| {
        switch (connection.serve(conn, handle.shared)) {
            .closed => {},
            .park => |parked_conn| {
                if (handle.parking_lot) |lot| {
                    lot.park(parked_conn);
                } else {
                    parked_conn.destroy();
                }
            },
        }
    }
}

fn acceptorLoop(handle: *ServerHandle, listener_idx: usize) void {
    const srv = &handle.listeners.items[listener_idx];
    const max_conns = @max(handle.shared.options.max_connections, 1);

    while (!handle.shared.isStopping()) {
        var stream = srv.accept() catch {
            if (handle.shared.isStopping()) break;
            handle.io.sleep(.fromMilliseconds(10), .awake) catch {};
            continue;
        };
        if (handle.shared.isStopping()) {
            stream.close();
            break;
        }
        if (handle.shared.live.load(.seq_cst) >= max_conns) {
            rejectBusy(handle.allocator, &stream);
            stream.close();
            continue;
        }
        const conn = connection.Conn.create(handle.allocator, handle.io, stream, &handle.shared.live) catch {
            stream.close();
            continue;
        };
        if (handle.parking_lot) |lot| {
            lot.park(conn);
        } else {
            _ = handle.work_queue.push(conn);
        }
    }
}

fn rejectBusy(allocator: std.mem.Allocator, stream: *poller.TcpStream) void {
    poller.setWriteTimeoutMs(stream.handle, 500);
    const resp = wire.simpleResponse(allocator, 503, "Server busy", true) catch return;
    defer allocator.free(resp);
    poller.writeAll(stream.handle, resp) catch {};
}

pub const ServerHandle = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    shared: *connection.Shared,
    work_queue: *parking_mod.WorkQueue,
    parking_lot: ?*parking_mod.ParkingLot,
    listeners: std.ArrayList(poller.TcpListener),
    addrs: std.ArrayList(poller.IpAddr),
    workers: std.ArrayList(std.Thread),
    acceptors: std.ArrayList(std.Thread),

    pub fn localAddr(self: *const ServerHandle) poller.IpAddr {
        return self.addrs.items[0];
    }

    pub fn stop(self: *ServerHandle) void {
        self.shared.stopping.store(true, .seq_cst);
        if (self.parking_lot) |lot| lot.wake();

        for (self.addrs.items) |addr| {
            var wake_addr = addr;
            if (wake_addr.ip4[0] == 0 and wake_addr.ip4[1] == 0 and wake_addr.ip4[2] == 0 and wake_addr.ip4[3] == 0) {
                wake_addr.ip4 = .{ 127, 0, 0, 1 };
            }
            if (poller.TcpStream.connect(wake_addr)) |s_val| {
                var s = s_val;
                s.close();
            } else |_| {}
        }

        self.wait();
    }

    pub fn wait(self: *ServerHandle) void {
        for (self.acceptors.items) |t| t.join();
        if (self.parking_lot) |lot| {
            lot.joinAndDestroy();
            self.parking_lot = null;
        }
        self.work_queue.close();
        for (self.workers.items) |t| t.join();

        for (self.listeners.items) |*l| l.close();
        self.listeners.deinit(self.allocator);
        self.addrs.deinit(self.allocator);
        self.workers.deinit(self.allocator);
        self.acceptors.deinit(self.allocator);
        self.work_queue.deinit();
        self.allocator.destroy(self.work_queue);
        self.allocator.destroy(self.shared);
        self.allocator.destroy(self);
    }
};
