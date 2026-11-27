# ADR 0005: Pluggable Daemon Backend (`KiteonSessionBackend`) & Standalone Paseo Bridge (`packages/bridges/paseo`)

- **Status**: Accepted
- **Date**: 2026-11-28
- **Related**:
  - [ADR 0001: Architecture & Modular Boundaries](0001-architecture-and-modular-boundaries.md)
  - [ADR 0002: Protocol & E2EE Design](0002-protocol-and-e2ee-design.md)
  - [ADR 0003: Zero-Knowledge Blind Relay & Transport Racing](0003-zero-knowledge-blind-relay-and-transport-racing.md)

---

## 1. Context

Kiteon's desktop workbench (`apps/desktop`) is intentionally deferred per ADR 0001 while the Flutter mobile client (`apps/mobile`) and E2EE transport (`kiteon-e2ee-v1` + self-hosted blind relay) are already production-grade.

Contributors and users who use an open-source local desktop agent environment such as **Paseo** (Apache-2.0, local daemon on `ws://127.0.0.1:6767/ws`) face a split-brain dilemma:

- Running `kiteon-daemon` directly against ACP engines keeps Kiteon Mobile isolated from conversations running in the desktop environment.
- Switching exclusively to another app's mobile client forfeits Kiteon's Flutter document-flow UX, bilingual UI, app-lock, LAN-first + self-hosted zero-knowledge relay racing, and clean path to Kiteon's future native desktop workbench.

To honor ADR 0001's "building blocks" principle, Kiteon's E2EE gateway (`KiteonWsServer`, `RelayUplinkClient`, `KiteonSessionRouter`, Ed25519 identity, and pairing trust store) should be cleanly decoupled from the execution backend so users can plug in either:

1. **Native ACP backend (`--backend acp`, default)**: `DaemonCore` orchestrating local stdio ACP servers directly (also serving Kiteon's future native desktop workbench).
2. **External desktop bridge (`--backend paseo`, optional package)**: A standalone bridge connecting over loopback to a local Paseo daemon via its official Apache-2.0 SDK (`@getpaseo/client`).

---

## 2. Decisions

### 2.1 Extract `DaemonIdentityHost` and `KiteonSessionBackend` in `@kiteon/daemon`

1. **`DaemonIdentityHost`** (`packages/daemon/src/core/identity-host.ts`): Owns `IdentityAndTrustStore` (`identity.json`) and single-use HMAC-bound pairing tokens.
   - Switching between `--backend acp` and `--backend paseo` against the same `--data-dir` preserves the exact same `daemonId`, Ed25519 keypair, paired mobile clients, and blind-relay `channelId`. Paired mobile clients reconnect with zero re-pairing.
2. **`KiteonSessionBackend`** (`packages/daemon/src/core/backend.ts`): Narrow 14-method interface consumed by `KiteonSessionRouter`, `KiteonWsServer`, and `RelayUplinkClient`.
   - Methods that may perform local IPC/WebSocket I/O in bridge implementations (`listEngines`, `listThreads`, `subscribeThread`, `cancelTurn`, `replyPermission`) accept `Promise<T> | T`.
   - `KiteonSessionRouter` guards async `subscribeThread` calls against mid-flight socket disconnect (immediately invoking `unsubscribeThread` if the socket closes while awaiting hydration).
   - `DaemonCore` implements `KiteonSessionBackend` directly with full backward compatibility.

### 2.2 Isolate the Paseo Bridge in `packages/bridges/paseo` (`@kiteon/bridge-paseo`)

- **Zero dependency leakage into `@kiteon/daemon`**: Only `@kiteon/bridge-paseo` depends on `@getpaseo/client` (Apache-2.0, permissive transitive deps: `ws`, `zod`, `@getpaseo/protocol`, `@getpaseo/relay`).
- `@kiteon/daemon` CLI loads `@kiteon/bridge-paseo` lazily via dynamic `import()` only when `--backend paseo` is selected.
- Removing or disabling `packages/bridges/paseo` leaves `@kiteon/daemon`, `@kiteon/protocol`, `@kiteon/relay`, and `apps/mobile` completely unaffected.

### 2.3 Security & Loopback Containment

- Default target URL is loopback-only: `ws://127.0.0.1:6767/ws`.
- Non-loopback plaintext `ws://` targets are rejected unless explicitly overridden or secured with `wss://`, preventing accidental plaintext leakage of local agent traffic or daemon passwords over LAN/WAN.
- Optional daemon password (`--paseo-password` or `PASEO_PASSWORD`) is never logged or echoed.
- All mobile traffic remains protected end-to-end by `kiteon-e2ee-v1` (LAN direct or self-hosted blind relay).

### 2.4 Semantic Alignment Matrix (Confirmed Boundaries)

| Kiteon Operation | Native ACP (`--backend acp`) | Paseo Bridge (`--backend paseo`) |
| :--- | :--- | :--- |
| `list_engines` / `probe_engine` | Local ACP engines + cached models | Paseo available providers + models (`antigravity`, `zcode`, etc.) |
| `list_threads` | Local `EventJournal` threads | Active non-archived Paseo agents (live `thread_updated` / `thread_deleted` push) |
| `create_thread` | Spawn ACP session + journal | Create Paseo agent in matching project/workspace |
| `subscribe_thread` | Replay `EventJournal` after `seq` | Fetch Paseo timeline + live stream translated to monotonic `seq` `EventRecord`s |
| `send_prompt` (text + images) | ACP `session/prompt` | Paseo `sendMessage` (text + image attachments) |
| `cancel_turn` | ACP `session/cancel` | Paseo `cancelAgent` |
| `reply_permission` | Dual-end ACP permission arbitration | Paseo `respondToPermission` (shared with Paseo Desktop) |
| `set_mode` / `set_config_option` | ACP mode / model / thought level | Paseo `setAgentMode` / `setAgentModel` / thinking option (same provider) |
| `rename_thread` | Update journal title | Paseo agent title update |
| `delete_thread` | Delete local thread & JSONL | **Paseo `archiveAgent` (soft-delete / reversible)** to protect desktop sessions |
| `switch_engine` | In-place `EngineSegment` handoff (`1 Thread : N Engines`) | **Same engine**: delegates model switch cleanly. **Cross-engine**: returns explicit `UNSUPPORTED_IN_BRIDGE` error (Paseo binds 1 agent = 1 provider; users start a new agent with the target engine instead of mutating desktop state silently) |

---

## 3. Consequences

- **Positive**: Kiteon Mobile connects seamlessly to Paseo Desktop with zero Flutter code changes, zero re-pairing when switching backends, zero vendor lock-in, and clean Apache-2.0 isolation.
- **Trade-offs**: In `--backend paseo` mode, in-place cross-engine switching within a single timeline is unavailable (inherent to Paseo's 1-agent-per-provider model), and sequence numbers (`seq`) are assigned per bridge process lifetime (clients cleanly resync via `sync_batch` on reconnect if bridge restarts).
