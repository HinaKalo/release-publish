//! relhub: release hosting and auto-update service (server and CLI).
//!
//!   relhub serve   [-addr 127.0.0.1:18790] [-data DIR] [-prefix /release] [-public-url URL]
//!   relhub keys    [rotate]
//!   relhub app     create|list|show|delist|relist
//!   relhub token   create|list|revoke
//!   relhub publish -app A -platform P -file PKG -version V [-code N] ...
//!   relhub channel promote|min
//!   relhub yank|unyank ...   relhub list   relhub stats
//!   relhub check   relhub download   (what an app does, for scripts)
//!   relhub verify  relhub admin hash-password   relhub version
const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig");
const flags_mod = @import("flags.zig");
const server = @import("server.zig");
const cli = @import("cli.zig");

pub const std_options: std.Options = .{ .logFn = logFn };

fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    _ = scope;
    switch (level) {
        .err => log.err(fmt, args),
        .warn => {
            var buf: [2048]u8 = undefined;
            log.warn(std.fmt.bufPrint(&buf, fmt, args) catch fmt, .{});
        },
        else => {
            var buf: [2048]u8 = undefined;
            log.info(std.fmt.bufPrint(&buf, fmt, args) catch fmt, .{});
        },
    }
}

pub fn defaultData(init: std.process.Init) []const u8 {
    if (init.environ_map.get("RELHUB_DATA")) |v| if (v.len > 0) return v;
    const home = init.environ_map.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return "release-publish-data";
    return std.fs.path.join(init.arena.allocator(), &.{ home, ".local", "share", "release-publish" }) catch "release-publish-data";
}

pub fn main(init: std.process.Init) !void {
    log.io = init.io;
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    const args: []const []const u8 = @ptrCast(argv[1..]);
    const code = cli.run(init, args) catch |err| blk: {
        if (err == error.Reported) break :blk 1;
        cli.printErr(init, "relhub: {s}\n", .{@errorName(err)});
        break :blk 1;
    };
    std.process.exit(code);
}

test {
    _ = @import("proto.zig");
    _ = @import("flags.zig");
    _ = @import("admin.zig");
    _ = @import("download.zig");
    _ = @import("store.zig");
    _ = @import("api.zig");
    _ = @import("rpc.zig");
    _ = @import("upload.zig");
    _ = @import("server.zig");
    _ = @import("mirror.zig");
    _ = @import("pages.zig");
}
