import crypto from "node:crypto";
import { asRecord, asString, BridgePermissionMediator, BridgeThreadTimeline, ConnectorManifestV1, createBridgeError } from "@kiteon/bridge-sdk";
import {
  BUILTIN_CONNECTOR_MANIFESTS,
  ClientSubscriber,
  CreateWorkspaceOptions,
  DaemonIdentityHost,
  EngineListResult,
  IdentityAndTrustStore,
  IssuedPairingToken,
  KiteonDaemonIdentityHost,
  KiteonSessionBackend,
  PermissionReplyExtra,
  SwitchEngineResult,
  ThreadSyncBatchMessage,
} from "@kiteon/daemon";
import {
  BackendCapabilitiesSnapshot,
  EngineSegment,
  PendingPermission,
  PromptImageAttachment,
  SessionConfigSnapshot,
  ThreadHistoryPage,
  ThreadSummary,
  UsageReportSnapshot,
  WorkspaceDescriptor,
  WorkspaceDirectorySnapshot,
} from "@kiteon/protocol";
import { uploadPromptImagesToOrca } from "./orca-attachments.js";
import { OrcaCatalogCache } from "./orca-catalog.js";
import {
  buildCancelEnvelope,
  buildCreateWorktreeEnvelope,
  buildRespondToApprovalEnvelope,
  buildRespondToQuestionEnvelope,
  buildSendEnvelope,
  buildSetOptionEnvelope,
  normalizeOrcaSendText,
  OrcaOperationTracker,
} from "./orca-mutation.js";
import { classifyOrcaEndpointKind, readOrcaPairingCredentials, runOrcaPairingHandshake, saveOrcaPairingCredentials } from "./orca-pairing.js";
import { buildSessionConfigSnapshot, decodeCasRequestId, OrcaTextAppendReader, translateJournalItem } from "./orca-translator.js";
import { OrcaSubscriptionHandle, OrcaTransport, OrcaTransportError, OrcaWebSocketFactory } from "./orca-transport.js";
import { OrcaJournalRenderItem, OrcaPairingCredentials, OrcaSessionOptionsResult } from "./orca-types.js";

export { runOrcaPairingHandshake };
export const KITEON_CONNECTOR_MANIFEST: ConnectorManifestV1 = BUILTIN_CONNECTOR_MANIFESTS.orca;
const HARD_OFFLINE_MS = 15_000;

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

interface BridgedOrcaThread {
  threadId: string;
  timeline: BridgeThreadTimeline;
  subscribers: Set<ClientSubscriber>;
  subHandle?: OrcaSubscriptionHandle;
  textAppendReader: OrcaTextAppendReader;
  previousTextByItemId: Map<string, string>;
  pendingPermissions: Map<string, PendingPermission>;
  activePermissionRequestIdByItemId: Map<string, string>;
  pendingDesyncReset: boolean;
  lastCursor?: { epoch: string; sequence: number; sequenceIndex?: number; itemId?: string };
  config: SessionConfigSnapshot;
}

export class OrcaBridgeBackend implements KiteonSessionBackend {
  readonly identityHost: KiteonDaemonIdentityHost;
  private readonly dataDir: string;
  private readonly creds: OrcaPairingCredentials | null;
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

  private hostCapabilities: string[] = [];
  private disconnectedAt: number | null = null;
  private authFailed = false;
  private started = false;

  constructor(options: OrcaBridgeOptions, creds: OrcaPairingCredentials | null) {
    this.dataDir = options.dataDir;
    this.creds = creds;
    this.unpaired = creds === null;
    this.includeBotHome = options.includeBotHome === true;
    this.defaultEngineId = options.defaultEngineId;
    this.onLog = options.onLog;
    this.identityHost = options.identityHost ?? new DaemonIdentityHost(options.dataDir, options.daemonName ?? "Kiteon Host");
    this.operations = new OrcaOperationTracker(options.dataDir);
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
          onAuthenticated: (status) => {
            this.disconnectedAt = null;
            this.authFailed = false;
            this.hostCapabilities = status?.capabilities ?? this.hostCapabilities;
            if (this.started) void this.handleReconnect();
          },
          onDisconnected: (_reason, authFailed) => {
            if (authFailed) this.authFailed = true;
            if (this.disconnectedAt === null) this.disconnectedAt = Date.now();
          },
          onLog: options.onLog,
        })
      : null;
  }

  get identityStore(): IdentityAndTrustStore { return this.identityHost.identityStore; }
  issuePairingToken(ttlMs?: number): IssuedPairingToken { return this.identityHost.issuePairingToken(ttlMs); }
  hasValidPairingTokenId(candidateTokenId: string): boolean { return this.identityHost.hasValidPairingTokenId(candidateTokenId); }
  verifyAndConsumePairingProof(id: string, hash: Uint8Array, proof: Uint8Array): boolean {
    return this.identityHost.verifyAndConsumePairingProof(id, hash, proof);
  }

  async start(): Promise<void> {
    if (!this.transport) return;
    const status = await this.transport.connect(6_000);
    this.hostCapabilities = status?.capabilities ?? [];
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
      this.transport.subscribe("agentSession.subscribeStatus", {}, (ev) => this.catalog.applyStatusEvent(ev)),
      this.transport.subscribe("session.tabs.subscribeAll", { scope: "agent-sessions" }, (ev) => {
        const rec = asRecord(ev);
        const snapshots = Array.isArray(rec?.snapshots) ? rec.snapshots : [];
        if (snapshots.length > 0) this.catalog.applyTabsSnapshots(snapshots as never[], rec?.replaceAll === true);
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

  private async handleReconnect(): Promise<void> {
    if (!this.transport) return;
    try {
      await this.catalog.refreshLightweight(this.transport);
      await this.attachGlobalSubscriptions();
      for (const t of this.threads.values()) {
        if (t.subscribers.size > 0) {
          t.pendingDesyncReset = true;
          await this.attachThreadSubscription(t, false);
        }
      }
      void this.syncDirectEndpointIfChanged();
    } catch (err) {
      this.onLog?.("warn", `Orca reconnect resync warning: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  private async syncDirectEndpointIfChanged(): Promise<void> {
    if (!this.transport || !this.creds) return;
    const urls = await this.catalog.syncDirectEndpoints(this.transport);
    if (urls.length === 0) return;
    let currentHost: string;
    try { currentHost = new URL(this.creds.endpoint).hostname.toLowerCase(); } catch { return; }
    // P1-5: only update persisted endpoint on same-host port change; never hijack LAN pairing to 127.0.0.1.
    const candidate = urls.find((u) => {
      try { return new URL(u).hostname.toLowerCase() === currentHost; } catch { return false; }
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

  private mapError(err: unknown): Error {
    if (err instanceof OrcaTransportError) {
      if (err.code === "ORCA_RECONNECTING" || err.code === "RPC_TIMEOUT" || err.code === "closed") {
        return createBridgeError("ORCA_RECONNECTING", "Orca bridge is briefly re-syncing; please retry shortly");
      }
      return createBridgeError(err.code, err.message);
    }
    return err instanceof Error ? err : new Error(String(err));
  }

  private async callRpc<T = unknown>(method: string, params: Record<string, unknown>, timeoutMs: number): Promise<T> {
    const transport = this.requireWriteTransport();
    try {
      return await transport.call<T>(method, params, { timeoutMs });
    } catch (err) {
      throw this.mapError(err);
    }
  }

  registerConnection(sub: ClientSubscriber): void { this.clients.add(sub); }
  unregisterConnection(sub: ClientSubscriber): void { this.clients.delete(sub); for (const t of this.threads.values()) t.subscribers.delete(sub); }

  getCapabilities(): BackendCapabilitiesSnapshot {
    if (this.unpaired) {
      const reason = "Not paired yet";
      return {
        schemaVersion: 1, backendId: "orca", displayName: KITEON_CONNECTOR_MANIFEST.displayName,
        continuityMode: "live_desktop", protocolSummary: KITEON_CONNECTOR_MANIFEST.protocolSummary,
        deleteSemantics: "archive", verificationTier: "contract_verified",
        capabilities: {
          compliantAccess: { level: "native", reason: "Not paired yet — paste an orca://pair code in the console" },
          sessionCrud: { level: "emulated", reason }, turnStreaming: { level: "unsupported", reason },
          losslessSync: { level: "unsupported", reason }, liveDesktopContinuity: { level: "unsupported", reason },
          processTransparency: { level: "unsupported", reason }, structuredDiff: { level: "unsupported", reason },
          permissionApproval: { level: "unsupported", reason }, runtimeControls: { level: "unsupported", reason },
          imageAttachments: { level: "unsupported", reason }, historyPagination: { level: "unsupported", reason },
          commandsAndContext: { level: "unsupported", reason }, workspaceHierarchy: { level: "unsupported", reason },
          crossEngineHandoff: { level: "unsupported" }, providerUsage: { level: "unsupported", reason },
        },
      };
    }
    const hasSessionAttach = this.hostCapabilities.includes("agent-session.attachments.v1") && this.hostCapabilities.includes("agent-session.attachments.phone.v1");
    return {
      schemaVersion: 1, backendId: "orca", displayName: KITEON_CONNECTOR_MANIFEST.displayName,
      continuityMode: "live_desktop", protocolSummary: KITEON_CONNECTOR_MANIFEST.protocolSummary,
      deleteSemantics: "archive", verificationTier: "contract_verified",
      capabilities: {
        compliantAccess: { level: "native" }, sessionCrud: { level: "emulated", reason: "delete_thread closes tab via agentSession.close" },
        turnStreaming: { level: "native" }, losslessSync: { level: "native" }, liveDesktopContinuity: { level: "native" },
        processTransparency: { level: "native" }, structuredDiff: { level: "native" }, permissionApproval: { level: "native" },
        runtimeControls: { level: "native" }, imageAttachments: { level: hasSessionAttach ? "native" : "emulated" },
        historyPagination: { level: "emulated", reason: "Paginates bounded in-memory timeline" },
        commandsAndContext: { level: "native" }, workspaceHierarchy: { level: "native" },
        crossEngineHandoff: { level: "unsupported" }, providerUsage: { level: "partial" },
      },
    };
  }

  listEngines(): EngineListResult {
    const engines = this.catalog.listEngines();
    const defaultEngineId = this.defaultEngineId && engines.some((e) => e.id === this.defaultEngineId) ? this.defaultEngineId : (engines[0]?.id ?? "codex");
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
    if (this.unpaired) return { supported: true, projects: [], workspaces: [] };
    return { supported: true, ...this.catalog.listProjectsAndWorkspaces(this.includeBotHome) };
  }

  async createWorkspace(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor> {
    if (options.kind === "directory") throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Creating folder workspaces is not supported in Phase 1");
    const res = await this.callRpc<Record<string, unknown>>("worktree.create", {
      ...(options.projectId ? { projectId: options.projectId } : {}),
      ...(options.title ? { displayName: options.title } : {}),
      ...(options.branchName ? { branchName: options.branchName } : {}),
    }, 12_000);
    if (this.transport) await this.catalog.refreshLightweight(this.transport).catch(() => undefined);
    const id = asString(res?.id) ?? asString(res?.worktreeId) ?? crypto.randomUUID();
    return { workspaceId: id, title: options.title || asString(res?.displayName) || id, cwd: asString(res?.path) ?? options.path ?? "", kind: "worktree", ...(options.branchName ? { branch: options.branchName } : {}) };
  }

  async renameWorkspace(workspaceId: string, titleInput: string): Promise<WorkspaceDescriptor> {
    if (workspaceId.startsWith("folder:")) throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Renaming folder workspaces is not supported via mobile RPC");
    const title = titleInput.trim();
    await this.callRpc("worktree.set", { worktree: `id:${workspaceId}`, displayName: title }, 6_000);
    const existing = this.catalog.worktrees.get(workspaceId);
    if (existing) existing.displayName = title;
    return { workspaceId, title, cwd: existing?.path ?? "", kind: "worktree" };
  }

  async archiveWorkspace(workspaceId: string): Promise<{ archived: true; workspaceId: string }> {
    if (workspaceId.startsWith("folder:")) throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Archiving folder workspaces is not supported");
    const wt = this.catalog.worktrees.get(workspaceId);
    if (wt?.botHome) throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Archiving bot home workspace is not permitted");
    await this.callRpc("worktree.set", { worktree: `id:${workspaceId}`, isArchived: true }, 6_000);
    if (wt) wt.isArchived = true;
    return { archived: true, workspaceId };
  }

  async createThread(cwdInput: string, engineId?: string, title?: string, modelId?: string, workspaceId?: string): Promise<ThreadSummary> {
    const sessionId = `sess_${crypto.randomUUID().replace(/-/g, "")}`;
    const agent = engineId || this.listEngines().defaultEngineId;
    const isFolder = workspaceId?.startsWith("folder:") ?? false;
    const folder = isFolder ? this.catalog.folders.get(workspaceId!.slice(7)) : undefined;
    const worktreeRef = isFolder ? (folder?.folderPath || cwdInput) : workspaceId ? `id:${workspaceId}` : cwdInput;
    const fields = { worktree: worktreeRef, agent, ...(modelId ? { options: { model: modelId } } : {}) };
    const envelope = buildCreateWorktreeEnvelope(sessionId, fields);
    await this.callRpc("agentSession.create", { ...fields, envelope }, 12_000);
    if (title?.trim()) await this.callRpc("agentSession.rename", { sessionId, name: title.trim() }, 5_000).catch(() => undefined);
    if (this.transport) await this.catalog.refreshLightweight(this.transport).catch(() => undefined);
    const now = Date.now();
    return { threadId: sessionId, title: title?.trim() || sessionId, cwd: folder?.folderPath ?? cwdInput, activeSegmentId: "seg_1", activeEngineId: agent, status: "idle", latestSeq: 0, createdAt: now, updatedAt: now, ...(workspaceId ? { workspaceId } : {}) };
  }

  async renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    const nextTitle = titleInput.trim();
    await this.callRpc("agentSession.rename", { sessionId: threadId, name: nextTitle }, 6_000);
    const st = this.catalog.statusBySessionId.get(threadId);
    if (st) st.title = nextTitle;
    const t = this.catalog.listVisibleThreads(this.includeBotHome).find((x) => x.threadId === threadId);
    return t ?? { threadId, title: nextTitle, cwd: "", activeSegmentId: "seg_1", activeEngineId: "codex", status: "idle", latestSeq: 0, createdAt: Date.now(), updatedAt: Date.now() };
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    const transport = this.requireWriteTransport();
    try {
      await transport.call("agentSession.close", { sessionId: threadId }, { timeoutMs: 6_000 });
    } catch (err) {
      if (err instanceof OrcaTransportError && err.code === "method_not_found") {
        const ref = this.catalog.tabRefBySessionId.get(threadId);
        if (!ref) throw err;
        await this.callRpc("session.tabs.close", { worktree: ref.worktree, tabId: ref.tabId, reason: "user" }, 6_000);
      } else {
        throw this.mapError(err);
      }
    }
    this.catalog.removeSessionLocally(threadId);
    this.permissionMediator.clearThread(threadId);
    const state = this.threads.get(threadId);
    if (state) { await state.subHandle?.unsubscribe().catch(() => undefined); this.threads.delete(threadId); }
    return { deleted: true, threadId };
  }

  async switchEngine(): Promise<SwitchEngineResult> {
    throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Cross-engine handoff is not supported for Orca sessions");
  }

  private getOrCreateThreadState(threadId: string): BridgedOrcaThread {
    let state = this.threads.get(threadId);
    if (!state) {
      state = {
        threadId, timeline: new BridgeThreadTimeline({ syncEpochPrefix: "orca" }), subscribers: new Set(),
        textAppendReader: new OrcaTextAppendReader({ toolOutputAppend: this.hostCapabilities.includes("agent-session.tool-output-append.v1") }),
        previousTextByItemId: new Map(), pendingPermissions: new Map(), activePermissionRequestIdByItemId: new Map(),
        pendingDesyncReset: false, config: { currentModeId: "default", configOptions: [], availableCommands: [] },
      };
      this.threads.set(threadId, state);
    }
    return state;
  }

  private async attachThreadSubscription(state: BridgedOrcaThread, isReconnect: boolean): Promise<void> {
    if (!this.transport) return;
    const prev = state.subHandle;
    state.subHandle = undefined;
    if (prev) await prev.unsubscribe().catch(() => undefined);
    const subCaps: Record<string, number> = {};
    if (this.hostCapabilities.includes("agent-session.text-append.v1")) subCaps.textAppend = 1;
    if (this.hostCapabilities.includes("agent-session.tool-output-append.v1")) { subCaps.textAppend = 1; subCaps.toolOutputAppend = 1; }
    state.subHandle = await this.transport.subscribe(
      "agentSession.subscribe",
      { sessionId: state.threadId, ...(isReconnect && state.lastCursor ? { cursor: state.lastCursor } : {}), ...(Object.keys(subCaps).length > 0 ? { capabilities: subCaps } : {}) },
      (ev) => { void this.handleJournalStreamEvent(state, ev); },
      "agentSession.unsubscribe",
    );
  }

  private broadcastFullReset(state: BridgedOrcaThread): void {
    const batch = state.timeline.buildSyncBatch({
      thread: this.buildThreadSummaryForState(state), segments: this.buildSegmentsForState(state),
      afterSeq: 0, pendingPermissions: Array.from(state.pendingPermissions.values()), config: state.config,
    });
    const resetMsg: ThreadSyncBatchMessage = { ...batch, fullReset: true };
    for (const sub of state.subscribers) sub.send(resetMsg);
  }

  private emitPermissionResolved(state: BridgedOrcaThread, requestId: string, outcome: "selected" | "cancelled", optionId?: string): void {
    const record = state.timeline.append({ threadId: state.threadId, segmentId: "seg_1", kind: "permission_resolved", payload: { requestId, outcome, ...(optionId ? { optionId } : {}) } });
    for (const sub of state.subscribers) sub.send({ type: "event", event: record });
  }

  private async handleJournalStreamEvent(state: BridgedOrcaThread, rawEvent: unknown): Promise<void> {
    const ev = asRecord(rawEvent);
    if (!ev) return;
    const type = asString(ev.type);
    const page = asRecord(ev.page);
    const batch = asRecord(ev.batch);
    if (type === "snapshot" || type === "reset") {
      const epoch = asString(page?.epoch);
      const shouldFullReset = type === "reset" || state.pendingDesyncReset || (Boolean(epoch) && state.textAppendReader.currentEpoch !== null && epoch !== state.textAppendReader.currentEpoch);
      state.pendingDesyncReset = false;
      if (shouldFullReset) {
        const stalePending = new Set(state.pendingPermissions.keys());
        state.timeline.reset();
        state.previousTextByItemId.clear();
        state.activePermissionRequestIdByItemId.clear();
        state.pendingPermissions.clear();
        state.textAppendReader.reset(epoch);
        const freshIds = new Set<string>();
        if (Array.isArray(page?.items)) {
          this.ingestJournalItems(state, page.items as OrcaJournalRenderItem[], true, freshIds);
        }
        this.permissionMediator.reconcile(state.threadId, freshIds, (stale) => {
          if (stalePending.has(stale.requestId)) this.emitPermissionResolved(state, stale.requestId, "cancelled");
        });
        this.broadcastFullReset(state);
        return;
      }
      state.textAppendReader.reset(epoch);
      if (Array.isArray(page?.items)) this.ingestJournalItems(state, page.items as OrcaJournalRenderItem[], false);
      return;
    }
    if (batch) {
      const cursor = asRecord(batch.cursor);
      const epoch = asString(cursor?.epoch);
      if (epoch && state.textAppendReader.handleEpoch(epoch)) {
        state.timeline.reset();
        state.previousTextByItemId.clear();
        state.activePermissionRequestIdByItemId.clear();
        state.pendingPermissions.clear();
        this.permissionMediator.clearThread(state.threadId);
        if (Array.isArray(batch.removedItemIds)) state.textAppendReader.removeItems(batch.removedItemIds.filter((id): id is string => typeof id === "string"));
        if (cursor) state.lastCursor = { epoch, sequence: typeof cursor.sequence === "number" ? cursor.sequence : 0 };
        if (Array.isArray(batch.items)) this.ingestJournalItems(state, batch.items as OrcaJournalRenderItem[], true);
        this.broadcastFullReset(state);
        return;
      }
      if (Array.isArray(batch.removedItemIds)) state.textAppendReader.removeItems(batch.removedItemIds.filter((id): id is string => typeof id === "string"));
      if (cursor && epoch) state.lastCursor = { epoch, sequence: typeof cursor.sequence === "number" ? cursor.sequence : 0 };
      if (Array.isArray(batch.items)) this.ingestJournalItems(state, batch.items as OrcaJournalRenderItem[], false);
    }
  }

  private ingestJournalItems(state: BridgedOrcaThread, items: readonly OrcaJournalRenderItem[], quiet: boolean, freshPendingIds?: Set<string>): void {
    const sorted = [...items].sort((a, b) => (a.sequence !== b.sequence ? a.sequence - b.sequence : (a.sequenceIndex ?? 0) - (b.sequenceIndex ?? 0)));
    for (const rawItem of sorted) {
      const applied = state.textAppendReader.apply(rawItem);
      if (!applied.ok) {
        this.onLog?.("warn", `Orca textAppend desync on ${state.threadId}; re-subscribing`);
        state.pendingDesyncReset = true;
        void this.attachThreadSubscription(state, false).catch(() => undefined);
        return;
      }
      const translated = translateJournalItem(applied.item, state.threadId, "seg_1", state.previousTextByItemId);
      if (translated.pendingPermission) {
        const perm = translated.pendingPermission;
        const prevActive = state.activePermissionRequestIdByItemId.get(rawItem.itemId);
        if (prevActive && prevActive !== perm.requestId) {
          state.pendingPermissions.delete(prevActive);
          this.permissionMediator.remove(state.threadId, prevActive);
          if (!quiet) this.emitPermissionResolved(state, prevActive, "cancelled");
        }
        state.activePermissionRequestIdByItemId.set(rawItem.itemId, perm.requestId);
        state.pendingPermissions.set(perm.requestId, perm);
        this.permissionMediator.add(state.threadId, perm);
        freshPendingIds?.add(perm.requestId);
      }
      if (translated.resolvedRequestId) {
        const activeId = state.activePermissionRequestIdByItemId.get(rawItem.itemId) ?? translated.resolvedRequestId;
        state.activePermissionRequestIdByItemId.delete(rawItem.itemId);
        state.pendingPermissions.delete(activeId);
        this.permissionMediator.remove(state.threadId, activeId);
        for (const ev of translated.events) {
          const payload = ev.kind === "permission_resolved" ? { ...ev.payload, requestId: activeId } : ev.payload;
          const record = state.timeline.append({ threadId: state.threadId, segmentId: ev.segmentId, kind: ev.kind, payload, ts: ev.ts });
          if (!quiet) for (const sub of state.subscribers) sub.send({ type: "event", event: record });
        }
        continue;
      }
      for (const ev of translated.events) {
        const record = state.timeline.append({ threadId: state.threadId, segmentId: ev.segmentId, kind: ev.kind, payload: ev.payload, ts: ev.ts });
        if (!quiet) for (const sub of state.subscribers) sub.send({ type: "event", event: record });
      }
    }
  }

  private getCatalogModelsForThread(threadId: string) {
    const agent = this.catalog.listVisibleThreads(this.includeBotHome).find((t) => t.threadId === threadId)?.activeEngineId ?? this.listEngines().defaultEngineId;
    return this.catalog.modelsByAgent.get(agent);
  }

  async subscribeThread(threadId: string, afterSeq: number, sub: ClientSubscriber, syncEpoch?: string): Promise<ThreadSyncBatchMessage> {
    const state = this.getOrCreateThreadState(threadId);
    if (this.transport && !this.disconnectedAt && !this.authFailed) {
      const opts = await this.transport.call<OrcaSessionOptionsResult>("agentSession.options", { sessionId: threadId }, { timeoutMs: 4_000 }).catch(() => null);
      if (opts) state.config = buildSessionConfigSnapshot(opts, undefined, this.getCatalogModelsForThread(threadId));
      if (!state.subHandle) await this.attachThreadSubscription(state, false).catch(() => undefined);
    }
    const batch = state.timeline.buildSyncBatch({
      thread: this.buildThreadSummaryForState(state), segments: this.buildSegmentsForState(state),
      afterSeq, clientSyncEpoch: syncEpoch, pendingPermissions: Array.from(state.pendingPermissions.values()), config: state.config,
    });
    // P1-5: register subscriber AFTER initial buildSyncBatch to prevent duplicate delivery from earlySubEvents.
    state.subscribers.add(sub);
    return batch;
  }

  async getThreadHistory(threadId: string, historyCursor: string, syncEpoch?: string): Promise<ThreadHistoryPage> {
    return this.getOrCreateThreadState(threadId).timeline.buildHistoryPage({ threadId, historyCursor, clientSyncEpoch: syncEpoch, label: "orca" });
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    const state = this.threads.get(threadId);
    if (!state) return;
    state.subscribers.delete(sub);
    if (state.subscribers.size === 0 && state.subHandle) {
      const handle = state.subHandle;
      state.subHandle = undefined;
      void handle.unsubscribe().catch(() => undefined);
    }
  }

  async sendPrompt(threadId: string, text: string, clientMessageId?: string, attachments?: PromptImageAttachment[]): Promise<{ accepted: true }> {
    const transport = this.requireWriteTransport();
    const op = this.operations.getOrCreateOperationId(clientMessageId, threadId);
    let body: Record<string, unknown>;
    if (op.replayedUnknown && op.cachedBody) {
      body = op.cachedBody;
    } else {
      const imageBlocks = attachments && attachments.length > 0
        ? await uploadPromptImagesToOrca(transport, threadId, attachments, this.hostCapabilities)
        : [];
      body = { blocks: [{ type: "text", text: normalizeOrcaSendText(text) }, ...imageBlocks.map((b) => ({ ...b }))] };
      this.operations.cacheBody(clientMessageId, threadId, body);
    }
    const envelope = buildSendEnvelope(threadId, body, {}, op.operationId);
    try {
      // P0-2: envelope belongs ONLY in params.envelope, no duplicate params.sessionId.
      await transport.call("agentSession.send", { body, envelope }, { timeoutMs: 12_000 });
      this.operations.markStatus(clientMessageId, "committed", threadId);
      return { accepted: true };
    } catch (err) {
      if (err instanceof OrcaTransportError && (err.retryable || err.code === "RPC_TIMEOUT" || err.code === "ORCA_RECONNECTING" || err.code === "closed")) {
        this.operations.markStatus(clientMessageId, "unknown", threadId);
      }
      throw this.mapError(err);
    }
  }

  async cancelTurn(threadId: string): Promise<{ cancelled: boolean }> {
    const envelope = buildCancelEnvelope(threadId);
    await this.callRpc("agentSession.cancel", { envelope }, 6_000);
    return { cancelled: true };
  }

  async replyPermission(threadId: string, requestId: string, outcome: "selected" | "cancelled", optionId: string | undefined, _resolvedByClientId: string, extra?: PermissionReplyExtra): Promise<{ resolved: true }> {
    const transport = this.requireWriteTransport();
    const cas = decodeCasRequestId(requestId);
    if (!cas) throw createBridgeError("INVALID_REQUEST", `Malformed Orca permission requestId: ${requestId}`);
    const state = this.threads.get(threadId);
    const pending = state?.pendingPermissions.get(requestId);
    const isQuestion = pending?.interactionType === "question";
    const claim = this.permissionMediator.claim(threadId, requestId);
    try {
      if (isQuestion) {
        const hasAnswers = Boolean(extra?.answers && Object.keys(extra.answers).length > 0);
        const hasFreeText = typeof extra?.message === "string" && extra.message.trim().length > 0;
        const answers = hasAnswers
          ? Object.entries(extra!.answers!).map(([questionId, val]) => ({ questionId, optionIds: Array.isArray(val) ? val : [val] }))
          : hasFreeText
            ? [{ questionId: pending?.questions?.[0]?.id ?? "0", optionIds: [], other: extra!.message! }]
            : undefined;
        const effectiveOptionId = answers ? undefined : (optionId ?? "cancel");
        const fields = { itemId: cas.itemId, expectedRevision: cas.expectedRevision, ...(effectiveOptionId !== undefined ? { optionId: effectiveOptionId } : {}), ...(answers !== undefined ? { answers } : {}) };
        const envelope = buildRespondToQuestionEnvelope(threadId, fields);
        await transport.call("agentSession.respondToQuestion", { ...fields, envelope }, { timeoutMs: 8_000 });
      } else {
        const chosenOption = outcome === "cancelled" ? (optionId ?? "reject_once") : (optionId ?? "allow_once");
        const hasFeedback = typeof extra?.message === "string" && extra.message.trim().length > 0;
        const fields = { itemId: cas.itemId, expectedRevision: cas.expectedRevision, optionId: chosenOption, ...(hasFeedback ? { feedback: extra!.message! } : {}) };
        const envelope = buildRespondToApprovalEnvelope(threadId, fields);
        await transport.call("agentSession.respondToApproval", { ...fields, envelope }, { timeoutMs: 8_000 });
      }
      claim.commit();
      state?.pendingPermissions.delete(requestId);
      state?.activePermissionRequestIdByItemId.delete(cas.itemId);
      return { resolved: true };
    } catch (err) {
      claim.rollback();
      throw this.mapError(err);
    }
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    return this.setConfigOption(threadId, modeId === "plan" || modeId === "default" ? "interactionMode" : "permissionMode", modeId);
  }

  async setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    const key = configId === "permission_mode" ? "permissionMode" : configId === "fast_mode" ? "fastMode" : configId;
    const envelope = buildSetOptionEnvelope(threadId, key, value);
    await this.callRpc("agentSession.setOption", { key, value, envelope }, 6_000);
    const state = this.getOrCreateThreadState(threadId);
    const opts = this.transport ? await this.transport.call<OrcaSessionOptionsResult>("agentSession.options", { sessionId: threadId }, { timeoutMs: 4_000 }).catch(() => null) : null;
    if (opts) state.config = buildSessionConfigSnapshot(opts, undefined, this.getCatalogModelsForThread(threadId));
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
  await backend.start();
  return backend;
}
