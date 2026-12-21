//! Incremental, zero-copy decoder for `Transfer-Encoding: chunked` (RFC 9112 section 7.1).
//!
//! `decode()` returns zero-copy slices directly into the caller's input buffer, validating
//! chunk extensions, CRLF framing, and trailer field bytes. `feed()` is a convenience wrapper
//! that appends decoded bytes into an `ArrayList(u8)`.

const std = @import("std");
const chars = @import("chars.zig");

pub const ChunkedStatus = enum {
    need_more_data,
    data,
    complete,
    err,
};

pub const ChunkedResult = struct {
    status: ChunkedStatus,
    consumed: usize,
    slice: []const u8 = "",
    err_msg: ?[]const u8 = null,
};

pub const ChunkedDecoder = struct {
    const State = enum {
        size,
        after_size,
        extension,
        size_lf,
        data,
        data_cr,
        data_lf,
        trailer_start,
        trailer_line,
        trailer_line_lf,
        final_lf,
        done,
        failed,
    };

    state: State = .size,
    remaining: u64 = 0,
    digits: usize = 0,
    line_length: usize = 0,
    trailer_bytes: usize = 0,
    total_data_bytes: u64 = 0,
    max_line_length: usize = 4096,
    max_trailer_bytes: usize = 16 * 1024,
    allow_bare_lf: bool = false,
    err_msg: ?[]const u8 = null,

    pub fn init() ChunkedDecoder {
        return .{};
    }

    pub fn isDone(self: *const ChunkedDecoder) bool {
        return self.state == .done;
    }

    /// Zero-copy step: returns at most one data slice inside `input`, or `need_more_data` / `complete` / `err`.
    pub fn decode(self: *ChunkedDecoder, input: []const u8) ChunkedResult {
        var pos: usize = 0;
        while (true) {
            if (self.state == .done) {
                return .{ .status = .complete, .consumed = pos };
            }
            if (self.state == .failed) {
                return .{ .status = .err, .consumed = pos, .err_msg = self.err_msg };
            }
            if (self.state == .data) {
                if (pos >= input.len) {
                    return .{ .status = .need_more_data, .consumed = pos };
                }
                const avail: u64 = @intCast(input.len - pos);
                const take: usize = @intCast(@min(self.remaining, avail));
                const slice = input[pos .. pos + take];
                pos += take;
                self.remaining -= take;
                self.total_data_bytes += take;
                if (self.remaining == 0) self.state = .data_cr;
                return .{ .status = .data, .consumed = pos, .slice = slice };
            }
            if (pos >= input.len) {
                return .{ .status = .need_more_data, .consumed = pos };
            }
            const b = input[pos];
            pos += 1;

            switch (self.state) {
                .size => {
                    self.line_length += 1;
                    if (self.line_length > self.max_line_length) {
                        return self.fail(pos, "Chunk size line too long");
                    }
                    if (chars.hexValue(b)) |h| {
                        if (self.remaining > (std.math.maxInt(u64) >> 4)) {
                            return self.fail(pos, "Chunk size too large");
                        }
                        self.remaining = (self.remaining << 4) | h;
                        self.digits += 1;
                        continue;
                    }
                    if (self.digits == 0) return self.fail(pos, "Invalid chunk size");
                    if (b == ' ' or b == '\t') {
                        self.state = .after_size;
                    } else if (b == ';') {
                        self.state = .extension;
                    } else if (b == '\r') {
                        self.state = .size_lf;
                    } else if (b == '\n' and self.allow_bare_lf) {
                        self.endSizeLine();
                    } else {
                        return self.fail(pos, "Invalid chunk size line");
                    }
                },
                .after_size => {
                    self.line_length += 1;
                    if (self.line_length > self.max_line_length) {
                        return self.fail(pos, "Chunk size line too long");
                    }
                    if (b == ' ' or b == '\t') {
                        continue;
                    } else if (b == ';') {
                        self.state = .extension;
                    } else if (b == '\r') {
                        self.state = .size_lf;
                    } else if (b == '\n' and self.allow_bare_lf) {
                        self.endSizeLine();
                    } else {
                        return self.fail(pos, "Invalid chunk size line");
                    }
                },
                .extension => {
                    self.line_length += 1;
                    if (self.line_length > self.max_line_length) {
                        return self.fail(pos, "Chunk extension too long");
                    }
                    if (b == '\r') {
                        self.state = .size_lf;
                    } else if (b == '\n' and self.allow_bare_lf) {
                        self.endSizeLine();
                    } else if (!chars.isFieldValueByte(b)) {
                        return self.fail(pos, "Invalid character in chunk extension");
                    }
                },
                .size_lf => {
                    if (b != '\n') return self.fail(pos, "Bare CR in chunk size line");
                    self.endSizeLine();
                },
                .data_cr => {
                    if (b == '\r') {
                        self.state = .data_lf;
                    } else if (b == '\n' and self.allow_bare_lf) {
                        self.startNextChunk();
                    } else {
                        return self.fail(pos, "Missing CRLF after chunk data");
                    }
                },
                .data_lf => {
                    if (b != '\n') return self.fail(pos, "Missing LF after chunk data");
                    self.startNextChunk();
                },
                .trailer_start => {
                    if (b == '\r') {
                        self.state = .final_lf;
                    } else if (b == '\n' and self.allow_bare_lf) {
                        self.state = .done;
                    } else if (!chars.isTokenByte(b)) {
                        return self.fail(pos, "Invalid trailer field");
                    } else {
                        self.trailer_bytes += 1;
                        if (self.trailer_bytes > self.max_trailer_bytes) {
                            return self.fail(pos, "Chunked trailer section too large");
                        }
                        self.state = .trailer_line;
                    }
                },
                .trailer_line => {
                    self.trailer_bytes += 1;
                    if (self.trailer_bytes > self.max_trailer_bytes) {
                        return self.fail(pos, "Chunked trailer section too large");
                    }
                    if (b == '\r') {
                        self.state = .trailer_line_lf;
                    } else if (b == '\n' and self.allow_bare_lf) {
                        self.state = .trailer_start;
                    } else if (!chars.isFieldValueByte(b)) {
                        return self.fail(pos, "Invalid character in trailer");
                    }
                },
                .trailer_line_lf => {
                    if (b != '\n') return self.fail(pos, "Bare CR in trailer");
                    self.state = .trailer_start;
                },
                .final_lf => {
                    if (b != '\n') return self.fail(pos, "Bare CR after last chunk");
                    self.state = .done;
                },
                .data, .done, .failed => unreachable,
            }
        }
    }

    /// Convenience buffered wrapper: decodes as much of `input` as possible into `out`,
    /// returning the number of bytes consumed from `input`.
    pub fn feed(
        self: *ChunkedDecoder,
        allocator: std.mem.Allocator,
        input: []const u8,
        out: *std.ArrayList(u8),
    ) error{ OutOfMemory, MalformedChunked }!usize {
        var total_consumed: usize = 0;
        while (total_consumed < input.len or self.state == .done) {
            const r = self.decode(input[total_consumed..]);
            total_consumed += r.consumed;
            switch (r.status) {
                .data => try out.appendSlice(allocator, r.slice),
                .need_more_data => break,
                .complete => break,
                .err => return error.MalformedChunked,
            }
        }
        return total_consumed;
    }

    fn endSizeLine(self: *ChunkedDecoder) void {
        self.line_length = 0;
        self.digits = 0;
        self.state = if (self.remaining == 0) .trailer_start else .data;
    }

    fn startNextChunk(self: *ChunkedDecoder) void {
        self.remaining = 0;
        self.digits = 0;
        self.line_length = 0;
        self.state = .size;
    }

    fn fail(self: *ChunkedDecoder, pos: usize, msg: []const u8) ChunkedResult {
        self.state = .failed;
        self.err_msg = msg;
        return .{ .status = .err, .consumed = pos, .err_msg = msg };
    }
};
