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
  lastCursor?: { epoch: string; sequence: number; sequenceIndex?: number; itemId?: string };
  config: SessionConfigSnapshot;
}

export class OrcaBridgeBackend implements KiteonSessionBackend {
  readonly identityHost: KiteonDaemonIdentityHost;
  private readonly dataDir: string;
  private readonly creds: OrcaPairingCredentials;
  private readonly transport: OrcaTransport;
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

  constructor(options: OrcaBridgeOptions, creds: OrcaPairingCredentials) {
    this.dataDir = options.dataDir;
    this.creds = creds;
    this.includeBotHome = options.includeBotHome === true;
    this.defaultEngineId = options.defaultEngineId;
    this.onLog = options.onLog;
    this.identityHost = options.identityHost ?? new DaemonIdentityHost(options.dataDir, options.daemonName ?? "Kiteon Host");
    this.operations = new OrcaOperationTracker(options.dataDir);
    this.transport = new OrcaTransport({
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
    });
  }

  get identityStore(): IdentityAndTrustStore { return this.identityHost.identityStore; }
  issuePairingToken(ttlMs?: number): IssuedPairingToken { return this.identityHost.issuePairingToken(ttlMs); }
  hasValidPairingTokenId(candidateTokenId: string): boolean { return this.identityHost.hasValidPairingTokenId(candidateTokenId); }
  verifyAndConsumePairingProof(id: string, hash: Uint8Array, proof: Uint8Array): boolean {
    return this.identityHost.verifyAndConsumePairingProof(id, hash, proof);
  }

  async start(): Promise<void> {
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
      threadId: state.threadId,
      title: state.threadId,
      cwd: "",
      activeSegmentId: "seg_1",
      activeEngineId: this.listEngines().defaultEngineId,
      status: state.pendingPermissions.size > 0 ? "waiting_permission" : "idle",
      latestSeq: state.timeline.latestSeq,
      createdAt: now,
      updatedAt: now,
    };
  }

  private buildSegmentsForState(state: BridgedOrcaThread): EngineSegment[] {
    const summary = this.buildThreadSummaryForState(state);
    return [{ segmentId: "seg_1", engineId: summary.activeEngineId, engineSessionId: state.threadId, cwd: summary.cwd, startedAt: summary.createdAt }];
  }

  private async handleReconnect(): Promise<void> {
    try {
      await this.catalog.refreshLightweight(this.transport);
      await this.attachGlobalSubscriptions();
      for (const t of this.threads.values()) {
        if (t.subscribers.size > 0) await this.attachThreadSubscription(t, true);
        this.permissionMediator.reconcile(t.threadId, new Set(t.pendingPermissions.keys()), (stale) => {
          t.pendingPermissions.delete(stale.requestId);
        });
      }
      void this.syncDirectEndpointIfChanged();
    } catch (err) {
      this.onLog?.("warn", `Orca reconnect resync warning: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  private async syncDirectEndpointIfChanged(): Promise<void> {
    const urls = await this.catalog.syncDirectEndpoints(this.transport);
    const candidate = urls.find((u) => u.startsWith("ws://127.0.0.1:") || u.startsWith("wss://")) ?? urls[0];
    if (!candidate || candidate === this.creds.endpoint) return;
    try {
      this.transport.updateEndpoint(candidate);
      this.creds.endpoint = candidate;
      this.creds.endpointKind = classifyOrcaEndpointKind(candidate);
      this.creds.updatedAt = Date.now();
      saveOrcaPairingCredentials(this.dataDir, this.creds);
    } catch { /* ignore invalid advertised endpoint */ }
  }

  private ensureWriteConnectionReady(): void {
    if (this.authFailed) throw createBridgeError("CONNECTOR_OFFLINE", "Orca authentication rejected; re-pair in console");
    if (this.disconnectedAt !== null) {
      if (Date.now() - this.disconnectedAt >= HARD_OFFLINE_MS) {
        throw createBridgeError("CONNECTOR_OFFLINE", "Orca host unreachable past grace window");
      }
      // Deliberately avoid TRANSPORT_FAILURE_RE keywords so AggregateSessionBackend absorbs brief restarts.
      throw createBridgeError("ORCA_RECONNECTING", "Orca bridge is briefly re-syncing; please retry shortly");
    }
  }

  private mapError(err: unknown): Error {
    if (err instanceof OrcaTransportError && err.code === "ORCA_RECONNECTING") {
      return createBridgeError("ORCA_RECONNECTING", "Orca bridge is briefly re-syncing; please retry shortly");
    }
    return err instanceof Error ? err : new Error(String(err));
  }

  registerConnection(sub: ClientSubscriber): void { this.clients.add(sub); }
  unregisterConnection(sub: ClientSubscriber): void {
    this.clients.delete(sub);
    for (const t of this.threads.values()) t.subscribers.delete(sub);
  }

  getCapabilities(): BackendCapabilitiesSnapshot {
    const hasAttachments = this.hostCapabilities.includes("agent-session.attachments.v1") || this.hostCapabilities.length > 0;
    return {
      schemaVersion: 1,
      backendId: "orca",
      displayName: KITEON_CONNECTOR_MANIFEST.displayName,
      continuityMode: "live_desktop",
      protocolSummary: KITEON_CONNECTOR_MANIFEST.protocolSummary,
      deleteSemantics: "archive",
      verificationTier: "contract_verified",
      capabilities: {
        compliantAccess: { level: "native" },
        sessionCrud: { level: "native", reason: "delete_thread closes tab via agentSession.close" },
        turnStreaming: { level: "native" },
        losslessSync: { level: "native" },
        liveDesktopContinuity: { level: "native" },
        processTransparency: { level: "native" },
        structuredDiff: { level: "native" },
        permissionApproval: { level: "native" },
        runtimeControls: { level: "native" },
        imageAttachments: { level: hasAttachments ? "native" : "emulated" },
        historyPagination: { level: "native" },
        commandsAndContext: { level: "native" },
        workspaceHierarchy: { level: "native" },
        crossEngineHandoff: { level: "unsupported" },
        providerUsage: { level: "partial" },
      },
    };
  }

  listEngines(): EngineListResult {
    const engines = this.catalog.listEngines();
    const defaultEngineId = this.defaultEngineId && engines.some((e) => e.id === this.defaultEngineId)
      ? this.defaultEngineId
      : (engines[0]?.id ?? "codex");
    return { engines, defaultEngineId };
  }

  async probeEngineModels(options?: { engineId?: string; force?: boolean }): Promise<EngineListResult> {
    if (!this.disconnectedAt && !this.authFailed) await this.catalog.probeModels(this.transport, options).catch(() => undefined);
    return this.listEngines();
  }

  listThreads(): ThreadSummary[] {
    if (this.authFailed) throw createBridgeError("CONNECTOR_OFFLINE", "Orca authentication rejected; re-pair in console");
    if (this.disconnectedAt !== null && Date.now() - this.disconnectedAt >= HARD_OFFLINE_MS) {
      throw createBridgeError("CONNECTOR_OFFLINE", "Orca host unreachable");
    }
    return this.catalog.listVisibleThreads(this.includeBotHome);
  }

  listWorkspaces(): WorkspaceDirectorySnapshot {
    return { supported: true, ...this.catalog.listProjectsAndWorkspaces(this.includeBotHome) };
  }

  async createWorkspace(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor> {
    this.ensureWriteConnectionReady();
    if (options.kind === "directory") throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Creating folder workspaces is not supported in Phase 1");
    const res = await this.transport.call<Record<string, unknown>>("worktree.create", {
      ...(options.projectId ? { projectId: options.projectId } : {}),
      ...(options.title ? { displayName: options.title } : {}),
      ...(options.branchName ? { branchName: options.branchName } : {}),
    }, { timeoutMs: 12_000 });
    await this.catalog.refreshLightweight(this.transport).catch(() => undefined);
    const id = asString(res?.id) ?? asString(res?.worktreeId) ?? crypto.randomUUID();
    return {
      workspaceId: id,
      title: options.title || asString(res?.displayName) || id,
      cwd: asString(res?.path) ?? options.path ?? "",
      kind: "worktree",
      ...(options.branchName ? { branch: options.branchName } : {}),
    };
  }

  async renameWorkspace(workspaceId: string, titleInput: string): Promise<WorkspaceDescriptor> {
    this.ensureWriteConnectionReady();
    if (workspaceId.startsWith("folder:")) throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Renaming folder workspaces is not supported via mobile RPC");
    const title = titleInput.trim();
    await this.transport.call("worktree.set", { worktree: `id:${workspaceId}`, displayName: title }, { timeoutMs: 6_000 });
    const existing = this.catalog.worktrees.get(workspaceId);
    if (existing) existing.displayName = title;
    return { workspaceId, title, cwd: existing?.path ?? "", kind: "worktree" };
  }

  async archiveWorkspace(workspaceId: string): Promise<{ archived: true; workspaceId: string }> {
    this.ensureWriteConnectionReady();
    if (workspaceId.startsWith("folder:")) throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Archiving folder workspaces is not supported");
    const wt = this.catalog.worktrees.get(workspaceId);
    if (wt?.botHome) throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Archiving bot home workspace is not permitted");
    await this.transport.call("worktree.set", { worktree: `id:${workspaceId}`, isArchived: true }, { timeoutMs: 6_000 });
    if (wt) wt.isArchived = true;
    return { archived: true, workspaceId };
  }

  async createThread(cwdInput: string, engineId?: string, title?: string, modelId?: string, workspaceId?: string): Promise<ThreadSummary> {
    this.ensureWriteConnectionReady();
    const sessionId = `sess_${crypto.randomUUID().replace(/-/g, "")}`;
    const agent = engineId || this.listEngines().defaultEngineId;
    const fields = { worktree: workspaceId ? `id:${workspaceId}` : cwdInput, agent, ...(modelId ? { options: { model: modelId } } : {}) };
    const envelope = buildCreateWorktreeEnvelope(sessionId, fields);
    await this.transport.call("agentSession.create", { ...fields, envelope }, { timeoutMs: 12_000, envelope });
    if (title?.trim()) await this.transport.call("agentSession.rename", { sessionId, name: title.trim() }, { timeoutMs: 5_000 }).catch(() => undefined);
    await this.catalog.refreshLightweight(this.transport).catch(() => undefined);
    const now = Date.now();
    return {
      threadId: sessionId,
      title: title?.trim() || sessionId,
      cwd: cwdInput,
      activeSegmentId: "seg_1",
      activeEngineId: agent,
      status: "idle",
      latestSeq: 0,
      createdAt: now,
      updatedAt: now,
      ...(workspaceId ? { workspaceId } : {}),
    };
  }

  async renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    this.ensureWriteConnectionReady();
    const nextTitle = titleInput.trim();
    await this.transport.call("agentSession.rename", { sessionId: threadId, name: nextTitle }, { timeoutMs: 6_000 });
    const st = this.catalog.statusBySessionId.get(threadId);
    if (st) st.title = nextTitle;
    return this.listThreads().find((t) => t.threadId === threadId) ?? {
      threadId, title: nextTitle, cwd: "", activeSegmentId: "seg_1", activeEngineId: "codex", status: "idle", latestSeq: 0, createdAt: Date.now(), updatedAt: Date.now(),
    };
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    this.ensureWriteConnectionReady();
    // Ruling 4: NEVER call irreversible agentSession.delete — always use agentSession.close.
    try {
      await this.transport.call("agentSession.close", { sessionId: threadId }, { timeoutMs: 6_000 });
    } catch (err) {
      if (err instanceof OrcaTransportError && err.code === "method_not_found") {
        const ref = this.catalog.tabRefBySessionId.get(threadId);
        if (!ref) throw err;
        await this.transport.call("session.tabs.close", { worktree: ref.worktree, tabId: ref.tabId, reason: "user" }, { timeoutMs: 6_000 });
      } else {
        throw this.mapError(err);
      }
    }
    this.catalog.removeSessionLocally(threadId);
    this.permissionMediator.clearThread(threadId);
    const state = this.threads.get(threadId);
    if (state) {
      await state.subHandle?.unsubscribe().catch(() => undefined);
      this.threads.delete(threadId);
    }
    return { deleted: true, threadId };
  }

  async switchEngine(): Promise<SwitchEngineResult> {
    throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Cross-engine handoff is not supported for Orca sessions");
  }

  private getOrCreateThreadState(threadId: string): BridgedOrcaThread {
    let state = this.threads.get(threadId);
    if (!state) {
      state = {
        threadId,
        timeline: new BridgeThreadTimeline({ syncEpochPrefix: "orca" }),
        subscribers: new Set(),
        textAppendReader: new OrcaTextAppendReader({ toolOutputAppend: this.hostCapabilities.includes("agent-session.tool-output-append.v1") }),
        previousTextByItemId: new Map(),
        pendingPermissions: new Map(),
        config: { currentModeId: "default", configOptions: [], availableCommands: [] },
      };
      this.threads.set(threadId, state);
    }
    return state;
  }

  private async attachThreadSubscription(state: BridgedOrcaThread, isReconnect: boolean): Promise<void> {
    const subCaps: Record<string, number> = {};
    if (this.hostCapabilities.includes("agent-session.text-append.v1")) subCaps.textAppend = 1;
    if (this.hostCapabilities.includes("agent-session.tool-output-append.v1")) {
      subCaps.textAppend = 1;
      subCaps.toolOutputAppend = 1;
    }
    state.subHandle = await this.transport.subscribe(
      "agentSession.subscribe",
      { sessionId: state.threadId, ...(isReconnect && state.lastCursor ? { cursor: state.lastCursor } : {}), ...(Object.keys(subCaps).length > 0 ? { capabilities: subCaps } : {}) },
      (ev) => { void this.handleJournalStreamEvent(state, ev); },
      "agentSession.unsubscribe",
    );
  }

  private async handleJournalStreamEvent(state: BridgedOrcaThread, rawEvent: unknown): Promise<void> {
    const ev = asRecord(rawEvent);
    if (!ev) return;
    const type = asString(ev.type);
    const page = asRecord(ev.page);
    const batch = asRecord(ev.batch);
    if (type === "snapshot" || type === "reset") {
      const epoch = asString(page?.epoch);
      if (type === "reset" && epoch && epoch !== state.textAppendReader.currentEpoch) {
        state.timeline.reset();
        state.previousTextByItemId.clear();
      }
      state.textAppendReader.reset(epoch);
      if (Array.isArray(page?.items)) this.ingestJournalItems(state, page.items as OrcaJournalRenderItem[]);
      return;
    }
    if (batch) {
      const cursor = asRecord(batch.cursor);
      const epoch = asString(cursor?.epoch);
      if (epoch && state.textAppendReader.handleEpoch(epoch)) {
        state.timeline.reset();
        state.previousTextByItemId.clear();
      }
      if (Array.isArray(batch.removedItemIds)) {
        state.textAppendReader.removeItems(batch.removedItemIds.filter((id): id is string => typeof id === "string"));
      }
      if (cursor && epoch) state.lastCursor = { epoch, sequence: typeof cursor.sequence === "number" ? cursor.sequence : 0 };
      if (Array.isArray(batch.items)) this.ingestJournalItems(state, batch.items as OrcaJournalRenderItem[]);
    }
  }

  private ingestJournalItems(state: BridgedOrcaThread, items: readonly OrcaJournalRenderItem[]): void {
    const sorted = [...items].sort((a, b) => (a.sequence !== b.sequence ? a.sequence - b.sequence : (a.sequenceIndex ?? 0) - (b.sequenceIndex ?? 0)));
    for (const rawItem of sorted) {
      const applied = state.textAppendReader.apply(rawItem);
      if (!applied.ok) {
        this.onLog?.("warn", `Orca textAppend desync on ${state.threadId}; re-subscribing`);
        void this.attachThreadSubscription(state, false).catch(() => undefined);
        return;
      }
      const translated = translateJournalItem(applied.item, state.threadId, "seg_1", state.previousTextByItemId);
      if (translated.pendingPermission) {
        state.pendingPermissions.set(translated.pendingPermission.requestId, translated.pendingPermission);
        this.permissionMediator.add(state.threadId, translated.pendingPermission);
      }
      if (translated.resolvedRequestId) {
        state.pendingPermissions.delete(translated.resolvedRequestId);
        this.permissionMediator.remove(state.threadId, translated.resolvedRequestId);
      }
      for (const ev of translated.events) {
        const record = state.timeline.append({ threadId: state.threadId, segmentId: ev.segmentId, kind: ev.kind, payload: ev.payload, ts: ev.ts });
        for (const sub of state.subscribers) sub.send({ type: "event", event: record });
      }
    }
  }

  async subscribeThread(threadId: string, afterSeq: number, sub: ClientSubscriber, syncEpoch?: string): Promise<ThreadSyncBatchMessage> {
    const state = this.getOrCreateThreadState(threadId);
    state.subscribers.add(sub);
    if (!this.disconnectedAt && !this.authFailed) {
      const opts = await this.transport.call<OrcaSessionOptionsResult>("agentSession.options", { sessionId: threadId }, { timeoutMs: 4_000 }).catch(() => null);
      if (opts) state.config = buildSessionConfigSnapshot(opts);
      if (!state.subHandle) await this.attachThreadSubscription(state, false).catch(() => undefined);
    }
    return state.timeline.buildSyncBatch({
      thread: this.buildThreadSummaryForState(state),
      segments: this.buildSegmentsForState(state),
      afterSeq,
      clientSyncEpoch: syncEpoch,
      pendingPermissions: Array.from(state.pendingPermissions.values()),
      config: state.config,
    });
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
    this.ensureWriteConnectionReady();
    const { operationId } = this.operations.getOrCreateOperationId(clientMessageId, threadId);
    const imageBlocks = attachments && attachments.length > 0
      ? await uploadPromptImagesToOrca(this.transport, threadId, attachments, this.hostCapabilities)
      : [];
    const body = { blocks: [{ type: "text", text: normalizeOrcaSendText(text) }, ...imageBlocks.map((b) => ({ ...b }))] };
    const envelope = buildSendEnvelope(threadId, body, {}, operationId);
    try {
      await this.transport.call("agentSession.send", { sessionId: threadId, body, envelope }, { timeoutMs: 12_000, envelope });
      this.operations.markStatus(clientMessageId, "committed");
      return { accepted: true };
    } catch (err) {
      if (err instanceof OrcaTransportError && err.retryable) this.operations.markStatus(clientMessageId, "unknown");
      throw this.mapError(err);
    }
  }

  async cancelTurn(threadId: string): Promise<{ cancelled: boolean }> {
    this.ensureWriteConnectionReady();
    const envelope = buildCancelEnvelope(threadId);
    await this.transport.call("agentSession.cancel", { sessionId: threadId, envelope }, { timeoutMs: 6_000, envelope });
    return { cancelled: true };
  }

  async replyPermission(
    threadId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    _resolvedByClientId: string,
    extra?: PermissionReplyExtra,
  ): Promise<{ resolved: true }> {
    this.ensureWriteConnectionReady();
    const cas = decodeCasRequestId(requestId);
    if (!cas) throw createBridgeError("INVALID_REQUEST", `Malformed Orca permission requestId: ${requestId}`);
    const state = this.threads.get(threadId);
    const isQuestion = state?.pendingPermissions.get(requestId)?.interactionType === "question";
    const claim = this.permissionMediator.claim(threadId, requestId);
    try {
      if (isQuestion) {
        const answers = extra?.answers && Object.keys(extra.answers).length > 0
          ? Object.entries(extra.answers).map(([questionId, val]) => ({
              questionId,
              optionIds: Array.isArray(val) ? val : [val],
              ...(extra.message !== undefined ? { other: extra.message } : {}),
            }))
          : undefined;
        const effectiveOptionId = answers ? undefined : (optionId ?? "cancel");
        const envelope = buildRespondToQuestionEnvelope(threadId, {
          itemId: cas.itemId, expectedRevision: cas.expectedRevision,
          ...(effectiveOptionId !== undefined ? { optionId: effectiveOptionId } : {}),
          ...(answers !== undefined ? { answers } : {}),
        });
        await this.transport.call("agentSession.respondToQuestion", {
          sessionId: threadId, itemId: cas.itemId, expectedRevision: cas.expectedRevision,
          ...(effectiveOptionId !== undefined ? { optionId: effectiveOptionId } : {}),
          ...(answers !== undefined ? { answers } : {}),
          envelope,
        }, { timeoutMs: 8_000, envelope });
      } else {
        const chosenOption = outcome === "cancelled" ? (optionId ?? "reject_once") : (optionId ?? "allow_once");
        const envelope = buildRespondToApprovalEnvelope(threadId, {
          itemId: cas.itemId, expectedRevision: cas.expectedRevision, optionId: chosenOption,
          ...(extra?.message !== undefined ? { feedback: extra.message } : {}),
        });
        await this.transport.call("agentSession.respondToApproval", {
          sessionId: threadId, itemId: cas.itemId, expectedRevision: cas.expectedRevision, optionId: chosenOption,
          ...(extra?.message !== undefined ? { feedback: extra.message } : {}),
          envelope,
        }, { timeoutMs: 8_000, envelope });
      }
      claim.commit();
      state?.pendingPermissions.delete(requestId);
      return { resolved: true };
    } catch (err) {
      claim.rollback();
      throw this.mapError(err);
    }
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    this.ensureWriteConnectionReady();
    return this.setConfigOption(threadId, modeId === "plan" || modeId === "default" ? "interactionMode" : "permissionMode", modeId);
  }

  async setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    this.ensureWriteConnectionReady();
    const key = configId === "permission_mode" ? "permissionMode" : configId === "fast_mode" ? "fastMode" : configId;
    const envelope = buildSetOptionEnvelope(threadId, key, value);
    await this.transport.call("agentSession.setOption", { sessionId: threadId, key, value, envelope }, { timeoutMs: 6_000, envelope });
    const state = this.getOrCreateThreadState(threadId);
    const opts = await this.transport.call<OrcaSessionOptionsResult>("agentSession.options", { sessionId: threadId }, { timeoutMs: 4_000 }).catch(() => null);
    if (opts) state.config = buildSessionConfigSnapshot(opts);
    return state.config;
  }

  getUsage(options?: { forceRefresh?: boolean }): UsageReportSnapshot {
    if (!this.disconnectedAt && !this.authFailed) this.catalog.triggerBackgroundUsageRefresh(this.transport, options?.forceRefresh === true);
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
    this.threads.clear();
    this.catalog.clearAll();
    this.transport.close();
  }
}

export async function createOrcaBridgeBackend(options: OrcaBridgeOptions): Promise<OrcaBridgeBackend> {
  const creds = readOrcaPairingCredentials(options.dataDir);
  if (!creds) throw createBridgeError("ORCA_UNPAIRED", "Orca is not paired yet. Paste an orca://pair code in the Kiteon Console to pair.");
  const backend = new OrcaBridgeBackend(options, creds);
  await backend.start();
  return backend;
}
