#!/usr/bin/env node
import os from "node:os";
import path from "node:path";
import { DaemonCore, DEFAULT_AGY_ENGINE } from "./core/daemon-core.js";
import { KiteonWsServer } from "./server/ws-server.js";

function parseArgs(argv: string[]) {
  const args = {
    host: "0.0.0.0",
    port: 8765,
    dataDir: path.join(os.homedir(), ".kiteon", "daemon"),
    daemonName: "Kiteon Host",
    engineCmd: DEFAULT_AGY_ENGINE.command,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const next = argv[i + 1];
    if (flag === "--host" && next) {
      args.host = next;
      i += 1;
    } else if (flag === "--port" && next) {
      const parsedPort = Number(next);
      if (!Number.isInteger(parsedPort) || parsedPort < 0 || parsedPort > 65535) {
        throw new Error(`Invalid --port value: ${next} (expected integer 0..65535)`);
      }
      args.port = parsedPort;
      i += 1;
    } else if (flag === "--data-dir" && next) {
      args.dataDir = path.resolve(next);
      i += 1;
    } else if (flag === "--name" && next) {
      args.daemonName = next;
      i += 1;
    } else if (flag === "--agy-bin" && next) {
      args.engineCmd = next;
      i += 1;
    }
  }
  return args;
}

async function main(): Promise<void> {
  const opts = parseArgs(process.argv.slice(2));
  const core = new DaemonCore({
    dataDir: opts.dataDir,
    daemonName: opts.daemonName,
    engines: [
      {
        id: "agy",
        command: opts.engineCmd,
        args: ["acp", "--stdio", "--disable-telemetry"],
      },
    ],
  });

  const server = new KiteonWsServer(core, { host: opts.host, port: opts.port });
  const addr = await server.start();
  const urls = server.getLanWsUrls();
  const pairing = core.issuePairingToken(5 * 60_000);

  console.log(`[kiteon-daemon] Listening on ${addr.host}:${addr.port}${addr.wsPath}`);
  console.log(`[kiteon-daemon] Daemon ID: ${core.identityStore.daemonId}`);
  console.log(`[kiteon-daemon] Pairing URI (valid 5 min, single-use):`);
  for (const url of urls) {
    console.log(`  ${pairing.buildUri(url)}`);
  }

  const shutdown = async () => {
    console.log("\n[kiteon-daemon] Shutting down...");
    await server.close();
    await core.shutdown();
    process.exit(0);
  };

  process.on("SIGINT", () => void shutdown());
  process.on("SIGTERM", () => void shutdown());
}

void main();
