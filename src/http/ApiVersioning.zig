const std = @import("std");

/// API versioning — a `major.minor` pair.
pub const ApiVersion = struct {
    /// Major version. `isCompatible` compares only this, so a bump here is breaking.
    major: u16,
    /// Minor version. Additive changes only.
    minor: u16 = 0,

    pub fn parse(version_str: []const u8) ?ApiVersion {
        // "v1", "v2.0", "1", "2.0"
        var s = version_str;
        if (s.len > 0 and (s[0] == 'v' or s[0] == 'V')) {
            s = s[1..];
        }

        const dot = std.mem.indexOfScalar(u8, s, '.');
        if (dot) |d| {
            const major = std.fmt.parseInt(u16, s[0..d], 10) catch return null;
            const minor = std.fmt.parseInt(u16, s[d + 1 ..], 10) catch return null;
            return ApiVersion{ .major = major, .minor = minor };
        }

        const major = std.fmt.parseInt(u16, s, 10) catch return null;
        return ApiVersion{ .major = major, .minor = 0 };
    }

    pub fn toString(self: ApiVersion, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "v{d}.{d}", .{ self.major, self.minor }) catch buf[0..0];
    }

    pub fn eql(self: ApiVersion, other: ApiVersion) bool {
        return self.major == other.major and self.minor == other.minor;
    }

    /// Compatibility check: same major version (minor differences are compatible).
    pub fn isCompatible(self: ApiVersion, other: ApiVersion) bool {
        return self.major == other.major;
    }
};

/// API version extractor — pulls the version out of a request.
/// Supports the URL path and header styles.
pub const ApiVersionExtractor = struct {
    /// Extract from the URL path: /api/v1/users → v1
    pub fn fromPath(path: []const u8) ?ApiVersion {
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |segment| {
            if (segment.len > 0 and (segment[0] == 'v' or segment[0] == 'V')) {
                if (ApiVersion.parse(segment)) |ver| return ver;
            }
        }
        return null;
    }

    /// Extract from a request header: Accept-Version: v2
    pub fn fromHeader(headers: anytype, header_name: []const u8) ?ApiVersion {
        if (headers.get(header_name)) |value| {
            return ApiVersion.parse(value);
        }
        return null;
    }

    /// Extract from the request (header first, then path).
    pub fn extract(path: []const u8, headers: anytype, header_name: []const u8) ?ApiVersion {
        if (fromHeader(headers, header_name)) |v| return v;
        return fromPath(path);
    }
};

/// API version route group — registers independent routes per version.
///
/// Usage (runtime routes; `Router.scope` is the registration surface):
///   var v1 = router.scope("/api/v1");
///   var v2 = router.scope("/api/v2");
///   try v1.get("/users", handleUsersV1, null);
///   try v2.get("/users", handleUsersV2, null);
pub const ApiVersionRouter = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    versions: std.ArrayList(VersionGroup),

    pub const VersionGroup = struct {
        version: ApiVersion,
        prefix: []const u8,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .versions = std.ArrayList(VersionGroup).empty,
        };
    }

    pub fn deinit(self: *Self) void {
        self.versions.deinit(self.allocator);
        self.* = undefined;
    }

    /// Register a version and the route prefix it owns.
    pub fn registerVersion(self: *Self, version: ApiVersion, prefix: []const u8) !void {
        try self.versions.append(self.allocator, .{
            .version = version,
            .prefix = prefix,
        });
    }

    /// Find the matching version: the newest registered version ≤ the requested one.
    pub fn resolve(self: *Self, requested: ApiVersion) ?ApiVersion {
        var best: ?ApiVersion = null;
        for (self.versions.items) |vg| {
            const le = vg.version.major < requested.major or
                (vg.version.major == requested.major and vg.version.minor <= requested.minor);
            if (le) {
                if (best == null or vg.version.major > best.?.major or
                    (vg.version.major == best.?.major and vg.version.minor > best.?.minor))
                {
                    best = vg.version;
                }
            }
        }
        return best;
    }
};

/// API version negotiation middleware.
///
/// Extracts the requested version (header first, then path). It does **not**
/// publish it to handlers yet: the extracted value and `default_version_str`
/// are both discarded below, so this middleware currently only proves the
/// negotiation path. Wire the result into a ctx attr before relying on it.
///
/// Usage:
///   server.addMiddleware(.{ .func = apiVersionMiddleware("1.0") });
pub fn apiVersionMiddleware(default_version_str: []const u8) api.MiddlewareFn {
    const default_ver = ApiVersion.parse(default_version_str) orelse ApiVersion{ .major = 1, .minor = 0 };

    const S = struct {
        fn handler(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
            _ = user_data;

            // Version from the Accept-Version header (case-insensitive) or URL path.
            const version = (if (ctx.header("accept-version")) |hv| ApiVersion.parse(hv) else null) orelse
                ApiVersionExtractor.fromPath(ctx.path) orelse
                ApiVersion{ .major = 1, .minor = 0 };

            // Extracted, but nothing consumes it yet (`_ = version` keeps the
            // public shape stable until handlers get an attr to read).
            _ = version;

            try next(ctx);
        }
    };

    _ = default_ver;

    return S.handler;
}

const api = @import("../api/Server.zig");

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "ApiVersion parse" {
    var v = ApiVersion.parse("v1").?;
    try std.testing.expectEqual(@as(u16, 1), v.major);
    try std.testing.expectEqual(@as(u16, 0), v.minor);

    v = ApiVersion.parse("v2.3").?;
    try std.testing.expectEqual(@as(u16, 2), v.major);
    try std.testing.expectEqual(@as(u16, 3), v.minor);

    v = ApiVersion.parse("3").?;
    try std.testing.expectEqual(@as(u16, 3), v.major);

    try std.testing.expect(ApiVersion.parse("invalid") == null);
}

test "ApiVersion toString" {
    var buf: [16]u8 = undefined;
    const s = (ApiVersion{ .major = 1, .minor = 5 }).toString(&buf);
    try std.testing.expectEqualStrings("v1.5", s);
}

test "ApiVersion isCompatible" {
    const v1_0 = ApiVersion{ .major = 1, .minor = 0 };
    const v1_5 = ApiVersion{ .major = 1, .minor = 5 };
    const v2_0 = ApiVersion{ .major = 2, .minor = 0 };

    try std.testing.expect(v1_0.isCompatible(v1_5));
    try std.testing.expect(!v1_0.isCompatible(v2_0));
}

test "ApiVersionExtractor from path" {
    try std.testing.expect(ApiVersionExtractor.fromPath("/api/v1/users") != null);
    try std.testing.expect(ApiVersionExtractor.fromPath("/v2/orders") != null);
    try std.testing.expect(ApiVersionExtractor.fromPath("/api/users") == null);
    try std.testing.expect(ApiVersionExtractor.fromPath("") == null);
}

test "ApiVersionExtractor from path - correct version" {
    const v = ApiVersionExtractor.fromPath("/api/v3.1/data").?;
    try std.testing.expectEqual(@as(u16, 3), v.major);
    try std.testing.expectEqual(@as(u16, 1), v.minor);
}

test "ApiVersionRouter register and resolve" {
    const allocator = std.testing.allocator;
    var router = ApiVersionRouter.init(allocator);
    defer router.deinit();

    try router.registerVersion(ApiVersion{ .major = 1, .minor = 0 }, "/api/v1");
    try router.registerVersion(ApiVersion{ .major = 2, .minor = 0 }, "/api/v2");

    const resolved = router.resolve(ApiVersion{ .major = 1, .minor = 5 }).?;
    try std.testing.expectEqual(@as(u16, 1), resolved.major);

    const resolved2 = router.resolve(ApiVersion{ .major = 2, .minor = 1 }).?;
    try std.testing.expectEqual(@as(u16, 2), resolved2.major);

    const resolved3 = router.resolve(ApiVersion{ .major = 3, .minor = 0 });
    try std.testing.expect(resolved3 != null);
}

test "ApiVersionExtractor with different prefixes" {
    // Test that "V2" (uppercase) also works
    const v = ApiVersion.parse("V1").?;
    try std.testing.expectEqual(@as(u16, 1), v.major);

    // Test leading slash
    const v2 = ApiVersionExtractor.fromPath("/V2.0/users").?;
    try std.testing.expectEqual(@as(u16, 2), v2.major);

    // Non-version segments starting with 'v' must not stop scanning.
    const v3 = ApiVersionExtractor.fromPath("/vendors/v2.1/items").?;
    try std.testing.expectEqual(@as(u16, 2), v3.major);
    try std.testing.expectEqual(@as(u16, 1), v3.minor);
}

test "ApiVersionRouter respects minor bound and apiVersionMiddleware invokes next" {
    const allocator = std.testing.allocator;
    var router = ApiVersionRouter.init(allocator);
    defer router.deinit();
    try router.registerVersion(.{ .major = 1, .minor = 0 }, "/api/v1.0");
    try router.registerVersion(.{ .major = 1, .minor = 5 }, "/api/v1.5");

    // Requesting 1.2 must resolve to 1.0, not 1.5.
    const resolved = router.resolve(.{ .major = 1, .minor = 2 }).?;
    try std.testing.expectEqual(@as(u16, 1), resolved.major);
    try std.testing.expectEqual(@as(u16, 0), resolved.minor);

    // Middleware must compile and invoke `next(ctx)` cleanly.
    const mw = apiVersionMiddleware("1.0");
    var ctx = try api.Context.init(allocator, .GET, "/api/v1/ping");
    defer ctx.deinit();
    const S = struct {
        var called = false;
        fn h(_: *api.Context) anyerror!void {
            called = true;
        }
    };
    S.called = false;
    try mw(&ctx, S.h, null);
    try std.testing.expect(S.called);
}
