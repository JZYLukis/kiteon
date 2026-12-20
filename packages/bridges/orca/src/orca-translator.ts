import {
  asNumber,
  asRecord,
  asString,
  DEFAULT_BRIDGE_PERMISSION_OPTIONS,
} from "@kiteon/bridge-sdk";
import {
  DiffContent,
  EventRecord,
  InteractionQuestion,
  InteractionType,
  PendingPermission,
  PermissionOption,
  PermissionResolvedDevice,
  ThreadEventKind,
} from "@kiteon/protocol";
import { buildSessionConfigSnapshot } from "./orca-config-snapshot.js";
import { translateOrcaCardItem } from "./orca-activity-cards.js";
import { classifyOrcaJournalMessage, isInternalOrcaStatusBody } from "./orca-orchestration-filter.js";
import { OrcaJournalRenderItem } from "./orca-types.js";
import {
  convertEditPatchHunksToDiffContents,
  EditPatchPayload,
  parseUnifiedPatchToDiffContents,
} from "./unified-patch-to-diff.js";

export { buildSessionConfigSnapshot };

export const MAX_REPLY_APPEND_BASES = 8;
export const MAX_TEXT_APPEND_BASES = 16;

export function encodeCasRequestId(itemId: string, revision: number): string {
  return `${encodeURIComponent(itemId)}@${Math.max(0, Math.floor(revision))}`;
}

export function decodeCasRequestId(
  requestId: string,
): { itemId: string; expectedRevision: number } | null {
  const idx = requestId.lastIndexOf("@");
  if (idx <= 0 || idx >= requestId.length - 1) return null;
  const rev = Number(requestId.slice(idx + 1));
  if (!Number.isInteger(rev) || rev < 0) return null;
  try {
    const itemId = decodeURIComponent(requestId.slice(0, idx));
    if (!itemId) return null;
    return { itemId, expectedRevision: rev };
  } catch {
    return null;
  }
}

/**
 * Exact `textAppend` / `toolOutputAppend` reader matching Orca H2 §2b.
 * Returns `{ desynced: true }` on any base mismatch so the caller re-subscribes.
 */
export class OrcaTextAppendReader {
  private readonly toolOutputAppend: boolean;
  private readonly maxBases: number;
  private readonly bases = new Map<string, string>();
  private epoch: string | null = null;

  constructor(options: { toolOutputAppend?: boolean } = {}) {
    this.toolOutputAppend = options.toolOutputAppend === true;
    this.maxBases = this.toolOutputAppend ? MAX_TEXT_APPEND_BASES : MAX_REPLY_APPEND_BASES;
  }

  get currentEpoch(): string | null {
    return this.epoch;
  }

  reset(nextEpoch?: string): void {
    this.bases.clear();
    this.epoch = nextEpoch ?? null;
  }

  handleEpoch(nextEpoch: string | undefined): boolean {
    if (!nextEpoch) return false;
    if (this.epoch !== null && this.epoch !== nextEpoch) {
      this.bases.clear();
      this.epoch = nextEpoch;
      return true;
    }
    this.epoch = nextEpoch;
    return false;
  }

  removeItems(itemIds: readonly string[]): void {
    for (const id of itemIds) {
      this.bases.delete(id);
    }
  }

  private growingText(item: OrcaJournalRenderItem): { text: string; completed: boolean } | null {
    if (item.shortened === true) return null;
    const body = item.body;
    const kind = body.kind;
    if (kind === "tool-call") {
      if (!this.toolOutputAppend) return null;
      const output = asRecord(body.output);
      if (!output || typeof output.head !== "string") return null;
      return { text: output.head, completed: body.state !== "running" };
    }
    if (kind === "message") {
      const role = body.role;
      if (role !== "assistant" && role !== "reasoning") return null;
      const blocks = body.blocks;
      if (!Array.isArray(blocks) || blocks.length !== 1) return null;
      const first = asRecord(blocks[0]);
      if (!first || first.type !== "text" || typeof first.text !== "string") return null;
      return { text: first.text, completed: body.completedAt !== undefined };
    }
    return null;
  }

  private withText(item: OrcaJournalRenderItem, nextText: string): OrcaJournalRenderItem {
    const body = { ...item.body };
    if (body.kind === "tool-call") {
      const output = { ...(asRecord(body.output) ?? {}), head: nextText };
      body.output = output;
    } else if (body.kind === "message") {
      const first = { ...(asRecord((body.blocks as unknown[])?.[0]) ?? {}), type: "text", text: nextText };
      body.blocks = [first];
    }
    const { textAppend: _drop, ...rest } = item;
    return { ...rest, body };
  }

  private noteBase(item: OrcaJournalRenderItem): void {
    this.bases.delete(item.itemId);
    const growing = this.growingText(item);
    if (!growing || growing.completed) return;
    this.bases.set(item.itemId, growing.text);
    while (this.bases.size > this.maxBases) {
      const oldest = this.bases.keys().next().value;
      if (oldest === undefined) break;
      this.bases.delete(oldest);
    }
  }

  apply(
    item: OrcaJournalRenderItem,
  ): { ok: true; item: OrcaJournalRenderItem } | { ok: false; desynced: true } {
    if (item.textAppend === undefined) {
      this.noteBase(item);
      return { ok: true, item };
    }
    const append = item.textAppend;
    if (!append || typeof append.from !== "number" || typeof append.text !== "string") {
      return { ok: false, desynced: true };
    }
    const base = this.bases.get(item.itemId);
    const { textAppend: _drop, ...rest } = item;
    const growing = this.growingText(rest);
    if (base === undefined || base.length !== append.from || !growing || growing.text !== "") {
      return { ok: false, desynced: true };
    }
    const rebuilt = this.withText(rest, base + append.text);
    this.noteBase(rebuilt);
    return { ok: true, item: rebuilt };
  }
}

export interface OrcaTranslationContext {
  threadId: string;
  segmentId: string;
  nextSeq: () => number;
  nowMs?: number;
}

export interface TranslatedJournalItem {
  events: Array<Omit<EventRecord, "seq">>;
  pendingPermission?: PendingPermission;
  resolvedRequestId?: string;
  dropped?: true;
}

function extractMessageText(blocks: unknown): string {
  if (!Array.isArray(blocks)) return "";
  const parts: string[] = [];
  for (const raw of blocks) {
    const b = asRecord(raw);
    if (!b) continue;
    if (b.type === "text" && typeof b.text === "string") {
      parts.push(b.text);
    } else if (b.type === "image-ref") {
      parts.push(`[image: ${asString(b.alt) ?? asString(b.name) ?? asString(b.path) ?? asString(b.url) ?? "attachment"}]`);
    }
  }
  return parts.join("\n");
}

function extractPermissionOptions(rawOptions: unknown): PermissionOption[] {
  if (!Array.isArray(rawOptions) || rawOptions.length === 0) {
    return [...DEFAULT_BRIDGE_PERMISSION_OPTIONS];
  }
  const out: PermissionOption[] = [];
  for (const entry of rawOptions) {
    const rec = asRecord(entry);
    if (!rec) continue;
    const optionId = asString(rec.optionId) ?? asString(rec.id);
    if (!optionId) continue;
    const name = asString(rec.label) ?? asString(rec.name) ?? optionId;
    const kind = asString(rec.kind) ?? asString(rec.intent) ?? "other";
    out.push({ optionId, name, kind });
  }
  return out.length > 0 ? out : [...DEFAULT_BRIDGE_PERMISSION_OPTIONS];
}

function extractOneQuestion(q: Record<string, unknown>): InteractionQuestion {
  // Preserve raw questionId verbatim
  const id =
    typeof q.id === "string"
      ? q.id
      : typeof q.questionId === "string"
        ? q.questionId
        : asString(q.freeTextQuestionId);
  const question = asString(q.question) ?? asString(q.prompt) ?? asString(q.title) ?? "Question";
  const header = asString(q.header);
  const multiSelect = q.multiSelect === true;
  const allowOther =
    q.allowOther === true ||
    Boolean(asString(q.freeTextQuestionId)) ||
    Boolean(asRecord(q.freeTextInput));
  const optsRaw = Array.isArray(q.options) ? q.options : [];
  const options = optsRaw
    .map((o) => asRecord(o))
    .filter((o): o is Record<string, unknown> => Boolean(o))
    .map((o) => {
      const optionId =
        typeof o.optionId === "string"
          ? o.optionId
          : typeof o.id === "string"
            ? o.id
            : undefined;
      const value = typeof o.value === "string" ? o.value : optionId;
      return {
        label: asString(o.label) ?? asString(o.name) ?? optionId ?? "Option",
        ...(asString(o.description) ? { description: asString(o.description) } : {}),
        ...(value !== undefined ? { value } : {}),
        ...(optionId !== undefined ? { optionId } : {}),
      };
    });
  return {
    ...(id !== undefined ? { id } : {}),
    ...(header ? { header } : {}),
    question,
    multiSelect,
    allowOther,
    options,
  };
}

function extractQuestions(rawQuestions: unknown, bodyFallback?: Record<string, unknown>): InteractionQuestion[] {
  if (Array.isArray(rawQuestions) && rawQuestions.length > 0) {
    return rawQuestions
      .map((entry) => asRecord(entry))
      .filter((q): q is Record<string, unknown> => Boolean(q))
      .map((q) => extractOneQuestion(q));
  }
  if (
    bodyFallback &&
    (asString(bodyFallback.question) ||
      asString(bodyFallback.freeTextQuestionId) ||
      asRecord(bodyFallback.freeTextInput))
  ) {
    return [extractOneQuestion(bodyFallback)];
  }
  return [];
}

function isOrcaLocalResolver(resolvedBy: string | undefined): boolean {
  if (!resolvedBy) return false;
  const lower = resolvedBy.toLowerCase();
  return lower === "local" || lower.startsWith("local:") || lower.startsWith("desktop");
}

function mapOrcaResolvedByDevice(resolution: Record<string, unknown> | undefined): PermissionResolvedDevice | undefined {
  if (!resolution) return undefined;
  const resolvedBy = asString(resolution.resolvedBy);
  const dev = asRecord(resolution.resolvedByDevice);
  if (dev) {
    const devKind = asString(dev.kind);
    if (devKind === "named") {
      const cleanedName = asString(dev.name)?.replace(/[\x00-\x1f\x7f]/g, "").trim().slice(0, 128);
      return {
        kind: isOrcaLocalResolver(resolvedBy) ? "desktop" : "other",
        ...(cleanedName ? { name: cleanedName } : {}),
      };
    }
    if (devKind === "current") {
      return { kind: "mobile" };
    }
  }
  if (resolvedBy) {
    return { kind: isOrcaLocalResolver(resolvedBy) ? "desktop" : "other" };
  }
  return undefined;
}

function buildResolutionSummaryLabel(params: {
  interactionType: InteractionType;
  outcome: "selected" | "cancelled";
  optionId?: string;
  cancelCause?: string;
  options: PermissionOption[];
}): string {
  if (params.outcome === "cancelled") {
    const cause = (params.cancelCause ?? "").toLowerCase();
    if (cause === "dismissed") return "Dismissed";
    if (cause === "aborted") return "Aborted";
    if (cause === "turnended" || cause === "turn_ended") return "Turn ended";
    if (params.interactionType === "plan") return "Plan dismissed";
    return "Cancelled";
  }
  if (params.optionId) {
    const matched = params.options.find((o) => o.optionId === params.optionId);
    if (matched?.name) return matched.name.slice(0, 240);
    const token = `${matched?.kind ?? ""} ${params.optionId}`.toLowerCase();
    if (token.includes("reject") || token.includes("deny") || token.includes("decline")) {
      return params.interactionType === "plan" ? "Rejected plan" : "Rejected";
    }
  }
  if (params.interactionType === "plan") {
    return "Approved plan";
  }
  return params.interactionType === "question" ? "Answered" : "Resolved";
}

function extractPatchText(rawPatch: unknown): string {
  if (typeof rawPatch === "string") return rawPatch;
  const rec = asRecord(rawPatch);
  return typeof rec?.head === "string" ? rec.head : "";
}

export function normalizeQuestionAnswerValues(
  pending: PendingPermission | undefined,
  rawAnswers: Record<string, string | string[]>,
): Record<string, string | string[]> {
  if (!pending?.questions || pending.questions.length === 0) return rawAnswers;
  const out: Record<string, string | string[]> = {};
  for (const [questionId, val] of Object.entries(rawAnswers)) {
    const q = pending.questions.find((item) => item.id === questionId);
    const mapOne = (v: string): string => {
      if (!q) return v;
      if (q.options.some((o) => o.optionId === v)) return v;
      const byLabel = q.options.find((o) => o.label === v && o.optionId);
      return byLabel?.optionId ?? v;
    };
    out[questionId] = Array.isArray(val) ? val.map(mapOne) : mapOne(val);
  }
  return out;
}

export function buildLocalReceiptMeta(params: {
  pending: PendingPermission | undefined;
  isQuestion: boolean;
  outcome: "selected" | "cancelled";
  optionId?: string;
}): {
  resolutionState: "resolved" | "cancelled";
  resolvedByDevice: PermissionResolvedDevice;
  summaryLabel: string;
  interactionType: InteractionType;
} {
  const interactionType: InteractionType =
    params.pending?.interactionType ?? (params.isQuestion ? "question" : "permission");
  const summaryLabel = buildResolutionSummaryLabel({
    interactionType,
    outcome: params.outcome,
    optionId: params.optionId,
    options: params.pending?.options ?? [],
  });
  return {
    resolutionState: params.outcome === "cancelled" ? "cancelled" : "resolved",
    resolvedByDevice: { kind: "mobile" },
    summaryLabel,
    interactionType,
  };
}

export function translateJournalItem(
  item: OrcaJournalRenderItem,
  threadId: string,
  segmentId: string,
  previousTextByItemId: Map<string, string>,
  options?: { isBotThread?: boolean },
): TranslatedJournalItem {
  const body = item.body;
  const kind = asString(body.kind) ?? "unknown";
  const ts = Math.trunc(asNumber(item.observedAt) ?? Date.now());
  const baseEvent = (eventKind: ThreadEventKind, payload: Record<string, unknown>) => ({
    ts,
    threadId,
    segmentId,
    kind: eventKind,
    payload,
  });

  if (kind === "message") {
    const role = asString(body.role) ?? "assistant";
    const fullText = extractMessageText(body.blocks);
    const prevText = previousTextByItemId.get(item.itemId) ?? "";
    const classification = classifyOrcaJournalMessage(item, fullText, {
      isBotThread: options?.isBotThread === true,
    });
    if (classification.action === "drop") {
      previousTextByItemId.set(item.itemId, fullText);
      if (role !== "user") {
        previousTextByItemId.delete(`display:${item.itemId}`);
      }
      return { events: [], dropped: true };
    }
    if (classification.action === "activity_card") {
      const key = `${item.revision}:${fullText}`;
      if (prevText === key) return { events: [] };
      previousTextByItemId.set(item.itemId, key);
      return {
        events: [baseEvent("activity_card", { ...classification.card })],
      };
    }
    if (classification.action === "tool_call") {
      if (prevText && prevText === fullText) return { events: [] };
      previousTextByItemId.set(item.itemId, fullText);
      return {
        events: [
          baseEvent("tool_call", {
            toolCallId: classification.toolCallId,
            title: classification.title,
            kind: "other",
            status: "completed",
            rawOutput: classification.rawOutput,
          }),
        ],
      };
    }

    const effectiveText =
      classification.action === "user_text" || classification.action === "assistant_text"
        ? classification.text
        : fullText;
    const isUserRole = role === "user";
    const prevEffective = isUserRole
      ? prevText
      : (previousTextByItemId.get(`display:${item.itemId}`) ?? "");
    previousTextByItemId.set(item.itemId, fullText);
    if (!isUserRole) {
      previousTextByItemId.set(`display:${item.itemId}`, effectiveText);
    }

    if (isUserRole) {
      if (prevText && prevText === fullText) return { events: [] };
      return {
        events: [
          baseEvent("user_message", {
            text: effectiveText,
            itemId: item.itemId,
            ...(asString(body.clientMessageId) ? { clientMessageId: asString(body.clientMessageId) } : {}),
          }),
        ],
      };
    }
    if (effectiveText === prevEffective) return { events: [] };
    const delta = effectiveText.startsWith(prevEffective) ? effectiveText.slice(prevEffective.length) : effectiveText;
    if (!delta) return { events: [] };
    const eventKind: ThreadEventKind = role === "reasoning" ? "thought_chunk" : "message_chunk";
    return {
      events: [baseEvent(eventKind, { text: delta, itemId: item.itemId })],
    };
  }

  if (kind === "tool-call") {
    const toolCallId = asString(body.callId) ?? asString(body.toolCallId) ?? item.itemId;
    const title = asString(body.title) ?? asString(body.name) ?? "Tool call";
    const state = asString(body.state) ?? "running";
    const status =
      state === "completed" || state === "succeeded"
        ? "completed"
        : state === "failed" || state === "error"
          ? "failed"
          : "in_progress";
    const output = asRecord(body.output);
    const outputText = typeof output?.head === "string" ? output.head : asString(body.resultText);
    const editPatch = asRecord(body.editPatch) as EditPatchPayload | undefined;
    const diffs: DiffContent[] = editPatch
      ? convertEditPatchHunksToDiffContents(editPatch, asString(body.path) ?? "changes")
      : [];
    const seenBefore = previousTextByItemId.has(`tool:${item.itemId}`);
    previousTextByItemId.set(`tool:${item.itemId}`, status);
    return {
      events: [
        baseEvent(seenBefore ? "tool_call_update" : "tool_call", {
          toolCallId,
          title,
          status,
          ...(asString(body.toolKind) ? { kind: asString(body.toolKind) } : {}),
          ...(outputText !== undefined ? { rawOutput: outputText } : {}),
          ...(asRecord(body.input) ? { rawInput: asRecord(body.input) } : {}),
          ...(diffs.length > 0 ? { diffs } : {}),
          ...(item.agentId ? { agentId: item.agentId } : {}),
          ...(item.parentAgentId ? { parentAgentId: item.parentAgentId } : {}),
        }),
      ],
    };
  }

  if (kind === "diff") {
    const patch = extractPatchText(body.patch);
    const itemPath = asString(body.path);
    const paths = Array.isArray(body.paths)
      ? body.paths.filter((p): p is string => typeof p === "string")
      : undefined;
    const diffs = parseUnifiedPatchToDiffContents(patch, { itemPath, paths });
    if (diffs.length === 0) return { events: [] };
    return {
      events: [
        baseEvent("tool_call_update", {
          toolCallId: `diff:${item.itemId}`,
          title: itemPath ?? paths?.[0] ?? "File changes",
          kind: "edit",
          status: "completed",
          diffs,
        }),
      ],
    };
  }

  if (kind === "approval" || kind === "question") {
    const requestId = encodeCasRequestId(item.itemId, item.revision);
    const subjectRec = asRecord(body.subject);
    const interactionType: InteractionType =
      kind === "question" ? "question" : subjectRec?.kind === "plan" ? "plan" : "permission";
    const options = extractPermissionOptions(body.options);
    const resolution = asRecord(body.resolution) ?? undefined;
    const resolutionStateRaw = asString(resolution?.state);
    const legacyStatus = asString(body.status) ?? "pending";
    const isResolved =
      resolutionStateRaw === "resolved" ||
      resolutionStateRaw === "cancelled" ||
      legacyStatus === "resolved" ||
      legacyStatus === "answered" ||
      legacyStatus === "cancelled" ||
      legacyStatus === "expired";
    if (isResolved) {
      const outcome: "selected" | "cancelled" =
        resolutionStateRaw === "cancelled" || legacyStatus === "cancelled" || legacyStatus === "expired"
          ? "cancelled"
          : "selected";
      const selectedOptionId = asString(resolution?.selectedOptionId) ?? asString(body.selectedOptionId);
      const cancelCause = asString(resolution?.cancelCause);
      const resolvedByDevice = mapOrcaResolvedByDevice(resolution);
      const summaryLabel = buildResolutionSummaryLabel({
        interactionType,
        outcome,
        optionId: selectedOptionId,
        cancelCause,
        options,
      });
      return {
        events: [
          baseEvent("permission_resolved", {
            requestId,
            outcome,
            ...(selectedOptionId ? { optionId: selectedOptionId } : {}),
            resolutionState: outcome === "cancelled" ? "cancelled" : "resolved",
            ...(resolvedByDevice ? { resolvedByDevice } : {}),
            summaryLabel,
            interactionType,
          }),
        ],
        resolvedRequestId: requestId,
      };
    }

    const patchText = extractPatchText(body.patch);
    const diffs = patchText
      ? parseUnifiedPatchToDiffContents(patchText, { itemPath: asString(body.path) })
      : [];
    const questions = kind === "question" ? extractQuestions(body.questions, body) : [];
    const permission: PendingPermission = {
      requestId,
      threadId,
      segmentId,
      toolCallId: asString(body.callId) ?? asString(body.toolCallId) ?? item.itemId,
      title:
        asString(body.title) ??
        (interactionType === "question"
          ? (asString(body.question) ?? "Question")
          : interactionType === "plan"
            ? "Plan review"
            : "Approval required"),
      interactionType,
      ...(asString(body.description) ? { description: asString(body.description) } : {}),
      ...(questions.length > 0 ? { questions } : {}),
      ...(diffs.length > 0 ? { diffs } : {}),
      options,
      createdAt: ts,
    };
    return {
      events: [baseEvent("permission_request", { ...permission })],
      pendingPermission: permission,
    };
  }

  if (kind === "turn") {
    const state = asString(body.state);
    if (
      state === "completed" ||
      state === "done" ||
      state === "stopped" ||
      state === "interrupted" ||
      state === "unverifiable" ||
      state === "failed"
    ) {
      return {
        events: [
          baseEvent("turn_completed", {
            stopReason:
              state === "stopped" || state === "interrupted"
                ? "cancelled"
                : state === "failed"
                  ? "error"
                  : "end_turn",
            turnItemId: item.itemId,
          }),
        ],
      };
    }
    return { events: [] };
  }

  if (kind === "status") {
    if (isInternalOrcaStatusBody(body)) return { events: [] };
    const message = asString(body.message) ?? asString(body.text);
    if (!message) return { events: [] };
    return { events: [baseEvent("session_info", { message })] };
  }

  if (kind === "error") {
    return {
      events: [
        baseEvent("error", {
          message: asString(body.message) ?? "Agent session error",
          code: asString(body.code) ?? "agent_error",
        }),
      ],
    };
  }

  const card = translateOrcaCardItem(item, ts);
  if (card === "drop") return { events: [], dropped: true };
  if (card !== null) {
    const prevCardRev = previousTextByItemId.get(`card:${item.itemId}`);
    const nextCardRev = String(item.revision);
    if (prevCardRev === nextCardRev) return { events: [] };
    previousTextByItemId.set(`card:${item.itemId}`, nextCardRev);
    return { events: [baseEvent("activity_card", { ...card })] };
  }

  return { events: [] };
}
