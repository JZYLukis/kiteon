import { createBridgeError } from "@kiteon/bridge-sdk";
import {
  compactDiffTexts,
  MAX_WORKSPACE_CHANGE_ENTRIES,
  MAX_WORKSPACE_DIFF_RAW_BYTES,
  MAX_WORKSPACE_DIFF_WIRE_BYTES,
  WorkspaceChangeArea,
  WorkspaceChangeEntry,
  WorkspaceChangesSnapshot,
  WorkspaceChangeStatus,
  WorkspaceFileDiffResult,
} from "@kiteon/protocol";
import { OrcaCatalogCache } from "./orca-catalog.js";
import { OrcaGitDiffResult, OrcaGitStatusEntry, OrcaGitStatusResult } from "./orca-types.js";

const COMPACT_SINGLE_SIDE_CHARS = 128 * 1024;
const COMPACT_COMBINED_CHARS = 256 * 1024;
const COMPACT_MIN_CHARS = 32 * 1024;

export interface OrcaWorkspaceDiffDeps {
  catalog: OrcaCatalogCache;
  callRpc: <T = unknown>(method: string, params: Record<string, unknown>, timeoutMs: number) => Promise<T>;
}

function normalizeWorktreeId(rawId: string): string {
  return rawId.startsWith("id:") ? rawId.slice(3) : rawId;
}

function resolveTargetWorktree(
  catalog: OrcaCatalogCache,
  workspaceId?: string,
  threadId?: string,
): { worktreeId?: string; unsupportedReason?: string } {
  let rawId = workspaceId;
  if (!rawId && threadId) {
    const ref = catalog.tabRefBySessionId.get(threadId);
    rawId = ref?.worktree;
  }
  if (!rawId) {
    return { unsupportedReason: "missing_workspace" };
  }
  const normId = normalizeWorktreeId(rawId);
  if (normId.startsWith("folder:")) {
    return { unsupportedReason: "folder_workspace" };
  }
  const wt = catalog.worktrees.get(normId);
  if (wt?.workspaceKind === "folder-workspace") {
    return { unsupportedReason: "folder_workspace" };
  }
  if (wt?.botHome === true) {
    return { unsupportedReason: "assistant_workspace" };
  }
  const directFolder = catalog.folders.get(normId);
  if (directFolder) {
    return {
      unsupportedReason: directFolder.botHome === true ? "assistant_workspace" : "folder_workspace",
    };
  }
  for (const f of catalog.folders.values()) {
    if (f.folderPath && f.folderPath === normId) {
      return {
        unsupportedReason: f.botHome === true ? "assistant_workspace" : "folder_workspace",
      };
    }
  }
  return { worktreeId: normId };
}

function mapChangeStatus(entry: OrcaGitStatusEntry): WorkspaceChangeStatus {
  if (entry.conflictStatus === "unresolved" || Boolean(entry.conflictKind)) {
    return "conflicted";
  }
  const raw = (entry.status ?? "").toLowerCase();
  if (
    raw === "modified" ||
    raw === "added" ||
    raw === "deleted" ||
    raw === "renamed" ||
    raw === "untracked" ||
    raw === "copied" ||
    raw === "conflicted"
  ) {
    return raw;
  }
  if (raw === "m") return "modified";
  if (raw === "a") return "added";
  if (raw === "d") return "deleted";
  if (raw === "r") return "renamed";
  if (raw === "c") return "copied";
  if (raw === "u" || raw === "aa" || raw === "uu" || raw === "dd") return "conflicted";
  if (raw === "??" || raw === "?") return "untracked";
  return "modified";
}

function mapChangeArea(entry: OrcaGitStatusEntry, status: WorkspaceChangeStatus): WorkspaceChangeArea {
  if (entry.area === "staged" || entry.area === "unstaged" || entry.area === "untracked") {
    return entry.area;
  }
  return status === "untracked" ? "untracked" : "unstaged";
}

function isTooLargeError(err: unknown): boolean {
  const code = (err as { code?: unknown } | null)?.code;
  if (typeof code === "string" && /too_large|frame_too_large|size_limit|payload/i.test(code)) {
    return true;
  }
  const msg = err instanceof Error ? err.message : String(err);
  return /too[_\s-]?large|oversized|max\s*payload|payload.*limit|\b1009\b|exceeds.*(?:limit|budget|size)/i.test(msg);
}

export async function fetchOrcaWorkspaceChanges(
  deps: OrcaWorkspaceDiffDeps,
  options: {
    workspaceId?: string;
    threadId?: string;
    includeBranchCompare?: boolean;
    baseRef?: string;
  },
): Promise<WorkspaceChangesSnapshot> {
  const target = resolveTargetWorktree(deps.catalog, options.workspaceId, options.threadId);
  if (!target.worktreeId) {
    return { supported: false, entries: [] };
  }
  const normId = target.worktreeId;
  const res = await deps.callRpc<OrcaGitStatusResult>(
    "git.status",
    { worktree: `id:${normId}`, includeLineStats: true, admissionTier: "status" },
    8_000,
  );
  const rawEntries = Array.isArray(res?.entries) ? res.entries : [];
  deps.catalog.dirtyCountByWorktreeId.set(normId, rawEntries.length);

  const truncated = rawEntries.length > MAX_WORKSPACE_CHANGE_ENTRIES;
  const slice = truncated ? rawEntries.slice(0, MAX_WORKSPACE_CHANGE_ENTRIES) : rawEntries;
  const entries: WorkspaceChangeEntry[] = [];
  for (const raw of slice) {
    if (!raw || typeof raw.path !== "string" || raw.path.length === 0) continue;
    const status = mapChangeStatus(raw);
    const area = mapChangeArea(raw, status);
    entries.push({
      path: raw.path,
      ...(typeof raw.oldPath === "string" && raw.oldPath.length > 0 ? { oldPath: raw.oldPath } : {}),
      status,
      area,
      ...(typeof raw.added === "number" && Number.isFinite(raw.added) ? { additions: raw.added } : {}),
      ...(typeof raw.removed === "number" && Number.isFinite(raw.removed) ? { deletions: raw.removed } : {}),
      ...(raw.binary === true ? { binary: true } : {}),
    });
  }

  return {
    supported: true,
    workspaceId: normId,
    ...(typeof res?.branch === "string" && res.branch ? { branch: res.branch } : {}),
    ...(typeof res?.head === "string" && res.head ? { headRef: res.head } : {}),
    ...(truncated ? { truncated: true, totalCount: rawEntries.length } : {}),
    ...(typeof res?.readError === "string" && res.readError ? { readError: res.readError } : {}),
    entries,
  };
}

export async function fetchOrcaWorkspaceFileDiff(
  deps: OrcaWorkspaceDiffDeps,
  options: {
    workspaceId?: string;
    threadId?: string;
    path: string;
    area?: WorkspaceChangeArea;
    staged?: boolean;
    oldPath?: string;
    baseRef?: string;
  },
): Promise<WorkspaceFileDiffResult> {
  const target = resolveTargetWorktree(deps.catalog, options.workspaceId, options.threadId);
  if (!target.worktreeId) {
    if (target.unsupportedReason === "missing_workspace") {
      throw createBridgeError("WORKSPACE_NOT_FOUND", "Could not resolve workspace for file diff");
    }
    throw createBridgeError(
      "UNSUPPORTED_IN_BRIDGE",
      "Workspace diff is not available for non-git or assistant workspaces",
    );
  }
  if (options.area === "branch" || Boolean(options.baseRef)) {
    throw createBridgeError(
      "UNSUPPORTED_IN_BRIDGE",
      "Branch compare file diff is not supported yet",
    );
  }
  const staged = options.area !== undefined ? options.area === "staged" : options.staged === true;
  let res: OrcaGitDiffResult;
  try {
    res = await deps.callRpc<OrcaGitDiffResult>(
      "git.diff",
      {
        worktree: `id:${target.worktreeId}`,
        filePath: options.path,
        staged,
        ...(options.oldPath ? { oldPath: options.oldPath } : {}),
      },
      12_000,
    );
  } catch (err) {
    if (isTooLargeError(err)) {
      return { kind: "too_large", path: options.path, maxBytes: MAX_WORKSPACE_DIFF_RAW_BYTES };
    }
    throw err;
  }

  if (!res || typeof res !== "object") {
    throw createBridgeError("BAD_GATEWAY", "Empty git.diff response from Orca host");
  }
  if (res.kind === "binary") {
    if (res.tooLarge === true) {
      return { kind: "too_large", path: options.path, maxBytes: MAX_WORKSPACE_DIFF_RAW_BYTES };
    }
    return {
      kind: "binary",
      path: options.path,
      ...(res.mimeType ? { mimeType: res.mimeType } : {}),
      ...(typeof res.isImage === "boolean" ? { isImage: res.isImage } : {}),
      ...(typeof res.modifiedDeleted === "boolean" ? { deleted: res.modifiedDeleted } : {}),
    };
  }
  if (res.kind !== "text") {
    throw createBridgeError("BAD_GATEWAY", "Unsupported git.diff response kind from Orca host");
  }
  if (res.originalIsBinary === true || res.modifiedIsBinary === true) {
    return { kind: "binary", path: options.path };
  }

  const originalContent = typeof res.originalContent === "string" ? res.originalContent : "";
  const modifiedContent = typeof res.modifiedContent === "string" ? res.modifiedContent : "";
  const origBytes = Buffer.byteLength(originalContent, "utf8");
  const modBytes = Buffer.byteLength(modifiedContent, "utf8");
  const rawBytes = origBytes + modBytes;
  if (
    origBytes > MAX_WORKSPACE_DIFF_RAW_BYTES ||
    modBytes > MAX_WORKSPACE_DIFF_RAW_BYTES ||
    rawBytes > MAX_WORKSPACE_DIFF_RAW_BYTES
  ) {
    return {
      kind: "too_large",
      path: options.path,
      byteLength: rawBytes,
      maxBytes: MAX_WORKSPACE_DIFF_RAW_BYTES,
    };
  }

  let oldText: string | undefined = originalContent;
  let newText = modifiedContent;
  let truncated = false;
  if (
    originalContent.length > COMPACT_SINGLE_SIDE_CHARS ||
    modifiedContent.length > COMPACT_SINGLE_SIDE_CHARS ||
    originalContent.length + modifiedContent.length > COMPACT_COMBINED_CHARS
  ) {
    const compacted = compactDiffTexts(originalContent, modifiedContent, {
      contextLines: 5,
      maxChars: COMPACT_SINGLE_SIDE_CHARS,
      minCompactChars: COMPACT_MIN_CHARS,
    });
    oldText = compacted.oldText;
    newText = compacted.newText;
    truncated = true;
  }

  const payload: WorkspaceFileDiffResult = {
    kind: "text",
    diff: {
      path: options.path,
      ...(oldText !== undefined ? { oldText } : {}),
      newText,
    },
    ...(truncated ? { truncated: true } : {}),
    byteLength: rawBytes,
  };
  const serializedBytes = Buffer.byteLength(JSON.stringify(payload), "utf8");
  if (serializedBytes > MAX_WORKSPACE_DIFF_WIRE_BYTES) {
    return {
      kind: "too_large",
      path: options.path,
      byteLength: rawBytes,
      maxBytes: MAX_WORKSPACE_DIFF_WIRE_BYTES,
    };
  }

  return payload;
}
