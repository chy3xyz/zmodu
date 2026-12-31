# Domain Layering Guide (`model` / `persistence` / `service` / `api`)

Applies to: zmodu v0.14+ · Zig 0.17  
Reference implementations: [`examples/tenant-shop/`](../../examples/tenant-shop/) (SQLx) · [`examples/zent-modulith/`](../../examples/zent-modulith/) (zent ORM)

## 1. Layer Responsibilities

| Layer | Responsibilities | Disallowed |
|-------|------------------|------------|
| **model** | Row structs, `sql_table_name`, `sql_tenant_column`, enum conversions, pure calculations | SQL queries, HTTP types, transactions |
| **persistence** | Parameterized SQL queries, tenant filtering, `pub const Tx` unit-of-work helpers | Business branching, starting transactions, reading clocks |
| **service** | Input validation, orchestration, `beginTx`, outbox writes, `Cmd` / `Result` types | Raw multi-line SQL, accessing `http.Context` |
| **api / BFF** | Request extraction, reading auth attributes, error mapping, `ctx.jsonStruct` | Business logic, direct persistence calls, raw SQL |

## 2. Model Layer (`model.zig`)

```zig
pub const Product = struct {
    id: i64,
    tenant_id: i64,
    name: []const u8,
    price_cents: i64,
    status: i32,
    created_at: i64,
    updated_at: i64,

    pub const sql_table_name = "products";
    pub const sql_tenant_column: ?[]const u8 = "tenant_id";
};
```

Conventions:
- Declare `pub const sql_tenant_column: ?[]const u8 = "tenant_id"` on multi-tenant models so unscoped queries fail at compile time unless explicitly calling `*Unscoped` methods.
- Document string ownership: rows from `sqlx.Client.queryRowPartial` / `queryRowsPartial` or `SqlxBackend.queryRow` / `queryRows` own their strings (free scanned string fields with `data.sqlx.freeScanned`, or `QueryResult.deinit`); strings from `queryRowPartialBorrowed` are valid only within the `BorrowedRow(T)` scope.
- Keep pure domain calculations (such as `available = qty - reserved`) on the model struct rather than in HTTP handlers.

## 3. Persistence Layer (`persistence.zig`)

### 3.1 Repository & Query Methods

For standard CRUD on a single table, prefer the generated `data.Repository(T)` over `data.orm.Orm(data.SqlxBackend)` (see [`API.md`](../reference/API.md) §17 and §4.2 below). The hand-written SQL shape below is for custom queries that need their own SQL text; **`Backend` here is `*data.Client` (`sqlx.Client`)**, as in `examples/tenant-shop/`:

```zig
pub fn ProductPersistence(comptime Backend: type) type {
    return struct {
        db: Backend, // *data.Client (sqlx.Client)

        pub fn init(db: Backend) @This() {
            return .{ .db = db };
        }

        pub fn findById(self: *@This(), tenant_id: i64, id: i64) !?model.Product {
            // `queryRowPartialOptional` maps `error.NotFound` to `null` and
            // propagates real DB errors unchanged (owned strings: caller frees).
            return self.db.queryRowPartialOptional(
                model.Product,
                "SELECT id, tenant_id, name, price_cents, status, created_at, updated_at FROM products WHERE tenant_id = ? AND id = ?",
                &.{ .{ .int = tenant_id }, .{ .int = id } },
            );
        }
    };
};
```

If your persistence struct holds `data.SqlxBackend` instead of `*data.Client`, the method names differ: `queryRow(T, sql, args) !?T` already maps `error.NotFound` to `null` (no `catch` needed), `queryRows(T, sql, args) !sqlx.QueryResult(T)`, `exec`, `beginTx() !data.sqlx.Transaction`, plus `queryRowPartialBorrowed` for arena-borrowed rows; see `src/persistence/backends/SqlxBackend.zig`.

#### 3.1.1 Model-aware chainable queries (dynamic conditions)

For dynamic filters or hand-written CRUD that must stay tenant-safe, `data.scopedQuery(T, exec, tenant_id)` composes column checks, tenant injection and `?` bound values in one chain; `exec` can be `data.SqlxBackend` or `*data.sqlx.Transaction`. Column names are validated against `T` at comptime, `sql_tenant_column` is required, and terminators own their cleanup:

```zig
var q = data.scopedQuery(model.Product, self.backend, tenant_id);
defer q.deinit();
const one = (try q.whereEq("status", 1).orderBy("id", .desc).first()) orelse return null;
// first() !?T · all() !sqlx.QueryResult(T) (caller deinit) · count() !usize
// set("status", 2).whereEq("id", id).update() !u64 · whereEq(...).delete() !u64
// update() / delete() refuse tenant-wide writes unless `.unsafeTenantWide()` is called
// (error.TenantWideWriteRequiresPredicate when only the injected tenant predicate exists)
```

Wrap multi-step writes in `backend.withTx(ctx.sqlContext(), R, fn)` so every statement inside the callback shares one `*data.sqlx.Transaction` and cannot accidentally use the outer client:

```zig
try self.backend.withTx(ctx.sqlContext(), u64, struct {
    fn run(tx: *data.sqlx.Transaction) !u64 {
        var q = data.scopedQuery(model.Product, tx, tenant_id);
        defer q.deinit();
        return try q.set("status", 2).whereEq("id", id).update();
    }
}.run);
```

Naming conventions:
- `find*`: Returns `!?T` (`error.NotFound` mapped to `null`).
- `get*` / `list*`: Returns `!T` or `![]T`.
- For tenant-scoped tables, `tenant_id` is always the first business parameter after `self`.

### 3.2 Cross-Module Transactions (`pub const Tx`)

When a workflow spans multiple tables across modules in a single database transaction (e.g., checkout reserving inventory and creating an order), expose stateless SQL helpers on `pub const Tx`:

```zig
// inventory/persistence.zig
pub const Tx = struct {
    pub fn reserve(
        tx: *data.sqlx.Transaction,
        tenant_id: i64,
        product_id: i64,
        qty: i64,
        now: i64,
    ) !void {
        _ = tx; _ = tenant_id; _ = product_id; _ = qty; _ = now;
    }
};
```

`tx: *data.sqlx.Transaction` is the same type returned by `(*data.Client).beginTx()` and by `data.SqlxBackend.beginTx()` (`SqlxBackend.Tx` is an alias for `sqlx.Transaction`); `tx.queryRow` / `tx.queryRows` additionally take an `allocator`, while `tx.exec` does not. The sibling module re-exports those helpers from `service.zig` (`pub const Tx = persistence.Tx`). The orchestrating service imports that public file and runs all steps on the same `Transaction`:

```zig
// inventory/service.zig
pub const Tx = @import("persistence.zig").Tx;

// order/service.zig
const inventory = @import("../inventory/service.zig");
const cart = @import("../cart/service.zig");
try inventory.Tx.reserve(&tx, cmd.tenant_id, cmd.product_id, cmd.qty, now);
const order_id = try order_persist.Tx.insertOrder(&tx, cmd, now);
try outbox_write.insertPending(&tx, cmd.tenant_id, "order.created", payload, now);
try cart.Tx.clearItems(&tx, cmd.tenant_id, cmd.user_id);
try tx.commit();
```

Rules for `Tx`:
- `Tx` functions execute parameterized SQL and check affected rows; business validation stays in `service.zig`.
- Never import another module's non-`Tx` persistence methods to bypass its service layer.
- Cross-module imports use `service.zig`, `api.zig`, `model.zig`, or `events.zig`. `root.zig` is for `main` and tests.
- A public file may re-export one declaration (`pub const Tx = persistence.Tx`). It must not re-export the private file itself, including through a local alias.

## 4. Service Layer (`service.zig`)

### 4.1 Command and Result Structs

Group workflow parameters into explicit `Cmd` and `Result` structs rather than long positional argument lists:

```zig
pub const CheckoutCmd = struct {
    tenant_id: i64,
    user_id: i64,
};

pub const CheckoutResult = struct {
    order_id: i64,
};

pub fn checkout(self: *Self, cmd: CheckoutCmd) !CheckoutResult {
    var tx = try self.db.beginTx();
    errdefer tx.rollback() catch |err| std.log.err("[order] rollback failed: {}", .{err});

    const now: i64 = zmodu.Time.wallClockSeconds(self.io); // wall clock for persisted timestamps
    const order_id = try order_persist.Tx.insertOrder(&tx, cmd, now);
    try tx.commit();
    return .{ .order_id = order_id };
}
```

`self.io` is the `std.Io` from `std.process.Init.io` or `ctx.io`. Use `Time.wallClockSeconds(io)` for stored timestamps and `Time.monotonicNowSeconds()` / `monotonicNowMilliseconds()` for durations and deadlines. The `errdefer tx.rollback() catch |err| std.log.err(...)` cleanup is intentional: rollback errors must not mask the original failure. For single-callback transactions, `backend.withTx(ctx.sqlContext(), R, fn)` centralizes `beginTx` / `errdefer rollback` / `commit` and request-deadline propagation (§3.1.1).

### 4.2 Zero-Boilerplate CRUD (`data.CrudService`)

For standard CRUD modules without custom workflow orchestration, embed `zmodu.data.CrudService(Entity, Persistence)`:

```zig
pub const OrdersService = struct {
    pub const module_name = "orders";
    pub const nest = .{"orders"};
    pub const impl = zmodu.data.CrudService(model.Orders, persistence.OrdersPersistence);
    crud: impl,

    pub fn init(p: *persistence.OrdersPersistence) @This() {
        return .{ .crud = impl.init(p) };
    }
};
```

Write operations on `CrudService` automatically publish `CrudEvent{ .created, .updated, .deleted }` when an event bus is attached.

## 5. API / BFF Layer (`api.zig`)

- Depend only on `service.zig`, never on `persistence.zig`. `zmodu doctor` fails when a file outside the service/test set (`service.zig`, `service_*.zig`, `persistence.zig`, `module.zig`, `root.zig`, `test.zig`, `tests.zig`, `test_*.zig`, `tests_*.zig`, `*_test.zig`) imports `persistence.zig`.
- Map internal models to response DTOs via `http.Extract.toDto` / `respondDto` to avoid leaking internal columns. `toDto` is **borrowed** (strings share memory with `src`; `src` must outlive the DTO); if the source entity is freed first (e.g. `deinitEntity`), use `http.Extract.dupeDto(allocator, Dto, src)` which returns an `OwnedDto` (`defer owned.deinit()`, serialize `owned.value`) that deep-copies strings and supports `?T → T` optional scalars via zero default.
- BFF modules (`shop_bff`, `admin_bff`) aggregate multiple domain services and own no database tables.

## 6. Module State Hygiene

Allocate module state per `Application` instance via `ctx.state(T)` in `initWith` or pass state pointers through `ComptimeRouter` `State`. If a module uses file-scope synchronization primitives (such as latches in multi-phase harnesses), reset all fields in `deinit()` so subsequent runs in the same process do not inherit stale state.

## Checklist

- [ ] Every domain module has `model.zig`, `persistence.zig`, `service.zig`, `api.zig`, and `module.zig`.
- [ ] Multi-table workflows use `persistence.Tx` helpers inside `service.zig`.
- [ ] All tenant-scoped models declare `pub const sql_tenant_column` and filter by `tenant_id`.
- [ ] Outbox records are inserted inside the same database transaction as the business write.
- [ ] `zmodu doctor` and `zmodu harden` report no blocking findings.
