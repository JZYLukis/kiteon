import { asRecord, asString, createBridgeError } from "@kiteon/bridge-sdk";
import { ThreadHistoryPage } from "@kiteon/protocol";
import { formatOrcaErrorForLog } from "./orca-rpc-helpers.js";
import {
  BridgedOrcaThread,
  extractCursor,
  orcaCursorsEqual,
} from "./orca-stream.js";
import { filterQuietOrcaJournalItems } from "./orca-quiet-turns.js";
import { translateJournalItem } from "./orca-translator.js";
import { OrcaTransport } from "./orca-transport.js";
import { OrcaJournalRenderItem } from "./orca-types.js";

const MAX_EMPTY_HISTORY_HOPS = 6;

export async function fetchOrcaThreadHistoryPage(params: {
  state: BridgedOrcaThread;
  historyCursor: string;
  syncEpoch?: string;
  transport: OrcaTransport | null;
  isBotThread?: boolean;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}): Promise<ThreadHistoryPage> {
  const { state, historyCursor, syncEpoch, transport, isBotThread, onLog } = params;
  if (syncEpoch !== undefined && syncEpoch !== state.timeline.syncEpoch) {
    throw createBridgeError("SYNC_EPOCH_CHANGED", "Timeline changed while reading older history");
  }
  const beforeSeq = Number(historyCursor);
  if (!Number.isSafeInteger(beforeSeq) || beforeSeq <= 0 || historyCursor !== String(beforeSeq)) {
    throw createBridgeError("INVALID_HISTORY_CURSOR", "Invalid orca history cursor");
  }

  const hasLocalOlder = state.timeline.events.some((ev) => ev.seq < beforeSeq);
  if (!hasLocalOlder && state.hasOlder && state.oldestCursor && transport) {
    let hops = 0;
    while (hops < MAX_EMPTY_HISTORY_HOPS && state.hasOlder && state.oldestCursor) {
      hops += 1;
      const prevCursor = state.oldestCursor;
      let res: unknown;
      try {
        res = await transport.call(
          "agentSession.history",
          {
            sessionId: state.threadId,
            direction: "before",
            cursor: prevCursor,
            limit: 50,
          },
          { timeoutMs: 8_000 },
        );
      } catch (err) {
        onLog?.(
          "warn",
          `Orca agentSession.history failed for ${state.threadId}: ${formatOrcaErrorForLog(err)}`,
        );
        break;
      }
      const resRec = asRecord(res);
      const page = asRecord(resRec?.page) ?? resRec;
      const pageEpoch = asString(page?.epoch);
      if (
        resRec?.ok === false ||
        resRec?.reset !== undefined ||
        asString(page?.direction) === "tail" ||
        (pageEpoch && pageEpoch !== prevCursor.epoch)
      ) {
        state.hasOlder = false;
        state.oldestCursor = undefined;
        onLog?.(
          "warn",
          `Orca agentSession.history epoch reset on ${state.threadId} (expected=${prevCursor.epoch}, got=${pageEpoch ?? "unknown"}); requiring resync`,
        );
        throw createBridgeError("SYNC_EPOCH_CHANGED", "Orca session history epoch reset; resync required");
      }
      const rawItems = Array.isArray(page?.items) ? (page.items as OrcaJournalRenderItem[]) : [];
      const nextOldest = extractCursor(asRecord(asRecord(page?.window)?.oldest));
      const nextHasOlder = page?.hasOlder === true && Boolean(nextOldest) && !orcaCursorsEqual(prevCursor, nextOldest);
      state.oldestCursor = nextOldest;
      state.hasOlder = nextHasOlder;

      if (rawItems.length === 0) {
        if (!nextHasOlder) break;
        continue;
      }

      const sorted = [...rawItems].sort((a, b) =>
        a.sequence !== b.sequence ? a.sequence - b.sequence : (a.sequenceIndex ?? 0) - (b.sequenceIndex ?? 0),
      );
      const filtered = filterQuietOrcaJournalItems(sorted, { isBotThread: isBotThread === true });
      const scratchTexts = new Map<string, string>();
      const translatedEvents = [];
      for (const item of filtered) {
        const translated = translateJournalItem(item, state.threadId, "seg_1", scratchTexts, { isBotThread: isBotThread === true });
        for (const ev of translated.events) {
          translatedEvents.push(ev);
        }
      }
      if (translatedEvents.length > 0) {
        const prepended = state.timeline.prependEvents(translatedEvents);
        if (prepended.length === 0) {
          // Hit seq=1 floor or retention cap; stop paginating upstream.
          state.hasOlder = false;
        }
        break;
      }
      if (!nextHasOlder) break;
    }
  }

  const page = state.timeline.buildHistoryPage({
    threadId: state.threadId,
    historyCursor,
    clientSyncEpoch: syncEpoch,
    label: "orca",
  });
  if (!page.hasOlder && state.hasOlder && state.oldestCursor) {
    if (page.events.length > 0 && page.events[0]!.seq > 1) {
      return {
        ...page,
        hasOlder: true,
        nextCursor: String(page.events[0]!.seq),
      };
    }
    if (page.events.length === 0 && beforeSeq > 1) {
      return {
        ...page,
        hasOlder: true,
        nextCursor: historyCursor,
      };
    }
  }
  return page;
}
