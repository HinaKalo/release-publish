//! Small file helpers on top of std.Io: atomic writes, reads with a size
//! limit, directory listings. Every write is temp file + fsync + rename, so a
//! crash never leaves a half-written record behind.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Allocator = std.mem.Allocator;

pub const tmp_prefix = ".tmp-";

pub fn perm(comptime mode: u32) File.Permissions {
    if (builtin.os.tag == .windows) return .default_file;
    return File.Permissions.fromMode(mode);
}

pub fn dirPerm(comptime mode: u32) File.Permissions {
    if (builtin.os.tag == .windows) return .default_dir;
    return File.Permissions.fromMode(mode);
}

/// Writes data to sub_path atomically, creating parent directories.
pub fn writeFileAtomic(dir: Dir, io: Io, sub_path: []const u8, data: []const u8, comptime mode: u32) !void {
    var af = try dir.createFileAtomic(io, sub_path, .{ .permissions = perm(mode), .make_path = true, .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, data);
    try af.file.sync(io);
    try af.replace(io);
}

/// Writes v as indented JSON plus a newline, atomically.
pub fn writeJsonAtomic(dir: Dir, io: Io, a: Allocator, sub_path: []const u8, v: anytype, comptime mode: u32) !void {
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.json.Stringify.value(v, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    try writeFileAtomic(dir, io, sub_path, out.written(), mode);
}

pub fn readFileAlloc(dir: Dir, io: Io, a: Allocator, sub_path: []const u8, limit: usize) ![]u8 {
    return dir.readFileAlloc(io, sub_path, a, .limited(limit));
}

pub fn exists(dir: Dir, io: Io, sub_path: []const u8) bool {
    dir.access(io, sub_path, .{}) catch return false;
    return true;
}

pub const Kind = enum { file, dir, other };

/// Names of the entries of sub_path (owned by a), with their kind. A missing
/// directory is an empty list.
pub fn listDir(dir: Dir, io: Io, a: Allocator, sub_path: []const u8) ![]struct { name: []const u8, kind: Kind } {
    const Entry = struct { name: []const u8, kind: Kind };
    var list: std.ArrayList(Entry) = .empty;
    var d = dir.openDir(io, sub_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return @ptrCast(try list.toOwnedSlice(a)),
        else => return err,
    };
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        const k: Kind = switch (e.kind) {
            .file => .file,
            .directory => .dir,
            else => .other,
        };
        try list.append(a, .{ .name = try a.dupe(u8, e.name), .kind = k });
    }
    return @ptrCast(try list.toOwnedSlice(a));
}

/// Removes leftovers of interrupted uploads and writes (".tmp-*") anywhere below sub_path.
pub fn cleanTemp(dir: Dir, io: Io, a: Allocator, sub_path: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    cleanTempRec(dir, io, arena.allocator(), sub_path, 0);
}

fn cleanTempRec(dir: Dir, io: Io, a: Allocator, sub_path: []const u8, depth: u8) void {
    if (depth > 8) return;
    const entries = listDir(dir, io, a, sub_path) catch return;
    for (entries) |e| {
        const child = std.fs.path.join(a, &.{ sub_path, e.name }) catch return;
        if (std.mem.startsWith(u8, e.name, tmp_prefix)) {
            dir.deleteTree(io, child) catch {};
            continue;
        }
        if (e.kind == .dir) cleanTempRec(dir, io, a, child, depth + 1);
    }
}

pub fn randomHex(io: Io, buf: []u8) void {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    @memcpy(buf, hex[0..buf.len]);
}
