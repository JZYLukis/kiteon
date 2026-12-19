import {
  asNumber,
  asRecord,
  asString,
  DEFAULT_BRIDGE_PERMISSION_OPTIONS,
} from "@kiteon/bridge-sdk";
import {
  ConfigOption,
  DiffContent,
  EventRecord,
  InteractionQuestion,
  PendingPermission,
  PermissionOption,
  SessionConfigSnapshot,
  SlashCommandInfo,
  ThreadEventKind,
} from "@kiteon/protocol";
import {
  OrcaJournalRenderItem,
  OrcaModelOption,
  OrcaSessionOptionsResult,
} from "./orca-types.js";
import {
  convertEditPatchHunksToDiffContents,
  EditPatchPayload,
  parseUnifiedPatchToDiffContents,
} from "./unified-patch-to-diff.js";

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
      parts.push(`[image: ${asString(b.name) ?? asString(b.path) ?? "attachment"}]`);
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
    const kind = asString(rec.kind) ?? "other";
    out.push({ optionId, name, kind });
  }
  return out.length > 0 ? out : [...DEFAULT_BRIDGE_PERMISSION_OPTIONS];
}

function extractQuestions(rawQuestions: unknown): InteractionQuestion[] {
  if (!Array.isArray(rawQuestions)) return [];
  const out: InteractionQuestion[] = [];
  for (const entry of rawQuestions) {
    const q = asRecord(entry);
    if (!q) continue;
    // Preserve raw questionId verbatim (H1 §1.2)
    const id = typeof q.id === "string" ? q.id : typeof q.questionId === "string" ? q.questionId : undefined;
    const question = asString(q.question) ?? asString(q.prompt) ?? asString(q.title) ?? "Question";
    const header = asString(q.header);
    const multiSelect = q.multiSelect === true;
    const allowOther = q.allowOther === true;
    const optsRaw = Array.isArray(q.options) ? q.options : [];
    const options = optsRaw
      .map((o) => asRecord(o))
      .filter((o): o is Record<string, unknown> => Boolean(o))
      .map((o) => ({
        label: asString(o.label) ?? asString(o.name) ?? asString(o.optionId) ?? asString(o.id) ?? "Option",
        ...(asString(o.description) ? { description: asString(o.description) } : {}),
        ...(typeof o.value === "string" ? { value: o.value } : {}),
        ...(typeof o.optionId === "string"
          ? { optionId: o.optionId }
          : typeof o.id === "string"
            ? { optionId: o.id }
            : {}),
      }));
    out.push({
      ...(id !== undefined ? { id } : {}),
      ...(header ? { header } : {}),
      question,
      multiSelect,
      allowOther,
      options,
    });
  }
  return out;
}

export function translateJournalItem(
  item: OrcaJournalRenderItem,
  threadId: string,
  segmentId: string,
  previousTextByItemId: Map<string, string>,
): TranslatedJournalItem {
  const body = item.body;
  const kind = asString(body.kind) ?? "unknown";
  const ts = asNumber(item.observedAt) ?? Date.now();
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
    const delta = fullText.startsWith(prevText) ? fullText.slice(prevText.length) : fullText;
    previousTextByItemId.set(item.itemId, fullText);

    if (role === "user") {
      if (prevText && prevText === fullText) return { events: [] };
      return {
        events: [
          baseEvent("user_message", {
            text: fullText,
            itemId: item.itemId,
            ...(asString(body.clientMessageId) ? { clientMessageId: asString(body.clientMessageId) } : {}),
          }),
        ],
      };
    }
    if (!delta) return { events: [] };
    const eventKind: ThreadEventKind = role === "reasoning" ? "thought_chunk" : "message_chunk";
    return {
      events: [baseEvent(eventKind, { text: delta, itemId: item.itemId })],
    };
  }

  if (kind === "tool-call") {
    const toolCallId = asString(body.toolCallId) ?? item.itemId;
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
    const patch = typeof body.patch === "string" ? body.patch : "";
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
    const status = asString(body.status) ?? "pending";
    if (status === "resolved" || status === "answered" || status === "cancelled" || status === "expired") {
      return {
        events: [
          baseEvent("permission_resolved", {
            requestId,
            outcome: status === "cancelled" || status === "expired" ? "cancelled" : "selected",
            ...(asString(body.selectedOptionId) ? { optionId: asString(body.selectedOptionId) } : {}),
          }),
        ],
        resolvedRequestId: requestId,
      };
    }

    const patchText = typeof body.patch === "string" ? body.patch : "";
    const diffs = patchText
      ? parseUnifiedPatchToDiffContents(patchText, { itemPath: asString(body.path) })
      : [];
    const questions = kind === "question" ? extractQuestions(body.questions) : [];
    const permission: PendingPermission = {
      requestId,
      threadId,
      segmentId,
      toolCallId: asString(body.toolCallId) ?? item.itemId,
      title: asString(body.title) ?? (kind === "question" ? "Question" : "Approval required"),
      interactionType: kind === "question" ? "question" : "permission",
      ...(asString(body.description) ? { description: asString(body.description) } : {}),
      ...(questions.length > 0 ? { questions } : {}),
      ...(diffs.length > 0 ? { diffs } : {}),
      options: extractPermissionOptions(body.options),
      createdAt: ts,
    };
    return {
      events: [baseEvent("permission_request", { ...permission })],
      pendingPermission: permission,
    };
  }

  if (kind === "turn") {
    const state = asString(body.state);
    if (state === "completed" || state === "done" || state === "stopped" || state === "failed") {
      return {
        events: [
          baseEvent("turn_completed", {
            stopReason:
              state === "stopped"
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

  return { events: [] };
}

export function buildSessionConfigSnapshot(
  options: OrcaSessionOptionsResult | null | undefined,
  fallbackModelId?: string,
  catalogModels?: OrcaModelOption[],
): SessionConfigSnapshot {
  const current = options?.current;
  const models = options?.models && options.models.length > 0 ? options.models : (catalogModels ?? []);
  // H2 §3a: use current.model for selector echo (ignore current.reportedModel).
  const currentModelId = current?.model || fallbackModelId || models.find((m) => m.isDefault)?.id;
  const currentModeId = current?.interactionMode ?? "default";

  const configOptions: ConfigOption[] = [];

  if (models.length > 0) {
    configOptions.push({
      id: "model",
      name: "Model",
      category: "model",
      currentValue: currentModelId ?? models[0]!.id,
      options: models.map((m) => ({
        value: m.id,
        name: m.label || m.id,
        ...(m.description ? { description: m.description } : {}),
      })),
    });
  }

  const activeModel = models.find((m) => m.id === currentModelId) ?? models[0];
  const efforts = activeModel?.efforts ?? activeModel?.chatEfforts ?? [];
  if (efforts.length > 0) {
    configOptions.push({
      id: "effort",
      name: "Reasoning Effort",
      category: "thought_level",
      currentValue: current?.effort ?? activeModel?.defaultEffort ?? efforts[0]!.value,
      options: efforts.map((e) => ({
        value: e.value,
        name: e.label || e.value,
        ...(e.description ? { description: e.description } : {}),
      })),
    });
  }

  const permissionModes = ["default", "acceptEdits", "bypassPermissions", "plan", "own"];
  if (current?.permissionMode !== undefined || current?.reportedPermissionMode !== undefined) {
    const reported = current?.reportedPermissionMode;
    configOptions.push({
      id: "permission_mode",
      name: reported ? `Permission (${reported})` : "Permission",
      category: "permission",
      currentValue: current?.permissionMode ?? "default",
      options: permissionModes.map((mode) => ({ value: mode, name: mode })),
    });
  }

  if (activeModel?.supportsFastMode) {
    configOptions.push({
      id: "fast_mode",
      name: "Fast Mode",
      category: "mode",
      currentValue: current?.fastMode ? "on" : "off",
      options: [
        { value: "off", name: "Off" },
        { value: "on", name: "On" },
      ],
    });
  }

  const availableCommands: SlashCommandInfo[] = (options?.conversationCommands ?? []).map((cmd) => ({
    name: cmd.name,
    ...(cmd.description ? { description: cmd.description } : {}),
  }));

  return {
    ...(currentModelId ? { currentModelId } : {}),
    currentModeId,
    configOptions,
    availableCommands,
    ...(options?.contextUsage?.used !== undefined ? { contextUsed: options.contextUsage.used } : {}),
    ...(options?.contextUsage?.limit !== undefined
      ? { contextSize: options.contextUsage.limit }
      : options?.contextUsage?.window !== undefined
        ? { contextSize: options.contextUsage.window }
        : {}),
  };
}
