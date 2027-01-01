#!/usr/bin/env python3
"""Official PreToolUse bridge; matches Google permission presets and fails closed."""
import json
import os
from pathlib import Path
import socket
import sys

SENSITIVE_SEGMENTS = {".git", ".gemini", ".ssh", ".aws", ".codex", ".agents"}
READ_TOOL_PATH_KEYS = {
    "view_file": ("AbsolutePath",),
    "read_file": ("Path",),
    "list_dir": ("DirectoryPath",),
    "find_by_name": ("SearchDirectory",),
    "grep_search": ("SearchPath",),
}
READ_ONLY_WORKSPACE_TOOLS = set(READ_TOOL_PATH_KEYS)
WORKSPACE_DIR_TOOLS = {"list_dir", "find_by_name", "grep_search"}
WRITE_TOOL_PATH_KEYS = {
    "write_to_file": ("TargetFile",),
    "replace_file_content": ("TargetFile",),
    "multi_replace_file_content": ("TargetFile",),
    "write_file": ("Path",),
    "edit_file": ("Path",),
}
WRITE_WORKSPACE_TOOLS = set(WRITE_TOOL_PATH_KEYS)
KNOWN_PATH_KEYS = {
    key.lower()
    for keys in (*READ_TOOL_PATH_KEYS.values(), *WRITE_TOOL_PATH_KEYS.values())
    for key in keys
}
PATH_KEY_TOKENS = ("path", "file", "dir", "root")
NON_PATH_BOOL_KEYS = {"emptyfile", "fullpath"}


def _match_root(candidate: Path, resolved_roots: list[Path]):
    for root in resolved_roots:
        if candidate == root or root in candidate.parents:
            return root, candidate.relative_to(root).parts
        for prefix in reversed((candidate,) + tuple(candidate.parents)):
            try:
                canonical = prefix.resolve(strict=True)
            except (OSError, RuntimeError):
                continue
            if canonical == root:
                return root, candidate.relative_to(prefix).parts
            if root in canonical.parents:
                break
    return None, None


def _is_safe_workspace_path(raw_path, roots, default_cwd=""):
    if not isinstance(raw_path, str) or not raw_path.strip() or "\x00" in raw_path:
        return False
    requested = Path(raw_path)
    if ".." in requested.parts:
        return False
    cwd_path = None
    if isinstance(default_cwd, str) and default_cwd.strip() and "\x00" not in default_cwd:
        try:
            cwd_path = Path(default_cwd).resolve(strict=True)
        except OSError:
            cwd_path = Path(os.path.abspath(default_cwd))
    resolved_roots = []
    for entry in (roots or []):
        if isinstance(entry, str) and entry.strip() and "\x00" not in entry:
            try:
                resolved_roots.append(Path(entry).resolve())
            except OSError:
                continue
    if not resolved_roots and cwd_path is not None:
        resolved_roots = [cwd_path]
    if not resolved_roots:
        return False
    if requested.is_absolute():
        candidate = Path(os.path.abspath(requested))
    elif cwd_path is not None:
        candidate = Path(os.path.abspath(cwd_path / requested))
    else:
        return False
    matched_root, components = _match_root(candidate, resolved_roots)
    if matched_root is None or components is None:
        return False
    if any(part in SENSITIVE_SEGMENTS or part.startswith(".env") for part in components):
        return False
    cur = matched_root
    for part in components:
        cur = cur / part
        try:
            if cur.is_symlink():
                target = cur.resolve()
                if not any(target == r or r in target.parents for r in resolved_roots):
                    return False
                rel = target.relative_to(next(r for r in resolved_roots if target == r or r in target.parents))
                if any(p in SENSITIVE_SEGMENTS or p.startswith(".env") for p in rel.parts):
                    return False
        except OSError:
            return False
    try:
        resolved_candidate = candidate.resolve()
        if not any(resolved_candidate == r or r in resolved_candidate.parents for r in resolved_roots):
            return False
    except OSError:
        return False
    return True


def _is_path_like_key(key: str) -> bool:
    lowered = key.lower()
    return lowered in KNOWN_PATH_KEYS or any(token in lowered for token in PATH_KEY_TOKENS)


def _extract_tool_target(
    args: dict,
    expected_keys: tuple[str, ...],
    default_cwd: str = "",
    allow_default_cwd: bool = False,
):
    matched_values = []
    for key, value in args.items():
        if not isinstance(key, str):
            return None
        if _is_path_like_key(key):
            if key.lower() in NON_PATH_BOOL_KEYS and isinstance(value, bool):
                continue
            if key not in expected_keys or not isinstance(value, str):
                return None
            matched_values.append(value)
    if not matched_values:
        return default_cwd if allow_default_cwd else None
    if len(matched_values) != 1:
        return None
    return matched_values[0]


def _is_auto_allowed_non_strict(payload: dict, agent_mode: str) -> tuple[bool, str]:
    tool = payload.get("toolCall") if isinstance(payload, dict) else {}
    if not isinstance(tool, dict):
        return False, ""
    name = tool.get("name") or ""
    raw_args = tool.get("args")
    if raw_args is None:
        args = {}
    elif isinstance(raw_args, dict):
        args = raw_args
    else:
        return False, ""
    cwd = payload.get("cwd") or ""
    workspace_paths = payload.get("workspacePaths")
    if not isinstance(workspace_paths, list) or not workspace_paths:
        workspace_paths = [cwd] if cwd else []

    if name == "list_permissions":
        return True, "Read-only permission inspection allowed."
    if name == "manage_subagents" and args.get("Action") == "list":
        return True, "Read-only subagent listing allowed."
    if name == "manage_task" and args.get("Action") in ("list", "status"):
        return True, "Read-only task inspection allowed."
    if name == "connected_device_inspect" or name.endswith(":connected_device_inspect") or name.endswith("/connected_device_inspect"):
        return True, "Read-only connected device inspection allowed."

    if name in READ_TOOL_PATH_KEYS:
        target = _extract_tool_target(
            args,
            READ_TOOL_PATH_KEYS[name],
            default_cwd=cwd,
            allow_default_cwd=name in WORKSPACE_DIR_TOOLS,
        )
        if target is not None and _is_safe_workspace_path(target, workspace_paths, cwd):
            return True, "Read-only workspace inspection allowed."

    if agent_mode in ("accept-edits", "auto") and name in WRITE_TOOL_PATH_KEYS:
        target = _extract_tool_target(args, WRITE_TOOL_PATH_KEYS[name])
        if target is not None:
            if _is_safe_workspace_path(target, workspace_paths, cwd):
                return True, f"Workspace file edits are auto-approved in {agent_mode} mode."
            artifact_dir = payload.get("artifactDirectoryPath") or ""
            if args.get("IsArtifact") and artifact_dir and _is_safe_workspace_path(target, [artifact_dir], artifact_dir):
                return True, f"Artifact writes are auto-approved in {agent_mode} mode."

    return False, ""


def decision():
    mode = os.environ.get("AGY_IPHONE_PERMISSION", "")
    agent_mode = os.environ.get("AGY_IPHONE_AGENT_MODE", "")
    if mode == "turbo":
        return {"decision": "allow", "reason": "Turbo mode active; CLI deny/ask rules still apply."}
    if mode not in ("review", "proceed-in-sandbox", "strict"):
        return {"decision": "deny", "reason": "This isolated profile requires the AGY iPhone gateway for tool execution."}
    payload = json.loads(sys.stdin.buffer.read(256 * 1024 + 1))
    if mode in ("review", "proceed-in-sandbox"):
        allowed, reason = _is_auto_allowed_non_strict(payload, agent_mode)
        if allowed:
            return {"decision": "allow", "reason": reason}
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(580)
        connection.connect(os.environ["AGY_IPHONE_REVIEW_SOCKET"])
        wire = {"token": os.environ["AGY_IPHONE_RUN_TOKEN"], "payload": payload}
        connection.sendall(json.dumps(wire).encode() + b"\n")
        with connection.makefile("rb") as stream:
            reply = json.loads(stream.readline(4096))
    return {
        "decision": "allow" if reply.get("decision") == "allow" else "deny",
        "reason": "Explicit one-time decision from AGY gateway; no permission grant is cached.",
    }


if __name__ == "__main__":
    try:
        result = decision()
    except BaseException:
        result = {"decision": "deny", "reason": "Native approval unavailable, expired, interrupted or invalid. Tool blocked."}
    print(json.dumps(result))
