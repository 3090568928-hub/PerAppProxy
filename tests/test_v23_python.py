#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""PerAppProxy v2.3 offline unit tests (Python side).

Covers:
  - 4-mode configuration (modes.py) incl. new ``pure`` mode
  - gen_config.py TUN IPv6 takeover / DNS AAAA reject / port 53 hijack / IPv6 reject
  - generated TUN config passes sing-box check AND PowerShell Test-TunConfig
  - setup_profile.py pure profile behaviour
  - ui_server.py Origin / Referer / Sec-Fetch-Site 403 CSRF hardening + pure mode API
  - static source security assertions (helper result path, no user-dir writes, ACL hardening)

Run:
  python -B tests\test_v23_python.py -v
"""
import http.client
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest

APP_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "app")
APP_ROOT = os.path.dirname(APP_DIR)
if APP_DIR not in sys.path:
    sys.path.insert(0, APP_DIR)

import gen_config  # noqa: E402
import modes  # noqa: E402
import setup_profile  # noqa: E402
import ui_server  # noqa: E402

SINGBOX_EXE = os.path.join(APP_DIR, "sing-box.exe")
TUN_LIB = os.path.join(APP_DIR, "tun", "tun-lib.ps1")
RULES_SRC = os.path.join(APP_ROOT, "config", "rules")
HINT_TEXT = "已停全部虚拟网卡与代理驱动（最严反作弊适用），仅保留本地显式代理端口"


def read_text(path):
    with open(path, "r", encoding="utf-8-sig") as f:
        return f.read()


SYNTH_VLESS = (
    "vless://00000000-0000-0000-0000-000000000000@203.0.113.10:443"
    "?encryption=none&security=reality&sni=example.com&fp=chrome"
    "&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=01&type=tcp#dummy-vless"
)
SYNTH_TROJAN = (
    "trojan://dummy-pass@203.0.113.11:443?security=tls&sni=example.com#dummy-trojan"
)
SYNTH_SS = (
    "ss://YWVzLTI1Ni1nY206ZHVtbXktcGFzcw==@203.0.113.12:8388#dummy-ss"
)


def _write_nodes_txt(tmpdir, lines):
    cfg_dir = os.path.join(tmpdir, "config")
    os.makedirs(cfg_dir, exist_ok=True)
    with open(os.path.join(cfg_dir, "nodes.txt"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")


def build_tun_config(tmpdir, lines=None, selector_mode=False):
    rules_dir = os.path.join(tmpdir, "rules")
    os.makedirs(rules_dir, exist_ok=True)
    if os.path.isdir(RULES_SRC):
        for name in os.listdir(RULES_SRC):
            if name.endswith(".srs"):
                shutil.copy2(os.path.join(RULES_SRC, name), os.path.join(rules_dir, name))
    _write_nodes_txt(tmpdir, lines if lines is not None else [SYNTH_VLESS])
    cfg, _routing, _nodes, _chosen, _node_map = gen_config.build(
        {"local_port": 18080, "selector_mode": selector_mode, "node_id": ""},
        tmpdir,
        mode="tun",
        tun_home=tmpdir,
    )
    return cfg


class TestModesFourMode(unittest.TestCase):
    def test_valid_modes_is_four_modes_with_pure(self):
        self.assertEqual(modes.VALID_MODES, ("perapp", "tun", "game", "pure"))
        self.assertEqual(len(modes.VALID_MODES), 4)
        self.assertEqual(modes.MODE_LABELS["pure"], "游戏·零驱动")
        self.assertEqual(modes.MODE_LABELS["game"], "游戏·保AI")

    def test_default_modes_is_perapp(self):
        cfg = modes.default_modes()
        self.assertEqual(cfg["mode"], "perapp")
        self.assertIn("game_guard", cfg)
        self.assertIn("tun", cfg)

    def test_normalize_accepts_pure_and_keeps_guard(self):
        raw = {
            "mode": "pure",
            "game_guard": {"enabled": True, "restore": "auto", "exit_grace_sec": 30, "processes": ["cs2.exe"]},
            "tun": {"strict_route": False, "direct_processes_extra": ["foo.exe"]},
        }
        cfg = modes.normalize_modes(raw)
        self.assertEqual(cfg["mode"], "pure")
        self.assertTrue(cfg["game_guard"]["enabled"])
        self.assertEqual(cfg["game_guard"]["processes"], ["cs2.exe"])
        self.assertFalse(cfg["tun"]["strict_route"])

    def test_normalize_unknown_mode_falls_back_to_perapp(self):
        cfg = modes.normalize_modes({"mode": "unknown-mode"})
        self.assertEqual(cfg["mode"], "perapp")

    def test_save_and_load_pure_roundtrip(self):
        with tempfile.TemporaryDirectory() as td:
            saved = modes.save_modes(td, {"mode": "pure"})
            self.assertEqual(saved["mode"], "pure")
            loaded = modes.load_modes(td)
            self.assertEqual(loaded["mode"], "pure")
            with open(modes.modes_path(td), "r", encoding="utf-8") as f:
                raw = json.load(f)
            self.assertEqual(raw["mode"], "pure")

    def test_validate_modes_patch_unchanged(self):
        ok, res = modes.validate_modes_patch({"enabled": True, "restore": "auto", "exit_grace_sec": 45})
        self.assertTrue(ok)
        self.assertEqual(res["restore"], "auto")
        self.assertEqual(res["exit_grace_sec"], 45)
        bad_ok, _ = modes.validate_modes_patch({"restore": "sometimes"})
        self.assertFalse(bad_ok)

    def test_tun_direct_processes_includes_game_guard_and_base(self):
        procs = modes.get_tun_direct_processes(modes.default_modes())
        self.assertIn("cs2.exe", procs)
        self.assertIn("DeepSeek Harness.exe", procs)
        self.assertIn("QQ.exe", procs)


class TestGenConfigTunIPv6Hardening(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.tmp = self._td.name
        self.cfg = build_tun_config(self.tmp)

    def tearDown(self):
        self._td.cleanup()

    def test_tun_inbounds_own_ipv4_and_ipv6(self):
        inbounds = self.cfg["inbounds"]
        self.assertEqual(len(inbounds), 2)
        tun = inbounds[0]
        self.assertEqual(tun["type"], "tun")
        self.assertEqual(tun["interface_name"], "PerAppTun")
        self.assertTrue(tun["auto_route"])
        self.assertTrue(tun["strict_route"])
        addrs = tun["address"]
        self.assertTrue(any("/" in a and ":" not in a for a in addrs), addrs)
        self.assertTrue(any("/" in a and ":" in a for a in addrs), addrs)
        self.assertEqual(inbounds[1]["type"], "mixed")
        self.assertEqual(inbounds[1]["listen"], "127.0.0.1")

    def test_tun_dns_ipv4_only_and_rejects_aaaa(self):
        dns = self.cfg["dns"]
        self.assertEqual(dns["strategy"], "ipv4_only")
        self.assertEqual(dns["final"], "dns-proxy")
        rule_hit = False
        for r in dns["rules"]:
            if r.get("action") == "reject":
                qt = r.get("query_type") or []
                if "AAAA" in qt:
                    rule_hit = True
        self.assertTrue(rule_hit, dns["rules"])
        for srv in dns["servers"]:
            self.assertNotEqual(srv.get("type"), "local")

    def test_tun_route_hijacks_dns_and_rejects_ipv6(self):
        rules = self.cfg["route"]["rules"]
        has_proto = any(r.get("protocol") == "dns" and r.get("action") == "hijack-dns" for r in rules)
        has_port53 = any(
            r.get("action") == "hijack-dns" and (53 in (r.get("port") or []) or r.get("port") == 53)
            for r in rules
        )
        ipv6_reject_idx = None
        private_idx = None
        for i, r in enumerate(rules):
            if r.get("ip_version") == 6 and r.get("action") == "reject":
                ipv6_reject_idx = i
            if r.get("ip_is_private") is True and r.get("outbound") == "direct":
                private_idx = i
        self.assertTrue(has_proto)
        self.assertTrue(has_port53)
        self.assertIsNotNone(ipv6_reject_idx)
        self.assertIsNotNone(private_idx)
        self.assertGreater(ipv6_reject_idx, private_idx, "LAN/private direct must stay before IPv6 reject")

    @unittest.skipUnless(os.path.exists(SINGBOX_EXE), "optional sing-box.exe binary not present in git source tree")
    def test_tun_config_passes_singbox_check(self):
        cfg_path = os.path.join(self.tmp, "sing-box.tun.json")
        with open(cfg_path, "w", encoding="utf-8") as f:
            json.dump(self.cfg, f, ensure_ascii=False, indent=2)
        p = subprocess.run(
            [SINGBOX_EXE, "check", "-c", cfg_path],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=30,
        )
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertNotIn("FATAL", (p.stdout + p.stderr).upper())
        self.assertNotIn("WARN", (p.stdout + p.stderr).upper())

    def test_generated_tun_config_passes_ps_validator(self):
        cfg_path = os.path.join(self.tmp, "sing-box.tun.json")
        with open(cfg_path, "w", encoding="utf-8") as f:
            json.dump(self.cfg, f, ensure_ascii=False, indent=2)
        ps_script = os.path.join(self.tmp, "validate.ps1")
        with open(ps_script, "w", encoding="ascii", newline="\n") as f:
            f.write(
                "$ErrorActionPreference='Stop'\n"
                ". $env:PAP_TUNLIB\n"
                "$cfg = Get-Content -LiteralPath $env:PAP_CFG -Raw -Encoding UTF8\n"
                "$res = Test-TunConfig -Config $cfg -TunHome $env:PAP_TUNHOME\n"
                "if ($res.Ok) { Write-Output 'VALID_OK'; exit 0 }\n"
                "Write-Output ('VALID_FAIL: ' + ($res.Errors -join '; ')); exit 1\n"
            )
        env = dict(os.environ)
        env["PAP_TUNLIB"] = TUN_LIB
        env["PAP_CFG"] = cfg_path
        env["PAP_TUNHOME"] = self.tmp
        p = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ps_script],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=40,
            env=env,
        )
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("VALID_OK", p.stdout)

    def test_mutated_ipv6_weak_config_rejected_by_ps_validator(self):
        cfg_path = os.path.join(self.tmp, "sing-box.tun.weak.json")
        weak = json.loads(json.dumps(self.cfg))
        weak["inbounds"][0]["address"] = ["198.18.0.1/30"]
        weak["route"]["rules"] = [r for r in weak["route"]["rules"] if r.get("ip_version") != 6]
        for r in weak["dns"]["rules"]:
            if r.get("action") == "reject":
                r.pop("action", None)
        with open(cfg_path, "w", encoding="utf-8") as f:
            json.dump(weak, f, ensure_ascii=False, indent=2)
        ps_script = os.path.join(self.tmp, "validate_weak.ps1")
        with open(ps_script, "w", encoding="ascii", newline="\n") as f:
            f.write(
                "$ErrorActionPreference='Stop'\n"
                ". $env:PAP_TUNLIB\n"
                "$cfg = Get-Content -LiteralPath $env:PAP_CFG -Raw -Encoding UTF8\n"
                "$res = Test-TunConfig -Config $cfg -TunHome $env:PAP_TUNHOME\n"
                "if ($res.Ok) { Write-Output 'VALID_OK'; exit 0 }\n"
                "Write-Output ('VALID_FAIL: ' + ($res.Errors -join '; ')); exit 1\n"
            )
        env = dict(os.environ)
        env["PAP_TUNLIB"] = TUN_LIB
        env["PAP_CFG"] = cfg_path
        env["PAP_TUNHOME"] = self.tmp
        p = subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ps_script],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=40,
            env=env,
        )
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("VALID_FAIL", p.stdout)

    def test_pure_mode_uses_user_mode_config(self):
        self.assertEqual(gen_config.build_dns(mode="pure")["servers"], [{"type": "local", "tag": "dns-local"}])
        inb = gen_config.build_inbounds(mode="pure", port=18080)
        self.assertEqual(len(inb), 1)
        self.assertEqual(inb[0]["type"], "mixed")
        route = gen_config.build_route(self.tmp, mode="pure")
        self.assertNotIn("auto_detect_interface", route)
        self.assertFalse(any(r.get("ip_version") == 6 for r in route["rules"]))

    def test_setup_profile_pure_is_game_hardened(self):
        app_rules = {
            "github_global": True,
            "apps": [
                {"id": "g1", "name": "Game", "category": "game", "processes": "game.exe", "enabled": True},
                {"id": "c1", "name": "Chrome", "category": "core", "processes": "chrome.exe", "enabled": True},
            ],
        }
        prof = setup_profile.build_profile(app_rules, 18080, mode="pure")
        names = [r["Name"] for r in prof["ProxyRules"]]
        self.assertIn("游戏纯净：游戏进程强制直连", names)
        game_rule = [r for r in prof["ProxyRules"] if r["Name"] == "Game"][0]
        self.assertFalse(game_rule["IsEnabled"])
        chrome_rule = [r for r in prof["ProxyRules"] if r["Name"] == "Chrome"][0]
        self.assertTrue(chrome_rule["IsEnabled"])

    def test_setup_profile_rejects_unknown_mode(self):
        with self.assertRaises(ValueError):
            setup_profile.build_profile({"apps": []}, 18080, mode="bogus")


class TestUiCsrfAndPure(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._td = tempfile.TemporaryDirectory()
        cls.tmp = cls._td.name
        cls._saved = {}
        for name in ("STATE_DIR", "CONFIG_DIR", "LOG_DIR", "TUN_HOME", "ICON_DIR", "UI_STATE_PATH"):
            cls._saved[name] = getattr(ui_server, name)
        ui_server.STATE_DIR = os.path.join(cls.tmp, "state")
        ui_server.CONFIG_DIR = os.path.join(cls.tmp, "config")
        ui_server.LOG_DIR = os.path.join(cls.tmp, "logs")
        ui_server.TUN_HOME = os.path.join(cls.tmp, "tunhome")
        ui_server.ICON_DIR = os.path.join(cls.tmp, "state", "icons")
        ui_server.UI_STATE_PATH = os.path.join(cls.tmp, "state", "ui.json")
        for d in (ui_server.STATE_DIR, ui_server.CONFIG_DIR, ui_server.LOG_DIR, ui_server.TUN_HOME, ui_server.ICON_DIR):
            os.makedirs(d, exist_ok=True)
        cls.token = "test-token-v23"
        cls.runtime = ui_server.RuntimeState(cls.token)
        cls.runtime.get_helper_installed = lambda: True
        cls.runtime.get_procs = lambda: {"sing_box": False, "proxy_bridge": False}
        handler = ui_server.make_handler(cls.runtime, b"<html>test</html>")
        cls.server = ui_server.ReusableThreadingHTTPServer(("127.0.0.1", 0), handler)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        try:
            cls.server.shutdown()
            cls.server.server_close()
        except Exception:
            pass
        for name, val in cls._saved.items():
            setattr(ui_server, name, val)
        cls._td.cleanup()

    def _request(self, method, path, headers=None, body=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        hdrs = dict(headers or {})
        if body is not None:
            raw = json.dumps(body).encode("utf-8")
            hdrs.setdefault("Content-Type", "application/json")
        else:
            raw = None
        conn.request(method, path, body=raw, headers=hdrs)
        resp = conn.getresponse()
        data = resp.read()
        conn.close()
        try:
            parsed = json.loads(data.decode("utf-8"))
        except Exception:
            parsed = {}
        return resp.status, parsed

    def _post_ping(self, extra_headers, token=True):
        headers = {"Host": "127.0.0.1:%d" % self.port}
        if token:
            headers["X-UI-Token"] = self.token
        headers.update(extra_headers)
        return self._request("POST", "/api/ping", headers=headers, body={})

    def test_get_host_check_loopback_ok(self):
        status, data = self._request("GET", "/api/health", headers={"Host": "127.0.0.1:%d" % self.port})
        self.assertEqual(status, 200)
        self.assertTrue(data.get("ok"))

    def test_get_host_check_evil_host_403(self):
        status, _ = self._request("GET", "/api/health", headers={"Host": "evil.example:%d" % self.port})
        self.assertEqual(status, 403)

    def test_post_same_origin_token_ok(self):
        status, data = self._post_ping({"Origin": "http://127.0.0.1:%d" % self.port})
        self.assertEqual(status, 200)
        self.assertTrue(data.get("ok"))

    def test_post_localhost_same_port_ok(self):
        status, _ = self._post_ping({"Origin": "http://localhost:%d" % self.port})
        self.assertEqual(status, 200)

    def test_post_referer_same_origin_ok(self):
        status, _ = self._post_ping({"Referer": "http://127.0.0.1:%d/index.html" % self.port})
        self.assertEqual(status, 200)

    def test_post_sec_fetch_site_same_origin_ok(self):
        status, _ = self._post_ping({
            "Origin": "http://127.0.0.1:%d" % self.port,
            "Sec-Fetch-Site": "same-origin",
        })
        self.assertEqual(status, 200)

    def test_post_missing_token_401(self):
        status, data = self._post_ping({"Origin": "http://127.0.0.1:%d" % self.port}, token=False)
        self.assertEqual(status, 401)
        self.assertEqual(data.get("error"), "unauthorized")

    def test_post_cross_site_sec_fetch_site_403(self):
        status, data = self._post_ping({
            "Origin": "http://127.0.0.1:%d" % self.port,
            "Sec-Fetch-Site": "cross-site",
        })
        self.assertEqual(status, 403)
        self.assertEqual(data.get("error"), "forbidden_cross_site")

    def test_post_external_origin_403(self):
        status, data = self._post_ping({"Origin": "http://evil.example"})
        self.assertEqual(status, 403)
        self.assertEqual(data.get("error"), "forbidden_origin")

    def test_post_origin_wrong_port_403(self):
        status, data = self._post_ping({"Origin": "http://127.0.0.1:%d" % (self.port + 1)})
        self.assertEqual(status, 403)
        self.assertEqual(data.get("error"), "forbidden_origin")

    def test_post_origin_null_403(self):
        status, data = self._post_ping({"Origin": "null"})
        self.assertEqual(status, 403)
        self.assertEqual(data.get("error"), "forbidden_origin")

    def test_post_referer_external_403(self):
        status, data = self._post_ping({"Referer": "http://evil.example:%d/x" % self.port})
        self.assertEqual(status, 403)
        self.assertEqual(data.get("error"), "forbidden_origin")

    def test_post_referer_wrong_port_403(self):
        status, data = self._post_ping({"Referer": "http://127.0.0.1:%d/x" % (self.port + 2)})
        self.assertEqual(status, 403)
        self.assertEqual(data.get("error"), "forbidden_origin")

    def _post_mode(self, mode, token=True):
        headers = {
            "Host": "127.0.0.1:%d" % self.port,
            "Origin": "http://127.0.0.1:%d" % self.port,
            "Sec-Fetch-Site": "same-origin",
        }
        if token:
            headers["X-UI-Token"] = self.token
        return self._request("POST", "/api/mode", headers=headers, body={"mode": mode})

    def test_post_pure_mode_202_and_request_written(self):
        status, data = self._post_mode("pure")
        self.assertEqual(status, 202)
        self.assertTrue(data.get("ok"))
        self.assertEqual(data.get("mode"), "pure")
        req_path = os.path.join(ui_server.STATE_DIR, "mode-request.json")
        with open(req_path, "r", encoding="utf-8") as f:
            req = json.load(f)
        self.assertEqual(req["mode"], "pure")
        self.assertEqual(req["req_id"], data.get("req_id"))

    def test_post_invalid_mode_400_mentions_pure(self):
        status, data = self._post_mode("bogus")
        self.assertEqual(status, 400)
        self.assertIn("pure", data.get("error", ""))

    def test_post_pure_requires_helper_503(self):
        orig = self.runtime.get_helper_installed
        self.runtime.get_helper_installed = lambda: False
        try:
            status, data = self._post_mode("pure")
            self.assertEqual(status, 503)
            self.assertIn("setup-elevated.ps1", data.get("error", ""))
        finally:
            self.runtime.get_helper_installed = orig

    def test_mode_payload_accepts_pure(self):
        with open(ui_server._mode_state_path(), "w", encoding="utf-8") as f:
            json.dump({"mode": "pure", "phase": "idle"}, f)
        payload = ui_server._build_mode_payload(self.runtime, procs={"sing_box": True, "proxy_bridge": False})
        self.assertEqual(payload["mode"], "pure")

    def test_ui_html_has_four_mode_buttons_and_exact_hint(self):
        html = read_text(os.path.join(APP_DIR, "ui", "index.html"))
        for token in (
            'data-mode="perapp"',
            'data-mode="tun"',
            'data-mode="game"',
            'data-mode="pure"',
            "分应用",
            "全域 TUN",
            "游戏·保AI",
            "游戏·零驱动",
            HINT_TEXT,
        ):
            self.assertIn(token, html)
        self.assertEqual(html.count('class="mode-btn'), 4)


class TestTunHelperStaticSecurity(unittest.TestCase):
    def test_tun_helper_whitelist_and_result_path(self):
        src = read_text(os.path.join(APP_DIR, "tun", "tun-helper.ps1"))
        self.assertIn("$resultPath = Join-Path $runDir 'tun-result.json'", src)
        self.assertNotIn("state\\tun-result.json", src)
        self.assertNotIn("AppRoot\\state", src)
        self.assertIn("Test-TunActionAllowed", src)
        self.assertIn("Assert-SafeInputPath", src)
        self.assertIn("Test-PathChainNoReparse", src)
        for act in ("'start'", "'stop'", "'restart'", "'bare'", "'restore'", "'recover'"):
            self.assertIn(act, read_text(TUN_LIB))

    def test_tun_lib_has_no_user_core_pid_write(self):
        src = read_text(TUN_LIB)
        self.assertNotIn("Join-Path $AppRoot 'state\\core.pid'", src)
        self.assertNotIn("Remove-Item -LiteralPath $userPidFile", src)
        self.assertTrue("elevated helper must not write or delete anything" in src)

    def test_controller_result_path_and_actions(self):
        src = read_text(os.path.join(APP_DIR, "controller.ps1"))
        self.assertIn("$script:TunResPath = Join-Path $script:TunHome 'run\\tun-result.json'", src)
        self.assertIn("[ValidateSet('start', 'stop', 'restart', 'bare', 'restore', 'recover')]", src)
        self.assertIn("Invoke-TunHelper -Action 'recover' -TimeoutSec 25 -TargetMode 'perapp'", src)
        self.assertIn("Invoke-TunHelper -Action 'bare' -TimeoutSec 20 -TargetMode 'pure'", src)
        self.assertIn("Test-BootAnomaly -TargetMode $desiredBootMode -Signals $bootSig", src)
        self.assertIn("$script:ModeCtx.in_transition -or ([string]$script:ModeCtx.phase -ne 'idle')", src)
        self.assertIn("Get-PbWatchdogAction -Mode $curWMode", src)
        self.assertIn("Get-PbServiceStartType", src)
        self.assertIn("readWarned", src)  # safe degradation logging on result read failure

    def test_controller_pure_mode_no_auto_proxybridge(self):
        src = read_text(os.path.join(APP_DIR, "controller.ps1"))
        self.assertTrue("$pm -eq 'tun' -or $pm -eq 'pure'" in src)
        self.assertTrue("pure mode: intentionally keep ProxyBridge stopped" in src)
        self.assertTrue("当前为游戏·零驱动模式：ProxyBridge 已停用" in src)
        # watchdog helper is pure-tested in PS tests; ensure pure returns kill_stray/none.
        lib = read_text(os.path.join(APP_DIR, "mode-lib.ps1"))
        self.assertTrue("if ($Mode -eq 'tun' -or $Mode -eq 'pure')" in lib)

    def test_setup_elevated_acl_hardening(self):
        src = read_text(os.path.join(APP_DIR, "setup-elevated.ps1"))
        self.assertIn("function Set-AdminProtectedAcl", src)
        self.assertIn("function Test-AdminProtectedAcl", src)
        self.assertIn("Set-AdminProtectedAcl -Path $installPath", src)
        self.assertIn("Set-AdminProtectedAcl -Path $pdRun -Directory", src)
        self.assertIn("Test-AdminProtectedAcl -Path $pd", src)
        self.assertIn("Test-AdminProtectedAcl -Path $installPath", src)
        self.assertIn("Get-ChildItem -LiteralPath $pdRun -File", src)

    def test_set_mode_and_setup_user_support_pure(self):
        sm = read_text(os.path.join(APP_DIR, "set-mode.ps1"))
        self.assertIn("[ValidateSet('perapp', 'tun', 'game', 'pure')]", sm)
        su = read_text(os.path.join(APP_DIR, "setup-user.ps1"))
        self.assertIn("'perapp', 'tun', 'game', 'pure'", su)
        self.assertIn("$curMode -eq 'pure'", su)
        self.assertIn("$activeMode -ne 'pure'", su)



class TestPortableV230AndSingleInstance(unittest.TestCase):
    def test_multiproto_share_links_pass_tun_validator(self):
        import base64
        vmess_payload = base64.b64encode(json.dumps({
            "v": "2",
            "ps": "dummy-vmess",
            "add": "203.0.113.13",
            "port": "443",
            "id": "00000000-0000-0000-0000-000000000000",
            "aid": "0",
            "scy": "auto",
            "net": "tcp",
            "tls": "tls",
            "sni": "example.com",
        }).encode("utf-8")).decode("ascii")
        synth_vmess = "vmess://" + vmess_payload
        with tempfile.TemporaryDirectory() as td:
            cfg = build_tun_config(td, [SYNTH_VLESS, SYNTH_TROJAN, synth_vmess, SYNTH_SS], selector_mode=True)
            out_types = {ob["type"] for ob in cfg["outbounds"]}
            for t in ("vless", "trojan", "vmess", "shadowsocks", "direct"):
                self.assertIn(t, out_types)
            cfg_path = os.path.join(td, "sing-box.tun.multi.json")
            with open(cfg_path, "w", encoding="utf-8") as f:
                json.dump(cfg, f, ensure_ascii=False, indent=2)
            ps_script = os.path.join(td, "validate_multi.ps1")
            with open(ps_script, "w", encoding="ascii", newline="\n") as f:
                f.write(
                    "$ErrorActionPreference='Stop'\n"
                    ". $env:PAP_TUNLIB\n"
                    "$cfg = Get-Content -LiteralPath $env:PAP_CFG -Raw -Encoding UTF8\n"
                    "$res = Test-TunConfig -Config $cfg -TunHome $env:PAP_TUNHOME\n"
                    "if ($res.Ok) { Write-Output 'VALID_OK'; exit 0 }\n"
                    "Write-Output ('VALID_FAIL: ' + ($res.Errors -join '; ')); exit 1\n"
                )
            env = dict(os.environ)
            env["PAP_TUNLIB"] = TUN_LIB
            env["PAP_CFG"] = cfg_path
            env["PAP_TUNHOME"] = td
            p = subprocess.run(
                ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ps_script],
                capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=40, env=env,
            )
            self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
            self.assertIn("VALID_OK", p.stdout)

    def test_single_instance_fix_preserved(self):
        src = read_text(os.path.join(APP_DIR, "ui_server.py"))
        html = read_text(os.path.join(APP_DIR, "ui", "index.html"))
        self.assertIn('UI_WINDOW_TITLE = "PerAppProxy · 分应用代理控制台"', src)
        self.assertIn('<title>PerAppProxy · 分应用代理控制台</title>', html)
        self.assertIn('"CabinetWClass"', src)
        self.assertIn('"ExploreWClass"', src)
        self.assertIn('"app": "PerAppProxyUI"', src)
        self.assertIn("ui-error.log", src)

    def test_nodes_config_api_and_csrf_protection(self):
        with tempfile.TemporaryDirectory() as td:
            saved = {}
            for name in ("APP_ROOT", "STATE_DIR", "CONFIG_DIR", "LOG_DIR", "TUN_HOME", "ICON_DIR", "UI_STATE_PATH"):
                saved[name] = getattr(ui_server, name)
            ui_server.APP_ROOT = td
            ui_server.STATE_DIR = os.path.join(td, "state")
            ui_server.CONFIG_DIR = os.path.join(td, "config")
            ui_server.LOG_DIR = os.path.join(td, "logs")
            ui_server.TUN_HOME = os.path.join(td, "tunhome")
            ui_server.ICON_DIR = os.path.join(td, "state", "icons")
            ui_server.UI_STATE_PATH = os.path.join(td, "state", "ui.json")
            for d in (ui_server.STATE_DIR, ui_server.CONFIG_DIR, ui_server.LOG_DIR, ui_server.TUN_HOME, ui_server.ICON_DIR):
                os.makedirs(d, exist_ok=True)
            token = "tok-nodes-cfg"
            rt = ui_server.RuntimeState(token)
            srv = ui_server.ReusableThreadingHTTPServer(("127.0.0.1", 0), ui_server.make_handler(rt, b"<html></html>"))
            port = srv.server_address[1]
            th = threading.Thread(target=srv.serve_forever, daemon=True)
            th.start()
            try:
                def call(method, path, headers=None, body=None):
                    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                    h = {"Host": "127.0.0.1:%d" % port, "X-UI-Token": token}
                    if headers:
                        h.update(headers)
                    raw = json.dumps(body).encode("utf-8") if body is not None else None
                    if raw is not None:
                        h["Content-Type"] = "application/json"
                    conn.request(method, path, body=raw, headers=h)
                    resp = conn.getresponse()
                    data = json.loads(resp.read().decode("utf-8"))
                    conn.close()
                    return resp.status, data

                # Cross-origin POST rejected with 403
                st_evil, d_evil = call("POST", "/api/nodes/config", {"Origin": "http://evil.example"}, {"nodes_text": SYNTH_VLESS})
                self.assertEqual(st_evil, 403)
                self.assertEqual(d_evil.get("error"), "forbidden_origin")

                # Same-origin POST succeeds and writes nodes.txt + reload.flag
                st_ok, d_ok = call(
                    "POST", "/api/nodes/config",
                    {"Origin": "http://127.0.0.1:%d" % port, "Sec-Fetch-Site": "same-origin"},
                    {"nodes_text": SYNTH_VLESS + "\n" + SYNTH_TROJAN, "v2rayN_dir": ""},
                )
                self.assertEqual(st_ok, 200, d_ok)
                self.assertEqual(d_ok.get("count"), 2)
                self.assertTrue(os.path.exists(os.path.join(ui_server.STATE_DIR, "reload.flag")))

                # GET /api/nodes/config returns saved content
                st_get, d_get = call("GET", "/api/nodes/config")
                self.assertEqual(st_get, 200)
                self.assertIn("dummy-vless", d_get.get("nodes_text", ""))
                self.assertIn("dummy-trojan", d_get.get("nodes_text", ""))
            finally:
                srv.shutdown()
                srv.server_close()
                for name, val in saved.items():
                    setattr(ui_server, name, val)

    def test_no_personal_hardcoded_defaults(self):
        import base64
        # Encoded forbidden markers so test source itself never carries sensitive literals.
        banned = [
            base64.b64decode(b).decode("utf-8")
            for b in (
                b"YXV0by0xMjc=",
                b"MzguOTguMTkwLjEyNw==",
                b"6L+B56e75YyF",
                b"ZGVlcHNlZWstaGFybmVzcw==",
                b"5qmZ5a2Q55qu",
                b"aWxpbmthaQ==",
                b"MDA4SVA=",
                b"MTkyLjE2OC4zMS4=",
                b"REVTS1RPUC04MjhRTjNP",
                b"REVTS1RPUC1NMzM4QlZO",
                b"QzpcVXNlcnNcQQ==",
                b"NDgwMzQ5NTM2MjgxMzEzMDY3Ng==",
                b"NDk1MjYyNjE1NjI0Mzg3OTU2Mw==",
            )
        ]
        skip_exts = {".srs", ".ico", ".png", ".exe", ".dll", ".zip"}
        scanned = 0
        for dirpath, dirnames, filenames in os.walk(APP_ROOT):
            dirnames[:] = [d for d in dirnames if d not in (".git", "__pycache__")]
            for fn in filenames:
                ext = os.path.splitext(fn)[1].lower()
                if ext in skip_exts:
                    continue
                fp = os.path.join(dirpath, fn)
                rel = os.path.relpath(fp, APP_ROOT)
                txt = read_text(fp)
                scanned += 1
                for tok in banned:
                    self.assertNotIn(tok, txt, rel)
        self.assertGreaterEqual(scanned, 20)


class TestV231SmartSplitAndRefinedUi(unittest.TestCase):
    def _copy_rules(self, target_dir):
        os.makedirs(target_dir, exist_ok=True)
        for tag, fname in gen_config.RULE_SET_FILES:
            src = os.path.join(RULES_SRC, fname)
            self.assertTrue(os.path.isfile(src), "missing rule set: " + src)
            shutil.copy2(src, os.path.join(target_dir, fname))

    def test_perapp_offline_smart_split_rule_order_and_local_srs(self):
        with tempfile.TemporaryDirectory() as td:
            rules_dir = os.path.join(td, "config", "rules")
            self._copy_rules(rules_dir)
            _write_nodes_txt(td, [SYNTH_VLESS])
            cfg, _rt, _nodes, _chosen, _nmap = gen_config.build(
                {"local_port": 18080, "clash_port": 9090, "selector_mode": False, "node_id": ""},
                td,
                mode="perapp",
            )
            route = cfg["route"]
            self.assertEqual(route["final"], "proxy")
            rsets = route.get("rule_set") or []
            self.assertEqual(
                [rs["tag"] for rs in rsets],
                ["geosite-google", "geosite-gfw", "geosite-cn", "geoip-cn"],
            )
            for rs in rsets:
                self.assertEqual(rs["type"], "local")
                self.assertEqual(rs["format"], "binary")
                self.assertTrue(os.path.normcase(rs["path"]).startswith(os.path.normcase(rules_dir)))

            rules = route["rules"]
            self.assertEqual(rules[0], {"ip_is_private": True, "outbound": "direct"})
            self.assertEqual(rules[1]["outbound"], "direct")
            self.assertEqual(rules[1]["domain_suffix"], ["local", "lan", "localhost"])
            self.assertEqual(rules[2]["outbound"], "direct")
            self.assertIn("taobao.com", rules[2]["domain_suffix"])
            self.assertIn("weixin.qq.com", rules[2]["domain_suffix"])
            self.assertEqual(rules[3], {"rule_set": ["geosite-google", "geosite-gfw"], "outbound": "proxy"})
            self.assertEqual(rules[4]["outbound"], "proxy")
            self.assertIn("google.com", rules[4]["domain_suffix"])
            self.assertEqual(rules[5], {"rule_set": ["geosite-cn", "geoip-cn"], "outbound": "direct"})

            if os.path.exists(SINGBOX_EXE):
                cfg_path = os.path.join(td, "perapp.json")
                with open(cfg_path, "w", encoding="utf-8") as f:
                    json.dump(cfg, f, ensure_ascii=False, indent=2)
                cp = subprocess.run([SINGBOX_EXE, "check", "-c", cfg_path], capture_output=True, text=True)
                self.assertEqual(cp.returncode, 0, cp.stdout + cp.stderr)

    def test_perapp_smart_split_degrades_gracefully_without_srs(self):
        with tempfile.TemporaryDirectory() as td:
            _write_nodes_txt(td, [SYNTH_VLESS])
            cfg, _rt, _nodes, _chosen, _nmap = gen_config.build(
                {"local_port": 18080, "clash_port": 9090, "selector_mode": False, "node_id": ""},
                td,
                mode="perapp",
            )
            route = cfg["route"]
            self.assertFalse(route.get("rule_set"))
            self.assertEqual(route["final"], "proxy")
            self.assertTrue(any(r.get("outbound") == "direct" and "taobao.com" in (r.get("domain_suffix") or []) for r in route["rules"]))
            self.assertTrue(any(r.get("outbound") == "proxy" and "google.com" in (r.get("domain_suffix") or []) for r in route["rules"]))

    def test_tun_offline_smart_split_uses_tun_home_rules_dir(self):
        with tempfile.TemporaryDirectory() as td:
            tun_rules = os.path.join(td, "rules")
            cfg = build_tun_config(td, lines=[SYNTH_VLESS])
            rsets = cfg["route"].get("rule_set") or []
            self.assertEqual({rs["tag"] for rs in rsets}, {"geosite-google", "geosite-gfw", "geosite-cn", "geoip-cn"})
            for rs in rsets:
                self.assertEqual(rs["type"], "local")
                self.assertEqual(rs["format"], "binary")
                self.assertTrue(os.path.normcase(rs["path"]).startswith(os.path.normcase(tun_rules)))
            dns_rules = cfg["dns"]["rules"]
            self.assertTrue(any(r.get("rule_set") == ["geosite-cn"] and r.get("server") == "dns-cn" for r in dns_rules))
            self.assertTrue(any(set(r.get("rule_set") or []) == {"geosite-google", "geosite-gfw"} and r.get("server") == "dns-proxy" for r in dns_rules))
            self.assertTrue(any(set(r.get("rule_set") or []) == {"geosite-cn", "geoip-cn"} and r.get("outbound") == "direct" for r in cfg["route"]["rules"]))

    def test_ui_html_v231_refined_style_and_portable_controls(self):
        html = read_text(os.path.join(APP_DIR, "ui", "index.html"))
        for marker in (
            "#151923",
            "v2.5.0",
            "hysteria2://",
            "hysteria2 / hy2",
            ".mode-deck",
            'id="spark-svg"',
            "renderSparkline",
            "sig-bars",
            "kpi-speed-down",
            "kpi-speed-up",
            "openNodesConfigModal",
            'id="nodes-modal"',
            "saveNodesConfig",
            "empty-setup",
            "unconfigured",
            "(n.protocol || 'NODE').toUpperCase()",
            HINT_TEXT,
        ):
            self.assertIn(marker, html, "missing UI marker: " + marker)
        for forbidden in ("请检查 v2rayN 数据库", "本地 V2 内核", "本地 V2 代理", "从 v2rayN 同步节点并重载"):
            self.assertNotIn(forbidden, html, "unexpected desktop-only text in UI: " + forbidden)
        self.assertEqual(html.count('class="mode-btn'), 4)
        s_start = html.find("<script>")
        s_end = html.rfind("</script>")
        self.assertTrue(0 < s_start < s_end, "script block missing")
        node_bin = shutil.which("node")
        if node_bin:
            with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as tf:
                tf.write(html[s_start + len("<script>"):s_end])
                js_path = tf.name
            try:
                cp = subprocess.run([node_bin, "--check", js_path], capture_output=True, text=True)
                self.assertEqual(cp.returncode, 0, cp.stdout + cp.stderr)
            finally:
                try:
                    os.remove(js_path)
                except OSError:
                    pass


class TestV240Hysteria2CliAndLan(unittest.TestCase):
    SYNTH_HY2 = (
        "hysteria2://dummy-hy2-pass@203.0.113.10:443"
        "?sni=example.com&alpn=h3&insecure=1&obfs=salamander"
        "&obfs-password=dummy-obfs&mport=20000-30000#dummy-hy2"
    )
    SYNTH_HY2_SHORT = "hy2://dummy-hy2-short@203.0.113.21:8443?sni=example.org#dummy-hy2-short"

    def test_hysteria2_uri_and_configtype7_four_modes_check(self):
        import base64
        import sqlite3

        n1 = gen_config.parse_share_uri(self.SYNTH_HY2)
        self.assertEqual(n1["protocol"], "hysteria2")
        self.assertEqual(n1["network"], "udp")
        self.assertEqual(n1["security"], "tls")
        ob1 = n1["outbound"]
        self.assertEqual(ob1["type"], "hysteria2")
        self.assertEqual(ob1["server"], "203.0.113.10")
        self.assertEqual(ob1["server_port"], 443)
        self.assertEqual(ob1["password"], "dummy-hy2-pass")
        self.assertTrue(ob1["tls"]["insecure"])
        self.assertEqual(ob1["tls"]["alpn"], ["h3"])
        self.assertEqual(ob1["obfs"], {"type": "salamander", "password": "dummy-obfs"})
        self.assertEqual(ob1["server_ports"], ["20000:30000"])

        b64_sub = base64.b64encode((self.SYNTH_HY2_SHORT + "\n").encode("utf-8")).decode("ascii")
        expanded = gen_config.expand_nodes_text(b64_sub)
        self.assertEqual(expanded, [self.SYNTH_HY2_SHORT])
        n2 = gen_config.parse_share_uri(expanded[0])
        self.assertEqual(n2["protocol"], "hysteria2")
        self.assertEqual(n2["address"], "203.0.113.21")

        with tempfile.TemporaryDirectory() as td:
            vdir = os.path.join(td, "v2rayN")
            db_dir = os.path.join(vdir, "guiConfigs")
            os.makedirs(db_dir, exist_ok=True)
            db_path = os.path.join(db_dir, "guiNDB.db")
            con = sqlite3.connect(db_path)
            con.execute(
                """CREATE TABLE ProfileItem (
                    IndexId TEXT, ConfigType INTEGER, Remarks TEXT, Address TEXT, Port INTEGER,
                    Password TEXT, Network TEXT, StreamSecurity TEXT, Sni TEXT, Fingerprint TEXT,
                    PublicKey TEXT, ShortId TEXT, AllowInsecure TEXT, RequestHost TEXT, Path TEXT,
                    Security TEXT, ProtoExtra TEXT
                )"""
            )
            con.execute(
                "INSERT INTO ProfileItem VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (
                    "hy2-db-1", 7, "db-hy2", "203.0.113.22", 443, "dummy-db-pw", "", "tls",
                    "example.net", "", "", "", "true", "", "", "",
                    json.dumps({"SalamanderPass": "sal-pw", "Ports": "30000-31000,32000-32500"}),
                ),
            )
            con.execute(
                "INSERT INTO ProfileItem VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (
                    "vl-db-1", 5, "db-vless", "203.0.113.22", 443,
                    "00000000-0000-0000-0000-000000000000", "tcp", "tls",
                    "example.net", "chrome", "", "", "", "", "", "", "{}",
                ),
            )
            con.commit()
            con.close()

            rules_dir = os.path.join(td, "rules")
            os.makedirs(rules_dir, exist_ok=True)
            if os.path.isdir(RULES_SRC):
                for name in os.listdir(RULES_SRC):
                    if name.endswith(".srs"):
                        shutil.copy2(os.path.join(RULES_SRC, name), os.path.join(rules_dir, name))
            _write_nodes_txt(td, [self.SYNTH_HY2])
            routing = {"local_port": 18080, "clash_port": 9090, "selector_mode": True, "v2rayN_dir": vdir}

            for mode in modes.VALID_MODES:
                cfg, _rt, nodes, _ch, nmap = gen_config.build(routing, td, mode=mode, tun_home=td)
                protos = {n["protocol"] for n in nodes}
                self.assertIn("hysteria2", protos)
                self.assertIn("vless", protos)
                self.assertTrue(any(m["protocol"] == "hysteria2" for m in nmap))
                if os.path.exists(SINGBOX_EXE):
                    cp = os.path.join(td, "hy2-%s.json" % mode)
                    with open(cp, "w", encoding="utf-8") as f:
                        json.dump(cfg, f, ensure_ascii=False, indent=2)
                    p = subprocess.run([SINGBOX_EXE, "check", "-c", cp], capture_output=True, text=True, timeout=30)
                    self.assertEqual(p.returncode, 0, "%s: %s%s" % (mode, p.stdout, p.stderr))
                if mode == "tun":
                    cfg_path = os.path.join(td, "hy2-tun-ps.json")
                    with open(cfg_path, "w", encoding="utf-8") as f:
                        json.dump(cfg, f, ensure_ascii=False, indent=2)
                    ps_script = os.path.join(td, "val_hy2.ps1")
                    with open(ps_script, "w", encoding="ascii", newline="\n") as f:
                        f.write(
                            "$ErrorActionPreference='Stop'\n"
                            ". $env:PAP_TUNLIB\n"
                            "$cfg = Get-Content -LiteralPath $env:PAP_CFG -Raw -Encoding UTF8\n"
                            "$res = Test-TunConfig -Config $cfg -TunHome $env:PAP_TUNHOME\n"
                            "if ($res.Ok) { Write-Output 'VALID_OK'; exit 0 }\n"
                            "Write-Output ('VALID_FAIL: ' + ($res.Errors -join '; ')); exit 1\n"
                        )
                    env = dict(os.environ)
                    env["PAP_TUNLIB"] = TUN_LIB
                    env["PAP_CFG"] = cfg_path
                    env["PAP_TUNHOME"] = td
                    pr = subprocess.run(
                        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ps_script],
                        capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=40, env=env,
                    )
                    self.assertEqual(pr.returncode, 0, pr.stdout + pr.stderr)
                    self.assertIn("VALID_OK", pr.stdout)

    def test_ui_server_hy2_same_port_collision_and_cli_proc(self):
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            saved = {}
            for name in ("APP_ROOT", "STATE_DIR", "CONFIG_DIR", "LOG_DIR"):
                saved[name] = getattr(ui_server, name)
            ui_server.APP_ROOT = td
            ui_server.STATE_DIR = os.path.join(td, "state")
            ui_server.CONFIG_DIR = os.path.join(td, "config")
            ui_server.LOG_DIR = os.path.join(td, "logs")
            os.makedirs(ui_server.STATE_DIR, exist_ok=True)
            os.makedirs(ui_server.CONFIG_DIR, exist_ok=True)
            try:
                _write_nodes_txt(td, [SYNTH_VLESS, self.SYNTH_HY2])
                cfg, _rt, _nodes, _ch, _nmap = gen_config.build(
                    {"local_port": 18080, "clash_port": 9090, "selector_mode": True, "node_id": ""},
                    td,
                    mode="perapp",
                )
                with open(os.path.join(ui_server.CONFIG_DIR, "sing-box.json"), "w", encoding="utf-8") as f:
                    json.dump(cfg, f)
                # Intentionally omit nodes-map.json so tag matching relies on (server, port, protocol).
                tmap = ui_server.read_singbox_tag_map()
                self.assertEqual(tmap["node-1"]["protocol"], "vless")
                self.assertEqual(tmap["node-2"]["protocol"], "hysteria2")
                with mock.patch.object(ui_server, "clash_req", side_effect=RuntimeError("offline")):
                    payload = ui_server.build_nodes_payload()
                by_tag = {n["tag"]: n for n in payload["nodes"]}
                self.assertEqual(by_tag["node-1"]["protocol"], "vless")
                self.assertEqual(by_tag["node-1"]["remarks"], "dummy-vless")
                self.assertEqual(by_tag["node-2"]["protocol"], "hysteria2")
                self.assertEqual(by_tag["node-2"]["remarks"], "dummy-hy2")
                self.assertEqual(by_tag["node-2"]["network"], "udp")

                rt = ui_server.RuntimeState("tok")
                with mock.patch.object(ui_server, "check_proc_running", side_effect=lambda name: name == "ProxyBridge_CLI.exe"):
                    procs = rt.get_procs()
                self.assertTrue(procs["proxy_bridge"])
                self.assertFalse(procs["sing_box"])
            finally:
                for name, val in saved.items():
                    setattr(ui_server, name, val)

    def test_allow_lan_default_loopback_and_opt_in(self):
        tpl = json.loads(read_text(os.path.join(APP_ROOT, "config", "routing.json")))
        self.assertIs(tpl.get("allow_lan"), False)
        for mode in modes.VALID_MODES:
            inb = gen_config.build_inbounds(mode=mode, port=18080, allow_lan=False)
            mixed = [i for i in inb if i["type"] == "mixed"][0]
            self.assertEqual(mixed["listen"], "127.0.0.1", mode)

        for mode in ("perapp", "game", "pure"):
            inb = gen_config.build_inbounds(mode=mode, port=18080, allow_lan=True)
            mixed = [i for i in inb if i["type"] == "mixed"][0]
            self.assertEqual(mixed["listen"], "0.0.0.0", mode)
        tun_inb = gen_config.build_inbounds(mode="tun", port=18080, allow_lan=True)
        tun_mixed = [i for i in tun_inb if i["type"] == "mixed"][0]
        self.assertEqual(tun_mixed["listen"], "127.0.0.1")

        with tempfile.TemporaryDirectory() as td:
            rules_dir = os.path.join(td, "rules")
            os.makedirs(rules_dir, exist_ok=True)
            _write_nodes_txt(td, [self.SYNTH_HY2])
            cfg, _rt, _n, _c, _m = gen_config.build(
                {"local_port": 18080, "clash_port": 9090, "allow_lan": True},
                td,
                mode="perapp",
                tun_home=td,
            )
            self.assertEqual(cfg["inbounds"][0]["listen"], "0.0.0.0")
            self.assertEqual(cfg["experimental"]["clash_api"]["external_controller"], "127.0.0.1:9090")

        init_src = read_text(os.path.join(APP_DIR, "init_state.py"))
        self.assertIn('"allow_lan": False', init_src)
        self.assertIn('state["allow_lan"] = bool(old["allow_lan"])', init_src)

    def test_v240_icons_controller_and_setup_profile(self):
        from unittest import mock

        for fn in ("perapp-proxy.ico", "proxybridge.ico", "tray-running.ico", "tray-off.ico", "tray-error.ico"):
            fp = os.path.join(APP_DIR, "ui", fn)
            self.assertTrue(os.path.isfile(fp), "missing icon: " + fn)
            with open(fp, "rb") as f:
                hdr = f.read(4)
            self.assertEqual(hdr, b"\x00\x00\x01\x00", "invalid ICO header: " + fn)

        ctrl = read_text(os.path.join(APP_DIR, "controller.ps1"))
        for marker in (
            "ProxyBridge_CLI",
            "Get-TrayIcon",
            "Dispose-TrayIcons",
            "Hide-PbTrayIcon",
            "unconfigured",
            "Save-ModeState",
        ):
            self.assertIn(marker, ctrl)
        self.assertGreaterEqual(ctrl.count("Save-ModeState"), 9)

        su = read_text(os.path.join(APP_DIR, "setup-user.ps1"))
        self.assertIn("Remove-ItemProperty -Path $runKey -Name 'ProxyBridge'", su)
        self.assertIn("perapp-proxy.ico", su)
        self.assertIn("proxybridge.ico", su)

        with tempfile.TemporaryDirectory() as td:
            cfg_dir = os.path.join(td, "config")
            os.makedirs(cfg_dir, exist_ok=True)
            with open(os.path.join(cfg_dir, "app-rules.json"), "w", encoding="utf-8") as f:
                json.dump({"github_global": True, "apps": []}, f)
            fake_appdata = os.path.join(td, "appdata")
            os.makedirs(fake_appdata, exist_ok=True)
            with mock.patch.dict(os.environ, {"APPDATA": fake_appdata}):
                setup_profile.write_proxybridge_profile(mode="perapp", root=td)
            with open(os.path.join(fake_appdata, "ProxyBridge", "settings.json"), "r", encoding="utf-8") as f:
                settings = json.load(f)
            self.assertIs(settings.get("StartWithWindows"), False)


class TestV250SelfHealLanProxyAndWildcards(unittest.TestCase):
    def test_modes_self_heal_optional_passthrough_and_sanitization(self):
        self.assertNotIn("self_heal", modes.default_modes())
        self.assertNotIn("self_heal", modes.normalize_modes({"mode": "perapp"}))
        with tempfile.TemporaryDirectory() as td:
            saved = modes.save_modes(td, {
                "mode": "perapp",
                "self_heal": {
                    "enabled": True,
                    "stagger_sec": 15,
                    "fail_threshold": 3,
                    "reload_cooldown_sec": 120,
                    "max_reloads_per_10m": 3,
                    "breaker_cooldown_sec": 600,
                    "bad_key": "ignored",
                    "probe_interval_sec": 1,
                    "grace_sec": True,
                },
            })
            self.assertEqual(saved["self_heal"], {
                "enabled": True,
                "stagger_sec": 15,
                "fail_threshold": 3,
                "reload_cooldown_sec": 120,
                "max_reloads_per_10m": 3,
                "breaker_cooldown_sec": 600,
            })
            loaded = modes.load_modes(td)
            self.assertEqual(loaded["self_heal"]["stagger_sec"], 15)
            self.assertNotIn("bad_key", loaded["self_heal"])
            self.assertNotIn("probe_interval_sec", loaded["self_heal"])
            self.assertNotIn("grace_sec", loaded["self_heal"])

    def test_auto_best_and_auto_failover_v25_fast_params_and_stable_tags(self):
        with tempfile.TemporaryDirectory() as td:
            _write_nodes_txt(td, [SYNTH_VLESS, SYNTH_TROJAN, SYNTH_SS])
            first_nodes, _ = gen_config.load_all_nodes({}, td)
            expected_tags = {n["id"]: "node-%d" % i for i, n in enumerate(first_nodes, start=1)}

            for chosen in first_nodes:
                cfg, _rt, _nodes, _ch, node_map = gen_config.build(
                    {"node_id": chosen["id"], "selector_mode": True, "local_port": 18080},
                    td,
                    mode="perapp",
                )
                actual_tags = {m["id"]: m["tag"] for m in node_map}
                self.assertEqual(actual_tags, expected_tags)
                defaults = [m["id"] for m in node_map if m["is_default"]]
                self.assertEqual(defaults, [chosen["id"]])
                obs = {o["tag"]: o for o in cfg["outbounds"]}
                sel = obs["proxy"]
                self.assertEqual(sel["default"], "auto-best")
                self.assertEqual(sel["outbounds"][0], "auto-best")
                self.assertEqual(sel["outbounds"][1], expected_tags[chosen["id"]])
                self.assertEqual(len(sel["outbounds"]), len(set(sel["outbounds"])))
                self.assertTrue(sel["interrupt_exist_connections"])
                ab = obs["auto-best"]
                self.assertEqual(ab["type"], "urltest")
                self.assertEqual(ab["interval"], "1m")
                self.assertEqual(ab["tolerance"], 400)
                self.assertEqual(ab["idle_timeout"], "30m")
                self.assertTrue(ab["interrupt_exist_connections"])

            fo_cfg, _rt, _n, _c, _m = gen_config.build(
                {"node_id": first_nodes[0]["id"], "selector_mode": False, "auto_failover": True, "local_port": 18080},
                td,
                mode="perapp",
            )
            fo_proxy = next(o for o in fo_cfg["outbounds"] if o["tag"] == "proxy")
            self.assertEqual(fo_proxy["type"], "urltest")
            self.assertEqual(fo_proxy["interval"], "1m")
            self.assertEqual(fo_proxy["tolerance"], 400)
            self.assertTrue(fo_proxy["interrupt_exist_connections"])

            # Single-node direct selection respects chosen_idx
            last = first_nodes[-1]
            single_cfg, _rt, _n, _c, single_map = gen_config.build(
                {"node_id": last["id"], "selector_mode": False, "auto_failover": False, "local_port": 18080},
                td,
                mode="perapp",
            )
            self.assertEqual(single_cfg["outbounds"][0]["server"], last["address"])
            self.assertEqual([m["id"] for m in single_map if m["tag"] == "proxy"], [last["id"]])

    def test_cache_file_enabled_for_user_modes_and_absent_for_tun(self):
        with tempfile.TemporaryDirectory() as td:
            _write_nodes_txt(td, [SYNTH_VLESS, SYNTH_TROJAN])
            for m in ("perapp", "game", "pure"):
                cfg, _rt, _n, _c, _m = gen_config.build(
                    {"selector_mode": True, "local_port": 18080}, td, mode=m
                )
                cf = cfg["experimental"].get("cache_file")
                self.assertIsNotNone(cf, "cache_file missing for mode=" + m)
                self.assertTrue(cf["enabled"])
                self.assertNotIn("store_selected", cf)
                self.assertEqual(cf["path"], os.path.join(td, "state", "cache.db"))

            tun_cfg = build_tun_config(td, [SYNTH_VLESS, SYNTH_TROJAN], selector_mode=True)
            self.assertEqual(list(tun_cfg["experimental"].keys()), ["clash_api"])
            self.assertNotIn("cache_file", tun_cfg["experimental"])

    def test_lan_proxy_disabled_by_default_and_valid_rfc1918(self):
        priv_a = ".".join(("10", "0", "0", "5"))
        priv_b = ".".join(("172", "16", "1", "2"))
        priv_c = ".".join(("192", "168", "50", "10"))
        with tempfile.TemporaryDirectory() as td:
            _write_nodes_txt(td, [SYNTH_VLESS])
            cfg0, _rt, _n, _c, _m = gen_config.build({"local_port": 18080}, td, mode="perapp")
            self.assertEqual(len(cfg0["inbounds"]), 1)
            self.assertEqual(cfg0["inbounds"][0]["tag"], "mixed-in")

            for listen_ip, raw_port, exp_port in (
                (priv_c, None, 18088),
                (priv_a, 18089, 18089),
                (priv_b, 20000, 20000),
            ):
                routing = {
                    "local_port": 18080,
                    "lan_proxy_enabled": True,
                    "lan_proxy_listen": listen_ip,
                }
                if raw_port is not None:
                    routing["lan_proxy_port"] = raw_port
                cfg, _rt, _n, _c, _m = gen_config.build(routing, td, mode="perapp")
                self.assertEqual(len(cfg["inbounds"]), 2)
                self.assertEqual(cfg["inbounds"][1], {
                    "type": "mixed",
                    "tag": "lan-mixed-in",
                    "listen": listen_ip,
                    "listen_port": exp_port,
                })
                if os.path.exists(SINGBOX_EXE):
                    cp_path = os.path.join(td, "lan-%d.json" % exp_port)
                    with open(cp_path, "w", encoding="utf-8") as f:
                        json.dump(cfg, f)
                    p = subprocess.run(
                        [SINGBOX_EXE, "check", "-c", cp_path],
                        capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=30,
                    )
                    self.assertEqual(p.returncode, 0, p.stdout + p.stderr)

    def test_lan_proxy_rejects_non_rfc1918_and_conflicting_ports(self):
        priv_c = ".".join(("192", "168", "50", "10"))
        bad_ips = (
            "0.0.0.0",
            "127.0.0.1",
            ".".join(("8", "8", "8", "8")),
            ".".join(("169", "254", "1", "1")),
            ".".join(("100", "64", "0", "1")),
            "::1",
            "",
            "localhost",
            ".".join(("192", "168", "50", "1")) + "/24",
        )
        for bad_ip in bad_ips:
            with self.assertRaises(ValueError, msg="expected ValueError for " + repr(bad_ip)):
                gen_config.build_inbounds(
                    mode="perapp",
                    port=18080,
                    lan_proxy={"lan_proxy_enabled": True, "lan_proxy_listen": bad_ip, "lan_proxy_port": 18088},
                )
        for bad_port in (80, 1023, 65536, True, "abc", 18080, 9090, 18099):
            with self.assertRaises(ValueError, msg="expected ValueError for port " + repr(bad_port)):
                gen_config.build_inbounds(
                    mode="perapp",
                    port=18080,
                    lan_proxy={"lan_proxy_enabled": True, "lan_proxy_listen": priv_c, "lan_proxy_port": bad_port},
                )

    def test_lan_proxy_ignored_in_tun_mode_and_passes_tun_validator(self):
        priv_c = ".".join(("192", "168", "50", "10"))
        with tempfile.TemporaryDirectory() as td:
            rules_dir = os.path.join(td, "rules")
            os.makedirs(rules_dir, exist_ok=True)
            if os.path.isdir(RULES_SRC):
                for name in os.listdir(RULES_SRC):
                    if name.endswith(".srs"):
                        shutil.copy2(os.path.join(RULES_SRC, name), os.path.join(rules_dir, name))
            _write_nodes_txt(td, [SYNTH_VLESS, SYNTH_TROJAN])
            tun_cfg, _rt, _n, _c, _m = gen_config.build(
                {
                    "local_port": 18080,
                    "selector_mode": True,
                    "lan_proxy_enabled": True,
                    "lan_proxy_listen": priv_c,
                    "lan_proxy_port": 18088,
                },
                td,
                mode="tun",
                tun_home=td,
            )
            self.assertEqual([i["tag"] for i in tun_cfg["inbounds"]], ["tun-in", "mixed-in"])
            cfg_path = os.path.join(td, "tun-lan.json")
            with open(cfg_path, "w", encoding="utf-8") as f:
                json.dump(tun_cfg, f)
            ps_script = os.path.join(td, "validate_tun_lan.ps1")
            with open(ps_script, "w", encoding="ascii", newline="\n") as f:
                f.write(
                    "$ErrorActionPreference='Stop'\n"
                    ". $env:PAP_TUNLIB\n"
                    "$cfg = Get-Content -LiteralPath $env:PAP_CFG -Raw -Encoding UTF8\n"
                    "$res = Test-TunConfig -Config $cfg -TunHome $env:PAP_TUNHOME\n"
                    "if ($res.Ok) { Write-Output 'VALID_OK'; exit 0 }\n"
                    "Write-Output ('VALID_FAIL: ' + ($res.Errors -join '; ')); exit 1\n"
                )
            env = dict(os.environ)
            env["PAP_TUNLIB"] = TUN_LIB
            env["PAP_CFG"] = cfg_path
            env["PAP_TUNHOME"] = td
            pv = subprocess.run(
                ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ps_script],
                capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=40, env=env,
            )
            self.assertEqual(pv.returncode, 0, pv.stdout + pv.stderr)
            self.assertIn("VALID_OK", pv.stdout)

    def test_setup_profile_includes_agy_and_orca_wildcards(self):
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            ag_exe = os.path.join(td, "Programs", "antigravity", "Antigravity.exe")
            orca_exe = os.path.join(td, "Programs", "orca", "Orca.exe")
            for fp in (ag_exe, orca_exe):
                os.makedirs(os.path.dirname(fp), exist_ok=True)
                with open(fp, "w", encoding="utf-8") as f:
                    f.write("stub")
            with mock.patch.dict(os.environ, {"LOCALAPPDATA": td}):
                res = setup_profile.default_app_rules()
            by_id = {a["id"]: a for a in res["apps"]}
            self.assertIn("antigravity", by_id)
            self.assertIn("agy.exe*", by_id["antigravity"]["processes"])
            self.assertIn("*.old", by_id["antigravity"]["processes"])
            self.assertIn("orca", by_id)
            self.assertIn("Orca.exe*", by_id["orca"]["processes"])

        self.assertIn("orca.dev", gen_config.PROXY_DOMAIN_SUFFIX)
        self.assertIn("onorca.dev", gen_config.PROXY_DOMAIN_SUFFIX)

    def test_v25_controller_setup_user_and_watchdog_static_wiring(self):
        ctrl = read_text(os.path.join(APP_DIR, "controller.ps1"))
        self.assertIn("Resolve-PbLaunchSpec", ctrl)
        self.assertIn("function Test-IsAdmin", ctrl)
        self.assertIn("-IsElevated:$isAdmin", ctrl)
        self.assertIn("-PassThru", ctrl)
        self.assertIn("HasExited", ctrl)
        self.assertIn("PbGuiRunning    = (@(Get-PbClientProcess).Count -gt 0)", ctrl)
        self.assertIn("PapNetChangeWatcher", ctrl)
        self.assertIn("Start-AsyncSelfHealProbe", ctrl)
        self.assertIn("Start-AsyncSelfHealTier1", ctrl)
        self.assertIn("Dispose-SelfHealResources", ctrl)
        self.assertIn("Step-SelfHeal", ctrl)
        self.assertIn("DELETE", ctrl)
        self.assertIn("http://127.0.0.1:9090/connections", ctrl)
        self.assertEqual(ctrl.count("timeout=2500"), 2)
        self.assertEqual(ctrl.count("$req.Timeout = 5000"), 2)
        self.assertEqual(ctrl.count("$req.ReadWriteTimeout = 5000"), 2)
        self.assertNotIn("timeout=4000", ctrl)
        self.assertIn("param([switch]$ResetBreaker)", ctrl)
        self.assertIn("Set-SelfHealGrace -State $script:SelfHealState -Reason 'rollback_to_perapp' -ResetBreaker", ctrl)
        self.assertIn('Set-SelfHealGrace -State $script:SelfHealState -Reason "mode_switch_$To" -ResetBreaker', ctrl)
        self.assertEqual(ctrl.count("Apply-Routing -ResetBreaker"), 3)
        sh_section = ctrl.split("# v2.5 async self-heal", 1)[1].split("if ($now -ge $script:lastLogTrim)", 1)[0]
        self.assertNotIn("core.log", sh_section)
        self.assertNotIn("CoreLog", sh_section)
        self.assertNotIn("-ResetBreaker", sh_section)
        self.assertIn("Build-ControllerRestartScript -OldPid $PID -ScriptPath $PSCommandPath -LogPath $script:ControllerLog", ctrl)
        self.assertIn("PerAppProxy-Restarter", ctrl)
        self.assertIn("restart-helper.ps1", ctrl)
        self.assertIn("223.5.5.5", ctrl)
        self.assertIn("DomesticOk", ctrl)
        self.assertIn("$obj['self_heal']", ctrl)

        su = read_text(os.path.join(APP_DIR, "setup-user.ps1"))
        self.assertIn("harden-task.ps1", su)
        uninst = read_text(os.path.join(APP_DIR, "uninstall.ps1"))
        self.assertIn("PerAppProxy-NetFailover", uninst)
        self.assertIn("PerAppProxy-Restarter", uninst)

        import ast
        with open(os.path.join(APP_DIR, "health_watchdog.py"), "r", encoding="utf-8") as hf:
            ast.parse(hf.read(), filename="health_watchdog.py")


if __name__ == "__main__":
    t0 = time.time()
    started = time.strftime("%Y-%m-%d %H:%M:%S")
    prog = unittest.main(exit=False, verbosity=2)
    elapsed = time.time() - t0
    ended = time.strftime("%Y-%m-%d %H:%M:%S")
    print("\n[test_v23_python] start=%s end=%s elapsed=%.3fs tests=%d" % (started, ended, elapsed, prog.result.testsRun))
    sys.exit(0 if prog.result.wasSuccessful() else 1)
