//! Bridge JWT / catalog attrs on `http.Context` into a zent `PrivacyContext`.
//!
//! Production Path A writes `user_id` / `tenant_id` (and optionally roles) as
//! attrs; zent privacy / AuditMixin read `PrivacyContext` via `withContext`.

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;
const zent = @import("zent");

pub const PrivacyFromCtxOpts = struct {
    /// Attr holding the tenant id (JWT `aud` → attr via catalog middleware).
    tenant_attr: []const u8 = "tenant_id",
    /// Attr holding the subject / user id.
    user_attr: []const u8 = "user_id",
    /// Optional attr for a single role string (portal / coarse identity).
    role_attr: ?[]const u8 = null,
    /// When true, missing/unparseable tenant → `error.Unauthorized`.
    require_tenant: bool = true,
    /// When true, missing/unparseable user → `error.Unauthorized`.
    require_user: bool = false,
};

/// Build a `PrivacyContext` from request attrs. Does not call `withContext` —
/// the caller binds it onto the entity accessor they need.
pub fn privacyFromCtx(ctx: *http.Context, opts: PrivacyFromCtxOpts) !zent.runtime.privacy.PrivacyContext {
    var out: zent.runtime.privacy.PrivacyContext = .{};

    if (ctx.getAttr(opts.tenant_attr)) |s| {
        if (std.fmt.parseInt(i64, s, 10)) |parsed| {
            if (parsed <= 0) {
                if (opts.require_tenant) return error.Unauthorized;
                out.tenant_id = null;
            } else {
                out.tenant_id = parsed;
            }
        } else |_| {
            if (opts.require_tenant) return error.Unauthorized;
            out.tenant_id = null;
        }
    } else if (opts.require_tenant) {
        return error.Unauthorized;
    }

    if (ctx.getAttr(opts.user_attr)) |s| {
        if (std.fmt.parseInt(i64, s, 10)) |parsed| {
            if (parsed <= 0) {
                if (opts.require_user) return error.Unauthorized;
                out.user_id = null;
            } else {
                out.user_id = parsed;
            }
        } else |_| {
            if (opts.require_user) return error.Unauthorized;
            out.user_id = null;
        }
    } else if (opts.require_user) {
        return error.Unauthorized;
    }

    if (opts.role_attr) |attr| {
        out.role = ctx.getAttr(attr);
    }

    return out;
}

/// Bind JWT/catalog attrs onto an entity accessor (`withContext`). Typical
/// handler shape:
/// ```zig
/// var products = try zmodu_zent.withPrivacyFromCtx(client.product, ctx, .{});
/// var q = products.Query();
/// ```
/// Does not mutate the root client — returns a copy with `privacy_ctx` set.
pub fn withPrivacyFromCtx(accessor: anytype, ctx: *http.Context, opts: PrivacyFromCtxOpts) !@TypeOf(accessor) {
    const pc = try privacyFromCtx(ctx, opts);
    return accessor.withContext(pc);
}

test "privacyFromCtx reads tenant and user attrs" {
    const allocator = std.testing.allocator;
    var ctx = try http.Context.init(allocator, .GET, "/");
    defer ctx.deinit();

    try ctx.setAttr("tenant_id", "42");
    try ctx.setAttr("user_id", "7");
    try ctx.setAttr("roles", "portal:user");

    const pc = try privacyFromCtx(&ctx, .{ .role_attr = "roles" });
    try std.testing.expectEqual(@as(i64, 42), pc.tenant_id.?);
    try std.testing.expectEqual(@as(i64, 7), pc.user_id.?);
    try std.testing.expectEqualStrings("portal:user", pc.role.?);
}

test "privacyFromCtx require_tenant" {
    const allocator = std.testing.allocator;
    var ctx = try http.Context.init(allocator, .GET, "/");
    defer ctx.deinit();
    try std.testing.expectError(error.Unauthorized, privacyFromCtx(&ctx, .{}));
}

test "leftover batch35: privacyFromCtx refuses non-positive tenant and user" {
    const allocator = std.testing.allocator;
    var ctx = try http.Context.init(allocator, .GET, "/");
    defer ctx.deinit();
    try ctx.setAttr("tenant_id", "0");
    try std.testing.expectError(error.Unauthorized, privacyFromCtx(&ctx, .{}));
    try ctx.setAttr("tenant_id", "-2");
    try std.testing.expectError(error.Unauthorized, privacyFromCtx(&ctx, .{}));
    try ctx.setAttr("tenant_id", "1");
    try ctx.setAttr("user_id", "0");
    try std.testing.expectError(error.Unauthorized, privacyFromCtx(&ctx, .{ .require_user = true }));
}

test "privacyFromCtx unparseable optional tenant still enforces require_user and reads role" {
    const allocator = std.testing.allocator;
    var ctx = try http.Context.init(allocator, .GET, "/");
    defer ctx.deinit();

    try ctx.setAttr("tenant_id", "not-a-number");
    try std.testing.expectError(
        error.Unauthorized,
        privacyFromCtx(&ctx, .{ .require_tenant = false, .require_user = true }),
    );

    try ctx.setAttr("user_id", "9");
    try ctx.setAttr("roles", "portal:admin");
    const pc = try privacyFromCtx(&ctx, .{
        .require_tenant = false,
        .require_user = true,
        .role_attr = "roles",
    });
    try std.testing.expect(pc.tenant_id == null);
    try std.testing.expectEqual(@as(i64, 9), pc.user_id.?);
    try std.testing.expectEqualStrings("portal:admin", pc.role.?);
}
