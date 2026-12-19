import { asRecord, asString, BridgePermissionMediator, BridgeThreadTimeline } from "@kiteon/bridge-sdk";
import { ClientSubscriber, ThreadSyncBatchMessage } from "@kiteon/daemon";
import {
  EngineSegment,
  InteractionType,
  PendingPermission,
  PermissionResolvedDevice,
  SessionConfigSnapshot,
  ThreadSummary,
} from "@kiteon/protocol";
import { OrcaSubscriptionHandle } from "./orca-transport.js";
import { decodeCasRequestId, OrcaTextAppendReader, translateJournalItem } from "./orca-translator.js";
import { OrcaJournalRenderItem } from "./orca-types.js";

const MAX_RESOLVED_PERMISSION_ECHOES = 128;
const MAX_DESYNC_RESUBSCRIBE_ATTEMPTS = 2;

export interface OrcaCursor {
  epoch: string;
  sequence: number;
  sequenceIndex?: number;
  itemId?: string;
}

export interface BridgedOrcaThread {
  threadId: string;
  timeline: BridgeThreadTimeline;
  subscribers: Set<ClientSubscriber>;
  subHandle?: OrcaSubscriptionHandle;
  attachInFlight?: Promise<void>;
  attachGeneration: number;
  desyncResubscribeAttempts: number;
  textAppendReader: OrcaTextAppendReader;
  toolOutputAppendEnabled: boolean;
  previousTextByItemId: Map<string, string>;
  pendingPermissions: Map<string, PendingPermission>;
  activePermissionRequestIdByItemId: Map<string, string>;
  resolvedPermissionRequestIdByItemId: Map<string, string>;
  pendingDesyncReset: boolean;
  lastCursor?: OrcaCursor;
  config: SessionConfigSnapshot;
}

export interface OrcaStreamDeps {
  permissionMediator: BridgePermissionMediator;
  buildThreadSummary: (state: BridgedOrcaThread) => ThreadSummary;
  buildSegments: (state: BridgedOrcaThread) => EngineSegment[];
  requestResubscribe: (state: BridgedOrcaThread) => void;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}

function recordResolvedEcho(state: BridgedOrcaThread, itemId: string, requestId: string): void {
  state.resolvedPermissionRequestIdByItemId.delete(itemId);
  state.resolvedPermissionRequestIdByItemId.set(itemId, requestId);
  while (state.resolvedPermissionRequestIdByItemId.size > MAX_RESOLVED_PERMISSION_ECHOES) {
    const oldest = state.resolvedPermissionRequestIdByItemId.keys().next().value;
    if (oldest === undefined) break;
    state.resolvedPermissionRequestIdByItemId.delete(oldest);
  }
}

export function rememberLocallyResolvedPermission(
  state: BridgedOrcaThread,
  itemId: string,
  requestId: string,
): void {
  state.pendingPermissions.delete(requestId);
  state.activePermissionRequestIdByItemId.delete(itemId);
  recordResolvedEcho(state, itemId, requestId);
}

export interface PermissionResolvedMeta {
  resolutionState?: "resolved" | "cancelled";
  resolvedByDevice?: PermissionResolvedDevice;
  summaryLabel?: string;
  interactionType?: InteractionType;
}

export function emitPermissionResolved(
  state: BridgedOrcaThread,
  requestId: string,
  outcome: "selected" | "cancelled",
  optionId?: string,
  meta?: PermissionResolvedMeta,
): void {
  const record = state.timeline.append({
    threadId: state.threadId,
    segmentId: "seg_1",
    kind: "permission_resolved",
    payload: {
      requestId,
      outcome,
      ...(optionId ? { optionId } : {}),
      ...(meta?.resolutionState ? { resolutionState: meta.resolutionState } : {}),
      ...(meta?.resolvedByDevice ? { resolvedByDevice: meta.resolvedByDevice } : {}),
      ...(meta?.summaryLabel ? { summaryLabel: meta.summaryLabel } : {}),
      ...(meta?.interactionType ? { interactionType: meta.interactionType } : {}),
    },
  });
  for (const sub of state.subscribers) sub.send({ type: "event", event: record });
}

export function broadcastFullReset(state: BridgedOrcaThread, deps: OrcaStreamDeps): void {
  const batch = state.timeline.buildSyncBatch({
    thread: deps.buildThreadSummary(state),
    segments: deps.buildSegments(state),
    afterSeq: 0,
    pendingPermissions: Array.from(state.pendingPermissions.values()),
    config: state.config,
  });
  const resetMsg: ThreadSyncBatchMessage = { ...batch, fullReset: true };
  for (const sub of state.subscribers) sub.send(resetMsg);
}

function extractCursor(rawCursor: Record<string, unknown> | null | undefined): OrcaCursor | undefined {
  if (!rawCursor) return undefined;
  const epoch = asString(rawCursor.epoch);
  if (!epoch) return undefined;
  const sequence = typeof rawCursor.sequence === "number" ? rawCursor.sequence : 0;
  const sequenceIndex = typeof rawCursor.sequenceIndex === "number" ? rawCursor.sequenceIndex : undefined;
  const itemId = asString(rawCursor.itemId);
  return {
    epoch,
    sequence,
    ...(sequenceIndex !== undefined ? { sequenceIndex } : {}),
    ...(itemId ? { itemId } : {}),
  };
}

function handleRemovedItemIds(
  state: BridgedOrcaThread,
  removedIds: readonly string[],
  quiet: boolean,
  deps: OrcaStreamDeps,
): void {
  if (removedIds.length === 0) return;
  state.textAppendReader.removeItems(removedIds);
  for (const id of removedIds) {
    state.previousTextByItemId.delete(id);
    state.previousTextByItemId.delete(`tool:${id}`);
    state.resolvedPermissionRequestIdByItemId.delete(id);
    const activeReq = state.activePermissionRequestIdByItemId.get(id);
    if (activeReq) {
      state.activePermissionRequestIdByItemId.delete(id);
      state.pendingPermissions.delete(activeReq);
      deps.permissionMediator.remove(state.threadId, activeReq);
      if (!quiet) {
        emitPermissionResolved(state, activeReq, "cancelled");
      }
    }
  }
}

function resetAndReconcileThread(
  state: BridgedOrcaThread,
  epoch: string | undefined,
  items: readonly OrcaJournalRenderItem[] | undefined,
  removedIds: readonly string[],
  cursor: OrcaCursor | undefined,
  deps: OrcaStreamDeps,
): boolean {
  state.timeline.reset();
  state.previousTextByItemId.clear();
  state.activePermissionRequestIdByItemId.clear();
  state.resolvedPermissionRequestIdByItemId.clear();
  state.pendingPermissions.clear();
  state.textAppendReader.reset(epoch);
  if (removedIds.length > 0) {
    state.textAppendReader.removeItems(removedIds);
  }
  if (cursor) {
    state.lastCursor = cursor;
  }

  const freshIds = new Set<string>();
  let ok = true;
  if (items) {
    ok = ingestJournalItems(state, items, true, deps, freshIds, true);
  }
  if (!ok) {
    return false;
  }

  // Reconcile without emitting old-epoch cancellations into the freshly reset timeline;
  // re-hydrate any still-in-flight claimed permissions so fullReset never drops them.
  deps.permissionMediator.reconcile(state.threadId, freshIds, () => undefined);
  for (const perm of deps.permissionMediator.list(state.threadId)) {
    if (!freshIds.has(perm.requestId)) {
      state.pendingPermissions.set(perm.requestId, perm);
      const cas = decodeCasRequestId(perm.requestId);
      if (cas) {
        state.activePermissionRequestIdByItemId.set(cas.itemId, perm.requestId);
      }
    }
  }

  broadcastFullReset(state, deps);
  return true;
}

export function ingestJournalItems(
  state: BridgedOrcaThread,
  items: readonly OrcaJournalRenderItem[],
  quiet: boolean,
  deps: OrcaStreamDeps,
  freshPendingIds?: Set<string>,
  fromSnapshotOrReset = false,
): boolean {
  const sorted = [...items].sort((a, b) =>
    a.sequence !== b.sequence ? a.sequence - b.sequence : (a.sequenceIndex ?? 0) - (b.sequenceIndex ?? 0),
  );
  for (const rawItem of sorted) {
    const applied = state.textAppendReader.apply(rawItem);
    if (!applied.ok) {
      if (fromSnapshotOrReset && state.desyncResubscribeAttempts >= MAX_DESYNC_RESUBSCRIBE_ATTEMPTS) {
        deps.onLog?.("error", `Orca textAppend desync persisted on ${state.threadId}; stopping auto-resubscribe`);
        return false;
      }
      state.desyncResubscribeAttempts += 1;
      deps.onLog?.("warn", `Orca textAppend desync on ${state.threadId}; re-subscribing`);
      state.pendingDesyncReset = true;
      deps.requestResubscribe(state);
      return false;
    }
    const translated = translateJournalItem(applied.item, state.threadId, "seg_1", state.previousTextByItemId);
    if (translated.pendingPermission) {
      const perm = translated.pendingPermission;
      state.resolvedPermissionRequestIdByItemId.delete(rawItem.itemId);
      const prevActive = state.activePermissionRequestIdByItemId.get(rawItem.itemId);
      if (prevActive && prevActive !== perm.requestId) {
        state.pendingPermissions.delete(prevActive);
        deps.permissionMediator.remove(state.threadId, prevActive);
        if (!quiet) emitPermissionResolved(state, prevActive, "cancelled");
      }
      state.activePermissionRequestIdByItemId.set(rawItem.itemId, perm.requestId);
      state.pendingPermissions.set(perm.requestId, perm);
      deps.permissionMediator.add(state.threadId, perm);
      freshPendingIds?.add(perm.requestId);
    }
    if (translated.resolvedRequestId) {
      const localResolvedId = state.resolvedPermissionRequestIdByItemId.get(rawItem.itemId);
      if (localResolvedId) {
        // Already resolved (locally or remotely); keep LRU echo entry to suppress duplicate resolved revisions.
        recordResolvedEcho(state, rawItem.itemId, localResolvedId);
        for (const ev of translated.events) {
          if (ev.kind === "permission_resolved") continue;
          const record = state.timeline.append({ threadId: state.threadId, segmentId: ev.segmentId, kind: ev.kind, payload: ev.payload, ts: ev.ts });
          if (!quiet) for (const sub of state.subscribers) sub.send({ type: "event", event: record });
        }
        continue;
      }
      const activeId = state.activePermissionRequestIdByItemId.get(rawItem.itemId) ?? translated.resolvedRequestId;
      state.activePermissionRequestIdByItemId.delete(rawItem.itemId);
      state.pendingPermissions.delete(activeId);
      deps.permissionMediator.remove(state.threadId, activeId);
      recordResolvedEcho(state, rawItem.itemId, activeId);
      for (const ev of translated.events) {
        const payload = ev.kind === "permission_resolved" ? { ...ev.payload, requestId: activeId } : ev.payload;
        const record = state.timeline.append({ threadId: state.threadId, segmentId: ev.segmentId, kind: ev.kind, payload, ts: ev.ts });
        if (!quiet) for (const sub of state.subscribers) sub.send({ type: "event", event: record });
      }
      continue;
    }
    for (const ev of translated.events) {
      const record = state.timeline.append({ threadId: state.threadId, segmentId: ev.segmentId, kind: ev.kind, payload: ev.payload, ts: ev.ts });
      if (!quiet) for (const sub of state.subscribers) sub.send({ type: "event", event: record });
    }
  }
  return true;
}

export function handleJournalStreamEvent(
  state: BridgedOrcaThread,
  rawEvent: unknown,
  deps: OrcaStreamDeps,
): void {
  const ev = asRecord(rawEvent);
  if (!ev) return;
  const type = asString(ev.type);
  const page = asRecord(ev.page);
  const batch = asRecord(ev.batch);

  if (type === "snapshot" || type === "reset") {
    const epoch = asString(page?.epoch);
    const cursor = extractCursor(asRecord(page?.cursor));
    const items = Array.isArray(page?.items) ? (page.items as OrcaJournalRenderItem[]) : undefined;
    const shouldFullReset =
      type === "reset" ||
      state.pendingDesyncReset ||
      (Boolean(epoch) && state.textAppendReader.currentEpoch !== null && epoch !== state.textAppendReader.currentEpoch);
    state.pendingDesyncReset = false;
    if (shouldFullReset) {
      const ok = resetAndReconcileThread(state, epoch, items, [], cursor, deps);
      if (ok) state.desyncResubscribeAttempts = 0;
      return;
    }
    state.textAppendReader.reset(epoch);
    if (cursor) state.lastCursor = cursor;
    const ok = items ? ingestJournalItems(state, items, false, deps, undefined, true) : true;
    if (ok) state.desyncResubscribeAttempts = 0;
    return;
  }

  if (batch) {
    const cursorRec = asRecord(batch.cursor);
    const cursor = extractCursor(cursorRec);
    const epoch = cursor?.epoch ?? asString(cursorRec?.epoch);
    const removedIds = Array.isArray(batch.removedItemIds)
      ? batch.removedItemIds.filter((id): id is string => typeof id === "string")
      : [];
    const items = Array.isArray(batch.items) ? (batch.items as OrcaJournalRenderItem[]) : undefined;
    if (epoch && state.textAppendReader.handleEpoch(epoch)) {
      state.pendingDesyncReset = false;
      const ok = resetAndReconcileThread(state, epoch, items, removedIds, cursor, deps);
      if (ok) state.desyncResubscribeAttempts = 0;
      return;
    }
    handleRemovedItemIds(state, removedIds, false, deps);
    if (cursor) state.lastCursor = cursor;
    if (items) ingestJournalItems(state, items, false, deps);
  }
}
