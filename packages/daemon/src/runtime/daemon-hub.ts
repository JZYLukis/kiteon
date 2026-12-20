import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import https from "node:https";
import path from "node:path";
import { ConnectorManifestV1 } from "@kiteon/bridge-sdk";
import {
  BackendCapabilitiesSnapshot,
  computeRelayChannelId,
  EngineDescriptor,
  EngineRuntimeCapabilities,
  fromBase64Url,
  KEY_BYTES,
  PROTOCOL_VERSION,
  toBase64Url,
  VerificationTier,
} from "@kiteon/protocol";
import { KiteonSessionBackend } from "../core/backend.js";
import { probeAcpEngineConfig } from "../core/daemon-core.js";
import { DaemonIdentityHost } from "../core/identity-host.js";
import { SwitchableSessionBackend } from "../core/switchable-backend.js";
import { renderPairingQrSvg } from "../server/lan-network.js";
import { RelayUplinkClient, RelayUplinkStatus } from "../server/relay-uplink.js";
import { ConnectedClientInfo } from "../server/session-router.js";
import { KiteonWsServer } from "../server/ws-server.js";
import { EventJournal, PairedClientRecord } from "../store/event-journal.js";
import {
  buildAcpEngineConfigs,
  createBackendFromHostConfig,
  CreateBackendParams,
  loadOrcaBridgeModule,
  OrcaBridgeModuleLike,
} from "./backend-factory.js";
import { probeHttpBridgeEndpoint } from "./probe-helpers.js";
import { listConnectorManifests, resolveExternalBridgeSecrets } from "./connector-registry.js";
import { discoverLocalHostsAndEngines, hasValidOrcaPairingFile, LocalDiscoveryReport } from "./discovery.js";
import {
  ACP_ENGINE_PRESETS,
  AcpEnginePresetDefinition,
  applyHostConfigPatch,
  configFilePath,
  DaemonHostConfig,
  DaemonHostConfigPatch,
  EffectiveSecrets,
  loadHostConfig,
  normalizeRelayBaseUrl,
  PublicDaemonHostConfig,
  resolveEffectiveSecrets,
  saveHostConfig,
  toPublicHostConfig,
} from "./host-config.js";
import { DaemonLogEntry, DaemonLogHub, DaemonLogLevel } from "./log-hub.js";
import {
  isLoopbackHostname,
  ManagedServerKind,
  ManagedServerState,
  ManagedServerStatus,
  ManagedServerSupervisor,
  ManagedServerSupervisorOptions,
} from "./managed-servers.js";
import { fetchLocalOrcaPairingOffer, LocalOrcaPairingOffer } from "./orca-local-cli-pair.js";

export interface RelayHealthProbeResult {
  ok: boolean;
  healthUrl: string;
  statusCode?: number;
  latencyMs: number;
  service?: string;
  protocolVersion?: number;
  error?: string;
}

export interface PairingOfferSnapshot {
  uri: string;
  wsUrl: string;
  interfaceName: string;
  relayUrl?: string;
  expiresAt: number;
  ttlSeconds: number;
  svg: string;
}

export interface EngineVerificationEntry {
  id: string;
  name: string;
  verification: "gate0_verified" | "contract_verified" | "unverified_custom";
  source: "builtin" | "preset" | "custom" | "bridge";
  modelsCount: number;
  capabilities?: EngineRuntimeCapabilities;
}

export interface LiveHandshakeProbeItem {
  id: string;
  name: string;
  kind: "paseo" | "opencode" | "qwen" | "orca" | "acp" | "external";
  ok: boolean;
  latencyMs: number;
  verificationTier: VerificationTier;
  authRequired: boolean;
  authMethods?: string[];
  capabilities?: EngineRuntimeCapabilities;
  modelsCount?: number;
  managedState?: ManagedServerState;
  error?: string;
}

export interface DaemonStatusSnapshot {
  daemonVersion: string;
  nodeVersion: string;
  platform: NodeJS.Platform;
  protocolVersion: number;
  dataDir: string;
  configPath: string;
  configExists: boolean;
  daemonId: string;
  daemonName: string;
  channelId: string;
  wsListen: {
    host: string;
    port: number;
    wsPath: string;
  };
  lanEndpoints: Array<{ url: string; interfaceName: string; isVirtual: boolean }>;
  relay: {
    enabled: boolean;
    status: RelayUplinkStatus;
    detail?: string;
    baseUrl?: string;
    clientUrl?: string;
    activeClients: number;
  };
  capabilities: BackendCapabilitiesSnapshot;
  connectors: ConnectorManifestV1[];
  engines: EngineVerificationEntry[];
  presets: readonly AcpEnginePresetDefinition[];
  connectedClients: ConnectedClientInfo[];
  pairedClients: PairedClientRecord[];
  config: PublicDaemonHostConfig;
  orcaPairing?: Record<string, unknown>;
  managedServers: Record<ManagedServerKind, ManagedServerStatus>;
  discovery?: LocalDiscoveryReport;
}

export interface DaemonHubOptions {
  dataDir: string;
  wsHost: string;
  wsPort: number;
  initialConfig: DaemonHostConfig;
  cliSecrets?: { relayToken?: string; paseoPassword?: string; opencodePassword?: string; qwenToken?: string };
  env?: NodeJS.ProcessEnv;
  daemonVersion?: string;
  backendFactory?: (params: CreateBackendParams) => Promise<KiteonSessionBackend>;
  orcaBridgeLoader?: () => Promise<OrcaBridgeModuleLike>;
  fetchLocalOrcaPairingOffer?: (deps: {
    parseOrcaPairingInput: (rawInput: string, options?: { allowInsecureRemote?: boolean }) => unknown;
  }) => Promise<LocalOrcaPairingOffer>;
  managedServerOptions?: Omit<ManagedServerSupervisorOptions, "env" | "logHub">;
  onStateChange?: () => void;
  onRequestQuit?: () => void;
}

function readOrcaPairingSecretsAndHash(dataDir: string): { hash: string; secrets: string[] } {
  const fp = path.join(dataDir, "orca-pairing.json");
  if (!fs.existsSync(fp)) return { hash: "", secrets: [] };
  try {
    const raw = fs.readFileSync(fp);
    const hash = crypto.createHash("sha256").update(raw).digest("hex");
    const parsed = JSON.parse(raw.toString("utf8")) as Record<string, unknown>;
    const secrets: string[] = [];
    for (const key of ["deviceToken", "deviceEd25519PrivateKeyB64", "relayInviteToken"]) {
      const val = parsed?.[key];
      if (typeof val === "string" && val.trim().length > 0) {
        secrets.push(val.trim());
      }
    }
    return { hash, secrets };
  } catch {
    return { hash: "", secrets: [] };
  }
}

function backendConfigSignature(
  config: DaemonHostConfig,
  secrets: EffectiveSecrets,
  env: NodeJS.ProcessEnv,
  orcaPairingHash = "",
): string {
  const enabled = config.enabledBackends;
  const hasPaseo = enabled.includes("paseo");
  const hasOpenCode = enabled.includes("opencode");
  const hasQwen = enabled.includes("qwen");
  const hasOrca = enabled.includes("orca");
  const hasAcp = enabled.includes("acp");
  const externalBridges = (config.externalBridges ?? [])
    .filter((ext) => ext.enabled)
    .map((ext) => ({
      ...ext,
      secretValue: ext.secretEnvVar ? env[ext.secretEnvVar]?.trim() ?? "" : "",
    }));
  return JSON.stringify({
    backend: config.backend,
    enabledBackends: enabled,
    externalBridges,
    paseo: hasPaseo
      ? {
          url: config.paseo.url,
          allowInsecureRemote: config.paseo.allowInsecureRemote,
          password: secrets.paseoPassword ?? "",
        }
      : null,
    opencode: hasOpenCode
      ? {
          url: config.opencode.url,
          username: config.opencode.username ?? "",
          allowInsecureRemote: config.opencode.allowInsecureRemote,
          managed: Boolean(config.opencode.managed),
          password: secrets.opencodePassword ?? "",
        }
      : null,
    qwen: hasQwen
      ? {
          url: config.qwen.url,
          allowInsecureRemote: config.qwen.allowInsecureRemote,
          managed: Boolean(config.qwen.managed),
          token: secrets.qwenToken ?? "",
        }
      : null,
    orca: hasOrca
      ? {
          url: config.orca.url ?? "",
          allowInsecureRemote: config.orca.allowInsecureRemote,
          pairingHash: orcaPairingHash,
        }
      : null,
    acp: hasAcp
      ? {
          agyCommand: config.acp.agyCommand,
          enableAgy: config.acp.enableAgy,
          enableZcode: config.acp.enableZcode,
          zcodeAcpBin: config.acp.zcodeAcpBin ?? "",
          zcodeCli: config.acp.zcodeCli ?? "",
          zcodeBuiltinConfig: config.acp.zcodeBuiltinConfig ?? "",
          customEngines: config.acp.customEngines,
          defaultEngineId: config.acp.defaultEngineId ?? "",
        }
      : null,
  });
}

function relayConfigSignature(config: DaemonHostConfig, secrets: EffectiveSecrets): string {
  return JSON.stringify({
    enabled: config.relay.enabled,
    baseUrl: config.relay.baseUrl ?? "",
    token: secrets.relayToken ?? "",
  });
}

/**
 * Top-level Desktop Daemon Hub coordinator owning the persistent
 * `DaemonIdentityHost`, hot-swappable `SwitchableSessionBackend`, E2EE LAN
 * WebSocket server, outbound Blind Relay uplink, persisted `0o600` config,
 * local engine discovery, and auto-redacted diagnostic log hub.
 */
export class DaemonHub {
  readonly dataDir: string;
  readonly identityHost: DaemonIdentityHost;
  readonly sharedJournal: EventJournal;
  readonly logHub: DaemonLogHub;
  readonly managedServers: ManagedServerSupervisor;
  readonly daemonVersion: string;

  private readonly wsHost: string;
  private readonly wsPort: number;
  private readonly cliSecrets: { relayToken?: string; paseoPassword?: string; opencodePassword?: string; qwenToken?: string };
  private readonly env: NodeJS.ProcessEnv;
  private readonly backendFactory: (params: CreateBackendParams) => Promise<KiteonSessionBackend>;
  private readonly orcaBridgeLoader: () => Promise<OrcaBridgeModuleLike>;
  private readonly localOrcaPairingFetcher: (deps: {
    parseOrcaPairingInput: (rawInput: string, options?: { allowInsecureRemote?: boolean }) => unknown;
  }) => Promise<LocalOrcaPairingOffer>;
  private readonly onStateChange?: () => void;
  private readonly onRequestQuit?: () => void;

  private config: DaemonHostConfig;
  private switchable: SwitchableSessionBackend | null = null;
  private wsServer: KiteonWsServer | null = null;
  private wsAddr: { host: string; port: number; wsPath: string } | null = null;
  private relayUplink: RelayUplinkClient | null = null;
  private relayStatus: RelayUplinkStatus = "stopped";
  private relayDetail: string | undefined;
  private latestDiscovery: LocalDiscoveryReport | undefined;
  private lastConfigDiskHash: string | null = null;
  private lastFailedConfigDiskHash: string | null = null;
  private activeOrcaPairingHash = "";
  private configQueue: Promise<unknown> = Promise.resolve();
  private started = false;
  private shuttingDown = false;

  constructor(options: DaemonHubOptions) {
    this.dataDir = options.dataDir;
    this.wsHost = options.wsHost;
    this.wsPort = options.wsPort;
    this.config = structuredClone(options.initialConfig);
    this.cliSecrets = { ...(options.cliSecrets ?? {}) };
    this.env = options.env ?? process.env;
    this.daemonVersion = options.daemonVersion ?? "1.0.2";
    this.backendFactory = options.backendFactory ?? createBackendFromHostConfig;
    this.orcaBridgeLoader = options.orcaBridgeLoader ?? loadOrcaBridgeModule;
    this.localOrcaPairingFetcher =
      options.fetchLocalOrcaPairingOffer ??
      ((deps) => fetchLocalOrcaPairingOffer({ ...deps, env: this.env }));
    this.onStateChange = options.onStateChange;
    this.onRequestQuit = options.onRequestQuit;
    this.identityHost = new DaemonIdentityHost(this.dataDir, this.config.daemonName);
    if (this.identityHost.identityStore.daemonName !== this.config.daemonName) {
      this.identityHost.identityStore.setDaemonName(this.config.daemonName);
    }
    this.sharedJournal = new EventJournal(this.dataDir);
    this.logHub = new DaemonLogHub();
    this.managedServers = new ManagedServerSupervisor({
      dataDir: this.dataDir,
      env: this.env,
      logHub: this.logHub,
      ...(options.managedServerOptions ?? {}),
    });
    this.activeOrcaPairingHash = readOrcaPairingSecretsAndHash(this.dataDir).hash;
    this.syncRedactedSecrets();
    this.lastConfigDiskHash = this.readConfigDiskHash();
  }

  private readConfigDiskHash(): string | null {
    const fp = configFilePath(this.dataDir);
    try {
      if (!fs.existsSync(fp)) return null;
      const buf = fs.readFileSync(fp);
      return crypto.createHash("sha256").update(buf).digest("hex");
    } catch {
      return null;
    }
  }

  get currentConfig(): DaemonHostConfig {
    return structuredClone(this.config);
  }

  get sessionBackend(): SwitchableSessionBackend {
    if (!this.switchable) {
      throw new Error("DaemonHub has not been started yet");
    }
    return this.switchable;
  }

  get server(): KiteonWsServer {
    if (!this.wsServer) {
      throw new Error("DaemonHub has not been started yet");
    }
    return this.wsServer;
  }

  get addressInfo(): { host: string; port: number; wsPath: string } {
    if (!this.wsAddr) {
      throw new Error("DaemonHub WS server is not listening");
    }
    return { ...this.wsAddr };
  }

  get channelId(): string {
    return computeRelayChannelId(this.identityHost.identityStore.identityKeyPair.publicKey);
  }

  get relayClientUrl(): string | undefined {
    return this.relayUplink?.clientUrl;
  }

  get currentRelayStatus(): RelayUplinkStatus {
    return this.relayStatus;
  }

  private getEffectiveSecrets(cfg: DaemonHostConfig = this.config): EffectiveSecrets {
    return resolveEffectiveSecrets(cfg, this.cliSecrets, this.env);
  }

  private syncRedactedSecrets(): void {
    const secrets = this.getEffectiveSecrets();
    const orcaSecrets = readOrcaPairingSecretsAndHash(this.dataDir).secrets;
    this.logHub.setRedactedSecrets([
      secrets.relayToken,
      secrets.paseoPassword,
      secrets.opencodePassword,
      secrets.qwenToken,
      this.config.relay.accessToken,
      this.config.paseo.password,
      this.config.opencode.password,
      this.config.qwen.token,
      this.cliSecrets.relayToken,
      this.cliSecrets.paseoPassword,
      this.cliSecrets.opencodePassword,
      this.cliSecrets.qwenToken,
      this.env.KITEON_RELAY_TOKEN,
      this.env.PASEO_PASSWORD,
      this.env.OPENCODE_SERVER_PASSWORD,
      this.env.QWEN_SERVER_TOKEN,
      ...resolveExternalBridgeSecrets(this.config, this.env),
      ...orcaSecrets,
    ]);
  }

  async start(): Promise<{ host: string; port: number; wsPath: string }> {
    if (this.shuttingDown) {
      throw new Error("DaemonHub is shutting down");
    }
    if (this.started && this.wsAddr) {
      return this.addressInfo;
    }
    const secrets = this.getEffectiveSecrets();
    await this.managedServers.reconcile(this.config, secrets);
    if (this.shuttingDown) {
      await this.managedServers.stopAll().catch(() => undefined);
      throw new Error("DaemonHub is shutting down");
    }
    let initialBackend: KiteonSessionBackend;
    try {
      initialBackend = await this.backendFactory({
        dataDir: this.dataDir,
        config: this.config,
        secrets,
        identityHost: this.identityHost,
        journal: this.sharedJournal,
        env: this.env,
        onLog: (level, msg) => this.logHub.log(level, "backend", msg),
      });
    } catch (err) {
      await this.managedServers.stopAll().catch(() => undefined);
      throw err;
    }
    if (this.shuttingDown) {
      await initialBackend.shutdown().catch(() => undefined);
      await this.managedServers.stopAll().catch(() => undefined);
      throw new Error("DaemonHub is shutting down");
    }
    this.switchable = new SwitchableSessionBackend(this.identityHost, initialBackend);
    this.wsServer = new KiteonWsServer(this.switchable, { host: this.wsHost, port: this.wsPort });
    try {
      this.wsAddr = await this.wsServer.start();
    } catch (err) {
      await initialBackend.shutdown().catch(() => undefined);
      await this.managedServers.stopAll().catch(() => undefined);
      this.switchable = null;
      this.wsServer = null;
      throw err;
    }
    if (this.shuttingDown) {
      const srv = this.wsServer;
      const sw = this.switchable;
      this.wsServer = null;
      this.switchable = null;
      this.wsAddr = null;
      await srv.close().catch(() => undefined);
      await sw.shutdown().catch(() => undefined);
      await this.managedServers.stopAll().catch(() => undefined);
      throw new Error("DaemonHub is shutting down");
    }

    this.started = true;
    this.logHub.info(
      "daemon",
      `Listening on ${this.wsAddr.host}:${this.wsAddr.port}${this.wsAddr.wsPath} (backends=${this.config.enabledBackends.join("+")}, daemonId=${this.identityHost.identityStore.daemonId})`,
    );
    await this.reconcileRelayUplink();
    this.notifyStateChange();
    return this.addressInfo;
  }

  getLanEndpoints(): Array<{ url: string; interfaceName: string; isVirtual: boolean }> {
    if (this.config.network.explicitUrl) {
      return [{ url: this.config.network.explicitUrl, interfaceName: "custom", isVirtual: false }];
    }
    return this.server.getLanWsEndpoints();
  }

  issuePairingOffer(options?: { interfaceUrl?: string; ttlSeconds?: number }): PairingOfferSnapshot {
    const ttlSeconds =
      options?.ttlSeconds !== undefined &&
      Number.isInteger(options.ttlSeconds) &&
      options.ttlSeconds >= 30 &&
      options.ttlSeconds <= 3600
        ? options.ttlSeconds
        : this.config.network.ttlSeconds;

    const endpoints = this.getLanEndpoints();
    const selected =
      (options?.interfaceUrl
        ? endpoints.find((e) => e.url === options.interfaceUrl)
        : undefined) ?? endpoints[0]!;
    const pairing = this.identityHost.issuePairingToken(ttlSeconds * 1000);
    // Register raw single-use token for automatic log scrubbing
    this.logHub.addRedactedSecret(pairing.token);

    const relayUrl = this.relayUplink?.clientUrl;
    const uri = pairing.buildUri(selected.url, relayUrl);
    const svg = renderPairingQrSvg(uri);
    this.logHub.info(
      "security",
      `Issued single-use pairing code (valid ${ttlSeconds}s, iface=${selected.interfaceName}${relayUrl ? ", +relay" : ""})`,
    );
    return {
      uri,
      wsUrl: selected.url,
      interfaceName: selected.interfaceName,
      ...(relayUrl ? { relayUrl } : {}),
      expiresAt: pairing.expiresAt,
      ttlSeconds,
      svg,
    };
  }

  revokePairedClient(clientIdentityPub: string): { revoked: boolean; disconnectedCount: number } {
    const trimmed = clientIdentityPub.trim();
    if (!trimmed) {
      throw new Error("clientIdentityPub is required");
    }
    const canonicalPub = toBase64Url(fromBase64Url(trimmed, KEY_BYTES));
    const revoked = this.identityHost.identityStore.revokePairedClient(canonicalPub);
    const disconnectedCount = this.wsServer
      ? this.wsServer.sessionRouter.disconnectClientByIdentityPub(canonicalPub, "Device revoked by host")
      : 0;
    if (revoked || disconnectedCount > 0) {
      this.logHub.warn(
        "security",
        `Revoked paired device (${canonicalPub.slice(0, 12)}…; disconnected ${disconnectedCount} active session(s))`,
      );
      this.notifyStateChange();
    }
    return { revoked, disconnectedCount };
  }

  async discoverLocal(options?: { skipNetworkProbe?: boolean }): Promise<LocalDiscoveryReport> {
    const report = await discoverLocalHostsAndEngines(this.config, {
      env: this.env,
      skipNetworkProbe: options?.skipNetworkProbe,
      dataDir: this.dataDir,
    });
    this.latestDiscovery = report;
    return report;
  }

  getOrcaPairingStatus(): Record<string, unknown> {
    if (!hasValidOrcaPairingFile(this.dataDir)) return { paired: false };
    const fp = path.join(this.dataDir, "orca-pairing.json");
    try {
      const parsed = JSON.parse(fs.readFileSync(fp, "utf8")) as Record<string, unknown>;
      return {
        paired: true,
        ...(typeof parsed.authKind === "string" ? { authKind: parsed.authKind } : {}),
        ...(typeof parsed.endpoint === "string" ? { endpoint: parsed.endpoint } : {}),
        ...(typeof parsed.endpointKind === "string" ? { endpointKind: parsed.endpointKind } : {}),
        ...(typeof parsed.hostKeyFingerprint === "string"
          ? { hostKeyFingerprint: parsed.hostKeyFingerprint }
          : {}),
        ...(typeof parsed.scope === "string" ? { scope: parsed.scope } : {}),
        hasRelay: parsed.hasRelay === true,
        ...(typeof parsed.installationId === "string"
          ? { installationIdPrefix: parsed.installationId.slice(0, 8) }
          : {}),
        ...(typeof parsed.deviceId === "string" ? { deviceId: parsed.deviceId } : {}),
        ...(typeof parsed.preferredCipher === "string"
          ? { preferredCipher: parsed.preferredCipher }
          : {}),
        ...(typeof parsed.pairedAt === "number" ? { pairedAt: parsed.pairedAt } : {}),
        ...(typeof parsed.updatedAt === "number" ? { updatedAt: parsed.updatedAt } : {}),
      };
    } catch {
      return { paired: false };
    }
  }

  async loadOrcaModule(): Promise<OrcaBridgeModuleLike> {
    return this.orcaBridgeLoader();
  }

  async fetchLocalOrcaOffer(
    parseOrcaPairingInput: (rawInput: string, options?: { allowInsecureRemote?: boolean }) => unknown,
  ): Promise<LocalOrcaPairingOffer> {
    return this.localOrcaPairingFetcher({ parseOrcaPairingInput });
  }

  private restoreOrcaPairingAtomic(pairingPath: string, prevRaw: Buffer | null): void {
    if (prevRaw !== null) {
      const tmpPath = `${pairingPath}.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`;
      try {
        fs.writeFileSync(tmpPath, prevRaw, { mode: 0o600 });
        fs.renameSync(tmpPath, pairingPath);
      } catch (err) {
        try {
          if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
        } catch { /* ignore cleanup error */ }
        throw err;
      }
    } else if (fs.existsSync(pairingPath)) {
      fs.unlinkSync(pairingPath);
    }
  }

  async confirmOrcaPairingSerialized(
    parsed: unknown,
    options: { allowInsecureRemote: boolean; deviceLabel?: string; enabledBackendsMode?: "merge" | "replace" },
  ): Promise<{ pairing: Record<string, unknown>; config: PublicDaemonHostConfig }> {
    const run = this.configQueue.then(async () => {
      const mod = await this.orcaBridgeLoader();
      const pairingPath = path.join(this.dataDir, "orca-pairing.json");
      const prevRaw = fs.existsSync(pairingPath) ? fs.readFileSync(pairingPath) : null;
      const nextCreds = await mod.runOrcaPairingHandshake(parsed, {
        allowInsecureRemote: options.allowInsecureRemote,
        timeoutMs: 10_000,
      });
      for (const secret of mod.extractOrcaSecrets(nextCreds)) {
        this.logHub.addRedactedSecret(secret);
      }
      mod.saveOrcaPairingCredentials(this.dataDir, nextCreds);
      try {
        const nextEnabled =
          options.enabledBackendsMode === "replace"
            ? (["orca"] as const)
            : this.config.enabledBackends.includes("orca")
              ? [...this.config.enabledBackends]
              : [...this.config.enabledBackends, "orca" as const];
        const credsRec = nextCreds as { endpoint?: string; endpointKind?: string; relayUrl?: string };
        let needsInsecureRemote = credsRec.endpointKind === "lan";
        if (!needsInsecureRemote && typeof credsRec.relayUrl === "string" && credsRec.relayUrl) {
          try {
            const parsedRelay = new URL(credsRec.relayUrl);
            needsInsecureRemote =
              (parsedRelay.protocol === "http:" || parsedRelay.protocol === "ws:") &&
              !isLoopbackHostname(parsedRelay.hostname);
          } catch { /* ignore invalid relayUrl */ }
        }
        const nextConfig = applyHostConfigPatch(this.config, {
          ...(options.enabledBackendsMode === "replace" ? { backend: "orca" as const } : {}),
          enabledBackends: [...nextEnabled],
          orca: {
            url: credsRec.endpoint ?? null,
            allowInsecureRemote: needsInsecureRemote && options.allowInsecureRemote,
          },
        });
        const applied = await this.applyNormalizedConfigInner(nextConfig, { skipSaveToDisk: false });
        return {
          pairing: mod.toPublicOrcaPairingStatus(nextCreds),
          config: applied.config,
        };
      } catch (err) {
        this.restoreOrcaPairingAtomic(pairingPath, prevRaw);
        this.syncRedactedSecrets();
        throw err;
      }
    });
    this.configQueue = run.catch(() => undefined);
    return run;
  }

  async unpairOrcaSerialized(options: {
    fallbackToAcp?: boolean;
  }): Promise<{ unpaired: boolean; pairing: Record<string, unknown>; config: PublicDaemonHostConfig }> {
    const run = this.configQueue.then(async () => {
      const pairingPath = path.join(this.dataDir, "orca-pairing.json");
      const prevRaw = fs.existsSync(pairingPath) ? fs.readFileSync(pairingPath) : null;
      const removePairingFile = () => {
        if (fs.existsSync(pairingPath)) {
          fs.unlinkSync(pairingPath);
          return true;
        }
        return false;
      };
      const enabled = this.config.enabledBackends;
      const isOnlyOrca = enabled.length === 1 && enabled[0] === "orca";
      let nextConfig: DaemonHostConfig;
      if (isOnlyOrca && options.fallbackToAcp) {
        nextConfig = applyHostConfigPatch(this.config, {
          backend: "acp",
          enabledBackends: ["acp"],
          orca: { url: null, allowInsecureRemote: false },
        });
      } else if (isOnlyOrca) {
        removePairingFile();
        nextConfig = applyHostConfigPatch(this.config, {
          orca: { url: null, allowInsecureRemote: false },
        });
      } else {
        const remaining = enabled.filter((k) => k !== "orca");
        nextConfig = applyHostConfigPatch(this.config, {
          enabledBackends: remaining,
          backend: this.config.backend === "orca" ? remaining[0]! : this.config.backend,
          orca: { url: null, allowInsecureRemote: false },
        });
      }
      try {
        const applied = await this.applyNormalizedConfigInner(nextConfig, { skipSaveToDisk: false });
        const removedNow = removePairingFile();
        const unpaired = isOnlyOrca && !options.fallbackToAcp ? prevRaw !== null : removedNow;
        this.activeOrcaPairingHash = readOrcaPairingSecretsAndHash(this.dataDir).hash;
        this.syncRedactedSecrets();
        return {
          unpaired,
          pairing: { paired: false },
          config: applied.config,
        };
      } catch (err) {
        if (isOnlyOrca && !options.fallbackToAcp) {
          this.restoreOrcaPairingAtomic(pairingPath, prevRaw);
        }
        this.syncRedactedSecrets();
        throw err;
      }
    });
    this.configQueue = run.catch(() => undefined);
    return run;
  }

  async probeActiveBackend(): Promise<{ engines: EngineDescriptor[]; defaultEngineId: string }> {
    const res = this.config.enabledBackends.includes("acp")
      ? await this.sessionBackend.probeEngineModels({ force: true })
      : await this.sessionBackend.listEngines();
    const summary = res.engines.map((e) => `${e.id}:${e.models?.length ?? 0}`).join(", ");
    this.logHub.info("backend", `Backend probe complete (${summary || "no engines"})`);
    return res;
  }

  /**
   * Live handshake self-check across every configured connector & ACP engine
   * (powers Step 2 of the Guided Pairing Wizard).
   */
  async probeAllConfigured(): Promise<LiveHandshakeProbeItem[]> {
    const results: LiveHandshakeProbeItem[] = [];
    const secrets = this.getEffectiveSecrets();
    const caps = await this.sessionBackend.getCapabilities();
    const connectorMap = new Map((caps.connectors ?? []).map((c) => [c.connectorId, c]));
    const discovery = await this.discoverLocal();

    const probeHttpBridge = (
      kind: "opencode" | "qwen",
      displayName: string,
      baseUrl: string,
      healthPath: string,
      headers: Record<string, string>,
      allowInsecureRemote: boolean,
    ): Promise<LiveHandshakeProbeItem> => {
      const managedStatus = this.managedServers.getStatus(kind, baseUrl);
      return probeHttpBridgeEndpoint({
        kind,
        displayName,
        baseUrl,
        healthPath,
        headers,
        allowInsecureRemote,
        managedState: managedStatus.state,
        managedError: managedStatus.error,
        redactText: (text) => this.logHub.redactText(text),
      });
    };

    if (this.config.enabledBackends.includes("paseo")) {
      const conn = connectorMap.get("paseo");
      const ok = conn ? conn.status === "online" : discovery.paseo.reachable;
      results.push({
        id: "paseo",
        name: "Paseo Desktop Bridge",
        kind: "paseo",
        ok,
        latencyMs: discovery.paseo.latencyMs ?? 0,
        verificationTier: "gate0_verified",
        authRequired: false,
        ...(!ok
          ? {
              error: this.logHub.redactText(
                conn?.error || discovery.paseo.detail || "Paseo daemon not reachable",
              ),
            }
          : {}),
      });
    }

    if (this.config.enabledBackends.includes("opencode")) {
      const headers: Record<string, string> = {};
      if (secrets.opencodePassword) {
        const user = this.config.opencode.username?.trim() || "opencode";
        headers.Authorization = `Basic ${Buffer.from(`${user}:${secrets.opencodePassword}`, "utf8").toString("base64")}`;
      }
      results.push(
        await probeHttpBridge(
          "opencode",
          "OpenCode Server Bridge",
          this.config.opencode.url,
          "/global/health",
          headers,
          this.config.opencode.allowInsecureRemote,
        ),
      );
    }

    if (this.config.enabledBackends.includes("qwen")) {
      const headers: Record<string, string> = {};
      if (secrets.qwenToken) {
        headers.Authorization = `Bearer ${secrets.qwenToken}`;
      }
      results.push(
        await probeHttpBridge(
          "qwen",
          "Qwen Code Server Bridge",
          this.config.qwen.url,
          "/health",
          headers,
          this.config.qwen.allowInsecureRemote,
        ),
      );
    }

    if (this.config.enabledBackends.includes("orca")) {
      const conn = connectorMap.get("orca");
      const paired = hasValidOrcaPairingFile(this.dataDir);
      const active = this.sessionBackend.currentBackend;
      const connectorHealthFn = (
        active as unknown as {
          getConnectorConnectionHealth?: (id: string) =>
            | Promise<{ ok: boolean; authRequired?: boolean; latencyMs?: number; error?: string }>
            | { ok: boolean; authRequired?: boolean; latencyMs?: number; error?: string }
            | undefined;
        }
      ).getConnectorConnectionHealth;
      let liveHealth: { ok: boolean; authRequired?: boolean; latencyMs?: number; error?: string } | undefined;
      try {
        if (conn && typeof connectorHealthFn === "function") {
          const maybe = connectorHealthFn.call(active, "orca");
          if (maybe !== undefined) liveHealth = await Promise.resolve(maybe);
        } else if (!conn && active.getConnectionHealth) {
          liveHealth = await Promise.resolve(active.getConnectionHealth());
        }
      } catch (err) {
        liveHealth = { ok: false, authRequired: !paired, error: err instanceof Error ? err.message : String(err) };
      }
      const capOnline = conn
        ? conn.status === "online" && conn.capabilities?.liveDesktopContinuity?.level === "native"
        : caps.backendId === "orca" && caps.capabilities?.liveDesktopContinuity?.level === "native";
      const ok = paired && (liveHealth !== undefined ? liveHealth.ok : capOnline);
      const authRequired = liveHealth?.authRequired ?? !paired;
      results.push({
        id: "orca",
        name: "Orca Desktop Bridge",
        kind: "orca",
        ok,
        latencyMs: liveHealth?.latencyMs ?? 0,
        verificationTier: "contract_verified",
        authRequired,
        ...(!ok
          ? {
              error: this.logHub.redactText(
                liveHealth?.error ||
                  (!paired
                    ? "Orca is not paired yet (paste an orca://pair code in the console)"
                    : conn?.capabilities?.liveDesktopContinuity?.reason || conn?.error || "Orca bridge offline"),
              ),
            }
          : {}),
      });
    }

    if (this.config.enabledBackends.includes("acp")) {
      let built: ReturnType<typeof buildAcpEngineConfigs> = [];
      try {
        built = buildAcpEngineConfigs(this.config);
      } catch (err) {
        results.push({
          id: "acp",
          name: "Native ACP Host",
          kind: "acp",
          ok: false,
          latencyMs: 0,
          verificationTier: "unverified_custom",
          authRequired: false,
          error: this.logHub.redactText(err instanceof Error ? err.message : String(err)),
        });
      }
      const probeCwd = path.join(this.dataDir, "probe-workspace");
      const acpProbes = await Promise.all(
        built.map(async (entry): Promise<LiveHandshakeProbeItem> => {
          const probe = await probeAcpEngineConfig(entry.config, probeCwd, { timeoutMs: 10_000 });
          if (probe.capabilities) {
            this.sharedJournal.upsertEngineCapabilities(entry.config.id, probe.capabilities);
          }
          return {
            id: entry.config.id,
            name: entry.config.name ?? entry.config.id,
            kind: "acp",
            ok: probe.ok,
            latencyMs: probe.latencyMs,
            verificationTier: entry.verification,
            authRequired: probe.authRequired,
            ...(probe.authMethods ? { authMethods: probe.authMethods } : {}),
            ...(probe.capabilities ? { capabilities: probe.capabilities } : {}),
            ...(probe.modelsCount !== undefined ? { modelsCount: probe.modelsCount } : {}),
            ...(probe.error ? { error: this.logHub.redactText(probe.error) } : {}),
          };
        }),
      );
      results.push(...acpProbes);
    }

    for (const ext of (this.config.externalBridges ?? []).filter((item) => item.enabled)) {
      const conn = connectorMap.get(ext.connectorId);
      const ok = conn?.status === "online";
      results.push({
        id: ext.connectorId,
        name: ext.displayName ?? ext.connectorId,
        kind: "external",
        ok,
        latencyMs: 0,
        verificationTier: "unverified_custom",
        authRequired: false,
        ...(!ok
          ? {
              error: this.logHub.redactText(
                conn?.error || `External bridge "${ext.packageName}" is offline`,
              ),
            }
          : {}),
      });
    }

    const okCount = results.filter((r) => r.ok).length;
    this.logHub.info("backend", `Live handshake probe finished (${okCount}/${results.length} passed)`);
    return results;
  }

  async probeRelayHealth(rawRelayBaseUrl?: string): Promise<RelayHealthProbeResult> {
    const candidate = rawRelayBaseUrl ?? this.config.relay.baseUrl;
    const normalizedWs = normalizeRelayBaseUrl(candidate);
    if (!normalizedWs) {
      return {
        ok: false,
        healthUrl: "",
        latencyMs: 0,
        error: "Relay base URL is not configured",
      };
    }

    const parsed = new URL(normalizedWs);
    const httpScheme = parsed.protocol === "wss:" ? "https:" : "http:";
    const basePath = parsed.pathname.replace(/\/+$/, "");
    const healthUrl = `${httpScheme}//${parsed.host}${basePath}/health`;
    const started = Date.now();

    return new Promise<RelayHealthProbeResult>((resolve) => {
      let settled = false;
      const finish = (result: RelayHealthProbeResult) => {
        if (settled) return;
        settled = true;
        clearTimeout(overallTimer);
        resolve(result);
      };

      const transport = httpScheme === "https:" ? https : http;
      const req = transport.request(
        healthUrl,
        {
          method: "GET",
          timeout: 5_000,
          headers: {
            Accept: "application/json",
            "User-Agent": `kiteon-daemon/${this.daemonVersion}`,
          },
        },
        (res) => {
          const chunks: Buffer[] = [];
          let totalBytes = 0;
          const MAX_BYTES = 8 * 1024;
          res.on("data", (chunk: Buffer) => {
            totalBytes += chunk.length;
            if (totalBytes > MAX_BYTES) {
              req.destroy(new Error("Relay health response exceeded 8 KiB limit"));
              return;
            }
            chunks.push(chunk);
          });
          res.on("end", () => {
            const latencyMs = Date.now() - started;
            const statusCode = res.statusCode ?? 0;
            if (statusCode >= 300 && statusCode < 400) {
              finish({
                ok: false,
                healthUrl,
                statusCode,
                latencyMs,
                error: "Relay health check refused HTTP redirect (configure the final canonical wss:// URL)",
              });
              return;
            }
            if (statusCode !== 200) {
              finish({
                ok: false,
                healthUrl,
                statusCode,
                latencyMs,
                error: `Unexpected HTTP status ${statusCode}`,
              });
              return;
            }
            const body = Buffer.concat(chunks).toString("utf8");
            try {
              const json = JSON.parse(body) as Record<string, unknown>;
              if (json.ok === true && json.service === "kiteon-relay") {
                finish({
                  ok: true,
                  healthUrl,
                  statusCode,
                  latencyMs,
                  service: "kiteon-relay",
                  ...(typeof json.v === "number" ? { protocolVersion: json.v } : {}),
                });
                return;
              }
              finish({
                ok: false,
                healthUrl,
                statusCode,
                latencyMs,
                error: "Endpoint did not return Kiteon Blind Relay health signature",
              });
            } catch {
              finish({
                ok: false,
                healthUrl,
                statusCode,
                latencyMs,
                error: "Health endpoint returned non-JSON body",
              });
            }
          });
        },
      );
      const overallTimer = setTimeout(() => {
        req.destroy(new Error("Relay health check timed out after 5s"));
      }, 5_000);
      overallTimer.unref();
      req.on("timeout", () => {
        req.destroy(new Error("Relay health check timed out after 5s"));
      });
      req.on("error", (err) => {
        finish({
          ok: false,
          healthUrl,
          latencyMs: Date.now() - started,
          error: err.message,
        });
      });
      req.end();
    });
  }

  applyConfigAndReload(patch: DaemonHostConfigPatch): Promise<{
    config: PublicDaemonHostConfig;
    backendSwitched: boolean;
    relayReloaded: boolean;
  }> {
    const run = this.configQueue.then(() =>
      this.applyNormalizedConfigInner(applyHostConfigPatch(this.config, patch), { skipSaveToDisk: false }),
    );
    this.configQueue = run.catch(() => undefined);
    return run;
  }

  /**
   * Checks whether `config.json` in `this.dataDir` was externally modified on disk
   * (e.g. by a user's local AI coding agent during onboarding), validates it strictly,
   * hot-reloads connectors/relay while preserving the Ed25519 host identity, and runs
   * a live handshake probe.
   */
  async syncConfigFromDiskIfChanged(options?: { force?: boolean }): Promise<{
    changed: boolean;
    reloaded: boolean;
    backendSwitched?: boolean;
    relayReloaded?: boolean;
    error?: string;
    probeResults?: LiveHandshakeProbeItem[];
    relayProbe?: RelayHealthProbeResult;
  }> {
    const force = options?.force === true;
    const run = this.configQueue.then(async () => {
      if (this.shuttingDown) {
        return { changed: false, reloaded: false };
      }
      const currentHash = this.readConfigDiskHash();
      if (!currentHash || currentHash === this.lastConfigDiskHash) {
        return { changed: false, reloaded: false };
      }
      if (!force && currentHash === this.lastFailedConfigDiskHash) {
        return { changed: false, reloaded: false };
      }
      let loaded: DaemonHostConfig;
      try {
        loaded = loadHostConfig(this.dataDir, this.config.daemonName);
      } catch (err) {
        const msg = this.logHub.redactText(err instanceof Error ? err.message : String(err));
        this.lastFailedConfigDiskHash = currentHash;
        this.logHub.warn("daemon", `External config.json update is invalid; waiting for valid config (${msg})`);
        return { changed: true, reloaded: false, error: msg };
      }
      try {
        const applied = await this.applyNormalizedConfigInner(loaded, { skipSaveToDisk: true });
        this.lastConfigDiskHash = currentHash;
        this.lastFailedConfigDiskHash = null;
        this.logHub.info("daemon", "Hot-reloaded config.json updated externally on disk");
        return {
          changed: true,
          reloaded: true,
          backendSwitched: applied.backendSwitched,
          relayReloaded: applied.relayReloaded,
        };
      } catch (err) {
        const msg = this.logHub.redactText(err instanceof Error ? err.message : String(err));
        this.lastFailedConfigDiskHash = currentHash;
        this.logHub.warn("daemon", `Failed to apply external config.json update (${msg})`);
        return { changed: true, reloaded: false, error: msg };
      }
    });
    this.configQueue = run.catch(() => undefined);
    const res = await run;
    if (res.reloaded) {
      const probeResults = await this.probeAllConfigured().catch(() => []);
      const relayProbe =
        this.config.relay.enabled && this.config.relay.baseUrl
          ? await this.probeRelayHealth().catch((err) => ({
              ok: false,
              healthUrl: this.config.relay.baseUrl ?? "",
              latencyMs: 0,
              error: this.logHub.redactText(err instanceof Error ? err.message : String(err)),
            }))
          : undefined;
      return { ...res, probeResults, ...(relayProbe ? { relayProbe } : {}) };
    }
    return res;
  }

  private async applyNormalizedConfigInner(
    nextConfig: DaemonHostConfig,
    options: { skipSaveToDisk: boolean },
  ): Promise<{
    config: PublicDaemonHostConfig;
    backendSwitched: boolean;
    relayReloaded: boolean;
  }> {
    if (this.shuttingDown) {
      throw new Error("Daemon is shutting down");
    }

    const prevConfig = this.config;
    const prevSecrets = this.getEffectiveSecrets(prevConfig);
    const nextSecrets = this.getEffectiveSecrets(nextConfig);

    // Register newly submitted secrets BEFORE backendFactory or error logging runs so
    // any failed connection log or exception never leaks newly provided credentials.
    if (nextSecrets.relayToken) this.logHub.addRedactedSecret(nextSecrets.relayToken);
    if (nextSecrets.paseoPassword) this.logHub.addRedactedSecret(nextSecrets.paseoPassword);
    if (nextSecrets.opencodePassword) this.logHub.addRedactedSecret(nextSecrets.opencodePassword);
    if (nextSecrets.qwenToken) this.logHub.addRedactedSecret(nextSecrets.qwenToken);
    for (const extSecret of resolveExternalBridgeSecrets(nextConfig, this.env)) {
      this.logHub.addRedactedSecret(extSecret);
    }

    // Pre-validate ACP engine list before mutating anything
    if (nextConfig.enabledBackends.includes("acp")) {
      buildAcpEngineConfigs(nextConfig);
    }

    const nextOrcaPairingHash = readOrcaPairingSecretsAndHash(this.dataDir).hash;
    const needBackendSwap =
      backendConfigSignature(prevConfig, prevSecrets, this.env, this.activeOrcaPairingHash) !==
      backendConfigSignature(nextConfig, nextSecrets, this.env, nextOrcaPairingHash);
    const needRelayReload =
      relayConfigSignature(prevConfig, prevSecrets) !==
      relayConfigSignature(nextConfig, nextSecrets);

    const orcaEndpointChanged =
      prevConfig.orca.url !== nextConfig.orca.url ||
      prevConfig.orca.allowInsecureRemote !== nextConfig.orca.allowInsecureRemote;
    const checkOrcaHealth = async (target: KiteonSessionBackend): Promise<void> => {
      const fn = (target as { getConnectorConnectionHealth?: (id: string) => unknown }).getConnectorConnectionHealth;
      const health = (typeof fn === "function" ? await fn.call(target, "orca") : target.getConnectionHealth ? await target.getConnectionHealth() : undefined) as { ok: boolean; error?: string } | undefined;
      if (health && !health.ok) throw new Error(`Updated Orca endpoint failed health verification: ${health.error ?? "connector offline"}`);
    };

    let nextBackend: KiteonSessionBackend | null = null;
    if (needBackendSwap && this.switchable) {
      this.logHub.info(
        "backend",
        `Switching active connectors (${prevConfig.enabledBackends.join("+")} -> ${nextConfig.enabledBackends.join("+")}) while preserving host identity`,
      );
      try {
        await this.managedServers.reconcile(nextConfig, nextSecrets);
        nextBackend = await this.backendFactory({
          dataDir: this.dataDir, config: nextConfig, secrets: nextSecrets, identityHost: this.identityHost,
          journal: this.sharedJournal, env: this.env, onLog: (level, msg) => this.logHub.log(level, "backend", msg),
        });
        if (orcaEndpointChanged && nextConfig.enabledBackends.includes("orca") && hasValidOrcaPairingFile(this.dataDir)) {
          await checkOrcaHealth(nextBackend);
        }
      } catch (err) {
        if (nextBackend) { await nextBackend.shutdown().catch(() => undefined); nextBackend = null; }
        await this.managedServers.reconcile(prevConfig, prevSecrets).catch(() => undefined);
        throw err;
      }
      if (this.shuttingDown || !this.switchable) {
        await nextBackend.shutdown().catch(() => undefined);
        throw new Error("Daemon is shutting down");
      }
    } else if (orcaEndpointChanged && !nextConfig.enabledBackends.includes("orca") && hasValidOrcaPairingFile(this.dataDir)) {
      const probeBackend = await this.backendFactory({
        dataDir: this.dataDir, config: { ...nextConfig, backend: "orca", enabledBackends: ["orca"] }, secrets: nextSecrets,
        identityHost: this.identityHost, journal: this.sharedJournal, env: this.env, onLog: (level, msg) => this.logHub.log(level, "backend", msg),
      });
      try { await checkOrcaHealth(probeBackend); } finally { await probeBackend.shutdown().catch(() => undefined); }
    }

    // Persist config.json BEFORE swapping live backends so a disk error rolls back
    // cleanly without shutting down the previous healthy backend.
    let savedConfig: DaemonHostConfig = nextConfig;
    if (!options.skipSaveToDisk) {
      try {
        savedConfig = saveHostConfig(this.dataDir, nextConfig);
        this.lastConfigDiskHash = this.readConfigDiskHash();
        this.lastFailedConfigDiskHash = null;
      } catch (saveErr) {
        if (nextBackend) {
          await nextBackend.shutdown().catch(() => undefined);
        }
        if (needBackendSwap) {
          await this.managedServers.reconcile(prevConfig, prevSecrets).catch(() => undefined);
        }
        throw saveErr;
      }
    }

    let backendSwitched = false;
    if (nextBackend && this.switchable) {
      const oldBackend = this.switchable.replaceBackend(nextBackend);
      backendSwitched = true;
      // Gracefully bounce connected clients with 1012 (Service Restart) so they
      // automatically reconnect with pinned identity & zero re-pairing.
      this.wsServer?.sessionRouter.closeAll(1012, "Backend switched; reconnecting");
      await oldBackend.shutdown().catch((err) => {
        this.logHub.warn(
          "backend",
          `Previous backend shutdown warning: ${err instanceof Error ? err.message : String(err)}`,
        );
      });
      this.logHub.info(
        "backend",
        `Active connectors updated to ${savedConfig.enabledBackends.join("+")} (paired devices preserved; zero re-pairing required)`,
      );
    }

    if (savedConfig.daemonName !== this.identityHost.identityStore.daemonName) {
      this.identityHost.identityStore.setDaemonName(savedConfig.daemonName);
    }

    this.config = savedConfig;
    this.activeOrcaPairingHash = nextOrcaPairingHash;
    this.syncRedactedSecrets();

    let relayReloaded = false;
    if (needRelayReload) {
      await this.reconcileRelayUplink();
      relayReloaded = true;
    }

    this.notifyStateChange();
    return {
      config: toPublicHostConfig(this.config, this.cliSecrets, this.env),
      backendSwitched,
      relayReloaded,
    };
  }

  private async reconcileRelayUplink(): Promise<void> {
    if (this.relayUplink) {
      const old = this.relayUplink;
      this.relayUplink = null;
      await old.stop().catch(() => undefined);
    }

    if (this.shuttingDown || !this.config.relay.enabled || !this.config.relay.baseUrl) {
      this.relayStatus = "stopped";
      this.relayDetail = undefined;
      return;
    }

    if (!this.switchable || !this.wsServer) {
      return;
    }

    const secrets = this.getEffectiveSecrets();
    const uplink = new RelayUplinkClient({
      core: this.switchable,
      router: this.wsServer.sessionRouter,
      relayBaseUrl: this.config.relay.baseUrl,
      accessToken: secrets.relayToken,
      onStatusChange: (status, detail) => {
        if (this.relayUplink !== uplink) return;
        this.relayStatus = status;
        this.relayDetail = detail;
        if (status === "connected") {
          this.logHub.info("relay", `Blind Relay connected (${uplink.clientUrl})`);
        } else if (status === "auth_failed") {
          this.logHub.error(
            "relay",
            `Blind Relay auth failed (${detail ?? "check relay token / KITEON_RELAY_TOKEN"})`,
          );
        } else if (status === "reconnecting") {
          this.logHub.warn("relay", `Blind Relay reconnecting (${detail ?? ""})`);
        }
        this.notifyStateChange();
      },
    });
    this.relayUplink = uplink;
    this.relayStatus = "connecting";
    this.relayDetail = undefined;
    uplink.start();
    this.logHub.info("relay", `Blind Relay uplink started (channelId=${uplink.channelId})`);
  }

  async getStatusSnapshot(): Promise<DaemonStatusSnapshot> {
    const capabilities = await this.sessionBackend.getCapabilities();
    let listedEngines: EngineDescriptor[] = [];
    try {
      const res = await this.sessionBackend.listEngines();
      listedEngines = res.engines;
    } catch {
      listedEngines = [];
    }

    const builtMetaById = new Map<string, { verification: "gate0_verified" | "unverified_custom"; source: "builtin" | "preset" | "custom" }>();
    if (this.config.enabledBackends.includes("acp")) {
      try {
        for (const item of buildAcpEngineConfigs(this.config)) {
          builtMetaById.set(item.config.id, {
            verification: item.verification,
            source: item.source,
          });
        }
      } catch {
        // ignore
      }
    }

    const engines: EngineVerificationEntry[] = listedEngines.map((eng) => {
      const origin = eng.connectorId ?? this.config.backend;
      if (origin === "paseo") {
        return {
          id: eng.id,
          name: eng.connectorName ? `${eng.name} (${eng.connectorName})` : eng.name,
          verification: "gate0_verified",
          source: "bridge",
          modelsCount: eng.models?.length ?? 0,
        };
      }
      if (origin === "opencode" || origin === "qwen" || origin === "orca") {
        return {
          id: eng.id,
          name: eng.connectorName ? `${eng.name} (${eng.connectorName})` : eng.name,
          verification: "contract_verified",
          source: "bridge",
          modelsCount: eng.models?.length ?? 0,
        };
      }
      if (origin !== "acp") {
        return {
          id: eng.id,
          name: eng.connectorName ? `${eng.name} (${eng.connectorName})` : eng.name,
          verification: "unverified_custom",
          source: "bridge",
          modelsCount: eng.models?.length ?? 0,
        };
      }
      const rawId = eng.connectorId && eng.id.startsWith(`${eng.connectorId}::`)
        ? eng.id.slice(eng.connectorId.length + 2)
        : eng.id;
      const meta = builtMetaById.get(rawId);
      return {
        id: eng.id,
        name: eng.connectorName ? `${eng.name} (${eng.connectorName})` : eng.name,
        verification: meta?.verification ?? (rawId === "agy" || rawId === "zcode" ? "gate0_verified" : "unverified_custom"),
        source: meta?.source ?? "custom",
        modelsCount: eng.models?.length ?? 0,
        ...(eng.capabilities ? { capabilities: eng.capabilities } : {}),
      };
    });

    const orcaPairing = this.getOrcaPairingStatus();
    const discovery = this.latestDiscovery
      ? {
          ...this.latestDiscovery,
          orca: {
            ...this.latestDiscovery.orca,
            paired: Boolean(orcaPairing.paired),
          },
        }
      : undefined;

    return {
      daemonVersion: this.daemonVersion,
      nodeVersion: process.version,
      platform: process.platform,
      protocolVersion: PROTOCOL_VERSION,
      dataDir: this.dataDir,
      configPath: configFilePath(this.dataDir),
      configExists: fs.existsSync(configFilePath(this.dataDir)),
      daemonId: this.identityHost.identityStore.daemonId,
      daemonName: this.identityHost.identityStore.daemonName,
      channelId: this.channelId,
      wsListen: this.addressInfo,
      lanEndpoints: this.getLanEndpoints(),
      relay: {
        enabled: this.config.relay.enabled,
        status: this.relayStatus,
        ...(this.relayDetail ? { detail: this.relayDetail } : {}),
        ...(this.config.relay.baseUrl ? { baseUrl: this.config.relay.baseUrl } : {}),
        ...(this.relayUplink ? { clientUrl: this.relayUplink.clientUrl } : {}),
        activeClients: this.relayUplink?.activeClientCount ?? 0,
      },
      capabilities,
      connectors: listConnectorManifests(this.config),
      engines,
      presets: ACP_ENGINE_PRESETS,
      connectedClients: this.wsServer ? this.wsServer.sessionRouter.listConnectedClients() : [],
      pairedClients: this.identityHost.identityStore.listPairedClients(),
      config: toPublicHostConfig(this.config, this.cliSecrets, this.env),
      orcaPairing,
      managedServers: this.managedServers.getAllStatuses(this.config),
      ...(discovery ? { discovery } : {}),
    };
  }

  listLogs(options?: { limit?: number; level?: DaemonLogLevel }): DaemonLogEntry[] {
    return this.logHub.list(options);
  }

  requestQuit(): void {
    this.onRequestQuit?.();
  }

  private notifyStateChange(): void {
    try {
      this.onStateChange?.();
    } catch {
      // ignore listener errors
    }
  }

  async shutdown(): Promise<void> {
    if (this.shuttingDown) return;
    this.shuttingDown = true;
    this.logHub.info("daemon", "Shutting down Kiteon Daemon...");
    if (this.relayUplink) {
      const uplink = this.relayUplink;
      this.relayUplink = null;
      await uplink.stop().catch(() => undefined);
    }
    this.relayStatus = "stopped";
    if (this.wsServer) {
      const srv = this.wsServer;
      this.wsServer = null;
      await srv.close().catch(() => undefined);
    }
    if (this.switchable) {
      const sw = this.switchable;
      this.switchable = null;
      await sw.shutdown().catch(() => undefined);
    }
    this.sharedJournal.close();
    await this.managedServers.stopAll().catch(() => undefined);
  }
}
