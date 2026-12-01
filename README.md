<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/kiteon-wordmark-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/kiteon-wordmark-light.svg" />
    <img alt="Kiteon" src="assets/brand/kiteon-wordmark-light.svg" height="44" />
  </picture>
</h1>

English | [简体中文](README.zh-CN.md)

> **Status**: **Phase 5 Release-Ready** — Brand identity, bilingual documentation, security/governance policies, third-party license audit (`174` audited dependencies, zero GPL/AGPL), and unified `tools/quality_gate.sh` are complete and verified. Ready for human sign-off via the [v1.0.0 Release Checklist](docs/release-checklist-v1.0.md).

**Kiteon** is an open-source (Apache-2.0), local-first, zero-telemetry cross-device controller for AI coding agents built on the open **ACP (Agent Client Protocol)** standard.

A single lightweight **Kiteon Daemon** running on your machine orchestrates local ACP-compatible coding agents (or bridges an existing local **Paseo** desktop daemon via `--backend paseo`) and streams strictly ordered events. **Kiteon Mobile** (native Flutter, responsive single-pane `< 600dp` and wide dual-pane `>= 600dp`) connects over mandatory application-layer **End-to-End Encryption (`kiteon-e2ee-v1`)** — directly over LAN or through your own self-hosted zero-knowledge blind relay — with zero vendor lock-in and zero developer-operated servers.

---

## Highlights

- **100% Standard & Compliant**: Connects exclusively through official public CLI/ACP entrypoints (`agy acp`, `zcode-acp`, and opt-in official SDK bridges such as `@kiteon/bridge-paseo`). Never reverse-engineers private protocols, never bundles proprietary binaries, and emits zero telemetry.
- **Mandatory Application-Layer E2EE (`kiteon-e2ee-v1`)**: Pinned Ed25519 daemon identity + ephemeral X25519 ECDH + HKDF-SHA256 + AES-256-GCM with monotonic nonces. Pairing tokens are proven via transcript-bound HMAC and never transmitted in plaintext.
- **Zero-Server Remote Access (`@kiteon/relay`)**: Deploy your own stateless zero-knowledge blind WebSocket relay to **Cloudflare Workers Durable Objects** (Free/Paid) or **Docker**. Kiteon Mobile races LAN (`400 ms` head start) against your relay so Wi-Fi stays instant and cellular fails over automatically with zero plaintext on the wire.
- **Same-Thread Multi-Engine Handoff (`1 Thread : N ACP Sessions`)**: Switch engines mid-conversation (e.g., architecture in Engine A → implementation in Engine B → final review in Engine A) with compact context handoff and a unified document-flow timeline.
- **Daily-Driver Native Flutter Mobile UX**:
  - Light-first physical surfaces with WCAG AA Teal accent (`#0F766E` / `#14B8A6`) and system dark mode; full English & Simplified Chinese UI.
  - Turn-grouped document-flow timeline, collapsible reasoning & tool cards, inline/full-screen Diff viewer, syntax-highlighted Markdown, in-session search, draft persistence, offline send queue, image attachments, and usage quick view.
  - Optional capability-negotiated `Project → Workspace → Tab` hierarchy and collapsible Tab switcher (active on workspace-capable backends such as `--backend paseo`).
  - Local SWR instant-paint cache, `seq` delta replay, active Android network-change recovery, `FLAG_SECURE`/privacy veil app lock, and OS backup exclusion.

---

## Modular "Building Blocks" Architecture

| Module | Role |
| :--- | :--- |
| [`packages/protocol`](packages/protocol) | Shared wire schema, path normalizer & `kiteon-e2ee-v1` cryptographic primitives across TypeScript and Dart (zero runtime dependencies). |
| [`packages/adapter-sdk`](packages/adapter-sdk/README.md) | Reusable stdio ACP server SDK (`StdioAcpServer`, `LineJsonRpcSubprocess`, symlink-safe workspace path helpers, `runAcpConformanceSuite`). |
| [`packages/adapters/zcode-acp`](packages/adapters/zcode-acp/README.md) | Standalone stdio ACP server wrapping local `zcode app-server` — works inside Kiteon **or any external ACP editor/client** (Zed, JetBrains, Paseo, Harnss). |
| [`packages/daemon`](packages/daemon) | Lightweight local host daemon (`KiteonSessionRouter`, `EventJournal`, E2EE LAN server, outbound blind relay uplink, multi-engine handoff). |
| [`packages/bridges/paseo`](packages/bridges/paseo/README.md) | Optional, zero-core-coupling bridge connecting Kiteon Mobile to a local Paseo desktop daemon (`--backend paseo`). |
| [`packages/relay`](packages/relay/README.md) | Stateless zero-knowledge E2EE blind relay for Cloudflare Workers Durable Objects and Docker. |
| [`apps/mobile/packages/kiteon_client`](apps/mobile/packages/kiteon_client) | UI-agnostic Dart client package implementing `kiteon-e2ee-v1`, pairing URIs, LAN/relay racing, and monotonic `seq` sync. |
| [`apps/mobile`](apps/mobile) | Native Flutter client (narrow single-pane & wide dual-pane, EN/ZH, on-device Apache-2.0 CameraX + ZXing QR pairing). |

---

## Quick Start

```bash
# 1. Configure versioned privacy-guard git hooks
git config core.hooksPath tools/hooks

# 2. Install dependencies, build, typecheck, and test all Node workspaces (Node 22+)
npm install
npm run build
npm run typecheck
npm run test

# 3. Start Kiteon Daemon on LAN (add --relay wss://<your-relay> for cellular remote access,
#    or --backend paseo to bridge a local Paseo desktop daemon)
node packages/daemon/dist/src/cli.js --host 0.0.0.0 --port 8765

# 4. Run Dart client & Flutter mobile tests
(cd apps/mobile/packages/kiteon_client && dart test)
(cd apps/mobile && flutter pub get && flutter analyze && flutter test)

# 5. Run the unified pre-release quality gate (privacy, licenses, Node, Dart, Flutter)
bash tools/quality_gate.sh
```

---

## Documentation

### Guides & Governance
- [Security Policy](SECURITY.md)
- [Contributing Guide](CONTRIBUTING.md)
- [Third-Party Open-Source Notices](THIRD-PARTY-NOTICES.md)
- [Self-Hosted Blind Relay Deployment Guide](packages/relay/README.md) ([中文](packages/relay/README.zh-CN.md))
- [Building Standalone ACP Adapters (`@kiteon/adapter-sdk`)](docs/adapter-authoring-guide.md)
- [Standalone `zcode-acp` Adapter Guide](packages/adapters/zcode-acp/README.md)
- [Optional Paseo Bridge Guide (`--backend paseo`)](packages/bridges/paseo/README.md)
- [v1.0.0 Public Release Checklist](docs/release-checklist-v1.0.md)

### Architecture, Planning & Retrospectives
- [Inception Blueprint (zh-CN)](docs/INCEPTION.md)
- [Development Plan & Milestones](docs/PROJECT_PLAN.md)
- [Testing Principles & Quality Discipline](docs/testing-principles.md)
- [Gate 0 Protocol Verification Report](docs/gate0-protocol-verification.md)
- [ADR 0001 — Architecture & Modular Boundaries](docs/adr/0001-architecture-and-modular-boundaries.md)
- [ADR 0002 — Host Stack, Wire Protocol v1 & E2EE Design](docs/adr/0002-protocol-and-e2ee-design.md)
- [ADR 0003 — Zero-Knowledge Blind Relay & Transport Racing](docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)
- [ADR 0004 — Turn-Grouped Document-Flow Conversation UI](docs/adr/0004-conversation-turn-flow-and-progressive-disclosure.md)
- [ADR 0005 — Pluggable Daemon Backend & Standalone Paseo Bridge](docs/adr/0005-pluggable-daemon-backend-and-paseo-bridge.md)
- [ADR 0006 — Optional Project/Workspace Hierarchy & Collapsible Tab Switcher](docs/adr/0006-optional-workspace-hierarchy-and-tab-switcher.md)
- Retrospectives: [Phase 1](docs/retro/phase-1-retro.md) · [Phase 2](docs/retro/phase-2-retro.md) · [Phase 4](docs/retro/phase-4-retro.md) · [Phase 5](docs/retro/phase-5-retro.md)

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE). See [NOTICE](NOTICE) and [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for third-party boundary declarations and open-source attributions.
