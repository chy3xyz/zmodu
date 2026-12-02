//! zent-backed generic CRUD API — schema-as-code counterpart of
//! `zmodu.http.CrudApi` (sqlx). One declaration generates the standard five
//! ComptimeRouter routes (list / create / get / update / delete) over a
//! `zent.crud.CrudService`, with tenant scoping and PageParams clamping.
//!
//! ```zig
//! const zmodu_zent = @import("zmodu_zent");
//! pub const ProductApi = zmodu_zent.CrudApi(infos, ProductInfo, .{
//!     .module_name = "catalog",
//!     .nest = .{"products"},
//!     .tenant_col = "tenant_id",
//!     .tenant_source = .attr, // production; .query is demo-only (audit b22)
//! });
//! ```
//!
//! Custom endpoints live in a sibling Api type with the same module_name/nest —
//! assertNoDupes only rejects duplicate method+path pairs.

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;
const zent = @import("zent");
const json = @import("json.zig");

pub const TenantSource = enum {
    /// Read tenant from the request context attr (JWT middleware).
    attr,
    /// Read tenant from the query string. Client-chosen — demos only
    /// (audit rule b22 flags it).
    query,
};

pub const CrudApiOpts = struct {
    module_name: []const u8,
    nest: []const []const u8 = &.{},
    tenant_col: []const u8 = "tenant_id",
    tenant_source: TenantSource = .attr,
    /// Permission base (default: module_name) -> "<base>:read"/"<base>:write".
    permission: ?[]const u8 = null,
    public: bool = false,
    default_page_size: usize = 20,
    max_page_size: usize = 100,
};

pub fn CrudApi(
    comptime infos: []const zent.codegen.graph.TypeInfo,
    comptime info: zent.codegen.graph.TypeInfo,
    comptime opts: CrudApiOpts,
) type {
    const Entity = zent.codegen.entity(infos, info);
    const Service = zent.crud.CrudService(infos, info, opts.tenant_col);

    // Request body = entity minus `id` and the tenant column.
    const Body = comptime blk: {
        var count: usize = 0;
        for (info.fields) |f| {
            if (!f.is_id and !std.mem.eql(u8, f.name, opts.tenant_col)) count += 1;
        }
        var names: [count][:0]const u8 = undefined;
        var types: [count]type = undefined;
        var attrs: [count]std.lang.Type.Struct.FieldAttributes = undefined;
        var i: usize = 0;
        for (info.fields) |f| {
            if (f.is_id or std.mem.eql(u8, f.name, opts.tenant_col)) continue;
            names[i] = (f.name)[0..f.name.len :0];
            types[i] = if (f.optional) ?f.zig_type else f.zig_type;
            attrs[i] = .{
                .default_value_ptr = if (f.optional)
                    @ptrCast(&@as(?f.zig_type, null))
                else
                    null,
                .@"comptime" = false,
                .@"align" = @alignOf(types[i]),
            };
            i += 1;
        }
        break :blk @Struct(.auto, null, names[0..count], types[0..count], attrs[0..count]);
    };

    return struct {
        const Self = @This();

        svc: *Service,

        pub const module_name = opts.module_name;
        pub const nest = opts.nest;
        pub const State = Self;

        pub fn init(svc: *Service) Self {
            return .{ .svc = svc };
        }

        const auth = if (opts.public) .public else .jwt;
        const base_perm = opts.permission orelse opts.module_name;
        const read_meta = http.RouteMeta{ .auth = auth, .permission = if (opts.public) null else base_perm ++ ":read" };
        const write_meta = http.RouteMeta{ .auth = auth, .permission = if (opts.public) null else base_perm ++ ":write" };

        pub const routes = [_]http.RouteSpec(State){
            .{ .method = .GET, .path = "", .handler = list, .meta = read_meta },
            .{ .method = .POST, .path = "", .handler = create, .meta = write_meta },
            .{ .method = .GET, .path = "{id}", .handler = get, .meta = read_meta },
            .{ .method = .PUT, .path = "{id}", .handler = update, .meta = write_meta },
            .{ .method = .DELETE, .path = "{id}", .handler = remove, .meta = write_meta },
        };

        fn tenantId(ctx: *http.Context) !i64 {
            switch (opts.tenant_source) {
                .attr => {
                    const s = ctx.getAttr(opts.tenant_col) orelse return error.Unauthorized;
                    return std.fmt.parseInt(i64, s, 10) catch error.Unauthorized;
                },
                .query => {
                    const v = ctx.queryInt(i64, opts.tenant_col, 0);
                    if (v <= 0) return error.Unauthorized;
                    return v;
                },
            }
        }

        fn buildEntity(tenant_id: i64, body: Body) Entity {
            var e: Entity = undefined;
            e.id = 0;
            @field(e, opts.tenant_col) = tenant_id;
            inline for (comptime std.meta.fieldNames(Body)) |fname| {
                @field(e, fname) = @field(body, fname);
            }
            return e;
        }

        fn list(ctx: *http.Context, self: *State) !void {
            const tenant = try tenantId(ctx);
            const params = http.PageParams.parse(ctx, .{
                .default_page_size = opts.default_page_size,
                .max_page_size = opts.max_page_size,
            });
            var paged = self.svc.list(tenant, params.page, params.page_size) catch |err| return http.respondErr(ctx, err);
            defer paged.deinit();
            // Mask Sensitive() fields; raw jsonStruct walks Allocator/fn pointers.
            const items_json = try json.maskedArrayJson(ctx.allocator, infos, info, paged.items.items);
            const body = try ctx.allocator.print(
                "{{\"code\":0,\"items\":{s},\"total\":{d}}}",
                .{ items_json, paged.total },
            );
            try ctx.json(200, body);
        }

        fn create(ctx: *http.Context, self: *State) !void {
            const tenant = try tenantId(ctx);
            const body = ctx.bindJson(Body) catch |err| return http.respondErr(ctx, err);
            const id = self.svc.create(buildEntity(tenant, body), tenant) catch |err| return http.respondErr(ctx, err);
            try ctx.jsonStruct(201, .{ .id = id });
        }

        fn get(ctx: *http.Context, self: *State) !void {
            const tenant = try tenantId(ctx);
            const id = try ctx.paramInt(i64, "id");
            // getOwned → request-arena strings; do NOT deinitRow (client allocator mismatch).
            const found = self.svc.getOwned(ctx.allocator, tenant, id) catch |err| return http.respondErr(ctx, err);
            if (found) |e| {
                try json.respondMasked(ctx, 200, infos, info, e);
            } else {
                return http.respondErr(ctx, error.NotFound);
            }
        }

        fn update(ctx: *http.Context, self: *State) !void {
            const tenant = try tenantId(ctx);
            const id = try ctx.paramInt(i64, "id");
            const body = ctx.bindJson(Body) catch |err| return http.respondErr(ctx, err);
            var e = buildEntity(tenant, body);
            e.id = id;
            const ok = self.svc.update(e, tenant) catch |err| return http.respondErr(ctx, err);
            if (!ok) return http.respondErr(ctx, error.NotFound);
            try ctx.jsonStruct(200, .{ .ok = true });
        }

        fn remove(ctx: *http.Context, self: *State) !void {
            const tenant = try tenantId(ctx);
            const id = try ctx.paramInt(i64, "id");
            const ok = self.svc.delete(tenant, id) catch |err| return http.respondErr(ctx, err);
            if (!ok) return http.respondErr(ctx, error.NotFound);
            try ctx.jsonStruct(200, .{ .ok = true });
        }
    };
}

test "CrudApi type instantiates with attr tenant source" {
    const Api = comptime blk: {
        const field = zent.core.field;
        const Schema = zent.core.schema.Schema;
        const Item = Schema("AdapterItem", .{
            .fields = &.{
                field.Int("tenant_id"),
                field.String("name"),
                field.Int("price_cents"),
                field.Decimal("price"),
            },
        });
        const graph = zent.codegen.graph.buildGraph(&.{Item});
        break :blk CrudApi(graph.types, graph.types[0], .{
            .module_name = "adapter_item",
            .nest = &.{ "items" },
            .tenant_source = .attr,
            .public = true,
        });
    };
    try std.testing.expectEqual(@as(usize, 5), Api.routes.len);
    try std.testing.expectEqualStrings("adapter_item", Api.module_name);
}
