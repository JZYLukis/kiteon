# Kiteon v1.0.0 Public Release Checklist (Human Sign-Off Required)

> **Rule 7 Enforcement**: Version bumps, release tags (`v*`), repository visibility changes (Private → Public), and public pushes **must never be performed automatically**. Every item below requires explicit human review and sign-off.

---

## 1. Automated Gate Verification

- [ ] Run the full unified quality gate on a clean working tree (`git status` clean) and confirm **100% PASS**:
  ```bash
  bash tools/quality_gate.sh
  ```
- [ ] Verify the pre-push privacy guard against the full commit history:
  ```bash
  python tools/privacy-guard.py --new-ref HEAD
  python tools/privacy-guard.py --full --check-git-identity
  ```
- [ ] Verify zero GPL/AGPL transitive dependencies and confirm [THIRD-PARTY-NOTICES.md](../THIRD-PARTY-NOTICES.md) matches:
  ```bash
  python tools/license-audit.py --verbose
  ```

---

## 2. Manual Security, Privacy & Branding Review

- [ ] Confirm git history contains zero personal emails, usernames, hostnames, local paths, screenshots of real workspaces, or secrets (`git log --format="%h %an <%ae> %s"`).
- [ ] Confirm [README.md](../README.md), [README.zh-CN.md](../README.zh-CN.md), [SECURITY.md](../SECURITY.md), [CONTRIBUTING.md](../CONTRIBUTING.md), [NOTICE](../NOTICE), [LICENSE](../LICENSE), and [THIRD-PARTY-NOTICES.md](../THIRD-PARTY-NOTICES.md) are accurate and free of placeholder text.
- [ ] Confirm brand assets (`assets/brand/*`), adaptive Android launcher icons, iOS `AppIcon`, and Teal WCAG AA theme tokens (`apps/mobile/test/theme_freeze_test.dart`) are finalized.
- [ ] Optional physical-device smoke test: verify real 4G/5G ↔ Wi-Fi handover against a personal Cloudflare Workers or Docker `@kiteon/relay` deployment.

---

## 3. Version Bump & Release Build (After Explicit Human Approval)

- [ ] Bump SemVer from `0.1.0` → `1.0.0` across root `package.json`, `packages/*/package.json`, `apps/mobile/packages/kiteon_client/pubspec.yaml`, and `apps/mobile/pubspec.yaml` (with monotonic date-based build number `1.0.0+YYYYMMDDNN`), updating `package-lock.json` and `pubspec.lock`.
- [ ] Re-run `bash tools/quality_gate.sh` after the version bump and commit as `chore(repo): prepare v1.0.0 release`.
- [ ] Build signed mobile release artifacts locally using a private release keystore (never committed; `key.properties` is blocked by `.gitignore` and `privacy-guard.py`):
  ```bash
  cd apps/mobile && flutter build apk --release
  ```

---

## 4. Repository Flip & Tag Publication

- [ ] Confirm GitHub repository settings: enable **Private vulnerability reporting** (GitHub Security Advisories) to match [SECURITY.md](../SECURITY.md).
- [ ] Flip repository visibility from **Private** to **Public** (explicit human action in GitHub Settings).
- [ ] Create annotated release tag `v1.0.0` with privacy-preserving `@users.noreply.github.com` tagger identity and push with explicit confirmation env var:
  ```bash
  git tag -a v1.0.0 -m "Kiteon v1.0.0"
  KITEON_CONFIRM_RELEASE=1 git push origin main v1.0.0
  ```
- [ ] Publish GitHub Release `v1.0.0` with bilingual release notes and checksums for any attached artifacts.
