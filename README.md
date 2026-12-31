# Windows 四模式互斥分流代理（PerAppProxy）

> 轻量、安全、零私人数据的 Windows 四模式互斥分流与进程级代理工具。

[![CI](https://github.com/3090568928-hub/PerAppProxy/actions/workflows/ci.yml/badge.svg)](https://github.com/3090568928-hub/PerAppProxy/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-475569)](LICENSE)

## 核心能力

- **四种互斥模式一键切换（`perapp` / `tun` / `game` / `pure`）**：日常分应用（不建 TUN 不改系统代理）、全域 TUN（`PerAppTun` 接管终端与非代理软件）、游戏·保AI（清 Wintun 恢复 ProxyBridge 并直连游戏进程）、游戏·零驱动（停止全部虚拟网卡与驱动，仅保留纯用户态 `127.0.0.1:18080/9090`）。
- **网络自动容灾切换（v2.5.0）**：独立双网卡守卫（`app\net-failover.ps1`）在主以太网连续探测失败时自动降低备用 WLAN/热点跃点数，并在专线探活确认主网恢复后回切原配置；TUN 模式下自动让位不改动路由。
- **异步分级自愈与看门狗冷却防抖（v2.5.0）**：控制器通过独立 Runspace 异步探测 `127.0.0.1:9090` 与国内直连门禁，结合 `NetworkAddressChanged` 防抖执行 Tier1 清连接切换自动择优与 Tier2 重载冷却及 10 分钟熔断；只读看门狗 `app\health_watchdog.py` 提供 7 项健康检查、日志增量游标与 WARNING/ALERT 分级冷却（`--orca-precheck`）。
- **计划任务加固与热更新进程通配符规则（v2.5.0）**：`app\harden-task.ps1` 将控制器任务设为无 72 小时超时、电池模式不断开且失败自动重启；`app\setup_profile.py` 预置 `agy.exe*` 与 `Orca.exe*` 通配符规则以兼容客户端原地热更新。
- **Hysteria2 全四模式与无窗口 CLI 托管**：原生解析 `hysteria2://` / `hy2://`、`vless://`、`trojan://`、`vmess://`、`ss://` 与 Base64 订阅；统一托管 `ProxyBridge_CLI.exe` / `ProxyBridge.exe`，`auto-best` 组支持 `1m` / `400ms` 快速切换与用户态 `state\cache.db` 持久化。
- **可选局域网智能分流网关（默认关闭）**：`config\routing.json` 默认 `"allow_lan": false` 严格回环；支持显式启用绑定 RFC1918 私网 IPv4 的 `lan_proxy` 入口，Clash API 固定绑定 `127.0.0.1:9090`。

## 快速开始

解压 `PerAppProxy-v2.5.0-Windows-x64.zip` 至固定目录（如 `D:\PerAppProxy`），勿在压缩包内直接运行：

```powershell
# 1. 双击 1-安装并启动.bat（首次提权部署驱动与 %ProgramFiles%\PerAppProxy，日常切换零 UAC）
# 2. 在控制台「管理节点」粘贴分享链接或只读同步本地 v2rayN 节点库并执行「双线体检」

# 命令行切换四模式（退出码 0 表示成功抵达目标模式且未回滚）
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\set-mode.ps1 -Mode perapp|tun|game|pure [-TimeoutSec 60]

# 只读健康巡检（健康退出 0，告警退出 2）
python -B .\app\health_watchdog.py --quiet-ok

# 可选：部署双网卡自动容灾计划任务（需管理员 PowerShell）
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\install-net-failover.ps1

# 完全卸载：双击 2-完全卸载.bat
```

若移动了文件夹路径，在新目录重新执行 `1-安装并启动.bat` 即可保留节点与开关并修复路径。请勿同时开启其他代理软件的 TUN 模式或 Windows 系统代理。

## 设计原则与安全边界

- **消除高权写低权目录**：提权助手 `app\tun\tun-helper.ps1` 结果固定写入管理员保护目录 `%ProgramData%\PerAppProxy\run\tun-result.json`，动作枚举严格白名单（`start | stop | restart | bare | restore | recover`），读入配置前逐级检查路径链 `ReparsePoint` / `LinkType`，安装期固化并回读校验 NTFS ACL。
- **CSRF 与回环防护**：Web UI 写接口校验 `Host`、`X-UI-Token`、拒绝 `Sec-Fetch-Site: cross-site` 并强制 `Origin` / `Referer` 同源同端口；`lan_proxy` 严禁绑定 `0.0.0.0`、回环或公网地址，且与 `local_port`、`9090`、`18099` 隔离。
- **异常自愈与防泄漏**：控制器启动首轮巡检孤儿 `PerAppTun` / 幽灵设备并幂等执行 `recover`；TUN 模式同时接管 IPv4/IPv6 路由，DNS 强制 `strategy: ipv4_only` 并拦截 `AAAA` 与 53 端口绕行。
- **开源组件致谢**：ProxyBridge v4.4.0（MIT）、sing-box v1.14.3（GPL-3.0）、Wintun、sing-geosite/geoip、Python 3.12 Embeddable（PSF）。

---

<details>
<summary>English Documentation</summary>

# PerAppProxy v2.5.0

**Repository:** <https://github.com/3090568928-hub/PerAppProxy>

A lightweight, privacy-clean Windows 10/11 (x64) proxy orchestrator featuring **four mutually exclusive routing modes** managed by a single state-machine daemon (`controller.ps1`):

| Mode | Name | Driver / NIC State | `sing-box` Core | Typical Use |
| :--- | :--- | :--- | :--- | :--- |
| `perapp` (default) | Per-App | ProxyBridge active, no Wintun | User-mode `127.0.0.1:18080/9090` | Daily browsing; selected apps proxied, LAN/games direct |
| `tun` | Full TUN | ProxyBridgeSvc stopped, Wintun (`PerAppTun`) up | Elevated (9 LAN CIDRs + CN rules direct) | Terminals, CLIs, and non-proxy-aware apps |
| `game` | Game (Keep AI) | Wintun & ghost PnP cleaned, ProxyBridgeSvc restored | User-mode `127.0.0.1:18080/9090` | Games forced direct while AI/chat tools stay online |
| `pure` | Game (Zero Driver) | Wintun cleaned and `ProxyBridge` / `ProxyBridgeSvc` stopped | User-mode `127.0.0.1:18080/9090` | Strict anti-cheat environments (zero WFP/drivers) |

## Highlights (v2.5.0)

- **Dual-NIC network failover** (`app\net-failover.ps1`, `net-failover-lib.ps1`, `install-net-failover.ps1`): switches route metrics from primary Ethernet to backup WLAN/hotspot on consecutive failures, verifies recovery via dedicated probe, restores immediately when backup drops, and skips automatically in `tun` mode.
- **Async tiered self-heal & circuit breaker**: off-thread Runspace probe (`2500ms` server / `5000ms` client timeout split), domestic connectivity gate (`223.5.5.5:443`), `NetworkAddressChanged` debouncing, Tier-1 connection flush + auto-group fallback, Tier-2 reload cooldown, and 10-minute circuit breaker.
- **Read-only health watchdog** (`app\health_watchdog.py`): 7 zero-token checks with incremental log cursors and `--orca-precheck` tiered cooldown (240m WARNING / 30m ALERT, 2-OK recovery hysteresis, immediate escalation).
- **Scheduled task hardening & wildcard app rules**: `app\harden-task.ps1` removes the 72h limit and battery termination; `setup_profile.py` includes `agy.exe*` and `Orca.exe*` wildcards for hot-updating clients.
- **Faster URLTest failover & persistent cache**: `auto-best` uses `1m` / `400ms` / `interrupt_exist_connections` with stable outbound tags, user-mode `state\cache.db`, and optional RFC1918-only `lan_proxy` inbound.

## CLI Usage

```powershell
# Switch modes
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\set-mode.ps1 -Mode perapp|tun|game|pure [-TimeoutSec 60]

# Read-only health check
python -B .\app\health_watchdog.py --quiet-ok

# Optional dual-NIC failover scheduled task (Admin PowerShell)
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\install-net-failover.ps1
```

## Security Hardening

- Elevated helper (`app\tun\tun-helper.ps1`) writes results strictly to `%ProgramData%\PerAppProxy\run\tun-result.json` with verified NTFS ACLs, action allowlisting (`start|stop|restart|bare|restore|recover`), and full-chain symlink/junction checks.
- Web UI enforces `Host`, `X-UI-Token`, `Sec-Fetch-Site`, and same-origin/same-port `Origin`/`Referer` validation on all `POST` endpoints.
- Startup anomaly scan executes idempotent `recover` after crashes or power loss.
- TUN mode captures IPv4 (`198.18.0.1/30`) and IPv6 (`fdfe:dcba:9876::1/126`), enforces `ipv4_only` DNS, blocks `AAAA`, and prevents port-53 leaks.

## Uninstall

Run `2-完全卸载.bat` as administrator to remove scheduled tasks (`PerAppProxy-Tun`, `PerAppProxy-Controller`, `PerAppProxy-Restarter`, `PerAppProxy-NetFailover`), `%ProgramFiles%\PerAppProxy`, `%ProgramData%\PerAppProxy`, ProxyBridge/WinDivert services, autostart entries, and shortcuts.

## Acknowledgements & License

Bundles/integrates ProxyBridge v4.4.0 (MIT), sing-box v1.14.3 (GPL-3.0), Wintun, sing-geosite/geoip rule sets, and Python 3.12 Embeddable (PSF). Project code released under the [MIT License](LICENSE).

</details>
