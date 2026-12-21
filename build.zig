const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("zighttp", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Examples
    const examples = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "explicit_style", .path = "examples/explicit_style.zig" },
        .{ .name = "ambient_style", .path = "examples/ambient_style.zig" },
        .{ .name = "demo_site", .path = "examples/demo_site/main.zig" },
    };
    for (examples) |ex| {
        const exe = b.addExecutable(.{
            .name = ex.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(ex.path),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zighttp", .module = mod },
                },
            }),
        });
        b.installArtifact(exe);

        const run_step = b.step(b.fmt("run-{s}", .{ex.name}), b.fmt("Run the {s} example", .{ex.name}));
        run_step.dependOn(&b.addRunArtifact(exe).step);
    }

    // Tests
    const test_step = b.step("test", "Run all zighttp tests");
    const mod_tests = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);

    const test_files = [_][]const u8{
        "tests/wire_tests.zig",
        "tests/web_tests.zig",
        "tests/server_tests.zig",
        "tests/fuzz_tests.zig",
    };
    for (test_files) |tf| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(tf),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zighttp", .module = mod },
                },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
