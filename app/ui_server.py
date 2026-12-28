#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""PerAppProxy Modern Local UI Server (loopback-only, zero external deps).

Serves the modern HTML/CSS/JS control panel on 127.0.0.1 and bridges:
  - Clash API (127.0.0.1:9090): 0ms zero-downtime node switching, concurrent
    delay testing, live connections & traffic speed.
  - Per-app proxy switches (config/app-rules.json + ProxyBridge profile + real .exe icons).
  - Auto-discovery of installed/running Windows apps so users never browse folders for .exe.
  - Built-in node manager (config/nodes.txt share links + optional v2rayN SQLite).
  - Core & controller log viewer + safe reload/toggle via state flags.
"""
import argparse
import concurrent.futures
import ctypes
import hashlib
import http.server
import json
import os
import re
import secrets
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import winreg

APP_DIR = os.path.dirname(os.path.abspath(__file__))
if APP_DIR not in sys.path:
    sys.path.insert(0, APP_DIR)

import gen_config  # noqa: E402
import icon_extract  # noqa: E402
import modes  # noqa: E402
import setup_profile  # noqa: E402

APP_ROOT = os.path.dirname(APP_DIR)
STATE_DIR = os.path.join(APP_ROOT, "state")
CONFIG_DIR = os.path.join(APP_ROOT, "config")
LOG_DIR = os.path.join(APP_ROOT, "logs")
TUN_HOME = os.path.join(os.environ.get("ProgramData") or r"C:\ProgramData", "PerAppProxy")
ICON_DIR = os.path.join(STATE_DIR, "icons")
UI_DIR = os.path.join(APP_DIR, "ui")
ROUTING_PATH = os.path.join(CONFIG_DIR, "routing.json")
CORE_CFG_PATH = os.path.join(CONFIG_DIR, "sing-box.json")
STATUS_PATH = os.path.join(STATE_DIR, "status.json")
UI_STATE_PATH = os.path.join(STATE_DIR, "ui.json")
SING_BOX_EXE = os.path.join(APP_DIR, "sing-box.exe")


def _routing_path():
    return os.path.join(CONFIG_DIR, "routing.json")


def _nodes_txt_path():
    return os.path.join(CONFIG_DIR, "nodes.txt")


def get_clash_api_base():
    routing = read_json(_routing_path(), {})
    port = int(routing.get("clash_port") or 9090)
    return "http://127.0.0.1:%d" % port


def _core_cfg_path():
    return os.path.join(CONFIG_DIR, "sing-box.json")


def _modes_path():
    return os.path.join(CONFIG_DIR, "modes.json")


def _app_rules_path():
    return os.path.join(CONFIG_DIR, "app-rules.json")


def _status_path():
    return os.path.join(STATE_DIR, "status.json")


def _mode_state_path():
    return os.path.join(STATE_DIR, "mode.json")


def _mode_req_path():
    return os.path.join(STATE_DIR, "mode-request.json")


def _ui_state_path():
    return os.path.join(STATE_DIR, "ui.json")


def _icon_dir():
    return os.path.join(STATE_DIR, "icons")


def _load_modes_cfg():
    p = _modes_path()
    if not os.path.exists(p):
        return modes.default_modes()
    return modes.normalize_modes(read_json(p, {}))


def _save_modes_cfg(data):
    cfg = modes.normalize_modes(data)
    write_json_atomic(_modes_path(), cfg)
    return cfg


def _load_app_rules():
    return setup_profile._load_or_init_app_rules_from(_app_rules_path())


def _save_app_rules(data):
    setup_profile._save_app_rules_to(_app_rules_path(), data)


def check_helper_installed():
    install_json = os.path.join(TUN_HOME, "install.json")
    if not os.path.isfile(install_json):
        return False
    try:
        p = subprocess.run(
            ["schtasks.exe", "/Query", "/TN", r"\PerAppProxy-Tun"],
            capture_output=True,
            timeout=3.0,
            creationflags=0x08000000,
        )
        return p.returncode == 0
    except Exception:
        return False


def find_running_guarded_process(processes):
    if not processes:
        return ""
    wanted = {str(p).strip().lower(): str(p).strip() for p in processes if str(p).strip()}
    if not wanted:
        return ""
    try:
        out = subprocess.check_output(
            ["tasklist", "/FO", "CSV", "/NH"],
            creationflags=0x08000000,
            timeout=2.5,
            stderr=subprocess.DEVNULL,
        ).decode("gbk", errors="replace")
        for line in out.splitlines():
            if not line.startswith('"'):
                continue
            name = line.split('"', 2)[1].strip().lower()
            if name in wanted:
                return wanted[name]
    except Exception:
        pass
    return ""


def _write_mode_request(target_mode, source="ui"):
    req_id = str(uuid.uuid4())
    payload = {
        "req_id": req_id,
        "mode": target_mode,
        "source": source,
        "ts": time.strftime("%Y-%m-%dT%H:%M:%S"),
    }
    write_json_atomic(_mode_req_path(), payload)
    return req_id


def _build_mode_payload(runtime, procs=None):
    modes_cfg = _load_modes_cfg()
    st = read_json(_mode_state_path(), {})
    if procs is None:
        procs = runtime.get_procs()
    cur_mode = st.get("mode") if st.get("mode") in modes.VALID_MODES else modes_cfg["mode"]
    phase = st.get("phase") or "idle"
    return {
        "mode": cur_mode,
        "phase": phase,
        "target": st.get("target") or "",
        "step": st.get("step") or "",
        "req_id": st.get("req_id") or "",
        "last_error": st.get("last_error") or "",
        "rolled_back": bool(st.get("rolled_back", False)),
        "tun_adapter": bool(st.get("tun_adapter", False)),
        "pb_running": bool(st.get("pb_running", procs.get("proxy_bridge", False))),
        "pb_svc": st.get("pb_svc") or "",
        "game_guard": modes_cfg["game_guard"],
        "auto": st.get("auto"),
        "suggest_restore": st.get("suggest_restore") or "",
        "helper_installed": runtime.get_helper_installed(),
        "updated": st.get("updated") or "",
    }

EDGE_CANDIDATES = [
    r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
    r"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
]

DIRECT_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def read_json(path, default=None):
    try:
        with open(path, "r", encoding="utf-8-sig") as f:
            return json.load(f)
    except Exception:
        return {} if default is None else default


def write_json_atomic(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def clash_req(method, path, payload=None, timeout=3.0):
    url = get_clash_api_base() + path
    body = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if body is not None else {}
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    with DIRECT_OPENER.open(req, timeout=timeout) as resp:
        raw = resp.read()
        if not raw:
            return {}
        return json.loads(raw.decode("utf-8", errors="replace"))


def win_system_proxy_enabled():
    try:
        with winreg.OpenKey(
            winreg.HKEY_CURRENT_USER,
            r"Software\Microsoft\Windows\CurrentVersion\Internet Settings",
        ) as k:
            val, _ = winreg.QueryValueEx(k, "ProxyEnable")
            return bool(val)
    except Exception:
        return False


def read_singbox_tag_map():
    """Read ONLY non-sensitive outbound tags and server:port from sing-box.json."""
    cfg = read_json(_core_cfg_path(), {})
    out = {}
    for ob in cfg.get("outbounds", []):
        if ob.get("type") in ("vless", "trojan", "vmess", "shadowsocks", "hysteria2") and ob.get("tag"):
            out[ob["tag"]] = {
                "server": str(ob.get("server") or ""),
                "port": int(ob.get("server_port") or 0),
                "protocol": str(ob.get("type") or ""),
            }
    return out


def check_proc_running(name):
    try:
        out = subprocess.check_output(
            ["tasklist", "/FI", "IMAGENAME eq " + name, "/NH"],
            creationflags=0x08000000,
            timeout=2.5,
            stderr=subprocess.DEVNULL,
        ).decode("gbk", errors="replace")
        return name.lower() in out.lower()
    except Exception:
        return False


def run_curl(args, timeout=8):
    t0 = time.perf_counter()
    try:
        p = subprocess.run(
            ["curl.exe"] + args,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            creationflags=0x08000000,
        )
        ms = int((time.perf_counter() - t0) * 1000)
        return p.returncode, p.stdout.strip(), p.stderr.strip(), ms
    except Exception as e:
        ms = int((time.perf_counter() - t0) * 1000)
        return -1, "", str(e), ms


def tail_file(path, limit=250):
    if not os.path.exists(path):
        return []
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = f.readlines()
        return [l.rstrip("\r\n") for l in lines[-limit:]]
    except Exception as e:
        return ["[读取日志失败] " + str(e)]


def discover_installed_apps(existing_apps):
    """Scan Start Menu shortcuts & running desktop apps without forcing user to browse folders."""
    existing_exes = set()
    existing_procs = set()
    for a in existing_apps:
        if a.get("exe"):
            existing_exes.add(os.path.normcase(os.path.abspath(a["exe"])))
        for p in (a.get("processes") or "").split(";"):
            p = p.strip().lower()
            if p:
                existing_procs.add(os.path.basename(p))

    ps_code = r"""
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$ErrorActionPreference = 'SilentlyContinue'
$sh = New-Object -ComObject WScript.Shell
$seen = @{}
$list = New-Object System.Collections.Generic.List[object]

function Add-Item($name, $exe, $running) {
    if (-not $exe -or -not ($exe.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase))) { return }
    if (-not (Test-Path -LiteralPath $exe)) { return }
    $base = [IO.Path]::GetFileName($exe).ToLowerInvariant()
    if ($base -match '^(unins|uninstall|setup|update|updater|crash|helper|cmd|conhost|wscript|cscript|explorer|notepad|mspaint|calc|regedit|taskmgr|mmc|control|rundll32|svchost|dwm|ctfmon|search|shellexperience|startmenu|textinput|applicationframehost|runtimebroker|proxybridge|sing-box|sogou|errorreporter|cleanmgr|dfrgui|charmap|magnify|narrator|osk|psr|snippingtool|mstsc|perfmon|msconfig|msinfo32|wordpad|wmplayer|quickassist|iscsicpl|odbcad32|mdsched|recoverydrive|winpath|wfs)') { return }
    if ($exe -match '\\Windows\\System32\\|\\Windows\\SysWOW64\\|\\WindowsApps\\Microsoft\.Windows') { return }
    $key = $base
    if ($seen.ContainsKey($key)) {
        if ($running) { $seen[$key].running = $true }
        return
    }
    $obj = [PSCustomObject]@{ name = $name.Trim(); exe = $exe; process = [IO.Path]::GetFileName($exe); running = [bool]$running }
    $seen[$key] = $obj
    $list.Add($obj)
}

# 1. Currently running desktop apps with visible window title
Get-Process | Where-Object { $_.MainWindowTitle -and $_.Path } | ForEach-Object {
    $disp = if ($_.Description) { $_.Description } else { $_.ProcessName }
    Add-Item $disp $_.Path $true
}

# 2. Start Menu & Desktop shortcuts
foreach ($dir in @(
    "$env:APPDATA\Microsoft\Windows\Start Menu\Programs",
    'C:\ProgramData\Microsoft\Windows\Start Menu\Programs',
    "$env:USERPROFILE\Desktop"
)) {
    Get-ChildItem -LiteralPath $dir -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            $sc = $sh.CreateShortcut($_.FullName)
            $nm = $_.BaseName
            if ($nm -match '卸载|Uninstall|配置|修复|向导|帮助|Help|Documentation|Manual|Docs|Prompt') { return }
            Add-Item $nm $sc.TargetPath $false
        } catch { }
    }
}

$list | ConvertTo-Json -Compress -Depth 4
"""
    try:
        p = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_code],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=15,
            creationflags=0x08000000,
        )
        raw = (p.stdout or "").strip()
        if not raw:
            return []
        parsed = json.loads(raw)
        if isinstance(parsed, dict):
            parsed = [parsed]
    except Exception:
        return []

    items = []
    icon_jobs = []
    for it in parsed:
        exe = it.get("exe") or ""
        proc = (it.get("process") or "").strip()
        if not exe or not proc:
            continue
        if os.path.normcase(os.path.abspath(exe)) in existing_exes or proc.lower() in existing_procs:
            continue
        slug = "disc-" + hashlib.md5(proc.lower().encode("utf-8")).hexdigest()[:10]
        icon_jobs.append((slug, exe))
        items.append({
            "id": slug,
            "name": it.get("name") or os.path.splitext(proc)[0],
            "exe": exe,
            "process": proc,
            "running": bool(it.get("running", False)),
            "icon_url": "/api/icon/" + slug,
        })

    icon_extract.extract_icons_batch(icon_jobs)
    items.sort(key=lambda x: (not x["running"], x["name"].lower()))
    return items


class RuntimeState:
    def __init__(self, token):
        self.token = token
        self.lock = threading.Lock()
        self.last_up = None
        self.last_down = None
        self.last_ts = None
        self.up_speed = 0
        self.down_speed = 0
        self.last_ping = time.time()
        self.proc_cache_ts = 0.0
        self.proc_cache = {"sing_box": False, "proxy_bridge": False}
        self.helper_cache_ts = 0.0
        self.helper_cache_val = False
        self.pb_timer = None

    def get_helper_installed(self):
        now = time.time()
        with self.lock:
            if self.helper_cache_ts > 0 and (now - self.helper_cache_ts < 30.0):
                return self.helper_cache_val
        val = check_helper_installed()
        with self.lock:
            self.helper_cache_val = val
            self.helper_cache_ts = now
        return val

    def touch_ping(self):
        with self.lock:
            self.last_ping = time.time()

    def schedule_pb_reload(self, delay=0.55):
        """Debounce rapid toggle clicks so ProxyBridge reloads once smoothly."""
        def _fire():
            try:
                with open(os.path.join(STATE_DIR, "pb-reload.flag"), "w", encoding="utf-8") as f:
                    f.write("1")
            except Exception:
                pass

        with self.lock:
            if self.pb_timer is not None:
                self.pb_timer.cancel()
            t = threading.Timer(delay, _fire)
            t.daemon = True
            self.pb_timer = t
            t.start()

    def get_procs(self):
        now = time.time()
        with self.lock:
            if now - self.proc_cache_ts < 2.5:
                return dict(self.proc_cache)
        res = {
            "sing_box": check_proc_running("sing-box.exe"),
            "proxy_bridge": check_proc_running("ProxyBridge_CLI.exe") or check_proc_running("ProxyBridge.exe"),
        }
        with self.lock:
            self.proc_cache = res
            self.proc_cache_ts = now
        return dict(res)

    def update_traffic(self, up_total, down_total):
        now = time.time()
        with self.lock:
            if self.last_ts is not None and now > self.last_ts:
                dt = now - self.last_ts
                du = max(0, up_total - (self.last_up or 0))
                dd = max(0, down_total - (self.last_down or 0))
                self.up_speed = int(du / dt)
                self.down_speed = int(dd / dt)
            self.last_up = up_total
            self.last_down = down_total
            self.last_ts = now
            return self.up_speed, self.down_speed


def build_apps_payload():
    data = _load_app_rules()
    apps = data.get("apps", [])
    icon_extract.extract_icons_batch([(a["id"], a.get("exe", "")) for a in apps])
    out_apps = []
    icon_dir = _icon_dir()
    for a in apps:
        png = os.path.join(icon_dir, icon_extract.icon_filename(a["id"]))
        has_icon = os.path.exists(png) and os.path.getsize(png) > 0
        out_apps.append({
            "id": a["id"],
            "name": a.get("name") or a["id"],
            "category": a.get("category") or "custom",
            "desc": a.get("desc") or "",
            "exe": a.get("exe") or "",
            "processes": a.get("processes") or "",
            "enabled": bool(a.get("enabled", False)),
            "builtin": bool(a.get("builtin", False)),
            "has_icon": has_icon,
            "icon_url": ("/api/icon/" + urllib.parse.quote(a["id"], safe="")) if has_icon else "",
        })
    return {
        "github_global": bool(data.get("github_global", True)),
        "enabled_count": sum(1 for a in out_apps if a["enabled"]),
        "total_count": len(out_apps),
        "apps": out_apps,
    }


def build_nodes_payload():
    routing = read_json(_routing_path(), {})
    all_nodes, parse_errors = gen_config.load_all_nodes(routing, APP_ROOT)
    tag_map = read_singbox_tag_map()
    nodes_map_data = read_json(os.path.join(STATE_DIR, "nodes-map.json"), {}).get("nodes", [])
    map_by_tag = {m["tag"]: m for m in nodes_map_data if m.get("tag")}
    by_id = {n["id"]: n for n in all_nodes}
    by_addr_port = {(n["address"], int(n["port"]), n["protocol"]): n for n in all_nodes}

    clash_proxies = {}
    clash_ok = False
    try:
        clash_proxies = clash_req("GET", "/proxies", timeout=2.0).get("proxies", {})
        clash_ok = True
    except Exception:
        pass

    proxy_group = clash_proxies.get("proxy", {})
    is_single_direct_proxy = (proxy_group.get("type") or "").lower() not in ("selector", "urltest")
    current_tag = "proxy" if (clash_ok and is_single_direct_proxy and "proxy" in tag_map) else (proxy_group.get("now") or "")
    members = proxy_group.get("all") or []

    cards = []
    seen_ids = set()

    if "auto-best" in clash_proxies:
        ag = clash_proxies["auto-best"]
        hist = ag.get("history") or []
        delay = hist[-1].get("delay") if hist else None
        resolved_tag = ag.get("now") or ""
        resolved_meta = map_by_tag.get(resolved_tag, {})
        cards.append({
            "tag": "auto-best",
            "kind": "urltest",
            "id": "",
            "protocol": "auto",
            "source": "auto",
            "remarks": "自动择优 · 全节点延迟优选 (auto-best)",
            "subtitle": "当前指向: " + (resolved_meta.get("remarks") or resolved_tag or "测速中"),
            "address": "auto",
            "port": 0,
            "security": "urltest",
            "network": "auto",
            "delay": delay if delay and delay > 0 else None,
            "active": current_tag == "auto-best",
            "loaded": True,
            "members": ag.get("all") or [],
        })

    ordered_tags = [t for t in members if t in tag_map] + [
        t for t in sorted(tag_map.keys()) if t not in members
    ]
    for tag in ordered_tags:
        info = tag_map[tag]
        meta = map_by_tag.get(tag, {})
        nid = meta.get("id") or ""
        dbn = by_id.get(nid)
        if not dbn:
            info_proto = info.get("protocol") or ""
            if info_proto:
                cand = by_addr_port.get((info["server"], info["port"], info_proto))
                if cand:
                    dbn = cand
                    nid = cand["id"]
        if not dbn:
            for proto_guess in ("vless", "trojan", "vmess", "shadowsocks", "hysteria2"):
                cand = by_addr_port.get((info["server"], info["port"], proto_guess))
                if cand:
                    dbn = cand
                    nid = cand["id"]
                    break
        cinfo = clash_proxies.get(tag, {})
        hist = cinfo.get("history") or []
        delay = hist[-1].get("delay") if hist else None
        if nid:
            seen_ids.add(nid)
        remarks = (dbn["remarks"] if dbn else (meta.get("remarks") or "%s:%s" % (info["server"], info["port"])))
        proto = (dbn["protocol"] if dbn else (meta.get("protocol") or info.get("protocol") or "node"))
        sec = (dbn["security"] if dbn else (meta.get("security") or "tls"))
        default_net = "udp" if proto == "hysteria2" else "tcp"
        net = (dbn["network"] if dbn else (meta.get("network") or default_net))
        src = (dbn["source"] if dbn else (meta.get("source") or "nodes.txt"))
        cards.append({
            "tag": tag,
            "kind": proto,
            "id": nid,
            "protocol": proto,
            "source": src,
            "remarks": remarks,
            "subtitle": "%s:%s" % (info["server"], info["port"]),
            "address": info["server"],
            "port": info["port"],
            "security": sec,
            "network": net,
            "delay": delay if delay and delay > 0 else None,
            "active": current_tag == tag,
            "loaded": True,
        })

    for dbn in all_nodes:
        if dbn["id"] not in seen_ids:
            cards.append({
                "tag": "",
                "kind": dbn["protocol"],
                "id": dbn["id"],
                "protocol": dbn["protocol"],
                "source": dbn["source"],
                "remarks": dbn["remarks"],
                "subtitle": "%s:%s" % (dbn["address"], dbn["port"]),
                "address": dbn["address"],
                "port": dbn["port"],
                "security": dbn["security"],
                "network": dbn["network"],
                "delay": None,
                "active": False,
                "loaded": False,
            })

    return {
        "clash_ok": clash_ok,
        "selector_type": proxy_group.get("type") or "",
        "current_tag": current_tag,
        "routing_node_id": routing.get("node_id") or "",
        "parse_errors": parse_errors,
        "nodes": cards,
    }

def make_handler(runtime, index_html_bytes):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            pass

        def _check_origin(self):
            host = (self.headers.get("Host") or "").split(":")[0].lower()
            return host in ("127.0.0.1", "localhost")

        def _expected_port(self):
            host_header = (self.headers.get("Host") or "").strip()
            if ":" in host_header:
                return host_header.rsplit(":", 1)[1]
            try:
                return str(self.server.server_port)
            except Exception:
                return "80"

        def _check_write_origin(self):
            """v2.3 CSRF hardening for all non-GET writes (do_POST).

            - Sec-Fetch-Site: reject 'cross-site' outright.
            - Origin / Referer: when present they must be loopback (127.0.0.1 or
              localhost), http(s), and the same port as this UI server.
            """
            sfs = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()
            if sfs == "cross-site":
                return False, "forbidden_cross_site"
            expected_port = self._expected_port()
            for hname in ("Origin", "Referer"):
                val = (self.headers.get(hname) or "").strip()
                if not val:
                    continue
                if val.lower() == "null":
                    return False, "forbidden_origin"
                try:
                    u = urllib.parse.urlsplit(val)
                except Exception:
                    return False, "forbidden_origin"
                if u.scheme not in ("http", "https"):
                    return False, "forbidden_origin"
                host = (u.hostname or "").lower()
                if host not in ("127.0.0.1", "localhost"):
                    return False, "forbidden_origin"
                port = u.port
                if port is None:
                    port = 443 if u.scheme == "https" else 80
                if str(port) != expected_port:
                    return False, "forbidden_origin"
            return True, ""

        def _check_token(self):
            return self.headers.get("X-UI-Token") == runtime.token

        def _send_json(self, code, obj):
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _read_body(self):
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0 or length > 1024 * 256:
                return {}
            raw = self.rfile.read(length)
            try:
                return json.loads(raw.decode("utf-8"))
            except Exception:
                return {}

        def do_GET(self):
            if not self._check_origin():
                self.send_error(403)
                return
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path

            if path in ("/", "/index.html"):
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(index_html_bytes)))
                self.end_headers()
                self.wfile.write(index_html_bytes)
                return

            if path.startswith("/api/icon/"):
                key = urllib.parse.unquote(path[len("/api/icon/"):])
                fname = icon_extract.icon_filename(key)
                fp = os.path.join(_icon_dir(), fname)
                if os.path.exists(fp) and os.path.isfile(fp):
                    with open(fp, "rb") as f:
                        raw = f.read()
                    self.send_response(200)
                    self.send_header("Content-Type", "image/png")
                    self.send_header("Cache-Control", "public, max-age=3600")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)
                else:
                    self.send_error(404)
                return

            if path == "/api/health":
                self._send_json(200, {"ok": True, "app": "PerAppProxyUI", "pid": os.getpid()})
                return

            if not self._check_token():
                self._send_json(401, {"ok": False, "error": "unauthorized"})
                return

            if path == "/api/mode":
                runtime.touch_ping()
                self._send_json(200, {"ok": True, **_build_mode_payload(runtime)})
                return

            if path == "/api/overview":
                runtime.touch_ping()
                routing = read_json(_routing_path(), {})
                status = read_json(_status_path(), {})
                procs = runtime.get_procs()
                mode_info = _build_mode_payload(runtime, procs=procs)
                version = ""
                up_total = 0
                down_total = 0
                conn_count = 0
                clash_ok = False
                try:
                    v = clash_req("GET", "/version", timeout=1.5)
                    version = v.get("version") or ""
                    c = clash_req("GET", "/connections", timeout=1.5)
                    up_total = int(c.get("uploadTotal") or 0)
                    down_total = int(c.get("downloadTotal") or 0)
                    conn_count = len(c.get("connections") or [])
                    clash_ok = True
                except Exception:
                    pass
                up_speed, down_speed = runtime.update_traffic(up_total, down_total)
                nodes_info = build_nodes_payload()
                active_node = next((n for n in nodes_info["nodes"] if n["active"]), None)
                cport = int(routing.get("clash_port") or 9090)
                st_state = "running" if (clash_ok and procs["sing_box"]) else (status.get("state") or "stopped")
                if not nodes_info["nodes"] and not procs["sing_box"]:
                    st_state = "unconfigured"
                self._send_json(200, {
                    "ok": True,
                    "enabled": bool(routing.get("enabled", True)),
                    "state": st_state,
                    "status_message": status.get("message") or "",
                    "port": int(routing.get("local_port") or 18080),
                    "clash_api": "127.0.0.1:%d" % cport,
                    "clash_ok": clash_ok,
                    "core_version": version or "sing-box",
                    "core_pid": status.get("core_pid"),
                    "sing_box_running": procs["sing_box"],
                    "proxy_bridge_running": procs["proxy_bridge"],
                    "system_proxy_enabled": win_system_proxy_enabled(),
                    "active_node": active_node,
                    "node_count": len(nodes_info["nodes"]),
                    "connections": conn_count,
                    "upload_total": up_total,
                    "download_total": down_total,
                    "upload_speed": up_speed,
                    "download_speed": down_speed,
                    "mode": mode_info,
                    "updated": time.strftime("%H:%M:%S"),
                })
                return

            if path == "/api/nodes":
                runtime.touch_ping()
                self._send_json(200, {"ok": True, **build_nodes_payload()})
                return

            if path == "/api/nodes/config":
                runtime.touch_ping()
                routing = read_json(_routing_path(), {})
                nt_text = ""
                nt_path = _nodes_txt_path()
                if os.path.exists(nt_path):
                    try:
                        with open(nt_path, "r", encoding="utf-8-sig") as f:
                            nt_text = f.read()
                    except Exception:
                        nt_text = ""
                self._send_json(200, {
                    "ok": True,
                    "nodes_text": nt_text,
                    "v2rayN_dir": routing.get("v2rayN_dir") or "",
                    "local_port": int(routing.get("local_port") or 18080),
                })
                return

            if path == "/api/apps":
                runtime.touch_ping()
                self._send_json(200, {"ok": True, **build_apps_payload()})
                return

            if path == "/api/apps/discover":
                runtime.touch_ping()
                data = _load_app_rules()
                items = discover_installed_apps(data.get("apps", []))
                self._send_json(200, {"ok": True, "items": items})
                return

            if path == "/api/connections":
                runtime.touch_ping()
                try:
                    c = clash_req("GET", "/connections", timeout=2.0)
                    conns = []
                    for item in c.get("connections") or []:
                        meta = item.get("metadata") or {}
                        host = meta.get("host") or meta.get("destinationIP") or ""
                        conns.append({
                            "id": item.get("id") or "",
                            "host": host,
                            "port": meta.get("destinationPort") or "",
                            "network": (meta.get("network") or "").upper(),
                            "chains": item.get("chains") or [],
                            "upload": int(item.get("upload") or 0),
                            "download": int(item.get("download") or 0),
                            "start": item.get("start") or "",
                            "rule": item.get("rule") or "",
                        })
                    conns.sort(key=lambda x: x["upload"] + x["download"], reverse=True)
                    self._send_json(200, {
                        "ok": True,
                        "upload_total": int(c.get("uploadTotal") or 0),
                        "download_total": int(c.get("downloadTotal") or 0),
                        "connections": conns[:150],
                    })
                except Exception as e:
                    self._send_json(200, {"ok": False, "error": str(e), "connections": []})
                return

            if path == "/api/logs":
                runtime.touch_ping()
                qs = urllib.parse.parse_qs(parsed.query)
                src = (qs.get("source") or ["core"])[0]
                if src == "tun":
                    fp = os.path.join(TUN_HOME, "logs", "tun-helper.log")
                elif src == "controller":
                    fp = os.path.join(LOG_DIR, "controller.log")
                else:
                    fp = os.path.join(LOG_DIR, "core.log")
                self._send_json(200, {
                    "ok": True,
                    "source": src,
                    "path": fp,
                    "lines": tail_file(fp, 250),
                })
                return

            self._send_json(404, {"ok": False, "error": "not_found"})

        def do_POST(self):
            if not self._check_origin():
                self._send_json(403, {"ok": False, "error": "forbidden_origin"})
                return
            write_ok, write_err = self._check_write_origin()
            if not write_ok:
                self._send_json(403, {"ok": False, "error": write_err})
                return
            if not self._check_token():
                self._send_json(401, {"ok": False, "error": "unauthorized"})
                return
            path = urllib.parse.urlparse(self.path).path
            body = self._read_body()
            runtime.touch_ping()

            if path == "/api/ping":
                self._send_json(200, {"ok": True})
                return

            if path == "/api/nodes/config":
                nodes_text = str(body.get("nodes_text") or "")
                v2_dir = str(body.get("v2rayN_dir") or "").strip().strip('"')
                rpath = _routing_path()
                nt_path = _nodes_txt_path()
                routing = read_json(rpath, {})
                new_routing = dict(routing)
                new_routing["v2rayN_dir"] = v2_dir
                new_routing.setdefault("local_port", 18080)
                new_routing.setdefault("clash_port", 9090)
                new_routing.setdefault("selector_mode", True)
                new_routing.setdefault("auto_failover", False)
                new_routing.setdefault("enabled", True)

                os.makedirs(CONFIG_DIR, exist_ok=True)
                old_txt = None
                if os.path.exists(nt_path):
                    try:
                        with open(nt_path, "r", encoding="utf-8-sig") as f:
                            old_txt = f.read()
                    except Exception:
                        old_txt = ""

                try:
                    with open(nt_path, "w", encoding="utf-8", newline="\n") as f:
                        f.write(nodes_text)
                    nodes, errs = gen_config.load_all_nodes(new_routing, APP_ROOT)
                    if not nodes:
                        if errs:
                            raise RuntimeError("；".join(errs[:3]))
                        new_routing["node_id"] = ""
                        write_json_atomic(rpath, new_routing)
                        os.makedirs(STATE_DIR, exist_ok=True)
                        with open(os.path.join(STATE_DIR, "reload.flag"), "w", encoding="utf-8") as rf:
                            rf.write("1")
                        self._send_json(200, {
                            "ok": True,
                            "count": 0,
                            "warnings": errs,
                            "message": "已保存（当前节点为空，内核已待机）",
                        })
                        return

                    if not any(n["id"] == new_routing.get("node_id") for n in nodes):
                        new_routing["node_id"] = nodes[0]["id"]
                    new_routing["enabled"] = True

                    cfg, _, _, _, _ = gen_config.build(new_routing, APP_ROOT, mode="perapp")
                    os.makedirs(STATE_DIR, exist_ok=True)
                    fd, tmp_cfg = tempfile.mkstemp(prefix="sbcheck-", suffix=".json", dir=STATE_DIR)
                    os.close(fd)
                    try:
                        with open(tmp_cfg, "w", encoding="utf-8", newline="\n") as tf:
                            json.dump(cfg, tf, ensure_ascii=False, indent=2)
                        if os.path.exists(SING_BOX_EXE):
                            cp = subprocess.run(
                                [SING_BOX_EXE, "check", "-c", tmp_cfg],
                                capture_output=True,
                                text=True,
                                encoding="utf-8",
                                errors="replace",
                                creationflags=0x08000000,
                                timeout=10,
                            )
                            if cp.returncode != 0:
                                err_msg = (cp.stdout + "\n" + cp.stderr).strip().splitlines()[-1] if (cp.stdout or cp.stderr) else "sing-box 配置校验未通过"
                                raise RuntimeError(err_msg)
                    finally:
                        try:
                            os.remove(tmp_cfg)
                        except Exception:
                            pass

                    write_json_atomic(rpath, new_routing)
                    with open(os.path.join(STATE_DIR, "reload.flag"), "w", encoding="utf-8") as rf:
                        rf.write("1")
                    msg = "已保存并解析 %d 个有效节点，正在热重载内核…" % len(nodes)
                    if errs:
                        msg += "（另有 %d 条跳过）" % len(errs)
                    self._send_json(200, {"ok": True, "count": len(nodes), "warnings": errs, "message": msg})
                except Exception as e:
                    if old_txt is not None:
                        try:
                            with open(nt_path, "w", encoding="utf-8", newline="\n") as f:
                                f.write(old_txt)
                        except Exception:
                            pass
                    self._send_json(400, {"ok": False, "error": str(e)})
                return

            if path == "/api/mode":
                target_mode = str(body.get("mode") or "").strip()
                if target_mode not in modes.VALID_MODES:
                    self._send_json(400, {"ok": False, "error": "非法模式，仅支持 perapp / tun / game / pure"})
                    return
                mode_st = read_json(_mode_state_path(), {})
                phase = mode_st.get("phase") or "idle"
                if phase != "idle":
                    self._send_json(409, {"ok": False, "error": "正在切换模式，请稍后再试", "phase": phase})
                    return
                if target_mode in ("tun", "pure"):
                    if not runtime.get_helper_installed():
                        self._send_json(503, {"ok": False, "error": "未安装提权助手，请先运行管理员安装脚本 setup-elevated.ps1"})
                        return
                if target_mode == "tun":
                    modes_cfg = _load_modes_cfg()
                    if modes_cfg["game_guard"]["enabled"]:
                        hit = find_running_guarded_process(modes_cfg["game_guard"]["processes"])
                        if hit:
                            self._send_json(409, {"ok": False, "error": "检测到 %s 运行中，拒绝切换 TUN" % hit})
                            return
                req_id = _write_mode_request(target_mode, source="ui")
                self._send_json(202, {"ok": True, "req_id": req_id, "mode": target_mode})
                return

            if path == "/api/mode/guard":
                ok, res = modes.validate_modes_patch(body)
                if not ok:
                    self._send_json(400, {"ok": False, "error": res})
                    return
                modes_cfg = _load_modes_cfg()
                modes_cfg["game_guard"].update(res)
                saved = _save_modes_cfg(modes_cfg)
                self._send_json(200, {"ok": True, "game_guard": saved["game_guard"]})
                return

            if path == "/api/apps/toggle":
                data = _load_app_rules()
                cur_mode = _build_mode_payload(runtime)["mode"]
                pb_paused = cur_mode in ("tun", "pure")
                paused_label = "全域 TUN" if cur_mode == "tun" else "游戏·零驱动"
                if "github_global" in body:
                    data["github_global"] = bool(body["github_global"])
                    _save_app_rules(data)
                    runtime.schedule_pb_reload()
                    resp = {
                        "ok": True,
                        "github_global": data["github_global"],
                        "message": "GitHub 全局代理已" + ("开启" if data["github_global"] else "关闭"),
                    }
                    if pb_paused:
                        resp["deferred"] = True
                        resp["message"] = "已保存；当前为%s，切回分应用后生效" % paused_label
                    self._send_json(200, resp)
                    return

                app_id = str(body.get("id") or "").strip()
                enabled = bool(body.get("enabled", False))
                target = None
                for a in data.get("apps", []):
                    if a.get("id") == app_id:
                        a["enabled"] = enabled
                        target = a
                        break
                if target is None:
                    self._send_json(404, {"ok": False, "error": "app not found"})
                    return
                _save_app_rules(data)
                runtime.schedule_pb_reload()
                resp = {
                    "ok": True,
                    "id": app_id,
                    "enabled": enabled,
                    "name": target.get("name") or app_id,
                    "message": "%s 已切为%s" % (target.get("name") or app_id, "走代理" if enabled else "直连"),
                }
                if pb_paused:
                    resp["deferred"] = True
                    resp["message"] = "已保存；当前为%s，切回分应用后生效" % paused_label
                self._send_json(200, resp)
                return

            if path == "/api/apps/add":
                name = str(body.get("name") or "").strip()
                exe = str(body.get("exe") or "").strip()
                proc = str(body.get("process") or "").strip()
                if not proc and exe:
                    proc = os.path.basename(exe)
                if not name or not proc:
                    self._send_json(400, {"ok": False, "error": "缺少程序名或进程名"})
                    return
                data = _load_app_rules()
                slug = "app-" + re.sub(r"[^a-z0-9]+", "-", os.path.splitext(proc)[0].lower()).strip("-")
                if not slug or slug == "app-":
                    slug = "app-" + hashlib.md5(proc.lower().encode("utf-8")).hexdigest()[:8]
                existing_ids = {a.get("id") for a in data.get("apps", [])}
                base_slug = slug
                n = 2
                while slug in existing_ids:
                    slug = "%s-%d" % (base_slug, n)
                    n += 1
                new_app = {
                    "id": slug,
                    "name": name,
                    "category": "custom",
                    "desc": proc,
                    "exe": exe,
                    "processes": proc,
                    "enabled": bool(body.get("enabled", True)),
                    "builtin": False,
                }
                data.setdefault("apps", []).append(new_app)
                _save_app_rules(data)
                if exe:
                    icon_extract.extract_icons_batch([(slug, exe)])
                runtime.schedule_pb_reload()
                cur_mode_add = _build_mode_payload(runtime)["mode"]
                resp = {"ok": True, "app": new_app, "message": "已添加 " + name}
                if cur_mode_add in ("tun", "pure"):
                    resp["deferred"] = True
                    resp["message"] = "已保存；当前为%s，切回分应用后生效" % ("全域 TUN" if cur_mode_add == "tun" else "游戏·零驱动")
                self._send_json(200, resp)
                return

            if path == "/api/apps/remove":
                app_id = str(body.get("id") or "").strip()
                data = _load_app_rules()
                before = len(data.get("apps", []))
                data["apps"] = [a for a in data.get("apps", []) if not (a.get("id") == app_id and not a.get("builtin"))]
                if len(data["apps"]) == before:
                    self._send_json(400, {"ok": False, "error": "内置推荐程序不可删除，直接关闭开关即可"})
                    return
                _save_app_rules(data)
                runtime.schedule_pb_reload()
                cur_mode_rm = _build_mode_payload(runtime)["mode"]
                resp = {"ok": True, "message": "已移除自定义程序"}
                if cur_mode_rm in ("tun", "pure"):
                    resp["deferred"] = True
                    resp["message"] = "已保存；当前为%s，切回分应用后生效" % ("全域 TUN" if cur_mode_rm == "tun" else "游戏·零驱动")
                self._send_json(200, resp)
                return

            if path == "/api/nodes/select":
                tag = str(body.get("tag") or "").strip()
                node_id = str(body.get("id") or "").strip()
                if not tag:
                    if node_id:
                        routing = read_json(_routing_path(), {})
                        routing["node_id"] = node_id
                        routing["selector_mode"] = True
                        write_json_atomic(_routing_path(), routing)
                        with open(os.path.join(STATE_DIR, "reload.flag"), "w", encoding="utf-8") as rf:
                            rf.write("1")
                        self._send_json(200, {"ok": True, "mode": "reload", "message": "新节点已写入配置并触发内核热重载"})
                        return
                    self._send_json(400, {"ok": False, "error": "missing tag"})
                    return
                try:
                    clash_req("PUT", "/proxies/proxy", {"name": tag}, timeout=3.0)
                    if node_id:
                        routing = read_json(_routing_path(), {})
                        routing["node_id"] = node_id
                        routing["selector_mode"] = True
                        write_json_atomic(_routing_path(), routing)
                        with open(os.path.join(STATE_DIR, "sync.flag"), "w", encoding="utf-8") as sf:
                            sf.write("1")
                    self._send_json(200, {
                        "ok": True,
                        "mode": "hot",
                        "tag": tag,
                        "message": "已零断流热切换至 " + tag,
                    })
                except Exception as e:
                    self._send_json(500, {"ok": False, "error": "热切换失败: " + str(e)})
                return

            if path == "/api/nodes/test":
                info = build_nodes_payload()
                targets = [n["tag"] for n in info["nodes"] if n.get("loaded") and n.get("tag")]

                def test_one(t):
                    q = urllib.parse.quote(t, safe="")
                    url = "/proxies/%s/delay?url=%s&timeout=5000" % (
                        q,
                        urllib.parse.quote("https://www.google.com/generate_204", safe=""),
                    )
                    try:
                        r = clash_req("GET", url, timeout=6.5)
                        d = int(r.get("delay") or 0)
                        return t, (d if d > 0 else -1)
                    except Exception:
                        return t, -1

                results = {}
                with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
                    for tag, delay in ex.map(test_one, targets):
                        results[tag] = delay
                self._send_json(200, {"ok": True, "delays": results})
                return

            if path == "/api/diag":
                routing = read_json(_routing_path(), {})
                mode_info = _build_mode_payload(runtime)
                port = int(routing.get("local_port") or 18080)
                proxy_url = "http://127.0.0.1:%d" % port

                def check_google():
                    rc, out, err, ms = run_curl(
                        ["-sS", "-m", "7", "-o", "NUL", "-w", "%{http_code}", "-x", proxy_url, "https://www.google.com/generate_204"],
                        timeout=8,
                    )
                    return {"ok": rc == 0 and out == "204", "code": out or str(rc), "ms": ms, "err": err}

                def check_proxy_ip():
                    for u in ("https://api.ipify.org", "https://ifconfig.me/ip"):
                        rc, out, err, ms = run_curl(["-sS", "-m", "7", "-x", proxy_url, u], timeout=8)
                        if rc == 0 and out and len(out) < 64:
                            return {"ok": True, "ip": out.strip(), "ms": ms}
                    return {"ok": False, "ip": "获取失败", "ms": 0}

                def check_direct():
                    rc, out, err, ms = run_curl(
                        ["-sS", "-m", "6", "--noproxy", "*", "-o", "NUL", "-w", "%{http_code}", "https://www.baidu.com"],
                        timeout=7,
                    )
                    ip_rc, ip_out, _, _ = run_curl(["-sS", "-m", "6", "--noproxy", "*", "https://myip.ipip.net"], timeout=7)
                    return {
                        "ok": rc == 0 and out == "200",
                        "code": out or str(rc),
                        "ms": ms,
                        "info": ip_out[:80] if ip_rc == 0 and ip_out else "",
                    }

                with concurrent.futures.ThreadPoolExecutor(max_workers=3) as ex:
                    fg = ex.submit(check_google)
                    fp = ex.submit(check_proxy_ip)
                    fd = ex.submit(check_direct)
                    self._send_json(200, {
                        "ok": True,
                        "mode": mode_info["mode"],
                        "tun_adapter": mode_info["tun_adapter"],
                        "google_204": fg.result(),
                        "proxy_egress": fp.result(),
                        "direct_cn": fd.result(),
                        "system_proxy_off": not win_system_proxy_enabled(),
                    })
                return

            if path == "/api/rules/open-proxybridge":
                if _build_mode_payload(runtime)["mode"] == "pure":
                    self._send_json(409, {"ok": False, "error": "当前为游戏·零驱动模式：ProxyBridge 已停用，请先切回分应用模式"})
                    return
                vbs = os.path.join(APP_ROOT, "app", "open-rules.vbs")
                try:
                    subprocess.Popen(
                        [os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32", "wscript.exe"), "//nologo", vbs],
                        creationflags=0x08000000,
                    )
                    self._send_json(200, {"ok": True})
                except Exception as e:
                    self._send_json(500, {"ok": False, "error": str(e)})
                return

            if path == "/api/connections/close":
                cid = str(body.get("id") or "").strip()
                target = "/connections/" + urllib.parse.quote(cid, safe="") if cid else "/connections"
                try:
                    clash_req("DELETE", target, timeout=3.0)
                    self._send_json(200, {"ok": True})
                except Exception as e:
                    self._send_json(500, {"ok": False, "error": str(e)})
                return

            if path == "/api/core/reload":
                try:
                    with open(os.path.join(STATE_DIR, "reload.flag"), "w", encoding="utf-8") as rf:
                        rf.write("1")
                    self._send_json(200, {"ok": True, "message": "已通知守护控制器热重载 sing-box（约 1-2 秒）"})
                except Exception as e:
                    self._send_json(500, {"ok": False, "error": str(e)})
                return

            if path == "/api/core/toggle":
                enable = bool(body.get("enabled", True))
                if not enable:
                    cur_mode = _build_mode_payload(runtime)["mode"]
                    if cur_mode != "perapp":
                        _write_mode_request("perapp", source="ui")
                        self._send_json(409, {"ok": False, "error": "请先切回分应用模式"})
                        return
                try:
                    routing = read_json(_routing_path(), {})
                    routing["enabled"] = enable
                    write_json_atomic(_routing_path(), routing)
                    with open(os.path.join(STATE_DIR, "reload.flag"), "w", encoding="utf-8") as rf:
                        rf.write("1")
                    self._send_json(200, {"ok": True, "enabled": enable})
                except Exception as e:
                    self._send_json(500, {"ok": False, "error": str(e)})
                return

            self._send_json(404, {"ok": False, "error": "not_found"})

    return Handler


class ReusableThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def find_edge():
    for p in EDGE_CANDIDATES:
        if os.path.exists(p):
            return p
    return ""


def find_free_port(preferred=18099):
    for port in (preferred, 0):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            try:
                s.bind(("127.0.0.1", port))
                return s.getsockname()[1]
            except OSError:
                continue
    return 0


UI_WINDOW_TITLE = "PerAppProxy · 分应用代理控制台"


def _probe_running_ui():
    """Verify via state/ui.json + loopback /api/health that our UI server is genuinely alive."""
    sp = _ui_state_path()
    info = read_json(sp, {})
    port = int(info.get("port") or 0)
    pid = int(info.get("pid") or 0)
    if port <= 0 or pid <= 0:
        return None
    try:
        req = urllib.request.Request("http://127.0.0.1:%d/api/health" % port, method="GET")
        with DIRECT_OPENER.open(req, timeout=0.6) as resp:
            data = json.loads(resp.read().decode("utf-8", errors="replace"))
        if data.get("ok") and data.get("app") == "PerAppProxyUI" and int(data.get("pid") or 0) == pid:
            return info
    except Exception:
        pass
    try:
        if os.path.exists(sp):
            os.remove(sp)
    except Exception:
        pass
    return None


def bring_existing_window_to_front():
    """Only focus an existing console window when our own UI server is genuinely alive."""
    if not _probe_running_ui():
        return False
    try:
        user32 = ctypes.windll.user32
        found = []

        @ctypes.WINFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)
        def enum_cb(hwnd, _):
            if user32.IsWindowVisible(hwnd):
                cls_buf = ctypes.create_unicode_buffer(128)
                user32.GetClassNameW(hwnd, cls_buf, 128)
                if cls_buf.value in ("CabinetWClass", "ExploreWClass"):
                    return True
                length = user32.GetWindowTextLengthW(hwnd)
                if length > 0:
                    buf = ctypes.create_unicode_buffer(length + 1)
                    user32.GetWindowTextW(hwnd, buf, length + 1)
                    if UI_WINDOW_TITLE in buf.value:
                        found.append(hwnd)
                        return False
            return True

        user32.EnumWindows(enum_cb, 0)
        if found:
            hwnd = found[0]
            user32.ShowWindow(hwnd, 9)
            user32.SetForegroundWindow(hwnd)
            return True
    except Exception:
        pass
    return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=18099)
    ap.add_argument("--no-browser", action="store_true")
    args = ap.parse_args()

    if not args.no_browser and bring_existing_window_to_front():
        return 0

    index_path = os.path.join(UI_DIR, "index.html")
    if not os.path.exists(index_path):
        sys.stderr.write("Missing UI file: " + index_path + "\n")
        return 1

    token = secrets.token_hex(16)
    with open(index_path, "r", encoding="utf-8") as f:
        html_text = f.read().replace("__UI_TOKEN__", token)
    html_bytes = html_text.encode("utf-8")

    port = find_free_port(args.port)
    runtime = RuntimeState(token)
    server = ReusableThreadingHTTPServer(("127.0.0.1", port), make_handler(runtime, html_bytes))
    url = "http://127.0.0.1:%d/" % port

    os.makedirs(STATE_DIR, exist_ok=True)
    write_json_atomic(UI_STATE_PATH, {
        "pid": os.getpid(),
        "port": port,
        "url": url,
        "started": time.strftime("%Y-%m-%dT%H:%M:%S"),
    })

    srv_thread = threading.Thread(target=server.serve_forever, daemon=True)
    srv_thread.start()

    if args.no_browser:
        print(json.dumps({"ok": True, "url": url, "port": port, "token": token}), flush=True)
        try:
            while True:
                time.sleep(1)
        except KeyboardInterrupt:
            pass
        finally:
            server.shutdown()
        return 0

    edge = find_edge()
    profile_dir = os.path.join(STATE_DIR, "edge-ui-profile")
    os.makedirs(profile_dir, exist_ok=True)

    edge_proc = None
    if edge:
        si = subprocess.STARTUPINFO()
        si.dwFlags |= subprocess.STARTF_USESHOWWINDOW
        si.wShowWindow = 1
        edge_proc = subprocess.Popen(
            [
                edge,
                "--app=" + url,
                "--user-data-dir=" + profile_dir,
                "--window-size=1060,720",
                "--window-position=240,140",
                "--disable-extensions",
                "--no-first-run",
                "--no-default-browser-check",
                "--class=PerAppProxyUI",
            ],
            startupinfo=si,
        )
    else:
        os.startfile(url)

    try:
        start_ts = time.time()
        while True:
            time.sleep(1.5)
            if edge_proc is not None and edge_proc.poll() is not None:
                if time.time() - runtime.last_ping > 6.0 and time.time() - start_ts > 6.0:
                    break
            elif edge_proc is None:
                if time.time() - runtime.last_ping > 45.0 and time.time() - start_ts > 20.0:
                    break
    finally:
        try:
            server.shutdown()
        except Exception:
            pass
        try:
            if os.path.exists(UI_STATE_PATH):
                os.remove(UI_STATE_PATH)
        except Exception:
            pass
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        import traceback
        try:
            os.makedirs(LOG_DIR, exist_ok=True)
            with open(os.path.join(LOG_DIR, "ui-error.log"), "a", encoding="utf-8") as ef:
                ef.write("\n[%s]\n%s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), traceback.format_exc()))
        except Exception:
            pass
        raise
