# Kiteon Standard Backend Capability Template & Compatibility Matrix

> **Purpose**: Single authoritative reference for evaluating, documenting, and verifying what any desktop host or local AI coding agent protocol can — and cannot — do when connected to **Kiteon Mobile** through **Kiteon Daemon**.
>
> **Governance**: Governed by [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md) and [docs/PROJECT_PLAN.md](PROJECT_PLAN.md). Changes to tier definitions (L0/L1/L2), grading criteria, or mobile out-of-scope red lines require explicit discussion and maintainer approval first.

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
| `L0.1` | **Compliant Access & Lifecycle** | Official public local/remote protocol (stdio, loopback WS, HTTP/SSE, official SDK); clean startup/shutdown with zero reverse engineering or injection. | **Disqualified** (violates Rule 1). |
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
- **Security & Transport**: Mandatory application-layer `kiteon-e2ee-v1` (pinned Ed25519 + ephemeral X25519 + HKDF-SHA256 + AES-256-GCM), transcript-bound HMAC QR pairing, LAN `150 ms` Happy-Eyeballs racing + self-hosted zero-knowledge blind relay (`@kiteon/relay`), zero developer servers, zero telemetry.
- **Mobile Reliability & UX**: Native Flutter responsive layout (`< 600dp` single-pane / `>= 600dp` dual-pane), EN/ZH bilingual UI, local SWR instant-paint cache, per-thread draft persistence, offline ordered send queue, in-session search, battery-respectful background grace disconnect, local approval/completion alerts, app lock (`FLAG_SECURE` / privacy veil), and OS cloud backup exclusion.
- **Host Administration (Phase 5.5 Batch B)**: Local `127.0.0.1` router-style browser console, zero-binary OS-native lightweight tray indicator, persistent host configuration, device revocation, and backend switching without forcing mobile re-pairing.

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

> Only backends verified against real protocol captures and automated tests in this repository receive `Native` / `Emulated` / `Partial` / `Unsupported` marks. Future targets remain `🔍 Unverified` until Gate 0 verification completes.

| Part / Tier | Capability | Native ACP (`--backend acp`: `agy acp` / `zcode-acp`) | Paseo Desktop Bridge (`--backend paseo`) | Future Desktop / CLI Candidates (e.g., Codex / Claude Code / OpenCode / ZCode Desktop Protocol) |
| :--- | :--- | :--- | :--- | :--- |
| **Header** | **Continuity Verdict** | **`🧭 Headless Local Host`** | **`🔗 Live Desktop Continuity`** | `🔍 Unverified` |
| **Header** | **Official Protocol Source** | Standard stdio ACP (`agy acp`; `zcode-acp` wrapping `zcode app-server`) | Official Apache-2.0 `@getpaseo/client` over loopback `ws://127.0.0.1:6767/ws` | `🔍 Requires Gate 0 official protocol audit` |
| **Header** | **Verified Status** | Verified (`v1.0.0`) | Verified (`v1.0.0`) | `🔍 Planned (v1.1+)` |
| `L0.1` | Compliant Access & Lifecycle | `✅ Native` | `✅ Native` | `🔍 Unverified` |
| `L0.2` | Session Discovery & CRUD | `✅ Native` (persisted local threads; hard delete) | `🟡 Emulated` (delete mapped to reversible `archiveAgent` to protect desktop sessions) | `🔍 Unverified` |
| `L0.3` | Core Turn Streaming & Cancel | `✅ Native` | `✅ Native` | `🔍 Unverified` |
| `L0.4` | Reconnect & Lossless Sync | `✅ Native` (persistent JSONL monotonic `seq`) | `🟡 Emulated` (process-lifetime `seq` + `syncEpoch` full resync on bridge restart) | `🔍 Unverified` |
| `L1.1` | **Live Desktop Continuity** | `❌ Unsupported` (files/git shared on disk; conversation separate from desktop GUI) | `✅ Native` (live shared desktop sessions & dual-end permission sync) | `🔍 Key Gate 0 focus` |
| `L1.2` | Process Transparency (Thought + Tools) | `✅ Native` | `✅ Native` | `🔍 Unverified` |
| `L1.3` | Structured Code Diff | `✅ Native` (normalized Windows/POSIX diffs) | `✅ Native` | `🔍 Unverified` |
| `L1.4` | Permission Approval & Prompts | `✅ Native` (ACP `session/request_permission` + dual-client daemon arbitration; structured `question` / `plan` / `mode` cards supported by `DaemonCore` & `zcode-acp`) | `✅ Native` (tool approvals + structured `question` / `plan` / `mode` cards synced with desktop) | `🔍 Unverified` |
| `L1.5` | Runtime Controls (Models / Modes / Thought) | `✅ Native` | `✅ Native` | `🔍 Unverified` |
| `L2.1` | Image Attachments | `✅ Native` (`agy` / `zcode-acp` image blocks; subject to active model support) | `✅ Native` | `🔍 Unverified` |
| `L2.2` | Upward History Pagination | `✅ Native` (`get_thread_history` cursor over local journal) | `✅ Native` | `🔍 Unverified` |
| `L2.3` | Slash Commands & Context Meter | `✅ Native` (`available_commands_update` & `usage_update`) | `✅ Native` (per underlying provider support) | `🔍 Unverified` |
| `L2.4` | Project / Workspace / Tab Hierarchy | `❌ Unsupported` (cleanly degrades to `cwd` grouping) | `✅ Native` (projects, local/worktree CRUD, collapsible Tab switcher) | `🔍 Unverified` |
| `L2.5` | Same-Thread Cross-Engine Handoff | `✅ Native` (`1 Thread : N ACP Sessions` with compact context handoff) | `⚠️ Partial` (same-provider model switching supported; cross-provider returns `UNSUPPORTED_IN_BRIDGE` by Paseo design) | `🔍 Unverified` |
| `L2.6` | Provider Usage & Quota Quick View | `⚠️ Partial` (local daemon activity summary only; no upstream subscription quota RPC) | `✅ Native` (live provider quota windows & reset timers) | `🔍 Unverified` |

---

## 5. Runtime Contract Blueprint (`BackendCapabilitiesSnapshot`)

To keep documentation, the Desktop Daemon Console, and (in v1.1) Kiteon Mobile driven by **one single source of truth**, `packages/protocol` and `packages/daemon` adopt the following additive capability snapshot structure (implemented in Phase 5.5 Batch B):

```ts
export type CapabilitySupportLevel = "native" | "emulated" | "partial" | "unsupported";
export type BackendContinuityMode = "live_desktop" | "headless_local";
export type ThreadDeleteSemantics = "delete" | "archive";

export interface CapabilityItemStatus {
  level: CapabilitySupportLevel;
  reason?: string; // Short, neutral user-facing explanation when emulated / partial / unsupported
}

export interface BackendCapabilitiesSnapshot {
  schemaVersion: 1;
  backendId: string;               // e.g. "acp", "paseo"
  displayName: string;             // e.g. "Native ACP Host", "Paseo Desktop Bridge"
  continuityMode: BackendContinuityMode;
  protocolSummary: string;         // e.g. "Standard ACP over stdio"
  deleteSemantics: ThreadDeleteSemantics;
  // Strictly 1-to-1 with the 15 template items (L0.1–L0.4, L1.1–L1.5, L2.1–L2.6)
  capabilities: {
    // L0 — Admission Baseline
    compliantAccess: CapabilityItemStatus;       // L0.1
    sessionCrud: CapabilityItemStatus;           // L0.2
    turnStreaming: CapabilityItemStatus;         // L0.3
    losslessSync: CapabilityItemStatus;          // L0.4
    // L1 — Core Away-from-Desk Coding Experience
    liveDesktopContinuity: CapabilityItemStatus; // L1.1
    processTransparency: CapabilityItemStatus;   // L1.2
    structuredDiff: CapabilityItemStatus;        // L1.3
    permissionApproval: CapabilityItemStatus;    // L1.4 (tool approvals; note structured question/plan support in reason/details)
    runtimeControls: CapabilityItemStatus;       // L1.5
    // L2 — Capability-Negotiated Extensions
    imageAttachments: CapabilityItemStatus;      // L2.1
    historyPagination: CapabilityItemStatus;     // L2.2
    commandsAndContext: CapabilityItemStatus;    // L2.3
    workspaceHierarchy: CapabilityItemStatus;    // L2.4
    crossEngineHandoff: CapabilityItemStatus;    // L2.5
    providerUsage: CapabilityItemStatus;         // L2.6
  };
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
