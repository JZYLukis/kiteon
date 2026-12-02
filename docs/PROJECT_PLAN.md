# Kiteon Development Plan & Milestones

> **Principle**: Build in vertical slices with clear phase exit gates. Prioritize **Core Protocol + Lightweight Daemon + Modular ACP Adapters + Native Mobile (Flutter)** in Phases 1–2, then expand to **Desktop + Cross-Engine Handoff** (Phase 3) and **Zero-Server Public Relay** (Phase 4).

---

## Phase 0 — Verification & Clean Repository Bootstrap (Done)

- [x] **Gate 0**: Real-machine protocol probe of `agy acp` (1.5.13) and `zcode app-server` (0.18.0); capability matrix & Windows caveats archived in [gate0-protocol-verification.md](gate0-protocol-verification.md).
- [x] **Gate 1**: Architecture & modular building blocks recorded in [ADR 0001](adr/0001-architecture-and-modular-boundaries.md) — standalone lightweight `packages/daemon`, pluggable standalone stdio ACP adapters (`packages/adapter-sdk` + `packages/adapters/*`), mobile-first Phase 1–2, desktop deferred to Phase 3.
- [x] **Gate 3**: Clean Route-A repository initialized with Apache-2.0 `LICENSE`, `NOTICE`, full-stack `.gitignore`, `AGENTS.md`, bilingual `README`, `tools/privacy-guard.py` (generic rules + gitignored local pattern file), and versioned git hooks.

---

## Phase 1 — Core Skeleton & Minimal E2EE LAN Loop (MVP v0.1) (Done)

**Goal**: Prove the entire local-first chain end-to-end on LAN before porting rich UI polish.

### Deliverables
1. **`packages/protocol`**:
   - [x] Define v1 JSON wire schema: `Thread`, `EngineSegment` (`1 Thread : N ACP Sessions`), monotonic `seq` event envelope (`thought_chunk`, `message_chunk`, `tool_call`, `tool_call_update`, `permission_request`, `permission_resolved`, `usage_update`, `commands_update`, `turn_completed`) and thread status updates (`thread_updated`), client commands (`send_prompt`, `cancel_turn`, `reply_permission`, `set_mode`, `set_config_option`), and application-layer E2EE envelope (pinned Ed25519 + ephemeral X25519 + HKDF-SHA256 + AES-256-GCM).
   - [x] Provide parity test vectors shared between TypeScript and Dart (`packages/protocol/test-vectors/e2ee-v1.json`).
2. **`packages/daemon` (Minimal)**:
   - [x] Spawn & supervise standard stdio ACP servers (`agy acp --stdio --disable-telemetry` first), including Windows path normalization (`C:\...`, `/C:/...`, URL-encoded drive letters).
   - [x] Persist ordered session events locally with strictly monotonic `seq` for lossless reconnect delta sync.
   - [x] Expose local LAN WebSocket server with mandatory application-layer E2EE and QR pairing token exchange.
3. **`apps/mobile/packages/kiteon_client` + Minimal Flutter Shell (`apps/mobile`)**:
   - [x] Standalone UI-agnostic Dart package implementing E2EE framing, pairing, reconnect, and `seq` delta replay.
   - [x] Minimal Flutter UI supporting: QR pair → encrypted LAN connect → send prompt → stream thought & message chunks → approve/reject tool permission → cancel in-flight turn → reconnect without frame loss.

### Exit Criteria
- [x] Real `agy acp` conversation completes over encrypted LAN from Flutter client: prompt → streaming thought/text → tool permission approval → cancel → disconnect/reconnect with zero lost events.
- [x] Protocol parity tests (TS & Dart), daemon state-machine tests, and `privacy-guard` all green.
- [x] Write `docs/retro/phase-1-retro.md`.

---

## Phase 2 — Native Mobile Experience & Selective UI Reuse (Done)

**Goal**: Bring `apps/mobile` to polished, daily-driver native quality by cleanly integrating high-value original Flutter UI/UX components decoupled from legacy protocols.

### Deliverables
1. **Clean Selective Reuse (Zero legacy protocol or vendor coupling)**:
   - [x] Light-first physical surface design system, bilingual l10n (`en` / `zh-CN`), and `600dp` responsive layout (narrow single-pane / wide dual-pane).
   - [x] Anchored chat list (anti-jump scrolling), Markdown + syntax highlighting, inline & full-screen Diff viewer, in-session search, draft persistence, offline send queue, screenshot annotation & image attachments, app lock (`FLAG_SECURE` / iOS privacy veil), and OS backup exclusion. *(Note: system speech input uses native OS keyboard dictation rather than a custom microphone permission flow; tracked as optional post-Phase 2 polish if needed.)*
   - [x] Offline demo fixture mode for deterministic automated UI and visual baseline regression testing.
2. **Mobile Power & Instant-Resume Architecture**:
   - [x] Local SWR cache for instant first-frame paint + background `seq` catch-up.
   - [x] Active platform network-change listeners (Wi-Fi ↔ cellular) to rebuild stale sockets cleanly *(delivered in Phase 4 Batch 3 alongside LAN-vs-relay transport racing)*.
   - [x] Background short grace window (75 s) followed by clean disconnect into deep sleep; lightweight local notifications for pending approvals or turn completion.

### Exit Criteria
- [x] Daily-driver mobile UX verified across narrow single-pane and wide dual-pane layouts.
- [x] Behavioral regression suite + visual baseline checks + full license audit of Flutter dependencies green.
- [x] Write `docs/retro/phase-2-retro.md`.

---

## Phase 3 — Modular ACP Adapters, Same-Thread Multi-Engine Handoff & Desktop Workbench (Batches 1–2 Done; Desktop Deferred)

**Goal**: Deliver Kiteon's two biggest architectural differentiators — reusable standalone ACP adapters for non-ACP engines, same-thread cross-engine handoff, and seamless desktop + mobile sync.

### Deliverables
1. **`packages/adapter-sdk` & `packages/adapters/zcode-acp`**:
   - [x] Extract reusable stdio ACP server SDK (JSON-RPC framing, capability negotiation, Windows path normalizer, reverse-RPC helper, clean subprocess shutdown).
   - [x] Build standalone `zcode-acp` stdio ACP server wrapping `zcode app-server` (handling provider config injection, non-`jsonrpc` Zod wire format, reverse requests like `session/requestRuntimePreferences`, `session/subscribe`, and projection diffing into standard ACP `session/update` chunks).
   - [x] Verify `zcode-acp` works both inside `Kiteon Daemon` and standalone inside external ACP clients.
2. **Same-Thread Multi-Engine Handoff (`1 Thread : N ACP Sessions`)**:
   - [x] Switch engine mid-thread (e.g., Engine A architecture/plan → Engine B implementation → Engine A final review).
   - [x] Daemon spawns target ACP engine in the same workspace, injects compact high-signal handoff context (recent messages + workspace diff summary + user note), and renders a lightweight divider chip in the unified timeline.
3. **`apps/desktop` (Desktop Workbench)** *(Deferred per maintainer priority)*:
   - [ ] Finalize desktop implementation choice via ADR (informed by real-world trials).
   - [ ] Connect `apps/desktop` to the same `packages/daemon` so desktop and mobile stay 100% live-synchronized, including shared permission arbitration.

### Exit Criteria
- [ ] End-to-end desktop + mobile journey *(deferred with `apps/desktop`)*.
- [x] Standalone `zcode-acp` passes ACP conformance test suite independently of `Kiteon Daemon`.
- [ ] Write `docs/retro/phase-3-retro.md` *(deferred until `apps/desktop` closes Phase 3)*.

---

## Phase 4 — Zero-Server Public Connectivity (BYO E2EE Blind Relay) (Done)

**Goal**: Enable seamless remote control from cellular / external networks with zero developer-operated servers and zero plaintext exposure.

### Deliverables
1. **`packages/relay`**:
   - [x] Stateless zero-knowledge E2EE blind WebSocket relay supporting both **Cloudflare Workers (Durable Objects)** and **self-hosted Docker**, plus custom user-supplied `wss://` tunnel URLs (see [ADR 0003](adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)).
2. **Transport Racing & Resilience**:
   - [x] Daemon outbound relay uplink (`--relay`, `--relay-token` / `KITEON_RELAY_TOKEN`) sharing `KiteonSessionRouter` with LAN WebSocket transport.
   - [x] Mobile Happy-Eyeballs LAN-head-start (`400 ms`) + Blind Relay racing (fastest authenticated pinned handshake wins; loser immediately disposed) and native Android `ConnectivityManager.NetworkCallback` debounced recovery.
3. **Security & Privacy Hardening**:
   - [x] Automated Node, cross-language Dart, and Android emulator packet-capture verification confirming relay sees zero plaintext prompts, replies, reasoning, diffs, or raw pairing tokens.
   - [x] Permissive dependency license discipline (zero GPL/AGPL) and full-repo `privacy-guard --full` verification.

### Exit Criteria
- [x] Remote blind relay E2EE flow verified end-to-end across Node, Dart `kiteon_client`, and Android API 36 emulator with zero plaintext leakage *(physical-device cellular validation pending user hardware connection)*.
- [x] Write [docs/retro/phase-4-retro.md](retro/phase-4-retro.md).

---

## Phase 5 — Public Open-Source Release (v1.0) & v1.1 Backlog (Done — v1.0.0 Published)

### Deliverables
1. [x] Finalize Kiteon brand visual identity: project & app logo mark (`assets/brand/*`), adaptive Android & iOS mobile app icons, and final Teal brand accent color token (`#0F766E` light / `#14B8A6` & `#2DD4BF` dark, WCAG AA frozen in `apps/mobile/test/theme_freeze_test.dart`).
2. [x] Complete bilingual `README.md` / `README.zh-CN.md`, self-hosted relay guides (`packages/relay/README.md` + `README.zh-CN.md`), adapter authoring guide (`docs/adapter-authoring-guide.md` + `packages/adapter-sdk/README.md`), Paseo bridge guide (`packages/bridges/paseo/README.md`), `CONTRIBUTING.md`, `CONTRIBUTING.zh-CN.md`, `SECURITY.md`, `CHANGELOG.md`, `THIRD-PARTY-NOTICES.md`, synthetic Demo Mode screenshots, GitHub Actions CI & release-asset verification, and `docs/release-checklist-v1.0.md`.
3. [x] Build and pass unified `tools/quality_gate.sh` (privacy guard unit + HEAD + worktree audits, `tools/license-audit.py` across 174 Node/Dart/Gradle dependencies, Node workspaces build/typecheck/tests, Dart `kiteon_client` analyze/tests, Flutter mobile analyze + 173 unit/behavioral/WCAG/responsive tests) and write [docs/retro/phase-5-retro.md](retro/phase-5-retro.md).
4. [x] Execute explicit human release checklist ([docs/release-checklist-v1.0.md](release-checklist-v1.0.md)) → bump to `v1.0.0` → build signed split APKs → flip repository to Public → publish `v1.0.0`.
5. **v1.1 Backlog (Deferred)**:
   - Gate 2 evaluation & optional embedded userspace `tsnet` transport plugin (non-VPN-conflicting mobile mesh).
   - Additional turnkey engine presets (`codex-acp`, `claude-agent-acp`, `opencode acp`, and community adapters).
