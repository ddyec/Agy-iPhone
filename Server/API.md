# AGY iPhone gateway API

Base URL: `https://agy.yectech.uk`. All routes require `Authorization: Bearer <gateway-key>`. This is the separately delivered App gateway key, not a Google OAuth or Cloudflare token. No credentials appear in this repository.

The current zone retains Browser Integrity Check. The native App sends a mobile User-Agent identifying its iOS version and `AGY-iPhone`. External API integrations should use a compatible mobile client User-Agent too; Python's default User-Agent is rejected by the existing zone before reaching the gateway.

## Read account limits

`GET /v1/limits` returns actual structured account quota from the authenticated CLI command `agy -p /usage --output-format json`. This is a read-only CLI command, not a model prompt. Responses are cached for 30 seconds; `GET /v1/limits?refresh=1` forces a refresh.

Response shape (illustrative values):

```json
{
  "fetchedAt": 1793080000.0,
  "source": "agy /usage",
  "description": "Provider explanation of quota grouping",
  "groups": [
    {
      "name": "Gemini 4 Argon",
      "buckets": [
        {
          "id": "gemini-argon-wtu-weekly",
          "name": "Gemini 4 Argon Weekly Limit",
          "window": "weekly",
          "remaining_fraction": 0.75,
          "reset_time": "2026-11-03T06:03:08Z"
        }
      ]
    }
  ]
}
```

All groups/buckets come from AGY. `remaining_fraction` is the fraction remaining, not used: `0.75` means 75% remains. `reset_time` is the provider's UTC reset timestamp. Do not infer absolute token/request allowances from a percentage. Missing fields mean the provider did not return that value. Accounts may return shared Gemini, shared Claude/GPT and separate Gemini 4 Argon buckets depending on plan. A failed query returns 502 rather than fabricated remaining quota.

## Models and model changes

- `GET /v1/models` preserves the legacy `models` list and adds `families`: one model name with its advertised `efforts`, `defaultEffort` and canonical `variants`. `?refresh=1` bypasses the 5-minute cache. No effort is invented for a model that did not advertise one.
- `POST /v1/sessions` and `PATCH /v1/sessions/{id}` accept `{"baseModel":"gemini-4-argon","effort":"high","mode":"accept-edits","approvalMode":"review"}`. Model and thinking depth are independent. Only valid pairs resolve to a canonical variant; the subprocess receives separate `--model` and `--effort` flags. Model-only selection uses the catalog default. History and conversation ID remain intact, and a running task returns 409.
- The legacy canonical `{"model":"gemini-4-argon-high"}` remains accepted. Old sessions retain their legacy permission behavior until explicitly reconfigured; they are not silently relabeled Restriction or upgraded to Turbo.
- `PATCH /v1/sessions/{id}` with `{"name":"New name"}` renames the gateway history entry.

## Native approval and account capabilities (1.2.0)

`GET /v1/status` returns an opaque `accountProfile` and `capabilities` (`separateEffort`, `nativeApprovals`, `artifacts`). A new client refuses to send with the new presets if its server lacks the matching backend. A changed account profile invalidates client conversation/draft/pending-send/quota caches.

Permission presets are separate from `mode` (`plan` or `accept-edits`):

- `review` / Restriction: the official PreToolUse hook sends a proposed tool call to a private Unix socket. The session's `approvals` list contains `id`, `sessionID`, tool name, complete parameters, creation and expiry times. `POST /v1/sessions/{sid}/approvals/{rid}` with `{"decision":"allow"}` or `{"decision":"deny"}` resolves exactly one call. Wrong session, duplicate and expired decisions return 409. Unknown capability, socket failure, timeout, process stop or restart never grants permission. The CLI receives `auto_approve` only after the explicit one-time Allow, still subject to explicit user rules.
- `turbo`: session-only `toolPermission=always-proceed`; the bridge adds no native approval wait. Explicit CLI ask/deny rules still apply. Both presets use session-only `artifactReviewPolicy=always-proceed` so no inaccessible desktop artifact prompt remains; Restriction reviews tool arguments before the corresponding action. This is not a desktop artifact-review UI clone.

The Unix socket has mode 0600 in a private temporary directory and uses an unpredictable, per-run capability. That capability is never returned by public APIs. Approval timeout is 540 seconds, shorter than the hook's 600-second timeout. No approvals are stored as persistent allow grants. The profile's hook configuration is isolated from shared AGY and PI homes. Full account/login setup: [ACCOUNT_LOGIN.md](../ACCOUNT_LOGIN.md).

## Generated files and image previews

`GET /v1/sessions/{sid}/files?path=<URL-encoded-path>` streams a regular file up to 25 MiB with no-store, nosniff and attachment headers. A path must be under that session's workspace or its own isolated CLI brain directory. Outside paths, traversal escapes and symlink components are rejected. Upload metadata now also returns the generated `path` so the client can preview an uploaded image or download its original through this authenticated route.

The iPhone does not attach the gateway token to external downloads; external redirects are HTTPS-only and have authorization/cookie headers removed. SVG previews are local rendering with external resources/scripts rejected. Server filesystem paths are never opened as device-local files.

## Upload and send attachments

1. Create a session with `POST /v1/sessions`, or use an existing session ID.
2. `POST /v1/sessions/{id}/attachments?name=<URL-encoded-filename>` with the raw file bytes, its MIME `Content-Type`, and `Content-Length`. Do not wrap the body in JSON or multipart. Response: `{"id":"uuid","name":"photo.jpg","mime":"image/jpeg","size":12345}`.
3. `POST /v1/sessions/{id}/messages` with `{"text":"Read these files","requestID":"client-generated-uuid","attachments":["attachment-id"]}`. Empty text with one or more attachments is allowed. The upload IDs must belong to this session. Maximum 8 files, 25 MiB each and 50 MiB total per message.

The gateway stores files under the session workspace's `.agy-uploads/{session}/` directory with generated names. It checks real workspace boundaries and opens directories/files without following symlinks. A name cannot overwrite source files or inject a workspace instruction file. Actual paths are attached to the CLI turn so AGY reads the files with its existing image/file tools. The iPhone photo picker normalizes orientation and downsamples to 2048 pixels; arbitrary document bytes are preserved.

Reusing a message request ID with the same text and upload IDs returns the originally admitted message without re-executing it. A different payload under that ID returns 409. Uploads by themselves never invoke a model. Gateway history deletion preserves AGY's own original conversation and its referenced files.

Existing session GET, SSE events, stop and delete endpoints preserve their response shape with optional new fields. Arbitrary TUI interactions and the official Remote Control history are not part of this API. Directory browsing and mentions are provided by the 1.3.0 endpoints below.


## Phone file browser and file/folder mentions (1.3.0)

Status capabilities `fileBrowser` and `directoryMentions` advertise the matching backend. The native app reports that deployment is required if these capabilities are absent.

- `GET /v1/workspace?cwd=<allowed-workspace>&path=<relative-directory>` browses before creating a session. `cwd` must resolve inside a configured root. The phone uses this for selecting a project folder, without typing a server path.
- `GET /v1/sessions/{sid}/entries?scope=workspace|uploads|artifacts&path=<relative-directory>` lists the session workspace, its uploads, or its isolated AGY brain artifacts. Missing uploads/artifacts return an empty list. Artifacts do not include another conversation's brain directory. Shared project files remain shared within a workspace.
- Responses: `{"root":"/server/project","path":"资料","entries":[{"name":"合同.pdf","path":"/server/project/资料/合同.pdf","directory":false,"size":12,"modified":1793000000.0}]}`. The phone displays only relative labels. Folders sort first; the phone can filter names, show hidden entries, sort by modification date, and navigate back to root.
- Directory traversal, links and special filesystem entries are refused. Credential/configuration directories are excluded. Listing is limited to 5000 entries per directory. Downloads retain the 25 MiB per-file limit. Directory download/ZIP creation, delete/rename and moving files are not exposed.
- Upload from Files or Photos uses the existing binary attachment endpoint immediately, without sending a task. Upload names in the browser retain their original names; generated storage names prevent overwrites. A batch selects up to 8 files; the 50 MiB total applies when sending uploaded attachments in a single chat message.
- `POST /v1/sessions/{sid}/messages` additionally accepts `"references":["/server/project/src","/server/project/资料/合同.pdf"]`. Up to 8 distinct file/folder references are accepted; references alone can form a message. The server validates every path with no-follow directory traversal before admitting the request. Unavailable/forbidden paths fail without adding a user message. Request deduplication covers the reference list as well as text and upload IDs.
- A folder is one reference with MIME `inode/directory`, not a ZIP or recursively pasted contents. The headless prompt passes the full selected paths and their file/directory types as explicit context records. Names and paths are JSON-escaped, preserving spaces, Unicode and literal control characters without creating fake context records. Permission checks still apply when AGY reads these paths.

The phone opens the picker on a trailing `@`, or via “@ 引用工作文件”. Rows offer navigation/preview and a separate `@` action, including whole-folder references and a current-folder action. Draft reference chips show relative paths, survive reopening a session, and are included in the keychain-protected pending-send payload. An account change clears them with other account caches.

Reference semantics follow [Google's official mentions documentation](https://antigravity.google/docs/at-mentions): paths identify context, and contents are read when needed. This headless integration does not implement the TUI's interactive suggestion protocol or a private binary mention format.


## Hybrid build project snapshots (PC 2.0)

`GET /v1/sessions/{sid}/snapshot?path=<project-directory>` returns a ZIP of a directory inside the session workspace. Requires the normal gateway bearer token. `projectSnapshots` in status capabilities advertises support. Source data is opened through the existing no-follow file boundary checks. Snapshots exclude generated/cache directories, common credential directories, `.env*`, key files, symlinks, the gateway's own data directory and isolated CLI profile. Limits are 5000 entries and 25 MiB total source/ZIP bytes. An unrepresentable Windows path or case collision is rejected by the Windows extractor, not silently renamed. The PC always extracts into a new empty local copy.

This is a source transfer endpoint, not a remote command execution endpoint. Windows/WSL commands run in the PC after an explicit local confirmation. Server builds continue through the ordinary AGY session and its approval policy. There is no unattended remote Windows build queue in this version.


## Running-turn guidance and queued follow-ups (1.5.0)

`capabilities.queue` and `capabilities.steering` advertise support. Existing `POST /v1/sessions/{sid}/messages` accepts optional `delivery`: `normal` (legacy behavior), `queue` (after the current successful turn), or `steer` (at the next model invocation). Text, attachment IDs, workspace references and UUID request ID are unchanged. The client preserves delivery mode in pending-send retries.

A session includes an `inbox` snapshot containing ID, delivery, status, text, creation time, attachment count and error. Pending inputs are stored in SQLite, capped at 20; IDs/payloads are checked for duplicates/conflicts. `DELETE /v1/sessions/{sid}/inbox/{id}` cancels a pending/held message. `PATCH` with `{"action":"resume"}` resumes a held message after revalidation. Dispatched/uncertain inputs are not automatically replayed or cancelled. Restart holds unsent inputs; failed/stopped turns also hold the remaining queue. Deleting a session removes its inbox records.

Guidance uses [official invocation hooks](https://antigravity.google/docs/hooks) to inject `userMessage` steps under a run-scoped token. It never terminates an in-flight command or grants tool permissions. The UI says guidance is awaiting the next model call or has been handed off; handoff is not proof of model comprehension. If a turn ends before guidance is picked up, the still-pending instruction can run as a follow-up. Attachments and references are validated at admission and again at queued execution. In-turn guidance is included separately in the assistant process's `guidance` array so it does not split or replace the active assistant result.

## Official CLI 1.5.9 alignment (1.6.0)

`GET /v1/status` adds `capabilities` flags `autoMode`, `additionalDirs`, `sandbox`, `cliHistory`, `customAgent`, and `incrementalSync`.

- **Auto execution mode**: `POST /v1/sessions` and `PATCH /v1/sessions/{id}` accept `"mode": "auto"` alongside `"plan"` and `"accept-edits"`, forwarding `--mode auto` to `agy`.
- **Multi-directory workspaces (`additionalDirs`)**: Sessions accept up to 8 additional directories (`--add-dir <dir>`), each validated through the same allowed-root and no-symlink credential boundary checks as `cwd`; `GET /v1/sessions/{sid}/files` permits downloads from configured `additionalDirs`. Empty sessions can also switch `cwd` via `PATCH /v1/sessions/{id}`; started sessions return `409`.
- **Terminal sandbox & named agent (`sandbox`, `agent`)**: `sandbox` (`bool`, default `false`) forwards `--sandbox` and sets `enableTerminalSandbox` in session-only `--settings`; `agent` (`[a-zA-Z0-9_.:/-]{1,80}`) forwards `--agent`.
- **Native CLI conversation discovery & resume**: `GET /v1/conversations?q=...&limit=...` reads the isolated `profile_home` `conversation_summaries.db` and `cache/conversation_metadata.json` for top-level conversations. `POST /v1/sessions` accepts an existing `"conversationID"` UUID to reconstruct transcript messages and resume with `--conversation`.
- **Incremental / conditional polling (`?since_revision=<n>`)**: `GET /v1/sessions/{sid}?since_revision=<n>` returns `304 Not Modified` (empty body) when the session revision still equals `n`. `GET /v1/sessions/{sid}/events?since_revision=<n>` skips re-emitting the initial unchanged snapshot at `n`.

## Official CLI 1.5.10 Google standards alignment (1.6.1)

`GET /v1/status` adds `capabilities` flags `defaultMode`, `strictApproval`, and `mcpDeviceTools`.

- **Print timeout (`AGY_PRINT_TIMEOUT`)**: Turns default to `--print-timeout 0` (wait until turn completion per official CLI default). Override via `AGY_PRINT_TIMEOUT` on the gateway process.
- **Official `PreToolUse` & Permission Preset / Mode Matrix**: `review_hook.py` strictly returns Google's documented `"allow"` / `"deny"` decisions (never `"auto_approve"`). `POST /v1/sessions` and `PATCH /v1/sessions/{id}` support all official execution modes (`""`/`"default"`, `"plan"`, `"accept-edits"`, `"auto"`, omitting `--mode` when `"default"`/`""` and setting `"agentMode": ""` in `--settings`) and permission presets (`"review"` -> `"request-review"`, `"proceed-in-sandbox"`, `"strict"`, `"turbo"` -> `"always-proceed"`). Under `"review"` and `"proceed-in-sandbox"`, read-only in-workspace inspections (and in-workspace edits under `"accept-edits"` / `"auto"`) proceed per official rules without breaking sandbox/credential isolation, while `"strict"` gates every tool call.
- **Official MCP Server for Connected Devices (`device_mcp.py`)**: `profiles.prepare()` registers `agy-connected-devices` in the isolated `mcp_config.json`, exposing `connected_device_inspect` and `connected_device_build` over stdio JSON-RPC 2.0 (marking `antigravity/alwaysLoad: true` in `tools/list` when devices are online). When connected devices are online under a profiled gateway, instructions enter cleanly via `PreInvocation` `systemMessage` instead of polluting `USER_INPUT` prompts.
- **Full Transcript & Subagent Fidelity**: `sync_transcript()` and `import_transcript_messages()` resolve `truncated_fields` from sibling `transcript_full.jsonl`, unwrap `<USER_REQUEST>...</USER_REQUEST>` tags, ignore internal `SYSTEM_SDK` `USER_INPUT` steps so mid-turn handoffs/steering do not reset prior steps, and record `subagent_info` updates.
- **Profile Isolation**: `profiles.prepare()` manages `$schema` + `trustedWorkspaces` in `settings.json`, and `profiles.environment()` isolates `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME`, and `XDG_STATE_HOME`.
