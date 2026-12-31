#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Generate sing-box config for PerAppProxy v2.4.0 (perapp / tun / game / pure).

Node sources (automatically merged, deduplicated):
  1. config/nodes.txt  — one share link per line (vless://, trojan://, vmess://, ss://, hysteria2://, hy2://)
                         also accepts raw Base64-encoded subscription text.
  2. Optional v2rayN SQLite database (guiConfigs/guiNDB.db) if v2rayN_dir is set.

v2.4.0 additions:
  - Hysteria2 share links (hysteria2:// / hy2://) and v2rayN ConfigType=7
    (supports SNI, ALPN, insecure, Salamander obfs, and port hopping server_ports).
  - Optional ``allow_lan`` (default False): when explicitly enabled outside TUN
    mode, the mixed proxy listens on 0.0.0.0; Clash API always stays on 127.0.0.1.

v2.3 hardening (TUN leak prevention):
  - TUN inbound owns both IPv4 and IPv6 addresses so auto_route takes over the
    IPv6 default route too (blocks IPv6 / Windows SMHNR bypassing split DNS).
  - Split DNS keeps ``strategy: ipv4_only`` and rejects AAAA queries, so clients
    never receive IPv6 literals.
  - Route hijacks DNS on protocol dns and destination port 53 (IPv4 & IPv6) and
    rejects global IPv6 traffic after LAN/private direct exemptions, forcing
    apps to fall back to the IPv4 path handled by sing-box.
  - ``pure`` runs the same user-mode (non-TUN) config as ``perapp``.

Usage:
  python gen_config.py --root APP_ROOT [--mode perapp|tun|game|pure] [--tun-home PATH] [--out PATH] [--check]
  python gen_config.py --root APP_ROOT --list-nodes
"""
import argparse
import base64
import hashlib
import ipaddress
import json
import os
import sqlite3
import subprocess
import sys
import urllib.parse

APP_DIR = os.path.dirname(os.path.abspath(__file__))
if APP_DIR not in sys.path:
    sys.path.insert(0, APP_DIR)

import modes  # noqa: E402

APP_ROOT_DEFAULT = os.path.dirname(APP_DIR)
DEFAULT_TUN_HOME = os.path.join(os.environ.get("ProgramData") or r"C:\ProgramData", "PerAppProxy")

DIRECT_DOMAIN_SUFFIX = [
    "taobao.com", "tmall.com", "alicdn.com", "tbcdn.cn", "mmstat.com",
    "alipay.com", "alibaba.com", "1688.com", "taobaocdn.com", "tb.cn",
    "weixin.qq.com", "wx.qq.com", "wechat.com",
]

PROXY_DOMAIN_SUFFIX = [
    "google.com", "googleapis.com", "gstatic.com", "github.com",
    "githubusercontent.com", "githubassets.com", "anthropic.com",
    "claude.ai", "openai.com", "chatgpt.com", "orca.dev", "onorca.dev",
]

LAN_EXCLUDE_CIDRS = [
    "127.0.0.0/8",
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "169.254.0.0/16",
    "224.0.0.0/4",
    "::1/128",
    "fc00::/7",
    "fe80::/10",
]

RFC1918_NETS = tuple(ipaddress.IPv4Network(c) for c in LAN_EXCLUDE_CIDRS[1:4])
RESERVED_LAN_PROXY_PORTS = (9090, 18099)

ANTICHEAT_PATH_REGEX = [r"(?i)\\(BattlEye|EasyAntiCheat|AntiCheatExpert)\\"]
RULE_SET_FILES = (
    ("geosite-google", "geosite-google.srs"),
    ("geosite-gfw", "geosite-gfw.srs"),
    ("geosite-cn", "geosite-cn.srs"),
    ("geoip-cn", "geoip-cn.srs"),
)


def read_json(path, default=None):
    try:
        with open(path, "r", encoding="utf-8-sig") as f:
            return json.load(f)
    except Exception:
        return {} if default is None else default


def b64_decode_relaxed(s):
    s = (s or "").strip().replace("-", "+").replace("_", "/")
    pad = (-len(s)) % 4
    if pad:
        s += "=" * pad
    return base64.b64decode(s).decode("utf-8", errors="replace")


def make_node_id(prefix, key_str):
    return prefix + "-" + hashlib.sha1(key_str.encode("utf-8", errors="replace")).hexdigest()[:12]


def _build_transport(net, host="", path="", service_name=""):
    net = (net or "tcp").strip().lower()
    if net in ("", "raw", "tcp", "none"):
        return None
    if net == "ws":
        tr = {"type": "ws", "path": path or "/"}
        if host:
            tr["headers"] = {"Host": host}
        return tr
    if net == "grpc":
        tr = {"type": "grpc"}
        if service_name:
            tr["service_name"] = service_name
        elif path:
            tr["service_name"] = path.lstrip("/")
        return tr
    if net == "httpupgrade":
        tr = {"type": "httpupgrade", "path": path or "/"}
        if host:
            tr["host"] = host
        return tr
    if net in ("h2", "http"):
        tr = {"type": "http", "path": path or "/"}
        if host:
            tr["host"] = [h.strip() for h in host.split(",") if h.strip()]
        return tr
    raise RuntimeError("暂不支持的传输协议: " + net)


def parse_vless_uri(uri):
    p = urllib.parse.urlsplit(uri)
    if p.scheme.lower() != "vless":
        raise RuntimeError("非 vless 链接")
    uuid = urllib.parse.unquote(p.username or "").strip()
    server = (p.hostname or "").strip()
    port = int(p.port or 443)
    if not uuid or not server:
        raise RuntimeError("VLESS 链接缺少 UUID 或服务器地址")
    q = {k.lower(): v[0] for k, v in urllib.parse.parse_qs(p.query, keep_blank_values=True).items() if v}
    remarks = urllib.parse.unquote(p.fragment or "").strip() or ("%s:%d" % (server, port))
    net = (q.get("type") or "tcp").lower()
    sec = (q.get("security") or "none").lower()

    ob = {
        "type": "vless",
        "server": server,
        "server_port": port,
        "uuid": uuid,
        "connect_timeout": "5s",
    }
    flow = (q.get("flow") or "").strip()
    if flow:
        ob["flow"] = flow

    if sec in ("tls", "reality"):
        sni = (q.get("sni") or q.get("host") or server).strip()
        tls = {
            "enabled": True,
            "server_name": sni,
            "utls": {"enabled": True, "fingerprint": (q.get("fp") or "chrome").strip() or "chrome"},
        }
        alpn_raw = (q.get("alpn") or "").strip()
        if alpn_raw:
            tls["alpn"] = [a.strip() for a in alpn_raw.split(",") if a.strip()]
        if sec == "reality":
            pbk = (q.get("pbk") or "").strip()
            if not pbk:
                raise RuntimeError("VLESS Reality 节点缺少 pbk (PublicKey)")
            tls["reality"] = {
                "enabled": True,
                "public_key": pbk,
                "short_id": (q.get("sid") or "").strip(),
            }
        elif (q.get("allowinsecure") or q.get("insecure") or "").lower() in ("1", "true"):
            tls["insecure"] = True
        ob["tls"] = tls

    tr = _build_transport(
        net,
        host=(q.get("host") or "").strip(),
        path=urllib.parse.unquote(q.get("path") or ""),
        service_name=urllib.parse.unquote(q.get("servicename") or ""),
    )
    if tr:
        ob["transport"] = tr

    nid = make_node_id("uri", "vless|%s|%d|%s|%s|%s" % (server, port, uuid, sec, net))
    return {
        "id": nid,
        "source": "nodes.txt",
        "protocol": "vless",
        "remarks": remarks,
        "address": server,
        "port": port,
        "network": net,
        "security": sec or "none",
        "outbound": ob,
    }


def parse_trojan_uri(uri):
    p = urllib.parse.urlsplit(uri)
    if p.scheme.lower() != "trojan":
        raise RuntimeError("非 trojan 链接")
    password = urllib.parse.unquote(p.username or "").strip()
    server = (p.hostname or "").strip()
    port = int(p.port or 443)
    if not password or not server:
        raise RuntimeError("Trojan 链接缺少密码或服务器地址")
    q = {k.lower(): v[0] for k, v in urllib.parse.parse_qs(p.query, keep_blank_values=True).items() if v}
    remarks = urllib.parse.unquote(p.fragment or "").strip() or ("%s:%d" % (server, port))
    net = (q.get("type") or "tcp").lower()
    sec = (q.get("security") or "tls").lower()

    ob = {
        "type": "trojan",
        "server": server,
        "server_port": port,
        "password": password,
        "connect_timeout": "5s",
    }
    if sec != "none":
        sni = (q.get("sni") or q.get("peer") or q.get("host") or server).strip()
        tls = {"enabled": True, "server_name": sni}
        if (q.get("fp") or "").strip():
            tls["utls"] = {"enabled": True, "fingerprint": q.get("fp").strip()}
        if (q.get("allowinsecure") or q.get("insecure") or "").lower() in ("1", "true"):
            tls["insecure"] = True
        ob["tls"] = tls

    tr = _build_transport(
        net,
        host=(q.get("host") or "").strip(),
        path=urllib.parse.unquote(q.get("path") or ""),
        service_name=urllib.parse.unquote(q.get("servicename") or ""),
    )
    if tr:
        ob["transport"] = tr

    nid = make_node_id("uri", "trojan|%s|%d|%s|%s" % (server, port, password, net))
    return {
        "id": nid,
        "source": "nodes.txt",
        "protocol": "trojan",
        "remarks": remarks,
        "address": server,
        "port": port,
        "network": net,
        "security": sec,
        "outbound": ob,
    }


def parse_vmess_uri(uri):
    raw_b64 = uri[len("vmess://"):].strip()
    data = json.loads(b64_decode_relaxed(raw_b64))
    server = str(data.get("add") or "").strip()
    port = int(data.get("port") or 443)
    uuid = str(data.get("id") or "").strip()
    if not server or not uuid:
        raise RuntimeError("VMess 链接缺少服务器或 UUID")
    remarks = str(data.get("ps") or "").strip() or ("%s:%d" % (server, port))
    net = str(data.get("net") or "tcp").strip().lower()
    sec = str(data.get("tls") or "none").strip().lower()
    alter_id = int(data.get("aid") or 0)
    cipher = str(data.get("scy") or "auto").strip() or "auto"

    ob = {
        "type": "vmess",
        "server": server,
        "server_port": port,
        "uuid": uuid,
        "security": cipher,
        "alter_id": alter_id,
        "connect_timeout": "5s",
    }
    if sec == "tls":
        sni = str(data.get("sni") or data.get("host") or server).strip()
        tls = {"enabled": True, "server_name": sni}
        if str(data.get("fp") or "").strip():
            tls["utls"] = {"enabled": True, "fingerprint": str(data.get("fp")).strip()}
        ob["tls"] = tls

    tr = _build_transport(
        net,
        host=str(data.get("host") or "").strip(),
        path=str(data.get("path") or ""),
        service_name=str(data.get("path") or ""),
    )
    if tr:
        ob["transport"] = tr

    nid = make_node_id("uri", "vmess|%s|%d|%s|%s" % (server, port, uuid, net))
    return {
        "id": nid,
        "source": "nodes.txt",
        "protocol": "vmess",
        "remarks": remarks,
        "address": server,
        "port": port,
        "network": net,
        "security": sec or "none",
        "outbound": ob,
    }


def parse_ss_uri(uri):
    body = uri[len("ss://"):].strip()
    remarks = ""
    if "#" in body:
        body, frag = body.split("#", 1)
        remarks = urllib.parse.unquote(frag).strip()
    if "?" in body:
        body, _query = body.split("?", 1)
    if "@" in body:
        userinfo, hostport = body.rsplit("@", 1)
        if ":" not in userinfo:
            userinfo = b64_decode_relaxed(userinfo)
    else:
        decoded = b64_decode_relaxed(body)
        if "@" not in decoded:
            raise RuntimeError("无法解析 SS 链接")
        userinfo, hostport = decoded.rsplit("@", 1)
    if ":" not in userinfo or ":" not in hostport:
        raise RuntimeError("SS 链接格式不完整")
    method, password = userinfo.split(":", 1)
    method = urllib.parse.unquote(method).strip()
    password = urllib.parse.unquote(password).strip()

    if hostport.startswith("["):
        hp = urllib.parse.urlsplit("ss://" + hostport)
        server, port = hp.hostname, int(hp.port or 8388)
    else:
        server, port_s = hostport.rsplit(":", 1)
        server, port = server.strip(), int(port_s)

    if not remarks:
        remarks = "%s:%d" % (server, port)
    ob = {
        "type": "shadowsocks",
        "server": server,
        "server_port": port,
        "method": method,
        "password": password,
        "connect_timeout": "5s",
    }
    nid = make_node_id("uri", "ss|%s|%d|%s" % (server, port, method))
    return {
        "id": nid,
        "source": "nodes.txt",
        "protocol": "shadowsocks",
        "remarks": remarks,
        "address": server,
        "port": port,
        "network": "tcp",
        "security": method,
        "outbound": ob,
    }


def parse_hysteria2_uri(uri):
    p = urllib.parse.urlsplit(uri)
    if p.scheme.lower() not in ("hysteria2", "hy2"):
        raise RuntimeError("非 hysteria2 链接")
    user = urllib.parse.unquote(p.username or "").strip()
    if p.password is not None:
        password = "%s:%s" % (user, urllib.parse.unquote(p.password))
    else:
        password = user
    server = (p.hostname or "").strip()
    port = int(p.port or 443)
    if not password or not server:
        raise RuntimeError("Hysteria2 链接缺少密码或服务器地址")
    q = {k.lower(): v[0] for k, v in urllib.parse.parse_qs(p.query, keep_blank_values=True).items() if v}
    remarks = urllib.parse.unquote(p.fragment or "").strip() or ("%s:%d" % (server, port))
    sni = (q.get("sni") or q.get("peer") or server).strip()
    tls = {"enabled": True, "server_name": sni}
    if (q.get("insecure") or q.get("allowinsecure") or "").strip().lower() in ("1", "true"):
        tls["insecure"] = True
    alpn_raw = (q.get("alpn") or "").strip()
    if alpn_raw:
        alpn_list = [a.strip() for a in alpn_raw.split(",") if a.strip()]
        if alpn_list:
            tls["alpn"] = alpn_list
    ob = {
        "type": "hysteria2",
        "server": server,
        "server_port": port,
        "password": password,
        "tls": tls,
    }
    obfs_type = (q.get("obfs") or "").strip().lower()
    obfs_pw = (q.get("obfs-password") or q.get("obfs_password") or "").strip()
    if obfs_type == "salamander" and obfs_pw:
        ob["obfs"] = {"type": "salamander", "password": obfs_pw}
    elif obfs_type and obfs_type != "none":
        raise RuntimeError("暂不支持的 Hysteria2 混淆类型: " + obfs_type)
    mport_raw = (q.get("mport") or q.get("ports") or "").strip()
    if mport_raw:
        sp = [x.strip().replace("-", ":") for x in mport_raw.split(",") if x.strip()]
        if sp:
            ob["server_ports"] = sp
    nid = make_node_id("uri", "hysteria2|%s|%d|%s" % (server, port, password))
    return {
        "id": nid,
        "source": "nodes.txt",
        "protocol": "hysteria2",
        "remarks": remarks,
        "address": server,
        "port": port,
        "network": "udp",
        "security": "tls",
        "outbound": ob,
    }


def parse_share_uri(uri):
    u = (uri or "").strip()
    low = u.lower()
    if low.startswith("vless://"):
        return parse_vless_uri(u)
    if low.startswith("trojan://"):
        return parse_trojan_uri(u)
    if low.startswith("vmess://"):
        return parse_vmess_uri(u)
    if low.startswith("ss://"):
        return parse_ss_uri(u)
    if low.startswith(("hysteria2://", "hy2://")):
        return parse_hysteria2_uri(u)
    raise RuntimeError("暂不支持的链接协议: " + u[:24])


def expand_nodes_text(raw_text):
    """Extract share URIs from plain lines or a Base64-encoded subscription block."""
    supported = ("vless://", "trojan://", "vmess://", "ss://", "hysteria2://", "hy2://")
    lines = []
    for ln in (raw_text or "").splitlines():
        s = ln.strip()
        if not s or s.startswith("#") or s.startswith("//"):
            continue
        lines.append(s)

    uris = []
    for s in lines:
        low = s.lower()
        if low.startswith(supported):
            uris.append(s)
        elif len(s) > 24 and "://" not in s and " " not in s:
            try:
                decoded = b64_decode_relaxed(s)
                for sub in decoded.splitlines():
                    sub = sub.strip()
                    if sub.lower().startswith(supported):
                        uris.append(sub)
            except Exception:
                pass
    return uris


def load_nodes_from_txt(root):
    txt_path = os.path.join(root, "config", "nodes.txt")
    if not os.path.exists(txt_path):
        return [], []
    try:
        with open(txt_path, "r", encoding="utf-8-sig") as f:
            raw = f.read()
    except Exception:
        return [], []

    parsed = []
    errors = []
    for idx, uri in enumerate(expand_nodes_text(raw), start=1):
        try:
            parsed.append(parse_share_uri(uri))
        except Exception as e:
            errors.append("第 %d 条链接解析失败: %s" % (idx, e))
    return parsed, errors


def _row_get(r, key, default=None):
    try:
        if hasattr(r, "keys") and key not in r.keys():
            return default
        val = r[key]
        return default if val is None else val
    except (KeyError, IndexError, TypeError):
        return default


def _v2rayn_row_to_node(r):
    ctype = int(_row_get(r, "ConfigType", 0) or 0)
    addr = (_row_get(r, "Address") or "").strip()
    port = int(r["Port"])
    rem = (_row_get(r, "Remarks") or "").strip() or ("%s:%d" % (addr, port))
    default_net = "udp" if ctype == 7 else "tcp"
    default_sec = "tls" if ctype == 7 else "none"
    net = (_row_get(r, "Network") or default_net).strip().lower() or default_net
    sec = (_row_get(r, "StreamSecurity") or default_sec).strip().lower() or default_sec
    pe = {}
    try:
        pe_raw = _row_get(r, "ProtoExtra") or "{}"
        pe = json.loads(pe_raw) if isinstance(pe_raw, str) else (pe_raw or {})
        if not isinstance(pe, dict):
            pe = {}
    except Exception:
        pe = {}

    if ctype == 5:  # VLESS
        ob = {
            "type": "vless",
            "server": addr,
            "server_port": port,
            "uuid": r["Password"],
            "connect_timeout": "5s",
        }
        flow = pe.get("Flow")
        if flow:
            ob["flow"] = flow
        if sec in ("reality", "tls"):
            tls = {
                "enabled": True,
                "server_name": r["Sni"] or addr,
                "utls": {"enabled": True, "fingerprint": r["Fingerprint"] or "chrome"},
            }
            if sec == "reality":
                tls["reality"] = {
                    "enabled": True,
                    "public_key": r["PublicKey"],
                    "short_id": r["ShortId"] or "",
                }
            elif (r["AllowInsecure"] or "").strip().lower() in ("1", "true"):
                tls["insecure"] = True
            ob["tls"] = tls
        tr = _build_transport(net, host=r["RequestHost"] or "", path=r["Path"] or "")
        if tr:
            ob["transport"] = tr
        proto = "vless"
    elif ctype == 6:  # Trojan
        ob = {
            "type": "trojan",
            "server": addr,
            "server_port": port,
            "password": r["Password"],
            "connect_timeout": "5s",
        }
        if sec != "none":
            tls = {"enabled": True, "server_name": r["Sni"] or addr}
            if r["Fingerprint"]:
                tls["utls"] = {"enabled": True, "fingerprint": r["Fingerprint"]}
            if (r["AllowInsecure"] or "").strip().lower() in ("1", "true"):
                tls["insecure"] = True
            ob["tls"] = tls
        tr = _build_transport(net, host=r["RequestHost"] or "", path=r["Path"] or "")
        if tr:
            ob["transport"] = tr
        proto = "trojan"
    elif ctype == 1:  # VMess
        ob = {
            "type": "vmess",
            "server": addr,
            "server_port": port,
            "uuid": r["Password"],
            "security": (r["Security"] or "auto").strip() or "auto",
            "alter_id": int(pe.get("AlterId") or 0),
            "connect_timeout": "5s",
        }
        if sec == "tls":
            ob["tls"] = {"enabled": True, "server_name": r["Sni"] or addr}
        tr = _build_transport(net, host=r["RequestHost"] or "", path=r["Path"] or "")
        if tr:
            ob["transport"] = tr
        proto = "vmess"
    elif ctype == 3:  # Shadowsocks
        ob = {
            "type": "shadowsocks",
            "server": addr,
            "server_port": port,
            "method": (r["Security"] or "aes-256-gcm").strip(),
            "password": r["Password"],
            "connect_timeout": "5s",
        }
        proto = "shadowsocks"
    elif ctype == 7:  # Hysteria2
        tls = {"enabled": True, "server_name": _row_get(r, "Sni") or addr}
        if str(_row_get(r, "AllowInsecure") or "").strip().lower() in ("1", "true"):
            tls["insecure"] = True
        alpn_raw = str(_row_get(r, "Alpn") or "").strip()
        if alpn_raw:
            alpn_list = [x.strip() for x in alpn_raw.split(",") if x.strip()]
            if alpn_list:
                tls["alpn"] = alpn_list
        ob = {
            "type": "hysteria2",
            "server": addr,
            "server_port": port,
            "password": r["Password"],
            "tls": tls,
        }
        salamander = str(pe.get("SalamanderPass") or "")
        if salamander:
            ob["obfs"] = {"type": "salamander", "password": salamander}
        ports_raw = str(pe.get("Ports") or _row_get(r, "Ports") or "").strip()
        if ports_raw:
            sp = [p.strip().replace("-", ":") for p in ports_raw.split(",") if p.strip()]
            if sp:
                ob["server_ports"] = sp
        proto = "hysteria2"
    else:
        raise RuntimeError("unsupported ConfigType")

    return {
        "id": str(r["IndexId"]),
        "source": "v2rayN",
        "protocol": proto,
        "remarks": rem,
        "address": addr,
        "port": port,
        "network": net,
        "security": sec,
        "outbound": ob,
    }


def load_nodes_from_v2rayn(routing):
    vdir = (routing.get("v2rayN_dir") or "").strip()
    if not vdir:
        return [], []
    db = os.path.join(vdir, "guiConfigs", "guiNDB.db")
    if not os.path.exists(db):
        return [], ["找不到 v2rayN 节点库: " + db]
    con = sqlite3.connect("file:" + db + "?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    rows = con.execute(
        "SELECT * FROM ProfileItem WHERE ConfigType IN (1, 3, 5, 6, 7) ORDER BY rowid"
    ).fetchall()
    con.close()

    parsed = []
    errors = []
    for r in rows:
        try:
            parsed.append(_v2rayn_row_to_node(r))
        except Exception as e:
            errors.append("v2rayN 节点跳过 (%s): %s" % (r["Remarks"] or r["Address"], e))
    return parsed, errors


def load_all_nodes(routing, root):
    txt_nodes, txt_errs = load_nodes_from_txt(root)
    v2_nodes, v2_errs = load_nodes_from_v2rayn(routing)
    combined = []
    seen = set()
    for n in txt_nodes + v2_nodes:
        if n["id"] in seen:
            continue
        seen.add(n["id"])
        combined.append(n)
    return combined, txt_errs + v2_errs


def _collect_rule_sets(rules_dir):
    rule_sets = []
    present = {}
    for tag, filename in RULE_SET_FILES:
        path = os.path.join(rules_dir, filename)
        if os.path.isfile(path):
            rule_sets.append({
                "type": "local",
                "tag": tag,
                "format": "binary",
                "path": path,
            })
            present[tag] = True
        else:
            present[tag] = False
    return rule_sets, present


def build_dns(mode="perapp", direct_procs=None, present_rule_sets=None):
    if mode not in modes.VALID_MODES:
        raise ValueError("Unsupported mode: " + str(mode))
    if mode != "tun":
        return {
            "servers": [{"type": "local", "tag": "dns-local"}],
            "final": "dns-local",
            "strategy": "ipv4_only",
        }

    present = present_rule_sets or {}
    procs = list(direct_procs or [])
    rules = []
    # Never answer AAAA (IPv6) queries: apps stay on IPv4 which TUN/proxy owns,
    # so Windows SMHNR or dual-stack IPv6 cannot bypass split DNS.
    rules.append({"query_type": ["AAAA"], "action": "reject"})
    if procs:
        rules.append({"process_name": procs, "server": "dns-cn"})
    rules.append({"domain_suffix": list(DIRECT_DOMAIN_SUFFIX), "server": "dns-cn"})
    proxy_rs = [t for t in ("geosite-google", "geosite-gfw") if present.get(t)]
    if proxy_rs:
        rules.append({"rule_set": proxy_rs, "server": "dns-proxy"})
    rules.append({"domain_suffix": list(PROXY_DOMAIN_SUFFIX), "server": "dns-proxy"})
    if present.get("geosite-cn"):
        rules.append({"rule_set": ["geosite-cn"], "server": "dns-cn"})

    return {
        "servers": [
            {"type": "udp", "tag": "dns-cn", "server": "223.5.5.5"},
            {"type": "https", "tag": "dns-proxy", "server": "1.1.1.1", "detour": "proxy"},
        ],
        "rules": rules,
        "final": "dns-proxy",
        "strategy": "ipv4_only",
    }


def _validate_lan_proxy(routing, local_port):
    """Validate optional LAN mixed proxy inbound (strict RFC1918 IPv4, non-conflicting port)."""
    if not isinstance(routing, dict) or not bool(routing.get("lan_proxy_enabled", False)):
        return None
    raw_ip = routing.get("lan_proxy_listen")
    if not isinstance(raw_ip, str) or not raw_ip.strip():
        raise ValueError("lan_proxy_listen 必须是明确的 RFC1918 私网 IPv4 地址")
    ip_str = raw_ip.strip()
    try:
        addr = ipaddress.IPv4Address(ip_str)
    except ValueError as exc:
        raise ValueError("lan_proxy_listen 非法 IPv4 地址: " + ip_str) from exc
    if not any(addr in net for net in RFC1918_NETS):
        raise ValueError("lan_proxy_listen 必须是 RFC1918 私网 IPv4 地址（禁止 0.0.0.0/回环/公网）: " + str(addr))

    raw_port = routing.get("lan_proxy_port")
    if raw_port is None or raw_port == "":
        lan_port = 18088
    else:
        if isinstance(raw_port, (bool, float)):
            raise ValueError("lan_proxy_port 必须是 1024~65535 的整数")
        try:
            if isinstance(raw_port, str) and not raw_port.strip().isdigit():
                raise ValueError("not int")
            lan_port = int(raw_port)
        except (TypeError, ValueError) as exc:
            raise ValueError("lan_proxy_port 必须是 1024~65535 的整数") from exc
    if lan_port < 1024 or lan_port > 65535:
        raise ValueError("lan_proxy_port 超出范围 (1024~65535): %d" % lan_port)
    reserved = {int(local_port), *RESERVED_LAN_PROXY_PORTS}
    if lan_port in reserved:
        raise ValueError("lan_proxy_port 与保留端口冲突: %d" % lan_port)
    return str(addr), lan_port


def build_inbounds(mode="perapp", port=18080, strict_route=True, allow_lan=False, lan_proxy=None):
    if mode not in modes.VALID_MODES:
        raise ValueError("Unsupported mode: " + str(mode))
    listen_addr = "0.0.0.0" if (mode != "tun" and allow_lan) else "127.0.0.1"
    mixed_in = {
        "type": "mixed",
        "tag": "mixed-in",
        "listen": listen_addr,
        "listen_port": int(port),
    }
    if mode != "tun":
        inbounds = [mixed_in]
        if lan_proxy is not None:
            if isinstance(lan_proxy, dict):
                resolved = _validate_lan_proxy(lan_proxy, port)
            else:
                resolved = _validate_lan_proxy(
                    {
                        "lan_proxy_enabled": True,
                        "lan_proxy_listen": lan_proxy[0],
                        "lan_proxy_port": lan_proxy[1],
                    },
                    port,
                )
            if resolved is not None:
                lan_ip, lan_port = resolved
                inbounds.append({
                    "type": "mixed",
                    "tag": "lan-mixed-in",
                    "listen": lan_ip,
                    "listen_port": lan_port,
                })
        return inbounds
    tun_in = {
        "type": "tun",
        "tag": "tun-in",
        "interface_name": "PerAppTun",
        "address": ["198.18.0.1/30", "fdfe:dcba:9876::1/126"],
        "mtu": 9000,
        "auto_route": True,
        "strict_route": bool(strict_route),
        "stack": "gvisor",
        "route_exclude_address": list(LAN_EXCLUDE_CIDRS),
    }
    return [tun_in, mixed_in]


def _build_route_with_present(root, mode="perapp", rules_dir=None, direct_procs=None, strict_route=True):
    if mode not in modes.VALID_MODES:
        raise ValueError("Unsupported mode: " + str(mode))

    if mode != "tun":
        target_rules_dir = rules_dir or os.path.join(root, "config", "rules")
        rule_sets, present = _collect_rule_sets(target_rules_dir)
        rules = [
            {"ip_is_private": True, "outbound": "direct"},
            {"domain_suffix": ["local", "lan", "localhost"], "outbound": "direct"},
            {"domain_suffix": list(DIRECT_DOMAIN_SUFFIX), "outbound": "direct"},
        ]
        proxy_rule_sets = [t for t in ("geosite-google", "geosite-gfw") if present.get(t)]
        if proxy_rule_sets:
            rules.append({"rule_set": proxy_rule_sets, "outbound": "proxy"})
        rules.append({"domain_suffix": list(PROXY_DOMAIN_SUFFIX), "outbound": "proxy"})
        cn_rule_sets = [t for t in ("geosite-cn", "geoip-cn") if present.get(t)]
        if cn_rule_sets:
            rules.append({"rule_set": cn_rule_sets, "outbound": "direct"})
        route = {
            "default_domain_resolver": {"server": "dns-local"},
            "rules": rules,
            "final": "proxy",
        }
        if rule_sets:
            route["rule_set"] = rule_sets
        return route, present

    target_rules_dir = rules_dir or os.path.join(DEFAULT_TUN_HOME, "rules")
    rule_sets, present = _collect_rule_sets(target_rules_dir)
    procs = list(direct_procs or [])
    rules = [
        {"action": "sniff"},
        {"protocol": "dns", "action": "hijack-dns"},
        # Port-53 hijack catches DNS queries that cannot be sniffed as dns yet
        # (IPv4 and IPv6 alike), preventing Windows SMHNR / hard-coded resolver leaks.
        {"port": [53], "action": "hijack-dns"},
        {"ip_is_private": True, "outbound": "direct"},
        # Global IPv6 is rejected after LAN/private direct exemptions: TUN still
        # owns the IPv6 route, but no unnamed IPv6 packet can bypass the proxy.
        # Browser/app connectivity falls back to IPv4 handled by split routing.
        {"ip_version": 6, "action": "reject"},
    ]
    if procs:
        rules.append({"process_name": procs, "outbound": "direct"})
    rules.extend([
        {"process_path_regex": list(ANTICHEAT_PATH_REGEX), "outbound": "direct"},
        {"domain_suffix": ["local", "lan", "localhost"], "outbound": "direct"},
        {"domain_suffix": list(DIRECT_DOMAIN_SUFFIX), "outbound": "direct"},
    ])
    proxy_rule_sets = [t for t in ("geosite-google", "geosite-gfw") if present.get(t)]
    if proxy_rule_sets:
        rules.append({"rule_set": proxy_rule_sets, "outbound": "proxy"})
    rules.append({"domain_suffix": list(PROXY_DOMAIN_SUFFIX), "outbound": "proxy"})
    cn_rule_sets = [t for t in ("geosite-cn", "geoip-cn") if present.get(t)]
    if cn_rule_sets:
        rules.append({"rule_set": cn_rule_sets, "outbound": "direct"})

    route = {
        "auto_detect_interface": True,
        "default_domain_resolver": {"server": "dns-cn"},
        "rules": rules,
        "final": "proxy",
    }
    if rule_sets:
        route["rule_set"] = rule_sets
    return route, present


def build_route(root, mode="perapp", rules_dir=None, direct_procs=None, strict_route=True):
    """Build smart-split route for perapp/game/pure or tun."""
    route, _ = _build_route_with_present(
        root,
        mode=mode,
        rules_dir=rules_dir,
        direct_procs=direct_procs,
        strict_route=strict_route,
    )
    return route


def build(routing, root, mode="perapp", tun_home=None, modes_cfg=None):
    if mode not in modes.VALID_MODES:
        raise ValueError("Unsupported mode: " + str(mode))

    nodes, errs = load_all_nodes(routing, root)
    if not nodes:
        hint = "；".join(errs[:2]) if errs else "请在控制面板「管理节点」粘贴分享链接（支持 vless / trojan / vmess / ss / hysteria2 / hy2）或填写 v2rayN 目录"
        raise RuntimeError("尚未配置任何可用节点：" + hint)

    node_id = routing.get("node_id") or ""
    chosen = next((n for n in nodes if n["id"] == node_id), nodes[0])

    selector_mode = bool(routing.get("selector_mode", True))
    auto_failover = bool(routing.get("auto_failover", False))

    node_outbounds = []
    node_map = []
    chosen_tag = None
    chosen_idx = 0
    # Assign stable tags from fixed node order so switching node_id never swaps tags
    # (prevents state/cache.db from pointing at a different node after reload).
    for idx, n in enumerate(nodes, start=1):
        tag = "node-%d" % idx
        is_chosen = (n["id"] == chosen["id"])
        if is_chosen:
            chosen_tag = tag
            chosen_idx = len(node_outbounds)
        ob = dict(n["outbound"])
        ob["tag"] = tag
        node_outbounds.append(ob)
        node_map.append({
            "tag": tag,
            "id": n["id"],
            "source": n["source"],
            "protocol": n["protocol"],
            "remarks": n["remarks"],
            "address": n["address"],
            "port": n["port"],
            "network": n["network"],
            "security": n["security"],
            "is_default": is_chosen,
        })

    all_tags = [o["tag"] for o in node_outbounds]
    if selector_mode and len(node_outbounds) >= 2:
        auto_group = {
            "type": "urltest",
            "tag": "auto-best",
            "outbounds": all_tags,
            "url": "https://www.google.com/generate_204",
            "interval": "1m",
            "tolerance": 400,
            "idle_timeout": "30m",
            "interrupt_exist_connections": True,
        }
        primary_tag = chosen_tag or all_tags[0]
        sel_members = []
        for candidate in ["auto-best", primary_tag] + all_tags:
            if candidate not in sel_members:
                sel_members.append(candidate)
        sel_group = {
            "type": "selector",
            "tag": "proxy",
            "outbounds": sel_members,
            "default": "auto-best",
            "interrupt_exist_connections": True,
        }
        proxy_outbounds = [sel_group, auto_group] + node_outbounds
    elif auto_failover and len(node_outbounds) >= 2:
        proxy_outbounds = [{
            "type": "urltest",
            "tag": "proxy",
            "outbounds": all_tags,
            "url": "https://www.google.com/generate_204",
            "interval": "1m",
            "tolerance": 400,
            "idle_timeout": "30m",
            "interrupt_exist_connections": True,
        }] + node_outbounds
    else:
        node_outbounds[chosen_idx]["tag"] = "proxy"
        node_map[chosen_idx]["tag"] = "proxy"
        proxy_outbounds = [node_outbounds[chosen_idx]]

    port = int(routing.get("local_port") or 18080)
    clash_port = int(routing.get("clash_port") or 9090)

    if mode == "tun":
        effective_modes = modes.normalize_modes(modes_cfg) if modes_cfg is not None else modes.load_modes(root)
        th = tun_home or DEFAULT_TUN_HOME
        strict_route = bool(effective_modes["tun"]["strict_route"])
        direct_procs = modes.get_tun_direct_processes(effective_modes)
        rules_dir = os.path.join(th, "rules")
        log_output = os.path.join(th, "logs", "core-tun.log")
        external_controller = "127.0.0.1:9090"
    else:
        strict_route = True
        direct_procs = None
        rules_dir = os.path.join(root, "config", "rules")
        log_output = os.path.join(root, "logs", "core.log")
        external_controller = "127.0.0.1:%d" % clash_port

    route, present = _build_route_with_present(
        root,
        mode=mode,
        rules_dir=rules_dir,
        direct_procs=direct_procs,
        strict_route=strict_route,
    )
    experimental = {
        "clash_api": {
            "external_controller": external_controller,
            "access_control_allow_origin": ["http://127.0.0.1", "http://localhost"],
        }
    }
    if mode != "tun":
        experimental["cache_file"] = {
            "enabled": True,
            "path": os.path.join(root, "state", "cache.db"),
        }
    cfg = {
        "experimental": experimental,
        "log": {
            "level": "warn",
            "timestamp": True,
            "output": log_output,
        },
        "dns": build_dns(mode=mode, direct_procs=direct_procs, present_rule_sets=present),
        "inbounds": build_inbounds(
            mode=mode,
            port=port,
            strict_route=strict_route,
            allow_lan=bool(routing.get("allow_lan", False)),
            lan_proxy=(routing if mode != "tun" else None),
        ),
        "outbounds": proxy_outbounds + [
            {"type": "direct", "tag": "direct"},
        ],
        "route": route,
    }
    return cfg, routing, nodes, chosen, node_map


def _resolve_singbox_exe(root, routing):
    candidates = [
        os.path.join(root, "app", "sing-box.exe"),
        os.path.join(os.environ.get("ProgramFiles") or r"C:\Program Files", "PerAppProxy", "sing-box.exe"),
    ]
    vdir = (routing.get("v2rayN_dir") or "").strip()
    if vdir:
        candidates.append(os.path.join(vdir, "bin", "sing_box", "sing-box.exe"))
    for c in candidates:
        if os.path.exists(c):
            return c
    return candidates[0]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=APP_ROOT_DEFAULT)
    ap.add_argument("--mode", choices=modes.VALID_MODES, default="perapp")
    ap.add_argument("--tun-home", default="")
    ap.add_argument("--out", default="")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--list-nodes", action="store_true")
    ap.add_argument("--no-map", action="store_true")
    args = ap.parse_args()
    root = os.path.abspath(args.root)
    routing = read_json(os.path.join(root, "config", "routing.json"), {})

    if args.list_nodes:
        nodes, errs = load_all_nodes(routing, root)
        public_nodes = [{
            "id": n["id"],
            "index": i + 1,
            "source": n["source"],
            "protocol": n["protocol"],
            "remarks": n["remarks"],
            "label": n["remarks"],
            "address": n["address"],
            "port": n["port"],
            "network": n["network"],
            "security": n["security"],
        } for i, n in enumerate(nodes)]
        print(json.dumps({
            "nodes": public_nodes,
            "selected": routing.get("node_id") or "",
            "errors": errs,
        }, ensure_ascii=True))
        return 0

    tun_home = args.tun_home or DEFAULT_TUN_HOME
    cfg, routing, nodes, chosen, node_map = build(routing, root, mode=args.mode, tun_home=tun_home)
    default_name = "sing-box.tun.json" if args.mode == "tun" else "sing-box.json"
    out = args.out or os.path.join(root, "config", default_name)
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
    if args.check:
        exe = _resolve_singbox_exe(root, routing)
        if not os.path.exists(exe):
            raise RuntimeError("找不到 sing-box.exe: " + exe)
        p = subprocess.run([exe, "check", "-c", out], capture_output=True, text=True, encoding="utf-8", errors="replace")
        if p.returncode != 0:
            sys.stderr.write(p.stdout + p.stderr)
            return p.returncode or 1
    if not args.no_map:
        state_dir = os.path.join(root, "state")
        os.makedirs(state_dir, exist_ok=True)
        map_path = os.path.join(state_dir, "nodes-map.json")
        with open(map_path, "w", encoding="utf-8", newline="\n") as mf:
            json.dump({"nodes": node_map}, mf, ensure_ascii=False, indent=2)
            mf.write("\n")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:
        sys.stderr.write("gen_config error: %s\n" % e)
        sys.exit(2)
