# -*- coding: utf-8 -*-
"""Create/repair default routing.json and blank nodes.txt for PerAppProxy."""
import json
import os
import sys

APP_DIR = os.path.dirname(os.path.abspath(__file__))
if APP_DIR not in sys.path:
    sys.path.insert(0, APP_DIR)

import gen_config  # noqa: E402

root = os.path.dirname(APP_DIR)
config_dir = os.path.join(root, "config")
state_path = os.path.join(config_dir, "routing.json")
nodes_txt_path = os.path.join(config_dir, "nodes.txt")

os.makedirs(config_dir, exist_ok=True)

if not os.path.exists(nodes_txt_path):
    with open(nodes_txt_path, "w", encoding="utf-8", newline="\n") as nf:
        nf.write(
            "# 在下方粘贴你自己的代理节点分享链接（一行一条，支持 vless://  trojan://  vmess://  ss://  hysteria2://  hy2://）\n"
            "# 也支持直接粘贴 Base64 编码的节点订阅内容；以 # 开头的行为注释，会被自动忽略。\n"
            "# 你也可以直接打开桌面「PerAppProxy 控制台」→ 点击「管理节点」在网页界面里粘贴保存。\n\n"
        )

state = {
    "enabled": True,
    "node_id": "",
    "auto_failover": False,
    "selector_mode": True,
    "v2rayN_dir": "",
    "local_port": 18080,
    "clash_port": 9090,
    "allow_lan": False,
}

if os.path.exists(state_path):
    try:
        with open(state_path, encoding="utf-8-sig") as sf:
            old = json.load(sf)
        if isinstance(old, dict):
            state["enabled"] = bool(old.get("enabled", True))
            if old.get("node_id"):
                state["node_id"] = str(old["node_id"])
            if "auto_failover" in old:
                state["auto_failover"] = bool(old["auto_failover"])
            if "selector_mode" in old:
                state["selector_mode"] = bool(old["selector_mode"])
            if old.get("v2rayN_dir"):
                state["v2rayN_dir"] = str(old["v2rayN_dir"])
            if old.get("local_port"):
                state["local_port"] = int(old["local_port"])
            if old.get("clash_port"):
                state["clash_port"] = int(old["clash_port"])
            if "allow_lan" in old:
                state["allow_lan"] = bool(old["allow_lan"])
    except Exception:
        pass

nodes, _ = gen_config.load_all_nodes(state, root)
if nodes and not any(n["id"] == state["node_id"] for n in nodes):
    state["node_id"] = nodes[0]["id"]

with open(state_path, "w", encoding="utf-8", newline="\n") as out:
    json.dump(state, out, ensure_ascii=False, indent=2)
    out.write("\n")

print(
    "routing.json ready, nodes=%d, port=%s, selector_mode=%s"
    % (len(nodes), state["local_port"], state["selector_mode"])
)
