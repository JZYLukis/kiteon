import { asRecord, BridgePermissionMediator, BridgeThreadTimeline, ConnectorManifestV1, createBridgeError } from "@kiteon/bridge-sdk";
import {
  BackendConnectionHealth, BUILTIN_CONNECTOR_MANIFESTS, ClientSubscriber, CreateWorkspaceOptions,
  DaemonIdentityHost, EngineListResult, IdentityAndTrustStore, IssuedPairingToken,
  KiteonDaemonIdentityHost, KiteonSessionBackend, PermissionReplyExtra, QueueActionOptions,
  QueueActionResult, SendPromptOptions, SkipAsyncQuestionResult, SwitchEngineResult,
  ThreadSyncBatchMessage, WorkspaceChangesOptions, WorkspaceFileDiffOptions,
} from "@kiteon/daemon";
import {
  BackendCapabilitiesSnapshot, EngineSegment, PromptImageAttachment, SessionConfigSnapshot,
  ThreadHistoryPage, ThreadSummary, UsageReportSnapshot, WorkspaceChangesSnapshot,
  WorkspaceDescriptor, WorkspaceDirectorySnapshot, WorkspaceFileDiffResult,
} from "@kiteon/protocol";
import { OrcaCatalogCache } from "./orca-catalog.js";
import { buildCancelEnvelope, buildSetOptionEnvelope, OrcaOperationTracker } from "./orca-mutation.js";
import { classifyOrcaEndpointKind, readOrcaPairingCredentials, runOrcaPairingHandshake, saveOrcaPairingCredentials } from "./orca-pairing.js";
import {
  buildOrcaCapabilitiesSnapshot, createOrcaThreadQueueState,
  executeOrcaQueueAction, executeSkipAsyncQuestion,
  projectAsyncQuestionFromStatus, resetOrcaThreadQueueState,
} from "./orca-queue.js";
import {
  executeOrcaArchiveWorkspace, executeOrcaCreateThread, executeOrcaCreateWorkspace,
  executeOrcaDeleteThread, executeOrcaRenameThread, executeOrcaRenameWorkspace,
  executeOrcaSendPrompt, OrcaCrudDeps,
} from "./orca-session-ops.js";
import {
  BridgedOrcaThread, emitAsyncQuestionUpdated, executeOrcaReplyPermission,
  handleJournalStreamEvent, OrcaStreamDeps, syncThreadStatusDerivedState,
} from "./orca-stream.js";
import { buildSessionConfigSnapshot, decodeCasRequestId, OrcaTextAppendReader } from "./orca-translator.js";
import { OrcaSubscriptionHandle, OrcaTransport, OrcaWebSocketFactory } from "./orca-transport.js";
import { OrcaCipherSuite, OrcaPairingCredentials, OrcaSessionOptionsResult } from "./orca-types.js";
import {
  broadcastEnginesUpdated, broadcastWorkspacesUpdated, diffAndBroadcastThreads,
  snapshotThreadDigests, snapshotWorkspacesKey,
} from "./orca-events.js";
import { assertOrcaMutationAccepted, mapOrcaBridgeError } from "./orca-rpc-helpers.js";
import { fetchOrcaWorkspaceChanges, fetchOrcaWorkspaceFileDiff } from "./orca-workspace-diff.js";

export { runOrcaPairingHandshake };
export const KITEON_CONNECTOR_MANIFEST: ConnectorManifestV1 = BUILTIN_CONNECTOR_MANIFESTS.orca;
/** Grace window (15s) before transient transport disconnects surface as CONNECTOR_OFFLINE. */
const HARD_OFFLINE_MS = 15_000;
const MAX_IDLE_THREADS = 32;

export interface OrcaBridgeOptions {
  dataDir: string;
  daemonName?: string;
  identityHost?: KiteonDaemonIdentityHost;
  orcaUrl?: string;
  allowInsecureRemote?: boolean;
  allowUnpaired?: boolean;
  defaultEngineId?: string;
  includeBotHome?: boolean;
  webSocketFactory?: OrcaWebSocketFactory;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}

export class OrcaBridgeBackend implements KiteonSessionBackend {
  readonly identityHost: KiteonDaemonIdentityHost;
  private readonly dataDir: string;
  private readonly creds: OrcaPairingCredentials | null;
  private readonly hasExplicitEndpointOverride: boolean;
  private readonly unpaired: boolean;
  private readonly transport: OrcaTransport | null;
  private readonly catalog = new OrcaCatalogCache();
  private readonly operations: OrcaOperationTracker;
  private readonly permissionMediator = new BridgePermissionMediator();
  private readonly threads = new Map<string, BridgedOrcaThread>();
  private readonly clients = new Set<ClientSubscriber>();
  private readonly globalSubs: OrcaSubscriptionHandle[] = [];
  private readonly includeBotHome: boolean;
  private readonly defaultEngineId?: string;
  private readonly onLog?: (level: "info" | "warn" | "error", message: string) => void;
  private readonly streamDeps: OrcaStreamDeps;

  private hostCapabilities: string[] = [];
  private disconnectedAt: number | null = null;
  private authFailed = false;
  private started = false;
  private shuttingDown = false;
  private authEpoch = 0;
  private statusRetryTimer: NodeJS.Timeout | null = null;

  constructor(options: OrcaBridgeOptions, creds: OrcaPairingCredentials | null) {
    this.dataDir = options.dataDir;
    this.creds = creds;
    this.hasExplicitEndpointOverride = Boolean(options.orcaUrl);
    this.unpaired = creds === null;
    this.includeBotHome = options.includeBotHome ?? true;
    this.defaultEngineId = options.defaultEngineId;
    this.onLog = options.onLog;
    this.identityHost = options.identityHost ?? new DaemonIdentityHost(options.dataDir, options.daemonName ?? "Kiteon Host");
    this.operations = new OrcaOperationTracker(options.dataDir);
    this.streamDeps = {
      permissionMediator: this.permissionMediator,
      buildThreadSummary: (state) => this.buildThreadSummaryForState(state),
      buildSegments: (state) => this.buildSegmentsForState(state),
      isThreadRunning: (tid) => this.catalog.isSessionRunning(tid),
      getSteeringMode: (tid, stMode) => this.catalog.getSteeringModeForSession(tid, stMode),
      requestResubscribe: (state) => { void this.attachThreadSubscription(state, false).catch(() => undefined); },
      onLog: options.onLog,
    };
    this.transport = creds
      ? new OrcaTransport({
          endpoint: options.orcaUrl || creds.endpoint,
          pinnedHostPublicKeyB64: creds.hostPublicKeyB64,
          auth: {
            authKind: creds.authKind,
            deviceToken: creds.deviceToken,
            deviceId: creds.deviceId,
            deviceEd25519PrivateKeyB64: creds.deviceEd25519PrivateKeyB64,
          },
          allowInsecureRemote: options.allowInsecureRemote,
          preferredCipher: creds.preferredCipher,
          webSocketFactory: options.webSocketFactory,
          onAuthenticated: (status, cipher) => {
            const wasHardOffline = this.authFailed || (this.disconnectedAt !== null && Date.now() - this.disconnectedAt >= HARD_OFFLINE_MS);
            this.disconnectedAt = null;
            this.authFailed = false;
            this.authEpoch += 1;
            this.clearStatusRetryTimer();
            if (status !== null) {
              this.hostCapabilities = status.capabilities ?? [];
              this.persistPreferredCipherIfChanged(status.capabilities, cipher);
            } else {
              // Transient status.get failure must keep previously negotiated capabilities.
              this.scheduleStatusCapabilitiesRetry(this.authEpoch, cipher);
            }
            if (this.started) void this.handleReconnect(wasHardOffline);
          },
          onDisconnected: (_reason, authFailed) => {
            this.authEpoch += 1;
            this.clearStatusRetryTimer();
            if (authFailed) this.authFailed = true;
            if (this.disconnectedAt === null) this.disconnectedAt = Date.now();
          },
          onLog: options.onLog,
        })
      : null;
  }

  private persistPreferredCipherIfChanged(capabilities: readonly string[] | undefined, activeCipher: OrcaCipherSuite): void {
    if (!this.creds) return;
    const hostSupportsGcm = capabilities?.includes("pairing.e2ee-v2-aes256gcm.v1") === true;
    const nextPreferred: OrcaCipherSuite = hostSupportsGcm ? "aes-256-gcm" : activeCipher;
    if (nextPreferred === this.creds.preferredCipher) return;
    this.creds.preferredCipher = nextPreferred;
    this.creds.updatedAt = Date.now();
    try {
      saveOrcaPairingCredentials(this.dataDir, this.creds);
    } catch (err) {
      this.onLog?.("warn", `Failed to persist updated preferredCipher: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  get identityStore(): IdentityAndTrustStore { return this.identityHost.identityStore; }
  issuePairingToken(ttlMs?: number): IssuedPairingToken { return this.identityHost.issuePairingToken(ttlMs); }
  hasValidPairingTokenId(candidateTokenId: string): boolean { return this.identityHost.hasValidPairingTokenId(candidateTokenId); }
  verifyAndConsumePairingProof(id: string, hash: Uint8Array, proof: Uint8Array): boolean {
    return this.identityHost.verifyAndConsumePairingProof(id, hash, proof);
  }

  private clearStatusRetryTimer(): void {
    if (this.statusRetryTimer) { clearTimeout(this.statusRetryTimer); this.statusRetryTimer = null; }
  }

  private scheduleStatusCapabilitiesRetry(epoch: number, cipher: OrcaCipherSuite): void {
    if (this.shuttingDown || !this.transport) return;
    this.clearStatusRetryTimer();
    const transport = this.transport;
    this.statusRetryTimer = setTimeout(() => {
      this.statusRetryTimer = null;
      if (this.shuttingDown || epoch !== this.authEpoch || transport.currentState !== "authenticated") return;
      void transport.call<{ capabilities?: string[] }>("status.get", { probe: false }, { timeoutMs: 4_000 })
        .then((status) => {
          if (this.shuttingDown || epoch !== this.authEpoch || !status) return;
          this.hostCapabilities = status.capabilities ?? this.hostCapabilities;
          this.persistPreferredCipherIfChanged(status.capabilities, cipher);
          const eng = this.listEngines();
          broadcastEnginesUpdated(this.clients, eng.engines, eng.defaultEngineId);
        })
        .catch(() => undefined);
    }, 1_500);
    this.statusRetryTimer.unref();
  }

  async start(): Promise<void> {
    if (!this.transport) return;
    const status = await this.transport.connect(6_000);
    if (status !== null) {
      this.hostCapabilities = status.capabilities ?? [];
    }
    await this.catalog.refreshLightweight(this.transport);
    await this.attachGlobalSubscriptions();
    this.started = true;
    void this.catalog.probeModels(this.transport, { force: false }).catch(() => undefined);
    this.catalog.triggerBackgroundUsageRefresh(this.transport, false);
    void this.syncDirectEndpointIfChanged();
  }

  private async attachGlobalSubscriptions(): Promise<void> {
    if (!this.transport) return;
    for (const h of this.globalSubs.splice(0)) await h.unsubscribe().catch(() => undefined);
    const [clientEv, statusEv, tabsEv] = await Promise.allSettled([
      this.transport.subscribe("runtime.clientEvents.subscribe", {}, (ev) => {
        if (asRecord(ev)?.type === "endpointsChanged") void this.syncDirectEndpointIfChanged();
      }),
      this.transport.subscribe("agentSession.subscribeStatus", {}, (ev) => {
        const prev = snapshotThreadDigests(this.catalog.listVisibleThreads(this.includeBotHome));
        for (const tid of this.catalog.applyStatusEvent(ev)) this.syncStatusDerivedState(tid);
        diffAndBroadcastThreads(this.clients, prev, this.catalog.listVisibleThreads(this.includeBotHome));
      }),
      this.transport.subscribe("session.tabs.subscribeAll", { scope: "agent-sessions" }, (ev) => {
        const rec = asRecord(ev);
        const snapshots = Array.isArray(rec?.snapshots) ? rec.snapshots : [];
        if (rec?.replaceAll === true || snapshots.length > 0) {
          const prev = snapshotThreadDigests(this.catalog.listVisibleThreads(this.includeBotHome));
          const prevWs = snapshotWorkspacesKey(this.catalog, this.includeBotHome);
          this.catalog.applyTabsSnapshots(snapshots as never[], rec?.replaceAll === true);
          diffAndBroadcastThreads(this.clients, prev, this.catalog.listVisibleThreads(this.includeBotHome));
          if (snapshotWorkspacesKey(this.catalog, this.includeBotHome) !== prevWs) {
            broadcastWorkspacesUpdated(this.clients, this.catalog.listProjectsAndWorkspaces(this.includeBotHome));
          }
        }
      }),
    ]);
    if (clientEv.status === "fulfilled") this.globalSubs.push(clientEv.value);
    if (statusEv.status === "fulfilled") this.globalSubs.push(statusEv.value);
    if (tabsEv.status === "fulfilled") this.globalSubs.push(tabsEv.value);
  }

  private buildThreadSummaryForState(state: BridgedOrcaThread): ThreadSummary {
    const existing = this.catalog.listVisibleThreads(this.includeBotHome).find((t) => t.threadId === state.threadId);
    if (existing) return { ...existing, latestSeq: state.timeline.latestSeq };
    const now = Date.now();
    return {
      threadId: state.threadId, title: state.threadId, cwd: "", activeSegmentId: "seg_1",
      activeEngineId: this.listEngines().defaultEngineId,
      status: state.pendingPermissions.size > 0 ? "waiting_permission" : "idle",
      latestSeq: state.timeline.latestSeq, createdAt: now, updatedAt: now,
    };
  }

  private buildSegmentsForState(state: BridgedOrcaThread): EngineSegment[] {
    const s = this.buildThreadSummaryForState(state);
    return [{ segmentId: "seg_1", engineId: s.activeEngineId, engineSessionId: state.threadId, cwd: s.cwd, startedAt: s.createdAt }];
  }

  private async handleReconnect(wasHardOffline = false): Promise<void> {
    if (!this.transport) return;
    try {
      const prevThreads = snapshotThreadDigests(this.catalog.listVisibleThreads(this.includeBotHome));
      this.catalog.statusBySessionId.clear();
      await this.catalog.refreshLightweight(this.transport);
      await this.attachGlobalSubscriptions();
      const toolOutputAppend = this.hostCapabilities.includes("agent-session.tool-output-append.v1");
      for (const t of this.threads.values()) {
        if (t.subscribers.size === 0) continue;
        if (t.toolOutputAppendEnabled !== toolOutputAppend) {
          t.textAppendReader = new OrcaTextAppendReader({ toolOutputAppend });
          t.toolOutputAppendEnabled = toolOutputAppend;
        }
        t.pendingDesyncReset = true;
        resetOrcaThreadQueueState(t.queueState);
        t.asyncQuestion = projectAsyncQuestionFromStatus(this.catalog.statusBySessionId.get(t.threadId));
        try {
          await this.attachThreadSubscription(t, false);
        } catch (err) {
          this.onLog?.("warn", `Orca reconnect resubscribe warning for ${t.threadId}: ${err instanceof Error ? err.message : String(err)}`);
        }
      }
      diffAndBroadcastThreads(this.clients, prevThreads, this.catalog.listVisibleThreads(this.includeBotHome));
      if (wasHardOffline || this.clients.size > 0) {
        const eng = this.listEngines();
        broadcastEnginesUpdated(this.clients, eng.engines, eng.defaultEngineId);
        broadcastWorkspacesUpdated(this.clients, this.catalog.listProjectsAndWorkspaces(this.includeBotHome));
      }
      void this.syncDirectEndpointIfChanged();
    } catch (err) {
      this.onLog?.("warn", `Orca reconnect resync warning: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  private async syncDirectEndpointIfChanged(): Promise<void> {
    if (!this.transport || !this.creds || this.hasExplicitEndpointOverride) return;
    const urls = await this.catalog.syncDirectEndpoints(this.transport);
    if (urls.length === 0) return;
    let currentUrl: URL;
    try { currentUrl = new URL(this.creds.endpoint); } catch { return; }
    const currentHost = currentUrl.hostname.toLowerCase();
    // Only update persisted endpoint on same-host AND same-protocol port change;
    // never hijack LAN pairing to 127.0.0.1 or downgrade wss:// to ws://.
    const candidate = urls.find((u) => {
      try {
        const parsed = new URL(u);
        return parsed.protocol === currentUrl.protocol && parsed.hostname.toLowerCase() === currentHost;
      } catch {
        return false;
      }
    });
    if (!candidate || candidate === this.creds.endpoint) return;
    try {
      this.transport.updateEndpoint(candidate);
      this.creds.endpoint = candidate;
      this.creds.endpointKind = classifyOrcaEndpointKind(candidate);
      this.creds.updatedAt = Date.now();
      saveOrcaPairingCredentials(this.dataDir, this.creds);
    } catch { /* ignore invalid advertised endpoint */ }
  }

  private requireWriteTransport(): OrcaTransport {
    if (this.unpaired || !this.transport) {
      throw createBridgeError("ORCA_UNPAIRED", "Orca is not paired yet. Paste an orca://pair code in the console.");
    }
    if (this.authFailed) throw createBridgeError("CONNECTOR_OFFLINE", "Orca authentication rejected; re-pair in console");
    if (this.disconnectedAt !== null) {
      if (Date.now() - this.disconnectedAt >= HARD_OFFLINE_MS) {
        throw createBridgeError("CONNECTOR_OFFLINE", "Orca host unreachable past grace window");
      }
      throw createBridgeError("ORCA_RECONNECTING", "Orca bridge is briefly re-syncing; please retry shortly");
    }
    return this.transport;
  }

  private async callRpc<T = unknown>(method: string, params: Record<string, unknown>, timeoutMs: number): Promise<T> {
    const transport = this.requireWriteTransport();
    try {
      return await transport.call<T>(method, params, { timeoutMs });
    } catch (err) {
      throw mapOrcaBridgeError(err);
    }
  }

  registerConnection(sub: ClientSubscriber): void { this.clients.add(sub); }
  unregisterConnection(sub: ClientSubscriber): void { this.clients.delete(sub); for (const t of this.threads.values()) t.subscribers.delete(sub); }

  getConnectionHealth(): BackendConnectionHealth {
    if (this.unpaired || !this.transport) return { ok: false, authRequired: true, error: "Orca is not paired yet (paste an orca://pair code in the console)" };
    if (this.authFailed) return { ok: false, authRequired: true, error: "Orca authentication rejected; re-pair in console" };
    if (this.disconnectedAt !== null && Date.now() - this.disconnectedAt >= HARD_OFFLINE_MS) {
      return { ok: false, authRequired: false, error: "Orca host unreachable past grace window" };
    }
    if (this.transport.currentState !== "authenticated") return { ok: false, authRequired: false, error: "Orca bridge is reconnecting" };
    return { ok: true, authRequired: false };
  }

  getCapabilities(): BackendCapabilitiesSnapshot {
    return buildOrcaCapabilitiesSnapshot({
      displayName: KITEON_CONNECTOR_MANIFEST.displayName,
      protocolSummary: KITEON_CONNECTOR_MANIFEST.protocolSummary,
      unpaired: this.unpaired,
      authFailed: this.authFailed,
      disconnectedAt: this.disconnectedAt,
      hardOfflineMs: HARD_OFFLINE_MS,
      hostCapabilities: this.hostCapabilities,
      hasAnySteering: this.catalog.hasAnySteeringCapability(),
    });
  }

  getWorkspaceChanges(options: WorkspaceChangesOptions): Promise<WorkspaceChangesSnapshot> {
    if (this.unpaired) return Promise.resolve({ supported: false, entries: [] });
    return fetchOrcaWorkspaceChanges({ catalog: this.catalog, callRpc: (m, p, t) => this.callRpc(m, p, t) }, options);
  }

  getWorkspaceFileDiff(options: WorkspaceFileDiffOptions): Promise<WorkspaceFileDiffResult> {
    return fetchOrcaWorkspaceFileDiff({ catalog: this.catalog, callRpc: (m, p, t) => this.callRpc(m, p, t) }, options);
  }

  listEngines(): EngineListResult {
    const engines = this.catalog.listEngines();
    const defaultEngineId = this.defaultEngineId && engines.some((e) => e.id === this.defaultEngineId) ? this.defaultEngineId : (engines[0]?.id ?? "");
    return { engines, defaultEngineId };
  }

  async probeEngineModels(options?: { engineId?: string; force?: boolean }): Promise<EngineListResult> {
    if (this.transport && !this.disconnectedAt && !this.authFailed) await this.catalog.probeModels(this.transport, options).catch(() => undefined);
    return this.listEngines();
  }

  listThreads(): ThreadSummary[] {
    if (this.unpaired) return [];
    if (this.authFailed) throw createBridgeError("CONNECTOR_OFFLINE", "Orca authentication rejected; re-pair in console");
    if (this.disconnectedAt !== null && Date.now() - this.disconnectedAt >= HARD_OFFLINE_MS) {
      throw createBridgeError("CONNECTOR_OFFLINE", "Orca host unreachable");
    }
    return this.catalog.listVisibleThreads(this.includeBotHome);
  }

  listWorkspaces(): WorkspaceDirectorySnapshot {
    if (this.unpaired) return { supported: false, projects: [], workspaces: [] };
    if (this.authFailed) throw createBridgeError("CONNECTOR_OFFLINE", "Orca authentication rejected; re-pair in console");
    if (this.disconnectedAt !== null && Date.now() - this.disconnectedAt >= HARD_OFFLINE_MS) {
      throw createBridgeError("CONNECTOR_OFFLINE", "Orca host unreachable");
    }
    return { supported: true, ...this.catalog.listProjectsAndWorkspaces(this.includeBotHome) };
  }

  private get crudDeps(): OrcaCrudDeps {
    return {
      catalog: this.catalog,
      clients: this.clients,
      getTransport: () => this.transport,
      getDefaultEngineId: () => this.listEngines().defaultEngineId,
      includeBotHome: this.includeBotHome,
      callRpc: (m, p, t) => this.callRpc(m, p, t),
      requireWriteTransport: () => this.requireWriteTransport(),
    };
  }

  createWorkspace(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor> {
    return executeOrcaCreateWorkspace(this.crudDeps, options);
  }

  renameWorkspace(workspaceId: string, titleInput: string): Promise<WorkspaceDescriptor> {
    return executeOrcaRenameWorkspace(this.crudDeps, workspaceId, titleInput);
  }

  archiveWorkspace(workspaceId: string): Promise<{ archived: true; workspaceId: string }> {
    return executeOrcaArchiveWorkspace(this.crudDeps, workspaceId);
  }

  createThread(cwdInput: string, engineId?: string, title?: string, modelId?: string, workspaceId?: string): Promise<ThreadSummary> {
    return executeOrcaCreateThread(this.crudDeps, cwdInput, engineId, title, modelId, workspaceId);
  }

  renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    return executeOrcaRenameThread(this.crudDeps, threadId, titleInput);
  }

  deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    return executeOrcaDeleteThread(this.crudDeps, threadId, async (tid) => {
      this.permissionMediator.clearThread(tid);
      const state = this.threads.get(tid);
      if (state) { await state.subHandle?.unsubscribe().catch(() => undefined); this.threads.delete(tid); }
    });
  }

  async switchEngine(): Promise<SwitchEngineResult> {
    throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Cross-engine handoff is not supported for Orca sessions");
  }

  private getOrCreateThreadState(threadId: string): BridgedOrcaThread {
    let state = this.threads.get(threadId);
    if (!state) {
      const toolOutputAppendEnabled = this.hostCapabilities.includes("agent-session.tool-output-append.v1");
      state = {
        threadId,
        timeline: new BridgeThreadTimeline({ syncEpochPrefix: "orca" }),
        subscribers: new Set(),
        attachGeneration: 0,
        desyncResubscribeAttempts: 0,
        textAppendReader: new OrcaTextAppendReader({ toolOutputAppend: toolOutputAppendEnabled }),
        toolOutputAppendEnabled,
        previousTextByItemId: new Map(),
        pendingPermissions: new Map(),
        activePermissionRequestIdByItemId: new Map(),
        resolvedPermissionRequestIdByItemId: new Map(),
        pendingDesyncReset: false,
        config: { currentModeId: "default", configOptions: [], availableCommands: [] },
        queueState: createOrcaThreadQueueState(),
        asyncQuestion: null,
      };
      this.threads.set(threadId, state);
    }
    return state;
  }

  private attachThreadSubscription(state: BridgedOrcaThread, isReconnect: boolean): Promise<void> {
    if (!this.transport) return Promise.resolve();
    if (state.attachInFlight) {
      return state.attachInFlight.then(() => {
        if (!state.subHandle && state.subscribers.size > 0 && this.threads.has(state.threadId)) {
          return this.attachThreadSubscription(state, isReconnect);
        }
        return undefined;
      });
    }
    if (!isReconnect) {
      state.pendingDesyncReset = true;
    }
    const gen = ++state.attachGeneration;
    const transport = this.transport;
    const task = (async () => {
      const prev = state.subHandle;
      state.subHandle = undefined;
      if (prev) await prev.unsubscribe().catch(() => undefined);
      const subCaps: Record<string, number> = {};
      if (this.hostCapabilities.includes("agent-session.text-append.v1")) subCaps.textAppend = 1;
      if (this.hostCapabilities.includes("agent-session.tool-output-append.v1")) { subCaps.textAppend = 1; subCaps.toolOutputAppend = 1; }
      const handle = await transport.subscribe(
        "agentSession.subscribe",
        { sessionId: state.threadId, ...(isReconnect && state.lastCursor ? { cursor: state.lastCursor } : {}), ...(Object.keys(subCaps).length > 0 ? { capabilities: subCaps } : {}) },
        (ev) => { handleJournalStreamEvent(state, ev, this.streamDeps); },
        "agentSession.unsubscribe",
        { sessionId: state.threadId },
      );
      if (state.attachGeneration !== gen || !this.threads.has(state.threadId)) {
        await handle.unsubscribe().catch(() => undefined);
        return;
      }
      state.subHandle = handle;
    })().finally(() => {
      if (state.attachInFlight === task) {
        state.attachInFlight = undefined;
      }
    });
    state.attachInFlight = task;
    return task;
  }

  private pruneIdleThreads(): void {
    let idleCount = 0;
    for (const t of this.threads.values()) {
      if (t.subscribers.size === 0 && !t.attachInFlight && t.pendingPermissions.size === 0) idleCount += 1;
    }
    if (idleCount <= MAX_IDLE_THREADS) return;
    for (const [id, t] of this.threads.entries()) {
      if (idleCount <= MAX_IDLE_THREADS) break;
      if (t.subscribers.size === 0 && !t.attachInFlight && t.pendingPermissions.size === 0) {
        this.threads.delete(id);
        idleCount -= 1;
      }
    }
  }

  private getCatalogModelsForThread(threadId: string) {
    const agent = this.catalog.listVisibleThreads(this.includeBotHome).find((t) => t.threadId === threadId)?.activeEngineId ?? this.listEngines().defaultEngineId;
    return this.catalog.modelsByAgent.get(agent);
  }

  private syncStatusDerivedState(threadId: string): void {
    const state = this.threads.get(threadId);
    if (!state) return;
    syncThreadStatusDerivedState(state, this.catalog.statusBySessionId.get(threadId), {
      isRunning: this.catalog.isSessionRunning(threadId),
      steeringMode: this.catalog.getSteeringModeForSession(threadId, state.steeringMode),
    });
  }

  async subscribeThread(threadId: string, afterSeq: number, sub: ClientSubscriber, syncEpoch?: string): Promise<ThreadSyncBatchMessage> {
    const state = this.getOrCreateThreadState(threadId);
    if (this.transport && !this.disconnectedAt && !this.authFailed) {
      const opts = await this.transport.call<OrcaSessionOptionsResult>("agentSession.options", { sessionId: threadId }, { timeoutMs: 4_000 }).catch(() => null);
      if (opts) {
        state.config = buildSessionConfigSnapshot(opts, undefined, this.getCatalogModelsForThread(threadId));
        if (opts.steering === "inject" || opts.steering === "queue") state.steeringMode = opts.steering;
      }
      if (!state.subHandle) await this.attachThreadSubscription(state, false).catch(() => undefined);
    }
    state.asyncQuestion = projectAsyncQuestionFromStatus(this.catalog.statusBySessionId.get(threadId));
    const batch = state.timeline.buildSyncBatch({
      thread: this.buildThreadSummaryForState(state), segments: this.buildSegmentsForState(state),
      afterSeq, clientSyncEpoch: syncEpoch, pendingPermissions: Array.from(state.pendingPermissions.values()), config: state.config,
    });
    const hydrated: ThreadSyncBatchMessage = {
      ...batch,
      ...(state.queueState.lastSnapshot ? { serverQueue: state.queueState.lastSnapshot } : {}),
      asyncQuestion: state.asyncQuestion,
    };
    // P1-5: register subscriber AFTER initial buildSyncBatch to prevent duplicate delivery from earlySubEvents.
    state.subscribers.add(sub);
    return hydrated;
  }

  async getThreadHistory(threadId: string, historyCursor: string, syncEpoch?: string): Promise<ThreadHistoryPage> {
    return this.getOrCreateThreadState(threadId).timeline.buildHistoryPage({ threadId, historyCursor, clientSyncEpoch: syncEpoch, label: "orca" });
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    const state = this.threads.get(threadId);
    if (!state) return;
    state.subscribers.delete(sub);
    if (state.subscribers.size === 0 && (state.subHandle || state.attachInFlight)) {
      state.attachGeneration += 1;
      state.pendingDesyncReset = true;
      resetOrcaThreadQueueState(state.queueState);
      const handle = state.subHandle;
      state.subHandle = undefined;
      if (handle) void handle.unsubscribe().catch(() => undefined);
    }
    this.pruneIdleThreads();
  }

  sendPrompt(threadId: string, text: string, clientMessageId?: string, attachments?: PromptImageAttachment[], options?: SendPromptOptions): Promise<{ accepted: true }> {
    return executeOrcaSendPrompt({
      transport: this.requireWriteTransport(),
      operations: this.operations,
      hostCapabilities: this.hostCapabilities,
      threadId,
      text,
      clientMessageId,
      attachments,
      options,
    });
  }

  performQueueAction(threadId: string, options: QueueActionOptions): Promise<QueueActionResult> {
    const state = this.threads.get(threadId);
    return executeOrcaQueueAction(threadId, state?.queueState ?? createOrcaThreadQueueState(), options, {
      callRpc: (m, p, t) => this.callRpc(m, p, t),
      isRunning: () => this.catalog.isSessionRunning(threadId),
      getSteeringMode: () => this.catalog.getSteeringModeForSession(threadId, state?.steeringMode),
      hostCapabilities: this.hostCapabilities,
    });
  }

  skipAsyncQuestion(threadId: string, itemId: string): Promise<SkipAsyncQuestionResult> {
    const state = this.threads.get(threadId);
    return executeSkipAsyncQuestion(threadId, itemId, (m, p, t) => this.callRpc(m, p, t), () => {
      const st = this.catalog.statusBySessionId.get(threadId);
      const qRec = st ? asRecord(st.awaitsQuestion) : undefined;
      if (st && qRec?.itemId === itemId) { st.awaitsAnswer = false; st.asyncQuestionsSkippedThrough = itemId; }
      if (state && state.asyncQuestion?.itemId === itemId) { state.asyncQuestion = null; emitAsyncQuestionUpdated(state, null); }
    });
  }

  async cancelTurn(threadId: string): Promise<{ cancelled: boolean }> {
    const envelope = buildCancelEnvelope(threadId);
    const res = await this.callRpc("agentSession.cancel", { envelope }, 6_000);
    assertOrcaMutationAccepted("agentSession.cancel", res);
    return { cancelled: true };
  }

  async replyPermission(threadId: string, requestId: string, outcome: "selected" | "cancelled", optionId: string | undefined, _resolvedByClientId: string, extra?: PermissionReplyExtra): Promise<{ resolved: true }> {
    const transport = this.requireWriteTransport();
    if (!decodeCasRequestId(requestId)) {
      throw createBridgeError("INVALID_REQUEST", `Malformed Orca permission requestId: ${requestId}`);
    }
    return executeOrcaReplyPermission({
      transport, permissionMediator: this.permissionMediator, state: this.threads.get(threadId),
      threadId, requestId, outcome, optionId, extra, mapError: mapOrcaBridgeError,
    });
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    return this.setConfigOption(threadId, modeId === "plan" || modeId === "default" ? "interactionMode" : "permissionMode", modeId);
  }

  async setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    const key = configId === "permission_mode" ? "permissionMode" : configId === "fast_mode" ? "fastMode" : configId;
    const envelope = buildSetOptionEnvelope(threadId, key, value);
    const setRes = await this.callRpc("agentSession.setOption", { key, value, envelope }, 6_000);
    assertOrcaMutationAccepted("agentSession.setOption", setRes);
    const state = this.getOrCreateThreadState(threadId);
    const opts = this.transport ? await this.transport.call<OrcaSessionOptionsResult>("agentSession.options", { sessionId: threadId }, { timeoutMs: 4_000 }).catch(() => null) : null;
    if (opts) {
      state.config = buildSessionConfigSnapshot(opts, undefined, this.getCatalogModelsForThread(threadId));
      if (opts.steering === "inject" || opts.steering === "queue") state.steeringMode = opts.steering;
    }
    return state.config;
  }

  getUsage(options?: { forceRefresh?: boolean }): UsageReportSnapshot {
    if (this.transport && !this.disconnectedAt && !this.authFailed) this.catalog.triggerBackgroundUsageRefresh(this.transport, options?.forceRefresh === true);
    const cached = this.catalog.getCachedUsage();
    const threads = this.catalog.listVisibleThreads(this.includeBotHome);
    const byEngine: Record<string, number> = {};
    let activeThreads = 0;
    for (const t of threads) {
      byEngine[t.activeEngineId] = (byEngine[t.activeEngineId] ?? 0) + 1;
      if (t.status === "running" || t.status === "waiting_permission") activeThreads += 1;
    }
    return { fetchedAt: cached.fetchedAt || Date.now(), source: "orca", providers: cached.providers, localSummary: { activeThreads, totalThreads: threads.length, byEngine } };
  }

  async shutdown(): Promise<void> {
    this.shuttingDown = true;
    this.authEpoch += 1;
    this.clearStatusRetryTimer();
    for (const h of this.globalSubs.splice(0)) await h.unsubscribe().catch(() => undefined);
    for (const t of this.threads.values()) await t.subHandle?.unsubscribe().catch(() => undefined);
    this.threads.clear(); this.clients.clear(); this.permissionMediator.clearAll(); this.catalog.clearAll(); this.transport?.close();
  }
}

export async function createOrcaBridgeBackend(options: OrcaBridgeOptions): Promise<OrcaBridgeBackend> {
  const creds = readOrcaPairingCredentials(options.dataDir);
  if (!creds) {
    if (options.allowUnpaired) return new OrcaBridgeBackend(options, null);
    throw createBridgeError("ORCA_UNPAIRED", "Orca is not paired yet. Paste an orca://pair code in the Kiteon Console to pair.");
  }
  const backend = new OrcaBridgeBackend(options, creds);
  try {
    await backend.start();
    return backend;
  } catch (err) {
    await backend.shutdown().catch(() => undefined);
    throw err;
  }
}
