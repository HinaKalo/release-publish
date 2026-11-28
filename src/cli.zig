//! The command line: `serve` runs the server; most other commands talk to a
//! running server over its HTTP API, like the Go CLI they replace (same
//! flags, same output, same exit codes).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proto = @import("proto.zig");
const flags_mod = @import("flags.zig");
const server = @import("server.zig");
const keys_mod = @import("keys.zig");
const admin_mod = @import("admin.zig");
const verify_mod = @import("verify.zig");
const Flags = flags_mod.Flags;

const default_url = "http://127.0.0.1:18790";

pub fn printErr(init: std.process.Init, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
    Io.File.stderr().writeStreamingAll(init.io, s) catch {};
}

const Out = struct {
    io: Io,
    a: Allocator,
    fn print(o: Out, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(o.a, fmt, args) catch return;
        Io.File.stdout().writeStreamingAll(o.io, s) catch {};
    }
    fn err(o: Out, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(o.a, fmt, args) catch return;
        Io.File.stderr().writeStreamingAll(o.io, s) catch {};
    }
};

const Command = struct { name: []const u8, help: []const u8 };
const commands = [_]Command{
    .{ .name = "serve", .help = "run the server" },
    .{ .name = "keys", .help = "show the trusted signing keys; `keys rotate` replaces the signing key" },
    .{ .name = "app", .help = "create | list | show | delist | relist" },
    .{ .name = "token", .help = "create | list | revoke" },
    .{ .name = "publish", .help = "upload a release" },
    .{ .name = "channel", .help = "promote | min" },
    .{ .name = "yank", .help = "withdraw a release" },
    .{ .name = "unyank", .help = "restore a withdrawn release" },
    .{ .name = "list", .help = "apps, or the releases of an app" },
    .{ .name = "stats", .help = "download and check counters" },
    .{ .name = "check", .help = "ask whether an update exists (exit 0 current, 10 update, 20 mandatory)" },
    .{ .name = "download", .help = "download and verify the current package of a channel" },
    .{ .name = "verify", .help = "check a data directory offline: signatures, sizes, checksums" },
    .{ .name = "admin", .help = "hash-password: make a RELHUB_ADMIN_PASSWORD_HASH for the web admin panel" },
    .{ .name = "healthcheck", .help = "exit 0 if the local server answers (for container health checks)" },
    .{ .name = "version", .help = "print version information" },
};

fn usage(o: Out, to_err: bool) void {
    var buf: std.ArrayList(u8) = .empty;
    const w = struct {
        fn add(b: *std.ArrayList(u8), a: Allocator, s: []const u8) void {
            b.appendSlice(a, s) catch {};
        }
    };
    w.add(&buf, o.a, "usage: relhub <command> [flags]   (relhub <command> -h for the flags)\n\n");
    for (commands) |c| {
        const line = std.fmt.allocPrint(o.a, "  {s: <9} {s}\n", .{ c.name, c.help }) catch continue;
        w.add(&buf, o.a, line);
    }
    w.add(&buf, o.a, "\nEnvironment: RELHUB_URL (default " ++ default_url ++ "), RELHUB_TOKEN, RELHUB_DATA, RELHUB_KEYS\n");
    if (to_err) o.err("{s}", .{buf.items}) else o.print("{s}", .{buf.items});
}

pub fn run(init: std.process.Init, args: []const []const u8) !u8 {
    const a = init.arena.allocator();
    const o = Out{ .io = init.io, .a = a };
    if (args.len == 0) {
        usage(o, true);
        return 2;
    }
    const cmd = args[0];
    if (std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "help")) {
        usage(o, false);
        return 0;
    }
    const rest = args[1..];
    const r = dispatch(init, o, cmd, rest) catch |err| switch (err) {
        error.ApiError, error.Usage => return 1,
        error.FlagNeedsValue => {
            o.err("relhub: flag needs an argument\n", .{});
            return 2;
        },
        else => {
            o.err("relhub: {s}\n", .{@errorName(err)});
            return 1;
        },
    };
    return r;
}

fn dispatch(init: std.process.Init, o: Out, cmd: []const u8, rest: []const []const u8) !u8 {
    const eq = std.mem.eql;
    if (eq(u8, cmd, "serve")) {
        const f = try Flags.parse(o.a, rest, &.{"listen-any"});
        if (f.help) return helpText(o, "serve", "-addr 127.0.0.1:18790 (loopback only)  -data DIR  -prefix /release  -public-url URL  -max-size 2G  -keep 5  -listen-any  -admin-password-hash HASH");
        try server.run(init, try server.fromFlags(init, &f));
        return 0;
    }
    if (eq(u8, cmd, "version")) {
        o.print("relhub (release-publish) {s}, API v{d}\n", .{ @import("build_options").version, proto.api_version });
        return 0;
    }
    if (eq(u8, cmd, "healthcheck")) return cmdHealthcheck(init, o);
    if (eq(u8, cmd, "keys")) return cmdKeys(init, o, rest);
    if (eq(u8, cmd, "app")) return cmdApp(init, o, rest);
    if (eq(u8, cmd, "token")) return cmdToken(init, o, rest);
    if (eq(u8, cmd, "publish")) return cmdPublish(init, o, rest);
    if (eq(u8, cmd, "channel")) return cmdChannel(init, o, rest);
    if (eq(u8, cmd, "yank")) return cmdYank(init, o, rest, true);
    if (eq(u8, cmd, "unyank")) return cmdYank(init, o, rest, false);
    if (eq(u8, cmd, "list")) return cmdList(init, o, rest);
    if (eq(u8, cmd, "stats")) return cmdStats(init, o, rest);
    if (eq(u8, cmd, "check")) return cmdCheck(init, o, rest);
    if (eq(u8, cmd, "download")) return cmdDownload(init, o, rest);
    if (eq(u8, cmd, "verify")) return cmdVerify(init, o, rest);
    if (eq(u8, cmd, "admin")) return cmdAdmin(init, o, rest);
    o.err("relhub: unknown command \"{s}\"\n\n", .{cmd});
    usage(o, true);
    return 2;
}

fn helpText(o: Out, name: []const u8, text: []const u8) u8 {
    o.print("usage: relhub {s} [flags]\n  {s}\n", .{ name, text });
    return 0;
}

fn fail(o: Out, comptime fmt: []const u8, args: anytype) error{Usage} {
    o.err("relhub: " ++ fmt ++ "\n", args);
    return error.Usage;
}

fn need(o: Out, f: *const Flags, names: []const []const u8) !void {
    var missing: std.ArrayList(u8) = .empty;
    for (names) |n| if (!f.has(n)) {
        if (missing.items.len > 0) try missing.appendSlice(o.a, ", ");
        try missing.append(o.a, '-');
        try missing.appendSlice(o.a, n);
    };
    if (missing.items.len > 0) return fail(o, "missing {s}", .{missing.items});
}

fn subcommand(o: Out, args: []const []const u8, what: []const u8, known: []const []const u8) ![]const u8 {
    if (args.len == 0 or args[0].len == 0 or args[0][0] == '-') return fail(o, "usage: relhub {s} {s} [flags]", .{ what, try std.mem.join(o.a, "|", known) });
    for (known) |k| if (std.mem.eql(u8, args[0], k)) return k;
    return fail(o, "unknown {s} command \"{s}\" (want {s})", .{ what, args[0], try std.mem.join(o.a, ", ", known) });
}

// ------------------------------------------------------------ HTTP client

const Conn = struct {
    init: std.process.Init,
    o: Out,
    base: []const u8,
    token: []const u8,
    keys: [][32]u8,
    client: *std.http.Client,

    const Resp = struct { status: std.http.Status, body: []u8 };

    fn fromFlags(init: std.process.Init, o: Out, f: *const Flags) !Conn {
        const env = init.environ_map;
        var base_url = f.str("url", env.get("RELHUB_URL") orelse default_url);
        if (std.mem.indexOfScalar(u8, base_url, ',')) |c| base_url = std.mem.trim(u8, base_url[0..c], " ");
        var token = f.str("token", env.get("RELHUB_TOKEN") orelse "");
        if (token.len == 0) {
            const data = f.str("data", @import("main.zig").defaultData(init));
            const p = try std.fs.path.join(o.a, &.{ data, "admin.token" });
            if (Io.Dir.cwd().readFileAlloc(init.io, p, o.a, .limited(4096))) |raw| {
                token = std.mem.trim(u8, raw, " \t\r\n");
            } else |_| {}
        }
        var keys: std.ArrayList([32]u8) = .empty;
        const kstr = f.str("keys", env.get("RELHUB_KEYS") orelse "");
        if (kstr.len > 0) {
            var it = std.mem.splitScalar(u8, kstr, ',');
            while (it.next()) |k| {
                const t = std.mem.trim(u8, k, " ");
                if (t.len == 0) continue;
                try keys.append(o.a, proto.parsePublicKey(t) orelse return fail(o, "-keys: not a base64 Ed25519 public key", .{}));
            }
        }
        const client = try o.a.create(std.http.Client);
        client.* = .{ .allocator = std.heap.smp_allocator, .io = init.io };
        return .{ .init = init, .o = o, .base = std.mem.trimEnd(u8, base_url, "/"), .token = token, .keys = keys.items, .client = client };
    }

    fn url(c: *const Conn, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(c.o.a, "{s}/{s}", .{ c.base, std.mem.trimStart(u8, path, "/") });
    }

    fn headers(c: *const Conn) std.http.Client.Request.Headers {
        var h: std.http.Client.Request.Headers = .{ .user_agent = .{ .override = "relhub-cli/2" } };
        if (c.token.len > 0) h.authorization = .{ .override = std.fmt.allocPrint(c.o.a, "Bearer {s}", .{c.token}) catch "" };
        return h;
    }

    fn call(c: *const Conn, method: std.http.Method, path: []const u8, body: ?[]const u8) !Resp {
        const uri = try std.Uri.parse(try c.url(path));
        var h = c.headers();
        if (body != null) h.content_type = .{ .override = "application/json" };
        var req = try c.client.request(method, uri, .{ .headers = h, .keep_alive = false });
        defer req.deinit();
        if (body) |b| {
            try req.sendBodyComplete(@constCast(b));
        } else {
            try req.sendBodiless();
        }
        var redirect: [4096]u8 = undefined;
        var resp = try req.receiveHead(&redirect);
        var tbuf: [8192]u8 = undefined;
        const data = try resp.reader(&tbuf).allocRemaining(c.o.a, .limited(64 << 20));
        return .{ .status = resp.head.status, .body = data };
    }

    /// Fails with the server's error (printed) unless the status is 2xx.
    fn expectOk(c: *const Conn, r: Resp) !void {
        const code = @backingInt(r.status);
        if (code >= 200 and code < 300) return;
        const parsed = std.json.parseFromSliceLeaky(struct { @"error": ?struct { code: []const u8 = "", message: []const u8 = "" } = null }, c.o.a, r.body, .{ .ignore_unknown_fields = true }) catch null;
        if (parsed) |p| if (p.@"error") |e| {
            c.o.err("relhub: {s}: {s}\n", .{ e.code, e.message });
            return error.ApiError;
        };
        c.o.err("relhub: HTTP {d}: {s}\n", .{ code, std.mem.trim(u8, r.body[0..@min(r.body.len, 300)], " \r\n") });
        return error.ApiError;
    }

    fn json(c: *const Conn, comptime T: type, method: std.http.Method, path: []const u8, body: ?[]const u8) !T {
        const r = try c.call(method, path, body);
        try c.expectOk(r);
        return std.json.parseFromSliceLeaky(T, c.o.a, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }
};

fn connFlags(o: Out, rest: []const []const u8, bools: []const []const u8) !Flags {
    return Flags.parse(o.a, rest, bools);
}

// ------------------------------------------------------------ shared views

const ChannelInfoJ = struct { versionCode: i64 = 0, versionName: []const u8 = "", size: i64 = 0, sha256: []const u8 = "", minVersionCode: i64 = 0, publishedAt: []const u8 = "", notes: []const u8 = "" };
const PlatformJ = struct { platform: []const u8 = "", channels: std.json.ArrayHashMap(ChannelInfoJ) = .{} };
const AppJ = struct { id: []const u8 = "", name: []const u8 = "", description: []const u8 = "", createdAt: []const u8 = "", platforms: []PlatformJ = &.{}, delisted: bool = false };
const ManifestJ = proto.Manifest;

fn humanBytes(a: Allocator, n: i64) []const u8 {
    const f: f64 = @floatFromInt(n);
    if (n >= 1 << 30) return std.fmt.allocPrint(a, "{d:.2} GiB", .{f / (1 << 30)}) catch "";
    if (n >= 1 << 20) return std.fmt.allocPrint(a, "{d:.1} MiB", .{f / (1 << 20)}) catch "";
    if (n >= 1 << 10) return std.fmt.allocPrint(a, "{d:.1} KiB", .{f / (1 << 10)}) catch "";
    return std.fmt.allocPrint(a, "{d} B", .{n}) catch "";
}

/// Columns padded like Go's tabwriter (padding 2).
const Table = struct {
    a: Allocator,
    rows: std.ArrayList([]const []const u8) = .empty,

    fn add(t: *Table, cols: []const []const u8) void {
        t.rows.append(t.a, t.a.dupe([]const u8, cols) catch return) catch {};
    }

    fn render(t: *Table, o: Out) void {
        var widths: [16]usize = @splat(0);
        for (t.rows.items) |r| for (r, 0..) |c, i| {
            widths[i] = @max(widths[i], std.unicode.utf8CountCodepoints(c) catch c.len);
        };
        var out: std.ArrayList(u8) = .empty;
        for (t.rows.items) |r| {
            for (r, 0..) |c, i| {
                out.appendSlice(t.a, c) catch {};
                if (i + 1 < r.len) {
                    const w = std.unicode.utf8CountCodepoints(c) catch c.len;
                    out.appendNTimes(t.a, ' ', widths[i] - w + 2) catch {};
                }
            }
            out.append(t.a, '\n') catch {};
        }
        o.print("{s}", .{out.items});
    }
};

fn sortedChannelNames(a: Allocator, p: PlatformJ) ![]const []const u8 {
    const names = try a.dupe([]const u8, p.channels.map.keys());
    std.mem.sort([]const u8, names, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    return names;
}

fn printChannels(o: Out, app: AppJ) !void {
    var t = Table{ .a = o.a };
    t.add(&.{ "PLATFORM", "CHANNEL", "VERSION", "CODE", "MIN", "SIZE", "PUBLISHED" });
    for (app.platforms) |p| {
        for (try sortedChannelNames(o.a, p)) |ch| {
            const i = p.channels.map.get(ch).?;
            t.add(&.{ p.platform, ch, i.versionName, try std.fmt.allocPrint(o.a, "{d}", .{i.versionCode}), try std.fmt.allocPrint(o.a, "{d}", .{i.minVersionCode}), humanBytes(o.a, i.size), i.publishedAt });
        }
    }
    t.render(o);
}

// ------------------------------------------------------------ commands

fn cmdKeys(init: std.process.Init, o: Out, rest: []const []const u8) !u8 {
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "rotate")) {
        const f = try connFlags(o, rest[1..], &.{});
        const data_path = f.str("data", @import("main.zig").defaultData(init));
        var data = Io.Dir.cwd().openDir(init.io, data_path, .{}) catch return fail(o, "{s} has no signing key to rotate", .{data_path});
        defer data.close(init.io);
        if (!@import("fsutil.zig").exists(data, init.io, keys_mod.signing_file)) return fail(o, "{s} has no signing key to rotate", .{data_path});
        const r = try keys_mod.rotate(data, init.io, o.a);
        const k = try keys_mod.load(data, init.io, o.a);
        var pb: [44]u8 = undefined;
        o.print("rotated {s} -> {s}\nnew public key: {s}\n", .{ &r.old, &r.new, proto.encodePublicKey(&pb, k.active) });
        o.err("The old public key stays trusted and the old seed is archived under keys/retired/.\nStart the server: it re-signs every channel manifest with the new key, and apps that pin only the old public key then reject every update offer.\n", .{});
        return 0;
    }
    const f = try connFlags(o, rest, &.{});
    const c = try Conn.fromFlags(init, o, &f);
    const info = try c.json(struct { keys: []struct { keyId: []const u8 = "", publicKey: []const u8 = "", active: bool = false } = &.{} }, .GET, "v1/info", null);
    var t = Table{ .a = o.a };
    t.add(&.{ "KEY ID", "ACTIVE", "PUBLIC KEY (base64 Ed25519)" });
    for (info.keys) |k| t.add(&.{ k.keyId, if (k.active) "true" else "false", k.publicKey });
    t.render(o);
    o.err("Pin these in your apps (relclient.WithTrustedKeys); fetching them at run time from the same server protects nothing.\n", .{});
    return 0;
}

fn cmdApp(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    const sub = try subcommand(o, args, "app", &.{ "create", "list", "show", "delist", "relist" });
    const f = try connFlags(o, args[1..], &.{});
    const c = try Conn.fromFlags(init, o, &f);
    const eq = std.mem.eql;
    if (eq(u8, sub, "create")) {
        try need(o, &f, &.{"id"});
        const body = try proto.stringifyAlloc(o.a, .{ .id = f.str("id", ""), .name = f.str("name", ""), .description = f.str("desc", "") }, false);
        const app = try c.json(AppJ, .POST, "v1/apps", body);
        o.print("created app {s} ({s})\n", .{ app.id, app.name });
    } else if (eq(u8, sub, "list")) {
        const list = try c.json(struct { apps: []AppJ = &.{} }, .GET, "v1/apps", null);
        var t = Table{ .a = o.a };
        t.add(&.{ "ID", "NAME", "OFFERS" });
        for (list.apps) |app| {
            var offers: std.ArrayList([]const u8) = .empty;
            for (app.platforms) |p| for (try sortedChannelNames(o.a, p)) |ch| {
                try offers.append(o.a, try std.fmt.allocPrint(o.a, "{s}/{s}={s}", .{ p.platform, ch, p.channels.map.get(ch).?.versionName }));
            };
            const name = if (app.delisted) try std.fmt.allocPrint(o.a, "{s} (delisted)", .{app.name}) else app.name;
            t.add(&.{ app.id, name, try std.mem.join(o.a, " ", offers.items) });
        }
        t.render(o);
    } else if (eq(u8, sub, "show")) {
        try need(o, &f, &.{"id"});
        const app = try c.json(AppJ, .GET, try std.fmt.allocPrint(o.a, "v1/apps/{s}", .{f.str("id", "")}), null);
        o.print("{s}  {s}{s}\n", .{ app.id, app.name, if (app.delisted) "  (delisted)" else "" });
        if (app.description.len > 0) o.print("{s}\n", .{app.description});
        try printChannels(o, app);
    } else {
        try need(o, &f, &.{"id"});
        const app = try c.json(AppJ, .POST, try std.fmt.allocPrint(o.a, "v1/apps/{s}/{s}", .{ f.str("id", ""), sub }), null);
        o.print("app {s} is now {s}\n", .{ app.id, if (app.delisted) "delisted" else "listed" });
    }
    return 0;
}

fn cmdToken(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    const sub = try subcommand(o, args, "token", &.{ "create", "list", "revoke" });
    const f = try connFlags(o, args[1..], &.{"admin"});
    const c = try Conn.fromFlags(init, o, &f);
    const TokenJ = struct { id: []const u8 = "", name: []const u8 = "", apps: []const []const u8 = &.{}, admin: bool = false, createdAt: []const u8 = "" };
    if (std.mem.eql(u8, sub, "create")) {
        try need(o, &f, &.{"name"});
        var apps: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, f.str("app", ""), ',');
        while (it.next()) |x| {
            const t = std.mem.trim(u8, x, " ");
            if (t.len > 0) try apps.append(o.a, t);
        }
        const body = try proto.stringifyAlloc(o.a, .{ .name = f.str("name", ""), .apps = apps.items, .admin = f.boolean("admin") }, false);
        const res = try c.json(struct { token: []const u8 = "", info: TokenJ = .{} }, .POST, "v1/tokens", body);
        o.print("{s}\n", .{res.token});
        o.err("token {s} ({s}) created; the secret above is shown only once\n", .{ res.info.id, res.info.name });
    } else if (std.mem.eql(u8, sub, "list")) {
        const res = try c.json(struct { tokens: []TokenJ = &.{} }, .GET, "v1/tokens", null);
        var t = Table{ .a = o.a };
        t.add(&.{ "ID", "NAME", "SCOPE", "CREATED" });
        for (res.tokens) |tk| t.add(&.{ tk.id, tk.name, if (tk.admin) "admin" else try std.mem.join(o.a, ",", tk.apps), tk.createdAt });
        t.render(o);
    } else {
        try need(o, &f, &.{"id"});
        const r = try c.call(.DELETE, try std.fmt.allocPrint(o.a, "v1/tokens/{s}", .{f.str("id", "")}), null);
        try c.expectOk(r);
        o.print("revoked {s}\n", .{f.str("id", "")});
    }
    return 0;
}

/// <app>-<version>-<platform><ext>, e.g. nightdesk-1.6.1-win-x64.zip.
pub fn defaultStoredName(a: Allocator, app: []const u8, version: []const u8, platform: []const u8, file: []const u8) ![]const u8 {
    const base = std.fs.path.basename(file);
    var ext = std.fs.path.extension(base);
    if (std.ascii.endsWithIgnoreCase(base, ".tar.gz")) ext = ".tar.gz";
    var clean: std.ArrayList(u8) = .empty;
    var in_run = false;
    for (version) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-') {
            try clean.append(a, ch);
            in_run = false;
        } else if (!in_run) {
            try clean.append(a, '_');
            in_run = true;
        }
    }
    const name = try std.fmt.allocPrint(a, "{s}-{s}-{s}{s}", .{ app, clean.items, platform, ext });
    return if (proto.validFileName(name)) name else "";
}

fn cmdPublish(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    const f = try connFlags(o, args, &.{ "no-channel", "force" });
    if (f.help) return helpText(o, "publish", "-app A -platform P -file PKG -version V [-code N] [-notes TEXT | -notes-file F] [-channel C | -no-channel] [-min N] [-force] [-name STORED]");
    try need(o, &f, &.{ "app", "platform", "file", "version" });
    if (f.boolean("no-channel") and f.has("channel")) return fail(o, "-channel and -no-channel exclude each other", .{});
    const app = f.str("app", "");
    const platform = f.str("platform", "");
    const file_path = f.str("file", "");
    const version = f.str("version", "");
    var notes = f.str("notes", "");
    if (f.has("notes-file")) {
        const raw = try Io.Dir.cwd().readFileAlloc(init.io, f.str("notes-file", ""), o.a, .limited(1 << 20));
        notes = std.mem.trimEnd(u8, raw, "\n");
    }
    var code = try f.int("code", 0);
    if (code == 0) {
        if (std.mem.eql(u8, platform, "android")) return fail(o, "android releases need an explicit -code: it must equal the APK's versionCode", .{});
        code = proto.versionCodeFromName(version) orelse return fail(o, "-code is missing and cannot be derived: \"{s}\" is not MAJOR.MINOR.PATCH", .{version});
    }
    var stored = f.str("name", "");
    if (stored.len == 0) stored = try defaultStoredName(o.a, app, version, platform, file_path);

    const io = init.io;
    const file = try Io.Dir.cwd().openFile(io, file_path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;

    var rnd: [12]u8 = undefined;
    @import("fsutil.zig").randomHex(io, &rnd);
    const boundary = try std.fmt.allocPrint(o.a, "relhub-{s}", .{&rnd});
    var head: std.ArrayList(u8) = .empty;
    const Field = struct {
        fn add(list: *std.ArrayList(u8), a: Allocator, b: []const u8, name: []const u8, value: []const u8) !void {
            try list.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ b, name, value });
        }
    };
    try Field.add(&head, o.a, boundary, "versionCode", try std.fmt.allocPrint(o.a, "{d}", .{code}));
    try Field.add(&head, o.a, boundary, "versionName", version);
    if (notes.len > 0) try Field.add(&head, o.a, boundary, "notes", notes);
    if (f.boolean("no-channel")) {
        try Field.add(&head, o.a, boundary, "channel", "");
    } else if (f.has("channel")) {
        try Field.add(&head, o.a, boundary, "channel", f.str("channel", ""));
    }
    if (f.has("min")) try Field.add(&head, o.a, boundary, "minVersionCode", f.str("min", "0"));
    if (f.boolean("force")) try Field.add(&head, o.a, boundary, "force", "true");
    if (stored.len > 0) try Field.add(&head, o.a, boundary, "fileName", stored);
    const upload_name = if (stored.len > 0) stored else std.fs.path.basename(file_path);
    try head.print(o.a, "--{s}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{s}\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{ boundary, upload_name });
    const tail = try std.fmt.allocPrint(o.a, "\r\n--{s}--\r\n", .{boundary});

    const c = try Conn.fromFlags(init, o, &f);
    const uri = try std.Uri.parse(try c.url(try std.fmt.allocPrint(o.a, "v1/apps/{s}/{s}/releases", .{ app, platform })));
    var h = c.headers();
    h.content_type = .{ .override = try std.fmt.allocPrint(o.a, "multipart/form-data; boundary={s}", .{boundary}) };
    var req = try c.client.request(.POST, uri, .{ .headers = h, .keep_alive = false });
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = head.items.len + size + tail.len };
    var sbuf: [64 * 1024]u8 = undefined;
    var bw = try req.sendBody(&sbuf);
    try bw.writer.writeAll(head.items);
    var chunk: [256 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (off < size) {
        const n = try file.readPositional(io, &.{chunk[0..@intCast(@min(chunk.len, size - off))]}, off);
        if (n == 0) return fail(o, "{s} shrank while uploading", .{file_path});
        try bw.writer.writeAll(chunk[0..n]);
        off += n;
    }
    try bw.writer.writeAll(tail);
    try bw.end();
    var redirect: [4096]u8 = undefined;
    var resp = try req.receiveHead(&redirect);
    var tbuf: [8192]u8 = undefined;
    const body = try resp.reader(&tbuf).allocRemaining(o.a, .limited(16 << 20));
    try c.expectOk(.{ .status = resp.head.status, .body = body });
    const res = try std.json.parseFromSliceLeaky(struct { release: proto.Release, manifest: ?ManifestJ = null }, o.a, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const offered = if (res.manifest) |m| try std.fmt.allocPrint(o.a, "offered on {s} (minimum {d})", .{ m.channel, m.minVersionCode }) else "uploaded only (not offered anywhere)";
    o.print("published {s}/{s} {s} ({d}) as {s}, {s}, sha256={s}; {s}\n", .{ app, platform, res.release.versionName, res.release.versionCode, res.release.file, humanBytes(o.a, res.release.size), res.release.sha256, offered });
    return 0;
}

fn cmdChannel(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    const sub = try subcommand(o, args, "channel", &.{ "promote", "min" });
    const f = try connFlags(o, args[1..], &.{"force"});
    const promote = std.mem.eql(u8, sub, "promote");
    try need(o, &f, if (promote) &.{ "app", "platform", "code" } else &.{ "app", "platform", "min" });
    const c = try Conn.fromFlags(init, o, &f);
    const app = f.str("app", "");
    const platform = f.str("platform", "");
    const channel = f.str("channel", proto.default_channel);
    const path = try std.fmt.allocPrint(o.a, "v1/apps/{s}/{s}/channels/{s}", .{ app, platform, channel });
    const m = if (promote) blk: {
        const body = if (f.has("min"))
            try proto.stringifyAlloc(o.a, .{ .versionCode = try f.int("code", 0), .minVersionCode = try f.int("min", 0), .force = f.boolean("force") }, false)
        else
            try proto.stringifyAlloc(o.a, .{ .versionCode = try f.int("code", 0), .force = f.boolean("force") }, false);
        break :blk try c.json(ManifestJ, .POST, path, body);
    } else try c.json(ManifestJ, .PATCH, path, try proto.stringifyAlloc(o.a, .{ .minVersionCode = try f.int("min", 0) }, false));
    o.print("{s}/{s} {s} now offers {s} ({d}), minimum {d}\n", .{ m.app, m.platform, m.channel, m.versionName, m.versionCode, m.minVersionCode });
    return 0;
}

fn cmdYank(init: std.process.Init, o: Out, args: []const []const u8, yank: bool) !u8 {
    const f = try connFlags(o, args, &.{});
    try need(o, &f, &.{ "app", "platform", "code" });
    const c = try Conn.fromFlags(init, o, &f);
    const path = try std.fmt.allocPrint(o.a, "v1/apps/{s}/{s}/releases/{d}/{s}", .{ f.str("app", ""), f.str("platform", ""), try f.int("code", 0), if (yank) "yank" else "unyank" });
    const body: ?[]const u8 = if (yank and f.has("reason")) try proto.stringifyAlloc(o.a, .{ .reason = f.str("reason", "") }, false) else null;
    const rel = try c.json(proto.Release, .POST, path, body);
    o.print("{s}/{s} {s} ({d}) is now {s}\n", .{ rel.app, rel.platform, rel.versionName, rel.versionCode, if (rel.yanked) "withdrawn" else "available" });
    return 0;
}

fn cmdList(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    const f = try connFlags(o, args, &.{"all"});
    const app = f.str("app", "");
    const platform = f.str("platform", "");
    if (app.len == 0) {
        var fwd: std.ArrayList([]const u8) = .empty;
        try fwd.append(o.a, "list");
        try fwd.appendSlice(o.a, args);
        return cmdApp(init, o, fwd.items);
    }
    const c = try Conn.fromFlags(init, o, &f);
    const a = try c.json(AppJ, .GET, try std.fmt.allocPrint(o.a, "v1/apps/{s}", .{app}), null);
    if (platform.len == 0) {
        try printChannels(o, a);
        return 0;
    }
    var offered: std.AutoArrayHashMapUnmanaged(i64, std.ArrayList([]const u8)) = .empty;
    for (a.platforms) |p| if (std.mem.eql(u8, p.platform, platform)) {
        for (p.channels.map.keys(), p.channels.map.values()) |ch, info| {
            const gop = try offered.getOrPut(o.a, info.versionCode);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(o.a, ch);
        }
    };
    var t = Table{ .a = o.a };
    t.add(&.{ "CODE", "VERSION", "SIZE", "PUBLISHED", "OFFERED ON", "STATE" });
    var before: i64 = 0;
    while (true) {
        const page = try c.json(struct { releases: []proto.Release = &.{}, next: i64 = 0 }, .GET, try std.fmt.allocPrint(o.a, "v1/apps/{s}/{s}/releases?limit=100&before={d}{s}", .{ app, platform, before, if (f.boolean("all")) "&includeYanked=1" else "" }), null);
        for (page.releases) |r| {
            var chans: []const []const u8 = &.{};
            if (offered.get(r.versionCode)) |l| chans = l.items;
            const sorted = try o.a.dupe([]const u8, chans);
            std.mem.sort([]const u8, sorted, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.less);
            const state = if (r.yanked) try std.fmt.allocPrint(o.a, "withdrawn: {s}", .{r.yankReason}) else "";
            t.add(&.{ try std.fmt.allocPrint(o.a, "{d}", .{r.versionCode}), r.versionName, humanBytes(o.a, r.size), r.publishedAt, try std.mem.join(o.a, ",", sorted), state });
        }
        if (page.next == 0) break;
        before = page.next;
    }
    t.render(o);
    return 0;
}

fn cmdStats(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    const f = try connFlags(o, args, &.{"json"});
    const c = try Conn.fromFlags(init, o, &f);
    const app = f.str("app", "");
    const path = if (app.len > 0) try std.fmt.allocPrint(o.a, "v1/stats?app={s}", .{app}) else "v1/stats";
    const r = try c.call(.GET, path, null);
    try c.expectOk(r);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, o.a, r.body, .{});
    if (f.boolean("json")) {
        o.print("{s}\n", .{try proto.stringifyAlloc(o.a, v, true)});
        return 0;
    }
    const apps = v.object.get("apps").?.object;
    const ids = try o.a.dupe([]const u8, apps.keys());
    const lessStr = struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less;
    std.mem.sort([]const u8, ids, {}, lessStr);
    for (ids) |id| {
        const plats = apps.get(id).?.object;
        const pnames = try o.a.dupe([]const u8, plats.keys());
        std.mem.sort([]const u8, pnames, {}, lessStr);
        for (pnames) |pn| {
            const ps = plats.get(pn).?.object;
            o.print("{s}/{s}\n", .{ id, pn });
            var t = Table{ .a = o.a };
            const dls = ps.get("downloads").?.object;
            var codes: std.ArrayList(i64) = .empty;
            for (dls.keys()) |k| try codes.append(o.a, std.fmt.parseInt(i64, k, 10) catch continue);
            std.mem.sort(i64, codes.items, {}, std.sort.desc(i64));
            for (codes.items) |code| {
                const dl = dls.get(try std.fmt.allocPrint(o.a, "{d}", .{code})).?.object;
                const last = if (dl.get("last")) |l| l.string else "";
                t.add(&.{ "  downloads", try std.fmt.allocPrint(o.a, "version {d}", .{code}), try std.fmt.allocPrint(o.a, "{d}", .{dl.get("count").?.integer}), try std.fmt.allocPrint(o.a, "last {s}", .{last}) });
            }
            const checks = ps.get("checks").?.object;
            const keys = try o.a.dupe([]const u8, checks.keys());
            std.mem.sort([]const u8, keys, {}, lessStr);
            for (keys) |k| t.add(&.{ "  checks from", k, try std.fmt.allocPrint(o.a, "{d}", .{checks.get(k).?.integer}), "" });
            t.render(o);
        }
    }
    if (ids.len == 0) o.print("no statistics yet\n", .{});
    return 0;
}

fn cmdCheck(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    const f = try connFlags(o, args, &.{"json"});
    try need(o, &f, &.{ "app", "platform" });
    const c = try Conn.fromFlags(init, o, &f);
    const app = f.str("app", "");
    const code = try f.int("code", 0);
    const r = try c.call(.GET, try std.fmt.allocPrint(o.a, "v1/apps/{s}/check?platform={s}&channel={s}&versionCode={d}", .{ app, f.str("platform", ""), f.str("channel", proto.default_channel), code }), null);
    try c.expectOk(r);
    const res = try std.json.parseFromSliceLeaky(struct { updateAvailable: bool = false, mandatory: bool = false, manifest: ManifestJ }, o.a, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const m = res.manifest;
    if (c.keys.len > 0) {
        var d = proto.Diag{ .arena = o.a };
        proto.verify(&m, c.keys, o.a, &d) catch return fail(o, "{s}: {s}", .{ @tagName(d.code), d.message });
    }
    const update = m.versionCode > code;
    const mandatory = update and m.minVersionCode > code;
    if (f.boolean("json")) {
        o.print("{s}\n", .{try proto.stringifyAlloc(o.a, try std.json.parseFromSliceLeaky(std.json.Value, o.a, r.body, .{}), true)});
    } else {
        if (mandatory) {
            o.print("mandatory update: {s} ({d}) -> {s} ({d})\n", .{ app, code, m.versionName, m.versionCode });
        } else if (update) {
            o.print("update available: {s} ({d}) -> {s} ({d})\n", .{ app, code, m.versionName, m.versionCode });
        } else {
            o.print("up to date: {s} ({d})\n", .{ app, code });
        }
        if (update and m.notes.len > 0) o.print("{s}\n", .{m.notes});
    }
    if (mandatory) return 20;
    if (update) return 10;
    return 0;
}

fn cmdDownload(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    const f = try connFlags(o, args, &.{});
    try need(o, &f, &.{ "app", "platform", "out" });
    const c = try Conn.fromFlags(init, o, &f);
    const io = init.io;
    const m = try c.json(ManifestJ, .GET, try std.fmt.allocPrint(o.a, "v1/apps/{s}/{s}/latest?channel={s}", .{ f.str("app", ""), f.str("platform", ""), f.str("channel", proto.default_channel) }), null);
    if (c.keys.len > 0) {
        var d = proto.Diag{ .arena = o.a };
        proto.verify(&m, c.keys, o.a, &d) catch return fail(o, "{s}: {s}", .{ @tagName(d.code), d.message });
    }
    const dest = f.str("out", "");
    const part = try std.fmt.allocPrint(o.a, "{s}.part", .{dest});
    const uri = try std.Uri.parse(try c.url(try m.downloadPath(o.a)));
    var req = try c.client.request(.GET, uri, .{ .headers = c.headers(), .keep_alive = false });
    defer req.deinit();
    try req.sendBodiless();
    var redirect: [4096]u8 = undefined;
    var resp = try req.receiveHead(&redirect);
    if (@backingInt(resp.head.status) != 200) {
        var tb: [8192]u8 = undefined;
        const body = try resp.reader(&tb).allocRemaining(o.a, .limited(1 << 20));
        try c.expectOk(.{ .status = resp.head.status, .body = body });
    }
    const out = try Io.Dir.cwd().createFile(io, part, .{});
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var total: u64 = 0;
    {
        defer out.close(io);
        var tbuf: [64 * 1024]u8 = undefined;
        const rdr = resp.reader(&tbuf);
        var chunk: [128 * 1024]u8 = undefined;
        while (true) {
            const n = try rdr.readSliceShort(&chunk);
            if (n == 0) break;
            hash.update(chunk[0..n]);
            try out.writeStreamingAll(io, chunk[0..n]);
            total += n;
            if (n < chunk.len) {
                // readSliceShort returns less only at the end of the stream.
                break;
            }
        }
        try out.sync(io);
    }
    var sum: [32]u8 = undefined;
    hash.final(&sum);
    const hex = std.fmt.bytesToHex(sum, .lower);
    if (total != @as(u64, @intCast(m.size)) or !std.mem.eql(u8, &hex, m.sha256)) {
        Io.Dir.cwd().deleteFile(io, part) catch {};
        return fail(o, "checksum: the download does not match the manifest (size {d}, expected {d})", .{ total, m.size });
    }
    try Io.Dir.cwd().rename(part, Io.Dir.cwd(), dest, io);
    o.print("{s} {s} ({d}), {s}, sha256={s} verified -> {s}\n", .{ f.str("app", ""), m.versionName, m.versionCode, humanBytes(o.a, m.size), m.sha256, dest });
    return 0;
}

fn cmdVerify(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    const f = try connFlags(o, args, &.{});
    const data_path = f.str("data", @import("main.zig").defaultData(init));
    var data = Io.Dir.cwd().openDir(init.io, data_path, .{ .iterate = true }) catch return fail(o, "{s} has no signing key", .{data_path});
    defer data.close(init.io);
    if (!@import("fsutil.zig").exists(data, init.io, keys_mod.signing_file)) return fail(o, "{s} has no signing key", .{data_path});
    const keys = try keys_mod.load(data, init.io, o.a);
    const r = try verify_mod.verifyDir(init.io, o.a, data, try keys.trusted(o.a));
    if (r.problems.len > 0) {
        for (r.problems) |p| o.print("PROBLEM {s}\n", .{p});
        o.err("relhub: {d} problem(s) in {d} release(s)\n", .{ r.problems.len, r.checked });
        return 1;
    }
    o.print("ok: {d} release(s), every signature and checksum verifies\n", .{r.checked});
    return 0;
}

/// For container health checks: is the local server answering? A degraded
/// server (503, a package missing on disk) still counts as alive.
fn cmdHealthcheck(init: std.process.Init, o: Out) !u8 {
    const addr = init.environ_map.get("RELHUB_ADDR") orelse server.default_addr;
    const colon = std.mem.lastIndexOfScalar(u8, addr, ':') orelse return 1;
    const url = try std.fmt.allocPrint(o.a, "http://127.0.0.1:{s}/healthz", .{addr[colon + 1 ..]});
    var client = std.http.Client{ .allocator = std.heap.smp_allocator, .io = init.io };
    defer client.deinit();
    var req = client.request(.GET, try std.Uri.parse(url), .{ .keep_alive = false }) catch return 1;
    defer req.deinit();
    req.sendBodiless() catch return 1;
    var redirect: [1024]u8 = undefined;
    const resp = req.receiveHead(&redirect) catch return 1;
    const status = @backingInt(resp.head.status);
    return if (status == 200 or status == 503) 0 else 1;
}

fn cmdAdmin(init: std.process.Init, o: Out, args: []const []const u8) !u8 {
    _ = try subcommand(o, args, "admin", &.{"hash-password"});
    o.err("Password (input is not hidden; the hash goes into RELHUB_ADMIN_PASSWORD_HASH): ", .{});
    var buf: [512]u8 = undefined;
    var rdr = Io.File.stdin().readerStreaming(init.io, &buf);
    const line = rdr.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.EndOfStream => rdr.interface.buffered(),
        else => return err,
    };
    const pw = std.mem.trim(u8, line, "\r\n");
    if (pw.len < 12) return fail(o, "use a password of at least 12 characters", .{});
    o.print("{s}\n", .{try admin_mod.makeHash(init.io, o.a, pw)});
    return 0;
}
