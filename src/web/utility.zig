//! Encoding helpers (`HttpUtility` equivalents).

const std = @import("std");
const url = @import("url_encoding.zig");
const date = @import("../wire/date.zig");

pub const urlDecode = url.urlDecode;
pub const urlPathDecode = url.urlPathDecode;
pub const urlEncode = url.urlEncode;
pub const parseUrlEncoded = url.parseUrlEncoded;
pub const formatHttpDate = date.formatHttpDate;
pub const formatHttpDateAlloc = date.formatHttpDateAlloc;

/// Escapes `& < > " '` for safe insertion into HTML text.
pub fn htmlEncode(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, s.len + 8);
    for (s) |b| {
        switch (b) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&#39;"),
            else => try out.append(allocator, b),
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Escapes a value for use inside a quoted HTML attribute.
pub fn htmlAttributeEncode(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    return htmlEncode(allocator, s);
}
