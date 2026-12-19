import crypto from "node:crypto";
import { asRecord, asString, BridgePermissionMediator, BridgeThreadTimeline, ConnectorManifestV1, createBridgeError } from "@kiteon/bridge-sdk";
import {
  BackendConnectionHealth, BUILTIN_CONNECTOR_MANIFESTS, ClientSubscriber, CreateWorkspaceOptions,
  DaemonIdentityHost, EngineListResult, IdentityAndTrustStore, IssuedPairingToken,
  KiteonDaemonIdentityHost, KiteonSessionBackend, PermissionReplyExtra, SwitchEngineResult,
  ThreadSyncBatchMessage, WorkspaceChangesOptions, WorkspaceFileDiffOptions,
} from "@kiteon/daemon";
import {
  BackendCapabilitiesSnapshot, EngineSegment, PromptImageAttachment, SessionConfigSnapshot,
  ThreadHistoryPage, ThreadSummary, UsageReportSnapshot, WorkspaceChangesSnapshot,
  WorkspaceDescriptor, WorkspaceDirectorySnapshot, WorkspaceFileDiffResult,
} from "@kiteon/protocol";
import { uploadPromptImagesToOrca } from "./orca-attachments.js";
import { OrcaCatalogCache } from "./orca-catalog.js";
import {
  buildCancelEnvelope, buildCreateWorktreeEnvelope, buildRespondToApprovalEnvelope,
  buildRespondToQuestionEnvelope, buildSendEnvelope, buildSetOptionEnvelope,
  normalizeOrcaSendText, OrcaOperationTracker,
} from "./orca-mutation.js";
import { classifyOrcaEndpointKind, readOrcaPairingCredentials, runOrcaPairingHandshake, saveOrcaPairingCredentials } from "./orca-pairing.js";
import {
  BridgedOrcaThread, emitPermissionResolved, handleJournalStreamEvent,
  OrcaStreamDeps, rememberLocallyResolvedPermission,
} from "./orca-stream.js";
import { buildLocalReceiptMeta, buildSessionConfigSnapshot, decodeCasRequestId, normalizeQuestionAnswerValues, OrcaTextAppendReader } from "./orca-translator.js";
import { OrcaSubscriptionHandle, OrcaTransport, OrcaTransportError, OrcaWebSocketFactory } from "./orca-transport.js";
import { OrcaCipherSuite, OrcaPairingCredentials, OrcaSessionOptionsResult } from "./orca-types.js";
import { fetchOrcaWorkspaceChanges, fetchOrcaWorkspaceFileDiff } from "./orca-workspace-diff.js";

export { runOrcaPairingHandshake };
export const KITEON_CONNECTOR_MANIFEST: ConnectorManifestV1 = BUILTIN_CONNECTOR_MANIFESTS.orca;
/** Grace window (15s) before transient transport disconnects surface as CONNECTOR_OFFLINE. */
const HARD_OFFLINE_MS = 15_000;
const MAX_IDLE_THREADS = 32;

function normalizeWorktreeId(rawId: string): string {
  return rawId.startsWith("id:") ? rawId.slice(3) : rawId;
}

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
            this.disconnectedAt = null;
            this.authFailed = false;
            this.hostCapabilities = status?.capabilities ?? this.hostCapabilities;
            this.persistPreferredCipherIfChanged(status?.capabilities, cipher);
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
        if (rec?.replaceAll === true || snapshots.length > 0) {
          this.catalog.applyTabsSnapshots(snapshots as never[], rec?.replaceAll === true);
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

  private async handleReconnect(): Promise<void> {
    if (!this.transport) return;
    try {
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
        try {
          await this.attachThreadSubscription(t, false);
        } catch (err) {
          this.onLog?.("warn", `Orca reconnect resubscribe warning for ${t.threadId}: ${err instanceof Error ? err.message : String(err)}`);
        }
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
    const hardOffline = this.authFailed || (this.disconnectedAt !== null && Date.now() - this.disconnectedAt >= HARD_OFFLINE_MS);
    const offlineReason = this.authFailed ? "Orca authentication rejected; re-pair in console" : "Orca host unreachable past grace window";
    const hasSessionAttach = this.hostCapabilities.includes("agent-session.attachments.v1") && this.hostCapabilities.includes("agent-session.attachments.phone.v1");
    return {
      schemaVersion: 1, backendId: "orca", displayName: KITEON_CONNECTOR_MANIFEST.displayName,
      continuityMode: "live_desktop", protocolSummary: KITEON_CONNECTOR_MANIFEST.protocolSummary,
      deleteSemantics: "archive", verificationTier: "contract_verified",
      ...(hardOffline ? {} : { extensions: { workspaceDiff: true, resolvedByDevice: true } }),
      capabilities: {
        compliantAccess: { level: "native" }, sessionCrud: { level: "emulated", reason: "delete_thread closes tab via agentSession.close" },
        turnStreaming: { level: "native" }, losslessSync: { level: "native" },
        liveDesktopContinuity: hardOffline ? { level: "unsupported", reason: offlineReason } : { level: "native" },
        processTransparency: { level: "native" }, structuredDiff: { level: "native" }, permissionApproval: { level: "native" },
        runtimeControls: { level: "native" }, imageAttachments: { level: hasSessionAttach ? "native" : "emulated" },
        historyPagination: { level: "emulated", reason: "Paginates bounded in-memory timeline" },
        commandsAndContext: { level: "native" }, workspaceHierarchy: { level: "native" },
        crossEngineHandoff: { level: "unsupported" }, providerUsage: { level: "partial" },
      },
    };
  }

  getWorkspaceChanges(options: WorkspaceChangesOptions): Promise<WorkspaceChangesSnapshot> {
    return fetchOrcaWorkspaceChanges({ catalog: this.catalog, callRpc: (m, p, t) => this.callRpc(m, p, t) }, options);
  }

  getWorkspaceFileDiff(options: WorkspaceFileDiffOptions): Promise<WorkspaceFileDiffResult> {
    return fetchOrcaWorkspaceFileDiff({ catalog: this.catalog, callRpc: (m, p, t) => this.callRpc(m, p, t) }, options);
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
    if (this.authFailed) throw createBridgeError("CONNECTOR_OFFLINE", "Orca authentication rejected; re-pair in console");
    if (this.disconnectedAt !== null && Date.now() - this.disconnectedAt >= HARD_OFFLINE_MS) {
      throw createBridgeError("CONNECTOR_OFFLINE", "Orca host unreachable");
    }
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
    const normId = normalizeWorktreeId(workspaceId);
    const existing = this.catalog.worktrees.get(normId);
    if (normId.startsWith("folder:") || existing?.workspaceKind === "folder-workspace" || this.catalog.folders.has(normId)) {
      throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Renaming folder workspaces is not supported via mobile RPC");
    }
    if (existing?.botHome) throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Renaming bot home workspace is not permitted");
    const title = titleInput.trim();
    await this.callRpc("worktree.set", { worktree: `id:${normId}`, displayName: title }, 6_000);
    if (existing) existing.displayName = title;
    return { workspaceId: normId, title, cwd: existing?.path ?? "", kind: "worktree" };
  }

  async archiveWorkspace(workspaceId: string): Promise<{ archived: true; workspaceId: string }> {
    const normId = normalizeWorktreeId(workspaceId);
    const wt = this.catalog.worktrees.get(normId);
    if (normId.startsWith("folder:") || wt?.workspaceKind === "folder-workspace" || this.catalog.folders.has(normId)) {
      throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Archiving folder workspaces is not supported");
    }
    if (wt?.botHome) throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Archiving bot home workspace is not permitted");
    await this.callRpc("worktree.set", { worktree: `id:${normId}`, isArchived: true }, 6_000);
    if (wt) wt.isArchived = true;
    return { archived: true, workspaceId: normId };
  }

  async createThread(cwdInput: string, engineId?: string, title?: string, modelId?: string, workspaceId?: string): Promise<ThreadSummary> {
    const sessionId = `sess_${crypto.randomUUID().replace(/-/g, "")}`;
    const agent = engineId || this.listEngines().defaultEngineId;
    const isFolder = workspaceId?.startsWith("folder:") ?? false;
    const folder = isFolder ? this.catalog.folders.get(workspaceId!.slice(7)) : undefined;
    const worktreeRef = isFolder ? (folder?.folderPath || cwdInput) : workspaceId ? `id:${normalizeWorktreeId(workspaceId)}` : cwdInput;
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
    if (st) { st.title = nextTitle; st.conversationName = nextTitle; }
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
    if (state.subscribers.size === 0 && (state.subHandle || state.attachInFlight)) {
      state.attachGeneration += 1;
      state.pendingDesyncReset = true;
      const handle = state.subHandle;
      state.subHandle = undefined;
      if (handle) void handle.unsubscribe().catch(() => undefined);
    }
    this.pruneIdleThreads();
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
      } else {
        // Non-retryable pre-send/validation error (e.g. OUTBOUND_FRAME_TOO_LARGE): never leak cachedBody.
        this.operations.clearCachedBody(clientMessageId, threadId, err instanceof OrcaTransportError && err.code === "OUTBOUND_FRAME_TOO_LARGE");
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
        const normalizedAnswers = hasAnswers ? normalizeQuestionAnswerValues(pending, extra!.answers!) : undefined;
        const hasFreeText = typeof extra?.message === "string" && extra.message.trim().length > 0;
        const answers = normalizedAnswers
          ? Object.entries(normalizedAnswers).map(([questionId, val], idx, arr) => ({
              questionId, optionIds: Array.isArray(val) ? val : [val],
              ...(hasFreeText && idx === arr.length - 1 ? { other: extra!.message! } : {}),
            }))
          : hasFreeText ? [{ questionId: pending?.questions?.[0]?.id ?? "0", optionIds: [], other: extra!.message! }] : undefined;
        const effectiveOptionId = answers ? undefined : (optionId ?? "cancel");
        const fields = { itemId: cas.itemId, expectedRevision: cas.expectedRevision, ...(effectiveOptionId !== undefined ? { optionId: effectiveOptionId } : {}), ...(answers !== undefined ? { answers } : {}) };
        await transport.call("agentSession.respondToQuestion", { ...fields, envelope: buildRespondToQuestionEnvelope(threadId, fields) }, { timeoutMs: 8_000 });
        claim.commit();
        if (state) {
          rememberLocallyResolvedPermission(state, cas.itemId, requestId);
          emitPermissionResolved(state, requestId, outcome, effectiveOptionId, buildLocalReceiptMeta({ pending, isQuestion: true, outcome, optionId: effectiveOptionId }));
        }
      } else {
        const chosenOption = outcome === "cancelled" ? (optionId ?? "reject_once") : (optionId ?? "allow_once");
        const hasFeedback = typeof extra?.message === "string" && extra.message.trim().length > 0;
        const fields = { itemId: cas.itemId, expectedRevision: cas.expectedRevision, optionId: chosenOption, ...(hasFeedback ? { feedback: extra!.message! } : {}) };
        await transport.call("agentSession.respondToApproval", { ...fields, envelope: buildRespondToApprovalEnvelope(threadId, fields) }, { timeoutMs: 8_000 });
        claim.commit();
        if (state) {
          rememberLocallyResolvedPermission(state, cas.itemId, requestId);
          emitPermissionResolved(state, requestId, outcome, chosenOption, buildLocalReceiptMeta({ pending, isQuestion: false, outcome, optionId: chosenOption }));
        }
      }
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
