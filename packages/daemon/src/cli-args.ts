import net from "node:net";
import os from "node:os";
import path from "node:path";
import { assertStrictWebSocketUrl } from "@kiteon/protocol";
import { DEFAULT_AGY_ENGINE } from "./core/daemon-core.js";

export const SUPPORTED_DAEMON_BACKENDS = ["acp", "paseo", "opencode", "qwen", "orca"] as const;
export type DaemonBackendKind = (typeof SUPPORTED_DAEMON_BACKENDS)[number];

export interface DaemonCliOptions {
  backend: DaemonBackendKind;
  enabledBackends: DaemonBackendKind[];
  paseoUrl: string;
  paseoPassword?: string;
  allowInsecureRemotePaseo: boolean;
  opencodeUrl: string;
  opencodeUsername?: string;
  opencodePassword?: string;
  allowInsecureRemoteOpenCode: boolean;
  qwenUrl: string;
  qwenToken?: string;
  allowInsecureRemoteQwen: boolean;
  orcaUrl?: string;
  allowInsecureRemoteOrca: boolean;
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
export const DEFAULT_OPENCODE_URL = "http://127.0.0.1:4096";
export const DEFAULT_OPENCODE_USERNAME = "opencode";
export const DEFAULT_QWEN_SERVER_URL = "http://127.0.0.1:4170";
export const DEFAULT_ORCA_WS_URL = "ws://127.0.0.1:6768";

export function assertStrictHttpUrl(rawUrl: string, label: string): URL {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    throw new Error(`Invalid ${label} URL: ${rawUrl}`);
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw new Error(`${label} must use http:// or https:// (got ${parsed.protocol})`);
  }
  if (parsed.username || parsed.password) {
    throw new Error(`${label} must not embed credentials`);
  }
  if (parsed.search || parsed.hash) {
    throw new Error(`${label} must not contain query parameters or fragments`);
  }
  return parsed;
}

function requireFlagValue(argv: string[], index: number, flag: string): string {
  const val = argv[index + 1];
  if (!val || val.startsWith("--")) {
    throw new Error(`Missing value for ${flag}`);
  }
  return val;
}

function parseBackendKind(raw: string, source: string): DaemonBackendKind {
  const normalized = raw.trim().toLowerCase();
  if ((SUPPORTED_DAEMON_BACKENDS as readonly string[]).includes(normalized)) {
    return normalized as DaemonBackendKind;
  }
  throw new Error(
    `Invalid ${source} value: "${raw}" (expected one of: ${SUPPORTED_DAEMON_BACKENDS.join(", ")})`,
  );
}

function parseBackendList(raw: string, source: string): DaemonBackendKind[] {
  const parts = raw
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  if (parts.length === 0) {
    throw new Error(`${source} must specify at least one backend`);
  }
  const seen = new Set<DaemonBackendKind>();
  const out: DaemonBackendKind[] = [];
  for (const part of parts) {
    const kind = parseBackendKind(part, source);
    if (!seen.has(kind)) {
      seen.add(kind);
      out.push(kind);
    }
  }
  return out;
}

export function isLoopbackBindHost(rawHost: string): boolean {
  const h = rawHost.trim().toLowerCase().replace(/^\[|\]$/g, "");
  if (h === "localhost" || h === "::1" || h === "0:0:0:0:0:0:0:1") {
    return true;
  }
  return net.isIPv4(h) && h.startsWith("127.");
}

export function parseDaemonCliArgs(
  argv: string[],
  env: NodeJS.ProcessEnv = process.env,
): DaemonCliOptions {
  const envBackends = env.KITEON_BACKENDS?.trim();
  const envBackend = env.KITEON_BACKEND?.trim();
  const initialEnabled = envBackends
    ? parseBackendList(envBackends, "KITEON_BACKENDS")
    : [envBackend ? parseBackendKind(envBackend, "KITEON_BACKEND") : ("acp" as DaemonBackendKind)];
  const initialBackend =
    envBackend && initialEnabled.includes(parseBackendKind(envBackend, "KITEON_BACKEND"))
      ? parseBackendKind(envBackend, "KITEON_BACKEND")
      : initialEnabled[0]!;
  const args: DaemonCliOptions = {
    backend: initialBackend,
    enabledBackends: initialEnabled,
    paseoUrl: env.KITEON_PASEO_URL?.trim() || DEFAULT_PASEO_DAEMON_URL,
    paseoPassword: env.PASEO_PASSWORD?.trim() || undefined,
    allowInsecureRemotePaseo: false,
    opencodeUrl: env.KITEON_OPENCODE_URL?.trim() || DEFAULT_OPENCODE_URL,
    opencodeUsername: env.OPENCODE_SERVER_USERNAME?.trim() || undefined,
    opencodePassword: env.OPENCODE_SERVER_PASSWORD?.trim() || undefined,
    allowInsecureRemoteOpenCode: false,
    qwenUrl: env.KITEON_QWEN_URL?.trim() || DEFAULT_QWEN_SERVER_URL,
    qwenToken: env.QWEN_SERVER_TOKEN?.trim() || undefined,
    allowInsecureRemoteQwen: false,
    orcaUrl: env.KITEON_ORCA_URL?.trim() || undefined,
    allowInsecureRemoteOrca: false,
    host: env.KITEON_LOCAL_ONLY === "1" ? "127.0.0.1" : "0.0.0.0",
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
  if (envBackends) args.explicitFlags.add("env:backends");
  if (env.KITEON_PASEO_URL?.trim()) args.explicitFlags.add("env:paseoUrl");
  if (env.KITEON_OPENCODE_URL?.trim()) args.explicitFlags.add("env:opencodeUrl");
  if (env.OPENCODE_SERVER_USERNAME?.trim()) args.explicitFlags.add("env:opencodeUsername");
  if (env.KITEON_QWEN_URL?.trim()) args.explicitFlags.add("env:qwenUrl");
  if (env.KITEON_ORCA_URL?.trim()) args.explicitFlags.add("env:orcaUrl");
  if (env.KITEON_RELAY_URL?.trim()) args.explicitFlags.add("env:relayUrl");
  if (env.KITEON_LOCAL_ONLY === "1") args.explicitFlags.add("env:localOnly");

  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i]!;
    if (flag === "--help" || flag === "-h") {
      args.help = true;
    } else if (flag === "--backend") {
      args.backend = parseBackendKind(requireFlagValue(argv, i, flag), "--backend");
      if (!args.explicitFlags.has("--backends")) {
        args.enabledBackends = [args.backend];
      } else if (!args.enabledBackends.includes(args.backend)) {
        args.enabledBackends = [args.backend, ...args.enabledBackends];
      }
      args.explicitFlags.add("--backend");
      i += 1;
    } else if (flag === "--backends") {
      args.enabledBackends = parseBackendList(requireFlagValue(argv, i, flag), "--backends");
      if (!args.explicitFlags.has("--backend")) {
        args.backend = args.enabledBackends[0]!;
      } else if (!args.enabledBackends.includes(args.backend)) {
        args.enabledBackends = [args.backend, ...args.enabledBackends];
      }
      args.explicitFlags.add("--backends");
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
    } else if (flag === "--opencode-url") {
      const rawUrl = requireFlagValue(argv, i, flag).trim();
      args.opencodeUrl = assertStrictHttpUrl(rawUrl, "--opencode-url").toString().replace(/\/+$/, "");
      args.explicitFlags.add("--opencode-url");
      i += 1;
    } else if (flag === "--opencode-username") {
      args.opencodeUsername = requireFlagValue(argv, i, flag).trim();
      args.explicitFlags.add("--opencode-username");
      i += 1;
    } else if (flag === "--opencode-password") {
      args.opencodePassword = requireFlagValue(argv, i, flag).trim();
      args.explicitFlags.add("--opencode-password");
      i += 1;
    } else if (flag === "--allow-insecure-remote-opencode") {
      args.allowInsecureRemoteOpenCode = true;
      args.explicitFlags.add("--allow-insecure-remote-opencode");
    } else if (flag === "--qwen-url") {
      const rawUrl = requireFlagValue(argv, i, flag).trim();
      args.qwenUrl = assertStrictHttpUrl(rawUrl, "--qwen-url").toString().replace(/\/+$/, "");
      args.explicitFlags.add("--qwen-url");
      i += 1;
    } else if (flag === "--qwen-token") {
      args.qwenToken = requireFlagValue(argv, i, flag).trim();
      args.explicitFlags.add("--qwen-token");
      i += 1;
    } else if (flag === "--allow-insecure-remote-qwen") {
      args.allowInsecureRemoteQwen = true;
      args.explicitFlags.add("--allow-insecure-remote-qwen");
    } else if (flag === "--orca-url") {
      const rawUrl = requireFlagValue(argv, i, flag).trim();
      args.orcaUrl = assertStrictWebSocketUrl(rawUrl, "--orca-url").toString();
      args.explicitFlags.add("--orca-url");
      i += 1;
    } else if (flag === "--allow-insecure-remote-orca") {
      args.allowInsecureRemoteOrca = true;
      args.explicitFlags.add("--allow-insecure-remote-orca");
    } else if (flag === "--host") {
      args.host = requireFlagValue(argv, i, flag);
      args.explicitFlags.add("--host");
      i += 1;
    } else if (flag === "--local-only") {
      args.explicitFlags.add("--local-only");
      if (!args.explicitFlags.has("--host")) {
        args.host = "127.0.0.1";
      }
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
    } else if (flag === "--foreground") {
      // Handled by Windows batch launchers to keep attached terminal output; no-op inside Node CLI.
    } else if (flag === "--light-terminal") {
      args.invertQr = false;
    } else {
      throw new Error(`Unknown option: ${flag}`);
    }
  }

  if (
    (args.explicitFlags.has("--local-only") || args.explicitFlags.has("env:localOnly")) &&
    !isLoopbackBindHost(args.host)
  ) {
    throw new Error(
      `Cannot combine --local-only / KITEON_LOCAL_ONLY=1 with non-loopback --host (${args.host})`,
    );
  }

  if (args.relayUrl) {
    const parsedRelay = assertStrictWebSocketUrl(args.relayUrl, "KITEON_RELAY_URL");
    if (parsedRelay.search) {
      throw new Error("Relay base URL must not contain query parameters");
    }
    args.relayUrl = parsedRelay.toString();
  }
  if (args.enabledBackends.includes("paseo")) {
    args.paseoUrl = assertStrictWebSocketUrl(args.paseoUrl, "KITEON_PASEO_URL").toString();
  }
  if (args.enabledBackends.includes("opencode")) {
    args.opencodeUrl = assertStrictHttpUrl(args.opencodeUrl, "KITEON_OPENCODE_URL")
      .toString()
      .replace(/\/+$/, "");
  }
  if (args.enabledBackends.includes("qwen")) {
    args.qwenUrl = assertStrictHttpUrl(args.qwenUrl, "KITEON_QWEN_URL")
      .toString()
      .replace(/\/+$/, "");
  }
  if (args.orcaUrl) {
    args.orcaUrl = assertStrictWebSocketUrl(args.orcaUrl, "KITEON_ORCA_URL").toString();
  }

  return args;
}
