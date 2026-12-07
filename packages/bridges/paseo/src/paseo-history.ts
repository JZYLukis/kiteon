import { createDaemonError, ThreadSyncBatchMessage } from "@kiteon/daemon";
import { DaemonMessage, EventRecord, SessionConfigSnapshot, ThreadHistoryPage, ThreadSummary } from "@kiteon/protocol";
import {
  decodePaseoHistoryCursor,
  encodePaseoHistoryCursor,
  MAX_CACHED_EVENTS_PER_THREAD,
  PaseoDaemonClientLike,
  ThreadBridgeState,
} from "./paseo-bridge-types.js";
import { PersistedThreadSnapshot, TimelineSnapshotStore } from "./timeline-snapshot-store.js";
import {
  boundSyncBatchEvents,
  mapPaseoTimelineItemToEvent,
  MAX_SYNC_BATCH_BYTES,
  parseIsoTimestampMs,
  recordSeenToolCallId,
  segmentIdForAgent,
} from "./translator.js";

function syncEpochFor(state: ThreadBridgeState, bridgeInstanceId: string): string {
  const cleanNs =
    (state.syncEpochNamespace || bridgeInstanceId).replace(/[\x00-\x1f\x7f\s:]/g, "").slice(0, 64) || bridgeInstanceId;
  return `paseo:${cleanNs}:${state.syncGeneration}`;
}

export function buildSyncBatchMessage(params: {
  state: ThreadBridgeState;
  afterSeq: number;
  bridgeInstanceId: string;
  summary: ThreadSummary;
  config: SessionConfigSnapshot;
  clientSyncEpoch?: string;
  forceFullReset?: boolean;
}): ThreadSyncBatchMessage {
  const { state, afterSeq, bridgeInstanceId, summary, config, clientSyncEpoch } = params;
  const forceFullReset = params.forceFullReset === true;
  const threadId = state.agent.id;
  const syncEpoch = syncEpochFor(state, bridgeInstanceId);
  let effectiveAfterSeq = forceFullReset ? 0 : afterSeq;
  let fullReset = forceFullReset;

  if (!forceFullReset) {
    if (clientSyncEpoch !== undefined) {
      // Epoch-aware client: signal explicit fullReset if bridge restarted, Paseo
      // timeline epoch shifted, ring buffer evicted missed events, or client seq
      // outpaced host seq. Otherwise serve strictly incremental delta events.
      if (
        afterSeq > 0 &&
        (clientSyncEpoch !== syncEpoch ||
          afterSeq > state.latestSeq ||
          (state.evictedUpToSeq > 0 && afterSeq < state.evictedUpToSeq))
      ) {
        effectiveAfterSeq = 0;
        fullReset = true;
      }
    } else if (
      afterSeq > 0 &&
      (afterSeq > state.latestSeq || (state.evictedUpToSeq > 0 && afterSeq < state.evictedUpToSeq))
    ) {
      // Legacy client without syncEpoch whose afterSeq cannot be reconciled with
      // current state: never mutate state.latestSeq; force a clean fullReset instead.
      effectiveAfterSeq = 0;
      fullReset = true;
    }
  }

  const segments = [
    {
      segmentId: summary.activeSegmentId,
      engineId: summary.activeEngineId,
      engineSessionId: state.agent.runtimeInfo?.sessionId ?? threadId,
      cwd: summary.cwd,
      startedAt: summary.createdAt,
      ...(config.currentModelId ? { modelId: config.currentModelId } : {}),
      ...(config.currentModeId ? { modeId: config.currentModeId } : {}),
    },
  ];
  const pendingPermissions = Array.from(state.pendingPermissions.values());
  const baseEnvelope: ThreadSyncBatchMessage = {
    type: "sync_batch",
    threadId,
    thread: summary,
    segments,
    events: [],
    latestSeq: state.latestSeq,
    pendingPermissions,
    config,
    syncEpoch,
  };
  const baseOverheadBytes = Buffer.byteLength(JSON.stringify({ ...baseEnvelope, fullReset: true }), "utf8");
  const eventBudgetBytes = Math.max(64 * 1024, MAX_SYNC_BATCH_BYTES - baseOverheadBytes);
  const filteredEvents = state.events.filter((e) => e.seq > effectiveAfterSeq);
  const boundedEvents = boundSyncBatchEvents(filteredEvents, eventBudgetBytes);
  const locallyTruncated = boundedEvents.length < filteredEvents.length;
  if (clientSyncEpoch !== undefined && effectiveAfterSeq > 0 && locallyTruncated) {
    fullReset = true;
  }
  const hasOlder =
    locallyTruncated || (effectiveAfterSeq === 0 && (state.hasOlderUpstream || state.evictedUpToSeq > 0));
  const firstSeq =
    boundedEvents[0]?.seq ??
    (effectiveAfterSeq === 0
      ? (state.events[0]?.seq ??
        (state.historySourceCursor ? Math.max(1, state.latestSeq + 1, state.historySourceCursor.seq + 1) : undefined))
      : undefined);
  const beforeSourceSeq =
    state.historySourceCursor && state.historySourceCursor.seq > 0 ? state.historySourceCursor.seq : undefined;
  const historyCursor =
    hasOlder && firstSeq !== undefined
      ? encodePaseoHistoryCursor({
          v: 1,
          epoch: state.timelineEpoch,
          beforeSeq: firstSeq,
          ...(beforeSourceSeq !== undefined ? { beforeSourceSeq } : {}),
          ...(state.historySourceCursor ? { sourceCursor: state.historySourceCursor } : {}),
          hasOlder: state.hasOlderUpstream || state.evictedUpToSeq > 0,
        })
      : undefined;

  return {
    ...baseEnvelope,
    events: boundedEvents,
    ...(fullReset ? { fullReset: true } : {}),
    ...(hasOlder ? { hasOlder: true } : {}),
    ...(historyCursor ? { historyCursor } : {}),
  };
}

export function scheduleSnapshotPersist(
  state: ThreadBridgeState,
  snapshotStore: TimelineSnapshotStore | null,
  shuttingDown: boolean,
): void {
  if (!snapshotStore || shuttingDown || !state.hasSnapshotData || state.events.length === 0) {
    return;
  }
  const snapshot: PersistedThreadSnapshot = {
    v: 1,
    threadId: state.agent.id,
    savedAt: Date.now(),
    ...(state.agent.updatedAt ? { agentUpdatedAt: state.agent.updatedAt } : {}),
    timelineEpoch: state.timelineEpoch,
    syncEpochNamespace: state.syncEpochNamespace,
    syncGeneration: state.syncGeneration,
    latestSeq: state.latestSeq,
    evictedUpToSeq: state.evictedUpToSeq,
    hasOlderUpstream: state.hasOlderUpstream,
    ...(state.historySourceCursor ? { historySourceCursor: { ...state.historySourceCursor } } : {}),
    timelineSourceSeqByEventSeq: Array.from(state.timelineSourceSeqByEventSeq.entries()),
    maxSeenSeqByEpoch: Array.from(state.maxSeenSeqByEpoch.entries()),
    seenSourceSeqKeys: Array.from(state.seenSourceSeqKeys),
    seenToolCallIds: Array.from(state.seenToolCallIds),
    commands: state.commands.map((c) => ({ ...c })),
    events: state.events.slice(),
  };
  snapshotStore.scheduleSave(snapshot);
}

export async function maybeRestoreThreadSnapshotFromDisk(params: {
  state: ThreadBridgeState;
  snapshotStore: TimelineSnapshotStore | null;
  isStillOwned: () => boolean;
  isShuttingDown: () => boolean;
}): Promise<void> {
  const { state, snapshotStore } = params;
  if (state.hasSnapshotData || state.snapshotLoadedFromDisk || !snapshotStore) {
    return;
  }
  if (state.loadingSnapshot) {
    await state.loadingSnapshot;
    return;
  }
  const threadId = state.agent.id;
  const task = (async () => {
    const snap = await snapshotStore.load(threadId).catch(() => null);
    if (params.isShuttingDown() || !params.isStillOwned()) return;
    state.snapshotLoadedFromDisk = true;
    if (!snap || state.hydrated || state.hasSnapshotData || state.events.length > 0) return;
    if ((snap.evictedUpToSeq > 0 || snap.hasOlderUpstream === true) && !snap.historySourceCursor) {
      void snapshotStore.delete(threadId);
      return;
    }
    state.events = snap.events.slice(-MAX_CACHED_EVENTS_PER_THREAD);
    state.latestSeq = Math.max(state.latestSeq, snap.latestSeq);
    state.timelineEpoch = snap.timelineEpoch;
    // Only reuse the persisted syncEpoch across restarts when the previous run
    // completed a clean flushAndClose(); unclean/crashed snapshots keep a fresh
    // bridgeInstanceId namespace so mobile clients safely perform fullReset.
    if (snap.syncEpochPreservable) {
      if (snap.syncEpochNamespace) {
        state.syncEpochNamespace = snap.syncEpochNamespace;
      }
      if (typeof snap.syncGeneration === "number") {
        state.syncGeneration = snap.syncGeneration;
      }
    }
    state.evictedUpToSeq = snap.evictedUpToSeq;
    state.hasOlderUpstream = snap.hasOlderUpstream === true;
    state.historySourceCursor = snap.historySourceCursor ? { ...snap.historySourceCursor } : undefined;
    state.timelineSourceSeqByEventSeq.clear();
    for (const [eventSeq, sourceSeq] of snap.timelineSourceSeqByEventSeq ?? []) {
      state.timelineSourceSeqByEventSeq.set(eventSeq, sourceSeq);
    }
    state.maxSeenSeqByEpoch.clear();
    for (const [ep, maxSeq] of snap.maxSeenSeqByEpoch) {
      state.maxSeenSeqByEpoch.set(ep, maxSeq);
    }
    state.seenSourceSeqKeys.clear();
    for (const key of snap.seenSourceSeqKeys) {
      state.seenSourceSeqKeys.add(key);
    }
    state.seenToolCallIds.clear();
    for (const toolId of snap.seenToolCallIds) {
      recordSeenToolCallId(state.seenToolCallIds, toolId);
    }
    if (state.commands.length === 0 && snap.commands.length > 0) {
      state.commands = snap.commands.map((c) => ({ ...c }));
    }
    state.hasSnapshotData = state.events.length > 0;
    if (snap.syncEpochPreservable && state.hasSnapshotData) {
      // SnapshotStore.load() revoked the prior run's clean lease on disk before
      // returning syncEpochPreservable: true; schedule a rewrite under this runId
      // so clean shutdown re-certifies this snapshot without relying on stale runIds.
      scheduleSnapshotPersist(state, snapshotStore, params.isShuttingDown());
    }
  })().finally(() => {
    if (state.loadingSnapshot === task) {
      state.loadingSnapshot = undefined;
    }
  });
  state.loadingSnapshot = task;
  await task;
}

export async function fetchPaseoThreadHistory(params: {
  client: PaseoDaemonClientLike;
  state: ThreadBridgeState;
  threadId: string;
  rawCursor: string;
  bridgeInstanceId: string;
  maxInitialTimelineEntries: number;
  clientSyncEpoch?: string;
}): Promise<ThreadHistoryPage> {
  const { client, state, threadId, rawCursor, bridgeInstanceId, maxInitialTimelineEntries, clientSyncEpoch } = params;
  const syncEpoch = syncEpochFor(state, bridgeInstanceId);
  if (clientSyncEpoch !== undefined && clientSyncEpoch !== syncEpoch) {
    throw createDaemonError("SYNC_EPOCH_CHANGED", "Timeline changed while reading older history");
  }
  const cursor = decodePaseoHistoryCursor(rawCursor);
  if (cursor.hasOlder && cursor.epoch !== state.timelineEpoch) {
    throw createDaemonError("INVALID_HISTORY_CURSOR", "History cursor belongs to a different timeline");
  }
  if (!cursor.hasOlder && cursor.epoch && state.timelineEpoch && cursor.epoch !== state.timelineEpoch) {
    throw createDaemonError("INVALID_HISTORY_CURSOR", "History cursor belongs to a different timeline");
  }
  const eventBudgetBytes = Math.max(64 * 1024, MAX_SYNC_BATCH_BYTES - 64 * 1024);
  const localEvents = state.events.filter((event) => event.seq < cursor.beforeSeq);
  if (localEvents.length > 0) {
    const events = boundSyncBatchEvents(localEvents, eventBudgetBytes);
    const hasOlder = events.length < localEvents.length || cursor.hasOlder;
    return {
      threadId,
      events,
      hasOlder,
      ...(hasOlder && events.length > 0
        ? { nextCursor: encodePaseoHistoryCursor({ ...cursor, beforeSeq: events[0]!.seq }) }
        : {}),
      syncEpoch,
    };
  }
  if (!cursor.hasOlder) {
    return { threadId, events: [], hasOlder: false, syncEpoch };
  }
  const sourceCursor = cursor.sourceCursor;
  if (!sourceCursor || sourceCursor.epoch !== state.timelineEpoch) {
    throw createDaemonError("HISTORY_CURSOR_UNAVAILABLE", "Older Paseo history requires timeline rehydration");
  }

  const page = await client.fetchAgentTimeline(threadId, {
    direction: "before",
    cursor: { ...sourceCursor },
    limit: maxInitialTimelineEntries,
  });
  if (typeof page.epoch === "string" && page.epoch !== state.timelineEpoch) {
    throw createDaemonError("SYNC_EPOCH_CHANGED", "Paseo timeline changed while reading older history");
  }
  const nextSourceCursor =
    page.startCursor && typeof page.startCursor.epoch === "string" && Number.isSafeInteger(page.startCursor.seq)
      ? { ...page.startCursor }
      : undefined;
  const sourceBound = cursor.beforeSourceSeq ?? cursor.beforeSeq;
  const seenToolCallIds = new Set<string>();
  const mappedEvents: EventRecord[] = [];
  for (const entry of page.entries ?? []) {
    if (!entry?.item) continue;
    const sourceSeq = typeof entry.seqEnd === "number" ? entry.seqEnd : entry.seqStart;
    if (!Number.isSafeInteger(sourceSeq) || (sourceSeq ?? 0) <= 0) {
      throw createDaemonError("INVALID_HISTORY_PAGE", "Paseo history entry is missing its source sequence");
    }
    if (sourceSeq! >= sourceBound) continue;
    const mapped = mapPaseoTimelineItemToEvent(entry.item, seenToolCallIds, `tc_history_${sourceSeq}`);
    if (!mapped) continue;
    mappedEvents.push({
      seq: sourceSeq!,
      ts: parseIsoTimestampMs(entry.timestamp),
      threadId,
      segmentId: segmentIdForAgent(threadId),
      kind: mapped.kind,
      payload: mapped.payload,
    });
  }
  mappedEvents.sort((a, b) => a.seq - b.seq);
  if (mappedEvents.length === 0) {
    const hasOlder = page.hasOlder === true;
    if (hasOlder && (!nextSourceCursor || nextSourceCursor.seq === sourceCursor.seq)) {
      throw createDaemonError("HISTORY_CURSOR_STALLED", "Paseo history cursor did not advance");
    }
    const nextBeforeSourceSeq =
      nextSourceCursor && nextSourceCursor.seq > 0 ? Math.min(sourceBound, nextSourceCursor.seq) : sourceBound;
    return {
      threadId,
      events: [],
      hasOlder,
      ...(hasOlder
        ? {
            nextCursor: encodePaseoHistoryCursor({
              ...cursor,
              beforeSourceSeq: nextBeforeSourceSeq,
              sourceCursor: nextSourceCursor,
              hasOlder: true,
            }),
          }
        : {}),
      syncEpoch,
    };
  }

  const events = boundSyncBatchEvents(mappedEvents, eventBudgetBytes);
  const pageTruncated = events.length < mappedEvents.length;
  const hasOlder = pageTruncated || page.hasOlder === true;
  const continuationSource = pageTruncated ? sourceCursor : nextSourceCursor;
  if (hasOlder && !continuationSource) {
    throw createDaemonError("HISTORY_CURSOR_STALLED", "Paseo history page has no continuation cursor");
  }
  const nextBeforeSourceSeq = pageTruncated
    ? events[0]!.seq
    : continuationSource && continuationSource.seq > 0
      ? Math.min(events[0]!.seq, continuationSource.seq)
      : events[0]!.seq;
  return {
    threadId,
    events,
    hasOlder,
    ...(hasOlder
      ? {
          nextCursor: encodePaseoHistoryCursor({
            ...cursor,
            beforeSeq: Math.min(cursor.beforeSeq, events[0]!.seq),
            beforeSourceSeq: nextBeforeSourceSeq,
            sourceCursor: continuationSource,
            hasOlder: true,
          }),
        }
      : {}),
    syncEpoch,
  };
}

export function appendThreadEvent(
  state: ThreadBridgeState,
  kind: EventRecord["kind"],
  payload: Record<string, unknown>,
  ts: number,
  broadcast: boolean,
  sourceSeqEnd: number | undefined,
  hooks: {
    broadcastThread: (threadId: string, msg: DaemonMessage) => void;
    scheduleSnapshotPersist: (state: ThreadBridgeState) => void;
  },
): EventRecord {
  const seq =
    typeof sourceSeqEnd === "number" && Number.isSafeInteger(sourceSeqEnd) && sourceSeqEnd > 0
      ? Math.max(state.latestSeq + 1, sourceSeqEnd)
      : state.latestSeq + 1;
  state.latestSeq = seq;
  const record: EventRecord = {
    seq,
    ts,
    threadId: state.agent.id,
    segmentId: segmentIdForAgent(state.agent.id),
    kind,
    payload,
  };
  state.events.push(record);
  if (typeof sourceSeqEnd === "number" && Number.isSafeInteger(sourceSeqEnd) && sourceSeqEnd > 0) {
    state.timelineSourceSeqByEventSeq.set(seq, sourceSeqEnd);
  }
  if (state.events.length > MAX_CACHED_EVENTS_PER_THREAD) {
    const removed = state.events.splice(0, state.events.length - MAX_CACHED_EVENTS_PER_THREAD);
    const lastRemoved = removed[removed.length - 1];
    if (lastRemoved) {
      state.evictedUpToSeq = Math.max(state.evictedUpToSeq, lastRemoved.seq);
      state.hasOlderUpstream = true;
    }
    let maxRemovedSourceSeq: number | undefined;
    for (const event of removed) {
      const s = state.timelineSourceSeqByEventSeq.get(event.seq);
      if (s !== undefined && (maxRemovedSourceSeq === undefined || s > maxRemovedSourceSeq)) {
        maxRemovedSourceSeq = s;
      }
      state.timelineSourceSeqByEventSeq.delete(event.seq);
    }
    const oldestRetained = state.events.find((event) => state.timelineSourceSeqByEventSeq.has(event.seq));
    const oldestSourceSeq = oldestRetained ? state.timelineSourceSeqByEventSeq.get(oldestRetained.seq) : undefined;
    if (oldestSourceSeq !== undefined && state.timelineEpoch) {
      state.historySourceCursor = { epoch: state.timelineEpoch, seq: oldestSourceSeq };
    } else if (maxRemovedSourceSeq !== undefined && state.timelineEpoch) {
      state.historySourceCursor = { epoch: state.timelineEpoch, seq: maxRemovedSourceSeq + 1 };
    } else {
      state.historySourceCursor = undefined;
    }
  }
  if (broadcast) {
    hooks.broadcastThread(state.agent.id, { type: "event", event: record });
  }
  if (state.hydrated || state.hasSnapshotData) {
    state.hasSnapshotData = true;
    hooks.scheduleSnapshotPersist(state);
  }
  return record;
}
