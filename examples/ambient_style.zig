//! Example: ambient (`Request.*` / `Response.*`) style via `WebApp.run`.

const std = @import("std");
const zighttp = @import("zighttp");
const Request = zighttp.Request;
const Response = zighttp.Response;

pub fn main(init: std.process.Init) !void {
    try zighttp.WebApp.run(init.gpa, init.io, 8080, route);
}

fn route() anyerror!void {
    const path = Request.path();
    if (std.mem.eql(u8, path, "/")) {
        try Response.write("<h1>zighttp (ambient style)</h1><p>Try <a href=\"/hello?name=Zig\">/hello?name=Zig</a></p>");
    } else if (std.mem.eql(u8, path, "/hello")) {
        const name = Request.query("name");
        const display = if (name.len > 0) name else "World";
        try Response.write("<h1>Hello, ");
        try Response.write(display);
        try Response.write("!</h1>");
    } else {
        Response.setStatusCode(404);
        try Response.write("Not found");
    }
}
