#!/usr/bin/env node
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";
import { assertStrictWebSocketUrl } from "@kiteon/protocol";
import { AcpEngineConfig } from "./acp/acp-client.js";
import { DaemonCore, DEFAULT_AGY_ENGINE } from "./core/daemon-core.js";
import { renderPairingQr } from "./server/lan-network.js";
import { RelayUplinkClient } from "./server/relay-uplink.js";
import { KiteonWsServer } from "./server/ws-server.js";

function requireFlagValue(argv: string[], index: number, flag: string): string {
  const val = argv[index + 1];
  if (!val || val.startsWith("--")) {
    throw new Error(`Missing value for ${flag}`);
  }
  return val;
}

function parseArgs(argv: string[]) {
  const args = {
    host: "0.0.0.0",
    port: 8765,
    dataDir: path.join(os.homedir(), ".kiteon", "daemon"),
    daemonName: "Kiteon Host",
    engineCmd: DEFAULT_AGY_ENGINE.command,
    zcodeAcpBin: undefined as string | undefined,
    zcodeCli: undefined as string | undefined,
    zcodeBuiltinConfig: undefined as string | undefined,
    defaultEngine: undefined as string | undefined,
    explicitUrl: undefined as string | undefined,
    relayUrl: process.env.KITEON_RELAY_URL?.trim() || (undefined as string | undefined),
    relayToken: process.env.KITEON_RELAY_TOKEN?.trim() || (undefined as string | undefined),
    ttlSeconds: 300,
    showQr: true,
    invertQr: true,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i]!;
    if (flag === "--host") {
      args.host = requireFlagValue(argv, i, flag);
      i += 1;
    } else if (flag === "--port") {
      const next = requireFlagValue(argv, i, flag);
      const parsedPort = Number(next);
      if (!Number.isInteger(parsedPort) || parsedPort < 0 || parsedPort > 65535) {
        throw new Error(`Invalid --port value: ${next} (expected integer 0..65535)`);
      }
      args.port = parsedPort;
      i += 1;
    } else if (flag === "--data-dir") {
      args.dataDir = path.resolve(requireFlagValue(argv, i, flag));
      i += 1;
    } else if (flag === "--name") {
      args.daemonName = requireFlagValue(argv, i, flag);
      i += 1;
    } else if (flag === "--agy-bin") {
      args.engineCmd = requireFlagValue(argv, i, flag);
      i += 1;
    } else if (flag === "--zcode-acp-bin") {
      args.zcodeAcpBin = path.resolve(requireFlagValue(argv, i, flag));
      i += 1;
    } else if (flag === "--zcode-cli") {
      args.zcodeCli = path.resolve(requireFlagValue(argv, i, flag));
      i += 1;
    } else if (flag === "--zcode-builtin-config") {
      args.zcodeBuiltinConfig = path.resolve(requireFlagValue(argv, i, flag));
      i += 1;
    } else if (flag === "--default-engine") {
      args.defaultEngine = requireFlagValue(argv, i, flag);
      i += 1;
    } else if (flag === "--url") {
      const rawUrl = requireFlagValue(argv, i, flag);
      const parsedUrl = assertStrictWebSocketUrl(rawUrl, "--url");
      args.explicitUrl = parsedUrl.toString();
      i += 1;
    } else if (flag === "--relay") {
      const rawRelay = requireFlagValue(argv, i, flag).trim();
      if (!rawRelay) {
        throw new Error("--relay value must not be empty");
      }
      const parsedRelay = assertStrictWebSocketUrl(rawRelay, "--relay");
      if (parsedRelay.search) {
        throw new Error("--relay base URL must not contain query parameters");
      }
      args.relayUrl = parsedRelay.toString();
      i += 1;
    } else if (flag === "--relay-token") {
      args.relayToken = requireFlagValue(argv, i, flag).trim();
      i += 1;
    } else if (flag === "--ttl-seconds") {
      const next = requireFlagValue(argv, i, flag);
      const parsedTtl = Number(next);
      if (!Number.isInteger(parsedTtl) || parsedTtl < 30 || parsedTtl > 3600) {
        throw new Error(`Invalid --ttl-seconds value: ${next} (expected integer 30..3600)`);
      }
      args.ttlSeconds = parsedTtl;
      i += 1;
    } else if (flag === "--no-qr") {
      args.showQr = false;
    } else if (flag === "--light-terminal") {
      args.invertQr = false;
    } else {
      throw new Error(`Unknown option: ${flag}`);
    }
  }
  if (args.relayUrl) {
    const parsedRelay = assertStrictWebSocketUrl(args.relayUrl, "KITEON_RELAY_URL");
    if (parsedRelay.search) {
      throw new Error("Relay base URL must not contain query parameters");
    }
    args.relayUrl = parsedRelay.toString();
  }
  return args;
}

async function main(): Promise<void> {
  const opts = parseArgs(process.argv.slice(2));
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

  const core = new DaemonCore({
    dataDir: opts.dataDir,
    daemonName: opts.daemonName,
    engines,
    ...(opts.defaultEngine ? { defaultEngineId: opts.defaultEngine } : {}),
  });

  const server = new KiteonWsServer(core, { host: opts.host, port: opts.port });
  const addr = await server.start();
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
  console.log(`[kiteon-daemon] Daemon ID: ${core.identityStore.daemonId}`);
  if (relayUplink) {
    console.log(`[kiteon-daemon] Blind Relay uplink enabled (channelId=${relayUplink.channelId})`);
  }
  printPairing();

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
