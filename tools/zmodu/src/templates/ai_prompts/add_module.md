# Add a new module to this project

## Task
Create a new zmodu module. Follow `AGENTS.md`.

## Files (`src/modules/<name>/`)
- `module.zig` — `info` + `init`/`deinit`
- `model.zig` — row shapes, no SQL
- `persistence.zig` — parameterized SQL
- `service.zig` — business logic
- `api.zig` — `pub const routes` + handlers; no SQL
- `events.zig` — optional EventBus types

Cross-module imports only `service.zig` / `api.zig` / `model.zig` / `events.zig`. List the other module in `info.dependencies`.

## Steps
1. Prefer `zmodu module <name>` (from a temp dir if you are inside the framework repo)
2. Wire persistence → service → api in `src/main.zig`
3. Mount with `Router.mountAll` / `admin.mount`
4. Run `zig build test`, then `zmodu doctor` and `zmodu harden`
