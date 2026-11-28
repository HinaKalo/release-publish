//! `relhub verify`: an offline integrity check of a data directory. Every
//! release must match its location, size and SHA-256, and every channel
//! manifest must carry a valid signature from a trusted key and point at an
//! existing, matching release. Nothing is modified.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const proto = @import("proto.zig");
const fsutil = @import("fsutil.zig");
const store = @import("store.zig");

pub const Result = struct { problems: []const []const u8, checked: usize };

fn hashFile(io: Io, dir: Dir, path: []const u8, buf: []u8) !struct { size: u64, hex: [64]u8 } {
    const f = try dir.openFile(io, path, .{});
    defer f.close(io);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var off: u64 = 0;
    while (true) {
        const n = try f.readPositional(io, &.{buf}, off);
        if (n == 0) break;
        h.update(buf[0..n]);
        off += n;
    }
    var sum: [32]u8 = undefined;
    h.final(&sum);
    return .{ .size = off, .hex = std.fmt.bytesToHex(sum, .lower) };
}

pub fn verifyDir(io: Io, a: Allocator, data: Dir, keys: []const [32]u8) !Result {
    var problems: std.ArrayList([]const u8) = .empty;
    var checked: usize = 0;
    const buf = try a.alloc(u8, 1 << 20);
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    for (try fsutil.listDir(data, io, a, "apps")) |app| {
        if (app.kind != .dir or !proto.validAppId(app.name)) continue;
        const app_dir = try std.fmt.allocPrint(a, "apps/{s}", .{app.name});
        for (try fsutil.listDir(data, io, a, app_dir)) |plat| {
            if (plat.kind != .dir or !proto.validPlatform(plat.name)) continue;
            var releases: std.AutoArrayHashMapUnmanaged(i64, proto.Release) = .empty;
            const rdir = try std.fmt.allocPrint(a, "{s}/{s}/releases", .{ app_dir, plat.name });
            for (try fsutil.listDir(data, io, a, rdir)) |e| {
                const code = std.fmt.parseInt(i64, e.name, 10) catch continue;
                if (e.kind != .dir) continue;
                checked += 1;
                const where = try std.fmt.allocPrint(a, "{s}/{s}/{d}", .{ app.name, plat.name, code });
                const raw = fsutil.readFileAlloc(data, io, a, try std.fmt.allocPrint(a, "{s}/{s}/release.json", .{ rdir, e.name }), 4 << 20) catch {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: unreadable release.json", .{where}));
                    continue;
                };
                const rel = std.json.parseFromSliceLeaky(proto.Release, a, raw, opts) catch {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: unreadable release.json", .{where}));
                    continue;
                };
                var d = proto.Diag{ .arena = a };
                rel.validate(&d) catch {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ where, d.message }));
                    continue;
                };
                if (!std.mem.eql(u8, rel.app, app.name) or !std.mem.eql(u8, rel.platform, plat.name) or rel.versionCode != code) {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: release.json does not match its location", .{where}));
                    continue;
                }
                try releases.put(a, code, rel);
                const pkg = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ rdir, e.name, rel.file });
                const sum = hashFile(io, data, pkg, buf) catch {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: package {s} is missing", .{ where, rel.file }));
                    continue;
                };
                if (sum.size != @as(u64, @intCast(rel.size))) {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: size is {d}, expected {d}", .{ where, sum.size, rel.size }));
                } else if (!std.mem.eql(u8, &sum.hex, rel.sha256)) {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: SHA-256 differs from release.json", .{where}));
                }
            }
            const cdir = try std.fmt.allocPrint(a, "{s}/{s}/channels", .{ app_dir, plat.name });
            for (try fsutil.listDir(data, io, a, cdir)) |e| {
                if (!std.mem.endsWith(u8, e.name, ".json")) continue;
                const name = e.name[0 .. e.name.len - 5];
                const where = try std.fmt.allocPrint(a, "{s}/{s} channel {s}", .{ app.name, plat.name, name });
                const raw = fsutil.readFileAlloc(data, io, a, try std.fmt.allocPrint(a, "{s}/{s}", .{ cdir, e.name }), 4 << 20) catch {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: unreadable", .{where}));
                    continue;
                };
                const cs = std.json.parseFromSliceLeaky(store.ChannelState, a, raw, opts) catch {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: unreadable", .{where}));
                    continue;
                };
                const m = cs.manifest;
                var d = proto.Diag{ .arena = a };
                proto.verify(&m, keys, a, &d) catch {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ where, d.message }));
                    continue;
                };
                if (!std.mem.eql(u8, m.app, app.name) or !std.mem.eql(u8, m.platform, plat.name) or !std.mem.eql(u8, m.channel, name)) {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: manifest does not match its location", .{where}));
                    continue;
                }
                const rel = releases.get(m.versionCode) orelse {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: points at missing release {d}", .{ where, m.versionCode }));
                    continue;
                };
                if (!std.mem.eql(u8, rel.sha256, m.sha256) or rel.size != m.size or !std.mem.eql(u8, rel.file, m.file) or !std.mem.eql(u8, rel.versionName, m.versionName) or !std.mem.eql(u8, rel.notes, m.notes)) {
                    try problems.append(a, try std.fmt.allocPrint(a, "{s}: manifest differs from release {d}", .{ where, m.versionCode }));
                }
                if (rel.yanked) try problems.append(a, try std.fmt.allocPrint(a, "{s}: offers withdrawn release {d}", .{ where, m.versionCode }));
            }
        }
    }
    return .{ .problems = problems.items, .checked = checked };
}
