import fs from "node:fs";
import { AcpEngineConfig } from "../acp/acp-client.js";
import { DaemonBackendKind } from "../cli-args.js";
import { AggregateConnectorSpec, AggregateSessionBackend } from "../core/aggregate-backend.js";
import { KiteonSessionBackend } from "../core/backend.js";
import { DaemonCore } from "../core/daemon-core.js";
import { KiteonDaemonIdentityHost } from "../core/identity-host.js";
import { EventJournal } from "../store/event-journal.js";
import {
  buildExternalConnectorSpec,
  ExternalBridgeModuleLoader,
  getBuiltinConnectorManifest,
  loadBuiltinBridgeModule,
} from "./connector-registry.js";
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

export function loadPaseoBridgeModule(): Promise<PaseoBridgeModuleLike> {
  return loadBuiltinBridgeModule<PaseoBridgeModuleLike>("paseo");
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

export function loadOpenCodeBridgeModule(): Promise<OpenCodeBridgeModuleLike> {
  return loadBuiltinBridgeModule<OpenCodeBridgeModuleLike>("opencode");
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

export function loadQwenBridgeModule(): Promise<QwenBridgeModuleLike> {
  return loadBuiltinBridgeModule<QwenBridgeModuleLike>("qwen");
}

export interface OrcaBridgeModuleLike {
  createOrcaBridgeBackend(options: {
    dataDir: string;
    daemonName?: string;
    identityHost?: KiteonDaemonIdentityHost;
    orcaUrl?: string;
    allowInsecureRemote?: boolean;
    allowUnpaired?: boolean;
    defaultEngineId?: string;
    onLog?: (level: "info" | "warn" | "error", message: string) => void;
  }): Promise<KiteonSessionBackend>;
  parseOrcaPairingInput(rawInput: string, options?: { allowInsecureRemote?: boolean }): unknown;
  runOrcaPairingHandshake(parsed: unknown, options?: { allowInsecureRemote?: boolean; timeoutMs?: number }): Promise<unknown>;
  readOrcaPairingCredentials(dataDir: string): unknown;
  saveOrcaPairingCredentials(dataDir: string, creds: unknown): unknown;
  deleteOrcaPairingCredentials(dataDir: string): boolean;
  readOrcaPairingFileHash(dataDir: string): string;
  toPublicOrcaPairingStatus(creds: unknown): Record<string, unknown>;
  extractOrcaSecrets(creds: unknown): string[];
}

export function loadOrcaBridgeModule(): Promise<OrcaBridgeModuleLike> {
  return loadBuiltinBridgeModule<OrcaBridgeModuleLike>("orca");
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

  const externalSecretVars = (config.externalBridges ?? [])
    .map((ext) => ext.secretEnvVar)
    .filter((k): k is string => Boolean(k));
  if (externalSecretVars.length > 0) {
    for (const entry of result) {
      entry.config.stripEnvKeys = [
        ...(entry.config.stripEnvKeys ?? []),
        ...externalSecretVars,
      ];
    }
  }

  return result;
}

export interface CreateBackendParams {
  dataDir: string;
  config: DaemonHostConfig;
  secrets: EffectiveSecrets;
  identityHost: KiteonDaemonIdentityHost;
  journal?: EventJournal;
  env?: NodeJS.ProcessEnv;
  externalModuleLoader?: ExternalBridgeModuleLoader;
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

  if (kind === "orca") {
    const bridgeMod = await loadOrcaBridgeModule();
    // Keep allowUnpaired aligned with DaemonHub.unpairOrcaSerialized: when "orca" is the only
    // built-in backend (even alongside enabled externalBridges, since enabledBackends cannot be []),
    // allow booting cleanly in unpaired state instead of throwing ORCA_UNPAIRED.
    const allowUnpaired =
      config.enabledBackends.length === 1 && config.enabledBackends[0] === "orca";
    return bridgeMod.createOrcaBridgeBackend({
      dataDir,
      daemonName: config.daemonName,
      identityHost,
      ...(config.orca.url ? { orcaUrl: config.orca.url } : {}),
      allowInsecureRemote: config.orca.allowInsecureRemote,
      allowUnpaired,
      ...(config.acp.defaultEngineId ? { defaultEngineId: config.acp.defaultEngineId } : {}),
      ...(params.onLog ? { onLog: params.onLog } : {}),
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
  const manifest = getBuiltinConnectorManifest(kind, params.config);
  return {
    connectorId: manifest.connectorId,
    displayName: manifest.displayName,
    continuityMode: manifest.continuityMode,
    protocolSummary: manifest.protocolSummary,
    deleteSemantics: manifest.deleteSemantics,
    verificationTier: manifest.verificationTier,
    create: () => createSingleBackendForKind(kind, params),
  };
}

export async function createBackendFromHostConfig(
  params: CreateBackendParams,
): Promise<KiteonSessionBackend> {
  const enabled = params.config.enabledBackends.length > 0
    ? params.config.enabledBackends
    : [params.config.backend];
  const enabledExternal = (params.config.externalBridges ?? []).filter((ext) => ext.enabled);

  if (enabled.length === 1 && enabledExternal.length === 0) {
    return createSingleBackendForKind(enabled[0]!, params);
  }

  const connectors: AggregateConnectorSpec[] = [
    ...enabled.map((kind) => buildConnectorSpec(kind, params)),
    ...enabledExternal.map((ext) =>
      buildExternalConnectorSpec(ext, {
        dataDir: params.dataDir,
        daemonName: params.config.daemonName,
        identityHost: params.identityHost,
        env: params.env,
        onLog: params.onLog,
        moduleLoader: params.externalModuleLoader,
      }),
    ),
  ];

  return AggregateSessionBackend.create({
    identityHost: params.identityHost,
    connectors,
    defaultConnectorId: params.config.backend,
    onLog: params.onLog,
  });
}
