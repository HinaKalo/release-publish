const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "version string reported by `relhub version`") orelse "2.0.0";

    const moon = b.dependency("moon_web", .{ .target = target, .optimize = optimize });
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "moon_web", .module = moon.module("moon_web") },
        },
    });
    mod.addOptions("build_options", options);
    // The site's assets and docs live outside src/; expose them to @embedFile.
    mod.addAnonymousImport("asset_app_css", .{ .root_source_file = b.path("web/app.css") });
    mod.addAnonymousImport("asset_app_js", .{ .root_source_file = b.path("web/app.js") });
    mod.addAnonymousImport("asset_icon_svg", .{ .root_source_file = b.path("web/icon.svg") });
    for ([_][]const u8{ "Home", "Quick-Start", "REST-API", "Go-SDK", "CSharp-SDK", "Android", "Publish-CI", "Errors", "Admin" }) |page| {
        mod.addAnonymousImport(b.fmt("wiki_{s}", .{page}), .{ .root_source_file = b.path(b.fmt("wiki/{s}.html", .{page})) });
    }

    const exe = b.addExecutable(.{ .name = "relhub", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    b.step("run", "run relhub").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "unit tests").dependOn(&b.addRunArtifact(tests).step);
}
