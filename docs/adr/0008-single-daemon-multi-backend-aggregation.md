# ADR 0008: Single-Daemon Multi-Backend Aggregation

- **Status**: Accepted
- **Date**: 2026-12-02
- **Related**: [ADR 0005](0005-pluggable-daemon-backend-and-paseo-bridge.md), [ADR 0006](0006-optional-workspace-hierarchy-and-tab-switcher.md), [ADR 0007](0007-universal-mobile-cockpit-and-capability-contract.md), [docs/PROJECT_PLAN.md](../PROJECT_PLAN.md)

---

## 1. Context

Through Phase 5.5, `Kiteon Daemon` supported hot-switching between backends (for example Native ACP `--backend acp` and Paseo Desktop Bridge `--backend paseo`) while reusing one persistent `DaemonIdentityHost`. However, only **one** execution backend could be active per daemon process at a time.

Developers frequently use more than one local AI coding ecosystem on the same desktop machine — for example running a live-continuity desktop host (such as Paseo or an OpenCode Server) alongside local stdio ACP agents (`agy acp`, `zcode-acp`, or custom ACP CLIs). Running multiple separate daemons forces multiple ports, multiple QR codes, multiple blind-relay uplinks, and manual host-switching on mobile.

## 2. Decision

Introduce **Single-Daemon Multi-Backend Aggregation** inside `@kiteon/daemon`, preserving 100% backward compatibility for single-backend deployments while allowing one `Kiteon Daemon` process to mount `N >= 2` connectors concurrently behind **one Ed25519 identity, one QR code, one E2EE tunnel, and one unified mobile feed**.

### 2.1 Activation & Zero-Overhead Single-Connector Path
- `DaemonHostConfig` adds an additive `enabledBackends: DaemonBackendKind[]` array alongside `backend` (primary/default backend).
- Existing `config.json` files without `enabledBackends` migrate losslessly to `enabledBackends: [config.backend]`.
- When `enabledBackends.length === 1`: `DaemonHub` instantiates that single backend directly (no aggregation wrapper, no ID prefixes, no `connectors[]` payload, zero extra mobile UI chrome).
- When `enabledBackends.length >= 2`: `DaemonHub` wraps the mounted connectors inside `AggregateSessionBackend`, which implements `KiteonSessionBackend`.

### 2.2 Deterministic Namespacing & Routing
Each connector has a validated lowercase slug `connectorId` matching `/^[a-z0-9][a-z0-9_-]{0,31}$/` (never containing `::`). `AggregateSessionBackend` namespaces all cross-connector identifiers deterministically:

| Entity | External Aggregated ID | Routing Behavior |
| :--- | :--- | :--- |
| Thread | `kconn::<connectorId>::<rawThreadId>` | Every thread-scoped RPC strips the prefix and routes strictly to `<connectorId>`. |
| Engine | `<connectorId>::<rawEngineId>` | `create_thread` and `probe_engine` strip the prefix and route to `<connectorId>`. |
| Project | `kconn::<connectorId>::<rawProjectId>` | `create_workspace(projectId)` routes to `<connectorId>`. |
| Workspace | `kconn::<connectorId>::<rawWorkspaceId>` | `create_thread(workspaceId)`, `rename_workspace`, and `archive_workspace` route to `<connectorId>`. |
| Sync Epoch | `agg:<connectorId>:<rawSyncEpoch>` | Prevents `syncEpoch` collisions across connectors during reconnect replay. |

- Outbound push events (`event`, `sync_batch`, `thread_updated`, `thread_deleted`) emitted by a child connector pass through a per-connector `ClientSubscriber` proxy that rewrites IDs into aggregated space.
- Directory-wide push events (`workspaces_updated`, `engines_updated`) are merged with the latest snapshots of sibling connectors before broadcasting to mobile clients so one connector never overwrites sibling state.
- `switch_engine` stays strictly within the thread's owning connector (cross-connector session handoff is rejected cleanly with `UNSUPPORTED_IN_BRIDGE`).

### 2.3 Fault Isolation & Background Auto-Recovery
- Each enabled connector starts independently (`Promise.allSettled`). If at least one connector starts cleanly, the daemon starts normally; failed connectors register in `status: "offline"` with a redacted error summary.
- Every fan-out RPC (`listThreads`, `listEngines`, `listWorkspaces`, `getUsage`) isolates connector errors via `Promise.allSettled` so one offline desktop host never breaks active conversations or permission approvals on healthy connectors.
- Thread-scoped RPCs targeting an offline connector fail fast with error code `CONNECTOR_OFFLINE`.
- A lightweight unref'd background recovery loop periodically attempts to re-initialize offline connectors; once recovered, the connector attaches to all active client connections and broadcasts refreshed thread/engine/workspace snapshots.

### 2.4 Additive Protocol Metadata & Per-Connector Capabilities
To preserve single-source-of-truth capability semantics (ADR 0007) without breaking existing `v1` clients:
- `ThreadSummary`, `EngineDescriptor`, `WorkspaceDescriptor`, and `ProjectDescriptor` gain optional `connectorId?: string` and `connectorName?: string`.
- `BackendCapabilitiesSnapshot` gains optional `connectors?: ConnectorCapabilitySummary[]` listing each mounted connector's `connectorId`, `displayName`, `status` (`"online" | "offline"`), optional `error`, `continuityMode`, `protocolSummary`, `deleteSemantics`, and 15-item `capabilities`.
- In aggregated mode, top-level `backendId` is `"aggregate"`, top-level capability levels represent the conservative/mixed union across online connectors, and clients with per-thread context resolve exact per-thread semantics (such as `delete` vs `archive`, `imageAttachments`, and `crossEngineHandoff`) from the thread's owning entry in `connectors[]`.

### 2.5 Mobile Anti-Bloat Semantics
- **Single-connector daemon**: Mobile renders zero connector pills or selectors (visually indistinguishable from Phase 5.5).
- **Multi-connector daemon (`connectors.length >= 2`)**:
  - Task Home keeps a **single unified Recent feed** (no extra tabs or multi-app splits); task rows show a subtle connector label (`connectorName`).
  - New Thread creation displays connector-qualified engine choices so users pick the target desktop tool in one tap.
  - The Backend Capability Card displays each mounted connector's `Online`/`Offline` status, continuity verdict, and per-connector capability breakdown.

## 3. Consequences

- **Positive**: Users can connect live-continuity hosts (e.g., Paseo, and upcoming Batch 5.6-C bridges like OpenCode Server) and headless ACP agents (`agy`, `zcode-acp`, custom ACP CLIs) under one desktop hub, one QR scan, and one E2EE tunnel, with zero re-pairing when toggling connectors.
- **Positive**: Batch 5.6-C ecosystem bridges plug directly into the multi-backend hub without changing `@kiteon/daemon` core transport or mobile pairing.
- **Trade-off**: Aggregated thread/workspace IDs include the `kconn::<connectorId>::` prefix, so switching a daemon from single-backend mode to multi-backend mode changes external thread IDs (local mobile SWR cache and drafts naturally key per `threadId` without corrupting data). This is deterministic, reversible, and avoids ambiguous cross-connector ID collisions.
