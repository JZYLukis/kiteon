# ADR 0007: Universal Mobile Cockpit Positioning, Desktop Daemon Hub, Standard Capability Contract & Living-Plan Governance

- **Status**: Accepted
- **Date**: 2026-12-02
- **Deciders**: Maintainer
- **Related**:
  - [ADR 0001: Architecture & Modular Boundaries](0001-architecture-and-modular-boundaries.md)
  - [ADR 0002: Protocol & E2EE Design](0002-protocol-and-e2ee-design.md)
  - [ADR 0003: Zero-Knowledge Blind Relay & Transport Racing](0003-zero-knowledge-blind-relay-and-transport-racing.md)
  - [ADR 0005: Pluggable Daemon Backend & Paseo Bridge](0005-pluggable-daemon-backend-and-paseo-bridge.md)
  - [ADR 0006: Optional Project/Workspace Hierarchy & Collapsible Tab Switcher](0006-optional-workspace-hierarchy-and-tab-switcher.md)
  - [ADR 0008: Single-Daemon Multi-Backend Aggregation](0008-single-daemon-multi-backend-aggregation.md)
  - [ADR 0009: Large-Screen & Foldable Adaptive Cockpit, Companion Inspector & Multi-Pane Sessions](0009-large-screen-foldable-cockpit-and-multi-pane.md)
  - [Standard Backend Capability Template & Compatibility Matrix](../backend-capability-matrix.md)
  - [Project Development Blueprint & Roadmap](../PROJECT_PLAN.md)

---

## 1. Context

During final review ahead of Kiteon's public open-source release, three strategic realities crystallized from building and using `v1.0.0`:

1. **Positioning sharpness ("One Mobile Cockpit for Any Desktop Agent")**:
   - On desktop, developers freely mix and switch between AI coding agents and desktop hosts (standard ACP CLIs, standalone adapters such as `zcode-acp`, and full desktop hosts such as Paseo). Forcing users to abandon their desktop workflow raises adoption friction needlessly.
   - On mobile, however, users do **not** want five fragmented companion apps with inconsistent diff viewers, permission prompts, reconnect behavior, and vendor clouds.
   - Kiteon's true superpower is keeping **one consistent, deeply polished, E2EE native mobile cockpit** (`Kiteon Mobile`) while connecting to **any compliant desktop host or local agent** through pluggable connectors mounted on a local **`Kiteon Daemon` Hub**.
2. **Protecting Mobile Simplicity via a Desktop Daemon Hub & Restraint Discipline**:
   - Heavy host setup, QR pairing, backend connector selection, blind-relay configuration, capability inspection, device revocation, and diagnostics belong on the **desktop host side**, not inside the mobile app.
   - Requiring end users to clone a monorepo and type long CLI flags creates an unnecessary onboarding cliff and leaks configuration complexity into mobile UX.
   - At the same time, adding a heavyweight desktop shell (Electron/Tauri) solely for daemon administration would add packaging, signing, and maintenance bloat out of proportion to its job.
3. **Transparent Capability Alignment Across Heterogeneous Desktop Protocols**:
   - Different desktop hosts expose materially different official protocols (some provide live bidirectional desktop GUI session continuity; others expose headless CLI/ACP execution; some support Git worktrees or provider usage telemetry while others do not).
   - Without a formal, standardized **Backend Capability Template** and a single-source-of-truth runtime contract (`BackendCapabilitiesSnapshot`), users cannot tell at a glance what works or does not work on a given backend, and contributors risk leaking single-vendor workarounds into mobile UI.

---

## 2. Decisions

### 2.1 Product Positioning & Role Separation

1. **Primary Identity**: Kiteon is an open-source (Apache-2.0), local-first, zero-telemetry, **end-to-end encrypted universal mobile cockpit for any local AI coding agent — scaling from focused slab phones to foldable & tablet multi-pane supervision** ("Switch desktop tools freely; keep one consistent Kiteon on your phone").
2. **Clean Two-Tier System Division**:
   - **`Kiteon Mobile` (Invariant Away-from-Desk Cockpit)**: Routes all agent sessions, prompts, code diffs, and approvals exclusively through `Kiteon Daemon` over `kiteon-e2ee-v1` (LAN head-start + self-hosted blind relay), with zero telemetry and no silent background outbound calls while cleanly supporting explicitly user-configured or user-triggered mobile utilities (e.g., optional HTTPS quota queries, BYO wake-up alerts, or opening external links/media; see [SECURITY.md](../../SECURITY.md)). Focuses relentlessly on daily-driver UX polish across mobile form factors (reading, Diff inspection, permission approvals, offline drafts/queue, `< 600dp` single-pane and `>= 600dp` wide/foldable dual-pane, plus on `main` / upcoming `v1.1` docked `Diff`/`Subagent`/`Plan` companion inspector, physical hinge alignment, and `1/2/3/4`-pane concurrent sessions per [ADR 0009](0009-large-screen-foldable-cockpit-and-multi-pane.md), reliability). Never embeds protocol-specific host glue or heavy administrative screens.
   - **`Kiteon Daemon` (Desktop Universal Connection Hub)**: Acts as the single local "connector hub / power strip" on the developer's computer (supporting single or simultaneous connectors via `AggregateSessionBackend` per [ADR 0008](0008-single-daemon-multi-backend-aggregation.md)). Owns Ed25519 host identity, pairing trust store, blind relay uplink (with `--local-only` loopback-only mode for untrusted Wi-Fi), monotonic `seq` sync, pluggable backend connectors, capability reporting, diagnostics, and local browser-based administration. Switching or toggling backends preserves the same `DaemonIdentityHost` so paired phones reconnect without re-pairing.
3. **Status of `apps/desktop`**: A full native Kiteon Desktop IDE/workbench is **not** a v1.0/v1.1 goal and is retained only as an unscheduled long-term optional direction. Deferring it is a deliberate product choice to avoid competing with users' preferred desktop environments.

### 2.2 Standard 3-Part Backend Capability Template & Single Source of Truth

Every current and future backend connector MUST be evaluated and documented using the standardized three-part template defined in [docs/backend-capability-matrix.md](../backend-capability-matrix.md):

1. **Part 1 — Headline Continuity Verdict & Protocol Provenance**:
   - Classifies every backend immediately at the top as either:
     - **`Live Desktop Continuity`** (work at desk -> step away and continue the exact same live session on mobile -> return to desk seamlessly), or
     - **`Headless Local Host`** (shares the exact local repo/filesystem and subscriptions via official CLI/ACP, while managing its own conversation timeline separate from a closed-source desktop GUI).
   - Declares the exact official protocol/SDK used (zero reverse engineering).
2. **Part 2 — Five-Grade Tiered Capability Matrix**:
   - Standardized grades: `Native`, `Emulated`, `Partial`, `Unsupported`, `Unverified` (evidence-first per Rule 2; never mark unverified items as supported).
   - **L0 (Admission Baseline — Minimal Dialog Loop)**: Compliant access, session CRUD, text streaming + turn cancellation, disconnect recovery (`seq` / `syncEpoch`).
   - **L1 (Core Away-from-Desk Coding Experience — 5 Pillars)**:
     1. **Live Desktop Continuity** (desk <-> mobile shared timeline & synchronized permission resolution)
     2. **Process Transparency** (reasoning stream + structured tool call cards)
     3. **Structured Code Diff** (inline / full-screen old-vs-new inspection)
     4. **Permission Approval & Interactive Prompts** (tool approvals + structured questions/plan confirmation)
     5. **Runtime Controls** (engine/model catalog, mode switching, model/reasoning-depth controls)
   - **L2 (Capability-Negotiated Extensions)**: Image attachments, upward history pagination, slash commands & context-window usage, `Project -> Workspace -> Tab` hierarchy & Git worktree CRUD, same-thread cross-engine handoff (`1 Thread : N Engines`), and provider usage/quota quick view.
3. **Part 3 — Built-in Kiteon Invariants & Mobile Restraint Red Lines**:
   - Explicitly separates invariants provided automatically by Kiteon (`kiteon-e2ee-v1`, blind relay, LAN racing, offline send queue, per-thread drafts, in-session search, SWR paint, adaptive single-pane & wide/foldable multi-pane layout, app lock, zero telemetry & no silent background outbound calls) from backend responsibilities.
   - Explicitly codifies **Mobile Out-of-Scope Red Lines**: no mobile code editor / full file-tree IDE, no interactive PTY/xterm terminal emulator, no all-in-one IM/office suite, and no unabstracted single-vendor panels cluttering the primary UI.
4. **Runtime Single Source of Truth (`BackendCapabilitiesSnapshot`)**:
   - Each `KiteonSessionBackend` exposes a structured `getCapabilities()` snapshot aligned 1-to-1 with the capability template (wire-additive and backward-compatible). Both the Desktop Daemon Console and Kiteon Mobile (shipped in `v1.0.0`) render directly from this snapshot rather than hardcoding backend names.

### 2.3 Desktop Host Modification Boundary

When an upstream desktop host's official protocol lacks a capability in L1/L2, Kiteon follows a strict **zero-invasive three-step ladder** by default:

1. **Step 1 (Preferred)**: Lossless emulation in Kiteon's external connector/bridge/adapter layer with zero changes to the desktop host.
2. **Step 2 (Open-Source Upstreams)**: Author a sanctioned plugin using the upstream host's official plugin API, or submit a clean upstream PR.
3. **Step 3 (Default Fallback)**: Honestly mark the capability `Unsupported` / `Partial` in the capability matrix and degrade gracefully in UI.

- **Hard Red Line**: Never reverse-engineer, binary-patch, or inject into closed-source desktop applications.
- **Gated Exception (Core Permissive Open-Source Hosts)**: For a strictly limited handful of high-value, permissively licensed (`MIT` / `Apache-2.0`) open-source desktop hosts, Kiteon retains the option to maintain an official companion plugin or tracked integration outside `@kiteon/daemon` core, subject to explicit maintainer approval and license compliance (Rule 2). Core daemon and mobile layers must remain zero-coupled to any upstream host.

### 2.4 Mobile Restraint, UI Degradation Compromise & Pluginization Boundary

1. **Balanced UI Degradation ("Silent Daily UX, Transparent Inspection")**:
   - **99% Daily Surfaces (Silent)**: Unsupported L1/L2 controls are hidden cleanly from primary reading/chat surfaces — no disabled-button clutter and no nagging banners.
   - **1% Setup & Inspection Surfaces (Transparent)**:
     - The Desktop Daemon Console renders the complete live **Backend Capability Card** before/during pairing so users know exact capabilities upfront.
     - Kiteon Mobile (shipped in `v1.0.0`) shows a single dismissible onboarding summary on first pair / backend switch and keeps the full live **Backend Capability Card** one tap away inside the connection-status details sheet.
2. **Pragmatic Anti-Bloat Gate**:
   - New mobile capabilities are evaluated against two explicit rulers: **(a) real user value in away-from-desk coding workflows** and **(b) visual/cognitive impact on core mobile UI**.
   - Single-vendor or specialized capabilities must never pollute default core chrome; they must be opt-in / capability-gated.
3. **Where Pluginization Lives**:
   - **Host / Daemon Side = Real Plugin & Connector Ecosystem**: Desktop bridges, ACP adapters, and future community host connectors live and install on the Node.js `Kiteon Daemon` side.
   - **Mobile Side = Lean Native Core + Declarative Slots + Toggleable Optional Modules**: Mobile renders backend-declared parameters through generic declarative schemas (`ConfigOption`, `InteractionQuestion`, capability cards) and optional user-toggleable modules. Kiteon Mobile **will NOT** download or execute dynamic runtime UI plugin code (preserving AOT performance, supply-chain auditability, security, and future iOS compliance).

### 2.5 Desktop Daemon Visual Console, Zero-Binary OS Tray & Security Invariants

To keep host configuration, pairing, and troubleshooting off the phone while avoiding heavy desktop frameworks and unsigned native wrapper binaries:

1. **Cross-Platform Portable & Zero-Prerequisite Standalone Distribution (`v2.5-blueprint` amendment)**: Build both (a) a lightweight cross-platform portable desktop daemon bundle (`.zip` / `.tar.gz`, requiring Node 22+) and (b) a zero-prerequisite standalone Windows x64 bundle (`kiteon-daemon-<ver>-win-x64.zip`) that embeds the official OpenJS-signed MIT Node.js 22 runtime (with SHA-256 verification and Node `LICENSE` preserved) alongside a clean single-entry silent launcher and optional Desktop Shortcut / Start-at-Login helpers — eliminating environment prerequisites and scary terminal windows without shipping heavy Electron shells or unsigned native wrapper `.exe` binaries.
2. **Router-Style Local Browser Console (`node:http`, Zero New Dependencies)**:
   - Served directly by `kiteon-daemon` in Kiteon's light-first Teal visual system (EN/ZH bilingual), designed around **low-friction, zero-developer-server self-setup**.
   - First-time unpaired launches present a strictly linear, minimal two-track onboarding flow (**AI Agent One-Click Setup** with a secret-free prompt + live auto-polling, or **Guided Questionnaire Setup** cleanly separating multi-agent desktop hubs from single CLI tools before QR pairing and completion), while keeping the full 4-tab Advanced Console one click away: automatic discovery of installed local compliant hosts/engines (Paseo, OpenCode, Qwen, `agy`, `zcode`, and standard ACP CLIs), user-configurable custom standard ACP commands/presets, a **guided 3-step personal Blind Relay wizard** (user's own free Cloudflare Workers account or Docker/custom `wss://`, with live connectivity check — never occupying the phone's VPN slot), crisp vector SVG QR pairing & copyable URI, live LAN/Relay/connected-device status & one-tap device revocation, visual backend switching & persisted `config.json` (reusing `DaemonIdentityHost` so switching backends never forces mobile re-pairing), live **Backend Capability Card**, and local engine probe + redacted live logs.
3. **Zero-Binary OS-Native Lightweight System Tray**:
   - Indicates live daemon status and provides quick actions (`Open Console`, `Pairing QR`, live status summary, `Quit Daemon`) without bundling opaque precompiled third-party tray binaries.
   - Implemented via auditable OS-native scripting bridges: Windows built-in `powershell.exe` + `.NET NotifyIcon`, macOS built-in `osascript` + AppKit `NSStatusBar`, and graceful headless fallback on Linux/SSH/CI (`--no-tray`).
   - Protected by a per-`--data-dir` single-instance lock so relaunching focuses/opens the running console instead of colliding on ports.
4. **Non-Negotiable Local Console Security Invariants**:
   - **Loopback-only binding**: Hardcoded to `127.0.0.1` (never `0.0.0.0`); mobile clients continue connecting exclusively through the mandatory `kiteon-e2ee-v1` WebSocket transport.
   - **CSPRNG Launch Token & Cookie Exchange**: Each daemon launch generates a high-entropy random token exchanged once for an `HttpOnly; SameSite=Strict` session cookie (with `Cache-Control: no-store`) and immediately stripped from the browser URL bar.
   - **Anti-DNS-Rebinding, Cross-Port CSRF & Browser Hardening**: Because browsers share cookies across ports on `127.0.0.1`/`localhost` even with `SameSite=Strict`, every console request strictly validates `Host` (`127.0.0.1:<port>` / `localhost:<port>`), and every mutating request strictly requires `Origin` to match the exact `http://127.0.0.1:<port>` or `http://localhost:<port>` origin (rejecting missing or cross-port `Origin` headers). All console responses emit strict security headers: `Content-Security-Policy: default-src 'self'; frame-ancestors 'none'`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`, and `Cache-Control: no-store`.
   - **Secret Hygiene & Least-Privilege Persistence**: Persisted host configuration (`config.json`) uses restrictive `0o600` POSIX permissions (matching `EventJournal`), while preserving environment-variable secret injection (`KITEON_RELAY_TOKEN`, `PASEO_PASSWORD`) so users are never forced to write secrets to disk. Relay tokens and bridge passwords are displayed only as masked placeholders in UI, never echoed back in API responses, and automatically scrubbed from diagnostic log streams.

### 2.6 Living-Plan Change-Control Governance

[docs/PROJECT_PLAN.md](../PROJECT_PLAN.md), this ADR, and [docs/backend-capability-matrix.md](../backend-capability-matrix.md) together serve as Kiteon's authoritative **Living Development Blueprint**.

- The blueprint is intentionally **not frozen forever** — real-world implementation feedback may warrant adjustments.
- However, **no contributor or automated workflow may silently deviate from or amend** Kiteon's product positioning, capability tiering (L0/L1/L2), mobile restraint red lines, desktop modification boundary, security invariants, or phase deliverables during implementation.
- Any proposed change MUST follow a three-step change-control loop:
  1. **Explicit Discussion**: Surface the concrete trade-off, evidence, and impact clearly before changing direction.
  2. **Explicit Human Approval**: Obtain clear maintainer sign-off before editing the blueprint or diverging in code.
  3. **Recorded Revision**: Update the blueprint revision log (and add/supersede an ADR for architectural changes) so future sessions inherit the exact approved truth.

---

## 3. Consequences

- **Positive**:
  - Eliminates expectation mismatch around `apps/desktop` while sharpening Kiteon's unique market slot ("One E2EE Mobile Cockpit for Any Desktop AI Coding Agent").
  - Gives every current and future desktop integration an unambiguous, scannable capability scorecard backed by runtime code.
  - Moves pairing, diagnostics, and backend configuration to a secure, zero-bloat desktop console + tray so `Kiteon Mobile` stays relentlessly crisp and uncluttered.
  - Prevents scope creep and silent architectural drift across long-lived AI-assisted sessions.
- **Trade-offs**:
  - Shipping the Desktop Daemon Portable Bundle, `127.0.0.1` Console, OS Tray, and `BackendCapabilitiesSnapshot` adds one final focused pre-public engineering batch (Phase 5.5 Batch B) before tagging `v1.0.0` and flipping the repository Public.
  - OS-native tray scripts require careful platform-specific testing and clean fallback handling on headless/minimal Linux environments.
