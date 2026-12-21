//! Resumable, strict HTTP/1.1 request-head parser (RFC 9112 / RFC 9110).
//!
//! Combines the strictest smuggling defences from cshttp and rusthttp:
//! - Leading empty lines capped (default 8)
//! - Strict CRLF by default (bare CR and NUL rejected; optional `allow_bare_lf`)
//! - Rejects obs-fold, whitespace before `:`, fragment `#` in target, deprecated `user@` in absolute-form
//! - Validates `Host` syntax and overrides `Host` header when absolute-form target is used (RFC 9112 section 3.2.2)
//! - Rejects `Transfer-Encoding` + `Content-Length`, conflicting `Content-Length`, non-final or duplicate `chunked`

const std = @import("std");
const chars = @import("chars.zig");
const HttpHeaders = @import("headers.zig").HttpHeaders;

pub const ParserOptions = struct {
    /// Largest accepted request head (request line + headers + blank line). Larger -> 431.
    max_head_bytes: usize = 32 * 1024,
    /// Longest accepted request target. Longer -> 414.
    max_target_bytes: usize = 8 * 1024,
    /// Most header fields accepted. More -> 431.
    max_headers: usize = 100,
    /// Reject HTTP/1.1 requests without a `Host` header (RFC 9112 section 3.2).
    require_host: bool = true,
    /// Accept a bare LF as a line terminator. Off by default (strict CRLF guards against smuggling).
    allow_bare_lf: bool = false,
    /// Maximum leading empty lines ignored before the request line (RFC 9112 section 2.2).
    max_empty_lines: usize = 8,
};

pub const BodyKind = union(enum) {
    none,
    content_length: u64,
    chunked,
};

pub const TargetForm = enum {
    origin,
    absolute,
    asterisk,
};

pub const HttpRequestHead = struct {
    method: []const u8,
    target: []const u8,
    target_form: TargetForm,
    host: []const u8,
    path: []const u8,
    query: []const u8,
    version_minor: u8,
    headers: HttpHeaders,
    keep_alive: bool,
    body_kind: BodyKind,
    expect_continue: bool,

    pub fn version(self: *const HttpRequestHead) []const u8 {
        return if (self.version_minor == 0) "HTTP/1.0" else "HTTP/1.1";
    }

    pub fn deinit(self: *HttpRequestHead, allocator: std.mem.Allocator) void {
        allocator.free(self.method);
        allocator.free(self.target);
        allocator.free(self.host);
        allocator.free(self.path);
        allocator.free(self.query);
        self.headers.deinit(allocator);
    }
};

pub const ParseError = struct {
    status: u16,
    message: []const u8,
};

pub const ParseOutcome = union(enum) {
    incomplete,
    complete: struct {
        head: HttpRequestHead,
        consumed: usize,
    },
    err: ParseError,
};

fn fail(status: u16, message: []const u8) ParseOutcome {
    return .{ .err = .{ .status = status, .message = message } };
}

/// Parses a request head from the start of `buf`.
pub fn parseHead(allocator: std.mem.Allocator, buf: []const u8, opts: ParserOptions) !ParseOutcome {
    // RFC 9112 section 2.2: ignore leading empty lines, capped to prevent DoS.
    var pos: usize = 0;
    var empties: usize = 0;
    while (true) {
        if (pos >= buf.len) return .incomplete;
        const b = buf[pos];
        if (b == '\r') {
            if (pos + 1 >= buf.len) return .incomplete;
            if (buf[pos + 1] != '\n') return fail(400, "Bare CR in request head");
            pos += 2;
        } else if (b == '\n') {
            if (!opts.allow_bare_lf) return fail(400, "Bare LF in request head");
            pos += 1;
        } else {
            break;
        }
        empties += 1;
        if (empties > opts.max_empty_lines) {
            return fail(400, "Too many empty lines before the request line");
        }
    }

    const head_start = pos;
    const available = buf.len - head_start;

    // Locate the first LF (end of request line) without scanning past the limit.
    const req_line_scan_limit = @min(available, opts.max_target_bytes + 64);
    const first_lf_rel = std.mem.indexOfScalar(u8, buf[head_start .. head_start + req_line_scan_limit], '\n');
    const first_lf: usize = if (first_lf_rel) |rel|
        head_start + rel
    else {
        if (available > opts.max_target_bytes + 32) {
            return fail(414, "URI too long");
        }
        if (available > opts.max_head_bytes) {
            return fail(431, "Request header fields too large");
        }
        return .incomplete;
    };

    // Locate the blank line ending the head.
    const max_end = head_start + opts.max_head_bytes;
    var p: usize = first_lf + 1;
    var head_end: usize = 0;
    while (true) {
        if (p >= buf.len) {
            return if (buf.len > max_end) fail(431, "Request header fields too large") else .incomplete;
        }
        const c = buf[p];
        if (c == '\n') {
            if (!opts.allow_bare_lf) return fail(400, "Bare LF in request head");
            head_end = p + 1;
            break;
        }
        if (c == '\r') {
            if (p + 1 >= buf.len) {
                return if (buf.len > max_end) fail(431, "Request header fields too large") else .incomplete;
            }
            if (buf[p + 1] == '\n') {
                head_end = p + 2;
                break;
            }
            return fail(400, "Bare CR in request head");
        }
        const search_end = @min(buf.len, max_end);
        if (p >= search_end) return fail(431, "Request header fields too large");
        const next_lf_rel = std.mem.indexOfScalar(u8, buf[p..search_end], '\n');
        if (next_lf_rel) |rel| {
            p = p + rel + 1;
        } else {
            return if (buf.len > max_end) fail(431, "Request header fields too large") else .incomplete;
        }
    }
    if (head_end - head_start > opts.max_head_bytes) {
        return fail(431, "Request header fields too large");
    }

    // Check for NUL bytes across the entire head.
    if (std.mem.indexOfScalar(u8, buf[head_start..head_end], 0) != null) {
        return fail(400, "NUL byte in request head");
    }

    // ---- Request line ----
    const req_line_end = switch (getLineEnd(buf, head_start, first_lf, opts.allow_bare_lf)) {
        .ok => |v| v,
        .err => |e| return e,
    };
    const req_line = buf[head_start..req_line_end];

    const sp1 = std.mem.indexOfScalar(u8, req_line, ' ') orelse {
        if (req_line.len > opts.max_target_bytes) return fail(414, "URI too long");
        return fail(400, "Malformed request line");
    };
    const method_bytes = req_line[0..sp1];
    if (!chars.isToken(method_bytes)) return fail(400, "Invalid method");

    const after_sp1 = req_line[sp1 + 1 ..];
    const sp2_rel = std.mem.indexOfScalar(u8, after_sp1, ' ') orelse {
        if (req_line.len > opts.max_target_bytes) return fail(414, "URI too long");
        return fail(400, "Malformed request line");
    };
    const target_bytes = after_sp1[0..sp2_rel];
    const version_bytes = after_sp1[sp2_rel + 1 ..];

    if (std.mem.indexOfScalar(u8, version_bytes, ' ') != null) {
        return fail(400, "Malformed request line");
    }
    if (target_bytes.len == 0) return fail(400, "Empty request target");
    if (target_bytes.len > opts.max_target_bytes) return fail(414, "URI too long");
    for (target_bytes) |b| {
        if (!chars.isTargetByte(b)) return fail(400, "Invalid character in request target");
    }
    if (std.mem.indexOfScalar(u8, target_bytes, '#') != null) {
        return fail(400, "Fragment in request target");
    }

    // HTTP version: HTTP/d.d
    const well_formed_ver = version_bytes.len == 8 and
        std.mem.startsWith(u8, version_bytes, "HTTP/") and
        std.ascii.isDigit(version_bytes[5]) and
        version_bytes[6] == '.' and
        std.ascii.isDigit(version_bytes[7]);
    if (!well_formed_ver) return fail(400, "Malformed HTTP version");

    if (version_bytes[5] != '1') return fail(505, "HTTP version not supported");
    const version_minor: u8 = if (version_bytes[7] == '0') 0 else 1;

    // Request target form (origin, asterisk, absolute)
    var target_form: TargetForm = undefined;
    var path_slice: []const u8 = undefined;
    var query_slice: []const u8 = "";
    var target_authority: ?[]const u8 = null;

    if (target_bytes[0] == '/') {
        target_form = .origin;
        const split = splitTarget(target_bytes);
        path_slice = split.path;
        query_slice = split.query;
    } else if (std.mem.eql(u8, target_bytes, "*")) {
        if (!std.mem.eql(u8, method_bytes, "OPTIONS")) {
            return fail(400, "Asterisk target is only valid for OPTIONS");
        }
        target_form = .asterisk;
        path_slice = "*";
    } else if (stripScheme(target_bytes)) |rest_after_scheme| {
        const auth_end = std.mem.indexOfAny(u8, rest_after_scheme, "/?") orelse rest_after_scheme.len;
        const authority = rest_after_scheme[0..auth_end];
        if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) {
            return fail(400, "Invalid authority in absolute-form target");
        }
        target_authority = authority;
        target_form = .absolute;
        const tail = rest_after_scheme[auth_end..];
        if (tail.len == 0) {
            path_slice = "/";
        } else if (tail[0] == '/') {
            const split = splitTarget(tail);
            path_slice = split.path;
            query_slice = split.query;
        } else if (tail[0] == '?') {
            path_slice = "/";
            query_slice = tail[1..];
        } else {
            path_slice = "/";
        }
    } else if (std.mem.eql(u8, method_bytes, "CONNECT")) {
        return fail(501, "CONNECT is not supported");
    } else {
        return fail(400, "Invalid request target");
    }

    // ---- Header lines ----
    var headers: HttpHeaders = .empty;
    var free_headers = true;
    defer if (free_headers) headers.deinit(allocator);

    var line_start = first_lf + 1;
    while (true) {
        const lf_rel = std.mem.indexOfScalar(u8, buf[line_start..head_end], '\n') orelse {
            return fail(400, "Malformed header block");
        };
        const lf = line_start + lf_rel;
        const line_end = switch (getLineEnd(buf, line_start, lf, opts.allow_bare_lf)) {
            .ok => |v| v,
            .err => |e| return e,
        };
        if (line_end == line_start) break; // blank line

        const line = buf[line_start..line_end];
        if (line[0] == ' ' or line[0] == '\t') {
            return fail(400, "Obsolete line folding is not allowed");
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
            return fail(400, "Malformed header line");
        };
        const name = line[0..colon];
        if (!chars.isToken(name)) {
            return fail(400, "Invalid header name");
        }
        const value = chars.trimOws(line[colon + 1 ..]);
        for (value) |b| {
            if (!chars.isFieldValueByte(b)) return fail(400, "Invalid header value");
        }
        if (headers.len() >= opts.max_headers) {
            return fail(431, "Too many header fields");
        }
        try headers.add(allocator, name, value);
        line_start = lf + 1;
    }

    // ---- Host ----
    const host_count = headers.countOf("Host");
    if (host_count > 1) return fail(400, "Multiple Host headers");
    if (version_minor == 1 and opts.require_host and host_count == 0) {
        return fail(400, "Missing Host header");
    }
    const effective_host = if (target_authority) |auth| blk: {
        try headers.set(allocator, "Host", auth);
        break :blk auth;
    } else headers.get("Host") orelse "";

    if (!chars.isValidHost(effective_host)) {
        return fail(400, "Invalid Host header");
    }

    // ---- Body framing (RFC 9112 section 6 smuggling rules) ----
    const has_te = headers.contains("Transfer-Encoding");
    const has_cl = headers.contains("Content-Length");

    var body_kind: BodyKind = .none;
    if (has_te) {
        if (has_cl) return fail(400, "Both Transfer-Encoding and Content-Length present");
        if (version_minor == 0) return fail(400, "Transfer-Encoding is not allowed in HTTP/1.0");

        var coding_count: usize = 0;
        var last_coding: []const u8 = "";
        var prev_chunked = false;
        for (headers.items()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "Transfer-Encoding")) continue;
            var it = std.mem.splitScalar(u8, h.value, ',');
            while (it.next()) |raw_part| {
                const part = chars.trimOws(raw_part);
                if (part.len == 0) continue;
                if (coding_count > 0 and std.ascii.eqlIgnoreCase(last_coding, "chunked")) {
                    prev_chunked = true;
                }
                last_coding = part;
                coding_count += 1;
            }
        }
        if (coding_count == 0 or !std.ascii.eqlIgnoreCase(last_coding, "chunked")) {
            return fail(400, "chunked is not the final transfer coding");
        }
        if (prev_chunked) {
            return fail(400, "chunked applied more than once");
        }
        if (coding_count > 1) {
            return fail(501, "Unsupported transfer coding");
        }
        body_kind = .chunked;
    } else if (has_cl) {
        var declared: ?u64 = null;
        for (headers.items()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "Content-Length")) continue;
            var it = std.mem.splitScalar(u8, h.value, ',');
            while (it.next()) |raw_part| {
                const part = chars.trimOws(raw_part);
                const val = parseDigits(part) orelse return fail(400, "Invalid Content-Length");
                if (declared) |prev| {
                    if (prev != val) return fail(400, "Conflicting Content-Length values");
                } else {
                    declared = val;
                }
            }
        }
        const final_len = declared orelse return fail(400, "Invalid Content-Length");
        body_kind = if (final_len == 0) .none else .{ .content_length = final_len };
    }

    // ---- Connection management ----
    var has_close = false;
    var has_keep_alive = false;
    for (headers.items()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "Connection")) continue;
        var it = std.mem.splitScalar(u8, h.value, ',');
        while (it.next()) |raw_tok| {
            const tok = chars.trimOws(raw_tok);
            if (std.ascii.eqlIgnoreCase(tok, "close")) has_close = true;
            if (std.ascii.eqlIgnoreCase(tok, "keep-alive")) has_keep_alive = true;
        }
    }
    const keep_alive = if (has_close) false else if (version_minor == 1) true else has_keep_alive;

    // ---- Expect ----
    var expect_continue = false;
    if (headers.get("Expect")) |exp| {
        if (std.ascii.eqlIgnoreCase(chars.trimOws(exp), "100-continue")) {
            expect_continue = version_minor == 1;
        } else {
            return fail(417, "Expectation failed");
        }
    }

    // Duplicate owned slices for HttpRequestHead.
    const method_dup = try allocator.dupe(u8, method_bytes);
    errdefer allocator.free(method_dup);
    const target_dup = try allocator.dupe(u8, target_bytes);
    errdefer allocator.free(target_dup);
    const host_dup = try allocator.dupe(u8, effective_host);
    errdefer allocator.free(host_dup);
    const path_dup = try allocator.dupe(u8, path_slice);
    errdefer allocator.free(path_dup);
    const query_dup = try allocator.dupe(u8, query_slice);
    errdefer allocator.free(query_dup);

    free_headers = false;
    return .{
        .complete = .{
            .head = .{
                .method = method_dup,
                .target = target_dup,
                .target_form = target_form,
                .host = host_dup,
                .path = path_dup,
                .query = query_dup,
                .version_minor = version_minor,
                .headers = headers,
                .keep_alive = keep_alive,
                .body_kind = body_kind,
                .expect_continue = expect_continue,
            },
            .consumed = head_end,
        },
    };
}

fn getLineEnd(buf: []const u8, line_start: usize, lf: usize, allow_bare_lf: bool) union(enum) { ok: usize, err: ParseOutcome } {
    var line_end: usize = undefined;
    if (lf > line_start and buf[lf - 1] == '\r') {
        line_end = lf - 1;
    } else {
        if (!allow_bare_lf) return .{ .err = fail(400, "Bare LF in request head") };
        line_end = lf;
    }
    if (std.mem.indexOfScalar(u8, buf[line_start..line_end], '\r') != null) {
        return .{ .err = fail(400, "Bare CR in request head") };
    }
    return .{ .ok = line_end };
}

fn splitTarget(t: []const u8) struct { path: []const u8, query: []const u8 } {
    if (std.mem.indexOfScalar(u8, t, '?')) |q| {
        return .{ .path = t[0..q], .query = t[q + 1 ..] };
    }
    return .{ .path = t, .query = "" };
}

fn stripScheme(t: []const u8) ?[]const u8 {
    if (t.len >= 7 and std.ascii.eqlIgnoreCase(t[0..7], "http://")) {
        return t[7..];
    }
    if (t.len >= 8 and std.ascii.eqlIgnoreCase(t[0..8], "https://")) {
        return t[8..];
    }
    return null;
}

fn parseDigits(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 19) return null;
    var v: u64 = 0;
    for (s) |b| {
        if (b < '0' or b > '9') return null;
        v = v * 10 + (b - '0');
    }
    return v;
}
