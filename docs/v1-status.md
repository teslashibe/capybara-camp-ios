# V1 delivery status

October 22, 2026 · [Release epic](https://github.com/teslashibe/capybara-camp/issues/1)

October 26: v1.5.0 ships the work below as an ad-hoc signed universal build,
before the remaining gates ([release notes](../releases/v1.5.0.md)). A notarized
V1 release still needs every open gate in this document. Implementation,
deployment and acceptance remain separate milestones.

Owner scope change, October 22: memory and Cortex consolidation are deferred
until Cortex is ready. They are not V1 acceptance gates. Shared Markdown skills
remain in scope. The historical goal text is superseded by this explicit change.

| Area | Implemented locally | Still required for V1 |
| --- | --- | --- |
| Local sessions | Automatic multi-profile import, board/chat, model/effort/speed controls, sub-agents, streaming, dictation, steering and queues | Finish live provider/recovery and performance validation after the Go migration; complete the final design comparison below |
| Planning and projects | Single-model plan, provider comparison, saved versions, live shared planning streams, per-Camp execution defaults, shared-draft per-planner destination selection, pinned execution assignments, same-ticket local implementation, project assignment across repositories, native private history-import review and resumable source publication, imported-implementation reader | Native streaming/import visual acceptance, shared implementation and owner-routed approval completion; cross-device validation |
| Shared Camps | Go/PostgreSQL auth, membership, sessions, events, requests, native cache/outbox and owner-Mac worker | Real independent users on two Macs, remaining permission/recovery cases, production deployment |
| Onboarding | Automatic profile discovery before full import, optional Camp sign-in, owner-only cloud account setup, GitHub connections, projects, execution defaults, notifications, skip/resume | Final onboarding validation after remaining services land |
| Go migration | All native runtime actions use bundled Go; Python source, native fixtures and build/test/CI requirements removed | Final live-provider and release acceptance gates below |
| Cloud execution | Owner-only accounts/installations, native account forms, scoped grants, sign-in recovery, credential encryption, Kubernetes provisioning, explicit Local/Cloud assignments and new-plan defaults, native Run on controls, reviewed Local-to-Cloud file capture and private transcript copy, multi-ticket per-account scheduling, native steering/queue/stop controls, durable approval/control delivery, a shared request queue, provider subprocess consumption, event streaming and credential revision fencing, mandatory Linux child-process isolation | Native plan-import acceptance, remaining signed-in recovery states, target-runtime isolation validation, remaining attachment and missing-commit transfer cases, complete reported runtime settings and usage states, live sandbox/network/login/control validation and disconnected-Mac execution |
| Git | Project repository links, local CLI project execution, owner-bound GitHub App authorization, native repository browsing, encrypted tokens, signed revocation, exact-commit and scoped read-token adapters, workspace records, exclusive claims and isolated runner checkouts with restart/cancellation recovery | Execution grants, Git actor attribution in execution, branch/push/PR recovery and live two-user GitHub validation |
| Shared skills | Existing provider profiles and shared-state contracts | Unified Markdown editing, immutable revisions, rollout and live permission tests |
| Hosting and release | Public Kubernetes/K3s base, optional runner overlay, pinned provider image, local development builds and resumable notarization/packaging tooling | Hetzner provisioning with the owner, backup restore, two clean reviews, soak tests, actual Developer ID/notarization acceptance, universal V1 release and recorded website demo |

Next: shared Markdown skills and Git publication, followed by the remaining
integrated attachment and live-provider acceptance checks. Local attachment import, verified publication, cloud storage,
the native byte reader, chat preview/save controls, resumable transfer downloads
and local byte installation are implemented. Restored and cloud context readers
can supply attachment content. The development handoff now requires confirmation
of the pinned attachment review, including unavailable references, and checks
retained body availability. Saved-history publication preserves attachment contents
and startup cleanup reclaims recognized temporary folders from stopped processes.
Unreferenced cloud uploads have a renewable seven-day retention window; cleanup
preserves every body referenced by retained history. Full live acceptance remains open. See [the attachment contract](attachments.md). Native
Local-to-Cloud ancestor selection, cloud-source commit capture and Mac restoration
are implemented; live-provider transfer acceptance remains open. The native
return review/adoption screen and duplicate-card
suppression are implemented; the latest acceptance evidence is recorded below.
Continue executor-setup acceptance and the
native design audit as those surfaces are implemented. Validate the full workflow locally before the owner provisions
the Hetzner box with us. Cloud sign-in and
the two-Mac acceptance run follow that deployment. Hardware has not been bought
or provisioned for this goal. The owner reconfirmed that provisioning happens
together after local end-to-end acceptance. Use independent test users, device
credentials and isolated native client state against the local API for
collaboration, permissions, replay and ownership tests. Those checks supplement
the final two-Mac/cloud acceptance; they do not replace it.

A rebuilt native card audit corrected converted implementation cards hiding
their provider icon and visible effort/speed. They now use the same compact
component as other session cards. Computer use verified High effort/Ultra Fast
on the running fixture, High effort/Fast on a cancelled fixture, unchanged card
dimensions and navigation into the running chat and back. The native suites pass
(`build/export-card-native-tests.log`), and the optimized arm64 development build
passes strict deep signature verification. Capture:
`build/ui-audit/implementation-card-effort-oct22.png`. The full design comparison
and pointer-edge checks remain open because browser control is disabled and
coordinate input reports no available window.

Schema 35 now supports an owner-Mac destination receipt through the existing
handoff protocol. Explicit context-continuation approval and a fresh source stop
proof precede the atomic owner/profile/conversation change. The original ticket
and parent/subagent history remain intact. Concurrent confirmations change the
execution epoch once; revoked devices and destination conversation collisions,
including another Camp, refuse the move. Implementation permissions stay attached
to the approved local epoch. Downgrade refuses to discard retained local receipts.

Focused PostgreSQL race and migration tests pass
(`build/local-handoff-final-focused.log`). Both synthetic provider runners pass
real API/Git tests for lost replies, source-stop verification and selected-Mac
claiming (`build/local-handoff-runner.log`). These fixtures install real files
but only attest a history revision. Native checkout/history/attachment installation,
review integration and live continuation remain unfinished. This does not complete
the Cloud-to-Local acceptance gate.

The complete Go race suite passes (`build/local-handoff-full-suite.log`), including
the extended runner test for files changed after owner confirmation. Focused
Camp/migration race tests pass after adding the cross-Camp conversation index
(`build/local-handoff-index-focused.log`), and the next local implementation request
retains its approved sandbox/approval settings (`build/local-handoff-permissions.log`).
Vet, Linux command builds and the staged secret scan pass. No native UI or live
provider acceptance is implied by these backend checks.

The native reverse-transfer history downloader now saves complete, pinned parent
and child pages in a separate owner/Camp-scoped cache journal. It retains message
IDs, ordering, child provenance and recorded model settings. Interrupted reads
resume from saved pages; cache erasure fences late writes. Archive assembly
verifies hashes, cursors, child completeness and current source authority. It
refuses changed permissions and explicit size-limit violations without truncation.

Native download/export/child-cache/transfer regression tests pass
(`build/transfer-history-native-tests.log`). The real local API/PostgreSQL journey
also passes for Codex and Claude, with 260 parent and 250 child messages each,
a second device login, teammate denial for private history and changed permissions
(`build/transfer-history-real-api.log`). The fixture's provider/Git accounts are
synthetic and no model turn runs. The downloaded archive still needs destination
installation, attachment handling, review UI integration and live continuation;
these tests do not complete the full transfer gate.

The final native run also verifies the pinned child catalog before archive
assembly, rejecting a corrupted journal that omits a child. Downloader, real API,
export, child-cache and transfer suites pass together
(`build/transfer-history-final-native.log`). Go fixture compilation/vet, shell
checks and the staged secret scan pass. Fixture cleanup removes its temporary
database, credentials and downloaded histories.

The Go destination installer now preserves the exact parent/child archive beside
reviewed files in an existing isolated checkout. Its private intent and receipt
bind the export, source revision, selected discovered profile, new continuation
UUID and all content hashes. Retries reverify files and reject changed bindings,
missing completed history, corrupt archives, symlinks and hardlinks. Interrupted
writes clean up only the installer's own temporary files. Provider profiles are
read for discovery and remain unchanged; installation publishes no session and
starts no model.

The native export coordinator composes authorized file reads, pinned history,
review verification and the bundled installer. It rechecks source access and
cancellation before returning the receipt. Go staging/installation race tests
pass (`build/transfer-install-final-go.log`). The freshly compiled native bridge,
export/installation, history and transfer suites pass
(`build/transfer-install-native-current.log`). The bundled helper installs both
provider fixtures, preserves exact parent/child archives, recovers the same
receipt after process restart and rejects newer local edits. The native
coordinator refuses a changed reviewed digest and permission revocation during
installation. Vet, the Linux helper build and staged secret scanning pass.
These tests use synthetic providers and do not launch a live model.
Checkout creation, attachments,
review UI and committed-handoff continuation remain open; this component does
not complete the Cloud-to-Local journey.

The bundled Go checkout preparer now creates a private local workspace at an
exact Git commit and branch, using the cloud runner's extracted transport,
credential-helper and tree-validation code. Unpublished scratch work can recover
after failure; publication uses a synchronized, exclusive atomic rename. Replays
verify the existing checkout and refuse newer edits, changed Git configuration
or unexpected destination files. A read credential is temporary and bound to
one GitHub HTTPS repository; it is excluded from receipts and checkout config.

Go race tests for local helpers, the cloud runner, shared Git code and the bundled
credential entrypoint pass (`build/local-checkout-regression.log`). The combined
checkout/history-installer and credential tests pass
(`build/local-checkout-integration.log`); final checkout tests also cover exclusive
publication (`build/local-checkout-final.log`). The tests use real loopback Git
HTTP transport and synthetic credentials. No live GitHub authorization or model
turn is implied. Owner/device-scoped native Git grant issuance, UI invocation,
missing remote commits, attachments and committed-handoff continuation remain
open. This does not complete reverse transfer or cloud acceptance.

Schema 36 now issues owner/device-bound Git checkout credentials for a reviewed
capture. Issuance rechecks source, project, provider and Git authority around the
external GitHub call; concurrent/replayed requests reuse the same saved grant.
Uncertain minting closes that export/device pair without automatic retry.
Cancellation and periodic authority checks retire stored tokens and queue
revocation. The native export coordinator validates the grant and review, invokes
the bundled checkout helper without caching credentials, and rechecks access
before returning its receipt. Native screen composition and actual local
continuation are still outstanding; this does not complete reverse transfer.
The focused PostgreSQL race/migration/HTTP tests pass
(`build/export-grants-final.log`), including concurrent issuance, lost replies,
teammate/device isolation, changed source authority during provider work,
revocation and abandoned issuance. The full server race suite and vet pass
(`build/export-grants-server-suite.log`). Native export, pinned history, transfer
and bundled-helper regression suites pass (`build/export-checkout-native.log`).
The coordinator tests reject mismatched grant fields, unreviewed input, changed
permissions, cancellation and cache erasure, and verify that the grant is absent
from the export journal. Linux API/migration builds and staged secret scanning
pass. These tests use synthetic Git/provider credentials; they do not establish
live GitHub authorization, native screen acceptance or provider continuation.


The native destination coordinator now saves progress across checkout and
history/file installation. It pins the reviewed export, source, selected device
and profile, and retains the checkout receipt before starting installation.
Retries after installation do not reset the checkout. Revision checks prevent
stale results from changing the destination or undoing a cancellation. Cache
erasure invalidates pending operations. A confirmed cancellation can reset its
review cache without deleting restored files. The coordinator still needs the native
selection/review screen and committed local continuation connected to it.
The freshly rebuilt native coordinator/history/transfer/bridge suites pass
(`build/local-destination-verified.log`). Codex and Claude fixtures cover lost
checkout/install replies, restart between phases, target/device isolation,
source permission changes, cancellation during installation, cache erasure and
reset after acknowledged cancellation. The test receipt serializer now sorts
keys before hashing; Go's real installer already produces stable receipt bytes.
These are synthetic coordinator tests alongside the real bundled installer
regressions, not a live provider transfer or native visual acceptance.


The native return-handoff coordinator now composes the installed destination
with resumable upload, source hold and explicit owner confirmation. It saves
stable operation keys and approved permissions, checks returned destination
bindings, and verifies the committed ticket/profile/device/execution epoch.
It reconciles a lost commit response before reading old export bytes, and keeps
cancellation distinct from a move the source already committed. The native
screen and runnable continuation mapping are still required.

The four native export/handoff/transfer/worker suites pass
(`build/return-handoff-final.log`). The new integration suite also passes for
Codex and Claude against the real Go API and disposable PostgreSQL, with a
separate destination device login, 260 parent and 250 child messages per ticket,
lost create/hold/commit responses, exact permission retention and rejection of
confirmation by another device or teammate (`build/return-handoff-real-api.log`).
It uses the production manifest reviewer, but synthetic checkout/install
receipts and runner stop acknowledgements. It does not prove live continuation,
real GitHub access, source-process isolation or native visual acceptance.

The local conversation transport now accepts a pinned installed-history
reference. The bundled Go helper validates the receipt, archive, provider
profile and checkout, then serves parent/child history through the existing
read-only context tool. Pages preserve original IDs, sparse ordinals and Unicode
text within bounded message/text limits. Cancellation, erasure, replacement and
unsafe file changes refuse further reads. The helper never changes permissions
or creates a provider conversation merely because history was attached.

The focused race suite passes for Codex/Claude archives with 260 parent and
250 child messages, long Unicode text and original-message links
(`build/restored-history-go-final.log`). The full local helper race suite also
passes, along with vet and a Linux helper build. The rebuilt native conversation,
worker, bundled-helper and implementation suites pass
(`build/restored-history-native-final.log`). The native test caught and corrected
chat-mode rejection of an explicitly requested new CLI conversation ID; ordinary
resume calls still reject unsolicited identity changes. Staged secret scanning
passes. These tests do not complete
the runnable continuation or native transfer screen. The remaining stream
integration must append new messages without colliding with imported history.

Completed return handoffs now have a durable native continuation binding. A fresh
server assignment read precedes atomic adoption and cleanup of the matching
temporary transfer cache. The binding preserves the Camp ticket and installed
archive separately from the physical CLI conversation ID. Launch reservation
checks the persisted running request, device/epoch, permissions and lease, and
survives stale worker writes. Unknown first submissions cannot create replacement
conversations automatically. The native transport can save the provider ID before
forwarding its event and rejects missing/conflicting IDs. Worker launch/stream
and native review integration remain open; no live provider continuation is
claimed.

The final real API/PostgreSQL journeys and all six native suites pass
(`build/continuation-binding-verified.log`). Both provider fixtures retain 260
parent and 250 child messages, adopt the committed destination, admit a first
request and select the saved provider ID for the next one. Native tests cover
stale adoption/writes, duplicate launches, invalid permissions, expired leases,
changed owner/epoch, unknown first submissions after restart, conflicting CLI IDs
and cache erasure. An initially invalid test assumption about inherited permission
settings was corrected to use an unsupported value. The Go helper race suite,
fixture vet, shell checks and staged secret scan pass. The API and native provider
fixtures are synthetic; this is not live-model, UI or full transfer acceptance.

Schema 37 now connects admitted local continuation requests to the existing
ordered stream and control log. The assigned owner device and lease authorize
events; a committed handoff binds the provider conversation ID. Completion appends
messages after imported history without changing the ticket identity, and repeat
events/finish responses cannot duplicate them. Ordinary transcript writes and
duplicate publication of the bound provider conversation are refused. Stream
headers identify local turns for native controls, settings and saved/live message
deduplication. The worker launch/adoption and transfer review UI remain open.

The full server race suite and vet pass (`build/continuation-stream-server.log`).
Focused continuation/migration and lease regressions after the final fixes pass
(`build/continuation-stream-lease-regression.log`). They cover identity replay,
source-device denial, expired leases, changed execution/permissions, preserved
history, steering and conservative downgrade. Review caught and fixed expired
local continuations retaining a running card; the reaper now marks them Needs you.

All six native suites and the real API journeys pass
(`build/continuation-stream-verified.log`). Both provider fixtures retain their
imported history and append two new turns, recover lost stream acknowledgements,
deliver owner-only approvals, display them through the native stream reader and
remove live output once saved. Native launch reservation also refuses disagreement
between the server and local provider IDs. Linux server/migration builds, shell
checks and the staged secret scan pass. These are synthetic provider fixtures,
not live-model or native visual acceptance. Worker launch/adoption and transfer
review integration remain the next step.

Cloud source inspection and selected-file capture are now implemented at schema
34. The owner creates a bounded export; only its assigned runner can claim it.
The runner captures its isolated Git checkout, excludes credentials and uploads
encrypted chunks from a saved private payload. Restart and lost claim/result/
chunk/completion responses preserve the same bytes. Source changes invalidate
reads and allow the claimant to discard its upload; expiry, cancellation and
account erasure have explicit cleanup behavior. Exporting does not move session
ownership or launch a provider.

The real local API/PostgreSQL/Git integration tests pass for inspection and
capture, including multi-chunk upload, changed local files after capture and
credential exclusion (`build/workspace-export-integration.log`). The full Go
race suite passes (`build/workspace-export-full-suite.log`). Focused race and
migration tests pass after the final cleanup/body-limit changes
(`build/workspace-export-final-focused.log`); vet and Linux builds pass
(`build/workspace-export-vet.log`). Native reverse-transfer review, destination
checkout preparation, history/attachments and final handoff acceptance remain
open. This is a backend component, not a completed Cloud-to-Local flow.

The native export coordinator now saves owner-scoped create/cancel intents and
downloads verified chunks across restarts. Cached bytes require a fresh source,
project, Git and provider authorization check before use. Cancellation removes
local file bytes, and clearing a Camp fences in-flight writes. The bundled Go
`transfer-review` command validates downloaded manifests and returns the same
file-review summary used for local capture. The selection/review UI, destination
checkout, full history/attachments and local ownership commit remain open; this
component does not move a session or launch a provider.

Native tests pass for lost creates, resumed multi-chunk downloads, reauthentication,
fractional API dates, authority changes, corrupt network/cache bytes, durable
cancellation, stale-view writes and cache erasure during an in-flight request.
Existing transfer tests and the packaged Go bridge also pass
(`build/workspace-export-native-tests.log`). The new coordinator uses a synthetic
HTTP transport; it still needs a native journey through the real API. Go review
and staging race tests pass (`build/workspace-export-review-go.log`), as do vet
and the Linux helper build. Chunk progress reads metadata instead of repeatedly
loading downloaded contents. These checks do not replace the full transfer,
performance-soak or final review gates.

The destination-side Go `transfer-stage` helper now stages reviewed files into
an isolated local checkout using the existing cloud stager. It verifies the
payload/review hashes, scopes its restart journal by transfer and account context,
and preserves conflicting local edits. Go race tests and vet pass; the packaged
native bridge test restores a selected file, reopens the receipt in a new helper
process and refuses a changed file. Existing native transfer coordinator tests
also pass (`build/local-stage-go-tests.log`, `build/local-stage-final-go-tests.log`,
`build/local-stage-native-tests.log`, `build/local-stage-final-bridge.log`).
The Linux helper build also passes. This is a reverse-transfer component,
not a complete Cloud-to-Local flow. Cloud capture is covered above; checkout preparation,
history/attachment installation, the native review and final ownership commit
remain required. No session was moved and no provider was invoked by this test.

The repeatable native/API implementation journey now passes for both Codex and
Claude (`build/native-api-integration.log`, with an earlier focused pass in
`build/native-api-integration-focused.log`). It runs the actual Swift
review coordinator and worker through the real Go API/PostgreSQL with separate
users and device credentials. It checks creator/executor separation, owner-only
provider approvals, isolated conversations, HTTP transcript streaming, reported
effort/speed and same-ticket completion without modifying account-source history.
Lost prepare, approve, dispatch and stream responses replay the same saved IDs;
a lost finish response reconciles the committed completion. Each journey starts
its provider process once. The provider subprocess and local inspection are
synthetic, so this does not close live CLI or two-Mac acceptance.
Run `tools/test-native-api.sh` for a fresh disposable fixture. October 22
computer-use rechecking confirmed native accessibility works; pointer actions
still report no available window and browser control is disabled.

The native shared-plan Implementation step now selects an independent executor,
model, effort, speed and prepared Local/Cloud target. It reuses existing model
and permission controls. The owner reviews the frozen plan and approves on the
assigned Mac after its actual CLI context is inspected; dispatch is a separate
explicit action. Stale reviews can be withdrawn without exposing their content.
A narrow API read exposes the executor's prepared location/permissions to the
creator or executor owner, with project, source and request-access checks.

Shared implementation now has a durable follow-up composer, session mentions,
owner approvals, steering and cancellation through the existing request/control
paths. Failed submissions retain their prompt for explicit recovery. The original
ticket converts to an executor card while retaining planning history; executing
work takes precedence over a queued follow-up and displays reported settings.
An October 22 computer-use walkthrough signed two isolated native clients into
the real local Go API/PostgreSQL fixture with independent users and credentials.
The creator sent a follow-up, the executor owner approved it, and both clients
received the queue update. API readback confirmed one plan, two requests,
different creator/executor identities and the retained provider conversation.
Provider output was synthetic; no live CLI or personal profile was used.

That walkthrough found and fixed a shared implementation entering the local
transcript reader, a stale status in the creator's chat header, and clipped queue
text after approval. The routing and direct connection observation fixes pass
native regressions. The rebuilt native client shows no false banner, follows the
teammate's approval and cancellation immediately, and keeps a two-line queue
prompt readable. The original ticket moves to In progress while both account
source sessions stay Ready. Model controls fit in a compact header row.
Screenshots are recorded in `build/ui-audit/shared-implementation-queue-oct22.png`
and `shared-implementation-approved-oct22.png`.
Pointer actions still report no available window, although accessibility input
and screenshots work. Browser control remains disabled, so the full matching-size
design comparison is still open.

The full Go race suite and vet passed (`build/shared-followup-backend.log`);
focused Camp/HTTP/migration race suites and vet passed after the final settings
and active-request ordering changes (`build/shared-followup-backend-final.log`).
Linux command builds passed. The native module and follow-up, history, approval,
planning, cloud, mentions and state suites passed; final routing, selected-request
revision and permission regressions passed in
`build/implementation-chat-routing-tests.log`. The optimized arm64 development
build and strict deep signature verification passed with Ambient Local Development
(`build/Capybara Camp Implementation Verified.app`). Staged secret scanning found
no leaks. Live provider execution, pointer testing, full design acceptance and
universal/notarized release validation remain open.

Native restart testing reproduced cached planning commands losing their plan
binding when decoding snake-case JSON. Explicit coding keys now preserve plan,
draft, restart and publication session IDs. Prepare/approve/dispatch retain the
same persisted command across response loss. A detached coordinator cannot
restore a late response into a different Camp. Tests also cover another person's
approval, the wrong device, a changed inspection and stale withdrawal.

The full Go race suite and vet pass against PostgreSQL 17
(`build/shared-execution-full-suite.log`), including target authorization and
HTTP coverage; Linux command builds pass. The native module compiles and the
approval, shared implementation/history, planning, planning-stream, execution
and sharing suites pass (`build/shared-execution-native-tests.log`). Additional
wrong-device/inspection checks pass (`build/shared-execution-focused.log`).
These are synthetic transport checks. Full live provider and computer-use
acceptance remain open. Native accessibility access has since recovered for the
local API walkthrough above. The isolated arm64 development build succeeds and passes
strict deep signature verification (`build/Capybara Camp Shared Approval.app`,
`build/shared-approval-build.log`) using Ambient Local Development and the
separate `com.capybaracamp.shared-approval-review` bundle ID. The staged secret
scan found no leaks. This is not the universal/notarized release.
No cloud deployment or release was made.

Shared implementation has durable API approvals at schema 32 and dispatch at
schema 33.
The plan creator selects an independent executor; its owner approves the exact
plan revision, model/settings, source grants and Local/Cloud assignment. Local
approval binds the owning device's CLI context fingerprint. Changed plans,
targets, permissions and source access require review again. Either person can
withdraw stale consent without receiving inaccessible content. Focused race
tests cover replay, concurrent retries, revocation/resharing, unrelated members,
cloud assignment changes, plan restart, HTTP authorization and migration retention
(`build/planning-approval-tests.log`). The full Go race suite and vet pass against
disposable PostgreSQL at schema 32 (`build/planning-approval-full-suite.log`),
and Linux backend command builds pass. Approving consent does not enqueue work;
the separate dispatch action does.

The schema 33 dispatcher atomically consumes consent and saves one implementation
conversation under the original plan/version. Requests retain a write-once
provider identity, preserve the source chat and workspace runtime, and support
follow-ups through owner approval. Workers must explicitly opt in. The cloud
runner and updated native worker support this request type. Local start checks the
approved CLI context fingerprint. Revocation restricts content, uncertain outcomes
prevent automatic reruns, and restart retains earlier execution history after
active work is reconciled. Downgrade refuses to delete retained conversations.

The full PostgreSQL Go race suite and vet pass at schema 33
(`build/implementation-full-suite.log`), with focused HTTP, dispatch, replay,
provider identity, revocation, recovery and migration tests. Linux backend builds
pass. The final importer/follow-up regression is recorded separately in
`build/implementation-final-focused.log`. This is synthetic API/runtime evidence.
Native approval, same-ticket shared views and live-provider
acceptance remain open; no release or cloud deployment was made.

The native worker now verifies the actual CLI permission context before starting,
uses a separate persistent conversation and preserves its identity for follow-ups.
It journals each bounded stream event before sending, retries the same sequence
after a lost response and applies pipe backpressure. Event persistence reads one
attempt rather than decoding every saved attempt. Owner-only approval and
steering inputs reach the assigned Mac through a lease-checked endpoint; delivery
intent is saved before writing to the subprocess. Provider acknowledgements
remain distinct from attempted delivery. Source revocation and lease loss stop
the process; uncertain work still requires review.

The shared Swift module compiles and worker, cloud/cache and conversation suites
pass (`build/native-implementation-final.log`). Codex and Claude subprocess
fixtures verify live output, approval responses, follow-up identity, lost-response
replay and changed-permission refusal. A final direct steering/acknowledgement
check also passes (`build/native-worker-controls-result.log`). The full backend race run passed all
packages except a new HTTP test that expected 403 for a denied lease; the API's
established contract returns 404. After correcting that assertion, the Camp, HTTP
and migration suites and vet pass (`build/native-implementation-backend-final-focused.log`).
Linux backend builds pass. Full native/local-API integration, live providers and
the shared implementation UI remain acceptance work, not completed deployment.
The HTTP stream limit now admits valid escaped output within the stream's
existing per-event bound; its regression and focused backend suites pass
(`build/native-implementation-event-limits.log`).

Shared implementation history now has authorized, paged discovery and request
history. Reopening a plan no longer requires retaining its implementation ID,
and request history extends beyond the latest 100 turns. The native History and
Implementation sections reuse the existing provider marks, model controls,
transcript viewport and live reader. They retain a bounded page and replay only
the selected request. Provider-reported settings survive state refreshes.
Permission-revision changes fence in-flight native reads, and changing the
executor session's grant also invalidates saved implementation content.

The full PostgreSQL Go race suite and vet pass
(`build/implementation-history-full-suite.log`), including equal-timestamp
pagination, older requests, unrelated members and revoked empty-page reads.
The shared Swift module compiles, and shared implementation, planning, planning
stream, imported implementation and cloud/cache regressions pass
(`build/shared-implementation-history-native.log`). They include a run arriving
while discovery is in flight, older pages, actual reported settings and content
clearing after revocation or closure. Linux backend command builds also pass.
The final encoded-size regression and focused Camp/HTTP/migration race suites
and vet pass (`build/implementation-history-final-focused.log`). Request pages
stay within a 2 MiB encoded-content budget and preserve an older-history cursor.
The isolated development app builds with the existing Ambient Local Development
identity and passes strict deep signature verification
(`build/Capybara Camp Shared History.app`, `build/shared-history-build.log`).
This is an arm64 review build with a separate review bundle ID, not a notarized
universal release. The staged secret scan found no leaks.
These are synthetic API/native checks; live providers and visual acceptance
remain open. Computer use currently reports a locked Mac and disabled browser control; this does not
prevent the remaining implementation and automated checks. At this history
checkpoint, executor setup, owner approval and follow-up controls were unfinished;
the newer approval checkpoint above records the next implementation slice.
No deployment or release was made.

The shared implementation review found an existing request-content leak after
tagged-source revocation. Regression tests reproduced it through detail reads,
lists and saved receipts. The fix retains lifecycle metadata with an explicit
content-restricted flag, removes saved prompt/source/evidence content, denies
stream reads and create-receipt reuse, and rechecks every planning participant's
source before worker admission. Cancellation and final acknowledgements remain
usable after revocation. Restoring a share does not revive its old grant.
The Mac client labels restricted content, hides approval and stops local work
when a heartbeat reports lost access. The native shared implementation approval
workflow remains unfinished.

The full Go race suite and vet pass with PostgreSQL
(`build/request-privacy-final-suite.log`), as do Linux backend builds. The shared
native module compiles; cloud/cache and worker tests pass
(`build/request-privacy-native-verified.log`). Cache and live-index merges retain
redaction even when older content arrives later. The worker test also verifies
streaming before completion and process cancellation after a restricted
heartbeat. Its fixture now has a separate held planning stream, replacing a
stale assertion against the chat-only UI-audit marker. These are synthetic
transport checks; live-provider and full native visual acceptance remain open.

The two-account HTTP journey now passes against disposable PostgreSQL with the
real authentication and API handlers. Separate clients sign in through captured
OTP email, persist independent device credentials, join a Camp, publish shared
and private sessions, route a prompt through owner approval, restart the API and
replay events from the saved cursor. Private events remain hidden; retries before
and after completion keep one request. Membership removal blocks reads, replay
and receipt reuse; logout revokes the member's device. The race-enabled test
and Go vet pass (`build/two-client-api-tests.log`). Worker completion is synthetic;
this is API integration evidence, not native two-client or live-provider acceptance.

October 22 native Save to Camp review now passes its focused local API
walkthrough. The actual Go/PostgreSQL API received three synthetic planning
revisions, quoted context and six implementation messages with two saved
attempts, all private. The rebuilt reader opens a single implementation directly,
uses shared controls and formatted settings, marks completed implementation and
returns to provider plans when changing revisions. Read-only imported history
no longer offers execution actions. Native regressions and strict bundle
signature verification pass. Pointer edge checks remain incomplete because
computer use intermittently reports no windows. Republishing newer local work
after a saved copy, live migration, multi-device acceptance and the complete
design audit remain open; no cloud deployment or release was made.

The following native planning pass corrected misleading provider-tile status
and keyboard navigation. Local and shared results use one outcome presentation;
unconfirmed work no longer says Ready, and a failed review is not hidden by a
completed draft. Native fixtures verify unconfirmed, failed, paused, cancelled
and completed states. The planning navigation and stages now support Tab,
Shift-Tab, Space and Return, with disabled Implementation skipped. Focused native
tests and strict signature verification pass. These checks close those specific
findings; pointer edge checks and the rest of the keyboard inventory remain open.

The chat follow-up extends the same keyboard handling to Main chat, subagent
navigation, Recent sessions and the child-view return button. Native computer
use verified selection, collapse/expand, both return paths and opening a recent
plan; the state, child-history and imported-planning regressions pass. Menu
keyboard access and pointer edge checks remain open. See `docs/ui-audit.md`
for the capture and the reverse-focus transition to repeat at final acceptance.

The subsequent dropdown pass fixes keyboard activation for Model/Effort/Speed
and the Recent-session filter using the existing field design and a shared
native menu trigger. Native checks passed opening, selection, Escape and filter
changes without losing the current chat. Pointer clicks in the padded edges
of all three settings fields passed. Focused regressions and strict bundle
verification pass; full VoiceOver and remaining interaction checks stay open.

The October 22 transfer review now keeps checking the source hold while the
user reviews permissions. Computer use reproduced the stale Source verified
label, then verified the correction with the real native handoff coordinator
and bundled Go guard: changed project files and changed child history prevent
the move; an unchanged main chat with two subagents completes the review.
Server responses were synthetic, with no provider execution or cloud upload.
The invalidated/expired/released hold regressions and packaged-helper checks
pass. This closes those focused component walkthroughs, not the signed-in
full-app or two-Mac transfer acceptance gates.

Cortex has been removed from the server startup/readiness path, migration
command, HTTP routes and module dependencies. The memory coordinator and store
are retained in Git history at `c6dedd2`; no memory inference command is exposed.
Historical schema migrations remain so existing development data is preserved.
Old memory events are excluded from replay. See [the deferral record](memory.md).
The full PostgreSQL race run passed the database, Camp, API and runner packages.
Its only failure was a new CLI test expecting the wrong unsupported-action text;
after correcting that assertion, the full local CLI race suite passed. Go vet,
Linux command builds and the staged secret scan pass. The real migration and API
start on a fresh database without a Cortex schema, readiness succeeds and the
former memory route returns 404. Evidence: `build/memory-deferral-tests.log`,
`build/memory-deferral-localcli-final.log`, `build/memory-deferral-startup.log`.
The release epic and deferred issue #5 were updated and read back. GitHub will
not detach the older Cortex issue from its archived repository; the epic
explicitly excludes that historical child from release acceptance.

Shared planning now streams each active step into its existing provider pane.
The owner-Mac worker sends bounded snapshots through the same event store as
cloud runners; the native reader replays by sequence and follows new text.
Reported model, effort and speed are preserved in stream metadata. Readers
check the plan and all referenced sessions, and private planning output is
excluded from ordinary session streams and anchor transcripts. Native tests
cover slow connections, lost responses, switching versions and revoked access.
Five focused native suites pass, including the owner-Mac worker's synthetic CLI
stream before completion. The final full Go race suite and vet pass against
PostgreSQL 17, and Linux command builds pass. The server tests cover private
cloud plans, source revocation, request leases, replay and keeping planning
output out of anchor chat history. Both audit apps pass strict signature
verification and the staged secret scan is clean. Visual and live multi-device
acceptance remain open.

Schema 29 adds read-only source records for the native history publisher.
The server rejects execution, ownership changes, workspaces and transfers for
these records, while allowing authorized transcript and context reads. The
native app retains their access records but excludes them from ordinary cards,
recent sessions and executor selectors. Existing sessions keep their behavior.
The source-copy publisher now uses frozen snapshots, deterministic identities,
durable publication requests and a full server-content comparison. It can
recover completed copies after a cache reset and let the same owner finish an
incomplete copy from another Mac without changing execution ownership. The
native review screen and coordinator are now connected. The new action appears
in plan and implementation card menus and in the planning workspace. It saves
the approved snapshot, publishes source copies, imports the plan and opens the
shared planning view. A scoped saved-copy link avoids duplicate cards while
preserving newer local work and the original local record.
Six focused native suites pass: promotion, import, sharing, shared planning,
local planning and store state. They cover restarting a persisted import,
manual Retry after a lost response, cache erasure, empty drafts, retained local
history and newer local edits. Both synthetic audit apps have been rebuilt
and pass strict signature verification with the existing development identity.
These checks use synthetic transports; the native visual audit and real
two-Mac/cloud acceptance remain open.
The saved-snapshot publisher and import binding tests pass for long Unicode
messages, lost responses, a cleared local cache, conflicting remote content,
and a partial copy completed on another device. Publisher writes recheck the
cache epoch. Normal live-session writes remain device-bound; the history-only
exception requires the same human owner. Full Go race tests and vet pass, as
do Linux command builds and the focused native suites. Native visual and
two-Mac acceptance remain open.
Native state, worker, import and planning suites pass. Full Go race tests and
vet pass at schema 29, with additional targeted history/board checks after the
last guard change. Tests cover private context, immutable source type,
execution rejection and safe migration rollback. Linux command builds pass;
both synthetic audit apps are rebuilt and signature-verified. The staged
secret scan is clean. The Mac is unlocked and native review has resumed. No
cloud deployment or release was made.

The synthetic transfer window passed a computer-use walkthrough on October 22:
file selection and preview, excluded environment file, imported-context choice,
preparation, source verification, permission review and the final Runs in Cloud
state. This proves the component flow against its fixture, not a live cloud
transfer. Back/re-entry and cancelling a prepared destination also passed.
Source changes, child history, signed-in full-app and
two-Mac checks remain. The main audit build also exposed a helper isolation
regression; that run was stopped before recording and its cache is excluded
from demo evidence. The rebuilt app passes the helper handshake, rejects a
regular helper in audit mode and retains only the twelve synthetic sessions
through refreshes. The local Go race suites, native conversation/approval
checks and strict bundle signature verification pass. Parent/child navigation,
older-session context and the five-turn comparison passed native click-through.

The October 22 native review also corrected two product UI issues: local plan
detail sections now reveal their result and next action, and selecting a
permission profile or sandbox saves the whole choice atomically. The narrow
window walkthrough passed separate executor/model selection, both permission
switches, automatic In progress movement, steering, queued continuation and
retained plan/implementation history. Four focused native suites and fixture
protocol race tests pass. These checks use a synthetic execution context and
permission catalogue; live CLI permission validation remains a release gate.

The notification drawer now supports Tab and Space/Return for its custom
actions and rows, with stable identifiers for duplicate-looking completions.
Native keyboard checks passed filtering, opening chat and saved-plan results,
mark-all-read, settings and Escape back to the bell. The notification suite and
strict bundle verification pass. Linux and Intel Mac helper builds also pass.
Desktop-banner presentation and the full final UI review remain open.

The separate arm64 development app, `build/Capybara Camp V1 Preview.app`, now
builds with its bundled Go helper and the existing development signing identity.
Strict deep signature verification passes. It uses a separate preview bundle
identifier and kept version 0.0.1; it was not a notarized V1 distribution.

Native import preparation now validates all saved versions, local quotes,
planner bindings and copied implementation transcripts before creating the
request. A scoped upload journal persists approval and the exact retry key.
Tests cover 100 versions, long transcripts, changed reviews, lost responses,
local installation failure, revoked sources, sign-out and cache epochs. The
HTTP upload allowance is limited to the exact import route. Historical model,
effort and speed strings survive the import without becoming executable
settings. The focused native suites and full Go race suite pass; Go vet and
Linux builds pass. Source publication and the native review screen now use this
journal through the coordinator described above. Live acceptance remains open.

Schema 28 adds historical implementations and paged attempt records to plan
imports. The transcript stays in the existing versioned session store, pinned
to its imported revision. Import checks the copied message count and 8 MiB
text limit; it cannot claim another person's source or create provider work.
Metadata, attempts and transcript reads check both plan and source access.
The full Go race suite and vet pass, followed by targeted checks for batched
attempt writes, long-message preservation, pagination, revoked access and
oversized histories. Linux builds pass. The native reader now opens saved
implementations from the planning History view; the native importer now supplies
the private source copies for that reader.
The Mac is still locked for computer use.
The native reader has separate Chat and Attempts views within the planning
workspace, using the existing model controls and transcript layout. Its pages
validate source identity, revision, ordering, counts and byte limits. Switching
implementations cancels stale reads, and sign-out or observed permission changes
clear the displayed history. The focused native implementation, planning and
import suites pass, including 230 messages, a 300,000-byte Unicode response,
paged attempts, malformed data, cancellation and revoked access. Visual
acceptance remains open; the native publication flow is now connected.
The signed synthetic audit apps are rebuilt with this reader and pass strict
signature verification. The final staged secret scan is clean.

The local-plan import backend preserves saved versions, planner settings,
step outputs/errors/usage and bounded quoted local context. It creates private
history without creating provider requests. A stable source identity prevents
duplicate tickets after a lost response; changed payloads conflict instead of
overwriting history. Non-ready imports require review and a new planning
version before execution. Source permissions are rechecked on reads and receipt
replays. Schema 26 retains import snapshots and blocks a downgrade that would
discard them. Native import review and implementation-history preservation are
now connected; computer-use acceptance remains open. The contract is in
[planning](planning.md#local-plan-import-api).
The full Go race suite and vet pass with disposable PostgreSQL at schema 26.
Tests cover private imports, replay deduplication, source revocation, input
bounds, empty drafts, reviewed restart and migration retention. Linux server,
runner, controller, helper and migration builds pass; the staged secret scan
is clean. These backend checks do not establish live acceptance.

The native reader retains imported source metadata and displays saved
errors and unconfirmed outcomes in the existing planning workspace. Source
inspection rechecks the plan and source access, including late responses after
sign-out or revocation. Restarted drafts now carry selected quotes into a new
immutable version. The native upload/review flow now feeds this reader.
The focused native import, planning and context suites pass. They exercise
metadata/cache round trips, invalid snapshots, blocked historical execution,
and a read held across revocation or sign-out. The shared app module compiles;
the staged secret scan is clean. Visual acceptance remains pending because
computer use still reports the Mac as locked.
Both synthetic audit apps have been rebuilt with this module and pass strict
signature verification using the existing development identity.

Schema 27 retains selected quoted context when an imported plan starts a new
version. The native draft keeps its source chips, with explicit removal, and
both worker paths pass the saved text through the existing context tool. A
worker must acknowledge the context digest before starting. Citation links
identify the exact plan/version/source; opening them rechecks access. Sign-out
scrubs quoted context from retained local recovery records. Full Go race tests
and vet pass; focused native import, planning, worker and context tests pass.
Final targeted checks cover removing/reinstating old sources, unknown source
IDs, worker acknowledgement and source-access rejection. Linux builds pass and
the synthetic audit apps have been rebuilt and signature-verified. Native
import/upload and copied implementation-history publication are now connected;
full migration and visual acceptance are still open.

The current Local-to-Cloud increment adds native working-file selection, exact
captured-file previews, a pinned Git base, destination preparation, source
verification and final permission review. Upload and cancellation state survive
a restart. Native tests cover a lost create response without duplicating the
transfer, lost cancellation recovery, an intermediate claimed source, explicit
retry after rejection, and original-device ownership. A packaged-app integration
test reaches the actual Go change-list and capture commands. The Go capture
tests cover renames, excluded credentials/links and an explicit no-file move.
These checks do not complete child-history/attachment migration, unpushed commit
transport, Cloud-to-Local moves, or live two-Mac acceptance.

The final focused native run passed transfer, bundled-helper integration,
execution, source handoff, onboarding, cloud account, GitHub and execution-default
suites. The Go transfer/local-CLI race suites and vet passed. A full native run
reached the permission-restore check but could not reopen its protected test
file while macOS was locked; an isolated protected-file check reproduced that
restriction. Repeat the full suite after unlocking. The staged-source secret
scan passed. The native click-through is also waiting for the Mac to be unlocked.

The next child-history increment adds parent/profile-bound local source IDs and
revision-checked export pages, reusing the existing transcript index. Both
provider fixtures export 230 messages without losing or duplicating messages.
Tests reject foreign parents/profiles, changed snapshots, unsafe paths, invalid
cursors and overflowing child lists. Codex database history remains available
after its rollout file rotates; fallback files must identify the selected child.
The packaged Mac helper exposes and exercises both commands. Cloud storage and
inherited access controls are now implemented by the schema-24 API below.
Native publication, runner context and native cloud navigation are implemented
below; live acceptance remains open.

Schema 24 adds versioned child history beneath a parent session. Updates reuse
the existing message store and advance the parent's transcript revision. Child
rows are excluded from the board and ordinary session/execution endpoints.
Private and revoked parent permissions apply to current and historical child
reads. Partial uploads stay unreadable, and a removed child cannot be opened
through an older snapshot. The API has bounded batches and idempotent receipts.
The full Go race suite and vet passed with disposable PostgreSQL, including
the new storage/HTTP tests and the existing main-transcript and runner suites.
The separate controller-role check denies child metadata and message-body reads,
and the Linux server, runner, controller and migration builds pass.
A focused PostgreSQL rerun also verifies a 230-message child uploaded in two
batches and read back over two pages without mixing it into the main transcript.
No cloud has been deployed and no native child-publication flow has been accepted.

The native child publisher now uses that API, including multi-page copies,
separate child message hashes, lost-response recovery and removal/reappearance.
The existing chat sidebar and transcript component can list and read cloud child
histories with older-page loading. Child refreshes preserve the current
selection; a late result is discarded after changing parents or revoking access.
Local source activity supplies observed child status without relabeling stored
messages. The remaining child work includes native/live two-Mac acceptance.
The Mac is
still locked, so the new cloud UI has not had its computer-use walkthrough.
The focused native suites pass for sharing, cloud child navigation state, cloud
state and the packaged helper. They verify a 230-message child upload, replay of
a lost response without duplicate writes, removal/reappearance with the same
identity, separate parent/child message hashes and an untruncated model ID.
Parent refresh, navigation into a plan and revocation reject stale child reads.
The source-only publication endpoint also passes the Go database and HTTP tests.

The cloud runner now exposes complete child histories through its read-only
context tool at the queued parent revision. Catalog lookup is lazy and bounded
to 50 descriptors per call; history retains the existing 16 KiB segments and
48 KiB page budget. Synthetic Codex and Claude processes each read 150 child
messages through the actual tool connection. Database tests preserve a 300,000-byte
Unicode response and reject incomplete, removed and unrelated children; later
edits do not replace the queued snapshot. Native citation tests open the exact
child message and reject cross-parent snapshots. The focused backend race tests
and native child/context suites pass. The full Go race suite and vet also pass
with disposable PostgreSQL, and Linux server/runner/controller/migration builds
succeed. The staged secret scan found no secrets. This is local synthetic
evidence, not live-provider or two-Mac acceptance.

Native cache version 5 adds saved child catalogs and fetched transcript pages,
with a shared 32 MiB/128-entry limit. Network failures can return a labelled
offline copy; server denials and certificate failures cannot trigger fallback.
Observed child events invalidate cached pages atomically with the event cursor.
Parent revocation/removal and cache erasure also invalidate them. A persisted
per-parent counter rejects reads and writes started before an observed child
update; the Camp epoch rejects late writes after cache erasure. Offline reads
cannot observe a remote change until reconnection. The child, cloud (84 checks),
state, context and sharing suites pass, including a real connection failure
against a reserved loopback port. Final visual and first-paint/reconnection
timing acceptance remains open; computer use is still blocked by the locked Mac.
The final shared-module build and child suite pass after adding automatic
reload when a saved child returns to a live state. The staged secret scan passes.

The next child-view refinement paints an already cached catalog and message
page before the network check finishes. It uses the same scope, permission and
invalidation checks as offline reads, and replaces the preview with the verified
response. Loading an earlier page uses one captured message base so the cache
preview and network response do not append that page twice. The child, native
state, cloud and session-context suites pass; visual latency acceptance remains open. Parent
navigation also cancels the previous child-list request, so rapid switching
does not accumulate network reads. The regression test observes cancellation
of the earlier request and still rejects its late response. The staged secret
scan passes.

The final history check is implemented in the current increment below. It
preserves independent activity in other conversations on the same profile
and checks edits between publication, review and commit.

The local exporter now provides a content revision for the selected
conversation, separate from the shared profile-file fingerprint. The native
publisher checks this revision across pages and after child synchronization
before reporting the copy complete. These content revisions are now used by
the final handoff history check. Targeted Go tests cover selected-message
edits and unrelated Codex database writes. The full local-CLI and transfer Go
race suites, vet and Linux helper/runner builds pass. Native publication tests
reject changed pages, recover with the latest complete copy, and retain the
existing parent/child and privacy checks. The packaged bridge and transfer
suites also pass. The staged secret scan passes.

The current history-binding increment saves the published main and child
content revisions with the copied cloud revision. Go capture verifies that
binding before and after reading selected files. The source guard checks it
during the hold and immediately before the persistent commit fence. Schema 25
stores the verified digest; the server rejects missing or mismatched bindings
and prevents an older unverified local handoff from claiming or committing.
The native review shows the included subagent count. Targeted local checks
cover changed main/child contents, removed children, unrelated Codex writes and
stale capture. The full Go race suite and vet pass with disposable PostgreSQL,
including legacy handoff rejection and migration/downgrade checks. Native
publication, transfer, source-guard, child-cache and packaged-helper suites pass.
The packaged helper rejects a child edited after publication. Linux server,
runner, controller, helper and migration builds pass. Live two-Mac transfer
acceptance and the final visual walkthrough remain open.
The two signed synthetic audit apps have been rebuilt and pass strict
signature verification. Computer use still reports the Mac as locked.

The transfer work includes a read-only Go capture layer for selected Git
changes and owner-bound, encrypted, resumable upload storage. Completion checks
payload and review hashes against the pinned source revisions. The staging
helper verifies the Git base and file preimages before applying files, retains
a private recovery journal, and rejects conflicting work. The contract and
remaining integration are in [transfer payload](transfer-payload.md).

The Go runner now consumes an owner-authorized destination job, downloads the
reviewed payload under its preparation claim, stages it in a separate checkout
and reports the required file-verification receipt. The integration test uses
the real Go API and Git transport with disposable PostgreSQL, drops download and
completion responses, and verifies recovery without changing the source. Schema
21 retains older uploads and adds the destination binding. Ordinary Run on
assignment rejects these workspaces outside the reviewed handoff. Complete
history/commit migration and native transfer review remain open.
The targeted upload, staging and runner tests pass, including an abrupt
staging-process exit and recovery, owner-only access, stale snapshots, concurrent
quotas and migration retention. Native end-to-end transfer and deployed Linux
acceptance remain open.
The full Go race suite and vet also pass with disposable PostgreSQL 17 at schema
21. This evidence covers the local Go implementation and synthetic integrations;
it does not complete the provider, native UI or two-Mac acceptance gates.

The server handoff protocol now adds an exclusive five-minute source hold,
blocks new prompts and assignment changes, and accepts source-bound acknowledgements
of the reviewed payload. Existing queued or uncertain work prevents a hold.
Expiry, cancellation and source drift release the guard without changing the
execution epoch. A server acknowledgement alone does not prove a CLI has stopped.
The handoff HTTP and PostgreSQL tests, full Go race suite and vet pass at schema
22. They cover source identity, exclusive holds, expiry, queue preservation and
release without an assignment change.

The cloud source worker now reconciles its terminal turn, verifies the reviewed
source files and acknowledges the handoff under a durable claim. Tests for both
provider protocols confirm the actual fixture processes have exited, recover
lost finish and handoff responses, and reject changed files without starting
another model turn. Complete history migration remains
open. The complete Go race suite, vet and Linux command
build pass with this integration at schema 22.

The native source worker now saves its handoff claim, resolves the original
profile and holds the local conversation lock through the bundled Go helper.
It verifies the reviewed Git files before acknowledging and retains the lock
until release or expiry. Reconnection rechecks the source. A session still open
in an external client is refused. Full native transfer review, live-provider
acceptance are still pending.
The full native regression suite passes, including source verification with
the real Go helper and temporary Git files. It covers lost claim/acknowledgement
responses, app-worker restart, concurrent-start refusal, file drift, expiry,
sign-out and revocation during verification. Go race tests and vet pass; the
transfer and local-adapter suites also pass after adding subdirectory support,
and the Linux commands build. These are synthetic/local checks, not a completed
native transfer walkthrough or cloud deployment.

Cloud continuation now exposes the stored main transcript through paged
`read_session` calls at the queued prompt's revision. A fresh or resumed
provider can recover older context without the previous 120-message startup
limit. The local read channel keeps the runner credential in its parent
process and checks authorization again on every page. Both synthetic provider
protocols read all 150 fixture messages, including a 300 KB Unicode message,
through the actual helper and Go API. History links use the existing native
snapshot inspector and an authorized single-message read, including messages
larger than the `@` selection budget. Child histories, attachments, complete
transfer review remain open.
The Go race suite and vet passed for the paged runtime, followed by focused
citation authorization tests. Native state, cloud and context suites passed
after adding citation inspection and dismissal on sign-out, source removal or
permission changes. Linux commands build and the staged secret scan is clean.
Live provider and full native transfer acceptance remain open.

The final cloud-assignment operation now separates owner approval from fresh
source confirmation. Schema 23 saves the permission choice, challenge and
committed receipt. Completion changes the execution epoch once, retires the old
cloud token and removes temporary upload chunks in the same transaction.
The cloud worker retains its claim through response loss. Within its timed
source hold, the Mac waits for saved and published routing before releasing
the lock. The bundled helper now persists a handoff marker before confirmation
so an expired hold or app restart cannot start the old source locally. It
restores Local only after an authenticated cancellation and unchanged assignment.
Native review UI, child histories, attachments, unpushed commits, cloud-to-local transfer and
live two-user acceptance remain open.
The full Go race suite and vet pass at schema 23 with disposable PostgreSQL 17.
Both provider fixtures continue in the destination after a lost completion
response while retaining the source files. Native handoff, cloud and worker
regressions pass, including failed routing persistence and late file changes.
Linux command builds and the staged secret scan pass. These checks do not
replace native transfer UI or live deployment acceptance.

The persistent local marker now passes the full native regression suite and
the complete Go race suite and vet. Tests refuse local execution after helper
exit or expiry, allow the same handoff to recheck, reject other handoffs and
malformed markers, and restore a cancelled source across coordinator restart.
The actual bundled Go helper persists the marker before final confirmation.
Linux command builds and the staged secret scan also pass. The native transfer
walkthrough remains unaccepted.

Recovery now discovers local blockers independently of the Camp cache and
matches them through an owner-scoped batch endpoint. Signing in again can
restore a committed assignment or release a confirmed cancelled source without
the original local journal or profile path. Unresolved, foreign and revoked
records stay blocked; recovery grants no execution ownership or prompt replay.
The full native suite passed, followed by a focused handoff rerun after bounding
the in-memory recovery cache. The full Go race suite and vet pass with the
owner/viewer authorization cases, expired holds and reauthenticated devices.
The local-helper tests cover opaque recovery after moving the original profile;
native tests cover cache erasure, foreign records, changed assignments and
32-item batches. Linux commands compile and the staged secret scan is clean.
This is local and synthetic evidence; native transfer review and live two-Mac
acceptance are still required.

A bundle-level check found that the Mac bridge still rejected the new recovery
commands before launching the Go helper. The dispatch list now includes them,
and a native integration test packages a disposable app with the real helper
and verifies the production recovery callbacks end to end. The isolated native
app also passed a fresh Run on, main-chat and subagent navigation walkthrough.
The complete transfer review UI remains unfinished.

The native account form and synthetic provider walkthrough now pass locally.
The Go controller provisions per-installation workers, renews managed grants,
and removes old Pods before deleting their storage and Secrets. It fences stale
epochs and preserves the private journal when restarting a terminal worker.
Separate workspace storage survives routine worker-grant rotation and is removed
when its account epoch is disconnected. The checkout worker now uses that
storage, with real Git and disposable-PostgreSQL tests for dropped replies,
partial-fetch restart and cancellation. Synthetic provider turns now run
through the actual Go adapters and stream into
the native chat projection. Mandatory process isolation has passed Linux
adversarial checks and the installed Codex/Claude version/help smoke test.
The chosen cluster runtime still needs to pass the same boundary checks.
No live cloud model turn has run yet.
The signed-in native setup happy path has now run against disposable PostgreSQL
and the real Go API with synthetic Git/provider adapters. It covered private
copy, project/repository selection, preparation, cloud assignment, a queued
prompt and cancellation, and return to the original local chat with its draft.
This caught and corrected private-cloud selection, card-cache and project-label
handoff bugs. It is not live Git or provider acceptance. The per-account worker
now retains separate ready checkouts and provider histories and schedules
preparation and turns serially across tickets. Live multi-ticket acceptance is
still required.
PostgreSQL race tests now cover competing claims across tickets, queued work
selection, login/preparation exclusion, unknown-outcome recovery and bounded
checkout retirement. Both synthetic provider adapters completed three turns
across two retained tickets with separate provider histories and a lost
completion reply. The full Go race suite passed; the affected Camp, runner,
database and HTTP packages passed again after the final query/cleanup review,
along with vet. Migration checks preserve an existing schema-16 ready checkout
when moving to schema 17. This is local automated evidence, not live cloud or
two-Mac acceptance.

Native cloud controls now use the durable outbox for steering and approval
answers. Computer use verified both providers, response-loss recovery,
rejected-prompt restoration, queues, stop, approvals and completed card states.
It also found and corrected a chat layout stall. The final Go race/vet run
passed with schema 18, and 84 native cloud checks plus execution and state suites
passed. Runtime effort is shown from the open cloud stream; complete reporting
across unopened cards remains in scope. See [cloud controls](cloud-controls.md).

The release tooling now separates development archives from public candidates.
It verifies the expected Developer ID team, stable bundle identity, both
architectures, secure timestamps and hardened runtime; it rejects unexpected
bundle files. Notarization keeps the original upload and resumes by submission
ID. Public artifacts appear only after stapling, Gatekeeper checks and fresh
archive extraction, with committed notes, build metadata and checksums.
Synthetic Apple-tool tests cover rejection, response loss, source/archive
changes, wrong receipts and failed verification without any Apple credentials.
The universal build passed on the Mac; both executable signatures and
architectures were checked, and the release verifier correctly refused that
ad-hoc build. ShellCheck and the staged secret scan passed.
This is tooling evidence only. Actual Developer ID signing, Apple notarization,
downloaded-app acceptance, Git push/tag/release and the website demo remain open.
See the [release procedure](releasing.md).

Schema 19 now freezes each planner's reviewed execution assignment. Changed
assignments are rejected before Start or before the next phase; unavailable
cloud execution preserves completed drafts and stops planning. Old revisions
retain unknown locations and require a reviewed restart to queue another phase.
The full Go race suite and vet passed against an isolated PostgreSQL 17.11
instance. Native planning, state, execution and cloud checks passed. The review
also fixed a runner shutdown race that reported a cancelled Git verification
as damaged state; its deterministic cancellation test passes.

Computer use found sizing loops in shared draft and result views. Workspaces
now receive concrete content bounds, and local/shared planning reuse equal-size
panes. The 1370×860 walkthrough passed changed-location review, five synthetic
cloud turns, completion, restart into version 2, old-version history, combined
plan navigation and local planner drill-down. A quiet CPU observation was 0.1%
after completion; it is not a soak or leak test. Minimum-window and the complete
final design checks remain open. The normal arm64 app and bundled helper build
also passed signature verification. No live provider or cloud deployment was used.

Local tests cover concurrency, limited database permissions, cleanup ordering
and restart behavior. The runner image, database bootstrap and rendered
manifests pass local checks. Live sandbox, storage, network and OAuth behavior
still need validation on the target cluster. See [runner provisioning](runner-provisioning.md) and [provider turns](runner-turns.md).

Automatic discovery finds local profile stores without asking for paths. It
does not prove that every historical account is still signed in, or that six
accounts necessarily use six folders. A custom location or an unreadable Mac
user directory remains visible as a limitation instead of being guessed.

The existing release exclusions remain: no automatic account rotation or quota
bypass, no guaranteed never-expiring login, and no silent execution fallback.
Normal provider sign-in and renewal remain provider-controlled.

## Ordered delivery checklist

Keep this sequence aligned with the full active goal. A checked step needs
recorded implementation and acceptance evidence, not just an updated spec.

1. **In progress — native design audit and corrections**: compare the approved
   mock with synthetic sessions in the native app, fix current layout gaps and
   test the affected interactions. Repeat the complete audit at step 5.
2. **In progress — cloud workspaces and execution**: durable Git workspace jobs
   and the claim/token protocol, checkout worker, assignments, provider turns,
   streaming, approval transport, Linux child isolation and native location
   controls and durable cloud steering are implemented; remaining signed-in setup validation,
   recovery, native plan-import acceptance and complete reviewed session transfers remain.
3. **Pending — shared project capabilities**: shared Markdown skills, Git publication and actor attribution,
   owner-routed shared implementation and permissions.
4. **Pending — local acceptance**: independent users, two Macs, reconnect and
   revocation cases, full provider flows, performance/leak/soak validation, then
   two consecutive complete code reviews with no unresolved in-scope defects.
5. **Pending — final UI acceptance**: repeat every screen/state against the
   approved design on the finished build and resolve remaining differences.
6. **Pending — joint cloud acceptance**: provision Hetzner with the owner,
   deploy the public Kubernetes templates, validate isolation, backup restore,
   independent GitHub accounts and execution with the owning Mac offline.
7. **Pending — release**: Developer ID signing and notarization, universal
   artifacts and checksums, thorough README/setup/operator documentation and
   committed release notes. Push the finished code, tag the tested commit, publish
   the GitHub release, and verify its tag, downloadable artifacts and checksums.
   Update the website with the shipped features and a recorded native demo
   with playback controls and reduced-motion support, then smoke-test the live
   site and downloads. Follow the [release procedure](releasing.md); development
   build success alone does not complete this step.

The current UI audit pass has corrected the notification drawer and toast,
verified local onboarding through project creation, added native question
and permission-choice fixtures, and retained recorded response metadata in local
and shared transcripts. It now shares the card layout across provider sessions
and plans, adds direct planner/history navigation, and aligns child-chat
navigation and recent-session icons with the approved design. The [audit ledger](ui-audit.md) distinguishes
these checks from the remaining full design, cloud and release gates.

## Final design acceptance

The active discrepancy list and screen inventory are in [the UI audit](ui-audit.md).
The replacement V1 goal begins with this repeated comparison and retains every
cloud, collaboration, validation and release requirement in the checklist above.

After implementation, compare the running native app with the approved
interactive design at `http://127.0.0.1:8770/capybara-camp-interactive.html`.
Review every screen and its empty, active, waiting, error and completed states,
including the board, chat, planning, account setup, projects, skills
and notifications. Check wording, icons, shared controls, card dimensions,
click areas, keyboard navigation, scrolling and streaming behavior. Record
differences, fix them, and repeat the affected computer-use flows before release.
Passing unit tests alone does not satisfy this gate.

The October 22 click-target pass corrected the stretched chat settings header
and moved dropdown padding inside each clickable label. Model, effort and
speed now share compact, left-aligned fields; the group moves below the title
in narrow windows. Native wide/narrow checks, menu selection and pointer clicks
near the model/effort field edges passed. Session/navigation rows and small
action icons also have explicit hit areas. The remaining full pointer and
keyboard inventory stays in the final UI gate; see UI-25 and UI-26 in
`docs/ui-audit.md`.

The native app has not passed this review. The approved interactive design is
the visual reference for layout, wording, icons and shared controls. Capture
the native and reference views at matching window sizes, track each discrepancy
by screen and state, and keep the gate open until the differences are fixed
and the affected flows pass again. Include the plan-to-implementation transition,
uniform board cards and model controls. The release evidence must distinguish
design parity from functional test results.

The first native audit corrected the reported placement of sub-agents beneath
Recent sessions. Main chat and its children now appear above the recent list,
and switching through two synthetic child transcripts passed. The full final
gate remains open, including running children, other states and window sizes.

The planning audit added provider drill-down, the shared stage bar and both
planning conversations above the combined plan, history and implementation.
Native comparison, executor/model selection, restart with preserved revisions,
single planning and a two-message context attachment passed with synthetic data.
The shorter planning panes wrap their own text and follow the bottom after
resizing. Recorded planning settings appear beside each response. Shared-state
and final keyboard/permission/notification checks remain pending.

The same viewport now handles main and child chats. A separate native interaction
harness verified running/approval board transitions, reported effort/speed,
queue editing, steering and cancellation with synthetic Go responses. It makes
no model calls and does not replace live provider or two-Mac acceptance tests.

The GitHub QA walkthrough also found that Command-Q took effect after closing
the Manage sources sheet, but did not close the app from inside that sheet.
Check quit behavior for every modal during the final keyboard-access audit.
The planning audit traced this to AppKit's modal-window termination setting.
The fix passed Command-Q from Sources, Projects and Notifications, helper
cleanup, and reopening the saved plan. Remaining sheets and in-flight operations
still need the final keyboard audit.

This review belongs at the end of implementation, alongside the two clean
code-review cycles, native acceptance tests and performance checks. Preserve
the owner's existing wording and clean, uniform card layout throughout.

### Native continuation worker checkpoint — October 22

The native worker now resolves adopted transfers from their private bindings,
without requiring an ordinary imported session on the destination Mac. It saves
Start and reserves the launch before process creation, persists the first physical
conversation ID before forwarding its event, and resumes that ID on later turns.
The installed archive is supplied through the existing bounded context tools.
Read-only continuations use chat mode; implementation checks the committed
permissions against the current CLI/project context. Returned runs use the existing
capacity, lease, cancellation, stream and owner-control paths. Adopted sessions
also remain eligible as inputs to independent planning requests.

The six native regression suites and real local API/PostgreSQL transfer journeys
pass (`build/continuation-worker-verified.log`). Both provider journeys now launch
the native worker against a synthetic subprocess, recover a lost stream response,
deliver an owner approval, resume the saved ID and preserve all 260 parent plus
250 child messages. Worker tests cover both purposes, missing/stale bindings,
unknown first submissions, process creation failures and cancellation. The local
Go race suites, fixture vet and diff checks pass. These are synthetic provider
processes; live model and final visual acceptance remain open.

Next: wire the native transfer review/adoption screen, suppress duplicate local
cards for the physical provider logs, and complete attachments and missing remote
commits. Shared skills, Git publication, live provider/UI/performance/review gates,
joint Hetzner deployment and V1 release/demo remain open. Memory/Cortex is excluded.

A focused final run also passes after adding lost completion acknowledgements and
independent planning on adopted sessions (`build/continuation-worker-recovery.log`).
The worker does not repeat provider work when the API has committed completion but
the response is lost. Planning leaves the continuation's first-request reservation
and physical provider ID unchanged.

### Native return review checkpoint — October 22

Run on → Local now connects file selection and preview, full pinned history,
discovered profile selection, checkout preparation and explicit continuation/tool
approval to the durable return coordinators. Cancelling after an error or during
installation works; closing/reopening never supplies approval. An adopted result
can retry delivery to the board without repeating the ownership move.

Returned tickets retain one card. The old linked source and duplicate physical
provider log are hidden while their files remain intact. Unrelated profiles stay
visible. Settings and planning resolve the destination profile, and another
execution device is labelled Owner’s Mac. A single-binding refresh avoids scanning
all cached continuations for each provider identity update.

Nine native suites pass in `build/return-screen-final-native.log`, including
screen recovery, worker, sharing, state, cloud, transfer and planning regressions.
Both real local API/PostgreSQL journeys pass in
`build/return-screen-final-api.log`: inspection, selected files, explicit approval,
independent destination device, retained 260 parent plus 250 child messages,
owner-only controls, resumed conversation identity and lost-response recovery.
Provider subprocesses and destination filesystem receipts are synthetic.

Computer use exercised the native return component with isolated fixtures. It
caught a collapsed scroll area below the Run on header; the content now has an
explicit height. File preview, two-profile selection, implementation permissions,
separate approvals, cancellation, Start over and read-only completion passed
through accessibility. Screenshots are recorded in `docs/ui-audit.md`. The
reference browser is available again, but native coordinate clicks still report
no available window. Pointer-edge and complete final design acceptance remain
open. This is component-level visual evidence, not a full live provider transfer.

Next: attachments and missing remote commits, shared skills, Git publication and
the remaining live-provider, UI, performance and review acceptance. Joint Hetzner
provisioning and the signed V1 release/website demo follow those checks. No cloud
deployment or V1 release occurred; memory/Cortex remains excluded.

### Unpublished Git history checkpoint — October 22

The Go transfer package now captures unpublished commit objects above an explicit
ancestor and binds them to the same review as selected working files. It preserves
original authors, commit IDs, merge parents, binary data and executable bits.
Object installation verifies connectivity and historical trees in a temporary
database before writing the private destination object store. It leaves branches,
HEAD, the index and working files unchanged. Source capture does not push or fetch.

The helper can produce and review this combined payload, including commit and byte
counts. Both kinds of content share one size limit. Existing transfers retain
their prior review digests. Source grafts and shallow history are refused; normal
linked source worktrees work. Known secret patterns and excluded paths are checked
through the transferred history, including files deleted before HEAD.

The transfer and local-helper race suites pass in `build/commit-payload-tests.log`.
Tests use real disposable Git repositories and cover merge ancestry, replay,
selected working changes after checkout, malformed or missing objects, unsafe
historical trees, cancellation, temporary-store cleanup and combined byte limits.
The complete Go race suite passes with disposable PostgreSQL in
`build/commit-archive-server.log`. After the final transport-restriction fix, the
transfer suite and local-helper transfer/hold/recovery cases pass again in
`build/commit-archive-final-transfer.log` and
`build/commit-archive-final-helper.log`. Vet and Linux command builds pass. The
staged secret scan is empty. These checks do not satisfy live transfer acceptance.

This does not complete missing-commit transfers. Native remote-ancestor discovery
and review, server authorization/fetch, both destination workers and handoff
recovery still need integration. Existing destination preparation is shallow and
cannot use the new importer yet. No live provider or cloud deployment is implied.
Attachments, shared skills, Git publication and all remaining acceptance/release
checks remain in scope. The bottom-left connection footer change remains a
proposal; its current hard-coded local status has not been replaced.

### Cloud destination ancestry checkpoint — October 22

Schema 38 records the remotely authorized ancestor separately from the reviewed
unpublished head. Workspace preparation resolves the ancestor through the owner's
GitHub repository access, then retains both identities through claims, worker
journals and transfer validation. The cloud worker fetches ancestor history,
restores verified objects and applies the selected working changes at the reviewed
head. Preparation does not transfer execution ownership or approve a model turn.

Recovery distinguishes an unused destination from a checkout with staged work.
The former may repeat preparation; the latter keeps its journal and cannot be
recreated. The focused recovery test passes in `build/remote-ancestor-recovery.log`.
The migration refuses rollback while retained transfers or workspaces depend on
the ancestor field. Stop older writers before applying it.

The full PostgreSQL-backed race run passed every package except a new database
fixture that supplied incomplete pre-existing review metadata. After correcting
the fixture, the database race suite passed, including retained transfer and
workspace downgrade checks. Evidence: `build/remote-ancestor-server.log` and
`build/remote-ancestor-database.log`. The API/Git integration covers unpublished
files absent from the remote, selected working changes, unrelated ancestor
rejection, owner isolation, altered claim bindings and lost chunk/report replies.
Vet, Linux command builds and the staged secret scan pass. Provider identities
and GitHub authorization are fixtures; no live cloud model turn is implied.

Remaining transfer work: native ancestor discovery and review, cloud-source
capture and local-destination preparation for unpublished commits, attachments,
and live provider handoff acceptance. Shared skills, Git publication, complete
UI/performance/review acceptance, joint Hetzner provisioning and the V1 release
and native website demo remain open. Memory/Cortex remains excluded.

### Cloud-to-Mac commit restoration checkpoint — October 22

Cloud exports now include unpublished commits above the workspace's authorized
remote ancestor, including previously imported commits. The server validates that
binding before accepting the export and derives checkout-token revisions from
the encrypted reviewed payload. It refuses cached credentials bound to an older
head. Payload reconstruction uses the existing bounded validation slots.

The Mac helper fetches the ancestor, verifies the archive in a temporary object
store and restores the exact reviewed head into a private checkout. Its durable
receipt includes the ancestor and archive digest. Retrying preserves newer local
work. The native review displays commit counts and the ancestor/head pair before
preparation; selected working changes and chat history use the existing installer
and explicit continuation/permission approvals.

Source capture supports a shallow checkout only when its sole boundary is the
authorized ancestor and every exported commit parent is present or that ancestor.
Destinations still fetch complete ancestor history. Grafts and other incomplete
source histories remain unsupported.

Focused real-Git checkout race tests pass in `build/return-commits-checkout.log`.
The local API/PostgreSQL export and checkout-token race tests pass in
`build/return-commits-api.log`; the runner case includes an unpublished cloud
commit, selected working changes and lost responses. Three native suites pass in
`build/return-commits-native.log`, including grant/payload/receipt mismatch
rejection, restart, cancellation, adoption and explicit consent for both provider
fixtures. The native audit build passes signature verification in
`build/return-commits-ui-build.log`. The Mac was locked when computer use attempted
the visual check, so the new review text has not received visual acceptance.

The complete Go race suite and vet pass against disposable PostgreSQL in
`build/return-commits-server.log`, including the new archive-bound checkout-token
cases. Linux server/runner/helper builds and the staged secret scan also pass
(`build/return-commits-secrets.json` contains no findings).

Native Local-to-Cloud ancestor selection, attachments and live-provider transfers
remain open. Shared skills, Git publication, final UI/performance/security/review
acceptance, joint Hetzner deployment and the signed V1 release/demo remain
required. Memory/Cortex is excluded. No cloud deployment or V1 release occurred.

### Local-to-Cloud ancestor selection checkpoint — October 22

The repository and branch/revision already selected in Run on now drive local
ancestor discovery. The Go helper matches configured GitHub remotes and uses
cached remote-tracking history; it does not fetch, push or alter the source. It
supports diverged branches and explicit ancestor hashes, rejects conflicting
cached remotes or ambiguous ancestry, and returns no remote URLs or credentials.
The source inspection and capture are bound to one HEAD; a later commit requires
another inspection.

The native review identifies the cached ancestor, captures unpublished commits
above it, and reuses the return flow's commit summary component. If HEAD already
matches the ancestor, the ordinary payload remains in use. Transfer completion
and destination responses must preserve both reviewed revisions. Actual remote
access is still independently checked through the selected GitHub account during
cloud workspace preparation.

The transfer-package race suite passes (`build/ancestor-transfer.log`). Focused
real-Git/helper tests pass after the final lookup changes
(`build/ancestor-final-focused.log`), covering repository identity, divergent and
conflicting refs, pinned hashes and source changes after inspection. Local helper
race tests, vet, Linux helper build and ShellCheck also pass. Four native suites
pass in `build/ancestor-native.log`, covering both transfer directions, ancestry
binding and execution recovery. The isolated audit build with real disposable
Git files passes signature verification (`build/ancestor-ui-build.log`). Computer
use still reports that the Mac is locked, so the new review has not received
visual or pointer acceptance. The staged secret scan has no findings
(`build/ancestor-secrets.json`). Provider/cloud responses in the native tests are
synthetic; the prior server authorization tests remain separate evidence.

Remaining implementation includes attachments, shared skills and Git publication.
Live provider transfers, the full native design/pointer audit, performance/soak,
security and two complete clean reviews remain release gates. Hetzner provisioning
still happens with the owner after local acceptance. No cloud deployment or V1
release occurred; memory/Cortex remains excluded.

### Local attachment import checkpoint — October 22

The shared Go attachment parser now preserves image, document and audio metadata
in local Codex/Claude transcripts, including attachment-only messages and nested
Claude tool results. The native message component displays type and availability.
The bundled reader returns embedded bytes bound to the selected message, block,
source digest, size and content hash. Amendments, removal, partial writes and
source changes refuse stale reads. Empty Codex database items no longer fall back
to older rollout attachments. Local paths, remote URLs and provider file IDs are
represented without resolving them or exposing those locations in metadata.

Publication currently refuses attachment-bearing histories so the app cannot
claim a complete transfer while dropping bytes. The index fingerprint forces
reinspection of old text-only caches, and a refused export rolls back its index
changes. Native saved-history publication has the same restriction. This is
unfinished implementation state, not a reduced V1 requirement: cloud encrypted
byte storage, authorized sharing, both transfer directions, destination history
installation, previews and live acceptance remain open.

Focused Go race tests pass (`build/attachment-import-final-go.log`), covering
provider formats, nested content, byte/count/depth limits, stale selections,
amendments, subagent selection, index rollback and removed database attachments.
The native bridge, sharing, child-history and plan-import suites pass
(`build/attachment-import-native.log`). The bridge test reads exact bytes larger
than 1 MiB from both synthetic provider formats and rejects a removed source.
The current helper also passes that bridge suite after the final fallback fix
(`build/attachment-import-final-bridge.log`). Vet and the Linux helper build pass.
These are synthetic local tests; media rendering, cloud transfer and native visual
acceptance are not established. Computer use remains unavailable while the Mac is
locked. The sidebar/footer redesign remains a proposal. No release or deployment
occurred, and memory/Cortex remains excluded.

### Cloud attachment storage checkpoint — October 22

Schema 39 adds encrypted attachment bodies scoped to a parent/conversation and
immutable attachment descriptors on message revisions. The owner-only upload API
verifies content hashes and reuses a verified existing body on retry. Publishing
an embedded descriptor requires a matching stored body in that conversation;
the complete batch is checked with one query. Byte reads require an authorized
message, pinned transcript revision and source digest, with current device,
membership, sharing and parent/child permissions. There is no public or
hash-only download route. Size, storage and concurrent-request limits are explicit
in [the attachment contract](attachments.md).

The full PostgreSQL-backed Go race suite and vet pass
(`build/cloud-attachments-server.log`). Focused final tests also pass after
batching blob verification and extending the controller-role access check
(`build/cloud-attachments-final.log`). They cover concurrent/replayed uploads,
missing-body publication rollback, encrypted storage, corrupted content and
ciphertext, scope isolation, private sessions, revoked devices, child authority,
pinned history, HTTP bounds and downgrade refusal. The infrastructure controller
cannot read encrypted attachment bodies. Linux server, runner and migration builds
pass.

Native transfer-history, cloud and child-cache suites pass
(`build/cloud-attachments-native.log`). Native message decoding now retains
attachment metadata. The native history downloader and server transfer checks
refuse to move history that would omit its bytes. The additional cloud-cache
roundtrip test is recorded in `build/cloud-attachments-cache.log`.

Automatic native upload/download, orphan reclamation, media previews, attachment
installation in both transfer directions and live provider acceptance remain
unfinished. The local export guard remains until those paths are connected. These
are local synthetic tests, not a cloud deployment or native visual acceptance.
V1 remains unreleased, memory/Cortex remains excluded, and Hetzner provisioning
still happens with the owner after full local acceptance.

### Native attachment publication checkpoint — October 22

The native publisher now retains attachment descriptors in its local export and
uploads verified embedded bytes before publishing parent or child messages. The
local export refusal from the earlier checkpoint is removed. Bodies stay out of
the durable command journal; a lost upload response retries the same content hash,
and a lost transcript response resumes its saved command. Duplicate content is
uploaded once per conversation/page. Changed bytes, invalid receipts, disconnection
and cache erasure prevent further publication. A full storage quota shows
`Attachment storage full` instead of scheduling a reconciliation retry.

The new child reader resolves an opaque source within its parent/profile and
checks the selected child revision before and after reading. It does not accept
an arbitrary child path. Native HTTP permits the 23 MiB upload envelope only for
the exact attachment PUT route; ordinary request limits remain unchanged. Base64
slashes remain unescaped so a valid body cannot double its upload envelope.

Go race tests pass for local import/export, embedded reads, child revision and
parent isolation, provider amendments, and attachment removal. Vet and the Linux
helper build pass (`build/attachment-publication-checks.log`). Five native suites
pass (`build/attachment-publication-native-final.log`): sharing, bundled bridge,
child history, cloud cache/projection, and plan import/HTTP bounds. These include
lost-response recovery, restart, descriptor preservation, duplicate suppression,
wrong receipts, changed sources, disconnect/cache fencing, and exact child bytes.
The final sharing regression pass also verifies the full-quota state and compact
base64 encoding (`build/attachment-publication-final.log`).

The native publisher also passes against a real loopback Go API and PostgreSQL
with two independent users (`build/attachment-publication-api-verified.log`). For
both provider histories, the test publishes parent and child attachments above
2 MiB, loses an upload response and a transcript response after the API commits,
then verifies exact bytes through the teammate's login. Unsharing denies the
teammate further reads. Sources are synthetic; these tests do not establish live
provider or two-Mac acceptance.

Still required: native attachment download/preview, orphan reclamation, saved
history bytes and destination installation in both transfer directions. Server
and native transfer guards remain until installation can preserve the bytes.
Shared skills, Git publication and the other V1 acceptance/release gates remain
open. Computer use is responding again; the running review build's footer was
visually inspected, but the proposed sidebar redesign has not been applied.
There is no new release or cloud deployment. Memory/Cortex remains excluded.

### Native attachment reader checkpoint — October 22

The native reader verifies Camp origin/user, parent or child, message, pinned
transcript revision, current permission revision, descriptor, byte count and hash.
The active Camp connection fences results across cancellation, scope or credential
changes, session permission changes, cache erasure and child-cache invalidation.
No attachment bytes are cached or written to disk by this path.

A dedicated reusable URLSession receives large attachment responses in bounded
chunks. Only the exact attachment POST route has a 23 MiB response allowance;
ordinary JSON responses remain capped at 4 MiB. Declared and streamed oversized
responses are refused, redirects are not followed, and request cancellation
releases its task and buffer. At most two attachment downloads are active.

The native reader and cloud suites pass (`build/attachment-read-native.log`).
Route-boundary and plan-import regression checks pass
(`build/attachment-read-bounds.log`). Native integration against the real local
Go API/PostgreSQL passes for both provider histories (`build/attachment-read-api.log`):
16 MiB parent and child bodies, two independent logins, exact hashes/bytes, lost
publication responses, cache-clear refusal, Camp re-selection and revoked sharing.
The final concurrency, cancellation and same-size corruption checks pass
(`build/attachment-read-final.log`), including refusal of a third active download
before it reaches the network. ShellCheck and the staged secrets scan pass.
These are synthetic provider histories; live provider and two-Mac acceptance
remain open.

Chat preview/download controls, saved-history bytes, orphan reclamation and
attachment installation in both transfer directions are still unfinished.
Transfer guards remain. This is not a release or deployment, and it does not
close the full UI, performance, review or other V1 gates. Memory/Cortex remains
excluded, and Hetzner provisioning still happens with the owner after local
acceptance.

### Native attachment previews and saved copies, October 22

Main and subagent messages share a Quick Look preview with a native Save a copy
picker. The preview verifies bytes before creating a private temporary file.
Closing, replacing or invalidating its selection removes the file; late reads
cannot restore it. Explicitly saved copies are verified separately and survive
preview closure. External URL/path references remain descriptive only.

Native preview tests pass for exact bytes, private permissions, export, replaced
selections, cancellation, close and deallocation (`build/attachment-preview-final.log`).
The initial preview and underlying download suites pass
(`build/attachment-preview-validation.log`). The updated module's conversation
and approval regression suites pass (`build/attachment-preview-ui-build.log`).
Audit assembly and strict bundle verification pass
(`build/attachment-preview-ui-assemble.log`). The first audit assembly correctly
refused the non-private synthetic profile folder; its permissions were corrected
before launch.

Computer use verified document previews for Codex and Claude, a Claude subagent
document, an image, audio controls without autoplay, native save, Escape/close and
an unavailable URL without a preview action. A source edit while the subagent
preview was open dismissed it; filesystem checks confirmed removal of temporary
bytes and preservation of the exact explicitly saved document. These tests used
synthetic profiles. They do not establish live-provider, two-Mac or complete
native UI acceptance.

Attachment transfer installation, orphan reclamation, shared skills, Git
publication and the remaining V1 gates stay open. No release or deployment
occurred; memory/Cortex remains deferred and Hetzner provisioning follows full
local acceptance with the owner.
