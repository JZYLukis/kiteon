# Building Desktop Host Bridges for Kiteon (`KiteonSessionBackend`)

Kiteon supports two complementary connector styles on top of the same **Kiteon Daemon** (`kiteon-e2ee-v1` E2EE transport, Ed25519 host identity, QR pairing, Blind Relay, and `127.0.0.1` management console):

1. **Standalone stdio ACP Adapters** ([docs/adapter-authoring-guide.md](adapter-authoring-guide.md)): Best when wrapping a local CLI agent that does not run a shared multi-client desktop server. Runs inside Native ACP Host (`--backend acp`) and also works in third-party ACP editors.
2. **Zero-Core-Coupling Desktop Host Bridges** (*this guide*): Best when a desktop host exposes an official multi-client local/remote server protocol (loopback WebSocket, HTTP REST + SSE, or an official permissively-licensed SDK) and you want **`🔗 Live Desktop Continuity`** — letting the user start a session at their desktop, continue it live on their phone, approve permissions from either end, and return seamlessly to the desktop.

> Reference implementations:
> - [`packages/bridge-sdk`](../packages/bridge-sdk/) — Zero-dependency shared Bridge SDK (loopback/IPv6/SSRF guards, bounded HTTP/SSE/WS clients, monotonic `seq`/`syncEpoch` `BridgeThreadTimeline`, `BridgePermissionMediator`, and `ConnectorManifestV1` validation)
> - [`packages/bridges/paseo`](../packages/bridges/paseo/) — Official Apache-2.0 `@getpaseo/client` WebSocket bridge (`Live-Verified`)
> - [`packages/bridges/opencode`](../packages/bridges/opencode/) — Zero-external-dependency OpenCode HTTP REST + SSE bridge (`Official-Spec & Contract-Tested`, built on `@kiteon/bridge-sdk`)
> - [`packages/bridges/qwen`](../packages/bridges/qwen/) — Zero-external-dependency Qwen Code Server HTTP + SSE bridge (`Official-Spec & Contract-Tested`, built on `@kiteon/bridge-sdk`)

---

## 1. Architecture & Zero-Core-Coupling Rule

Per [ADR 0005](adr/0005-pluggable-daemon-backend-and-paseo-bridge.md) and [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md):

- **Core stays host-agnostic**: `@kiteon/protocol` and `@kiteon/daemon`'s transport/E2EE/router layers (`KiteonWsServer`, `KiteonSessionRouter`, `RelayUplinkClient`, `SwitchableSessionBackend`, `AggregateSessionBackend`) depend **only** on the `KiteonSessionBackend` interface.
- **Bridge packages live outside core**: Place bridges under `packages/bridges/<host>/` (or publish an external npm package) and load them lazily from `backend-factory.ts`.
- **Shared host identity**: Accept an optional `identityHost?: KiteonDaemonIdentityHost` in your bridge options and delegate `identityStore`, `issuePairingToken`, `hasValidPairingTokenId`, and `verifyAndConsumePairingProof` to it (defaulting to `new DaemonIdentityHost(dataDir, daemonName)` when run standalone). This guarantees users can hot-switch or combine connectors (`--backends paseo,opencode,acp`) without ever re-pairing their phones.

---

## 2. Step-by-Step Guide

### Step 1 — Run a Gate 0 Official Protocol Audit First

Before writing any bridge code, complete the 3-part template in [docs/backend-capability-matrix.md](backend-capability-matrix.md) and document your evidence in `docs/gate0-*.md`:

1. **Compliance & License Check (Rules 1 & 2)**: Confirm the protocol is an official documented interface or permissively-licensed (`MIT` / `Apache-2.0` / `BSD` / `ISC`) open-source protocol. Never reverse-engineer private IPC, probe undocumented ports, or inject into desktop binaries.
2. **L0 Admission Baseline**: Verify how the upstream protocol maps to `L0.1`–`L0.4` (access & lifecycle, session CRUD, turn streaming + cancel, reconnect/history replay).
3. **Honest Verification Tier**: Label the bridge honestly as **`Live-Verified`** (probed against a real running local host) or **`Official-Spec & Contract-Tested`** (audited from official upstream docs/code + verified against deterministic mock servers).

### Step 2 — Scaffold the Bridge Package

Create `packages/bridges/<name>/package.json`:

```json
{
  "name": "@kiteon/bridge-myhost",
  "version": "1.0.0",
  "license": "Apache-2.0",
  "type": "module",
  "main": "./dist/src/index.js",
  "types": "./dist/src/index.d.ts",
  "dependencies": {
    "@kiteon/bridge-sdk": "1.0.2",
    "@kiteon/daemon": "1.0.2",
    "@kiteon/protocol": "1.0.2"
  }
}
```

Use `@kiteon/bridge-sdk` (`BridgeHttpClient`, `BridgeWsClient`, `BridgeThreadTimeline`, `BridgePermissionMediator`, `validateBridgeHttpUrl`, `validateBridgeWsUrl`, `ConnectorManifestV1`) so your bridge inherits Kiteon's loopback/SSRF guards, redirect refusal, bounded JSON/SSE/WS buffers, monotonic `seq`/`syncEpoch` sync batches, and first-responder-wins permission mediation with zero third-party supply-chain dependencies.

Export a declarative `KITEON_CONNECTOR_MANIFEST` (`ConnectorManifestV1`) alongside your factory function (`createKiteonBridgeBackend`). External npm bridge packages can be mounted explicitly via `externalBridges[]` in `config.json` (by strict npm package name only — Kiteon never auto-scans or auto-executes plugin directories, and external packages are always clamped to `verificationTier: "unverified_custom"` and fault-isolated inside `AggregateSessionBackend`).

### Step 3 — Implement `KiteonSessionBackend`

Your bridge implements `KiteonSessionBackend` (from `@kiteon/daemon`):

| Group | Required Methods | Implementation Notes |
| :--- | :--- | :--- |
| **Identity** | `identityStore`, `issuePairingToken`, `hasValidPairingTokenId`, `verifyAndConsumePairingProof` | Delegate directly to `options.identityHost ?? new DaemonIdentityHost(dataDir, daemonName)`. |
| **Connections** | `registerConnection`, `unregisterConnection` | Track connected `ClientSubscriber` instances to push `thread_updated` / `thread_deleted` (and optional `workspaces_updated`). |
| **Catalog** | `listEngines`, `probeEngineModels` | Return `EngineDescriptor[]` with available models & modes; normalize model IDs deterministically. |
| **Session CRUD** | `listThreads`, `createThread`, `renameThread`, `deleteThread` | If upstream delete is destructive to live desktop tabs, map `deleteThread` to reversible archive and declare `deleteSemantics: "archive"`. |
| **Timeline Sync** | `subscribeThread`, `getThreadHistory`, `unsubscribeThread` | Assign monotonic `seq` starting at `1` and a unique `syncEpoch` per process lifetime (or persisted epoch). When `clientSyncEpoch` mismatches or `afterSeq > latestSeq`, return a `sync_batch` with `fullReset: true` and full ordered events. |
| **Turn Execution** | `sendPrompt`, `cancelTurn`, `replyPermission` | Deduplicate live SSE/WS deltas against initial history hydration so reconnects never duplicate text. Make `cancelTurn` fail-closed (throw or return `{ cancelled: false }` only when genuinely idle; never swallow transport errors as success). |
| **Runtime Controls** | `setMode`, `setConfigOption`, `switchEngine` | Persist selected model/mode per thread. If cross-engine handoff is unsupported, throw `createDaemonError("UNSUPPORTED_IN_BRIDGE", ...)` and mark `crossEngineHandoff` honestly in `getCapabilities()`. |
| **Capabilities & Usage** | `getCapabilities`, `getUsage` | Return an honest `BackendCapabilitiesSnapshot` matching all 15 L0/L1/L2 items — Kiteon Mobile and the Desktop Console read this directly to hide unsupported controls and render the Capability Card. |
| **Lifecycle** | `shutdown` | Abort active SSE/WS streams, clear timers/listeners, and release sockets cleanly so tests and hot-swaps never leak handles. |

### Step 4 — Enforce Bridge Security Invariants (Non-Negotiable)

Every bridge connecting to a local or remote host MUST enforce:

1. **Loopback or TLS by default**: Refuse plaintext non-loopback `http://` or `ws://` URLs unless the user explicitly enables `allowInsecureRemote: true`.
2. **Strict URL validation**: Reject embedded URL credentials (`http://user:pass@...`), query strings, and fragments in base URLs.
3. **No blind HTTP redirects**: Never automatically follow `3xx` redirects (which could leak `Authorization` headers to another origin).
4. **Bounded response & stream buffers**: Cap JSON response sizes and SSE line/event buffers so a misbehaving upstream server cannot exhaust memory.
5. **Secret hygiene**: Pass credentials only via explicit options / environment variables (`resolveEffectiveSecrets`), never log secrets, and register all password/token fields in `DaemonHub.syncRedactedSecrets()`.
6. **Symlink-safe paths & normalized diffs**: Pass file paths through `normalizeAgentPath()` and diff bodies through `compactDiffTexts()` from `@kiteon/protocol`.
7. **Universal subagent visibility for hosted agents**: Desktop aggregator hubs frequently host multiple underlying ACP or native agents whose subagent tool shapes vary (`Agent`, `Task`, `invoke_subagent`, `swarm`, MCP `create_agent`, strict ACP `kind: "other"` with folded plain-text transcripts, or PascalCase/camelCase/snake_case inputs). Always pass tool calls through `extractKiteonToolMeta()`, `isSubagentToolCall()`, and `synthesizeSubagentSnapshot()` from `@kiteon/protocol` so hosted agents automatically surface dedicated `SubagentRow` cards, structured steps, and the wide-screen Subagent Companion Inspector without hub-specific hacks.

### Step 5 — Multi-Backend Aggregation Compatibility ([ADR 0008](adr/0008-single-daemon-multi-backend-aggregation.md))

Your bridge automatically works inside `AggregateSessionBackend` (`--backends paseo,opencode,acp`) as long as you follow three simple rules:

- **Never assume global thread/engine IDs**: `AggregateSessionBackend` transparently prefixes your thread IDs (`kconn::<cid>::<id>`), engine IDs (`<cid>::<engId>`), and `syncEpoch` (`agg:<cid>:<epoch>`) on the wire and strips prefixes before calling into your bridge.
- **Keep `threadId` accurate in every emitted event**: Always set `event.threadId` (and `payload.threadId` on `permission_request`) to your local upstream thread ID so the aggregator can rewrite it cleanly.
- **Avoid global process singletons**: Keep all state on the bridge class instance so two instances or hot-swaps never collide.

### Step 6 — Wire into Daemon Hub, Console & Portable Bundle (Optional Built-in Integration)

If contributing a built-in bridge to this repository:

1. Add the connector kind and CLI/env options in `packages/daemon/src/cli-args.ts` and `packages/daemon/src/cli.ts`.
2. Add config schema, lossless v1 migration defaults, secret masking (`toPublicHostConfig`), and secret resolution (`resolveEffectiveSecrets`) in `packages/daemon/src/runtime/host-config.ts`.
3. Add safe loopback TCP reachability discovery in `packages/daemon/src/runtime/discovery.ts`.
4. Register dynamic lazy loading + `buildConnectorSpec()` in `packages/daemon/src/runtime/backend-factory.ts`.
5. Register secret redaction + honest verification badge (`gate0_verified` vs `contract_verified`) in `packages/daemon/src/runtime/daemon-hub.ts`.
6. Add a toggle card, settings form, and discovery row in `packages/daemon/src/console/console-style.ts` and `packages/daemon/src/console/console-client-js.ts` (strictly `textContent`-only DOM construction — zero `innerHTML`).
7. Register the workspace in root `package.json` and `BUNDLED_WORKSPACES` in `tools/build_daemon_bundle.py`.

---

## 3. Conformance & E2EE Testing Requirements

Every bridge MUST ship automated tests in `packages/bridges/<name>/test/` covering:

1. **Security negative cases**: Non-loopback plaintext URL rejection, embedded credentials rejection, query/fragment rejection, and `3xx` redirect refusal.
2. **Full `kiteon-e2ee-v1` end-to-end loop**: Boot `KiteonWsServer` backed by your bridge against a deterministic mock upstream server, pair a `KiteonNodeClient` with a single-use token, and verify:
   - `list_engines` & `get_capabilities` (validated via `parseBackendCapabilitiesSnapshot`),
   - `list_threads` & `create_thread` & `rename_thread` & `delete_thread`,
   - `subscribe_thread` snapshot hydration + live delta streaming with **zero duplicate events**,
   - Reasoning (`thought_chunk`), tool call lifecycle (`tool_call` / `tool_call_update`), and structured `DiffContent`,
   - Bidirectional `permission_request` -> `reply_permission` -> `permission_resolved`,
   - `cancel_turn` fail-closed behavior and `set_mode` / `set_config_option`.
3. **Multi-backend aggregation test**: Mount your bridge alongside `DaemonCore` inside `AggregateSessionBackend` and verify `connectors[]` reporting, thread isolation, and prefixed engine routing.
4. **Clean teardown**: Verify the Node test process exits cleanly with zero hanging sockets or unref'd timer leaks.
