#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Shared mode configuration loader, validator, and defaults for PerAppProxy v2.3.

Modes config lives in config/modes.json (separate from routing.json so init_state.py
never strips new keys). Missing modes.json is treated as exact v2.1 perapp defaults
without creating the file.

v2.3 adds the 4th mutually-exclusive mode ``pure`` (游戏·零驱动):
  - perapp: ProxyBridge + user-mode sing-box (no Wintun)
  - tun:    elevated TUN sing-box (PerAppTun), ProxyBridge service Manual+Stopped
  - game:   ProxyBridge + user-mode sing-box, game processes forced direct
  - pure:   zero driver / zero WFP: Wintun cleaned, ProxyBridge.exe & service stopped
            (Manual+Stopped), only the user-mode sing-box on 127.0.0.1:18080/9090 kept.
"""
import json
import os
import re

VALID_MODES = ("perapp", "tun", "game", "pure")
MODE_LABELS = {
    "perapp": "分应用",
    "tun": "全域 TUN",
    "game": "游戏·保AI",
    "pure": "游戏·零驱动",
}
VALID_RESTORE = ("notify", "auto")

DEFAULT_GAME_GUARD_PROCESSES = [
    "TslGame.exe",
    "bfv.exe",
    "crossfire.exe",
    "GTA5.exe",
    "cs2.exe",
    "VALORANT-Win64-Shipping.exe",
]

DEFAULT_TUN_DIRECT_PROCS_BASE = [
    "BEService.exe",
    "BEService_x64.exe",
    "EasyAntiCheat.exe",
    "EasyAntiCheat_EOS.exe",
    "DeepSeek Harness.exe",
    "QQ.exe",
    "WeChat.exe",
    "Weixin.exe",
    "WeChatAppEx.exe",
    "aria2c.exe",
]

MAX_PROCESS_COUNT = 32
PROC_NAME_RE = re.compile(r"^[\w .\-]{1,64}\.exe$", re.IGNORECASE)


def modes_path(root):
    return os.path.join(root, "config", "modes.json")


def default_modes():
    return {
        "version": 1,
        "mode": "perapp",
        "game_guard": {
            "enabled": False,
            "restore": "notify",
            "exit_grace_sec": 60,
            "processes": list(DEFAULT_GAME_GUARD_PROCESSES),
        },
        "tun": {
            "strict_route": True,
            "direct_processes_extra": [],
        },
    }


def dedup_preserve_order(items):
    seen = set()
    out = []
    for raw in items:
        s = str(raw or "").strip()
        if not s:
            continue
        key = s.lower()
        if key in seen:
            continue
        seen.add(key)
        out.append(s)
    return out


def validate_process_name(name):
    if not isinstance(name, str):
        return False, "进程名必须是字符串"
    if name != name.strip() or not name:
        return False, "进程名不能为空或包含首尾空白"
    if ".." in name or "/" in name or "\\" in name or ":" in name:
        return False, "进程名不能包含路径分隔符或 .."
    if name.startswith("."):
        return False, "进程名不能以点号开头"
    if not PROC_NAME_RE.match(name):
        return False, "进程名格式非法，仅允许字母/数字/空格/点/横线并以 .exe 结尾: " + name
    return True, name


def validate_process_list(procs, max_items=MAX_PROCESS_COUNT):
    if not isinstance(procs, list):
        return False, "processes 必须是数组"
    if len(procs) > max_items:
        return False, "进程数量不能超过 %d 项" % max_items
    cleaned = []
    for item in procs:
        ok, res = validate_process_name(item)
        if not ok:
            return False, res
        cleaned.append(res)
    return True, dedup_preserve_order(cleaned)


def validate_modes_patch(patch):
    """Validate partial update payload for POST /api/mode/guard."""
    if not isinstance(patch, dict):
        return False, "请求体必须是 JSON 对象"
    out = {}
    if "enabled" in patch:
        if not isinstance(patch["enabled"], bool):
            return False, "enabled 必须是布尔值"
        out["enabled"] = patch["enabled"]
    if "restore" in patch:
        val = patch["restore"]
        if val not in VALID_RESTORE:
            return False, "restore 必须是 notify 或 auto"
        out["restore"] = val
    if "exit_grace_sec" in patch:
        val = patch["exit_grace_sec"]
        if isinstance(val, bool) or not isinstance(val, int) or val < 5 or val > 3600:
            return False, "exit_grace_sec 必须是 5~3600 的整数"
        out["exit_grace_sec"] = val
    if "processes" in patch:
        ok, res = validate_process_list(patch["processes"])
        if not ok:
            return False, res
        out["processes"] = res
    return True, out


_SELF_HEAL_INT_BOUNDS = {
    "stagger_sec": (0, 300),
    "probe_interval_sec": (5, 600),
    "fast_probe_interval_sec": (2, 60),
    "fail_threshold": (1, 10),
    "grace_sec": (0, 600),
    "tier1_verify_cooldown_sec": (5, 300),
    "tier2_fail_threshold": (1, 10),
    "reload_cooldown_sec": (10, 3600),
    "max_reloads_per_10m": (1, 20),
    "breaker_cooldown_sec": (60, 3600),
}


def _normalize_self_heal(raw_sh):
    out = {}
    if not isinstance(raw_sh, dict):
        return out
    if isinstance(raw_sh.get("enabled"), bool):
        out["enabled"] = raw_sh["enabled"]
    for key, (lo, hi) in _SELF_HEAL_INT_BOUNDS.items():
        if key not in raw_sh:
            continue
        val = raw_sh[key]
        if isinstance(val, bool) or not isinstance(val, (int, float)):
            continue
        ival = int(val)
        if lo <= ival <= hi:
            out[key] = ival
    return out


def normalize_modes(raw):
    cfg = default_modes()
    if not isinstance(raw, dict):
        return cfg

    mode = raw.get("mode")
    if isinstance(mode, str) and mode in VALID_MODES:
        cfg["mode"] = mode

    gg = raw.get("game_guard")
    if isinstance(gg, dict):
        if isinstance(gg.get("enabled"), bool):
            cfg["game_guard"]["enabled"] = gg["enabled"]
        if gg.get("restore") in VALID_RESTORE:
            cfg["game_guard"]["restore"] = gg["restore"]
        grace = gg.get("exit_grace_sec")
        if not isinstance(grace, bool) and isinstance(grace, (int, float)):
            grace_int = int(grace)
            if 5 <= grace_int <= 3600:
                cfg["game_guard"]["exit_grace_sec"] = grace_int
        if isinstance(gg.get("processes"), list):
            ok, cleaned = validate_process_list(gg["processes"])
            if ok:
                cfg["game_guard"]["processes"] = cleaned

    tun = raw.get("tun")
    if isinstance(tun, dict):
        if isinstance(tun.get("strict_route"), bool):
            cfg["tun"]["strict_route"] = tun["strict_route"]
        if isinstance(tun.get("direct_processes_extra"), list):
            ok, cleaned = validate_process_list(tun["direct_processes_extra"], max_items=64)
            if ok:
                cfg["tun"]["direct_processes_extra"] = cleaned

    sh = raw.get("self_heal")
    if isinstance(sh, dict):
        cfg["self_heal"] = _normalize_self_heal(sh)

    return cfg


def load_modes(root):
    path = modes_path(root)
    if not os.path.exists(path):
        return default_modes()
    try:
        with open(path, "r", encoding="utf-8-sig") as f:
            raw = json.load(f)
    except Exception:
        return default_modes()
    return normalize_modes(raw)


def save_modes(root, data):
    cfg = normalize_modes(data)
    path = modes_path(root)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, path)
    return cfg


def get_tun_direct_processes(modes_cfg):
    cfg = normalize_modes(modes_cfg)
    return dedup_preserve_order(
        cfg["game_guard"]["processes"]
        + DEFAULT_TUN_DIRECT_PROCS_BASE
        + cfg["tun"]["direct_processes_extra"]
    )
