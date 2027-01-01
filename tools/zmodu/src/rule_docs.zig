//! Rule documentation and fix hints for `zmodu audit` rules (`a0`..`a7`, `b1`..`b35`).
//! Pure `std` module so it can be unit-tested and reused standalone.

const std = @import("std");

pub const RuleDoc = struct {
    id: []const u8,
    summary: []const u8,
    exact_condition: []const u8,
    bad_example: []const u8,
    good_example: []const u8,
    ignore_syntax: []const u8,
    fix_hint: []const u8,
};

const rule_docs = [_]RuleDoc{
    .{
        .id = "a0",
        .summary = "Module directory must declare `pub const info` (Module metadata)",
        .exact_condition = "A `module.zig` found under `src/modules/**` or `src/apps/**` has no parseable `pub const info` declaration (collected `info_line == 0`). Reported at line 1 of that file.",
        .bad_example = "// src/modules/shop/module.zig\npub fn init() !void {}\npub fn deinit() void {}\n",
        .good_example = "const zmodu = @import(\"zmodu\");\npub const info = zmodu.api.Module{\n    .name = \"shop\",\n    .description = \"Shop orders\",\n    .dependencies = &.{},\n};\npub fn init() !void {}\npub fn deinit() void {}\n",
        .ignore_syntax = "Module-level finding at line 1: line-level `// audit: ignore a0` is not checked by architecture lint; use `.zmodu/rules.json` `{\"disabled\":[\"a0\"]}` (or fix the file).",
        .fix_hint = "Add `pub const info = zmodu.api.Module{ .name = \"<module_name>\", .description = \"<purpose>\", .dependencies = &.{...} };` to `module.zig` alongside `init` and `deinit`.",
    },
    .{
        .id = "a1",
        .summary = "Module must not depend on itself",
        .exact_condition = "`info.dependencies` contains an entry string `d` for which `std.mem.eql(u8, d, m.name)` is true (byte-exact equality with this module's own `info.name`). Reported on `module.zig` `info_line`.",
        .bad_example = "pub const info = .{ .name = \"order\", .description = \"Orders\", .dependencies = &.{\"user\", \"order\"} };",
        .good_example = "pub const info = .{ .name = \"order\", .description = \"Orders\", .dependencies = &.{\"user\"} };",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore <id>` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore <id>` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"<id>\"]}`.",
        .fix_hint = "Remove this module's own `info.name` from its `dependencies` array in `module.zig`. If two parts of one module need each other, merge them or put shared row types in `model.zig`.",
    },
    .{
        .id = "a2",
        .summary = "Module dependency graph must be acyclic (no circular dependencies)",
        .exact_condition = "Three-color DFS over `info.dependencies` edges (matching dependency names to collected `info.name` under `src/modules` and `src/apps`) hits a back-edge to an in-progress (gray) node; every module on the DFS stack from that node is reported on its `module.zig` `info_line`.",
        .bad_example = "module 'a' dependencies = &.{\"b\"}; module 'b' dependencies = &.{\"a\"};",
        .good_example = "module 'b' dependencies = &.{}; module 'a' dependencies = &.{\"b\"}; (or both depend on a lower-level 'shared' module)",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore <id>` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore <id>` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"<id>\"]}`.",
        .fix_hint = "Break the cycle in `dependencies`: extract shared contracts/row types into a lower-level module (e.g. `shared`) that both depend on, or invert upward calls via `app.eventBus` domain events or interfaces injected with `Builder.withService`.",
    },
    .{
        .id = "a3",
        .summary = "Module `info.description` must be non-empty",
        .exact_condition = "`std.mem.trim(u8, m.description, \" \\t\").len == 0` — `.description` is omitted, empty string, or only spaces/tabs. Reported on `module.zig` `info_line`.",
        .bad_example = "pub const info = .{ .name = \"order\", .description = \"\", .dependencies = &.{} };",
        .good_example = "pub const info = .{ .name = \"order\", .description = \"Order lifecycle and fulfillment\", .dependencies = &.{} };",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore <id>` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore <id>` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"<id>\"]}`.",
        .fix_hint = "Set `.description = \"<concise module responsibility>\"` to non-whitespace text in `module.zig`.",
    },
    .{
        .id = "a4",
        .summary = "Module `info.name` must be a flat identifier (no `/` path separators)",
        .exact_condition = "`isValidModuleName` requires: non-empty string; first byte ASCII lowercase (`a`-`z`); every byte ASCII alphanumeric (code allows A-Z too after pos 0; lowercase is canonical) or `-` or `_`. Any `/` (like `crm/admin`), `.` (like `crm.admin`), space, or leading digit/uppercase fails.",
        .bad_example = "pub const info = .{ .name = \"crm/admin\", .description = \"CRM admin\", .dependencies = &.{} };",
        .good_example = "pub const info = .{ .name = \"crm-admin\", .description = \"CRM admin\", .dependencies = &.{} };",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore <id>` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore <id>` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"<id>\"]}`.",
        .fix_hint = "Rename `info.name` to a flat token with letters/digits/`-`/`_` starting with a lowercase letter and NO `/` — `crm/admin` must become `crm-admin` (`/` is treated as an invalid path separator in a module name). For hierarchy put files in subdirectories (`src/modules/crm/admin/module.zig`) and still use a flat `info.name` like `\"crm-admin\"`.",
    },
    .{
        .id = "a5",
        .summary = "Module declares too many dependencies (`max_deps`)",
        .exact_condition = "`m.deps.len > max_deps`, where `max_deps` defaults to 5 and is overridden by `.zmodu/rules.json` `\"max_deps\"` or explicit CLI `--max-deps`. Reported on `module.zig` `info_line`.",
        .bad_example = "// with max_deps = 5: dependencies = &.{ \"a\", \"b\", \"c\", \"d\", \"e\", \"f\" }; // 6 > 5",
        .good_example = "// Dependencies kept to cohesive set <= max_deps (or max_deps raised intentionally in rules.json).",
        .ignore_syntax = "`.zmodu/rules.json` `{\"max_deps\":8}` raises the limit; `{\"disabled\":[\"a5\"]}` disables. Line comments are not checked.",
        .fix_hint = "Reduce fan-out: merge tightly-coupled modules, or introduce a facade/orchestrator module so consumers depend on one facade rather than N submodules; or set `\"max_deps\"` in `.zmodu/rules.json` if the fan-out is intentional.",
    },
    .{
        .id = "a6",
        .summary = "Every declared dependency must name an existing module",
        .exact_condition = "For each `d` in `info.dependencies`, no module collected from `src/modules` or `src/apps` (including nested module dirs with their own `module.zig`) has `info.name` equal to `d`.",
        .bad_example = "dependencies = &.{\"usr\"}; // actual module has info.name = \"user\"",
        .good_example = "dependencies = &.{\"user\"}; // matches `pub const info = .{ .name = \"user\", ... }`",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore <id>` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore <id>` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"<id>\"]}`.",
        .fix_hint = "Change the dependency string in `module.zig` to the target module's `info.name` (not a path like `src/modules/user`). If the module is outside `src/modules`/`src/apps`, move it under one of those roots or remove the dependency entry.",
    },
    .{
        .id = "a7",
        .summary = "Base modules must not depend on business modules",
        .exact_condition = "Only evaluated when `base_modules` is non-empty (CLI `--base-modules a,b,...`): a module whose `info.name` is in `base_modules` declares a dependency `d` not in `base_modules`. Reported on `module.zig` `info_line`.",
        .bad_example = "--base-modules auth,common with module 'auth' declaring dependencies = &.{\"shop\"};",
        .good_example = "Business module 'shop' has dependencies = &.{\"auth\", \"common\"}; base module 'auth' has dependencies = &.{\"common\"};",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore <id>` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore <id>` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"<id>\"]}`.",
        .fix_hint = "Invert the edge: remove the business module from the base module's `dependencies` and have the business module depend on the base module. For upward notifications use `app.eventBus` events or interface lookup (`ctx.service`) implemented on the business side.",
    },
    .{
        .id = "b1",
        .summary = "`api.zig` handlers must not execute SQL directly",
        .exact_condition = "In a file named `api.zig` (in any module directory), a non-comment code line with string literals stripped contains `.exec(`, `queryCursor`, `queryRows`, or `queryRow(`.",
        .bad_example = "fn list(ctx: *http.Context, _: *State) !void {\n    _ = try state.db.queryRows(Row, \"SELECT * FROM orders\", &.{});\n}",
        .good_example = "const rows = try state.service.listOrders(tenant_id);\ntry ctx.jsonStruct(200, OrderListDto{ .items = rows });",
        .ignore_syntax = "Line-level exemption: append `// audit: ignore b1` on the exact reported line. Above-line comments are NOT checked. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b1\"]}` or `\"rules\":{\"b1\":{\"enabled\":false}}\"`.",
        .fix_hint = "Move SQL execution out of `api.zig` into `persistence.zig` (via `data.Repository` or `data.scopedQuery`) and call it through `service.zig`. Handlers should only extract params, call service methods on `self` (in `RouteSpec` handlers with `self: *State`), and serialize DTOs with `ctx.jsonStruct`.",
    },
    .{
        .id = "b2",
        .summary = "`model.zig` must not contain SQL execution or database calls",
        .exact_condition = "In a file named `model.zig`, a non-comment code line with string literals stripped contains `.exec(`, `queryCursor`, `queryRows`, or `queryRow(`.",
        .bad_example = "// model.zig\npub fn activeUsers(db: *Client) !Rows { return db.queryRows(User, \"SELECT ...\", &.{}); }",
        .good_example = "pub const User = struct { id: i64, tenant_id: i64, name: [64]u8 };\npub const sql_tenant_column: ?[]const u8 = \"tenant_id\";",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b2` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b2` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b2\"]}`.",
        .fix_hint = "Move all DB/query functions out of `model.zig` into `persistence.zig` (using `data.Repository(T)` or parameterized `?` SQL). Keep `model.zig` limited to structs, enums, constants and `pub const sql_tenant_column` metadata.",
    },
    .{
        .id = "b3",
        .summary = "SQL in persistence/service must bind values with `?`, not string literals",
        .exact_condition = "In `persistence.zig` or `service.zig` (by basename): on a normal code line OR a `\\\\` multiline string line, `looksLikeSql` (identifier-bounded case-insensitive keyword SELECT/INSERT/UPDATE/DELETE/CREATE/ALTER/WITH/PRAGMA/TRUNCATE) AND `hasNonEmptyStringLiteral` (a single-quoted `'...'` literal not equal to `''`) AND NOT `onlySafeSqlLiterals`. Exempt by `onlySafeSqlLiterals`: every literal is RHS of `=` comparison (not `+=`, not followed by `+` or `'`) AND line has none of `{s}`, `{d}`, `{any}`, `{f}`, `++`; OR if `rules.b3.allow_format_literals` is true, non-comparison literals sit alone in `to_char`/`to_timestamp`/`to_date`/`string_agg` arg 1, `date_trunc`/`to_regclass` arg 0, or `extract(<lit> from ...)` arg 0.",
        .bad_example = "const sql = try a.print(\"SELECT * FROM users WHERE name = '{s}'\", .{name}); // or \"... LIMIT \" ++ n_str",
        .good_example = "// sqlx:\n_ = try db.exec(\"UPDATE users SET name = ? WHERE id = ?\", &.{ .{ .string = name }, .{ .int = id } });\n// zent >=1.3.0: QueryOptions + QueryBuilder.apply / setFields",
        .ignore_syntax = "Put `// audit: ignore b3 <reason>` ON THE EXACT reported line (only for non-injectable constants — above-line comments do NOT work). For a `\\\\` multiline SQL line use `-- audit: ignore b3 <reason>` at the end of that line (Zig `//` inside `\\\\` is SQL text). Optional `.zmodu/rules.json` `{\"rules\":{\"b3\":{\"allow_format_literals\":true}}}` allows fixed PG format-function literal args; `{\"disabled\":[\"b3\"]}` disables.",
        .fix_hint = "sqlx: bind with ? via data.scopedQuery(T, exec, tenant_id).whereEq(...) or queryRowPartialOptional; zent >=1.3.0: QueryOptions + QueryBuilder.apply / setFields; raw SQL prefer zent.scope.renderScoped (auto $n rebase) or renderArgs, manual render+withClause needs arg_index=head_args.len+1; run check_sql --preview; // audit: ignore b3 <reason> only for non-injectable constants",
    },
    .{
        .id = "b4",
        .summary = "Do not manually `@ptrCast` `ctx.user_data`",
        .exact_condition = "A code line (comments and string literals stripped) contains both `@ptrCast` and `user_data`.",
        .bad_example = "const state: *AppState = @ptrCast(@alignCast(ctx.user_data orelse unreachable));",
        .good_example = "const state = try ctx.state(AppState); // ComptimeRouter route state\nconst uid = ctx.userId(); // or try ctx.requireUserId() / ctx.tenantId()",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b4` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b4` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b4\"]}`.",
        .fix_hint = "Replace `@ptrCast(ctx.user_data)` with `ctx.state(T)` (returns `error.NoRouteState` instead of UB on missing state) or the typed `self: *State` parameter of a `RouteSpec` handler. Read identity via attrs (`ctx.userId()`, `ctx.tenantId()`, `ctx.getAttr(\"permissions\")`), never via `user_data` (which belongs to ComptimeRouter `*State` only).",
    },
    .{
        .id = "b5",
        .summary = "Do not use legacy `sendSuccess` / `sendFail` response helpers",
        .exact_condition = "A code line (comments and string literals stripped) contains substring `sendSuccess` or `sendFail`.",
        .bad_example = "try sendSuccess(ctx, .{ .ok = true });",
        .good_example = "try ctx.jsonStruct(200, .{ .ok = true });\n// error: return http.respondErr(ctx, 400, \"BAD_INPUT\", \"invalid field\");",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b5` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b5` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b5\"]}`.",
        .fix_hint = "Use `ctx.json(status, body)` / `ctx.jsonStruct(status, payload)` for success and `http.respondErr(ctx, status, code, msg)` for errors (or `ctx.setEnvelope` + `ctx.ok`/`ctx.fail` and `http.useRfc7807Errors()` for a consistent error shape).",
    },
    .{
        .id = "b6",
        .summary = "Banned legacy import paths (`zmodu.http_server`, `zmodu.orm.Orm`, `zmodu.PasswordEncoder`)",
        .exact_condition = "A trimmed line with trailing `//` comment stripped (string literals kept) contains `zmodu.http_server`, `zmodu.orm.Orm`, or `zmodu.PasswordEncoder`.",
        .bad_example = "const Context = zmodu.http_server.Context;\nconst repo = zmodu.orm.Orm(model.User){};",
        .good_example = "const http = @import(\"zmodu\").http;\nconst Repo = zmodu.data.Repository(model.User);\nconst hasher = zmodu.security.PasswordEncoder{};",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b6` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b6` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b6\"]}`.",
        .fix_hint = "Switch to canonical domain imports: `zmodu.http` (`zmodu.http.Context` / `zmodu.http.Server`) instead of `zmodu.http_server`, `zmodu.data.Repository(T)` instead of `zmodu.orm.Orm`, and `zmodu.security.PasswordEncoder` instead of `zmodu.PasswordEncoder`.",
    },
    .{
        .id = "b7",
        .summary = "Removed Zig 0.17 std APIs must be migrated",
        .exact_condition = "A code line (comments and string literals stripped) contains one of: `std.Thread.Mutex`, `std.Thread.sleep`, `std.Thread.WaitGroup`, `std.time.milliTimestamp`, `std.time.microTimestamp`, `std.fs.cwd`, or `std.hash.crc.Crc32Iscsi`.",
        .bad_example = "var mu: std.Thread.Mutex = .{};\nstd.Thread.sleep(1_000_000);\nconst dir = std.fs.cwd();",
        .good_example = "var mu: std.Io.Mutex = .init;\nmu.lock(io) catch return;\ndefer mu.unlock(io);\nconst dir = std.Io.Dir.cwd();\nconst now_ms = Time.monotonicNowMilliseconds();",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b7` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b7` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b7\"]}`.",
        .fix_hint = "Migrate to 0.17 APIs: `std.Io.Mutex` (`.lock(io)`/`.unlock(io)`), `std.Io.sleep(io, std.Io.Duration.fromMilliseconds(ms), .real)`, `std.Io.Group`, `Time.monotonicNowMilliseconds()` (durations) or `Time.wallClockMilliseconds(io)` (wall clock timestamps), `std.Io.Dir.cwd()`, and the CRC-32/ISCSI declaration in `std.hash.crc`.",
    },
    .{
        .id = "b8",
        .summary = "Cross-module imports must use the target module's public surface",
        .exact_condition = "An `@import` relative path literal in a file under `src/modules/<A>/...` (or `src/apps/<A>/...`) resolves to a different module root `<B>` whose file basename is not `service.zig`, `api.zig`, `model.zig`, or `events.zig` (`persistence.zig`, `root.zig`, internal files etc. are flagged). Paths resolving outside module roots are not flagged.",
        .bad_example = "const repo = @import(\"../../order/persistence.zig\");",
        .good_example = "const orders = @import(\"../order/service.zig\");\nconst order_types = @import(\"../order/model.zig\");",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b8` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b8` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b8\"]}`.",
        .fix_hint = "Change the `@import` to the target module's public file (`service.zig`, `api.zig`, `model.zig` or `events.zig`) and add the module name to `info.dependencies`. Never import another module's `persistence.zig` or `root.zig`. For cross-module transactions call a function on the other module's `service.zig` that accepts its re-exported `Tx` (`pub const Tx = persistence.Tx`).",
    },
    .{
        .id = "b9",
        .summary = "Handlers must not manually parse `Authorization` / Bearer tokens",
        .exact_condition = "In `api.zig`, a line with trailing comment stripped (`trimmed`, string literals NOT stripped) contains `Authorization`, `parseBearer`, `bearer_`, or contains both `bearer` and `token` substrings.",
        .bad_example = "const auth = ctx.header(\"Authorization\") orelse return 401;\nconst tok = auth[7..];",
        .good_example = "const uid = try ctx.requireUserId(); // set by catalog JWT middleware\nconst perms = ctx.getAttr(\"permissions\") orelse \"\";",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b9` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b9` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b9\"]}`.",
        .fix_hint = "Delete manual Bearer/Authorization header parsing in handlers. Mount Path A middleware (`jwtAuthFromCatalogWithPermissions` + `permissionGateWith(.{ .mode = .rbac })`, optional `moduleGate`) before `router.scope(...).mountAll(...)` and read `ctx.userId()` / `ctx.requireUserId()` / `ctx.tenantId()` / `ctx.getAttr(\"permissions\")`. Mark genuinely public routes `.meta = .{ .auth = .public }` (or `.optional` for optional identity).",
    },
    .{
        .id = "b10",
        .summary = "Empty `catch {}` silently swallows errors",
        .exact_condition = "A code line has an empty catch body (`catch {}`, `catch {}` with spacing, `catch |e| {}`, or multi-line `catch {` closed by `}`/`};`/`},` or bare `catch` then `{}` on the next line), and the line does NOT contain `errdefer`, `rollback` or `sendError` (audit exemption substrings; note `scripts/check-production.sh` has a stricter scan without them).",
        .bad_example = "sendWebhook(body) catch {};\nsendWebhook(body) catch {\n};",
        .good_example = "sendWebhook(body) catch |err| {\n    std.log.warn(\"webhook failed: {s}\", .{@errorName(err)});\n    return error.WebhookDeliveryFailed;\n};",
        .ignore_syntax = "Best-effort lines containing `errdefer`, `rollback`, or `sendError` are exempt in `zmodu audit` (not in `check-production.sh` hot-path scan). For true exceptions append `// audit: ignore b10` on the reported catch line (for multi-line catches report line is `catch`/`{`/`}` line — put ignore on the flagged line number), or `.zmodu/rules.json` `{\"disabled\":[\"b10\"]}`.",
        .fix_hint = "Propagate (`try`) or handle the error in a non-empty `catch |err| { ... }` block (log with trace context and return a domain error / fallback). For intentional cleanup failures write `catch |err| std.log.debug(\"cleanup: {s}\", .{@errorName(err)})` so both `zmodu audit` and `check-production.sh` pass.",
    },
    .{
        .id = "b11",
        .summary = "Unused `catch` error capture",
        .exact_condition = "A code line contains `catch |_|`, OR contains `catch |name|` (`name` non-empty, first byte not `_`) followed within the next 15 lines by an exact discard statement `_ = name;` (identifier-boundary check; `==`/`=>` rejected). Reported at the `catch` line.",
        .bad_example = "foo() catch |err| {\n    _ = err;\n    return fallback;\n};",
        .good_example = "foo() catch {\n    return fallback;\n};\n// or use err in log: catch |err| std.log.debug(\"{s}\", .{@errorName(err)})",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b11` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b11` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b11\"]}`.",
        .fix_hint = "Drop the unused capture: write `foo() catch { ... }` instead of `catch |_|` or `catch |err| { _ = err; ... }` (Zig 0.17 idiomatic discard).",
    },
    .{
        .id = "b12",
        .summary = "Pure pass-through CRUD methods in `service.zig` are unnecessary wrappers",
        .exact_condition = "In `service.zig`, `pub fn <name>` where `name` is `list`, `get`, `create`, `update`, or `delete`, and the entire body is a single forwarding statement to `self.persistence.<sameName>(...)` — either on the same line inside `{ ... }` or on the immediately next line (`idx - pending_fn_line <= 1`) — with `return` or `try` in the prefix before `self.persistence.` and ending with `;`.",
        .bad_example = "pub fn get(self: *S, a: Allocator, id: i64) !T {\n    return self.persistence.get(a, id);\n}",
        .good_example = "// Use data.CrudService(Model, Persistence) instead of a pure forwarding method:\nconst Crud = data.CrudService(model.Order, OrderRepo); // auto-publishes CrudEvent on writes",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b12` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b12` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b12\"]}`.",
        .fix_hint = "Replace pure pass-through methods with `data.CrudService(Entity, Persistence)` (auto-publishes `CrudEvent` on writes) and call it directly from the handler/composition root, or add real domain behavior inside the service method so the wrapper earns its keep.",
    },
    .{
        .id = "b13",
        .summary = "Handler serializes a raw variable instead of a DTO whitelist",
        .exact_condition = "In `api.zig`, a code line contains `ctx.jsonStruct(` and the payload text after its first comma (with trailing `)` and `;` stripped) is a bare identifier (only alphanumeric and `_` bytes, not starting with `{`, `.`, `&`, double-quote, `[`, or `@`). Inline struct literals `.{ ... }`, field accesses `x.y`, calls `toDto(x)`, and `&x` do NOT match.",
        .bad_example = "const user = try state.service.getUser(id);\ntry ctx.jsonStruct(200, user); // leaks internal columns",
        .good_example = "const user = try state.service.getUser(id);\ntry ctx.jsonStruct(200, .{ .id = user.id, .name = user.name }); // explicit field whitelist",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b13` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b13` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b13\"]}`.",
        .fix_hint = "Serialize an explicit DTO projection or conversion instead of the raw model variable: `try ctx.jsonStruct(200, .{ .id = u.id, .name = u.name })`, `Extract.toDto` (borrows strings — use before rows are freed), or `Extract.dupeDto` for an owned deep copy (`defer owned.deinit()`). For zent >=1.3 entities use `zent.dto.dupeRow` + `freeRowStrings` for plain DTOs or `client.<entity>.toMaskedJson` when fields are `.Sensitive()`. Struct literals and function calls are exempt from b13 (b35 warns on raw entity fields inside `.{ ... }`).",
    },
    .{
        .id = "b14",
        .summary = "Modules using autoCrud (`CrudApi`/`CrudService`) must include tests",
        .exact_condition = "In a module directory tree (under `src/modules` or `src/apps`), non-comment non-`\\\\` lines contain `CrudApi(` or `CrudService(` (`saw_autocrud`) and no `.zig` file in that tree has a trimmed line starting with `test \"` or `test {` (`module_has_test`). Reported on module directory path line 1; skipped when `--files` filter is active.",
        .bad_example = "// src/modules/shop uses http.CrudApi(...) and has zero test blocks or tests.zig.",
        .good_example = "// src/modules/shop/tests.zig:\ntest \"shop crud smoke\" {\n    // Testkit.dispatch create + list + get assertions\n}",
        .ignore_syntax = "Module-level check: `.zmodu/rules.json` `{\"disabled\":[\"b14\"]}` (line-level ignore is not checked for b14).",
        .fix_hint = "Add `tests.zig` (or `test \"...\"` blocks) inside the module exercising the CRUD endpoints with `http.Testkit.dispatch` (using `http.Testkit.openMemorySqlite` and `signBearerToken` for auth) and make sure the build test step collects and runs them.",
    },
    .{
        .id = "b15",
        .summary = "Use typed `row.scan` instead of positional column index scanning",
        .exact_condition = "In `persistence.zig`, a code line contains `row.values[` or contains `fn scan(` without containing `row.scan`.",
        .bad_example = "const id = row.values[0].int;\nconst name = row.values[2].str;",
        .good_example = "const user = try row.scan(allocator, model.User); // column-name based, immune to SELECT order",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b15` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b15` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b15\"]}`.",
        .fix_hint = "Replace positional `row.values[N]` and hand-written `fn scan(` helpers with typed `row.scan(allocator, Model)` (or a partial-select DTO struct scanned via `row.scan`).",
    },
    .{
        .id = "b16",
        .summary = "Service methods performing 2+ writes must use a transaction",
        .exact_condition = "Inside a `pub fn` in `service.zig` (tracked from one `pub fn` line to the next or a column-0 `}` line): count write calls matching `self.crud.` or `self.persistence.` immediately followed by `create(`, `insert(`, `update(`, `delete(`, `upsert(`, `save(`, or `exec(`. If count >= 2 and no line in the function body contains `transact`, `beginTx`, `.begin(`, or `tx.`, report on the `pub fn` line.",
        .bad_example = "pub fn place(self: *S, o: Order) !void {\n    _ = try self.persistence.create(o);\n    try self.persistence.updateStock(o.sku, -1);\n}",
        .good_example = "pub fn place(self: *S, ctx: data.SqlContext, o: Order) !void {\n    return self.backend.withTx(ctx, void, runWrites);\n}\n// or inside beginTx block wrap via self.transact(...) so `transact` is present and writes use tx handle.",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b16` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b16` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b16\"]}`.",
        .fix_hint = "Wrap multi-step writes in a transaction: sqlx `backend.withTx(ctx.sqlContext(), R, fn)` (or `backend.beginTx()` + `errdefer tx.rollback()` and execute via the tx handle) or `self.transact(...)` (the audit detects `transact`/`beginTx`/`tx.` to mark the method transactional). For zent wrap in its transaction helper so all writes commit or roll back together.",
    },
    .{
        .id = "b17",
        .summary = "`queryRow` / `queryRowPartial` owned string rows must be freed or delegated",
        .exact_condition = "In `service.zig` or `persistence.zig` inside a `pub fn`: a `.queryRow(`, `.queryRowPartial(`, `.queryRowOwned(` or `.queryRowPartialOwned(` call is recorded unless its inline `struct { ... }` or known model type (from module symbol table) has NO `[]` string field, or the call is directly `return`-ed (`return try ...queryRow(...)`). Each recorded call site is flagged at function end (or `}` line) unless its bound variable name appears in a `freeScanned(...)` line in the same function, or its name is delegated via `return <name>;` (or `return .{ ... <name> ... }` assembly / alias chain). Unbound call sites consume any remaining unused `freeScanned` calls.",
        .bad_example = "pub fn load(self: *S, a: Allocator, id: i64) !i64 {\n    const u = try self.db.queryRow(User, \"SELECT * FROM u WHERE id = ?\", &.{});\n    return u.age; // field escapes, owned u strings leak\n}",
        .good_example = "var row = try self.db.queryRowBorrowed(model.User, \"SELECT * FROM u WHERE id = ?\", &.{});\ndefer row.deinit();\nreturn row.get().age;\n// or: const u = try self.db.queryRow(...); defer freeScanned(self.allocator, model.User, u);",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b17` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b17` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b17\"]}`.",
        .fix_hint = "Prefer RAII `queryRowBorrowed` with `defer row.deinit()` for scope-local rows (no per-field free needed), or pair each owned `queryRow`/`queryRowPartial` with `defer freeScanned(allocator, T, row_var)` naming that exact variable (one `freeScanned` per allocation — freeing one variable does not clear other `queryRow` leaks in the same function). If returning the whole row (`return u;` / `return queryRow(...)`), ownership transfers to the caller.",
    },
    .{
        .id = "b18",
        .summary = "Pool-connection `exec` after `beginTx` creates a pseudo-transaction",
        .exact_condition = "In `service.zig` or `persistence.zig`: within a `pub fn` (flag reset on any `pub fn` line), after a line containing `beginTx`, a later code line has `.exec(` with `client.exec` or `backend.exec` or `self.db.exec` or `.client.exec` and not `tx.exec` (function `isPoolExec`). After reporting, the flag resets so one pool exec emits once until next beginTx.",
        .bad_example = "var tx = try self.db.beginTx();\nerrdefer tx.rollback() catch {};\n_ = try self.db.exec(\"UPDATE orders SET paid = 1 WHERE id = ?\", &.{}); // auto-committed on pool!",
        .good_example = "var tx = try self.backend.beginTx();\nerrdefer tx.rollback() catch |err| std.log.warn(\"rollback: {s}\", .{@errorName(err)});\n_ = try tx.exec(\"UPDATE orders SET paid = 1 WHERE id = ?\", &.{}); // execute through tx handle\ntry tx.commit();",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b18` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b1,b2` list). Above-line comments are NOT matched. For `\\\\` multiline string lines Zig `//` is string text, so put `-- audit: ignore b18` at the end of that line. Project-wide: `.zmodu/rules.json` `{\"disabled\":[\"b18\"]}`.",
        .fix_hint = "Run every statement inside the transaction on the transaction handle (`tx.exec(...)`, `backend.execTx(...)`, or queries whose executor argument is `tx`), not `self.db.exec` / `client.exec` / `backend.exec` — pool connections auto-commit and make `rollback` ineffective.",
    },
    .{
        .id = "b19",
        .summary = "Request-path files must not panic with bare `unreachable` or `@panic`",
        .exact_condition = "In `api.zig`, `service.zig`, or `persistence.zig`: code line contains `@panic(` or ends with `unreachable;`. Switch arms `.x => unreachable,` end with `,` so they are exempt.",
        .bad_example = "const v = parsePort(s) catch unreachable;",
        .good_example = "const v = parsePort(s) catch return error.InvalidPort;",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b19` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b3,b17` list). Above-line comments are NOT matched. For `\\\\` multiline string lines use `-- audit: ignore b19` at the end of that line. Project-wide disable: `.zmodu/rules.json` `\"disabled\":[\"b19\"]`",
        .fix_hint = "Return an error instead of panicking on request threads (`try` or `catch |err| return error.X`), and map errors to HTTP status with `http.respondErr` or `setErrorMap`. For exhaustive switch arms use `=> unreachable,` syntax rather than `catch unreachable;`.",
    },
    .{
        .id = "b20",
        .summary = "File-scope mutable HashMap is unsafe on concurrent worker threads",
        .exact_condition = "In `api.zig`, `service.zig`, or `persistence.zig`: line starting at column 0 with `var ` or `pub var ` contains `HashMap` and not `FrozenMap`.",
        .bad_example = "var cache = std.StringHashMap([]u8).init(std.heap.page_allocator);",
        .good_example = "var cache = zmodu.FrozenStringMap([]u8){}; // populate at startup init, then cache.freeze()",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b20` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b3,b17` list). Above-line comments are NOT matched. For `\\\\` multiline string lines use `-- audit: ignore b20` at the end of that line. Project-wide disable: `.zmodu/rules.json` `\"disabled\":[\"b20\"]`",
        .fix_hint = "Use `zmodu.FrozenMap` or `zmodu.FrozenStringMap` (fill during `initWith`/startup and call `freeze()` before serving), or store the map in `State` and guard access with `std.Io.Mutex`.",
    },
    .{
        .id = "b21",
        .summary = "Bare `@alignCast` in request-path files requires provenance",
        .exact_condition = "In `api.zig`, `service.zig`, or `persistence.zig`: code line contains `@alignCast(` and neither `user_data` nor `@alignCast(self)`.",
        .bad_example = "const row: *Row = @ptrCast(@alignCast(raw_ptr));",
        .good_example = "const st = try ctx.state(AppState); // ctx.state route-state access is exempt",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b21` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b3,b17` list). Above-line comments are NOT matched. For `\\\\` multiline string lines use `-- audit: ignore b21` at the end of that line. Project-wide disable: `.zmodu/rules.json` `\"disabled\":[\"b21\"]`",
        .fix_hint = "Avoid manual `@alignCast` on pointers into reallocatable maps/arenas. Prefer `ctx.state(T)` and typed accessors. If the pointer is provably server-lifetime aligned, add `// audit: ignore b21 <provenance>` on the same line.",
    },
    .{
        .id = "b22",
        .summary = "Tenant or user identity must not come from URL query parameters",
        .exact_condition = "Trimmed line contains `tenant_source = .query` or `queryInt(i64, \"K\"` / `queryStr(\"K\"` (no space after comma, closing quote included) for keys tenantId, tenant_id, userId, user_id, org_id, orgId, app_id, workspace_id, company_id, shop_id.",
        .bad_example = "const tid = ctx.queryInt(i64, \"tenant_id\", 1); // client can forge tenant via URL",
        .good_example = "const tid = try ctx.tenantId(); // JWT aud -> tenant_id attr via catalog middleware",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b22` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b3,b17` list). Above-line comments are NOT matched. For `\\\\` multiline string lines use `-- audit: ignore b22` at the end of that line. Project-wide disable: `.zmodu/rules.json` `\"disabled\":[\"b22\"]`",
        .fix_hint = "Take tenant from JWT `aud` via `ctx.tenantId()` / `ctx.getAttr(\"tenant_id\")` (`.tenant_source = .attr` in CrudApi) and user from `ctx.userIdInt()` / `ctx.requireUserIdInt()`. Apply `data.scopedQuery(T, exec, tenant_id)` or zent `withPrivacyFromCtx`.",
    },
    .{
        .id = "b23",
        .summary = "Do not pass allocator-produced rows to `deinitRow` / `deinitRows`",
        .exact_condition = "A `const x =` or `var x =` line whose RHS contains `(` and `allocator` or `arena` records `x`; later `deinitRow(x)` or `deinitRows(x)` names that recorded identifier.",
        .bad_example = "const e = try q.getOwned(allocator, id);\ndefer client.user.deinitRow(&e); // cross-allocator free",
        .good_example = "const e = try q.getOwned(allocator, id);\ndefer deinitRowWith(allocator, &e); // zent allocator-aware cleanup",
        .ignore_syntax = "Rule line-level exemption: append `// audit: ignore b23` on the exact reported line (or `// audit: ignore` for all rules on that line, or `// audit: ignore b3,b17` list). Above-line comments are NOT matched. For `\\\\` multiline string lines use `-- audit: ignore b23` at the end of that line. Project-wide disable: `.zmodu/rules.json` `\"disabled\":[\"b23\"]`",
        .fix_hint = "Match cleanup to producer allocator: `deinitRowWith(allocator, &row)` (and matching `deinitRowsWith` / owned deinit for the producer) for allocator-taking calls like `getOwned(allocator, ...)`; let `arena.deinit()` free `AllIn(arena)` results; use `deinitRow`/`deinitRows` ONLY for driver-scanned `Query().All()` / builder `Save()` rows.",
    },
    .{
        .id = "b24",
        .summary = "Code line (comments and string literals stripped) contains `std.Io.random` not immediately followed by `Secure` (so `std.Io.random(` matches while `std.Io.randomSecure` is skipped), OR contains `std.crypto.random`, OR contains both `.init(` and any of these PRNG type substrings: `DefaultPrng`, `DefaultCsprng`, `Xoshiro256`, `Xoroshiro128`, `Pcg`, `Isaac64`, `Sfc64`, `RomuTrio`, `SplitMix64` (`DefaultCsprng` is included because seed quality cannot be verified from one line).",
        .exact_condition = "Code line (comments and string literals stripped) contains `std.Io.random` unless immediately followed by `Secure`, or contains `std.crypto.random`, or contains `.init(` together with a weak PRNG type token from audit `weakPrngSeed` (`DefaultPrng`, `DefaultCsprng`, `Xoshiro256`, `Xoroshiro128`, `Pcg`, `Isaac64`, `Sfc64`, `RomuTrio` or `SplitMix64` named SplitMix64 in std).",
        .bad_example = "std.Io.random(io, &buf); var p = std.Random.DefaultPrng.init(ts);",
        .good_example = "var buf: [32]u8 = undefined; try std.Io.randomSecure(io, &buf);",
        .ignore_syntax = "`// audit: ignore b24 <reason>` on the exact reported line (fixed-seed test PRNGs qualify), or `.zmodu/rules.json` `disabled` list.",
        .fix_hint = "Use `try std.Io.randomSecure(io, buf)` which calls the OS CSPRNG and returns `error.EntropyUnavailable` instead of falling back to pid and clock. Never seed `std.Random.DefaultPrng` for security tokens and remove references to `std.crypto.random` which does not exist on this toolchain.",
    },
    .{
        .id = "b25",
        .summary = "Do not inline allocations directly into fallible `append` or `put` arguments.",
        .exact_condition = "Code line calls `.append(` or `.put(` where the first argument is `allocator`, `alloc`, or `self.allocator` and the second argument after `,` starts with `try <alloc>.` followed by `dupe(`, `dupeZ(`, `alloc(`, `print(`, `printSentinel(`, `allocPrint(` or `allocPrintSentinel(`.",
        .bad_example = "try list.append(allocator, try allocator.dupe(u8, s));",
        .good_example = "const v = try allocator.dupe(u8, s); errdefer allocator.free(v); try list.append(allocator, v);",
        .ignore_syntax = "`// audit: ignore b25` on the exact reported line (note above-line ignore comments do not apply), or `.zmodu/rules.json` `disabled` list.",
        .fix_hint = "Bind the allocated value to a `const` local with `errdefer allocator.free(v);` on the next line, then pass `v` to `append` or `put` as the last statement. Alternatively use consuming helpers such as `putJsonField` or `appendOwnedString` that own and free the value on failure.",
    },
    .{
        .id = "b26",
        .summary = "`sendErrorResponse` must not pass literal `0` as business `code`.",
        .exact_condition = "A single-line `sendErrorResponse(` call has exact literal `0` as its second argument (top-level comma split with parenthesis depth tracking). `null`, non-zero literals and variable names are not flagged.",
        .bad_example = "return sendErrorResponse(ctx, 400, 0, \"Bad Request\");",
        .good_example = "return sendErrorResponse(ctx, 400, null, \"Bad Request\");",
        .ignore_syntax = "`// audit: ignore b26` on the same reported line, or `.zmodu/rules.json` severity warn or disabled.",
        .fix_hint = "Pass `null` as the second argument of `sendErrorResponse` (or call `sendError(ctx, status, msg)`) so the envelope business `code` falls back to the HTTP status instead of success `0`. Keep a real non-zero business code (for example `4220`) only when the endpoint contract genuinely defines one.",
    },
    .{
        .id = "b27",
        .summary = "sqlx `beginTx` requires a nearby `errdefer` rollback (or `withTx`).",
        .exact_condition = "Non-test module `.zig` file (skips `test.zig`, `tests.zig`, `test_*.zig`, `*_test.zig`): code line contains `.beginTx(` and not `withTx` and not zent markers (`zent_layer` or `.beginTxCtx(`). `hasRollbackNearby` scans forward up to 120 lines in the SAME block depth for an `errdefer` containing `rollback` (single line `errdefer tx.rollback()` or multi-line `errdefer { ... rollback ... }`), stopping before any `.commit(` or `commitTx(` at same/shallower depth and when leaving the enclosing block. An `errdefer` inside a deeper inner block does NOT clear an outer beginTx.",
        .bad_example = "var tx = try backend.beginTx(); _ = try tx.exec(sql, &.{}); try tx.commit();",
        .good_example = "return backend.withTx(ctx.sqlContext(), T, workFn); OR: var tx = try backend.beginTx(); errdefer tx.rollback() catch |err| std.log.debug(\"{s}\", .{@errorName(err)});",
        .ignore_syntax = "`// audit: ignore b27` on the exact `beginTx` line, or `.zmodu/rules.json` `disabled` (b27 and b28 ignores are separate per stack).",
        .fix_hint = "sqlx: prefer backend.withTx(ctx.sqlContext(), R, fn) or add `errdefer tx.rollback() catch |err| std.log.debug(...)` in the same block scope right after beginTx before any `try` that can return early.",
    },
    .{
        .id = "b28",
        .summary = "zent `beginTx` requires `defer tx.deinit()` and nearby `errdefer` rollback.",
        .exact_condition = "Non-test module `.zig` file: `isZentBeginTxLine` matches (contains `zent_layer` or `.beginTxCtx(` with `.beginTx(` present) and not `withTx`, and `hasRollbackNearby` finds no same-depth `errdefer` containing `rollback` within 120 lines before commit or leaving scope (same scope rules as b27). Emitted only for zent transactions and never suppressed by b27 ignore.",
        .bad_example = "var tx = try zent_layer.beginTx(); try tx.exec(\"INSERT ...\", &.{}); try tx.commit();",
        .good_example = "var tx = try zent_layer.beginTx(); defer tx.deinit(); errdefer tx.rollback() catch |err| std.log.warn(\"{s}\", .{@errorName(err)});",
        .ignore_syntax = "`// audit: ignore b28` on the exact `beginTx` line, or `.zmodu/rules.json` `disabled` list.",
        .fix_hint = "zent: add `defer tx.deinit()` and `errdefer tx.rollback() catch |err| std.log.warn(...)` in the same block scope after beginTx, then commit with `tx.commit()`. Do not mix sqlx transaction helpers into zent code (sqlx cleanup helpers must not be suggested here).",
    },
    .{
        .id = "b29",
        .summary = "`dupe(u8, ...)` swallowed into a literal hides OutOfMemory and mixes pointer ownership.",
        .exact_condition = "Non-test module `.zig` file code line contains `dupe(u8,` and either `catch \"\"` or `catch .{}` (verified by audit tests).",
        .bad_example = "const label = a.dupe(u8, src) catch \"\";",
        .good_example = "const label = try a.dupe(u8, src);",
        .ignore_syntax = "`// audit: ignore b29` on the exact reported line, or `.zmodu/rules.json` `disabled` list.",
        .fix_hint = "Use `try allocator.dupe(u8, ...)` so `error.OutOfMemory` propagates normally and every pointer stored in containers remains heap-owned (never substitute a static string literal fallback for a failed allocation).",
    },
    .{
        .id = "b30",
        .summary = "Advisory warning: `paged()` without ORDER BY nearby (non-blocking).",
        .exact_condition = "Non-test module `.zig` file code line contains `.paged(` and lines `idx-30` to `idx+12` (excluding blank and `//`-only lines) contain none of `OrderBy`, `order_by` or `orderBy`. Emitted via `pushAdvisory` with `severity = .warning` so it never fails `zmodu ci` or enters the baseline.",
        .bad_example = "const rows = try q.paged(opts); // no ORDER BY: page boundaries are non-deterministic",
        .good_example = "const rows = try q.orderBy(.{ .created_at = .desc, .id = .desc }).paged(opts);",
        .ignore_syntax = "Advisory warning (`severity: warning`): non-blocking and excluded from baseline. Silence inline with `// audit` marker `// audit: ignore b30` on the same line or `rules.json` disabled.",
        .fix_hint = "pass order_by / OrderBy with a unique tiebreaker (e.g. create_time DESC, id DESC) before paged() — zent paged() never adds ORDER BY (warning, non-blocking)",
    },
    .{
        .id = "b31",
        .summary = "Advisory warning: guarded write discards affected-row count (non-blocking).",
        .exact_condition = "Non-test module `.zig` file code line contains `_ = try` and `.Save(` or `.update(`, and `hasGuardPredicateNearby` finds `GTE(`/`LTE(` within lines `idx-12`..`idx+3` or `EQ(` on a line whose key is not `idEQ` (non-PK predicate). Emitted with `severity = .warning`.",
        .bad_example = "_ = try q.where(orgEQ(org)).Save(); // 0 rows affected is silently dropped",
        .good_example = "const ok = try q.where(orgEQ(org)).SaveCheck(); // or check affected == 1 explicitly",
        .ignore_syntax = "Advisory warning (`severity: warning`), non-blocking and excluded from baseline. Silence inline with `// audit: ignore b31` on the reported line or `\"disabled\":[\"b31\"]` in `.zmodu/rules.json`.",
        .fix_hint = "use SaveOne() (throws error.NotFound on 0 rows) or capture and check the affected-row count instead of `_ = try` (warning, non-blocking).",
    },
    .{
        .id = "b32",
        .summary = "Tenant-scoped tables accessed by `id` must also include tenant predicate.",
        .exact_condition = "By-id SELECT / UPDATE / DELETE on a tenant-owned table (model declares `sql_tenant_column`) constrains `id` without also constraining `tenant_id` (or configured tenant column), and does not go through tenant-scoped helpers (`data.scopedQuery`, `*ForTenant`, zent `scope`/`withPrivacyFromCtx`) or explicitly named `*Unscoped` methods.",
        .bad_example = "db.exec(\"DELETE FROM orders WHERE id = ?\", params); // cross-tenant delete by guessable id",
        .good_example = "db.exec(\"DELETE FROM orders WHERE tenant_id = ? AND id = ?\", params);",
        .ignore_syntax = "Inline `// audit: ignore b32 <reason>` on the reported line for reviewed admin cross-tenant jobs, or add `b32` to `disabled` in `.zmodu/rules.json`.",
        .fix_hint = "Add `AND tenant_id = ?` (bound parameter from context, never string-interpolated) to by-id queries, or switch to `data.scopedQuery(T, exec, tenant_id)` / tenant-scoped repository methods and zent `withPrivacyFromCtx`. Reserve cross-tenant queries for explicit `*Unscoped` functions called from admin-only paths.",
    },
    .{
        .id = "b33",
        .summary = "Tenant resolution failure must never fall back to hardcoded tenant 1.",
        .exact_condition = "A tenant lookup failure branch hardcodes fallback tenant id `1` (for example `ctx.tenantId() catch 1`, `tenantId() orelse 1` or `catch 1` assigned to a tenant variable).",
        .bad_example = "const tenant_id = ctx.tenantId() catch 1; // unauthenticated request reads tenant 1 data",
        .good_example = "const tenant_id = try ctx.tenantId(); // missing tenant fails closed (401/403 via error map)",
        .ignore_syntax = "`// audit: ignore b33` on the exact reported line (above-line comments not matched), or `.zmodu/rules.json` `disabled` list.",
        .fix_hint = "Fail closed on missing or invalid tenant: use `try ctx.tenantId()` or return `http.respondErr(ctx, 401 or 403, ...)` instead of `catch 1` or `orelse 1`. Never silently serve tenant 1 data to callers whose tenant could not be verified.",
    },
    .{
        .id = "b34",
        .summary = "JWT route declares .auth = .jwt without an explicit .permission (advisory)",
        .exact_condition = "Inside a RouteSpec route literal whose block (including multi-line .meta = .{ ... }) contains `.auth = .jwt`, no `.permission` field is present. Explicit `.permission = \"\"` counts as present (intentional login-only endpoint). Advisory: severity `warning`, never enters baseline and never fails `audit` / `ci`. Reported at the `.auth = .jwt` line.",
        .bad_example = ".{ .method = .GET, .path = \"admin/stats\", .handler = stats, .meta = .{ .auth = .jwt } },",
        .good_example = ".{ .method = .GET, .path = \"admin/stats\", .handler = stats, .meta = .{ .auth = .jwt, .permission = \"stats:read\" } },",
        .ignore_syntax = "Line-level: put `// audit: ignore b34 <reason>` on the `.auth = .jwt` line, or declare `.permission = \"\"` for an intentional login-only endpoint. Project-wide: `disabled` in `.zmodu/rules.json`.",
        .fix_hint = "Declare an explicit RBAC permission on the route, e.g. `.meta = .{ .auth = .jwt, .permission = \"<module>:<action>\" }`, matching permissionGateWith(.rbac); for login-only endpoints like GET /me either declare `.permission = \"\"` or add `// audit: ignore b34 <reason>` (non-blocking warning).",
    },
    .{
        .id = "b35",
        .summary = "Response struct literal field may serialize a raw entity (advisory)",
        .exact_condition = "In `api*.zig` (excluding tests), `ctx.jsonStruct(..., .{ ... })` has a top-level `.field = value` entry where `value` is a bare identifier (no field access like `u.id`, no call `f()`, no literal) whose name lacks `dto` (case-insensitive) and contains a raw-ish word (`row`, `item`, `user`, `entity`, `entities`, `product`, `order`, `record`, `data`, `list`, `result`, `model`), and the line contains no `toDto(`/`dupeDto(`/`toDtoList(`/`dupeDtoList(` call. Complements blocking `b13` (bare top-level identifier). Advisory: severity `warning`, never enters baseline.",
        .bad_example = "const rows = try state.service.listUsers(ctx); // raw model rows\ntry ctx.jsonStruct(200, .{ .list = rows, .total = 10 });",
        .good_example = "const dto = try Extract.dupeDto(allocator, UserDto, row); // owned deep copy\ndefer dto.deinit();\ntry ctx.jsonStruct(200, .{ .list = dtos, .total = n }); // or project explicit fields .{ .id = u.id }",
        .ignore_syntax = "Line-level `// audit: ignore b35 <reason>` on the `ctx.jsonStruct` line, or `.zmodu/rules.json` `disabled` list.",
        .fix_hint = "Project response fields explicitly (`.{ .id = r.id, .name = r.name }`) or convert entities to DTOs before putting them into `.{ ... }`; if source rows are freed early use `Extract.dupeDto` (owned) rather than borrowed `Extract.toDto` (warning, non-blocking).",
    },
};

pub const all_ids = blk: {
    var ids: [rule_docs.len][]const u8 = undefined;
    for (rule_docs, 0..) |doc, i| ids[i] = doc.id;
    break :blk ids;
};

/// Concrete fix direction for `rule`, or `""` for an unknown rule id.
pub fn fixHint(rule: []const u8) []const u8 {
    for (rule_docs) |doc| {
        if (std.mem.eql(u8, doc.id, rule)) return doc.fix_hint;
    }
    return "";
}

/// Full explanation for `rule_id`, or `null` if unknown.
pub fn explain(rule_id: []const u8) ?RuleDoc {
    for (rule_docs) |doc| {
        if (std.mem.eql(u8, doc.id, rule_id)) return doc;
    }
    return null;
}

/// Owned JSON object for `rule_id`, or `null` when `rule_id` is unknown.
pub fn explainJson(allocator: std.mem.Allocator, rule_id: []const u8) !?[]u8 {
    const doc = explain(rule_id) orelse return null;
    return try std.json.Stringify.valueAlloc(allocator, doc, .{});
}

/// Owned JSON array of all supported rule ids.
pub fn allIdsJson(allocator: std.mem.Allocator) ![]u8 {
    return try std.json.Stringify.valueAlloc(allocator, all_ids[0..], .{});
}

test "rule_docs: all_ids resolves to complete non-empty docs and fix hints" {
    try std.testing.expectEqual(@as(usize, 43), all_ids.len);
    try std.testing.expectEqualStrings("a0", all_ids[0]);
    try std.testing.expectEqualStrings("a7", all_ids[7]);
    try std.testing.expectEqualStrings("b1", all_ids[8]);
    try std.testing.expectEqualStrings("b35", all_ids[42]);
    for (all_ids) |id| {
        const doc = explain(id) orelse return error.MissingDoc;
        try std.testing.expectEqualStrings(id, doc.id);
        try std.testing.expect(doc.summary.len > 0);
        try std.testing.expect(doc.exact_condition.len > 0);
        try std.testing.expect(doc.bad_example.len > 0);
        try std.testing.expect(doc.good_example.len > 0);
        try std.testing.expect(doc.ignore_syntax.len > 0);
        try std.testing.expect(doc.fix_hint.len > 0);
        try std.testing.expectEqualStrings(doc.fix_hint, fixHint(id));
        try std.testing.expect(std.mem.indexOf(u8, fixHint(id), "for the exact fix") == null);
        try std.testing.expect(std.mem.indexOf(u8, fixHint(id), "see .agents/skills") == null);
    }
    try std.testing.expectEqualStrings("", fixHint("b99"));
    try std.testing.expect(explain("not-a-rule") == null);
}

test "rule_docs: stack-specific hint anchors are preserved" {
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b3"), "data.scopedQuery") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b3"), "QueryBuilder.apply") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b27"), "withTx") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b28"), "deinit") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b28"), "backend.withTx") == null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b30"), "non-blocking") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b31"), "non-blocking") != null);
    const a4 = explain("a4").?;
    try std.testing.expect(std.mem.indexOf(u8, a4.exact_condition, "/") != null);
    try std.testing.expect(std.mem.indexOf(u8, a4.fix_hint, "crm-admin") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b32"), "tenant_id") != null);
}

test "rule_docs: explainJson and allIdsJson round-trip with zero leaks" {
    const allocator = std.testing.allocator;
    for (all_ids) |id| {
        const json = (try explainJson(allocator, id)).?;
        defer allocator.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
        for ([7][]const u8{ "id", "summary", "exact_condition", "bad_example", "good_example", "ignore_syntax", "fix_hint" }) |key| {
            const v = parsed.value.object.get(key) orelse return error.MissingField;
            try std.testing.expect(v == .string and v.string.len > 0);
        }
    }
    try std.testing.expect((try explainJson(allocator, "unknown")) == null);
    const ids_json = try allIdsJson(allocator);
    defer allocator.free(ids_json);
    const parsed_ids = try std.json.parseFromSlice(std.json.Value, allocator, ids_json, .{});
    defer parsed_ids.deinit();
    try std.testing.expect(parsed_ids.value == .array);
    try std.testing.expectEqual(all_ids.len, parsed_ids.value.array.items.len);
}
