//! Ambient access to the current request: the `HttpContext.Current` / `Request.` / `Response.` flavour.
//!
//! Uses Zig's `threadlocal` storage so each worker thread sees only its own request.
//! The context stays on the handler's thread; copy values before passing work to another thread.

const std = @import("std");
const HttpContext = @import("context.zig").HttpContext;
const HttpCookie = @import("cookies.zig").HttpCookie;
const PostedFile = @import("multipart.zig").PostedFile;
const NameValueCollection = @import("collections.zig").NameValueCollection;

threadlocal var current_ctx: ?*HttpContext = null;
threadlocal var borrowed: bool = false;

/// Registers `ctx` as the current context for this thread while `func` runs.
pub fn enter(ctx: *HttpContext, func: anytype) @TypeOf(func()) {
    const prev = current_ctx;
    const prev_borrowed = borrowed;
    current_ctx = ctx;
    borrowed = false;
    defer {
        current_ctx = prev;
        borrowed = prev_borrowed;
    }
    return func();
}

/// True when an `HttpContext` is active on this thread.
pub fn isActive() bool {
    return current_ctx != null;
}

/// Returns the active `*HttpContext` on this thread, or panics if none is active.
pub fn current() *HttpContext {
    return current_ctx orelse @panic(
        "zighttp: no current HttpContext on this thread. The ambient Request/Response API " ++
            "only works on the thread running the handler; copy values before spawning threads, " ++
            "or use the explicit `*HttpContext` style.",
    );
}

/// Borrows the current context for the duration of `func`, preventing re-entrant ambient access.
pub fn with(func: anytype) @TypeOf(func(current())) {
    const ctx = current();
    if (borrowed) {
        @panic("zighttp: re-entrant ambient access. Use the `*HttpContext` passed to `ambient.with` directly.");
    }
    borrowed = true;
    defer borrowed = false;
    return func(ctx);
}

/// Like `with`, returning `null` when no context is active on this thread.
pub fn tryWith(func: anytype) ?@TypeOf(func(undefined)) {
    const ctx = current_ctx orelse return null;
    if (borrowed) {
        @panic("zighttp: re-entrant ambient access.");
    }
    borrowed = true;
    defer borrowed = false;
    return func(ctx);
}

fn checkNotBorrowed() *HttpContext {
    if (borrowed) {
        @panic("zighttp: re-entrant ambient access. Do not call Request.*/Response.* inside `ambient.with`.");
    }
    return current();
}

/// Ambient `Request` namespace: reaches the active request on the current thread.
pub const Request = struct {
    pub fn httpMethod() []const u8 {
        return checkNotBorrowed().request.httpMethod();
    }

    pub fn isGet() bool {
        return checkNotBorrowed().request.isGet();
    }

    pub fn isPost() bool {
        return checkNotBorrowed().request.isPost();
    }

    pub fn path() []const u8 {
        return checkNotBorrowed().request.path();
    }

    pub fn rawPath() []const u8 {
        return checkNotBorrowed().request.rawPath();
    }

    pub fn rawUrl() []const u8 {
        return checkNotBorrowed().request.rawUrl();
    }

    pub fn host() []const u8 {
        return checkNotBorrowed().request.host();
    }

    pub fn query(key: []const u8) []const u8 {
        return checkNotBorrowed().request.queryString().getOrEmpty(key);
    }

    pub fn form(key: []const u8) []const u8 {
        return checkNotBorrowed().request.form().getOrEmpty(key);
    }

    pub fn file(field_name: []const u8) ?*const PostedFile {
        return checkNotBorrowed().request.files().get(field_name);
    }

    pub fn cookie(name: []const u8) ?[]const u8 {
        return checkNotBorrowed().request.cookies().get(name);
    }

    pub fn header(name: []const u8) ?[]const u8 {
        return checkNotBorrowed().request.header(name);
    }

    pub fn item(key: []const u8) ?[]const u8 {
        return checkNotBorrowed().request.item(key);
    }

    pub fn contentType() []const u8 {
        return checkNotBorrowed().request.contentType();
    }

    pub fn bodyText() []const u8 {
        return checkNotBorrowed().request.bodyText();
    }

    pub fn bodyBytes() []const u8 {
        return checkNotBorrowed().request.bodyBytes();
    }

    pub fn userHostAddress() []const u8 {
        return checkNotBorrowed().request.userHostAddress();
    }

    pub fn userAgent() []const u8 {
        return checkNotBorrowed().request.userAgent();
    }

    pub fn contextItem(key: []const u8) ?[]const u8 {
        return checkNotBorrowed().items.get(key);
    }
};

/// Ambient `Response` namespace: writes to the active response on the current thread.
pub const Response = struct {
    pub fn write(s: []const u8) !void {
        try checkNotBorrowed().response.write(s);
    }

    pub fn writeBytes(b: []const u8) !void {
        try checkNotBorrowed().response.writeBytes(b);
    }

    pub fn statusCode() u16 {
        return checkNotBorrowed().response.status_code;
    }

    pub fn setStatusCode(code: u16) void {
        checkNotBorrowed().response.status_code = code;
    }

    pub fn setContentType(ct: []const u8) !void {
        try checkNotBorrowed().response.setContentType(ct);
    }

    pub fn setCacheControl(cc: []const u8) !void {
        try checkNotBorrowed().response.setCacheControl(cc);
    }

    pub fn setHeader(name: []const u8, value: []const u8) !void {
        try checkNotBorrowed().response.setHeader(name, value);
    }

    pub fn appendHeader(name: []const u8, value: []const u8) !void {
        try checkNotBorrowed().response.appendHeader(name, value);
    }

    pub fn setCookie(cookie: HttpCookie) !void {
        try checkNotBorrowed().response.setCookie(cookie);
    }

    pub fn redirect(url: []const u8) !void {
        try checkNotBorrowed().response.redirect(url);
    }

    pub fn redirectPermanent(url: []const u8) !void {
        try checkNotBorrowed().response.redirectPermanent(url);
    }

    pub fn flush() !void {
        try checkNotBorrowed().response.flush();
    }

    pub fn clear() void {
        checkNotBorrowed().response.clear();
    }

    pub fn end() void {
        checkNotBorrowed().response.end();
    }

    pub fn transmitFile(path: []const u8) !void {
        try checkNotBorrowed().response.transmitFile(path);
    }

    pub fn setContextItem(key: []const u8, value: []const u8) !void {
        const ctx = checkNotBorrowed();
        try ctx.items.set(ctx.allocator, key, value);
    }
};
