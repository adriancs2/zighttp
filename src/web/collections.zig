//! `NameValueCollection`: ordered, case-insensitive, multi-value string map.

const std = @import("std");

pub const NameValue = struct {
    key: []const u8,
    value: []const u8,
};

pub const NameValueCollection = struct {
    list: std.ArrayList(NameValue) = .empty,

    pub const empty: NameValueCollection = .{};

    pub fn deinit(self: *NameValueCollection, allocator: std.mem.Allocator) void {
        for (self.list.items) |kv| {
            allocator.free(kv.key);
            allocator.free(kv.value);
        }
        self.list.deinit(allocator);
    }

    pub fn len(self: *const NameValueCollection) usize {
        return self.list.items.len;
    }

    pub fn isEmpty(self: *const NameValueCollection) bool {
        return self.list.items.len == 0;
    }

    pub fn items(self: *const NameValueCollection) []const NameValue {
        return self.list.items;
    }

    /// First value for `key` (ASCII case-insensitive), or `null`.
    pub fn get(self: *const NameValueCollection, key: []const u8) ?[]const u8 {
        for (self.list.items) |kv| {
            if (std.ascii.eqlIgnoreCase(kv.key, key)) return kv.value;
        }
        return null;
    }

    /// First value for `key`, or `""` when missing (never fails).
    pub fn getOrEmpty(self: *const NameValueCollection, key: []const u8) []const u8 {
        return self.get(key) orelse "";
    }

    /// Returns all values matching `key` (caller frees the returned slice, not the strings).
    pub fn getValues(self: *const NameValueCollection, allocator: std.mem.Allocator, key: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.list.items) |kv| {
            if (std.ascii.eqlIgnoreCase(kv.key, key)) {
                try out.append(allocator, kv.value);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn contains(self: *const NameValueCollection, key: []const u8) bool {
        return self.get(key) != null;
    }

    pub fn add(self: *NameValueCollection, allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
        const k = try allocator.dupe(u8, key);
        errdefer allocator.free(k);
        const v = try allocator.dupe(u8, value);
        errdefer allocator.free(v);
        try self.list.append(allocator, .{ .key = k, .value = v });
    }

    pub fn set(self: *NameValueCollection, allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
        self.remove(allocator, key);
        try self.add(allocator, key, value);
    }

    pub fn remove(self: *NameValueCollection, allocator: std.mem.Allocator, key: []const u8) void {
        var i: usize = 0;
        while (i < self.list.items.len) {
            if (std.ascii.eqlIgnoreCase(self.list.items[i].key, key)) {
                const removed = self.list.orderedRemove(i);
                allocator.free(removed.key);
                allocator.free(removed.value);
            } else {
                i += 1;
            }
        }
    }
};
