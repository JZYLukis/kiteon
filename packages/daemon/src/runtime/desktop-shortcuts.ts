import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import zlib from "node:zlib";

const execFileAsync = promisify(execFile);

export interface DesktopShortcutStatus {
  supported: boolean;
  platform: NodeJS.Platform;
  desktopShortcut: boolean;
  autoStart: boolean;
  launchKind: "standalone" | "portable" | "script" | "unavailable";
  desktopPath?: string;
  startupPath?: string;
  reason?: string;
}

export interface DesktopShortcutOptions {
  dataDir: string;
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  execPath?: string;
  argv1?: string;
  /** Optional isolated directory overrides for deterministic tests. */
  desktopDirOverride?: string;
  startupDirOverride?: string;
}

export interface ResolvedLaunchTarget {
  kind: "standalone" | "portable" | "script";
  workingDir: string;
  nodeExe: string;
  entryScript: string;
  hiddenScriptPath?: string;
  launcherBatPath?: string;
}

const CONTROL_CHAR_RE = /[\x00-\x1f\x7f]/;

// Serializes shortcut/file writes to prevent concurrent tray + HTTP API races.
let shortcutMutex: Promise<void> = Promise.resolve();

function withShortcutLock<T>(fn: () => Promise<T>): Promise<T> {
  const prev = shortcutMutex;
  let release!: () => void;
  shortcutMutex = new Promise<void>((resolve) => {
    release = resolve;
  });
  return prev.then(fn).finally(() => release());
}

function isSafePathValue(value: string | undefined): value is string {
  return typeof value === "string" && value.trim().length > 0 && !CONTROL_CHAR_RE.test(value);
}

/**
 * Strips trailing backslashes safely for Windows MSVC CommandLineToArgvW quoting
 * (preserving drive roots as `C:\.`).
 */
export function normalizeWinArgPath(rawPath: string): string {
  const resolved = path.resolve(rawPath);
  if (/^[A-Za-z]:\\+$/.test(resolved)) {
    return `${resolved.slice(0, 2)}\\.`;
  }
  return resolved.replace(/\\+$/, "");
}

// Precomputed IEEE 802.3 CRC-32 table for valid PNG chunks (pure TS, zero external deps).
const CRC32_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) {
      c = (c & 1) !== 0 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(buf: Buffer): number {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c = CRC32_TABLE[(c ^ buf[i]!) & 0xff]! ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type: string, data: Buffer): Buffer {
  const typeBuf = Buffer.from(type, "ascii");
  const lenBuf = Buffer.alloc(4);
  lenBuf.writeUInt32BE(data.length, 0);
  const crcInput = Buffer.concat([typeBuf, data]);
  const crcBuf = Buffer.alloc(4);
  crcBuf.writeUInt32BE(crc32(crcInput), 0);
  return Buffer.concat([lenBuf, typeBuf, data, crcBuf]);
}

function pointInTriangle(
  px: number,
  py: number,
  ax: number,
  ay: number,
  bx: number,
  by: number,
  cx: number,
  cy: number,
): boolean {
  const d1 = (px - bx) * (ay - by) - (ax - bx) * (py - by);
  const d2 = (px - cx) * (by - cy) - (bx - cx) * (py - cy);
  const d3 = (px - ax) * (cy - ay) - (cx - ax) * (py - ay);
  const hasNeg = d1 < 0 || d2 < 0 || d3 < 0;
  const hasPos = d1 > 0 || d2 > 0 || d3 > 0;
  return !(hasNeg && hasPos);
}

/**
 * Generates a deterministic 32x32 PNG-in-ICO containing the Kiteon 4-facet Teal diamond.
 * Supported natively by Windows Vista+ Explorer/Shell without shipping opaque binary assets.
 */
export function buildKiteonIcoBuffer(): Buffer {
  const size = 32;
  const raw = Buffer.alloc(size * (1 + size * 4));
  // Colors match buildWindowsTrayScript() (#0F766E dark teal, #50A9A1 light teal)
  const dark: [number, number, number] = [15, 118, 110];
  const light: [number, number, number] = [80, 169, 161];

  const sampleFacet = (x: number, y: number): [number, number, number, number] => {
    // Top-right facet (light)
    if (pointInTriangle(x, y, 16, 2, 29, 14.5, 16, 14.5)) return [light[0], light[1], light[2], 255];
    // Top-left facet (dark)
    if (pointInTriangle(x, y, 16, 2, 3, 14.5, 16, 14.5)) return [dark[0], dark[1], dark[2], 255];
    // Bottom-left facet (light)
    if (pointInTriangle(x, y, 3, 17.5, 16, 17.5, 16, 30)) return [light[0], light[1], light[2], 255];
    // Bottom-right facet (dark)
    if (pointInTriangle(x, y, 29, 17.5, 16, 17.5, 16, 30)) return [dark[0], dark[1], dark[2], 255];
    return [0, 0, 0, 0];
  };

  for (let y = 0; y < size; y++) {
    const rowOff = y * (1 + size * 4);
    raw[rowOff] = 0; // PNG filter type 0 (None)
    for (let x = 0; x < size; x++) {
      // 2x2 supersampling for crisp anti-aliased edges
      let r = 0;
      let g = 0;
      let b = 0;
      let a = 0;
      const offsets = [0.25, 0.75];
      for (const dy of offsets) {
        for (const dx of offsets) {
          const [sr, sg, sb, sa] = sampleFacet(x + dx, y + dy);
          r += sr * sa;
          g += sg * sa;
          b += sb * sa;
          a += sa;
        }
      }
      const pxOff = rowOff + 1 + x * 4;
      if (a > 0) {
        raw[pxOff] = Math.round(r / a);
        raw[pxOff + 1] = Math.round(g / a);
        raw[pxOff + 2] = Math.round(b / a);
        raw[pxOff + 3] = Math.round(a / 4);
      }
    }
  }

  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(size, 0);
  ihdr.writeUInt32BE(size, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 6; // RGBA
  ihdr[10] = 0; // deflate
  ihdr[11] = 0; // filter
  ihdr[12] = 0; // no interlace

  const idat = zlib.deflateSync(raw, { level: 9 });
  const pngSig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  const pngBuf = Buffer.concat([
    pngSig,
    pngChunk("IHDR", ihdr),
    pngChunk("IDAT", idat),
    pngChunk("IEND", Buffer.alloc(0)),
  ]);

  // ICONDIR (6 bytes) + ICONDIRENTRY (16 bytes) + PNG payload
  const header = Buffer.alloc(22);
  header.writeUInt16LE(0, 0); // reserved
  header.writeUInt16LE(1, 2); // type = 1 (ICO)
  header.writeUInt16LE(1, 4); // count = 1 image
  header[6] = size; // width
  header[7] = size; // height
  header[8] = 0; // color palette
  header[9] = 0; // reserved
  header.writeUInt16LE(1, 10); // color planes
  header.writeUInt16LE(32, 12); // bits per pixel
  header.writeUInt32LE(pngBuf.length, 14); // payload size
  header.writeUInt32LE(22, 18); // payload offset

  return Buffer.concat([header, pngBuf]);
}

/**
 * Resolves how Kiteon Daemon was launched so shortcuts point cleanly to the right entry point.
 */
export function resolveDaemonLaunchTarget(options: DesktopShortcutOptions): ResolvedLaunchTarget | null {
  const execPath = options.execPath ?? process.execPath;
  const rawArgv1 = options.argv1 ?? process.argv[1];
  const env = options.env ?? process.env;

  if (!isSafePathValue(execPath) || !isSafePathValue(rawArgv1)) {
    return null;
  }
  const entryScript = path.resolve(rawArgv1);
  if (!fs.existsSync(entryScript)) {
    return null;
  }

  const binDir = path.dirname(entryScript);
  const parentDir = path.dirname(binDir);
  const grandParentDir = path.dirname(parentDir);

  // Case 1: Zero-prerequisite standalone Windows bundle (`<root>/app/bin/kiteon-daemon.mjs`)
  if (
    path.basename(entryScript).toLowerCase() === "kiteon-daemon.mjs" &&
    path.basename(binDir).toLowerCase() === "bin" &&
    path.basename(parentDir).toLowerCase() === "app"
  ) {
    const hiddenScript = path.join(binDir, "launch-hidden.ps1");
    const bundledNode = path.join(parentDir, "runtime", "node", "node.exe");
    const launcherBat = path.join(grandParentDir, "Start Kiteon.bat");
    return {
      kind: "standalone",
      workingDir: grandParentDir,
      nodeExe: fs.existsSync(bundledNode) ? bundledNode : execPath,
      entryScript,
      ...(fs.existsSync(hiddenScript) ? { hiddenScriptPath: hiddenScript } : {}),
      ...(fs.existsSync(launcherBat) ? { launcherBatPath: launcherBat } : {}),
    };
  }

  // Case 2: Portable cross-platform bundle (`<root>/bin/kiteon-daemon.mjs`)
  if (
    path.basename(entryScript).toLowerCase() === "kiteon-daemon.mjs" &&
    path.basename(binDir).toLowerCase() === "bin"
  ) {
    const hiddenScript = path.join(binDir, "launch-hidden.ps1");
    const launcherBat = path.join(parentDir, "Start Kiteon Daemon.bat");
    return {
      kind: "portable",
      workingDir: parentDir,
      nodeExe: execPath,
      entryScript,
      ...(fs.existsSync(hiddenScript) ? { hiddenScriptPath: hiddenScript } : {}),
      ...(fs.existsSync(launcherBat) ? { launcherBatPath: launcherBat } : {}),
    };
  }

  // Case 3: Monorepo or direct CLI script launch
  const envLauncher = isSafePathValue(env.KITEON_LAUNCHER_PATH) && fs.existsSync(env.KITEON_LAUNCHER_PATH)
    ? path.resolve(env.KITEON_LAUNCHER_PATH)
    : undefined;
  return {
    kind: "script",
    workingDir: path.dirname(entryScript),
    nodeExe: execPath,
    entryScript,
    ...(envLauncher ? { launcherBatPath: envLauncher } : {}),
  };
}

/**
 * Auditable hidden-window PowerShell launcher script written to `<dataDir>/launch-kiteon.ps1`
 * when no bundle `launch-hidden.ps1` exists. Reads paths from JSON (zero string interpolation).
 */
export function buildDataDirHiddenLauncherScript(): string {
  return [
    "param([switch]$NoOpen)",
    "$ErrorActionPreference = 'Stop'",
    "$ProgressPreference = 'SilentlyContinue'",
    "$cfgPath = Join-Path $PSScriptRoot 'launch-target.json'",
    "if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) { exit 1 }",
    "$cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json",
    "$nodeExe = [string]$cfg.nodeExe",
    "$entryScript = [string]$cfg.entryScript",
    "$workDir = [string]$cfg.workingDir",
    "$dataDir = [string]$cfg.dataDir",
    "if (-not (Test-Path -LiteralPath $nodeExe -PathType Leaf)) { exit 1 }",
    "if (-not (Test-Path -LiteralPath $entryScript -PathType Leaf)) { exit 1 }",
    "if (-not (Test-Path -LiteralPath $workDir -PathType Container)) { $workDir = $PSScriptRoot }",
    "function Show-KiteonError([string]$msg) {",
    "  try {",
    "    if ([Environment]::UserInteractive -and (-not $env:KITEON_NO_DIALOG) -and (-not $env:CI)) {",
    "      Add-Type -AssemblyName System.Windows.Forms",
    "      [System.Windows.Forms.MessageBox]::Show($msg, 'Kiteon', 'OK', 'Error') | Out-Null",
    "      return",
    "    }",
    "  } catch {}",
    "  [Console]::Error.WriteLine($msg)",
    "}",
    "$logDir = if ($dataDir) { $dataDir } else { $PSScriptRoot }",
    "if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }",
    "Get-ChildItem -LiteralPath $logDir -Filter 'daemon-launch-*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -Skip 6 | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }",
    "$stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmssfff') + '-' + $PID",
    "$stdoutLog = Join-Path $logDir (\"daemon-launch-$stamp.out.log\")",
    "$stderrLog = Join-Path $logDir (\"daemon-launch-$stamp.err.log\")",
    "$env:KITEON_SILENT_LAUNCH = '1'",
    "$normEntry = $entryScript.TrimEnd('\\')",
    "$quotedEntry = '\"' + ($normEntry -replace '\"', '\\\"') + '\"'",
    "$parts = @($quotedEntry, '--no-qr')",
    "if ($dataDir) {",
    "  $normData = if ($dataDir -match '^[A-Za-z]:\\\\+$') { $dataDir.Substring(0, 2) + '\\.' } else { $dataDir.TrimEnd('\\') }",
    "  $parts += '--data-dir'",
    "  $parts += ('\"' + ($normData -replace '\"', '\\\"') + '\"')",
    "}",
    "if ($NoOpen) { $parts += '--no-open' }",
    "$argLine = $parts -join ' '",
    "try {",
    "  $proc = Start-Process -FilePath $nodeExe -ArgumentList $argLine -WorkingDirectory $workDir -WindowStyle Hidden -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog -PassThru",
    "} catch {",
    "  Show-KiteonError \"Failed to launch Kiteon: $($_.Exception.Message)`nKiteon 启动失败：$($_.Exception.Message)\"",
    "  exit 1",
    "}",
    "$deadline = [DateTime]::UtcNow.AddMilliseconds(1800)",
    "while (-not $proc.HasExited -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 150 }",
    "if ($proc.HasExited) {",
    "  if ($proc.ExitCode -eq 0) {",
    "    Remove-Item -LiteralPath $stdoutLog -Force -ErrorAction SilentlyContinue",
    "    Remove-Item -LiteralPath $stderrLog -Force -ErrorAction SilentlyContinue",
    "    exit 0",
    "  }",
    "  $errText = ''",
    "  if (Test-Path -LiteralPath $stderrLog) { $errText = (Get-Content -LiteralPath $stderrLog -Encoding UTF8 -Tail 10 -ErrorAction SilentlyContinue) -join \"`n\" }",
    "  if (-not $errText -and (Test-Path -LiteralPath $stdoutLog)) { $errText = (Get-Content -LiteralPath $stdoutLog -Encoding UTF8 -Tail 10 -ErrorAction SilentlyContinue) -join \"`n\" }",
    "  Show-KiteonError \"Kiteon failed to start (exit code $($proc.ExitCode)).`nKiteon 启动失败（退出码 $($proc.ExitCode)）。`n`n$errText\"",
    "  exit $proc.ExitCode",
    "}",
    "exit 0",
  ].join("\r\n");
}

function buildWindowsShortcutManageScript(): string {
  return [
    "$ErrorActionPreference = 'Stop'",
    "$ProgressPreference = 'SilentlyContinue'",
    "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8",
    "$desktopDir = if ($env:KITEON_SC_DESKTOP_OVERRIDE) { $env:KITEON_SC_DESKTOP_OVERRIDE } else { [Environment]::GetFolderPath('Desktop') }",
    "$startupDir = if ($env:KITEON_SC_STARTUP_OVERRIDE) { $env:KITEON_SC_STARTUP_OVERRIDE } else { [Environment]::GetFolderPath('Startup') }",
    "$desktopLnk = if ($desktopDir) { Join-Path $desktopDir 'Kiteon.lnk' } else { '' }",
    "$startupLnk = if ($startupDir) { Join-Path $startupDir 'Kiteon.lnk' } else { '' }",
    "$action = [string]$env:KITEON_SC_ACTION",
    "$shell = $null",
    "function Write-Lnk([string]$lnkPath, [string]$target, [string]$argString, [string]$workDir, [string]$icon, [string]$desc) {",
    "  if (-not $lnkPath) { throw 'Windows shell folder path is unavailable in this session.' }",
    "  $parent = Split-Path -Parent $lnkPath",
    "  if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }",
    "  if ($null -eq $script:shell) { $script:shell = New-Object -ComObject WScript.Shell }",
    "  $sc = $script:shell.CreateShortcut($lnkPath)",
    "  $sc.TargetPath = $target",
    "  $sc.Arguments = $argString",
    "  $sc.WorkingDirectory = $workDir",
    "  if ($icon -and ($icon.IndexOf(',') -lt 0)) { $sc.IconLocation = $icon + ',0' }",
    "  $sc.Description = $desc",
    "  $sc.WindowStyle = 7",
    "  $sc.Save()",
    "}",
    "if ($action -eq 'apply') {",
    "  $setDesktop = [string]$env:KITEON_SC_SET_DESKTOP",
    "  $setStartup = [string]$env:KITEON_SC_SET_STARTUP",
    "  if ($setDesktop -eq '1') {",
    "    Write-Lnk $desktopLnk $env:KITEON_SC_TARGET $env:KITEON_SC_DESKTOP_ARGS $env:KITEON_SC_WORKDIR $env:KITEON_SC_ICON 'Kiteon Desktop Hub'",
    "  } elseif ($setDesktop -eq '0' -and $desktopLnk) {",
    "    if (Test-Path -LiteralPath $desktopLnk -PathType Leaf) { Remove-Item -LiteralPath $desktopLnk -Force }",
    "  }",
    "  if ($setStartup -eq '1') {",
    "    Write-Lnk $startupLnk $env:KITEON_SC_TARGET $env:KITEON_SC_STARTUP_ARGS $env:KITEON_SC_WORKDIR $env:KITEON_SC_ICON 'Kiteon Desktop Hub (Background)'",
    "  } elseif ($setStartup -eq '0' -and $startupLnk) {",
    "    if (Test-Path -LiteralPath $startupLnk -PathType Leaf) { Remove-Item -LiteralPath $startupLnk -Force }",
    "  }",
    "}",
    "$res = @{",
    "  desktopShortcut = [bool]($desktopLnk -and (Test-Path -LiteralPath $desktopLnk -PathType Leaf))",
    "  autoStart = [bool]($startupLnk -and (Test-Path -LiteralPath $startupLnk -PathType Leaf))",
    "  desktopPath = $desktopLnk",
    "  startupPath = $startupLnk",
    "}",
    "Write-Output ($res | ConvertTo-Json -Compress)",
  ].join("\n");
}

function writeSafeLauncherFile(filePath: string, data: string | Buffer, encoding?: BufferEncoding): void {
  try {
    const st = fs.lstatSync(filePath);
    if (st.isSymbolicLink() || !st.isFile()) {
      throw new Error(`Refusing to overwrite non-regular launcher file: ${filePath}`);
    }
  } catch (err) {
    const code = (err as NodeJS.ErrnoException | undefined)?.code;
    if (code !== "ENOENT") {
      throw err;
    }
  }
  if (typeof data === "string") {
    fs.writeFileSync(filePath, data, { encoding: encoding ?? "utf8", mode: 0o600 });
  } else {
    fs.writeFileSync(filePath, data, { mode: 0o600 });
  }
  if (process.platform !== "win32") {
    fs.chmodSync(filePath, 0o600);
  }
}

function ensureIconAndLauncherHelper(
  dataDir: string,
  target: ResolvedLaunchTarget,
): { iconPath: string; psScriptPath: string; isBundleHelper: boolean } {
  fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  const iconPath = path.join(dataDir, "kiteon.ico");
  writeSafeLauncherFile(iconPath, buildKiteonIcoBuffer());

  if (target.hiddenScriptPath && fs.existsSync(target.hiddenScriptPath)) {
    return { iconPath, psScriptPath: target.hiddenScriptPath, isBundleHelper: true };
  }

  const targetJsonPath = path.join(dataDir, "launch-target.json");
  writeSafeLauncherFile(
    targetJsonPath,
    JSON.stringify(
      {
        nodeExe: target.nodeExe,
        entryScript: target.entryScript,
        workingDir: target.workingDir,
        dataDir: normalizeWinArgPath(dataDir),
      },
      null,
      2,
    ),
    "utf8",
  );
  const psScriptPath = path.join(dataDir, "launch-kiteon.ps1");
  // UTF-8 BOM ensures Windows PowerShell 5.1 parses bilingual strings as UTF-8 on non-UTF8 ANSI locales (e.g. GBK/CP936).
  writeSafeLauncherFile(psScriptPath, `\ufeff${buildDataDirHiddenLauncherScript()}`, "utf8");
  return { iconPath, psScriptPath, isBundleHelper: false };
}

function buildPsFileArgs(
  psScriptPath: string,
  options: { noOpen: boolean; dataDir?: string },
): string {
  const escapedScript = normalizeWinArgPath(psScriptPath).replace(/"/g, '\\"');
  const parts = [
    "-NoProfile",
    "-NonInteractive",
    "-WindowStyle",
    "Hidden",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    `"${escapedScript}"`,
  ];
  if (options.dataDir) {
    const escapedData = normalizeWinArgPath(options.dataDir).replace(/"/g, '\\"');
    parts.push("-DataDir", `"${escapedData}"`);
  }
  if (options.noOpen) {
    parts.push("-NoOpen");
  }
  return parts.join(" ");
}

function resolveWindowsPowerShellExe(env: NodeJS.ProcessEnv): string {
  const sysRoot = env.SystemRoot ?? env.SYSTEMROOT ?? "C:\\Windows";
  const psExe = path.join(sysRoot, "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
  return fs.existsSync(psExe) ? psExe : "powershell.exe";
}

async function runWindowsShortcutManager(
  action: "status" | "apply",
  options: DesktopShortcutOptions,
  mutation?: { desktopShortcut?: boolean; autoStart?: boolean },
): Promise<DesktopShortcutStatus> {
  const platform = options.platform ?? process.platform;
  if (platform !== "win32") {
    return {
      supported: false,
      platform,
      desktopShortcut: false,
      autoStart: false,
      launchKind: "unavailable",
      reason: "Desktop shortcuts and login auto-start are currently supported on Windows.",
    };
  }

  return withShortcutLock(async () => {
    const target = resolveDaemonLaunchTarget(options);
    const env: NodeJS.ProcessEnv = {
      ...(options.env ?? process.env),
    };
    // Clear any inherited KITEON_SC_* variables to prevent unintended shortcut mutations.
    for (const key of Object.keys(env)) {
      if (key.toUpperCase().startsWith("KITEON_SC_")) {
        delete env[key];
      }
    }
    env.KITEON_SC_ACTION = action;
    if (isSafePathValue(options.desktopDirOverride)) {
      env.KITEON_SC_DESKTOP_OVERRIDE = path.resolve(options.desktopDirOverride);
    }
    if (isSafePathValue(options.startupDirOverride)) {
      env.KITEON_SC_STARTUP_OVERRIDE = path.resolve(options.startupDirOverride);
    }

    const psExe = resolveWindowsPowerShellExe(env);

    if (action === "apply") {
      const needsCreate = mutation?.desktopShortcut === true || mutation?.autoStart === true;
      if (needsCreate && !target) {
        throw new Error("Unable to resolve Kiteon Daemon launch target for shortcut creation.");
      }
      if (needsCreate && target) {
        const { iconPath, psScriptPath, isBundleHelper } = ensureIconAndLauncherHelper(options.dataDir, target);
        if (
          CONTROL_CHAR_RE.test(iconPath) ||
          CONTROL_CHAR_RE.test(psScriptPath) ||
          CONTROL_CHAR_RE.test(target.workingDir) ||
          CONTROL_CHAR_RE.test(options.dataDir)
        ) {
          throw new Error("Shortcut path contains invalid control characters.");
        }
        const passDataDir = isBundleHelper ? options.dataDir : undefined;
        env.KITEON_SC_TARGET = psExe;
        env.KITEON_SC_WORKDIR = target.workingDir;
        env.KITEON_SC_ICON = iconPath;
        env.KITEON_SC_DESKTOP_ARGS = buildPsFileArgs(psScriptPath, {
          noOpen: false,
          ...(passDataDir ? { dataDir: passDataDir } : {}),
        });
        env.KITEON_SC_STARTUP_ARGS = buildPsFileArgs(psScriptPath, {
          noOpen: true,
          ...(passDataDir ? { dataDir: passDataDir } : {}),
        });
      }
      if (typeof mutation?.desktopShortcut === "boolean") {
        env.KITEON_SC_SET_DESKTOP = mutation.desktopShortcut ? "1" : "0";
      }
      if (typeof mutation?.autoStart === "boolean") {
        env.KITEON_SC_SET_STARTUP = mutation.autoStart ? "1" : "0";
      }
    }

    const encoded = Buffer.from(buildWindowsShortcutManageScript(), "utf16le").toString("base64");
    const { stdout } = await execFileAsync(
      psExe,
      ["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-EncodedCommand", encoded],
      {
        env,
        windowsHide: true,
        timeout: 12_000,
        maxBuffer: 256 * 1024,
      },
    );

    const trimmed = stdout.trim();
    const parsed = JSON.parse(trimmed) as {
      desktopShortcut?: boolean;
      autoStart?: boolean;
      desktopPath?: string;
      startupPath?: string;
    };

    return {
      supported: true,
      platform,
      desktopShortcut: parsed.desktopShortcut === true,
      autoStart: parsed.autoStart === true,
      launchKind: target?.kind ?? "unavailable",
      ...(parsed.desktopPath ? { desktopPath: parsed.desktopPath } : {}),
      ...(parsed.startupPath ? { startupPath: parsed.startupPath } : {}),
    };
  });
}

export async function getDesktopShortcutStatus(
  options: DesktopShortcutOptions,
): Promise<DesktopShortcutStatus> {
  return runWindowsShortcutManager("status", options);
}

export async function updateDesktopShortcuts(
  options: DesktopShortcutOptions,
  mutation: { desktopShortcut?: boolean; autoStart?: boolean },
): Promise<DesktopShortcutStatus> {
  return runWindowsShortcutManager("apply", options, mutation);
}
