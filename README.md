<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/kiteon-wordmark-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/kiteon-wordmark-light.svg" />
    <img alt="Kiteon" src="assets/brand/kiteon-wordmark-light.svg" height="44" />
  </picture>
</h1>

English | [简体中文](README.zh-CN.md)

> **Early Adopter Release (`v1.0`)** · Apache-2.0 · Local-first · Zero telemetry · Mandatory application-layer E2EE (`kiteon-e2ee-v1`) · No developer-operated servers.
> Jump to: [Quick Start](#quick-start) · [Verification Scope](#verification-scope) · [Design Decisions](docs/decisions.md) · [Backend Capability Matrix](docs/backend-capability-matrix.md) · [Verify Downloads](#verifying-official-release-downloads)

**Switch desktop AI coding tools freely; keep one consistent, encrypted Kiteon on your phone.**

**Kiteon** is an open-source (**Apache-2.0**), local-first **end-to-end encrypted mobile cockpit** for local desktop AI coding agents — scaling from focused single-pane phones to foldable & tablet multi-pane supervision, like a kite tether in your pocket while your agents keep running on your desktop machine.

- **Kiteon Daemon (Desktop Hub)**: Runs locally on your computer and mounts one or multiple connectors simultaneously over one Ed25519 host identity and one QR code — official desktop host bridges (`--backend paseo`, `--backend opencode`, `--backend qwen`, `--backend orca`) and standard ACP CLIs/adapters (`agy acp`, `zcode-acp`, and 10 turnkey presets including `claude-agent-acp`, `codex-acp`, `qwen --acp`, `kimi acp`, `dsh --profile acp`).
- **Kiteon Mobile (Native Flutter)**: Routes all agent sessions, code diffs, and approvals through your Kiteon Daemon over mandatory **`kiteon-e2ee-v1`** (direct Wi-Fi LAN or your own self-hosted zero-knowledge blind relay; zero telemetry and no silent background calls, with user-controlled optional utilities per [SECURITY.md](SECURITY.md)), adapting its UI automatically to each backend's live `BackendCapabilitiesSnapshot`.

### Verification Scope

Kiteon `v1.0` is an active early-adopter release. Please review what has been live-tested versus contract-tested before relying on it in daily workflows:

| Surface | Status | Details |
| :--- | :--- | :--- |
| **Native ACP (`agy acp`, `zcode-acp`) & Paseo Bridge** | **Live-Verified** | Verified end-to-end against real local hosts, E2EE LAN, and cellular Blind Relay |
| **OpenCode (`opencode serve`), Qwen Code (`qwen serve`) & Orca Bridges** | **Official-Spec & Contract-Tested** | Built strictly from official open-source specs; verified via mock-server & E2EE contract suites (Orca supports one-click local CLI pairing with manual `orca://pair` fallback, Wave 1 Work Items / `Needs you` & read-only item attachments, and Wave 2 Activity Cards with `"N updates"` grouping, inline quick-reply chips, and unified Home `Needs you` strip) |
| **10 Built-in ACP CLI Presets** | **Protocol-Standard** | Auto-discovered and launched over standard stdio ACP (`Windows .cmd` zero-shell spawn + workspace-jailed `fs`) |
| **Desktop Distribution** | **Windows Standalone + Cross-Platform Portable** | Zero-prerequisite Windows x64 bundle (embedded OpenJS Node 22) live-tested; macOS/Linux portable bundles require Node 22+ |
| **Android Mobile Client** | **Signed GitHub Release APKs** | Sideloaded split APKs (`arm64-v8a`, `armeabi-v7a`, `x86_64`); not yet listed on Google Play / F-Droid |
| **iOS Mobile Client** | **Experimental Source Tree** | Source under `apps/mobile/ios/`; no prebuilt `.ipa` or App Store signing yet |
| **Security & Dependency Hygiene** | **Automated Gates (No External Audit Yet)** | Cross-language E2EE golden vectors, `185` audited dependencies (zero copyleft-propagating GPL/AGPL; 2 audited non-propagating exceptions in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)), and verbatim Apache-2.0 `LICENSE` check; independent third-party security audit not yet performed |

> See [docs/backend-capability-matrix.md](docs/backend-capability-matrix.md) for the full connector-by-connector capability breakdown (`Live Desktop Continuity` vs. `Headless Local Host`).

---

## Architecture Overview

```mermaid
flowchart LR
  Mobile["Kiteon Mobile (Flutter)<br/>Single-Pane &lt;600dp · Dual-Pane 600dp+"]

  subgraph Transport["Mandatory kiteon-e2ee-v1 (Ed25519 + X25519 + AES-256-GCM)"]
    LAN["Direct LAN WebSocket<br/>(150 ms Happy-Eyeballs head start)"]
    Relay["Self-Hosted Blind Relay<br/>(CF Workers DO / Docker — opaque ciphertext only)"]
  end

  Daemon["Kiteon Daemon (Local Multi-Connector Hub)<br/>AggregateSessionBackend · Monotonic seq Log · Permission Arbitration"]

  subgraph Backends["Pluggable Execution Connectors (Single or Simultaneous)"]
    ACP["Native ACP (--backend acp)<br/>agy · zcode-acp · Claude · Codex · OpenCode · Qwen · Kimi · Qoder · CodeBuddy · iFlow · Trae · DSH"]
    Paseo["Paseo Bridge (--backend paseo)<br/>Loopback ws://127.0.0.1:6767/ws"]
    OpenCode["OpenCode Bridge (--backend opencode)<br/>Official HTTP REST + SSE (http://127.0.0.1:4096)"]
    Qwen["Qwen Code Bridge (--backend qwen)<br/>Official qwen serve HTTP/SSE (http://127.0.0.1:4170)"]
    Orca["Orca Bridge (--backend orca)<br/>Paired E2EE v2 WS structured RPC"]
  end

  Mobile -- "Wi-Fi fast path" --> LAN --> Daemon
  Mobile -- "Cellular / external fallback" --> Relay --> Daemon
  Daemon --> ACP
  Daemon --> Paseo
  Daemon --> OpenCode
  Daemon --> Qwen
  Daemon --> Orca
```

---

## Screenshots

> All screenshots below are captured from Kiteon Mobile's built-in offline **Demo Mode** using synthetic sample fixtures — zero real workspaces or user data.

### Light Mode

| Task Home | Conversation, Diff & Markdown |
| :---: | :---: |
| <img src="docs/screenshots/home-light-en.png" alt="Task Home (Light)" width="320" /> | <img src="docs/screenshots/conversation-light-en.png" alt="Conversation (Light)" width="320" /> |
| **Permission Approval & Inline Diff** | **Usage Quick View** |
| <img src="docs/screenshots/approval-light-en.png" alt="Permission Approval (Light)" width="320" /> | <img src="docs/screenshots/usage-light-en.png" alt="Usage Quick View (Light)" width="320" /> |

### Dark Mode

| Task Home (Dark) | Conversation (Dark) |
| :---: | :---: |
| <img src="docs/screenshots/home-dark-en.png" alt="Task Home (Dark)" width="320" /> | <img src="docs/screenshots/conversation-dark-en.png" alt="Conversation (Dark)" width="320" /> |

### Wide-Screen Dual-Pane (`>= 600dp`)

<img src="docs/screenshots/dual-pane-light-en.png" alt="Wide-Screen Dual-Pane Layout" width="760" />

---

## Highlights

- **Standards-First & Auditable**: Connects exclusively through official CLI/ACP entrypoints (`agy acp`, `zcode-acp`, 10 standard ACP presets covering Claude, Codex, OpenCode, Qwen, Kimi, Qoder, CodeBuddy, iFlow, Trae, and DeepSeek Harness `dsh`, plus zero-core-coupling desktop bridges `@kiteon/bridge-paseo`, `@kiteon/bridge-opencode`, `@kiteon/bridge-qwen`, and `@kiteon/bridge-orca`; verification tier labeled transparently per connector). Never reverse-engineers private protocols, never bundles proprietary binaries, and emits zero telemetry.
- **Single-Daemon Multi-Backend Hub ([ADR 0008](docs/adr/0008-single-daemon-multi-backend-aggregation.md))**: Mount one or multiple connectors simultaneously (`--backends paseo,opencode,qwen,orca,acp` or toggle multiple cards in the `127.0.0.1` console) over one Ed25519 identity and one QR code, with strict connector fault isolation and automatic background recovery.
- **Honest Capability-Adaptive Mobile UX**: Consumes live `BackendCapabilitiesSnapshot` over E2EE — silently hiding unsupported daily controls (such as image picker, cross-engine handoff, or workspace tabs) while offering a transparent **Backend Capability Card** and one-time onboarding summary inside Connection Details.
- **Mandatory Application-Layer E2EE (`kiteon-e2ee-v1`)**: Pinned Ed25519 daemon identity + ephemeral X25519 ECDH + HKDF-SHA256 + AES-256-GCM with monotonic nonces. Pairing tokens are proven via transcript-bound HMAC and never transmitted in plaintext.
- **Zero-Server Remote Access (`@kiteon/relay`)**: Deploy your own stateless zero-knowledge blind WebSocket relay to **Cloudflare Workers Durable Objects** (Free/Paid) or **Docker**. Kiteon Mobile races LAN (`150 ms` head start) against your relay so Wi-Fi stays instant and cellular fails over automatically with zero plaintext on the wire.
- **Same-Thread Multi-Engine Handoff (`1 Thread : N ACP Sessions`)**: Switch engines mid-conversation (e.g., architecture in Engine A → implementation in Engine B → final review in Engine A) with compact context handoff and a unified document-flow timeline.
- **Daily-Driver Native Flutter Mobile UX**:
  - Light-first physical surfaces with WCAG AA Teal accent (`#0F766E` / `#14B8A6`) and system dark mode; full English & Simplified Chinese UI.
  - Turn-grouped document-flow timeline, collapsible reasoning & tool cards, inline/full-screen Diff viewer, syntax-highlighted Markdown, in-session search, draft persistence, offline send queue, image attachments, and usage quick view.
  - Optional capability-negotiated `Project → Workspace → Tab` hierarchy and collapsible Tab switcher (active on workspace-capable backends such as `--backend paseo`).
  - Adaptive wide-screen & foldable cockpit (`>= 600dp`): collapsible resizable dual-pane sidebar (with floating edge handles and overlay drawer), docked bottom-tabbed Right Companion Inspector (`Diff` / `Subagent` / `Plan`) with side-by-side Split Diff, vertical hinge alignment, and `1 / 2 / 3 / 4`-pane concurrent sessions with a global focus-aware bottom reply dock.
  - Local SWR instant-paint cache, `seq` delta replay, active Android network-change recovery, `FLAG_SECURE`/privacy veil app lock, and OS backup exclusion.

---

## Why Kiteon?

Desktop AI coding tools are evolving fast — you shouldn't have to give up your favorite desktop workflow, nor install five fragmented companion apps on your phone. Kiteon is built for the real away-from-desk moments:

- **One mobile cockpit for any desktop agent**: Keep your preferred desktop host or CLI agent; plug the matching connector into **Kiteon Daemon** and keep the exact same native Flutter UI, Diff viewer, permission approvals, and encrypted transport on your phone.
- **Stable desktop execution, zero mobile vendor login**: All model calls, local credentials, and workspace actions execute strictly from your desktop machine's stable network environment — your phone never logs into AI provider accounts or sends direct model traffic over fluctuating cellular/roaming networks (only explicitly user-configured or user-triggered utilities, such as optional HTTPS quota queries, make external requests; see [SECURITY.md](SECURITY.md)).
- **Zero-prerequisite LAN + free, non-VPN-conflicting remote access**: Works over local Wi-Fi with zero accounts or servers (`150 ms` LAN head-start; pass `--local-only` on untrusted/public Wi-Fi to bind strictly to `127.0.0.1`); for cellular access, deploy the lightweight stateless zero-knowledge blind relay (`packages/relay`) to your own free Cloudflare Workers account (or Docker) over standard `wss://` — zero developer servers and never occupying your phone's system VPN slot.
- **Step away while long tasks run**: Approve or reject tool permissions, inspect structured diffs, or cancel a runaway turn from your phone — with **live desk ↔ mobile continuity** on supported desktop bridges (see [Capability Matrix](docs/backend-capability-matrix.md)).
- **Built for flaky mobile networks**: Drafts persist locally per thread, messages typed while offline queue cleanly and flush in order on reconnect, and strictly monotonic `seq` delta sync recovers missed frames with zero duplication or jumpiness.
- **Phones, tablets & unfolded foldables**: Narrow screens (`< 600dp`) stay focused and single-pane; tablets and unfolded foldables (`>= 600dp`) unlock a collapsible dual-pane layout, docked side-by-side Diff/Subagent/Plan inspector, hinge-aligned splits, and up to `2×2` concurrent agent panes.

**To be clear about the boundary**: if you spend almost all your time at your desk and only glance at an agent occasionally, your desktop tool alone is plenty. Kiteon is built for one specific workflow — **stepping away from your desk while coding agents keep running and still needing fast human review, diff inspection, or permission approval** without juggling separate mobile apps for each desktop tool.

---

## Requirements & Compatibility

| Layer | Requirements / Status |
| :--- | :--- |
| **Host Daemon (`@kiteon/daemon`)** | **Node.js 22+** on Windows, macOS, or Linux |
| **Native ACP Engines (`--backend acp`)** | Any standard stdio ACP CLI (Live-Verified with `agy acp` & bundled `zcode-acp`; 10 built-in presets for `claude-agent-acp`, `codex-acp`, `opencode acp`, `qwen --acp`, `kimi acp`, `qodercli --acp`, `codebuddy --acp`, `iflow --experimental-acp`, `traecli acp serve`, `dsh --profile acp`; includes Windows `.cmd` safe spawn & workspace-jailed ACP `fs`) |
| **Paseo Desktop Bridge (`--backend paseo`)** | **Live-Verified** — Local Paseo daemon over loopback `ws://127.0.0.1:6767/ws` via official Apache-2.0 `@getpaseo/client` |
| **OpenCode Server Bridge (`--backend opencode`)** | **Official-Spec & Contract-Tested** — Local `opencode serve` over loopback `http://127.0.0.1:4096` (or TLS `https://`) via official MIT HTTP REST + SSE API (zero third-party runtime deps) |
| **Qwen Code Server Bridge (`--backend qwen`)** | **Official-Spec & Contract-Tested** — Local `qwen serve` over loopback `http://127.0.0.1:4170` (or TLS `https://`) via official Apache-2.0 HTTP REST + per-session SSE EventBus (`Last-Event-ID`, zero third-party runtime deps) |
| **Orca Desktop Bridge (`--backend orca`)** | **Official-Spec & Contract-Tested** — Local Orca structured `agentSession.*` RPC over paired E2EE v2 WebSocket (`ws://127.0.0.1:6768`, one-click local CLI pairing → QR or manual `orca://pair` fallback, zero PTY, zero private files, read-only workspace Git diffs) |
| **Multi-Backend Hub (`--backends ...`)** | Combine multiple connectors simultaneously on one `Kiteon Daemon` (e.g., `--backends paseo,opencode,qwen,orca,acp`) over a single QR pairing |
| **Self-Hosted Blind Relay (`@kiteon/relay`)** | Cloudflare Workers Durable Objects (Free or Paid tier) or Docker / Node 22+ behind TLS (`wss://`) |
| **Mobile Client — Android (`apps/mobile`)** | Flutter 3.x / Android (`arm64-v8a`, `armeabi-v7a`, `x86_64`); narrow `< 600dp` single-pane & `>= 600dp` dual-pane |
| **Mobile Client — iOS (`apps/mobile/ios`)** | Experimental source tree; prebuilt packages and App Store signing are not yet distributed |

---

## Modular "Building Blocks" Architecture

| Module | Role |
| :--- | :--- |
| [`packages/protocol`](packages/protocol) | Shared wire schema, path normalizer & `kiteon-e2ee-v1` cryptographic primitives across TypeScript and Dart (zero runtime dependencies). |
| [`packages/adapter-sdk`](packages/adapter-sdk/README.md) | Reusable stdio ACP server SDK (`StdioAcpServer`, `LineJsonRpcSubprocess`, symlink-safe workspace path helpers, `runAcpConformanceSuite`). |
| [`packages/adapters/zcode-acp`](packages/adapters/zcode-acp/README.md) | Standalone stdio ACP server wrapping local `zcode app-server` — works inside Kiteon **or any external ACP editor/client** (Zed, JetBrains, Paseo, Harnss). |
| [`packages/daemon`](packages/daemon) | Lightweight local multi-connector hub (`AggregateSessionBackend`, `SwitchableSessionBackend`, `KiteonSessionRouter`, `EventJournal`, E2EE LAN server, outbound blind relay uplink, `127.0.0.1` console & OS-native tray). |
| [`packages/bridges/paseo`](packages/bridges/paseo/README.md) | Optional, zero-core-coupling Paseo desktop bridge (`--backend paseo`, Live-Verified). |
| [`packages/bridges/opencode`](packages/bridges/opencode) | Optional, zero-core-coupling, zero-external-dependency OpenCode Server bridge (`--backend opencode`, Official-Spec & Contract-Tested). |
| [`packages/bridges/qwen`](packages/bridges/qwen) | Optional, zero-core-coupling, zero-external-dependency Qwen Code Server bridge (`--backend qwen`, Official-Spec & Contract-Tested). |
| [`packages/bridges/orca`](packages/bridges/orca/README.md) | Optional, zero-core-coupling Orca desktop bridge via paired E2EE v2 structured RPC (`--backend orca`, Official-Spec & Contract-Tested). |
| [`packages/relay`](packages/relay/README.md) | Stateless zero-knowledge E2EE blind relay for Cloudflare Workers Durable Objects and Docker. |
| [`apps/mobile/packages/kiteon_client`](apps/mobile/packages/kiteon_client) | UI-agnostic Dart client package implementing `kiteon-e2ee-v1`, pairing URIs, LAN/relay racing, and monotonic `seq` sync. |
| [`apps/mobile`](apps/mobile) | Native Flutter client (narrow single-pane & wide dual-pane, EN/ZH, on-device Apache-2.0 CameraX + ZXing QR pairing). |

---

## Quick Start

### Option A — Ready-to-Run Desktop Bundle (Recommended, No Git Clone Required)

- **Windows (Zero Prerequisites — No Node.js Required)**: Download `kiteon-daemon-1.0.2-win-x64.zip` from GitHub Releases (includes the official OpenJS-signed MIT Node.js 22 runtime), unzip, and double-click **`Start Kiteon.bat`**. Launches silently in the background with a system tray icon and opens the clean two-track setup page (**One-Click Setup via Your AI Agent** or **Guided Step-by-Step Setup**) — plus 1-click **Desktop Shortcut** and **Start at Windows Login** toggles upon pairing.
- **macOS / Linux / Lightweight Portable (Node.js 22+)**: Download `kiteon-daemon-1.0.2-portable.tar.gz` (or `kiteon-daemon-1.0.2-portable.zip`), extract, and launch:
  - **Windows**: Double-click `Start Kiteon Daemon.bat` (pass `--foreground` for attached terminal logs)
  - **macOS**: Double-click `start-kiteon-daemon.command`
  - **Linux / CLI**: Run `./start-kiteon-daemon.sh` (or `node bin/kiteon-daemon.mjs`)

Launching starts the E2EE LAN hub (`:8765`, pass `--local-only` on untrusted Wi-Fi to disable LAN and use Blind Relay only), opens the hardened loopback-only **`127.0.0.1` management console** (`:8766`, protected by a single-use launch token) for linear onboarding, vector QR pairing (Kiteon Mobile also supports importing QR screenshots from Photos and one-tap clipboard detection), local host/engine auto-discovery, hot backend switching, the 3-step Blind Relay wizard, and live capability inspection, and shows a zero-binary OS-native system tray indicator on Windows/macOS (automatic headless fallback on Linux/SSH/CI; pass `--no-tray` or `--no-console` to disable).

### Option B — Build & Run From Source

```bash
# 1. Configure versioned privacy-guard git hooks
git config core.hooksPath tools/hooks

# 2. Install dependencies, build, typecheck, and test all Node workspaces (Node 22+)
npm install
npm run build
npm run typecheck
npm run test

# 3. Start Kiteon Daemon (opens 127.0.0.1 management console + tray; add --no-open / --no-tray for headless)
node packages/daemon/dist/src/cli.js --host 0.0.0.0 --port 8765

# 4. Build cross-platform portable + zero-prereq Windows standalone bundles (.zip + .tar.gz + SHA-256)
python tools/build_daemon_bundle.py --win-standalone

# 5. Run Dart client & Flutter mobile tests
(cd apps/mobile/packages/kiteon_client && dart test)
(cd apps/mobile && flutter pub get && flutter analyze && flutter test)

# 6. Run the unified pre-release quality gate (privacy, licenses, Node, bundle smoke, Dart, Flutter)
bash tools/quality_gate.sh
```

---

## Building & Signing Android APKs

```bash
cd apps/mobile
flutter pub get
flutter build apk --split-per-abi
```

By design, release builds **never silently fall back to the insecure debug keystore**. Without `apps/mobile/android/key.properties`, `flutter build apk --release` produces an unsigned release APK (verified continuously in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)).

To sign your own release builds, create gitignored `apps/mobile/android/key.properties`:

| Key | Description |
| :--- | :--- |
| `storeFile` | Path to your keystore file (relative paths resolve inside `apps/mobile/android/app/`) |
| `storePassword` | Keystore password |
| `keyAlias` | Signing key alias |
| `keyPassword` | Signing key password |

> **Switching between builds**: Android requires an identical signing certificate for in-place updates (`INSTALL_FAILED_UPDATE_INCOMPATIBLE`). Switching between self-signed and prebuilt APKs requires uninstalling first, which clears local app data (cloud backups are disabled by design). Never commit keystores or `key.properties` — both `.gitignore` and `tools/privacy-guard.py` block them.

### Verifying Official Release Downloads

You do not need to blindly trust prebuilt downloads — you can verify every release artifact yourself:

1. **Signing certificate**: All official prebuilt Android APKs are signed locally with the same persistent release certificate (never stored on CI runners):

   ```text
   Certificate SHA-256: 97bf5efe8f162aec92fb4d75a2bdb4ab01038d107faf85315a48072f375cbab0
   ```

2. **Checksums (`SHA256SUMS`)**: Verify downloaded desktop bundles and APKs against the release's `SHA256SUMS` file and certificate fingerprint:

   ```bash
   # macOS / Linux (verify downloaded assets listed in SHA256SUMS)
   sha256sum -c --ignore-missing SHA256SUMS
   apksigner verify --print-certs kiteon-1.0.2-arm64-v8a.apk
   ```

   ```powershell
   # Windows PowerShell (verify downloaded files against SHA256SUMS)
   $verified = 0
   Get-Content SHA256SUMS | ForEach-Object {
     $line = $_.Trim()
     if (-not $line) { return }
     $h, $f = $line -split '\s+', 2
     if (-not $f) { return }
     if (Test-Path -LiteralPath $f -PathType Leaf) {
       $actual = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLower()
       if ($actual -eq $h.ToLower()) { "OK    $f"; $verified++ } else { throw "MISMATCH $f" }
     } else {
       "SKIP  $f (not in current directory)"
     }
   }
   if ($verified -eq 0) { throw "No release files from SHA256SUMS were found in the current directory." }
   ```

3. **Source & CI provenance**: GitHub Releases starting from `v1.0.1+` are built from their tagged commit in this repository (short SHA embedded in the app's **About** screen via `KITEON_BUILD_SHA`, while APK `versionName` matches the release SemVer) and independently verified by [`.github/workflows/release-verify.yml`](.github/workflows/release-verify.yml) in a zero-secret runner (canonical naming, `SHA256SUMS` 1-to-1 bijection, daemon bundle hygiene, zero telemetry/HMS APK scan, and `apksigner` certificate pin; `v1.0.0` had a post-tag build-tools verification format fix superseded by `v1.0.1`). Maintainers build signed split APKs locally with `python tools/build_release_apks.py`.

---

## Background, Battery & Privacy

- **Battery-respectful background grace window**: Kiteon Mobile disconnects cleanly **~180 seconds** after entering the background to avoid continuous radio drain, then automatically reconnects and replays missed `seq` events upon returning to the foreground. Local notifications alert you to pending permission requests and turn completions during the grace window.
- **Zero telemetry**: Zero analytics SDKs, zero crash beacons, and zero hardcoded developer endpoints. On-device QR scanning uses pure Apache-2.0 CameraX + ZXing Core.
- **Secure keys & cloud backup exclusion**: Paired Ed25519 keys, app-lock secrets, and optional user-configured quota keys live in OS secure storage (`Android Keystore` / `iOS Keychain`), with `android:allowBackup="false"` and `data_extraction_rules.xml` preventing OS cloud extraction.
- **Local SWR cache**: Cached thread summaries and conversation snapshots are stored as plain JSON inside app-private storage (inaccessible to other apps on non-rooted devices and excluded from cloud backups) so cold starts paint immediately.
- **Lock-screen notifications**: By default, mobile OSes may preview notification titles/snippets on the lock screen. Configure "hide sensitive notification content" in system settings if you prefer private lock-screen alerts.

---

## Known Limitations

- **Intentional Mobile-Cockpit Focus (`apps/desktop` unscheduled)**: Kiteon does not aim to replace your desktop IDE or agent host; a standalone native desktop workbench remains an unscheduled long-term option per [ADR 0007](docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md). Desktop host management runs cleanly through the portable `Kiteon Daemon` bundle, hardened `127.0.0.1` browser console, and zero-binary OS-native tray (Windows/macOS, with automatic headless fallback on Linux/SSH/CI).
- **iOS builds** are experimental source-only; no prebuilt `.ipa` artifacts or App Store releases are provided yet.
- **Background grace window (180 s)**: Real-time background alerts stop after the grace window disconnect until you reopen the app (trade-off for battery life without a persistent foreground service).
- **Per-backend capability boundaries**: Capabilities vary by upstream official protocol (e.g., `--backend paseo` provides live desktop continuity and workspace/worktree hierarchy while limiting switching to same-provider models; `--backend acp` provides same-thread cross-engine handoff in headless local mode). See the [Standard Backend Capability Matrix](docs/backend-capability-matrix.md) for the exact breakdown.
- **Release signing**: Self-built APKs signed with your own keystore cannot in-place upgrade prebuilt APKs signed with another key without uninstalling first.

---

## Documentation

### Guides & Governance
- [Design Decisions Digest (`docs/decisions.md`)](docs/decisions.md) — Concise `Problem / Decision / Cost` summary of intentional trade-offs
- [Backend Capability Matrix](docs/backend-capability-matrix.md) — Connector-by-connector protocol support and verification status
- [Changelog](CHANGELOG.md)
- [Security Policy](SECURITY.md)
- [Contributing Guide](CONTRIBUTING.md) ([简体中文](CONTRIBUTING.zh-CN.md))
- [Third-Party Open-Source Notices](THIRD-PARTY-NOTICES.md)
- [Self-Hosted Blind Relay Deployment Guide](packages/relay/README.md) ([中文](packages/relay/README.zh-CN.md))
- [Building Standalone ACP Adapters (`@kiteon/adapter-sdk`)](docs/adapter-authoring-guide.md)
- [Building Desktop Host Bridges (`KiteonSessionBackend`)](docs/bridge-authoring-guide.md)
- [Standalone `zcode-acp` Adapter Guide](packages/adapters/zcode-acp/README.md)
- [Optional Paseo Bridge Guide (`--backend paseo`)](packages/bridges/paseo/README.md)

### Architecture Records
- [Testing Principles](docs/testing-principles.md)
- [ADR 0001 — Architecture & Modular Boundaries](docs/adr/0001-architecture-and-modular-boundaries.md)
- [ADR 0002 — Host Stack, Wire Protocol v1 & E2EE Design](docs/adr/0002-protocol-and-e2ee-design.md)
- [ADR 0003 — Zero-Knowledge Blind Relay & Transport Racing](docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)
- [ADR 0004 — Turn-Grouped Document-Flow Conversation UI](docs/adr/0004-conversation-turn-flow-and-progressive-disclosure.md)
- [ADR 0005 — Pluggable Daemon Backend & Standalone Paseo Bridge](docs/adr/0005-pluggable-daemon-backend-and-paseo-bridge.md)
- [ADR 0006 — Optional Project/Workspace Hierarchy & Collapsible Tab Switcher](docs/adr/0006-optional-workspace-hierarchy-and-tab-switcher.md)
- [ADR 0007 — Universal Mobile Cockpit, Desktop Daemon Hub & Capability Contract](docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md)
- [ADR 0008 — Single-Daemon Multi-Backend Aggregation](docs/adr/0008-single-daemon-multi-backend-aggregation.md)
- [ADR 0009 — Large-Screen & Foldable Cockpit and Multi-Pane Mode](docs/adr/0009-large-screen-foldable-cockpit-and-multi-pane.md)
- [ADR 0010 — Official Entry Points & Data-Source Neutrality](docs/adr/0010-official-entry-points-and-data-source-neutrality.md)

---

## Maintenance

Maintained as a **single-maintainer, best-effort** open-source project. Before reporting a bug or requesting a behavior change, please check [docs/decisions.md](docs/decisions.md) and [Known Limitations](#known-limitations) — several constraints are intentional trade-offs. Bug reports, connector feedback, and feature discussions are always welcome via GitHub Issues (in English or Chinese).

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE). See [NOTICE](NOTICE) and [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for third-party boundary declarations and open-source attributions.
