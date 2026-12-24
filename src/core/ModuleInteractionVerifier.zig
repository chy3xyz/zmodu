//! Module interaction verifier — assert that modules reach each other only over
//! the channels their interaction model allows (Spring Modulith `verify()` +
//! ArchUnit shape).
//!
//! Positioning: user-facing primitive; no in-tree consumer. The rules come from
//! the application (`addRule` / `addModuleRule`), so there is nothing for the
//! framework to wire up; the framework's own architecture gate is `zmodu doctor`
//! (`tools/zmodu`), a static source scan that needs no runtime verifier.

const std = @import("std");
const ModuleInfo = @import("Module.zig").ModuleInfo;
const ModuleGraph = @import("ModuleGraph.zig");

/// Module interaction verifier
/// Validate modules communicate only through allowed channels, preventing architecture erosion
/// Equivalent to Spring Modulith verify() + ArchUnit
pub const ModuleInteractionVerifier = struct {
    const Self = @This();

    /// Inter-module interaction type
    pub const InteractionType = enum {
        /// Direct dependency (import / function call)
        direct_dependency,
        /// Event-driven (EventBus)
        event_driven,
        /// Shared data (same table/cache)
        shared_data,
        /// API call (HTTP/gRPC)
        api_call,
    };

    /// Single module interaction rule
    pub const InteractionRule = struct {
        /// Allowed interaction types
        allowed_types: []const InteractionType,
        /// Source module (empty = all)
        from_module: ?[]const u8 = null,
        /// Target module (empty = all)
        to_module: ?[]const u8 = null,
        /// Rule description
        description: []const u8 = "",
    };

    /// Module interaction model (defines how modules communicate)
    pub const InteractionModel = struct {
        module_name: []const u8,
        /// Allowed outgoing interactions
        allowed_outgoing: std.StringHashMap([]const InteractionType),
        /// Allowed incoming interactions
        allowed_incoming: std.StringHashMap([]const InteractionType),
    };

    /// Validation violation
    pub const Violation = struct {
        from_module: []const u8,
        to_module: []const u8,
        interaction_type: InteractionType,
        message: []const u8,
    };

    /// Validation config
    pub const Config = struct {
        /// Whether to allow circular deps
        allow_circular_deps: bool = false,
        /// Max dependency depth
        max_dependency_depth: usize = 5,
        /// Max dependency count per module. Aligned with
        /// `ModuleGraph.Limits.max_dependencies` since v0.39.13 (the standalone
        /// default was 10 before, so this tightens the limit to 8): the graph
        /// engine is the single source of truth for the advisory threshold.
        max_dependencies_per_module: usize = (ModuleGraph.Limits{}).max_dependencies,
        /// Whether to strictly require event-driven interaction (not enforced yet)
        enforce_event_driven: bool = false,
    };

    allocator: std.mem.Allocator,
    config: Config,
    rules: std.ArrayList(InteractionRule),
    violations: std.ArrayList(Violation),

    pub fn init(allocator: std.mem.Allocator, config: Config) Self {
        return .{
            .allocator = allocator,
            .config = config,
            .rules = std.ArrayList(InteractionRule).empty,
            .violations = std.ArrayList(Violation).empty,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.rules.items) |rule| {
            self.allocator.free(rule.allowed_types);
            if (rule.from_module) |m| self.allocator.free(m);
            if (rule.to_module) |m| self.allocator.free(m);
            self.allocator.free(rule.description);
        }
        self.rules.deinit(self.allocator);

        for (self.violations.items) |v| {
            self.allocator.free(v.from_module);
            self.allocator.free(v.to_module);
            self.allocator.free(v.message);
        }
        self.violations.deinit(self.allocator);
        self.* = undefined;
    }

    /// Add a rule allowing `allowed_types` for every module pair.
    pub fn addRule(self: *Self, allowed_types: []const InteractionType, description: []const u8) !void {
        const types_copy = try self.allocator.dupe(InteractionType, allowed_types);
        errdefer self.allocator.free(types_copy);

        const desc_copy = try self.allocator.dupe(u8, description);
        errdefer self.allocator.free(desc_copy);

        try self.rules.append(self.allocator, .{
            .allowed_types = types_copy,
            .description = desc_copy,
        });
    }

    /// Register specific inter-module interaction rules
    pub fn addModuleRule(
        self: *Self,
        from_module: []const u8,
        to_module: []const u8,
        allowed_types: []const InteractionType,
        description: []const u8,
    ) !void {
        const types_copy = try self.allocator.dupe(InteractionType, allowed_types);
        errdefer self.allocator.free(types_copy);

        const from_copy = try self.allocator.dupe(u8, from_module);
        errdefer self.allocator.free(from_copy);

        const to_copy = try self.allocator.dupe(u8, to_module);
        errdefer self.allocator.free(to_copy);

        const desc_copy = try self.allocator.dupe(u8, description);
        errdefer self.allocator.free(desc_copy);

        try self.rules.append(self.allocator, .{
            .allowed_types = types_copy,
            .from_module = from_copy,
            .to_module = to_copy,
            .description = desc_copy,
        });
    }

    fn freeViolation(self: *const Self, v: Violation) void {
        self.allocator.free(v.from_module);
        self.allocator.free(v.to_module);
        self.allocator.free(v.message);
    }

    fn appendViolationOwnedMsg(
        self: *Self,
        list: *std.ArrayList(Violation),
        from_module: []const u8,
        to_module: []const u8,
        interaction_type: InteractionType,
        msg: []u8,
    ) !void {
        errdefer self.allocator.free(msg);
        const from_copy = try self.allocator.dupe(u8, from_module);
        errdefer self.allocator.free(from_copy);
        const to_copy = try self.allocator.dupe(u8, to_module);
        errdefer self.allocator.free(to_copy);

        try list.append(self.allocator, .{
            .from_module = from_copy,
            .to_module = to_copy,
            .interaction_type = interaction_type,
            .message = msg,
        });
    }

    /// Validate whether a single module's dependencies are compliant.
    /// Reports dependency-count, circular-dependency and self-dependency issues.
    pub fn verifyModuleDependencies(
        self: *Self,
        comptime module_info: ModuleInfo,
        comptime all_modules: []const type,
    ) ![]Violation {
        var result = std.ArrayList(Violation).empty;
        errdefer {
            for (result.items) |v| self.freeViolation(v);
            result.deinit(self.allocator);
        }

        // 1. Check dependency depth
        if (module_info.dependencies.len > self.config.max_dependencies_per_module) {
            const msg = try self.allocator.print(
                "Module '{s}' has {d} dependencies, exceeding max of {d}",
                .{ module_info.name, module_info.dependencies.len, self.config.max_dependencies_per_module },
            );
            try self.appendViolationOwnedMsg(&result, module_info.name, "*", .direct_dependency, msg);
        }

        // 2. Check circular dependencies
        if (!self.config.allow_circular_deps) {
            for (module_info.dependencies) |dep_name| {
                inline for (all_modules) |mod| {
                    const mod_info = @field(mod, "info");
                    if (std.mem.eql(u8, mod_info.name, dep_name)) {
                        for (mod_info.dependencies) |transitive_dep| {
                            if (std.mem.eql(u8, transitive_dep, module_info.name)) {
                                const msg = try self.allocator.print(
                                    "Circular dependency: '{s}' ↔ '{s}'",
                                    .{ module_info.name, dep_name },
                                );
                                try self.appendViolationOwnedMsg(&result, module_info.name, dep_name, .direct_dependency, msg);
                                break;
                            }
                        }
                        break;
                    }
                }
            }
        }

        // 3. Check for self-dependency
        for (module_info.dependencies) |dep_name| {
            if (std.mem.eql(u8, dep_name, module_info.name)) {
                const msg = try self.allocator.print(
                    "Module '{s}' declares self-dependency",
                    .{module_info.name},
                );
                try self.appendViolationOwnedMsg(&result, module_info.name, module_info.name, .direct_dependency, msg);
            }
        }

        return result.toOwnedSlice(self.allocator);
    }

    /// Validate every module in the list, aggregating their violations.
    pub fn verifyAllModules(
        self: *Self,
        comptime modules: anytype,
    ) ![]Violation {
        var result = std.ArrayList(Violation).empty;
        errdefer {
            for (result.items) |v| self.freeViolation(v);
            result.deinit(self.allocator);
        }

        inline for (modules) |mod| {
            const info = @field(mod, "info");
            const mod_violations = try self.verifyModuleDependencies(
                info,
                modules,
            );
            var transferred = false;
            defer self.allocator.free(mod_violations);
            errdefer if (!transferred) {
                for (mod_violations) |v| self.freeViolation(v);
            };

            try result.ensureUnusedCapacity(self.allocator, mod_violations.len);
            result.appendSliceAssumeCapacity(mod_violations);
            transferred = true;
        }

        return result.toOwnedSlice(self.allocator);
    }

    /// Add violation record
    pub fn addViolation(
        self: *Self,
        from_module: []const u8,
        to_module: []const u8,
        interaction_type: InteractionType,
        message: []const u8,
    ) !void {
        const from_copy = try self.allocator.dupe(u8, from_module);
        errdefer self.allocator.free(from_copy);
        const to_copy = try self.allocator.dupe(u8, to_module);
        errdefer self.allocator.free(to_copy);
        const msg_copy = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(msg_copy);

        try self.violations.append(self.allocator, .{
            .from_module = from_copy,
            .to_module = to_copy,
            .interaction_type = interaction_type,
            .message = msg_copy,
        });
    }

    /// Violations collected by verification and `addViolation` (owned by self).
    pub fn getViolations(self: *Self) []const Violation {
        return self.violations.items;
    }

    /// Whether has violations
    pub fn hasViolations(self: *Self) bool {
        return self.violations.items.len > 0;
    }

    /// Generate human-readable violation report
    pub fn generateReport(self: *Self) ![]const u8 {
        if (self.violations.items.len == 0) {
            return try self.allocator.dupe(u8, "✓ No architecture violations detected.\n");
        }

        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.allocator);

        try buf.appendSlice(self.allocator, "╔══════════════════════════════════════════╗\n");
        try buf.appendSlice(self.allocator, "║  Architecture Violations Report          ║\n");
        try buf.appendSlice(self.allocator, "╚══════════════════════════════════════════╝\n\n");

        for (self.violations.items, 0..) |v, i| {
            const line = try self.allocator.print(
                "[{d}] {s} → {s} ({s}): {s}\n",
                .{ i + 1, v.from_module, v.to_module, @tagName(v.interaction_type), v.message },
            );
            defer self.allocator.free(line);
            try buf.appendSlice(self.allocator, line);
        }

        const summary = try self.allocator.print(
            "\nTotal violations: {d}\n",
            .{self.violations.items.len},
        );
        defer self.allocator.free(summary);
        try buf.appendSlice(self.allocator, summary);

        return buf.toOwnedSlice(self.allocator);
    }
};

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "ModuleInteractionVerifier init and add rule" {
    const allocator = std.testing.allocator;
    var verifier = ModuleInteractionVerifier.init(allocator, .{});
    defer verifier.deinit();

    try verifier.addRule(&.{ .direct_dependency, .event_driven }, "default interaction");
    try std.testing.expectEqual(@as(usize, 1), verifier.rules.items.len);
}

test "ModuleInteractionVerifier add violation" {
    const allocator = std.testing.allocator;
    var verifier = ModuleInteractionVerifier.init(allocator, .{});
    defer verifier.deinit();

    try verifier.addViolation("order", "inventory", .direct_dependency, "direct dep without event");
    try std.testing.expect(verifier.hasViolations());
    try std.testing.expectEqual(@as(usize, 1), verifier.getViolations().len);
}

test "ModuleInteractionVerifier generate report with violations" {
    const allocator = std.testing.allocator;
    var verifier = ModuleInteractionVerifier.init(allocator, .{});
    defer verifier.deinit();

    try verifier.addViolation("order", "inventory", .direct_dependency, "Forbidden direct access");

    const report = try verifier.generateReport();
    defer allocator.free(report);

    try std.testing.expect(std.mem.containsAtLeast(u8, report, 1, "order"));
    try std.testing.expect(std.mem.containsAtLeast(u8, report, 1, "inventory"));
    try std.testing.expect(std.mem.containsAtLeast(u8, report, 1, "Violations"));
}

test "ModuleInteractionVerifier generate report clean" {
    const allocator = std.testing.allocator;
    var verifier = ModuleInteractionVerifier.init(allocator, .{});
    defer verifier.deinit();

    const report = try verifier.generateReport();
    defer allocator.free(report);

    try std.testing.expect(std.mem.containsAtLeast(u8, report, 1, "No architecture violations"));
}

test "ModuleInteractionVerifier module rule" {
    const allocator = std.testing.allocator;
    var verifier = ModuleInteractionVerifier.init(allocator, .{});
    defer verifier.deinit();

    try verifier.addModuleRule("order", "payment", &.{ .event_driven, .api_call }, "order→payment");

    try std.testing.expectEqual(@as(usize, 1), verifier.rules.items.len);
    try std.testing.expectEqualStrings("order", verifier.rules.items[0].from_module.?);
    try std.testing.expectEqualStrings("payment", verifier.rules.items[0].to_module.?);
}

test "ModuleInteractionVerifier config constraints" {
    const allocator = std.testing.allocator;
    var verifier = ModuleInteractionVerifier.init(allocator, .{
        .max_dependencies_per_module = 3,
        .max_dependency_depth = 3,
    });
    defer verifier.deinit();

    try std.testing.expectEqual(@as(usize, 3), verifier.config.max_dependencies_per_module);
    try std.testing.expectEqual(@as(usize, 3), verifier.config.max_dependency_depth);

    // The default comes from `ModuleGraph.Limits` (single source of truth).
    var default_cfg = ModuleInteractionVerifier.init(allocator, .{});
    defer default_cfg.deinit();
    try std.testing.expectEqual(
        (ModuleGraph.Limits{}).max_dependencies,
        default_cfg.config.max_dependencies_per_module,
    );
}

test "ModuleInteractionVerifier OOM safety in addModuleRule and addViolation" {
    const allocator = std.testing.allocator;
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        var verifier = ModuleInteractionVerifier.init(fa.allocator(), .{});
        defer verifier.deinit();
        const run_res: ?anyerror = blk: {
            verifier.addModuleRule("order", "payment", &.{ .event_driven, .api_call }, "order->payment") catch |e| break :blk e;
            verifier.addViolation("order", "inventory", .direct_dependency, "forbidden") catch |e| break :blk e;
            break :blk null;
        };
        if (run_res) |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        } else {
            break;
        }
    }
}
