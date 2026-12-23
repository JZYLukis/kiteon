import {
  BackendCapabilitiesSnapshot,
  EngineSegment,
  PromptImageAttachment,
  SessionConfigSnapshot,
  ThreadHistoryPage,
  ThreadSummary,
  UsageReportSnapshot,
  WorkspaceChangesSnapshot,
  WorkspaceDescriptor,
  WorkspaceDirectorySnapshot,
  WorkspaceFileDiffResult,
  WorkItemAttachmentContent,
  WorkItemDetail,
  WorkItemReplyResult,
  WorkItemsAttentionSnapshot,
  WorkItemsListResult,
} from "@kiteon/protocol";
import {
  BackendConnectionHealth,
  ClientSubscriber,
  createDaemonError,
  CreateWorkspaceOptions,
  EngineListResult,
  GetWorkItemOptions,
  KiteonSessionBackend,
  ListWorkItemsOptions,
  MarkWorkItemsOpenedOptions,
  PermissionReplyExtra,
  QueueActionOptions,
  QueueActionResult,
  ReadWorkItemAttachmentOptions,
  ReplyWorkItemOptions,
  SendPromptOptions,
  SkipAsyncQuestionResult,
  SwitchEngineResult,
  ThreadSyncBatchMessage,
  WorkspaceChangesOptions,
  WorkspaceFileDiffOptions,
} from "./backend.js";
import { IssuedPairingToken, KiteonDaemonIdentityHost } from "./identity-host.js";
import { IdentityAndTrustStore } from "../store/event-journal.js";

/**
 * Delegating backend wrapper that pins a single long-lived `DaemonIdentityHost`
 * (Ed25519 host identity, paired trust store, and pairing tokens) while allowing
 * hot-swapping the active execution backend (`DaemonCore` <-> `PaseoBridgeBackend`)
 * with zero mobile re-pairing.
 */
export class SwitchableSessionBackend implements KiteonSessionBackend {
  private readonly identityHost: KiteonDaemonIdentityHost;
  private activeBackend: KiteonSessionBackend;

  constructor(identityHost: KiteonDaemonIdentityHost, initialBackend: KiteonSessionBackend) {
    this.identityHost = identityHost;
    this.activeBackend = initialBackend;
  }

  get currentBackend(): KiteonSessionBackend {
    return this.activeBackend;
  }

  replaceBackend(nextBackend: KiteonSessionBackend): KiteonSessionBackend {
    const previous = this.activeBackend;
    this.activeBackend = nextBackend;
    return previous;
  }

  // Identity host methods always stay pinned to the single persistent host identity
  get identityStore(): IdentityAndTrustStore {
    return this.identityHost.identityStore;
  }

  issuePairingToken(ttlMs?: number): IssuedPairingToken {
    return this.identityHost.issuePairingToken(ttlMs);
  }

  hasValidPairingTokenId(candidateTokenId: string): boolean {
    return this.identityHost.hasValidPairingTokenId(candidateTokenId);
  }

  verifyAndConsumePairingProof(
    candidateTokenId: string,
    transcriptHash: Uint8Array,
    proofBytes: Uint8Array,
  ): boolean {
    return this.identityHost.verifyAndConsumePairingProof(candidateTokenId, transcriptHash, proofBytes);
  }

  // Session methods delegate dynamically to the currently active backend
  registerConnection(sub: ClientSubscriber): void {
    this.activeBackend.registerConnection(sub);
  }

  unregisterConnection(sub: ClientSubscriber): void {
    this.activeBackend.unregisterConnection(sub);
  }

  listEngines(): Promise<EngineListResult> | EngineListResult {
    return this.activeBackend.listEngines();
  }

  probeEngineModels(options?: {
    engineId?: string;
    force?: boolean;
    cwd?: string;
  }): Promise<EngineListResult> {
    return this.activeBackend.probeEngineModels(options);
  }

  listThreads(): Promise<ThreadSummary[]> | ThreadSummary[] {
    return this.activeBackend.listThreads();
  }

  createThread(
    cwdInput: string,
    engineId?: string,
    title?: string,
    modelId?: string,
    workspaceId?: string,
  ): Promise<ThreadSummary> {
    return this.activeBackend.createThread(cwdInput, engineId, title, modelId, workspaceId);
  }

  renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    return this.activeBackend.renameThread(threadId, titleInput);
  }

  deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    return this.activeBackend.deleteThread(threadId);
  }

  listWorkspaces(): Promise<WorkspaceDirectorySnapshot> | WorkspaceDirectorySnapshot {
    if (this.activeBackend.listWorkspaces) {
      return this.activeBackend.listWorkspaces();
    }
    return { supported: false, projects: [], workspaces: [] };
  }

  createWorkspace(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor> {
    if (!this.activeBackend.createWorkspace) {
      return Promise.reject(
        createDaemonError("UNSUPPORTED_BY_BACKEND", "Workspace creation is not supported by this backend"),
      );
    }
    return this.activeBackend.createWorkspace(options);
  }

  renameWorkspace(workspaceId: string, titleInput: string): Promise<WorkspaceDescriptor> {
    if (!this.activeBackend.renameWorkspace) {
      return Promise.reject(
        createDaemonError("UNSUPPORTED_BY_BACKEND", "Workspace renaming is not supported by this backend"),
      );
    }
    return this.activeBackend.renameWorkspace(workspaceId, titleInput);
  }

  archiveWorkspace(workspaceId: string): Promise<{ archived: true; workspaceId: string }> {
    if (!this.activeBackend.archiveWorkspace) {
      return Promise.reject(
        createDaemonError("UNSUPPORTED_BY_BACKEND", "Workspace archiving is not supported by this backend"),
      );
    }
    return this.activeBackend.archiveWorkspace(workspaceId);
  }

  switchEngine(
    threadId: string,
    targetEngineId: string,
    options?: { modelId?: string; includeHandoffContext?: boolean; handoffNote?: string },
  ): Promise<SwitchEngineResult> {
    return this.activeBackend.switchEngine(threadId, targetEngineId, options);
  }

  subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
    syncEpoch?: string,
  ): Promise<ThreadSyncBatchMessage> | ThreadSyncBatchMessage {
    return this.activeBackend.subscribeThread(threadId, afterSeq, sub, syncEpoch);
  }

  getThreadHistory(
    threadId: string,
    historyCursor: string,
    syncEpoch?: string,
  ): Promise<ThreadHistoryPage> | ThreadHistoryPage {
    return this.activeBackend.getThreadHistory(threadId, historyCursor, syncEpoch);
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): Promise<void> | void {
    return this.activeBackend.unsubscribeThread(threadId, sub);
  }

  sendPrompt(
    threadId: string,
    text: string,
    clientMessageId?: string,
    attachments?: PromptImageAttachment[],
    options?: SendPromptOptions,
  ): Promise<{ accepted: true }> {
    return this.activeBackend.sendPrompt(threadId, text, clientMessageId, attachments, options);
  }

  performQueueAction(threadId: string, options: QueueActionOptions): Promise<QueueActionResult> {
    if (!this.activeBackend.performQueueAction) {
      return Promise.reject(
        createDaemonError("UNSUPPORTED_BY_BACKEND", "Server queue actions are not supported by this backend"),
      );
    }
    return this.activeBackend.performQueueAction(threadId, options);
  }

  skipAsyncQuestion(threadId: string, itemId: string): Promise<SkipAsyncQuestionResult> {
    if (!this.activeBackend.skipAsyncQuestion) {
      return Promise.reject(
        createDaemonError("UNSUPPORTED_BY_BACKEND", "Async questions are not supported by this backend"),
      );
    }
    return this.activeBackend.skipAsyncQuestion(threadId, itemId);
  }

  cancelTurn(threadId: string): Promise<{ cancelled: boolean }> | { cancelled: boolean } {
    return this.activeBackend.cancelTurn(threadId);
  }

  replyPermission(
    threadId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    resolvedByClientId: string,
    extra?: PermissionReplyExtra,
  ): Promise<{ resolved: true }> | { resolved: true } {
    return this.activeBackend.replyPermission(
      threadId,
      requestId,
      outcome,
      optionId,
      resolvedByClientId,
      extra,
    );
  }

  setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    return this.activeBackend.setMode(threadId, modeId);
  }

  setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    return this.activeBackend.setConfigOption(threadId, configId, value);
  }

  getUsage(options?: { forceRefresh?: boolean }): Promise<UsageReportSnapshot> | UsageReportSnapshot {
    if (this.activeBackend.getUsage) {
      return this.activeBackend.getUsage(options);
    }
    return Promise.resolve(this.listThreads()).then((threads) => {
      const byEngine = Object.create(null) as Record<string, number>;
      let activeThreads = 0;
      for (const t of threads) {
        if (t.status === "running" || t.status === "waiting_permission") {
          activeThreads += 1;
        }
        const eng = t.activeEngineId?.trim() || "acp";
        byEngine[eng] = (byEngine[eng] ?? 0) + 1;
      }
      return {
        fetchedAt: Date.now(),
        source: "acp" as const,
        providers: [],
        localSummary: { activeThreads, totalThreads: threads.length, byEngine: { ...byEngine } },
      };
    });
  }

  getCapabilities(): Promise<BackendCapabilitiesSnapshot> | BackendCapabilitiesSnapshot {
    if (this.activeBackend.getCapabilities) {
      return this.activeBackend.getCapabilities();
    }
    return {
      schemaVersion: 1,
      backendId: "custom",
      displayName: "Custom Backend",
      continuityMode: "headless_local",
      protocolSummary: "Custom KiteonSessionBackend",
      deleteSemantics: "delete",
      capabilities: {
        compliantAccess: { level: "native" },
        sessionCrud: { level: "native" },
        turnStreaming: { level: "native" },
        losslessSync: { level: "native" },
        liveDesktopContinuity: { level: "unsupported" },
        processTransparency: { level: "native" },
        structuredDiff: { level: "native" },
        permissionApproval: { level: "native" },
        runtimeControls: { level: "native" },
        imageAttachments: { level: "unsupported" },
        historyPagination: { level: "unsupported" },
        commandsAndContext: { level: "unsupported" },
        workspaceHierarchy: { level: this.activeBackend.listWorkspaces ? "native" : "unsupported" },
        crossEngineHandoff: { level: "unsupported" },
        providerUsage: { level: this.activeBackend.getUsage ? "partial" : "unsupported" },
      },
    };
  }

  getConnectionHealth(): Promise<BackendConnectionHealth> | BackendConnectionHealth {
    if (this.activeBackend.getConnectionHealth) {
      return this.activeBackend.getConnectionHealth();
    }
    return { ok: true };
  }

  getWorkspaceChanges(options: WorkspaceChangesOptions): Promise<WorkspaceChangesSnapshot> | WorkspaceChangesSnapshot {
    if (this.activeBackend.getWorkspaceChanges) {
      return this.activeBackend.getWorkspaceChanges(options);
    }
    return { supported: false, entries: [] };
  }

  getWorkspaceFileDiff(options: WorkspaceFileDiffOptions): Promise<WorkspaceFileDiffResult> | WorkspaceFileDiffResult {
    if (!this.activeBackend.getWorkspaceFileDiff) {
      return Promise.reject(
        createDaemonError("UNSUPPORTED_BY_BACKEND", "Workspace diff is not supported by this backend"),
      );
    }
    return this.activeBackend.getWorkspaceFileDiff(options);
  }

  listWorkItems(options: ListWorkItemsOptions): Promise<WorkItemsListResult> | WorkItemsListResult {
    if (this.activeBackend.listWorkItems) {
      return this.activeBackend.listWorkItems(options);
    }
    return { supported: false, items: [], counts: {} };
  }

  getWorkItem(options: GetWorkItemOptions): Promise<WorkItemDetail> | WorkItemDetail {
    if (!this.activeBackend.getWorkItem) {
      return Promise.reject(createDaemonError("UNSUPPORTED_BY_BACKEND", "Work items are not supported by this backend"));
    }
    return this.activeBackend.getWorkItem(options);
  }

  replyWorkItem(options: ReplyWorkItemOptions): Promise<WorkItemReplyResult> | WorkItemReplyResult {
    if (!this.activeBackend.replyWorkItem) {
      return Promise.reject(createDaemonError("UNSUPPORTED_BY_BACKEND", "Work items are not supported by this backend"));
    }
    return this.activeBackend.replyWorkItem(options);
  }

  readWorkItemAttachment(
    options: ReadWorkItemAttachmentOptions,
  ): Promise<WorkItemAttachmentContent> | WorkItemAttachmentContent {
    if (!this.activeBackend.readWorkItemAttachment) {
      return Promise.reject(
        createDaemonError("UNSUPPORTED_BY_BACKEND", "Work item attachments are not supported by this backend"),
      );
    }
    return this.activeBackend.readWorkItemAttachment(options);
  }

  markWorkItemsOpened(options: MarkWorkItemsOpenedOptions): Promise<{ seenEventId?: string }> | { seenEventId?: string } {
    if (!this.activeBackend.markWorkItemsOpened) {
      return Promise.reject(createDaemonError("UNSUPPORTED_BY_BACKEND", "Work items are not supported by this backend"));
    }
    return this.activeBackend.markWorkItemsOpened(options);
  }

  getWorkItemsAttention(): WorkItemsAttentionSnapshot | null {
    return this.activeBackend.getWorkItemsAttention?.() ?? null;
  }

  shutdown(): Promise<void> {
    return this.activeBackend.shutdown();
  }
}

export type { EngineSegment };
