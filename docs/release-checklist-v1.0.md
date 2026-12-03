# Kiteon v1.0.0 Public Release Checklist (Human Sign-Off Required)

> **Rule 7 Enforcement**: Version bumps, release tags (`v*`), repository visibility changes (Private → Public), and public pushes **must never be performed automatically**. Every item below requires explicit human review and sign-off.

---

## 1. Automated Gate Verification

- [x] Run the full unified quality gate on a clean working tree (`git status` clean) and confirm **100% PASS**:
  ```bash
  bash tools/quality_gate.sh
  ```
- [x] Verify the full commit history (root → `HEAD`) with `privacy-guard` (all commits clean, `@users.noreply.github.com` emails only):
  ```bash
  python tools/privacy-guard.py --new-ref HEAD
  python tools/privacy-guard.py --full --check-git-identity
  ```
- [x] Verify verbatim Apache-2.0 root `LICENSE` and zero copyleft-propagating GPL/AGPL transitive dependencies (with any narrow non-propagating exceptions pinned and documented in [THIRD-PARTY-NOTICES.md](../THIRD-PARTY-NOTICES.md)):
  ```bash
  python tools/license-audit.py --verbose
  ```

---

## 2. Manual Security, Privacy & Branding Review

- [x] Confirm git history contains zero personal emails, usernames, hostnames, local paths, screenshots of real workspaces, or secrets (`git log --format="%h %an <%ae> %s"`).
- [x] Confirm [README.md](../README.md), [README.zh-CN.md](../README.zh-CN.md), [SECURITY.md](../SECURITY.md), [CONTRIBUTING.md](../CONTRIBUTING.md), [CONTRIBUTING.zh-CN.md](../CONTRIBUTING.zh-CN.md), [CHANGELOG.md](../CHANGELOG.md), [NOTICE](../NOTICE), [LICENSE](../LICENSE), and [THIRD-PARTY-NOTICES.md](../THIRD-PARTY-NOTICES.md) are accurate and free of placeholder text.
- [x] Confirm brand assets (`assets/brand/*`), adaptive Android launcher icons, iOS `AppIcon`, synthetic Demo Mode screenshots (`docs/screenshots/*`), and Teal WCAG AA theme tokens (`apps/mobile/test/theme_freeze_test.dart`) are finalized.
- [x] Physical-device cellular smoke test verified over real 4G/5G mobile data.

---

## 3. Version Bump & Release Build (After Explicit Human Approval)

- [x] Bump SemVer from `0.1.0` → `1.0.0` across root `package.json`, `packages/*/package.json`, `apps/mobile/packages/kiteon_client/pubspec.yaml`, and `apps/mobile/pubspec.yaml` (`1.0.0+2026120201`), updating `package-lock.json` and `pubspec.lock`.
- [x] Re-run `bash tools/quality_gate.sh` after the version bump and confirm GitHub Actions CI (`.github/workflows/ci.yml`) passes on `main`.
- [x] Build & verify signed split-per-ABI mobile release APKs locally using a private release keystore (never committed; `key.properties` is blocked by `.gitignore` and `privacy-guard.py`):
  ```bash
  python tools/build_release_apks.py
  # Outputs canonical kiteon-1.0.0-{arm64-v8a,armeabi-v7a,x86_64}.apk,
  # SHA256SUMS, and RELEASE-CHECKSUMS.md under scratch/release-v1.0.0/
  ```
- [x] Copy the signing certificate SHA-256 (`97bf5efe8f162aec92fb4d75a2bdb4ab01038d107faf85315a48072f375cbab0`) into GitHub Repository Settings → **Variables** as `KITEON_RELEASE_CERT_SHA256` and record it in `CHANGELOG.md` / `README.md` / `README.zh-CN.md`.

---

## 3.5 Pre-Public Finalization (Phase 5.5 Batch B — Desktop Daemon Hub)

- [x] Complete Phase 5.5 Batch B deliverables per [docs/PROJECT_PLAN.md](PROJECT_PLAN.md) (`BackendCapabilitiesSnapshot` TS/Dart parity, `127.0.0.1` router-style browser console with hardened anti-DNS-rebinding/cross-port CSRF defenses, zero-binary OS-native lightweight tray, single-instance lock, and cross-platform portable desktop daemon bundle with `SHA256SUMS`).
- [x] Re-run `bash tools/quality_gate.sh` and complete independent adversarial review + [docs/retro/phase-5.5-retro.md](retro/phase-5.5-retro.md).

---

## 3.6 Pre-Public Depth Expansion (Phase 5.6 — `v2.2` / `v2.3` / `v2.4-blueprint`)

- [x] **Batch 5.6-A**: Mobile consumption of `BackendCapabilitiesSnapshot` (silent daily hiding + dismissible onboarding summary + live Backend Capability Card in Connection Details) + independent adversarial review.
- [x] **Batch 5.6-B**: Single-Daemon Multi-Backend Aggregation (`ADR 0008`, `AggregateSessionBackend`, lossless `config.json` migration, multi-connector `127.0.0.1` console UI, unified mobile feed) + independent adversarial review.
- [x] **Batch 5.6-C**: Gate 0 ecosystem protocol audit (`docs/gate0-ecosystem-connectors.md`, `docs/backend-capability-matrix.md`), zero-core-coupling flagship bridge (`packages/bridges/opencode`), `docs/bridge-authoring-guide.md`, license audit green + independent adversarial review.
- [x] **Batch 5.6-D**: Rebuild signed split Android APKs (`tools/build_release_apks.py`) and cross-platform portable Desktop Daemon bundles (`tools/build_daemon_bundle.py --update-combined-sha256sums`), refresh bilingual docs, confirm 100% pass on `bash tools/quality_gate.sh` and `privacy-guard.py --full --check-git-identity`, and write [docs/retro/phase-5.6-retro.md](retro/phase-5.6-retro.md).
- [x] **Batch 5.6-E (`v2.3-blueprint`)**: Chinese AI coding ecosystem Gate 0 audit (Qwen Code, Kimi Code, Qoder CLI, CodeBuddy Code, iFlow CLI, Trae CLI), zero-dependency **`@kiteon/bridge-qwen`** (`--backend qwen` for Apache-2.0 `qwen serve` Live Desktop Continuity), 6 verified Chinese CLI presets in `ACP_ENGINE_PRESETS`, `zcode` brand logo mapping, independent adversarial review, refreshed release bundles & unified `SHA256SUMS`, and 12/12 `tools/quality_gate.sh` pass.
- [x] **Batch 5.6-F (`v2.4-blueprint`)**: Windows `.cmd` zero-shell safe spawn, workspace-jailed ACP `fs/read_text_file` & Diff-approved `fs/write_text_file`, dynamic ACP `agentCapabilities`/`authMethods` probing + TS/Dart `VerificationTier` & `EngineRuntimeCapabilities` parity, mobile dynamic image-button hiding & 1% verification-tier badges, 3-step Guided Pairing Wizard + `POST /api/probe/all` + `ManagedServerSupervisor` (`opencode`/`qwen` loopback lifecycle), Gate 0 audit for DSH / T3 Code / Orca + `dsh --profile acp` preset (10 total), 2-way independent adversarial review with all confirmed defects fixed & regression-tested, refreshed release bundles & signed APKs + unified `SHA256SUMS`, and 12/12 `tools/quality_gate.sh` pass.
- [x] **Batch 5.6-G (`v2.5-blueprint`)**: Zero-prerequisite Windows x64 standalone bundle (`kiteon-daemon-1.0.0-win-x64.zip`, embedded OpenJS-signed MIT Node 22 + silent `launch-hidden.ps1` + Desktop Shortcut & Start-at-Login), strictly linear two-track onboarding console (Track A AI Agent One-Click Setup with disk hot-reload + Track B Guided Questionnaire separating hubs from single CLIs + minimalist QR + Connected completion screen), minimalist mobile pairing with Apache-2.0 photo-gallery QR import & safe clipboard auto-detect, independent adversarial reviews across all 3 sub-batches, refreshed release artifacts + unified `SHA256SUMS`, and 12/12 `tools/quality_gate.sh` pass.

---

## 4. Repository Flip & Tag Publication

- [x] Confirm GitHub repository settings: enable **Private vulnerability reporting** (GitHub Security Advisories) to match [SECURITY.md](../SECURITY.md).
- [x] Flip repository visibility from **Private** to **Public** (explicit human sign-off required).
- [x] Create annotated release tag `v1.0.0` with privacy-preserving `@users.noreply.github.com` tagger identity and push with explicit confirmation env var:
  ```bash
  git tag -a v1.0.0 -m "Kiteon v1.0.0"
  KITEON_CONFIRM_RELEASE=1 git push origin main v1.0.0
  ```
- [x] Publish GitHub Release `v1.0.0` with bilingual release notes, attaching `kiteon-1.0.0-{arm64-v8a,armeabi-v7a,x86_64}.apk`, Desktop Daemon bundles (`kiteon-daemon-1.0.0-win-x64.zip`, `kiteon-daemon-1.0.0-portable.zip`, and `kiteon-daemon-1.0.0-portable.tar.gz`), and unified `SHA256SUMS`, and verify [`.github/workflows/release-verify.yml`](../.github/workflows/release-verify.yml) turns green.
