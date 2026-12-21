//! Tier 2: the web toolkit.
//!
//! Wraps a parsed request head and body in `HttpContext` / `HttpRequest` / `HttpResponse`.
//! Query string, form, files and cookies are parsed lazily on first access.
//! Nothing here opens a socket, so handlers can be tested fully in memory via `HttpContext.fromRaw`.

pub const collections = @import("web/collections.zig");
pub const url_encoding = @import("web/url_encoding.zig");
pub const utility = @import("web/utility.zig");
pub const cookies = @import("web/cookies.zig");
pub const multipart = @import("web/multipart.zig");
pub const request = @import("web/request.zig");
pub const response = @import("web/response.zig");
pub const context = @import("web/context.zig");
pub const ambient = @import("web/ambient.zig");
pub const static_files = @import("web/static_files.zig");

pub const NameValue = collections.NameValue;
pub const NameValueCollection = collections.NameValueCollection;
pub const HttpCookie = cookies.HttpCookie;
pub const SameSite = cookies.SameSite;
pub const PostedFile = multipart.PostedFile;
pub const FileCollection = multipart.FileCollection;
pub const HttpRequest = request.HttpRequest;
pub const HttpResponse = response.HttpResponse;
pub const ResponseOptions = response.ResponseOptions;
pub const MemorySink = response.MemorySink;
pub const OutputSink = response.OutputSink;
pub const HttpContext = context.HttpContext;
pub const Request = ambient.Request;
pub const Response = ambient.Response;

test {
    @import("std").testing.refAllDecls(@This());
}
