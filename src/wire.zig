//! Tier 1: pure HTTP/1.1 wire format. No sockets, no threads, no web concepts.
//!
//! Turns raw bytes into a validated `HttpRequestHead`, decodes `Transfer-Encoding: chunked`
//! bodies incrementally (zero-copy), formats IMF-fixdate timestamps, and serialises response heads.

pub const chars = @import("wire/chars.zig");
pub const headers = @import("wire/headers.zig");
pub const date = @import("wire/date.zig");
pub const parser = @import("wire/parser.zig");
pub const chunked = @import("wire/chunked.zig");
pub const writer = @import("wire/writer.zig");

pub const HttpHeader = headers.HttpHeader;
pub const HttpHeaders = headers.HttpHeaders;
pub const formatHttpDate = date.formatHttpDate;
pub const formatHttpDateAlloc = date.formatHttpDateAlloc;
pub const ParserOptions = parser.ParserOptions;
pub const BodyKind = parser.BodyKind;
pub const TargetForm = parser.TargetForm;
pub const HttpRequestHead = parser.HttpRequestHead;
pub const ParseError = parser.ParseError;
pub const ParseOutcome = parser.ParseOutcome;
pub const parseHead = parser.parseHead;
pub const ChunkedDecoder = chunked.ChunkedDecoder;
pub const ChunkedStatus = chunked.ChunkedStatus;
pub const ChunkedResult = chunked.ChunkedResult;
pub const reasonPhrase = writer.reasonPhrase;
pub const forbidsBody = writer.forbidsBody;
pub const writeHead = writer.writeHead;
pub const simpleResponse = writer.simpleResponse;

test {
    @import("std").testing.refAllDecls(@This());
}
