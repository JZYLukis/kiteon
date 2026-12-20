import type { DiffContent } from "./types.js";

export const BACKEND_EXTENSION_KEYS = [
  "workspaceDiff",
  "resolvedByDevice",
  "serverQueue",
  "turnSteering",
  "asyncQuestions",
  "workItems",
  "workItemAttachments",
  "activityCards",
] as const;

export type BackendExtensionKey = (typeof BACKEND_EXTENSION_KEYS)[number];
export type BackendCapabilityExtensions = Partial<Record<BackendExtensionKey, boolean>>;

export const MAX_CAPABILITY_EXTENSION_KEYS = 32;

export const WORKSPACE_CATEGORIES = ["project", "assistant"] as const;
export type WorkspaceCategory = (typeof WORKSPACE_CATEGORIES)[number];

export const WORKSPACE_REVIEW_KINDS = ["pr", "mr"] as const;
export type WorkspaceReviewKind = (typeof WORKSPACE_REVIEW_KINDS)[number];

export const WORKSPACE_REVIEW_STATES = ["open", "draft", "merged", "closed", "unknown"] as const;
export type WorkspaceReviewState = (typeof WORKSPACE_REVIEW_STATES)[number];

export const WORKSPACE_REVIEW_CHECKS = ["passing", "failing", "pending"] as const;
export type WorkspaceReviewChecks = (typeof WORKSPACE_REVIEW_CHECKS)[number];

export const MAX_WORKSPACE_REVIEW_URL_CHARS = 2048;

export interface WorkspaceReviewBadge {
  kind: WorkspaceReviewKind;
  number?: number;
  state: WorkspaceReviewState;
  checks?: WorkspaceReviewChecks;
  /** Strictly http:// or https:// URL when present. */
  url?: string;
}

export const RESOLVED_BY_DEVICE_KINDS = ["desktop", "mobile", "other"] as const;
export type ResolvedByDeviceKind = (typeof RESOLVED_BY_DEVICE_KINDS)[number];

export interface PermissionResolvedDevice {
  kind: ResolvedByDeviceKind;
  name?: string;
}

export const WORKSPACE_CHANGE_AREAS = ["staged", "unstaged", "untracked", "branch"] as const;
export type WorkspaceChangeArea = (typeof WORKSPACE_CHANGE_AREAS)[number];

export const WORKSPACE_CHANGE_STATUSES = [
  "modified",
  "added",
  "deleted",
  "renamed",
  "untracked",
  "copied",
  "conflicted",
] as const;
export type WorkspaceChangeStatus = (typeof WORKSPACE_CHANGE_STATUSES)[number];

export const MAX_WORKSPACE_CHANGE_ENTRIES = 500;
export const MAX_WORKSPACE_DIFF_PATH_CHARS = 1024;
export const MAX_WORKSPACE_DIFF_RAW_BYTES = 10 * 1024 * 1024;
export const MAX_WORKSPACE_DIFF_WIRE_BYTES = 2 * 1024 * 1024;

export interface WorkspaceChangeEntry {
  path: string;
  oldPath?: string;
  status: WorkspaceChangeStatus;
  area: WorkspaceChangeArea;
  additions?: number;
  deletions?: number;
  binary?: boolean;
}

export interface WorkspaceChangesSnapshot {
  supported: boolean;
  workspaceId?: string;
  branch?: string;
  baseRef?: string;
  headRef?: string;
  truncated?: boolean;
  totalCount?: number;
  readError?: string;
  entries: WorkspaceChangeEntry[];
}

export type WorkspaceFileDiffResult =
  | {
      kind: "text";
      diff: DiffContent;
      truncated?: boolean;
      byteLength?: number;
    }
  | {
      kind: "binary";
      path: string;
      mimeType?: string;
      isImage?: boolean;
      deleted?: boolean;
    }
  | {
      kind: "too_large";
      path: string;
      byteLength?: number;
      maxBytes?: number;
    };
