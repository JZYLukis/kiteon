#!/usr/bin/env python3
"""Kiteon cross-platform portable Desktop Daemon bundle builder & verifier.

Builds a self-contained, zero-clone portable bundle (`.zip` and `.tar.gz`,
requiring only Node.js 22+) containing `@kiteon/daemon`, `@kiteon/protocol`,
`@kiteon/adapter-sdk`, `@kiteon/adapter-zcode`, `@kiteon/bridge-paseo`,
`@kiteon/bridge-opencode`, `@kiteon/bridge-qwen`, production-only runtime `node_modules/`, self-hosted
`@kiteon/relay` deploy files, and double-click / CLI launchers for Windows,
macOS, and Linux.

Usage:
  python tools/build_daemon_bundle.py
  python tools/build_daemon_bundle.py --skip-build --out-dir scratch/release-v1.0.0
  python tools/build_daemon_bundle.py --verify-only scratch/release-v1.0.0
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
import zipfile
from collections import deque
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Set, Tuple

# Fixed deterministic archive timestamp: 2026-01-01T00:00:00Z
FIXED_MTIME_EPOCH = 1767225600
FIXED_ZIP_DATE_TIME = (2026, 1, 1, 0, 0, 0)

# Workspace packages bundled inside `node_modules/@kiteon/<short>`
BUNDLED_WORKSPACES: Tuple[Tuple[str, str], ...] = (
    ("@kiteon/protocol", "packages/protocol"),
    ("@kiteon/adapter-sdk", "packages/adapter-sdk"),
    ("@kiteon/adapter-zcode", "packages/adapters/zcode-acp"),
    ("@kiteon/daemon", "packages/daemon"),
    ("@kiteon/bridge-paseo", "packages/bridges/paseo"),
    ("@kiteon/bridge-opencode", "packages/bridges/opencode"),
    ("@kiteon/bridge-qwen", "packages/bridges/qwen"),
)

# Forbidden path fragments that must never ship inside a public portable bundle
FORBIDDEN_BUNDLE_ENTRY_RE = re.compile(
    r"(?:^|/)(?:\.git|scratch|key\.properties|\.privacy-local-patterns|dist/test|node_modules/typescript|node_modules/@types)(?:/|$)",
    re.IGNORECASE,
)

SKIP_EXT_DEP_DIRS: Set[str] = {
    ".git",
    ".github",
    "node_modules",
    "test",
    "tests",
    "__tests__",
    "coverage",
    "docs",
    "example",
    "examples",
}

EXECUTABLE_REL_PATHS: Set[str] = {
    "start-kiteon-daemon.sh",
    "start-kiteon-daemon.command",
    "bin/kiteon-daemon.mjs",
    "bin/zcode-acp.mjs",
}


def read_root_version(repo_root: Path) -> str:
    pkg = json.loads((repo_root / "package.json").read_text(encoding="utf-8"))
    ver = str(pkg.get("version", "")).strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?", ver):
        raise ValueError(f"Invalid SemVer in root package.json: {ver!r}")
    return ver


def canonical_bundle_names(semver: str) -> Tuple[str, str]:
    return (
        f"kiteon-daemon-{semver}-portable.zip",
        f"kiteon-daemon-{semver}-portable.tar.gz",
    )


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest().lower()


def resolve_external_prod_dependencies(repo_root: Path) -> List[Tuple[str, Path]]:
    """Walk production-only external dependencies of the bundled Kiteon packages."""
    root_nm = repo_root / "node_modules"
    if not root_nm.is_dir():
        raise FileNotFoundError(f"Missing node_modules at {root_nm}. Run 'npm ci' first.")

    bundled_names = {name for name, _ in BUNDLED_WORKSPACES}
    visited: Set[str] = set()
    resolved: Dict[str, Path] = {}
    queue: deque[Tuple[str, Path]] = deque()

    def enqueue_deps(pkg_json_path: Path, search_roots: Sequence[Path]) -> None:
        if not pkg_json_path.is_file():
            return
        data = json.loads(pkg_json_path.read_text(encoding="utf-8"))
        deps = data.get("dependencies") or {}
        if not isinstance(deps, dict):
            return
        for dep_name in sorted(deps.keys()):
            if dep_name in bundled_names or dep_name in visited:
                continue
            found_dir: Optional[Path] = None
            for base in search_roots:
                cand = base / Path(*dep_name.split("/"))
                if cand.is_dir() and (cand / "package.json").is_file():
                    found_dir = cand.resolve()
                    break
            if found_dir is None:
                raise FileNotFoundError(
                    f"Required production dependency '{dep_name}' (from {pkg_json_path}) not found in node_modules"
                )
            visited.add(dep_name)
            resolved[dep_name] = found_dir
            queue.append((dep_name, found_dir))

    for _, rel in BUNDLED_WORKSPACES:
        ws_dir = repo_root / rel
        enqueue_deps(ws_dir / "package.json", [ws_dir / "node_modules", root_nm])

    while queue:
        _, dep_dir = queue.popleft()
        enqueue_deps(dep_dir / "package.json", [dep_dir / "node_modules", root_nm])

    return [(name, resolved[name]) for name in sorted(resolved.keys())]


def _copy_tree_filtered(
    src: Path,
    dst: Path,
    *,
    skip_dirs: Set[str] = frozenset(),
    skip_suffixes: Tuple[str, ...] = (".map", ".tsbuildinfo"),
) -> None:
    dst.mkdir(parents=True, exist_ok=True)
    for root, dirs, files in os.walk(src, followlinks=True):
        root_path = Path(root)
        rel = root_path.relative_to(src)
        dirs[:] = sorted(d for d in dirs if d not in skip_dirs)
        target_dir = dst / rel
        target_dir.mkdir(parents=True, exist_ok=True)
        for fname in sorted(files):
            if any(fname.endswith(suf) for suf in skip_suffixes):
                continue
            src_file = root_path / fname
            if not src_file.is_file():
                continue
            shutil.copy2(src_file, target_dir / fname)


def _write_text_file(path: Path, content: str, *, newline: str = "\n") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8", newline=newline)


def _launcher_daemon_mjs() -> str:
    return (
        "#!/usr/bin/env node\n"
        "const major = Number(process.versions.node.split('.')[0] || '0');\n"
        "if (!Number.isInteger(major) || major < 22) {\n"
        "  console.error(\n"
        "    `[kiteon-daemon] Node.js 22+ is required (detected ${process.version}). ` +\n"
        "      'Install Node.js LTS from https://nodejs.org/\\n' +\n"
        "      `[kiteon-daemon] 需要 Node.js 22+（当前版本 ${process.version}），请前往 https://nodejs.org/ 安装。`\n"
        "  );\n"
        "  process.exit(1);\n"
        "}\n"
        "await import('../node_modules/@kiteon/daemon/dist/src/cli.js');\n"
    )


def _launcher_zcode_mjs() -> str:
    return (
        "#!/usr/bin/env node\n"
        "const major = Number(process.versions.node.split('.')[0] || '0');\n"
        "if (!Number.isInteger(major) || major < 22) {\n"
        "  console.error(`[zcode-acp] Node.js 22+ is required (detected ${process.version}).`);\n"
        "  process.exit(1);\n"
        "}\n"
        "await import('../node_modules/@kiteon/adapter-zcode/dist/src/cli.js');\n"
    )


def _launcher_windows_bat() -> str:
    return (
        "@echo off\n"
        "setlocal\n"
        "cd /d \"%~dp0\"\n"
        "where node >nul 2>nul\n"
        "if errorlevel 1 (\n"
        "  echo [Kiteon] Node.js 22+ was not found on PATH.\n"
        "  echo [Kiteon] Please install Node.js 22 LTS from https://nodejs.org/\n"
        "  echo [Kiteon] 未检测到 Node.js 22+，请前往 https://nodejs.org/ 下载安装。\n"
        "  pause\n"
        "  exit /b 1\n"
        ")\n"
        "node \"%~dp0bin\\kiteon-daemon.mjs\" %*\n"
        "set EXITCODE=%ERRORLEVEL%\n"
        "if not \"%EXITCODE%\"==\"0\" (\n"
        "  echo.\n"
        "  echo [Kiteon] Daemon exited with code %EXITCODE%.\n"
        "  pause\n"
        ")\n"
        "exit /b %EXITCODE%\n"
    )


def _launcher_posix_sh() -> str:
    return (
        "#!/usr/bin/env bash\n"
        "set -euo pipefail\n"
        "SCRIPT_DIR=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)\"\n"
        "cd \"$SCRIPT_DIR\"\n"
        "if ! command -v node >/dev/null 2>&1; then\n"
        "  echo \"[Kiteon] Node.js 22+ was not found on PATH. Install from https://nodejs.org/\" >&2\n"
        "  exit 1\n"
        "fi\n"
        "exec node \"$SCRIPT_DIR/bin/kiteon-daemon.mjs\" \"$@\"\n"
    )


def _readme_txt(semver: str) -> str:
    return f"""Kiteon Desktop Daemon Portable Bundle (v{semver})
==================================================

Universal E2EE Mobile Cockpit Hub (Apache-2.0, zero telemetry, zero clone required).

Requirements / 运行环境
-----------------------
- Node.js 22 or newer (https://nodejs.org/)

Quick Start / 快速启动
----------------------
- Windows: Double-click "Start Kiteon Daemon.bat" (or run `node bin/kiteon-daemon.mjs`).
- macOS:   Double-click "start-kiteon-daemon.command" (or run `./start-kiteon-daemon.sh`).
- Linux:   Run `./start-kiteon-daemon.sh` (or `node bin/kiteon-daemon.mjs`).

What happens on launch:
1. Starts the local E2EE WebSocket hub on port 8765 (LAN) and the loopback-only
   browser console on http://127.0.0.1:8766 (protected by a single-use launch token).
2. On Windows and macOS, shows a lightweight zero-binary system tray indicator
   (pass `--no-tray` to disable; Linux/SSH/CI fall back cleanly to headless mode).
3. Use the browser console to scan the pairing QR code, auto-discover local hosts
   (Paseo Desktop Bridge, OpenCode Server Bridge, Qwen Code Server Bridge, agy,
   zcode-acp, or standard ACP CLIs such as Qwen, Kimi, Qoder, CodeBuddy, iFlow, Trae),
   mount one or multiple connectors simultaneously (`--backends ...`),
   configure your personal Blind Relay (`relay/` is bundled here for Cloudflare Workers
   or Docker), and inspect the live Backend Capability Card.

CLI Options:
  node bin/kiteon-daemon.mjs --help

Standalone zcode-acp Adapter (usable in any ACP client):
  node bin/zcode-acp.mjs --help
"""


def _standalone_relay_dockerfile() -> str:
    return (
        "# Self-contained Kiteon Blind Relay image (built directly from the portable bundle)\n"
        "FROM node:22-alpine\n"
        "WORKDIR /app\n"
        "ENV NODE_ENV=production\n"
        "ENV HOST=0.0.0.0\n"
        "ENV PORT=8787\n"
        "ENV RELAY_BASE_PATH=\"\"\n"
        "COPY package.json ./\n"
        "COPY dist ./dist\n"
        "COPY node_modules ./node_modules\n"
        "USER node\n"
        "EXPOSE 8787\n"
        "HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \\\n"
        "  CMD node -e \"const raw=(process.env.RELAY_BASE_PATH||'').trim().replace(/\\/+$/,'');const bp=raw&&raw!=='/'?(raw.startsWith('/')?raw:'/'+raw):'';fetch('http://127.0.0.1:'+(process.env.PORT||8787)+bp+'/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))\"\n"
        "CMD [\"node\", \"dist/src/cli.js\"]\n"
    )


def _standalone_relay_compose() -> str:
    return (
        "services:\n"
        "  kiteon-relay:\n"
        "    build:\n"
        "      context: .\n"
        "      dockerfile: Dockerfile\n"
        "    restart: unless-stopped\n"
        "    ports:\n"
        "      - \"127.0.0.1:8787:8787\"\n"
        "    environment:\n"
        "      HOST: \"0.0.0.0\"\n"
        "      PORT: \"8787\"\n"
        "      RELAY_BASE_PATH: \"${RELAY_BASE_PATH:-}\"\n"
        "      RELAY_ACCESS_TOKEN: \"${RELAY_ACCESS_TOKEN:-}\"\n"
        "      RELAY_MAX_CHANNELS: \"${RELAY_MAX_CHANNELS:-64}\"\n"
        "      RELAY_MAX_CLIENTS_PER_CHANNEL: \"${RELAY_MAX_CLIENTS_PER_CHANNEL:-16}\"\n"
    )


def stage_portable_bundle(repo_root: Path, stage_dir: Path, semver: str) -> Path:
    """Populate `stage_dir / kiteon-daemon-<semver>` with a self-contained portable runtime."""
    bundle_root = stage_dir / f"kiteon-daemon-{semver}"
    if bundle_root.exists():
        shutil.rmtree(bundle_root)
    bundle_root.mkdir(parents=True, exist_ok=True)

    # 1. Stage workspace packages directly inside node_modules/@kiteon/* (no symlinks)
    for pkg_name, rel_path in BUNDLED_WORKSPACES:
        src_pkg = repo_root / rel_path
        src_dist = src_pkg / "dist" / "src"
        if not src_dist.is_dir():
            raise FileNotFoundError(
                f"Missing compiled output at {src_dist}. Run 'npm run build' first."
            )
        dst_pkg = bundle_root / "node_modules" / Path(*pkg_name.split("/"))
        dst_pkg.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_pkg / "package.json", dst_pkg / "package.json")
        if (src_pkg / "README.md").is_file():
            shutil.copy2(src_pkg / "README.md", dst_pkg / "README.md")
        _copy_tree_filtered(src_dist, dst_pkg / "dist" / "src")

    # 2. Stage production-only external runtime dependencies
    ext_deps = resolve_external_prod_dependencies(repo_root)
    for dep_name, dep_src in ext_deps:
        dst_dep = bundle_root / "node_modules" / Path(*dep_name.split("/"))
        _copy_tree_filtered(dep_src, dst_dep, skip_dirs=SKIP_EXT_DEP_DIRS)

    # 3. Stage self-hosted blind relay deployment files (self-contained for zero-clone Cloudflare/Docker setup)
    relay_src = repo_root / "packages" / "relay"
    relay_dst = bundle_root / "relay"
    relay_dst.mkdir(parents=True, exist_ok=True)
    for fname in (
        "package.json",
        "tsconfig.json",
        "wrangler.toml",
        "README.md",
        "README.zh-CN.md",
    ):
        fp = relay_src / fname
        if fp.is_file():
            shutil.copy2(fp, relay_dst / fname)
    if (relay_src / "src").is_dir():
        _copy_tree_filtered(relay_src / "src", relay_dst / "src")
    if (relay_src / "dist" / "src").is_dir():
        _copy_tree_filtered(relay_src / "dist" / "src", relay_dst / "dist" / "src")
    # Provide self-contained Docker build files & minimal runtime deps (ws + @kiteon/protocol)
    _write_text_file(relay_dst / "Dockerfile", _standalone_relay_dockerfile(), newline="\n")
    _write_text_file(relay_dst / "docker-compose.yml", _standalone_relay_compose(), newline="\n")
    _copy_tree_filtered(
        bundle_root / "node_modules" / "@kiteon" / "protocol",
        relay_dst / "node_modules" / "@kiteon" / "protocol",
    )
    if (bundle_root / "node_modules" / "ws").is_dir():
        _copy_tree_filtered(
            bundle_root / "node_modules" / "ws",
            relay_dst / "node_modules" / "ws",
        )

    # 4. Stage launchers, legal notices, and bilingual README
    _write_text_file(bundle_root / "bin" / "kiteon-daemon.mjs", _launcher_daemon_mjs(), newline="\n")
    _write_text_file(bundle_root / "bin" / "zcode-acp.mjs", _launcher_zcode_mjs(), newline="\n")
    _write_text_file(bundle_root / "Start Kiteon Daemon.bat", _launcher_windows_bat(), newline="\r\n")
    _write_text_file(bundle_root / "start-kiteon-daemon.sh", _launcher_posix_sh(), newline="\n")
    _write_text_file(bundle_root / "start-kiteon-daemon.command", _launcher_posix_sh(), newline="\n")
    _write_text_file(bundle_root / "README.txt", _readme_txt(semver), newline="\n")

    for doc_name in ("LICENSE", "NOTICE", "THIRD-PARTY-NOTICES.md"):
        src_doc = repo_root / doc_name
        if src_doc.is_file():
            shutil.copy2(src_doc, bundle_root / doc_name)

    return bundle_root


def _iter_sorted_files(bundle_root: Path) -> List[Tuple[Path, str]]:
    items: List[Tuple[Path, str]] = []
    for root, dirs, files in os.walk(bundle_root):
        dirs.sort()
        files.sort()
        root_path = Path(root)
        for fname in files:
            abs_file = root_path / fname
            rel_posix = abs_file.relative_to(bundle_root).as_posix()
            items.append((abs_file, rel_posix))
    items.sort(key=lambda pair: pair[1])
    return items


def write_deterministic_zip(bundle_root: Path, zip_path: Path) -> None:
    prefix = bundle_root.name
    zip_path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for abs_file, rel_posix in _iter_sorted_files(bundle_root):
            arcname = f"{prefix}/{rel_posix}"
            info = zipfile.ZipInfo(filename=arcname, date_time=FIXED_ZIP_DATE_TIME)
            info.compress_type = zipfile.ZIP_DEFLATED
            mode = 0o755 if rel_posix in EXECUTABLE_REL_PATHS else 0o644
            info.external_attr = (0o100000 | mode) << 16
            zf.writestr(info, abs_file.read_bytes())


def write_deterministic_tar_gz(bundle_root: Path, tar_gz_path: Path) -> None:
    prefix = bundle_root.name
    tar_gz_path.parent.mkdir(parents=True, exist_ok=True)
    with tar_gz_path.open("wb") as raw_out:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw_out, compresslevel=9, mtime=0) as gz:
            with tarfile.open(fileobj=gz, mode="w", format=tarfile.PAX_FORMAT) as tf:
                for abs_file, rel_posix in _iter_sorted_files(bundle_root):
                    data = abs_file.read_bytes()
                    ti = tarfile.TarInfo(name=f"{prefix}/{rel_posix}")
                    ti.size = len(data)
                    ti.mtime = FIXED_MTIME_EPOCH
                    ti.mode = 0o755 if rel_posix in EXECUTABLE_REL_PATHS else 0o644
                    ti.uid = 0
                    ti.gid = 0
                    ti.uname = ""
                    ti.gname = ""
                    tf.addfile(ti, io.BytesIO(data))


def scan_archive_entries(archive_path: Path) -> List[str]:
    """Return any forbidden, symlink, or path-traversal entry names inside a bundle archive."""
    issues: List[str] = []
    if archive_path.suffix == ".zip":
        with zipfile.ZipFile(archive_path, "r") as zf:
            for info in zf.infolist():
                name = info.filename
                if name.startswith("/") or ".." in Path(name).parts:
                    issues.append(f"traversal:{name}")
                # Check Unix symlink mode bits in zip external_attr
                unix_mode = (info.external_attr >> 16) & 0o170000
                if unix_mode == 0o120000:
                    issues.append(f"symlink:{name}")
                if FORBIDDEN_BUNDLE_ENTRY_RE.search(name):
                    issues.append(f"forbidden:{name}")
    else:
        with tarfile.open(archive_path, "r:gz") as tf:
            for member in tf.getmembers():
                name = member.name
                if name.startswith("/") or ".." in Path(name).parts:
                    issues.append(f"traversal:{name}")
                if member.issym() or member.islnk():
                    issues.append(f"symlink:{name}")
                if FORBIDDEN_BUNDLE_ENTRY_RE.search(name):
                    issues.append(f"forbidden:{name}")
    return issues


def smoke_test_extracted_bundle(zip_path: Path, semver: str) -> None:
    """Extract the portable zip into a clean temp dir and verify CLI help + live loopback boot."""
    node_bin = shutil.which("node")
    if not node_bin:
        raise FileNotFoundError("node executable not found on PATH for portable bundle smoke test")

    with tempfile.TemporaryDirectory(prefix="kiteon-bundle-smoke-") as tmp_str:
        tmp_dir = Path(tmp_str)
        with zipfile.ZipFile(zip_path, "r") as zf:
            zf.extractall(tmp_dir)

        root = tmp_dir / f"kiteon-daemon-{semver}"
        entry = root / "bin" / "kiteon-daemon.mjs"
        if not entry.is_file():
            raise FileNotFoundError(f"Missing bundle entry point after extract: {entry}")

        # 1. Verify --help runs cleanly outside the monorepo
        help_res = subprocess.run(
            [node_bin, str(entry), "--help"],
            cwd=str(root),
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=20,
        )
        if help_res.returncode != 0 or "Kiteon Daemon" not in help_res.stdout:
            raise RuntimeError(
                f"Portable bundle --help failed (rc={help_res.returncode}): {help_res.stderr or help_res.stdout}"
            )

        # 2. Verify live startup, /health endpoint, loopback console hardening, and clean shutdown
        data_dir = tmp_dir / "runtime-data"
        proc = subprocess.Popen(
            [
                node_bin,
                str(entry),
                "--host",
                "127.0.0.1",
                "--port",
                "0",
                "--console-port",
                "0",
                "--data-dir",
                str(data_dir),
                "--no-tray",
                "--no-open",
                "--no-qr",
            ],
            cwd=str(root),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        ws_port: Optional[int] = None
        console_port: Optional[int] = None
        captured_lines: List[str] = []
        deadline = time.monotonic() + 15.0
        try:
            assert proc.stdout is not None
            while time.monotonic() < deadline and (ws_port is None or console_port is None):
                line = proc.stdout.readline()
                if not line:
                    if proc.poll() is not None:
                        break
                    time.sleep(0.05)
                    continue
                captured_lines.append(line.strip())
                m_ws = re.search(r"Listening on 127\.0\.0\.1:(\d+)/ws", line)
                if m_ws:
                    ws_port = int(m_ws.group(1))
                m_con = re.search(r"Local Console: http://127\.0\.0\.1:(\d+)", line)
                if m_con:
                    console_port = int(m_con.group(1))

            if ws_port is None or console_port is None:
                err_out = proc.stderr.read() if proc.stderr else ""
                raise RuntimeError(
                    f"Portable daemon did not report bound ports within timeout.\n"
                    f"stdout: {captured_lines}\nstderr: {err_out}"
                )

            with urllib.request.urlopen(f"http://127.0.0.1:{ws_port}/health", timeout=5) as resp:
                health = json.loads(resp.read().decode("utf-8"))
                if not health.get("ok"):
                    raise RuntimeError(f"Unexpected /health payload: {health}")

            # Verify console requires auth (401) and emits strict security headers
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{console_port}/", timeout=5)
                raise RuntimeError("Console root unexpectedly returned 200 without session cookie")
            except urllib.error.HTTPError as http_err:
                if http_err.code != 401:
                    raise RuntimeError(f"Expected 401 from unauthenticated console root, got {http_err.code}")
                csp = http_err.headers.get("Content-Security-Policy", "")
                if "default-src 'self'" not in csp or "frame-ancestors 'none'" not in csp:
                    raise RuntimeError(f"Missing strict CSP header on console response: {csp!r}")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)

        # Verify standalone zcode-acp binary & bundled bridge ESM imports resolve cleanly
        zcode_check = subprocess.run(
            [node_bin, str(root / "bin" / "zcode-acp.mjs"), "--help"],
            cwd=str(root),
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if zcode_check.returncode != 0:
            raise RuntimeError(
                f"Portable bin/zcode-acp.mjs --help failed (rc={zcode_check.returncode}): {zcode_check.stderr}"
            )
        bridge_check = subprocess.run(
            [
                node_bin,
                "--input-type=module",
                "-e",
                (
                    "import * as p from '@kiteon/bridge-paseo';"
                    "import * as o from '@kiteon/bridge-opencode';"
                    "import * as q from '@kiteon/bridge-qwen';"
                    "if (typeof p.createPaseoBridgeBackend !== 'function' || "
                    "typeof o.createOpenCodeBridgeBackend !== 'function' || "
                    "typeof q.createQwenBridgeBackend !== 'function') process.exit(2);"
                ),
            ],
            cwd=str(root),
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if bridge_check.returncode != 0:
            raise RuntimeError(
                f"Portable bridge ESM import verification failed (rc={bridge_check.returncode}): {bridge_check.stderr}"
            )


def format_sha256sums(entries: Sequence[Tuple[str, str]]) -> str:
    return "".join(f"{digest}  {filename}\n" for filename, digest in entries)


def format_daemon_markdown_checksums(semver: str, entries: Sequence[Tuple[str, str]]) -> str:
    lines = [
        f"### Desktop Daemon Portable Bundle Checksums (`v{semver}`)",
        "",
        "Requires **Node.js 22+** (Windows / macOS / Linux, zero git clone required).",
        "",
        "| Bundle | SHA-256 |",
        "| :--- | :--- |",
    ]
    for filename, digest in entries:
        lines.append(f"| `{filename}` | `{digest}` |")
    return "\n".join(lines) + "\n"


def verify_daemon_bundle_dir(
    out_dir: Path,
    semver: str,
    *,
    run_smoke: bool = True,
    update_combined_sha256sums: bool = False,
) -> List[Tuple[str, str]]:
    zip_name, tar_name = canonical_bundle_names(semver)
    archives = [out_dir / zip_name, out_dir / tar_name]
    for arc in archives:
        if not arc.is_file():
            raise FileNotFoundError(f"Missing portable daemon bundle: {arc}")
        issues = scan_archive_entries(arc)
        if issues:
            raise RuntimeError(f"{arc.name} failed archive hygiene scan: {', '.join(issues[:5])}")

    if run_smoke:
        smoke_test_extracted_bundle(archives[0], semver)

    entries = [(arc.name, sha256_file(arc)) for arc in archives]
    (out_dir / "DAEMON-SHA256SUMS").write_text(
        format_sha256sums(entries), encoding="utf-8", newline="\n"
    )
    (out_dir / "DAEMON-RELEASE-CHECKSUMS.md").write_text(
        format_daemon_markdown_checksums(semver, entries), encoding="utf-8", newline="\n"
    )

    if update_combined_sha256sums:
        combined: Dict[str, str] = {}
        sums_path = out_dir / "SHA256SUMS"
        if sums_path.is_file():
            for raw_line in sums_path.read_text(encoding="utf-8").splitlines():
                parts = raw_line.strip().split()
                if len(parts) == 2 and re.fullmatch(r"[0-9a-fA-F]{64}", parts[0]):
                    combined[parts[1]] = parts[0].lower()
        for name, digest in entries:
            combined[name] = digest
        ordered = sorted(combined.items(), key=lambda kv: kv[0])
        sums_path.write_text(format_sha256sums(ordered), encoding="utf-8", newline="\n")

    return entries


def build_daemon_bundles(
    repo_root: Path,
    out_dir: Path,
    semver: str,
    *,
    skip_build: bool = False,
) -> Tuple[Path, Path]:
    if not skip_build:
        npm_bin = shutil.which("npm.cmd") or shutil.which("npm")
        if not npm_bin:
            raise FileNotFoundError("npm executable not found on PATH")
        cmd = [npm_bin, "run", "build"]
        if os.name == "nt" and npm_bin.lower().endswith(".cmd"):
            cmd = ["cmd.exe", "/c", *cmd]
        print(f"[daemon-bundle] Running: {' '.join(cmd)}")
        res = subprocess.run(cmd, cwd=str(repo_root))
        if res.returncode != 0:
            raise RuntimeError(f"npm run build failed with exit code {res.returncode}")

    zip_name, tar_name = canonical_bundle_names(semver)
    out_dir.mkdir(parents=True, exist_ok=True)
    zip_path = out_dir / zip_name
    tar_path = out_dir / tar_name

    with tempfile.TemporaryDirectory(prefix="kiteon-daemon-stage-") as stage_str:
        bundle_root = stage_portable_bundle(repo_root, Path(stage_str), semver)
        write_deterministic_zip(bundle_root, zip_path)
        write_deterministic_tar_gz(bundle_root, tar_path)

    return zip_path, tar_path


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Build and verify cross-platform Kiteon Desktop Daemon portable bundles"
    )
    parser.add_argument("--repo-root", default=None, help="Repository root (defaults to parent of tools/)")
    parser.add_argument(
        "--out-dir",
        default=None,
        help="Output directory (defaults to scratch/release-v<version>)",
    )
    parser.add_argument("--skip-build", action="store_true", help="Skip 'npm run build' before staging")
    parser.add_argument(
        "--verify-only",
        metavar="DIR",
        default=None,
        help="Verify existing canonical portable bundles inside DIR",
    )
    parser.add_argument("--skip-smoke", action="store_true", help="Skip live Node extract smoke test")
    parser.add_argument(
        "--update-combined-sha256sums",
        action="store_true",
        help="Merge daemon bundle hashes into SHA256SUMS alongside existing release APKs",
    )
    args = parser.parse_args(argv)

    repo_root = Path(args.repo_root).resolve() if args.repo_root else Path(__file__).resolve().parent.parent
    semver = read_root_version(repo_root)

    if args.verify_only:
        out_dir = Path(args.verify_only).resolve()
    else:
        out_dir = (
            Path(args.out_dir).resolve()
            if args.out_dir
            else (repo_root / "scratch" / f"release-v{semver}")
        )
        build_daemon_bundles(repo_root, out_dir, semver, skip_build=args.skip_build)

    entries = verify_daemon_bundle_dir(
        out_dir,
        semver,
        run_smoke=not args.skip_smoke,
        update_combined_sha256sums=args.update_combined_sha256sums,
    )
    print(f"[daemon-bundle] OK — verified {len(entries)} portable bundle(s) in {out_dir}")
    for name, digest in entries:
        print(f"  {digest}  {name}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"[daemon-bundle] ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
