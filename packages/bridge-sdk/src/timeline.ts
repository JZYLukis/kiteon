import crypto from "node:crypto";
import {
  DaemonMessage,
  EngineSegment,
  EventRecord,
  PendingPermission,
  SessionConfigSnapshot,
  ThreadEventKind,
  ThreadHistoryPage,
  ThreadSummary,
} from "@kiteon/protocol";

export const DEFAULT_MAX_RETAINED_EVENTS_PER_THREAD = 8_000;
export const DEFAULT_MAX_RETAINED_BYTES_PER_THREAD = 16 * 1024 * 1024;
export const DEFAULT_MAX_INITIAL_SYNC_BATCH_EVENTS = 400;
export const DEFAULT_MAX_HISTORY_PAGE_EVENTS = 400;
export const DEFAULT_MAX_SYNC_BATCH_BYTES = 2 * 1024 * 1024;
export const DEFAULT_MAX_DEDUP_ENTRIES = 8_000;

export function createBridgeError(code: string, message: string): Error & { code: string } {
  const err = new Error(message) as Error & { code: string };
  err.code = code;
  return err;
}

export function asRecord(val: unknown): Record<string, unknown> | null {
  return val && typeof val === "object" && !Array.isArray(val) ? (val as Record<string, unknown>) : null;
}

export function asString(val: unknown): string | undefined {
  return typeof val === "string" && val.trim().length > 0 ? val.trim() : undefined;
}

export function asNumber(val: unknown): number | undefined {
  return typeof val === "number" && Number.isFinite(val) ? val : undefined;
}

export function addBoundedSet<T>(set: Set<T>, value: T, max = DEFAULT_MAX_DEDUP_ENTRIES): void {
  set.add(value);
  while (set.size > max) {
    const oldest = set.values().next().value;
    if (oldest === undefined) break;
    set.delete(oldest);
  }
}

export function setBoundedMap<K, V>(
  map: Map<K, V>,
  key: K,
  value: V,
  max = DEFAULT_MAX_DEDUP_ENTRIES,
): void {
  if (map.has(key)) {
    map.delete(key);
  }
  map.set(key, value);
  while (map.size > max) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
}

export function clipTextBounded(value: string, maxChars: number): string {
  if (value.length <= maxChars) return value;
  return `${value.slice(0, maxChars)}\n... [truncated]`;
}

export function makeSyncEpoch(prefix = "bridge"): string {
  return `${prefix}-${Date.now().toString(36)}-${crypto.randomBytes(6).toString("hex")}`;
}

export function compactOversizedEvent(ev: EventRecord, maxBytes: number): EventRecord {
  const payload: Record<string, unknown> = { ...ev.payload, truncated: true };
  if (typeof payload.text === "string") payload.text = clipTextBounded(payload.text, 4096);
  if (typeof payload.rawOutput === "string") payload.rawOutput = clipTextBounded(payload.rawOutput, 4096);
  if ("rawInput" in payload) payload.rawInput = { truncated: true };
  if ("content" in payload) delete payload.content;
  if (Array.isArray(payload.diffs)) {
    payload.diffs = payload.diffs.slice(0, 2).map((d) =>
      d && typeof d === "object"
        ? {
            path: typeof (d as Record<string, unknown>).path === "string" ? (d as Record<string, unknown>).path : "",
            ...(typeof (d as Record<string, unknown>).oldText === "string"
              ? { oldText: clipTextBounded((d as Record<string, unknown>).oldText as string, 2048) }
              : {}),
            newText:
              typeof (d as Record<string, unknown>).newText === "string"
                ? clipTextBounded((d as Record<string, unknown>).newText as string, 2048)
                : "",
          }
        : d,
    );
  }
  const compacted: EventRecord = { ...ev, payload };
  if (Buffer.byteLength(JSON.stringify(compacted), "utf8") <= maxBytes) {
    return compacted;
  }
  return {
    ...ev,
    payload: {
      truncated: true,
      ...(typeof ev.payload.toolCallId === "string" ? { toolCallId: ev.payload.toolCallId } : {}),
      ...(typeof ev.payload.title === "string" ? { title: clipTextBounded(ev.payload.title, 256) } : {}),
      ...(typeof ev.payload.status === "string" ? { status: ev.payload.status } : {}),
      ...(typeof ev.payload.text === "string" ? { text: clipTextBounded(ev.payload.text, 1024) } : {}),
    },
  };
}

export function boundTailEvents(events: EventRecord[], maxBytes: number): EventRecord[] {
  let byteBudget = 0;
  const boundedRev: EventRecord[] = [];
  for (let i = events.length - 1; i >= 0; i -= 1) {
    let ev = events[i]!;
    let evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8");
    if (evBytes > maxBytes) {
      ev = compactOversizedEvent(ev, Math.max(2048, maxBytes));
      evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8");
    }
    if (boundedRev.length > 0 && byteBudget + evBytes > maxBytes) {
      break;
    }
    byteBudget += evBytes;
    boundedRev.push(ev);
  }
  return boundedRev.reverse();
}

export interface BridgeTimelineOptions {
  syncEpochPrefix?: string;
  initialSyncEpoch?: string;
  initialSeq?: number;
  maxRetainedEvents?: number;
  maxRetainedBytes?: number;
  maxInitialSyncBatchEvents?: number;
  maxHistoryPageEvents?: number;
  maxSyncBatchBytes?: number;
}

export type BridgeSyncBatchMessage = Extract<DaemonMessage, { type: "sync_batch" }>;

/**
 * Bounded monotonic `seq` + `syncEpoch` timeline state machine shared by
 * Kiteon desktop host bridges. Handles retention eviction, reconnect delta
 * replay vs `fullReset`, byte-budgeted sync batches, and upward history pages.
 */
export class BridgeThreadTimeline {
  private _syncEpoch: string;
  private _latestSeq = 0;
  private _events: EventRecord[] = [];
  private _eventByteSizes: number[] = [];
  private _retainedBytes = 0;
  private _evictedUpToSeq = 0;
  private readonly syncEpochPrefix: string;
  private readonly maxRetainedEvents: number;
  private readonly maxRetainedBytes: number;
  private readonly maxInitialSyncBatchEvents: number;
  private readonly maxHistoryPageEvents: number;
  private readonly maxSyncBatchBytes: number;

  constructor(options: BridgeTimelineOptions = {}) {
    this.syncEpochPrefix = options.syncEpochPrefix ?? "bridge";
    this._syncEpoch = options.initialSyncEpoch ?? makeSyncEpoch(this.syncEpochPrefix);
    this._latestSeq = options.initialSeq !== undefined && Number.isSafeInteger(options.initialSeq) && options.initialSeq >= 0
      ? options.initialSeq
      : 0;
    this.maxRetainedEvents = options.maxRetainedEvents ?? DEFAULT_MAX_RETAINED_EVENTS_PER_THREAD;
    this.maxRetainedBytes = options.maxRetainedBytes ?? DEFAULT_MAX_RETAINED_BYTES_PER_THREAD;
    this.maxInitialSyncBatchEvents = options.maxInitialSyncBatchEvents ?? DEFAULT_MAX_INITIAL_SYNC_BATCH_EVENTS;
    this.maxHistoryPageEvents = options.maxHistoryPageEvents ?? DEFAULT_MAX_HISTORY_PAGE_EVENTS;
    this.maxSyncBatchBytes = options.maxSyncBatchBytes ?? DEFAULT_MAX_SYNC_BATCH_BYTES;
  }

  get syncEpoch(): string {
    return this._syncEpoch;
  }

  get latestSeq(): number {
    return this._latestSeq;
  }

  get retainedBytes(): number {
    return this._retainedBytes;
  }

  get evictedUpToSeq(): number {
    return this._evictedUpToSeq;
  }

  get events(): readonly EventRecord[] {
    return this._events;
  }

  append(input: {
    threadId: string;
    segmentId: string;
    kind: ThreadEventKind;
    payload: Record<string, unknown>;
    ts?: number;
  }): EventRecord {
    const seq = this._latestSeq + 1;
    const ts = Math.trunc(typeof input.ts === "number" && Number.isFinite(input.ts) ? input.ts : Date.now());
    const ev: EventRecord = {
      seq,
      ts,
      threadId: input.threadId,
      segmentId: input.segmentId,
      kind: input.kind,
      payload: input.payload,
    };
    const evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8");
    this._events.push(ev);
    this._eventByteSizes.push(evBytes);
    this._retainedBytes += evBytes;
    while (
      this._events.length > this.maxRetainedEvents ||
      (this._events.length > 1 && this._retainedBytes > this.maxRetainedBytes)
    ) {
      const dropped = this._events.shift()!;
      const droppedBytes = this._eventByteSizes.shift() ?? 0;
      this._retainedBytes = Math.max(0, this._retainedBytes - droppedBytes);
      this._evictedUpToSeq = Math.max(this._evictedUpToSeq, dropped.seq);
    }
    this._latestSeq = seq;
    return ev;
  }

  reset(newSyncEpoch?: string, initialSeq = 0): string {
    this._events = [];
    this._eventByteSizes = [];
    this._retainedBytes = 0;
    this._evictedUpToSeq = 0;
    this._latestSeq = Number.isSafeInteger(initialSeq) && initialSeq >= 0 ? initialSeq : 0;
    this._syncEpoch = newSyncEpoch ?? makeSyncEpoch(this.syncEpochPrefix);
    return this._syncEpoch;
  }

  /**
   * Prepends older historical events strictly below the current earliest `seq`
   * (and strictly above `_evictedUpToSeq`) while enforcing both `maxRetainedEvents`
   * and `maxRetainedBytes`. Never mutates `_latestSeq` or `_syncEpoch`.
   */
  prependEvents(items: Array<Omit<EventRecord, "seq">>): EventRecord[] {
    if (items.length === 0) return [];
    const anchorSeq = this._events.length > 0 ? this._events[0]!.seq : this._latestSeq + 1;
    const minAllowedSeq = Math.max(1, this._evictedUpToSeq + 1);
    const availableSlots = Math.min(
      anchorSeq - minAllowedSeq,
      Math.max(0, this.maxRetainedEvents - this._events.length),
    );
    const byteBudget = Math.max(0, this.maxRetainedBytes - this._retainedBytes);
    if (availableSlots <= 0 || byteBudget <= 0) return [];
    const candidate = items.length > availableSlots ? items.slice(items.length - availableSlots) : items;
    const acceptedRev: Array<Omit<EventRecord, "seq">> = [];
    const sizesRev: number[] = [];
    let addedBytes = 0;
    for (let i = candidate.length - 1; i >= 0; i -= 1) {
      const item = candidate[i]!;
      const tentativeSeq = anchorSeq - 1 - acceptedRev.length;
      const evBytes = Buffer.byteLength(
        JSON.stringify({
          seq: tentativeSeq,
          ts: item.ts,
          threadId: item.threadId,
          segmentId: item.segmentId,
          kind: item.kind,
          payload: item.payload,
        }),
        "utf8",
      );
      if (addedBytes + evBytes > byteBudget) break;
      acceptedRev.push(item);
      sizesRev.push(evBytes);
      addedBytes += evBytes;
    }
    if (acceptedRev.length === 0) return [];
    const slice = acceptedRev.reverse();
    const sizes = sizesRev.reverse();
    const startSeq = anchorSeq - slice.length;
    const records: EventRecord[] = [];
    for (let i = 0; i < slice.length; i += 1) {
      const item = slice[i]!;
      records.push({
        seq: startSeq + i,
        ts: item.ts,
        threadId: item.threadId,
        segmentId: item.segmentId,
        kind: item.kind,
        payload: item.payload,
      });
    }
    this._events.unshift(...records);
    this._eventByteSizes.unshift(...sizes);
    this._retainedBytes += addedBytes;
    return records;
  }

  buildSyncBatch(input: {
    thread: ThreadSummary;
    segments: readonly EngineSegment[];
    afterSeq: number;
    clientSyncEpoch?: string;
    pendingPermissions: readonly PendingPermission[];
    config: SessionConfigSnapshot;
  }): BridgeSyncBatchMessage {
    const latestSeq = this._latestSeq;
    const threadId = input.thread.threadId;
    const evictedGap = input.afterSeq > 0 && input.afterSeq < this._evictedUpToSeq;
    const epochMismatch =
      (input.clientSyncEpoch !== undefined && input.clientSyncEpoch !== this._syncEpoch) ||
      input.afterSeq > latestSeq ||
      evictedGap;
    const effectiveAfterSeq = epochMismatch ? 0 : Math.max(0, input.afterSeq);
    const matching = this._events.filter((ev) => ev.seq > effectiveAfterSeq);

    const threadCopy: ThreadSummary = { ...input.thread, latestSeq };
    const segmentsCopy = input.segments.map((s) => ({ ...s }));
    const pendingCopy = input.pendingPermissions.map((p) => ({ ...p }));

    const baseOverheadBytes = Buffer.byteLength(
      JSON.stringify({
        type: "sync_batch",
        threadId,
        thread: threadCopy,
        segments: segmentsCopy,
        events: [],
        latestSeq,
        pendingPermissions: pendingCopy,
        config: input.config,
        syncEpoch: this._syncEpoch,
        fullReset: true,
        hasOlder: true,
        historyCursor: String(latestSeq),
      }),
      "utf8",
    );
    const eventBudgetBytes = Math.max(64 * 1024, this.maxSyncBatchBytes - baseOverheadBytes);
    const windowed =
      effectiveAfterSeq === 0 && matching.length > this.maxInitialSyncBatchEvents
        ? matching.slice(-this.maxInitialSyncBatchEvents)
        : matching;
    const events = boundTailEvents(windowed, eventBudgetBytes);
    const truncatedByWindowOrSize = events.length < matching.length;
    const hasOlder = truncatedByWindowOrSize && events.length > 0;
    const fullReset = epochMismatch || (effectiveAfterSeq > 0 && truncatedByWindowOrSize);

    return {
      type: "sync_batch",
      threadId,
      thread: threadCopy,
      segments: segmentsCopy,
      events,
      latestSeq,
      pendingPermissions: pendingCopy,
      config: input.config,
      syncEpoch: this._syncEpoch,
      ...(fullReset ? { fullReset: true } : {}),
      ...(hasOlder ? { hasOlder: true, historyCursor: String(events[0]!.seq) } : { hasOlder: false }),
    };
  }

  buildHistoryPage(input: {
    threadId: string;
    historyCursor: string;
    clientSyncEpoch?: string;
    label?: string;
  }): ThreadHistoryPage {
    const label = input.label ?? "bridge";
    if (input.clientSyncEpoch !== undefined && input.clientSyncEpoch !== this._syncEpoch) {
      throw createBridgeError("SYNC_EPOCH_CHANGED", "Timeline changed while reading older history");
    }
    const beforeSeq = Number(input.historyCursor);
    if (!Number.isSafeInteger(beforeSeq) || beforeSeq <= 0 || input.historyCursor !== String(beforeSeq)) {
      throw createBridgeError("INVALID_HISTORY_CURSOR", `Invalid ${label} history cursor`);
    }
    const olderMatching = this._events.filter((ev) => ev.seq < beforeSeq);
    const windowed =
      olderMatching.length > this.maxHistoryPageEvents
        ? olderMatching.slice(-this.maxHistoryPageEvents)
        : olderMatching;
    const overheadBytes = Buffer.byteLength(
      JSON.stringify({
        threadId: input.threadId,
        events: [],
        hasOlder: true,
        nextCursor: String(beforeSeq),
        syncEpoch: this._syncEpoch,
      }),
      "utf8",
    );
    const eventBudgetBytes = Math.max(64 * 1024, this.maxSyncBatchBytes - overheadBytes);
    const events = boundTailEvents(windowed, eventBudgetBytes);
    const hasOlder = events.length < olderMatching.length;
    return {
      threadId: input.threadId,
      events,
      hasOlder,
      ...(hasOlder && events.length > 0 ? { nextCursor: String(events[0]!.seq) } : {}),
      syncEpoch: this._syncEpoch,
    };
  }
}
