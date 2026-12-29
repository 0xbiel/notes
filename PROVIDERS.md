# Provider integration and UI handoff

Palladium includes native provider setup, provider logos, live model catalogs, favorites, visibility controls, and reasoning selection within its existing preferences layout. The Palladium sidebar, top bar, themes, and navigation retain their own styling.

## Reference reviewed

Read-only T3 Code source checkout: `pingdotgg/t3code`, commit `d6f47ff9725f0902b526f854519cb7e92dcee52f` on October 8, 2026. Relevant source:

- `apps/server/src/textGeneration/CodexTextGeneration.ts`: disposable read-only `codex exec`, structured output.
- `apps/server/src/textGeneration/OpenCodeTextGeneration.ts`: isolated session, deny-all permissions, failure/empty-output handling.
- `apps/server/src/textGeneration/AntigravityTextGeneration.ts`: disposable directory, global-hook/MCP checks, denied filesystem/terminal/permission requests, text-only completion.
- `apps/server/src/provider/antigravityAuthSupport.ts`: native ACP executable, profile and harness environment, existing personal-account authentication.
- `packages/effect-acp/test/fixtures/antigravity-initialize.json`: ACP version and agent identity.

Palladium adapts these transport patterns to Swift; it does not import T3's SDK, UI, account configuration, or credentials. OpenCode retains Palladium's existing CLI adapter and free-router policy rather than adopting T3's SDK transport.

Claude Code and the per-provider options were reviewed against commit `8c777fbfade340f2092c011483c7fb0cde44c675` (October 10, 2026):

- `apps/server/src/textGeneration/ClaudeTextGeneration.ts`: `claude -p` with a JSON schema, no tools, no slash commands, strict MCP configuration.
- `apps/server/src/provider/Drivers/ClaudeHome.ts`: account isolation through `CLAUDE_CONFIG_DIR`, leaving `HOME` and the login Keychain intact.
- `apps/server/src/provider/model-manifest.json` and `ClaudeModelCatalog.ts`: bundled Claude models, reasoning levels, fast mode, and minimum CLI versions.
- `packages/contracts/src/settings.ts` and `providerInstance.ts`: the settings each provider exposes.

## Settings contract for the UI worker

- `AIProviderSettings` holds `selectedProvider` and separate `openCode`, `codexCLI`, `claudeCode`, `antigravity`, and `pi` configurations. `selected` reads or updates the selected configuration; `settings[provider]` does the same for any provider. Settings saved before a provider existed load with that provider's defaults.
- Configuration fields: `executablePath`, `model`, `homePath`, `harnessPath`, `accountSendingAllowed`. Paths are absolute, and models are identifiers, not shell arguments. `default` leaves the account provider's model selection to its runtime.
- Optional fields follow T3 Code's provider settings and are absent until set: `displayName`, `accentColor`, `environment`, `launchArguments`, `shadowHomePath` (Codex), `autoCompactWindow` (Claude), and `authMethod`, `gcpProject`, `gcpLocation` (Antigravity). Pi uses `homePath` as `PI_CODING_AGENT_DIR` for another account or config directory.
- `AIController.providerSettings` exposes the local settings. Save through `saveProviderSettings(_:)`, which validates and refuses changes during a running request. Persistence is workspace-local `session-storage/ai-provider-settings.json` with no credential fields.
- `AIController.modelCatalogs` shares catalogs across selectors and preferences. Last successful metadata persists in `session-storage/ai-model-catalogs.json` and appears immediately after reopening or relaunching. Catalogs refresh after one hour; concurrent requests share a fetch, failures retain the last catalog with a five-minute retry delay, and the installation check forces a refresh. Provider executable, home and harness paths identify matching catalogs; changing the model or reasoning does not invalidate them. Disabled providers are not fetched.
- `NotesProviderTransport.diagnose(_:)` is asynchronous and prepares missing managed runtimes before checking: effective-config verification for OpenCode, version/help for Codex, ACP initialize for Antigravity. It does not authenticate, send a prompt, or open a browser. A passing diagnostic does not prove login, quota, model availability, or generation.
- All providers default to enabled in new settings and can be disabled individually in Providers. Existing saved opt-outs are preserved. `accountSendingAllowed` gates every provider, including OpenCode; current settings are checked before queued sends. Account providers retain their own pricing and retention terms.
- Each queued batch persists its configuration and model. Later settings changes cannot redirect it; old batches without a configuration still use the OpenCode route. Review/apply/undo remains unchanged.
- Default discovery checks Palladium-managed binaries and standard executable paths, excluding T3 paths. Missing managed runtimes are installed automatically; manually configured paths remain unchanged. See Standalone provider setup below.

## Notebook command tools and continued tasks

Notebook chat exposes an app-managed `commands` tool to every text provider. The provider returns structured shell requests; Palladium runs them with `/bin/zsh -f -c` in the notebook directory (or the requested working directory), then returns combined stdout/stderr, exit status and errors in `commandResults`. Nonzero exits are preserved for the assistant to inspect. Commands can access the filesystem and network with the app user's permissions. Provider-native shell tools remain disabled; their transport restrictions below do not disable this app-managed tool.

General preferences apply to notebook actions: **Supervised** asks before commands and file changes, **Auto-accept edits** approves file changes and asks before commands, **Auto** also approves exact routine inspections (`pwd`, `/bin/pwd`, `/bin/ls`, `/bin/ls -la`), and **Full access** runs commands and applies file changes without prompts. Queue entries snapshot their policy and also obey the current policy; raising permissions does not silently escalate queued work. Approval cards show the command, directory or proposed file contents and offer Allow once/Deny. Cancellation dismisses pending approval and stops an active command. Commands have a configurable timeout capped at ten minutes and bounded output; they are noninteractive. Command changes are direct filesystem writes and are not included in note undo checkpoints. Unsaved notebook drafts are checkpointed before launching a command, and newly typed drafts are preserved when command changes reload.

Responses include `pendingTasks`. After applying and recording one batch, the controller updates source snapshots and automatically requests the remaining work in the same run. Multi-topic requests must complete every requested topic without requiring another user prompt. The assistant can alternate reads, commands, web actions, and saved edit batches; commands cannot be combined with other action types in one response. New native sessions use a versioned tool-protocol fingerprint so old tool-less sessions cannot retain stale capability instructions.

## Transport boundaries

OpenCode checks the required JSON run flags and its effective model, permissions, MCP, plugins, auxiliary agents, and privacy/price policy before sending. Managed updates are checked by their capabilities rather than an exact-version allowlist. Real-note requests require no training, ZDR, and zero prices; only the exact invented demo permits retention. No policy is relaxed to make a request pass.

Claude Code runs `claude -p --safe-mode` in a private empty directory with stream-JSON output and the request's JSON schema. Customizations, hooks, skills, slash commands, MCP servers and session persistence are disabled, and no file or command tools are offered; notebook requests with web access add only Claude's web search. The session's first event must list no other tool and no MCP server, or nothing is accepted. Any other tool call, an error result, or a missing structured result rejects the response. The account is whatever Claude Code is signed in to, in the configured `CLAUDE_CONFIG_DIR` when one is set. Image attachments are sent as stream-JSON input.

Claude Code has no model-list command. `ClaudeModel` bundles the catalog from T3 Code's manifest and shows a model once the installed CLI reaches its minimum version. The Ultracode and Ultrathink levels are omitted: one orchestrates sub-agents and the other is a prompt keyword, and neither applies to a tool-less JSON request. Haiku 4.5's thinking switch and the 4.6 context-window choice are not exposed; those models use their catalog defaults.

Codex uses ephemeral JSON execution in a private empty directory, disables ambient configuration/rules, project instructions, bundled skill instructions, web search, MCP and tool features, and supplies the existing note-proposal response schema. Unexpected tool items, provider errors, or incomplete responses are rejected.

Antigravity uses native ACP, not the desktop GUI executable. It checks global hooks/MCP, disables client filesystem/terminal capabilities, denies server tool/permission requests, and requires an end-turn text result matching the batch schema. Helper cancellation and a 90-second timeout terminate the isolated process group when available, with forced termination fallback. ACP exit synchronization avoids Foundation's cross-thread `waitUntilExit` hang.

Pi follows T3 Code's RPC integration (`PiAdapter`): a short-lived `pi --mode rpc --no-session` process runs in a private empty directory. Palladium enforces `--no-tools`, `--no-mcp`, `--no-skills`, `--no-prompt-templates`, `--no-context-files` and `--no-approve`, disables automatic compaction, denies extension UI dialogs, rejects tool events, and controls the model and thinking level over RPC. User-level Pi configuration and extensions remain available so existing `pi` sign-in and provider extensions (such as the OpenCode Console provider) keep working; project-local configuration is never trusted. Model discovery asks `get_state` and `get_available_models` in an offline RPC process, mapping `provider/model` slugs, reasoning levels from `thinkingLevelMap`, and per-million prices into the catalog. Image attachments are sent as base64 RPC prompt blocks. Launch arguments accept only `--no-extensions`, `--no-themes`, `--offline` and `--verbose`; Palladium manages the model, reasoning, tools, sessions and RPC format.

Selected spans plus bounded note context are sent; audio and full local note snapshots are not. Proposals default to review before application. General preferences can authorize additions only or additions/corrections/retractions in the linked note. Unknown or legacy permissions remain review-only; each queued batch snapshots its permission and also obeys the current, potentially more restrictive permission. Uncertain proposals, ASR overlaps, dirty drafts and stale notes are not automatically applied. Automatic changes use the existing journal and undo history. Account results have unknown cost (`reportedCost == nil`), not an invented zero price.

## Provider options

Providers keeps the provider list on the left and independently scrolling settings on the right. The selected provider's header shows its version, status and enable switch. Narrow panes use an icon rail with provider names in tooltips. Switching providers returns the settings pane to its top. The editor follows T3 Code's provider settings:

| Provider | Options |
| --- | --- |
| All | Display name, color, enabled, environment variables, custom models (not OpenCode, whose model is fixed), favorites, visibility and order |
| Codex | Binary path, `CODEX_HOME` path, shadow home path, launch arguments |
| Claude | Binary path, `CLAUDE_CONFIG_DIR` path, auto-compact after, launch arguments |
| Antigravity | Sign-in method, API key, GCP project, GCP location, binary path, plus Palladium's profile folder and `localharness_external` |
| OpenCode | Binary path, plus Palladium's retention switch |
| Pi | Binary path, `PI_CODING_AGENT_DIR` path, launch arguments (`--no-extensions`, `--no-themes`, `--offline`, `--verbose`) |

Differences from T3 Code, each deliberate:

- OpenCode has no server URL or password. Palladium verifies the effective configuration of a CLI it starts itself; an external server could not be verified.
- Sensitive values (environment variables marked sensitive, the Antigravity API key) are stored in macOS Keychain under `Palladium.Providers`. Settings and queued batches hold the variable name only, and a request fails with a clear message when its secret is missing.
- Launch arguments precede Palladium's own options, and options Palladium manages are refused when saving: for Claude the model, tools, permissions, MCP, directories, system prompt and output format; for Codex anything other than `--config`, `--enable`, `--disable` and `--strict-config`, and those when they target a managed key or a disabled feature; for Pi only the four non-isolation flags listed above.
- Instance variables are applied before the variables a transport enforces, so an account directory or isolation setting cannot be overridden from the environment list.
- The Codex shadow home is where `auth.json` is read from; Palladium's requests do not share session state with `CODEX_HOME`.
- Antigravity's Google-account method leaves the profile untouched. Another method writes `antigravity-acp/settings.json` in the profile, as T3 Code does, because the agent reads the method and GCP target from it. These methods are ported without a live account to verify them.
- There is one instance per provider. Display name and color are in place for when several instances of one provider are supported.

## zen-ui integration status

The prepared UI and provider work are committed together through a merge of both branch histories. Provider preferences extend the prepared settings layout. Codex includes `gpt-6.1-sol` with the same reasoning levels as `gpt-6-sol`.

## Verification boundaries

Installed-runtime diagnostics pass for OpenCode 1.18.35, Codex CLI 0.156.1, and Antigravity ACP `agy_acp_server_1.1.1`. Claude Code 2.1.296 passed the opt-in live test (`NOTES_LIVE_CLAUDE_TEST=1`): the connection probe and a notebook reply with Haiku 5.5. A mock CLI covers batches, notebook replies, image input, web-search progress, rejected tools, ambient sessions and account errors. Mock ACP and Codex-event tests verify protocol/response handling, rejected tools, cancellation and note preservation. Controller tests verify settings reload, consent before enqueue, and saved-batch isolation.

The OpenCode 1.18.35 live invented canaries reached sending but failed with incomplete output and a 90-second timeout. Successful live generation on this version is not established. Historical account-generation results and current merge validation are distinguished in `TEST_RESULTS.md`. See `TESTING.md` and `TEST_RESULTS.md` for transcription and notebook coverage.

Codex fast mode is an optional persisted `fastMode` setting (missing values retain the previous behavior). Preferences exposes the toggle with a credit-usage disclosure. Enabled requests pass `service_tier="fast"` explicitly because ambient user configuration is ignored. Model reasoning effort remains a separate setting. Reference: https://developers.openai.com/codex/config-reference (`service_tier`).

General preferences includes a compact model popover based on the supplied visual reference: provider icon rail, searchable model names with provider subtitles, favorites across providers, and selected-row highlighting. Thinking levels come from the Codex catalog; fast mode is shown only for models advertising it through `serviceTiers` or `additionalSpeedTiers`. Switching models clears the previous model's reasoning and fast overrides. The Providers section remains available for installation details, provider enablement, custom models and catalog management. Valid settings changes save automatically; browsing a provider filter alone does not switch the active provider.

General's **Test connection** sends a fixed 46-byte connection prompt and requires only `{"ok":true}` through the draft provider/model/reasoning/speed configuration. It uses a disposable workspace without creating notes or an outbox. Codex uses minimal probe instructions and skips the separate version/help calls; tool rejection and completion validation remain enabled. It never reads user notes, applies proposals, persists sending consent or activates automatic sending. OpenRouter retains its existing synthetic privacy/zero-price checks. Results are tied to the tested configuration and disappear when it changes. Cancellation and provider errors are surfaced. Installation/catalog refresh remains a separate read-only check.

Thinking, speed, editing autonomy and language use the same compact titled popover with selected/hovered rows. The reasoning Default badge comes from the model catalog's `defaultReasoningEffort`, rather than a hardcoded assumption.

## Text notebook requests

`NotesProviderTransport.sendNotebook` uses the existing selected account and a separate `NotebookTextRequest` / `NotebookAssistantResponse` protocol. Document read requests are structured data processed by Palladium. Notebook Codex requests use the connected harness with live web search enabled; shell execution, direct filesystem writes and MCP tools remain disabled. Notebook Claude requests add Claude's web search under the same limits. Other providers retain their own available source capabilities. Only notebook-relative paths and selected text context are sent. The local controller enforces notebook ownership, loaded-file anchors, cancellation, and unchanged draft/disk snapshots before committing.

Codex and Claude receive the notebook JSON output schema. Antigravity uses its existing isolated text generation connection. Pi receives the schema in its system prompt over the isolated RPC transport. OpenCode verifies a notebook-specific system prompt without an application-defined token ceiling while retaining its existing privacy/zero-price policy. The transcription prompt, schema and output ceiling remain separate. Successful text edits produce one local checkpoint; provider errors never trigger account or model fallback.

Notebook response validation reports the exact rejected field/count or incompatible action combination instead of a generic invalid-response message. Notebook responses, edits, reads, generated files and quiz content have no application-imposed count or text-size caps. Action sequencing, valid JSON and filesystem safety remain enforced; providers still have their own context and generation constraints. JSON and protocol-validation failures permit one automatic corrective generation with the same provider/model and the precise violation; no rejected edits are applied. A second failure displays its local diagnostic ID, or explicitly reports that the diagnostic could not be saved.

Rejected responses record metadata only in the workspace's `session-storage/diagnostics/notebook-responses.json`: timestamp, provider, notebook/request IDs, attempt, rejection code, byte count, SHA-256 digest, action counts, violated limits and JSON decoding field path. The log does **not** store prompts, response text, filenames, replacement content, credentials, environment values or provider stderr, and is not sent to providers. It retains at most 100 records and 128 KiB, with owner-only directory/file permissions (0700/0600) and normal workspace link/containment checks. The directory may be deleted locally to clear diagnostics; diagnostics failures never allow an invalid response to pass validation. Usage accounting remains separate and includes rejected generations and retries.

## Standalone provider setup

Palladium discovers normal PATH, `~/.local/bin`, Homebrew, and its own managed
installations. It does not discover T3 tools or profiles. A manually entered
absolute path may still point to a T3 binary.

Missing managed Codex, Claude Code, OpenCode, and Pi installations are prepared on
first use, under `~/Library/Application Support/Palladium/Providers`. Palladium
downloads a private Node LTS runtime from nodejs.org, verifies its SHA-256 against
the published checksum list, and installs the provider's published npm package.
Provider sign-in is still required; automatic setup does not create accounts.
Antigravity ACP currently requires a manually supplied executable and profile.

Preferences → Providers → Runtime offers **Check for updates** and
**Install / Update**. Updates use a staged installation and atomically switch the
managed executable after version validation. Existing releases stay available
for processes already running. Manual binaries are never modified; **Use
Palladium installation** explicitly switches to a separate managed installation.

Codex helpers import only model and connection configuration from CODEX_HOME's
`config.toml`, including `model_provider`, `model_providers.*`, and proxy base
URLs. This preserves CLIProxy connections while excluding tools, hooks and user
instructions. Account authentication comes from the selected account home;
proxy environment keys can be entered as sensitive provider environment values
in Preferences (stored in Keychain). Connection settings follow the official
[Codex advanced configuration](https://developers.openai.com/codex/config-advanced/).

The Providers page keeps setup in a visible installation panel above models.
It distinguishes managed and custom installations, shows installed/latest versions,
and reports download bytes, installation and verification stages. Setup and update
checks can be cancelled; failures keep a retry action. Operations and results stay
with their provider when browsing another provider, and changing the executable
clears stale version results. Existing account paths survive installation detection.
Account paths, environment variables, and name/color customization are expandable.
Opening this page does not silently download missing providers; use Download &
install, or let first use of the provider prepare its managed runtime.

## CLIProxyAPI account limits

Usage → Limits recognizes the standard local CLIProxyAPI connection and reads
`http://127.0.0.1:8318/api/state` instead of the native subscription-usage RPC.
Custom dashboards can be set under Providers → Account & advanced settings →
CLIProxyAPI dashboard. Root URLs resolve to `/api/state`; full endpoint URLs are
also accepted. HTTP is limited to loopback hosts; remote dashboards require HTTPS.

Each account keeps its own plan, remaining percentages, reset times and quota
check time. Duration determines whether a window is session, weekly or monthly;
percentages from different accounts are never added together. Paused, unavailable,
missing and stale snapshots are identified. Cached data older than ten minutes,
quota-probe failures, and disconnected dashboards are marked as potentially stale.
Email addresses are masked in the account labels. This is a read-only dashboard
request: Palladium does not read proxy credentials or change routing priorities.

Antigravity detection uses an existing executable or the ACP server next to an
explicitly configured `localharness_external`. It preserves the selected profile
and does not scan T3 directories. Older settings with a nonexistent Palladium
managed ACP path are repaired from that configured harness on load. Detection
never replaces an executable with a nonexistent default path.

## Native compaction and persistent boundaries

Compaction behavior was checked against `pingdotgg/t3code` commit `58e60bf5e808fc226d9b769d66d1ea9fec014d23` (October 29, 2026):

- [Codex adapter](https://github.com/pingdotgg/t3code/blob/58e60bf5e808fc226d9b769d66d1ea9fec014d23/apps/server/src/orchestration-v2/Adapters/CodexAdapterV2.ts#L6868) calls `thread/compact/start` on the existing native thread.
- [Claude adapter](https://github.com/pingdotgg/t3code/blob/58e60bf5e808fc226d9b769d66d1ea9fec014d23/apps/server/src/orchestration-v2/Adapters/ClaudeAdapterV2.ts#L10832) sends `/compact` to the existing session.
- [OpenCode adapter](https://github.com/pingdotgg/t3code/blob/58e60bf5e808fc226d9b769d66d1ea9fec014d23/packages/provider-opencode/src/server/v2/adapter.ts#L3287) calls its native `session.compact` endpoint; Palladium's current OpenCode CLI adapter does not use this persistent server API.

Palladium uses native compaction for Codex and Claude, with provider confirmation before recording success. Native sessions bootstrap from the complete conversation, not a locally selected history budget, then send only new turns and changed sources. Successful manual compaction marks existing local transcript messages as already represented by the provider's replacement context, preventing verbose app receipts from refilling it. The complete transcript stays available in the UI and through explicit history retrieval.

OpenCode and Antigravity retain the local 8 KB history-budget fallback until their adapters support persistent native compaction. This fallback preserves saved messages and reports local history compaction separately. Successful manual or automatic native compaction and local fallback compaction write a persistent boundary into the chat. Boundaries remain visible after subsequent messages and app restart, while being excluded from model context and turn navigation. Failure/cancellation does not write a success boundary. Queued prompts wait for native compaction to finish.
