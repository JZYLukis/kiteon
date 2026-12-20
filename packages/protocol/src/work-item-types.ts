export const WORK_ITEM_STATUSES = [
  "needs_attention",
  "in_progress",
  "waiting",
  "planned",
  "done",
  "canceled",
] as const;

export type WorkItemStatus = (typeof WORK_ITEM_STATUSES)[number];

export const WORK_ITEM_EVENT_KINDS = [
  "created",
  "edited",
  "status_changed",
  "commented",
  "linked",
  "reassigned",
  "snoozed",
  "unsnoozed",
  "wait_ended",
] as const;

export type WorkItemEventKind = (typeof WORK_ITEM_EVENT_KINDS)[number];

export const WORK_ITEM_LINK_KINDS = ["worker", "pr", "url", "file", "automation"] as const;
export type WorkItemLinkKind = (typeof WORK_ITEM_LINK_KINDS)[number];

export const WORK_ITEM_ATTACHMENT_KINDS = ["text", "image"] as const;
export type WorkItemAttachmentKind = (typeof WORK_ITEM_ATTACHMENT_KINDS)[number];

export const WORK_ITEM_CHANGED_ERROR_CODE = "WORK_ITEM_CHANGED" as const;

export const MAX_WORK_ITEM_ID_CHARS = 256;
export const MAX_WORK_ITEM_TEXT_CHARS = 65536;
export const MAX_WORK_ITEM_PROMPT_ID_CHARS = 128;
export const MAX_WORK_ITEM_CLIENT_REQ_ID_CHARS = 128;
export const MAX_WORK_ITEM_SKIPPED_INDICES = 20;
export const MAX_WORK_ITEM_ATTACHMENT_REF_CHARS = 4096;
export const MAX_WORK_ITEM_ATTACHMENT_READ_BYTES = 262144;
export const MAX_WORK_ITEM_CURSOR_CHARS = 256;

export interface WorkItemCapabilities {
  canReplyToPrompt: boolean;
  supportsRequestId: boolean;
  supportsPlainComment: boolean;
  supportsSkippedQuestions: boolean;
  supportsWaitingStatus: boolean;
  supportsReadAttachments: boolean;
}

export interface WorkItemActor {
  kind: "agent" | "owner" | "system";
  id?: string;
  name?: string;
}

export interface WorkItemDecisionOption {
  label: string;
  detail?: string;
  recommended?: boolean;
}

export interface WorkItemDecisionQuestion {
  prompt: string;
  options: WorkItemDecisionOption[];
  multi?: boolean;
}

export interface WorkItemDecisionPrompt {
  /** Opaque prompt event token used for optimistic concurrency checks on reply. */
  promptId: string;
  context?: string;
  /** Structured sub-decisions (1..5); empty means free-text reply prompt. */
  questions: WorkItemDecisionQuestion[];
  fallbackText?: string;
  createdAt: number;
}

export interface WorkItemAttachmentRef {
  ref: string;
  name: string;
  kind: WorkItemAttachmentKind;
  mimeType?: string;
  bytes?: number;
}

export interface WorkItemLink {
  kind: WorkItemLinkKind;
  ref: string;
  title?: string;
  status?: string;
  subtitle?: string;
  url?: string;
  threadId?: string;
  filePath?: string;
}

export interface WorkItemSummary {
  itemId: string;
  number: number;
  ownerId: string;
  ownerName?: string;
  workspaceId?: string;
  originThreadId?: string;
  title: string;
  status: WorkItemStatus;
  waitReason?: string;
  needsAttention: boolean;
  attentionPreview?: string;
  /** Optional structured single/multi-choice prompt from list views (zero N+1 RPC). */
  quickPrompt?: WorkItemDecisionPrompt;
  snoozedUntil?: number;
  version: number;
  lastEventId?: string;
  lastActivityAt: number;
  createdAt: number;
  updatedAt: number;
  closedAt?: number;
}

export interface WorkItemEvent {
  eventId: string;
  kind: WorkItemEventKind;
  actor: WorkItemActor;
  at: number;
  text?: string;
  summary?: string;
  fromStatus?: WorkItemStatus;
  toStatus?: WorkItemStatus;
  ask?: WorkItemDecisionPrompt;
  answeredPromptId?: string;
  attachments?: WorkItemAttachmentRef[];
}

export interface WorkItemDetail {
  summary: WorkItemSummary;
  description?: string;
  doneMeans?: string;
  closeNote?: string;
  links: WorkItemLink[];
  activePrompt?: WorkItemDecisionPrompt;
  events: WorkItemEvent[];
  earlierCursor?: string;
  capabilities: WorkItemCapabilities;
}

export interface WorkItemsAttentionSnapshot {
  byWorkspace: Record<string, number>;
  byOwner: Record<string, number>;
  totalNeedsAttention: number;
  updatedAt: number;
}

export interface WorkItemsListResult {
  supported: boolean;
  items: WorkItemSummary[];
  counts: Partial<Record<WorkItemStatus, number>>;
  seenEventId?: string;
  nextClosedCursor?: string;
  capabilities?: WorkItemCapabilities;
}

export interface WorkItemReplyResult {
  itemId: string;
  eventId?: string;
  detail?: WorkItemDetail;
}

export interface WorkItemAttachmentContent {
  ref: string;
  kind: WorkItemAttachmentKind;
  mimeType: string;
  text?: string;
  base64?: string;
  offset?: number;
  nextOffset?: number;
  hasMore?: boolean;
  totalBytes?: number;
  truncated?: boolean;
}
