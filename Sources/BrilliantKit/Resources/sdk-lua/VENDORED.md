# Vendored: brilliant_sdk Lua libraries

- Upstream: https://github.com/brilliantlabsAR/brilliant_sdk, `python/packages/brilliant_msg/src/brilliant_msg/lua/`
- Commit: `88255834e3fb1ea4848dfb4a13b9804460b472e1` (2026-12-10, `main`)
- Licence: BSD 3-Clause, Copyright (c) 2025 CitizenOneX. Text in `LICENSE` (copied from upstream).
- Changes: none. Every `.lua` file is byte for byte the upstream file. `Tools/sdk-lua/check.sh` proves it.
- Used by: `halo_app.lua` (`data`, `tap`, `camera`), `BrilliantMsg.uploadStdLuaLibs`, and Frame's program.

Re-vendor: copy upstream's `lua/*.lua` and `LICENSE` here, update the commit above and in
`THIRD_PARTY_NOTICES.md`, then run `Tools/sdk-lua/check.sh`.
