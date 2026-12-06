import { ChildProcess, spawn } from "node:child_process";

export type TrayAction = "open_console" | "open_pairing" | "create_desktop_shortcut" | "quit";

export interface TrayAvailabilityDecision {
  enabled: boolean;
  platform: NodeJS.Platform;
  reason: string;
}

export interface SystemTrayOptions {
  disabledByFlag?: boolean;
  initialStatus?: string;
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  spawnFn?: typeof spawn;
  onAction: (action: TrayAction) => void;
  onLog?: (level: "info" | "warn", message: string) => void;
}

/**
 * Strictly ensures only local `127.0.0.1` console URLs can ever be passed to OS browser launchers.
 */
export function isValidLoopbackConsoleUrl(rawUrl: string): boolean {
  if (!rawUrl || /[\x00-\x1f\x7f\s"'`<>|\\]/.test(rawUrl)) {
    return false;
  }
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol !== "http:") return false;
    if (parsed.hostname !== "127.0.0.1") return false;
    const port = Number(parsed.port);
    if (!Number.isInteger(port) || port < 1 || port > 65535) return false;
    if (parsed.username || parsed.password) return false;
    return true;
  } catch {
    return false;
  }
}

export type WindowsBrowserOpenMode = "auto" | "default_only" | "fallback_only";

/**
 * Auditable Windows browser launcher script.
 * - `auto` (default): tries OS default HTTP handler first via ShellExecute; falls back to
 *   standard installed browsers (`.html` UserChoice or App Paths, excluding the failed HTTP
 *   handler) if the default handler throws or exits non-zero (other than 0/24).
 * - `default_only`: tries OS default HTTP handler only and exits immediately (used when Node
 *   owns the token-consumption fallback timer to prevent double-launch races).
 * - `fallback_only`: skips the default HTTP handler and launches the first available standard
 *   non-default browser directly.
 */
export function buildWindowsBrowserOpenScript(options?: {
  fallbackOnly?: boolean;
  mode?: WindowsBrowserOpenMode;
}): string {
  const mode: WindowsBrowserOpenMode = options?.mode ?? (options?.fallbackOnly ? "fallback_only" : "auto");
  const lines = [
    "$ErrorActionPreference = 'SilentlyContinue'",
    "$ProgressPreference = 'SilentlyContinue'",
    "$u = $env:KITEON_OPEN_URL",
    "if (-not $u) { exit 1 }",
    "$opened = $false",
  ];
  if (mode !== "fallback_only") {
    lines.push(
      "try {",
      "  $psi = New-Object System.Diagnostics.ProcessStartInfo",
      "  $psi.FileName = $u",
      "  $psi.UseShellExecute = $true",
      "  $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Normal",
      "  $p = [System.Diagnostics.Process]::Start($psi)",
      "  if ($p -eq $null) {",
      "    $opened = $true",
      "  } else {",
      ...(mode === "default_only"
        ? ["    $opened = $true", "    $p.Dispose()"]
        : [
            "    $exited = $p.WaitForExit(1500)",
            "    if (-not $exited -or $p.ExitCode -eq 0 -or $p.ExitCode -eq 24) { $opened = $true }",
            "    $p.Dispose()",
          ]),
      "  }",
      "} catch {}",
    );
  }
  if (mode !== "default_only") {
    lines.push(
      "if (-not $opened) {",
      "  $candidates = New-Object System.Collections.Generic.List[string]",
      "  $httpExe = ''",
      "  try {",
      "    $httpProg = (Get-ItemProperty 'HKCU:\\Software\\Microsoft\\Windows\\Shell\\Associations\\UrlAssociations\\http\\UserChoice' -ErrorAction SilentlyContinue).ProgId",
      "    if ($httpProg -and $httpProg -match '^[A-Za-z0-9._-]+$') {",
      "      $httpCmd = (Get-ItemProperty \"Registry::HKEY_CLASSES_ROOT\\$httpProg\\shell\\open\\command\" -ErrorAction SilentlyContinue).'(default)'",
      "      if ($httpCmd -match '^\"([^\"]+\\.exe)\"') { $httpExe = $Matches[1].Trim() }",
      "      elseif ($httpCmd -match '^(\\S+\\.exe)\\b') { $httpExe = $Matches[1].Trim() }",
      "    }",
      "    $htmlProg = (Get-ItemProperty 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FileExts\\.html\\UserChoice' -ErrorAction SilentlyContinue).ProgId",
      "    if ($htmlProg -and $htmlProg -ne $httpProg -and $htmlProg -match '^[A-Za-z0-9._-]+$') {",
      "      $cmd = (Get-ItemProperty \"Registry::HKEY_CLASSES_ROOT\\$htmlProg\\shell\\open\\command\" -ErrorAction SilentlyContinue).'(default)'",
      "      if ($cmd -match '^\"([^\"]+\\.exe)\"') { $candidates.Add($Matches[1].Trim()) }",
      "      elseif ($cmd -match '^(\\S+\\.exe)\\b') { $candidates.Add($Matches[1].Trim()) }",
      "    }",
      "  } catch {}",
      "  foreach ($exeName in @('chrome.exe', 'msedge.exe', 'firefox.exe')) {",
      "    foreach ($hive in @('HKCU', 'HKLM')) {",
      "      try {",
      // biome-ignore lint/suspicious/noTemplateCurlyInString: PowerShell variable syntax
      "        $p2 = (Get-ItemProperty \"${hive}:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\$exeName\" -ErrorAction SilentlyContinue).'(default)'",
      "        if ($p2) {",
      "          $p2 = $p2.Trim().Trim('\"')",
      "          if ($p2 -and (Test-Path -LiteralPath $p2 -PathType Leaf)) { $candidates.Add($p2) }",
      "        }",
      "      } catch {}",
      "    }",
      "  }",
      "  foreach ($exe in ($candidates | Select-Object -Unique)) {",
      "    if ($httpExe -and $exe.Equals($httpExe, [System.StringComparison]::OrdinalIgnoreCase)) { continue }",
      "    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { continue }",
      "    try {",
      "      $psi2 = New-Object System.Diagnostics.ProcessStartInfo",
      "      $psi2.FileName = $exe",
      "      $psi2.Arguments = $u",
      "      $psi2.UseShellExecute = $true",
      "      $psi2.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Normal",
      "      $p3 = [System.Diagnostics.Process]::Start($psi2)",
      "      if ($p3 -eq $null) {",
      "        $opened = $true; break",
      "      }",
      "      $ex3 = $p3.WaitForExit(1200)",
      "      $code3 = if ($ex3) { $p3.ExitCode } else { 0 }",
      "      $p3.Dispose()",
      "      if ($code3 -eq 0 -or $code3 -eq 24) { $opened = $true; break }",
      "    } catch {}",
      "  }",
      "}",
    );
  }
  return lines.join("\n");
}

export function openLoopbackBrowserUrl(
  rawUrl: string,
  options?: {
    platform?: NodeJS.Platform;
    spawnFn?: typeof spawn;
    fallbackOnly?: boolean;
    mode?: WindowsBrowserOpenMode;
  },
): boolean {
  if (!isValidLoopbackConsoleUrl(rawUrl)) {
    return false;
  }
  const platform = options?.platform ?? process.platform;
  const doSpawn = options?.spawnFn ?? spawn;
  const mode: WindowsBrowserOpenMode = options?.mode ?? (options?.fallbackOnly ? "fallback_only" : "auto");
  if (mode === "fallback_only" && platform !== "win32") {
    return false;
  }

  try {
    let child: ChildProcess;
    if (platform === "win32") {
      // Pass URL via env var (never string-interpolated into shell args) with shell: false.
      // CRITICAL: Do NOT set `detached: true` for Windows `powershell.exe` + `stdio: "ignore"` —
      // libuv's DETACHED_PROCESS flag causes Windows PowerShell 5.1 to exit 0 immediately
      // without executing `-EncodedCommand` / `-Command`.
      const encoded = Buffer.from(buildWindowsBrowserOpenScript({ mode }), "utf16le").toString("base64");
      child = doSpawn(
        "powershell.exe",
        ["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-EncodedCommand", encoded],
        {
          env: { ...process.env, KITEON_OPEN_URL: rawUrl },
          stdio: "ignore",
          shell: false,
          windowsHide: true,
          detached: false,
        },
      );
    } else if (platform === "darwin") {
      child = doSpawn("/usr/bin/open", [rawUrl], {
        stdio: "ignore",
        shell: false,
        detached: true,
      });
    } else {
      child = doSpawn("xdg-open", [rawUrl], {
        stdio: "ignore",
        shell: false,
        detached: true,
      });
    }
    child.on("error", () => {
      // Non-fatal in minimal/headless environments
    });
    child.unref();
    return true;
  } catch {
    return false;
  }
}

/**
 * Opens a one-time loopback console URL and, on Windows, verifies whether a browser actually
 * consumed the launch token within `fallbackDelayMs` (default 2.5s). Uses `default_only` on the
 * initial launch so Node strictly owns the single fallback transition without double-launching.
 */
export function openConsoleUrlWithFallback(options: {
  url: string;
  token: string;
  isTokenPending: (token: string) => boolean;
  platform?: NodeJS.Platform;
  fallbackDelayMs?: number;
  openFn?: typeof openLoopbackBrowserUrl;
  onFallback?: () => void;
  onSettled?: () => void;
}): { opened: boolean; cancelFallback: () => void } {
  const platform = options.platform ?? process.platform;
  const openFn = options.openFn ?? openLoopbackBrowserUrl;
  const opened = openFn(options.url, {
    platform,
    ...(platform === "win32" ? { mode: "default_only" as const } : {}),
  });

  if (!opened || platform !== "win32") {
    options.onSettled?.();
    return { opened, cancelFallback: () => {} };
  }

  let settled = false;
  const delayMs = Math.max(50, options.fallbackDelayMs ?? 2_500);
  const timer = setTimeout(() => {
    if (settled) return;
    settled = true;
    try {
      if (options.isTokenPending(options.token)) {
        options.onFallback?.();
        openFn(options.url, { platform, mode: "fallback_only", fallbackOnly: true });
      }
    } finally {
      options.onSettled?.();
    }
  }, delayMs);
  timer.unref();

  return {
    opened,
    cancelFallback: () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      options.onSettled?.();
    },
  };
}

export function shouldEnableSystemTray(options: {
  disabledByFlag?: boolean;
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
}): TrayAvailabilityDecision {
  const platform = options.platform ?? process.platform;
  const env = options.env ?? process.env;
  if (options.disabledByFlag) {
    return { enabled: false, platform, reason: "Disabled by --no-tray flag" };
  }
  if (env.KITEON_NO_TRAY === "1" || env.KITEON_NO_TRAY?.toLowerCase() === "true") {
    return { enabled: false, platform, reason: "Disabled by KITEON_NO_TRAY environment variable" };
  }
  if (env.CI === "true" || env.CI === "1") {
    return { enabled: false, platform, reason: "Headless CI environment detected" };
  }
  if (env.SSH_CONNECTION || env.SSH_TTY) {
    return { enabled: false, platform, reason: "SSH session detected; using headless fallback" };
  }
  if (platform === "win32") {
    return { enabled: true, platform, reason: "Windows built-in PowerShell + .NET NotifyIcon" };
  }
  if (platform === "darwin") {
    return { enabled: true, platform, reason: "macOS built-in osascript + AppKit NSStatusBar" };
  }
  return {
    enabled: false,
    platform,
    reason: `Graceful headless fallback on ${platform} (zero prebuilt tray binaries)`,
  };
}

/**
 * Auditable, zero-binary Windows tray script using built-in .NET WinForms NotifyIcon.
 * Draws the Kiteon Teal geometric diamond programmatically in memory (no .ico binary)
 * and exits cleanly when Node closes stdin or terminates.
 */
export function buildWindowsTrayScript(): string {
  return [
    "$ErrorActionPreference = 'Stop'",
    "$ProgressPreference = 'SilentlyContinue'",
    "[Console]::InputEncoding = [System.Text.Encoding]::UTF8",
    "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8",
    "Add-Type -AssemblyName System.Windows.Forms",
    "Add-Type -AssemblyName System.Drawing",
    "Add-Type -TypeDefinition @'",
    "using System;",
    "using System.Collections.Concurrent;",
    "using System.IO;",
    "using System.Runtime.InteropServices;",
    "using System.Threading;",
    "public static class KiteonTrayWin32 {",
    "  [DllImport(\"user32.dll\", SetLastError = true)] public static extern bool DestroyIcon(IntPtr hIcon);",
    "  private static readonly ConcurrentQueue<string> Queue = new ConcurrentQueue<string>();",
    "  private static volatile bool _stdinClosed = false;",
    "  public static void StartStdinReader() {",
    "    var thread = new Thread(() => {",
    "      try {",
    "        string line;",
    "        while ((line = Console.In.ReadLine()) != null) { Queue.Enqueue(line); }",
    "      } catch (IOException) {",
    "      } catch (ObjectDisposedException) {",
    "      } finally { _stdinClosed = true; }",
    "    });",
    "    thread.IsBackground = true;",
    "    thread.Start();",
    "  }",
    "  public static bool TryDequeue(out string line) { return Queue.TryDequeue(out line); }",
    "  public static bool IsStdinClosed() { return _stdinClosed; }",
    "}",
    "'@",
    "[System.Windows.Forms.Application]::EnableVisualStyles()",
    "",
    "$bmp = New-Object System.Drawing.Bitmap(32, 32)",
    "$g = [System.Drawing.Graphics]::FromImage($bmp)",
    "$g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias",
    "$g.Clear([System.Drawing.Color]::Transparent)",
    "$darkBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 15, 118, 110))",
    "$lightBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 80, 169, 161))",
    "$topPts = [System.Drawing.Point[]]@((New-Object System.Drawing.Point(16, 2)), (New-Object System.Drawing.Point(29, 14)), (New-Object System.Drawing.Point(16, 14)))",
    "$leftPts = [System.Drawing.Point[]]@((New-Object System.Drawing.Point(16, 2)), (New-Object System.Drawing.Point(3, 14)), (New-Object System.Drawing.Point(16, 14)))",
    "$botLeftPts = [System.Drawing.Point[]]@((New-Object System.Drawing.Point(3, 16)), (New-Object System.Drawing.Point(16, 16)), (New-Object System.Drawing.Point(16, 30)))",
    "$botRightPts = [System.Drawing.Point[]]@((New-Object System.Drawing.Point(29, 16)), (New-Object System.Drawing.Point(16, 16)), (New-Object System.Drawing.Point(16, 30)))",
    "$g.FillPolygon($lightBrush, $topPts)",
    "$g.FillPolygon($darkBrush, $leftPts)",
    "$g.FillPolygon($lightBrush, $botLeftPts)",
    "$g.FillPolygon($darkBrush, $botRightPts)",
    "$g.Dispose()",
    "$darkBrush.Dispose()",
    "$lightBrush.Dispose()",
    "$hIcon = $bmp.GetHicon()",
    "$icon = [System.Drawing.Icon]::FromHandle($hIcon)",
    "",
    "$notify = New-Object System.Windows.Forms.NotifyIcon",
    "$notify.Icon = $icon",
    "$initialStatus = if ($env:KITEON_TRAY_STATUS) { $env:KITEON_TRAY_STATUS } else { 'Kiteon Daemon' }",
    "$notify.Text = if ($initialStatus.Length -gt 63) { $initialStatus.Substring(0, 63) } else { $initialStatus }",
    "",
    "$menu = New-Object System.Windows.Forms.ContextMenuStrip",
    "$statusItem = New-Object System.Windows.Forms.ToolStripMenuItem($initialStatus)",
    "$statusItem.Enabled = $false",
    "$openItem = New-Object System.Windows.Forms.ToolStripMenuItem('Open Console')",
    "$pairItem = New-Object System.Windows.Forms.ToolStripMenuItem('Pairing QR')",
    "$shortcutItem = New-Object System.Windows.Forms.ToolStripMenuItem('Create Desktop Shortcut')",
    "$quitItem = New-Object System.Windows.Forms.ToolStripMenuItem('Quit Daemon')",
    "$menu.Items.Add($statusItem) | Out-Null",
    "$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null",
    "$menu.Items.Add($openItem) | Out-Null",
    "$menu.Items.Add($pairItem) | Out-Null",
    "$menu.Items.Add($shortcutItem) | Out-Null",
    "$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null",
    "$menu.Items.Add($quitItem) | Out-Null",
    "$notify.ContextMenuStrip = $menu",
    "",
    "$emit = { param($act) [Console]::Out.WriteLine('ACTION:' + $act); [Console]::Out.Flush() }",
    "$openItem.Add_Click({ & $emit 'open_console' })",
    "$pairItem.Add_Click({ & $emit 'open_pairing' })",
    "$shortcutItem.Add_Click({ & $emit 'create_desktop_shortcut' })",
    "$notify.Add_DoubleClick({ & $emit 'open_console' })",
    "$quitItem.Add_Click({ & $emit 'quit'; [System.Windows.Forms.Application]::ExitThread() })",
    "$notify.Visible = $true",
    "",
    "$parentPid = 0",
    "[void][int]::TryParse($env:KITEON_PARENT_PID, [ref]$parentPid)",
    "[KiteonTrayWin32]::StartStdinReader()",
    "$script:readySent = $false",
    "$script:tickCount = 0",
    "$timer = New-Object System.Windows.Forms.Timer",
    "$timer.Interval = 200",
    "$timer.Add_Tick({",
    "  if (-not $script:readySent) {",
    "    $script:readySent = $true",
    "    [Console]::Out.WriteLine('TRAY:READY')",
    "    [Console]::Out.Flush()",
    "  }",
    "  $script:tickCount++",
    "  if ($parentPid -gt 0 -and ($script:tickCount % 10) -eq 0) {",
    "    $parentProc = $null",
    "    try {",
    "      $parentProc = [System.Diagnostics.Process]::GetProcessById($parentPid)",
    "      if ($parentProc.HasExited) { [System.Windows.Forms.Application]::ExitThread(); return }",
    "    } catch {",
    "      [System.Windows.Forms.Application]::ExitThread(); return",
    "    } finally {",
    "      if ($parentProc -ne $null) { $parentProc.Dispose() }",
    "    }",
    "  }",
    "  $line = $null",
    "  while ([KiteonTrayWin32]::TryDequeue([ref]$line)) {",
    "    if ($line -eq 'QUIT') { [System.Windows.Forms.Application]::ExitThread(); return }",
    "    if ($line.StartsWith('STATUS:')) {",
    "      $txt = $line.Substring(7).Trim()",
    "      if ($txt.Length -gt 0) {",
    "        $statusItem.Text = $txt",
    "        $notify.Text = if ($txt.Length -gt 63) { $txt.Substring(0, 63) } else { $txt }",
    "      }",
    "    }",
    "  }",
    "  if ([KiteonTrayWin32]::IsStdinClosed()) { [System.Windows.Forms.Application]::ExitThread(); return }",
    "})",
    "$timer.Start()",
    "",
    "try {",
    "  [System.Windows.Forms.Application]::Run()",
    "} finally {",
    "  $timer.Stop()",
    "  $timer.Dispose()",
    "  $notify.Visible = $false",
    "  $notify.Dispose()",
    "  $menu.Dispose()",
    "  $icon.Dispose()",
    "  [void][KiteonTrayWin32]::DestroyIcon($hIcon)",
    "  $bmp.Dispose()",
    "}",
  ].join("\n");
}

/**
 * Auditable, zero-binary macOS menu bar adapter using built-in JXA (`osascript -l JavaScript`)
 * + AppKit `NSStatusBar`. Communicates actions over stdout and exits cleanly if parent exits.
 */
export function buildMacOsTrayScript(): string {
  return [
    "ObjC.import('Cocoa');",
    "ObjC.import('stdlib');",
    "ObjC.import('unistd');",
    "var env = $.NSProcessInfo.processInfo.environment;",
    "var parentPid = parseInt(ObjC.unwrap(env.objectForKey('KITEON_PARENT_PID')) || '0', 10);",
    "var initialStatus = ObjC.unwrap(env.objectForKey('KITEON_TRAY_STATUS')) || 'Kiteon Daemon';",
    "var stdoutHandle = $.NSFileHandle.fileHandleWithStandardOutput;",
    "var stdinHandle = $.NSFileHandle.fileHandleWithStandardInput;",
    "var stdinBuf = '';",
    "function emitAction(act) {",
    "  var data = $('ACTION:' + act + '\\n').dataUsingEncoding($.NSUTF8StringEncoding);",
    "  stdoutHandle.writeData(data);",
    "}",
    "var app = $.NSApplication.sharedApplication;",
    "app.setActivationPolicy($.NSApplicationActivationPolicyAccessory);",
    "var statusItem = $.NSStatusBar.systemStatusBar.statusItemWithLength($.NSVariableStatusItemLength);",
    "statusItem.button.title = 'Kiteon';",
    "var menu = $.NSMenu.alloc.init;",
    "var statusMenuItem = $.NSMenuItem.alloc.initWithTitleActionKeyEquivalent(initialStatus, null, '');",
    "statusMenuItem.enabled = false;",
    "menu.addItem(statusMenuItem);",
    "menu.addItem($.NSMenuItem.separatorItem);",
    "ObjC.registerSubclass({",
    "  name: 'KiteonTrayHandler',",
    "  methods: {",
    "    'openConsole:': { types: ['void', ['id']], implementation: function() { emitAction('open_console'); } },",
    "    'openPairing:': { types: ['void', ['id']], implementation: function() { emitAction('open_pairing'); } },",
    "    'quitDaemon:': { types: ['void', ['id']], implementation: function() { emitAction('quit'); app.terminate(null); } },",
    "    'onStdinRead:': { types: ['void', ['id']], implementation: function(notif) {",
    "      var data = notif.userInfo.objectForKey($.NSFileHandleNotificationDataItem);",
    "      if (!data || data.length === 0) { app.terminate(null); return; }",
    "      var chunk = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding)) || '';",
    "      stdinBuf += chunk;",
    "      var nl;",
    "      while ((nl = stdinBuf.indexOf('\\n')) !== -1) {",
    "        var line = stdinBuf.slice(0, nl).trim();",
    "        stdinBuf = stdinBuf.slice(nl + 1);",
    "        if (line === 'QUIT') { app.terminate(null); return; }",
    "        if (line.indexOf('STATUS:') === 0) {",
    "          var txt = line.slice(7).trim();",
    "          if (txt.length > 0) { statusMenuItem.title = txt; }",
    "        }",
    "      }",
    "      stdinHandle.readInBackgroundAndNotify;",
    "    } },",
    "    'checkParent:': { types: ['void', ['id']], implementation: function() {",
    "      if (parentPid > 0 && $.kill(parentPid, 0) !== 0) { app.terminate(null); }",
    "    } }",
    "  }",
    "});",
    "var handler = $.KiteonTrayHandler.alloc.init;",
    "$.NSNotificationCenter.defaultCenter.addObserverSelectorNameObject(handler, 'onStdinRead:', $.NSFileHandleReadCompletionNotification, stdinHandle);",
    "stdinHandle.readInBackgroundAndNotify;",
    "var openItem = $.NSMenuItem.alloc.initWithTitleActionKeyEquivalent('Open Console', 'openConsole:', '');",
    "openItem.target = handler;",
    "menu.addItem(openItem);",
    "var pairItem = $.NSMenuItem.alloc.initWithTitleActionKeyEquivalent('Pairing QR', 'openPairing:', '');",
    "pairItem.target = handler;",
    "menu.addItem(pairItem);",
    "menu.addItem($.NSMenuItem.separatorItem);",
    "var quitItem = $.NSMenuItem.alloc.initWithTitleActionKeyEquivalent('Quit Daemon', 'quitDaemon:', '');",
    "quitItem.target = handler;",
    "menu.addItem(quitItem);",
    "statusItem.menu = menu;",
    "$.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(1.5, handler, 'checkParent:', null, true);",
    "stdoutHandle.writeData($('TRAY:READY\\n').dataUsingEncoding($.NSUTF8StringEncoding));",
    "app.run;",
  ].join("\n");
}

/**
 * Manages the lightweight zero-binary OS-native tray process with graceful headless fallback.
 */
export class SystemTrayController {
  private readonly options: SystemTrayOptions;
  private readonly decision: TrayAvailabilityDecision;
  private child: ChildProcess | null = null;
  private stdoutBuf = "";
  private stderrBuf = "";
  private ready = false;
  private stopped = false;

  constructor(options: SystemTrayOptions) {
    this.options = options;
    this.decision = shouldEnableSystemTray({
      disabledByFlag: options.disabledByFlag,
      platform: options.platform,
      env: options.env,
    });
  }

  get availability(): TrayAvailabilityDecision {
    return { ...this.decision };
  }

  get isActive(): boolean {
    return !this.stopped && this.child !== null && this.child.exitCode === null;
  }

  get isReady(): boolean {
    return this.isActive && this.ready;
  }

  start(): boolean {
    if (this.stopped || this.child) return false;
    if (!this.decision.enabled) {
      this.options.onLog?.("info", `System tray inactive: ${this.decision.reason}`);
      return false;
    }

    const doSpawn = this.options.spawnFn ?? spawn;
    const baseEnv: NodeJS.ProcessEnv = {
      ...(this.options.env ?? process.env),
      KITEON_PARENT_PID: String(process.pid),
      KITEON_TRAY_STATUS: (this.options.initialStatus ?? "Kiteon Daemon").slice(0, 120),
    };

    try {
      let proc: ChildProcess;
      if (this.decision.platform === "win32") {
        // Encode script as UTF-16LE Base64 for -EncodedCommand so stdin stays clean for live STATUS updates
        const encoded = Buffer.from(buildWindowsTrayScript(), "utf16le").toString("base64");
        proc = doSpawn(
          "powershell.exe",
          ["-NoProfile", "-NonInteractive", "-STA", "-WindowStyle", "Hidden", "-EncodedCommand", encoded],
          {
            env: baseEnv,
            stdio: ["pipe", "pipe", "pipe"],
            shell: false,
            windowsHide: true,
          },
        );
      } else {
        proc = doSpawn("/usr/bin/osascript", ["-l", "JavaScript", "-e", buildMacOsTrayScript()], {
          env: baseEnv,
          stdio: ["pipe", "pipe", "pipe"],
          shell: false,
        });
      }

      this.child = proc;
      this.ready = false;
      this.stdoutBuf = "";
      this.stderrBuf = "";
      proc.stdin?.on("error", () => {});
      proc.stdout?.setEncoding("utf8");
      proc.stdout?.on("data", (chunk: string) => this.handleStdout(chunk));
      // Always drain stderr so Windows pipe buffers never stall the tray UI thread
      proc.stderr?.setEncoding("utf8");
      proc.stderr?.on("data", (chunk: string) => this.handleStderr(chunk));
      proc.on("error", (err) => {
        if (this.child === proc) {
          this.child = null;
          this.ready = false;
        }
        this.options.onLog?.("warn", `System tray fallback (${err.message})`);
      });
      proc.on("close", () => {
        if (this.child === proc) {
          this.child = null;
          this.ready = false;
        }
      });
      this.options.onLog?.("info", `System tray started (${this.decision.reason})`);
      return true;
    } catch (err) {
      this.options.onLog?.(
        "warn",
        `System tray failed to start; continuing headless (${err instanceof Error ? err.message : String(err)})`,
      );
      return false;
    }
  }

  updateStatus(summary: string): void {
    const clean = summary.replace(/[\r\n]/g, " ").trim().slice(0, 120);
    if (!clean || !this.child || !this.child.stdin || this.child.stdin.destroyed) return;
    if (this.decision.platform === "win32" || this.decision.platform === "darwin") {
      try {
        this.child.stdin.write(`STATUS:${clean}\n`, "utf8");
      } catch {
        // ignore pipe write failures
      }
    }
  }

  stop(): void {
    this.stopped = true;
    this.ready = false;
    const proc = this.child;
    this.child = null;
    if (!proc) return;
    try {
      if (proc.stdin && !proc.stdin.destroyed) {
        if (this.decision.platform === "win32" || this.decision.platform === "darwin") {
          proc.stdin.write("QUIT\n", "utf8");
        }
        proc.stdin.end();
      }
    } catch {
      // ignore
    }
    const timer = setTimeout(() => {
      if (proc.exitCode === null) {
        try {
          proc.kill();
        } catch {
          // ignore
        }
      }
    }, 500);
    timer.unref();
  }

  private handleStdout(chunk: string): void {
    this.stdoutBuf += chunk;
    let idx = this.stdoutBuf.indexOf("\n");
    while (idx !== -1) {
      const line = this.stdoutBuf.slice(0, idx).trim();
      this.stdoutBuf = this.stdoutBuf.slice(idx + 1);
      if (line === "TRAY:READY") {
        this.ready = true;
      } else if (line === "ACTION:open_console") {
        this.options.onAction("open_console");
      } else if (line === "ACTION:open_pairing") {
        this.options.onAction("open_pairing");
      } else if (line === "ACTION:create_desktop_shortcut") {
        this.options.onAction("create_desktop_shortcut");
      } else if (line === "ACTION:quit") {
        this.options.onAction("quit");
      }
      idx = this.stdoutBuf.indexOf("\n");
    }
    if (this.stdoutBuf.length > 4096) {
      this.stdoutBuf = "";
    }
  }

  private handleStderr(chunk: string): void {
    this.stderrBuf += chunk;
    let idx = this.stderrBuf.indexOf("\n");
    while (idx !== -1) {
      const line = this.stderrBuf.slice(0, idx).trim();
      this.stderrBuf = this.stderrBuf.slice(idx + 1);
      if (
        line &&
        !line.startsWith("#< CLIXML") &&
        !line.startsWith("<Objs ") &&
        !line.startsWith("<Obj ") &&
        !line.startsWith("</Objs>")
      ) {
        this.options.onLog?.("warn", `System tray stderr: ${line.slice(0, 240)}`);
      }
      idx = this.stderrBuf.indexOf("\n");
    }
    if (this.stderrBuf.length > 4096) {
      this.stderrBuf = "";
    }
  }
}
