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
   - [x] Define v1 JSON wire schema: `Thread`, `EngineSegment` (`1 Thread : N ACP Sessions`), monotonic `seq` event envelope (`thought_chunk`, `message_chunk`, `tool_call`, `tool_call_update`, `permission_request`, `permission_resolved`, `usage_update`, `commands_update`, `status_change`, `turn_finished`), client commands (`send_prompt`, `cancel_turn`, `permission_reply`, `set_mode`, `set_config_option`), and application-layer E2EE envelope (pinned Ed25519 + ephemeral X25519 + HKDF-SHA256 + AES-256-GCM).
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
   - [ ] Active platform network-change listeners (Wi-Fi ↔ cellular) to rebuild stale sockets cleanly *(deferred to Phase 4 alongside LAN-vs-relay transport racing)*.
   - [x] Background short grace window (75 s) followed by clean disconnect into deep sleep; lightweight local notifications for pending approvals or turn completion.

### Exit Criteria
- [x] Daily-driver mobile UX verified across narrow single-pane and wide dual-pane layouts.
- [x] Behavioral regression suite + visual baseline checks + full license audit of Flutter dependencies green.
- [x] Write `docs/retro/phase-2-retro.md`.

---

## Phase 3 — Modular ACP Adapters, Same-Thread Multi-Engine Handoff & Desktop Workbench

**Goal**: Deliver Kiteon's two biggest architectural differentiators — reusable standalone ACP adapters for non-ACP engines, same-thread cross-engine handoff, and seamless desktop + mobile sync.

### Deliverables
1. **`packages/adapter-sdk` & `packages/adapters/zcode-acp`**:
   - Extract reusable stdio ACP server SDK (JSON-RPC framing, capability negotiation, Windows path normalizer, reverse-RPC helper, clean subprocess shutdown).
   - Build standalone `zcode-acp` stdio ACP server wrapping `zcode app-server` (handling provider config injection, non-`jsonrpc` Zod wire format, reverse requests like `session/requestRuntimePreferences`, `session/subscribe`, and projection diffing into standard ACP `session/update` chunks).
   - Verify `zcode-acp` works both inside `Kiteon Daemon` and standalone inside external ACP clients.
2. **Same-Thread Multi-Engine Handoff (`1 Thread : N ACP Sessions`)**:
   - Switch engine mid-thread (e.g., Gemini architecture/plan → GLM-5.4 implementation → Gemini final review).
   - Daemon spawns target ACP engine in the same workspace, injects compact high-signal handoff context (latest plan + decision summary + current `git diff` + prior log pointer), and renders a lightweight divider chip in the unified timeline.
3. **`apps/desktop` (Desktop Workbench)**:
   - Finalize desktop implementation choice via ADR 0003 (informed by real-world trials of Harnss / Paseo / Flutter Desktop).
   - Connect `apps/desktop` to the same `packages/daemon` so desktop and mobile stay 100% live-synchronized, including shared permission arbitration.

### Exit Criteria
- End-to-end journey passes: start plan on desktop (Engine A) → switch to Engine B on mobile, approve file edit → review live synchronized result on desktop with zero discontinuity.
- Standalone `zcode-acp` passes ACP conformance test suite independently of `Kiteon Daemon`.
- Write `docs/retro/phase-3-retro.md`.

---

## Phase 4 — Zero-Server Public Connectivity (BYO E2EE Blind Relay)

**Goal**: Enable seamless remote control from cellular / external networks with zero developer-operated servers and zero plaintext exposure.

### Deliverables
1. **`packages/relay`**:
   - ~200-line stateless E2EE blind WebSocket relay supporting both **one-click Deploy to Cloudflare Workers** and **one-line self-hosted Docker**, plus custom user-supplied `wss://` tunnel URLs.
2. **Transport Racing & Resilience**:
   - Concurrent LAN + remote relay racing on home Wi-Fi (fastest authenticated handshake wins; seamless fallback when leaving LAN).
3. **Security & Privacy Hardening**:
   - Packet-capture verification confirming relay sees only ciphertext.
   - Full dependency license scan (zero GPL/AGPL) and full-repo `privacy-guard --full` verification.

### Exit Criteria
- Cellular remote control via personal Cloudflare Workers relay and self-hosted Docker relay works reliably with zero plaintext leakage and verified idle battery discipline.
- Write `docs/retro/phase-4-retro.md`.

---

## Phase 5 — Public Open-Source Release (v1.0) & v1.1 Backlog

### Deliverables
1. Complete bilingual `README.md` / `README.zh-CN.md`, self-hosted relay guides, adapter authoring guide, `CONTRIBUTING.md`, `SECURITY.md`, and `THIRD-PARTY-NOTICES.md`.
2. Run unified `tools/quality_gate.sh` (lint, unit/integration tests, visual baseline, license check, full privacy audit).
3. Execute explicit human release checklist → flip private repository to Public → publish `v1.0.0`.
4. **v1.1 Backlog (Deferred)**:
   - Gate 2 evaluation & optional embedded userspace `tsnet` transport plugin (non-VPN-conflicting mobile mesh).
   - Additional turnkey engine presets (`codex-acp`, `claude-agent-acp`, `opencode acp`, and community adapters).
