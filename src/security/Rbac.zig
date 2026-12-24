const std = @import("std");

// ── Enums ────────────────────────────────────────────────────────

/// Kind of menu node: directory, page, or button-level permission.
pub const MenuType = enum(u8) {
    dir = 1,
    menu = 2,
    button = 3,

    pub fn fromInt(v: u8) MenuType {
        return switch (v) {
            1 => .dir,
            2 => .menu,
            3 => .button,
            else => .button,
        };
    }
};

/// Data visibility scope of a role (all / department / self).
pub const DataScope = enum(u8) {
    all = 1,
    dept_custom = 2,
    dept_only = 3,
    dept_and_child = 4,
    self_ = 5,

    pub fn fromInt(v: u8) DataScope {
        return switch (v) {
            1 => .all,
            2 => .dept_custom,
            3 => .dept_only,
            4 => .dept_and_child,
            5 => .self_,
            else => .self_,
        };
    }
};

// ── Core Types ───────────────────────────────────────────────────

/// A role row (`system_role` table): code, status, data scope and tenant.
pub const Role = struct {
    id: i64,
    name: []const u8,
    code: []const u8,
    sort: i32,
    status: u8,
    type: u8,
    remark: []const u8,
    data_scope: DataScope,
    data_scope_dept_ids: ?[]const u8,
    tenant_id: i64,
};

/// A menu row (`system_menu` table): permission code, route and flags.
pub const Menu = struct {
    id: i64,
    name: []const u8,
    permission: []const u8,
    menu_type: MenuType,
    sort: i32,
    parent_id: i64,
    path: []const u8,
    icon: []const u8,
    component: []const u8,
    component_name: []const u8,
    status: u8,
    visible: bool,
    keep_alive: bool,
    always_show: bool,

    pub fn isDir(self: Menu) bool {
        return self.menu_type == .dir;
    }
    pub fn isMenu(self: Menu) bool {
        return self.menu_type == .menu;
    }
    pub fn isButton(self: Menu) bool {
        return self.menu_type == .button;
    }
};

/// Role ↔ menu link row.
pub const RoleMenu = struct {
    id: i64,
    role_id: i64,
    menu_id: i64,
};

/// User ↔ role link row.
pub const UserRole = struct {
    id: i64,
    user_id: i64,
    role_id: i64,
};

/// Menu node with a child list; built by `RbacEngine.buildMenuTree`.
pub const MenuTreeNode = struct {
    id: i64,
    name: []const u8,
    path: []const u8,
    icon: []const u8,
    component: []const u8,
    component_name: []const u8,
    permission: []const u8,
    menu_type: MenuType,
    visible: bool,
    keep_alive: bool,
    always_show: bool,
    parent_id: i64,
    sort: i32,
    children: std.ArrayList(MenuTreeNode) = .empty,

    pub fn deinit(self: *MenuTreeNode, allocator: std.mem.Allocator) void {
        for (self.children.items) |*child| {
            child.deinit(allocator);
        }
        self.children.deinit(allocator);
        self.* = undefined;
    }
};

/// AuthInfo — identity and permission set carried on the request context.
/// Authentication info populated from JWT claims.
///
/// IMPORTANT: `permissions` starts empty. The caller MUST load permissions
/// from the database after JWT verification and populate this map before
/// calling hasPermission/hasAnyPermission/hasAllPermission:
///
///   var auth = ...; // from JWT
///   try loadPermissions(&auth, auth.role_ids); // user-defined DB lookup
pub const AuthInfo = struct {
    user_id: i64,
    tenant_id: i64,
    username: []const u8,
    role_ids: []const i64,
    permissions: std.StringHashMap(bool),

    pub fn deinit(self: *AuthInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.username);
        allocator.free(self.role_ids);
        var it = self.permissions.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        self.permissions.deinit();
        self.* = undefined;
    }

    pub fn hasPermission(self: *const AuthInfo, perm: []const u8) bool {
        if (self.permissions.count() == 0) return false;
        return self.permissions.contains(perm);
    }

    pub fn hasAnyPermission(self: *const AuthInfo, perms: []const []const u8) bool {
        for (perms) |p| {
            if (self.hasPermission(p)) return true;
        }
        return false;
    }

    pub fn hasAllPermissions(self: *const AuthInfo, perms: []const []const u8) bool {
        for (perms) |p| {
            if (!self.hasPermission(p)) return false;
        }
        return true;
    }
};

/// `expr` is one permission code or `|`-separated alternatives — the syntax a
/// `RouteMeta.permission` / `RouteMeta.roles` declares. CSV entries are trimmed
/// and empties ignored.
///
/// Shared by the permission gate and `Context.permissionMatches` so a handler
/// asking "which side of `portal:user|portal:shop` am I on?" gets the gate's
/// answer rather than a second, drifting implementation.
pub fn exprMatchesAuthInfo(auth: *const AuthInfo, expr: []const u8) bool {
    var alts = std.mem.splitScalar(u8, expr, '|');
    while (alts.next()) |alt| {
        const want = std.mem.trim(u8, alt, " \t");
        if (want.len == 0) continue;
        if (auth.hasPermission(want)) return true;
    }
    return false;
}

/// See `exprMatchesAuthInfo`. Matches against a comma-separated role/permission
/// list such as the `roles` / `permissions` context attrs.
pub fn exprMatchesCsv(csv: []const u8, expr: []const u8) bool {
    var alts = std.mem.splitScalar(u8, expr, '|');
    while (alts.next()) |alt| {
        const want = std.mem.trim(u8, alt, " \t");
        if (want.len == 0) continue;
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |entry| {
            const trimmed = std.mem.trim(u8, entry, " \t");
            if (trimmed.len > 0 and std.mem.eql(u8, trimmed, want)) return true;
        }
    }
    return false;
}

// ── RBAC Engine ──────────────────────────────────────────────────

pub const RbacEngine = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) RbacEngine {
        return .{ .allocator = allocator };
    }

    /// Collects non-empty `menu.permission` values from a flat list into a set.
    pub fn buildPermissionSet(allocator: std.mem.Allocator, menus: []const Menu) !std.StringHashMap(bool) {
        var set = std.StringHashMap(bool).init(allocator);
        errdefer set.deinit();
        for (menus) |menu| {
            if (menu.permission.len > 0) {
                try set.put(menu.permission, true);
            }
        }
        return set;
    }

    /// Builds a parent/child menu tree from a flat menu list.
    /// Nodes whose `parent_id` is `root_id` (or unknown) become top-level.
    pub fn buildMenuTree(self: *const RbacEngine, menus: []const Menu, root_id: i64) !std.ArrayList(MenuTreeNode) {
        var nodes: std.ArrayList(MenuTreeNode) = .empty;
        errdefer {
            for (nodes.items) |*n| n.deinit(self.allocator);
            nodes.deinit(self.allocator);
        }

        // Index non-button menus by id so we can detect orphans and cycles before
        // materializing the owned tree bottom-up.
        var by_id = std.AutoHashMap(i64, usize).init(self.allocator);
        defer by_id.deinit();
        for (menus, 0..) |menu, idx| {
            if (menu.menu_type == .button) continue;
            try by_id.put(menu.id, idx);
        }

        // Track visited ids to guard against cyclic parent_id chains in corrupt DB rows.
        var visited = std.AutoHashMap(i64, void).init(self.allocator);
        defer visited.deinit();

        for (menus) |menu| {
            if (menu.menu_type == .button) continue;
            const is_root = menu.parent_id == root_id or !by_id.contains(menu.parent_id) or menu.parent_id == menu.id;
            if (!is_root) continue;
            var node = try self.buildSubtree(menus, &by_id, &visited, menu);
            errdefer node.deinit(self.allocator);
            try nodes.append(self.allocator, node);
        }

        // Any remaining unvisited menus belong to a cycle (e.g. A -> B -> A):
        // attach them as top-level nodes so they are neither silently lost nor
        // cause infinite recursion.
        for (menus) |menu| {
            if (menu.menu_type == .button) continue;
            if (visited.contains(menu.id)) continue;
            var node = try self.buildSubtree(menus, &by_id, &visited, menu);
            errdefer node.deinit(self.allocator);
            try nodes.append(self.allocator, node);
        }

        sortTreeNodes(nodes);
        return nodes;
    }

    fn buildSubtree(
        self: *const RbacEngine,
        menus: []const Menu,
        by_id: *const std.AutoHashMap(i64, usize),
        visited: *std.AutoHashMap(i64, void),
        menu: Menu,
    ) !MenuTreeNode {
        try visited.put(menu.id, {});
        var node = MenuTreeNode{
            .id = menu.id,
            .name = menu.name,
            .path = menu.path,
            .icon = menu.icon,
            .component = menu.component,
            .component_name = menu.component_name,
            .permission = menu.permission,
            .menu_type = menu.menu_type,
            .visible = menu.visible,
            .keep_alive = menu.keep_alive,
            .always_show = menu.always_show,
            .parent_id = menu.parent_id,
            .sort = menu.sort,
        };
        errdefer node.deinit(self.allocator);

        for (menus) |candidate| {
            if (candidate.menu_type == .button) continue;
            if (candidate.parent_id != menu.id) continue;
            if (visited.contains(candidate.id)) continue;
            var child = try self.buildSubtree(menus, by_id, visited, candidate);
            errdefer child.deinit(self.allocator);
            try node.children.append(self.allocator, child);
        }
        return node;
    }

    /// Prunes nodes without permission grants; childless directories go too.
    pub fn filterTreeByPermission(self: *const RbacEngine, tree: *std.ArrayList(MenuTreeNode), auth: *const AuthInfo) void {
        var i: usize = 0;
        while (i < tree.items.len) {
            var node = &tree.items[i];
            self.filterTreeByPermission(&node.children, auth);

            if (node.permission.len > 0 and !auth.hasPermission(node.permission)) {
                if (node.menu_type == .menu) {
                    node.deinit(self.allocator);
                    _ = tree.orderedRemove(i);
                    continue;
                }
                if (node.children.items.len == 0) {
                    node.deinit(self.allocator);
                    _ = tree.orderedRemove(i);
                    continue;
                }
            }
            i += 1;
        }
    }

    fn sortTreeNodes(nodes: std.ArrayList(MenuTreeNode)) void {
        const Ctx = struct {
            fn less(_: void, a: MenuTreeNode, b: MenuTreeNode) bool {
                if (a.sort != b.sort) return a.sort < b.sort;
                return a.id < b.id;
            }
        };
        std.sort.pdq(MenuTreeNode, nodes.items, {}, Ctx.less);
        for (nodes.items) |*node| {
            sortTreeNodes(node.children);
        }
    }
};

// ── Permission constants ─────────────────────────────────────────

pub const Permissions = struct {
    pub const system_user_list = "system:user:query";
    pub const system_user_create = "system:user:create";
    pub const system_user_update = "system:user:update";
    pub const system_user_delete = "system:user:delete";
    pub const system_user_export = "system:user:export";
    pub const system_user_import = "system:user:import";

    pub const system_role_list = "system:role:query";
    pub const system_role_create = "system:role:create";
    pub const system_role_update = "system:role:update";
    pub const system_role_delete = "system:role:delete";

    pub const system_menu_list = "system:menu:query";
    pub const system_menu_create = "system:menu:create";
    pub const system_menu_update = "system:menu:update";
    pub const system_menu_delete = "system:menu:delete";

    pub const system_dept_list = "system:dept:query";
    pub const system_dept_create = "system:dept:create";
    pub const system_dept_update = "system:dept:update";
    pub const system_dept_delete = "system:dept:delete";

    pub const system_dict_list = "system:dict:query";
    pub const system_dict_create = "system:dict:create";
    pub const system_dict_update = "system:dict:update";
    pub const system_dict_delete = "system:dict:delete";

    pub const system_tenant_list = "system:tenant:query";
    pub const system_tenant_create = "system:tenant:create";
    pub const system_tenant_update = "system:tenant:update";
    pub const system_tenant_delete = "system:tenant:delete";

    /// tenant-mgmt / SaaS examples
    pub const tenant_read = "tenant:read";
    pub const tenant_write = "tenant:write";
    pub const tenant_suspend = "tenant:suspend";
};

/// Maps JWT **role name** strings → fine-grained permission codes.
/// Used by catalog JWT middleware (`jwtAuthFromCatalogWithPermissions`).
pub const RolePermissionTable = struct {
    rows: []const Row,

    pub const Row = struct {
        role: []const u8,
        permissions: []const []const u8,
    };

    /// Collect unique permissions for the given role names into a owned CSV string.
    pub fn permissionsCsv(self: RolePermissionTable, allocator: std.mem.Allocator, roles: []const []const u8) ![]u8 {
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(allocator);

        for (roles) |role| {
            for (self.rows) |row| {
                if (!std.mem.eql(u8, row.role, role)) continue;
                for (row.permissions) |p| {
                    var dup = false;
                    for (list.items) |existing| {
                        if (std.mem.eql(u8, existing, p)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) try list.append(allocator, p);
                }
            }
        }

        if (list.items.len == 0) return try allocator.dupe(u8, "");

        var total: usize = 0;
        for (list.items, 0..) |p, i| {
            total += p.len;
            if (i > 0) total += 1;
        }
        const buf = try allocator.alloc(u8, total);
        var off: usize = 0;
        for (list.items, 0..) |p, i| {
            if (i > 0) {
                buf[off] = ',';
                off += 1;
            }
            @memcpy(buf[off..][0..p.len], p);
            off += p.len;
        }
        return buf;
    }

    /// Insert permissions into an AuthInfo map (keys owned by `allocator`).
    pub fn grantToAuthInfo(self: RolePermissionTable, allocator: std.mem.Allocator, auth: *AuthInfo, roles: []const []const u8) !void {
        for (roles) |role| {
            for (self.rows) |row| {
                if (!std.mem.eql(u8, row.role, role)) continue;
                for (row.permissions) |p| {
                    if (auth.permissions.contains(p)) continue;
                    const key = try allocator.dupe(u8, p);
                    errdefer allocator.free(key);
                    try auth.permissions.put(key, true);
                }
            }
        }
    }
};

// ── Tests ──

test "AuthInfo hasPermission" {
    const allocator = std.testing.allocator;
    var auth = AuthInfo{
        .user_id = 1,
        .tenant_id = 1,
        .username = try allocator.dupe(u8, "test"),
        .role_ids = try allocator.alloc(i64, 0),
        .permissions = std.StringHashMap(bool).init(allocator),
    };

    // Empty permissions: always deny
    try std.testing.expect(!auth.hasPermission("read"));
    try std.testing.expect(!auth.hasAnyPermission(&.{"read"}));
    try std.testing.expect(auth.hasAllPermissions(&.{})); // empty set: trivially true

    // Add permissions
    try auth.permissions.put(try allocator.dupe(u8, "read"), true);
    try auth.permissions.put(try allocator.dupe(u8, "write"), true);

    try std.testing.expect(auth.hasPermission("read"));
    try std.testing.expect(!auth.hasPermission("delete"));
    try std.testing.expect(auth.hasAnyPermission(&.{ "delete", "read" }));
    try std.testing.expect(auth.hasAllPermissions(&.{ "read", "write" }));
    try std.testing.expect(!auth.hasAllPermissions(&.{ "read", "write", "admin" }));

    auth.deinit(allocator);
}

test "RolePermissionTable maps roles to permission CSV" {
    const allocator = std.testing.allocator;
    const table = RolePermissionTable{ .rows = &.{
        .{ .role = "admin", .permissions = &.{ Permissions.tenant_suspend, Permissions.tenant_write } },
        .{ .role = "user", .permissions = &.{Permissions.tenant_read} },
    } };
    const csv = try table.permissionsCsv(allocator, &.{ "user", "admin" });
    defer allocator.free(csv);
    try std.testing.expect(std.mem.indexOf(u8, csv, Permissions.tenant_suspend) != null);
    try std.testing.expect(std.mem.indexOf(u8, csv, Permissions.tenant_read) != null);
}

test "DataScope fromInt" {
    try std.testing.expectEqual(DataScope.all, DataScope.fromInt(1));
    try std.testing.expectEqual(DataScope.self_, DataScope.fromInt(5));
    try std.testing.expectEqual(DataScope.self_, DataScope.fromInt(99)); // default
}

test "Menu isDir isMenu isButton" {
    const menu = Menu{ .menu_type = .dir, .id = 0, .name = "", .permission = "", .sort = 0, .parent_id = 0, .path = "", .icon = "", .component = "", .component_name = "", .status = 0, .visible = false, .keep_alive = false, .always_show = false };
    const item = Menu{ .menu_type = .menu, .id = 0, .name = "", .permission = "", .sort = 0, .parent_id = 0, .path = "", .icon = "", .component = "", .component_name = "", .status = 0, .visible = false, .keep_alive = false, .always_show = false };
    const btn = Menu{ .menu_type = .button, .id = 0, .name = "", .permission = "", .sort = 0, .parent_id = 0, .path = "", .icon = "", .component = "", .component_name = "", .status = 0, .visible = false, .keep_alive = false, .always_show = false };

    try std.testing.expect(menu.isDir());
    try std.testing.expect(!menu.isButton());
    try std.testing.expect(item.isMenu());
    try std.testing.expect(btn.isButton());
}

test "RbacEngine buildMenuTree and filterTreeByPermission work without leaks or cycle hang" {
    const allocator = std.testing.allocator;
    const engine = RbacEngine.init(allocator);
    const menus = [_]Menu{
        .{ .id = 2, .name = "Users", .permission = "user:read", .menu_type = .menu, .sort = 2, .parent_id = 1, .path = "/users", .icon = "", .component = "", .component_name = "", .status = 1, .visible = true, .keep_alive = false, .always_show = false },
        .{ .id = 1, .name = "System", .permission = "sys:dir", .menu_type = .dir, .sort = 1, .parent_id = 0, .path = "/sys", .icon = "", .component = "", .component_name = "", .status = 1, .visible = true, .keep_alive = false, .always_show = false },
        .{ .id = 3, .name = "Secret", .permission = "secret:read", .menu_type = .menu, .sort = 1, .parent_id = 1, .path = "/secret", .icon = "", .component = "", .component_name = "", .status = 1, .visible = true, .keep_alive = false, .always_show = false },
        .{ .id = 4, .name = "Btn", .permission = "user:del", .menu_type = .button, .sort = 1, .parent_id = 2, .path = "", .icon = "", .component = "", .component_name = "", .status = 1, .visible = true, .keep_alive = false, .always_show = false },
    };

    var tree = try engine.buildMenuTree(&menus, 0);
    defer {
        for (tree.items) |*n| n.deinit(allocator);
        tree.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), tree.items.len);
    try std.testing.expectEqual(@as(i64, 1), tree.items[0].id);
    try std.testing.expectEqual(@as(usize, 2), tree.items[0].children.items.len);
    try std.testing.expectEqual(@as(i64, 3), tree.items[0].children.items[0].id); // sort=1 before sort=2

    var auth = AuthInfo{
        .user_id = 1,
        .tenant_id = 1,
        .username = try allocator.dupe(u8, "u"),
        .role_ids = try allocator.alloc(i64, 0),
        .permissions = std.StringHashMap(bool).init(allocator),
    };
    defer auth.deinit(allocator);
    try auth.permissions.put(try allocator.dupe(u8, "user:read"), true);

    engine.filterTreeByPermission(&tree, &auth);
    try std.testing.expectEqual(@as(usize, 1), tree.items.len);
    try std.testing.expectEqual(@as(usize, 1), tree.items[0].children.items.len);
    try std.testing.expectEqual(@as(i64, 2), tree.items[0].children.items[0].id);
}
