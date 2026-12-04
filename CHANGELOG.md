# Changelog

All notable user-visible changes and upgrade notes for **Kiteon** are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), using SemVer (`MAJOR.MINOR.PATCH`) and strictly monotonic date-based mobile build numbers (`YYYYMMDDNN`). Release tags (`v*`) are published only after human sign-off via [docs/release-checklist-v1.0.md](docs/release-checklist-v1.0.md).

---

## [Unreleased]

*(Next planned milestone: Phase 6 / `v1.1` per [docs/PROJECT_PLAN.md](docs/PROJECT_PLAN.md).)*

---

## [1.0.2] - 2026-12-05

Large-screen & foldable adaptive cockpit + full-stack hardening release (`versionCode` base `2026120501`).

### Added & Hardened

- **Large-Screen & Foldable Adaptive Cockpit ([ADR 0009](docs/adr/0009-large-screen-foldable-cockpit-and-multi-pane.md))**:
  - Intent-aware unfolded sidebar collapse, two-column guttered modals, bottom-tabbed Right Companion Inspector (`Diff / Subagent / Plan`) with physical `DisplayFeature` hinge snapping, two-column split `DiffViewerPage`, and `1 / 2 / 3 / 4` multi-pane concurrent sessions with focus-aware bottom reply strip.
  - Stabilized multi-pane soft-keyboard (IME) lifecycle: fixed top-row composer layout so `EditableText` never unmounts across IME animations, piped real `viewInsets` from above `Scaffold` so OS keyboard dismissal cleanly restores the full grid (with modal guards for Mode/Model/Add/Image pickers), and floated completion alert banners cleanly above the workspace without layout shift.
  - Eliminated left-sidebar touch gesture dead zones on wide/foldable viewports (origin-tracked pull/drag from `onHorizontalDragDown`, distance+velocity conversation swipes, diagonal thumb-arc collapse fallback over scrollable lists, wider `16dp` resize divider with `184dp` snap-collapse, and expanded `44×180dp` Android gesture exclusion alignment).
- **Mobile, Daemon, Bridges, Relay & Toolchain Hardening**:
  - Added single-tap remote image loading and opt-in HTTPS-only auto-load toggle for mobile Markdown (always blocking `file://` and unsafe schemes).
  - Hardened multi-backend aggregation offline caching, connector health checks, ACP `fs` sandbox, child env isolation, Windows `.cmd` spawn, `zcode-acp` MCP handling, OpenCode/Qwen/Paseo bridges for long sessions, and Blind Relay pending handshake quotas, rate limits, and channel bounds.
  - Hardened `tools/privacy-guard.py` (`.mobileprovision`/`.p8`, symlink target checks, `user.name` check, redacted output), `tools/license-audit.py` (disk `LICENSE` inspection & source-available/non-commercial rider checks, strict Flutter SDK allowlist), `tools/build_daemon_bundle.py` & `tools/build_release_apks.py` (DEX telemetry descriptor scans, ABI `lib/` verification, `aapt2` badging checks, dirty-tree fail-closed build guard, stale `SHA256SUMS` pruning), Gradle wrapper `distributionSha256Sum` pinning, and CI `--ignore-scripts` + `windows-bundle-smoke`.

### Release Verification

Signed split Android APKs (`kiteon-1.0.2-{arm64-v8a,armeabi-v7a,x86_64}.apk`), portable & Windows x64 standalone Desktop Daemon bundles (`kiteon-daemon-1.0.2-portable.{zip,tar.gz}`, `kiteon-daemon-1.0.2-win-x64.zip`), and unified `SHA256SUMS` for `v1.0.2` are built locally and independently verified after publication via [`.github/workflows/release-verify.yml`](.github/workflows/release-verify.yml) against signing certificate SHA-256 `97bf5efe8f162aec92fb4d75a2bdb4ab01038d107faf85315a48072f375cbab0`.

---

## [1.0.1] - 2026-12-03

Maintenance & hardening release (`versionCode` base `2026120301`).

### Fixed & Improved

- **Canonical Apache-2.0 `LICENSE` & Integrity Guard**: Replaced root `LICENSE` with the exact verbatim Apache License 2.0 text (ensuring automated SPDX / GitHub detection as `Apache-2.0`) and added canonical SHA-256 verification of `LICENSE` and existence/non-empty verification of `NOTICE` inside `tools/license-audit.py`.
- **Android Build-Tools 37+ Release Verification & CI Reliability**: Updated `.github/workflows/release-verify.yml` and `tools/build_release_apks.py` to support Android build-tools 37+ `apksigner` output (`V2 Signer:` format) while failing closed on multi-signer / hybrid-signer APKs; added workflow concurrency serialization, official Gradle caching, and transient-network retries to `.github/workflows/ci.yml`.
- **Loopback-Only Mode (`--local-only`) & Bind Scope Visibility**: Added `--local-only` / `KITEON_LOCAL_ONLY=1` to `@kiteon/daemon` for untrusted/public Wi-Fi usage alongside a self-hosted Blind Relay (rejecting conflicting non-loopback `--host` flags and suppressing persisted LAN URLs), added clear startup bind-scope logging, and documented public Wi-Fi guidance in `SECURITY.md`.
- **Documentation Clarity & Download Verification**: Streamlined `README.md` and `README.zh-CN.md` with an explicit **Verification Scope** matrix, aligned dependency-exception and relay descriptions, and added cross-platform (bash + PowerShell) `SHA256SUMS` verification commands.

### Release Verification

Signed split Android APKs (`kiteon-1.0.1-{arm64-v8a,armeabi-v7a,x86_64}.apk`), portable & Windows x64 standalone Desktop Daemon bundles (`kiteon-daemon-1.0.1-portable.{zip,tar.gz}`, `kiteon-daemon-1.0.1-win-x64.zip`), and unified `SHA256SUMS` for `v1.0.1` are built locally and independently verified after publication via [`.github/workflows/release-verify.yml`](.github/workflows/release-verify.yml) against signing certificate SHA-256 `97bf5efe8f162aec92fb4d75a2bdb4ab01038d107faf85315a48072f375cbab0`.

---

## [1.0.0] - 2026-12-03

Initial public `v1.0.0` release (`versionCode` base `2026120201`).

### Added

- **Pre-Public Depth Expansion — Capability-Adaptive Mobile, Multi-Backend Aggregation, OpenCode & Chinese Ecosystem Bridges (Phase 5.6)**:
  - **Mobile `BackendCapabilitiesSnapshot` Consumption (Batch 5.6-A)**: Connected `SessionController` and `DemoClient` to live `getCapabilities()` snapshots over E2EE (with graceful fallback for older daemons); enforced the 99% silent daily UI policy (hiding unsupported image attachments, cross-engine handoff, workspace/tab CRUD, slash/context cards, and adapting delete vs. archive wording from `deleteSemantics`) alongside a 1% transparent dismissible onboarding banner and inspectable live **Backend Capability Card** in Connection Details (EN/ZH, WCAG AA, responsive at `360x640 @ 2.0x`).
  - **Single-Daemon Multi-Backend Aggregation (Batch 5.6-B, [ADR 0008](docs/adr/0008-single-daemon-multi-backend-aggregation.md))**: Implemented `AggregateSessionBackend` in `@kiteon/daemon` with deterministic `kconn::<cid>::<id>` thread/engine/syncEpoch namespacing, `Promise.allSettled` connector fault isolation, automatic background recovery, lossless v1 `config.json` migration (`enabledBackends[]` + commutative `--backend` / `--backends`), multi-select connector cards and Mounted Connectors status view in the `127.0.0.1` console, and per-thread capability evaluation + subtle connector badges on Kiteon Mobile (only shown when >1 connector is active).
  - **Gate 0 Ecosystem Audit, `@kiteon/bridge-opencode` & Bridge Guide (Batch 5.6-C)**: Audited official permissive protocols for OpenCode Server (`opencode serve`), Codex (`codex app-server` / `codex-acp`), Claude Code ACP (`claude-agent-acp`), and ZCode ([docs/gate0-ecosystem-connectors.md](docs/gate0-ecosystem-connectors.md)); built zero-core-coupling, zero-external-dependency **`@kiteon/bridge-opencode`** (`--backend opencode`, `Official-Spec & Contract-Tested`, loopback/TLS-enforced HTTP REST + SSE, HTTP Basic Auth, redirect refusal, SSE reconnect gap recovery, v1/v2 permission & event fallbacks, and full `AggregateSessionBackend` support); wired OpenCode into `DaemonHub`, console discovery, secret masking/redaction, and `tools/build_daemon_bundle.py`; updated [docs/backend-capability-matrix.md](docs/backend-capability-matrix.md) with two-tier verification honesty (`Live-Verified` vs `Official-Spec & Contract-Tested`) and authored [docs/bridge-authoring-guide.md](docs/bridge-authoring-guide.md).
  - **Chinese AI Coding Ecosystem & `@kiteon/bridge-qwen` (Batch 5.6-E, `v2.3-blueprint`)**: Completed evidence-first Gate 0 protocol audit of major Chinese AI coding tools (**Qwen Code `qwen serve` / `qwen --acp`**, **Kimi Code `kimi acp`**, **Qoder CLI `qodercli --acp`**, **CodeBuddy `codebuddy --acp`**, **iFlow CLI `iflow --experimental-acp`**, **Trae CLI `traecli acp serve`**; deferring experimental `kimi web` to `v1.1` and strictly preserving Rule 1 zero-reverse-engineering on closed-source IDEs); built zero-core-coupling, zero-external-dependency **`@kiteon/bridge-qwen`** (`--backend qwen`, `Official-Spec & Contract-Tested`) bridging Apache-2.0 `qwen serve` HTTP REST + `Last-Event-ID` SSE EventBus + multi-client permission arbitration with full `AggregateSessionBackend`, console, discovery, Bearer token redaction (`QWEN_SERVER_TOKEN`), and portable bundle integration; added all 6 verified Chinese CLI presets to `ACP_ENGINE_PRESETS` and mapped `zcode` to `assets/brand_logos/zhipu.svg` in Kiteon Mobile.
  - **Pre-Public Hardening, Guided Onboarding & Managed Local Servers (Batch 5.6-F, `v2.4-blueprint`)**:
    - **Windows `.cmd` Zero-Shell Safe Spawn & Sandboxed ACP `fs`**: Added `win-spawn.ts` (`resolveSpawnTarget`) to unwrap npm/pnpm/yarn `.cmd` shims directly to `node <entry.js>` with `shell: false` (prioritizing `PATHEXT` over sibling extensionless POSIX shims and failing closed on `cmd.exe` metacharacters for non-Node scripts); implemented workspace-jailed `fs/read_text_file` (canonical `realpath` + pre-FS lexical check, NTFS ADS / slash-mixed UNC / sensitive `.git/{config,hooks,info}` read & full nested `.git` write blocking / daemon `dataDir` blocking, 1-based `line`/`limit` slicing) and permission-gated `fs/write_text_file` (computing structured `DiffContent` and routing through human `permission_request` approval with TOCTOU re-validation and atomic write; `terminal: false`).
    - **Dynamic Engine Capabilities, `authMethods` & Honest `VerificationTier`**: Extended TS & Dart wire contracts with additive `VerificationTier` (`gate0_verified` / `contract_verified` / `unverified_custom`) and `EngineRuntimeCapabilities` (`supportsImages`, `supportsLoadSession`, `requiresAuth`, `authMethods`, `probedAt`); persisted probed ACP capabilities in `EventJournal`; enforced dynamic `supportsImages === false` hiding in Flutter mobile composer + daemon-side `UNSUPPORTED_CAPABILITY` guard; surfaced `verificationTier` strictly in the 1% inspection/setup surfaces (`BackendCapabilityCard` and New Thread / Switch Engine sheets — zero badges on Task Home or active Chat headers).
    - **Foolproof 3-Step Guided Pairing Wizard & Managed Local Server Lifecycle**: Upgraded the `127.0.0.1` console with a default 3-step Guided Pairing Wizard (Step 1 auto-detected installed tools → Step 2 live handshake self-check via CSRF-protected `POST /api/probe/all` with `authMethods` guidance → Step 3 large QR scan + collapsible cellular relay hint) alongside a top-right "Advanced Settings" toggle for the full 4-tab console; added `ManagedServerSupervisor` for optional `127.0.0.1`-only `opencode serve` and `qwen serve` lifecycle (reusing external servers untouched, injecting auth strictly via env, killing owned child trees cleanly on exit, and auto-relaunching on next boot).
    - **Gate 0 Open-Source Harness Audit & `dsh-acp` Preset**: Audited **DeepSeek Harness (`DSH`, MIT)**, **T3 Code (MIT)**, and **Orca (MIT, held on PTY boundary)** in [docs/gate0-ecosystem-connectors.md](docs/gate0-ecosystem-connectors.md) and added `dsh --profile acp` as the 10th built-in ACP preset.
  - **Zero-Prerequisite Windows Bundle, Linear Two-Track Onboarding & Minimalist Mobile Pairing (Batch 5.6-G, `v2.5-blueprint`)**:
    - **Zero-Prerequisite Windows x64 Standalone Bundle & Shortcuts**: Added `kiteon-daemon-1.0.0-win-x64.zip` embedding the official OpenJS-signed MIT Node.js 22 runtime (`app/runtime/node/node.exe` + `LICENSE`) with a clean 3-item root (`Start Kiteon.bat`, `README.txt`, `app/`), silent zero-black-window launcher (`launch-hidden.ps1`), `--foreground` debug flag, and one-click Windows Desktop Shortcut & Start-at-Login APIs/tray actions.
    - **Strictly Linear Two-Track Desktop Onboarding**: Redesigned first-time unpaired console landing to hide technical chrome behind an Advanced Console link and offer Track A (AI Agent One-Click Setup with secret-free prompt + live `config.json` hot-reload) and Track B (Guided Questionnaire separating multi-agent hubs from single CLIs, auto-skipping clean self-checks, minimalist centered QR, and Connected completion screen).
    - **Minimalist Mobile Pairing & Apache-2.0 Gallery QR Import**: Simplified `PairingPage` to a single Scan QR CTA with native Android photo-gallery QR decoding (ZXing, zero telemetry) and safe one-tap clipboard auto-detection.
- **Desktop Daemon Hub, Hardened `127.0.0.1` Console, Zero-Binary Tray & Portable Bundle (Phase 5.5)**:
  - Sharpened public positioning to an **E2EE universal mobile cockpit for any desktop AI coding agent** paired with a local **Kiteon Daemon** connection hub ([ADR 0007](docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md)) and added the standardized 3-part Backend Capability Matrix ([docs/backend-capability-matrix.md](docs/backend-capability-matrix.md)).
  - Added single-source-of-truth `BackendCapabilitiesSnapshot` types, 15-item validators, and encrypted `get_capabilities` RPC across TypeScript (`@kiteon/protocol`, `@kiteon/daemon`, `@kiteon/bridge-paseo`, `@kiteon/bridge-opencode`, `@kiteon/bridge-qwen`) and Dart (`kiteon_client`) with cross-language E2EE parity tests.
  - Added hardened, zero-dependency, bilingual (EN/ZH) `127.0.0.1` browser console with anti-DNS-rebinding `Host` checks, exact port-matched `Origin` + `application/json` CSRF defenses, single-use CSPRNG launch tokens exchanged for `HttpOnly; SameSite=Strict` cookies with server-side idle/max TTLs, strict CSP (`default-src 'self'; frame-ancestors 'none'`), `0o600` `config.json` persistence preserving env secret injection, multi-tier automatic log redaction, local host/engine auto-discovery, custom standard ACP commands & presets, 3-step Blind Relay setup wizard with SSRF-safe health probe, vector SVG QR pairing, one-tap instant device revocation, hot backend switching reusing `DaemonIdentityHost` (zero re-pairing), and live Backend Capability Card.
  - Added per-`--data-dir` single-instance lock (`daemon.lock.json`, `0o600`) with authenticated loopback focus IPC, plus zero-binary OS-native system tray adapters (Windows `.NET NotifyIcon`, macOS JXA `NSStatusBar`, graceful headless fallback on Linux/SSH/CI).
  - Added deterministic cross-platform portable Desktop Daemon bundle builder & smoke verifier (`tools/build_daemon_bundle.py`) producing `kiteon-daemon-1.0.0-portable.{zip,tar.gz}` (including standalone `relay/` deployment files) and extended `.github/workflows/release-verify.yml` & `tools/quality_gate.sh`.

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
  - Automated multi-ecosystem license audit (`tools/license-audit.py`, 174 packages audited: 172 permissive + 2 audited non-propagating exceptions in `THIRD-PARTY-NOTICES.md`, plus canonical Apache-2.0 root `LICENSE` verification), repository & working-tree privacy guard (`tools/privacy-guard.py`), unified `tools/quality_gate.sh`, GitHub Actions CI, bilingual documentation, `SECURITY.md`, `CONTRIBUTING.md` / `CONTRIBUTING.zh-CN.md`, and `THIRD-PARTY-NOTICES.md`.

### Known Limitations

- **Desktop Workbench (`apps/desktop`)** is intentionally unscheduled per [ADR 0007](docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md); desktop host management runs through the portable `Kiteon Daemon` bundle, hardened `127.0.0.1` browser console, and zero-binary OS-native tray (Windows/macOS, with automatic headless fallback on Linux/SSH/CI).
- **iOS client** sources live under `apps/mobile/ios/`, but official prebuilt packages and physical App Store signing are not yet provided.
- **Background grace window**: Kiteon Mobile disconnects cleanly ~180 seconds after backgrounding by design to preserve battery, and automatically reconnects + catches up via `seq` delta sync on foreground resume.
- **Cross-engine handoff in `--backend paseo`**: In-place model switching within the same provider is supported; switching across different providers returns `UNSUPPORTED_IN_BRIDGE` (Paseo binds one agent to one provider).

### Release Verification

Signed Android split APKs (`kiteon-1.0.0-{arm64-v8a,armeabi-v7a,x86_64}.apk`), Desktop Daemon bundles (`kiteon-daemon-1.0.0-win-x64.zip` and cross-platform `kiteon-daemon-1.0.0-portable.{zip,tar.gz}`), and unified `SHA256SUMS` are built locally with `python tools/build_release_apks.py` and `python tools/build_daemon_bundle.py --win-standalone --update-combined-sha256sums` and independently verified after publication by [`.github/workflows/release-verify.yml`](.github/workflows/release-verify.yml).

- **Official signing certificate SHA-256**: `97bf5efe8f162aec92fb4d75a2bdb4ab01038d107faf85315a48072f375cbab0`
- Unified `SHA256SUMS` covering all 6 release artifacts (3 signed split APKs + 1 zero-prerequisite Windows x64 standalone Desktop Daemon bundle + 2 cross-platform portable Desktop Daemon bundles) is attached directly to the `v1.0.0` GitHub Release.
