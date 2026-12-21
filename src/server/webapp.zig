//! `WebApp`: shortest way to start an ambient-style app (like cshttp's `WebApp.Run`).

const std = @import("std");
const ServerOptions = @import("options.zig").ServerOptions;
const http_server = @import("http_server.zig");
const HttpServer = http_server.HttpServer;
const AmbientHandler = http_server.AmbientHandler;

pub const WebApp = struct {
    /// Listens on `127.0.0.1:<port>` and blocks. If a `wwwroot` folder exists in the current
    /// directory, static files in it are served automatically before the handler runs.
    pub fn run(allocator: std.mem.Allocator, io: std.Io, port: u16, handler: AmbientHandler) !void {
        var addr_buf: [32]u8 = undefined;
        const binding = std.fmt.bufPrint(&addr_buf, "127.0.0.1:{d}", .{port}) catch unreachable;
        var opts = ServerOptions{
            .bindings = &.{binding},
            .log = defaultLog,
        };
        if (std.Io.Dir.cwd().openDir(io, "wwwroot", .{})) |d| {
            var dir = d;
            dir.close(io);
            opts.static_root = "wwwroot";
        } else |_| {}
        try runWith(allocator, io, opts, handler);
    }

    pub fn runWith(allocator: std.mem.Allocator, io: std.Io, options: ServerOptions, handler: AmbientHandler) !void {
        var srv = try HttpServer.bind(allocator, io, options);
        try srv.runAmbient(handler);
    }
};

pub fn defaultLog(msg: []const u8) void {
    std.debug.print("[zighttp] {s}\n", .{msg});
}
