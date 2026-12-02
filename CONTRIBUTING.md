# Contributing to Kiteon

**English** | [简体中文](CONTRIBUTING.zh-CN.md)

Thank you for your interest in contributing to **Kiteon**! Chinese and English are both welcome in issues and pull requests. This guide covers local setup, coding and documentation rules, testing discipline, CI checks, and the pull request workflow.

---

## 1. Prerequisites

- **Node.js 22+** and **npm** (workspaces: `protocol`, `adapter-sdk`, `adapters/zcode-acp`, `bridges/paseo`, `relay`, `daemon`)
- **Python 3.10+** (used by `tools/privacy-guard.py` and `tools/license-audit.py`)
- **Dart 3.5+ / Flutter 3.x** (required for `apps/mobile` and `apps/mobile/packages/kiteon_client`)
- **Git** with repository hooks enabled

---

## 2. First-Time Repository Setup

```bash
# 1. Enable the repository's versioned privacy-guard git hooks (required)
git config core.hooksPath tools/hooks

# 2. Configure a privacy-preserving GitHub noreply email for this repository
git config user.email "<id>+<username>@users.noreply.github.com"

# 3. Install Node dependencies and build all workspaces
npm install
npm run build

# 4. Fetch Dart/Flutter dependencies (if working on mobile or kiteon_client)
(cd apps/mobile/packages/kiteon_client && dart pub get)
(cd apps/mobile && flutter pub get)

# 5. Run the unified quality gate
bash tools/quality_gate.sh
```

> **Note on `privacy-guard`**: Never hardcode personal emails, usernames, hostnames, absolute local paths, or secrets into tracked files. If you want extra machine-specific guards locally, copy `.privacy-local-patterns.example` to `.privacy-local-patterns.txt` (gitignored).

---

## 3. Core Engineering Standards

### Compliance, Licensing & Zero Telemetry
- **Permissive licenses only**: Only add dependencies with Apache-2.0-compatible permissive licenses (**MIT**, **Apache-2.0**, **BSD-2/3-Clause**, **ISC**, **0BSD**, **Unlicense**, **CC0-1.0**). Never introduce **GPL / AGPL / LGPL** dependencies. Every new dependency must pass `python tools/license-audit.py` and be reflected in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
- **Standard entrypoints only**: Connect only through official public CLI / ACP entrypoints or standalone open-source adapters. Never reverse-engineer private protocols or bundle telemetry SDKs.
- **Public-facing neutrality**: Keep code, comments, ADRs, commit messages, and documentation free of personal hardware models, real usernames, hostnames, device serials, or local absolute paths.

### Architecture & ADRs
- Preserve modular "building block" boundaries recorded in [ADR 0001](docs/adr/0001-architecture-and-modular-boundaries.md) through [ADR 0006](docs/adr/0006-optional-workspace-hierarchy-and-tab-switcher.md):
  - `packages/protocol`: zero runtime dependencies; TypeScript and Dart (`apps/mobile/packages/kiteon_client`) must remain wire-identical and verified by shared golden vectors.
  - `packages/adapter-sdk` & `packages/adapters/*`: standalone standard stdio ACP servers usable outside Kiteon.
  - `packages/bridges/*`: optional bridges isolated from `@kiteon/daemon` core.
- Record non-trivial architectural trade-offs in a new numbered `docs/adr/NNNN-*.md`.

### Mobile Design & Responsive Baseline
- **Light-first design baseline**: Crisp monochrome structure, restrained physical surfaces, single Teal brand accent (`#0F766E` light / `#14B8A6` & `#2DD4BF` dark), WCAG AA contrast verified by `apps/mobile/test/theme_freeze_test.dart`.
- **Responsive breakpoint (`600dp`)**: Verify user-visible UI changes across both narrow single-pane (`< 600dp`) and wide dual-pane (`>= 600dp`) layouts, plus bilingual English (`en`) and Simplified Chinese (`zh-CN`) copy.

### Testing Discipline (See [docs/testing-principles.md](docs/testing-principles.md))
- **Red-green bug regressions**: Every bug fix must include a behavioral regression test that fails before the fix and passes after.
- **Horizontal scan**: When fixing a defect class in one handler or widget, scan sibling call sites for the same bug pattern.
- **Deterministic state assertions**: Prefer automated unit, contract, and widget tests with synthetic fixtures over manual screenshot checks.

---

## 4. Commit Message Convention

Kiteon uses English-first **Conventional Commits**:

```text
<type>(<scope>): <short imperative summary>
```

- **Types**: `feat`, `fix`, `docs`, `refactor`, `test`, `chore`, `perf`, `build`, `ci`
- **Allowed scopes**: `repo`, `protocol`, `adapter-sdk`, `adapter-zcode`, `bridge-paseo`, `daemon`, `relay`, `mobile`, `desktop`, `docs`, `tools`
- Examples:
  - `feat(relay): support sub-path routing via RELAY_BASE_PATH`
  - `fix(adapter-zcode): normalize windows drive letter paths`
  - `docs(repo): add adapter authoring guide and security policy`

---

## 5. Pull Request Checklist

Before opening a pull request:

- [ ] `bash tools/quality_gate.sh` passes completely (all privacy, license, Node, Dart, and Flutter checks green). CI (`.github/workflows/ci.yml`) additionally verifies Android debug and unsigned release R8 compilation.
- [ ] Bug fixes include a red-green behavioral regression test.
- [ ] User-facing copy changes are updated in both English and Simplified Chinese where applicable.
- [ ] Any new dependency has been verified by `python tools/license-audit.py` and documented in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
- [ ] Commits follow Conventional Commits and pass `pre-commit` / `pre-push` privacy guards.

---

## 6. Release & Tagging Policy

Routine PRs and commits must **not** bump package versions or create release tags. SemVer bumps, monotonic mobile build numbers (`YYYYMMDDNN`), and release tags (`v*`) are executed strictly by maintainers through [docs/release-checklist-v1.0.md](docs/release-checklist-v1.0.md).
