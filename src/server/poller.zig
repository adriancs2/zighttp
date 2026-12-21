//! Cross-platform native TCP/UDP sockets and OS readiness polling
//! (`ws2_32` / `WSAPoll` on Windows; `std.posix` / `poll` on Linux/macOS).

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

pub const SocketHandle = if (is_windows) usize else std.posix.fd_t;
pub const INVALID_SOCKET: SocketHandle = if (is_windows) std.math.maxInt(usize) else -1;

pub const ReadStatus = union(enum) {
    data: usize,
    timeout,
    closed,
};

pub const IpAddr = struct {
    ip4: [4]u8,
    port: u16,

    /// Parses `"127.0.0.1:8080"` or `"0.0.0.0:0"`.
    pub fn parse(s: []const u8) !IpAddr {
        const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return error.InvalidAddress;
        const host = s[0..colon];
        const port = try std.fmt.parseInt(u16, s[colon + 1 ..], 10);

        var octets: [4]u8 = undefined;
        var it = std.mem.splitScalar(u8, host, '.');
        var idx: usize = 0;
        while (it.next()) |part| {
            if (idx >= 4) return error.InvalidAddress;
            octets[idx] = try std.fmt.parseInt(u8, part, 10);
            idx += 1;
        }
        if (idx != 4) return error.InvalidAddress;
        return .{ .ip4 = octets, .port = port };
    }

    pub fn formatBuf(self: IpAddr, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}:{d}", .{
            self.ip4[0], self.ip4[1], self.ip4[2], self.ip4[3], self.port,
        }) catch "";
    }
};

// ---- Windows Winsock2 externs ----
const SockAddrIn = extern struct {
    sin_family: u16,
    sin_port: u16,
    sin_addr: [4]u8,
    sin_zero: [8]u8 = @splat(0),
};

const WinPollFd = extern struct {
    fd: usize,
    events: i16,
    revents: i16,
};

const WsaData = extern struct {
    wVersion: u16,
    wHighVersion: u16,
    iMaxSockets: u16,
    iMaxUdpDg: u16,
    lpVendorInfo: ?[*]u8,
    szDescription: [257]u8,
    szSystemStatus: [129]u8,
};

const WIN_AF_INET: i32 = 2;
const WIN_SOCK_STREAM: i32 = 1;
const WIN_SOCK_DGRAM: i32 = 2;
const WIN_IPPROTO_TCP: i32 = 6;
const WIN_IPPROTO_UDP: i32 = 17;
const WIN_SOL_SOCKET: i32 = 0xffff;
const WIN_SO_REUSEADDR: i32 = 0x0004;
const WIN_SO_SNDTIMEO: i32 = 0x1005;
const WIN_SO_RCVTIMEO: i32 = 0x1006;
const WIN_TCP_NODELAY: i32 = 1;
const WIN_SD_SEND: i32 = 1;
const WIN_FIONBIO: i32 = @bitCast(@as(u32, 0x8004667e));
const WIN_POLLRDNORM: i16 = 0x0100;
const WIN_POLLERR: i16 = 0x0001;
const WIN_POLLHUP: i16 = 0x0002;
const WIN_POLLNVAL: i16 = 0x0004;
const WIN_WSAEINTR: i32 = 10004;
const WIN_WSAEWOULDBLOCK: i32 = 10035;
const WIN_WSAETIMEDOUT: i32 = 10060;

const ws2 = if (is_windows) struct {
    extern "ws2_32" fn WSAStartup(wVersionRequested: u16, lpWSAData: *WsaData) callconv(.winapi) i32;
    extern "ws2_32" fn socket(af: i32, sock_type: i32, protocol: i32) callconv(.winapi) usize;
    extern "ws2_32" fn bind(s: usize, name: *const SockAddrIn, namelen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(s: usize, backlog: i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(s: usize, addr: ?*SockAddrIn, addrlen: ?*i32) callconv(.winapi) usize;
    extern "ws2_32" fn connect(s: usize, name: *const SockAddrIn, namelen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn getsockname(s: usize, name: *SockAddrIn, namelen: *i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn sendto(s: usize, buf: [*]const u8, len: i32, flags: i32, to: *const SockAddrIn, tolen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn shutdown(s: usize, how: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(s: usize, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn ioctlsocket(s: usize, cmd: i32, argp: *u32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAPoll(fds: [*]WinPollFd, nfds: u32, timeout: i32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
} else struct {};

var wsa_initialized = std.atomic.Value(bool).init(false);

pub fn ensureInit() !void {
    if (is_windows) {
        if (!wsa_initialized.load(.acquire)) {
            var data: WsaData = undefined;
            if (ws2.WSAStartup(0x0202, &data) != 0) return error.WsaStartupFailed;
            wsa_initialized.store(true, .release);
        }
    }
}

fn toSockAddr(addr: IpAddr) SockAddrIn {
    return .{
        .sin_family = WIN_AF_INET,
        .sin_port = std.mem.nativeToBig(u16, addr.port),
        .sin_addr = addr.ip4,
    };
}

fn fromSockAddr(sa: SockAddrIn) IpAddr {
    return .{
        .ip4 = sa.sin_addr,
        .port = std.mem.bigToNative(u16, sa.sin_port),
    };
}

pub const TcpListener = struct {
    handle: SocketHandle,
    addr: IpAddr,

    pub fn bind(addr: IpAddr) !TcpListener {
        try ensureInit();
        if (is_windows) {
            const s = ws2.socket(WIN_AF_INET, WIN_SOCK_STREAM, WIN_IPPROTO_TCP);
            if (s == INVALID_SOCKET) return error.SocketCreateFailed;
            errdefer _ = ws2.closesocket(s);

            const one: u32 = 1;
            _ = ws2.setsockopt(s, WIN_SOL_SOCKET, WIN_SO_REUSEADDR, std.mem.asBytes(&one), @sizeOf(u32));

            var sa = toSockAddr(addr);
            if (ws2.bind(s, &sa, @sizeOf(SockAddrIn)) != 0) return error.AddressInUse;
            if (ws2.listen(s, 128) != 0) return error.ListenFailed;

            var bound: SockAddrIn = undefined;
            var bound_len: i32 = @sizeOf(SockAddrIn);
            if (ws2.getsockname(s, &bound, &bound_len) != 0) return error.GetSockNameFailed;
            return .{ .handle = s, .addr = fromSockAddr(bound) };
        } else {
            const s = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
            errdefer std.posix.close(s);
            const one: i32 = 1;
            std.posix.setsockopt(s, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, std.mem.asBytes(&one)) catch {};
            var sa = toSockAddr(addr);
            try std.posix.bind(s, @ptrCast(&sa), @sizeOf(SockAddrIn));
            try std.posix.listen(s, 128);
            var bound: SockAddrIn = undefined;
            var bound_len: std.posix.socklen_t = @sizeOf(SockAddrIn);
            try std.posix.getsockname(s, @ptrCast(&bound), &bound_len);
            return .{ .handle = s, .addr = fromSockAddr(bound) };
        }
    }

    pub fn accept(self: *TcpListener) !TcpStream {
        if (is_windows) {
            var peer_sa: SockAddrIn = undefined;
            var peer_len: i32 = @sizeOf(SockAddrIn);
            const client = ws2.accept(self.handle, &peer_sa, &peer_len);
            if (client == INVALID_SOCKET) return error.AcceptFailed;
            return .{ .handle = client, .peer = fromSockAddr(peer_sa) };
        } else {
            var peer_sa: SockAddrIn = undefined;
            var peer_len: std.posix.socklen_t = @sizeOf(SockAddrIn);
            const client = try std.posix.accept(self.handle, @ptrCast(&peer_sa), &peer_len, 0);
            return .{ .handle = client, .peer = fromSockAddr(peer_sa) };
        }
    }

    pub fn close(self: *TcpListener) void {
        closeSocket(self.handle);
    }
};

pub const TcpStream = struct {
    handle: SocketHandle,
    peer: IpAddr,

    pub fn connect(addr: IpAddr) !TcpStream {
        try ensureInit();
        if (is_windows) {
            const s = ws2.socket(WIN_AF_INET, WIN_SOCK_STREAM, WIN_IPPROTO_TCP);
            if (s == INVALID_SOCKET) return error.SocketCreateFailed;
            errdefer _ = ws2.closesocket(s);
            var sa = toSockAddr(addr);
            if (ws2.connect(s, &sa, @sizeOf(SockAddrIn)) != 0) return error.ConnectionRefused;
            return .{ .handle = s, .peer = addr };
        } else {
            const s = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
            errdefer std.posix.close(s);
            var sa = toSockAddr(addr);
            try std.posix.connect(s, @ptrCast(&sa), @sizeOf(SockAddrIn));
            return .{ .handle = s, .peer = addr };
        }
    }

    pub fn shutdownWrite(self: *TcpStream) void {
        if (is_windows) {
            _ = ws2.shutdown(self.handle, WIN_SD_SEND);
        } else {
            std.posix.shutdown(self.handle, .send) catch {};
        }
    }

    pub fn close(self: *TcpStream) void {
        closeSocket(self.handle);
    }
};

pub const UdpSocket = struct {
    handle: SocketHandle,
    addr: IpAddr,

    pub fn bindLoopback() !UdpSocket {
        try ensureInit();
        const loop = IpAddr{ .ip4 = .{ 127, 0, 0, 1 }, .port = 0 };
        if (is_windows) {
            const s = ws2.socket(WIN_AF_INET, WIN_SOCK_DGRAM, WIN_IPPROTO_UDP);
            if (s == INVALID_SOCKET) return error.SocketCreateFailed;
            errdefer _ = ws2.closesocket(s);
            var sa = toSockAddr(loop);
            if (ws2.bind(s, &sa, @sizeOf(SockAddrIn)) != 0) return error.BindFailed;
            var bound: SockAddrIn = undefined;
            var bound_len: i32 = @sizeOf(SockAddrIn);
            if (ws2.getsockname(s, &bound, &bound_len) != 0) return error.GetSockNameFailed;
            return .{ .handle = s, .addr = fromSockAddr(bound) };
        } else {
            const s = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM, std.posix.IPPROTO.UDP);
            errdefer std.posix.close(s);
            var sa = toSockAddr(loop);
            try std.posix.bind(s, @ptrCast(&sa), @sizeOf(SockAddrIn));
            var bound: SockAddrIn = undefined;
            var bound_len: std.posix.socklen_t = @sizeOf(SockAddrIn);
            try std.posix.getsockname(s, @ptrCast(&bound), &bound_len);
            return .{ .handle = s, .addr = fromSockAddr(bound) };
        }
    }

    pub fn sendTo(self: *const UdpSocket, dest: IpAddr, data: []const u8) void {
        var sa = toSockAddr(dest);
        if (is_windows) {
            _ = ws2.sendto(self.handle, data.ptr, @intCast(data.len), 0, &sa, @sizeOf(SockAddrIn));
        } else {
            _ = std.posix.sendto(self.handle, data, 0, @ptrCast(&sa), @sizeOf(SockAddrIn)) catch {};
        }
    }

    pub fn close(self: *UdpSocket) void {
        closeSocket(self.handle);
    }
};

fn closeSocket(h: SocketHandle) void {
    if (is_windows) {
        _ = ws2.closesocket(h);
    } else {
        std.posix.close(h);
    }
}

pub const PollFd = if (is_windows) struct {
    raw: WinPollFd,

    pub fn readable(h: SocketHandle) PollFd {
        return .{ .raw = .{ .fd = h, .events = WIN_POLLRDNORM, .revents = 0 } };
    }

    pub fn isReady(self: PollFd) bool {
        return (self.raw.revents & (WIN_POLLRDNORM | WIN_POLLERR | WIN_POLLHUP | WIN_POLLNVAL)) != 0;
    }
} else struct {
    raw: std.posix.pollfd,

    pub fn readable(h: SocketHandle) PollFd {
        return .{ .raw = .{ .fd = h, .events = std.posix.POLL.IN, .revents = 0 } };
    }

    pub fn isReady(self: PollFd) bool {
        const mask = std.posix.POLL.IN | std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL;
        return (self.raw.revents & mask) != 0;
    }
};

pub fn wait(io: std.Io, fds: []PollFd, timeout_ms: i32) !usize {
    if (fds.len == 0) {
        const ms: i64 = @max(timeout_ms, 0);
        io.sleep(.fromMilliseconds(ms), .awake) catch {};
        return 0;
    }
    if (is_windows) {
        const ptr: [*]WinPollFd = @ptrCast(fds.ptr);
        const r = ws2.WSAPoll(ptr, @intCast(fds.len), timeout_ms);
        if (r < 0) return error.PollFailed;
        return @intCast(r);
    } else {
        const ptr: [*]std.posix.pollfd = @ptrCast(fds.ptr);
        return try std.posix.poll(ptr[0..fds.len], timeout_ms);
    }
}

pub fn setNoDelay(h: SocketHandle) void {
    if (is_windows) {
        const one: u32 = 1;
        _ = ws2.setsockopt(h, WIN_IPPROTO_TCP, WIN_TCP_NODELAY, std.mem.asBytes(&one), @sizeOf(u32));
    } else {
        const one: i32 = 1;
        std.posix.setsockopt(h, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
    }
}

pub fn setNonBlocking(h: SocketHandle, nonblocking: bool) bool {
    if (is_windows) {
        var mode: u32 = if (nonblocking) 1 else 0;
        return ws2.ioctlsocket(h, WIN_FIONBIO, &mode) == 0;
    } else {
        const flags = std.posix.fcntl(h, std.posix.F.GETFL, 0) catch return false;
        const o_nonblock: usize = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
        const new_flags = if (nonblocking) (flags | o_nonblock) else (flags & ~o_nonblock);
        _ = std.posix.fcntl(h, std.posix.F.SETFL, new_flags) catch return false;
        return true;
    }
}

pub fn setReadTimeoutMs(h: SocketHandle, ms: u32) void {
    if (is_windows) {
        _ = ws2.setsockopt(h, WIN_SOL_SOCKET, WIN_SO_RCVTIMEO, std.mem.asBytes(&ms), @sizeOf(u32));
    } else {
        const tv = std.posix.timeval{
            .sec = @intCast(ms / 1000),
            .usec = @intCast((ms % 1000) * 1000),
        };
        std.posix.setsockopt(h, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    }
}

pub fn setWriteTimeoutMs(h: SocketHandle, ms: u32) void {
    if (is_windows) {
        _ = ws2.setsockopt(h, WIN_SOL_SOCKET, WIN_SO_SNDTIMEO, std.mem.asBytes(&ms), @sizeOf(u32));
    } else {
        const tv = std.posix.timeval{
            .sec = @intCast(ms / 1000),
            .usec = @intCast((ms % 1000) * 1000),
        };
        std.posix.setsockopt(h, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
    }
}

pub fn readNow(h: SocketHandle, buf: []u8) ReadStatus {
    if (!setNonBlocking(h, true)) return .closed;
    defer _ = setNonBlocking(h, false);
    return recvOnce(h, buf);
}

pub fn readBlocking(h: SocketHandle, buf: []u8, timeout_ms: u32) ReadStatus {
    if (timeout_ms == 0) return .timeout;
    setReadTimeoutMs(h, timeout_ms);
    return recvOnce(h, buf);
}

fn recvOnce(h: SocketHandle, buf: []u8) ReadStatus {
    if (is_windows) {
        while (true) {
            const n = ws2.recv(h, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(i32))), 0);
            if (n > 0) return .{ .data = @intCast(n) };
            if (n == 0) return .closed;
            const err = ws2.WSAGetLastError();
            if (err == WIN_WSAEINTR) continue;
            if (err == WIN_WSAEWOULDBLOCK or err == WIN_WSAETIMEDOUT) return .timeout;
            return .closed;
        }
    } else {
        while (true) {
            const n = std.posix.recv(h, buf, 0) catch |e| switch (e) {
                error.WouldBlock => return .timeout,
                else => return .closed,
            };
            if (n == 0) return .closed;
            return .{ .data = n };
        }
    }
}

pub fn writeAll(h: SocketHandle, data: []const u8) !void {
    var pos: usize = 0;
    while (pos < data.len) {
        const chunk = data[pos..];
        if (is_windows) {
            const n = ws2.send(h, chunk.ptr, @intCast(@min(chunk.len, std.math.maxInt(i32))), 0);
            if (n > 0) {
                pos += @intCast(n);
                continue;
            }
            if (n < 0 and ws2.WSAGetLastError() == WIN_WSAEINTR) continue;
            return error.BrokenPipe;
        } else {
            const n = std.posix.send(h, chunk, 0) catch return error.BrokenPipe;
            if (n == 0) return error.BrokenPipe;
            pos += n;
        }
    }
}
