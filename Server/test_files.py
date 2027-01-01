import io
import json
import os
from pathlib import Path
import tempfile
import threading
import time
import unittest
from unittest import mock
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zipfile

import gateway as gateway_module
from gateway import Gateway, Server, Failure
from test_gateway import FAKE


class FilesTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        binary = self.root/'agy'; binary.write_text(FAKE); binary.chmod(0o700)
        self.g = Gateway(self.root/'state', 'k'*48, str(binary), [self.root])
        self.session = self.g.create({})

    def tearDown(self):
        for sid in list(self.g.active): self.g.stop(sid)
        deadline = time.monotonic()+4
        while self.g.active and time.monotonic()<deadline: time.sleep(.02)
        self.g.db.close(); self.temp.cleanup()

    def test_browser_preserves_names_and_rejects_links_and_traversal(self):
        folder = self.root/'中文 资料'; folder.mkdir()
        (folder/'合同 空格.pdf').write_bytes(b'\x00\xffpdf')
        (self.root/'shortcut').symlink_to(folder, target_is_directory=True)
        (self.root/'.ssh').mkdir(); (self.root/'.ssh/private').write_text('secret')
        entries = self.g.list_files(self.session['id'])['entries']
        self.assertIn('中文 资料', [e['name'] for e in entries])
        self.assertNotIn('shortcut', [e['name'] for e in entries])
        self.assertNotIn('.ssh', [e['name'] for e in entries])
        entry = self.g.list_files(self.session['id'], path=folder.name)['entries'][0]
        self.assertEqual(entry['path'], str(folder/'合同 空格.pdf'))
        self.assertFalse(entry['directory'])
        for path in ['../', '/etc', 'shortcut', '.ssh']:
            with self.subTest(path=path), self.assertRaises(Failure): self.g.list_files(self.session['id'], path=path)
        with self.assertRaises(Failure): self.g.open_file(self.session['id'], '.ssh/private')
        with self.assertRaises(Failure): self.g.list_files(cwd=str(self.root/'.ssh'))

    def test_uploaded_files_are_listed_without_sending_and_keep_original_names(self):
        sid = self.session['id']; name = '图片 空格.png'; data = b'\x00\xffimage'
        uploaded = self.g.upload(sid, name, 'image/png', io.BytesIO(data), len(data))
        entry = self.g.list_files(sid, 'uploads')['entries'][0]
        self.assertEqual(entry['name'], name)
        self.assertEqual(entry['path'], uploaded['path'])
        self.assertEqual(self.g.get(sid)['messages'], [])
        stream, _, _ = self.g.open_file(sid, entry['path'])
        with stream: self.assertEqual(stream.read(), data)
        other = self.g.create({})
        self.assertEqual(self.g.list_files(other['id'], 'uploads')['entries'], [])

    def test_folder_and_file_references_deliver_full_paths_without_preloading(self):
        folder = self.root/'项目 空格'; folder.mkdir()
        file = folder/'中文 合同\nsecond-line.txt'; file.write_text('not-preloaded-secret')
        captures = []
        def capture(sid, prompt):
            captures.append(prompt)
            with self.g.lock:
                s = self.g.get(sid); s['running'] = False; self.g.save(s); self.g.active.discard(sid)
        self.g.run = capture
        sid = self.session['id']; rid = str(uuid.uuid4())
        body = {'text':'分析这些内容', 'requestID':rid, 'references':[str(folder),str(file)]}
        self.g.submit(sid, body)
        deadline = time.monotonic()+3
        while self.g.active and time.monotonic()<deadline: time.sleep(.01)
        self.assertEqual(len(captures), 1)
        records = [json.loads(line) for line in captures[0].splitlines() if line.startswith('{')]
        self.assertEqual([r['path'] for r in records], [str(folder), str(file)])
        self.assertEqual([r['type'] for r in records], ['directory','file'])
        self.assertNotIn('not-preloaded-secret', captures[0])
        self.assertEqual(self.g.get(sid)['messages'][0]['attachments'][0]['mime'], 'inode/directory')
        self.g.submit(sid, body)
        self.assertEqual(len(self.g.get(sid)['messages']), 2)
        with self.assertRaises(Failure) as error: self.g.submit(sid, {**body, 'references':[str(folder)]})
        self.assertEqual(error.exception.status, 409)
        self.g.submit(sid, {'text':'', 'requestID':str(uuid.uuid4()), 'references':[str(self.root)]})

    def test_reference_refusals_do_not_admit_messages(self):
        sid = self.session['id']
        (self.root/'link').symlink_to('/etc', target_is_directory=True)
        for refs in [['/etc'], ['link'], ['../escape'], ['missing'], 'bad', [None], ['same','same']]:
            with self.subTest(refs=refs), self.assertRaises(Failure):
                self.g.submit(sid, {'text':'inspect', 'requestID':str(uuid.uuid4()), 'references':refs})
        self.assertEqual(self.g.get(sid)['messages'], [])

    def test_scopes_confine_artifacts_and_refuse_upload_parent_links(self):
        sid = self.session['id']
        self.assertEqual(self.g.list_files(sid, 'artifacts')['entries'], [])
        (self.root/'.agy-uploads').symlink_to('/etc', target_is_directory=True)
        with self.assertRaises(Failure): self.g.list_files(sid, 'uploads')
        (self.root/'.agy-uploads').unlink()
        # Use a dedicated profile for artifact scope; never a real account.
        profile = self.root/'profile'; profile.mkdir()
        self.g.profile_home = profile
        cid = str(uuid.uuid4()); s = self.g.get(sid); s['conversationID'] = cid; self.g.save(s)
        brain = profile/'.gemini/antigravity-cli/brain'/cid; brain.mkdir(parents=True)
        artifact = brain/'结果 中文.md'; artifact.write_text('result')
        self.assertEqual(self.g.list_files(sid, 'artifacts')['entries'][0]['path'], str(artifact))
        stream, _, _ = self.g.open_file(sid, str(artifact))
        with stream: self.assertEqual(stream.read(), b'result')
        other = self.g.create({})
        # Different session with a narrower cwd cannot read this brain path.
        project = self.root/'other-project'; project.mkdir()
        other['cwd'] = str(project); self.g.save(other)
        with self.assertRaises(Failure): self.g.open_file(other['id'], str(artifact))
        artifact.unlink(); brain.rmdir(); brain.symlink_to('/etc', target_is_directory=True)
        with self.assertRaises(Failure): self.g.list_files(sid, 'artifacts')
        with self.assertRaises(Failure): self.g.open_file(sid, str(brain/'passwd'))

    def test_project_snapshot_excludes_generated_and_secret_files_and_links(self):
        import zipfile
        project = self.root/'project'; project.mkdir()
        (project/'中文 空格.txt').write_bytes(b'\x00\xff')
        (project/'.env').write_text('SECRET')
        (project/'key.pem').write_text('SECRET')
        (project/'node_modules').mkdir(); (project/'node_modules/large.js').write_text('generated')
        (project/'empty').mkdir()
        (project/'escape').symlink_to('/etc', target_is_directory=True)
        running = self.g.get(self.session['id']); running['running'] = True; self.g.save(running)
        with self.assertRaises(Failure) as error: self.g.project_snapshot(self.session['id'], str(project))
        self.assertEqual(error.exception.status, 409)
        running['running'] = False; self.g.save(running)
        stream, _, size = self.g.project_snapshot(self.session['id'], str(project))
        with stream, zipfile.ZipFile(stream) as archive:
            self.assertEqual(set(archive.namelist()), {'中文 空格.txt', 'empty/'})
            self.assertEqual(archive.read('中文 空格.txt'), b'\x00\xff')
        self.assertGreater(size, 0)
        for raw in ['/etc', '../escape', str(project/'escape')]:
            with self.assertRaises(Failure): self.g.project_snapshot(self.session['id'], raw)

    def test_http_browse_upload_reference_and_binary_download(self):
        server = Server(('127.0.0.1', 0), self.g)
        thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
        base = 'http://127.0.0.1:'+str(server.server_address[1])
        def request(path, data=None, mime='application/json', auth=True):
            headers = {'Content-Type':mime}
            if auth: headers['Authorization'] = 'Bearer '+self.g.key
            return urllib.request.urlopen(urllib.request.Request(base+path, data=data, headers=headers), timeout=4)
        sid = self.session['id']
        try:
            with self.assertRaises(urllib.error.HTTPError) as error: request('/v1/workspace', auth=False)
            self.assertEqual(error.exception.code,401); error.exception.close()
            query = urllib.parse.urlencode({'cwd':str(self.root)})
            with request('/v1/workspace?'+query) as response: self.assertEqual(json.load(response)['root'],str(self.root))
            data = b'\x00\xffdownload'; query = urllib.parse.urlencode({'name':'产物 空格.bin'})
            with request('/v1/sessions/'+sid+'/attachments?'+query, data, 'application/octet-stream') as response:
                uploaded = json.load(response)
            with request('/v1/sessions/'+sid+'/entries?scope=uploads') as response:
                self.assertEqual(json.load(response)['entries'][0]['name'],'产物 空格.bin')
            with request('/v1/sessions/'+sid+'/files?'+urllib.parse.urlencode({'path':uploaded['path']})) as response:
                self.assertEqual(response.read(),data)
            body = json.dumps({'text':'', 'requestID':str(uuid.uuid4()), 'references':[str(self.root)]}).encode()
            with request('/v1/sessions/'+sid+'/messages',body) as response:
                self.assertEqual(response.status,202)
                self.assertEqual(json.load(response)['messages'][0]['attachments'][0]['mime'],'inode/directory')
        finally:
            server.shutdown(); server.server_close(); thread.join(3)

    def test_project_snapshot_runs_at_most_two_sqlite_queries(self):
        import zipfile
        project = self.root/'nested-project'
        expected = set()
        for i in range(4):
            sub = project/f'dir_{i}'/f'sub_{i}'
            sub.mkdir(parents=True)
            expected.add(f'dir_{i}/')
            expected.add(f'dir_{i}/sub_{i}/')
            for j in range(5):
                f = sub/f'file_{j}.txt'
                f.write_text(f'payload-{i}-{j}')
                expected.add(f'dir_{i}/sub_{i}/file_{j}.txt')
        profile = self.root/'profile-snap'; profile.mkdir()
        self.g.profile_home = profile
        sid = self.session['id']
        s = self.g.get(sid); s['conversationID'] = str(uuid.uuid4()); self.g.save(s)
        queries = []
        self.g.db.set_trace_callback(queries.append)
        try:
            stream, _, _ = self.g.project_snapshot(sid, str(project))
        finally:
            self.g.db.set_trace_callback(None)
        with stream, zipfile.ZipFile(stream) as archive:
            self.assertEqual(set(archive.namelist()), expected)
        self.assertLessEqual(len(queries), 2, f'Expected <= 2 SQLite queries, got {len(queries)}: {queries}')

    def test_list_files_and_open_file_do_not_repeat_session_get(self):
        sid = self.session['id']
        profile = self.root/'profile-once'; profile.mkdir()
        self.g.profile_home = profile
        cid = str(uuid.uuid4())
        s = self.g.get(sid); s['conversationID'] = cid; self.g.save(s)
        brain = profile/'.gemini/antigravity-cli/brain'/cid; brain.mkdir(parents=True)
        artifact = brain/'note.md'; artifact.write_text('ok')
        self.g.upload(sid, 'sample.txt', 'text/plain', io.BytesIO(b'hi'), 2)
        workfile = self.root/'work.txt'; workfile.write_text('hello')
        summary_calls = 0
        get_calls = 0
        original_get_summary = self.g.get_summary
        original_get = self.g.get
        def counted_get_summary(session_id):
            nonlocal summary_calls
            summary_calls += 1
            return original_get_summary(session_id)
        def counted_get(session_id):
            nonlocal get_calls
            get_calls += 1
            return original_get(session_id)
        self.g.get_summary = counted_get_summary
        self.g.get = counted_get
        try:
            for scope in ('workspace', 'uploads', 'artifacts'):
                summary_calls = 0
                get_calls = 0
                self.g.list_files(sid, scope=scope)
                self.assertEqual(summary_calls, 1, f'list_files(scope={scope}) called get_summary() {summary_calls} times')
                self.assertEqual(get_calls, 0, f'list_files(scope={scope}) unexpectedly called get() {get_calls} times')
            for target in (str(workfile), str(artifact)):
                summary_calls = 0
                get_calls = 0
                stream, _, _ = self.g.open_file(sid, target)
                with stream: pass
                self.assertEqual(summary_calls, 1, f'open_file({target}) called get_summary() {summary_calls} times')
                self.assertEqual(get_calls, 0, f'open_file({target}) unexpectedly called get() {get_calls} times')
        finally:
            self.g.get_summary = original_get_summary
            self.g.get = original_get

    def test_session_indexes_used_by_query_planner_and_idempotent(self):
        sid = self.session['id']
        inbox_plan = ' '.join(str(r[-1]) for r in self.g.db.execute(
            'EXPLAIN QUERY PLAN SELECT data FROM inbox WHERE session=? ORDER BY rowid', (sid,)
        ).fetchall())
        self.assertIn('idx_inbox_session', inbox_plan)
        attachments_plan = ' '.join(str(r[-1]) for r in self.g.db.execute(
            'EXPLAIN QUERY PLAN SELECT data FROM attachments WHERE session=?', (sid,)
        ).fetchall())
        self.assertIn('idx_attachments_session', attachments_plan)
        # Re-opening Gateway on the same SQLite database is idempotent.
        reopened = Gateway(self.root/'state', 'k'*48, str(self.root/'agy'), [self.root])
        try:
            self.assertEqual(reopened.get(sid)['id'], sid)
        finally:
            reopened.db.close()

    def test_private_dirs_excluded_from_workspace_files_sessions_and_references(self):
        profile = self.root/'state'/'profile-home'
        profile.mkdir(parents=True, exist_ok=True)
        (profile/'profile.json').write_text('{"token":"secret"}')
        nested_sub = profile/'nested'
        nested_sub.mkdir()
        extra_parent = self.root/'extra-parent'
        extra_parent.mkdir()
        separate_profile = extra_parent/'separate-profile'
        separate_profile.mkdir()
        (separate_profile/'creds.json').write_text('{"secret":true}')
        workfile = self.root/'work.txt'
        workfile.write_text('hello')

        self.g.profile_home = profile
        sid = self.session['id']
        cid = str(uuid.uuid4())
        s = self.g.get(sid); s['conversationID'] = cid; self.g.save(s)
        brain = profile/'.gemini/antigravity-cli/brain'/cid; brain.mkdir(parents=True)
        artifact = brain/'report.md'; artifact.write_text('artifact-body')

        # Workspace listings omit self.directory and self.profile_home.
        root_names = [e['name'] for e in self.g.list_files(cwd=str(self.root))['entries']]
        session_names = [e['name'] for e in self.g.list_files(sid, scope='workspace')['entries']]
        self.assertNotIn('state', root_names)
        self.assertNotIn('state', session_names)
        self.assertIn('work.txt', session_names)

        # Direct traversal into private dirs returns 403.
        for bad_path in ('state', 'state/profile-home', 'state/profile-home/nested'):
            with self.subTest(list_path=bad_path), self.assertRaises(Failure) as err:
                self.g.list_files(sid, scope='workspace', path=bad_path)
            self.assertEqual(err.exception.status, 403)
        for bad_cwd in (self.root/'state', profile, nested_sub):
            with self.subTest(cwd=str(bad_cwd)), self.assertRaises(Failure) as err:
                self.g.list_files(cwd=str(bad_cwd))
            self.assertEqual(err.exception.status, 403)

        # Direct file opens inside private dirs return 403.
        for bad_file in ('state/gateway.sqlite', 'state/profile-home/profile.json', str(profile/'profile.json')):
            with self.subTest(open_file=bad_file), self.assertRaises(Failure) as err:
                self.g.open_file(sid, bad_file)
            self.assertEqual(err.exception.status, 403)

        # Symlinked root alias still rejects private files with 403 while permitting normal files.
        with tempfile.TemporaryDirectory() as alias_tmp:
            alias_root = Path(alias_tmp)/'root-alias'
            alias_root.symlink_to(self.root, target_is_directory=True)
            with self.assertRaises(Failure) as err:
                self.g.open_file(sid, str(alias_root/'state/gateway.sqlite'))
            self.assertEqual(err.exception.status, 403)
            stream, _, _ = self.g.open_file(sid, str(alias_root/'work.txt'))
            with stream:
                self.assertEqual(stream.read(), b'hello')

        # Session create and configure reject private dirs for cwd and additionalDirs.
        empty_session = self.g.create({})
        for target in (self.root/'state', profile, nested_sub):
            with self.subTest(create_cwd=str(target)), self.assertRaises(Failure) as err:
                self.g.create({'cwd': str(target)})
            self.assertEqual(err.exception.status, 403)
            with self.subTest(create_add_dir=str(target)), self.assertRaises(Failure) as err:
                self.g.create({'additionalDirs': [str(target)]})
            self.assertEqual(err.exception.status, 403)
            with self.subTest(patch_cwd=str(target)), self.assertRaises(Failure) as err:
                self.g.configure(empty_session['id'], {'cwd': str(target)})
            self.assertEqual(err.exception.status, 403)
            with self.subTest(patch_add_dir=str(target)), self.assertRaises(Failure) as err:
                self.g.configure(empty_session['id'], {'additionalDirs': [str(target)]})
            self.assertEqual(err.exception.status, 403)

        # Message references into private dirs return 403 and do not admit messages.
        for ref in ('state', 'state/gateway.sqlite', 'state/profile-home/profile.json'):
            with self.subTest(reference=ref), self.assertRaises(Failure) as err:
                self.g.submit(sid, {'text': 'inspect', 'requestID': str(uuid.uuid4()), 'references': [ref]})
            self.assertEqual(err.exception.status, 403)
        self.assertEqual(self.g.get(sid)['messages'], [])

        # Separate profile_home nested under an additionalDir is also excluded.
        self.g.profile_home = separate_profile
        self.g.configure(empty_session['id'], {'additionalDirs': [str(extra_parent)]})
        self.assertNotIn('separate-profile', [e['name'] for e in self.g.list_files(cwd=str(extra_parent))['entries']])
        with self.assertRaises(Failure) as err:
            self.g.open_file(empty_session['id'], str(separate_profile/'creds.json'))
        self.assertEqual(err.exception.status, 403)

        # Artifacts scope remains accessible for the session's own brain directory.
        self.g.profile_home = profile
        artifacts = self.g.list_files(sid, 'artifacts')['entries']
        self.assertEqual([e['path'] for e in artifacts], [str(artifact)])
        stream, _, _ = self.g.open_file(sid, str(artifact))
        with stream:
            self.assertEqual(stream.read(), b'artifact-body')

    def test_http_private_dirs_blocked_and_artifacts_preserved(self):
        profile = self.root/'state'/'profile-home'
        profile.mkdir(parents=True, exist_ok=True)
        (profile/'profile.json').write_text('{"account":"private"}')
        self.g.profile_home = profile
        sid = self.session['id']
        cid = str(uuid.uuid4())
        s = self.g.get(sid); s['conversationID'] = cid; self.g.save(s)
        brain = profile/'.gemini/antigravity-cli/brain'/cid; brain.mkdir(parents=True)
        artifact = brain/'summary.md'; artifact.write_text('ok-artifact')
        empty_session = self.g.create({})

        server = Server(('127.0.0.1', 0), self.g)
        thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
        base = 'http://127.0.0.1:' + str(server.server_address[1])

        def request(path, method='GET', payload=None):
            data = json.dumps(payload).encode() if payload is not None else None
            headers = {'Authorization': 'Bearer ' + self.g.key, 'Content-Type': 'application/json'}
            req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
            return urllib.request.urlopen(req, timeout=4)

        try:
            with request('/v1/workspace?' + urllib.parse.urlencode({'cwd': str(self.root)})) as resp:
                self.assertNotIn('state', [e['name'] for e in json.load(resp)['entries']])
            with request(f'/v1/sessions/{sid}/entries?scope=workspace') as resp:
                self.assertNotIn('state', [e['name'] for e in json.load(resp)['entries']])

            for label, method, path, payload in [
                ('workspace-path', 'GET', '/v1/workspace?' + urllib.parse.urlencode({'cwd': str(self.root), 'path': 'state'}), None),
                ('sqlite-file', 'GET', f'/v1/sessions/{sid}/files?' + urllib.parse.urlencode({'path': 'state/gateway.sqlite'}), None),
                ('profile-file', 'GET', f'/v1/sessions/{sid}/files?' + urllib.parse.urlencode({'path': 'state/profile-home/profile.json'}), None),
                ('create-state', 'POST', '/v1/sessions', {'cwd': str(self.root/'state')}),
                ('create-profile', 'POST', '/v1/sessions', {'cwd': str(profile)}),
                ('create-add-dir', 'POST', '/v1/sessions', {'additionalDirs': [str(self.root/'state')]}),
                ('patch-cwd', 'PATCH', f'/v1/sessions/{empty_session["id"]}', {'cwd': str(self.root/'state')}),
                ('patch-add-dir', 'PATCH', f'/v1/sessions/{empty_session["id"]}', {'additionalDirs': [str(profile)]}),
                ('message-ref', 'POST', f'/v1/sessions/{sid}/messages', {'text': 'read', 'requestID': str(uuid.uuid4()), 'references': ['state/gateway.sqlite']}),
            ]:
                with self.subTest(case=label), self.assertRaises(urllib.error.HTTPError) as err:
                    request(path, method=method, payload=payload)
                self.assertEqual(err.exception.code, 403)
                err.exception.close()

            with request(f'/v1/sessions/{sid}/entries?scope=artifacts') as resp:
                self.assertEqual(resp.status, 200)
                self.assertEqual([e['path'] for e in json.load(resp)['entries']], [str(artifact)])
            with request(f'/v1/sessions/{sid}/files?' + urllib.parse.urlencode({'path': str(artifact)})) as resp:
                self.assertEqual(resp.status, 200)
                self.assertEqual(resp.read(), b'ok-artifact')
        finally:
            server.shutdown(); server.server_close(); thread.join(3)

    def test_project_snapshot_deterministic_lifo_order_and_exclusions(self):
        project = self.root/'ordered'
        (project/'a'/'a1').mkdir(parents=True)
        (project/'a'/'a2').mkdir(parents=True)
        (project/'a'/'af.txt').write_text('af')
        (project/'B').mkdir()
        (project/'B'/'bf.txt').write_text('bf')
        (project/'f2.txt').write_text('f2')
        (project/'F1.txt').write_text('f1')
        # Excluded directories, files, symlinks, and private profile root
        (project/'.git').mkdir(); (project/'.git'/'config').write_text('x')
        (project/'__pycache__').mkdir(); (project/'__pycache__'/'m.pyc').write_bytes(b'x')
        (project/'.env.local').write_text('secret')
        (project/'cert.key').write_text('secret')
        (project/'bundle.pfx').write_text('secret')
        (project/'cert.p12').write_text('secret')
        (project/'file_link.txt').symlink_to(project/'f2.txt')
        (project/'dir_link').symlink_to(project/'B', target_is_directory=True)
        profile = project/'private-profile'; profile.mkdir()
        (profile/'secret.txt').write_text('nope')
        self.g.profile_home = profile.resolve()

        stream, name, _ = self.g.project_snapshot(self.session['id'], str(project))
        self.assertEqual(name, 'project-snapshot.zip')
        with stream, zipfile.ZipFile(stream) as archive:
            self.assertEqual(
                archive.namelist(),
                [
                    'a/',
                    'B/',
                    'F1.txt',
                    'f2.txt',
                    'B/bf.txt',
                    'a/a1/',
                    'a/a2/',
                    'a/af.txt',
                ],
            )
            self.assertEqual(archive.read('B/bf.txt'), b'bf')
            self.assertEqual(archive.read('a/af.txt'), b'af')

    def test_project_snapshot_enforces_limits_and_mid_read_shrink(self):
        sid = self.session['id']
        # 1. Raw directory entry limit (> 5000 entries in a single directory)
        crowded = self.root/'crowded'; crowded.mkdir()
        for i in range(5001):
            (crowded/f'f{i}.txt').write_bytes(b'')
        with self.assertRaises(Failure) as err:
            self.g.project_snapshot(sid, str(crowded))
        self.assertEqual(err.exception.status, 413)

        # 2. Total snapshot item limit (> 5000 across multiple directories)
        split = self.root/'split'
        d1 = split/'d1'; d1.mkdir(parents=True)
        d2 = split/'d2'; d2.mkdir(parents=True)
        for i in range(2600):
            (d1/f'a{i}.txt').write_bytes(b'')
        for i in range(2500):
            (d2/f'b{i}.txt').write_bytes(b'')
        with self.assertRaises(Failure) as err:
            self.g.project_snapshot(sid, str(split))
        self.assertEqual(err.exception.status, 413)

        # 3. Per-file and total size limits (patched MAX_FILE for speed)
        sized = self.root/'sized'; sized.mkdir()
        (sized/'big.bin').write_bytes(b'x' * 200)
        with mock.patch.object(gateway_module, 'MAX_FILE', 100):
            with self.assertRaises(Failure) as err:
                self.g.project_snapshot(sid, str(sized))
            self.assertEqual(err.exception.status, 413)

        (sized/'big.bin').unlink()
        (sized/'a.bin').write_bytes(b'x' * 60)
        (sized/'b.bin').write_bytes(b'y' * 60)
        with mock.patch.object(gateway_module, 'MAX_FILE', 100):
            with self.assertRaises(Failure) as err:
                self.g.project_snapshot(sid, str(sized))
            self.assertEqual(err.exception.status, 413)

        # 4. Mid-read file shrink -> Failure(409)
        shrinking = self.root/'shrinking'; shrinking.mkdir()
        (shrinking/'data.txt').write_bytes(b'abcdefghij')
        real_fdopen = os.fdopen
        def short_fdopen(fd, mode='rb', *args, **kwargs):
            f = real_fdopen(fd, mode, *args, **kwargs)
            class ShortReader:
                def __enter__(self): return self
                def __exit__(self, *exc): f.close()
                def read(self, n=-1): return b''
            return ShortReader()
        with mock.patch('gateway.os.fdopen', side_effect=short_fdopen):
            with self.assertRaises(Failure) as err:
                self.g.project_snapshot(sid, str(shrinking))
            self.assertEqual(err.exception.status, 409)

    def test_project_snapshot_maps_os_errors_and_closes_all_descriptors(self):
        sid = self.session['id']
        project = self.root/'fdcheck'
        for i in range(10):
            d = project/f'sib_{i}'/'child'
            d.mkdir(parents=True)
            (d/'file.txt').write_text(f'v{i}')

        real_open = os.open
        real_close = os.close
        open_dir_fds = set()
        peak_dir_fds = 0

        def track_open(path, flags, *args, **kwargs):
            nonlocal peak_dir_fds
            fd = real_open(path, flags, *args, **kwargs)
            if (flags & os.O_DIRECTORY) and not (flags & (os.O_RDWR | os.O_WRONLY | os.O_CREAT)):
                open_dir_fds.add(fd)
                peak_dir_fds = max(peak_dir_fds, len(open_dir_fds))
            return fd

        def track_close(fd):
            open_dir_fds.discard(fd)
            return real_close(fd)

        # Normal success: zero leaked FDs and peak open dir FDs bounded by depth (<= 4)
        with mock.patch('gateway.os.open', side_effect=track_open), \
             mock.patch('gateway.os.close', side_effect=track_close):
            stream, _, _ = self.g.project_snapshot(sid, str(project))
            stream.close()
        self.assertEqual(open_dir_fds, set())
        self.assertLessEqual(peak_dir_fds, 4)

        # Directory OSError (e.g. ELOOP / EACCES) -> Failure(403) and zero leaked FDs
        def fail_child_dir(path, flags, *args, **kwargs):
            if path == 'child' and (flags & os.O_DIRECTORY):
                raise PermissionError('unreadable dir')
            return track_open(path, flags, *args, **kwargs)

        with mock.patch('gateway.os.open', side_effect=fail_child_dir), \
             mock.patch('gateway.os.close', side_effect=track_close):
            with self.assertRaises(Failure) as err:
                self.g.project_snapshot(sid, str(project))
            self.assertEqual(err.exception.status, 403)
        self.assertEqual(open_dir_fds, set())

        # File OSError (e.g. symlink swap / ELOOP) -> Failure(404) and zero leaked FDs
        def fail_file_open(path, flags, *args, **kwargs):
            if path == 'file.txt' and not (flags & os.O_DIRECTORY):
                raise OSError('symlink or unreadable')
            return track_open(path, flags, *args, **kwargs)

        with mock.patch('gateway.os.open', side_effect=fail_file_open), \
             mock.patch('gateway.os.close', side_effect=track_close):
            with self.assertRaises(Failure) as err:
                self.g.project_snapshot(sid, str(project))
            self.assertEqual(err.exception.status, 404)
        self.assertEqual(open_dir_fds, set())

    def test_project_snapshot_opens_each_directory_and_file_once_via_dirfd(self):
        project = self.root/'deep-proj'
        dir_count = 0
        file_count = 0
        for a in range(2):
            for b in range(2):
                for c in range(2):
                    leaf = project/f'a{a}'/f'b{b}'/f'c{c}'
                    leaf.mkdir(parents=True)
                    for f in range(3):
                        (leaf/f'f{f}.txt').write_text('ok')
                        file_count += 1
        # Total subdirs inside project: 2 (a*) + 4 (b*) + 8 (c*) = 14
        dir_count = 2 + 4 + 8
        real_open = os.open
        calls = []

        def counted_open(path, flags, *args, **kwargs):
            if not (flags & (os.O_RDWR | os.O_WRONLY | os.O_CREAT)):
                calls.append((path, flags, kwargs.get('dir_fd')))
            return real_open(path, flags, *args, **kwargs)

        with mock.patch('gateway.os.open', side_effect=counted_open):
            stream, _, _ = self.g.project_snapshot(self.session['id'], str(project))
            stream.close()

        # Root open: cwd (1) + 'deep-proj' (1) = 2; then 1 per subdir + 1 per file
        expected_opens = 2 + dir_count + file_count
        self.assertEqual(len(calls), expected_opens)
        # All opens after the workspace anchor use a relative dir_fd
        self.assertTrue(all(dir_fd is not None for _, _, dir_fd in calls[1:]))


if __name__ == '__main__': unittest.main()
