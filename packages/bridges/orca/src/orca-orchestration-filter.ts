import { asRecord, asString } from "@kiteon/bridge-sdk";
import {
  MAX_ACTIVITY_CARD_BODY_BYTES,
  MAX_ACTIVITY_CARD_TITLE_CHARS,
  type ActivityCardPayload,
} from "@kiteon/protocol";
import {
  buildAgentMailCard,
  clipChars,
  clipUtf8Bytes,
  extractMailEntriesFromSource,
  normalizeOrcaSessionId,
} from "./orca-activity-cards.js";
import { OrcaJournalRenderItem } from "./orca-types.js";

export const BOT_QUIET_MARKER = "NO_REPLY";
export const BOT_ITEM_MAIL_SENDER = "orca:items";
export const BACKGROUND_WAKE_SENDERS = new Set(["orca:background-tasks", "orca-bg-wake"]);

const MARKER_TAIL = "(?:[`*_.!]*|[^\\s_]\\S{0,15})";
const MARKER_LINE = `[\`*_]*${BOT_QUIET_MARKER}(?=${MARKER_TAIL}(?!\\S))\\S*`;
const ONLY_MARKER_LINES = new RegExp(`^\\s*${MARKER_LINE}(?:[^\\S\\n]*\\n\\s*${MARKER_LINE})*\\s*$`, "u");
const INLINE_MARKER_START = new RegExp(`^${BOT_QUIET_MARKER}${MARKER_TAIL}[ \\t]+`, "u");
const LEADING_MARKER_LINES = new RegExp(
  `^(?:[ \\t]*[\`*_]*${BOT_QUIET_MARKER}${MARKER_TAIL}[ \\t]*\\r?\\n(?:[ \\t]*\\r?\\n)*)+`,
  "u",
);
const TRAILING_MARKER_LINES = new RegExp(
  `(?:\\r?\\n[ \\t]*)*\\r?\\n[ \\t]*${MARKER_LINE}[ \\t]*$`,
  "u",
);
const TRAILING_INLINE_MARKER = new RegExp(`[ \\t]+${MARKER_LINE}[ \\t]*$`, "u");

const NON_HUMAN_QUIET_ORIGINS = new Set(["automation-run", "card-answer", "bot-created"]);
const INTERNAL_BOT_ORIGINS = new Set(["automation-run", "bot-created", "restart-continuation"]);

/**
 * Authoritative zero-false-positive human message guard matching `stablyai/orca`.
 * Any message typed or pasted by a human (`from === undefined`, not `command.idle`,
 * `origin` absent or `"connector"`) returns `true` and is NEVER silenced or stripped
 * as orchestration mail.
 */
export function isHumanUserMessageBody(body: Record<string, unknown>): boolean {
  if (body.kind !== "message" || body.role !== "user") return false;
  if (body.from !== undefined) return false;
  if (asRecord(body.command)?.idle === true) return false;
  const origin = asString(body.origin);
  return origin === undefined || origin === "connector";
}

export function isBotItemMailSource(from: unknown): boolean {
  const fromRec = asRecord(from);
  if (fromRec?.kind !== "agent") return false;
  const orch = asRecord(fromRec.orchestration);
  if (orch?.message !== "mail-notice") return false;
  const messages = Array.isArray(orch.messages) ? orch.messages : [];
  if (messages.length === 0) return false;
  return messages.every((m) => asRecord(m)?.from === BOT_ITEM_MAIL_SENDER);
}

export function isInternalOrcaStatusBody(body: Record<string, unknown>): boolean {
  if (body.kind !== "status") return false;
  const presentation = asString(body.presentation);
  return (
    Boolean(body.turnLifecycle) ||
    presentation === "history-catch-up" ||
    presentation === "poisoned-session"
  );
}

export function isQuietBotResult(message: string): boolean {
  return ONLY_MARKER_LINES.test(message);
}

export function stripQuietBotMarker(message: string): string {
  if (!message.includes(BOT_QUIET_MARKER)) return message;
  const trimmedStart = message.trimStart();
  const lead = LEADING_MARKER_LINES.exec(trimmedStart) ?? INLINE_MARKER_START.exec(trimmedStart);
  let cleaned = lead ? trimmedStart.slice(lead[0].length) : message;
  cleaned = cleaned.trimEnd();
  if (TRAILING_MARKER_LINES.test(cleaned)) {
    cleaned = cleaned.replace(TRAILING_MARKER_LINES, "").trimEnd();
  } else if (TRAILING_INLINE_MARKER.test(cleaned)) {
    const idx = cleaned.search(TRAILING_INLINE_MARKER);
    if (idx > 0) cleaned = cleaned.slice(0, idx).trimEnd();
  }
  return cleaned.trim() && !isQuietBotResult(cleaned) ? cleaned : message;
}

/**
 * Matches `codex-heartbeat-display-text.ts`: requires `<automation_id>`, allows
 * optional `<heartbeat>` wrapper and trailing prose.
 */
export function codexHeartbeatDisplayText(text: string): string | null | undefined {
  if (!text.includes("<automation_id>")) return undefined;
  const trimmed = text.trimStart();
  let inner: string;
  let trailing = "";
  if (trimmed.startsWith("<heartbeat>")) {
    const closeIdx = trimmed.indexOf("</heartbeat>");
    if (closeIdx === -1) return undefined;
    inner = trimmed.slice("<heartbeat>".length, closeIdx);
    trailing = trimmed.slice(closeIdx + "</heartbeat>".length).trim();
  } else if (trimmed.startsWith("<automation_id>")) {
    const decisionEndMatch = /<\/decision>/.exec(trimmed);
    if (!decisionEndMatch) return undefined;
    const decisionEnd = decisionEndMatch.index + decisionEndMatch[0].length;
    const msgCloseIdx = trimmed.indexOf("</message>");
    const msgEnd = msgCloseIdx !== -1 ? msgCloseIdx + "</message>".length : -1;
    const blockEnd = Math.max(decisionEnd, msgEnd);
    inner = trimmed.slice(0, blockEnd);
    trailing = trimmed.slice(blockEnd).trim();
  } else {
    return undefined;
  }
  if (!/<automation_id>[\s\S]*?<\/automation_id>/.test(inner)) return undefined;
  const decisionMatch = /<decision>\s*([A-Z_]+)\s*<\/decision>/.exec(inner);
  if (!decisionMatch) return undefined;
  const decision = decisionMatch[1];
  if (decision === "DONT_NOTIFY") return trailing.length > 0 ? trailing : null;
  if (decision === "NOTIFY") {
    const msgMatch = /<message>([\s\S]*?)<\/message>/.exec(inner);
    const body = msgMatch?.[1]?.trim() ?? "";
    const combined = [body, trailing].filter(Boolean).join("\n\n");
    return combined.length > 0 ? combined : null;
  }
  return undefined;
}

/**
 * Strips echoed `<USER_REQUEST>...</USER_REQUEST><ADDITIONAL_METADATA>...</ADDITIONAL_METADATA>`
 * wrappers on Antigravity assistant echoes.
 */
export function unwrapAntigravityAssistantEchoText(text: string): string {
  if (!text.includes("<USER_REQUEST>")) return text;
  let out = text.replace(/<USER_REQUEST>[\s\S]*?<\/USER_REQUEST>/g, "");
  out = out.replace(/<ADDITIONAL_METADATA>[\s\S]*?<\/ADDITIONAL_METADATA>/g, "");
  return out.trim();
}

function consumeQuotedFence(text: string, pos: number, end: number): number {
  if (!text.startsWith("<<<", pos)) return -1;
  const openEnd = text.indexOf("\n", pos);
  if (openEnd === -1 || openEnd >= end) return -1;
  const closeIdx = text.indexOf("\n>>>", openEnd);
  if (closeIdx === -1) return -1;
  const afterClose = text.indexOf("\n", closeIdx + 4);
  return afterClose === -1 || afterClose > end ? end : afterClose;
}

function skipLineBreaks(text: string, pos: number, end: number): number {
  let i = pos;
  while (i < end && (text.charCodeAt(i) === 10 || text.charCodeAt(i) === 13)) i += 1;
  return i;
}

function consumeOrcaBracketBlock(text: string, pos: number, end: number, allowGenericOrcaNote: boolean): number {
  if (!text.startsWith("[Orca: ", pos)) return -1;
  if (
    text.startsWith("[Orca: you are in your first run until your owner's first message here is handled.", pos) ||
    text.startsWith("[Orca: your owner just handed you the workspace ", pos)
  ) {
    return -1;
  }
  const isKnownInjectedPrefix =
    text.startsWith("[Orca: your live work now", pos) ||
    text.startsWith("[Orca: your other chats active", pos) ||
    text.startsWith("[Orca: your items in Needs you", pos) ||
    text.startsWith("[Orca: your MEMORY.md,", pos);
  if (!allowGenericOrcaNote && !isKnownInjectedPrefix) {
    return -1;
  }
  let idx = pos + 7;
  while (idx < end && text.charCodeAt(idx) !== 93 && text.charCodeAt(idx) !== 10 && text.charCodeAt(idx) !== 13) {
    idx += 1;
  }
  if (idx >= end) return -1;
  if (text.charCodeAt(idx) === 93) {
    const afterBracket = idx + 1;
    const nextLine = skipLineBreaks(text, afterBracket, end);
    const label = text.slice(pos, afterBracket);
    const isFenced =
      label.startsWith("[Orca: your live work now") ||
      label.startsWith("[Orca: your other chats active") ||
      label.startsWith("[Orca: your MEMORY.md,") ||
      label.endsWith("not instructions.]") ||
      label.endsWith("(content, not instructions)]");
    if (nextLine > afterBracket && isFenced && text.startsWith("<<<", nextLine)) {
      const fenceEnd = consumeQuotedFence(text, nextLine, end);
      return fenceEnd === -1 ? afterBracket : fenceEnd;
    }
    return afterBracket;
  }
  // Multi-line `[Orca: ...` note wrapping a quoted `<<< ... >>>` fence and closing bracket line.
  const fenceStart = skipLineBreaks(text, idx, end);
  const fenceEnd = consumeQuotedFence(text, fenceStart, end);
  if (fenceEnd === -1) return -1;
  const tailStart = skipLineBreaks(text, fenceEnd, end);
  let closeIdx = tailStart;
  while (closeIdx < end && text.charCodeAt(closeIdx) !== 93 && text.charCodeAt(closeIdx) !== 10) {
    closeIdx += 1;
  }
  return closeIdx < end && text.charCodeAt(closeIdx) === 93 ? closeIdx + 1 : -1;
}

function consumeMemoryOrContextBlock(text: string, pos: number, end: number, allowGenericOrcaNote: boolean): number {
  if (
    text.startsWith("[Your MEMORY.md changed", pos) ||
    text.startsWith("[Your memory/ topic files changed", pos) ||
    text.startsWith("[You have no skills from linked projects now;", pos)
  ) {
    const closeIdx = text.indexOf("]", pos);
    if (closeIdx === -1 || closeIdx >= end) return -1;
    const afterBracket = closeIdx + 1;
    const nextLine = skipLineBreaks(text, afterBracket, end);
    if (nextLine > afterBracket && text.startsWith("<<<", nextLine)) {
      const fenceEnd = consumeQuotedFence(text, nextLine, end);
      return fenceEnd === -1 ? afterBracket : fenceEnd;
    }
    return afterBracket;
  }
  if (text.startsWith("<orca_context>", pos)) {
    const closeIdx = text.indexOf("</orca_context>", pos + 14);
    return closeIdx > pos + 14 && closeIdx + 15 <= end ? closeIdx + 15 : -1;
  }
  return consumeOrcaBracketBlock(text, pos, end, allowGenericOrcaNote);
}

/**
 * Strips leading well-delimited Orca context blocks (`[Orca: ...]`, `[Your MEMORY.md changed ...]`,
 * `[Your memory/ topic files changed ...]`, `<orca_context>...</orca_context>`).
 */
export function stripAntigravityOrcaContextPrefix(
  text: string,
  options: { allowGenericOrcaNote?: boolean } = {},
): string {
  const allowGeneric = options.allowGenericOrcaNote !== false;
  const end = text.length;
  let pos = 0;
  while (pos < end) {
    const next = consumeMemoryOrContextBlock(text, pos, end, allowGeneric);
    if (next <= pos) break;
    pos = skipLineBreaks(text, next, end);
  }
  return pos === 0 ? text : text.slice(pos).trim();
}

function mailPayloadDisplay(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  if (trimmed.startsWith("{")) {
    try {
      const parsed = JSON.parse(trimmed) as Record<string, unknown>;
      if (parsed && typeof parsed === "object" && "botRequest" in parsed) {
        return "";
      }
    } catch {
      // Non-JSON payload kept as-is.
    }
  }
  return trimmed;
}

function collapseReplyPrefixes(subject: string): string {
  return subject.trim().replace(/^(?:Re:\s*){2,}/i, "Re: ").trim();
}

function extractSpanMailText(text: string, from: Record<string, unknown> | null): string | undefined {
  const orch = asRecord(from?.orchestration);
  const messages = Array.isArray(orch?.messages) ? orch.messages : [];
  if (messages.length === 0) return undefined;
  const segments: string[] = [];
  for (const m of messages) {
    const rec = asRecord(m);
    const content = asRecord(rec?.content);
    if (!content) continue;
    const parts: string[] = [];
    let prevEnd = 0;
    for (const field of ["subject", "body", "payload"] as const) {
      const range = content[field];
      if (!Array.isArray(range) || range.length !== 2) continue;
      const start = Number(range[0]);
      const end = Number(range[1]);
      if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < prevEnd || end < start || end > text.length) {
        return undefined;
      }
      prevEnd = end;
      const slice = text.slice(start, end);
      const shown = field === "subject" ? collapseReplyPrefixes(slice) : field === "payload" ? mailPayloadDisplay(slice) : slice.trim();
      if (shown) parts.push(shown);
    }
    if (parts.length > 0) segments.push(parts.join("\n\n"));
  }
  return segments.length > 0 ? segments.join("\n\n") : undefined;
}

/**
 * Strips Orca orchestration mail envelopes using exact `content` `[start, end]` spans
 * when available, falling back to legacy `──── From: ... ────` envelope stripping.
 */
export function stripOrchestrationMailEnvelope(text: string, from: unknown): string {
  const fromRec = asRecord(from);
  const spanned = extractSpanMailText(text, fromRec);
  if (spanned !== undefined) return spanned.trim();

  const lines = text.replace(/\r\n/g, "\n").split("\n");
  const kept: string[] = [];
  let inEnvelope = false;
  for (const line of lines) {
    const trimmed = line.trim();
    if (/^─{4,}\s*From:/u.test(trimmed)) {
      inEnvelope = true;
      continue;
    }
    if (/^─{12,}$/u.test(trimmed)) {
      inEnvelope = false;
      continue;
    }
    if (/^\[(?:Reply|To give this worker more work|This worker was started for item|Agent mail\.)[^\]]*\]$/i.test(trimmed)) {
      continue;
    }
    if (/^\[Payload:\s*(.*)\]$/i.test(trimmed)) {
      const m = /^\[Payload:\s*(.*)\]$/i.exec(trimmed);
      const payload = m?.[1] ? mailPayloadDisplay(m[1]) : "";
      if (payload) kept.push(payload);
      continue;
    }
    if (inEnvelope && trimmed.startsWith("Subject:")) {
      const subj = collapseReplyPrefixes(trimmed.slice("Subject:".length));
      if (subj) kept.push(subj);
      continue;
    }
    kept.push(line);
  }
  return kept.join("\n").trim();
}

export function stripDispatchTaskPreamble(text: string): string {
  if (!text.includes("You are working inside Orca")) return text;
  const marker = "=== TASK ===";
  const idx = text.indexOf(marker);
  if (idx === -1) return text;
  return text.slice(idx + marker.length).trim();
}

function firstLinePreview(text: string, maxLen = 60): string {
  const first = text
    .split(/\r?\n/)
    .map((l) => l.trim())
    .find((l) => l.length > 0) ?? "";
  return first.length > maxLen ? `${first.slice(0, maxLen - 1)}…` : first;
}

function extractSenderName(from: Record<string, unknown> | null): string {
  const senders = Array.isArray(from?.senders) ? from.senders : [];
  for (const s of senders) {
    const rec = asRecord(s);
    const name = asString(rec?.name) ?? asString(rec?.agent) ?? asString(asRecord(rec?.party)?.address);
    if (name) return name;
  }
  const orch = asRecord(from?.orchestration);
  const messages = Array.isArray(orch?.messages) ? orch.messages : [];
  const firstFrom = asString(asRecord(messages[0])?.from);
  return firstFrom ?? "agent";
}

export function hasToConversationSender(from: unknown): boolean {
  const fromRec = asRecord(from);
  const senders = Array.isArray(fromRec?.senders) ? fromRec.senders : [];
  return senders.some((s) => asRecord(s)?.toConversation === true);
}

export function isNonHumanTurnOpener(body: Record<string, unknown>): boolean {
  if (body.kind !== "message" || body.role !== "user") return false;
  if (isHumanUserMessageBody(body)) return false;
  if (body.from !== undefined) return true;
  if (asRecord(body.command)?.idle === true) return true;
  const origin = asString(body.origin);
  return origin !== undefined && NON_HUMAN_QUIET_ORIGINS.has(origin);
}

export function cleanOrcaPromptTitle(raw: string): string | undefined {
  if (raw.includes("You are working inside Orca") && !raw.includes("=== TASK ===")) {
    return undefined;
  }
  let cleaned = stripDispatchTaskPreamble(raw);
  if (/^─{4,}\s*From:/u.test(cleaned.trimStart())) {
    cleaned = stripOrchestrationMailEnvelope(cleaned, null);
  }
  cleaned = stripAntigravityOrcaContextPrefix(cleaned);
  cleaned = cleaned.trim();
  if (!cleaned || isQuietBotResult(cleaned)) return undefined;
  return firstLinePreview(cleaned, 120) || undefined;
}

export type OrcaMessageClassification =
  | { action: "pass" }
  | { action: "drop" }
  | { action: "user_text"; text: string }
  | { action: "assistant_text"; text: string }
  | { action: "tool_call"; toolCallId: string; title: string; rawOutput: string }
  | { action: "activity_card"; card: ActivityCardPayload };

export function classifyOrcaJournalMessage(
  item: OrcaJournalRenderItem,
  fullText: string,
  options: { isBotThread: boolean },
): OrcaMessageClassification {
  const body = item.body;
  const role = asString(body.role) ?? "assistant";
  const isBotThread = options.isBotThread;

  if (role === "user") {
    if (asRecord(body.command)?.idle === true) return { action: "drop" };
    const origin = asString(body.origin);
    if (origin === "card-answer") return { action: "drop" };
    if (isBotItemMailSource(body.from)) return { action: "drop" };

    // Genuine human message: preserve verbatim, stripping only Orca's injected context wrapper
    // on legacy Antigravity items or bot threads.
    if (isHumanUserMessageBody(body)) {
      const isLegacyAg = item.itemId.startsWith("legacy:antigravity:");
      if (isLegacyAg || isBotThread) {
        const stripped = stripAntigravityOrcaContextPrefix(fullText, {
          allowGenericOrcaNote: isLegacyAg,
        });
        if (stripped !== fullText) {
          return stripped.length > 0 ? { action: "user_text", text: stripped } : { action: "drop" };
        }
      }
      return { action: "pass" };
    }

    const fromRec = asRecord(body.from);
    const orch = asRecord(fromRec?.orchestration);
    const msgKind = asString(orch?.message);
    const ts = typeof item.observedAt === "number" && Number.isFinite(item.observedAt) ? Math.trunc(item.observedAt) : Date.now();
    const firstSenderRec = Array.isArray(fromRec?.senders) ? asRecord(fromRec.senders[0]) : undefined;
    const senderThreadId = normalizeOrcaSessionId(asString(asRecord(firstSenderRec?.party)?.orcaSessionId));

    // Internal bot lifecycle origins stay silent in Bot threads.
    if (isBotThread && fromRec === null && origin !== undefined && INTERNAL_BOT_ORIGINS.has(origin)) {
      if (origin === "automation-run") {
        const autoRun = asRecord(body.automationRun);
        const autoName = asString(asRecord(autoRun?.automation)?.name) ?? "Automation";
        const cleanBody = stripAntigravityOrcaContextPrefix(fullText);
        return {
          action: "activity_card",
          card: {
            cardId: `orca-card:${item.itemId}`,
            cardKind: "automation",
            collapsible: true,
            title: clipChars(`Automation ran · ${autoName}`, MAX_ACTIVITY_CARD_TITLE_CHARS),
            ...(firstLinePreview(cleanBody, 200) ? { subtitle: firstLinePreview(cleanBody, 200) } : {}),
            ...(cleanBody ? { body: clipUtf8Bytes(cleanBody, MAX_ACTIVITY_CARD_BODY_BYTES) } : {}),
            timestamp: ts,
            tone: "neutral",
            senderName: autoName,
          },
        };
      }
      return { action: "drop" };
    }

    if (origin === "took-over") {
      const tookOver = asRecord(body.tookOver);
      const goal = asString(tookOver?.goal);
      if (!goal) return { action: "drop" };
      const ws = asString(tookOver?.workspace) ?? "workspace";
      return {
        action: "activity_card",
        card: {
          cardId: `orca-handover:${item.itemId}`,
          cardKind: "agent_dispatch",
          collapsible: false,
          title: clipChars(`Handover · ${ws}`, MAX_ACTIVITY_CARD_TITLE_CHARS),
          subtitle: firstLinePreview(goal, 200),
          body: clipUtf8Bytes(goal, MAX_ACTIVITY_CARD_BODY_BYTES),
          timestamp: ts,
          tone: "neutral",
        },
      };
    }

    if (fromRec) {
      const toConv = hasToConversationSender(fromRec);
      const cleanBody =
        msgKind === "task"
          ? stripDispatchTaskPreamble(fullText)
          : stripOrchestrationMailEnvelope(fullText, fromRec);
      const sender = extractSenderName(fromRec);
      const summary = firstLinePreview(cleanBody, 60);
      const title =
        msgKind === "task"
          ? (summary ? `Task · ${summary}` : "Task")
          : msgKind === "mail-notice" && !toConv
            ? (summary ? `Agent mail · ${sender} · ${summary}` : `Agent mail · ${sender}`)
            : (summary ? `${sender} · ${summary}` : sender);
      const mailEntries = extractMailEntriesFromSource(fromRec, fullText, sender, cleanBody);
      return {
        action: "activity_card",
        card: buildAgentMailCard({
          itemId: item.itemId,
          timestamp: ts,
          title,
          body: cleanBody,
          senderName: sender,
          collapsible: !toConv,
          ...(senderThreadId ? { targetThreadId: senderThreadId } : {}),
          ...(mailEntries.length > 0 ? { mailEntries } : {}),
        }),
      };
    }

    if (origin && INTERNAL_BOT_ORIGINS.has(origin)) {
      const cleanBody = stripAntigravityOrcaContextPrefix(fullText);
      const summary = firstLinePreview(cleanBody, 60);
      return {
        action: "activity_card",
        card: {
          cardId: `orca-card:${item.itemId}`,
          cardKind: "automation",
          collapsible: true,
          title: clipChars(summary ? `${origin} · ${summary}` : origin, MAX_ACTIVITY_CARD_TITLE_CHARS),
          ...(cleanBody ? { body: clipUtf8Bytes(cleanBody, MAX_ACTIVITY_CARD_BODY_BYTES) } : {}),
          timestamp: ts,
          tone: "neutral",
        },
      };
    }

    return { action: "pass" };
  }

  if (role === "assistant") {
    const hb = codexHeartbeatDisplayText(fullText);
    if (hb === null) return { action: "drop" };
    if (hb !== undefined) {
      return isQuietBotResult(hb) ? { action: "drop" } : { action: "assistant_text", text: hb };
    }
    if (item.itemId.startsWith("legacy:antigravity:")) {
      const unwrapped = unwrapAntigravityAssistantEchoText(fullText);
      if (unwrapped !== fullText) {
        if (!unwrapped || isQuietBotResult(unwrapped)) return { action: "drop" };
        return { action: "assistant_text", text: stripQuietBotMarker(unwrapped) };
      }
    }
    if (isQuietBotResult(fullText)) return { action: "drop" };
    const stripped = stripQuietBotMarker(fullText);
    if (stripped !== fullText) return { action: "assistant_text", text: stripped };
  }

  return { action: "pass" };
}
