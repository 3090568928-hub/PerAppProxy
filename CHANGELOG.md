# Changelog

All notable changes to PerAppProxy are documented in this file.

## v2.4.1 — 2026-12-29

- Added GitHub Actions Windows offline CI workflow (`.github/workflows/ci.yml`) with `permissions: contents: read`, `timeout-minutes: 10`, Python 3.12 byte-compilation, Python unit tests, and PowerShell offline unit tests.
- Guarded `TestGenConfigTunIPv6Hardening.test_tun_config_passes_singbox_check` in `tests/test_v23_python.py` with `@unittest.skipUnless(os.path.exists(SINGBOX_EXE), ...)` so clean git checkouts without the bundled `app/sing-box.exe` binary pass CI while still validating generated TUN configs via PowerShell `Test-TunConfig`.

## v2.4.0 — 2026-12-29

- Added Hysteria2 (`hysteria2://` / `hy2://` and v2rayN `ConfigType=7`) support across all four modes (`perapp`, `tun`, `game`, `pure`), including SNI, ALPN, `insecure`, Salamander obfs, and `server_ports` hopping.
- Unified ProxyBridge CLI (`ProxyBridge_CLI.exe`) and GUI handling across controller, installer, uninstaller, `tun-lib.ps1`, and `ui_server.py`, plus custom tray/shortcut icons and cold-start watchdog `Save-ModeState` fixes.
- Added opt-in `allow_lan` (`false` by default, loopback-only `127.0.0.1` unless explicitly enabled outside `tun` mode).

## v2.3.1 — 2026-12-29

- Refined Web UI dark slate-blue `#151923` layout with non-wrapping header, dual-line live speed KPI, SVG sparkline, and signal bars.
- Verified offline `geosite-cn` / `geoip-cn` / `geosite-google` / `geosite-gfw` `.srs` smart-split routing rules.

## v2.3.0 — 2026-12-28

- Introduced mutually exclusive four-mode switching (`perapp`, `tun`, `game`, `pure`), elevated helper isolation to `%ProgramData%\PerAppProxy\run`, NTFS ACL hardening, reparse-point chain checks, CSRF protections, boot anomaly `recover`, and TUN IPv6/DNS anti-leak rules.
