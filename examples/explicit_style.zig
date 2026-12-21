//! Example: explicit `*HttpContext` style with manual routing.

const std = @import("std");
const zighttp = @import("zighttp");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var srv = try zighttp.HttpServer.bind(allocator, init.io, .{
        .bindings = &.{"127.0.0.1:8080"},
        .log = zighttp.defaultLog,
    });
    try srv.run(route);
}

fn route(ctx: *zighttp.HttpContext) anyerror!void {
    const path = ctx.request.path();
    if (std.mem.eql(u8, path, "/")) {
        try ctx.response.write("<h1>zighttp (explicit style)</h1><p>Try <a href=\"/hello?name=Zig\">/hello?name=Zig</a></p>");
    } else if (std.mem.eql(u8, path, "/hello")) {
        const name = ctx.request.queryString().get("name") orelse "World";
        const safe = try zighttp.utility.htmlEncode(ctx.allocator, name);
        defer ctx.allocator.free(safe);
        try ctx.response.write("<h1>Hello, ");
        try ctx.response.write(safe);
        try ctx.response.write("!</h1>");
    } else {
        ctx.response.status_code = 404;
        try ctx.response.write("Not found");
    }
}
