#!/usr/bin/env python3
"""Official MCP stdio server exposing AGY connected-device inspect and build tools."""
import json
import os
from pathlib import Path
import socket
import sys

SUPPORTED_PROTOCOLS = {"2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"}
DEFAULT_PROTOCOL = "2025-03-26"


def _load_context():
    path = os.environ.get("AGY_DEVICE_CONTEXT", "").strip()
    if not path:
        return None
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def _call_broker(ctx: dict, operation: str, arguments: dict) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(1230 if operation == "build" else 15)
        sock.connect(ctx["socket"])
        payload = {"token": ctx["token"], "operation": operation, "arguments": arguments}
        sock.sendall(json.dumps(payload, ensure_ascii=False).encode("utf-8") + b"\n")
        with sock.makefile("rb") as stream:
            line = stream.readline(256 * 1024 + 1)
        if not line:
            return {"error": "Empty response from connected-device broker"}
        return json.loads(line.decode("utf-8", errors="replace"))


def _has_online_devices() -> bool:
    ctx = _load_context()
    if not ctx:
        return False
    try:
        res = _call_broker(ctx, "inspect", {"devicesOnly": True})
        return bool(isinstance(res, dict) and res.get("devices"))
    except Exception:
        return False


def _tool_definitions(always_load: bool) -> list[dict]:
    meta = {"antigravity/alwaysLoad": True} if always_load else None
    tools = [
        {
            "name": "connected_device_inspect",
            "description": (
                "Inspect connected macOS or Windows build devices, available native toolchains, "
                "and workspace project hints for this session."
            ),
            "inputSchema": {
                "type": "object",
                "properties": {},
                "additionalProperties": False,
            },
        },
        {
            "name": "connected_device_build",
            "description": (
                "Dispatch a native macOS or Windows build/test command to a connected device "
                "and optionally collect final output packages."
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "command": {
                        "type": "string",
                        "description": "The inline build or test command to run on the connected device.",
                    },
                    "subdirectory": {
                        "type": "string",
                        "description": "Project directory relative to session workspace (default '.').",
                        "default": ".",
                    },
                    "artifacts": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": "Optional final user-requested package paths relative to subdirectory.",
                    },
                },
                "required": ["command"],
                "additionalProperties": False,
            },
        },
    ]
    if meta is not None:
        for item in tools:
            item["_meta"] = dict(meta)
    return tools


def handle_message(msg: dict):
    method = msg.get("method")
    if "id" not in msg:
        return None
    req_id = msg["id"]
    params = msg.get("params") if isinstance(msg.get("params"), dict) else {}

    if method == "initialize":
        client_version = params.get("protocolVersion")
        version = client_version if client_version in SUPPORTED_PROTOCOLS else DEFAULT_PROTOCOL
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": version,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "agy-connected-devices", "version": "1.0.0"},
            },
        }
    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}
    if method == "tools/list":
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"tools": _tool_definitions(_has_online_devices())},
        }
    if method == "tools/call":
        tool_name = params.get("name", "")
        arguments = params.get("arguments") if isinstance(params.get("arguments"), dict) else {}
        if tool_name not in ("connected_device_inspect", "connected_device_build"):
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Unknown tool: {tool_name}"},
            }
        ctx = _load_context()
        if not ctx:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": json.dumps({"error": "No active connected-device context for this session"})}],
                    "isError": True,
                },
            }
        try:
            if tool_name == "connected_device_inspect":
                res = _call_broker(ctx, "inspect", {})
            else:
                res = _call_broker(
                    ctx,
                    "build",
                    {
                        "command": arguments.get("command", ""),
                        "subdirectory": arguments.get("subdirectory", "."),
                        "artifacts": arguments.get("artifacts", []),
                    },
                )
        except Exception as exc:
            res = {"error": f"Connected-device broker call failed: {exc}"}
        is_error = bool(res.get("error") or res.get("state") in ("failed", "cancelled"))
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "content": [{"type": "text", "text": json.dumps(res, ensure_ascii=False)}],
                "isError": is_error,
            },
        }
    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def main():
    while True:
        line = sys.stdin.readline()
        if not line:
            break
        raw = line.strip()
        if not raw:
            continue
        try:
            msg = json.loads(raw)
        except ValueError as exc:
            resp = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": f"Parse error: {exc}"}}
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()
            continue
        if not isinstance(msg, dict):
            continue
        resp = handle_message(msg)
        if resp is not None:
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
