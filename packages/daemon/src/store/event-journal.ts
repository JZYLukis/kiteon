import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {
  ConfigOptionValue,
  EngineRuntimeCapabilities,
  EngineSegment,
  EventRecord,
  fromBase64Url,
  generateIdentityKeyPair,
  KEY_BYTES,
  RawKeyPair,
  SessionConfigSnapshot,
  ThreadEventKind,
  ThreadSummary,
  toBase64Url,
} from "@kiteon/protocol";

const THREAD_ID_RE = /^[a-zA-Z0-9_-]{1,64}$/;

const STREAMING_NO_INDEX_FLUSH_KINDS = new Set<ThreadEventKind>([
  "thought_chunk",
  "message_chunk",
  "usage_update",
]);

function assertValidThreadId(threadId: string): void {
  if (!THREAD_ID_RE.test(threadId)) {
    throw new Error(`Invalid threadId: ${threadId}`);
  }
}

export function writeJsonAtomic(filePath: string, data: unknown, mode = 0o600): void {
  fs.mkdirSync(path.dirname(filePath), { recursive: true, mode: 0o700 });
  const tmpPath = `${filePath}.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`;
  const payload = `${JSON.stringify(data, null, 2)}\n`;
  let renamed = false;
  try {
    const fd = fs.openSync(tmpPath, "w", mode);
    try {
      fs.writeSync(fd, payload, 0, "utf8");
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    // Retry rename briefly on Windows EPERM/EBUSY/EACCES transient locks (e.g. antivirus/indexer)
    const maxAttempts = 6;
    for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
      try {
        fs.renameSync(tmpPath, filePath);
        renamed = true;
        return;
      } catch (err) {
        const code = (err as NodeJS.ErrnoException | undefined)?.code;
        if (attempt < maxAttempts && (code === "EPERM" || code === "EBUSY" || code === "EACCES")) {
          const waitUntil = Date.now() + attempt * 15;
          while (Date.now() < waitUntil) {
            // brief synchronous backoff for atomic rename
          }
          continue;
        }
        throw err;
      }
    }
  } finally {
    if (!renamed) {
      try {
        fs.unlinkSync(tmpPath);
      } catch {
        // ignore cleanup failure
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Thread Metadata & Strictly Monotonic Seq Event Journal
// ---------------------------------------------------------------------------

export interface StoredEngineCatalog {
  models: ConfigOptionValue[];
  defaultModelId?: string;
  lastModelId?: string;
  capabilities?: EngineRuntimeCapabilities;
  updatedAt: number;
}

interface StoredThreadRecord {
  summary: ThreadSummary;
  segments: EngineSegment[];
  config?: SessionConfigSnapshot;
  pendingHandoffContext?: string;
  userRenamed?: boolean;
}

interface ThreadsIndexFile {
  version: 1;
  threads: Record<string, StoredThreadRecord>;
  engineCatalogs?: Record<string, StoredEngineCatalog>;
}

export class EventJournal {
  private readonly dataDir: string;
  private readonly indexPath: string;
  private readonly threadsDir: string;
  private readonly records = new Map<string, StoredThreadRecord>();
  private readonly engineCatalogs = new Map<string, StoredEngineCatalog>();
  // Per-thread in-memory seq -> byteOffset index for O(delta) tail reads on reconnect
  private readonly seqOffsets = new Map<string, Map<number, number>>();

  constructor(dataDir: string) {
    this.dataDir = dataDir;
    this.indexPath = path.join(dataDir, "threads.json");
    this.threadsDir = path.join(dataDir, "threads");
    fs.mkdirSync(this.dataDir, { recursive: true, mode: 0o700 });
    fs.mkdirSync(this.threadsDir, { recursive: true, mode: 0o700 });
    this.loadFromDisk();
  }

  private eventsFilePath(threadId: string): string {
    assertValidThreadId(threadId);
    return path.join(this.threadsDir, `${threadId}.events.jsonl`);
  }

  private loadFromDisk(): void {
    if (!fs.existsSync(this.indexPath)) return;
    const raw = fs.readFileSync(this.indexPath, "utf8");
    const parsed = JSON.parse(raw) as ThreadsIndexFile;
    if (!parsed || typeof parsed.threads !== "object") return;

    for (const [threadId, rec] of Object.entries(parsed.threads)) {
      if (!THREAD_ID_RE.test(threadId)) continue;
      // Repair any partial/unterminated trailing JSONL line left by a crash
      // and reconcile latestSeq & updatedAt with the actual JSONL file.
      const tailMeta = this.repairAndReadTailMetadata(threadId);
      if (tailMeta.maxSeq > rec.summary.latestSeq) {
        rec.summary.latestSeq = tailMeta.maxSeq;
      }
      if (tailMeta.lastTs > rec.summary.updatedAt) {
        rec.summary.updatedAt = tailMeta.lastTs;
      }
      if (rec.summary.status === "running" || rec.summary.status === "waiting_permission") {
        rec.summary.status = "idle";
      }
      this.records.set(threadId, rec);
    }

    if (parsed.engineCatalogs && typeof parsed.engineCatalogs === "object") {
      for (const [engineId, rawCat] of Object.entries(parsed.engineCatalogs)) {
        if (!engineId || !rawCat || typeof rawCat !== "object") continue;
        const rawModels = Array.isArray(rawCat.models) ? rawCat.models : [];
        const models: ConfigOptionValue[] = [];
        for (const m of rawModels) {
          if (
            m &&
            typeof m === "object" &&
            typeof m.value === "string" &&
            m.value.length > 0 &&
            typeof m.name === "string"
          ) {
            models.push({
              value: m.value,
              name: m.name,
              ...(typeof m.description === "string" ? { description: m.description } : {}),
            });
          }
          if (models.length >= 256) break;
        }
        let capabilities: EngineRuntimeCapabilities | undefined;
        if (rawCat.capabilities && typeof rawCat.capabilities === "object" && !Array.isArray(rawCat.capabilities)) {
          const rc = rawCat.capabilities as Record<string, unknown>;
          const authMethods = Array.isArray(rc.authMethods)
            ? rc.authMethods
                .filter((a): a is string => typeof a === "string" && a.trim().length > 0)
                .map((a) => a.trim())
                .slice(0, 16)
            : undefined;
          capabilities = {
            ...(typeof rc.supportsImages === "boolean" ? { supportsImages: rc.supportsImages } : {}),
            ...(typeof rc.supportsLoadSession === "boolean"
              ? { supportsLoadSession: rc.supportsLoadSession }
              : {}),
            ...(typeof rc.requiresAuth === "boolean" ? { requiresAuth: rc.requiresAuth } : {}),
            ...(authMethods && authMethods.length > 0 ? { authMethods } : {}),
            ...(typeof rc.probedAt === "number" && Number.isFinite(rc.probedAt) ? { probedAt: rc.probedAt } : {}),
          };
        }
        this.engineCatalogs.set(engineId, {
          models,
          ...(typeof rawCat.defaultModelId === "string" && rawCat.defaultModelId.length > 0
            ? { defaultModelId: rawCat.defaultModelId }
            : {}),
          ...(typeof rawCat.lastModelId === "string" && rawCat.lastModelId.length > 0
            ? { lastModelId: rawCat.lastModelId }
            : {}),
          ...(capabilities ? { capabilities } : {}),
          updatedAt: typeof rawCat.updatedAt === "number" && Number.isFinite(rawCat.updatedAt) ? rawCat.updatedAt : 0,
        });
      }
    }
  }

  private repairAndReadTailMetadata(threadId: string): { maxSeq: number; lastTs: number } {
    const filePath = this.eventsFilePath(threadId);
    if (!fs.existsSync(filePath)) return { maxSeq: 0, lastTs: 0 };
    const stat = fs.statSync(filePath);
    if (stat.size === 0) return { maxSeq: 0, lastTs: 0 };

    // Inspect only the trailing 64 KiB first so startup stays O(1) on healthy large journals.
    const tailBytes = Math.min(stat.size, 64 * 1024);
    const startOffset = stat.size - tailBytes;
    const tailBuf = this.readFileSliceBuffer(filePath, startOffset, tailBytes);
    const inspected = this.inspectTailBuffer(tailBuf, startOffset, startOffset > 0);
    if (inspected.found || startOffset === 0) {
      this.applyTailRepair(filePath, stat.size, inspected);
      return { maxSeq: inspected.maxSeq, lastTs: inspected.lastTs };
    }

    const fullBuf = fs.readFileSync(filePath);
    const fullInspected = this.inspectTailBuffer(fullBuf, 0, false);
    this.applyTailRepair(filePath, fullBuf.length, fullInspected);
    return { maxSeq: fullInspected.maxSeq, lastTs: fullInspected.lastTs };
  }

  private readFileSliceBuffer(filePath: string, offset: number, length: number): Buffer {
    const fd = fs.openSync(filePath, "r");
    try {
      const buf = Buffer.allocUnsafe(length);
      let readTotal = 0;
      while (readTotal < length) {
        const n = fs.readSync(fd, buf, readTotal, length - readTotal, offset + readTotal);
        if (n <= 0) break;
        readTotal += n;
      }
      return buf.subarray(0, readTotal);
    } finally {
      fs.closeSync(fd);
    }
  }

  private readFileSliceUtf8(filePath: string, offset: number, length: number): string {
    return this.readFileSliceBuffer(filePath, offset, length).toString("utf8");
  }

  private inspectTailBuffer(
    buf: Buffer,
    baseOffset: number,
    dropLeadingPartialLine: boolean,
  ): { found: boolean; maxSeq: number; lastTs: number; validEndOffset: number; needsNewline: boolean } {
    let minStart = 0;
    if (dropLeadingPartialLine) {
      const firstNl = buf.indexOf(0x0a);
      minStart = firstNl === -1 ? buf.length : firstNl + 1;
    }

    const segments: Array<{ start: number; contentEnd: number; recordEnd: number; hasNewline: boolean }> = [];
    let pos = minStart;
    while (pos < buf.length) {
      const nl = buf.indexOf(0x0a, pos);
      if (nl === -1) {
        segments.push({ start: pos, contentEnd: buf.length, recordEnd: buf.length, hasNewline: false });
        break;
      }
      segments.push({ start: pos, contentEnd: nl, recordEnd: nl + 1, hasNewline: true });
      pos = nl + 1;
    }

    for (let i = segments.length - 1; i >= 0; i -= 1) {
      const seg = segments[i]!;
      const line = buf.subarray(seg.start, seg.contentEnd).toString("utf8").trim();
      if (!line) continue;
      try {
        const parsed = JSON.parse(line) as Partial<EventRecord>;
        if (typeof parsed.seq === "number" && Number.isFinite(parsed.seq) && parsed.seq > 0) {
          return {
            found: true,
            maxSeq: parsed.seq,
            lastTs: typeof parsed.ts === "number" ? parsed.ts : 0,
            validEndOffset: baseOffset + seg.recordEnd,
            needsNewline: !seg.hasNewline,
          };
        }
      } catch {
        // Ignore truncated/corrupt trailing line after power loss and continue scanning backward
      }
    }

    return {
      found: false,
      maxSeq: 0,
      lastTs: 0,
      validEndOffset: 0,
      needsNewline: false,
    };
  }

  private applyTailRepair(
    filePath: string,
    fileSize: number,
    inspected: { validEndOffset: number; needsNewline: boolean },
  ): void {
    if (inspected.validEndOffset < fileSize) {
      fs.truncateSync(filePath, inspected.validEndOffset);
    }
    if (inspected.needsNewline) {
      fs.appendFileSync(filePath, "\n", { encoding: "utf8", mode: 0o600 });
    }
  }

  flush(): void {
    const out: ThreadsIndexFile = {
      version: 1,
      threads: Object.fromEntries(this.records.entries()),
      ...(this.engineCatalogs.size > 0
        ? { engineCatalogs: Object.fromEntries(this.engineCatalogs.entries()) }
        : {}),
    };
    writeJsonAtomic(this.indexPath, out, 0o600);
  }

  getEngineCatalog(engineId: string): StoredEngineCatalog | undefined {
    const cat = this.engineCatalogs.get(engineId);
    return cat ? structuredClone(cat) : undefined;
  }

  upsertEngineModels(
    engineId: string,
    models: ConfigOptionValue[],
    defaultModelId?: string,
    options: { preserveRicherList?: boolean } = {},
  ): boolean {
    if (!engineId) return false;
    const cleaned: ConfigOptionValue[] = [];
    const seen = new Set<string>();
    for (const m of models) {
      const val = typeof m.value === "string" ? m.value.trim() : "";
      if (!val || seen.has(val)) continue;
      seen.add(val);
      cleaned.push({
        value: val,
        name: typeof m.name === "string" && m.name.trim().length > 0 ? m.name.trim() : val,
        ...(typeof m.description === "string" && m.description.trim().length > 0
          ? { description: m.description.trim() }
          : {}),
      });
      if (cleaned.length >= 256) break;
    }
    const cleanDefault =
      typeof defaultModelId === "string" && defaultModelId.trim().length > 0 ? defaultModelId.trim() : undefined;
    if (cleaned.length === 0 && !cleanDefault) return false;

    const existing = this.engineCatalogs.get(engineId);
    let nextModels: ConfigOptionValue[];
    if (cleaned.length === 0) {
      nextModels = existing?.models ?? [];
    } else if (
      options.preserveRicherList &&
      existing &&
      existing.models.length > 1 &&
      cleaned.length === 1
    ) {
      // Mid-session partial updates can collapse a model option to `[current]`.
      // Merge the single item into the richer catalog instead of shrinking it.
      const single = cleaned[0]!;
      const idx = existing.models.findIndex((m) => m.value === single.value);
      if (idx >= 0) {
        nextModels = existing.models.map((m, i) => (i === idx ? { ...m, ...single } : m));
      } else {
        nextModels = [...existing.models, single].slice(0, 256);
      }
    } else {
      nextModels = cleaned;
    }
    const nextDefault = cleanDefault ?? existing?.defaultModelId;
    const sameModels =
      existing !== undefined &&
      existing.models.length === nextModels.length &&
      existing.models.every(
        (m, idx) =>
          m.value === nextModels[idx]!.value &&
          m.name === nextModels[idx]!.name &&
          m.description === nextModels[idx]!.description,
      );
    const sameDefault = existing?.defaultModelId === nextDefault;
    if (existing && sameModels && sameDefault && existing.updatedAt > 0) {
      return false;
    }

    this.engineCatalogs.set(engineId, {
      models: nextModels,
      ...(nextDefault ? { defaultModelId: nextDefault } : {}),
      ...(existing?.lastModelId ? { lastModelId: existing.lastModelId } : {}),
      ...(existing?.capabilities ? { capabilities: structuredClone(existing.capabilities) } : {}),
      updatedAt: Date.now(),
    });
    this.flush();
    return true;
  }

  upsertEngineCapabilities(engineId: string, incoming: EngineRuntimeCapabilities): boolean {
    if (!engineId) return false;
    const existing = this.engineCatalogs.get(engineId);
    const prev = existing?.capabilities;
    const cleanAuthMethods = incoming.authMethods
      ?.map((s) => s.trim())
      .filter((s) => s.length > 0)
      .slice(0, 16);
    const next: EngineRuntimeCapabilities = {
      ...(incoming.supportsImages !== undefined
        ? { supportsImages: incoming.supportsImages }
        : prev?.supportsImages !== undefined
          ? { supportsImages: prev.supportsImages }
          : {}),
      ...(incoming.supportsLoadSession !== undefined
        ? { supportsLoadSession: incoming.supportsLoadSession }
        : prev?.supportsLoadSession !== undefined
          ? { supportsLoadSession: prev.supportsLoadSession }
          : {}),
      ...(incoming.requiresAuth !== undefined
        ? { requiresAuth: incoming.requiresAuth }
        : prev?.requiresAuth !== undefined
          ? { requiresAuth: prev.requiresAuth }
          : {}),
      ...(cleanAuthMethods && cleanAuthMethods.length > 0
        ? { authMethods: cleanAuthMethods }
        : prev?.authMethods && prev.authMethods.length > 0
          ? { authMethods: [...prev.authMethods] }
          : {}),
      probedAt: incoming.probedAt ?? Date.now(),
    };
    const sameAuth =
      (prev?.authMethods?.length ?? 0) === (next.authMethods?.length ?? 0) &&
      (prev?.authMethods ?? []).every((v, i) => v === next.authMethods?.[i]);
    const meaningfulChanged =
      prev?.supportsImages !== next.supportsImages ||
      prev?.supportsLoadSession !== next.supportsLoadSession ||
      prev?.requiresAuth !== next.requiresAuth ||
      !sameAuth;
    this.engineCatalogs.set(engineId, {
      models: existing?.models ? structuredClone(existing.models) : [],
      ...(existing?.defaultModelId ? { defaultModelId: existing.defaultModelId } : {}),
      ...(existing?.lastModelId ? { lastModelId: existing.lastModelId } : {}),
      capabilities: next,
      updatedAt: existing?.updatedAt && existing.updatedAt > 0 ? existing.updatedAt : Date.now(),
    });
    this.flush();
    return meaningfulChanged;
  }

  setEngineLastModel(engineId: string, modelId: string): boolean {
    const cleanModel = modelId.trim();
    if (!engineId || !cleanModel) return false;
    const existing = this.engineCatalogs.get(engineId);
    if (existing?.lastModelId === cleanModel) return false;
    this.engineCatalogs.set(engineId, {
      models: existing?.models ? structuredClone(existing.models) : [],
      ...(existing?.defaultModelId ? { defaultModelId: existing.defaultModelId } : {}),
      ...(existing?.capabilities ? { capabilities: structuredClone(existing.capabilities) } : {}),
      lastModelId: cleanModel,
      updatedAt: existing?.updatedAt && existing.updatedAt > 0 ? existing.updatedAt : Date.now(),
    });
    this.flush();
    return true;
  }

  createThread(
    summary: ThreadSummary,
    initialSegment: EngineSegment,
    initialConfig?: SessionConfigSnapshot,
  ): void {
    assertValidThreadId(summary.threadId);
    this.records.set(summary.threadId, {
      summary: { ...summary },
      segments: [{ ...initialSegment }],
      ...(initialConfig ? { config: structuredClone(initialConfig) } : {}),
    });
    this.flush();
  }

  getThread(threadId: string): ThreadSummary | undefined {
    const rec = this.records.get(threadId);
    return rec ? { ...rec.summary } : undefined;
  }

  getSegments(threadId: string): EngineSegment[] {
    const rec = this.records.get(threadId);
    return rec ? rec.segments.map((s) => ({ ...s })) : [];
  }

  getConfig(threadId: string): SessionConfigSnapshot {
    const rec = this.records.get(threadId);
    if (!rec?.config) {
      return { configOptions: [], availableCommands: [] };
    }
    return structuredClone(rec.config);
  }

  updateConfig(threadId: string, config: SessionConfigSnapshot): void {
    const rec = this.records.get(threadId);
    if (!rec) return;
    rec.config = structuredClone(config);
    this.flush();
  }

  getPendingHandoffContext(threadId: string): string | undefined {
    const rec = this.records.get(threadId);
    return rec?.pendingHandoffContext;
  }

  setPendingHandoffContext(threadId: string, contextText: string | undefined): void {
    const rec = this.records.get(threadId);
    if (!rec) return;
    if (contextText && contextText.length > 0) {
      rec.pendingHandoffContext = contextText;
    } else {
      delete rec.pendingHandoffContext;
    }
    this.flush();
  }

  isUserRenamed(threadId: string): boolean {
    return this.records.get(threadId)?.userRenamed === true;
  }

  setUserRenamed(threadId: string, renamed: boolean): void {
    const rec = this.records.get(threadId);
    if (!rec) return;
    if (renamed) {
      rec.userRenamed = true;
    } else {
      delete rec.userRenamed;
    }
    this.flush();
  }

  deleteThread(threadId: string): boolean {
    assertValidThreadId(threadId);
    const existed = this.records.delete(threadId);
    this.seqOffsets.delete(threadId);
    if (!existed) return false;
    this.flush();
    const filePath = this.eventsFilePath(threadId);
    try {
      fs.rmSync(filePath, { force: true });
    } catch {
      // Ignore best-effort JSONL file removal failure on transient FS locks
    }
    return true;
  }

  addSegment(threadId: string, segment: EngineSegment): ThreadSummary {
    const rec = this.records.get(threadId);
    if (!rec) throw new Error(`Thread not found: ${threadId}`);
    const now = Date.now();
    const prev = rec.segments[rec.segments.length - 1];
    if (prev && !prev.endedAt) {
      prev.endedAt = now;
    }
    rec.segments.push({ ...segment });
    rec.summary.activeSegmentId = segment.segmentId;
    rec.summary.activeEngineId = segment.engineId;
    rec.summary.updatedAt = now;
    this.flush();
    return { ...rec.summary };
  }

  listThreads(): ThreadSummary[] {
    return Array.from(this.records.values())
      .map((r) => ({ ...r.summary }))
      .sort((a, b) => b.updatedAt - a.updatedAt);
  }

  updateThread(threadId: string, patch: Partial<Omit<ThreadSummary, "threadId" | "latestSeq">>): ThreadSummary {
    const rec = this.records.get(threadId);
    if (!rec) throw new Error(`Thread not found: ${threadId}`);
    rec.summary = {
      ...rec.summary,
      ...patch,
      updatedAt: Date.now(),
    };
    this.flush();
    return { ...rec.summary };
  }

  updateActiveSegment(threadId: string, segmentId: string, patch: Partial<EngineSegment>): void {
    const rec = this.records.get(threadId);
    if (!rec) return;
    const seg = rec.segments.find((s) => s.segmentId === segmentId);
    if (!seg) return;
    Object.assign(seg, patch);
    this.flush();
  }

  appendEvent(
    threadId: string,
    segmentId: string,
    kind: ThreadEventKind,
    payload: Record<string, unknown>,
  ): EventRecord {
    const rec = this.records.get(threadId);
    if (!rec) throw new Error(`Thread not found: ${threadId}`);

    const nextSeq = rec.summary.latestSeq + 1;
    const event: EventRecord = {
      seq: nextSeq,
      ts: Date.now(),
      threadId,
      segmentId,
      kind,
      payload,
    };

    const filePath = this.eventsFilePath(threadId);
    const encodedLine = `${JSON.stringify(event)}\n`;
    const byteOffset = fs.existsSync(filePath) ? fs.statSync(filePath).size : 0;
    fs.appendFileSync(filePath, encodedLine, { encoding: "utf8", mode: 0o600 });
    let offsetMap = this.seqOffsets.get(threadId);
    if (!offsetMap) {
      offsetMap = new Map();
      this.seqOffsets.set(threadId, offsetMap);
    }
    offsetMap.set(nextSeq, byteOffset);
    if (offsetMap.size > 4096) {
      const firstKey = offsetMap.keys().next().value;
      if (firstKey !== undefined) offsetMap.delete(firstKey);
    }

    rec.summary.latestSeq = nextSeq;
    rec.summary.updatedAt = event.ts;
    // Skip expensive full threads.json rewrites on high-frequency streaming deltas;
    // loadFromDisk() reconciles latestSeq from the append-only JSONL log on restart.
    if (!STREAMING_NO_INDEX_FLUSH_KINDS.has(kind)) {
      this.flush();
    }

    return event;
  }

  readEventsAfter(threadId: string, afterSeq: number): EventRecord[] {
    const filePath = this.eventsFilePath(threadId);
    if (!fs.existsSync(filePath)) return [];
    const rec = this.records.get(threadId);
    if (rec && afterSeq >= rec.summary.latestSeq) {
      return [];
    }

    let content: string;
    const offsetMap = this.seqOffsets.get(threadId);
    const knownStartOffset = afterSeq > 0 ? offsetMap?.get(afterSeq + 1) : 0;
    if (knownStartOffset !== undefined && knownStartOffset > 0) {
      const size = fs.statSync(filePath).size;
      if (knownStartOffset >= size) return [];
      content = this.readFileSliceUtf8(filePath, knownStartOffset, size - knownStartOffset);
    } else {
      content = fs.readFileSync(filePath, "utf8");
    }

    const result: EventRecord[] = [];
    for (const rawLine of content.split("\n")) {
      const line = rawLine.trim();
      if (!line) continue;
      try {
        const parsed = JSON.parse(line) as EventRecord;
        if (typeof parsed.seq === "number" && parsed.seq > afterSeq) {
          result.push(parsed);
        }
      } catch {
        // Ignore truncated trailing line after power loss
      }
    }
    return result;
  }

  readEventPageBefore(
    threadId: string,
    beforeSeq: number,
    maxBytes: number,
    afterSeq = 0,
  ): { events: EventRecord[]; hasOlder: boolean } {
    const filePath = this.eventsFilePath(threadId);
    if (!fs.existsSync(filePath) || beforeSeq <= 1 || afterSeq >= beforeSeq) {
      return { events: [], hasOlder: false };
    }
    const record = this.records.get(threadId);
    if (record && afterSeq >= record.summary.latestSeq) return { events: [], hasOlder: false };
    let offsetMap = this.seqOffsets.get(threadId);
    if (!offsetMap) {
      offsetMap = new Map();
      this.seqOffsets.set(threadId, offsetMap);
    }
    const indexedOffsets = offsetMap;
    const knownEndOffset = indexedOffsets.get(beforeSeq);
    let endOffset = knownEndOffset ?? fs.statSync(filePath).size;
    const byteBudget = Math.max(64 * 1024, maxBytes);
    const selectedReversed: EventRecord[] = [];
    let usedBytes = 0;
    let hasOlder = false;
    let reachedAfterSeq = false;
    let remainder: Buffer = Buffer.alloc(0);

    const consumeLine = (rawLine: Buffer, absoluteStart: number): boolean => {
      const line = rawLine.toString("utf8").trim();
      if (!line) return true;
      try {
        const parsed = JSON.parse(line) as EventRecord;
        if (typeof parsed.seq !== "number") return true;
        indexedOffsets.set(parsed.seq, absoluteStart);
        if (indexedOffsets.size > 4096) {
          const firstKey = indexedOffsets.keys().next().value;
          if (firstKey !== undefined) indexedOffsets.delete(firstKey);
        }
        if (parsed.seq >= beforeSeq) return true;
        if (parsed.seq <= afterSeq) {
          reachedAfterSeq = true;
          return false;
        }
        const bytes = rawLine.length + 1;
        if (selectedReversed.length > 0 && usedBytes + bytes > byteBudget) {
          hasOlder = true;
          return false;
        }
        selectedReversed.push(parsed);
        usedBytes += bytes;
        return true;
      } catch {
        return true;
      }
    };

    while (endOffset > 0 && !hasOlder && !reachedAfterSeq) {
      const startOffset = Math.max(0, endOffset - 256 * 1024);
      const chunk = this.readFileSliceBuffer(filePath, startOffset, endOffset - startOffset);
      const buf = remainder.length > 0 ? Buffer.concat([chunk, remainder]) : chunk;
      let lineEnd = buf.length;
      for (let i = buf.length - 1; i >= 0; i -= 1) {
        if (buf[i] !== 0x0a) continue;
        if (!consumeLine(buf.subarray(i + 1, lineEnd), startOffset + i + 1)) break;
        lineEnd = i;
      }
      remainder = buf.subarray(0, lineEnd);
      endOffset = startOffset;
    }
    if (!hasOlder && !reachedAfterSeq && endOffset === 0 && remainder.length > 0) {
      consumeLine(remainder, 0);
    }
    selectedReversed.reverse();
    return { events: selectedReversed, hasOlder };
  }

  /**
   * Reads a bounded trailing byte window of the JSONL event log so handoff
   * context generation stays O(1) in memory/CPU even on very large threads.
   */
  readRecentEvents(threadId: string, maxTailBytes = 256 * 1024): EventRecord[] {
    const filePath = this.eventsFilePath(threadId);
    if (!fs.existsSync(filePath)) return [];
    const size = fs.statSync(filePath).size;
    if (size === 0) return [];
    const offset = Math.max(0, size - maxTailBytes);
    const content = this.readFileSliceUtf8(filePath, offset, size - offset);
    let lines = content.split("\n");
    if (offset > 0) {
      lines = lines.slice(1);
    }
    const result: EventRecord[] = [];
    for (const rawLine of lines) {
      const line = rawLine.trim();
      if (!line) continue;
      try {
        const parsed = JSON.parse(line) as EventRecord;
        if (typeof parsed.seq === "number") {
          result.push(parsed);
        }
      } catch {
        // Ignore truncated/corrupted lines
      }
    }
    return result;
  }
}

// ---------------------------------------------------------------------------
// Daemon Identity & Paired Clients Trust Store
// ---------------------------------------------------------------------------

export interface PairedClientRecord {
  clientId: string;
  clientIdentityPub: string; // canonical base64url(32B Ed25519 pubkey)
  label: string;
  pairedAt: number;
}

interface IdentityStoreFile {
  version: 1;
  daemonId: string;
  daemonName: string;
  identityPublicKey: string; // canonical base64url(32B)
  identityPrivateKey: string; // canonical base64url(32B)
  pairedClients: Record<string, PairedClientRecord>; // keyed by canonical clientIdentityPub
}

export class IdentityAndTrustStore {
  private readonly filePath: string;
  private state: IdentityStoreFile;

  constructor(dataDir: string, defaultDaemonName = "Kiteon Host") {
    fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
    this.filePath = path.join(dataDir, "identity.json");
    if (fs.existsSync(this.filePath)) {
      this.state = JSON.parse(fs.readFileSync(this.filePath, "utf8")) as IdentityStoreFile;
    } else {
      const kp = generateIdentityKeyPair();
      this.state = {
        version: 1,
        daemonId: `daemon_${crypto.randomBytes(8).toString("hex")}`,
        daemonName: defaultDaemonName,
        identityPublicKey: toBase64Url(kp.publicKey),
        identityPrivateKey: toBase64Url(kp.privateKey),
        pairedClients: {},
      };
      this.flush();
    }
  }

  private flush(): void {
    writeJsonAtomic(this.filePath, this.state, 0o600);
  }

  get daemonId(): string {
    return this.state.daemonId;
  }

  get daemonName(): string {
    return this.state.daemonName;
  }

  setDaemonName(nextName: string): string {
    const trimmed = nextName.trim();
    if (!trimmed || trimmed.length > 128 || /[\x00-\x1f\x7f]/.test(trimmed)) {
      throw new Error("daemonName must be a non-empty string <= 128 chars without control characters");
    }
    if (this.state.daemonName !== trimmed) {
      this.state.daemonName = trimmed;
      this.flush();
    }
    return this.state.daemonName;
  }

  get identityPublicKeyBase64Url(): string {
    return this.state.identityPublicKey;
  }

  get identityKeyPair(): RawKeyPair {
    return {
      publicKey: fromBase64Url(this.state.identityPublicKey, KEY_BYTES),
      privateKey: fromBase64Url(this.state.identityPrivateKey, KEY_BYTES),
    };
  }

  getPairedClient(canonicalClientIdentityPub: string): PairedClientRecord | undefined {
    if (!Object.prototype.hasOwnProperty.call(this.state.pairedClients, canonicalClientIdentityPub)) {
      return undefined;
    }
    const rec = this.state.pairedClients[canonicalClientIdentityPub];
    return rec ? { ...rec } : undefined;
  }

  isClientPaired(canonicalClientIdentityPub: string): boolean {
    return this.getPairedClient(canonicalClientIdentityPub) !== undefined;
  }

  registerPairedClient(record: PairedClientRecord): void {
    // Canonicalize key before storing
    const canonicalPub = toBase64Url(fromBase64Url(record.clientIdentityPub, KEY_BYTES));
    this.state.pairedClients[canonicalPub] = {
      ...record,
      clientIdentityPub: canonicalPub,
    };
    this.flush();
  }

  listPairedClients(): PairedClientRecord[] {
    return Object.values(this.state.pairedClients).map((c) => ({ ...c }));
  }

  revokePairedClient(canonicalClientIdentityPub: string): boolean {
    if (!this.isClientPaired(canonicalClientIdentityPub)) return false;
    delete this.state.pairedClients[canonicalClientIdentityPub];
    this.flush();
    return true;
  }
}
