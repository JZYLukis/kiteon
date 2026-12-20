import { asRecord, asString, BridgePermissionMediator, BridgeThreadTimeline } from "@kiteon/bridge-sdk";
import { ClientSubscriber, ThreadSyncBatchMessage } from "@kiteon/daemon";
import {
  AsyncQuestionNotice,
  EngineSegment,
  InteractionType,
  PendingPermission,
  PermissionResolvedDevice,
  ServerQueueSnapshot,
  SessionConfigSnapshot,
  ThreadSummary,
} from "@kiteon/protocol";
import {
  buildRespondToApprovalEnvelope,
  buildRespondToQuestionEnvelope,
} from "./orca-mutation.js";
import {
  applyQueueContainerUpdate,
  buildServerQueueSnapshot,
  mergeQueueFieldsFromSources,
  OrcaThreadQueueState,
  projectAsyncQuestionFromStatus,
  resetOrcaThreadQueueState,
} from "./orca-queue.js";
import { assertOrcaMutationAccepted } from "./orca-rpc-helpers.js";
import { filterQuietOrcaJournalItems, OrcaQuietStreamBuffer } from "./orca-quiet-turns.js";
import { OrcaSubscriptionHandle, OrcaTransport } from "./orca-transport.js";
import {
  buildLocalReceiptMeta,
  decodeCasRequestId,
  normalizeQuestionAnswerValues,
  OrcaTextAppendReader,
  translateJournalItem,
} from "./orca-translator.js";
import { OrcaJournalRenderItem, OrcaSessionStatusSummary } from "./orca-types.js";

const MAX_RESOLVED_PERMISSION_ECHOES = 128;
const MAX_DESYNC_RESUBSCRIBE_ATTEMPTS = 2;
export const ORCA_HISTORY_SEQ_HEADROOM = 1_000_000;

export interface OrcaCursor {
  epoch: string;
  sequence: number;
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
  oldestCursor?: OrcaCursor;
  hasOlder?: boolean;
  config: SessionConfigSnapshot;
  queueState: OrcaThreadQueueState;
  steeringMode?: "inject" | "queue";
  asyncQuestion: AsyncQuestionNotice | null;
  quietStreamBuffer?: OrcaQuietStreamBuffer;
}

export interface OrcaStreamDeps {
  permissionMediator: BridgePermissionMediator;
  buildThreadSummary: (state: BridgedOrcaThread) => ThreadSummary;
  buildSegments: (state: BridgedOrcaThread) => EngineSegment[];
  isThreadRunning?: (threadId: string) => boolean;
  isBotThread?: (threadId: string) => boolean;
  getSteeringMode?: (threadId: string, stateSteeringMode?: "inject" | "queue") => "inject" | "queue" | undefined;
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

export function emitServerQueueUpdated(
  state: BridgedOrcaThread,
  snapshot: ServerQueueSnapshot,
): void {
  const record = state.timeline.append({
    threadId: state.threadId,
    segmentId: "seg_1",
    kind: "server_queue_updated",
    payload: { ...snapshot },
  });
  for (const sub of state.subscribers) sub.send({ type: "event", event: record });
}

export function emitAsyncQuestionUpdated(
  state: BridgedOrcaThread,
  question: AsyncQuestionNotice | null,
): void {
  const record = state.timeline.append({
    threadId: state.threadId,
    segmentId: "seg_1",
    kind: "async_question_updated",
    payload: { question },
  });
  for (const sub of state.subscribers) sub.send({ type: "event", event: record });
}

export function applyExternalOlderHint(
  state: BridgedOrcaThread,
  batch: ThreadSyncBatchMessage,
  afterSeq = 0,
): ThreadSyncBatchMessage {
  // Never advertise external older history on non-reset incremental (afterSeq > 0) batches:
  // Flutter treats `hasSyncedState && batch.hasOlder` as a full reset and clears the screen.
  const isFullWindow = afterSeq <= 0 || batch.fullReset === true;
  const startsAtEarliest =
    batch.events.length > 0 && batch.events[0]!.seq === state.timeline.events[0]?.seq;
  if (
    isFullWindow &&
    !batch.hasOlder &&
    state.hasOlder &&
    state.oldestCursor &&
    startsAtEarliest &&
    batch.events[0]!.seq > 1
  ) {
    return {
      ...batch,
      hasOlder: true,
      historyCursor: String(batch.events[0]!.seq),
    };
  }
  return batch;
}

export function broadcastFullReset(state: BridgedOrcaThread, deps: OrcaStreamDeps): void {
  const batch = applyExternalOlderHint(
    state,
    state.timeline.buildSyncBatch({
      thread: deps.buildThreadSummary(state),
      segments: deps.buildSegments(state),
      afterSeq: 0,
      pendingPermissions: Array.from(state.pendingPermissions.values()),
      config: state.config,
    }),
  );
  const resetMsg: ThreadSyncBatchMessage = {
    ...batch,
    fullReset: true,
    ...(state.queueState.lastSnapshot ? { serverQueue: state.queueState.lastSnapshot } : {}),
    asyncQuestion: state.asyncQuestion,
  };
  for (const sub of state.subscribers) sub.send(resetMsg);
}

/**
 * Extracts a strict `{ epoch, sequence }` cursor compatible with Orca's Zod `.strict()` schema.
 */
export function extractCursor(rawCursor: Record<string, unknown> | null | undefined): OrcaCursor | undefined {
  if (!rawCursor) return undefined;
  const epoch = asString(rawCursor.epoch);
  if (!epoch) return undefined;
  const sequence =
    typeof rawCursor.sequence === "number" && Number.isFinite(rawCursor.sequence)
      ? rawCursor.sequence
      : 0;
  return { epoch, sequence };
}

export function orcaCursorsEqual(a: OrcaCursor | undefined, b: OrcaCursor | undefined): boolean {
  if (!a || !b) return false;
  return a.epoch === b.epoch && a.sequence === b.sequence;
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
    state.previousTextByItemId.delete(`display:${id}`);
    state.previousTextByItemId.delete(`tool:${id}`);
    state.quietStreamBuffer?.discard(id);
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
  initialSeq = 0,
): boolean {
  state.timeline.reset(undefined, initialSeq);
  state.previousTextByItemId.clear();
  state.activePermissionRequestIdByItemId.clear();
  state.resolvedPermissionRequestIdByItemId.clear();
  state.pendingPermissions.clear();
  state.quietStreamBuffer?.clear();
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
  const isBotThread = deps.isBotThread?.(state.threadId) ?? false;
  const sorted = fromSnapshotOrReset
    ? [...items].sort((a, b) =>
        a.sequence !== b.sequence ? a.sequence - b.sequence : (a.sequenceIndex ?? 0) - (b.sequenceIndex ?? 0),
      )
    : items;
  const ordered = fromSnapshotOrReset ? filterQuietOrcaJournalItems(sorted, { isBotThread }) : sorted;
  if (fromSnapshotOrReset) {
    state.quietStreamBuffer?.syncTurnFromSnapshot(ordered);
  }
  for (const rawItem of ordered) {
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
    if (!fromSnapshotOrReset && state.quietStreamBuffer) {
      for (const flushed of state.quietStreamBuffer.noteItem(applied.item)) {
        const flushedRec = state.timeline.append({
          threadId: state.threadId, segmentId: "seg_1", kind: "message_chunk",
          payload: { text: flushed.text, itemId: flushed.itemId }, ts: Math.trunc(applied.item.observedAt ?? Date.now()),
        });
        if (!quiet) for (const sub of state.subscribers) sub.send({ type: "event", event: flushedRec });
      }
    }
    const translated = translateJournalItem(applied.item, state.threadId, "seg_1", state.previousTextByItemId, { isBotThread });
    if (translated.dropped) {
      state.quietStreamBuffer?.discard(rawItem.itemId);
      continue;
    }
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
      let emitPayload = ev.payload;
      if (!fromSnapshotOrReset && state.quietStreamBuffer) {
        if (ev.kind === "message_chunk" && typeof ev.payload.text === "string") {
          const completed = applied.item.body.completedAt !== undefined;
          const filteredText = state.quietStreamBuffer.filterDelta(rawItem.itemId, ev.payload.text, completed);
          if (!filteredText) continue;
          emitPayload = { ...ev.payload, text: filteredText };
        } else if (ev.kind === "turn_completed") {
          for (const flushed of state.quietStreamBuffer.flushAll()) {
            const flushedRec = state.timeline.append({
              threadId: state.threadId, segmentId: ev.segmentId, kind: "message_chunk",
              payload: { text: flushed.text, itemId: flushed.itemId }, ts: ev.ts,
            });
            if (!quiet) for (const sub of state.subscribers) sub.send({ type: "event", event: flushedRec });
          }
        }
      }
      const record = state.timeline.append({ threadId: state.threadId, segmentId: ev.segmentId, kind: ev.kind, payload: emitPayload, ts: ev.ts });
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
  // Real Orca emits queue fields at top-level `ev` (boundedFrames side-frame & subscriber frames).
  const queueContainer = mergeQueueFieldsFromSources(ev, page ?? undefined, batch ?? undefined);
  const resolveQueueOpts = () => ({
    isRunning: deps.isThreadRunning?.(state.threadId) ?? false,
    // Priority: live status.steering -> state.steeringMode -> agent.capabilities.steering.
    steeringMode: deps.getSteeringMode?.(state.threadId, state.steeringMode) ?? state.steeringMode,
  });

  if (type === "snapshot" || type === "reset") {
    const epoch = asString(page?.epoch);
    const windowRec = asRecord(page?.window);
    const cursor = extractCursor(
      asRecord(page?.liveCursor) ?? asRecord(windowRec?.nextCursor) ?? asRecord(page?.cursor),
    );
    const oldestCursor = extractCursor(asRecord(windowRec?.oldest));
    const hasOlder = page?.hasOlder === true && Boolean(oldestCursor);
    const items = Array.isArray(page?.items) ? (page.items as OrcaJournalRenderItem[]) : undefined;
    const shouldFullReset =
      type === "reset" ||
      state.pendingDesyncReset ||
      (Boolean(epoch) && state.textAppendReader.currentEpoch !== null && epoch !== state.textAppendReader.currentEpoch);
    state.pendingDesyncReset = false;
    state.oldestCursor = oldestCursor;
    state.hasOlder = hasOlder;
    const initialSeq = hasOlder ? ORCA_HISTORY_SEQ_HEADROOM : 0;
    if (shouldFullReset) {
      resetOrcaThreadQueueState(state.queueState);
      applyQueueContainerUpdate(state.queueState, queueContainer, resolveQueueOpts());
      const ok = resetAndReconcileThread(state, epoch, items, [], cursor, deps, initialSeq);
      if (ok) state.desyncResubscribeAttempts = 0;
      return;
    }
    if (hasOlder && state.timeline.events.length === 0 && state.timeline.latestSeq === 0) {
      state.timeline.reset(undefined, ORCA_HISTORY_SEQ_HEADROOM);
    }
    state.textAppendReader.reset(epoch);
    if (cursor) state.lastCursor = cursor;
    const ok = items ? ingestJournalItems(state, items, false, deps, undefined, true) : true;
    const qRes = applyQueueContainerUpdate(state.queueState, queueContainer, resolveQueueOpts());
    if (qRes.changed && qRes.snapshot) emitServerQueueUpdated(state, qRes.snapshot);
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
      resetOrcaThreadQueueState(state.queueState);
      applyQueueContainerUpdate(state.queueState, queueContainer, resolveQueueOpts());
      const ok = resetAndReconcileThread(state, epoch, items, removedIds, cursor, deps);
      if (ok) state.desyncResubscribeAttempts = 0;
      return;
    }
    handleRemovedItemIds(state, removedIds, false, deps);
    if (cursor) state.lastCursor = cursor;
    if (items) ingestJournalItems(state, items, false, deps);
    const qRes = applyQueueContainerUpdate(state.queueState, queueContainer, resolveQueueOpts());
    if (qRes.changed && qRes.snapshot) emitServerQueueUpdated(state, qRes.snapshot);
  }
}

export function syncThreadStatusDerivedState(
  state: BridgedOrcaThread,
  status: OrcaSessionStatusSummary | undefined,
  opts: { isRunning: boolean; steeringMode?: "inject" | "queue" },
): void {
  const nextQ = projectAsyncQuestionFromStatus(status);
  if (JSON.stringify(nextQ) !== JSON.stringify(state.asyncQuestion)) {
    state.asyncQuestion = nextQ;
    emitAsyncQuestionUpdated(state, nextQ);
  }
  if (state.queueState.hasReceivedQueue) {
    const snap = buildServerQueueSnapshot(state.queueState, {
      isRunning: opts.isRunning,
      steeringMode: opts.steeringMode ?? state.steeringMode,
    });
    const json = JSON.stringify(snap);
    if (json !== state.queueState.lastEmittedSnapshotJson) {
      state.queueState.lastEmittedSnapshotJson = json;
      state.queueState.lastSnapshot = snap;
      emitServerQueueUpdated(state, snap);
    }
  }
}

export async function executeOrcaReplyPermission(params: {
  transport: OrcaTransport;
  permissionMediator: BridgePermissionMediator;
  state: BridgedOrcaThread | undefined;
  threadId: string;
  requestId: string;
  outcome: "selected" | "cancelled";
  optionId: string | undefined;
  extra?: { answers?: Record<string, string | string[]>; message?: string };
  mapError: (err: unknown) => Error;
}): Promise<{ resolved: true }> {
  const { transport, permissionMediator, state, threadId, requestId, outcome, optionId, extra, mapError } = params;
  const cas = decodeCasRequestId(requestId);
  if (!cas) throw new Error(`Malformed Orca permission requestId: ${requestId}`);
  const pending = state?.pendingPermissions.get(requestId);
  const isQuestion = pending?.interactionType === "question";
  const claim = permissionMediator.claim(threadId, requestId);
  try {
    if (isQuestion) {
      const hasAnswers = Boolean(extra?.answers && Object.keys(extra.answers).length > 0);
      const normalizedAnswers = hasAnswers ? normalizeQuestionAnswerValues(pending, extra!.answers!) : undefined;
      const hasFreeText = typeof extra?.message === "string" && extra.message.trim().length > 0;
      const answers = normalizedAnswers
        ? Object.entries(normalizedAnswers).map(([questionId, val], idx, arr) => ({
            questionId,
            optionIds: Array.isArray(val) ? val : [val],
            ...(hasFreeText && idx === arr.length - 1 ? { other: extra!.message! } : {}),
          }))
        : hasFreeText
          ? [{ questionId: pending?.questions?.[0]?.id ?? "0", optionIds: [], other: extra!.message! }]
          : undefined;
      const effectiveOptionId = answers ? undefined : (optionId ?? "cancel");
      const fields = {
        itemId: cas.itemId,
        expectedRevision: cas.expectedRevision,
        ...(effectiveOptionId !== undefined ? { optionId: effectiveOptionId } : {}),
        ...(answers !== undefined ? { answers } : {}),
      };
      const qRes = await transport.call("agentSession.respondToQuestion", { ...fields, envelope: buildRespondToQuestionEnvelope(threadId, fields) }, { timeoutMs: 8_000 });
      assertOrcaMutationAccepted("agentSession.respondToQuestion", qRes, { permission: true, label: requestId });
      claim.commit();
      if (state) {
        rememberLocallyResolvedPermission(state, cas.itemId, requestId);
        emitPermissionResolved(state, requestId, outcome, effectiveOptionId, buildLocalReceiptMeta({ pending, isQuestion: true, outcome, optionId: effectiveOptionId }));
      }
    } else {
      const chosenOption = outcome === "cancelled" ? (optionId ?? "reject_once") : (optionId ?? "allow_once");
      const hasFeedback = typeof extra?.message === "string" && extra.message.trim().length > 0;
      const fields = {
        itemId: cas.itemId,
        expectedRevision: cas.expectedRevision,
        optionId: chosenOption,
        ...(hasFeedback ? { feedback: extra!.message! } : {}),
      };
      const aRes = await transport.call("agentSession.respondToApproval", { ...fields, envelope: buildRespondToApprovalEnvelope(threadId, fields) }, { timeoutMs: 8_000 });
      assertOrcaMutationAccepted("agentSession.respondToApproval", aRes, { permission: true, label: requestId });
      claim.commit();
      if (state) {
        rememberLocallyResolvedPermission(state, cas.itemId, requestId);
        emitPermissionResolved(state, requestId, outcome, chosenOption, buildLocalReceiptMeta({ pending, isQuestion: false, outcome, optionId: chosenOption }));
      }
    }
    return { resolved: true };
  } catch (err) {
    claim.rollback();
    throw mapError(err);
  }
}
