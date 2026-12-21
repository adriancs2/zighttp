//! Request `Cookie` header parsing and `Set-Cookie` building (RFC 6265).

const std = @import("std");
const chars = @import("../wire/chars.zig");
const date = @import("../wire/date.zig");
const NameValueCollection = @import("collections.zig").NameValueCollection;

pub const SameSite = enum {
    lax,
    strict,
    none,
};

pub const HttpCookie = struct {
    name: []const u8,
    value: []const u8,
    path: ?[]const u8 = "/",
    domain: ?[]const u8 = null,
    /// Lifetime in seconds. `null` = session cookie; `0` = delete now.
    max_age: ?i64 = null,
    /// Unix epoch seconds for `Expires`.
    expires_epoch: ?i64 = null,
    secure: bool = false,
    http_only: bool = false,
    same_site: ?SameSite = null,

    pub fn init(name: []const u8, value: []const u8) HttpCookie {
        return .{ .name = name, .value = value };
    }

    /// A cookie that instructs the browser to delete `name`.
    pub fn expired(name: []const u8) HttpCookie {
        return .{
            .name = name,
            .value = "",
            .path = "/",
            .max_age = 0,
            .expires_epoch = 0,
        };
    }

    pub fn isValid(self: *const HttpCookie) bool {
        return chars.isToken(self.name);
    }

    pub fn clone(self: *const HttpCookie, allocator: std.mem.Allocator) !HttpCookie {
        const name_dup = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name_dup);
        const value_dup = try allocator.dupe(u8, self.value);
        errdefer allocator.free(value_dup);
        const path_dup: ?[]const u8 = if (self.path) |p| try allocator.dupe(u8, p) else null;
        errdefer if (path_dup) |p| allocator.free(p);
        const domain_dup: ?[]const u8 = if (self.domain) |d| try allocator.dupe(u8, d) else null;
        return .{
            .name = name_dup,
            .value = value_dup,
            .path = path_dup,
            .domain = domain_dup,
            .max_age = self.max_age,
            .expires_epoch = self.expires_epoch,
            .secure = self.secure,
            .http_only = self.http_only,
            .same_site = self.same_site,
        };
    }

    pub fn deinitOwned(self: *HttpCookie, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
        if (self.path) |p| allocator.free(p);
        if (self.domain) |d| allocator.free(d);
    }

    /// Formats the `Set-Cookie` header value. Disallowed value bytes are percent-encoded.
    pub fn toHeaderValue(self: *const HttpCookie, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        try out.appendSlice(allocator, self.name);
        try out.append(allocator, '=');
        try appendEncodedValue(allocator, &out, self.value);

        if (self.path) |p| {
            try out.appendSlice(allocator, "; Path=");
            try appendCleanAttr(allocator, &out, p);
        }
        if (self.domain) |d| {
            try out.appendSlice(allocator, "; Domain=");
            try appendCleanAttr(allocator, &out, d);
        }
        if (self.max_age) |m| {
            var num_buf: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&num_buf, "; Max-Age={d}", .{m}) catch unreachable;
            try out.appendSlice(allocator, s);
        }
        if (self.expires_epoch) |e| {
            var date_buf: [29]u8 = undefined;
            try out.appendSlice(allocator, "; Expires=");
            try out.appendSlice(allocator, date.formatHttpDate(e, &date_buf));
        }
        if (self.secure) try out.appendSlice(allocator, "; Secure");
        if (self.http_only) try out.appendSlice(allocator, "; HttpOnly");
        if (self.same_site) |ss| {
            switch (ss) {
                .lax => try out.appendSlice(allocator, "; SameSite=Lax"),
                .strict => try out.appendSlice(allocator, "; SameSite=Strict"),
                .none => try out.appendSlice(allocator, "; SameSite=None"),
            }
        }
        return out.toOwnedSlice(allocator);
    }
};

fn appendEncodedValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), v: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (v) |b| {
        const ok = b == 0x21 or
            (b >= 0x23 and b <= 0x2B) or
            (b >= 0x2D and b <= 0x3A) or
            (b >= 0x3C and b <= 0x5B) or
            (b >= 0x5D and b <= 0x7E);
        if (ok) {
            try out.append(allocator, b);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex[b >> 4], hex[b & 0x0F] });
        }
    }
}

fn appendCleanAttr(allocator: std.mem.Allocator, out: *std.ArrayList(u8), v: []const u8) !void {
    for (v) |b| {
        if (b != ';' and b != '\r' and b != '\n' and b != 0) {
            try out.append(allocator, b);
        }
    }
}

/// Parses a request `Cookie:` header (`a=1; b="2"`) into `into`.
pub fn parseCookieHeader(allocator: std.mem.Allocator, header: []const u8, into: *NameValueCollection) !void {
    var it = std.mem.splitScalar(u8, header, ';');
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (std.mem.indexOfScalar(u8, part, '=')) |eq| {
            const name = std.mem.trim(u8, part[0..eq], " \t");
            if (name.len == 0) continue;
            var value = std.mem.trim(u8, part[eq + 1 ..], " \t");
            if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
                value = value[1 .. value.len - 1];
            }
            try into.add(allocator, name, value);
        }
    }
}
