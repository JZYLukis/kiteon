# Kiteon Release & Engineering Discipline

> Authoritative workflow for version bumps, release tagging, artifact verification, and post-push CI closure.
> Governs Rule 7 of [AGENTS.md](../AGENTS.md). Changes to these rules require explicit maintainer approval.

---

## 1. Version Semantics & Immutability

| Field | Format | Example |
| :--- | :--- | :--- |
| SemVer (`package.json`, `pubspec.yaml`, tags) | `MAJOR.MINOR.PATCH` | `1.0.2` |
| Mobile `versionCode` (`pubspec.yaml` `+` suffix) | `YYYYMMDDNN` (10 digits, `01`–`99`, strictly monotonic) | `2026120501` |
| Build provenance (`KITEON_BUILD_SHA`) | 7-char `HEAD` SHA injected automatically at release build time | `c21bf3e` |

### Hard Version Rules
1. **Routine commits never bump versions.** Version bumps happen only when opening a release window with explicit maintainer sign-off.
2. **Release tags (`v*`) are immutable — never move or delete a published tag.** If a released build or tag has a defect, ship the next `PATCH` (or replace broken release assets only via re-signed same-tree rebuild + updated `SHA256SUMS` + explicit release note, without moving the tag).
3. **Zero version inflation.** Reserve `MINOR` bumps for planned milestone cuts agreed with the maintainer; keep incremental stabilization and feature-hardening cuts restrained.
4. **Release artifacts stay inside gitignored `scratch/`** (`scratch/release-v<ver>/`, `scratch/debug-symbols-v<ver>/`). Never scatter build outputs, logs, or temporary exports outside the repository workspace.

---

## 2. Two-Step Release Window Protocol (Green CI Before Tagging)

Never push a version-bump commit and its `v*` release tag in the same `git push`. Every release follows two strict phases:

### Phase A — Version Bump & Mandatory Remote CI Green
1. **Confirm clean baseline**: Check that the latest commit on `origin/main` already has a **100% green** GitHub Actions `CI` run (`gh run list --workflow CI --branch main --limit 3`). Never open a release cut on top of a red CI baseline.
2. **Bump versions & lockfiles**: Update root `package.json`, all workspace `packages/*/package.json` & internal version constants, `apps/mobile/packages/kiteon_client/pubspec.yaml`, `apps/mobile/pubspec.yaml` (`X.Y.Z+YYYYMMDDNN`), `apps/mobile/lib/ui/settings_page.dart`, `CHANGELOG.md`, `README.md`, `README.zh-CN.md`, `AGENTS.md`, plus `package-lock.json` and `pubspec.lock`.
3. **Run local quality gate**: Execute `bash tools/quality_gate.sh` on a clean working tree (`git status --porcelain` empty) and confirm 100% pass.
4. **Commit & push bump commit ONLY (no tag yet)**:
   ```bash
   git commit -m "chore(repo): bump version to X.Y.Z"
   git push origin main
   ```
5. **Wait for 100% green remote CI**:
   ```bash
   gh run watch <run-id> --exit-status
   ```
   Do **not** proceed to Phase B until every job in `.github/workflows/ci.yml` (`Privacy Guard`, `Node Workspaces`, `Windows Standalone Bundle Smoke Test`, `Dart & Flutter`, `Android Compile Check`) succeeds on that exact commit SHA.

### Phase B — Signed Artifact Build, Tag Push & Release Verification
6. **Build & verify all signed artifacts on the clean green commit**:
   ```bash
   python tools/build_release_apks.py --expected-cert-sha256 <64-hex-cert-sha256>
   python tools/build_daemon_bundle.py --win-standalone --update-combined-sha256sums
   ```
   Confirm zero `-dirty` build SHA, exact ABI `lib/` verification, zero forbidden telemetry/HMS DEX descriptors, live Node smoke pass, and complete `SHA256SUMS`.
7. **Create annotated tag & push with explicit confirmation**:
   ```bash
   git tag -a vX.Y.Z -m "Release vX.Y.Z"
   KITEON_CONFIRM_RELEASE=1 git push origin vX.Y.Z
   ```
   `tools/hooks/pre-push` enforces all machine gates automatically:
   - explicit `KITEON_CONFIRM_RELEASE=1`;
   - tag immutability (rejects overwriting or deleting an existing `v*` tag);
   - annotated tag pointing to a commit whose `package.json`, `apps/mobile/pubspec.yaml` (SemVer + `YYYYMMDDNN`), and `CHANGELOG.md` all match `vX.Y.Z`;
   - verified completed `success` GitHub Actions `CI` run on that exact target commit SHA.
8. **Publish GitHub Release & confirm `Release Verify` passes**:
   - Include a clear **"Quick Downloads / 快速下载指南"** section near the top of the release notes explaining `win-x64` vs `portable` desktop bundles and `arm64-v8a` vs `armeabi-v7a` vs `x86_64` APKs (so users on 64-bit-only phones never accidentally download the 32-bit APK).
   - Attach all canonical APKs, Desktop Daemon bundles, and unified `SHA256SUMS`.
   - Confirm `.github/workflows/release-verify.yml` completes with `success`.

---

## 3. Pre-Push & Post-Push Engineering Discipline

1. **Batch deliberately (Plan → Test → Fix → Push)**: Plan verification upfront, fix related issues together, and push cohesive verified commits rather than churning CI with fragmented trial pushes.
2. **Test CI & tooling changes verbatim before pushing**: Any modification to `.github/workflows/*.yml`, `tools/*.py`, `tools/*.sh`, or `tools/hooks/*` must have its exact command executed locally before pushing (including exact artifact paths and cross-shell environment isolation such as stripping `PSModulePath` when invoking Windows PowerShell 5.1). Never ship untested workflow YAML.
3. **A push is not done until remote CI is green**: After pushing to `main`, monitor the triggered `CI` workflow (`gh run watch`) and confirm all jobs pass before reporting completion.
4. **Honest boundary of local hooks**: `tools/hooks/pre-commit` and `tools/hooks/pre-push` are local process guardrails against accidental drift and shortcuts (they can be bypassed with `--no-verify` or unconfigured clones). Final release integrity always rests on the combination of local hooks, `tools/quality_gate.sh`, green remote `CI`, human sign-off, and post-publish `release-verify.yml`.
