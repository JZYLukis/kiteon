import { asRecord, asString } from "@kiteon/bridge-sdk";
import { isUrgentOrcaCardBody } from "./orca-activity-cards.js";
import {
  BOT_QUIET_MARKER,
  codexHeartbeatDisplayText,
  hasToConversationSender,
  isBotItemMailSource,
  isHumanUserMessageBody,
  isNonHumanTurnOpener,
  isQuietBotResult,
  unwrapAntigravityAssistantEchoText,
} from "./orca-orchestration-filter.js";
import { OrcaJournalRenderItem } from "./orca-types.js";

const TERMINAL_TURN_STATES = new Set([
  "completed",
  "done",
  "stopped",
  "interrupted",
  "failed",
  "unverifiable",
]);

const MAX_QUIET_BUFFER_CHARS = 24;
const MARKER_DRESSING_RE = /^[`*_]*/;

function extractRawText(body: Record<string, unknown>): string {
  const blocks = body.blocks;
  if (!Array.isArray(blocks)) return "";
  const parts: string[] = [];
  for (const raw of blocks) {
    const b = asRecord(raw);
    if (b && b.type === "text" && typeof b.text === "string") {
      parts.push(b.text);
    }
  }
  return parts.join("\n");
}

function isTurnOpener(item: OrcaJournalRenderItem): boolean {
  const body = item.body;
  return body.kind === "message" && body.role === "user";
}

function isSettledTurnSlice(slice: readonly OrcaJournalRenderItem[], hasNextOpener: boolean): boolean {
  if (hasNextOpener) return true;
  return slice.some((item) => {
    if (item.body.kind !== "turn") return false;
    const state = asString(item.body.state);
    return state !== undefined && TERMINAL_TURN_STATES.has(state);
  });
}

function shouldSilenceNonHumanTurn(
  slice: readonly OrcaJournalRenderItem[],
  isBotThread: boolean,
): boolean {
  let sawQuietAssistant = false;
  let sawSubstantiveAssistant = false;
  let sawBlockingOrDiff = false;

  for (let i = 1; i < slice.length; i += 1) {
    const body = slice[i]!.body;
    const kind = asString(body.kind);
    if (kind === "error" || kind === "diff" || kind === "approval" || kind === "question" || isUrgentOrcaCardBody(body)) {
      sawBlockingOrDiff = true;
      break;
    }
    if (kind === "message" && body.role === "assistant") {
      const raw = extractRawText(body);
      const hb = codexHeartbeatDisplayText(raw);
      if (hb === null) {
        sawQuietAssistant = true;
        continue;
      }
      const effective = hb !== undefined ? hb : unwrapAntigravityAssistantEchoText(raw);
      const trimmed = effective.trim();
      if (!trimmed) continue;
      if (isQuietBotResult(trimmed)) {
        sawQuietAssistant = true;
      } else {
        sawSubstantiveAssistant = true;
      }
    }
  }

  if (sawBlockingOrDiff || sawSubstantiveAssistant) return false;
  if (sawQuietAssistant) return true;
  return isBotThread;
}

/**
 * Single O(N) pass aligning with `native-chat-quiet-turns.ts`:
 * drops entire settled non-human turns that ended in `NO_REPLY` (or produced
 * zero visible prose in a Bot thread). NEVER silences a turn opened by a human.
 */
export function filterQuietOrcaJournalItems(
  items: readonly OrcaJournalRenderItem[],
  options: { isBotThread: boolean },
): OrcaJournalRenderItem[] {
  if (items.length === 0) return [];
  const slices: OrcaJournalRenderItem[][] = [];
  let current: OrcaJournalRenderItem[] = [];
  for (const item of items) {
    if (isTurnOpener(item) && current.length > 0) {
      slices.push(current);
      current = [];
    }
    current.push(item);
  }
  if (current.length > 0) slices.push(current);

  const out: OrcaJournalRenderItem[] = [];
  for (let s = 0; s < slices.length; s += 1) {
    const slice = slices[s]!;
    const opener = slice[0]!;
    if (!isTurnOpener(opener) || isHumanUserMessageBody(opener.body)) {
      out.push(...slice);
      continue;
    }
    const isNonHuman = isNonHumanTurnOpener(opener.body) || isBotItemMailSource(opener.body.from);
    if (!isNonHuman) {
      out.push(...slice);
      continue;
    }
    const settled = isSettledTurnSlice(slice, s < slices.length - 1);
    if (settled && shouldSilenceNonHumanTurn(slice, options.isBotThread)) {
      if (options.isBotThread && hasToConversationSender(opener.body.from)) {
        out.push(opener);
      }
      continue;
    }
    out.push(...slice);
  }
  return out;
}

function isPotentialQuietPrefix(accumulated: string): boolean {
  const trimmed = accumulated.trimStart();
  if (!trimmed) return true;
  if (trimmed.length > MAX_QUIET_BUFFER_CHARS) return false;
  const bare = trimmed.replace(MARKER_DRESSING_RE, "");
  if (!bare) return true;
  return BOT_QUIET_MARKER.startsWith(bare) || isQuietBotResult(trimmed);
}

/**
 * Per-thread live-stream anti-flicker buffer. Holds back leading chunks of
 * non-human turn assistant messages while the prefix could still turn out to
 * be `NO_REPLY` (or `` `NO_REPLY` `` / `**NO_REPLY**`).
 */
export class OrcaQuietStreamBuffer {
  private activeTurnIsNonHuman = false;
  private readonly buffers = new Map<string, string>();

  noteItem(item: OrcaJournalRenderItem): Array<{ itemId: string; text: string }> {
    const body = item.body;
    if (body.kind === "message" && body.role === "user") {
      const flushed = this.flushAll();
      this.activeTurnIsNonHuman = isNonHumanTurnOpener(body) || isBotItemMailSource(body.from);
      return flushed;
    }
    return [];
  }

  /** Sets `activeTurnIsNonHuman` from a snapshot/reset page without buffering snapshot items. */
  syncTurnFromSnapshot(items: readonly OrcaJournalRenderItem[]): void {
    this.buffers.clear();
    let lastOpenerIsNonHuman = false;
    let settled = true;
    for (const item of items) {
      if (item.body.kind === "message" && item.body.role === "user") {
        lastOpenerIsNonHuman = isNonHumanTurnOpener(item.body) || isBotItemMailSource(item.body.from);
        settled = false;
      } else if (item.body.kind === "turn") {
        const state = asString(item.body.state);
        if (state && TERMINAL_TURN_STATES.has(state)) {
          settled = true;
        }
      }
    }
    this.activeTurnIsNonHuman = !settled && lastOpenerIsNonHuman;
  }

  discard(itemId: string): void {
    this.buffers.delete(itemId);
  }

  get isNonHumanTurn(): boolean {
    return this.activeTurnIsNonHuman;
  }

  filterDelta(itemId: string, delta: string, completed: boolean): string {
    if (!this.activeTurnIsNonHuman) {
      return delta;
    }
    const prev = this.buffers.get(itemId) ?? "";
    const combined = prev + delta;
    if (completed) {
      this.buffers.delete(itemId);
      return isQuietBotResult(combined) ? "" : combined;
    }
    if (isPotentialQuietPrefix(combined)) {
      this.buffers.set(itemId, combined);
      return "";
    }
    this.buffers.delete(itemId);
    return combined;
  }

  /** Flushes any non-quiet pending buffered text (e.g., on turn completion). */
  flushAll(): Array<{ itemId: string; text: string }> {
    const out: Array<{ itemId: string; text: string }> = [];
    for (const [itemId, text] of this.buffers.entries()) {
      if (text.length > 0 && !isQuietBotResult(text)) {
        out.push({ itemId, text });
      }
    }
    this.buffers.clear();
    return out;
  }

  clear(): void {
    this.activeTurnIsNonHuman = false;
    this.buffers.clear();
  }
}
