# CLI & Code Generation (`zmodu`)

`zmodu` includes a built-in CLI tool (`tools/zmodu`) for scaffolding projects from SQL DDL or live databases, generating modules, auditing architecture rules, detecting dead code, and running CI checks.

## 1. Building the CLI

Build and install the CLI from the repository root:

```bash
zig build zmodu
# Binary installed at: ./zig-out/bin/zmodu
```

> Always build via `zig build zmodu` from the repository root so `./zig-out/bin/zmodu` stays in sync with the workspace. Do not run file-generating commands (`module`, `api`, `event`, `health`, `config`) inside the framework repository root without `--dry-run` or a temporary directory.

## 2. Project Scaffolding (`zmodu scaffold`)

### From a SQL Schema File

```bash
./zig-out/bin/zmodu scaffold \
  --sql ./schema.sql \
  --name my_shop_app \
  --out . \
  --tenant-column tenant_id \
  --with-auth \
  --with-resilience \
  --with-events \
  --with-metrics
```

### From a Live Database

```bash
./zig-out/bin/zmodu scaffold \
  --from-db postgresql://user:pass@localhost:5432/mydb \
  --name my_app \
  --out .
```

| Input Source | Generated `.db` in `build.zig` |
|--------------|--------------------------------|
| `zmodu new` / `--sql` | `sqlite` |
| `--from-db postgres://...` | `postgres` |
| `--from-db mysql://...` | `mysql` |

### Generated Module Structure

Each generated module follows the `@initialized` model (annotated with `//! @initialized by zmodu` and meant to be edited directly in place, with no `ext/` inheritance layer):

- `model.zig`: Entity struct, `sql_table_name`, `sql_tenant_column`, and field defaults.
- `persistence.zig`: Parameterized `Repository(T)` queries and custom SQL helpers.
- `service.zig`: Validation hooks, transaction helpers (`self.transact(...)`), and `EventBus` publishing.
- `api.zig`: `ComptimeRouter` `pub const routes` or zero-boilerplate `http.CrudApi`.
- `module.zig`: Module metadata (`info`) and lifecycle (`init` / `deinit`).
- `test.zig`: Single-table modules include an in-memory SQLite round-trip test and an `http.Testkit.dispatch` route test.

Without `--with-auth`, generated CRUD routes are `.auth = .public` so Day-1 apps can start without a JWT catalog. Tables that have the tenant column bind a `{Model}Write` DTO on create/update; the tenant column is not read from JSON. `--with-auth` still emits `system:read` / `system:write`, and owner-scoped handlers stamp `user_id` from the caller unless the caller has `system:admin`.

## 3. Zero-Boilerplate CRUD (`zmodu saas` & `http.CrudApi`)

`zmodu saas <model.json>` writes `saas-schema.sql` and the module sources. The schema is applied by your application, so tell the generator which server it will run on. Duplicate entity or field names, Zig keyword tenant columns, builtin field names (`id` / `created_at` / `updated_at` / the tenant column), and leading-zero or overflow integer defaults fail with `InvalidModel`. `date` fields emit `INTEGER` / `i64`. Reserved SQL identifiers such as `order` and `on` are quoted (`"..."` on SQLite/Postgres, backticks on MySQL). Postgres / MySQL integer tenant and timestamp columns emit `BIGINT`. Optional business fields emit `NOT NULL` because the generated model is non-optional. If an entity has an integer `user_id` that is not the tenant column, generated CRUD is owner-scoped for callers without `system:admin`. Generated `listByUser` takes `?zmodu.data.SortSpec`.

```bash
zmodu saas model.json --dialect postgres   # sqlite (default) | postgres | mysql
```

Without `--dialect` the emitted DDL is SQLite's (`id INTEGER PRIMARY KEY AUTOINCREMENT`); `postgres` emits `BIGSERIAL PRIMARY KEY` + `BIGINT`, `mysql` emits `BIGINT AUTO_INCREMENT PRIMARY KEY`. The same flag semantics apply to embedded framework tables — see the per-store `migrate()` / `ensureTable()` calls in [API](../reference/API.md).

Modules generated with `zmodu saas` use `zmodu.http.CrudApi(Entity, Service, opts)` to register five standard endpoints in a single declaration:

```zig
const zmodu = @import("zmodu");
const model = @import("model.zig");
const service = @import("service.zig");

pub const OrdersApi = zmodu.http.CrudApi(model.Orders, service.OrdersService, .{});
```

| Method | Path | Permission | Behavior |
|--------|------|------------|----------|
| `GET` | `{nest}` | `<module>:read` | Paginated list (`PageParams`, real `COUNT(*)`) |
| `POST` | `{nest}` | `<module>:write` | Create entity (`bindJson` + `tenant_id` injection) |
| `GET` | `{nest}/{id}` | `<module>:read` | Get by ID (404 when missing or cross-tenant) |
| `PUT` | `{nest}/{id}` | `<module>:write` | Update entity |
| `DELETE` | `{nest}/{id}` | `<module>:write` | Delete entity |

`CrudOpts` options:
- `.public = true`: Marks routes `.auth = .public` and clears permission requirements.
- `.permission = "crm.order"`: Overrides the permission prefix.
- `.envelope = .plain | .ruoyi`: Selects the response JSON envelope.
- `.dto = MyDto`: Filters response fields through a whitelist DTO struct.
- `.bulk = true`: Adds `POST {nest}/bulk` for batch creation.
- `.sortable = &.{ "created_at", "price" }`: Enables whitelisted `sort` and `order` query parameters.

## 4. Incremental Module & Migration Commands

### Add or Scaffold a Module

```bash
# Generate full 5-layer module skeleton in src/modules/order/
./zig-out/bin/zmodu module order --full

# Add a table module from SQL DDL
./zig-out/bin/zmodu add --sql ./schema.sql
```

### Generate Schema Diff Migrations

```bash
./zig-out/bin/zmodu diff old.sql new.sql --migration add-audit-log --dir src/migrations
# Outputs: src/migrations/V{YYYYMMDDHHMMSS}__add-audit-log.sql
```

## 5. Quality & Architecture Gates

### `zmodu ci` — One-Command Project Gate

By default `zmodu ci` runs `zig build` → `zig fmt --check` → `zig build test` → `verify` → `audit` → `deadcode` → `doctor` → `harden` (8 steps):

```bash
./zig-out/bin/zmodu ci [dir]
./zig-out/bin/zmodu ci --ai [dir]   # also run `zmodu ai audit` (blocking findings fail)
./zig-out/bin/zmodu ci --skip-tests  # explicitly skip tests (report marks tests: skipped, never pass)
./zig-out/bin/zmodu ci --json         # compact per-step pass/status/summary JSON
```

### `zmodu harden` — Performance & Security Best-Practice Scan

Static scan of application `src/`. Blocking findings exit 1. Advisory findings print and do not fail. When the project starts no HTTP server, production-wiring rules are `n/a`. Comments do not count as auth, profile, or upload-guard wiring. A finding belongs to the statement that contains it, including a call split across lines.

```bash
./zig-out/bin/zmodu harden [dir]
./zig-out/bin/zmodu harden --json
```

| Rule | Severity | Fails when |
|------|----------|------------|
| `auth-missing` | blocking | A route needs JWT (declared, or the default unless `default_auth = .public`) and no catalog auth install is found |
| `upload-unguarded` | blocking | Multipart is parsed without `UploadGuard` or `extractMultipartGuarded` |
| `profile-after-route` | blocking | `productionProfile` runs after `addRoute`, `mount`, `mountAll`, or `scope(...).get` |
| `timeout-disabled` | blocking | header, body, request, write, or WebSocket timeout is set to `0`, including `@as(u32, 0)` |
| `weak-entropy` | blocking | Token, salt, or challenge material comes from `std.Io.random` or a seeded non-CSPRNG |
| `tenant-from-query` | blocking | Tenant keys (`tenant_id`, `org_id`, `app_id`, `workspace_id`, `company_id`, `shop_id`) or `user_id` are read from query or form helpers, including aliases, constants, nested keys, and default `tenantResolver` |
| `tenant-from-body` | blocking | The same keys are bound from JSON or multipart body, including a parsed `ctx.body` object. `--with-auth` handlers that call `requireCaller` and stamp `.user_id` from the caller may bind a DTO that only carries `user_id` |
| `tenant-from-path` | blocking | The same keys are read from the route path and the same file does not also read the verified tenant or user |
| `x402-allow-all` | blocking | `verifyPaymentAllowAll` is present |
| `production-profile` / `preflight` / `allocator` / `panic-hook` / `conn-cap` | advisory | The composition root is missing that production wiring |
| `access-log-enabled` | advisory | `access_log = true` is set; the ring costs a lock + per-request copies unless the app reads `getEntries()`/`toJson()` |
| `liveness-middleware` | advisory | `liveness_bypass_middleware = false`; liveness probes run the full middleware chain |
| `hot-path-log` | advisory | `std.log.*` with request fields (`ctx.`) in the request path; prefer `ctx.logScope` / `loggingWith(.{ .sample_rate, .level })` |
| `borrow-health-check` | advisory | `ZENT_POOL_HEALTH_CHECK_ON_BORROW` enabled without a health-check interval; a health query runs on every checkout unless `ZENT_POOL_HEALTH_CHECK_INTERVAL_MS` (zent ≥1.1) skips recent checks |

`tenantResolver(.{ .query_keys = &.{} })` is not a query-tenant finding. A tenant id read from a request header is not blocking. Ignore a single finding with `// harden: ignore <rule>` or `// audit: ignore <rule>` (or `// audit: ignore b22` / `b24` for the matching categories). `tenant-from-query` and `tenant-from-body` inside a function guarded by `requireSuperAdmin` / `requirePlatformAdmin` / `requireOnboardingAccess` (or `isSuperAdmin` + `return`) are downgraded to non-blocking advisories, and `.zmodu/rules.json` can override per-category severity via `"rules": { "tenant-from-body": { "severity": "warn" } }` or `"harden": { ... }` (`enabled: false` skips a category; the top-level `harden` object wins over `rules`).

### `zmodu doctor` — Module Graph & Import Entanglement Check

Scans module declarations and source imports without compiling the project. Fails (exit 1) on circular, missing, self, or duplicate dependencies, a dependency on an `is_internal` module, a name outside a non-empty `allowed_dependencies` list, and when a module imports or `@embedFile`s another module's private files. Default public files are `service.zig`, `api.zig`, `model.zig`, and `events.zig`; `Module.public` extends them by default (`Module.public_mode = .replace` switches to replacement), and public lists are checked for missing/duplicate entries. `root.zig` is for `main` and tests. `--allow from->to` acknowledges a missing dependency declaration and still rejects a private file. Modules that declare `domains` are also checked for subdomain `allowed` edges and interface declarations; acknowledge one missing edge with `--allow-domain mod/a->mod/b`. `zmodu doctor --composition-root <glob>` and `zmodu verify --composition-root <glob>` (repeatable) replace the default composition-root globs (`src/*.zig`, `src/tests/**`, `src/bootstrap/**`, `src/wiring/**`, `src/composition/**`). `--baseline <file>` ratchets legacy findings, `--update-baseline` writes the current findings to the baseline (default `.zmodu/modulith-baseline.txt`), and `--fail-on-stale` makes stale baseline keys fail. `--json` reports boundary results in `boundaries`.

```bash
./zig-out/bin/zmodu doctor [dir]
./zig-out/bin/zmodu doctor --json
./zig-out/bin/zmodu doctor --allow-domain shop/trade.order->shop/catalog
./zig-out/bin/zmodu doctor --baseline .zmodu/modulith-baseline.txt
./zig-out/bin/zmodu doctor --update-baseline
./zig-out/bin/zmodu verify --baseline .zmodu/modulith-baseline.txt --fail-on-stale
./zig-out/bin/zmodu graph --out docs/modules.md
```

### `zmodu audit` — Best-Practice Linter

Checks architecture rules and business layer rules (raw SQL in handlers, non-parameterized SQL, `@ptrCast(ctx.user_data)`, banned legacy imports, removed Zig 0.17 APIs, bare `catch {}`, unscoped tenant queries):

```bash
./zig-out/bin/zmodu audit [dir]
./zig-out/bin/zmodu audit -g business -j
./zig-out/bin/zmodu audit --update   # Write baseline (with content hash) to .zmodu/audit-baseline.json
./zig-out/bin/zmodu audit --new-only # Only print findings NOT in the baseline
./zig-out/bin/zmodu audit --files src/modules/shop/service.zig,src/modules/order --new-only
```

Baseline matching pairs on `(rule, file, line)` first and then on `(rule, file, hash)` (line text + nearest enclosing `fn` signature), so adding a comment above a function does not turn suppressed findings into "new" ones. Old baselines without `hash` still match by exact line. Review new items before running `--update`; with `--files`, `--update` only replaces baseline entries for the selected paths and preserves other files' entries.

Configure per-project overrides in `.zmodu/rules.json`:

```json
{
  "max_deps": 8,
  "disabled": ["b9"],
  "rules": {
    "b3": { "allow_format_literals": true },
    "b22": { "severity": "warn" },
    "b27": { "enabled": true }
  }
}
```

`rules.<name>.enabled: false` is equivalent to listing the rule in `disabled`. `severity: "warn"` keeps printing the finding (JSON `"severity": "warning"`) without entering the baseline or failing `audit` / `ci`. For b3, `allow_format_literals` (default `true`) exempts fixed literal format arguments of `to_char` / `to_timestamp` / `to_date` / `string_agg` (2nd arg), `date_trunc` / `to_regclass` (1st arg) and `extract(part from ...)`; interpolated (`{s}`) or concatenated (`++`) SQL is never exempted.

`zmodu ci` output bounding: compile failure writes the full compiler output to `.zmodu/ci-build.log` and prints at most the first 5 `error:` blocks (≤40 lines); test failure writes `.zmodu/ci-test.log` and prints bounded failure lines; audit/doctor/harden failures print at most 20 items. Projects without a `test` step record test as skipped (`no test step`), not failed.

### `zmodu context --module` — Single-Module Public Contract Summary

```bash
./zig-out/bin/zmodu context [dir] --module user              # JSON public contract
./zig-out/bin/zmodu context [dir] --module user --format compact
```

Returns `name`, `stack`, `public_files` (the module's public import surface, excluding private files such as `persistence.zig`/`module.zig`), `dependencies`, `public_functions` (`file`, `line`, `signature`, optional `container` for struct methods), `public_types`, and `routes` (`method`, `path`, `handler`, `auth`, `permission`). Only public declarations are extracted — private functions and SQL implementation bodies never appear. MCP tool `zmodu_context` accepts optional `module` for the same summary.

### `zmodu check-sql` — Offline SQL Placeholder Checker

```bash
./zig-out/bin/zmodu check-sql [dir] [--json]
./zig-out/bin/zmodu check-sql . --db postgresql://... --prepare   # optional online PREPARE (via psql, rolled back)
```

Scans `src/**/*.zig` SQL string literals passed to `.queryRow*` / `.queryRows*` / `.exec*` / `.execute*` (including `\\` multiline strings) and checks `?` count and `$N` max/sequence against `&.{...}` bound-argument count. Mismatches are errors (exit 1); variable `args` parameters, `{...}` interpolation and mixed styles are advisory (never fail). Line exemptions: `// audit: ignore`, `// check-sql: ignore` (`// audit: ignore check-sql` also matches); SQL `\\` lines accept `-- audit: ignore`. `--json` returns `{"checked", "errors", "advisory"}`. `--db` + `--prepare` only PREPAREs static SQL inside `BEGIN ... ROLLBACK` via external `psql` (no libpq linked into the CLI).

### `zmodu explain-rule`

```bash
./zig-out/bin/zmodu explain-rule b3       # fix_hint, exact condition, good/bad examples, ignore syntax
./zig-out/bin/zmodu explain-rule --list   # JSON array of all rule ids
```

### `zmodu check` — Compact Aggregated Gate Report

`zmodu check [dir] [--json] [--build] [--harden]` runs `audit` (baseline-new blocking items only, capped at 20) plus `doctor` in-process and prints one compact JSON object `{"pass":true|false,"gates":[...]}`, exiting 1 when `pass` is false. `--build` also runs `zig build` (opt-in, timeout 180s) and `--harden` also includes blocking harden findings. Additional project check commands listed in `<dir>/.zmodu/rules.json` `"checks": ["..."]` are run via `/bin/sh -c` in the project directory (60s timeout, output capped at 2 KB each).

MCP (`zmodu mcp`) exposes the same loop to MCP-only agents: `zmodu_context` (`project_dir`), `zmodu_explain_rule` (`rule_id`), and `zmodu_check` (`project_dir`, `include_build`, `harden`), alongside the existing 9 tools. Paths follow the shared MCP `validateSafePath` rule (relative safe paths inside the workspace).

### `zmodu deadcode` — Reachability Analyzer

Finds unused top-level functions, constants, struct fields, enum variants, and unimported modules:

```bash
./zig-out/bin/zmodu deadcode          # Library mode
./zig-out/bin/zmodu deadcode -b       # Binary mode (main as root)
./zig-out/bin/zmodu deadcode -j       # JSON output
```

### `zmodu runtime` — Static Runtime Wiring Report

Reports all `spawn` sites, mailbox capacities, worker pool settings (`max_pooled_workers`, `.mode = .pooled`), `HotBus` instances, timers, and delivery recorders with `file:line` locations:

```bash
./zig-out/bin/zmodu runtime examples/alpha-engine
./zig-out/bin/zmodu runtime --json
```

## 6. Coding-agent skills

`zmodu new` and `zmodu scaffold` write coding skills only to `.agents/skills/` (single canonical directory, recognized across agents; no `.claude` or `.cursor` mirror copies are written). The master skill is `zmodu`. Generated `AGENTS.md` is the authority when a skill disagrees. Framework contributors use `.agents/skills/zmodu/SKILL.md` in this repository.

The `zmodu ai export-skills` command below exports **product** runtime skills (`db.query`, `entity.create`, …), not the coding-agent skill.

## 7. AI Skill Export & Marketplace

```bash
# Export built-in AI skills catalog and OpenAPI 3.0 specification
./zig-out/bin/zmodu ai export-skills --out skills.json
./zig-out/bin/zmodu ai openapi --in skills.json --out openapi.json
# FDE static scan: unbounded agents, private IPs; empty allowlists warn
./zig-out/bin/zmodu ai audit
# zent v1.3.0 generators (CLI lives in a zent git checkout, not the published package)
./zig-out/bin/zmodu zent gen-schema --sql schema.sql -o src/schema.zig
./zig-out/bin/zmodu zent check-sql --help

# Browse and install curated examples/plugins
./zig-out/bin/zmodu market list
./zig-out/bin/zmodu market search saas
./zig-out/bin/zmodu market install example/basic --dir ./vendor --verify
```
