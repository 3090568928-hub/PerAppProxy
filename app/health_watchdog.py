#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Zero-token read-only health watchdog for PerAppProxy v2.5.

Pure Python 3 stdlib, zero external dependencies, never prints credentials.
Performs 7 checks and exits 0 when healthy or 2 when any alert is raised.

Usage:
  python -B app/health_watchdog.py [--root PATH] [--heal-controller]
      [--clean-stale-proxy] [--min-alive-nodes 2] [--quiet-ok] [--json]
      [--no-cursor-write] [--tun-home PATH]
"""
import sys

sys.dont_write_bytecode = True

import argparse
import json
import os
import re
import socket
import subprocess
import time
import urllib.parse
import urllib.request

try:
    import winreg
except ImportError:  # pragma: no cover
    winreg = None

APP_DIR = os.path.dirname(os.path.abspath(__file__))
APP_ROOT_DEFAULT = os.path.dirname(APP_DIR)
DEFAULT_TUN_HOME = os.path.join(os.environ.get("ProgramData") or r"C:\ProgramData", "PerAppProxy")
CLASH_API_BASE = "http://127.0.0.1:9090"
TASK_NAME = "PerAppProxy-Controller"
HANDSHAKE_NEEDLE = "write handshake failure"
DELAY_TEST_URL = "https://www.google.com/generate_204"
WIN_INET_KEY = r"Software\Microsoft\Windows\CurrentVersion\Internet Settings"
SUPPORTED_NODE_TYPES = ("vless", "trojan", "vmess", "shadowsocks", "hysteria2")


def _read_json(path, default=None):
    try:
        with open(path, "r", encoding="utf-8-sig") as f:
            return json.load(f)
    except Exception:
        return {} if default is None else default


def _write_json_atomic(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def _default_get_process_cmdline(pid):
    if pid <= 0 or os.name != "nt":
        return None
    ps_cmd = (
        "$p = Get-CimInstance Win32_Process -Filter \"ProcessId=%d\" -ErrorAction SilentlyContinue; "
        "if ($p) { $p.CommandLine }" % int(pid)
    )
    try:
        p = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_cmd],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=5,
            creationflags=0x08000000,
        )
        out = (p.stdout or "").strip()
        return out if out else None
    except Exception:
        return None


def _default_run_schtasks_run(task_name):
    if os.name != "nt":
        return False, "not_windows"
    try:
        p = subprocess.run(
            ["schtasks.exe", "/Run", "/TN", task_name],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=8,
            creationflags=0x08000000,
        )
        return p.returncode == 0, (p.stdout + p.stderr).strip()
    except Exception as e:
        return False, str(e)


def _default_get_task_settings(task_name):
    if os.name != "nt":
        return {"exists": False}
    ps_cmd = (
        "$t = Get-ScheduledTask -TaskName '%s' -ErrorAction SilentlyContinue; "
        "if (-not $t) { @{exists=$false} | ConvertTo-Json -Compress } else { "
        "$s = $t.Settings; "
        "@{exists=$true; execution_time_limit=[string]$s.ExecutionTimeLimit; "
        "disallow_start_if_on_batteries=[bool]$s.DisallowStartIfOnBatteries; "
        "stop_if_going_on_batteries=[bool]$s.StopIfGoingOnBatteries; "
        "restart_count=[int]$s.RestartCount; "
        "restart_interval=[string]$s.RestartInterval; "
        "multiple_instances=[string]$s.MultipleInstances} | ConvertTo-Json -Compress }"
        % task_name.replace("'", "''")
    )
    try:
        p = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_cmd],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=8,
            creationflags=0x08000000,
        )
        raw = (p.stdout or "").strip()
        if not raw:
            return {"exists": False, "error": "empty_output"}
        return json.loads(raw)
    except Exception as e:
        return {"exists": False, "error": str(e)}


def _default_check_tcp_listen(host, port, timeout=0.6):
    try:
        with socket.create_connection((host, int(port)), timeout=timeout):
            return True
    except OSError:
        return False


def _default_clash_get(path, timeout=5.0):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    req = urllib.request.Request(CLASH_API_BASE + path, method="GET")
    with opener.open(req, timeout=timeout) as resp:
        raw = resp.read()
        if not raw:
            return {}
        return json.loads(raw.decode("utf-8", errors="replace"))


def _default_read_win_proxy():
    if winreg is None:
        return {"enabled": False, "server": ""}
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, WIN_INET_KEY) as k:
            try:
                enabled, _ = winreg.QueryValueEx(k, "ProxyEnable")
            except FileNotFoundError:
                enabled = 0
            try:
                server, _ = winreg.QueryValueEx(k, "ProxyServer")
            except FileNotFoundError:
                server = ""
            return {"enabled": bool(enabled), "server": str(server or "").strip()}
    except Exception:
        return {"enabled": False, "server": ""}


def _default_disable_win_proxy():
    if winreg is None:
        return False
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, WIN_INET_KEY, 0, winreg.KEY_SET_VALUE) as k:
            winreg.SetValueEx(k, "ProxyEnable", 0, winreg.REG_DWORD, 0)
        return True
    except Exception:
        return False


def parse_loopback_proxy_ports(proxy_server):
    """Extract loopback target ports from Windows ProxyServer string."""
    ports = []
    if not proxy_server:
        return ports
    parts = [p.strip() for p in re.split(r"[;,\s]+", str(proxy_server)) if p.strip()]
    for part in parts:
        val = part.split("=", 1)[1].strip() if "=" in part else part
        val = re.sub(r"^[a-zA-Z]+://", "", val)
        val = val.split("/", 1)[0]
        m = re.match(r"^(127\.0\.0\.1|localhost):(\d{1,5})$", val, re.IGNORECASE)
        if m:
            port = int(m.group(2))
            if 1 <= port <= 65535 and port not in ports:
                ports.append(port)
    return ports


def _add_alert(alerts, code, severity, detail):
    alerts.append({"code": code, "severity": severity, "detail": detail})


def _check_controller(root, routing, status, deps, heal_controller, alerts):
    manually_stopped = (routing.get("enabled") is False) or (str(status.get("state") or "") == "stopped")
    pid_path = os.path.join(root, "state", "controller.pid")
    pid = 0
    try:
        if os.path.isfile(pid_path):
            with open(pid_path, "r", encoding="utf-8-sig") as f:
                pid = int((f.read() or "").strip())
    except Exception:
        pid = 0

    cmdline = deps["get_process_cmdline"](pid) if pid > 0 else None
    alive = bool(pid > 0 and cmdline and "controller.ps1" in cmdline.lower())
    healed = False
    heal_msg = ""

    if not alive and not manually_stopped:
        _add_alert(alerts, "controller_down", "ALERT", "controller.ps1 未存活 (pid=%s)" % pid)
        if heal_controller:
            healed, heal_msg = deps["run_schtasks_run"](TASK_NAME)
    return {
        "ok": alive or manually_stopped,
        "alive": alive,
        "pid": pid,
        "manually_stopped": manually_stopped,
        "healed": healed,
        "heal_msg": heal_msg,
    }


def _check_task_hardened(deps, alerts):
    ts = deps["get_task_settings"](TASK_NAME) or {}
    if not ts.get("exists"):
        _add_alert(alerts, "task_not_hardened", "WARNING", "计划任务 %s 不存在或无法读取" % TASK_NAME)
        return {"ok": False, "exists": False, "issues": ["missing"]}
    issues = []
    etl = str(ts.get("execution_time_limit") or "")
    stop_bat = bool(ts.get("stop_if_going_on_batteries", True))
    restart_cnt = int(ts.get("restart_count") or 0)
    if etl != "PT0S":
        issues.append("ExecutionTimeLimit=%s" % (etl or "empty"))
    if stop_bat:
        issues.append("StopIfGoingOnBatteries=True")
    if restart_cnt <= 0:
        issues.append("RestartCount=%d" % restart_cnt)
    if issues:
        _add_alert(alerts, "task_not_hardened", "WARNING", "计划任务未加固: " + ", ".join(issues))
    return {
        "ok": len(issues) == 0,
        "exists": True,
        "execution_time_limit": etl,
        "stop_if_going_on_batteries": stop_bat,
        "restart_count": restart_cnt,
        "issues": issues,
    }


def _check_ports(routing, mode, manually_stopped, deps, alerts):
    if manually_stopped:
        return {"ok": True, "skipped": True, "targets": []}
    local_port = int(routing.get("local_port") or 18080)
    targets = [("mixed-in", "127.0.0.1", local_port), ("clash-api", "127.0.0.1", 9090)]
    if mode != "tun" and bool(routing.get("lan_proxy_enabled", False)):
        lan_ip = str(routing.get("lan_proxy_listen") or "").strip()
        lan_port = int(routing.get("lan_proxy_port") or 18088)
        if lan_ip:
            targets.append(("lan-mixed-in", lan_ip, lan_port))
    if mode in ("perapp", "game"):
        targets.append(("pb-relay", "127.0.0.1", 34010))

    results = []
    all_ok = True
    for name, host, port in targets:
        ok = bool(deps["check_tcp_listen"](host, port))
        results.append({"name": name, "host": host, "port": port, "listening": ok})
        if not ok:
            all_ok = False
            _add_alert(alerts, "port_down", "ALERT", "%s %s:%d 未监听" % (name, host, port))
    return {"ok": all_ok, "skipped": False, "targets": results}


def _check_clash_alive_nodes(manually_stopped, min_alive_nodes, deps, alerts):
    if manually_stopped:
        return {"ok": True, "skipped": True, "alive_count": 0, "total_count": 0, "proxy_now": "", "nodes": {}}
    try:
        proxies_resp = deps["clash_get"]("/proxies", timeout=4.0)
    except Exception as e:
        _add_alert(alerts, "clash_api_unreachable", "ALERT", "Clash 9090 /proxies 不可达: %s" % e)
        return {"ok": False, "error": str(e), "alive_count": 0, "total_count": 0, "proxy_now": "", "nodes": {}}

    proxies = proxies_resp.get("proxies") if isinstance(proxies_resp, dict) else {}
    if not isinstance(proxies, dict):
        proxies = {}
    proxy_now = str((proxies.get("proxy") or {}).get("now") or "")
    auto_group = proxies.get("auto-best") or proxies.get("auto-all") or {}
    members = list(auto_group.get("all") or [])
    if not members:
        members = [
            tag for tag, info in proxies.items()
            if isinstance(info, dict) and str(info.get("type") or "").lower() in SUPPORTED_NODE_TYPES
        ]

    encoded_url = urllib.parse.quote(DELAY_TEST_URL, safe="")

    def _probe_members(tag_list):
        delays = {}
        alive = 0
        for tag in tag_list:
            qtag = urllib.parse.quote(str(tag), safe="")
            path = "/proxies/%s/delay?url=%s&timeout=4000" % (qtag, encoded_url)
            delay = -1
            try:
                d = deps["clash_get"](path, timeout=6.0)
                if isinstance(d, dict) and d.get("delay") is not None:
                    delay = int(d["delay"])
            except Exception:
                delay = -1
            delays[str(tag)] = delay
            if delay > 0:
                alive += 1
        return delays, alive

    node_delays, alive_count = _probe_members(members)
    if alive_count == 0 and members:
        node_delays, alive_count = _probe_members(members)

    ok = alive_count >= int(min_alive_nodes)
    if not ok:
        _add_alert(
            alerts,
            "low_alive_nodes",
            "ALERT" if alive_count == 0 else "WARNING",
            "活节点数 %d/%d 低于阈值 %d (proxy.now=%s)" % (alive_count, len(members), int(min_alive_nodes), proxy_now),
        )
    return {
        "ok": ok,
        "proxy_now": proxy_now,
        "alive_count": alive_count,
        "total_count": len(members),
        "min_alive_nodes": int(min_alive_nodes),
        "nodes": node_delays,
    }


def _check_self_heal_status(status, alerts):
    sh = status.get("self_heal") if isinstance(status.get("self_heal"), dict) else {}
    sh_state = str(sh.get("state") or "unknown")
    breaker_until = sh.get("breaker_open_until")
    ok = sh_state != "breaker_open"
    if not ok:
        _add_alert(
            alerts,
            "self_heal_breaker_open",
            "ALERT",
            "自愈熔断打开 breaker_open (until=%s, reason=%s)" % (breaker_until or "", sh.get("last_reason") or ""),
        )
    return {
        "ok": ok,
        "state": sh_state,
        "consecutive_fails": int(sh.get("consecutive_fails") or 0),
        "reload_count_10m": int(sh.get("reload_count_10m") or 0),
        "breaker_open_until": breaker_until,
    }


def _check_logs_incremental(root, tun_home, write_cursor, alerts):
    cursor_path = os.path.join(root, "state", "watchdog_cursor.json")
    old_cursor = _read_json(cursor_path, {})
    if not isinstance(old_cursor, dict):
        old_cursor = {}
    new_cursor = {}
    log_targets = [
        ("core.log", os.path.join(root, "logs", "core.log")),
        ("core-tun.log", os.path.join(tun_home, "logs", "core-tun.log")),
    ]
    details = {}
    total_hits = 0

    for label, fp in log_targets:
        if not os.path.isfile(fp):
            details[label] = {"exists": False, "hits": 0, "offset": 0, "reset": False}
            new_cursor[label] = {"offset": 0, "size": 0}
            continue
        size = os.path.getsize(fp)
        prev = old_cursor.get(label) if isinstance(old_cursor.get(label), dict) else {}
        prev_offset = int(prev.get("offset") or 0)
        reset = False
        if prev_offset < 0 or prev_offset > size:
            prev_offset = 0
            reset = True
        hits = 0
        try:
            with open(fp, "rb") as f:
                f.seek(prev_offset)
                chunk = f.read()
                new_offset = f.tell()
            text = chunk.decode("utf-8", errors="replace").lower()
            for line in text.splitlines():
                if HANDSHAKE_NEEDLE in line:
                    hits += 1
        except Exception as e:
            details[label] = {"exists": True, "error": str(e), "hits": 0, "offset": prev_offset, "reset": reset}
            new_cursor[label] = {"offset": prev_offset, "size": size}
            continue

        total_hits += hits
        details[label] = {"exists": True, "hits": hits, "offset": new_offset, "size": size, "reset": reset}
        new_cursor[label] = {"offset": new_offset, "size": size}
        if hits > 0:
            _add_alert(alerts, "core_log_handshake_failure", "ALERT", "%s 新增 %d 条 %s" % (label, hits, HANDSHAKE_NEEDLE))

    if write_cursor:
        _write_json_atomic(cursor_path, new_cursor)

    return {"ok": total_hits == 0, "total_hits": total_hits, "files": details}


def _check_stale_system_proxy(deps, clean_stale_proxy, alerts):
    info = deps["read_win_proxy"]() or {}
    enabled = bool(info.get("enabled", False))
    server = str(info.get("server") or "").strip()
    if not enabled:
        return {"ok": True, "enabled": False, "server": server, "dead_ports": [], "cleaned": False}

    loopback_ports = parse_loopback_proxy_ports(server)
    dead_ports = [p for p in loopback_ports if not deps["check_tcp_listen"]("127.0.0.1", p)]
    cleaned = False
    if dead_ports:
        _add_alert(
            alerts,
            "stale_system_proxy",
            "ALERT",
            "系统代理开启且指向本机死端口: server=%s dead_ports=%s" % (server, dead_ports),
        )
        if clean_stale_proxy:
            cleaned = bool(deps["disable_win_proxy"]())
    return {
        "ok": len(dead_ports) == 0,
        "enabled": enabled,
        "server": server,
        "loopback_ports": loopback_ports,
        "dead_ports": dead_ports,
        "cleaned": cleaned,
    }


def build_default_deps():
    return {
        "get_process_cmdline": _default_get_process_cmdline,
        "run_schtasks_run": _default_run_schtasks_run,
        "get_task_settings": _default_get_task_settings,
        "check_tcp_listen": _default_check_tcp_listen,
        "clash_get": _default_clash_get,
        "read_win_proxy": _default_read_win_proxy,
        "disable_win_proxy": _default_disable_win_proxy,
    }


def run_watchdog(
    root=APP_ROOT_DEFAULT,
    tun_home=DEFAULT_TUN_HOME,
    heal_controller=False,
    clean_stale_proxy=False,
    min_alive_nodes=2,
    write_cursor=True,
    deps=None,
):
    eff_deps = build_default_deps()
    if deps:
        eff_deps.update(deps)

    routing = _read_json(os.path.join(root, "config", "routing.json"), {})
    status = _read_json(os.path.join(root, "state", "status.json"), {})
    mode_state = _read_json(os.path.join(root, "state", "mode.json"), {})
    mode = str(mode_state.get("mode") or status.get("mode") or "perapp")
    alerts = []

    ctrl = _check_controller(root, routing, status, eff_deps, heal_controller, alerts)
    task = _check_task_hardened(eff_deps, alerts)
    ports = _check_ports(routing, mode, ctrl["manually_stopped"], eff_deps, alerts)
    nodes = _check_clash_alive_nodes(ctrl["manually_stopped"], min_alive_nodes, eff_deps, alerts)
    self_heal = _check_self_heal_status(status, alerts)
    logs = _check_logs_incremental(root, tun_home, write_cursor, alerts)
    sys_proxy = _check_stale_system_proxy(eff_deps, clean_stale_proxy, alerts)

    ok = len(alerts) == 0
    return {
        "ok": ok,
        "exit_code": 0 if ok else 2,
        "ts": time.strftime("%Y-%m-%dT%H:%M:%S"),
        "mode": mode,
        "alerts": alerts,
        "checks": {
            "controller": ctrl,
            "scheduled_task": task,
            "ports": ports,
            "clash_nodes": nodes,
            "self_heal": self_heal,
            "logs": logs,
            "system_proxy": sys_proxy,
        },
    }


def _precheck_should_wake(root, report, cooldown_min=30, warning_cooldown_min=240, now_ts=None):
    """Orca --precheck adapter: exit 0 ONLY on new unnotified alerts; exit 1 when healthy or in cooldown."""
    state_path = os.path.join(root, "state", "watchdog_precheck_state.json")
    now = float(now_ts if now_ts is not None else time.time())
    prev = _read_json(state_path, {})
    prev_fp = str(prev.get("last_fp") or "")
    prev_ts = float(prev.get("last_alert_ts") or 0)
    prev_alerts = list(prev.get("alerts") or [])
    prev_codes = set(
        (str(k).split(":", 1)[1] if ":" in str(k) else str(k))
        for k in prev_alerts
        if str(k)
    )
    prev_warning_only = bool(prev_alerts) and all(str(k).startswith("WARNING:") for k in prev_alerts)

    if report["ok"]:
        if prev_warning_only and prev_fp:
            ok_streak = int(prev.get("ok_streak") or 0) + 1
            if ok_streak < 2:
                _write_json_atomic(state_path, {
                    "last_fp": prev_fp,
                    "last_alert_ts": prev_ts,
                    "alerts": prev_alerts,
                    "ok_streak": ok_streak,
                })
                return False, "healthy"
        if os.path.exists(state_path):
            _write_json_atomic(state_path, {"last_fp": "", "last_alert_ts": 0, "alerts": [], "ok_streak": 0})
        return False, "healthy"

    keys = sorted("%s:%s" % (a.get("severity", ""), a.get("code", "")) for a in report["alerts"])
    fp = "|".join(keys)
    cur_codes = set(str(a.get("code", "")) for a in report["alerts"] if a.get("code"))
    cur_warning_only = bool(report["alerts"]) and all(str(a.get("severity", "")) == "WARNING" for a in report["alerts"])
    eff_cooldown_min = float(warning_cooldown_min) if cur_warning_only else float(cooldown_min)
    eff_cooldown_sec = max(60.0, eff_cooldown_min * 60.0)
    within_cooldown = prev_ts > 0 and (now - prev_ts) < eff_cooldown_sec

    if within_cooldown and (prev_fp == fp or (cur_warning_only and prev_codes and cur_codes.issubset(prev_codes))):
        if int(prev.get("ok_streak") or 0) != 0:
            _write_json_atomic(state_path, {
                "last_fp": prev_fp,
                "last_alert_ts": prev_ts,
                "alerts": prev_alerts,
                "ok_streak": 0,
            })
        return False, "cooldown"

    _write_json_atomic(state_path, {"last_fp": fp, "last_alert_ts": now, "alerts": keys, "ok_streak": 0})
    return True, fp


def main(argv=None):
    ap = argparse.ArgumentParser(description="PerAppProxy v2.5 read-only health watchdog")
    ap.add_argument("--root", default=APP_ROOT_DEFAULT)
    ap.add_argument("--tun-home", default=DEFAULT_TUN_HOME)
    ap.add_argument("--heal-controller", action="store_true")
    ap.add_argument("--clean-stale-proxy", action="store_true")
    ap.add_argument("--min-alive-nodes", type=int, default=2)
    ap.add_argument("--quiet-ok", action="store_true")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--no-cursor-write", action="store_true")
    ap.add_argument("--orca-precheck", action="store_true",
                    help="Orca precheck exit semantics: exit 0 ONLY on new alert, exit 1 when healthy/cooldown")
    ap.add_argument("--cooldown-min", type=int, default=30)
    ap.add_argument("--warning-cooldown-min", type=int, default=240)
    args = ap.parse_args(argv)

    root_abs = os.path.abspath(args.root)
    report = run_watchdog(
        root=root_abs,
        tun_home=os.path.abspath(args.tun_home),
        heal_controller=args.heal_controller,
        clean_stale_proxy=args.clean_stale_proxy,
        min_alive_nodes=max(1, args.min_alive_nodes),
        write_cursor=not args.no_cursor_write,
    )

    if args.orca_precheck:
        wake, reason = _precheck_should_wake(
            root_abs,
            report,
            cooldown_min=args.cooldown_min,
            warning_cooldown_min=args.warning_cooldown_min,
        )
        if not wake:
            return 1
        print("PerAppProxy WAKE (%s):" % reason)
        for a in report["alerts"]:
            print("  [%s] %s: %s" % (a["severity"], a["code"], a["detail"]))
        return 0

    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    elif report["ok"] and args.quiet_ok:
        cn = report["checks"]["clash_nodes"]
        print("OK mode=%s alive=%d/%d now=%s" % (report["mode"], cn["alive_count"], cn["total_count"], cn.get("proxy_now") or "-"))
    elif report["ok"]:
        cn = report["checks"]["clash_nodes"]
        print("PerAppProxy HEALTHY | mode=%s | alive=%d/%d | now=%s" % (report["mode"], cn["alive_count"], cn["total_count"], cn.get("proxy_now") or "-"))
    else:
        print("PerAppProxy ALERTS (%d):" % len(report["alerts"]))
        for a in report["alerts"]:
            print("  [%s] %s: %s" % (a["severity"], a["code"], a["detail"]))
    return report["exit_code"]


if __name__ == "__main__":
    sys.exit(main())
