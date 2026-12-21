//! Percent-encoding and `application/x-www-form-urlencoded` parsing.

const std = @import("std");
const chars = @import("../wire/chars.zig");
const NameValueCollection = @import("collections.zig").NameValueCollection;

/// Decodes `%XX` escapes and `+` as space (query strings and form bodies).
pub fn urlDecode(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    return decode(allocator, s, true);
}

/// Decodes `%XX` escapes while keeping `+` literal (URL paths).
pub fn urlPathDecode(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    return decode(allocator, s, false);
}

fn decode(allocator: std.mem.Allocator, s: []const u8, plus_is_space: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, s.len);

    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b == '+' and plus_is_space) {
            out.appendAssumeCapacity(' ');
            i += 1;
        } else if (b == '%' and i + 2 < s.len) {
            if (chars.hexValue(s[i + 1])) |hi| {
                if (chars.hexValue(s[i + 2])) |lo| {
                    out.appendAssumeCapacity((hi << 4) | lo);
                    i += 3;
                    continue;
                }
            }
            out.appendAssumeCapacity(b);
            i += 1;
        } else {
            out.appendAssumeCapacity(b);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Percent-encodes everything except unreserved characters (`A-Z a-z 0-9 - _ . ~`).
pub fn urlEncode(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const hex = "0123456789ABCDEF";
    for (s) |b| {
        const unreserved = std.ascii.isAlphanumeric(b) or b == '-' or b == '_' or b == '.' or b == '~';
        if (unreserved) {
            try out.append(allocator, b);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex[b >> 4], hex[b & 0x0F] });
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Parses `a=1&b=hello+world&c` into a `NameValueCollection`.
pub fn parseUrlEncoded(allocator: std.mem.Allocator, s: []const u8) !NameValueCollection {
    var map: NameValueCollection = .empty;
    errdefer map.deinit(allocator);

    var it = std.mem.splitScalar(u8, s, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
            const k = try urlDecode(allocator, pair[0..eq]);
            defer allocator.free(k);
            const v = try urlDecode(allocator, pair[eq + 1 ..]);
            defer allocator.free(v);
            try map.add(allocator, k, v);
        } else {
            const k = try urlDecode(allocator, pair);
            defer allocator.free(k);
            try map.add(allocator, k, "");
        }
    }
    return map;
}
