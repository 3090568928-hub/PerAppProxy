#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Offline unit tests for PerAppProxy v2.5 health_watchdog.py."""
import sys

sys.dont_write_bytecode = True

import contextlib
import io
import json
import os
import tempfile
import time
import unittest

APP_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "app")
if APP_DIR not in sys.path:
    sys.path.insert(0, APP_DIR)

import health_watchdog  # noqa: E402


def _write_json(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=2)


def _setup_root(td, tun_home=None, routing=None, status=None, mode="perapp", pid=12345):
    th = tun_home or os.path.join(td, "tunhome")
    os.makedirs(os.path.join(td, "config"), exist_ok=True)
    os.makedirs(os.path.join(td, "state"), exist_ok=True)
    os.makedirs(os.path.join(td, "logs"), exist_ok=True)
    os.makedirs(os.path.join(th, "logs"), exist_ok=True)
    _write_json(os.path.join(td, "config", "routing.json"), routing or {"enabled": True, "local_port": 18080})
    _write_json(os.path.join(td, "state", "mode.json"), {"mode": mode, "phase": "idle"})
    _write_json(os.path.join(td, "state", "status.json"), status or {
        "enabled": True,
        "state": "running",
        "mode": mode,
        "self_heal": {"state": "healthy", "consecutive_fails": 0, "reload_count_10m": 0},
    })
    with open(os.path.join(td, "state", "controller.pid"), "w", encoding="utf-8") as f:
        f.write(str(pid))
    return th


def _healthy_deps(calls=None):
    c = calls if calls is not None else {}

    def _clash_get(path, timeout=5.0):
        if path == "/proxies":
            return {
                "proxies": {
                    "proxy": {"type": "Selector", "now": "auto-best"},
                    "auto-best": {"type": "URLTest", "all": ["node-1", "node-2"]},
                }
            }
        if "node-1" in path:
            return {"delay": 320}
        if "node-2" in path:
            return {"delay": 210}
        return {}

    return {
        "get_process_cmdline": lambda pid: r'powershell.exe -File D:\Apps\PerAppProxy\app\controller.ps1' if pid == 12345 else None,
        "run_schtasks_run": lambda tn: (c.setdefault("schtasks", []).append(tn) or True, "OK"),
        "get_task_settings": lambda tn: {
            "exists": True,
            "execution_time_limit": "PT0S",
            "disallow_start_if_on_batteries": False,
            "stop_if_going_on_batteries": False,
            "restart_count": 999,
            "restart_interval": "PT1M",
            "multiple_instances": "IgnoreNew",
        },
        "check_tcp_listen": lambda host, port: True,
        "clash_get": _clash_get,
        "read_win_proxy": lambda: {"enabled": False, "server": ""},
        "disable_win_proxy": lambda: (c.setdefault("disabled_proxy", 0) or True) if not c.__setitem__("disabled_proxy", c.get("disabled_proxy", 0) + 1) else True,
    }


class TestHealthWatchdog(unittest.TestCase):
    def test_all_healthy_returns_exit_0(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(td)
            report = health_watchdog.run_watchdog(root=td, tun_home=th, deps=_healthy_deps())
            self.assertTrue(report["ok"])
            self.assertEqual(report["exit_code"], 0)
            self.assertEqual(report["alerts"], [])
            self.assertEqual(report["checks"]["clash_nodes"]["alive_count"], 2)
            self.assertEqual(report["checks"]["clash_nodes"]["proxy_now"], "auto-best")
            self.assertTrue(os.path.isfile(os.path.join(td, "state", "watchdog_cursor.json")))

    def test_clash_nodes_supports_auto_all_and_multiproto_fallback(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(td)
            deps = _healthy_deps()
            deps["clash_get"] = lambda path, timeout=5.0: (
                {
                    "proxies": {
                        "proxy": {"type": "Selector", "now": "auto-all"},
                        "auto-all": {"type": "URLTest", "all": ["vless-1", "hy2-2"]},
                    }
                }
                if path == "/proxies"
                else {"delay": 180}
            )
            r_all = health_watchdog.run_watchdog(root=td, tun_home=th, deps=deps)
            self.assertTrue(r_all["ok"])
            self.assertEqual(r_all["checks"]["clash_nodes"]["alive_count"], 2)

            deps["clash_get"] = lambda path, timeout=5.0: (
                {
                    "proxies": {
                        "proxy": {"type": "Selector", "now": "t-1"},
                        "t-1": {"type": "trojan"},
                        "vm-2": {"type": "vmess"},
                        "ss-3": {"type": "shadowsocks"},
                    }
                }
                if path == "/proxies"
                else {"delay": 150}
            )
            r_multi = health_watchdog.run_watchdog(root=td, tun_home=th, min_alive_nodes=3, deps=deps)
            self.assertTrue(r_multi["ok"])
            self.assertEqual(r_multi["checks"]["clash_nodes"]["total_count"], 3)

    def test_controller_down_alert_and_heal(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(td, pid=99999)
            calls = {}
            deps = _healthy_deps(calls)
            r1 = health_watchdog.run_watchdog(root=td, tun_home=th, heal_controller=False, deps=deps)
            self.assertEqual(r1["exit_code"], 2)
            self.assertIn("controller_down", [a["code"] for a in r1["alerts"]])
            self.assertNotIn("schtasks", calls)

            r2 = health_watchdog.run_watchdog(root=td, tun_home=th, heal_controller=True, deps=deps)
            self.assertEqual(r2["exit_code"], 2)
            self.assertEqual(calls["schtasks"], ["PerAppProxy-Controller"])
            self.assertTrue(r2["checks"]["controller"]["healed"])

    def test_manual_stop_skips_controller_ports_and_clash_alerts(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(
                td,
                pid=99999,
                routing={"enabled": False, "local_port": 18080},
                status={"enabled": False, "state": "stopped", "mode": "perapp", "self_heal": {"state": "healthy"}},
            )
            calls = {}
            deps = _healthy_deps(calls)
            deps["check_tcp_listen"] = lambda h, p: False
            report = health_watchdog.run_watchdog(root=td, tun_home=th, heal_controller=True, deps=deps)
            self.assertTrue(report["ok"], report["alerts"])
            self.assertEqual(report["exit_code"], 0)
            self.assertNotIn("schtasks", calls)

    def test_task_not_hardened_alert(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(td)
            deps = _healthy_deps()
            deps["get_task_settings"] = lambda tn: {
                "exists": True,
                "execution_time_limit": "PT72H",
                "stop_if_going_on_batteries": True,
                "restart_count": 0,
            }
            report = health_watchdog.run_watchdog(root=td, tun_home=th, deps=deps)
            self.assertEqual(report["exit_code"], 2)
            codes = [a["code"] for a in report["alerts"]]
            self.assertIn("task_not_hardened", codes)
            issues = report["checks"]["scheduled_task"]["issues"]
            self.assertIn("ExecutionTimeLimit=PT72H", issues)
            self.assertIn("StopIfGoingOnBatteries=True", issues)
            self.assertIn("RestartCount=0", issues)

    def test_ports_lan_proxy_and_tun_rules(self):
        sample_lan_ip = "198.51.100.10"
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(
                td,
                routing={"enabled": True, "local_port": 18080, "lan_proxy_enabled": True, "lan_proxy_listen": sample_lan_ip, "lan_proxy_port": 18088},
                mode="perapp",
            )
            deps = _healthy_deps()
            deps["check_tcp_listen"] = lambda h, p: not (h == sample_lan_ip and p == 18088)
            r1 = health_watchdog.run_watchdog(root=td, tun_home=th, deps=deps)
            self.assertEqual(r1["exit_code"], 2)
            self.assertIn("port_down", [a["code"] for a in r1["alerts"]])

            # TUN mode ignores lan_proxy and does not require 34010
            _write_json(os.path.join(td, "state", "mode.json"), {"mode": "tun", "phase": "idle"})
            deps["check_tcp_listen"] = lambda h, p: (h == "127.0.0.1" and p in (18080, 9090))
            r2 = health_watchdog.run_watchdog(root=td, tun_home=th, deps=deps)
            self.assertTrue(r2["ok"], r2["alerts"])

    def test_low_alive_nodes_alert(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(td)
            deps = _healthy_deps()
            deps["clash_get"] = lambda path, timeout=5.0: (
                {"proxies": {"proxy": {"now": "auto-best"}, "auto-best": {"all": ["node-1", "node-2"]}}}
                if path == "/proxies"
                else ({"delay": 250} if "node-2" in path else {"delay": 0})
            )
            report = health_watchdog.run_watchdog(root=td, tun_home=th, min_alive_nodes=2, deps=deps)
            self.assertEqual(report["exit_code"], 2)
            self.assertEqual(report["checks"]["clash_nodes"]["alive_count"], 1)
            self.assertIn("low_alive_nodes", [a["code"] for a in report["alerts"]])

    def test_breaker_open_alert_all_modes(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(
                td,
                mode="tun",
                status={
                    "enabled": True,
                    "state": "running",
                    "mode": "tun",
                    "self_heal": {"state": "breaker_open", "breaker_open_until": "2026-12-30T02:00:00", "last_reason": "breaker_tripped_max_reloads"},
                },
            )
            report = health_watchdog.run_watchdog(root=td, tun_home=th, deps=_healthy_deps())
            self.assertEqual(report["exit_code"], 2)
            self.assertIn("self_heal_breaker_open", [a["code"] for a in report["alerts"]])

    def test_log_cursor_incremental_and_truncation_reset(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(td)
            core_log = os.path.join(td, "logs", "core.log")
            tun_log = os.path.join(th, "logs", "core-tun.log")
            with open(core_log, "w", encoding="utf-8") as f:
                f.write("WARN normal startup\n")
            with open(tun_log, "w", encoding="utf-8") as f:
                f.write("INFO tun ok\n")

            r1 = health_watchdog.run_watchdog(root=td, tun_home=th, deps=_healthy_deps())
            self.assertTrue(r1["ok"])

            # Append handshake failure to core.log
            with open(core_log, "a", encoding="utf-8") as f:
                f.write("ERROR write handshake failure: invalid argument\n")
            r2 = health_watchdog.run_watchdog(root=td, tun_home=th, deps=_healthy_deps())
            self.assertEqual(r2["exit_code"], 2)
            self.assertEqual(r2["checks"]["logs"]["files"]["core.log"]["hits"], 1)

            # Re-scan without new data -> 0 hits
            r3 = health_watchdog.run_watchdog(root=td, tun_home=th, deps=_healthy_deps())
            self.assertTrue(r3["ok"])

            # Truncate/rotate file with shorter content containing new failure -> cursor resets to 0
            with open(core_log, "w", encoding="utf-8") as f:
                f.write("write handshake failure\n")
            r4 = health_watchdog.run_watchdog(root=td, tun_home=th, deps=_healthy_deps())
            self.assertEqual(r4["exit_code"], 2)
            self.assertTrue(r4["checks"]["logs"]["files"]["core.log"]["reset"])
            self.assertEqual(r4["checks"]["logs"]["files"]["core.log"]["hits"], 1)

    def test_stale_system_proxy_alert_and_clean(self):
        self.assertEqual(health_watchdog.parse_loopback_proxy_ports("127.0.0.1:7890"), [7890])
        self.assertEqual(health_watchdog.parse_loopback_proxy_ports("http=localhost:10809;https=127.0.0.1:10809"), [10809])
        self.assertEqual(health_watchdog.parse_loopback_proxy_ports("198.51.100.5:8080"), [])

        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(td)
            calls = {}
            deps = _healthy_deps(calls)
            deps["read_win_proxy"] = lambda: {"enabled": True, "server": "127.0.0.1:7890"}
            deps["check_tcp_listen"] = lambda h, p: p != 7890

            r1 = health_watchdog.run_watchdog(root=td, tun_home=th, clean_stale_proxy=False, deps=deps)
            self.assertEqual(r1["exit_code"], 2)
            self.assertIn("stale_system_proxy", [a["code"] for a in r1["alerts"]])
            self.assertEqual(calls.get("disabled_proxy", 0), 0)

            r2 = health_watchdog.run_watchdog(root=td, tun_home=th, clean_stale_proxy=True, deps=deps)
            self.assertTrue(r2["checks"]["system_proxy"]["cleaned"])
            self.assertEqual(calls.get("disabled_proxy", 0), 1)

            # Live loopback port should NOT trigger stale alert
            deps["check_tcp_listen"] = lambda h, p: True
            r3 = health_watchdog.run_watchdog(root=td, tun_home=th, deps=deps)
            self.assertTrue(r3["ok"])

            # Non-loopback proxy should NOT trigger stale loopback alert
            deps["read_win_proxy"] = lambda: {"enabled": True, "server": "198.51.100.5:8080"}
            deps["check_tcp_listen"] = lambda h, p: p != 8080
            r4 = health_watchdog.run_watchdog(root=td, tun_home=th, deps=deps)
            self.assertTrue(r4["ok"])

    def test_cli_quiet_ok_and_json_exit_codes(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(td)
            orig_build = health_watchdog.build_default_deps
            try:
                health_watchdog.build_default_deps = _healthy_deps
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    rc = health_watchdog.main(["--root", td, "--tun-home", th, "--quiet-ok", "--no-cursor-write"])
                self.assertEqual(rc, 0)
                self.assertTrue(buf.getvalue().strip().startswith("OK "))
                self.assertFalse(os.path.exists(os.path.join(td, "state", "watchdog_cursor.json")))

                bad_deps = _healthy_deps()
                bad_deps["get_task_settings"] = lambda tn: {"exists": False}
                health_watchdog.build_default_deps = lambda: bad_deps
                buf2 = io.StringIO()
                with contextlib.redirect_stdout(buf2):
                    rc2 = health_watchdog.main(["--root", td, "--tun-home", th, "--json", "--no-cursor-write"])
                self.assertEqual(rc2, 2)
                parsed = json.loads(buf2.getvalue())
                self.assertFalse(parsed["ok"])
                self.assertEqual(parsed["exit_code"], 2)

                # --orca-precheck: exit 1 when healthy, exit 0 on new alert, exit 1 on duplicate within cooldown
                health_watchdog.build_default_deps = _healthy_deps
                rc_ok = health_watchdog.main(["--root", td, "--tun-home", th, "--orca-precheck", "--no-cursor-write"])
                self.assertEqual(rc_ok, 1)

                health_watchdog.build_default_deps = lambda: bad_deps
                buf3 = io.StringIO()
                with contextlib.redirect_stdout(buf3):
                    rc_wake = health_watchdog.main(["--root", td, "--tun-home", th, "--orca-precheck", "--no-cursor-write"])
                self.assertEqual(rc_wake, 0)
                self.assertIn("PerAppProxy WAKE", buf3.getvalue())

                rc_cool = health_watchdog.main(["--root", td, "--tun-home", th, "--orca-precheck", "--no-cursor-write"])
                self.assertEqual(rc_cool, 1)
            finally:
                health_watchdog.build_default_deps = orig_build

    def test_precheck_warning_cooldown_hysteresis_and_escalation(self):
        with tempfile.TemporaryDirectory() as td:
            _setup_root(td)
            t0 = 1_700_000_000.0
            warn_rep = {"ok": False, "alerts": [{"code": "low_alive_nodes", "severity": "WARNING", "detail": "1/4"}]}
            alert_rep = {"ok": False, "alerts": [{"code": "low_alive_nodes", "severity": "ALERT", "detail": "0/4"}]}
            ok_rep = {"ok": True, "alerts": []}

            # First WARNING wakes
            w1, r1 = health_watchdog._precheck_should_wake(td, warn_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0)
            self.assertTrue(w1)
            self.assertEqual(r1, "WARNING:low_alive_nodes")

            # After 60 min (past 30m ALERT cooldown, within 240m WARNING cooldown) -> still suppressed
            w2, r2 = health_watchdog._precheck_should_wake(td, warn_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0 + 3600)
            self.assertFalse(w2)
            self.assertEqual(r2, "cooldown")

            # Single healthy flicker does NOT clear WARNING cooldown
            w_ok1, _ = health_watchdog._precheck_should_wake(td, ok_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0 + 3900)
            self.assertFalse(w_ok1)
            w3, r3 = health_watchdog._precheck_should_wake(td, warn_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0 + 4200)
            self.assertFalse(w3)
            self.assertEqual(r3, "cooldown")

            # Two consecutive healthy checks clear WARNING cooldown -> next WARNING wakes
            health_watchdog._precheck_should_wake(td, ok_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0 + 4500)
            health_watchdog._precheck_should_wake(td, ok_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0 + 4800)
            w4, _ = health_watchdog._precheck_should_wake(td, warn_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0 + 5100)
            self.assertTrue(w4)

            # Escalation WARNING -> ALERT wakes immediately
            w5, r5 = health_watchdog._precheck_should_wake(td, alert_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0 + 5400)
            self.assertTrue(w5)
            self.assertEqual(r5, "ALERT:low_alive_nodes")

            # Downgrade ALERT -> WARNING within warning_cooldown_min does NOT double-wake
            w6, r6 = health_watchdog._precheck_should_wake(td, warn_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0 + 5700)
            self.assertFalse(w6)
            self.assertEqual(r6, "cooldown")

            # Persistent ALERT wakes again after 30m ALERT cooldown
            w7, _ = health_watchdog._precheck_should_wake(td, alert_rep, cooldown_min=30, warning_cooldown_min=240, now_ts=t0 + 5400 + 1860)
            self.assertTrue(w7)

    def test_zero_alive_nodes_retries_once_before_alert(self):
        with tempfile.TemporaryDirectory() as td:
            th = _setup_root(td)
            state = {"n": 0}
            deps = _healthy_deps()

            def _flaky_clash(path, timeout=6.0):
                if path == "/proxies":
                    return {"proxies": {"proxy": {"now": "auto-best"}, "auto-best": {"all": ["node-1", "node-2"]}}}
                state["n"] += 1
                # First pass (calls 1-2) returns timeout/0; confirmation pass (calls 3-4) recovers node-1
                if state["n"] <= 2:
                    return {"delay": 0}
                return {"delay": 850} if "node-1" in path else {"delay": 0}

            deps["clash_get"] = _flaky_clash
            report = health_watchdog.run_watchdog(root=td, tun_home=th, min_alive_nodes=2, deps=deps)
            self.assertEqual(report["checks"]["clash_nodes"]["alive_count"], 1)
            self.assertEqual(report["alerts"][0]["severity"], "WARNING")


if __name__ == "__main__":
    t0 = time.time()
    started = time.strftime("%Y-%m-%d %H:%M:%S")
    prog = unittest.main(exit=False, verbosity=2)
    elapsed = time.time() - t0
    ended = time.strftime("%Y-%m-%d %H:%M:%S")
    print("\n[test_health_watchdog] start=%s end=%s elapsed=%.3fs tests=%d" % (started, ended, elapsed, prog.result.testsRun))
    sys.exit(0 if prog.result.wasSuccessful() else 1)
