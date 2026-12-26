//! `http.CrudApi(Entity, Service, opts)` — one declaration generates the whole
//! org-scoped CRUD surface (list/get/create/update/delete) with JWT/permission
//! metas, `PageParams` clamping and a configurable paged envelope. Service
//! must expose duck-typed `list/get/create/update/delete` (see
//! `data.CrudService` for the generic implementation) plus
//! `module_name`/`nest` consts. Zero-passthrough form: when the Service
//! declares `pub const impl = data.CrudService(Entity, P);` (type) and a
//! `crud: impl` field of that type, CrudApi calls through to it directly,
//! so the service file only carries wiring + an optional validate hook.
//!
//! Custom business logic: any of the five CRUD methods the Service itself
//! declares takes precedence over the embedded impl — e.g. a wrapper
//! `pub fn create(...)` can call `self.crud.create(e)` for the base behavior
//! and then run side effects. Pure-CRUD services stay zero-passthrough.

const std = @import("std");
const http = @import("../http.zig");
const types = @import("../http/types.zig");
const page_mod = @import("../http/Page.zig");
const data = @import("../data.zig");

pub const CrudOpts = struct {
    envelope: page_mod.Envelope = .items,
    /// Permission base (default: Service.module_name) → "<base>:read"/"<base>:write".
    permission: ?[]const u8 = null,
    public: bool = false,
    /// Response DTO whitelist: when set, list/get serialize a convention-
    /// mapped DTO (Extract.toDto) instead of the raw entity — internal
    /// columns (org_id, created_at, secret…) stay out of the wire format.
    dto: ?type = null,
    /// Add a POST {nest}/bulk endpoint accepting a JSON array of entities
    /// (one round-trip for import-style workloads). Rows are inserted
    /// sequentially through the service (validate + CrudEvent per row).
    bulk: bool = false,
    /// Allowed ORDER BY columns for the list endpoint (`sort=<col>&order=
    /// asc|desc`). Empty = no sorting. Anything not whitelisted is ignored.
    sortable: []const []const u8 = &.{},
    /// Context attribute carrying the tenant id. Default `"tenant_id"` is
    /// populated by the catalog JWT middleware from the JWT `aud` claim
    /// (`Middleware.zig`); override for multi-portal setups where a different
    /// attribute name is injected.
    tenant_attr: []const u8 = "tenant_id",
    /// When true, non-admin callers only see and mutate rows whose `user_id`
    /// matches the JWT `sub`. Requires `Entity.user_id` and `Service.listByUser`.
    /// `system:admin` stays tenant-wide and may assign `user_id`.
    owner_user: bool = false,
};

pub fn CrudApi(comptime Entity: type, comptime Service: type, comptime opts: CrudOpts) type {
    const base = comptime opts.permission orelse Service.module_name;
    const read_perm = comptime base ++ ":read";
    const write_perm = comptime base ++ ":write";

    return struct {
        const Self = @This();

        service: *Service,

        // Effective CRUD backend: the embedded CrudService when present,
        // otherwise the service itself (duck-typed methods).
        const Svc = if (@hasDecl(Service, "impl")) Service.impl else Service;

        pub const module_name = Service.module_name;
        pub const nest = Service.nest;
        pub const State = Self;

        pub fn init(s: *Service) Self {
            return .{ .service = s };
        }

        const auth = if (opts.public) .public else .jwt;
        const read_meta = http.RouteMeta{ .auth = auth, .permission = if (opts.public) null else read_perm };
        const write_meta = http.RouteMeta{ .auth = auth, .permission = if (opts.public) null else write_perm };

        pub const routes = blk: {
            var route_list: [if (opts.bulk) 6 else 5]http.RouteSpec(State) = undefined;
            route_list[0] = .{ .method = .GET, .path = "", .handler = list, .meta = read_meta };
            route_list[1] = .{ .method = .POST, .path = "", .handler = create, .meta = write_meta };
            route_list[2] = .{ .method = .GET, .path = "{id}", .handler = get, .meta = read_meta };
            route_list[3] = .{ .method = .PUT, .path = "{id}", .handler = update, .meta = write_meta };
            route_list[4] = .{ .method = .DELETE, .path = "{id}", .handler = remove, .meta = write_meta };
            if (opts.bulk) route_list[5] = .{ .method = .POST, .path = "bulk", .handler = bulkCreate, .meta = write_meta };
            break :blk route_list;
        };

        fn tenantId(ctx: *http.Context) !i64 {
            const s = ctx.getAttr(opts.tenant_attr) orelse return error.Unauthorized;
            const n = std.fmt.parseInt(i64, s, 10) catch return error.Unauthorized;
            if (n <= 0) return error.Unauthorized;
            return n;
        }

        fn callerId(ctx: *http.Context) !i64 {
            return ctx.userIdInt(i64) orelse {
                try ctx.jsonStruct(401, .{ .code = 401, .msg = "user required" });
                return error.Unauthorized;
            };
        }

        fn isAdmin(ctx: *http.Context) bool {
            return http.permissionMatchesWith(ctx, "system:admin", .{ .mode = .rbac });
        }

        fn ownsRow(entity: Entity, uid: i64) bool {
            if (comptime !@hasField(Entity, "user_id")) return false;
            const F = @TypeOf(entity.user_id);
            if (F == i64) return entity.user_id == uid;
            if (F == ?i64) return entity.user_id != null and entity.user_id.? == uid;
            return false;
        }

        fn pinTenantField(entity: *Entity, comptime field_name: []const u8, org_id: i64) void {
            const F = @TypeOf(@field(entity.*, field_name));
            if (F == i64) {
                @field(entity.*, field_name) = org_id;
            } else if (F == ?i64) {
                @field(entity.*, field_name) = org_id;
            }
        }

        fn pinTenant(entity: *Entity, org_id: i64) void {
            if (comptime @hasDecl(Entity, "sql_tenant_column")) {
                const col_opt: ?[]const u8 = Entity.sql_tenant_column;
                if (col_opt) |col| {
                    if (comptime @hasField(Entity, col)) {
                        pinTenantField(entity, col, org_id);
                        return;
                    }
                }
            }
            if (comptime @hasField(Entity, "org_id")) {
                pinTenantField(entity, "org_id", org_id);
                return;
            }
            if (comptime @hasField(Entity, "tenant_id")) {
                pinTenantField(entity, "tenant_id", org_id);
                return;
            }
            if (comptime @hasField(Entity, "app_id")) {
                pinTenantField(entity, "app_id", org_id);
            }
        }

        fn svc(self: *State) *Svc {
            if (comptime @hasDecl(Service, "impl")) {
                return &self.service.crud;
            }
            return self.service;
        }

        // Custom-method-first dispatch: a wrapper-declared CRUD method wins,
        // otherwise fall back to the embedded CrudService.
        const custom_list = @hasDecl(Service, "list");
        fn listImpl(self: *State, org_id: i64, page: usize, size: usize, sort: ?data.SortSpec) !data.ResultSet(Entity) {
            if (comptime custom_list) return self.service.list(org_id, page, size, sort);
            return svc(self).list(org_id, page, size, sort);
        }

        const custom_get = @hasDecl(Service, "get");
        fn getImpl(self: *State, allocator: std.mem.Allocator, org_id: i64, id: i64) !?Entity {
            if (comptime custom_get) return self.service.get(allocator, org_id, id);
            return svc(self).get(allocator, org_id, id);
        }

        const custom_create = @hasDecl(Service, "create");
        fn createImpl(self: *State, e: Entity) !i64 {
            if (comptime custom_create) return self.service.create(e);
            return svc(self).create(e);
        }

        const custom_update = @hasDecl(Service, "update");
        fn updateImpl(self: *State, e: Entity, org_id: i64) !void {
            if (comptime custom_update) return self.service.update(e, org_id);
            return svc(self).update(e, org_id);
        }

        const custom_delete = @hasDecl(Service, "delete");
        fn deleteImpl(self: *State, org_id: i64, id: i64) !void {
            if (comptime custom_delete) return self.service.delete(org_id, id);
            return svc(self).delete(org_id, id);
        }

        fn list(ctx: *http.Context, self: *State) !void {
            const org_id = tenantId(ctx) catch |err| return http.respondErr(ctx, err);
            const params = page_mod.PageParams.parse(ctx, .{});
            const sort = if (opts.sortable.len > 0) page_mod.parseSort(ctx, opts.sortable) else null;
            var result = if (comptime opts.owner_user) blk: {
                const uid = callerId(ctx) catch return;
                if (!isAdmin(ctx)) {
                    break :blk self.service.listByUser(org_id, params.page, params.page_size, sort, uid) catch |err| return http.respondErr(ctx, err);
                }
                break :blk listImpl(self, org_id, params.page, params.page_size, sort) catch |err| return http.respondErr(ctx, err);
            } else listImpl(self, org_id, params.page, params.page_size, sort) catch |err| return http.respondErr(ctx, err);
            defer result.deinit(ctx.allocator);
            if (comptime opts.dto) |DtoT| {
                const dtos = try ctx.allocator.alloc(DtoT, result.items.len);
                defer ctx.allocator.free(dtos);
                for (result.items, 0..) |e, i| dtos[i] = http.toDto(DtoT, e);
                try page_mod.sendPaged(ctx, dtos, result.total, params, opts.envelope);
            } else {
                try page_mod.sendPaged(ctx, result.items, result.total, params, opts.envelope);
            }
        }

        fn get(ctx: *http.Context, self: *State) !void {
            const org_id = tenantId(ctx) catch |err| return http.respondErr(ctx, err);
            const id = ctx.paramInt(i64, "id") catch |err| return http.respondErr(ctx, err);
            const entity = getImpl(self, ctx.allocator, org_id, id) catch |err| return http.respondErr(ctx, err);
            if (entity) |e| {
                defer types.freeDeepCopy(e, ctx.allocator);
                if (comptime opts.owner_user) {
                    const uid = callerId(ctx) catch return;
                    if (!isAdmin(ctx) and !ownsRow(e, uid)) {
                        try ctx.jsonStruct(404, .{ .code = 404, .msg = "not found" });
                        return;
                    }
                }
                if (comptime opts.dto) |DtoT| {
                    try ctx.jsonStruct(200, .{ .code = 0, .data = http.toDto(DtoT, e) });
                } else {
                    try ctx.jsonStruct(200, .{ .code = 0, .data = e });
                }
            } else {
                try ctx.jsonStruct(404, .{ .code = 404, .msg = "not found" });
            }
        }

        fn create(ctx: *http.Context, self: *State) !void {
            const org_id = tenantId(ctx) catch |err| return http.respondErr(ctx, err);
            var entity = ctx.bindJson(Entity) catch return ctx.jsonStruct(400, .{ .code = 400, .msg = "invalid body" });
            defer types.freeDeepCopy(entity, ctx.allocator);
            pinTenant(&entity, org_id);
            if (comptime opts.owner_user) {
                const uid = callerId(ctx) catch return;
                if (!isAdmin(ctx)) pinOwner(&entity, uid);
            }
            const id = createImpl(self, entity) catch |err| return http.respondErr(ctx, err);
            try ctx.jsonStruct(200, .{ .code = 0, .id = id });
        }

        fn bulkCreate(ctx: *http.Context, self: *State) !void {
            const org_id = tenantId(ctx) catch |err| return http.respondErr(ctx, err);
            const entities = ctx.bindJson([]Entity) catch return ctx.jsonStruct(400, .{ .code = 400, .msg = "invalid body" });
            defer types.freeDeepCopy(entities, ctx.allocator);
            var ids = std.ArrayList(i64).empty;
            defer ids.deinit(ctx.allocator);
            var owner_uid: i64 = 0;
            var stamp_owner = false;
            if (comptime opts.owner_user) {
                owner_uid = callerId(ctx) catch return;
                stamp_owner = !isAdmin(ctx);
            }
            for (entities) |raw| {
                var e = raw;
                pinTenant(&e, org_id);
                if (stamp_owner) pinOwner(&e, owner_uid);
                const id = createImpl(self, e) catch |err| return http.respondErr(ctx, err);
                try ids.append(ctx.allocator, id);
            }
            try ctx.jsonStruct(200, .{ .code = 0, .ids = ids.items });
        }

        fn update(ctx: *http.Context, self: *State) !void {
            const org_id = tenantId(ctx) catch |err| return http.respondErr(ctx, err);
            const id = ctx.paramInt(i64, "id") catch |err| return http.respondErr(ctx, err);
            var entity = ctx.bindJson(Entity) catch return ctx.jsonStruct(400, .{ .code = 400, .msg = "invalid body" });
            defer types.freeDeepCopy(entity, ctx.allocator);
            entity.id = id;
            pinTenant(&entity, org_id);
            if (comptime opts.owner_user) {
                const uid = callerId(ctx) catch return;
                const row = getImpl(self, ctx.allocator, org_id, id) catch |err| return http.respondErr(ctx, err);
                if (row) |existing| {
                    defer types.freeDeepCopy(existing, ctx.allocator);
                    if (!isAdmin(ctx) and !ownsRow(existing, uid)) {
                        try ctx.jsonStruct(404, .{ .code = 404, .msg = "not found" });
                        return;
                    }
                    if (!isAdmin(ctx)) pinOwner(&entity, uid);
                } else {
                    try ctx.jsonStruct(404, .{ .code = 404, .msg = "not found" });
                    return;
                }
            }
            updateImpl(self, entity, org_id) catch |err| return http.respondErr(ctx, err);
            try ctx.jsonStruct(200, .{ .code = 0 });
        }

        fn remove(ctx: *http.Context, self: *State) !void {
            const org_id = tenantId(ctx) catch |err| return http.respondErr(ctx, err);
            const id = ctx.paramInt(i64, "id") catch |err| return http.respondErr(ctx, err);
            if (comptime opts.owner_user) {
                const uid = callerId(ctx) catch return;
                const row = getImpl(self, ctx.allocator, org_id, id) catch |err| return http.respondErr(ctx, err);
                if (row) |existing| {
                    defer types.freeDeepCopy(existing, ctx.allocator);
                    if (!isAdmin(ctx) and !ownsRow(existing, uid)) {
                        try ctx.jsonStruct(404, .{ .code = 404, .msg = "not found" });
                        return;
                    }
                } else {
                    try ctx.jsonStruct(404, .{ .code = 404, .msg = "not found" });
                    return;
                }
            }
            deleteImpl(self, org_id, id) catch |err| return http.respondErr(ctx, err);
            try ctx.jsonStruct(200, .{ .code = 0 });
        }

        fn pinOwner(entity: *Entity, uid: i64) void {
            if (comptime !@hasField(Entity, "user_id")) return;
            const F = @TypeOf(@field(entity.*, "user_id"));
            if (F == i64) {
                @field(entity.*, "user_id") = uid;
            } else if (F == ?i64) {
                @field(entity.*, "user_id") = uid;
            }
        }
    };
}

// ── tests ─────────────────────────────────────────────────────────────────

const TestEntity = struct {
    id: i64 = 0,
    org_id: i64 = 0,
};

const TestService = struct {
    pub const module_name = "widgets";
    pub const nest = .{"widgets"};

    pub fn list(_: *@This(), _: i64, _: usize, _: usize, _: ?data.SortSpec) !data.ResultSet(TestEntity) {
        return data.ResultSet(TestEntity).fromOwned(&[_]TestEntity{}, null);
    }
    pub fn get(_: *@This(), allocator: std.mem.Allocator, _: i64, id: i64) !?TestEntity {
        _ = allocator;
        return .{ .id = id };
    }
    pub fn create(_: *@This(), _: TestEntity) !i64 {
        return 1;
    }
    pub fn update(_: *@This(), _: TestEntity, _: i64) !void {}
    pub fn delete(_: *@This(), _: i64, _: i64) !void {}
};

// Zero-passthrough form: CrudApi must route through the embedded `impl`
// field (a data.CrudService-compatible type) instead of requiring the
// service itself to expose list/get/create/update/delete.
const TestCrudImpl = struct {
    pub fn list(_: *@This(), _: i64, _: usize, _: usize, _: ?data.SortSpec) !data.ResultSet(TestEntity) {
        return data.ResultSet(TestEntity).fromOwned(&[_]TestEntity{}, null);
    }
    pub fn get(_: *@This(), allocator: std.mem.Allocator, _: i64, id: i64) !?TestEntity {
        _ = allocator;
        return .{ .id = id };
    }
    pub fn create(_: *@This(), _: TestEntity) !i64 {
        return 9;
    }
    pub fn update(_: *@This(), _: TestEntity, _: i64) !void {}
    pub fn delete(_: *@This(), _: i64, _: i64) !void {}
};

const TestImplService = struct {
    pub const module_name = "widgets";
    pub const nest = .{"widgets"};
    pub const impl = TestCrudImpl;
    crud: TestCrudImpl,

    pub fn init() @This() {
        return .{ .crud = .{} };
    }
};

// Custom business logic: wrapper-declared methods must win over the embedded
// impl (they can call self.crud for the base behavior + run side effects).
const TestOverrideService = struct {
    pub const module_name = "widgets";
    pub const nest = .{"widgets"};
    pub const impl = TestCrudImpl;
    crud: TestCrudImpl,

    pub fn init() @This() {
        return .{ .crud = .{} };
    }

    pub fn create(self: *@This(), e: TestEntity) !i64 {
        return (try self.crud.create(e)) + 33;
    }

    pub fn delete(_: *@This(), org_id: i64, id: i64) !void {
        _ = org_id;
        _ = id;
    }
};

test "CrudApi generates five routes with permission metas" {
    const Api = CrudApi(TestEntity, TestService, .{});
    try std.testing.expectEqual(@as(usize, 5), Api.routes.len);
    try std.testing.expect(Api.routes[0].method == .GET);
    try std.testing.expect(Api.routes[1].method == .POST);
    try std.testing.expectEqualStrings("widgets:read", Api.routes[0].meta.permission.?);
    try std.testing.expectEqualStrings("widgets:write", Api.routes[1].meta.permission.?);
    try std.testing.expect(Api.routes[0].meta.auth == .jwt);
}

test "CrudApi prefers wrapper-declared CRUD methods over embedded impl" {
    const Api = CrudApi(TestEntity, TestOverrideService, .{});
    try std.testing.expectEqual(@as(usize, 5), Api.routes.len);
    var svc = TestOverrideService.init();
    var api = Api.init(&svc);
    _ = &api;
}

test "CrudApi routes through embedded impl (zero passthrough)" {
    const Api = CrudApi(TestEntity, TestImplService, .{});
    try std.testing.expectEqual(@as(usize, 5), Api.routes.len);
    try std.testing.expectEqualStrings("widgets:read", Api.routes[0].meta.permission.?);
    var svc = TestImplService.init();
    var api = Api.init(&svc);
    _ = &api;
}

test "CrudApi bulk option adds the bulk endpoint" {
    const Api = CrudApi(TestEntity, TestService, .{ .bulk = true });
    try std.testing.expectEqual(@as(usize, 6), Api.routes.len);
    try std.testing.expectEqualStrings("bulk", Api.routes[5].path);
    try std.testing.expect(Api.routes[5].method == .POST);

    const Plain = CrudApi(TestEntity, TestService, .{});
    try std.testing.expectEqual(@as(usize, 5), Plain.routes.len);
}

test "CrudApi honors permission override and public flag" {
    const Api = CrudApi(TestEntity, TestService, .{ .permission = "crm.order" });
    try std.testing.expectEqualStrings("crm.order:read", Api.routes[0].meta.permission.?);
    try std.testing.expectEqualStrings("crm.order:write", Api.routes[1].meta.permission.?);
    try std.testing.expect(Api.routes[0].meta.auth == .jwt);

    const Pub = CrudApi(TestEntity, TestService, .{ .public = true });
    try std.testing.expect(Pub.routes[0].meta.permission == null);
    try std.testing.expect(Pub.routes[0].meta.auth == .public);
}

test "CrudApi tenantId reads configurable tenant_attr" {
    const allocator = std.testing.allocator;
    const Api = CrudApi(TestEntity, TestService, .{ .tenant_attr = "org_id" });

    var ctx = try http.Context.init(allocator, .GET, "/widgets");
    defer ctx.deinit();
    try ctx.setAttr("org_id", "42");
    try std.testing.expectEqual(@as(i64, 42), try Api.tenantId(&ctx));

    // Default attr name is not read when overridden — unauthorized.
    var ctx2 = try http.Context.init(allocator, .GET, "/widgets");
    defer ctx2.deinit();
    try ctx2.setAttr("tenant_id", "42");
    try std.testing.expectError(error.Unauthorized, Api.tenantId(&ctx2));

    // Non-numeric tenant attr also maps to Unauthorized.
    var ctx3 = try http.Context.init(allocator, .GET, "/widgets");
    defer ctx3.deinit();
    try ctx3.setAttr("org_id", "not-a-number");
    try std.testing.expectError(error.Unauthorized, Api.tenantId(&ctx3));

    var ctx4 = try http.Context.init(allocator, .GET, "/widgets");
    defer ctx4.deinit();
    try ctx4.setAttr("org_id", "0");
    try std.testing.expectError(error.Unauthorized, Api.tenantId(&ctx4));
}

test "CrudApi list with dto and create with string fields do not leak" {
    const allocator = std.testing.allocator;
    const NamedEntity = struct {
        id: i64 = 0,
        org_id: i64 = 0,
        name: []const u8 = "",
    };
    const NamedDto = struct {
        id: i64,
        name: []const u8,
    };
    const NamedSvc = struct {
        allocator: std.mem.Allocator,
        pub const module_name = "named";
        pub const nest = .{"named"};
        pub fn list(self: *@This(), _: i64, _: usize, _: usize, _: ?data.SortSpec) !data.ResultSet(NamedEntity) {
            const items = try self.allocator.alloc(NamedEntity, 1);
            items[0] = .{ .id = 1, .org_id = 7, .name = "w1" };
            return data.ResultSet(NamedEntity).fromOwned(items, null);
        }
        pub fn get(_: *@This(), alloc: std.mem.Allocator, _: i64, id: i64) !?NamedEntity {
            return .{ .id = id, .org_id = 7, .name = try alloc.dupe(u8, "w1") };
        }
        pub fn create(_: *@This(), _: NamedEntity) !i64 {
            return 1;
        }
        pub fn update(_: *@This(), _: NamedEntity, _: i64) !void {}
        pub fn delete(_: *@This(), _: i64, _: i64) !void {}
    };
    const Api = CrudApi(NamedEntity, NamedSvc, .{ .dto = NamedDto });
    var svc = NamedSvc{ .allocator = allocator };
    var api_state = Api.init(&svc);

    // List with DTO projection (previously leaked `dtos` on every call).
    {
        var ctx = try http.Context.init(allocator, .GET, "/named");
        defer ctx.deinit();
        try ctx.setAttr("tenant_id", "7");
        try Api.routes[0].handler(&ctx, &api_state);
        try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
        try std.testing.expect(std.mem.indexOf(u8, ctx.response_body.items, "\"w1\"") != null);
    }

    // Create with string field (previously leaked bindJson deep-copy).
    {
        var ctx = try http.Context.init(allocator, .POST, "/named");
        defer ctx.deinit();
        try ctx.setAttr("tenant_id", "7");
        ctx.body = "{\"name\":\"widget-a\"}";
        try Api.routes[1].handler(&ctx, &api_state);
        try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
    }
}

test "CrudApi pins the app_id tenant field on create" {
    const allocator = std.testing.allocator;
    const AppEntity = struct {
        id: i64 = 0,
        app_id: i64 = 0,
        name: []const u8 = "",
        pub const sql_tenant_column: ?[]const u8 = "app_id";
    };
    const AppSvc = struct {
        last: AppEntity = .{},
        pub const module_name = "apps";
        pub const nest = .{"apps"};
        pub fn list(_: *@This(), _: i64, _: usize, _: usize, _: ?data.SortSpec) !data.ResultSet(AppEntity) {
            return data.ResultSet(AppEntity).fromOwned(&.{}, null);
        }
        pub fn get(_: *@This(), _: std.mem.Allocator, _: i64, _: i64) !?AppEntity {
            return null;
        }
        pub fn create(self: *@This(), e: AppEntity) !i64 {
            self.last = e;
            return 1;
        }
        pub fn update(self: *@This(), e: AppEntity, _: i64) !void {
            self.last = e;
        }
        pub fn delete(_: *@This(), _: i64, _: i64) !void {}
    };
    const Api = CrudApi(AppEntity, AppSvc, .{});
    var svc = AppSvc{};
    var api_state = Api.init(&svc);

    {
        var ctx = try http.Context.init(allocator, .POST, "/apps");
        defer ctx.deinit();
        try ctx.setAttr("tenant_id", "7");
        ctx.body = "{\"name\":\"widget-a\",\"app_id\":99}";
        try Api.routes[1].handler(&ctx, &api_state);
        try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
        try std.testing.expectEqual(@as(i64, 7), svc.last.app_id);
    }
}

test "leftover batch34: CrudApi get frees owned string fields" {
    const allocator = std.testing.allocator;
    const NamedEntity = struct {
        id: i64 = 0,
        org_id: i64 = 0,
        name: []const u8 = "",
    };
    const NamedSvc = struct {
        pub const module_name = "named";
        pub const nest = .{"named"};
        pub fn list(_: *@This(), _: i64, _: usize, _: usize, _: ?data.SortSpec) !data.ResultSet(NamedEntity) {
            return data.ResultSet(NamedEntity).fromOwned(&.{}, null);
        }
        pub fn get(_: *@This(), alloc: std.mem.Allocator, _: i64, id: i64) !?NamedEntity {
            return .{ .id = id, .org_id = 7, .name = try alloc.dupe(u8, "owned-name") };
        }
        pub fn create(_: *@This(), _: NamedEntity) !i64 {
            return 1;
        }
        pub fn update(_: *@This(), _: NamedEntity, _: i64) !void {}
        pub fn delete(_: *@This(), _: i64, _: i64) !void {}
    };
    const Api = CrudApi(NamedEntity, NamedSvc, .{});
    var svc = NamedSvc{};
    var api_state = Api.init(&svc);
    var ctx = try http.Context.init(allocator, .GET, "/named/1");
    defer ctx.deinit();
    try ctx.setAttr("tenant_id", "7");
    try ctx.params.put(try allocator.dupe(u8, "id"), try allocator.dupe(u8, "1"));
    try Api.routes[2].handler(&ctx, &api_state);
    try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
    try std.testing.expect(std.mem.indexOf(u8, ctx.response_body.items, "owned-name") != null);
}

test "leftover batch34: CrudApi tenantId refuses non-positive tenant" {
    const Api = CrudApi(TestEntity, TestService, .{});
    const allocator = std.testing.allocator;
    var ctx = try http.Context.init(allocator, .GET, "/widgets");
    defer ctx.deinit();
    try ctx.setAttr("tenant_id", "0");
    try std.testing.expectError(error.Unauthorized, Api.tenantId(&ctx));
    try ctx.setAttr("tenant_id", "-3");
    try std.testing.expectError(error.Unauthorized, Api.tenantId(&ctx));
}

test "leftover batch34: CrudApi owner_user ignores portal role named system:admin" {
    const allocator = std.testing.allocator;
    const OwnerEntity = struct {
        id: i64 = 0,
        org_id: i64 = 0,
        user_id: i64 = 0,
        name: []const u8 = "",
    };
    const OwnerSvc = struct {
        pub const module_name = "notes";
        pub const nest = .{"notes"};
        pub fn list(_: *@This(), _: i64, _: usize, _: usize, _: ?data.SortSpec) !data.ResultSet(OwnerEntity) {
            return data.ResultSet(OwnerEntity).fromOwned(&.{}, null);
        }
        pub fn listByUser(_: *@This(), _: i64, _: usize, _: usize, _: ?data.SortSpec, _: i64) !data.ResultSet(OwnerEntity) {
            return data.ResultSet(OwnerEntity).fromOwned(&.{}, null);
        }
        pub fn get(_: *@This(), alloc: std.mem.Allocator, _: i64, id: i64) !?OwnerEntity {
            return .{ .id = id, .org_id = 7, .user_id = 2, .name = try alloc.dupe(u8, "peer") };
        }
        pub fn create(_: *@This(), _: OwnerEntity) !i64 {
            return 1;
        }
        pub fn update(_: *@This(), _: OwnerEntity, _: i64) !void {}
        pub fn delete(_: *@This(), _: i64, _: i64) !void {}
    };
    const Api = CrudApi(OwnerEntity, OwnerSvc, .{ .owner_user = true });
    var svc = OwnerSvc{};
    var api_state = Api.init(&svc);
    var ctx = try http.Context.init(allocator, .GET, "/notes/9");
    defer ctx.deinit();
    try ctx.setAttr("tenant_id", "7");
    try ctx.setAttr("user_id", "1");
    try ctx.setAttr("roles", "system:admin");
    try ctx.setAttr("permissions", "notes:read");
    try ctx.params.put(try allocator.dupe(u8, "id"), try allocator.dupe(u8, "9"));
    try Api.routes[2].handler(&ctx, &api_state);
    try std.testing.expectEqual(@as(u16, 404), ctx.status_code);
}

test "leftover batch34: CrudApi owner_user stamps caller user_id on create" {
    const allocator = std.testing.allocator;
    const OwnerEntity = struct {
        id: i64 = 0,
        org_id: i64 = 0,
        user_id: i64 = 0,
    };
    const OwnerSvc = struct {
        last: OwnerEntity = .{},
        pub const module_name = "notes";
        pub const nest = .{"notes"};
        pub fn list(_: *@This(), _: i64, _: usize, _: usize, _: ?data.SortSpec) !data.ResultSet(OwnerEntity) {
            return data.ResultSet(OwnerEntity).fromOwned(&.{}, null);
        }
        pub fn listByUser(_: *@This(), _: i64, _: usize, _: usize, _: ?data.SortSpec, _: i64) !data.ResultSet(OwnerEntity) {
            return data.ResultSet(OwnerEntity).fromOwned(&.{}, null);
        }
        pub fn get(_: *@This(), _: std.mem.Allocator, _: i64, _: i64) !?OwnerEntity {
            return null;
        }
        pub fn create(self: *@This(), e: OwnerEntity) !i64 {
            self.last = e;
            return 1;
        }
        pub fn update(_: *@This(), _: OwnerEntity, _: i64) !void {}
        pub fn delete(_: *@This(), _: i64, _: i64) !void {}
    };
    const Api = CrudApi(OwnerEntity, OwnerSvc, .{ .owner_user = true });
    var svc = OwnerSvc{};
    var api_state = Api.init(&svc);
    var ctx = try http.Context.init(allocator, .POST, "/notes");
    defer ctx.deinit();
    try ctx.setAttr("tenant_id", "7");
    try ctx.setAttr("user_id", "1");
    try ctx.setAttr("permissions", "notes:write");
    ctx.body = "{\"user_id\":99,\"org_id\":3}";
    try Api.routes[1].handler(&ctx, &api_state);
    try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
    try std.testing.expectEqual(@as(i64, 1), svc.last.user_id);
    try std.testing.expectEqual(@as(i64, 7), svc.last.org_id);
}

test "leftover batch36: CrudApi missing or non-positive tenant is 401 not 500" {
    const allocator = std.testing.allocator;
    const Api = CrudApi(TestEntity, TestService, .{ .public = true });
    var svc = TestService{};
    var api_state = Api.init(&svc);

    var server = http.Server.init(std.testing.io, allocator, 0);
    defer server.deinit();
    const AppState = struct {};
    var app_state: AppState = .{};
    var router = http.Router(AppState).init(std.testing.io, allocator, &server, &app_state);
    defer router.deinit();
    var root = router.scope("");
    try root.mount(Api, &api_state);

    {
        var resp = try http.Testkit.dispatch(&server, .GET, "/widgets", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status_code);
    }
    {
        var resp = try http.Testkit.dispatchOpts(&server, .GET, "/widgets", .{
            .attrs = &.{.{ "tenant_id", "0" }},
        });
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status_code);
    }
    {
        var resp = try http.Testkit.dispatchOpts(&server, .GET, "/widgets/abc", .{
            .attrs = &.{.{ "tenant_id", "7" }},
        });
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 400), resp.status_code);
    }
}
