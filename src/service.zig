//! The business layer behind REST and JSON-RPC: both transports call these
//! functions, so validation, authorisation and the delist rules cannot drift
//! apart between them.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proto = @import("proto.zig");
const store_mod = @import("store.zig");
const keys_mod = @import("keys.zig");
const Store = store_mod.Store;
const Diag = proto.Diag;
const Manifest = proto.Manifest;
const Release = proto.Release;

pub const default_max_upload: i64 = 2 << 30;
pub const max_watchers = 64;

/// Who is calling. The zero value is anonymous.
pub const Principal = struct {
    admin: bool = false,
    apps: []const []const u8 = &.{},
    token_id: []const u8 = "",

    pub fn anonymous(p: Principal) bool {
        return !p.admin and p.apps.len == 0;
    }

    pub fn allows(p: Principal, app: []const u8) bool {
        if (p.admin) return true;
        for (p.apps) |x| if (std.mem.eql(u8, x, app)) return true;
        return false;
    }

    pub fn viewer(p: Principal) store_mod.Viewer {
        return .{ .admin = p.admin, .apps = p.apps };
    }
};

pub fn requireAdmin(d: *Diag, p: Principal) error{Api}!void {
    if (p.anonymous()) return d.fail(.unauthorized, "this call needs an admin token", .{});
    if (!p.admin) return d.fail(.forbidden, "this call needs an admin token", .{});
}

pub fn requireApp(d: *Diag, p: Principal, app: []const u8) error{Api}!void {
    if (p.anonymous()) return d.fail(.unauthorized, "this call needs a token", .{});
    if (!p.allows(app)) return d.fail(.forbidden, "the token may not change app \"{s}\"", .{app});
}

pub const Config = struct {
    name: []const u8 = "release-publish",
    /// e.g. https://release.moonl.cloud; check results then carry absolute URLs.
    public_url: []const u8 = "",
    max_upload: i64 = default_max_upload,
};

pub const Service = struct {
    io: Io,
    st: *Store,
    keys: *const keys_mod.Keys,
    cfg: Config,
    admin_hash: [32]u8,
    watchers: std.atomic.Value(i32) = .init(0),

    pub fn init(io: Io, st: *Store, keys: *const keys_mod.Keys, admin_token: []const u8, cfg: Config) Service {
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(admin_token, &h, .{});
        var c = cfg;
        c.public_url = std.mem.trimEnd(u8, c.public_url, "/");
        if (c.max_upload <= 0) c.max_upload = default_max_upload;
        return .{ .io = io, .st = st, .keys = keys, .cfg = c, .admin_hash = h };
    }

    /// Resolves a bearer secret; null for an unknown one.
    pub fn authenticate(s: *Service, a: Allocator, secret: []const u8) !?Principal {
        if (secret.len == 0) return null;
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(secret, &h, .{});
        if (std.crypto.timing_safe.eql([32]u8, h, s.admin_hash)) return .{ .admin = true, .token_id = "admin" };
        const ti = (try s.st.lookupToken(a, secret)) orelse return null;
        return .{ .admin = ti.admin, .apps = ti.apps, .token_id = ti.id };
    }

    pub fn info(s: *Service, a: Allocator) !struct { name: []const u8, apiVersion: i32, keys: []proto.KeyInfo, time: []const u8 } {
        return .{ .name = s.cfg.name, .apiVersion = proto.api_version, .keys = try s.keys.info(a), .time = try proto.nowString(s.io, a) };
    }

    // ------------------------------------------------------------ apps

    pub fn listApps(s: *Service, a: Allocator, p: Principal) ![]proto.App {
        return s.st.listApps(a, p.viewer());
    }

    pub fn getApp(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8) !proto.App {
        if (!proto.validAppId(app)) return d.fail(.invalid_argument, "bad app id \"{s}\"", .{app});
        return s.st.getApp(a, d, app, p.viewer());
    }

    pub fn createApp(s: *Service, a: Allocator, d: *Diag, p: Principal, id: []const u8, name: []const u8, description: []const u8) !proto.App {
        try requireAdmin(d, p);
        return s.st.createApp(a, d, id, name, description);
    }

    pub fn updateApp(s: *Service, a: Allocator, d: *Diag, p: Principal, id: []const u8, name: ?[]const u8, description: ?[]const u8) !proto.App {
        try requireAdmin(d, p);
        return s.st.updateApp(a, d, id, name, description);
    }

    pub fn setDelisted(s: *Service, a: Allocator, d: *Diag, p: Principal, id: []const u8, on: bool) !proto.App {
        try requireAdmin(d, p);
        if (!proto.validAppId(id)) return d.fail(.invalid_argument, "bad app id \"{s}\"", .{id});
        return s.st.setDelisted(a, d, id, on);
    }

    // ------------------------------------------------------------ update checks

    fn normalizeTarget(d: *Diag, app: []const u8, platform: []const u8, channel: []const u8) ![]const u8 {
        const ch = if (channel.len == 0) proto.default_channel else channel;
        if (!proto.validAppId(app)) return d.fail(.invalid_argument, "bad app id \"{s}\"", .{app});
        if (!proto.validPlatform(platform)) return d.fail(.invalid_argument, "bad platform \"{s}\"", .{platform});
        if (!proto.validChannel(ch)) return d.fail(.invalid_argument, "bad channel \"{s}\"", .{ch});
        return ch;
    }

    pub fn checkResult(s: *Service, a: Allocator, m: Manifest, client_code: i64) !proto.CheckResult {
        const update = m.versionCode > client_code;
        const dp = try m.downloadPath(a);
        return .{
            .app = m.app,
            .platform = m.platform,
            .channel = m.channel,
            .currentVersionCode = client_code,
            .updateAvailable = update,
            .mandatory = update and m.minVersionCode > client_code,
            .manifest = m,
            .downloadPath = dp,
            .downloadUrl = if (s.cfg.public_url.len > 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ s.cfg.public_url, dp }) else "",
        };
    }

    pub const CheckParams = struct {
        app: []const u8 = "",
        platform: []const u8 = "",
        channel: []const u8 = "",
        versionCode: i64 = 0,
    };

    pub fn check(s: *Service, a: Allocator, d: *Diag, p: Principal, q: CheckParams) !proto.CheckResult {
        const ch = try normalizeTarget(d, q.app, q.platform, q.channel);
        if (q.versionCode < 0) return d.fail(.invalid_argument, "versionCode must not be negative", .{});
        const m = try s.st.channelManifest(a, d, q.app, q.platform, ch, p.viewer());
        s.st.recordCheck(q.app, q.platform, ch, q.versionCode);
        return s.checkResult(a, m, q.versionCode);
    }

    /// Blocks until a release newer than q.versionCode is offered, up to the
    /// wait time; null when the time ran out.
    pub fn wait(s: *Service, a: Allocator, d: *Diag, p: Principal, q: CheckParams, wait_seconds: f64) !?proto.CheckResult {
        const ch = try normalizeTarget(d, q.app, q.platform, q.channel);
        if (q.versionCode < 0) return d.fail(.invalid_argument, "versionCode must not be negative", .{});
        if (wait_seconds < 0 or std.math.isNan(wait_seconds)) return d.fail(.invalid_argument, "waitSeconds must not be negative", .{});
        _ = try s.st.getApp(a, d, q.app, p.viewer());
        const secs: f64 = if (wait_seconds == 0) proto.max_watch_seconds else @min(wait_seconds, proto.max_watch_seconds);
        if (s.watchers.fetchAdd(1, .acq_rel) >= max_watchers) {
            _ = s.watchers.fetchSub(1, .acq_rel);
            return d.fail(.unavailable, "too many clients are waiting, retry shortly", .{});
        }
        defer _ = s.watchers.fetchSub(1, .acq_rel);

        const deadline_ms = std.Io.Clock.awake.now(s.io).toMilliseconds() + @as(i64, @intFromFloat(secs * 1000));
        var seen: u64 = std.math.maxInt(u64);
        while (true) {
            const gen = s.st.generation.load(.acquire);
            if (gen != seen) {
                seen = gen;
                var probe = Diag{ .arena = a };
                if (s.st.channelManifest(a, &probe, q.app, q.platform, ch, p.viewer())) |m| {
                    if (m.versionCode > q.versionCode) return try s.checkResult(a, m, q.versionCode);
                } else |err| {
                    if (err != error.Api) return err;
                    if (probe.code != .not_found) {
                        d.code = probe.code;
                        d.message = probe.message;
                        return error.Api;
                    }
                }
            }
            const now = std.Io.Clock.awake.now(s.io).toMilliseconds();
            if (now >= deadline_ms) return null;
            const step = @min(deadline_ms - now, 200);
            std.Io.sleep(s.io, .fromMilliseconds(step), .awake) catch return null;
        }
    }

    pub fn latest(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8, platform: []const u8, channel: []const u8) !Manifest {
        const ch = try normalizeTarget(d, app, platform, channel);
        return s.st.channelManifest(a, d, app, platform, ch, p.viewer());
    }

    // ------------------------------------------------------------ releases

    fn validRef(d: *Diag, app: []const u8, platform: []const u8, code: i64) !void {
        _ = try normalizeTarget(d, app, platform, "");
        if (code < 1) return d.fail(.invalid_argument, "versionCode must be positive", .{});
    }

    pub fn getRelease(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8, platform: []const u8, code: i64) !Release {
        try validRef(d, app, platform, code);
        return s.st.release(a, d, app, platform, code, p.viewer());
    }

    pub fn listReleases(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8, platform: []const u8, limit: i64, before: i64, include_yanked: bool) !Store.ReleasePage {
        _ = try normalizeTarget(d, app, platform, "");
        if (limit < 0 or before < 0) return d.fail(.invalid_argument, "limit and before must not be negative", .{});
        return s.st.releases(a, d, app, platform, limit, before, include_yanked, p.viewer());
    }

    pub fn openRelease(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8, platform: []const u8, code: i64) !Store.ReleaseFile {
        try validRef(d, app, platform, code);
        return s.st.releaseFile(a, d, app, platform, code, p.viewer());
    }

    // ------------------------------------------------------------ publishing

    pub const PublishMeta = struct {
        app: []const u8,
        platform: []const u8,
        versionCode: i64 = 0,
        versionName: []const u8 = "",
        notes: []const u8 = "",
        channel: []const u8 = "",
        minVersionCode: i64 = 0,
        force: bool = false,
        sha256: []const u8 = "",
        fileName: []const u8 = "",
    };

    pub fn canPublish(d: *Diag, p: Principal, app: []const u8) !void {
        if (!proto.validAppId(app)) return d.fail(.invalid_argument, "bad app id \"{s}\"", .{app});
        return requireApp(d, p, app);
    }

    /// Validates the metadata and fails on a too low versionCode before any
    /// byte of the package is read.
    pub fn beginPublish(s: *Service, a: Allocator, d: *Diag, p: Principal, m: PublishMeta) !Store.Upload {
        try canPublish(d, p, m.app);
        if (!proto.validPlatform(m.platform)) return d.fail(.invalid_argument, "bad platform \"{s}\"", .{m.platform});
        if (m.versionCode < 1) return d.fail(.invalid_argument, "versionCode must be positive", .{});
        if (!proto.validVersionName(m.versionName)) return d.fail(.invalid_argument, "bad versionName", .{});
        if (m.channel.len > 0 and !proto.validChannel(m.channel)) return d.fail(.invalid_argument, "bad channel \"{s}\"", .{m.channel});
        if (m.minVersionCode < 0 or m.minVersionCode > m.versionCode) return d.fail(.invalid_argument, "minVersionCode must be between 0 and versionCode", .{});
        if (m.notes.len > proto.max_notes_bytes) return d.fail(.invalid_argument, "notes longer than {d} bytes", .{proto.max_notes_bytes});
        if (m.sha256.len > 0 and !proto.validSha256(m.sha256)) return d.fail(.invalid_argument, "sha256 must be 64 lowercase hex characters", .{});
        if (m.fileName.len > 0 and !proto.validFileName(m.fileName)) return d.fail(.invalid_argument, "bad file name \"{s}\"", .{m.fileName});
        return s.st.beginUpload(a, d, m.app, m.platform, m.versionCode);
    }

    pub fn commitPublish(s: *Service, a: Allocator, d: *Diag, up: *Store.Upload, m: PublishMeta) !Store.Committed {
        return s.st.commit(a, d, up, .{ .versionName = m.versionName, .notes = m.notes, .channel = m.channel, .minVersionCode = m.minVersionCode, .force = m.force });
    }

    // ------------------------------------------------------------ channels and releases

    pub fn promote(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8, platform: []const u8, channel: []const u8, code: i64, min_override: ?i64, force: bool) !Manifest {
        if (channel.len == 0) return d.fail(.invalid_argument, "channel is required", .{});
        _ = try normalizeTarget(d, app, platform, channel);
        try requireApp(d, p, app);
        return s.st.promote(a, d, app, platform, channel, code, min_override, force);
    }

    pub fn setMin(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8, platform: []const u8, channel: []const u8, min_code: i64) !Manifest {
        if (channel.len == 0) return d.fail(.invalid_argument, "channel is required", .{});
        _ = try normalizeTarget(d, app, platform, channel);
        try requireApp(d, p, app);
        return s.st.setMin(a, d, app, platform, channel, min_code);
    }

    pub fn yank(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8, platform: []const u8, code: i64, reason: []const u8) !Release {
        try validRef(d, app, platform, code);
        try requireApp(d, p, app);
        return s.st.yank(a, d, app, platform, code, reason);
    }

    pub fn unyank(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8, platform: []const u8, code: i64) !Release {
        try validRef(d, app, platform, code);
        try requireApp(d, p, app);
        return s.st.unyank(a, d, app, platform, code);
    }

    // ------------------------------------------------------------ statistics and tokens

    pub fn statsJson(s: *Service, a: Allocator, d: *Diag, p: Principal, app: []const u8) ![]u8 {
        if (app.len == 0) {
            try requireAdmin(d, p);
        } else {
            if (!proto.validAppId(app)) return d.fail(.invalid_argument, "bad app id \"{s}\"", .{app});
            try requireApp(d, p, app);
        }
        return s.st.statsJson(a, app, false);
    }

    pub fn createToken(s: *Service, a: Allocator, d: *Diag, p: Principal, name: []const u8, apps: []const []const u8, admin: bool) !struct { token: []const u8, info: proto.TokenInfo } {
        try requireAdmin(d, p);
        const r = try s.st.createToken(a, d, name, apps, admin);
        return .{ .token = r.secret, .info = r.info };
    }

    pub fn listTokens(s: *Service, a: Allocator, d: *Diag, p: Principal) ![]proto.TokenInfo {
        try requireAdmin(d, p);
        return s.st.listTokens(a);
    }

    pub fn revokeToken(s: *Service, a: Allocator, d: *Diag, p: Principal, id: []const u8) !void {
        try requireAdmin(d, p);
        return s.st.revokeToken(a, d, id);
    }
};
