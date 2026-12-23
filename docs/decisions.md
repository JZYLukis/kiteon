# Design Decisions

A concise, public-facing digest of the architectural trade-offs that shape **Kiteon**. It records the recurring constraints behind user-visible behavior so users and contributors can tell an intentional trade-off from a bug before opening an issue.

Detailed architecture records live in [`docs/adr/`](adr/) (`0001`–`0010`), and per-connector protocol support is tracked in [`docs/backend-capability-matrix.md`](backend-capability-matrix.md). Decisions here can evolve as upstream ecosystems mature; when a decision changes, this page and the corresponding ADR are updated together.

---

## 1. Universal mobile cockpit, not another desktop IDE

**Problem**: Desktop AI coding hosts evolve rapidly across multiple ecosystems. Rebuilding yet another full desktop IDE would duplicate mature tools and split maintenance across two heavy UIs.
**Decision**: Focus Kiteon on being a universal, encrypted mobile cockpit (**Kiteon Mobile** — scaling from focused `< 600dp` phones to `>= 600dp` foldable & tablet multi-pane supervision per [ADR 0009](adr/0009-large-screen-foldable-cockpit-and-multi-pane.md)) paired with a lightweight local desktop connection hub (**Kiteon Daemon** with a hardened `127.0.0.1` setup console and zero-binary OS tray). A standalone native desktop workbench (`apps/desktop`) remains unscheduled ([ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md)).
**Cost**: Desktop setup uses a local loopback web console rather than a heavyweight native desktop app; power desktop editing remains in whichever desktop IDE or CLI tool you already prefer.

## 2. Official entrypoints only — zero reverse-engineering

**Problem**: Many closed-source desktop editors expose private internal protocols that break silently and carry legal or account-risk concerns.
**Decision**: Connect through official entrypoints: standard stdio ACP CLIs and adapters, or official open-source host protocols (Paseo, OpenCode Server, Qwen Code Server, Orca). Never reverse-engineer private vendor protocols, inject into desktop processes, or spoof client identities. One shipped adapter wraps an official vendor command that has no third-party documentation (`zcode app-server`); [ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md) records the conditions for using it, and the [entry-point registry](backend-capability-matrix.md#7-connector-entry-point-registry) lists every interface Kiteon calls with its evidence.
**Cost**: Closed-source desktop hosts without an official open protocol cannot share live GUI sessions with Kiteon; they are supported only if they expose a standard ACP CLI (`Headless Local Host`). An official command without documentation can change between vendor releases without notice.

## 3. Single desktop hub mounting multiple connectors over one QR code

**Problem**: Developers frequently combine a desktop agent workspace with one or more standalone ACP CLIs. Managing separate daemons, ports, and QR pairings per tool creates friction.
**Decision**: Run one `Kiteon Daemon` with one persistent Ed25519 identity and aggregate multiple enabled backends behind `AggregateSessionBackend` with deterministic connector-scoped IDs and per-connector fault isolation ([ADR 0008](adr/0008-single-daemon-multi-backend-aggregation.md)).
**Cost**: One connector failing degrades only its own threads instead of taking down the hub, while adding an aggregation and ID-namespacing layer inside the daemon.

## 4. Mandatory application-layer E2EE on every transport

**Problem**: Local Wi-Fi networks can be shared or untrusted, and remote relays must never be trusted with source code, prompts, or tool approvals.
**Decision**: Enforce `kiteon-e2ee-v1` (pinned Ed25519 daemon identity, ephemeral X25519 ECDH, HKDF-SHA256, AES-256-GCM with strictly monotonic nonces, and transcript-bound HMAC pairing proofs) across both LAN and Relay links ([ADR 0002](adr/0002-protocol-and-e2ee-design.md)).
**Cost**: Switching to an unverified daemon identity or reinstalling an app with a different signing certificate requires explicit re-pairing; there is no unencrypted "quick LAN" shortcut.

## 5. Direct LAN head-start + self-hosted zero-knowledge blind relay

**Problem**: Requiring a developer-operated cloud server introduces privacy risk, ongoing cost, and a central single point of failure; requiring a full-device VPN conflicts with other mobile VPN apps.
**Decision**: Zero developer-operated servers. Kiteon Mobile races direct LAN (`150 ms` head start) against an optional stateless zero-knowledge blind relay (`packages/relay`) that you deploy on your own Cloudflare Workers account or Docker host over standard `wss://` ([ADR 0003](adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)). On untrusted/public Wi-Fi, `--local-only` binds the daemon strictly to `127.0.0.1` and routes exclusively through your blind relay.
**Cost**: Remote cellular access requires a one-time self-hosted relay setup (~3 minutes on Cloudflare Workers Free tier) instead of zero-config cloud login.

## 6. Capability-adaptive mobile UI instead of lowest-common-denominator UI

**Problem**: Upstream backends differ sharply in capabilities (image attachments, cross-engine handoff, workspace/worktree hierarchy, delete vs. archive semantics). Exposing broken buttons frustrates users; stripping features down to the weakest backend wastes capable hosts.
**Decision**: Negotiate a live `BackendCapabilitiesSnapshot` over E2EE. Daily surfaces stay clean by silently hiding unsupported controls, while Connection Details exposes a transparent **Backend Capability Card** explaining exactly what is supported and why ([ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md)).
**Cost**: Every new mobile capability requires explicit capability gating and fallback tests across both full-featured and minimal backends.

## 7. Honest two-tier verification labels

**Problem**: Listing an untested protocol integration alongside a daily-driven backend misleads users about field readiness.
**Decision**: Label every connector explicitly as either **Live-Verified** (tested end-to-end against real desktop hosts over LAN and cellular relay) or **Official-Spec & Contract-Tested** (implemented from official open-source specs and verified against mock-server/E2EE contract suites) in both the README and [`docs/backend-capability-matrix.md`](backend-capability-matrix.md).
**Cost**: Public docs look less "marketing-polished", but users know the exact maturity of each connector before relying on it.

## 8. ~180-second background grace window instead of permanent background wakeups

**Problem**: Keeping a permanent WebSocket alive via an always-on foreground service drains mobile battery and fights OEM background restrictions.
**Decision**: Stay connected for a ~180 s grace window after backgrounding so short task switches still deliver approval/completion alerts, then disconnect cleanly and catch up losslessly via monotonic `seq` delta replay on resume.
**Cost**: After the grace window expires, real-time push notifications pause until you reopen the app.

## 9. Local SWR instant-paint cache + monotonic `seq` delta replay

**Problem**: Mobile connections fluctuate frequently; waiting for a full history download on every reconnect feels sluggish and loses scroll position.
**Decision**: Cache thread summaries and recent timelines in app-private storage (excluded from OS cloud backups) for instant first paint, then reconcile strictly via monotonic `seq` numbers on reconnect.
**Cost**: Cached snapshots live as plain JSON inside app-private storage (inaccessible to other apps on non-rooted devices); brief stale state is possible until the first live sync frame arrives.

## 10. Per-thread drafts and offline queue without blind auto-resend

**Problem**: Losing a long technical prompt on a flaky cellular connection is painful, yet silently resending an already-in-flight prompt risks duplicating destructive agent actions.
**Decision**: Persist drafts per host and thread automatically, and queue messages composed while explicitly disconnected for ordered drain on reconnect.
**Cost**: Additional per-thread local state and explicit queue management controls in the composer.

## 11. Turn-grouped document-flow timeline with progressive disclosure

**Problem**: Raw agent event streams (dozens of tool calls, file reads, reasoning chunks, and subagent updates) turn small mobile screens into unreadable walls of noise.
**Decision**: Group streaming output into collapsible turns, fold routine exploration tools by default, and keep final answers, code diffs, and human approval prompts prominent ([ADR 0004](adr/0004-conversation-turn-flow-and-progressive-disclosure.md)).
**Cost**: Inspecting every intermediate tool call takes one tap to expand; search automatically reveals collapsed matches so nothing is hidden from lookup.

## 12. Optional `Project → Workspace → Tab` hierarchy

**Problem**: Workspace-capable desktop hosts (such as Paseo) organize sessions by repository and Git worktree, while standalone stdio ACP CLIs operate on flat working directories.
**Decision**: Enable the `Project → Workspace → Tab` switcher only when the active backend advertises workspace hierarchy support, keeping single-directory ACP hosts uncluttered ([ADR 0006](adr/0006-optional-workspace-hierarchy-and-tab-switcher.md)).
**Cost**: Two home-grouping modes (`Recent` and `Workspaces`) must stay consistent across narrow and wide layouts.

## 13. Adaptive wide-screen & foldable cockpit (`600dp` / `1080dp`)

**Problem**: Unfolded foldables and tablets have enough room for real parallel work, yet stretching a single phone column wastes space and forces constant screen switching between chat, diffs, and concurrent sessions.
**Decision**: Keep `< 600dp` focused and single-pane. At `>= 600dp`, unlock a collapsible resizable dual-pane sidebar (with floating edge handles and overlay drawer on compact wide widths), a bottom-tabbed docked Right Companion Inspector (`Diff` / `Subagent` / `Plan`) with side-by-side Split Diff, physical vertical hinge alignment, and `1 / 2 / 3 / 4`-pane concurrent sessions backed by a single focus-aware bottom reply dock ([ADR 0009](adr/0009-large-screen-foldable-cockpit-and-multi-pane.md)).
**Cost**: More layout transitions and responsive edge cases to test across narrow, compact wide (`600dp`), unfolded foldable (`760dp`), and desktop-width (`1080dp+`) viewports.

## 14. Light-first monochrome visual baseline

**Problem**: Over-decorated developer apps quickly lose hierarchy when dense code blocks, diffs, badges, and approval banners appear together.
**Decision**: Design and regression-test light mode first with restrained neutral surfaces and a single WCAG AA Teal brand accent (`#0F766E` light / `#14B8A6` dark); dark mode follows system settings using shared semantic tokens.
**Cost**: Every new surface must maintain contrast parity across both themes and up to `2.0x` text scale.

## 15. Zero telemetry, permissive licenses only, and local release signing

**Problem**: A remote control client for coding agents handles sensitive workflows and local keys; opaque telemetry, copyleft license mixing, or CI-hosted signing keys undermine trust.
**Decision**: Ship zero analytics or crash-reporting SDKs; enforce permissive Apache-2.0-compatible dependencies via `tools/license-audit.py`; build and sign official release APKs locally (never storing release signing secrets on CI runners) while publishing the certificate SHA-256 fingerprint, unified `SHA256SUMS`, and a zero-secret GitHub Actions release verifier (`.github/workflows/release-verify.yml`).
**Cost**: No automated crash telemetry from user devices, and switching between official prebuilt APKs and self-signed builds requires uninstalling first (clearing local app data, as OS cloud backup is disabled).

## 16. Data-source neutrality

**Problem**: Kiteon forwards whatever a user's desktop tools produce, and a host plug-in or custom command the user installs may obtain its data in ways Kiteon would not. A blanket "Kiteon is neutral" reads as either an endorsement of that data or an excuse.
**Decision**: Kiteon transports and displays data on behalf of the user's own sessions and does not vouch for where that data came from ([ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md) §2.2). Rule 1 binds all code Kiteon publishes, including bridges, adapters, presets, and mobile quota queries. For hosts, plug-ins, and custom commands the user installs, how their data is obtained is the user's responsibility: Kiteon does not bundle those components and does not vouch for what they do with the user's data.
**Cost**: "Neutrality" is a statement about Kiteon's own code, checkable against the repository. It is not a screening of third-party components: users who rely on them carry risks Kiteon does not check for.
