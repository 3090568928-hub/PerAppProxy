# Changelog

All notable changes to PerAppProxy are documented in this file.

## v2.5.0 — 2026-12-31

- 新增双网卡自动容灾切换模块（`app/net-failover.ps1`、`app/net-failover-lib.ps1`、`app/install-net-failover.ps1`）：主以太网连续失败后自动调整路由跃点数切换至备用 WLAN/热点，并在专线探活确认主网恢复后自动回切；备用网卡断开时绕过冷却立即恢复，TUN 模式下自动跳过。
- 新增异步分级健康自愈与熔断状态机（`app/controller.ps1`、`app/mode-lib.ps1`、`app/modes.py`）：基于独立 Runspace 异步执行 Clash 9090 延迟探测（服务端 `2500ms` / 客户端 `5000ms` 超时分离），结合国内直连门禁（`223.5.5.5:443`）与 `NetworkAddressChanged` 事件防抖，支持 Tier1 清连接回退自动择优组、Tier2 重载冷却及 10 分钟熔断保护；手动重载与模式切换通过 `-ResetBreaker` 解除熔断。
- 新增零 Token 只读健康看门狗（`app/health_watchdog.py`）：覆盖控制器存活、计划任务加固、监听端口、存活节点数、自愈熔断状态、日志增量游标与残留系统代理 7 项检查；`--orca-precheck` 支持告警分级冷却（WARNING 240 分钟 / ALERT 30 分钟）、双次恢复防抖与升级即时唤醒。
- 新增计划任务防 72 小时终止加固脚本（`app/harden-task.ps1`，`setup-user.ps1` 自动调用）及 `restart.flag` 独立重启任务 `PerAppProxy-Restarter`；`uninstall.ps1` 同步清理新增计划任务。
- 升级 `app/gen_config.py`：`auto-best` 与 `auto_failover` URLTest 分组切换为 `1m` / `400ms` / `interrupt_exist_connections` 快速容灾并保持节点 tag 稳定；用户态模式启用 `state/cache.db` 持久化；新增严格校验 RFC1918 私网 IPv4 与保留端口冲突的可选局域网代理入口 `lan_proxy`；`PROXY_DOMAIN_SUFFIX` 补充 `orca.dev` 与 `onorca.dev`。
- 升级 `app/setup_profile.py` 与 `app/controller.ps1`：补充热更新进程通配符规则（`agy.exe*`、`*.old`、`Orca.exe*`）；`Start-PbGui` 按提权状态选择 `ProxyBridge_CLI.exe` 或 GUI 并在早退时自动回退。
- 新增离线单测 `tests/test_health_watchdog.py`、`tests/test_net_failover.ps1` 并纳入 GitHub Actions CI（`.github/workflows/ci.yml`），同步扩展 `tests/test_v23_python.py` 与 `tests/test_v23_ps.ps1`。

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
