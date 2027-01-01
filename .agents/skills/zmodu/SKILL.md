---
name: zmodu
description: Encodes current zmodu coding rules for ComptimeRouter routes, Path A JWT, module layers, tenant isolation, Zig 0.17.1, and doctor/harden delivery gates. Use when writing, reviewing, scaffolding, or fixing zmodu or ZigModu application or framework code, including modules, HTTP APIs, auth, SQL, and CI checks.
---

# zmodu 编码

权威入口是 [`AGENTS.md`](../../../AGENTS.md)。本文与 AGENTS.md 冲突时以 AGENTS.md 为准。
`docs/ai/AI_SKILLS.md` 是产品运行时技能目录，不是编码指南。

写代码前按任务读 AGENTS.md 的文档地图。本仓库锁定 Zig **0.17.1**。

## 必做

- 路由表：`pub const routes` + `Router(State).mountAll`。路径无前导 `/`。最多 8 个 `{param}`。
- 鉴权 Path A：`jwtAuthFromCatalogWithPermissions` + `permissionGateWith(.rbac)`。handler 只读 attrs（`user_id` / `tenant_id` / `permissions`）。
- `user_data` 只放 ComptimeRouter `*State`。取状态用 `ctx.state(T)`。
- 响应：`ctx.json` / `ctx.jsonStruct` / `http.respondErr` / extractors。
- 模块五文件：`model` / `persistence` / `service` / `api` / `module`。业务在 `service.zig`，SQL 只在 `persistence.zig`。
- 跨模块只 import 对方公开面：`service.zig` / `api.zig` / `model.zig` / `events.zig`，并写入 `dependencies`。跨模块事务走对方 `service.zig` 再导出的 `Tx`。
- 租户：JWT `aud` → attr。模型声明 `sql_tenant_column`。合法跨租户用 `*Unscoped`。
- 熵：`std.Io.randomSecure(io, buf)`。
- 生产接线在 `mountAll` / `addRoute` / `scope.get` **之前**：`http.productionProfile` 或同等中间件。
- 上传：`http.extractMultipart` + `http.UploadGuard.checkForm`（或 `extractMultipartGuarded`）。限额与 `max_body_size` 用同一个数。
- 模块状态：`initWith(ctx)` + `ctx.state(T)`。builder 先 `var b = zmodu.builder(...)` 再链式。
- sqlx 只链实际驱动：应用用 `-Ddb=`；框架自测保持默认 `all`。
- 交付前跑 `zmodu doctor` 与 `zmodu harden`（阻断项 exit 1）。应用门禁是 `zmodu ci`（默认含 `zig build test` 共 8 步；确需跳过才显式 `--skip-tests`，编译/测试日志在 `.zmodu/ci-build.log` / `ci-test.log`）。

## 禁止

- `registerRoutes`、`resolve(ctx)`、`group.get("/path")`、`server.group`、`@ptrCast(@alignCast(ctx.user_data))`。
- handler 再验 Bearer；把 AuthInfo 写入 `user_data`。
- `sendSuccess` / `sendFail`；把用户输入拼进 SQL。
- 从 query / form / body / path 取 `tenant_id` 或 `user_id` 当身份（path 仅在同一文件用已验证身份核对时例外）。
- `scanModules` / `startAll`（已不是应用入口）。
- 跨模块 `@import` 对方 `persistence.zig` 或 `root.zig`。`root.zig` 只给 `main` 和测试。
- `std.crypto.random`、`std.Io.random`、播种非加密 PRNG 取令牌/盐/challenge。
- `x402` 默认放行；`verifyPaymentAllowAll` 只属于开发配置。
- 在框架仓库根跑会写文件的 `zmodu module|api|event|health|config`（用 `--dry-run` 或临时目录）。
- `zig build zmodu -- --test-filter` 以及第二次热缓存 `zig build test` 当作“测过了”。聚焦测试用 `bash scripts/test-fast.sh --filter`；要确实执行用 `--force-run`。

## SQL / data-layer decision card (sqlx vs zent)

- **zmodu + built-in sqlx** (default scaffold, `data.SqlxBackend` / `*data.Client`):
  - Static single-table CRUD → `data.Repository(T)` / `CrudService` / scaffold templates; model declares `sql_tenant_column`; use `*ForTenant` or explicit `*Unscoped`.
  - Dynamic conditions → `data.scopedQuery(T, exec, tenant_id)` (comptime column checks, mandatory tenant predicate, bound args); `first/all/count/update/delete` own cleanup. `update`/`delete` refuse tenant-wide writes unless `.unsafeTenantWide()`.
  - Multi-step write → `backend.withTx(ctx.sqlContext(), R, fn(*sqlx.Transaction) !R)`; inside pass `tx` to `scopedQuery`, never call outer `db.exec`.
  - Unavoidable raw SQL → `*data.Client` + `?` bound args + `queryRowOptional` / `queryRowPartialOptional` (`NotFound → null`); `// audit: ignore b3 <reason>` only for non-injectable constants.
  - Stored timestamps → `zmodu.Time.wallClockSeconds(io)`; durations/deadlines use monotonic clock.
- 审计规则：b27 = sqlx `beginTx` 缺 `errdefer rollback`（含分片文件）；b28 = zent `beginTx`（提示 `defer tx.deinit()` + `errdefer`，互不豁免）；b29 = `dupe(u8, ...) catch ""` / `catch .{}` 吞 OOM。
- Audit 工程化：baseline 带内容 `hash`（行号平移不误判新增，先 review 再 `-u`）；增量用 `--new-only` / `--files a,b`（局部 `-u` 保留其它文件 baseline）；`.zmodu/rules.json` 的 `rules` 支持 `enabled` / `severity: "warn"`（非阻断）与 `b3.allow_format_literals`（默认放行 PG 格式函数固定格式串）；b27/b28 认多行同作用域 `errdefer { ... rollback ... }`。b32 拦带租户列的表按 ID 读写漏 `tenant_id` 条件（可豁免 `// tenant: global`），b33 提示硬编码租户 1 兜底（warning）；b22 与 harden `tenant-from-*` 认超管守卫降为 warning。手写 SQL 上线前跑 `zmodu check-sql`，不懂规则跑 `zmodu explain-rule <id>`，改完跑 `zmodu check`（或 MCP `zmodu_check`）一次拿新增问题。
- **zmodu + zent ≥1.3.0** (`zmodu_zent` adapter, `.db = "none"` on zmodu; upstream `AI_SQL_CONTRACT.md（zent 上游）` / `SQL_COOKBOOK.md（zent 上游）`):
  - Never mix zent transactions with `data.sqlx` transactions; one data layer per app.
  - Preflight (small first): `zig build export-schema -- --search <kw>` then `zig build export-schema -- --table <name>` for physical `column_name` and `zig_type`; copy golden patterns from `examples/sql_patterns/main.zig` instead of inventing API spellings.
  - Declarative queries → `zent.codegen.QueryOptions` + `QueryBuilder.apply(opts)`; writes → `setFields` (`null` writes SQL NULL); single-row writes → `SaveOne()` / `ExecOne()` (`!void`). Entity → plain DTO → `zent.dto.dupeRow` + `freeRowStrings`. `.Sensitive()` does not mask JSON — return `client.<entity>.toMaskedJson` or a non-sensitive DTO.
  - Request scope → `pool.leaseCtx(&ctx)` + `withStats(&stats)` + `paged()`; tenant scope → `withPrivacyFromCtx` / `zent.scope`; pool via `zmodu_zent.optionsFromZentPool` (`ZENT_POOL_*`).
  - Raw SQL → one `?` template — prefer `zent.scope.renderScoped(scope, alloc, template, head_args, has_where)` (rebases PG `$n` past `head_args`, preventing `$1` collision) or `renderArgs` for bare Zig/`?T` tuples; manual `render` + `withClause` requires `.arg_index = head_args.len + 1`. Never string-interpolate tenant ids. Decimal uses `zent.decimal` (never `f64`); retry deadlocks with `retryTx` (reentrant body) and map HTTP via `classify`.
  - Verify → `check_sql --preview --param N`, `$ZENT_HOME/scripts/check-ai-sql.sh` (`limit-without-order` default on; `// pagination: deterministic <reason>` exemption), `zent.sql_testing.withSqliteMemory`; ownership four-way (`deinitRows`/`deinitRow`, `AllOwned.deinit`, `PagedResult.deinit`, `*In(arena)` only `arena.deinit`).

## 分层示例

```zig
pub const routes = [_]http.RouteSpec(State){
    .{ .method = .GET, .path = "{id}", .handler = getOne, .meta = .{ .auth = .jwt } },
};

fn getOne(ctx: *http.Context, self: *State) !void {
    const id = try ctx.paramInt(i64, "id");
    const tenant = ctx.getAttr("tenant_id") orelse return http.respondErr(ctx, error.Unauthorized);
    _ = self;
    _ = id;
    _ = tenant;
    try ctx.jsonStruct(200, .{ .ok = true });
}
```

## 接下来读

- 细则与命令：[reference.md](reference.md)
- 路由与鉴权：`docs/reference/ROUTE_TABLE.md`
- 分层：`docs/guide/MODULE_LAYERS.md`
- 模块边界：`docs/guide/MODULITH.md`
- 生产接线：`docs/guide/BEST_PRACTICES.md`
