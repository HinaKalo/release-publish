//! Log lines in the key=value shape of Go's slog text handler, which tools
//! and test harnesses parse ("msg=listening addr=127.0.0.1:PORT").
const std = @import("std");
const Io = std.Io;

pub var io: ?Io = null;

fn writeValue(w: *Io.Writer, v: anytype) !void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float => try w.print("{d}", .{v}),
        .bool => try w.writeAll(if (v) "true" else "false"),
        .@"enum" => try w.writeAll(@tagName(v)),
        .pointer => |p| {
            const s: []const u8 = if (p.size == .slice) v else v[0..];
            var plain = s.len > 0;
            for (s) |c| if (c <= ' ' or c == '"' or c == '=' or c >= 0x7f) {
                plain = false;
            };
            if (plain) try w.writeAll(s) else try std.json.Stringify.value(s, .{}, w);
        },
        else => try w.print("{any}", .{v}),
    }
}

fn emit(level: []const u8, msg: []const u8, fields: anytype) void {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const now = if (io) |i| Io.Clock.real.now(i) else Io.Timestamp{ .nanoseconds = 0 };
    const secs = now.toSeconds();
    var tb: [20]u8 = undefined;
    const t = @import("proto.zig").formatTime(&tb, secs);
    const ms: u64 = @intCast(@mod(@divTrunc(now.nanoseconds, std.time.ns_per_ms), 1000));
    w.print("time={s}.{d:0>3}Z level={s} msg=", .{ t[0..19], ms, level }) catch {};
    writeValue(&w, msg) catch {};
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        w.print(" {s}=", .{name}) catch {};
        writeValue(&w, @field(fields, name)) catch {};
    }
    w.writeByte('\n') catch {};
    const line = w.buffered();
    if (io) |i| {
        Io.File.stderr().writeStreamingAll(i, line) catch {};
    } else {
        std.debug.print("{s}", .{line});
    }
}

pub fn info(msg: []const u8, fields: anytype) void {
    emit("INFO", msg, fields);
}

pub fn warn(msg: []const u8, fields: anytype) void {
    emit("WARN", msg, fields);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
    emit("ERROR", msg, .{});
}
