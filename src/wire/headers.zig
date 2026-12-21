//! Ordered, case-insensitive HTTP header list.
//! Duplicates are preserved in order, which matters for Set-Cookie and smuggling detection.

const std = @import("std");

pub const HttpHeader = struct {
    name: []const u8,
    value: []const u8,
};

pub const HttpHeaders = struct {
    list: std.ArrayList(HttpHeader) = .empty,

    pub const empty: HttpHeaders = .{};

    pub fn deinit(self: *HttpHeaders, allocator: std.mem.Allocator) void {
        for (self.list.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        self.list.deinit(allocator);
    }

    pub fn len(self: *const HttpHeaders) usize {
        return self.list.items.len;
    }

    pub fn isEmpty(self: *const HttpHeaders) bool {
        return self.list.items.len == 0;
    }

    pub fn items(self: *const HttpHeaders) []const HttpHeader {
        return self.list.items;
    }

    /// First value for `name` (ASCII case-insensitive), or `null`.
    pub fn get(self: *const HttpHeaders, name: []const u8) ?[]const u8 {
        for (self.list.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn contains(self: *const HttpHeaders, name: []const u8) bool {
        return self.get(name) != null;
    }

    pub fn countOf(self: *const HttpHeaders, name: []const u8) usize {
        var n: usize = 0;
        for (self.list.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) n += 1;
        }
        return n;
    }

    /// Appends a field (duplicating `name` and `value`), preserving any existing fields with the same name.
    pub fn add(self: *HttpHeaders, allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        const name_dup = try allocator.dupe(u8, name);
        errdefer allocator.free(name_dup);
        const value_dup = try allocator.dupe(u8, value);
        errdefer allocator.free(value_dup);
        try self.list.append(allocator, .{ .name = name_dup, .value = value_dup });
    }

    /// Replaces every field named `name` with a single one.
    pub fn set(self: *HttpHeaders, allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        self.remove(allocator, name);
        try self.add(allocator, name, value);
    }

    /// Removes every field named `name` (ASCII case-insensitive).
    pub fn remove(self: *HttpHeaders, allocator: std.mem.Allocator, name: []const u8) void {
        var i: usize = 0;
        while (i < self.list.items.len) {
            if (std.ascii.eqlIgnoreCase(self.list.items[i].name, name)) {
                const removed = self.list.orderedRemove(i);
                allocator.free(removed.name);
                allocator.free(removed.value);
            } else {
                i += 1;
            }
        }
    }

    pub fn clear(self: *HttpHeaders, allocator: std.mem.Allocator) void {
        for (self.list.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        self.list.clearRetainingCapacity();
    }
};
