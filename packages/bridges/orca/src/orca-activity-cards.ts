import { asRecord, asString } from "@kiteon/bridge-sdk";
import {
  MAX_ACTIVITY_CARD_BODY_BYTES,
  MAX_ACTIVITY_CARD_ITEMS,
  MAX_ACTIVITY_CARD_SUBTITLE_CHARS,
  MAX_ACTIVITY_CARD_TITLE_CHARS,
  type ActivityCardMailEntry,
  type ActivityCardPayload,
  type ActivityCardWorkItemRef,
} from "@kiteon/protocol";
import type { OrcaJournalRenderItem } from "./orca-types.js";
import { mapOrcaBotItemStatus, toIntTimestamp } from "./orca-work-item-mapper.js";

export function clipChars(raw: string, maxChars: number): string {
  if (raw.length <= maxChars) return raw;
  return `${raw.slice(0, Math.max(0, maxChars - 1))}…`;
}

export function clipUtf8Bytes(raw: string, maxBytes: number): string {
  if (Buffer.byteLength(raw, "utf8") <= maxBytes) return raw;
  const buf = Buffer.from(raw, "utf8");
  let slice = buf.subarray(0, maxBytes).toString("utf8");
  if (slice.endsWith("\uFFFD")) slice = slice.slice(0, -1);
  return slice;
}

export function normalizeOrcaSessionId(raw: string | undefined): string | undefined {
  if (!raw) return undefined;
  const trimmed = raw.trim();
  if (!trimmed) return undefined;
  if (trimmed.startsWith("orca_session_id:")) {
    const rest = trimmed.slice("orca_session_id:".length).trim();
    return rest || undefined;
  }
  if (trimmed.startsWith("agent-session:")) {
    const rest = trimmed.slice("agent-session:".length).trim();
    return rest || undefined;
  }
  return trimmed;
}

function firstNonEmptyLine(raw: string, maxChars = MAX_ACTIVITY_CARD_SUBTITLE_CHARS): string | undefined {
  for (const line of raw.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (trimmed.length > 0) return clipChars(trimmed, maxChars);
  }
  return undefined;
}

function extractNoteEntryRefs(entries: readonly Record<string, unknown>[]): ActivityCardWorkItemRef[] {
  const byUid = new Map<string, ActivityCardWorkItemRef>();
  for (const entry of entries) {
    const uid = asString(entry.uid);
    const title = asString(entry.title);
    if (!uid || !title) continue;
    const num = typeof entry.number === "number" && Number.isFinite(entry.number) ? Math.trunc(entry.number) : undefined;
    byUid.set(uid, {
      itemRef: uid,
      ...(num !== undefined ? { number: num } : {}),
      title: clipChars(title, 120),
      status: mapOrcaBotItemStatus(entry.status),
    });
  }
  return Array.from(byUid.values()).slice(0, MAX_ACTIVITY_CARD_ITEMS);
}

function findAskEntry(
  by: unknown,
  entries: readonly Record<string, unknown>[],
): { entry: Record<string, unknown>; questionText?: string; imageRef?: string } | null {
  if (by === "owner") return null;
  const grouped = new Map<string, Record<string, unknown>[]>();
  for (const entry of entries) {
    const uid = asString(entry.uid);
    if (!uid) continue;
    const list = grouped.get(uid) ?? [];
    list.push(entry);
    grouped.set(uid, list);
  }
  for (const group of grouped.values()) {
    const explicit = [...group].reverse().find((e) => e.event === "commented" && asRecord(e.question) !== null);
    if (explicit) {
      const qRec = asRecord(explicit.question);
      const images = Array.isArray(explicit.images) ? explicit.images : [];
      const firstImg = asString(asRecord(images[0])?.path);
      return {
        entry: explicit,
        questionText: asString(qRec?.text) ?? asString(explicit.text),
        ...(firstImg ? { imageRef: firstImg } : {}),
      };
    }
    const madeIdx = group.findIndex((e) => e.event === "made");
    let lastMoveIdx = -1;
    for (let i = 0; i < group.length; i += 1) {
      if (group[i]!.event === "status") lastMoveIdx = i;
    }
    const lastEntry = group.at(-1)!;
    const finalStatus =
      lastMoveIdx >= 0
        ? asString(group[lastMoveIdx]!.to) ?? asString(group[lastMoveIdx]!.status)
        : asString(lastEntry.status);
    if (finalStatus !== "needs_you") continue;
    const settledAt = lastMoveIdx >= 0 ? lastMoveIdx : madeIdx;
    const commentIdx = group.findIndex(
      (e, idx) =>
        e.event === "commented" &&
        (idx > settledAt || (lastMoveIdx >= 0 && idx === lastMoveIdx - 1)),
    );
    if (commentIdx >= 0) {
      const c = group[commentIdx]!;
      const images = Array.isArray(c.images) ? c.images : [];
      const firstImg = asString(asRecord(images[0])?.path);
      return {
        entry: c,
        questionText: asString(c.text),
        ...(firstImg ? { imageRef: firstImg } : {}),
      };
    }
  }
  return null;
}

export function isPersistentWebhookAutomationSaved(body: Record<string, unknown>): boolean {
  const auto = asRecord(body.automation);
  if (!auto || auto.once != null) return false;
  const on = Array.isArray(auto.on) ? auto.on : [];
  return on.some((entry) => {
    const rec = asRecord(entry);
    return rec?.source === "webhook" && typeof rec.hookId === "string" && rec.hookId.length > 0;
  });
}

export function isUrgentOrcaCardBody(body: Record<string, unknown>): boolean {
  const kind = asString(body.kind);
  if (kind === "automation-run-not-started") return true;
  if (kind === "automation-saved") return isPersistentWebhookAutomationSaved(body);
  if (kind === "bot-item-note") {
    const entries = Array.isArray(body.entries)
      ? body.entries.map((e) => asRecord(e)).filter((e): e is Record<string, unknown> => e !== null)
      : [];
    return findAskEntry(body.by, entries) !== null;
  }
  return false;
}

export function translateOrcaCardItem(
  item: OrcaJournalRenderItem,
  timestamp: number,
): ActivityCardPayload | "drop" | null {
  const body = item.body;
  const kind = asString(body.kind);
  const ts = toIntTimestamp(timestamp);
  const cardId = `orca-card:${item.itemId}`;

  if (kind === "bot-item-note") {
    if (body.by === "owner") return "drop";
    const entries = Array.isArray(body.entries)
      ? body.entries.map((e) => asRecord(e)).filter((e): e is Record<string, unknown> => e !== null)
      : [];
    if (entries.length === 0) return "drop";
    const owner = asRecord(body.owner);
    const senderName = asString(owner?.name);
    const ask = findAskEntry(body.by, entries);
    const items = extractNoteEntryRefs(entries);
    if (ask) {
      const uid = asString(ask.entry.uid) ?? items[0]?.itemRef;
      const num = typeof ask.entry.number === "number" && Number.isFinite(ask.entry.number)
        ? Math.trunc(ask.entry.number)
        : undefined;
      const targetTitle = asString(ask.entry.title) ?? items[0]?.title ?? "Work item";
      const subtitle = ask.questionText ? firstNonEmptyLine(ask.questionText) : undefined;
      return {
        cardId,
        cardKind: "work_item_prompt",
        collapsible: false,
        title: clipChars(targetTitle, MAX_ACTIVITY_CARD_TITLE_CHARS),
        ...(subtitle ? { subtitle } : {}),
        ...(ask.questionText ? { body: clipUtf8Bytes(ask.questionText, MAX_ACTIVITY_CARD_BODY_BYTES) } : {}),
        timestamp: ts,
        tone: "attention",
        ...(items.length > 0 ? { items } : {}),
        actionLabel: "Review",
        ...(uid ? { targetItemRef: uid } : num !== undefined ? { targetItemRef: String(num) } : {}),
        ...(senderName ? { senderName } : {}),
        ...(ask.imageRef ? { imageRef: ask.imageRef } : {}),
      };
    }
    const isAgentOwnStatus =
      body.by === "bot" && entries.some((e) => e.event === "made" || e.event === "status");
    if (!isAgentOwnStatus) return "drop";
    const first = items[0];
    const title = first
      ? items.length > 1
        ? `${first.title} +${items.length - 1}`
        : first.title
      : "Item updated";
    return {
      cardId,
      cardKind: "work_item_note",
      collapsible: true,
      title: clipChars(title, MAX_ACTIVITY_CARD_TITLE_CHARS),
      timestamp: ts,
      tone: "neutral",
      ...(items.length > 0 ? { items } : {}),
      ...(first ? { targetItemRef: first.itemRef } : {}),
      ...(senderName ? { senderName } : {}),
    };
  }

  if (kind === "agent-start" || kind === "agent-handoff") {
    const actor = asRecord(kind === "agent-start" ? body.worker : body.agent);
    const party = asRecord(actor?.party);
    const targetThreadId = normalizeOrcaSessionId(asString(party?.orcaSessionId));
    const senderName = asString(actor?.name) ?? asString(actor?.agent) ?? asString(body.agent);
    const followUp = asRecord(body.followUp);
    const prefix =
      kind === "agent-handoff"
        ? "Handed off"
        : followUp?.reopened === true
          ? "Reopened worker"
          : followUp
            ? "Continued worker"
            : "Started worker";
    const label = senderName ? `${prefix} · ${senderName}` : prefix;
    const task = asString(body.task);
    const subtitle = task ? firstNonEmptyLine(task) : undefined;
    return {
      cardId,
      cardKind: "agent_dispatch",
      collapsible: true,
      title: clipChars(label, MAX_ACTIVITY_CARD_TITLE_CHARS),
      ...(subtitle ? { subtitle } : {}),
      ...(task ? { body: clipUtf8Bytes(task, MAX_ACTIVITY_CARD_BODY_BYTES) } : {}),
      timestamp: ts,
      tone: "neutral",
      ...(targetThreadId ? { targetThreadId, actionLabel: "Open worker" } : {}),
      ...(senderName ? { senderName } : {}),
    };
  }

  if (kind === "automation-saved") {
    const auto = asRecord(body.automation);
    const name = asString(auto?.name) ?? "Automation";
    const change = asString(body.change) ?? "saved";
    const isWebhook = isPersistentWebhookAutomationSaved(body);
    return {
      cardId,
      cardKind: "automation",
      collapsible: !isWebhook,
      title: clipChars(`Automation ${change} · ${name}`, MAX_ACTIVITY_CARD_TITLE_CHARS),
      ...(isWebhook ? { subtitle: "Webhook configured" } : {}),
      timestamp: ts,
      tone: "neutral",
      senderName: name,
    };
  }

  if (kind === "automation-run-not-started") {
    const run = asRecord(body.run);
    const auto = asRecord(run?.automation);
    const name = asString(auto?.name) ?? "Automation";
    const errText = asString(body.error) ?? "Could not start automation run";
    const origText = asString(body.text);
    return {
      cardId,
      cardKind: "automation",
      collapsible: false,
      title: clipChars(`Automation failed · ${name}`, MAX_ACTIVITY_CARD_TITLE_CHARS),
      subtitle: clipChars(errText, MAX_ACTIVITY_CARD_SUBTITLE_CHARS),
      ...(origText ? { body: clipUtf8Bytes(origText, MAX_ACTIVITY_CARD_BODY_BYTES) } : {}),
      timestamp: toIntTimestamp(body.at, ts),
      tone: "error",
      senderName: name,
    };
  }

  if (kind === "wait-ended") {
    const auto = asRecord(body.automation);
    const ending = asRecord(body.ending);
    const name = asString(auto?.name) ?? "Wait";
    const endKind = asString(ending?.kind) ?? "ended";
    return {
      cardId,
      cardKind: "wait_ended",
      collapsible: true,
      title: clipChars(`Wait ${endKind} · ${name}`, MAX_ACTIVITY_CARD_TITLE_CHARS),
      timestamp: toIntTimestamp(ending?.at, ts),
      tone: "neutral",
      senderName: name,
    };
  }

  if (kind === "tool-added") {
    const tool = asRecord(body.tool);
    const name = asString(tool?.name) ?? "Tool";
    const detail = asString(tool?.detail);
    return {
      cardId,
      cardKind: "tool_added",
      collapsible: true,
      title: clipChars(`Tool added · ${name}`, MAX_ACTIVITY_CARD_TITLE_CHARS),
      ...(detail ? { subtitle: clipChars(detail, MAX_ACTIVITY_CARD_SUBTITLE_CHARS) } : {}),
      timestamp: toIntTimestamp(body.addedAt, ts),
      tone: "neutral",
      senderName: name,
    };
  }

  return null;
}

export function extractMailEntriesFromSource(
  fromRec: Record<string, unknown> | undefined,
  fullText: string,
  fallbackSender: string,
  fallbackBody: string,
): ActivityCardMailEntry[] {
  const orch = asRecord(fromRec?.orchestration);
  const messages = Array.isArray(orch?.messages) ? orch.messages : [];
  if (messages.length === 0) return [];
  const entries: ActivityCardMailEntry[] = [];
  for (const raw of messages.slice(0, 20)) {
    const mRec = asRecord(raw);
    const messageId = asString(mRec?.messageId) ?? `msg_${entries.length}`;
    const senderName = asString(mRec?.from) ?? fallbackSender;
    const content = asRecord(mRec?.content);
    let subject: string | undefined;
    let body: string | undefined;
    if (Array.isArray(content?.subject) && content.subject.length === 2) {
      const [s, e] = content.subject;
      if (typeof s === "number" && typeof e === "number" && s >= 0 && e >= s && e <= fullText.length) {
        subject = fullText.slice(s, e).trim() || undefined;
      }
    }
    if (Array.isArray(content?.body) && content.body.length === 2) {
      const [s, e] = content.body;
      if (typeof s === "number" && typeof e === "number" && s >= 0 && e >= s && e <= fullText.length) {
        body = fullText.slice(s, e).trim() || undefined;
      }
    }
    entries.push({
      messageId,
      senderName,
      ...(subject ? { subject: clipChars(subject, MAX_ACTIVITY_CARD_TITLE_CHARS) } : {}),
      body: clipUtf8Bytes(body ?? fallbackBody, MAX_ACTIVITY_CARD_BODY_BYTES),
    });
  }
  return entries;
}

export function buildAgentMailCard(params: {
  itemId: string;
  timestamp: number;
  title: string;
  body: string;
  senderName: string;
  collapsible: boolean;
  targetThreadId?: string;
  mailEntries?: ActivityCardMailEntry[];
}): ActivityCardPayload {
  const subtitle = firstNonEmptyLine(params.body);
  return {
    cardId: `orca-mail:${params.itemId}`,
    cardKind: "agent_mail",
    collapsible: params.collapsible,
    title: clipChars(params.title, MAX_ACTIVITY_CARD_TITLE_CHARS),
    ...(subtitle ? { subtitle } : {}),
    body: clipUtf8Bytes(params.body, MAX_ACTIVITY_CARD_BODY_BYTES),
    timestamp: toIntTimestamp(params.timestamp),
    tone: "neutral",
    senderName: params.senderName,
    ...(params.targetThreadId ? { targetThreadId: params.targetThreadId, actionLabel: "Open worker" } : {}),
    ...(params.mailEntries && params.mailEntries.length > 0 ? { mailEntries: params.mailEntries } : {}),
  };
}
