# Windows 四模式互斥分流代理（PerAppProxy）

> 轻量、安全、零私人数据的 Windows 四模式互斥分流与进程级代理工具。

[![CI](https://github.com/3090568928-hub/PerAppProxy/actions/workflows/ci.yml/badge.svg)](https://github.com/3090568928-hub/PerAppProxy/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-475569)](LICENSE)

## 核心能力

- **四种互斥模式一键切换（`perapp` / `tun` / `game` / `pure`）**：日常分应用（不建 TUN 不改系统代理）、全域 TUN（`PerAppTun` 接管终端与非代理软件）、游戏·保AI（清 Wintun 恢复 ProxyBridge 并直连游戏进程）、游戏·零驱动（停止全部虚拟网卡与驱动，仅保留纯用户态 `127.0.0.1:18080/9090`）。
- **Hysteria2 全四模式与无窗口 CLI 托管**：原生解析 `hysteria2://` / `hy2://`、`vless://`、`trojan://`、`vmess://`、`ss://` 与 Base64 订阅（含 SNI、ALPN、Salamander 混淆与端口跳跃）；统一托管 `ProxyBridge_CLI.exe` / `ProxyBridge.exe` 并移除重复开机项与托盘图标。
- **开箱即用、零环境依赖**：[Releases 最新版](https://github.com/3090568928-hub/PerAppProxy/releases/latest) `PerAppProxy-v2.4.0-Windows-x64.zip` 内置 Python 3.12 Embeddable、`sing-box 1.14.3`、`wintun.dll`、离线 `.srs` 分流规则集与 `ProxyBridge 4.4.0`。
- **可选局域网智能分流网关（默认关闭）**：`config\routing.json` 默认 `"allow_lan": false` 严格回环；Clash API 固定绑定 `127.0.0.1:9090`。

## 快速开始

解压 `PerAppProxy-v2.4.0-Windows-x64.zip` 至固定目录（如 `D:\PerAppProxy`），勿在压缩包内直接运行：

```powershell
# 1. 双击 1-安装并启动.bat（首次提权部署驱动与 %ProgramFiles%\PerAppProxy，日常切换零 UAC）
# 2. 在控制台「管理节点」粘贴分享链接或只读同步本地 v2rayN 节点库并执行「双线体检」

# 命令行切换四模式（退出码 0 表示成功抵达目标模式且未回滚）
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\set-mode.ps1 -Mode perapp|tun|game|pure [-TimeoutSec 60]

# 完全卸载：双击 2-完全卸载.bat
```

若移动了文件夹路径，在新目录重新执行 `1-安装并启动.bat` 即可保留节点与开关并修复路径。请勿同时开启其他代理软件的 TUN 模式或 Windows 系统代理。

## 设计原则与安全边界

- **消除高权写低权目录**：提权助手 `app\tun\tun-helper.ps1` 结果固定写入管理员保护目录 `%ProgramData%\PerAppProxy\run\tun-result.json`，动作枚举严格白名单（`start | stop | restart | bare | restore | recover`），读入配置前逐级检查路径链 `ReparsePoint` / `LinkType`，安装期固化并回读校验 NTFS ACL。
- **CSRF 与回环防护**：Web UI 写接口校验 `Host`、`X-UI-Token`、拒绝 `Sec-Fetch-Site: cross-site` 并强制 `Origin` / `Referer` 同源同端口。
- **异常自愈与防泄漏**：控制器启动首轮巡检孤儿 `PerAppTun` / 幽灵设备并幂等执行 `recover`；TUN 模式同时接管 IPv4/IPv6 路由，DNS 强制 `strategy: ipv4_only` 并拦截 `AAAA` 与 53 端口绕行。
- **开源组件致谢**：ProxyBridge v4.4.0（MIT）、sing-box v1.14.3（GPL-3.0）、Wintun、sing-geosite/geoip、Python 3.12 Embeddable（PSF）。

---

<details>
<summary>English Documentation</summary>

# PerAppProxy v2.4.0

**Repository:** <https://github.com/3090568928-hub/PerAppProxy>

A lightweight, privacy-clean Windows 10/11 (x64) proxy orchestrator featuring **four mutually exclusive routing modes** managed by a single state-machine daemon (`controller.ps1`):

| Mode | Name | Driver / NIC State | `sing-box` Core | Typical Use |
| :--- | :--- | :--- | :--- | :--- |
| `perapp` (default) | Per-App | ProxyBridge active, no Wintun | User-mode `127.0.0.1:18080/9090` | Daily browsing; selected apps proxied, LAN/games direct |
| `tun` | Full TUN | ProxyBridgeSvc stopped, Wintun (`PerAppTun`) up | Elevated (9 LAN CIDRs + CN rules direct) | Terminals, CLIs, and non-proxy-aware apps |
| `game` | Game (Keep AI) | Wintun & ghost PnP cleaned, ProxyBridgeSvc restored | User-mode `127.0.0.1:18080/9090` | Games forced direct while AI/chat tools stay online |
| `pure` | Game (Zero Driver) | Wintun cleaned and `ProxyBridge` / `ProxyBridgeSvc` stopped | User-mode `127.0.0.1:18080/9090` | Strict anti-cheat environments (zero WFP/drivers) |

## Highlights (v2.4.0)

- **Full Hysteria2 support** across all 4 modes (`hysteria2://` / `hy2://`, Base64 subscriptions, v2rayN `ConfigType=7`, SNI, ALPN, `insecure`, Salamander obfs, port hopping).
- **Windowless `ProxyBridge_CLI.exe` integration** with unified lifecycle management, duplicate autostart removal, custom shield tray icons, and `Hide-PbTrayIcon`.
- **Optional LAN gateway** (`"allow_lan": false` by default in `config\routing.json`; Clash API always bound to `127.0.0.1:9090`).
- **All-in-one release zip**: Download `PerAppProxy-v2.4.0-Windows-x64.zip` from [Releases](https://github.com/3090568928-hub/PerAppProxy/releases/latest) (bundles Python 3.12 Embeddable, `sing-box 1.14.3`, `wintun.dll`, offline `.srs` rule sets, and `ProxyBridge 4.4.0`).

## CLI Mode Switching

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\set-mode.ps1 -Mode perapp|tun|game|pure [-TimeoutSec 60]
```

## Emergency Recovery (Admin PowerShell)

```powershell
Get-Process sing-box -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$env:ProgramFiles\PerAppProxy\*" -or -not $_.Path } | Stop-Process -Force
Set-Service ProxyBridgeSvc -StartupType Automatic; Start-Service ProxyBridgeSvc
Set-Content ".\config\modes.json" '{"version":1,"mode":"perapp"}' -Encoding ascii
New-Item ".\state\restart.flag" -Force | Out-Null
```

## Security Hardening

- Elevated helper (`app\tun\tun-helper.ps1`) writes results strictly to `%ProgramData%\PerAppProxy\run\tun-result.json` with verified NTFS ACLs, action allowlisting (`start|stop|restart|bare|restore|recover`), and full-chain symlink/junction checks.
- Web UI enforces `Host`, `X-UI-Token`, `Sec-Fetch-Site`, and same-origin/same-port `Origin`/`Referer` validation on all `POST` endpoints.
- Startup anomaly scan executes idempotent `recover` after crashes or power loss.
- TUN mode captures IPv4 (`198.18.0.1/30`) and IPv6 (`fdfe:dcba:9876::1/126`), enforces `ipv4_only` DNS, blocks `AAAA`, and prevents port-53 leaks.

## Uninstall

Run `2-完全卸载.bat` as administrator to remove scheduled tasks, `%ProgramFiles%\PerAppProxy`, `%ProgramData%\PerAppProxy`, ProxyBridge/WinDivert services, autostart entries, and shortcuts.

## Acknowledgements & License

Bundles/integrates ProxyBridge v4.4.0 (MIT), sing-box v1.14.3 (GPL-3.0), Wintun, sing-geosite/geoip rule sets, and Python 3.12 Embeddable (PSF). Project code released under the [MIT License](LICENSE).

</details>
