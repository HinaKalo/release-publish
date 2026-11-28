//! Apps, releases and channels as plain files, mirrored in memory. The files
//! are the source of truth and keep the layout of the Go server, so an
//! existing data directory is used as it is:
//!
//!   apps/<app>/app.json
//!   apps/<app>/<platform>/releases/<versionCode>/{release.json, <file>}
//!   apps/<app>/<platform>/channels/<channel>.json   (signed manifest + history)
//!   stats.json   tokens.json
//!
//! One mutex serialises every change; readers copy what they need into their
//! own allocator while holding it, so a response never points into state that
//! a later change frees.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const proto = @import("proto.zig");
const fsutil = @import("fsutil.zig");
const keys_mod = @import("keys.zig");
const Diag = proto.Diag;
const Release = proto.Release;
const Manifest = proto.Manifest;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const default_keep = 5;
const max_history = 50;
const max_check_keys = 1000;
const max_json_file = 4 << 20;

pub const ChannelEvent = struct {
    at: []const u8,
    action: []const u8,
    versionCode: i64,
    minVersionCode: i64 = 0,
};

pub const ChannelState = struct {
    manifest: Manifest,
    history: []const ChannelEvent = &.{},

    fn clone(c: ChannelState, a: Allocator) !ChannelState {
        const h = try a.alloc(ChannelEvent, c.history.len);
        for (h, c.history) |*o, e| o.* = .{ .at = try a.dupe(u8, e.at), .action = try a.dupe(u8, e.action), .versionCode = e.versionCode, .minVersionCode = e.minVersionCode };
        return .{ .manifest = try c.manifest.clone(a), .history = h };
    }

    pub fn jsonStringify(c: ChannelState, jw: anytype) !void {
        try jw.beginObject();
        try proto.field(jw, "manifest", c.manifest);
        if (c.history.len > 0) try proto.field(jw, "history", c.history);
        try jw.endObject();
    }
};

pub const AppFile = struct {
    id: []const u8,
    name: []const u8,
    description: []const u8 = "",
    createdAt: []const u8,
    delisted: bool = false,
    delistedAt: []const u8 = "",
    icon: []const u8 = "",

    fn clone(f: AppFile, a: Allocator) !AppFile {
        var c = f;
        inline for (.{ "id", "name", "description", "createdAt", "delistedAt", "icon" }) |n| @field(c, n) = try a.dupe(u8, @field(f, n));
        return c;
    }

    pub fn jsonStringify(f: AppFile, jw: anytype) !void {
        try jw.beginObject();
        try proto.field(jw, "id", f.id);
        try proto.field(jw, "name", f.name);
        if (f.description.len > 0) try proto.field(jw, "description", f.description);
        try proto.field(jw, "createdAt", f.createdAt);
        if (f.delisted) try proto.field(jw, "delisted", true);
        if (f.delistedAt.len > 0) try proto.field(jw, "delistedAt", f.delistedAt);
        if (f.icon.len > 0) try proto.field(jw, "icon", f.icon);
        try jw.endObject();
    }
};

/// A value that owns every byte it points to.
fn Box(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        v: T,
        const Self = @This();

        fn create(gpa: Allocator, v: T) !*Self {
            const self = try gpa.create(Self);
            self.arena = .init(gpa);
            errdefer {
                self.arena.deinit();
                gpa.destroy(self);
            }
            self.v = try v.clone(self.arena.allocator());
            return self;
        }

        fn destroy(self: *Self, gpa: Allocator) void {
            self.arena.deinit();
            gpa.destroy(self);
        }
    };
}

const PlatformState = struct {
    releases: std.AutoArrayHashMapUnmanaged(i64, *Box(Release)) = .empty,
    channels: std.StringArrayHashMapUnmanaged(*Box(ChannelState)) = .empty,
    max_code: i64 = 0,
};

const AppState = struct {
    file: *Box(AppFile),
    platforms: std.StringArrayHashMapUnmanaged(*PlatformState) = .empty,
};

const DownloadStat = struct { count: i64 = 0, last: [20]u8 = undefined, last_len: u8 = 0 };
const PlatformStats = struct {
    downloads: std.AutoArrayHashMapUnmanaged(i64, DownloadStat) = .empty,
    checks: std.StringArrayHashMapUnmanaged(i64) = .empty,
};

const TokenRecord = struct {
    id: []const u8,
    name: []const u8,
    apps: []const []const u8 = &.{},
    admin: bool = false,
    createdAt: []const u8,
    hash: []const u8,

    fn clone(t: TokenRecord, a: Allocator) !TokenRecord {
        const apps = try a.alloc([]const u8, t.apps.len);
        for (apps, t.apps) |*o, s| o.* = try a.dupe(u8, s);
        return .{ .id = try a.dupe(u8, t.id), .name = try a.dupe(u8, t.name), .apps = apps, .admin = t.admin, .createdAt = try a.dupe(u8, t.createdAt), .hash = try a.dupe(u8, t.hash) };
    }

    fn info(t: TokenRecord) proto.TokenInfo {
        return .{ .id = t.id, .name = t.name, .apps = t.apps, .admin = t.admin, .createdAt = t.createdAt };
    }

    pub fn jsonStringify(t: TokenRecord, jw: anytype) !void {
        try jw.beginObject();
        try proto.field(jw, "id", t.id);
        try proto.field(jw, "name", t.name);
        if (t.apps.len > 0) try proto.field(jw, "apps", t.apps);
        if (t.admin) try proto.field(jw, "admin", true);
        try proto.field(jw, "createdAt", t.createdAt);
        try proto.field(jw, "hash", t.hash);
        try jw.endObject();
    }
};

/// Who is looking: decides whether delisted apps are visible.
pub const Viewer = struct {
    admin: bool = false,
    apps: []const []const u8 = &.{},

    pub fn sees(v: Viewer, app: []const u8) bool {
        if (v.admin) return true;
        for (v.apps) |x| if (std.mem.eql(u8, x, app)) return true;
        return false;
    }
};

pub const Store = struct {
    io: Io,
    gpa: Allocator,
    data: Dir,
    keys: *const keys_mod.Keys,
    keep: i32,

    mu: Io.Mutex = .init,
    apps: std.StringArrayHashMapUnmanaged(*AppState) = .empty,
    problems: std.ArrayList([]const u8) = .empty,
    /// Bumped after every committed change; long polls watch it.
    generation: std.atomic.Value(u64) = .init(0),

    stats_mu: Io.Mutex = .init,
    stats: std.StringArrayHashMapUnmanaged(std.StringArrayHashMapUnmanaged(*PlatformStats)) = .empty,
    stats_dirty: bool = false,

    tok_mu: Io.Mutex = .init,
    tokens: std.ArrayList(*Box(TokenRecord)) = .empty,

    pub fn open(io: Io, gpa: Allocator, data: Dir, keys: *const keys_mod.Keys, keep: i32) !*Store {
        const s = try gpa.create(Store);
        s.* = .{ .io = io, .gpa = gpa, .data = data, .keys = keys, .keep = if (keep == 0) default_keep else keep };
        try data.createDirPath(io, "apps");
        try s.loadAll();
        fsutil.cleanTemp(data, io, gpa, "apps");
        try s.loadStats();
        try s.loadTokens();
        return s;
    }

    fn lock(s: *Store) void {
        s.mu.lockUncancelable(s.io);
    }
    fn unlock(s: *Store) void {
        s.mu.unlock(s.io);
    }
    fn notify(s: *Store) void {
        _ = s.generation.fetchAdd(1, .release);
    }

    fn problem(s: *Store, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(s.gpa, fmt, args) catch return;
        s.problems.append(s.gpa, msg) catch {};
    }

    // ------------------------------------------------------------ loading

    fn loadAll(s: *Store) !void {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const entries = try fsutil.listDir(s.data, s.io, a, "apps");
        for (entries) |e| {
            if (e.kind != .dir or !proto.validAppId(e.name)) continue;
            s.loadApp(a, e.name) catch |err| s.problem("app {s}: {s}", .{ e.name, @errorName(err) });
        }
    }

    fn parse(comptime T: type, a: Allocator, raw: []const u8) !T {
        return std.json.parseFromSliceLeaky(T, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    fn loadApp(s: *Store, a: Allocator, id: []const u8) !void {
        const raw = fsutil.readFileAlloc(s.data, s.io, a, try path(a, &.{ "apps", id, "app.json" }), max_json_file) catch {
            s.problem("app {s}: unreadable app.json", .{id});
            return;
        };
        const af = parse(AppFile, a, raw) catch {
            s.problem("app {s}: unreadable app.json", .{id});
            return;
        };
        if (!std.mem.eql(u8, af.id, id)) {
            s.problem("app {s}: unreadable app.json", .{id});
            return;
        }
        const st = try s.gpa.create(AppState);
        st.* = .{ .file = try Box(AppFile).create(s.gpa, af) };
        try s.apps.put(s.gpa, st.file.v.id, st);
        const entries = try fsutil.listDir(s.data, s.io, a, try path(a, &.{ "apps", id }));
        for (entries) |e| {
            if (e.kind != .dir or !proto.validPlatform(e.name)) continue;
            if (try s.loadPlatform(a, id, e.name)) |ps| {
                try st.platforms.put(s.gpa, try s.gpa.dupe(u8, e.name), ps);
            }
        }
    }

    fn loadPlatform(s: *Store, a: Allocator, app: []const u8, platform: []const u8) !?*PlatformState {
        const ps = try s.gpa.create(PlatformState);
        ps.* = .{};
        var d = Diag{ .arena = a };
        const rdir = try path(a, &.{ "apps", app, platform, "releases" });
        for (try fsutil.listDir(s.data, s.io, a, rdir)) |e| {
            const code = std.fmt.parseInt(i64, e.name, 10) catch continue;
            if (e.kind != .dir or code < 1) continue;
            const raw = fsutil.readFileAlloc(s.data, s.io, a, try path(a, &.{ rdir, e.name, "release.json" }), max_json_file) catch {
                s.problem("{s}/{s}/{d}: unreadable release.json", .{ app, platform, code });
                continue;
            };
            const rel = parse(Release, a, raw) catch {
                s.problem("{s}/{s}/{d}: unreadable release.json", .{ app, platform, code });
                continue;
            };
            rel.validate(&d) catch {
                s.problem("{s}/{s}/{d}: release.json does not match its location", .{ app, platform, code });
                continue;
            };
            if (!std.mem.eql(u8, rel.app, app) or !std.mem.eql(u8, rel.platform, platform) or rel.versionCode != code) {
                s.problem("{s}/{s}/{d}: release.json does not match its location", .{ app, platform, code });
                continue;
            }
            try ps.releases.put(s.gpa, code, try Box(Release).create(s.gpa, rel));
            ps.max_code = @max(ps.max_code, code);
        }
        const cdir = try path(a, &.{ "apps", app, platform, "channels" });
        for (try fsutil.listDir(s.data, s.io, a, cdir)) |e| {
            if (!std.mem.endsWith(u8, e.name, ".json")) continue;
            const name = e.name[0 .. e.name.len - 5];
            if (!proto.validChannel(name)) continue;
            const raw = fsutil.readFileAlloc(s.data, s.io, a, try path(a, &.{ cdir, e.name }), max_json_file) catch {
                s.problem("{s}/{s} channel {s}: unreadable", .{ app, platform, name });
                continue;
            };
            const cs = parse(ChannelState, a, raw) catch {
                s.problem("{s}/{s} channel {s}: unreadable", .{ app, platform, name });
                continue;
            };
            const m = cs.manifest;
            m.validate(&d) catch {
                s.problem("{s}/{s} channel {s}: manifest does not match its location", .{ app, platform, name });
                continue;
            };
            if (!std.mem.eql(u8, m.app, app) or !std.mem.eql(u8, m.platform, platform) or !std.mem.eql(u8, m.channel, name)) {
                s.problem("{s}/{s} channel {s}: manifest does not match its location", .{ app, platform, name });
                continue;
            }
            if (ps.releases.get(m.versionCode) == null) {
                s.problem("{s}/{s} channel {s}: points at missing release {d}", .{ app, platform, name, m.versionCode });
                continue;
            }
            const box = try Box(ChannelState).create(s.gpa, cs);
            try ps.channels.put(s.gpa, box.v.manifest.channel, box);
        }
        if (ps.releases.count() == 0) {
            ps.channels.deinit(s.gpa);
            s.gpa.destroy(ps);
            return null;
        }
        return ps;
    }

    pub fn problemsCopy(s: *Store, a: Allocator) ![]const []const u8 {
        s.lock();
        defer s.unlock();
        const out = try a.alloc([]const u8, s.problems.items.len);
        for (out, s.problems.items) |*o, p| o.* = try a.dupe(u8, p);
        return out;
    }

    // ------------------------------------------------------------ paths

    pub fn path(a: Allocator, parts: []const []const u8) ![]u8 {
        return std.mem.join(a, "/", parts);
    }

    pub fn releaseDir(a: Allocator, app: []const u8, platform: []const u8, code: i64) ![]u8 {
        return std.fmt.allocPrint(a, "apps/{s}/{s}/releases/{d}", .{ app, platform, code });
    }

    fn channelPath(a: Allocator, app: []const u8, platform: []const u8, channel: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "apps/{s}/{s}/channels/{s}.json", .{ app, platform, channel });
    }

    // ------------------------------------------------------------ apps

    fn appView(a: Allocator, st: *AppState, show_listing: bool) !proto.App {
        const f = st.file.v;
        var plats = try a.alloc(proto.PlatformInfo, st.platforms.count());
        for (st.platforms.keys(), st.platforms.values(), 0..) |pname, ps, i| {
            var chans = try a.alloc(proto.NamedChannel, ps.channels.count());
            for (ps.channels.keys(), ps.channels.values(), 0..) |cname, cs, j| {
                const m = try cs.v.manifest.clone(a);
                chans[j] = .{ .name = try a.dupe(u8, cname), .info = proto.ChannelInfo.fromManifest(m) };
            }
            std.mem.sort(proto.NamedChannel, chans, {}, struct {
                fn less(_: void, x: proto.NamedChannel, y: proto.NamedChannel) bool {
                    return std.mem.order(u8, x.name, y.name) == .lt;
                }
            }.less);
            plats[i] = .{ .platform = try a.dupe(u8, pname), .channels = chans };
        }
        std.mem.sort(proto.PlatformInfo, plats, {}, struct {
            fn less(_: void, x: proto.PlatformInfo, y: proto.PlatformInfo) bool {
                return std.mem.order(u8, x.platform, y.platform) == .lt;
            }
        }.less);
        const c = try f.clone(a);
        return .{ .id = c.id, .name = c.name, .description = c.description, .createdAt = c.createdAt, .platforms = plats, .delisted = c.delisted, .delistedAt = c.delistedAt, .show_listing = show_listing };
    }

    /// Every app the viewer may see, by id.
    pub fn listApps(s: *Store, a: Allocator, viewer: Viewer) ![]proto.App {
        s.lock();
        defer s.unlock();
        var out: std.ArrayList(proto.App) = .empty;
        for (s.apps.values()) |st| {
            if (st.file.v.delisted and !viewer.sees(st.file.v.id)) continue;
            try out.append(a, try appView(a, st, viewer.sees(st.file.v.id)));
        }
        std.mem.sort(proto.App, out.items, {}, struct {
            fn less(_: void, x: proto.App, y: proto.App) bool {
                return std.mem.order(u8, x.id, y.id) == .lt;
            }
        }.less);
        return out.items;
    }

    /// One app; a delisted app only for a viewer who may see it.
    pub fn getApp(s: *Store, a: Allocator, d: *Diag, id: []const u8, viewer: Viewer) !proto.App {
        s.lock();
        defer s.unlock();
        const st = try s.appLocked(d, id, viewer);
        return appView(a, st, viewer.sees(id));
    }

    fn appLocked(s: *Store, d: *Diag, id: []const u8, viewer: Viewer) !*AppState {
        const st = s.apps.get(id) orelse return notFoundApp(d, id);
        if (st.file.v.delisted and !viewer.sees(id)) return delisted(d, id);
        return st;
    }

    pub fn createApp(s: *Store, a: Allocator, d: *Diag, id: []const u8, name_in: []const u8, description: []const u8) !proto.App {
        if (!proto.validAppId(id)) return d.fail(.invalid_argument, "app id must match ^[a-z][a-z0-9-]{{1,31}}$", .{});
        var name = std.mem.trim(u8, name_in, " \t\r\n");
        if (name.len == 0) name = id;
        try proto.checkText(d, "name", name, 80, false);
        try proto.checkText(d, "description", description, 500, true);
        s.lock();
        defer s.unlock();
        if (s.apps.get(id) != null) return d.fail(.conflict, "app \"{s}\" already exists", .{id});
        const af = AppFile{ .id = id, .name = name, .description = description, .createdAt = try proto.nowString(s.io, a) };
        try fsutil.writeJsonAtomic(s.data, s.io, a, try path(a, &.{ "apps", id, "app.json" }), af, 0o644);
        const st = try s.gpa.create(AppState);
        st.* = .{ .file = try Box(AppFile).create(s.gpa, af) };
        try s.apps.put(s.gpa, st.file.v.id, st);
        s.notify();
        return appView(a, st, true);
    }

    pub fn updateApp(s: *Store, a: Allocator, d: *Diag, id: []const u8, name: ?[]const u8, description: ?[]const u8) !proto.App {
        s.lock();
        defer s.unlock();
        const st = s.apps.get(id) orelse return notFoundApp(d, id);
        var af = st.file.v;
        if (name) |n| {
            af.name = std.mem.trim(u8, n, " \t\r\n");
            try proto.checkText(d, "name", af.name, 80, false);
        }
        if (description) |desc| {
            af.description = desc;
            try proto.checkText(d, "description", desc, 500, true);
        }
        return s.replaceAppFile(a, st, af);
    }

    /// Hides (or shows again) a whole app from anonymous callers.
    pub fn setDelisted(s: *Store, a: Allocator, d: *Diag, id: []const u8, on: bool) !proto.App {
        s.lock();
        defer s.unlock();
        const st = s.apps.get(id) orelse return notFoundApp(d, id);
        var af = st.file.v;
        if (af.delisted == on) return appView(a, st, true);
        af.delisted = on;
        af.delistedAt = if (on) try proto.nowString(s.io, a) else "";
        return s.replaceAppFile(a, st, af);
    }

    fn replaceAppFile(s: *Store, a: Allocator, st: *AppState, af: AppFile) !proto.App {
        try fsutil.writeJsonAtomic(s.data, s.io, a, try path(a, &.{ "apps", af.id, "app.json" }), af, 0o644);
        const fresh = try Box(AppFile).create(s.gpa, af);
        // The map key points into the old box: swap it to the new one first.
        const old = st.file;
        const idx = s.apps.getIndex(old.v.id).?;
        s.apps.keys()[idx] = fresh.v.id;
        st.file = fresh;
        old.destroy(s.gpa);
        s.notify();
        return appView(a, st, true);
    }

    /// Whether the app exists and is delisted (null: no such app).
    pub fn isDelisted(s: *Store, id: []const u8) ?bool {
        s.lock();
        defer s.unlock();
        const st = s.apps.get(id) orelse return null;
        return st.file.v.delisted;
    }

    // ------------------------------------------------------------ reading releases

    fn platformLocked(s: *Store, d: *Diag, app: []const u8, platform: []const u8, viewer: Viewer) !*PlatformState {
        const st = try s.appLocked(d, app, viewer);
        return st.platforms.get(platform) orelse d.fail(.not_found, "app \"{s}\" has no releases for platform \"{s}\"", .{ app, platform });
    }

    pub fn channelManifest(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, ch: []const u8, viewer: Viewer) !Manifest {
        s.lock();
        defer s.unlock();
        const ps = try s.platformLocked(d, app, platform, viewer);
        const cs = ps.channels.get(ch) orelse return d.fail(.not_found, "no release published on channel \"{s}\" of {s}/{s}", .{ ch, app, platform });
        return cs.v.manifest.clone(a);
    }

    pub fn history(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, ch: []const u8, viewer: Viewer) ![]ChannelEvent {
        s.lock();
        defer s.unlock();
        const ps = try s.platformLocked(d, app, platform, viewer);
        const cs = ps.channels.get(ch) orelse return d.fail(.not_found, "no such channel \"{s}\"", .{ch});
        return @constCast((try cs.v.clone(a)).history);
    }

    pub fn release(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, code: i64, viewer: Viewer) !Release {
        s.lock();
        defer s.unlock();
        const ps = try s.platformLocked(d, app, platform, viewer);
        const r = ps.releases.get(code) orelse return d.fail(.not_found, "{s}/{s} has no release {d}", .{ app, platform, code });
        return r.v.clone(a);
    }

    /// A release and the data-relative path of its package; withdrawn releases
    /// are not downloadable.
    pub const ReleaseFile = struct { rel: Release, path: []const u8 };

    pub fn releaseFile(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, code: i64, viewer: Viewer) !ReleaseFile {
        const r = try s.release(a, d, app, platform, code, viewer);
        if (r.yanked) return d.fail(.not_found, "release {d} was withdrawn", .{code});
        return .{ .rel = r, .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ try releaseDir(a, app, platform, code), r.file }) };
    }

    pub const ReleasePage = struct { releases: []Release, next: i64 };

    /// A platform's releases, newest first.
    pub fn releases(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, limit_in: i64, before: i64, include_yanked: bool, viewer: Viewer) !ReleasePage {
        s.lock();
        defer s.unlock();
        const ps = try s.platformLocked(d, app, platform, viewer);
        var limit: usize = if (limit_in <= 0) 50 else @intCast(@min(limit_in, 200));
        _ = &limit;
        var codes: std.ArrayList(i64) = .empty;
        for (ps.releases.keys(), ps.releases.values()) |c, r| {
            if ((before == 0 or c < before) and (include_yanked or !r.v.yanked)) try codes.append(a, c);
        }
        std.mem.sort(i64, codes.items, {}, std.sort.desc(i64));
        var list: std.ArrayList(Release) = .empty;
        var next: i64 = 0;
        for (codes.items, 0..) |c, i| {
            if (i == limit) {
                next = codes.items[i - 1];
                break;
            }
            try list.append(a, try ps.releases.get(c).?.v.clone(a));
        }
        return .{ .releases = list.items, .next = next };
    }

    // ------------------------------------------------------------ publishing

    pub const Upload = struct {
        app: []const u8,
        platform: []const u8,
        code: i64,
        /// Data-relative staging directory.
        dir: []const u8,
        file: []const u8 = "",
        size: i64 = 0,
        sha256: [64]u8 = undefined,
        finished: bool = false,
    };

    fn checkNewCodeLocked(s: *Store, d: *Diag, app: []const u8, platform: []const u8, code: i64) !void {
        const st = s.apps.get(app) orelse return notFoundApp(d, app);
        if (st.platforms.get(platform)) |ps| {
            if (code <= ps.max_code) return d.fail(.conflict, "versionCode {d} is not higher than the published {d}", .{ code, ps.max_code });
        }
    }

    /// Checks that the release could be published and opens a staging directory.
    pub fn beginUpload(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, code: i64) !Upload {
        if (!proto.validAppId(app)) return d.fail(.invalid_argument, "bad app id \"{s}\"", .{app});
        if (!proto.validPlatform(platform)) return d.fail(.invalid_argument, "bad platform \"{s}\"", .{platform});
        if (code < 1) return d.fail(.invalid_argument, "versionCode must be positive", .{});
        {
            s.lock();
            defer s.unlock();
            try s.checkNewCodeLocked(d, app, platform, code);
        }
        var rnd: [12]u8 = undefined;
        fsutil.randomHex(s.io, &rnd);
        const dir = try std.fmt.allocPrint(a, "apps/{s}/{s}/{s}{s}", .{ app, platform, fsutil.tmp_prefix, &rnd });
        try s.data.createDirPath(s.io, dir);
        return .{ .app = app, .platform = platform, .code = code, .dir = dir };
    }

    /// Opens the package file inside the staging directory for writing.
    pub fn createStaged(s: *Store, a: Allocator, d: *Diag, up: *Upload, name: []const u8) !Io.File {
        if (!proto.validFileName(name)) return d.fail(.invalid_argument, "bad file name \"{s}\"", .{name});
        if (up.file.len > 0) return d.fail(.invalid_argument, "a release has exactly one file", .{});
        up.file = name;
        return s.data.createFile(s.io, try path(a, &.{ up.dir, name }), .{ .exclusive = true, .permissions = fsutil.perm(0o644) });
    }

    pub fn abort(s: *Store, up: *Upload) void {
        if (up.finished) return;
        up.finished = true;
        s.data.deleteTree(s.io, up.dir) catch {};
    }

    pub const CommitInput = struct {
        versionName: []const u8,
        notes: []const u8 = "",
        channel: []const u8 = "",
        minVersionCode: i64 = 0,
        force: bool = false,
    };

    pub const Committed = struct { release: Release, manifest: ?Manifest };

    fn buildManifest(s: *Store, a: Allocator, d: *Diag, rel: Release, ch: []const u8, min_code: i64) !Manifest {
        var m = Manifest{ .app = rel.app, .platform = rel.platform, .channel = ch, .versionCode = rel.versionCode, .versionName = rel.versionName, .file = rel.file, .size = rel.size, .sha256 = rel.sha256, .minVersionCode = min_code, .notes = rel.notes, .publishedAt = rel.publishedAt };
        try proto.sign(&m, s.keys.pair, a, d);
        return m;
    }

    fn appendHistory(a: Allocator, h: []const ChannelEvent, ev: ChannelEvent) ![]ChannelEvent {
        var list: std.ArrayList(ChannelEvent) = .empty;
        try list.appendSlice(a, h);
        try list.append(a, ev);
        if (list.items.len > max_history) return list.items[list.items.len - max_history ..];
        return list.items;
    }

    /// Makes a staged upload a release and, with a channel, offers it there.
    pub fn commit(s: *Store, a: Allocator, d: *Diag, up: *Upload, in: CommitInput) !Committed {
        if (up.file.len == 0) return d.fail(.invalid_argument, "no package was uploaded", .{});
        if (in.channel.len > 0 and !proto.validChannel(in.channel)) return d.fail(.invalid_argument, "bad channel \"{s}\"", .{in.channel});
        if (in.minVersionCode < 0) return d.fail(.invalid_argument, "minVersionCode must not be negative", .{});
        const now = try proto.nowString(s.io, a);
        const rel = Release{ .app = up.app, .platform = up.platform, .versionCode = up.code, .versionName = in.versionName, .file = up.file, .size = up.size, .sha256 = try a.dupe(u8, &up.sha256), .notes = in.notes, .publishedAt = now };
        try rel.validate(d);

        s.lock();
        defer s.unlock();
        try s.checkNewCodeLocked(d, up.app, up.platform, up.code);
        const st = s.apps.get(up.app).?;
        const existing = st.platforms.get(up.platform);

        var cs: ?ChannelState = null;
        if (in.channel.len > 0) {
            var min_code: i64 = 0;
            var hist: []const ChannelEvent = &.{};
            if (existing) |ps| if (ps.channels.get(in.channel)) |old| {
                min_code = old.v.manifest.minVersionCode;
                hist = old.v.history;
            };
            if (in.minVersionCode > 0) min_code = in.minVersionCode;
            if (in.force) min_code = rel.versionCode;
            const m = try s.buildManifest(a, d, rel, in.channel, min_code);
            cs = .{ .manifest = m, .history = try appendHistory(a, hist, .{ .at = now, .action = "publish", .versionCode = rel.versionCode, .minVersionCode = min_code }) };
        }

        try fsutil.writeJsonAtomic(s.data, s.io, a, try path(a, &.{ up.dir, "release.json" }), rel, 0o644);
        const final = try releaseDir(a, up.app, up.platform, up.code);
        try s.data.createDirPath(s.io, try std.fmt.allocPrint(a, "apps/{s}/{s}/releases", .{ up.app, up.platform }));
        if (fsutil.exists(s.data, s.io, final)) return d.fail(.conflict, "release {d} already exists", .{up.code});
        try s.data.rename(up.dir, s.data, final, s.io);
        up.finished = true;
        if (cs) |c| {
            fsutil.writeJsonAtomic(s.data, s.io, a, try channelPath(a, up.app, up.platform, in.channel), c, 0o644) catch |err| {
                s.data.deleteTree(s.io, final) catch {};
                return err;
            };
        }

        const ps = existing orelse blk: {
            const p = try s.gpa.create(PlatformState);
            p.* = .{};
            try st.platforms.put(s.gpa, try s.gpa.dupe(u8, up.platform), p);
            break :blk p;
        };
        try ps.releases.put(s.gpa, rel.versionCode, try Box(Release).create(s.gpa, rel));
        ps.max_code = rel.versionCode;
        var manifest: ?Manifest = null;
        if (cs) |c| {
            try s.putChannelLocked(ps, c);
            manifest = c.manifest;
        }
        s.pruneLocked(a, up.app, up.platform, ps, s.keep);
        s.notify();
        return .{ .release = rel, .manifest = manifest };
    }

    fn putChannelLocked(s: *Store, ps: *PlatformState, c: ChannelState) !void {
        const box = try Box(ChannelState).create(s.gpa, c);
        if (ps.channels.getIndex(c.manifest.channel)) |idx| {
            const old = ps.channels.values()[idx];
            ps.channels.keys()[idx] = box.v.manifest.channel;
            ps.channels.values()[idx] = box;
            old.destroy(s.gpa);
        } else {
            try ps.channels.put(s.gpa, box.v.manifest.channel, box);
        }
    }

    // ------------------------------------------------------------ channels

    /// Points a channel at an existing release (also a lower one, to roll back).
    pub fn promote(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, ch: []const u8, code: i64, min_override: ?i64, force: bool) !Manifest {
        if (!proto.validChannel(ch)) return d.fail(.invalid_argument, "bad channel \"{s}\"", .{ch});
        s.lock();
        defer s.unlock();
        const ps = try s.platformLocked(d, app, platform, .{ .admin = true });
        const rel = ps.releases.get(code) orelse return d.fail(.not_found, "{s}/{s} has no release {d}", .{ app, platform, code });
        if (rel.v.yanked) return d.fail(.conflict, "release {d} was withdrawn", .{code});
        var min_code: i64 = 0;
        var hist: []const ChannelEvent = &.{};
        if (ps.channels.get(ch)) |old| {
            min_code = old.v.manifest.minVersionCode;
            hist = old.v.history;
        }
        if (min_override) |m| {
            if (m < 0) return d.fail(.invalid_argument, "minVersionCode must not be negative", .{});
            min_code = m;
        }
        if (force) min_code = code;
        if (min_code > code) {
            if (min_override != null) return d.fail(.invalid_argument, "minVersionCode {d} is above the release {d}", .{ min_code, code });
            min_code = code;
        }
        return s.setChannelLocked(a, d, app, platform, ch, ps, rel.v, min_code, "promote", hist);
    }

    pub fn setMin(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, ch: []const u8, min_code: i64) !Manifest {
        s.lock();
        defer s.unlock();
        const ps = try s.platformLocked(d, app, platform, .{ .admin = true });
        const cs = ps.channels.get(ch) orelse return d.fail(.not_found, "no release published on channel \"{s}\" of {s}/{s}", .{ ch, app, platform });
        if (min_code < 0 or min_code > cs.v.manifest.versionCode)
            return d.fail(.invalid_argument, "minVersionCode must be between 0 and the channel's versionCode {d}", .{cs.v.manifest.versionCode});
        const rel = ps.releases.get(cs.v.manifest.versionCode).?;
        return s.setChannelLocked(a, d, app, platform, ch, ps, rel.v, min_code, "min", cs.v.history);
    }

    fn setChannelLocked(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, ch: []const u8, ps: *PlatformState, rel: Release, min_code: i64, action: []const u8, hist: []const ChannelEvent) !Manifest {
        const m = try s.buildManifest(a, d, try rel.clone(a), try a.dupe(u8, ch), min_code);
        const cs = ChannelState{ .manifest = m, .history = try appendHistory(a, hist, .{ .at = try proto.nowString(s.io, a), .action = action, .versionCode = rel.versionCode, .minVersionCode = min_code }) };
        try fsutil.writeJsonAtomic(s.data, s.io, a, try channelPath(a, app, platform, ch), cs, 0o644);
        try s.putChannelLocked(ps, cs);
        s.notify();
        return m;
    }

    /// Re-signs every channel manifest signed by another key than the active one.
    pub fn resign(s: *Store, a: Allocator, d: *Diag) !usize {
        s.lock();
        defer s.unlock();
        var n: usize = 0;
        for (s.apps.keys(), s.apps.values()) |app, st| {
            for (st.platforms.keys(), st.platforms.values()) |platform, ps| {
                const names = try a.dupe([]const u8, ps.channels.keys());
                for (names) |ch_ref| {
                    const ch = try a.dupe(u8, ch_ref);
                    const cs = ps.channels.get(ch).?;
                    if (std.mem.eql(u8, cs.v.manifest.keyId, &s.keys.active_id)) continue;
                    const rel = ps.releases.get(cs.v.manifest.versionCode).?;
                    _ = try s.setChannelLocked(a, d, app, platform, ch, ps, rel.v, cs.v.manifest.minVersionCode, "resign", cs.v.history);
                    n += 1;
                }
            }
        }
        return n;
    }

    // ------------------------------------------------------------ yank

    pub fn yank(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, code: i64, reason: []const u8) !Release {
        try proto.checkText(d, "reason", reason, 200, true);
        s.lock();
        defer s.unlock();
        const ps = try s.platformLocked(d, app, platform, .{ .admin = true });
        const rel = ps.releases.get(code) orelse return d.fail(.not_found, "{s}/{s} has no release {d}", .{ app, platform, code });
        var live: std.ArrayList([]const u8) = .empty;
        for (ps.channels.keys(), ps.channels.values()) |name, cs| {
            if (cs.v.manifest.versionCode == code) try live.append(a, name);
        }
        if (live.items.len > 0) {
            std.mem.sort([]const u8, live.items, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.less);
            return d.fail(.conflict, "channel {s} still offers release {d}: promote another release first", .{ try std.mem.join(a, ", ", live.items), code });
        }
        return s.setYankLocked(a, app, platform, ps, rel, true, reason);
    }

    pub fn unyank(s: *Store, a: Allocator, d: *Diag, app: []const u8, platform: []const u8, code: i64) !Release {
        s.lock();
        defer s.unlock();
        const ps = try s.platformLocked(d, app, platform, .{ .admin = true });
        const rel = ps.releases.get(code) orelse return d.fail(.not_found, "{s}/{s} has no release {d}", .{ app, platform, code });
        return s.setYankLocked(a, app, platform, ps, rel, false, "");
    }

    fn setYankLocked(s: *Store, a: Allocator, app: []const u8, platform: []const u8, ps: *PlatformState, rel: *Box(Release), yanked: bool, reason: []const u8) !Release {
        var updated = try rel.v.clone(a);
        updated.yanked = yanked;
        updated.yankReason = reason;
        try fsutil.writeJsonAtomic(s.data, s.io, a, try path(a, &.{ try releaseDir(a, app, platform, rel.v.versionCode), "release.json" }), updated, 0o644);
        const fresh = try Box(Release).create(s.gpa, updated);
        try ps.releases.put(s.gpa, updated.versionCode, fresh);
        rel.destroy(s.gpa);
        s.notify();
        return updated;
    }

    // ------------------------------------------------------------ pruning

    fn pruneLocked(s: *Store, a: Allocator, app: []const u8, platform: []const u8, ps: *PlatformState, keep_in: i32) void {
        if (keep_in < 0) return;
        const keep: usize = @intCast(@max(keep_in, 1));
        var codes: std.ArrayList(i64) = .empty;
        codes.appendSlice(a, ps.releases.keys()) catch return;
        std.mem.sort(i64, codes.items, {}, std.sort.desc(i64));
        for (codes.items, 0..) |c, i| {
            if (i < keep) continue;
            var offered = false;
            for (ps.channels.values()) |cs| if (cs.v.manifest.versionCode == c) {
                offered = true;
            };
            if (offered) continue;
            const dir = releaseDir(a, app, platform, c) catch continue;
            s.data.deleteTree(s.io, dir) catch continue;
            if (ps.releases.fetchSwapRemove(c)) |kv| kv.value.destroy(s.gpa);
        }
    }

    pub const Target = struct { sha256: []const u8, file: []const u8, size: u64, published_at: []const u8, path: []const u8 };

    /// The packages channels currently offer, for apps that are listed.
    pub fn channelTargets(s: *Store, a: Allocator) ![]Target {
        s.lock();
        defer s.unlock();
        var out: std.ArrayList(Target) = .empty;
        for (s.apps.keys(), s.apps.values()) |id, st| {
            if (st.file.v.delisted) continue;
            for (st.platforms.keys(), st.platforms.values()) |pn, ps| {
                for (ps.channels.values()) |cs| {
                    const m = cs.v.manifest;
                    try out.append(a, .{
                        .sha256 = try a.dupe(u8, m.sha256),
                        .file = try a.dupe(u8, m.file),
                        .size = @intCast(m.size),
                        .published_at = try a.dupe(u8, m.publishedAt),
                        .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ try releaseDir(a, id, pn, m.versionCode), m.file }),
                    });
                }
            }
        }
        return out.items;
    }

    // ------------------------------------------------------------ health

    /// Every package a channel offers must exist with the announced size.
    pub fn health(s: *Store, a: Allocator) ![]const []const u8 {
        s.lock();
        defer s.unlock();
        var out: std.ArrayList([]const u8) = .empty;
        for (s.problems.items) |p| try out.append(a, try a.dupe(u8, p));
        for (s.apps.keys(), s.apps.values()) |id, st| {
            for (st.platforms.keys(), st.platforms.values()) |pn, ps| {
                for (ps.channels.keys(), ps.channels.values()) |cn, cs| {
                    const m = cs.v.manifest;
                    const p = try std.fmt.allocPrint(a, "{s}/{s}", .{ try releaseDir(a, id, pn, m.versionCode), m.file });
                    const ok = if (s.data.statFile(s.io, p, .{ .follow_symlinks = false })) |stt| stt.kind == .file and stt.size == @as(u64, @intCast(m.size)) else |_| false;
                    if (!ok) try out.append(a, try std.fmt.allocPrint(a, "{s}/{s} channel {s}: package {s} is missing or has the wrong size", .{ id, pn, cn, m.file }));
                }
            }
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        return out.items;
    }

    // ------------------------------------------------------------ statistics

    fn loadStats(s: *Store) !void {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const raw = fsutil.readFileAlloc(s.data, s.io, a, "stats.json", 64 << 20) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return error.BadStatsJson;
        const apps = (root.object.get("apps") orelse return).object;
        for (apps.keys(), apps.values()) |app, plats| {
            if (plats != .object) continue;
            for (plats.object.keys(), plats.object.values()) |platform, pv| {
                if (pv != .object) continue;
                const ps = try s.platformStatsLocked(app, platform);
                if (pv.object.get("downloads")) |dl| if (dl == .object) {
                    for (dl.object.keys(), dl.object.values()) |k, v| {
                        const code = std.fmt.parseInt(i64, k, 10) catch continue;
                        if (v != .object) continue;
                        var st = DownloadStat{};
                        if (v.object.get("count")) |c| if (c == .integer) {
                            st.count = c.integer;
                        };
                        if (v.object.get("last")) |l| if (l == .string and l.string.len <= 20) {
                            @memcpy(st.last[0..l.string.len], l.string);
                            st.last_len = @intCast(l.string.len);
                        };
                        try ps.downloads.put(s.gpa, code, st);
                    }
                };
                if (pv.object.get("checks")) |ck| if (ck == .object) {
                    for (ck.object.keys(), ck.object.values()) |k, v| {
                        if (v != .integer) continue;
                        try ps.checks.put(s.gpa, try s.gpa.dupe(u8, k), v.integer);
                    }
                };
            }
        }
    }

    fn platformStatsLocked(s: *Store, app: []const u8, platform: []const u8) !*PlatformStats {
        const plats = blk: {
            if (s.stats.getPtr(app)) |p| break :blk p;
            try s.stats.put(s.gpa, try s.gpa.dupe(u8, app), .empty);
            break :blk s.stats.getPtr(app).?;
        };
        if (plats.get(platform)) |ps| return ps;
        const ps = try s.gpa.create(PlatformStats);
        ps.* = .{};
        try plats.put(s.gpa, try s.gpa.dupe(u8, platform), ps);
        return ps;
    }

    pub fn recordDownload(s: *Store, app: []const u8, platform: []const u8, code: i64) void {
        s.stats_mu.lockUncancelable(s.io);
        defer s.stats_mu.unlock(s.io);
        const ps = s.platformStatsLocked(app, platform) catch return;
        const gop = ps.downloads.getOrPut(s.gpa, code) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.count += 1;
        const t = proto.formatTime(&gop.value_ptr.last, proto.nowSeconds(s.io));
        gop.value_ptr.last_len = @intCast(t.len);
        s.stats_dirty = true;
    }

    pub fn recordCheck(s: *Store, app: []const u8, platform: []const u8, ch: []const u8, client_code: i64) void {
        var kbuf: [64]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "{s}/{d}", .{ ch, client_code }) catch return;
        s.stats_mu.lockUncancelable(s.io);
        defer s.stats_mu.unlock(s.io);
        const ps = s.platformStatsLocked(app, platform) catch return;
        if (ps.checks.getPtr(key)) |v| {
            v.* += 1;
        } else {
            if (ps.checks.count() >= max_check_keys) return;
            const k = s.gpa.dupe(u8, key) catch return;
            ps.checks.put(s.gpa, k, 1) catch return;
        }
        s.stats_dirty = true;
    }

    pub const StatsView = struct {
        store: *Store,
        app: []const u8,

        /// Written while the caller holds stats_mu (see writeStats).
        pub fn jsonStringify(v: StatsView, jw: anytype) !void {
            const s = v.store;
            try jw.beginObject();
            try jw.objectField("apps");
            try jw.beginObject();
            for (s.stats.keys(), s.stats.values()) |app, plats| {
                if (v.app.len > 0 and !std.mem.eql(u8, app, v.app)) continue;
                try jw.objectField(app);
                try jw.beginObject();
                for (plats.keys(), plats.values()) |pn, ps| {
                    try jw.objectField(pn);
                    try jw.beginObject();
                    try jw.objectField("downloads");
                    try jw.beginObject();
                    for (ps.downloads.keys(), ps.downloads.values()) |code, dl| {
                        var kb: [24]u8 = undefined;
                        try jw.objectField(std.fmt.bufPrint(&kb, "{d}", .{code}) catch unreachable);
                        try jw.beginObject();
                        try proto.field(jw, "count", dl.count);
                        if (dl.last_len > 0) try proto.field(jw, "last", dl.last[0..dl.last_len]);
                        try jw.endObject();
                    }
                    try jw.endObject();
                    try jw.objectField("checks");
                    try jw.beginObject();
                    for (ps.checks.keys(), ps.checks.values()) |k, n| try proto.field(jw, k, n);
                    try jw.endObject();
                    try jw.endObject();
                }
                try jw.endObject();
            }
            try jw.endObject();
            try jw.endObject();
        }
    };

    /// The statistics of one app (or all) as JSON.
    pub fn statsJson(s: *Store, a: Allocator, app: []const u8, pretty: bool) ![]u8 {
        s.stats_mu.lockUncancelable(s.io);
        defer s.stats_mu.unlock(s.io);
        return proto.stringifyAlloc(a, StatsView{ .store = s, .app = app }, pretty);
    }

    /// Total downloads per app (for the pages).
    pub fn downloadTotals(s: *Store, a: Allocator) !std.StringArrayHashMapUnmanaged(i64) {
        s.stats_mu.lockUncancelable(s.io);
        defer s.stats_mu.unlock(s.io);
        var out: std.StringArrayHashMapUnmanaged(i64) = .empty;
        for (s.stats.keys(), s.stats.values()) |app, plats| {
            var total: i64 = 0;
            for (plats.values()) |ps| for (ps.downloads.values()) |dl| {
                total += dl.count;
            };
            try out.put(a, try a.dupe(u8, app), total);
        }
        return out;
    }

    pub fn flushStats(s: *Store) !void {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        s.stats_mu.lockUncancelable(s.io);
        defer s.stats_mu.unlock(s.io);
        if (!s.stats_dirty) return;
        const body = try proto.stringifyAlloc(arena.allocator(), StatsView{ .store = s, .app = "" }, true);
        const line = try std.mem.concat(arena.allocator(), u8, &.{ body, "\n" });
        try fsutil.writeFileAtomic(s.data, s.io, "stats.json", line, 0o644);
        s.stats_dirty = false;
    }

    // ------------------------------------------------------------ tokens

    fn loadTokens(s: *Store) !void {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const raw = fsutil.readFileAlloc(s.data, s.io, a, "tokens.json", max_json_file) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const f = parse(struct { tokens: []TokenRecord = &.{} }, a, raw) catch return error.BadTokensJson;
        for (f.tokens) |t| try s.tokens.append(s.gpa, try Box(TokenRecord).create(s.gpa, t));
    }

    fn saveTokensLocked(s: *Store, a: Allocator) !void {
        const list = try a.alloc(TokenRecord, s.tokens.items.len);
        for (list, s.tokens.items) |*o, t| o.* = t.v;
        std.mem.sort(TokenRecord, list, {}, tokenLess);
        try fsutil.writeJsonAtomic(s.data, s.io, a, "tokens.json", struct {
            tokens: []TokenRecord,
        }{ .tokens = list }, 0o600);
    }

    fn tokenLess(_: void, x: TokenRecord, y: TokenRecord) bool {
        return switch (std.mem.order(u8, x.createdAt, y.createdAt)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, x.id, y.id) == .lt,
        };
    }

    pub fn hashToken(secret: []const u8) [64]u8 {
        var sum: [32]u8 = undefined;
        Sha256.hash(secret, &sum, .{});
        return std.fmt.bytesToHex(sum, .lower);
    }

    pub fn createToken(s: *Store, a: Allocator, d: *Diag, name: []const u8, apps_in: []const []const u8, admin: bool) !struct { secret: []const u8, info: proto.TokenInfo } {
        try proto.checkText(d, "name", name, 64, false);
        if (admin == (apps_in.len > 0)) return d.fail(.invalid_argument, "a token is either admin or limited to a list of apps", .{});
        const apps = try a.dupe([]const u8, apps_in);
        std.mem.sort([]const u8, apps, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        {
            s.lock();
            defer s.unlock();
            for (apps, 0..) |id, i| {
                if (s.apps.get(id) == null) return notFoundApp(d, id);
                if (i > 0 and std.mem.eql(u8, apps[i - 1], id)) return d.fail(.invalid_argument, "app \"{s}\" listed twice", .{id});
            }
        }
        var rnd: [32]u8 = undefined;
        try s.io.randomSecure(&rnd);
        var enc: [43]u8 = undefined;
        const secret = try std.fmt.allocPrint(a, "rl_{s}", .{std.base64.url_safe_no_pad.Encoder.encode(&enc, &rnd)});
        const hash = hashToken(secret);
        const rec = TokenRecord{ .id = try a.dupe(u8, hash[0..12]), .name = name, .apps = apps, .admin = admin, .createdAt = try proto.nowString(s.io, a), .hash = try a.dupe(u8, &hash) };
        s.tok_mu.lockUncancelable(s.io);
        defer s.tok_mu.unlock(s.io);
        const box = try Box(TokenRecord).create(s.gpa, rec);
        try s.tokens.append(s.gpa, box);
        s.saveTokensLocked(a) catch |err| {
            _ = s.tokens.pop();
            box.destroy(s.gpa);
            return err;
        };
        return .{ .secret = secret, .info = rec.info() };
    }

    pub fn listTokens(s: *Store, a: Allocator) ![]proto.TokenInfo {
        s.tok_mu.lockUncancelable(s.io);
        defer s.tok_mu.unlock(s.io);
        const recs = try a.alloc(TokenRecord, s.tokens.items.len);
        for (recs, s.tokens.items) |*o, t| o.* = try t.v.clone(a);
        std.mem.sort(TokenRecord, recs, {}, tokenLess);
        const out = try a.alloc(proto.TokenInfo, recs.len);
        for (out, recs) |*o, r| o.* = r.info();
        return out;
    }

    pub fn revokeToken(s: *Store, a: Allocator, d: *Diag, id: []const u8) !void {
        s.tok_mu.lockUncancelable(s.io);
        defer s.tok_mu.unlock(s.io);
        for (s.tokens.items, 0..) |t, i| {
            if (!std.mem.eql(u8, t.v.id, id)) continue;
            _ = s.tokens.orderedRemove(i);
            s.saveTokensLocked(a) catch |err| {
                s.tokens.insert(s.gpa, i, t) catch {};
                return err;
            };
            t.destroy(s.gpa);
            return;
        }
        return d.fail(.not_found, "no token \"{s}\"", .{id});
    }

    /// Resolves a secret into a principal copied into a.
    pub fn lookupToken(s: *Store, a: Allocator, secret: []const u8) !?proto.TokenInfo {
        const hash = hashToken(secret);
        s.tok_mu.lockUncancelable(s.io);
        defer s.tok_mu.unlock(s.io);
        for (s.tokens.items) |t| {
            if (std.crypto.timing_safe.eql([64]u8, t.v.hash[0..64].*, hash)) {
                const c = try t.v.clone(a);
                return c.info();
            }
        }
        return null;
    }
};

pub fn notFoundApp(d: *Diag, id: []const u8) error{Api} {
    return d.fail(.not_found, "app \"{s}\" does not exist", .{id});
}

pub fn delisted(d: *Diag, id: []const u8) error{Api} {
    return d.fail(.app_delisted, "应用 \"{s}\" 已下架，请联系管理员上架 (app \"{s}\" has been delisted; contact the administrator)", .{ id, id });
}
