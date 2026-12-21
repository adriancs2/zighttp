//! `HttpContext`: one request, its response, and a per-request scratch map (`items`).

const std = @import("std");
const HttpRequest = @import("request.zig").HttpRequest;
const response_mod = @import("response.zig");
const HttpResponse = response_mod.HttpResponse;
const MemorySink = response_mod.MemorySink;
const ResponseOptions = response_mod.ResponseOptions;
const NameValueCollection = @import("collections.zig").NameValueCollection;

pub const HttpContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    request: HttpRequest,
    response: HttpResponse,
    /// Per-request scratch values shared across functions (e.g. logged-in user id).
    items: NameValueCollection = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, request: HttpRequest, response: HttpResponse) HttpContext {
        return .{
            .allocator = allocator,
            .io = io,
            .request = request,
            .response = response,
        };
    }

    pub fn deinit(self: *HttpContext) void {
        self.request.deinit();
        self.response.deinit();
        self.items.deinit(self.allocator);
    }

    /// Helper for in-memory testing: builds an `HttpContext` + `MemorySink` from raw request bytes.
    pub fn fromRaw(allocator: std.mem.Allocator, io: std.Io, raw: []const u8) !RawTestContext {
        var req = try HttpRequest.parse(allocator, raw);
        errdefer req.deinit();

        const sink = try allocator.create(MemorySink);
        errdefer allocator.destroy(sink);
        sink.* = MemorySink.init(allocator);

        const opts = ResponseOptions{
            .http_minor = req.head.version_minor,
            .head_request = req.isHead(),
            .keep_alive = req.keepAlive(),
        };
        const resp = HttpResponse.init(allocator, io, .{ .memory = sink }, opts);
        return .{
            .allocator = allocator,
            .ctx = HttpContext.init(allocator, io, req, resp),
            .sink = sink,
        };
    }
};

pub const RawTestContext = struct {
    allocator: std.mem.Allocator,
    ctx: HttpContext,
    sink: *MemorySink,

    pub fn deinit(self: *RawTestContext) void {
        self.ctx.deinit();
        self.sink.deinit();
        self.allocator.destroy(self.sink);
    }
};
