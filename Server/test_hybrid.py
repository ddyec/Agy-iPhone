import copy, io, json, os, subprocess, sys, tempfile, threading, time, unittest, uuid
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
