//! The web admin panel's login: a PBKDF2-SHA256 password hash from the
//! environment, in-memory sessions, and a limit on failed attempts.
//!
//! Hash format (the same as the earlier server, so an existing hash keeps
//! working): pbkdf2-sha256$<iterations>$<salt, raw base64>$<key, raw base64>
//!
//! Without RELHUB_ADMIN_PASSWORD_HASH (or RELHUB_ADMIN_PASSWORD) the panel is
//! off: there is no built-in default password.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const b64 = std.base64.standard_no_pad;

pub const cookie_name = "relhub-admin-session";
pub const session_seconds = 12 * 3600;
const max_failures = 5;
const failure_window_seconds = 15 * 60;
const default_iterations = 600_000;

pub const Hash = struct {
    iterations: u32,
    salt: []const u8,
    key: []const u8,
};

pub fn parseHash(a: Allocator, s: []const u8) !Hash {
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, s, " \t\r\n"), '$');
    const scheme = it.next() orelse return error.BadHash;
    if (!std.mem.eql(u8, scheme, "pbkdf2-sha256")) return error.BadHash;
    const iters = std.fmt.parseInt(u32, it.next() orelse return error.BadHash, 10) catch return error.BadHash;
    const salt_b = it.next() orelse return error.BadHash;
    const key_b = it.next() orelse return error.BadHash;
    if (it.next() != null or iters < 1000) return error.BadHash;
    const salt = try a.alloc(u8, b64.Decoder.calcSizeForSlice(salt_b) catch return error.BadHash);
    b64.Decoder.decode(salt, salt_b) catch return error.BadHash;
    const key = try a.alloc(u8, b64.Decoder.calcSizeForSlice(key_b) catch return error.BadHash);
    b64.Decoder.decode(key, key_b) catch return error.BadHash;
    if (salt.len < 8 or key.len < 16 or key.len > 64) return error.BadHash;
    return .{ .iterations = iters, .salt = salt, .key = key };
}

pub fn makeHash(io: Io, a: Allocator, password: []const u8) ![]u8 {
    var salt: [16]u8 = undefined;
    try io.randomSecure(&salt);
    var key: [32]u8 = undefined;
    try std.crypto.pwhash.pbkdf2(&key, password, &salt, default_iterations, HmacSha256);
    var sb: [24]u8 = undefined;
    var kb: [44]u8 = undefined;
    return std.fmt.allocPrint(a, "pbkdf2-sha256${d}${s}${s}", .{ default_iterations, b64.Encoder.encode(&sb, &salt), b64.Encoder.encode(&kb, &key) });
}

pub fn verifyPassword(h: Hash, password: []const u8) bool {
    var buf: [64]u8 = undefined;
    const out = buf[0..h.key.len];
    std.crypto.pwhash.pbkdf2(out, password, h.salt, h.iterations, HmacSha256) catch return false;
    var diff: u8 = 0;
    for (out, h.key) |x, y| diff |= x ^ y;
    return diff == 0;
}

const Session = struct { token: [64]u8, expires: i64 };
const Failures = struct { count: u32, window_start: i64 };

pub const Admin = struct {
    io: Io,
    gpa: Allocator,
    hash: ?Hash,
    mu: Io.Mutex = .init,
    sessions: std.ArrayList(Session) = .empty,
    failures: std.StringHashMapUnmanaged(Failures) = .empty,

    /// From RELHUB_ADMIN_PASSWORD (plain, wins when both are set) or
    /// RELHUB_ADMIN_PASSWORD_HASH.
    pub fn init(io: Io, gpa: Allocator, plain: ?[]const u8, hash_text: ?[]const u8) !Admin {
        var h: ?Hash = null;
        if (plain) |p| if (p.len > 0) {
            const text = try makeHash(io, gpa, p);
            h = try parseHash(gpa, text);
        };
        if (h == null) if (hash_text) |t| if (t.len > 0) {
            h = parseHash(gpa, t) catch return error.BadAdminPasswordHash;
        };
        return .{ .io = io, .gpa = gpa, .hash = h };
    }

    pub fn enabled(a: *const Admin) bool {
        return a.hash != null;
    }

    fn now(a: *Admin) i64 {
        return Io.Clock.real.now(a.io).toSeconds();
    }

    /// Whether this client may try another password now.
    pub fn allowed(a: *Admin, client: []const u8) bool {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const f = a.failures.get(client) orelse return true;
        if (a.now() - f.window_start >= failure_window_seconds) return true;
        return f.count < max_failures;
    }

    /// Checks the password; on success returns a new session token.
    pub fn login(a: *Admin, client: []const u8, password: []const u8) !?[64]u8 {
        const h = a.hash orelse return null;
        const ok = verifyPassword(h, password);
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const t = a.now();
        if (!ok) {
            const gop = try a.failures.getOrPut(a.gpa, client);
            if (!gop.found_existing) {
                gop.key_ptr.* = try a.gpa.dupe(u8, client);
                gop.value_ptr.* = .{ .count = 0, .window_start = t };
            }
            if (t - gop.value_ptr.window_start >= failure_window_seconds) gop.value_ptr.* = .{ .count = 0, .window_start = t };
            gop.value_ptr.count += 1;
            return null;
        }
        if (a.failures.fetchRemove(client)) |kv| a.gpa.free(kv.key);
        var raw: [32]u8 = undefined;
        try a.io.randomSecure(&raw);
        const tok = std.fmt.bytesToHex(raw, .lower);
        // Drop expired sessions while here.
        var i: usize = 0;
        while (i < a.sessions.items.len) {
            if (a.sessions.items[i].expires <= t) _ = a.sessions.swapRemove(i) else i += 1;
        }
        try a.sessions.append(a.gpa, .{ .token = tok, .expires = t + session_seconds });
        return tok;
    }

    pub fn valid(a: *Admin, token: []const u8) bool {
        if (token.len != 64) return false;
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        const t = a.now();
        for (a.sessions.items) |s| {
            if (s.expires > t and std.crypto.timing_safe.eql([64]u8, s.token, token[0..64].*)) return true;
        }
        return false;
    }

    pub fn logout(a: *Admin, token: []const u8) void {
        a.mu.lockUncancelable(a.io);
        defer a.mu.unlock(a.io);
        var i: usize = 0;
        while (i < a.sessions.items.len) {
            if (std.mem.eql(u8, &a.sessions.items[i].token, token)) _ = a.sessions.swapRemove(i) else i += 1;
        }
    }
};

test "hash round trip and the earlier server's format" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    // A low iteration count keeps the test fast; the format is what matters.
    var key: [32]u8 = undefined;
    const salt = "0123456789abcdef";
    try std.crypto.pwhash.pbkdf2(&key, "correct horse", salt, 2000, HmacSha256);
    var sb: [24]u8 = undefined;
    var kb: [44]u8 = undefined;
    const text = try std.fmt.allocPrint(arena.allocator(), "pbkdf2-sha256$2000${s}${s}", .{ b64.Encoder.encode(&sb, salt), b64.Encoder.encode(&kb, &key) });
    const h = try parseHash(arena.allocator(), text);
    try std.testing.expect(verifyPassword(h, "correct horse"));
    try std.testing.expect(!verifyPassword(h, "wrong"));
    try std.testing.expectError(error.BadHash, parseHash(arena.allocator(), "bcrypt$10$abc$def"));
}
