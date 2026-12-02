## Summary / 变更摘要

<!-- Briefly explain what changed and why. Link related issues (e.g. Fixes #123). -->

## Scope / 影响范围

- [ ] `protocol` / `kiteon_client` (cross-language wire contract)
- [ ] `daemon`
- [ ] `adapter-sdk` / `adapter-zcode`
- [ ] `bridge-paseo`
- [ ] `relay`
- [ ] `mobile`
- [ ] `docs` / `tools`

## Verification / 验证清单

- [ ] `bash tools/quality_gate.sh` passes locally (privacy guard, license audit, Node, Dart, Flutter)
- [ ] Bug fixes include a red-green behavioral regression test
- [ ] User-facing UI/doc copy updated in both English and Simplified Chinese where applicable
- [ ] Responsive mobile layout verified across `< 600dp` (single-pane) and `>= 600dp` (dual-pane) if UI changed
- [ ] Any new dependency passes `python tools/license-audit.py` and is recorded in `THIRD-PARTY-NOTICES.md`
- [ ] Zero personal paths, credentials, tokens, or telemetry introduced
- [ ] Commit messages follow Conventional Commits and do not prematurely bump release versions
