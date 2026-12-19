#!/usr/bin/env python3
"""Kiteon repository structural hygiene & zero-dependency coverage gate.

Subcommands:
  --check-file-sizes      Scan tracked source files and warn on oversized files.
  --check-lcov <file>     Parse & summarize one or more LCOV files and enforce an optional floor.
  --run-node-coverage     Run Node 22 built-in V8 coverage across all workspaces and summarize.
"""

from __future__ import annotations

import argparse
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Dict, Iterable, List, Optional, Sequence, Tuple

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

DEFAULT_WARN_LINES = 1500
DEFAULT_EXCLUDE_RE = r"(?:^|/)(?:test|tests|dist/test|node_modules|build|\.dart_tool)/|\.g\.dart$"

NODE_WORKSPACES: Tuple[Tuple[str, str], ...] = (
    ("@kiteon/protocol", "packages/protocol"),
    ("@kiteon/adapter-sdk", "packages/adapter-sdk"),
    ("@kiteon/bridge-sdk", "packages/bridge-sdk"),
    ("@kiteon/adapter-zcode", "packages/adapters/zcode-acp"),
    ("@kiteon/relay", "packages/relay"),
    ("@kiteon/daemon", "packages/daemon"),
    ("@kiteon/bridge-paseo", "packages/bridges/paseo"),
    ("@kiteon/bridge-opencode", "packages/bridges/opencode"),
    ("@kiteon/bridge-qwen", "packages/bridges/qwen"),
    ("@kiteon/bridge-orca", "packages/bridges/orca"),
)

SOURCE_ROOTS: Tuple[str, ...] = (
    "packages",
    "apps/mobile/lib",
    "apps/mobile/packages/kiteon_client/lib",
)

SOURCE_EXTENSIONS = frozenset({".ts", ".js", ".mjs", ".cjs", ".dart"})
IGNORED_DIR_PARTS = frozenset({"dist", "node_modules", "test", "tests", "build", ".dart_tool", ".git"})


def _normalize_rel_path(raw: str, repo_root: pathlib.Path) -> str:
    norm = raw.strip().replace("\\", "/")
    root_str = str(repo_root.resolve()).replace("\\", "/").rstrip("/")
    if norm.lower().startswith(root_str.lower() + "/"):
        norm = norm[len(root_str) + 1 :]
    if norm.startswith("./"):
        norm = norm[2:]
    return norm


def _append_step_summary(markdown: str) -> None:
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY", "").strip()
    if not summary_path:
        return
    try:
        with open(summary_path, "a", encoding="utf-8") as fh:
            fh.write(markdown.rstrip() + "\n\n")
    except OSError:
        pass


def scan_source_file_sizes(repo_root: pathlib.Path, warn_lines: int = DEFAULT_WARN_LINES) -> Tuple[int, List[Tuple[int, str]]]:
    """Return (total_source_files, sorted [(lines, rel_path), ...] exceeding warn_lines)."""
    total = 0
    oversized: List[Tuple[int, str]] = []
    for rel_root in SOURCE_ROOTS:
        root_dir = repo_root / rel_root
        if not root_dir.exists():
            continue
        for dirpath, dirnames, filenames in os.walk(root_dir):
            dirnames[:] = sorted(d for d in dirnames if d not in IGNORED_DIR_PARTS)
            for fname in sorted(filenames):
                ext = pathlib.Path(fname).suffix.lower()
                if ext not in SOURCE_EXTENSIONS:
                    continue
                full_path = pathlib.Path(dirpath) / fname
                rel = full_path.relative_to(repo_root).as_posix()
                # Under packages/, inspect only src/ trees (not test helpers or config files)
                if rel.startswith("packages/") and "/src/" not in rel:
                    continue
                total += 1
                try:
                    with full_path.open("r", encoding="utf-8", errors="replace") as fh:
                        line_count = sum(1 for _ in fh)
                except OSError:
                    continue
                if line_count > warn_lines:
                    oversized.append((line_count, rel))
    oversized.sort(key=lambda item: (-item[0], item[1]))
    return total, oversized


def run_file_size_check(repo_root: pathlib.Path, warn_lines: int, strict: bool) -> int:
    total, oversized = scan_source_file_sizes(repo_root, warn_lines=warn_lines)
    in_gha = os.environ.get("GITHUB_ACTIONS", "").lower() == "true"

    print(f"[hygiene] Scanned {total} source file(s) (warning threshold: {warn_lines} lines).")
    if not oversized:
        print(f"[hygiene] OK: 0 source files exceed {warn_lines} lines.")
        return 0

    print(f"[hygiene] WARNING: {len(oversized)} source file(s) exceed {warn_lines} lines:")
    summary_lines = [
        f"### Source File Size Check (>{warn_lines} lines)",
        "",
        "| Lines | File |",
        "| ---: | :--- |",
    ]
    for lines, rel in oversized:
        print(f"  {lines:>6}  {rel}")
        summary_lines.append(f"| {lines} | `{rel}` |")
        if in_gha:
            level = "error" if strict else "warning"
            print(f"::{level} file={rel},line=1::Source file has {lines} lines (threshold: {warn_lines}).")

    _append_step_summary("\n".join(summary_lines))
    if strict:
        print(f"[hygiene] FAILED (--strict): {len(oversized)} file(s) exceed {warn_lines} lines.", file=sys.stderr)
        return 1
    print("[hygiene] Non-blocking warning mode: exiting 0.")
    return 0


def parse_lcov_files(
    lcov_paths: Sequence[pathlib.Path],
    repo_root: pathlib.Path,
    include_regex: Optional[str] = None,
    exclude_regex: Optional[str] = DEFAULT_EXCLUDE_RE,
) -> Dict[str, Dict[int, int]]:
    """Parse one or more LCOV files and merge hit counts per (rel_path, line_no)."""
    include_re = re.compile(include_regex) if include_regex else None
    exclude_re = re.compile(exclude_regex) if exclude_regex else None

    merged: Dict[str, Dict[int, int]] = {}
    for lcov_path in lcov_paths:
        text = lcov_path.read_text(encoding="utf-8", errors="replace")
        current_file: Optional[str] = None
        for raw_line in text.splitlines():
            line = raw_line.strip()
            if line.startswith("SF:"):
                rel = _normalize_rel_path(line[3:], repo_root)
                if include_re and not include_re.search(rel):
                    current_file = None
                elif exclude_re and exclude_re.search(rel):
                    current_file = None
                else:
                    current_file = rel
                    merged.setdefault(current_file, {})
            elif line == "end_of_record":
                current_file = None
            elif current_file is not None and line.startswith("DA:"):
                parts = line[3:].split(",")
                if len(parts) >= 2:
                    try:
                        line_no = int(parts[0])
                        hits = int(parts[1])
                    except ValueError:
                        continue
                    prev = merged[current_file].get(line_no, 0)
                    merged[current_file][line_no] = max(prev, hits)
    return merged


def _group_bucket(rel_path: str) -> str:
    parts = rel_path.split("/")
    if len(parts) >= 3 and parts[0] == "packages" and parts[1] in ("adapters", "bridges"):
        return "/".join(parts[:3])
    if len(parts) >= 2 and parts[0] == "packages":
        return "/".join(parts[:2])
    if len(parts) >= 4 and parts[0] == "apps" and parts[1] == "mobile" and parts[2] == "lib":
        return f"apps/mobile/lib/{parts[3]}"
    if len(parts) >= 2:
        return "/".join(parts[:2])
    return rel_path


def summarize_and_check_lcov(
    lcov_paths: Sequence[pathlib.Path],
    repo_root: pathlib.Path,
    label: str,
    min_line_pct: float = 0.0,
    include_regex: Optional[str] = None,
    exclude_regex: Optional[str] = DEFAULT_EXCLUDE_RE,
) -> int:
    missing = [str(p) for p in lcov_paths if not p.is_file()]
    if missing:
        print(f"[coverage] ERROR ({label}): LCOV file not found: {', '.join(missing)}", file=sys.stderr)
        return 1

    merged = parse_lcov_files(
        lcov_paths,
        repo_root=repo_root,
        include_regex=include_regex,
        exclude_regex=exclude_regex,
    )
    total_found = 0
    total_hit = 0
    buckets: Dict[str, List[int]] = {}
    for rel, lines_map in merged.items():
        found = len(lines_map)
        hit = sum(1 for c in lines_map.values() if c > 0)
        if found == 0:
            continue
        total_found += found
        total_hit += hit
        b = _group_bucket(rel)
        entry = buckets.setdefault(b, [0, 0])
        entry[0] += hit
        entry[1] += found

    if total_found == 0:
        print(f"[coverage] ERROR ({label}): 0 executable lines matched in LCOV input.", file=sys.stderr)
        return 1

    pct = (total_hit / total_found) * 100.0
    print(f"[coverage] {label}: {total_hit}/{total_found} lines ({pct:.2f}%), floor: {min_line_pct:.1f}%")
    summary_lines = [
        f"### Coverage Summary — {label}",
        "",
        f"**Total line coverage**: `{pct:.2f}%` ({total_hit}/{total_found} lines; floor `{min_line_pct:.1f}%`)",
        "",
        "| Module | Hit / Found | Line % |",
        "| :--- | ---: | ---: |",
    ]
    for bucket in sorted(buckets):
        bhit, bfound = buckets[bucket]
        bpct = (bhit / bfound) * 100.0 if bfound else 0.0
        print(f"  {bucket:<32} {bhit:>6}/{bfound:<6} ({bpct:5.1f}%)")
        summary_lines.append(f"| `{bucket}` | {bhit}/{bfound} | {bpct:.1f}% |")

    _append_step_summary("\n".join(summary_lines))
    if pct + 1e-9 < min_line_pct:
        print(
            f"[coverage] FAILED ({label}): line coverage {pct:.2f}% is below minimum floor {min_line_pct:.1f}%.",
            file=sys.stderr,
        )
        return 1
    print(f"[coverage] OK ({label}): {pct:.2f}% >= {min_line_pct:.1f}%.")
    return 0


def run_node_coverage(repo_root: pathlib.Path, min_line_pct: float, output_lcov: Optional[pathlib.Path]) -> int:
    node_bin = shutil.which("node")
    if not node_bin:
        print("[coverage] ERROR: node executable not found in PATH.", file=sys.stderr)
        return 1

    lcov_files: List[pathlib.Path] = []
    with tempfile.TemporaryDirectory(prefix="kiteon-node-cov-") as tmp_dir_str:
        tmp_dir = pathlib.Path(tmp_dir_str)
        for ws_name, rel_ws in NODE_WORKSPACES:
            ws_dir = repo_root / rel_ws
            test_dir = ws_dir / "dist" / "test"
            test_files = sorted(test_dir.glob("*.test.js")) if test_dir.is_dir() else []
            if not test_files:
                print(f"[coverage] ERROR: no built test files under {rel_ws}/dist/test (run npm run build first).", file=sys.stderr)
                return 1
            safe_name = ws_name.replace("@", "").replace("/", "_")
            lcov_out = tmp_dir / f"{safe_name}.lcov"
            rel_tests = [p.relative_to(ws_dir).as_posix() for p in test_files]
            cmd = [
                node_bin,
                "--test",
                "--experimental-test-coverage",
                "--test-reporter=lcov",
                f"--test-reporter-destination={lcov_out}",
                "--test-reporter=spec",
                "--test-reporter-destination=stdout",
                *rel_tests,
            ]
            print(f"[coverage] Running Node coverage for {ws_name} ({len(rel_tests)} test file(s))...")
            proc = subprocess.run(cmd, cwd=str(ws_dir), check=False)
            if proc.returncode != 0:
                print(f"[coverage] ERROR: Node tests failed in {ws_name} (exit {proc.returncode}).", file=sys.stderr)
                return proc.returncode
            if not lcov_out.is_file():
                print(f"[coverage] ERROR: LCOV file was not written for {ws_name}.", file=sys.stderr)
                return 1
            # Rewrite relative SF paths (relative to ws_dir) to repo-root relative paths.
            rewritten_lines: List[str] = []
            for raw in lcov_out.read_text(encoding="utf-8", errors="replace").splitlines():
                if raw.startswith("SF:"):
                    sf_raw = raw[3:].strip()
                    sf_path = pathlib.Path(sf_raw)
                    if not sf_path.is_absolute():
                        sf_path = (ws_dir / sf_path).resolve()
                    rewritten_lines.append("SF:" + _normalize_rel_path(str(sf_path), repo_root))
                else:
                    rewritten_lines.append(raw)
            lcov_out.write_text("\n".join(rewritten_lines) + "\n", encoding="utf-8")
            lcov_files.append(lcov_out)

        if output_lcov is not None:
            output_lcov.parent.mkdir(parents=True, exist_ok=True)
            combined = "".join(p.read_text(encoding="utf-8") for p in lcov_files)
            output_lcov.write_text(combined, encoding="utf-8")

        return summarize_and_check_lcov(
            lcov_files,
            repo_root=repo_root,
            label="Node Workspaces",
            min_line_pct=min_line_pct,
            include_regex=r"^packages/(?:[^/]+|adapters/[^/]+|bridges/[^/]+)/dist/src/",
            exclude_regex=r"(?:^|/)(?:node_modules|dist/test)/",
        )


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Kiteon structural hygiene & coverage gate.")
    parser.add_argument("--root", type=pathlib.Path, default=REPO_ROOT, help="Repository root directory.")
    parser.add_argument("--check-file-sizes", action="store_true", help="Warn on oversized source files.")
    parser.add_argument("--warn-lines", type=int, default=DEFAULT_WARN_LINES, help="Line warning threshold (default: 1500).")
    parser.add_argument("--strict", action="store_true", help="Fail non-zero when oversized files exist.")
    parser.add_argument("--check-lcov", type=pathlib.Path, action="append", default=[], help="LCOV file(s) to summarize and check.")
    parser.add_argument("--run-node-coverage", action="store_true", help="Run Node 22 native coverage across all workspaces.")
    parser.add_argument("--output-lcov", type=pathlib.Path, default=None, help="Optional output path for merged Node LCOV.")
    parser.add_argument("--label", default="Coverage", help="Human-readable label for LCOV summary.")
    parser.add_argument("--min-line-pct", type=float, default=0.0, help="Minimum overall line coverage percent.")
    parser.add_argument("--include-regex", default=None, help="Optional regex restricting LCOV source paths.")
    parser.add_argument("--exclude-regex", default=DEFAULT_EXCLUDE_RE, help="Regex excluding LCOV source paths.")
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_arg_parser().parse_args(argv)
    root = args.root.resolve()
    ran = False
    rc = 0

    if args.check_file_sizes:
        ran = True
        rc = max(rc, run_file_size_check(root, warn_lines=args.warn_lines, strict=args.strict))
    if args.run_node_coverage:
        ran = True
        rc = max(rc, run_node_coverage(root, min_line_pct=args.min_line_pct, output_lcov=args.output_lcov))
    if args.check_lcov:
        ran = True
        rc = max(
            rc,
            summarize_and_check_lcov(
                args.check_lcov,
                repo_root=root,
                label=args.label,
                min_line_pct=args.min_line_pct,
                include_regex=args.include_regex,
                exclude_regex=args.exclude_regex,
            ),
        )

    if not ran:
        print("Specify at least one action: --check-file-sizes, --check-lcov, or --run-node-coverage.", file=sys.stderr)
        return 2
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
