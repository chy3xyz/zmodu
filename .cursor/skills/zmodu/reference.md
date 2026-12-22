# zmodu 编码细则

读完 SKILL.md 后按任务打开对应文档。冲突仍以 `AGENTS.md` 为准。

## 文档

| 任务 | 文档 |
|------|------|
| 路由 / JWT / RBAC / WS | `docs/reference/ROUTE_TABLE.md` |
| 模块分层 | `docs/guide/MODULE_LAYERS.md` |
| 模块图与公开面 | `docs/guide/MODULITH.md` · `docs/reference/ARCHITECTURE.md` |
| 生产接线 / harden | `docs/guide/BEST_PRACTICES.md` · `docs/guide/ZMODU_CLI_INTEGRATION.md` |
| 驱动链接 | `docs/guide/SQLX_DRIVERS.md` |
| 配置 | `docs/guide/APP_CONFIG.md` |
| Runtime | `docs/reference/RUNTIME.md` |
| 升级 | `docs/reference/UPGRADING.md` |

## Zig 0.17.1 易错替换

| 旧写法 | 现行 |
|--------|------|
| `ArrayList(T).init(alloc)` | `.empty`，方法再传 allocator |
| `std.Thread.Mutex` | `std.Io.Mutex`，`.lock(io)` / `.unlock(io)` |
| `milliTimestamp()` | `Time.monotonicNowMilliseconds()`（时长） / `Time.wallClockMilliseconds(io)`（入库墙钟） |
| `file.writeAll` | `file.writeStreamingAll(io, …)` |
| `std.fmt.allocPrint` | `allocator.print` |
| Headers | 小写，如 `"authorization"` |
| `std.fs.cwd()` | `std.Io.Dir.cwd()`，文件 API 带 `io` |

## 模块目录

```
src/modules/<name>/
  model.zig
  persistence.zig
  service.zig
  api.zig
  events.zig    # 可选
  module.zig    # info + init/deinit
  root.zig      # 仅 main / 测试
```

`Module.public` 不能列出 `persistence.zig`、`root.zig`、`module.zig`。同模块里只有 service / persistence / module / root / test 可以 import `persistence.zig`。

声明了 `Module.domains` 的模块，跨子域只碰对方公开文件或命名接口。模块根和 `Module.aggregate` 目录是组合层，同样只碰子域公开面；子域文件不要 import 组合层。

### 子域划分速查

- **何时拆**：表少、改动总在一起 → 保持五文件平铺，不写 `domains`；一个模块内出现多组表/多组业务 → 声明 `domains` + `owns`（每表唯一 owner）。
- **分组目录**：如 `trade/` 只是拼装 `trade/order`、`trade/cart` → 把 `trade` 写进 `Module.aggregate`，不要做成子域。
- **跨子域协作**：同步读 → `allowed` 写目标子域或命名接口（如 `"catalog.api"`）；副作用 → `eventBus` / outbox；必须同事务 → 组合层 `service.zig` 调公开面和 `Tx`。
- **何时提成顶层模块**：多个顶层模块反复依赖同一能力 → 提成独立模块进 `dependencies`，不要留在某模块子域里。

## 鉴权与租户

- 签发：`generateTokenWithTenant(sub, roles, aud)`。JWT `roles` 是门户，不是菜单树。不要往核心 JwtPayload 加 `type`。
- 多门户业务 RBAC 用自定义 `CatalogPermissionLoader(CatalogPermLoadInput)`。
- 公开但可能带身份：`.auth = .optional`。
- handler 问门户：`ctx.permissionMatches("portal:user|portal:shop")`。
- 租户列默认 `tenant_id`；`app_id` 用 `setTenantColumn("app_id")`。

## 交付命令

框架仓库：

```bash
zig build
ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test
zig build zmodu
zig-out/bin/zmodu doctor
zig-out/bin/zmodu harden
```

应用：

```bash
zig build
zig build test
zmodu doctor
zmodu harden
zmodu ci
```

`zmodu ci` 是 7 步：build、fmt、verify、audit、deadcode、doctor、harden。

生成器改完后必须从**仓库根** `zig build zmodu`，并用 `ls -la zig-out/bin/zmodu` 确认时间戳。
