#!/usr/bin/env node
import fs from "node:fs";
import path from "node:path";
import readline from "node:readline";
import { pathToFileURL } from "node:url";
import { AcpEngineConfig } from "./acp/acp-client.js";
import { DaemonCliOptions, parseDaemonCliArgs } from "./cli-args.js";
import { KiteonSessionBackend } from "./core/backend.js";
import { DaemonCore } from "./core/daemon-core.js";
import { renderPairingQr } from "./server/lan-network.js";
import { RelayUplinkClient } from "./server/relay-uplink.js";
import { KiteonWsServer } from "./server/ws-server.js";

interface PaseoBridgeModuleLike {
  createPaseoBridgeBackend(options: {
    dataDir: string;
    daemonName?: string;
    paseoUrl?: string;
    paseoPassword?: string;
    allowInsecureRemote?: boolean;
    defaultEngineId?: string;
  }): Promise<KiteonSessionBackend>;
}

async function loadPaseoBridgeModule(): Promise<PaseoBridgeModuleLike> {
  const pkgName = "@kiteon/bridge-paseo";
  try {
    return (await import(pkgName)) as unknown as PaseoBridgeModuleLike;
  } catch (err) {
    const code = (err as { code?: unknown } | null)?.code;
    if (code !== "ERR_MODULE_NOT_FOUND" && code !== "MODULE_NOT_FOUND") {
      throw err;
    }
  }

  const siblingEntry = path.resolve(import.meta.dirname, "../../../bridges/paseo/dist/src/index.js");
  if (fs.existsSync(siblingEntry)) {
    return (await import(pathToFileURL(siblingEntry).href)) as unknown as PaseoBridgeModuleLike;
  }

  throw new Error(
    `Paseo bridge package "${pkgName}" is not installed or built. Build the workspace ("npm run build") or install "${pkgName}" before using --backend paseo.`,
  );
}

async function createBackend(opts: DaemonCliOptions): Promise<KiteonSessionBackend> {
  if (opts.backend === "paseo") {
    const bridgeMod = await loadPaseoBridgeModule();
    return bridgeMod.createPaseoBridgeBackend({
      dataDir: opts.dataDir,
      daemonName: opts.daemonName,
      paseoUrl: opts.paseoUrl,
      paseoPassword: opts.paseoPassword,
      allowInsecureRemote: opts.allowInsecureRemotePaseo,
      ...(opts.defaultEngine ? { defaultEngineId: opts.defaultEngine } : {}),
    });
  }

  const engines: AcpEngineConfig[] = [
    {
      id: "agy",
      name: "Antigravity (agy)",
      command: opts.engineCmd,
      args: ["acp", "--stdio", "--disable-telemetry"],
    },
  ];

  const defaultSiblingZcodeAcp = path.resolve(
    import.meta.dirname,
    "../../../adapters/zcode-acp/dist/src/cli.js",
  );
  if (opts.zcodeAcpBin && !fs.existsSync(opts.zcodeAcpBin)) {
    throw new Error(`--zcode-acp-bin path not found: ${opts.zcodeAcpBin}`);
  }
  const zcodeAcpPath =
    opts.zcodeAcpBin ?? (fs.existsSync(defaultSiblingZcodeAcp) ? defaultSiblingZcodeAcp : undefined);
  if (zcodeAcpPath) {
    const isJsScript = /\.(?:c|m)?js$/i.test(zcodeAcpPath);
    const zArgs = isJsScript ? [zcodeAcpPath] : [];
    if (opts.zcodeCli) zArgs.push("--zcode-cli", opts.zcodeCli);
    if (opts.zcodeBuiltinConfig) zArgs.push("--builtin-provider-config", opts.zcodeBuiltinConfig);
    engines.push({
      id: "zcode",
      name: "ZCode (zcode-acp)",
      command: isJsScript ? process.execPath : zcodeAcpPath,
      args: zArgs,
    });
  }

  return new DaemonCore({
    dataDir: opts.dataDir,
    daemonName: opts.daemonName,
    engines,
    ...(opts.defaultEngine ? { defaultEngineId: opts.defaultEngine } : {}),
  });
}

async function main(): Promise<void> {
  const opts = parseDaemonCliArgs(process.argv.slice(2));
  const core = await createBackend(opts);

  const server = new KiteonWsServer(core, { host: opts.host, port: opts.port });
  let addr: Awaited<ReturnType<KiteonWsServer["start"]>>;
  try {
    addr = await server.start();
  } catch (err) {
    await core.shutdown().catch(() => undefined);
    throw err;
  }

  const endpoints = opts.explicitUrl
    ? [{ url: opts.explicitUrl, interfaceName: "custom", isVirtual: false }]
    : server.getLanWsEndpoints();

  let relayUplink: RelayUplinkClient | null = null;
  if (opts.relayUrl) {
    relayUplink = new RelayUplinkClient({
      core,
      router: server.sessionRouter,
      relayBaseUrl: opts.relayUrl,
      accessToken: opts.relayToken,
      onStatusChange: (status, detail) => {
        if (status === "connected") {
          console.log(`[kiteon-daemon] Blind Relay connected: ${relayUplink?.clientUrl}`);
        } else if (status === "auth_failed") {
          console.error(
            `[kiteon-daemon] Blind Relay auth failed (${detail ?? "check --relay-token / KITEON_RELAY_TOKEN"})`,
          );
        } else if (status === "reconnecting") {
          console.warn(`[kiteon-daemon] Blind Relay reconnecting (${detail ?? ""})`);
        }
      },
    });
    relayUplink.start();
  }

  const printPairing = () => {
    const pairing = core.issuePairingToken(opts.ttlSeconds * 1000);
    const primary = endpoints[0]!;
    const relayClientUrl = relayUplink?.clientUrl;
    const primaryUri = pairing.buildUri(primary.url, relayClientUrl);
    console.log("");
    console.log(
      `[kiteon-daemon] Pairing code ready (single-use, valid ${opts.ttlSeconds}s, iface=${primary.interfaceName}${relayClientUrl ? ", +relay" : ""}):`,
    );
    if (opts.showQr) {
      console.log(renderPairingQr(primaryUri, { invert: opts.invertQr }));
    }
    console.log(`  Primary URI: ${primaryUri}`);
    if (relayClientUrl) {
      console.log(`  Relay URL:   ${relayClientUrl}`);
    }
    if (endpoints.length > 1) {
      console.log("  Other detected interfaces:");
      for (const ep of endpoints.slice(1)) {
        const tag = ep.isVirtual ? "virtual" : "lan";
        console.log(`    [${tag} | ${ep.interfaceName}] ${pairing.buildUri(ep.url, relayClientUrl)}`);
      }
    }
    if (
      !opts.explicitUrl &&
      process.platform === "win32" &&
      opts.host !== "127.0.0.1" &&
      opts.host !== "localhost" &&
      opts.host !== "::1"
    ) {
      console.log(
        `[kiteon-daemon] LAN tip: ensure your phone and host are on the same Wi-Fi network and Windows Firewall allows inbound TCP ${addr.port}.`,
      );
    }
    if (process.stdin.isTTY) {
      console.log("[kiteon-daemon] Type 'r' + Enter to issue a fresh pairing code, or 'q' + Enter to stop.");
    }
  };

  console.log(`[kiteon-daemon] Listening on ${addr.host}:${addr.port}${addr.wsPath}`);
  console.log(
    opts.backend === "paseo"
      ? `[kiteon-daemon] Backend: paseo (${opts.paseoUrl})`
      : `[kiteon-daemon] Backend: acp`,
  );
  console.log(`[kiteon-daemon] Daemon ID: ${core.identityStore.daemonId}`);
  if (relayUplink) {
    console.log(`[kiteon-daemon] Blind Relay uplink enabled (channelId=${relayUplink.channelId})`);
  }
  printPairing();

  if (opts.backend === "acp") {
    // Warm up model catalog once for any newly configured ACP engine without cached models
    // (non-blocking: cached engines are skipped immediately and refreshed after real conversations).
    void core
      .probeEngineModels({ force: false })
      .then(({ engines: catalog }) => {
        const summary = catalog
          .map((e) => `${e.id}:${e.models?.length ?? 0}`)
          .join(", ");
        console.log(`[kiteon-daemon] Engine model catalog ready (${summary})`);
      })
      .catch(() => {
        // Non-fatal: individual engines may be unavailable at boot and will refresh on use.
      });
  } else {
    const { engines: catalog } = await core.listEngines();
    const summary = catalog.map((e) => `${e.id}:${e.models?.length ?? 0}`).join(", ");
    console.log(`[kiteon-daemon] Paseo provider catalog ready (${summary || "none"})`);
  }

  let rl: readline.Interface | null = null;
  let shuttingDown = false;
  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    console.log("\n[kiteon-daemon] Shutting down...");
    let exitCode = 0;
    try {
      rl?.close();
      if (relayUplink) {
        await relayUplink.stop();
      }
      await server.close();
      await core.shutdown();
    } catch (err) {
      exitCode = 1;
      console.error(`[kiteon-daemon] Shutdown error: ${err instanceof Error ? err.message : String(err)}`);
    } finally {
      process.exit(exitCode);
    }
  };

  if (process.stdin.isTTY) {
    rl = readline.createInterface({ input: process.stdin, output: process.stdout });
    rl.on("line", (line) => {
      const cmd = line.trim().toLowerCase();
      if (cmd === "r" || cmd === "refresh") {
        printPairing();
      } else if (cmd === "q" || cmd === "quit" || cmd === "exit") {
        void shutdown();
      }
    });
  }

  process.on("SIGINT", () => void shutdown());
  process.on("SIGTERM", () => void shutdown());
}

main().catch((err: unknown) => {
  console.error(`[kiteon-daemon] Fatal: ${err instanceof Error ? err.message : String(err)}`);
  process.exit(1);
});
