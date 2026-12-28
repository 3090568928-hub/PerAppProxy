# PerAppProxy v2.4.0 — Windows 四模式互斥分流代理

> **开箱即用安装包下载**：请直接前往右侧 **Releases** 页面下载 [Releases 最新版](https://github.com/3090568928-hub/PerAppProxy/releases/latest) 中的 `PerAppProxy-v2.4.0-Windows-x64.zip`（已内置免安装 Python 3.12、`sing-box 1.14.3`、`wintun.dll`、开源分流规则集 `.srs` 与 `ProxyBridge 4.4.0` 安装包，解压后双击 `1-安装并启动.bat` 即可使用）。

**PerAppProxy** 是一款轻量、安全、零私人数据的 Windows 10/11 (64位) **四模式互斥分流代理工具**：

- **四种互斥模式一键切换**：日常「分应用」不建 TUN 不改系统代理；需要接管终端/不支持代理软件时切「全域 TUN」；打游戏且保留 AI 工具在线切「游戏·保AI」；面对最严反作弊软件切「游戏·零驱动」彻底卸载虚拟网卡与代理驱动。
- **开箱即用、零环境依赖**：内置官方 Python 3.12 Embeddable、`sing-box 1.14.3`、`Wintun`、`sing-geosite/geoip` 二进制规则集与 `ProxyBridge 4.4.0`。
- **企业级安全与自愈加固**：提权助手结果隔离至管理员保护目录、NTFS ACL 回读校验、全路径链符号链接/Junction 拦截、Web UI 同源防跨站校验、断电开机异常巡检与 `recover` 幂等自愈、TUN IPv6/AAAA/53 端口防泄漏。
- **零私人数据**：不含任何预设账号或节点，所有配置仅保存在你自己的电脑本地目录中。

---

## 一、v2.4.0 升级亮点（Hysteria2 + CLI/托盘精修 + 可选局域网网关）

- **Hysteria2 全四模式支持**：
  - 原生解析 `hysteria2://` / `hy2://` 分享链接（含 Base64 订阅列表）与 v2rayN `ConfigType=7` 节点库记录。
  - 完整支持 SNI、ALPN、`insecure`、Salamander 混淆（`obfs=salamander`）与端口跳跃（`mport` / `server_ports`），通过 `perapp` / `tun` / `game` / `pure` 四模式 `sing-box check` 与 `Test-TunConfig` 白名单校验。
  - `ui_server.py` 节点卡片匹配按 `(server, port, protocol)` 优先定位，避免同主机同端口多协议节点碰撞。
- **底层 ProxyBridge 无窗口 CLI 化与托盘/图标精简**：
  - 控制器、安装器、卸载器与 `tun-lib.ps1` 统一兼容检测与停止 `ProxyBridge_CLI.exe` 及 `ProxyBridge.exe`，`ui_server.py` 同步识别两种进程名。
  - 移除 `HKCU\...\Run` 下的独立 `ProxyBridge` 启动项并将 `StartWithWindows` 设为 `false`，由守护控制器统一托管；新增 `Hide-PbTrayIcon` 自动收起重复 ProxyBridge 托盘图标，托盘菜单精简清爽。
  - 合入 5 枚自定义蓝绿盾牌图标（`tray-running.ico` / `tray-off.ico` / `tray-error.ico` / `perapp-proxy.ico` / `proxybridge.ico`，加载失败时自动回退系统图标），并修复冷拉看门狗（`kill_stray` / `start_gui` / `restart_gui`）后未及时刷新 `state\mode.json` 的问题。
- **可选局域网智能分流网关（默认关闭，安全回环）**：
  - `config\routing.json` 新增 `"allow_lan": false`（默认严格绑定 `127.0.0.1:18080`；Clash API 在任何模式下均固定仅绑定 `127.0.0.1:9090`，且 `tun` 模式下混合入站也强制回环）。
  - 仅在受信任内网按需使用时，可手动将 `allow_lan` 设为 `true`（仅在 `perapp` / `game` / `pure` 生效），配合 Windows 防火墙仅放行内网网段（例如 `192.168.x.0/24`）访问 `18080` 端口；局域网设备将 HTTP/SOCKS5 代理指向本机内网地址（示例 `192.0.2.10:18080`）即可复用本地离线 `geosite-cn` / `geoip-cn` 智能分流。
- **保留 v2.3.1 精修体验**：
  - 温润深岩蓝灰 `#151923` 原风格精修版控制台（防折行单行顶栏 + `.mode-deck` + 双行实时速率 + SVG 曲线 + 3 格信号条）与离线 `.srs` 智能分流规则集。

---

## 二、四模式互斥切换（v2.3.0 核心架构）

由常驻守护控制器 `controller.ps1` 作为唯一状态机属主管理（配置文件 `config\modes.json`，切换过程持有明确过渡态，防止守护线程竞态）：

| 模式 ID | 界面名称 | 网卡 / 驱动状态 | `sing-box` 内核状态 | 适用场景 |
|---|---|---|---|---|
| `perapp`（默认） | **分应用** | ProxyBridge 运行，无 Wintun | 用户态 `127.0.0.1:18080/9090` | 日常主力；仅勾选程序走代理，微信/QQ/网游/局域网全部直连 |
| `tun` | **全域 TUN** | 停 ProxyBridgeSvc，启 Wintun (`PerAppTun`) | 提权运行（排除 9 段 LAN + 国内分流） | 接管不支持代理参数的终端/命令行/桌面程序 |
| `game` | **游戏·保AI** | 清 Wintun 与 PnP 幽灵，恢复 ProxyBridgeSvc | 用户态 `127.0.0.1:18080/9090` | 游戏进程置顶强制直连、`game` 类代理规则临时关闭，AI/微信保持在线 |
| `pure`（新增） | **游戏·零驱动** | 清 Wintun/PnP **且**停 `ProxyBridge.exe` + `ProxyBridgeSvc`（Manual+Stopped，零驱动/零 WFP） | 保留**纯用户态无驱动** `127.0.0.1:18080/9090` | 极严反作弊场景，同时仍可供浏览器/工具手动填显式代理 |

### 命令行切换模式

```powershell
# 退出码 0 表示成功抵达目标模式且未发生回滚
powershell -NoProfile -ExecutionPolicy Bypass -File .\app\set-mode.ps1 -Mode perapp|tun|game|pure [-TimeoutSec 60]
```

> 控制台顶部还提供 **「游戏自动守护」** 开关：开启后在 `tun` 模式下检测到指定游戏进程会自动切到 `game` 模式，退出后按设置提示或自动恢复。

---

## 三、v2.3.0 红队安全与自愈加固

1. **彻底消灭高权写低权目录（防 Symlink / Junction 提权覆盖）**
   - 提权助手 `app\tun\tun-helper.ps1` **不再向用户目录写入或删除任何文件**；执行结果固定写入管理员保护目录 `%ProgramData%\PerAppProxy\run\tun-result.json`。
   - 动作枚举严格白名单（精确大小写）：`start | stop | restart | bare | restore | recover`。
   - 读取 `state\tun-request.json`、`config\sing-box.tun.json`、`config\rules\*.srs` 前，对盘符根到目标文件的整条路径链逐级检查 `FileAttributes.ReparsePoint` 与 `LinkType`，发现任何符号链接或 Junction 立即拒绝执行并记录日志。
   - `app\setup-elevated.ps1` 自动将 `%ProgramData%\PerAppProxy\`、`rules\`、`run\`、`logs\`、`install.json` 及 `run\` 既有文件固化为 `SYSTEM/Administrators` 完全控制、`Users` 只读/读执行，并执行回读校验（存在任意非管理员写 ACE 即中止安装）。
2. **Web UI 防跨站加固（CSRF 防护）**
   - 所有 `POST` 写接口在 `Host`（`127.0.0.1`/`localhost`）+ `X-UI-Token` 校验之外，强制拒绝 `Sec-Fetch-Site: cross-site`，并校验 `Origin` / `Referer` 必须为本机回环且同端口（拒绝 `Origin: null` 与跨端口/外站来源）。
3. **断电 / 崩溃开机幂等自愈（`recover`）**
   - 控制器启动首轮执行异常巡检（孤儿 `PerAppTun` 网卡、`SWD\WINTUN*` 幽灵设备、僵尸提权 `sing-box`、`ProxyBridgeSvc` 卡在 `Stopped/Manual`、上次过渡中断），仅在检测到异常时调用 `recover` 幂等清理并恢复到安全的 `perapp` 状态。
4. **TUN IPv6 / DNS 防泄漏加固**
   - `PerAppTun` 同时接管 IPv4（`198.18.0.1/30`）与 IPv6（`fdfe:dcba:9876::1/126`）路由，防止双栈 IPv6 或系统 SMHNR 绕过分流。
   - 分流 DNS 强制 `strategy: ipv4_only` 并显式拒绝 `AAAA` 查询，禁止 `local` DNS 回环。
   - 路由首部同时劫持 `protocol: dns` 与目标端口 `53`，在局域网/私网直连豁免后拒绝公网 IPv6 流量，引导应用回退至受控 IPv4 分流。
   - `Test-TunConfig` 白名单扩展支持 `vless` / `trojan` / `vmess` / `shadowsocks` / `hysteria2` 五协议出站，同时严格拦截非法出站与越界路径键。
5. **保留 v2.2.1 便携版修复**
   - 完整保留 `ui_server.py` 双层单实例防误判修复（`/api/health` 校验 `app == "PerAppProxyUI"` 且 `pid` 匹配 + 排除 `CabinetWClass`/`ExploreWClass` + 精确匹配窗口标题 + `logs/ui-error.log` 异常落盘）。

---

## 四、3 分钟快速上手

### 第 1 步：解压到固定位置
将整个 `PerAppProxy` 文件夹解压到一个**长期不移动的位置**（推荐 `D:\PerAppProxy` 或 `C:\PerAppProxy`）。
> 不要直接在压缩包里双击运行；移动文件夹后重新运行一次 `1-安装并启动.bat` 即可自动修复路径（保留原有节点与开关）。

### 第 2 步：一键安装并启动
1. 双击文件夹里的 **`1-安装并启动.bat`**。
2. 弹出 Windows 管理员权限提示（UAC）时点 **「是」**（安装 `ProxyBridge 4.4.0` 驱动、部署四模式提权助手到 `%ProgramFiles%\PerAppProxy`、固化 `%ProgramData%\PerAppProxy` NTFS 权限并注册按需任务 `\PerAppProxy-Tun`；**日常切换模式零 UAC 弹窗**）。
3. 等待约 5–10 秒，自动创建桌面快捷方式 **「PerAppProxy 控制台」** 与 **「ProxyBridge 分应用规则」**，注册开机静默自启，并自动弹出控制台。

> **老版本（v2.2.x / v2.3.x）升级提示**：解压覆盖到原目录后，请双击运行一次 **`1-安装并启动.bat`** 以完成最新提权助手、自定义图标、规则集与启动项清理（移除重复 `ProxyBridge` 自启项）；你原有的 `config\nodes.txt`、`config\routing.json` 和分应用开关会自动保留。

### 第 3 步：导入你自己的节点
1. 点击控制台右上角绿色按钮 **「管理节点」**（首次使用直接点页面中间「立即粘贴 / 导入节点」）。
2. 选择任意方式（可同时使用）：
   - **方式 A（推荐）**：粘贴你自己的分享链接（一行一条），支持 `vless://`（Reality / TLS / TCP / WS / gRPC / HTTPUpgrade）、`trojan://`、`vmess://`、`ss://`、`hysteria2://` / `hy2://`，或直接粘贴 Base64 订阅列表。
   - **方式 B（可选）**：如果你本机已有 v2rayN，在「v2rayN 安装目录」填入对应路径（目录内含 `guiConfigs\guiNDB.db`），只读同步节点。
3. 点击 **「保存并启动内核」**，随后点顶部 **「双线体检」** 确认代理与直连均正常。

### 第 4 步：选择程序开关或切换模式
- **分应用开关**：开 = 走代理，关 = 直连；右上角「添加本机程序」可自动扫描开始菜单与运行窗口；顶部自带 `局域网直连 · 始终保护` 与 `GitHub 全局走代理`。
- **四模式切换**：顶部直接点击 `分应用` / `全域 TUN` / `游戏·保AI` / `游戏·零驱动`。

---

## 五、常见问题与应急恢复

| 现象 | 排查 / 解决方法 |
|---|---|
| 安全软件拦截 WinDivert / ProxyBridge / Wintun | 属透明分流与虚拟网卡正常驱动组件，放行 `C:\Program Files\ProxyBridge\`、`C:\Program Files\PerAppProxy\` 与本目录即可。 |
| 双线体检提示代理不通 | 确认节点链接有效未过期；在左侧「运行日志」查看 `core.log` / `controller.log` / `tun-helper.log`。 |
| 切到「游戏·零驱动」后部分程序需代理 | 该模式已停止全部虚拟网卡与代理驱动，仅保留本地显式端口 `http://127.0.0.1:18080` 与 `socks5://127.0.0.1:18080`。 |
| 同时安装了 v2rayN / Clash | **请勿同时开启其他代理软件的 TUN 模式或 Windows 系统代理**，避免全局接管冲突。 |
| 移动了文件夹位置 | 在新位置重新双击 `1-安装并启动.bat` 即可自动更新快捷方式、任务与路径。 |

### 应急恢复为默认分应用模式（管理员 PowerShell）

```powershell
Get-Process sing-box -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$env:ProgramFiles\PerAppProxy\*" -or -not $_.Path } | Stop-Process -Force
Set-Service ProxyBridgeSvc -StartupType Automatic; Start-Service ProxyBridgeSvc
Set-Content ".\config\modes.json" '{"version":1,"mode":"perapp"}' -Encoding ascii
New-Item ".\state\restart.flag" -Force | Out-Null
```

---

## 六、完全卸载

1. 双击文件夹里的 **`2-完全卸载.bat`**，在管理员确认里点「是」。
2. 脚本会自动停止提权 TUN 核心并恢复服务、移除 `\PerAppProxy-Tun` 与 `\PerAppProxy-Controller` 计划任务、停止本地控制器/内核/面板、删除 `%ProgramFiles%\PerAppProxy` 与 `%ProgramData%\PerAppProxy`、静默卸载 ProxyBridge 服务与 WinDivert 驱动，并清理开机自启项与桌面快捷方式。
3. 完成后直接删除整个 `PerAppProxy` 文件夹即可。

---

## 七、开源组件致谢

- **ProxyBridge** v4.4.0（MIT License）— Windows 进程级透明分流（基于 WinDivert）
- **sing-box** v1.14.3（GPL-3.0）— 高性能通用代理内核与 Clash API 控制面
- **Wintun** — 高性能 Windows 虚拟网卡驱动
- **sing-geosite / sing-geoip** — 开源二进制分流规则集（`config\rules\*.srs`）
- **Python** 3.12.10 Embeddable Package（PSF License）— 官方 Windows 免安装运行时
