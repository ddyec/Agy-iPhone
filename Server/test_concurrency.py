import io
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import tempfile
import threading
import time
import unittest
from unittest import mock
import urllib.request
import uuid

from approvals import ApprovalBridge
from gateway import Gateway, Server
from test_gateway import FAKE


def _current_thread_holds_lock(lock):
    """Return True if the current thread owns `lock`."""
    return bool(lock._is_owned())


class _TimedRLock:
    """Proxy around threading.RLock that records outermost hold durations."""

    def __init__(self):
        self._lock = threading.RLock()
        self._local = threading.local()
        self.holds_ms = []
        self._stats_lock = threading.Lock()

    def _depth(self):
        return getattr(self._local, "depth", 0)

    def acquire(self, blocking=True, timeout=-1):
        ok = self._lock.acquire(blocking, timeout) if timeout != -1 else self._lock.acquire(blocking)
        if ok:
            d = self._depth()
            if d == 0:
                self._local.t0 = time.perf_counter()
            self._local.depth = d + 1
        return ok

    def release(self):
        d = self._depth() - 1
        self._local.depth = d
        if d == 0:
            elapsed = (time.perf_counter() - self._local.t0) * 1000.0
            with self._stats_lock:
                self.holds_ms.append(elapsed)
        self._lock.release()

    def __enter__(self):
        self.acquire()
        return self

    def __exit__(self, exc_type, exc, tb):
        self.release()
        return False

    def _acquire_restore(self, state):
        self._lock._acquire_restore(state)

    def _release_save(self):
        return self._lock._release_save()

    def _is_owned(self):
        return self._lock._is_owned()


class ConcurrencyAndPerformanceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.profile_home = self.root / "profile-home"
        fake = self.root / "agy"
        fake.write_text(FAKE)
        fake.chmod(0o700)
        self.g = Gateway(
            self.root / "db",
            "k" * 48,
            str(fake),
            [self.root],
            profile_home=self.profile_home,
        )

    def tearDown(self):
        for sid in list(self.g.active):
            self.g.stop(sid)
        deadline = time.time() + 4
        while self.g.active and time.time() < deadline:
            time.sleep(0.02)
        self.g.hybrid.close()
        if self.g.review:
            self.g.review.close()
        if self.g.review_directory:
            self.g.review_directory.cleanup()
        self.g.db.close()
        self.tmp.cleanup()

    def _setup_cli_artifacts(self, cid, title="Live CLI Title", use_meta=True, use_db=True):
        cli_dir = self.profile_home / ".gemini/antigravity-cli"
        logs_dir = cli_dir / "brain" / cid / ".system_generated/logs"
        logs_dir.mkdir(parents=True, exist_ok=True)
        transcript = logs_dir / "transcript.jsonl"
        transcript.write_text(
            json.dumps({"type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "hi"}) + "\n"
            + json.dumps({"type": "PLANNER_RESPONSE", "step_index": 0, "thinking": "thought", "content": "hello"}) + "\n",
            encoding="utf-8",
        )
        meta_file = cli_dir / "cache/conversation_metadata.json"
        meta_file.parent.mkdir(parents=True, exist_ok=True)
        if use_meta:
            meta_file.write_text(
                json.dumps({"conversations": {cid: {"summary": {"Title": title}}}}),
                encoding="utf-8",
            )
        db_path = cli_dir / "conversation_summaries.db"
        if use_db:
            with sqlite3.connect(db_path) as cdb:
                cdb.execute(
                    "CREATE TABLE IF NOT EXISTS conversation_summaries "
                    "(conversation_id TEXT PRIMARY KEY, title TEXT)"
                )
                cdb.execute(
                    "INSERT OR REPLACE INTO conversation_summaries VALUES (?, ?)",
                    (cid, title),
                )
                cdb.commit()
        return transcript, meta_file, db_path

    def test_no_gateway_lock_held_during_io_or_subprocess(self):
        ref_file = self.root / "note.txt"
        ref_file.write_text("hello world", encoding="utf-8")
        s = self.g.create({})
        sid = s["id"]
        cid = str(uuid.uuid4())
        self._setup_cli_artifacts(cid, title="Summary DB Title", use_meta=False, use_db=True)

        observations = {}
        orig_workspace = self.g.workspace
        orig_open_file = self.g.open_file
        orig_read_transcript = self.g._read_jsonl_incremental
        orig_popen = subprocess.Popen
        orig_sqlite_connect = sqlite3.connect

        def checked_workspace(*args, **kwargs):
            observations.setdefault("workspace", []).append(not _current_thread_holds_lock(self.g.lock))
            return orig_workspace(*args, **kwargs)

        def checked_open_file(*args, **kwargs):
            observations.setdefault("open_file", []).append(not _current_thread_holds_lock(self.g.lock))
            return orig_open_file(*args, **kwargs)

        def checked_read_transcript(*args, **kwargs):
            observations.setdefault("read_transcript", []).append(not _current_thread_holds_lock(self.g.lock))
            return orig_read_transcript(*args, **kwargs)

        def checked_popen(*args, **kwargs):
            observations.setdefault("popen", []).append(not _current_thread_holds_lock(self.g.lock))
            return orig_popen(*args, **kwargs)

        def checked_connect(target, *args, **kwargs):
            if "conversation_summaries.db" in str(target):
                observations.setdefault("summaries_db", []).append(not _current_thread_holds_lock(self.g.lock))
            return orig_sqlite_connect(target, *args, **kwargs)

        with mock.patch.object(self.g, "workspace", side_effect=checked_workspace), \
             mock.patch.object(self.g, "open_file", side_effect=checked_open_file), \
             mock.patch.object(self.g, "_read_jsonl_incremental", side_effect=checked_read_transcript), \
             mock.patch("gateway.subprocess.Popen", side_effect=checked_popen), \
             mock.patch("gateway.sqlite3.connect", side_effect=checked_connect):
            self.g.submit(sid, {"text": "go", "requestID": str(uuid.uuid4()), "references": [str(ref_file)]})
            # Queue a followup with a file reference while running (exercises Followups.add -> prepare)
            self.g.submit(sid, {
                "text": "queued",
                "delivery": "queue",
                "requestID": str(uuid.uuid4()),
                "references": [str(ref_file)],
            })
            # Wait for both turns to finish
            deadline = time.time() + 10
            while (self.g.get(sid)["running"] or sid in self.g.active) and time.time() < deadline:
                time.sleep(0.02)
            # Also exercise ingest and refresh_live_transcript explicitly with our cid
            cur = self.g.get(sid)
            cur["running"] = True
            cur["conversationID"] = cid
            self.g.save(cur)
            self.g.ingest(sid, {"event": "step_update", "conversation_id": cid, "step_update": {"step_type": "agent_response", "step_index": 1, "text_delta": "x"}})
            self.g.transcript_state.pop(sid, None)
            self.g.refresh_live_transcript(sid)
            cur = self.g.get(sid)
            cur["running"] = False
            self.g.save(cur)

        for key in ("workspace", "open_file", "read_transcript", "popen", "summaries_db"):
            self.assertTrue(observations.get(key), f"Expected {key} to be called")
            self.assertTrue(all(observations[key]), f"Gateway.lock was held during {key}: {observations[key]}")

    def test_stop_during_popen_startup_terminates_child(self):
        s = self.g.create({})
        sid = s["id"]
        orig_popen = subprocess.Popen
        terminated = []
        orig_terminate = self.g.terminate

        def slow_popen(*args, **kwargs):
            proc = orig_popen(*args, **kwargs)
            # Simulate a concurrent stop() arriving while Popen was running
            with self.g.lock:
                self.g.stopping.add(sid)
            return proc

        def track_terminate(proc):
            terminated.append(proc.pid)
            return orig_terminate(proc)

        with mock.patch("gateway.subprocess.Popen", side_effect=slow_popen), \
             mock.patch.object(self.g, "terminate", side_effect=track_terminate):
            self.g.submit(sid, {"text": "slow", "requestID": str(uuid.uuid4())})
            deadline = time.time() + 5
            while (self.g.get(sid)["running"] or sid in self.g.active) and time.time() < deadline:
                time.sleep(0.02)

        self.assertTrue(terminated, "Child process should have been terminated when stopped during startup")
        self.assertIn("停止", self.g.get(sid)["error"])

    def test_title_cache_skips_redundant_json_and_sqlite_opens(self):
        cid_meta = str(uuid.uuid4())
        cid_db = str(uuid.uuid4())
        _, meta_file, db_path = self._setup_cli_artifacts(cid_meta, title="Meta Title", use_meta=True, use_db=False)
        with sqlite3.connect(db_path) as cdb:
            cdb.execute(
                "CREATE TABLE IF NOT EXISTS conversation_summaries "
                "(conversation_id TEXT PRIMARY KEY, title TEXT)"
            )
            cdb.execute("INSERT OR REPLACE INTO conversation_summaries VALUES (?, ?)", (cid_db, "DB Title"))
            cdb.commit()

        s_meta = {"id": "s1", "conversationID": cid_meta, "name": "新会话", "messages": []}
        s_db = {"id": "s2", "conversationID": cid_db, "name": "新会话", "messages": []}

        orig_loads = json.loads
        orig_connect = sqlite3.connect
        meta_parses = 0
        db_opens = 0

        def count_loads(text, *args, **kwargs):
            nonlocal meta_parses
            if isinstance(text, str) and '"conversations"' in text:
                meta_parses += 1
            return orig_loads(text, *args, **kwargs)

        def count_connect(target, *args, **kwargs):
            nonlocal db_opens
            if "conversation_summaries.db" in str(target):
                db_opens += 1
            return orig_connect(target, *args, **kwargs)

        with mock.patch("gateway.json.loads", side_effect=count_loads), \
             mock.patch("gateway.sqlite3.connect", side_effect=count_connect):
            for _ in range(10):
                self.g.sync_conversation_title(s_meta)
                self.g.sync_conversation_title(s_db)

            self.assertEqual(s_meta["name"], "Meta Title")
            self.assertEqual(s_db["name"], "DB Title")
            self.assertEqual(meta_parses, 1, "conversation_metadata.json should be parsed only once when unchanged")
            self.assertEqual(db_opens, 1, "conversation_summaries.db should be opened only once when cached")

            # Mutate conversation_metadata.json (different size & mtime) and verify cache refreshes
            meta_file.write_text(
                json.dumps({"conversations": {cid_meta: {"summary": {"Title": "Updated Meta Title"}}}}),
                encoding="utf-8",
            )
            self.g.sync_conversation_title(s_meta)
            self.assertEqual(s_meta["name"], "Updated Meta Title")
            self.assertEqual(meta_parses, 2)

            # Mutate conversation_summaries.db and verify updated DB title is picked up (not stuck on stale cache)
            with orig_connect(db_path) as cdb:
                cdb.execute("UPDATE conversation_summaries SET title=? WHERE conversation_id=?", ("Updated DB Title", cid_db))
                cdb.commit()
            st = db_path.stat()
            os.utime(db_path, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000))
            self.g.sync_conversation_title(s_db)
            self.assertEqual(s_db["name"], "Updated DB Title")
            self.assertEqual(db_opens, 2)

    def test_dispatch_next_fast_completion_does_not_stick_running(self):
        """A queued followup whose turn finishes before dispatch_next resumes must end as 'done' and dispatch the next item."""
        s = self.g.create({})
        sid = s["id"]
        orig_run = self.g.run

        def instant_run(run_sid, prompt):
            with self.g.lock:
                live, _ = self.g._get_live_session_locked(run_sid)
                live["messages"][-1]["text"] = "done:" + prompt
                live["messages"][-1]["finalText"] = "done:" + prompt
                live["running"] = False
                live["modified"] = time.time()
                self.g._save_locked(live)
                self.g.active_sessions.pop(run_sid, None)
                self.g.active.discard(run_sid)
                self.g.stopping.discard(run_sid)
            self.g.followups.finished(run_sid, True)

        self.g.run = instant_run
        try:
            # Hold active turn briefly so we can enqueue two followups.
            with self.g.lock:
                live, _ = self.g._get_live_session_locked(sid)
                live["running"] = True
                self.g._save_locked(live)
                self.g.active.add(sid)
            id1 = str(uuid.uuid4())
            id2 = str(uuid.uuid4())
            self.g.submit(sid, {"text": "queued-1", "delivery": "queue", "requestID": id1})
            self.g.submit(sid, {"text": "queued-2", "delivery": "queue", "requestID": id2})
            with self.g.lock:
                live, _ = self.g._get_live_session_locked(sid)
                live["running"] = False
                self.g._save_locked(live)
                self.g.active.discard(sid)
            self.g.followups.finished(sid, True)

            deadline = time.time() + 5
            while time.time() < deadline:
                items = {v["id"]: v["status"] for v in self.g.followups.items(sid)}
                if items.get(id1) == "done" and items.get(id2) == "done" and not self.g.get(sid)["running"]:
                    break
                time.sleep(0.01)
            items = {v["id"]: v["status"] for v in self.g.followups.items(sid)}
            self.assertEqual(items.get(id1), "done")
            self.assertEqual(items.get(id2), "done")
        finally:
            self.g.run = orig_run

    def test_sse_wakes_immediately_on_save_without_300ms_sleep(self):
        s = self.g.create({})
        sid = s["id"]
        s["running"] = True
        self.g.save(s)
        initial_rev = s["revision"]

        server = Server(("127.0.0.1", 0), self.g)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        url = f"http://127.0.0.1:{server.server_port}/v1/sessions/{sid}/events?since_revision={initial_rev}"
        req = urllib.request.Request(url, headers={"Authorization": "Bearer " + self.g.key})

        received = []
        ready = threading.Event()

        def reader():
            with urllib.request.urlopen(req, timeout=5) as resp:
                ready.set()
                for raw in resp:
                    line = raw.decode("utf-8").strip()
                    if line.startswith("data: "):
                        received.append((time.perf_counter(), json.loads(line[6:])))

        t = threading.Thread(target=reader, daemon=True)
        t.start()
        self.assertTrue(ready.wait(2))
        time.sleep(0.05)  # Let Handler.events enter revision_cond.wait()

        t_save = time.perf_counter()
        s = self.g.get(sid)
        s["name"] = "Instant Push"
        self.g.save(s)

        # Wait for first event
        deadline = time.time() + 2
        while not received and time.time() < deadline:
            time.sleep(0.002)
        self.assertTrue(received, "SSE client did not receive pushed revision")
        latency_ms = (received[0][0] - t_save) * 1000.0
        self.assertLess(latency_ms, 150.0, f"SSE wakeup took {latency_ms:.1f} ms (expected < 150 ms)")
        self.assertEqual(received[0][1]["name"], "Instant Push")

        # Mark running=False and verify SSE stream closes promptly
        t_stop = time.perf_counter()
        s = self.g.get(sid)
        s["running"] = False
        self.g.save(s)
        t.join(2)
        self.assertFalse(t.is_alive(), "SSE stream did not close when running became False")
        self.assertLess((time.perf_counter() - t_stop) * 1000.0, 200.0)
        server.shutdown()
        server.server_close()

    def test_hybrid_condition_wakeup_and_no_nested_lock(self):
        s = self.g.create({})
        sid = s["id"]
        s["running"] = True
        s["messages"] = [{"id": "a1", "role": "assistant", "text": ""}]
        self.g.save(s)
        device = str(uuid.uuid4())
        self.g.hybrid.register(sid, {"deviceID": device, "platform": "macos", "architecture": "x86_64", "tools": ["swift"]})
        token, _ = self.g.hybrid.begin(sid, None)
        pkg = self.g.upload(sid, "app.zip", "application/zip", io.BytesIO(b"PK\x05\x06"), 4)

        result = {}

        def run_tool():
            result["val"] = self.g.hybrid.tool(token, "build", {"command": "swift build", "artifacts": ["app.zip"]})
            result["t_done"] = time.perf_counter()

        t = threading.Thread(target=run_tool, daemon=True)
        t.start()
        deadline = time.monotonic() + 2
        dispatch = None
        while time.monotonic() < deadline:
            dispatch = self.g.hybrid.poll(device)
            if dispatch["job"]:
                break
            time.sleep(0.005)
        self.assertIsNotNone(dispatch["job"])

        # Verify HybridBroker.lock is NOT held when HybridBroker.update calls gateway.attachment or gateway.save
        hybrid_lock_free = []
        orig_attachment = self.g.attachment
        orig_save = self.g.save

        def checked_attachment(*args, **kwargs):
            hybrid_lock_free.append(not _current_thread_holds_lock(self.g.hybrid.lock))
            return orig_attachment(*args, **kwargs)

        def checked_save(*args, **kwargs):
            hybrid_lock_free.append(not _current_thread_holds_lock(self.g.hybrid.lock))
            return orig_save(*args, **kwargs)

        time.sleep(0.03)
        with mock.patch.object(self.g, "attachment", side_effect=checked_attachment), \
             mock.patch.object(self.g, "save", side_effect=checked_save):
            t_update = time.perf_counter()
            self.g.hybrid.update(
                dispatch["job"]["id"],
                {"lease": dispatch["lease"], "complete": True, "result": {"exitCode": 0, "attachments": [pkg["id"]]}},
            )
        t.join(2)
        self.assertFalse(t.is_alive())
        wake_ms = (result["t_done"] - t_update) * 1000.0
        self.assertLess(wake_ms, 100.0, f"HybridBroker.tool woke in {wake_ms:.1f} ms (expected < 100 ms)")
        self.assertTrue(hybrid_lock_free)
        self.assertTrue(all(hybrid_lock_free), f"HybridBroker.lock was held across Gateway call: {hybrid_lock_free}")

    def test_approval_bridge_releases_lock_during_steering_callbacks(self):
        lock_free = []
        sock_path = self.root / "steering-test.sock"

        def pre_inv(sid):
            lock_free.append(not _current_thread_holds_lock(bridge.lock))
            return [{"systemMessage": {"systemMessage": "ctx"}}]

        def guidance(sid):
            lock_free.append(not _current_thread_holds_lock(bridge.lock))
            return [{"userMessage": "steer"}]

        bridge = ApprovalBridge(sock_path, lambda sid, recs: None, guidance=guidance, pre_invocation=pre_inv)
        try:
            token = bridge.begin("sess-1")
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
                client.connect(str(sock_path))
                payload = json.dumps({"operation": "steering", "event": "PreInvocation", "token": token}) + "\n"
                client.sendall(payload.encode())
                reply = json.loads(client.recv(65536).decode())
            self.assertEqual(len(reply["injectSteps"]), 2)
            self.assertEqual(lock_free, [True, True])
        finally:
            bridge.close()

    def test_benchmark_201_event_streaming_turn_and_concurrent_requests(self):
        """Regression benchmark: 201-event turn with concurrent GET /v1/sessions and approval requests."""
        timed_lock = _TimedRLock()
        self.g.lock = timed_lock
        self.g.revision_cond = threading.Condition(timed_lock)

        s = self.g.create({})
        sid = s["id"]
        cid = str(uuid.uuid4())
        s["running"] = True
        s["conversationID"] = cid
        s["messages"] = [
            {"id": "u1", "role": "user", "text": "benchmark"},
            {"id": "a1", "role": "assistant", "text": "", "tools": [], "steps": []},
        ]
        self.g.save(s)
        transcript, _, _ = self._setup_cli_artifacts(cid, title="Benchmark Title", use_meta=True, use_db=True)

        # Register an active approval request on another session to test concurrent approval latency
        s2 = self.g.create({})
        sid2 = s2["id"]
        approval_token = self.g.review.begin(sid2)
        approval_result = []
        approval_ready = threading.Event()
        orig_changed = self.g.approvals_changed

        def on_changed(target_sid, recs):
            orig_changed(target_sid, recs)
            if target_sid == sid2 and recs:
                approval_ready.set()

        self.g.review.changed = on_changed

        def wait_approval():
            approval_result.append(self.g.review.wait(approval_token, {"toolCall": {"name": "run_command", "args": {"cmd": "echo hi"}}}))

        server = Server(("127.0.0.1", 0), self.g)
        srv_thread = threading.Thread(target=server.serve_forever, daemon=True)
        srv_thread.start()
        base = f"http://127.0.0.1:{server.server_port}"

        def http_json(path, body=None, method="GET"):
            headers = {"Authorization": "Bearer " + self.g.key}
            data = json.dumps(body).encode() if body is not None else None
            req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
            t0 = time.perf_counter()
            with urllib.request.urlopen(req, timeout=5) as resp:
                payload = json.load(resp)
            return (time.perf_counter() - t0) * 1000.0, payload

        try:
            # Clear lock stats before the 201-event turn
            timed_lock.holds_ms.clear()

            # Simulate concurrent GET /v1/sessions and approval during 201-event ingest
            stop_polling = threading.Event()
            session_latencies_ms = []

            def concurrent_sessions_reader():
                while not stop_polling.is_set():
                    ms, _ = http_json("/v1/sessions")
                    session_latencies_ms.append(ms)
                    time.sleep(0.005)

            reader_t = threading.Thread(target=concurrent_sessions_reader, daemon=True)
            reader_t.start()

            approval_t = threading.Thread(target=wait_approval, daemon=True)
            approval_t.start()
            self.assertTrue(approval_ready.wait(2))
            rid = self.g.get(sid2)["approvals"][0]["id"]

            approval_latency_ms = None
            t_start = time.perf_counter()
            for i in range(200):
                self.g.ingest(sid, {
                    "event": "step_update",
                    "conversation_id": cid,
                    "step_update": {"step_type": "agent_response", "step_index": 0, "text_delta": f"chunk-{i} "},
                })
                if i == 100:
                    approval_latency_ms, _ = http_json(
                        f"/v1/sessions/{sid2}/approvals/{rid}",
                        {"decision": "allow"},
                        method="POST",
                    )
            self.g.ingest(sid, {
                "event": "result",
                "conversation_id": cid,
                "result": {"status": "SUCCESS", "response": "done"},
            })
            total_turn_ms = (time.perf_counter() - t_start) * 1000.0
            stop_polling.set()
            reader_t.join(2)
            approval_t.join(2)

            holds = sorted(timed_lock.holds_ms)
            total_lock_ms = sum(holds)
            p95_lock_ms = holds[int(len(holds) * 0.95)] if holds else 0.0
            p95_sessions_ms = sorted(session_latencies_ms)[int(len(session_latencies_ms) * 0.95)] if session_latencies_ms else 0.0

            print(
                f"\n[benchmark 201-event turn] total_turn={total_turn_ms:.1f}ms "
                f"total_lock_hold={total_lock_ms:.1f}ms p95_lock_hold={p95_lock_ms:.2f}ms "
                f"sessions_p95={p95_sessions_ms:.2f}ms approval={approval_latency_ms:.2f}ms "
                f"lock_acquisitions={len(holds)}"
            )

            self.assertEqual(approval_result, ["allow"])
            self.assertIsNotNone(approval_latency_ms)
            # Sharply lower than the 1,245.2 ms baseline
            self.assertLess(total_lock_ms, 500.0, f"Total Gateway.lock hold time too high: {total_lock_ms:.1f} ms")
            self.assertLess(approval_latency_ms, 100.0, f"Approval latency too high: {approval_latency_ms:.1f} ms")
            self.assertLess(p95_sessions_ms, 100.0, f"GET /v1/sessions p95 too high: {p95_sessions_ms:.1f} ms")
        finally:
            self.g.review.finish(approval_token)
            server.shutdown()
            server.server_close()

    def test_conditional_poll_concurrent_mutation_and_deletion_during_offlock_sync(self):
        import copy
        from gateway import Failure

        s = self.g.create({})
        sid = s["id"]
        cid = str(uuid.uuid4())
        s["running"] = True
        s["conversationID"] = cid
        s["messages"] = [
            {"id": "u1", "role": "user", "text": "hi"},
            {"id": "a1", "role": "assistant", "text": "", "steps": [], "tools": []},
        ]
        with self.g.lock:
            self.g.active_sessions[sid] = {"session": copy.deepcopy(s), "dirty": False, "last_flush": time.monotonic()}
            self.g._save_locked(self.g.active_sessions[sid]["session"])
            rev0 = self.g.active_sessions[sid]["session"]["revision"]

        # Concurrent mutation while lock is released during _prepare_transcript_sync must return updated session, never stale 304
        def mutate_during_sync(target_sid, target_cid):
            with self.g.lock:
                live = self.g.active_sessions[target_sid]["session"]
                live["name"] = "Mutated Concurrently"
                self.g._record_mutation_locked(live, True, force_flush=False)
            return None

        with mock.patch.object(self.g, "_prepare_transcript_sync", side_effect=mutate_during_sync):
            result = self.g.refresh_live_transcript(sid, since_revision=rev0)
        self.assertIsNotNone(result)
        self.assertEqual(result["name"], "Mutated Concurrently")
        self.assertGreater(result["revision"], rev0)
        rev1 = result["revision"]

        # Concurrent deletion while lock is released during _prepare_transcript_sync must raise 404, never stale 304
        def delete_during_sync(target_sid, target_cid):
            with self.g.lock:
                live = self.g.active_sessions[target_sid]["session"]
                live["running"] = False
                self.g._save_locked(live)
            self.g.delete(target_sid)
            return None

        with mock.patch.object(self.g, "_prepare_transcript_sync", side_effect=delete_during_sync):
            with self.assertRaises(Failure) as err:
                self.g.refresh_live_transcript(sid, since_revision=rev1)
        self.assertEqual(err.exception.status, 404)

    def test_metadata_callers_use_summary_without_full_load_or_deepcopy(self):
        import copy

        sample = self.root / "meta-check.txt"
        sample.write_text("hello", encoding="utf-8")
        s = self.g.create({"cwd": str(self.root), "approvalMode": "turbo"})
        sid = s["id"]
        s["messages"] = [
            {"id": f"m{i}", "role": "user" if i % 2 == 0 else "assistant", "text": "x" * 200}
            for i in range(10)
        ]
        self.g.save(s)

        # Idle session: metadata-only callers must not call _load_session_locked or copy.deepcopy
        with mock.patch.object(self.g, "_load_session_locked", side_effect=AssertionError("idle metadata caller loaded full session")), \
             mock.patch("gateway.copy.deepcopy", side_effect=AssertionError("idle metadata caller deep-copied session")):
            self.g.list_files(sid)
            stream, _, _ = self.g.open_file(sid, str(sample))
            with stream:
                self.assertEqual(stream.read(), b"hello")
            snap, _, _ = self.g.project_snapshot(sid)
            snap.close()
            self.g.upload(sid, "u.txt", "text/plain", io.BytesIO(b"abc"), 3)
            self.g.followups.prepare(sid, {"text": "follow up", "references": [str(sample)]})
            self.g.followups.dispatch_next(sid)

        # Active session: metadata-only callers must not call _load_session_locked or copy.deepcopy
        active_session = self.g.get(sid)
        active_session["running"] = True
        with self.g.lock:
            self.g.active_sessions[sid] = {"session": copy.deepcopy(active_session), "dirty": False, "last_flush": time.monotonic()}
            self.g._save_locked(self.g.active_sessions[sid]["session"])
        with mock.patch.object(self.g, "_load_session_locked", side_effect=AssertionError("active metadata caller loaded full session")), \
             mock.patch("gateway.copy.deepcopy", side_effect=AssertionError("active metadata caller deep-copied session")):
            self.g.list_files(sid)
            stream, _, _ = self.g.open_file(sid, str(sample))
            with stream:
                self.assertEqual(stream.read(), b"hello")
            self.g.upload(sid, "u2.txt", "text/plain", io.BytesIO(b"def"), 3)
            self.g.followups.prepare(sid, {"text": "steer", "references": [str(sample)]})
            self.g.followups.dispatch_next(sid)

        # Delete on idle session also uses summary lookup without full session load
        with self.g.lock:
            live = self.g.active_sessions[sid]["session"]
            live["running"] = False
            self.g._save_locked(live)
        with mock.patch.object(self.g, "_load_session_locked", side_effect=AssertionError("delete loaded full session")), \
             mock.patch("gateway.copy.deepcopy", side_effect=AssertionError("delete deep-copied session")):
            self.g.delete(sid)


if __name__ == "__main__":
    unittest.main()
