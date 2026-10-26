# Model providers

Capybara Camp can run the full Codex harness against OpenAI-compatible model
providers. Each provider becomes its own local Codex profile, shown under its
own name in the sidebar: Venice AI, OpenRouter, Hugging Face, or any custom
endpoint that serves the OpenAI Responses API. Sessions in these profiles use
the same chat, planning, implementation, permissions, approvals, queues and
sharing as an ordinary Codex profile.

This document is the design contract for the helper (`server/internal/localcli`)
and the app (`Sources/`). It records the decisions and the evidence behind them;
research logs are in `build/providers-research/` on the development Mac.

## Requirements

- Codex 0.163 or later. Codex speaks only the Responses API (`wire_api =
  "chat"` is a hard error since 0.163), so every provider must serve
  `POST {base_url}/responses` with SSE streaming and function tools. Venice
  (alpha), OpenRouter and the Hugging Face router (beta) all do. An endpoint
  that only offers Chat Completions is refused with a clear message when the
  profile is saved.
- An API key for the provider. Hugging Face tokens need the "Make calls to
  Inference Providers" permission. A custom endpoint on this Mac may run
  without a key.

## Presets

| Preset | Provider id | Base URL | Model filter | Extra |
| --- | --- | --- | --- | --- |
| Venice AI | `venice` | `https://api.venice.ai/api/v1` | `model_spec.capabilities.supportsFunctionCalling`, excluding `e2ee-*`, offline models and models with a `deprecation` date | Reasoning levels from `reasoningEffortOptions` |
| OpenRouter | `openrouter` | `https://openrouter.ai/api/v1` | `"tools"` in `supported_parameters`, excluding `:batch` variants and `~` aliases | `HTTP-Referer: https://capybaracamp.com`, `X-OpenRouter-Title: Capybara Camp` |
| Hugging Face | `huggingface` | `https://router.huggingface.co/v1` | a live provider with `supports_tools` | `features.view_image=false` (HF rejects array tool outputs) |
| Custom | `custom-<slug>` | user supplied | `/models` if offered, otherwise models the user types | Optional headers; key optional |

Provider ids are stable for the life of a profile because Codex stores the id
in every thread and refuses to resume a thread whose provider is undefined.
Renaming a profile keeps its id, and its preset can't change. Built-in ids
(`openai`, `ollama`, `lmstudio`, `amazon-bedrock*`) are never used.

A custom base URL must use HTTPS, or plain HTTP to `localhost`, `127.0.0.1` or
`::1`, so a key never crosses the network unencrypted. Custom headers are
stored in plain text in `camp-provider.json` and `config.toml`, where
model-run commands and backups can read them, so Camp refuses any header name
containing `auth`, `key`, `token`, `secret`, `cookie`, `session`, `password`,
`credential` or `signature` (`Authorization`, `X-Api-Key`, `X-Auth-Token`,
`Ocp-Apim-Subscription-Key` and so on) with "Put the API key in the key field,
not a header". It also refuses the transport and `x-codex-*` headers it sets or
strips itself.

## Profiles on disk

Creating a provider profile makes a Codex home named
`~/.codex-<provider id>` (for example `~/.codex-venice` or
`~/.codex-custom-my-lab`), so the existing `.codex*` discovery finds it. Camp
never reuses an existing folder: when the name is taken it adds `-2`, `-3` and
so on. The home is mode 0700, its files 0600, and it contains:

- `sessions/`, so `detectProvider` reports Codex before the first turn
- `camp-provider.json`, the Camp profile record:
  `{version, preset, name, provider_id, base_url, headers, key_account, models_updated_at}`.
  `version` is 1 and `models_updated_at` is an RFC 3339 time. `key_account`
  is `<provider_id>@<home>`, and for Custom `<provider_id>@<home>#<digest>`,
  where the digest is the first 12 hex digits of the SHA-256 of `base_url` (see
  Keys). For presets the helper takes the base URL and headers from its preset
  table, never from the file, and a record that doesn't match is reported as
  damaged.
- `camp-models.json`, the curated model catalog in Codex `ModelInfo` format.
  Its first entry is the profile's default model.
- `config.toml`, written only by Camp for Camp-created homes, with the default
  model, the compatibility settings below and the provider block (no key). The
  file starts with `# Written by Capybara Camp`. The block's `env_key` is
  `VENICE_API_KEY`, `OPENROUTER_API_KEY`, `HF_TOKEN` or
  `CAMP_PROVIDER_API_KEY`, so a user can resume a session in Terminal with
  their own key in the environment. The catalog path is not in this file; Camp
  passes it at launch, so the config still loads after the profile is removed.

Camp never writes to imported profiles. `camp-provider.json` is what marks a
home as Camp-managed, and Camp writes it first when it creates a home. Camp
only manages homes directly inside the signed-in user's home folder, and a
development helper only inside its fixture root. The sidebar and session cards
show the profile's `name` in place of the folder name, and the provider mark
stays Codex with the provider's name beside it. The session provider stays
`"Codex"` everywhere in the helper, the app and the server: it names the
harness, not the model vendor.

Removing a profile unregisters it: the helper deletes `camp-provider.json` and
`camp-models.json` and keeps the home, its sessions and `config.toml`, so the
sessions stay readable in Camp and resumable in Terminal with the user's own
key. Camp no longer runs them: a conversation in a home whose `config.toml`
starts with Camp's header but has no record is refused with "This model
provider was removed, so its sessions can't run in Camp. Add the provider again
to start new sessions", and every launch in such a home still drops the
ambient provider keys listed under Keys. Adding the provider again creates a
new home (`~/.codex-venice-2`), because Camp never reuses a folder.

A record Camp can't use (unreadable, unknown fields, a preset endpoint that
doesn't match the preset table, or a `key_account` that doesn't match) makes
the profile damaged. Discovery shows the folder name and no backend, launches
fail with "This provider profile is damaged. Remove it in Model providers and
add it again", and Model providers lists the home with that problem and a
Remove button. `provider-remove` accepts a damaged home, since its
`camp-provider.json` still marks it as Camp's.

## Keys

Keys live in the login Keychain as generic passwords, service
`com.capybaracamp.model-providers`, account `key_account`, never synchronized.
The login keychain ignores accessibility classes, so the item's protection is
its ACL, which names the app. The app writes and reads them; the helper never
touches the Keychain and nothing writes a key to disk.

The key is bound to its account. Any process of the same user can rewrite
`camp-provider.json`, but none can read the Keychain item, so the helper
checks every key against the record it is about to use: a `conversation`
request carries `providerKeyAccount` and the provider actions carry
`key_account`, naming the account the app read the key from. When that isn't
the record's `key_account`, the helper refuses with "This provider profile
changed. Open Model providers to check it". This matters for keys the app
reads from saved state, such as a plan's planner session. A Custom account
includes a digest of the base URL, so a record rewritten to point somewhere
else names an account with no key in it, and a new URL saved in Model
providers moves the profile to a new account; the app then deletes the old
item and saves a key given with the change under the new one. When Model
providers lists profiles, the app deletes items whose home has no
`camp-provider.json` any more, or whose listed profile now uses another
account. A home with a record the helper can't list (damaged, or outside a
development fixture) keeps its key.

Environment variables are not safe for keys. Any process of the same user,
including a command the model runs inside Codex's sandbox, can read another
process's exec environment through `sysctl(KERN_PROCARGS2)`, and Codex passes
its environment to tool shells unless told otherwise. So the key never enters
an environment:

1. The app reads the key from the Keychain and puts it in the JSON request it
   writes to the helper's stdin (as it already does for prompts).
2. The helper starts a loopback proxy on `127.0.0.1:<random port>` for the life
   of that launch and generates a random per-launch bearer.
3. Codex gets `base_url=http://127.0.0.1:<port>/v1` and
   `env_key=CAMP_PROVIDER_TOKEN`, holding only the per-launch bearer, and
   `shell_environment_policy.exclude=["CAMP_PROVIDER_TOKEN"]`.
4. The proxy accepts only that bearer and only `POST /v1/responses` and
   `GET /v1/models`. It forwards just the `Accept`, `Content-Type` and
   `originator` request headers, sends `User-Agent: capybara_camp` in place
   of Codex's (which names the macOS version), adds the real `Authorization`
   header and the preset's headers, and removes the `client_metadata` body
   field and an empty `reasoning` object (Codex sends `"reasoning":{}` for
   models without effort levels, and Hugging Face turns it into a default
   effort some models reject). Codex's `x-codex-*` installation and turn
   headers, `session-id`, `thread-id` and request ids never leave the Mac as
   headers; the thread id does reach the provider as the body's
   `prompt_cache_key`, which OpenRouter and others use for prompt caching.
5. The proxy streams the response back unbuffered and passes provider statuses
   and errors through, with the key replaced by `[key]` wherever the provider
   echoes it, so an echoed key never reaches Codex's logs, rollouts or Camp's
   messages. The redactor holds back only a tail that could start the key, so
   no complete SSE event waits. It drops the provider's `Content-Length`,
   answers a compressed reply with 502 and `X-Camp-Proxy-Error: encoding` (it
   asks for `identity`), answers any provider redirect with 502 and
   `X-Camp-Proxy-Error: redirect` (Codex would otherwise replay the request to
   the new host itself, outside the proxy), and closes with the launch. When it
   can't reach the provider it answers 502 with `X-Camp-Proxy-Error:
   unreachable`. The connection check's own client never follows a redirect
   either.

A tool command can still read the per-launch bearer while the turn runs, but it
stops working when the launch ends and it can only reach the configured
provider. The helper also removes `CAMP_PROVIDER_TOKEN` from every launch's
inherited environment, and `VENICE_API_KEY`, `OPENROUTER_API_KEY`, `HF_TOKEN`,
`HUGGING_FACE_HUB_TOKEN` and `CAMP_PROVIDER_API_KEY` from launches in a
provider profile or in a home whose `config.toml` Camp wrote.

## Launch settings

Every launch of a provider profile (chat, planning, implementation, and the
permissions probe) adds:

```
-c model_providers.<id>={name="<id>",base_url="http://127.0.0.1:<port>/v1",env_key="CAMP_PROVIDER_TOKEN",request_max_retries=4,stream_max_retries=5}
-c model_provider="<id>"
-c model_catalog_json="<home>/camp-models.json"
-c model_reasoning_summary="none"
-c web_search="disabled"
-c features.multi_agent=false -c features.multi_agent_v2=false
-c features.plugins=false -c features.remote_plugin=false -c features.apps=false
-c features.skill_search=false -c features.tool_suggest=false
-c check_for_update_on_startup=false -c analytics.enabled=false
-c shell_environment_policy.exclude=["CAMP_PROVIDER_TOKEN"]
```

Hugging Face adds `features.view_image=false`. Codex's provider `name` is the
provider id, here and in `config.toml`, never the user's label: Codex switches
to OpenAI's remote compaction for a provider named `azure` (any case) or
`OpenAI`, which these endpoints can't serve. The permissions probe, which
makes no model request, uses the upstream base URL and no proxy, and its
environment has no `CAMP_PROVIDER_TOKEN`. The execution fingerprint includes
these settings in their upstream form, so a changed provider definition counts
as a changed execution context; the per-launch port does not. Nor does the
top-level `model` line of a provider profile's `config.toml`: Camp names the
model on every launch, so a new default from Model providers or a rename
leaves an approval alone, while any other change to the file resets it.

Codex does not restore a thread's model on resume and silently falls back to an
OpenAI model, so for provider profiles the helper always sends `model` (the
requested model, then the session's model, then the profile default). It sends
`model`, `modelProvider` and `config.model_providers.<id>` on `thread/start` and
`thread/resume`, and `model` on `turn/start`, whose parameters in 0.163 have no
provider or config fields.

Codex keeps `thread/start`'s developer instructions in the thread for good, so
a new session's first chat turn sends none, for every Codex profile: a
chat-only line there would follow every later implementation turn. The chat
turn's disabled shell tools and read-only sandbox keep it chat only.

Codex sends Camp's context tools as one `namespace` tool, which Hugging Face
rejects and Venice can't call, so provider profiles take no attached sessions:
the helper refuses a conversation with context or history for them with
"Attached sessions don't work with model provider profiles yet. Remove them and
send again", and the app hides "@ Context" for these sessions, refuses a send
with attached sessions, and refuses a plan with sources for a provider
planner.

The `auto_review` approval reviewer asks the provider for an OpenAI model, so
it is not offered for provider profiles: the permission catalog lists only
`user`, and the helper refuses `auto_review` for these profiles in
conversations and execution contexts.

Before every provider launch, probe, save and check, the helper runs
`codex --version` and refuses anything older than 0.163 with "Model provider
profiles need Codex 0.163 or later. This Mac has Codex <version>".

## Model catalog

Codex's own model list is the bundled OpenAI catalog unless a catalog is
supplied, and Camp's picker reads `models_cache.json`, which provider profiles
never get. Camp therefore writes `camp-models.json` and passes it with
`model_catalog_json` (read at startup, so a refreshed file applies on the next
turn). The picker reads the same file for Camp-managed profiles.

The helper builds the catalog from the provider's `/models` list:

- Keep every tool-capable model (preset filter above) as a candidate, best
  first: the provider's own coding pick (Venice `default_code`), then its
  tool-calling pick (Venice `function_calling_default`), then coding models
  with reasoning levels, other coding models, everything else, and last
  OpenRouter `:free` variants and routers (`openrouter/*` or a negative
  price). Within a rank the provider's own order stands, which on OpenRouter is
  newest first. The user searches the full list and keeps up to 40 models in
  their order; a new profile starts with the first 8 candidates. A preset only
  accepts models it lists. A custom endpoint also takes typed model IDs, which
  get no reasoning levels and a 131,072-token context window.
- Each entry is a full `ModelInfo`: `shell_type: "unified_exec"`,
  `apply_patch_tool_type: null`, `use_responses_lite: false`,
  `supports_reasoning_summary_parameter: false`,
  `default_reasoning_summary: "none"`, `web_search_tool_type: "text"`,
  `include_apps_usage_instructions: false`,
  `truncation_policy: {mode: "bytes", limit: 10000}`, context window from the
  provider, input modalities from the vision flags (text only on Hugging Face),
  reasoning levels only where the provider lists them (Venice
  `reasoningEffortOptions`, OpenRouter `reasoning.supported_efforts` or `low`,
  `medium`, `high` when it lists `reasoning`, Hugging Face `low`, `medium`,
  `high` for known reasoning families), a default level of `medium`, then
  `high`, then `low`, and `base_instructions` from Codex's generic prompt,
  which ships with the helper under the Apache-2.0 licence
  (`THIRD_PARTY_NOTICES.md`).
- File edits work without the `apply_patch` tool: the prompt teaches the
  shell form, and Codex intercepts `apply_patch` heredocs run through
  `exec_command`.

## Creating a profile and a session

Manage sources has a Model providers tab, which the sidebar's + menu ("Add a
model provider…"), the New session sheet's Profile menu and onboarding's "Use
your own model key" also open. Adding a provider asks for the preset, the key
(with a "Get a key" link to the provider's key page), an optional name, and for
Custom the base URL, headers (one `Name: value` per line) and an optional model
ID. Saving runs a check through the helper: list models, then send one tiny
streaming Responses request with a function tool through the same proxy a
launch uses. Failures map to plain messages:

| Provider says | Code | Camp shows |
| --- | --- | --- |
| 401 or 403 | `key_refused` | The key was refused. Check it in the provider's dashboard |
| Hugging Face 403 mentioning Inference Providers (HF sends it as HTTP 200 plus `response.failed`) | `inference_scope` | This token can't call Inference Providers. Create a token with that permission |
| 402 | `no_credit` | The provider account is out of credit or over its spend limit |
| 404 or 405 on `/responses` | `no_responses_api` | This endpoint doesn't support the Responses API, which Codex needs |
| connection error | `unreachable` | Camp couldn't reach the endpoint |
| a redirect | `redirect` | The endpoint redirected Camp's request. Enter the URL it redirects to |
| no tool-capable models | `no_models` | The provider lists no models that can call tools |
| custom endpoint without a model list or typed model | `model_required` | Enter a model ID to check this endpoint |
| a model list Camp can't read | `invalid_models` | The endpoint answered, but Camp couldn't read its model list |
| a reply that isn't an SSE stream, or a compressed one | `invalid_response` | The endpoint answered, but not with a streaming reply Codex can read |
| no reply within 90 seconds | `timeout` | The endpoint took too long to answer a short test request |
| anything else | `provider_error` | The provider returned an error (HTTP <status>), with the provider's own message, minus the key, as `detail` |

The first three show an "Open <Provider> dashboard" link for presets. When
Codex is missing the helper says "Install Codex 0.163 or later to use model
providers", and an old Codex gets the version message under Launch settings;
both show a "Set up Codex" link.

The app runs `provider-check` and then `provider-save`, starting a new profile
with the first 8 candidates. Progress, errors and notices show inside the card
or form that started them; a new profile's notice reads "<Name> is ready with
8 models" with a New session button. The key goes into the Keychain item named
by `key_account`. Each card has Choose models, Refresh models, Add key or
Replace key, Edit, New session and Remove. Edit renames a profile, and for
Custom changes the base URL and headers; a new URL needs the key again when
the profile has one, because it moves the profile to a new Keychain account.
Remove asks first: "Camp deletes its key from the Keychain. Its sessions stay
in <folder> and you can still read them, but they can't run again in Camp.
Adding <Provider> again creates a new profile." It deletes the item after
`provider-remove`.

Every launch path reads the key just before writing the helper's stdin. When a
preset profile has no key, the turn doesn't start and Camp shows "<Provider>
needs an API key" with an "Add key" button that opens the key form. These
profiles have no speed tiers, so the model controls hide Speed, and Effort for
models without reasoning levels. Run on isn't offered because cloud runners
can't use them.

Camp can start a new session in any Codex profile, including provider
profiles, from the header's New session button (⌘N), a profile's context menu
or the empty chat. The sheet asks for the profile ("Codex · ~/.codex" for an
ordinary profile, the name for a provider profile), the model, the project
folder, the first message and what Codex can do:

- Chat only: the first turn runs as a chat preview, and Permissions can allow
  more later.
- Can edit this folder: the app reads the execution context for
  `{sandbox: workspace-write, approval: on-request, reviewer: user}` as
  Permissions does, starts the first turn in implementation mode with it, and
  saves it as the session's permission grant once Codex creates the thread, so
  later turns keep that access.

The sheet finds a missing key when the profile is chosen and disables Start
with an "Add key" button; after the key is saved Camp reopens the sheet with
what the user wrote. Start is also off, with a reason, when a provider profile
has no models; until the next scan brings its catalog the Model menu lists the
models Model providers saved. Cancel stops a start that hasn't reached Codex's
thread yet; a thread Codex already created stays on the board, stopped, and
doesn't open. A busy profile, Camp's limit of 4 turns and a running plan each
get their own message. The session appears in the board like any other.

## Collaboration

Shared sessions from a provider profile appear to teammates as Codex sessions
with their model names. A teammate's request would run on the owner's Mac with
the owner's paid key, so provider profiles do not accept teammates' requests;
the share sheet says so. The app marks such a turn with `teammateRequest` and
the helper refuses it.

## Helper contract

Every provider action reads one JSON object from stdin, rejects unknown
fields, and prints one JSON value. Failures print
`{"type":"error","message":"..."}` and exit 1, as for other helper actions.
Keys travel only in the `key` field and are never stored or echoed. `profile`
is always the absolute home path. Provider action objects use the same
snake_case names as `camp-provider.json`.

`ProviderModel` is
`{id, label, description?, efforts: [string], default_effort?, context_window, vision, coding}`.
`coding` only ranks candidates and is always false for saved models.

`ProviderProfile` is
`{profile, source_id, preset, name, provider_id, base_url, headers, key_account, key_required, models_updated_at, default_model, models: [ProviderModel], problem?}`.
`problem` is set, with only `profile`, `source_id` and `name` (the folder
name) filled in, for a damaged home; removing it is its only action.

`ProviderCheck` is
`{ok, code, message, detail?, step?, status?, model?, candidates: [ProviderModel]}`.
`code` is `ok` or one of the codes in the table above, `message` is empty when
`ok` is true, `step` is `models` or `responses`, and `candidates` holds every
tool-capable model, best first.

A request that names an existing `profile` and carries a `key` must also carry
`key_account`, the Keychain account the key came from, and fails with "This
provider profile changed. Open Model providers to check it" when it isn't the
profile's current `key_account`.

| Action | Input | Output |
| --- | --- | --- |
| `provider-profiles` | none or `{}` | `{profiles: [ProviderProfile]}` |
| `provider-check` | `{draft: {preset, name?, base_url?, headers?}, key?, model?}` or `{profile, key?, key_account?, model?}` | `ProviderCheck`. A failed check is a result, not an error. `key` is required for presets. The test model is `model`, then the profile default, then the first candidate |
| `provider-save` | create: `{preset, name?, base_url?, headers?, key?, models?: [id]}`; update: `{profile, name?, base_url?, headers?, key?, key_account?, models?}` | `{profile: ProviderProfile, check: ProviderCheck or null}` |
| `provider-models` | `{profile, key?, key_account?, models?: [id]}` | `{profile: ProviderProfile, candidates: [ProviderModel], selected: [id]}` |
| `provider-remove` | `{profile}`, a Camp-managed or damaged home | `{ok: true}` |

`provider-save` runs the check when it creates a profile, when the base URL or
headers change, when a key is given, or when `models` is given, and fails with
the check's `message` if the check fails. A rename alone needs no key and no
check. `name` defaults to the preset name. `provider-models` without `models`
lists candidates; with `models` it saves that selection, rewrites
`config.toml` and returns the new selection.

Discovery adds `backend: {preset, providerID, name, keyAccount}` to a
Camp-managed `Source` and to every `Session` scanned from it, and sets `label`
and `sourceLabel` to the profile name. `provider` stays `"Codex"`.

The `conversation` request gains these fields:

| Field | Meaning |
| --- | --- |
| `providerKey` | The profile's key from the Keychain. Required for presets, optional for Custom, refused for any other profile |
| `providerKeyAccount` | The Keychain account `providerKey` came from, the session backend's `keyAccount`. Required with a key; a different account is refused with "This provider profile changed. Open Model providers to check it" |
| `teammateRequest` | `true` when the turn was claimed from a shared Camp for someone else. Provider profiles refuse it with "This profile uses your own API key, so it doesn't run teammates' requests" |
| `newSession` with an empty `session.sessionID` | Starts a new Codex thread in `session.root` at `session.cwd` (both must exist) with `model` and `prompt`: `thread/start`, then `turn/start`, in chat or, with an approved execution context, implementation mode. A chat turn's `thread/start` carries no developer instructions. Claude still needs a UUID |

For a new session the first event after the provider accepts the thread is
`{"type":"session","sessionID":"<thread id>"}`. The app names the session
`<source id>:<thread id>` itself, so it can select the session before the next
scan finds it. The event carries nothing else because cloud runners and shared
work on a Mac forward it to Camp unchanged, and Camp accepts only that shape.

## Not covered yet

- Cloud runners still run only ChatGPT-backed Codex and Claude accounts.
- Endpoints that only offer Chat Completions need a translator such as LiteLLM.
- A provider profile starts without the user's `~/.codex/AGENTS.md`, rules,
  MCP servers and trusted projects.
- Provider profiles take no attached sessions, because Codex sends Camp's
  context tools as a `namespace` tool. Supporting them would need the proxy to
  flatten the namespace and rewrite tool calls in the stream.
- A removed profile's sessions can't run in Camp again. Adding the provider
  again makes a new folder, so they stay in the old one.
- Codex is version-sensitive here. Camp checks for 0.163 or later and its
  tests drive a real `codex app-server` against a fake Responses server.
