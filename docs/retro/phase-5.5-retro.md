# Phase 5.5 Retrospective — Positioning Lock & Desktop Daemon Hub (`v1.0.0` Finalization)

- **Phase Window**: `2026-12-02`
- **Status**: Complete (Batch A + Batch B verified; awaiting explicit human sign-off for `v1.0.0` tag & public repository flip per Rule 7)
- **Authoritative Blueprint**: [docs/PROJECT_PLAN.md](../PROJECT_PLAN.md) (`v2.1-blueprint`), [ADR 0007](../adr/0007-universal-mobile-cockpit-and-capability-contract.md), [docs/backend-capability-matrix.md](../backend-capability-matrix.md)

---

## 1. Delivery Summary

### Batch A — Positioning Alignment, Standard Capability Matrix & Living-Plan Governance
- Authored [ADR 0007](../adr/0007-universal-mobile-cockpit-and-capability-contract.md) locking Kiteon's universal mobile cockpit positioning ("Switch desktop tools freely; keep one consistent Kiteon on your phone"), the two-tier division (`Kiteon Mobile` vs `Kiteon Daemon` Hub), desktop modification ladder, mobile restraint red lines, console security invariants, and formal living-plan change-control governance.
- Authored [docs/backend-capability-matrix.md](../backend-capability-matrix.md) establishing the 3-part Backend Capability Template (`Live Desktop Continuity` vs `Headless Local Host`, 5-grade `L0`/`L1`/`L2` matrix, Built-in Invariants & Mobile Red Lines) and live verified scorecard for `--backend acp` and `--backend paseo`.
- Upgraded [docs/PROJECT_PLAN.md](../PROJECT_PLAN.md) into the change-controlled living blueprint and aligned `AGENTS.md`, `README.md`, and `README.zh-CN.md`.

### Batch B — Runtime `BackendCapabilitiesSnapshot`, Hardened `127.0.0.1` Console, OS Tray & Portable Bundle
1. **Single-Source-of-Truth `BackendCapabilitiesSnapshot` (`@kiteon/protocol`, `@kiteon/daemon`, `@kiteon/bridge-paseo`, Dart `kiteon_client`)**:
   - Added additive `BackendCapabilitiesSnapshot` types, 15-item contract validators (`parseBackendCapabilitiesSnapshot`), and encrypted `get_capabilities` client RPC across TypeScript and Dart with full cross-language E2EE integration test coverage (`cross_language_e2e_test.dart`).
   - Implemented `getCapabilities()` on `DaemonCore` (`headless_local`, `delete`) and `PaseoBridgeBackend` (`live_desktop`, `archive`) strictly matching the verified capability matrix.
2. **Hot-Swappable Desktop Daemon Hub, `0o600` Config & Auto-Discovery (`packages/daemon/src/runtime/`)**:
   - Added `SwitchableSessionBackend` & `DaemonHub` pinning a single persistent `DaemonIdentityHost` so switching between Native ACP and Paseo Desktop Bridge preserves Ed25519 host identity and paired devices (active clients receive WebSocket `1012` and reconnect automatically with **zero re-pairing**; failed backend switches roll back cleanly without mutating `config.json`).
   - Added `0o600` atomic `config.json` persistence preserving `KITEON_RELAY_TOKEN` and `PASEO_PASSWORD` environment-variable injection, masked-only secret UI status, never-echoed API responses, and multi-tier auto-redacting `DaemonLogHub`.
   - Added compliant local host/engine auto-discovery (`discovery.ts`) checking `PATH` binaries and loopback Paseo reachability, plus user-configurable custom standard ACP commands & optional community presets (`claude-agent-acp`, `codex-acp`, `opencode acp`) explicitly distinguished from Gate-0 verified engines (`agy`, `zcode`).
   - Enhanced `KiteonSessionRouter` to track live connected clients (`LAN` vs `Relay`) and immediately disconnect active sockets on one-tap device revocation.
3. **Hardened Router-Style `127.0.0.1` Bilingual Browser Console (`packages/daemon/src/console/`)**:
   - Built a zero-new-dependency `node:http` management console in Kiteon's light-first Teal visual system (EN/ZH bilingual) bound strictly to `127.0.0.1`.
   - Enforced every ADR 0007 §2.5 security invariant: strict `Host` validation (anti-DNS-rebinding), exact port-matched `Origin` + `Sec-Fetch-Site` + `application/json` mutation guards (anti-cross-port CSRF), CSPRNG single-use launch token exchanged once for `HttpOnly; SameSite=Strict` cookie and stripped via `303` redirect, strict CSP (`default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'`), `nosniff`, `no-referrer`, `no-store`, zero inline scripts/styles, DOM-safe rendering (`textContent`), opaque-ID vector SVG QR endpoint (`/api/pairing/qr/<id>.svg`), and 3-step Blind Relay self-setup wizard with SSRF-safe live health probe.
4. **Per-`--data-dir` Single-Instance Lock & Zero-Binary OS-Native System Tray**:
   - Added atomic `daemon.lock.json` (`0o600`) per `--data-dir` with authenticated loopback IPC (`/internal/focus` via `X-Kiteon-Ipc`) so relaunching opens the running console instead of colliding on ports.
   - Implemented auditable zero-binary OS-native tray adapters: Windows PowerShell + `.NET NotifyIcon` (in-memory Teal geometric icon), macOS JXA `osascript` + AppKit `NSStatusBar`, and automatic headless fallback on Linux/SSH/CI (`--no-tray`).
5. **Cross-Platform Portable Desktop Daemon Bundle & Release Verification**:
   - Added deterministic builder & smoke verifier (`tools/build_daemon_bundle.py` + `tools/test_build_daemon_bundle.py`) packaging self-contained `.zip` and `.tar.gz` bundles (Node 22+, zero symlinks, production-only `node_modules/`, self-contained `relay/` for Cloudflare Workers & Docker, and Windows/macOS/Linux launchers).
   - Extended `tools/quality_gate.sh`, `.github/workflows/ci.yml`, and `.github/workflows/release-verify.yml` to verify both split Android APKs and portable daemon bundles (including strict rejection of unexpected unverified release assets).

---

## 2. Independent `flash` Adversarial Review & Verified Fixes (Rule 6)

An independent `flash` subagent audited all Phase 5.5 Batch B modules and surfaced **2 P1** and **6 P2** concrete defects. Every defect was independently verified, fixed, and covered by behavioral regression tests:

| Severity | Finding | Fix & Regression Coverage |
| :---: | :--- | :--- |
| **P1** | **Windows tray UTF-8 stdin mojibake & Win32 `HICON` GDI handle leak** (`system-tray.ts`) | Forced UTF-8 `InputEncoding`/`OutputEncoding` before reading `[Console]::In`, added `DestroyIcon` P/Invoke and full `$icon`/`$menu` disposal in `finally`. Verified in `console-hub.test.ts`. |
| **P1** | **Single-instance lock TOCTOU unlink race & recycled-PID permanent deadlock** (`instance-lock.ts`) | Added stat/content-verified safe unlink, short backoff on freshly created 0-byte/transient lockfiles, and double-checked `ECONNREFUSED` stale-lock reclamation when a published `consolePort` is dead. Verified in `console-hub.test.ts`. |
| **P2** | **`syncRedactedSecrets()` cleared pinned `ipcSecret` & ephemeral console/pairing secrets** (`log-hub.ts`) | Split `DaemonLogHub` into separate `pinnedSecrets`, `configSecrets`, and bounded `ephemeralSecrets` rings and pinned `ipcSecret` permanently. Verified in `console-hub.test.ts`. |
| **P2** | **Async shutdown race during `backendFactory` swap & `reconcileRelayUplink`** (`daemon-hub.ts`) | Re-checked `shuttingDown` / `switchable` after `await` boundaries, cleanly shutting down any late-resolved backend instead of throwing or leaking resources. Verified in `console-hub.test.ts`. |
| **P2** | **macOS tray lacked live status updates** (`system-tray.ts`) | Added `NSFileHandleReadCompletionNotification` stdin reader in JXA `NSStatusBar` script and enabled `STATUS:` / `QUIT` pipe writes on `darwin`. Verified in `console-hub.test.ts`. |
| **P2** | **`probeRelayHealth()` did not abort unbounded >8 KiB / slow-trickle streams** (`daemon-hub.ts`) | Enforced immediate `req.destroy()` on `totalBytes > 8 KiB` plus a hard 5 s total request deadline timer. Verified in `console-hub.test.ts`. |
| **P2** | **Portable bundle `relay/docker-compose.yml` assumed monorepo root, USTAR path limit, & `release-verify.yml` asset whitelist** (`build_daemon_bundle.py`, `release-verify.yml`) | Generated self-contained `relay/Dockerfile` + `docker-compose.yml` (`context: .`) with bundled `ws`/`@kiteon/protocol`, excluded nested `node_modules` in external deps, switched tar to deterministic `PAX_FORMAT`, and rejected any unrecognized release assets in `release-verify.yml`. Verified in `test_build_daemon_bundle.py`. |
| **P2** | **Minor contract, discovery, IPC & startup-recovery gaps** (`switchable-backend.ts`, `daemon-core.ts`, `discovery.ts`, `console-server.ts`, `cli.ts`) | Aligned `SwitchableSessionBackend.getCapabilities()` fallback with `session-router.ts`; fixed custom-only `protocolSummary`; checked overridden preset paths in discovery; returned `400`/`413` on malformed `/internal/tray-action` JSON; added automatic Native ACP console-preserving fallback when saved `config.json` specifies `paseo` while Paseo desktop is offline (preserving strict fail-fast for explicit `--backend paseo`). Verified in `console-hub.test.ts`. |

---

## 3. Handoff to `v1.0.0` Public Publication & Phase 6 (`v1.1`)

- **Next Human Gate (Rule 7)**: Review [docs/release-checklist-v1.0.md](../release-checklist-v1.0.md) Section 4, enable Private Vulnerability Reporting, flip repository visibility to Public, create/push annotated tag `v1.0.0`, and publish the GitHub Release attaching the 3 signed split APKs, both portable Desktop Daemon bundles (`.zip` & `.tar.gz`), and unified `SHA256SUMS`.
- **Next Engineering Phase**: Phase 6 (`v1.1`) per [docs/PROJECT_PLAN.md](../PROJECT_PLAN.md) — mobile consumption of `BackendCapabilitiesSnapshot`, deep daily-driver mobile UX polish, Gate 0 audits for `opencode serve` & Codex `app-server` live-continuity bridges, single-daemon multi-backend aggregation, and opt-in zero-plaintext BYO wake-up notifications.
