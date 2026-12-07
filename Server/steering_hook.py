#!/usr/bin/env python3
"""Official Pre/PostInvocation hook; injects system context and userMessage guidance."""
import json
import os
import socket
import sys


def invoke():
    # Consume the hook input so a parent writer cannot block on a full pipe.
    raw = sys.stdin.buffer.read(256 * 1024 + 1)
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        payload = {}
    if not isinstance(payload, dict):
        payload = {}
    event_name = payload.get("hookEventName") or ("PostInvocation" if "--after" in sys.argv else "PreInvocation")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(10)
        connection.connect(os.environ["AGY_IPHONE_REVIEW_SOCKET"])
        connection.sendall(
            json.dumps({"operation": "steering", "token": os.environ["AGY_IPHONE_RUN_TOKEN"], "event": event_name}).encode()
            + b"\n"
        )
        with connection.makefile("rb") as stream:
            reply = json.loads(stream.readline(2 * 1024 * 1024))
    steps = reply.get("injectSteps", [])
    result = {"injectSteps": steps} if steps else {}
    if (event_name == "PostInvocation" or "--after" in sys.argv) and any(
        isinstance(step, dict) and "userMessage" in step for step in steps
    ):
        result["terminationBehavior"] = "force_continue"
    return result


if __name__ == "__main__":
    try:
        output = invoke()
    except Exception:
        output = {}
    print(json.dumps(output, ensure_ascii=False))
