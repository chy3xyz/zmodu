//! Internal runtime route registrar (phase B of the RouteGroup removal).
//!
//! **Not public API**: `http.zig` does not re-export this, `Server` has no
//! `group()` any more, and new code registers runtime routes through
//! `http.Router.scope(prefix).get/post/…/ws` (`ComptimeRouter.Scoped`). The
//! only callers left are framework-owned runtime registration (dashboard,
//! profiles, static files, SSE) and tests that need a prefix without building
//! a whole `Router(AppState)`.
//!
//! Semantics are unchanged from the old `RouteGroup`: join the prefix, attach
//! the scope middleware, register through `Server.addRoute` (or
//! `ws_handlers`). Routes registered here are *runtime* routes and stay
//! outside the comptime catalog — the caveat is documented on
//! `ComptimeRouter.Scoped.get`.

const std = @import("std");
const server_mod = @import("Server.zig");

const Server = server_mod.Server;
const Middleware = server_mod.Middleware;
const HandlerFn = server_mod.HandlerFn;
const Method = server_mod.Method;
const WsConnectFn = server_mod.WsConnectFn;
const WsMessageFn = server_mod.WsMessageFn;
const WsCloseFn = server_mod.WsCloseFn;

pub const RouteRegistrar = struct {
    server: *Server,
    prefix: []const u8,
    /// Scope-local middleware applied to routes registered through this registrar.
    middleware: []const Middleware = &.{},

    pub fn init(server: *Server, prefix: []const u8) RouteRegistrar {
        return .{ .server = server, .prefix = prefix };
    }

    /// Append scope-local middleware (allocates on server; freed in Server.deinit).
    pub fn use(self: RouteRegistrar, mw: Middleware) !RouteRegistrar {
        const extended = try appendSliceOwned(
            Middleware,
            &self.server.owned_route_mw,
            self.server.allocator,
            self.middleware,
            mw,
        );
        return .{
            .server = self.server,
            .prefix = self.prefix,
            .middleware = extended,
        };
    }

    fn joinPath(self: *const RouteRegistrar, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
        const pfx = std.mem.trim(u8, self.prefix, "/");
        const rel = std.mem.trim(u8, path, "/");
        if (pfx.len == 0) return allocator.dupe(u8, rel);
        if (rel.len == 0) return allocator.dupe(u8, pfx);
        return allocator.print("{s}/{s}", .{ pfx, rel });
    }

    fn add(self: *RouteRegistrar, method: Method, path: []const u8, handler: HandlerFn, user_data: ?*anyopaque) !void {
        const full_path = try self.joinPath(self.server.allocator, path);
        defer self.server.allocator.free(full_path);

        try self.server.addRoute(.{
            .method = method,
            .path = full_path,
            .handler = handler,
            .middleware = self.middleware,
            .user_data = user_data,
        });
    }

    pub fn get(self: *RouteRegistrar, path: []const u8, handler: HandlerFn, user_data: ?*anyopaque) !void {
        try self.add(.GET, path, handler, user_data);
    }
    pub fn post(self: *RouteRegistrar, path: []const u8, handler: HandlerFn, user_data: ?*anyopaque) !void {
        try self.add(.POST, path, handler, user_data);
    }
    pub fn put(self: *RouteRegistrar, path: []const u8, handler: HandlerFn, user_data: ?*anyopaque) !void {
        try self.add(.PUT, path, handler, user_data);
    }
    pub fn delete(self: *RouteRegistrar, path: []const u8, handler: HandlerFn, user_data: ?*anyopaque) !void {
        try self.add(.DELETE, path, handler, user_data);
    }
    pub fn patch(self: *RouteRegistrar, path: []const u8, handler: HandlerFn, user_data: ?*anyopaque) !void {
        try self.add(.PATCH, path, handler, user_data);
    }
    pub fn head(self: *RouteRegistrar, path: []const u8, handler: HandlerFn, user_data: ?*anyopaque) !void {
        try self.add(.HEAD, path, handler, user_data);
    }
    pub fn options(self: *RouteRegistrar, path: []const u8, handler: HandlerFn, user_data: ?*anyopaque) !void {
        try self.add(.OPTIONS, path, handler, user_data);
    }

    /// Register a WebSocket upgrade endpoint.
    pub fn ws(self: *RouteRegistrar, path: []const u8, on_connect: WsConnectFn, on_message: WsMessageFn, on_close: WsCloseFn, user_data: ?*anyopaque) !void {
        const full_path = try self.joinPath(self.server.allocator, path);
        defer self.server.allocator.free(full_path);

        const norm_path = if (full_path.len > 0 and full_path[0] == '/') full_path[1..] else full_path;
        const slot = try reserveWsKey(&self.server.ws_handlers, self.server.allocator, norm_path);
        slot.* = .{
            .on_connect = on_connect,
            .on_message = on_message,
            .on_close = on_close,
            .user_data = user_data,
        };
    }
};

fn appendSliceOwned(
    comptime T: type,
    list: anytype,
    allocator: std.mem.Allocator,
    existing: []const T,
    item: T,
) ![]const T {
    const extended = try allocator.alloc(T, existing.len + 1);
    errdefer allocator.free(extended);
    @memcpy(extended[0..existing.len], existing);
    extended[existing.len] = item;
    try list.append(allocator, extended);
    return extended;
}

fn reserveWsKey(
    map: anytype,
    allocator: std.mem.Allocator,
    norm_path: []const u8,
) !@TypeOf(map.getPtr(norm_path).?) {
    const gop = try map.getOrPut(norm_path);
    if (!gop.found_existing) {
        const dup_path = allocator.dupe(u8, norm_path) catch |err| {
            _ = map.remove(norm_path);
            return err;
        };
        gop.key_ptr.* = dup_path;
    }
    return gop.value_ptr;
}

test "RouteRegistrar: appendSliceOwned frees extended slice on OOM" {
    const allocator = std.testing.allocator;
    var owned: std.ArrayList([]const u32) = .empty;
    defer {
        for (owned.items) |slice| allocator.free(slice);
        owned.deinit(allocator);
    }

    // Fail the second allocation (list.append) after extended slice allocation succeeds.
    var fa = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    try std.testing.expectError(
        error.OutOfMemory,
        appendSliceOwned(u32, &owned, fa.allocator(), &.{}, 42),
    );
    try std.testing.expectEqual(@as(usize, 0), owned.items.len);
}

test "RouteRegistrar: reserveWsKey overwrites without leaking and cleans up on OOM" {
    const allocator = std.testing.allocator;
    var map = std.StringHashMap(u32).init(allocator);
    defer {
        var it = map.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        map.deinit();
    }

    const first = try reserveWsKey(&map, allocator, "ws/chat");
    first.* = 1;
    const second = try reserveWsKey(&map, allocator, "ws/chat");
    second.* = 2;
    try std.testing.expectEqual(@as(usize, 1), map.count());
    try std.testing.expectEqual(@as(u32, 2), map.get("ws/chat").?);

    // Pre-allocate capacity so getOrPut succeeds while key dupe fails with OOM.
    try map.ensureTotalCapacity(4);
    try std.testing.expectError(
        error.OutOfMemory,
        reserveWsKey(&map, std.testing.failing_allocator, "ws/oom"),
    );
    try std.testing.expectEqual(@as(usize, 1), map.count());
    try std.testing.expect(map.get("ws/oom") == null);
}
