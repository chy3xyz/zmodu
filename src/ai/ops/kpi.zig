//! KPI metric queries ("经营指标"): app-registered named metrics (name →
//! SQL → value column). The `kpi.query` skill lets an Agent answer business
//! questions like "本周营收多少" — the LLM only names a metric; the query and
//! semantics stay app-owned. A programmatic `Kpi.query` is also exposed.

const std = @import("std");
const SqlxBackend = @import("../../data.zig").SqlxBackend;
const sqlx = @import("../../data.zig").sqlx;
const SkillRegistry = @import("../skill.zig").SkillRegistry;
const SkillContext = @import("../skill.zig").SkillContext;
const freeValue = @import("../skill.zig").freeValue;
const skill = @import("../skill.zig");

/// A named business metric. `sql` must return exactly one row; `value_column`
/// selects the numeric value.
pub const KpiMetric = struct {
    name: []const u8,
    description: []const u8,
    sql: []const u8,
    value_column: []const u8 = "value",
    /// Tenant-scoped variant of `sql` with a single `?` placeholder bound to
    /// the caller's tenant id. A dispatch that carries a tenant must run this
    /// variant; a scoped dispatch on a metric without one refuses with
    /// `error.TenantScopeRequired` instead of answering across tenants.
    tenant_sql: ?[]const u8 = null,
};

/// Capability bundle for the KPI skill bridge. The caller owns this value and
/// sets `SkillContext.userdata = &kpi_ctx` before dispatch.
pub const KpiCtx = struct {
    backend: *SqlxBackend,
    metrics: []const KpiMetric,
};

pub const KpiResult = struct {
    name: []const u8,
    value: f64,
};

/// Query one metric programmatically. The returned struct borrows `name` from
/// the metric definition (caller-owned).
pub fn query(
    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    metric: KpiMetric,
) !KpiResult {
    return runSql(allocator, backend, metric, metric.sql, &.{});
}

/// Query one metric bound to a tenant. Runs the metric's `tenant_sql` — a
/// metric without one cannot be scoped and refuses, so a tenant-scoped caller
/// never receives an unscoped value.
pub fn queryForTenant(
    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    metric: KpiMetric,
    tenant_id: i64,
) !KpiResult {
    const scoped = metric.tenant_sql orelse return error.TenantScopeRequired;
    const args = [_]sqlx.Value{.{ .int = tenant_id }};
    return runSql(allocator, backend, metric, scoped, &args);
}

fn runSql(
    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    metric: KpiMetric,
    sql: []const u8,
    args: []const sqlx.Value,
) !KpiResult {
    var cursor = try backend.client.queryCursorEx(sql, args, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.NoRows;
    // Extract and parse the first row BEFORE advancing the cursor a second
    // time: `cursor.next()` resets the row arena / frees the previous row's
    // string storage on drivers like PostgreSQL/SQLite.
    const v = row.get(metric.value_column) orelse return error.MissingColumn;
    const value: f64 = switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        .null => 0,
        // PostgreSQL answers `SUM(NUMERIC)` as NUMERIC, which the driver
        // decodes as decimal text, and MySQL may hand DECIMAL back the same
        // way — this used to fail every SUM-backed metric on PostgreSQL with
        // `InvalidMetricValue`. A metric is a number; parse it.
        .string => |text| std.fmt.parseFloat(f64, text) catch return error.InvalidMetricValue,
        .bool => return error.InvalidMetricValue,
    };
    if (!std.math.isFinite(value)) return error.InvalidMetricValue;
    if ((try cursor.next()) != null) return error.MultipleRows;
    _ = allocator;
    return .{ .name = metric.name, .value = value };
}

/// Register `kpi.query` — an Agent names a metric and receives its value +
/// description (and the metric is guaranteed to be app-registered).
pub fn registerKpiSkills(registry: *SkillRegistry) !void {
    try registry.register(.{
        .name = "kpi.query",
        .action = .read,
        .description = "Query an app-registered business metric (e.g. daily_revenue, refund_rate); returns its value",
        .parameters = &.{
            .{ .name = "metric", .type = .string, .description = "Metric name", .required = true },
        },
        .handler = struct {
            fn h(sctx: *SkillContext, args: std.json.Value) anyerror!std.json.Value {
                try sctx.checkDeadline();
                const kc: *KpiCtx = @ptrCast(@alignCast(sctx.userdata orelse return error.KpiNotConfigured));
                if (args != .object) return error.InvalidArguments;
                const obj = args.object;
                const name_v = obj.get("metric") orelse return error.InvalidArguments;
                if (name_v != .string) return error.InvalidArguments;

                var found: ?KpiMetric = null;
                for (kc.metrics) |m| {
                    if (std.mem.eql(u8, m.name, name_v.string)) {
                        found = m;
                        break;
                    }
                }
                const metric = found orelse return error.MetricNotFound;

                // Scoped callers must never see an unscoped value: run the
                // tenant variant when the context carries a tenant, and let a
                // metric without one refuse instead of falling back to `sql`.
                const res = if (sctx.tenant_id) |tid|
                    try queryForTenant(sctx.allocator, kc.backend, metric, tid)
                else
                    try query(sctx.allocator, kc.backend, metric);
                var out = std.json.ObjectMap{};
                // The result tree is handed to the caller by the `return`
                // below; without this guard a field that fails to go in
                // strands the ones already placed. The string fields are
                // copied by `putJsonField` (which frees its own copies when
                // the put fails) — a dupe built as the `putOwned` argument had
                // no owner on that path.
                errdefer freeValue(sctx.allocator, .{ .object = out });
                try skill.putJsonField(sctx.allocator, &out, "metric", .{ .string = res.name });
                try putOwned(&out, sctx.allocator, "value", .{ .float = res.value });
                try skill.putJsonField(sctx.allocator, &out, "description", .{ .string = metric.description });
                return .{ .object = out };
            }
        }.h,
    });
}

/// ObjectMap does not copy keys and deinit does not free them; results must
/// own every key so `freeValue` can release them.
fn putOwned(obj: *std.json.ObjectMap, allocator: std.mem.Allocator, key: []const u8, value: std.json.Value) !void {
    // The key copy needs its own guard: built as the `put` argument it was
    // stranded whenever the map refused the field. The disarmed-by-`return`
    // guard leaves the value's contract alone — a `.string` here is still
    // owned by the caller.
    const k = try allocator.dupe(u8, key);
    errdefer allocator.free(k);
    try obj.put(allocator, k, value);
}

test "kpi.query returns an app-registered metric" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, amount INTEGER, status TEXT)", &.{});
    _ = try client.exec("INSERT INTO orders (amount, status) VALUES (100, 'paid'), (50, 'failed')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const metrics = [_]KpiMetric{
        .{
            .name = "paid_revenue",
            .description = "Revenue from paid orders",
            .sql = "SELECT SUM(amount) AS value FROM orders WHERE status = 'paid'",
        },
    };
    var kpi_ctx = KpiCtx{ .backend = &backend, .metrics = &metrics };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerKpiSkills(&registry);

    var sctx = SkillContext{ .allocator = a, .userdata = &kpi_ctx };
    const res = try registry.dispatch("kpi.query", &sctx, .{ .object = blk: {
        var o = std.json.ObjectMap{};
        try putOwned(&o, a, "metric", .{ .string = try a.dupe(u8, "paid_revenue") });
        break :blk o;
    } });
    defer freeValue(a, res);

    try std.testing.expectEqual(@as(f64, 100), res.object.get("value").?.float);
    try std.testing.expectEqualStrings("Revenue from paid orders", res.object.get("description").?.string);
}

test "Kpi.query reads a decimal-text value (SUM on PostgreSQL arrives as NUMERIC text)" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, amount INTEGER)", &.{});
    _ = try client.exec("INSERT INTO orders (amount) VALUES (100)", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    // SQLite hands this back as TEXT — the shape PostgreSQL's NUMERIC takes
    // once the driver decodes it.
    const metric = KpiMetric{
        .name = "revenue",
        .description = "Revenue",
        .sql = "SELECT CAST(SUM(amount) AS TEXT) AS value FROM orders",
    };
    const res = try query(allocator, &backend, metric);
    try std.testing.expectEqual(@as(f64, 100), res.value);

    // A non-numeric string stays a refusal, not a zero.
    const bad = KpiMetric{ .name = "bad", .description = "", .sql = "SELECT 'n/a' AS value" };
    try std.testing.expectError(error.InvalidMetricValue, query(allocator, &backend, bad));
    const nan_m = KpiMetric{ .name = "nan", .description = "", .sql = "SELECT 'nan' AS value" };
    try std.testing.expectError(error.InvalidMetricValue, query(allocator, &backend, nan_m));
    const inf_m = KpiMetric{ .name = "inf", .description = "", .sql = "SELECT 'inf' AS value" };
    try std.testing.expectError(error.InvalidMetricValue, query(allocator, &backend, inf_m));
}

// Same harness as the "kpi.query returns an app-registered metric" test, with
// the failing allocator on the dispatch: the walk covers the handler's result
// map (the query itself runs on the backend's client, not the context's
// allocator).
//
// Red before the handler fix: the metric/description fields were dupes built
// as `putOwned` arguments — a failed put stranded the value copy, and a later
// field's failure stranded the keys and values already placed.
test "kpi.query hands back its result at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, amount INTEGER, status TEXT)", &.{});
    _ = try client.exec("INSERT INTO orders (amount, status) VALUES (100, 'paid'), (50, 'failed')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const metrics = [_]KpiMetric{
        .{
            .name = "paid_revenue",
            .description = "Revenue from paid orders",
            .sql = "SELECT SUM(amount) AS value FROM orders WHERE status = 'paid'",
        },
    };
    var kpi_ctx = KpiCtx{ .backend = &backend, .metrics = &metrics };

    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerKpiSkills(&registry);
    var base_ctx = SkillContext{ .allocator = allocator, .userdata = &kpi_ctx };

    const Scan = struct {
        fn run(a: std.mem.Allocator, reg: *SkillRegistry, base: *SkillContext) !void {
            var sctx = base.*;
            sctx.allocator = a;
            var args = std.json.ObjectMap{};
            defer freeValue(a, .{ .object = args });
            try skill.putJsonField(a, &args, "metric", .{ .string = "paid_revenue" });
            const res = try reg.dispatch("kpi.query", &sctx, .{ .object = args });
            defer freeValue(a, res);
            try std.testing.expectEqual(@as(f64, 100), res.object.get("value").?.float);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ &registry, &base_ctx });
}

// The scoped dispatch must answer from the tenant variant only: tenant 2 asks
// and receives tenant 2's sum, not the cross-tenant total the plain `sql`
// would return.
test "kpi.query under a tenant runs the tenant-scoped variant" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, amount INTEGER, status TEXT)", &.{});
    _ = try client.exec("INSERT INTO orders (tenant_id, amount, status) VALUES (1, 100, 'paid'), (1, 5000, 'paid'), (2, 9000, 'paid')", &.{});
    _ = try client.exec("INSERT INTO orders (tenant_id, amount, status) VALUES (2, 7000, 'failed')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const metrics = [_]KpiMetric{
        .{
            .name = "paid_revenue",
            .description = "Revenue from paid orders",
            .sql = "SELECT SUM(amount) AS value FROM orders WHERE status = 'paid'",
            .tenant_sql = "SELECT SUM(amount) AS value FROM orders WHERE tenant_id = ? AND status = 'paid'",
        },
    };
    var kpi_ctx = KpiCtx{ .backend = &backend, .metrics = &metrics };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerKpiSkills(&registry);

    var sctx = SkillContext{ .allocator = a, .tenant_id = 2, .userdata = &kpi_ctx };
    const res = try registry.dispatch("kpi.query", &sctx, .{ .object = blk: {
        var o = std.json.ObjectMap{};
        try putOwned(&o, a, "metric", .{ .string = try a.dupe(u8, "paid_revenue") });
        break :blk o;
    } });
    defer freeValue(a, res);

    try std.testing.expectEqual(@as(f64, 9000), res.object.get("value").?.float);
}

// Fail-closed: a metric that only declares a plain `sql` cannot be scoped, so
// a dispatch carrying a tenant refuses instead of running the unscoped query
// across tenants. The framework cannot tell which rows belong to the caller,
// and guessing is how the metric answered across tenants before.
test "kpi.query refuses a tenant-scoped dispatch without tenant_sql" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER, amount INTEGER, status TEXT)", &.{});
    _ = try client.exec("INSERT INTO orders (tenant_id, amount, status) VALUES (1, 100, 'paid'), (2, 9000, 'paid')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const metrics = [_]KpiMetric{
        .{
            .name = "paid_revenue",
            .description = "Revenue from paid orders",
            .sql = "SELECT SUM(amount) AS value FROM orders WHERE status = 'paid'",
        },
    };
    var kpi_ctx = KpiCtx{ .backend = &backend, .metrics = &metrics };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerKpiSkills(&registry);

    var sctx = SkillContext{ .allocator = a, .tenant_id = 1, .userdata = &kpi_ctx };
    try std.testing.expectError(error.InvalidArguments, registry.get("kpi.query").?.handler(&sctx, .null));
    try std.testing.expectError(error.TenantScopeRequired, registry.dispatch("kpi.query", &sctx, .{ .object = blk: {
        var o = std.json.ObjectMap{};
        try putOwned(&o, a, "metric", .{ .string = try a.dupe(u8, "paid_revenue") });
        break :blk o;
    } }));
}
