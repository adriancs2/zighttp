//! Server configuration options.

pub const ServerOptions = struct {
    /// Addresses to listen on, e.g. `&.{ "127.0.0.1:8080" }`. Port `0` picks a free port.
    bindings: []const []const u8 = &.{"127.0.0.1:8080"},
    /// Fixed worker thread count (concurrent active handlers).
    workers: usize = 64,
    /// Park idle connections on one OS-polled thread so they do not hold workers.
    park_idle_connections: bool = true,
    /// Maximum simultaneous open connections (busy + parked + queued). Excess gets `503`.
    max_connections: usize = 10_000,
    /// Largest request head (bytes). Larger -> 431.
    max_head_bytes: usize = 32 * 1024,
    /// Longest request target (bytes). Longer -> 414.
    max_target_bytes: usize = 8 * 1024,
    /// Largest request body (bytes). Larger -> 413.
    max_body_bytes: u64 = 30 * 1024 * 1024,
    /// Idle keep-alive timeout in milliseconds.
    keep_alive_timeout_ms: u64 = 5_000,
    /// Header arrival timeout in milliseconds (slowloris defence -> 408).
    header_timeout_ms: u64 = 10_000,
    /// Per-read body and per-write response timeout in milliseconds.
    io_timeout_ms: u64 = 30_000,
    /// Maximum requests served on one connection before `Connection: close`.
    max_requests_per_connection: usize = 1000,
    /// `Server` response header, or `null` to omit.
    server_header: ?[]const u8 = "zighttp",
    /// Root folder for `HttpRequest.mapPath`.
    content_root: []const u8 = ".",
    /// Optional static file directory served before dynamic handlers.
    static_root: ?[]const u8 = null,
    /// Optional log callback. Without one, handler errors are printed to stderr.
    log: ?*const fn ([]const u8) void = null,
};
