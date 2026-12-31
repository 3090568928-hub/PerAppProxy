# PerAppProxy — Windows 四模式互斥分流代理

> 面向 Windows 10/11 (x64) 的轻量级四模式互斥分流与进程级代理编排工具，在进程分流、全域 TUN 与严格反作弊游戏环境之间实现单机零冲突切换，内置运行时依赖并采用纵深安全隔离。

[![CI](https://github.com/3090568928-hub/PerAppProxy/actions/workflows/ci.yml/badge.svg)](https://github.com/3090568928-hub/PerAppProxy/actions/workflows/ci.yml)
[![Release](https://img.shields.io/badge/release-v2.5.0-2563eb)](CHANGELOG.md)
[![Platform](https://img.shields.io/badge/platform-Windows%2010%2F11%20x64-0f766e)](README.md)
[![License: MIT](https://img.shields.io/badge/license-MIT-475569)](LICENSE)

PerAppProxy 通过单实例状态机守护进程（`app/controller.ps1`）统一调度 ProxyBridge 进程级透明分流、sing-box 用户态核心与提权 Wintun 虚拟网卡，消除多代理工具并发修改路由导致的断网、反作弊误报与残留驱动问题。项目不包含任何预设账号、节点或私人路径；发布包内置免安装 Python 3.12、`sing-box`、`wintun.dll` 与离线 `.srs` 分流规则集，支持开箱部署。v2.5.0 进一步引入双网卡自动容灾、异步分级健康自愈与熔断、零 Token 只读看门狗及计划任务防终止加固。

## 目录导航

- [系统架构](#系统架构)
- [四模式互斥对照](#四模式互斥对照)
- [核心功能详解](#核心功能详解)
  - [多协议节点与离线智能分流](#多协议节点与离线智能分流)
  - [双网卡自动容灾切换（v2.5.0）](#双网卡自动容灾切换v250)
  - [异步分级健康自愈与熔断保护（v2.5.0）](#异步分级健康自愈与熔断保护v250)
  - [零 Token 只读健康看门狗（v2.5.0）](#零-token-只读健康看门狗v250)
  - [计划任务加固与热更新通配符规则（v2.5.0）](#计划任务加固与热更新通配符规则v250)
  - [Web 控制面板与可选局域网网关](#web-控制面板与可选局域网网关)
- [安装、配置与命令行速查](#安装配置与命令行速查)
- [纵深安全架构与隔离边界](#纵深安全架构与隔离边界)
- [项目目录结构](#项目目录结构)
- [离线测试与验证](#离线测试与验证)
- [常见问题与排障](#常见问题与排障)
- [开源组件致谢与许可证](#开源组件致谢与许可证)
- [English Documentation](#english-documentation)

---

## 系统架构

```mermaid
flowchart TB
    subgraph Entry["控制入口"]
        UI["Web 控制台 (127.0.0.1:18099)"]
        CLI["命令行 (app/set-mode.ps1)"]
    end

    subgraph Control["控制平面"]
        CTRL["单实例控制器状态机 (app/controller.ps1 + mode-lib.ps1)"]
    end

    subgraph Engines["四模式互斥引擎"]
        PB["ProxyBridge_CLI / ProxyBridge (perapp / game)"]
        USERCORE["sing-box 用户态核心 (127.0.0.1:18080 / 9090)"]
        TUN["提权助手 (app/tun/tun-helper.ps1) + PerAppTun (tun)"]
        PURE["零驱动纯净态 (pure: 停驱动与虚拟网卡, 仅留 18080/9090)"]
    end

    subgraph Ops["外围容灾与运维守护"]
        NF["双网卡自动容灾 (app/net-failover.ps1)"]
        WD["零 Token 只读看门狗 (app/health_watchdog.py)"]
        TASK["计划任务加固与重启接力 (harden-task.ps1 / PerAppProxy-Restarter)"]
    end

    UI -->|"状态请求 / CSRF 校验"| CTRL
    CLI -->|"模式切换请求"| CTRL
    CTRL -->|"perapp / game"| PB
    CTRL -->|"perapp / game / pure"| USERCORE
    CTRL -->|"tun / bare / recover"| TUN
    CTRL -->|"pure 清理驱动"| PURE
    TASK -->|"守护与独立重启"| CTRL
    NF -->|"监控非 TUN 模式路由跃点"| USERCORE
    WD -.->|"只读巡检 7 项指标"| CTRL
    WD -.->|"探测 18080 / 9090 / 34010"| USERCORE
```

所有模式切换均由控制器串行化执行并在切换前进行前置条件检查；一旦驱动清理、服务恢复或健康校验失败，状态机会自动回滚至原安全模式并记录非空闲阶段事件。

---

## 四模式互斥对照

| 模式标识 | 界面名称 | 驱动 / 虚拟网卡状态 | `sing-box` 运行态与端口 | 适用场景 | 回滚与守护特性 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `perapp`（默认） | **分应用** | ProxyBridge 运行（中继 `127.0.0.1:34010`），无 Wintun | 用户态 `127.0.0.1:18080` / `9090` | 日常主力；仅代理勾选进程，国内与局域网直连 | 切换失败自动回滚；支持异步 Tier1/Tier2 自愈与双网卡容灾 |
| `tun` | **全域 TUN** | 停止 `ProxyBridgeSvc`，启用 `PerAppTun` 虚拟网卡 | 提权运行 `127.0.0.1:18080` / `9090`，接管 IPv4/IPv6 | 命令行终端、不支持代理设置的桌面应用 | 仅执行 Tier1 不重载提权内核；`net-failover` 自动让位；游戏守护可自动切至 `game` |
| `game` | **游戏·保AI** | 清理 Wintun 与幽灵 PnP 设备，恢复 `ProxyBridgeSvc` | 用户态 `127.0.0.1:18080` / `9090` | 游戏进程强制直连，同时保持 AI 与聊天工具在线 | 若由游戏自动守护触发，退出宽限期后可提示或自动切回 `tun` |
| `pure` | **游戏·零驱动** | 清理 Wintun/PnP **并停止** `ProxyBridge` 与 `ProxyBridgeSvc`（`Manual+Stopped`） | 保留纯用户态无驱动 `127.0.0.1:18080` / `9090` | 极严反作弊环境（零 WFP / 零虚拟网卡），仍可显式配置代理端口 | 看门狗禁止自动拉起 GUI，发现残留驱动进程自动清理 |

---

## 核心功能详解

### 多协议节点与离线智能分流

- **五协议与多源导入**：`app/gen_config.py` 原生解析 `hysteria2://` / `hy2://`（支持 SNI、ALPN、`insecure`、Salamander 混淆与 `server_ports` 端口跳跃）、`vless://`、`trojan://`、`vmess://`、`ss://`，兼容 Base64 订阅列表以及本地 v2rayN `guiConfigs\guiNDB.db` 只读同步（含 Hysteria2 `ConfigType=7`）。
- **离线 `.srs` 智能规则集**：仓库内置 `geosite-google.srs`、`geosite-gfw.srs`、`geosite-cn.srs`、`geoip-cn.srs` 四组二进制规则集，启动期零外网下载；同时维护内置直连与代理域名后缀（`PROXY_DOMAIN_SUFFIX` 已包含 `orca.dev` 与 `onorca.dev`）。
- **快速故障切换与稳定缓存**：`auto-best` 与 `auto_failover` URLTest 分组采用 `interval: "1m"`、`tolerance: 400`、`idle_timeout: "30m"` 与 `interrupt_exist_connections: true` 参数；节点出站 tag 按固定顺序稳定生成，并在用户态模式启用 `state/cache.db` 持久化，避免重载后选择器指向错位。

### 双网卡自动容灾切换（v2.5.0）

由 `app/net-failover.ps1`、`app/net-failover-lib.ps1` 与 `app/install-net-failover.ps1` 构成（计划任务名 `PerAppProxy-NetFailover`，以 `NT AUTHORITY\SYSTEM` + `RunLevel=Highest` 运行）：

- **常态探测与切换**：默认每 `10` 秒探测默认出网连通性（`223.5.5.5:443` 与 `119.29.29.29:53`，超时 `1500ms`）。主以太网连续 `2` 次失败且不在 `30` 秒冷却期内时，将备用 WLAN/热点接口跃点数设为 `EthMetric - 2`；当主以太网跃点数 `<= 2` 时，自动将以太网抬升至 `10`、备用 WLAN 设为 `3`。切换后立即复验连通性，若失败则即刻回退并进入 `60` 秒回退冷却。
- **专线探活与安全回切**：处于 `wlan_failover` 状态时每 `30` 秒在以太网接口临时挂载指向 `119.29.29.29/32` 的专线路由探活 `53` 端口（用后在 `finally` 块移除）；连续 `2` 次确认恢复且过冷却期后还原原跃点与 `AutomaticMetric`。
- **即时保护与模式让位**：当用户关闭热点或断开 WLAN 时绕过冷却立即恢复以太网配置；当代理处于 `tun` 模式时状态机直接返回 `skip (tun_mode)`，不干预虚拟网卡路由。

### 异步分级健康自愈与熔断保护（v2.5.0）

控制器（`app/controller.ps1` + `app/mode-lib.ps1` + `app/modes.py`）内置非阻塞健康自愈状态机：

- **独立 Runspace 异步探针**：后台 Runspace 绕过系统代理请求 `http://127.0.0.1:9090/proxies/proxy/delay`，采用服务端 `timeout=2500` ms 与客户端 `Timeout=5000` ms 超时分离，杜绝阻塞托盘消息循环。
- **国内直连门禁与网络变更防抖**：在 `perapp` 模式下探针失败时会追加探测 `223.5.5.5:443` 以区分本地断网与代理异常，避免物理断网触发无意义重载；`PapNetChangeWatcher` 订阅 `NetworkAddressChanged` 事件，经防抖后触发快速重探。
- **分级处置与熔断**：默认启动宽限期 `60` 秒、常态探测间隔 `30` 秒、异常快速重探间隔 `5` 秒。连续失败 `3` 次执行 **Tier1**（清理现存连接并回退至 `auto-best` / `auto-all` 自动择优组）；经过 `15` 秒验证冷却后若再连续失败 `2` 次则执行 **Tier2** 内核重载，受 `120` 秒重载冷却及 `10` 分钟内最多 `3` 次上限约束，超限后进入 `breaker_open` 熔断状态（默认 `600` 秒）。
- **边界保护与手动复位**：`tun` 模式仅执行 Tier1，绝不重载提权内核；手动切换模式或手动重载会通过 `-ResetBreaker` 清除熔断并重置计数器。所有参数均可在 `config/modes.json` 的可选 `self_heal` 对象中覆盖，并由 `modes.py` 执行整数上下界校验。

### 零 Token 只读健康看门狗（v2.5.0）

`app/health_watchdog.py` 基于纯 Python 3 标准库编写，零外部依赖、不读取或输出任何凭据，单次执行完成 7 项检查：

| 检查项 | 巡检内容 | 告警码与级别 | 可选自动修复 |
| :--- | :--- | :--- | :--- |
| `controller` | 核验 `state/controller.pid` 与 `controller.ps1` 命令行存活（手动停止时跳过） | `controller_down` (`ALERT`) | `--heal-controller`（调起计划任务） |
| `scheduled_task` | 检查 `PerAppProxy-Controller` 的 `ExecutionTimeLimit=PT0S`、`StopIfGoingOnBatteries=False`、`RestartCount>0` | `task_not_hardened` (`WARNING`) | 运行 `app/harden-task.ps1` |
| `ports` | TCP 探活 `127.0.0.1:18080`（或 `local_port`）、`9090`；`perapp`/`game` 追加 `34010`；非 `tun` 开启 `lan_proxy` 追加局域网监听端口 | `port_down` (`ALERT`) | — |
| `clash_nodes` | 探测 `auto-best`/`auto-all`（或多协议节点回退）延迟；0 活节点自动复测一次防瞬抖 | `clash_api_unreachable` (`ALERT`) / `low_alive_nodes` (`ALERT` 或 `WARNING`) | — |
| `self_heal` | 检查 `state/status.json` 中自愈状态机是否处于 `breaker_open` | `self_heal_breaker_open` (`ALERT`) | 手动重载/切换模式复位 |
| `logs` | 基于 `state/watchdog_cursor.json` 增量扫描 `logs/core.log` 与 `%ProgramData%\PerAppProxy\logs\core-tun.log` 中的 `write handshake failure`（文件截断自动重置游标） | `core_log_handshake_failure` (`ALERT`) | — |
| `system_proxy` | 检测 Windows 系统代理是否开启且误指本机未监听端口 | `stale_system_proxy` (`ALERT`) | `--clean-stale-proxy` |

- **退出码与预检冷却**：标准模式下全部健康退出 `0`、任一告警退出 `2`。启用 `--orca-precheck` 后切换为唤醒适配器语义：仅在出现新告警或告警升级时退出 `0` 并打印摘要，健康或冷却期内退出 `1`；状态持久化于 `state/watchdog_precheck_state.json`，默认 `WARNING` 冷却 `240` 分钟、`ALERT` 冷却 `30` 分钟、连续 `2` 次健康检查清零防抖、从 `WARNING` 升级至 `ALERT` 时立即唤醒。
- **常用参数**：`--root`、`--tun-home`、`--quiet-ok`、`--json`、`--min-alive-nodes`（默认 `2`）、`--heal-controller`、`--clean-stale-proxy`、`--no-cursor-write`、`--orca-precheck`、`--cooldown-min`、`--warning-cooldown-min`。

### 计划任务加固与热更新通配符规则（v2.5.0）

- **控制器任务加固（`app/harden-task.ps1`）**：由 `app/setup-user.ps1` 自动调用，将 `PerAppProxy-Controller` 配置为 `ExecutionTimeLimit=PT0S`（解除 Windows 默认 72 小时终止限制）、`DisallowStartIfOnBatteries=False`、`StopIfGoingOnBatteries=False`、`RestartCount=999`、`RestartInterval=PT1M`、`MultipleInstances=IgnoreNew`，支持 `-CheckOnly` 与 `-DryRun`（在无该任务的 CI 环境中安全返回 `task_not_found` 且退出 `0`）。
- **独立重启任务**：`state/restart.flag` 触发后通过 `PerAppProxy-Restarter` 安全接力重启控制器，避免进程自杀失联。
- **热更新通配符与 CLI/GUI 智能切换**：`app/setup_profile.py` 预置 `agy.exe*`、`*.old`、`Orca.exe*` 通配符规则，避免客户端原地升级或重命名导致分流失效；`Start-PbGui` 根据当前是否提权选择无窗口 `ProxyBridge_CLI.exe` 或最小化 `ProxyBridge.exe`，并在进程异常早退时自动回退。

### Web 控制面板与可选局域网网关

深岩蓝灰（`#151923`）控制面板默认监听 `127.0.0.1:18099`，通过独立 Edge `--app=` 配置目录（`state/edge-ui-profile`）运行，双层探活 `/api/health` 并过滤资源管理器窗口标题以防单实例误判。面板涵盖四模式切换、分应用开关、已安装/运行程序自动发现、节点管理与并发测速、实时速率曲线、双线体检与游戏自动守护。

| 类型 | 本机 API 端点 | 用途 |
| :--- | :--- | :--- |
| 只读 `GET` | `/api/health`, `/api/mode`, `/api/overview`, `/api/nodes`, `/api/nodes/config`, `/api/apps`, `/api/apps/discover`, `/api/connections`, `/api/logs`, `/api/icon/<slug>` | 健康状态、模式/总览、节点与配置读取、应用清单与自动发现、连接、日志及进程图标 |
| 写操作 `POST` | `/api/ping`, `/api/nodes/config`, `/api/nodes/select`, `/api/nodes/test`, `/api/mode`, `/api/mode/guard`, `/api/apps/toggle`, `/api/apps/add`, `/api/apps/remove`, `/api/diag`, `/api/rules/open-proxybridge`, `/api/connections/close`, `/api/core/reload`, `/api/core/toggle` | 心跳保活、节点保存/切换/测速、四模式与游戏守护、规则增删启停、双线体检、连接清理与核心重载启停 |

**可选局域网网关（默认全部关闭，仅非 `tun` 模式生效，Clash API 固定绑定 `127.0.0.1:9090`）**：

- `allow_lan`：设为 `true` 时主混合入口改绑 `0.0.0.0`（建议配合 Windows 防火墙仅放行内网网段，如 `192.168.x.0/24`）。
- `lan_proxy_enabled` / `lan_proxy_listen` / `lan_proxy_port`（v2.5.0 推荐）：在保持主入口回环 `127.0.0.1:18080` 的前提下额外开放独立局域网入口，严格校验 `lan_proxy_listen` 必须为明确 RFC1918 私网 IPv4（禁止 `0.0.0.0`、回环及公网地址），端口范围 `1024–65535` 且禁止与 `local_port`、`9090`、`18099` 冲突。

---

## 安装、配置与命令行速查

### 安装与升级

1. 将发布包解压至长期不移动的固定目录（推荐 `D:\PerAppProxy` 或 `C:\PerAppProxy`），勿在压缩包内直接运行。
2. 双击 **`1-安装并启动.bat`**，在 UAC 提示中确认授权。首次安装将部署 `ProxyBridge` 驱动、`%ProgramFiles%\PerAppProxy` 与 `%ProgramData%\PerAppProxy` 提权保护目录，并自动加固计划任务；日常切换四模式无需再次提权。
3. 桌面将创建 **「PerAppProxy 控制台」** 与 **「ProxyBridge 分应用规则」** 快捷方式（亦可双击根目录 **`打开控制台.bat`**）。
4. 升级旧版本时直接覆盖解压并重新运行一次 **`1-安装并启动.bat`**，原有 `config/nodes.txt`、`config/routing.json` 与分应用开关会自动保留。移动目录后同样重跑一次即可修复路径。
5. 完全卸载：双击 **`2-完全卸载.bat`**，自动停止并移除全部 4 个计划任务（`PerAppProxy-Tun`、`PerAppProxy-Controller`、`PerAppProxy-Restarter`、`PerAppProxy-NetFailover`）、程序与保护目录、ProxyBridge/WinDivert 服务及快捷方式。

### 配置文件说明

- **`config/nodes.txt`**：每行一条节点分享链接（支持 `vless://`、`trojan://`、`vmess://`、`ss://`、`hysteria2://`、`hy2://`）或 Base64 编码订阅，`#` 开头为注释。
- **`config/routing.json`**：核心路由与监听配置。默认如下：

```json
{
  "enabled": true,
  "node_id": "",
  "auto_failover": false,
  "selector_mode": true,
  "v2rayN_dir": "",
  "local_port": 18080,
  "clash_port": 9090,
  "allow_lan": false
}
```

如需独立开放局域网混合代理入口，可追加（将 `<本机局域网IPv4>` 替换为本机真实私网地址，如 `192.168.x.x`）：

```json
{
  "lan_proxy_enabled": true,
  "lan_proxy_listen": "<本机局域网IPv4>",
  "lan_proxy_port": 18088
}
```

- **`config/modes.json`**：独立保存四模式状态（避免覆盖 `routing.json`），含 `version`、`mode`、`game_guard`（`enabled`、`restore: "notify"|"auto"`、`exit_grace_sec`、`processes`）、`tun`（`strict_route`、`direct_processes_extra`）以及可选 `self_heal` 覆盖项（如 `probe_interval_sec`、`fail_threshold`、`reload_cooldown_sec`、`max_reloads_per_10m`、`breaker_cooldown_sec` 等）。

### 命令行速查

```powershell
# 1) 四模式互斥切换（成功抵达目标模式且未回滚返回退出码 0）
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\set-mode.ps1 -Mode perapp -TimeoutSec 60
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\set-mode.ps1 -Mode tun|game|pure

# 2) 只读健康看门狗（标准模式：健康 0 / 告警 2）
python -B .\app\health_watchdog.py --quiet-ok
python -B .\app\health_watchdog.py --json --min-alive-nodes 2
python -B .\app\health_watchdog.py --orca-precheck --cooldown-min 30 --warning-cooldown-min 240

# 3) 双网卡自动容灾（演练 / 状态检查 / 管理员安装与卸载 / 手动恢复）
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\net-failover.ps1 -DryRun
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\net-failover.ps1 -CheckOnly
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\install-net-failover.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\install-net-failover.ps1 -CheckOnly
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\install-net-failover.ps1 -Uninstall
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\net-failover.ps1 -Restore

# 4) 控制器计划任务加固检查与演练
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\harden-task.ps1 -CheckOnly
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\harden-task.ps1 -DryRun
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\harden-task.ps1
```

---

## 纵深安全架构与隔离边界

- **高权写低权目录隔离**：提权助手 `app/tun/tun-helper.ps1` 仅信任管理员保护目录 `%ProgramData%\PerAppProxy\install.json`，结果固定写入 `%ProgramData%\PerAppProxy\run\tun-result.json`（SYSTEM/Administrators 完全控制、Users 只读），安装期固化并回读校验 NTFS ACL。
- **动作白名单与重解析点校验**：提权助手仅接受 `start | stop | restart | bare | restore | recover` 六类白名单动作；读取用户目录配置与 `.srs` 规则集前逐级检查路径链 `ReparsePoint` / `LinkType`，阻止符号链接或 Junction 越界替换。
- **Web 控制面防跨站**：所有 `POST` 写接口校验本机 `Host`（`127.0.0.1` / `localhost`）、随机 `X-UI-Token`，直接拒绝 `Sec-Fetch-Site: cross-site` 并强制 `Origin` / `Referer` 同源同端口。
- **断电开机幂等自愈**：控制器启动首轮巡检孤儿 `PerAppTun` 网卡、Wintun 幽灵 PnP 设备、僵尸提权内核、`ProxyBridgeSvc` 状态卡死及过渡中断标记，仅存在异常时调用 `recover` 幂等恢复至安全的 `perapp` 模式。
- **TUN IPv4/IPv6 与 DNS 防泄漏**：同时接管 IPv4（`198.18.0.1/30`）与 IPv6（`fdfe:dcba:9876::1/126`），排除 9 条局域网/本地保留网段，DNS 强制 `strategy: ipv4_only` 并拦截 `AAAA` 查询，劫持 `protocol: dns` 与端口 `53`，对公网 IPv6 执行 `reject`。

---

## 项目目录结构

```text
PerAppProxy/
├── .github/workflows/ci.yml      # GitHub Actions Windows 离线 CI 流水线
├── 1-安装并启动.bat              # 一键提权安装、部署与启动入口
├── 2-完全卸载.bat                # 一键停止服务、卸载驱动与清理计划任务
├── 打开控制台.bat                # 快速拉起 Web 控制面板
├── CHANGELOG.md                  # 版本变更记录
├── LICENSE                       # MIT 许可证
├── README.md                     # 项目首页文档
├── 使用说明.md / 使用说明.html   # 中文操作手册
├── app/
│   ├── controller.ps1            # 单实例四模式控制器与异步分级自愈状态机
│   ├── mode-lib.ps1              # 纯函数状态机、不变量检查、启动规格与自愈逻辑
│   ├── modes.py                  # modes.json 校验与 self_heal 边界归一化
│   ├── gen_config.py             # 多协议解析、离线 .srs 规则、lan_proxy 与配置生成
│   ├── setup_profile.py          # 分应用规则与 ProxyBridge 通配符配置生成
│   ├── ui_server.py              # 本地回环 Web API 服务与 CSRF 防线
│   ├── ui/                       # 深岩蓝灰 Web 界面与三态托盘/快捷方式图标
│   ├── health_watchdog.py        # 零 Token 只读 7 项健康看门狗
│   ├── net-failover.ps1          # 双网卡自动容灾守护脚本
│   ├── net-failover-lib.ps1      # 双网卡容灾纯状态机辅助库
│   ├── install-net-failover.ps1  # 双网卡容灾 SYSTEM 计划任务注册/核查/卸载
│   ├── harden-task.ps1           # 控制器计划任务防 72h 终止与断电保护加固
│   ├── set-mode.ps1              # 四模式命令行切换入口
│   ├── setup-elevated.ps1        # 提权安装与 NTFS ACL 固化
│   ├── setup-user.ps1            # 用户态安装、任务注册与自动加固
│   ├── uninstall.ps1             # 完整卸载清理脚本
│   └── tun/
│       ├── tun-helper.ps1        # 提权 TUN 助手（白名单与结果隔离）
│       ├── tun-lib.ps1           # Wintun/PnP 清理、配置校验与 recover 库
│       └── run-tun-helper.vbs    # 无窗口提权助手启动器
├── config/
│   ├── nodes.txt                 # 节点分享链接清单（空模板，无私人数据）
│   ├── routing.json              # 默认路由与回环端口配置
│   └── rules/*.srs               # 内置离线分流规则集（4 个 .srs 文件）
└── tests/
    ├── test_v23_python.py        # 核心、Hysteria2、CSRF、lan_proxy 与 v2.5 测试
    ├── test_health_watchdog.py   # 健康看门狗 7 项检查与预检冷却测试
    ├── test_v23_ps.ps1           # 状态机、回滚、recover、自愈与任务加固测试
    └── test_net_failover.ps1     # 双网卡容灾状态机、边界跃点与干跑测试
```

---

## 离线测试与验证

CI（`.github/workflows/ci.yml`）在 `windows-latest` Python 3.12 环境下零外部依赖运行语法编译与 4 套离线测试套件（共 **200** 项检查）：

```powershell
python -B -m compileall -q app tests
python -B tests/test_v23_python.py -v
python -B tests/test_health_watchdog.py -v
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/test_v23_ps.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/test_net_failover.ps1
```

| 套件 | 数量 | 核心覆盖范围 |
| :--- | :--- | :--- |
| `tests/test_v23_python.py` | 60 项 | 四模式配置、Hysteria2/五协议、TUN IPv6 防泄漏、UI CSRF、`allow_lan`/`lan_proxy`、`self_heal` 与通配符规则（无 `sing-box.exe` 二进制时自动跳过 1 项内核校验用例） |
| `tests/test_health_watchdog.py` | 13 项 | 全部 7 项巡检逻辑、日志增量游标截断重置、多协议节点回退与 `--orca-precheck` 分级冷却/升级唤醒 |
| `tests/test_v23_ps.ps1` | 116 项 | 四模式切换矩阵、回滚、不变量校验、`recover` 幂等自愈、`Test-TunConfig`、异步自愈熔断、重启命令转义与 `harden-task.ps1` |
| `tests/test_net_failover.ps1` | 11 项 | 双网卡状态机、跃点边界（`EthMetric=1`）、校验失败回退冷却、WLAN 断开秒级恢复、TUN 跳过及干跑无副作用 |

---

## 常见问题与排障

| 现象 | 排查与解决方法 |
| :--- | :--- |
| 杀软拦截 WinDivert / ProxyBridge / Wintun | 属透明分流与虚拟网卡正常组件，放行 `C:\Program Files\ProxyBridge\`、`C:\Program Files\PerAppProxy\` 与本安装目录即可。 |
| 双线体检提示代理不通 | 检查 `config/nodes.txt` 节点链接是否有效、是否过期；在面板日志页或本地目录查阅 `logs/core.log`、`logs/controller.log`、`%ProgramData%\PerAppProxy\logs\tun-helper.log`。 |
| `pure` 零驱动模式下如何代理 | 该模式停止全部虚拟网卡与 WFP 驱动，仅保留本机显式混合代理端口 `127.0.0.1:18080`（HTTP/SOCKS5）。 |
| 与 v2rayN / Clash 并行使用 | 切勿同时开启其他代理工具的 TUN 模式或 Windows 系统代理；如需同步节点仅填写 v2rayN 目录由本工具只读读取。 |
| 切换规则后旧页面未立即生效 | 规则约 1 秒同步完毕，对新建连接生效；刷新对应浏览器标签页或断开重连即可。 |
| 看门狗提示 `self_heal_breaker_open` | 10 分钟内重载次数达到上限已触发熔断。先排查节点与网络连通性，再在控制台点击重载或切换模式即可通过 `-ResetBreaker` 解除熔断。 |
| 关键日志位于何处 | 用户态日志：`logs/core.log`、`logs/controller.log`、`logs/net-failover.log`、`logs/ui-error.log`；提权日志：`%ProgramData%\PerAppProxy\logs\tun-helper.log`、`%ProgramData%\PerAppProxy\logs\core-tun.log`。 |

---

## 开源组件致谢与许可证

本项目集成或适配以下开源组件与运行时：

- **ProxyBridge** v4.4.0（MIT）— Windows 进程级透明分流（WinDivert）
- **sing-box** v1.14.3（GPL-3.0）— 通用代理核心与 Clash API
- **Wintun** — Windows 虚拟网卡驱动
- **sing-geosite / sing-geoip** — 离线二进制分流规则集
- **Python** 3.12 Embeddable（PSF）— 官方 Windows 免安装运行时

PerAppProxy 本仓代码依据 [MIT License](LICENSE) 开源发布。

---

<details>
<summary>English Documentation</summary>

# PerAppProxy v2.5.0

**Repository:** <https://github.com/3090568928-hub/PerAppProxy>

PerAppProxy is a lightweight, privacy-clean Windows 10/11 (x64) proxy orchestrator managing **four mutually exclusive routing modes** through a single state-machine daemon (`app/controller.ps1`):

| Mode | Label | Driver / NIC State | `sing-box` Core | Typical Use |
| :--- | :--- | :--- | :--- | :--- |
| `perapp` (default) | Per-App | ProxyBridge active (`127.0.0.1:34010`), no Wintun | User-mode `127.0.0.1:18080/9090` | Daily browsing; selected processes proxied, LAN/domestic direct |
| `tun` | Full TUN | `ProxyBridgeSvc` stopped, `PerAppTun` Wintun up | Elevated (9 local CIDRs + `.srs` rules direct) | Terminals, CLIs, and non-proxy-aware desktop apps |
| `game` | Game (Keep AI) | Wintun & PnP ghosts cleaned, `ProxyBridgeSvc` restored | User-mode `127.0.0.1:18080/9090` | Games forced direct while AI/chat tools stay proxied |
| `pure` | Game (Zero Driver) | Wintun cleaned and `ProxyBridge`/`ProxyBridgeSvc` stopped | User-mode `127.0.0.1:18080/9090` | Strict anti-cheat environments (zero WFP/drivers) |

## Key Capabilities (v2.5.0)

- **Multi-protocol nodes & offline smart-split**: `hysteria2://`/`hy2://` (SNI, ALPN, `insecure`, Salamander obfs, `server_ports`), `vless://`, `trojan://`, `vmess://`, `ss://`, Base64 subscriptions, optional read-only v2rayN `guiNDB.db` sync (`ConfigType=7`), bundled `.srs` rule sets, `1m` / `400ms` / `interrupt_exist_connections` `auto-best` failover with stable outbound tags, and user-mode `state/cache.db`.
- **Dual-NIC network failover**: `app/net-failover.ps1`, `app/net-failover-lib.ps1`, and `app/install-net-failover.ps1` monitor primary Ethernet, switch route metrics to backup WLAN/hotspot after consecutive failures, probe recovery via a temporary `/32` route to `119.29.29.29:53`, restore immediately if WLAN drops, and skip automatically in `tun` mode.
- **Async tiered self-heal & circuit breaker**: off-thread Runspace probe (`2500ms` server / `5000ms` client timeout split), domestic connectivity gate (`223.5.5.5:443`), `NetworkAddressChanged` debouncing, Tier-1 connection flush + auto-group fallback, Tier-2 reload cooldown, and 10-minute `breaker_open` protection (`-ResetBreaker` on manual actions).
- **Zero-token read-only health watchdog**: `app/health_watchdog.py` runs 7 checks (`controller`, `scheduled_task`, `ports`, `clash_nodes`, `self_heal`, incremental `logs`, `system_proxy`), exiting `0`/`2` in standard mode or `0`/`1` under `--orca-precheck` with tiered cooldown (`240m` WARNING / `30m` ALERT, 2-OK hysteresis, immediate escalation).
- **Task hardening & wildcard app rules**: `app/harden-task.ps1` sets `PT0S` execution limit, battery persistence, and automatic restarts; `PerAppProxy-Restarter` handles `state/restart.flag`; `setup_profile.py` includes `agy.exe*`, `*.old`, and `Orca.exe*` wildcards; `Start-PbGui` selects `ProxyBridge_CLI.exe` or GUI with fallback.
- **Web console & opt-in LAN gateway**: loopback UI on `127.0.0.1:18099` with strict CSRF checks; `allow_lan` defaults to `false`; optional `lan_proxy_enabled` requires an explicit RFC1918 IPv4 address and a non-conflicting port (`1024-65535`).

## CLI & Offline Verification (200 Checks)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\set-mode.ps1 -Mode perapp|tun|game|pure [-TimeoutSec 60]
python -B .\app\health_watchdog.py --quiet-ok
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\install-net-failover.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\harden-task.ps1 -CheckOnly

python -B -m compileall -q app tests
python -B tests/test_v23_python.py -v
python -B tests/test_health_watchdog.py -v
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/test_v23_ps.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/test_net_failover.ps1
```

## Security & Uninstall

- Elevated helper (`app/tun/tun-helper.ps1`) writes results exclusively to `%ProgramData%\PerAppProxy\run\tun-result.json` with verified NTFS ACLs, strict action allowlisting (`start|stop|restart|bare|restore|recover`), and full-chain `ReparsePoint` checks.
- Web UI enforces `Host`, `X-UI-Token`, `Sec-Fetch-Site`, and same-origin/same-port `Origin`/`Referer` validation on all `POST` endpoints.
- Startup anomaly scans run idempotent `recover`; TUN mode captures IPv4 (`198.18.0.1/30`) and IPv6 (`fdfe:dcba:9876::1/126`), enforces `ipv4_only` DNS, blocks `AAAA`, and prevents port-53 leaks.
- Run `2-完全卸载.bat` as administrator to remove all 4 scheduled tasks (`PerAppProxy-Tun`, `PerAppProxy-Controller`, `PerAppProxy-Restarter`, `PerAppProxy-NetFailover`), `%ProgramFiles%\PerAppProxy`, `%ProgramData%\PerAppProxy`, ProxyBridge/WinDivert services, autostart entries, and shortcuts.

## License

Integrates ProxyBridge v4.4.0 (MIT), sing-box v1.14.3 (GPL-3.0), Wintun, sing-geosite/geoip rule sets, and Python 3.12 Embeddable (PSF). Released under the [MIT License](LICENSE).

</details>
