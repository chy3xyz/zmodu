//! Masked JSON helpers for zent entities with `Sensitive()` fields.
//!
//! Raw entities must not go through `ctx.jsonStruct`: injected arenas /
//! Allocator fields make std.json walk comptime-only fn pointers under Zig
//! 0.17. Use `toMaskedJson` instead.

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;
const zent = @import("zent");

/// Serialize a slice of entities as a JSON array via `toMaskedJson`.
pub fn maskedArrayJson(
    allocator: std.mem.Allocator,
    comptime infos: []const zent.codegen.graph.TypeInfo,
    comptime info: zent.codegen.graph.TypeInfo,
    items: []const zent.codegen.entity(infos, info),
) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.append(allocator, '[');
    for (items, 0..) |item, i| {
        if (i > 0) try buf.appendSlice(allocator, ",");
        const piece = try zent.codegen.toMaskedJson(allocator, infos, info, item);
        defer allocator.free(piece);
        try buf.appendSlice(allocator, piece);
    }
    try buf.append(allocator, ']');
    return try buf.toOwnedSlice(allocator);
}

/// Respond with a single masked entity body. Serializes onto `ctx.allocator`
/// and frees the temporary buffer once `ctx.json` has copied it.
pub fn respondMasked(
    ctx: *http.Context,
    status: u16,
    comptime infos: []const zent.codegen.graph.TypeInfo,
    comptime info: zent.codegen.graph.TypeInfo,
    entity: zent.codegen.entity(infos, info),
) !void {
    const body = try zent.codegen.toMaskedJson(ctx.allocator, infos, info, entity);
    defer ctx.allocator.free(body);
    try ctx.json(status, body);
}

test "maskedArrayJson empty slice" {
    const G = comptime blk: {
        const field = zent.core.field;
        const Schema = zent.core.schema.Schema;
        const Item = Schema("JsonItem", .{
            .fields = &.{
                field.String("name"),
                field.String("api_key").Sensitive(),
            },
        });
        break :blk zent.codegen.graph.buildGraph(&.{Item});
    };
    const empty: []const zent.codegen.entity(G.types, G.types[0]) = &.{};
    const out = try maskedArrayJson(std.testing.allocator, G.types, G.types[0], empty);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("[]", out);
}

test "respondMasked masks sensitive field without leaking on GPA" {
    const G = comptime blk: {
        const field = zent.core.field;
        const Schema = zent.core.schema.Schema;
        const Item = Schema("JsonMaskedItem", .{
            .fields = &.{
                field.String("name"),
                field.String("api_key").Sensitive(),
            },
        });
        break :blk zent.codegen.graph.buildGraph(&.{Item});
    };
    const Entity = zent.codegen.entity(G.types, G.types[0]);
    const item = Entity{
        .id = 1,
        .name = "alice",
        .api_key = "super-secret-key",
    };

    const allocator = std.testing.allocator;
    var ctx = try http.Context.init(allocator, .GET, "/");
    defer ctx.deinit();

    try respondMasked(&ctx, 200, G.types, G.types[0], item);
    try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
    try std.testing.expect(std.mem.indexOf(u8, ctx.response_body.items, "\"***\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx.response_body.items, "super-secret-key") == null);
}
