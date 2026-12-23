# Kiteon Standard Backend Capability Template & Compatibility Matrix

> **Purpose**: Single authoritative reference for evaluating, documenting, and verifying what any desktop host or local AI coding agent protocol can — and cannot — do when connected to **Kiteon Mobile** through **Kiteon Daemon**.
>
> **Governance**: Governed by [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md) and [docs/PROJECT_PLAN.md](PROJECT_PLAN.md). Changes to tier definitions (L0/L1/L2), grading criteria, or mobile out-of-scope red lines require explicit discussion and maintainer approval first. The interfaces Kiteon calls and their evidence are listed in Section 7 ([ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md)).

---

## 1. How to Read This Matrix

Every backend connector plugged into `Kiteon Daemon` is evaluated across **three standardized parts**:

1. **Part 1 — Continuity Verdict & Protocol Provenance**: Answers the most important daily-use question immediately — *can I work at my desktop, step away to continue the exact same session on my phone, and return to my desktop seamlessly?*
   - **`🔗 Live Desktop Continuity`**: Connects via an official host/desktop protocol to the same live sessions shown on your desktop UI (including bidirectional permission sync).
   - **`🧭 Headless Local Host`**: Orchestrates official local CLI/ACP processes on your exact repository and subscriptions; files and `git` changes stay 100% shared on disk, while the conversation timeline lives in `Kiteon Daemon` rather than a closed-source desktop GUI sidebar.
2. **Part 2 — Tiered Capability Matrix (L0 / L1 / L2)**: Maps every Kiteon cockpit capability to its concrete protocol requirement using **5 strict grades**:
   - **`✅ Native`**: Directly exposed by the target's official protocol with faithful real-time semantics.
   - **`🟡 Emulated`**: Not native to the target protocol, but cleanly and losslessly synthesized in Kiteon's external bridge/adapter layer (e.g., process-local monotonic `seq` + `syncEpoch`, or mapping mobile delete to reversible desktop archive).
   - **`⚠️ Partial`**: Covers only a documented subset (e.g., same-engine model switching without cross-provider switching, or local activity summary without upstream provider quota windows).
   - **`❌ Unsupported`**: Not exposed by the target's official protocol. Per **Rule 1**, Kiteon never reverse-engineers or injects into hosts to fake support; UI degrades gracefully.
   - **`🔍 Unverified`**: Has not yet passed a Gate 0 real-machine protocol probe. Per **Rule 2**, unverified connectors are never advertised as supported.
3. **Part 3 — Built-in Kiteon Invariants & Mobile Out-of-Scope Red Lines**: Clarifies what every connector gets automatically for free from Kiteon, and what Kiteon Mobile intentionally refuses to add so the app never bloats.

---

## 2. Standard Capability Tiers (Template Definitions)

### Tier L0 — Admission Baseline (Minimal Reliable Loop)
*A backend must satisfy L0 (via `Native` or `Emulated`) to be admitted as a supported Kiteon connector.*

| ID | Capability | Required Protocol / Connector Contract | Default Mobile Degradation if Missing |
| :--- | :--- | :--- | :--- |
| `L0.1` | **Compliant Access & Lifecycle** | Official local/remote protocol (stdio, loopback WS, HTTP/SSE, official SDK), documented by the vendor or recorded in [ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md); clean startup/shutdown with zero reverse engineering or injection. | **Disqualified** (violates Rule 1). |
| `L0.2` | **Session Discovery & CRUD** | `list_threads`, `create_thread`, `rename_thread`, and `delete_thread` (or reversible archive mapped cleanly). | Disqualified unless explicitly marked read-only prototype. |
| `L0.3` | **Core Turn Streaming & Cancel** | `send_prompt` (text), streaming `message_chunk`, deterministic `turn_completed`, and cooperative `cancel_turn`. | Disqualified. |
| `L0.4` | **Reconnect & Lossless Sync** | `subscribe_thread` returning ordered history/delta replay via monotonic `seq` (persisted or bridge-emulated with `syncEpoch`). | Disqualified. |

### Tier L1 — Core Away-from-Desk Coding Experience (5 Pillars)
*Defines whether a backend delivers a true daily-driver coding cockpit rather than a bare chat box.*

| ID | Capability | Required Protocol / Connector Contract | UI Behavior if `Partial` / `Unsupported` |
| :--- | :--- | :--- | :--- |
| `L1.1` | **Live Desktop Continuity** | Shares the exact active conversation timeline and permission state with the user's desktop GUI host (`desk -> mobile -> desk` seamless handoff). | Top badge clearly shows `🧭 Headless Local Host`; files on disk remain shared. |
| `L1.2` | **Process Transparency** | Emits streaming reasoning (`thought_chunk`) and structured tool lifecycle events (`tool_call` / `tool_call_update` with status & output). | Timeline cleanly renders available message/tool frames without broken placeholders. |
| `L1.3` | **Structured Code Diff** | Emits structured `DiffContent` (`path`, `oldText`, `newText`) for file edits so mobile can render inline & full-screen diffs. | Diff viewer appears only on tool/approval payloads carrying structured diffs; raw tool summary shown otherwise. |
| `L1.4` | **Permission Approval & Interactive Prompts** | Emits interactive `permission_request` (`allow_once` / `allow_always` / `reject_*`), resolves via `reply_permission` with multi-client arbitration; optionally supports structured `question` / `plan` / `mode` cards. | Approval bar activates whenever requests arrive; unsupported structured question subtypes fall back to plain approval/text reply; clearly noted in Capability Card. |
| `L1.5` | **Runtime Controls** | Exposes engine/model catalog (`list_engines` / `probe_engine`), mode switching (`set_mode`), and config options (`set_config_option` for model / reasoning depth). | Controls sheet renders only declared/supported config options; hidden when empty. |

### Tier L2 — Capability-Negotiated Optional Extensions
*Lit up automatically when a backend supports them; silently hidden on primary surfaces when absent.*

| ID | Capability | Required Protocol / Connector Contract | UI Behavior if `Unsupported` |
| :--- | :--- | :--- | :--- |
| `L2.1` | **Image Attachments** | Accepts `PromptImageAttachment` (`image/png`, `image/jpeg`, `image/webp`) inside `send_prompt`. | Hide image attachment picker button in composer; listed as `Unsupported` in Capability Card. |
| `L2.2` | **Upward History Pagination** | Supports cursor-based older-history loading (`get_thread_history` with `historyCursor` & `hasOlder`). | Loads single snapshot window cleanly without "load older" prompt. |
| `L2.3` | **Slash Commands & Context Meter** | Emits `availableCommands` (`commands_update`) and `contextUsed` / `contextSize` (`usage_update`). | Omit slash-command suggestions / context meter gracefully. |
| `L2.4` | **Project / Workspace / Tab Hierarchy** | Implements `list_workspaces`, `workspaces_updated`, workspace-scoped `create_thread`, and optional workspace CRUD (`Local Directory` & `Git Worktree` per [ADR 0006](adr/0006-optional-workspace-hierarchy-and-tab-switcher.md)). | Task Home cleanly uses `cwd` grouping; collapsible Tab switcher & workspace CRUD stay hidden. |
| `L2.5` | **Same-Thread Cross-Engine Handoff** | Supports `1 Thread : N EngineSegments` (`switch_engine`) with workspace context handoff inside one timeline. | Hide cross-engine handoff action (keep same-engine model switching when supported); explain clearly in Capability Card. |
| `L2.6` | **Provider Usage & Quota Quick View** | Returns live upstream `UsageProviderReport[]` windows/resets via `get_usage`. | Show local activity summary only (or user-configured optional quota keys) and mark provider telemetry `Partial` / `Unsupported`. |

---

## 3. Built-in Kiteon Invariants & Mobile Restraint Red Lines

### Built-in Kiteon Invariants (Inherited Free by Every Connector)
Every backend plugged into `Kiteon Daemon` automatically receives these capabilities with **zero connector code**:
- **Security & Transport**: Mandatory application-layer `kiteon-e2ee-v1` (pinned Ed25519 + ephemeral X25519 + HKDF-SHA256 + AES-256-GCM), transcript-bound HMAC QR pairing, LAN `150 ms` Happy-Eyeballs racing (`--local-only` loopback mode for untrusted Wi-Fi) + self-hosted zero-knowledge blind relay (`@kiteon/relay`), zero developer servers, zero telemetry, and no silent background outbound calls (optional user-configured or user-triggered utilities remain explicitly user-controlled over HTTPS per [SECURITY.md](../SECURITY.md)).
- **Mobile Reliability & UX**: Native Flutter responsive layout (`< 600dp` single-pane / `>= 600dp` dual-pane, docked `Diff`/`Subagent`/`Plan` companion inspector plus an optional 4th `Items` tab when `extensions.workItems` is supported, vertical hinge alignment, and `1/2/3/4`-pane concurrent sessions per [ADR 0009](adr/0009-large-screen-foldable-cockpit-and-multi-pane.md)), EN/ZH bilingual UI, local SWR instant-paint cache, per-thread draft persistence, offline ordered send queue, in-session search, battery-respectful background grace disconnect, local approval/completion alerts, app lock (`FLAG_SECURE` / privacy veil), and OS cloud backup exclusion.
- **Host Administration**: Local `127.0.0.1` router-style browser console, zero-binary OS-native lightweight tray indicator, single-daemon multi-backend aggregation ([ADR 0008](adr/0008-single-daemon-multi-backend-aggregation.md)), persistent host configuration, device revocation, and backend switching without forcing mobile re-pairing.

### Mobile Restraint Red Lines (Explicitly Out of Scope)
To keep `Kiteon Mobile` fast, crisp, and bloat-free as more desktop connectors are added:
- **No mobile code editor or full repository file-tree IDE** — mobile is for reading diffs, reviewing plans, approving permissions, and steering tasks.
- **No interactive PTY / xterm terminal emulator** — command execution is presented through structured tool cards.
- **No general-purpose IM channels, office suites, or embedded web browsers** — stay focused on coding agents.
- **No bespoke single-vendor chrome on primary screens** — backend-specific controls use generic declarative protocol slots (`ConfigOption`, `InteractionQuestion`, Capability Card) or optional toggleable modules.
- **No dynamically downloaded executable mobile UI plugins** — connector plugins install and execute on `Kiteon Daemon`, never as untrusted runtime code inside Flutter.

### Desktop Host Modification Ladder
When an upstream desktop host's official protocol lacks an L1/L2 capability:
1. **External Connector Emulation (Default)**: Synthesize cleanly in Kiteon's Daemon/Bridge/Adapter layer without touching the desktop host.
2. **Official Plugin or Upstream PR**: For open-source hosts, use their official plugin API or contribute an upstream PR.
3. **Honest Matrix Grade + Graceful Degradation**: Never reverse-engineer or binary-patch closed-source desktop apps; mark the gap clearly in this matrix.
4. **Gated Exception**: Only for a small handful of high-value, permissively licensed (`MIT` / `Apache-2.0`) core open-source hosts may Kiteon maintain an optional companion plugin/integration outside core, subject to explicit maintainer approval.

---

## 4. Live Verified Compatibility Matrix

> **Two-Tier Verification Honesty (Rule 2)**: Kiteon never claims live-machine verification for a target that has not been probed on a live installation. Every admitted connector explicitly reports one of two honest verification tiers:
> - **`Live-Verified` (`gate0_verified`)**: Verified against a real running local host/CLI installation plus automated integration tests (`agy acp`, `zcode-acp`, and `Paseo Desktop Bridge`).
> - **`Official-Spec & Contract-Tested` (`contract_verified`)**: Audited against official permissively-licensed upstream documentation and source code ([docs/gate0-ecosystem-connectors.md](gate0-ecosystem-connectors.md)) and verified with deterministic HTTP/SSE or E2EE v2 protocol contract tests, without requiring maintainer vendor accounts (`OpenCode Server Bridge`, `Qwen Code Server Bridge`, and `Orca Desktop Bridge`).
> - **`Custom / Unverified ACP` (`unverified_custom`)**: Standard stdio ACP adapters (including 10 built-in presets: `claude-agent-acp`, `codex-acp`, `opencode acp`, `qwen --acp`, `kimi acp`, `qodercli --acp`, `codebuddy --acp`, `iflow --experimental-acp`, `traecli acp serve`, and `dsh --profile acp` via `--backend acp`) that work out of the box when installed on `PATH`, honestly marked unverified until live-tested by the user or a future Gate 0 capture.

| Part / Tier | Capability | Native ACP (`--backend acp`: `agy`, `zcode-acp` + 10 ACP presets) | Paseo Desktop Bridge (`--backend paseo`) | OpenCode Server Bridge (`--backend opencode`) | Qwen Code Server Bridge (`--backend qwen`) | Orca Desktop Bridge (`--backend orca`) | Planned `v1.1` Harnesses (`DSH web`, `T3 Code`, `kimi web`) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Header** | **Continuity Verdict** | **`🧭 Headless Local Host`** | **`🔗 Live Desktop Continuity`** | **`🔗 Live Desktop Continuity`** | **`🔗 Live Desktop Continuity`** | **`🔗 Live Desktop Continuity`** | `🔍 Audited (`v1.1`)` |
| **Header** | **Official Protocol Source** | Standard stdio ACP (`agy acp`, `zcode-acp`, plus presets: Claude, Codex, OpenCode, Qwen, Kimi, Qoder, CodeBuddy, iFlow, Trae, DSH). `zcode-acp` wraps the vendor's `zcode app-server`, which has no third-party documentation ([ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md)). | Official Apache-2.0 `@getpaseo/client` over loopback `ws://127.0.0.1:6767/ws` | Official MIT OpenCode HTTP REST + SSE API (`opencode serve`, default `http://127.0.0.1:4096`) | Official Apache-2.0 Qwen Code HTTP/SSE Daemon (`qwen serve`, default `http://127.0.0.1:4170`) | MIT Orca paired E2EE v2 WS structured `agentSession.*` RPC (zero PTY, zero private files) | `DSH` (`127.0.0.1:3080` HTTP/SSE), `T3 Code` (`127.0.0.1:3773` WS), `kimi web` (experimental) |
| **Header** | **Verification Tier** | **`Live-Verified`** (`agy`, `zcode`); presets `unverified_custom` | **`Live-Verified`** (`v1.0.0`) | **`Official-Spec & Contract-Tested`** (`v1.0.0`) | **`Official-Spec & Contract-Tested`** (`v1.0.0`) | **`Official-Spec & Contract-Tested`** (`contract_verified`, `v1.1` Phase 1 + Phase 2A/2B + Wave 1 Work Items + Wave 2 Activity Cards) | `🔍 Planned (v1.1+)` |
| `L0.1` | Compliant Access & Lifecycle | `✅ Native` | `✅ Native` | `✅ Native` (loopback/TLS-enforced HTTP REST + SSE + optional HTTP Basic Auth) | `✅ Native` (loopback/TLS-enforced HTTP REST + SSE + optional Bearer token `QWEN_SERVER_TOKEN`) | `✅ Native` (two-step console pairing, E2EE v2 pinned X25519 + Ed25519 `device-key`) | `🔍 Unverified` |
| `L0.2` | Session Discovery & CRUD | `✅ Native` (persisted local threads; hard delete) | `🟡 Emulated` (delete mapped to reversible `archiveAgent` to protect desktop sessions) | `✅ Native` (`GET/POST/PATCH/DELETE /session`) | `✅ Native` (`GET /sessions`, `POST /session`, `PATCH /session/:id/metadata`, `DELETE /session/:id`) | `🟡 Emulated` (`deleteSemantics: "archive"`; `deleteThread` calls reversible `agentSession.close`) | `🔍 Unverified` |
| `L0.3` | Core Turn Streaming & Cancel | `✅ Native` | `✅ Native` | `✅ Native` (`POST /session/:id/prompt_async`, SSE `message.part.updated`/`delta`, `POST /session/:id/abort`) | `✅ Native` (`POST /session/:id/prompt`, SSE `session_update`, `POST /session/:id/cancel`) | `✅ Native` (`agentSession.send`, `subscribe`, `textAppend` 8/16 LRU, `agentSession.cancel`) | `🔍 Unverified` |
| `L0.4` | Reconnect & Lossless Sync | `✅ Native` (persistent JSONL monotonic `seq`) | `🟡 Emulated` (process-lifetime `seq` + `syncEpoch` full resync on bridge restart) | `🟡 Emulated` (process-lifetime `seq` + `syncEpoch` + history hydration via `GET /session/:id/message`) | `🟡 Emulated` (Qwen EventBus `Last-Event-ID` replay + process-lifetime `seq` / `syncEpoch`) | `✅ Native` (15s grace absorb, `epoch` reset, `clientOperationId` unknown replay guard) | `🔍 Unverified` |
| `L1.1` | **Live Desktop Continuity** | `❌ Unsupported` (files/git shared on disk; conversation separate from desktop GUI) | `✅ Native` (live shared desktop sessions & dual-end permission sync) | `✅ Native` (shared live sessions & bidirectional permissions with `opencode attach` / `opencode web` / Desktop) | `✅ Native` (shared live sessions & multi-client permissions with Qwen Code Web Shell UI) | `✅ Native` (`session.tabs.listAll` / `subscribeAll` authoritative list + live journal sync) | `🔍 Key Gate 0 focus` |
| `L1.2` | Process Transparency (Thought + Tools) | `✅ Native` | `✅ Native` | `✅ Native` (`reasoning` parts -> `thought_chunk`; `tool` parts -> `tool_call` / `tool_call_update`) | `✅ Native` (ACP `agent_thought_chunk`, `tool_call` / `tool_call_update` over SSE) | `✅ Native` (`AgentJournalRenderItem` messages, reasoning, tool calls) | `🔍 Unverified` |
| `L1.3` | Structured Code Diff | `✅ Native` (normalized Windows/POSIX diffs) | `✅ Native` | `✅ Native` (tool `filediff` / `patch` parts mapped to normalized `DiffContent`) | `✅ Native` (ACP `diff` tool content blocks normalized to `DiffContent`) | `✅ Native` (turn unified patch + `editPatch.hunks` -> `DiffContent`, plus read-only `git.status` / `git.diff` workspace diffs) | `🔍 Unverified` |
| `L1.4` | Permission Approval & Prompts | `✅ Native` (ACP `session/request_permission` + dual-client daemon arbitration; structured `question` / `plan` / `mode` cards supported by `DaemonCore` & `zcode-acp`) | `✅ Native` (tool approvals + structured `question` / `plan` / `mode` cards synced with desktop) | `✅ Native` (tool approvals via `permission.asked`/`permission.updated` + `POST /permission/:id/reply` with v1 fallback; multi-client arbitration) | `✅ Native` (`permission_request`/`permission_resolved` + `POST /session/:id/permission/:reqId`, first-responder wins + `PERMISSION_STALE`) | `✅ Native` (CAS `itemId@revision` `respondToApproval`/`respondToQuestion`, verbatim answers) | `🔍 Unverified` |
| `L1.5` | Runtime Controls (Models / Modes / Thought) | `✅ Native` | `✅ Native` | `✅ Native` (provider/model catalog from `/config/providers`, per-prompt `model` & `agent` mode selection) | `✅ Native` (`POST /session/:id/model` & `POST /session/:id/mode`, `config_option_update`) | `✅ Native` (`modelCatalog` + `options` + dual-axis `interactionMode`/`permissionMode`) | `🔍 Unverified` |
| `L2.1` | Image Attachments | `✅ Native` (`agy` / `zcode-acp` image blocks; dynamically probes ACP `promptCapabilities.image` per engine and hides picker + rejects attachments when `supportsImages === false`) | `✅ Native` | `🟡 Emulated` (`data:` URI `file` parts in `POST /session/:id/prompt_async`; subject to active OpenCode model vision support) | `✅ Native` (standard ACP `image` blocks in `POST /session/:id/prompt`; subject to active Qwen model) | `✅ Native` (`agentSessionAttachment.upload*` 384 KiB chunks + `clipboard` fallback + abort) | `🔍 Unverified` |
| `L2.2` | Upward History Pagination | `✅ Native` (`get_thread_history` cursor over local journal) | `✅ Native` | `❌ Unsupported` (full snapshot loaded via `GET /session/:id/message` on subscribe) | `❌ Unsupported` (bounded EventBus ring buffer replayed on `POST /session/:id/load` / subscribe) | `✅ Native` (bounded timeline cursor pagination) | `🔍 Unverified` |
| `L2.3` | Slash Commands & Context Meter | `✅ Native` (`available_commands_update` & `usage_update`) | `✅ Native` (per underlying provider support) | `⚠️ Partial` (token/context meter derived from message `tokens` metadata; no slash command directory RPC) | `✅ Native` (ACP `available_commands_update` & `usage_update` over SSE) | `✅ Native` (`conversationCommands` & `contextUsage` from `agentSession.options`) | `🔍 Unverified` |
| `L2.4` | Project / Workspace / Tab Hierarchy | `❌ Unsupported` (cleanly degrades to `cwd` grouping) | `✅ Native` (projects, local/worktree CRUD, collapsible Tab switcher) | `❌ Unsupported` (sessions grouped cleanly by `directory` / `cwd` in Task Home) | `❌ Unsupported` (sessions grouped cleanly by workspace path / `cwd` in Task Home) | `✅ Native` (`project.list`, `worktree.ps`/`set`, `session.tabs.listAll`; `botHome` isolated in collapsible top Assistants section by default) | `🔍 Unverified` |
| `L2.5` | Same-Thread Cross-Engine Handoff | `✅ Native` (`1 Thread : N ACP Sessions` with compact context handoff) | `⚠️ Partial` (same-provider model switching supported; cross-provider returns `UNSUPPORTED_IN_BRIDGE` by Paseo design) | `🟡 Emulated` (`switch_engine` switches active provider/model on the same OpenCode session with synthetic `segment_started`) | `⚠️ Partial` (same-provider Qwen model switching supported; cross-provider returns `UNSUPPORTED_IN_BRIDGE`) | `❌ Unsupported` (returns `UNSUPPORTED_IN_BRIDGE`) | `🔍 Unverified` |
| `L2.6` | Provider Usage & Quota Quick View | `⚠️ Partial` (local daemon activity summary only; no upstream subscription quota RPC) | `✅ Native` (live provider quota windows & reset timers) | `⚠️ Partial` (local session/bridge activity summary; OpenCode exposes no upstream subscription quota RPC) | `⚠️ Partial` (local bridge activity summary; `qwen serve` exposes no upstream subscription quota RPC) | `⚠️ Partial` (background SWR `accountUsage` cache + local active session summary) | `🔍 Unverified` |

> **Single-Daemon Multi-Backend Aggregation ([ADR 0008](adr/0008-single-daemon-multi-backend-aggregation.md))**: You can mount multiple connectors simultaneously on a single `Kiteon Daemon` (for example `--backends paseo,opencode,qwen,acp` or toggling multiple cards in the local `127.0.0.1` console). The aggregate snapshot advertises `backendId: "aggregate"` with a `connectors[]` roster, while Kiteon Mobile evaluates capabilities per-thread so each session keeps its exact honest capability set.

---

## 5. Runtime Contract Blueprint (`BackendCapabilitiesSnapshot`)

To keep documentation, the Desktop Daemon Console, and Kiteon Mobile driven by **one single source of truth**, `packages/protocol` and `packages/daemon` (TS + Dart parity) implement the following additive capability snapshot structure:

```ts
export type CapabilitySupportLevel = "native" | "emulated" | "partial" | "unsupported";
export type BackendContinuityMode = "live_desktop" | "headless_local";
export type ThreadDeleteSemantics = "delete" | "archive";
export type ConnectorHealthStatus = "online" | "offline";
export type VerificationTier = "gate0_verified" | "contract_verified" | "unverified_custom";

export interface CapabilityItemStatus {
  level: CapabilitySupportLevel;
  reason?: string; // Short, neutral user-facing explanation when emulated / partial / unsupported
}

export interface ConnectorCapabilitySummary {
  connectorId: string;
  displayName: string;
  continuityMode: BackendContinuityMode;
  protocolSummary: string;
  deleteSemantics: ThreadDeleteSemantics;
  verificationTier?: VerificationTier;
  status: ConnectorHealthStatus;
  error?: string;
  capabilities: BackendCapabilitiesMap;
}

export interface BackendCapabilitiesSnapshot {
  schemaVersion: 1;
  backendId: string;               // e.g. "acp", "paseo", "opencode", "qwen", "aggregate"
  displayName: string;             // e.g. "Native ACP Host", "Paseo Desktop Bridge", "OpenCode Server Bridge", "Qwen Code Server Bridge"
  continuityMode: BackendContinuityMode;
  protocolSummary: string;         // e.g. "Standard ACP over stdio"
  deleteSemantics: ThreadDeleteSemantics;
  verificationTier?: VerificationTier;
  connectors?: ConnectorCapabilitySummary[]; // Present when multiple connectors are mounted on one Daemon
  extensions?: BackendCapabilityExtensions;    // Optional additive extension flags (workspaceDiff, resolvedByDevice, serverQueue, turnSteering, asyncQuestions, workItems, workItemAttachments, activityCards)
  // Strictly 1-to-1 with the 15 template items (L0.1–L0.4, L1.1–L1.5, L2.1–L2.6)
  capabilities: BackendCapabilitiesMap;
}
```

---

## 6. Copyable Gate 0 Connector Assessment Template

Use this card whenever evaluating a new desktop host, official SDK bridge, or ACP adapter before writing production connector code:

```markdown
### Connector Candidate: <Target Host / Protocol Name>
- **Assessment Date**: YYYY-MM-DD
- **Target Version Probed**: <version>
- **License / Compliance Boundary**: <Official CLI / Open SDK / License — confirm zero reverse engineering>
- **Continuity Verdict**: `🔗 Live Desktop Continuity` | `🧭 Headless Local Host`
- **Connector Path**: `Desktop Host Bridge` | `Native ACP Preset` | `Standalone ACP Adapter (@kiteon/adapter-sdk)`
- **Gap Resolution Plan**: <Step 1 external emulation / Step 2 official plugin or upstream PR / Step 3 graceful degradation>

| ID | Capability | Grade (`✅`/`🟡`/`⚠️`/`❌`/`🔍`) | Verified Protocol Mapping / Exact Gap Note |
| :--- | :--- | :---: | :--- |
| `L0.1` | Compliant Access & Lifecycle | `🔍` | |
| `L0.2` | Session Discovery & CRUD | `🔍` | |
| `L0.3` | Core Turn Streaming & Cancel | `🔍` | |
| `L0.4` | Reconnect & Lossless Sync | `🔍` | |
| `L1.1` | Live Desktop Continuity | `🔍` | |
| `L1.2` | Process Transparency | `🔍` | |
| `L1.3` | Structured Code Diff | `🔍` | |
| `L1.4` | Permission Approval & Prompts | `🔍` | |
| `L1.5` | Runtime Controls | `🔍` | |
| `L2.1` | Image Attachments | `🔍` | |
| `L2.2` | Upward History Pagination | `🔍` | |
| `L2.3` | Slash Commands & Context Meter | `🔍` | |
| `L2.4` | Project / Workspace / Tab Hierarchy | `🔍` | |
| `L2.5` | Same-Thread Cross-Engine Handoff | `🔍` | |
| `L2.6` | Provider Usage & Quota Quick View | `🔍` | |

- **Admission Verdict**: `Admit (L0 100% pass)` | `Hold (L0 blocker: ...)` | `Reject (compliance / protocol gap)`
```

---

## 7. Connector Entry-Point Registry

Every interface Kiteon's own code calls, with the evidence that it is the vendor's own. A new connector adds its row in the same change as its code ([ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md)).

### 7.1 Daemon connectors

| Connector | Interface Kiteon calls | Evidence |
| :--- | :--- | :--- |
| `agy` (default engine) | `agy acp --stdio --disable-telemetry` over stdio | Vendor documentation (`antigravity.google/docs/cli/acp`); both flags are listed in `agy acp --help`. |
| `zcode-acp` | `zcode app-server --surface desktop` over stdio | Official command listed in the vendor CLI's `--help`; its wire protocol has no third-party documentation, so it is recorded in [ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md). |
| 10 built-in ACP presets | Each preset's ACP command over stdio (`qwen --acp`, `kimi acp`, `opencode acp`, `claude-agent-acp`, `codex-acp`, `dsh --profile acp`, ...) | [docs/gate0-ecosystem-connectors.md](gate0-ecosystem-connectors.md) sections 1, 3.1, and 4.2: the CLI's repository and license, or the vendor documentation page for the command. |
| Paseo bridge (`--backend paseo`) | `@getpaseo/client` over loopback `ws://127.0.0.1:6767/ws` | Official Apache-2.0 client package (`packages/bridges/paseo/package.json`). |
| OpenCode bridge (`--backend opencode`) | `opencode serve` HTTP REST + SSE, default `127.0.0.1:4096`; Kiteon may start it on loopback | `anomalyco/opencode`, MIT. |
| Qwen bridge (`--backend qwen`) | `qwen serve` HTTP REST + SSE, default `127.0.0.1:4170`; Kiteon may start it on loopback | `QwenLM/qwen-code`, Apache-2.0. |
| Orca bridge (`--backend orca`) | Local CLI pairing (`orca pair --mobile --address 127.0.0.1 --environment local --json`, `shell: false`); paired E2EE v2 WebSocket Runtime RPC (`agentSession.*`, `project.*`, `session.tabs.*`, `worktree.*`, `agentSessionAttachment.upload*` / `.readTextChunk` / `.read`, read-only `git.status` / `git.diff` / `git.show`, read-only `files.readChunk` / `files.readPreview`, `bots.list`, `bots.items.owner.list` / `.show` / `.comment` / `.opened`, and `botsChanged` on `runtime.clientEvents.subscribe`); zero PTY, zero private files, zero port scanning | `stablyai/orca`, MIT (structured non-PTY mobile RPC contract; one-click loopback CLI pairing or manual two-step console fingerprint confirmation). |

### 7.2 Kiteon Mobile direct quota queries

Opt-in only: off by default, and runs after the user adds their own key. The phone sends that key to the endpoint's host over HTTPS.

| Provider | Interface Kiteon calls | Evidence |
| :--- | :--- | :--- |
| OpenCode Go | `GET https://opencode.ai/inference/go/v1/usage` | Vendor documentation: `opencode.ai/docs/zh-cn/go/`. |
| Ollama Cloud | `GET https://ollama.com/api/balance` | Vendor documentation: `ollama/ollama` `docs/api/balance.mdx`. |
| Kimi Coding | `GET https://api.kimi.com/coding/v1/usages` | Called by the official open-source CLI (`MoonshotAI/kimi-cli`, Apache-2.0). |
| GLM Coding Plan | `GET https://open.bigmodel.cn/api/monitor/usage/quota/limit` (international accounts: `https://api.z.ai`) | Called by the vendor's official open-source coding plug-ins (`zai-org/zai-coding-plugins`, Apache-2.0). |
| Xiaomi MiMo Token Plan | `GET https://token-plan-cn.xiaomimimo.com/v1/platform/token_plan` | Called with the dedicated Token Plan key (`tp-` prefix) the vendor issues. No public documentation found; recorded in [ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md). |
