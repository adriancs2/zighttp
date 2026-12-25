//! Static file serving: content types, ETag / Last-Modified / 304, byte ranges (206 / 416), path-traversal guard.

const std = @import("std");
const wire = @import("../wire.zig");
const HttpContext = @import("context.zig").HttpContext;
const url_encoding = @import("url_encoding.zig");

/// Serves the request path from `root` if it names an existing regular file.
/// Returns `true` when a response was produced. Only GET and HEAD are considered.
///
/// Files and folders whose name starts with `.` (`.env`, `.git`) are not served, except `.well-known`.
/// The Windows "hidden" attribute is not checked.
pub fn tryServe(ctx: *HttpContext, root: []const u8) bool {
    if (!(ctx.request.isGet() or ctx.request.isHead())) return false;
    const joined = (safeJoin(ctx.allocator, root, ctx.request.rawPath()) catch return false) orelse return false;
    defer ctx.allocator.free(joined);
    if (isHidden(joined[root.len..])) return false;

    const file = (if (std.fs.path.isAbsolute(joined))
        std.Io.Dir.openFileAbsolute(ctx.io, joined, .{})
    else
        std.Io.Dir.cwd().openFile(ctx.io, joined, .{})) catch return false;
    defer file.close(ctx.io);

    const st = file.stat(ctx.io) catch return false;
    if (st.kind != .file) return false;

    serveFileWithStat(ctx, joined, st) catch {
        if (!ctx.response.headersWritten()) {
            ctx.response.status_code = 500;
            ctx.response.clear();
            ctx.response.write("500 Internal Server Error") catch {};
        }
    };
    return true;
}

fn isHidden(rel: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |seg| {
        if (seg[0] == '.' and !std.mem.eql(u8, seg, ".well-known")) return true;
    }
    return false;
}

/// Joins a URL path onto `root`, refusing anything that could escape (`..`, drive letters, backslashes, NUL,
/// and names ending with a dot or space, which Windows silently strips).
pub fn safeJoin(allocator: std.mem.Allocator, root: []const u8, url_path: []const u8) !?[]u8 {
    const decoded = try url_encoding.urlPathDecode(allocator, url_path);
    defer allocator.free(decoded);

    // On Windows, std panics when it is asked to open a path that is not valid UTF-8.
    if (!std.unicode.utf8ValidateSlice(decoded)) return null;
    for (decoded) |b| {
        if (b == 0 or b == '\\' or b == ':') return null;
    }
    var rel = decoded;
    while (rel.len > 0 and rel[0] == '/') rel = rel[1..];
    if (rel.len == 0) return null;

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    try parts.append(allocator, root);

    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or seg[seg.len - 1] == '.' or seg[seg.len - 1] == ' ') {
            return null;
        }
        try parts.append(allocator, seg);
    }
    return try std.fs.path.join(allocator, parts.items);
}

/// Sends `file_path` with ETag, Last-Modified, 304, and single byte range support.
pub fn serveFile(ctx: *HttpContext, file_path: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(file_path)) return error.FileNotFound;
    const file = if (std.fs.path.isAbsolute(file_path))
        try std.Io.Dir.openFileAbsolute(ctx.io, file_path, .{})
    else
        try std.Io.Dir.cwd().openFile(ctx.io, file_path, .{});
    defer file.close(ctx.io);
    const st = try file.stat(ctx.io);
    try serveFileWithStat(ctx, file_path, st);
}

fn serveFileWithStat(ctx: *HttpContext, file_path: []const u8, st: std.Io.File.Stat) !void {
    const len = st.size;
    const mtime_secs: i64 = st.mtime.toSeconds();
    const mtime_u64: u64 = if (mtime_secs < 0) 0 else @intCast(mtime_secs);

    var etag_buf: [64]u8 = undefined;
    const etag = std.fmt.bufPrint(&etag_buf, "\"{x}-{x}\"", .{ len, mtime_u64 }) catch unreachable;

    var lm_buf: [29]u8 = undefined;
    const last_modified = wire.formatHttpDate(mtime_secs, &lm_buf);

    const if_none_match = ctx.request.header("if-none-match");
    const if_modified_since = ctx.request.header("if-modified-since");
    // If-Range with an outdated validator: the client's part belongs to another version, send everything.
    const range_hdr = if (ifRangeMatches(ctx.request.header("if-range"), etag, last_modified)) ctx.request.header("range") else null;

    try ctx.response.setContentType(contentTypeFor(file_path));
    try ctx.response.setHeader("ETag", etag);
    try ctx.response.setHeader("Last-Modified", last_modified);
    try ctx.response.setHeader("Accept-Ranges", "bytes");
    if (ctx.response.cache_control == null) {
        try ctx.response.setCacheControl("no-cache");
    }

    var not_modified = false;
    if (if_none_match) |inm| {
        var it = std.mem.splitScalar(u8, inm, ',');
        while (it.next()) |raw_t| {
            const t = std.mem.trim(u8, raw_t, " \t");
            if (std.mem.eql(u8, t, "*") or std.mem.eql(u8, t, etag)) {
                not_modified = true;
                break;
            }
            if (std.mem.startsWith(u8, t, "W/") and std.mem.eql(u8, t[2..], etag)) {
                not_modified = true;
                break;
            }
        }
    } else if (if_modified_since) |ims| {
        if (std.mem.eql(u8, std.mem.trim(u8, ims, " \t"), last_modified)) {
            not_modified = true;
        }
    }

    if (not_modified) {
        ctx.response.status_code = 304;
        ctx.response.end();
        return;
    }

    if (range_hdr) |r| {
        switch (parseRange(r, len)) {
            .range => |rng| {
                ctx.response.status_code = 206;
                var cr_buf: [96]u8 = undefined;
                const cr = std.fmt.bufPrint(&cr_buf, "bytes {d}-{d}/{d}", .{ rng.start, rng.end, len }) catch unreachable;
                try ctx.response.setHeader("Content-Range", cr);
                try ctx.response.transmitFileRange(file_path, rng.start, rng.end - rng.start + 1);
                return;
            },
            .unsatisfiable => {
                ctx.response.status_code = 416;
                var cr_buf: [64]u8 = undefined;
                const cr = std.fmt.bufPrint(&cr_buf, "bytes */{d}", .{len}) catch unreachable;
                try ctx.response.setHeader("Content-Range", cr);
                ctx.response.end();
                return;
            },
            .ignored => {},
        }
    }

    try ctx.response.transmitFile(file_path);
}

fn ifRangeMatches(if_range: ?[]const u8, etag: []const u8, last_modified: []const u8) bool {
    const value = std.mem.trim(u8, if_range orelse return true, " \t");
    return std.mem.eql(u8, value, etag) or std.mem.eql(u8, value, last_modified);
}

const RangeResult = union(enum) {
    ignored,
    unsatisfiable,
    range: struct { start: u64, end: u64 },
};

fn parseRange(header: []const u8, len: u64) RangeResult {
    const trimmed = std.mem.trim(u8, header, " \t");
    if (!std.mem.startsWith(u8, trimmed, "bytes=")) return .ignored;
    const spec = trimmed[6..];
    if (std.mem.indexOfScalar(u8, spec, ',') != null) return .ignored;
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return .ignored;
    const a = std.mem.trim(u8, spec[0..dash], " \t");
    const b = std.mem.trim(u8, spec[dash + 1 ..], " \t");

    if (a.len == 0) {
        const n = std.fmt.parseInt(u64, b, 10) catch return .ignored;
        if (n == 0 or len == 0) return .unsatisfiable;
        const take = @min(n, len);
        return .{ .range = .{ .start = len - take, .end = len - 1 } };
    }
    const start = std.fmt.parseInt(u64, a, 10) catch return .ignored;
    if (start >= len) return .unsatisfiable;
    if (b.len == 0) {
        return .{ .range = .{ .start = start, .end = len - 1 } };
    }
    const e = std.fmt.parseInt(u64, b, 10) catch return .ignored;
    if (e < start) return .unsatisfiable;
    return .{ .range = .{ .start = start, .end = @min(e, len - 1) } };
}

pub fn contentTypeFor(file_path: []const u8) []const u8 {
    const ext_dot = std.fs.path.extension(file_path);
    const ext = if (ext_dot.len > 0 and ext_dot[0] == '.') ext_dot[1..] else ext_dot;
    var low_buf: [16]u8 = undefined;
    if (ext.len == 0 or ext.len > low_buf.len) return "application/octet-stream";
    const low = std.ascii.lowerString(low_buf[0..ext.len], ext);

    if (std.mem.eql(u8, low, "html") or std.mem.eql(u8, low, "htm")) return "text/html; charset=utf-8";
    if (std.mem.eql(u8, low, "css")) return "text/css; charset=utf-8";
    if (std.mem.eql(u8, low, "js") or std.mem.eql(u8, low, "mjs")) return "text/javascript; charset=utf-8";
    if (std.mem.eql(u8, low, "json")) return "application/json; charset=utf-8";
    if (std.mem.eql(u8, low, "txt") or std.mem.eql(u8, low, "log") or std.mem.eql(u8, low, "md")) return "text/plain; charset=utf-8";
    if (std.mem.eql(u8, low, "csv")) return "text/csv; charset=utf-8";
    if (std.mem.eql(u8, low, "xml")) return "application/xml; charset=utf-8";
    if (std.mem.eql(u8, low, "svg")) return "image/svg+xml";
    if (std.mem.eql(u8, low, "png")) return "image/png";
    if (std.mem.eql(u8, low, "jpg") or std.mem.eql(u8, low, "jpeg")) return "image/jpeg";
    if (std.mem.eql(u8, low, "gif")) return "image/gif";
    if (std.mem.eql(u8, low, "webp")) return "image/webp";
    if (std.mem.eql(u8, low, "avif")) return "image/avif";
    if (std.mem.eql(u8, low, "ico")) return "image/x-icon";
    if (std.mem.eql(u8, low, "bmp")) return "image/bmp";
    if (std.mem.eql(u8, low, "woff")) return "font/woff";
    if (std.mem.eql(u8, low, "woff2")) return "font/woff2";
    if (std.mem.eql(u8, low, "ttf")) return "font/ttf";
    if (std.mem.eql(u8, low, "otf")) return "font/otf";
    if (std.mem.eql(u8, low, "pdf")) return "application/pdf";
    if (std.mem.eql(u8, low, "zip")) return "application/zip";
    if (std.mem.eql(u8, low, "wasm")) return "application/wasm";
    if (std.mem.eql(u8, low, "mp3")) return "audio/mpeg";
    if (std.mem.eql(u8, low, "wav")) return "audio/wav";
    if (std.mem.eql(u8, low, "ogg")) return "audio/ogg";
    if (std.mem.eql(u8, low, "mp4")) return "video/mp4";
    if (std.mem.eql(u8, low, "webm")) return "video/webm";
    return "application/octet-stream";
}
