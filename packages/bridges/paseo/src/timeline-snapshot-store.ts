import crypto from "node:crypto";
import fs from "node:fs";
import fsp from "node:fs/promises";
import path from "node:path";
import { EventRecord, SlashCommandInfo } from "@kiteon/protocol";
import { boundSyncBatchEvents } from "./translator.js";

const SNAPSHOT_SCHEMA_VERSION = 1;
const SNAPSHOT_DIR_NAME = "paseo-timeline-cache";
const INDEX_FILE_NAME = "index.json";
const MAX_CACHED_SNAPSHOT_THREADS = 64;
const MAX_SINGLE_SNAPSHOT_BYTES = 2 * 1024 * 1024; // 2 MiB safety cap per thread
const MAX_TOTAL_SNAPSHOT_BYTES = 32 * 1024 * 1024; // 32 MiB total LRU cap
const MAX_STORED_SOURCE_KEYS = 4_000;
const MAX_STORED_TOOL_CALL_IDS = 4_000;
const MAX_STORED_COMMANDS = 256;
const MAX_STORED_COMMAND_NAME_LEN = 64;
const MAX_STORED_COMMAND_DESC_LEN = 240;
const MAX_CLEAN_RUN_IDS = 64;
const DEFAULT_DEBOUNCE_MS = 600;

export interface PersistedThreadSnapshot {
  v: 1;
  threadId: string;
  savedAt: number;
  agentUpdatedAt?: string;
  timelineEpoch: string;
  syncEpochNamespace?: string;
  syncGeneration?: number;
  writerRunId?: string;
  /** Computed on load: true only when written by a run that completed `flushAndClose()`. */
  syncEpochPreservable?: boolean;
  latestSeq: number;
  evictedUpToSeq: number;
  hasOlderUpstream?: boolean;
  historySourceCursor?: { epoch: string; seq: number };
  timelineSourceSeqByEventSeq?: Array<[number, number]>;
  maxSeenSeqByEpoch: Array<[string, number]>;
  seenSourceSeqKeys: string[];
  seenToolCallIds: string[];
  commands: SlashCommandInfo[];
  events: EventRecord[];
}

interface SnapshotIndexEntry {
  file: string;
  savedAt: number;
  bytes: number;
}

interface SnapshotIndexFile {
  v: 1;
  entries: Record<string, SnapshotIndexEntry>;
  cleanRunIds?: string[];
}

function fileNameForThreadId(threadId: string): string {
  const hash = crypto.createHash("sha256").update(threadId, "utf8").digest("hex").slice(0, 32);
  return `${hash}.json`;
}

function isPlainObject(val: unknown): val is Record<string, unknown> {
  return Boolean(val) && typeof val === "object" && !Array.isArray(val);
}

function isValidEventRecord(val: unknown, expectedThreadId: string): val is EventRecord {
  if (!isPlainObject(val)) return false;
  if (typeof val.seq !== "number" || !Number.isSafeInteger(val.seq) || val.seq <= 0) return false;
  if (typeof val.ts !== "number" || !Number.isFinite(val.ts)) return false;
  if (val.threadId !== expectedThreadId) return false;
  if (typeof val.segmentId !== "string" || val.segmentId.length === 0) return false;
  if (typeof val.kind !== "string" || val.kind.length === 0) return false;
  if (!isPlainObject(val.payload)) return false;
  return true;
}

function parseSnapshotJson(raw: string, expectedThreadId: string): PersistedThreadSnapshot | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  if (!isPlainObject(parsed)) return null;
  if (parsed.v !== SNAPSHOT_SCHEMA_VERSION) return null;
  if (parsed.threadId !== expectedThreadId) return null;
  if (typeof parsed.savedAt !== "number" || !Number.isFinite(parsed.savedAt)) return null;
  if (typeof parsed.timelineEpoch !== "string") return null;
  if (typeof parsed.latestSeq !== "number" || !Number.isSafeInteger(parsed.latestSeq) || parsed.latestSeq < 0) {
    return null;
  }
  if (
    typeof parsed.evictedUpToSeq !== "number" ||
    !Number.isSafeInteger(parsed.evictedUpToSeq) ||
    parsed.evictedUpToSeq < 0
  ) {
    return null;
  }
  if (!Array.isArray(parsed.events)) return null;

  const events: EventRecord[] = [];
  for (const item of parsed.events) {
    if (!isValidEventRecord(item, expectedThreadId)) return null;
    events.push(item);
  }

  const historySourceCursor = isPlainObject(parsed.historySourceCursor) &&
    typeof parsed.historySourceCursor.epoch === "string" &&
    parsed.historySourceCursor.epoch.length > 0 &&
    Number.isSafeInteger(parsed.historySourceCursor.seq) &&
    (parsed.historySourceCursor.seq as number) >= 0
    ? { epoch: parsed.historySourceCursor.epoch, seq: parsed.historySourceCursor.seq as number }
    : undefined;
  const timelineSourceSeqByEventSeq: Array<[number, number]> = [];
  if (Array.isArray(parsed.timelineSourceSeqByEventSeq)) {
    for (const pair of parsed.timelineSourceSeqByEventSeq) {
      if (
        Array.isArray(pair) &&
        pair.length === 2 &&
        Number.isSafeInteger(pair[0]) &&
        Number.isSafeInteger(pair[1]) &&
        pair[0] > 0 &&
        pair[1] > 0
      ) {
        timelineSourceSeqByEventSeq.push([pair[0], pair[1]]);
      }
    }
  }

  const maxSeenSeqByEpoch: Array<[string, number]> = [];
  if (Array.isArray(parsed.maxSeenSeqByEpoch)) {
    for (const pair of parsed.maxSeenSeqByEpoch) {
      if (
        Array.isArray(pair) &&
        pair.length === 2 &&
        typeof pair[0] === "string" &&
        typeof pair[1] === "number" &&
        Number.isSafeInteger(pair[1]) &&
        pair[1] >= 0
      ) {
        maxSeenSeqByEpoch.push([pair[0], pair[1]]);
      }
    }
  }

  const seenSourceSeqKeys: string[] = [];
  if (Array.isArray(parsed.seenSourceSeqKeys)) {
    for (const k of parsed.seenSourceSeqKeys) {
      if (typeof k === "string" && k.length > 0 && seenSourceSeqKeys.length < MAX_STORED_SOURCE_KEYS) {
        seenSourceSeqKeys.push(k);
      }
    }
  }

  const seenToolCallIds: string[] = [];
  if (Array.isArray(parsed.seenToolCallIds)) {
    for (const id of parsed.seenToolCallIds) {
      if (typeof id === "string" && id.length > 0 && seenToolCallIds.length < MAX_STORED_TOOL_CALL_IDS) {
        seenToolCallIds.push(id);
      }
    }
  }

  const commands: SlashCommandInfo[] = [];
  if (Array.isArray(parsed.commands)) {
    for (const cmd of parsed.commands) {
      if (
        isPlainObject(cmd) &&
        typeof cmd.name === "string" &&
        cmd.name.trim().length > 0 &&
        commands.length < MAX_STORED_COMMANDS
      ) {
        const name = cmd.name.trim().slice(0, MAX_STORED_COMMAND_NAME_LEN);
        const desc =
          typeof cmd.description === "string" && cmd.description
            ? cmd.description.slice(0, MAX_STORED_COMMAND_DESC_LEN)
            : undefined;
        commands.push({
          name,
          ...(desc ? { description: desc } : {}),
        });
      }
    }
  }

  const agentUpdatedAt =
    typeof parsed.agentUpdatedAt === "string" && parsed.agentUpdatedAt.length > 0
      ? parsed.agentUpdatedAt
      : undefined;
  const rawSyncNs =
    typeof parsed.syncEpochNamespace === "string"
      ? parsed.syncEpochNamespace.replace(/[\x00-\x1f\x7f\s:]/g, "").slice(0, 64)
      : "";
  const syncEpochNamespace = rawSyncNs.length > 0 ? rawSyncNs : undefined;
  const syncGeneration =
    typeof parsed.syncGeneration === "number" &&
    Number.isSafeInteger(parsed.syncGeneration) &&
    parsed.syncGeneration >= 0
      ? parsed.syncGeneration
      : undefined;
  const writerRunId =
    typeof parsed.writerRunId === "string" && /^[0-9a-f]{12,32}$/.test(parsed.writerRunId)
      ? parsed.writerRunId
      : undefined;

  return {
    v: 1,
    threadId: expectedThreadId,
    savedAt: parsed.savedAt,
    ...(agentUpdatedAt ? { agentUpdatedAt } : {}),
    timelineEpoch: parsed.timelineEpoch,
    ...(syncEpochNamespace ? { syncEpochNamespace } : {}),
    ...(syncGeneration !== undefined ? { syncGeneration } : {}),
    ...(writerRunId ? { writerRunId } : {}),
    latestSeq: parsed.latestSeq,
    evictedUpToSeq: parsed.evictedUpToSeq,
    hasOlderUpstream: parsed.hasOlderUpstream === true,
    ...(historySourceCursor ? { historySourceCursor } : {}),
    timelineSourceSeqByEventSeq,
    maxSeenSeqByEpoch,
    seenSourceSeqKeys,
    seenToolCallIds,
    commands,
    events,
  };
}

async function atomicWriteFile(filePath: string, content: string): Promise<void> {
  const dir = path.dirname(filePath);
  await fsp.mkdir(dir, { recursive: true, mode: 0o700 });
  const tmpPath = `${filePath}.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`;
  try {
    await fsp.writeFile(tmpPath, content, { encoding: "utf8", mode: 0o600 });
    try {
      await fsp.rename(tmpPath, filePath);
    } catch (err) {
      const code = (err as { code?: string } | null)?.code;
      // Windows rename can occasionally fail with EPERM/EACCES if AV or another handle
      // briefly touches the destination; fall back to direct copy+unlink.
      if (code === "EPERM" || code === "EACCES" || code === "EEXIST" || code === "EBUSY") {
        await fsp.copyFile(tmpPath, filePath);
        await fsp.unlink(tmpPath).catch(() => undefined);
      } else {
        throw err;
      }
    }
  } catch (err) {
    await fsp.unlink(tmpPath).catch(() => undefined);
    throw err;
  }
}

export interface TimelineSnapshotStoreOptions {
  dataDir: string;
  debounceMs?: number;
  maxThreads?: number;
  maxSingleBytes?: number;
  maxTotalBytes?: number;
}

/**
 * Lightweight, strictly-local disk snapshot store for Paseo bridge timelines.
 *
 * Persists already-bounded, diff-compressed `EventRecord[]` per conversation under
 * `<dataDir>/paseo-timeline-cache/` so cold Paseo agent wakes (2.7s–6.5s) never
 * stall previously-seen threads across warm-TTL evictions or daemon restarts.
 * Never persists raw permission inputs, pending permissions, or credentials.
 */
export class TimelineSnapshotStore {
  private readonly dirPath: string;
  private readonly indexPath: string;
  private readonly runId = crypto.randomBytes(8).toString("hex");
  private readonly debounceMs: number;
  private readonly maxThreads: number;
  private readonly maxSingleBytes: number;
  private readonly maxTotalBytes: number;
  private readonly pendingTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly pendingFirstScheduledAt = new Map<string, number>();
  private readonly pendingSnapshots = new Map<string, PersistedThreadSnapshot>();
  private indexCache: Map<string, SnapshotIndexEntry> | null = null;
  private indexLoadPromise: Promise<Map<string, SnapshotIndexEntry>> | null = null;
  private cleanRunIds = new Set<string>();
  private readonly initialCleanRunIds = new Set<string>();
  private wroteAnySnapshot = false;
  private hadWriteFailure = false;
  private writeQueue: Promise<void> = Promise.resolve();
  private closed = false;

  constructor(options: TimelineSnapshotStoreOptions) {
    this.dirPath = path.join(options.dataDir, SNAPSHOT_DIR_NAME);
    this.indexPath = path.join(this.dirPath, INDEX_FILE_NAME);
    this.debounceMs = Math.max(0, Math.min(10_000, options.debounceMs ?? DEFAULT_DEBOUNCE_MS));
    this.maxThreads = Math.max(1, Math.min(256, options.maxThreads ?? MAX_CACHED_SNAPSHOT_THREADS));
    this.maxSingleBytes = Math.max(64 * 1024, Math.min(8 * 1024 * 1024, options.maxSingleBytes ?? MAX_SINGLE_SNAPSHOT_BYTES));
    this.maxTotalBytes = Math.max(this.maxSingleBytes, options.maxTotalBytes ?? MAX_TOTAL_SNAPSHOT_BYTES);
  }

  private enqueueOp<T>(op: () => Promise<T>): Promise<T> {
    const next = this.writeQueue.then(op, op);
    this.writeQueue = next.then(
      () => undefined,
      () => undefined,
    );
    return next;
  }

  private ensureIndexLoaded(): Promise<Map<string, SnapshotIndexEntry>> {
    if (this.indexCache) return Promise.resolve(this.indexCache);
    if (this.indexLoadPromise) return this.indexLoadPromise;
    this.indexLoadPromise = (async () => {
      const map = new Map<string, SnapshotIndexEntry>();
      let indexLoadedCleanly = false;
      try {
        const raw = await fsp.readFile(this.indexPath, "utf8");
        const parsed = JSON.parse(raw) as Partial<SnapshotIndexFile>;
        if (parsed && parsed.v === 1 && isPlainObject(parsed.entries)) {
          indexLoadedCleanly = true;
          for (const [tid, entry] of Object.entries(parsed.entries)) {
            if (
              tid &&
              isPlainObject(entry) &&
              typeof entry.file === "string" &&
              /^[0-9a-f]{32}\.json$/.test(entry.file) &&
              typeof entry.savedAt === "number" &&
              Number.isFinite(entry.savedAt) &&
              typeof entry.bytes === "number" &&
              Number.isFinite(entry.bytes) &&
              entry.bytes >= 0
            ) {
              map.set(tid, {
                file: entry.file,
                savedAt: entry.savedAt,
                bytes: entry.bytes,
              });
            }
          }
          if (Array.isArray(parsed.cleanRunIds)) {
            for (const id of parsed.cleanRunIds.slice(-MAX_CLEAN_RUN_IDS)) {
              if (typeof id === "string" && /^[0-9a-f]{12,32}$/.test(id)) {
                this.cleanRunIds.add(id);
                this.initialCleanRunIds.add(id);
              }
            }
          }
        }
      } catch {
        // Missing or corrupted index: sweep orphaned snapshot files below so disk bounds stay enforced.
      }
      if (!indexLoadedCleanly) {
        try {
          const files = await fsp.readdir(this.dirPath);
          for (const f of files) {
            if (/^[0-9a-f]{32}\.json$/.test(f) || f.endsWith(".tmp")) {
              await fsp.unlink(path.join(this.dirPath, f)).catch(() => undefined);
            }
          }
        } catch {
          // Directory does not exist yet
        }
      }
      this.indexCache = map;
      return map;
    })();
    return this.indexLoadPromise;
  }

  private async persistIndex(index: Map<string, SnapshotIndexEntry>): Promise<void> {
    const entries: Record<string, SnapshotIndexEntry> = {};
    for (const [tid, entry] of index.entries()) {
      entries[tid] = entry;
    }
    const payload: SnapshotIndexFile = {
      v: 1,
      entries,
      ...(this.cleanRunIds.size > 0
        ? { cleanRunIds: Array.from(this.cleanRunIds).slice(-MAX_CLEAN_RUN_IDS) }
        : {}),
    };
    await atomicWriteFile(this.indexPath, JSON.stringify(payload));
  }

  /**
   * Lazily loads a single thread's persisted snapshot from disk.
   * Serialized through `enqueueOp` so concurrent writes/Windows copyFile fallbacks
   * never expose torn reads, and invalidates the prior run's clean-shutdown lease
   * on disk BEFORE returning `syncEpochPreservable: true` so a crash mid-run cannot
   * falsely certify stale snapshots on the next startup.
   */
  async load(threadId: string): Promise<PersistedThreadSnapshot | null> {
    if (!threadId || !threadId.trim()) return null;
    const pending = this.pendingSnapshots.get(threadId);
    if (pending) return { ...pending, syncEpochPreservable: true };

    return this.enqueueOp(async () => {
      const pendingInside = this.pendingSnapshots.get(threadId);
      if (pendingInside) return { ...pendingInside, syncEpochPreservable: true };

      const filePath = path.join(this.dirPath, fileNameForThreadId(threadId));
      try {
        const index = await this.ensureIndexLoaded();
        const stat = await fsp.stat(filePath);
        const maxReadBytes = this.maxSingleBytes + 256 * 1024;
        if (!stat.isFile() || stat.size <= 0 || stat.size > maxReadBytes) {
          return null;
        }
        const raw = await fsp.readFile(filePath, "utf8");
        const parsed = parseSnapshotJson(raw, threadId);
        if (!parsed) return null;
        const writerRunId = parsed.writerRunId;
        const isCleanPriorRun = Boolean(
          writerRunId && writerRunId !== this.runId && this.initialCleanRunIds.has(writerRunId),
        );
        let syncEpochPreservable = Boolean(writerRunId && (writerRunId === this.runId || isCleanPriorRun));
        if (isCleanPriorRun && writerRunId && this.cleanRunIds.has(writerRunId)) {
          // Revoke the prior run's clean lease on disk before adopting its syncEpoch
          // so an unclean crash in this process forces fullReset on the next run.
          this.cleanRunIds.delete(writerRunId);
          try {
            await this.persistIndex(index);
          } catch {
            // If we cannot persist lease revocation, refuse to preserve syncEpoch.
            this.hadWriteFailure = true;
            syncEpochPreservable = false;
          }
        }
        return { ...parsed, syncEpochPreservable };
      } catch {
        return null;
      }
    });
  }

  scheduleSave(snapshot: PersistedThreadSnapshot): void {
    if (this.closed || !snapshot.threadId) return;
    const tid = snapshot.threadId;
    this.pendingSnapshots.set(tid, snapshot);
    const now = Date.now();
    const firstAt = this.pendingFirstScheduledAt.get(tid) ?? now;
    this.pendingFirstScheduledAt.set(tid, firstAt);

    const prevTimer = this.pendingTimers.get(tid);
    const maxWaitMs = Math.max(this.debounceMs * 4, 2400);
    const elapsed = now - firstAt;
    const flushNow = () => {
      this.pendingTimers.delete(tid);
      this.pendingFirstScheduledAt.delete(tid);
      const latest = this.pendingSnapshots.get(tid);
      if (!latest) return;
      this.pendingSnapshots.delete(tid);
      void this.saveNow(latest).catch(() => {
        this.hadWriteFailure = true;
      });
    };

    if (this.debounceMs === 0 || elapsed >= maxWaitMs) {
      if (prevTimer) clearTimeout(prevTimer);
      flushNow();
      return;
    }

    if (prevTimer) clearTimeout(prevTimer);
    const delay = Math.min(this.debounceMs, Math.max(1, maxWaitMs - elapsed));
    const timer = setTimeout(flushNow, delay);
    timer.unref?.();
    this.pendingTimers.set(tid, timer);
  }

  async saveNow(snapshot: PersistedThreadSnapshot): Promise<void> {
    if (!snapshot.threadId) return;
    const bounded = this.boundSnapshotForDisk({
      ...snapshot,
      writerRunId: this.runId,
    });
    const json = JSON.stringify(bounded);
    const bytes = Buffer.byteLength(json, "utf8");
    if (bytes > this.maxSingleBytes) {
      // Never leave an obsolete smaller snapshot on disk when the latest one exceeds limits.
      await this.delete(snapshot.threadId);
      return;
    }

    try {
      await this.enqueueOp(async () => {
        const index = await this.ensureIndexLoaded();
        const file = fileNameForThreadId(bounded.threadId);
        const filePath = path.join(this.dirPath, file);
        await atomicWriteFile(filePath, json);
        this.wroteAnySnapshot = true;
        index.set(bounded.threadId, {
          file,
          savedAt: bounded.savedAt,
          bytes,
        });
        await this.enforceLruLimits(index, bounded.threadId);
        await this.persistIndex(index);
      });
    } catch (err) {
      this.hadWriteFailure = true;
      throw err;
    }
  }

  delete(threadId: string): Promise<void> {
    if (!threadId) return Promise.resolve();
    const timer = this.pendingTimers.get(threadId);
    if (timer) {
      clearTimeout(timer);
      this.pendingTimers.delete(threadId);
    }
    this.pendingFirstScheduledAt.delete(threadId);
    this.pendingSnapshots.delete(threadId);

    return this.enqueueOp(async () => {
      const index = await this.ensureIndexLoaded();
      const file = fileNameForThreadId(threadId);
      index.delete(threadId);
      await fsp.unlink(path.join(this.dirPath, file)).catch(() => undefined);
      if (fs.existsSync(this.dirPath)) {
        await this.persistIndex(index).catch(() => undefined);
      }
    }).catch(() => undefined);
  }

  /**
   * Flushes all debounced writes and drains in-flight disk operations cleanly.
   * Safe to call on bridge shutdown.
   */
  async flushAndClose(): Promise<void> {
    this.closed = true;
    for (const timer of this.pendingTimers.values()) {
      clearTimeout(timer);
    }
    this.pendingTimers.clear();
    this.pendingFirstScheduledAt.clear();

    const toSave = Array.from(this.pendingSnapshots.values());
    this.pendingSnapshots.clear();
    for (const snap of toSave) {
      await this.saveNow(snap).catch(() => {
        this.hadWriteFailure = true;
      });
    }
    await this.writeQueue.catch(() => undefined);
    if ((this.wroteAnySnapshot || this.initialCleanRunIds.size > 0) && !this.hadWriteFailure) {
      await this.enqueueOp(async () => {
        const index = await this.ensureIndexLoaded();
        // Restore untouched prior clean run IDs alongside this run's ID only on a
        // completely error-free shutdown (adopted threads have already been rewritten under this.runId).
        for (const id of this.initialCleanRunIds) {
          this.cleanRunIds.add(id);
        }
        if (this.wroteAnySnapshot) {
          this.cleanRunIds.add(this.runId);
        }
        while (this.cleanRunIds.size > MAX_CLEAN_RUN_IDS) {
          const oldest = this.cleanRunIds.values().next().value;
          if (oldest === undefined) break;
          this.cleanRunIds.delete(oldest);
        }
        if (index.size > 0 || fs.existsSync(this.dirPath)) {
          await this.persistIndex(index);
        }
      }).catch(() => undefined);
    }
  }

  private boundSnapshotForDisk(snapshot: PersistedThreadSnapshot): PersistedThreadSnapshot {
    const trimmedSourceKeys =
      snapshot.seenSourceSeqKeys.length > MAX_STORED_SOURCE_KEYS
        ? snapshot.seenSourceSeqKeys.slice(snapshot.seenSourceSeqKeys.length - MAX_STORED_SOURCE_KEYS)
        : snapshot.seenSourceSeqKeys;
    const trimmedToolIds =
      snapshot.seenToolCallIds.length > MAX_STORED_TOOL_CALL_IDS
        ? snapshot.seenToolCallIds.slice(snapshot.seenToolCallIds.length - MAX_STORED_TOOL_CALL_IDS)
        : snapshot.seenToolCallIds;
    const trimmedCommands =
      (snapshot.commands.length > MAX_STORED_COMMANDS
        ? snapshot.commands.slice(0, MAX_STORED_COMMANDS)
        : snapshot.commands
      ).map((c) => ({
        name: c.name.trim().slice(0, MAX_STORED_COMMAND_NAME_LEN),
        ...(c.description ? { description: c.description.slice(0, MAX_STORED_COMMAND_DESC_LEN) } : {}),
      }));

    const sanitizedEvents = snapshot.events.map((ev) => {
      if (ev.kind === "permission_request" && ev.payload && "rawInput" in ev.payload) {
        const { rawInput: _stripped, ...restPayload } = ev.payload;
        return { ...ev, payload: restPayload };
      }
      return ev;
    });
    const baseWithoutEvents: PersistedThreadSnapshot = {
      ...snapshot,
      seenSourceSeqKeys: trimmedSourceKeys,
      seenToolCallIds: trimmedToolIds,
      commands: trimmedCommands,
      events: [],
    };
    const overhead = Buffer.byteLength(JSON.stringify(baseWithoutEvents), "utf8");
    const eventBudget = Math.max(32 * 1024, this.maxSingleBytes - overhead - 1024);
    const boundedEvents = boundSyncBatchEvents(sanitizedEvents, eventBudget);

    let evictedUpToSeq = snapshot.evictedUpToSeq;
    let hasOlderUpstream = snapshot.hasOlderUpstream === true;
    let historySourceCursor = snapshot.historySourceCursor;
    if (boundedEvents.length < sanitizedEvents.length && boundedEvents.length > 0) {
      const firstKeptSeq = boundedEvents[0]!.seq;
      hasOlderUpstream = true;
      const sourceByEventSeq = new Map(snapshot.timelineSourceSeqByEventSeq ?? []);
      const sourceSeq = boundedEvents
        .map((event) => sourceByEventSeq.get(event.seq))
        .find((seq) => seq !== undefined);
      if (sourceSeq !== undefined && snapshot.timelineEpoch) {
        historySourceCursor = { epoch: snapshot.timelineEpoch, seq: sourceSeq };
      } else if (snapshot.timelineEpoch) {
        // Only synthetic events survived byte-budget trimming: advance cursor past
        // the highest trimmed upstream sourceSeq (or clear it to force clean rehydration).
        const trimmedCount = sanitizedEvents.length - boundedEvents.length;
        let maxTrimmedSourceSeq: number | undefined;
        for (let i = 0; i < trimmedCount; i += 1) {
          const s = sourceByEventSeq.get(sanitizedEvents[i]!.seq);
          if (s !== undefined && (maxTrimmedSourceSeq === undefined || s > maxTrimmedSourceSeq)) {
            maxTrimmedSourceSeq = s;
          }
        }
        historySourceCursor =
          maxTrimmedSourceSeq !== undefined
            ? { epoch: snapshot.timelineEpoch, seq: maxTrimmedSourceSeq + 1 }
            : undefined;
      } else {
        historySourceCursor = undefined;
      }
      if (firstKeptSeq > 1) {
        evictedUpToSeq = Math.max(evictedUpToSeq, firstKeptSeq - 1);
      }
    }
    const retainedSeqs = new Set(boundedEvents.map((event) => event.seq));
    const timelineSourceSeqByEventSeq = (snapshot.timelineSourceSeqByEventSeq ?? []).filter(
      ([eventSeq]) => retainedSeqs.has(eventSeq),
    );

    const { historySourceCursor: _droppedHistoryCursor, ...baseRest } = baseWithoutEvents;
    return {
      ...baseRest,
      evictedUpToSeq,
      hasOlderUpstream: hasOlderUpstream || evictedUpToSeq > 0,
      ...(historySourceCursor ? { historySourceCursor } : {}),
      timelineSourceSeqByEventSeq,
      events: boundedEvents,
    };
  }

  private async enforceLruLimits(
    index: Map<string, SnapshotIndexEntry>,
    protectThreadId: string,
  ): Promise<void> {
    let totalBytes = 0;
    for (const entry of index.values()) {
      totalBytes += entry.bytes;
    }
    if (index.size <= this.maxThreads && totalBytes <= this.maxTotalBytes) {
      return;
    }
    const candidates = Array.from(index.entries())
      .filter(([tid]) => tid !== protectThreadId)
      .sort((a, b) => a[1].savedAt - b[1].savedAt);

    for (const [tid, entry] of candidates) {
      if (index.size <= this.maxThreads && totalBytes <= this.maxTotalBytes) {
        break;
      }
      index.delete(tid);
      totalBytes -= entry.bytes;
      await fsp.unlink(path.join(this.dirPath, entry.file)).catch(() => undefined);
    }
  }
}
