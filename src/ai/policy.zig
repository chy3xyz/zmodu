//! Declarative FDE policy packs with a fail-closed ceiling.
//!
//! A pack is the reviewable JSON an operator loads for a field rollout. It
//! names the actions an agent may take (`allow`), names that must never run
//! (`deny`), whether execution is switched on, and whether the guard is in
//! `shadow` or `enforce`.
//!
//! Missing `mode` defaults to `shadow` so a field pack cannot silently widen
//! into production execution. Missing `allow` is an empty list (inert).
//! Missing `allow_execute` is `false`. Unknown top-level keys are rejected.
//!
//! `enforceCeiling` treats the compiled `guard.Permissions` as the maximum
//! authority: a loaded pack may only narrow it. An allow name outside the
//! ceiling, `allow_execute = true` when the ceiling forbids execution, or
//! `mode = enforce` under a shadow ceiling is `error.PolicyExceedsCeiling`.
//! Extra deny names are always allowed — denies only narrow.

const std = @import("std");
const guard = @import("guard.zig");

pub const max_json_bytes: usize = 64 * 1024;
pub const max_entries: usize = 256;

pub const PolicyPack = struct {
    allocator: std.mem.Allocator,
    allow: [][]const u8,
    deny: [][]const u8,
    allow_execute: bool,
    mode: guard.Mode,

    pub fn deinit(self: *PolicyPack) void {
        freeNameList(self.allocator, self.allow);
        freeNameList(self.allocator, self.deny);
        self.* = undefined;
    }

    /// Borrowed Permissions view. Valid until deinit.
    pub fn permissions(self: *const PolicyPack) guard.Permissions {
        return .{
            .allow = self.allow,
            .deny = self.deny,
            .allow_execute = self.allow_execute,
            .mode = self.mode,
        };
    }
};

pub fn parseJson(allocator: std.mem.Allocator, text: []const u8) !PolicyPack {
    if (text.len > max_json_bytes) return error.PolicyTooLarge;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPolicy,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidPolicy;
    const obj = parsed.value.object;

    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!isKnownField(key)) return error.UnknownPolicyField;
    }

    const allow = try parseNameList(allocator, obj.get("allow"));
    errdefer freeNameList(allocator, allow);
    const deny = try parseNameList(allocator, obj.get("deny"));
    errdefer freeNameList(allocator, deny);

    const allow_execute = try parseAllowExecute(obj.get("allow_execute"));
    const mode = try parseMode(obj.get("mode"));

    return .{
        .allocator = allocator,
        .allow = allow,
        .deny = deny,
        .allow_execute = allow_execute,
        .mode = mode,
    };
}

/// `ceiling` is the compiled maximum authority. The loaded pack may only narrow it.
///
/// An allow name is inside the ceiling when it appears in `ceiling.allow` and
/// does not appear in `ceiling.deny`. `pack.allow_execute == true` requires
/// `ceiling.allow_execute == true`. `pack.mode == .enforce` requires
/// `ceiling.mode == .enforce`. `pack.deny` may add names; it cannot grant a
/// name the ceiling denies.
pub fn enforceCeiling(pack: PolicyPack, ceiling: guard.Permissions) !void {
    for (pack.allow) |name| {
        if (!contains(ceiling.allow, name)) return error.PolicyExceedsCeiling;
        if (contains(ceiling.deny, name)) return error.PolicyExceedsCeiling;
    }
    if (pack.allow_execute and !ceiling.allow_execute) return error.PolicyExceedsCeiling;
    if (pack.mode == .enforce and ceiling.mode != .enforce) return error.PolicyExceedsCeiling;
}

/// Parse then enforceCeiling. On ceiling failure, free the pack and return the error.
pub fn loadWithin(allocator: std.mem.Allocator, text: []const u8, ceiling: guard.Permissions) !PolicyPack {
    var pack = try parseJson(allocator, text);
    errdefer pack.deinit();
    try enforceCeiling(pack, ceiling);
    return pack;
}

fn isKnownField(key: []const u8) bool {
    return std.mem.eql(u8, key, "allow") or
        std.mem.eql(u8, key, "deny") or
        std.mem.eql(u8, key, "allow_execute") or
        std.mem.eql(u8, key, "mode");
}

fn parseAllowExecute(value: ?std.json.Value) !bool {
    const v = value orelse return false;
    return switch (v) {
        .bool => |b| b,
        else => error.InvalidPolicy,
    };
}

fn parseMode(value: ?std.json.Value) !guard.Mode {
    const v = value orelse return .shadow;
    const name = switch (v) {
        .string => |s| s,
        else => return error.InvalidPolicy,
    };
    if (std.mem.eql(u8, name, "shadow")) return .shadow;
    if (std.mem.eql(u8, name, "enforce")) return .enforce;
    return error.InvalidPolicy;
}

fn parseNameList(allocator: std.mem.Allocator, value: ?std.json.Value) ![][]const u8 {
    const v = value orelse return &.{};
    const items = switch (v) {
        .array => |a| a.items,
        else => return error.InvalidPolicy,
    };
    if (items.len > max_entries) return error.PolicyTooLarge;

    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |item| allocator.free(item);
        list.deinit(allocator);
    }

    for (items) |item| {
        const name = try requireName(item);
        const copy = try allocator.dupe(u8, name);
        list.append(allocator, copy) catch |err| {
            allocator.free(copy);
            return err;
        };
    }

    const owned = try list.toOwnedSlice(allocator);
    return owned;
}

fn requireName(value: std.json.Value) ![]const u8 {
    const name = switch (value) {
        .string => |s| s,
        else => return error.InvalidPolicy,
    };
    if (name.len == 0) return error.InvalidPolicy;
    for (name) |c| {
        if (std.ascii.isWhitespace(c)) return error.InvalidPolicy;
    }
    return name;
}

fn freeNameList(allocator: std.mem.Allocator, list: [][]const u8) void {
    for (list) |item| allocator.free(item);
    if (list.len > 0) allocator.free(list);
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "policy: parse defaults missing mode is shadow, missing allow_execute is false, empty allow" {
    const allocator = std.testing.allocator;
    var pack = try parseJson(allocator, "{}");
    defer pack.deinit();

    try std.testing.expectEqual(guard.Mode.shadow, pack.mode);
    try std.testing.expect(!pack.allow_execute);
    try std.testing.expectEqual(@as(usize, 0), pack.allow.len);
    try std.testing.expectEqual(@as(usize, 0), pack.deny.len);
}

test "policy: empty allow and deny arrays do not leak" {
    const allocator = std.testing.allocator;
    var pack = try parseJson(allocator, "{\"allow\":[],\"deny\":[]}");
    pack.deinit();
}

test "policy: unknown field rejected" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.UnknownPolicyField,
        parseJson(allocator, "{\"allow\":[\"entity.query\"],\"extra\":true}"),
    );
}

test "policy: ceiling rejects an allow name not in ceiling.allow" {
    const allocator = std.testing.allocator;
    var pack = try parseJson(allocator, "{\"allow\":[\"refund.issue\"]}");
    defer pack.deinit();

    const ceiling = guard.Permissions{
        .allow = &.{"entity.query"},
        .mode = .enforce,
    };
    try std.testing.expectError(error.PolicyExceedsCeiling, enforceCeiling(pack, ceiling));
    try std.testing.expectError(
        error.PolicyExceedsCeiling,
        loadWithin(allocator, "{\"allow\":[\"refund.issue\"]}", ceiling),
    );
}

test "policy: ceiling rejects allow_execute true when ceiling.allow_execute is false" {
    const allocator = std.testing.allocator;
    var pack = try parseJson(allocator, "{\"allow\":[\"entity.query\"],\"allow_execute\":true}");
    defer pack.deinit();

    const ceiling = guard.Permissions{
        .allow = &.{"entity.query"},
        .allow_execute = false,
        .mode = .enforce,
    };
    try std.testing.expectError(error.PolicyExceedsCeiling, enforceCeiling(pack, ceiling));
}

test "policy: ceiling rejects mode enforce when ceiling.mode is shadow" {
    const allocator = std.testing.allocator;
    var pack = try parseJson(allocator, "{\"allow\":[\"entity.query\"],\"mode\":\"enforce\"}");
    defer pack.deinit();

    const ceiling = guard.Permissions{
        .allow = &.{"entity.query"},
        .mode = .shadow,
    };
    try std.testing.expectError(error.PolicyExceedsCeiling, enforceCeiling(pack, ceiling));
}

test "policy: a narrower pack (subset allow, extra deny, shadow) loads within an enforce ceiling" {
    const allocator = std.testing.allocator;
    const ceiling = guard.Permissions{
        .allow = &.{ "entity.query", "refund.issue" },
        .allow_execute = true,
        .mode = .enforce,
    };
    var pack = try loadWithin(
        allocator,
        "{\"allow\":[\"entity.query\"],\"deny\":[\"wire.transfer\"],\"allow_execute\":false,\"mode\":\"shadow\"}",
        ceiling,
    );
    defer pack.deinit();

    try std.testing.expectEqual(@as(usize, 1), pack.allow.len);
    try std.testing.expectEqualStrings("entity.query", pack.allow[0]);
    try std.testing.expectEqual(@as(usize, 1), pack.deny.len);
    try std.testing.expectEqualStrings("wire.transfer", pack.deny[0]);
    try std.testing.expect(!pack.allow_execute);
    try std.testing.expectEqual(guard.Mode.shadow, pack.mode);
}

test "policy: permissions() round-trips into guard.Permissions.permits for an allowed read" {
    const allocator = std.testing.allocator;
    var pack = try parseJson(
        allocator,
        "{\"allow\":[\"entity.query\"],\"mode\":\"shadow\"}",
    );
    defer pack.deinit();

    const perms = pack.permissions();
    try std.testing.expectEqual(guard.Decision.allowed, perms.permits(.read, "entity.query"));
    try std.testing.expectEqual(guard.Decision.denied_not_listed, perms.permits(.read, "refund.issue"));
}
