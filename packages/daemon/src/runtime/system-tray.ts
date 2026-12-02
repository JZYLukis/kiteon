import { ChildProcess, spawn } from "node:child_process";

export type TrayAction = "open_console" | "open_pairing" | "quit";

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

export function openLoopbackBrowserUrl(
  rawUrl: string,
  options?: { platform?: NodeJS.Platform; spawnFn?: typeof spawn },
): boolean {
  if (!isValidLoopbackConsoleUrl(rawUrl)) {
    return false;
  }
  const platform = options?.platform ?? process.platform;
  const doSpawn = options?.spawnFn ?? spawn;

  try {
    let child: ChildProcess;
    if (platform === "win32") {
      // Pass URL via env var (never string-interpolated into shell args) with shell: false
      child = doSpawn(
        "powershell.exe",
        ["-NoProfile", "-NonInteractive", "-Command", "Start-Process -FilePath $env:KITEON_OPEN_URL"],
        {
          env: { ...process.env, KITEON_OPEN_URL: rawUrl },
          stdio: "ignore",
          shell: false,
          windowsHide: true,
          detached: true,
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
    "[Console]::InputEncoding = [System.Text.Encoding]::UTF8",
    "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8",
    "Add-Type -AssemblyName System.Windows.Forms",
    "Add-Type -AssemblyName System.Drawing",
    "Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class KiteonTrayWin32 { [DllImport(\"user32.dll\", SetLastError = true)] public static extern bool DestroyIcon(IntPtr hIcon); }'",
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
    "$notify.Visible = $true",
    "$initialStatus = if ($env:KITEON_TRAY_STATUS) { $env:KITEON_TRAY_STATUS } else { 'Kiteon Daemon' }",
    "$notify.Text = if ($initialStatus.Length -gt 63) { $initialStatus.Substring(0, 63) } else { $initialStatus }",
    "",
    "$menu = New-Object System.Windows.Forms.ContextMenuStrip",
    "$statusItem = New-Object System.Windows.Forms.ToolStripMenuItem($initialStatus)",
    "$statusItem.Enabled = $false",
    "$openItem = New-Object System.Windows.Forms.ToolStripMenuItem('Open Console')",
    "$pairItem = New-Object System.Windows.Forms.ToolStripMenuItem('Pairing QR')",
    "$quitItem = New-Object System.Windows.Forms.ToolStripMenuItem('Quit Daemon')",
    "$menu.Items.Add($statusItem) | Out-Null",
    "$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null",
    "$menu.Items.Add($openItem) | Out-Null",
    "$menu.Items.Add($pairItem) | Out-Null",
    "$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null",
    "$menu.Items.Add($quitItem) | Out-Null",
    "$notify.ContextMenuStrip = $menu",
    "",
    "$emit = { param($act) [Console]::Out.WriteLine('ACTION:' + $act); [Console]::Out.Flush() }",
    "$openItem.Add_Click({ & $emit 'open_console' })",
    "$pairItem.Add_Click({ & $emit 'open_pairing' })",
    "$notify.Add_DoubleClick({ & $emit 'open_console' })",
    "$quitItem.Add_Click({ & $emit 'quit'; [System.Windows.Forms.Application]::ExitThread() })",
    "",
    "$parentPid = 0",
    "[void][int]::TryParse($env:KITEON_PARENT_PID, [ref]$parentPid)",
    "$readTask = [Console]::In.ReadLineAsync()",
    "$timer = New-Object System.Windows.Forms.Timer",
    "$timer.Interval = 300",
    "$timer.Add_Tick({",
    "  if ($parentPid -gt 0) {",
    "    try { [void](Get-Process -Id $parentPid -ErrorAction Stop) } catch { [System.Windows.Forms.Application]::ExitThread(); return }",
    "  }",
    "  while ($readTask -ne $null -and $readTask.IsCompleted) {",
    "    $line = $readTask.Result",
    "    if ($line -eq $null) { [System.Windows.Forms.Application]::ExitThread(); return }",
    "    if ($line -eq 'QUIT') { [System.Windows.Forms.Application]::ExitThread(); return }",
    "    if ($line.StartsWith('STATUS:')) {",
    "      $txt = $line.Substring(7).Trim()",
    "      if ($txt.Length -gt 0) {",
    "        $statusItem.Text = $txt",
    "        $notify.Text = if ($txt.Length -gt 63) { $txt.Substring(0, 63) } else { $txt }",
    "      }",
    "    }",
    "    $readTask = [Console]::In.ReadLineAsync()",
    "  }",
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
      proc.stdin?.on("error", () => {});
      proc.stdout?.setEncoding("utf8");
      proc.stdout?.on("data", (chunk: string) => this.handleStdout(chunk));
      proc.on("error", (err) => {
        if (this.child === proc) this.child = null;
        this.options.onLog?.("warn", `System tray fallback (${err.message})`);
      });
      proc.on("close", () => {
        if (this.child === proc) this.child = null;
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
      if (line === "ACTION:open_console") {
        this.options.onAction("open_console");
      } else if (line === "ACTION:open_pairing") {
        this.options.onAction("open_pairing");
      } else if (line === "ACTION:quit") {
        this.options.onAction("quit");
      }
      idx = this.stdoutBuf.indexOf("\n");
    }
    if (this.stdoutBuf.length > 4096) {
      this.stdoutBuf = "";
    }
  }
}
