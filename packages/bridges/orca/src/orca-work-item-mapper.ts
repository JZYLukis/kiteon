import { asRecord, asString, createBridgeError } from "@kiteon/bridge-sdk";
import {
  WORK_ITEM_CHANGED_ERROR_CODE,
  type WorkItemActor,
  type WorkItemAttachmentRef,
  type WorkItemCapabilities,
  type WorkItemDecisionOption,
  type WorkItemDecisionPrompt,
  type WorkItemDecisionQuestion,
  type WorkItemDetail,
  type WorkItemEvent,
  type WorkItemEventKind,
  type WorkItemLink,
  type WorkItemStatus,
  type WorkItemSummary,
} from "@kiteon/protocol";

const IMAGE_EXT_RE = /\.(png|jpe?g|webp|gif|bmp|avif|svg)$/i;
const ATTACHMENTS_DIR_NAME = "agent-session-attachments";
const ATTACHMENT_STORE_PATH_RE = new RegExp(
  `(?:^|[\\\\/])${ATTACHMENTS_DIR_NAME}[\\\\/][0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}[\\\\/][^\\\\/]+$`,
  "i",
);
const ABSOLUTE_PATH_RE = /^(?:\/|[a-z]:[\\/]|\\\\)/i;
const AT_TOKEN_RE = /@"(?:\\"|[^"])*"|@'[^']*'|@[^\s]+/g;

export function toIntTimestamp(raw: unknown, fallback = 0): number {
  return typeof raw === "number" && Number.isFinite(raw) ? Math.trunc(raw) : fallback;
}

function toOptionalIntTimestamp(raw: unknown): number | undefined {
  return typeof raw === "number" && Number.isFinite(raw) ? Math.trunc(raw) : undefined;
}

export function isChatAttachmentStorePath(filePath: string): boolean {
  if (!ABSOLUTE_PATH_RE.test(filePath) || !ATTACHMENT_STORE_PATH_RE.test(filePath)) return false;
  const base = filePath.split(/[\\/]/).at(-1);
  return base !== undefined && base.length > 0 && base !== ".upload.part";
}

function inferAttachmentKind(filePath: string): "text" | "image" {
  return IMAGE_EXT_RE.test(filePath) ? "image" : "text";
}

function inferAttachmentMimeType(filePath: string): string | undefined {
  const lower = filePath.toLowerCase();
  if (lower.endsWith(".png")) return "image/png";
  if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
  if (lower.endsWith(".webp")) return "image/webp";
  if (lower.endsWith(".gif")) return "image/gif";
  if (lower.endsWith(".svg")) return "image/svg+xml";
  if (lower.endsWith(".md") || lower.endsWith(".markdown")) return "text/markdown";
  if (lower.endsWith(".json")) return "application/json";
  if (lower.endsWith(".txt") || lower.endsWith(".log")) return "text/plain";
  return undefined;
}

export function extractCommentAttachments(text: string): {
  cleanText: string;
  attachments: WorkItemAttachmentRef[];
} {
  if (!text.includes("@")) {
    return { cleanText: text, attachments: [] };
  }
  const seen = new Set<string>();
  const attachments: WorkItemAttachmentRef[] = [];
  const pieces: string[] = [];
  let cursor = 0;

  for (const match of text.matchAll(AT_TOKEN_RE)) {
    const token = match[0];
    const start = match.index ?? 0;
    if (token.length > 4096) continue;
    const quoted = token[1] === '"' || token[1] === "'";
    const rawPath = quoted
      ? token[1] === '"'
        ? token.slice(2, -1).replace(/\\"/g, '"')
        : token.slice(2, -1)
      : token.slice(1);
    if (rawPath.length > 4096 || !isChatAttachmentStorePath(rawPath)) continue;
    if (start > cursor) pieces.push(text.slice(cursor, start));
    cursor = start + token.length;
    if (!seen.has(rawPath)) {
      seen.add(rawPath);
      const name = rawPath.split(/[\\/]/).at(-1) ?? rawPath;
      const mimeType = inferAttachmentMimeType(rawPath);
      attachments.push({
        ref: rawPath,
        name,
        kind: inferAttachmentKind(rawPath),
        ...(mimeType ? { mimeType } : {}),
      });
    }
  }
  if (attachments.length === 0) {
    return { cleanText: text, attachments: [] };
  }
  if (cursor < text.length) pieces.push(text.slice(cursor));
  const cleanText = pieces
    .join("")
    .replace(/[ \t]+\n/g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
  return { cleanText, attachments };
}

export function mapOrcaBotItemStatus(raw: unknown): WorkItemStatus {
  switch (raw) {
    case "needs_you":
      return "needs_attention";
    case "working":
      return "in_progress";
    case "waiting":
      return "waiting";
    case "planned":
      return "planned";
    case "done":
      return "done";
    case "canceled":
      return "canceled";
    default:
      return "in_progress";
  }
}

function mapEventKind(raw: unknown): WorkItemEventKind | null {
  switch (raw) {
    case "made":
      return "created";
    case "edited":
      return "edited";
    case "status":
      return "status_changed";
    case "commented":
      return "commented";
    case "linked":
      return "linked";
    case "reassigned":
      return "reassigned";
    case "snoozed":
      return "snoozed";
    case "unsnoozed":
      return "unsnoozed";
    case "wait_ended":
      return "wait_ended";
    default:
      return null;
  }
}

function mapActor(raw: unknown): WorkItemActor {
  const rec = asRecord(raw);
  if (!rec) return { kind: "system" };
  if (rec.kind === "bot") {
    const id = asString(rec.botId);
    return { kind: "agent", ...(id ? { id } : {}) };
  }
  if (rec.kind === "owner") {
    const person = asRecord(rec.person);
    const id = asString(person?.accountId);
    const name = asString(person?.name);
    return { kind: "owner", ...(id ? { id } : {}), ...(name ? { name } : {}) };
  }
  return { kind: "system", ...(asString(rec.why) ? { name: asString(rec.why) } : {}) };
}

export function buildWorkItemCapabilities(hostCapabilities: readonly string[]): WorkItemCapabilities {
  return {
    canReplyToPrompt: hostCapabilities.includes("bots.item-comment-question-id.v1"),
    supportsRequestId: hostCapabilities.includes("bots.item-comment-request-id.v1"),
    supportsPlainComment: hostCapabilities.includes("bots.item-comment-plain.v1"),
    supportsSkippedQuestions: hostCapabilities.includes("bots.item-comment-skipped.v1"),
    supportsWaitingStatus: hostCapabilities.includes("bots.item-waiting.v1"),
    supportsReadAttachments: true,
  };
}

export function mapBotItemDecisionsToQuestions(rawDecisions: unknown): WorkItemDecisionQuestion[] {
  if (!Array.isArray(rawDecisions)) return [];
  const questions: WorkItemDecisionQuestion[] = [];
  for (const dRaw of rawDecisions.slice(0, 5)) {
    const dRec = asRecord(dRaw);
    const prompt = asString(dRec?.question)?.trim() ?? asString(dRec?.prompt)?.trim();
    if (!dRec || !prompt) continue;
    const rawOpts = Array.isArray(dRec.replies)
      ? dRec.replies
      : Array.isArray(dRec.options)
        ? dRec.options
        : [];
    const options: WorkItemDecisionOption[] = [];
    for (let i = 0; i < Math.min(rawOpts.length, 8); i += 1) {
      const oRec = asRecord(rawOpts[i]);
      const label = asString(oRec?.label)?.trim();
      if (!label) continue;
      const detail = asString(oRec?.detail)?.trim();
      options.push({
        label,
        ...(detail ? { detail } : {}),
        ...(oRec?.recommended === true ? { recommended: true } : {}),
      });
    }
    questions.push({
      prompt,
      options,
      ...(dRec.multi === true ? { multi: true } : {}),
    });
  }
  return questions;
}

export function mapOrcaBotItemAsk(
  rawAsk: unknown,
  promptId: string,
  createdAt: number,
  fallbackText?: string,
): WorkItemDecisionPrompt | undefined {
  const rec = asRecord(rawAsk);
  if (!rec || !Array.isArray(rec.questions) || rec.questions.length === 0) return undefined;
  const questions: WorkItemDecisionQuestion[] = [];
  for (const qRaw of rec.questions.slice(0, 5)) {
    const qRec = asRecord(qRaw);
    const prompt = asString(qRec?.prompt)?.trim();
    if (!qRec || !prompt) continue;
    const rawOpts = Array.isArray(qRec.options) ? qRec.options : [];
    const recIdx =
      typeof qRec.recommended === "number" &&
      Number.isInteger(qRec.recommended) &&
      qRec.recommended >= 0
        ? qRec.recommended
        : undefined;
    const options: WorkItemDecisionOption[] = [];
    for (let i = 0; i < Math.min(rawOpts.length, 8); i += 1) {
      const oRec = asRecord(rawOpts[i]);
      const label = asString(oRec?.label)?.trim();
      if (!label) continue;
      const detail = asString(oRec?.detail)?.trim();
      options.push({
        label,
        ...(detail ? { detail } : {}),
        ...(recIdx === i ? { recommended: true } : {}),
      });
    }
    questions.push({
      prompt,
      options,
      ...(qRec.multi === true ? { multi: true } : {}),
    });
  }
  if (questions.length === 0) return undefined;
  const context = asString(rec.context)?.trim();
  return {
    promptId,
    ...(context ? { context } : {}),
    questions,
    ...(fallbackText ? { fallbackText } : {}),
    createdAt: toIntTimestamp(createdAt),
  };
}

export function mapOrcaBotItemLink(
  raw: unknown,
  resolveThreadId?: (dispatchRef: string) => string | undefined,
): WorkItemLink | null {
  const rec = asRecord(raw);
  const kind = asString(rec?.kind);
  const ref = asString(rec?.ref);
  if (!rec || !kind || !ref) return null;
  if (kind === "dispatch") {
    const latest = asString(rec.latest);
    const report = asRecord(rec.report);
    const subtitle = asString(report?.subject) || asString(rec.agent) || asString(rec.reason);
    const resolvedThreadId = resolveThreadId?.(latest ?? ref) ?? resolveThreadId?.(ref);
    return {
      kind: "worker",
      ref: latest ?? ref,
      ...(asString(rec.title) ? { title: asString(rec.title) } : {}),
      ...(asString(rec.state) ? { status: asString(rec.state) } : {}),
      ...(subtitle ? { subtitle } : {}),
      ...(resolvedThreadId ? { threadId: resolvedThreadId } : {}),
    };
  }
  if (kind === "pr") {
    const pr = asRecord(rec.pr);
    const url = pr?.shown === true ? asString(pr.url) : undefined;
    const title = pr?.shown === true ? asString(pr.title) : undefined;
    const state = pr?.shown === true ? asString(pr.state) : undefined;
    const checks = pr?.shown === true ? asString(pr.checks) : undefined;
    return {
      kind: "pr",
      ref,
      ...(title ? { title } : {}),
      ...(state ? { status: state } : {}),
      ...(checks ? { subtitle: checks } : {}),
      ...(url ? { url } : {}),
    };
  }
  if (kind === "url") {
    const issue = asRecord(rec.issue);
    return {
      kind: "url",
      ref,
      ...(asString(issue?.title) ? { title: asString(issue?.title) } : {}),
      ...(asString(issue?.state) ? { status: asString(issue?.state) } : {}),
      url: ref,
    };
  }
  if (kind === "file") {
    const name = ref.split(/[\\/]/).at(-1) ?? ref;
    return { kind: "file", ref, title: name, filePath: ref };
  }
  if (kind === "automation") {
    return {
      kind: "automation",
      ref,
      ...(asString(rec.name) ? { title: asString(rec.name) } : {}),
      status: rec.active === true ? "active" : "inactive",
    };
  }
  return null;
}

export function mapOrcaBotItemSummary(
  raw: unknown,
  ctx: {
    resolveWorkspaceId?: (botId: string) => string | undefined;
    resolveOriginThreadId?: (botId: string, chatId?: string) => string | undefined;
  } = {},
): WorkItemSummary | null {
  const rec = asRecord(raw);
  const uid = asString(rec?.uid);
  const title = asString(rec?.title);
  const owner = asRecord(rec?.owner);
  const ownerId = asString(owner?.botId);
  if (!rec || !uid || !title || !ownerId) return null;

  const status = mapOrcaBotItemStatus(rec.status);
  const chat = asRecord(rec.chat);
  const question = asRecord(rec.question);
  const wait = asRecord(rec.wait);
  const now = Date.now();
  const createdAt = toIntTimestamp(rec.createdAt, now);
  const updatedAt = toIntTimestamp(rec.updatedAt, createdAt);
  const lastActivityAt = toIntTimestamp(rec.lastActivityAt, updatedAt);
  const closedAt = toOptionalIntTimestamp(rec.closedAt);
  const snoozedUntil = toOptionalIntTimestamp(rec.snoozedUntil);
  const workspaceId = ctx.resolveWorkspaceId?.(ownerId);
  const originThreadId = ctx.resolveOriginThreadId?.(ownerId, asString(chat?.id));
  const waitReason = asString(wait?.text);
  const ownerName = asString(owner?.name);
  const lastEventId = asString(rec.lastEventId);
  const attentionPreview = asString(question?.text);
  const qEventId = asString(question?.eventId);
  const decisionQuestions = mapBotItemDecisionsToQuestions(question?.decisions);
  const quickPrompt: WorkItemDecisionPrompt | undefined =
    status === "needs_attention" && qEventId && decisionQuestions.length > 0
      ? {
          promptId: qEventId,
          questions: decisionQuestions,
          ...(attentionPreview ? { fallbackText: attentionPreview } : {}),
          createdAt: updatedAt,
        }
      : undefined;
  return {
    itemId: uid,
    number: typeof rec.number === "number" && Number.isFinite(rec.number) ? Math.trunc(rec.number) : 0,
    ownerId,
    ...(ownerName ? { ownerName } : {}),
    ...(workspaceId ? { workspaceId } : {}),
    ...(originThreadId ? { originThreadId } : {}),
    title,
    status,
    ...(waitReason ? { waitReason } : {}),
    needsAttention: status === "needs_attention",
    ...(attentionPreview ? { attentionPreview } : {}),
    ...(quickPrompt ? { quickPrompt } : {}),
    ...(snoozedUntil !== undefined ? { snoozedUntil } : {}),
    version: typeof rec.version === "number" && Number.isFinite(rec.version) ? Math.trunc(rec.version) : 1,
    ...(lastEventId ? { lastEventId } : {}),
    lastActivityAt,
    createdAt,
    updatedAt,
    ...(closedAt !== undefined ? { closedAt } : {}),
  };
}

function summarizeNonCommentEvent(kind: WorkItemEventKind, data: Record<string, unknown>): string | undefined {
  if (kind === "status_changed") {
    const to = asString(data.to);
    return to ? `Status changed to ${to}` : "Status updated";
  }
  if (kind === "linked") {
    const linksArr = Array.isArray(data.links)
      ? data.links.filter((v): v is string => typeof v === "string" && v.trim().length > 0)
      : [];
    if (linksArr.length > 0) return `Linked ${linksArr.join(", ")}`;
    return asString(data.ref) ? `Linked ${asString(data.ref)}` : "Link added";
  }
  if (kind === "snoozed") return "Snoozed";
  if (kind === "unsnoozed") return "Unsnoozed";
  if (kind === "wait_ended") return "Wait ended";
  if (kind === "created") return "Created";
  if (kind === "edited") return "Details updated";
  if (kind === "reassigned") return "Reassigned";
  return undefined;
}

export function mapOrcaBotItemEvent(raw: unknown): WorkItemEvent | null {
  const rec = asRecord(raw);
  const eventId = asString(rec?.id);
  const kind = mapEventKind(rec?.kind);
  if (!rec || !eventId || !kind) return null;
  const data = asRecord(rec.data) ?? {};
  const at = toIntTimestamp(rec.at);
  const rawText = asString(data.text);
  const parsed = rawText !== undefined ? extractCommentAttachments(rawText) : { cleanText: undefined, attachments: [] };
  const imageList = Array.isArray(data.images) ? data.images : [];
  const attachments = [...parsed.attachments];
  const seenRefs = new Set(attachments.map((a) => a.ref));
  for (const imgRaw of imageList) {
    const imgRec = asRecord(imgRaw);
    const ref = asString(imgRec?.path) ?? (typeof imgRaw === "string" ? imgRaw : undefined);
    if (!ref || seenRefs.has(ref)) continue;
    seenRefs.add(ref);
    const name = asString(imgRec?.name) ?? ref.split(/[\\/]/).at(-1) ?? ref;
    const bytes = typeof imgRec?.bytes === "number" && Number.isFinite(imgRec.bytes) ? Math.trunc(imgRec.bytes) : undefined;
    attachments.push({ ref, name, kind: "image", ...(inferAttachmentMimeType(ref) ? { mimeType: inferAttachmentMimeType(ref) } : {}), ...(bytes !== undefined ? { bytes } : {}) });
  }
  const ask = mapOrcaBotItemAsk(data.ask, eventId, at, parsed.cleanText ?? rawText);
  const fromStatus = data.from !== undefined ? mapOrcaBotItemStatus(data.from) : undefined;
  const toStatus = data.to !== undefined ? mapOrcaBotItemStatus(data.to) : undefined;
  const answeredPromptId = asString(data.answers) ?? asString(data.questionId) ?? asString(data.answeredPromptId);
  const summary = kind === "commented" ? undefined : summarizeNonCommentEvent(kind, data);
  return {
    eventId, kind, actor: mapActor(rec.actor), at,
    ...(parsed.cleanText ? { text: parsed.cleanText } : {}),
    ...(summary ? { summary } : {}),
    ...(fromStatus ? { fromStatus } : {}),
    ...(toStatus ? { toStatus } : {}),
    ...(ask ? { ask } : {}),
    ...(answeredPromptId ? { answeredPromptId } : {}),
    ...(attachments.length > 0 ? { attachments } : {}),
  };
}

export function mapOrcaBotItemDetail(
  rawItem: unknown,
  rawEvents: readonly unknown[],
  ctx: {
    hostCapabilities: readonly string[];
    earlierCursor?: string;
    resolveWorkspaceId?: (botId: string) => string | undefined;
    resolveOriginThreadId?: (botId: string, chatId?: string) => string | undefined;
    resolveThreadId?: (dispatchRef: string) => string | undefined;
  },
): WorkItemDetail | null {
  const summary = mapOrcaBotItemSummary(rawItem, ctx);
  if (!summary) return null;
  const itemRec = asRecord(rawItem) ?? {};
  const pairedEvents: Array<{ ev: WorkItemEvent; data: Record<string, unknown> }> = [];
  for (const evRaw of rawEvents) {
    const mapped = mapOrcaBotItemEvent(evRaw);
    if (mapped) pairedEvents.push({ ev: mapped, data: asRecord(asRecord(evRaw)?.data) ?? {} });
  }
  const events = pairedEvents.map((p) => p.ev);
  const links: WorkItemLink[] = [];
  for (const linkRaw of Array.isArray(itemRec.links) ? itemRec.links : []) {
    const mapped = mapOrcaBotItemLink(linkRaw, ctx.resolveThreadId);
    if (mapped) links.push(mapped);
  }
  let activePrompt: WorkItemDecisionPrompt | undefined;
  const qRec = asRecord(itemRec.question);
  const qEventId = asString(qRec?.eventId);
  const isClosed = summary.status === "done" || summary.status === "canceled";
  if (!isClosed && summary.status === "needs_attention" && qEventId) {
    const qIdx = pairedEvents.findIndex((p) => p.ev.eventId === qEventId);
    const matched = qIdx >= 0 ? pairedEvents[qIdx]!.ev : undefined;
    const candidates = qIdx >= 0 ? pairedEvents.slice(qIdx + 1) : pairedEvents;
    let promptAnswered = false;
    const skippedIndices = new Set<number>();
    for (const { ev, data } of candidates) {
      if (ev.actor.kind !== "owner" || ev.kind !== "commented") continue;
      if (data.plain === true) continue;
      const named = asString(data.answers) ?? asString(data.questionId) ?? asString(data.answeredPromptId);
      if (named !== undefined && named !== qEventId) continue;
      // When the ask event is off-page (qIdx === -1), only match explicit answers for qEventId.
      if (qIdx === -1 && named !== qEventId) continue;
      if (Array.isArray(data.skipped)) {
        for (const s of data.skipped) {
          if (typeof s === "number" && Number.isInteger(s) && s >= 0) skippedIndices.add(s);
        }
      }
      if (named === qEventId || (named === undefined && !Array.isArray(data.skipped))) {
        promptAnswered = true;
      }
    }
    if (!promptAnswered) {
      const baseQuestions =
        matched?.ask?.questions && matched.ask.questions.length > 0
          ? matched.ask.questions
          : mapBotItemDecisionsToQuestions(qRec?.decisions);
      const openQuestions =
        baseQuestions.length > 1 && skippedIndices.size > 0
          ? baseQuestions.filter((_, idx) => !skippedIndices.has(idx))
          : baseQuestions;
      activePrompt = {
        promptId: qEventId,
        ...(matched?.ask?.context ? { context: matched.ask.context } : {}),
        questions: openQuestions,
        ...(matched?.ask?.fallbackText
          ? { fallbackText: matched.ask.fallbackText }
          : asString(qRec?.text)
            ? { fallbackText: asString(qRec?.text) }
            : {}),
        createdAt: matched?.at ?? summary.updatedAt,
      };
    }
  }
  const description = asString(itemRec.description);
  const doneMeans = asString(itemRec.doneMeans);
  const closeNote = asString(itemRec.closeNote);
  return {
    summary,
    ...(description ? { description } : {}),
    ...(doneMeans ? { doneMeans } : {}),
    ...(closeNote ? { closeNote } : {}),
    links,
    ...(activePrompt ? { activePrompt } : {}),
    events,
    ...(ctx.earlierCursor ? { earlierCursor: ctx.earlierCursor } : {}),
    capabilities: buildWorkItemCapabilities(ctx.hostCapabilities),
  };
}

export function mapOrcaWorkItemError(err: unknown): unknown {
  const code = (err as { code?: unknown } | null)?.code;
  const message = err instanceof Error ? err.message : String(err);
  if (code === "item_changed" || /item_changed/i.test(message)) {
    const mapped = createBridgeError(
      WORK_ITEM_CHANGED_ERROR_CODE,
      "This work item prompt changed while you were replying. Please review the latest prompt and try again.",
    ) as Error & { isRpcError?: boolean };
    mapped.isRpcError = true;
    return mapped;
  }
  return err;
}
