# Kiteon Testing Principles & Quality Discipline

This document defines how every package and app in Kiteon is tested and verified.

---

## 1. Test Pyramid & Determinism First

1. **Pure Protocol & Unit Tests (Fastest, Mandatory on Every Change)**:
   - Cross-language wire parity tests in `packages/protocol` (shared golden JSON/E2EE test vectors verified identically in TypeScript and Dart).
   - State-machine, `seq` gap-recovery, Windows path normalization, permission arbitration, and privacy-guard unit tests.
2. **Contract & Adapter Tests (Mock + Live Smoke)**:
   - Every standalone ACP adapter in `packages/adapters/*` must pass a deterministic ACP conformance suite against mocked upstream streams, plus opt-in live smoke probes against the local binary.
3. **Behavioral UI & Integration Tests (Simulator / Headless First)**:
   - Verify real user journeys and state transitions through deterministic state and log assertions — never rely on eyeballing screenshots to prove connection recovery or state-machine correctness.
   - Reserve physical-device testing for genuinely physical traits (touch gestures, battery/doze behavior, real cellular/Wi-Fi handoff).

---

## 2. Red-Green Bug Regression Law & Horizontal Scan

- **Every bug fix requires a failing-before / passing-after behavioral regression test** that reproduces the user-visible defect.
- **Horizontal scan**: Whenever fixing a bug in one call site or handler, scan sibling call sites across the module/monorepo for the same defect class before declaring the fix complete.

---

## 3. Visual & Responsive Baseline Gate (Mobile & Desktop UI)

- Light mode is the primary design baseline; dark mode follows system preference and must remain legible and contrast-safe.
- Every user-visible UI change must verify both responsive classes across the `600dp` breakpoint:
  - Narrow single-pane layout (`< 600dp`)
  - Wide dual-pane layout (`>= 600dp`)
- Visual baseline screenshots committed under approved golden directories must be generated strictly from **synthetic demo fixtures** — never real user sessions or real workspaces.

---

## 4. Security, Privacy & License Gates

- `tools/privacy-guard.py` runs automatically on every `pre-commit` (staged delta + git identity check) and `pre-push` (`--range` verification).
- Every release candidate must pass a full dependency license check confirming zero GPL/AGPL transitive dependencies.
- Batch planning, verification, and commits cleanly per task slice rather than leaving fragmented `wip` commits on `main`.

---

## 5. Sequential Batch Adversarial Review Gate

- Within a phase, batches execute sequentially (Batch N must close cleanly before Batch N+1 begins).
- Once Batch N's implementation and automated tests pass, invoke a read-only `flash` subagent to conduct an adversarial review covering security/cryptography boundaries, concurrency & state-machine races, protocol drift, cross-platform (Windows) edge cases, and license/privacy hygiene.
- The main model independently verifies each reported finding, rejects false positives with concrete reasoning, fixes every verified issue with behavioral regression tests + horizontal call-site scans, and re-runs the full batch test suite before committing and moving to Batch N+1.
