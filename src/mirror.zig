//! Download acceleration for visitors in mainland China.
//!
//! The packages that channels currently offer are copied to an S3-compatible
//! bucket inside the mainland (RELHUB_CN_S3_*). Nothing else is kept there:
//! the bucket is small, so a package leaves it as soon as no channel offers it
//! any more, and the newest packages win when the byte budget is reached.
//! Objects are content-addressed (<prefix><sha256>/<file>) and the bucket
//! stays private: a mainland visitor is redirected to a presigned URL that
//! expires after RELHUB_CN_URL_TTL seconds. The package's SHA-256 is checked
//! by every client anyway, so the mirror is trusted for speed only.
//!
//! Who counts as mainland: the client address (first X-Forwarded-For entry)
//! is looked up in the APNIC delegation table compiled in from cn_ip.txt.
//! Requests that arrive through a trusted edge (RELHUB_EDGE_IPS) use the
//! edge's X-Moon-Client-IP header, or RELHUB_EDGE_REGION when it is missing.
//! `?mirror=cn` and `?mirror=origin` override the guess.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proto = @import("proto.zig");
const store_mod = @import("store.zig");
const log = @import("log.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

const cn_ip_table = @embedFile("cn_ip.txt");
const sync_interval_s = 300;

pub const Config = struct {
    endpoint: []const u8 = "",
    bucket: []const u8 = "",
    region: []const u8 = "us-east-1",
    access_key: []const u8 = "",
    secret_key: []const u8 = "",
    prefix: []const u8 = "relhub/",
    max_bytes: u64 = 8 << 30,
    url_ttl: u32 = 3600,
    edge_ips: []const u8 = "",
    edge_region_cn: bool = true,
};

const R4 = struct { lo: u32, hi: u32 };
const R6 = struct { lo: u64, hi: u64 };

pub const Mirror = struct {
    enabled: bool = false,
    cfg: Config = .{},
    io: ?Io = null,
    gpa: Allocator = std.heap.smp_allocator,
    st: ?*store_mod.Store = null,
    v4: []R4 = &.{},
    v6: []R6 = &.{},
    mu: Io.Mutex = .init,
    /// sha256 -> object key, for packages known to be in the bucket.
    present: std.StringHashMapUnmanaged([]const u8) = .empty,
    last_sync_ok: i64 = 0,
    synced_gen: u64 = std.math.maxInt(u64),

    pub fn fromEnv(env: *const std.process.Environ.Map) Mirror {
        var m = Mirror{};
        m.loadTable();
        const get = struct {
            fn f(e: *const std.process.Environ.Map, k: []const u8) []const u8 {
                return std.mem.trim(u8, e.get(k) orelse "", " \t\r\n");
            }
        }.f;
        var c = Config{};
        c.endpoint = std.mem.trimEnd(u8, get(env, "RELHUB_CN_S3_ENDPOINT"), "/");
        c.bucket = get(env, "RELHUB_CN_S3_BUCKET");
        c.access_key = get(env, "RELHUB_CN_S3_ACCESS_KEY");
        c.secret_key = get(env, "RELHUB_CN_S3_SECRET_KEY");
        if (get(env, "RELHUB_CN_S3_REGION").len > 0) c.region = get(env, "RELHUB_CN_S3_REGION");
        if (get(env, "RELHUB_CN_S3_PREFIX").len > 0) c.prefix = get(env, "RELHUB_CN_S3_PREFIX");
        if (get(env, "RELHUB_CN_MAX_SIZE").len > 0) {
            if (@import("flags.zig").parseSize(get(env, "RELHUB_CN_MAX_SIZE"))) |n| c.max_bytes = @intCast(n) else |_| log.warn("ignoring RELHUB_CN_MAX_SIZE", .{});
        }
        if (get(env, "RELHUB_CN_URL_TTL").len > 0) c.url_ttl = std.fmt.parseInt(u32, get(env, "RELHUB_CN_URL_TTL"), 10) catch 3600;
        c.edge_ips = get(env, "RELHUB_EDGE_IPS");
        if (get(env, "RELHUB_EDGE_REGION").len > 0) c.edge_region_cn = std.ascii.eqlIgnoreCase(get(env, "RELHUB_EDGE_REGION"), "cn");
        m.cfg = c;
        m.enabled = c.endpoint.len > 0 and c.bucket.len > 0 and c.access_key.len > 0 and c.secret_key.len > 0;
        return m;
    }

    fn loadTable(m: *Mirror) void {
        var v4: std.ArrayList(R4) = .empty;
        var v6: std.ArrayList(R6) = .empty;
        var lines = std.mem.splitScalar(u8, cn_ip_table, '\n');
        while (lines.next()) |line| {
            if (line.len < 3 or line[0] == '#') continue;
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            const kind = it.next() orelse continue;
            const lo = it.next() orelse continue;
            const hi = it.next() orelse continue;
            if (kind[0] == '4') {
                v4.append(m.gpa, .{ .lo = std.fmt.parseInt(u32, lo, 16) catch continue, .hi = std.fmt.parseInt(u32, hi, 16) catch continue }) catch return;
            } else {
                v6.append(m.gpa, .{ .lo = std.fmt.parseInt(u64, lo, 16) catch continue, .hi = std.fmt.parseInt(u64, hi, 16) catch continue }) catch return;
            }
        }
        m.v4 = v4.toOwnedSlice(m.gpa) catch &.{};
        m.v6 = v6.toOwnedSlice(m.gpa) catch &.{};
    }

    // ------------------------------------------------------------ who is mainland

    pub fn isMainlandIp(m: *const Mirror, ip_text: []const u8) bool {
        const ip = std.mem.trim(u8, ip_text, " []");
        if (std.Io.net.Ip4Address.parse(ip, 0)) |a4| {
            const v = std.mem.readInt(u32, &a4.bytes, .big);
            return find(R4, u32, m.v4, v);
        } else |_| {}
        if (std.Io.net.Ip6Address.parse(ip, 0)) |a6| {
            const v = std.mem.readInt(u64, a6.bytes[0..8], .big);
            return find(R6, u64, m.v6, v);
        } else |_| {}
        return false;
    }

    fn find(comptime R: type, comptime T: type, ranges: []const R, v: T) bool {
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (v < ranges[mid].lo) {
                hi = mid;
            } else if (v > ranges[mid].hi) {
                lo = mid + 1;
            } else return true;
        }
        return false;
    }

    fn isEdge(m: *const Mirror, ip: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, m.cfg.edge_ips, ", ");
        while (it.next()) |e| if (std.mem.eql(u8, e, ip)) return true;
        return false;
    }

    pub const Hints = struct {
        forwarded_for: []const u8 = "",
        edge_client_ip: []const u8 = "",
        override: []const u8 = "",
    };

    /// Whether this request should get the mainland mirror.
    pub fn wantsMirror(m: *const Mirror, h: Hints) bool {
        if (std.ascii.eqlIgnoreCase(h.override, "cn")) return true;
        if (std.ascii.eqlIgnoreCase(h.override, "origin")) return false;
        const first = std.mem.trim(u8, h.forwarded_for[0 .. std.mem.indexOfScalar(u8, h.forwarded_for, ',') orelse h.forwarded_for.len], " ");
        if (first.len == 0) return false;
        if (m.isEdge(first)) {
            if (h.edge_client_ip.len > 0) return m.isMainlandIp(h.edge_client_ip);
            return m.cfg.edge_region_cn;
        }
        return m.isMainlandIp(first);
    }

    // ------------------------------------------------------------ redirect

    /// A presigned mirror URL for this package, or null (not mirrored).
    pub fn redirect(m: *Mirror, a: Allocator, rel: proto.Release) !?[]const u8 {
        if (!m.enabled) return null;
        const io = m.io orelse return null;
        const key = blk: {
            m.mu.lockUncancelable(io);
            defer m.mu.unlock(io);
            const k = m.present.get(rel.sha256) orelse return null;
            break :blk try a.dupe(u8, k);
        };
        return try m.presign(a, io, key, rel.file);
    }

    pub fn status(m: *Mirror, a: Allocator) !struct { enabled: bool, objects: usize, last_sync: []const u8 } {
        if (!m.enabled or m.io == null) return .{ .enabled = false, .objects = 0, .last_sync = "" };
        m.mu.lockUncancelable(m.io.?);
        defer m.mu.unlock(m.io.?);
        var tb: [20]u8 = undefined;
        return .{ .enabled = true, .objects = m.present.count(), .last_sync = if (m.last_sync_ok > 0) try a.dupe(u8, proto.formatTime(&tb, m.last_sync_ok)) else "" };
    }

    // ------------------------------------------------------------ SigV4

    fn host(m: *const Mirror) []const u8 {
        const e = m.cfg.endpoint;
        const from = if (std.mem.indexOf(u8, e, "://")) |i| i + 3 else 0;
        return e[from..];
    }

    fn uriEncode(a: Allocator, s: []const u8, keep_slash: bool) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        for (s) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or (keep_slash and c == '/')) {
                try out.append(a, c);
            } else {
                try out.print(a, "%{X:0>2}", .{c});
            }
        }
        return out.items;
    }

    fn hmac(out: *[32]u8, key: []const u8, msg: []const u8) void {
        HmacSha256.create(out, msg, key);
    }

    fn signingKey(m: *const Mirror, date: []const u8) [32]u8 {
        var k_secret_buf: [128]u8 = undefined;
        const k_secret = std.fmt.bufPrint(&k_secret_buf, "AWS4{s}", .{m.cfg.secret_key}) catch unreachable;
        var k_date: [32]u8 = undefined;
        hmac(&k_date, k_secret, date);
        var k_region: [32]u8 = undefined;
        hmac(&k_region, &k_date, m.cfg.region);
        var k_service: [32]u8 = undefined;
        hmac(&k_service, &k_region, "s3");
        var k_signing: [32]u8 = undefined;
        hmac(&k_signing, &k_service, "aws4_request");
        return k_signing;
    }

    const Stamp = struct { date: [8]u8, amz: [16]u8 };

    fn stamp(io: Io) Stamp {
        var tb: [20]u8 = undefined;
        const t = proto.formatTime(&tb, proto.nowSeconds(io)); // 2026-11-28T13:08:31Z
        var s: Stamp = undefined;
        @memcpy(s.date[0..4], t[0..4]);
        @memcpy(s.date[4..6], t[5..7]);
        @memcpy(s.date[6..8], t[8..10]);
        @memcpy(s.amz[0..8], &s.date);
        s.amz[8] = 'T';
        @memcpy(s.amz[9..11], t[11..13]);
        @memcpy(s.amz[11..13], t[14..16]);
        @memcpy(s.amz[13..15], t[17..19]);
        s.amz[15] = 'Z';
        return s;
    }

    fn objectPath(m: *const Mirror, a: Allocator, key: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "/{s}/{s}", .{ try uriEncode(a, m.cfg.bucket, false), try uriEncode(a, key, true) });
    }

    fn presign(m: *const Mirror, a: Allocator, io: Io, key: []const u8, file: []const u8) ![]u8 {
        const s = stamp(io);
        const scope = try std.fmt.allocPrint(a, "{s}/{s}/s3/aws4_request", .{ &s.date, m.cfg.region });
        const disposition = try std.fmt.allocPrint(a, "attachment; filename=\"{s}\"", .{file});
        // Query parameters, already sorted by name.
        const query = try std.fmt.allocPrint(a, "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential={s}&X-Amz-Date={s}&X-Amz-Expires={d}&X-Amz-SignedHeaders=host&response-content-disposition={s}", .{
            try uriEncode(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ m.cfg.access_key, scope }), false),
            &s.amz,
            m.cfg.url_ttl,
            try uriEncode(a, disposition, false),
        });
        const path = try m.objectPath(a, key);
        const canonical = try std.fmt.allocPrint(a, "GET\n{s}\n{s}\nhost:{s}\n\nhost\nUNSIGNED-PAYLOAD", .{ path, query, m.host() });
        const sig = m.signature(a, &s, scope, canonical) catch return error.SignFailed;
        return std.fmt.allocPrint(a, "{s}{s}?{s}&X-Amz-Signature={s}", .{ m.cfg.endpoint, path, query, &sig });
    }

    fn signature(m: *const Mirror, a: Allocator, s: *const Stamp, scope: []const u8, canonical: []const u8) ![64]u8 {
        var ch: [32]u8 = undefined;
        Sha256.hash(canonical, &ch, .{});
        const to_sign = try std.fmt.allocPrint(a, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ &s.amz, scope, &std.fmt.bytesToHex(ch, .lower) });
        const key = m.signingKey(&s.date);
        var sig: [32]u8 = undefined;
        hmac(&sig, &key, to_sign);
        return std.fmt.bytesToHex(sig, .lower);
    }

    /// Authorization headers for a request whose payload hash is known.
    fn authHeaders(m: *const Mirror, a: Allocator, io: Io, method: []const u8, path: []const u8, query: []const u8, payload_sha: []const u8) ![3]std.http.Header {
        const s = stamp(io);
        const scope = try std.fmt.allocPrint(a, "{s}/{s}/s3/aws4_request", .{ &s.date, m.cfg.region });
        const canonical = try std.fmt.allocPrint(a, "{s}\n{s}\n{s}\nhost:{s}\nx-amz-content-sha256:{s}\nx-amz-date:{s}\n\nhost;x-amz-content-sha256;x-amz-date\n{s}", .{ method, path, query, m.host(), payload_sha, &s.amz, payload_sha });
        const sig = try m.signature(a, &s, scope, canonical);
        return .{
            .{ .name = "x-amz-content-sha256", .value = try a.dupe(u8, payload_sha) },
            .{ .name = "x-amz-date", .value = try a.dupe(u8, &s.amz) },
            .{ .name = "authorization", .value = try std.fmt.allocPrint(a, "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature={s}", .{ m.cfg.access_key, scope, &sig }) },
        };
    }

    const empty_sha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

    const Resp = struct { status: u16, body: []u8 };

    fn call(m: *const Mirror, a: Allocator, io: Io, client: *std.http.Client, method: std.http.Method, path: []const u8, query: []const u8) !Resp {
        const hdrs = try m.authHeaders(a, io, @tagName(method), path, query, empty_sha);
        const url = if (query.len > 0) try std.fmt.allocPrint(a, "{s}{s}?{s}", .{ m.cfg.endpoint, path, query }) else try std.fmt.allocPrint(a, "{s}{s}", .{ m.cfg.endpoint, path });
        var req = try client.request(method, try std.Uri.parse(url), .{ .extra_headers = &hdrs, .keep_alive = false, .headers = .{ .user_agent = .{ .override = "relhub-mirror" } } });
        defer req.deinit();
        try req.sendBodiless();
        var redirect_buf: [2048]u8 = undefined;
        var resp = try req.receiveHead(&redirect_buf);
        var tbuf: [8192]u8 = undefined;
        const body = resp.reader(&tbuf).allocRemaining(a, .limited(16 << 20)) catch try a.dupe(u8, "");
        return .{ .status = @backingInt(resp.head.status), .body = body };
    }

    fn put(m: *const Mirror, a: Allocator, io: Io, client: *std.http.Client, key: []const u8, file: Io.File, size: u64, sha: []const u8) !u16 {
        const path = try m.objectPath(a, key);
        const hdrs = try m.authHeaders(a, io, "PUT", path, "", sha);
        const url = try std.fmt.allocPrint(a, "{s}{s}", .{ m.cfg.endpoint, path });
        var req = try client.request(.PUT, try std.Uri.parse(url), .{ .extra_headers = &hdrs, .keep_alive = false, .headers = .{ .user_agent = .{ .override = "relhub-mirror" }, .content_type = .{ .override = "application/octet-stream" } } });
        defer req.deinit();
        req.transfer_encoding = .{ .content_length = size };
        var sbuf: [64 * 1024]u8 = undefined;
        var bw = try req.sendBody(&sbuf);
        const chunk = try a.alloc(u8, 256 * 1024);
        var off: u64 = 0;
        while (off < size) {
            const n = try file.readPositional(io, &.{chunk[0..@intCast(@min(chunk.len, size - off))]}, off);
            if (n == 0) return error.ShortFile;
            try bw.writer.writeAll(chunk[0..n]);
            off += n;
        }
        try bw.end();
        var redirect_buf: [2048]u8 = undefined;
        var resp = try req.receiveHead(&redirect_buf);
        var tbuf: [4096]u8 = undefined;
        _ = resp.reader(&tbuf).allocRemaining(a, .limited(1 << 20)) catch {};
        return @backingInt(resp.head.status);
    }

    // ------------------------------------------------------------ sync

    pub fn start(m: *Mirror, io: Io, st: *store_mod.Store) !void {
        m.io = io;
        m.st = st;
        if (!m.enabled) return;
        log.info("mainland mirror enabled", .{ .endpoint = m.cfg.endpoint, .bucket = m.cfg.bucket, .prefix = m.cfg.prefix, .maxBytes = m.cfg.max_bytes });
        const t = try std.Thread.spawn(.{}, loop, .{m});
        t.detach();
    }

    fn loop(m: *Mirror) void {
        const io = m.io.?;
        var since: u32 = sync_interval_s;
        while (true) {
            const gen = m.st.?.generation.load(.acquire);
            if (gen != m.synced_gen or since >= sync_interval_s) {
                since = 0;
                if (m.syncOnce()) {
                    m.synced_gen = gen;
                } else |err| {
                    log.warn("mainland mirror sync failed", .{ .err = @errorName(err) });
                }
            }
            Io.sleep(io, .fromSeconds(2), .awake) catch return;
            since += 2;
        }
    }

    const Want = struct { sha: []const u8, key: []const u8, path: []const u8, size: u64, published: []const u8 };

    pub fn syncOnce(m: *Mirror) !void {
        const io = m.io.?;
        const st = m.st.?;
        var arena = std.heap.ArenaAllocator.init(m.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        // What channels offer now, newest first, within the byte budget.
        const targets = try st.channelTargets(a);
        var wants: std.ArrayList(Want) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (targets) |t| {
            if (seen.contains(t.sha256)) continue;
            try seen.put(a, t.sha256, {});
            try wants.append(a, .{ .sha = t.sha256, .key = try std.fmt.allocPrint(a, "{s}{s}/{s}", .{ m.cfg.prefix, t.sha256, t.file }), .path = t.path, .size = t.size, .published = t.published_at });
        }
        std.mem.sort(Want, wants.items, {}, struct {
            fn less(_: void, x: Want, y: Want) bool {
                return std.mem.order(u8, x.published, y.published) == .gt;
            }
        }.less);
        var budget: u64 = m.cfg.max_bytes;
        var keep: std.StringHashMapUnmanaged(Want) = .empty; // by key
        for (wants.items) |w| {
            if (w.size > budget) continue;
            budget -= w.size;
            try keep.put(a, w.key, w);
        }

        var client = std.http.Client{ .allocator = m.gpa, .io = io };
        defer client.deinit();

        // What the bucket holds under our prefix.
        var existing: std.StringHashMapUnmanaged(u64) = .empty;
        var token: []const u8 = "";
        while (true) {
            var q: std.ArrayList(u8) = .empty;
            if (token.len > 0) try q.print(a, "continuation-token={s}&", .{try uriEncode(a, token, false)});
            try q.print(a, "list-type=2&prefix={s}", .{try uriEncode(a, m.cfg.prefix, false)});
            const r = try m.call(a, io, &client, .GET, try std.fmt.allocPrint(a, "/{s}", .{try uriEncode(a, m.cfg.bucket, false)}), q.items);
            if (r.status != 200) {
                log.warn("mainland mirror: listing the bucket failed", .{ .status = r.status, .body = r.body[0..@min(r.body.len, 300)] });
                return error.ListFailed;
            }
            var rest: []const u8 = r.body;
            while (std.mem.indexOf(u8, rest, "<Key>")) |i| {
                rest = rest[i + 5 ..];
                const e = std.mem.indexOf(u8, rest, "</Key>") orelse break;
                const key = try xmlUnescape(a, rest[0..e]);
                var size: u64 = 0;
                if (std.mem.indexOf(u8, rest, "<Size>")) |si| if (std.mem.indexOfPos(u8, rest, si, "</Size>")) |se| {
                    size = std.fmt.parseInt(u64, rest[si + 6 .. se], 10) catch 0;
                };
                try existing.put(a, key, size);
                rest = rest[e..];
            }
            if (std.mem.indexOf(u8, r.body, "<NextContinuationToken>")) |i| {
                const s = i + "<NextContinuationToken>".len;
                const e = std.mem.indexOfPos(u8, r.body, s, "</NextContinuationToken>") orelse break;
                token = try xmlUnescape(a, r.body[s..e]);
            } else break;
        }

        // Remove what no channel offers any more (frees space before uploads).
        var removed: usize = 0;
        var eit = existing.iterator();
        while (eit.next()) |kv| {
            if (keep.contains(kv.key_ptr.*)) continue;
            const r = try m.call(a, io, &client, .DELETE, try m.objectPath(a, kv.key_ptr.*), "");
            if (r.status == 204 or r.status == 200) removed += 1 else log.warn("mainland mirror: delete failed", .{ .key = kv.key_ptr.*, .status = r.status });
        }

        // Upload what is missing (or truncated).
        var present: std.ArrayList(Want) = .empty;
        var uploaded: usize = 0;
        var kit = keep.iterator();
        while (kit.next()) |kv| {
            const w = kv.value_ptr.*;
            if (existing.get(w.key)) |size| if (size == w.size) {
                try present.append(a, w);
                continue;
            };
            const file = st.data.openFile(io, w.path, .{}) catch |err| {
                log.warn("mainland mirror: package unreadable", .{ .path = w.path, .err = @errorName(err) });
                continue;
            };
            defer file.close(io);
            // The link into the mainland is slow and drops uploads now and then:
            // retry a few times here, and the next pass retries what is still missing.
            var code: u16 = 0;
            var attempt: u32 = 0;
            while (attempt < 4) : (attempt += 1) {
                if (attempt > 0) Io.sleep(io, .fromSeconds(@as(i64, 5) * attempt), .awake) catch {};
                code = m.put(a, io, &client, w.key, file, w.size, w.sha) catch |err| blk: {
                    log.warn("mainland mirror: upload failed", .{ .key = w.key, .err = @errorName(err), .attempt = attempt + 1 });
                    break :blk 0;
                };
                if (code == 200) break;
            }
            if (code == 200) {
                uploaded += 1;
                try present.append(a, w);
            } else log.warn("mainland mirror: upload refused", .{ .key = w.key, .status = code });
        }

        m.mu.lockUncancelable(io);
        defer m.mu.unlock(io);
        var old = m.present.iterator();
        while (old.next()) |kv| {
            m.gpa.free(kv.key_ptr.*);
            m.gpa.free(kv.value_ptr.*);
        }
        m.present.clearRetainingCapacity();
        for (present.items) |w| try m.present.put(m.gpa, try m.gpa.dupe(u8, w.sha), try m.gpa.dupe(u8, w.key));
        m.last_sync_ok = proto.nowSeconds(io);
        if (uploaded > 0 or removed > 0) log.info("mainland mirror synced", .{ .objects = present.items.len, .uploaded = uploaded, .removed = removed, .bytes = m.cfg.max_bytes - budget });
    }
};

fn xmlUnescape(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            inline for (.{ .{ "&amp;", '&' }, .{ "&lt;", '<' }, .{ "&gt;", '>' }, .{ "&quot;", '"' }, .{ "&apos;", '\'' } }) |pair| {
                if (std.mem.startsWith(u8, s[i..], pair[0])) {
                    try out.append(a, pair[1]);
                    i += pair[0].len;
                    break;
                }
            } else {
                try out.append(a, s[i]);
                i += 1;
            }
            continue;
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

test "mainland address lookup" {
    var m = Mirror{};
    m.gpa = std.testing.allocator;
    m.loadTable();
    defer std.testing.allocator.free(m.v4);
    defer std.testing.allocator.free(m.v6);
    try std.testing.expect(m.isMainlandIp("114.114.114.114"));
    try std.testing.expect(m.isMainlandIp("223.5.5.5"));
    try std.testing.expect(!m.isMainlandIp("8.8.8.8"));
    try std.testing.expect(m.isMainlandIp("240e::1"));
    try std.testing.expect(!m.isMainlandIp("2001:4860::1"));
    m.cfg.edge_ips = "203.0.113.7";
    try std.testing.expect(m.wantsMirror(.{ .forwarded_for = "203.0.113.7" }));
    try std.testing.expect(!m.wantsMirror(.{ .forwarded_for = "203.0.113.7", .edge_client_ip = "8.8.8.8" }));
    try std.testing.expect(m.wantsMirror(.{ .forwarded_for = "8.8.8.8", .override = "cn" }));
    try std.testing.expect(!m.wantsMirror(.{ .forwarded_for = "114.114.114.114", .override = "origin" }));
}
