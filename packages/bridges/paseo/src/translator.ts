import {
  assertStrictWebSocketUrl,
  ConfigOption,
  ConfigOptionValue,
  DiffContent,
  EngineDescriptor,
  EventRecord,
  normalizeAgentPath,
  PendingPermission,
  PermissionOption,
  SessionConfigSnapshot,
  SlashCommandInfo,
  ThreadEventKind,
  ThreadSummary,
} from "@kiteon/protocol";

const MAX_TEXT_CHARS = 32_768;
const MAX_INPUT_FIELD_CHARS = 4_096;
const MAX_INPUT_FIELDS = 24;
// Match DaemonCore's 6 MiB plaintext budget so base64 AES-256-GCM expansion (~1.34x)
// stays safely under the 12 MiB LAN and Blind Relay WebSocket frame limit.
export const MAX_SYNC_BATCH_BYTES = 6 * 1024 * 1024;

export interface PaseoAgentModeLike {
  id: string;
  label?: string;
  description?: string;
}

export interface PaseoSelectOptionLike {
  id: string;
  label?: string;
  description?: string;
  isDefault?: boolean;
}

export interface PaseoModelDefinitionLike {
  id: string;
  label?: string;
  description?: string;
  isDefault?: boolean;
  isSelectable?: boolean;
  contextWindowMaxTokens?: number;
  thinkingOptions?: PaseoSelectOptionLike[];
  defaultThinkingOptionId?: string;
}

export interface PaseoProviderEntryLike {
  provider: string;
  label?: string;
  status?: string;
  enabled?: boolean;
  models?: PaseoModelDefinitionLike[];
  modes?: PaseoAgentModeLike[];
  defaultModeId?: string | null;
  fetchedAt?: string;
}

export interface PaseoPermissionActionLike {
  id: string;
  label?: string;
  behavior?: "allow" | "deny";
}

export interface PaseoPermissionRequestLike {
  id: string;
  name?: string;
  kind?: string;
  title?: string;
  description?: string;
  input?: Record<string, unknown>;
  detail?: Record<string, unknown>;
  actions?: PaseoPermissionActionLike[];
}

export interface PaseoAgentSnapshotLike {
  id: string;
  provider: string;
  cwd: string;
  workspaceId?: string;
  model?: string | null;
  thinkingOptionId?: string | null;
  effectiveThinkingOptionId?: string | null;
  createdAt?: string;
  updatedAt?: string;
  status?: string;
  currentModeId?: string | null;
  availableModes?: PaseoAgentModeLike[];
  pendingPermissions?: PaseoPermissionRequestLike[];
  runtimeInfo?: {
    provider?: string;
    sessionId?: string | null;
    model?: string | null;
    thinkingOptionId?: string | null;
    modeId?: string | null;
  };
  lastUsage?: {
    inputTokens?: number;
    cachedInputTokens?: number;
    outputTokens?: number;
    totalCostUsd?: number;
    contextWindowMaxTokens?: number;
    contextWindowUsedTokens?: number;
  };
  title?: string | null;
  archivedAt?: string | null;
}

export interface PaseoTimelineItemLike {
  type: string;
  text?: string;
  message?: string;
  level?: string;
  callId?: string;
  name?: string;
  status?: string;
  detail?: Record<string, unknown>;
  metadata?: Record<string, unknown>;
  error?: unknown;
  clientMessageId?: string;
  messageId?: string;
}

export function isLoopbackHostname(hostname: string): boolean {
  const lower = hostname.trim().toLowerCase().replace(/^\[|\]$/g, "");
  return lower === "localhost" || lower === "127.0.0.1" || lower === "::1" || lower.endsWith(".localhost");
}

/**
 * Validates the target Paseo daemon WebSocket URL.
 * Rejects non-loopback plaintext `ws://` targets unless `allowInsecureRemote`
 * is explicitly set so local agent traffic and passwords never traverse LAN/WAN unencrypted.
 */
export function validatePaseoTargetUrl(rawUrl: string, allowInsecureRemote = false): string {
  const parsed = assertStrictWebSocketUrl(rawUrl.trim(), "paseoUrl");
  if (parsed.protocol === "ws:" && !isLoopbackHostname(parsed.hostname) && !allowInsecureRemote) {
    throw new Error(
      `Refusing plaintext ws:// connection to non-loopback Paseo host "${parsed.hostname}". Use wss:// or pass allowInsecureRemote explicitly.`,
    );
  }
  return parsed.toString();
}

export function parseIsoTimestampMs(value: string | undefined, fallback = Date.now()): number {
  if (!value) return fallback;
  const parsed = Date.parse(value);
  return Number.isFinite(parsed) ? parsed : fallback;
}

export function clipStringBounded(value: string, maxChars = MAX_TEXT_CHARS): string {
  if (value.length <= maxChars) return value;
  // Avoid splitting a UTF-16 surrogate pair
  let cut = maxChars;
  if (cut > 0) {
    const code = value.charCodeAt(cut - 1);
    if (code >= 0xd800 && code <= 0xdbff) {
      cut -= 1;
    }
  }
  return `${value.slice(0, cut)}\n...[truncated]`;
}

export function sanitizeRawInput(input: unknown): Record<string, unknown> | undefined {
  if (!input || typeof input !== "object" || Array.isArray(input)) return undefined;
  const out: Record<string, unknown> = {};
  let count = 0;
  for (const [key, val] of Object.entries(input as Record<string, unknown>)) {
    if (count >= MAX_INPUT_FIELDS) break;
    if (typeof val === "string") {
      out[key] = clipStringBounded(val, MAX_INPUT_FIELD_CHARS);
    } else if (typeof val === "number" || typeof val === "boolean" || val === null) {
      out[key] = val;
    } else if (val !== undefined) {
      try {
        out[key] = clipStringBounded(JSON.stringify(val), MAX_INPUT_FIELD_CHARS);
      } catch {
        out[key] = String(val);
      }
    }
    count += 1;
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

export function mapPaseoStatusToKiteon(
  status: string | undefined,
  pendingPermissionsCount = 0,
): ThreadSummary["status"] {
  if (pendingPermissionsCount > 0) return "waiting_permission";
  const lower = (status ?? "").toLowerCase();
  if (lower === "running" || lower === "starting" || lower === "initializing" || lower === "busy") {
    return "running";
  }
  if (lower === "error" || lower === "failed") {
    return "error";
  }
  return "idle";
}

export function segmentIdForAgent(agentId: string): string {
  return `paseo_${agentId}`;
}

export function mapPaseoAgentToThreadSummary(
  agent: PaseoAgentSnapshotLike,
  latestSeq: number,
  pendingPermissionsCount?: number,
): ThreadSummary {
  const now = Date.now();
  const createdAt = parseIsoTimestampMs(agent.createdAt, now);
  const updatedAt = parseIsoTimestampMs(agent.updatedAt, createdAt);
  const title = agent.title?.trim() || "Untitled Session";
  const permCount = pendingPermissionsCount ?? agent.pendingPermissions?.length ?? 0;
  return {
    threadId: agent.id,
    title,
    cwd: normalizeAgentPath(agent.cwd || "."),
    activeSegmentId: segmentIdForAgent(agent.id),
    activeEngineId: agent.provider,
    status: mapPaseoStatusToKiteon(agent.status, permCount),
    latestSeq,
    createdAt,
    updatedAt,
  };
}

export function mapPaseoProvidersToEngines(
  entries: readonly PaseoProviderEntryLike[],
  preferredDefaultEngineId?: string,
): { engines: EngineDescriptor[]; defaultEngineId: string } {
  const ready = entries.filter((e) => e.enabled !== false && e.status === "ready");
  const source = ready.length > 0 ? ready : entries.filter((e) => e.enabled !== false && e.status !== "unavailable");

  const defaultEngineId =
    preferredDefaultEngineId && source.some((e) => e.provider === preferredDefaultEngineId)
      ? preferredDefaultEngineId
      : (source[0]?.provider ?? preferredDefaultEngineId ?? "default");

  const engines: EngineDescriptor[] = source.map((entry) => {
    const models: ConfigOptionValue[] = (entry.models ?? [])
      .filter((m) => m.isSelectable !== false && typeof m.id === "string" && m.id.length > 0)
      .map((m) => ({
        value: m.id,
        name: m.label?.trim() || m.id,
        ...(m.description ? { description: m.description } : {}),
      }));
    const defaultModel =
      (entry.models ?? []).find((m) => m.isDefault)?.id ?? models[0]?.value;
    const updatedAt = entry.fetchedAt ? parseIsoTimestampMs(entry.fetchedAt, 0) : 0;

    return {
      id: entry.provider,
      name: entry.label?.trim() || entry.provider,
      isDefault: entry.provider === defaultEngineId,
      ...(models.length > 0 ? { models } : {}),
      ...(defaultModel ? { defaultModelId: defaultModel } : {}),
      ...(updatedAt > 0 ? { modelsUpdatedAt: updatedAt } : {}),
    };
  });

  return { engines, defaultEngineId };
}

export function buildSessionConfigFromAgent(
  agent: PaseoAgentSnapshotLike,
  providerEntry?: PaseoProviderEntryLike,
  commands: readonly SlashCommandInfo[] = [],
): SessionConfigSnapshot {
  const currentModelId = agent.model ?? agent.runtimeInfo?.model ?? undefined;
  const currentModeId =
    agent.currentModeId ?? agent.runtimeInfo?.modeId ?? providerEntry?.defaultModeId ?? undefined;

  const configOptions: ConfigOption[] = [];

  const providerModels = (providerEntry?.models ?? []).filter(
    (m) => m.isSelectable !== false && typeof m.id === "string" && m.id.length > 0,
  );
  if (providerModels.length > 0 || currentModelId) {
    const options: ConfigOptionValue[] = providerModels.map((m) => ({
      value: m.id,
      name: m.label?.trim() || m.id,
      ...(m.description ? { description: m.description } : {}),
    }));
    const activeVal = currentModelId ?? providerModels.find((m) => m.isDefault)?.id ?? options[0]?.value ?? "";
    if (activeVal && !options.some((o) => o.value === activeVal)) {
      options.unshift({ value: activeVal, name: activeVal });
    }
    if (options.length > 0) {
      configOptions.push({
        id: "model",
        name: "Model",
        category: "model",
        currentValue: activeVal || options[0]!.value,
        options,
      });
    }
  }

  const matchedModel = currentModelId
    ? providerModels.find((m) => m.id === currentModelId)
    : providerModels.find((m) => m.isDefault) ?? providerModels[0];

  const thinkingOpts = matchedModel?.thinkingOptions ?? [];
  if (thinkingOpts.length > 0) {
    const options: ConfigOptionValue[] = thinkingOpts.map((opt) => ({
      value: opt.id,
      name: opt.label?.trim() || opt.id,
      ...(opt.description ? { description: opt.description } : {}),
    }));
    const rawThinking =
      agent.thinkingOptionId ??
      agent.effectiveThinkingOptionId ??
      agent.runtimeInfo?.thinkingOptionId ??
      matchedModel?.defaultThinkingOptionId ??
      options[0]!.value;
    const activeThinking = options.some((o) => o.value === rawThinking)
      ? rawThinking!
      : options[0]!.value;
    configOptions.push({
      id: "thought_level",
      name: "Reasoning Level",
      category: "thought_level",
      currentValue: activeThinking,
      options,
    });
  }

  const modesSource =
    agent.availableModes && agent.availableModes.length > 0
      ? agent.availableModes
      : (providerEntry?.modes ?? []);
  if (modesSource.length > 0 || currentModeId) {
    const options: ConfigOptionValue[] = modesSource.map((m) => ({
      value: m.id,
      name: m.label?.trim() || m.id,
      ...(m.description ? { description: m.description } : {}),
    }));
    const activeMode = currentModeId ?? options[0]?.value ?? "";
    if (activeMode && !options.some((o) => o.value === activeMode)) {
      options.push({ value: activeMode, name: activeMode });
    }
    if (options.length > 0) {
      configOptions.push({
        id: "mode",
        name: "Permission Mode",
        category: "mode",
        currentValue: activeMode || options[0]!.value,
        options,
      });
    }
  }

  const contextUsed =
    typeof agent.lastUsage?.contextWindowUsedTokens === "number"
      ? agent.lastUsage.contextWindowUsedTokens
      : undefined;
  const contextSize =
    typeof agent.lastUsage?.contextWindowMaxTokens === "number"
      ? agent.lastUsage.contextWindowMaxTokens
      : typeof matchedModel?.contextWindowMaxTokens === "number"
        ? matchedModel.contextWindowMaxTokens
        : undefined;

  return {
    ...(currentModelId ? { currentModelId } : {}),
    ...(currentModeId ? { currentModeId } : {}),
    configOptions,
    availableCommands: commands.map((c) => ({
      name: c.name,
      ...(c.description ? { description: c.description } : {}),
    })),
    ...(contextUsed !== undefined ? { contextUsed } : {}),
    ...(contextSize !== undefined ? { contextSize } : {}),
  };
}

function normalizeDetailPath(rawPath: unknown): string | undefined {
  if (typeof rawPath !== "string" || !rawPath.trim()) return undefined;
  return normalizeAgentPath(rawPath.trim());
}

function extractToolDetailMetadata(
  name: string,
  detail: Record<string, unknown> | undefined,
  errorVal?: unknown,
): {
  title: string;
  kind: string;
  locations: string[];
  diffs: DiffContent[];
  rawInput?: Record<string, unknown>;
  output?: string;
} {
  const detailType = typeof detail?.type === "string" ? detail.type : "unknown";
  const locations: string[] = [];
  const diffs: DiffContent[] = [];
  let title = name || "Tool";
  let kind = "other";
  let rawInput: Record<string, unknown> | undefined;
  let output: string | undefined;

  if (detailType === "shell") {
    kind = "execute";
    const cmd = typeof detail?.command === "string" ? detail.command.trim() : "";
    title = cmd ? `Shell: ${clipStringBounded(cmd, 120)}` : title;
    rawInput = sanitizeRawInput({ command: cmd, cwd: detail?.cwd });
    if (typeof detail?.output === "string" && detail.output.length > 0) {
      output = clipStringBounded(detail.output);
    }
  } else if (detailType === "read") {
    kind = "read";
    const fp = normalizeDetailPath(detail?.filePath);
    if (fp) {
      locations.push(fp);
      title = `Read ${fp}`;
    }
    rawInput = sanitizeRawInput({ filePath: fp, offset: detail?.offset, limit: detail?.limit });
    if (typeof detail?.content === "string" && detail.content.length > 0) {
      output = clipStringBounded(detail.content);
    }
  } else if (detailType === "edit") {
    kind = "edit";
    const fp = normalizeDetailPath(detail?.filePath);
    if (fp) {
      locations.push(fp);
      title = `Edit ${fp}`;
    }
    if (fp && typeof detail?.newString === "string") {
      diffs.push({
        path: fp,
        ...(typeof detail.oldString === "string" ? { oldText: clipStringBounded(detail.oldString) } : {}),
        newText: clipStringBounded(detail.newString),
      });
    } else if (typeof detail?.unifiedDiff === "string" && detail.unifiedDiff.length > 0) {
      output = clipStringBounded(detail.unifiedDiff);
    }
    rawInput = sanitizeRawInput({ filePath: fp });
  } else if (detailType === "write") {
    kind = "edit";
    const fp = normalizeDetailPath(detail?.filePath);
    if (fp) {
      locations.push(fp);
      title = `Write ${fp}`;
    }
    if (fp && typeof detail?.content === "string") {
      diffs.push({
        path: fp,
        newText: clipStringBounded(detail.content),
      });
    }
    rawInput = sanitizeRawInput({ filePath: fp });
  } else if (detailType === "search") {
    kind = "search";
    const query = typeof detail?.query === "string" ? detail.query.trim() : "";
    title = query ? `Search: ${clipStringBounded(query, 100)}` : title;
    if (Array.isArray(detail?.filePaths)) {
      for (const p of detail.filePaths.slice(0, 16)) {
        const norm = normalizeDetailPath(p);
        if (norm) locations.push(norm);
      }
    }
    rawInput = sanitizeRawInput({ query, toolName: detail?.toolName });
    if (typeof detail?.content === "string" && detail.content.length > 0) {
      output = clipStringBounded(detail.content);
    }
  } else if (detailType === "fetch") {
    kind = "fetch";
    const url = typeof detail?.url === "string" ? detail.url.trim() : "";
    title = url ? `Fetch ${clipStringBounded(url, 100)}` : title;
    rawInput = sanitizeRawInput({ url, prompt: detail?.prompt });
    if (typeof detail?.result === "string" && detail.result.length > 0) {
      output = clipStringBounded(detail.result);
    }
  } else if (detailType === "sub_agent") {
    kind = "other";
    const desc = typeof detail?.description === "string" ? detail.description.trim() : "";
    title = desc ? `Subagent: ${clipStringBounded(desc, 100)}` : title;
    if (typeof detail?.log === "string" && detail.log.length > 0) {
      output = clipStringBounded(detail.log);
    }
  } else if (detailType === "plain_text") {
    const lbl = typeof detail?.label === "string" ? detail.label.trim() : "";
    if (lbl) title = clipStringBounded(lbl, 120);
    if (typeof detail?.text === "string" && detail.text.length > 0) {
      output = clipStringBounded(detail.text);
    }
  } else if (detailType === "plan") {
    title = "Plan";
    if (typeof detail?.text === "string" && detail.text.length > 0) {
      output = clipStringBounded(detail.text);
    }
  } else {
    rawInput = sanitizeRawInput(detail?.input);
    if (typeof detail?.output === "string" && detail.output.length > 0) {
      output = clipStringBounded(detail.output);
    } else if (detail?.output !== undefined && detail?.output !== null) {
      try {
        output = clipStringBounded(JSON.stringify(detail.output));
      } catch {
        output = clipStringBounded(String(detail.output));
      }
    }
  }

  if (errorVal !== undefined && errorVal !== null) {
    const errText =
      typeof errorVal === "string"
        ? errorVal
        : typeof (errorVal as { message?: unknown }).message === "string"
          ? (errorVal as { message: string }).message
          : JSON.stringify(errorVal);
    if (errText && errText.trim().length > 0) {
      output = output ? `${output}\nError: ${clipStringBounded(errText, 4096)}` : clipStringBounded(errText, 4096);
    }
  }

  return { title, kind, locations, diffs, rawInput, output };
}

export function mapPaseoPermissionToKiteon(
  threadId: string,
  perm: PaseoPermissionRequestLike,
  createdAt = Date.now(),
): PendingPermission {
  const meta = extractToolDetailMetadata(perm.title || perm.name || "Permission", perm.detail);
  const options: PermissionOption[] =
    perm.actions && perm.actions.length > 0
      ? perm.actions.map((act) => ({
          optionId: act.id,
          name: act.label?.trim() || act.id,
          kind: act.behavior === "deny" ? "reject_once" : "allow_once",
        }))
      : [
          { optionId: "allow", name: "Allow", kind: "allow_once" },
          { optionId: "deny", name: "Deny", kind: "reject_once" },
        ];

  const rawInput = sanitizeRawInput(perm.input) ?? meta.rawInput;
  return {
    requestId: perm.id,
    threadId,
    segmentId: segmentIdForAgent(threadId),
    title: perm.title?.trim() || meta.title || perm.name || "Permission Request",
    kind: meta.kind,
    ...(meta.locations.length > 0 ? { locations: meta.locations } : {}),
    ...(meta.diffs.length > 0 ? { diffs: meta.diffs } : {}),
    ...(rawInput ? { rawInput } : {}),
    options,
    createdAt,
  };
}

export function mapKiteonPermissionReplyToPaseo(
  outcome: "selected" | "cancelled",
  optionId: string | undefined,
  pending?: PendingPermission,
): { behavior: "allow" | "deny"; selectedActionId?: string; message?: string } {
  if (outcome === "cancelled") {
    return { behavior: "deny", message: "Cancelled by user" };
  }
  const matched = optionId
    ? pending?.options.find((opt) => opt.optionId === optionId)
    : undefined;
  const kind = matched?.kind?.toLowerCase() ?? "";
  const lowerId = (optionId ?? "").toLowerCase();
  const isDeny =
    kind.startsWith("reject") ||
    kind.startsWith("deny") ||
    (!matched && (lowerId === "deny" || lowerId === "reject" || lowerId.startsWith("reject_") || lowerId.startsWith("deny_")));

  const hasCustomActions = Boolean(pending?.options.some((o) => o.optionId !== "allow" && o.optionId !== "deny"));
  return {
    behavior: isDeny ? "deny" : "allow",
    ...(optionId && hasCustomActions ? { selectedActionId: optionId } : {}),
  };
}

export function mapPaseoTimelineItemToEvent(
  item: PaseoTimelineItemLike,
  seenToolCallIds: Set<string>,
): { kind: ThreadEventKind; payload: Record<string, unknown> } | null {
  if (!item || typeof item !== "object" || typeof item.type !== "string") return null;

  switch (item.type) {
    case "user_message": {
      const text = typeof item.text === "string" ? clipStringBounded(item.text) : "";
      return {
        kind: "user_message",
        payload: {
          text,
          ...(typeof item.clientMessageId === "string" ? { clientMessageId: item.clientMessageId } : {}),
        },
      };
    }
    case "reasoning": {
      const text = typeof item.text === "string" ? clipStringBounded(item.text) : "";
      if (!text) return null;
      return {
        kind: "thought_chunk",
        payload: { text },
      };
    }
    case "assistant_message": {
      const text = typeof item.text === "string" ? clipStringBounded(item.text) : "";
      if (!text) return null;
      return {
        kind: "message_chunk",
        payload: { text },
      };
    }
    case "tool_call": {
      const callId = typeof item.callId === "string" && item.callId.length > 0 ? item.callId : `tc_${seenToolCallIds.size + 1}`;
      const alreadySeen = seenToolCallIds.has(callId);
      seenToolCallIds.add(callId);
      const rawStatus = (item.status ?? "running").toLowerCase();
      const status =
        rawStatus === "completed"
          ? "completed"
          : rawStatus === "failed" || rawStatus === "canceled" || rawStatus === "cancelled"
            ? "failed"
            : "in_progress";
      const meta = extractToolDetailMetadata(item.name || "Tool", item.detail, item.error);
      const toolName = typeof item.name === "string" && item.name.trim().length > 0 ? item.name.trim() : undefined;
      return {
        kind: alreadySeen ? "tool_call_update" : "tool_call",
        payload: {
          toolCallId: callId,
          ...(toolName ? { name: toolName } : {}),
          title: meta.title,
          kind: meta.kind,
          status,
          ...(meta.locations.length > 0 ? { locations: meta.locations } : {}),
          ...(meta.diffs.length > 0 ? { diffs: meta.diffs } : {}),
          ...(meta.rawInput ? { rawInput: meta.rawInput } : {}),
          ...(meta.output ? { rawOutput: meta.output } : {}),
        },
      };
    }
    case "error": {
      const message = typeof item.message === "string" ? clipStringBounded(item.message, 4096) : "Agent error";
      return {
        kind: "error",
        payload: { code: "AGENT_ERROR", message },
      };
    }
    case "notification": {
      if (item.level === "error" && typeof item.message === "string" && item.message.trim().length > 0) {
        return {
          kind: "error",
          payload: { code: "AGENT_NOTIFICATION", message: clipStringBounded(item.message, 4096) },
        };
      }
      return null;
    }
    default:
      return null;
  }
}

function compactOversizedEvent(ev: EventRecord, maxBytes: number): EventRecord {
  const payload: Record<string, unknown> = { ...ev.payload, truncated: true };
  if (typeof payload.text === "string") payload.text = clipStringBounded(payload.text, 4096);
  if (typeof payload.rawOutput === "string") payload.rawOutput = clipStringBounded(payload.rawOutput, 4096);
  if ("rawInput" in payload) payload.rawInput = { truncated: true };
  if (Array.isArray(payload.diffs)) {
    payload.diffs = payload.diffs.slice(0, 2).map((d) =>
      d && typeof d === "object"
        ? {
            path: typeof (d as Record<string, unknown>).path === "string" ? (d as Record<string, unknown>).path : "",
            ...(typeof (d as Record<string, unknown>).oldText === "string"
              ? { oldText: clipStringBounded((d as Record<string, unknown>).oldText as string, 2048) }
              : {}),
            newText:
              typeof (d as Record<string, unknown>).newText === "string"
                ? clipStringBounded((d as Record<string, unknown>).newText as string, 2048)
                : "",
          }
        : d,
    );
  }
  const compacted: EventRecord = { ...ev, payload };
  if (Buffer.byteLength(JSON.stringify(compacted), "utf8") <= maxBytes) {
    return compacted;
  }
  return {
    ...ev,
    payload: {
      truncated: true,
      ...(typeof ev.payload.toolCallId === "string" ? { toolCallId: ev.payload.toolCallId } : {}),
      ...(typeof ev.payload.title === "string" ? { title: clipStringBounded(ev.payload.title, 256) } : {}),
      ...(typeof ev.payload.status === "string" ? { status: ev.payload.status } : {}),
      ...(typeof ev.payload.text === "string" ? { text: clipStringBounded(ev.payload.text, 1024) } : {}),
    },
  };
}

/**
 * Ensures `sync_batch.events` stays safely below the 12 MiB E2EE/relay frame limit,
 * keeping the newest events intact and compacting an oversized single event if needed.
 */
export function boundSyncBatchEvents(events: EventRecord[], maxBytes = MAX_SYNC_BATCH_BYTES): EventRecord[] {
  let total = 0;
  const kept: EventRecord[] = [];
  for (let i = events.length - 1; i >= 0; i -= 1) {
    let ev = events[i]!;
    let bytes = Buffer.byteLength(JSON.stringify(ev), "utf8") + 1;
    if (bytes > maxBytes) {
      ev = compactOversizedEvent(ev, Math.max(2048, maxBytes));
      bytes = Buffer.byteLength(JSON.stringify(ev), "utf8") + 1;
    }
    if (total + bytes > maxBytes) {
      if (kept.length === 0) {
        kept.push(compactOversizedEvent(ev, Math.max(2048, maxBytes)));
      }
      break;
    }
    total += bytes;
    kept.push(ev);
  }
  kept.reverse();
  return kept;
}
