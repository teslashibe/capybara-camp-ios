# Codex activity observation

V1 development builds observe Codex profiles without starting or resuming their sessions. The published v0.0.1 does not include this observer.

One supervised Go helper watches the selected profiles. When a profile has a private local daemon socket, the helper reads loaded-thread metadata and subscribes to status events. Active turns appear in In progress; approval and user-input waits appear in Needs you. The observer never answers provider requests.

Codex Desktop can run a separate private stdio server. For those sessions, Camp checks which Codex process holds the exact rollout inode open for writing, then reads the turn lifecycle markers incrementally. A transcript's age, a process ID, or an unfinished saved turn alone cannot establish live activity. Discovery runs every two seconds; known files are checked every 100 milliseconds, and only changed snapshots cross into the app. Large existing rollouts show status unavailable until the initial scan catches up. Camp never saves that as Needs you or sends a finished alert for it.

The private desktop rollout does not persist approval or user-input requests. Camp can show that turn's running/idle lifecycle, but cannot distinguish its approval wait or answer it remotely through this path. Camp-owned conversations retain their own approval transport. Exact external waiting-state support requires a provider-supported connection to that desktop runtime and remains part of issue #9.

Session identity includes the profile. Saved child edges group subagents under their parent; a child's running state comes from its own live observation. Codex ends an orchestrator's turn while the agents it spawned keep working, and those agents have no card of their own. The observer rolls their live state into the parent: an idle parent with a running agent stays in In progress, and an agent's approval wait shows the parent in Needs you. An agent without a live observation never changes its parent. Loaded or open external sessions remain owned by their original client, including when idle. Camp refuses to resume them until they are closed there.

## Session settings

A running turn shows the model and effort from its `turn_context` and the tier
from the settings event Codex wrote before the turn started. When there is none
before it, Camp uses the event written right after the turn's `turn_context`. A
settings change written later in the turn is for the next turn. Between turns,
a session shows the next turn's settings: model and effort from the `threads`
columns and the tier from the newest settings event. Daemon-only sessions read
that tier from the rollout and keep it until the file changes. The
[Go helper notes](go-local-helper.md#session-settings) describe the scan.

## Limits

Frames, snapshots and incremental read buffers have size limits. After a disconnect or any other failed observation, each card keeps its last confirmed state for 90 seconds. Past that, the card shows status unavailable in Needs you until a check succeeds. Camp does not save that column to the board or send a finished alert for it; when status returns, a turn that was running and has since ended finishes once. Profile removal invalidates callbacks from the previous helper. Probe subprocesses are reaped on cancellation. The helper does not retain transcript text or read login credentials.

## Validation

The current native observer runs through `camp-local codex-activity-watch`.
Go tests in `server/internal/localcli/codex_observer_test.go` cover partial and
oversized socket frames, read-only RPCs, private socket permissions, approval-ID
collisions, inode ownership, partial rollout records, repeated shutdown and
bounded unfinished-record buffers. Conversation ownership also uses Go, with
the same private socket and verified writer checks. The former Python reference
was removed after its regression cases had Go replacements.

A ten-second comparison on October 21 found the same 12 live Codex session IDs
and states in both implementations: eleven idle and one running, with no decode
or observer errors. Both observer processes exited cleanly on cancellation.
No model turn was started for this check.

Go tests cover the socket protocol, bounded frames, fragmented messages, read-only calls, turn transitions, partial writes, changed inodes, ownership checks, subprocess cleanup and an end-to-end helper stream. They also cover the agent rollup on both the socket and rollout paths. `Tests/CodexActivityTests.swift` covers board transitions, independent Claude polling, removed profiles, helper replacement and unexpected EOF using the Go test provider. `Tests/LiveStatusTests.swift` covers failed and slow checks, outages that outlast the grace period and pending prompts.

Real-provider observation and native computer-use evidence are recorded separately from synthetic protocol tests. A short runtime check does not satisfy the V1 performance soak, two-Mac validation or release review gates.

On October 21, the full suite passed 96 Python tests and 12 native suites. Computer use on one Mac verified two active Codex chats in In progress after a 33,058-session import, the matching running state in open chat, and concurrent Claude activity. The disposable app then exited normally and its observer stopped. No provider prompt was submitted during that walkthrough.

A 12-second real observer sample reached the active desktop turn after 2.6 seconds of initial history indexing. Memory settled around 45 MiB; shutdown took 18 ms. These measurements are a startup/cleanup smoke test, not a latency benchmark or leak proof. Exact private-desktop approval waits and the remaining native terminal/completion/reconnect acceptance cases are still open in [issue #9](https://github.com/teslashibe/capybara-camp/issues/9).
