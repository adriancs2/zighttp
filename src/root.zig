//! zighttp: A zero-dependency, synchronous HTTP/1.1 web server and baseline toolkit for Zig.
//! Standard library only. Inspired by cshttp and rusthttp.

pub const wire = @import("wire.zig");
pub const web = @import("web.zig");
pub const server = @import("server.zig");

pub const HttpHeader = wire.HttpHeader;
pub const HttpHeaders = wire.HttpHeaders;

pub const ambient = web.ambient;
pub const utility = web.utility;
pub const static_files = web.static_files;
pub const NameValueCollection = web.NameValueCollection;
pub const HttpCookie = web.HttpCookie;
pub const SameSite = web.SameSite;
pub const PostedFile = web.PostedFile;
pub const FileCollection = web.FileCollection;
pub const HttpRequest = web.HttpRequest;
pub const HttpResponse = web.HttpResponse;
pub const ResponseOptions = web.ResponseOptions;
pub const MemorySink = web.MemorySink;
pub const OutputSink = web.OutputSink;
pub const HttpContext = web.HttpContext;
pub const Request = web.Request;
pub const Response = web.Response;

pub const ServerOptions = server.ServerOptions;
pub const HttpServer = server.HttpServer;
pub const ServerHandle = server.ServerHandle;
pub const Handler = server.Handler;
pub const AmbientHandler = server.AmbientHandler;
pub const WebApp = server.WebApp;
pub const defaultLog = server.defaultLog;

test {
    @import("std").testing.refAllDecls(@This());
}
