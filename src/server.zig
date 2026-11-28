//! `relhub serve`: opens the data directory, then serves the REST API, the
//! JSON-RPC endpoint, the download site and the admin panel.
const std = @import("std");
const builtin = @import("builtin");
const web = @import("moon_web");
const proto = @import("proto.zig");
const keys_mod = @import("keys.zig");
const store_mod = @import("store.zig");
const service = @import("service.zig");
const admin_mod = @import("admin.zig");
const mirror_mod = @import("mirror.zig");
const flags_mod = @import("flags.zig");
const state_mod = @import("state.zig");
const api = @import("api.zig");
const rpc = @import("rpc.zig");
const download = @import("download.zig");
const upload = @import("upload.zig");
const pages = @import("pages.zig");
const log = @import("log.zig");
const Context = web.Context;
const Io = std.Io;

pub const default_addr = "127.0.0.1:18790";
const stats_flush_seconds = 30;
/// Chunked request bodies are buffered by the HTTP layer; uploads that send a
/// Content-Length stream to disk and are only bound by -max-size.
const max_chunked_body = 256 << 20;

var shutdown_requested = std.atomic.Value(bool).init(false);

fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    shutdown_requested.store(true, .release);
}

pub const Options = struct {
    addr: []const u8,
    data: []const u8,
    prefix: []const u8,
    public_url: []const u8,
    max_upload: i64,
    keep: i32,
    listen_any: bool,
    admin_password: ?[]const u8,
    admin_password_hash: ?[]const u8,
};

pub fn parseAddr(addr: []const u8, listen_any: bool) !std.Io.net.IpAddress {
    const colon = std.mem.lastIndexOfScalar(u8, addr, ':') orelse return error.BadAddress;
    const host = addr[0..colon];
    const port = std.fmt.parseInt(u16, addr[colon + 1 ..], 10) catch return error.BadAddress;
    const ip = std.Io.net.IpAddress.parseIp4(if (host.len == 0) "127.0.0.1" else host, port) catch return error.BadAddress;
    if (!listen_any and ip.ip4.bytes[0] != 127) {
        log.err("refusing to listen on \"{s}\": bind a loopback address (127.0.0.1) and publish through the reverse proxy, or set RELHUB_LISTEN_ANY=1 inside a container", .{addr});
        return error.NotLoopback;
    }
    return ip;
}

/// Port 0 asks the kernel for a free port; httpz needs a concrete one.
fn concretePort(io: Io, ip: std.Io.net.IpAddress) !u16 {
    if (ip.getPort() != 0) return ip.getPort();
    var probe = ip;
    var server = try probe.listen(io, .{});
    defer server.deinit(io);
    return server.socket.address.getPort();
}

fn waitReachable(io: Io, ip: std.Io.net.IpAddress) void {
    // A refused connect costs seconds on Windows: give the listener a head start.
    Io.sleep(io, .fromMilliseconds(80), .awake) catch {};
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        var target = ip;
        if (target.ip4.bytes[0] == 0) target.ip4.bytes = .{ 127, 0, 0, 1 };
        if (target.connect(io, .{ .mode = .stream })) |s| {
            s.close(io);
            return;
        } else |_| {}
        Io.sleep(io, .fromMilliseconds(25), .awake) catch return;
    }
}

pub fn run(init: std.process.Init, opt: Options) !void {
    const io = init.io;
    const gpa = std.heap.smp_allocator;

    try Io.Dir.cwd().createDirPath(io, opt.data);
    var data = try Io.Dir.cwd().openDir(io, opt.data, .{ .iterate = true });
    defer data.close(io);

    const keys = try gpa.create(keys_mod.Keys);
    keys.* = try keys_mod.load(data, io, gpa);
    const admin_token = try keys_mod.loadAdminToken(data, io, gpa);
    const st = try store_mod.Store.open(io, gpa, data, keys, opt.keep);
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        for (try st.problemsCopy(arena.allocator())) |p| log.warn("skipped broken data", .{ .problem = p });
        var d = proto.Diag{ .arena = arena.allocator() };
        const n = st.resign(arena.allocator(), &d) catch |err| {
            log.err("re-signing after key change failed: {s}", .{@errorName(err)});
            return err;
        };
        if (n > 0) log.info("re-signed channel manifests with the current key", .{ .count = n });
    }

    const svc = try gpa.create(service.Service);
    svc.* = service.Service.init(io, st, keys, admin_token, .{ .public_url = opt.public_url, .max_upload = opt.max_upload });
    const adm = try gpa.create(admin_mod.Admin);
    adm.* = try admin_mod.Admin.init(io, gpa, opt.admin_password, opt.admin_password_hash);
    if (!adm.enabled()) log.warn("the admin panel is off: set RELHUB_ADMIN_PASSWORD_HASH (relhub admin hash-password) to enable it", .{});
    const mir = try gpa.create(mirror_mod.Mirror);
    mir.* = mirror_mod.Mirror.fromEnv(init.environ_map);
    try mir.start(io, st);

    const public_url = std.mem.trimEnd(u8, opt.public_url, "/");
    var state = state_mod.State{
        .svc = svc,
        .admin = adm,
        .mirror = mir,
        .public_url = public_url,
        .prefix = std.mem.trimEnd(u8, opt.prefix, "/"),
        .secure_cookies = std.mem.startsWith(u8, public_url, "https://"),
        .version = @import("build_options").version,
    };

    var ip = try parseAddr(opt.addr, opt.listen_any);
    ip.ip4.port = try concretePort(io, ip);

    const app = try web.App.init(io, gpa, .{
        .address = .{ .ip = ip },
        .thread_pool = .{ .count = 160, .backlog = 1024, .buffer_size = 16 * 1024 },
        // Bodies larger than a pool buffer are allocated per request; without
        // these limits httpz would preallocate max_body_size per thread.
        .workers = .{ .large_buffer_count = 8, .large_buffer_size = 256 * 1024 },
        .request = .{
            .lazy_read_size = api.max_json_body + 1,
            .max_body_size = max_chunked_body,
            .max_header_count = 48,
            .max_query_count = 32,
        },
        .response = .{ .max_header_count = 32 },
        .timeout = .{ .request_count = 10_000 },
    });
    defer app.deinit();
    try app.setState(&state);
    try app.use(middleware);
    try app.onNotFound(api.notFound);
    try app.onError(api.onProblem);
    pages.hashAssets();
    try routes(app, "");
    try pages.assetRoutes(app, "");
    if (state.prefix.len > 0) {
        try routes(app, state.prefix);
        try pages.assetRoutes(app, state.prefix);
    }

    if (builtin.os.tag != .windows) {
        const act = std.posix.Sigaction{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(std.posix.SIG.TERM, &act, null);
        std.posix.sigaction(std.posix.SIG.INT, &act, null);
    }

    const thread = try app.listenInNewThread();
    _ = thread;
    waitReachable(io, ip);
    var abuf: [32]u8 = undefined;
    const shown = try std.fmt.bufPrint(&abuf, "{d}.{d}.{d}.{d}:{d}", .{ ip.ip4.bytes[0], ip.ip4.bytes[1], ip.ip4.bytes[2], ip.ip4.bytes[3], ip.ip4.port });
    var kid = keys.active_id;
    log.info("listening", .{ .addr = shown, .data = opt.data, .keyId = &kid, .prefix = opt.prefix, .publicURL = public_url, .version = state.version });

    var ticks: usize = 0;
    while (!shutdown_requested.load(.acquire)) {
        Io.sleep(io, .fromMilliseconds(500), .awake) catch break;
        ticks += 1;
        if (ticks % (stats_flush_seconds * 2) == 0) st.flushStats() catch |err| log.err("flushing statistics failed: {s}", .{@errorName(err)});
    }
    st.flushStats() catch |err| log.err("flushing statistics failed: {s}", .{@errorName(err)});
    log.info("stopped", .{});
    std.process.exit(0);
}

fn routes(app: *web.App, prefix: []const u8) !void {
    const g = try app.group(if (prefix.len == 0) "/" else prefix, &.{});
    try g.get("/healthz", api.healthz);
    try g.get("/v1/info", api.info);
    try g.get("/v1/keys", api.info);
    try g.get("/v1/apps", api.listApps);
    try g.post("/v1/apps", api.createApp);
    try g.get("/v1/apps/:app", api.getApp);
    try g.patch("/v1/apps/:app", api.updateApp);
    try g.post("/v1/apps/:app/delist", api.delistApp);
    try g.post("/v1/apps/:app/relist", api.relistApp);
    try g.get("/v1/apps/:app/check", api.check);
    try g.get("/v1/apps/:app/watch", api.watch);
    try g.get("/v1/apps/:app/:platform/latest", api.latest);
    try g.get("/v1/apps/:app/:platform/latest/download", download.latest);
    try g.get("/v1/apps/:app/:platform/releases", api.listReleases);
    try g.post("/v1/apps/:app/:platform/releases", upload.publish);
    try g.get("/v1/apps/:app/:platform/releases/:code", api.getRelease);
    try g.get("/v1/apps/:app/:platform/releases/:code/download", download.release);
    try g.post("/v1/apps/:app/:platform/releases/:code/yank", api.yank);
    try g.post("/v1/apps/:app/:platform/releases/:code/unyank", api.unyank);
    try g.post("/v1/apps/:app/:platform/channels/:channel", api.promote);
    try g.patch("/v1/apps/:app/:platform/channels/:channel", api.setMin);
    try g.get("/v1/stats", api.stats);
    try g.get("/v1/tokens", api.listTokens);
    try g.post("/v1/tokens", api.createToken);
    try g.delete("/v1/tokens/:id", api.revokeToken);
    try g.post("/v1/rpc", rpc.serve);
    try pages.routes(g);
}

fn middleware(ctx: *Context, next: web.Next) !void {
    const io = ctx.app.io;
    const start = Io.Clock.awake.now(io).toMilliseconds();
    try ctx.setHeader("X-Content-Type-Options", "nosniff");
    try ctx.setHeader("Referrer-Policy", "no-referrer");
    defer {
        const path = ctx.path();
        if (!std.mem.endsWith(u8, path, "/healthz")) {
            log.info("request", .{ .method = @tagName(ctx.method()), .path = path, .status = ctx.response.status, .ms = Io.Clock.awake.now(io).toMilliseconds() - start });
        }
    }
    try next.run(ctx);
}

pub fn fromFlags(init: std.process.Init, f: *const flags_mod.Flags) !Options {
    const env = init.environ_map;
    const max = f.str("max-size", env.get("RELHUB_MAX_SIZE") orelse "2G");
    return .{
        .addr = f.str("addr", env.get("RELHUB_ADDR") orelse default_addr),
        .data = f.str("data", @import("main.zig").defaultData(init)),
        .prefix = f.str("prefix", env.get("RELHUB_PREFIX") orelse ""),
        .public_url = f.str("public-url", env.get("RELHUB_PUBLIC_URL") orelse ""),
        .max_upload = flags_mod.parseSize(max) catch {
            log.err("-max-size: \"{s}\" is not a size between 1 byte and 16 GiB (examples: 512M, 2G)", .{max});
            return error.BadSize;
        },
        .keep = @intCast(try f.int("keep", store_mod.default_keep)),
        .listen_any = f.boolean("listen-any") or std.mem.eql(u8, env.get("RELHUB_LISTEN_ANY") orelse "", "1"),
        .admin_password = env.get("RELHUB_ADMIN_PASSWORD"),
        .admin_password_hash = if (f.has("admin-password-hash")) f.str("admin-password-hash", "") else env.get("RELHUB_ADMIN_PASSWORD_HASH"),
    };
}
