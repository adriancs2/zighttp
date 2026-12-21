//! Byte classes from RFC 9110 / RFC 9112 using comptime lookup tables.

const std = @import("std");

/// Comptime 256-entry table for RFC 9110 section 5.6.2 `tchar` (token characters).
pub const token_table: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    for ('0'..('9' + 1)) |c| t[c] = true;
    for ('a'..('z' + 1)) |c| t[c] = true;
    for ('A'..('Z' + 1)) |c| t[c] = true;
    for ("!#$%&'*+-.^_`|~") |c| t[c] = true;
    break :blk t;
};

/// Comptime 256-entry table for RFC 3986 host + port characters.
pub const host_table: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    for ('0'..('9' + 1)) |c| t[c] = true;
    for ('a'..('z' + 1)) |c| t[c] = true;
    for ('A'..('Z' + 1)) |c| t[c] = true;
    for ("-._~!$&'()*+,;=:[]%") |c| t[c] = true;
    break :blk t;
};

/// `tchar` from RFC 9110 section 5.6.2: characters allowed in methods and header names.
pub inline fn isTokenByte(b: u8) bool {
    return token_table[b];
}

/// True when `s` is a non-empty sequence of `tchar`.
pub fn isToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |b| {
        if (!token_table[b]) return false;
    }
    return true;
}

/// Bytes allowed inside a header field value: HTAB, visible ASCII, SP, and obs-text (>= 0x80).
/// Rejects NUL, CR, LF, DEL (0x7F), and other control characters.
pub inline fn isFieldValueByte(b: u8) bool {
    return b == '\t' or (b >= 0x20 and b != 0x7F);
}

/// Request-target bytes: visible, no space or control. Raw non-ASCII bytes are tolerated.
pub inline fn isTargetByte(b: u8) bool {
    return b > 0x20 and b != 0x7F;
}

/// True when a header value or reason phrase can be sent safely (no CR, LF, NUL, DEL, or controls except HTAB).
pub fn isSafeFieldValue(s: []const u8) bool {
    for (s) |b| {
        if (!isFieldValueByte(b)) return false;
    }
    return true;
}

/// True when `host` contains only valid RFC 3986 host/port characters.
pub fn isValidHost(host: []const u8) bool {
    for (host) |b| {
        if (!host_table[b]) return false;
    }
    return true;
}

/// Parses one hexadecimal ASCII digit, or returns `null`.
pub inline fn hexValue(b: u8) ?u8 {
    return switch (b) {
        '0'...'9' => b - '0',
        'a'...'f' => b - 'a' + 10,
        'A'...'F' => b - 'A' + 10,
        else => null,
    };
}

/// Trims optional whitespace (SP and HTAB) from both ends.
pub fn trimOws(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t");
}
