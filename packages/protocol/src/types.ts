import type {
  AsyncQuestionNotice,
  QueueActionType,
  SendPromptDelivery,
  ServerQueueSnapshot,
} from "./queue-types.js";
import type {
  BackendCapabilityExtensions,
  WorkspaceCategory,
  WorkspaceChangeArea,
  WorkspaceReviewBadge,
} from "./workspace-diff-types.js";
import type {
  WorkItemAttachmentKind,
  WorkItemsAttentionSnapshot,
} from "./work-item-types.js";

export type {
  AsyncQuestionNotice,
  QueueActionType,
  SendPromptDelivery,
  ServerQueueItemState,
  ServerQueuePauseReason,
  ServerQueueSendMode,
  ServerQueueSnapshot,
  ServerQueuedMessageItem,
} from "./queue-types.js";

export const PROTOCOL_VERSION = 1 as const;

export const ALLOWED_IMAGE_MIME_TYPES = ["image/png", "image/jpeg", "image/webp"] as const;
export type AllowedImageMimeType = (typeof ALLOWED_IMAGE_MIME_TYPES)[number];

export const MAX_PROMPT_ATTACHMENTS = 4;
export const MAX_ATTACHMENT_BASE64_CHARS = 2 * 1024 * 1024; // ~1.5 MiB raw image per attachment
export const MAX_TOTAL_ATTACHMENTS_BASE64_CHARS = 6 * 1024 * 1024; // ~4.5 MiB raw total per prompt

export interface PromptImageAttachment {
  mimeType: AllowedImageMimeType;
  data: string; // standard base64 (no data: URI prefix)
  fileName?: string;
}

export interface PromptAttachmentSummary {
  mimeType: AllowedImageMimeType;
  fileName?: string;
  sizeBytes: number;
}

export type Direction = "c2d" | "d2c";

// ---------------------------------------------------------------------------
// Unencrypted Handshake & Encrypted Envelope Wire Frames
// ---------------------------------------------------------------------------

export interface ClientHelloFrame {
  type: "client_hello";
  v: typeof PROTOCOL_VERSION;
  clientId: string;
  clientIdentityPub: string; // canonical base64url(32B Ed25519 pubkey)
  clientEphPub: string; // canonical base64url(32B X25519 pubkey)
  clientNonce: string; // canonical base64url(32B random)
  clientLabel?: string;
  pairingTokenId?: string; // canonical base64url(SHA-256("kiteon-pair-id" || pairingToken)); raw token never sent!
}

export interface ServerHelloFrame {
  type: "server_hello";
  v: typeof PROTOCOL_VERSION;
  daemonIdentityPub: string; // canonical base64url(32B Ed25519 pubkey)
  daemonEphPub: string; // canonical base64url(32B X25519 pubkey)
  daemonNonce: string; // canonical base64url(32B random)
  serverSig: string; // canonical base64url(64B Ed25519 sig over "kiteon-server-auth" || H)
}

export interface ClientAuthFrame {
  type: "client_auth";
  v: typeof PROTOCOL_VERSION;
  clientSig: string; // canonical base64url(64B Ed25519 sig over "kiteon-client-auth" || H)
  pairingProof?: string; // canonical base64url(32B HMAC-SHA256(pairingToken, "kiteon-pair-auth" || H))
}

export interface ServerReadyFrame {
  type: "server_ready";
  v: typeof PROTOCOL_VERSION;
  daemonId: string;
  daemonName: string;
  paired: boolean;
}

export interface HandshakeErrorFrame {
  type: "handshake_error";
  v: typeof PROTOCOL_VERSION;
  code:
    | "INVALID_FRAME"
    | "UNSUPPORTED_VERSION"
    | "UNAUTHORIZED"
    | "INVALID_PAIRING_TOKEN"
    | "INVALID_SIGNATURE"
    | "HANDSHAKE_TIMEOUT"
    | "DAEMON_OFFLINE";
  message: string;
}

export interface EncryptedEnvelopeFrame {
  type: "enc";
  v: typeof PROTOCOL_VERSION;
  n: number; // strictly monotonic frame counter starting at 1
  ct: string; // base64(ciphertext || 16B GCM authTag)
}

export type HandshakeFrame =
  | ClientHelloFrame
  | ServerHelloFrame
  | ClientAuthFrame
  | ServerReadyFrame
  | HandshakeErrorFrame;

// ---------------------------------------------------------------------------
// Domain Model: Thread (1) : EngineSegments (N) & Monotonic Event Log
// ---------------------------------------------------------------------------

export const VERIFICATION_TIERS = [
  "gate0_verified",
  "contract_verified",
  "unverified_custom",
] as const;
export type VerificationTier = (typeof VERIFICATION_TIERS)[number];

export interface EngineRuntimeCapabilities {
  supportsImages?: boolean;
  supportsLoadSession?: boolean;
  requiresAuth?: boolean;
  authMethods?: string[];
  probedAt?: number;
}

export interface EngineDescriptor {
  id: string;
  name: string;
  isDefault?: boolean;
  models?: ConfigOptionValue[];
  defaultModelId?: string;
  lastModelId?: string;
  modelsUpdatedAt?: number;
  // Optional multi-connector origin metadata (ADR 0008). Omitted in single-backend mode.
  connectorId?: string;
  connectorName?: string;
  // Optional verification honesty badge & dynamically probed engine capabilities (Batch 5.6-F).
  verificationTier?: VerificationTier;
  capabilities?: EngineRuntimeCapabilities;
}

export interface EngineSegment {
  segmentId: string;
  engineId: string;
  engineSessionId: string;
  cwd: string;
  startedAt: number;
  endedAt?: number;
  modelId?: string;
  modeId?: string;
  handoffFromEngineId?: string;
}

export type WorkspaceKind = "directory" | "worktree";
export type ProjectKind = "directory" | "git" | "non_git";

export interface ProjectDescriptor {
  projectId: string;
  name: string;
  rootPath: string;
  kind?: ProjectKind;
  connectorId?: string;
  connectorName?: string;
}

export interface WorkspaceDescriptor {
  workspaceId: string;
  title: string;
  cwd: string;
  projectId?: string;
  projectName?: string;
  kind: WorkspaceKind;
  branch?: string;
  pinned?: boolean;
  createdAt?: number;
  updatedAt?: number;
  connectorId?: string;
  connectorName?: string;
  category?: WorkspaceCategory;
  parentWorkspaceId?: string;
  reviewBadge?: WorkspaceReviewBadge;
  dirtyCount?: number;
  unread?: boolean;
}

export interface WorkspaceDirectorySnapshot {
  supported: boolean;
  projects: ProjectDescriptor[];
  workspaces: WorkspaceDescriptor[];
}

export interface ThreadSummary {
  threadId: string;
  title: string;
  cwd: string;
  activeSegmentId: string;
  activeEngineId: string;
  status: "idle" | "running" | "waiting_permission" | "error";
  latestSeq: number;
  createdAt: number;
  updatedAt: number;
  // Optional hierarchy metadata populated by workspace-capable backends (e.g. Paseo).
  // Native ACP omits these fields so clients degrade cleanly to cwd-based grouping.
  projectId?: string;
  projectName?: string;
  workspaceId?: string;
  workspaceTitle?: string;
  workspaceKind?: WorkspaceKind;
  branch?: string;
  // Optional multi-connector origin metadata (ADR 0008). Omitted in single-backend mode.
  connectorId?: string;
  connectorName?: string;
  isHomeThread?: boolean;
  workspaceCategory?: WorkspaceCategory;
}

export interface DiffContent {
  path: string;
  oldText?: string;
  newText: string;
}

export interface PermissionOption {
  optionId: string;
  name: string;
  kind: string; // allow_once | allow_always | reject_once | reject_always | other
}

export type InteractionType = "permission" | "question" | "plan" | "mode";

export interface InteractionQuestionOption {
  label: string;
  description?: string;
  value?: string;
  optionId?: string;
}

export interface InteractionQuestion {
  id?: string;
  header?: string;
  question: string;
  multiSelect?: boolean;
  allowOther?: boolean;
  options: InteractionQuestionOption[];
}

export interface PendingPermission {
  requestId: string;
  threadId: string;
  segmentId: string;
  toolCallId?: string;
  title: string;
  kind?: string;
  interactionType?: InteractionType;
  description?: string;
  questions?: InteractionQuestion[];
  locations?: string[];
  diffs?: DiffContent[];
  rawInput?: Record<string, unknown>;
  options: PermissionOption[];
  createdAt: number;
}

export interface ConfigOptionValue {
  value: string;
  name: string;
  description?: string;
}

export interface ConfigOption {
  id: string;
  name: string;
  category?: string;
  currentValue: string;
  options: ConfigOptionValue[];
}

export interface SlashCommandInfo {
  name: string;
  description?: string;
}

export interface UsageWindowMetric {
  id: string;
  label: string;
  usedPercent?: number;
  remainingPercent?: number;
  resetsAt?: string;
  tone?: "default" | "ok" | "warning" | "danger";
  /** Window length in seconds when the upstream source reports it (5h = 18000, 7d = 604800). */
  durationSeconds?: number;
}

export interface UsageProviderReport {
  id: string;
  providerId: string;
  displayName: string;
  planLabel?: string;
  accountLabel?: string;
  status: "available" | "unavailable" | "error";
  windows: UsageWindowMetric[];
  notes?: string[];
  error?: string;
  fetchedAt?: number;
}

export interface UsageLocalSummary {
  activeThreads: number;
  totalThreads: number;
  byEngine: Record<string, number>;
}

export interface UsageReportSnapshot {
  fetchedAt: number;
  source: "paseo" | "acp" | "demo" | "aggregate" | (string & {});
  providers: UsageProviderReport[];
  localSummary: UsageLocalSummary;
}

// ---------------------------------------------------------------------------
// Single-Source-of-Truth Backend Capability Contract (ADR 0007)
// ---------------------------------------------------------------------------

export const CAPABILITY_SUPPORT_LEVELS = ["native", "emulated", "partial", "unsupported"] as const;
export type CapabilitySupportLevel = (typeof CAPABILITY_SUPPORT_LEVELS)[number];

export const BACKEND_CONTINUITY_MODES = ["live_desktop", "headless_local"] as const;
export type BackendContinuityMode = (typeof BACKEND_CONTINUITY_MODES)[number];

export const THREAD_DELETE_SEMANTICS = ["delete", "archive"] as const;
export type ThreadDeleteSemantics = (typeof THREAD_DELETE_SEMANTICS)[number];

export const BACKEND_CAPABILITY_KEYS = [
  "compliantAccess",
  "sessionCrud",
  "turnStreaming",
  "losslessSync",
  "liveDesktopContinuity",
  "processTransparency",
  "structuredDiff",
  "permissionApproval",
  "runtimeControls",
  "imageAttachments",
  "historyPagination",
  "commandsAndContext",
  "workspaceHierarchy",
  "crossEngineHandoff",
  "providerUsage",
] as const;

export type BackendCapabilityKey = (typeof BACKEND_CAPABILITY_KEYS)[number];

export interface CapabilityItemStatus {
  level: CapabilitySupportLevel;
  reason?: string;
}

export type BackendCapabilitiesMap = Record<BackendCapabilityKey, CapabilityItemStatus>;

export const CONNECTOR_HEALTH_STATUSES = ["online", "offline"] as const;
export type ConnectorHealthStatus = (typeof CONNECTOR_HEALTH_STATUSES)[number];

export interface ConnectorCapabilitySummary {
  connectorId: string;
  displayName: string;
  status: ConnectorHealthStatus;
  error?: string;
  continuityMode: BackendContinuityMode;
  protocolSummary: string;
  deleteSemantics: ThreadDeleteSemantics;
  verificationTier?: VerificationTier;
  capabilities: BackendCapabilitiesMap;
  extensions?: BackendCapabilityExtensions;
}

export interface BackendCapabilitiesSnapshot {
  schemaVersion: 1;
  backendId: string;
  displayName: string;
  continuityMode: BackendContinuityMode;
  protocolSummary: string;
  deleteSemantics: ThreadDeleteSemantics;
  verificationTier?: VerificationTier;
  capabilities: BackendCapabilitiesMap;
  extensions?: BackendCapabilityExtensions;
  // Populated in Single-Daemon Multi-Backend Aggregation mode (ADR 0008); omitted in single-backend mode.
  connectors?: ConnectorCapabilitySummary[];
}

export interface SessionConfigSnapshot {
  currentModelId?: string;
  currentModeId?: string;
  configOptions: ConfigOption[];
  availableCommands: SlashCommandInfo[];
  contextUsed?: number;
  contextSize?: number;
}

export type ThreadEventKind =
  | "segment_started"
  | "user_message"
  | "thought_chunk"
  | "message_chunk"
  | "tool_call"
  | "tool_call_update"
  | "permission_request"
  | "permission_resolved"
  | "usage_update"
  | "commands_update"
  | "config_update"
  | "session_info"
  | "turn_completed"
  | "server_queue_updated"
  | "async_question_updated"
  | "activity_card"
  | "error";

export interface EventRecord {
  seq: number;
  ts: number;
  threadId: string;
  segmentId: string;
  kind: ThreadEventKind;
  payload: Record<string, unknown>;
}

// ---------------------------------------------------------------------------
// Encrypted Application Messages (Client <-> Daemon)
// ---------------------------------------------------------------------------

export type ClientMessage =
  | { type: "ping"; reqId?: string; ts: number }
  | { type: "list_engines"; reqId: string }
  | { type: "probe_engine"; reqId: string; engineId?: string; force?: boolean }
  | { type: "list_threads"; reqId: string }
  | {
      type: "create_thread";
      reqId: string;
      cwd: string;
      engineId?: string;
      modelId?: string;
      title?: string;
      workspaceId?: string;
    }
  | { type: "list_workspaces"; reqId: string }
  | {
      type: "create_workspace";
      reqId: string;
      kind: WorkspaceKind;
      path?: string;
      projectId?: string;
      title?: string;
      mode?: "branch-off" | "checkout";
      branchName?: string;
      baseBranch?: string;
    }
  | { type: "rename_workspace"; reqId: string; workspaceId: string; title: string }
  | { type: "archive_workspace"; reqId: string; workspaceId: string }
  | { type: "rename_thread"; reqId: string; threadId: string; title: string }
  | { type: "delete_thread"; reqId: string; threadId: string }
  | {
      type: "switch_engine";
      reqId: string;
      threadId: string;
      engineId: string;
      modelId?: string;
      includeHandoffContext?: boolean;
      handoffNote?: string;
    }
  | { type: "subscribe_thread"; reqId: string; threadId: string; afterSeq: number; syncEpoch?: string }
  | {
      type: "get_thread_history";
      reqId: string;
      threadId: string;
      cursor: string;
      syncEpoch?: string;
    }
  | { type: "unsubscribe_thread"; reqId: string; threadId: string }
  | {
      type: "send_prompt";
      reqId: string;
      threadId: string;
      text: string;
      attachments?: PromptImageAttachment[];
      clientMessageId?: string;
      delivery?: SendPromptDelivery;
    }
  | {
      type: "queue_action";
      reqId: string;
      threadId: string;
      action: QueueActionType;
      messageId?: string;
      text?: string;
      beforeMessageId?: string | null;
      afterMessageId?: string;
    }
  | {
      type: "skip_async_question";
      reqId: string;
      threadId: string;
      itemId: string;
    }
  | { type: "cancel_turn"; reqId: string; threadId: string }
  | {
      type: "reply_permission";
      reqId: string;
      threadId: string;
      requestId: string;
      outcome: "selected" | "cancelled";
      optionId?: string;
      answers?: Record<string, string | string[]>;
      updatedInput?: Record<string, unknown>;
      message?: string;
    }
  | { type: "set_mode"; reqId: string; threadId: string; modeId: string }
  | { type: "set_config_option"; reqId: string; threadId: string; configId: string; value: string }
  | { type: "get_usage"; reqId: string; forceRefresh?: boolean }
  | { type: "get_capabilities"; reqId: string }
  | {
      type: "get_workspace_changes";
      reqId: string;
      workspaceId?: string;
      threadId?: string;
      includeBranchCompare?: boolean;
      baseRef?: string;
    }
  | {
      type: "get_workspace_file_diff";
      reqId: string;
      workspaceId?: string;
      threadId?: string;
      path: string;
      area?: WorkspaceChangeArea;
      staged?: boolean;
      oldPath?: string;
      baseRef?: string;
    }
  | {
      type: "list_work_items";
      reqId: string;
      workspaceId?: string;
      threadId?: string;
      ownerId?: string;
      needsAttentionOnly?: boolean;
      closedCursor?: string;
      closedOnly?: boolean;
    }
  | {
      type: "get_work_item";
      reqId: string;
      itemRef: string;
      workspaceId?: string;
      threadId?: string;
      ownerId?: string;
      beforeCursor?: string;
    }
  | {
      type: "reply_work_item";
      reqId: string;
      itemId: string;
      workspaceId?: string;
      threadId?: string;
      text: string;
      promptId?: string;
      skippedIndices?: number[];
      plainComment?: boolean;
      clientRequestId?: string;
    }
  | {
      type: "read_work_item_attachment";
      reqId: string;
      itemId: string;
      workspaceId?: string;
      threadId?: string;
      attachmentRef: string;
      kind: WorkItemAttachmentKind;
      offset?: number;
      length?: number;
    }
  | {
      type: "mark_work_items_opened";
      reqId: string;
      workspaceId?: string;
      ownerId?: string;
      seenEventId?: string;
    };

export interface ThreadHistoryPage {
  threadId: string;
  events: EventRecord[];
  hasOlder: boolean;
  nextCursor?: string;
  syncEpoch?: string;
}

export type DaemonMessage =
  | { type: "pong"; reqId?: string; ts: number; serverTs: number }
  | {
      type: "response";
      reqId: string;
      ok: boolean;
      result?: Record<string, unknown>;
      error?: { code: string; message: string };
    }
  | {
      type: "sync_batch";
      threadId: string;
      thread: ThreadSummary;
      segments: EngineSegment[];
      events: EventRecord[];
      latestSeq: number;
      pendingPermissions: PendingPermission[];
      config: SessionConfigSnapshot;
      syncEpoch?: string;
      fullReset?: boolean;
      hasOlder?: boolean;
      historyCursor?: string;
      serverQueue?: ServerQueueSnapshot;
      asyncQuestion?: AsyncQuestionNotice | null;
    }
  | { type: "event"; event: EventRecord }
  | { type: "thread_updated"; thread: ThreadSummary }
  | { type: "thread_deleted"; threadId: string }
  | { type: "engines_updated"; engines: EngineDescriptor[]; defaultEngineId: string }
  | { type: "workspaces_updated"; projects: ProjectDescriptor[]; workspaces: WorkspaceDescriptor[] }
  | {
      type: "work_items_updated";
      attention: WorkItemsAttentionSnapshot;
      changedWorkspaceIds?: string[];
      changedItemIds?: string[];
    };

// ---------------------------------------------------------------------------
// Pairing URI Payload
// ---------------------------------------------------------------------------

export interface PairingUriData {
  v: typeof PROTOCOL_VERSION;
  url: string;
  daemonIdentityPub: string; // base64url(32B Ed25519 pubkey)
  pairingToken: string; // base64url(32B token)
  daemonName?: string;
  relayUrl?: string; // optional wss:// or ws:// client relay endpoint (e.g. wss://<relay>/c/<channelId>)
}

// ---------------------------------------------------------------------------
// Zero-Knowledge Blind Relay Wire Frames (Daemon Uplink <-> Relay)
// ---------------------------------------------------------------------------
// Mobile/desktop clients connect to `/c/<channelId>` speaking standard
// `kiteon-e2ee-v1` frames with zero relay-specific framing. The daemon uplink
// connects to `/d/<channelId>`, authenticates via Ed25519 challenge-response,
// and multiplexes virtual client channels strictly carrying opaque payloads.

export interface RelayChallengeFrame {
  type: "relay_challenge";
  v: typeof PROTOCOL_VERSION;
  challenge: string; // canonical base64url(32B random challenge)
}

export interface RelayAuthFrame {
  type: "relay_auth";
  v: typeof PROTOCOL_VERSION;
  daemonIdentityPub: string; // canonical base64url(32B Ed25519 pubkey)
  sig: string; // canonical base64url(64B Ed25519 sig over "kiteon-relay-daemon-v1|" || channelId || challengeBytes)
  accessToken?: string; // optional owner-configured RELAY_ACCESS_TOKEN (never sent in URL)
}

export interface RelayReadyFrame {
  type: "relay_ready";
  v: typeof PROTOCOL_VERSION;
  channelId: string;
}

export interface RelayErrorFrame {
  type: "relay_error";
  v: typeof PROTOCOL_VERSION;
  code:
    | "INVALID_FRAME"
    | "UNSUPPORTED_VERSION"
    | "UNAUTHORIZED"
    | "INVALID_SIGNATURE"
    | "CHANNEL_MISMATCH"
    | "AUTH_TIMEOUT"
    | "LIMIT_EXCEEDED";
  message: string;
}

export interface RelayOpenFrame {
  type: "open";
  connId: string;
}

export interface RelayDataFrame {
  type: "data";
  connId: string;
  payload: string; // opaque E2EE wire frame forwarded blindly without parsing
}

export interface RelayCloseFrame {
  type: "close";
  connId: string;
  code?: number;
  reason?: string;
}

export interface RelayPingFrame {
  type: "ping";
  ts: number;
}

export interface RelayPongFrame {
  type: "pong";
  ts: number;
}

export type RelayServerToDaemonFrame =
  | RelayChallengeFrame
  | RelayReadyFrame
  | RelayErrorFrame
  | RelayOpenFrame
  | RelayDataFrame
  | RelayCloseFrame
  | RelayPingFrame
  | RelayPongFrame;

export type RelayDaemonToServerFrame =
  | RelayAuthFrame
  | RelayDataFrame
  | RelayCloseFrame
  | RelayPingFrame
  | RelayPongFrame;
