#!/usr/bin/env python3
"""Kiteon privacy & hygiene guard (generic rules + gitignored local patterns).

Design principles:
  1. Zero personal strings hardcoded in tracked source code.
  2. Built-in generic regex rules catch tokens, private keys, personal emails,
     local user home paths, real session IDs, and oversized/raw artifacts.
  3. Optional machine-specific exact/regex rules are loaded at runtime from
     gitignored `.privacy-local-patterns.txt` and `~/.kiteon-privacy-local.txt`.
  4. Hardened git invocation (`-c core.quotepath=false`, `--no-renames`,
     loud failure on non-zero git exit).

Usage:
  python tools/privacy-guard.py --staged [--check-git-identity]
  python tools/privacy-guard.py --range <base_ref>
  python tools/privacy-guard.py --new-ref <sha>
  python tools/privacy-guard.py --full
  python tools/privacy-guard.py --check-git-identity
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Iterable, List, Optional, Sequence, Tuple

MAX_STAGED_BYTES = 2 * 1024 * 1024  # 2 MiB

PERSONAL_EMAIL_RE = re.compile(
    r"[A-Za-z0-9._%+-]+@(?:163|126|yeah|qq|foxmail|gmail|googlemail|outlook|hotmail|live|msn|icloud|me|mac|sina|sohu|yahoo|proton|protonmail|pm|aliyun|yandex)\.(?:com|net|cn|me|org|ru)\b",
    re.IGNORECASE,
)

GENERIC_PATTERNS: Tuple[Tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"\b(?:DESKTOP|LAPTOP)-[A-Z0-9]{6,}\b"), "Windows hostname"),
    (PERSONAL_EMAIL_RE, "personal email address"),
    (
        re.compile(r"[A-Za-z]:\\+Users\\+(?!<|user\b|username\b|name\b|your)[A-Za-z0-9._-]+"),
        "Windows user home path",
    ),
    (
        re.compile(r"(?<![A-Za-z0-9_])[/]Users/(?!<|user\b|username\b|name\b|your)[A-Za-z0-9._-]+"),
        "macOS user home path",
    ),
    (
        re.compile(r"(?<![A-Za-z0-9_])[/]home/(?!<|user\b|username\b|name\b|your)[A-Za-z0-9._-]+"),
        "Linux user home path",
    ),
    (re.compile(r"(?<!\d)1[3-9]\d{9}(?!\d)"), "mobile phone number"),
    (re.compile(r"\bsess_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", re.I), "live session UUID"),
    (re.compile(r"\bimage-[0-9a-f]{20,}\b", re.I), "attachment hash"),
    (
        re.compile(
            r"(?:storePassword|keyPassword)\s*=\s*(?!keystoreProperties\.getProperty\(|System\.getenv\(|providers\.environmentVariable\()(?![<])\S+|\"(?:client_secret|api_key)\"\s*:\s*\"[^\"<][^\"\s]*\""
        ),
        "credential assignment",
    ),
    (re.compile(r"-----BEGIN [A-Z ]+PRIVATE KEY-----"), "private key block"),
    (
        re.compile(r"\b(?:ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"),
        "GitHub token",
    ),
    (
        re.compile(r"\b(?:sk-[A-Za-z0-9_-]{16,}|AKIA[A-Z0-9]{16}|AIza[A-Za-z0-9_-]{20,})\b"),
        "cloud/API key",
    ),
)

IMAGE_EXTS = (".png", ".jpg", ".jpeg", ".webp", ".gif")
FORBIDDEN_EXTS = (".raw", ".pcap", ".pcapng", ".jks", ".keystore", ".p12", ".pfx", ".pem", ".key", ".der", ".crt", ".cer", ".env")
FORBIDDEN_BASENAMES = frozenset(
    {
        "key.properties",
        "local.properties",
        "google-services.json",
        "googleservice-info.plist",
        "agconnect-services.json",
        ".publish-plan.json",
        ".publish-permit.json",
        ".env",
    }
)
BINARY_SKIP_TEXT_EXTS = (
    IMAGE_EXTS
    + FORBIDDEN_EXTS
    + (".zip", ".ico", ".pdf", ".ttf", ".otf", ".woff2", ".jar", ".aar", ".so", ".dylib", ".wasm", ".bin")
)


def _is_forbidden_path(rel: str) -> bool:
    low = rel.lower()
    if low.endswith(FORBIDDEN_EXTS):
        return True
    name = low.rsplit("/", 1)[-1]
    if name in FORBIDDEN_BASENAMES:
        return True
    if name.startswith(".env.") and name != ".env.example":
        return True
    return False


def _looks_binary_text(text: str) -> bool:
    return "\x00" in text[:8192]

IMAGE_SILENT_PREFIXES = (
    "apps/mobile/assets/",
    "apps/mobile/android/app/src/main/res/",
    "apps/mobile/ios/Runner/Assets.xcassets/",
    "apps/mobile/test/goldens/",
    "apps/desktop/assets/",
    "docs/screenshots/",
)


def run_git(args: Sequence[str], cwd: Optional[Path] = None) -> str:
    result = subprocess.run(
        ["git", "-c", "core.quotepath=false", *args],
        cwd=str(cwd) if cwd else None,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if result.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


def repo_root(cwd: Optional[Path] = None) -> Path:
    return Path(run_git(["rev-parse", "--show-toplevel"], cwd=cwd).strip())


def load_local_patterns(paths: Iterable[Path]) -> Tuple[List[str], List[Tuple[re.Pattern[str], str]]]:
    exact_terms: List[str] = []
    regex_rules: List[Tuple[re.Pattern[str], str]] = []
    for path in paths:
        if not path.is_file():
            continue
        for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("EXACT:"):
                term = line[len("EXACT:") :].strip()
                if term:
                    exact_terms.append(term)
            elif line.startswith("REGEX:"):
                pattern = line[len("REGEX:") :].strip()
                if pattern:
                    regex_rules.append((re.compile(pattern, re.IGNORECASE), f"local regex ({path.name})"))
            else:
                exact_terms.append(line)
    return exact_terms, regex_rules


def default_local_pattern_paths(root: Path) -> List[Path]:
    return [
        root / ".privacy-local-patterns.txt",
        Path.home() / ".kiteon-privacy-local.txt",
    ]


def check_line(
    label: str,
    line: str,
    exact_terms: Sequence[str],
    regex_rules: Sequence[Tuple[re.Pattern[str], str]],
) -> Optional[str]:
    lower = line.lower()
    for term in exact_terms:
        if term.lower() in lower:
            return f"{label}: matched local sensitive pattern"
    for pat, desc in GENERIC_PATTERNS:
        m = pat.search(line)
        if m:
            snippet = m.group(0)
            if len(snippet) > 36:
                snippet = snippet[:33] + "..."
            return f"{label}: {desc} ({snippet})"
    for pat, desc in regex_rules:
        if pat.search(line):
            return f"{label}: matched {desc}"
    return None


def check_git_identity(cwd: Optional[Path] = None) -> List[str]:
    fails: List[str] = []
    try:
        email = run_git(["config", "user.email"], cwd=cwd).strip()
    except RuntimeError:
        email = ""
    if not email:
        fails.append("git config user.email is empty; configure a local GitHub noreply email.")
        return fails
    lower = email.lower()
    if PERSONAL_EMAIL_RE.search(email) or not lower.endswith("@users.noreply.github.com"):
        fails.append(
            f"git config user.email ({email}) must use a privacy-preserving @users.noreply.github.com address."
        )
    return fails


def _staged_blob_size(rel_path: str, cwd: Path) -> int:
    out = run_git(["cat-file", "-s", f":{rel_path}"], cwd=cwd).strip()
    return int(out)


def scan_staged(
    root: Path,
    exact_terms: Sequence[str],
    regex_rules: Sequence[Tuple[re.Pattern[str], str]],
) -> Tuple[List[str], List[str]]:
    fails: List[str] = []
    warns: List[str] = []

    diff_stat = run_git(["diff", "--cached", "--no-renames", "--numstat"], cwd=root)
    files: List[str] = []
    for row in diff_stat.splitlines():
        parts = row.split("\t")
        if len(parts) == 3:
            files.append(parts[2])

    added = set(
        run_git(["diff", "--cached", "--no-renames", "--diff-filter=A", "--name-only"], cwd=root).splitlines()
    )
    deleted = set(
        run_git(["diff", "--cached", "--no-renames", "--diff-filter=D", "--name-only"], cwd=root).splitlines()
    )

    for rel in files:
        if rel in deleted:
            continue
        path_hit = check_line(f"{rel}:path", rel, exact_terms, regex_rules)
        if path_hit:
            fails.append(path_hit)
        low = rel.lower()
        if _is_forbidden_path(rel):
            fails.append(f"{rel}: forbidden sensitive/raw artifact path")
            continue

        try:
            size = _staged_blob_size(rel, root)
            if size > MAX_STAGED_BYTES:
                fails.append(f"{rel}: staged file exceeds 2 MiB ({size} bytes)")
                continue
        except (RuntimeError, ValueError):
            pass

        if low.endswith(IMAGE_EXTS):
            if not rel.startswith(IMAGE_SILENT_PREFIXES):
                warns.append(
                    f"{rel}: staged image outside approved asset/golden prefixes — confirm synthetic/redacted"
                )
            continue

        if low.endswith(BINARY_SKIP_TEXT_EXTS):
            continue

        if rel in added:
            blob_text = run_git(["show", f":{rel}"], cwd=root)
            if _looks_binary_text(blob_text):
                continue
            lines = blob_text.splitlines()
        else:
            lines = [
                ln[1:]
                for ln in run_git(["diff", "--cached", "-U0", "--", rel], cwd=root).splitlines()
                if ln.startswith("+") and not ln.startswith("+++")
            ]

        for idx, line in enumerate(lines, 1):
            hit = check_line(f"{rel}:{idx}", line, exact_terms, regex_rules)
            if hit:
                fails.append(hit)

    return fails, warns


def scan_commits(
    root: Path,
    commits: Sequence[str],
    exact_terms: Sequence[str],
    regex_rules: Sequence[Tuple[re.Pattern[str], str]],
) -> List[str]:
    fails: List[str] = []
    for sha in commits:
        short_sha = sha[:8]
        meta_lines = run_git(["log", "-1", "--format=%an <%ae>%n%cn <%ce>%n%B", sha], cwd=root).splitlines()
        for idx, line in enumerate(meta_lines, 1):
            hit = check_line(f"{short_sha}:commit-meta:{idx}", line, exact_terms, regex_rules)
            if hit:
                fails.append(hit)
        # Also verify author/committer emails adhere to privacy-preserving noreply policy.
        emails = run_git(["log", "-1", "--format=%ae%n%ce", sha], cwd=root).splitlines()
        for email in emails:
            clean_email = email.strip().lower()
            if clean_email and not clean_email.endswith("@users.noreply.github.com"):
                fails.append(
                    f"{short_sha}:commit-meta: commit email ({email.strip()}) must use @users.noreply.github.com"
                )

        # Use `-m --first-parent` so merge commits resolving conflicts are never skipped!
        diff_stat = run_git(
            ["diff-tree", "-m", "--first-parent", "--root", "--no-commit-id", "--no-renames", "-r", "--numstat", sha],
            cwd=root,
        )
        files = [row.split("\t")[2] for row in diff_stat.splitlines() if len(row.split("\t")) == 3]
        deleted = set(
            run_git(
                [
                    "diff-tree",
                    "-m",
                    "--first-parent",
                    "--root",
                    "--no-commit-id",
                    "--no-renames",
                    "-r",
                    "--diff-filter=D",
                    "--name-only",
                    sha,
                ],
                cwd=root,
            ).splitlines()
        )
        for rel in files:
            if rel in deleted:
                continue
            path_hit = check_line(f"{short_sha}:{rel}:path", rel, exact_terms, regex_rules)
            if path_hit:
                fails.append(path_hit)
            low = rel.lower()
            if _is_forbidden_path(rel):
                fails.append(f"{short_sha}:{rel}: forbidden sensitive/raw artifact in push range")
                continue
            try:
                size = int(run_git(["cat-file", "-s", f"{sha}:{rel}"], cwd=root).strip())
                if size > MAX_STAGED_BYTES:
                    fails.append(f"{short_sha}:{rel}: file exceeds 2 MiB ({size} bytes)")
                    continue
            except (RuntimeError, ValueError):
                pass
            if low.endswith(BINARY_SKIP_TEXT_EXTS):
                continue
            patch_text = run_git(["show", "-m", "--first-parent", "--format=", "-U0", sha, "--", rel], cwd=root)
            if _looks_binary_text(patch_text):
                continue
            lines = [
                ln[1:]
                for ln in patch_text.splitlines()
                if ln.startswith("+") and not ln.startswith("+++")
            ]
            for idx, line in enumerate(lines, 1):
                hit = check_line(f"{short_sha}:{rel}:{idx}", line, exact_terms, regex_rules)
                if hit:
                    fails.append(hit)
    return fails


def scan_range(
    root: Path,
    range_spec: str,
    exact_terms: Sequence[str],
    regex_rules: Sequence[Tuple[re.Pattern[str], str]],
) -> List[str]:
    if ".." in range_spec:
        base_ref, head_ref = range_spec.split("..", 1)
        head_ref = head_ref or "HEAD"
    else:
        base_ref, head_ref = range_spec, "HEAD"

    commits = [
        sha.strip()
        for sha in run_git(["rev-list", "--reverse", f"{base_ref}..{head_ref}"], cwd=root).splitlines()
        if sha.strip()
    ]
    return scan_commits(root, commits, exact_terms, regex_rules)


def scan_new_ref(
    root: Path,
    local_sha: str,
    exact_terms: Sequence[str],
    regex_rules: Sequence[Tuple[re.Pattern[str], str]],
    remote_name: Optional[str] = None,
) -> List[str]:
    fails: List[str] = []
    # Inspect annotated tag objects (tagger email & tag message) before peeling to commits.
    try:
        obj_type = run_git(["cat-file", "-t", local_sha], cwd=root).strip()
    except RuntimeError:
        obj_type = ""
    if obj_type == "tag":
        tag_lines = run_git(["cat-file", "-p", local_sha], cwd=root).splitlines()
        for idx, line in enumerate(tag_lines, 1):
            hit = check_line(f"{local_sha[:8]}:tag:{idx}", line, exact_terms, regex_rules)
            if hit:
                fails.append(hit)
            if line.startswith("tagger "):
                m = re.search(r"<([^>]+)>", line)
                if m and not m.group(1).strip().lower().endswith("@users.noreply.github.com"):
                    fails.append(
                        f"{local_sha[:8]}:tag: tagger email ({m.group(1).strip()}) must use @users.noreply.github.com"
                    )

    exclude_arg = f"--remotes={remote_name}" if remote_name else "--remotes"
    commits = [
        sha.strip()
        for sha in run_git(["rev-list", "--reverse", local_sha, "--not", exclude_arg], cwd=root).splitlines()
        if sha.strip()
    ]
    fails.extend(scan_commits(root, commits, exact_terms, regex_rules))
    return fails


def scan_full(
    root: Path,
    exact_terms: Sequence[str],
    regex_rules: Sequence[Tuple[re.Pattern[str], str]],
) -> List[str]:
    fails: List[str] = []
    has_head = True
    try:
        run_git(["rev-parse", "--verify", "HEAD"], cwd=root)
    except RuntimeError:
        has_head = False

    if has_head:
        tracked_files = [
            rel
            for rel in run_git(["ls-tree", "-r", "--name-only", "HEAD"], cwd=root).splitlines()
            if rel.strip()
        ]
    else:
        tracked_files = [rel for rel in run_git(["ls-files"], cwd=root).splitlines() if rel.strip()]

    for rel in tracked_files:
        path_hit = check_line(f"{rel}:path", rel, exact_terms, regex_rules)
        if path_hit:
            fails.append(path_hit)
        low = rel.lower()
        if _is_forbidden_path(rel):
            fails.append(f"{rel}: forbidden sensitive/raw tracked file")
            continue
        if has_head:
            try:
                size = int(run_git(["cat-file", "-s", f"HEAD:{rel}"], cwd=root).strip())
                if size > MAX_STAGED_BYTES:
                    fails.append(f"{rel}: tracked file exceeds 2 MiB ({size} bytes)")
                    continue
            except (RuntimeError, ValueError):
                pass
        if low.endswith(BINARY_SKIP_TEXT_EXTS):
            continue
        if has_head:
            text = run_git(["show", f"HEAD:{rel}"], cwd=root)
        else:
            full_path = root / rel
            if not full_path.is_file():
                continue
            text = full_path.read_text(encoding="utf-8", errors="replace")
        if _looks_binary_text(text):
            continue
        for idx, line in enumerate(text.splitlines(), 1):
            hit = check_line(f"{rel}:{idx}", line, exact_terms, regex_rules)
            if hit:
                fails.append(hit)
    return fails


def scan_worktree(
    root: Path,
    exact_terms: Sequence[str],
    regex_rules: Sequence[Tuple[re.Pattern[str], str]],
) -> List[str]:
    """Scan all tracked and untracked non-ignored files directly in the working tree."""
    fails: List[str] = []
    candidates = [
        rel
        for rel in run_git(["ls-files", "--cached", "--others", "--exclude-standard"], cwd=root).splitlines()
        if rel.strip()
    ]
    seen: set[str] = set()
    for rel in candidates:
        if rel in seen:
            continue
        seen.add(rel)
        full_path = root / rel
        if not full_path.is_file() or full_path.is_symlink():
            continue
        path_hit = check_line(f"{rel}:path", rel, exact_terms, regex_rules)
        if path_hit:
            fails.append(path_hit)
        low = rel.lower()
        if _is_forbidden_path(rel):
            fails.append(f"{rel}: forbidden sensitive/raw working-tree file")
            continue
        try:
            size = full_path.stat().st_size
            if size > MAX_STAGED_BYTES:
                fails.append(f"{rel}: working-tree file exceeds 2 MiB ({size} bytes)")
                continue
        except OSError:
            continue
        if low.endswith(BINARY_SKIP_TEXT_EXTS):
            continue
        try:
            raw_bytes = full_path.read_bytes()
        except OSError:
            continue
        if b"\x00" in raw_bytes[:8192]:
            continue
        text = raw_bytes.decode("utf-8", errors="replace")
        for idx, line in enumerate(text.splitlines(), 1):
            hit = check_line(f"{rel}:{idx}", line, exact_terms, regex_rules)
            if hit:
                fails.append(hit)
    return fails


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Kiteon privacy & hygiene guard")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--staged", action="store_true", help="Scan staged git diff (default)")
    mode.add_argument("--range", metavar="BASE", help="Scan commits from BASE..HEAD")
    mode.add_argument("--new-ref", metavar="SHA", help="Scan all commits reachable from SHA not on the target remote")
    mode.add_argument("--full", action="store_true", help="Scan all tracked files in HEAD")
    mode.add_argument(
        "--worktree",
        action="store_true",
        help="Scan all tracked and untracked non-ignored files in the working tree",
    )
    parser.add_argument("--remote", metavar="NAME", default=None, help="Target remote name when using --new-ref")
    parser.add_argument("--check-git-identity", action="store_true", help="Verify git user.email is not personal")
    parser.add_argument("--local-patterns", action="append", default=[], help="Extra local pattern file path")
    args = parser.parse_args(argv)

    root = repo_root()
    pattern_paths = default_local_pattern_paths(root) + [Path(p) for p in args.local_patterns]
    exact_terms, regex_rules = load_local_patterns(pattern_paths)

    fails: List[str] = []
    warns: List[str] = []

    if args.check_git_identity:
        fails.extend(check_git_identity(root))

    if args.full:
        fails.extend(scan_full(root, exact_terms, regex_rules))
    elif args.worktree:
        fails.extend(scan_worktree(root, exact_terms, regex_rules))
    elif args.range:
        fails.extend(scan_range(root, args.range, exact_terms, regex_rules))
    elif args.new_ref:
        fails.extend(scan_new_ref(root, args.new_ref, exact_terms, regex_rules, remote_name=args.remote))
    elif args.staged or not args.check_git_identity:
        s_fails, s_warns = scan_staged(root, exact_terms, regex_rules)
        fails.extend(s_fails)
        warns.extend(s_warns)

    for w in warns:
        print(f"[privacy-guard] WARN: {w}", file=sys.stderr)

    if fails:
        print(f"[privacy-guard] BLOCKED ({len(fails)} issue(s)):", file=sys.stderr)
        for item in fails:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print("[privacy-guard] OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
