# Changelog

All notable user-visible changes and upgrade notes for **Kiteon** are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), using SemVer (`MAJOR.MINOR.PATCH`) and strictly monotonic date-based mobile build numbers (`YYYYMMDDNN`). Release tags (`v*`) are published only after human sign-off via [docs/release-checklist-v1.0.md](docs/release-checklist-v1.0.md).

---

## [Unreleased]

### Added
- **Pre-Public Depth Expansion — Capability-Adaptive Mobile, Multi-Backend Aggregation & OpenCode Bridge (Phase 5.6, `v2.2-blueprint`)**:
  - **Batch 5.6-A (Mobile `BackendCapabilitiesSnapshot` Consumption)**: Connected `SessionController` and `DemoClient` to live `getCapabilities()` snapshots over E2EE (with graceful fallback for older daemons); enforced the 99% silent daily UI policy (hiding unsupported image attachments, cross-engine handoff, workspace/tab CRUD, slash/context cards, and adapting delete vs. archive wording from `deleteSemantics`) alongside a 1% transparent dismissible onboarding banner and inspectable live **Backend Capability Card** in Connection Details (EN/ZH, WCAG AA, responsive at `360x640 @ 2.0x`).
  - **Batch 5.6-B (Single-Daemon Multi-Backend Aggregation — [ADR 0008](docs/adr/0008-single-daemon-multi-backend-aggregation.md))**: Implemented `AggregateSessionBackend` in `@kiteon/daemon` with deterministic `kconn::<cid>::<id>` thread/engine/syncEpoch namespacing, `Promise.allSettled` connector fault isolation, automatic background recovery, lossless v1 `config.json` migration (`enabledBackends[]` + commutative `--backend` / `--backends`), multi-select connector cards and Mounted Connectors status view in the `127.0.0.1` console, and per-thread capability evaluation + subtle connector badges on Kiteon Mobile (only shown when >1 connector is active).
  - **Batch 5.6-C (Gate 0 Ecosystem Audit, `@kiteon/bridge-opencode` & Bridge Guide)**: Audited official permissive protocols for OpenCode Server (`opencode serve`), Codex (`codex app-server` / `codex-acp`), Claude Code ACP (`claude-agent-acp`), and ZCode ([docs/gate0-ecosystem-connectors.md](docs/gate0-ecosystem-connectors.md)); built zero-core-coupling, zero-external-dependency **`@kiteon/bridge-opencode`** (`--backend opencode`, `Official-Spec & Contract-Tested`, loopback/TLS-enforced HTTP REST + SSE, HTTP Basic Auth, redirect refusal, SSE reconnect gap recovery, v1/v2 permission & event fallbacks, and full `AggregateSessionBackend` support); wired OpenCode into `DaemonHub`, console discovery, secret masking/redaction, and `tools/build_daemon_bundle.py`; updated [docs/backend-capability-matrix.md](docs/backend-capability-matrix.md) with two-tier verification honesty (`Live-Verified` vs `Official-Spec & Contract-Tested`) and authored [docs/bridge-authoring-guide.md](docs/bridge-authoring-guide.md).
- **Desktop Daemon Hub, Hardened `127.0.0.1` Console, Zero-Binary Tray & Portable Bundle (Phase 5.5 Batch B)**:
  - Added single-source-of-truth `BackendCapabilitiesSnapshot` types, 15-item validators, and encrypted `get_capabilities` RPC across TypeScript (`@kiteon/protocol`, `@kiteon/daemon`, `@kiteon/bridge-paseo`) and Dart (`kiteon_client`) with cross-language E2EE parity tests.
  - Added hardened, zero-dependency, bilingual (EN/ZH) `127.0.0.1` browser console with anti-DNS-rebinding `Host` checks, exact port-matched `Origin` + `application/json` CSRF defenses, single-use CSPRNG launch tokens exchanged for `HttpOnly; SameSite=Strict` cookies, strict CSP (`default-src 'self'; frame-ancestors 'none'`), `0o600` `config.json` persistence preserving `KITEON_RELAY_TOKEN` / `PASEO_PASSWORD` env injection, multi-tier automatic log redaction, local host/engine auto-discovery, custom standard ACP commands & presets, 3-step Blind Relay setup wizard with SSRF-safe health probe, vector SVG QR pairing, one-tap instant device revocation, hot backend switching reusing `DaemonIdentityHost` (zero re-pairing), and live Backend Capability Card.
  - Added per-`--data-dir` single-instance lock (`daemon.lock.json`, `0o600`) with authenticated loopback focus IPC, plus zero-binary OS-native system tray adapters (Windows `.NET NotifyIcon`, macOS JXA `NSStatusBar`, graceful headless fallback on Linux/SSH/CI).
  - Added deterministic cross-platform portable Desktop Daemon bundle builder & smoke verifier (`tools/build_daemon_bundle.py`) producing `kiteon-daemon-1.0.0-portable.{zip,tar.gz}` (including standalone `relay/` deployment files) and extended `.github/workflows/release-verify.yml` & `tools/quality_gate.sh`.

### Changed
- **Pre-Public Positioning, Living Blueprint & Standard Capability Matrix (Phase 5.5 Batch A)**:
  - Sharpened public positioning to an **E2EE universal mobile cockpit for any desktop AI coding agent** paired with a local **Kiteon Daemon** connection hub ([ADR 0007](docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md)), emphasizing stable desktop host execution, zero-prerequisite LAN access, and non-VPN-conflicting self-hosted blind relays.
  - Added the standardized 3-part Backend Capability Assessment Template & Live Compatibility Matrix ([docs/backend-capability-matrix.md](docs/backend-capability-matrix.md)) and upgraded [docs/PROJECT_PLAN.md](docs/PROJECT_PLAN.md) (`v2.1-blueprint`) with formal living-plan change-control governance, guided Desktop Daemon console requirements, and `v1.1` moat priorities.

---

## [1.0.0] - Pre-Public Finalization (Pending `v1.0.0` Tag & Public Flip)

Initial public release candidate baseline (`versionCode` base `2026120201`; ready for explicit human release sign-off before tagging `v1.0.0` and flipping the repository Public).

### Added

- **Core Protocol & Application-Layer E2EE (`@kiteon/protocol` & Dart `kiteon_client`)**:
  - Cross-language TypeScript & Dart wire contract verified by shared golden test vectors (`packages/protocol/test-vectors/e2ee-v1.json`).
  - Mandatory `kiteon-e2ee-v1` authenticated encryption: pinned Ed25519 daemon identity, ephemeral X25519 ECDH (low-order key rejection), HKDF-SHA256 domain-separated session keys, AES-256-GCM with monotonic nonces, and transcript-bound HMAC pairing proofs (zero raw pairing tokens on the wire).
  - Strictly monotonic `seq` event log and lossless reconnect delta replay.
- **Local Host Daemon & Modular ACP Adapters (`@kiteon/daemon`, `@kiteon/adapter-sdk`, `@kiteon/adapter-zcode`)**:
  - Lightweight local host daemon with QR pairing, multi-client broadcast, dual-end permission arbitration, engine model catalog probing, and **same-thread multi-engine handoff (`1 Thread : N ACP Sessions`)**.
  - Reusable `@kiteon/adapter-sdk` (`StdioAcpServer`, `LineJsonRpcSubprocess`, symlink-safe workspace path containment, and black-box `runAcpConformanceSuite`).
  - Standalone `zcode-acp` stdio ACP server wrapping local `zcode app-server`, usable inside Kiteon or any external ACP editor/client.
- **Zero-Knowledge Blind Relay & Transport Racing (`@kiteon/relay` & Mobile)**:
  - Stateless zero-knowledge E2EE blind WebSocket relay supporting both **Cloudflare Workers Durable Objects** (Free & Paid tiers via `new_sqlite_classes`) and **self-hosted Docker**, with Ed25519 challenge-response slot auth and optional post-upgrade constant-time `RELAY_ACCESS_TOKEN`.
  - Mobile Happy-Eyeballs LAN-head-start (`150 ms`) + Blind Relay racing, native Android `ConnectivityManager.NetworkCallback` debounced recovery, and bilingual `LAN` / `Relay` transport badges.
- **Optional Pluggable Backend & Paseo Bridge (`@kiteon/bridge-paseo`)**:
  - Decoupled `KiteonSessionBackend` & `DaemonIdentityHost` allowing `--backend paseo` to bridge a local Paseo desktop daemon (`ws://127.0.0.1:6767/ws`) while keeping the same daemon identity and paired mobile keys.
  - Optional capability-negotiated `Project → Workspace → Tab` hierarchy, mobile workspace CRUD (`Local Directory` / `Git Worktree`), default-collapsed in-conversation Tab switcher, and provider quota quick view.
- **Native Flutter Mobile Client (`apps/mobile`)**:
  - Light-first design baseline with finalized WCAG AA Teal brand accent (`#0F766E` / `#14B8A6`), adaptive launcher icons, system dark mode, full English & Simplified Chinese UI, and responsive `< 600dp` single-pane / `>= 600dp` wide dual-pane layouts.
  - Turn-grouped document-flow conversation view, collapsible thought & tool cards, syntax-highlighted Markdown, inline/full-screen Diff viewer, in-session search, draft persistence, offline send queue, image attachments, usage quick view, and local SWR instant-paint cache.
  - Pure Apache-2.0 on-device QR scanning (AndroidX CameraX + ZXing Core), local approval/completion notifications, app lock (`FLAG_SECURE` / iOS privacy veil), and OS cloud backup exclusion (`allowBackup="false"`).
- **Governance, Security & Quality Gates**:
  - Automated multi-ecosystem license audit (`tools/license-audit.py`, 174 packages audited, zero GPL/AGPL), repository & working-tree privacy guard (`tools/privacy-guard.py`), unified `tools/quality_gate.sh`, GitHub Actions CI, bilingual documentation, `SECURITY.md`, `CONTRIBUTING.md` / `CONTRIBUTING.zh-CN.md`, and `THIRD-PARTY-NOTICES.md`.

### Known Limitations

- **Desktop Workbench (`apps/desktop`)** is intentionally deferred; desktop orchestration is currently headless CLI (`kiteon-daemon`) or bridged via `--backend paseo`.
- **iOS client** sources live under `apps/mobile/ios/`, but official prebuilt packages and physical App Store signing are not yet provided.
- **Background grace window**: Kiteon Mobile disconnects cleanly ~180 seconds after backgrounding by design to preserve battery, and automatically reconnects + catches up via `seq` delta sync on foreground resume.
- **Cross-engine handoff in `--backend paseo`**: In-place model switching within the same provider is supported; switching across different providers returns `UNSUPPORTED_IN_BRIDGE` (Paseo binds one agent to one provider).

### Release Verification

Signed Android split APKs (`kiteon-1.0.0-{arm64-v8a,armeabi-v7a,x86_64}.apk`), cross-platform Desktop Daemon portable bundles (`kiteon-daemon-1.0.0-portable.{zip,tar.gz}`), and unified `SHA256SUMS` are built locally with `python tools/build_release_apks.py` and `python tools/build_daemon_bundle.py --update-combined-sha256sums` and independently verified after publication by [`.github/workflows/release-verify.yml`](.github/workflows/release-verify.yml).

- **Official signing certificate SHA-256**: `97bf5efe8f162aec92fb4d75a2bdb4ab01038d107faf85315a48072f375cbab0`
- Per-APK `SHA256SUMS` are attached directly to the `v1.0.0` GitHub Release.
