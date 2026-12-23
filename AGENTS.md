# AGENTS.md — Kiteon Project Guide

> Single bootstrap entrypoint for contributors and automated engineering workflows.
> Keep this file current, concise, and strictly compliant with public-facing neutral phrasing.

---

## 1. Project Snapshot & Live Status

- **What is Kiteon**: Open-source (Apache-2.0), local-first, zero-telemetry, **end-to-end encrypted universal mobile cockpit for any desktop AI coding agent — from focused slab phones to foldable & tablet multi-pane supervision** ("Switch desktop tools freely; keep one consistent Kiteon on your phone"). A lightweight local **Kiteon Daemon** acts as the desktop multi-connector hub (mounting one or multiple connectors simultaneously: official desktop host bridges such as Paseo, OpenCode Server, and Qwen Code Server alongside standard ACP agents/adapters such as `agy acp`, `zcode-acp`, and 10 global/Chinese CLI ACP presets including `dsh --profile acp`), while **Kiteon Mobile** routes all agent sessions, code diffs, and approvals exclusively through Kiteon Daemon over `kiteon-e2ee-v1` (zero telemetry and no silent background outbound calls; explicitly user-configured or user-triggered utilities remain under user control per [SECURITY.md](SECURITY.md)), adapting from `< 600dp` single-pane to `>= 600dp` wide/foldable dual-pane and hinge-aligned `1/2/3/4`-pane concurrent supervision ([ADR 0009](docs/adr/0009-large-screen-foldable-cockpit-and-multi-pane.md)).
- **Current Stage**: **`v1.0.2` Released (Public — Entering Phase 6 / `v1.1` per [docs/PROJECT_PLAN.md](docs/PROJECT_PLAN.md))** — Phases 0–5, 5.5 (Batch A/B), and 5.6 (Batches A–G, `v2.5-blueprint`) plus foldable multi-pane ([ADR 0009](docs/adr/0009-large-screen-foldable-cockpit-and-multi-pane.md)) and full-stack hardening are all green, tagged (`v1.0.0`, `v1.0.1`, `v1.0.2`), and published: protocol/E2EE + `BackendCapabilitiesSnapshot` + `VerificationTier` & `EngineRuntimeCapabilities` TS/Dart parity, capability-adaptive Flutter mobile client with minimalist pairing + Apache-2.0 photo-gallery QR import + safe clipboard auto-detect, single-daemon multi-backend aggregation (`AggregateSessionBackend` + `ADR 0008`), Windows `.cmd` zero-shell shim spawn + workspace-jailed ACP `fs/read_text_file` & Diff-approved `fs/write_text_file` + `authMethods` capture, `zcode-acp`, Paseo bridge (`Live-Verified`), OpenCode Server bridge & Qwen Code Server bridge (`Official-Spec & Contract-Tested`, zero external deps, optional `127.0.0.1` managed server lifecycle), 10 verified global & Chinese ACP CLI presets (including `dsh --profile acp`), blind relay, hardened `127.0.0.1` bilingual Desktop Daemon Console with strictly linear two-track onboarding (AI Agent One-Click Setup with disk hot-reload + Guided Questionnaire separating hubs from single CLIs + minimalist QR + Connected completion screen with Desktop Shortcut & Start-at-Login), zero-binary OS-native tray, per-`--data-dir` single-instance lock, portable & zero-prerequisite standalone Windows x64 Desktop Daemon bundles (embedded OpenJS-signed MIT Node 22 + silent launcher) + signed split Android APKs + unified `SHA256SUMS`, license audit, and 13-step `quality_gate.sh` → Next: Phase 6 (`v1.1`) per [docs/PROJECT_PLAN.md](docs/PROJECT_PLAN.md).
- **Key Reference Docs**:
  - [docs/decisions.md](docs/decisions.md) — **Public design decisions digest** (`Problem / Decision / Cost` summary for users & contributors)
  - [docs/PROJECT_PLAN.md](docs/PROJECT_PLAN.md) — **Authoritative living project blueprint & roadmap** (governed by explicit change-control)
  - [docs/backend-capability-matrix.md](docs/backend-capability-matrix.md) — Standard 3-part Backend Capability Assessment Template & Live Compatibility Matrix (with two-tier verification honesty)
  - [docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md](docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md) — Universal mobile cockpit positioning, Desktop Daemon Hub, capability contract, console security invariants & change-control governance
  - [docs/adr/0008-single-daemon-multi-backend-aggregation.md](docs/adr/0008-single-daemon-multi-backend-aggregation.md) — Single-daemon multi-backend aggregation, ID namespacing, fault isolation & lossless config migration
  - [docs/adr/0009-large-screen-foldable-cockpit-and-multi-pane.md](docs/adr/0009-large-screen-foldable-cockpit-and-multi-pane.md) — Large-screen & foldable adaptive cockpit, touch gestures, two-column sheets, bottom-tabbed Companion Inspector & `1/2/3/4`-pane concurrent sessions
  - [docs/adr/0010-official-entry-points-and-data-source-neutrality.md](docs/adr/0010-official-entry-points-and-data-source-neutrality.md) — Official entry points (documented, or official but undocumented for third parties) with an evidence table in the capability matrix, and data-source neutrality
  - [docs/INCEPTION.md](docs/INCEPTION.md) — Founding blueprint and design rationale
  - [docs/gate0-protocol-verification.md](docs/gate0-protocol-verification.md) — Verified protocol behavior for `agy acp` and `zcode app-server`
  - [docs/gate0-ecosystem-connectors.md](docs/gate0-ecosystem-connectors.md) — Official protocol audit for OpenCode Server (`opencode serve`), Qwen Code (`qwen serve`/`--acp`), DSH (`dsh --profile acp`/`dsh web`), T3 Code (`t3 serve`), Orca, Kimi, Qoder, CodeBuddy, iFlow, Trae, Codex, Claude Code ACP & ZCode
  - [docs/adr/0001-architecture-and-modular-boundaries.md](docs/adr/0001-architecture-and-modular-boundaries.md) — Gate 1 architecture & modular "building blocks" decision
  - [docs/adr/0002-protocol-and-e2ee-design.md](docs/adr/0002-protocol-and-e2ee-design.md) — Wire schema & `kiteon-e2ee-v1` authenticated encryption contract
  - [docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md](docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md) — Zero-knowledge blind relay & LAN/Relay racing contract
  - [docs/adr/0004-conversation-turn-flow-and-progressive-disclosure.md](docs/adr/0004-conversation-turn-flow-and-progressive-disclosure.md) — Turn-grouped document-flow conversation UI & progressive disclosure
  - [docs/adr/0005-pluggable-daemon-backend-and-paseo-bridge.md](docs/adr/0005-pluggable-daemon-backend-and-paseo-bridge.md) — Pluggable `KiteonSessionBackend` & standalone Paseo bridge (`packages/bridges/paseo`)
  - [docs/adr/0006-optional-workspace-hierarchy-and-tab-switcher.md](docs/adr/0006-optional-workspace-hierarchy-and-tab-switcher.md) — Optional `Project → Workspace → Tab` hierarchy & collapsible Tab switcher
  - [docs/adapter-authoring-guide.md](docs/adapter-authoring-guide.md) — Step-by-step standalone stdio ACP adapter guide
  - [docs/bridge-authoring-guide.md](docs/bridge-authoring-guide.md) — Step-by-step zero-core-coupling desktop host bridge guide (`KiteonSessionBackend`)
  - [docs/release-discipline.md](docs/release-discipline.md) — Authoritative release window protocol (two-step green-CI-before-tag, immutable tags, pre-push & post-push closure)
  - [docs/release-checklist-v1.0.md](docs/release-checklist-v1.0.md) — Human sign-off checklist for `v1.0.0` release
  - [docs/testing-principles.md](docs/testing-principles.md) — Test layering, red-green regression, and visual baseline rules
  - [docs/retro/phase-1-retro.md](docs/retro/phase-1-retro.md) — Phase 1 delivery summary, adversarial review lessons, and Phase 2 handoff
  - [docs/retro/phase-2-retro.md](docs/retro/phase-2-retro.md) — Phase 2 mobile UX/reliability delivery summary, Batch 1–3 review lessons, and Phase 3 handoff
  - [docs/retro/phase-3-retro.md](docs/retro/phase-3-retro.md) — Phase 3 `adapter-sdk`, `zcode-acp`, multi-engine handoff & Paseo bridge summary, and Phase 4 handoff
  - [docs/retro/phase-4-retro.md](docs/retro/phase-4-retro.md) — Phase 4 zero-knowledge blind relay delivery summary, adversarial review lessons, and Phase 5 handoff
  - [docs/retro/phase-5-retro.md](docs/retro/phase-5-retro.md) — Phase 5 public open-source release prep, unified quality gate, and v1.0.0 handoff
  - [docs/retro/phase-5.5-retro.md](docs/retro/phase-5.5-retro.md) — Phase 5.5 positioning lock, Desktop Daemon Hub console/tray/bundle delivery, and adversarial review summary
  - [docs/retro/phase-5.6-retro.md](docs/retro/phase-5.6-retro.md) — Phase 5.6 pre-public depth expansion (Batches A–G), adversarial reviews, and v1.0.0/v1.0.1 release completion

---

## 2. Monorepo Layout & Modular Building Blocks

Only clear cross-project boundaries are extracted into standalone modules:

```text
kiteon/
├── apps/
│   ├── mobile/                     # Flutter native mobile cockpit (primary UI; includes packages/kiteon_client)
│   └── desktop/                    # (not created) Optional native desktop workbench — unscheduled long-term direction per ADR 0007
├── packages/
│   ├── protocol/                   # Shared wire schema, capability contract & E2EE envelope (TS + Dart parity)
│   ├── adapter-sdk/                # Reusable stdio ACP server SDK (JSON-RPC, Windows path normalization, lifecycle)
│   ├── bridge-sdk/                 # Zero-dep bridge SDK (loopback/SSRF guards, HTTP/SSE/WS clients, seq timeline, permission mediator, connector manifests)
│   ├── adapters/
│   │   └── zcode-acp/              # Standalone stdio ACP server bridging local `zcode app-server`
│   ├── bridges/
│   │   ├── paseo/                  # Optional standalone Paseo bridge backend (`--backend paseo`, Live-Verified)
│   │   ├── opencode/               # Optional standalone OpenCode Server bridge (`--backend opencode`, zero external deps)
│   │   ├── qwen/                   # Optional standalone Qwen Code Server bridge (`--backend qwen`, zero external deps)
│   │   └── orca/                   # Optional standalone Orca desktop bridge (`--backend orca`, paired E2EE v2 WS)
│   ├── daemon/                     # Desktop multi-connector hub (AggregateSessionBackend, ACP, seq log, E2EE, console & tray)
│   └── relay/                      # Stateless E2EE blind relay (Cloudflare Workers + Docker)
├── docs/
│   ├── decisions.md                # Concise public design decisions digest (Problem / Decision / Cost)
│   ├── INCEPTION.md
│   ├── PROJECT_PLAN.md             # Authoritative living project blueprint & roadmap (change-controlled)
│   ├── backend-capability-matrix.md # Standard 3-part backend assessment template & live compatibility matrix
│   ├── bridge-authoring-guide.md   # Zero-core-coupling desktop host bridge authoring guide
│   ├── gate0-protocol-verification.md
│   ├── gate0-ecosystem-connectors.md # Gate 0 official protocol audit for OpenCode, Qwen, Chinese ACP CLIs, Codex, Claude & ZCode
│   ├── testing-principles.md
│   ├── adr/                        # Numbered Architecture Decision Records (0001–0010)
│   └── retro/                      # Phase-end retrospectives
└── tools/
    ├── build_daemon_bundle.py      # Deterministic cross-platform portable Desktop Daemon bundle builder & smoke verifier
    ├── test_build_daemon_bundle.py # Unit & live extract smoke tests for build_daemon_bundle.py
    ├── build_release_apks.py       # Signed split-per-ABI Android APK builder & verifier
    ├── test_build_release_apks.py  # Unit tests for build_release_apks.py
    ├── check_repo_hygiene.py       # Source file-size warnings & zero-dependency Node/Flutter LCOV coverage gate
    ├── test_check_repo_hygiene.py  # Unit tests for check_repo_hygiene.py
    ├── license-audit.py            # Automated Node / Dart / Flutter / Android Gradle license audit
    ├── test_license_audit.py       # Unit tests for license-audit.py
    ├── privacy-guard.py            # Generic pre-commit / range / full / worktree privacy guard
    ├── test_privacy_guard.py       # Unit tests for privacy-guard.py
    ├── quality_gate.sh             # Unified pre-release & CI quality gate (16 checks)
    └── hooks/                      # Versioned git hooks (pre-commit, pre-push)
```

---

## 3. Founding Rules (Non-Negotiable)

### Rule 1 — Compliance & Security
- Never reverse-engineer private vendor protocols, probe undocumented local services, inject into host processes, or spoof client identities. Kiteon's own code does not read another application's local databases or credential stores ([ADR 0010](docs/adr/0010-official-entry-points-and-data-source-neutrality.md)).
- Zero default telemetry and zero silent outbound calls to non-user-declared servers. Store secrets/keys only in local secure storage and exclude sensitive state from OS cloud backups.
- Enforce application-layer End-to-End Encryption (E2EE) on all cross-network transports. Keep release builds strictly isolated from debug/test seams.

### Rule 2 — Open-Source Licensing & Evidence-First Protocol Work
- Only introduce permissive compatible dependencies (**MIT / Apache-2.0 / BSD / ISC**). Never mix **GPL / AGPL** code.
- Design ideas from external open-source projects may be studied, but never copy code in violation of licenses; honor `LICENSE`/`NOTICE` obligations strictly whenever reusing or forking permissive work.
- All protocol conclusions must come from official ACP specs, open-source references, or verified local captures — never guess.

### Rule 3 — Privacy Guard & Public-Facing Neutrality
- `tools/privacy-guard.py` is active from Commit #1 via `git config core.hooksPath tools/hooks`.
- **Never hardcode personal strings into tracked files** (including inside `privacy-guard.py`). Put machine-specific strings only in gitignored `.privacy-local-patterns.txt` or `~/.kiteon-privacy-local.txt`.
- Maintain strict **public-facing neutrality** across all code, comments, test names, docs, ADRs, issues, commits, and changelogs: zero real usernames, hostnames, local absolute paths, device serials, specific personal hardware models, maintainer usage habits, or internal AI-development scaffolding (specific model names, internal subagent tiers, or assistant-specific workflow jargon). Use neutral engineering terms (e.g., "narrow/single-pane vs. wide/dual-pane layout", "varies by device/ROM", "independent adversarial review", "audit regressions").

### Rule 4 — Living Blueprint Change-Control, Phased Execution, ADRs & UI Semantics First
- Execute strictly in phase order per [docs/PROJECT_PLAN.md](docs/PROJECT_PLAN.md). Write `docs/retro/phase-N-retro.md` upon closing each phase.
- **Living Blueprint Change-Control**: [docs/PROJECT_PLAN.md](docs/PROJECT_PLAN.md), [ADR 0007](docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md), and [docs/backend-capability-matrix.md](docs/backend-capability-matrix.md) are Kiteon's active living blueprint — they may evolve as development proceeds, **but MUST NEVER be modified or diverged from silently**. Any change to product positioning, capability tiering (`L0`/`L1`/`L2`), mobile anti-bloat red lines, desktop modification boundaries, security invariants, or phase deliverables requires explicit discussion, explicit human approval, and a logged blueprint revision / ADR first.
- Record non-trivial architecture trade-offs in `docs/adr/NNNN-*.md`. Always confirm irreversible actions, security boundary changes, or core aesthetic shifts with the user first.
- Before coding UI changes affecting navigation hierarchy, default expansion, state ownership, or cross-engine switching mental models, align 2–3 concrete user scenarios first.

### Rule 5 — Visual & Dual-Form-Factor Baseline
- **Aesthetic**: Light-first, crisp monochrome structure, restrained physical surfaces, single brand accent color, meaningful state motion. Dark mode follows system by default; light mode is the design and visual regression baseline.
- **Responsive layout**: `600dp` breakpoint separates narrow single-pane (portrait primary) from the `>= 600dp` wide & foldable adaptive cockpit (collapsible dual-pane sidebar, docked `Diff`/`Subagent`/`Plan` Companion Inspector, vertical hinge alignment, and `1/2/3/4`-pane concurrent sessions per [ADR 0009](docs/adr/0009-large-screen-foldable-cockpit-and-multi-pane.md)).

### Rule 6 — Testing, Red-Green Regressions, Adversarial Review & Batch Delivery
- Follow [docs/testing-principles.md](docs/testing-principles.md): automated tests & deterministic state/log assertions come before manual checks.
- Every bug fix requires a red-before / green-after behavioral regression test plus a horizontal scan of sibling call sites.
- **Sequential Batch & Adversarial Review Gate**: Deliver multi-batch phases strictly sequentially. After completing a batch (all tests green), run an **independent adversarial review**; independently verify every reported issue, fix all confirmed defects (with regression tests), and re-verify before advancing to the next batch.

### Rule 7 — Versioning, Two-Step Release & Post-Push CI Closure
- Follow [docs/release-discipline.md](docs/release-discipline.md): use SemVer (embedding short `HEAD` SHA in build artifacts) with strictly monotonic date-based build numbers (`YYYYMMDDNN`). Routine commits do not bump versions; published release tags (`v*`) are immutable and never moved or deleted.
- **Two-step release gate (never tag before green CI)**: Push version-bump commits to `main` first and wait until GitHub Actions `CI` is 100% green on that exact commit before tagging, building signed release artifacts, or publishing a GitHub Release (`tools/hooks/pre-push` enforces tag parity + green remote CI on `refs/tags/v*`).
- **Pre-push verbatim verification & post-push closure**: Test edits to `.github/workflows/*` or `tools/*` verbatim locally before pushing, and verify remote `CI` finishes green (`gh run watch`) before declaring any push complete. Any version bump, release tag, public repository flip, or public push/release requires explicit human sign-off.

### Rule 8 — Communication & Self-Contained Documentation
- Communicate with the user in plain, jargon-light language; briefly explain necessary technical terms on first use.
- Write all docs so a brand-new session with zero prior context can immediately resume work.

---

## 4. Git & Localization Conventions

- **Commit messages**: English-first **Conventional Commits** — `<type>(<scope>): <summary>` (e.g., `feat(daemon): add seq-ordered event journal`, `fix(adapter-zcode): normalize windows paths`, `docs(adr): record modular boundaries`).
  - Allowed scopes: `repo`, `protocol`, `adapter-sdk`, `bridge-sdk`, `adapter-zcode`, `bridge-paseo`, `bridge-opencode`, `bridge-qwen`, `bridge-orca`, `daemon`, `relay`, `mobile`, `desktop`, `docs`, `tools`.
- **Project languages**: Bilingual (**English + Simplified Chinese**). User-facing docs (`README.md` / `README.zh-CN.md`) and app UI support both English and Chinese.
- **Git identity**: Always use a privacy-preserving GitHub `noreply` email in local repo config (`pre-commit` blocks personal email domains).
- **Branch hygiene**: Keep `main` always buildable and test-green. Run spikes/probes in gitignored `scratch/` or unmerged `spike/*` branches; commit only clean outcomes.

---

## 5. Quick Verification Commands

```bash
# Configure versioned hooks after cloning
git config core.hooksPath tools/hooks

# Run privacy guard unit tests & full/worktree checks
python -m unittest tools/test_privacy_guard.py
python tools/privacy-guard.py --full --check-git-identity
python tools/privacy-guard.py --worktree

# Run dependency license audit & unit tests
python -m unittest tools/test_license_audit.py
python tools/license-audit.py

# Run unified pre-release quality gate (privacy, licenses, Node, Dart, Flutter)
bash tools/quality_gate.sh
```
