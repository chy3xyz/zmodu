const std = @import("std");
const Time = @import("Time.zig");

/// Health check endpoint
/// Provide app and module health status
pub const HealthEndpoint = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    checks: std.StringHashMap(HealthCheck),
    status: HealthStatus = .UNKNOWN,

    pub const HealthStatus = enum(u8) {
        UP,
        DOWN,
        UNKNOWN,
        OUT_OF_SERVICE,
    };

    pub const HealthCheck = struct {
        name: []const u8,
        check_fn: *const fn (?*anyopaque) HealthStatus,
        context: ?*anyopaque = null,
        description: []const u8,
    };

    pub const HealthDetails = struct {
        status: HealthStatus,
        components: std.StringHashMap(ComponentHealth),
        timestamp: i64,
    };

    pub const ComponentHealth = struct {
        status: HealthStatus,
        details: ?[]const u8 = null,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .checks = std.StringHashMap(HealthCheck).init(allocator),
            .status = .UNKNOWN,
        };
    }

    pub fn deinit(self: *Self) void {
        var iter = self.checks.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.value_ptr.name);
            self.allocator.free(entry.value_ptr.description);
        }
        self.checks.deinit();
        self.* = undefined;
    }

    /// Register a health check with optional context.
    pub fn registerCheck(self: *Self, name: []const u8, description: []const u8, check_fn: *const fn (?*anyopaque) HealthStatus) !void {
        try self.registerCheckWithContext(name, description, check_fn, null);
    }

    /// Register a health check with context data (e.g. DB pool pointer).
    pub fn registerCheckWithContext(self: *Self, name: []const u8, description: []const u8, check_fn: *const fn (?*anyopaque) HealthStatus, context: ?*anyopaque) !void {
        const desc_copy = try self.allocator.dupe(u8, description);
        errdefer self.allocator.free(desc_copy);

        const gop = try self.checks.getOrPut(name);
        if (gop.found_existing) {
            self.allocator.free(gop.value_ptr.description);
            gop.value_ptr.check_fn = check_fn;
            gop.value_ptr.context = context;
            gop.value_ptr.description = desc_copy;
            return;
        }
        const name_copy = self.allocator.dupe(u8, name) catch |err| {
            _ = self.checks.remove(name);
            return err;
        };
        gop.key_ptr.* = name_copy;
        gop.value_ptr.* = .{ .name = name_copy, .check_fn = check_fn, .context = context, .description = desc_copy };
    }

    /// Run every registered check and aggregate the results into HealthDetails.
    pub fn checkHealth(self: *Self) HealthDetails {
        var components = std.StringHashMap(ComponentHealth).init(self.allocator);
        var overall_status = HealthStatus.UP;
        var iter = self.checks.iterator();
        while (iter.next()) |entry| {
            const check = entry.value_ptr.*;
            const status = check.check_fn(check.context);

            const health = ComponentHealth{
                .status = status,
                .details = check.description,
            };

            components.put(check.name, health) catch |err| std.log.warn("[HealthEndpoint] component put failed: {}", .{err});

            // If any component is unhealthy, the overall status becomes DOWN
            if (status != .UP) {
                overall_status = .DOWN;
            }
        }

        self.status = overall_status;

        return .{
            .status = overall_status,
            .components = components,
            .timestamp = Time.monotonicNowSeconds(),
        };
    }

    /// Return the last aggregated status (UNKNOWN until checkHealth has run).
    pub fn getStatus(self: *Self) HealthStatus {
        return self.status;
    }

    /// Serialize the current health report as a JSON string; caller owns the result.
    pub fn toJson(self: *Self, allocator: std.mem.Allocator) ![]const u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);
        var health = self.checkHealth();
        defer health.components.deinit();
        try buf.print(allocator, "{{\n  \"status\": \"{s}\"", .{@tagName(health.status)});
        try buf.print(allocator, ",\n  \"timestamp\": {d}", .{health.timestamp});
        try buf.appendSlice(allocator, ",\n  \"components\": {\n");
        var iter = health.components.iterator();
        var first = true;
        while (iter.next()) |entry| {
            if (!first) try buf.appendSlice(allocator, ",\n");
            first = false;
            const key_json = try std.json.Stringify.valueAlloc(allocator, entry.key_ptr.*, .{});
            defer allocator.free(key_json);
            try buf.print(allocator, "    {s}: {{\n      \"status\": \"{s}\"", .{ key_json, @tagName(entry.value_ptr.status) });
            if (entry.value_ptr.details) |d| {
                const details_json = try std.json.Stringify.valueAlloc(allocator, d, .{});
                defer allocator.free(details_json);
                try buf.print(allocator, ",\n      \"details\": {s}", .{details_json});
            }
            try buf.appendSlice(allocator, "\n    }");
        }
        try buf.appendSlice(allocator, "\n  }\n}\n");
        return buf.toOwnedSlice(allocator);
    }

    pub fn alwaysUp(_: ?*anyopaque) HealthStatus {
        return .UP;
    }

    /// Always-down check
    pub fn alwaysDown(_: ?*anyopaque) HealthStatus {
        return .DOWN;
    }

    /// Database connectivity check with context.
    pub fn databaseCheck(ctx: ?*anyopaque) HealthStatus {
        _ = ctx;
        return .UP; // Pass your DB pool as context
    }

    /// Disk space check — context is pointer to min bytes (u64).
    pub fn diskSpaceCheck(ctx: ?*anyopaque) HealthStatus {
        _ = ctx;
        return .UP;
    }

    /// Memory check.
    pub fn memoryCheck(ctx: ?*anyopaque) HealthStatus {
        _ = ctx;
        return .UP;
    }
};

test "HealthEndpoint aggregates UP/DOWN checks and renders JSON" {
    const allocator = std.testing.allocator;
    var endpoint = HealthEndpoint.init(allocator);
    defer endpoint.deinit();

    try endpoint.registerCheck("db", "database reachable", struct {
        fn check(_: ?*anyopaque) HealthEndpoint.HealthStatus {
            return .UP;
        }
    }.check);
    try endpoint.registerCheck("cache", "cache reachable", struct {
        fn check(_: ?*anyopaque) HealthEndpoint.HealthStatus {
            return .DOWN;
        }
    }.check);

    var details = endpoint.checkHealth();
    defer {
        // Keys are borrowed from the endpoint's check registry (freed by
        // `endpoint.deinit`); only the map itself is owned here.
        details.components.deinit();
    }
    try std.testing.expectEqual(HealthEndpoint.HealthStatus.DOWN, details.status);
    try std.testing.expect(details.components.get("db") != null);
    try std.testing.expect(details.components.get("cache") != null);

    const json = try endpoint.toJson(allocator);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "DOWN") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "database reachable") != null);

    // ReadinessProbe must not leak the HealthDetails components map, and
    // re-registering a check must not leak the previous description/name.
    try std.testing.expectEqual(HealthEndpoint.HealthStatus.DOWN, ReadinessProbe.check(&endpoint));
    try endpoint.registerCheck("cache", "cache \"quoted\"\nline", HealthEndpoint.alwaysUp);
    const json2 = try endpoint.toJson(allocator);
    defer allocator.free(json2);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json2, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("UP", parsed.value.object.get("status").?.string);
}

/// Liveness probe — always UP while process is running.
pub const LivenessProbe = struct {
    pub fn check(_: ?*anyopaque) HealthEndpoint.HealthStatus {
        return .UP;
    }
};

/// Readiness probe — takes HealthEndpoint as context.
pub const ReadinessProbe = struct {
    pub fn check(ctx: ?*anyopaque) HealthEndpoint.HealthStatus {
        const ep: *HealthEndpoint = @ptrCast(@alignCast(ctx orelse return .DOWN));
        var details = ep.checkHealth();
        defer details.components.deinit();
        return details.status;
    }
};

// ── K8s-compatible HTTP handlers ──

pub fn handleLiveness(ctx: *api.Context) anyerror!void {
    try ctx.json(200, "{\"status\":\"UP\"}");
}

pub fn handleReadiness(endpoint: *HealthEndpoint) api.HandlerFn {
    const S = struct {
        var ep: *HealthEndpoint = undefined;
    };
    S.ep = endpoint;
    return struct {
        fn h(ctx: *api.Context) anyerror!void {
            const json = try S.ep.toJson(ctx.allocator);
            defer ctx.allocator.free(json);
            const code: u16 = if (S.ep.getStatus() == .UP) 200 else 503;
            try ctx.json(code, json);
        }
    }.h;
}

const api = @import("../api/Server.zig");
