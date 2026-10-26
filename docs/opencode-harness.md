# OpenCode harness

How Capybara Camp discovers, shows and drives OpenCode sessions as a third harness next to Codex and Claude Code

This is a design spec. Nothing in it is built yet. It covers the helper (`server/internal/localcli`, `server/cmd/camp-local`), the app (`Sources/`) and the Camp server, and it ends with the decisions the owner still has to make. The Codex model-provider work in [model-providers.md](model-providers.md) is separate; where the two meet, this document says so.

Facts marked as verified were checked on 2026-10-25 against the installed binaries, the OpenCode source at tag `v2.1.4` (commit `68bc26b`), and the local OpenCode database opened with `sqlite3 -readonly` for schema and counts only. No credential value, `auth.json` content or message text was read. Research notes are in `build/providers-research/` on the development Mac (`research-opencode.md`, `critic.md` findings 2 and 3). Repo line numbers are for `claude/v1.5.0` at `a9e449d`.

## Goals

- Show the sessions OpenCode keeps on this Mac (the ones the OpenCode Desktop app and the `opencode` CLI write) in the board, sidebar, chat and child history, the same way Camp shows Codex and Claude sessions.
- Continue those sessions from Camp in chat-only mode, use OpenCode as a planner, and run implementation turns with Camp's permission review and approval relay.
- Run whatever models the user has connected in OpenCode, including Venice AI, OpenRouter and Hugging Face, with the vendor recorded per session.
- Keep every existing Camp rule: profile roots are part of session identity, provider stores are read-only to Camp, sessions owned by another process are refused, uncertain outcomes are never retried silently.

## Non-goals

- OpenCode 1.x. Camp refuses to drive it and does not read its tables.
- Cloud runners for OpenCode before phase 4.
- Moving OpenCode sessions between Macs or to the cloud. OpenCode's export and import routes are experimental.
- OpenCode's own share links, TUI, terminals, Code Mode (`execute`), skills and the `inference` mode (which has no production caller, critic C12).
- Camp holding OpenCode provider keys in phases 1 to 3. Users connect providers in OpenCode.

## Decisions at a glance

| Topic | Decision | Section |
| --- | --- | --- |
| Version | OpenCode 2.x only, floor 2.1.4 | [Binary and versions](#binary-and-versions) |
| Binary | Resolver prefers the Desktop app's bundled CLI; never the Homebrew 1.x build | [Resolver](#resolver) |
| Storage | Read `session_v2` and `session_message` read-only in the data root's `opencode.db` | [Local sessions](#local-sessions) |
| Driver | One private `opencode serve --stdio` per Camp turn, HTTP plus SSE | [Driving turns](#driving-turns) |
| Chat-only | Fork the session once and run chat turns on the fork with deny-all rules | [Chat-only](#chat-only) |
| Planning | Temporary session in the same root with deny-all rules, deleted after the step | [Planning](#planning) |
| Implementation | Session rules from Camp's review, plus a Camp shell jail; ships only after a pilot proves the jail | [Security model](#security-model) |
| Desktop service | Camp never drives turns through it; it refuses busy sessions, interrupts before closing and watches for restarts | [Desktop service](#desktop-service) |
| Providers | OpenCode's own providers and stored credentials | [Providers and models](#providers-and-models) |
| Server | New harness value `OpenCode` and a per-session `model_vendor` column | [Server and cloud contract](#server-and-cloud-contract) |

## Binary and versions

### What is on this Mac

| Item | Value | Evidence |
| --- | --- | --- |
| Homebrew CLI | 1.17.9, OpenCode 1 | `readlink -f /opt/homebrew/bin/opencode` gives `/opt/homebrew/Cellar/opencode/1.17.9/bin/opencode` |
| Desktop app | `/Applications/OpenCode.app` 2.1.4, PID 43319 | `CFBundleShortVersionString`, `ps` |
| Desktop CLI | `~/Library/Application Support/ai.opencode.desktop/cli/2.1.4-arm64/opencode-cli`, Mach-O arm64, 214 MB, mtime 2026-10-25 08:51 | `--version` prints `opencode v2.1.4` |
| Background service | `opencode-cli serve --service`, PID 43575, `http://127.0.0.1:49374`, started 08:51 | `~/.local/state/opencode/service.json` keys `id, password, pid, url, version` (0600; password not read); unauthenticated `GET /api/info` returns 401 |
| Data root | `~/.local/share/opencode`: `opencode.db` (19.3 MB) with `-wal` and `-shm`, `snapshot/`, `shell/`, `log/`, `repos/`, legacy `auth.json` (0600) | `ls` |
| Config root | `~/.config/opencode`: `opencode.json`, `opencode.jsonc`, a plugin `package.json`, and `service.json` holding only `password` | key names only |

The Desktop binary and `service.json` share the 08:51 mtime: Desktop replaced its CLI in place and restarted the service. With releases arriving several times a week, Camp has to expect the service to restart under it (see [Risks](#risks)).

The two major versions differ in CLI, HTTP API, config keys, tool names and storage. 1.17.9 has `serve`, `web`, `attach`, `export`, `import`, `db`, `pr` and un-prefixed `/session` routes; 2.1.4 has `serve [--stdio|--service]`, `service`, `session list|delete|export|import`, `api`, `pair` and `/api/...` routes. Running 1.x against a database that 2.x has migrated writes V1 rows that 2.x never reads again (`packages/core/src/database/v1-migration.bun.ts:220`, one-shot key `migration.v1-v2`, which is `{"phase":"completed"}` here).

### Resolver

A new `opencodeExecutable` in the helper replaces the PATH lookup that `executable()` (`server/internal/localcli/process.go:63-82`) does for `codex` and `claude`. It returns the first candidate that passes the version check:

1. A path the user set in Camp settings, saved as `{"binary": "/abs/path"}` in `<Support>/opencode.json`.
2. For the default root while the Desktop service is running: the Desktop CLI whose `--version` equals `service.json` `version`. Every OpenCode process runs pending migrations when it opens the database, so Camp must never open the user's database with a build newer than the one Desktop runs.
3. The newest `~/Library/Application Support/ai.opencode.desktop/cli/<version>-<arch>/opencode-cli` whose architecture suffix matches the Mac.
4. `opencode` in `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin`, `/bin` (the prefix `runtimeEnvironment` already uses).

The check runs `<binary> --version` with a 3 s timeout and a 4 KiB output cap, accepts `opencode v2.1.4` or `2.1.4`, and requires major version 2 and at least 2.1.4. A 1.x result is never run again in that invocation. When nothing passes, the error names what was found: `Camp needs OpenCode 2. It found OpenCode 1.17.9 at /opt/homebrew/bin/opencode`. Results are cached per helper invocation by path, size and mtime.

Versions newer than the last tested minor still run when the startup checks in [Turn sequence](#turn-sequence) pass (owner decision 8).

## Local sessions

### Profile roots

| Root | How Camp finds it | Label |
| --- | --- | --- |
| `<home>/.local/share/opencode` | `sources()` (`import.go:202-250`) adds this path for each home next to the `.codex*` and `.claude*` scan | `opencode`, or `<user>/opencode` for another home, matching `.codex` and `teammate/.codex-client` |
| `$XDG_DATA_HOME/opencode` | Production only, appended to `ProfileRoots` the way ambient `CODEX_HOME` is (`server/internal/config/local.go:48-52`) | `opencode` |
| A folder the user adds | `add-source`, accepted when its basename is `opencode` and it holds `opencode.db` | parent folder name plus `/opencode` |

`detectProvider` (`import.go:181-195`) gains `isFile(root/opencode.db)` returning `"OpenCode"`, and the source is listed only when the helper can open the database read-only. OpenCode chmods its database 0600, so other users' roots under `/Users/*` are found but cannot be read; they are skipped without an error. The root's basename must be `opencode` because Camp later launches OpenCode with `XDG_DATA_HOME` set to the root's parent for non-default roots.

Source IDs are `OpenCode:<root>` and session IDs `OpenCode:<root>:<ses_id>`, built by `makeSession` (`import.go:197-200`). Channel databases (`opencode-<channel>.db`, `packages/cli/src/database-path.ts:4-12`) are ignored.

### Tables Camp reads

Verified with `sqlite3 -readonly` on the 2.1.4 database (schema and counts only):

| Table | Columns Camp reads | Use |
| --- | --- | --- |
| `session_v2` | required `id, directory, title, version, time_updated, parent_id, model, time_archived`; optional `agent, time_created, time_suspended, idle_outcome, fork_session_id, metadata` | sessions, children, claims |
| `session_message` | `id, session_id, type, seq, time_created, time_updated, data` | transcripts, child transcripts |
| `session_inbox` | `session_id` (count only) | input queued by another process |

`session_v2.id` is `ses_` plus 26 characters (`packages/schema/src/identifier.ts:16-35`): 12 hex characters of the bitwise NOT of `ms*4096 + counter`, so newer IDs sort first, then 14 random base-62 characters. `model` is JSON `{"id","providerID","variant"?}`. `metadata` is JSON that clients may set. `session_message` has a unique index on `(session_id, seq)`; `data` is the public message shape minus `type` and `id`.

Counts on this Mac: 57 sessions (54 top-level, 3 children; 56 created by 1.17.9 and migrated, 1 by 2.1.4), 739 messages, 9 projects, 0 claims, 0 inbox rows, 50 applied migrations ending at `20261010180456_project_time_archived`. The V1 tables `session`, `message` and `part` are still present (56, 178 and 448 rows) and 2.x no longer reads them; Camp ignores them too.

Do not key on `project_id`. 2.x derives it from the git remote, 1.x from the root commit, so IDs changed across versions (`packages/core/src/project.ts:279-320`). Use `directory`.

### Reading rules

- Open with the existing `openReadDB` (`import.go:146-159`: `mode=ro`, `query_only(1)`, `busy_timeout(3000)`, one connection). Never `immutable=1`, which skips WAL frames.
- OpenCode runs WAL with `busy_timeout=5000` and a passive checkpoint on every open (`packages/core/src/database/database.ts:40-44`). Expect at least two writers: the Desktop service and any private server Camp starts. The database grew from 705 to 739 messages between two research passes on the same day.
- Keep each read transaction to one query so checkpoints are not held back.
- Check columns with `PRAGMA table_info` before querying. `tableColumns` (`import.go:161`) accepts only `threads` today; it gains `session_v2` and `session_message`. A missing required column fails that source with `This OpenCode data uses a newer format than Camp supports`. A database with `session` but no `session_v2` fails with `This is OpenCode 1 data. Open OpenCode 2 once to upgrade it`. Camp never upgrades it.
- Unknown message types, content types and tool names are skipped, never fatal.

Session list query:

```sql
SELECT id, title, directory, parent_id, agent, model, version, metadata,
       time_updated, time_archived, time_suspended, idle_outcome
FROM session_v2
WHERE parent_id IS NULL
  AND coalesce(json_extract(metadata, '$.capybara.planning'), 0) = 0
ORDER BY time_updated DESC
LIMIT 5000;
```

Transcript tail:

```sql
SELECT id, type, seq, time_updated, data FROM session_message
WHERE session_id = ? ORDER BY seq DESC LIMIT ?;   -- reversed in Go
```

### Session mapping

| Camp `Session` field (`local.go:48-65`) | OpenCode value |
| --- | --- |
| `ID` | `OpenCode:<root>:<id>` |
| `SessionID` | `session_v2.id` |
| `Provider` | `"OpenCode"` |
| `Root`, `SourceID`, `SourceLabel` | from the source |
| `Title` | `title`, else `OpenCode session` |
| `CWD` | `directory` |
| `Updated` | `time_updated / 1000` |
| `Path` | empty; the transcript fingerprint uses the database files |
| `Archived` | `time_archived IS NOT NULL` |
| `Model` | `providerID + "/" + id` from `model`, which is OpenCode's own `provider/model` form |
| `Effort` | `model.variant` when it is in Camp's effort vocabulary (`session_settings.go:16-40`), else empty |
| `Speed` | empty; OpenCode has no service tiers |
| `IsSubagent` | `parent_id IS NOT NULL` |
| `Vendor` (new, `json:"vendor,omitempty"`) | `model.providerID`, for example `openrouter` |

`Vendor` is per session because one OpenCode root holds several vendors (56 `openrouter` and 1 `venice` sessions here) and a session can switch models mid-way (message types `model-selected` and `model-switched`; critic C13). If the model-providers work has already added a display field to `Source`, OpenCode reuses it for the source and adds only the per-session `Vendor`.

### Transcript mapping

Camp's `Message` (`local.go:67-75`) has role, text, attachments, model, effort and speed. The Codex reader keeps only `userMessage` and `agentMessage` items (`transcript.go:45-94`) and the Claude reader keeps text blocks, so tool calls and reasoning are not part of a Camp transcript today. OpenCode follows the same rule:

| `session_message.type` (count here) | Camp |
| --- | --- |
| `user` (87) | role `user`, text `data.text`, attachments from `data.files[]` |
| `assistant` (563) | role `assistant`, text from the `content[]` items of type `text` joined with a blank line, `Model` and `Effort` from `data.model`; skipped when the joined text is empty and there are no attachments, as `records` already does (`transcript.go:31-43`) |
| `assistant` content `reasoning` (150 items) | not shown |
| `assistant` content `tool` (583 items) | not shown in the stored transcript; shown live as `activity` during Camp turns |
| `system` (46), `synthetic` (8), `skill` | not shown; these are injected instructions and reminders |
| `idle` (33) | not shown; `data.outcome` (`succeeded`, `failed`, `interrupted`) feeds session state |
| `compaction` | not shown; earlier messages stay visible |
| `shell` | not shown; these are commands the user ran with `!` |
| `model-selected`, `model-switched` (2), `agent-selected`, `location-switched` | not shown |
| anything else | skipped |

Message IDs are `session_message.id` (`msg_...`), which stay stable, so export ordinals and tombstones in the transcript index keep working. OpenCode updates assistant rows in place while it streams; the content revision for an export page hashes `(id, time_updated)` of its rows. `fingerprint` (`transcript.go:187-215`) adds `opencode.db` and `opencode.db-wal` for OpenCode sessions, as it does for Codex's SQLite files.

Tool names differ between migrated 1.x history and 2.x. Counts here: `shell` 309, `read` 104, `edit` 71, `write` 43, `bash` 36, `task` 6, `grep` 6, `webfetch` 4, `glob` 3, `question` 1. Where Camp names tools (activity text, child discovery), it treats `bash` as `shell` and `task` as `subagent`, and reads edit targets from `input.path` (2.x, 56 items) or `input.filePath` (1.x, 15 items). Tool `state.status` is `completed` (550) or `error` (33) in stored history; `running` appears only while a turn is live.

### Attachments

2.x stores prompt files inline in the user message as `{data: <base64>, mime, source: {type: "uri", uri}, name?, description?}` (`packages/core/src/session/prompt.ts:95-189`). `attachments.Inspect` classifies blocks by `type` (`server/internal/attachments/content.go:96-109`), which these lack, so the OpenCode reader rewrites each file before inspection:

```json
{"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "<base64>"}}
```

`type` is `image` for `image/*`, `audio` for `audio/*` and `document` otherwise. A file with no `data` becomes a `local_image`-style reference. The existing limits apply: 16 MiB per body and 64 per message (`content.go:15-17`). No user message here has files yet (31 have an empty `files` array).

### Subagents and child history

OpenCode's `subagent` tool (`task` in 1.x) creates a child `session_v2` row with `parent_id` set. The parent's tool item records the child in `state.metadata`: `{sessionID, status}` in 2.x (`packages/core/src/tool/plugin/subagent.ts:264`) and `{sessionId, parentSessionId, model}` in migrated 1.x history (verified: 3 items here).

`childrenForLimit` (`children.go:61-80`) gains an OpenCode branch:

```sql
SELECT id, title, agent, model, time_updated, idle_outcome, time_suspended
FROM session_v2 WHERE parent_id = ? ORDER BY time_created LIMIT ?;
```

| `Child` field (`children.go:14-24`) | Value |
| --- | --- |
| `ID` | `OpenCode:<root>:<child id>` |
| `SessionID` | child `id` |
| `Name` | child `title`, else the parent tool's `input.description` |
| `Phase` | child `agent` (`general`, `explore`) |
| `Status` | `failed` for parent tool `error` or `idle_outcome = failed`, `complete` for `completed` or `succeeded`, `interrupted` for `interrupted`, otherwise `unknown` |
| `Model` | child `providerID/id` |
| `Updated` | `time_updated / 1000` |

A stored `running` state or a set `time_suspended` never shows a child as running on its own. As `docs/go-local-helper.md` says, sub-agent history does not prove a process is running; running comes only from a live observation. `child_history.go` (`:54`, `:79`, `:105-122`) gets the same branch so catalogs and export pages for children read `session_message` with the mapping above and `IsSubagent: true`. `assertAvailable` already refuses subagent sessions (`conversation_ownership.go:16-19`).

### Activity

The `activity` action (`activity.go:83-130`) runs every 5 s from Swift. For an OpenCode source it adds:

1. `Models[source.ID]` from the model cache in [Providers and models](#providers-and-models).
2. Live state from the Desktop service, only for the signed-in user's default root:
   - Read `service.json` from `$XDG_STATE_HOME/opencode` or `~/.local/state/opencode` (`packages/client/src/service-probe.ts:39-41`). OpenCode's client code calls this file "the complete discovery contract" (`packages/client/src/effect/service.ts:18`).
   - Require `url` to be `http://127.0.0.1:<port>` and `pid` to be alive.
   - `GET /api/info` with Basic auth `opencode:<password>`; require `pid` and `version` to match the file.
   - `GET /api/session/active` returns `{"data": {"ses_...": {"type": "running"}}}` for drains this process owns (route description in `packages/protocol/openapi.json`). Each listed session becomes `LiveState{State: "running", Owner: "OpenCode", PID: <service pid>}`.
   - For each running session's directory, at most 8, `GET /api/permission/request?location[directory]=<dir>`. A pending request for that session makes its state `waiting`, so Desktop prompts show in Needs you. Codex Desktop cannot offer this today (`docs/codex-activity.md`). Camp never answers these requests.
   - Each request has a 2 s timeout. Any failure reports `OpenCode status is unavailable` in `Errors[source.ID]` and never the server's own error text.
3. Without a healthy service, Camp reports no live state. A set `time_suspended` means "running or orphaned" (`packages/core/src/session/store.ts:208-235`), which is not proof of life; it only matters to the ownership check.

The helper holds the service password in memory for those requests. It never writes it, logs it, puts it in an event or error, or passes it to a child process.

Camp's own turns already drive their card state through conversation events. `CodexActivityWatch` (`Sources/CodexActivityWatch.swift:26`) stays Codex-only. A streaming `opencode-activity-watch` on `GET /api/event` can replace polling later if 5 s proves too slow.

## Driving turns

### Driver choice

All three drivers were exercised against 2.1.4 with a fake OpenAI-compatible provider during research:

| Need | `serve --stdio` | `acp` | `run --format json` |
| --- | --- | --- | --- |
| Process model | private server per turn, exits on stdin EOF (9 to 40 ms) | private server wrapped in NDJSON JSON-RPC | one process per message |
| Pick the session ID before the first prompt, as Camp's lock requires (`conversation.go:294-305`) | yes, `POST /api/session {"id"}` | no | no |
| Per-session permission rules | `permissions` on create or `PATCH` | config only | config only |
| Replace the tool shell environment | `PUT /api/session/{id}/environment` | no | no |
| Approvals | `permission.asked` event, then `.../reply` | `session/request_permission` | none: reject all, or `--auto` approves all |
| Cancel | `POST /api/session/{id}/interrupt` | `session/cancel` | kill |
| Events | typed 2.x events with durable sequence numbers | ACP translation | 1.x part shapes |
| Child sessions | same event feed plus `parent_id` | custom notification | not shown |

Camp uses `serve --stdio`. It is the only driver that lets Camp choose the session ID, set session rules and set the shell environment, and its process model matches `codex app-server --stdio`. `run` cannot relay approvals at all. ACP hides the server, so Camp could not set rules. The HTTP API is labelled experimental (`info.version 0.0.1`, 124 paths and 149 operations in `packages/protocol/openapi.json`); Camp uses only routes outside `/api/experimental/`.

### Launch

```
<opencode-cli> serve --stdio --port 0
```

The helper spawns it with `Dir` set to the session's directory and `Setpgid`, the same process-group handling `connectWithLimit` uses (`connection.go:51-124`), wrapped by `providerCommand` and `processguard` when `a.confined` is set (`process.go:56-61`). It reads one stdout line of at most 4 KiB within 10 s, which must be `{"url":"http://127.0.0.1:<port>"}` (`packages/cli/src/server-process.ts:206`), then keeps draining stdout and stderr into bounded tails that are never shown raw. The server lives until its stdin closes (`server-process.ts:211,231`).

Environment, built by an OpenCode branch in `runtimeEnvironment` (`process.go:20-54`):

| Variable | Value | Reason |
| --- | --- | --- |
| `OPENCODE_PASSWORD` | 32 random bytes, base64url, new for each launch | HTTP Basic auth. OpenCode reads the password only from this variable (`packages/cli/src/env.ts:10-13`); see [Keys](#keys-and-securitymd) |
| `OPENCODE_CLIENT` | `capybara-camp` | names Camp in OpenCode's logs |
| `OPENCODE_CONFIG_DIR` | `<Support>/opencode/config`, an empty 0700 folder | replaces `~/.config/opencode`, so the user's plugins, MCP servers, agents and `shell` setting do not load (`server-process.ts:36-38,122`) |
| `OPENCODE_DISABLE_PROJECT_CONFIG` | `1` | project `.opencode/` and `opencode.json` do not load (`server-process.ts:123-125`) |
| `OPENCODE_DISABLE_CLAUDE_CODE` | `1` | skips `~/.claude` skills |
| `OPENCODE_DISABLE_AUTOUPDATE` | `1` | Camp never updates OpenCode |
| `OPENCODE_DISABLE_FREE_MODELS` | `1` | hides the free `opencode/*` models that otherwise appear without credentials |
| `OPENCODE_DISABLE_MODELS_FETCH` | `1` | no request to models.dev at start; OpenCode uses the catalog cached in its `kv` table |
| `OPENCODE_CONFIG_CONTENT` | Camp's config below, never a secret | ranks above global and project config and below macOS managed settings (`packages/core/src/config.ts:228-290`) |
| `XDG_DATA_HOME`, `XDG_STATE_HOME`, `XDG_CACHE_HOME` | set to the root's parent and its siblings for non-default roots only | the default root resolves from `HOME` |
| removed | every other `OPENCODE_*`, `OPENROUTER_API_KEY`, `VENICE_API_KEY`, `HF_TOKEN`, `HUGGING_FACE_HUB_TOKEN`, plus the existing strip list (`process.go:27`) | ambient values must not change the root or credentials |

`OPENCODE_CONFIG_CONTENT`:

```json
{
  "share": "disabled",
  "update": "disable",
  "mcp": {
    "servers": {
      "camp_context": {"type": "local", "command": ["<camp-local>", "context-tool", "<manifest>"]}
    }
  },
  "shell": "<Support>/opencode/run/<launch-id>/zsh"
}
```

`mcp` is present only when the turn has a context grant (`conversation.go:248-269`). Its tool action is then `camp_context_read_session`, because OpenCode names MCP tools `<server>_<tool>` (`packages/core/src/tool/mcp.ts:23`). `shell` is present only in implementation mode (see [Shell jail](#shell-jail)).

### Turn sequence

All requests send `Authorization: Basic base64("opencode:<password>")` and `x-opencode-directory: <session directory>`, and use a 20 s timeout like Codex RPCs.

1. `GET /api/info` returns `{version, pid, urls, paths}`. Require `version` to equal the resolved binary's version and `pid` to be the child's PID.
2. Ownership check (see [Desktop service](#desktop-service)), unless this is a new session.
3. Session, by mode:

   | Case | Request |
   | --- | --- |
   | New session (plan implementation, or a new-session sheet) | Generate `ses_...` in OpenCode's format, take the lock `OpenCode:<root>:<id>`, then `POST /api/session` (body below) and emit `{"type":"session","sessionID":"ses_..."}` |
   | Chat on an existing session | `POST /api/session/{id}/fork {}`, then `PATCH` the fork (see [Chat-only](#chat-only)), emit `{"type":"forked","sessionID":"<fork>","from":"<id>"}` |
   | Any turn on a session Camp created (`metadata.capybara.owner = "camp"`) | `PATCH /api/session/{id} {"permissions": [...]}` with the rule set for this turn's mode when it differs; no journal |
   | Planning step | `POST /api/session` for a temporary session (see [Planning](#planning)) |
   | Implementation on an existing session | journal the current `permissions`, then `PATCH /api/session/{id} {"permissions": [...]}` |

   ```json
   POST /api/session
   {
     "id": "ses_0e1d2c3b4a59Xk2PqR7sT0uVwY",
     "title": "Ask about the login redirect",
     "location": {"directory": "/Users/me/code/app"},
     "agent": "build",
     "model": {"id": "vendor/model-id", "providerID": "openrouter", "variant": "high"},
     "permissions": [{"action": "*", "resource": "*", "effect": "deny"}],
     "metadata": {"capybara": {"owner": "camp", "mode": "chat"}}
   }
   ```

4. `PUT /api/session/{id}/environment {"variables": {...}}` with `PATH`, `HOME`, `LANG`, `USER`, `TMPDIR` and nothing else. The call replaces the whole environment that session's shells start with (`packages/core/src/shell.ts:268-280`), so Camp must pass these itself.
5. When the user picked a model or effort that differs from the session's: `POST /api/session/{id}/model {"model": {"id", "providerID", "variant"}}`. This persists on the session, so OpenCode Desktop uses the new model afterwards too.
6. Open `GET /api/event` and wait for `server.connected`, so no early event is missed.
7. `POST /api/session/{id}/prompt`:

   ```json
   {"id": "msg_<Camp request id>", "text": "<prompt>", "files": [{"uri": "data:image/png;base64,...", "name": "screen.png"}]}
   ```

   `id` must start with `msg_` and makes the call idempotent. The response is the admitted inbox item; execution is asynchronous. Emit `settings` with the session's model and variant, then `{"type":"started","turnID":"msg_..."}`. From here on, a local failure is reported as `uncertain` (`conversation.go:145-154`).
8. Relay events for this session ID until a terminal event (next table).
9. Restore journaled permissions if step 3 changed them, delete the temporary planning session if there is one, close stdin and reap the process group.

### Event mapping

SSE frames are `data: {id, created, type, location?, data, durable?}` with a heartbeat every 15 s. Camp drops frames whose `data.sessionID` is not the turn's session. The feed is volatile: a slow reader overflows at 4,096 queued frames and frames sent during a disconnect are lost (`packages/server/src/event-feed.ts`). After any reconnect, Camp re-reads `GET /api/session/{id}/message?order=asc` from the turn's first message to rebuild the text before continuing.

| OpenCode event | Camp event |
| --- | --- |
| `session.text.delta` `{assistantMessageID, ordinal, delta}` | `text` with the whole visible text of this turn so far, through `emitConversationText` (2 MB cap, 8 KiB in planning; `conversation.go:371-382`) |
| `session.tool.called` | `activity`: the command's first line for `shell`, `Editing <path>` for `edit` and `write`, the tool name otherwise |
| `session.reasoning.*` | dropped, as in Codex |
| `session.usage.updated` | `usage` with input and output tokens |
| `session.retry.scheduled` | `notice`: `OpenCode is retrying the model request` |
| `permission.asked` | approval relay (next section) |
| `permission.replied` | `relay.Cancelled` for that request |
| `form.created`, `form.cancelled` | question relay, `relay.Cancelled` |
| `session.execution.succeeded` | `done` |
| `session.execution.failed` | `error` with a mapped message: `The model provider refused OpenCode's key. Check it in OpenCode` for 401 and 403, `The provider account is out of credit` for 402, otherwise `OpenCode could not finish this turn` |
| `session.execution.interrupted` | `cancelled` when Camp asked to stop, otherwise `error`: `OpenCode stopped this turn` |
| `session.created` with `parentID` equal to this session | ignored; Camp's rules deny subagents |

### Steering, stop, approvals and questions

Steering: the control line `{"type":"steer","id","text"}` becomes `POST /api/session/{id}/prompt {"id":"msg_<id>","text":...,"delivery":"steer"}`. A 2xx answer emits `steerAccepted`, an error emits `steerRejected` with `OpenCode did not accept the message`. OpenCode delivers steering at the next safe step boundary.

Stop: the control line `stop` becomes `POST /api/session/{id}/interrupt`. Camp waits up to 3 s for `session.execution.interrupted`, then closes stdin. Interrupting releases the execution claim; closing stdin first would preserve it (`specs/v2/session.md`, "shutdown interruption and unclean process death preserve" the claim) and the Desktop service would resume the turn later (critic finding 3). If the interrupt fails or times out, Camp reports `uncertain` and keeps the turn in the journal.

Approvals: `approvalRelay.Request` (`approval.go:105-192`) gains an OpenCode branch. The relay's connection interface (`approval.go:15-18`, `Write` and `RejectTool`) gets an HTTP adapter.

| `permission.asked` action | Relay kind | Detail shown | Can approve |
| --- | --- | --- | --- |
| `edit` (covers edit, write, patch) | `file` | `metadata.files[]` diffs `{file, patch, additions, deletions, status}` (`packages/core/src/tool/plugin/edit.ts:271-280`, `write.ts:78-82`) | only with a complete diff for every file, matching the Codex rule |
| `shell` | `command` | `resources` (one entry per parsed command) and the directory | yes |
| `webfetch`, `websearch` | `tool` | `resources` | yes |
| anything else | `tool` | action and resources | yes |

The request must carry this turn's session ID or the relay rejects it. The answer is `POST /api/session/{id}/permission/{requestID}/reply {"decision": "once"}` or `{"decision": "reject"}` (204). Camp never sends `always`, which would write a project-wide saved rule (`docs/go-local-helper.md`: replies cannot add permissions or change saved rules). The relay's bounds apply: 16 pending requests, 64 KiB per detail.

Questions: the `question` tool creates a form `{id: "frm_...", title, fields[]}`. Fields map to Camp questions (choice fields to options, text fields to `allowText`), and answers go to `POST /api/session/{id}/form/{formID}/reply`. The field schema has to be confirmed in the contract test before phase 3.

### Resume and new sessions

Resume is any API call on an existing `ses_...` ID; there is no resume handshake. New sessions follow Camp's existing order: the helper generates the ID, takes the lock, creates the session, then publishes the `session` event (`conversation.go:294-305`). The Swift side already accepts a `session` event when `newSession` is set (`Sources/LocalConversation.swift:146-151`), and `ses_...` passes `LocalContinuationBinding.validProviderID` (`Sources/CampLocalContinuation.swift:27-29`).

Session locks need no change: `OpenCode:<root>:<id>` per session and `planning:OpenCode` (`conversation.go:233-241`).

## Camp modes

OpenCode has no per-prompt permissions. The prompt body takes only `id, text, files, agents, skills, metadata, delivery, resume`. Rules live on the agent and the session. Evaluation takes the last matching rule over agent rules, then session rules, then saved "always" rules, and a deny from agent or session rules wins outright (`packages/core/src/permission.ts:74-83,145-165`). A tool whose last matching rule is `{"action": <tool or *>, "resource": "*", "effect": "deny"}` is removed from the model's tool list (`packages/core/src/tool.ts:293-296`), which is how Camp hides tools.

### Rule sets

Chat and planning:

```json
[
  {"action": "*", "resource": "*", "effect": "deny"},
  {"action": "camp_context_*", "resource": "*", "effect": "allow"}
]
```

Implementation, `opencodeMode: "ask"`:

```json
[
  {"action": "*", "resource": "*", "effect": "ask"},
  {"action": "read", "resource": "*", "effect": "allow"},
  {"action": "read", "resource": "*.env", "effect": "ask"},
  {"action": "read", "resource": "*.env.*", "effect": "ask"},
  {"action": "read", "resource": "*.env.example", "effect": "allow"},
  {"action": "glob", "resource": "*", "effect": "allow"},
  {"action": "grep", "resource": "*", "effect": "allow"},
  {"action": "todowrite", "resource": "*", "effect": "allow"},
  {"action": "question", "resource": "*", "effect": "allow"},
  {"action": "camp_context_*", "resource": "*", "effect": "allow"},

  {"action": "execute", "resource": "*", "effect": "deny"},
  {"action": "subagent", "resource": "*", "effect": "deny"},
  {"action": "skill", "resource": "*", "effect": "deny"},
  {"action": "external_directory", "resource": "*", "effect": "deny"},
  {"action": "webfetch", "resource": "http://127.0.0.1*", "effect": "deny"},
  {"action": "webfetch", "resource": "http://localhost*", "effect": "deny"},
  {"action": "webfetch", "resource": "http://[::1]*", "effect": "deny"}
]
```

`opencodeMode: "acceptEdits"` inserts `{"action": "edit", "resource": "*", "effect": "allow"}` before the fixed denies. The fixed denies always come last:

- `execute` is Code Mode JavaScript with `fetch` (`packages/core/src/codemode/tool.ts:85`).
- `subagent` is denied because child sessions are created without the parent's session rules (`subagent.ts:186-192` passes only `parentID, title, agent, model`), so a child would run under the `general` agent's allow-all rules.
- `external_directory` keeps the read and edit tools inside the project.
- Loopback `webfetch` keeps the model away from OpenCode's own servers. The resource format for `webfetch` has to be confirmed in the contract test.

There is no Inherit choice for OpenCode. Inheriting would leave the `build` agent's defaults, which allow every action (`packages/schema/src/agent.ts:41-52`).

Saved "always" rules in the `permission` table (per project; 0 rows here) are evaluated after session rules, so a saved allow overrides Camp's `ask`. They cannot override a deny. Implementation therefore puts the project's saved rules (`GET /api/permission/saved`) in the approval fingerprint.

### Chat-only

The first Camp chat turn on a session the user created in OpenCode forks it: `POST /api/session/{id}/fork {}` copies the full history into a new session, then `PATCH /api/session/{fork}` sets `{"title": "<title> · Camp chat", "permissions": <chat rules>, "metadata": {"capybara": {"owner": "camp", "chatFork": "<id>"}}}`. The helper emits `forked`; Swift binds the turn to the fork and selects its card once the next scan lists it. Later chat turns on the fork card continue the fork. Chat from the original card makes a new fork, as forking in OpenCode itself does.

The user's own session is never modified. This follows `docs/session-permissions.md` ("No settings or rules are silently written into the provider's configuration") and avoids leaving changed rules behind on a session the Desktop service may resume (critic finding 3). The fork keeps Camp's deny-all rules when opened in Desktop.

The prompt carries no extra instruction text: with every tool but the context tool removed, the model has nothing else to call.

### Planning

A planning step creates a temporary session in the same root, `POST /api/session` with the chat rules, `"title": "Capybara Camp planning step"` and `"metadata": {"capybara": {"owner": "camp", "planning": true}}`. The prompt starts with the same bounded-step instruction Codex receives as developer instructions (`conversation_codex.go:79-82`). Output is capped at 8 KiB by `emitConversationText`. After the terminal event the helper calls `DELETE /api/session/{id}`. Discovery hides sessions tagged `planning` while they exist, and the turn journal deletes any left behind by a crash.

The step needs the user's real database because OpenCode keeps provider credentials there. `OPENCODE_DB=:memory:` writes nothing, but a server started that way has no stored credentials and cannot call the model. Planning on OpenCode is single-plan or one side of a comparison; `LocalPlanMode.accepts` (`Sources/LocalPlanning.swift:11-13`) admits OpenCode with two different harnesses still required for comparison.

### Implementation

Implementation needs a saved permission grant (`opencodeMode`), the approval fingerprint, and the shell jail. On a session the user created in OpenCode, Camp journals the session's current `permissions`, applies the implementation rule set with `PATCH` at turn start and restores the journaled rules after the terminal event, so OpenCode Desktop keeps the user's own behaviour. Sessions Camp created (`metadata.capybara.owner = "camp"`) get the rule set of each turn's mode and keep the last one, so a chat turn after an implementation turn on the same fork runs with the chat rules again.

Camp refuses implementation when the project directory contains the OpenCode data root, state root, config root or Camp's support folder, because project-scoped rules would then cover OpenCode's database and passwords.

`normalizePermissions` (`permissions.go:23-60`) gains the key `opencodeMode` with values `ask` and `acceptEdits`, required for OpenCode implementation and forbidden for other harnesses. `permissionCatalog` (`permissions.go:158`) returns a fixed catalog for OpenCode without starting a server: modes `ask` and `acceptEdits`, labels `Ask before edits and commands` and `Edit project files without asking`.

The execution fingerprint (`execution_context.go:74-161`) for OpenCode hashes `[provider, root, cwd]`, the permission selection, the resolved binary path and version, the Camp rule-set version, and the responses of `GET /api/config`, `GET /api/agent/build` and `GET /api/permission/saved` from one short-lived private server. Responses are hashed, never stored.

## Security model

### What a model-run command can reach

OpenCode has no OS sandbox. Its shell tool runs commands as the user, with the server's rights. Critic finding 2 showed that `ps eww` exposes `OPENCODE_PASSWORD` from a 2.1.4 `serve --stdio` process although OpenCode deletes it from its own `process.env` (`server-process.ts:85-88`); the kernel keeps the original exec environment. Reading the source added more channels:

| Channel | What a shell command could do | Basis |
| --- | --- | --- |
| Server environment through `sysctl(KERN_PROCARGS2)` | read the server password and any key in the server's environment | verified, critic finding 1 and 2 |
| HTTP API with that password | reply `always` to its own approval prompts; `PATCH` its own session rules; `PATCH /api/experimental/config`; `POST /api/session/{id}/shell` | routes in `openapi.json` |
| Desktop service password in `~/.local/state/opencode/service.json` | the same against the Desktop service, across all projects | file present, 0600, same user |
| SQLite writes to `opencode.db` | rewrite `session_v2.permission`, which OpenCode re-reads from the database on every permission check (`packages/core/src/session/store.ts:96-98`, `permission.ts:145-150`), or insert saved allow rules | source read |
| SQLite reads | read plaintext keys in the `credential` table (columns `id, integration_id, label, value, connector_id, method_id, active, time_created, time_updated`) and other sessions' transcripts | schema verified, values not read |
| Project config | write a plugin under `.opencode/`, which the config watcher loads into the unsandboxed server | config reload in `packages/core/src/config.ts` |
| Subagents | child sessions run without the parent's session rules | `subagent.ts:186-192` |
| Code Mode | in-process JavaScript with `fetch` | `codemode/tool.ts:85` |
| Read and edit tools outside the project | read the database or passwords, write anywhere | agent defaults allow all |

There is no upstream switch that closes these. The password can only come from the environment (`env.ts:10-13`).

### Options

| Option | What it does | What remains open |
| --- | --- | --- |
| A. Chat and planning only | Shell, edit, execute and every other tool are removed by deny rules; no command ever runs | no OpenCode implementation in Camp |
| B. Implementation with a Camp shell jail | OpenCode's `shell` setting points at a Camp wrapper that runs every shell tool command under `sandbox-exec` with a Camp profile; session rules and config isolation close the tool channels | the server process itself is not sandboxed, so the read, edit and write tools rely on rules; `sandbox-exec` is deprecated by Apple but present and used by Codex; unproven until the pilot |
| C. Implementation behind a warning | No jail; Camp tells the user the model can approve its own requests | every channel above |
| D. Sandbox the whole server | `sandbox-exec` around `serve --stdio` | the shell inherits the server's own rights to the database and its port, so self-approval stays open |

Recommendation: ship A in phase 2 and B in phase 3, after a pilot shows each channel in the table is closed. If the pilot fails, OpenCode stays chat and planning only. This is owner decision 1.

### Shell jail

OpenCode resolves the shell tool's executable from config `shell` before `$SHELL` (`packages/core/src/shell/select.ts:179-183`) and runs `<shell> -c <command>` (`select.ts:164-169`, `shell.ts:277,288,311`). Only `fish` and `nu` are refused as incompatible (`select.ts:13-23,78-80`). The tool's input has no shell parameter (`packages/core/src/tool/plugin/shell.ts:48-62`).

For each implementation launch the helper writes, in `<Support>/opencode/run/<launch-id>/` (0700, removed after the turn):

- `zsh`, a script: `exec /usr/bin/sandbox-exec -f <dir>/jail.sb /bin/zsh "$@"`. The name keeps OpenCode's tool description accurate.
- `jail.sb`, the seatbelt profile with this launch's project and root paths filled in.

The profile starts from Codex's workspace-write seatbelt policy (Apache-2.0, credited the same way as the Codex prompt in model-providers.md) and adds the rules below. The order matters because a later matching rule overrides an earlier one; the pilot checks each rule from inside a jailed command.

```scheme
(deny network*)
(deny file-write*)
(allow file-write* (subpath "<project>") (subpath "<launch tmp>") (literal "/dev/null"))
(deny file-write* (subpath "<project>/.opencode") (regex #"^<project>/opencode\.jsonc?$"))
(deny file-read* (subpath "<OpenCode data root>") (subpath "<OpenCode state root>")
                 (subpath "<OpenCode config root>") (subpath "<Camp support>"))
```

With all network denied, a command that reads the password cannot reach either server. The database and `service.json` cannot be read or written. `TMPDIR` in the session environment points at the launch's tmp folder. Shell network access stays off in phase 3 (owner decision 7); if it is allowed later, the profile denies only the loopback ports of the private server and the Desktop service.

Pilot checks, run by the contract script from inside a jailed shell command: `curl` to the private server and the Desktop service fails, `sqlite3` cannot open `opencode.db`, `cat` of `service.json` fails, a write outside the project fails, and an approved edit inside the project succeeds.

## Desktop service

Camp never runs its turns through the Desktop service. That service loads the user's config and plugins, and Camp cannot set its environment or isolate its config. Every Camp turn uses a private `serve --stdio` on the same database. OpenCode allows that, but execution is local to each process and there is no cross-process lock (`specs/v2/session.md`, "Execution Is Process-Local"). Camp adds its own checks before, during and after each turn.

Before a turn on an existing session (`assertAvailable`, `conversation_ownership.go:16-24`, new OpenCode branch):

1. Refuse when `session_v2.time_suspended` is set and the turn journal has no entry for it: `OpenCode reports this session as running elsewhere. Finish or stop it in OpenCode, then try again`. Every execution writes this claim at start, so it also covers the TUI, `opencode run` and editor ACP clients.
2. Refuse when `session_inbox` has rows for the session, meaning input is queued in another process.
3. When the Desktop service is healthy, refuse if `GET /api/session/active` lists the session: `This session is open in OpenCode. Camp waits until it is closed there`.
4. When `service.json` names a dead PID while `/Applications/OpenCode.app` is running, or a Desktop CLI newer than the service's version is installed, refuse: `OpenCode is restarting. Try again in a moment`. The restarted service sweeps every claimed top-level session at boot (`packages/core/src/session/store.ts:197-207`, `packages/core/src/session/execution/restart.ts:46-60`).

During a turn on the default root, the helper checks `service.json` every second. If the PID changes, the new service may resume Camp's live claim and run the turn twice (critic finding 3). Camp then interrupts its own turn, waits up to 10 s for the new service to answer `/api/info`, calls the service's `POST /api/session/{id}/interrupt` if `/api/session/active` lists the session, and reports `uncertain`: `OpenCode restarted during this turn. Check the session in OpenCode before trying again`.

Stopping: always `POST /interrupt` before closing stdin, as in [Steering, stop, approvals and questions](#steering-stop-approvals-and-questions).

Turn journal: `<Support>/opencode-turns.json`, 0600, written atomically under a lock as `saveJSON` does (`local.go:241-264`):

```json
{"version": 1, "turns": [{"root": "/Users/me/.local/share/opencode", "sessionID": "ses_...", "helperPID": 4242,
  "startedAt": 1792943477396, "mode": "implementation", "restorePermissions": [ ... ], "deleteAfter": false}]}
```

An entry is written before the first `PATCH` or prompt and removed after restore and delete succeed. A new helper action `opencode-recover`, called by Swift at launch and before each OpenCode turn, handles entries whose helper PID is gone: it restores journaled rules when the session is not active elsewhere, deletes temporary planning sessions, and marks sessions whose claim is still set as outcome unknown (`OpenCode may finish this turn the next time the OpenCode app starts`). Camp cannot release an orphaned claim itself: `/interrupt` is a no-op for executions another process owns.

The Desktop window follows only its own service's event feed, so it does not show a Camp turn live. It shows the new messages after it reloads the session.

## Providers and models

### OpenCode's own providers

OpenCode turns use the providers the user connected in OpenCode. In 2.x, `/connect`, `opencode auth login` and `POST /api/integration/{id}/connect/key` store keys as plaintext JSON in the database's `credential` table, and stored credentials come before environment variables (`packages/core/src/integration.ts:393-406`). This Mac has `openrouter` (active NULL) and `venice` (active 1) rows, and the older `auth.json` from 1.x is still on disk (critic C11). Camp never reads either.

Running Venice AI, OpenRouter and Hugging Face through OpenCode needs nothing from Camp. They are built-in providers in OpenCode's models.dev catalog (`venice` with 128 models, `openrouter` with 390, `huggingface` with 81 in the copy cached here), and 2.x has a native Venice route `@opencode/ai/providers/venice`. Any OpenAI-compatible endpoint can be added in OpenCode's config with `package: "@opencode/ai/providers/openai-compatible"` and `settings.baseURL`. OpenCode uses Chat Completions for these, so an endpoint without the Responses API, which model-providers.md cannot serve through Codex, works through OpenCode.

Because Camp runs OpenCode with its own config folder, providers defined only in the user's `~/.config/opencode/opencode.json` are not available to Camp turns in phases 1 to 3; built-in providers with stored credentials are. Owner decision 6 covers loading the user's config.

Camp-managed OpenCode profiles, with keys in Camp's Keychain like the Codex provider profiles, are deferred (owner decision 13). If chosen, each gets its own data root under `<Support>/opencode-profiles/<slug>/`, OpenCode gets a provider block whose `settings.baseURL` points at the helper's loopback proxy with only the per-launch bearer in `env`, and the proxy's path allowlist in model-providers.md grows to include `POST /v1/chat/completions`.

### Model picker

`modelsFor` runs on every 5 s activity poll and cannot start a server. The helper keeps a cache per root at `<Support>/opencode-models/<sha256(root)>.json`:

```json
{"version": 1, "fetchedAt": 1792943477, "opencode": "2.1.4",
 "models": [{"id": "openrouter/vendor/model-id", "label": "Model name", "efforts": ["low", "medium", "high"], "defaultEffort": ""}]}
```

It is written from `GET /api/model` (`Model.Info {id, modelID, providerID, name, variants[], enabled, status, ...}`) by every Camp turn's server, and by a new helper action `opencode-models` that Swift calls when an OpenCode model menu opens and the cache is missing or older than an hour. The list keeps enabled models of providers with credentials, puts models already used in this root first (from `session_v2.model`), always includes the session's own model, and stops at 60 entries; OpenRouter alone lists hundreds. Efforts are the variants that fall in Camp's effort vocabulary. Speeds are `standard` only. `capabilitiesFor` (`models.go:104`) reads the same cache.

### Vendor per session

The session's vendor is `model.providerID`. The app shows it next to the harness, for example `OpenCode · OpenRouter`, using a short map (`openrouter` OpenRouter, `venice` Venice AI, `huggingface` Hugging Face, `anthropic` Anthropic, `openai` OpenAI, `opencode` OpenCode Zen) and the raw ID otherwise. Each assistant message keeps its own `providerID/model`, so a session that changed vendors shows each reply's model.

## Keys and SECURITY.md

- Phases 1 to 3 keep provider keys inside OpenCode. Camp reads neither the `credential` table nor `auth.json`, and the shell jail denies model-run commands access to the data root. `SECURITY.md:31` ("Local provider credentials stay with their CLIs") stays true for OpenCode.
- The private server's password is the one secret Camp puts in an environment variable, because OpenCode accepts it nowhere else (`env.ts:10-13`). It is random per launch, dies with the launch, and is useless to a jailed command that has no network. It never appears in argv, files or logs.
- The helper reads the Desktop service password from `service.json` for status requests only, as described in [Activity](#activity) (owner decision 10).

`SECURITY.md` gains, under Current boundaries: "OpenCode keeps provider keys in its own database. Camp does not read them. Camp starts a private OpenCode server for each turn, protected by a password that lasts for that turn, and runs OpenCode's shell commands in a macOS sandbox that blocks network access and OpenCode's own files." The last clause is added only when phase 3 ships.

## Server and cloud contract

### Migration 00044

The next free migration number (00044 today) lands with phase 2 sharing:

```sql
-- +goose Up
-- OpenCode is a third harness. Its sessions can switch model vendors, so the
-- vendor is stored per session.
ALTER TABLE profiles DROP CONSTRAINT profiles_provider_check,
    ADD CONSTRAINT profiles_provider_check CHECK (provider IN ('Codex','Claude','OpenCode'));
ALTER TABLE planning_participants DROP CONSTRAINT planning_participants_provider_check,
    ADD CONSTRAINT planning_participants_provider_check CHECK (provider IN ('Codex','Claude','OpenCode'));
ALTER TABLE provider_accounts DROP CONSTRAINT provider_accounts_provider_check,
    ADD CONSTRAINT provider_accounts_provider_check CHECK (provider IN ('Codex','Claude','OpenCode'));
ALTER TABLE planning_imported_implementations DROP CONSTRAINT planning_imported_implementations_provider_check,
    ADD CONSTRAINT planning_imported_implementations_provider_check CHECK (provider IN ('Codex','Claude','OpenCode'));
ALTER TABLE memory_jobs DROP CONSTRAINT memory_jobs_provider_check,
    ADD CONSTRAINT memory_jobs_provider_check CHECK (provider IN ('Codex','Claude','OpenCode'));
ALTER TABLE planning_execution_approvals DROP CONSTRAINT planning_execution_approvals_provider_check,
    ADD CONSTRAINT planning_execution_approvals_provider_check CHECK (provider IN ('Codex','Claude','OpenCode'));
ALTER TABLE sessions ADD COLUMN model_vendor text NOT NULL DEFAULT ''
    CONSTRAINT sessions_model_vendor CHECK (model_vendor ~ '^([a-z0-9][a-z0-9._-]{0,63})?$');

-- +goose Down
-- +goose StatementBegin
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM profiles WHERE provider = 'OpenCode') THEN
        RAISE EXCEPTION 'Remove OpenCode profiles before restoring an older server';
    END IF;
END $$;
-- +goose StatementEnd
ALTER TABLE sessions DROP COLUMN model_vendor;
-- then re-add each of the six constraints with IN ('Codex','Claude')
```

The six CHECKs are the inline column constraints in `00002_sessions.sql:6`, `00005_planning.sql:39`, `00009_provider_accounts.sql:5`, `00028_imported_implementations.sql:12`, `00031_memory_jobs.sql:9` and `00032_planning_execution_approvals.sql:17`, which Postgres names `<table>_provider_check`. `database.SchemaVersion` (`server/internal/database/database.go:19`) becomes 44. Grants need no change.

### Wire and Go changes

- `PUT /v1/camps/{camp}/sessions/{id}` takes `model_vendor` and the Session JSON returns it. The server decodes with `DisallowUnknownFields` (`server/internal/httpapi/api.go:265-266`), so the app and server change together, with no fallback. Codex and Claude send an empty value unless the model-providers work fills it.
- `camp/sessions.go:105` accepts `OpenCode`. In phase 2 it also rejects `allow_requests: true` for OpenCode profiles, because a teammate's request would spend the owner's OpenCode credits (owner decision 12).
- `camp/imported_implementations.go:102` adds `OpenCode` to `oneOf`.
- Speed: requests and planners reject anything other than `standard` for OpenCode, next to the Claude rules in `camp/requests.go:240`, `camp/planning.go:180`, `camp/planning_implementation.go:182` and `camp/planning_approval.go:268`.
- `localcli/permissions.go` gains `opencodeMode`, which the server imports.
- Comparison planning (`camp/planning.go:188`) already requires two different harnesses, so OpenCode can pair with Codex or Claude.
- Phase 4 only: `camp/accounts.go:165`, `runner/runner.go:251`, `runner/state.go:140`, the required-key rule in `camp/execution.go:216-221`, and the transfer validators (`localcli/transfer.go:52`, `transfer_capture.go:64`, `transfer_fence.go:61`, `transfer_install.go:158`). Until then they reject OpenCode.
- Docs: `docs/cloud-accounts.md` and `docs/session-permissions.md` name the third harness when phase 2 ships.

### Cloud (phase 4)

Cloud OpenCode needs the same API-key account kind the Codex provider presets need for cloud (no OAuth exists for OpenCode providers), the pinned `@opencode/cli` binary in `Dockerfile.runner`, a credential snapshot for that key, and a Linux equivalent of the shell jail. Inside one Landlock domain a shell command can read `/proc/$PPID/environ` of the server (`research-opencode.md` section 4), which exposes the per-launch password and any key in the environment, and `processguard` covers filesystem access, signals and abstract sockets only (`server/internal/processguard/guard_linux.go:58`). Phase 4 starts with that design.

## Helper changes

| File:line | Change |
| --- | --- |
| `server/internal/config/local.go:48-52` | append `$XDG_DATA_HOME/opencode` in production |
| `server/internal/localcli/import.go:161` | `tableColumns` accepts `session_v2` and `session_message` |
| `import.go:181-195` | `detectProvider` returns `OpenCode` for a readable `opencode.db` |
| `import.go:202-250` | `sources()` adds `<home>/.local/share/opencode`; the label treats that path as if it sat directly in the home |
| `local.go:266-320` | `AddSource` accepts an OpenCode data folder; its error becomes `Choose a Codex home with sessions, a Claude folder with projects or an OpenCode data folder` |
| `import.go:482-495` | `Scan` dispatches to `opencodeSessions` |
| `local.go:40-65` | `Session.Vendor` |
| `transcript.go:24-29`, `:45`, `:187` | `validSession`, an OpenCode branch in `recordsContent`, fingerprint files |
| `children.go:70-73`, `child_history.go:54-122` | OpenCode child catalog and pages |
| `activity.go:95-96` | OpenCode live state and model cache |
| `models.go:50-60`, `:104`, `:119` | `modelsFor`, `capabilitiesFor` and `runtimeCommand` accept OpenCode |
| `process.go:20-54` | OpenCode environment branch |
| `conversation.go:185` | accept `OpenCode`; reject `inference` for it |
| `conversation.go:270-288` | start the private server instead of `connectWithLimit` |
| `conversation.go:294-305` | `publish` accepts `forked` for OpenCode chat |
| `conversation.go:306-309` | dispatch to `opencodeTurn` |
| `conversation_ownership.go:16-24` | OpenCode ownership checks |
| `permissions.go:23-60`, `:158` | `opencodeMode`; fixed catalog |
| `execution_context.go:74-109` | OpenCode fingerprint inputs |
| `approval.go:105-192` | OpenCode request branch and HTTP adapter |
| new `opencode_binary.go` | resolver and version check |
| new `opencode_store.go` | discovery, transcripts, children |
| new `opencode_server.go` | spawn, ready line, HTTP client, SSE reader with 1 MiB frames |
| new `opencode_turn.go` | turn loop, event mapping, steering, stop |
| new `opencode_service.go` | `service.json`, status, restart watch, journal, `opencode-recover`, `opencode-models` |
| new `opencode_jail.go` | wrapper script and seatbelt profile (phase 3) |

## App changes

| File:line | Change |
| --- | --- |
| `Sources/ProviderMark.swift:8-9,26` | OpenCode wash, ink and glyph: a Camp-drawn mark (rounded square with a block cursor), ink `0x3C4A5C`, wash `0xE9EDF2`, unless the owner supplies one (owner decision 17) |
| `Sources/CapybaraCamp.swift:5-30` | `CampSession.vendor: String?`, Optional because sessions are persisted in several files |
| `CapybaraCamp.swift:159` | Bridge allowlist adds `opencode-models` and `opencode-recover` |
| `CapybaraCamp.swift:418` | `sessionCount` seeds `OpenCode` |
| `CapybaraCamp.swift:1498-1499`, `:1526` | sidebar row `OpenCode`; `sourceButton` draws the mark for it |
| `CapybaraCamp.swift:1508` | profile dot colour for OpenCode |
| `CapybaraCamp.swift:502`, `:667`, `:1670` | recent filter adds `OpenCode` |
| `CapybaraCamp.swift:814-820` | `observeHistory` watches `opencode.db` and `opencode.db-wal` |
| `CapybaraCamp.swift:845` | activity error fallback also marks OpenCode sources |
| `CapybaraCamp.swift:1580` | empty board: `Add a local Codex, Claude or OpenCode folder to get started` |
| `CapybaraCamp.swift:1816` | footer for OpenCode: `Uses your OpenCode providers · Chat-only local preview` |
| `Sources/LocalConversation.swift:146-151` | handle `forked`: persist the fork ID and select its card |
| `Sources/LocalPlanning.swift:11-13` | `accepts` allows OpenCode |
| `Sources/PlanningWorkspace.swift:15,18,38,63,69,243,312` | provider lists include OpenCode; comparison banner `Add profiles from two different apps to compare plans` |
| `Sources/ImplementationView.swift:18` | executor choices include OpenCode (phase 3) |
| `Sources/PermissionSettings.swift:4-19,132` | `opencodeMode` field, `valid(for:)`, summary, a picker in `PermissionFields` |
| `Sources/CampExecutionView.swift:22`, `:127` | Run on stays Codex and Claude; OpenCode default `opencodeMode: "ask"` |
| `Sources/ExecutionDefaults.swift:11` | local profile defaults accept OpenCode (phase 3); cloud accounts do not |
| `Sources/LocalImplementation.swift:40`, `HistorySourceSnapshot.swift:18`, `ImportedImplementationHistory.swift:19`, `LocalPlanImport.swift:95` | allowlists add OpenCode |
| `Sources/CampLocalContinuation.swift:38`, `CampLocalDestination.swift:56` | stay Codex and Claude until phase 4 |
| `Sources/CampSharing.swift:83,123` | allow OpenCode after migration 00044; requests switch hidden |
| `Sources/CampOnboarding.swift:196,202,213-214` | copy names OpenCode; add `Set up OpenCode` linking to opencode.ai/docs. `LocalProfileList` (`:279-292`) and `applyProfileDiscovery` (`Sources/ProfileDiscovery.swift:7-16`) need no change; the root shows as `OpenCode · opencode` |

`PermissionSettings` uses synthesized `Codable`, so a new non-Optional field makes older `session-permissions.json` files fail to decode. This is pre-launch: the files are not migrated, and an unreadable file leaves sessions in Chat preview only, which is the safe state.

## Test plan

No test calls a real provider or network service. Fakes listen on loopback only.

Go, in `server/internal/localcli`:

- A fake OpenCode server as a new `TestMain` mode `opencode-serve` (`process_test.go:21-92`), linked as `bin/opencode` and as `Library/Application Support/ai.opencode.desktop/cli/2.1.4-arm64/opencode-cli` under the fixture home by `providerFixture` (`process_test.go:94-115`). It checks Basic auth, prints the ready line, serves `info`, session create, get, patch, fork and delete, `environment`, `model`, `prompt`, `interrupt`, permission reply, form reply and an SSE `event` stream, exits on stdin EOF, and records every request to a capture file. Flows come from `CAMP_LOCAL_TEST_FLOW`: `complete`, `permission`, `question`, `interrupt`, `failure`, `retry`, `overflow` (the stream drops and the turn rebuilds from `message`), `restart` (the fake `service.json` PID changes mid-turn), `v1` (`--version` prints `1.17.9`) and `foreign-claim`.
- A schema fixture `testdata/opencode-2.1.4.sql`, produced by `sqlite3 .schema` on a fresh 2.1.4 database in a throwaway home, with synthetic rows: 2.x and migrated 1.x tool names, both edit input names, both subagent metadata shapes, inline file attachments, every message type above and one unknown type.
- Discovery: default and `XDG_DATA_HOME` roots, unreadable roots skipped, 1.x-only databases reported, planning sessions hidden, `ses_` IDs and labels.
- Transcripts: the mapping table, attachment rewriting and limits, stable IDs across in-place updates, missing optional columns, a writer goroutine appending in WAL mode while the reader pages.
- Turns: request order (lock before create, `environment` before `prompt`, event stream before `prompt`), rule sets per mode, `always` never sent, journal written before `PATCH` and removed after restore, interrupt before stdin close, `uncertain` after `started`, the password absent from argv, events, errors and capture output.
- Resolver: Desktop copy matching the service version, newest 2.x, refusal of 1.x with the found path.

Contract script `tools/test-opencode-contract.sh`, opt-in like `tools/test-native-api.sh`: runs the resolved real 2.x binary with `HOME` and every `XDG_*` path in a temporary folder and a fake OpenAI-compatible provider on loopback (the research harness `fake_openai.py` is the starting point). It checks the ready line, 401 without auth, a client-chosen session ID, the event sequence of one turn with a shell approval, `once` and `reject`, interrupt and claim release, fork, `environment` replacement, the columns Camp reads, the `mcp.servers` config shape, the `webfetch` resource format, the form schema, and, for phase 3, the jail checks in [Shell jail](#shell-jail). It runs before Camp raises the tested version.

Swift: a `camp-test-provider` scenario (`server/cmd/camp-test-provider/main.go`) that returns OpenCode sources and sessions with `vendor`. `CampStateTests` covers counts, filters, the recent filter and footer copy; a `ProviderMark` check confirms OpenCode no longer falls back to the Codex glyph; `LocalConversationTests` covers `forked`; `PermissionSettingsTests` covers `valid(for: "OpenCode")`; `LocalPlanningTests` covers OpenCode planners and the comparison rule; `CampExecutionTests` confirms Run on stays hidden.

Server: `database_test.go` for schema 44 and the down-migration guard, httpapi native fixtures that publish an OpenCode profile and session with `model_vendor`, and a test that OpenCode sessions cannot allow requests.

## Rollout

| Phase | Scope | Done when |
| --- | --- | --- |
| P1 read-only | resolver, discovery, transcripts, attachments, children, Desktop status, OpenCode mark, sidebar and filters; sending from OpenCode cards is disabled with `Reply in OpenCode for now` | Go tests and the Swift suites above pass; a signed development build lists this Mac's 54 top-level sessions with matching titles and models and shows a Desktop turn as running |
| P2 chat and planning | private server, chat forks, planning steps, model cache, journal and `opencode-recover`, migration 00044 and view-only sharing | contract script passes on the installed 2.x; a live chat turn and a planning step on a test project, with the user's consent to use a connected provider |
| P3 implementation | `opencodeMode`, rule sets, fingerprint, approval relay, shell jail, plan implementation executor | every jail check passes; a live implementation turn reaches an edit approval and a declined edit leaves the file unchanged; owner decision 1 confirmed |
| P4 cloud | API-key cloud accounts, runner image, Linux jail | designed separately |

## Risks

1. Version churn. 38 releases of `@opencode/cli` between 2026-09-11 and 2026-10-23, about six a week, and Desktop replaces its CLI in place. The HTTP API calls itself experimental. Camp keeps a version floor, startup checks and the contract script, and fails with a specific message.
2. Storage churn. Storage changed from JSON files to SQLite in 1.2.0 (2026-02-14) and to the event-sourced 2.x schema in 2.0.0 (2026-09-11). This database has 50 migrations. Camp checks columns, reads only, and skips what it does not know.
3. Two major versions. `opencode-ai` (1.x) had 2,180,172 npm downloads in the week to 2026-10-22 against 321,091 for `@opencode/cli`, and Homebrew core still ships 1.x. Many users will see `Camp needs OpenCode 2`.
4. Shared database without a lock. Covered by [Desktop service](#desktop-service); the remaining gap is a Desktop restart that resumes a turn before Camp notices, reported as `uncertain`.
5. An unsandboxed server. The read, edit and write tools and any loaded plugin run with the user's rights. Rules and config isolation are the only controls there.
6. Volatile events. Reconnects rebuild from `message`.
7. Large catalogs. The picker cap hides models the user may want until search exists.

## Project health

| Measure | Value | Source |
| --- | --- | --- |
| Repository | `anomalyco/opencode` (moved from `sst/opencode`), created 2025-04-30 | `gh api repos/anomalyco/opencode` |
| Licence | MIT | same |
| Stars, forks | 221,435 and 29,607 | same, 2026-10-25 |
| Open issues | 3,816 | same |
| Contributors | 1,069 | contributors API, last page |
| Activity | last push 2026-10-25 18:51 UTC; 351 commits since 2026-10-18 | commits API |
| 2.x releases | 38 npm versions of `@opencode/cli`, 2.0.0 on 2026-09-11 to 2.1.4 on 2026-10-23; tags `v2.0.0` to `v2.1.4` | `npm view @opencode/cli time`, tags API |
| 1.x releases | 35 GitHub releases since 2026-07-27; latest `v1.19.4` on 2026-10-22 | releases API |
| Downloads | 321,091 (`@opencode/cli`) and 2,180,172 (`opencode-ai`) in the week to 2026-10-22 | npm downloads API |

The release pace, about six 2.x releases a week, is what Camp has to plan for.

## Owner decisions

1. Security model for implementation (critic finding 2). Recommended: chat and planning only in phase 2, then implementation with the Camp shell jail once the pilot passes. Alternatives: implementation behind a warning that the model can approve its own requests, or never.
2. Who runs default-root turns (critic O3). Recommended: always a private `serve --stdio` with the refusal checks, interrupt before close and the restart watch. Alternative: drive turns through the Desktop service when it runs, with one owner and live Desktop updates but without config isolation or a jail.
3. Chat-only on an existing session (critic O4). Recommended: a Camp chat fork. Alternatives: temporarily change the user's session rules with a journal, or `POST /api/session/{id}/generate`, which runs no tools and changes nothing but keeps no record of the reply.
4. Planning steps. Recommended: a temporary session in the user's database, deleted after the step. Alternative: `OPENCODE_DB=:memory:`, which writes nothing but cannot reach OpenCode's stored keys.
5. Implementation on a session the user created in OpenCode. Recommended: apply Camp's rules for the turn and restore the user's rules after. Alternative: leave Camp's rules on the session.
6. The user's OpenCode config files. Recommended: ignore global and project config in phases 1 to 3. Alternative: load them in implementation, fingerprinted, as Codex does with its installed config; that also loads the user's plugins into the server.
7. Shell network access in implementation. Recommended: off in phase 3.
8. Version policy. Recommended: floor 2.1.4 and run newer 2.x releases when startup checks pass. Alternative: refuse anything above the last tested minor until the contract script has run.
9. Binary for the default root. Recommended: the Desktop CLI that matches the running service's version, so Camp never migrates the database ahead of Desktop.
10. Desktop status. Recommended: read the Desktop service password from `service.json` to get running and waiting states. Alternative: claims from the database only, which cannot tell running from orphaned and cannot show waiting.
11. OpenCode 1.x. Recommended: show `Camp needs OpenCode 2`; no 1.x table reader.
12. Teammate requests on shared OpenCode sessions. Recommended: refuse, as provider profiles do in model-providers.md.
13. Camp-managed OpenCode profiles with keys in Camp's Keychain. Recommended: defer; users connect providers in OpenCode.
14. Where the vendor lives on the server (critic O5, C13). Recommended: `sessions.model_vendor`. Alternative: a profile-level value with `mixed` for OpenCode.
15. Comparison planning with OpenCode. Recommended: allow OpenCode as either planner, with two different harnesses still required.
16. Moving OpenCode sessions between Macs or to the cloud. Recommended: out of scope until phase 4, since export and import are experimental.
17. The OpenCode mark. Recommended: a Camp-drawn neutral mark. Alternative: OpenCode's own logo, after checking its trademark terms.

## Evidence

Read-only commands behind the verified facts:

```sh
readlink -f /opt/homebrew/bin/opencode; /opt/homebrew/bin/opencode --version
B="$HOME/Library/Application Support/ai.opencode.desktop/cli/2.1.4-arm64/opencode-cli"
"$B" --version; "$B" --help; "$B" serve --help; "$B" run --help; "$B" session --help; "$B" service --help
python3 -I -c '...print(sorted(json.load(open(p)).keys()))...'      # service.json key names, pid, version, url
curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:49374/api/info   # 401 without credentials
sqlite3 "file:$HOME/.local/share/opencode/opencode.db?mode=ro" '.tables' '.schema session_v2' '.schema session_message'
sqlite3 "file:...?mode=ro" "select type, count(*) from session_message group by 1"   # counts and JSON key names only
gh api repos/anomalyco/opencode; gh api 'repos/anomalyco/opencode/tags?per_page=100'
npm view @opencode/cli dist-tags time; npm view opencode-ai dist-tags.latest
curl -s https://api.npmjs.org/downloads/point/last-week/@opencode/cli
```

Source citations refer to `anomalyco/opencode` at `v2.1.4`. The research harness scripts (`drive_serve.py`, `drive_interrupt.py`, `drive_acp.py`, `drive_env.py`, `fake_openai.py`) and the critic's probes (`oc_pipe.py`, `readenv.py`) are in the session scratchpad listed in `build/providers-research/research-opencode.md`.
