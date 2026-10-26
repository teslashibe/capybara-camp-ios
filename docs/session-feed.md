# Live session feed

Local Codex and Claude sessions reach the board through one long-running helper, `camp-local session-feed`. It sends a snapshot of every local card when it starts, then answers each request from the app with a diff of only the cards that changed. The app owns every watch and the helper only reads. Nothing in this path polls, so an idle library costs next to no CPU.

The design and its measurements are in `build/failover-research/realtime.md`, including the verification section that corrected the first draft.

## What the app watches

`Sources/SessionFeed.swift` builds its watch list from the profiles the helper reports, so development fixture roots work like real ones.

| Change | Signal | What happens |
| --- | --- | --- |
| Claude transcript created, appended or deleted (`<root>/projects/<project>/<id>.jsonl`) | FSEvents | The helper re-reads that file |
| Claude project folder added, moved or removed | FSEvents folder event | The helper lists that folder and decides by `stat` |
| Claude desktop title (`~/Library/Application Support/Claude/claude-code-sessions/*/*/local_*.json`) | FSEvents | The helper re-reads that file |
| Codex thread committed, renamed, archived or deleted | kqueue on `state_5.sqlite` and `state_5.sqlite-wal` | The helper compares every row with its last read |
| Codex rollout moved or deleted under `sessions` or `archived_sessions` | FSEvents | The same compare, without the `data_version` shortcut |
| A `.codex*` or `.claude*` folder appears, disappears or gains a session store | kqueue on each home folder | The helper runs profile discovery |
| Claude live registry (`<root>/sessions/<pid>.json`) | FSEvents | The app asks for Claude's live status, debounced 250 ms and at most once a second |
| A subagent transcript under a card whose subagent list is open and not running | FSEvents | The app reloads that list |
| FSEvents reports dropped events | `MustScanSubDirs`, `UserDropped` or `KernelDropped` | That profile is re-read in full |
| A watched folder itself is created or removed | `RootChanged` | That profile is re-read and discovery runs |
| The Mac wakes | `NSWorkspace.didWakeNotification` | Every profile is re-read once |

FSEvents cannot see writes to a file the writer keeps open, and Codex keeps its WAL and rollouts open, so each Codex profile gets a kqueue watch on its database and WAL. Those watches re-arm when SQLite deletes or replaces either file. A third kqueue watch on the Codex root only re-arms them: the Codex app rewrites its global state file there every few seconds, so a root event sends nothing unless the database or WAL inode changed. The Codex root is left out of the FSEvents stream because it holds worktrees, builds and temp folders.

Home folders change often for other reasons, mostly Claude Code rewriting `~/.claude.json`. The app lists the home and runs discovery only when the set of `.codex*` and `.claude*` folders, or whether each one holds a session store, has changed. A folder that is not a profile yet stays watched until it becomes one.

## Requests

The app keeps the changed paths and profiles in sets and sends one request at a time. The first change after a quiet spell goes at once. While a request is in flight, new changes wait for its answer, and requests go out at most four times a second. A request names at most 4,096 paths and stays under about 900 KiB, below the helper's 1 MiB line limit; past either, the affected profiles are re-read instead. When the snapshot arrives, and whenever discovery finds a new profile, the app re-reads those profiles once, because they were read before their watches existed. When the profile set changes, the FSEvents stream restarts and every profile is re-read once, because events the old stream had not delivered are lost.

## Helper contract

Input is one JSON object per line, at most 1 MiB:

```json
{"type":"changed","seq":12,"paths":["/Users/u/.claude/projects/p/abc.jsonl"],"codex":["Codex:/Users/u/.codex"],"rescan":[],"discover":false}
```

`paths` outside every known profile are ignored. `codex` names profiles whose database fired, `rescan` names profiles to re-read in full, and `discover` re-runs profile discovery. Each request is answered with exactly one diff, even an empty one, so the app knows its request finished.

Output is one JSON object per line. Upserts and removals are split across frames of about 1 MiB, with `"more": true` on every frame but the last:

```json
{"type":"snapshot","seq":0,"upserts":[...],"removed":[],"status":{"sources":[...],"errors":[],"failedRoots":[],"homes":["/Users/u"]},"more":false}
{"type":"diff","seq":12,"upserts":[...],"removed":["Claude:/Users/u/.claude:abc"],"more":false}
```

Upserts use the `Session` shape of `scan`. `status` is sent complete whenever any part of it changes. A profile that fails to read keeps its cards and is listed in `failedRoots`, the same rule a full import uses.

`Scan` and the feed share one reader in `server/internal/localcli/import.go` and `session_feed.go`, so a diff never disagrees with the next scan:

- A Codex profile keeps one read-only connection. `PRAGMA data_version` skips the work when no other connection committed. After a commit the helper compares every row's `(id, updated_at_ms, archived)` with its last read and fetches only the rows that differ, so a row committed late or stamped with an old time still arrives. It also fetches every thread updated in the last hour, because Codex could change a recent thread's title or settings without moving its timestamp. It stats the database on every check and reopens it when the inode changes, and it closes each result set before answering. Titles are cut to 1,024 characters in SQLite for both readers.
- A Claude profile keeps a map from file to session. When two transcripts carry the same session id, the newer file wins, an equal time goes to the file `Scan` reads first, and deleting the winner falls back to the other file. A changed `sessions-index.json` does not re-title a card, matching `Scan`'s cache.
- Desktop titles keep, per session, the record with the latest `lastActivityAt`; an equal time goes to the file read last. That record's model, effort and Ultracode settings apply as well ([session settings](go-local-helper.md#session-settings)).
- Codex tiers are read for a profile's 1,000 newest threads when it loads, and again for a changed row at least as new as the oldest of them. A changed rollout also fetches its thread's row again, because Codex can write a new tier to the rollout without touching the row. Both readers continue from the last whole line they read ([session settings](go-local-helper.md#session-settings)).
- A card is sent only when its encoded value changed.
- `import-cache.json` is written at most every 30 seconds and on exit.
- After the snapshot the helper returns its buffers to the system before idling.

The standalone `scan` action remains for the case where the feed cannot start.

## Store

The snapshot goes through `applyImport`. Diffs collect in a batch and are merged, sorted and indexed off the main thread, then assigned to `sessions` once. New, removed, renamed and archived cards apply at once after a quiet spell and then at most every 250 ms; a card whose time alone moved waits for the next one-second slot. Removal keeps the open chat, running conversations, cards Camp is moving to another account, plans, cloud cards and cards of failed profiles. The helper sends a removal only once, so the store remembers a removal it skipped and applies it again when the selection, the running conversations or the failed profiles change. Cards with live activity keep the title, model and settings activity reported.

Side effects follow what changed: sharing syncs only when a shared session changed, planning sources and notifications are checked only on additions or removals, and the open chat reloads when its own card changed. The saved session index is written at most every 30 seconds and on quit.

A helper that exits restarts after 0.5 seconds, doubling to 10 seconds, and its new snapshot replaces the store's state. The wait goes back to 0.5 seconds only after a helper stayed up for a minute, so one that crashes soon after each snapshot keeps backing off. The app checks the snapshot's cards on its reader task, off the main thread. If the feed fails before its first snapshot, the store runs one plain `scan` so the board still fills.

## Sidebar

| State | Title | Detail |
| --- | --- | --- |
| Live | Local on this Mac | Live updates from Codex and Claude |
| First snapshot or manual refresh | Syncing local sessions | Reading your Codex and Claude folders |
| After wake | Syncing local sessions | Catching up after sleep |
| Helper restarting | Live updates paused | Reconnecting to your session folders |
| Read error | Local sync needs attention | The error, with Retry |

The details name only the providers this Mac has profiles for ("Live updates from Codex"), or "your session folders" when it has none.

Retry sends a full re-read with discovery, or restarts a helper that is waiting to reconnect.

## What still polls

Claude's live status comes from `claude agents --json`, which has no event, so the app still calls `activity` every 5 seconds. Changes in the live registry ask for one sooner, at most once a second. The same loop restarts a stopped Codex activity observer. `codex-activity-watch` keeps its 100 ms ticker and its 2-second `ps` and `lsof` sweep; moving those onto feed signals is separate work.

## Measurements

On a synthetic fixture with 30,000 Codex threads (8 KB titles) and 120 Claude transcripts, built with the development helper:

| Path | CPU |
| --- | --- |
| `scan` before this change, every 30 seconds | 0.79 to 0.84 s per run, about 1.6 s a minute |
| `scan` now (shared reader, cut titles) | 0.48 to 0.53 s per run |
| Feed snapshot at launch | about 0.64 s once |
| Feed idle for 60 seconds | under 25 ms, within run-to-run noise |
| Codex check with no commit | 0.05 ms |
| Codex check after a one-row commit | 10.8 ms CPU, 9.3 ms round trip |

On the 33,000-session Mac in the research report, the removed scan cost about 1.9 s of helper CPU per run plus about 140 ms to decode 20 MB of JSON in the app, twice a minute.

In the app, `Tests/BoardPerformanceTests.swift` (built with `-O`) merges one diff into 30,000 cards in about 8 ms off the main thread. The assignment and board regroup that follow take about 76 ms on the main thread while a search is active, which is why cards whose time alone moved wait for the one-second slot. The board filters read the store's published values once per update, not once per card, and build a card's lookup key only when an implementation log or a continuation mirror could match it. On the 33,000 real cards in the feed review this cut the main-thread work per update from 59 to 62 ms to about 13 ms, or from 163 to 175 ms to about 104 ms with a search.

In the native end-to-end test with the real helper, a written Claude transcript reached the store in 5 to 20 ms and a Codex commit on a held-open connection in 36 to 40 ms.

## Tests

`server/internal/localcli/session_feed_test.go` checks that the snapshot equals `Scan`, that late and old-timestamp Codex rows arrive once, that archive flips and deletions are found without a timestamp change, that an unchanged `data_version` runs no queries, that a recent row whose title or model changes without a new timestamp is fetched again, that a replaced database is reopened, Claude duplicate ids, desktop titles, folder moves, rescans, discovery, the frame protocol and its limits, and a randomized replay compared with a fresh `Scan` after every batch.

`Tests/SessionFeedTests.swift` covers the path classifier, request coalescing with an injected event source and the `session-feed-echo` fixture helper, the path count and byte limits, drop and root-change rescans, restart, the store's apply cadence and retention rules, a skipped removal applied once its card is no longer kept, the index throttle, real FSEvents and kqueue watches, the home folder filter, and an end-to-end run of the development helper (`build/camp-local-dev`) against a private fixture home set by `CAMP_DEV_PROFILE_ROOT`.
