#!/usr/bin/env python3
"""Kiteon dependency license audit gate (Node, Dart/Flutter, Android Gradle).

Enforces Kiteon Rule 2:
  - Only permissive Apache-2.0-compatible licenses are permitted by default
    (MIT, Apache-2.0, BSD-2/3-Clause, ISC, 0BSD, Unlicense, CC0-1.0, Zlib, etc.).
  - Zero GPL / AGPL / LGPL copyleft dependencies.
  - Narrow, explicitly audited exceptions (pinned by exact package identifier
    and license) are permitted only for non-propagating cases such as:
      * `com.android.tools:desugar_jdk_libs` (GPL-2.0-only WITH Classpath-exception-2.0)
      * `dbus` (MPL-2.0, Linux-only transitive dep of flutter_local_notifications_linux;
        weak file-level copyleft, never linked on Android or iOS).

Usage:
  python tools/license-audit.py
  python tools/license-audit.py --verbose
  python tools/license-audit.py --json
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import urllib.parse
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Set, Tuple

# Official verbatim Apache-2.0 text SHA-256 (LF line endings, https://www.apache.org/licenses/LICENSE-2.0.txt)
APACHE_2_0_CANONICAL_SHA256 = "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"

PERMISSIVE_SPDX_IDS: Set[str] = {
    "MIT",
    "MIT-0",
    "APACHE-2.0",
    "BSD-1-CLAUSE",
    "BSD-2-CLAUSE",
    "BSD-3-CLAUSE",
    "BSD-3-CLAUSE-CLEAR",
    "ISC",
    "0BSD",
    "UNLICENSE",
    "CC0-1.0",
    "ZLIB",
    "PYTHON-2.0",
    "BLUEOAK-1.0.0",
    "PUBLIC-DOMAIN",
}

# Pinned, explicitly audited non-default exceptions (ecosystem, package_name) -> (expected_license, reason)
PINNED_EXCEPTIONS: Dict[Tuple[str, str], Tuple[str, str]] = {
    (
        "dart",
        "dbus",
    ): (
        "MPL-2.0",
        "Weak file-level copyleft (Apache-2.0 compatible); Linux-only transitive dep of flutter_local_notifications_linux, not linked on Android/iOS.",
    ),
    (
        "gradle",
        "com.android.tools:desugar_jdk_libs",
    ): (
        "GPL-2.0-only WITH Classpath-exception-2.0",
        "Standard Android core library desugaring runtime; Classpath Exception permits Apache-2.0 linking without copyleft propagation.",
    ),
}

# Audited direct Android Gradle dependencies declared in apps/mobile/android/app/build.gradle.kts.
# Adding a new native dependency requires auditing its license and updating both this table
# and THIRD-PARTY-NOTICES.md.
AUDITED_GRADLE_DEPS: Dict[str, str] = {
    "androidx.camera:camera-core": "Apache-2.0",
    "androidx.camera:camera-camera2": "Apache-2.0",
    "androidx.camera:camera-lifecycle": "Apache-2.0",
    "androidx.camera:camera-view": "Apache-2.0",
    "com.google.zxing:core": "Apache-2.0",
    "com.android.tools:desugar_jdk_libs": "GPL-2.0-only WITH Classpath-exception-2.0",
}

# First-party Kiteon packages (Apache-2.0 via repository LICENSE)
FIRST_PARTY_DART_PACKAGES: Set[str] = {"kiteon_mobile", "kiteon_client"}

# Flutter SDK packages whose license resides at the Flutter SDK root (BSD-3-Clause)
FLUTTER_SDK_PACKAGES: Set[str] = {
    "flutter",
    "flutter_localizations",
    "flutter_test",
    "flutter_web_plugins",
    "sky_engine",
}


@dataclass
class AuditItem:
    ecosystem: str
    name: str
    version: str
    scope: str
    license: str
    status: str  # "ok", "exception", "fail"
    note: str = ""


# ---------------------------------------------------------------------------
# SPDX Expression Evaluation
# ---------------------------------------------------------------------------

_SPDX_TOKEN_RE = re.compile(r"\(|\)|\bOR\b|\bAND\b|\bWITH\b|[A-Za-z0-9.+_-]+")


def _normalize_spdx_atom(raw: str) -> str:
    cleaned = raw.strip()
    upper = cleaned.upper()
    aliases = {
        "APACHE2": "APACHE-2.0",
        "APACHE-2": "APACHE-2.0",
        "BSD": "BSD-3-CLAUSE",
        "BSD-2": "BSD-2-CLAUSE",
        "BSD-3": "BSD-3-CLAUSE",
    }
    return aliases.get(upper, upper)


def evaluate_spdx_expression(expr: str) -> Tuple[bool, str]:
    """Return (is_permissive, reason) for an SPDX license expression.

    Handles parentheses, `OR` (either side permissive), `AND` (both sides
    permissive), and `WITH` exceptions (rejected unless handled via pinned
    exception table). Fails closed on empty, unknown, or malformed expressions.
    """
    text = expr.strip()
    if not text:
        return False, "empty license expression"

    # Reject unknown characters outside valid SPDX syntax
    reconstructed = " ".join(_SPDX_TOKEN_RE.findall(text))
    if not reconstructed:
        return False, f"unparseable license expression: {expr!r}"
    # Check for leftover unexpected characters
    stripped = _SPDX_TOKEN_RE.sub("", text).strip()
    if stripped:
        return False, f"unexpected characters in license expression: {expr!r}"

    tokens = _SPDX_TOKEN_RE.findall(text)
    pos = 0

    def peek() -> Optional[str]:
        return tokens[pos] if pos < len(tokens) else None

    def consume() -> str:
        nonlocal pos
        tok = tokens[pos]
        pos += 1
        return tok

    def parse_or() -> Tuple[bool, str]:
        ok, reason = parse_and()
        while peek() == "OR":
            consume()
            ok2, reason2 = parse_and()
            if ok or ok2:
                reason = reason if ok else reason2
                ok = True
            else:
                ok = False
                reason = f"({reason} OR {reason2})"
        return ok, reason

    def parse_and() -> Tuple[bool, str]:
        ok, reason = parse_primary()
        while peek() == "AND":
            consume()
            ok2, reason2 = parse_primary()
            if ok and ok2:
                ok = True
                reason = f"{reason} AND {reason2}"
            else:
                bad = [r for flag, r in ((ok, reason), (ok2, reason2)) if not flag]
                ok = False
                reason = "; ".join(bad)
        return ok, reason

    def parse_primary() -> Tuple[bool, str]:
        tok = peek()
        if tok is None:
            return False, "unexpected end of expression"
        if tok == "(":
            consume()
            ok, reason = parse_or()
            if peek() != ")":
                return False, "unmatched '('"
            consume()
            return ok, reason
        if tok in ("OR", "AND", "WITH", ")"):
            return False, f"unexpected token {tok!r}"
        base = consume()
        if peek() == "WITH":
            consume()
            exc = peek()
            if exc is None or exc in ("OR", "AND", "WITH", "(", ")"):
                return False, "missing exception after WITH"
            consume()
            # Exceptions (like Classpath-exception-2.0) must be explicitly pinned
            return False, f"license with exception requires explicit pin: {base} WITH {exc}"
        norm = _normalize_spdx_atom(base)
        if norm in PERMISSIVE_SPDX_IDS:
            return True, base
        return False, f"non-permissive or unaudited license: {base}"

    ok, reason = parse_or()
    if pos != len(tokens):
        return False, f"trailing tokens in license expression: {expr!r}"
    return ok, reason


# ---------------------------------------------------------------------------
# License Text Classification (for Dart/Flutter LICENSE files)
# ---------------------------------------------------------------------------


def classify_license_text(text: str) -> str:
    """Deterministically classify a LICENSE file's text into an SPDX-like ID."""
    if not text or not text.strip():
        return "UNKNOWN"
    norm = re.sub(r"\s+", " ", text).strip()
    lower = norm.lower()
    header = lower[:400]

    # Reject restrictive / non-commercial / source-available riders before any
    # permissive classification, while preserving Unlicense's "commercial or non-commercial".
    scrubbed = re.sub(
        r"commercial\s*(?:,|/|\bor\b|\band\b)\s*non-?commercial",
        "",
        lower,
    )
    if (
        "commons clause" in scrubbed
        or "source available" in scrubbed
        or "source-available" in scrubbed
        or "non-commercial" in scrubbed
        or "noncommercial" in scrubbed
    ):
        return "NON_PERMISSIVE_RIDER"

    # Check explicit license headers first so MPL-2.0's "Secondary License"
    # clause (which mentions GPL/LGPL/AGPL by name) is never misclassified.
    if "mozilla public license" in header:
        if "version 2.0" in header or "2.0" in header:
            return "MPL-2.0"
        return "MPL"
    if "gnu affero general public license" in header:
        return "AGPL"
    if "gnu lesser general public license" in header or "gnu library general public license" in header:
        return "LGPL"
    if "gnu general public license" in header:
        if "classpath" in lower and "exception" in lower:
            return "GPL-2.0-only WITH Classpath-exception-2.0"
        return "GPL"

    # Full-body fallback checks (copyleft first so dual-licensed or multi-component
    # files containing GPL/AGPL/LGPL/MPL after an Apache/MIT header are caught)
    if "gnu affero general public license" in lower:
        return "AGPL"
    if "gnu lesser general public license" in lower or "gnu library general public license" in lower:
        return "LGPL"
    if "gnu general public license" in lower:
        if "classpath" in lower and "exception" in lower:
            return "GPL-2.0-only WITH Classpath-exception-2.0"
        return "GPL"
    if "mozilla public license" in lower:
        if "version 2.0" in lower or "2.0" in lower:
            return "MPL-2.0"
        return "MPL"

    # Permissive licenses
    if "apache license" in lower and ("version 2.0" in lower or "licenses/license-2.0" in lower):
        return "Apache-2.0"
    if (
        "permission is hereby granted, free of charge" in lower
        and "without restriction, including without limitation" in lower
    ):
        return "MIT"
    if (
        "redistribution and use in source and binary forms" in lower
        and "without modification, are permitted" in lower
    ):
        if "all advertising materials mentioning features or use of this software" in lower:
            return "BSD-4-Clause"
        if (
            "neither the name of" in lower
            or "may not be used to endorse or promote products" in lower
            or "may be used to endorse or promote products" in lower
        ):
            return "BSD-3-Clause"
        return "BSD-2-Clause"
    if "permission to use, copy, modify, and/or distribute this software for any purpose" in lower:
        return "ISC"
    if "this is free and unencumbered software released into the public domain" in lower:
        return "Unlicense"
    if "creative commons" in lower and "cc0 1.0" in lower:
        return "CC0-1.0"
    if "permission to use, copy, modify, and distribute this software" in lower and "0bsd" in lower:
        return "0BSD"

    return "UNKNOWN"


def _check_license_policy(ecosystem: str, name: str, lic: str) -> Tuple[str, str]:
    """Evaluate a package license against permissive policy and pinned exceptions."""
    pin = PINNED_EXCEPTIONS.get((ecosystem, name))
    if pin is not None:
        expected_lic, note = pin
        if lic.strip().upper() == expected_lic.strip().upper():
            return "exception", note
        return "fail", f"pinned exception expected {expected_lic!r}, found {lic!r}"

    ok, reason = evaluate_spdx_expression(lic)
    if ok:
        return "ok", ""
    return "fail", reason


# ---------------------------------------------------------------------------
# 1. Node.js Workspace Audit (package-lock.json)
# ---------------------------------------------------------------------------


def _extract_package_json_license(pkg_json_path: Path) -> Optional[str]:
    if not pkg_json_path.is_file():
        return None
    try:
        data = json.loads(pkg_json_path.read_text(encoding="utf-8", errors="replace"))
    except (OSError, json.JSONDecodeError):
        return None
    lic = data.get("license")
    if isinstance(lic, str) and lic.strip():
        return lic.strip()
    if isinstance(lic, dict) and isinstance(lic.get("type"), str):
        return lic["type"].strip()
    return None


def _find_license_file_in_dir(pkg_dir: Path) -> Optional[Path]:
    for cand in ("LICENSE", "LICENSE.md", "LICENSE.txt", "COPYING", "COPYING.txt"):
        p = pkg_dir / cand
        if p.is_file():
            return p
    return None


def audit_node_lockfile(repo_root: Path) -> List[AuditItem]:
    lock_path = repo_root / "package-lock.json"
    if not lock_path.is_file():
        return [
            AuditItem(
                ecosystem="node",
                name="package-lock.json",
                version="",
                scope="root",
                license="MISSING",
                status="fail",
                note="package-lock.json not found at repository root",
            )
        ]

    lock = json.loads(lock_path.read_text(encoding="utf-8"))
    packages = lock.get("packages")
    if not isinstance(packages, dict) or not packages:
        return [
            AuditItem(
                ecosystem="node",
                name="package-lock.json",
                version="",
                scope="root",
                license="INVALID",
                status="fail",
                note="package-lock.json missing non-empty v2/v3 'packages' map",
            )
        ]

    resolved_root = repo_root.resolve()
    items: List[AuditItem] = []
    seen: Set[Tuple[str, str, str, str]] = set()
    for rel_key, meta in sorted(packages.items()):
        if not isinstance(meta, dict):
            continue
        if not rel_key.startswith("node_modules/"):
            continue
        pkg_name = rel_key.split("node_modules/")[-1]
        if meta.get("link") is True:
            # Only skip first-party workspace symlinks that stay inside repo_root
            # AND verify their workspace package.json license is permissive.
            resolved_target = meta.get("resolved")
            if isinstance(resolved_target, str) and resolved_target.strip():
                target_dir = (repo_root / resolved_target).resolve()
                try:
                    target_dir.relative_to(resolved_root)
                    inside_repo = True
                except ValueError:
                    inside_repo = False
                if inside_repo and target_dir.is_dir():
                    ws_lic = _extract_package_json_license(target_dir / "package.json") or "UNKNOWN"
                    ws_status, ws_note = _check_license_policy("node", pkg_name, ws_lic)
                    if ws_status == "fail":
                        items.append(
                            AuditItem(
                                ecosystem="node",
                                name=pkg_name,
                                version="workspace",
                                scope="workspace",
                                license=ws_lic,
                                status="fail",
                                note=f"workspace package license violation: {ws_note}",
                            )
                        )
                    continue
            # External link outside repo_root must not be silently skipped.
            items.append(
                AuditItem(
                    ecosystem="node",
                    name=pkg_name,
                    version="link",
                    scope="external-link",
                    license="UNAUDITED_LINK",
                    status="fail",
                    note=f"External symlink dependency ({resolved_target!r}) outside repository root is disallowed",
                )
            )
            continue

        version = str(meta.get("version") or "unknown")
        scope = "dev" if meta.get("dev") else "prod"

        lic = meta.get("license")
        pkg_dir = repo_root / rel_key
        if not isinstance(lic, str) or not lic.strip():
            lic = _extract_package_json_license(pkg_dir / "package.json")
            if not lic:
                lic_file = _find_license_file_in_dir(pkg_dir)
                if lic_file:
                    lic = classify_license_text(lic_file.read_text(encoding="utf-8", errors="replace"))
        elif pkg_dir.is_dir():
            lic_file = _find_license_file_in_dir(pkg_dir)
            if lic_file:
                file_lic = classify_license_text(lic_file.read_text(encoding="utf-8", errors="replace"))
                if file_lic == "NON_PERMISSIVE_RIDER":
                    lic = file_lic
                elif file_lic != "UNKNOWN" and "OR" not in lic.upper():
                    file_ok, _ = evaluate_spdx_expression(file_lic)
                    if not file_ok:
                        lic = file_lic
        lic_str = lic.strip() if isinstance(lic, str) and lic.strip() else "UNKNOWN"
        dedup_key = (pkg_name, version, scope, lic_str)
        if dedup_key in seen:
            continue
        seen.add(dedup_key)
        status, note = _check_license_policy("node", pkg_name, lic_str)
        items.append(
            AuditItem(
                ecosystem="node",
                name=pkg_name,
                version=version,
                scope=scope,
                license=lic_str,
                status=status,
                note=note,
            )
        )
    return items


# ---------------------------------------------------------------------------
# 2. Dart / Flutter Audit (pubspec.lock + .dart_tool/package_config.json)
# ---------------------------------------------------------------------------


def _parse_pubspec_lock(lock_path: Path) -> Dict[str, Tuple[str, str, str]]:
    """Minimal deterministic YAML parser for `pubspec.lock` packages section.

    Returns { package_name: (dependency_scope, source, version) }.
    """
    result: Dict[str, Tuple[str, str, str]] = {}
    lines = lock_path.read_text(encoding="utf-8", errors="replace").splitlines()
    in_packages = False
    current_pkg: Optional[str] = None
    dep_scope = ""
    source = ""
    version = ""

    def flush() -> None:
        nonlocal current_pkg, dep_scope, source, version
        if current_pkg:
            result[current_pkg] = (dep_scope or "transitive", source or "hosted", version or "unknown")
        current_pkg = None
        dep_scope = ""
        source = ""
        version = ""

    for raw in lines:
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        if not raw.startswith(" "):
            if raw.strip() == "packages:":
                in_packages = True
                continue
            if in_packages:
                flush()
                in_packages = False
            continue
        if not in_packages:
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        stripped = raw.strip()
        if indent == 2 and stripped.endswith(":"):
            flush()
            current_pkg = stripped[:-1].strip().strip('"').strip("'")
        elif indent == 4 and current_pkg and ":" in stripped:
            k, v = stripped.split(":", 1)
            k = k.strip()
            v = v.strip().strip('"').strip("'")
            if k == "dependency":
                dep_scope = v
            elif k == "source":
                source = v
            elif k == "version":
                version = v
    flush()
    return result


def _resolve_package_config_uri(cfg_path: Path, root_uri: str) -> Path:
    if root_uri.startswith("file:///"):
        unquoted = urllib.parse.unquote(root_uri[len("file:///") :])
        # Windows drive URI: file:///C:/... -> C:/... (with WSL /mnt/c/... fallback on POSIX)
        m = re.match(r"^([A-Za-z]):/(.*)$", unquoted)
        if m:
            win_path = Path(unquoted)
            if os.name == "nt" or win_path.exists():
                return win_path
            drive = m.group(1).lower()
            rest = m.group(2)
            for candidate in (Path(f"/mnt/{drive}/{rest}"), Path(f"/{drive}/{rest}")):
                if candidate.exists():
                    return candidate
            return win_path
        return Path("/" + unquoted)
    return (cfg_path.parent / root_uri).resolve()


def audit_dart_project(project_dir: Path, label: str, repo_root: Optional[Path] = None) -> List[AuditItem]:
    lock_path = project_dir / "pubspec.lock"
    cfg_path = project_dir / ".dart_tool" / "package_config.json"

    if not lock_path.is_file():
        return [
            AuditItem(
                ecosystem="dart",
                name=f"{label}/pubspec.lock",
                version="",
                scope="project",
                license="MISSING",
                status="fail",
                note=f"Missing {lock_path}",
            )
        ]

    locked = _parse_pubspec_lock(lock_path)
    if not cfg_path.is_file():
        return [
            AuditItem(
                ecosystem="dart",
                name=f"{label}/.dart_tool/package_config.json",
                version="",
                scope="project",
                license="MISSING",
                status="fail",
                note=f"Run 'flutter pub get' / 'dart pub get' in {label} so package_config.json is present",
            )
        ]

    cfg_data = json.loads(cfg_path.read_text(encoding="utf-8"))
    pkg_roots: Dict[str, Path] = {}
    for entry in cfg_data.get("packages", []):
        name = entry.get("name")
        uri = entry.get("rootUri")
        if isinstance(name, str) and isinstance(uri, str):
            pkg_roots[name] = _resolve_package_config_uri(cfg_path, uri)

    boundary_root = (repo_root or project_dir).resolve()
    items: List[AuditItem] = []
    for pkg_name, (dep_scope, source, version) in sorted(locked.items()):
        if pkg_name in FIRST_PARTY_DART_PACKAGES:
            pkg_dir = pkg_roots.get(pkg_name)
            if pkg_dir is not None:
                try:
                    pkg_dir.resolve().relative_to(boundary_root)
                    continue
                except ValueError:
                    pass
            if source == "path":
                continue
        if source == "sdk" and pkg_name in FLUTTER_SDK_PACKAGES:
            # Official Flutter / Dart SDK packages are BSD-3-Clause
            items.append(
                AuditItem(
                    ecosystem="dart",
                    name=pkg_name,
                    version=version,
                    scope=f"{label}:{dep_scope}",
                    license="BSD-3-Clause",
                    status="ok",
                    note="Flutter/Dart SDK package",
                )
            )
            continue

        pkg_dir = pkg_roots.get(pkg_name)
        if pkg_dir is None or not pkg_dir.is_dir():
            items.append(
                AuditItem(
                    ecosystem="dart",
                    name=pkg_name,
                    version=version,
                    scope=f"{label}:{dep_scope}",
                    license="UNRESOLVED",
                    status="fail",
                    note=f"Package directory not resolved in {label}/.dart_tool/package_config.json",
                )
            )
            continue

        lic_file = _find_license_file_in_dir(pkg_dir)
        if lic_file is None:
            items.append(
                AuditItem(
                    ecosystem="dart",
                    name=pkg_name,
                    version=version,
                    scope=f"{label}:{dep_scope}",
                    license="MISSING_LICENSE_FILE",
                    status="fail",
                    note=f"No LICENSE file found in {pkg_dir.name}",
                )
            )
            continue

        lic_id = classify_license_text(lic_file.read_text(encoding="utf-8", errors="replace"))
        status, note = _check_license_policy("dart", pkg_name, lic_id)
        items.append(
            AuditItem(
                ecosystem="dart",
                name=pkg_name,
                version=version,
                scope=f"{label}:{dep_scope}",
                license=lic_id,
                status=status,
                note=note,
            )
        )
    return items


# ---------------------------------------------------------------------------
# 3. Android Gradle Audit (apps/mobile/android/app/build.gradle.kts)
# ---------------------------------------------------------------------------

_GRADLE_VAL_RE = re.compile(r'\bval\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*"([^"]+)"')
_GRADLE_INTERP_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)")
_GRADLE_DEP_CALL_RE = re.compile(
    r"\b([A-Za-z_][A-Za-z0-9_]*(?:Implementation|Api|CompileOnly|RuntimeOnly)|"
    r"implementation|api|coreLibraryDesugaring|compileOnly|runtimeOnly|ksp|kapt|annotationProcessor)"
    r"\s*\(\s*(?:(?:enforcedPlatform|platform)\s*\(\s*)?\"([^\"]+)\"\s*\)?\s*\)",
    re.DOTALL,
)


def _strip_kotlin_comments(src: str) -> str:
    # Remove block comments /* ... */ and line comments // ... (preserving strings)
    out: List[str] = []
    i = 0
    n = len(src)
    in_str = False
    while i < n:
        ch = src[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(src[i + 1])
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            while i < n and src[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and src[i + 1] == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                i += 1
            i = min(n, i + 2)
            out.append(" ")
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _extract_dependencies_blocks(src: str) -> List[str]:
    blocks: List[str] = []
    for m in re.finditer(r"\bdependencies\s*\{", src):
        start = m.end()
        depth = 1
        i = start
        while i < len(src) and depth > 0:
            if src[i] == "{":
                depth += 1
            elif src[i] == "}":
                depth -= 1
            i += 1
        blocks.append(src[start : i - 1])
    return blocks


def audit_android_gradle(gradle_path: Path) -> List[AuditItem]:
    if not gradle_path.is_file():
        return [
            AuditItem(
                ecosystem="gradle",
                name="build.gradle.kts",
                version="",
                scope="android",
                license="MISSING",
                status="fail",
                note=f"Missing {gradle_path}",
            )
        ]

    cleaned = _strip_kotlin_comments(gradle_path.read_text(encoding="utf-8", errors="replace"))
    variables: Dict[str, str] = {m.group(1): m.group(2) for m in _GRADLE_VAL_RE.finditer(cleaned)}
    items: List[AuditItem] = []

    # Fail loudly if an unparsed Gradle version catalog is added alongside build.gradle.kts
    catalog = gradle_path.parent.parent / "gradle" / "libs.versions.toml"
    if catalog.is_file():
        items.append(
            AuditItem(
                ecosystem="gradle",
                name="gradle/libs.versions.toml",
                version="",
                scope="android",
                license="UNAUDITED_CATALOG",
                status="fail",
                note="Version catalog detected; extend tools/license-audit.py to parse libs.versions.toml",
            )
        )

    dep_blocks = _extract_dependencies_blocks(cleaned)
    for block in dep_blocks:
        for dm in _GRADLE_DEP_CALL_RE.finditer(block):
            cfg = dm.group(1)
            coord = _GRADLE_INTERP_RE.sub(
                lambda m: variables.get(m.group(1) or m.group(2) or "", m.group(0)),
                dm.group(2),
            )
            parts = coord.split(":")
            if len(parts) < 2:
                items.append(
                    AuditItem(
                        ecosystem="gradle",
                        name=coord,
                        version="",
                        scope=cfg,
                        license="UNPARSEABLE",
                        status="fail",
                        note="Malformed Gradle coordinate",
                    )
                )
                continue
            ga = f"{parts[0]}:{parts[1]}"
            version = parts[2] if len(parts) >= 3 else "unspecified"
            audited_lic = AUDITED_GRADLE_DEPS.get(ga)
            if audited_lic is None:
                items.append(
                    AuditItem(
                        ecosystem="gradle",
                        name=ga,
                        version=version,
                        scope=cfg,
                        license="UNAUDITED",
                        status="fail",
                        note="New Android Gradle dependency must be license-audited and added to tools/license-audit.py & THIRD-PARTY-NOTICES.md",
                    )
                )
                continue
            status, note = _check_license_policy("gradle", ga, audited_lic)
            items.append(
                AuditItem(
                    ecosystem="gradle",
                    name=ga,
                    version=version,
                    scope=cfg,
                    license=audited_lic,
                    status=status,
                    note=note,
                )
            )
    return items


# ---------------------------------------------------------------------------
# Main Entrypoint
# ---------------------------------------------------------------------------


def verify_root_license(repo_root: Path) -> Optional[str]:
    """Verify repository root LICENSE matches verbatim official Apache-2.0 text and NOTICE exists."""
    lic_path = repo_root / "LICENSE"
    if not lic_path.is_file():
        return f"Missing repository root LICENSE at {lic_path}"
    raw = lic_path.read_bytes().replace(b"\r\n", b"\n")
    digest = hashlib.sha256(raw).hexdigest()
    if digest != APACHE_2_0_CANONICAL_SHA256:
        return (
            f"Root LICENSE does not match verbatim Apache-2.0 text "
            f"(got sha256={digest}, expected {APACHE_2_0_CANONICAL_SHA256})"
        )
    notice_path = repo_root / "NOTICE"
    if not notice_path.is_file() or notice_path.stat().st_size == 0:
        return f"Missing or empty repository NOTICE at {notice_path}"
    return None


def run_audit(repo_root: Path, *, skip_dart: bool = False, skip_node: bool = False) -> List[AuditItem]:
    items: List[AuditItem] = []
    if not skip_node:
        items.extend(audit_node_lockfile(repo_root))
    if not skip_dart:
        items.extend(
            audit_dart_project(
                repo_root / "apps" / "mobile" / "packages" / "kiteon_client",
                "kiteon_client",
                repo_root=repo_root,
            )
        )
        items.extend(audit_dart_project(repo_root / "apps" / "mobile", "kiteon_mobile", repo_root=repo_root))
    items.extend(audit_android_gradle(repo_root / "apps" / "mobile" / "android" / "app" / "build.gradle.kts"))
    return items


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Kiteon dependency license audit")
    parser.add_argument("--repo-root", default=None, help="Repository root directory (defaults to parent of tools/)")
    parser.add_argument("--skip-dart", action="store_true", help="Skip Dart/Flutter pubspec.lock audit")
    parser.add_argument("--skip-node", action="store_true", help="Skip Node package-lock.json audit")
    parser.add_argument("--verbose", action="store_true", help="Print every audited dependency")
    parser.add_argument("--json", action="store_true", help="Emit JSON audit report")
    args = parser.parse_args(argv)

    root = Path(args.repo_root).resolve() if args.repo_root else Path(__file__).resolve().parent.parent
    root_lic_err = verify_root_license(root)
    items = run_audit(root, skip_dart=args.skip_dart, skip_node=args.skip_node)

    fails = [i for i in items if i.status == "fail"]
    exceptions = [i for i in items if i.status == "exception"]
    ok_count = sum(1 for i in items if i.status == "ok")
    overall_ok = (len(fails) == 0) and (root_lic_err is None)

    if args.json:
        print(
            json.dumps(
                {
                    "ok": overall_ok,
                    "rootLicenseOk": root_lic_err is None,
                    "rootLicenseError": root_lic_err,
                    "summary": {
                        "total": len(items),
                        "ok": ok_count,
                        "exceptions": len(exceptions),
                        "failed": len(fails),
                    },
                    "items": [asdict(i) for i in items],
                },
                indent=2,
            )
        )
        return 0 if overall_ok else 1

    if args.verbose:
        for item in items:
            tag = item.status.upper()
            extra = f" — {item.note}" if item.note else ""
            print(f"[{tag:9}] {item.ecosystem:6} | {item.name}@{item.version} | {item.license}{extra}")

    if exceptions:
        print(f"[license-audit] Audited pinned exceptions ({len(exceptions)}):")
        for exc in exceptions:
            print(f"  - {exc.ecosystem}:{exc.name}@{exc.version} ({exc.license}): {exc.note}")

    if root_lic_err or fails:
        total_err = len(fails) + (1 if root_lic_err else 0)
        print(f"[license-audit] FAILED ({total_err} issue(s)):", file=sys.stderr)
        if root_lic_err:
            print(f"  - repo:LICENSE: {root_lic_err}", file=sys.stderr)
        for item in fails:
            print(
                f"  - {item.ecosystem}:{item.name}@{item.version} [{item.license}]: {item.note}",
                file=sys.stderr,
            )
        return 1

    print(
        f"[license-audit] OK (root LICENSE verbatim Apache-2.0; "
        f"{len(items)} packages checked: {ok_count} permissive, {len(exceptions)} audited exceptions)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
