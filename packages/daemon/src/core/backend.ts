import {
  AsyncQuestionNotice,
  BackendCapabilitiesSnapshot,
  DaemonMessage,
  EngineDescriptor,
  EngineSegment,
  PromptImageAttachment,
  QueueActionType,
  SendPromptDelivery,
  ServerQueueSnapshot,
  SessionConfigSnapshot,
  ThreadSummary,
  ThreadHistoryPage,
  UsageReportSnapshot,
  WorkspaceChangeArea,
  WorkspaceChangesSnapshot,
  WorkspaceDescriptor,
  WorkspaceDirectorySnapshot,
  WorkspaceFileDiffResult,
  WorkspaceKind,
  WorkItemAttachmentContent,
  WorkItemAttachmentKind,
  WorkItemDetail,
  WorkItemReplyResult,
  WorkItemsAttentionSnapshot,
  WorkItemsListResult,
} from "@kiteon/protocol";
import { KiteonDaemonIdentityHost } from "./identity-host.js";

export interface BackendConnectionHealth {
  ok: boolean;
  authRequired?: boolean;
  latencyMs?: number;
  error?: string;
}

export interface WorkspaceChangesOptions {
  workspaceId?: string;
  threadId?: string;
  includeBranchCompare?: boolean;
  baseRef?: string;
}

export interface WorkspaceFileDiffOptions {
  workspaceId?: string;
  threadId?: string;
  path: string;
  area?: WorkspaceChangeArea;
  staged?: boolean;
  oldPath?: string;
  baseRef?: string;
}

export interface ListWorkItemsOptions {
  workspaceId?: string;
  threadId?: string;
  ownerId?: string;
  needsAttentionOnly?: boolean;
  closedCursor?: string;
  closedOnly?: boolean;
}

export interface GetWorkItemOptions {
  itemRef: string;
  workspaceId?: string;
  threadId?: string;
  ownerId?: string;
  beforeCursor?: string;
}

export interface ReplyWorkItemOptions {
  itemId: string;
  workspaceId?: string;
  threadId?: string;
  text: string;
  promptId?: string;
  skippedIndices?: number[];
  plainComment?: boolean;
  clientRequestId?: string;
}

export interface ReadWorkItemAttachmentOptions {
  itemId: string;
  workspaceId?: string;
  threadId?: string;
  attachmentRef: string;
  kind: WorkItemAttachmentKind;
  offset?: number;
  length?: number;
}

export interface MarkWorkItemsOpenedOptions {
  workspaceId?: string;
  ownerId?: string;
  seenEventId?: string;
}

export interface CreateWorkspaceOptions {
  kind: WorkspaceKind;
  path?: string;
  projectId?: string;
  title?: string;
  mode?: "branch-off" | "checkout";
  branchName?: string;
  baseBranch?: string;
}

export interface ClientSubscriber {
  clientId: string;
  send(msg: DaemonMessage): void;
}

export interface EngineListResult {
  engines: EngineDescriptor[];
  defaultEngineId: string;
}

export type ThreadSyncBatchMessage = Extract<DaemonMessage, { type: "sync_batch" }>;

export interface SwitchEngineResult {
  thread: ThreadSummary;
  segment: EngineSegment;
  config: SessionConfigSnapshot;
}

/**
 * Pluggable backend contract consumed by `KiteonSessionRouter`, `KiteonWsServer`,
 * and `RelayUplinkClient`.
 *
 * Implementations can either orchestrate local stdio ACP servers directly
 * (`DaemonCore`, `--backend acp`) or bridge to an external local agent host
 * (e.g. `@kiteon/bridge-paseo`, `--backend paseo`) while sharing the exact same
 * `kiteon-e2ee-v1` transport, Ed25519 host identity, pairing store, and blind relay.
 */
export interface SendPromptOptions {
  delivery?: SendPromptDelivery;
}

export interface QueueActionOptions {
  action: QueueActionType;
  messageId?: string;
  text?: string;
  beforeMessageId?: string | null;
  afterMessageId?: string;
}

export interface QueueActionResult {
  ok: true;
  serverQueue?: ServerQueueSnapshot;
}

export interface SkipAsyncQuestionResult {
  skipped: true;
  asyncQuestion?: AsyncQuestionNotice | null;
}

export interface PermissionReplyExtra {
  answers?: Record<string, string | string[]>;
  updatedInput?: Record<string, unknown>;
  message?: string;
}

export interface KiteonSessionBackend extends KiteonDaemonIdentityHost {
  registerConnection(sub: ClientSubscriber): void;
  unregisterConnection(sub: ClientSubscriber): void;

  listEngines(): Promise<EngineListResult> | EngineListResult;
  probeEngineModels(options?: {
    engineId?: string;
    force?: boolean;
    cwd?: string;
  }): Promise<EngineListResult>;

  listThreads(): Promise<ThreadSummary[]> | ThreadSummary[];
  createThread(
    cwdInput: string,
    engineId?: string,
    title?: string,
    modelId?: string,
    workspaceId?: string,
  ): Promise<ThreadSummary>;
  renameThread(threadId: string, titleInput: string): Promise<ThreadSummary>;
  deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }>;

  listWorkspaces?(): Promise<WorkspaceDirectorySnapshot> | WorkspaceDirectorySnapshot;
  createWorkspace?(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor>;
  renameWorkspace?(workspaceId: string, titleInput: string): Promise<WorkspaceDescriptor>;
  archiveWorkspace?(workspaceId: string): Promise<{ archived: true; workspaceId: string }>;

  switchEngine(
    threadId: string,
    targetEngineId: string,
    options?: { modelId?: string; includeHandoffContext?: boolean; handoffNote?: string },
  ): Promise<SwitchEngineResult>;

  subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
    syncEpoch?: string,
  ): Promise<ThreadSyncBatchMessage> | ThreadSyncBatchMessage;
  getThreadHistory(
    threadId: string,
    historyCursor: string,
    syncEpoch?: string,
  ): Promise<ThreadHistoryPage> | ThreadHistoryPage;
  unsubscribeThread(threadId: string, sub: ClientSubscriber): Promise<void> | void;

  sendPrompt(
    threadId: string,
    text: string,
    clientMessageId?: string,
    attachments?: PromptImageAttachment[],
    options?: SendPromptOptions,
  ): Promise<{ accepted: true }>;
  performQueueAction?(threadId: string, options: QueueActionOptions): Promise<QueueActionResult>;
  skipAsyncQuestion?(threadId: string, itemId: string): Promise<SkipAsyncQuestionResult>;
  cancelTurn(threadId: string): Promise<{ cancelled: boolean }> | { cancelled: boolean };
  replyPermission(
    threadId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    resolvedByClientId: string,
    extra?: PermissionReplyExtra,
  ): Promise<{ resolved: true }> | { resolved: true };

  setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot>;
  setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot>;

  getUsage?(options?: { forceRefresh?: boolean }): Promise<UsageReportSnapshot> | UsageReportSnapshot;
  getCapabilities?(): Promise<BackendCapabilitiesSnapshot> | BackendCapabilitiesSnapshot;
  getConnectionHealth?(): Promise<BackendConnectionHealth> | BackendConnectionHealth;
  getWorkspaceChanges?(options: WorkspaceChangesOptions): Promise<WorkspaceChangesSnapshot> | WorkspaceChangesSnapshot;
  getWorkspaceFileDiff?(options: WorkspaceFileDiffOptions): Promise<WorkspaceFileDiffResult> | WorkspaceFileDiffResult;
  listWorkItems?(options: ListWorkItemsOptions): Promise<WorkItemsListResult> | WorkItemsListResult;
  getWorkItem?(options: GetWorkItemOptions): Promise<WorkItemDetail> | WorkItemDetail;
  replyWorkItem?(options: ReplyWorkItemOptions): Promise<WorkItemReplyResult> | WorkItemReplyResult;
  readWorkItemAttachment?(options: ReadWorkItemAttachmentOptions): Promise<WorkItemAttachmentContent> | WorkItemAttachmentContent;
  markWorkItemsOpened?(options: MarkWorkItemsOpenedOptions): Promise<{ seenEventId?: string }> | { seenEventId?: string };
  getWorkItemsAttention?(): WorkItemsAttentionSnapshot | null;

  shutdown(): Promise<void>;
}

export function createDaemonError(code: string, message: string): Error & { code: string } {
  const err = new Error(message) as Error & { code: string };
  err.code = code;
  return err;
}
