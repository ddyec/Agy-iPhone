import http.client
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
import uuid
from pathlib import Path

import catalog
import profiles
from approvals import ApprovalBridge
from gateway import Gateway, Server, Failure
from test_gateway import FAKE


CAPTURE_CLI = """#!/usr/bin/env python3
import json, pathlib, sys
if "models" in sys.argv:
    print("gemini-4-argon-medium\\tGemini 4 Argon (Medium)")
    sys.exit(0)
if "/usage" in sys.argv:
    print(json.dumps({"status": "SUCCESS", "command": {"data": {"groups": []}}}))
    sys.exit(0)
pathlib.Path(sys.argv[0]).with_name("captured_argv.json").write_text(json.dumps(sys.argv[1:]))
raw_stdin = sys.stdin.readline()
pathlib.Path(sys.argv[0]).with_name("captured_prompt.json").write_text(raw_stdin)
cid = "22222222-3333-4444-5555-666666666666"
print(json.dumps({"event": "init", "conversation_id": cid}), flush=True)
print(json.dumps({"event": "result", "result": {"status": "SUCCESS", "response": "ok", "conversation_id": cid}}), flush=True)
"""


class AlignmentTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.project_a = self.root / "project-a"
        self.project_b = self.root / "project-b"
        self.project_a.mkdir()
        self.project_b.mkdir()
        self.profile_home = self.root / "profile-home"
        self.binary = self.root / "agy"
        self.binary.write_text(CAPTURE_CLI)
        self.binary.chmod(0o700)
        self.g = Gateway(self.root / "data", "k" * 48, str(self.binary), [self.root], profile_home=self.profile_home)

    def tearDown(self):
        for sid in list(self.g.active):
            self.g.stop(sid)
        deadline = time.monotonic() + 3
        while self.g.active and time.monotonic() < deadline:
            time.sleep(0.02)
        if self.g.hybrid:
            self.g.hybrid.close()
        if self.g.review:
            self.g.review.close()
        if self.g.review_directory:
            self.g.review_directory.cleanup()
        self.g.db.close()
        self.tmp.cleanup()

    def wait_idle(self, sid):
        deadline = time.monotonic() + 4
        while self.g.get(sid)["running"] and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertFalse(self.g.get(sid)["running"])
        return self.g.get(sid)

    def test_auto_mode_agent_sandbox_and_additional_dirs_passed_to_cli(self):
        s = self.g.create({
            "cwd": str(self.project_a),
            "mode": "auto",
            "approvalMode": "turbo",
            "additionalDirs": [str(self.project_a), str(self.project_b), str(self.project_b)],
            "sandbox": True,
            "agent": "code-reviewer",
        })
        self.assertEqual(s["mode"], "auto")
        self.assertEqual(s["additionalDirs"], [str(self.project_b)])
        self.assertTrue(s["sandbox"])
        self.assertEqual(s["agent"], "code-reviewer")

        (self.project_b / "extra.txt").write_bytes(b"extra-context")
        stream, name, _ = self.g.open_file(s["id"], str(self.project_b / "extra.txt"))
        with stream:
            self.assertEqual(name, "extra.txt")
            self.assertEqual(stream.read(), b"extra-context")

        self.g.submit(s["id"], {"text": "run aligned flags", "requestID": str(uuid.uuid4())})
        self.wait_idle(s["id"])

        argv = json.loads(self.binary.with_name("captured_argv.json").read_text())
        self.assertEqual(argv[argv.index("--mode") + 1], "auto")
        self.assertEqual(argv[argv.index("--agent") + 1], "code-reviewer")
        self.assertIn("--sandbox", argv)
        add_indices = [i for i, v in enumerate(argv) if v == "--add-dir"]
        self.assertEqual([argv[i + 1] for i in add_indices], [str(self.project_b)])
        settings_val = json.loads(argv[argv.index("--settings") + 1])
        self.assertTrue(settings_val["enableTerminalSandbox"])

        # Turning sandbox off omits --sandbox and sets enableTerminalSandbox=False.
        self.g.configure(s["id"], {"sandbox": False, "agent": ""})
        self.g.submit(s["id"], {"text": "second turn", "requestID": str(uuid.uuid4())})
        self.wait_idle(s["id"])
        argv2 = json.loads(self.binary.with_name("captured_argv.json").read_text())
        self.assertNotIn("--sandbox", argv2)
        self.assertNotIn("--agent", argv2)
        settings2 = json.loads(argv2[argv2.index("--settings") + 1])
        self.assertFalse(settings2["enableTerminalSandbox"])

    def test_validation_guards_and_empty_vs_started_cwd_configure(self):
        (self.root / "link-etc").symlink_to("/etc")
        for bad in [
            {"mode": "unsafe-mode"},
            {"agent": "--inject-flag"},
            {"agent": "bad space"},
            {"sandbox": "yes"},
            {"additionalDirs": ["/etc"]},
            {"additionalDirs": [str(self.root / "link-etc")]},
            {"additionalDirs": [str(self.project_b)] * 9},
        ]:
            with self.subTest(bad=bad), self.assertRaises(Failure):
                self.g.create({"cwd": str(self.project_a), **bad})

        empty = self.g.create({"cwd": str(self.project_a)})
        moved = self.g.configure(empty["id"], {"cwd": str(self.project_b), "additionalDirs": [str(self.project_a), str(self.project_b)]})
        self.assertEqual(moved["cwd"], str(self.project_b))
        self.assertEqual(moved["additionalDirs"], [str(self.project_a)])

        self.g.submit(empty["id"], {"text": "start", "requestID": str(uuid.uuid4())})
        self.wait_idle(empty["id"])
        with self.assertRaises(Failure) as err:
            self.g.configure(empty["id"], {"cwd": str(self.project_a)})
        self.assertEqual(err.exception.status, 409)

    def test_cli_conversation_discovery_and_resume(self):
        cid_main = str(uuid.uuid4())
        cid_sub = str(uuid.uuid4())
        cid_meta = str(uuid.uuid4())
        cli_dir = self.profile_home / ".gemini/antigravity-cli"
        cli_dir.mkdir(parents=True, exist_ok=True)
        db_path = cli_dir / "conversation_summaries.db"
        with sqlite3.connect(db_path) as cdb:
            cdb.execute(
                "CREATE TABLE conversation_summaries ("
                "conversation_id TEXT PRIMARY KEY, title TEXT, preview TEXT, step_count INTEGER, "
                "last_modified_time DATETIME, workspace_uris TEXT, status TEXT, source TEXT, "
                "project_id TEXT, agent_name TEXT, parent_conversation_id TEXT, nesting_depth INTEGER, killed NUMERIC)"
            )
            cdb.execute(
                "INSERT INTO conversation_summaries VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (cid_main, "Main CLI Session", "Reviewed files", 4, "2026-11-15 09:00:00+00:00",
                 json.dumps([f"file://{self.project_a}"]), "IDLE", "cli", "", "", "", 0, 0),
            )
            cdb.execute(
                "INSERT INTO conversation_summaries VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (cid_sub, "Hidden Subagent", "internal", 2, "2026-11-15 09:05:00+00:00",
                 json.dumps([f"file://{self.project_a}"]), "IDLE", "cli", "", "", cid_main, 1, 0),
            )
        meta_file = cli_dir / "cache/conversation_metadata.json"
        meta_file.parent.mkdir(parents=True, exist_ok=True)
        meta_file.write_text(json.dumps({
            "conversations": {
                cid_meta: {
                    "is_internal": False,
                    "last_modified_time": "2026-11-15T08:30:00Z",
                    "summary": {
                        "ID": cid_meta,
                        "Title": "Metadata Only Chat",
                        "Preview": "Older summary",
                        "NumSteps": 2,
                        "WorkspaceURIs": [f"file://{self.project_b}"],
                        "AgentName": "planner",
                        "Internal": False,
                    },
                }
            }
        }))

        logs_dir = cli_dir / "brain" / cid_main / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        (logs_dir / "transcript.jsonl").write_text("\n".join([
            json.dumps({"step_index": 0, "type": "USER_INPUT", "content": "Inspect build\n\n[Connected build execution capability]\nignore helper text"}),
            json.dumps({"step_index": 1, "type": "PLANNER_RESPONSE", "thinking": "Check manifest first", "content": ""}),
            json.dumps({"step_index": 2, "type": "PLANNER_RESPONSE", "thinking": "", "content": "Build looks healthy."}),
        ]) + "\n")

        listed = self.g.list_cli_conversations()
        self.assertEqual([c["conversationID"] for c in listed], [cid_main, cid_meta])
        self.assertEqual(listed[1]["agent"], "planner")
        filtered = self.g.list_cli_conversations(query_text="Metadata")
        self.assertEqual([c["conversationID"] for c in filtered], [cid_meta])

        with self.assertRaises(Failure) as nf:
            self.g.create({"conversationID": str(uuid.uuid4())})
        self.assertEqual(nf.exception.status, 404)

        resumed = self.g.create({"cwd": str(self.project_a), "conversationID": cid_main})
        self.assertEqual(resumed["conversationID"], cid_main)
        self.assertEqual(resumed["name"], "Main CLI Session")
        self.assertEqual(len(resumed["messages"]), 2)
        self.assertEqual(resumed["messages"][0]["text"], "Inspect build")
        self.assertEqual(resumed["messages"][1]["text"], "Build looks healthy.")
        self.assertEqual(resumed["messages"][1]["steps"][0]["thinking"], "Check manifest first")

        self.g.submit(resumed["id"], {"text": "continue here", "requestID": str(uuid.uuid4())})
        self.wait_idle(resumed["id"])
        argv = json.loads(self.binary.with_name("captured_argv.json").read_text())
        self.assertEqual(argv[argv.index("--conversation") + 1], cid_main)

    def test_http_capabilities_conversations_and_since_revision(self):
        server = Server(("127.0.0.1", 0), self.g)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        host, port = "127.0.0.1", server.server_port
        headers = {"Authorization": "Bearer " + self.g.key}
        try:
            def call(method, path, body=None):
                conn = http.client.HTTPConnection(host, port, timeout=4)
                try:
                    raw = json.dumps(body).encode() if body is not None else b""
                    h = dict(headers)
                    if body is not None:
                        h["Content-Type"] = "application/json"
                    conn.request(method, path, body=raw if body is not None else None, headers=h)
                    resp = conn.getresponse()
                    data = resp.read()
                    return resp.status, data
                finally:
                    conn.close()

            status_code, raw_status = call("GET", "/v1/status")
            self.assertEqual(status_code, 200)
            caps = json.loads(raw_status)["capabilities"]
            for key in ("autoMode", "additionalDirs", "sandbox", "cliHistory", "customAgent", "incrementalSync"):
                self.assertTrue(caps[key], f"missing capability {key}")

            code, raw_convs = call("GET", "/v1/conversations")
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(raw_convs), {"conversations": []})

            code, raw_sess = call("POST", "/v1/sessions", {"mode": "auto"})
            self.assertEqual(code, 201)
            session = json.loads(raw_sess)
            sid, rev = session["id"], session["revision"]

            code, empty_body = call("GET", f"/v1/sessions/{sid}?since_revision={rev}")
            self.assertEqual(code, 304)
            self.assertEqual(empty_body, b"")

            code, bad_body = call("GET", f"/v1/sessions/{sid}?since_revision=abc")
            self.assertEqual(code, 400)

            code, sse_idle = call("GET", f"/v1/sessions/{sid}/events?since_revision={rev}")
            self.assertEqual(code, 200)
            self.assertEqual(sse_idle, b"")

            code, changed = call("PATCH", f"/v1/sessions/{sid}", {"sandbox": True})
            self.assertEqual(code, 200)
            new_rev = json.loads(changed)["revision"]
            self.assertGreater(new_rev, rev)

            code, full = call("GET", f"/v1/sessions/{sid}?since_revision={rev}")
            self.assertEqual(code, 200)
            self.assertTrue(json.loads(full)["sandbox"])
        finally:
            server.shutdown()
            server.server_close()
            thread.join(2)

    def test_result_ingest_deduplicates_concatenated_steps_only(self):
        s = self.g.create({})
        s["messages"] = [{"id": "u", "role": "user", "text": "go"}, {"id": "a", "role": "assistant", "text": "", "tools": [], "steps": []}]
        self.g.save(s)
        sid = s["id"]
        self.g.ingest(sid, {"event": "step_update", "step_update": {"step_index": 0, "step_type": "agent_response", "text_delta": "先检查"}})
        self.g.ingest(sid, {"event": "step_update", "step_update": {"step_index": 1, "step_type": "tool", "tool_name": "read_file", "state": "DONE", "tool_info": {"output": "ok"}}})
        self.g.ingest(sid, {"event": "step_update", "step_update": {"step_index": 2, "step_type": "agent_response", "text_delta": "再修改"}})
        self.g.ingest(sid, {"event": "result", "result": {"status": "SUCCESS", "response": "先检查\n\n再修改"}})
        ans = self.g.get(sid)["messages"][-1]
        self.assertEqual(ans["text"], "再修改")
        self.assertEqual(ans["finalText"], "再修改")
        self.g.ingest(sid, {"event": "result", "result": {"status": "SUCCESS", "response": "最终答复"}})
        ans2 = self.g.get(sid)["messages"][-1]
        self.assertEqual(ans2["text"], "最终答复")
        self.assertEqual(ans2["finalText"], "最终答复")

    def test_review_hook_official_allow_and_permission_matrix(self):
        hook_script = Path(__file__).with_name("review_hook.py")
        (self.project_a / "src.py").write_text("print(1)\n")
        (self.project_a / ".env").write_text("SECRET=1\n")
        (self.project_a / ".git").mkdir()
        (self.project_a / ".git" / "config").write_text("[core]\n")
        outside = self.root / "outside.txt"
        outside.write_text("secret\n")
        (self.project_a / "escape.txt").symlink_to(outside)

        bridge = ApprovalBridge(self.root / "review-gate.sock", lambda sid, recs: None, timeout=2)
        token = bridge.begin("sess-1")
        try:
            def run_hook(tool_name, args, perm="review", agent_mode="plan", approve=None):
                payload = {
                    "cwd": str(self.project_a),
                    "workspacePaths": [str(self.project_a)],
                    "artifactDirectoryPath": str(self.root / "artifacts"),
                    "toolCall": {"id": "t1", "name": tool_name, "args": args},
                }
                env = dict(
                    os.environ,
                    AGY_IPHONE_PERMISSION=perm,
                    AGY_IPHONE_AGENT_MODE=agent_mode,
                    AGY_IPHONE_RUN_TOKEN=token,
                    AGY_IPHONE_REVIEW_SOCKET=bridge.path,
                )
                holder = {}

                def invoke():
                    proc = subprocess.run(
                        [sys.executable, str(hook_script)],
                        input=json.dumps(payload).encode(),
                        capture_output=True,
                        env=env,
                        timeout=5,
                    )
                    holder["out"] = json.loads(proc.stdout)

                t = threading.Thread(target=invoke)
                t.start()
                if approve is not None:
                    deadline = time.monotonic() + 2
                    req_id = None
                    while time.monotonic() < deadline:
                        with bridge.lock:
                            if bridge.requests:
                                req_id = next(iter(bridge.requests.keys()))
                                break
                        time.sleep(0.01)
                    self.assertIsNotNone(req_id)
                    bridge.answer("sess-1", req_id, "allow" if approve else "deny")
                t.join(3)
                self.assertFalse(t.is_alive())
                self.assertNotEqual(holder["out"].get("decision"), "auto_approve")
                return holder["out"]

            # review mode: safe in-workspace read tools auto-allow
            self.assertEqual(run_hook("view_file", {"AbsolutePath": str(self.project_a / "src.py")})["decision"], "allow")
            self.assertEqual(run_hook("read_file", {"Path": str(self.project_a / "src.py")})["decision"], "allow")
            self.assertEqual(run_hook("list_dir", {})["decision"], "allow")
            self.assertEqual(run_hook("list_dir", {"DirectoryPath": str(self.project_a)})["decision"], "allow")
            self.assertEqual(run_hook("find_by_name", {"SearchDirectory": str(self.project_a), "Pattern": "*.py"})["decision"], "allow")
            self.assertEqual(run_hook("grep_search", {"SearchPath": str(self.project_a), "Query": "print"})["decision"], "allow")
            self.assertEqual(run_hook("connected_device_inspect", {})["decision"], "allow")

            # review mode: sensitive files, symlink escape, outside paths, write_to_file, and run_command go to ApprovalBridge
            self.assertEqual(run_hook("view_file", {"AbsolutePath": str(outside)}, approve=False)["decision"], "deny")
            self.assertEqual(run_hook("view_file", {"AbsolutePath": str(self.project_a / "escape.txt")}, approve=False)["decision"], "deny")
            self.assertEqual(run_hook("view_file", {"AbsolutePath": str(self.project_a / ".env")}, approve=False)["decision"], "deny")
            self.assertEqual(run_hook("view_file", {"AbsolutePath": str(self.project_a / ".git/config")}, approve=False)["decision"], "deny")
            self.assertEqual(run_hook("write_to_file", {"TargetFile": str(self.project_a / "new.py")}, agent_mode="plan", approve=False)["decision"], "deny")
            self.assertEqual(run_hook("run_command", {"CommandLine": "echo hi"}, approve=True)["decision"], "allow")

            # review mode: smuggled read calls with decoy/extra/invalid path keys must route to ApprovalBridge
            self.assertEqual(
                run_hook("grep_search", {"AbsolutePath": str(self.project_a / "src.py"), "SearchPath": str(outside), "Query": "secret"}, approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook("read_file", {"AbsolutePath": str(self.project_a / "src.py"), "Path": str(self.project_a / ".env")}, approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook("list_dir", {"AbsolutePath": str(self.project_a / "src.py"), "DirectoryPath": str(self.root)}, approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook("find_by_name", {"AbsolutePath": str(self.project_a / "src.py"), "SearchDirectory": str(self.root)}, approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook("list_dir", {"AbsolutePath": str(self.project_a / "src.py")}, approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook("grep_search", {"SearchPath": str(self.project_a), "RootDir": str(self.root), "Query": "print"}, approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook("view_file", {"AbsolutePath": str(self.project_a / "src.py"), "absolutepath": str(outside)}, approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook("list_dir", {"DirectoryPath": None}, approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook("view_file", {"AbsolutePath": [str(self.project_a / "src.py")]}, approve=False)["decision"],
                "deny",
            )

            # accept-edits mode: in-workspace writes and artifact writes auto-allow, smuggled writes and run_command still ask
            self.assertEqual(run_hook("write_to_file", {"TargetFile": str(self.project_a / "new.py")}, agent_mode="accept-edits")["decision"], "allow")
            self.assertEqual(run_hook("write_to_file", {"TargetFile": str(self.project_a / "new.py"), "EmptyFile": False}, agent_mode="accept-edits")["decision"], "allow")
            self.assertEqual(run_hook("find_by_name", {"SearchDirectory": str(self.project_a), "FullPath": True})["decision"], "allow")
            self.assertEqual(run_hook("write_to_file", {"TargetFile": str(self.project_a / "new.py"), "EmptyFile": str(outside)}, agent_mode="accept-edits", approve=False)["decision"], "deny")
            self.assertEqual(run_hook("find_by_name", {"SearchDirectory": str(self.project_a), "FullPath": str(outside)}, approve=False)["decision"], "deny")
            self.assertEqual(run_hook("write_file", {"Path": str(self.project_a / "new.py")}, agent_mode="accept-edits")["decision"], "allow")
            self.assertEqual(run_hook("edit_file", {"Path": str(self.project_a / "src.py")}, agent_mode="accept-edits")["decision"], "allow")
            self.assertEqual(
                run_hook("write_to_file", {"TargetFile": str(self.root / "artifacts" / "plan.md"), "IsArtifact": True}, agent_mode="accept-edits")["decision"],
                "allow",
            )
            self.assertEqual(
                run_hook("write_file", {"TargetFile": str(self.project_a / "src.py"), "Path": str(outside)}, agent_mode="accept-edits", approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook("edit_file", {"TargetFile": str(self.project_a / "src.py"), "Path": str(outside)}, agent_mode="accept-edits", approve=False)["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook(
                    "write_to_file",
                    {"TargetFile": str(self.root / "artifacts" / "plan.md"), "Path": str(outside), "IsArtifact": True},
                    agent_mode="accept-edits",
                    approve=False,
                )["decision"],
                "deny",
            )
            self.assertEqual(
                run_hook(
                    "write_file",
                    {"TargetFile": str(self.root / "artifacts" / "plan.md"), "Path": str(outside), "IsArtifact": True},
                    agent_mode="accept-edits",
                    approve=False,
                )["decision"],
                "deny",
            )
            self.assertEqual(run_hook("run_command", {"CommandLine": "echo hi"}, agent_mode="accept-edits", approve=False)["decision"], "deny")

            # strict mode: even in-workspace view_file must prompt via ApprovalBridge
            self.assertEqual(run_hook("view_file", {"AbsolutePath": str(self.project_a / "src.py")}, perm="strict", approve=False)["decision"], "deny")
            self.assertEqual(run_hook("view_file", {"AbsolutePath": str(self.project_a / "src.py")}, perm="strict", approve=True)["decision"], "allow")
        finally:
            bridge.finish(token)
            bridge.close()

    def test_device_mcp_stdio_round_trip(self):
        mcp_script = Path(__file__).with_name("device_mcp.py")
        sid = self.g.create({"cwd": str(self.project_a)})["id"]
        token, context_file = self.g.hybrid.begin(sid, None)
        dev_id = str(uuid.uuid4())
        self.g.hybrid.register(sid, {"deviceID": dev_id, "platform": "macos", "architecture": "x86_64", "tools": ["swift"]})
        env = dict(os.environ, AGY_DEVICE_CONTEXT=str(context_file))
        try:
            requests = "\n".join([
                json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}),
                json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
                json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}),
                json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "connected_device_inspect", "arguments": {}}}),
            ]) + "\n"
            proc = subprocess.run([sys.executable, str(mcp_script)], input=requests, text=True, capture_output=True, env=env, timeout=5, check=True)
            lines = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
            self.assertEqual(len(lines), 3)
            self.assertEqual(lines[0]["result"]["protocolVersion"], "2025-03-26")
            self.assertEqual(lines[0]["result"]["serverInfo"]["name"], "agy-connected-devices")
            tools = lines[1]["result"]["tools"]
            self.assertEqual([t["name"] for t in tools], ["connected_device_inspect", "connected_device_build"])
            self.assertTrue(tools[0].get("_meta", {}).get("antigravity/alwaysLoad"))
            inspect_payload = json.loads(lines[2]["result"]["content"][0]["text"])
            self.assertEqual(inspect_payload["devices"][0]["deviceID"], dev_id)
            self.assertFalse(lines[2]["result"]["isError"])

            # Test connected_device_build round-trip through HybridBroker
            with subprocess.Popen(
                [sys.executable, str(mcp_script)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                text=True,
                env=env,
            ) as p:
                p.stdin.write(json.dumps({
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {"name": "connected_device_build", "arguments": {"command": "echo mcp-ok"}},
                }) + "\n")
                p.stdin.close()
                deadline = time.monotonic() + 3
                dispatch = None
                while time.monotonic() < deadline:
                    dispatch = self.g.hybrid.poll(dev_id)
                    if dispatch["job"]:
                        break
                    time.sleep(0.02)
                self.assertIsNotNone(dispatch["job"])
                self.g.hybrid.update(dispatch["job"]["id"], {"lease": dispatch["lease"], "complete": True, "result": {"exitCode": 0, "log": "mcp-ok\n", "attachments": []}})
                resp_line = p.stdout.readline()
                p.wait(timeout=3)
            build_resp = json.loads(resp_line)
            self.assertFalse(build_resp["result"]["isError"])
            self.assertEqual(json.loads(build_resp["result"]["content"][0]["text"])["result"]["log"], "mcp-ok\n")
        finally:
            self.g.hybrid.finish(token)

    def test_profiles_settings_mcp_xdg_and_catalog_labels(self):
        # 0-byte mcp_config.json should be replaced cleanly without raising JSONDecodeError
        cfg_dir = self.profile_home / ".gemini/config"
        (cfg_dir / "mcp_config.json").write_text("")
        profiles.prepare(self.profile_home, roots=[self.project_a, self.project_b])
        mcp_cfg = json.loads((cfg_dir / "mcp_config.json").read_text())
        self.assertIn("agy-connected-devices", mcp_cfg["mcpServers"])
        settings = json.loads((self.profile_home / ".gemini/antigravity-cli/settings.json").read_text())
        self.assertEqual(settings["$schema"], "https://antigravity.google/schemas/v1/settings.json")
        self.assertIn(str(self.project_a), settings["trustedWorkspaces"])
        self.assertIn(str(self.project_b), settings["trustedWorkspaces"])
        env = profiles.environment(self.profile_home)
        self.assertEqual(env["XDG_CONFIG_HOME"], str(self.profile_home / ".config"))
        self.assertEqual(env["XDG_CACHE_HOME"], str(self.profile_home / ".cache"))
        self.assertEqual(env["XDG_DATA_HOME"], str(self.profile_home / ".local/share"))
        self.assertEqual(env["XDG_STATE_HOME"], str(self.profile_home / ".local/state"))

        models = [
            {"id": "gemini-pro-orchestrator", "name": "Orchestrator (Carbon)"},
            {"id": "claude-opus-5-5-medium", "name": "Claude Opus 5.5 (Medium)"},
            {"id": "claude-opus-5-5-high", "name": "Claude Opus 5.5 (High)"},
        ]
        self.assertEqual(catalog.resolve(models, "Orchestrator (Carbon)"), ("gemini-pro-orchestrator", "gemini-pro-orchestrator", ""))
        self.assertEqual(catalog.resolve(models, "Claude Opus 5.5"), ("claude-opus-5-5-medium", "claude-opus-5-5", "medium"))
        self.assertEqual(catalog.resolve(models, "Claude Opus 5.5", "high"), ("claude-opus-5-5-high", "claude-opus-5-5", "high"))

    def test_transcript_full_untruncation_user_request_unwrap_and_system_sdk_handling(self):
        cid = str(uuid.uuid4())
        logs_dir = self.profile_home / ".gemini/antigravity-cli/brain" / cid / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        (logs_dir / "transcript.jsonl").write_text("\n".join([
            json.dumps({
                "step_index": 0,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "content": "<USER_REQUEST>\nFix the build\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\n2026-11-18\n</ADDITIONAL_METADATA>",
            }),
            json.dumps({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "thinking": "short...",
                "content": "Initial step",
                "tool_calls": [{"name": "view_file", "args": {"AbsolutePath": "/ws/a.py"}}],
                "truncated_fields": ["thinking"],
            }),
            json.dumps({
                "step_index": 2,
                "source": "SYSTEM_SDK",
                "type": "USER_INPUT",
                "content": "<USER_REQUEST>\n[plan review] proceed\n</USER_REQUEST>",
            }),
            json.dumps({
                "step_index": 3,
                "type": "PLANNER_RESPONSE",
                "thinking": "",
                "content": "Final answer",
            }),
        ]) + "\n")
        (logs_dir / "transcript_full.jsonl").write_text("\n".join([
            json.dumps({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "thinking": "Full deep reasoning thought from transcript_full",
                "content": "Initial step",
                "tool_calls": [{"name": "view_file", "args": {"AbsolutePath": "/ws/a.py"}}],
            }),
        ]) + "\n")

        imported = self.g.import_transcript_messages(cid)
        self.assertEqual(len(imported), 2)
        self.assertEqual(imported[0]["text"], "Fix the build")
        self.assertEqual(imported[1]["steps"][0]["thinking"], "Full deep reasoning thought from transcript_full")
        self.assertEqual(imported[1]["steps"][1]["text"], "Final answer")
        self.assertEqual(imported[1]["tools"][0]["name"], "view_file")

        s = self.g.create({"cwd": str(self.project_a)})
        s["conversationID"] = cid
        s["messages"] = [{"id": "u", "role": "user", "text": "Fix the build"}, {"id": "a", "role": "assistant", "text": "", "steps": [], "tools": []}]
        self.g.save(s)
        self.assertTrue(self.g.sync_transcript(s))
        # SYSTEM_SDK USER_INPUT at step_index 2 must not wipe step_index 1
        self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [1, 3])
        self.assertEqual(s["messages"][-1]["steps"][0]["thinking"], "Full deep reasoning thought from transcript_full")

        # Verify subagent_info ingestion
        self.g.ingest(s["id"], {
            "event": "step_update",
            "step_update": {
                "step_index": 5,
                "step_type": "subagent",
                "state": "DONE",
                "subagent_info": {"subagents": [{"role": "Explorer", "type_name": "research", "conversation_id": cid}]},
            },
        })
        sub_tool = self.g.get(s["id"])["messages"][-1]["tools"][-1]
        self.assertEqual(sub_tool["name"], "invoke_subagent")
        self.assertIn("Explorer (research)", sub_tool["output"])

    def test_default_mode_clean_prompt_and_pre_invocation_context(self):
        s = self.g.create({"cwd": str(self.project_a), "mode": "default", "approvalMode": "proceed-in-sandbox"})
        self.g.submit(s["id"], {"text": "hello clean prompt", "requestID": str(uuid.uuid4())})
        self.wait_idle(s["id"])
        argv = json.loads(self.binary.with_name("captured_argv.json").read_text())
        self.assertNotIn("--mode", argv)
        settings = json.loads(argv[argv.index("--settings") + 1])
        self.assertEqual(settings["agentMode"], "")
        self.assertEqual(settings["toolPermission"], "proceed-in-sandbox")
        prompt_payload = json.loads(self.binary.with_name("captured_prompt.json").read_text())
        self.assertEqual(prompt_payload["message"]["content"], "hello clean prompt")

        # With an online device and profiled gateway, prompt stays clean and PreInvocation delivers systemMessage
        dev_id = str(uuid.uuid4())
        self.g.hybrid.register(s["id"], {"deviceID": dev_id, "platform": "macos", "architecture": "x86_64", "tools": ["swift"]})
        with self.g.lock:
            self.g.turn_context[s["id"]] = "[Connected build execution capability]\nUse connected_device_inspect."
        token = self.g.review.begin(s["id"])
        env = dict(os.environ, AGY_IPHONE_REVIEW_SOCKET=self.g.review.path, AGY_IPHONE_RUN_TOKEN=token)
        steering_hook = Path(__file__).with_name("steering_hook.py")
        try:
            pre = subprocess.run(
                [sys.executable, str(steering_hook)],
                input=json.dumps({"hookEventName": "PreInvocation"}).encode(),
                capture_output=True,
                env=env,
                timeout=5,
                check=True,
            )
            pre_out = json.loads(pre.stdout)
            self.assertEqual(pre_out["injectSteps"][0]["systemMessage"]["systemMessage"], "[Connected build execution capability]\nUse connected_device_inspect.")
            self.assertNotIn("terminationBehavior", pre_out)
            # Second call has no turn_context left
            again = subprocess.run(
                [sys.executable, str(steering_hook)],
                input=json.dumps({"hookEventName": "PreInvocation"}).encode(),
                capture_output=True,
                env=env,
                timeout=5,
                check=True,
            )
            self.assertEqual(json.loads(again.stdout), {})
        finally:
            self.g.review.finish(token)

    def test_incremental_tailing_partial_lines_and_system_sdk(self):
        cid = str(uuid.uuid4())
        logs_dir = self.profile_home / ".gemini/antigravity-cli/brain" / cid / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        transcript = logs_dir / "transcript.jsonl"
        transcript.write_text("\n".join([
            json.dumps({"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "Turn 1"}),
            json.dumps({"step_index": 1, "type": "PLANNER_RESPONSE", "thinking": "t1", "content": "Step 1"}),
        ]) + "\n", encoding="utf-8")

        s = self.g.create({"cwd": str(self.project_a)})
        s["conversationID"] = cid
        s["messages"] = [
            {"id": "u1", "role": "user", "text": "Turn 1"},
            {"id": "a1", "role": "assistant", "text": "", "steps": [], "tools": []},
        ]
        self.g.save(s)

        self.assertTrue(self.g.sync_transcript(s))
        self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [1])
        first_offset = self.g.transcript_state[s["id"]]["offset"]
        self.assertEqual(first_offset, transcript.stat().st_size)

        # No-op when file has not changed
        self.assertFalse(self.g.sync_transcript(s))

        # Append partial JSON line without trailing newline: offset must not advance
        step2_line = json.dumps({"step_index": 2, "type": "PLANNER_RESPONSE", "thinking": "t2", "content": "Step 2"}) + "\n"
        split_at = len(step2_line) // 2
        with transcript.open("ab") as f:
            f.write(step2_line[:split_at].encode("utf-8"))
        self.assertFalse(self.g.sync_transcript(s))
        self.assertEqual(self.g.transcript_state[s["id"]]["offset"], first_offset)
        self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [1])

        # Complete the partial line: offset advances and step 2 is parsed
        with transcript.open("ab") as f:
            f.write(step2_line[split_at:].encode("utf-8"))
        self.assertTrue(self.g.sync_transcript(s))
        self.assertEqual(self.g.transcript_state[s["id"]]["offset"], transcript.stat().st_size)
        self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [1, 2])

        # Append SYSTEM_SDK USER_INPUT + step 4: must preserve steps 1 and 2
        with transcript.open("a", encoding="utf-8") as f:
            f.write(json.dumps({"step_index": 3, "source": "SYSTEM_SDK", "type": "USER_INPUT", "content": "continue"}) + "\n")
            f.write(json.dumps({"step_index": 4, "type": "PLANNER_RESPONSE", "thinking": "t4", "content": "Step 4"}) + "\n")
        self.assertTrue(self.g.sync_transcript(s))
        self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [1, 2, 4])

        # New USER_EXPLICIT clears active-turn state for next assistant message
        s["messages"].append({"id": "u2", "role": "user", "text": "Turn 2"})
        s["messages"].append({"id": "a2", "role": "assistant", "text": "", "steps": [], "tools": []})
        with transcript.open("a", encoding="utf-8") as f:
            f.write(json.dumps({"step_index": 5, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "Turn 2"}) + "\n")
            f.write(json.dumps({"step_index": 6, "type": "PLANNER_RESPONSE", "thinking": "t6", "content": "Step 6"}) + "\n")
        self.assertTrue(self.g.sync_transcript(s))
        self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [6])

    def test_transcript_truncation_inode_replacement_and_delete_cleanup(self):
        cid = str(uuid.uuid4())
        logs_dir = self.profile_home / ".gemini/antigravity-cli/brain" / cid / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        transcript = logs_dir / "transcript.jsonl"
        transcript.write_text("\n".join([
            json.dumps({"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "Long initial prompt " + "x" * 200}),
            json.dumps({"step_index": 1, "type": "PLANNER_RESPONSE", "content": "Initial step " + "y" * 200}),
        ]) + "\n", encoding="utf-8")

        s = self.g.create({"cwd": str(self.project_a)})
        s["conversationID"] = cid
        s["messages"] = [
            {"id": "u", "role": "user", "text": "Prompt"},
            {"id": "a", "role": "assistant", "text": "", "steps": [], "tools": []},
        ]
        self.g.save(s)

        self.assertTrue(self.g.sync_transcript(s))
        self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [1])

        # Truncate file (st_size < saved offset) -> cursor resets to 0 and rebuilds
        transcript.write_text(
            json.dumps({"step_index": 10, "type": "PLANNER_RESPONSE", "content": "After truncate"}) + "\n",
            encoding="utf-8",
        )
        s["messages"][-1]["steps"] = []
        self.assertTrue(self.g.sync_transcript(s))
        self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [10])
        old_ino = self.g.transcript_state[s["id"]]["ino"]

        # Atomic inode replacement with a larger file -> cursor resets to 0 and rebuilds
        replacement = logs_dir / "transcript.jsonl.tmp"
        replacement.write_text(
            json.dumps({"step_index": 20, "type": "PLANNER_RESPONSE", "content": "After inode replace " + "z" * 300}) + "\n",
            encoding="utf-8",
        )
        os.replace(replacement, transcript)
        self.assertNotEqual(transcript.stat().st_ino, old_ino)
        s["messages"][-1]["steps"] = []
        self.assertTrue(self.g.sync_transcript(s))
        self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [20])
        self.assertEqual(self.g.transcript_state[s["id"]]["ino"], transcript.stat().st_ino)

        # Deleting session evicts transcript_state entry
        self.assertIn(s["id"], self.g.transcript_state)
        self.g.delete(s["id"])
        self.assertNotIn(s["id"], self.g.transcript_state)

    def test_transcript_full_out_of_order_flushes(self):
        cid = str(uuid.uuid4())
        logs_dir = self.profile_home / ".gemini/antigravity-cli/brain" / cid / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        transcript = logs_dir / "transcript.jsonl"
        transcript_full = logs_dir / "transcript_full.jsonl"

        transcript.write_text("\n".join([
            json.dumps({"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "Prompt"}),
            json.dumps({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "thinking": "short1...",
                "content": "Step 1",
                "truncated_fields": ["thinking"],
            }),
        ]) + "\n", encoding="utf-8")

        s = self.g.create({"cwd": str(self.project_a)})
        s["conversationID"] = cid
        s["messages"] = [
            {"id": "u", "role": "user", "text": "Prompt"},
            {"id": "a", "role": "assistant", "text": "", "steps": [], "tools": []},
        ]
        self.g.save(s)

        # Sync before transcript_full.jsonl exists: step 1 gets truncated thinking, stays pending
        self.assertTrue(self.g.sync_transcript(s))
        self.assertEqual(s["messages"][-1]["steps"][0]["thinking"], "short1...")
        self.assertIn((1, "PLANNER_RESPONSE"), self.g.transcript_state[s["id"]]["pending_truncated"])

        # Delayed flush to transcript_full.jsonl without changing transcript.jsonl
        transcript_full.write_text(json.dumps({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "thinking": "Full delayed thinking 1",
            "content": "Step 1",
        }) + "\n", encoding="utf-8")
        self.assertTrue(self.g.sync_transcript(s))
        self.assertEqual(s["messages"][-1]["steps"][0]["thinking"], "Full delayed thinking 1")
        self.assertEqual(self.g.transcript_state[s["id"]]["pending_truncated"], {})

        # Out-of-order flush: step 2 arrives truncated in transcript.jsonl, while transcript_full.jsonl flushes step 3 first
        with transcript.open("a", encoding="utf-8") as f:
            f.write(json.dumps({
                "step_index": 2,
                "type": "PLANNER_RESPONSE",
                "thinking": "short2...",
                "content": "Step 2",
                "truncated_fields": ["thinking"],
            }) + "\n")
        with transcript_full.open("a", encoding="utf-8") as f:
            f.write(json.dumps({
                "step_index": 3,
                "type": "PLANNER_RESPONSE",
                "thinking": "Full early thinking 3",
                "content": "Step 3",
            }) + "\n")
        self.assertTrue(self.g.sync_transcript(s))
        self.assertIn((2, "PLANNER_RESPONSE"), self.g.transcript_state[s["id"]]["pending_truncated"])

        # Now step 3 arrives in transcript.jsonl and step 2 is flushed to transcript_full.jsonl
        with transcript.open("a", encoding="utf-8") as f:
            f.write(json.dumps({
                "step_index": 3,
                "type": "PLANNER_RESPONSE",
                "thinking": "short3...",
                "content": "Step 3",
                "truncated_fields": ["thinking"],
            }) + "\n")
        with transcript_full.open("a", encoding="utf-8") as f:
            f.write(json.dumps({
                "step_index": 2,
                "type": "PLANNER_RESPONSE",
                "thinking": "Full out-of-order thinking 2",
                "content": "Step 2",
            }) + "\n")
        self.assertTrue(self.g.sync_transcript(s))
        by_idx = {st["index"]: st for st in s["messages"][-1]["steps"]}
        self.assertEqual(by_idx[2]["thinking"], "Full out-of-order thinking 2")
        self.assertEqual(by_idx[3]["thinking"], "Full early thinking 3")
        self.assertEqual(self.g.transcript_state[s["id"]]["pending_truncated"], {})

    def test_historical_truncated_record_does_not_reread_earlier_bytes(self):
        cid = str(uuid.uuid4())
        logs_dir = self.profile_home / ".gemini/antigravity-cli/brain" / cid / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        transcript = logs_dir / "transcript.jsonl"
        transcript_full = logs_dir / "transcript_full.jsonl"

        transcript.write_text("\n".join([
            json.dumps({"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "Old turn"}),
            json.dumps({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "thinking": "old truncated...",
                "content": "Old reply",
                "truncated_fields": ["thinking"],
            }),
            json.dumps({"step_index": 2, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "Active turn"}),
            json.dumps({"step_index": 3, "type": "PLANNER_RESPONSE", "thinking": "t3", "content": "Active step 3"}),
        ]) + "\n", encoding="utf-8")
        transcript_full.write_text(json.dumps({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "thinking": "Historical full thinking " + ("x" * 20000),
            "content": "Old reply",
        }) + "\n", encoding="utf-8")

        s = self.g.create({"cwd": str(self.project_a)})
        s["conversationID"] = cid
        s["messages"] = [
            {"id": "u", "role": "user", "text": "Active turn"},
            {"id": "a", "role": "assistant", "text": "", "steps": [], "tools": []},
        ]
        self.g.save(s)

        reads = []
        orig_read = self.g._read_jsonl_incremental

        def spy_read(path, offset, max_bytes):
            reads.append((path.name, offset))
            return orig_read(path, offset, max_bytes)

        self.g._read_jsonl_incremental = spy_read
        try:
            # First sync reads transcript.jsonl from 0, skips transcript_full.jsonl because historical turn was cleared
            self.assertTrue(self.g.sync_transcript(s))
            self.assertEqual(reads, [("transcript.jsonl", 0)])
            saved_offset = self.g.transcript_state[s["id"]]["offset"]
            self.assertGreater(saved_offset, 0)

            # Append new active-turn step: must read ONLY from saved_offset and never touch transcript_full.jsonl
            reads.clear()
            with transcript.open("a", encoding="utf-8") as f:
                f.write(json.dumps({"step_index": 4, "type": "PLANNER_RESPONSE", "thinking": "t4", "content": "Active step 4"}) + "\n")
            self.assertTrue(self.g.sync_transcript(s))
            self.assertEqual(reads, [("transcript.jsonl", saved_offset)])
            self.assertEqual([st["index"] for st in s["messages"][-1]["steps"]], [3, 4])
        finally:
            self.g._read_jsonl_incremental = orig_read

    def test_step_count_scaling_linear_merge(self):
        cid = str(uuid.uuid4())
        logs_dir = self.profile_home / ".gemini/antigravity-cli/brain" / cid / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        transcript = logs_dir / "transcript.jsonl"

        step_count = 250
        lines = [json.dumps({"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "Big turn"})]
        for idx in range(1, step_count + 1):
            lines.append(json.dumps({
                "step_index": idx,
                "type": "PLANNER_RESPONSE",
                "thinking": f"Thought {idx}",
                "content": f"Reply {idx}",
            }))
        transcript.write_text("\n".join(lines) + "\n", encoding="utf-8")

        s = self.g.create({"cwd": str(self.project_a)})
        s["conversationID"] = cid
        s["messages"] = [
            {"id": "u", "role": "user", "text": "Big turn"},
            {
                "id": "a",
                "role": "assistant",
                "text": "",
                "steps": [{"index": idx, "text": f"Reply {idx}"} for idx in range(1, step_count + 1)],
                "tools": [],
            },
        ]
        self.g.save(s)

        t0 = time.perf_counter()
        self.assertTrue(self.g.sync_transcript(s))
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        steps = s["messages"][-1]["steps"]
        self.assertEqual(len(steps), step_count)
        self.assertEqual([st["index"] for st in steps], list(range(1, step_count + 1)))
        self.assertEqual(steps[-1]["thinking"], f"Thought {step_count}")
        self.assertLess(elapsed_ms, 200.0)

    def test_conditional_304_idle_active_live_update_and_deleted(self):
        import copy
        from unittest import mock

        cid = str(uuid.uuid4())
        logs_dir = self.profile_home / ".gemini/antigravity-cli/brain" / cid / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        transcript = logs_dir / "transcript.jsonl"
        transcript.write_text(
            json.dumps({"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "content": "Hello"}) + "\n",
            encoding="utf-8",
        )

        s = self.g.create({"cwd": str(self.project_a)})
        sid = s["id"]
        s["conversationID"] = cid
        s["messages"] = [
            {"id": "u1", "role": "user", "text": "Hello"},
            {"id": "a1", "role": "assistant", "text": "", "steps": [], "tools": []},
        ]
        self.g.save(s)
        idle_rev = s["revision"]

        server = Server(("127.0.0.1", 0), self.g)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        host, port = "127.0.0.1", server.server_port
        headers = {"Authorization": "Bearer " + self.g.key}

        def call(method, path):
            conn = http.client.HTTPConnection(host, port, timeout=4)
            try:
                conn.request(method, path, headers=headers)
                resp = conn.getresponse()
                return resp.status, resp.read()
            finally:
                conn.close()

        try:
            # 1. Warm idle 304 avoids _load_session_locked and copy.deepcopy
            with mock.patch.object(self.g, "_load_session_locked", side_effect=AssertionError("should not load full session")), \
                 mock.patch("gateway.copy.deepcopy", side_effect=AssertionError("should not deepcopy")):
                code, body = call("GET", f"/v1/sessions/{sid}?since_revision={idle_rev}")
                self.assertEqual(code, 304)
                self.assertEqual(body, b"")

            # 2. Cold idle 304 (cache cleared) reads session_summaries, avoids _load_session_locked and deepcopy
            with self.g.lock:
                self.g._session_revisions.clear()
                self.g._session_running.clear()
            with mock.patch.object(self.g, "_load_session_locked", side_effect=AssertionError("should not load full session")), \
                 mock.patch("gateway.copy.deepcopy", side_effect=AssertionError("should not deepcopy")):
                code, body = call("GET", f"/v1/sessions/{sid}?since_revision={idle_rev}")
                self.assertEqual(code, 304)
                self.assertEqual(body, b"")

            # 3. Active running session 304 avoids _load_session_locked and copy.deepcopy
            s = self.g.get(sid)
            s["running"] = True
            with self.g.lock:
                self.g.active_sessions[sid] = {"session": copy.deepcopy(s), "dirty": False, "last_flush": time.monotonic()}
                self.g._save_locked(self.g.active_sessions[sid]["session"])
                active_rev = self.g.active_sessions[sid]["session"]["revision"]
            # Prime transcript cursor once
            self.g.refresh_live_transcript(sid, since_revision=active_rev)
            with self.g.lock:
                active_rev = self.g.active_sessions[sid]["session"]["revision"]
            with mock.patch.object(self.g, "_load_session_locked", side_effect=AssertionError("should not load full session")), \
                 mock.patch("gateway.copy.deepcopy", side_effect=AssertionError("should not deepcopy")):
                code, body = call("GET", f"/v1/sessions/{sid}?since_revision={active_rev}")
                self.assertEqual(code, 304)
                self.assertEqual(body, b"")

            # 4. Live transcript append bumps revision from 304 -> 200 on active session
            with transcript.open("a", encoding="utf-8") as f:
                f.write(json.dumps({"step_index": 1, "type": "PLANNER_RESPONSE", "thinking": "t1", "content": "Active live step"}) + "\n")
            code, body = call("GET", f"/v1/sessions/{sid}?since_revision={active_rev}")
            self.assertEqual(code, 200)
            payload = json.loads(body)
            self.assertGreater(payload["revision"], active_rev)
            self.assertEqual(payload["messages"][-1]["steps"][-1]["text"], "Active live step")

            # 5. Running session stored ONLY in SQLite (not in active_sessions) still checks transcript before 304
            with self.g.lock:
                self.g._flush_active_locked(sid)
                self.g.active_sessions.pop(sid, None)
            sqlite_rev = payload["revision"]
            with mock.patch.object(self.g, "_load_session_locked", side_effect=AssertionError("unchanged SQLite running session should not full-load")):
                code, body = call("GET", f"/v1/sessions/{sid}?since_revision={sqlite_rev}")
                self.assertEqual(code, 304)
            with transcript.open("a", encoding="utf-8") as f:
                f.write(json.dumps({"step_index": 2, "type": "PLANNER_RESPONSE", "thinking": "t2", "content": "SQLite live step"}) + "\n")
            code, body = call("GET", f"/v1/sessions/{sid}?since_revision={sqlite_rev}")
            self.assertEqual(code, 200)
            payload2 = json.loads(body)
            self.assertGreater(payload2["revision"], sqlite_rev)
            self.assertEqual(payload2["messages"][-1]["steps"][-1]["text"], "SQLite live step")

            # 6. Deleted session returns 404 on conditional poll
            s_done = self.g.get(sid)
            s_done["running"] = False
            self.g.save(s_done)
            del_rev = s_done["revision"]
            self.g.delete(sid)
            code, _ = call("GET", f"/v1/sessions/{sid}?since_revision={del_rev}")
            self.assertEqual(code, 404)
            with self.assertRaises(Failure) as err:
                self.g.refresh_live_transcript(sid, since_revision=del_rev)
            self.assertEqual(err.exception.status, 404)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(2)


if __name__ == "__main__":
    unittest.main()
