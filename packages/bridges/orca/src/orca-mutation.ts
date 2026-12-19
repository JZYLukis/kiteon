import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { writeJsonAtomic } from "@kiteon/daemon";
import { OrcaMutationEnvelope } from "./orca-types.js";

export const ORCA_OPERATION_ID_RE = /^\d{13}-[0-9a-f]{32}$/;

const SENDER_METADATA_KEYS = new Set([
  "from",
  "typedBy",
  "quoted",
  "origin",
  "asker",
  "connectorConversation",
  "leaveEligible",
  "connectorDelivery",
  "connectorClaim",
  "carriedCards",
  "carriedAskers",
  "memorySource",
  "triggeredBy",
  "automationRun",
  "itemOwner",
]);

/**
 * Exact canonical JSON serializer matching Orca's `canonicalize()` (H1 §1.1):
 * - Object keys sorted by JS UTF-16 code unit order (`<` / `>`)
 * - Object properties with value `undefined` are omitted
 * - `null` values are preserved
 * - Array elements with value `undefined` serialize as `null`
 */
export function canonicalizeOrcaValue(value: unknown): string {
  if (value === null || typeof value !== "object") {
    return JSON.stringify(value ?? null);
  }
  if (Array.isArray(value)) {
    return `[${value.map((entry) => canonicalizeOrcaValue(entry)).join(",")}]`;
  }
  const entries = Object.entries(value as Record<string, unknown>)
    .filter(([, entry]) => entry !== undefined)
    .sort(([left], [right]) => (left < right ? -1 : left > right ? 1 : 0));
  return `{${entries
    .map(([key, entry]) => `${JSON.stringify(key)}:${canonicalizeOrcaValue(entry)}`)
    .join(",")}}`;
}

export function computeOrcaPayloadFingerprint(
  method: string,
  sessionId: string,
  fields: Record<string, unknown>,
): string {
  const canonical = canonicalizeOrcaValue({ method, sessionId, fields });
  return crypto.createHash("sha256").update(canonical, "utf8").digest("hex");
}

export function stripOrcaSenderMetadata(body: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(body)) {
    if (!SENDER_METADATA_KEYS.has(k) && v !== undefined) {
      out[k] = v;
    }
  }
  return out;
}

export function generateOrcaOperationId(nowMs = Date.now()): string {
  const ts = String(Math.floor(nowMs)).padStart(13, "0").slice(-13);
  const randHex = crypto.randomBytes(16).toString("hex");
  return `${ts}-${randHex}`;
}

export function buildOrcaMutationEnvelope(
  fingerprintMethod: string,
  sessionId: string,
  fields: Record<string, unknown>,
  options: { clientOperationId?: string; expectedRuntimeFence?: number | null } = {},
): OrcaMutationEnvelope {
  return {
    sessionId,
    clientOperationId: options.clientOperationId ?? generateOrcaOperationId(),
    expectedRuntimeFence:
      options.expectedRuntimeFence === undefined ? null : options.expectedRuntimeFence,
    payloadFingerprint: computeOrcaPayloadFingerprint(fingerprintMethod, sessionId, fields),
  };
}

export function buildCreateWorktreeEnvelope(
  sessionId: string,
  fields: {
    worktree: string;
    agent: string;
    resumeFrom?: unknown;
    forkFrom?: unknown;
    tabId?: string;
    firstMessage?: unknown;
    optionsMode?: unknown;
    options?: Record<string, unknown>;
  },
  clientOperationId?: string,
): OrcaMutationEnvelope {
  // H1 §1.2: worktree create MUST use expectedRuntimeFence: null
  return buildOrcaMutationEnvelope("agentSession.create", sessionId, fields, {
    clientOperationId,
    expectedRuntimeFence: null,
  });
}

export function normalizeOrcaSendText(text: string): string {
  return text.trim().length > 0 ? text.trimEnd() : text;
}

export function buildSendEnvelope(
  sessionId: string,
  body: Record<string, unknown>,
  extras: {
    delivery?: unknown;
    options?: Record<string, unknown>;
    selection?: Record<string, unknown>;
    optionsAgent?: string;
    targetSelection?: Record<string, unknown> | null;
    usageLimitContinuationOfTurnItemId?: string;
    failedTurnContinuationOfTurnItemId?: string;
    usageLimitContinuation?: unknown;
  } = {},
  clientOperationId?: string,
): OrcaMutationEnvelope {
  const fields: Record<string, unknown> = {
    body: stripOrcaSenderMetadata(body),
  };
  if (extras.delivery) fields.delivery = extras.delivery;
  if (extras.options) fields.options = extras.options;
  if (extras.selection !== undefined) fields.selection = extras.selection;
  if (extras.optionsAgent) fields.optionsAgent = extras.optionsAgent;
  if (extras.targetSelection) fields.targetSelection = extras.targetSelection;
  if (extras.usageLimitContinuationOfTurnItemId) {
    fields.usageLimitContinuationOfTurnItemId = extras.usageLimitContinuationOfTurnItemId;
  }
  if (extras.failedTurnContinuationOfTurnItemId) {
    fields.failedTurnContinuationOfTurnItemId = extras.failedTurnContinuationOfTurnItemId;
  }
  if (extras.usageLimitContinuation) {
    fields.usageLimitContinuation = extras.usageLimitContinuation;
  }
  return buildOrcaMutationEnvelope("agentSession.send", sessionId, fields, { clientOperationId });
}

export function buildCancelEnvelope(
  sessionId: string,
  params: {
    turnId?: string;
    scope?: string;
    taskId?: string;
    prompt?: { itemId: string; expectedRevision: number };
  } = {},
  clientOperationId?: string,
): OrcaMutationEnvelope {
  const fields: Record<string, unknown> = {};
  if (params.turnId !== undefined) fields.turnId = params.turnId;
  if (params.scope) fields.scope = params.scope;
  if (params.taskId) fields.taskId = params.taskId;
  if (params.prompt) fields.prompt = params.prompt;
  return buildOrcaMutationEnvelope("agentSession.cancel", sessionId, fields, { clientOperationId });
}

export function buildRespondToApprovalEnvelope(
  sessionId: string,
  params: {
    itemId: string;
    expectedRevision: number;
    optionId: string;
    feedback?: string;
  },
  clientOperationId?: string,
): OrcaMutationEnvelope {
  // H1 §1.2: fingerprint method MUST be 'agentSession.respondTo:approval' (verbatim feedback, no trim)
  const fields: Record<string, unknown> = {
    itemId: params.itemId,
    expectedRevision: params.expectedRevision,
    optionId: params.optionId,
    ...(params.feedback !== undefined ? { feedback: params.feedback } : {}),
  };
  return buildOrcaMutationEnvelope("agentSession.respondTo:approval", sessionId, fields, {
    clientOperationId,
  });
}

export interface OrcaQuestionAnswerInput {
  questionId: string;
  optionIds: string[];
  other?: string;
  attachments?: unknown[];
}

export function buildRespondToQuestionEnvelope(
  sessionId: string,
  params: {
    itemId: string;
    expectedRevision: number;
    optionId?: string;
    answers?: OrcaQuestionAnswerInput[];
  },
  clientOperationId?: string,
): OrcaMutationEnvelope {
  if ((params.optionId !== undefined) === (params.answers !== undefined)) {
    throw new Error("respondToQuestion requires exactly one of optionId or answers");
  }
  // H1 §1.2: fingerprint method MUST be 'agentSession.respondTo:question' (no trim on questionId/other)
  const fields: Record<string, unknown> = {
    itemId: params.itemId,
    expectedRevision: params.expectedRevision,
    ...(params.optionId !== undefined ? { optionId: params.optionId } : {}),
    ...(params.answers !== undefined ? { answers: params.answers } : {}),
  };
  return buildOrcaMutationEnvelope("agentSession.respondTo:question", sessionId, fields, {
    clientOperationId,
  });
}

export function buildSetOptionEnvelope(
  sessionId: string,
  key: string,
  value: string,
  clientOperationId?: string,
): OrcaMutationEnvelope {
  // value is hashed verbatim (no trim)
  return buildOrcaMutationEnvelope("agentSession.setOption", sessionId, { key, value }, { clientOperationId });
}

export function buildSetTargetSelectionEnvelope(
  sessionId: string,
  targetSelection: { agent: string; permissionMode?: string; options?: Record<string, unknown> } | null,
  clientOperationId?: string,
): OrcaMutationEnvelope {
  return buildOrcaMutationEnvelope(
    "agentSession.setTargetSelection",
    sessionId,
    { targetSelection },
    { clientOperationId },
  );
}

export type OrcaOperationStatus = "pending" | "committed" | "unknown";

interface TrackedOperationRecord {
  operationId: string;
  sessionId: string;
  clientMessageId?: string;
  status: OrcaOperationStatus;
  cachedBody?: Record<string, unknown>;
  cachedDelivery?: string;
  updatedAt: number;
}

const MAX_TRACKED_OPERATIONS = 512;
const MAX_CACHED_BODY_BYTES = 1_048_576;

export class OrcaOperationTracker {
  private readonly filePath?: string;
  private readonly records = new Map<string, TrackedOperationRecord>();

  constructor(dataDir?: string) {
    if (dataDir) {
      this.filePath = path.join(dataDir, "orca-operations.json");
      this.load();
    }
  }

  private keyFor(clientMessageId: string, sessionId: string): string {
    return JSON.stringify([sessionId, clientMessageId]);
  }

  private matchesClientMessageId(key: string, record: TrackedOperationRecord, clientMessageId: string): boolean {
    if (record.clientMessageId !== undefined) {
      return record.clientMessageId === clientMessageId;
    }
    // Support legacy keys stored as `${sessionId}:${clientMessageId}`.
    try {
      const parsed = JSON.parse(key) as unknown;
      if (Array.isArray(parsed) && parsed.length === 2 && typeof parsed[1] === "string") {
        return parsed[1] === clientMessageId;
      }
    } catch { /* legacy format */ }
    const prefix = `${record.sessionId}:`;
    return key.startsWith(prefix) && key.slice(prefix.length) === clientMessageId;
  }

  getOrCreateOperationId(clientMessageId: string | undefined, sessionId: string): {
    operationId: string;
    replayedUnknown: boolean;
    cachedBody?: Record<string, unknown>;
    cachedDelivery?: string;
  } {
    if (!clientMessageId) {
      return { operationId: generateOrcaOperationId(), replayedUnknown: false };
    }
    const key = this.keyFor(clientMessageId, sessionId);
    const existing = this.records.get(key);
    if (existing) {
      existing.updatedAt = Date.now();
      // Refresh LRU insertion order.
      this.records.delete(key);
      this.records.set(key, existing);
      return {
        operationId: existing.operationId,
        replayedUnknown: existing.status === "unknown",
        ...(existing.cachedBody ? { cachedBody: existing.cachedBody } : {}),
        ...(existing.cachedDelivery ? { cachedDelivery: existing.cachedDelivery } : {}),
      };
    }
    const operationId = generateOrcaOperationId();
    this.setRecord(key, {
      operationId,
      sessionId,
      clientMessageId,
      status: "pending",
      updatedAt: Date.now(),
    });
    this.persist();
    return { operationId, replayedUnknown: false };
  }

  cacheBody(clientMessageId: string | undefined, sessionId: string, body: Record<string, unknown>, delivery?: string): void {
    if (!clientMessageId) return;
    const key = this.keyFor(clientMessageId, sessionId);
    const entry = this.records.get(key);
    if (!entry) return;
    try {
      if (Buffer.byteLength(JSON.stringify(body), "utf8") > MAX_CACHED_BODY_BYTES) {
        delete entry.cachedBody;
        delete entry.cachedDelivery;
        this.persist();
        return;
      }
    } catch {
      return;
    }
    entry.cachedBody = body;
    if (delivery) entry.cachedDelivery = delivery;
    else delete entry.cachedDelivery;
    entry.updatedAt = Date.now();
    this.records.delete(key);
    this.records.set(key, entry);
    this.persist();
  }

  clearCachedBody(clientMessageId: string | undefined, sessionId: string, discardPending = false): void {
    if (!clientMessageId) return;
    const key = this.keyFor(clientMessageId, sessionId);
    const entry = this.records.get(key);
    if (!entry) return;
    if (discardPending && entry.status === "pending") {
      this.records.delete(key);
    } else {
      delete entry.cachedBody;
      delete entry.cachedDelivery;
      entry.updatedAt = Date.now();
    }
    this.persist();
  }

  markStatus(clientMessageId: string | undefined, status: OrcaOperationStatus, sessionId?: string): void {
    if (!clientMessageId) return;
    const found = sessionId
      ? (() => {
          const k = this.keyFor(clientMessageId, sessionId);
          const v = this.records.get(k);
          return v ? ([k, v] as const) : undefined;
        })()
      : Array.from(this.records.entries()).find(([k, v]) => this.matchesClientMessageId(k, v, clientMessageId));
    if (!found) return;
    const [key, entry] = found;
    entry.status = status;
    if (status === "committed") {
      delete entry.cachedBody;
      delete entry.cachedDelivery;
    }
    entry.updatedAt = Date.now();
    this.records.delete(key);
    this.records.set(key, entry);
    this.persist();
  }

  getStatus(clientMessageId: string, sessionId?: string): OrcaOperationStatus | undefined {
    if (sessionId) return this.records.get(this.keyFor(clientMessageId, sessionId))?.status;
    return Array.from(this.records.entries()).find(([k, v]) =>
      this.matchesClientMessageId(k, v, clientMessageId),
    )?.[1]?.status;
  }

  private setRecord(key: string, value: TrackedOperationRecord): void {
    this.records.delete(key);
    this.records.set(key, value);
    while (this.records.size > MAX_TRACKED_OPERATIONS) {
      const oldest = this.records.keys().next().value;
      if (oldest === undefined) break;
      this.records.delete(oldest);
    }
  }

  private load(): void {
    if (!this.filePath || !fs.existsSync(this.filePath)) return;
    try {
      const raw = JSON.parse(fs.readFileSync(this.filePath, "utf8")) as unknown;
      if (!raw || typeof raw !== "object" || Array.isArray(raw)) return;
      for (const [key, val] of Object.entries(raw as Record<string, unknown>)) {
        if (!val || typeof val !== "object" || Array.isArray(val)) continue;
        const rec = val as Record<string, unknown>;
        if (
          typeof rec.operationId === "string" &&
          ORCA_OPERATION_ID_RE.test(rec.operationId) &&
          typeof rec.sessionId === "string" &&
          (rec.status === "pending" || rec.status === "committed" || rec.status === "unknown")
        ) {
          const cachedBody =
            rec.cachedBody && typeof rec.cachedBody === "object" && !Array.isArray(rec.cachedBody)
              ? (rec.cachedBody as Record<string, unknown>)
              : undefined;
          // Promote interrupted pending records with cachedBody to unknown so crash recovery
          // reuses the exact body and avoids fingerprintMismatch on retry.
          const effectiveStatus: OrcaOperationStatus =
            rec.status === "pending" && cachedBody ? "unknown" : rec.status;
          this.setRecord(key, {
            operationId: rec.operationId,
            sessionId: rec.sessionId,
            ...(typeof rec.clientMessageId === "string" ? { clientMessageId: rec.clientMessageId } : {}),
            status: effectiveStatus,
            ...(cachedBody ? { cachedBody } : {}),
            ...(typeof rec.cachedDelivery === "string" && rec.cachedDelivery ? { cachedDelivery: rec.cachedDelivery } : {}),
            updatedAt: typeof rec.updatedAt === "number" ? rec.updatedAt : Date.now(),
          });
        }
      }
    } catch {
      // ignore corrupt cache file
    }
  }

  private persist(): void {
    if (!this.filePath) return;
    try {
      const obj: Record<string, TrackedOperationRecord> = {};
      for (const [k, v] of this.records.entries()) {
        obj[k] = v;
      }
      writeJsonAtomic(this.filePath, obj, 0o600);
    } catch {
      // non-fatal best-effort persistence
    }
  }
}
