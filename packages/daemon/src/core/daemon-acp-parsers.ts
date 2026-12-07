import {
  ConfigOption,
  ConfigOptionValue,
  compactDiffTexts,
  DiffContent,
  EventRecord,
  InteractionQuestion,
  InteractionQuestionOption,
  normalizeAgentPath,
  PermissionOption,
  SessionConfigSnapshot,
} from "@kiteon/protocol";
import { JsonRpcNotification } from "../acp/acp-client.js";

const MAX_EARLY_NOTIFICATIONS = 512;
const MAX_EARLY_NOTIFICATION_BYTES = 4 * 1024 * 1024;
const MAX_THREAD_TITLE_CHARS = 160;
const MAX_TOOL_IO_JSON_BYTES = 128 * 1024;
const MAX_DIFF_TEXT_UTF8_BYTES = 64 * 1024;
const MAX_TOTAL_DIFFS_UTF8_BYTES = 256 * 1024;

export const DIFF_PREVIEW_TRUNC_MARKER = "\n... [truncated]";
export const MAX_LIVE_CHUNK_UTF8_BYTES = 512 * 1024;
// Keep sync_batch plaintext compact (2 MiB -> ~2.68 MiB base64 AES-256-GCM) so
// mobile clients decrypt rapidly and rapid tab switches stay well below socket
// backpressure caps on both LAN and Blind Relay paths.
export const MAX_SYNC_BATCH_JSON_BYTES = 2 * 1024 * 1024;

export function sanitizeThreadTitle(raw: string | undefined): string | undefined {
  if (typeof raw !== "string") return undefined;
  const cleaned = raw.replace(/[\x00-\x1f\x7f]+/g, " ").trim();
  if (!cleaned) return undefined;
  if (cleaned.length <= MAX_THREAD_TITLE_CHARS) return cleaned;
  let end = MAX_THREAD_TITLE_CHARS;
  const prev = cleaned.charCodeAt(end - 1);
  if (prev >= 0xd800 && prev <= 0xdbff) {
    end -= 1;
  }
  const clipped = cleaned.slice(0, end).trim();
  return clipped.length > 0 ? clipped : undefined;
}

export class EarlyNotificationBuffer {
  private readonly items: Array<{
    notif: JsonRpcNotification;
    bytes: number;
    sessionUpdate?: string;
    isConfig: boolean;
  }> = [];
  private totalBytes = 0;

  push(notif: JsonRpcNotification): void {
    let bytes = 256;
    try {
      bytes = Buffer.byteLength(JSON.stringify(notif), "utf8");
    } catch {
      return;
    }
    if (bytes > MAX_EARLY_NOTIFICATION_BYTES) {
      return;
    }
    const su =
      notif.method === "session/update" && notif.params?.update && typeof notif.params.update === "object"
        ? (notif.params.update as Record<string, unknown>).sessionUpdate
        : undefined;
    const sessionUpdate = typeof su === "string" ? su : undefined;
    const isConfig =
      sessionUpdate === "config_option_update" ||
      sessionUpdate === "current_mode_update" ||
      sessionUpdate === "available_commands_update";

    // Coalesce repeated mode/commands updates to retain only the latest state.
    if (sessionUpdate === "current_mode_update" || sessionUpdate === "available_commands_update") {
      for (let i = this.items.length - 1; i >= 0; i -= 1) {
        if (this.items[i]!.sessionUpdate === sessionUpdate) {
          this.totalBytes = Math.max(0, this.totalBytes - this.items[i]!.bytes);
          this.items.splice(i, 1);
        }
      }
    }

    while (this.items.length >= MAX_EARLY_NOTIFICATIONS || this.totalBytes + bytes > MAX_EARLY_NOTIFICATION_BYTES) {
      const dropIdx = this.items.findIndex((item) => !item.isConfig);
      if (dropIdx >= 0) {
        const [dropped] = this.items.splice(dropIdx, 1);
        this.totalBytes = Math.max(0, this.totalBytes - dropped!.bytes);
        continue;
      }
      if (!isConfig) {
        return;
      }
      const dropped = this.items.shift();
      if (!dropped) break;
      this.totalBytes = Math.max(0, this.totalBytes - dropped.bytes);
    }

    this.items.push({ notif, bytes, sessionUpdate, isConfig });
    this.totalBytes += bytes;
  }

  values(): JsonRpcNotification[] {
    return this.items.map((item) => item.notif);
  }

  clear(): void {
    this.items.length = 0;
    this.totalBytes = 0;
  }
}

export function extractChunkText(content: unknown): string {
  if (typeof content === "string") return content;
  if (content && typeof content === "object" && typeof (content as Record<string, unknown>).text === "string") {
    return (content as Record<string, unknown>).text as string;
  }
  return "";
}

export function extractNormalizedLocations(rawLocations: unknown): string[] {
  if (!Array.isArray(rawLocations)) return [];
  const out: string[] = [];
  for (const item of rawLocations) {
    if (item && typeof item === "object" && typeof (item as Record<string, unknown>).path === "string") {
      out.push(normalizeAgentPath((item as Record<string, unknown>).path as string));
    }
  }
  return out;
}

export function truncateByUtf8Bytes(text: string, maxBytes: number): string {
  if (Buffer.byteLength(text, "utf8") <= maxBytes) return text;
  // Binary search UTF-16 index whose UTF-8 byte length <= maxBytes without splitting surrogates.
  let lo = 0;
  let hi = text.length;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    let sliceEnd = mid;
    if (sliceEnd > 0) {
      const c = text.charCodeAt(sliceEnd - 1);
      if (c >= 0xd800 && c <= 0xdbff) sliceEnd -= 1;
    }
    if (Buffer.byteLength(text.slice(0, sliceEnd), "utf8") <= maxBytes) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  let end = lo;
  if (end > 0) {
    const c = text.charCodeAt(end - 1);
    if (c >= 0xd800 && c <= 0xdbff) end -= 1;
  }
  return `${text.slice(0, end)}\n... [truncated by Kiteon daemon]`;
}

export function splitTextByUtf8Bytes(text: string, maxBytes: number): string[] {
  if (Buffer.byteLength(text, "utf8") <= maxBytes) return [text];
  const chunks: string[] = [];
  let offset = 0;
  while (offset < text.length) {
    let lo = offset + 1;
    let hi = Math.min(text.length, offset + maxBytes);
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      let candidate = mid;
      const prev = text.charCodeAt(candidate - 1);
      if (prev >= 0xd800 && prev <= 0xdbff && candidate > offset + 1) candidate -= 1;
      if (Buffer.byteLength(text.slice(offset, candidate), "utf8") <= maxBytes) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    let end = lo;
    if (end > offset + 1) {
      const prev = text.charCodeAt(end - 1);
      if (prev >= 0xd800 && prev <= 0xdbff) end -= 1;
    }
    if (end <= offset) end = Math.min(text.length, offset + 1);
    chunks.push(text.slice(offset, end));
    offset = end;
  }
  return chunks;
}

export function boundToolIoValue(value: unknown): unknown {
  let serialized: string | undefined;
  try {
    serialized = JSON.stringify(value);
  } catch {
    return { truncated: true, preview: "[unserializable tool payload]" };
  }
  if (typeof serialized !== "string") return undefined;
  const byteLen = Buffer.byteLength(serialized, "utf8");
  if (byteLen <= MAX_TOOL_IO_JSON_BYTES) return value;
  return {
    truncated: true,
    originalBytes: byteLen,
    preview: serialized.slice(0, 4096),
  };
}

function boundSubagentStep(raw: unknown): Record<string, unknown> | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const s = raw as Record<string, unknown>;
  const id = typeof s.id === "string" ? truncateByUtf8Bytes(s.id, 120) : "";
  const kind = typeof s.kind === "string" ? truncateByUtf8Bytes(s.kind, 32) : "";
  if (!id || !kind) return undefined;
  return {
    id,
    kind,
    ...(typeof s.title === "string" && s.title.trim() ? { title: truncateByUtf8Bytes(s.title, 200) } : {}),
    ...(typeof s.toolKind === "string" && s.toolKind.trim() ? { toolKind: truncateByUtf8Bytes(s.toolKind, 32) } : {}),
    ...(typeof s.status === "string" && s.status.trim() ? { status: truncateByUtf8Bytes(s.status, 40) } : {}),
    ...(typeof s.text === "string" && s.text.trim() ? { text: truncateByUtf8Bytes(s.text, 600) } : {}),
    ...(typeof s.ts === "number" && Number.isFinite(s.ts) ? { ts: s.ts } : {}),
  };
}

export function boundSubagentPayload(sub: Record<string, unknown>): Record<string, unknown> {
  const base: Record<string, unknown> = {
    ...(typeof sub.id === "string" && sub.id.trim() ? { id: truncateByUtf8Bytes(sub.id, 120) } : {}),
    ...(typeof sub.parentSubagentId === "string" && sub.parentSubagentId.trim()
      ? { parentSubagentId: truncateByUtf8Bytes(sub.parentSubagentId, 120) }
      : {}),
    ...(typeof sub.agentType === "string" && sub.agentType.trim()
      ? { agentType: truncateByUtf8Bytes(sub.agentType, 80) }
      : {}),
    ...(typeof sub.title === "string" && sub.title.trim() ? { title: truncateByUtf8Bytes(sub.title, 256) } : {}),
    ...(typeof sub.description === "string" && sub.description.trim()
      ? { description: truncateByUtf8Bytes(sub.description, 320) }
      : {}),
    ...(typeof sub.subtitle === "string" && sub.subtitle.trim()
      ? { subtitle: truncateByUtf8Bytes(sub.subtitle, 240) }
      : {}),
    ...(typeof sub.status === "string" && sub.status.trim() ? { status: truncateByUtf8Bytes(sub.status, 40) } : {}),
    ...(typeof sub.currentActivity === "string" && sub.currentActivity.trim()
      ? { currentActivity: truncateByUtf8Bytes(sub.currentActivity, 240) }
      : {}),
    ...(typeof sub.stepCount === "number" && Number.isFinite(sub.stepCount) && sub.stepCount >= 0
      ? { stepCount: Math.floor(sub.stepCount) }
      : {}),
    ...(typeof sub.startedAt === "number" && Number.isFinite(sub.startedAt) ? { startedAt: sub.startedAt } : {}),
    ...(typeof sub.updatedAt === "number" && Number.isFinite(sub.updatedAt) ? { updatedAt: sub.updatedAt } : {}),
  };

  const full: Record<string, unknown> = {
    ...base,
    ...(typeof sub.prompt === "string" && sub.prompt.trim() ? { prompt: truncateByUtf8Bytes(sub.prompt, 4_096) } : {}),
    ...(typeof sub.result === "string" && sub.result.trim() ? { result: truncateByUtf8Bytes(sub.result, 6_144) } : {}),
  };
  let wasTruncated = sub.truncated === true;
  if (Array.isArray(sub.steps)) {
    const sliced = sub.steps.length > 40 ? sub.steps.slice(-40) : sub.steps;
    if (sub.steps.length > 40) wasTruncated = true;
    const boundedSteps = sliced.map(boundSubagentStep).filter((s): s is Record<string, unknown> => s !== undefined);
    if (boundedSteps.length > 0) {
      full.steps = boundedSteps;
    }
  }
  if (wasTruncated) {
    full.truncated = true;
  }

  let byteLen = MAX_TOOL_IO_JSON_BYTES + 1;
  try {
    byteLen = Buffer.byteLength(JSON.stringify(full), "utf8");
  } catch {
    return { ...base, truncated: true };
  }
  if (byteLen <= MAX_TOOL_IO_JSON_BYTES) {
    return full;
  }
  const compactSteps = Array.isArray(full.steps) ? (full.steps as Record<string, unknown>[]).slice(-8) : [];
  return {
    ...base,
    ...(compactSteps.length > 0 ? { steps: compactSteps } : {}),
    ...(typeof full.result === "string" ? { result: truncateByUtf8Bytes(full.result, 2_048) } : {}),
    truncated: true,
  };
}

function compactOversizedEventForSync(ev: EventRecord, maxBytes: number): EventRecord {
  const payload: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(ev.payload)) {
    if (k === "rawInput" || k === "rawOutput") {
      payload[k] = { truncated: true, reason: "omitted_oversized_sync_payload" };
    } else if (k === "subagent" && v && typeof v === "object" && !Array.isArray(v)) {
      const sub = v as Record<string, unknown>;
      payload[k] = {
        ...(typeof sub.id === "string" ? { id: sub.id } : {}),
        ...(typeof sub.parentSubagentId === "string" ? { parentSubagentId: sub.parentSubagentId } : {}),
        ...(typeof sub.agentType === "string" ? { agentType: sub.agentType } : {}),
        ...(typeof sub.title === "string" ? { title: truncateByUtf8Bytes(sub.title, 256) } : {}),
        ...(typeof sub.description === "string" ? { description: truncateByUtf8Bytes(sub.description, 256) } : {}),
        ...(typeof sub.subtitle === "string" ? { subtitle: truncateByUtf8Bytes(sub.subtitle, 200) } : {}),
        ...(typeof sub.status === "string" ? { status: sub.status } : {}),
        ...(typeof sub.currentActivity === "string"
          ? { currentActivity: truncateByUtf8Bytes(sub.currentActivity, 200) }
          : {}),
        ...(typeof sub.stepCount === "number" ? { stepCount: sub.stepCount } : {}),
        truncated: true,
      };
    } else if (typeof v === "string" && Buffer.byteLength(v, "utf8") > 32 * 1024) {
      payload[k] = truncateByUtf8Bytes(v, 32 * 1024);
    } else if (k === "locations" && Array.isArray(v)) {
      payload[k] = v.slice(0, 32);
    } else if (k === "commands" && Array.isArray(v)) {
      payload[k] = v.slice(0, 64);
    } else if (k === "options" && Array.isArray(v)) {
      payload[k] = v.slice(0, 16);
    } else if (k === "diffs" && Array.isArray(v)) {
      payload[k] = v
        .slice(0, 4)
        .map((d) =>
          d && typeof d === "object"
            ? {
                path:
                  typeof (d as Record<string, unknown>).path === "string" ? (d as Record<string, unknown>).path : "",
                ...(typeof (d as Record<string, unknown>).oldText === "string"
                  ? { oldText: truncateByUtf8Bytes((d as Record<string, unknown>).oldText as string, 16 * 1024) }
                  : {}),
                newText:
                  typeof (d as Record<string, unknown>).newText === "string"
                    ? truncateByUtf8Bytes((d as Record<string, unknown>).newText as string, 16 * 1024)
                    : "",
              }
            : null,
        )
        .filter((x): x is NonNullable<typeof x> => x !== null);
    } else {
      payload[k] = v;
    }
  }
  const compacted: EventRecord = { ...ev, payload };
  if (Buffer.byteLength(JSON.stringify(compacted), "utf8") + 1 <= maxBytes) {
    return compacted;
  }
  // Last-resort guaranteed-small shell so sync_batch never silently drops the latest event.
  return {
    ...ev,
    payload: {
      truncated: true,
      ...(typeof ev.payload.toolCallId === "string" ? { toolCallId: ev.payload.toolCallId } : {}),
      ...(typeof ev.payload.title === "string" ? { title: truncateByUtf8Bytes(ev.payload.title, 512) } : {}),
      ...(typeof ev.payload.status === "string" ? { status: ev.payload.status } : {}),
      ...(typeof ev.payload.text === "string" ? { text: truncateByUtf8Bytes(ev.payload.text, 2048) } : {}),
    },
  };
}

export function boundSyncBatchEvents(events: EventRecord[], maxBytes: number): EventRecord[] {
  if (events.length === 0) return events;
  const selectedReversed: EventRecord[] = [];
  let usedBytes = 0;

  for (let i = events.length - 1; i >= 0; i -= 1) {
    let ev = events[i]!;
    let evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8") + 1;
    if (evBytes > maxBytes) {
      ev = compactOversizedEventForSync(ev, Math.max(4096, maxBytes));
      evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8") + 1;
    }
    if (usedBytes + evBytes > maxBytes) {
      if (selectedReversed.length === 0) {
        // Always include at least the compacted latest event rather than dropping it while advancing latestSeq.
        selectedReversed.push(compactOversizedEventForSync(ev, 4096));
      }
      break;
    }
    selectedReversed.push(ev);
    usedBytes += evBytes;
  }

  selectedReversed.reverse();
  return selectedReversed;
}

export function extractStructuredQuestionsFromInput(
  rawInput: Record<string, unknown> | undefined,
  options: readonly PermissionOption[],
): InteractionQuestion[] {
  if (!rawInput || !Array.isArray(rawInput.questions)) return [];
  const parsed: InteractionQuestion[] = [];
  for (const item of rawInput.questions.slice(0, 16)) {
    if (!item || typeof item !== "object" || Array.isArray(item)) continue;
    const obj = item as Record<string, unknown>;
    const qText =
      typeof obj.question === "string" && obj.question.trim().length > 0
        ? obj.question.trim()
        : typeof obj.prompt === "string" && obj.prompt.trim().length > 0
          ? obj.prompt.trim()
          : "";
    if (!qText) continue;
    const authoritativeOptionIds = new Set(options.map((o) => o.optionId));
    const parsedOpts: InteractionQuestionOption[] = [];
    if (Array.isArray(obj.options)) {
      for (const opt of obj.options.slice(0, 24)) {
        if (typeof opt === "string" && opt.trim().length > 0) {
          parsedOpts.push({ label: truncateByUtf8Bytes(opt.trim(), 400) });
        } else if (opt && typeof opt === "object" && !Array.isArray(opt)) {
          const o = opt as Record<string, unknown>;
          const label =
            typeof o.label === "string" && o.label.trim().length > 0
              ? o.label.trim()
              : typeof o.name === "string" && o.name.trim().length > 0
                ? o.name.trim()
                : typeof o.value === "string" && o.value.trim().length > 0
                  ? o.value.trim()
                  : "";
          if (!label) continue;
          const desc =
            typeof o.description === "string" && o.description.trim().length > 0 ? o.description.trim() : undefined;
          const val = typeof o.value === "string" && o.value.trim().length > 0 ? o.value.trim() : undefined;
          const rawOptId =
            typeof o.optionId === "string" && o.optionId.trim().length > 0 ? o.optionId.trim() : undefined;
          const optId = rawOptId && authoritativeOptionIds.has(rawOptId) ? rawOptId : undefined;
          parsedOpts.push({
            label: truncateByUtf8Bytes(label, 400),
            ...(desc ? { description: truncateByUtf8Bytes(desc, 800) } : {}),
            ...(val ? { value: truncateByUtf8Bytes(val, 400) } : {}),
            ...(optId ? { optionId: truncateByUtf8Bytes(optId, 128) } : {}),
          });
        }
      }
    }
    const id =
      typeof obj.id === "string" && obj.id.trim().length > 0 ? truncateByUtf8Bytes(obj.id.trim(), 128) : undefined;
    const header =
      typeof obj.header === "string" && obj.header.trim().length > 0
        ? truncateByUtf8Bytes(obj.header.trim(), 80)
        : undefined;
    const multiSelect = obj.multiSelect === true || obj.is_multi_select === true;
    const allowOther = obj.allowOther !== false && obj.allow_other !== false;
    parsed.push({
      ...(id ? { id } : {}),
      ...(header ? { header } : {}),
      question: truncateByUtf8Bytes(qText, 1000),
      ...(multiSelect ? { multiSelect: true } : {}),
      ...(!allowOther ? { allowOther: false } : {}),
      options: parsedOpts,
    });
  }

  // Bind structured optionIds from permission options when matching `q:<qIdx>:<optIdx>` or `repaseo:q:<qIdx>:<optIdx>`.
  if (parsed.length > 0 && options.length > 0) {
    for (let qi = 0; qi < parsed.length; qi += 1) {
      const q = parsed[qi]!;
      for (let oi = 0; oi < q.options.length; oi += 1) {
        const opt = q.options[oi]!;
        if (opt.optionId) continue;
        const matched = options.find(
          (po) => po.optionId === `q:${qi}:${oi}` || po.optionId === `repaseo:q:${qi}:${oi}`,
        );
        if (matched) {
          opt.optionId = matched.optionId;
        }
      }
    }
  }
  return parsed;
}

export function extractToolContentText(rawContent: unknown): string | undefined {
  if (!Array.isArray(rawContent)) return undefined;
  const parts: string[] = [];
  let totalBytes = 0;
  for (const item of rawContent) {
    if (!item || typeof item !== "object") continue;
    const obj = item as Record<string, unknown>;
    if (obj.type === "content" && obj.content && typeof obj.content === "object") {
      const inner = obj.content as Record<string, unknown>;
      if (inner.type === "text" && typeof inner.text === "string" && inner.text.length > 0) {
        const remaining = MAX_TOOL_IO_JSON_BYTES - totalBytes;
        if (remaining <= 0) break;
        const piece = truncateByUtf8Bytes(inner.text, remaining);
        parts.push(piece);
        totalBytes += Buffer.byteLength(piece, "utf8") + 1;
      }
    }
  }
  return parts.length > 0 ? parts.join("\n") : undefined;
}

export function extractNormalizedDiffs(rawContent: unknown): DiffContent[] {
  if (!Array.isArray(rawContent)) return [];
  const diffs: DiffContent[] = [];
  let totalBytes = 0;
  for (const item of rawContent) {
    if (!item || typeof item !== "object") continue;
    const obj = item as Record<string, unknown>;
    if (obj.type === "diff" && typeof obj.path === "string" && typeof obj.newText === "string") {
      const compacted = compactDiffTexts(typeof obj.oldText === "string" ? obj.oldText : undefined, obj.newText, {
        contextLines: 5,
        maxChars: 16_384,
      });
      const oldText =
        compacted.oldText !== undefined ? truncateByUtf8Bytes(compacted.oldText, MAX_DIFF_TEXT_UTF8_BYTES) : undefined;
      const newText = truncateByUtf8Bytes(compacted.newText, MAX_DIFF_TEXT_UTF8_BYTES);
      const addedBytes =
        (oldText !== undefined ? Buffer.byteLength(oldText, "utf8") : 0) + Buffer.byteLength(newText, "utf8");
      if (diffs.length > 0 && totalBytes + addedBytes > MAX_TOTAL_DIFFS_UTF8_BYTES) {
        break;
      }
      totalBytes += addedBytes;
      diffs.push({
        path: normalizeAgentPath(obj.path),
        ...(oldText !== undefined ? { oldText } : {}),
        newText,
      });
    }
  }
  return diffs;
}

export function normalizeTitlePaths(title: string): string {
  return title.replace(/\/([A-Za-z]):\//g, (_, drive: string) => `${drive.toUpperCase()}:/`);
}

export function parseConfigOptions(raw: unknown[]): ConfigOption[] {
  const out: ConfigOption[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const obj = item as Record<string, unknown>;
    if (typeof obj.id !== "string" || typeof obj.name !== "string") continue;
    const opts = Array.isArray(obj.options)
      ? obj.options
          .filter(
            (o): o is Record<string, unknown> => typeof o === "object" && o !== null && typeof o.value === "string",
          )
          .map((o) => ({
            value: String(o.value),
            name: String(o.name ?? o.value),
            ...(typeof o.description === "string" ? { description: o.description } : {}),
          }))
      : [];
    out.push({
      id: obj.id,
      name: obj.name,
      ...(typeof obj.category === "string" ? { category: obj.category } : {}),
      currentValue: typeof obj.currentValue === "string" ? obj.currentValue : "",
      options: opts,
    });
  }
  return out;
}

export function mergeConfigOptions(existing: ConfigOption[], incoming: ConfigOption[]): ConfigOption[] {
  if (existing.length === 0) return incoming;
  if (incoming.length === 0) return existing;
  const byId = new Map<string, ConfigOption>();
  for (const opt of existing) {
    byId.set(opt.id, opt);
  }
  for (const opt of incoming) {
    const prev = byId.get(opt.id);
    if (!prev) {
      byId.set(opt.id, opt);
    } else {
      const mergedCategory = opt.category ?? prev.category;
      const isModelOpt = opt.id === "model" || mergedCategory === "model";
      let mergedOptions: ConfigOptionValue[];
      if (opt.options.length === 0) {
        mergedOptions = prev.options;
      } else if (isModelOpt && prev.options.length > 1 && opt.options.length === 1) {
        // Guard against ACP adapters returning only `[currentModel]` on set_config_option.
        const single = opt.options[0]!;
        const idx = prev.options.findIndex((o) => o.value === single.value);
        if (idx >= 0) {
          mergedOptions = prev.options.map((o, i) => (i === idx ? { ...o, ...single } : o));
        } else {
          mergedOptions = [...prev.options, single];
        }
      } else {
        mergedOptions = opt.options;
      }
      byId.set(opt.id, {
        id: opt.id,
        name: opt.name || prev.name,
        ...(mergedCategory ? { category: mergedCategory } : {}),
        currentValue: opt.currentValue || prev.currentValue,
        options: mergedOptions,
      });
    }
  }
  return Array.from(byId.values());
}

export function mergeEarlyConfigNotifications(
  config: SessionConfigSnapshot,
  notifications: JsonRpcNotification[],
): void {
  for (const notif of notifications) {
    if (notif.method !== "session/update") continue;
    const update = notif.params?.update as Record<string, unknown> | undefined;
    if (!update || typeof update !== "object") continue;
    if (update.sessionUpdate === "config_option_update" && Array.isArray(update.configOptions)) {
      config.configOptions = mergeConfigOptions(config.configOptions, parseConfigOptions(update.configOptions));
      const modelOpt = config.configOptions.find((o) => o.id === "model" || o.category === "model");
      if (modelOpt?.currentValue) config.currentModelId = modelOpt.currentValue;
      const modeOpt = config.configOptions.find((o) => o.id === "mode" || o.category === "mode");
      if (modeOpt?.currentValue) config.currentModeId = modeOpt.currentValue;
    } else if (update.sessionUpdate === "current_mode_update" && typeof update.currentModeId === "string") {
      config.currentModeId = update.currentModeId;
    }
  }
}

export function extractEngineModelCatalog(
  config: SessionConfigSnapshot,
  rawSessionRes?: Record<string, unknown>,
): { models: ConfigOptionValue[]; defaultModelId?: string } {
  const models: ConfigOptionValue[] = [];
  const seen = new Set<string>();
  const add = (value: string, name?: string, description?: string) => {
    const cleanVal = value.trim();
    if (!cleanVal || seen.has(cleanVal)) return;
    seen.add(cleanVal);
    models.push({
      value: cleanVal,
      name: name && name.trim().length > 0 ? name.trim() : cleanVal,
      ...(description && description.trim().length > 0 ? { description: description.trim() } : {}),
    });
  };

  const modelOpt = config.configOptions.find((o) => o.id === "model" || o.category === "model");
  if (modelOpt && modelOpt.options.length > 0) {
    // Prefer the canonical `configOptions` model list accepted by `session/set_config_option`
    // rather than merging legacy/duplicate `models.availableModels` tier variants.
    for (const o of modelOpt.options) {
      add(o.value, o.name, o.description);
    }
  }

  const rawModelsObj = rawSessionRes?.models as Record<string, unknown> | undefined;
  if (
    models.length === 0 &&
    rawModelsObj &&
    typeof rawModelsObj === "object" &&
    Array.isArray(rawModelsObj.availableModels)
  ) {
    for (const item of rawModelsObj.availableModels) {
      if (!item || typeof item !== "object") continue;
      const obj = item as Record<string, unknown>;
      const id = typeof obj.modelId === "string" ? obj.modelId : typeof obj.id === "string" ? obj.id : "";
      if (id) {
        add(
          id,
          typeof obj.name === "string" ? obj.name : id,
          typeof obj.description === "string" ? obj.description : undefined,
        );
      }
    }
  }

  const defaultModelId =
    modelOpt?.currentValue ||
    (typeof rawModelsObj?.currentModelId === "string" ? rawModelsObj.currentModelId : undefined) ||
    config.currentModelId;
  if (defaultModelId && !seen.has(defaultModelId)) {
    add(defaultModelId, defaultModelId);
  }
  return {
    models,
    ...(defaultModelId ? { defaultModelId } : {}),
  };
}

export function extractInitialConfig(newSessionRes: Record<string, unknown>): SessionConfigSnapshot {
  const modelsObj = newSessionRes.models as Record<string, unknown> | undefined;
  const modesObj = newSessionRes.modes as Record<string, unknown> | undefined;
  const configOptions = Array.isArray(newSessionRes.configOptions)
    ? parseConfigOptions(newSessionRes.configOptions)
    : [];
  // Synthesize a `model` configOption when an ACP agent reports `models.availableModels` without duplicating it in `configOptions`.
  if (
    !configOptions.some((o) => o.id === "model" || o.category === "model") &&
    modelsObj &&
    typeof modelsObj === "object" &&
    Array.isArray(modelsObj.availableModels) &&
    modelsObj.availableModels.length > 0
  ) {
    const synthesizedOpts: ConfigOptionValue[] = [];
    for (const item of modelsObj.availableModels) {
      if (!item || typeof item !== "object") continue;
      const obj = item as Record<string, unknown>;
      const id = typeof obj.modelId === "string" ? obj.modelId : typeof obj.id === "string" ? obj.id : "";
      if (!id) continue;
      synthesizedOpts.push({
        value: id,
        name: typeof obj.name === "string" ? obj.name : id,
        ...(typeof obj.description === "string" ? { description: obj.description } : {}),
      });
    }
    if (synthesizedOpts.length > 0) {
      configOptions.push({
        id: "model",
        name: "Model",
        category: "model",
        currentValue:
          typeof modelsObj.currentModelId === "string" && modelsObj.currentModelId
            ? modelsObj.currentModelId
            : synthesizedOpts[0]!.value,
        options: synthesizedOpts,
      });
    }
  }
  const modelOpt = configOptions.find((o) => o.id === "model" || o.category === "model");
  const modeOpt = configOptions.find((o) => o.id === "mode" || o.category === "mode");
  const currentModelId =
    typeof modelsObj?.currentModelId === "string" ? modelsObj.currentModelId : modelOpt?.currentValue || undefined;
  const currentModeId =
    typeof modesObj?.currentModeId === "string" ? modesObj.currentModeId : modeOpt?.currentValue || undefined;
  return {
    ...(currentModelId ? { currentModelId } : {}),
    ...(currentModeId ? { currentModeId } : {}),
    configOptions,
    availableCommands: [],
  };
}

export function pathLeaf(canonicalPath: string): string {
  const parts = canonicalPath.split("/").filter(Boolean);
  return parts.length > 0 ? parts[parts.length - 1]! : "Workspace";
}
