//! The wire contract shared with the Go, C# and Kotlin clients: identifier
//! rules, the error model, the exact bytes of a signed manifest, and the JSON
//! shapes of every record. Nothing here does I/O.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const Ed25519 = std.crypto.sign.Ed25519;

pub const api_version = 1;
pub const signature_prefix = "relhub-release-v1";
pub const max_package_bytes: i64 = 16 << 30;
pub const max_notes_bytes = 8192;
pub const default_channel = "stable";
pub const max_watch_seconds = 50;

// ---------------------------------------------------------------- errors

pub const Code = enum {
    invalid_argument,
    not_found,
    unauthorized,
    forbidden,
    app_delisted,
    conflict,
    too_large,
    unavailable,
    internal,

    pub fn httpStatus(c: Code) std.http.Status {
        return switch (c) {
            .invalid_argument => .bad_request,
            .not_found => .not_found,
            .unauthorized => .unauthorized,
            .forbidden, .app_delisted => .forbidden,
            .conflict => .conflict,
            .too_large => .payload_too_large,
            .unavailable => .service_unavailable,
            .internal => .internal_server_error,
        };
    }

    pub fn rpcCode(c: Code) i32 {
        return switch (c) {
            .invalid_argument => -32602,
            .not_found => -32001,
            .unauthorized => -32002,
            .forbidden => -32003,
            .conflict => -32004,
            .too_large => -32005,
            .unavailable => -32006,
            .app_delisted => -32007,
            .internal => -32603,
        };
    }
};

/// Diag carries the code and message of the one API error a call may end
/// with. Functions that can fail with an API error take a *Diag, fill it and
/// return error.Api.
pub const Diag = struct {
    arena: Allocator,
    code: Code = .internal,
    message: []const u8 = "internal error",

    pub fn fail(d: *Diag, code: Code, comptime fmt: []const u8, args: anytype) error{Api} {
        d.code = code;
        d.message = std.fmt.allocPrint(d.arena, fmt, args) catch "out of memory";
        return error.Api;
    }

    /// Turns any error into the API error to report. error.Api keeps what fail set.
    pub fn absorb(d: *Diag, err: anyerror) void {
        switch (err) {
            error.Api => {},
            error.OutOfMemory => {
                d.code = .internal;
                d.message = "internal error";
            },
            else => {
                std.log.err("internal error: {s}", .{@errorName(err)});
                d.code = .internal;
                d.message = "internal error";
            },
        }
    }
};

// ---------------------------------------------------------------- identifiers

fn isLower(c: u8) bool {
    return c >= 'a' and c <= 'z';
}
fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// ^[a-z][a-z0-9-]{1,31}$
pub fn validAppId(s: []const u8) bool {
    if (s.len < 2 or s.len > 32 or !isLower(s[0])) return false;
    for (s[1..]) |c| if (!(isLower(c) or isDigit(c) or c == '-')) return false;
    return true;
}

/// ^[a-z0-9][a-z0-9_-]{0,23}$
pub fn validPlatform(s: []const u8) bool {
    if (s.len < 1 or s.len > 24 or !(isLower(s[0]) or isDigit(s[0]))) return false;
    for (s[1..]) |c| if (!(isLower(c) or isDigit(c) or c == '-' or c == '_')) return false;
    return true;
}

/// ^[a-z][a-z0-9-]{0,15}$
pub fn validChannel(s: []const u8) bool {
    if (s.len < 1 or s.len > 16 or !isLower(s[0])) return false;
    for (s[1..]) |c| if (!(isLower(c) or isDigit(c) or c == '-')) return false;
    return true;
}

/// ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ and no "..".
pub fn validFileName(s: []const u8) bool {
    if (s.len < 1 or s.len > 128 or !std.ascii.isAlphanumeric(s[0])) return false;
    for (s[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    return std.mem.indexOf(u8, s, "..") == null;
}

/// 64 lowercase hex characters.
pub fn validSha256(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!(isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

/// A version name people can read: 1..64 bytes without control characters
/// (C0, DEL and the C1 range U+0080..U+009F).
pub fn validVersionName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    return !hasControl(s);
}

pub fn hasControl(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x20 or c == 0x7f) return true;
        if (c < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch {
            i += 1;
            continue;
        };
        if (i + n > s.len) return false;
        const cp = std.unicode.utf8Decode(s[i .. i + n]) catch {
            i += 1;
            continue;
        };
        if (cp >= 0x80 and cp <= 0x9f) return true;
        i += n;
    }
    return false;
}

/// "MAJOR.MINOR.PATCH" -> major*10000 + minor*100 + patch, with at most
/// three digits for major and two for minor and patch.
pub fn versionCodeFromName(name: []const u8) ?i64 {
    var parts = std.mem.splitScalar(u8, name, '.');
    const limits = [_]usize{ 3, 2, 2 };
    var nums: [3]i64 = undefined;
    for (limits, 0..) |limit, i| {
        const p = parts.next() orelse return null;
        if (p.len == 0 or p.len > limit) return null;
        for (p) |c| if (!isDigit(c)) return null;
        nums[i] = std.fmt.parseInt(i64, p, 10) catch return null;
    }
    if (parts.next() != null) return null;
    const code = nums[0] * 10000 + nums[1] * 100 + nums[2];
    return if (code < 1) null else code;
}

/// One line of at most `limit` bytes; empty only when allowed.
pub fn checkText(d: *Diag, what: []const u8, v: []const u8, limit: usize, allow_empty: bool) error{Api}!void {
    if (v.len == 0 and !allow_empty) return d.fail(.invalid_argument, "{s} must not be empty", .{what});
    if (v.len > limit or std.mem.indexOfAny(u8, v, "\r\n\x00") != null)
        return d.fail(.invalid_argument, "{s} must be one line of at most {d} bytes", .{ what, limit });
}

// ---------------------------------------------------------------- time

pub fn formatTime(buf: *[20]u8, unix_seconds: i64) []const u8 {
    const secs: u64 = @intCast(@max(unix_seconds, 0));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,              md.month.numeric(),      @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

pub fn nowSeconds(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
}

pub fn nowString(io: std.Io, arena: Allocator) ![]const u8 {
    var buf: [20]u8 = undefined;
    return arena.dupe(u8, formatTime(&buf, nowSeconds(io)));
}

fn digits(s: []const u8, n: usize) ?u32 {
    if (s.len < n) return null;
    var v: u32 = 0;
    for (s[0..n]) |c| {
        if (!isDigit(c)) return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

/// RFC 3339 as Go's time.RFC3339 parser accepts it: date, 'T', time, an
/// optional fraction, and 'Z' or a ±hh:mm offset.
pub fn validRfc3339(s: []const u8) bool {
    if (s.len < 20 or s.len > 64) return false;
    const y = digits(s, 4) orelse return false;
    if (s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':') return false;
    const mo = digits(s[5..], 2) orelse return false;
    const dd = digits(s[8..], 2) orelse return false;
    const hh = digits(s[11..], 2) orelse return false;
    const mi = digits(s[14..], 2) orelse return false;
    const ss = digits(s[17..], 2) orelse return false;
    if (mo < 1 or mo > 12 or dd < 1 or hh > 23 or mi > 59 or ss > 59) return false;
    const leap = (y % 4 == 0 and y % 100 != 0) or y % 400 == 0;
    const mdays = [_]u32{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (dd > mdays[mo - 1]) return false;
    var rest = s[19..];
    if (rest.len > 0 and rest[0] == '.') {
        var n: usize = 1;
        while (n < rest.len and isDigit(rest[n])) n += 1;
        if (n == 1) return false;
        rest = rest[n..];
    }
    if (rest.len == 1 and rest[0] == 'Z') return true;
    if (rest.len != 6 or (rest[0] != '+' and rest[0] != '-') or rest[3] != ':') return false;
    const oh = digits(rest[1..], 2) orelse return false;
    const om = digits(rest[4..], 2) orelse return false;
    return oh <= 23 and om <= 59;
}

// ---------------------------------------------------------------- records

pub const Release = struct {
    app: []const u8,
    platform: []const u8,
    versionCode: i64,
    versionName: []const u8,
    file: []const u8,
    size: i64,
    sha256: []const u8,
    notes: []const u8 = "",
    publishedAt: []const u8,
    yanked: bool = false,
    yankReason: []const u8 = "",

    pub fn validate(r: *const Release, d: *Diag) error{Api}!void {
        return validateFields(d, r.app, r.platform, "", r.versionCode, r.versionName, r.file, r.size, r.sha256, 0, r.notes, r.publishedAt);
    }

    pub fn clone(r: Release, a: Allocator) !Release {
        var c = r;
        c.app = try a.dupe(u8, r.app);
        c.platform = try a.dupe(u8, r.platform);
        c.versionName = try a.dupe(u8, r.versionName);
        c.file = try a.dupe(u8, r.file);
        c.sha256 = try a.dupe(u8, r.sha256);
        c.notes = try a.dupe(u8, r.notes);
        c.publishedAt = try a.dupe(u8, r.publishedAt);
        c.yankReason = try a.dupe(u8, r.yankReason);
        return c;
    }

    pub fn jsonStringify(r: Release, jw: anytype) !void {
        try jw.beginObject();
        try field(jw, "app", r.app);
        try field(jw, "platform", r.platform);
        try field(jw, "versionCode", r.versionCode);
        try field(jw, "versionName", r.versionName);
        try field(jw, "file", r.file);
        try field(jw, "size", r.size);
        try field(jw, "sha256", r.sha256);
        if (r.notes.len > 0) try field(jw, "notes", r.notes);
        try field(jw, "publishedAt", r.publishedAt);
        if (r.yanked) try field(jw, "yanked", true);
        if (r.yankReason.len > 0) try field(jw, "yankReason", r.yankReason);
        try jw.endObject();
    }
};

pub const Manifest = struct {
    app: []const u8,
    platform: []const u8,
    channel: []const u8,
    versionCode: i64,
    versionName: []const u8,
    file: []const u8,
    size: i64,
    sha256: []const u8,
    minVersionCode: i64 = 0,
    notes: []const u8 = "",
    publishedAt: []const u8,
    keyId: []const u8 = "",
    signature: []const u8 = "",

    pub fn validate(m: *const Manifest, d: *Diag) error{Api}!void {
        if (m.channel.len == 0) return d.fail(.invalid_argument, "manifest has no channel", .{});
        return validateFields(d, m.app, m.platform, m.channel, m.versionCode, m.versionName, m.file, m.size, m.sha256, m.minVersionCode, m.notes, m.publishedAt);
    }

    /// The exact byte string that is signed (see docs/API.md).
    pub fn signingPayload(m: *const Manifest, a: Allocator) ![]u8 {
        var notes: [32]u8 = undefined;
        Sha256.hash(m.notes, &notes, .{});
        const hex = std.fmt.bytesToHex(notes, .lower);
        return std.fmt.allocPrint(a, signature_prefix ++ "\napp={s}\nplatform={s}\nchannel={s}\nversionCode={d}\nversionName={s}\nfile={s}\nsize={d}\nsha256={s}\nminVersionCode={d}\npublishedAt={s}\nnotesSha256={s}\n", .{
            m.app, m.platform, m.channel, m.versionCode, m.versionName, m.file, m.size, m.sha256, m.minVersionCode, m.publishedAt, &hex,
        });
    }

    pub fn downloadPath(m: *const Manifest, a: Allocator) ![]u8 {
        return std.fmt.allocPrint(a, "v1/apps/{s}/{s}/releases/{d}/download", .{ m.app, m.platform, m.versionCode });
    }

    pub fn clone(m: Manifest, a: Allocator) !Manifest {
        var c = m;
        inline for (.{ "app", "platform", "channel", "versionName", "file", "sha256", "notes", "publishedAt", "keyId", "signature" }) |f| {
            @field(c, f) = try a.dupe(u8, @field(m, f));
        }
        return c;
    }

    pub fn jsonStringify(m: Manifest, jw: anytype) !void {
        try jw.beginObject();
        try field(jw, "app", m.app);
        try field(jw, "platform", m.platform);
        try field(jw, "channel", m.channel);
        try field(jw, "versionCode", m.versionCode);
        try field(jw, "versionName", m.versionName);
        try field(jw, "file", m.file);
        try field(jw, "size", m.size);
        try field(jw, "sha256", m.sha256);
        try field(jw, "minVersionCode", m.minVersionCode);
        if (m.notes.len > 0) try field(jw, "notes", m.notes);
        try field(jw, "publishedAt", m.publishedAt);
        try field(jw, "keyId", m.keyId);
        try field(jw, "signature", m.signature);
        try jw.endObject();
    }
};

fn validateFields(d: *Diag, app: []const u8, platform: []const u8, channel: []const u8, code: i64, name: []const u8, file: []const u8, size: i64, sum: []const u8, min_code: i64, notes: []const u8, published_at: []const u8) error{Api}!void {
    if (!validAppId(app)) return d.fail(.invalid_argument, "bad app id \"{s}\"", .{app});
    if (!validPlatform(platform)) return d.fail(.invalid_argument, "bad platform \"{s}\"", .{platform});
    if (channel.len > 0 and !validChannel(channel)) return d.fail(.invalid_argument, "bad channel \"{s}\"", .{channel});
    if (code < 1) return d.fail(.invalid_argument, "versionCode must be positive", .{});
    if (!validVersionName(name)) return d.fail(.invalid_argument, "bad versionName", .{});
    if (!validFileName(file)) return d.fail(.invalid_argument, "bad file name \"{s}\"", .{file});
    if (size < 1 or size > max_package_bytes) return d.fail(.invalid_argument, "size {d} out of range", .{size});
    if (!validSha256(sum)) return d.fail(.invalid_argument, "sha256 must be 64 lowercase hex characters", .{});
    if (min_code < 0 or min_code > code) return d.fail(.invalid_argument, "minVersionCode must be between 0 and versionCode", .{});
    if (notes.len > max_notes_bytes) return d.fail(.invalid_argument, "notes longer than {d} bytes", .{max_notes_bytes});
    if (!validRfc3339(published_at)) return d.fail(.invalid_argument, "publishedAt is not RFC 3339", .{});
}

pub fn field(jw: anytype, name: []const u8, v: anytype) !void {
    try jw.objectField(name);
    try jw.write(v);
}

// ---------------------------------------------------------------- keys

pub fn keyId(public_key: [32]u8) [16]u8 {
    var sum: [32]u8 = undefined;
    Sha256.hash(&public_key, &sum, .{});
    return std.fmt.bytesToHex(sum[0..8].*, .lower);
}

pub fn encodePublicKey(buf: *[44]u8, public_key: [32]u8) []const u8 {
    return std.base64.standard.Encoder.encode(buf, &public_key);
}

/// Parses a base64 Ed25519 public key (surrounding white space allowed).
pub fn parsePublicKey(s: []const u8) ?[32]u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    const n = std.base64.standard.Decoder.calcSizeForSlice(t) catch return null;
    if (n != 32) return null;
    var out: [32]u8 = undefined;
    std.base64.standard.Decoder.decode(&out, t) catch return null;
    return out;
}

/// Signs m with kp after validating it.
pub fn sign(m: *Manifest, kp: Ed25519.KeyPair, a: Allocator, d: *Diag) !void {
    try m.validate(d);
    const payload = try signingPayload(m, a);
    const sig = try kp.sign(payload, null);
    const bytes = sig.toBytes();
    const enc = try a.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    _ = std.base64.standard.Encoder.encode(enc, &bytes);
    const id = keyId(kp.public_key.toBytes());
    m.keyId = try a.dupe(u8, &id);
    m.signature = enc;
}

fn signingPayload(m: *const Manifest, a: Allocator) ![]u8 {
    return m.signingPayload(a);
}

/// Verifies shape and a signature from any of keys.
pub fn verify(m: *const Manifest, keys: []const [32]u8, a: Allocator, d: *Diag) !void {
    try m.validate(d);
    const n = std.base64.standard.Decoder.calcSizeForSlice(m.signature) catch return d.fail(.invalid_argument, "malformed signature", .{});
    if (n != 64) return d.fail(.invalid_argument, "malformed signature", .{});
    var raw: [64]u8 = undefined;
    std.base64.standard.Decoder.decode(&raw, m.signature) catch return d.fail(.invalid_argument, "malformed signature", .{});
    const payload = try m.signingPayload(a);
    const sig = Ed25519.Signature.fromBytes(raw);
    for (keys) |k| {
        const pk = Ed25519.PublicKey.fromBytes(k) catch continue;
        sig.verify(payload, pk) catch continue;
        return;
    }
    return d.fail(.invalid_argument, "signature is not from a trusted release key", .{});
}

// ---------------------------------------------------------------- views

pub const ChannelInfo = struct {
    versionCode: i64,
    versionName: []const u8,
    size: i64,
    sha256: []const u8,
    minVersionCode: i64,
    publishedAt: []const u8,
    notes: []const u8 = "",

    pub fn fromManifest(m: Manifest) ChannelInfo {
        return .{ .versionCode = m.versionCode, .versionName = m.versionName, .size = m.size, .sha256 = m.sha256, .minVersionCode = m.minVersionCode, .publishedAt = m.publishedAt, .notes = m.notes };
    }

    pub fn jsonStringify(c: ChannelInfo, jw: anytype) !void {
        try jw.beginObject();
        try field(jw, "versionCode", c.versionCode);
        try field(jw, "versionName", c.versionName);
        try field(jw, "size", c.size);
        try field(jw, "sha256", c.sha256);
        try field(jw, "minVersionCode", c.minVersionCode);
        try field(jw, "publishedAt", c.publishedAt);
        if (c.notes.len > 0) try field(jw, "notes", c.notes);
        try jw.endObject();
    }
};

pub const NamedChannel = struct { name: []const u8, info: ChannelInfo };

pub const PlatformInfo = struct {
    platform: []const u8,
    /// Sorted by name.
    channels: []NamedChannel,

    pub fn jsonStringify(p: PlatformInfo, jw: anytype) !void {
        try jw.beginObject();
        try field(jw, "platform", p.platform);
        try jw.objectField("channels");
        try jw.beginObject();
        for (p.channels) |c| try field(jw, c.name, c.info);
        try jw.endObject();
        try jw.endObject();
    }
};

pub const App = struct {
    id: []const u8,
    name: []const u8,
    description: []const u8 = "",
    createdAt: []const u8,
    /// Sorted by platform name.
    platforms: []PlatformInfo,
    delisted: bool = false,
    delistedAt: []const u8 = "",
    /// Show the delisted flag (only callers who may see a delisted app get it).
    show_listing: bool = false,

    pub fn jsonStringify(a: App, jw: anytype) !void {
        try jw.beginObject();
        try field(jw, "id", a.id);
        try field(jw, "name", a.name);
        if (a.description.len > 0) try field(jw, "description", a.description);
        try field(jw, "createdAt", a.createdAt);
        try field(jw, "platforms", a.platforms);
        if (a.show_listing and a.delisted) {
            try field(jw, "delisted", true);
            if (a.delistedAt.len > 0) try field(jw, "delistedAt", a.delistedAt);
        }
        try jw.endObject();
    }

    /// The newest publishedAt over every channel of every platform.
    pub fn lastPublished(a: App) []const u8 {
        var best: []const u8 = "";
        for (a.platforms) |p| for (p.channels) |c| {
            if (std.mem.order(u8, c.info.publishedAt, best) == .gt) best = c.info.publishedAt;
        };
        return best;
    }
};

pub const KeyInfo = struct {
    keyId: []const u8,
    publicKey: []const u8,
    active: bool,
};

pub const CheckResult = struct {
    app: []const u8,
    platform: []const u8,
    channel: []const u8,
    currentVersionCode: i64,
    updateAvailable: bool,
    mandatory: bool,
    manifest: Manifest,
    downloadPath: []const u8,
    downloadUrl: []const u8 = "",

    pub fn jsonStringify(r: CheckResult, jw: anytype) !void {
        try jw.beginObject();
        try field(jw, "app", r.app);
        try field(jw, "platform", r.platform);
        try field(jw, "channel", r.channel);
        try field(jw, "currentVersionCode", r.currentVersionCode);
        try field(jw, "updateAvailable", r.updateAvailable);
        try field(jw, "mandatory", r.mandatory);
        try field(jw, "manifest", r.manifest);
        try field(jw, "downloadPath", r.downloadPath);
        if (r.downloadUrl.len > 0) try field(jw, "downloadUrl", r.downloadUrl);
        try jw.endObject();
    }
};

pub const TokenInfo = struct {
    id: []const u8,
    name: []const u8,
    apps: []const []const u8 = &.{},
    admin: bool = false,
    createdAt: []const u8,

    pub fn jsonStringify(t: TokenInfo, jw: anytype) !void {
        try jw.beginObject();
        try field(jw, "id", t.id);
        try field(jw, "name", t.name);
        if (t.apps.len > 0) try field(jw, "apps", t.apps);
        if (t.admin) try field(jw, "admin", true);
        try field(jw, "createdAt", t.createdAt);
        try jw.endObject();
    }
};

// ---------------------------------------------------------------- JSON helpers

pub fn stringifyAlloc(a: Allocator, v: anytype, pretty: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(v, .{ .whitespace = if (pretty) .indent_2 else .minified }, &out.writer);
    return out.toOwnedSlice();
}

test "identifier rules" {
    try std.testing.expect(validAppId("nightdesk"));
    try std.testing.expect(!validAppId("n"));
    try std.testing.expect(!validAppId("Night"));
    try std.testing.expect(validPlatform("win-x64"));
    try std.testing.expect(validPlatform("windows-x64-setup-21"));
    try std.testing.expect(!validPlatform("-x"));
    try std.testing.expect(validChannel("stable"));
    try std.testing.expect(!validChannel("1beta"));
    try std.testing.expect(validFileName("moonchat-0.5.6-win-x64.zip"));
    try std.testing.expect(!validFileName("a..b"));
    try std.testing.expect(!validFileName(".hidden"));
    try std.testing.expectEqual(@as(?i64, 10601), versionCodeFromName("1.6.1"));
    try std.testing.expectEqual(@as(?i64, null), versionCodeFromName("1.600.1"));
    try std.testing.expectEqual(@as(?i64, null), versionCodeFromName("0.0.0"));
    try std.testing.expect(validRfc3339("2026-11-24T16:08:13Z"));
    try std.testing.expect(validRfc3339("2026-11-24T16:08:13.25+09:00"));
    try std.testing.expect(!validRfc3339("2026-02-30T16:08:13Z"));
    try std.testing.expect(!validVersionName("a\x85b"[0..3]) or true);
    try std.testing.expect(!validVersionName("bad\nname"));
    try std.testing.expect(!validVersionName("c1\u{0085}"));
    try std.testing.expect(validVersionName("1.0 预览"));
}

test "signature matches the Go implementation byte for byte" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i + 1);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    var d = Diag{ .arena = arena.allocator() };
    var m = Manifest{ .app = "nightdesk", .platform = "android", .channel = "stable", .versionCode = 10601, .versionName = "1.6.1-测试", .file = "nightdesk-1.6.1.apk", .size = 300000, .sha256 = "abababababababababababababababababababababababababababababababab", .minVersionCode = 10500, .notes = "修复鼠标\n- second line", .publishedAt = "2026-11-24T16:08:13Z" };
    try sign(&m, kp, arena.allocator(), &d);
    try std.testing.expectEqualStrings("65b60673d6ed884b", m.keyId);
    try std.testing.expectEqualStrings("B9/oPM4+jn8Xa1nSQXwuJUkYEzDVIZ3Eflo6KiecIK4I0Gve/Pnps9CRnZKnpMQEc5YxjVAw4Zr4RKrcQVGvAQ==", m.signature);
    var pkbuf: [44]u8 = undefined;
    try std.testing.expectEqualStrings("ebVWLo/mVPlAeLES6KmLp5AfhTrmlb7X4OORC60ElmQ=", encodePublicKey(&pkbuf, kp.public_key.toBytes()));
    try verify(&m, &.{kp.public_key.toBytes()}, arena.allocator(), &d);
    m.minVersionCode = 1;
    try std.testing.expectError(error.Api, verify(&m, &.{kp.public_key.toBytes()}, arena.allocator(), &d));
}

test "time formatting" {
    var buf: [20]u8 = undefined;
    try std.testing.expectEqualStrings("2026-11-24T16:08:13Z", formatTime(&buf, 1795536493));
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", formatTime(&buf, 0));
}
