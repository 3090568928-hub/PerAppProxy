# -*- coding: utf-8 -*-
"""Manage per-app rules (config/app-rules.json) and write ProxyBridge profile (v2.5.0)."""
import argparse
import json
import os
import shutil
import sys

APP_DIR = os.path.dirname(os.path.abspath(__file__))
if APP_DIR not in sys.path:
    sys.path.insert(0, APP_DIR)

import modes  # noqa: E402

ROOT = os.path.dirname(APP_DIR)
ROUTING_PATH = os.path.join(ROOT, "config", "routing.json")
APP_RULES_PATH = os.path.join(ROOT, "config", "app-rules.json")


def _first_existing(paths):
    for p in paths:
        if p and os.path.exists(p):
            return p
    return ""


def _find_cmd_exe(name, fallbacks=()):
    found = shutil.which(name)
    if found and os.path.exists(found):
        return found
    return _first_existing(fallbacks)


def default_app_rules():
    local_app = os.environ.get("LOCALAPPDATA", os.path.expandvars(r"%LOCALAPPDATA%"))
    prog_files = os.environ.get("ProgramFiles", r"C:\Program Files")
    prog_x86 = os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")

    chrome_exe = _first_existing([
        os.path.join(prog_files, "Google", "Chrome", "Application", "chrome.exe"),
        os.path.join(prog_x86, "Google", "Chrome", "Application", "chrome.exe"),
        os.path.join(local_app, "Google", "Chrome", "Application", "chrome.exe"),
    ])
    edge_exe = _first_existing([
        os.path.join(prog_x86, "Microsoft", "Edge", "Application", "msedge.exe"),
        os.path.join(prog_files, "Microsoft", "Edge", "Application", "msedge.exe"),
    ])
    firefox_exe = _first_existing([
        os.path.join(prog_files, "Mozilla Firefox", "firefox.exe"),
        os.path.join(prog_x86, "Mozilla Firefox", "firefox.exe"),
    ])
    brave_exe = _first_existing([
        os.path.join(prog_files, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"),
        os.path.join(local_app, "BraveSoftware", "Brave-Browser", "Application", "brave.exe"),
    ])
    telegram_exe = _first_existing([
        os.path.join(os.environ.get("APPDATA", ""), "Telegram Desktop", "Telegram.exe"),
        os.path.join(prog_files, "Telegram Desktop", "Telegram.exe"),
    ])
    discord_exe = _first_existing([
        os.path.join(local_app, "Discord", "Update.exe"),
    ])
    vscode_exe = _first_existing([
        os.path.join(local_app, "Programs", "Microsoft VS Code", "Code.exe"),
        os.path.join(prog_files, "Microsoft VS Code", "Code.exe"),
    ])
    cursor_exe = _first_existing([
        os.path.join(local_app, "Programs", "cursor", "Cursor.exe"),
    ])
    ag_dir = os.path.join(local_app, "Programs", "antigravity")
    ag_bin = os.path.join(ag_dir, "resources", "bin")
    ag_cli = os.path.join(local_app, "agy", "bin", "agy.exe")
    ag_exe = _first_existing([os.path.join(ag_dir, "Antigravity.exe")])
    ag_procs = "; ".join([
        os.path.join(ag_dir, "Antigravity.exe"),
        os.path.join(ag_bin, "language_server.exe"),
        os.path.join(ag_bin, "agy-desktop-helper.exe"),
        os.path.join(ag_bin, "agy-desktop-rtc.exe"),
        os.path.join(ag_dir, "*.exe"),
        os.path.join(ag_bin, "*.exe"),
        ag_cli,
        "agy.exe",
        os.path.join(local_app, "agy", "bin", "agy.exe*"),
        os.path.join(local_app, "agy", "bin", "*.old"),
        "agy.exe*",
    ])
    orca_exe = _first_existing([
        os.path.join(local_app, "Programs", "orca", "Orca.exe"),
    ])

    steam_exe = _first_existing([
        os.path.join(prog_x86, "Steam", "steam.exe"),
        os.path.join(prog_files, "Steam", "steam.exe"),
    ])
    epic_exe = _first_existing([
        os.path.join(prog_x86, "Epic Games", "Launcher", "Portal", "Binaries", "Win64", "EpicGamesLauncher.exe"),
        os.path.join(prog_files, "Epic Games", "Launcher", "Portal", "Binaries", "Win64", "EpicGamesLauncher.exe"),
    ])
    ea_exe = _first_existing([
        os.path.join(prog_files, "Electronic Arts", "EA Desktop", "EA Desktop", "EADesktop.exe"),
    ])
    rockstar_exe = _first_existing([
        os.path.join(prog_files, "Rockstar Games", "Launcher", "Launcher.exe"),
    ])
    nvidia_exe = _first_existing([
        os.path.join(prog_files, "NVIDIA Corporation", "NVIDIA App", "CEF", "NVIDIA App.exe"),
    ])
    git_exe = _find_cmd_exe("git", [
        os.path.join(prog_files, "Git", "cmd", "git.exe"),
        os.path.join(prog_x86, "Git", "cmd", "git.exe"),
    ])
    node_exe = _find_cmd_exe("node", [
        os.path.join(prog_files, "nodejs", "node.exe"),
    ])
    py_exe = _find_cmd_exe("python", [])
    ps_exe = _first_existing([
        os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"),
    ])

    candidates = [
        {
            "id": "chrome",
            "name": "Google Chrome",
            "category": "core",
            "desc": "谷歌浏览器（外网访问）",
            "exe": chrome_exe,
            "processes": "chrome.exe",
            "enabled": True,
            "builtin": True,
        },
        {
            "id": "edge",
            "name": "Microsoft Edge",
            "category": "core",
            "desc": "日常国内浏览器，看外网时临时开启",
            "exe": edge_exe,
            "processes": "msedge.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "firefox",
            "name": "Mozilla Firefox",
            "category": "core",
            "desc": "火狐浏览器",
            "exe": firefox_exe,
            "processes": "firefox.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "brave",
            "name": "Brave 浏览器",
            "category": "core",
            "desc": "Brave 浏览器",
            "exe": brave_exe,
            "processes": "brave.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "telegram",
            "name": "Telegram",
            "category": "core",
            "desc": "Telegram 桌面客户端",
            "exe": telegram_exe,
            "processes": "Telegram.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "discord",
            "name": "Discord",
            "category": "core",
            "desc": "Discord 语音与社区",
            "exe": discord_exe,
            "processes": "Discord.exe; Update.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "antigravity",
            "name": "Antigravity",
            "category": "ai",
            "desc": "AI 代理主程序与语言服务",
            "exe": ag_exe,
            "processes": ag_procs,
            "enabled": True,
            "builtin": True,
        },
        {
            "id": "orca",
            "name": "Orca",
            "category": "ai",
            "desc": "多智能体桌面协同平台",
            "exe": orca_exe,
            "processes": "Orca.exe; Orca.exe*",
            "enabled": True,
            "builtin": True,
        },
        {
            "id": "vscode",
            "name": "VS Code",
            "category": "ai",
            "desc": "代码编辑器与扩展商店 / AI 插件",
            "exe": vscode_exe,
            "processes": "Code.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "cursor",
            "name": "Cursor",
            "category": "ai",
            "desc": "AI 代码编辑器",
            "exe": cursor_exe,
            "processes": "Cursor.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "nvidia-app",
            "name": "NVIDIA App",
            "category": "ai",
            "desc": "驱动更新与海外账号登录",
            "exe": nvidia_exe,
            "processes": "NVIDIA App.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "steam",
            "name": "Steam",
            "category": "game",
            "desc": "商店、社区、创意工坊与更新",
            "exe": steam_exe,
            "processes": "steam.exe; steamwebhelper.exe; steamservice.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "epic",
            "name": "Epic Games",
            "category": "game",
            "desc": "Epic 商店登录与下载",
            "exe": epic_exe,
            "processes": "EpicGamesLauncher.exe; EpicWebHelper.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "ea-app",
            "name": "EA App",
            "category": "game",
            "desc": "EA 游戏登录与下载",
            "exe": ea_exe,
            "processes": "EADesktop.exe; EABackgroundService.exe; EACefSubProcess.exe; EALauncher.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "rockstar",
            "name": "Rockstar 启动器",
            "category": "game",
            "desc": "R 星账号登录与云存档",
            "exe": rockstar_exe,
            "processes": "Launcher.exe; LauncherPatcher.exe; RockstarService.exe; RockstarSteamHelper.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "git",
            "name": "Git",
            "category": "dev",
            "desc": "拉取海外 Git 仓库",
            "exe": git_exe,
            "processes": "git.exe; git-remote-https.exe; ssh.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "nodejs",
            "name": "Node.js / npm",
            "category": "dev",
            "desc": "npm / npx / pnpm 拉取海外包",
            "exe": node_exe,
            "processes": "node.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "python",
            "name": "Python / pip",
            "category": "dev",
            "desc": "拉取 PyPI / HuggingFace 等海外资源",
            "exe": py_exe,
            "processes": "python.exe; pythonw.exe",
            "enabled": False,
            "builtin": True,
        },
        {
            "id": "powershell",
            "name": "PowerShell / curl",
            "category": "dev",
            "desc": "命令行脚本与 curl 走代理",
            "exe": ps_exe,
            "processes": "powershell.exe; pwsh.exe; curl.exe",
            "enabled": False,
            "builtin": True,
        },
    ]
    apps = [a for a in candidates if a["exe"] and os.path.exists(a["exe"])]
    return {"github_global": True, "apps": apps}


def _save_app_rules_to(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def _load_or_init_app_rules_from(path):
    if os.path.exists(path):
        with open(path, "r", encoding="utf-8-sig") as f:
            data = json.load(f)
        if isinstance(data, dict) and isinstance(data.get("apps"), list):
            return data
    data = default_app_rules()
    _save_app_rules_to(path, data)
    return data


def load_or_init_app_rules():
    return _load_or_init_app_rules_from(APP_RULES_PATH)


def save_app_rules(data):
    _save_app_rules_to(APP_RULES_PATH, data)


def build_profile(app_rules, port, mode="perapp", guard_processes=None):
    """Pure builder for ProxyBridge profile.

    - perapp / tun: standard per-app rules with LAN + WeChat direct exemptions.
    - game / pure: inserts game direct rule before GitHub and disables category=='game'
      proxy rules without mutating app_rules. In pure mode ProxyBridge is stopped
      anyway; the profile stays game-hardened if it is ever started manually.
    """
    if mode not in modes.VALID_MODES:
        raise ValueError("Unsupported mode: " + str(mode))

    game_like = mode in ("game", "pure")
    profile_name = "PerApp"
    rules = [
        {
            "Name": "局域网/本机直连（所有程序）",
            "ProcessName": "*",
            "TargetHosts": "127.0.0.0/8; 10.0.0.0/8; 172.16.0.0/12; 192.168.0.0/16; 169.254.0.0/16; ::1/128; fc00::/7; fe80::/10",
            "TargetPorts": "*",
            "TargetDomains": "*",
            "Protocol": "BOTH",
            "Action": "DIRECT",
            "IsEnabled": True,
            "LocalhostViaProxy": False,
            "ProxyConfigId": 0,
        },
        {
            "Name": "微信直连（所有程序）",
            "ProcessName": "*",
            "TargetHosts": "*",
            "TargetPorts": "*",
            "TargetDomains": "*.weixin.qq.com; weixin.qq.com; *.wechat.com; wechat.com; *.wx.qq.com; wx.qq.com",
            "Protocol": "BOTH",
            "Action": "DIRECT",
            "IsEnabled": True,
            "LocalhostViaProxy": False,
            "ProxyConfigId": 0,
        },
    ]

    if game_like:
        raw_game_procs = list(
            guard_processes if guard_processes is not None else modes.DEFAULT_GAME_GUARD_PROCESSES
        )
        for app in app_rules.get("apps", []):
            if app.get("category") == "game":
                for p in (app.get("processes") or "").split(";"):
                    p = p.strip()
                    if p:
                        raw_game_procs.append(p)
        game_procs = modes.dedup_preserve_order(raw_game_procs)
        if game_procs:
            rules.append({
                "Name": "游戏纯净：游戏进程强制直连",
                "ProcessName": "; ".join(game_procs),
                "TargetHosts": "*",
                "TargetPorts": "*",
                "TargetDomains": "*",
                "Protocol": "BOTH",
                "Action": "DIRECT",
                "IsEnabled": True,
                "LocalhostViaProxy": False,
                "ProxyConfigId": 0,
            })

    rules.append({
        "Name": "GitHub（所有程序访问 GitHub 走代理）",
        "ProcessName": "*",
        "TargetHosts": "140.82.112.0/20; 143.55.64.0/20; 185.199.108.0/22; 192.30.252.0/22; 20.205.243.160/32; 20.205.243.161/32; 20.205.243.164/32; 20.205.243.166/32; 2a0a:a440::/29; 2606:50c0::/32",
        "TargetPorts": "*",
        "TargetDomains": "github.com; *.github.com; githubusercontent.com; *.githubusercontent.com; githubassets.com; *.githubassets.com; github.io; *.github.io; github.dev; *.github.dev; ghcr.io; *.ghcr.io; git.io; github.blog; *.github.blog",
        "Protocol": "BOTH",
        "Action": "PROXY",
        "IsEnabled": bool(app_rules.get("github_global", True)),
        "LocalhostViaProxy": False,
        "ProxyConfigId": 1,
    })

    for app in app_rules.get("apps", []):
        procs = (app.get("processes") or "").strip()
        if not procs:
            continue
        is_game = app.get("category") == "game"
        enabled = False if (game_like and is_game) else bool(app.get("enabled", False))
        rules.append({
            "Name": app.get("name") or app.get("id") or "未命名程序",
            "ProcessName": procs,
            "TargetHosts": "*",
            "TargetPorts": "*",
            "TargetDomains": "*",
            "Protocol": "BOTH",
            "Action": "PROXY",
            "IsEnabled": enabled,
            "LocalhostViaProxy": False,
            "ProxyConfigId": 1,
        })

    return {
        "Version": "1.0",
        "Name": profile_name,
        "IsTrafficLoggingEnabled": True,
        "AutoClearConnectionLogs": True,
        "LogEveryConnection": True,
        "Language": "zh",
        "CloseToTray": True,
        "FontZoom": 100,
        "NextProxyConfigId": 2,
        "DefaultProxyConfigId": 1,
        "ProxyConfigs": [
            {
                "Id": 1,
                "Name": "PerApp 本地代理",
                "Type": "SOCKS5",
                "Host": "127.0.0.1",
                "Port": str(port),
                "Username": "",
                "Password": "",
                "SendDomainToProxy": True,
            }
        ],
        "ProxyRules": rules,
        "LogFilters": [],
    }


def write_proxybridge_profile(mode=None, root=None):
    if root is None:
        effective_root = ROOT
        routing_path = ROUTING_PATH
        app_rules_path = APP_RULES_PATH
    else:
        effective_root = os.path.abspath(root)
        routing_path = os.path.join(effective_root, "config", "routing.json")
        app_rules_path = os.path.join(effective_root, "config", "app-rules.json")

    modes_cfg = modes.load_modes(effective_root)
    effective_mode = modes_cfg["mode"] if mode is None else mode
    if effective_mode not in modes.VALID_MODES:
        raise ValueError("Unsupported mode: " + str(effective_mode))

    routing = {}
    if os.path.exists(routing_path):
        try:
            with open(routing_path, "r", encoding="utf-8-sig") as rf:
                routing = json.load(rf)
        except Exception:
            routing = {}
    port = int(routing.get("local_port", 18080))
    app_rules = _load_or_init_app_rules_from(app_rules_path)

    profile = build_profile(
        app_rules,
        port,
        mode=effective_mode,
        guard_processes=modes_cfg["game_guard"]["processes"],
    )

    appdata = os.environ.get("APPDATA", os.path.expandvars(r"%APPDATA%"))
    pbdir = os.path.join(appdata, "ProxyBridge")
    profiles = os.path.join(pbdir, "profiles")
    os.makedirs(profiles, exist_ok=True)
    profile_name = "PerApp"

    cfg_out = os.path.join(effective_root, "config", "proxybridge-profile.json")
    os.makedirs(os.path.dirname(cfg_out), exist_ok=True)
    with open(cfg_out, "w", encoding="utf-8", newline="\n") as f:
        json.dump(profile, f, ensure_ascii=False, indent=2)

    target = os.path.join(profiles, profile_name + ".pbprofile")
    if os.path.exists(target):
        shutil.copy2(target, target + ".bak")
    with open(target, "w", encoding="utf-8", newline="\n") as f:
        json.dump(profile, f, ensure_ascii=False, indent=2)

    settings_path = os.path.join(pbdir, "settings.json")
    settings = {}
    if os.path.exists(settings_path):
        try:
            with open(settings_path, "r", encoding="utf-8-sig") as sf:
                settings = json.load(sf)
        except Exception:
            settings = {}
    settings["ActiveProfileName"] = profile_name
    settings.setdefault("CheckForUpdatesOnStartup", False)
    settings["StartWithWindows"] = False
    settings.setdefault("LastUpdateCheck", "0001-01-01T00:00:00")
    with open(settings_path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(settings, f, ensure_ascii=False, indent=2)
    return target


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=modes.VALID_MODES, default=None)
    ap.add_argument("--root", default=None)
    args = ap.parse_args()
    t = write_proxybridge_profile(mode=args.mode, root=args.root)
    print("profile written:", t)
