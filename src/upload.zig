//! POST /v1/apps/{app}/{platform}/releases: a release as multipart/form-data,
//! streamed to disk while it is hashed. The metadata fields come first and the
//! package last, so a versionCode that is too low is refused before a single
//! byte of the package is stored:
//!
//!   versionCode versionName [notes] [channel] [minVersionCode] [force] [sha256] [fileName]  file
//!
//! channel defaults to "stable"; an explicitly empty channel only uploads.
const std = @import("std");
const web = @import("moon_web");
const proto = @import("proto.zig");
const api = @import("api.zig");
const service = @import("service.zig");
const Context = web.Context;
const Diag = proto.Diag;
const Sha256 = std.crypto.hash.sha2.Sha256;

const max_field_bytes = 32 << 10;
const max_header_bytes = 8 << 10;
const read_timeout_ms = 120_000;

pub const Multipart = struct {
    src: *web.httpz.Request.Reader,
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    /// "\r\n--" ++ boundary
    delim: []const u8,
    total: u64 = 0,
    limit: u64,
    done: bool = false,

    pub const Part = struct { name: []const u8, filename: ?[]const u8 };

    fn fill(m: *Multipart, d: *Diag) !usize {
        if (m.start > 0) {
            std.mem.copyForwards(u8, m.buf[0 .. m.end - m.start], m.buf[m.start..m.end]);
            m.end -= m.start;
            m.start = 0;
        }
        if (m.end == m.buf.len) return d.fail(.invalid_argument, "malformed multipart body: line too long", .{});
        const n = m.src.read(m.buf[m.end..]) catch |err| switch (err) {
            error.WouldBlock => return d.fail(.invalid_argument, "malformed multipart body: the upload timed out", .{}),
            else => return d.fail(.invalid_argument, "malformed multipart body: {s}", .{@errorName(err)}),
        };
        m.total += n;
        if (m.total > m.limit) return d.fail(.too_large, "the upload is larger than the limit of {d} bytes", .{m.limit});
        m.end += n;
        return n;
    }

    /// Skips the preamble up to the first boundary line.
    pub fn begin(m: *Multipart, d: *Diag) !void {
        const first = m.delim[2..]; // "--boundary"
        while (true) {
            if (std.mem.indexOf(u8, m.buf[m.start..m.end], first)) |i| {
                m.start += i + first.len;
                return m.afterBoundary(d);
            }
            if (m.end - m.start > first.len) m.start = m.end - first.len;
            if (try m.fill(d) == 0) return d.fail(.invalid_argument, "malformed multipart body: no boundary", .{});
        }
    }

    /// After a boundary: "--" ends the body, otherwise the line ends.
    fn afterBoundary(m: *Multipart, d: *Diag) !void {
        while (m.end - m.start < 2) if (try m.fill(d) == 0) return d.fail(.invalid_argument, "malformed multipart body: unexpected EOF", .{});
        if (std.mem.eql(u8, m.buf[m.start .. m.start + 2], "--")) {
            m.done = true;
            m.start += 2;
            return;
        }
        while (true) {
            if (std.mem.indexOf(u8, m.buf[m.start..m.end], "\r\n")) |i| {
                for (m.buf[m.start .. m.start + i]) |c| if (c != ' ' and c != '\t') return d.fail(.invalid_argument, "malformed multipart body: bad boundary line", .{});
                m.start += i + 2;
                return;
            }
            if (try m.fill(d) == 0) return d.fail(.invalid_argument, "malformed multipart body: unexpected EOF", .{});
        }
    }

    /// The next part's headers, or null after the closing boundary.
    pub fn next(m: *Multipart, a: std.mem.Allocator, d: *Diag) !?Part {
        if (m.done) return null;
        while (true) {
            if (std.mem.indexOf(u8, m.buf[m.start..m.end], "\r\n\r\n")) |i| {
                const block = m.buf[m.start .. m.start + i];
                m.start += i + 4;
                return try parseHeaders(a, d, block);
            }
            if (m.end - m.start > max_header_bytes) return d.fail(.invalid_argument, "malformed multipart body: part header too long", .{});
            if (try m.fill(d) == 0) return d.fail(.invalid_argument, "malformed multipart body: unexpected EOF", .{});
        }
    }

    /// Streams the current part's body to sink(ctx, bytes) and moves past the
    /// boundary that ends it.
    pub fn body(m: *Multipart, d: *Diag, sink: anytype) !void {
        while (true) {
            const window = m.buf[m.start..m.end];
            if (std.mem.indexOf(u8, window, m.delim)) |i| {
                if (i > 0) try sink.write(window[0..i]);
                m.start += i + m.delim.len;
                return m.afterBoundary(d);
            }
            if (window.len > m.delim.len) {
                const safe = window.len - m.delim.len;
                try sink.write(window[0..safe]);
                m.start += safe;
            }
            if (try m.fill(d) == 0) return d.fail(.invalid_argument, "malformed multipart body: unexpected EOF", .{});
        }
    }
};

fn headerParam(value: []const u8, key: []const u8, a: std.mem.Allocator) !?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, value, i, ';')) |semi| {
        var j = semi + 1;
        while (j < value.len and (value[j] == ' ' or value[j] == '\t')) j += 1;
        if (j + key.len < value.len and std.ascii.eqlIgnoreCase(value[j .. j + key.len], key) and value[j + key.len] == '=') {
            var k = j + key.len + 1;
            if (k < value.len and value[k] == '"') {
                k += 1;
                var out: std.ArrayList(u8) = .empty;
                while (k < value.len and value[k] != '"') : (k += 1) {
                    if (value[k] == '\\' and k + 1 < value.len) k += 1;
                    try out.append(a, value[k]);
                }
                return out.items;
            }
            const e = std.mem.indexOfScalarPos(u8, value, k, ';') orelse value.len;
            // value may point into the read buffer, which the next read overwrites.
            return try a.dupe(u8, std.mem.trim(u8, value[k..e], " \t"));
        }
        i = semi + 1;
    }
    return null;
}

fn parseHeaders(a: std.mem.Allocator, d: *Diag, block: []const u8) !Multipart.Part {
    var lines = std.mem.splitSequence(u8, block, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "content-disposition")) continue;
        const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const name = (try headerParam(v, "name", a)) orelse return d.fail(.invalid_argument, "malformed multipart body: part without a name", .{});
        var filename = try headerParam(v, "filename", a);
        if (filename) |f| {
            const base = if (std.mem.lastIndexOfAny(u8, f, "/\\")) |s| f[s + 1 ..] else f;
            filename = base;
        }
        return .{ .name = name, .filename = filename };
    }
    return d.fail(.invalid_argument, "malformed multipart body: part without Content-Disposition", .{});
}

const FieldSink = struct {
    list: *std.ArrayList(u8),
    a: std.mem.Allocator,
    d: *Diag,
    name: []const u8,
    fn write(s: FieldSink, bytes: []const u8) !void {
        if (s.list.items.len + bytes.len > max_field_bytes) return s.d.fail(.invalid_argument, "field \"{s}\" is longer than {d} bytes", .{ s.name, max_field_bytes });
        try s.list.appendSlice(s.a, bytes);
    }
};

const FileSink = struct {
    file: std.Io.File,
    io: std.Io,
    hash: *Sha256,
    size: *u64,
    limit: u64,
    d: *Diag,
    fn write(s: FileSink, bytes: []const u8) !void {
        s.size.* += bytes.len;
        if (s.size.* > s.limit) return s.d.fail(.too_large, "package is larger than the limit of {d} bytes", .{s.limit});
        s.hash.update(bytes);
        try s.file.writeStreamingAll(s.io, bytes);
    }
};

fn parseBool(v: []const u8) bool {
    const t = std.mem.trim(u8, v, " \t\r\n");
    inline for (.{ "1", "true", "yes", "on" }) |w| if (std.ascii.eqlIgnoreCase(t, w)) return true;
    return false;
}

fn boundaryOf(content_type: []const u8, a: std.mem.Allocator) !?[]const u8 {
    const semi = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, content_type[0..semi], " \t"), "multipart/form-data")) return null;
    const b = (try headerParam(content_type, "boundary", a)) orelse return null;
    if (b.len == 0 or b.len > 70) return null;
    return b;
}

pub fn publish(ctx: *Context) !void {
    var d = api.diag(ctx);
    const state = api.st(ctx);
    const svc = state.svc;
    const a = ctx.allocator;
    var up: ?@import("store.zig").Store.Upload = null;
    defer if (up) |*u| svc.st.abort(u);

    const result = run(ctx, &d, &up) catch |err| {
        // The body may be partly unread: never reuse this connection.
        ctx.request.conn.handover = .close;
        ctx.response.keepalive = false;
        return api.fail(ctx, &d, err);
    };
    _ = a;
    try api.writeJson(ctx, .created, result);
}

const PublishResult = struct {
    release: proto.Release,
    manifest: ?proto.Manifest,

    pub fn jsonStringify(r: PublishResult, jw: anytype) !void {
        try jw.beginObject();
        try proto.field(jw, "release", r.release);
        if (r.manifest) |m| try proto.field(jw, "manifest", m);
        try jw.endObject();
    }
};

fn run(ctx: *Context, d: *Diag, up_slot: *?@import("store.zig").Store.Upload) !PublishResult {
    const state = api.st(ctx);
    const svc = state.svc;
    const a = ctx.allocator;
    const io = ctx.app.io;
    const p = try api.principal(ctx, d);
    const app = api.param(ctx, "app");
    const platform = api.param(ctx, "platform");
    try service.Service.canPublish(d, p, app);
    const boundary = (try boundaryOf(ctx.header("content-type") orelse "", a)) orelse
        return d.fail(.invalid_argument, "send the release as multipart/form-data", .{});

    // httpz hands SO_RCVTIMEO a timeval; Winsock reads its first four bytes
    // (the seconds) as milliseconds, so scale the value up there.
    const timeout: usize = if (@import("builtin").os.tag == .windows) read_timeout_ms * 1000 else read_timeout_ms;
    var rdr = ctx.request.reader(timeout) catch return d.fail(.invalid_argument, "cannot read the body", .{});
    const limit: u64 = @intCast(svc.cfg.max_upload + (1 << 20));
    var mp = Multipart{ .src = &rdr, .buf = try a.alloc(u8, 256 * 1024), .delim = try std.mem.concat(a, u8, &.{ "\r\n--", boundary }), .limit = limit };
    try mp.begin(d);

    var meta = service.Service.PublishMeta{ .app = app, .platform = platform };
    var have_code = false;
    var have_name = false;
    var channel_set = false;
    var got_file = false;
    while (try mp.next(a, d)) |part| {
        if (got_file) return d.fail(.invalid_argument, "the file must be the last part (found \"{s}\" after it)", .{part.name});
        if (std.mem.eql(u8, part.name, "file")) {
            if (!have_code or !have_name) return d.fail(.invalid_argument, "versionCode and versionName must be sent before the file", .{});
            if (!channel_set) meta.channel = proto.default_channel;
            up_slot.* = try svc.beginPublish(a, d, p, meta);
            const up = &up_slot.*.?;
            const name = if (meta.fileName.len > 0) meta.fileName else part.filename orelse "";
            const file = try svc.st.createStaged(a, d, up, name);
            var hash = Sha256.init(.{});
            var size: u64 = 0;
            const max: u64 = @intCast(@min(svc.cfg.max_upload, proto.max_package_bytes));
            {
                defer file.close(io);
                try mp.body(d, FileSink{ .file = file, .io = io, .hash = &hash, .size = &size, .limit = max, .d = d });
                try file.sync(io);
            }
            if (size == 0) return d.fail(.invalid_argument, "the package is empty", .{});
            var sum: [32]u8 = undefined;
            hash.final(&sum);
            const hex = std.fmt.bytesToHex(sum, .lower);
            if (meta.sha256.len > 0 and !std.mem.eql(u8, meta.sha256, &hex))
                return d.fail(.invalid_argument, "sha256 mismatch: the upload hashes to {s}", .{&hex});
            up.size = @intCast(size);
            up.sha256 = hex;
            got_file = true;
            continue;
        }
        var list: std.ArrayList(u8) = .empty;
        try mp.body(d, FieldSink{ .list = &list, .a = a, .d = d, .name = part.name });
        const val = list.items;
        const t = std.mem.trim(u8, val, " \t\r\n");
        if (std.mem.eql(u8, part.name, "versionCode")) {
            meta.versionCode = std.fmt.parseInt(i64, t, 10) catch return d.fail(.invalid_argument, "versionCode must be an integer", .{});
            have_code = true;
        } else if (std.mem.eql(u8, part.name, "versionName")) {
            meta.versionName = t;
            have_name = true;
        } else if (std.mem.eql(u8, part.name, "notes")) {
            meta.notes = val;
        } else if (std.mem.eql(u8, part.name, "channel")) {
            meta.channel = t;
            channel_set = true;
        } else if (std.mem.eql(u8, part.name, "minVersionCode")) {
            meta.minVersionCode = std.fmt.parseInt(i64, t, 10) catch return d.fail(.invalid_argument, "minVersionCode must be an integer", .{});
        } else if (std.mem.eql(u8, part.name, "force")) {
            meta.force = parseBool(val);
        } else if (std.mem.eql(u8, part.name, "sha256")) {
            meta.sha256 = try std.ascii.allocLowerString(a, t);
        } else if (std.mem.eql(u8, part.name, "fileName")) {
            meta.fileName = t;
        } else {
            return d.fail(.invalid_argument, "unknown field \"{s}\"", .{part.name});
        }
    }
    if (!got_file) return d.fail(.invalid_argument, "the body has no \"file\" part", .{});
    const res = try svc.commitPublish(a, d, &up_slot.*.?, meta);
    std.log.info("published app={s} platform={s} versionCode={d} channel=\"{s}\" size={d} by={s}", .{ app, platform, res.release.versionCode, meta.channel, res.release.size, p.token_id });
    return .{ .release = res.release, .manifest = res.manifest };
}
