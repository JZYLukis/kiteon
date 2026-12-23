import fs from "node:fs";
import net from "node:net";
import path from "node:path";
import { ACP_ENGINE_PRESETS, DaemonHostConfig } from "./host-config.js";

export type EngineVerificationLevel = "gate0_verified" | "contract_verified" | "unverified_custom";

export interface DiscoveredAcpEngine {
  id: string;
  name: string;
  command: string;
  args: string[];
  installed: boolean;
  resolvedPath?: string;
  source: "builtin" | "preset" | "custom";
  presetId?: string;
  verification: EngineVerificationLevel;
  configured: boolean;
}

export interface DiscoveredPaseoHost {
  url: string;
  reachable: boolean;
  bridgeAvailable: boolean;
  latencyMs?: number;
  detail?: string;
}

export interface DiscoveredOpenCodeHost {
  url: string;
  reachable: boolean;
  bridgeAvailable: boolean;
  cliInstalled: boolean;
  cliPath?: string;
  latencyMs?: number;
  detail?: string;
}

export interface DiscoveredQwenHost {
  url: string;
  reachable: boolean;
  bridgeAvailable: boolean;
  cliInstalled: boolean;
  cliPath?: string;
  latencyMs?: number;
  detail?: string;
}

export interface DiscoveredOrcaHost {
  bridgeAvailable: boolean;
  paired: boolean;
}

export interface LocalDiscoveryReport {
  scannedAt: number;
  paseo: DiscoveredPaseoHost;
  opencode: DiscoveredOpenCodeHost;
  qwen: DiscoveredQwenHost;
  orca: DiscoveredOrcaHost;
  engines: DiscoveredAcpEngine[];
}

function isExecutableFile(candidate: string, isWin: boolean): boolean {
  try {
    const stat = fs.statSync(candidate);
    if (!stat.isFile()) return false;
    if (!isWin) {
      fs.accessSync(candidate, fs.constants.X_OK);
    }
    return true;
  } catch {
    return false;
  }
}

/**
 * Safely resolves an executable on PATH without spawning shells or running untrusted binaries.
 */
export function resolveCommandOnPath(
  command: string,
  env: NodeJS.ProcessEnv = process.env,
  platform: NodeJS.Platform = process.platform,
): string | undefined {
  const trimmed = command.trim();
  if (!trimmed) return undefined;

  const hasPathSep = trimmed.includes("/") || trimmed.includes("\\");
  const isWin = platform === "win32";
  const pathExts = isWin
    ? (env.PATHEXT || ".EXE;.CMD;.BAT;.COM")
        .split(";")
        .map((e) => e.trim())
        .filter(Boolean)
    : [""];
  const lowerPathExts = isWin ? pathExts.map((e) => e.toLowerCase()) : [];

  const tryBase = (base: string): string | undefined => {
    if (!isWin) {
      return isExecutableFile(base, false) ? path.resolve(base) : undefined;
    }
    const baseLower = base.toLowerCase();
    const alreadyHasPathExt = lowerPathExts.some((ext) => ext.length > 0 && baseLower.endsWith(ext));
    if (alreadyHasPathExt) {
      return isExecutableFile(base, true) ? path.resolve(base) : undefined;
    }
    // On Windows, probe PATHEXT (.EXE/.CMD/.BAT/.COM) BEFORE checking extensionless files
    // so npm/pnpm/yarn POSIX `#!/bin/sh` shims never shadow their sibling `.cmd` launcher,
    // and dotted basenames (e.g. `node.v20`) still resolve to `node.v20.cmd`.
    for (const ext of pathExts) {
      const lowerExt = ext.toLowerCase();
      const lowerHit = `${base}${lowerExt}`;
      if (isExecutableFile(lowerHit, true)) return path.resolve(lowerHit);
      if (lowerExt !== ext) {
        const origHit = `${base}${ext}`;
        if (isExecutableFile(origHit, true)) return path.resolve(origHit);
      }
    }
    if (path.extname(base) && isExecutableFile(base, true)) {
      return path.resolve(base);
    }
    return undefined;
  };

  if (hasPathSep) {
    return tryBase(trimmed);
  }

  const rawPath = env.PATH || env.Path || "";
  const dirs = rawPath.split(isWin ? ";" : ":").filter(Boolean);
  for (const dir of dirs) {
    const hit = tryBase(path.join(dir, trimmed));
    if (hit) return hit;
  }
  return undefined;
}

export function resolveBundledZcodeAcpPath(explicitPath?: string): string | undefined {
  if (explicitPath) {
    const abs = path.resolve(explicitPath);
    return fs.existsSync(abs) ? abs : undefined;
  }
  const candidates = [
    // Monorepo workspace sibling
    path.resolve(import.meta.dirname, "../../../../adapters/zcode-acp/dist/src/cli.js"),
    // Portable bundle node_modules layout (packages/daemon/dist/src/runtime -> @kiteon/adapter-zcode)
    path.resolve(import.meta.dirname, "../../../../adapter-zcode/dist/src/cli.js"),
    path.resolve(import.meta.dirname, "../../../../../node_modules/@kiteon/adapter-zcode/dist/src/cli.js"),
  ];
  for (const cand of candidates) {
    if (fs.existsSync(cand)) return cand;
  }
  return undefined;
}

export function isPaseoBridgePackageAvailable(): boolean {
  const candidates = [
    path.resolve(import.meta.dirname, "../../../../bridges/paseo/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../bridge-paseo/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../../node_modules/@kiteon/bridge-paseo/dist/src/index.js"),
  ];
  return candidates.some((cand) => fs.existsSync(cand));
}

export function isOpenCodeBridgePackageAvailable(): boolean {
  const candidates = [
    path.resolve(import.meta.dirname, "../../../../bridges/opencode/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../bridge-opencode/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../../node_modules/@kiteon/bridge-opencode/dist/src/index.js"),
  ];
  return candidates.some((cand) => fs.existsSync(cand));
}

export function isQwenBridgePackageAvailable(): boolean {
  const candidates = [
    path.resolve(import.meta.dirname, "../../../../bridges/qwen/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../bridge-qwen/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../../node_modules/@kiteon/bridge-qwen/dist/src/index.js"),
  ];
  return candidates.some((cand) => fs.existsSync(cand));
}

export function isOrcaBridgePackageAvailable(): boolean {
  const candidates = [
    path.resolve(import.meta.dirname, "../../../../bridges/orca/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../bridge-orca/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../../node_modules/@kiteon/bridge-orca/dist/src/index.js"),
  ];
  return candidates.some((cand) => fs.existsSync(cand));
}

function probeTcpReachable(host: string, port: number, timeoutMs = 800): Promise<{ ok: boolean; latencyMs?: number }> {
  return new Promise((resolve) => {
    const started = Date.now();
    const sock = net.createConnection({ host, port });
    let settled = false;
    const finish = (ok: boolean) => {
      if (settled) return;
      settled = true;
      sock.destroy();
      resolve(ok ? { ok: true, latencyMs: Date.now() - started } : { ok: false });
    };
    sock.setTimeout(timeoutMs);
    sock.once("connect", () => finish(true));
    sock.once("timeout", () => finish(false));
    sock.once("error", () => finish(false));
  });
}

const IPV4_MAPPED_LOOPBACK_HEX_RE = /^::ffff:7f[0-9a-f]{2}:[0-9a-f]{1,4}$/;

function isLoopbackHost(hostname: string): boolean {
  const lower = hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (lower === "localhost" || lower === "::1") return true;
  if (net.isIPv4(lower)) return lower.startsWith("127.");
  if (IPV4_MAPPED_LOOPBACK_HEX_RE.test(lower)) return true;
  if (lower.startsWith("::ffff:")) {
    const mapped = lower.slice(7);
    return net.isIPv4(mapped) && mapped.startsWith("127.");
  }
  return false;
}

/**
 * Discovers installed local compliant AI hosts & ACP CLIs (Rule 1 compliant:
 * checks official executables on PATH and TCP reachability of the configured
 * loopback Paseo port only — never probes undocumented private services).
 */
export function hasValidOrcaPairingFile(dataDir: string): boolean {
  const fp = path.join(dataDir, "orca-pairing.json");
  if (!fs.existsSync(fp)) return false;
  try {
    const parsed = JSON.parse(fs.readFileSync(fp, "utf8")) as Record<string, unknown>;
    return Boolean(
      parsed &&
        typeof parsed === "object" &&
        !Array.isArray(parsed) &&
        parsed.v === 2 &&
        parsed.v2Latched === true &&
        typeof parsed.endpoint === "string" &&
        parsed.endpoint.length > 0 &&
        typeof parsed.hostPublicKeyB64 === "string" &&
        parsed.hostPublicKeyB64.length > 0 &&
        (parsed.authKind === "token" || parsed.authKind === "device-key"),
    );
  } catch {
    return false;
  }
}

export async function discoverLocalHostsAndEngines(
  config: DaemonHostConfig,
  options?: { env?: NodeJS.ProcessEnv; skipNetworkProbe?: boolean; dataDir?: string },
): Promise<LocalDiscoveryReport> {
  const env = options?.env ?? process.env;
  const bridgeAvailable = isPaseoBridgePackageAvailable();
  const opencodeBridgeAvailable = isOpenCodeBridgePackageAvailable();
  const qwenBridgeAvailable = isQwenBridgePackageAvailable();
  const orcaBridgeAvailable = isOrcaBridgePackageAvailable();
  const orcaPaired = Boolean(options?.dataDir && hasValidOrcaPairingFile(options.dataDir));
  const opencodeCliPath = resolveCommandOnPath("opencode", env);
  const qwenCliPath = resolveCommandOnPath("qwen", env);

  let paseoReachable = false;
  let paseoLatencyMs: number | undefined;
  let paseoDetail: string | undefined;
  try {
    const parsed = new URL(config.paseo.url);
    const probeHost = parsed.hostname.replace(/^\[|\]$/g, "");
    const port = parsed.port ? Number(parsed.port) : parsed.protocol === "wss:" ? 443 : 80;
    if (options?.skipNetworkProbe) {
      paseoDetail = "Network probe skipped";
    } else if (!isLoopbackHost(parsed.hostname) && !config.paseo.allowInsecureRemote && parsed.protocol === "ws:") {
      paseoDetail = "Non-loopback ws:// skipped (requires wss:// or explicit allowInsecureRemote)";
    } else {
      const probe = await probeTcpReachable(probeHost, port, 800);
      paseoReachable = probe.ok;
      paseoLatencyMs = probe.latencyMs;
      if (!probe.ok) {
        paseoDetail = `Not listening on ${parsed.hostname}:${port}`;
      }
    }
  } catch {
    paseoDetail = "Invalid Paseo URL";
  }

  let opencodeReachable = false;
  let opencodeLatencyMs: number | undefined;
  let opencodeDetail: string | undefined;
  try {
    const parsed = new URL(config.opencode.url);
    const probeHost = parsed.hostname.replace(/^\[|\]$/g, "");
    const port = parsed.port ? Number(parsed.port) : parsed.protocol === "https:" ? 443 : 80;
    if (options?.skipNetworkProbe) {
      opencodeDetail = "Network probe skipped";
    } else if (
      !isLoopbackHost(parsed.hostname) &&
      !config.opencode.allowInsecureRemote &&
      parsed.protocol === "http:"
    ) {
      opencodeDetail = "Non-loopback http:// skipped (requires https:// or explicit allowInsecureRemote)";
    } else {
      const probe = await probeTcpReachable(probeHost, port, 800);
      opencodeReachable = probe.ok;
      opencodeLatencyMs = probe.latencyMs;
      if (!probe.ok) {
        opencodeDetail = `Not listening on ${parsed.hostname}:${port}`;
      }
    }
  } catch {
    opencodeDetail = "Invalid OpenCode URL";
  }

  let qwenReachable = false;
  let qwenLatencyMs: number | undefined;
  let qwenDetail: string | undefined;
  try {
    const parsed = new URL(config.qwen.url);
    const probeHost = parsed.hostname.replace(/^\[|\]$/g, "");
    const port = parsed.port ? Number(parsed.port) : parsed.protocol === "https:" ? 443 : 80;
    if (options?.skipNetworkProbe) {
      qwenDetail = "Network probe skipped";
    } else if (
      !isLoopbackHost(parsed.hostname) &&
      !config.qwen.allowInsecureRemote &&
      parsed.protocol === "http:"
    ) {
      qwenDetail = "Non-loopback http:// skipped (requires https:// or explicit allowInsecureRemote)";
    } else {
      const probe = await probeTcpReachable(probeHost, port, 800);
      qwenReachable = probe.ok;
      qwenLatencyMs = probe.latencyMs;
      if (!probe.ok) {
        qwenDetail = `Not listening on ${parsed.hostname}:${port}`;
      }
    }
  } catch {
    qwenDetail = "Invalid Qwen server URL";
  }

  const engines: DiscoveredAcpEngine[] = [];

  // 1. Gate-0 Verified Built-in: Antigravity (agy)
  const agyResolved = resolveCommandOnPath(config.acp.agyCommand, env);
  engines.push({
    id: "agy",
    name: "Antigravity (agy)",
    command: config.acp.agyCommand,
    args: ["acp", "--stdio", "--disable-telemetry"],
    installed: Boolean(agyResolved),
    ...(agyResolved ? { resolvedPath: agyResolved } : {}),
    source: "builtin",
    verification: "gate0_verified",
    configured: config.acp.enableAgy,
  });

  // 2. Gate-0 Verified Built-in: ZCode (zcode-acp)
  const zcodeAcpPath = resolveBundledZcodeAcpPath(config.acp.zcodeAcpBin);
  const zcodeCliResolved = config.acp.zcodeCli
    ? fs.existsSync(config.acp.zcodeCli)
      ? config.acp.zcodeCli
      : undefined
    : resolveCommandOnPath("zcode", env);
  engines.push({
    id: "zcode",
    name: "ZCode (zcode-acp)",
    command: zcodeAcpPath ?? "zcode-acp",
    args: [],
    installed: Boolean(zcodeAcpPath && zcodeCliResolved),
    ...(zcodeCliResolved ? { resolvedPath: zcodeCliResolved } : {}),
    source: "builtin",
    verification: "gate0_verified",
    configured: config.acp.enableZcode && Boolean(zcodeAcpPath),
  });

  const configuredCustomById = new Map(config.acp.customEngines.map((e) => [e.id, e]));
  const configuredCustomByPreset = new Map(
    config.acp.customEngines.filter((e) => e.presetId).map((e) => [e.presetId!, e]),
  );

  // 3. Optional Standard ACP Presets (explicitly marked unverified_custom)
  for (const preset of ACP_ENGINE_PRESETS) {
    const activeCustom =
      configuredCustomByPreset.get(preset.presetId) ?? configuredCustomById.get(preset.id);
    const effectiveCommand = activeCustom?.command ?? preset.command;
    const resolved = resolveCommandOnPath(effectiveCommand, env);
    engines.push({
      id: activeCustom?.id ?? preset.id,
      name: activeCustom?.name ?? preset.name,
      command: effectiveCommand,
      args: activeCustom ? [...activeCustom.args] : [...preset.args],
      installed: Boolean(resolved),
      ...(resolved ? { resolvedPath: resolved } : {}),
      source: "preset",
      presetId: preset.presetId,
      verification: "unverified_custom",
      configured: Boolean(activeCustom),
    });
  }

  // 4. User-defined custom ACP engines not matching a built-in preset
  const presetIds = new Set(ACP_ENGINE_PRESETS.map((p) => p.presetId));
  const presetEngineIds = new Set(ACP_ENGINE_PRESETS.map((p) => p.id));
  for (const custom of config.acp.customEngines) {
    if ((custom.presetId && presetIds.has(custom.presetId)) || presetEngineIds.has(custom.id)) {
      continue;
    }
    const resolved = resolveCommandOnPath(custom.command, env);
    engines.push({
      id: custom.id,
      name: custom.name,
      command: custom.command,
      args: [...custom.args],
      installed: Boolean(resolved),
      ...(resolved ? { resolvedPath: resolved } : {}),
      source: "custom",
      verification: "unverified_custom",
      configured: true,
    });
  }

  return {
    scannedAt: Date.now(),
    paseo: {
      url: config.paseo.url,
      reachable: paseoReachable,
      bridgeAvailable,
      ...(paseoLatencyMs !== undefined ? { latencyMs: paseoLatencyMs } : {}),
      ...(paseoDetail ? { detail: paseoDetail } : {}),
    },
    opencode: {
      url: config.opencode.url,
      reachable: opencodeReachable,
      bridgeAvailable: opencodeBridgeAvailable,
      cliInstalled: Boolean(opencodeCliPath),
      ...(opencodeCliPath ? { cliPath: opencodeCliPath } : {}),
      ...(opencodeLatencyMs !== undefined ? { latencyMs: opencodeLatencyMs } : {}),
      ...(opencodeDetail ? { detail: opencodeDetail } : {}),
    },
    qwen: {
      url: config.qwen.url,
      reachable: qwenReachable,
      bridgeAvailable: qwenBridgeAvailable,
      cliInstalled: Boolean(qwenCliPath),
      ...(qwenCliPath ? { cliPath: qwenCliPath } : {}),
      ...(qwenLatencyMs !== undefined ? { latencyMs: qwenLatencyMs } : {}),
      ...(qwenDetail ? { detail: qwenDetail } : {}),
    },
    orca: {
      bridgeAvailable: orcaBridgeAvailable,
      paired: orcaPaired,
    },
    engines,
  };
}
