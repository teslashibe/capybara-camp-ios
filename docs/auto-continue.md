# Auto-continue

When a local account hits a session or weekly usage limit, Camp moves the
session to another signed-in account of the same provider and keeps going. The
card stays where it is, the history stays whole, and the work continues
without anyone touching it. This is on by default and can be turned off.

This document is the design contract for the helper (`server/internal/localcli`)
and the app (`Sources/`). Research, lab scripts and captured frames are in
`build/failover-research/` on the development Mac (`limit-detection.md`,
`session-move.md`).

## Setting

Manage sources has a Usage limits tab with one ordered list per provider
(Codex, Claude). Each row is a local profile with its signed-in account (email and
plan), its current usage and when it resets. The switch at the top reads
"Keep going on another account when one hits its limit". Rows can be dragged
to set the order, and a profile can be left out of auto-continue.

The rows also have Move up and Move down buttons for the keyboard, and a line
marks where a dragged row will land. A profile on the same account as one
higher in the list says so ("Same account as .codex · Shares its limits"), a
blocked profile shows until when, a left-out profile says "Left out of
auto-continue", and a signed-out or API-key profile shows its switch off and
can't be switched on. While the switch at the top is off the tab says
"Auto-continue is off · Sessions stop at a limit as before", and a provider with
a single profile suggests adding another. Each meter is one VoiceOver element
with its reset time. Meters show the newer of the last account check
and the last live meter from one of Camp's turns. Check again reads every
profile now. The order, the profiles left out, the limits Camp saw and the
sessions waiting for a reset are kept in `<support>/auto-continue.json`.

Only subscription profiles of the same provider take part: Codex ChatGPT
profiles with each other, Claude profiles with each other. Model provider
profiles (API keys) never take part, because their models differ.

## Detecting a limit

The helper turns provider signals into one `limit` event and the app decides
what to do. The exact contract is under [Limit event](#limit-event).

Codex 0.163:

- Trigger on `codexErrorInfo == "usageLimitExceeded"` from the `error`
  notification (`willRetry: false`) or from `turn/completed` with
  `status: "failed"`.
- The reset time comes from the latest `account/rateLimits/updated` window at
  100% or more. Classify windows by `windowDurationMins` (300 is the session
  window, 10080 is weekly), never by primary or secondary. Fall back to the
  message text only when no snapshot arrived; it is local time without a zone
  and may start with `Error running remote compact task: `.
- A plain 429 (`responseTooManyFailedAttempts`) and `rateLimitExceeded` are
  throttles, not limits.

Claude Code 2.1.306:

- Trigger on a top-level frame with `is_api_error_message` and
  `api_error == "usage_limit_reached"`, or on a `result` with `is_error` and the
  same `api_error`. The reset time is `api_error_params.rate_limit_info.resetsAt`.
- Text fallback only when `is_error`, `api_error_status == 429`, the model is
  `<synthetic>` and the text starts with one of Claude's limit prefixes.
- `rejected` with `isUsingOverage: true` means work continues on credits.
- Camp removes every `CLAUDE_CODE_RETRY_WATCHDOG*` variable from provider
  launches, because the watchdog makes Claude wait out the limit instead of
  failing.

Never match the phrase in agent output or saved history. A limit inside a
subagent is a hint, not a trigger.

Every Camp turn sends Camp's attempt id with the prompt (`attemptID` on the
conversation request), so after a move the helper can tell whether the prompt
reached the transcript.

## Knowing which accounts are free

Before each turn Camp knows, per profile: the account id, whether it is signed
in, and the last usage it saw.

- Codex: `account/read {"refreshToken":false}` and `account/rateLimits/read`
  through that profile's app-server, with no model request. Live turns also
  send `account/rateLimits/updated`.
- Claude: `claude --safe-mode auth status --json` and the non-secret
  `oauthAccount` fields for identity; the `get_usage` control request on an
  idle stream-json process for usage; live turns send `rate_limit_event`.
  Without a live answer, the last limit the profile's own transcripts
  recorded counts until its reset.

The helper action `profile-usage` reads all of this in one call, with no model
request.

A profile counts as blocked while a limit it reported has a reset time in the
future. Profiles on the same account as the limited one are skipped.

The app reads `profile-usage` once a provider has two or more local profiles,
when the Usage limits tab opens or Check again is pressed, and before a move when
the last read is more than ten minutes old. Live `usage` meters and `limit`
events from Camp's own turns update the same record. For each profile the
newest of these decides: a check or meter the helper marked `blocked`, or a
limit, blocks it until its reset time, and a limit wins a tie. Whether a check
or meter blocks is the helper's call, because it knows when Codex credits or
Claude's paid overage cover the work; the windows only name the limit and its
reset. A model's own window doesn't block the account, and a model's own limit
blocks only turns on that model (the model Camp chose, else the session's)
until its reset. A Claude read with `usageSource: "none"` doesn't clear a limit
Camp saw. Profiles with the same `accountKey` share their blocks, and a profile
Camp hasn't read yet is tried.

## Moving a session

The helper action `session-move` with `{moveID, attemptID, from, to}`:

1. Take Camp's session lock on both sides and check that neither CLI owns the
   session (`assertAvailable`).
2. For Codex, hold the writer lock in the source home
   (`thread-writer-locks/.coordination.lock`, then `<thread>.lock`).
3. Copy the file set to the same relative paths in the destination:
   - Codex: the rollout, its revert chain (`…-T_<rolloutId>.jsonl` linked by
     `history_base`) and child rollouts, `.zst` included. The destination
     rebuilds its own `threads` rows and spawn edges.
   - Claude: `projects/<slug>/<id>.jsonl` and the `<id>/` folder (subagents,
     workflows, tool results, custom title).
   Copy a file only when the destination is missing or is a byte prefix of the
   source. Use APFS `clonefile`, with a temp file and rename as the fallback.
4. Fence the source copy (`capybara-move-v1:<moveID>` on its lock) so Camp never
   runs the stale copy.
5. Return the file receipt and whether the attempt marker was recorded and had
   output.

The same thread or session id is kept. Resuming by path does not work for
either CLI, so the copy is required. Nothing is written to either CLI's
database: the destination Codex rebuilds its `threads` rows and spawn edges
when it starts or resumes. The one exception is the encrypted history retry
below. Codex thread names live in `session_index.jsonl` and do not travel.

## Continuing the work

| Attempt marker in the moved transcript | Output after it | Camp sends on the new account |
| --- | --- | --- |
| absent | | the original prompt again, same attempt id |
| present | none | "Answer my last message" |
| present | some | "Continue where you stopped" |

The marker is `turn/start.clientUserMessageId` for Codex and the stream-json user
`uuid` for Claude.

The card keeps its place on the board. Camp re-keys its own records from the old
session key to the new one (board position, model and effort choices, context
drafts, permissions, queued prompts, notifications), records the move in
`<support>/session-moves.json`, and shows one line in the chat where the move
happened: "Continued on .codex-pipeline · Weekly limit on .codex until Oct 28,
5:53 PM". The card does not move to Needs you. Queued prompts follow the
session. A turn sent while the queue was paused runs alone on the new account:
the prompts queued behind it keep waiting for Resume queue.

New turns also skip blocked profiles up front: if the session's profile is
blocked and another account is free when a prompt is sent, Camp moves first and
then sends. If the account check Camp runs before that move finds the
session's own profile free after all, the prompt goes out there. With no other
account free Camp sends anyway and lets the provider decide, since credits or
paid overage may still cover the turn.

If no other account is free after a limit, the card goes to Needs you and reads
"Every account at its limit · Resumes 5:53 PM", the chat's queue says "Every
Codex account is at its limit · Resumes at 5:53 PM", and the queue waits until
a reset time passes.

### How the app runs it

Camp's own chat turns take part: a prompt sent from the chat or its queue in a
local session whose own profile takes part (signed in with a subscription, or
not read yet, and not left out). An API-key profile's sessions never move, and
neither does a `quota` limit, which only a Codex API key reports. Plans and
their implementations,
model provider profiles, sessions shared with a Camp and teammates' requests
keep the old behaviour, and so does every session while the switch is off. A
profile left out in the Usage limits tab is never chosen, and its own sessions stop
at a limit as before.

The next profile is the first one in the list of the same provider that is not
left out, is signed in with a subscription (or hasn't been read yet), is not on
the limited account and is not blocked. A profile running another Camp turn is
passed over for a free one, and so is a profile a parked continuation waits
for or where a queued prompt is still resolving its attached context. When
every candidate is busy, Camp moves to the first and parks the continuation in
the session's queue until that profile is free.

When a turn ends with a `limit` event:

1. The prompt becomes the session's first queued prompt in the `moving` state,
   and the card stays in In progress as "Continuing on another account". When
   the queue was paused, the prompt is marked to run alone.
2. Camp saves a planned move in `<support>/session-moves.json` with a new
   `moveID` and the turn's `attemptID`.
3. If the session has permissions, Camp reads the execution context for the new
   profile and folder. The grant keeps its revision, so queued prompts still
   match it.
4. `session-move` copies and fences the session.
5. Camp saves the continuation's queue id and attempt id with the move (phase
   `committing`) before it changes the queue, then commits the move. Until the
   feed lists the copy, Camp shows a card for
   the new key. The board column, model and effort choices, unsent context,
   composer draft, permissions, queued prompts, a reset wait, the project and
   notifications move to the new key, and the old copy leaves the board. An
   open chat follows the session without reloading. Every step does nothing
   when it already ran.
6. The queued prompt becomes the prompt from the table above, and the queue runs
   on the new profile. A prompt marked to run alone pauses the queue once it
   starts. A continuation whose profile another turn took meanwhile parks
   until that profile is free, and its queue stays on.

The divider sits just above the message Camp sent on the new account, found by
its attempt id (`continuationID` in the move record). Claude uses that id as
the message id. Codex keeps it as the message's `clientId`, which the
`transcript` action returns as `clientID` once Codex has built the thread's
history database. While the continuation waits in the queue, the divider is at
the end of the chat. A prompt Camp wrote ("Answer my last message", "Continue
where you stopped") is labelled Camp in the chat and "Sent by Camp to
continue" in the queue.

Each move adds a quiet info notice, "Continued on .codex-pipeline", with the
limit as its detail ("Weekly limit on .codex until Oct 28, 5:53 PM"). It
arrives already read, with no toast or desktop notice. A successful move never
sends the card to Needs you.

When the session's own profile is already blocked at send time, the prompt
waits as `moving` while Camp moves the session, and then goes out unchanged
with its attempt id.

When every account is blocked, the card goes to Needs you with an attention
notice, "Every Codex account is at its limit" with "Resumes at 5:53 PM" as its
detail, and the queue pauses with the prompt first. The texts drop the reset
part when no reset time is known. A prompt the provider accepted waits as
"Answer my last message" or "Continue where you stopped". When the first reset
passes, Camp resumes the queue on its own, and it checks again after Check
again and at launch. The prompt then runs on the profile that reset, or Camp
moves first when a different profile is free. If every account is still
blocked when a reset passes, the session waits for the next reset instead.

A move that fails stops the turn as it would without auto-continue: Needs you,
the queue paused, and the prompt marked for review (or still waiting when it
was never sent). The reason stays on that queued prompt, "Couldn't continue on
.codex-pipeline · " and the helper's message, and is the attention notice's
detail.

After a quit or crash, the next launch runs a planned move again with its
`moveID` and commits a moved or committing one. A move found there is never
given up, because its first run may already have fenced the old copy, which
then refuses to run:

- If the new profile's permissions can't be approved, the move commits without
  them, and the notice asks to set them again.
- If the helper run fails again, the move stays planned, its queued prompt
  shows the reason and an attention notice says "Couldn't finish continuing on
  .codex-pipeline". It runs again at the next launch, or as soon as the old copy
  refuses a send because a move fenced it. A turn the old copy runs ends the
  move instead.

After a recovered commit the queue stays paused, the card goes to Needs you
with the notice "Finished an interrupted move to .codex-pipeline", and the
moved prompt waits first in the queue, ready for Resume queue.

## Encrypted history

Codex sends earlier reasoning and compaction items with `encrypted_content`, and
Claude sends thinking signatures. If the new account refuses them, Camp calls
`session-move` again with the same `moveID` and `"stripEncrypted": true`. The
helper rewrites the moved copy from the fenced source without Codex `reasoning`
items and Claude `thinking` and `redacted_thinking` blocks, keeps every
message, tool record and compaction item, and drops whatever the refused resume
appended. Camp then retries once.

The app treats a failed first turn on the new account as a refusal when its
message mentions encrypted content (`encrypted_content`,
`invalid_encrypted_content`) or a thinking signature. The retry sends the same
prompt with the same attempt id.

A Claude record left empty is dropped and its children are linked to its
parent. A compressed Codex rollout is rewritten as plain JSONL. Work that
continued on the new account after an earlier strip is never replaced.

Codex projects a rollout into `thread_history_1.sqlite` from a saved byte
offset, and the stripped rollout is shorter than the one it last read. While
it still holds Codex's writer locks, the helper deletes the stripped threads'
rows from the destination's `thread_items`, `thread_turns`,
`thread_realtime_items` and `thread_history_projection_state` (tables an older
Codex lacks are skipped), and Codex projects them again from the rollout on
the next resume. The chat reads that projection, so without the reset it would
miss the reply to the retry.

The mechanics are checked against codex 0.163 with a fake endpoint that refuses
replayed reasoning: the retry continues from the shorter rollout with the
earlier messages and no reasoning item. Whether a real second account refuses
the first account's blobs at all still needs a live check.

## Helper contracts

This is the helper's side of the contract, as the JSON the app sends and
reads. Ids are canonical lowercase UUIDs. Times are epoch seconds.
`Bridge.process` allows both `profile-usage` and `session-move`.

### Attempt id

The `conversation` request takes `"attemptID": "<uuid>"`. The helper sends it as
Codex `turn/start.clientUserMessageId`, which Codex stores as
`payload.item.client_id` of the user message's `item_completed` event, and as
the Claude stream-json user `uuid`, which becomes the record `uuid`. Without it
the helper makes up an id the app never sees. A malformed id fails with
"Invalid attempt identity" before anything starts. Use a new id for every send,
except when resending the original prompt after a move whose marker was absent.
The app sends one on every turn, chat, planning and new sessions included, and
uses it as the prompt's message id in the chat.

### Limit event

A conversation emits at most one `limit` event per turn, before the `error`
event that still ends the turn:

```json
{"type":"limit","provider":"Codex","kind":"session","resetsAt":1792983187,"message":"You’ve hit your usage limit. … try again at 7:53 PM.","source":"error"}
```

- `kind`: `session`, `weekly`, `model` (a model's own bucket), `credits`
  (workspace credits, spend caps, Claude usage credits), `quota` (a Codex API key
  out of quota), `plan` (the plan or seat does not include this use) or
  `unknown`. Only `session`, `weekly` and `model` come with a reset.
- `resetsAt`: from the structured fields first (Codex windows at 100%, Claude
  `rate_limit_info.resetsAt`), then from the message text; `null` when neither
  gives one. Text without a date is today, or tomorrow once that time passed.
  Without a snapshot, a Codex reset more than six hours away counts as weekly.
- `message`: the provider's own text, at most 1 KiB.
- `source`: `error` for the Codex `error` notification and Claude's synthetic
  error frame, `result` for a failed Codex `turn/completed` and Claude's
  `result`.

Claude's synthetic limit text never becomes a `text` reply.

### Usage event

Rate-limit meters arrive as `usage` events with `windows`. Token counts keep
their own `usage` events with `inputTokens` and `outputTokens` and no `windows`.

```json
{"type":"usage","provider":"Codex","windows":[{"kind":"session","usedPercent":85,"windowMinutes":300,"resetsAt":1792983187},{"kind":"weekly","usedPercent":40,"windowMinutes":10080,"resetsAt":1793235187}],"blocked":false,"warning":false}
```

- Codex sends one after every model response, from
  `account/rateLimits/updated` snapshots merged over the turn. Null windows
  (model provider profiles) send nothing. Claude sends one per
  `rate_limit_event`.
- Window `kind`: `session` (up to 1440 minutes), `weekly`, `model` with a
  `name`, or `unknown`. `usedPercent` runs from 0 and can pass 100; Claude's
  fractions are converted. `windowMinutes` and `resetsAt` are left out when
  unknown.
- `blocked`: for Codex, a session or weekly window at 100% or a
  `rateLimitReachedType`, unless the snapshot's `credits` are unlimited or
  have a balance (a `workspace_…` reached type still blocks); for Claude,
  `status: "rejected"` without `isUsingOverage`, on a window that is not one
  model's own. `warning`: Claude's `allowed_warning`; always false for Codex.

Cloud runners and the shared streams of local work drop `limit` events and
meter `usage` events: auto-continue is local, and cloud runners keep their own
account rules.

### profile-usage

Request:

```json
{"profiles":[{"provider":"Codex","root":"/Users/me/.codex"},{"provider":"Claude","root":"/Users/me/.claude"}]}
```

One to 32 profiles, each a profile Camp discovered. Up to four probes run at
once, and the action answers within 45 seconds.

Response, in request order:

```json
{"profiles":[{"provider":"Codex","root":"/Users/me/.codex","sourceID":"Codex:/Users/me/.codex","signedIn":true,"auth":"chatgpt","accountKey":"codex:6c1e…","email":"me@example.com","plan":"pro","usageAllowed":true,"blocked":false,"resetsAt":null,"windows":[{"kind":"weekly","usedPercent":26,"windowMinutes":10080,"resetsAt":1793524241}],"usageSource":"live","checkedAt":1792975988}]}
```

- `auth`: `chatgpt`, `apiKey`, `provider` (a model provider profile, never
  probed) or `none` for Codex; `claude.ai`, `apiKey` (any other login) or `none`
  for Claude.
- `accountKey`: equal keys mean the same account, so skip those profiles.
  Codex `codex:<accountId>` (or `codex-email:<email>` when the usage read
  failed); Claude `claude:<organizationUuid>:<accountUuid>` (or
  `claude-email:<orgId>:<email>`). `null` when signed out or not a subscription.
- `email` and `plan`: the provider's values, or `null`.
- `usageAllowed`: Codex `ordinaryUsageAllowed`; `false` blocks the profile even
  below 100%, unless credits cover the work. `null` for Claude and when unknown.
- `blocked` and `resetsAt`: blocked when a session or weekly window is at 100%
  with a future reset, `usageAllowed` is false, or a Claude transcript recorded a
  limit that has not reset. `resetsAt` is the latest of those resets, or `null`.
  A Codex account whose `credits` are unlimited or have a balance is not
  blocked by its windows or by `usageAllowed`. Claude's paid extra usage is not
  considered here; a live turn decides.
- `windows`: as in the usage event. Claude `get_usage` reports percentages and
  `model_scoped` buckets by display name.
- `usageSource`: `live`, `transcript` or `none`.
- `checkedAt`: when the probe finished; 0 when the profile was not probed.
- `error`, only when a probe failed: "Camp doesn't know this profile", "Codex
  couldn't start to check this account", "Codex couldn't read this account",
  "Codex couldn't read this account's usage" (identity is still filled), "Claude
  couldn't read this account" or "The usage check timed out".

What runs, per profile:

- Codex: the profile's own `codex app-server --stdio` with `initialize`,
  `account/read {"refreshToken":false}` and
  `account/rateLimits/read {"excludeResetCreditDetails":true}`.
- Claude: `claude --safe-mode auth status --json`; `oauthAccount` from
  `~/.claude.json` for the default profile or `<root>/.claude.json` for the
  others (only `accountUuid`, `organizationUuid` and `emailAddress` are read);
  then `get_usage` with `skip_behaviors` on `claude -p --input-format stream-json
  --output-format stream-json --verbose --tools "" --strict-mcp-config
  --safe-mode --no-session-persistence --setting-sources ""
  --disable-slash-commands` in a private temporary folder. No user message is
  written. When usage is unavailable, the helper uses the newest
  `usage_limit_reached` record with a future reset in the 20 most recent
  transcripts. Claude's records name no account, so a transcript a move
  brought in still holds the old account's limit: the helper records when
  each Claude copy arrived (`<support>/moved-copies`) and skips limit records
  written before then.

No probe reads or returns a token.

### session-move

Request:

```json
{"moveID":"6f0c5e1a-…","attemptID":"2c9e6f1a-…","from":{"provider":"Codex","root":"/Users/me/.codex","sessionID":"01a175b4-…"},"to":{"root":"/Users/me/.codex-pipeline"},"stripEncrypted":false}
```

- `moveID`: required. Re-running with the same id is idempotent.
- `attemptID`: optional. Without it both attempt flags are false.
- `from` and `to`: two different profiles Camp discovered, of the same provider,
  neither a model provider profile.
- `stripEncrypted`: the encrypted history retry; it needs a move with the same
  `moveID` first.
- Unknown fields are refused.

Response:

```json
{"moveID":"6f0c5e1a-…","provider":"Codex","sessionID":"01a175b4-…",
 "from":{"id":"Codex:/Users/me/.codex:01a175b4-…","sourceID":"Codex:/Users/me/.codex","root":"/Users/me/.codex"},
 "to":{"id":"Codex:/Users/me/.codex-pipeline:01a175b4-…","sourceID":"Codex:/Users/me/.codex-pipeline","root":"/Users/me/.codex-pipeline","path":"/Users/me/.codex-pipeline/sessions/2026/10/25/rollout-2026-10-25T17-55-25-01a175b4-….jsonl"},
 "files":[{"path":"sessions/2026/10/25/rollout-2026-10-25T17-55-25-01a175b4-….jsonl","bytes":40682,"mode":"cloned"}],
 "children":["01a175b4-c331-…"],"attemptRecorded":true,"attemptHadOutput":false,"strippedItems":0}
```

- `to.id` is the Camp session id to re-key to; `to.path` is the transcript the
  destination CLI resumes.
- `files[].path` is relative to both roots. `mode` is `cloned` (APFS clone),
  `copied` (temporary file and rename), `unchanged` or `stripped`.
- `children`: the Codex descendant threads copied with it; empty for Claude.
- `attemptRecorded`: Codex has an `item_completed` event whose `client_id` is
  the attempt id; Claude has a `user` record with that `uuid`.
  `attemptHadOutput`: after it there is an assistant message or a tool record.
  Reasoning, compaction and Claude's synthetic error records are not output.
- `strippedItems`: how many reasoning items or thinking blocks the strip
  removed.

The file set and rules:

- Codex: every `rollout-<time>-<thread>.jsonl` and
  `rollout-<time>-<thread>_<rolloutId>.jsonl`, `.zst` included, under
  `sessions/` and `archived_sessions/`, for the thread and every descendant in
  the source's `thread_spawn_edges`. Codex's writer locks
  (`thread-writer-locks/.coordination.lock`, then `<thread>.lock`) are held in
  both homes for all of them while copying, and removed afterwards.
- Claude: `projects/<slug>/<id>.jsonl` and everything in `projects/<slug>/<id>/`.
- A transcript is written only when the destination is missing or holds a byte
  prefix of the source. When the source is a prefix of the destination, the
  destination already continued; that counts as `unchanged` only on a re-run of
  the same move. A compressed rollout is compared by its content, and when the
  destination has the plain twin, that is what gets extended. Other files (a
  custom title, subagent descriptors) take the source's version.
- Every file is checked before any is written, so a conflict changes nothing.
  The source must end with a complete line and stay unchanged during the copy.
- On a re-run of the same move the source already carries its fence, because
  the first run fenced it only after the copy. The helper then skips the
  source's ownership check and doesn't wait for Codex's writer lock there, so
  a CLI that opened the old copy doesn't stop Camp's recovery; the copy still
  checks that the source ends with a whole line and doesn't change.
- After the copy, the source's session lock holds `capybara-move-v1:<moveID>`.
  A conversation or cloud transfer of that copy fails with "This session moved
  to another account. Continue it there", and the transfer recovery list skips
  it. Moving the session back clears the marker on the destination and fences
  the other side.

Errors the app may show:

- "This session is already running or held for transfer in Capybara Camp"
- "This session moved to another account. Continue it there"
- "This local session is held for a cloud transfer and cannot start locally
  until the transfer is reconciled"
- "This session is open in Codex. Close it there before sending from Camp" and
  "This session is open in Claude Code. Close it there before sending from Camp"
- "This session or one of its subagents is open in Codex. Close it there before
  moving it"
- "The other account already has a different copy of this session. Camp kept
  both and moved nothing"
- "The session is still being written. Try again when its turn ends"
- "The session changed while it was being moved. Try again"
- "Camp couldn't find this session's history in its profile"
- "Camp couldn't reset Codex's history of the moved session. Try again"
- "Camp couldn't record the moved session"
- "Both profiles must be Camp profiles of the same provider. Model provider
  profiles don't take part"
- "Choose another profile to continue on"
- "Move the session before retrying it without encrypted history"
- "Invalid session move request"

## Not covered yet

- Cloud runners keep their own account rules.
- The first turn of a New session, plans and their implementations, and shared
  sessions stop at a limit as before.
- A moved Codex thread shows its divider after a reload only once Codex has
  built the thread's history database; reading the rollout alone gives no
  `clientID`.
- Live checks with two real accounts at their limits: the order of Claude's
  `rejected` usage frame, filled usage reads, and cross-account encrypted state.
- A Codex thread's display name and Claude's `file-history/<id>/` rewind
  checkpoints stay in the source profile.
