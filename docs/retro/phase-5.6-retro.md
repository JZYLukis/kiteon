# Phase 5.6 Retrospective — Pre-Public Depth Expansion (`v2.2-blueprint`)

- **Phase Window**: `2026-12-02`
- **Status**: Complete (Batches 5.6-A, 5.6-B, 5.6-C, 5.6-D delivered & verified; paused awaiting explicit human sign-off for `v1.0.0` tag, public flip, and GitHub Release per Rule 7)
- **Authoritative Blueprint**: [docs/PROJECT_PLAN.md](../PROJECT_PLAN.md) (`v2.2-blueprint`), [ADR 0007](../adr/0007-universal-mobile-cockpit-and-capability-contract.md), [ADR 0008](../adr/0008-single-daemon-multi-backend-aggregation.md), [docs/backend-capability-matrix.md](../backend-capability-matrix.md)

---

## 1. Delivery Summary

### Batch 5.6-A — Mobile Consumption of `BackendCapabilitiesSnapshot`
- Wired `SessionController` and `DemoClient` to fetch `getCapabilities()` over `kiteon-e2ee-v1` on initial connect, reconnect, manual refresh, and hot backend swaps (using a non-blocking 150 ms settle window + 8 s timeout and graceful permissive fallback for legacy daemons).
- Enforced the **99% silent daily UI** principle without bloating mobile chrome: composer image attachment picker & offline image queue guards respect `supportsImageAttachments`, cross-engine handoff hides when unsupported, workspace/tab controls respect `workspaceHierarchy`, slash/context UI respects `commandsAndContext`, and delete dialogs adapt cleanly between hard delete and reversible desktop archive (`deleteSemantics`).
- Delivered the **1% transparent inspection surfaces** in `apps/mobile/lib/ui/backend_capability_card.dart`: a one-time dismissible onboarding/switch banner persisted per host in `UiPrefsController` and a live **Backend Capability Card** sheet accessible from Connection Details (`✅`/`🟡`/`⚠️`/`❌`, continuity verdict badge, EN/ZH bilingual, WCAG AA, zero overflow at `360x640 @ 2.0x`).

### Batch 5.6-B — Single-Daemon Multi-Backend Aggregation
- Authored [ADR 0008](../adr/0008-single-daemon-multi-backend-aggregation.md) and extended `@kiteon/protocol` TS + Dart with optional `connectorId` / `connectorName` metadata, `"aggregate"` usage reporting, and additive `connectors[]` on `BackendCapabilitiesSnapshot`.
- Built `AggregateSessionBackend` in `packages/daemon/src/core/aggregate-backend.ts`: deterministic `kconn::<cid>::<id>` thread/workspace/project namespacing, `<cid>::<engId>` engine prefixes, `agg:<cid>:<epoch>` syncEpoch scoping, single shared broadcast proxy per online connector with pre-primed directory caches, `Promise.allSettled` fault isolation, and unref'd background recovery.
- Upgraded `host-config.ts`, `cli-args.ts`, `daemon-hub.ts`, and the `127.0.0.1` console for lossless v1 `config.json` migration (`enabledBackends[]`), commutative `--backend` / `--backends`, multi-select connector cards, and Mounted Connectors live health display — reusing `DaemonIdentityHost` so paired phones reconnect automatically with zero re-pairing.
- Upgraded Kiteon Mobile for per-thread capability evaluation (`*For(thread)`), connector-scoped engine pickers, and subtle connector badges that stay completely hidden in single-connector mode.

### Batch 5.6-C — Gate 0 Ecosystem Audit, OpenCode Server Bridge & Bridge Authoring Guide
- Completed an evidence-first Gate 0 official protocol audit of **OpenCode Server (`opencode serve`)**, **Codex (`codex app-server` / `codex-acp`)**, **Claude Code ACP (`claude-agent-acp`)**, and ZCode archived in [docs/gate0-ecosystem-connectors.md](../gate0-ecosystem-connectors.md).
- Established **two-tier verification honesty** across docs and console UI: **`Live-Verified`** (`gate0_verified`) vs **`Official-Spec & Contract-Tested`** (`contract_verified`) vs **`Custom / Unverified ACP`** (`unverified_custom`), avoiding any requirement for maintainer vendor accounts.
- Built zero-core-coupling, zero-external-dependency **`@kiteon/bridge-opencode`** (`packages/bridges/opencode`): loopback/TLS-enforced HTTP REST + SSE transport (`node:http`/`node:https`/`node:net`), optional HTTP Basic Auth, strict redirect refusal, bounded buffers, history hydration + SSE deduplication + reconnect gap recovery, reasoning/tool/filediff mapping, bidirectional permissions (v2 + v1 route fallback), fail-closed abort, and full `AggregateSessionBackend` compatibility.
- Wired `opencode` into `DaemonHub`, CLI flags/env vars, secret masking/redaction, `127.0.0.1` console toggle card & discovery, root npm scripts, and `tools/build_daemon_bundle.py`, updated [docs/backend-capability-matrix.md](../backend-capability-matrix.md), and authored [docs/bridge-authoring-guide.md](../bridge-authoring-guide.md).

### Batch 5.6-D — Final Artifact Refresh & Unified Quality Gate
- Refreshed bilingual user & contributor documentation (`README.md`, `README.zh-CN.md`, `CHANGELOG.md`, `THIRD-PARTY-NOTICES.md`, `AGENTS.md`).
- Rebuilt signed split Android APKs (`kiteon-1.0.0-{arm64-v8a,armeabi-v7a,x86_64}.apk`) and deterministic portable Desktop Daemon bundles (`kiteon-daemon-1.0.0-portable.{zip,tar.gz}`, now including `@kiteon/bridge-opencode`) with merged unified `SHA256SUMS` under gitignored `scratch/release-v1.0.0/`.
- Verified 100% pass across all 12 steps of `tools/quality_gate.sh` and `python tools/privacy-guard.py --full --check-git-identity`.

---

## 2. Independent `flash` Adversarial Reviews & Verified Fixes (Rule 6)

Every implementation batch underwent a dedicated independent `flash` adversarial review before committing, followed by a final **4-way parallel `flash` pre-release audit** across all recent changes (`3495c76..4c89262`: Mobile/Protocol, Daemon/Console Security, Bridges, and Release/CI/Docs). All **57 confirmed findings** (`0 P0`, `29 P1`, `28 P2`) were independently verified, fixed, and locked down with behavioral regression tests:

| Audit Pass | Confirmed Findings | Highlights of Caught & Fixed Real Defects |
| :--- | :---: | :--- |
| **5.6-A** | `5 P1 + 3 P2` | Refreshing/clearing `_backendCapabilities` on `refreshThreads()`/`disconnect()`; guarding & losslessly requeuing offline image attachments when unsupported; hiding starter slash chips & context meters per capability flags; merging early in-memory onboarding acknowledgments with disk `UiPrefs`; stacked responsive layout passing `360x640 @ 2.0x`; value `==`/`hashCode` on Dart capability models. |
| **5.6-B** | `5 P1 + 3 P2` | Rewriting `permission_request.threadId` and `segment_started` engine IDs in `AggregateSessionBackend`; collapsing N per-client proxies into 1 shared broadcast proxy per online slot + post-`await` unsubscribe cleanup; checking `supportsImageAttachmentsFor(targetThread)` in offline queue drain; running ACP warmup whenever `enabledBackends.includes("acp")`; commutative `--backend`/`--backends`; strict unprefixed engine resolution in `createThread`. |
| **5.6-C** | `6 P1 + 6 P2` | Hardening `isLoopbackHostname` with `net.isIPv4()` (blocking `127.evil.com` plaintext HTTP bypass); fixing `resetRequired` → `fullReset` wire field; coalescing concurrent `ensureHydrated`, rebuilding cleanly if SSE precedes initial subscribe, and filtering user `message.part.delta`; adding SSE reconnect gap re-hydration; aligning `L2.1` in capability matrix and `thread_updated` in bridge guide; adding `Authorization: Basic` & `OPENCODE_SERVER_PASSWORD` static redaction, monotonic segment history, model-switch `thread_updated` broadcast, subagent `session.deleted` guard, `toHostOsPath` cwd, abort=`false` guard, and console secret-clear/error-revert UX fixes. |
| **4-Way Parallel Final Audit** | `13 P1 + 16 P2` | **OpenCode bridge**: guarded SSE `activeReq`/timer dedup + inactivity timeout, `seenCompletedAssistantIds` + `activeTurnCompleted` preventing duplicate `turn_completed` across `session.error`/`session.idle`/reconnect, SSE buffering during `ensureHydrated`, `hasLocalModelOverride` surviving reconnect resync, pre-await `sendPrompt` status transition, 800-event ring + 2 MiB `sync_batch` cap, strict `optionId` & Basic-Auth/URL validation. **Daemon/Console**: shared single `EventJournal` across hot-swaps (eliminating split-brain) + `saveHostConfig` before swap, pre-`backendFactory` secret redaction, IPv6 `[::1]` discovery probe fix, server-side console session TTL + LRU eviction, multi-external boot fallback + early signal handlers, atomic slot priming & commutative CLI flags. **Mobile**: coalesced `getCapabilities()` refresh on connector recovery, `_capabilitiesEpoch` + post-reconnect image-queue guard, `enginesForThread` filtering when capabilities are `null`, `<cid>::` cleanup in header/dropdown/handoff/brand logos, standalone `cwd` tag retention, flap-resistant banner signature & localized `CONNECTOR_OFFLINE`/`UNSUPPORTED_IN_BRIDGE`. **Release/CI/Docs**: `ConnectorCapabilitySummary.status` alignment, `[1.0.0]` `CHANGELOG.md` consolidation, `build_release_apks.py` preserving non-APK `SHA256SUMS`, `release-verify.yml` non-empty asset whitelist enforcement, and portable bundle `zcode-acp` + dual-bridge ESM import smoke verification. |

---

## 3. Handoff to Explicit Human `v1.0.0` Release Sign-Off (Rule 7)

- **Ready Release Artifacts** (in gitignored `scratch/release-v1.0.0/`):
  - `kiteon-1.0.0-arm64-v8a.apk`, `kiteon-1.0.0-armeabi-v7a.apk`, `kiteon-1.0.0-x86_64.apk` (signed with persistent release cert SHA-256 `97bf5efe8f162aec92fb4d75a2bdb4ab01038d107faf85315a48072f375cbab0`, zero HMS/telemetry verified)
  - `kiteon-daemon-1.0.0-portable.zip`, `kiteon-daemon-1.0.0-portable.tar.gz` (self-contained Node 22+ bundles including `@kiteon/bridge-paseo` + `@kiteon/bridge-opencode` + `relay/`, live extract smoke-verified)
  - Unified `SHA256SUMS` covering all 5 release assets
- **Next Human Gate (Rule 7)**: Review [docs/release-checklist-v1.0.md](../release-checklist-v1.0.md) Section 4, confirm Private Vulnerability Reporting, flip repository visibility from Private to Public, create/push annotated tag `v1.0.0`, and publish GitHub Release `v1.0.0`.
