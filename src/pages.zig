//! The download site: the app catalog, one page per app, the developer docs
//! and the admin panel. Rendered on the server (the visitor's operating
//! system is read from the User-Agent, so the right download button is there
//! without JavaScript); web/app.js only adds filters, copy buttons and the
//! version history.
const std = @import("std");
const web = @import("moon_web");
const proto = @import("proto.zig");
const api = @import("api.zig");
const admin_mod = @import("admin.zig");
const log = @import("log.zig");
const Context = web.Context;
const Writer = std.Io.Writer;

const css = @embedFile("asset_app_css");
const js = @embedFile("asset_app_js");
const icon = @embedFile("asset_icon_svg");

const DocPage = struct { slug: []const u8, title: []const u8, html: []const u8 };
const docs = [_]DocPage{
    .{ .slug = "Home", .title = "首页", .html = @embedFile("wiki_Home") },
    .{ .slug = "Quick-Start", .title = "快速接入", .html = @embedFile("wiki_Quick-Start") },
    .{ .slug = "REST-API", .title = "REST API 与 JSON-RPC", .html = @embedFile("wiki_REST-API") },
    .{ .slug = "Go-SDK", .title = "Go SDK", .html = @embedFile("wiki_Go-SDK") },
    .{ .slug = "CSharp-SDK", .title = "C# SDK", .html = @embedFile("wiki_CSharp-SDK") },
    .{ .slug = "Android", .title = "Android 应用市场", .html = @embedFile("wiki_Android") },
    .{ .slug = "Publish-CI", .title = "CI 自动发布", .html = @embedFile("wiki_Publish-CI") },
    .{ .slug = "Errors", .title = "错误码", .html = @embedFile("wiki_Errors") },
    .{ .slug = "Admin", .title = "管理面板", .html = @embedFile("wiki_Admin") },
};

var css_v: [8]u8 = undefined;
var js_v: [8]u8 = undefined;
var icon_v: [8]u8 = undefined;

fn shortHash(out: *[8]u8, bytes: []const u8) void {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    const hex = std.fmt.bytesToHex(sum[0..4].*, .lower);
    out.* = hex;
}

pub fn hashAssets() void {
    shortHash(&css_v, css);
    shortHash(&js_v, js);
    shortHash(&icon_v, icon);
}

pub fn assetRoutes(app: *web.App, prefix: []const u8) !void {
    const a = std.heap.smp_allocator;
    const immutable = "public, max-age=31536000, immutable";
    try app.asset(try std.fmt.allocPrint(a, "{s}/assets/app.css", .{prefix}), .{ .bytes = css, .content_type = .CSS, .cache_control = immutable });
    try app.asset(try std.fmt.allocPrint(a, "{s}/assets/app.js", .{prefix}), .{ .bytes = js, .content_type = .JS, .cache_control = immutable });
    try app.asset(try std.fmt.allocPrint(a, "{s}/assets/icon.svg", .{prefix}), .{ .bytes = icon, .content_type = .SVG, .cache_control = immutable });
    try app.asset(try std.fmt.allocPrint(a, "{s}/favicon.ico", .{prefix}), .{ .bytes = icon, .content_type = .SVG, .cache_control = "public, max-age=86400" });
}

pub fn routes(g: web.Group) !void {
    try g.get("/", index);
    try g.get("/apps/:app", appPage);
    try g.get("/docs", docsPage);
    try g.get("/docs/:page", docsPage);
    try g.get("/admin", adminPage);
    try g.post("/admin/login", adminLogin);
    try g.post("/admin/logout", adminLogout);
    try g.post("/admin/apps/:app/:action", adminAction);
}

// ------------------------------------------------------------ HTML writing

const H = struct {
    w: *Writer,

    fn raw(h: H, s: []const u8) !void {
        try h.w.writeAll(s);
    }
    fn print(h: H, comptime fmt: []const u8, args: anytype) !void {
        try h.w.print(fmt, args);
    }
    fn text(h: H, s: []const u8) !void {
        var start: usize = 0;
        for (s, 0..) |c, i| {
            const ent: []const u8 = switch (c) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                '\'' => "&#39;",
                else => continue,
            };
            try h.w.writeAll(s[start..i]);
            try h.w.writeAll(ent);
            start = i + 1;
        }
        try h.w.writeAll(s[start..]);
    }
};

const svg_download = "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><path d=\"M12 3v12\"/><path d=\"m7 10 5 5 5-5\"/><path d=\"M5 21h14\"/></svg>";
const svg_search = "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" aria-hidden=\"true\"><circle cx=\"11\" cy=\"11\" r=\"7\"/><path d=\"m20 20-3.5-3.5\"/></svg>";
const svg_theme = "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" aria-hidden=\"true\"><path d=\"M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8Z\"/></svg>";
const svg_arrow = "<svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><path d=\"M5 12h14\"/><path d=\"m13 6 6 6-6 6\"/></svg>";

const Nav = enum { apps, docs, admin, none };

fn basePath(ctx: *Context) []const u8 {
    const prefix = api.st(ctx).prefix;
    if (prefix.len == 0) return "";
    const p = ctx.path();
    if (std.mem.eql(u8, p, prefix) or std.mem.startsWith(u8, p, prefix) and p.len > prefix.len and p[prefix.len] == '/') return prefix;
    return "";
}

fn head(h: H, ctx: *Context, title: []const u8, description: []const u8, nav: Nav) !void {
    const base = basePath(ctx);
    try h.raw("<!doctype html>\n<html lang=\"zh-CN\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">\n<meta name=\"color-scheme\" content=\"light dark\">\n");
    try h.print("<base href=\"{s}/\">\n<title>", .{base});
    try h.text(title);
    try h.raw("</title>\n<meta name=\"description\" content=\"");
    try h.text(description);
    try h.print("\">\n<link rel=\"icon\" href=\"assets/icon.svg?v={s}\" type=\"image/svg+xml\">\n<link rel=\"stylesheet\" href=\"assets/app.css?v={s}\">\n<script src=\"assets/app.js?v={s}\" defer></script>\n</head>\n", .{ &icon_v, &css_v, &js_v });
    try h.print("<body data-base=\"{s}\">\n<header class=\"topbar\"><div class=\"wrap bar\">\n<a class=\"brand\" href=\"./\"><img src=\"assets/icon.svg?v={s}\" alt=\"\" width=\"28\" height=\"28\"><b>relhub</b><small>release hub</small></a>\n<nav class=\"nav\" aria-label=\"主导航\">", .{ base, &icon_v });
    const items = [_]struct { n: Nav, href: []const u8, label: []const u8 }{
        .{ .n = .apps, .href = "./", .label = "应用" },
        .{ .n = .docs, .href = "docs", .label = "接入文档" },
        .{ .n = .admin, .href = "admin", .label = "管理" },
    };
    for (items) |it| {
        try h.print("<a href=\"{s}\"{s}>{s}</a>", .{ it.href, if (it.n == nav) " aria-current=\"page\"" else "", it.label });
    }
    try h.print("</nav>\n<button class=\"theme-toggle\" type=\"button\" data-theme-toggle aria-label=\"切换深浅色\">{s}</button>\n</div></header>\n<main id=\"main\">\n", .{svg_theme});
}

fn foot(h: H, ctx: *Context) !void {
    const keys = api.st(ctx).svc.keys;
    try h.print("</main>\n<footer class=\"foot\"><div class=\"wrap foot-in\">\n<span>relhub · 发布托管与自动更新 · <span class=\"mono\">{s}</span></span>\n<span>安装包均经 Ed25519 签名（公钥 <code>{s}</code>）并附 SHA-256 校验 · <a href=\"v1/info\">API</a> · <a href=\"docs\">接入文档</a></span>\n</div></footer>\n<div id=\"toast\" class=\"toast\" role=\"status\" aria-live=\"polite\" hidden></div>\n</body>\n</html>\n", .{ api.st(ctx).version, &keys.active_id });
}

fn sendPage(ctx: *Context, status: std.http.Status, out: *Writer.Allocating) !void {
    try ctx.setHeader("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'");
    try ctx.setHeader("Cache-Control", "no-cache");
    try ctx.setHeader("X-Frame-Options", "DENY");
    ctx.html(status, out.written());
}

// ------------------------------------------------------------ platforms

pub const Os = enum {
    windows,
    android,
    linux,
    macos,
    ios,
    other,

    pub fn label(o: Os) []const u8 {
        return switch (o) {
            .windows => "Windows",
            .android => "Android",
            .linux => "Linux",
            .macos => "macOS",
            .ios => "iOS",
            .other => "其他",
        };
    }
};

pub fn classify(platform: []const u8) Os {
    var it = std.mem.tokenizeAny(u8, platform, "-_");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "android") or std.mem.eql(u8, tok, "apk")) return .android;
        if (std.mem.startsWith(u8, tok, "win")) return .windows;
        if (std.mem.eql(u8, tok, "macos") or std.mem.eql(u8, tok, "mac") or std.mem.eql(u8, tok, "darwin") or std.mem.eql(u8, tok, "osx")) return .macos;
        if (std.mem.eql(u8, tok, "ios")) return .ios;
        if (std.mem.eql(u8, tok, "linux")) return .linux;
    }
    return .other;
}

pub fn visitorOs(ctx: *Context) Os {
    const ua = ctx.header("user-agent") orelse return .other;
    if (std.mem.indexOf(u8, ua, "Android") != null) return .android;
    if (std.mem.indexOf(u8, ua, "iPhone") != null or std.mem.indexOf(u8, ua, "iPad") != null) return .ios;
    if (std.mem.indexOf(u8, ua, "Windows") != null) return .windows;
    if (std.mem.indexOf(u8, ua, "Macintosh") != null or std.mem.indexOf(u8, ua, "Mac OS X") != null) return .macos;
    if (std.mem.indexOf(u8, ua, "Linux") != null or std.mem.indexOf(u8, ua, "X11") != null) return .linux;
    return .other;
}

/// "windows-x64-setup-21" -> "Windows x64 · 安装版 21"
fn platformLabel(a: std.mem.Allocator, platform: []const u8) ![]const u8 {
    const o = classify(platform);
    var arch: []const u8 = "";
    var extras: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, platform, "-_");
    while (it.next()) |tok| {
        if (classify(tok) == o and o != .other) continue;
        if (std.mem.eql(u8, tok, "x64") or std.mem.eql(u8, tok, "amd64") or std.mem.eql(u8, tok, "x86_64")) {
            arch = "x64";
        } else if (std.mem.eql(u8, tok, "arm64") or std.mem.eql(u8, tok, "aarch64")) {
            arch = "arm64";
        } else if (std.mem.eql(u8, tok, "x86") or std.mem.eql(u8, tok, "386")) {
            arch = "x86";
        } else {
            const word: []const u8 = if (std.mem.eql(u8, tok, "setup") or std.mem.eql(u8, tok, "installer")) "安装版" else if (std.mem.eql(u8, tok, "portable")) "便携版" else if (std.mem.eql(u8, tok, "patch")) "增量补丁" else if (std.mem.eql(u8, tok, "host")) "被控端" else if (std.mem.eql(u8, tok, "server")) "服务端" else tok;
            try extras.append(a, word);
        }
    }
    var out: Writer.Allocating = .init(a);
    try out.writer.writeAll(if (o == .other) platform else o.label());
    if (arch.len > 0) try out.writer.print(" {s}", .{arch});
    if (extras.items.len > 0 and o != .other) try out.writer.print(" · {s}", .{try std.mem.join(a, " ", extras.items)});
    return out.written();
}

/// How good a platform is as the one-click download for its operating system.
fn platformScore(platform: []const u8) i32 {
    var score: i32 = 100;
    var it = std.mem.tokenizeAny(u8, platform, "-_");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "patch") or std.mem.eql(u8, tok, "host") or std.mem.eql(u8, tok, "debug") or std.mem.eql(u8, tok, "symbols") or std.mem.eql(u8, tok, "server")) score -= 40;
        if (std.mem.eql(u8, tok, "setup") or std.mem.eql(u8, tok, "installer")) score += 6;
        if (std.mem.eql(u8, tok, "portable")) score += 2;
        if (std.mem.eql(u8, tok, "arm64") or std.mem.eql(u8, tok, "aarch64")) score -= 3;
        if (tok.len > 0 and std.ascii.isDigit(tok[0]) and !std.mem.eql(u8, tok, "386")) score -= 12;
    }
    return score;
}

fn channelRank(name: []const u8) u8 {
    if (std.mem.eql(u8, name, "stable")) return 0;
    if (std.mem.eql(u8, name, "beta")) return 1;
    if (std.mem.eql(u8, name, "preview")) return 2;
    return 3;
}

/// The channel a visitor gets by default: stable first, then beta, preview, the rest.
fn bestChannel(p: proto.PlatformInfo) ?proto.NamedChannel {
    var best: ?proto.NamedChannel = null;
    for (p.channels) |c| {
        if (best == null or channelRank(c.name) < channelRank(best.?.name)) best = c;
    }
    return best;
}

const Pick = struct { platform: []const u8, channel: proto.NamedChannel };

fn recommend(app: proto.App, os: Os) ?Pick {
    var best: ?Pick = null;
    var best_score: i32 = std.math.minInt(i32);
    for (app.platforms) |p| {
        if (classify(p.platform) != os) continue;
        const ch = bestChannel(p) orelse continue;
        const s = platformScore(p.platform) - @as(i32, channelRank(ch.name)) * 5;
        if (s > best_score) {
            best_score = s;
            best = .{ .platform = p.platform, .channel = ch };
        }
    }
    return best;
}

fn humanBytes(a: std.mem.Allocator, n: i64) []const u8 {
    const f: f64 = @floatFromInt(n);
    if (n >= 1 << 30) return std.fmt.allocPrint(a, "{d:.2} GB", .{f / (1 << 30)}) catch "";
    if (n >= 1 << 20) return std.fmt.allocPrint(a, "{d:.1} MB", .{f / (1 << 20)}) catch "";
    if (n >= 1 << 10) return std.fmt.allocPrint(a, "{d:.0} KB", .{f / (1 << 10)}) catch "";
    return std.fmt.allocPrint(a, "{d} B", .{n}) catch "";
}

fn day(ts: []const u8) []const u8 {
    return if (ts.len >= 10) ts[0..10] else ts;
}

fn stamp(a: std.mem.Allocator, ts: []const u8) []const u8 {
    if (ts.len < 16) return ts;
    return std.fmt.allocPrint(a, "{s} {s} UTC", .{ ts[0..10], ts[11..16] }) catch ts;
}

fn hue(id: []const u8) u32 {
    var h: u32 = 2166136261;
    for (id) |c| h = (h ^ c) *% 16777619;
    return h % 360;
}

/// The first character of the name, upper-cased when it is a Latin letter.
fn monogram(name: []const u8) []const u8 {
    if (name.len == 0) return "?";
    const n = std.unicode.utf8ByteSequenceLength(name[0]) catch 1;
    return name[0..@min(n, name.len)];
}

fn writeMonogram(h: H, app: proto.App, big: bool) !void {
    const m = monogram(app.name);
    try h.print("<span class=\"mono-tile hue-{d}{s}\" aria-hidden=\"true\">", .{ hue(app.id) % 12, if (big) " big" else "" });
    if (m.len == 1) {
        try h.raw(&.{std.ascii.toUpper(m[0])});
    } else {
        try h.text(m);
    }
    try h.raw("</span>");
}

fn downloadHref(a: std.mem.Allocator, app: []const u8, platform: []const u8, channel: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "v1/apps/{s}/{s}/latest/download?channel={s}", .{ app, platform, channel });
}

fn osList(a: std.mem.Allocator, app: proto.App) ![]const u8 {
    var seen = std.EnumSet(Os).empty;
    for (app.platforms) |p| if (p.channels.len > 0) seen.insert(classify(p.platform));
    var parts: std.ArrayList([]const u8) = .empty;
    var it = seen.iterator();
    while (it.next()) |o| try parts.append(a, @tagName(o));
    return std.mem.join(a, " ", parts.items);
}

// ------------------------------------------------------------ catalog

fn index(ctx: *Context) !void {
    const a = ctx.allocator;
    const st = api.st(ctx);
    const apps = try st.svc.st.listApps(a, .{});
    var totals = try st.svc.st.downloadTotals(a);
    const os = visitorOs(ctx);

    var packages: usize = 0;
    var downloads: i64 = 0;
    var newest: ?struct { app: proto.App, platform: []const u8, ch: proto.NamedChannel } = null;
    for (apps) |app| {
        downloads += totals.get(app.id) orelse 0;
        for (app.platforms) |p| {
            if (p.channels.len > 0) packages += 1;
            for (p.channels) |c| {
                if (newest == null or std.mem.order(u8, c.info.publishedAt, newest.?.ch.info.publishedAt) == .gt) newest = .{ .app = app, .platform = p.platform, .ch = c };
            }
        }
    }

    var out: Writer.Allocating = .init(a);
    const h = H{ .w = &out.writer };
    try head(h, ctx, "relhub · 应用下载", "下载本站托管的应用。每个安装包都经过 Ed25519 签名与 SHA-256 校验，应用也能通过 API 自动更新。", .apps);

    try h.raw("<section class=\"wrap hero\">\n<div>\n<p class=\"eyebrow\">Release hub · 自托管发布与自动更新</p>\n<h1>每一个版本，<br>都带着<em>签名</em>出厂。</h1>\n");
    try h.raw("<p class=\"lead\">这里是本站应用的官方下载处。安装包由服务器用 Ed25519 签名，并附上 SHA-256；客户端会先验证签名和校验和，再安装更新。</p>\n<div class=\"hero-actions\">");
    try h.print("<a class=\"btn btn-signal\" href=\"#catalog\">{s}浏览全部应用</a><a class=\"btn btn-ghost\" href=\"docs/Quick-Start\">开发者接入 {s}</a></div>\n", .{ svg_download, svg_arrow });
    try h.print("<div class=\"facts\"><div><b>{d}</b><span>应用</span></div><div><b>{d}</b><span>平台包</span></div><div><b>{d}</b><span>累计下载</span></div><div><b class=\"mono\">{s}</b><span>签名公钥</span></div></div>\n</div>\n", .{ apps.len, packages, downloads, st.svc.keys.active_id[0..8] });

    if (newest) |n| {
        const href = try std.fmt.allocPrint(a, "apps/{s}", .{n.app.id});
        try h.raw("<aside class=\"ticket\" aria-label=\"最新发布\">\n<div class=\"ticket-head\"><p class=\"eyebrow\">最新发布 · Latest</p><span class=\"stamp\">SIGNED</span></div>\n<h2><a href=\"");
        try h.text(href);
        try h.raw("\">");
        try h.text(n.app.name);
        try h.raw("</a></h2>\n<div class=\"ver\">v");
        try h.text(n.ch.info.versionName);
        try h.print(" · #{d}</div>\n<dl><dt>平台</dt><dd>", .{n.ch.info.versionCode});
        try h.text(try platformLabel(a, n.platform));
        try h.raw("</dd><dt>渠道</dt><dd>");
        try h.text(n.ch.name);
        try h.raw("</dd><dt>发布</dt><dd>");
        try h.text(stamp(a, n.ch.info.publishedAt));
        try h.print("</dd><dt>大小</dt><dd>{s}</dd><dt>SHA-256</dt><dd>{s}…</dd><dt>Key</dt><dd>{s}</dd></dl>\n<div class=\"barcode\" aria-hidden=\"true\"></div>\n</aside>\n", .{ humanBytes(a, n.ch.info.size), n.ch.info.sha256[0..@min(24, n.ch.info.sha256.len)], &st.svc.keys.active_id });
    }
    try h.raw("</section>\n");

    // Toolbar.
    try h.raw("<section class=\"wrap\" id=\"catalog\">\n<div class=\"toolbar\" role=\"search\">\n<label class=\"search\"><span class=\"sr\">搜索应用</span>");
    try h.raw(svg_search);
    try h.raw("<input id=\"q\" type=\"search\" placeholder=\"搜索应用、平台或简介（按 / 聚焦）\" autocomplete=\"off\"></label>\n<div class=\"seg\" role=\"group\" aria-label=\"按系统筛选\">");
    try h.raw("<button type=\"button\" data-os-filter=\"\" aria-pressed=\"true\">全部</button>");
    for ([_]Os{ .windows, .android, .linux, .macos }) |o| {
        try h.print("<button type=\"button\" data-os-filter=\"{s}\" aria-pressed=\"false\">{s}{s}</button>", .{ @tagName(o), o.label(), if (o == os) "<span class=\"you\">你</span>" else "" });
    }
    try h.print("</div>\n<select id=\"sort\" class=\"select\" aria-label=\"排序\"><option value=\"updated\">最近更新</option><option value=\"downloads\">下载最多</option><option value=\"name\">名称</option></select>\n<span class=\"count\" id=\"count\">{d} 个应用</span>\n</div>\n<div class=\"grid\" id=\"apps\">\n", .{apps.len});

    // Newest first without JavaScript, too.
    const sorted = try a.dupe(proto.App, apps);
    std.mem.sort(proto.App, sorted, {}, struct {
        fn less(_: void, x: proto.App, y: proto.App) bool {
            return std.mem.order(u8, x.lastPublished(), y.lastPublished()) == .gt;
        }
    }.less);
    for (sorted, 0..) |app, i| try card(h, a, app, os, totals.get(app.id) orelse 0, i);
    try h.raw("<p class=\"empty\" id=\"empty\" hidden>没有符合条件的应用。换个关键词或系统试试。</p>\n");
    if (apps.len == 0) try h.raw("<p class=\"empty\">这里还没有应用。管理员用 <code>relhub app create</code> 建好应用、发布第一个版本后，它就会出现在这里。</p>\n");
    try h.raw("</div>\n</section>\n");
    try foot(h, ctx);
    try sendPage(ctx, .ok, &out);
}

fn card(h: H, a: std.mem.Allocator, app: proto.App, os: Os, downloads: i64, i: usize) !void {
    var latest: ?proto.NamedChannel = null;
    for (app.platforms) |p| if (bestChannel(p)) |c| {
        if (latest == null or std.mem.order(u8, c.info.publishedAt, latest.?.info.publishedAt) == .gt) latest = c;
    };
    var search: Writer.Allocating = .init(a);
    try search.writer.print("{s} {s} {s}", .{ app.name, app.id, app.description });
    for (app.platforms) |p| try search.writer.print(" {s} {s}", .{ p.platform, classify(p.platform).label() });
    const hay = try std.ascii.allocLowerString(a, search.written());

    _ = i;
    try h.raw("<article class=\"card\" data-name=\"");
    try h.text(app.name);
    try h.raw("\" data-search=\"");
    try h.text(hay);
    try h.print("\" data-os=\"{s}\" data-updated=\"", .{try osList(a, app)});
    try h.text(app.lastPublished());
    try h.print("\" data-downloads=\"{d}\">\n<div class=\"card-head\">", .{downloads});
    try writeMonogram(h, app, false);
    try h.raw("<div><h3><a href=\"apps/");
    try h.text(app.id);
    try h.raw("\">");
    try h.text(app.name);
    try h.raw("</a></h3><div class=\"id\">");
    try h.text(app.id);
    try h.raw("</div></div></div>\n<p class=\"desc\">");
    try h.text(if (app.description.len > 0) app.description else "暂无简介");
    try h.raw("</p>\n<div class=\"card-meta\">");
    if (latest) |l| {
        try h.raw("<span class=\"ver\">v");
        try h.text(l.info.versionName);
        try h.raw("</span><time datetime=\"");
        try h.text(l.info.publishedAt);
        try h.print("\">更新于 {s}</time>", .{day(l.info.publishedAt)});
    }
    try h.raw("</div>\n<div class=\"card-meta\">");
    var seen = std.EnumSet(Os).empty;
    for (app.platforms) |p| {
        const o = classify(p.platform);
        if (seen.contains(o)) continue;
        seen.insert(o);
        try h.print("<span class=\"chip os-{s}\"><i></i>{s}</span>", .{ @tagName(o), o.label() });
    }
    try h.raw("</div>\n<div class=\"card-actions\">");
    if (recommend(app, os)) |pick| {
        try h.raw("<a class=\"btn btn-signal\" href=\"");
        try h.text(try downloadHref(a, app.id, pick.platform, pick.channel.name));
        try h.print("\" download>{s}下载 {s} 版<span class=\"meta\">{s}</span></a>", .{ svg_download, os.label(), humanBytes(a, pick.channel.info.size) });
    } else {
        try h.raw("<a class=\"btn btn-ghost\" href=\"apps/");
        try h.text(app.id);
        try h.print("\">查看全部下载 {s}</a>", .{svg_arrow});
    }
    if (downloads > 0) try h.print("<span class=\"dl-count\">{d}<br>次下载</span>", .{downloads});
    try h.raw("</div>\n</article>\n");
}

// ------------------------------------------------------------ app page

/// Release notes are Markdown-ish: headings, lists, paragraphs, `code`, **bold**.
fn writeNotes(h: H, notes: []const u8) !void {
    var in_list = false;
    var in_para = false;
    var lines = std.mem.splitScalar(u8, notes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r ");
        const t = std.mem.trimStart(u8, line, " ");
        const is_item = std.mem.startsWith(u8, t, "- ") or std.mem.startsWith(u8, t, "* ");
        if (t.len == 0 or is_item or std.mem.startsWith(u8, t, "#")) {
            if (in_para) {
                try h.raw("</p>");
                in_para = false;
            }
        }
        if (!is_item and in_list) {
            try h.raw("</ul>");
            in_list = false;
        }
        if (t.len == 0) continue;
        if (std.mem.startsWith(u8, t, "#")) {
            var n: usize = 0;
            while (n < t.len and t[n] == '#') n += 1;
            try h.raw(if (n <= 2) "<h4>" else "<h5>");
            try inline_(h, std.mem.trim(u8, t[n..], " "));
            try h.raw(if (n <= 2) "</h4>" else "</h5>");
            continue;
        }
        if (is_item) {
            if (!in_list) {
                try h.raw("<ul>");
                in_list = true;
            }
            try h.raw("<li>");
            try inline_(h, t[2..]);
            try h.raw("</li>");
            continue;
        }
        if (!in_para) {
            try h.raw("<p>");
            in_para = true;
        } else {
            try h.raw("<br>");
        }
        try inline_(h, t);
    }
    if (in_para) try h.raw("</p>");
    if (in_list) try h.raw("</ul>");
}

fn inline_(h: H, s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, '`')) |e| {
                try h.raw("<code>");
                try h.text(s[i + 1 .. e]);
                try h.raw("</code>");
                i = e + 1;
                continue;
            }
        }
        if (i + 1 < s.len and s[i] == '*' and s[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, s, i + 2, "**")) |e| {
                try h.raw("<strong>");
                try h.text(s[i + 2 .. e]);
                try h.raw("</strong>");
                i = e + 2;
                continue;
            }
        }
        const next = std.mem.indexOfAnyPos(u8, s, i + 1, "`*") orelse s.len;
        try h.text(s[i..next]);
        i = next;
    }
}

fn appPage(ctx: *Context) !void {
    const a = ctx.allocator;
    const st = api.st(ctx);
    var d = api.diag(ctx);
    const id = api.param(ctx, "app");
    const app = st.svc.getApp(a, &d, .{}, id) catch |err| {
        d.absorb(err);
        return notFoundPage(ctx, d.code, d.message);
    };
    var totals = try st.svc.st.downloadTotals(a);
    const os = visitorOs(ctx);
    const base = basePath(ctx);
    const public = if (st.public_url.len > 0) st.public_url else "https://release.example.com";

    var out: Writer.Allocating = .init(a);
    const h = H{ .w = &out.writer };
    const title = try std.fmt.allocPrint(a, "{s} 下载 · relhub", .{app.name});
    try head(h, ctx, title, if (app.description.len > 0) app.description else title, .apps);

    try h.raw("<div class=\"wrap\">\n<p class=\"crumbs\"><a href=\"./\">应用</a> / ");
    try h.text(app.id);
    try h.raw("</p>\n<section class=\"app-hero\">\n<div>\n<div class=\"app-title\">");
    try writeMonogram(h, app, true);
    try h.raw("<div><h1>");
    try h.text(app.name);
    try h.raw("</h1><div class=\"id\">");
    try h.text(app.id);
    try h.raw("</div></div></div>\n<p class=\"app-desc\">");
    try h.text(if (app.description.len > 0) app.description else "暂无简介。");
    try h.raw("</p>\n<div class=\"app-facts\">");
    const last = app.lastPublished();
    if (last.len > 0) try h.print("<span class=\"chip\">更新于 {s}</span>", .{day(last)});
    try h.print("<span class=\"chip\">{d} 个平台</span><span class=\"chip\">上架于 {s}</span>", .{ app.platforms.len, day(app.createdAt) });
    const dl = totals.get(app.id) orelse 0;
    if (dl > 0) try h.print("<span class=\"chip\">{d} 次下载</span>", .{dl});
    try h.raw("<span class=\"chip chip-ok\">Ed25519 已签名</span></div>\n</div>\n");

    // The recommended download for this visitor, and the other systems.
    try h.raw("<aside class=\"recommend\">\n<div class=\"recommend-top\">");
    if (recommend(app, os)) |pick| {
        try h.print("<p class=\"eyebrow\">为你的 {s} 推荐</p><h2>", .{os.label()});
        try h.text(try platformLabel(a, pick.platform));
        try h.raw("</h2><div class=\"ver\">v");
        try h.text(pick.channel.info.versionName);
        try h.print("</div><div class=\"sub\">{s} · {s} · 渠道 ", .{ humanBytes(a, pick.channel.info.size), day(pick.channel.info.publishedAt) });
        try h.text(pick.channel.name);
        try h.raw("</div><a class=\"btn btn-signal btn-block\" href=\"");
        try h.text(try downloadHref(a, app.id, pick.platform, pick.channel.name));
        try h.print("\" download>{s}立即下载</a>", .{svg_download});
    } else {
        try h.print("<p class=\"eyebrow\">选择你的系统</p><h2>暂无 {s} 版本</h2><div class=\"sub\">请从下方选择适合你设备的安装包。</div>", .{os.label()});
    }
    try h.raw("</div>\n<div class=\"recommend-other\"><p class=\"eyebrow\">全部平台</p><ul>");
    for (app.platforms) |p| {
        const ch = bestChannel(p) orelse continue;
        try h.raw("<li><a href=\"");
        try h.text(try downloadHref(a, app.id, p.platform, ch.name));
        try h.raw("\" download><span>");
        try h.text(try platformLabel(a, p.platform));
        try h.print("</span><span>{s}</span></a></li>", .{humanBytes(a, ch.info.size)});
    }
    try h.raw("</ul></div>\n</aside>\n</section>\n");

    // Every platform with its channels.
    try h.print("<div class=\"section-title\"><h2>下载与版本</h2><span class=\"note\">直链长期有效：/latest/download 始终指向渠道的当前版本</span></div>\n<div class=\"platforms\">\n", .{});
    for (app.platforms, 0..) |p, pi| {
        const best = bestChannel(p);
        try h.print("<section class=\"plat\" id=\"p-{s}\">\n<div class=\"plat-head\"><h3><span class=\"chip os-{s}\"><i></i>{s}</span>", .{ p.platform, @tagName(classify(p.platform)), classify(p.platform).label() });
        try h.text(try platformLabel(a, p.platform));
        try h.raw(" <span class=\"raw\">");
        try h.text(p.platform);
        try h.raw("</span></h3><div class=\"tabs\">");
        const chans = try a.dupe(proto.NamedChannel, p.channels);
        std.mem.sort(proto.NamedChannel, chans, {}, struct {
            fn less(_: void, x: proto.NamedChannel, y: proto.NamedChannel) bool {
                const rx = channelRank(x.name);
                const ry = channelRank(y.name);
                return if (rx != ry) rx < ry else std.mem.order(u8, x.name, y.name) == .lt;
            }
        }.less);
        if (chans.len > 1) for (chans) |c| {
            const on = best != null and std.mem.eql(u8, c.name, best.?.name);
            try h.print("<a href=\"#p-{s}\" data-chan=\"{s}\" aria-current=\"{s}\">{s}</a>", .{ p.platform, c.name, if (on) "true" else "false", c.name });
        };
        try h.raw("</div></div>\n");
        if (chans.len == 0) try h.raw("<div class=\"chan on\"><p class=\"muted\">这个平台还没有渠道提供版本。</p></div>");
        for (chans, 0..) |c, ci| {
            const on = best != null and std.mem.eql(u8, c.name, best.?.name);
            const info = c.info;
            try h.print("<div class=\"chan{s}\" data-channel=\"{s}\">\n<div><div class=\"ver\">v", .{ if (on) " on" else "", c.name });
            try h.text(info.versionName);
            try h.print(" <span class=\"chip\">{s}</span></div><div class=\"facts-row\"><span>#{d}</span><span>{s}</span><span>发布于 {s}</span>", .{ c.name, info.versionCode, humanBytes(a, info.size), stamp(a, info.publishedAt) });
            if (info.minVersionCode > 0) try h.print("<span class=\"chip chip-warn\">低于 #{d} 必须更新</span>", .{info.minVersionCode});
            try h.raw("</div></div>\n<div class=\"actions\"><a class=\"btn btn-signal\" href=\"");
            try h.text(try downloadHref(a, app.id, p.platform, c.name));
            try h.print("\" download>{s}下载</a></div>\n", .{svg_download});
            if (info.notes.len > 0) {
                try h.raw("<div class=\"notes\">");
                try writeNotes(h, info.notes);
                try h.raw("</div>\n");
            }
            try h.print("<div class=\"hash\"><b>SHA-256</b><code id=\"sha-{d}-{d}\">{s}</code><button class=\"copy\" type=\"button\" data-copy=\"sha-{d}-{d}\">复制</button></div>\n</div>\n", .{ pi, ci, info.sha256, pi, ci });
        }
        try h.raw("<details class=\"history\" data-history=\"");
        try h.text(app.id);
        try h.raw("/");
        try h.text(p.platform);
        try h.raw("\"><summary>历史版本</summary><div class=\"hist-body\"><p class=\"muted\">加载中…</p></div></details>\n</section>\n");
    }
    if (app.platforms.len == 0) try h.raw("<p class=\"empty\">这个应用还没有发布任何版本。</p>\n");
    try h.raw("</div>\n");

    // Integration snippets.
    const first_platform = if (app.platforms.len > 0) app.platforms[0].platform else "win-x64";
    try h.raw("<div class=\"section-title\"><h2>开发者接入</h2><span class=\"note\">客户端校验签名与 SHA-256 后再安装</span></div>\n<div class=\"dev\">\n");
    const snippets = [_]struct { title: []const u8, id: []const u8, fmt: []const u8 }{
        .{ .title = "检查更新 · curl", .id = "s-curl", .fmt = "curl \"{s}{s}/v1/apps/{s}/check?platform={s}&channel=stable&versionCode=<当前版本号>\"" },
        .{ .title = "Go SDK", .id = "s-go", .fmt = "c, _ := relclient.New(\"{s}{s}\", relclient.WithTrustedKeys(pinnedKey))\nu, err := c.Check(ctx, relclient.Target{{App: \"{s}\", Platform: \"{s}\"}}, installed)\nif err == nil && u.UpdateAvailable {{\n    err = c.Download(ctx, *u.Manifest, path, nil) // 断点续传 + 校验\n}}" },
        .{ .title = "C# SDK", .id = "s-cs", .fmt = "using var client = new RelhubClient(\"{s}{s}\",\n    new RelhubClientOptions().TrustKey(pinnedPublicKey));\nvar update = await client.CheckAsync(new Target(\"{s}\", \"{s}\"), installed);\nif (update.UpdateAvailable)\n    await client.DownloadAsync(update.Manifest!, \"update.bin\");" },
    };
    inline for (snippets) |sn| {
        try h.print("<div class=\"code-card\"><header><span>{s}</span><button class=\"copy\" type=\"button\" data-copy=\"{s}\">复制</button></header><pre id=\"{s}\">", .{ sn.title, sn.id, sn.id });
        try h.text(try std.fmt.allocPrint(a, sn.fmt, .{ public, base, app.id, first_platform }));
        try h.raw("</pre></div>\n");
    }
    var pkb: [44]u8 = undefined;
    try h.print("<p class=\"dev-note\">签名公钥 <code>{s}</code>（keyId <code>{s}</code>）。请把公钥固定在应用里，不要在运行时从服务器获取。完整说明见 <a href=\"docs/Quick-Start\">快速接入</a>。</p>\n</div>\n</div>\n", .{ proto.encodePublicKey(&pkb, st.svc.keys.active), &st.svc.keys.active_id });
    try foot(h, ctx);
    try sendPage(ctx, .ok, &out);
}

fn notFoundPage(ctx: *Context, code: proto.Code, message: []const u8) !void {
    const a = ctx.allocator;
    var out: Writer.Allocating = .init(a);
    const h = H{ .w = &out.writer };
    try head(h, ctx, "找不到这个应用 · relhub", "找不到这个应用", .apps);
    try h.raw("<section class=\"wrap login\"><div class=\"login-form\"><p class=\"eyebrow\">");
    try h.raw(if (code == .app_delisted) "已下架" else "404");
    try h.raw("</p><h1>");
    try h.raw(if (code == .app_delisted) "这个应用已下架" else "找不到这个应用");
    try h.raw("</h1><p class=\"muted\">");
    try h.text(message);
    try h.raw("</p><a class=\"btn btn-ghost\" href=\"./\">返回应用列表</a></div></section>\n");
    try foot(h, ctx);
    try sendPage(ctx, code.httpStatus(), &out);
}

// ------------------------------------------------------------ docs

fn docsPage(ctx: *Context) !void {
    const a = ctx.allocator;
    const slug = if (ctx.param("page")) |p| p else "Home";
    var page: ?DocPage = null;
    for (docs) |dp| if (std.mem.eql(u8, dp.slug, slug)) {
        page = dp;
    };
    var out: Writer.Allocating = .init(a);
    const h = H{ .w = &out.writer };
    const p = page orelse {
        try head(h, ctx, "找不到文档 · relhub", "找不到文档", .docs);
        try h.raw("<section class=\"wrap login\"><div class=\"login-form\"><p class=\"eyebrow\">404</p><h1>找不到这篇文档</h1><a class=\"btn btn-ghost\" href=\"docs\">回到文档首页</a></div></section>\n");
        try foot(h, ctx);
        return sendPage(ctx, .not_found, &out);
    };
    try head(h, ctx, try std.fmt.allocPrint(a, "{s} · relhub 接入文档", .{p.title}), "relhub 开发者文档：发布托管、签名清单与自动更新的接入方法。", .docs);
    try h.raw("<div class=\"wrap docs\">\n<aside class=\"docs-nav\"><p class=\"eyebrow\">接入文档</p><nav aria-label=\"文档目录\"><ul>");
    for (docs) |dp| {
        try h.print("<li><a href=\"docs/{s}\"{s}>{s}</a></li>", .{ dp.slug, if (std.mem.eql(u8, dp.slug, p.slug)) " aria-current=\"page\"" else "", dp.title });
    }
    try h.raw("</ul></nav></aside>\n<article class=\"prose\" id=\"doc\">\n");
    try h.raw(p.html);
    try h.raw("</article>\n<aside class=\"docs-toc\"><p class=\"eyebrow\">本页内容</p><ul>");
    // Table of contents from the <h2 id="..."> headings.
    var rest: []const u8 = p.html;
    while (std.mem.indexOf(u8, rest, "<h2 id=\"")) |i| {
        rest = rest[i + 8 ..];
        const q = std.mem.indexOfScalar(u8, rest, '"') orelse break;
        const anchor = rest[0..q];
        const gt = std.mem.indexOfScalarPos(u8, rest, q, '>') orelse break;
        const end = std.mem.indexOfPos(u8, rest, gt, "</h2>") orelse break;
        try h.print("<li><a href=\"docs/{s}#{s}\">{s}</a></li>", .{ p.slug, anchor, rest[gt + 1 .. end] });
        rest = rest[end..];
    }
    try h.raw("</ul></aside>\n</div>\n");
    try foot(h, ctx);
    try sendPage(ctx, .ok, &out);
}

// ------------------------------------------------------------ admin

fn clientId(ctx: *Context) []const u8 {
    if (ctx.header("x-forwarded-for")) |v| {
        const first = std.mem.trim(u8, v[0 .. std.mem.indexOfScalar(u8, v, ',') orelse v.len], " ");
        if (first.len > 0) return first;
    }
    if (ctx.header("x-real-ip")) |v| return v;
    return "direct";
}

fn session(ctx: *Context) ?[]const u8 {
    const tok = ctx.cookie(admin_mod.cookie_name) orelse return null;
    if (!api.st(ctx).admin.valid(tok)) return null;
    return tok;
}

fn csrfFor(tok: []const u8) [32]u8 {
    var sum: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("relhub-admin-csrf:");
    hasher.update(tok);
    hasher.final(&sum);
    return std.fmt.bytesToHex(sum[0..16].*, .lower);
}

fn adminPage(ctx: *Context) !void {
    const st = api.st(ctx);
    if (!st.admin.enabled()) return loginPage(ctx, .ok, "管理面板未启用：服务端没有配置 RELHUB_ADMIN_PASSWORD_HASH。");
    const tok = session(ctx) orelse return loginPage(ctx, .ok, null);
    const a = ctx.allocator;
    const apps = try st.svc.st.listApps(a, .{ .admin = true });
    var totals = try st.svc.st.downloadTotals(a);
    const tokens = try st.svc.st.listTokens(a);
    const health = try st.svc.st.health(a);
    const csrf = csrfFor(tok);

    var delisted: usize = 0;
    var downloads: i64 = 0;
    for (apps) |app| {
        if (app.delisted) delisted += 1;
        downloads += totals.get(app.id) orelse 0;
    }

    var out: Writer.Allocating = .init(a);
    const h = H{ .w = &out.writer };
    try head(h, ctx, "管理 · relhub", "relhub 管理面板", .admin);
    try h.raw("<section class=\"wrap admin\">\n<div class=\"admin-head\"><div><p class=\"eyebrow\">Admin</p><h1>管理面板</h1><p class=\"muted\">下架后，匿名访问者看不到这个应用，检查更新和下载都会收到 <code>app_delisted</code>；应用自己的 token 仍可发布。</p></div>");
    try h.print("<form method=\"post\" action=\"admin/logout\"><input type=\"hidden\" name=\"csrf\" value=\"{s}\"><button class=\"btn btn-ghost btn-small\" type=\"submit\">退出登录</button></form></div>\n", .{&csrf});
    if (api.query(ctx, "done").len > 0) {
        try h.raw("<div class=\"alert ok\">已完成：");
        try h.text(api.query(ctx, "done"));
        try h.raw("</div>\n");
    }
    try h.print("<div class=\"tiles\"><div class=\"tile\"><b>{d}</b><span>应用</span></div><div class=\"tile\"><b>{d}</b><span>已下架</span></div><div class=\"tile\"><b>{d}</b><span>累计下载</span></div><div class=\"tile\"><b>{d}</b><span>API token</span></div><div class=\"tile\"><b>{s}</b><span>健康检查</span></div></div>\n", .{ apps.len, delisted, downloads, tokens.len, if (health.len == 0) "正常" else "异常" });
    for (health) |problem| {
        try h.raw("<div class=\"alert\">");
        try h.text(problem);
        try h.raw("</div>\n");
    }
    try h.raw("<div class=\"table-wrap\"><table class=\"table\"><thead><tr><th>应用</th><th>状态</th><th>平台</th><th>最近发布</th><th>下载</th><th></th></tr></thead><tbody>\n");
    for (apps) |app| {
        try h.raw("<tr><td><a href=\"apps/");
        try h.text(app.id);
        try h.raw("\"><b>");
        try h.text(app.name);
        try h.raw("</b></a><div class=\"id\">");
        try h.text(app.id);
        try h.raw("</div></td><td>");
        if (app.delisted) {
            try h.raw("<span class=\"chip chip-signal\">已下架</span>");
        } else {
            try h.raw("<span class=\"chip chip-ok\">公开</span>");
        }
        try h.print("</td><td>{d}</td><td class=\"mono\">{s}</td><td class=\"mono\">{d}</td><td>", .{ app.platforms.len, day(app.lastPublished()), totals.get(app.id) orelse 0 });
        try h.raw("<form method=\"post\" action=\"admin/apps/");
        try h.text(app.id);
        try h.print("/{s}\"><input type=\"hidden\" name=\"csrf\" value=\"{s}\"><button class=\"btn btn-small {s}\" type=\"submit\">{s}</button></form></td></tr>\n", .{ if (app.delisted) "relist" else "delist", &csrf, if (app.delisted) "" else "btn-ghost", if (app.delisted) "重新上架" else "下架" });
    }
    try h.raw("</tbody></table></div>\n");
    try h.raw("<div class=\"section-title\"><h2>API token</h2><span class=\"note\">签发与吊销请用 relhub token create / revoke</span></div>\n<div class=\"table-wrap\"><table class=\"table\"><thead><tr><th>ID</th><th>名称</th><th>范围</th><th>签发时间</th></tr></thead><tbody>\n");
    for (tokens) |t| {
        try h.print("<tr><td class=\"mono\">{s}</td><td>", .{t.id});
        try h.text(t.name);
        try h.raw("</td><td class=\"mono\">");
        if (t.admin) try h.raw("admin") else try h.text(try std.mem.join(a, ", ", t.apps));
        try h.print("</td><td class=\"mono\">{s}</td></tr>\n", .{stamp(a, t.createdAt)});
    }
    if (tokens.len == 0) try h.raw("<tr><td colspan=\"4\" class=\"muted\">还没有签发 token（内置的管理员 token 不在此列）。</td></tr>\n");
    try h.raw("</tbody></table></div>\n</section>\n");
    try foot(h, ctx);
    try ctx.setHeader("Cache-Control", "no-store");
    try sendPage(ctx, .ok, &out);
}

fn loginPage(ctx: *Context, status: std.http.Status, message: ?[]const u8) !void {
    const a = ctx.allocator;
    const st = api.st(ctx);
    var out: Writer.Allocating = .init(a);
    const h = H{ .w = &out.writer };
    try head(h, ctx, "管理员登录 · relhub", "relhub 管理员登录", .admin);
    try h.raw("<section class=\"wrap login\"><form class=\"login-form\" method=\"post\" action=\"admin/login\"><p class=\"eyebrow\">Admin</p><h1>管理员登录</h1><p class=\"muted\">登录后可以下架或重新上架本站的应用。</p>");
    if (st.admin.enabled()) {
        try h.raw("<label for=\"pw\">密码</label><input id=\"pw\" name=\"password\" type=\"password\" autocomplete=\"current-password\" required autofocus maxlength=\"256\"><button class=\"btn btn-block\" type=\"submit\">登录</button>");
    }
    if (message) |m| {
        try h.raw("<div class=\"alert\">");
        try h.text(m);
        try h.raw("</div>");
    }
    try h.raw("</form></section>\n");
    try foot(h, ctx);
    try ctx.setHeader("Cache-Control", "no-store");
    try sendPage(ctx, status, &out);
}

fn redirectAdmin(ctx: *Context, suffix: []const u8) !void {
    try ctx.setHeader("Cache-Control", "no-store");
    try ctx.redirect(.see_other, try std.fmt.allocPrint(ctx.allocator, "{s}/admin{s}", .{ basePath(ctx), suffix }));
}

fn adminLogin(ctx: *Context) !void {
    const st = api.st(ctx);
    if (!st.admin.enabled()) return loginPage(ctx, .not_found, "管理面板未启用。");
    const client = clientId(ctx);
    if (!st.admin.allowed(client)) return loginPage(ctx, .too_many_requests, "密码错误次数太多，请 15 分钟后再试。");
    const pw = (ctx.form("password") catch null) orelse "";
    const tok = (try st.admin.login(client, pw)) orelse {
        log.warn("admin login failed", .{ .client = client });
        return loginPage(ctx, .unauthorized, "密码不对。");
    };
    log.info("admin login", .{ .client = client });
    try ctx.setCookie(admin_mod.cookie_name, &tok, .{ .path = "/", .secure = st.secure_cookies, .http_only = true, .same_site = .Strict, .max_age = admin_mod.session_seconds });
    return redirectAdmin(ctx, "");
}

fn checkCsrf(ctx: *Context) ?[]const u8 {
    const tok = session(ctx) orelse return null;
    const sent = (ctx.form("csrf") catch null) orelse return null;
    const want = csrfFor(tok);
    if (sent.len != want.len or !std.crypto.timing_safe.eql([32]u8, sent[0..32].*, want)) return null;
    return tok;
}

fn adminLogout(ctx: *Context) !void {
    const st = api.st(ctx);
    if (checkCsrf(ctx)) |tok| st.admin.logout(tok);
    try ctx.setCookie(admin_mod.cookie_name, "gone", .{ .path = "/", .secure = st.secure_cookies, .http_only = true, .same_site = .Strict, .max_age = 0 });
    return redirectAdmin(ctx, "");
}

fn adminAction(ctx: *Context) !void {
    const st = api.st(ctx);
    if (checkCsrf(ctx) == null) return loginPage(ctx, .forbidden, "会话已过期，请重新登录。");
    const action = api.param(ctx, "action");
    const delist = std.mem.eql(u8, action, "delist");
    if (!delist and !std.mem.eql(u8, action, "relist")) return loginPage(ctx, .bad_request, "未知操作。");
    var d = api.diag(ctx);
    const app = st.svc.st.setDelisted(ctx.allocator, &d, api.param(ctx, "app"), delist) catch |err| {
        d.absorb(err);
        return loginPage(ctx, d.code.httpStatus(), d.message);
    };
    log.info("admin changed listing", .{ .app = app.id, .delisted = app.delisted, .client = clientId(ctx) });
    const done = try std.fmt.allocPrint(ctx.allocator, "?done={s}+{s}", .{ if (delist) "%E4%B8%8B%E6%9E%B6" else "%E9%87%8D%E6%96%B0%E4%B8%8A%E6%9E%B6", app.id });
    return redirectAdmin(ctx, done);
}

test "platform classification and labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(Os.windows, classify("win-x64-installer"));
    try std.testing.expectEqual(Os.windows, classify("windows-x64-setup-21"));
    try std.testing.expectEqual(Os.android, classify("android"));
    try std.testing.expectEqual(Os.linux, classify("linux-arm64"));
    try std.testing.expectEqual(Os.macos, classify("macos"));
    try std.testing.expectEqualStrings("Windows x64 · 安装版 21", try platformLabel(a, "windows-x64-setup-21"));
    try std.testing.expectEqualStrings("Linux arm64", try platformLabel(a, "linux-arm64"));
    try std.testing.expect(platformScore("windows-x64-setup") > platformScore("windows-x64-setup-21"));
    try std.testing.expect(platformScore("windows-x64") > platformScore("windows-x64-patch"));
}
