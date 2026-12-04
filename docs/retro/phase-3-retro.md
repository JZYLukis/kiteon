# Phase 3 Retrospective — `adapter-sdk`, `zcode-acp`, Multi-Engine Handoff & Pluggable Paseo Bridge

- **Status**: Complete
- **Scope**: `packages/adapter-sdk`, `packages/adapters/zcode-acp`, `1 Thread : N ACP Sessions` cross-engine handoff, [ADR 0005](../adr/0005-pluggable-daemon-backend-and-paseo-bridge.md), [ADR 0006](../adr/0006-optional-workspace-hierarchy-and-tab-switcher.md), `packages/bridges/paseo`, and `apps/desktop` deferral.
- **Authoritative Blueprint**: [docs/PROJECT_PLAN.md](../PROJECT_PLAN.md), [ADR 0001](../adr/0001-architecture-and-modular-boundaries.md), [ADR 0005](../adr/0005-pluggable-daemon-backend-and-paseo-bridge.md), [ADR 0006](../adr/0006-optional-workspace-hierarchy-and-tab-switcher.md)

---

## 1. Delivery Summary

### Reusable Stdio ACP SDK & Standalone `zcode-acp` Adapter
- Extracted **`@kiteon/adapter-sdk`** (`packages/adapter-sdk`) with newline-delimited JSON-RPC subprocess supervision (`LineJsonRpcSubprocess`), standard stdio ACP lifecycle (`StdioAcpServer`), Windows drive/UNC path normalization, symlink-safe workspace containment, and a black-box **`runAcpConformanceSuite`** usable by any standalone adapter.
- Built **`@kiteon/adapter-zcode`** (`packages/adapters/zcode-acp`), wrapping `zcode app-server` behind a pure standard stdio ACP entrypoint (`zcode-acp`) so it works identically inside Kiteon Daemon and inside external ACP clients without custom core coupling.

### Same-Thread Cross-Engine Handoff (`1 Thread : N ACP Sessions`)
- Extended `@kiteon/protocol`, `@kiteon/daemon`, and `apps/mobile` to model multiple `EngineSegment` bindings within a single continuous `Thread` timeline while preserving monotonic `seq` ordering and lossless delta replay.
- Added user-controlled cross-engine switching with bounded, high-signal conversation carryover summaries injected only on the first turn of a newly bound engine segment (with explicit failure/re-select recovery if the target engine fails to initialize).

### Pluggable `KiteonSessionBackend` & Optional Paseo Bridge (`--backend paseo`)
- Recorded architectural boundaries in [ADR 0005](../adr/0005-pluggable-daemon-backend-and-paseo-bridge.md) and [ADR 0006](../adr/0006-optional-workspace-hierarchy-and-tab-switcher.md), cleanly decoupling `DaemonIdentityHost` (pinned Ed25519 identity, E2EE handshake, pairing, and transport router) from `KiteonSessionBackend`.
- Built **`@kiteon/bridge-paseo`** (`packages/bridges/paseo`) as an optional standalone bridge (`--backend paseo`) connecting over loopback WebSocket to a local Paseo daemon (`@getpaseo/client`), providing live desktop continuity, optional capability-negotiated `Project → Workspace → Tab` hierarchy (`Local Directory` / `Git Worktree`), and a default-collapsed mobile header Tab switcher.

### Explicit `apps/desktop` Deferral
- Deferred `apps/desktop` (native desktop workbench) so core engineering stayed focused on E2EE remote connectivity (Phase 4) and universal mobile cockpit / local daemon console usability (Phases 5–5.6), later formalized as unscheduled in [ADR 0007](../adr/0007-universal-mobile-cockpit-and-capability-contract.md).

---

## 2. Adversarial Review & Hardening Highlights

- **Windows Path & Process Teardown Safety**: Enforced canonical `realpath` workspace containment in `@kiteon/adapter-sdk`, normalized drive-letter casing on Windows, and ensured child `app-server` process trees terminate deterministically on adapter exit.
- **Engine Handoff Atomicity & Replay Ordering**: Fixed edge cases where failed engine spawns could leave a thread bound to a half-initialized segment, and verified cross-engine `segment_started` markers replay monotonically across `EventJournal` delta syncs.
- **Bridge Isolation**: Enforced `UNSUPPORTED_IN_BRIDGE` error semantics for unsupported cross-provider switches inside `--backend paseo` while preserving full mobile state consistency.

---

## 3. Verification & Phase 4 Handoff

- `@kiteon/adapter-sdk`, `@kiteon/adapter-zcode`, `@kiteon/daemon`, `@kiteon/bridge-paseo`, `kiteon_client`, and `apps/mobile` passed all unit, ACP conformance, and cross-language E2EE tests.
- Handoff to **Phase 4**: Keep `kiteon-e2ee-v1` unchanged while adding a stateless, zero-knowledge Blind Relay (`packages/relay`) and mobile Happy-Eyeballs LAN/Relay racing.
