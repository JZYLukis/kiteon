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
#   bash tools/quality_gate.sh --with-android-compile

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

SKIP_MOBILE=0
CHECK_GIT_IDENTITY=1
WITH_ANDROID_COMPILE=0

for arg in "$@"; do
  case "$arg" in
    --skip-mobile)
      SKIP_MOBILE=1
      ;;
    --skip-git-identity)
      CHECK_GIT_IDENTITY=0
      ;;
    --with-android-compile)
      WITH_ANDROID_COMPILE=1
      ;;
    -h|--help)
      sed -n '2,15p' "${BASH_SOURCE[0]}"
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

run_bundle_smoke_py() {
  # Under WSL on a mounted Windows drive (/mnt/g/...) where npm/node are
  # Windows binaries, run Windows python.exe so node.exe is visible on PATH.
  local npm_bin
  npm_bin="$(command -v npm 2>/dev/null || true)"
  if [ -n "$npm_bin" ] && is_wsl_mounted_win_tool "$npm_bin" && command -v python.exe >/dev/null 2>&1; then
    run_win_or_native_in "$REPO_ROOT" python -I tools/test_build_daemon_bundle.py
    return $?
  fi
  "$PY" -I tools/test_build_daemon_bundle.py
}

run_android_debug_compile_check() {
  run_flutter_in apps/mobile build apk --debug --target-platform android-arm64 || return $?
  if [ ! -f "apps/mobile/build/app/outputs/flutter-apk/app-debug.apk" ]; then
    echo "[quality-gate] ERROR: Expected apps/mobile/build/app/outputs/flutter-apk/app-debug.apk not found." >&2
    return 1
  fi
  echo "[quality-gate] Verified debug APK output: apps/mobile/build/app/outputs/flutter-apk/app-debug.apk"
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
    "check_repo_hygiene.py",
    "license-audit.py",
    "privacy-guard.py",
    "test_build_daemon_bundle.py",
    "test_build_release_apks.py",
    "test_check_repo_hygiene.py",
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
  "$PY" -I tools/test_license_audit.py && "$PY" -I tools/test_build_release_apks.py && "$PY" -I tools/test_check_repo_hygiene.py
}

run_node_coverage_py() {
  local npm_bin
  npm_bin="$(command -v npm 2>/dev/null || true)"
  if [ -n "$npm_bin" ] && is_wsl_mounted_win_tool "$npm_bin" && command -v python.exe >/dev/null 2>&1; then
    run_win_or_native_in "$REPO_ROOT" python -I tools/check_repo_hygiene.py --run-node-coverage --min-line-pct 75
    return $?
  fi
  "$PY" -I tools/check_repo_hygiene.py --run-node-coverage --min-line-pct 75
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

# 2. Dependency License Audit, Hygiene & Release Tool Tests
run_step "License audit, hygiene & release tool unit tests" run_release_tool_tests
run_step "Source file size hygiene check (warning)" "$PY" -I tools/check_repo_hygiene.py --check-file-sizes
if [ "$SKIP_MOBILE" -eq 1 ]; then
  run_step "Dependency license audit (Node + Android Gradle)" "$PY" -I tools/license-audit.py --skip-dart
else
  run_step "Full dependency license audit (Node + Dart/Flutter + Android Gradle)" "$PY" -I tools/license-audit.py
fi

# 3. Node Workspaces (protocol, adapter-sdk, bridge-sdk, adapter-zcode, relay, daemon, bridge-paseo, bridge-opencode, bridge-qwen, bridge-orca)
run_step "Node workspaces lint (Biome)" run_npm run lint
run_step "Node workspaces build & typecheck" run_npm run typecheck
run_step "Node workspaces tests & coverage floor" run_node_coverage_py
run_step "Portable desktop daemon bundle build & smoke tests" run_bundle_smoke_py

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
    if [ -n "${FLUTTER_TEST_JOBS:-}" ]; then
      run_step "Flutter mobile tests with coverage (-j ${FLUTTER_TEST_JOBS})" run_flutter_in apps/mobile test --coverage -j "${FLUTTER_TEST_JOBS}"
    else
      run_step "Flutter mobile unit, behavioral, property & visual/theme baseline tests (with coverage)" run_flutter_in apps/mobile test --coverage
    fi
    run_step "Flutter mobile coverage floor check" "$PY" -I tools/check_repo_hygiene.py --check-lcov apps/mobile/coverage/lcov.info --label "Flutter Mobile" --min-line-pct 75
    if [ "$WITH_ANDROID_COMPILE" -eq 1 ]; then
      run_step "Android debug compile check (CI parity)" run_android_debug_compile_check
    fi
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
