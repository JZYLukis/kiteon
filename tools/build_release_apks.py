#!/usr/bin/env python3
"""Kiteon signed Android release APK builder & verifier.

Builds split-per-ABI release APKs locally using the maintainer's private
`apps/mobile/android/key.properties` keystore, renames them into canonical
release artifact names, verifies signing certificates (rejecting unsigned APKs),
scans APK entries for zero forbidden proprietary/telemetry/HMS artifacts, and
writes `SHA256SUMS` + a Markdown checksum snippet for CHANGELOG / GitHub Release.

Usage:
  python tools/build_release_apks.py
  python tools/build_release_apks.py --verify-only scratch/release-v1.0.0
  python tools/build_release_apks.py --expected-cert-sha256 <64-hex-sha256>
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path
from typing import Callable, Dict, List, Optional, Sequence, Tuple

TARGET_ABIS: Tuple[str, ...] = ("arm64-v8a", "armeabi-v7a", "x86_64")
EXPECTED_ANDROID_PACKAGE = "dev.kiteon.kiteon_mobile"

# Forbidden proprietary / telemetry / vendor-HMS class or asset paths inside public APKs
FORBIDDEN_APK_ENTRY_RE = re.compile(
    r"(?:^|/)(?:agconnect|huawei|hms|libml-|mlkit|firebase|crashlytics|com/google/android/gms|com/google/mlkit)",
    re.IGNORECASE,
)
FORBIDDEN_DEX_DESCRIPTORS: Tuple[bytes, ...] = (
    b"Lcom/google/android/gms/",
    b"Lcom/google/mlkit/",
    b"Lcom/google/firebase/",
    b"Lcom/huawei/hms/",
    b"Lcom/huawei/agconnect/",
    b"Lcom/crashlytics/",
)

# Regex extracting SHA-256 certificate digests from `apksigner verify --print-certs`
# Compatible with both Android build-tools <=36 ("Signer #1 certificate SHA-256 digest:")
# and build-tools 37+ ("V2 Signer: certificate SHA-256 digest:" / "V2 Signer #1 certificate SHA-256 digest:").
APKSIGNER_CERT_SHA256_RE = re.compile(
    r"^\s*(?!SourceStamp\b)(?:Signer\s+#\d+|V\d+(?:\.\d+)?\s+Signer(?:\s+#\d+)?:?)\s+certificate\s+SHA-256\s+digest:\s*([0-9a-fA-F:]{64,95})\s*$",
    re.IGNORECASE | re.MULTILINE,
)
GENERIC_CERT_SHA256_RE = re.compile(
    r"^\s*(?!SourceStamp\b).*?certificate\s+SHA-256\s+digest:\s*([0-9a-fA-F:]{64,95})\s*$",
    re.IGNORECASE | re.MULTILINE,
)
DEBUG_CERT_DN_RE = re.compile(r"CN\s*=\s*Android Debug\b", re.IGNORECASE)
MULTI_SIGNER_RE = re.compile(r"(?:Signer|Certificate)\s+#2\b", re.IGNORECASE)
PUBSPEC_VERSION_RE = re.compile(r"^\s*version:\s*([0-9]+\.[0-9]+\.[0-9]+)(?:\+([0-9]+))?\s*$")
RELEASE_TAG_REF_RE = re.compile(r"^refs/tags/v([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)$")
ZERO_GIT_SHA = "0" * 40


def validate_build_number(build_number: Optional[str]) -> None:
    """Validate strictly monotonic 10-digit YYYYMMDDNN build code."""
    if not build_number or not re.fullmatch(r"\d{10}", build_number):
        raise ValueError(
            f"Mobile build number must be 10-digit YYYYMMDDNN (got {build_number!r})"
        )
    date_part, seq_part = build_number[:8], int(build_number[8:])
    if not (1 <= seq_part <= 99):
        raise ValueError(
            f"Mobile build number daily sequence must be 01..99 (got {build_number!r})"
        )
    try:
        dt.datetime.strptime(date_part, "%Y%m%d")
    except ValueError as exc:
        raise ValueError(
            f"Mobile build number has invalid calendar date YYYYMMDD (got {build_number!r})"
        ) from exc


def _git_stdout(repo_root: Path, args: Sequence[str]) -> str:
    proc = subprocess.run(
        ["git", *args],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"git {' '.join(args)} failed (rc={proc.returncode}): {proc.stderr.strip()}"
        )
    return proc.stdout


def _check_github_ci_green(repo_root: Path, commit_sha: str) -> Tuple[bool, str]:
    gh_bin = shutil.which("gh") or shutil.which("gh.exe")
    if not gh_bin:
        return (
            False,
            "GitHub CLI ('gh') not found on PATH; cannot verify remote CI status before release tag push.",
        )
    proc = subprocess.run(
        [
            gh_bin,
            "run",
            "list",
            "--workflow",
            "CI",
            "--commit",
            commit_sha,
            "--status",
            "completed",
            "--json",
            "conclusion,databaseId,url",
        ],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if proc.returncode != 0:
        return (
            False,
            f"gh run list failed (rc={proc.returncode}): {proc.stderr.strip()}",
        )
    try:
        runs = json.loads(proc.stdout or "[]")
    except json.JSONDecodeError as exc:
        return False, f"Failed to parse gh run list JSON: {exc}"
    if not isinstance(runs, list):
        return False, "Unexpected non-list JSON from gh run list"
    for item in runs:
        if isinstance(item, dict) and str(item.get("conclusion", "")).lower() == "success":
            run_id = item.get("databaseId", "")
            return True, f"GitHub Actions CI passed (run {run_id})"
    conclusions = [
        str(item.get("conclusion", "unknown"))
        for item in runs
        if isinstance(item, dict)
    ]
    detail = f"found conclusions={conclusions}" if conclusions else "no completed CI runs found"
    return (
        False,
        f"Commit {commit_sha[:7]} has no passing GitHub Actions 'CI' run ({detail}). "
        "Push the version-bump commit to main first, wait for CI to pass ('gh run watch'), then push the release tag.",
    )


def verify_release_tag_push(
    repo_root: Path,
    remote_ref: str,
    local_sha: str,
    remote_sha: str,
    *,
    confirm_release: bool,
    skip_ci_check: bool = False,
    ci_check_fn: Optional[Callable[[Path, str], Tuple[bool, str]]] = None,
) -> str:
    """Enforce release-tag immutability, confirmation, version/changelog parity, and green remote CI."""
    if remote_sha and remote_sha != ZERO_GIT_SHA:
        raise RuntimeError(
            f"Release tags ({remote_ref}) are immutable and must not be deleted or moved. "
            "Ship the next PATCH release instead."
        )
    if not confirm_release:
        raise RuntimeError(
            f"Pushing release tag ({remote_ref}) requires explicit human confirmation "
            "(set KITEON_CONFIRM_RELEASE=1)."
        )
    m = RELEASE_TAG_REF_RE.fullmatch(remote_ref)
    if not m:
        raise RuntimeError(
            f"Release tag ref must match refs/tags/vMAJOR.MINOR.PATCH (got {remote_ref!r})"
        )
    tag_ver = m.group(1)

    obj_type = _git_stdout(repo_root, ["cat-file", "-t", local_sha]).strip()
    if obj_type != "tag":
        raise RuntimeError(
            f"Release tag {remote_ref} must be an annotated tag (git tag -a v{tag_ver} -m ...), "
            f"not a lightweight {obj_type!r} ref."
        )

    target_commit = _git_stdout(repo_root, ["rev-parse", f"{local_sha}^{{commit}}"]).strip()

    pkg_raw = _git_stdout(repo_root, ["show", f"{target_commit}:package.json"])
    pkg_ver = str(json.loads(pkg_raw).get("version", "")).strip()
    if pkg_ver != tag_ver:
        raise RuntimeError(
            f"Tag version v{tag_ver} does not match package.json version {pkg_ver!r} at {target_commit[:7]}."
        )

    pubspec_raw = _git_stdout(repo_root, ["show", f"{target_commit}:apps/mobile/pubspec.yaml"])
    pub_ver: Optional[str] = None
    pub_build: Optional[str] = None
    for line in pubspec_raw.splitlines():
        pm = PUBSPEC_VERSION_RE.match(line)
        if pm:
            pub_ver, pub_build = pm.group(1), pm.group(2)
            break
    if pub_ver != tag_ver:
        raise RuntimeError(
            f"Tag version v{tag_ver} does not match apps/mobile/pubspec.yaml version {pub_ver!r} at {target_commit[:7]}."
        )
    validate_build_number(pub_build)

    changelog_raw = _git_stdout(repo_root, ["show", f"{target_commit}:CHANGELOG.md"])
    if not re.search(rf"^##\s+\[{re.escape(tag_ver)}\]", changelog_raw, re.MULTILINE):
        raise RuntimeError(
            f"CHANGELOG.md at {target_commit[:7]} is missing a '## [{tag_ver}]' release section."
        )

    if skip_ci_check:
        print(
            f"[pre-push] WARNING: KITEON_SKIP_CI_CHECK=1 bypassed remote CI verification for {remote_ref} ({target_commit[:7]}).",
            file=sys.stderr,
        )
    else:
        checker = ci_check_fn or _check_github_ci_green
        ok, msg = checker(repo_root, target_commit)
        if not ok:
            raise RuntimeError(msg)
        print(f"[pre-push] OK: {remote_ref} ({target_commit[:7]}) - {msg}")

    return target_commit


def read_mobile_version(pubspec_path: Path) -> Tuple[str, Optional[str]]:
    """Parse SemVer and optional build number from `apps/mobile/pubspec.yaml`."""
    for line in pubspec_path.read_text(encoding="utf-8").splitlines():
        m = PUBSPEC_VERSION_RE.match(line)
        if m:
            return m.group(1), m.group(2)
    raise ValueError(f"Could not parse 'version: x.y.z+N' in {pubspec_path}")


def canonical_apk_name(semver: str, abi: str) -> str:
    return f"kiteon-{semver}-{abi}.apk"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest().lower()


def scan_apk_forbidden_entries(apk_path: Path) -> List[str]:
    """Return any forbidden telemetry/HMS/proprietary zip entry paths or DEX descriptors inside an APK."""
    hits: List[str] = []
    with zipfile.ZipFile(apk_path, "r") as zf:
        for name in zf.namelist():
            if FORBIDDEN_APK_ENTRY_RE.search(name):
                hits.append(name)
            elif re.fullmatch(r"classes\d*\.dex", name):
                dex_bytes = zf.read(name)
                for marker in FORBIDDEN_DEX_DESCRIPTORS:
                    if marker in dex_bytes:
                        hits.append(f"{name}:{marker.decode('ascii')}")
    return hits


def check_apk_abi_libs(apk_path: Path, expected_abi: str) -> Optional[str]:
    """When native `lib/` entries exist in a split APK, verify only `lib/<expected_abi>/` is present."""
    with zipfile.ZipFile(apk_path, "r") as zf:
        lib_entries = [n for n in zf.namelist() if n.startswith("lib/") and not n.endswith("/")]
    if not lib_entries:
        return None
    abis_found = {n.split("/", 2)[1] for n in lib_entries if len(n.split("/")) >= 3}
    if abis_found != {expected_abi}:
        return (
            f"{apk_path.name} has mismatched native lib/ ABIs {sorted(abis_found)} "
            f"(expected only {expected_abi!r})"
        )
    return None


def extract_apksigner_cert_digests(output: str) -> List[str]:
    matches = APKSIGNER_CERT_SHA256_RE.findall(output) or GENERIC_CERT_SHA256_RE.findall(output)
    digests: List[str] = []
    for raw in matches:
        digest = raw.replace(":", "").lower()
        if re.fullmatch(r"[0-9a-f]{64}", digest):
            digests.append(digest)
    return digests


def parse_apksigner_sha256(output: str) -> Optional[str]:
    digests = extract_apksigner_cert_digests(output)
    return digests[0] if len(digests) == 1 else None


def _parse_build_tools_version(name: str) -> Tuple[Tuple[int, ...], int, str]:
    m = re.match(r"^(\d+(?:\.\d+)*)(.*)$", name)
    if not m:
        return ((0,), 0, name)
    nums = tuple(int(x) for x in m.group(1).split("."))
    is_stable = 1 if not m.group(2) else 0
    return (nums, is_stable, name)


def find_apksigner() -> Optional[str]:
    direct = shutil.which("apksigner") or shutil.which("apksigner.bat")
    if direct:
        return direct
    sdk_roots: List[Path] = []
    for env_key in ("ANDROID_SDK_ROOT", "ANDROID_HOME"):
        val = os.environ.get(env_key)
        if val:
            sdk_roots.append(Path(val))
    local_app = os.environ.get("LOCALAPPDATA")
    if local_app:
        sdk_roots.append(Path(local_app) / "Android" / "Sdk")
    sdk_roots.append(Path.home() / "Android" / "Sdk")

    for sdk in sdk_roots:
        bt = sdk / "build-tools"
        if not bt.is_dir():
            continue
        versions = sorted(
            (p for p in bt.iterdir() if p.is_dir()),
            key=lambda p: _parse_build_tools_version(p.name),
            reverse=True,
        )
        for ver_dir in versions:
            for cand in ("apksigner.bat", "apksigner"):
                exe = ver_dir / cand
                if exe.is_file():
                    return str(exe)
    return None


def find_aapt2_alongside(apksigner_bin: Optional[str]) -> Optional[str]:
    if not apksigner_bin:
        return None
    bt_dir = Path(apksigner_bin).resolve().parent
    for cand in ("aapt2.exe", "aapt2"):
        exe = bt_dir / cand
        if exe.is_file():
            return str(exe)
    return None


def verify_apk_badging(apk_path: Path, aapt2_bin: str, expected_semver: str) -> None:
    proc = subprocess.run(
        [aapt2_bin, "dump", "badging", str(apk_path)],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if proc.returncode != 0:
        raise RuntimeError(f"{apk_path.name} failed aapt2 dump badging: {proc.stderr.strip()}")
    out = proc.stdout or ""
    pkg_m = re.search(r"package:\s+name='([^']*)'", out)
    ver_m = re.search(r"versionName='([^']*)'", out)
    pkg = pkg_m.group(1) if pkg_m else ""
    ver = ver_m.group(1) if ver_m else ""
    if pkg != EXPECTED_ANDROID_PACKAGE:
        raise RuntimeError(
            f"{apk_path.name} package name ({pkg!r}) does not match {EXPECTED_ANDROID_PACKAGE!r}"
        )
    if ver != expected_semver:
        raise RuntimeError(
            f"{apk_path.name} versionName ({ver!r}) does not match expected SemVer ({expected_semver!r})"
        )


def verify_apk_signature(apk_path: Path, apksigner_bin: str) -> Tuple[bool, Optional[str], str]:
    """Run `apksigner verify --print-certs` and return (ok, sha256_or_none, raw_output).

    Rejects unsigned APKs, Android debug certificates (`CN=Android Debug`),
    and unexpected multi-signer APKs (`Signer #2`).
    """
    cmd = [apksigner_bin, "verify", "--print-certs", str(apk_path)]
    if os.name == "nt" and apksigner_bin.lower().endswith(".bat"):
        cmd = ["cmd.exe", "/c", *cmd]
    proc = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    digests = extract_apksigner_cert_digests(combined)
    if proc.returncode != 0 or not digests:
        return False, None, combined.strip()
    if DEBUG_CERT_DN_RE.search(combined):
        return False, digests[0], f"Refused debug-signed APK (CN=Android Debug):\n{combined.strip()}"
    if MULTI_SIGNER_RE.search(combined) or len(digests) > 1:
        return False, digests[0], f"Refused multi-signer APK (found {len(digests)} signer cert(s)):\n{combined.strip()}"
    return True, digests[0], combined.strip()


def format_sha256sums(entries: Sequence[Tuple[str, str]]) -> str:
    return "".join(f"{digest}  {filename}\n" for filename, digest in entries)


def format_markdown_checksums(
    semver: str,
    build_number: Optional[str],
    entries: Sequence[Tuple[str, str]],
    cert_sha256: Optional[str],
    *,
    signatures_verified: bool = True,
) -> str:
    lines: List[str] = [
        f"### Checksums (`v{semver}`)",
        "",
    ]
    if build_number:
        lines.append(f"Base `versionCode`: `{build_number}`.")
        lines.append("")
    if not signatures_verified:
        lines.append(
            "> **WARNING**: APK signatures were **NOT verified** (`--allow-missing-apksigner`; checksum & entry scan only)."
        )
        lines.append("")
    lines.extend(
        [
            "| APK | SHA-256 |",
            "| :--- | :--- |",
        ]
    )
    for filename, digest in entries:
        lines.append(f"| `{filename}` | `{digest}` |")
    if cert_sha256:
        lines.extend(
            [
                "",
                f"Signing certificate SHA-256: `{cert_sha256}`",
            ]
        )
    return "\n".join(lines) + "\n"


def check_key_properties(mobile_dir: Path) -> Path:
    kp = mobile_dir / "android" / "key.properties"
    if not kp.is_file():
        raise FileNotFoundError(
            f"Missing release signing config: {kp}\n"
            "Per Kiteon Rule 1, release APKs never fall back to the debug keystore.\n"
            "Generate a private release keystore and create gitignored apps/mobile/android/key.properties with:\n"
            "  storeFile=<path-to-keystore.jks>\n"
            "  storePassword=<keystore-password>\n"
            "  keyAlias=<key-alias>\n"
            "  keyPassword=<key-password>"
        )
    required = {"storeFile", "storePassword", "keyAlias", "keyPassword"}
    found: Dict[str, str] = {}
    for raw in kp.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        found[k.strip()] = v.strip()
    missing = sorted(k for k in required if not found.get(k))
    if missing:
        raise ValueError(f"{kp} is missing required keys: {', '.join(missing)}")

    raw_store_file = found["storeFile"]
    # Java .properties files treat single backslashes as escape sequences;
    # reject unescaped backslashes so Windows paths like C:\foo\bar.jks fail fast.
    if re.search(r"(?<!\\)\\(?!\\)", raw_store_file):
        raise ValueError(
            f"{kp}: storeFile contains unescaped backslashes ({raw_store_file!r}). "
            "Use forward slashes (/) or escaped backslashes (\\\\) in Java .properties files."
        )
    unescaped_store = raw_store_file.replace("\\\\", "\\")
    store_path = Path(unescaped_store)
    if not store_path.is_absolute():
        # Gradle's `file(it)` inside apps/mobile/android/app/build.gradle.kts resolves relative to android/app/
        store_path = (mobile_dir / "android" / "app" / store_path).resolve()
    if not store_path.is_file():
        raise FileNotFoundError(
            f"{kp}: storeFile does not exist at {store_path} "
            "(relative paths resolve inside apps/mobile/android/app/)"
        )
    return kp


def _short_git_head(repo_root: Path) -> Optional[str]:
    proc = subprocess.run(
        ["git", "rev-parse", "--short", "HEAD"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
    )
    if proc.returncode == 0:
        sha = proc.stdout.strip()
        if sha:
            return sha
    return None


def _is_git_dirty(repo_root: Path) -> bool:
    proc = subprocess.run(
        ["git", "status", "--porcelain"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"git status --porcelain failed: {proc.stderr.strip()}")
    return bool(proc.stdout.strip())


def build_split_apks(
    repo_root: Path,
    mobile_dir: Path,
    semver: str,
    build_number: Optional[str],
    out_dir: Path,
    *,
    allow_dirty: bool = False,
) -> List[Path]:
    check_key_properties(mobile_dir)
    dirty = _is_git_dirty(repo_root)
    if dirty and not allow_dirty:
        raise RuntimeError(
            "Refusing release APK build on a dirty git working tree. "
            "Commit/stash changes first or pass --allow-dirty."
        )
    flutter_bin = shutil.which("flutter.bat") or shutil.which("flutter")
    if not flutter_bin:
        raise FileNotFoundError("flutter executable not found in PATH")
    full_version = f"{semver}+{build_number}" if build_number else semver
    debug_info_dir = repo_root / "scratch" / f"debug-symbols-v{semver}"
    debug_info_dir.mkdir(parents=True, exist_ok=True)
    cmd = [
        flutter_bin,
        "build",
        "apk",
        "--release",
        "--split-per-abi",
        f"--split-debug-info={debug_info_dir}",
        f"--dart-define=KITEON_APP_VERSION={full_version}",
    ]
    short_sha = _short_git_head(repo_root)
    if short_sha:
        if dirty:
            short_sha = f"{short_sha}-dirty"
        cmd.append(f"--dart-define=KITEON_BUILD_SHA={short_sha}")
    if os.name == "nt" and flutter_bin.lower().endswith(".bat"):
        cmd = ["cmd.exe", "/c", *cmd]
    print(f"[release-apk] Running: {' '.join(cmd)} (cwd={mobile_dir})")
    res = subprocess.run(cmd, cwd=str(mobile_dir))
    if res.returncode != 0:
        raise RuntimeError(f"flutter build apk failed with exit code {res.returncode}")

    apk_build_dir = mobile_dir / "build" / "app" / "outputs" / "flutter-apk"
    out_dir.mkdir(parents=True, exist_ok=True)
    copied: List[Path] = []
    for abi in TARGET_ABIS:
        src = apk_build_dir / f"app-{abi}-release.apk"
        if not src.is_file():
            raise FileNotFoundError(f"Expected built APK not found: {src}")
        dst = out_dir / canonical_apk_name(semver, abi)
        shutil.copy2(src, dst)
        copied.append(dst)
    return copied


def verify_release_dir(
    out_dir: Path,
    semver: str,
    build_number: Optional[str],
    *,
    expected_cert_sha256: Optional[str] = None,
    require_apksigner: bool = True,
    verify_sig_fn: Optional[Callable[[Path], Tuple[bool, Optional[str], str]]] = None,
    aapt2_bin: Optional[str] = None,
) -> Tuple[List[Tuple[str, str]], Optional[str]]:
    apks_with_abi = [(abi, out_dir / canonical_apk_name(semver, abi)) for abi in TARGET_ABIS]
    for _abi, apk in apks_with_abi:
        if not apk.is_file():
            raise FileNotFoundError(f"Expected release APK missing: {apk}")

    if verify_sig_fn is None:
        apksigner_bin = find_apksigner()
        if require_apksigner and not apksigner_bin:
            raise FileNotFoundError(
                "apksigner not found on PATH or Android SDK build-tools. "
                "Install Android SDK build-tools or pass --allow-missing-apksigner for dry checks."
            )
        if apksigner_bin:
            verify_sig_fn = lambda p: verify_apk_signature(p, apksigner_bin)
            if aapt2_bin is None:
                aapt2_bin = find_aapt2_alongside(apksigner_bin)

    signatures_verified = verify_sig_fn is not None

    expected_norm = expected_cert_sha256.strip().lower() if expected_cert_sha256 else None
    if expected_norm and not re.fullmatch(r"[0-9a-f]{64}", expected_norm):
        raise ValueError("--expected-cert-sha256 must be a 64-character hex SHA-256 fingerprint")

    seen_certs: set[str] = set()
    entries: List[Tuple[str, str]] = []

    for abi, apk in apks_with_abi:
        forbidden = scan_apk_forbidden_entries(apk)
        if forbidden:
            sample = ", ".join(forbidden[:5])
            raise RuntimeError(f"{apk.name} contains forbidden proprietary/telemetry entries: {sample}")

        abi_err = check_apk_abi_libs(apk, abi)
        if abi_err:
            raise RuntimeError(abi_err)

        if aapt2_bin:
            verify_apk_badging(apk, aapt2_bin, semver)

        if verify_sig_fn is not None:
            ok, digest, raw_out = verify_sig_fn(apk)
            if not ok or not digest:
                raise RuntimeError(f"{apk.name} failed apksigner verification:\n{raw_out}")
            seen_certs.add(digest)
            if expected_norm and digest != expected_norm:
                raise RuntimeError(
                    f"{apk.name} signing cert SHA-256 ({digest}) does not match expected ({expected_norm})"
                )

        entries.append((apk.name, sha256_file(apk)))

    if len(seen_certs) > 1:
        raise RuntimeError(f"Inconsistent signing certificates across split APKs: {sorted(seen_certs)}")

    cert_sha256 = next(iter(seen_certs), None)
    sums_path = out_dir / "SHA256SUMS"
    # Preserve only existing current-semver Desktop Daemon bundle entries so
    # stale/missing files are pruned automatically.
    merged: Dict[str, str] = {}
    if sums_path.is_file():
        for raw_line in sums_path.read_text(encoding="utf-8").splitlines():
            parts = raw_line.strip().split()
            if (
                len(parts) == 2
                and re.fullmatch(r"[0-9a-fA-F]{64}", parts[0])
                and parts[1] != "SHA256SUMS"
                and "/" not in parts[1]
                and "\\" not in parts[1]
                and not parts[1].endswith(".apk")
                and parts[1].startswith(f"kiteon-daemon-{semver}-")
                and (out_dir / parts[1]).is_file()
            ):
                merged[parts[1]] = parts[0].lower()
    for name, digest in entries:
        merged[name] = digest
    ordered_sums = [(name, merged[name]) for name in sorted(merged.keys())]
    sums_path.write_text(format_sha256sums(ordered_sums), encoding="utf-8", newline="\n")

    md_path = out_dir / "RELEASE-CHECKSUMS.md"
    md_path.write_text(
        format_markdown_checksums(
            semver,
            build_number,
            entries,
            cert_sha256,
            signatures_verified=signatures_verified,
        ),
        encoding="utf-8",
        newline="\n",
    )
    return entries, cert_sha256


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Build and verify signed Kiteon Android release APKs")
    parser.add_argument("--repo-root", default=None, help="Repository root (defaults to parent of tools/)")
    parser.add_argument("--out-dir", default=None, help="Output directory (defaults to scratch/release-v<version>)")
    parser.add_argument(
        "--verify-only",
        metavar="DIR",
        default=None,
        help="Skip flutter build and verify existing canonical APKs in DIR",
    )
    parser.add_argument(
        "--expected-cert-sha256",
        default=None,
        help="Optional 64-hex SHA-256 certificate fingerprint to pin against",
    )
    parser.add_argument(
        "--allow-missing-apksigner",
        action="store_true",
        help="Allow running without apksigner (checksum & artifact scan only)",
    )
    parser.add_argument(
        "--allow-dirty",
        action="store_true",
        help="Allow building from a dirty git working tree (appends -dirty to KITEON_BUILD_SHA)",
    )
    parser.add_argument(
        "--verify-tag-push",
        nargs=3,
        metavar=("REMOTE_REF", "LOCAL_SHA", "REMOTE_SHA"),
        default=None,
        help="Verify release-tag immutability, confirmation, version/changelog parity, and green remote CI (for pre-push hook)",
    )
    args = parser.parse_args(argv)

    repo_root = Path(args.repo_root).resolve() if args.repo_root else Path(__file__).resolve().parent.parent
    if args.verify_tag_push:
        remote_ref, local_sha, remote_sha = args.verify_tag_push
        verify_release_tag_push(
            repo_root,
            remote_ref,
            local_sha,
            remote_sha,
            confirm_release=os.environ.get("KITEON_CONFIRM_RELEASE") == "1",
            skip_ci_check=os.environ.get("KITEON_SKIP_CI_CHECK") == "1",
        )
        return 0

    mobile_dir = repo_root / "apps" / "mobile"
    semver, build_number = read_mobile_version(mobile_dir / "pubspec.yaml")

    if args.verify_only:
        out_dir = Path(args.verify_only).resolve()
    else:
        out_dir = Path(args.out_dir).resolve() if args.out_dir else (repo_root / "scratch" / f"release-v{semver}")
        build_split_apks(
            repo_root,
            mobile_dir,
            semver,
            build_number,
            out_dir,
            allow_dirty=args.allow_dirty,
        )

    entries, cert = verify_release_dir(
        out_dir,
        semver,
        build_number,
        expected_cert_sha256=args.expected_cert_sha256,
        require_apksigner=not args.allow_missing_apksigner,
    )

    if cert is None:
        print(f"[release-apk] OK (checksum & entry scan ONLY — signatures NOT verified) ({len(entries)} APK(s)) in {out_dir}")
    else:
        print(f"[release-apk] OK — verified {len(entries)} APK(s) in {out_dir}")
    for name, digest in entries:
        print(f"  {digest}  {name}")
    if cert:
        print(f"  Signing cert SHA-256: {cert}")
    print(f"[release-apk] Wrote {out_dir / 'SHA256SUMS'} and {out_dir / 'RELEASE-CHECKSUMS.md'}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"[release-apk] ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
