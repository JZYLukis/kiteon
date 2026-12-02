import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { AcpEngineConfig } from "../acp/acp-client.js";
import { DaemonBackendKind } from "../cli-args.js";
import { AggregateConnectorSpec, AggregateSessionBackend } from "../core/aggregate-backend.js";
import { KiteonSessionBackend } from "../core/backend.js";
import { DaemonCore } from "../core/daemon-core.js";
import { KiteonDaemonIdentityHost } from "../core/identity-host.js";
import { EventJournal } from "../store/event-journal.js";
import { resolveBundledZcodeAcpPath } from "./discovery.js";
import { DaemonHostConfig, EffectiveSecrets } from "./host-config.js";

export interface PaseoBridgeModuleLike {
  createPaseoBridgeBackend(options: {
    dataDir: string;
    daemonName?: string;
    identityHost?: KiteonDaemonIdentityHost;
    paseoUrl?: string;
    paseoPassword?: string;
    allowInsecureRemote?: boolean;
    defaultEngineId?: string;
  }): Promise<KiteonSessionBackend>;
}

export async function loadPaseoBridgeModule(): Promise<PaseoBridgeModuleLike> {
  const pkgName = "@kiteon/bridge-paseo";
  try {
    return (await import(pkgName)) as unknown as PaseoBridgeModuleLike;
  } catch (err) {
    const code = (err as { code?: unknown } | null)?.code;
    if (code !== "ERR_MODULE_NOT_FOUND" && code !== "MODULE_NOT_FOUND") {
      throw err;
    }
  }

  const siblingCandidates = [
    path.resolve(import.meta.dirname, "../../../../bridges/paseo/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../bridge-paseo/dist/src/index.js"),
  ];
  for (const siblingEntry of siblingCandidates) {
    if (fs.existsSync(siblingEntry)) {
      return (await import(pathToFileURL(siblingEntry).href)) as unknown as PaseoBridgeModuleLike;
    }
  }

  throw new Error(
    `Paseo bridge package "${pkgName}" is not installed or built. Build the workspace ("npm run build") or install "${pkgName}" before using --backend paseo.`,
  );
}

export interface OpenCodeBridgeModuleLike {
  createOpenCodeBridgeBackend(options: {
    dataDir: string;
    daemonName?: string;
    identityHost?: KiteonDaemonIdentityHost;
    opencodeUrl?: string;
    opencodeUsername?: string;
    opencodePassword?: string;
    allowInsecureRemote?: boolean;
    defaultEngineId?: string;
  }): Promise<KiteonSessionBackend>;
}

export async function loadOpenCodeBridgeModule(): Promise<OpenCodeBridgeModuleLike> {
  const pkgName = "@kiteon/bridge-opencode";
  try {
    return (await import(pkgName)) as unknown as OpenCodeBridgeModuleLike;
  } catch (err) {
    const code = (err as { code?: unknown } | null)?.code;
    if (code !== "ERR_MODULE_NOT_FOUND" && code !== "MODULE_NOT_FOUND") {
      throw err;
    }
  }

  const siblingCandidates = [
    path.resolve(import.meta.dirname, "../../../../bridges/opencode/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../bridge-opencode/dist/src/index.js"),
  ];
  for (const siblingEntry of siblingCandidates) {
    if (fs.existsSync(siblingEntry)) {
      return (await import(pathToFileURL(siblingEntry).href)) as unknown as OpenCodeBridgeModuleLike;
    }
  }

  throw new Error(
    `OpenCode bridge package "${pkgName}" is not installed or built. Build the workspace ("npm run build") or install "${pkgName}" before using --backend opencode.`,
  );
}

export interface QwenBridgeModuleLike {
  createQwenBridgeBackend(options: {
    dataDir: string;
    daemonName?: string;
    identityHost?: KiteonDaemonIdentityHost;
    qwenUrl?: string;
    qwenToken?: string;
    allowInsecureRemote?: boolean;
    defaultEngineId?: string;
  }): Promise<KiteonSessionBackend>;
}

export async function loadQwenBridgeModule(): Promise<QwenBridgeModuleLike> {
  const pkgName = "@kiteon/bridge-qwen";
  try {
    return (await import(pkgName)) as unknown as QwenBridgeModuleLike;
  } catch (err) {
    const code = (err as { code?: unknown } | null)?.code;
    if (code !== "ERR_MODULE_NOT_FOUND" && code !== "MODULE_NOT_FOUND") {
      throw err;
    }
  }

  const siblingCandidates = [
    path.resolve(import.meta.dirname, "../../../../bridges/qwen/dist/src/index.js"),
    path.resolve(import.meta.dirname, "../../../../bridge-qwen/dist/src/index.js"),
  ];
  for (const siblingEntry of siblingCandidates) {
    if (fs.existsSync(siblingEntry)) {
      return (await import(pathToFileURL(siblingEntry).href)) as unknown as QwenBridgeModuleLike;
    }
  }

  throw new Error(
    `Qwen bridge package "${pkgName}" is not installed or built. Build the workspace ("npm run build") or install "${pkgName}" before using --backend qwen.`,
  );
}

export interface BuiltAcpEngineMetadata {
  config: AcpEngineConfig;
  verification: "gate0_verified" | "unverified_custom";
  source: "builtin" | "preset" | "custom";
}

export function buildAcpEngineConfigs(config: DaemonHostConfig): BuiltAcpEngineMetadata[] {
  const result: BuiltAcpEngineMetadata[] = [];

  if (config.acp.enableAgy) {
    result.push({
      config: {
        id: "agy",
        name: "Antigravity (agy)",
        command: config.acp.agyCommand,
        args: ["acp", "--stdio", "--disable-telemetry"],
      },
      verification: "gate0_verified",
      source: "builtin",
    });
  }

  if (config.acp.enableZcode) {
    if (config.acp.zcodeAcpBin && !fs.existsSync(config.acp.zcodeAcpBin)) {
      throw new Error(`--zcode-acp-bin path not found: ${config.acp.zcodeAcpBin}`);
    }
    const zcodeAcpPath = resolveBundledZcodeAcpPath(config.acp.zcodeAcpBin);
    if (zcodeAcpPath) {
      const isJsScript = /\.(?:c|m)?js$/i.test(zcodeAcpPath);
      const zArgs = isJsScript ? [zcodeAcpPath] : [];
      if (config.acp.zcodeCli) zArgs.push("--zcode-cli", config.acp.zcodeCli);
      if (config.acp.zcodeBuiltinConfig) {
        zArgs.push("--builtin-provider-config", config.acp.zcodeBuiltinConfig);
      }
      result.push({
        config: {
          id: "zcode",
          name: "ZCode (zcode-acp)",
          command: isJsScript ? process.execPath : zcodeAcpPath,
          args: zArgs,
        },
        verification: "gate0_verified",
        source: "builtin",
      });
    }
  }

  for (const custom of config.acp.customEngines) {
    result.push({
      config: {
        id: custom.id,
        name: custom.name,
        command: custom.command,
        args: [...custom.args],
      },
      verification: "unverified_custom",
      source: custom.presetId ? "preset" : "custom",
    });
  }

  if (result.length === 0) {
    throw new Error(
      "At least one ACP engine must be enabled (enable agy, enable zcode-acp, or add a custom ACP CLI).",
    );
  }

  return result;
}

export interface CreateBackendParams {
  dataDir: string;
  config: DaemonHostConfig;
  secrets: EffectiveSecrets;
  identityHost: KiteonDaemonIdentityHost;
  journal?: EventJournal;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}

export async function createSingleBackendForKind(
  kind: DaemonBackendKind,
  params: CreateBackendParams,
): Promise<KiteonSessionBackend> {
  const { dataDir, config, secrets, identityHost } = params;
  if (kind === "paseo") {
    const bridgeMod = await loadPaseoBridgeModule();
    return bridgeMod.createPaseoBridgeBackend({
      dataDir,
      daemonName: config.daemonName,
      identityHost,
      paseoUrl: config.paseo.url,
      paseoPassword: secrets.paseoPassword,
      allowInsecureRemote: config.paseo.allowInsecureRemote,
      ...(config.acp.defaultEngineId ? { defaultEngineId: config.acp.defaultEngineId } : {}),
    });
  }

  if (kind === "opencode") {
    const bridgeMod = await loadOpenCodeBridgeModule();
    return bridgeMod.createOpenCodeBridgeBackend({
      dataDir,
      daemonName: config.daemonName,
      identityHost,
      opencodeUrl: config.opencode.url,
      ...(config.opencode.username ? { opencodeUsername: config.opencode.username } : {}),
      ...(secrets.opencodePassword ? { opencodePassword: secrets.opencodePassword } : {}),
      allowInsecureRemote: config.opencode.allowInsecureRemote,
      ...(config.acp.defaultEngineId ? { defaultEngineId: config.acp.defaultEngineId } : {}),
    });
  }

  if (kind === "qwen") {
    const bridgeMod = await loadQwenBridgeModule();
    return bridgeMod.createQwenBridgeBackend({
      dataDir,
      daemonName: config.daemonName,
      identityHost,
      qwenUrl: config.qwen.url,
      ...(secrets.qwenToken ? { qwenToken: secrets.qwenToken } : {}),
      allowInsecureRemote: config.qwen.allowInsecureRemote,
      ...(config.acp.defaultEngineId ? { defaultEngineId: config.acp.defaultEngineId } : {}),
    });
  }

  const built = buildAcpEngineConfigs(config);
  const engines = built.map((b) => b.config);
  const requestedDefault = config.acp.defaultEngineId;
  const effectiveDefault =
    requestedDefault && engines.some((e) => e.id === requestedDefault)
      ? requestedDefault
      : engines[0]!.id;

  return new DaemonCore({
    dataDir,
    daemonName: config.daemonName,
    identityHost,
    ...(params.journal ? { journal: params.journal } : {}),
    engines,
    defaultEngineId: effectiveDefault,
  });
}

function buildConnectorSpec(kind: DaemonBackendKind, params: CreateBackendParams): AggregateConnectorSpec {
  if (kind === "paseo") {
    return {
      connectorId: "paseo",
      displayName: "Paseo Desktop Bridge",
      continuityMode: "live_desktop",
      protocolSummary: "Official Apache-2.0 @getpaseo/client over loopback WebSocket",
      deleteSemantics: "archive",
      verificationTier: "gate0_verified",
      create: () => createSingleBackendForKind("paseo", params),
    };
  }
  if (kind === "opencode") {
    return {
      connectorId: "opencode",
      displayName: "OpenCode Server Bridge",
      continuityMode: "live_desktop",
      protocolSummary: "Official OpenCode HTTP REST + SSE Server API (MIT, opencode serve)",
      deleteSemantics: "delete",
      verificationTier: "contract_verified",
      create: () => createSingleBackendForKind("opencode", params),
    };
  }
  if (kind === "qwen") {
    return {
      connectorId: "qwen",
      displayName: "Qwen Code Server Bridge",
      continuityMode: "live_desktop",
      protocolSummary: "Official Apache-2.0 Qwen Code HTTP/SSE Daemon (qwen serve)",
      deleteSemantics: "delete",
      verificationTier: "contract_verified",
      create: () => createSingleBackendForKind("qwen", params),
    };
  }
  const hasOnlyVerifiedAcp =
    params.config.acp.customEngines.length === 0 &&
    (params.config.acp.enableAgy || params.config.acp.enableZcode);
  return {
    connectorId: "acp",
    displayName: "Native ACP Host",
    continuityMode: "headless_local",
    protocolSummary: "Standard ACP over stdio",
    deleteSemantics: "delete",
    verificationTier: hasOnlyVerifiedAcp ? "gate0_verified" : "unverified_custom",
    create: () => createSingleBackendForKind("acp", params),
  };
}

export async function createBackendFromHostConfig(
  params: CreateBackendParams,
): Promise<KiteonSessionBackend> {
  const enabled = params.config.enabledBackends.length > 0
    ? params.config.enabledBackends
    : [params.config.backend];
  if (enabled.length === 1) {
    return createSingleBackendForKind(enabled[0]!, params);
  }
  const connectors = enabled.map((kind) => buildConnectorSpec(kind, params));
  return AggregateSessionBackend.create({
    identityHost: params.identityHost,
    connectors,
    defaultConnectorId: params.config.backend,
    onLog: params.onLog,
  });
}
