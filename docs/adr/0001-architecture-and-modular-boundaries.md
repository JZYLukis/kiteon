# ADR 0001 — Core Architecture & Modular Building Blocks

- **Status**: Accepted
- **Date**: 2026-11-27
- **Deciders**: Maintainer (Gate 1 sign-off)

---

## Context

Gate 0 protocol verification confirmed two critical facts:
1. `agy acp` implements standard ACP cleanly (`initialize`, `session/new`, `session/prompt`, `session/request_permission`, `session/cancel`, `session/load`, `session/list`, `session/set_mode`, `session/set_config_option`).
2. `zcode` (`0.18.0`) does **not** ship a native `acp` command, but does provide a headless `app-server` stdio protocol (`ZCode Protocol v1`) that can be bridged locally without reverse engineering or remote relay indirection.

In addition, we want key capabilities (especially custom stdio ACP adapters for non-ACP engines, the E2EE blind relay, and the mobile transport client) to be **modular and reusable ("building blocks")** so they can plug cleanly into Kiteon, into external ACP clients (Zed, JetBrains, Paseo, Harnss), or into future forked projects without dragging along Kiteon-specific business glue.

Finally, we want to deliver daily-driver value fastest by focusing Phases 1–2 on **Daemon + Mobile (Flutter)** while deferring the desktop workbench until the core protocol and mobile experience are proven.

---

## Decision

1. **Build a lightweight, standalone `packages/daemon` (Pure ACP Consumer)**:
   - `Kiteon Daemon` speaks only standard ACP to child engine processes, owns local monotonic `seq` event persistence, application-layer E2EE transport, multi-client broadcast, permission arbitration, and `1 Thread : N ACP Sessions` cross-engine handoff.
   - We do not couple Kiteon's core orchestration to an external project's daemon internals.

2. **Extract 4 strictly bounded reusable building blocks** (avoiding over-fragmentation of internal glue):
   - **Block 1 — Standalone Stdio ACP Adapters (`packages/adapter-sdk` + `packages/adapters/*`)**:
     - Non-ACP local engines (starting with `packages/adapters/zcode-acp`) are built as **independent executable standard ACP stdio servers**, NOT hardwired inside `packages/daemon`.
     - `packages/adapter-sdk` provides shared JSON-RPC framing, Windows path normalization, capability helpers, and clean child-process teardown so future non-ACP engines can be wrapped quickly and used by any ACP-compatible client.
   - **Block 2 — Shared Wire & E2EE Contract (`packages/protocol`)**:
     - Pure schema/type contract and parity test vectors shared across TypeScript and Dart.
   - **Block 3 — Stateless E2EE Blind Relay (`packages/relay`)**:
     - Minimal zero-business-logic blind relay targeting Cloudflare Workers and Docker, reusable by any E2EE WebSocket app (initially prototyped as ~200 lines; grew to ~2,200 lines across hardened Cloudflare Workers Durable Object + Node runtimes while remaining strictly zero-business-logic).
   - **Block 4 — UI-Agnostic Mobile Client Package (`apps/mobile/packages/kiteon_client`)**:
     - Encapsulates E2EE framing, pairing, LAN/relay racing, `seq` delta recovery, and session event streams in a pure Dart package cleanly decoupled from Flutter UI widgets.

3. **Mobile-First Sequencing, Desktop Deferred**:
   - Phases 1–2 focus exclusively on `packages/protocol`, `packages/daemon`, and `apps/mobile` (selectively reusing clean, decoupled original Flutter UI/UX modules).
   - `apps/desktop` remains deferred while remote zero-knowledge relay support was prioritized and recorded in [ADR 0003](0003-zero-knowledge-blind-relay-and-transport-racing.md); the desktop workbench technology decision will be recorded in a future ADR once prioritized.

---

## Rationale

- **Zero vendor lock-in inside the daemon**: Treating `zcode-acp` identically to `agy acp` guarantees that adding or removing engines never destabilizes the daemon core.
- **True cross-project portability**: Because `packages/adapters/zcode-acp` speaks standard ACP over stdio, any ACP-capable client or future fork can adopt it with a one-line command configuration and zero glue code.
- **Honest integration boundary with legacy non-ACP clients**: External apps speaking non-ACP legacy protocols cannot load a stdio ACP process directly without a transport bridge; exposing `kiteon_client` as a clean Dart package provides a well-defined boundary if integration is ever desired, while keeping `Kiteon Mobile` uncluttered as the primary unified client.

---

## Consequences

- **Positive**: Clean separation of concerns; standalone testability of every adapter against ACP conformance tests; fast time-to-value on mobile without blocking on desktop UI decisions.
- **Trade-off**: Running an adapter like `zcode-acp` adds one lightweight local stdio process hop between `Kiteon Daemon` and `zcode app-server`. Given Gate 0 measured ~20–40 ms process teardown and millisecond-level local stdio IPC, the latency cost is negligible compared to the architectural isolation gained.
