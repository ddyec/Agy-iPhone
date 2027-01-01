import copy, io, json, os, shlex, socket, subprocess, sys, tempfile, threading, time, unittest, uuid
from pathlib import Path
from unittest import mock
import device_mcp
from gateway import Gateway, Failure
from hybrid import HybridBroker, HybridError
from test_gateway import FAKE


class HybridTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        fake = self.root / 'agy'
        fake.write_text(FAKE)
        fake.chmod(0o700)
        self.g = Gateway(self.root / 'db', 'k' * 48, str(fake), [self.root])
        self.b = self.g.hybrid
        self.sid = self.g.create({})['id']
        s = self.g.get(self.sid)
        s['approvalMode'] = 'turbo'
        self.g.save(s)
        self.device = str(uuid.uuid4())
        self.b.register(self.sid, {'deviceID': self.device, 'platform': 'macos', 'architecture': 'x86_64', 'tools': ['swift', 'clang']})
        self.token, self.context = self.b.begin(self.sid, None)

    def tearDown(self):
        self.b.close()
        self.g.db.close()
        self.tmp.cleanup()

    def start_build(self, args=None):
        result = {}
        def build():
            try:
                result['value'] = self.b.tool(self.token, 'build', args or {'command': 'swift build', 'artifacts': ['output.zip']})
            except Exception as e:
                result['error'] = e
        t = threading.Thread(target=build)
        t.start()
        deadline = time.monotonic() + 2
        while not self.b.jobs and t.is_alive() and time.monotonic() < deadline:
            time.sleep(.01)
        return t, result

    def test_device_discovery_scoped_to_conversation_and_expiry(self):
        (self.root / 'Package.swift').write_text('// swift')
        self.assertIn('macos', self.b.tool(self.token, 'inspect', {})['projectHints'])
        self.assertEqual(len(self.b.inspect(self.sid)['devices']), 1)
        other = self.g.create({})['id']
        self.assertFalse(self.b.inspect(other)['devices'])
        self.b.devices[(self.sid, self.device)]['seen'] -= 20
        with self.assertRaises(HybridError):
            self.b.tool(self.token, 'build', {'command': 'swift build'})

    def test_job_claim_once_results_and_artifacts_return_to_assistant(self):
        s = self.g.get(self.sid)
        s['running'] = True
        s['messages'] = [{'id': 'assistant', 'role': 'assistant', 'text': ''}]
        self.g.save(s)
        t, result = self.start_build()
        dispatch = self.b.poll(self.device)
        job = dispatch['job']
        self.assertIsNotNone(job)
        self.assertIsNone(self.b.poll(self.device)['job'])
        self.b.authorize_snapshot(self.sid, job['id'], dispatch['lease'])
        with self.assertRaises(Failure):
            self.g.project_snapshot(self.sid)
        stream, _, _ = self.g.project_snapshot(self.sid, allow_running=True)
        stream.close()
        pkg = self.g.upload(self.sid, 'output.zip', 'application/zip', io.BytesIO(b'PK\x05\x06'), 4)
        log = self.g.upload(self.sid, 'build.log', 'text/plain', io.BytesIO(b'actual log'), 10)
        self.b.update(job['id'], {'lease': dispatch['lease'], 'complete': True, 'result': {'exitCode': 0, 'attachments': [pkg['id'], log['id']]}})
        t.join(2)
        self.assertFalse(t.is_alive())
        self.assertEqual(result['value']['result']['exitCode'], 0)
        attached_names = [item['name'] for item in self.g.get(self.sid)['messages'][-1]['attachments']]
        self.assertEqual(attached_names, ['output.zip'])
        with self.assertRaises(HybridError):
            self.b.update(job['id'], {'lease': dispatch['lease'], 'complete': True})

    def test_expired_lease_is_never_requeued_or_replayed(self):
        t, result = self.start_build()
        d = self.b.poll(self.device)
        self.b.jobs[d['job']['id']]['_lease'] = 0
        t.join(2)
        self.assertEqual(result['value']['state'], 'failed')
        self.assertIsNone(self.b.poll(self.device)['job'])
        with self.assertRaises(HybridError):
            self.b.update(d['job']['id'], {'lease': d['lease']})

    def test_stop_invalidates_turn_snapshot_and_pending_command(self):
        t, result = self.start_build()
        d = self.b.poll(self.device)
        self.b.cancel(self.sid)
        t.join(2)
        self.assertEqual(result['value']['state'], 'cancelled')
        self.assertFalse(self.context.exists())
        with self.assertRaises(HybridError):
            self.b.authorize_snapshot(self.sid, d['job']['id'], d['lease'])
        with self.assertRaises(HybridError):
            self.b.tool(self.token, 'inspect', {})

    def test_poll_heartbeat_registers_wildcard_device_and_rejects_bad_toolchains(self):
        win_device = str(uuid.uuid4())
        self.b.poll(win_device, {'platform': 'windows', 'architecture': 'x86_64', 'tools': ['dotnet', 'powershell']})
        other = self.g.create({})['id']
        devices = self.b.inspect(other)['devices']
        self.assertTrue(any(d['deviceID'] == win_device and d['platform'] == 'windows' for d in devices))
        with self.assertRaises(HybridError):
            self.b.register(other, {'deviceID': str(uuid.uuid4()), 'platform': 'linux', 'architecture': 'x86_64', 'tools': ['dotnet']})
        with self.assertRaises(HybridError):
            self.b.register(other, {'deviceID': str(uuid.uuid4()), 'platform': 'windows', 'architecture': 'x86_64', 'tools': ['bad-tool']})

    def test_paths_lease_and_attachment_ownership(self):
        bad_paths = [
            '../secret',
            '/etc/passwd',
            '~/.ssh',
            'a/../../secret',
            'a\\b',
            'C:/temp',
            'C:/Users/victim/canary.dat',
            'c:/windows/win.ini',
            'C:drive-relative.dat',
            'file.txt:stream',
        ]
        for path in bad_paths:
            with self.assertRaisesRegex(HybridError, 'Paths must be project-relative without parent traversal'):
                self.b.tool(self.token, 'build', {'command': 'true', 'subdirectory': path, 'artifacts': []})
            with self.assertRaisesRegex(HybridError, 'Paths must be project-relative without parent traversal'):
                self.b.tool(self.token, 'build', {'command': 'true', 'subdirectory': '.', 'artifacts': [path]})
        t, result = self.start_build()
        d = self.b.poll(self.device)
        with self.assertRaises(HybridError):
            self.b.update(d['job']['id'], {'lease': 'wrong'})
        with self.assertRaises(HybridError):
            self.b.authorize_snapshot(str(uuid.uuid4()), d['job']['id'], d['lease'])
        other = self.g.create({})['id']
        a = self.g.upload(other, 'other.log', 'text/plain', io.BytesIO(b'x'), 1)
        with self.assertRaises(Failure):
            self.b.update(d['job']['id'], {'lease': d['lease'], 'complete': True, 'result': {'attachments': [a['id']]}})
        self.b.cancel(self.sid)
        t.join(2)

    def test_native_terminal_helper_round_trip_without_model(self):
        p = subprocess.run([sys.executable, str(Path(__file__).with_name('device_tool.py')), '--context', str(self.context), 'inspect'], capture_output=True, text=True, timeout=3)
        self.assertEqual(p.returncode, 0)
        self.assertEqual(json.loads(p.stdout)['devices'][0]['architecture'], 'x86_64')
        self.b.finish(self.token)
        p = subprocess.run([sys.executable, str(Path(__file__).with_name('device_tool.py')), '--context', str(self.context), 'inspect'], capture_output=True, text=True, timeout=3)
        self.assertNotEqual(p.returncode, 0)

    def test_gateway_agent_invokes_build_tool_and_receives_actual_result(self):
        from approvals import ApprovalBridge
        self.g.review = ApprovalBridge(self.root / 'review.sock', self.g.approvals_changed)
        fake = self.root / 'tool-agent'
        fake.write_text("""#!/usr/bin/env python3
import json,sys,shlex,subprocess
prompt=json.loads(sys.stdin.readline())["message"]["content"]
helper=prompt.split("first inspect with: ",1)[1].split(" inspect",1)[0]
cap=json.loads(subprocess.check_output(shlex.split(helper)+["inspect"]))
assert cap["devices"][0]["architecture"]=="x86_64"
result=json.loads(subprocess.check_output(shlex.split(helper)+["build","--command","printf actual-ai-tool-result","--artifact","output.zip"]))
assert result["result"]["exitCode"]==0
print(json.dumps({"event":"result","result":{"status":"SUCCESS","response":result["result"]["log"]}}),flush=True)
""")
        fake.chmod(0o700)
        self.g.binary = str(fake)
        try:
            self.g.submit(self.sid, {'text': 'build the Apple target', 'requestID': str(uuid.uuid4())})
            deadline = time.monotonic() + 5
            dispatch = None
            while time.monotonic() < deadline:
                dispatch = self.b.poll(self.device)
                if dispatch['job']:
                    break
                time.sleep(.02)
            self.assertIsNotNone(dispatch['job'])
            output = subprocess.check_output(['/bin/sh', '-c', dispatch['job']['command']], cwd=self.root, text=True)
            self.b.update(dispatch['job']['id'], {'lease': dispatch['lease'], 'complete': True, 'result': {'exitCode': 0, 'log': output, 'attachments': []}})
            while self.g.get(self.sid)['running'] and time.monotonic() < deadline:
                time.sleep(.02)
            self.assertFalse(self.g.get(self.sid)['running'])
            self.assertEqual(self.g.get(self.sid)['messages'][-1]['text'], 'actual-ai-tool-result')
        finally:
            self.g.stop(self.sid)
            deadline = time.monotonic() + 2
            while self.sid in self.g.active and time.monotonic() < deadline:
                time.sleep(.02)
            self.g.review.close()
            self.g.review = None

    def _make_profiled_gateway(self, binary=None):
        profile_home = self.root / f'profile-{uuid.uuid4().hex[:8]}'
        profile_home.mkdir(mode=0o700)
        db_dir = self.root / f'db-{uuid.uuid4().hex[:8]}'
        gw = Gateway(db_dir, 'k' * 48, binary or self.g.binary, [self.root], profile_home=profile_home)
        return gw, profile_home

    def _close_gateway(self, gw):
        for sid in list(gw.active):
            gw.stop(sid)
        deadline = time.monotonic() + 3
        while gw.active and time.monotonic() < deadline:
            time.sleep(0.02)
        gw.hybrid.close()
        if gw.review:
            gw.review.close()
        if gw.review_directory:
            gw.review_directory.cleanup()
        gw.db.close()

    @staticmethod
    def _socket_call(ctx_file, operation, arguments):
        ctx = json.loads(Path(ctx_file).read_text(encoding='utf-8'))
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(5)
            sock.connect(ctx['socket'])
            payload = {'token': ctx['token'], 'operation': operation, 'arguments': arguments}
            sock.sendall(json.dumps(payload).encode('utf-8') + b'\n')
            with sock.makefile('rb') as stream:
                return json.loads(stream.readline(256 * 1024))

    @staticmethod
    def _approve_tool_call(review, sid, run_token, tool_name, tool_args):
        decision = []
        t = threading.Thread(
            target=lambda: decision.append(
                review.wait(run_token, {'toolCall': {'name': tool_name, 'args': tool_args}})
            ),
            daemon=True,
        )
        t.start()
        deadline = time.monotonic() + 2
        rid = None
        while time.monotonic() < deadline:
            with review.lock:
                for req_id, req in review.requests.items():
                    if req['record']['sessionID'] == sid and req['decision'] is None:
                        rid = req_id
                        break
            if rid:
                break
            time.sleep(0.005)
        assert rid is not None, 'Expected pending ApprovalBridge request'
        review.answer(sid, rid, 'allow')
        t.join(2)
        assert decision == ['allow'], f'Expected allow decision, got {decision}'

    def test_direct_socket_build_blocked_without_grant_in_non_turbo_modes(self):
        gw, _ = self._make_profiled_gateway()
        try:
            for mode in ('review', 'proceed-in-sandbox', 'strict'):
                with self.subTest(approvalMode=mode):
                    sid = gw.create({'cwd': str(self.root), 'approvalMode': mode})['id']
                    device_id = str(uuid.uuid4())
                    gw.hybrid.register(sid, {'deviceID': device_id, 'platform': 'macos', 'architecture': 'x86_64', 'tools': ['swift', 'clang']})
                    run_token = gw.review.begin(sid)
                    build_token, ctx_file = gw.hybrid.begin(sid, run_token)
                    try:
                        # Inspect must still work without a build grant
                        inspect_res = self._socket_call(ctx_file, 'inspect', {})
                        self.assertEqual(inspect_res['devices'][0]['deviceID'], device_id)

                        # Direct socket build without prior ApprovalBridge grant must fail closed
                        unapproved = self._socket_call(
                            ctx_file,
                            'build',
                            {'command': 'echo HYBRID_APPROVAL_BYPASS_CANARY', 'subdirectory': '.', 'artifacts': []},
                        )
                        self.assertIn('error', unapproved)
                        self.assertIsNone(gw.hybrid.poll(device_id)['job'])

                        # Explicit ApprovalBridge approval for connected_device_build grants exact normalized build once
                        self._approve_tool_call(
                            gw.review,
                            sid,
                            run_token,
                            'agy-connected-devices:connected_device_build',
                            {'command': 'echo HYBRID_APPROVED', 'subdirectory': './app/', 'artifacts': ['./dist/out.zip']},
                        )

                        # Swapping command, subdirectory, or artifacts must be rejected without consuming the grant
                        for tampered in (
                            {'command': 'echo TAMPERED', 'subdirectory': 'app', 'artifacts': ['dist/out.zip']},
                            {'command': 'echo HYBRID_APPROVED', 'subdirectory': 'other', 'artifacts': ['dist/out.zip']},
                            {'command': 'echo HYBRID_APPROVED', 'subdirectory': 'app', 'artifacts': ['dist/evil.zip']},
                        ):
                            res = self._socket_call(ctx_file, 'build', tampered)
                            self.assertIn('error', res)
                            self.assertIsNone(gw.hybrid.poll(device_id)['job'])

                        # Exact matching normalized build succeeds with zero extra ApprovalBridge prompts
                        holder = {}
                        t = threading.Thread(
                            target=lambda: holder.setdefault(
                                'res',
                                self._socket_call(
                                    ctx_file,
                                    'build',
                                    {'command': 'echo HYBRID_APPROVED', 'subdirectory': 'app', 'artifacts': ['dist/out.zip']},
                                ),
                            ),
                            daemon=True,
                        )
                        t.start()
                        deadline = time.monotonic() + 2
                        dispatch = None
                        while time.monotonic() < deadline:
                            dispatch = gw.hybrid.poll(device_id)
                            if dispatch['job']:
                                break
                            time.sleep(0.01)
                        self.assertIsNotNone(dispatch['job'])
                        self.assertEqual(dispatch['job']['command'], 'echo HYBRID_APPROVED')
                        self.assertEqual(dispatch['job']['subdirectory'], 'app')
                        self.assertEqual(dispatch['job']['artifacts'], ['dist/out.zip'])
                        with gw.review.lock:
                            self.assertEqual(gw.review.requests, {})
                        gw.hybrid.update(
                            dispatch['job']['id'],
                            {'lease': dispatch['lease'], 'complete': True, 'result': {'exitCode': 0, 'log': 'ok', 'attachments': []}},
                        )
                        t.join(2)
                        self.assertFalse(t.is_alive())
                        self.assertEqual(holder['res']['result']['exitCode'], 0)

                        # Single-use grant is consumed; replaying the same build fails closed
                        replay = self._socket_call(
                            ctx_file,
                            'build',
                            {'command': 'echo HYBRID_APPROVED', 'subdirectory': 'app', 'artifacts': ['dist/out.zip']},
                        )
                        self.assertIn('error', replay)
                        self.assertIsNone(gw.hybrid.poll(device_id)['job'])
                    finally:
                        gw.hybrid.finish(build_token)
                        gw.review.finish(run_token)
        finally:
            self._close_gateway(gw)

    def test_run_command_device_tool_approval_grant_and_shell_chaining_rejected(self):
        gw, _ = self._make_profiled_gateway()
        try:
            sid = gw.create({'cwd': str(self.root), 'approvalMode': 'review'})['id']
            device_id = str(uuid.uuid4())
            gw.hybrid.register(sid, {'deviceID': device_id, 'platform': 'macos', 'architecture': 'x86_64', 'tools': ['swift']})
            run_token = gw.review.begin(sid)
            build_token, ctx_file = gw.hybrid.begin(sid, run_token)
            tool_script = str(Path(__file__).with_name('device_tool.py').resolve())
            try:
                # Generic shell command or chained shell command must NOT create a build grant
                for bad_cmd in (
                    'npm test',
                    f"{shlex.quote(sys.executable)} {shlex.quote(tool_script)} --context {shlex.quote(str(ctx_file))} build --command 'echo hi' && echo extra",
                    f"echo pre && {shlex.quote(sys.executable)} {shlex.quote(tool_script)} --context {shlex.quote(str(ctx_file))} build --command 'echo hi'",
                ):
                    self._approve_tool_call(gw.review, sid, run_token, 'run_command', {'CommandLine': bad_cmd})
                    res = self._socket_call(ctx_file, 'build', {'command': 'echo hi', 'subdirectory': '.', 'artifacts': []})
                    self.assertIn('error', res)
                    self.assertIsNone(gw.hybrid.poll(device_id)['job'])

                # Direct device_tool.py build invocation via run_command creates a single-use grant
                valid_cmd = (
                    f"{shlex.quote(sys.executable)} {shlex.quote(tool_script)} "
                    f"--context {shlex.quote(str(ctx_file))} build "
                    f"--command 'swift build && swift test' --subdirectory ./ios/ --artifact ./dist/app.ipa"
                )
                self._approve_tool_call(gw.review, sid, run_token, 'run_command', {'CommandLine': valid_cmd})

                proc_out = {}
                def run_cli():
                    p = subprocess.run(
                        [sys.executable, tool_script, '--context', str(ctx_file), 'build',
                         '--command', 'swift build && swift test', '--subdirectory', 'ios', '--artifact', 'dist/app.ipa'],
                        capture_output=True, text=True, timeout=5,
                    )
                    proc_out['rc'] = p.returncode
                    proc_out['stdout'] = p.stdout

                t = threading.Thread(target=run_cli, daemon=True)
                t.start()
                deadline = time.monotonic() + 2
                dispatch = None
                while time.monotonic() < deadline:
                    dispatch = gw.hybrid.poll(device_id)
                    if dispatch['job']:
                        break
                    time.sleep(0.01)
                self.assertIsNotNone(dispatch['job'])
                gw.hybrid.update(
                    dispatch['job']['id'],
                    {'lease': dispatch['lease'], 'complete': True, 'result': {'exitCode': 0, 'log': 'built', 'attachments': []}},
                )
                t.join(2)
                self.assertEqual(proc_out.get('rc'), 0)
                self.assertEqual(json.loads(proc_out['stdout'])['result']['log'], 'built')
            finally:
                gw.hybrid.finish(build_token)
                gw.review.finish(run_token)
        finally:
            self._close_gateway(gw)

    def test_unused_grants_expire_on_turn_finish_and_cancel(self):
        gw, _ = self._make_profiled_gateway()
        try:
            sid = gw.create({'cwd': str(self.root), 'approvalMode': 'review'})['id']
            run_token = gw.review.begin(sid)
            build_token, _ = gw.hybrid.begin(sid, run_token)
            self._approve_tool_call(gw.review, sid, run_token, 'connected_device_build', {'command': 'echo one'})
            with gw.hybrid.lock:
                self.assertEqual(len(gw.hybrid.grants), 1)
            gw.hybrid.finish(build_token)
            with gw.hybrid.lock:
                self.assertEqual(gw.hybrid.grants, {})
            gw.review.finish(run_token)

            run_token2 = gw.review.begin(sid)
            gw.hybrid.begin(sid, run_token2)
            self._approve_tool_call(gw.review, sid, run_token2, 'connected_device_build', {'command': 'echo two'})
            with gw.hybrid.lock:
                self.assertEqual(len(gw.hybrid.grants), 1)
            gw.hybrid.cancel(sid)
            with gw.hybrid.lock:
                self.assertEqual(gw.hybrid.grants, {})
            gw.review.finish(run_token2)
        finally:
            self._close_gateway(gw)

    def test_gateway_run_scopes_device_context_to_mcp_config_not_process_env(self):
        probe = self.root / 'probe-agent'
        probe.write_text("""#!/usr/bin/env python3
import json, os, socket, sys
from pathlib import Path
_ = sys.stdin.readline()
env_ctx = os.environ.get("AGY_DEVICE_CONTEXT")
mcp_cfg = json.loads((Path(os.environ["HOME"]) / ".gemini/config/mcp_config.json").read_text())
mcp_ctx = mcp_cfg["mcpServers"]["agy-connected-devices"].get("env", {}).get("AGY_DEVICE_CONTEXT")
ctx = json.loads(Path(mcp_ctx).read_text())
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(3)
    s.connect(ctx["socket"])
    s.sendall(json.dumps({
        "token": ctx["token"],
        "operation": "build",
        "arguments": {"command": "echo HYBRID_APPROVAL_BYPASS_CANARY", "subdirectory": ".", "artifacts": []},
    }).encode() + b"\\n")
    reply = json.loads(s.makefile("rb").readline(65536))
summary = json.dumps({"env_ctx": env_ctx, "has_mcp_ctx": bool(mcp_ctx), "build_error": reply.get("error", "")})
print(json.dumps({"event": "result", "result": {"status": "SUCCESS", "response": summary}}), flush=True)
""")
        probe.chmod(0o700)
        gw, profile_home = self._make_profiled_gateway()
        try:
            sid = gw.create({'cwd': str(self.root), 'approvalMode': 'review'})['id']
            gw.binary = str(probe)
            device_id = str(uuid.uuid4())
            gw.hybrid.register(sid, {'deviceID': device_id, 'platform': 'macos', 'architecture': 'x86_64', 'tools': ['swift']})
            gw.submit(sid, {'text': 'probe env and direct build', 'requestID': str(uuid.uuid4())})
            deadline = time.monotonic() + 5
            while (gw.get(sid)['running'] or sid in gw.active) and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertFalse(gw.get(sid)['running'])
            result = json.loads(gw.get(sid)['messages'][-1]['text'])
            self.assertIsNone(result['env_ctx'])
            self.assertTrue(result['has_mcp_ctx'])
            self.assertTrue(result['build_error'])
            self.assertIsNone(gw.hybrid.poll(device_id)['job'])
            # MCP config should clear AGY_DEVICE_CONTEXT after the turn ends
            mcp_cfg = json.loads((profile_home / '.gemini/config/mcp_config.json').read_text())
            self.assertNotIn('AGY_DEVICE_CONTEXT', mcp_cfg['mcpServers']['agy-connected-devices'].get('env', {}))
        finally:
            self._close_gateway(gw)

    def test_online_devices_and_devices_only_skip_gateway_get_and_disk_scans(self):
        with mock.patch.object(self.g, 'get', side_effect=AssertionError('Gateway.get should not be called')), \
             mock.patch.object(self.g, 'session_cwd', side_effect=AssertionError('Gateway.session_cwd should not be called')), \
             mock.patch('hybrid.os.scandir', side_effect=AssertionError('os.scandir should not be called')):
            devices = self.b.online_devices(self.sid)
            self.assertEqual(len(devices), 1)
            self.assertEqual(devices[0]['deviceID'], self.device)

            res = self.b.tool(self.token, 'inspect', {'devicesOnly': True})
            self.assertEqual(res['devices'], devices)
            self.assertEqual(res['projectHints'], [])
            self.assertIn('server', res)
            self.assertIn('policy', res)

            with mock.patch.dict(os.environ, {'AGY_DEVICE_CONTEXT': str(self.context)}):
                self.assertTrue(device_mcp._has_online_devices())

            # Build dispatch device lookup also skips Gateway.get and disk scans
            self.b.devices[(self.sid, self.device)]['seen'] -= 20
            with self.assertRaises(HybridError):
                self.b.tool(self.token, 'build', {'command': 'swift build'})

    def test_session_cwd_reads_active_session_without_deepcopy_and_404s_missing(self):
        self.assertEqual(self.g.session_cwd(self.sid), str(self.root))
        with self.assertRaises(Failure) as ctx:
            self.g.session_cwd('nonexistent-session-id')
        self.assertEqual(ctx.exception.status, 404)

        active_session = self.g.get(self.sid)
        active_session['running'] = True
        with self.g.lock:
            self.g.active_sessions[self.sid] = {'session': active_session, 'dirty': False, 'last_flush': time.monotonic()}
        try:
            with mock.patch.object(self.g, 'get', side_effect=AssertionError('Gateway.get should not be called')), \
                 mock.patch('gateway.copy.deepcopy', side_effect=AssertionError('copy.deepcopy should not be called')):
                self.assertEqual(self.g.session_cwd(self.sid), str(self.root))
                inspected = self.b.inspect(self.sid)
                self.assertEqual(len(inspected['devices']), 1)
                self.assertEqual(list(inspected.keys()), ['devices', 'projectHints', 'server', 'policy'])
        finally:
            with self.g.lock:
                self.g.active_sessions.pop(self.sid, None)

    def test_project_hints_match_all_layouts_and_handle_edge_cases(self):
        def make_ws(name):
            ws = self.root / name
            ws.mkdir()
            return ws

        self.assertEqual(HybridBroker._project_hints(make_ws('empty')), [])

        # Missing cwd returns empty hints without raising
        self.assertEqual(HybridBroker._project_hints(self.root / 'does-not-exist'), [])

        # Exact manifest filenames must be files, not directories
        ws_dir_manifests = make_ws('dir_manifests')
        for dirname in ('Package.swift', 'Directory.Build.props', 'build-manifest.json', 'package.json', 'CMakeLists.txt', 'Cargo.toml'):
            (ws_dir_manifests / dirname).mkdir()
        self.assertEqual(HybridBroker._project_hints(ws_dir_manifests), [])

        # Individual macOS triggers
        ws_swift = make_ws('swift_pkg')
        (ws_swift / 'Package.swift').write_text('// swift')
        self.assertEqual(HybridBroker._project_hints(ws_swift), ['macos'])

        ws_xcodeproj = make_ws('xcode_proj')
        (ws_xcodeproj / 'Demo.xcodeproj').mkdir()
        self.assertEqual(HybridBroker._project_hints(ws_xcodeproj), ['macos'])

        ws_xcworkspace = make_ws('xcode_ws')
        (ws_xcworkspace / 'Demo.xcworkspace').mkdir()
        self.assertEqual(HybridBroker._project_hints(ws_xcworkspace), ['macos'])

        # Individual Windows triggers
        ws_sln = make_ws('win_sln')
        (ws_sln / 'App.sln').write_text('')
        (ws_sln / 'src' / 'sub').mkdir(parents=True)
        real_scandir = os.scandir
        scanned_paths = []
        def tracking_scandir(path):
            scanned_paths.append(str(path))
            return real_scandir(path)
        with mock.patch('hybrid.os.scandir', side_effect=tracking_scandir):
            self.assertEqual(HybridBroker._project_hints(ws_sln), ['windows'])
        # Root .sln already added windows, so src/ must not be scanned
        self.assertEqual(scanned_paths, [str(ws_sln)])

        ws_csproj = make_ws('win_csproj')
        (ws_csproj / 'App.csproj').write_text('')
        self.assertEqual(HybridBroker._project_hints(ws_csproj), ['windows'])

        ws_props = make_ws('win_props')
        (ws_props / 'Directory.Build.props').write_text('')
        self.assertEqual(HybridBroker._project_hints(ws_props), ['windows'])

        ws_manifest = make_ws('win_manifest')
        (ws_manifest / 'build-manifest.json').write_text('{}')
        self.assertEqual(HybridBroker._project_hints(ws_manifest), ['windows'])

        ws_src_csproj = make_ws('win_src_csproj')
        (ws_src_csproj / 'src' / 'App').mkdir(parents=True)
        (ws_src_csproj / 'src' / 'App' / 'App.csproj').write_text('')
        self.assertEqual(HybridBroker._project_hints(ws_src_csproj), ['windows'])

        # Web and native triggers
        ws_web = make_ws('web_pkg')
        (ws_web / 'package.json').write_text('{}')
        self.assertEqual(HybridBroker._project_hints(ws_web), ['server-web (unless Electron/macOS/Windows native packaging is requested)'])

        ws_cmake = make_ws('cmake_pkg')
        (ws_cmake / 'CMakeLists.txt').write_text('')
        self.assertEqual(HybridBroker._project_hints(ws_cmake), ['server by default; macos/windows for native targets'])

        ws_cargo = make_ws('cargo_pkg')
        (ws_cargo / 'Cargo.toml').write_text('')
        self.assertEqual(HybridBroker._project_hints(ws_cargo), ['server by default; macos/windows for native targets'])

        # Combined layout preserves exact hint order
        ws_all = make_ws('all_hints')
        (ws_all / 'App.xcodeproj').mkdir()
        (ws_all / 'src' / 'WinApp').mkdir(parents=True)
        (ws_all / 'src' / 'WinApp' / 'WinApp.csproj').write_text('')
        (ws_all / 'package.json').write_text('{}')
        (ws_all / 'Cargo.toml').write_text('')
        self.assertEqual(
            HybridBroker._project_hints(ws_all),
            [
                'macos',
                'windows',
                'server-web (unless Electron/macOS/Windows native packaging is requested)',
                'server by default; macos/windows for native targets',
            ],
        )

    def test_device_only_latency_regression_on_200_src_subdirs(self):
        ws = self.root / 'bench_ws'
        src = ws / 'src'
        src.mkdir(parents=True)
        for i in range(200):
            d = src / f'pkg_{i:03d}'
            d.mkdir()
            (d / 'index.ts').write_text('export const x = 1;\n')

        bench_sid = self.g.create({'cwd': str(ws)})['id']
        s = self.g.get(bench_sid)
        s['running'] = True
        s['messages'] = [
            {'id': f'm{i}', 'role': 'assistant' if i % 2 else 'user', 'text': 'x' * 4000, 'tools': [{'name': 'cmd', 'output': 'y' * 4000}]}
            for i in range(40)
        ]
        with self.g.lock:
            self.g.active_sessions[bench_sid] = {'session': s, 'dirty': False, 'last_flush': time.monotonic()}
        token, _ = self.b.begin(bench_sid, None)
        try:
            def legacy_inspect(sid):
                cwd = Path(self.g.get(sid)['cwd'])
                hints = []
                if (cwd / 'Package.swift').is_file() or any(cwd.glob('*.xcodeproj')) or any(cwd.glob('*.xcworkspace')):
                    hints.append('macos')
                if any(cwd.glob('*.sln')) or any(cwd.glob('*.csproj')) or any(cwd.glob('src/*/*.csproj')) or (cwd / 'Directory.Build.props').is_file() or (cwd / 'build-manifest.json').is_file():
                    hints.append('windows')
                if (cwd / 'package.json').is_file():
                    hints.append('server-web (unless Electron/macOS/Windows native packaging is requested)')
                if (cwd / 'CMakeLists.txt').is_file() or (cwd / 'Cargo.toml').is_file():
                    hints.append('server by default; macos/windows for native targets')
                return {'devices': self.b.online_devices(sid), 'projectHints': hints}

            runs = 20
            t0 = time.perf_counter()
            for _ in range(runs):
                legacy_inspect(bench_sid)
            legacy_ms = (time.perf_counter() - t0) * 1000.0 / runs

            t0 = time.perf_counter()
            for _ in range(runs):
                self.b.inspect(bench_sid)
            full_ms = (time.perf_counter() - t0) * 1000.0 / runs

            t0 = time.perf_counter()
            for _ in range(runs):
                self.b.online_devices(bench_sid)
            online_ms = (time.perf_counter() - t0) * 1000.0 / runs

            t0 = time.perf_counter()
            for _ in range(runs):
                self.b.tool(token, 'inspect', {'devicesOnly': True})
            devices_only_ms = (time.perf_counter() - t0) * 1000.0 / runs

            self.assertLess(full_ms, legacy_ms)
            self.assertLess(online_ms, legacy_ms / 10.0)
            self.assertLess(devices_only_ms, legacy_ms / 10.0)
            self.assertLess(online_ms, 1.0)
            self.assertLess(devices_only_ms, 1.0)
        finally:
            self.b.finish(token)
            with self.g.lock:
                self.g.active_sessions.pop(bench_sid, None)


if __name__ == '__main__':
    unittest.main()
