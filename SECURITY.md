# Security Policy

Kiteon is designed from commit #1 as a **local-first, zero-telemetry, end-to-end encrypted (E2EE)** cross-device controller for ACP-compatible AI coding agents. This document summarizes Kiteon's security architecture, trust boundaries, supported versions, and vulnerability reporting process.

---

## 1. Security Architecture & Guarantees

### Application-Layer End-to-End Encryption (`kiteon-e2ee-v1`)
All network traffic between Kiteon Daemon and Kiteon Mobile (over both direct LAN and any self-hosted blind relay) is protected by `kiteon-e2ee-v1` (see [ADR 0002](docs/adr/0002-protocol-and-e2ee-design.md)):

- **Pinned host identity**: Each daemon generates a persistent Ed25519 identity keypair stored locally in its data directory. Pairing binds the client permanently to `daemonIdentityPub`; subsequent edits to a saved host's LAN URL or relay URL never alter the pinned Ed25519 key.
- **Forward-secret key exchange**: Every session performs a fresh ephemeral X25519 ECDH handshake (rejecting low-order public keys) authenticated by the daemon's Ed25519 signature over the full handshake transcript.
- **Authenticated encryption**: Bidirectional session keys are derived via `HKDF-SHA256` with domain separation and used with `AES-256-GCM` and strictly monotonic nonces, defending against replay, reordering, and tampering.
- **Zero raw pairing tokens on the wire**: Single-use pairing tokens (`ttl` bounded, default 300 s) are never sent in plaintext over WebSockets; the client proves knowledge via a transcript-bound HMAC proof during the handshake.

### Zero-Knowledge Blind Relay (`@kiteon/relay`)
When remote access is enabled via `--relay` (see [ADR 0003](docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)):

- The relay is **self-hosted by the user** (Cloudflare Workers Durable Objects or Docker). Kiteon ships zero hardcoded developer-operated relay endpoints.
- Relay channel identifiers are derived deterministically as `base64url(SHA-256("kiteon-relay-channel-v1" || daemonIdentityPub))`.
- Daemon uplinks prove slot ownership via a fresh stateless Ed25519 challenge-response signature plus an optional owner `RELAY_ACCESS_TOKEN` sent post-upgrade inside `relay_auth` (never in URL query strings) and verified in constant time.
- All client-daemon frames traverse the relay strictly as opaque `kiteon-e2ee-v1` ciphertexts. Automated Node and Dart E2EE/relay wire tests, plus manual Android emulator packet-capture verification (`docs/retro/phase-4-retro.md`), assert **zero plaintext leakage** of prompts, replies, reasoning, diffs, or pairing tokens.

### Mobile Hardening & Local Data Boundaries
- **Zero telemetry & opt-in quota queries**: No analytics SDKs, crash-reporting beacons, or silent outbound calls to non-user-declared hosts. Optional user-configured external quota API key queries are strictly opt-in (disabled by default, HTTPS-only). On-device QR scanning uses pure Apache-2.0 CameraX + ZXing Core (no proprietary ML Kit / telemetry bundles).
- **Markdown image safety**: Markdown rendering unconditionally blocks local file (`file://`, bare paths) and unsafe-scheme images, caps inline `data:` image decoding size, and does not auto-fetch remote images by default (remote URLs render as a single-tap placeholder card). Users who prefer automatic rendering can opt in to **Auto-load Markdown remote images** in Settings (HTTPS-only; cleartext `http://` never auto-loads).
- **Secure storage & transport stack clarity**: Paired keys, app-lock secrets, and optional user-configured quota tokens live in OS secure storage (`Android Keystore` / `iOS Keychain` via `flutter_secure_storage`) and are excluded from OS cloud backups (`allowBackup="false"` / `data_extraction_rules.xml`). On Android, `network_security_config.xml` (`cleartextTrafficPermitted="false"`) governs Android native HTTP/WebView stacks, while Dart `dart:io` sockets (used for local LAN `ws://` and `wss://` relay connections) enforce mandatory application-layer `kiteon-e2ee-v1` regardless of transport scheme.
- **Android manifest permissions**: App source declares four permissions (`INTERNET`, `ACCESS_NETWORK_STATE`, `CAMERA`, `POST_NOTIFICATIONS`); the merged release APK manifest additionally includes `VIBRATE` (from `flutter_local_notifications`) and AndroidX Core's signature-level `DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION`.
- **Screen privacy**: App lock enforces `FLAG_SECURE` on Android and a privacy veil on iOS when locked or backgrounded.
- **Release signing isolation**: Release builds never fall back silently to a debug keystore (`apps/mobile/android/app/build.gradle.kts`).

### Network Bind Scope & Untrusted Wi-Fi Guidance
- **Local Console (`127.0.0.1:8766`)**: Always bound strictly to loopback (`127.0.0.1`) with anti-DNS-rebinding `Host` validation, exact port-matched `Origin` + `application/json` CSRF checks, strict CSP (`default-src 'self'; frame-ancestors 'none'`), and single-use launch tokens exchanged for `HttpOnly; SameSite=Strict` cookies.
- **E2EE WebSocket Hub (`:8765`)**: Binds `0.0.0.0` by default so phones on the same trusted home/office Wi-Fi can scan the QR code with zero firewall or CLI configuration. All pre-auth handshakes enforce mandatory `kiteon-e2ee-v1`, transcript-bound HMAC pairing proofs, per-IP handshake rate limits, and connection timeouts.
- **Public / Untrusted Wi-Fi (`--local-only`)**: When operating on untrusted networks alongside a self-hosted Blind Relay, pass `--local-only` (or `KITEON_LOCAL_ONLY=1` / `--host 127.0.0.1`) to bind strictly to loopback and disable all inbound LAN listeners while retaining encrypted remote access via your relay.

### Compliance & Scope Boundaries
- Kiteon connects strictly through official public CLI/ACP entrypoints (`agy acp`, `zcode-acp`, 10 verified ACP CLI presets, and opt-in official bridges such as `@kiteon/bridge-paseo`, `@kiteon/bridge-opencode`, and `@kiteon/bridge-qwen` over loopback/TLS).
- Kiteon never reverse-engineers private vendor protocols, never proxies or stores vendor OAuth tokens on remote servers, and enforces canonical `realpath` workspace containment in `@kiteon/adapter-sdk` and `@kiteon/daemon` (`WorkspaceFsSandbox`).

---

## 2. Supported Versions

| Version | Security Support |
| :--- | :--- |
| `1.0.x` / `main` | Supported |
| Pre-`1.0` development snapshots (`0.1.x`) | Best-effort fixes on `main` only |

---

## 3. Reporting a Vulnerability / 漏洞报告

If you discover a security vulnerability in Kiteon (protocol cryptography, E2EE handshake, relay isolation, daemon/adapter path containment, or mobile key storage):

1. **Do not open a public GitHub Issue** with exploit details or proof-of-concept payloads.
2. Report privately using **GitHub Security Advisories** ("Report a vulnerability" under the repository's **Security** tab).
   *(安全漏洞请通过仓库 **Security** 标签页下的 GitHub 私有漏洞报告渠道提交，请勿公开提交 Issue。)*
3. Include:
   - Affected package/component and commit SHA or release version.
   - A clear reproduction scenario or minimal proof of concept.
   - Estimated impact (e.g., plaintext exposure, auth bypass, path traversal, DoS).
4. **Response expectations**:
   - Maintainers aim to acknowledge private reports within **72 hours** and provide a remediation plan or timeline once confirmed.
   - Confirmed fixes include a red-green behavioral regression test and a horizontal scan of sibling code paths before coordinated disclosure.

---

## 4. Security Verification Commands

Contributors and auditors can independently verify Kiteon's security and hygiene gates locally:

```bash
# Run the full pre-release gate (privacy guard, license audit, E2EE & cross-language tests, mobile checks)
bash tools/quality_gate.sh

# Run cross-language E2EE golden vector & protocol tests directly
npm --workspace=@kiteon/protocol run test
cd apps/mobile/packages/kiteon_client && dart test
```
