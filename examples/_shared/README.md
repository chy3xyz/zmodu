# Shared example build helpers

| File | Role |
|------|------|
| [`db_link.zig`](db_link.zig) | Parse `-Ddb=` / `.db=`, set `build_options.enable_*`, link system DB libs |
| [`env_settings.zig`](env_settings.zig) | Thin re-export of `zmodu.AppSettings` / `zmodu.app_settings`（[`APP_CONFIG.md`](../../docs/guide/APP_CONFIG.md)）；示例现直接用根 pub |
| [`config.example.toml`](config.example.toml) | Optional TOML skeleton (database / zent_pool / cluster / …) |
| [`config.runtime.example.json`](config.runtime.example.json) | Hot-reload sample for `jsonFlatFileLoader` + `Server.externalizedConfigListener`；可运行接线见 [`../shopdemo`](../shopdemo/)（`CONFIG_RUNTIME` / cwd `config.runtime.json`） |
| [`zent_helpers.zig`](zent_helpers.zig) | **Deprecated forwarder** → `zent.helpers` (`StoreEnv` / `TestEnv` / …). New apps: depend on [`adapters/zent`](../../adapters/zent/) and `@import("zmodu_zent")` (see [`docs/reference/ZENT.md`](../../docs/reference/ZENT.md) § Adapter) |

Path-dependent examples cannot `@import("../_shared/…")` — they symlink `db_link.zig` → here. Config: `zmodu.AppSettings`（可选仍 `addImport("env_settings", …)` 接本目录薄封装）。Full consumer guide: [`docs/guide/SQLX_DRIVERS.md`](../../docs/guide/SQLX_DRIVERS.md) · [`APP_CONFIG.md`](../../docs/guide/APP_CONFIG.md).
