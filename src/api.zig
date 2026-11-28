//! REST handlers, shared response helpers and authentication.
const std = @import("std");
const web = @import("moon_web");
const proto = @import("proto.zig");
const service = @import("service.zig");
const state_mod = @import("state.zig");
const Context = web.Context;
const Diag = proto.Diag;
const Principal = service.Principal;
const State = state_mod.State;

pub const max_json_body = 1 << 20;
const auth_fail_delay_ms = 250;

pub fn st(ctx: *Context) *State {
    return ctx.state(State);
}

pub fn diag(ctx: *Context) Diag {
    return .{ .arena = ctx.allocator };
}

// ------------------------------------------------------------ responses

/// Writes v as JSON plus a newline, like Go's json.Encoder.
pub fn writeJson(ctx: *Context, status: std.http.Status, v: anytype) !void {
    const text = try proto.stringifyAlloc(ctx.allocator, v, false);
    const line = try std.mem.concat(ctx.allocator, u8, &.{ text, "\n" });
    try ctx.setHeader("Cache-Control", "no-store");
    ctx.bytes(status, .JSON, line);
}

pub fn writeRawJson(ctx: *Context, status: std.http.Status, text: []const u8) !void {
    const line = try std.mem.concat(ctx.allocator, u8, &.{ text, "\n" });
    try ctx.setHeader("Cache-Control", "no-store");
    ctx.bytes(status, .JSON, line);
}

pub fn writeError(ctx: *Context, d: *const Diag) void {
    writeErrorCode(ctx, d.code, d.message) catch ctx.text(.internal_server_error, "internal error");
}

pub fn writeErrorCode(ctx: *Context, code: proto.Code, message: []const u8) !void {
    switch (code) {
        .unauthorized => try ctx.setHeader("WWW-Authenticate", "Bearer realm=\"release-publish\""),
        .unavailable => try ctx.setHeader("Retry-After", "5"),
        else => {},
    }
    const msg = if (code == .internal) "internal error" else message;
    try writeJson(ctx, code.httpStatus(), .{ .@"error" = .{ .code = @tagName(code), .message = msg } });
}

/// Reports err: API errors as they are, everything else as internal.
pub fn fail(ctx: *Context, d: *Diag, err: anyerror) void {
    d.absorb(err);
    writeError(ctx, d);
}

pub fn noContent(ctx: *Context) !void {
    try ctx.setHeader("Cache-Control", "no-store");
    ctx.empty(.no_content);
}

// ------------------------------------------------------------ authentication

fn bearer(ctx: *Context) ?[]const u8 {
    const v = ctx.header("authorization") orelse return null;
    const sp = std.mem.indexOfScalar(u8, v, ' ') orelse return "";
    if (!std.ascii.eqlIgnoreCase(v[0..sp], "Bearer")) return "";
    return std.mem.trim(u8, v[sp + 1 ..], " \t");
}

/// The caller of a write: no credential is anonymous, a credential that does
/// not check out is an error (slowed down a little).
pub fn principal(ctx: *Context, d: *Diag) !Principal {
    const tok = bearer(ctx) orelse return .{};
    if (try st(ctx).svc.authenticate(ctx.allocator, tok)) |p| return p;
    std.Io.sleep(ctx.app.io, .fromMilliseconds(auth_fail_delay_ms), .awake) catch {};
    return d.fail(.unauthorized, "invalid token", .{});
}

/// The caller of a read: an invalid credential is simply anonymous.
pub fn reader(ctx: *Context) Principal {
    const tok = bearer(ctx) orelse return .{};
    return (st(ctx).svc.authenticate(ctx.allocator, tok) catch null) orelse .{};
}

// ------------------------------------------------------------ request helpers

pub fn body(ctx: *Context, d: *Diag) ![]const u8 {
    const b = ctx.body() catch return d.fail(.too_large, "request body is larger than {d} bytes", .{max_json_body});
    if (b.len > max_json_body) return d.fail(.too_large, "request body is larger than {d} bytes", .{max_json_body});
    return b;
}

pub fn decodeBody(comptime T: type, ctx: *Context, d: *Diag) !T {
    const b = try body(ctx, d);
    return std.json.parseFromSliceLeaky(T, ctx.allocator, b, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err|
        d.fail(.invalid_argument, "invalid JSON body: {s}", .{@errorName(err)});
}

pub fn query(ctx: *Context, name: []const u8) []const u8 {
    const q = ctx.request.query() catch return "";
    return q.get(name) orelse "";
}

pub fn queryInt(ctx: *Context, d: *Diag, name: []const u8, required: bool) !i64 {
    const v = query(ctx, name);
    if (v.len == 0) {
        if (required) return d.fail(.invalid_argument, "{s} is required", .{name});
        return 0;
    }
    return std.fmt.parseInt(i64, v, 10) catch d.fail(.invalid_argument, "{s} must be an integer", .{name});
}

pub fn param(ctx: *Context, name: []const u8) []const u8 {
    const raw = ctx.param(name) orelse return "";
    return (ctx.decodedParam(name) catch null) orelse raw;
}

pub fn pathCode(ctx: *Context, d: *Diag) !i64 {
    const n = std.fmt.parseInt(i64, param(ctx, "code"), 10) catch 0;
    if (n < 1) return d.fail(.invalid_argument, "versionCode in the path must be a positive integer", .{});
    return n;
}

// ------------------------------------------------------------ handlers

pub fn healthz(ctx: *Context) !void {
    const problems = try st(ctx).svc.st.health(ctx.allocator);
    try ctx.setHeader("Cache-Control", "no-store");
    if (problems.len == 0) return ctx.text(.ok, "ok\n");
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    try out.writer.writeAll("degraded\n");
    for (problems) |p| try out.writer.print("{s}\n", .{p});
    ctx.text(.service_unavailable, out.written());
}

pub fn info(ctx: *Context) !void {
    try writeJson(ctx, .ok, try st(ctx).svc.info(ctx.allocator));
}

pub fn listApps(ctx: *Context) !void {
    const apps = try st(ctx).svc.listApps(ctx.allocator, reader(ctx));
    try writeJson(ctx, .ok, .{ .apps = apps });
}

pub fn getApp(ctx: *Context) !void {
    var d = diag(ctx);
    const app = st(ctx).svc.getApp(ctx.allocator, &d, reader(ctx), param(ctx, "app")) catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, app);
}

pub fn createApp(ctx: *Context) !void {
    var d = diag(ctx);
    const res = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        const in = decodeBody(struct { id: []const u8 = "", name: []const u8 = "", description: []const u8 = "" }, ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.createApp(ctx.allocator, &d, p, in.id, in.name, in.description);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .created, res);
}

pub fn updateApp(ctx: *Context) !void {
    var d = diag(ctx);
    const res = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        const in = decodeBody(struct { name: ?[]const u8 = null, description: ?[]const u8 = null }, ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.updateApp(ctx.allocator, &d, p, param(ctx, "app"), in.name, in.description);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, res);
}

fn setListed(ctx: *Context, delist: bool) !void {
    var d = diag(ctx);
    const res = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.setDelisted(ctx.allocator, &d, p, param(ctx, "app"), delist);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, res);
}

pub fn delistApp(ctx: *Context) !void {
    return setListed(ctx, true);
}

pub fn relistApp(ctx: *Context) !void {
    return setListed(ctx, false);
}

fn checkParams(ctx: *Context, d: *Diag) !service.Service.CheckParams {
    const code = try queryInt(ctx, d, "versionCode", true);
    return .{ .app = param(ctx, "app"), .platform = query(ctx, "platform"), .channel = query(ctx, "channel"), .versionCode = code };
}

pub fn check(ctx: *Context) !void {
    var d = diag(ctx);
    const res = blk: {
        const q = checkParams(ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.check(ctx.allocator, &d, reader(ctx), q);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, res);
}

pub fn watch(ctx: *Context) !void {
    var d = diag(ctx);
    const res = blk: {
        const q = checkParams(ctx, &d) catch |err| break :blk err;
        var secs: f64 = 0;
        const w = query(ctx, "wait");
        if (w.len > 0) {
            secs = std.fmt.parseFloat(f64, w) catch -1;
            if (secs < 0 or std.math.isNan(secs)) break :blk d.fail(.invalid_argument, "wait must be a non-negative number of seconds", .{});
        }
        break :blk st(ctx).svc.wait(ctx.allocator, &d, reader(ctx), q, secs);
    } catch |err| return fail(ctx, &d, err);
    if (res) |r| return writeJson(ctx, .ok, r);
    return noContent(ctx);
}

pub fn latest(ctx: *Context) !void {
    var d = diag(ctx);
    const m = st(ctx).svc.latest(ctx.allocator, &d, reader(ctx), param(ctx, "app"), param(ctx, "platform"), query(ctx, "channel")) catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, m);
}

pub fn listReleases(ctx: *Context) !void {
    var d = diag(ctx);
    const page = blk: {
        const limit = queryInt(ctx, &d, "limit", false) catch |err| break :blk err;
        const before = queryInt(ctx, &d, "before", false) catch |err| break :blk err;
        break :blk st(ctx).svc.listReleases(ctx.allocator, &d, reader(ctx), param(ctx, "app"), param(ctx, "platform"), @min(limit, 1000), before, std.mem.eql(u8, query(ctx, "includeYanked"), "1"));
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, ReleaseList{ .releases = page.releases, .next = page.next });
}

pub const ReleaseList = struct {
    releases: []const proto.Release,
    next: i64,

    pub fn jsonStringify(r: ReleaseList, jw: anytype) !void {
        try jw.beginObject();
        try proto.field(jw, "releases", r.releases);
        if (r.next != 0) try proto.field(jw, "next", r.next);
        try jw.endObject();
    }
};

pub fn getRelease(ctx: *Context) !void {
    var d = diag(ctx);
    const rel = blk: {
        const code = pathCode(ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.getRelease(ctx.allocator, &d, reader(ctx), param(ctx, "app"), param(ctx, "platform"), code);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, rel);
}

fn yankOrRestore(ctx: *Context, withdraw: bool) !void {
    var d = diag(ctx);
    const rel = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        const code = pathCode(ctx, &d) catch |err| break :blk err;
        var reason: []const u8 = "";
        if (withdraw) {
            const raw = body(ctx, &d) catch |err| break :blk err;
            if (std.mem.trim(u8, raw, " \t\r\n").len > 0) {
                const in = decodeBody(struct { reason: []const u8 = "" }, ctx, &d) catch |err| break :blk err;
                reason = in.reason;
            }
            break :blk st(ctx).svc.yank(ctx.allocator, &d, p, param(ctx, "app"), param(ctx, "platform"), code, reason);
        }
        break :blk st(ctx).svc.unyank(ctx.allocator, &d, p, param(ctx, "app"), param(ctx, "platform"), code);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, rel);
}

pub fn yank(ctx: *Context) !void {
    return yankOrRestore(ctx, true);
}

pub fn unyank(ctx: *Context) !void {
    return yankOrRestore(ctx, false);
}

pub fn promote(ctx: *Context) !void {
    var d = diag(ctx);
    const m = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        const in = decodeBody(struct { versionCode: i64 = 0, minVersionCode: ?i64 = null, force: bool = false }, ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.promote(ctx.allocator, &d, p, param(ctx, "app"), param(ctx, "platform"), param(ctx, "channel"), in.versionCode, in.minVersionCode, in.force);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, m);
}

pub fn setMin(ctx: *Context) !void {
    var d = diag(ctx);
    const m = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        const in = decodeBody(struct { minVersionCode: i64 = 0 }, ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.setMin(ctx.allocator, &d, p, param(ctx, "app"), param(ctx, "platform"), param(ctx, "channel"), in.minVersionCode);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, m);
}

pub fn stats(ctx: *Context) !void {
    var d = diag(ctx);
    const raw = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.statsJson(ctx.allocator, &d, p, query(ctx, "app"));
    } catch |err| return fail(ctx, &d, err);
    try writeRawJson(ctx, .ok, raw);
}

pub fn createToken(ctx: *Context) !void {
    var d = diag(ctx);
    const res = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        const in = decodeBody(struct { name: []const u8 = "", apps: []const []const u8 = &.{}, admin: bool = false }, ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.createToken(ctx.allocator, &d, p, in.name, in.apps, in.admin);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .created, res);
}

pub fn listTokens(ctx: *Context) !void {
    var d = diag(ctx);
    const res = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.listTokens(ctx.allocator, &d, p);
    } catch |err| return fail(ctx, &d, err);
    try writeJson(ctx, .ok, .{ .tokens = res });
}

pub fn revokeToken(ctx: *Context) !void {
    var d = diag(ctx);
    const r: anyerror!void = blk: {
        const p = principal(ctx, &d) catch |err| break :blk err;
        break :blk st(ctx).svc.revokeToken(ctx.allocator, &d, p, param(ctx, "id"));
    };
    r catch |err| return fail(ctx, &d, err);
    try noContent(ctx);
}

pub fn notFound(ctx: *Context) !void {
    try writeErrorCode(ctx, .not_found, try std.fmt.allocPrint(ctx.allocator, "no such endpoint: {s} {s}", .{ @tagName(ctx.method()), ctx.path() }));
}

/// moon-web's own problems (405, malformed input) in the API's error shape.
pub fn onProblem(ctx: *Context, problem: web.Problem) void {
    const code: proto.Code = switch (problem.status) {
        .not_found => .not_found,
        .payload_too_large => .too_large,
        .bad_request, .unsupported_media_type, .method_not_allowed => .invalid_argument,
        else => .internal,
    };
    const msg = std.fmt.allocPrint(ctx.allocator, "{s}", .{problem.message}) catch "error";
    writeJson(ctx, problem.status, .{ .@"error" = .{ .code = @tagName(code), .message = msg } }) catch {};
}
