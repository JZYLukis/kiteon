import os from "node:os";
import path from "node:path";
import { assertStrictWebSocketUrl } from "@kiteon/protocol";
import { DEFAULT_AGY_ENGINE } from "./core/daemon-core.js";

export type DaemonBackendKind = "acp" | "paseo";

export interface DaemonCliOptions {
  backend: DaemonBackendKind;
  paseoUrl: string;
  paseoPassword?: string;
  allowInsecureRemotePaseo: boolean;
  host: string;
  port: number;
  dataDir: string;
  daemonName: string;
  engineCmd: string;
  zcodeAcpBin?: string;
  zcodeCli?: string;
  zcodeBuiltinConfig?: string;
  defaultEngine?: string;
  explicitUrl?: string;
  relayUrl?: string;
  relayToken?: string;
  ttlSeconds: number;
  showQr: boolean;
  invertQr: boolean;
  consolePort: number;
  consolePortExplicit: boolean;
  enableConsole: boolean;
  enableTray: boolean;
  openBrowser: boolean;
  help: boolean;
  explicitFlags: Set<string>;
}

export const DEFAULT_PASEO_DAEMON_URL = "ws://127.0.0.1:6767/ws";

function requireFlagValue(argv: string[], index: number, flag: string): string {
  const val = argv[index + 1];
  if (!val || val.startsWith("--")) {
    throw new Error(`Missing value for ${flag}`);
  }
  return val;
}

function parseBackendKind(raw: string, source: string): DaemonBackendKind {
  const normalized = raw.trim().toLowerCase();
  if (normalized === "acp" || normalized === "paseo") {
    return normalized;
  }
  throw new Error(`Invalid ${source} value: "${raw}" (expected "acp" or "paseo")`);
}

export function parseDaemonCliArgs(
  argv: string[],
  env: NodeJS.ProcessEnv = process.env,
): DaemonCliOptions {
  const envBackend = env.KITEON_BACKEND?.trim();
  const args: DaemonCliOptions = {
    backend: envBackend ? parseBackendKind(envBackend, "KITEON_BACKEND") : "acp",
    paseoUrl: env.KITEON_PASEO_URL?.trim() || DEFAULT_PASEO_DAEMON_URL,
    paseoPassword: env.PASEO_PASSWORD?.trim() || undefined,
    allowInsecureRemotePaseo: false,
    host: "0.0.0.0",
    port: 8765,
    dataDir: path.join(os.homedir(), ".kiteon", "daemon"),
    daemonName: "Kiteon Host",
    engineCmd: DEFAULT_AGY_ENGINE.command,
    zcodeAcpBin: undefined,
    zcodeCli: undefined,
    zcodeBuiltinConfig: undefined,
    defaultEngine: undefined,
    explicitUrl: undefined,
    relayUrl: env.KITEON_RELAY_URL?.trim() || undefined,
    relayToken: env.KITEON_RELAY_TOKEN?.trim() || undefined,
    ttlSeconds: 300,
    showQr: true,
    invertQr: true,
    consolePort: 8766,
    consolePortExplicit: false,
    enableConsole: env.KITEON_NO_CONSOLE !== "1",
    enableTray: env.KITEON_NO_TRAY !== "1",
    openBrowser: env.KITEON_NO_OPEN !== "1",
    help: false,
    explicitFlags: new Set<string>(),
  };

  if (envBackend) args.explicitFlags.add("env:backend");
  if (env.KITEON_PASEO_URL?.trim()) args.explicitFlags.add("env:paseoUrl");
  if (env.KITEON_RELAY_URL?.trim()) args.explicitFlags.add("env:relayUrl");

  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i]!;
    if (flag === "--help" || flag === "-h") {
      args.help = true;
    } else if (flag === "--backend") {
      args.backend = parseBackendKind(requireFlagValue(argv, i, flag), "--backend");
      args.explicitFlags.add("--backend");
      i += 1;
    } else if (flag === "--paseo-url") {
      const rawUrl = requireFlagValue(argv, i, flag).trim();
      args.paseoUrl = assertStrictWebSocketUrl(rawUrl, "--paseo-url").toString();
      args.explicitFlags.add("--paseo-url");
      i += 1;
    } else if (flag === "--paseo-password") {
      args.paseoPassword = requireFlagValue(argv, i, flag).trim();
      args.explicitFlags.add("--paseo-password");
      i += 1;
    } else if (flag === "--allow-insecure-remote-paseo") {
      args.allowInsecureRemotePaseo = true;
      args.explicitFlags.add("--allow-insecure-remote-paseo");
    } else if (flag === "--host") {
      args.host = requireFlagValue(argv, i, flag);
      args.explicitFlags.add("--host");
      i += 1;
    } else if (flag === "--port") {
      const next = requireFlagValue(argv, i, flag);
      const parsedPort = Number(next);
      if (!Number.isInteger(parsedPort) || parsedPort < 0 || parsedPort > 65535) {
        throw new Error(`Invalid --port value: ${next} (expected integer 0..65535)`);
      }
      args.port = parsedPort;
      args.explicitFlags.add("--port");
      i += 1;
    } else if (flag === "--console-port") {
      const next = requireFlagValue(argv, i, flag);
      const parsedPort = Number(next);
      if (!Number.isInteger(parsedPort) || parsedPort < 0 || parsedPort > 65535) {
        throw new Error(`Invalid --console-port value: ${next} (expected integer 0..65535)`);
      }
      args.consolePort = parsedPort;
      args.consolePortExplicit = true;
      args.explicitFlags.add("--console-port");
      i += 1;
    } else if (flag === "--no-console") {
      args.enableConsole = false;
      args.openBrowser = false;
    } else if (flag === "--no-tray") {
      args.enableTray = false;
    } else if (flag === "--no-open") {
      args.openBrowser = false;
    } else if (flag === "--data-dir") {
      args.dataDir = path.resolve(requireFlagValue(argv, i, flag));
      args.explicitFlags.add("--data-dir");
      i += 1;
    } else if (flag === "--name") {
      args.daemonName = requireFlagValue(argv, i, flag);
      args.explicitFlags.add("--name");
      i += 1;
    } else if (flag === "--agy-bin") {
      args.engineCmd = requireFlagValue(argv, i, flag);
      args.explicitFlags.add("--agy-bin");
      i += 1;
    } else if (flag === "--zcode-acp-bin") {
      args.zcodeAcpBin = path.resolve(requireFlagValue(argv, i, flag));
      args.explicitFlags.add("--zcode-acp-bin");
      i += 1;
    } else if (flag === "--zcode-cli") {
      args.zcodeCli = path.resolve(requireFlagValue(argv, i, flag));
      args.explicitFlags.add("--zcode-cli");
      i += 1;
    } else if (flag === "--zcode-builtin-config") {
      args.zcodeBuiltinConfig = path.resolve(requireFlagValue(argv, i, flag));
      args.explicitFlags.add("--zcode-builtin-config");
      i += 1;
    } else if (flag === "--default-engine") {
      args.defaultEngine = requireFlagValue(argv, i, flag);
      args.explicitFlags.add("--default-engine");
      i += 1;
    } else if (flag === "--url") {
      const rawUrl = requireFlagValue(argv, i, flag);
      const parsedUrl = assertStrictWebSocketUrl(rawUrl, "--url");
      args.explicitUrl = parsedUrl.toString();
      args.explicitFlags.add("--url");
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
      args.explicitFlags.add("--relay");
      i += 1;
    } else if (flag === "--relay-token") {
      args.relayToken = requireFlagValue(argv, i, flag).trim();
      args.explicitFlags.add("--relay-token");
      i += 1;
    } else if (flag === "--ttl-seconds") {
      const next = requireFlagValue(argv, i, flag);
      const parsedTtl = Number(next);
      if (!Number.isInteger(parsedTtl) || parsedTtl < 30 || parsedTtl > 3600) {
        throw new Error(`Invalid --ttl-seconds value: ${next} (expected integer 30..3600)`);
      }
      args.ttlSeconds = parsedTtl;
      args.explicitFlags.add("--ttl-seconds");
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
  if (args.backend === "paseo") {
    args.paseoUrl = assertStrictWebSocketUrl(args.paseoUrl, "KITEON_PASEO_URL").toString();
  }

  return args;
}
