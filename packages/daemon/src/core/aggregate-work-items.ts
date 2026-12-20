import {
  WORK_ITEM_STATUSES,
  WorkItemAttachmentContent,
  WorkItemDetail,
  WorkItemLink,
  WorkItemReplyResult,
  WorkItemsAttentionSnapshot,
  WorkItemsListResult,
  WorkItemStatus,
  WorkItemSummary,
} from "@kiteon/protocol";
import {
  AggregateExtensionDeps,
  ExtensionRouteSlot,
  isSlotFatalError,
} from "./aggregate-extensions.js";
import {
  createDaemonError,
  GetWorkItemOptions,
  KiteonSessionBackend,
  ListWorkItemsOptions,
  MarkWorkItemsOpenedOptions,
  ReadWorkItemAttachmentOptions,
  ReplyWorkItemOptions,
} from "./backend.js";

export interface WorkItemAggregateSlot extends ExtensionRouteSlot {
  cachedWorkItemsAttention?: WorkItemsAttentionSnapshot | null;
}

interface ResolvedWorkItemTarget<TSlot extends ExtensionRouteSlot> {
  slot: TSlot;
  backend: KiteonSessionBackend;
  rawWorkspaceId?: string;
  rawThreadId?: string;
  rawOwnerId?: string;
  rawItemId?: string;
}

function resolveWorkItemRoute<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  options: {
    workspaceId?: string;
    threadId?: string;
    ownerId?: string;
    itemId?: string;
    /** Only decoded when already namespaced (bare numbers like "28" pass through). */
    itemRef?: string;
  },
): ResolvedWorkItemTarget<TSlot> {
  const wsParsed = options.workspaceId ? deps.decodeNamespacedId(options.workspaceId) : null;
  const threadParsed = options.threadId ? deps.decodeNamespacedId(options.threadId) : null;
  const ownerParsed = options.ownerId ? deps.decodeNamespacedId(options.ownerId) : null;
  const itemIdParsed = options.itemId ? deps.decodeNamespacedId(options.itemId) : null;
  const itemRefParsed = options.itemRef ? deps.decodeNamespacedId(options.itemRef) : null;

  if (options.workspaceId && !wsParsed) {
    throw createDaemonError("WORKSPACE_NOT_FOUND", `Unknown workspaceId: ${options.workspaceId}`);
  }
  if (options.threadId && !threadParsed) {
    throw createDaemonError("THREAD_NOT_FOUND", `Unknown threadId: ${options.threadId}`);
  }
  if (options.ownerId && !ownerParsed) {
    throw createDaemonError("INVALID_MESSAGE", `Unknown ownerId: ${options.ownerId}`);
  }
  if (options.itemId && !itemIdParsed) {
    throw createDaemonError("INVALID_MESSAGE", `Unknown itemId: ${options.itemId}`);
  }

  const connectorIds = new Set<string>();
  if (wsParsed) connectorIds.add(wsParsed.connectorId);
  if (threadParsed) connectorIds.add(threadParsed.connectorId);
  if (ownerParsed) connectorIds.add(ownerParsed.connectorId);
  if (itemIdParsed) connectorIds.add(itemIdParsed.connectorId);
  if (itemRefParsed) connectorIds.add(itemRefParsed.connectorId);

  if (connectorIds.size > 1) {
    throw createDaemonError(
      "INVALID_MESSAGE",
      "Work item identifiers must belong to the same connector",
    );
  }
  const connectorId = connectorIds.values().next().value;
  if (!connectorId) {
    throw createDaemonError(
      "INVALID_MESSAGE",
      "A namespaced workspaceId, threadId, ownerId, or itemId is required",
    );
  }
  const slot = deps.getSlot(connectorId);
  if (!slot) {
    throw createDaemonError("WORKSPACE_NOT_FOUND", `Unknown connector "${connectorId}"`);
  }
  if (slot.status !== "online" || !slot.backend) {
    throw createDaemonError(
      "CONNECTOR_OFFLINE",
      `Connector "${slot.displayName}" is currently offline${slot.lastError ? ` (${slot.lastError})` : ""}`,
    );
  }
  return {
    slot,
    backend: slot.backend,
    ...(wsParsed ? { rawWorkspaceId: wsParsed.rawId } : {}),
    ...(threadParsed ? { rawThreadId: threadParsed.rawId } : {}),
    ...(ownerParsed ? { rawOwnerId: ownerParsed.rawId } : {}),
    ...(itemIdParsed ? { rawItemId: itemIdParsed.rawId } : itemRefParsed ? { rawItemId: itemRefParsed.rawId } : {}),
  };
}

function rewriteWorkItemSummary(
  encode: (connectorId: string, rawId: string) => string,
  connectorId: string,
  summary: WorkItemSummary,
): WorkItemSummary {
  return {
    ...summary,
    itemId: encode(connectorId, summary.itemId),
    ownerId: encode(connectorId, summary.ownerId),
    ...(summary.workspaceId ? { workspaceId: encode(connectorId, summary.workspaceId) } : {}),
    ...(summary.originThreadId ? { originThreadId: encode(connectorId, summary.originThreadId) } : {}),
  };
}

function rewriteWorkItemLink(
  encode: (connectorId: string, rawId: string) => string,
  connectorId: string,
  link: WorkItemLink,
): WorkItemLink {
  return link.threadId
    ? { ...link, threadId: encode(connectorId, link.threadId) }
    : link;
}

function rewriteWorkItemDetail(
  encode: (connectorId: string, rawId: string) => string,
  connectorId: string,
  detail: WorkItemDetail,
): WorkItemDetail {
  return {
    ...detail,
    summary: rewriteWorkItemSummary(encode, connectorId, detail.summary),
    links: detail.links.map((link) => rewriteWorkItemLink(encode, connectorId, link)),
  };
}

export function rewriteWorkItemsAttention(
  encode: (connectorId: string, rawId: string) => string,
  connectorId: string,
  attention: WorkItemsAttentionSnapshot,
): WorkItemsAttentionSnapshot {
  const byWorkspace: Record<string, number> = {};
  for (const [k, v] of Object.entries(attention.byWorkspace)) {
    byWorkspace[encode(connectorId, k)] = v;
  }
  const byOwner: Record<string, number> = {};
  for (const [k, v] of Object.entries(attention.byOwner)) {
    byOwner[encode(connectorId, k)] = v;
  }
  return {
    byWorkspace,
    byOwner,
    totalNeedsAttention: attention.totalNeedsAttention,
    updatedAt: attention.updatedAt,
  };
}

export function mergeWorkItemsAttentionSnapshots(
  slots: readonly WorkItemAggregateSlot[],
): WorkItemsAttentionSnapshot | null {
  const byWorkspace: Record<string, number> = {};
  const byOwner: Record<string, number> = {};
  let totalNeedsAttention = 0;
  let updatedAt = 0;
  let hasAny = false;
  for (const slot of slots) {
    if (slot.status !== "online" || !slot.cachedWorkItemsAttention) continue;
    hasAny = true;
    const snap = slot.cachedWorkItemsAttention;
    for (const [k, v] of Object.entries(snap.byWorkspace)) {
      byWorkspace[k] = (byWorkspace[k] ?? 0) + v;
    }
    for (const [k, v] of Object.entries(snap.byOwner)) {
      byOwner[k] = (byOwner[k] ?? 0) + v;
    }
    totalNeedsAttention += snap.totalNeedsAttention;
    if (snap.updatedAt > updatedAt) updatedAt = snap.updatedAt;
  }
  return hasAny ? { byWorkspace, byOwner, totalNeedsAttention, updatedAt: updatedAt || Date.now() } : null;
}

export async function aggregateListWorkItems<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  allSlots: readonly TSlot[],
  options: ListWorkItemsOptions,
): Promise<WorkItemsListResult> {
  if (!options.workspaceId && !options.threadId && !options.ownerId) {
    const items: WorkItemSummary[] = [];
    const counts: Partial<Record<WorkItemStatus, number>> = {};
    let supported = false;
    await Promise.all(
      allSlots.map(async (slot) => {
        if (slot.status !== "online" || !slot.backend?.listWorkItems) return;
        try {
          const res = await deps.withTimeout(
            slot.backend.listWorkItems({
              ...(options.needsAttentionOnly !== undefined ? { needsAttentionOnly: options.needsAttentionOnly } : {}),
              ...(options.closedCursor !== undefined ? { closedCursor: options.closedCursor } : {}),
              ...(options.closedOnly !== undefined ? { closedOnly: options.closedOnly } : {}),
            }),
            Math.max(deps.fanoutRpcTimeoutMs, 10_000),
            `connector "${slot.connectorId}" listWorkItems()`,
          );
          if (!res.supported) return;
          supported = true;
          for (const item of res.items) {
            items.push(rewriteWorkItemSummary(deps.encodeNamespacedId, slot.connectorId, item));
          }
          for (const status of WORK_ITEM_STATUSES) {
            const c = res.counts[status];
            if (typeof c === "number" && c > 0) {
              counts[status] = (counts[status] ?? 0) + c;
            }
          }
        } catch {
          // Best-effort fan-out across online connectors
        }
      }),
    );
    items.sort((a, b) => b.lastActivityAt - a.lastActivityAt);
    return { supported, items, counts };
  }

  const { slot, backend, rawWorkspaceId, rawThreadId, rawOwnerId } = resolveWorkItemRoute(deps, options);
  if (!backend.listWorkItems) {
    return { supported: false, items: [], counts: {} };
  }
  try {
    const res = await deps.withTimeout(
      backend.listWorkItems({
        ...(rawWorkspaceId !== undefined ? { workspaceId: rawWorkspaceId } : {}),
        ...(rawThreadId !== undefined ? { threadId: rawThreadId } : {}),
        ...(rawOwnerId !== undefined ? { ownerId: rawOwnerId } : {}),
        ...(options.needsAttentionOnly !== undefined ? { needsAttentionOnly: options.needsAttentionOnly } : {}),
        ...(options.closedCursor !== undefined ? { closedCursor: options.closedCursor } : {}),
        ...(options.closedOnly !== undefined ? { closedOnly: options.closedOnly } : {}),
      }),
      Math.max(deps.fanoutRpcTimeoutMs, 10_000),
      `connector "${slot.connectorId}" listWorkItems()`,
    );
    slot.consecutiveFailures = 0;
    return {
      ...res,
      items: res.items.map((item) => rewriteWorkItemSummary(deps.encodeNamespacedId, slot.connectorId, item)),
    };
  } catch (err) {
    if (isSlotFatalError(deps, err)) deps.recordSlotFailure(slot, err);
    throw err;
  }
}

export async function aggregateGetWorkItem<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  options: GetWorkItemOptions,
): Promise<WorkItemDetail> {
  const { slot, backend, rawWorkspaceId, rawThreadId, rawOwnerId, rawItemId } = resolveWorkItemRoute(deps, options);
  if (!backend.getWorkItem) {
    throw createDaemonError("UNSUPPORTED_BY_BACKEND", `Work items are not supported by connector "${slot.displayName}"`);
  }
  try {
    const res = await deps.withTimeout(
      backend.getWorkItem({
        itemRef: rawItemId ?? options.itemRef,
        ...(rawWorkspaceId !== undefined ? { workspaceId: rawWorkspaceId } : {}),
        ...(rawThreadId !== undefined ? { threadId: rawThreadId } : {}),
        ...(rawOwnerId !== undefined ? { ownerId: rawOwnerId } : {}),
        ...(options.beforeCursor !== undefined ? { beforeCursor: options.beforeCursor } : {}),
      }),
      Math.max(deps.fanoutRpcTimeoutMs, 10_000),
      `connector "${slot.connectorId}" getWorkItem()`,
    );
    slot.consecutiveFailures = 0;
    return rewriteWorkItemDetail(deps.encodeNamespacedId, slot.connectorId, res);
  } catch (err) {
    if (isSlotFatalError(deps, err)) deps.recordSlotFailure(slot, err);
    throw err;
  }
}

export async function aggregateReplyWorkItem<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  options: ReplyWorkItemOptions,
): Promise<WorkItemReplyResult> {
  const { slot, backend, rawWorkspaceId, rawThreadId, rawItemId } = resolveWorkItemRoute(deps, options);
  if (!backend.replyWorkItem || !rawItemId) {
    throw createDaemonError("UNSUPPORTED_BY_BACKEND", `Work items are not supported by connector "${slot.displayName}"`);
  }
  try {
    const res = await deps.withTimeout(
      backend.replyWorkItem({
        itemId: rawItemId,
        ...(rawWorkspaceId !== undefined ? { workspaceId: rawWorkspaceId } : {}),
        ...(rawThreadId !== undefined ? { threadId: rawThreadId } : {}),
        text: options.text,
        ...(options.promptId !== undefined ? { promptId: options.promptId } : {}),
        ...(options.skippedIndices !== undefined ? { skippedIndices: options.skippedIndices } : {}),
        ...(options.plainComment !== undefined ? { plainComment: options.plainComment } : {}),
        ...(options.clientRequestId !== undefined ? { clientRequestId: options.clientRequestId } : {}),
      }),
      Math.max(deps.fanoutRpcTimeoutMs, 15_000),
      `connector "${slot.connectorId}" replyWorkItem()`,
    );
    slot.consecutiveFailures = 0;
    return {
      itemId: deps.encodeNamespacedId(slot.connectorId, res.itemId),
      ...(res.eventId !== undefined ? { eventId: res.eventId } : {}),
      ...(res.detail ? { detail: rewriteWorkItemDetail(deps.encodeNamespacedId, slot.connectorId, res.detail) } : {}),
    };
  } catch (err) {
    if (isSlotFatalError(deps, err)) deps.recordSlotFailure(slot, err);
    throw err;
  }
}

export async function aggregateReadWorkItemAttachment<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  options: ReadWorkItemAttachmentOptions,
): Promise<WorkItemAttachmentContent> {
  const { slot, backend, rawWorkspaceId, rawThreadId, rawItemId } = resolveWorkItemRoute(deps, options);
  if (!backend.readWorkItemAttachment || !rawItemId) {
    throw createDaemonError(
      "UNSUPPORTED_BY_BACKEND",
      `Work item attachments are not supported by connector "${slot.displayName}"`,
    );
  }
  try {
    const res = await deps.withTimeout(
      backend.readWorkItemAttachment({
        itemId: rawItemId,
        ...(rawWorkspaceId !== undefined ? { workspaceId: rawWorkspaceId } : {}),
        ...(rawThreadId !== undefined ? { threadId: rawThreadId } : {}),
        attachmentRef: options.attachmentRef,
        kind: options.kind,
        ...(options.offset !== undefined ? { offset: options.offset } : {}),
        ...(options.length !== undefined ? { length: options.length } : {}),
      }),
      Math.max(deps.fanoutRpcTimeoutMs, 15_000),
      `connector "${slot.connectorId}" readWorkItemAttachment()`,
    );
    slot.consecutiveFailures = 0;
    return res;
  } catch (err) {
    if (isSlotFatalError(deps, err)) deps.recordSlotFailure(slot, err);
    throw err;
  }
}

export async function aggregateMarkWorkItemsOpened<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  options: MarkWorkItemsOpenedOptions,
): Promise<{ seenEventId?: string }> {
  const { slot, backend, rawWorkspaceId, rawOwnerId } = resolveWorkItemRoute(deps, options);
  if (!backend.markWorkItemsOpened) {
    throw createDaemonError("UNSUPPORTED_BY_BACKEND", `Work items are not supported by connector "${slot.displayName}"`);
  }
  try {
    const res = await deps.withTimeout(
      backend.markWorkItemsOpened({
        ...(rawWorkspaceId !== undefined ? { workspaceId: rawWorkspaceId } : {}),
        ...(rawOwnerId !== undefined ? { ownerId: rawOwnerId } : {}),
        ...(options.seenEventId !== undefined ? { seenEventId: options.seenEventId } : {}),
      }),
      Math.max(deps.fanoutRpcTimeoutMs, 10_000),
      `connector "${slot.connectorId}" markWorkItemsOpened()`,
    );
    slot.consecutiveFailures = 0;
    return res;
  } catch (err) {
    if (isSlotFatalError(deps, err)) deps.recordSlotFailure(slot, err);
    throw err;
  }
}
