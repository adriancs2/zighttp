//! The parking lot: one thread watching all idle / slow-header sockets via OS `WSAPoll` / `poll`.

const std = @import("std");
const wire = @import("../wire.zig");
const poller = @import("poller.zig");
const connection = @import("connection.zig");
const Conn = connection.Conn;

pub const WorkQueue = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    items: std.ArrayList(*Conn) = .empty,
    head: usize = 0,
    closed: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) WorkQueue {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *WorkQueue) void {
        self.mutex.lockUncancelable(self.io);
        for (self.items.items[self.head..]) |c| c.destroy();
        self.items.deinit(self.allocator);
        self.mutex.unlock(self.io);
    }

    pub fn push(self: *WorkQueue, conn: *Conn) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) {
            conn.destroy();
            return false;
        }
        self.items.append(self.allocator, conn) catch {
            conn.destroy();
            return false;
        };
        self.cond.signal(self.io);
        return true;
    }

    pub fn pop(self: *WorkQueue) ?*Conn {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.head >= self.items.items.len) {
            if (self.closed) return null;
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
        const c = self.items.items[self.head];
        self.head += 1;
        if (self.head == self.items.items.len) {
            self.items.clearRetainingCapacity();
            self.head = 0;
        }
        return c;
    }

    pub fn close(self: *WorkQueue) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }
};

pub const ParkingLot = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    header_timeout_ms: u64,
    keep_alive_timeout_ms: u64,
    stopping: *std.atomic.Value(bool),
    work_queue: *WorkQueue,
    log_fn: ?*const fn ([]const u8) void,

    inbox_mutex: std.Io.Mutex = .init,
    inbox: std.ArrayList(*Conn) = .empty,

    wake_rx: poller.UdpSocket,
    wake_tx: poller.UdpSocket,
    thread: ?std.Thread = null,

    pub fn start(
        allocator: std.mem.Allocator,
        io: std.Io,
        header_timeout_ms: u64,
        keep_alive_timeout_ms: u64,
        stopping: *std.atomic.Value(bool),
        work_queue: *WorkQueue,
        log_fn: ?*const fn ([]const u8) void,
    ) !*ParkingLot {
        var wake_rx = try poller.UdpSocket.bindLoopback();
        errdefer wake_rx.close();
        _ = poller.setNonBlocking(wake_rx.handle, true);

        var wake_tx = try poller.UdpSocket.bindLoopback();
        errdefer wake_tx.close();

        const lot = try allocator.create(ParkingLot);
        errdefer allocator.destroy(lot);
        lot.* = .{
            .allocator = allocator,
            .io = io,
            .header_timeout_ms = header_timeout_ms,
            .keep_alive_timeout_ms = keep_alive_timeout_ms,
            .stopping = stopping,
            .work_queue = work_queue,
            .log_fn = log_fn,
            .wake_rx = wake_rx,
            .wake_tx = wake_tx,
        };
        lot.thread = try std.Thread.spawn(.{}, run, .{lot});
        return lot;
    }

    pub fn park(self: *ParkingLot, conn: *Conn) void {
        self.inbox_mutex.lockUncancelable(self.io);
        const ok = blk: {
            if (self.stopping.load(.seq_cst)) break :blk false;
            self.inbox.append(self.allocator, conn) catch break :blk false;
            break :blk true;
        };
        self.inbox_mutex.unlock(self.io);
        if (ok) {
            self.wake();
        } else {
            conn.destroy();
        }
    }

    pub fn wake(self: *ParkingLot) void {
        self.wake_tx.sendTo(self.wake_rx.addr, &.{1});
    }

    pub fn joinAndDestroy(self: *ParkingLot) void {
        self.wake();
        if (self.thread) |t| t.join();
        self.inbox_mutex.lockUncancelable(self.io);
        for (self.inbox.items) |c| c.destroy();
        self.inbox.deinit(self.allocator);
        self.inbox_mutex.unlock(self.io);
        self.wake_rx.close();
        self.wake_tx.close();
        self.allocator.destroy(self);
    }

    fn run(self: *ParkingLot) void {
        var parked: std.ArrayList(*Conn) = .empty;
        defer {
            for (parked.items) |c| c.destroy();
            parked.deinit(self.allocator);
        }
        var fds: std.ArrayList(poller.PollFd) = .empty;
        defer fds.deinit(self.allocator);
        var drain: [64]u8 = undefined;

        while (true) {
            self.inbox_mutex.lockUncancelable(self.io);
            for (self.inbox.items) |c| {
                parked.append(self.allocator, c) catch c.destroy();
            }
            self.inbox.clearRetainingCapacity();
            self.inbox_mutex.unlock(self.io);

            if (self.stopping.load(.seq_cst)) return;

            const now = connection.nowNs(self.io);
            var idx: usize = 0;
            while (idx < parked.items.len) {
                const c = parked.items[idx];
                if (now >= c.deadlineNs(self.header_timeout_ms, self.keep_alive_timeout_ms)) {
                    if (c.buf.items.len > 0) {
                        _ = poller.setNonBlocking(c.stream.handle, true);
                        if (wire.simpleResponse(self.allocator, 408, "Request timeout", true)) |resp| {
                            defer self.allocator.free(resp);
                            poller.writeAll(c.stream.handle, resp) catch {};
                        } else |_| {}
                    }
                    c.destroy();
                    _ = parked.swapRemove(idx);
                } else {
                    idx += 1;
                }
            }

            fds.clearRetainingCapacity();
            fds.append(self.allocator, poller.PollFd.readable(self.wake_rx.handle)) catch continue;
            var min_rem_ms: i32 = 1000;
            for (parked.items) |c| {
                fds.append(self.allocator, poller.PollFd.readable(c.stream.handle)) catch break;
                const rem_ns = c.deadlineNs(self.header_timeout_ms, self.keep_alive_timeout_ms) - now;
                const rem_ms: i32 = if (rem_ns <= 0) 1 else @intCast(@min(@divTrunc(rem_ns, std.time.ns_per_ms) + 1, 1000));
                if (rem_ms < min_rem_ms) min_rem_ms = rem_ms;
            }

            _ = poller.wait(self.io, fds.items, min_rem_ms) catch {
                if (self.log_fn) |log_fn| log_fn("parking poll error");
                self.io.sleep(.fromMilliseconds(10), .awake) catch {};
                continue;
            };

            if (fds.items[0].isReady()) {
                while (poller.readNow(self.wake_rx.handle, &drain) == .data) {}
            }

            var j: usize = fds.items.len;
            while (j > 1) {
                j -= 1;
                if (fds.items[j].isReady()) {
                    const c = parked.swapRemove(j - 1);
                    if (!self.work_queue.push(c)) return;
                }
            }
        }
    }
};
