#!/usr/bin/env python3
"""
Intersect Desktop VM Agent CLI & MCP Server.

CLI usage:
  python3 scripts/vm-agent.py list
  python3 scripts/vm-agent.py info <vm_name>
  python3 scripts/vm-agent.py screenshot <vm_name> [output.png]
  python3 scripts/vm-agent.py control <vm_name> "<cmd1>" ["<cmd2>" ...]
  python3 scripts/vm-agent.py logs <vm_name> [lines]

MCP server usage (for Claude Desktop / Claude Code):
  python3 scripts/vm-agent.py --mcp
"""

import base64
import glob
import json
import os
import socket
import sys
import tempfile


def vm_store_roots():
    roots = [os.path.expanduser("~/Library/Application Support/Intersect/VMs")]
    env_root = os.environ.get("INTERSECT_VM_ROOT")
    if env_root:
        roots.insert(0, env_root)
    return roots


def discover_vms():
    vms = []
    for root in vm_store_roots():
        if not os.path.isdir(root):
            continue
        for bundle in sorted(glob.glob(os.path.join(root, "*.intersectvm"))):
            name = os.path.basename(bundle).removesuffix(".intersectvm")
            def_path = os.path.join(bundle, "vm.json")
            if os.path.isfile(def_path):
                try:
                    with open(def_path, "r", encoding="utf-8") as f:
                        name = json.load(f).get("name", name)
                except Exception:
                    pass
            ptr = os.path.join(bundle, "secant", "agent-socket")
            sock_path = None
            running = False
            if os.path.isfile(ptr):
                try:
                    with open(ptr, "r", encoding="utf-8") as f:
                        cand = f.read().strip()
                    if cand and os.path.exists(cand):
                        sock_path = cand
                        running = True
                except Exception:
                    pass
            vms.append({
                "name": name,
                "bundle": bundle,
                "running": running,
                "socketPath": sock_path,
            })
    return vms


def resolve_socket(vm_name):
    vms = discover_vms()
    for vm in vms:
        if vm["name"] == vm_name or os.path.basename(vm["bundle"]) == vm_name:
            if vm["socketPath"]:
                return vm["socketPath"]
            raise RuntimeError(f"VM '{vm_name}' is not running (no active agent socket)")
    if not vm_name:
        running = [v for v in vms if v["running"]]
        if len(running) == 1:
            return running[0]["socketPath"]
    raise RuntimeError(f"VM '{vm_name}' not found")


def send_request(sock_path, payload):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(30.0)
        s.connect(sock_path)
        s.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        chunks = []
        while True:
            data = s.recv(65536)
            if not data:
                break
            chunks.append(data)
            if b"\n" in data:
                break
    raw = b"".join(chunks).split(b"\n", 1)[0]
    return json.loads(raw.decode("utf-8"))


# MARK: - MCP (Model Context Protocol) stdio JSON-RPC 2.0 server

MCP_TOOLS = [
    {
        "name": "list_vms",
        "description": "List Intersect Desktop VMs and show which ones are currently running with automation enabled.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "vm_screenshot",
        "description": "Capture the current screen of a running Intersect Desktop VM and return it as a PNG image.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "vm_name": {"type": "string", "description": "Name of the running VM (e.g. 'Windows 11X')."}
            },
            "required": ["vm_name"],
        },
    },
    {
        "name": "vm_control",
        "description": (
            "Send keyboard, mouse, wait, resize, or power commands to a running Intersect Desktop VM. "
            "Supported commands: 'key <combo>' (e.g. 'key win+r', 'key ctrl+shift+esc', 'key enter'), "
            "'type <ascii text>', 'move <x> <y>', 'click [left|right] [<x> <y>]', "
            "'dblclick [<x> <y>]', 'hold <ms>', 'resize <w> <h>', 'power'."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "vm_name": {"type": "string", "description": "Name of the running VM."},
                "commands": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Ordered list of control commands to execute.",
                },
            },
            "required": ["vm_name", "commands"],
        },
    },
    {
        "name": "vm_logs",
        "description": "Read the most recent lines from a running VM's secant.log.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "vm_name": {"type": "string", "description": "Name of the running VM."},
                "lines": {"type": "integer", "description": "Number of tail lines to read (default 80)."},
            },
            "required": ["vm_name"],
        },
    },
]


def handle_mcp_tool(name, args):
    if name == "list_vms":
        return {"content": [{"type": "text", "text": json.dumps(discover_vms(), indent=2)}]}

    vm_name = args.get("vm_name", "")
    sock = resolve_socket(vm_name)

    if name == "vm_screenshot":
        with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tmp:
            out_path = tmp.name
        try:
            resp = send_request(sock, {"action": "screenshot", "path": out_path})
            if not resp.get("ok"):
                return {"isError": True, "content": [{"type": "text", "text": resp.get("error", "screenshot failed")}]}
            with open(out_path, "rb") as f:
                b64 = base64.b64encode(f.read()).decode("ascii")
            return {
                "content": [
                    {"type": "text", "text": f"Captured {resp.get('width')}x{resp.get('height')} screenshot."},
                    {"type": "image", "data": b64, "mimeType": "image/png"},
                ]
            }
        finally:
            if os.path.exists(out_path):
                os.unlink(out_path)

    if name == "vm_control":
        resp = send_request(sock, {"action": "control", "commands": args.get("commands", [])})
        return {
            "isError": not resp.get("ok", False),
            "content": [{"type": "text", "text": json.dumps(resp, indent=2)}],
        }

    if name == "vm_logs":
        resp = send_request(sock, {"action": "logs", "lines": int(args.get("lines", 80))})
        return {
            "isError": not resp.get("ok", False),
            "content": [{"type": "text", "text": resp.get("logs", json.dumps(resp))}],
        }

    return {"isError": True, "content": [{"type": "text", "text": f"Unknown tool: {name}"}]}


def run_mcp_server():
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception:
            continue
        req_id = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") or {}

        if method == "initialize":
            result = {
                "protocolVersion": "2024-11-05",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "intersect-desktop-agent", "version": "1.0.0"},
            }
        elif method == "notifications/initialized":
            continue
        elif method == "tools/list":
            result = {"tools": MCP_TOOLS}
        elif method == "tools/call":
            try:
                result = handle_mcp_tool(params.get("name", ""), params.get("arguments") or {})
            except Exception as exc:
                result = {"isError": True, "content": [{"type": "text", "text": str(exc)}]}
        else:
            if req_id is None:
                continue
            sys.stdout.write(json.dumps({
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Method not found: {method}"},
            }) + "\n")
            sys.stdout.flush()
            continue

        if req_id is not None:
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "result": result}) + "\n")
            sys.stdout.flush()


def main():
    args = sys.argv[1:]
    if args == ["--mcp"]:
        run_mcp_server()
        return
    if not args or args[0] == "list":
        print(json.dumps(discover_vms(), indent=2))
        return

    cmd = args[0]
    if cmd == "info" and len(args) >= 2:
        print(json.dumps(send_request(resolve_socket(args[1]), {"action": "info"}), indent=2))
    elif cmd == "screenshot" and len(args) >= 2:
        out = args[2] if len(args) >= 3 else "/tmp/intersect-screen.png"
        print(json.dumps(send_request(resolve_socket(args[1]), {"action": "screenshot", "path": out}), indent=2))
    elif cmd == "control" and len(args) >= 3:
        print(json.dumps(send_request(resolve_socket(args[1]), {"action": "control", "commands": args[2:]}), indent=2))
    elif cmd == "logs" and len(args) >= 2:
        lines = int(args[2]) if len(args) >= 3 else 80
        resp = send_request(resolve_socket(args[1]), {"action": "logs", "lines": lines})
        print(resp.get("logs", json.dumps(resp, indent=2)))
    else:
        print(__doc__)
        sys.exit(1)


if __name__ == "__main__":
    main()
