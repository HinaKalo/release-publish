//! What every handler reaches through ctx.state(State).
const std = @import("std");
const service = @import("service.zig");
const admin = @import("admin.zig");
const mirror = @import("mirror.zig");

pub const State = struct {
    svc: *service.Service,
    admin: *admin.Admin,
    /// Download acceleration for visitors in mainland China (off when unset).
    mirror: *mirror.Mirror,
    /// Absolute public base URL without a trailing slash ("" = relative links).
    public_url: []const u8,
    /// Mount point a reverse proxy keeps in the path ("" = none).
    prefix: []const u8,
    /// Whether cookies carry the Secure flag (public URL is https).
    secure_cookies: bool,
    version: []const u8,
};
