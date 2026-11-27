# Kiteon

English | [简体中文](README.zh-CN.md)

> **Status**: Active development — Phases 0–2 complete (E2EE wire protocol, local ACP host daemon, UI-agnostic Dart client, and daily-driver native Flutter mobile client); entering Phase 3 (`adapter-sdk`, standalone `zcode-acp`, multi-engine handoff & desktop workbench).

**Kiteon** is an open-source, local-first, zero-telemetry cross-device controller for AI coding agents built on the open **ACP (Agent Client Protocol)** standard.

A single lightweight **Kiteon Daemon** running on your machine orchestrates your local ACP-compatible coding agents and persists ordered session streams. Both **Kiteon Mobile** (native Flutter, responsive single-pane and wide dual-pane) and **Kiteon Desktop** connect to the same daemon over application-layer **End-to-End Encryption (E2EE)** — delivering seamless, real-time, desktop-grade streaming with zero vendor lock-in and zero developer-hosted relay servers.

---

## Core Design Principles

- **100% Standard & Compliant**: Connects exclusively through official public CLI/ACP entrypoints (e.g., `agy acp`, `opencode acp`, `codex-acp`, `claude-agent-acp`) and standalone local stdio adapters for engines without native ACP. Never reverse-engineers private protocols or bundles proprietary binaries.
- **Modular "Building Blocks" Architecture**:
  - `packages/adapter-sdk` & `packages/adapters/*`: Standalone standard stdio ACP adapters (starting with `zcode-acp`) that plug directly into Kiteon **or any other ACP-compatible editor/client** (such as Zed, JetBrains, Paseo, or Harnss).
  - `packages/protocol`: Shared wire contract & E2EE envelope schema across TypeScript and Dart.
  - `packages/daemon`: Lightweight local host daemon handling process lifecycle, strictly monotonic `seq` event logs, multi-client broadcast, permission arbitration, and same-thread multi-engine handoff (`1 Thread : N ACP Sessions`).
  - `packages/relay`: ~200-line stateless E2EE blind relay deployable to your own Cloudflare Workers account or a one-line Docker container.
  - `apps/mobile/packages/kiteon_client`: UI-agnostic Dart client package encapsulating E2EE transport, LAN/relay racing, and `seq` delta recovery.
- **Zero Developer Servers, Mandatory E2EE**: No hardcoded developer endpoints, no telemetry, no cloud account required. Choose freely among LAN direct, one-click personal Cloudflare Workers relay, self-hosted Docker / custom `wss://` tunnel, or (v1.1 optional) embedded userspace `tsnet`.
- **Battery-Respectful & Instant-Resume Mobile UX**: Local SWR first-frame cache, monotonic `seq` gap fill, LAN-vs-relay connection racing on home Wi-Fi, active network-change recovery, and short background grace window before deep sleep.

---

## Documentation

- [Inception Blueprint (zh-CN)](docs/INCEPTION.md)
- [Development Plan & Milestones](docs/PROJECT_PLAN.md)
- [Gate 0 Protocol Verification Report](docs/gate0-protocol-verification.md)
- [ADR 0001 — Architecture & Modular Boundaries](docs/adr/0001-architecture-and-modular-boundaries.md)
- [ADR 0002 — Host Stack, Wire Protocol v1 & E2EE Design](docs/adr/0002-protocol-and-e2ee-design.md)
- [Testing Principles](docs/testing-principles.md)
- [Phase 1 Retrospective](docs/retro/phase-1-retro.md)
- [Phase 2 Retrospective](docs/retro/phase-2-retro.md)

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE). See [NOTICE](NOTICE) for third-party boundary declarations.
