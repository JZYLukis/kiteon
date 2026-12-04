# Kiteon Living Project Blueprint & Development Plan

> **Document Role**: Authoritative living development blueprint ("规划书") for **Kiteon**.
>
> **Change-Control Discipline (Mandatory)**: This blueprint is intentionally a **living document** — real-world findings during implementation may warrant adjustments. However, **no contributor or automated workflow may silently modify, bypass, or drift from** Kiteon's core positioning, capability tiers (`L0`/`L1`/`L2`), mobile restraint red lines, desktop modification boundaries, security invariants, or phase deliverables during development. Any change MUST follow three steps before editing this document or diverging in code:
> 1. **Explicit Discussion** — surface the concrete motivation, trade-offs, and impact;
> 2. **Explicit Human Approval** — obtain maintainer sign-off;
> 3. **Recorded Revision** — log the approved change in [Section 7 — Blueprint Revision Log](#7-blueprint-revision-log) (and record an ADR for architectural shifts).

---

## 1. Product Positioning & Architectural Division (Locked per [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md))

- **One-Line Identity**: **One open-source (Apache-2.0), local-first, zero-telemetry, E2EE mobile cockpit for any desktop AI coding agent.** ("Switch desktop tools freely; keep one consistent Kiteon on your phone.")
- **Core Differentiators & Compounding Moats (Market-Validated)**:
  - **Stable Desktop Host Execution**: All model calls, file edits, and official CLI credentials stay strictly on your desktop machine's stable network — your phone never logs into AI vendor accounts or calls provider APIs from fluctuating cellular/roaming networks.
  - **Low-Friction, Zero-Developer-Server Connectivity (Non-VPN-Conflicting)**: Zero-config E2EE direct LAN over home/office Wi-Fi (`150 ms` head-start), plus a guided 3-step self-hosted zero-knowledge blind relay on your own free Cloudflare Workers account (or Docker) over standard `wss://` — never occupying your phone's system VPN slot.
  - **Four Compounding Moats**: (1) Battle-tested connector ecosystem & standardized Capability Matrix (leveraging the open ACP Registry + flagship live-continuity desktop bridges), (2) obsessive anti-bloat native Flutter UX craft (Windows + Android single/dual-pane + bilingual EN/ZH first-class), (3) verifiable zero-trust security & license hygiene, and (4) cross-host synthesis single-vendor apps structurally cannot build (multi-backend aggregation in one daemon hub + same-thread cross-engine handoff).
- **Clean Two-Tier Division of Labor**:
  1. **`Kiteon Mobile` (Invariant Away-from-Desk Cockpit)**:
     - Connects **exclusively** to `Kiteon Daemon` over mandatory `kiteon-e2ee-v1` (LAN `150 ms` head-start + self-hosted zero-knowledge blind relay).
     - Focuses relentlessly on daily-driver mobile UI/UX polish (turn-grouped reading, inline/full-screen Diff, permission approvals, offline drafts/send queue, dual-pane wide layout, reliability).
     - **Anti-Bloat Discipline**: New mobile capabilities are gated by two rulers — real away-from-desk user value and minimal visual/cognitive impact on core UI. Out-of-scope red lines (no mobile code editor/file-tree IDE, no PTY/xterm terminal, no all-in-one IM/office suite, no dynamically downloaded mobile UI plugin code) are enforced per [docs/backend-capability-matrix.md](backend-capability-matrix.md).
  2. **`Kiteon Daemon` (Desktop Universal Connection Hub)**:
     - Runs on the developer's computer as the single pluggable "connector hub" (`KiteonSessionBackend`).
     - Owns Ed25519 host identity, QR pairing, device revocation, blind relay uplink, monotonic `seq` sync, local diagnostics, and pluggable connectors (**official desktop host bridges** such as `--backend paseo` + **standard ACP hosts/adapters** such as `agy acp` and `zcode-acp`).
     - Hosts the **router-style `127.0.0.1` browser console** and **zero-binary OS-native lightweight tray** so heavy setup, pairing, backend switching, capability inspection, and troubleshooting stay on the desktop and never clutter the mobile app.
- **Standard Capability Contract & Balanced UI Degradation**:
  - Every backend connector is evaluated against the standardized 3-part template in [docs/backend-capability-matrix.md](backend-capability-matrix.md) (Top Continuity Verdict `Live Desktop Continuity` vs `Headless Local Host` + 5-grade `L0`/`L1`/`L2` matrix + Built-in Invariants).
  - **99% daily mobile UI stays silent & uncluttered** (unsupported controls hidden cleanly); **1% setup/inspection surfaces stay transparent** (live Capability Card in the Desktop Daemon Console before pairing, plus a dismissible onboarding summary and inspectable Capability Card inside mobile connection details in Phase 5.6 / `v1.0.0`).
- **Desktop Host Modification Boundary**:
  - Default strictly to the **zero-invasive three-step ladder** (external bridge/adapter emulation → upstream official plugin or PR → honest `Unsupported`/`Partial` matrix grade + graceful degradation). Never reverse-engineer or binary-patch closed-source software.
  - Gated exception: for a tiny handful of high-value, permissively licensed (`MIT`/`Apache-2.0`) core open-source desktop hosts, Kiteon may maintain an official companion plugin or tracked integration outside `@kiteon/daemon` core with explicit maintainer approval.
- **Status of `apps/desktop`**: A standalone native Kiteon Desktop IDE/workbench is **not** a v1.0/v1.1 goal and is kept solely as an unscheduled long-term optional direction.

---

## 2. Completed Foundation (Phases 0–5)

### Phase 0 — Verification & Clean Repository Bootstrap (Done)
- [x] **Gate 0**: Real-machine protocol probe of `agy acp` (`1.5.13`) and `zcode app-server` (`0.18.0`); capability matrix & Windows caveats archived in [gate0-protocol-verification.md](gate0-protocol-verification.md).
- [x] **Gate 1**: Architecture & modular building blocks recorded in [ADR 0001](adr/0001-architecture-and-modular-boundaries.md).
- [x] **Gate 3**: Clean Route-A repository initialized with Apache-2.0 `LICENSE`, `NOTICE`, `.gitignore`, `AGENTS.md`, bilingual `README`, `tools/privacy-guard.py`, and versioned git hooks.

### Phase 1 — Core Skeleton & Minimal E2EE LAN Loop (Done)
- [x] **`packages/protocol`**: v1 wire schema, `1 Thread : N ACP Sessions` model, monotonic `seq` envelope, mandatory `kiteon-e2ee-v1` (pinned Ed25519 + ephemeral X25519 + HKDF-SHA256 + AES-256-GCM), and TS/Dart golden parity test vectors.
- [x] **`packages/daemon` (Minimal)**: Stdio ACP supervision (`agy acp`), Windows path normalization, persistent monotonic `seq` journal, E2EE LAN WebSocket server, and QR pairing.
- [x] **`apps/mobile/packages/kiteon_client` & Minimal Flutter Shell**: Full encrypted LAN loop verified end-to-end; retrospective archived in [docs/retro/phase-1-retro.md](retro/phase-1-retro.md).

### Phase 2 — Native Mobile Experience & Selective UI Reuse (Done)
- [x] Light-first Teal design system (`#0F766E` / `#14B8A6`), bilingual EN/ZH l10n, responsive `< 600dp` single-pane / `>= 600dp` wide dual-pane layout, turn-grouped document flow ([ADR 0004](adr/0004-conversation-turn-flow-and-progressive-disclosure.md)), inline/full-screen Diff viewer, Markdown syntax highlighting, in-session search, draft persistence, offline send queue, image attachments, SWR instant-paint cache, app lock (`FLAG_SECURE` / privacy veil), OS cloud backup exclusion, and offline Demo Mode fixtures.
- [x] Background grace window & local approval/completion notifications; retrospective archived in [docs/retro/phase-2-retro.md](retro/phase-2-retro.md).

### Phase 3 — Modular ACP Adapters, Same-Thread Multi-Engine Handoff & Pluggable Backends (Done for Core Scope)
- [x] **`packages/adapter-sdk` & `packages/adapters/zcode-acp`**: Reusable stdio ACP server SDK, black-box conformance suite, and standalone `zcode-acp` adapter usable in Kiteon or external ACP clients.
- [x] **Same-Thread Multi-Engine Handoff (`1 Thread : N ACP Sessions`)**: Mid-thread engine switching with compact context handoff in native `--backend acp`.
- [x] **Pluggable Daemon Backend & Paseo Bridge ([ADR 0005](adr/0005-pluggable-daemon-backend-and-paseo-bridge.md) & [ADR 0006](adr/0006-optional-workspace-hierarchy-and-tab-switcher.md))**: Extracted `DaemonIdentityHost` & `KiteonSessionBackend`, shipped zero-coupling `@kiteon/bridge-paseo`, optional `Project -> Workspace -> Tab` hierarchy, mobile workspace CRUD, collapsible Tab switcher, and provider usage quick view.
- *(Note: `apps/desktop` was originally grouped under Phase 3 and is formally moved to [Section 6 — Long-Term Optional Directions](#6-long-term-optional-directions-unscheduled) per [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md).)*

### Phase 4 — Zero-Server Public Connectivity (BYO E2EE Blind Relay) (Done)
- [x] **`packages/relay`**: Stateless zero-knowledge E2EE blind WebSocket relay for Cloudflare Workers Durable Objects (Free & Paid) and Docker ([ADR 0003](adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)).
- [x] **Transport Racing & Resilience**: Daemon outbound relay uplink, mobile Happy-Eyeballs LAN-head-start + blind-relay racing, native Android `ConnectivityManager.NetworkCallback` debounced recovery, and automated zero-plaintext verification; retrospective archived in [docs/retro/phase-4-retro.md](retro/phase-4-retro.md).

### Phase 5 — Public Open-Source Governance, Release Tooling & Mobile APK Pipeline (Done)
- [x] Finalized brand identity (`assets/brand/*`), WCAG AA theme freeze tests, automated 174-package license audit (`tools/license-audit.py`), working-tree privacy guard (`--worktree`), 11-step `tools/quality_gate.sh`, GitHub Actions CI & `release-verify.yml`, bilingual governance docs (`SECURITY.md`, `CONTRIBUTING*.md`, `THIRD-PARTY-NOTICES.md`), synthetic Demo Mode screenshots, and signed split Android APK pipeline (`tools/build_release_apks.py` with pinned certificate SHA-256). Retrospective archived in [docs/retro/phase-5-retro.md](retro/phase-5-retro.md).

---

## 3. Completed Pre-Public Milestone — Phase 5.5: Positioning Lock & Desktop Daemon Console (Done)

**Goal**: Complete Kiteon's two-piece `v1.0.0` public release foundation (**Desktop Daemon Hub + Mobile Cockpit**) so users downloading `v1.0.0` get both signed Android APKs and an immediately usable, visual, secure desktop daemon — without needing to clone the repository or memorize CLI flags.

### Batch A — Positioning Alignment, Standard Capability Matrix & Living-Plan Governance (Done)
- [x] Author [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md) locking universal mobile cockpit positioning, Desktop Daemon Hub division, capability contract, desktop modification ladder, mobile restraint rules, console security invariants, and living-plan change-control governance.
- [x] Author [docs/backend-capability-matrix.md](backend-capability-matrix.md) defining the 3-part assessment template, 5-grade rubric, `L0`/`L1`/`L2` tiers, mobile red lines, live verified matrix (`acp` vs `paseo`), and runtime `BackendCapabilitiesSnapshot` schema.
- [x] Upgrade `docs/PROJECT_PLAN.md` into the change-controlled living project blueprint and align `AGENTS.md`, `README.md`, and `README.zh-CN.md`.

### Batch B — Desktop Daemon Portable Bundle, `127.0.0.1` HTML Console, OS Tray & `BackendCapabilities` (Done)
1. **Single-Source-of-Truth `BackendCapabilitiesSnapshot` (`@kiteon/protocol` & `@kiteon/daemon`)**:
   - [x] Add additive, backward-compatible `BackendCapabilitiesSnapshot` types & validators in `@kiteon/protocol` (with TS/Dart parity).
   - [x] Implement `getCapabilities()` on `KiteonSessionBackend` (`DaemonCore` and `PaseoBridgeBackend`) and expose additive `get_capabilities` query / capability summary without breaking existing `v1` clients.
2. **Router-Style `127.0.0.1` Local Browser Console (`@kiteon/daemon`, Zero New Runtime Dependencies)**:
   - [x] Serve a clean, bilingual (EN/ZH), light-first Teal management console over `node:http` bound **strictly to `127.0.0.1`** (never `0.0.0.0`).
   - [x] Enforce non-negotiable security invariants: CSPRNG launch token exchanged once for `HttpOnly; SameSite=Strict` cookie and scrubbed from URL bar, strict `Host` validation + exact port-matched `Origin` validation on mutating requests (rejecting missing or cross-port localhost origins), strict response headers (`Content-Security-Policy: default-src 'self'; frame-ancestors 'none'`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`, `Cache-Control: no-store`), `0o600` `config.json` permissions with preserved env-only secret injection (`KITEON_RELAY_TOKEN`, `PASEO_PASSWORD`), masked UI secret placeholders (never echoed), and automatic log redaction.
   - [x] Deliver low-friction, guided core host workflows:
     - Auto-discover installed local compliant hosts/engines on startup (e.g., running local Paseo daemon, `agy`, `zcode`, and standard ACP CLIs) with one-click selection;
     - Support user-configurable **custom standard ACP engine commands & optional presets** (e.g., `claude-agent-acp`, `codex-acp`, `opencode acp`, or any user-supplied stdio ACP CLI — clearly distinguished from Gate-0-verified engines in the capability card);
     - Built-in **3-step guided personal Blind Relay wizard** (1-click deploy link to user's own free Cloudflare Workers account or Docker/custom `wss://` -> paste URL & configure token -> live connectivity probe & status light) requiring zero developer servers and zero phone VPN slot usage;
     - Crisp vector SVG QR pairing & URI copy, live LAN/Relay/connected-device status + one-tap device revocation, persistent `config.json` + hot backend switching reusing `DaemonIdentityHost` (zero mobile re-pairing), live **Backend Capability Card** rendered directly from `getCapabilities()`, and local engine/bridge diagnostics + live redacted log viewer.
3. **Zero-Binary OS-Native Lightweight System Tray & Single-Instance Lock**:
   - [x] Add per-`--data-dir` single-instance lock so relaunching focuses/opens the running browser console instead of colliding on ports.
   - [x] Implement auditable, zero-prebuilt-binary OS-native tray adapters: Windows built-in `powershell.exe` + `.NET NotifyIcon`, macOS built-in `osascript` + AppKit `NSStatusBar`, and automatic graceful headless fallback on Linux/SSH/CI (`--no-tray`).
4. **Cross-Platform Portable Desktop Daemon Distribution Bundle**:
   - [x] Add a deterministic build & verification script (`tools/build_daemon_bundle.py`) packaging a self-contained, no-clone portable bundle (`.zip` / `.tar.gz`, requiring Node 22+, bundling daemon, protocol, Paseo bridge, `zcode-acp`, self-contained `relay/`, and simple double-click/CLI launchers) with SHA-256 checksums for GitHub Releases alongside the Android APKs.
5. **Verification & Retrospective**:
   - [x] Automated unit, security (anti-DNS-rebinding, CSRF, secret redaction, loopback-only bind, single-instance lock), and bundle smoke tests; independent adversarial review (Rule 6); full `bash tools/quality_gate.sh` pass; updated [docs/release-checklist-v1.0.md](release-checklist-v1.0.md) and wrote [docs/retro/phase-5.5-retro.md](retro/phase-5.5-retro.md).

---

## 3.5 Active Milestone — Phase 5.6: Pre-Public Capability Depth, Multi-Backend Hub & Ecosystem Connectors (`v1.0.0` Pre-Release Expansion)

**Goal**: Make Kiteon's initial public `v1.0.0` release substantially stronger and more complete by closing the mobile runtime capability loop, enabling single-daemon multi-backend aggregation, and expanding Gate-0-audited ecosystem connectors — before flipping the repository Public.

### Batch 5.6-A — Mobile Consumption of `BackendCapabilitiesSnapshot` (Done)
- [x] Consume `getCapabilities()` inside `SessionController` and `DemoClient` on initial connection, reconnect, and daemon hot backend switch (gracefully falling back to permissive defaults when connected to older daemons).
- [x] Enforce the **99% silent daily UI** rule without bloating mobile chrome: hide unsupported controls cleanly (e.g., composer image attachment picker when `imageAttachments` is `unsupported`, cross-engine handoff when `crossEngineHandoff` is unavailable, workspace/tab CRUD when `workspaceHierarchy` is `unsupported`, adaptive delete vs. archive confirmation wording from `deleteSemantics`).
- [x] Deliver the **1% transparent inspection surfaces**: a one-time dismissible onboarding/switch capability summary banner plus an inspectable live **Backend Capability Card** inside the Connection / Host Details surface (`✅`/`🟡`/`⚠️`/`❌`, continuity verdict badge, and concise neutral reasons; bilingual EN/ZH, WCAG AA, `< 600dp` and `>= 600dp`).
- [x] Unit/widget regression tests + independent adversarial review (Rule 6).

### Batch 5.6-B — Single-Daemon Multi-Backend Aggregation (Done)
- [x] Author [ADR 0008](adr/0008-single-daemon-multi-backend-aggregation.md) defining multi-connector routing, deterministic thread/workspace ID namespacing, connector fault isolation (one offline backend never breaks healthy connectors), additive per-connector capability reporting (`connectors[]` on `BackendCapabilitiesSnapshot` while maintaining backward compatibility), and unified mobile Recent feed / task creation semantics.
- [x] Implement `AggregateSessionBackend` in `@kiteon/daemon` with lossless `config.json` migration (single `backend` → multi-connector config while keeping `--backend acp|paseo` CLI flags intact) and hot connector reload reusing `DaemonIdentityHost` (zero mobile re-pairing).
- [x] Upgrade the `127.0.0.1` Desktop Daemon Console to mount, toggle, and inspect multiple connectors concurrently (e.g., Paseo Desktop Bridge + Native ACP + future bridges) over one QR code and one E2EE tunnel, and surface connector origin cleanly on mobile without clutter.
- [x] Automated multi-connector routing/isolation/migration/console tests + independent adversarial review (Rule 6).

### Batch 5.6-C — Gate 0 Ecosystem Audit, Flagship Connectors & Bridge Authoring Guide (Done)
- [x] Conduct an evidence-first Gate 0 official protocol audit of mainstream desktop/CLI coding agent ecosystems — specifically **OpenCode Server (`opencode serve`)**, **Codex (`codex app-server` / `codex-acp`)**, **Claude Code ACP (`claude-agent-acp`)**, and official ZCode desktop protocol status — archived in `docs/gate0-ecosystem-connectors.md` and reflected in [docs/backend-capability-matrix.md](backend-capability-matrix.md).
- [x] Enforce **two-tier verification honesty** (Rules 2 & 3 — zero required maintainer vendor logins): distinguish explicitly between **`Live-Verified`** (end-to-end verified against a real local host) and **`Official-Spec & Contract-Tested`** (implemented strictly from official open-source/public protocol specifications and verified via comprehensive conformance mock-server & E2EE tests).
- [x] Build zero-core-coupling bridges under `packages/bridges/*` for L0-admitted flagship targets per Gate 0 findings (`@kiteon/bridge-opencode`), integrate them into multi-backend `DaemonHub`, console discovery, and `tools/build_daemon_bundle.py`, confirm zero GPL/AGPL dependencies via `tools/license-audit.py`, and author `docs/bridge-authoring-guide.md`.
- [x] Full conformance/bridge/E2EE/bundle tests + independent adversarial review (Rule 6).

### Batch 5.6-D — Final Artifact Refresh, Quality Gate & Human Release Sign-Off (Done)
- [x] Refresh bilingual user docs (`README.md`, `README.zh-CN.md`, `CHANGELOG.md`, `THIRD-PARTY-NOTICES.md`, `AGENTS.md`); Demo Mode screenshots remain accurate for primary surfaces.
- [x] Rebuild signed split Android APKs (`tools/build_release_apks.py`) and cross-platform portable Desktop Daemon bundles (`tools/build_daemon_bundle.py --update-combined-sha256sums`), updating unified `SHA256SUMS`.
- [x] Run full `bash tools/quality_gate.sh` and `python tools/privacy-guard.py --full --check-git-identity`, update [docs/release-checklist-v1.0.md](release-checklist-v1.0.md), and archive [docs/retro/phase-5.6-retro.md](retro/phase-5.6-retro.md).

### Batch 5.6-E — Chinese AI Coding Ecosystem Adaptation & Qwen Code Server Live Continuity Bridge (`v2.3-blueprint`, Done)
- [x] Conduct an evidence-first Gate 0 official protocol audit of major Chinese AI coding tools (**Qwen Code `qwen serve` & `qwen --acp`**, **Kimi Code CLI `kimi acp` & experimental `kimi web`**, **Qoder CLI `qodercli --acp`**, **CodeBuddy Code `codebuddy --acp`**, **iFlow CLI `iflow --experimental-acp`**, and **Trae CLI `traecli acp serve`**) strictly honoring Rule 1 (zero reverse engineering of closed-source GUI IDEs) and Rule 2 (two-tier verification honesty) — archived in [docs/gate0-ecosystem-connectors.md](gate0-ecosystem-connectors.md) and [docs/backend-capability-matrix.md](backend-capability-matrix.md).
- [x] Build zero-core-coupling, zero-external-dependency **`@kiteon/bridge-qwen`** (`packages/bridges/qwen`, `--backend qwen`, `Official-Spec & Contract-Tested`) for Alibaba's Apache-2.0 **Qwen Code Server (`qwen serve`)** HTTP REST + per-session SSE EventBus (`Last-Event-ID`) + multi-client permission mediator, and wire it into `AggregateSessionBackend`, `DaemonHub`, `127.0.0.1` console, discovery, secret masking/redaction, and `tools/build_daemon_bundle.py`.
- [x] Add all 6 verified Chinese native ACP CLI presets (`qwen-code`, `kimi-code`, `qoder-cli`, `codebuddy`, `iflow-cli`, `trae-cli`) to `ACP_ENGINE_PRESETS` for 1-click auto-discovery and mounting under `--backend acp`, plus map `zcode` cleanly to `assets/brand_logos/zhipu.svg` in Kiteon Mobile.
- [x] Complete independent adversarial review (Rule 6), rebuild final signed split Android APKs + portable Desktop Daemon bundles + unified `SHA256SUMS`, and verify 12/12 `tools/quality_gate.sh` + `privacy-guard.py --full --check-git-identity`.

### Batch 5.6-F — Foolproof Guided Pairing Wizard, Managed Local Servers, Windows `.cmd` / ACP `fs` Hardening & Desktop Harness Gate 0 (`v2.4-blueprint`, Done)
- [x] **Open-Source Desktop Harness Gate 0 Audit & DSH ACP Preset**: Conduct evidence-first Gate 0 protocol audits for **DeepSeek Harness (`DSH`, `deepseek-ai/deepseek-harness`, MIT)**, **T3 Code (`pingdotgg/t3code`, MIT)**, and **Orca (`stablyai/orca`, MIT)** under Kiteon's strict structured-protocol red line (zero mobile PTY/xterm); archive verdicts in [docs/gate0-ecosystem-connectors.md](gate0-ecosystem-connectors.md) and [docs/backend-capability-matrix.md](backend-capability-matrix.md); register official **`dsh --profile acp`** in `ACP_ENGINE_PRESETS` (10 turnkey presets total).
- [x] **Windows `.cmd` Safe Spawn, `authMethods` & Sandboxed ACP Client-Side `fs` (`packages/daemon`)**: Fix Windows npm `.cmd` shim launching in `acp-client.ts` (parse node shims directly with `shell: false`, guarded fallback only when metacharacter-safe); parse ACP `initialize` `authMethods` for actionable login diagnostics; implement workspace-jailed `fs/readTextFile` (canonical `realpath` containment + traversal/symlink/sensitive-path guards) and structured-Diff permission-gated `fs/writeTextFile` (`terminal: false` preserved).
- [x] **Dynamic Per-Engine ACP Capabilities & Mobile `verificationTier` Parity (`protocol`, `daemon`, `mobile`)**: Persist real ACP `initialize` `agentCapabilities` (`promptCapabilities.image`, `loadSession`, `authMethods`) per engine in `EventJournal`/`EngineDescriptor`; add additive `verificationTier` (`gate0_verified` | `contract_verified` | `unverified_custom`) across TS/Dart protocol types; consume dynamic per-engine image support in Kiteon Mobile composer and surface `verificationTier` strictly inside the 1% inspection/setup surfaces (Backend Capability Card + New Thread engine picker subtitle, zero daily-chrome clutter).
- [x] **Foolproof 3-Step Guided Pairing Wizard & Managed Local Server Lifecycle (`127.0.0.1` Console & `DaemonHub`)**: Make first-launch / unpaired console default to a 3-step foolproof pairing flow (Step 1: highlight installed local tools with 1-click toggle & optional managed auto-launch for installed `opencode`/`qwen` servers → Step 2: live handshake probe with green/red actionable diagnostics → Step 3: large crisp QR code + optional collapsible Blind Relay), tucking the existing 4-tab console under top-right "Advanced Settings". Managed servers reuse already-running external ports untouched, bind Kiteon-launched servers strictly to `127.0.0.1` with env-injected local auth, terminate cleanly on Daemon exit, and auto-relaunch on next Kiteon boot.
- [x] Complete independent adversarial review (Rule 6), pass 12/12 `tools/quality_gate.sh` + `privacy-guard.py --full --check-git-identity`, and rebuild `v1.0.0` artifacts.

### Batch 5.6-G — Zero-Prerequisite Windows Bundle, Linear Two-Track Onboarding & Minimalist Mobile Pairing (`v2.5-blueprint`, Done — Real-Machine Walkthrough Polish)
- [x] **Batch 1 — Zero-Prerequisite Windows Bundle, Silent Launcher & Desktop Shortcuts**: Upgrade `tools/build_daemon_bundle.py` to support both the lightweight cross-platform portable bundle AND a clean, zero-prerequisite standalone Windows x64 bundle (`kiteon-daemon-<ver>-win-x64.zip`) embedding the official OpenJS-signed MIT Node.js 22 runtime (`runtime/node/node.exe`, verified by SHA-256 + `LICENSE`) with a clean 1-entry root layout, silent zero-black-window launcher (auto-closing healthy console, friendly bilingual error dialog on failure, `--foreground` debug option), and one-click Windows Desktop Shortcut + Start-at-Login APIs/tray actions (`packages/daemon`).
- [x] **Batch 2 — Strictly Linear Two-Track Desktop Onboarding (`127.0.0.1` Console)**: Redesign first-time unpaired console landing into a strictly linear, zero-clutter flow hiding all non-essential technical chrome (top status pills, `127.0.0.1` jargon, `Gate-0` labels, raw commands, 4-tab nav) behind a subtle footer link to the full Advanced Console:
  - **Track A — AI Agent One-Click Setup**: One-click copyable secret-free prompt containing safe local context (install path, `config.json` path, detected tools, optional 4G/5G relay toggle) + live auto-polling that transitions automatically to QR pairing once the user's AI agent completes setup.
  - **Track B — Guided Questionnaire Setup**: Short 2-question intake separating multi-agent desktop hubs (Paseo / OpenCode / Qwen) from single CLI tools (never mixing them side-by-side), plus model/subscription-vs-API recommendation when no tool is installed, auto-skipping the self-check page when all checks pass, minimal centered QR pairing step, and an automatic "Connected ✓" completion screen with desktop shortcut, auto-start, and optional 4G/5G remote setup actions.
- [x] **Batch 3 — Minimalist Mobile Pairing, Gallery QR & Clipboard Auto-Detect (`apps/mobile`)**: Strip jargon (`Daemon`, `kiteon://pair`, `E2EE`) and default-expanded URI form from the primary mobile pairing screen so users see one clear "Scan QR to Connect" CTA; add native photo-gallery QR decoding inside the Apache-2.0 Android `QrScanActivity` (ZXing, zero telemetry) + Flutter fallback; add safe one-tap clipboard detection for `kiteon://pair` URIs without echoing one-time tokens; clarify Host Switcher copy for re-scanning QR to update an existing host's LAN/Relay address.
- [x] Complete independent adversarial review (Rule 6) per batch, pass 12/12 `tools/quality_gate.sh` + `privacy-guard.py --full --check-git-identity`, rebuild final `v1.0.0` signed APKs + portable & standalone Windows daemon bundles + unified `SHA256SUMS`, and pause for explicit human sign-off (Rule 7) → tag `v1.0.0` → flip repository Public → publish GitHub Release.

---

## 4. Phase 6 — `v1.1` Focused Roadmap (Post-v1.0.0)

*Strict focus: extract a shared Bridge SDK & declarative connector registry for open-source desktop harnesses (DSH, T3 Code, `kimi web`), add headless-to-IDE handoff ergonomics, polish daily-driver UX, add opt-in zero-plaintext BYO wake-up alerts, and prepare iOS/mesh connectivity — without feature bloat.*

1. **`@kiteon/bridge-sdk`, Declarative Connector Registry & Flagship Open-Source Desktop Harness Bridges**:
   - Extract shared `@kiteon/bridge-sdk` (loopback/IPv6/SSRF guards, bounded HTTP/SSE/WS clients, monotonic `seq`/`syncEpoch` state machine, multi-client permission mediator) and a declarative Connector Manifest registry (supporting official built-in bridges and explicit user-configured local npm bridge packages — never auto-executing untrusted plugin directories).
   - Ship first-class `🔗 Live Desktop Continuity` bridges for **DeepSeek Harness (`DSH`, `dsh web`)** and **T3 Code (`t3 serve`)**, plus **Kimi Web Server (`kimi web`)** once upstream stabilizes its KAP API (and re-evaluate Orca if upstream ships a full structured non-PTY agent event RPC).
2. **Headless-to-Desktop IDE Handoff & Daily-Driver UX Deep Polish (Restraint-First)**:
   - Add a deterministic, zero-extra-LLM **"Copy Handoff Summary"** action in both Mobile thread menu and Desktop Console so `🧭 Headless Local Host` users can seamlessly paste task goal, modified files, and final summary back into any desktop IDE.
   - **Large-Screen & Foldable Adaptive Cockpit ([ADR 0009](adr/0009-large-screen-foldable-cockpit-and-multi-pane.md))**: Deliver a dedicated 3-batch wide-screen & unfolded-foldable optimization (Batch 1: intent-aware auto-collapsed sidebar on unfold, wide inline Workspace Tab bar, Android official `setSystemGestureExclusionRects` thumb edge handles + safe in-body horizontal gestures + draggable divider, tiered reading width with full-width tables/code, two-column guttered modals/dropdowns, and lightweight keyboard shortcuts; Batch 2: bottom-tabbed Right Companion Inspector for `Diff` / `Subagent` / `Plan`, native `DisplayFeature` hinge alignment, and two-column Split/Unified full-screen `DiffViewerPage`; Batch 3: `1 / 2 / 3 / 4`-pane concurrent multi-session cockpit with row-aware global bottom focus composer, temporary maximize, inspector round-trip, and seamless fold/unfold continuity).
   - Systematic UX refinement driven by real daily-driver usage (scroll/reading ergonomics, Diff readability, reconnect/background-resume smoothness, animation restraint, zero unnecessary chrome).
3. **Optional Zero-Plaintext BYO Wake-Up Notifications**:
   - Add an opt-in, user-configured blind wake-up channel (e.g., user's own `ntfy` / UnifiedPush / Webhook emitting opaque pings such as `"Kiteon: Action needed"` after the 180 s battery-saving background disconnect — zero code plaintext, zero developer servers, zero FCM/HMS telemetry SDKs).
4. **Community Connector Live Field Verification & Ecosystem Expansion**:
   - Promote `Official-Spec & Contract-Tested` bridges to `Live-Verified` with real-world community/maintainer captures and expand turnkey connectors riding the open ACP Registry.
5. **Platform & Mesh Connectivity Expansion**:
   - iOS build, signing, and distribution readiness.
   - Gate 2 evaluation & optional embedded userspace `tsnet` transport plugin (non-VPN-conflicting mobile mesh).

---

## 5. Quality, Review & Release Gates (Always-On)

- Every phase/batch follows [AGENTS.md](../AGENTS.md) Rules 1–8 and [docs/testing-principles.md](testing-principles.md).
- No batch closes without automated tests, `bash tools/quality_gate.sh` green, and an independent adversarial review with all confirmed defects fixed and regression-tested.
- No version bump, release tag, public flip, or release push occurs without explicit human approval (Rule 7).

---

## 6. Long-Term Optional Directions (Unscheduled)

- **`apps/desktop` Native Workbench & DSH Strategic Hypothesis (Dedicated Post-`v1.0.0` Review)**: Retained as an unscheduled long-term exploration with no committed schedule; post-`v1.0.0`, run a dedicated strategic discussion evaluating whether **DeepSeek Harness (`DSH`, MIT / Cordis plugin architecture)** should serve as Kiteon's primary Chinese-market desktop battlefield — and whether any future desktop workbench or companion plugin integration should build on DSH as its skeleton rather than maintaining an independent desktop shell.
- **Lightweight Native System-Tray Wrapper (`.exe` / `.dmg`)**: Optional future polish only if real user feedback shows the portable Node 22+ bundle + OS-native tray + browser console leaves meaningful onboarding friction.

---

## 7. Blueprint Revision Log

| Date | Revision | Summary of Approved Change | Reference |
| :--- | :--- | :--- | :--- |
| `2026-11-26` | `v1.0-plan` | Initial phased roadmap (Phases 0–5) established at repository inception. | [docs/INCEPTION.md](INCEPTION.md), [ADR 0001](adr/0001-architecture-and-modular-boundaries.md) |
| `2026-12-02` | `v2.0-blueprint` | Maintainer-approved strategic alignment ahead of public release: sharpened positioning to Universal E2EE Mobile Cockpit + Desktop Daemon Hub; added 3-part Standard Backend Capability Template & Matrix (elevating Live Desktop Continuity to L1 + headline verdict); codified mobile anti-bloat & desktop modification boundaries; added Phase 5.5 Batch B (Desktop Daemon portable bundle, `127.0.0.1` HTML console, OS-native zero-binary tray, `BackendCapabilitiesSnapshot`); demoted `apps/desktop` to unscheduled long-term optional; established formal living-plan change-control governance. | [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md), [docs/backend-capability-matrix.md](backend-capability-matrix.md) |
| `2026-12-02` | `v2.1-blueprint` | Maintainer-approved refinement following live competitive & network-topology research: expanded Phase 5.5 Batch B console with local engine auto-discovery, user-configurable custom standard ACP commands/presets, and a guided 3-step personal free Cloudflare Workers / Docker Blind Relay wizard ("zero-prerequisite self-setup"); focused Phase 6 (`v1.1`) moat priorities on OpenCode Server (`opencode serve`) & Codex `app-server` live-continuity bridges, single-daemon multi-backend aggregation, and optional zero-plaintext BYO wake-up alerts (`ntfy`/Webhook); clarified stable desktop host execution and non-VPN-conflicting relay differentiators in bilingual READMEs. | [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md) |
| `2026-12-02` | `v2.2-blueprint` | Maintainer-approved pre-public depth expansion (`Phase 5.6`, Batches A–D) ahead of `v1.0.0` publication: pulled forward Mobile consumption of `BackendCapabilitiesSnapshot` (5.6-A), Single-Daemon Multi-Backend Aggregation + `ADR 0008` (5.6-B), and Gate-0-audited ecosystem connectors (`opencode serve`, Codex, Claude Code ACP) + `docs/bridge-authoring-guide.md` with two-tier verification honesty (`Live-Verified` vs `Official-Spec & Contract-Tested`, zero required maintainer logins) (5.6-C), followed by final artifact refresh (5.6-D); kept Phase 6 (`v1.1`) focused on BYO wake-up alerts, daily-driver UX polish, iOS signing, and `tsnet`. | [docs/PROJECT_PLAN.md](PROJECT_PLAN.md) |
| `2026-12-02` | `v2.3-blueprint` | Maintainer-approved pre-public Chinese AI coding ecosystem expansion (`Batch 5.6-E`) ahead of `v1.0.0` publication: Gate 0 official protocol audit of Chinese AI coding agents (Qwen Code, Kimi Code, Qoder CLI, CodeBuddy Code, iFlow CLI, Trae CLI; deferring experimental `kimi web` to `v1.1` and preserving Rule 1 zero-reverse-engineering boundary on closed-source IDEs), zero-dependency `@kiteon/bridge-qwen` (`--backend qwen`, `Official-Spec & Contract-Tested`) for Apache-2.0 `qwen serve` Live Desktop Continuity, 6 verified Chinese CLI presets in `ACP_ENGINE_PRESETS`, `zcode` brand logo mapping, and refreshed `v1.0.0` release bundles. | [docs/gate0-ecosystem-connectors.md](gate0-ecosystem-connectors.md), [docs/backend-capability-matrix.md](backend-capability-matrix.md) |
| `2026-12-02` | `v2.4-blueprint` | Maintainer-approved deep strategic alignment (`Batch 5.6-F` & `v1.1` refresh): elevated open-source multi-agent desktop harnesses (**DSH**, **T3 Code**) to first-class bridge tier while preserving the strict structured-protocol red line (zero mobile PTY/xterm; Orca held pending structured non-PTY RPC); added final pre-`v1.0.0` hardening Batch 5.6-F restoring the foolproof 3-step guided pairing wizard default view + managed loopback local server auto-launch/cleanup/next-boot relaunch (`opencode serve`, `qwen serve`), fixing Windows `.cmd` npm CLI spawning, adding `authMethods` detection + workspace-jailed `fs/readTextFile` + structured-Diff permission-gated `fs/writeTextFile`, propagating dynamic per-engine ACP capabilities & `verificationTier` across TS/Dart wire protocol (99%/1% mobile UI), archiving DSH/T3 Code/Orca Gate 0 audits, and adding `dsh --profile acp` preset; updated `v1.1` with `@kiteon/bridge-sdk` + declarative Connector Manifest + explicit npm bridge package loading, DSH & T3 Code flagship bridges, deterministic Headless-to-IDE Copy Handoff Summary, and recorded the post-`v1.0.0` DSH strategic skeleton review. | [docs/PROJECT_PLAN.md](PROJECT_PLAN.md), [docs/gate0-ecosystem-connectors.md](gate0-ecosystem-connectors.md), [docs/backend-capability-matrix.md](backend-capability-matrix.md) |
| `2026-12-03` | `v2.5-blueprint` | Maintainer-approved real-machine onboarding polish (`Batch 5.6-G`) ahead of `v1.0.0` publication: expanded Desktop Daemon distribution to pair the lightweight Node 22+ cross-platform portable bundle with a zero-prerequisite standalone Windows x64 bundle embedding the official OpenJS-signed MIT Node 22 runtime + silent background launcher + one-click Desktop Shortcut / Start-at-Login helpers; redesigned first-time unpaired Desktop Console landing into a strictly linear, zero-clutter two-track flow (Track A: AI Agent One-Click Setup with secret-free prompt + live status polling; Track B: Guided Questionnaire separating multi-agent desktop hubs from single CLI tools, auto-skipping clean self-checks, minimalist QR pairing, and automatic Connected completion screen); simplified Kiteon Mobile pairing to a single scan CTA with Apache-2.0 gallery QR import and safe clipboard auto-detection. | [docs/PROJECT_PLAN.md](PROJECT_PLAN.md), [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md) |
| `2026-12-03` | `v2.6-blueprint` | Maintainer-approved `v1.1` Large-Screen & Foldable Adaptive Cockpit initiative (`ADR 0009`, 3 sequential batches): intent-aware unfold sidebar collapse, wide Row-2 inline Workspace Tab strip, official Android `setSystemGestureExclusionRects` thumb edge handles + safe in-body gestures + draggable divider, tiered reading width with full-width Markdown tables/code, two-column guttered modals/dropdowns, bottom-tabbed Right Companion Inspector (`Diff`/`Subagent`/`Plan`) with native `DisplayFeature` hinge alignment and two-column Split/Unified full-screen `DiffViewerPage`, and `1/2/3/4`-pane concurrent multi-session cockpit with row-aware global bottom focus composer, fold continuity, and lightweight external keyboard shortcuts (deferring Tabletop half-fold). | [ADR 0009](adr/0009-large-screen-foldable-cockpit-and-multi-pane.md), [docs/PROJECT_PLAN.md](PROJECT_PLAN.md) |
