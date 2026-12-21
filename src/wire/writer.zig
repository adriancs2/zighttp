//! Response-head serialisation and status phrase lookup.

const std = @import("std");
const chars = @import("chars.zig");
const HttpHeaders = @import("headers.zig").HttpHeaders;

/// Standard reason phrase for a status code ("" when unknown).
pub fn reasonPhrase(code: u16) []const u8 {
    return switch (code) {
        100 => "Continue",
        101 => "Switching Protocols",
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        204 => "No Content",
        206 => "Partial Content",
        301 => "Moved Permanently",
        302 => "Found",
        303 => "See Other",
        304 => "Not Modified",
        307 => "Temporary Redirect",
        308 => "Permanent Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        411 => "Length Required",
        413 => "Content Too Large",
        414 => "URI Too Long",
        415 => "Unsupported Media Type",
        416 => "Range Not Satisfiable",
        417 => "Expectation Failed",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        505 => "HTTP Version Not Supported",
        else => "",
    };
}

/// 1xx, 204 and 304 responses never carry a body or body framing.
pub fn forbidsBody(status_code: u16) bool {
    return (status_code >= 100 and status_code < 200) or status_code == 204 or status_code == 304;
}

pub fn isValidHeaderName(name: []const u8) bool {
    return chars.isToken(name);
}

/// Rejects CR, LF, NUL, DEL, and all control chars except HTAB.
pub fn isValidHeaderValue(value: []const u8) bool {
    return chars.isSafeFieldValue(value);
}

/// Appends `HTTP/1.1 <status> <reason>\r\n`, validated headers, and the blank line to `out`.
/// Header fields with invalid names or control characters are skipped to prevent response splitting.
pub fn writeHead(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    status: u16,
    reason: []const u8,
    headers: *const HttpHeaders,
) !void {
    const safe_reason = if (isValidHeaderValue(reason)) reason else "";
    var status_buf: [64]u8 = undefined;
    const status_prefix = std.fmt.bufPrint(&status_buf, "HTTP/1.1 {d} ", .{status}) catch unreachable;
    try out.appendSlice(allocator, status_prefix);
    try out.appendSlice(allocator, safe_reason);
    try out.appendSlice(allocator, "\r\n");

    for (headers.items()) |h| {
        if (isValidHeaderName(h.name) and isValidHeaderValue(h.value)) {
            try out.appendSlice(allocator, h.name);
            try out.appendSlice(allocator, ": ");
            try out.appendSlice(allocator, h.value);
            try out.appendSlice(allocator, "\r\n");
        }
    }
    try out.appendSlice(allocator, "\r\n");
}

/// Builds a complete small plain-text response, used for protocol-level errors.
pub fn simpleResponse(
    allocator: std.mem.Allocator,
    status: u16,
    body: []const u8,
    close: bool,
) ![]u8 {
    var h: HttpHeaders = .empty;
    defer h.deinit(allocator);
    try h.add(allocator, "Content-Type", "text/plain; charset=utf-8");
    var len_buf: [32]u8 = undefined;
    const len_str = std.fmt.bufPrint(&len_buf, "{d}", .{body.len}) catch unreachable;
    try h.add(allocator, "Content-Length", len_str);
    if (close) {
        try h.add(allocator, "Connection", "close");
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try writeHead(allocator, &out, status, reasonPhrase(status), &h);
    try out.appendSlice(allocator, body);
    return out.toOwnedSlice(allocator);
}
