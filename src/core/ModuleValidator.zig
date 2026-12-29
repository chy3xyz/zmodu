const std = @import("std");
const ApplicationModules = @import("./Module.zig").ApplicationModules;
const ModuleInfo = @import("./Module.zig").ModuleInfo;
const Subdomain = @import("./Module.zig").Subdomain;
const ZmoduError = @import("./Error.zig").ZmoduError;

/// Validates that all module dependencies exist and checks for circular dependencies
pub fn validateModules(modules: *ApplicationModules) !void {
    if (modules.modules.count() == 0) {
        std.log.warn("No modules registered for validation", .{});
        return;
    }

    var iter = modules.modules.iterator();
    while (iter.next()) |entry| {
        const module = entry.value_ptr.*;

        if (module.name.len == 0) {
            std.log.warn("Module with empty name found", .{});
            return ZmoduError.InvalidModuleName;
        }

        for (module.deps) |dep| {
            if (std.mem.eql(u8, module.name, dep)) {
                std.log.warn("Module '{s}' depends on itself", .{module.name});
                return ZmoduError.SelfDependency;
            }

            if (!modules.modules.contains(dep)) {
                std.log.warn("Module '{s}' is missing dependency: '{s}'", .{ module.name, dep });
                return ZmoduError.DependencyNotFound;
            }
            if (modules.modules.get(dep)) |target| {
                if (target.is_internal) {
                    std.log.warn("Module '{s}' depends on internal module '{s}'", .{ module.name, dep });
                    return ZmoduError.DependencyViolation;
                }
            }
        }
    }

    try checkCircularDependencies(modules);
    try validateDomainDeclarations(modules);

    std.log.info("All module dependencies validated successfully ({d} modules)", .{modules.modules.count()});
}

/// Declaration checks for `Module.domains` and `Module.allowed_dependencies`.
/// Source imports are not visible here; `zmodu doctor` checks those.
fn validateDomainDeclarations(modules: *ApplicationModules) !void {
    var iter = modules.modules.iterator();
    while (iter.next()) |entry| {
        const module = entry.value_ptr.*;
        if (module.allowed_dependencies.len > 0) {
            for (module.allowed_dependencies) |allowed| {
                if (!modules.modules.contains(allowed)) {
                    std.log.warn("Module '{s}' allows unknown dependency '{s}'", .{ module.name, allowed });
                    return ZmoduError.DependencyViolation;
                }
            }
            for (module.deps) |dep| {
                if (!containsName(module.allowed_dependencies, dep)) {
                    std.log.warn("Module '{s}' depends on '{s}', which is not in allowed_dependencies", .{ module.name, dep });
                    return ZmoduError.DependencyViolation;
                }
            }
        }

        for (module.domains, 0..) |domain, i| {
            if (domain.name.len == 0 or domain.path.len == 0 or !safeDomainPath(domain.path)) {
                std.log.warn("Module '{s}' has a subdomain with an empty or unsafe path", .{module.name});
                return ZmoduError.DependencyViolation;
            }
            try rejectDuplicateEntries(module.name, domain.public, "subdomain public");
            for (domain.interfaces, 0..) |iface, iface_i| {
                if (iface.name.len == 0 or iface.files.len == 0) {
                    std.log.warn("Module '{s}' has an interface with an empty name or file list", .{module.name});
                    return ZmoduError.DependencyViolation;
                }
                if (domainNamed(module.domains, iface.name)) {
                    std.log.warn("Module '{s}' interface '{s}' conflicts with a subdomain name", .{ module.name, iface.name });
                    return ZmoduError.DependencyViolation;
                }
                for (domain.interfaces[0..iface_i]) |earlier_iface| {
                    if (std.mem.eql(u8, earlier_iface.name, iface.name)) {
                        std.log.warn("Module '{s}' repeats interface name '{s}'", .{ module.name, iface.name });
                        return ZmoduError.DependencyViolation;
                    }
                }
                for (module.domains[0..i]) |earlier_domain| {
                    for (earlier_domain.interfaces) |earlier_iface| {
                        if (std.mem.eql(u8, earlier_iface.name, iface.name)) {
                            std.log.warn("Module '{s}' repeats interface name '{s}'", .{ module.name, iface.name });
                            return ZmoduError.DependencyViolation;
                        }
                    }
                }
                try rejectDuplicateEntries(module.name, iface.files, "interface files");
            }
            for (domain.owns) |owned| {
                for (module.domains[0..i]) |earlier| {
                    if (containsName(earlier.owns, owned)) {
                        std.log.warn("Module '{s}' schema '{s}' has two owners", .{ module.name, owned });
                        return ZmoduError.DependencyViolation;
                    }
                }
            }
            for (module.domains[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.name, domain.name) or std.mem.eql(u8, earlier.path, domain.path)) {
                    std.log.warn("Module '{s}' repeats subdomain name or path '{s}'", .{ module.name, domain.name });
                    return ZmoduError.DependencyViolation;
                }
            }
            for (domain.allowed) |target| {
                if (std.mem.eql(u8, target, domain.name)) {
                    std.log.warn("Module '{s}' subdomain '{s}' allows itself", .{ module.name, domain.name });
                    return ZmoduError.DependencyViolation;
                }
                if (!domainNamed(module.domains, target) and !interfaceNamed(module.domains, target)) {
                    std.log.warn("Module '{s}' subdomain '{s}' allows unknown subdomain '{s}'", .{ module.name, domain.name, target });
                    return ZmoduError.DependencyViolation;
                }
            }
        }
        if (try domainGraphHasBlockingCycle(modules.allocator, module.domains)) |cycle_path| {
            defer modules.allocator.free(cycle_path);
            std.log.warn("Module '{s}' subdomain allowed-graph has a cycle: {s}; make every edge mutual or merge the subdomains", .{ module.name, cycle_path });
            return ZmoduError.CircularDependency;
        }
        for (module.aggregate, 0..) |path, i| {
            if (!safeDomainPath(path)) {
                std.log.warn("Module '{s}' has an empty or unsafe aggregate path", .{module.name});
                return ZmoduError.DependencyViolation;
            }
            for (module.aggregate[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier, path)) {
                    std.log.warn("Module '{s}' repeats aggregate path '{s}'", .{ module.name, path });
                    return ZmoduError.DependencyViolation;
                }
            }
            for (module.domains) |domain| {
                if (std.mem.eql(u8, domain.path, path)) {
                    std.log.warn("Module '{s}' aggregate path '{s}' is also a subdomain path", .{ module.name, path });
                    return ZmoduError.DependencyViolation;
                }
            }
        }
    }
}

fn rejectDuplicateEntries(module_name: []const u8, listed: []const []const u8, label: []const u8) !void {
    for (listed, 0..) |item, i| {
        for (listed[0..i]) |earlier| {
            if (!std.mem.eql(u8, earlier, item)) continue;
            std.log.warn("Module '{s}' {s} surface repeats '{s}'", .{ module_name, label, item });
            return ZmoduError.DependencyViolation;
        }
    }
}

fn containsName(names: []const []const u8, needle: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, needle)) return true;
    }
    return false;
}

fn domainNamed(domains: []const Subdomain, name: []const u8) bool {
    for (domains) |domain| {
        if (std.mem.eql(u8, domain.name, name)) return true;
    }
    return false;
}

fn interfaceNamed(domains: []const Subdomain, name: []const u8) bool {
    for (domains) |domain| {
        for (domain.interfaces) |iface| {
            if (std.mem.eql(u8, iface.name, name)) return true;
        }
    }
    return false;
}

fn safeDomainPath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[0] == '\\') return false;
    for (path) |c| {
        if (c == '\\' or c == ':' or c == 0) return false;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn domainGraphHasBlockingCycle(allocator: std.mem.Allocator, domains: []const Subdomain) !?[]u8 {
    if (domains.len == 0) return null;
    const visited = try allocator.alloc(bool, domains.len);
    defer allocator.free(visited);
    var stack = std.ArrayList(usize).empty;
    defer stack.deinit(allocator);
    for (domains, 0..) |domain, from| {
        for (domain.allowed) |target| {
            const to = domainIndex(domains, target) orelse interfaceIndex(domains, target) orelse continue;
            if (to == from) continue;
            // An edge whose reverse exists is a reciprocal dependency. A cycle
            // is allowed only when every edge on it is reciprocal, so only
            // non-reciprocal edges can start a blocking cycle.
            if (allowsDomain(domains, to, from)) continue;
            @memset(visited, false);
            stack.clearRetainingCapacity();
            visited[to] = true;
            try stack.append(allocator, to);
            if (!try domainReachable(allocator, domains, to, from, visited, &stack)) continue;
            return try renderCycleFromEdge(allocator, domains, from, stack.items);
        }
    }
    return null;
}

fn domainReachable(
    allocator: std.mem.Allocator,
    domains: []const Subdomain,
    current: usize,
    goal: usize,
    visited: []bool,
    stack: *std.ArrayList(usize),
) !bool {
    if (current == goal) return true;
    for (domains[current].allowed) |target| {
        const next = domainIndex(domains, target) orelse interfaceIndex(domains, target) orelse continue;
        if (visited[next]) continue;
        visited[next] = true;
        try stack.append(allocator, next);
        if (try domainReachable(allocator, domains, next, goal, visited, stack)) return true;
        _ = stack.pop();
    }
    return false;
}

fn allowsDomain(domains: []const Subdomain, from: usize, dest: usize) bool {
    for (domains[from].allowed) |target| {
        const next = domainIndex(domains, target) orelse interfaceIndex(domains, target) orelse continue;
        if (next == dest) return true;
    }
    return false;
}

fn renderCycleFromEdge(
    allocator: std.mem.Allocator,
    domains: []const Subdomain,
    from: usize,
    cycle_nodes: []const usize,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, domains[from].name);
    for (cycle_nodes) |node| {
        try out.appendSlice(allocator, " -> ");
        try out.appendSlice(allocator, domains[node].name);
    }
    return out.toOwnedSlice(allocator);
}

fn domainIndex(domains: []const Subdomain, name: []const u8) ?usize {
    for (domains, 0..) |domain, i| {
        if (std.mem.eql(u8, domain.name, name)) return i;
    }
    return null;
}

fn interfaceIndex(domains: []const Subdomain, name: []const u8) ?usize {
    for (domains, 0..) |domain, i| {
        for (domain.interfaces) |iface| {
            if (std.mem.eql(u8, iface.name, name)) return i;
        }
    }
    return null;
}

fn checkCircularDependencies(modules: *ApplicationModules) !void {
    var visited = std.StringHashMap(void).init(modules.allocator);
    defer visited.deinit();

    var in_stack = std.StringHashMap(void).init(modules.allocator);
    defer in_stack.deinit();

    var path = std.ArrayList([]const u8).empty;
    defer path.deinit(modules.allocator);

    var iter = modules.modules.iterator();
    while (iter.next()) |entry| {
        const module_name = entry.key_ptr.*;
        if (visited.contains(module_name)) continue;

        in_stack.clearRetainingCapacity();
        path.clearRetainingCapacity();

        if (try hasCircularDependency(modules, module_name, &visited, &in_stack, &path)) {
            std.log.warn("Circular dependency detected: {s}", .{module_name});
            return ZmoduError.CircularDependency;
        }
    }
}

fn hasCircularDependency(
    modules: *ApplicationModules,
    module_name: []const u8,
    visited: *std.StringHashMap(void),
    in_stack: *std.StringHashMap(void),
    path: *std.ArrayList([]const u8),
) !bool {
    if (in_stack.contains(module_name)) {
        try path.append(modules.allocator, module_name);
        return true;
    }

    if (visited.contains(module_name)) {
        return false;
    }

    const module_info = modules.get(module_name) orelse return false;

    try visited.put(module_name, {});
    try in_stack.put(module_name, {});
    try path.append(modules.allocator, module_name);

    for (module_info.deps) |dep| {
        if (try hasCircularDependency(modules, dep, visited, in_stack, path)) {
            return true;
        }
    }

    _ = in_stack.remove(module_name);
    if (path.items.len > 0) {
        _ = path.pop();
    }

    return false;
}

test "validateModules success" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    try modules.register(ModuleInfo.init("inventory", "Inventory", &.{}));
    try modules.register(ModuleInfo.init("order", "Order", &.{"inventory"}));

    try validateModules(&modules);
}

test "validateModules missing dependency" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    try modules.register(ModuleInfo.init("order", "Order", &.{"inventory"}));

    const result = validateModules(&modules);
    try std.testing.expectError(error.DependencyNotFound, result);
}

test "validateModules self dependency" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    try modules.register(ModuleInfo.init("order", "Order", &.{"order"}));

    const result = validateModules(&modules);
    try std.testing.expectError(error.SelfDependency, result);
}

test "validateModules circular dependency" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    try modules.register(ModuleInfo.init("a", "A", &.{"b"}));
    try modules.register(ModuleInfo.init("b", "B", &.{"a"}));

    const result = validateModules(&modules);
    try std.testing.expectError(error.CircularDependency, result);
}

test "validateModules accepts a subdomain allow-list, mutual cycles, and rejects a non-mutual cycle" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    var shop = ModuleInfo.init("shop", "Shop", &.{});
    shop.domains = &.{
        .{ .name = "catalog", .path = "catalog", .public = &.{"service.zig"} },
        .{ .name = "trade.order", .path = "trade/order", .public = &.{"service.zig"}, .allowed = &.{"catalog"} },
    };
    try modules.register(shop);
    try validateModules(&modules);

    var mutual = ApplicationModules.init(allocator);
    defer mutual.deinit();
    var mutual_shop = ModuleInfo.init("shop", "Shop", &.{});
    mutual_shop.domains = &.{
        .{ .name = "engine", .path = "engine", .allowed = &.{"dataset"} },
        .{ .name = "dataset", .path = "dataset", .allowed = &.{"engine"} },
    };
    try mutual.register(mutual_shop);
    try validateModules(&mutual);

    var cyclic = ApplicationModules.init(allocator);
    defer cyclic.deinit();
    var bad = ModuleInfo.init("shop", "Shop", &.{});
    bad.domains = &.{
        .{ .name = "a", .path = "a", .allowed = &.{"b"} },
        .{ .name = "b", .path = "b", .allowed = &.{"c"} },
        .{ .name = "c", .path = "c", .allowed = &.{"a"} },
    };
    try cyclic.register(bad);
    try std.testing.expectError(error.CircularDependency, validateModules(&cyclic));
}

test "validateModules rejects a non-mutual cycle through a mutual edge" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();
    var shop = ModuleInfo.init("shop", "Shop", &.{});
    shop.domains = &.{
        .{ .name = "a", .path = "a", .allowed = &.{ "b", "c" } },
        .{ .name = "b", .path = "b", .allowed = &.{"a"} },
        .{ .name = "c", .path = "c", .allowed = &.{"b"} },
    };
    try modules.register(shop);
    try std.testing.expectError(error.CircularDependency, validateModules(&modules));
}

test "validateModules rejects an aggregate path that matches a subdomain" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();
    var shop = ModuleInfo.init("shop", "Shop", &.{});
    shop.domains = &.{
        .{ .name = "trade.order", .path = "trade/order", .public = &.{"service.zig"} },
    };
    shop.aggregate = &.{"trade/order"};
    try modules.register(shop);
    try std.testing.expectError(error.DependencyViolation, validateModules(&modules));
}

test "validateModules rejects a dependency outside allowed_dependencies" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();
    try modules.register(ModuleInfo.init("inventory", "Inventory", &.{}));
    var order = ModuleInfo.init("order", "Order", &.{"inventory"});
    order.allowed_dependencies = &.{"user"};
    try modules.register(ModuleInfo.init("user", "User", &.{}));
    try modules.register(order);
    try std.testing.expectError(error.DependencyViolation, validateModules(&modules));
}

test "validateModules empty" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    try validateModules(&modules);
}

test "safeDomainPath rejects backslash, dot segments, empty segments, and drive colons" {
    try std.testing.expect(safeDomainPath("trade/order"));
    try std.testing.expect(!safeDomainPath("trade\\..\\secret"));
    try std.testing.expect(!safeDomainPath("trade//order"));
    try std.testing.expect(!safeDomainPath("trade/"));
    try std.testing.expect(!safeDomainPath("trade/./order"));
    try std.testing.expect(!safeDomainPath("."));
    try std.testing.expect(!safeDomainPath("C:trade"));
}
