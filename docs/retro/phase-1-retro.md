# Phase 1 Retrospective — Core Skeleton & Minimal E2EE LAN Loop

> **Phase Scope**: Prove the complete local-first, zero-telemetry, application-layer E2EE chain from host ACP daemon to native mobile Flutter client over LAN before introducing rich UI polish in Phase 2.
> **Delivery Model**: Executed in two sequential batches, each gated by an independent `flash` subagent adversarial review, main-model verification, red-green behavioral regression tests, and full privacy/license checks.

---

## 1. Delivered Building Blocks

### Batch 1 — Protocol Contract & Local Host Daemon
- **`docs/adr/0002-protocol-and-e2ee-design.md`**: Formalized `kiteon-e2ee-v1` (pinned Ed25519 host identity, ephemeral X25519 ECDH, SHA-256 transcript binding `clientId` and `clientLabel`, hashed `pairingTokenId` + HMAC `pairingProof` with zero plaintext pairing tokens on the wire, HKDF-SHA256 directional keys, and AES-256-GCM with strict counter nonces and AAD) and the `1 Thread : N EngineSegment` monotonic `seq` wire contract.
- **`packages/protocol`** (`@kiteon/protocol`): Zero-runtime-dependency TypeScript implementation of `kiteon-e2ee-v1`, Windows path normalization (Gate 0 quirks, UNC, `file://host`, `\\?\`, bare drive letters, literal `%XX`), strict runtime frame validation, and cross-language golden test vectors (`test-vectors/e2ee-v1.json`). **7/7 tests passing**.
- **`packages/daemon`** (`@kiteon/daemon`): Lightweight local host daemon (`ws` MIT-only runtime dependency) orchestrating standard stdio ACP servers (`agy acp --stdio --disable-telemetry`), persistent NDJSON `seq` event journal with Windows-safe atomic saves, multi-client permission arbitration, daemon restart recovery (`session/load` with automatic fallback to a new `EngineSegment`), and hardened LAN E2EE WebSocket server with rate/connection limits and backpressure guards. **3/3 deterministic tests passing + live `KITEON_LIVE_AGY=1` E2EE smoke test verified**.

### Batch 2 — Pure-Dart Reusable Client & Minimal Flutter LAN Shell
- **`apps/mobile/packages/kiteon_client`**: Standalone, UI-agnostic pure-Dart package (`cryptography` Apache-2.0, `web_socket_channel` BSD, `meta` BSD) achieving byte-for-byte parity with `@kiteon/protocol` golden vectors and passing real cross-language E2EE integration tests directly against Node `@kiteon/daemon`. Includes monotonic `ThreadTimelineState` reducer with defensive payload validation and strict per-thread serialized subscriptions. **`dart analyze --fatal-infos` clean; 10/10 tests passing**.
- **`apps/mobile`**: Minimal bilingual (`en` / `zh-CN`), light-first monochrome Flutter shell (`600dp` narrow single-pane / wide dual-pane breakpoint) with local secure storage (`flutter_secure_storage`, never persisting one-time pairing tokens or silently overwriting corrupted keys), Android 12+ cloud-backup & D2D extraction rules (`data_extraction_rules.xml`), `network_security_config.xml` (subsequently tightened to `cleartextTrafficPermitted="false"` base-config in the Phase 1–2 security audit), and iOS `NSLocalNetworkUsageDescription` + `NSAllowsLocalNetworking`. **`flutter analyze --fatal-infos` clean; 8/8 unit & widget tests passing**.
- **Compliance & Hygiene**: Zero GPL/AGPL/LGPL dependencies across npm, Dart, and Flutter dependency graphs; `python tools/privacy-guard.py --full` passing with zero warnings.

---

## 2. What Went Well

1. **Sequential batching + independent `flash` adversarial reviews caught real production bugs early**:
   - **Batch 1 review (14 confirmed findings fixed)**: Eliminated plaintext `pairingToken` in `client_hello` (replaced with `pairingTokenId` + `pairingProof`), bound `clientId`/`clientLabel` into the signed handshake transcript, fixed ACP child-process `EPIPE`/`ENOENT` crash paths, added restart recovery, throttled `threads.json` writes during streaming, and hardened WS backpressure & rate limits.
   - **Batch 2 review (8 P1/P2 groups + 4 P3 nits confirmed & fixed)**: Hardened `KiteonClient` against invalid UTF-8 binary frames, post-`await` handshake phase resurrection, concurrent `connect()` races, `subscribeThread` disposal/disconnect leaks, and post-handshake plaintext `handshake_error` injection; isolated `SessionController` state across host switches; prevented `HostStore` from silently wiping corrupted identity/host records; added Android 12+ `dataExtractionRules` and iOS `NSAllowsLocalNetworking`; and fixed tool title preservation, empty `toolCallId` collisions, and small-viewport multi-permission overflow.
2. **Golden test vectors + real cross-language E2E test eliminated guesswork**: Sharing `packages/protocol/test-vectors/e2ee-v1.json` and spawning the real compiled Node `@kiteon/daemon` from Dart `test` immediately verified end-to-end interoperability without needing mocks for the wire protocol.
3. **Strict UI-agnostic boundary kept `kiteon_client` portable**: Separating `apps/mobile/packages/kiteon_client` from Flutter widgets confirmed it can be dropped into other Dart/Flutter clients with zero Flutter SDK dependency.

---

## 3. Key Technical Lessons

- **Dart `StreamSubscription.cancel()` & `FakeAsync` zone behavior**: Awaiting `StreamSubscription.cancel()` on a broadcast `StreamController` inside Flutter `testWidgets` can yield via `Future._nullFuture` outside `FakeAsync` microtasks. More importantly, production teardown should synchronously detach listeners and schedule bounded async client disposal so reconnecting never stalls on a dead mobile socket.
- **Never attach `Completer` / `Stream.firstWhere` waiters without error absorption before intermediate `await`s**: In Dart, if an earlier `await _request(...)` throws before `await batchCompleter.future` is reached, a concurrent `completeError` from stream teardown becomes an unhandled async exception. Pre-registering waiters in teardown sets and absorbing unhandled errors on intermediate futures prevents zone crashes cleanly.
- **Android 12+ backup exclusion requires explicit `dataExtractionRules`**: `android:allowBackup="false"` and `android:fullBackupContent="false"` alone do not block Android 12+ device-to-device (D2D) transfers; explicit `<data-extraction-rules>` excluding all app domains is required for local cryptographic keys.
- **WHATWG / Dart `web_socket` client close codes**: Client-initiated WebSocket close frames in Dart `web_socket_channel` only allow `1000` or `3000..4999` (closing with `1008` throws `ArgumentError`); using application code `4008` for client-side protocol/crypto aborts works consistently across platforms.

---

## 4. Handoff Notes for Phase 2

1. **Align 2–3 concrete user scenarios before coding Phase 2 UI changes** (Rule 4): Specifically confirm thread-list / conversation navigation ergonomics on narrow vs. wide screens, default expansion rules for reasoning/tool blocks, and reconnect / offline draft UX before porting richer UI modules.
2. **Clean selective UI reuse**: Port high-value original Flutter UI components (anchored bidirectional chat list, Markdown + syntax highlighting, inline/full-screen diff viewer, in-session search, draft persistence, offline send queue, image annotation/attachments, offline demo fixture mode) strictly decoupled from legacy transports — keeping `kiteon_client` as the single transport & E2EE layer.
3. **Mobile lifecycle & power discipline**: Add platform network-change listeners (Wi-Fi ↔ cellular), SWR local cache for instant first-frame paint, and background grace-window disconnect + local notifications for pending permission approvals.
4. **Deferred items still tracked on roadmap**: Real QR camera scanner (Phase 2 UX polish alongside manual URI paste), `packages/adapter-sdk` & `packages/adapters/zcode-acp` + same-thread multi-engine handoff + `apps/desktop` (Phase 3), and zero-server BYO E2EE blind relay `packages/relay` (Phase 4).
