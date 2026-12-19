#!/usr/bin/env node
import readline from "node:readline";
import { DaemonCliOptions, isLoopbackBindHost, parseDaemonCliArgs } from "./cli-args.js";
import { KiteonConsoleServer } from "./console/console-server.js";
import { DaemonHub } from "./runtime/daemon-hub.js";
import { updateDesktopShortcuts } from "./runtime/desktop-shortcuts.js";
import { createDefaultHostConfig, DaemonHostConfig, loadHostConfig, validateAndNormalizeHostConfig } from "./runtime/host-config.js";
import { hasValidOrcaPairingFile } from "./runtime/discovery.js";
import { acquireInstanceLock } from "./runtime/instance-lock.js";
import { redactSensitiveText } from "./runtime/log-hub.js";
import { openConsoleUrlWithFallback, SystemTrayController } from "./runtime/system-tray.js";
import { renderPairingQr } from "./server/lan-network.js";

function printHelp(): void {
  console.log(`Kiteon Daemon — End-to-End Encrypted Universal Mobile Cockpit Hub

Usage:
  kiteon-daemon [options]

Backend Options:
  --backend <acp|paseo|opencode|qwen|orca> Single active backend connector (default: acp or saved config.json)
  --backends <list>              Comma-separated multi-connector hub (e.g. paseo,opencode,qwen,orca,acp)
  --paseo-url <ws://...|wss://>  Paseo WebSocket URL (default: ws://127.0.0.1:6767/ws)
  --paseo-password <secret>      Paseo password (prefer PASEO_PASSWORD env var)
  --allow-insecure-remote-paseo  Allow non-loopback ws:// Paseo URL (not recommended)
  --opencode-url <http(s)://...> OpenCode Server URL (default: http://127.0.0.1:4096)
  --opencode-username <user>     OpenCode HTTP Basic Auth username (default: opencode)
  --opencode-password <secret>   OpenCode HTTP Basic Auth password (prefer OPENCODE_SERVER_PASSWORD)
  --allow-insecure-remote-opencode Allow non-loopback http:// OpenCode URL (not recommended)
  --qwen-url <http(s)://...>     Qwen Code Server URL (default: http://127.0.0.1:4170)
  --qwen-token <secret>          Qwen Code Server Bearer token (prefer QWEN_SERVER_TOKEN)
  --allow-insecure-remote-qwen   Allow non-loopback http:// Qwen Server URL (not recommended)
  --orca-url <ws://...|wss://>   Override paired Orca E2EE v2 WebSocket URL (default: from orca-pairing.json)
  --allow-insecure-remote-orca   Allow non-loopback ws:// Orca URL (not recommended)
  --agy-bin <path>               Antigravity CLI executable (default: agy)
  --zcode-acp-bin <path>         Path to standalone zcode-acp adapter
  --zcode-cli <path>             Path to zcode CLI executable
  --zcode-builtin-config <path>  Path to zcode builtin provider config
  --default-engine <id>          Default engine ID for new threads

Network & Blind Relay Options:
  --host <addr>                  E2EE WebSocket bind address (default: 0.0.0.0)
  --local-only                   Bind strictly to 127.0.0.1 (disable LAN listener; use with Blind Relay on untrusted Wi-Fi; or KITEON_LOCAL_ONLY=1)
  --port <port>                  E2EE WebSocket port (default: 8765)
  --url <ws://...>               Override advertised LAN WebSocket URL in pairing QR
  --relay <wss://...>            Self-hosted Blind Relay base URL (or KITEON_RELAY_URL)
  --relay-token <secret>         Relay access token (prefer KITEON_RELAY_TOKEN env var)
  --ttl-seconds <30..3600>       Pairing token TTL in seconds (default: 300)

Console, Tray & General Options:
  --data-dir <dir>               Data directory (default: ~/.kiteon/daemon)
  --name <label>                 Host display name (default: Kiteon Host)
  --console-port <port>          Loopback 127.0.0.1 console port (default: 8766)
  --no-console                   Disable local 127.0.0.1 browser console
  --no-tray                      Disable OS-native system tray indicator
  --no-open                      Do not auto-open browser console on startup
  --no-qr                        Do not render Unicode QR in terminal
  --light-terminal               Render non-inverted terminal QR for light backgrounds
  -h, --help                     Show this help message
`);
}

function mergeCliIntoHostConfig(saved: DaemonHostConfig, opts: DaemonCliOptions): DaemonHostConfig {
  const f = opts.explicitFlags;
  const merged: DaemonHostConfig = structuredClone(saved);

  if (f.has("--name")) {
    merged.daemonName = opts.daemonName;
  }
  if (f.has("--backends") || f.has("env:backends")) {
    merged.enabledBackends = [...opts.enabledBackends];
    merged.backend = opts.backend;
  } else if (f.has("--backend") || f.has("env:backend")) {
    merged.backend = opts.backend;
    merged.enabledBackends = [opts.backend];
  }
  if (f.has("--paseo-url") || f.has("env:paseoUrl")) {
    merged.paseo.url = opts.paseoUrl;
  }
  if (f.has("--allow-insecure-remote-paseo")) {
    merged.paseo.allowInsecureRemote = opts.allowInsecureRemotePaseo;
  }
  if (f.has("--opencode-url") || f.has("env:opencodeUrl")) {
    merged.opencode.url = opts.opencodeUrl;
  }
  if (f.has("--opencode-username") || f.has("env:opencodeUsername")) {
    merged.opencode.username = opts.opencodeUsername;
  }
  if (f.has("--allow-insecure-remote-opencode")) {
    merged.opencode.allowInsecureRemote = opts.allowInsecureRemoteOpenCode;
  }
  if (f.has("--qwen-url") || f.has("env:qwenUrl")) {
    merged.qwen.url = opts.qwenUrl;
  }
  if (f.has("--allow-insecure-remote-qwen")) {
    merged.qwen.allowInsecureRemote = opts.allowInsecureRemoteQwen;
  }
  if (f.has("--orca-url") || f.has("env:orcaUrl")) {
    merged.orca.url = opts.orcaUrl;
  }
  if (f.has("--allow-insecure-remote-orca")) {
    merged.orca.allowInsecureRemote = opts.allowInsecureRemoteOrca;
  }
  if (f.has("--agy-bin")) {
    merged.acp.agyCommand = opts.engineCmd;
  }
  if (f.has("--zcode-acp-bin") && opts.zcodeAcpBin) {
    merged.acp.zcodeAcpBin = opts.zcodeAcpBin;
  }
  if (f.has("--zcode-cli") && opts.zcodeCli) {
    merged.acp.zcodeCli = opts.zcodeCli;
  }
  if (f.has("--zcode-builtin-config") && opts.zcodeBuiltinConfig) {
    merged.acp.zcodeBuiltinConfig = opts.zcodeBuiltinConfig;
  }
  if (f.has("--default-engine") && opts.defaultEngine) {
    merged.acp.defaultEngineId = opts.defaultEngine;
  }
  if (f.has("--relay") || f.has("env:relayUrl")) {
    if (opts.relayUrl) {
      merged.relay.enabled = true;
      merged.relay.baseUrl = opts.relayUrl;
    }
  }
  if (f.has("--url") && opts.explicitUrl) {
    merged.network.explicitUrl = opts.explicitUrl;
  } else if ((f.has("--local-only") || f.has("env:localOnly")) && isLoopbackBindHost(opts.host)) {
    merged.network.explicitUrl = undefined;
  }
  if (f.has("--ttl-seconds")) {
    merged.network.ttlSeconds = opts.ttlSeconds;
  }

  return merged;
}

async function main(): Promise<void> {
  const opts = parseDaemonCliArgs(process.argv.slice(2));
  if (opts.help) {
    printHelp();
    return;
  }

  // 1. Per-dataDir single-instance lock: relaunching focuses running console instead of port collisions
  const lockRes = await acquireInstanceLock(opts.dataDir);
  if (!lockRes.acquired) {
    if (lockRes.focusedExisting) {
      console.log(
        `[kiteon-daemon] Already running for ${opts.dataDir} (PID ${lockRes.existingPid}); opened its local console.`,
      );
      process.exit(0);
    }
    throw new Error(
      `Another Kiteon Daemon instance (PID ${lockRes.existingPid}) is already using ${opts.dataDir}.`,
    );
  }
  const lockHandle = lockRes.handle;
  const isSilentLaunch = process.env.KITEON_SILENT_LAUNCH === "1";

  let shuttingDown = false;
  let fatalHandling = false;
  let tray: SystemTrayController | null = null;
  let consoleServer: KiteonConsoleServer | null = null;
  let hub: DaemonHub | null = null;
  let rl: readline.Interface | null = null;

  const handleFatalProcessError = (kind: string, err: unknown): void => {
    if (fatalHandling) return;
    fatalHandling = true;
    const rawMsg = err instanceof Error ? err.stack ?? err.message : String(err);
    const safeMsg = hub ? hub.logHub.redactText(rawMsg) : redactSensitiveText(rawMsg);
    console.error(`[kiteon-daemon] Fatal ${kind}: ${safeMsg}`);
    try {
      tray?.stop();
    } catch {
      // ignore
    }
    try {
      lockHandle.release();
    } catch {
      // ignore
    }
    process.exit(1);
  };
  process.on("unhandledRejection", (reason) => handleFatalProcessError("unhandledRejection", reason));
  process.on("uncaughtException", (err) => handleFatalProcessError("uncaughtException", err));

  const formatTraySummary = (): string => {
    if (!hub) return "Kiteon Daemon";
    const cfg = hub.currentConfig;
    const enabledExternalCount = (cfg.externalBridges ?? []).filter((ext) => ext.enabled).length;
    const totalConnectors = cfg.enabledBackends.length + enabledExternalCount;
    const backendLabel =
      totalConnectors > 1
        ? `${totalConnectors} Backends`
        : cfg.backend === "paseo"
          ? "Paseo"
          : cfg.backend === "opencode"
            ? "OpenCode"
            : cfg.backend === "qwen"
              ? "Qwen"
              : cfg.backend === "orca"
                ? "Orca"
                : "ACP";
    const relayLabel = cfg.relay.enabled
      ? `Relay: ${hub.currentRelayStatus}`
      : isLoopbackBindHost(opts.host)
        ? "Local-only"
        : "LAN";
    return `Kiteon (${backendLabel} · ${relayLabel})`;
  };

  const pendingBrowserFallbacks = new Set<() => void>();

  const openConsole = (targetTab?: "pairing"): void => {
    if (!consoleServer || shuttingDown) return;
    const ticket = consoleServer.buildOneTimeLaunchTicket(targetTab);
    let cancelFn: (() => void) | null = null;
    const res = openConsoleUrlWithFallback({
      url: ticket.url,
      token: ticket.token,
      isTokenPending: (tok) => Boolean(consoleServer?.isLaunchTokenPending(tok)),
      onFallback: () => {
        hub?.logHub.info(
          "console",
          "Default OS browser did not load the console URL within 2s; retrying with installed fallback browser.",
        );
        console.log(
          "[kiteon-daemon] Default browser did not open the console; retrying with Chrome/Edge fallback...",
        );
      },
      onSettled: () => {
        if (cancelFn) pendingBrowserFallbacks.delete(cancelFn);
      },
    });
    cancelFn = res.cancelFallback;
    if (res.opened && process.platform === "win32") {
      pendingBrowserFallbacks.add(cancelFn);
    }
    if (process.env.KITEON_SILENT_LAUNCH !== "1") {
      console.log(`[kiteon-daemon] Console one-time link (valid 2m): ${ticket.url}`);
    }
    if (res.opened) {
      console.log(
        "[kiteon-daemon] Opening console in your browser... If it did not pop up, open the link above manually or right-click the Kiteon tray icon.",
      );
    }
  };

  const shutdown = async (): Promise<void> => {
    if (shuttingDown) return;
    shuttingDown = true;
    console.log("\n[kiteon-daemon] Shutting down...");
    let exitCode = 0;
    try {
      for (const cancel of Array.from(pendingBrowserFallbacks)) {
        cancel();
      }
      pendingBrowserFallbacks.clear();
      rl?.close();
      tray?.stop();
      if (consoleServer) {
        await consoleServer.close();
      }
      if (hub) {
        await hub.shutdown();
      }
    } catch (err) {
      exitCode = 1;
      console.error(`[kiteon-daemon] Shutdown error: ${err instanceof Error ? err.message : String(err)}`);
    } finally {
      lockHandle.release();
      process.exit(exitCode);
    }
  };

  process.on("SIGINT", () => void shutdown());
  process.on("SIGTERM", () => void shutdown());

  try {
    let savedConfig: DaemonHostConfig;
    let corruptConfigMessage: string | undefined;
    try {
      savedConfig = loadHostConfig(opts.dataDir, opts.daemonName);
    } catch (cfgErr) {
      corruptConfigMessage = redactSensitiveText(cfgErr instanceof Error ? cfgErr.message : String(cfgErr));
      console.error(
        `[kiteon-daemon] Warning: Failed to load config.json (${corruptConfigMessage}); starting with in-memory defaults without overwriting config.json.`,
      );
      savedConfig = createDefaultHostConfig(opts.daemonName);
    }
    const effectiveConfig = validateAndNormalizeHostConfig(mergeCliIntoHostConfig(savedConfig, opts));

    const cliSecrets: { relayToken?: string; paseoPassword?: string; opencodePassword?: string; qwenToken?: string } = {
      ...(opts.explicitFlags.has("--relay-token") && opts.relayToken
        ? { relayToken: opts.relayToken }
        : {}),
      ...(opts.explicitFlags.has("--paseo-password") && opts.paseoPassword
        ? { paseoPassword: opts.paseoPassword }
        : {}),
      ...(opts.explicitFlags.has("--opencode-password") && opts.opencodePassword
        ? { opencodePassword: opts.opencodePassword }
        : {}),
      ...(opts.explicitFlags.has("--qwen-token") && opts.qwenToken
        ? { qwenToken: opts.qwenToken }
        : {}),
    };

    const explicitBackendRequested =
      opts.explicitFlags.has("--backend") ||
      opts.explicitFlags.has("env:backend") ||
      opts.explicitFlags.has("--backends") ||
      opts.explicitFlags.has("env:backends");

    const createAndStartHub = async (cfg: DaemonHostConfig) => {
      const instance = new DaemonHub({
        dataDir: opts.dataDir,
        wsHost: opts.host,
        wsPort: opts.port,
        initialConfig: cfg,
        cliSecrets,
        onStateChange: () => {
          tray?.updateStatus(formatTraySummary());
        },
        onRequestQuit: () => {
          void shutdown();
        },
      });
      const startedAddr = await instance.start();
      return { instance, startedAddr };
    };

    let addr: { host: string; port: number; wsPath: string };
    try {
      const started = await createAndStartHub(effectiveConfig);
      hub = started.instance;
      addr = started.startedAddr;
    } catch (startErr) {
      const startErrCode = (startErr as NodeJS.ErrnoException | null)?.code;
      if (
        startErrCode !== "EADDRINUSE" &&
        !effectiveConfig.enabledBackends.includes("acp") &&
        effectiveConfig.enabledBackends.length > 0 &&
        effectiveConfig.enabledBackends.every((k) => k === "paseo" || k === "opencode" || k === "qwen" || k === "orca") &&
        !explicitBackendRequested
      ) {
        const savedLabel = effectiveConfig.enabledBackends.join(" + ");
        const msg = startErr instanceof Error ? startErr.message : String(startErr);
        console.warn(
          `[kiteon-daemon] Saved external backend(s) (${savedLabel}) unavailable at startup (${msg}); falling back to Native ACP so the local console remains accessible.`,
        );
        const fallbackConfig: DaemonHostConfig = {
          ...effectiveConfig,
          backend: "acp",
          enabledBackends: ["acp"],
          acp: {
            ...effectiveConfig.acp,
            enableAgy:
              effectiveConfig.acp.enableAgy ||
              (!effectiveConfig.acp.enableZcode && effectiveConfig.acp.customEngines.length === 0),
          },
        };
        const started = await createAndStartHub(fallbackConfig);
        hub = started.instance;
        addr = started.startedAddr;
        hub.logHub.warn(
          "backend",
          `Saved external backend(s) (${savedLabel}) were unreachable on boot; started on Native ACP fallback (switch back anytime in Backend & Engines).`,
        );
      } else {
        throw startErr;
      }
    }
    lockHandle.updateEndpoints({ wsPort: addr.port });
    if (corruptConfigMessage) {
      hub.logHub.warn(
        "daemon",
        `Corrupt config.json on startup (${corruptConfigMessage}); running with in-memory defaults without overwriting file.`,
      );
    }

    if (opts.enableConsole) {
      consoleServer = new KiteonConsoleServer({
        hub,
        port: opts.consolePort,
        explicitPort: opts.consolePortExplicit,
        ipcSecret: lockHandle.ipcSecret,
        onFocusRequest: (tab) => openConsole(tab),
        onRequestQuit: () => void shutdown(),
      });
      const consoleAddr = await consoleServer.start();
      lockHandle.updateEndpoints({ consolePort: consoleAddr.port, wsPort: addr.port });
    }

    tray = new SystemTrayController({
      disabledByFlag: !opts.enableTray,
      initialStatus: formatTraySummary(),
      onAction: (action) => {
        if (action === "open_console") openConsole();
        else if (action === "open_pairing") openConsole("pairing");
        else if (action === "create_desktop_shortcut") {
          void updateDesktopShortcuts({ dataDir: opts.dataDir }, { desktopShortcut: true })
            .then((res) => {
              hub?.logHub.info(
                "tray",
                res.desktopShortcut
                  ? `Created Desktop shortcut at ${res.desktopPath ?? "Desktop"}`
                  : "Desktop shortcut creation is not supported on this platform",
              );
            })
            .catch((err) => {
              hub?.logHub.warn(
                "tray",
                `Failed to create Desktop shortcut: ${err instanceof Error ? err.message : String(err)}`,
              );
            });
        } else if (action === "quit") void shutdown();
      },
      onLog: (level, message) => {
        hub?.logHub.log(level, "tray", message);
      },
    });
    tray.start();

    const printPairing = () => {
      if (!hub) return;
      const endpoints = hub.getLanEndpoints();
      const offer = hub.issuePairingOffer({ ttlSeconds: hub.currentConfig.network.ttlSeconds });
      console.log("");
      console.log(
        `[kiteon-daemon] Pairing code ready (single-use, valid ${offer.ttlSeconds}s, iface=${offer.interfaceName}${offer.relayUrl ? ", +relay" : ""}):`,
      );
      if (isSilentLaunch) {
        console.log(`  Primary URI: ${redactSensitiveText(offer.uri)}`);
      } else {
        if (opts.showQr) {
          console.log(renderPairingQr(offer.uri, { invert: opts.invertQr }));
        }
        console.log(`  Primary URI: ${offer.uri}`);
      }
      if (offer.relayUrl) {
        console.log(`  Relay URL:   ${offer.relayUrl}`);
      }
      if (endpoints.length > 1) {
        console.log("  Other detected interfaces:");
        for (const ep of endpoints.slice(1)) {
          const tag = ep.isVirtual ? "virtual" : "lan";
          console.log(`    [${tag} | ${ep.interfaceName}] ${ep.url}`);
        }
      }
      if (
        !hub.currentConfig.network.explicitUrl &&
        process.platform === "win32" &&
        !isLoopbackBindHost(addr.host)
      ) {
        console.log(
          `[kiteon-daemon] LAN tip: ensure your phone and host are on the same Wi-Fi network and Windows Firewall allows inbound TCP ${addr.port}.`,
        );
      }
      if (process.stdin.isTTY) {
        console.log(
          "[kiteon-daemon] Type 'r' + Enter for fresh pairing QR, 'c' + Enter to open console, or 'q' + Enter to stop.",
        );
      }
    };

    const currentCfg = hub.currentConfig;
    console.log(`[kiteon-daemon] Listening on ${addr.host}:${addr.port}${addr.wsPath}`);
    if (isLoopbackBindHost(addr.host)) {
      console.log(
        `[kiteon-daemon] Network scope: loopback-only (${addr.host}; inbound LAN disabled — connect via Blind Relay or local loopback)`,
      );
    } else {
      console.log(
        `[kiteon-daemon] Network scope: LAN-reachable (${addr.host}:${addr.port}; mandatory kiteon-e2ee-v1 + single-use pairing token; pass --local-only with Blind Relay on untrusted/public Wi-Fi)`,
      );
    }
    const activeConnectorIds = [
      ...currentCfg.enabledBackends,
      ...(currentCfg.externalBridges ?? []).filter((ext) => ext.enabled).map((ext) => ext.connectorId),
    ];
    console.log(
      activeConnectorIds.length > 1
        ? `[kiteon-daemon] Backends (multi-connector): ${activeConnectorIds.join(" + ")} (primary=${currentCfg.backend})`
        : currentCfg.backend === "paseo"
          ? `[kiteon-daemon] Backend: paseo (${currentCfg.paseo.url})`
          : currentCfg.backend === "opencode"
            ? `[kiteon-daemon] Backend: opencode (${currentCfg.opencode.url})`
            : currentCfg.backend === "qwen"
              ? `[kiteon-daemon] Backend: qwen (${currentCfg.qwen.url})`
              : currentCfg.backend === "orca"
                ? `[kiteon-daemon] Backend: orca (${currentCfg.orca.url ?? (hasValidOrcaPairingFile(opts.dataDir) ? "paired" : "not paired yet")})`
                : `[kiteon-daemon] Backend: acp`,
    );
    if (currentCfg.enabledBackends.includes("orca") && !hasValidOrcaPairingFile(opts.dataDir)) {
      console.log(
        consoleServer
          ? "[kiteon-daemon] Orca is not paired yet — open the Local Console to paste an orca://pair code."
          : "[kiteon-daemon] Warning: Orca is not paired yet and --no-console is set; restart without --no-console to pair via Local Console.",
      );
    }
    console.log(`[kiteon-daemon] Daemon ID: ${hub.identityHost.identityStore.daemonId}`);
    if (currentCfg.relay.enabled) {
      console.log(`[kiteon-daemon] Blind Relay uplink enabled (channelId=${hub.channelId})`);
    }
    if (consoleServer) {
      console.log(`[kiteon-daemon] Local Console: ${consoleServer.baseUrl} (loopback only)`);
      const isHeadlessEnv = Boolean(process.env.CI || process.env.SSH_CONNECTION || process.env.SSH_TTY);
      if (opts.openBrowser && !isHeadlessEnv) {
        openConsole();
      } else if (!isSilentLaunch) {
        const oneTimeUrl = consoleServer.buildOneTimeLaunchUrl();
        console.log(`[kiteon-daemon] Console one-time login URL: ${oneTimeUrl}`);
      } else {
        console.log("[kiteon-daemon] Console one-time login URL suppressed in silent launch mode.");
      }
    }

    printPairing();

    // Non-blocking startup discovery & model catalog warmup
    void hub.discoverLocal().catch(() => undefined);
    if (currentCfg.enabledBackends.includes("acp")) {
      void hub.sessionBackend
        .probeEngineModels({ force: false })
        .then(({ engines: catalog }) => {
          const summary = catalog.map((e) => `${e.id}:${e.models?.length ?? 0}`).join(", ");
          console.log(`[kiteon-daemon] Engine model catalog ready (${summary})`);
        })
        .catch(() => undefined);
    } else {
      const { engines: catalog } = await hub.sessionBackend.listEngines();
      const summary = catalog.map((e) => `${e.id}:${e.models?.length ?? 0}`).join(", ");
      console.log(`[kiteon-daemon] Bridge provider catalog ready (${summary || "none"})`);
    }

    if (process.stdin.isTTY) {
      rl = readline.createInterface({ input: process.stdin, output: process.stdout });
      rl.on("line", (line) => {
        const cmd = line.trim().toLowerCase();
        if (cmd === "r" || cmd === "refresh") {
          printPairing();
        } else if (cmd === "c" || cmd === "console") {
          if (consoleServer) {
            if (opts.openBrowser) {
              openConsole();
            } else if (!isSilentLaunch) {
              console.log(`[kiteon-daemon] Console one-time login URL: ${consoleServer.buildOneTimeLaunchUrl()}`);
            } else {
              console.log("[kiteon-daemon] Console one-time login URL suppressed in silent launch mode.");
            }
          }
        } else if (cmd === "q" || cmd === "quit" || cmd === "exit") {
          void shutdown();
        }
      });
    }
  } catch (err) {
    tray?.stop();
    if (consoleServer) {
      await consoleServer.close().catch(() => undefined);
    }
    if (hub) {
      await hub.shutdown().catch(() => undefined);
    }
    lockHandle.release();
    throw err;
  }
}

main().catch((err: unknown) => {
  const errObj = err as (NodeJS.ErrnoException & { port?: number }) | null;
  if (errObj?.code === "EADDRINUSE") {
    const busyPort = errObj.port ? ` ${errObj.port}` : "";
    console.error(
      `[kiteon-daemon] Fatal: Port${busyPort} is already in use by another process (for example, an older Kiteon Daemon instance or another local service).`,
    );
    console.error(
      `[kiteon-daemon] Tip: Stop the existing process occupying port${busyPort}, or launch with --port <free-port> (端口${busyPort} 已被占用，请先关闭旧进程或使用 --port 指定空闲端口).`,
    );
  } else {
    console.error(`[kiteon-daemon] Fatal: ${err instanceof Error ? err.message : String(err)}`);
  }
  process.exit(1);
});
