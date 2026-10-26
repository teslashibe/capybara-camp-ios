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

Manage sources has an Accounts tab with one ordered list per provider (Codex,
Claude). Each row is a local profile with its signed-in account (email and
plan), its current usage and when it resets. The switch at the top reads
"Keep going on another account when one hits its limit". Rows can be dragged
to set the order, and a profile can be left out of auto-continue.

Only subscription profiles of the same provider take part: Codex ChatGPT
profiles with each other, Claude profiles with each other. Model provider
profiles (API keys) never take part, because their models differ.

## Detecting a limit

The helper turns provider signals into one event and the app decides what to do:

```json
{"type":"limit","provider":"Codex","kind":"session|weekly|model|credits|quota","resetsAt":1792908000,"message":"…","source":"error|result|rateLimits"}
```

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
- Camp removes `CLAUDE_CODE_RETRY_WATCHDOG` from provider launches, because it
  makes Claude wait out the limit instead of failing.

Never match the phrase in agent output or saved history. A limit inside a
subagent is a hint, not a trigger.

## Knowing which accounts are free

Before each turn Camp knows, per profile: the account id, whether it is signed
in, and the last usage it saw.

- Codex: `account/read {"refreshToken":false}` and `account/rateLimits/read`
  through that profile's app-server, with no model request. Live turns also
  send `account/rateLimits/updated`.
- Claude: `claude --safe-mode auth status --json` and the non-secret
  `oauthAccount` fields for identity; the `get_usage` control request on an
  idle stream-json process for usage; live turns send `rate_limit_event`.

A profile counts as blocked while a limit it reported has a reset time in the
future. Profiles on the same account as the limited one are skipped.

## Moving a session

New helper action `session-move` with `{moveID, attemptID, from, to}`:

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
either CLI, so the copy is required.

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
happened: "Weekly limit on .codex until Oct 28, 5:53 PM. Continued on
.codex-pipeline". The card does not move to Needs you. Queued prompts follow the
session.

New turns also skip blocked profiles up front: if the session's profile is
blocked when a prompt is sent, Camp moves first and then sends.

If no other account is free, the card goes to Needs you with "Every Codex account
is at its limit. The first one resets at 5:53 PM", and the queue waits until a
reset time passes.

## Encrypted history

Codex sends earlier reasoning and compaction items with `encrypted_content`, and
Claude sends thinking signatures. If the new account refuses them, Camp rewrites
the moved copy without the encrypted reasoning items, keeps every message and
tool record, and retries once. Compaction items are kept. This path needs a live
check with two real accounts.

## Not covered yet

- Cloud runners keep their own account rules.
- Live checks with two real accounts at their limits: the order of Claude's
  `rejected` usage frame, filled usage reads, and cross-account encrypted state.
