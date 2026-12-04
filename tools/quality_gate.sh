#!/usr/bin/env bash
# Kiteon unified pre-release & CI quality gate.
#
# Runs:
#   1. Privacy guard unit tests + full repository privacy audit
#   2. License audit unit tests + full dependency license audit (Node, Dart/Flutter, Android Gradle)
#   3. Node workspace build, typecheck, and unit/integration tests
#   4. Dart kiteon_client static analysis & tests
#   5. Flutter mobile static analysis & behavioral/visual/theme baseline tests
#
# Usage:
#   bash tools/quality_gate.sh
#   bash tools/quality_gate.sh --skip-mobile
#   bash tools/quality_gate.sh --skip-git-identity

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

SKIP_MOBILE=0
CHECK_GIT_IDENTITY=1

for arg in "$@"; do
  case "$arg" in
    --skip-mobile)
      SKIP_MOBILE=1
      ;;
    --skip-git-identity)
      CHECK_GIT_IDENTITY=0
      ;;
    -h|--help)
      sed -n '2,14p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "[quality-gate] Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

PY=""
for cand in python3 python; do
  if command -v "$cand" >/dev/null 2>&1; then
    if "$cand" -I -c "import sys; raise SystemExit(0 if sys.version_info[0] >= 3 else 1)" >/dev/null 2>&1; then
      PY="$cand"
      break
    fi
  fi
done
if [ -z "$PY" ]; then
  echo "[quality-gate] ERROR: working Python 3 interpreter not found in PATH." >&2
  exit 1
fi

if ! command -v npm >/dev/null 2>&1; then
  echo "[quality-gate] ERROR: npm not found in PATH." >&2
  exit 1
fi

is_wsl_mounted_win_tool() {
  local tool_path="$1"
  case "$tool_path" in
    /mnt/[a-zA-Z]/*)
      command -v cmd.exe >/dev/null 2>&1
      return $?
      ;;
  esac
  return 1
}

run_win_or_native_in() {
  local dir="$1"
  local tool="$2"
  shift 2
  local tool_bin abs_dir
  tool_bin="$(command -v "$tool" 2>/dev/null || true)"
  if [ -n "$tool_bin" ] && is_wsl_mounted_win_tool "$tool_bin"; then
    abs_dir="$(cd "$dir" && pwd -P)"
    case "$abs_dir" in
      /mnt/[a-zA-Z]/*)
        (cd "$dir" && cmd.exe /c "$tool" "$@")
        return $?
        ;;
      *)
        echo "[quality-gate] ERROR: Windows $tool ($tool_bin) cannot run inside WSL UNC path ($abs_dir). Install Linux $tool in WSL or place the repo on a Windows drive." >&2
        return 1
        ;;
    esac
  fi
  (cd "$dir" && "$tool" "$@")
}

run_npm() {
  run_win_or_native_in "$REPO_ROOT" npm "$@"
}

run_dart_in() {
  local dir="$1"
  shift
  run_win_or_native_in "$dir" dart "$@"
}

run_flutter_in() {
  local dir="$1"
  shift
  run_win_or_native_in "$dir" flutter "$@"
}

STEP_NAMES=()
STEP_STATUS=()
STEP_SECONDS=()
FAILURES=0

run_step() {
  local label="$1"
  shift
  local start_ts end_ts elapsed rc
  start_ts="$(date +%s)"
  echo ""
  echo "======================================================================"
  echo "[quality-gate] STEP: $label"
  echo "======================================================================"
  "$@"
  rc=$?
  end_ts="$(date +%s)"
  elapsed=$((end_ts - start_ts))
  STEP_NAMES+=("$label")
  STEP_SECONDS+=("${elapsed}s")
  if [ "$rc" -eq 0 ]; then
    STEP_STATUS+=("PASS")
    echo "[quality-gate] PASS: $label (${elapsed}s)"
  else
    STEP_STATUS+=("FAIL (exit $rc)")
    FAILURES=$((FAILURES + 1))
    echo "[quality-gate] FAIL: $label (exit $rc, ${elapsed}s)" >&2
  fi
}

check_tools_python_allowlist() {
  "$PY" -I -c '
import pathlib, sys
allowed = {
    "build_daemon_bundle.py",
    "build_release_apks.py",
    "license-audit.py",
    "privacy-guard.py",
    "test_build_daemon_bundle.py",
    "test_build_release_apks.py",
    "test_license_audit.py",
    "test_privacy_guard.py",
}
stdlib = getattr(sys, "stdlib_module_names", frozenset())
for p in sorted(pathlib.Path("tools").glob("*.py")):
    if p.stem in stdlib or p.name not in allowed:
        raise SystemExit(f"[quality-gate] BLOCKED: unexpected/shadowing Python file in tools/: {p}")
'
}

run_release_tool_tests() {
  "$PY" -I tools/test_license_audit.py && "$PY" -I tools/test_build_release_apks.py
}

# 1. Privacy Guard & Python Isolation (both committed HEAD and current working tree)
run_step "Tools Python stdlib-shadowing & allowlist check" check_tools_python_allowlist
run_step "Privacy guard unit tests" "$PY" -I tools/test_privacy_guard.py
if [ "$CHECK_GIT_IDENTITY" -eq 1 ]; then
  run_step "Full repository privacy & git-identity audit (HEAD)" "$PY" -I tools/privacy-guard.py --full --check-git-identity
else
  run_step "Full repository privacy audit (HEAD)" "$PY" -I tools/privacy-guard.py --full
fi
run_step "Working-tree privacy audit (uncommitted & untracked files)" "$PY" -I tools/privacy-guard.py --worktree

# 2. Dependency License Audit & Release Tool Tests
run_step "License audit & release tool unit tests" run_release_tool_tests
if [ "$SKIP_MOBILE" -eq 1 ]; then
  run_step "Dependency license audit (Node + Android Gradle)" "$PY" -I tools/license-audit.py --skip-dart
else
  run_step "Full dependency license audit (Node + Dart/Flutter + Android Gradle)" "$PY" -I tools/license-audit.py
fi

# 3. Node Workspaces (protocol, adapter-sdk, adapter-zcode, relay, daemon, bridge-paseo, bridge-opencode, bridge-qwen)
run_step "Node workspaces build & typecheck" run_npm run typecheck
run_step "Node workspaces unit & integration tests" run_npm run test
run_step "Portable desktop daemon bundle build & smoke tests" "$PY" -I tools/test_build_daemon_bundle.py

# 4. Dart & Flutter Mobile (static analysis, unit, behavioral, WCAG contrast & 600dp responsive tests)
if [ "$SKIP_MOBILE" -eq 0 ]; then
  if ! command -v dart >/dev/null 2>&1; then
    echo "[quality-gate] ERROR: dart not found in PATH (pass --skip-mobile to run Node-only checks)." >&2
    FAILURES=$((FAILURES + 1))
    STEP_NAMES+=("Dart SDK availability")
    STEP_STATUS+=("FAIL")
    STEP_SECONDS+=("0s")
  else
    run_step "Dart kiteon_client analyze" run_dart_in apps/mobile/packages/kiteon_client analyze --fatal-infos
    run_step "Dart kiteon_client tests" run_dart_in apps/mobile/packages/kiteon_client test
  fi

  if ! command -v flutter >/dev/null 2>&1; then
    echo "[quality-gate] ERROR: flutter not found in PATH (pass --skip-mobile to run Node-only checks)." >&2
    FAILURES=$((FAILURES + 1))
    STEP_NAMES+=("Flutter SDK availability")
    STEP_STATUS+=("FAIL")
    STEP_SECONDS+=("0s")
  else
    run_step "Flutter mobile analyze" run_flutter_in apps/mobile analyze
    run_step "Flutter mobile unit, behavioral & visual/theme baseline tests" run_flutter_in apps/mobile test
  fi
fi

echo ""
echo "======================================================================"
echo "KITEON QUALITY GATE SUMMARY"
echo "======================================================================"
for i in "${!STEP_NAMES[@]}"; do
  printf "  %-16s | %-5s | %s\n" "${STEP_STATUS[$i]}" "${STEP_SECONDS[$i]}" "${STEP_NAMES[$i]}"
done
echo "======================================================================"

if [ "$FAILURES" -gt 0 ]; then
  echo "[quality-gate] FAILED ($FAILURES step(s) failed)." >&2
  exit 1
fi

echo "[quality-gate] ALL CHECKS PASSED."
exit 0
