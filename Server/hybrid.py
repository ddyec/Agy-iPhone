"""Session-scoped AI build dispatch. Pull-only devices; never retry an admitted build."""
import json
import os
from pathlib import Path, PureWindowsPath
import secrets
import socketserver
import tempfile
import threading
import time
import uuid

class HybridError(ValueError): pass

def _is_safe_relative_path(path):
    if not isinstance(path, str) or not path or path.startswith(('/', '~')) or '\\' in path or '\0' in path or ':' in path:
        return False
    if '..' in Path(path).parts:
        return False
    win_path = PureWindowsPath(path)
    if win_path.is_absolute() or win_path.drive or win_path.root or '..' in win_path.parts:
        return False
    return True

class HybridBroker:
    def __init__(self, gateway, timeout=1200, lease=90):
        self.gateway, self.timeout, self.lease = gateway, timeout, lease
        self.lock = threading.RLock(); self.cond = threading.Condition(self.lock); self.devices = {}; self.jobs = {}; self.contexts = {}
        self.directory = tempfile.TemporaryDirectory(prefix='agy-build-')
        self.path = str(Path(self.directory.name)/'tool.sock')
        broker = self
        class Handler(socketserver.StreamRequestHandler):
            def handle(self):
                try:
                    self.connection.settimeout(broker.timeout+30)
                    data = self.rfile.readline(65537)
                    if len(data)>65536: raise HybridError('Request too large')
                    value=json.loads(data); result=broker.tool(value['token'],value['operation'],value.get('arguments',{}))
                except Exception as e: result={'error': str(e) if isinstance(e,HybridError) else 'Build bridge unavailable'}
                self.wfile.write(json.dumps(result,ensure_ascii=False).encode()+b'\n')
        class Server(socketserver.ThreadingUnixStreamServer): daemon_threads=True
        self.server=Server(self.path,Handler); os.chmod(self.path,0o600)
        threading.Thread(target=self.server.serve_forever,daemon=True).start()

    def begin(self, sid, review_token):
        token=secrets.token_urlsafe(32); file=Path(self.directory.name)/(str(uuid.uuid4())+'.json')
        with self.lock: self.contexts[token]=(sid,review_token,file)
        file.write_text(json.dumps({'socket':self.path,'token':token})); file.chmod(0o600)
        return token,file

    def finish(self, token):
        with self.lock:
            context=self.contexts.pop(token,None)
            if context:
                context[2].unlink(missing_ok=True)
                changed=False
                for job in self.jobs.values():
                    if job['_token']==token and job['state'] in ('queued','running'):
                        job.update(state='cancelled',error='AI turn stopped; do not retry automatically')
                        changed=True
                if changed:
                    self.cond.notify_all()

    def cancel(self, sid):
        with self.lock: tokens=[t for t,c in self.contexts.items() if c[0]==sid]
        for token in tokens:self.finish(token)

    ALLOWED_PLATFORMS = {('macos','x86_64'),('windows','x86_64'),('windows','arm64')}
    ALLOWED_TOOLS = ('swift','xcodebuild','clang','cmake','node','npm','dotnet','cargo','python3','make','powershell','pwsh','wsl','msbuild')

    def register(self, sid, body):
        self.gateway.get(sid)
        device=body.get('deviceID'); tools=body.get('tools',[])
        platform=body.get('platform'); arch=body.get('architecture')
        try: uuid.UUID(device)
        except (ValueError,TypeError,AttributeError): raise HybridError('Invalid device ID')
        if (platform,arch) not in self.ALLOWED_PLATFORMS:raise HybridError('Expected Intel Mac or Windows PC')
        if not isinstance(tools,list) or len(tools)>20 or any(t not in self.ALLOWED_TOOLS for t in tools):raise HybridError('Invalid toolchains')
        with self.lock:
            self.devices[(sid,device)]={'deviceID':device,'platform':platform,'architecture':arch,'tools':tools,'seen':time.monotonic()}
        return {'registered':True,'accountProfile':self.gateway.account_profile}

    def online_devices(self, sid):
        with self.lock:
            now = time.monotonic()
            seen = set()
            devices = []
            for target_sid in (sid, '*'):
                for (s, _), d in self.devices.items():
                    if s == target_sid and now - d['seen'] < 15 and d['deviceID'] not in seen:
                        seen.add(d['deviceID'])
                        devices.append({k: v for k, v in d.items() if k != 'seen'})
            return devices

    @staticmethod
    def _project_hints(cwd):
        has_macos = has_windows = has_web = has_native = has_src_dir = False
        try:
            with os.scandir(cwd) as entries:
                for entry in entries:
                    name = entry.name
                    if name.endswith(('.xcodeproj', '.xcworkspace')):
                        has_macos = True
                    elif name.endswith(('.sln', '.csproj')):
                        has_windows = True
                    elif name == 'src':
                        try:
                            if entry.is_dir():
                                has_src_dir = True
                        except OSError:
                            pass
                    elif name in ('Package.swift', 'Directory.Build.props', 'build-manifest.json', 'package.json', 'CMakeLists.txt', 'Cargo.toml'):
                        try:
                            is_file = entry.is_file()
                        except OSError:
                            is_file = False
                        if not is_file:
                            continue
                        if name == 'Package.swift':
                            has_macos = True
                        elif name in ('Directory.Build.props', 'build-manifest.json'):
                            has_windows = True
                        elif name == 'package.json':
                            has_web = True
                        else:
                            has_native = True
        except OSError:
            return []
        if not has_windows and has_src_dir:
            try:
                with os.scandir(os.path.join(cwd, 'src')) as subdirs:
                    for sub in subdirs:
                        try:
                            if not sub.is_dir():
                                continue
                            with os.scandir(sub.path) as children:
                                for child in children:
                                    if child.name.endswith('.csproj'):
                                        has_windows = True
                                        break
                        except OSError:
                            continue
                        if has_windows:
                            break
            except OSError:
                pass
        hints = []
        if has_macos:
            hints.append('macos')
        if has_windows:
            hints.append('windows')
        if has_web:
            hints.append('server-web (unless Electron/macOS/Windows native packaging is requested)')
        if has_native:
            hints.append('server by default; macos/windows for native targets')
        return hints

    def inspect(self, sid, include_hints=True):
        hints = self._project_hints(self.gateway.session_cwd(sid)) if include_hints else []
        devices = self.online_devices(sid)
        return {'devices': devices, 'projectHints': hints, 'server': {'platform': 'linux', 'architecture': os.uname().machine}, 'policy': 'Use the server native terminal for web/Linux tasks. Use build for macOS or Windows native targets; inspect manifests and user intent, not filename alone. Never claim a missing toolchain or offline device is available.'}

    def tool(self,token,operation,args):
        with self.lock: context=self.contexts.get(token)
        if not context:raise HybridError('Expired AI turn')
        sid,review_token,_=context
        if operation=='inspect':return self.inspect(sid, include_hints=not bool((args or {}).get('devicesOnly')))
        if operation!='build':raise HybridError('Unknown build operation')
        command=args.get('command'); artifacts=args.get('artifacts',[]); subdir=args.get('subdirectory','.')
        if not isinstance(command,str) or not command.strip() or len(command.encode())>16000:raise HybridError('Invalid build command')
        if not isinstance(artifacts,list) or len(artifacts)>7:raise HybridError('At most 7 artifact paths')
        for p in [subdir]+artifacts:
            if not _is_safe_relative_path(p):raise HybridError('Paths must be project-relative without parent traversal')
        devices=self.online_devices(sid)
        if not devices:raise HybridError('No online Mac or Windows PC for this conversation. Open the client app and enable AI builds; do not substitute a server build for a native target.')
        device=devices[0]['deviceID']
        # Note: In review mode, the CLI PreToolUse hook (review_hook.py) has ALREADY required and obtained
        # explicit user approval for the `run_command` invocation of `device_tool.py build`. Requiring a second
        # nested approval here blocks `run_command` past its 10s synchronous wait window and causes backgrounding hangs.
        with self.lock:
            if token not in self.contexts:raise HybridError('AI turn ended')
            if any(j['deviceID']==device and j['state'] in ('queued','running') for j in self.jobs.values()):raise HybridError('Mac busy; wait for the existing build')
            if len(self.jobs)>200:
                self.jobs={k:j for k,j in self.jobs.items() if j['state'] in ('queued','running')}
            jid=str(uuid.uuid4()); job={'id':jid,'sessionID':sid,'deviceID':device,'command':command,'subdirectory':subdir,'artifacts':artifacts,'state':'queued','deadline':time.time()+self.timeout,'_token':token,'_lease':time.monotonic()+self.lease}
            self.jobs[jid]=job
        with self.cond:
            while True:
                if job['state'] not in ('queued','running'):
                    return {k:v for k,v in job.items() if not k.startswith('_')}
                now_wall=time.time(); now_mono=time.monotonic()
                if now_wall>job['deadline'] or now_mono>job['_lease']:
                    job.update(state='failed',error='Mac disconnected or timed out; execution may have started. Not retried.')
                    self.cond.notify_all()
                    return {k:v for k,v in job.items() if not k.startswith('_')}
                wait_for=min(job['deadline']-now_wall,job['_lease']-now_mono,0.25)
                self.cond.wait(timeout=max(0.0,wait_for))

    def poll(self,device,body=None):
        with self.lock:
            if isinstance(body,dict) and (body.get('platform'),body.get('architecture')) in self.ALLOWED_PLATFORMS:
                tools=body.get('tools',[])
                if isinstance(tools,list) and len(tools)<=20 and all(t in self.ALLOWED_TOOLS for t in tools):
                    try:
                        uuid.UUID(device)
                        self.devices[('*',device)]={'deviceID':device,'platform':body.get('platform'),'architecture':body.get('architecture'),'tools':tools,'seen':time.monotonic()}
                    except (ValueError,TypeError,AttributeError):
                        pass
            for (sid,did),d in self.devices.items():
                if did==device:d['seen']=time.monotonic()
            for j in self.jobs.values():
                if j['deviceID']==device and j['state']=='queued':
                    if time.monotonic()>j['_lease'] or time.time()>j['deadline']:
                        j.update(state='failed',error='Dispatch expired')
                        self.cond.notify_all()
                        continue
                    j.update(state='running',_nonce=secrets.token_urlsafe(24),_lease=time.monotonic()+self.lease)
                    self.cond.notify_all()
                    return {'job':{k:v for k,v in j.items() if not k.startswith('_')},'lease':j['_nonce'],'accountProfile':self.gateway.account_profile}
        return {'job':None,'accountProfile':self.gateway.account_profile}

    def authorize_snapshot(self,sid,jid,nonce):
        with self.lock:
            j=self.jobs.get(jid)
            if not j or j['sessionID']!=sid or j['state']!='running' or not secrets.compare_digest(nonce,j.get('_nonce','')) or time.monotonic()>j['_lease']:raise HybridError('Snapshot lease invalid')
            return j['subdirectory']

    def update(self,jid,body):
        with self.lock:
            j=self.jobs.get(jid)
            if not j or j['state']!='running' or not secrets.compare_digest(str(body.get('lease','')),j.get('_nonce','')):raise HybridError('Build lease expired; stop local process')
            if time.monotonic()>j['_lease'] or time.time()>j['deadline']:
                j.update(state='failed',error='Build lease expired')
                self.cond.notify_all()
                raise HybridError('Build lease expired; stop local process')
            j['_lease']=time.monotonic()+self.lease
            if not body.get('complete'):
                return {'active':True,'accountProfile':self.gateway.account_profile}
            result=body.get('result',{})
            if not isinstance(result,dict) or len(json.dumps(result).encode())>180000:raise HybridError('Invalid build result')
            attachments=result.get('attachments',[])
            if not isinstance(attachments,list) or len(attachments)>8:raise HybridError('Invalid artifacts')
            sid=j['sessionID']; nonce=j.get('_nonce',''); has_artifacts=bool(j.get('artifacts'))
        resolved_attachments=[self.gateway.attachment(sid,a) for a in attachments]
        with self.lock:
            j=self.jobs.get(jid)
            if not j or j['state']!='running' or not secrets.compare_digest(nonce,j.get('_nonce','')):raise HybridError('Build lease expired; stop local process')
            if time.monotonic()>j['_lease'] or time.time()>j['deadline']:
                j.update(state='failed',error='Build lease expired')
                self.cond.notify_all()
                raise HybridError('Build lease expired; stop local process')
            j.update(state='completed',result=result)
        try:
            if resolved_attachments and has_artifacts:
                infos=[self.gateway.attachment_info(a) for a in resolved_attachments]
                user_artifacts=[
                    info for info in infos
                    if not info.get('name','').lower().endswith(('.log','.txt'))
                    and not info.get('name','').startswith('build-')
                ]
                if user_artifacts:
                    with self.gateway.lock:
                        session=self.gateway.get(sid)
                        if session.get('messages') and session['messages'][-1]['role']=='assistant':
                            message=session['messages'][-1]
                            message.setdefault('attachments',[]).extend(user_artifacts)
                            self.gateway.save(session)
        finally:
            with self.lock:
                self.cond.notify_all()
        return {'active':True,'accountProfile':self.gateway.account_profile}

    def close(self):
        with self.lock: tokens=list(self.contexts)
        for t in tokens:self.finish(t)
        self.server.shutdown();self.server.server_close();self.directory.cleanup()
