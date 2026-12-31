"""Dedicated CLI home: account credentials and hook settings never touch shared AGY."""
import json
import os
from pathlib import Path
import shlex
import sys
import tempfile
import threading
import uuid
import subprocess

_MCP_CONFIG_LOCK = threading.Lock()


def check_runtime(binary):
    result = subprocess.run([binary, "--help"], capture_output=True, text=True, timeout=15)
    if result.returncode or "--settings" not in result.stdout + result.stderr:
        raise ValueError("This release requires AGY CLI 1.4.10+ with session-only --settings. Update the gateway runtime first.")


def _read_json_dict(path: Path) -> dict:
    if not path.exists():
        return {}
    raw = path.read_text(encoding="utf-8", errors="replace").strip()
    if not raw:
        return {}
    data = json.loads(raw)
    return data if isinstance(data, dict) else {}


def prepare(home, roots=None):
    home = Path(home).resolve()
    if home == Path.home().resolve():
        raise ValueError("Use a dedicated --profile-home, not your normal login home")
    config = home / ".gemini/config"
    cli_dir = home / ".gemini/antigravity-cli"
    config.mkdir(parents=True, exist_ok=True, mode=0o700)
    cli_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    home.chmod(0o700)
    identity = home / "profile.json"
    if not identity.exists():
        identity.write_text(json.dumps({"id": str(uuid.uuid4()), "name": home.parent.name}))
        identity.chmod(0o600)
    hooks_file = config / "hooks.json"
    hooks = _read_json_dict(hooks_file)
    hook = Path(__file__).with_name("review_hook.py").resolve()
    hooks["agy-iphone-native-review"] = {"PreToolUse": [{"matcher": "*", "hooks": [{
        "type": "command", "command": shlex.quote(sys.executable) + " " + shlex.quote(str(hook)), "timeout": 600}]}]}
    steering = Path(__file__).with_name("steering_hook.py").resolve()
    command = shlex.quote(sys.executable) + " " + shlex.quote(str(steering))
    hooks["agy-iphone-guidance"] = {
        "PreInvocation": [{"type": "command", "command": command, "timeout": 15}],
        "PostInvocation": [{"type": "command", "command": command + " --after", "timeout": 15}]}
    hooks_file.write_text(json.dumps(hooks, indent=2) + "\n")
    hooks_file.chmod(0o600)

    mcp_file = config / "mcp_config.json"
    mcp_cfg = _read_json_dict(mcp_file)
    servers = mcp_cfg.get("mcpServers")
    if not isinstance(servers, dict):
        servers = {}
    mcp_server = Path(__file__).with_name("device_mcp.py").resolve()
    servers["agy-connected-devices"] = {
        "command": sys.executable,
        "args": [str(mcp_server)],
    }
    mcp_cfg["mcpServers"] = servers
    mcp_file.write_text(json.dumps(mcp_cfg, indent=2) + "\n")
    mcp_file.chmod(0o600)

    settings_file = cli_dir / "settings.json"
    settings = _read_json_dict(settings_file)
    settings["$schema"] = "https://antigravity.google/schemas/v1/settings.json"
    trusted = settings.get("trustedWorkspaces")
    if not isinstance(trusted, list):
        trusted = []
    for root in (roots or []):
        resolved_root = str(Path(root).resolve())
        if resolved_root not in trusted:
            trusted.append(resolved_root)
    settings["trustedWorkspaces"] = trusted
    settings_file.write_text(json.dumps(settings, indent=2) + "\n")
    settings_file.chmod(0o600)
    return json.loads(identity.read_text())["id"]


def set_device_mcp_context(home, context_file, expected=None):
    if home is None:
        return
    config = Path(home).resolve() / ".gemini/config"
    config.mkdir(parents=True, exist_ok=True, mode=0o700)
    mcp_file = config / "mcp_config.json"
    mcp_server = Path(__file__).with_name("device_mcp.py").resolve()
    with _MCP_CONFIG_LOCK:
        mcp_cfg = _read_json_dict(mcp_file)
        servers = mcp_cfg.get("mcpServers")
        if not isinstance(servers, dict):
            servers = {}
        entry = servers.get("agy-connected-devices")
        if not isinstance(entry, dict):
            entry = {"command": sys.executable, "args": [str(mcp_server)]}
        else:
            entry = dict(entry)
            entry.setdefault("command", sys.executable)
            entry.setdefault("args", [str(mcp_server)])
        env = dict(entry.get("env")) if isinstance(entry.get("env"), dict) else {}
        if context_file is not None:
            env["AGY_DEVICE_CONTEXT"] = str(context_file)
            entry["env"] = env
        else:
            current = env.get("AGY_DEVICE_CONTEXT")
            if expected is None or current == str(expected):
                env.pop("AGY_DEVICE_CONTEXT", None)
                if env:
                    entry["env"] = env
                else:
                    entry.pop("env", None)
        servers["agy-connected-devices"] = entry
        mcp_cfg["mcpServers"] = servers
        tmp_path = None
        try:
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="utf-8", dir=config, prefix=".mcp_config.", suffix=".tmp", delete=False
            ) as tmp:
                tmp_path = tmp.name
                tmp.write(json.dumps(mcp_cfg, indent=2) + "\n")
            os.chmod(tmp_path, 0o600)
            os.replace(tmp_path, mcp_file)
        except BaseException:
            if tmp_path is not None:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
            raise


def environment(home):
    result = os.environ.copy()
    result.pop("AGY_DEVICE_CONTEXT", None)
    if home is not None:
        resolved = Path(home).resolve()
        result["HOME"] = str(resolved)
        result["XDG_CONFIG_HOME"] = str(resolved / ".config")
        result["XDG_CACHE_HOME"] = str(resolved / ".cache")
        result["XDG_DATA_HOME"] = str(resolved / ".local/share")
        result["XDG_STATE_HOME"] = str(resolved / ".local/state")
        result["SSH_CONNECTION"] = result.get("SSH_CONNECTION") or "127.0.0.1 0 127.0.0.1 0"
    return result
