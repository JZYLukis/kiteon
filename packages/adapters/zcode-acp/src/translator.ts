import {
  AcpAvailableCommand,
  AcpConfigOption,
  AcpContentBlock,
  AcpModeInfo,
  AcpPermissionOption,
  AcpPermissionOutcome,
  AcpPermissionRequestParams,
  AcpSessionUpdate,
  AcpStopReason,
  AcpToolContentItem,
  extractToolMetadata,
  normalizeAgentPath,
  resolveWorkspacePath,
} from "@kiteon/adapter-sdk";
import {
  ZCodeAvailableModel,
  ZCodeModelRef,
  ZCodeSessionSnapshot,
} from "./zcode-client.js";

export const ZCODE_AVAILABLE_MODES: readonly AcpModeInfo[] = [
  { id: "build", name: "Build", description: "Balanced coding mode with file edits and commands" },
  { id: "edit", name: "Edit", description: "Auto-approve workspace edits, prompt on sensitive commands" },
  { id: "plan", name: "Plan", description: "Read-only planning and architecture exploration" },
  { id: "guarded", name: "Guarded", description: "Guarded execution with safety checks" },
  { id: "yolo", name: "YOLO", description: "Autonomous execution without interactive prompts" },
  { id: "auto", name: "Auto", description: "Automatic mode selection" },
] as const;

export interface TranslatedSessionConfig {
  modes: {
    currentModeId: string;
    availableModes: AcpModeInfo[];
  };
  configOptions: AcpConfigOption[];
  availableCommands: AcpAvailableCommand[];
  availableModels: ZCodeAvailableModel[];
  currentModel?: ZCodeModelRef;
  currentReasoningLevel?: string;
  contextWindow: number;
  contextUsed: number;
}

export function formatModelConfigValue(ref: { providerId: string; modelId: string }): string {
  return `${ref.providerId}/${ref.modelId}`;
}

export function parseModelConfigValue(value: string): { providerId: string; modelId: string } | null {
  const slashIdx = value.indexOf("/");
  if (slashIdx <= 0 || slashIdx >= value.length - 1) return null;
  const providerId = value.slice(0, slashIdx).trim();
  const modelId = value.slice(slashIdx + 1).trim();
  if (!providerId || !modelId) return null;
  return { providerId, modelId };
}

function findMatchingModel(
  available: ZCodeAvailableModel[],
  current: ZCodeModelRef | undefined,
): ZCodeAvailableModel | undefined {
  if (!current) return available[0];
  return (
    available.find(
      (m) => m.ref.providerId === current.providerId && m.ref.modelId === current.modelId,
    ) ?? available[0]
  );
}

function mergeAvailableModels(
  incoming: ZCodeAvailableModel[] | undefined,
  fallback: ZCodeAvailableModel[] | undefined,
): ZCodeAvailableModel[] {
  const prev = fallback ?? [];
  if (!incoming || incoming.length === 0) return prev;
  // `zcode app-server` may return a collapsed singleton `[currentModel]` array
  // on `session/setModel` or `state.updated`. Preserve the full catalog while
  // refreshing metadata for that model instead of discarding the other models.
  if (prev.length > 1 && incoming.length === 1) {
    const single = incoming[0]!;
    const idx = prev.findIndex(
      (m) => m.ref.providerId === single.ref.providerId && m.ref.modelId === single.ref.modelId,
    );
    if (idx >= 0) {
      const merged = [...prev];
      merged[idx] = { ...prev[idx]!, ...single };
      return merged;
    }
    return [...prev, single];
  }
  return incoming;
}

/**
 * Translates a ZCode session snapshot (`session/create`, `session/resume`,
 * `session/setMode`, `session/setModel`, or `state.updated` patch) into
 * standard ACP `modes`, `configOptions`, `availableCommands`, and context stats.
 */
export function buildAcpConfigFromSnapshot(
  snapshot: ZCodeSessionSnapshot,
  fallback?: Partial<TranslatedSessionConfig>,
): TranslatedSessionConfig {
  const currentModeId =
    snapshot.settings?.mode?.current ??
    snapshot.session?.mode ??
    snapshot.projection?.mode ??
    fallback?.modes?.currentModeId ??
    "build";

  const availableModels = mergeAvailableModels(
    snapshot.settings?.model?.available,
    fallback?.availableModels,
  );
  const currentModel =
    snapshot.settings?.model?.current ??
    snapshot.session?.model ??
    fallback?.currentModel;

  const matchedModel = findMatchingModel(availableModels, currentModel);

  const rawReasoningLevels =
    snapshot.settings?.thoughtLevel?.enabled === false
      ? []
      : (snapshot.settings?.thoughtLevel?.available && snapshot.settings.thoughtLevel.available.length > 0
          ? snapshot.settings.thoughtLevel.available
          : (matchedModel?.reasoning?.levels ?? []));

  const sameModelAsFallback =
    currentModel !== undefined &&
    fallback?.currentModel !== undefined &&
    currentModel.providerId === fallback.currentModel.providerId &&
    currentModel.modelId === fallback.currentModel.modelId;

  const candidateReasoningLevel =
    snapshot.settings?.thoughtLevel?.current ??
    currentModel?.options?.reasoningLevel ??
    (sameModelAsFallback
      ? (fallback?.currentReasoningLevel ?? matchedModel?.reasoning?.defaultLevel)
      : (matchedModel?.reasoning?.defaultLevel ?? fallback?.currentReasoningLevel));

  const currentReasoningLevel =
    rawReasoningLevels.length === 0
      ? undefined
      : (candidateReasoningLevel && rawReasoningLevels.some((l) => l.value === candidateReasoningLevel)
          ? candidateReasoningLevel
          : (matchedModel?.reasoning?.defaultLevel &&
              rawReasoningLevels.some((l) => l.value === matchedModel.reasoning?.defaultLevel)
              ? matchedModel.reasoning.defaultLevel
              : rawReasoningLevels[0]!.value));

  const configOptions: AcpConfigOption[] = [];

  if (availableModels.length > 0) {
    const options = availableModels.map((m) => ({
      value: formatModelConfigValue(m.ref),
      name: m.providerLabel ? `${m.label ?? m.ref.modelId} (${m.providerLabel})` : (m.label ?? m.ref.modelId),
    }));
    const currentValue = currentModel
      ? formatModelConfigValue(currentModel)
      : options[0]!.value;
    if (!options.some((o) => o.value === currentValue) && currentModel) {
      options.unshift({ value: currentValue, name: currentModel.modelId });
    }
    configOptions.push({
      id: "model",
      name: "Model",
      category: "model",
      type: "select",
      currentValue,
      options,
    });
  } else if (currentModel) {
    const val = formatModelConfigValue(currentModel);
    configOptions.push({
      id: "model",
      name: "Model",
      category: "model",
      type: "select",
      currentValue: val,
      options: [{ value: val, name: currentModel.modelId }],
    });
  }

  if (rawReasoningLevels.length > 0 && currentReasoningLevel) {
    const options = rawReasoningLevels.map((lvl) => ({
      value: lvl.value,
      name: lvl.label ?? lvl.value,
    }));
    configOptions.push({
      id: "thought_level",
      name: "Reasoning Level",
      category: "thought_level",
      type: "select",
      currentValue: currentReasoningLevel,
      options,
    });
  }

  const modeList = ZCODE_AVAILABLE_MODES.some((m) => m.id === currentModeId)
    ? [...ZCODE_AVAILABLE_MODES]
    : [...ZCODE_AVAILABLE_MODES, { id: currentModeId, name: currentModeId }];

  configOptions.push({
    id: "mode",
    name: "Permission Mode",
    category: "mode",
    type: "select",
    currentValue: currentModeId,
    options: modeList.map((m) => ({
      value: m.id,
      name: m.name,
      ...(m.description ? { description: m.description } : {}),
    })),
  });

  const availableCommands: AcpAvailableCommand[] =
    snapshot.slashCommands !== undefined
      ? snapshot.slashCommands
          .filter((cmd) => typeof cmd.name === "string" && cmd.name.trim().length > 0)
          .map((cmd) => ({
            name: cmd.name.trim(),
            description: cmd.description ?? "",
            ...(cmd.inputHint ? { input: { hint: cmd.inputHint } } : {}),
          }))
      : (fallback?.availableCommands ?? []);

  const contextWindow =
    matchedModel?.contextWindow ??
    snapshot.projection?.contextWindow ??
    fallback?.contextWindow ??
    200_000;
  const contextUsed = snapshot.projection?.contextUsed ?? fallback?.contextUsed ?? 0;

  return {
    modes: {
      currentModeId,
      availableModes: modeList,
    },
    configOptions,
    availableCommands,
    availableModels,
    currentModel,
    currentReasoningLevel,
    contextWindow,
    contextUsed,
  };
}

export function translateAcpPromptBlocks(blocks: AcpContentBlock[]): {
  content: string;
  attachments: Array<Record<string, unknown>>;
} {
  const textParts: string[] = [];
  const attachments: Array<Record<string, unknown>> = [];

  for (const block of blocks) {
    if (block.type === "text" && typeof block.text === "string") {
      textParts.push(block.text);
    } else if (block.type === "image" && typeof block.mimeType === "string" && typeof block.data === "string") {
      attachments.push({
        type: "image",
        mimeType: block.mimeType,
        data: block.data,
      });
    } else if (block.type === "resource_link" && typeof block.uri === "string") {
      textParts.push(`[Resource: ${typeof block.name === "string" ? block.name : block.uri}](${block.uri})`);
    }
  }

  return {
    content: textParts.join("\n").trim(),
    attachments,
  };
}

export interface SessionToolTracker {
  titleById: Map<string, string>;
  kindById: Map<string, string>;
}

function normalizeToolToken(name: string): string {
  return name.trim().toLowerCase().replace(/[^a-z0-9]+/g, "");
}

function isSubagentToolName(toolName: string): boolean {
  const token = normalizeToolToken(toolName);
  if (token === "taskoutput" || token === "taskstop" || token === "tasklist" || token === "taskget") {
    return false;
  }
  return (
    token === "agent" ||
    token === "task" ||
    token === "subagent" ||
    token === "invokesubagent" ||
    token === "dispatchagent" ||
    token === "createagent" ||
    token === "spawnagent"
  );
}

function inferToolKind(toolName: string): string {
  const lower = toolName.trim().toLowerCase();
  const token = normalizeToolToken(lower);
  if (isSubagentToolName(lower)) return "subagent";
  if (
    token === "todowrite" ||
    token === "todoread" ||
    token === "updateplan" ||
    token === "taskcreate" ||
    token === "taskupdate"
  ) {
    return "todo";
  }
  if (token === "websearch" || (lower.includes("web") && lower.includes("search"))) return "web_search";
  if (lower.includes("web") || lower.includes("fetch")) return "fetch";
  if (lower.includes("write") || lower.includes("edit") || lower.includes("replace")) return "edit";
  if (lower.includes("grep") || lower.includes("glob") || lower.includes("search")) return "search";
  if (lower.includes("read")) return "read";
  if (lower.includes("bash") || lower.includes("shell") || lower.includes("exec") || lower.includes("terminal")) {
    return "execute";
  }
  return "other";
}

function readInputString(input: Record<string, unknown> | undefined, keys: readonly string[]): string | undefined {
  if (!input) return undefined;
  for (const key of keys) {
    const val = input[key];
    if (typeof val === "string" && val.trim().length > 0) {
      return val.trim();
    }
  }
  return undefined;
}

function buildToolTitle(toolName: string, input: Record<string, unknown> | undefined, locations: Array<{ path: string }>): string {
  const kind = inferToolKind(toolName);
  if (kind === "subagent") {
    const agentType = readInputString(input, ["subagent_type", "subAgentType", "role", "type"]);
    const prompt = readInputString(input, ["prompt", "message", "instruction"]);
    const firstPromptLine = prompt?.split(/\r?\n/).find((l) => l.trim().length > 0)?.trim();
    const desc = readInputString(input, ["description", "title", "task"]) ?? firstPromptLine;
    const clippedDesc = desc && desc.length > 96 ? `${desc.slice(0, 93)}...` : desc;
    if (agentType && clippedDesc) return `${agentType}: ${clippedDesc}`;
    if (clippedDesc) return clippedDesc;
    if (agentType) return agentType;
    return toolName || "Agent";
  }
  if (locations.length > 0) {
    return `${toolName} ${locations[0]!.path}`;
  }
  if (input && typeof input.command === "string" && input.command.trim().length > 0) {
    const cmd = input.command.trim().replace(/\s+/g, " ");
    return `${toolName}: ${cmd.length > 80 ? `${cmd.slice(0, 77)}...` : cmd}`;
  }
  const url = readInputString(input, ["url", "uri"]);
  if (url) {
    return `${toolName} ${url.length > 96 ? `${url.slice(0, 93)}...` : url}`;
  }
  const query = readInputString(input, ["query", "pattern"]);
  if (query) {
    const compact = query.replace(/\s+/g, " ");
    return `${toolName}: ${compact.length > 80 ? `${compact.slice(0, 77)}...` : compact}`;
  }
  if (normalizeToolToken(toolName) === "taskoutput") {
    const taskDesc = readInputString(input, ["description", "task_id", "taskId"]);
    if (taskDesc) return `${toolName}: ${taskDesc.length > 80 ? `${taskDesc.slice(0, 77)}...` : taskDesc}`;
  }
  return toolName || "Tool";
}

export function mapZCodeResultTypeToStopReason(resultType: unknown, wasCancelled: boolean): AcpStopReason {
  if (wasCancelled) return "cancelled";
  if (typeof resultType === "string") {
    const lower = resultType.toLowerCase();
    if (lower.includes("cancel") || lower.includes("abort") || lower.includes("stop")) return "cancelled";
    if (lower.includes("max_token") || lower.includes("length")) return "max_tokens";
    if (lower.includes("refus") || lower.includes("deny")) return "refusal";
  }
  return "end_turn";
}

export interface TranslatedEventResult {
  updates: AcpSessionUpdate[];
  turnCompleted?: {
    stopReason: AcpStopReason;
    errorMessage?: string;
  };
}

/**
 * Translates a single `session/event` notification from `zcode app-server`
 * into zero or more standard ACP `session/update` notifications plus an
 * optional turn completion signal.
 */
export function translateZCodeSessionEvent(
  eventParams: Record<string, unknown>,
  workspaceCwd: string,
  contextWindow: number,
  tracker: SessionToolTracker,
  wasCancelled: boolean,
  readExistingFile?: (normalizedPath: string, hostPath: string) => string | undefined,
): TranslatedEventResult {
  const type = typeof eventParams.type === "string" ? eventParams.type : "";
  const payload =
    typeof eventParams.payload === "object" && eventParams.payload !== null && !Array.isArray(eventParams.payload)
      ? (eventParams.payload as Record<string, unknown>)
      : {};

  const updates: AcpSessionUpdate[] = [];

  switch (type) {
    case "session.titleUpdated": {
      if (typeof payload.title === "string" && payload.title.trim().length > 0) {
        updates.push({
          sessionUpdate: "session_info_update",
          title: payload.title.trim(),
        });
      }
      return { updates };
    }

    case "session.updated": {
      if (typeof payload.mode === "string" && payload.mode.length > 0) {
        updates.push({
          sessionUpdate: "current_mode_update",
          currentModeId: payload.mode,
        });
      }
      return { updates };
    }

    case "model.streaming": {
      const kind = typeof payload.kind === "string" ? payload.kind : "";
      const delta = typeof payload.delta === "string" ? payload.delta : "";

      if (kind === "reasoning_delta" && delta.length > 0) {
        updates.push({
          sessionUpdate: "agent_thought_chunk",
          content: { type: "text", text: delta },
        });
      } else if (kind === "text_delta" && delta.length > 0) {
        updates.push({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: delta },
        });
      } else if (kind === "tool_call") {
        const toolCallId = typeof payload.toolCallId === "string" ? payload.toolCallId : `tool_${Date.now()}`;
        const toolName = typeof payload.toolName === "string" ? payload.toolName : "Tool";
        const input =
          typeof payload.input === "object" && payload.input !== null && !Array.isArray(payload.input)
            ? (payload.input as Record<string, unknown>)
            : undefined;
        const meta = extractToolMetadata(toolName, input, workspaceCwd, readExistingFile);
        const title = buildToolTitle(toolName, input, meta.locations);
        const toolKind = inferToolKind(toolName);
        if (tracker.titleById.size >= 2000) {
          tracker.titleById.clear();
          tracker.kindById.clear();
        }
        tracker.titleById.set(toolCallId, title);
        tracker.kindById.set(toolCallId, toolKind);

        const content: AcpToolContentItem[] = [...meta.diffs];
        updates.push({
          sessionUpdate: "tool_call",
          toolCallId,
          title,
          kind: toolKind,
          status: "pending",
          ...(meta.locations.length > 0 ? { locations: meta.locations } : {}),
          ...(content.length > 0 ? { content } : {}),
          ...(input ? { rawInput: input } : {}),
        });
      }
      return { updates };
    }

    case "tool.updated": {
      const kind = typeof payload.kind === "string" ? payload.kind : "";
      const toolCallId = typeof payload.toolCallId === "string" ? payload.toolCallId : "";
      if (!toolCallId) return { updates };

      const toolName = typeof payload.toolName === "string" ? payload.toolName : undefined;
      const existingTitle = tracker.titleById.get(toolCallId) ?? toolName;
      const existingKind = tracker.kindById.get(toolCallId) ?? (toolName ? inferToolKind(toolName) : undefined);

      if (kind === "scheduled" || kind === "started") {
        updates.push({
          sessionUpdate: "tool_call_update",
          toolCallId,
          ...(existingTitle ? { title: existingTitle } : {}),
          ...(existingKind ? { kind: existingKind } : {}),
          status: "in_progress",
        });
      } else if (kind === "result") {
        tracker.titleById.delete(toolCallId);
        tracker.kindById.delete(toolCallId);
        const resObj =
          typeof payload.result === "object" && payload.result !== null && !Array.isArray(payload.result)
            ? (payload.result as Record<string, unknown>)
            : {};
        const success = resObj.success !== false;
        const outputText = typeof resObj.content === "string" ? resObj.content : undefined;
        const boundedOutput = outputText ? truncateHistoryText(outputText, MAX_HISTORY_TOOL_OUTPUT_CHARS) : undefined;
        updates.push({
          sessionUpdate: "tool_call_update",
          toolCallId,
          ...(existingTitle ? { title: existingTitle } : {}),
          ...(existingKind ? { kind: existingKind } : {}),
          status: success ? "completed" : "failed",
          ...(boundedOutput
            ? {
                content: [{ type: "content", content: { type: "text", text: boundedOutput } }],
                rawOutput: boundedOutput,
              }
            : {}),
        });
      }
      return { updates };
    }

    case "turn.completed": {
      const usage =
        typeof payload.usage === "object" && payload.usage !== null && !Array.isArray(payload.usage)
          ? (payload.usage as Record<string, unknown>)
          : undefined;
      const totalTokens =
        typeof usage?.totalTokens === "number"
          ? usage.totalTokens
          : typeof payload.tokenCount === "number"
            ? payload.tokenCount
            : undefined;
      if (totalTokens !== undefined && totalTokens >= 0) {
        updates.push({
          sessionUpdate: "usage_update",
          used: totalTokens,
          size: contextWindow,
        });
      }
      return {
        updates,
        turnCompleted: {
          stopReason: mapZCodeResultTypeToStopReason(payload.resultType, wasCancelled),
        },
      };
    }

    case "turn.cancelled":
    case "turn.stopped":
      return {
        updates,
        turnCompleted: { stopReason: "cancelled" },
      };

    case "turn.failed":
    case "turn.error": {
      const message =
        typeof payload.message === "string"
          ? payload.message
          : typeof payload.error === "string"
            ? payload.error
            : "Turn failed";
      return {
        updates,
        turnCompleted: {
          stopReason: wasCancelled ? "cancelled" : "refusal",
          errorMessage: message,
        },
      };
    }

    default:
      return { updates };
  }
}

const MAX_HISTORY_TOOL_OUTPUT_CHARS = 8_000;
const MAX_HISTORY_TEXT_CHARS = 64_000;
const MAX_HISTORY_RAWINPUT_FIELD_CHARS = 4_000;
const MAX_HISTORY_RAWINPUT_JSON_CHARS = 12_000;

function isHiddenHistoryRecord(record: Record<string, unknown> | undefined): boolean {
  if (!record) return false;
  if (record.synthetic === true || record.ignored === true) return true;
  const vis = typeof record.visibility === "string" ? record.visibility.trim().toLowerCase() : "";
  return vis === "model-only" || vis === "hidden" || vis === "internal";
}

function truncateHistoryText(text: string, maxChars: number): string {
  if (text.length <= maxChars) return text;
  return `${text.slice(0, maxChars)}\n...[truncated]`;
}

const FORBIDDEN_ZCODE_KEYS = new Set(["__proto__", "constructor", "prototype"]);

function boundHistoryRawInput(input: Record<string, unknown> | undefined): Record<string, unknown> | undefined {
  if (!input) return undefined;
  const bounded: Record<string, unknown> = {};
  for (const [key, val] of Object.entries(input)) {
    if (FORBIDDEN_ZCODE_KEYS.has(key)) continue;
    if (typeof val === "string") {
      bounded[key] = truncateHistoryText(val, MAX_HISTORY_RAWINPUT_FIELD_CHARS);
    } else if (typeof val === "number" || typeof val === "boolean" || val === null) {
      bounded[key] = val;
    } else if (Array.isArray(val)) {
      bounded[key] = val.slice(0, 20).map((item) =>
        typeof item === "string" ? truncateHistoryText(item, 500) : item,
      );
    }
  }
  try {
    if (JSON.stringify(bounded).length > MAX_HISTORY_RAWINPUT_JSON_CHARS) {
      return undefined;
    }
  } catch {
    return undefined;
  }
  return Object.keys(bounded).length > 0 ? bounded : undefined;
}

function extractHistoryToolOutput(
  state: Record<string, unknown> | undefined,
  part: Record<string, unknown>,
): string | undefined {
  if (typeof state?.output === "string" && state.output.length > 0) return state.output;
  if (typeof part.output === "string" && part.output.length > 0) return part.output;
  const errVal = state?.error ?? part.error;
  if (typeof errVal === "string" && errVal.length > 0) return errVal;
  if (typeof errVal === "object" && errVal !== null && !Array.isArray(errVal)) {
    const msg = (errVal as Record<string, unknown>).message;
    if (typeof msg === "string" && msg.length > 0) return msg;
  }
  return undefined;
}

function normalizeHistoryTitlePaths(rawTitle: string): string {
  // Normalize embedded Windows drive paths (e.g. `Read C:\proj\a.ts` or `/C:/proj/a.ts`)
  return rawTitle
    .replace(/\/([A-Za-z]):\//g, "$1:/")
    .replace(/([A-Za-z]:\\[^\s"'`]+)/g, (match) => normalizeAgentPath(match));
}

function mapHistoryToolStatus(rawStatus: unknown): "pending" | "in_progress" | "completed" | "failed" {
  if (typeof rawStatus !== "string") return "completed";
  const lower = rawStatus.trim().toLowerCase();
  if (
    lower === "error" ||
    lower === "failed" ||
    lower === "denied" ||
    lower === "rejected" ||
    lower === "cancelled" ||
    lower === "canceled"
  ) {
    return "failed";
  }
  if (lower === "running" || lower === "in_progress") return "in_progress";
  if (lower === "pending") return "pending";
  return "completed";
}

/**
 * Translates persisted ZCode `messages` returned by `session/resume` into
 * standard ACP `session/update` replay chunks for `session/load`.
 *
 * Supports both nested ZCode persisted entries (`{ info: { role, synthetic, visibility }, parts }`)
 * and flat message records (`{ role, parts | content }`). Internal synthetic and
 * model-only/hidden messages and parts are excluded from user-facing timeline replay.
 */
export function translateZCodeHistoryMessages(
  messages: Array<Record<string, unknown>> | undefined,
  workspaceCwd: string,
): AcpSessionUpdate[] {
  if (!Array.isArray(messages) || messages.length === 0) return [];
  const updates: AcpSessionUpdate[] = [];
  const seenToolCallIds = new Set<string>();

  const claimUniqueToolCallId = (rawId: string): string => {
    if (!seenToolCallIds.has(rawId)) {
      seenToolCallIds.add(rawId);
      return rawId;
    }
    let suffix = 2;
    while (seenToolCallIds.has(`${rawId}#${suffix}`)) {
      suffix += 1;
    }
    const unique = `${rawId}#${suffix}`;
    seenToolCallIds.add(unique);
    return unique;
  };

  for (const rawMsg of messages) {
    if (typeof rawMsg !== "object" || rawMsg === null || Array.isArray(rawMsg)) continue;
    const msg = rawMsg as Record<string, unknown>;
    const info =
      typeof msg.info === "object" && msg.info !== null && !Array.isArray(msg.info)
        ? (msg.info as Record<string, unknown>)
        : undefined;
    if (isHiddenHistoryRecord(info) || isHiddenHistoryRecord(msg)) continue;

    const role =
      typeof info?.role === "string"
        ? info.role
        : typeof msg.role === "string"
          ? msg.role
          : "";
    if (role !== "user" && role !== "assistant") continue;

    const parts = Array.isArray(msg.parts)
      ? msg.parts
      : Array.isArray(msg.content)
        ? msg.content
        : typeof msg.content === "string"
          ? [{ type: "text", text: msg.content }]
          : [];

    for (const rawPart of parts) {
      if (typeof rawPart !== "object" || rawPart === null || Array.isArray(rawPart)) continue;
      const part = rawPart as Record<string, unknown>;
      if (isHiddenHistoryRecord(part)) continue;
      const partType = typeof part.type === "string" ? part.type : "";
      if (
        partType === "step-start" ||
        partType === "step-finish" ||
        partType === "timeline" ||
        partType === "compaction"
      ) {
        continue;
      }

      const rawText =
        typeof part.text === "string"
          ? part.text
          : typeof part.content === "string"
            ? part.content
            : "";
      const text = rawText.length > 0 ? truncateHistoryText(rawText, MAX_HISTORY_TEXT_CHARS) : "";

      if (role === "user") {
        if ((partType === "text" || partType === "input_text" || partType === "") && text.length > 0) {
          updates.push({
            sessionUpdate: "user_message_chunk",
            content: { type: "text", text },
          });
        }
        continue;
      }

      if ((partType === "reasoning" || partType === "thinking") && text.length > 0) {
        updates.push({
          sessionUpdate: "agent_thought_chunk",
          content: { type: "text", text },
        });
      } else if ((partType === "text" || partType === "") && text.length > 0) {
        updates.push({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text },
        });
      } else if (partType === "tool" || partType === "tool_call" || partType === "tool-call") {
        const state =
          typeof part.state === "object" && part.state !== null && !Array.isArray(part.state)
            ? (part.state as Record<string, unknown>)
            : undefined;
        const baseToolCallId =
          typeof part.callId === "string" && part.callId.length > 0
            ? part.callId
            : typeof part.toolCallId === "string" && part.toolCallId.length > 0
              ? part.toolCallId
              : typeof part.id === "string" && part.id.length > 0
                ? part.id
                : `hist_tool_${updates.length}`;
        const toolCallId = claimUniqueToolCallId(baseToolCallId);
        const toolName =
          typeof part.tool === "string" && part.tool.length > 0
            ? part.tool
            : typeof part.toolName === "string" && part.toolName.length > 0
              ? part.toolName
              : typeof part.name === "string" && part.name.length > 0
                ? part.name
                : "Tool";
        const rawInputVal = state?.input ?? part.input;
        const input =
          typeof rawInputVal === "object" && rawInputVal !== null && !Array.isArray(rawInputVal)
            ? (rawInputVal as Record<string, unknown>)
            : undefined;
        const meta = extractToolMetadata(toolName, input, workspaceCwd);
        const explicitTitle = typeof state?.title === "string" ? state.title.trim() : "";
        const title =
          explicitTitle.length > 0
            ? normalizeHistoryTitlePaths(explicitTitle)
            : buildToolTitle(toolName, input, meta.locations);
        const status = mapHistoryToolStatus(state?.status ?? part.status);
        const content: AcpToolContentItem[] = [...meta.diffs];
        const rawOutput = extractHistoryToolOutput(state, part);
        const boundedOutput = rawOutput
          ? truncateHistoryText(rawOutput, MAX_HISTORY_TOOL_OUTPUT_CHARS)
          : undefined;
        if (boundedOutput) {
          content.push({
            type: "content",
            content: { type: "text", text: boundedOutput },
          });
        }
        // Omit redundant full rawInput when file diffs already carry the edit payload.
        const boundedInput = meta.diffs.length > 0 ? undefined : boundHistoryRawInput(input);
        updates.push({
          sessionUpdate: "tool_call",
          toolCallId,
          title,
          kind: inferToolKind(toolName),
          status,
          ...(meta.locations.length > 0 ? { locations: meta.locations } : {}),
          ...(content.length > 0 ? { content } : {}),
          ...(boundedInput ? { rawInput: boundedInput } : {}),
          ...(boundedOutput ? { rawOutput: boundedOutput } : {}),
        });
      }
    }
  }

  return updates;
}

const NEGATIVE_PERMISSION_TOKEN_RE = /(?:^|[_-])(?:deny|denied|reject|rejected|disallow|disallowed|forbid|forbidden|block|blocked|cancel|cancelled|canceled|never|not|no)(?:$|[_-])/i;
const POSITIVE_PERMISSION_TOKEN_RE = /(?:^|[_-])(?:allow|allowed|approve|approved|accept|accepted|permit|permitted|yes)(?:$|[_-])/i;
const ALWAYS_PERMISSION_TOKEN_RE = /(?:^|[_-])(?:always|session|forever|remember)(?:$|[_-])/i;

function inferPermissionKindFromId(optionId: string): string {
  if (NEGATIVE_PERMISSION_TOKEN_RE.test(optionId)) {
    return ALWAYS_PERMISSION_TOKEN_RE.test(optionId) ? "reject_always" : "reject_once";
  }
  if (POSITIVE_PERMISSION_TOKEN_RE.test(optionId)) {
    return ALWAYS_PERMISSION_TOKEN_RE.test(optionId) ? "allow_always" : "allow_once";
  }
  return "reject_once";
}

/**
 * Translates an inbound `interaction/requestPermission` from `zcode app-server`
 * into a standard ACP `session/request_permission` payload.
 */
export function translateZCodePermissionRequest(
  sessionId: string,
  params: Record<string, unknown>,
  workspaceCwd: string,
  readExistingFile?: (normalizedPath: string, hostPath: string) => string | undefined,
): AcpPermissionRequestParams {
  const toolCallId =
    typeof params.toolCallId === "string"
      ? params.toolCallId
      : typeof params.requestId === "string"
        ? params.requestId
        : `zcode_perm_${Date.now()}`;
  const toolName =
    typeof params.toolName === "string"
      ? params.toolName
      : typeof params.tool === "string"
        ? params.tool
        : "Action";
  const input =
    typeof params.input === "object" && params.input !== null && !Array.isArray(params.input)
      ? (params.input as Record<string, unknown>)
      : typeof params.toolInput === "object" && params.toolInput !== null && !Array.isArray(params.toolInput)
        ? (params.toolInput as Record<string, unknown>)
        : undefined;

  const meta = extractToolMetadata(toolName, input, workspaceCwd, readExistingFile);
  const title =
    typeof params.title === "string" && params.title.trim().length > 0
      ? params.title.trim()
      : buildToolTitle(toolName, input, meta.locations);

  const rawOptions = Array.isArray(params.options) ? params.options : [];
  const options: AcpPermissionOption[] = [];
  for (const item of rawOptions) {
    if (typeof item !== "object" || item === null || Array.isArray(item)) continue;
    const obj = item as Record<string, unknown>;
    const optionId =
      typeof obj.optionId === "string"
        ? obj.optionId
        : typeof obj.id === "string"
          ? obj.id
          : typeof obj.value === "string"
            ? obj.value
            : "";
    if (!optionId) continue;
    const name = typeof obj.name === "string" ? obj.name : typeof obj.label === "string" ? obj.label : optionId;
    const kind = typeof obj.kind === "string" ? obj.kind : inferPermissionKindFromId(optionId);
    options.push({ optionId, name, kind });
  }

  if (options.length === 0) {
    options.push(
      { optionId: "allow", name: "Allow Once", kind: "allow_once" },
      { optionId: "allow_always", name: "Always Allow", kind: "allow_always" },
      { optionId: "deny", name: "Reject", kind: "reject_once" },
    );
  }

  // Normalize any explicit file path provided directly on permission params (anchored to workspace)
  if (meta.locations.length === 0 && typeof params.path === "string" && params.path.trim().length > 0) {
    meta.locations.push({ path: resolveWorkspacePath(params.path, workspaceCwd).normalizedPath });
  }

  return {
    sessionId,
    toolCall: {
      toolCallId,
      title,
      kind: inferToolKind(toolName),
      status: "pending",
      ...(meta.locations.length > 0 ? { locations: meta.locations } : {}),
      ...(meta.diffs.length > 0 ? { content: meta.diffs } : {}),
      ...(input ? { rawInput: input } : {}),
    },
    options,
  };
}

/**
 * Translates an ACP `session/request_permission` outcome back into a ZCode
 * `interaction/requestPermission` response object.
 * Prefers the authoritative `kind` from the matching offered option; falls back
 * to token-boundary matching (never matching substrings like `"disallow"`).
 */
export function translateAcpOutcomeToZCode(
  outcome: AcpPermissionOutcome,
  offeredOptions?: AcpPermissionOption[],
): Record<string, unknown> {
  if (outcome.outcome !== "selected") {
    return { decision: "deny", behavior: "deny", approved: false };
  }
  const matched = offeredOptions?.find((o) => o.optionId === outcome.optionId);
  const effectiveKind = matched?.kind ?? inferPermissionKindFromId(outcome.optionId);
  if (effectiveKind === "allow_always") {
    return { decision: "allow_always", behavior: "allow", approved: true, scope: "always" };
  }
  if (effectiveKind === "allow_once") {
    return { decision: "allow", behavior: "allow", approved: true, scope: "once" };
  }
  return { decision: "deny", behavior: "deny", approved: false };
}

/**
 * Translates an inbound `interaction/requestUserInput` from `zcode app-server`
 * into an ACP `session/request_permission` payload carrying `kind: "question"`
 * and structured `rawInput.questions`.
 */
export function translateZCodeUserInputRequest(
  sessionId: string,
  params: Record<string, unknown>,
): AcpPermissionRequestParams {
  const toolCallId =
    typeof params.toolCallId === "string" && params.toolCallId.length > 0
      ? params.toolCallId
      : typeof params.requestId === "string" && params.requestId.length > 0
        ? params.requestId
        : `zcode_question_${Date.now()}`;
  const toolName =
    typeof params.toolName === "string" && params.toolName.trim().length > 0
      ? params.toolName.trim()
      : "AskUserQuestion";
  const input =
    typeof params.input === "object" && params.input !== null && !Array.isArray(params.input)
      ? (params.input as Record<string, unknown>)
      : undefined;
  const rawQuestions = Array.isArray(params.questions)
    ? params.questions
    : Array.isArray(input?.questions)
      ? input.questions
      : [];
  const promptText =
    typeof params.prompt === "string" && params.prompt.trim().length > 0
      ? params.prompt.trim()
      : undefined;

  const firstQuestionObj =
    rawQuestions.length > 0 &&
    typeof rawQuestions[0] === "object" &&
    rawQuestions[0] !== null &&
    !Array.isArray(rawQuestions[0])
      ? (rawQuestions[0] as Record<string, unknown>)
      : undefined;
  const firstQuestionTitle =
    typeof firstQuestionObj?.question === "string" && firstQuestionObj.question.trim().length > 0
      ? firstQuestionObj.question.trim()
      : undefined;
  const title =
    typeof params.title === "string" && params.title.trim().length > 0
      ? params.title.trim()
      : firstQuestionTitle ?? promptText ?? toolName;

  const options: AcpPermissionOption[] = [];
  if (
    rawQuestions.length === 1 &&
    firstQuestionObj &&
    firstQuestionObj.multiSelect !== true &&
    firstQuestionObj.is_multi_select !== true
  ) {
    const rawOpts = Array.isArray(firstQuestionObj.options) ? firstQuestionObj.options : [];
    for (let i = 0; i < Math.min(rawOpts.length, 24); i += 1) {
      const opt = rawOpts[i];
      const label =
        typeof opt === "string"
          ? opt.trim()
          : typeof opt === "object" && opt !== null && !Array.isArray(opt)
            ? (typeof (opt as Record<string, unknown>).label === "string"
                ? ((opt as Record<string, unknown>).label as string).trim()
                : typeof (opt as Record<string, unknown>).value === "string"
                  ? ((opt as Record<string, unknown>).value as string).trim()
                  : "")
            : "";
      if (!label) continue;
      options.push({
        optionId: `q:0:${i}`,
        name: label,
        kind: "allow_once",
      });
    }
    if (options.length > 0) {
      options.push({ optionId: "decline", name: "Decline", kind: "reject_once" });
    }
  }
  if (options.length === 0) {
    options.push(
      { optionId: "submit", name: "Submit", kind: "allow_once" },
      { optionId: "decline", name: "Decline", kind: "reject_once" },
    );
  }

  const rawInput: Record<string, unknown> = {
    ...(input ? { ...input } : {}),
    ...(rawQuestions.length > 0 ? { questions: rawQuestions } : {}),
    ...(promptText ? { prompt: promptText } : {}),
  };

  const content: AcpToolContentItem[] = promptText
    ? [{ type: "content", content: { type: "text", text: promptText } }]
    : [];

  return {
    sessionId,
    toolCall: {
      toolCallId,
      title,
      kind: "question",
      status: "pending",
      ...(content.length > 0 ? { content } : {}),
      rawInput,
    },
    options,
  };
}

const QUESTION_OPTION_ID_RE = /^q:(\d+):(\d+)$/;

/**
 * Translates an ACP `session/request_permission` outcome back into a ZCode
 * `interaction/requestUserInput` response payload.
 */
export function translateAcpOutcomeToZCodeUserInput(
  outcome: AcpPermissionOutcome,
  params: Record<string, unknown>,
  offeredOptions?: AcpPermissionOption[],
): Record<string, unknown> {
  if (outcome.outcome !== "selected") {
    return {
      decision: "deny",
      behavior: "deny",
      approved: false,
      cancelled: true,
      ...(outcome.message ? { message: outcome.message } : {}),
    };
  }

  const matched = offeredOptions?.find((o) => o.optionId === outcome.optionId);
  if (matched?.kind.startsWith("reject") || outcome.optionId === "decline") {
    return {
      decision: "deny",
      behavior: "deny",
      approved: false,
      cancelled: true,
      ...(outcome.message ? { message: outcome.message } : {}),
    };
  }

  const origInput =
    typeof params.input === "object" && params.input !== null && !Array.isArray(params.input)
      ? (params.input as Record<string, unknown>)
      : undefined;
  const rawQuestions = Array.isArray(params.questions)
    ? params.questions
    : Array.isArray(origInput?.questions)
      ? origInput.questions
      : [];

  const answers: Record<string, string> = {};
  if (outcome.answers) {
    for (const [k, v] of Object.entries(outcome.answers)) {
      if (FORBIDDEN_ZCODE_KEYS.has(k) || k.length === 0) continue;
      if (typeof v === "string") {
        answers[k] = v;
      } else if (Array.isArray(v)) {
        answers[k] = v.filter((item) => typeof item === "string" && item.trim().length > 0).join(", ");
      }
    }
  }

  if (Object.keys(answers).length === 0) {
    const m = QUESTION_OPTION_ID_RE.exec(outcome.optionId);
    if (m) {
      const qi = Number(m[1]);
      const oi = Number(m[2]);
      const qObj =
        qi >= 0 && qi < rawQuestions.length && typeof rawQuestions[qi] === "object" && rawQuestions[qi] !== null
          ? (rawQuestions[qi] as Record<string, unknown>)
          : undefined;
      const qKey =
        typeof qObj?.id === "string" && qObj.id.trim().length > 0
          ? qObj.id.trim()
          : typeof qObj?.question === "string" && qObj.question.trim().length > 0
            ? qObj.question.trim()
            : `q${qi}`;
      const qOpts = Array.isArray(qObj?.options) ? qObj.options : [];
      const chosen = oi >= 0 && oi < qOpts.length ? qOpts[oi] : undefined;
      const val =
        typeof chosen === "string"
          ? chosen.trim()
          : typeof chosen === "object" && chosen !== null
            ? (typeof (chosen as Record<string, unknown>).value === "string"
                ? ((chosen as Record<string, unknown>).value as string).trim()
                : typeof (chosen as Record<string, unknown>).label === "string"
                  ? ((chosen as Record<string, unknown>).label as string).trim()
                  : matched?.name ?? outcome.optionId)
            : matched?.name ?? outcome.optionId;
      if (!FORBIDDEN_ZCODE_KEYS.has(qKey)) {
        answers[qKey] = val;
      }
    }
  }

  const safeCopy = (src: Record<string, unknown> | undefined): Record<string, unknown> => {
    const out: Record<string, unknown> = {};
    if (!src) return out;
    for (const [k, v] of Object.entries(src)) {
      if (FORBIDDEN_ZCODE_KEYS.has(k)) continue;
      out[k] = v;
    }
    return out;
  };
  const updatedInput: Record<string, unknown> = {
    ...safeCopy(origInput),
    ...safeCopy(outcome.updatedInput),
    ...(Object.keys(answers).length > 0 ? { answers } : {}),
  };

  return {
    decision: "allow",
    behavior: "allow",
    approved: true,
    submitted: true,
    answers,
    updatedInput,
  };
}
