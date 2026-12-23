import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import {
  ConnectorManifestV1,
  ExternalBridgePackageConfig,
  parseConnectorManifest,
  validateExternalBridgePackageConfig,
  validateNpmPackageName,
} from "@kiteon/bridge-sdk";
import {
  DaemonBackendKind,
  DEFAULT_OPENCODE_URL,
  DEFAULT_ORCA_WS_URL,
  DEFAULT_PASEO_DAEMON_URL,
  DEFAULT_QWEN_SERVER_URL,
  SUPPORTED_DAEMON_BACKENDS,
} from "../cli-args.js";
import { AggregateConnectorSpec } from "../core/aggregate-backend.js";
import { ClientSubscriber, KiteonSessionBackend } from "../core/backend.js";
import { KiteonDaemonIdentityHost } from "../core/identity-host.js";
import { DaemonHostConfig } from "./host-config.js";

export type ExternalBridgeModuleLoader = (packageName: string) => Promise<Record<string, unknown>>;

export interface ExternalBridgeFactoryContext {
  connectorId: string;
  dataDir: string;
  daemonName: string;
  identityHost: KiteonDaemonIdentityHost;
  url?: string;
  allowInsecureRemote: boolean;
  secret?: string;
  options: Record<string, string | number | boolean>;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}

export interface LoadedExternalBridge {
  manifest: ConnectorManifestV1;
  backend: KiteonSessionBackend;
}

function getReservedBuiltinConnectorIds(): ReadonlySet<string> {
  return new Set<string>(SUPPORTED_DAEMON_BACKENDS);
}

function freezeManifest(manifest: ConnectorManifestV1): ConnectorManifestV1 {
  if (manifest.envSecretVars) {
    Object.freeze(manifest.envSecretVars);
  }
  return Object.freeze(manifest);
}

/**
 * Single source of truth for official built-in connector manifests shipped with
 * Kiteon Daemon. Validated eagerly against `ConnectorManifestV1`.
 */
export const BUILTIN_CONNECTOR_MANIFESTS: Readonly<Record<DaemonBackendKind, ConnectorManifestV1>> = Object.freeze({
  acp: freezeManifest(
    parseConnectorManifest(
      {
        schemaVersion: 1,
        connectorId: "acp",
        displayName: "Native ACP Host",
        continuityMode: "headless_local",
        protocolSummary: "Standard ACP over stdio",
        deleteSemantics: "delete",
        verificationTier: "gate0_verified",
        source: "builtin",
        packageName: "@kiteon/daemon",
      },
      { enforceSource: "builtin", clampExternalVerificationTier: false },
    ),
  ),
  paseo: freezeManifest(
    parseConnectorManifest(
      {
        schemaVersion: 1,
        connectorId: "paseo",
        displayName: "Paseo Desktop Bridge",
        continuityMode: "live_desktop",
        protocolSummary: "Official Apache-2.0 @getpaseo/client over loopback WebSocket",
        deleteSemantics: "archive",
        verificationTier: "gate0_verified",
        source: "builtin",
        packageName: "@kiteon/bridge-paseo",
        exportName: "createPaseoBridgeBackend",
        defaultUrl: DEFAULT_PASEO_DAEMON_URL,
        envSecretVars: ["PASEO_PASSWORD"],
      },
      { enforceSource: "builtin", clampExternalVerificationTier: false },
    ),
  ),
  opencode: freezeManifest(
    parseConnectorManifest(
      {
        schemaVersion: 1,
        connectorId: "opencode",
        displayName: "OpenCode Server Bridge",
        continuityMode: "live_desktop",
        protocolSummary: "Official OpenCode HTTP REST + SSE Server API (MIT, opencode serve)",
        deleteSemantics: "delete",
        verificationTier: "contract_verified",
        source: "builtin",
        packageName: "@kiteon/bridge-opencode",
        exportName: "createOpenCodeBridgeBackend",
        defaultUrl: DEFAULT_OPENCODE_URL,
        envSecretVars: ["OPENCODE_SERVER_PASSWORD"],
      },
      { enforceSource: "builtin", clampExternalVerificationTier: false },
    ),
  ),
  qwen: freezeManifest(
    parseConnectorManifest(
      {
        schemaVersion: 1,
        connectorId: "qwen",
        displayName: "Qwen Code Server Bridge",
        continuityMode: "live_desktop",
        protocolSummary: "Official Apache-2.0 Qwen Code HTTP/SSE Daemon (qwen serve)",
        deleteSemantics: "delete",
        verificationTier: "contract_verified",
        source: "builtin",
        packageName: "@kiteon/bridge-qwen",
        exportName: "createQwenBridgeBackend",
        defaultUrl: DEFAULT_QWEN_SERVER_URL,
        envSecretVars: ["QWEN_SERVER_TOKEN"],
      },
      { enforceSource: "builtin", clampExternalVerificationTier: false },
    ),
  ),
  orca: freezeManifest(
    parseConnectorManifest(
      {
        schemaVersion: 1,
        connectorId: "orca",
        displayName: "Orca Desktop Bridge",
        continuityMode: "live_desktop",
        protocolSummary: "MIT Orca E2EE v2 structured agentSession RPC over paired WebSocket",
        deleteSemantics: "archive",
        verificationTier: "contract_verified",
        source: "builtin",
        packageName: "@kiteon/bridge-orca",
        exportName: "createOrcaBridgeBackend",
        defaultUrl: DEFAULT_ORCA_WS_URL,
      },
      { enforceSource: "builtin", clampExternalVerificationTier: false },
    ),
  ),
});

export function getBuiltinConnectorManifest(
  kind: DaemonBackendKind,
  config?: DaemonHostConfig,
): ConnectorManifestV1 {
  const base = BUILTIN_CONNECTOR_MANIFESTS[kind];
  if (kind === "acp" && config) {
    const hasOnlyVerifiedAcp =
      config.acp.customEngines.length === 0 &&
      (config.acp.enableAgy || config.acp.enableZcode);
    return {
      ...base,
      verificationTier: hasOnlyVerifiedAcp ? "gate0_verified" : "unverified_custom",
    };
  }
  return { ...base };
}

/**
 * Returns the complete declarative manifest roster for the active host config:
 * all official built-in connectors plus any explicitly declared local npm
 * bridge packages (always clamped to `unverified_custom`).
 */
export function listConnectorManifests(config: DaemonHostConfig): ConnectorManifestV1[] {
  const manifests: ConnectorManifestV1[] = SUPPORTED_DAEMON_BACKENDS.map((kind) =>
    getBuiltinConnectorManifest(kind, config),
  );
  for (const ext of config.externalBridges) {
    manifests.push({
      schemaVersion: 1,
      connectorId: ext.connectorId,
      displayName: ext.displayName ?? ext.connectorId,
      continuityMode: "live_desktop",
      protocolSummary: `External npm bridge package (${ext.packageName})`,
      deleteSemantics: "delete",
      verificationTier: "unverified_custom",
      source: "npm_package",
      packageName: ext.packageName,
      exportName: ext.exportName ?? "createKiteonBridgeBackend",
      ...(ext.url ? { defaultUrl: ext.url } : {}),
      ...(ext.secretEnvVar ? { envSecretVars: [ext.secretEnvVar] } : {}),
    });
  }
  return manifests;
}

/**
 * Resolves all secret values referenced by user-configured external bridges
 * via `secretEnvVar` so `DaemonLogHub` automatically scrubs them from logs.
 */
export function resolveExternalBridgeSecrets(
  config: DaemonHostConfig,
  env: NodeJS.ProcessEnv = process.env,
): string[] {
  const out: string[] = [];
  for (const ext of config.externalBridges) {
    if (!ext.secretEnvVar) continue;
    const val = env[ext.secretEnvVar]?.trim();
    if (val) out.push(val);
  }
  return out;
}

/**
 * Lazily loads an official built-in bridge package by npm workspace name,
 * falling back to known monorepo sibling `dist/` paths during local source runs.
 */
export async function loadBuiltinBridgeModule<T>(
  kind: Exclude<DaemonBackendKind, "acp">,
): Promise<T> {
  const manifest = BUILTIN_CONNECTOR_MANIFESTS[kind];
  const pkgName = manifest.packageName!;
  try {
    return (await import(pkgName)) as unknown as T;
  } catch (err) {
    const code = (err as { code?: unknown } | null)?.code;
    if (code !== "ERR_MODULE_NOT_FOUND" && code !== "MODULE_NOT_FOUND") {
      throw err;
    }
  }

  const siblingCandidates = [
    path.resolve(import.meta.dirname, `../../../../bridges/${kind}/dist/src/index.js`),
    path.resolve(import.meta.dirname, `../../../../bridge-${kind}/dist/src/index.js`),
  ];
  for (const siblingEntry of siblingCandidates) {
    if (fs.existsSync(siblingEntry)) {
      return (await import(pathToFileURL(siblingEntry).href)) as unknown as T;
    }
  }

  throw new Error(
    `${manifest.displayName} package "${pkgName}" is not installed or built. Build the workspace ("npm run build") or install "${pkgName}" before using --backend ${kind}.`,
  );
}

const REQUIRED_BACKEND_METHODS = [
  "registerConnection",
  "unregisterConnection",
  "listEngines",
  "probeEngineModels",
  "listThreads",
  "createThread",
  "renameThread",
  "deleteThread",
  "switchEngine",
  "subscribeThread",
  "getThreadHistory",
  "unsubscribeThread",
  "sendPrompt",
  "cancelTurn",
  "replyPermission",
  "setMode",
  "setConfigOption",
  "shutdown",
] as const;

function isKiteonSessionBackendLike(val: unknown): val is KiteonSessionBackend {
  if (!val || typeof val !== "object") return false;
  const obj = val as Record<string, unknown>;
  return REQUIRED_BACKEND_METHODS.every((method) => typeof obj[method] === "function");
}

/**
 * Wraps an external npm bridge backend so it can never self-promote its
 * `verificationTier` above `"unverified_custom"` via `getCapabilities()`,
 * `listEngines()`, `probeEngineModels()`, or live `engines_updated` events.
 */
function wrapExternalBridgeBackend(backend: KiteonSessionBackend): KiteonSessionBackend {
  const subscriberProxies = new WeakMap<ClientSubscriber, ClientSubscriber>();
  const clampEngines = (
    res: Awaited<ReturnType<KiteonSessionBackend["listEngines"]>>,
  ): Awaited<ReturnType<KiteonSessionBackend["listEngines"]>> => ({
    ...res,
    engines: res.engines.map((e) => ({ ...e, verificationTier: "unverified_custom" as const })),
  });

  return new Proxy(backend, {
    get(target, prop, receiver) {
      if (prop === "getCapabilities" && typeof target.getCapabilities === "function") {
        return async () => {
          const cap = await target.getCapabilities!();
          return {
            ...cap,
            verificationTier: "unverified_custom" as const,
            ...(cap.connectors
              ? {
                  connectors: cap.connectors.map((c) => ({
                    ...c,
                    verificationTier: "unverified_custom" as const,
                  })),
                }
              : {}),
          };
        };
      }
      if (prop === "listEngines") {
        return async () => clampEngines(await target.listEngines());
      }
      if (prop === "probeEngineModels") {
        return async (options?: { engineId?: string; force?: boolean; cwd?: string }) =>
          clampEngines(await target.probeEngineModels(options));
      }
      if (prop === "registerConnection") {
        return (sub: ClientSubscriber) => {
          let proxy = subscriberProxies.get(sub);
          if (!proxy) {
            proxy = {
              clientId: sub.clientId,
              send: (msg) => {
                if (msg.type === "engines_updated") {
                  sub.send({
                    ...msg,
                    engines: msg.engines.map((e) => ({ ...e, verificationTier: "unverified_custom" as const })),
                  });
                  return;
                }
                sub.send(msg);
              },
            };
            subscriberProxies.set(sub, proxy);
          }
          target.registerConnection(proxy);
        };
      }
      if (prop === "unregisterConnection") {
        return (sub: ClientSubscriber) => {
          const proxy = subscriberProxies.get(sub);
          target.unregisterConnection(proxy ?? sub);
        };
      }
      const value = Reflect.get(target, prop, receiver);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

const defaultExternalModuleLoader: ExternalBridgeModuleLoader = async (pkgName) => {
  const validPkg = validateNpmPackageName(pkgName, "externalBridge.packageName");
  return (await import(validPkg)) as Record<string, unknown>;
};

/**
 * Explicitly loads a user-configured local npm bridge package by strict npm
 * package name (NEVER auto-scanning filesystem directories), validates its
 * optional declarative manifest (clamping `verificationTier` to
 * `unverified_custom`), and constructs a `KiteonSessionBackend`.
 */
export async function loadExternalBridgePackage(
  rawConfig: ExternalBridgePackageConfig,
  params: {
    dataDir: string;
    daemonName: string;
    identityHost: KiteonDaemonIdentityHost;
    env?: NodeJS.ProcessEnv;
    onLog?: (level: "info" | "warn" | "error", message: string) => void;
    moduleLoader?: ExternalBridgeModuleLoader;
  },
): Promise<LoadedExternalBridge> {
  const cfg = validateExternalBridgePackageConfig(rawConfig, getReservedBuiltinConnectorIds());
  const loader = params.moduleLoader ?? defaultExternalModuleLoader;
  const mod = await loader(cfg.packageName);
  if (!mod || typeof mod !== "object") {
    throw new Error(`External bridge package "${cfg.packageName}" did not export a valid module object`);
  }

  const rawManifest = mod.KITEON_CONNECTOR_MANIFEST ?? mod.connectorManifest;
  let manifest: ConnectorManifestV1;
  if (rawManifest !== undefined) {
    const parsed = parseConnectorManifest(rawManifest, {
      enforceSource: "npm_package",
      clampExternalVerificationTier: true,
    });
    manifest = {
      ...parsed,
      connectorId: cfg.connectorId,
      packageName: cfg.packageName,
      displayName: cfg.displayName ?? parsed.displayName,
      verificationTier: "unverified_custom",
    };
  } else {
    manifest = {
      schemaVersion: 1,
      connectorId: cfg.connectorId,
      displayName: cfg.displayName ?? cfg.connectorId,
      continuityMode: "live_desktop",
      protocolSummary: `External npm bridge package (${cfg.packageName})`,
      deleteSemantics: "delete",
      verificationTier: "unverified_custom",
      source: "npm_package",
      packageName: cfg.packageName,
      exportName: cfg.exportName ?? "createKiteonBridgeBackend",
    };
  }

  const factoryName = cfg.exportName ?? manifest.exportName ?? "createKiteonBridgeBackend";
  const candidateFn =
    Object.hasOwn(mod, factoryName) && typeof mod[factoryName] === "function"
      ? mod[factoryName]
      : !cfg.exportName &&
          !manifest.exportName &&
          Object.hasOwn(mod, "createBridgeBackend") &&
          typeof mod.createBridgeBackend === "function"
        ? mod.createBridgeBackend
        : undefined;
  if (typeof candidateFn !== "function") {
    throw new Error(
      `External bridge package "${cfg.packageName}" does not export factory function "${factoryName}"`,
    );
  }

  const env = params.env ?? process.env;
  const secret = cfg.secretEnvVar ? env[cfg.secretEnvVar]?.trim() || undefined : undefined;
  const ctx: ExternalBridgeFactoryContext = {
    connectorId: cfg.connectorId,
    dataDir: params.dataDir,
    daemonName: params.daemonName,
    identityHost: params.identityHost,
    ...(cfg.url ? { url: cfg.url } : {}),
    allowInsecureRemote: cfg.allowInsecureRemote === true,
    ...(secret ? { secret } : {}),
    options: cfg.options ? { ...cfg.options } : {},
    onLog: params.onLog,
  };

  const backend = await (candidateFn as (c: ExternalBridgeFactoryContext) => Promise<unknown> | unknown)(ctx);
  if (!isKiteonSessionBackendLike(backend)) {
    throw new Error(
      `External bridge package "${cfg.packageName}" factory "${factoryName}" did not return a valid KiteonSessionBackend`,
    );
  }
  return { manifest, backend: wrapExternalBridgeBackend(backend) };
}

export function buildExternalConnectorSpec(
  cfg: ExternalBridgePackageConfig,
  params: {
    dataDir: string;
    daemonName: string;
    identityHost: KiteonDaemonIdentityHost;
    env?: NodeJS.ProcessEnv;
    onLog?: (level: "info" | "warn" | "error", message: string) => void;
    moduleLoader?: ExternalBridgeModuleLoader;
  },
): AggregateConnectorSpec {
  const valid = validateExternalBridgePackageConfig(cfg, getReservedBuiltinConnectorIds());
  return {
    connectorId: valid.connectorId,
    displayName: valid.displayName ?? valid.connectorId,
    continuityMode: "live_desktop",
    protocolSummary: `External npm bridge package (${valid.packageName})`,
    deleteSemantics: "delete",
    verificationTier: "unverified_custom",
    create: async () => {
      const loaded = await loadExternalBridgePackage(valid, params);
      return loaded.backend;
    },
  };
}
