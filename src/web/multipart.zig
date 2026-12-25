//! `multipart/form-data` parsing (RFC 7578): form fields and file uploads.

const std = @import("std");
const NameValueCollection = @import("collections.zig").NameValueCollection;

pub const PostedFile = struct {
    field_name: []const u8,
    file_name: []const u8,
    content_type: []const u8,
    data: []const u8,

    pub fn contentLength(self: *const PostedFile) usize {
        return self.data.len;
    }

    /// Returns the last path segment of `file_name` with `/`, `\`, `:`, and control chars removed,
    /// or `null` if empty or not valid UTF-8. Caller owns the returned slice.
    pub fn safeFileName(self: *const PostedFile, allocator: std.mem.Allocator) !?[]u8 {
        var last = self.file_name;
        if (std.mem.lastIndexOfAny(u8, last, "/\\")) |idx| {
            last = last[idx + 1 ..];
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (last) |b| {
            if (b != ':' and b >= 0x20 and b != 0x7F) {
                try out.append(allocator, b);
            }
        }
        const trimmed = std.mem.trim(u8, std.mem.trim(u8, out.items, " \t"), ".");
        // A name that is not valid UTF-8 cannot be opened on Windows (std panics).
        if (trimmed.len == 0 or !std.unicode.utf8ValidateSlice(trimmed)) {
            out.deinit(allocator);
            return null;
        }
        const result = try allocator.dupe(u8, trimmed);
        out.deinit(allocator);
        return result;
    }

    /// Writes the uploaded file content to `path` (relative to cwd or absolute).
    pub fn saveAs(self: *const PostedFile, io: std.Io, path: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(path)) return error.BadPathName;
        if (std.fs.path.isAbsolute(path)) {
            var f = try std.Io.Dir.createFileAbsolute(io, path, .{});
            defer f.close(io);
            try f.writeStreamingAll(io, self.data);
        } else {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = self.data });
        }
    }

    pub fn deinit(self: *PostedFile, allocator: std.mem.Allocator) void {
        allocator.free(self.field_name);
        allocator.free(self.file_name);
        allocator.free(self.content_type);
        allocator.free(self.data);
    }
};

pub const FileCollection = struct {
    list: std.ArrayList(PostedFile) = .empty,

    pub const empty: FileCollection = .{};

    pub fn deinit(self: *FileCollection, allocator: std.mem.Allocator) void {
        for (self.list.items) |*f| f.deinit(allocator);
        self.list.deinit(allocator);
    }

    pub fn len(self: *const FileCollection) usize {
        return self.list.items.len;
    }

    pub fn isEmpty(self: *const FileCollection) bool {
        return self.list.items.len == 0;
    }

    pub fn items(self: *const FileCollection) []const PostedFile {
        return self.list.items;
    }

    pub fn get(self: *const FileCollection, field_name: []const u8) ?*const PostedFile {
        for (self.list.items) |*f| {
            if (std.ascii.eqlIgnoreCase(f.field_name, field_name)) return f;
        }
        return null;
    }

    pub fn getAll(self: *const FileCollection, allocator: std.mem.Allocator, field_name: []const u8) ![]const *const PostedFile {
        var out: std.ArrayList(*const PostedFile) = .empty;
        errdefer out.deinit(allocator);
        for (self.list.items) |*f| {
            if (std.ascii.eqlIgnoreCase(f.field_name, field_name)) {
                try out.append(allocator, f);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn append(self: *FileCollection, allocator: std.mem.Allocator, file: PostedFile) !void {
        try self.list.append(allocator, file);
    }
};

/// Extracts the `boundary` parameter from a `multipart/form-data` Content-Type header.
pub fn boundaryFromContentType(content_type: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, content_type, ';');
    const mime = std.mem.trim(u8, it.next() orelse return null, " \t");
    if (!std.ascii.eqlIgnoreCase(mime, "multipart/form-data")) return null;
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (std.mem.indexOfScalar(u8, part, '=')) |eq| {
            const k = std.mem.trim(u8, part[0..eq], " \t");
            if (std.ascii.eqlIgnoreCase(k, "boundary")) {
                var v = std.mem.trim(u8, part[eq + 1 ..], " \t");
                if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') {
                    v = v[1 .. v.len - 1];
                }
                if (v.len > 0 and v.len <= 200) return v;
            }
        }
    }
    return null;
}

/// Parses a multipart body, adding text fields to `form` and file parts to `files`.
pub fn parse(
    allocator: std.mem.Allocator,
    body: []const u8,
    boundary: []const u8,
    form: *NameValueCollection,
    files: *FileCollection,
) !void {
    const delim = try std.fmt.allocPrint(allocator, "--{s}", .{boundary});
    defer allocator.free(delim);
    const sep = try std.fmt.allocPrint(allocator, "\r\n--{s}", .{boundary});
    defer allocator.free(sep);

    var pos: usize = if (std.mem.startsWith(u8, body, delim))
        delim.len
    else if (std.mem.indexOf(u8, body, sep)) |idx|
        idx + sep.len
    else
        return error.MalformedMultipart;

    while (true) {
        if (pos + 2 <= body.len and body[pos] == '-' and body[pos + 1] == '-') {
            return; // closing delimiter
        }
        while (pos < body.len and (body[pos] == ' ' or body[pos] == '\t')) {
            pos += 1;
        }
        if (pos + 2 > body.len or body[pos] != '\r' or body[pos + 1] != '\n') {
            return error.MalformedMultipart;
        }
        pos += 2;

        const headers_end_rel = std.mem.indexOf(u8, body[pos..], "\r\n\r\n") orelse return error.MalformedMultipart;
        const headers_end = pos + headers_end_rel;
        const header_block = body[pos..headers_end];
        const data_start = headers_end + 4;
        const data_end_rel = std.mem.indexOf(u8, body[data_start..], sep) orelse return error.MalformedMultipart;
        const data_end = data_start + data_end_rel;
        const data = body[data_start..data_end];

        var name: ?[]u8 = null;
        defer if (name) |n| allocator.free(n);
        var file_name: ?[]u8 = null;
        defer if (file_name) |f| allocator.free(f);
        var content_type: []const u8 = "application/octet-stream";

        var lines = std.mem.splitSequence(u8, header_block, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const k = std.mem.trim(u8, line[0..colon], " \t");
            const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(k, "content-disposition")) {
                try parseDispositionParams(allocator, v, &name, &file_name);
            } else if (std.ascii.eqlIgnoreCase(k, "content-type")) {
                content_type = v;
            }
        }

        if (name) |n| {
            if (file_name) |fnm| {
                const fn_dup = try allocator.dupe(u8, n);
                errdefer allocator.free(fn_dup);
                const file_dup = try allocator.dupe(u8, fnm);
                errdefer allocator.free(file_dup);
                const ct_dup = try allocator.dupe(u8, content_type);
                errdefer allocator.free(ct_dup);
                const data_dup = try allocator.dupe(u8, data);
                errdefer allocator.free(data_dup);
                try files.append(allocator, .{
                    .field_name = fn_dup,
                    .file_name = file_dup,
                    .content_type = ct_dup,
                    .data = data_dup,
                });
            } else {
                try form.add(allocator, n, data);
            }
        }

        pos = data_end + sep.len;
        if (pos > body.len) return error.MalformedMultipart;
    }
}

fn parseDispositionParams(
    allocator: std.mem.Allocator,
    v: []const u8,
    name_out: *?[]u8,
    file_name_out: *?[]u8,
) !void {
    var i: usize = 0;
    var first = true;
    while (i <= v.len) {
        // Scan until ';' outside quotes
        const start = i;
        var in_quotes = false;
        var escaped = false;
        while (i < v.len) : (i += 1) {
            const c = v[i];
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\' and in_quotes) {
                escaped = true;
            } else if (c == '"') {
                in_quotes = !in_quotes;
            } else if (c == ';' and !in_quotes) {
                break;
            }
        }
        const segment = std.mem.trim(u8, v[start..i], " \t");
        if (i < v.len and v[i] == ';') i += 1 else i = v.len + 1;

        if (first) {
            first = false;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, segment, '=') orelse continue;
        const pk = std.mem.trim(u8, segment[0..eq], " \t");
        const pv_raw = std.mem.trim(u8, segment[eq + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(pk, "name")) {
            if (name_out.*) |old| allocator.free(old);
            name_out.* = try unquote(allocator, pv_raw);
        } else if (std.ascii.eqlIgnoreCase(pk, "filename")) {
            if (file_name_out.*) |old| allocator.free(old);
            file_name_out.* = try unquote(allocator, pv_raw);
        }
    }
}

fn unquote(allocator: std.mem.Allocator, v: []const u8) ![]u8 {
    if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') {
        const inner = v[1 .. v.len - 1];
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            if (inner[i] == '\\' and i + 1 < inner.len) {
                i += 1;
                try out.append(allocator, inner[i]);
            } else {
                try out.append(allocator, inner[i]);
            }
        }
        return out.toOwnedSlice(allocator);
    }
    return allocator.dupe(u8, v);
}
