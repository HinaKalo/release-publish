//! The release signing key and the admin token, both kept in the data
//! directory in exactly the format the Go server wrote, so an existing data
//! directory keeps its keys:
//!
//!   keys/signing.ed25519             base64 seed of the active key (0600)
//!   keys/retired/<keyId>.pub         base64 public key of a rotated-out key
//!   keys/retired/<keyId>.ed25519.old its archived seed
//!   admin.token                      the built-in admin bearer token (0600)
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const proto = @import("proto.zig");
const fsutil = @import("fsutil.zig");
const Ed25519 = proto.Ed25519;

pub const signing_file = "keys/signing.ed25519";
pub const admin_token_file = "admin.token";

pub const Keys = struct {
    pair: Ed25519.KeyPair,
    active: [32]u8,
    active_id: [16]u8,
    retired: [][32]u8,

    /// The active key first, then the retired ones.
    pub fn trusted(k: *const Keys, a: Allocator) ![][32]u8 {
        const out = try a.alloc([32]u8, 1 + k.retired.len);
        out[0] = k.active;
        @memcpy(out[1..], k.retired);
        return out;
    }

    pub fn info(k: *const Keys, a: Allocator) ![]proto.KeyInfo {
        const out = try a.alloc(proto.KeyInfo, 1 + k.retired.len);
        for (out, 0..) |*o, i| {
            const pk = if (i == 0) k.active else k.retired[i - 1];
            const buf = try a.create([44]u8);
            const id = try a.create([16]u8);
            id.* = proto.keyId(pk);
            o.* = .{ .keyId = id, .publicKey = proto.encodePublicKey(buf, pk), .active = i == 0 };
        }
        return out;
    }
};

fn decodeSeed(raw: []const u8) ?[32]u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    const n = std.base64.standard.Decoder.calcSizeForSlice(t) catch return null;
    if (n != 32) return null;
    var seed: [32]u8 = undefined;
    std.base64.standard.Decoder.decode(&seed, t) catch return null;
    return seed;
}

fn writeNewSeed(data: Dir, io: Io, path: []const u8) !void {
    var seed: [32]u8 = undefined;
    try io.randomSecure(&seed);
    var buf: [45]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(buf[0..44], &seed);
    buf[44] = '\n';
    _ = enc;
    var af = try data.createFileAtomic(io, path, .{ .permissions = fsutil.perm(0o600), .make_path = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, &buf);
    try af.file.sync(io);
    try af.link(io);
}

/// Loads the key directory, creating the signing key on first use.
pub fn load(data: Dir, io: Io, a: Allocator) !Keys {
    data.createDirPath(io, "keys/retired") catch {};
    if (!fsutil.exists(data, io, signing_file)) try writeNewSeed(data, io, signing_file);
    const raw = try fsutil.readFileAlloc(data, io, a, signing_file, 4096);
    defer a.free(raw);
    const seed = decodeSeed(raw) orelse return error.BadSigningKey;
    const pair = try Ed25519.KeyPair.generateDeterministic(seed);
    const active = pair.public_key.toBytes();

    var retired: std.ArrayList([32]u8) = .empty;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const entries = try fsutil.listDir(data, io, arena.allocator(), "keys/retired");
    for (entries) |e| {
        if (!std.mem.endsWith(u8, e.name, ".pub")) continue;
        const path = try std.fs.path.join(arena.allocator(), &.{ "keys/retired", e.name });
        const body = try fsutil.readFileAlloc(data, io, arena.allocator(), path, 4096);
        const pk = proto.parsePublicKey(body) orelse return error.BadRetiredKey;
        if (std.mem.eql(u8, &pk, &active)) continue;
        try retired.append(a, pk);
    }
    const items = try retired.toOwnedSlice(a);
    std.mem.sort([32]u8, items, {}, struct {
        fn less(_: void, x: [32]u8, y: [32]u8) bool {
            const ix = proto.keyId(x);
            const iy = proto.keyId(y);
            return std.mem.order(u8, &ix, &iy) == .lt;
        }
    }.less);
    return .{ .pair = pair, .active = active, .active_id = proto.keyId(active), .retired = items };
}

/// Replaces the signing key; the old public key stays trusted and its seed is
/// archived. Run it while the server is stopped.
pub fn rotate(data: Dir, io: Io, a: Allocator) !struct { old: [16]u8, new: [16]u8 } {
    const k = try load(data, io, a);
    defer a.free(k.retired);
    const old = k.active_id;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var pbuf: [44]u8 = undefined;
    const pub_line = try std.fmt.allocPrint(aa, "{s}\n", .{proto.encodePublicKey(&pbuf, k.active)});
    try fsutil.writeFileAtomic(data, io, try std.fmt.allocPrint(aa, "keys/retired/{s}.pub", .{&old}), pub_line, 0o644);
    try data.rename(signing_file, data, try std.fmt.allocPrint(aa, "keys/retired/{s}.ed25519.old", .{&old}), io);
    try writeNewSeed(data, io, signing_file);
    const fresh = try load(data, io, a);
    defer a.free(fresh.retired);
    return .{ .old = old, .new = fresh.active_id };
}

/// Returns the admin token, creating admin.token (0600) on first use.
pub fn loadAdminToken(data: Dir, io: Io, a: Allocator) ![]u8 {
    if (fsutil.readFileAlloc(data, io, a, admin_token_file, 4096)) |raw| {
        defer a.free(raw);
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len < 32) return error.AdminTokenTooShort;
        return a.dupe(u8, t);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    var rnd: [32]u8 = undefined;
    try io.randomSecure(&rnd);
    var enc: [43]u8 = undefined;
    const tok = try std.fmt.allocPrint(a, "rl_admin_{s}", .{std.base64.url_safe_no_pad.Encoder.encode(&enc, &rnd)});
    errdefer a.free(tok);
    const line = try std.fmt.allocPrint(a, "{s}\n", .{tok});
    defer a.free(line);
    var af = try data.createFileAtomic(io, admin_token_file, .{ .permissions = fsutil.perm(0o600), .make_path = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, line);
    try af.file.sync(io);
    try af.link(io);
    return tok;
}
