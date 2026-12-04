# ADR 0003 — Zero-Knowledge Blind E2EE Relay & LAN/Relay Transport Racing

- **Status**: Accepted
- **Date**: 2026-11-27
- **Deciders**: Maintainer (Phase 4 kickoff)

---

## Context

Phases 1–3 established a local-first LAN WebSocket loop (`kiteon-e2ee-v1`) connecting `Kiteon Daemon` and `Kiteon Mobile` with pinned Ed25519 identities, ephemeral X25519 forward secrecy, and AES-256-GCM directional counters.

To support seamless remote control over cellular (4G/5G) or external Wi-Fi without requiring users to expose home router ports, run a conflicting system VPN, or trust a developer-operated cloud service, Phase 4 introduces a **Bring-Your-Own (BYO) Zero-Knowledge Blind Relay** (`packages/relay`) and **LAN/Relay smart transport racing**.

Design invariants (per Founding Rules 1–3):
1. **Zero developer-operated servers**: Zero hardcoded relay domains in code; users self-host via one-click **Cloudflare Workers** or a single **Docker** command, or provide any existing `wss://` reverse-proxy/tunnel URL.
2. **Strict zero-knowledge**: The relay must never receive private keys, raw pairing tokens, session keys, or decrypted application payloads, and must never persist traffic.
3. **Zero client crypto changes**: Existing `kiteon-e2ee-v1` client handshakes and framing must work identically across LAN and blind relay transports.
4. **Minimal permissive footprint**: Core relay logic stays strictly zero-business-logic with zero proprietary or GPL/AGPL dependencies (`ws` [MIT] for Node/Docker; WebCrypto + Durable Objects API for Cloudflare Workers; initially ~200 lines in prototype, hardened to ~2,200 lines across both runtimes).

---

## Decision

### 1. Transparent Client Sockets + Multiplexed Daemon Uplink
To keep mobile/desktop clients 100% transport-agnostic while supporting multiple simultaneous clients behind one NAT-traversing daemon:
- **Client endpoint (`/c/<channelId>`)**: Clients connect over standard WebSocket (`wss://<relay>/c/<channelId>`) and speak unmodified `kiteon-e2ee-v1` frames (`client_hello` → `server_hello` → `client_auth` → `server_ready` → `enc`). Custom `wss://` reverse proxies (e.g., Cloudflare Tunnel, Caddy, Nginx pointing to the daemon's `/ws`) therefore behave identically to a relay endpoint.
- **Daemon uplink (`/d/<channelId>`)**: The host daemon maintains a single outbound WebSocket to `<relay>/d/<channelId>` with exponential-backoff reconnect and lightweight keepalive pings. The relay wraps/unwraps client frames in a tiny JSON multiplexing envelope (`open`, `data`, `close`, `ping`/`pong`) keyed by ephemeral per-connection `connId`, forwarding `payload` strictly as an opaque string without JSON parsing or inspection.
- **Offline fast-fail**: If a client connects to `/c/<channelId>` while no authenticated daemon uplink is active, the relay immediately responds with a standard `handshake_error` frame (`code: "DAEMON_OFFLINE"`) and closes with code `1013`.

### 2. Stateless Cryptographic Daemon Slot Authentication
To prevent unauthorized parties from squatting or hijacking `/d/<channelId>` without requiring any relay-side database or registration:
1. **Deterministic unguessable channel ID**:
   `channelId = base64url(SHA-256("kiteon-relay-channel-v1" || daemonIdentityPub))` (32 bytes / 43 canonical base64url chars).
2. **Fresh Ed25519 challenge-response**:
   - Upon daemon connect to `/d/<channelId>`, the relay sends `{ type: "relay_challenge", v: 1, challenge: <b64url 32B> }`.
   - The daemon signs `"kiteon-relay-daemon-v1|" || channelId || challengeBytes` with its persistent Ed25519 `daemonIdentityPriv` and sends `{ type: "relay_auth", v: 1, daemonIdentityPub, sig, accessToken? }`.
   - The relay verifies:
     1. Optional owner-configured `RELAY_ACCESS_TOKEN` (constant-time equality, never placed in URL query strings so proxy logs cannot leak it).
     2. `computeRelayChannelId(daemonIdentityPub) === channelId`.
     3. Valid Ed25519 signature over the challenge using `daemonIdentityPub` (via Node `node:crypto` or WebCrypto `Ed25519` in Cloudflare Workers).
   - On success, the relay sends `{ type: "relay_ready", v: 1, channelId }` and replaces any stale prior uplink for that `channelId`.

### 3. Backward-Compatible Pairing URI & Host Profile
- Extend `kiteon://pair?v=1&url=...&dpk=...&tok=...` with an optional `&relay=<wss-client-url>` parameter (validated as strict `ws://` or `wss://` without embedded credentials or fragments).
- Persist optional `relayUrl` alongside `url` on mobile `HostProfile` while keeping Ed25519 key pinning (`daemonIdentityPub`) immutable during host edits.

### 4. Happy-Eyeballs LAN-Head-Start Racing & Network-Change Rebuild
- When a paired host has both a LAN `url` and a `relayUrl`:
  1. Start the LAN E2EE attempt at `t = 0`.
  2. Start the Relay E2EE attempt after a **150 ms** LAN head-start *(tuned from initial 400 ms during mobile latency optimization)* — or immediately if LAN fails fast (e.g., `EHOSTUNREACH` / `Connection refused`).
  3. The first connection to complete the full authenticated `kiteon-e2ee-v1` handshake (`server_ready`) wins; the losing attempt is immediately disposed to avoid duplicate daemon sessions or leaked sockets.
- On mobile, platform network-change notifications (Android `ConnectivityManager.NetworkCallback` via lightweight `EventChannel`, zero extra third-party plugins) trigger a debounced reconnect/re-race when switching between Wi-Fi and cellular so stale sockets recover promptly without aggressive background polling.

---

## Consequences

- **Positive**:
  - End-to-end security guarantees from ADR 0002 remain completely intact even against an actively malicious relay (MITM, pairing-token theft, tampering, reorder, and replay are all cryptographically prevented).
  - Single-command Docker and one-click Cloudflare Workers deployments share identical wire semantics and security checks.
  - Zero extra third-party native plugins required on mobile; zero GPL/AGPL dependencies introduced.
- **Trade-offs**:
  - The relay observes transport metadata (connection timing, packet sizes, IP addresses, and opaque `channelId`) inherent to any WebSocket relay; all conversation content, prompts, diffs, images, and credentials remain strictly E2EE ciphertext.
  - Cloudflare Workers WebSocket payloads are capped per frame (~1–12 MiB depending on runtime/plan); both relay and daemon enforce conservative payload caps and backpressure limits.
