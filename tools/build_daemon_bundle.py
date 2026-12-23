#!/usr/bin/env python3
"""Kiteon cross-platform portable Desktop Daemon bundle builder & verifier.

Builds a self-contained, zero-clone portable bundle (`.zip` and `.tar.gz`,
requiring only Node.js 22+) containing `@kiteon/daemon`, `@kiteon/protocol`,
`@kiteon/adapter-sdk`, `@kiteon/bridge-sdk`, `@kiteon/adapter-zcode`, `@kiteon/bridge-paseo`,
`@kiteon/bridge-opencode`, `@kiteon/bridge-qwen`, `@kiteon/bridge-orca`, production-only runtime `node_modules/`, self-hosted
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
    ("@kiteon/bridge-sdk", "packages/bridge-sdk"),
    ("@kiteon/adapter-zcode", "packages/adapters/zcode-acp"),
    ("@kiteon/daemon", "packages/daemon"),
    ("@kiteon/bridge-paseo", "packages/bridges/paseo"),
    ("@kiteon/bridge-opencode", "packages/bridges/opencode"),
    ("@kiteon/bridge-qwen", "packages/bridges/qwen"),
    ("@kiteon/bridge-orca", "packages/bridges/orca"),
)

# Forbidden path fragments that must never ship inside a public portable bundle
FORBIDDEN_BUNDLE_ENTRY_RE = re.compile(
    r"(?:^|/)(?:"
    r"\.git|scratch|key\.properties|\.privacy-local-patterns[^/]*|"
    r"dist/test|node_modules/typescript|node_modules/@types|"
    r"\.env(?:\.[^/]+)?|id_rsa(?:\.pub)?|id_ed25519(?:\.pub)?|"
    r"[^/]+\.(?:pem|key|p12|pfx|jks|keystore)"
    r")(?:/|$)",
    re.IGNORECASE,
)
WINDOWS_DRIVE_PREFIX_RE = re.compile(r"^[A-Za-z]:")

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


def canonical_win_standalone_name(semver: str) -> str:
    return f"kiteon-daemon-{semver}-win-x64.zip"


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
    contain_within: Optional[Path] = None,
) -> None:
    dst.mkdir(parents=True, exist_ok=True)
    allowed_root = contain_within.resolve() if contain_within is not None else src.resolve()
    visited_dirs: Set[Tuple[int, int]] = set()
    for root, dirs, files in os.walk(src, followlinks=True):
        root_path = Path(root)
        real_root = root_path.resolve()
        try:
            real_root.relative_to(allowed_root)
        except ValueError as exc:
            raise RuntimeError(f"Refusing to follow symlink escaping allowed root: {root_path} -> {real_root}") from exc
        st = os.stat(real_root)
        dir_key = (st.st_dev, st.st_ino)
        if dir_key in visited_dirs:
            dirs[:] = []
            continue
        visited_dirs.add(dir_key)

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
            real_file = src_file.resolve()
            try:
                real_file.relative_to(allowed_root)
            except ValueError as exc:
                raise RuntimeError(
                    f"Refusing to bundle symlink escaping allowed root: {src_file} -> {real_file}"
                ) from exc
            shutil.copy2(real_file, target_dir / fname)


def _write_text_file(path: Path, content: str, *, newline: str = "\n", utf8_bom: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    encoding = "utf-8-sig" if utf8_bom else "utf-8"
    path.write_text(content, encoding=encoding, newline=newline)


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


def _launcher_hidden_ps1(*, is_standalone: bool) -> str:
    root_expr = "Split-Path -Parent $appDir" if is_standalone else "$appDir"
    bat_name = "Start Kiteon.bat" if is_standalone else "Start Kiteon Daemon.bat"
    return (
        "param([switch]$NoOpen, [string]$DataDir = '', [string]$HostAddr = '', [int]$Port = -1, [int]$ConsolePort = -1)\n"
        "$ErrorActionPreference = 'Stop'\n"
        "$ProgressPreference = 'SilentlyContinue'\n"
        "$binDir = $PSScriptRoot\n"
        "$appDir = Split-Path -Parent $binDir\n"
        f"$bundleRoot = {root_expr}\n"
        "$bundledNode = Join-Path $appDir 'runtime\\node\\node.exe'\n"
        "$nodeExe = $null\n"
        "if (Test-Path -LiteralPath $bundledNode -PathType Leaf) {\n"
        "  $nodeExe = $bundledNode\n"
        "} else {\n"
        "  $cmd = Get-Command node.exe -ErrorAction SilentlyContinue\n"
        "  if ($cmd) { $nodeExe = $cmd.Source }\n"
        "}\n"
        "function Show-KiteonError([string]$msg) {\n"
        "  try {\n"
        "    if ([Environment]::UserInteractive -and (-not $env:KITEON_NO_DIALOG) -and (-not $env:CI)) {\n"
        "      Add-Type -AssemblyName System.Windows.Forms\n"
        "      [System.Windows.Forms.MessageBox]::Show($msg, 'Kiteon', 'OK', 'Error') | Out-Null\n"
        "      return\n"
        "    }\n"
        "  } catch {}\n"
        "  [Console]::Error.WriteLine($msg)\n"
        "}\n"
        "if (-not $nodeExe) {\n"
        "  Show-KiteonError (\"Node.js 22+ was not found.`nDownload the zero-prerequisite Kiteon Windows Standalone bundle, or install Node.js 22 LTS from https://nodejs.org/`n`n未检测到 Node.js 22+。`n推荐直接下载「Kiteon Windows 零环境独立版」（内置运行环境），或前往 https://nodejs.org/ 安装 Node.js 22 LTS。\")\n"
        "  exit 1\n"
        "}\n"
        "$entryScript = Join-Path $binDir 'kiteon-daemon.mjs'\n"
        "if (-not (Test-Path -LiteralPath $entryScript -PathType Leaf)) {\n"
        "  Show-KiteonError \"Missing daemon entrypoint: $entryScript\"\n"
        "  exit 1\n"
        "}\n"
        f"$launcherBat = Join-Path $bundleRoot '{bat_name}'\n"
        "if (Test-Path -LiteralPath $launcherBat -PathType Leaf) {\n"
        "  $env:KITEON_LAUNCHER_PATH = $launcherBat\n"
        "}\n"
        "$env:KITEON_SILENT_LAUNCH = '1'\n"
        "$logDir = if ($DataDir) { $DataDir } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.kiteon\\daemon' }\n"
        "if (-not (Test-Path -LiteralPath $logDir)) {\n"
        "  New-Item -ItemType Directory -Path $logDir -Force | Out-Null\n"
        "}\n"
        "Get-ChildItem -LiteralPath $logDir -Filter 'daemon-launch-*.log' -ErrorAction SilentlyContinue | ForEach-Object {\n"
        "  Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue\n"
        "}\n"
        "$stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmssfff') + '-' + $PID\n"
        "$stdoutLog = Join-Path $logDir (\"daemon-launch-$stamp.out.log\")\n"
        "$stderrLog = Join-Path $logDir (\"daemon-launch-$stamp.err.log\")\n"
        "$normEntry = $entryScript.TrimEnd('\\')\n"
        "$quotedEntry = '\"' + ($normEntry -replace '\"', '\\\"') + '\"'\n"
        "$parts = @($quotedEntry, '--no-qr')\n"
        "if ($DataDir) {\n"
        "  $normData = if ($DataDir -match '^[A-Za-z]:\\\\+$') { $DataDir.Substring(0, 2) + '\\.' } else { $DataDir.TrimEnd('\\') }\n"
        "  $parts += '--data-dir'\n"
        "  $parts += ('\"' + ($normData -replace '\"', '\\\"') + '\"')\n"
        "}\n"
        "if ($HostAddr -and ($HostAddr -match '^[A-Za-z0-9.:-]+$')) { $parts += '--host'; $parts += $HostAddr }\n"
        "if ($Port -ge 0 -and $Port -le 65535) { $parts += '--port'; $parts += [string]$Port }\n"
        "if ($ConsolePort -ge 0 -and $ConsolePort -le 65535) { $parts += '--console-port'; $parts += [string]$ConsolePort }\n"
        "if ($NoOpen) { $parts += '--no-open' }\n"
        "$argLine = $parts -join ' '\n"
        "try {\n"
        "  $proc = Start-Process -FilePath $nodeExe -ArgumentList $argLine -WorkingDirectory $bundleRoot -WindowStyle Hidden -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog -PassThru\n"
        "} catch {\n"
        "  Show-KiteonError \"Failed to start Kiteon: $($_.Exception.Message)`nKiteon 启动失败：$($_.Exception.Message)\"\n"
        "  exit 1\n"
        "}\n"
        "$deadline = [DateTime]::UtcNow.AddMilliseconds(2500)\n"
        "while (-not $proc.HasExited -and [DateTime]::UtcNow -lt $deadline) {\n"
        "  Start-Sleep -Milliseconds 150\n"
        "}\n"
        "if ($proc.HasExited) {\n"
        "  if ($proc.ExitCode -eq 0) {\n"
        "    Remove-Item -LiteralPath $stdoutLog -Force -ErrorAction SilentlyContinue\n"
        "    Remove-Item -LiteralPath $stderrLog -Force -ErrorAction SilentlyContinue\n"
        "    exit 0\n"
        "  }\n"
        "  $errText = ''\n"
        "  if (Test-Path -LiteralPath $stderrLog) {\n"
        "    $errText = (Get-Content -LiteralPath $stderrLog -Encoding UTF8 -Tail 10 -ErrorAction SilentlyContinue) -join \"`n\"\n"
        "  }\n"
        "  if (-not $errText -and (Test-Path -LiteralPath $stdoutLog)) {\n"
        "    $errText = (Get-Content -LiteralPath $stdoutLog -Encoding UTF8 -Tail 10 -ErrorAction SilentlyContinue) -join \"`n\"\n"
        "  }\n"
        "  Show-KiteonError \"Kiteon exited unexpectedly (code $($proc.ExitCode)).`nKiteon 启动异常（退出码 $($proc.ExitCode)）。`n`n$errText\"\n"
        "  exit $proc.ExitCode\n"
        "}\n"
        "Remove-Item -LiteralPath $stdoutLog -Force -ErrorAction SilentlyContinue\n"
        "Remove-Item -LiteralPath $stderrLog -Force -ErrorAction SilentlyContinue\n"
        "exit 0\n"
    )


def _launcher_windows_bat(*, is_standalone: bool = False) -> str:
    bin_rel = "app\\bin" if is_standalone else "bin"
    node_rel = "app\\runtime\\node\\node.exe"
    return (
        "@echo off\n"
        "setlocal\n"
        "title Kiteon\n"
        "cd /d \"%~dp0\"\n"
        "if \"%~1\"==\"\" goto :silent_start\n"
        "goto :foreground_run\n"
        "\n"
        ":silent_start\n"
        "set \"KITEON_PS=%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\"\n"
        "if not exist \"%KITEON_PS%\" set \"KITEON_PS=powershell.exe\"\n"
        "where \"%KITEON_PS%\" >nul 2>nul\n"
        "if errorlevel 1 (\n"
        "  if not exist \"%KITEON_PS%\" goto :foreground_run\n"
        ")\n"
        f"\"%KITEON_PS%\" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"%~dp0{bin_rel}\\launch-hidden.ps1\"\n"
        "exit /b %ERRORLEVEL%\n"
        "\n"
        ":foreground_run\n"
        f"set \"KITEON_NODE=%~dp0{node_rel}\"\n"
        "if exist \"%KITEON_NODE%\" goto :run_node\n"
        "where node >nul 2>nul\n"
        "if errorlevel 1 (\n"
        "  echo [Kiteon] Node.js 22+ was not found on PATH.\n"
        "  echo [Kiteon] Download the zero-prerequisite Kiteon Windows Standalone bundle, or install Node.js 22 LTS from https://nodejs.org/\n"
        "  echo [Kiteon] 未检测到 Node.js 22+，推荐下载 Windows 零环境独立版或前往 https://nodejs.org/ 安装。\n"
        "  pause\n"
        "  exit /b 1\n"
        ")\n"
        "set \"KITEON_NODE=node\"\n"
        "\n"
        ":run_node\n"
        "set \"KITEON_LAUNCHER_PATH=%~f0\"\n"
        f"\"%KITEON_NODE%\" \"%~dp0{bin_rel}\\kiteon-daemon.mjs\" %*\n"
        "set EXITCODE=%ERRORLEVEL%\n"
        "if not \"%EXITCODE%\"==\"0\" (\n"
        "  echo.\n"
        "  echo [Kiteon] Daemon exited with code %EXITCODE%.\n"
        "  pause\n"
        ")\n"
        "exit /b %EXITCODE%\n"
    )


def _win_standalone_readme_txt(semver: str) -> str:
    return f"""Kiteon Desktop Hub — Windows Standalone (v{semver})
==================================================

Zero prerequisites required (includes official OpenJS-signed Node.js 22 runtime).
零前置环境（已内置官方 OpenJS 签名的 Node.js 22 运行时，无需额外安装 Node）。

Quick Start / 快速开始
----------------------
1. Double-click "Start Kiteon.bat".
   双击「Start Kiteon.bat」。
2. Your browser will open the Kiteon setup page automatically, and the Kiteon icon
   will appear in the Windows system tray (no terminal window stays open).
   浏览器将自动打开极简引导页，同时右下角托盘出现 Kiteon 图标（不会残留黑框窗口）。
3. After pairing, enable "Create Desktop Shortcut" or "Start at Login" right in the page.
   配对完成后，可直接在页面一键创建桌面快捷方式或设置开机自启。

Advanced CLI / 调试模式
-----------------------
  "Start Kiteon.bat" --foreground
  "Start Kiteon.bat" --help

All internal files, self-hosted Blind Relay deployment files (`app/relay/`), and open-source
licenses (`app/LICENSE`, `app/NOTICE`, `app/THIRD-PARTY-NOTICES.md`, `app/runtime/node/LICENSE`)
are stored neatly inside the `app/` folder.
"""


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
   pair Orca Desktop Bridge (click "One-Click Connect Local Orca" in the wizard or console
   -> scan QR directly; or expand manual `orca://pair` paste for remote/no-CLI hosts),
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
        _copy_tree_filtered(src_dist, dst_pkg / "dist" / "src", contain_within=repo_root)

    # 2. Stage production-only external runtime dependencies
    ext_deps = resolve_external_prod_dependencies(repo_root)
    for dep_name, dep_src in ext_deps:
        dst_dep = bundle_root / "node_modules" / Path(*dep_name.split("/"))
        _copy_tree_filtered(dep_src, dst_dep, skip_dirs=SKIP_EXT_DEP_DIRS, contain_within=repo_root)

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
    _write_text_file(
        bundle_root / "bin" / "launch-hidden.ps1",
        _launcher_hidden_ps1(is_standalone=False),
        newline="\r\n",
        utf8_bom=True,
    )
    _write_text_file(
        bundle_root / "Start Kiteon Daemon.bat",
        _launcher_windows_bat(is_standalone=False),
        newline="\r\n",
    )
    _write_text_file(bundle_root / "start-kiteon-daemon.sh", _launcher_posix_sh(), newline="\n")
    _write_text_file(bundle_root / "start-kiteon-daemon.command", _launcher_posix_sh(), newline="\n")
    _write_text_file(bundle_root / "README.txt", _readme_txt(semver), newline="\n")

    for doc_name in ("LICENSE", "NOTICE", "THIRD-PARTY-NOTICES.md"):
        src_doc = repo_root / doc_name
        if src_doc.is_file():
            shutil.copy2(src_doc, bundle_root / doc_name)

    return bundle_root


def _win_ps5_env(extra: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    """Build a clean environment for Windows PowerShell 5.1, stripping PSModulePath.

    When invoked from PowerShell 7 (`pwsh`, the default shell on GitHub Actions
    `windows-latest`), inherited `PSModulePath` points to PowerShell 7 .NET Core
    modules and breaks Windows PowerShell 5.1 autoloading of built-in modules
    such as `Microsoft.PowerShell.Security` (`Get-AuthenticodeSignature`).
    """
    env = {k: v for k, v in os.environ.items() if k.upper() != "PSMODULEPATH"}
    if extra:
        env.update(extra)
    return env


def verify_win_node_authenticode(node_exe: Path) -> None:
    """Verify Windows Authenticode signature on node.exe (Status == Valid, OpenJS Foundation)."""
    if os.name != "nt":
        return
    ps_exe = (
        Path(os.environ.get("SYSTEMROOT", r"C:\Windows"))
        / "System32"
        / "WindowsPowerShell"
        / "v1.0"
        / "powershell.exe"
    )
    ps_cmd = str(ps_exe) if ps_exe.is_file() else "powershell.exe"
    script = (
        "$sig = Get-AuthenticodeSignature -LiteralPath $env:KITEON_NODE_EXE; "
        "if (-not $sig) { throw 'Get-AuthenticodeSignature returned null' }; "
        "$subj = if ($sig.SignerCertificate) { [string]$sig.SignerCertificate.Subject } else { '' }; "
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; "
        "Write-Output ('STATUS=' + [string]$sig.Status); "
        "Write-Output ('SUBJECT=' + $subj)"
    )
    res = subprocess.run(
        [ps_cmd, "-NoProfile", "-NonInteractive", "-Command", script],
        env=_win_ps5_env({"KITEON_NODE_EXE": str(node_exe)}),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=20,
        check=False,
    )
    if res.returncode != 0:
        raise RuntimeError(
            f"Authenticode check failed for {node_exe} (rc={res.returncode}): {res.stderr.strip()}"
        )
    status = ""
    subject = ""
    for line in (res.stdout or "").splitlines():
        if line.startswith("STATUS="):
            status = line[len("STATUS=") :].strip()
        elif line.startswith("SUBJECT="):
            subject = line[len("SUBJECT=") :].strip()
    if status != "Valid" or "openjs foundation" not in subject.lower():
        raise RuntimeError(
            f"Embedded node.exe failed OpenJS Authenticode verification "
            f"(status={status!r}, subject={subject!r}): {node_exe}"
        )


def resolve_local_win_node_runtime(
    explicit_node_exe: Optional[Path] = None,
    *,
    verify_authenticode: bool = True,
) -> Tuple[Path, Path]:
    """Locate a verified Windows Node.js 22+ node.exe and its accompanying MIT LICENSE."""
    if explicit_node_exe is not None:
        node_exe = explicit_node_exe.resolve()
    else:
        found = shutil.which("node.exe") or shutil.which("node")
        if not found:
            raise FileNotFoundError(
                "Could not locate local Windows node.exe. Pass --win-node-exe or --download-win-node."
            )
        node_exe = Path(found).resolve()

    if not node_exe.is_file() or node_exe.suffix.lower() != ".exe":
        raise FileNotFoundError(f"Expected Windows node.exe binary, got: {node_exe}")

    # Verify PE header ('MZ') and, when running on Windows, verify Authenticode & major version >= 22
    with node_exe.open("rb") as f:
        magic = f.read(2)
    if magic != b"MZ":
        raise ValueError(f"File is not a valid Windows PE executable: {node_exe}")

    if os.name == "nt":
        if verify_authenticode:
            verify_win_node_authenticode(node_exe)
        ver_res = subprocess.run(
            [str(node_exe), "-v"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=10,
            check=False,
        )
        ver_str = (ver_res.stdout or "").strip()
        m = re.fullmatch(r"v(\d+)\.\d+\.\d+.*", ver_str)
        if ver_res.returncode != 0 or not m or int(m.group(1)) < 22:
            raise RuntimeError(f"Embedded Node runtime must be v22+, got: {ver_str!r} ({node_exe})")

    license_candidates = [
        node_exe.parent / "LICENSE",
        node_exe.parent / "LICENSE.txt",
        node_exe.parent / "LICENSE.md",
    ]
    node_license = next((cand for cand in license_candidates if cand.is_file() and cand.stat().st_size > 0), None)
    if node_license is None:
        raise FileNotFoundError(
            f"Missing official Node.js LICENSE file next to {node_exe}. Required for MIT license compliance."
        )
    return node_exe, node_license


def _verify_shasums_gpg(sums_path: Path, asc_path: Path) -> None:
    """Verify SHASUMS256.txt against SHASUMS256.txt.asc using gpg when Node release keys are trusted."""
    gpg_bin = shutil.which("gpg")
    if not gpg_bin:
        raise FileNotFoundError("gpg executable not found on PATH; cannot verify SHASUMS256.txt.asc")
    res = subprocess.run(
        [gpg_bin, "--verify", str(asc_path), str(sums_path)],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=30,
        check=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"GPG verification of {sums_path.name} failed: {res.stderr.strip()}")


def download_official_win_node_runtime(
    node_version: str,
    cache_dir: Path,
    *,
    verify_authenticode: bool = True,
    verify_gpg: bool = False,
) -> Tuple[Path, Path]:
    """Download official node-v<ver>-win-x64.zip from nodejs.org, verify SHASUMS256.txt (and optional GPG .asc / Windows Authenticode), and extract node.exe + LICENSE."""
    clean_ver = node_version.strip().lstrip("v")
    if not re.fullmatch(r"(?:2[2-9]|[3-9]\d)\.\d+\.\d+", clean_ver):
        raise ValueError(f"Unsupported Node.js version for Windows standalone bundle (need 22+): {node_version!r}")

    zip_name = f"node-v{clean_ver}-win-x64.zip"
    base_url = f"https://nodejs.org/dist/v{clean_ver}"
    target_dir = cache_dir / f"node-v{clean_ver}-win-x64"
    node_exe = target_dir / "node.exe"
    node_license = target_dir / "LICENSE"
    verified_marker = target_dir / ".verified.sha256"

    cache_dir.mkdir(parents=True, exist_ok=True)
    if node_exe.is_file() and node_license.is_file() and verified_marker.is_file():
        expected_cached = verified_marker.read_text(encoding="utf-8").strip().lower()
        if re.fullmatch(r"[0-9a-f]{64}", expected_cached) and sha256_file(node_exe) == expected_cached:
            return resolve_local_win_node_runtime(node_exe, verify_authenticode=verify_authenticode)

    with urllib.request.urlopen(f"{base_url}/SHASUMS256.txt", timeout=30) as resp:
        sums_bytes = resp.read()
    sums_text = sums_bytes.decode("utf-8")

    # Optional GPG signature check against SHASUMS256.txt.asc when explicitly enabled (requires Node.js release keys in gpg keyring).
    if verify_gpg:
        with urllib.request.urlopen(f"{base_url}/SHASUMS256.txt.asc", timeout=30) as resp:
            asc_bytes = resp.read()
        tmp_sums = cache_dir / f"SHASUMS256-v{clean_ver}.txt"
        tmp_asc = cache_dir / f"SHASUMS256-v{clean_ver}.txt.asc"
        tmp_sums.write_bytes(sums_bytes)
        tmp_asc.write_bytes(asc_bytes)
        _verify_shasums_gpg(tmp_sums, tmp_asc)

    expected_sha: Optional[str] = None
    for line in sums_text.splitlines():
        m = re.fullmatch(r"([0-9a-fA-F]{64})\s{2}([^\s/\\]+)", line.strip())
        if not m:
            continue
        digest, fname = m.group(1).lower(), m.group(2)
        if fname == zip_name:
            if expected_sha is not None and expected_sha != digest:
                raise RuntimeError(f"Conflicting SHASUMS256.txt entries for {zip_name}")
            expected_sha = digest
    if not expected_sha:
        raise RuntimeError(f"Official SHASUMS256.txt at {base_url} did not contain {zip_name}")

    zip_path = cache_dir / zip_name
    if not zip_path.is_file() or sha256_file(zip_path) != expected_sha:
        tmp_zip = cache_dir / f"{zip_name}.tmp"
        with urllib.request.urlopen(f"{base_url}/{zip_name}", timeout=180) as resp:
            with tmp_zip.open("wb") as out_f:
                shutil.copyfileobj(resp, out_f)
        actual_sha = sha256_file(tmp_zip)
        if actual_sha != expected_sha:
            tmp_zip.unlink(missing_ok=True)
            raise RuntimeError(
                f"SHA-256 mismatch for {zip_name}: expected {expected_sha}, got {actual_sha}"
            )
        tmp_zip.replace(zip_path)

    target_dir.mkdir(parents=True, exist_ok=True)
    prefix = f"node-v{clean_ver}-win-x64/"
    with zipfile.ZipFile(zip_path, "r") as zf:
        for member_rel, out_path in ((f"{prefix}node.exe", node_exe), (f"{prefix}LICENSE", node_license)):
            if member_rel not in zf.namelist():
                raise RuntimeError(f"Expected {member_rel} inside official {zip_name}")
            tmp_out = out_path.with_suffix(out_path.suffix + ".tmp")
            tmp_out.write_bytes(zf.read(member_rel))
            tmp_out.replace(out_path)

    resolved_exe, resolved_lic = resolve_local_win_node_runtime(
        node_exe, verify_authenticode=verify_authenticode
    )
    tmp_marker = verified_marker.with_suffix(".tmp")
    tmp_marker.write_text(sha256_file(resolved_exe) + "\n", encoding="utf-8")
    tmp_marker.replace(verified_marker)
    return resolved_exe, resolved_lic


def stage_win_standalone_bundle(
    repo_root: Path,
    stage_dir: Path,
    semver: str,
    node_exe: Path,
    node_license: Path,
) -> Path:
    """Stage a zero-prerequisite Windows x64 bundle with a clean 3-item root layout (Start Kiteon.bat, README.txt, app/)."""
    bundle_root = stage_dir / f"kiteon-{semver}-win-x64"
    if bundle_root.exists():
        shutil.rmtree(bundle_root)
    bundle_root.mkdir(parents=True, exist_ok=True)
    app_dir = bundle_root / "app"
    app_dir.mkdir(parents=True, exist_ok=True)

    # 1. Stage workspace packages inside app/node_modules/@kiteon/*
    for pkg_name, rel_path in BUNDLED_WORKSPACES:
        src_pkg = repo_root / rel_path
        src_dist = src_pkg / "dist" / "src"
        if not src_dist.is_dir():
            raise FileNotFoundError(
                f"Missing compiled output at {src_dist}. Run 'npm run build' first."
            )
        dst_pkg = app_dir / "node_modules" / Path(*pkg_name.split("/"))
        dst_pkg.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_pkg / "package.json", dst_pkg / "package.json")
        if (src_pkg / "README.md").is_file():
            shutil.copy2(src_pkg / "README.md", dst_pkg / "README.md")
        _copy_tree_filtered(src_dist, dst_pkg / "dist" / "src", contain_within=repo_root)

    # 2. Stage production-only external runtime dependencies
    for dep_name, dep_src in resolve_external_prod_dependencies(repo_root):
        dst_dep = app_dir / "node_modules" / Path(*dep_name.split("/"))
        _copy_tree_filtered(dep_src, dst_dep, skip_dirs=SKIP_EXT_DEP_DIRS, contain_within=repo_root)

    # 3. Stage self-hosted blind relay deployment files inside app/relay/
    relay_src = repo_root / "packages" / "relay"
    relay_dst = app_dir / "relay"
    relay_dst.mkdir(parents=True, exist_ok=True)
    for fname in ("package.json", "tsconfig.json", "wrangler.toml", "README.md", "README.zh-CN.md"):
        fp = relay_src / fname
        if fp.is_file():
            shutil.copy2(fp, relay_dst / fname)
    if (relay_src / "src").is_dir():
        _copy_tree_filtered(relay_src / "src", relay_dst / "src")
    if (relay_src / "dist" / "src").is_dir():
        _copy_tree_filtered(relay_src / "dist" / "src", relay_dst / "dist" / "src")
    _write_text_file(relay_dst / "Dockerfile", _standalone_relay_dockerfile(), newline="\n")
    _write_text_file(relay_dst / "docker-compose.yml", _standalone_relay_compose(), newline="\n")
    _copy_tree_filtered(
        app_dir / "node_modules" / "@kiteon" / "protocol",
        relay_dst / "node_modules" / "@kiteon" / "protocol",
    )
    if (app_dir / "node_modules" / "ws").is_dir():
        _copy_tree_filtered(
            app_dir / "node_modules" / "ws",
            relay_dst / "node_modules" / "ws",
        )

    # 4. Stage official embedded Node 22 runtime + MIT LICENSE
    node_dst = app_dir / "runtime" / "node"
    node_dst.mkdir(parents=True, exist_ok=True)
    shutil.copy2(node_exe, node_dst / "node.exe")
    shutil.copy2(node_license, node_dst / "LICENSE")

    # 5. Stage internal scripts + 3-item root layout (Start Kiteon.bat, README.txt, app/)
    _write_text_file(app_dir / "bin" / "kiteon-daemon.mjs", _launcher_daemon_mjs(), newline="\n")
    _write_text_file(app_dir / "bin" / "zcode-acp.mjs", _launcher_zcode_mjs(), newline="\n")
    _write_text_file(
        app_dir / "bin" / "launch-hidden.ps1",
        _launcher_hidden_ps1(is_standalone=True),
        newline="\r\n",
        utf8_bom=True,
    )
    for doc_name in ("LICENSE", "NOTICE", "THIRD-PARTY-NOTICES.md"):
        src_doc = repo_root / doc_name
        if src_doc.is_file():
            shutil.copy2(src_doc, app_dir / doc_name)

    _write_text_file(
        bundle_root / "Start Kiteon.bat",
        _launcher_windows_bat(is_standalone=True),
        newline="\r\n",
    )
    _write_text_file(bundle_root / "README.txt", _win_standalone_readme_txt(semver), newline="\r\n")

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
            info.create_system = 3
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
                normalized_parts = re.split(r"[/\\]", name)
                if (
                    name.startswith("/")
                    or name.startswith("\\")
                    or WINDOWS_DRIVE_PREFIX_RE.match(name)
                    or ".." in normalized_parts
                ):
                    issues.append(f"traversal:{name}")
                # Check Unix symlink mode bits in zip external_attr
                unix_mode = (info.external_attr >> 16) & 0o170000
                if unix_mode == 0o120000:
                    issues.append(f"symlink:{name}")
                if FORBIDDEN_BUNDLE_ENTRY_RE.search(name.replace("\\", "/")):
                    issues.append(f"forbidden:{name}")
    else:
        with tarfile.open(archive_path, "r:gz") as tf:
            for member in tf.getmembers():
                name = member.name
                normalized_parts = re.split(r"[/\\]", name)
                if (
                    name.startswith("/")
                    or name.startswith("\\")
                    or WINDOWS_DRIVE_PREFIX_RE.match(name)
                    or ".." in normalized_parts
                ):
                    issues.append(f"traversal:{name}")
                if member.issym() or member.islnk():
                    issues.append(f"symlink:{name}")
                if FORBIDDEN_BUNDLE_ENTRY_RE.search(name.replace("\\", "/")):
                    issues.append(f"forbidden:{name}")
    return issues


def verify_archive_structure(archive_path: Path, semver: str) -> None:
    """Verify required daemon entrypoint files and matching @kiteon/daemon SemVer inside an archive."""
    is_win = archive_path.name == canonical_win_standalone_name(semver)
    if is_win:
        prefix = f"kiteon-{semver}-win-x64"
        required = (
            f"{prefix}/Start Kiteon.bat",
            f"{prefix}/README.txt",
            f"{prefix}/app/bin/kiteon-daemon.mjs",
            f"{prefix}/app/bin/launch-hidden.ps1",
            f"{prefix}/app/runtime/node/node.exe",
            f"{prefix}/app/runtime/node/LICENSE",
            f"{prefix}/app/node_modules/@kiteon/daemon/package.json",
        )
        pkg_entry = f"{prefix}/app/node_modules/@kiteon/daemon/package.json"
    else:
        prefix = f"kiteon-daemon-{semver}"
        required = (
            f"{prefix}/bin/kiteon-daemon.mjs",
            f"{prefix}/node_modules/@kiteon/daemon/package.json",
        )
        pkg_entry = f"{prefix}/node_modules/@kiteon/daemon/package.json"

    pkg_raw: bytes = b""
    if archive_path.suffix == ".zip":
        with zipfile.ZipFile(archive_path, "r") as zf:
            names = set(zf.namelist())
            missing = [req for req in required if req not in names]
            if missing:
                raise RuntimeError(f"{archive_path.name} missing required entry: {missing[0]}")
            pkg_raw = zf.read(pkg_entry)
    else:
        with tarfile.open(archive_path, "r:gz") as tf:
            names = {m.name for m in tf.getmembers()}
            missing = [req for req in required if req not in names]
            if missing:
                raise RuntimeError(f"{archive_path.name} missing required entry: {missing[0]}")
            member_f = tf.extractfile(pkg_entry)
            if member_f is None:
                raise RuntimeError(f"{archive_path.name} unreadable entry: {pkg_entry}")
            pkg_raw = member_f.read()

    try:
        pkg_data = json.loads(pkg_raw.decode("utf-8"))
    except Exception as exc:
        raise RuntimeError(f"{archive_path.name} invalid {pkg_entry}: {exc}") from exc
    pkg_ver = str(pkg_data.get("version", "")).strip()
    if pkg_ver != semver:
        raise RuntimeError(
            f"{archive_path.name} @kiteon/daemon package.json version ({pkg_ver!r}) does not match expected ({semver!r})"
        )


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
            if proc.stdout is not None:
                proc.stdout.close()
            if proc.stderr is not None:
                proc.stderr.close()

        # Verify standalone zcode-acp binary & bundled bridge ESM imports resolve cleanly
        zcode_check = subprocess.run(
            [node_bin, str(root / "bin" / "zcode-acp.mjs"), "--help"],
            cwd=str(root),
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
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
                    "import * as r from '@kiteon/bridge-orca';"
                    "if (typeof p.createPaseoBridgeBackend !== 'function' || "
                    "typeof o.createOpenCodeBridgeBackend !== 'function' || "
                    "typeof q.createQwenBridgeBackend !== 'function' || "
                    "typeof r.createOrcaBridgeBackend !== 'function') process.exit(2);"
                ),
            ],
            cwd=str(root),
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=15,
            check=False,
        )
        if bridge_check.returncode != 0:
            raise RuntimeError(
                f"Portable bridge ESM import verification failed (rc={bridge_check.returncode}): {bridge_check.stderr}"
            )


def smoke_test_win_standalone_bundle(zip_path: Path, semver: str) -> None:
    """Extract the Windows standalone bundle and verify clean root + zero-external-Node boot."""
    with tempfile.TemporaryDirectory(prefix="kiteon-win-standalone-smoke-") as tmp_str:
        tmp_dir = Path(tmp_str)
        with zipfile.ZipFile(zip_path, "r") as zf:
            zf.extractall(tmp_dir)

        root = tmp_dir / f"kiteon-{semver}-win-x64"
        if not root.is_dir():
            raise FileNotFoundError(f"Missing Windows standalone root after extract: {root}")

        root_entries = {p.name for p in root.iterdir()}
        expected_root = {"Start Kiteon.bat", "README.txt", "app"}
        if root_entries != expected_root:
            raise RuntimeError(
                f"Windows standalone root should stay ultra-clean {sorted(expected_root)}, got {sorted(root_entries)}"
            )

        node_exe = root / "app" / "runtime" / "node" / "node.exe"
        node_lic = root / "app" / "runtime" / "node" / "LICENSE"
        entry = root / "app" / "bin" / "kiteon-daemon.mjs"
        ps_launcher = root / "app" / "bin" / "launch-hidden.ps1"
        for required in (node_exe, node_lic, entry, ps_launcher):
            if not required.is_file():
                raise FileNotFoundError(f"Missing required Windows standalone file: {required}")

        if os.name != "nt":
            # Cross-platform build host: verify PE header only
            if node_exe.read_bytes()[:2] != b"MZ":
                raise RuntimeError("Embedded node.exe lacks PE MZ header")
            return

        # Validate launch-hidden.ps1 syntax with PowerShell Parser::ParseFile
        ps5_exe = (
            Path(os.environ.get("SYSTEMROOT", r"C:\Windows"))
            / "System32"
            / "WindowsPowerShell"
            / "v1.0"
            / "powershell.exe"
        )
        ps5_cmd = str(ps5_exe) if ps5_exe.is_file() else "powershell.exe"
        ps_check = subprocess.run(
            [
                ps5_cmd,
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                (
                    "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; "
                    "$errs = $null; "
                    "[System.Management.Automation.Language.Parser]::ParseFile($env:KITEON_PS_TEST, [ref]$null, [ref]$errs) | Out-Null; "
                    "if ($errs.Count -gt 0) { $errs | ForEach-Object { [Console]::Error.WriteLine($_.Message) }; exit 1 }"
                ),
            ],
            env=_win_ps5_env({"KITEON_PS_TEST": str(ps_launcher)}),
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=15,
            check=False,
        )
        if ps_check.returncode != 0:
            raise RuntimeError(f"launch-hidden.ps1 failed PowerShell parse check: {ps_check.stderr}")

        # Run embedded node.exe with PATH stripped of external Node to prove zero prerequisites
        minimal_env = {
            "SYSTEMROOT": os.environ.get("SYSTEMROOT", r"C:\Windows"),
            "TEMP": str(tmp_dir),
            "TMP": str(tmp_dir),
            "USERPROFILE": str(tmp_dir),
            "PATH": "",
        }
        help_res = subprocess.run(
            [str(node_exe), str(entry), "--help"],
            cwd=str(root),
            env=minimal_env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=20,
            check=False,
        )
        if help_res.returncode != 0 or "Kiteon Daemon" not in help_res.stdout:
            raise RuntimeError(
                f"Windows standalone --help failed without system PATH (rc={help_res.returncode}): {help_res.stderr or help_res.stdout}"
            )

        # Verify Start Kiteon.bat --foreground --help works cleanly (regression for cmd.exe shift vs %*)
        bat_help = subprocess.run(
            ["cmd.exe", "/c", str(root / "Start Kiteon.bat"), "--foreground", "--help"],
            cwd=str(root),
            env={**minimal_env, "COMSPEC": os.environ.get("COMSPEC", r"C:\Windows\System32\cmd.exe")},
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=20,
            check=False,
        )
        if bat_help.returncode != 0 or "Kiteon Daemon" not in bat_help.stdout:
            raise RuntimeError(
                f"Start Kiteon.bat --foreground --help failed (rc={bat_help.returncode}): {bat_help.stderr or bat_help.stdout}"
            )

        data_dir = tmp_dir / "standalone-data"
        proc = subprocess.Popen(
            [
                str(node_exe),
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
            env=minimal_env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        ws_port: Optional[int] = None
        console_port: Optional[int] = None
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
                m_ws = re.search(r"Listening on 127\.0\.0\.1:(\d+)/ws", line)
                if m_ws:
                    ws_port = int(m_ws.group(1))
                m_con = re.search(r"Local Console: http://127\.0\.0\.1:(\d+)", line)
                if m_con:
                    console_port = int(m_con.group(1))
            if ws_port is None or console_port is None:
                err_out = proc.stderr.read() if proc.stderr else ""
                raise RuntimeError(f"Windows standalone failed live boot with empty PATH: {err_out}")
            with urllib.request.urlopen(f"http://127.0.0.1:{ws_port}/health", timeout=5) as resp:
                health = json.loads(resp.read().decode("utf-8"))
                if not health.get("ok"):
                    raise RuntimeError(f"Unexpected /health payload from Windows standalone: {health}")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)
            if proc.stdout is not None:
                proc.stdout.close()
            if proc.stderr is not None:
                proc.stderr.close()

        # Verify launch-hidden.ps1 twice against an isolated data dir (regression for log-file lock on 2nd launch)
        ps_exe = Path(os.environ.get("SYSTEMROOT", r"C:\Windows")) / "System32" / "WindowsPowerShell" / "v1.0" / "powershell.exe"
        ps_cmd = str(ps_exe) if ps_exe.is_file() else "powershell.exe"
        hidden_data = tmp_dir / "hidden-double-launch"
        hidden_env = _win_ps5_env(
            {
                "KITEON_NO_TRAY": "1",
                "KITEON_NO_DIALOG": "1",
            }
        )
        lock_file = hidden_data / "daemon.lock.json"
        spawned_pid: Optional[int] = None
        try:
            launch1 = subprocess.run(
                [
                    ps_cmd,
                    "-NoProfile",
                    "-NonInteractive",
                    "-WindowStyle",
                    "Hidden",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    str(ps_launcher),
                    "-NoOpen",
                    "-DataDir",
                    str(hidden_data),
                    "-HostAddr",
                    "127.0.0.1",
                    "-Port",
                    "0",
                    "-ConsolePort",
                    "0",
                ],
                cwd=str(root),
                env=hidden_env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=20,
                check=False,
            )
            if launch1.returncode != 0:
                logs = [p.read_text(encoding="utf-8", errors="replace") for p in hidden_data.glob("daemon-launch-*.log")] if hidden_data.is_dir() else []
                raise RuntimeError(f"First launch-hidden.ps1 failed (rc={launch1.returncode}): {logs}")
            wait_lock_deadline = time.monotonic() + 10.0
            lock_data: Optional[Dict[str, object]] = None
            while time.monotonic() < wait_lock_deadline:
                if lock_file.is_file():
                    try:
                        parsed_lock = json.loads(lock_file.read_text(encoding="utf-8"))
                        if isinstance(parsed_lock, dict) and int(parsed_lock.get("consolePort", 0) or 0) > 0:
                            lock_data = parsed_lock
                            break
                    except Exception:
                        pass
                time.sleep(0.1)
            if not lock_data:
                logs = [p.read_text(encoding="utf-8", errors="replace") for p in hidden_data.glob("daemon-launch-*.log")] if hidden_data.is_dir() else []
                raise RuntimeError(f"First launch-hidden.ps1 did not publish consolePort in daemon.lock.json. logs={logs}")
            spawned_pid = int(lock_data["pid"])

            # Second launch must NOT fail with IOException on locked log files; it must exit 0 via single-instance handoff
            launch2 = subprocess.run(
                [
                    ps_cmd,
                    "-NoProfile",
                    "-NonInteractive",
                    "-WindowStyle",
                    "Hidden",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    str(ps_launcher),
                    "-NoOpen",
                    "-DataDir",
                    str(hidden_data),
                    "-HostAddr",
                    "127.0.0.1",
                    "-Port",
                    "0",
                    "-ConsolePort",
                    "0",
                ],
                cwd=str(root),
                env=hidden_env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=20,
                check=False,
            )
            if launch2.returncode != 0:
                logs = [p.read_text(encoding="utf-8", errors="replace") for p in hidden_data.glob("daemon-launch-*.log")] if hidden_data.is_dir() else []
                raise RuntimeError(f"Second launch-hidden.ps1 failed (rc={launch2.returncode}): {logs}")
        finally:
            if spawned_pid is not None and spawned_pid > 0:
                subprocess.run(
                    ["taskkill", "/PID", str(spawned_pid), "/T", "/F"],
                    capture_output=True,
                    check=False,
                    timeout=10,
                )
                wait_exit_deadline = time.monotonic() + 3.0
                while time.monotonic() < wait_exit_deadline:
                    chk = subprocess.run(
                        ["tasklist", "/FI", f"PID eq {spawned_pid}", "/FO", "CSV", "/NH"],
                        capture_output=True,
                        text=True,
                        encoding="utf-8",
                        errors="replace",
                        check=False,
                        timeout=5,
                    )
                    if str(spawned_pid) not in (chk.stdout or ""):
                        break
                    time.sleep(0.15)
                time.sleep(0.3)


def format_sha256sums(entries: Sequence[Tuple[str, str]]) -> str:
    return "".join(f"{digest}  {filename}\n" for filename, digest in entries)


def format_daemon_markdown_checksums(semver: str, entries: Sequence[Tuple[str, str]]) -> str:
    lines = [
        f"### Desktop Daemon Bundle Checksums (`v{semver}`)",
        "",
        "- `win-x64.zip`: **Zero-prerequisite Windows standalone** (includes official OpenJS-signed Node.js 22 runtime — unzip and double-click `Start Kiteon.bat`).",
        "- `portable.zip` / `portable.tar.gz`: Lightweight cross-platform portable bundle (requires Node.js 22+, Windows / macOS / Linux).",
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
    win_standalone_name = canonical_win_standalone_name(semver)
    archives = [out_dir / zip_name, out_dir / tar_name]
    win_standalone_path = out_dir / win_standalone_name
    if win_standalone_path.is_file():
        archives.append(win_standalone_path)

    for arc in archives:
        if not arc.is_file():
            raise FileNotFoundError(f"Missing portable daemon bundle: {arc}")
        issues = scan_archive_entries(arc)
        if issues:
            raise RuntimeError(f"{arc.name} failed archive hygiene scan: {', '.join(issues[:5])}")
        verify_archive_structure(arc, semver)

    if run_smoke:
        smoke_test_extracted_bundle(archives[0], semver)
        if win_standalone_path.is_file():
            smoke_test_win_standalone_bundle(win_standalone_path, semver)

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
                if (
                    len(parts) == 2
                    and re.fullmatch(r"[0-9a-fA-F]{64}", parts[0])
                    and parts[1] != "SHA256SUMS"
                    and "/" not in parts[1]
                    and "\\" not in parts[1]
                    and not parts[1].startswith("kiteon-daemon-")
                    and (out_dir / parts[1]).is_file()
                ):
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


def build_win_standalone_bundle(
    repo_root: Path,
    out_dir: Path,
    semver: str,
    *,
    node_exe: Optional[Path] = None,
    download_node_version: Optional[str] = None,
    skip_build: bool = False,
) -> Path:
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

    if download_node_version:
        cache_dir = repo_root / "scratch" / "node-runtime-cache"
        resolved_node, resolved_license = download_official_win_node_runtime(download_node_version, cache_dir)
    else:
        resolved_node, resolved_license = resolve_local_win_node_runtime(node_exe)

    out_dir.mkdir(parents=True, exist_ok=True)
    zip_path = out_dir / canonical_win_standalone_name(semver)
    with tempfile.TemporaryDirectory(prefix="kiteon-win-standalone-stage-") as stage_str:
        bundle_root = stage_win_standalone_bundle(
            repo_root, Path(stage_str), semver, resolved_node, resolved_license
        )
        write_deterministic_zip(bundle_root, zip_path)
    return zip_path


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Build and verify cross-platform Kiteon Desktop Daemon portable & standalone bundles"
    )
    parser.add_argument("--repo-root", default=None, help="Repository root (defaults to parent of tools/)")
    parser.add_argument(
        "--out-dir",
        default=None,
        help="Output directory (defaults to scratch/release-v<version>)",
    )
    parser.add_argument("--skip-build", action="store_true", help="Skip 'npm run build' before staging")
    parser.add_argument(
        "--win-standalone",
        action="store_true",
        help="Also build zero-prerequisite Windows x64 standalone bundle embedding official Node 22 runtime",
    )
    parser.add_argument(
        "--win-node-exe",
        default=None,
        help="Explicit path to official Windows Node.js 22+ node.exe (implies --win-standalone)",
    )
    parser.add_argument(
        "--download-win-node",
        default=None,
        metavar="VER",
        help="Download & SHA-256 verify official Windows Node.js 22+ from nodejs.org (implies --win-standalone)",
    )
    parser.add_argument(
        "--verify-only",
        metavar="DIR",
        default=None,
        help="Verify existing canonical portable/standalone bundles inside DIR",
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
        want_win_standalone = bool(args.win_standalone or args.win_node_exe or args.download_win_node)
        if want_win_standalone:
            build_win_standalone_bundle(
                repo_root,
                out_dir,
                semver,
                node_exe=Path(args.win_node_exe) if args.win_node_exe else None,
                download_node_version=args.download_win_node,
                skip_build=True,
            )

    entries = verify_daemon_bundle_dir(
        out_dir,
        semver,
        run_smoke=not args.skip_smoke,
        update_combined_sha256sums=args.update_combined_sha256sums,
    )
    print(f"[daemon-bundle] OK — verified {len(entries)} bundle(s) in {out_dir}")
    for name, digest in entries:
        print(f"  {digest}  {name}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"[daemon-bundle] ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
