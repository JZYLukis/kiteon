import { asRecord, asString, createBridgeError } from "@kiteon/bridge-sdk";
import type { WorkItemAttachmentContent } from "@kiteon/protocol";
import type { ReadWorkItemAttachmentOptions } from "@kiteon/daemon";
import type { OrcaCatalogCache } from "./orca-catalog.js";
import { isChatAttachmentStorePath } from "./orca-work-item-mapper.js";

const DEFAULT_TEXT_CHUNK_BYTES = 64 * 1024;
const MAX_TEXT_CHUNK_BYTES = 256 * 1024;
const MAX_IMAGE_BASE64_CHARS = 4 * 1024 * 1024;

function guessMimeType(ref: string, kind: "text" | "image"): string {
  const lower = ref.toLowerCase();
  if (kind === "image") {
    if (lower.endsWith(".png")) return "image/png";
    if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
    if (lower.endsWith(".webp")) return "image/webp";
    if (lower.endsWith(".gif")) return "image/gif";
    if (lower.endsWith(".svg")) return "image/svg+xml";
    return "image/png";
  }
  if (lower.endsWith(".md") || lower.endsWith(".markdown")) return "text/markdown";
  if (lower.endsWith(".json")) return "application/json";
  return "text/plain";
}

function normalizeOrcaWorktreeSelector(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return trimmed;
  return trimmed.startsWith("id:") ? trimmed : `id:${trimmed}`;
}

function resolveWorktreeForFileRead(
  catalog: OrcaCatalogCache,
  options: ReadWorkItemAttachmentOptions,
  workspaceIdByOwner?: () => string | undefined,
): string | undefined {
  if (options.workspaceId) {
    return normalizeOrcaWorktreeSelector(options.workspaceId);
  }
  if (options.threadId) {
    const tabRef = catalog.tabRefBySessionId.get(options.threadId);
    if (tabRef?.worktree) return normalizeOrcaWorktreeSelector(tabRef.worktree);
  }
  const fallback = workspaceIdByOwner?.();
  return fallback ? normalizeOrcaWorktreeSelector(fallback) : undefined;
}

export async function readOrcaWorkItemAttachment(params: {
  catalog: OrcaCatalogCache;
  callRpc: <T = unknown>(method: string, rpcParams: Record<string, unknown>, timeoutMs: number) => Promise<T>;
  options: ReadWorkItemAttachmentOptions;
  fallbackWorkspaceId?: () => string | undefined;
}): Promise<WorkItemAttachmentContent> {
  const { catalog, callRpc, options, fallbackWorkspaceId } = params;
  const ref = options.attachmentRef;

  if (options.kind === "image") {
    let raw: unknown;
    if (isChatAttachmentStorePath(ref)) {
      raw = await callRpc<unknown>("agentSessionAttachment.read", { path: ref }, 15_000);
    } else {
      const worktree = resolveWorktreeForFileRead(catalog, options, fallbackWorkspaceId);
      if (!worktree) {
        throw createBridgeError(
          "INVALID_REQUEST",
          "A workspaceId or threadId is required to read a workspace image attachment",
        );
      }
      raw = await callRpc<unknown>("files.readPreview", { worktree, relativePath: ref }, 15_000);
    }
    const rec = asRecord(raw);
    const base64 = asString(rec?.content) ?? asString(rec?.base64) ?? "";
    const mimeType = asString(rec?.mimeType) ?? guessMimeType(ref, "image");
    if (base64.length > MAX_IMAGE_BASE64_CHARS) {
      return {
        ref,
        kind: "image",
        mimeType,
        truncated: true,
      };
    }
    return {
      ref,
      kind: "image",
      mimeType,
      base64,
    };
  }

  const offset = options.offset !== undefined && Number.isSafeInteger(options.offset) && options.offset >= 0
    ? options.offset
    : 0;
  const length = options.length !== undefined && Number.isInteger(options.length)
    ? Math.max(1, Math.min(options.length, MAX_TEXT_CHUNK_BYTES))
    : DEFAULT_TEXT_CHUNK_BYTES;

  if (isChatAttachmentStorePath(ref)) {
    const raw = await callRpc<unknown>(
      "agentSessionAttachment.readTextChunk",
      { path: ref, offset, length },
      15_000,
    );
    const rec = asRecord(raw);
    const contentBase64 = asString(rec?.contentBase64) ?? "";
    const buf = contentBase64 ? Buffer.from(contentBase64, "base64") : Buffer.alloc(0);
    const bytesRead = typeof rec?.bytesRead === "number" && Number.isFinite(rec.bytesRead)
      ? Math.trunc(rec.bytesRead)
      : buf.length;
    const size = typeof rec?.size === "number" && Number.isFinite(rec.size) ? Math.trunc(rec.size) : undefined;
    const eof = rec?.eof === true;
    return {
      ref,
      kind: "text",
      mimeType: guessMimeType(ref, "text"),
      text: buf.toString("utf8"),
      offset,
      nextOffset: offset + bytesRead,
      hasMore: !eof,
      ...(size !== undefined ? { totalBytes: size } : {}),
    };
  }

  const worktree = resolveWorktreeForFileRead(catalog, options, fallbackWorkspaceId);
  if (!worktree) {
    throw createBridgeError(
      "INVALID_REQUEST",
      "A workspaceId or threadId is required to read a workspace file attachment",
    );
  }
  const raw = await callRpc<unknown>(
    "files.readChunk",
    { worktree, relativePath: ref, offset, length },
    15_000,
  );
  const rec = asRecord(raw);
  const contentBase64 = asString(rec?.contentBase64) ?? "";
  const buf = contentBase64 ? Buffer.from(contentBase64, "base64") : Buffer.alloc(0);
  const bytesRead = typeof rec?.bytesRead === "number" && Number.isFinite(rec.bytesRead)
    ? Math.trunc(rec.bytesRead)
    : buf.length;
  const size = typeof rec?.size === "number" && Number.isFinite(rec.size) ? Math.trunc(rec.size) : undefined;
  const eof = rec?.eof === true;
  return {
    ref,
    kind: "text",
    mimeType: guessMimeType(ref, "text"),
    text: buf.toString("utf8"),
    offset,
    nextOffset: offset + bytesRead,
    hasMore: !eof,
    ...(size !== undefined ? { totalBytes: size } : {}),
  };
}
