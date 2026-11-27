# Phase 4 Retrospective — Zero-Knowledge Blind E2EE Relay & LAN/Relay Transport Racing

- **Date**: 2026-11-27
- **Scope**: Zero-server remote connectivity (`packages/relay`, daemon outbound relay uplink `--relay`, mobile Happy-Eyeballs LAN/Relay transport racing, native Android network-change recovery, and cross-language zero-plaintext wire verification).

---

## 1. Delivered Outcomes

### Batch 1 — Protocol Primitives & Standalone Blind Relay (`540b827`)
- Recorded architectural and cryptographic design in [ADR 0003](../adr/0003-zero-knowledge-blind-relay-and-transport-racing.md).
- Extended `@kiteon/protocol` and Dart `kiteon_client` with deterministic channel ID derivation (`computeRelayChannelId`, verified bit-for-bit against a shared cross-language golden vector), stateless Ed25519 daemon slot challenge-response signing/verification, strict WebSocket URL & endpoint builders (`buildRelayEndpoints`, `assertStrictWebSocketUrl`), `DAEMON_OFFLINE` handshake error code, and backward-compatible `&relay=<clientUrl>` pairing URIs.
- Created standalone `@kiteon/relay` (`packages/relay`):
  - **Node / Docker server** (`KiteonRelayServer` + CLI + multi-stage `node:22-alpine` non-root `Dockerfile` + `docker-compose.yml`).
  - **Cloudflare Workers Durable Object** (`KiteonRelayRoom` + `wrangler.toml` using `new_sqlite_classes` for Free and Paid tier compatibility, pure WebCrypto `Ed25519` + `SHA-256`, zero Node runtime dependencies).
  - Strictly blind client multiplexing (`/c/<channelId>` speaks unmodified `kiteon-e2ee-v1`; `/d/<channelId>` authenticates via Ed25519 challenge-response + optional constant-time `RELAY_ACCESS_TOKEN` sent post-upgrade, never in URL query strings).

### Batch 2 — Daemon Shared Session Router & Outbound Relay Uplink (`860da61`)
- Refactored `packages/daemon` to extract a transport-agnostic `KiteonSessionRouter` + `KiteonTransportSocket` seam shared 100% by direct LAN `KiteonWsServer` and remote `RelayUplinkClient` (preserving identical `kiteon-e2ee-v1` pinning, rate limiting, backpressure, and RPC dispatch).
- Implemented `RelayUplinkClient` with Ed25519 challenge-response auth, optional `RELAY_ACCESS_TOKEN`, exponential-backoff auto-reconnect, application-level `ping`/`pong` liveness detection, per-virtual-socket unflushed byte tracking, and clean virtual-socket teardown.
- Wired `--relay` (`KITEON_RELAY_URL`) and `--relay-token` (`KITEON_RELAY_TOKEN`) into `packages/daemon/src/cli.ts`, embedding `&relay=<clientUrl>` into printed pairing QR codes and URIs.
- Added full-stack Node and cross-language **Dart `KiteonClient` ↔ Node `KiteonRelayServer` ↔ Node `RelayUplinkClient` + `DaemonCore` ↔ `zcode-acp`** integration tests proving multi-client LAN+Relay sync and **zero plaintext leakage** on the relay wire.

### Batch 3 — Mobile Happy-Eyeballs Racing, Network-Change Recovery & Emulator E2E
- Extended `HostProfile` and `HostStore` with optional `relayUrl` and added an optional Blind Relay URL field in `_EditHostDialog` while keeping pinned Ed25519 `daemonIdentityPub` immutable.
- Implemented Happy-Eyeballs LAN-head-start (`400 ms`) + Blind Relay transport racing in `SessionController`: fast LAN skips relay completely; stalled or fast-failing LAN automatically fails over to Relay; losing candidates are immediately disposed; foreign-LAN MITM responses never block an authenticated pinned Relay path; bilingual `DAEMON_OFFLINE` messaging surfaces when relay is online but the host daemon is offline.
- Added lightweight native Android `ConnectivityManager.NetworkCallback` `EventChannel` (`dev.kiteon/network`, zero third-party native plugins) and injectable Dart `NetworkMonitor` integrated with `MobileLifecycleManager` (600 ms debounce, non-disruptive `ping()` liveness probe before triggering re-race).
- Displayed crisp bilingual `Relay` / `中继` and `LAN` / `局域网` transport badges in the top-bar host switcher pill and saved-host tiles.
- Verified end-to-end on Android API 36 emulator against a live Blind Relay + daemon host with a deliberately unreachable LAN address: automatic Blind Relay failover, EN/ZH transport badges, Relay URL persistence/editing, E2EE chat streaming, **25 captured relay frames with 0 plaintext leaks**, and clean `logcat`.

---

## 2. Adversarial Review Lessons Learned

Every batch underwent an independent `flash` adversarial audit with all confirmed findings verified and fixed with behavioral regression tests:

1. **Batch 1 (9 findings fixed — 5 P1, 3 P2, 1 P3)**:
   - Unwrapped `new URL()` in the Node HTTP handler would have allowed an unauthenticated remote crash on malformed request targets.
   - JSON escaping of control characters (`\x00` -> `\u0000`, 6x inflation) inside `RelayDataFrame` could blow past daemon/Cloudflare frame caps unless serialized wire byte length is checked *before* forwarding to the shared daemon uplink.
   - Cloudflare Workers Free tier requires `new_sqlite_classes` Durable Object migrations rather than legacy `new_classes`.
   - Multi-stage monorepo `Dockerfile` builds must copy all sibling workspace `package.json` manifests referenced by `package-lock.json` and honor `RELAY_BASE_PATH` in `HEALTHCHECK`.
   - Strict URL validation parity between TS `URL` and Dart `Uri.parse` requires explicit raw-authority checks for `:0`, empty `:`, trailing `#`, and bare `@`.
2. **Batch 2 (8 findings fixed — 4 P1, 3 P2, 1 P3)**:
   - `RelayVirtualSocket` must enforce raw `maxClientPayloadBytes` in addition to envelope `maxDaemonPayloadBytes` so one oversized response never terminates the shared daemon uplink, and must isolate per-virtual-socket in-flight byte accounting so one slow client never cascade-closes sibling healthy relay sessions.
   - Applying per-IP pending handshake cap (`2`) to an aggregate `"relay"` key allowed a 2-connection lockout; dedicated relay pending/rate budgets isolate relay traffic without starving LAN.
   - `closeWithTerminateFallback` must check `isClosed` rather than `isOpen` because `ws.close()` immediately transitions `readyState` to `CLOSING`.
   - `RelayUplinkClient` must require `authSent` before accepting `relay_ready`, allow `start()` after `auth_failed`, and `KiteonWsServer.close()` must not tear down active relay sessions sharing a router.
3. **Batch 3 (7 findings fixed — 2 P1, 3 P2, 2 P3)**:
   - Seeding Android `NetworkCallback` state synchronously from `cm.activeNetwork` + `getNetworkCapabilities` (guarded by `Build.VERSION.SDK_INT >= N`, synchronized lock, and sink identity check) prevents offline cold boots from swallowing the first online transition.
   - `PlatformNetworkMonitor` must share one broadcast `StreamController` rather than `Stream.multi` so multiple subscribers cannot break the single underlying `EventChannel` handler.
   - Post-demo connection failures (`saveHost` / `listThreads`) must gate error cleanup on `!_isDemoMode` (not captured `fromDemo`), and cold boots with an empty local cache must seed `_activeHost` from `_savedHosts.first` so `NetworkMonitor` can auto-recover when connectivity returns.

---

## 3. Handoff to Phase 5 / Physical-Device Verification

- **Next immediate verification**: Physical smartphone over real 4G/5G cellular against a user-deployed Cloudflare Workers or Docker `@kiteon/relay` instance (validating real carrier NAT handovers, Wi-Fi ↔ 5G failover, and idle battery usage).
- **Phase 5 readiness**: Bilingual docs (`README.md` / `README.zh-CN.md`), `CONTRIBUTING.md`, `SECURITY.md`, `THIRD-PARTY-NOTICES.md`, unified `tools/quality_gate.sh`, and explicit human sign-off checklist prior to any public release or `v1.0.0` tag.
- **Deferred items (unchanged)**: Desktop Workbench (`apps/desktop`) and v1.1 backlog (`tsnet` userspace mesh evaluation, additional turnkey engine presets).
