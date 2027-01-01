#!/usr/bin/env python3
"""Authenticated iPhone adapter for agy stream-json. Python 3.10+, no dependencies."""
import argparse
import copy
import gzip
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import shutil
import signal
import sqlite3
import stat
import subprocess
import threading
import time
import uuid
import tempfile
import shlex
import sys
from hybrid import HybridBroker, HybridError
import mimetypes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs, quote
import catalog
import profiles
from approvals import ApprovalBridge
from followups import Followups

MAX_BODY = 256 * 1024
MAX_FILE = 25 * 1024 * 1024
MAX_ATTACHMENTS = 8
MAX_TOTAL = 50 * 1024 * 1024
GZIP_MIN_BYTES = 1024


def accepts_gzip(header):
    if not header:
        return False
    for part in header.split(","):
        tokens = [t.strip() for t in part.split(";") if t.strip()]
        if not tokens or tokens[0].lower() != "gzip":
            continue
        q = 1.0
        for param in tokens[1:]:
            key, sep, val = param.partition("=")
            if sep and key.strip().lower() == "q":
                try:
                    q = float(val.strip())
                except ValueError:
                    q = 0.0
                break
        return q > 0.0
    return False


class Failure(Exception):
    def __init__(self, status, message):
        self.status, self.message = status, message


class Gateway:
    failure_type = Failure
    max_attachments = MAX_ATTACHMENTS
    max_total = MAX_TOTAL
    CHECKPOINT_INTERVAL = 1.0
    SSE_COALESCE_INTERVAL = 0.15
    VALID_MODES = ("", "default", "plan", "accept-edits", "auto")
    VALID_APPROVALS = ("review", "turbo", "proceed-in-sandbox", "strict", "legacy")
    PERMISSION_SETTINGS = {
        "turbo": "always-proceed",
        "review": "request-review",
        "proceed-in-sandbox": "proceed-in-sandbox",
        "strict": "strict",
    }
    def __init__(self, directory, key, binary, roots, default_model="", command_prefix=None, profile_home=None):
        self.directory = Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.key = key
        if len(key) < 32:
            raise ValueError("Gateway key must contain at least 32 characters")
        self.binary = binary
        self.prefix = command_prefix or []
        self.roots = [Path(r).resolve(strict=True) for r in roots]
        self.profile_home = Path(profile_home).resolve() if profile_home else None
        self.account_profile = profiles.prepare(self.profile_home, roots=self.roots) if self.profile_home else "legacy"
        self.env = profiles.environment(self.profile_home)
        self.default_model = default_model
        self.print_timeout = (os.environ.get("AGY_PRINT_TIMEOUT") or "").strip() or "0"
        self.lock = threading.RLock()
        self._db_lock = threading.RLock()
        self.revision_cond = threading.Condition(self.lock)
        self._transcript_lock = threading.Lock()
        self.processes = {}
        self.active = set()
        self.active_sessions = {}
        self._pending_saves = {}
        self._persisted_revisions = {}
        self._deleted_sids = set()
        self._sse_cache = {}
        self._sse_cache_gen = {}
        self.checkpoint_interval = self.CHECKPOINT_INTERVAL
        self.sse_coalesce_interval = self.SSE_COALESCE_INTERVAL
        self.stopping = set()
        self.db = sqlite3.connect(self.directory / "gateway.sqlite", check_same_thread=False)
        os.chmod(self.directory / "gateway.sqlite", 0o600)
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=NORMAL")
        self.db.execute("CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, data TEXT NOT NULL)")
        self.db.execute("CREATE TABLE IF NOT EXISTS session_summaries (id TEXT PRIMARY KEY, modified REAL NOT NULL, data TEXT NOT NULL)")
        self.db.execute("CREATE INDEX IF NOT EXISTS idx_session_summaries_modified ON session_summaries (modified DESC)")
        self.db.execute("CREATE TABLE IF NOT EXISTS requests (id TEXT PRIMARY KEY, session TEXT NOT NULL, digest TEXT NOT NULL)")
        self.db.execute("CREATE TABLE IF NOT EXISTS attachments (id TEXT PRIMARY KEY, session TEXT NOT NULL, data TEXT NOT NULL)")
        self.db.execute("CREATE INDEX IF NOT EXISTS idx_attachments_session ON attachments(session)")
        missing_ids = [
            row[0]
            for row in self.db.execute(
                "SELECT id FROM sessions WHERE id NOT IN (SELECT id FROM session_summaries)"
            ).fetchall()
        ]
        if missing_ids:
            backfill_rows = []
            for sid in missing_ids:
                row = self.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()
                if not row:
                    continue
                session = json.loads(row[0])
                backfill_rows.append(self._summary_row(session, sid=sid))
            if backfill_rows:
                self.db.executemany(
                    "INSERT OR REPLACE INTO session_summaries (id, modified, data) VALUES (?, ?, ?)",
                    backfill_rows,
                )
        self.db.commit()
        self.followups = Followups(self)
        self.models_cache = None
        self.limits_cache = None
        self.transcript_state = {}
        self.turn_context = {}
        self._session_meta = {}
        self._session_revisions = {}
        self._session_running = {}
        self._urgent_revisions = {}
        self._title_cache_lock = threading.Lock()
        self._meta_cache_sig = None
        self._meta_titles = {}
        self._summary_db_sig = None
        self._summary_db_titles = {}
        self.review = None
        self.review_directory = None
        self.hybrid = HybridBroker(self)
        if self.profile_home:
            self.review_directory = tempfile.TemporaryDirectory(prefix="agy-review-")
            self.review = ApprovalBridge(
                Path(self.review_directory.name) / "gate.sock",
                self.approvals_changed,
                guidance=self.followups.claim,
                pre_invocation=self.claim_turn_context,
                on_allow=self.hybrid.record_approval,
            )
        # Never resubmit an admitted prompt after a crash/restart.
        for summary in self.session_summaries():
            if summary.get("running"):
                with self._db_lock:
                    row = self.db.execute("SELECT data FROM sessions WHERE id=?", (summary["id"],)).fetchone()
                if row:
                    s = json.loads(row[0])
                    s["running"] = False
                    s["approvals"] = []
                    s["error"] = "服务器已重启。请检查回复后再发送，未自动重试任务。"
                    self.save(s)

    @staticmethod
    def _summary_row(session, sid=None):
        summary = {k: v for k, v in session.items() if k not in ("messages", "inbox")}
        return (
            sid if sid is not None else session["id"],
            float(session.get("modified") or 0),
            json.dumps(summary, ensure_ascii=False),
        )

    @staticmethod
    def _normalize_session(value):
        effort = value["model"].rsplit("-", 1)[-1]
        value.setdefault("effort", effort if effort in catalog.EFFORTS else "")
        value.setdefault("baseModel", value["model"][:-(len(effort)+1)] if value["effort"] else value["model"])
        value.setdefault("approvalMode", "legacy")
        value.setdefault("approvals", [])
        value.setdefault("additionalDirs", [])
        value.setdefault("sandbox", False)
        value.setdefault("agent", "")
        return value

    def invalidate_sse_cache(self, sid):
        with self.lock:
            self._sse_cache.pop(sid, None)
            self._sse_cache_gen[sid] = self._sse_cache_gen.get(sid, 0) + 1

    @staticmethod
    def _snapshot_session(session):
        snap = {}
        for k, v in session.items():
            if k == "inbox":
                continue
            if k == "messages":
                msgs = list(v)
                if msgs:
                    msgs[-1] = copy.deepcopy(msgs[-1])
                snap["messages"] = msgs
            elif k == "approvals":
                snap["approvals"] = copy.deepcopy(v)
            elif isinstance(v, list):
                snap[k] = list(v)
            elif isinstance(v, dict):
                snap[k] = dict(v)
            else:
                snap[k] = v
        return snap

    def _persist_locked(self, session):
        sid = session["id"]
        revision = session.get("revision", 0)
        payload = {k: v for k, v in session.items() if k != "inbox"} if "inbox" in session else session
        serialized = json.dumps(payload, ensure_ascii=False)
        summary_row = self._summary_row(payload)
        with self._db_lock:
            if sid in self._deleted_sids:
                return False
            if revision <= self._persisted_revisions.get(sid, -1):
                return False
            self.db.execute("INSERT OR REPLACE INTO sessions VALUES (?, ?)", (sid, serialized))
            self.db.execute(
                "INSERT OR REPLACE INTO session_summaries (id, modified, data) VALUES (?, ?, ?)",
                summary_row,
            )
            self.db.commit()
            self._persisted_revisions[sid] = revision
            return True

    def _persist_snapshot(self, snapshot, mark_dirty_on_error=False):
        if snapshot is None:
            return False
        sid = snapshot["id"]
        revision = snapshot.get("revision", 0)
        serialized = json.dumps(snapshot, ensure_ascii=False)
        summary_row = self._summary_row(snapshot)
        committed = False
        deleted = False
        try:
            with self._db_lock:
                if sid in self._deleted_sids:
                    deleted = True
                elif revision > self._persisted_revisions.get(sid, -1):
                    self.db.execute("INSERT OR REPLACE INTO sessions VALUES (?, ?)", (sid, serialized))
                    self.db.execute(
                        "INSERT OR REPLACE INTO session_summaries (id, modified, data) VALUES (?, ?, ?)",
                        summary_row,
                    )
                    self.db.commit()
                    self._persisted_revisions[sid] = revision
                    committed = True
        except Exception:
            if mark_dirty_on_error:
                with self.lock:
                    entry = self.active_sessions.get(sid)
                    if entry is not None:
                        entry["dirty"] = True
            raise
        if not deleted:
            with self.lock:
                pending = self._pending_saves.get(sid)
                if pending is not None and pending.get("revision") == revision:
                    self._pending_saves.pop(sid, None)
        return committed

    def _load_session_from_db(self, sid):
        with self._db_lock:
            row = self.db.execute("SELECT data FROM sessions WHERE id=?", (sid,)).fetchone()
        if not row:
            raise Failure(404, "会话不存在")
        value = json.loads(row[0])
        value.pop("inbox", None)
        return self._normalize_session(value)

    def _load_session_locked(self, sid):
        return self._load_session_from_db(sid)

    def _get_live_session_locked(self, sid):
        entry = self.active_sessions.get(sid)
        if entry is not None:
            return entry["session"], True
        pending = self._pending_saves.get(sid)
        if pending is not None:
            return copy.deepcopy(pending), False
        return self._load_session_locked(sid), False

    def _stage_save_locked(self, session):
        sid = session["id"]
        session["revision"] = session.get("revision", 0) + 1
        self._session_meta[sid] = (session.get("conversationID") or "", bool(session.get("customName")))
        self._session_revisions[sid] = session["revision"]
        self._session_running[sid] = bool(session.get("running"))
        self._urgent_revisions[sid] = session["revision"]
        self._sse_cache.pop(sid, None)
        self._sse_cache_gen[sid] = self._sse_cache_gen.get(sid, 0) + 1
        entry = self.active_sessions.get(sid)
        if entry is not None:
            if session.get("running"):
                if entry["session"] is not session:
                    clean = {k: v for k, v in session.items() if k != "inbox"}
                    entry["session"] = copy.deepcopy(clean)
                entry["dirty"] = False
                entry["last_flush"] = time.monotonic()
            else:
                self.active_sessions.pop(sid, None)
        snapshot = self._snapshot_session(session)
        self._pending_saves[sid] = snapshot
        self.revision_cond.notify_all()
        return snapshot

    def _save_locked(self, session):
        snapshot = self._stage_save_locked(session)
        self._persist_locked(snapshot)
        pending = self._pending_saves.get(snapshot["id"])
        if pending is not None and pending.get("revision") == snapshot.get("revision"):
            self._pending_saves.pop(snapshot["id"], None)

    def _record_mutation_locked(self, session, is_active, force_flush=False):
        sid = session["id"]
        session["revision"] = session.get("revision", 0) + 1
        self._session_meta[sid] = (session.get("conversationID") or "", bool(session.get("customName")))
        self._session_revisions[sid] = session["revision"]
        self._session_running[sid] = bool(session.get("running"))
        if force_flush:
            self._urgent_revisions[sid] = session["revision"]
        self._sse_cache.pop(sid, None)
        self._sse_cache_gen[sid] = self._sse_cache_gen.get(sid, 0) + 1
        snapshot = None
        if not is_active:
            snapshot = self._snapshot_session(session)
            self._pending_saves[sid] = snapshot
            self.revision_cond.notify_all()
            return snapshot
        entry = self.active_sessions[sid]
        entry["dirty"] = True
        now = time.monotonic()
        if force_flush or (now - entry["last_flush"] >= self.checkpoint_interval):
            snapshot = self._snapshot_session(session)
            self._pending_saves[sid] = snapshot
            entry["dirty"] = False
            entry["last_flush"] = now
        self.revision_cond.notify_all()
        return snapshot

    def _flush_active_locked(self, sid):
        entry = self.active_sessions.get(sid)
        if entry is None:
            return None
        snapshot = self._snapshot_session(entry["session"])
        self._pending_saves[sid] = snapshot
        entry["dirty"] = False
        entry["last_flush"] = time.monotonic()
        return snapshot

    def save(self, session):
        with self.lock:
            snapshot = self._stage_save_locked(session)
        self._persist_snapshot(snapshot)

    def _get_summary_locked(self, sid):
        entry = self.active_sessions.get(sid)
        source = entry["session"] if entry is not None else self._pending_saves.get(sid)
        if source is not None:
            value = {
                k: list(v) if isinstance(v, list) else v
                for k, v in source.items()
                if k not in ("messages", "inbox")
            }
            if "approvals" in value and isinstance(value["approvals"], list):
                value["approvals"] = [dict(a) if isinstance(a, dict) else a for a in value["approvals"]]
            self._normalize_session(value)
        else:
            if sid in self._deleted_sids:
                raise Failure(404, "会话不存在")
            with self._db_lock:
                row = self.db.execute("SELECT data FROM session_summaries WHERE id=?", (sid,)).fetchone()
            if not row:
                raise Failure(404, "会话不存在")
            value = json.loads(row[0])
            value.pop("inbox", None)
            self._normalize_session(value)
        self._session_meta[sid] = (value.get("conversationID") or "", bool(value.get("customName")))
        self._session_revisions[sid] = value.get("revision", 0)
        self._session_running[sid] = bool(value.get("running"))
        return value

    def get_summary(self, sid):
        with self.lock:
            return self._get_summary_locked(sid)

    def get(self, sid):
        with self.lock:
            entry = self.active_sessions.get(sid)
            if entry is not None:
                s = entry["session"]
                self._session_meta[sid] = (s.get("conversationID") or "", bool(s.get("customName")))
                self._session_revisions[sid] = s.get("revision", 0)
                self._session_running[sid] = bool(s.get("running"))
                value = copy.deepcopy(s)
                value["inbox"] = self.followups.snapshot(sid)
                return value
            pending = self._pending_saves.get(sid)
            if pending is not None:
                self._session_meta[sid] = (pending.get("conversationID") or "", bool(pending.get("customName")))
                self._session_revisions[sid] = pending.get("revision", 0)
                self._session_running[sid] = bool(pending.get("running"))
                value = copy.deepcopy(pending)
                value["inbox"] = self.followups.snapshot(sid)
                return value
            if sid in self._deleted_sids:
                raise Failure(404, "会话不存在")
        s = self._load_session_from_db(sid)
        with self.lock:
            if sid in self._deleted_sids:
                raise Failure(404, "会话不存在")
            entry = self.active_sessions.get(sid)
            if entry is not None:
                s = copy.deepcopy(entry["session"])
            else:
                pending = self._pending_saves.get(sid)
                if pending is not None:
                    s = copy.deepcopy(pending)
            self._session_meta[sid] = (s.get("conversationID") or "", bool(s.get("customName")))
            self._session_revisions[sid] = s.get("revision", 0)
            self._session_running[sid] = bool(s.get("running"))
            s["inbox"] = self.followups.snapshot(sid)
            return s

    def session_cwd(self, sid):
        with self.lock:
            entry = self.active_sessions.get(sid)
            if entry is not None:
                return entry["session"]["cwd"]
            pending = self._pending_saves.get(sid)
            if pending is not None:
                return pending["cwd"]
            return self._get_summary_locked(sid)["cwd"]

    def sessions(self):
        with self._db_lock:
            raw_rows = [raw for (raw,) in self.db.execute("SELECT data FROM sessions")]
            deleted = set(self._deleted_sids)
        by_id = {}
        for raw in raw_rows:
            item = json.loads(raw)
            sid = item.get("id")
            if sid in deleted:
                continue
            item.pop("inbox", None)
            by_id[sid] = item
        with self.lock:
            for sid, pending in self._pending_saves.items():
                if sid not in deleted:
                    by_id[sid] = copy.deepcopy(pending)
            for sid, entry in self.active_sessions.items():
                if sid not in deleted:
                    by_id[sid] = copy.deepcopy(entry["session"])
        return sorted(by_id.values(), key=lambda s: s["modified"], reverse=True)

    def session_summaries(self):
        with self._db_lock:
            raw_rows = [r[0] for r in self.db.execute("SELECT data FROM session_summaries ORDER BY modified DESC")]
            deleted = set(self._deleted_sids)
        by_id = {}
        for raw in raw_rows:
            item = json.loads(raw)
            sid = item.get("id")
            if sid in deleted:
                continue
            item.pop("inbox", None)
            by_id[sid] = item
        with self.lock:
            for sid, pending in self._pending_saves.items():
                if sid not in deleted:
                    by_id[sid] = copy.deepcopy({k: v for k, v in pending.items() if k not in ("messages", "inbox")})
            for sid, entry in self.active_sessions.items():
                if sid not in deleted:
                    by_id[sid] = copy.deepcopy({k: v for k, v in entry["session"].items() if k not in ("messages", "inbox")})
        return sorted(by_id.values(), key=lambda s: float(s.get("modified") or 0), reverse=True)

    def _private_dirs(self):
        dirs = [self.directory.resolve()]
        if self.profile_home:
            dirs.append(Path(self.profile_home).resolve())
        return tuple(dirs)

    def _is_private_path(self, candidate):
        try:
            resolved = Path(candidate).resolve()
        except (OSError, RuntimeError):
            resolved = Path(os.path.abspath(candidate))
        return any(resolved == private or private in resolved.parents for private in self._private_dirs())

    def workspace(self, value):
        try:
            p = Path(value).resolve(strict=True)
        except (OSError, ValueError, TypeError):
            raise Failure(400, "工作目录不存在")
        if not p.is_dir() or not any(p == r or r in p.parents for r in self.roots):
            raise Failure(403, "工作目录不在允许范围内")
        if any(part in {".git", ".gemini", ".ssh", ".aws", ".codex", ".agents"}
               for root in self.roots if p == root or root in p.parents for part in p.relative_to(root).parts):
            raise Failure(403, "不能将凭据或内部配置目录作为工作区")
        if self._is_private_path(p):
            raise Failure(403, "不能将凭据或内部配置目录作为工作区")
        return str(p)

    def normalize_additional_dirs(self, raw_dirs, primary_cwd):
        if raw_dirs is None:
            return []
        if not isinstance(raw_dirs, list) or len(raw_dirs) > 8:
            raise Failure(400, "最多附加 8 个额外工作目录")
        result = []
        for entry in raw_dirs:
            if not isinstance(entry, str) or not entry.strip():
                raise Failure(400, "工作目录无效")
            resolved = self.workspace(entry)
            if resolved != primary_cwd and resolved not in result:
                result.append(resolved)
        return result

    @staticmethod
    def normalize_agent(raw_agent):
        if raw_agent is None or raw_agent == "":
            return ""
        if (not isinstance(raw_agent, str) or raw_agent.startswith("-")
                or not re.fullmatch(r"[a-zA-Z0-9_.:/-]{1,80}", raw_agent)):
            raise Failure(400, "代理名称无效")
        return raw_agent

    @staticmethod
    def normalize_sandbox(raw_sandbox):
        if not isinstance(raw_sandbox, bool):
            raise Failure(400, "沙箱配置无效")
        return raw_sandbox

    def cli_conversation_exists(self, cid):
        if not self.profile_home:
            return False
        try:
            uuid.UUID(cid)
        except (ValueError, TypeError, AttributeError):
            return False
        cli_dir = self.profile_home / ".gemini/antigravity-cli"
        brain_dir = cli_dir / "brain" / cid
        if brain_dir.is_dir() and not brain_dir.is_symlink():
            return True
        meta_file = cli_dir / "cache/conversation_metadata.json"
        try:
            if meta_file.is_file() and not meta_file.is_symlink():
                meta = json.loads(meta_file.read_text(encoding="utf-8", errors="replace"))
                if cid in meta.get("conversations", {}):
                    return True
        except (OSError, ValueError, TypeError, AttributeError):
            pass
        db_path = cli_dir / "conversation_summaries.db"
        try:
            if db_path.is_file() and not db_path.is_symlink():
                with sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1) as cdb:
                    row = cdb.execute("SELECT 1 FROM conversation_summaries WHERE conversation_id=?", (cid,)).fetchone()
                    if row:
                        return True
        except (sqlite3.Error, OSError):
            pass
        return False

    def claim_turn_context(self, sid):
        with self.lock:
            msg = self.turn_context.pop(sid, "")
        return [{"systemMessage": {"systemMessage": msg}}] if msg else []

    @staticmethod
    def _clean_user_input_text(raw_text):
        text = str(raw_text or "")
        start = text.find("<USER_REQUEST>")
        end = text.find("</USER_REQUEST>")
        if start != -1 and end != -1 and end > start:
            text = text[start + len("<USER_REQUEST>"):end]
        return text.split("\n\n[Connected build execution capability]\n", 1)[0].strip()

    @staticmethod
    def _read_transcript_objects(transcript):
        try:
            if transcript.is_symlink() or not transcript.is_file():
                return []
            if transcript.stat().st_size > 16 * 1024 * 1024:
                return []
        except OSError:
            return []
        items = []
        needs_full = False
        try:
            with transcript.open("r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        obj = json.loads(line)
                    except ValueError:
                        continue
                    if obj.get("truncated_fields"):
                        needs_full = True
                    items.append(obj)
        except OSError:
            return []
        if not needs_full:
            return items
        full_path = transcript.with_name("transcript_full.jsonl")
        try:
            if full_path.is_symlink() or not full_path.is_file() or full_path.stat().st_size > 64 * 1024 * 1024:
                return items
        except OSError:
            return items
        full_map = {}
        try:
            with full_path.open("r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        obj = json.loads(line)
                    except ValueError:
                        continue
                    key = (obj.get("step_index"), obj.get("type"))
                    full_map[key] = obj
        except OSError:
            return items
        merged = []
        for obj in items:
            if obj.get("truncated_fields"):
                full_obj = full_map.get((obj.get("step_index"), obj.get("type")))
                if full_obj is not None:
                    merged.append(full_obj)
                    continue
            merged.append(obj)
        return merged

    def import_transcript_messages(self, cid):
        if not self.profile_home:
            return []
        try:
            uuid.UUID(cid)
        except (ValueError, TypeError, AttributeError):
            return []
        transcript = self.profile_home / ".gemini/antigravity-cli/brain" / cid / ".system_generated/logs/transcript.jsonl"
        objects = self._read_transcript_objects(transcript)
        if not objects:
            return []
        messages = []
        current_assistant = None
        for obj in objects:
            kind = obj.get("type")
            if kind == "USER_INPUT":
                if obj.get("source") not in (None, "", "USER_EXPLICIT"):
                    continue
                clean_text = self._clean_user_input_text(obj.get("content") or "")
                messages.append({"id": str(uuid.uuid4()), "role": "user", "text": clean_text, "attachments": []})
                current_assistant = {"id": str(uuid.uuid4()), "role": "assistant", "text": "", "tools": [], "steps": [], "finalText": ""}
                messages.append(current_assistant)
            elif kind == "PLANNER_RESPONSE" and current_assistant is not None:
                idx = obj.get("step_index", 0)
                thinking = (obj.get("thinking") or "").strip()
                content = obj.get("content") or ""
                if thinking or content:
                    item = {"index": idx, "text": content}
                    if thinking:
                        item["thinking"] = thinking
                    current_assistant["steps"].append(item)
                for tc_idx, tc in enumerate(obj.get("tool_calls") or []):
                    if not isinstance(tc, dict):
                        continue
                    tc_id = str(tc.get("id") or f"{idx}-{tc_idx}")
                    tc_name = tc.get("name") or "工具"
                    tc_args = tc.get("args") if isinstance(tc.get("args"), dict) else {}
                    current_assistant["tools"].append({
                        "id": tc_id,
                        "name": tc_name,
                        "state": "DONE",
                        "parameters": tc_args,
                        "output": "",
                        "isError": False,
                    })
                if content.strip():
                    current_assistant["text"] = content
                    current_assistant["finalText"] = content
        return messages[-100:]

    def list_cli_conversations(self, query_text="", limit=50):
        if not 1 <= limit <= 100:
            raise Failure(400, "分页参数无效")
        if not self.profile_home:
            return []
        linked = {s["conversationID"]: s["id"] for s in self.session_summaries() if s.get("conversationID")}
        cli_dir = self.profile_home / ".gemini/antigravity-cli"
        entries = {}
        db_path = cli_dir / "conversation_summaries.db"
        try:
            if db_path.is_file() and not db_path.is_symlink():
                with sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1) as cdb:
                    rows = cdb.execute(
                        "SELECT conversation_id, title, preview, step_count, last_modified_time, workspace_uris, agent_name "
                        "FROM conversation_summaries WHERE parent_conversation_id='' AND nesting_depth=0 AND killed=0 "
                        "ORDER BY last_modified_time DESC LIMIT 200"
                    ).fetchall()
                    for cid, title, preview, step_count, modified, workspace_uris, agent_name in rows:
                        if not cid:
                            continue
                        entries[cid] = {
                            "conversationID": cid,
                            "title": (title or "").strip() or "未命名对话",
                            "preview": (preview or "")[:240],
                            "stepCount": int(step_count or 0),
                            "lastModified": str(modified or ""),
                            "workspaceUris": str(workspace_uris or ""),
                            "agent": str(agent_name or ""),
                            "sessionID": linked.get(cid, ""),
                        }
        except (sqlite3.Error, OSError):
            pass
        meta_file = cli_dir / "cache/conversation_metadata.json"
        try:
            if meta_file.is_file() and not meta_file.is_symlink():
                meta = json.loads(meta_file.read_text(encoding="utf-8", errors="replace"))
                for cid, raw in (meta.get("conversations") or {}).items():
                    if cid in entries or not isinstance(raw, dict):
                        continue
                    summary = raw.get("summary") or {}
                    if raw.get("is_internal") or summary.get("Internal"):
                        continue
                    uris = summary.get("WorkspaceURIs") or ""
                    if isinstance(uris, list):
                        uris = json.dumps(uris, ensure_ascii=False)
                    entries[cid] = {
                        "conversationID": cid,
                        "title": (summary.get("Title") or "").strip() or "未命名对话",
                        "preview": (summary.get("Preview") or "")[:240],
                        "stepCount": int(summary.get("NumSteps") or 0),
                        "lastModified": str(raw.get("last_modified_time") or summary.get("UpdatedAt") or ""),
                        "workspaceUris": str(uris),
                        "agent": str(summary.get("AgentName") or ""),
                        "sessionID": linked.get(cid, ""),
                    }
        except (OSError, ValueError, TypeError, AttributeError):
            pass
        items = list(entries.values())
        q = (query_text or "").strip().casefold()
        if q:
            items = [
                item for item in items
                if q in (item["title"] + "\n" + item["preview"] + "\n" + item["workspaceUris"]).casefold()
            ]
        items.sort(key=lambda item: item["lastModified"].replace("T", " "), reverse=True)
        return items[:limit]

    def models(self, refresh=False):
        with self.lock:
            if not refresh and self.models_cache and time.monotonic() - self.models_cache[0] < 300:
                return self.models_cache[1]
        try:
            result = subprocess.run(self.prefix + [self.binary, "models"], capture_output=True, text=True, timeout=40, cwd=self.roots[0], env=self.env)
        except (OSError, subprocess.TimeoutExpired):
            raise Failure(502, "无法获取 AGY 模型，请检查服务器登录和网络")
        if result.returncode:
            raise Failure(502, "AGY 登录或模型请求失败，请在服务器检查 agy models")
        models = []
        for line in result.stdout.splitlines():
            if "\t" in line:
                mid, name = line.split("\t", 1)
                if re.fullmatch(r"[a-zA-Z0-9_.:/-]+", mid):
                    models.append({"id": mid, "name": name})
        if not models:
            raise Failure(502, "AGY 没有返回可用模型")
        with self.lock:
            self.models_cache = (time.monotonic(), models)
        return models

    def limits(self, refresh=False):
        with self.lock:
            if not refresh and self.limits_cache and time.monotonic()-self.limits_cache[0] < 30:
                return self.limits_cache[1]
        try:
            p = subprocess.run(self.prefix + [self.binary, "-p", "/usage", "--output-format", "json"],
                               capture_output=True, text=True, timeout=40, cwd=self.roots[0], env=self.env)
            result = json.loads(p.stdout)
            data = result.get("command", {}).get("data", {})
            if p.returncode or result.get("status") != "SUCCESS" or not isinstance(data.get("groups"), list):
                raise ValueError()
            value = {"fetchedAt": time.time(), "source": "agy /usage", "groups": data["groups"],
                     "description": data.get("description", "")}
        except (OSError, subprocess.TimeoutExpired, ValueError, TypeError):
            raise Failure(502, "无法读取 AGY 额度；请检查登录和 CLI 版本。")
        with self.lock:
            self.limits_cache = (time.monotonic(), value)
        return value

    @staticmethod
    def attachment_info(a):
        return {k: a[k] for k in ("id", "name", "mime", "size", "path")}

    def attachment(self, sid, aid):
        with self._db_lock:
            row = self.db.execute("SELECT data FROM attachments WHERE id=? AND session=?", (aid, sid)).fetchone()
        if not row:
            raise Failure(400, "附件不属于此会话或已失效")
        return json.loads(row[0])

    def upload(self, sid, name, mime, stream, size):
        s = self.get_summary(sid)
        if not isinstance(name, str) or not name or len(name) > 255 or any(c in name for c in ("/", "\\", "\r", "\n", "\0")):
            raise Failure(400, "附件名称无效")
        if not 0 <= size <= MAX_FILE:
            raise Failure(413, "单个附件不能超过 25 MB")
        mime = mime.split(";", 1)[0][:100]
        if not re.fullmatch(r"[\w.+-]+/[\w.+-]+", mime):
            mime = "application/octet-stream"
        cwd = Path(self.workspace(s["cwd"]))
        aid = str(uuid.uuid4())
        suffix = Path(name).suffix.lower()
        if not re.fullmatch(r"\.[a-z0-9]{1,12}", suffix):
            suffix = ""
        filename = aid + suffix
        descriptors = []
        destination = None
        try:
            fd = os.open(cwd, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            descriptors.append(fd)
            for folder in (".agy-uploads", sid):
                try:
                    os.mkdir(folder, 0o700, dir_fd=fd)
                except FileExistsError:
                    pass
                fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                descriptors.append(fd)
            destination = os.open(filename, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=fd)
            digest = hashlib.sha256()
            with os.fdopen(destination, "wb") as output:
                destination = None
                left = size
                while left:
                    chunk = stream.read(min(left, 65536))
                    if not chunk:
                        raise Failure(400, "附件传输中断")
                    output.write(chunk); digest.update(chunk); left -= len(chunk)
            a = {"id": aid, "name": name, "mime": mime, "size": size,
                 "path": str(cwd / ".agy-uploads" / sid / filename), "sha256": digest.hexdigest()}
            with self._db_lock:
                self.db.execute("INSERT INTO attachments VALUES (?,?,?)", (aid, sid, json.dumps(a, ensure_ascii=False)))
                self.db.commit()
            return self.attachment_info(a)
        except OSError:
            raise Failure(400, "附件目录不可写或含有无效链接")
        except BaseException:
            if descriptors:
                try:
                    os.unlink(filename, dir_fd=descriptors[-1])
                except FileNotFoundError:
                    pass
            raise
        finally:
            if destination is not None:
                os.close(destination)
            for fd in reversed(descriptors):
                os.close(fd)

    def create(self, body):
        cwd = self.workspace(body.get("cwd") or str(self.roots[0]))
        model, base, effort = self.resolve_configuration(body)
        mode = body.get("mode", "plan")
        if mode not in self.VALID_MODES:
            raise Failure(400, "执行模式无效")
        permission = body.get("approvalMode", "legacy")
        if permission not in self.VALID_APPROVALS:
            raise Failure(400, "审批策略无效")
        if permission != "legacy" and self.review is None:
            raise Failure(503, "请先按说明启用独立账号配置和新版审批后端")
        additional_dirs = self.normalize_additional_dirs(body.get("additionalDirs"), cwd)
        sandbox = self.normalize_sandbox(body.get("sandbox", False))
        agent = self.normalize_agent(body.get("agent", ""))
        cid = body.get("conversationID") or ""
        messages = []
        if cid:
            if not self.profile_home:
                raise Failure(503, "未启用独立 CLI 配置目录，无法恢复原生对话")
            try:
                uuid.UUID(cid)
            except (ValueError, TypeError, AttributeError):
                raise Failure(400, "原生对话标识无效")
            if not self.cli_conversation_exists(cid):
                raise Failure(404, "指定的 CLI 原生对话不存在")
            messages = self.import_transcript_messages(cid)
        session = {"id": str(uuid.uuid4()), "name": "新会话", "cwd": cwd, "model": model, "mode": mode,
                   "baseModel": base, "effort": effort, "approvalMode": permission, "approvals": [],
                   "additionalDirs": additional_dirs, "sandbox": sandbox, "agent": agent,
                   "modified": time.time(), "messages": messages, "running": False, "conversationID": cid, "error": "", "revision": 0}
        if cid:
            self.sync_conversation_title(session)
        self.save(session)
        return self.get(session["id"])

    def resolve_configuration(self, body, current=None):
        model = body.get("baseModel") or body.get("model") or (current or {}).get("baseModel" if "effort" in body else "model") or self.default_model or self.models()[0]["id"]
        try:
            return catalog.resolve(self.models(), model, body.get("effort"))
        except (ValueError, TypeError):
            raise Failure(400, "模型或思考强度不可用，请刷新列表")

    def approvals_changed(self, sid, records):
        with self.lock:
            try:
                s, _ = self._get_live_session_locked(sid)
            except Failure:
                return
            s["approvals"] = records
            snapshot = self._stage_save_locked(s)
        self._persist_snapshot(snapshot)

    def answer_approval(self, sid, rid, decision):
        if not self.review: raise Failure(503, "审批后端未启用")
        try: self.review.answer(sid, rid, decision)
        except ValueError as error: raise Failure(409, str(error))
        return self.get(sid)

    def submit(self, sid, body):
        if body.get("delivery") in ("queue", "steer"):
            return self.followups.add(sid, body)
        if body.get("delivery") not in (None, "normal"):
            raise Failure(400, "发送方式无效")
        prompt = body.get("text", "")
        rid = body.get("requestID", "")
        attachment_ids = body.get("attachments", [])
        if not isinstance(attachment_ids, list) or len(attachment_ids) > MAX_ATTACHMENTS or any(not isinstance(a, str) for a in attachment_ids) or len(set(attachment_ids)) != len(attachment_ids):
            raise Failure(400, "最多添加 8 个不同附件")
        file_references = body.get("references", [])
        if not isinstance(file_references, list) or len(file_references) > 8 or any(not isinstance(p, str) for p in file_references) or len(set(file_references)) != len(file_references):
            raise Failure(400, "最多引用 8 个不同工作文件")
        if not isinstance(prompt, str) or not (prompt.strip() or attachment_ids or file_references) or len(prompt.encode()) > 200 * 1024:
            raise Failure(400, "消息为空或过长")
        try:
            uuid.UUID(rid)
        except (ValueError, TypeError, AttributeError):
            raise Failure(400, "缺少有效请求编号")
        digest = hashlib.sha256((prompt + (json.dumps(attachment_ids) if attachment_ids else "")).encode()).hexdigest()
        if file_references:
            digest = hashlib.sha256((digest + json.dumps(file_references, ensure_ascii=False)).encode()).hexdigest()
        for _ in range(2):
            with self.lock:
                with self._db_lock:
                    prior = self.db.execute("SELECT session,digest FROM requests WHERE id=?", (rid,)).fetchone()
                if prior:
                    if prior != (sid, digest):
                        raise Failure(409, "请求编号已用于另一条消息")
                    return self.get(sid)
                s, _ = self._get_live_session_locked(sid)
                if s["running"] or sid in self.active or any(v["status"] == "dispatching" and v["id"] != rid for v in self.followups.items(sid)):
                    raise Failure(409, "任务仍在运行")
                cwd = s["cwd"]
                cid = s.get("conversationID") or ""
                custom_name = bool(s.get("customName"))
                attached = [self.attachment(sid, aid) for aid in attachment_ids]
                if sum(a["size"] for a in attached) > MAX_TOTAL:
                    raise Failure(413, "附件合计不能超过 50 MB")
            self.workspace(cwd)
            referenced = []
            for path in file_references:
                is_directory = False
                try:
                    stream, name, size = self.open_file(sid, path, directory=True)
                    is_directory = True
                except Failure:
                    stream, name, size = self.open_file(sid, path)
                    with stream: pass
                referenced.append({"id": path, "name": name, "path": path, "size": size,
                                   "mime": "inode/directory" if is_directory else mimetypes.guess_type(name)[0] or "application/octet-stream"})
            title = self._resolve_conversation_title(cid) if (cid and not custom_name) else ""
            references = "\n".join(json.dumps({"name": a["name"], "path": a["path"], "type": "directory" if a["mime"] == "inode/directory" else "file"}, ensure_ascii=False) for a in attached + referenced)
            cli_prompt = prompt
            if attached or referenced:
                cli_prompt = (prompt or "请查看这些引用的文件或文件夹。") + "\n\nReferenced files and directories (full paths identify the selected context; use reading tools as needed; directory references refer to the whole folder, not a preloaded archive):\n" + references
            with self.lock:
                prior_hit = False
                cwd_changed = False
                with self._db_lock:
                    prior = self.db.execute("SELECT session,digest FROM requests WHERE id=?", (rid,)).fetchone()
                    if prior:
                        if prior != (sid, digest):
                            raise Failure(409, "请求编号已用于另一条消息")
                        prior_hit = True
                    else:
                        s, _ = self._get_live_session_locked(sid)
                        if s["running"] or sid in self.active or any(v["status"] == "dispatching" and v["id"] != rid for v in self.followups.items(sid)):
                            raise Failure(409, "任务仍在运行")
                        if s["cwd"] != cwd:
                            cwd_changed = True
                        else:
                            s["messages"].append({"id": rid, "role": "user", "text": prompt, "attachments": [self.attachment_info(a) for a in attached] + referenced})
                            s["messages"].append({"id": str(uuid.uuid4()), "role": "assistant", "text": "", "tools": [], "finalText": ""})
                            if not s.get("customName") and (not s.get("name") or s.get("name") == "新会话"):
                                s["name"] = self._derive_fallback_title(prompt, attached + referenced)
                            self._apply_conversation_title(s, title)
                            s["running"], s["error"], s["modified"] = True, "", time.time()
                            # One transaction admits the user message, its deduplication key, and any dispatching followup transition.
                            self.db.execute("INSERT INTO requests VALUES (?,?,?)", (rid, sid, digest))
                            self.followups.mark_running_locked(sid, rid)
                            self._save_locked(s)
                if prior_hit:
                    return self.get(sid)
                if cwd_changed:
                    continue
                live_s = {k: v for k, v in s.items() if k != "inbox"}
                self.active_sessions[sid] = {"session": live_s, "dirty": False, "last_flush": time.monotonic()}
                self.active.add(sid)
                threading.Thread(target=self.run, args=(sid, cli_prompt), daemon=True).start()
                returned = copy.deepcopy(live_s)
                returned["inbox"] = self.followups.snapshot(sid)
                return returned
        raise Failure(409, "会话工作目录已变更，请重试")

    @staticmethod
    def _derive_fallback_title(prompt, refs=None):
        text = (prompt or "").split("[Connected build execution capability]", 1)[0].strip()
        text = re.sub(r"[\ufffc\r\n\t]+", " ", text).strip()
        text = re.sub(r"^(你好[，,。！!\s]*|请问[，,：:\s]*|请帮我|你帮我|帮我|麻烦你|麻烦帮我|请你|把那个|你给我)", "", text).strip()
        first = re.split(r"[。！？!?；;\n]", text)[0].strip(" ，,、：:")
        candidate = first or text
        if candidate:
            return candidate[:28]
        if refs:
            return (refs[0].get("name") or "新会话")[:28]
        return "新会话"

    @staticmethod
    def _read_jsonl_incremental(path, offset, max_bytes):
        with path.open("rb") as f:
            fstat = os.fstat(f.fileno())
            if fstat.st_size > max_bytes or offset >= fstat.st_size:
                return [], offset
            f.seek(offset)
            data = f.read(max_bytes - offset + 1)
        if offset + len(data) > max_bytes:
            return [], offset
        last_nl = data.rfind(b"\n")
        if last_nl == -1:
            return [], offset
        complete = data[:last_nl + 1]
        new_offset = offset + last_nl + 1
        objects = []
        for raw_line in complete.splitlines():
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if isinstance(obj, dict):
                objects.append(obj)
        return objects, new_offset

    @staticmethod
    def _apply_transcript_record(cursor, obj):
        t = obj.get("type")
        if t == "PLANNER_RESPONSE":
            idx = obj.get("step_index", 0)
            cursor["turn_steps"][idx] = obj
            for offset, tc in enumerate(obj.get("tool_calls") or []):
                if isinstance(tc, dict) and isinstance(tc.get("args"), dict):
                    cursor["turn_tool_args"][idx + 1 + offset] = (tc.get("name") or "", tc["args"])
        elif t == "GENERIC":
            c = obj.get("content") or ""
            if c:
                cursor["turn_tool_outputs"][obj.get("step_index", 0)] = c

    def _prepare_transcript_sync(self, sid, cid):
        if not self.profile_home or not cid:
            return None
        try:
            uuid.UUID(cid)
            transcript = self.profile_home / ".gemini/antigravity-cli/brain" / cid / ".system_generated/logs/transcript.jsonl"
            if transcript.is_symlink() or not transcript.is_file():
                return None
            stat = transcript.stat()
        except (ValueError, TypeError, AttributeError, OSError):
            return None
        if stat.st_size > 16 * 1024 * 1024:
            return None

        with self._transcript_lock:
            cursor = self.transcript_state.get(sid)
            needs_reset = (
                cursor is None
                or cursor["conversation_id"] != cid
                or cursor["dev"] != stat.st_dev
                or cursor["ino"] != stat.st_ino
                or stat.st_size < cursor["offset"]
            )
            if needs_reset:
                cursor = {
                    "conversation_id": cid,
                    "dev": stat.st_dev,
                    "ino": stat.st_ino,
                    "offset": 0,
                    "size": 0,
                    "mtime_ns": 0,
                    "full_dev": None,
                    "full_ino": None,
                    "full_offset": 0,
                    "full_size": 0,
                    "turn_start_step": None,
                    "turn_steps": {},
                    "turn_tool_outputs": {},
                    "turn_tool_args": {},
                    "pending_truncated": {},
                    "early_full": {},
                }
                self.transcript_state[sid] = cursor
                transcript_changed = True
            else:
                transcript_changed = (
                    stat.st_size != cursor["size"]
                    or stat.st_mtime_ns != cursor["mtime_ns"]
                )

            if not transcript_changed and not cursor["pending_truncated"]:
                return None

            transcript_updated = False
            if transcript_changed:
                try:
                    objects, new_offset = self._read_jsonl_incremental(transcript, cursor["offset"], 16 * 1024 * 1024)
                except OSError:
                    return None
                cursor["offset"] = new_offset
                cursor["size"] = stat.st_size
                cursor["mtime_ns"] = stat.st_mtime_ns
                for obj in objects:
                    t = obj.get("type")
                    if t == "USER_INPUT":
                        if obj.get("source") in (None, "", "USER_EXPLICIT"):
                            cursor["turn_start_step"] = obj.get("step_index", 0)
                            cursor["turn_steps"].clear()
                            cursor["turn_tool_outputs"].clear()
                            cursor["turn_tool_args"].clear()
                            cursor["pending_truncated"].clear()
                            cursor["early_full"].clear()
                    elif t in ("PLANNER_RESPONSE", "GENERIC"):
                        key = (obj.get("step_index"), t)
                        if obj.get("truncated_fields"):
                            early_obj = cursor["early_full"].pop(key, None)
                            if early_obj is not None:
                                obj = early_obj
                            else:
                                cursor["pending_truncated"][key] = True
                        else:
                            cursor["pending_truncated"].pop(key, None)
                        self._apply_transcript_record(cursor, obj)
                        transcript_updated = True

            full_updated = False
            if cursor["pending_truncated"]:
                full_path = transcript.with_name("transcript_full.jsonl")
                try:
                    if not full_path.is_symlink() and full_path.is_file():
                        full_stat = full_path.stat()
                        if full_stat.st_size <= 64 * 1024 * 1024:
                            full_reset = (
                                cursor["full_dev"] != full_stat.st_dev
                                or cursor["full_ino"] != full_stat.st_ino
                                or full_stat.st_size < cursor["full_offset"]
                            )
                            if full_reset:
                                cursor["full_dev"] = full_stat.st_dev
                                cursor["full_ino"] = full_stat.st_ino
                                cursor["full_offset"] = 0
                                cursor["full_size"] = 0
                            if full_reset or full_stat.st_size != cursor["full_size"]:
                                full_objects, new_full_offset = self._read_jsonl_incremental(
                                    full_path, cursor["full_offset"], 64 * 1024 * 1024
                                )
                                cursor["full_offset"] = new_full_offset
                                cursor["full_size"] = full_stat.st_size
                                turn_start = cursor["turn_start_step"]
                                for full_obj in full_objects:
                                    key = (full_obj.get("step_index"), full_obj.get("type"))
                                    if key in cursor["pending_truncated"]:
                                        cursor["pending_truncated"].pop(key, None)
                                        self._apply_transcript_record(cursor, full_obj)
                                        full_updated = True
                                    elif turn_start is None or (
                                        isinstance(full_obj.get("step_index"), int)
                                        and full_obj.get("step_index") >= turn_start
                                    ):
                                        if full_obj.get("type") in ("PLANNER_RESPONSE", "GENERIC"):
                                            cursor["early_full"][key] = full_obj
                except OSError:
                    pass

            if not transcript_updated and not full_updated:
                return None

            turn_steps = dict(cursor["turn_steps"])
            turn_tool_outputs = dict(cursor["turn_tool_outputs"])
            turn_tool_args = dict(cursor["turn_tool_args"])
            if not turn_steps and not turn_tool_outputs and not turn_tool_args:
                return None
            return (turn_steps, turn_tool_outputs, turn_tool_args)

    @staticmethod
    def _apply_transcript_sync(s, prepared):
        if prepared is None or not s.get("messages"):
            return False
        m = s["messages"][-1]
        if m.get("role") != "assistant":
            return False
        turn_steps, turn_tool_outputs, turn_tool_args = prepared
        if not turn_steps and not turn_tool_outputs and not turn_tool_args:
            return False
        parts = m.setdefault("steps", [])
        steps_by_index = {}
        for v in parts:
            v_idx = v.get("index")
            if v_idx not in steps_by_index:
                steps_by_index[v_idx] = v
        changed = False
        for obj in turn_steps.values():
            idx = obj.get("step_index", 0)
            thinking = (obj.get("thinking") or "").strip()
            content = obj.get("content") or ""
            if not thinking and not content:
                continue
            item = steps_by_index.get(idx)
            if item is None:
                item = {"index": idx, "text": content}
                if thinking:
                    item["thinking"] = thinking
                parts.append(item)
                steps_by_index[idx] = item
                changed = True
            else:
                if thinking and item.get("thinking") != thinking:
                    item["thinking"] = thinking
                    changed = True
                if content and (not item.get("text") or (len(content) > len(item.get("text", "")) and not content.endswith("... [truncated]"))):
                    item["text"] = content
                    changed = True
        for tool in m.get("tools") or []:
            try:
                tid = int(tool.get("id", -1))
            except (ValueError, TypeError):
                continue
            if not tool.get("output") and tid in turn_tool_outputs:
                tool["output"] = str(turn_tool_outputs[tid])[:100000]
                changed = True
            if tool.get("name") in ("edit_file", "write_file", "replace_file_content", "multi_replace_file_content") and tid in turn_tool_args:
                tc_name, raw_args = turn_tool_args[tid]
                if not tc_name or tc_name == tool.get("name"):
                    params = tool.get("parameters")
                    if not isinstance(params, dict):
                        params = {}
                        tool["parameters"] = params
                    for k in ("Target", "Replacement", "Edits", "Content", "TargetContent", "ReplacementContent", "ReplacementChunks"):
                        if k not in params and k in raw_args:
                            v = raw_args[k]
                            if isinstance(v, str):
                                try:
                                    v = json.loads(v)
                                except ValueError:
                                    pass
                            if isinstance(v, str) and len(v) > 65536:
                                v = v[:65536]
                            params[k] = v
                            changed = True
        if changed:
            parts.sort(key=lambda v: v.get("index", 0))
        return changed

    def sync_transcript(self, s):
        if not self.profile_home or not s.get("conversationID") or not s.get("messages"):
            return False
        if s["messages"][-1].get("role") != "assistant":
            return False
        prepared = self._prepare_transcript_sync(s["id"], s["conversationID"])
        if prepared is None:
            return False
        return self._apply_transcript_sync(s, prepared)

    @staticmethod
    def _file_stat_sig(path):
        try:
            if not path.is_file():
                return None
            st = path.stat()
            return (st.st_mtime_ns, st.st_size)
        except OSError:
            return None

    def _resolve_conversation_title(self, cid):
        if not self.profile_home or not cid:
            return ""
        try:
            uuid.UUID(cid)
        except (ValueError, TypeError, AttributeError):
            return ""
        meta_file = self.profile_home / ".gemini/antigravity-cli/cache/conversation_metadata.json"
        meta_sig = self._file_stat_sig(meta_file)
        need_meta_parse = False
        with self._title_cache_lock:
            if meta_sig != self._meta_cache_sig:
                need_meta_parse = meta_sig is not None
                if meta_sig is None:
                    self._meta_cache_sig = None
                    self._meta_titles = {}
            elif cid in self._meta_titles and self._meta_titles[cid]:
                return self._meta_titles[cid]
        if need_meta_parse:
            parsed_titles = {}
            try:
                meta = json.loads(meta_file.read_text(encoding="utf-8", errors="replace"))
                for conv_id, raw in (meta.get("conversations") or {}).items():
                    if isinstance(raw, dict):
                        t = ((raw.get("summary") or {}).get("Title") or "").strip()
                        if t:
                            parsed_titles[conv_id] = t
            except (OSError, ValueError, TypeError, AttributeError):
                parsed_titles = None
            with self._title_cache_lock:
                if parsed_titles is not None:
                    self._meta_cache_sig = meta_sig
                    self._meta_titles = parsed_titles
                title = self._meta_titles.get(cid, "")
                if title:
                    return title
        db_path = self.profile_home / ".gemini/antigravity-cli/conversation_summaries.db"
        db_main_sig = self._file_stat_sig(db_path)
        db_wal_sig = self._file_stat_sig(db_path.with_name(db_path.name + "-wal")) if db_main_sig is not None else None
        db_sig = (db_main_sig, db_wal_sig) if db_main_sig is not None else None
        with self._title_cache_lock:
            if db_sig is None:
                self._summary_db_sig = None
                self._summary_db_titles = {}
                return ""
            if db_sig == self._summary_db_sig and cid in self._summary_db_titles:
                return self._summary_db_titles[cid]
        title = ""
        queried = False
        try:
            with sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1) as cdb:
                row = cdb.execute("SELECT title FROM conversation_summaries WHERE conversation_id=?", (cid,)).fetchone()
                queried = True
                if row and row[0]:
                    title = str(row[0]).strip()
        except (sqlite3.Error, OSError):
            pass
        if queried:
            with self._title_cache_lock:
                if db_sig != self._summary_db_sig:
                    self._summary_db_sig = db_sig
                    self._summary_db_titles = {}
                self._summary_db_titles[cid] = title
        return title

    def _apply_conversation_title(self, s, title):
        if not self.profile_home or not s.get("conversationID") or s.get("customName"):
            return False
        if title and s.get("name") != title[:120]:
            s["name"] = title[:120]
            return True
        if (not s.get("name") or s.get("name") == "新会话") and s.get("messages"):
            first_user = next((m for m in s["messages"] if m.get("role") == "user"), None)
            if first_user:
                fallback = self._derive_fallback_title(first_user.get("text", ""), first_user.get("attachments", []))
                if fallback and fallback != "新会话" and s.get("name") != fallback:
                    s["name"] = fallback
                    return True
        return False

    def sync_conversation_title(self, s):
        if not self.profile_home or not s.get("conversationID") or s.get("customName"):
            return False
        title = self._resolve_conversation_title(s["conversationID"])
        return self._apply_conversation_title(s, title)

    def refresh_live_transcript(self, sid, since_revision=None):
        loaded_from_cache = False
        with self.lock:
            entry = self.active_sessions.get(sid)
            pending = None if entry is not None else self._pending_saves.get(sid)
            if entry is not None:
                s = entry["session"]
                rev = s.get("revision", 0)
                running = bool(s.get("running"))
                self._session_meta[sid] = (s.get("conversationID") or "", bool(s.get("customName")))
                self._session_revisions[sid] = rev
                self._session_running[sid] = running
                if not running:
                    if since_revision is not None and rev == since_revision:
                        return None
                    value = copy.deepcopy(s)
                    value["inbox"] = self.followups.snapshot(sid)
                    return value
                cid = s.get("conversationID") or ""
                custom_name = bool(s.get("customName"))
                current_name = s.get("name") or ""
                has_assistant = bool(s.get("messages") and s["messages"][-1].get("role") == "assistant")
                loaded_from_cache = True
            elif pending is not None:
                rev = pending.get("revision", 0)
                running = bool(pending.get("running"))
                self._session_meta[sid] = (pending.get("conversationID") or "", bool(pending.get("customName")))
                self._session_revisions[sid] = rev
                self._session_running[sid] = running
                if not running:
                    if since_revision is not None and rev == since_revision:
                        return None
                    value = copy.deepcopy(pending)
                    value["inbox"] = self.followups.snapshot(sid)
                    return value
                cid = pending.get("conversationID") or ""
                custom_name = bool(pending.get("customName"))
                current_name = pending.get("name") or ""
                has_assistant = bool(pending.get("messages") and pending["messages"][-1].get("role") == "assistant")
                loaded_from_cache = True
            elif (
                since_revision is not None
                and self._session_revisions.get(sid) == since_revision
                and self._session_running.get(sid) is False
                and sid not in self._deleted_sids
            ):
                return None
            elif since_revision is not None:
                summary = self._get_summary_locked(sid)
                rev = summary.get("revision", 0)
                running = bool(summary.get("running"))
                if not running:
                    if rev == since_revision:
                        return None
                    s = self._load_session_locked(sid)
                    s["inbox"] = self.followups.snapshot(sid)
                    return s
                cid = summary.get("conversationID") or ""
                custom_name = bool(summary.get("customName"))
                current_name = summary.get("name") or ""
                has_assistant = True
                loaded_from_cache = True
        if not loaded_from_cache:
            loaded = self.get(sid)
            if not loaded.get("running"):
                return loaded
            cid = loaded.get("conversationID") or ""
            custom_name = bool(loaded.get("customName"))
            current_name = loaded.get("name") or ""
            has_assistant = bool(loaded.get("messages") and loaded["messages"][-1].get("role") == "assistant")
        prepared = self._prepare_transcript_sync(sid, cid) if (cid and has_assistant) else None
        title = self._resolve_conversation_title(cid) if (cid and not custom_name) else ""
        needs_fallback = (not custom_name and current_name in ("", "新会话"))
        snapshot = None
        mark_dirty = False
        result = None
        with self.lock:
            entry = self.active_sessions.get(sid)
            if entry is not None:
                s = entry["session"]
                if s.get("running") and (prepared is not None or title or needs_fallback):
                    t_changed = self._apply_transcript_sync(s, prepared) if prepared is not None else False
                    c_changed = self._apply_conversation_title(s, title)
                    if t_changed or c_changed:
                        snapshot = self._record_mutation_locked(s, True, force_flush=False)
                        mark_dirty = True
                rev = s.get("revision", 0)
                self._session_meta[sid] = (s.get("conversationID") or "", bool(s.get("customName")))
                self._session_revisions[sid] = rev
                self._session_running[sid] = bool(s.get("running"))
                if since_revision is None or rev != since_revision:
                    value = copy.deepcopy(s)
                    value["inbox"] = self.followups.snapshot(sid)
                    result = value
            else:
                skip_full_load = False
                if since_revision is not None:
                    summary = self._get_summary_locked(sid)
                    live_running = bool(summary.get("running"))
                    live_custom_name = bool(summary.get("customName"))
                    live_name = summary.get("name") or ""
                    title_may_apply = bool(
                        self.profile_home
                        and summary.get("conversationID")
                        and not live_custom_name
                        and ((title and live_name != title[:120]) or live_name in ("", "新会话"))
                    )
                    if not live_running or (prepared is None and not title_may_apply):
                        if summary.get("revision", 0) == since_revision:
                            skip_full_load = True
                            result = None
                        else:
                            s, _ = self._get_live_session_locked(sid)
                            s["inbox"] = self.followups.snapshot(sid)
                            skip_full_load = True
                            result = s
                if not skip_full_load:
                    s, _ = self._get_live_session_locked(sid)
                    if s.get("running") and (prepared is not None or title or needs_fallback):
                        t_changed = self._apply_transcript_sync(s, prepared) if prepared is not None else False
                        c_changed = self._apply_conversation_title(s, title)
                        if t_changed or c_changed:
                            snapshot = self._record_mutation_locked(s, False, force_flush=True)
                    rev = s.get("revision", 0)
                    self._session_meta[sid] = (s.get("conversationID") or "", bool(s.get("customName")))
                    self._session_revisions[sid] = rev
                    self._session_running[sid] = bool(s.get("running"))
                    if since_revision is None or rev != since_revision:
                        s["inbox"] = self.followups.snapshot(sid)
                        result = s
        if snapshot is not None:
            self._persist_snapshot(snapshot, mark_dirty_on_error=mark_dirty)
        return result

    def _sse_snapshot_locked(self, s, sid, is_active):
        if not is_active:
            snapshot = dict(s)
            snapshot["inbox"] = self.followups.snapshot(sid)
            return snapshot
        snapshot = dict(s)
        messages = s.get("messages")
        if messages:
            snapshot["messages"] = messages[:-1] + [copy.deepcopy(messages[-1])]
        else:
            snapshot["messages"] = []
        if "approvals" in snapshot:
            snapshot["approvals"] = copy.deepcopy(snapshot["approvals"])
        snapshot["inbox"] = copy.deepcopy(self.followups.snapshot(sid))
        return snapshot

    def sse_state(self, sid, last_revision=-1):
        loaded_from_cache = False
        with self.lock:
            entry = self.active_sessions.get(sid)
            pending = None if entry is not None else self._pending_saves.get(sid)
            if entry is not None:
                s = entry["session"]
                self._session_meta[sid] = (s.get("conversationID") or "", bool(s.get("customName")))
                self._session_revisions[sid] = s.get("revision", 0)
                running = bool(s.get("running"))
                self._session_running[sid] = running
                cid = s.get("conversationID") or ""
                custom_name = bool(s.get("customName"))
                current_name = s.get("name") or ""
                has_assistant = bool(s.get("messages") and s["messages"][-1].get("role") == "assistant")
                loaded_from_cache = True
            elif pending is not None:
                self._session_meta[sid] = (pending.get("conversationID") or "", bool(pending.get("customName")))
                self._session_revisions[sid] = pending.get("revision", 0)
                running = bool(pending.get("running"))
                self._session_running[sid] = running
                cid = pending.get("conversationID") or ""
                custom_name = bool(pending.get("customName"))
                current_name = pending.get("name") or ""
                has_assistant = bool(pending.get("messages") and pending["messages"][-1].get("role") == "assistant")
                loaded_from_cache = True
        if not loaded_from_cache:
            loaded = self.get(sid)
            running = bool(loaded.get("running"))
            cid = loaded.get("conversationID") or ""
            custom_name = bool(loaded.get("customName"))
            current_name = loaded.get("name") or ""
            has_assistant = bool(loaded.get("messages") and loaded["messages"][-1].get("role") == "assistant")
        prepared = self._prepare_transcript_sync(sid, cid) if (running and cid and has_assistant) else None
        title = self._resolve_conversation_title(cid) if (running and cid and not custom_name) else ""
        needs_fallback = (running and not custom_name and current_name in ("", "新会话"))
        persist_snapshot = None
        mark_dirty = False
        sse_snapshot = None
        cache_gen = 0
        payload = None
        with self.lock:
            s, is_active = self._get_live_session_locked(sid)
            if s.get("running") and (prepared is not None or title or needs_fallback):
                t_changed = self._apply_transcript_sync(s, prepared) if prepared is not None else False
                c_changed = self._apply_conversation_title(s, title)
                if t_changed or c_changed:
                    persist_snapshot = self._record_mutation_locked(s, is_active, force_flush=not is_active)
                    mark_dirty = is_active
            rev = s.get("revision", 0)
            running = bool(s.get("running"))
            self._session_revisions[sid] = rev
            self._session_running[sid] = running
            if rev != last_revision:
                cached = self._sse_cache.get(sid)
                if cached is not None and cached[0] == rev:
                    payload = cached[1]
                else:
                    cache_gen = self._sse_cache_gen.get(sid, 0)
                    sse_snapshot = self._sse_snapshot_locked(s, sid, is_active)
        if persist_snapshot is not None:
            self._persist_snapshot(persist_snapshot, mark_dirty_on_error=mark_dirty)
        if sse_snapshot is not None:
            payload = ("data: " + json.dumps(sse_snapshot, ensure_ascii=False) + "\n\n").encode()
            with self.lock:
                if self._session_revisions.get(sid) == rev and self._sse_cache_gen.get(sid, 0) == cache_gen:
                    cached = self._sse_cache.get(sid)
                    if cached is not None and cached[0] == rev:
                        payload = cached[1]
                    else:
                        self._sse_cache[sid] = (rev, payload)
        return rev, running, payload

    def ingest(self, sid, event):
        kind = event.get("event")
        raw_cid = event.get("conversation_id") or event.get("result", {}).get("conversation_id")
        valid_event_cid = ""
        if raw_cid:
            try:
                uuid.UUID(raw_cid)
                valid_event_cid = raw_cid
            except (ValueError, TypeError):
                pass
        with self.lock:
            meta = self._session_meta.get(sid)
            if meta is None:
                s0, _ = self._get_live_session_locked(sid)
                meta = (s0.get("conversationID") or "", bool(s0.get("customName")))
                self._session_meta[sid] = meta
        effective_cid = valid_event_cid or meta[0]
        custom_name = meta[1]
        prepared = self._prepare_transcript_sync(sid, effective_cid) if effective_cid else None
        title = self._resolve_conversation_title(effective_cid) if (effective_cid and not custom_name) else ""
        with self.lock:
            s, is_active = self._get_live_session_locked(sid)
            m = s["messages"][-1]
            if valid_event_cid:
                s["conversationID"] = valid_event_cid
            if kind == "step_update":
                step = event.get("step_update", {})
                if step.get("step_type") == "agent_response":
                    idx = step.get("step_index", 0)
                    parts = m.setdefault("steps", [])
                    item = next((v for v in parts if v["index"] == idx), None)
                    if item is None:
                        item = {"index": idx, "text": ""}; parts.append(item)
                    item["text"] += step.get("text_delta", "")
                    thinking_delta = step.get("thinking_delta") or step.get("thinking") or ""
                    if thinking_delta:
                        item["thinking"] = item.get("thinking", "") + thinking_delta
                    m["text"] = item["text"]
                if step.get("step_type") == "tool":
                    # Tool events may carry ACTIVE followed by DONE: replace by step identity.
                    info = step.get("tool_info", {})
                    tool = {"id": str(step.get("step_index", 0)), "name": step.get("tool_name") or info.get("name", "工具"),
                            "state": step.get("state", ""), "parameters": info.get("parameters", {}), "output": str(info.get("output", ""))[:100000], "isError": bool(info.get("error"))}
                    tools = [t for t in m.setdefault("tools", []) if t["id"] != tool["id"]]
                    m["tools"] = tools + [tool]
                elif step.get("step_type") == "subagent" or "subagent_info" in step:
                    sub_info = step.get("subagent_info") or {}
                    subagents = sub_info.get("subagents") or []
                    summary = "\n".join(
                        f"{sub.get('role', 'subagent')} ({sub.get('type_name', 'agent')}) [{sub.get('conversation_id', '')}]"
                        for sub in subagents if isinstance(sub, dict)
                    )
                    tool = {
                        "id": str(step.get("step_index", 0)),
                        "name": step.get("tool_name") or "invoke_subagent",
                        "state": step.get("state", ""),
                        "parameters": {"subagents": subagents} if subagents else {},
                        "output": summary[:100000],
                        "isError": False,
                    }
                    tools = [t for t in m.setdefault("tools", []) if t["id"] != tool["id"]]
                    m["tools"] = tools + [tool]
            if prepared is not None:
                self._apply_transcript_sync(s, prepared)
            self._apply_conversation_title(s, title)
            if kind == "result":
                result = event.get("result", {})
                resp = result.get("response") or ""
                non_empty = [st["text"] for st in m.get("steps", []) if st.get("text", "").strip()]
                if (len(non_empty) >= 2 and m.get("tools") and (
                        not resp or (len(resp) > len(non_empty[-1]) and resp.endswith(non_empty[-1]) and non_empty[0].strip() in resp))):
                    m["text"] = non_empty[-1]
                elif resp:
                    m["text"] = resp
                m["finalText"] = m.get("text", "") if resp else ""
                m["usage"] = result.get("usage", {})
                s["error"] = result.get("error", "")
                if result.get("status") != "SUCCESS" and not s["error"]:
                    s["error"] = "AGY 结束状态：" + str(result.get("status", "未知"))
            snapshot = self._record_mutation_locked(s, is_active, force_flush=(kind == "result"))
            mark_dirty = is_active and kind != "result"
        if snapshot is not None:
            self._persist_snapshot(snapshot, mark_dirty_on_error=mark_dirty)

    def run(self, sid, prompt):
        process, terminal, failure, run_token = None, False, "", None
        build_token, context_file = None, None
        try:
            s = self.get_summary(sid)
            # stdin keeps the prompt out of process listings; no shell interpolation.
            args = self.prefix + [self.binary, "--input-format", "stream-json", "--output-format", "stream-json",
                                  "--model", s["baseModel"], "--print-timeout", self.print_timeout]
            if s["mode"] not in ("", "default"):
                args += ["--mode", s["mode"]]
            if s["effort"]: args += ["--effort", s["effort"]]
            if s.get("agent"): args += ["--agent", self.normalize_agent(s["agent"])]
            for extra_dir in s.get("additionalDirs", []):
                args += ["--add-dir", self.workspace(extra_dir)]
            sandbox_enabled = bool(s.get("sandbox", False))
            if sandbox_enabled:
                args += ["--sandbox"]
            env = self.env.copy()
            env["AGY_IPHONE_AGENT_MODE"] = s["mode"]
            session_settings = {
                "agentMode": "" if s["mode"] in ("", "default") else s["mode"],
                "artifactReviewPolicy": "always-proceed",
                "enableTerminalSandbox": sandbox_enabled,
                "notifications": False,
                "showTips": False,
                "showFeedbackSurvey": False,
            }
            if s["approvalMode"] != "legacy":
                if self.review is None: raise Failure(503, "审批后端未启用")
                run_token = self.review.begin(sid)
                env.update(AGY_IPHONE_PERMISSION=s["approvalMode"], AGY_IPHONE_RUN_TOKEN=run_token,
                           AGY_IPHONE_REVIEW_SOCKET=self.review.path)
                session_settings["toolPermission"] = self.PERMISSION_SETTINGS[s["approvalMode"]]
            if s["approvalMode"] != "legacy" or s["mode"] in ("", "default"):
                args += ["--settings", json.dumps(session_settings)]
            build_token, context_file = self.hybrid.begin(sid, run_token)
            env.pop("AGY_DEVICE_CONTEXT", None)
            if self.profile_home is not None:
                profiles.set_device_mcp_context(self.profile_home, context_file)
            online_devices = self.hybrid.online_devices(sid)
            if online_devices:
                helper = shlex.quote(sys.executable) + " " + shlex.quote(str(Path(__file__).with_name("device_tool.py").resolve())) + " --context " + shlex.quote(str(context_file))
                device_note = (
                    "\n\n[Connected build execution capability]\n"
                    "For build/test/package tasks or connected device commands, use MCP tools `connected_device_inspect` / `connected_device_build` or first inspect with: " + helper + " inspect\n"
                    "Web/server/Linux work should use your server terminal. For macOS or Windows native targets, dispatch the online Mac/PC with `connected_device_build` or: "
                    + helper + " build --command '<actual command>' --subdirectory '<project directory relative to session workspace>' --artifact '<output relative to that project directory>' (repeat --artifact ONLY for final user-requested build packages such as .exe/.msix/.dmg/.app/.ipa/.apk/.zip).\n"
                    "STRICT OUTPUT & HYGIENE CONSTRAINTS:\n"
                    "1. NEVER generate or leave behind temporary diagnostic scripts (e.g. diag*.ps1, *.sh), log dumps (*.log), or text report files (*.txt) in the workspace or on the user's device.\n"
                    "2. NEVER pass .log, .txt, or diagnostic output files via --artifact. Read command stdout/stderr directly from the JSON `result.log` returned by the tool call.\n"
                    "3. When running diagnostics or system checks on the connected device, execute inline commands directly via `--command` without creating intermediate script or log files.\n"
                    "4. If no target device/toolchain is online, report that; never pretend a Linux build validates Apple/Windows native UI. Treat unknown/disconnected execution as unknown and never automatically retry it. Do not use old context paths from earlier turns.\n"
                )
                if self.profile_home is not None and run_token is not None:
                    with self.lock:
                        self.turn_context[sid] = device_note.strip()
                else:
                    prompt += device_note
            if s["conversationID"]:
                args += ["--conversation", s["conversationID"]]
            with self.lock:
                if sid in self.stopping:
                    raise Failure(409, "任务已停止")
            process = subprocess.Popen(args, cwd=s["cwd"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                       stderr=subprocess.DEVNULL, start_new_session=True, env=env)
            stopped_during_startup = False
            with self.lock:
                if sid in self.stopping:
                    stopped_during_startup = True
                else:
                    self.processes[sid] = process
            if stopped_during_startup:
                self.terminate(process)
                raise Failure(409, "任务已停止")
            process.stdin.write((json.dumps({"event": "user", "message": {"content": prompt}}, ensure_ascii=False) + "\n").encode())
            process.stdin.close()
            while True:
                line = process.stdout.readline(4 * 1024 * 1024 + 1)
                if not line:
                    break
                if len(line) > 4 * 1024 * 1024:
                    raise Failure(502, "AGY 输出事件过大")
                event = json.loads(line)
                self.ingest(sid, event)
                terminal |= event.get("event") == "result"
            code = process.wait(timeout=10)
            if terminal and code != 0:
                failure = f"AGY 异常退出（{code}），请核对会话，后续排队已暂停。"
            if not terminal:
                failure = f"AGY 提前结束（{code}）。请检查服务器登录、模型与执行权限。"
        except Exception as error:
            failure = error.message if isinstance(error, Failure) else "AGY 执行中断，请检查会话后再试。"
        finally:
            with self.lock:
                self.turn_context.pop(sid, None)
            if self.profile_home is not None and context_file is not None:
                profiles.set_device_mcp_context(self.profile_home, None, expected=context_file)
            if build_token: self.hybrid.finish(build_token)
            if run_token and self.review: self.review.finish(run_token)
            if process and process.poll() is None:
                self.terminate(process)
            if process:
                process.stdout.close()
                if not process.stdin.closed:
                    process.stdin.close()
            with self.lock:
                meta = self._session_meta.get(sid)
                if meta is None:
                    s0, _ = self._get_live_session_locked(sid)
                    meta = (s0.get("conversationID") or "", bool(s0.get("customName")))
            final_cid, final_custom_name = meta
            prepared = self._prepare_transcript_sync(sid, final_cid) if final_cid else None
            title = self._resolve_conversation_title(final_cid) if (final_cid and not final_custom_name) else ""
            with self.lock:
                s, _ = self._get_live_session_locked(sid)
                if prepared is not None:
                    self._apply_transcript_sync(s, prepared)
                self._apply_conversation_title(s, title)
                s["running"] = False
                s["approvals"] = []
                s["modified"] = time.time()
                if sid in self.stopping:
                    s["error"] = "任务已停止；已执行的操作不会自动撤销。"
                elif failure:
                    s["error"] = failure
                snapshot = self._stage_save_locked(s)
                self.active_sessions.pop(sid, None)
                self.processes.pop(sid, None)
                self.stopping.discard(sid)
                successful = not bool(s.get("error"))
            def settle_active():
                with self.lock:
                    self.active.discard(sid)
            try:
                self._persist_snapshot(snapshot)
            except BaseException:
                settle_active()
                raise
            self.followups.finished(sid, successful, on_settled=settle_active)

    @staticmethod
    def terminate(process):
        try:
            os.killpg(process.pid, signal.SIGTERM)
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=3)
        except ProcessLookupError:
            pass

    def stop(self, sid):
        snapshot = None
        with self.lock:
            s, is_active = self._get_live_session_locked(sid)
            if s["running"]:
                self.stopping.add(sid)
            if is_active:
                snapshot = self._flush_active_locked(sid)
            process = self.processes.get(sid)
        if snapshot is not None:
            self._persist_snapshot(snapshot, mark_dirty_on_error=True)
        self.hybrid.cancel(sid)
        if self.review: self.review.cancel(sid)
        if process:
            self.terminate(process)
        return self.get(sid)

    def rename(self, sid, name):
        if not isinstance(name, str) or not name.strip() or len(name) > 120:
            raise Failure(400, "名称无效")
        with self.lock:
            s, _ = self._get_live_session_locked(sid)
            s["name"] = name.strip()
            s["customName"] = True
            snapshot = self._stage_save_locked(s)
        self._persist_snapshot(snapshot)
        return self.get(sid)

    def set_model(self, sid, model):
        return self.configure(sid, {"model": model})

    def configure(self, sid, body):
        current = self.get(sid)
        model, base, effort = self.resolve_configuration(body, current)
        mode = body.get("mode", current["mode"])
        permission = body.get("approvalMode", current["approvalMode"])
        if mode not in self.VALID_MODES or permission not in self.VALID_APPROVALS:
            raise Failure(400, "执行方式或审批策略无效")
        if permission != "legacy" and self.review is None:
            raise Failure(503, "新版审批后端未启用")
        requested_cwd = self.workspace(body["cwd"]) if ("cwd" in body and body["cwd"] is not None) else None
        effective_cwd = requested_cwd or current["cwd"]
        raw_additional = body["additionalDirs"] if "additionalDirs" in body else current.get("additionalDirs", [])
        additional_dirs = self.normalize_additional_dirs(raw_additional, effective_cwd)
        sandbox = self.normalize_sandbox(body["sandbox"]) if "sandbox" in body else bool(current.get("sandbox", False))
        agent = self.normalize_agent(body["agent"]) if "agent" in body else str(current.get("agent", ""))
        with self.lock:
            s = self.get(sid)
            if s["running"] or sid in self.active:
                raise Failure(409, "请等待任务结束再切换模型")
            if requested_cwd is not None and requested_cwd != s["cwd"]:
                if s.get("messages") or s.get("conversationID"):
                    raise Failure(409, "已开始对话的会话不能直接切换主工作目录，请新建会话或使用附加目录")
                s["cwd"] = requested_cwd
            s["model"] = model
            s.update(baseModel=base, effort=effort, mode=mode, approvalMode=permission,
                     additionalDirs=additional_dirs, sandbox=sandbox, agent=agent)
            snapshot = self._stage_save_locked(s)
        self._persist_snapshot(snapshot)
        return self.get(sid)

    def file_root(self, sid=None, scope="workspace", cwd=None, session=None):
        if session is None and sid:
            session = self.get_summary(sid)
        workspace = Path(self.workspace(session["cwd"] if session else cwd))
        if scope == "workspace": return workspace
        if not session: raise Failure(400, "请先选择会话")
        if scope == "uploads": return workspace/".agy-uploads"/(sid or session["id"])
        if scope == "artifacts" and self.profile_home and session["conversationID"]:
            try: uuid.UUID(session["conversationID"])
            except (ValueError, TypeError, AttributeError): raise Failure(403, "会话产物标识无效")
            return self.profile_home/".gemini/antigravity-cli/brain"/session["conversationID"]
        if scope == "artifacts": return None
        raise Failure(400, "文件区域无效")

    def _list_dir(self, root, path="", anchor=None, prefix=(), scope="workspace", sid=None):
        import stat
        relative = Path(path)
        if relative.is_absolute() or ".." in relative.parts or "\x00" in path:
            raise Failure(403, "目录不在允许范围内")
        result = {"root": str(root) if root else "", "path": str(relative) if str(relative) != "." else "", "entries": []}
        if root is None: return result
        descriptors = []
        try:
            anchor = root if anchor is None else anchor
            if any(part in {".git", ".gemini", ".ssh", ".aws", ".codex", ".agents"} for part in relative.parts):
                raise Failure(403, "不能访问凭据或内部配置目录")
            if scope != "artifacts" and self._is_private_path(root / relative):
                raise Failure(403, "不能访问凭据或内部配置目录")
            fd = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW); descriptors.append(fd)
            for part in prefix + relative.parts:
                fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd); descriptors.append(fd)
            names = {}
            if scope == "uploads":
                with self._db_lock:
                    names = {a["path"]: a["name"] for (raw,) in self.db.execute("SELECT data FROM attachments WHERE session=?", (sid,)) for a in [json.loads(raw)]}
            entries = []
            with os.scandir(fd) as iterator:
                for entry in iterator:
                    if len(entries) >= 5000: raise Failure(413, "目录超过 5000 项，请选择更小的目录")
                    metadata = entry.stat(follow_symlinks=False)
                    if not (stat.S_ISDIR(metadata.st_mode) or stat.S_ISREG(metadata.st_mode)): continue
                    # Credentials and gateway state must never be listed as work files.
                    if entry.name in {".git", ".gemini", ".ssh", ".aws", ".codex", ".agents"}: continue
                    full = root/relative/entry.name
                    if scope != "artifacts" and self._is_private_path(full): continue
                    entries.append({"name": names.get(str(full), entry.name), "path": str(full), "directory": stat.S_ISDIR(metadata.st_mode),
                                    "size": metadata.st_size, "modified": metadata.st_mtime})
            result["entries"] = sorted(entries, key=lambda e: (not e["directory"], e["name"].casefold()))
            return result
        except FileNotFoundError:
            if not relative.parts and scope != "workspace": return result
            raise Failure(404, "目录不存在")
        except OSError: raise Failure(403, "目录不可读或含有符号链接")
        finally:
            for fd in reversed(descriptors): os.close(fd)

    def list_files(self, sid=None, scope="workspace", path="", cwd=None):
        relative = Path(path)
        if relative.is_absolute() or ".." in relative.parts or "\x00" in path:
            raise Failure(403, "目录不在允许范围内")
        session = self.get_summary(sid) if sid else None
        root = self.file_root(sid, scope, cwd, session=session)
        if root is None:
            return {"root": "", "path": str(relative) if str(relative) != "." else "", "entries": []}
        anchor = root
        prefix = ()
        if scope == "uploads":
            anchor = root.parent.parent
            prefix = (".agy-uploads", sid)
        elif scope == "artifacts":
            anchor = self.profile_home
            prefix = (".gemini", "antigravity-cli", "brain", session["conversationID"])
        return self._list_dir(root, path=path, anchor=anchor, prefix=prefix, scope=scope, sid=sid)

    def _open_checked_file(self, cwd, raw, allowed, artifacts_root=None, directory=False):
        if not isinstance(raw, str) or "\x00" in raw or len(raw) > 8192:
            raise Failure(400, "文件路径无效")
        requested = Path(raw)
        if ".." in requested.parts:
            raise Failure(403, "文件路径不能包含父目录跳转")
        target = requested if requested.is_absolute() else cwd / requested
        target = Path(os.path.abspath(target))
        base, components = None, None
        for root in allowed:
            if root == target or root in target.parents:
                base, components = root, target.relative_to(root).parts
                break
            # macOS may spell the same root /var/... and /private/var/....
            # Resolve only a ROOT prefix, from outermost to innermost. Once
            # inside that boundary, preserve every child for O_NOFOLLOW.
            # Resolving target itself would silently accept workspace links.
            for prefix in reversed((target,) + tuple(target.parents)):
                try:
                    canonical = prefix.resolve(strict=True)
                except (OSError, RuntimeError):
                    continue
                if canonical == root:
                    base, components = root, target.relative_to(prefix).parts
                    break
                if root in canonical.parents:
                    # We already entered the boundary via a subdirectory.
                    # Do not follow more aliases to manufacture a root match.
                    break
            if base is not None: break
        if base is None: raise Failure(403, "文件不在此会话的允许范围")
        if any(part in {".git", ".gemini", ".ssh", ".aws", ".codex", ".agents"} for part in components):
            raise Failure(403, "不能访问凭据或内部配置目录")
        if (artifacts_root is None or base != artifacts_root) and self._is_private_path(base.joinpath(*components)):
            raise Failure(403, "不能访问凭据或内部配置目录")
        if (artifacts_root is None or base != artifacts_root) and self._is_private_path(base.joinpath(*components)):
            raise Failure(403, "不能访问凭据或内部配置目录")
        descriptors = []
        try:
            anchor = base
            prefix = ()
            if artifacts_root is not None and base == artifacts_root:
                anchor = self.profile_home
                prefix = base.relative_to(anchor).parts
            fd = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW); descriptors.append(fd)
            for part in prefix + components[:-1]:
                fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd); descriptors.append(fd)
            if directory:
                if components:
                    result = os.open(components[-1], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                    os.close(result)
                return None, target.name, 0
            if not components: raise Failure(400, "请选择普通文件下载")
            result = os.open(components[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
            import stat
            metadata = os.fstat(result)
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_size > MAX_FILE:
                os.close(result); raise Failure(413, "只支持下载 25 MB 内的普通文件")
            return os.fdopen(result, "rb"), target.name, metadata.st_size
        except OSError: raise Failure(404, "文件不存在、不可读或为符号链接")
        finally:
            for fd in reversed(descriptors): os.close(fd)

    def _open_checked_dir(self, cwd, raw, allowed, artifacts_root=None):
        if not isinstance(raw, str) or "\x00" in raw or len(raw) > 8192:
            raise Failure(400, "文件路径无效")
        requested = Path(raw)
        if ".." in requested.parts:
            raise Failure(403, "文件路径不能包含父目录跳转")
        target = requested if requested.is_absolute() else cwd / requested
        target = Path(os.path.abspath(target))
        base, components = None, None
        for root in allowed:
            if root == target or root in target.parents:
                base, components = root, target.relative_to(root).parts
                break
            for prefix in reversed((target,) + tuple(target.parents)):
                try:
                    canonical = prefix.resolve(strict=True)
                except (OSError, RuntimeError):
                    continue
                if canonical == root:
                    base, components = root, target.relative_to(prefix).parts
                    break
                if root in canonical.parents:
                    break
            if base is not None: break
        if base is None: raise Failure(403, "文件不在此会话的允许范围")
        if any(part in {".git", ".gemini", ".ssh", ".aws", ".codex", ".agents"} for part in components):
            raise Failure(403, "不能访问凭据或内部配置目录")
        if (artifacts_root is None or base != artifacts_root) and self._is_private_path(base.joinpath(*components)):
            raise Failure(403, "不能访问凭据或内部配置目录")
        descriptors = []
        try:
            anchor = base
            prefix = ()
            if artifacts_root is not None and base == artifacts_root:
                anchor = self.profile_home
                prefix = base.relative_to(anchor).parts
            fd = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW); descriptors.append(fd)
            for part in prefix + components:
                fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd); descriptors.append(fd)
            return descriptors.pop()
        except OSError: raise Failure(404, "文件不存在、不可读或为符号链接")
        finally:
            for fd in reversed(descriptors): os.close(fd)

    def open_file(self, sid, raw, directory=False):
        s = self.get_summary(sid)
        cwd = Path(self.workspace(s["cwd"]))
        if not isinstance(raw, str) or "\x00" in raw or len(raw) > 8192:
            raise Failure(400, "文件路径无效")
        allowed = [cwd] + [Path(self.workspace(d)) for d in s.get("additionalDirs", [])]
        artifacts_root = self.file_root(sid, "artifacts", session=s) if (self.profile_home and s["conversationID"]) else None
        if artifacts_root is not None:
            allowed.insert(0, artifacts_root)
        return self._open_checked_file(cwd, raw, allowed, artifacts_root=artifacts_root, directory=directory)

    def project_snapshot(self, sid, raw="", allow_running=False):
        import zipfile
        session = self.get_summary(sid)
        if session["running"] and not allow_running: raise Failure(409, "请等待当前任务结束后同步项目")
        cwd = Path(self.workspace(session["cwd"]))
        requested = Path(raw) if raw else cwd
        target = requested if requested.is_absolute() else cwd/requested
        if ".." not in target.parts and target in cwd.parents and any(target == r or r in target.parents for r in self.roots):
            target = cwd
        if ".." in target.parts or not (target == cwd or cwd in target.parents):
            raise Failure(403, "只能同步当前会话的项目目录")
        root_fd = self._open_checked_dir(cwd, str(target), [cwd])
        excluded = {".git", ".gemini", ".ssh", ".aws", ".codex", ".agents", ".build", ".swiftpm", ".agy-uploads", "node_modules", "bin", "obj", "dist", "build", ".venv", "venv", "__pycache__"}
        private_roots = self._private_dirs()
        private_checks = [(str(p), str(p).rstrip(os.sep) + os.sep) for p in private_roots]
        root_prefix = str(target).rstrip(os.sep) + os.sep
        archive = None
        total, count = 0, 0
        stack = [[root_fd, "", root_prefix, None]]
        try:
            archive = tempfile.TemporaryFile(mode="w+b")
            with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as output:
                while stack:
                    frame = stack[-1]
                    dir_fd, arc_prefix, full_prefix, pending = frame
                    if pending is not None:
                        if not pending:
                            stack.pop()
                            os.close(dir_fd)
                            continue
                        child_name = pending.pop()
                        try:
                            child_fd = os.open(child_name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=dir_fd)
                        except FileNotFoundError:
                            raise Failure(404, "目录不存在")
                        except OSError:
                            raise Failure(403, "目录不可读或含有符号链接")
                        stack.append([child_fd, f"{arc_prefix}{child_name}/", f"{full_prefix}{child_name}{os.sep}", None])
                        continue
                    entries = []
                    raw_entries = 0
                    try:
                        with os.scandir(dir_fd) as iterator:
                            for entry in iterator:
                                raw_entries += 1
                                if raw_entries > 5000:
                                    raise Failure(413, "目录超过 5000 项，请选择更小的目录")
                                metadata = entry.stat(follow_symlinks=False)
                                is_dir = stat.S_ISDIR(metadata.st_mode)
                                if not (is_dir or stat.S_ISREG(metadata.st_mode)):
                                    continue
                                entries.append((is_dir, entry.name))
                    except FileNotFoundError:
                        raise Failure(404, "目录不存在")
                    except OSError:
                        raise Failure(403, "目录不可读或含有符号链接")
                    entries.sort(key=lambda e: (not e[0], e[1].casefold()))
                    subdirs = []
                    for is_dir, name in entries:
                        candidate = full_prefix + name
                        if any(candidate == p or candidate.startswith(pp) for p, pp in private_checks):
                            continue
                        if name in excluded or name.startswith(".env") or name.endswith((".pem", ".key", ".pfx", ".p12")):
                            continue
                        count += 1
                        if count > 5000:
                            raise Failure(413, "项目快照最多 5000 项，请选择更小的项目目录")
                        arc_name = f"{arc_prefix}{name}"
                        if is_dir:
                            subdirs.append(name)
                            output.writestr(arc_name + "/", b"")
                        else:
                            file_fd = None
                            try:
                                file_fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
                                metadata = os.fstat(file_fd)
                            except OSError:
                                if file_fd is not None:
                                    os.close(file_fd)
                                raise Failure(404, "文件不存在、不可读或为符号链接")
                            if not stat.S_ISREG(metadata.st_mode) or metadata.st_size > MAX_FILE:
                                os.close(file_fd)
                                raise Failure(413, "只支持下载 25 MB 内的普通文件")
                            try:
                                stream = os.fdopen(file_fd, "rb")
                            except BaseException:
                                os.close(file_fd)
                                raise
                            with stream:
                                size = metadata.st_size
                                total += size
                                if total > MAX_FILE:
                                    raise Failure(413, "项目快照最多 25 MiB，请选择更小的项目目录")
                                with output.open(arc_name, "w") as destination:
                                    left = size
                                    while left:
                                        chunk = stream.read(min(65536, left))
                                        if not chunk:
                                            raise Failure(409, "项目文件正在变化，请停止编辑后重新同步")
                                        destination.write(chunk)
                                        left -= len(chunk)
                    if subdirs:
                        frame[3] = subdirs
                    else:
                        stack.pop()
                        os.close(dir_fd)
            size = archive.tell()
            if size > MAX_FILE: raise Failure(413, "项目快照 ZIP 超过 25 MiB")
            archive.seek(0)
            return archive, "project-snapshot.zip", size
        except BaseException:
            if archive is not None:
                archive.close()
            raise
        finally:
            while stack:
                os.close(stack.pop()[0])

    def delete(self, sid):
        with self.lock:
            if self.get_summary(sid)["running"] or sid in self.active:
                raise Failure(409, "请先停止任务")
            with self._db_lock:
                self._deleted_sids.add(sid)
                self._persisted_revisions.pop(sid, None)
                self.db.execute("DELETE FROM inbox WHERE session=?", (sid,))
                self.db.execute("DELETE FROM session_summaries WHERE id=?", (sid,))
                self.db.execute("DELETE FROM sessions WHERE id=?", (sid,))
                self.db.commit()
            self._pending_saves.pop(sid, None)
            self.followups.invalidate(sid)
            self._sse_cache.pop(sid, None)
            self._sse_cache_gen.pop(sid, None)
            self.active_sessions.pop(sid, None)
            self._session_meta.pop(sid, None)
            self._session_revisions.pop(sid, None)
            self._session_running.pop(sid, None)
            self._urgent_revisions.pop(sid, None)
            self.revision_cond.notify_all()
        with self._transcript_lock:
            self.transcript_state.pop(sid, None)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "AGYGateway/1"

    def log_message(self, *args):
        pass  # Never log URLs, messages or Authorization headers.

    def respond(self, code, value):
        data = json.dumps(value, ensure_ascii=False).encode()
        compressed = False
        encoding_header = ",".join(self.headers.get_all("Accept-Encoding") or ()) if self.headers else ""
        if len(data) >= GZIP_MIN_BYTES and accepts_gzip(encoding_header):
            gz = gzip.compress(data, compresslevel=6)
            if len(gz) < len(data):
                data = gz
                compressed = True
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        if compressed:
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Vary", "Accept-Encoding")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def route(self):
        self.connection.settimeout(30)
        gateway = self.server.gateway
        try:
            auth = self.headers.get("Authorization", "")
            if not hmac.compare_digest(auth.encode(), ("Bearer " + gateway.key).encode()):
                self.close_connection = True
                raise Failure(401, "连接密钥无效")
            parts = urlsplit(self.path)
            path = parts.path.rstrip("/")
            query = parse_qs(parts.query)
            upload = re.fullmatch(r"/v1/sessions/([a-f0-9-]{36})/attachments", path)
            if self.command == "POST" and upload:
                self.close_connection = True
                try:
                    size = int(self.headers.get("Content-Length", "-1"))
                except ValueError:
                    raise Failure(400, "无效附件长度")
                if not 0 <= size <= MAX_FILE:
                    self.close_connection = True
                    raise Failure(413, "单个附件不能超过 25 MB")
                value = gateway.upload(upload[1], query.get("name", [""])[0], self.headers.get("Content-Type", "application/octet-stream"), self.rfile, size)
                return self.respond(201, value)
            body = {}
            if self.command in ("POST", "PATCH"):
                try:
                    size = int(self.headers.get("Content-Length", "-1"))
                except ValueError:
                    raise Failure(400, "无效请求长度")
                if not 0 <= size <= MAX_BODY:
                    self.close_connection = True
                    raise Failure(413, "请求过大或缺少长度")
                try:
                    body = json.loads(self.rfile.read(size))
                    if not isinstance(body, dict):
                        raise ValueError()
                except (ValueError, UnicodeError):
                    raise Failure(400, "无效 JSON")
            if self.command == "GET" and path == "/v1/status":
                return self.respond(200, {"name": "AGY", "version": 1, "roots": list(map(str, gateway.roots)),
                                          "defaultModel": gateway.default_model, "conversationScope": "gateway",
                                          "accountProfile": gateway.account_profile,
                                          "capabilities": {"separateEffort": True, "nativeApprovals": gateway.review is not None, "artifacts": True, "fileBrowser": True, "directoryMentions": True, "projectSnapshots": True, "aiHybridBuilds": True, "queue": True, "steering": gateway.review is not None, "autoMode": True, "additionalDirs": True, "sandbox": True, "cliHistory": True, "customAgent": True, "incrementalSync": True, "defaultMode": True, "strictApproval": True, "mcpDeviceTools": True}})
            if self.command == "GET" and path == "/v1/conversations":
                try:
                    limit = int(query.get("limit", ["50"])[0])
                except (ValueError, TypeError, IndexError):
                    raise Failure(400, "分页参数无效")
                return self.respond(200, {"conversations": gateway.list_cli_conversations(query.get("q", [""])[0], limit)})
            device_register = re.fullmatch(r"/v1/sessions/([a-f0-9-]{36})/device", path)
            device_poll = re.fullmatch(r"/v1/devices/([a-f0-9-]{36})/poll", path)
            build_update = re.fullmatch(r"/v1/builds/([a-f0-9-]{36})", path)
            try:
                if device_register and self.command == "POST":
                    return self.respond(200, gateway.hybrid.register(device_register[1],body))
                if device_poll and self.command == "POST":
                    return self.respond(200, gateway.hybrid.poll(device_poll[1], body))
                if build_update and self.command == "POST":
                    return self.respond(200, gateway.hybrid.update(build_update[1],body))
            except HybridError as error:
                raise Failure(409,str(error))
            if self.command == "GET" and path == "/v1/models":
                models = gateway.models(refresh=query.get("refresh") == ["1"])
                return self.respond(200, {"models": models, "families": catalog.families(models)})
            if self.command == "GET" and path == "/v1/limits":
                return self.respond(200, gateway.limits(refresh=query.get("refresh") == ["1"]))
            if path == "/v1/sessions":
                if self.command == "GET":
                    return self.respond(200, {"sessions": gateway.session_summaries()})
                if self.command == "POST":
                    return self.respond(201, gateway.create(body))
            inbox = re.fullmatch(r"/v1/sessions/([a-f0-9-]{36})/inbox/([a-f0-9-]{36})", path)
            if inbox and self.command in ("DELETE", "PATCH"):
                return self.respond(200, gateway.followups.change(inbox[1], inbox[2], "cancel" if self.command=="DELETE" else body.get("action")))
            approval = re.fullmatch(r"/v1/sessions/([a-f0-9-]{36})/approvals/([a-f0-9-]{36})", path)
            if approval and self.command == "POST":
                return self.respond(200, gateway.answer_approval(approval[1], approval[2], body.get("decision")))
            if self.command == "GET" and path == "/v1/workspace":
                return self.respond(200, gateway.list_files(cwd=query.get("cwd", [str(gateway.roots[0])])[0], path=query.get("path", [""])[0]))
            listing = re.fullmatch(r"/v1/sessions/([a-f0-9-]{36})/entries", path)
            if listing and self.command == "GET":
                return self.respond(200, gateway.list_files(listing[1], query.get("scope", ["workspace"])[0], query.get("path", [""])[0]))
            artifact = re.fullmatch(r"/v1/sessions/([a-f0-9-]{36})/(files|snapshot)", path)
            if artifact and self.command == "GET":
                live_build = False
                if artifact[2] == "snapshot" and query.get("build"):
                    try:
                        subtree = gateway.hybrid.authorize_snapshot(artifact[1], query["build"][0], query.get("lease",[""])[0])
                        if Path(query.get("path",[""])[0] or ".") != Path(subtree): raise HybridError("Snapshot path differs from approved build project")
                        live_build = True
                    except HybridError as error: raise Failure(409,str(error))
                stream, name, size = (gateway.project_snapshot(artifact[1], query.get("path", [""])[0],allow_running=live_build) if artifact[2] == "snapshot" else gateway.open_file(artifact[1], query.get("path", [""])[0]))
                with stream:
                    self.send_response(200)
                    self.send_header("Content-Type", mimetypes.guess_type(name)[0] or "application/octet-stream")
                    self.send_header("Content-Length", str(size))
                    self.send_header("Content-Disposition", "attachment; filename*=UTF-8''" + quote(name))
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("X-Content-Type-Options", "nosniff")
                    self.end_headers()
                    left = size
                    while left:
                        chunk = stream.read(min(65536, left))
                        if not chunk:
                            self.close_connection = True; break
                        self.wfile.write(chunk)
                        left -= len(chunk)
                return
            match = re.fullmatch(r"/v1/sessions/([a-f0-9-]{36})(?:/(messages|stop|events))?", path)
            if match:
                sid, action = match.groups()
                if self.command == "GET" and action == "events":
                    return self.events(sid, query)
                if self.command == "GET" and action is None:
                    since_rev = self._parse_since_revision(query)
                    s = gateway.refresh_live_transcript(sid, since_revision=since_rev)
                    if s is None:
                        self.send_response(304)
                        self.send_header("Cache-Control", "no-store")
                        self.end_headers()
                        return
                    return self.respond(200, s)
                if self.command == "POST" and action == "messages":
                    return self.respond(202, gateway.submit(sid, body))
                if self.command == "POST" and action == "stop":
                    return self.respond(200, gateway.stop(sid))
                if self.command == "PATCH" and action is None:
                    if any(k in body for k in ("model", "baseModel", "effort", "approvalMode", "mode", "cwd", "additionalDirs", "sandbox", "agent")):
                        return self.respond(200, gateway.configure(sid, body))
                    return self.respond(200, gateway.rename(sid, body.get("name")))
                if self.command == "DELETE" and action is None:
                    gateway.delete(sid)
                    return self.respond(200, {"deleted": True})
            raise Failure(404, "接口不存在")
        except Failure as error:
            self.respond(error.status, {"error": error.message})
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            pass
        except Exception:
            self.close_connection = True
            self.respond(500, {"error": "服务器内部错误"})

    @staticmethod
    def _parse_since_revision(query):
        if "since_revision" not in query:
            return None
        try:
            value = int(query["since_revision"][0])
        except (ValueError, TypeError, IndexError):
            raise Failure(400, "修订号无效")
        if value < 0:
            raise Failure(400, "修订号无效")
        return value

    def events(self, sid, query):
        # Bounded stream connections; clients reconnect with authoritative snapshots.
        gateway = self.server.gateway
        since_rev = self._parse_since_revision(query)
        previous = since_rev if since_rev is not None else -1
        rev, running, payload = gateway.sse_state(sid, previous)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        deadline = time.monotonic() + 25
        last_emit = None
        while True:
            if payload is not None:
                self.wfile.write(payload)
                self.wfile.flush()
                previous = rev
                last_emit = time.monotonic()
            if not running:
                break
            now = time.monotonic()
            if now >= deadline:
                break
            wait_until = min(deadline, now + 1.0)
            with gateway.revision_cond:
                while True:
                    current_rev = gateway._session_revisions.get(sid)
                    if current_rev is None or current_rev != previous:
                        break
                    left = wait_until - time.monotonic()
                    if left <= 0:
                        break
                    gateway.revision_cond.wait(timeout=left)
                current_rev = gateway._session_revisions.get(sid)
                if current_rev is not None and current_rev != previous and last_emit is not None:
                    coalesce = max(0.0, float(getattr(gateway, "sse_coalesce_interval", 0.0)))
                    target = min(deadline, last_emit + coalesce)
                    while True:
                        current_rev = gateway._session_revisions.get(sid)
                        if current_rev is None:
                            break
                        urgent_rev = gateway._urgent_revisions.get(sid, -1)
                        is_running = gateway._session_running.get(sid, False)
                        if urgent_rev > previous or not is_running:
                            break
                        left = target - time.monotonic()
                        if left <= 0:
                            break
                        gateway.revision_cond.wait(timeout=left)
                new_rev = gateway._session_revisions.get(sid)
            if new_rev is None:
                break
            try:
                rev, running, payload = gateway.sse_state(sid, previous)
            except Failure:
                break

    do_GET = do_POST = do_PATCH = do_DELETE = route


class Server(ThreadingHTTPServer):
    daemon_threads = True
    def __init__(self, address, gateway):
        self.gateway = gateway
        super().__init__(address, Handler)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", default=8766, type=int)
    parser.add_argument("--data", default=str(Path.home() / ".local/share/agy-iphone"))
    parser.add_argument("--key-file", required=True)
    parser.add_argument("--agy", default=shutil.which("agy") or str(Path.home() / ".local/bin/agy"))
    parser.add_argument("--root", action="append", required=True)
    parser.add_argument("--default-model", default="")
    parser.add_argument("--profile-home", help="Dedicated CLI login home; never the normal shared login home")
    args = parser.parse_args()
    profiles.check_runtime(args.agy)
    key = Path(args.key_file).read_text().strip()
    gateway = Gateway(args.data, key, args.agy, args.root, args.default_model,
                      profile_home=args.profile_home or str(Path(args.data)/"profile-home"))
    server = Server((args.host, args.port), gateway)
    print(f"AGY iPhone gateway listening on {args.host}:{server.server_port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        for sid in list(gateway.active):
            gateway.stop(sid)
        server.server_close()
        gateway.hybrid.close()
        if gateway.review: gateway.review.close()
        if gateway.review_directory: gateway.review_directory.cleanup()


if __name__ == "__main__":
    main()
