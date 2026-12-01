<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/kiteon-wordmark-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/kiteon-wordmark-light.svg" />
    <img alt="Kiteon" src="assets/brand/kiteon-wordmark-light.svg" height="44" />
  </picture>
</h1>

English | [简体中文](README.zh-CN.md)

> **Status**: Active development — **Phase 4 complete** (E2EE wire protocol `kiteon-e2ee-v1`, local ACP host daemon, reusable `adapter-sdk` & standalone `zcode-acp`, multi-engine same-thread handoff, zero-knowledge blind relay for Node/Docker & Cloudflare Workers Durable Objects, and daily-driver native Flutter mobile client with Happy-Eyeballs LAN/Relay racing). Next: **Phase 5** (public release polish & governance).

**Kiteon** is an open-source, local-first, zero-telemetry cross-device controller for AI coding agents built on the open **ACP (Agent Client Protocol)** standard.

A single lightweight **Kiteon Daemon** running on your machine orchestrates your local ACP-compatible coding agents and persists ordered session streams. **Kiteon Mobile** (native Flutter, responsive single-pane and wide dual-pane) connects over application-layer **End-to-End Encryption (E2EE)** — directly on LAN or through your own zero-knowledge blind relay — delivering real-time, desktop-grade streaming with zero vendor lock-in and zero developer-hosted servers.

---

## Core Design Principles

- **100% Standard & Compliant**: Connects exclusively through official public CLI/ACP entrypoints (e.g., `agy acp`, `opencode acp`, `codex-acp`, `claude-agent-acp`) and standalone local stdio adapters for engines without native ACP. Never reverse-engineers private protocols or bundles proprietary binaries or telemetry SDKs.
- **Modular "Building Blocks" Architecture**:
  - [`packages/adapter-sdk`](packages/adapter-sdk) & [`packages/adapters/zcode-acp`](packages/adapters/zcode-acp/README.md): Standalone standard stdio ACP adapters that plug directly into Kiteon **or any other ACP-compatible editor/client** (such as Zed, JetBrains, Paseo, or Harnss).
  - [`packages/protocol`](packages/protocol): Shared wire contract & E2EE envelope schema across TypeScript and Dart (zero runtime dependencies).
  - [`packages/daemon`](packages/daemon): Lightweight local host daemon handling process lifecycle, strictly monotonic `seq` event logs, multi-client broadcast, permission arbitration, outbound relay uplink, and same-thread multi-engine handoff (`1 Thread : N ACP Sessions`).
  - [`packages/relay`](packages/relay/README.md): Stateless zero-knowledge E2EE blind relay deployable to your own Cloudflare Workers Durable Objects account or a Docker container.
  - [`apps/mobile/packages/kiteon_client`](apps/mobile/packages/kiteon_client): UI-agnostic Dart client package encapsulating E2EE transport, LAN/relay Happy-Eyeballs racing, and `seq` delta recovery.
- **Zero Developer Servers, Mandatory E2EE**: No hardcoded developer endpoints, no telemetry, no cloud account required. Choose freely between LAN direct and your own personal Cloudflare Workers / Docker `wss://` blind relay.
- **Battery-Respectful & Instant-Resume Mobile UX**: Local SWR first-frame cache, monotonic `seq` gap fill, LAN-vs-relay connection racing on Wi-Fi, active OS network-change recovery, and short background grace window before deep sleep.

---

## Quick Start (Development)

```bash
# 1. Configure versioned privacy-guard git hooks
git config core.hooksPath tools/hooks

# 2. Install, build, typecheck, and test all Node packages (Node 22+)
npm install
npm run build
npm run typecheck
npm run test

# 3. Start Kiteon Daemon on LAN (optional: add --relay wss://<your-relay> --relay-token <token>)
node packages/daemon/dist/cli.js --host 0.0.0.0 --port 8765

# 4. Test Dart client & Flutter mobile app
cd apps/mobile/packages/kiteon_client && dart test
cd ../.. && flutter pub get && flutter analyze && flutter test
```

---

## Documentation

- [Inception Blueprint (zh-CN)](docs/INCEPTION.md)
- [Development Plan & Milestones](docs/PROJECT_PLAN.md)
- [Gate 0 Protocol Verification Report](docs/gate0-protocol-verification.md)
- [ADR 0001 — Architecture & Modular Boundaries](docs/adr/0001-architecture-and-modular-boundaries.md)
- [ADR 0002 — Host Stack, Wire Protocol v1 & E2EE Design](docs/adr/0002-protocol-and-e2ee-design.md)
- [ADR 0003 — Zero-Knowledge Blind Relay & Transport Racing](docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)
- [Testing Principles](docs/testing-principles.md)
- [Self-Hosted Blind Relay Deployment Guide](packages/relay/README.md)
- [Standalone `zcode-acp` Adapter Guide](packages/adapters/zcode-acp/README.md)
- [Phase 1 Retrospective](docs/retro/phase-1-retro.md)
- [Phase 2 Retrospective](docs/retro/phase-2-retro.md)
- [Phase 4 Retrospective](docs/retro/phase-4-retro.md)

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE). See [NOTICE](NOTICE) for third-party boundary declarations.
