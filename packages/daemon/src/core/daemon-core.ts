import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {
  buildPairingUri,
  computePairingTokenId,
  ConfigOption,
  ConfigOptionValue,
  DaemonMessage,
  DiffContent,
  EngineDescriptor,
  EngineSegment,
  EventRecord,
  normalizeAgentPath,
  PendingPermission,
  PermissionOption,
  PromptAttachmentSummary,
  PromptImageAttachment,
  PROTOCOL_VERSION,
  randomBytes,
  SessionConfigSnapshot,
  SlashCommandInfo,
  ThreadEventKind,
  ThreadSummary,
  timingSafeEqualBytes,
  toBase64Url,
  toHostOsPath,
  verifyPairingProof,
} from "@kiteon/protocol";
import { AcpClient, AcpEngineConfig, AcpPermissionOutcome, JsonRpcNotification } from "../acp/acp-client.js";
import { EventJournal, IdentityAndTrustStore } from "../store/event-journal.js";
import { buildHandoffContext } from "./handoff.js";

export interface ClientSubscriber {
  clientId: string;
  send(msg: DaemonMessage): void;
}

interface PendingPermissionEntry {
  info: PendingPermission;
  resolve: (outcome: AcpPermissionOutcome) => void;
}

interface ThreadRuntime {
  threadId: string;
  segmentId: string;
  engineId: string;
  engineSessionId: string;
  client: AcpClient;
  inFlightTurn: boolean;
  detached?: boolean;
  pendingPermissions: Map<string, PendingPermissionEntry>;
  config: SessionConfigSnapshot;
}

export interface IssuedPairingToken {
  token: string;
  tokenId: string;
  expiresAt: number;
  buildUri(wsUrl: string, relayUrl?: string): string;
}

export interface DaemonCoreOptions {
  dataDir: string;
  daemonName?: string;
  engines?: AcpEngineConfig[];
  defaultEngineId?: string;
}

export const DEFAULT_AGY_ENGINE: AcpEngineConfig = {
  id: "agy",
  name: "Antigravity (agy)",
  command: "agy",
  args: ["acp", "--stdio", "--disable-telemetry"],
};

export class DaemonCore {
  readonly identityStore: IdentityAndTrustStore;
  readonly journal: EventJournal;
  private readonly dataDir: string;
  private readonly engines = new Map<string, AcpEngineConfig>();
  private readonly defaultEngineId: string;
  private readonly runtimes = new Map<string, ThreadRuntime>();
  private readonly ensuringRuntimes = new Map<string, Promise<ThreadRuntime>>();
  private readonly probingEngines = new Map<string, Promise<void>>();
  private readonly startingClients = new Set<AcpClient>();
  private readonly configQueues = new Map<string, Promise<void>>();
  private readonly pendingPromptTokens = new Map<string, { cancelled: boolean }>();
  private readonly deletingThreads = new Set<string>();
  private shuttingDown = false;
  private readonly subscribers = new Map<string, Set<ClientSubscriber>>();
  private readonly allSubscribers = new Set<ClientSubscriber>();
  // Keyed by canonical base64url(pairingTokenId); stores raw 32B secret token for HMAC verification
  private readonly pairingTokens = new Map<string, { rawToken: Uint8Array; expiresAt: number }>();

  constructor(options: DaemonCoreOptions) {
    this.dataDir = options.dataDir;
    this.identityStore = new IdentityAndTrustStore(options.dataDir, options.daemonName ?? "Kiteon Host");
    this.journal = new EventJournal(options.dataDir);
    const engineList = options.engines && options.engines.length > 0 ? options.engines : [DEFAULT_AGY_ENGINE];
    for (const eng of engineList) {
      this.engines.set(eng.id, eng);
    }
    this.defaultEngineId = options.defaultEngineId ?? engineList[0]!.id;
    if (!this.engines.has(this.defaultEngineId)) {
      throw new Error(
        `Default ACP engine "${this.defaultEngineId}" is not registered (available: ${Array.from(this.engines.keys()).join(", ")})`,
      );
    }
  }

  registerConnection(sub: ClientSubscriber): void {
    this.allSubscribers.add(sub);
  }

  unregisterConnection(sub: ClientSubscriber): void {
    this.allSubscribers.delete(sub);
    for (const [threadId, set] of this.subscribers.entries()) {
      set.delete(sub);
      if (set.size === 0) {
        this.subscribers.delete(threadId);
      }
    }
  }

  // -------------------------------------------------------------------------
  // Pairing Tokens (Never Sent Raw Over Wire — Verified via HMAC Proof)
  // -------------------------------------------------------------------------

  issuePairingToken(ttlMs = 5 * 60_000): IssuedPairingToken {
    this.pruneExpiredTokens();
    const rawToken = randomBytes(32);
    const token = toBase64Url(rawToken);
    const tokenId = toBase64Url(computePairingTokenId(rawToken));
    const expiresAt = Date.now() + ttlMs;
    this.pairingTokens.set(tokenId, { rawToken, expiresAt });

    return {
      token,
      tokenId,
      expiresAt,
      buildUri: (wsUrl: string, relayUrl?: string) =>
        buildPairingUri({
          v: PROTOCOL_VERSION,
          url: wsUrl,
          daemonIdentityPub: this.identityStore.identityPublicKeyBase64Url,
          pairingToken: token,
          daemonName: this.identityStore.daemonName,
          ...(relayUrl ? { relayUrl } : {}),
        }),
    };
  }

  hasValidPairingTokenId(candidateTokenId: string): boolean {
    return this.findMatchingTokenIdKey(candidateTokenId) !== null;
  }

  verifyAndConsumePairingProof(
    candidateTokenId: string,
    transcriptHash: Uint8Array,
    proofBytes: Uint8Array,
  ): boolean {
    const matchedKey = this.findMatchingTokenIdKey(candidateTokenId);
    if (!matchedKey) return false;
    const entry = this.pairingTokens.get(matchedKey);
    if (!entry) return false;
    if (!verifyPairingProof(entry.rawToken, transcriptHash, proofBytes)) {
      return false;
    }
    // Consume atomically only after valid HMAC proof bound to handshake transcript
    this.pairingTokens.delete(matchedKey);
    return true;
  }

  private findMatchingTokenIdKey(candidateTokenId: string): string | null {
    this.pruneExpiredTokens();
    const candBuf = Buffer.from(candidateTokenId, "utf8");
    let matched: string | null = null;
    for (const key of this.pairingTokens.keys()) {
      const keyBuf = Buffer.from(key, "utf8");
      if (keyBuf.length === candBuf.length && timingSafeEqualBytes(keyBuf, candBuf)) {
        matched = key;
      }
    }
    return matched;
  }

  private pruneExpiredTokens(): void {
    const now = Date.now();
    for (const [key, entry] of this.pairingTokens.entries()) {
      if (entry.expiresAt <= now) {
        this.pairingTokens.delete(key);
      }
    }
  }

  // -------------------------------------------------------------------------
  // Threads, Auto-Recovery Runtime, Subscriptions & Monotonic Seq Broadcast
  // -------------------------------------------------------------------------

  listEngines(): { engines: EngineDescriptor[]; defaultEngineId: string } {
    const engines: EngineDescriptor[] = Array.from(this.engines.values()).map((eng) => {
      const cat = this.journal.getEngineCatalog(eng.id);
      return {
        id: eng.id,
        name: eng.name ?? eng.id,
        isDefault: eng.id === this.defaultEngineId,
        ...(cat && cat.models.length > 0 ? { models: cat.models } : {}),
        ...(cat?.defaultModelId ? { defaultModelId: cat.defaultModelId } : {}),
        ...(cat?.lastModelId ? { lastModelId: cat.lastModelId } : {}),
        ...(cat && cat.updatedAt > 0 ? { modelsUpdatedAt: cat.updatedAt } : {}),
      };
    });
    return { engines, defaultEngineId: this.defaultEngineId };
  }

  /**
   * Probes configured ACP engines once on setup (or on explicit `force: true`
   * refresh) to discover available model lists and default models, persisting
   * the catalog in `EventJournal` for instant subsequent engine switches.
   */
  async probeEngineModels(
    options: { engineId?: string; force?: boolean; cwd?: string } = {},
  ): Promise<{ engines: EngineDescriptor[]; defaultEngineId: string }> {
    if (this.shuttingDown) {
      const err = new Error("Daemon is shutting down") as Error & { code?: string };
      err.code = "SHUTTING_DOWN";
      throw err;
    }
    const explicitSingle = options.engineId !== undefined;
    if (explicitSingle && !this.engines.has(options.engineId!)) {
      const err = new Error(`Unknown ACP engine: ${options.engineId}`) as Error & { code?: string };
      err.code = "UNKNOWN_ENGINE";
      throw err;
    }

    const targetIds = explicitSingle ? [options.engineId!] : Array.from(this.engines.keys());
    const probeCwd = options.cwd ? path.resolve(toHostOsPath(options.cwd)) : path.join(this.dataDir, "probe-workspace");
    fs.mkdirSync(probeCwd, { recursive: true, mode: 0o700 });

    const tasks = targetIds.map(async (id) => {
      const cached = this.journal.getEngineCatalog(id);
      if (!options.force && cached && cached.models.length > 0) {
        return;
      }
      const inflight = this.probingEngines.get(id);
      if (inflight) {
        await inflight;
        return;
      }
      const engineConfig = this.engines.get(id)!;
      const run = this.probeSingleEngine(engineConfig, probeCwd).finally(() => {
        if (this.probingEngines.get(id) === run) {
          this.probingEngines.delete(id);
        }
      });
      this.probingEngines.set(id, run);
      if (explicitSingle) {
        await run;
      } else {
        await run.catch(() => {
          // Non-fatal during bulk startup probe: unavailable engines refresh on first real use
        });
      }
    });

    await Promise.all(tasks);
    return this.listEngines();
  }

  private async probeSingleEngine(engineConfig: AcpEngineConfig, probeCwd: string): Promise<void> {
    if (this.shuttingDown) return;
    const acp = new AcpClient(engineConfig, probeCwd);
    this.startingClients.add(acp);
    const earlyNotifications: JsonRpcNotification[] = [];
    const onEarlyNotif = (notif: JsonRpcNotification) => {
      earlyNotifications.push(notif);
    };
    acp.on("notification", onEarlyNotif);
    try {
      await acp.initialize();
      if (this.shuttingDown) return;
      const newRes = await acp.newSession(probeCwd);
      if (this.shuttingDown) return;
      const config = extractInitialConfig(newRes);
      mergeEarlyConfigNotifications(config, earlyNotifications);
      this.recordEngineCatalog(engineConfig.id, config, newRes, { updateDefault: true });
    } finally {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
    }
  }

  private recordEngineCatalog(
    engineId: string,
    config: SessionConfigSnapshot,
    rawSessionRes?: Record<string, unknown>,
    opts: { updateDefault?: boolean; explicitLastModelId?: string } = {},
  ): void {
    const extracted = extractEngineModelCatalog(config, rawSessionRes);
    let changed = false;
    if (extracted.models.length > 0 || (opts.updateDefault && extracted.defaultModelId)) {
      if (
        this.journal.upsertEngineModels(
          engineId,
          extracted.models,
          opts.updateDefault ? extracted.defaultModelId : undefined,
          { preserveRicherList: !opts.updateDefault },
        )
      ) {
        changed = true;
      }
    }
    if (opts.explicitLastModelId) {
      if (this.journal.setEngineLastModel(engineId, opts.explicitLastModelId)) {
        changed = true;
      }
    }
    if (changed) {
      this.broadcastEnginesUpdated();
    }
  }

  private async applyInitialRequestedModel(
    acp: AcpClient,
    engineSessionId: string,
    engineId: string,
    config: SessionConfigSnapshot,
    rawSessionRes: Record<string, unknown> | undefined,
    requestedModelId: string | undefined,
  ): Promise<void> {
    // Always refresh cached models + true engine default BEFORE overriding the active model.
    this.recordEngineCatalog(engineId, config, rawSessionRes, { updateDefault: true });
    const cleanModel = requestedModelId?.trim();
    if (!cleanModel) return;

    if (config.currentModelId === cleanModel) {
      this.recordEngineCatalog(engineId, config, undefined, { explicitLastModelId: cleanModel });
      return;
    }

    const modelOptionId =
      config.configOptions.find((o) => o.id === "model" || o.category === "model")?.id ?? "model";

    try {
      const res = await acp.setConfigOption(engineSessionId, modelOptionId, cleanModel);
      if (this.shuttingDown) return;
      if (Array.isArray(res.configOptions)) {
        config.configOptions = mergeConfigOptions(config.configOptions, parseConfigOptions(res.configOptions));
      } else {
        for (const opt of config.configOptions) {
          if (opt.id === modelOptionId || opt.id === "model" || opt.category === "model") {
            opt.currentValue = cleanModel;
          }
        }
      }
      const modelOpt = config.configOptions.find(
        (o) => o.id === modelOptionId || o.id === "model" || o.category === "model",
      );
      config.currentModelId = modelOpt?.currentValue || cleanModel;
      this.recordEngineCatalog(engineId, config, undefined, { explicitLastModelId: config.currentModelId });
    } catch {
      // Stale or unsupported cached model: gracefully keep the engine's live default
      // (fresh model catalog from newSession has already replaced stale cached entries).
    }
  }

  listThreads(): ThreadSummary[] {
    return this.journal.listThreads();
  }

  async createThread(
    cwdInput: string,
    engineId?: string,
    title?: string,
    modelId?: string,
  ): Promise<ThreadSummary> {
    const chosenEngineId = engineId ?? this.defaultEngineId;
    const engineConfig = this.engines.get(chosenEngineId);
    if (!engineConfig) {
      throw new Error(`Unknown ACP engine: ${chosenEngineId}`);
    }

    const hostCwd = path.resolve(toHostOsPath(cwdInput));
    if (!fs.existsSync(hostCwd) || !fs.statSync(hostCwd).isDirectory()) {
      throw new Error(`Workspace directory does not exist: ${cwdInput}`);
    }
    const canonicalCwd = normalizeAgentPath(hostCwd);

    const threadId = `thr_${crypto.randomBytes(8).toString("hex")}`;
    const segmentId = `seg_${crypto.randomBytes(6).toString("hex")}`;

    const acp = new AcpClient(engineConfig, hostCwd);
    this.startingClients.add(acp);
    const earlyNotifications: JsonRpcNotification[] = [];
    const onEarlyNotif = (notif: JsonRpcNotification) => {
      earlyNotifications.push(notif);
    };
    acp.on("notification", onEarlyNotif);

    let newRes: Record<string, unknown>;
    try {
      await acp.initialize();
      if (this.shuttingDown) {
        throw new Error("Daemon is shutting down");
      }
      newRes = await acp.newSession(hostCwd);
      if (this.shuttingDown) {
        throw new Error("Daemon is shutting down");
      }
    } catch (err) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      throw err;
    }

    const engineSessionId = typeof newRes.sessionId === "string" ? newRes.sessionId : "";
    if (!engineSessionId) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      throw new Error("ACP session/new did not return a sessionId");
    }

    const now = Date.now();
    const initialConfig = extractInitialConfig(newRes);
    mergeEarlyConfigNotifications(initialConfig, earlyNotifications);
    await this.applyInitialRequestedModel(acp, engineSessionId, chosenEngineId, initialConfig, newRes, modelId);
    if (this.shuttingDown) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      throw new Error("Daemon is shutting down");
    }

    const segment: EngineSegment = {
      segmentId,
      engineId: chosenEngineId,
      engineSessionId,
      cwd: canonicalCwd,
      startedAt: now,
      ...(initialConfig.currentModelId ? { modelId: initialConfig.currentModelId } : {}),
      ...(initialConfig.currentModeId ? { modeId: initialConfig.currentModeId } : {}),
    };

    const summary: ThreadSummary = {
      threadId,
      title: title?.trim() || pathLeaf(canonicalCwd),
      cwd: canonicalCwd,
      activeSegmentId: segmentId,
      activeEngineId: chosenEngineId,
      status: "idle",
      latestSeq: 0,
      createdAt: now,
      updatedAt: now,
    };

    this.journal.createThread(summary, segment, initialConfig);

    const runtime: ThreadRuntime = {
      threadId,
      segmentId,
      engineId: chosenEngineId,
      engineSessionId,
      client: acp,
      inFlightTurn: false,
      pendingPermissions: new Map(),
      config: initialConfig,
    };
    this.startingClients.delete(acp);
    this.runtimes.set(threadId, runtime);
    acp.off("notification", onEarlyNotif);
    this.attachAcpHandlers(runtime);

    this.appendAndBroadcast(threadId, segmentId, "segment_started", {
      engineId: chosenEngineId,
      engineSessionId,
      cwd: canonicalCwd,
      ...(initialConfig.currentModelId ? { modelId: initialConfig.currentModelId } : {}),
      ...(initialConfig.currentModeId ? { modeId: initialConfig.currentModeId } : {}),
    });

    if (initialConfig.configOptions.length > 0 || initialConfig.currentModelId || initialConfig.currentModeId) {
      this.appendAndBroadcast(threadId, segmentId, "config_update", {
        ...initialConfig,
      });
    }

    // Replay non-config early notifications emitted during session/new (e.g. available_commands_update)
    for (const notif of earlyNotifications) {
      const su = (notif.params?.update as Record<string, unknown> | undefined)?.sessionUpdate;
      if (su === "config_option_update" || su === "current_mode_update") continue;
      this.dispatchNotification(runtime, notif);
    }

    const updated = this.journal.getThread(threadId)!;
    this.broadcastThreadUpdated(updated);
    return updated;
  }

  async renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    return this.runSerializedConfig(threadId, async () => {
      if (this.shuttingDown) {
        const err = new Error("Daemon is shutting down") as Error & { code?: string };
        err.code = "SHUTTING_DOWN";
        throw err;
      }
      const existing = this.journal.getThread(threadId);
      if (!existing || this.deletingThreads.has(threadId)) {
        const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
        err.code = "THREAD_NOT_FOUND";
        throw err;
      }
      const trimmed = titleInput.trim();
      if (trimmed.length === 0 || trimmed.length > 160 || /[\x00-\x1f\x7f]/.test(trimmed)) {
        const err = new Error("Invalid thread title") as Error & { code?: string };
        err.code = "INVALID_TITLE";
        throw err;
      }
      this.journal.setUserRenamed(threadId, true);
      const updated = this.journal.updateThread(threadId, { title: trimmed });
      this.appendAndBroadcast(threadId, updated.activeSegmentId, "session_info", { title: trimmed });
      const latest = this.journal.getThread(threadId) ?? updated;
      this.broadcastThreadUpdated(latest);
      return latest;
    });
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    return this.runSerializedConfig(threadId, async () => {
      if (this.shuttingDown) {
        const err = new Error("Daemon is shutting down") as Error & { code?: string };
        err.code = "SHUTTING_DOWN";
        throw err;
      }
      const existing = this.journal.getThread(threadId);
      if (!existing) {
        const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
        err.code = "THREAD_NOT_FOUND";
        throw err;
      }
      this.deletingThreads.add(threadId);
      try {
        // Wait for any concurrent rehydration to settle before tearing down runtime
        const inflightEnsure = this.ensuringRuntimes.get(threadId);
        if (inflightEnsure) {
          await inflightEnsure.catch(() => {});
        }
        const runtime = this.runtimes.get(threadId);
        if (runtime) {
          this.runtimes.delete(threadId);
          this.detachRuntime(runtime, true);
          if (runtime.inFlightTurn) {
            runtime.client.cancel(runtime.engineSessionId);
          }
          this.startingClients.add(runtime.client);
          try {
            await runtime.client.close();
          } finally {
            this.startingClients.delete(runtime.client);
          }
        }
        this.subscribers.delete(threadId);
        this.journal.deleteThread(threadId);
        this.broadcastThreadDeleted(threadId);
        return { deleted: true, threadId };
      } finally {
        this.deletingThreads.delete(threadId);
      }
    });
  }

  /**
   * Ensures a persisted thread has a live ACP runtime, transparently recovering
   * after daemon restart or child subprocess crash (attempting `session/load`
   * first when supported, otherwise starting a fresh `EngineSegment`).
   */
  async ensureRuntime(threadId: string): Promise<ThreadRuntime> {
    const existing = this.runtimes.get(threadId);
    if (existing && existing.client.isAlive) {
      return existing;
    }

    const inFlight = this.ensuringRuntimes.get(threadId);
    if (inFlight) return inFlight;

    const promise = this.rehydrateRuntime(threadId).finally(() => {
      this.ensuringRuntimes.delete(threadId);
    });
    this.ensuringRuntimes.set(threadId, promise);
    return promise;
  }

  private async rehydrateRuntime(threadId: string): Promise<ThreadRuntime> {
    const thread = this.journal.getThread(threadId);
    if (!thread || this.deletingThreads.has(threadId)) {
      const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
      err.code = "THREAD_NOT_FOUND";
      throw err;
    }
    const engineConfig = this.engines.get(thread.activeEngineId);
    if (!engineConfig) {
      throw new Error(`Configured ACP engine not available: ${thread.activeEngineId}`);
    }
    const hostCwd = path.resolve(toHostOsPath(thread.cwd));
    if (!fs.existsSync(hostCwd) || !fs.statSync(hostCwd).isDirectory()) {
      throw new Error(`Workspace directory no longer exists: ${thread.cwd}`);
    }

    const segments = this.journal.getSegments(threadId);
    const lastSeg = segments[segments.length - 1];
    const savedConfig = this.journal.getConfig(threadId);

    const acp = new AcpClient(engineConfig, hostCwd);
    this.startingClients.add(acp);
    const earlyNotifications: JsonRpcNotification[] = [];
    const onEarlyNotif = (notif: JsonRpcNotification) => {
      earlyNotifications.push(notif);
    };
    acp.on("notification", onEarlyNotif);

    let segmentId = lastSeg?.segmentId ?? `seg_${crypto.randomBytes(6).toString("hex")}`;
    let engineSessionId = lastSeg?.engineSessionId ?? "";
    let openedNewSegment = false;
    let runtimeConfig: SessionConfigSnapshot = savedConfig;
    const loadConfigNotifications: JsonRpcNotification[] = [];

    try {
      const initRes = await acp.initialize();
      if (this.shuttingDown) throw new Error("Daemon is shutting down");
      const caps = (initRes.agentCapabilities ?? {}) as Record<string, unknown>;
      const supportsLoad = caps.loadSession === true || caps.load_session === true;

      let loaded = false;
      if (supportsLoad && engineSessionId) {
        try {
          earlyNotifications.length = 0;
          await acp.loadSession(engineSessionId, hostCwd);
          if (this.shuttingDown) throw new Error("Daemon is shutting down");
          loaded = true;
          // Preserve config/command notifications emitted during session/load while dropping
          // historical replay text/thought/tool chunks (EventJournal is the source of truth).
          for (const notif of earlyNotifications) {
            const su = (notif.params?.update as Record<string, unknown> | undefined)?.sessionUpdate;
            if (
              su === "available_commands_update" ||
              su === "current_mode_update" ||
              su === "config_option_update"
            ) {
              loadConfigNotifications.push(notif);
            }
          }
          earlyNotifications.length = 0;
        } catch (err) {
          if (this.shuttingDown) throw err;
          loaded = false;
        }
      }

      if (!loaded) {
        earlyNotifications.length = 0;
        const newRes = await acp.newSession(hostCwd);
        if (this.shuttingDown) throw new Error("Daemon is shutting down");
        engineSessionId = typeof newRes.sessionId === "string" ? newRes.sessionId : "";
        if (!engineSessionId) {
          throw new Error("ACP session/new during recovery did not return a sessionId");
        }
        segmentId = `seg_${crypto.randomBytes(6).toString("hex")}`;
        runtimeConfig = extractInitialConfig(newRes);
        mergeEarlyConfigNotifications(runtimeConfig, earlyNotifications);
        await this.applyInitialRequestedModel(
          acp,
          engineSessionId,
          thread.activeEngineId,
          runtimeConfig,
          newRes,
          lastSeg?.modelId ?? savedConfig.currentModelId,
        );
        openedNewSegment = true;
      }
    } catch (err) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      throw err;
    }

    if (this.shuttingDown || this.deletingThreads.has(threadId) || !this.journal.getThread(threadId)) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      const err = new Error(`Thread deleted or unavailable: ${threadId}`) as Error & { code?: string };
      err.code = "THREAD_NOT_FOUND";
      throw err;
    }

    if (openedNewSegment) {
      const seg: EngineSegment = {
        segmentId,
        engineId: thread.activeEngineId,
        engineSessionId,
        cwd: thread.cwd,
        startedAt: Date.now(),
        ...(runtimeConfig.currentModelId ? { modelId: runtimeConfig.currentModelId } : {}),
        ...(runtimeConfig.currentModeId ? { modeId: runtimeConfig.currentModeId } : {}),
      };
      this.journal.addSegment(threadId, seg);
      this.journal.updateConfig(threadId, runtimeConfig);
    }

    const runtime: ThreadRuntime = {
      threadId,
      segmentId,
      engineId: thread.activeEngineId,
      engineSessionId,
      client: acp,
      inFlightTurn: false,
      pendingPermissions: new Map(),
      config: runtimeConfig,
    };
    this.startingClients.delete(acp);
    this.runtimes.set(threadId, runtime);
    acp.off("notification", onEarlyNotif);
    this.attachAcpHandlers(runtime);

    if (openedNewSegment) {
      this.appendAndBroadcast(threadId, segmentId, "segment_started", {
        engineId: thread.activeEngineId,
        engineSessionId,
        cwd: thread.cwd,
        recovered: true,
      });
      if (runtimeConfig.configOptions.length > 0) {
        this.appendAndBroadcast(threadId, segmentId, "config_update", { ...runtimeConfig });
      }
      for (const notif of earlyNotifications) {
        this.dispatchNotification(runtime, notif);
      }
      const updated = this.journal.getThread(threadId)!;
      this.broadcastThreadUpdated(updated);
    }

    for (const notif of loadConfigNotifications) {
      this.dispatchNotification(runtime, notif);
    }
    this.recordEngineCatalog(thread.activeEngineId, runtime.config);

    if (thread.status === "error") {
      const recovered = this.journal.updateThread(threadId, { status: "idle" });
      this.broadcastThreadUpdated(recovered);
    }

    return runtime;
  }

  subscribeThread(threadId: string, afterSeq: number, sub: ClientSubscriber): DaemonMessage {
    const thread = this.journal.getThread(threadId);
    if (!thread || this.deletingThreads.has(threadId)) {
      const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
      err.code = "THREAD_NOT_FOUND";
      throw err;
    }
    let set = this.subscribers.get(threadId);
    if (!set) {
      set = new Set();
      this.subscribers.set(threadId, set);
    }
    set.add(sub);

    const rawEvents = this.journal.readEventsAfter(threadId, afterSeq);
    const segments = this.journal.getSegments(threadId);
    const runtime = this.runtimes.get(threadId);
    const pendingPermissions = runtime
      ? Array.from(runtime.pendingPermissions.values()).map((p) => p.info)
      : [];
    const config: SessionConfigSnapshot = runtime ? structuredClone(runtime.config) : this.journal.getConfig(threadId);
    const baseOverheadBytes = Buffer.byteLength(
      JSON.stringify({
        type: "sync_batch",
        threadId,
        thread,
        segments,
        events: [],
        latestSeq: thread.latestSeq,
        pendingPermissions,
        config,
      }),
      "utf8",
    );
    const eventBudgetBytes = Math.max(0, MAX_SYNC_BATCH_JSON_BYTES - baseOverheadBytes);
    const events = boundSyncBatchEvents(rawEvents, eventBudgetBytes);

    return {
      type: "sync_batch",
      threadId,
      thread,
      segments,
      events,
      latestSeq: thread.latestSeq,
      pendingPermissions,
      config,
    };
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    const set = this.subscribers.get(threadId);
    if (!set) return;
    set.delete(sub);
    if (set.size === 0) {
      this.subscribers.delete(threadId);
    }
  }

  async sendPrompt(
    threadId: string,
    text: string,
    clientMessageId?: string,
    attachments?: PromptImageAttachment[],
  ): Promise<{ accepted: true }> {
    const preToken = { cancelled: false };
    this.pendingPromptTokens.set(threadId, preToken);
    let runtime: ThreadRuntime;
    try {
      while (this.configQueues.has(threadId)) {
        await this.configQueues.get(threadId);
      }
      if (this.shuttingDown || this.deletingThreads.has(threadId) || !this.journal.getThread(threadId)) {
        const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
        err.code = "THREAD_NOT_FOUND";
        throw err;
      }
      if (preToken.cancelled) {
        return { accepted: true };
      }
      runtime = await this.ensureRuntime(threadId);
      if (
        runtime.detached ||
        this.shuttingDown ||
        this.deletingThreads.has(threadId) ||
        !this.journal.getThread(threadId)
      ) {
        const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
        err.code = "THREAD_NOT_FOUND";
        throw err;
      }
      if (preToken.cancelled) {
        return { accepted: true };
      }
      if (runtime.inFlightTurn) {
        const err = new Error("A turn is already in progress on this thread") as Error & { code?: string };
        err.code = "TURN_IN_PROGRESS";
        throw err;
      }
      runtime.inFlightTurn = true;
    } finally {
      if (this.pendingPromptTokens.get(threadId) === preToken) {
        this.pendingPromptTokens.delete(threadId);
      }
    }

    const runningThread = this.journal.updateThread(threadId, { status: "running" });
    this.broadcastThreadUpdated(runningThread);

    const attachmentSummaries: PromptAttachmentSummary[] = (attachments ?? []).map((att) => {
      const pad = att.data.endsWith("==") ? 2 : att.data.endsWith("=") ? 1 : 0;
      const sizeBytes = Math.max(0, Math.floor((att.data.length * 3) / 4) - pad);
      return {
        mimeType: att.mimeType,
        ...(att.fileName ? { fileName: att.fileName } : {}),
        sizeBytes,
      };
    });

    this.appendAndBroadcast(threadId, runtime.segmentId, "user_message", {
      text,
      ...(attachmentSummaries.length > 0 ? { attachments: attachmentSummaries } : {}),
      ...(clientMessageId ? { clientMessageId } : {}),
    });

    const pendingHandoff = this.journal.getPendingHandoffContext(threadId);
    const effectivePromptText =
      pendingHandoff && pendingHandoff.length > 0
        ? (text.length > 0 ? `${pendingHandoff}\n\n[User message]\n${text}` : pendingHandoff)
        : text;

    void runtime.client
      .prompt(runtime.engineSessionId, effectivePromptText, attachments)
      .then((res) => {
        runtime.inFlightTurn = false;
        if (runtime.detached || this.deletingThreads.has(threadId) || !this.journal.getThread(threadId)) {
          this.cancelAllPendingPermissions(runtime, true);
          return;
        }
        this.cancelAllPendingPermissions(runtime);
        if (pendingHandoff) {
          this.journal.setPendingHandoffContext(threadId, undefined);
        }
        this.appendAndBroadcast(threadId, runtime.segmentId, "turn_completed", {
          stopReason: typeof res.stopReason === "string" ? res.stopReason : "end_turn",
          ...(res.usage && typeof res.usage === "object" ? { usage: res.usage } : {}),
        });
        // Refresh cached engine model catalog after an actual conversation turn completes.
        this.recordEngineCatalog(runtime.engineId, runtime.config);
        const idleThread = this.journal.updateThread(threadId, { status: "idle" });
        this.broadcastThreadUpdated(idleThread);
      })
      .catch((err: unknown) => {
        runtime.inFlightTurn = false;
        if (runtime.detached || this.deletingThreads.has(threadId) || !this.journal.getThread(threadId)) {
          this.cancelAllPendingPermissions(runtime, true);
          return;
        }
        this.cancelAllPendingPermissions(runtime);
        if (this.shuttingDown) {
          // Clean daemon shutdown must not corrupt active threads into permanent "error" state
          const idleThread = this.journal.updateThread(threadId, { status: "idle" });
          this.broadcastThreadUpdated(idleThread);
          return;
        }
        // Send cancel if prompt timed out while ACP subprocess is still running
        runtime.client.cancel(runtime.engineSessionId);
        const msg = err instanceof Error ? err.message : String(err);
        this.appendAndBroadcast(threadId, runtime.segmentId, "error", {
          code: "PROMPT_FAILED",
          message: msg,
        });
        const errThread = this.journal.updateThread(threadId, { status: "error" });
        this.broadcastThreadUpdated(errThread);
      });

    return { accepted: true };
  }

  cancelTurn(threadId: string): { cancelled: boolean } {
    const preToken = this.pendingPromptTokens.get(threadId);
    if (preToken && !preToken.cancelled) {
      preToken.cancelled = true;
      return { cancelled: true };
    }
    const runtime = this.runtimes.get(threadId);
    if (!runtime || !runtime.inFlightTurn) {
      return { cancelled: false };
    }
    const hadPending = runtime.pendingPermissions.size > 0;
    this.cancelAllPendingPermissions(runtime);
    if (hadPending) {
      const updated = this.journal.updateThread(threadId, { status: "running" });
      this.broadcastThreadUpdated(updated);
    }
    const sent = runtime.client.cancel(runtime.engineSessionId);
    return { cancelled: sent || hadPending };
  }

  replyPermission(
    threadId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    resolvedByClientId: string,
  ): { resolved: true } {
    const runtime = this.runtimes.get(threadId);
    if (!runtime) {
      const err = new Error(`Thread runtime not found: ${threadId}`) as Error & { code?: string };
      err.code = "NOT_FOUND";
      throw err;
    }

    const pending = runtime.pendingPermissions.get(requestId);
    if (!pending) {
      const err = new Error(`Permission request already resolved or unknown: ${requestId}`) as Error & {
        code?: string;
      };
      err.code = "ALREADY_RESOLVED";
      throw err;
    }

    if (outcome === "selected") {
      const validOption = pending.info.options.some((o) => o.optionId === optionId);
      if (!validOption) {
        const err = new Error(`Invalid optionId: ${String(optionId)}`) as Error & { code?: string };
        err.code = "INVALID_OPTION";
        throw err;
      }
    }

    runtime.pendingPermissions.delete(requestId);
    pending.resolve({ outcome, ...(optionId ? { optionId } : {}) });

    this.appendAndBroadcast(threadId, runtime.segmentId, "permission_resolved", {
      requestId,
      outcome,
      ...(optionId ? { optionId } : {}),
      resolvedByClientId,
    });

    if (runtime.pendingPermissions.size === 0 && runtime.inFlightTurn) {
      const updated = this.journal.updateThread(threadId, { status: "running" });
      this.broadcastThreadUpdated(updated);
    }

    return { resolved: true };
  }

  private runSerializedConfig<T>(threadId: string, op: () => Promise<T>): Promise<T> {
    const prev = this.configQueues.get(threadId) ?? Promise.resolve();
    const run = prev.then(op, op);
    const tail = run.then(
      () => undefined,
      () => undefined,
    );
    this.configQueues.set(threadId, tail);
    void tail.finally(() => {
      if (this.configQueues.get(threadId) === tail) {
        this.configQueues.delete(threadId);
      }
    });
    return run;
  }

  async switchEngine(
    threadId: string,
    targetEngineId: string,
    options: { modelId?: string; includeHandoffContext?: boolean; handoffNote?: string } = {},
  ): Promise<{ thread: ThreadSummary; segment: EngineSegment; config: SessionConfigSnapshot }> {
    return this.runSerializedConfig(threadId, async () => {
      if (this.shuttingDown) {
        const err = new Error("Daemon is shutting down") as Error & { code?: string };
        err.code = "SHUTTING_DOWN";
        throw err;
      }
      const existingThread = this.journal.getThread(threadId);
      if (!existingThread) {
        const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
        err.code = "THREAD_NOT_FOUND";
        throw err;
      }
      const targetEngine = this.engines.get(targetEngineId);
      if (!targetEngine) {
        const err = new Error(`Unknown ACP engine: ${targetEngineId}`) as Error & { code?: string };
        err.code = "UNKNOWN_ENGINE";
        throw err;
      }
      if (existingThread.activeEngineId === targetEngineId) {
        const err = new Error(`Thread is already using engine: ${targetEngineId}`) as Error & { code?: string };
        err.code = "SAME_ENGINE";
        throw err;
      }

      // Wait for any concurrent rehydration to settle before inspecting live runtime state
      const inflightEnsure = this.ensuringRuntimes.get(threadId);
      if (inflightEnsure) {
        await inflightEnsure.catch(() => {});
      }

      const oldRuntime = this.runtimes.get(threadId);
      if (oldRuntime?.inFlightTurn) {
        const err = new Error("Cannot switch engine while a turn is in progress") as Error & { code?: string };
        err.code = "TURN_IN_PROGRESS";
        throw err;
      }

      const previousEngineId = existingThread.activeEngineId;
      const hostCwd = path.resolve(toHostOsPath(existingThread.cwd));
      if (!fs.existsSync(hostCwd) || !fs.statSync(hostCwd).isDirectory()) {
        throw new Error(`Workspace directory no longer exists: ${existingThread.cwd}`);
      }

      const includeHandoff = options.includeHandoffContext !== false;
      const builtHandoff = includeHandoff
        ? await buildHandoffContext({
            thread: existingThread,
            segments: this.journal.getSegments(threadId),
            events: this.journal.readRecentEvents(threadId),
            previousEngineId,
            targetEngineId,
            cwdHost: hostCwd,
            handoffNote: options.handoffNote,
          })
        : null;

      // Spawn & initialize target engine FIRST so spawn failures leave the current engine intact!
      const newAcp = new AcpClient(targetEngine, hostCwd);
      this.startingClients.add(newAcp);
      const earlyNotifications: JsonRpcNotification[] = [];
      const onEarlyNotif = (notif: JsonRpcNotification) => {
        earlyNotifications.push(notif);
      };
      newAcp.on("notification", onEarlyNotif);

      let newRes: Record<string, unknown>;
      try {
        await newAcp.initialize();
        if (this.shuttingDown) {
          throw new Error("Daemon is shutting down");
        }
        newRes = await newAcp.newSession(hostCwd);
        if (this.shuttingDown) {
          throw new Error("Daemon is shutting down");
        }
      } catch (err) {
        newAcp.off("notification", onEarlyNotif);
        this.startingClients.delete(newAcp);
        await newAcp.close();
        throw err;
      }

      const engineSessionId = typeof newRes.sessionId === "string" ? newRes.sessionId : "";
      if (!engineSessionId) {
        newAcp.off("notification", onEarlyNotif);
        this.startingClients.delete(newAcp);
        await newAcp.close();
        throw new Error(`ACP session/new for ${targetEngineId} did not return a sessionId`);
      }

      const newConfig = extractInitialConfig(newRes);
      mergeEarlyConfigNotifications(newConfig, earlyNotifications);
      await this.applyInitialRequestedModel(
        newAcp,
        engineSessionId,
        targetEngineId,
        newConfig,
        newRes,
        options.modelId,
      );
      if (this.shuttingDown) {
        newAcp.off("notification", onEarlyNotif);
        this.startingClients.delete(newAcp);
        await newAcp.close();
        const err = new Error("Daemon is shutting down") as Error & { code?: string };
        err.code = "SHUTTING_DOWN";
        throw err;
      }

      // Now commit switch atomically: detach & close old runtime FIRST, then re-verify shutdown
      if (oldRuntime) {
        this.runtimes.delete(threadId);
        this.detachRuntime(oldRuntime);
        this.startingClients.add(oldRuntime.client);
        try {
          await oldRuntime.client.close();
        } finally {
          this.startingClients.delete(oldRuntime.client);
        }
      }

      if (this.shuttingDown) {
        newAcp.off("notification", onEarlyNotif);
        this.startingClients.delete(newAcp);
        await newAcp.close();
        const err = new Error("Daemon is shutting down") as Error & { code?: string };
        err.code = "SHUTTING_DOWN";
        throw err;
      }

      const segmentId = `seg_${crypto.randomBytes(6).toString("hex")}`;
      const newSegment: EngineSegment = {
        segmentId,
        engineId: targetEngineId,
        engineSessionId,
        cwd: existingThread.cwd,
        startedAt: Date.now(),
        handoffFromEngineId: previousEngineId,
        ...(newConfig.currentModelId ? { modelId: newConfig.currentModelId } : {}),
        ...(newConfig.currentModeId ? { modeId: newConfig.currentModeId } : {}),
      };

      this.journal.addSegment(threadId, newSegment);
      this.journal.updateConfig(threadId, newConfig);
      this.journal.setPendingHandoffContext(threadId, builtHandoff?.contextText);

      const newRuntime: ThreadRuntime = {
        threadId,
        segmentId,
        engineId: targetEngineId,
        engineSessionId,
        client: newAcp,
        inFlightTurn: false,
        pendingPermissions: new Map(),
        config: newConfig,
      };
      this.startingClients.delete(newAcp);
      this.runtimes.set(threadId, newRuntime);
      newAcp.off("notification", onEarlyNotif);
      this.attachAcpHandlers(newRuntime);

      this.appendAndBroadcast(threadId, segmentId, "segment_started", {
        engineId: targetEngineId,
        previousEngineId,
        engineSessionId,
        cwd: existingThread.cwd,
        handoff: true,
        handoffContextIncluded: builtHandoff !== null,
        ...(builtHandoff ? { handoffPreview: builtHandoff.preview } : {}),
        ...(newConfig.currentModelId ? { modelId: newConfig.currentModelId } : {}),
        ...(newConfig.currentModeId ? { modeId: newConfig.currentModeId } : {}),
      });

      this.appendAndBroadcast(threadId, segmentId, "config_update", {
        ...newRuntime.config,
      });

      for (const notif of earlyNotifications) {
        const su = (notif.params?.update as Record<string, unknown> | undefined)?.sessionUpdate;
        if (su === "config_option_update" || su === "current_mode_update") continue;
        this.dispatchNotification(newRuntime, notif);
      }

      const updatedThread = this.journal.updateThread(threadId, { status: "idle" });
      this.broadcastThreadUpdated(updatedThread);

      return {
        thread: updatedThread,
        segment: newSegment,
        config: structuredClone(newRuntime.config),
      };
    });
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    return this.runSerializedConfig(threadId, async () => {
      const runtime = await this.ensureRuntime(threadId);
      await runtime.client.setMode(runtime.engineSessionId, modeId);
      runtime.config.currentModeId = modeId;
      for (const opt of runtime.config.configOptions) {
        if (opt.id === "mode" || opt.category === "mode") {
          opt.currentValue = modeId;
        }
      }
      this.journal.updateActiveSegment(threadId, runtime.segmentId, { modeId });
      this.journal.updateConfig(threadId, runtime.config);
      this.appendAndBroadcast(threadId, runtime.segmentId, "config_update", { ...runtime.config });
      return structuredClone(runtime.config);
    });
  }

  async setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    return this.runSerializedConfig(threadId, async () => {
      const runtime = await this.ensureRuntime(threadId);
      const res = await runtime.client.setConfigOption(runtime.engineSessionId, configId, value);
      if (Array.isArray(res.configOptions)) {
        runtime.config.configOptions = mergeConfigOptions(
          runtime.config.configOptions,
          parseConfigOptions(res.configOptions),
        );
      } else {
        for (const opt of runtime.config.configOptions) {
          if (opt.id === configId) opt.currentValue = value;
        }
      }
      const matchedOpt = runtime.config.configOptions.find((o) => o.id === configId);
      const isModelOpt = configId === "model" || matchedOpt?.category === "model";
      const isModeOpt = configId === "mode" || matchedOpt?.category === "mode";
      if (isModelOpt) {
        runtime.config.currentModelId = matchedOpt?.currentValue || value;
        this.journal.updateActiveSegment(threadId, runtime.segmentId, { modelId: runtime.config.currentModelId });
        this.recordEngineCatalog(runtime.engineId, runtime.config, undefined, {
          explicitLastModelId: runtime.config.currentModelId,
        });
      } else if (isModeOpt) {
        runtime.config.currentModeId = matchedOpt?.currentValue || value;
        this.journal.updateActiveSegment(threadId, runtime.segmentId, { modeId: runtime.config.currentModeId });
      } else {
        this.recordEngineCatalog(runtime.engineId, runtime.config);
      }
      this.journal.updateConfig(threadId, runtime.config);
      this.appendAndBroadcast(threadId, runtime.segmentId, "config_update", { ...runtime.config });
      return structuredClone(runtime.config);
    });
  }

  async shutdown(): Promise<void> {
    this.shuttingDown = true;
    const closes: Promise<void>[] = [];
    for (const runtime of this.runtimes.values()) {
      this.cancelAllPendingPermissions(runtime);
      closes.push(runtime.client.close());
    }
    for (const starting of this.startingClients) {
      closes.push(starting.close());
    }
    this.startingClients.clear();
    await Promise.allSettled(closes);
    this.runtimes.clear();
    this.journal.flush();
  }

  // -------------------------------------------------------------------------
  // ACP Notification & Permission Translation
  // -------------------------------------------------------------------------

  private detachRuntime(runtime: ThreadRuntime, silent = false): void {
    runtime.detached = true;
    this.cancelAllPendingPermissions(runtime, silent);
    runtime.client.removeAllListeners("notification");
    runtime.client.setPermissionHandler(async () => ({ outcome: "cancelled" }));
  }

  private attachAcpHandlers(runtime: ThreadRuntime): void {
    runtime.client.setPermissionHandler((params) => {
      if (runtime.detached || this.shuttingDown) {
        return Promise.resolve<AcpPermissionOutcome>({ outcome: "cancelled" });
      }
      return new Promise<AcpPermissionOutcome>((resolve) => {
        const requestId = `perm_${crypto.randomBytes(6).toString("hex")}`;
        const toolCall = (params.toolCall && typeof params.toolCall === "object"
          ? params.toolCall
          : {}) as Record<string, unknown>;
        const rawOptions = Array.isArray(params.options) ? params.options : [];
        const options: PermissionOption[] = rawOptions
          .filter((o): o is Record<string, unknown> => typeof o === "object" && o !== null)
          .map((o) => ({
            optionId: String(o.optionId ?? ""),
            name: String(o.name ?? o.optionId ?? ""),
            kind: String(o.kind ?? "other"),
          }))
          .filter((o) => o.optionId.length > 0);

        const locations = extractNormalizedLocations(toolCall.locations);
        const diffs = extractNormalizedDiffs(toolCall.content);
        const boundedRawInput =
          toolCall.rawInput && typeof toolCall.rawInput === "object" && !Array.isArray(toolCall.rawInput)
            ? (boundToolIoValue(toolCall.rawInput) as Record<string, unknown> | undefined)
            : undefined;

        const info: PendingPermission = {
          requestId,
          threadId: runtime.threadId,
          segmentId: runtime.segmentId,
          ...(typeof toolCall.toolCallId === "string" ? { toolCallId: toolCall.toolCallId } : {}),
          title: typeof toolCall.title === "string" ? toolCall.title : String(toolCall.name ?? "Permission required"),
          ...(typeof toolCall.kind === "string" ? { kind: toolCall.kind } : {}),
          ...(locations.length > 0 ? { locations } : {}),
          ...(diffs.length > 0 ? { diffs } : {}),
          ...(boundedRawInput ? { rawInput: boundedRawInput } : {}),
          options,
          createdAt: Date.now(),
        };

        runtime.pendingPermissions.set(requestId, { info, resolve });
        const waitingThread = this.journal.updateThread(runtime.threadId, { status: "waiting_permission" });
        this.broadcastThreadUpdated(waitingThread);
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_request", {
          ...info,
        });
      });
    });

    runtime.client.on("notification", (notif: JsonRpcNotification) => {
      if (runtime.detached || this.shuttingDown) return;
      this.dispatchNotification(runtime, notif);
    });

    runtime.client.on("exit", () => {
      this.cancelAllPendingPermissions(runtime);
      if (this.runtimes.get(runtime.threadId) === runtime) {
        this.runtimes.delete(runtime.threadId);
      }
    });
  }

  private dispatchNotification(runtime: ThreadRuntime, notif: JsonRpcNotification): void {
    if (notif.method !== "session/update") return;
    const update = notif.params?.update;
    if (!update || typeof update !== "object") return;
    this.handleAcpSessionUpdate(runtime, update as Record<string, unknown>);
  }

  private handleAcpSessionUpdate(runtime: ThreadRuntime, update: Record<string, unknown>): void {
    const su = update.sessionUpdate;
    if (typeof su !== "string") return;

    switch (su) {
      case "agent_thought_chunk": {
        const text = extractChunkText(update.content);
        if (text) {
          for (const piece of splitTextByUtf8Bytes(text, MAX_LIVE_CHUNK_UTF8_BYTES)) {
            this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "thought_chunk", { text: piece });
          }
        }
        break;
      }
      case "agent_message_chunk": {
        const text = extractChunkText(update.content);
        if (text) {
          for (const piece of splitTextByUtf8Bytes(text, MAX_LIVE_CHUNK_UTF8_BYTES)) {
            this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "message_chunk", { text: piece });
          }
        }
        break;
      }
      case "tool_call":
      case "tool_call_update": {
        const locations = extractNormalizedLocations(update.locations);
        const diffs = extractNormalizedDiffs(update.content);
        const rawTitle = typeof update.title === "string" ? update.title : undefined;
        const payload: Record<string, unknown> = {
          toolCallId: String(update.toolCallId ?? ""),
          ...(typeof update.name === "string" ? { name: update.name } : {}),
          ...(rawTitle ? { title: normalizeTitlePaths(rawTitle) } : {}),
          ...(typeof update.kind === "string" ? { kind: update.kind } : {}),
          ...(typeof update.status === "string" ? { status: update.status } : {}),
          ...(locations.length > 0 ? { locations } : {}),
          ...(diffs.length > 0 ? { diffs } : {}),
          ...(update.rawInput && typeof update.rawInput === "object"
            ? { rawInput: boundToolIoValue(update.rawInput) }
            : {}),
          ...(update.rawOutput !== undefined ? { rawOutput: boundToolIoValue(update.rawOutput) } : {}),
        };
        this.appendAndBroadcast(
          runtime.threadId,
          runtime.segmentId,
          su === "tool_call" ? "tool_call" : "tool_call_update",
          payload,
        );
        break;
      }
      case "usage_update": {
        const used = typeof update.used === "number" ? update.used : undefined;
        const size = typeof update.size === "number" ? update.size : undefined;
        runtime.config.contextUsed = used;
        runtime.config.contextSize = size;
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "usage_update", {
          ...(used !== undefined ? { used } : {}),
          ...(size !== undefined ? { size } : {}),
        });
        break;
      }
      case "available_commands_update": {
        const rawCmds = Array.isArray(update.availableCommands) ? update.availableCommands : [];
        const commands: SlashCommandInfo[] = rawCmds
          .filter((c): c is Record<string, unknown> => typeof c === "object" && c !== null && typeof c.name === "string")
          .map((c) => ({
            name: String(c.name),
            ...(typeof c.description === "string" ? { description: c.description } : {}),
          }));
        runtime.config.availableCommands = commands;
        this.journal.updateConfig(runtime.threadId, runtime.config);
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "commands_update", { commands });
        break;
      }
      case "session_info_update": {
        if (typeof update.title === "string" && update.title.trim().length > 0) {
          const title = update.title.trim();
          // Never allow an injected handoff context wrapper or a post-handoff segment
          // to clobber an already-established thread title.
          if (title.includes("<kiteon_handoff_context>") || title.includes("</kiteon_handoff_context>")) {
            break;
          }
          if (this.journal.isUserRenamed(runtime.threadId)) {
            break;
          }
          const segments = this.journal.getSegments(runtime.threadId);
          const currentThread = this.journal.getThread(runtime.threadId);
          const defaultLeaf = currentThread ? pathLeaf(currentThread.cwd) : "";
          const hasEstablishedTitle =
            Boolean(currentThread?.title) && currentThread!.title !== defaultLeaf;
          if (segments.length > 1 && hasEstablishedTitle) {
            break;
          }
          const updated = this.journal.updateThread(runtime.threadId, { title });
          this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "session_info", { title });
          this.broadcastThreadUpdated(updated);
        }
        break;
      }
      case "current_mode_update": {
        if (typeof update.currentModeId === "string") {
          runtime.config.currentModeId = update.currentModeId;
          this.journal.updateConfig(runtime.threadId, runtime.config);
          this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "config_update", { ...runtime.config });
        }
        break;
      }
      case "config_option_update": {
        if (Array.isArray(update.configOptions)) {
          runtime.config.configOptions = mergeConfigOptions(
            runtime.config.configOptions,
            parseConfigOptions(update.configOptions),
          );
          const modelOpt = runtime.config.configOptions.find((o) => o.id === "model" || o.category === "model");
          if (modelOpt?.currentValue) {
            runtime.config.currentModelId = modelOpt.currentValue;
          }
          const modeOpt = runtime.config.configOptions.find((o) => o.id === "mode" || o.category === "mode");
          if (modeOpt?.currentValue) {
            runtime.config.currentModeId = modeOpt.currentValue;
          }
          this.journal.updateConfig(runtime.threadId, runtime.config);
          this.recordEngineCatalog(runtime.engineId, runtime.config);
          this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "config_update", { ...runtime.config });
        }
        break;
      }
      default:
        break;
    }
  }

  private cancelAllPendingPermissions(runtime: ThreadRuntime, silent = false): void {
    for (const [requestId, entry] of runtime.pendingPermissions.entries()) {
      runtime.pendingPermissions.delete(requestId);
      entry.resolve({ outcome: "cancelled" });
      if (!silent && this.journal.getThread(runtime.threadId)) {
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_resolved", {
          requestId,
          outcome: "cancelled",
        });
      }
    }
  }

  private appendAndBroadcast(
    threadId: string,
    segmentId: string,
    kind: ThreadEventKind,
    payload: Record<string, unknown>,
  ): EventRecord {
    const event = this.journal.appendEvent(threadId, segmentId, kind, payload);
    const subs = this.subscribers.get(threadId);
    if (subs) {
      const msg: DaemonMessage = { type: "event", event };
      for (const sub of subs) {
        sub.send(msg);
      }
    }
    return event;
  }

  private broadcastThreadUpdated(thread: ThreadSummary): void {
    const msg: DaemonMessage = { type: "thread_updated", thread };
    for (const sub of this.allSubscribers) {
      sub.send(msg);
    }
  }

  private broadcastThreadDeleted(threadId: string): void {
    const msg: DaemonMessage = { type: "thread_deleted", threadId };
    for (const sub of this.allSubscribers) {
      sub.send(msg);
    }
  }

  private broadcastEnginesUpdated(): void {
    const { engines, defaultEngineId } = this.listEngines();
    const msg: DaemonMessage = { type: "engines_updated", engines, defaultEngineId };
    for (const sub of this.allSubscribers) {
      sub.send(msg);
    }
  }
}

function extractChunkText(content: unknown): string {
  if (typeof content === "string") return content;
  if (content && typeof content === "object" && typeof (content as Record<string, unknown>).text === "string") {
    return (content as Record<string, unknown>).text as string;
  }
  return "";
}

function extractNormalizedLocations(rawLocations: unknown): string[] {
  if (!Array.isArray(rawLocations)) return [];
  const out: string[] = [];
  for (const item of rawLocations) {
    if (item && typeof item === "object" && typeof (item as Record<string, unknown>).path === "string") {
      out.push(normalizeAgentPath((item as Record<string, unknown>).path as string));
    }
  }
  return out;
}

const MAX_TOOL_IO_JSON_BYTES = 128 * 1024;
const MAX_LIVE_CHUNK_UTF8_BYTES = 512 * 1024;
const MAX_DIFF_TEXT_UTF8_BYTES = 512 * 1024;
const MAX_TOTAL_DIFFS_UTF8_BYTES = 1536 * 1024;
// Keep sync_batch plaintext well below the 12 MiB LAN/Relay ciphertext frame cap
// (base64 AES-256-GCM expansion is ~1.34x plaintext size).
const MAX_SYNC_BATCH_JSON_BYTES = 6 * 1024 * 1024;

function truncateByUtf8Bytes(text: string, maxBytes: number): string {
  if (Buffer.byteLength(text, "utf8") <= maxBytes) return text;
  // Binary search UTF-16 index whose UTF-8 byte length <= maxBytes without splitting surrogates.
  let lo = 0;
  let hi = text.length;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    let sliceEnd = mid;
    if (sliceEnd > 0) {
      const c = text.charCodeAt(sliceEnd - 1);
      if (c >= 0xd800 && c <= 0xdbff) sliceEnd -= 1;
    }
    if (Buffer.byteLength(text.slice(0, sliceEnd), "utf8") <= maxBytes) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  let end = lo;
  if (end > 0) {
    const c = text.charCodeAt(end - 1);
    if (c >= 0xd800 && c <= 0xdbff) end -= 1;
  }
  return `${text.slice(0, end)}\n... [truncated by Kiteon daemon]`;
}

function splitTextByUtf8Bytes(text: string, maxBytes: number): string[] {
  if (Buffer.byteLength(text, "utf8") <= maxBytes) return [text];
  const chunks: string[] = [];
  let offset = 0;
  while (offset < text.length) {
    let lo = offset + 1;
    let hi = Math.min(text.length, offset + maxBytes);
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      let candidate = mid;
      const prev = text.charCodeAt(candidate - 1);
      if (prev >= 0xd800 && prev <= 0xdbff && candidate > offset + 1) candidate -= 1;
      if (Buffer.byteLength(text.slice(offset, candidate), "utf8") <= maxBytes) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    let end = lo;
    if (end > offset + 1) {
      const prev = text.charCodeAt(end - 1);
      if (prev >= 0xd800 && prev <= 0xdbff) end -= 1;
    }
    if (end <= offset) end = Math.min(text.length, offset + 1);
    chunks.push(text.slice(offset, end));
    offset = end;
  }
  return chunks;
}

function boundToolIoValue(value: unknown): unknown {
  let serialized: string | undefined;
  try {
    serialized = JSON.stringify(value);
  } catch {
    return { truncated: true, preview: "[unserializable tool payload]" };
  }
  if (typeof serialized !== "string") return undefined;
  const byteLen = Buffer.byteLength(serialized, "utf8");
  if (byteLen <= MAX_TOOL_IO_JSON_BYTES) return value;
  return {
    truncated: true,
    originalBytes: byteLen,
    preview: serialized.slice(0, 4096),
  };
}

function compactOversizedEventForSync(ev: EventRecord, maxBytes: number): EventRecord {
  const payload: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(ev.payload)) {
    if (k === "rawInput" || k === "rawOutput") {
      payload[k] = { truncated: true, reason: "omitted_oversized_sync_payload" };
    } else if (typeof v === "string" && Buffer.byteLength(v, "utf8") > 32 * 1024) {
      payload[k] = truncateByUtf8Bytes(v, 32 * 1024);
    } else if (k === "locations" && Array.isArray(v)) {
      payload[k] = v.slice(0, 32);
    } else if (k === "commands" && Array.isArray(v)) {
      payload[k] = v.slice(0, 64);
    } else if (k === "options" && Array.isArray(v)) {
      payload[k] = v.slice(0, 16);
    } else if (k === "diffs" && Array.isArray(v)) {
      payload[k] = v.slice(0, 4).map((d) =>
        d && typeof d === "object"
          ? {
              path: typeof (d as Record<string, unknown>).path === "string" ? (d as Record<string, unknown>).path : "",
              ...(typeof (d as Record<string, unknown>).oldText === "string"
                ? { oldText: truncateByUtf8Bytes((d as Record<string, unknown>).oldText as string, 16 * 1024) }
                : {}),
              newText:
                typeof (d as Record<string, unknown>).newText === "string"
                  ? truncateByUtf8Bytes((d as Record<string, unknown>).newText as string, 16 * 1024)
                  : "",
            }
          : null,
      ).filter((x): x is NonNullable<typeof x> => x !== null);
    } else {
      payload[k] = v;
    }
  }
  const compacted: EventRecord = { ...ev, payload };
  if (Buffer.byteLength(JSON.stringify(compacted), "utf8") + 1 <= maxBytes) {
    return compacted;
  }
  // Last-resort guaranteed-small shell so sync_batch never silently drops the latest event.
  return {
    ...ev,
    payload: {
      truncated: true,
      ...(typeof ev.payload.toolCallId === "string" ? { toolCallId: ev.payload.toolCallId } : {}),
      ...(typeof ev.payload.title === "string" ? { title: truncateByUtf8Bytes(ev.payload.title, 512) } : {}),
      ...(typeof ev.payload.status === "string" ? { status: ev.payload.status } : {}),
      ...(typeof ev.payload.text === "string" ? { text: truncateByUtf8Bytes(ev.payload.text, 2048) } : {}),
    },
  };
}

function boundSyncBatchEvents(events: EventRecord[], maxBytes: number): EventRecord[] {
  if (events.length === 0) return events;
  const selectedReversed: EventRecord[] = [];
  let usedBytes = 0;

  for (let i = events.length - 1; i >= 0; i -= 1) {
    let ev = events[i]!;
    let evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8") + 1;
    if (evBytes > maxBytes) {
      ev = compactOversizedEventForSync(ev, Math.max(4096, maxBytes));
      evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8") + 1;
    }
    if (usedBytes + evBytes > maxBytes) {
      if (selectedReversed.length === 0) {
        // Always include at least the compacted latest event rather than dropping it while advancing latestSeq.
        selectedReversed.push(compactOversizedEventForSync(ev, 4096));
      }
      break;
    }
    selectedReversed.push(ev);
    usedBytes += evBytes;
  }

  selectedReversed.reverse();
  return selectedReversed;
}

function extractNormalizedDiffs(rawContent: unknown): DiffContent[] {
  if (!Array.isArray(rawContent)) return [];
  const diffs: DiffContent[] = [];
  let totalBytes = 0;
  for (const item of rawContent) {
    if (!item || typeof item !== "object") continue;
    const obj = item as Record<string, unknown>;
    if (obj.type === "diff" && typeof obj.path === "string" && typeof obj.newText === "string") {
      const oldText =
        typeof obj.oldText === "string" ? truncateByUtf8Bytes(obj.oldText, MAX_DIFF_TEXT_UTF8_BYTES) : undefined;
      const newText = truncateByUtf8Bytes(obj.newText, MAX_DIFF_TEXT_UTF8_BYTES);
      const addedBytes =
        (oldText !== undefined ? Buffer.byteLength(oldText, "utf8") : 0) + Buffer.byteLength(newText, "utf8");
      if (diffs.length > 0 && totalBytes + addedBytes > MAX_TOTAL_DIFFS_UTF8_BYTES) {
        break;
      }
      totalBytes += addedBytes;
      diffs.push({
        path: normalizeAgentPath(obj.path),
        ...(oldText !== undefined ? { oldText } : {}),
        newText,
      });
    }
  }
  return diffs;
}

function normalizeTitlePaths(title: string): string {
  return title.replace(/\/([A-Za-z]):\//g, (_, drive: string) => `${drive.toUpperCase()}:/`);
}

function parseConfigOptions(raw: unknown[]): ConfigOption[] {
  const out: ConfigOption[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const obj = item as Record<string, unknown>;
    if (typeof obj.id !== "string" || typeof obj.name !== "string") continue;
    const opts = Array.isArray(obj.options)
      ? obj.options
          .filter((o): o is Record<string, unknown> => typeof o === "object" && o !== null && typeof o.value === "string")
          .map((o) => ({
            value: String(o.value),
            name: String(o.name ?? o.value),
            ...(typeof o.description === "string" ? { description: o.description } : {}),
          }))
      : [];
    out.push({
      id: obj.id,
      name: obj.name,
      ...(typeof obj.category === "string" ? { category: obj.category } : {}),
      currentValue: typeof obj.currentValue === "string" ? obj.currentValue : "",
      options: opts,
    });
  }
  return out;
}

function mergeConfigOptions(existing: ConfigOption[], incoming: ConfigOption[]): ConfigOption[] {
  if (existing.length === 0) return incoming;
  if (incoming.length === 0) return existing;
  const byId = new Map<string, ConfigOption>();
  for (const opt of existing) {
    byId.set(opt.id, opt);
  }
  for (const opt of incoming) {
    const prev = byId.get(opt.id);
    if (!prev) {
      byId.set(opt.id, opt);
    } else {
      const mergedCategory = opt.category ?? prev.category;
      const isModelOpt = opt.id === "model" || mergedCategory === "model";
      let mergedOptions: ConfigOptionValue[];
      if (opt.options.length === 0) {
        mergedOptions = prev.options;
      } else if (isModelOpt && prev.options.length > 1 && opt.options.length === 1) {
        // Guard against ACP adapters returning only `[currentModel]` on set_config_option.
        const single = opt.options[0]!;
        const idx = prev.options.findIndex((o) => o.value === single.value);
        if (idx >= 0) {
          mergedOptions = prev.options.map((o, i) => (i === idx ? { ...o, ...single } : o));
        } else {
          mergedOptions = [...prev.options, single];
        }
      } else {
        mergedOptions = opt.options;
      }
      byId.set(opt.id, {
        id: opt.id,
        name: opt.name || prev.name,
        ...(mergedCategory ? { category: mergedCategory } : {}),
        currentValue: opt.currentValue || prev.currentValue,
        options: mergedOptions,
      });
    }
  }
  return Array.from(byId.values());
}

function mergeEarlyConfigNotifications(
  config: SessionConfigSnapshot,
  notifications: JsonRpcNotification[],
): void {
  for (const notif of notifications) {
    if (notif.method !== "session/update") continue;
    const update = notif.params?.update as Record<string, unknown> | undefined;
    if (!update || typeof update !== "object") continue;
    if (update.sessionUpdate === "config_option_update" && Array.isArray(update.configOptions)) {
      config.configOptions = mergeConfigOptions(config.configOptions, parseConfigOptions(update.configOptions));
      const modelOpt = config.configOptions.find((o) => o.id === "model" || o.category === "model");
      if (modelOpt?.currentValue) config.currentModelId = modelOpt.currentValue;
      const modeOpt = config.configOptions.find((o) => o.id === "mode" || o.category === "mode");
      if (modeOpt?.currentValue) config.currentModeId = modeOpt.currentValue;
    } else if (update.sessionUpdate === "current_mode_update" && typeof update.currentModeId === "string") {
      config.currentModeId = update.currentModeId;
    }
  }
}

function extractEngineModelCatalog(
  config: SessionConfigSnapshot,
  rawSessionRes?: Record<string, unknown>,
): { models: ConfigOptionValue[]; defaultModelId?: string } {
  const models: ConfigOptionValue[] = [];
  const seen = new Set<string>();
  const add = (value: string, name?: string, description?: string) => {
    const cleanVal = value.trim();
    if (!cleanVal || seen.has(cleanVal)) return;
    seen.add(cleanVal);
    models.push({
      value: cleanVal,
      name: name && name.trim().length > 0 ? name.trim() : cleanVal,
      ...(description && description.trim().length > 0 ? { description: description.trim() } : {}),
    });
  };

  const modelOpt = config.configOptions.find((o) => o.id === "model" || o.category === "model");
  if (modelOpt && modelOpt.options.length > 0) {
    // Prefer the canonical `configOptions` model list accepted by `session/set_config_option`
    // rather than merging legacy/duplicate `models.availableModels` tier variants.
    for (const o of modelOpt.options) {
      add(o.value, o.name, o.description);
    }
  }

  const rawModelsObj = rawSessionRes?.models as Record<string, unknown> | undefined;
  if (
    models.length === 0 &&
    rawModelsObj &&
    typeof rawModelsObj === "object" &&
    Array.isArray(rawModelsObj.availableModels)
  ) {
    for (const item of rawModelsObj.availableModels) {
      if (!item || typeof item !== "object") continue;
      const obj = item as Record<string, unknown>;
      const id = typeof obj.modelId === "string" ? obj.modelId : typeof obj.id === "string" ? obj.id : "";
      if (id) {
        add(
          id,
          typeof obj.name === "string" ? obj.name : id,
          typeof obj.description === "string" ? obj.description : undefined,
        );
      }
    }
  }

  const defaultModelId =
    modelOpt?.currentValue ||
    (typeof rawModelsObj?.currentModelId === "string" ? rawModelsObj.currentModelId : undefined) ||
    config.currentModelId;
  if (defaultModelId && !seen.has(defaultModelId)) {
    add(defaultModelId, defaultModelId);
  }
  return {
    models,
    ...(defaultModelId ? { defaultModelId } : {}),
  };
}

function extractInitialConfig(newSessionRes: Record<string, unknown>): SessionConfigSnapshot {
  const modelsObj = newSessionRes.models as Record<string, unknown> | undefined;
  const modesObj = newSessionRes.modes as Record<string, unknown> | undefined;
  const configOptions = Array.isArray(newSessionRes.configOptions)
    ? parseConfigOptions(newSessionRes.configOptions)
    : [];
  // Synthesize a `model` configOption when an ACP agent reports `models.availableModels` without duplicating it in `configOptions`.
  if (
    !configOptions.some((o) => o.id === "model" || o.category === "model") &&
    modelsObj &&
    typeof modelsObj === "object" &&
    Array.isArray(modelsObj.availableModels) &&
    modelsObj.availableModels.length > 0
  ) {
    const synthesizedOpts: ConfigOptionValue[] = [];
    for (const item of modelsObj.availableModels) {
      if (!item || typeof item !== "object") continue;
      const obj = item as Record<string, unknown>;
      const id = typeof obj.modelId === "string" ? obj.modelId : typeof obj.id === "string" ? obj.id : "";
      if (!id) continue;
      synthesizedOpts.push({
        value: id,
        name: typeof obj.name === "string" ? obj.name : id,
        ...(typeof obj.description === "string" ? { description: obj.description } : {}),
      });
    }
    if (synthesizedOpts.length > 0) {
      configOptions.push({
        id: "model",
        name: "Model",
        category: "model",
        currentValue:
          typeof modelsObj.currentModelId === "string" && modelsObj.currentModelId
            ? modelsObj.currentModelId
            : synthesizedOpts[0]!.value,
        options: synthesizedOpts,
      });
    }
  }
  const modelOpt = configOptions.find((o) => o.id === "model" || o.category === "model");
  const modeOpt = configOptions.find((o) => o.id === "mode" || o.category === "mode");
  const currentModelId =
    typeof modelsObj?.currentModelId === "string"
      ? modelsObj.currentModelId
      : modelOpt?.currentValue || undefined;
  const currentModeId =
    typeof modesObj?.currentModeId === "string"
      ? modesObj.currentModeId
      : modeOpt?.currentValue || undefined;
  return {
    ...(currentModelId ? { currentModelId } : {}),
    ...(currentModeId ? { currentModeId } : {}),
    configOptions,
    availableCommands: [],
  };
}

function pathLeaf(canonicalPath: string): string {
  const parts = canonicalPath.split("/").filter(Boolean);
  return parts.length > 0 ? parts[parts.length - 1]! : "Workspace";
}
