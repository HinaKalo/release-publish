//! JSON-RPC 2.0 over POST /v1/rpc. Every method is a thin adapter onto the
//! service function its REST twin calls.
const std = @import("std");
const web = @import("moon_web");
const proto = @import("proto.zig");
const api = @import("api.zig");
const service = @import("service.zig");
const Context = web.Context;
const Diag = proto.Diag;
const Principal = service.Principal;
const Value = std.json.Value;

const max_batch = 32;

const MethodInfo = struct { name: []const u8, auth: []const u8, doc: []const u8, params: []const u8 };

/// rpc.discover, sorted by name.
const methods = [_]MethodInfo{
    .{ .name = "app.create", .auth = "admin", .doc = "Register an app.", .params = "relproto.CreateAppParams" },
    .{ .name = "app.delist", .auth = "admin", .doc = "Delist an app: hidden from the public, checks and downloads fail with app_delisted; its tokens can still publish.", .params = "relproto.AppRef" },
    .{ .name = "app.get", .auth = "public", .doc = "One app.", .params = "relproto.AppRef" },
    .{ .name = "app.list", .auth = "public", .doc = "All apps with what each platform offers per channel.", .params = "server.none" },
    .{ .name = "app.relist", .auth = "admin", .doc = "Put a delisted app back.", .params = "relproto.AppRef" },
    .{ .name = "app.update", .auth = "admin", .doc = "Change an app's name or description.", .params = "relproto.UpdateAppParams" },
    .{ .name = "channel.promote", .auth = "app", .doc = "Point a channel at an existing release (also to roll back).", .params = "relproto.PromoteParams" },
    .{ .name = "channel.setMin", .auth = "app", .doc = "Set the minimum version of a channel; older clients must update.", .params = "relproto.SetMinParams" },
    .{ .name = "release.get", .auth = "public", .doc = "One release record.", .params = "relproto.ReleaseRef" },
    .{ .name = "release.latest", .auth = "public", .doc = "The signed manifest a channel currently offers.", .params = "relproto.LatestParams" },
    .{ .name = "release.list", .auth = "public", .doc = "A platform's releases, newest first, paged with before/next.", .params = "relproto.ListReleasesParams" },
    .{ .name = "release.unyank", .auth = "app", .doc = "Restore a withdrawn release.", .params = "relproto.YankParams" },
    .{ .name = "release.yank", .auth = "app", .doc = "Withdraw a release.", .params = "relproto.YankParams" },
    .{ .name = "rpc.discover", .auth = "public", .doc = "This list: every method with its auth level and params type.", .params = "server.none" },
    .{ .name = "server.info", .auth = "public", .doc = "Server name, API version and the trusted signing keys.", .params = "server.none" },
    .{ .name = "stats.get", .auth = "app", .doc = "Download and check counters; without app only for admin tokens.", .params = "relproto.StatsParams" },
    .{ .name = "token.create", .auth = "admin", .doc = "Issue an API token; the secret is returned once.", .params = "relproto.CreateTokenParams" },
    .{ .name = "token.list", .auth = "admin", .doc = "List issued tokens (without secrets).", .params = "server.none" },
    .{ .name = "token.revoke", .auth = "admin", .doc = "Delete a token.", .params = "relproto.TokenRef" },
    .{ .name = "update.check", .auth = "public", .doc = "Is there a newer release than versionCode on the channel? Returns the signed manifest either way.", .params = "relproto.CheckParams" },
    .{ .name = "update.wait", .auth = "public", .doc = "Long poll (at most 50 s): returns a check result as soon as a newer release is offered, null on timeout.", .params = "relproto.WaitParams" },
};

fn paramsType(name: []const u8) []const u8 {
    for (methods) |m| if (std.mem.eql(u8, m.name, name)) return m.params;
    return "";
}

/// Decodes params into T; absent or null params give T's defaults.
fn params(comptime T: type, a: std.mem.Allocator, d: *Diag, method: []const u8, raw: ?Value) !T {
    const v = raw orelse return std.json.parseFromSliceLeaky(T, a, "{}", .{});
    if (v == .null) return std.json.parseFromSliceLeaky(T, a, "{}", .{});
    return std.json.parseFromValueLeaky(T, a, v, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err|
        d.fail(.invalid_argument, "invalid params (expected {s} as a JSON object): {s}", .{ paramsType(method), @errorName(err) });
}

const Outcome = union(enum) { ok: []const u8, err: void };

/// Calls one method and returns its result as JSON text.
fn call(ctx: *Context, a: std.mem.Allocator, d: *Diag, p: Principal, method: []const u8, raw: ?Value) ![]const u8 {
    const svc = api.st(ctx).svc;
    const eq = std.mem.eql;
    const J = struct {
        fn enc(al: std.mem.Allocator, v: anytype) ![]const u8 {
            return proto.stringifyAlloc(al, v, false);
        }
    };
    if (eq(u8, method, "server.info")) return J.enc(a, try svc.info(a));
    if (eq(u8, method, "rpc.discover")) return J.enc(a, methods);
    if (eq(u8, method, "app.list")) return J.enc(a, .{ .apps = try svc.listApps(a, p) });
    if (eq(u8, method, "app.get")) {
        const q = try params(struct { app: []const u8 = "" }, a, d, method, raw);
        return J.enc(a, try svc.getApp(a, d, p, q.app));
    }
    if (eq(u8, method, "update.check")) {
        const q = try params(service.Service.CheckParams, a, d, method, raw);
        return J.enc(a, try svc.check(a, d, p, q));
    }
    if (eq(u8, method, "update.wait")) {
        const q = try params(struct { app: []const u8 = "", platform: []const u8 = "", channel: []const u8 = "", versionCode: i64 = 0, waitSeconds: f64 = 0 }, a, d, method, raw);
        const r = try svc.wait(a, d, p, .{ .app = q.app, .platform = q.platform, .channel = q.channel, .versionCode = q.versionCode }, q.waitSeconds);
        if (r) |res| return J.enc(a, res);
        return "null";
    }
    if (eq(u8, method, "release.latest")) {
        const q = try params(struct { app: []const u8 = "", platform: []const u8 = "", channel: []const u8 = "" }, a, d, method, raw);
        return J.enc(a, try svc.latest(a, d, p, q.app, q.platform, q.channel));
    }
    if (eq(u8, method, "release.get")) {
        const q = try params(struct { app: []const u8 = "", platform: []const u8 = "", versionCode: i64 = 0 }, a, d, method, raw);
        return J.enc(a, try svc.getRelease(a, d, p, q.app, q.platform, q.versionCode));
    }
    if (eq(u8, method, "release.list")) {
        const q = try params(struct { app: []const u8 = "", platform: []const u8 = "", limit: i64 = 0, before: i64 = 0, includeYanked: bool = false }, a, d, method, raw);
        const page = try svc.listReleases(a, d, p, q.app, q.platform, q.limit, q.before, q.includeYanked);
        return J.enc(a, api.ReleaseList{ .releases = page.releases, .next = page.next });
    }
    if (eq(u8, method, "app.create")) {
        const q = try params(struct { id: []const u8 = "", name: []const u8 = "", description: []const u8 = "" }, a, d, method, raw);
        return J.enc(a, try svc.createApp(a, d, p, q.id, q.name, q.description));
    }
    if (eq(u8, method, "app.update")) {
        const q = try params(struct { app: []const u8 = "", name: ?[]const u8 = null, description: ?[]const u8 = null }, a, d, method, raw);
        return J.enc(a, try svc.updateApp(a, d, p, q.app, q.name, q.description));
    }
    if (eq(u8, method, "app.delist") or eq(u8, method, "app.relist")) {
        const q = try params(struct { app: []const u8 = "" }, a, d, method, raw);
        return J.enc(a, try svc.setDelisted(a, d, p, q.app, eq(u8, method, "app.delist")));
    }
    if (eq(u8, method, "token.create")) {
        const q = try params(struct { name: []const u8 = "", apps: []const []const u8 = &.{}, admin: bool = false }, a, d, method, raw);
        return J.enc(a, try svc.createToken(a, d, p, q.name, q.apps, q.admin));
    }
    if (eq(u8, method, "token.list")) return J.enc(a, .{ .tokens = try svc.listTokens(a, d, p) });
    if (eq(u8, method, "token.revoke")) {
        const q = try params(struct { id: []const u8 = "" }, a, d, method, raw);
        try svc.revokeToken(a, d, p, q.id);
        return "{}";
    }
    if (eq(u8, method, "channel.promote")) {
        const q = try params(struct { app: []const u8 = "", platform: []const u8 = "", channel: []const u8 = "", versionCode: i64 = 0, minVersionCode: ?i64 = null, force: bool = false }, a, d, method, raw);
        return J.enc(a, try svc.promote(a, d, p, q.app, q.platform, q.channel, q.versionCode, q.minVersionCode, q.force));
    }
    if (eq(u8, method, "channel.setMin")) {
        const q = try params(struct { app: []const u8 = "", platform: []const u8 = "", channel: []const u8 = "", minVersionCode: i64 = 0 }, a, d, method, raw);
        return J.enc(a, try svc.setMin(a, d, p, q.app, q.platform, q.channel, q.minVersionCode));
    }
    if (eq(u8, method, "release.yank") or eq(u8, method, "release.unyank")) {
        const q = try params(struct { app: []const u8 = "", platform: []const u8 = "", versionCode: i64 = 0, reason: []const u8 = "" }, a, d, method, raw);
        if (eq(u8, method, "release.yank")) return J.enc(a, try svc.yank(a, d, p, q.app, q.platform, q.versionCode, q.reason));
        return J.enc(a, try svc.unyank(a, d, p, q.app, q.platform, q.versionCode));
    }
    if (eq(u8, method, "stats.get")) {
        const q = try params(struct { app: []const u8 = "" }, a, d, method, raw);
        return svc.statsJson(a, d, p, q.app);
    }
    return error.MethodNotFound;
}

fn idJson(a: std.mem.Allocator, id: ?Value) ![]const u8 {
    const v = id orelse return "null";
    return proto.stringifyAlloc(a, v, false);
}

fn errorResponse(a: std.mem.Allocator, id: []const u8, code: i32, message: []const u8, data_code: ?[]const u8) ![]const u8 {
    const msg = try proto.stringifyAlloc(a, message, false);
    if (data_code) |dc| return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"error\":{{\"code\":{d},\"message\":{s},\"data\":{{\"code\":\"{s}\"}}}},\"id\":{s}}}", .{ code, msg, dc, id });
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"error\":{{\"code\":{d},\"message\":{s}}},\"id\":{s}}}", .{ code, msg, id });
}

/// One request; null when it is a notification (no response).
fn one(ctx: *Context, a: std.mem.Allocator, p: Principal, req: Value) !?[]const u8 {
    if (req != .object) return try errorResponse(a, "null", -32600, "invalid request object", null);
    const obj = req.object;
    const id_v = obj.get("id");
    const notification = id_v == null;
    const id = try idJson(a, id_v);
    const jsonrpc = obj.get("jsonrpc");
    const method = obj.get("method");
    if (jsonrpc == null or jsonrpc.? != .string or !std.mem.eql(u8, jsonrpc.?.string, "2.0") or method == null or method.? != .string or method.?.string.len == 0) {
        if (notification) return null;
        return try errorResponse(a, id, -32600, "a request needs \"jsonrpc\":\"2.0\" and a method", null);
    }
    var d = Diag{ .arena = a };
    const result = call(ctx, a, &d, p, method.?.string, obj.get("params")) catch |err| {
        if (notification) return null;
        if (err == error.MethodNotFound)
            return try errorResponse(a, id, -32601, try std.fmt.allocPrint(a, "method \"{s}\" not found (see rpc.discover)", .{method.?.string}), null);
        d.absorb(err);
        const msg = if (d.code == .internal) "internal error" else d.message;
        return try errorResponse(a, id, d.code.rpcCode(), msg, @tagName(d.code));
    };
    if (notification) return null;
    return try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"result\":{s},\"id\":{s}}}", .{ result, id });
}

pub fn serve(ctx: *Context) !void {
    var d = api.diag(ctx);
    const a = ctx.allocator;
    const p = api.principal(ctx, &d) catch |err| return api.fail(ctx, &d, err);
    const raw_body = api.body(ctx, &d) catch |err| return api.fail(ctx, &d, err);
    const raw = std.mem.trim(u8, raw_body, " \t\r\n");
    const parsed = std.json.parseFromSliceLeaky(Value, a, raw, .{}) catch {
        return api.writeRawJson(ctx, .ok, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32700,\"message\":\"parse error\"},\"id\":null}");
    };
    if (parsed != .array) {
        const resp = try one(ctx, a, p, parsed);
        if (resp) |r| return api.writeRawJson(ctx, .ok, r);
        ctx.empty(.no_content);
        return;
    }
    const batch = parsed.array.items;
    if (batch.len == 0) return api.writeRawJson(ctx, .ok, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"an empty batch is not a request\"},\"id\":null}");
    if (batch.len > max_batch) return api.writeRawJson(ctx, .ok, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"error\":{{\"code\":-32600,\"message\":\"at most {d} calls per batch\"}},\"id\":null}}", .{max_batch}));
    var out: std.ArrayList([]const u8) = .empty;
    for (batch) |item| if (try one(ctx, a, p, item)) |r| try out.append(a, r);
    if (out.items.len == 0) {
        ctx.empty(.no_content);
        return;
    }
    const joined = try std.mem.join(a, ",", out.items);
    return api.writeRawJson(ctx, .ok, try std.mem.concat(a, u8, &.{ "[", joined, "]" }));
}
