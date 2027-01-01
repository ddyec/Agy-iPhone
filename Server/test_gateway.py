import base64
import gzip
import importlib.util
import io
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import threading
import time
import unittest
import urllib.request
import urllib.error
import uuid

from gateway import Gateway, Server, Failure, GZIP_MIN_BYTES, accepts_gzip

FAKE = '''#!/usr/bin/env python3
import json,sys,time
if "models" in sys.argv:
 print("test-model\\tTest Model")
 print("gemini-4-argon-medium\\tGemini 4 Argon (Medium)")
 sys.exit(0)
if "/usage" in sys.argv:
 print(json.dumps({"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini 4 Argon","buckets":[{"id":"argon-weekly","name":"Weekly","remaining_fraction":0.42,"reset_time":"2026-11-03T06:03:08Z","window":"weekly"}]}]}}}))
 sys.exit(0)
message=json.loads(sys.stdin.readline())["message"]["content"]
cid="12345678-1234-1234-1234-123456789abc"
print(json.dumps({"event":"init","conversation_id":cid}),flush=True)
if message == "slow": time.sleep(20)
for text in ["你好", "，iPhone"]:
 print(json.dumps({"event":"step_update","step_update":{"step_type":"agent_response","text_delta":text}}),flush=True)
 time.sleep(0.03)
for state in ["ACTIVE","DONE"]:
 print(json.dumps({"event":"step_update","step_update":{"step_type":"tool","step_index":4,"state":state,"tool_name":"read_file","tool_info":{"output":"done"}}}),flush=True)
print(json.dumps({"event":"result","result":{"status":"SUCCESS","response":"你好，iPhone","conversation_id":cid}}),flush=True)
'''


class GatewayTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        fake = self.root / "agy"
        fake.write_text(FAKE)
        fake.chmod(0o700)
        self.g = Gateway(self.root / "db", "k" * 48, str(fake), [self.root])

    def tearDown(self):
        for sid in list(self.g.active):
            self.g.stop(sid)
        deadline = time.time() + 4
        while self.g.active and time.time() < deadline:
            time.sleep(.02)
        self.g.db.close()
        self.tmp.cleanup()

    def wait(self, sid):
        deadline = time.time() + 5
        while self.g.get(sid)["running"] and time.time() < deadline:
            time.sleep(.02)
        self.assertFalse(self.g.get(sid)["running"])
        return self.g.get(sid)

    def test_progress_tool_order_and_explicit_final(self):
        s = self.g.create({})
        s["messages"] = [{"id":"user", "role":"user", "text":"inspect"}, {"id":"answer", "role":"assistant", "text":"", "tools":[]}]
        self.g.save(s)
        sid = s["id"]
        for index, kind, text in [(0, "agent_response", "先检查"), (1, "tool", "read"), (2, "agent_response", "再修改"), (3, "tool", "write")]:
            step = {"step_index":index, "step_type":kind}
            if kind == "agent_response":
                step["text_delta"] = text
                if index == 0: step["thinking_delta"] = "核对当前状态"
            else: step.update(tool_name=text, state="DONE", tool_info={"output":"done"})
            self.g.ingest(sid, {"event":"step_update", "step_update":step})
        self.g.ingest(sid, {"event":"result", "result":{"status":"SUCCESS", "response":"最终答复"}})
        answer = self.g.get(sid)["messages"][-1]
        self.assertEqual([step["index"] for step in answer["steps"]], [0,2])
        self.assertEqual([tool["id"] for tool in answer["tools"]], ["1","3"])
        self.assertEqual(answer["steps"][0]["thinking"], "核对当前状态")
        self.assertEqual(answer["finalText"], "最终答复")
        self.g.ingest(sid, {"event":"result", "result":{"status":"SUCCESS"}})
        self.assertEqual(self.g.get(sid)["messages"][-1]["finalText"], "")

    def test_unicode_tools_result_and_resume(self):
        s = self.g.create({})
        self.g.submit(s["id"], {"text": "first", "requestID": str(uuid.uuid4())})
        s = self.wait(s["id"])
        self.assertEqual(s["messages"][-1]["text"], "你好，iPhone")
        self.assertEqual(len(s["messages"][-1]["tools"]), 1)
        self.assertEqual(s["messages"][-1]["tools"][0]["state"], "DONE")
        self.assertTrue(s["conversationID"])
        self.g.submit(s["id"], {"text": "second", "requestID": str(uuid.uuid4())})
        self.assertEqual(len(self.wait(s["id"])["messages"]), 4)

    def test_admission_is_idempotent_and_detects_conflict(self):
        s = self.g.create({})
        body = {"text": "slow", "requestID": str(uuid.uuid4())}
        self.g.submit(s["id"], body)
        self.g.submit(s["id"], body)
        self.assertEqual(len(self.g.get(s["id"])["messages"]), 2)
        with self.assertRaises(Failure) as error:
            self.g.submit(s["id"], {**body, "text": "different"})
        self.assertEqual(error.exception.status, 409)
        with self.assertRaises(Failure):
            self.g.submit(s["id"], {"text": "other", "requestID": str(uuid.uuid4())})
        self.g.stop(s["id"])
        self.assertIn("停止", self.wait(s["id"])["error"])

    def test_cwd_symlink_and_path_escape(self):
        with self.assertRaises(Failure):
            self.g.create({"cwd": "/etc"})
        (self.root / "escape").symlink_to("/etc")
        with self.assertRaises(Failure):
            self.g.create({"cwd": str(self.root / "escape")})
        with self.assertRaises(Failure):
            self.g.create({"model": "--dangerously-skip-permissions"})

    def test_restart_preserves_history_and_does_not_resubmit(self):
        s = self.g.create({})
        s["running"] = True
        self.g.save(s)
        other = Gateway(self.root / "db", "k" * 48, self.g.binary, [self.root])
        try:
            recovered = other.get(s["id"])
            self.assertFalse(recovered["running"])
            self.assertIn("重启", recovered["error"])
            self.assertFalse(other.active)
        finally:
            other.db.close()

    def test_upload_integrity_ownership_and_admission(self):
        s = self.g.create({})
        payload = b'\x00\xffnative file\n'
        a = self.g.upload(s['id'], '中文 file.png', 'image/png', io.BytesIO(payload), len(payload))
        stored = self.g.attachment(s['id'], a['id'])
        self.assertEqual(Path(stored['path']).read_bytes(), payload)
        self.assertEqual(a['size'], len(payload))
        other = self.g.create({})
        with self.assertRaises(Failure):
            self.g.submit(other['id'], {'text':'inspect','requestID':str(uuid.uuid4()),'attachments':[a['id']]})
        body = {'text':'','requestID':str(uuid.uuid4()),'attachments':[a['id']]}
        self.g.submit(s['id'], body)
        self.g.submit(s['id'], body)
        result = self.wait(s['id'])
        self.assertEqual(len(result['messages']), 2)
        self.assertEqual(result['messages'][0]['attachments'][0]['name'], '中文 file.png')
        with self.assertRaises(Failure):
            self.g.submit(s['id'], {**body, 'attachments':[]})

    def test_upload_bounds_partial_transfer_and_symlink(self):
        s = self.g.create({})
        for name, size in [('../escape', 0), ('big.bin', 26*1024*1024)]:
            with self.assertRaises(Failure):
                self.g.upload(s['id'], name, 'application/octet-stream', io.BytesIO(), size)
        with self.assertRaises(Failure):
            self.g.upload(s['id'], 'partial.bin', 'application/octet-stream', io.BytesIO(b'one'), 100)
        folder = self.root/'.agy-uploads'/s['id']
        self.assertEqual(list(folder.iterdir()), [])
        # A workspace-level symlink must never redirect upload writes.
        folder.rmdir(); (self.root/'.agy-uploads').rmdir()
        (self.root/'.agy-uploads').symlink_to('/tmp')
        with self.assertRaises(Failure):
            self.g.upload(s['id'], 'file.txt', 'text/plain', io.BytesIO(b'x'), 1)

    def test_limits_and_existing_conversation_model_switch(self):
        value = self.g.limits()
        self.assertEqual(value['groups'][0]['buckets'][0]['remaining_fraction'], .42)
        self.assertEqual(value['groups'][0]['name'], 'Gemini 4 Argon')
        self.assertEqual(value['source'], 'agy /usage')
        s = self.g.create({})
        self.g.submit(s['id'], {'text':'first','requestID':str(uuid.uuid4())})
        before = self.wait(s['id'])
        after = self.g.set_model(s['id'], 'gemini-4-argon-medium')
        self.assertEqual(before['conversationID'], after['conversationID'])
        self.assertEqual(before['messages'], after['messages'])
        self.assertEqual(after['model'], 'gemini-4-argon-medium')

    def test_http_auth_sse_and_delete(self):
        server = Server(("127.0.0.1", 0), self.g)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        base = "http://127.0.0.1:" + str(server.server_port)
        def request(path, body=None, method="GET", auth=True):
            headers = {"Authorization": "Bearer " + self.g.key} if auth else {}
            data = json.dumps(body).encode() if body is not None else None
            return urllib.request.urlopen(urllib.request.Request(base + path, data=data, headers=headers, method=method), timeout=4)
        try:
            with self.assertRaises(urllib.error.HTTPError) as error:
                request("/v1/status", auth=False)
            self.assertEqual(error.exception.code, 401)
            error.exception.close()
            with request("/v1/sessions", {}, "POST") as response:
                s = json.load(response)
            binary = bytes(range(256))
            req = urllib.request.Request(base + '/v1/sessions/' + s['id'] + '/attachments?name=fixture.bin',
                                         data=binary, headers={'Authorization':'Bearer '+self.g.key,'Content-Type':'application/octet-stream'})
            with urllib.request.urlopen(req, timeout=4) as response:
                attached = json.load(response)
            self.assertEqual(attached['size'], len(binary))
            self.assertEqual(Path(self.g.attachment(s['id'], attached['id'])['path']).read_bytes(), binary)
            with request('/v1/limits') as response:
                self.assertEqual(json.load(response)['groups'][0]['name'], 'Gemini 4 Argon')
            with request("/v1/sessions/" + s["id"] + "/messages", {"text": "test", "requestID": str(uuid.uuid4())}, "POST") as response:
                self.assertEqual(response.status, 202)
            with request("/v1/sessions/" + s["id"] + "/events") as response:
                self.assertEqual(response.headers.get_content_type(), "text/event-stream")
                lines = response.read().decode().split("\n\n")
                snapshots = [json.loads(line[6:]) for line in lines if line.startswith("data: ")]
            self.assertEqual(snapshots[-1]["messages"][-1]["text"], "你好，iPhone")
            self.assertFalse(snapshots[-1]["running"])
            with request("/v1/sessions/" + s["id"], method="DELETE") as response:
                self.assertTrue(json.load(response)["deleted"])
        finally:
            server.shutdown()
            server.server_close()
            thread.join(2)

    def test_coalesced_checkpoints_and_immediate_durable_flushes(self):
        s = self.g.create({})
        sid = s["id"]
        self.g.checkpoint_interval = 60.0
        self.g.review = type("ReviewStub", (), {"cancel": lambda self, _sid: None})()
        s["approvalMode"] = "turbo"
        self.g.save(s)

        # Prevent background subprocess from finishing immediately so we can drive events deterministically.
        release = threading.Event()
        original_run = self.g.run
        def controlled_run(run_sid, prompt):
            release.wait(timeout=5)
            with self.g.lock:
                live, _ = self.g._get_live_session_locked(run_sid)
                live["running"] = False
                live["approvals"] = []
                live["modified"] = time.time()
                self.g._save_locked(live)
                self.g.active_sessions.pop(run_sid, None)
                self.g.active.discard(run_sid)
                self.g.stopping.discard(run_sid)
        self.g.run = controlled_run

        commits = []
        self.g.db.set_trace_callback(lambda sql: commits.append(sql) if sql.strip().upper() == "COMMIT" else None)
        try:
            # 1. submit flushes atomically with requests insert.
            commits.clear()
            submitted = self.g.submit(sid, {"text": "stream test", "requestID": str(uuid.uuid4())})
            self.assertEqual(len(commits), 1)
            self.assertIn(sid, self.g.active_sessions)
            # Defensive copy check: mutating returned dict does not corrupt active buffer.
            submitted["messages"].clear()
            self.assertEqual(len(self.g.get(sid)["messages"]), 2)

            # 2. Token deltas update memory & revision without committing to SQLite.
            commits.clear()
            rev_before = self.g.get(sid)["revision"]
            for i in range(10):
                self.g.ingest(sid, {"event": "step_update", "step_update": {"step_index": 0, "step_type": "agent_response", "text_delta": f"t{i}"}})
            self.assertEqual(len(commits), 0)
            live_snapshot = self.g.get(sid)
            self.assertEqual(live_snapshot["revision"], rev_before + 10)
            self.assertEqual(live_snapshot["messages"][-1]["text"], "".join(f"t{i}" for i in range(10)))

            # 3. Checkpoint interval elapsing triggers a coalesced flush.
            self.g.active_sessions[sid]["last_flush"] -= 120.0
            self.g.ingest(sid, {"event": "step_update", "step_update": {"step_index": 0, "step_type": "agent_response", "text_delta": "!"}})
            self.assertEqual(len(commits), 1)

            # 4. approvals_changed flushes immediately.
            commits.clear()
            self.g.approvals_changed(sid, [{"id": str(uuid.uuid4()), "tool": "run_command"}])
            self.assertEqual(len(commits), 1)
            persisted = json.loads(self.g.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()[0])
            self.assertEqual(len(persisted["approvals"]), 1)

            # 5. Followups.claim flushes immediately.
            steer_id = str(uuid.uuid4())
            self.g.submit(sid, {"text": "steer now", "delivery": "steer", "requestID": steer_id})
            commits.clear()
            claimed = self.g.followups.claim(sid)
            self.assertEqual(claimed, [{"userMessage": "steer now"}])
            self.assertEqual(len(commits), 1)
            persisted = json.loads(self.g.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()[0])
            self.assertEqual(persisted["messages"][-1]["guidance"][0]["id"], steer_id)

            # 6. Token delta followed by result flushes immediately.
            commits.clear()
            self.g.ingest(sid, {"event": "step_update", "step_update": {"step_index": 0, "step_type": "agent_response", "text_delta": " more"}})
            self.assertEqual(len(commits), 0)
            self.g.ingest(sid, {"event": "result", "result": {"status": "SUCCESS", "response": "final answer"}})
            self.assertEqual(len(commits), 1)
            persisted = json.loads(self.g.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()[0])
            self.assertEqual(persisted["messages"][-1]["finalText"], "final answer")

            # 7. Token delta followed by stop flushes immediately.
            commits.clear()
            self.g.ingest(sid, {"event": "step_update", "step_update": {"step_index": 1, "step_type": "agent_response", "text_delta": "before stop"}})
            self.assertEqual(len(commits), 0)
            self.g.stop(sid)
            self.assertEqual(len(commits), 1)
            persisted = json.loads(self.g.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()[0])
            self.assertEqual(persisted["messages"][-1]["text"], "before stop")

            # 8. Turn completion flushes immediately and clears active_sessions.
            commits.clear()
            release.set()
            final = self.wait(sid)
            self.assertFalse(final["running"])
            self.assertNotIn(sid, self.g.active_sessions)
            self.assertGreaterEqual(len(commits), 1)
        finally:
            release.set()
            self.g.db.set_trace_callback(None)
            self.g.run = original_run
            self.g.review = None

    def test_inbox_excluded_from_sessions_table_and_snapshot_cached(self):
        s = self.g.create({})
        sid = s["id"]
        self.g.run = lambda _sid, _prompt: None
        self.g.submit(sid, {"text": "active turn", "requestID": str(uuid.uuid4())})
        queued_id = str(uuid.uuid4())
        self.g.submit(sid, {"text": "queued followup", "delivery": "queue", "requestID": queued_id})

        # Persisted sessions.data must NOT contain "inbox".
        raw_row = self.g.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()[0]
        persisted = json.loads(raw_row)
        self.assertNotIn("inbox", persisted)

        # Gateway.get still attaches the live inbox snapshot.
        got = self.g.get(sid)
        self.assertEqual([item["id"] for item in got["inbox"]], [queued_id])

        # Repeated Followups.snapshot calls hit cache with zero inbox SELECTs.
        inbox_selects = []
        self.g.db.set_trace_callback(lambda sql: inbox_selects.append(sql) if "FROM inbox" in sql else None)
        try:
            self.g.get(sid)
            self.g.get(sid)
            self.assertEqual(len(inbox_selects), 0)

            # Mutating inbox invalidates the snapshot cache.
            self.g.followups.change(sid, queued_id, "cancel")
            self.assertEqual(self.g.get(sid)["inbox"], [])
            self.assertGreaterEqual(len(inbox_selects), 1)
        finally:
            self.g.db.set_trace_callback(None)
            with self.g.lock:
                live, _ = self.g._get_live_session_locked(sid)
                live["running"] = False
                self.g._save_locked(live)
                self.g.active_sessions.pop(sid, None)
                self.g.active.discard(sid)
            self.g.delete(sid)
            self.assertNotIn(sid, self.g.followups._snapshot_cache)

    def test_concurrent_sse_clients_reuse_cached_payload_and_invalidate_on_change(self):
        import gateway as gateway_module
        s = self.g.create({})
        sid = s["id"]
        self.g.run = lambda _sid, _prompt: None
        self.g.submit(sid, {"text": "sse cache test", "requestID": str(uuid.uuid4())})

        dumps_calls = []
        real_dumps = gateway_module.json.dumps
        def counting_dumps(*args, **kwargs):
            dumps_calls.append(1)
            return real_dumps(*args, **kwargs)

        try:
            gateway_module.json.dumps = counting_dumps
            # Two concurrent SSE clients requesting the same revision share one serialization.
            rev1, running1, payload1 = self.g.sse_state(sid, -1)
            rev2, running2, payload2 = self.g.sse_state(sid, -1)
            self.assertTrue(running1 and running2)
            self.assertEqual(rev1, rev2)
            self.assertIs(payload1, payload2)
            self.assertEqual(len(dumps_calls), 1)
            decoded = json.loads(payload1.decode()[6:])
            self.assertIn("inbox", decoded)

            # Unchanged revision returns None payload without calling json.dumps.
            rev3, _, payload3 = self.g.sse_state(sid, rev1)
            self.assertEqual(rev3, rev1)
            self.assertIsNone(payload3)
            self.assertEqual(len(dumps_calls), 1)

            # Revision change invalidates SSE cache and re-serializes once.
            self.g.ingest(sid, {"event": "step_update", "step_update": {"step_index": 0, "step_type": "agent_response", "text_delta": "hi"}})
            rev4, _, payload4 = self.g.sse_state(sid, rev1)
            rev5, _, payload5 = self.g.sse_state(sid, rev1)
            self.assertGreater(rev4, rev1)
            self.assertIs(payload4, payload5)
            self.assertEqual(len(dumps_calls), 2)
            self.assertEqual(json.loads(payload4.decode()[6:])["messages"][-1]["text"], "hi")

            # Inbox mutation invalidates SSE cache even if read directly.
            self.g.followups.invalidate(sid)
            rev6, _, payload6 = self.g.sse_state(sid, -1)
            self.assertEqual(rev6, rev4)
            self.assertIsNotNone(payload6)
            self.assertEqual(len(dumps_calls), 3)
        finally:
            gateway_module.json.dumps = real_dumps
            with self.g.lock:
                live, _ = self.g._get_live_session_locked(sid)
                live["running"] = False
                self.g._save_locked(live)
                self.g.active_sessions.pop(sid, None)
                self.g.active.discard(sid)

    def test_session_summaries_parity_ordering_and_delete(self):
        s1 = self.g.create({})
        s2 = self.g.create({})
        s3 = self.g.create({})
        s1["modified"] = 100.0
        s1["messages"] = [{"id": "m1", "role": "user", "text": "x" * 10000}]
        s1.pop("conversationID", None)
        self.g.save(s1)
        s2["modified"] = 300.0
        s2["messages"] = [{"id": "m2", "role": "assistant", "text": "y" * 10000}]
        self.g.save(s2)
        s3["modified"] = 300.0
        s3["messages"] = [{"id": "m3", "role": "user", "text": "z"}]
        self.g.save(s3)

        summaries = self.g.session_summaries()
        expected = [{k: v for k, v in s.items() if k != "messages"} for s in self.g.sessions()]
        self.assertEqual([s["modified"] for s in summaries], [300.0, 300.0, 100.0])
        self.assertEqual({s["id"] for s in summaries[:2]}, {s2["id"], s3["id"]})
        self.assertEqual(summaries[-1]["id"], s1["id"])
        self.assertNotIn("conversationID", summaries[-1])
        self.assertEqual({s["id"]: s for s in summaries}, {s["id"]: s for s in expected})
        for s in summaries:
            self.assertNotIn("messages", s)

        # Updating modified moves the session to the top of session_summaries.
        s1["modified"] = 500.0
        self.g.save(s1)
        self.assertEqual(self.g.session_summaries()[0]["id"], s1["id"])

        # Verify GET /v1/sessions returns exact parity with session_summaries().
        server = Server(("127.0.0.1", 0), self.g)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        base = "http://127.0.0.1:" + str(server.server_port)
        try:
            req = urllib.request.Request(base + "/v1/sessions", headers={"Authorization": "Bearer " + self.g.key})
            with urllib.request.urlopen(req, timeout=4) as response:
                payload = json.load(response)["sessions"]
            self.assertEqual(payload, self.g.session_summaries())
        finally:
            server.shutdown()
            server.server_close()
            thread.join(2)

        # Deleting a session removes it from both sessions and session_summaries.
        self.g.delete(s2["id"])
        self.assertNotIn(s2["id"], [s["id"] for s in self.g.session_summaries()])
        row = self.g.db.execute("SELECT id FROM session_summaries WHERE id=?", (s2["id"],)).fetchone()
        self.assertIsNone(row)

    def test_session_summaries_backfill_on_legacy_database(self):
        legacy_dir = self.root / "legacy-db"
        legacy_dir.mkdir(mode=0o700)
        db_path = legacy_dir / "gateway.sqlite"
        idle_id = str(uuid.uuid4())
        running_id = str(uuid.uuid4())
        cid = "12345678-1234-1234-1234-123456789abc"
        idle_session = {
            "id": idle_id, "name": "Idle Legacy", "cwd": str(self.root), "model": "test-model",
            "mode": "plan", "baseModel": "test-model", "effort": "", "approvalMode": "legacy",
            "approvals": [], "additionalDirs": [], "sandbox": False, "agent": "",
            "modified": 250.0, "messages": [{"id": "u1", "role": "user", "text": "hello"}],
            "running": False, "conversationID": cid, "error": "", "revision": 2,
        }
        running_session = {
            "id": running_id, "name": "Running Legacy", "cwd": str(self.root), "model": "test-model",
            "mode": "plan", "baseModel": "test-model", "effort": "", "approvalMode": "legacy",
            "approvals": [{"id": "a1"}], "additionalDirs": [], "sandbox": False, "agent": "",
            "modified": 150.0, "messages": [{"id": "u2", "role": "user", "text": "in flight"}],
            "running": True, "error": "", "revision": 4,
        }
        conn = sqlite3.connect(db_path)
        try:
            conn.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, data TEXT NOT NULL)")
            conn.execute("INSERT INTO sessions VALUES (?, ?)", (idle_id, json.dumps(idle_session, ensure_ascii=False)))
            conn.execute("INSERT INTO sessions VALUES (?, ?)", (running_id, json.dumps(running_session, ensure_ascii=False)))
            conn.commit()
        finally:
            conn.close()

        upgraded = Gateway(legacy_dir, "k" * 48, self.g.binary, [self.root])
        try:
            summaries = upgraded.session_summaries()
            self.assertEqual([s["id"] for s in summaries], [idle_id, running_id])
            for s in summaries:
                self.assertNotIn("messages", s)
            self.assertEqual(summaries[0]["conversationID"], cid)
            self.assertFalse(summaries[1]["running"])
            self.assertEqual(summaries[1]["approvals"], [])
            self.assertIn("重启", summaries[1]["error"])
            self.assertNotIn("conversationID", summaries[1])

            # Full session row retains its messages and recovered state.
            recovered = upgraded.get(running_id)
            self.assertFalse(recovered["running"])
            self.assertEqual(recovered["messages"], running_session["messages"])
        finally:
            upgraded.db.close()

    def test_accepts_gzip_header_parsing(self):
        self.assertFalse(accepts_gzip(""))
        self.assertFalse(accepts_gzip(None))
        self.assertTrue(accepts_gzip("gzip"))
        self.assertTrue(accepts_gzip("GZIP"))
        self.assertTrue(accepts_gzip("deflate, gzip, br"))
        self.assertTrue(accepts_gzip("br, gzip;q=0.5"))
        self.assertTrue(accepts_gzip("gzip;q=1.0"))
        self.assertFalse(accepts_gzip("gzip;q=0"))
        self.assertFalse(accepts_gzip("gzip; q=0.0"))
        self.assertFalse(accepts_gzip("deflate, gzip;q=0.000, br"))
        self.assertFalse(accepts_gzip("gzip;q=invalid"))
        self.assertFalse(accepts_gzip("gzip;q=nan"))
        self.assertFalse(accepts_gzip("deflate, br"))
        self.assertFalse(accepts_gzip("gzipped"))
        self.assertFalse(accepts_gzip("*"))

    def test_http_gzip_compression_negotiation(self):
        # Populate a multi-turn session whose JSON representation is well above GZIP_MIN_BYTES.
        s = self.g.create({})
        sid = s["id"]
        for i in range(20):
            s["messages"].append({"id": f"u{i}", "role": "user", "text": f"Turn {i}: please inspect the gateway compression behavior."})
            s["messages"].append({"id": f"a{i}", "role": "assistant", "text": f"Turn {i} reply: " + ("repetitive markdown response content " * 8)})
        self.g.save(s)

        server = Server(("127.0.0.1", 0), self.g)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        base = "http://127.0.0.1:" + str(server.server_port)

        def fetch(path, method="GET", body=None, accept_encoding=None):
            headers = {"Authorization": "Bearer " + self.g.key}
            if accept_encoding is not None:
                headers["Accept-Encoding"] = accept_encoding
            data = json.dumps(body).encode() if body is not None else None
            req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
            with urllib.request.urlopen(req, timeout=4) as resp:
                return resp.status, dict(resp.headers.items()), resp.read()

        try:
            # 1. Large multi-turn session response without Accept-Encoding stays plain UTF-8 JSON.
            status, plain_headers, plain_raw = fetch(f"/v1/sessions/{sid}")
            self.assertEqual(status, 200)
            self.assertGreaterEqual(len(plain_raw), GZIP_MIN_BYTES)
            self.assertNotIn("Content-Encoding", plain_headers)
            self.assertEqual(plain_headers.get("Vary"), "Accept-Encoding")
            self.assertEqual(plain_headers.get("Content-Type"), "application/json; charset=utf-8")
            self.assertEqual(plain_headers.get("Cache-Control"), "no-store")
            self.assertEqual(int(plain_headers["Content-Length"]), len(plain_raw))
            plain_json = json.loads(plain_raw.decode("utf-8"))

            # 2. Same response with Accept-Encoding: gzip is compressed and significantly smaller.
            status, gz_headers, gz_raw = fetch(f"/v1/sessions/{sid}", accept_encoding="gzip, deflate")
            self.assertEqual(status, 200)
            self.assertEqual(gz_headers.get("Content-Encoding"), "gzip")
            self.assertEqual(gz_headers.get("Vary"), "Accept-Encoding")
            self.assertEqual(gz_headers.get("Content-Type"), "application/json; charset=utf-8")
            self.assertEqual(gz_headers.get("Cache-Control"), "no-store")
            self.assertEqual(int(gz_headers["Content-Length"]), len(gz_raw))
            self.assertLess(len(gz_raw), len(plain_raw) // 2)
            self.assertEqual(json.loads(gzip.decompress(gz_raw).decode("utf-8")), plain_json)

            # 3. Accept-Encoding omitting gzip or explicitly setting q=0 returns plain JSON.
            for header_val in ("deflate, br", "gzip;q=0", "br, gzip; q=0.0"):
                status, hdrs, raw = fetch(f"/v1/sessions/{sid}", accept_encoding=header_val)
                self.assertEqual(status, 200)
                self.assertNotIn("Content-Encoding", hdrs)
                self.assertEqual(hdrs.get("Vary"), "Accept-Encoding")
                self.assertEqual(raw, plain_raw)

            # 4. Small JSON response below GZIP_MIN_BYTES stays uncompressed even with Accept-Encoding: gzip.
            status, small_headers, small_raw = fetch("/v1/status", accept_encoding="gzip")
            self.assertEqual(status, 200)
            self.assertLess(len(small_raw), GZIP_MIN_BYTES)
            self.assertNotIn("Content-Encoding", small_headers)
            self.assertEqual(small_headers.get("Vary"), "Accept-Encoding")
            self.assertEqual(json.loads(small_raw.decode("utf-8"))["name"], "AGY")

            # 5. Incompressible payload >= GZIP_MIN_BYTES stays uncompressed if gzip does not shrink it.
            s_rand = self.g.create({})
            # Random bytes encoded as base64 can still compress slightly; mock gzip.compress to
            # deterministically verify the len(gz) < len(data) guard.
            s_rand["messages"].append({"id": "r1", "role": "user", "text": base64.b64encode(os.urandom(GZIP_MIN_BYTES)).decode("ascii")})
            self.g.save(s_rand)
            import gateway as gw_mod
            original_compress = gw_mod.gzip.compress
            try:
                gw_mod.gzip.compress = lambda data, compresslevel=6: data + b"extra"
                status, inc_headers, inc_raw = fetch(f"/v1/sessions/{s_rand['id']}", accept_encoding="gzip")
                self.assertEqual(status, 200)
                self.assertGreaterEqual(len(inc_raw), GZIP_MIN_BYTES)
                self.assertNotIn("Content-Encoding", inc_headers)
                self.assertEqual(inc_headers.get("Vary"), "Accept-Encoding")
                self.assertEqual(json.loads(inc_raw.decode("utf-8"))["id"], s_rand["id"])
            finally:
                gw_mod.gzip.compress = original_compress
        finally:
            server.shutdown()
            server.server_close()
            thread.join(2)

    def test_persist_snapshot_skips_stale_revision_out_of_order(self):
        s = self.g.create({})
        sid = s["id"]
        with self.g.lock:
            s1, _ = self.g._get_live_session_locked(sid)
            s1["name"] = "Revision One"
            snap_old = self.g._stage_save_locked(s1)
            s1["name"] = "Revision Two"
            snap_new = self.g._stage_save_locked(s1)

        self.assertGreater(snap_new["revision"], snap_old["revision"])
        # Commit newer revision first, then attempt to commit stale snapshot.
        self.assertTrue(self.g._persist_snapshot(snap_new))
        self.assertFalse(self.g._persist_snapshot(snap_old))

        with self.g._db_lock:
            persisted = json.loads(self.g.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()[0])
        self.assertEqual(persisted["name"], "Revision Two")
        self.assertEqual(persisted["revision"], snap_new["revision"])
        self.assertEqual(self.g.get(sid)["name"], "Revision Two")

    def test_read_your_own_writes_during_inflight_turn_completion(self):
        s = self.g.create({})
        sid = s["id"]
        orig_run = self.g.run
        self.g.run = lambda _sid, _prompt: None
        try:
            self.g.submit(sid, {"text": "work", "requestID": str(uuid.uuid4())})
            self.assertIn(sid, self.g.active_sessions)
            # Simulate turn completion staging the snapshot and popping active_sessions before commit finishes.
            with self.g.lock:
                live, _ = self.g._get_live_session_locked(sid)
                live["messages"][-1]["text"] = "final output"
                live["running"] = False
                live["modified"] = time.time() + 10
                snap = self.g._stage_save_locked(live)
                self.g.active_sessions.pop(sid, None)
                self.g.active.discard(sid)

            # SQLite still has running=True until _persist_snapshot commits.
            with self.g._db_lock:
                db_row = json.loads(self.g.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()[0])
            self.assertTrue(db_row["running"])

            # Concurrent readers must observe the completed state via _pending_saves.
            got = self.g.get(sid)
            self.assertFalse(got["running"])
            self.assertEqual(got["messages"][-1]["text"], "final output")

            all_sessions = {item["id"]: item for item in self.g.sessions()}
            self.assertFalse(all_sessions[sid]["running"])
            self.assertEqual(all_sessions[sid]["messages"][-1]["text"], "final output")

            summaries = {item["id"]: item for item in self.g.session_summaries()}
            self.assertFalse(summaries[sid]["running"])

            rev, running, payload = self.g.sse_state(sid, -1)
            self.assertFalse(running)
            self.assertEqual(rev, snap["revision"])
            self.assertEqual(json.loads(payload.decode()[6:])["messages"][-1]["text"], "final output")

            # After commit finishes, _pending_saves is cleared and SQLite is updated.
            self.assertTrue(self.g._persist_snapshot(snap))
            self.assertNotIn(sid, self.g._pending_saves)
            with self.g._db_lock:
                db_row_after = json.loads(self.g.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()[0])
            self.assertFalse(db_row_after["running"])
            self.assertEqual(db_row_after["messages"][-1]["text"], "final output")
        finally:
            self.g.run = orig_run

    def test_delete_prevents_inflight_snapshot_resurrection(self):
        s = self.g.create({})
        sid = s["id"]
        with self.g.lock:
            live, _ = self.g._get_live_session_locked(sid)
            live["name"] = "In-Flight Update"
            inflight_snap = self.g._stage_save_locked(live)

        # Delete happens while inflight_snap has not yet been persisted.
        self.g.delete(sid)
        self.assertNotIn(sid, self.g._pending_saves)

        # Late persistence of the in-flight snapshot must be skipped and not resurrect the session.
        self.assertFalse(self.g._persist_snapshot(inflight_snap))
        self.assertNotIn(sid, self.g._pending_saves)
        with self.g._db_lock:
            self.assertIsNone(self.g.db.execute("SELECT id FROM sessions WHERE id=?", (sid,)).fetchone())
            self.assertIsNone(self.g.db.execute("SELECT id FROM session_summaries WHERE id=?", (sid,)).fetchone())
        with self.assertRaises(Failure) as err:
            self.g.get(sid)
        self.assertEqual(err.exception.status, 404)

    def test_checkpoint_commit_error_restores_dirty_flag(self):
        s = self.g.create({})
        sid = s["id"]
        orig_run = self.g.run
        self.g.run = lambda _sid, _prompt: None
        try:
            self.g.submit(sid, {"text": "checkpoint", "requestID": str(uuid.uuid4())})
            with self.g.lock:
                self.g.active_sessions[sid]["last_flush"] -= 120.0
                live, is_active = self.g._get_live_session_locked(sid)
                live["messages"][-1]["text"] = "unsaved"
                snap = self.g._record_mutation_locked(live, is_active, force_flush=False)
                self.assertIsNotNone(snap)
                self.assertFalse(self.g.active_sessions[sid]["dirty"])

            class FailingDBProxy:
                def execute(self, *args, **kwargs):
                    raise sqlite3.OperationalError("simulated disk error")
                def commit(self):
                    raise sqlite3.OperationalError("simulated disk error")

            orig_db = self.g.db
            self.g.db = FailingDBProxy()
            try:
                with self.assertRaises(sqlite3.OperationalError):
                    self.g._persist_snapshot(snap, mark_dirty_on_error=True)
            finally:
                self.g.db = orig_db

            self.assertTrue(self.g.active_sessions[sid]["dirty"])
        finally:
            self.g.run = orig_run
            with self.g.lock:
                live, _ = self.g._get_live_session_locked(sid)
                live["running"] = False
                self.g._save_locked(live)
                self.g.active_sessions.pop(sid, None)
                self.g.active.discard(sid)


if __name__ == "__main__":
    unittest.main()
