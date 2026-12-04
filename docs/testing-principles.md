# Kiteon Testing Principles & Quality Discipline

This document defines how every package and app in Kiteon is tested and verified.

---

## 1. Test Pyramid & Determinism First

1. **Pure Protocol & Unit Tests (Fastest, Mandatory on Every Change)**:
   - Cross-language wire parity tests in `packages/protocol` (shared golden JSON/E2EE test vectors verified identically in TypeScript and Dart).
   - State-machine, `seq` gap-recovery, Windows path normalization, permission arbitration, and privacy-guard unit tests.
2. **Contract & Adapter Tests (Mock + Live Smoke)**:
   - Every standalone ACP adapter in `packages/adapters/*` must pass a deterministic ACP conformance suite against mocked upstream streams, plus opt-in live smoke probes against the local binary.
   - Live integration suites require real locally installed desktop binaries/accounts and are therefore gated behind explicit opt-in environment variables rather than running inside the default deterministic `tools/quality_gate.sh`:

     | Environment Variable | Target Suite | Why Excluded from Default `quality_gate.sh` |
     | :--- | :--- | :--- |
     | `KITEON_LIVE_AGY=1` | `packages/daemon/test/live-agy.test.ts` | Requires locally installed & authenticated `agy` CLI and live model quota |
     | `KITEON_LIVE_ZCODE=1` | `packages/adapters/zcode-acp/test/zcode-acp.test.ts` | Requires locally installed `zcode` CLI (`app-server`) and active credentials |
     | `KITEON_LIVE_PASEO=1` | `packages/bridges/paseo/test/paseo-bridge.test.ts` | Requires a live running local Paseo daemon (`ws://127.0.0.1:6767/ws`) |
3. **Behavioral UI & Integration Tests (Simulator / Headless First)**:
   - Verify real user journeys and state transitions through deterministic state and log assertions — never rely on eyeballing screenshots to prove connection recovery or state-machine correctness.
   - Reserve physical-device testing for genuinely physical traits (touch gestures, battery/doze behavior, real cellular/Wi-Fi handoff).

---

## 2. Red-Green Bug Regression Law, Core Principles & Horizontal Scan

- **Evidence over inference & artifact parity**: Judge state transitions with deterministic logs/assertions (never visual guesswork), judge rendered UI with widget/visual assertions (mechanism-green does not guarantee user-visible correctness), and test release-only or CI-specific build paths on matching build artifacts rather than assuming debug passes imply release/CI parity.
- **One-shot batched verification (Plan → Test → Fix → Push)**: Plan test scope upfront and deliver cohesive, verified batches instead of fragmented trial-and-error pushes that churn CI and leave regressions behind.
- **Strong semantic assertions & zero silent skips**: Assert positive terminal states (e.g., loading dismissed + expected rows/widgets mounted) rather than weak fallback states. Treat skipped or environment-blocked tests as blockers until resolved or explicitly tracked.
- **Every bug fix requires a failing-before / passing-after behavioral regression test** that reproduces the user-visible defect permanently so the same defect class cannot escape twice.
- **Horizontal scan**: Whenever fixing a bug in one call site or handler, scan sibling call sites across the module/monorepo for the same defect class before declaring the fix complete.
- **Workflow & tooling parity rule**: Any edit to `.github/workflows/*.yml`, `tools/*`, or git hooks must be executed verbatim locally (including exact output paths and cross-shell environment isolation) before pushing, and verified against a 100% green remote CI run (`gh run watch`) before closing the task.

---

## 3. Visual & Responsive Baseline Gate (Mobile & Desktop UI)

- Light mode is the primary design baseline; dark mode follows system preference and must remain legible and contrast-safe.
- Every user-visible UI change must verify both responsive classes across the `600dp` breakpoint:
  - Narrow single-pane layout (`< 600dp`)
  - Wide dual-pane layout (`>= 600dp`)
- Visual baseline screenshots committed under approved golden directories must be generated strictly from **synthetic demo fixtures** — never real user sessions or real workspaces.

### 3.1 Soft Keyboard (IME) & Multi-Pane Stability Rules

Widget tests decouple `TestTextInput` from `viewInsets`, so naïve single-frame `viewInsets` checks cannot catch real-device keyboard oscillation loops or missed IME-dismiss restoration. Any responsive layout or composer change that reacts to soft-keyboard insets must follow four rules:

1. **Stable input subtree across IME transitions**: Never switch the parent widget type or key wrapping an active `TextField` / `EditableText` (for example, `Stack` ↔ `Column`) based on `viewInsets` or viewport height thresholds. Unmounting `EditableText` mid-animation sends `TextInput.clearClient` / `hide` to the OS, collapsing the IME and causing an infinite open/close flicker loop on real devices. Keep the input dock in a structurally fixed slot and vary only sibling content panes.
2. **Read real `viewInsets` above `Scaffold`**: With `resizeToAvoidBottomInset: true` (Flutter's default), `Scaffold` strips `MediaQuery.viewInsets.bottom` to `0.0` before building its `body`. Read system IME insets above `Scaffold` (or from `FlutterView`) and pass them down explicitly; always test both a compact wide viewport (e.g., `760×820`) and a taller wide viewport (e.g., `800×900+`, where body height stays spacious even with a `320dp` IME) so height-based fallbacks cannot mask dead `viewInsets` logic.
3. **Assert IME animation continuity and full `0 → open → 0` lifecycle**:
   - Step `viewInsets.bottom` incrementally across any layout threshold (e.g., `0 → 24 → 64 → 180 → 320`).
   - Assert `identical(editableAfter, editableBefore)` (same `EditableTextState` instance), retained focus, and zero spurious `TextInput.hide` / `TextInput.clearClient` calls in `tester.testTextInput.log`.
   - Always close the loop back to `viewInsets = FakeViewPadding.zero` and assert that temporary IME-avoidance layouts (such as isolated multi-pane rows) automatically restore the full grid without tapping manual collapse buttons.
4. **Guard composer-launched modals**: Opening in-composer modals or pickers (Mode, Model, Add menu, photo picker, image annotator) intentionally dismisses the soft keyboard temporarily; test that closing those modals preserves the expanded composer instead of triggering IME-dismiss auto-collapse.

---

## 4. Security, Privacy & License Gates

- `tools/privacy-guard.py` runs automatically on every `pre-commit` (staged delta + git identity check) and `pre-push` (`--range` verification).
- Every release candidate must pass a full dependency license check confirming verbatim Apache-2.0 root `LICENSE` and zero copyleft-propagating GPL/AGPL transitive dependencies (narrow non-propagating exceptions must be pinned and documented in `THIRD-PARTY-NOTICES.md`).
- Batch planning, verification, and commits cleanly per task slice rather than leaving fragmented `wip` commits on `main`.

---

## 5. Sequential Batch Adversarial Review Gate

- Within a phase, batches execute sequentially (Batch N must close cleanly before Batch N+1 begins).
- Once Batch N's implementation and automated tests pass, run an independent read-only adversarial review covering security/cryptography boundaries, concurrency & state-machine races, protocol drift, cross-platform (Windows) edge cases, and license/privacy hygiene.
- The primary implementer independently verifies each reported finding, rejects false positives with concrete reasoning, fixes every verified issue with behavioral regression tests + horizontal call-site scans, and re-runs the full batch test suite before committing and moving to Batch N+1.
