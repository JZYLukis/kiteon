#!/usr/bin/env node
import process from "node:process";
import { KiteonRelayServer } from "./node-server.js";

function parsePositiveInt(raw: string | undefined, fallback: number, name: string): number {
  if (raw === undefined || raw.trim() === "") return fallback;
  const n = Number(raw);
  if (!Number.isInteger(n) || n <= 0) {
    throw new Error(`Invalid ${name}: ${raw}`);
  }
  return n;
}

function parsePort(raw: string | undefined, fallback: number): number {
  if (raw === undefined || raw.trim() === "") return fallback;
  const n = Number(raw);
  if (!Number.isInteger(n) || n < 0 || n > 65535) {
    throw new Error(`Invalid port: ${raw}`);
  }
  return n;
}

function parseArgs(argv: string[]): Record<string, string | boolean> {
  const out: Record<string, string | boolean> = {};
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;
    if (!arg.startsWith("--")) continue;
    const key = arg.slice(2);
    if (key === "help") {
      out.help = true;
      continue;
    }
    const next = argv[i + 1];
    if (!next || next.startsWith("--")) {
      throw new Error(`Missing value for --${key}`);
    }
    out[key] = next;
    i += 1;
  }
  return out;
}

function printHelp(): void {
  console.log(`Kiteon Zero-Knowledge Blind Relay

Usage:
  kiteon-relay [options]

Options:
  --host <addr>                    Bind address (default: env HOST or 0.0.0.0)
  --port <port>                    Listen port (default: env PORT or 8787)
  --base-path <path>               Optional URL prefix (default: env RELAY_BASE_PATH or "")
  --access-token <token>           Optional owner token required for daemon /d/ uplinks
                                   (recommended via env RELAY_ACCESS_TOKEN instead of CLI args)
  --max-channels <n>               Max concurrent daemon channels (default: 64)
  --max-clients-per-channel <n>    Max concurrent client sockets per channel (default: 16)
  --help                           Show this help
`);
}

async function main(): Promise<void> {
  const args = parseArgs(process.argv.slice(2));
  if (args.help) {
    printHelp();
    return;
  }

  const host = (args.host as string | undefined) ?? process.env.HOST ?? "0.0.0.0";
  const port = parsePort((args.port as string | undefined) ?? process.env.PORT, 8787);
  const basePath = (args["base-path"] as string | undefined) ?? process.env.RELAY_BASE_PATH ?? "";
  const accessToken = (args["access-token"] as string | undefined) ?? process.env.RELAY_ACCESS_TOKEN ?? "";
  const maxChannels = parsePositiveInt(
    (args["max-channels"] as string | undefined) ?? process.env.RELAY_MAX_CHANNELS,
    64,
    "max-channels",
  );
  const maxClientsPerChannel = parsePositiveInt(
    (args["max-clients-per-channel"] as string | undefined) ?? process.env.RELAY_MAX_CLIENTS_PER_CHANNEL,
    16,
    "max-clients-per-channel",
  );

  const server = new KiteonRelayServer({
    host,
    port,
    basePath,
    accessToken: accessToken || undefined,
    maxChannels,
    maxClientsPerChannel,
  });

  const info = await server.start();
  console.log(`Kiteon Blind Relay listening on ${info.host}:${info.port}${info.basePath}`);
  console.log(`Health endpoint: http://${info.host === "0.0.0.0" ? "127.0.0.1" : info.host}:${info.port}${info.basePath}/health`);
  console.log(`Daemon access token auth: ${accessToken.trim().length > 0 ? "enabled" : "disabled"}`);

  let stopping = false;
  const shutdown = async (signal: string): Promise<void> => {
    if (stopping) return;
    stopping = true;
    console.log(`\nReceived ${signal}; shutting down relay...`);
    await server.stop();
    process.exit(0);
  };

  process.on("SIGINT", () => void shutdown("SIGINT"));
  process.on("SIGTERM", () => void shutdown("SIGTERM"));
}

main().catch((err) => {
  console.error(err instanceof Error ? err.message : String(err));
  process.exit(1);
});
