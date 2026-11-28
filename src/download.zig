//! Package downloads: streamed from disk with Range, If-Range, If-None-Match
//! and HEAD. The ETag is the SHA-256, so a resume after a new release restarts
//! instead of splicing two different files together.
const std = @import("std");
const web = @import("moon_web");
const proto = @import("proto.zig");
const api = @import("api.zig");
const Context = web.Context;
const Io = std.Io;

const chunk_size = 256 * 1024;

pub fn contentType(name: []const u8) []const u8 {
    var buf: [16]u8 = undefined;
    const ext = std.fs.path.extension(name);
    const lower = std.ascii.lowerString(buf[0..@min(ext.len, buf.len)], ext[0..@min(ext.len, buf.len)]);
    if (std.mem.eql(u8, lower, ".apk")) return "application/vnd.android.package-archive";
    if (std.mem.eql(u8, lower, ".zip")) return "application/zip";
    if (std.mem.eql(u8, lower, ".gz") or std.mem.eql(u8, lower, ".tgz")) return "application/gzip";
    return "application/octet-stream";
}

/// Downloads the package a channel currently offers, at a stable URL.
pub fn latest(ctx: *Context) !void {
    var d = api.diag(ctx);
    const p = api.reader(ctx);
    const m = api.st(ctx).svc.latest(ctx.allocator, &d, p, api.param(ctx, "app"), api.param(ctx, "platform"), api.query(ctx, "channel")) catch |err| return api.fail(ctx, &d, err);
    // The bytes behind this URL change with every release: revalidate, never pin.
    return serve(ctx, &d, p, m.app, m.platform, m.versionCode, "no-cache");
}

/// Downloads one immutable release.
pub fn release(ctx: *Context) !void {
    var d = api.diag(ctx);
    const code = api.pathCode(ctx, &d) catch |err| return api.fail(ctx, &d, err);
    return serve(ctx, &d, api.reader(ctx), api.param(ctx, "app"), api.param(ctx, "platform"), code, "public, max-age=31536000, immutable");
}

const Range = struct { start: u64, end: u64 };

/// One satisfiable byte range, null for "serve everything", error for 416.
fn parseRange(h: []const u8, size: u64) error{Unsatisfiable}!?Range {
    const spec = std.mem.trim(u8, h, " \t");
    if (!std.mem.startsWith(u8, spec, "bytes=")) return null;
    const set = spec[6..];
    if (std.mem.indexOfScalar(u8, set, ',') != null) return null; // several ranges: serve the whole file
    const dash = std.mem.indexOfScalar(u8, set, '-') orelse return null;
    const a = std.mem.trim(u8, set[0..dash], " ");
    const b = std.mem.trim(u8, set[dash + 1 ..], " ");
    if (a.len == 0) {
        const n = std.fmt.parseInt(u64, b, 10) catch return null;
        if (n == 0) return error.Unsatisfiable;
        return .{ .start = if (n >= size) 0 else size - n, .end = size - 1 };
    }
    const start = std.fmt.parseInt(u64, a, 10) catch return null;
    if (start >= size) return error.Unsatisfiable;
    var end = size - 1;
    if (b.len > 0) {
        end = std.fmt.parseInt(u64, b, 10) catch return null;
        if (end < start) return null;
        end = @min(end, size - 1);
    }
    return .{ .start = start, .end = end };
}

fn httpDate(buf: *[29]u8, unix: i64) []const u8 {
    const days = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const secs: u64 = @intCast(@max(unix, 0));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        days[day.day % 7],    @as(u32, md.day_index) + 1, months[@backingInt(md.month) - 1], yd.year,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(),    ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

fn etagMatches(header: []const u8, etag: []const u8) bool {
    var it = std.mem.splitScalar(u8, header, ',');
    while (it.next()) |c| {
        const t = std.mem.trim(u8, c, " \t");
        const strong = if (std.mem.startsWith(u8, t, "W/")) t[2..] else t;
        if (std.mem.eql(u8, strong, "*") or std.mem.eql(u8, strong, etag)) return true;
    }
    return false;
}

fn serve(ctx: *Context, d: *proto.Diag, p: @import("service.zig").Principal, app: []const u8, platform: []const u8, code: i64, cache_control: []const u8) !void {
    const state = api.st(ctx);
    const io = ctx.app.io;
    const rf = state.svc.openRelease(ctx.allocator, d, p, app, platform, code) catch |err| return api.fail(ctx, d, err);
    const rel = rf.rel;
    const data = state.svc.st.data;

    // The data directory is trusted, but a package must still be a plain file.
    const stt = data.statFile(io, rf.path, .{ .follow_symlinks = false }) catch {
        std.log.err("package missing: {s}", .{rf.path});
        return api.writeErrorCode(ctx, .unavailable, try std.fmt.allocPrint(ctx.allocator, "the package of release {d} is not readable", .{code}));
    };
    if (stt.kind != .file or stt.size != @as(u64, @intCast(rel.size))) {
        std.log.err("package differs from its record: {s}", .{rf.path});
        return api.writeErrorCode(ctx, .unavailable, try std.fmt.allocPrint(ctx.allocator, "the package of release {d} does not match its record", .{code}));
    }
    const size: u64 = stt.size;
    const etag = try std.fmt.allocPrint(ctx.allocator, "\"{s}\"", .{rel.sha256});
    const head = ctx.method() == .HEAD;
    const range_h = ctx.header("range");
    const inm = ctx.header("if-none-match");

    if (!head and inm == null and (range_h == null or std.mem.startsWith(u8, std.mem.trim(u8, range_h.?, " "), "bytes=0-"))) {
        state.svc.st.recordDownload(app, platform, code);
    }

    const hints = @import("mirror.zig").Mirror.Hints{
        .forwarded_for = ctx.header("x-forwarded-for") orelse "",
        .edge_client_ip = ctx.header("x-moon-client-ip") orelse "",
        .override = api.query(ctx, "mirror"),
    };
    if (state.mirror.wantsMirror(hints)) {
        if (state.mirror.redirect(ctx.allocator, rel) catch null) |url| {
            try ctx.setHeader("Cache-Control", "no-store");
            try ctx.setHeader("X-Relhub-Mirror", "cn");
            return ctx.redirect(.found, url);
        }
    }

    const res = ctx.response;
    res.header("ETag", etag);
    res.header("X-Content-SHA256", rel.sha256);
    res.header("Cache-Control", cache_control);
    res.header("Accept-Ranges", "bytes");
    res.header("Content-Disposition", try std.fmt.allocPrint(ctx.allocator, "attachment; filename=\"{s}\"", .{rel.file}));
    const lm = try ctx.allocator.create([29]u8);
    res.header("Last-Modified", httpDate(lm, stt.mtime.toSeconds()));

    if (inm) |v| if (etagMatches(v, etag)) {
        res.setStatus(.not_modified);
        res.content_type = null;
        return;
    };

    var range: ?Range = null;
    if (range_h) |h| {
        const if_range = ctx.header("if-range");
        const honour = if (if_range) |ir| std.mem.eql(u8, std.mem.trim(u8, ir, " "), etag) else true;
        if (honour) {
            range = parseRange(h, size) catch {
                res.setStatus(.range_not_satisfiable);
                res.header("Content-Range", try std.fmt.allocPrint(ctx.allocator, "bytes */{d}", .{size}));
                res.content_type = null;
                return;
            };
        }
    }

    const start: u64 = if (range) |r| r.start else 0;
    const end: u64 = if (range) |r| r.end else size - 1;
    const length = end - start + 1;
    if (range != null) {
        res.setStatus(.partial_content);
        res.header("Content-Range", try std.fmt.allocPrint(ctx.allocator, "bytes {d}-{d}/{d}", .{ start, end, size }));
    } else {
        res.setStatus(.ok);
    }
    res.content_type = null;
    res.header("Content-Type", contentType(rel.file));
    res.header("Content-Length", try std.fmt.allocPrint(ctx.allocator, "{d}", .{length}));

    const file = data.openFile(io, rf.path, .{}) catch {
        return api.writeErrorCode(ctx, .unavailable, "the package is not readable");
    };
    defer file.close(io);

    try res.writeHeader();
    res.written = true;
    if (head) return;
    const buf = try ctx.allocator.alloc(u8, chunk_size);
    var off = start;
    const stop = end + 1;
    while (off < stop) {
        const want: usize = @intCast(@min(stop - off, buf.len));
        const n = file.readPositional(io, &.{buf[0..want]}, off) catch |err| {
            std.log.err("reading {s}: {s}", .{ rf.path, @errorName(err) });
            ctx.request.conn.handover = .close;
            return;
        };
        if (n == 0) {
            ctx.request.conn.handover = .close;
            return;
        }
        res.conn.writeAll(buf[0..n]) catch {
            ctx.request.conn.handover = .close;
            return; // the client left
        };
        off += n;
    }
}

test "range parsing" {
    try std.testing.expectEqual(Range{ .start = 0, .end = 0 }, (try parseRange("bytes=0-0", 10)).?);
    try std.testing.expectEqual(Range{ .start = 5, .end = 9 }, (try parseRange("bytes=5-", 10)).?);
    try std.testing.expectEqual(Range{ .start = 7, .end = 9 }, (try parseRange("bytes=-3", 10)).?);
    try std.testing.expectEqual(Range{ .start = 2, .end = 9 }, (try parseRange("bytes=2-100", 10)).?);
    try std.testing.expectError(error.Unsatisfiable, parseRange("bytes=10-", 10));
    try std.testing.expectEqual(@as(?Range, null), try parseRange("bytes=0-1,4-5", 10));
    var b: [29]u8 = undefined;
    try std.testing.expectEqualStrings("Tue, 24 Nov 2026 16:08:13 GMT", httpDate(&b, 1795536493));
}
