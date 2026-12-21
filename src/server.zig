//! Tier 3: standalone synchronous HTTP/1.1 server.
//!
//! Architecture:
//!   acceptor -> parking lot (OS poll) -> fixed worker pool (default 64) -> handler
//!                    ^                                        |
//!                    +----------- keep-alive (idle) ----------+

pub const options = @import("server/options.zig");
pub const poller = @import("server/poller.zig");
pub const connection = @import("server/connection.zig");
pub const parking = @import("server/parking.zig");
pub const http_server = @import("server/http_server.zig");
pub const webapp = @import("server/webapp.zig");

pub const ServerOptions = options.ServerOptions;
pub const HttpServer = http_server.HttpServer;
pub const ServerHandle = http_server.ServerHandle;
pub const Handler = http_server.Handler;
pub const AmbientHandler = http_server.AmbientHandler;
pub const WebApp = webapp.WebApp;
pub const defaultLog = webapp.defaultLog;

test {
    @import("std").testing.refAllDecls(@This());
}
