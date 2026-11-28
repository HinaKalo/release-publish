//! A small flag parser in the style of Go's flag package: -name value,
//! -name=value, --name, and bare -bool.
const std = @import("std");

pub const Flags = struct {
    a: std.mem.Allocator,
    values: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    seen: std.StringArrayHashMapUnmanaged(void) = .empty,
    positional: std.ArrayList([]const u8) = .empty,
    help: bool = false,

    /// bools lists the flags that take no value.
    pub fn parse(a: std.mem.Allocator, args: []const []const u8, bools: []const []const u8) !Flags {
        var f = Flags{ .a = a };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (arg.len < 2 or arg[0] != '-') {
                try f.positional.append(a, arg);
                continue;
            }
            if (std.mem.eql(u8, arg, "--")) {
                for (args[i + 1 ..]) |rest| try f.positional.append(a, rest);
                break;
            }
            var name = arg[1..];
            if (name[0] == '-') name = name[1..];
            if (std.mem.eql(u8, name, "h") or std.mem.eql(u8, name, "help")) {
                f.help = true;
                continue;
            }
            var value: ?[]const u8 = null;
            if (std.mem.indexOfScalar(u8, name, '=')) |eq| {
                value = name[eq + 1 ..];
                name = name[0..eq];
            }
            var is_bool = false;
            for (bools) |b| if (std.mem.eql(u8, b, name)) {
                is_bool = true;
            };
            if (value == null) {
                if (is_bool) {
                    value = "true";
                } else {
                    if (i + 1 >= args.len) return error.FlagNeedsValue;
                    i += 1;
                    value = args[i];
                }
            }
            try f.values.put(a, name, value.?);
            try f.seen.put(a, name, {});
        }
        return f;
    }

    pub fn str(f: *const Flags, name: []const u8, fallback: []const u8) []const u8 {
        return f.values.get(name) orelse fallback;
    }

    pub fn has(f: *const Flags, name: []const u8) bool {
        return f.seen.contains(name);
    }

    pub fn boolean(f: *const Flags, name: []const u8) bool {
        const v = f.values.get(name) orelse return false;
        return std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "yes");
    }

    pub fn int(f: *const Flags, name: []const u8, fallback: i64) !i64 {
        const v = f.values.get(name) orelse return fallback;
        return std.fmt.parseInt(i64, v, 10) catch error.BadInteger;
    }
};

/// 1048576, 512K, 64M, 2G (also 2GB, 2GiB).
pub fn parseSize(in: []const u8) !i64 {
    var buf: [32]u8 = undefined;
    if (in.len > buf.len) return error.BadSize;
    var s: []const u8 = std.ascii.upperString(&buf, std.mem.trim(u8, in, " "));
    if (std.mem.endsWith(u8, s, "IB")) s = s[0 .. s.len - 2];
    if (std.mem.endsWith(u8, s, "B")) s = s[0 .. s.len - 1];
    var mult: i64 = 1;
    if (s.len > 0) switch (s[s.len - 1]) {
        'K' => mult = 1 << 10,
        'M' => mult = 1 << 20,
        'G' => mult = 1 << 30,
        else => {},
    };
    if (mult != 1) s = s[0 .. s.len - 1];
    const n = std.fmt.parseInt(i64, std.mem.trim(u8, s, " "), 10) catch return error.BadSize;
    if (n <= 0 or n > @divTrunc(@as(i64, 16 << 30), mult)) return error.BadSize;
    return n * mult;
}

test "flags and sizes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const f = try Flags.parse(arena.allocator(), &.{ "-addr", "127.0.0.1:0", "--data=/x", "-force", "rest" }, &.{"force"});
    try std.testing.expectEqualStrings("127.0.0.1:0", f.str("addr", ""));
    try std.testing.expectEqualStrings("/x", f.str("data", ""));
    try std.testing.expect(f.boolean("force"));
    try std.testing.expectEqualStrings("rest", f.positional.items[0]);
    try std.testing.expectEqual(@as(i64, 2 << 30), try parseSize("2G"));
    try std.testing.expectEqual(@as(i64, 512 << 20), try parseSize("512MiB"));
}
