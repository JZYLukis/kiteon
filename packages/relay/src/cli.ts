#!/usr/bin/env node
import fs from "node:fs";
import process from "node:process";
import { fileURLToPath } from "node:url";
import { KiteonRelayServer, type KiteonRelayServerOptions } from "./node-server.js";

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

function isLoopbackHost(host: string): boolean {
  const normalized = host.trim().replace(/^\[|\]$/g, "").toLowerCase();
  return normalized === "127.0.0.1" || normalized === "::1" || normalized === "localhost";
}

function parseArgs(argv: string[]): Record<string, string | boolean> {
  const out: Record<string, string | boolean> = {};
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;
    if (!arg.startsWith("--")) continue;
    const key = arg.slice(2);
    if (key === "help" || key === "trust-proxy" || key === "allow-public-open") {
      out[key] = true;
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
  --access-token <token>           Owner token required for daemon /d/ uplinks
                                   (recommended via env RELAY_ACCESS_TOKEN instead of CLI args)
  --max-channels <n>               Max concurrent daemon channels (default: 64)
  --max-clients-per-channel <n>    Max concurrent client sockets per channel (default: 16)
  --max-payload-bytes <n>          Max client payload bytes (default: env RELAY_MAX_PAYLOAD_BYTES or 12582912)
  --trust-proxy                    Trust X-Forwarded-For for client IP quotas (or env RELAY_TRUST_PROXY=1)
  --allow-public-open              Allow binding non-loopback without RELAY_ACCESS_TOKEN
                                   (or env RELAY_ALLOW_PUBLIC_OPEN=1)
  --help                           Show this help
`);
}

export interface ResolvedRelayCliConfig {
  help: boolean;
  serverOptions: KiteonRelayServerOptions;
  accessTokenEnabled: boolean;
}

export function resolveRelayCliConfig(
  argv: string[],
  env: Record<string, string | undefined>,
): ResolvedRelayCliConfig {
  const args = parseArgs(argv);
  if (args.help) {
    return {
      help: true,
      serverOptions: {},
      accessTokenEnabled: false,
    };
  }

  const host = (args.host as string | undefined) ?? env.HOST ?? "0.0.0.0";
  const port = parsePort((args.port as string | undefined) ?? env.PORT, 8787);
  const basePath = (args["base-path"] as string | undefined) ?? env.RELAY_BASE_PATH ?? "";
  const accessToken = ((args["access-token"] as string | undefined) ?? env.RELAY_ACCESS_TOKEN ?? "").trim();
  const allowPublicOpen = args["allow-public-open"] === true || env.RELAY_ALLOW_PUBLIC_OPEN === "1";

  if (!isLoopbackHost(host) && accessToken.length === 0 && !allowPublicOpen) {
    throw new Error(
      `Refusing to bind non-loopback host "${host}" without RELAY_ACCESS_TOKEN. ` +
        `Set RELAY_ACCESS_TOKEN (recommended), bind a loopback host (127.0.0.1), or set RELAY_ALLOW_PUBLIC_OPEN=1 to explicitly allow an open relay.`,
    );
  }

  const maxChannels = parsePositiveInt(
    (args["max-channels"] as string | undefined) ?? env.RELAY_MAX_CHANNELS,
    64,
    "max-channels",
  );
  const maxClientsPerChannel = parsePositiveInt(
    (args["max-clients-per-channel"] as string | undefined) ?? env.RELAY_MAX_CLIENTS_PER_CHANNEL,
    16,
    "max-clients-per-channel",
  );
  const maxClientPayloadBytes = parsePositiveInt(
    (args["max-payload-bytes"] as string | undefined) ?? env.RELAY_MAX_PAYLOAD_BYTES,
    12 * 1024 * 1024,
    "max-payload-bytes",
  );
  const trustProxy = args["trust-proxy"] === true || env.RELAY_TRUST_PROXY === "1";

  return {
    help: false,
    accessTokenEnabled: accessToken.length > 0,
    serverOptions: {
      host,
      port,
      basePath,
      accessToken: accessToken || undefined,
      maxChannels,
      maxClientsPerChannel,
      maxClientPayloadBytes,
      trustProxy,
    },
  };
}

async function main(): Promise<void> {
  const config = resolveRelayCliConfig(process.argv.slice(2), process.env);
  if (config.help) {
    printHelp();
    return;
  }

  const server = new KiteonRelayServer(config.serverOptions);

  const info = await server.start();
  console.log(`Kiteon Blind Relay listening on ${info.host}:${info.port}${info.basePath}`);
  console.log(`Health endpoint: http://${info.host === "0.0.0.0" ? "127.0.0.1" : info.host}:${info.port}${info.basePath}/health`);
  console.log(`Daemon access token auth: ${config.accessTokenEnabled ? "enabled" : "disabled"}`);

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

function isDirectEntrypoint(): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return fs.realpathSync(entry) === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isDirectEntrypoint()) {
  main().catch((err) => {
    console.error(err instanceof Error ? err.message : String(err));
    process.exit(1);
  });
}
