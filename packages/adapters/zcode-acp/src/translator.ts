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

const IMAGE_MIME_EXTENSIONS: Record<string, string> = {
  "image/png": "png",
  "image/jpeg": "jpg",
  "image/jpg": "jpg",
  "image/webp": "webp",
  "image/gif": "gif",
  "image/bmp": "bmp",
  "image/svg+xml": "svg",
  "image/avif": "avif",
  "image/heic": "heic",
  "image/heif": "heif",
  "image/tiff": "tiff",
  "image/x-icon": "ico",
  "image/vnd.microsoft.icon": "ico",
};

function extensionFromImageMimeType(mimeType: string): string {
  const base = mimeType.trim().toLowerCase().split(";")[0]?.trim() ?? "";
  if (base in IMAGE_MIME_EXTENSIONS) {
    return IMAGE_MIME_EXTENSIONS[base]!;
  }
  if (base.startsWith("image/")) {
    const sub = base.slice("image/".length).split("+")[0]?.trim() ?? "";
    if (/^[a-z0-9]{1,10}$/.test(sub)) {
      return sub === "jpeg" ? "jpg" : sub;
    }
  }
  return "png";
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
      const mimeType = block.mimeType.trim();
      const dataBase64 = block.data.trim();
      if (!mimeType || !dataBase64) continue;
      attachments.push({
        kind: "image",
        filename: `image.${extensionFromImageMimeType(mimeType)}`,
        mimeType,
        dataBase64,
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

export interface ZCodeSubagentStep {
  id: string;
  kind: "tool" | "message" | "error";
  title?: string;
  toolKind?: string;
  status?: string;
  text?: string;
  ts?: number;
}

export interface ZCodeSubagentState {
  id?: string;
  toolName?: string;
  agentType?: string;
  title?: string;
  description?: string;
  subtitle?: string;
  prompt?: string;
  status?: string;
  currentActivity?: string;
  stepCount: number;
  steps: ZCodeSubagentStep[];
  result?: string;
  startedAt?: number;
  updatedAt?: number;
  truncated?: boolean;
  background?: boolean;
  childDone?: boolean;
}

export interface SessionToolTracker {
  titleById: Map<string, string>;
  kindById: Map<string, string>;
  /** Accumulated native-subagent transcript text keyed by the parent Agent tool call id. */
  subagentTextById?: Map<string, string>;
  /** Structured subagent state keyed by the parent Agent tool call id for ACP `_meta.kiteon`. */
  subagentStateById?: Map<string, ZCodeSubagentState>;
  /** Subagent child lines/notifications already appended, to keep scheduled/started idempotent. */
  subagentLinesSeen?: Set<string>;
  /** Stable display label per child session/agent, so late lifecycle events keep the agent type. */
  subagentLabelById?: Map<string, string>;
  /** Final result already surfaced per child session/agent, to avoid file+notification duplicates. */
  subagentResultById?: Map<string, string>;
  /** Normalized result text already surfaced (any child), for exact duplicate suppression. */
  subagentResultsSeen?: Set<string>;
}

const MAX_SUBAGENT_TEXT_CHARS = 12_000;
const MAX_SUBAGENT_STEPS = 40;
const MAX_SUBAGENT_TRACKED = 64;
const MAX_SUBAGENT_SEEN_KEYS = 2_000;
const MAX_SUBAGENT_PROMPT_CHARS = 4_000;
const MAX_SUBAGENT_RESULT_CHARS = 6_000;
const MAX_SUBAGENT_STEP_TEXT_CHARS = 600;

function boundMapSize<K, V>(map: Map<K, V>, maxSize: number): void {
  while (map.size > maxSize) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
}

function boundSetSize<T>(set: Set<T>, maxSize: number): void {
  while (set.size > maxSize) {
    const oldest = set.values().next().value;
    if (oldest === undefined) break;
    set.delete(oldest);
  }
}

function clipSubagentText(text: string, maxChars: number): string {
  const trimmed = text.trim();
  if (trimmed.length <= maxChars) return trimmed;
  return `${trimmed.slice(0, maxChars)}\n...[truncated]`;
}

function ensureSubagentState(
  tracker: SessionToolTracker,
  parentToolCallId: string,
): ZCodeSubagentState {
  tracker.subagentStateById ??= new Map();
  let state = tracker.subagentStateById.get(parentToolCallId);
  if (!state) {
    state = {
      stepCount: 0,
      steps: [],
      startedAt: Date.now(),
    };
    tracker.subagentStateById.set(parentToolCallId, state);
    boundMapSize(tracker.subagentStateById, MAX_SUBAGENT_TRACKED);
  }
  return state;
}

function upsertSubagentStep(
  state: ZCodeSubagentState,
  step: ZCodeSubagentStep,
): void {
  const existingIdx = state.steps.findIndex((s) => s.id === step.id);
  if (existingIdx >= 0) {
    const prev = state.steps[existingIdx]!;
    state.steps[existingIdx] = {
      ...prev,
      ...step,
      title: step.title ?? prev.title,
      toolKind: step.toolKind ?? prev.toolKind,
      text: step.text ?? prev.text,
    };
    return;
  }
  state.stepCount += 1;
  state.steps.push(step);
  if (state.steps.length > MAX_SUBAGENT_STEPS) {
    state.steps.splice(0, state.steps.length - MAX_SUBAGENT_STEPS);
    state.truncated = true;
  }
}

function buildSubagentMeta(state: ZCodeSubagentState): Record<string, unknown> {
  const subagent: Record<string, unknown> = {
    ...(state.id ? { id: state.id } : {}),
    ...(state.agentType ? { agentType: state.agentType } : {}),
    ...(state.title ? { title: state.title } : {}),
    ...(state.description ? { description: state.description } : {}),
    ...(state.subtitle ? { subtitle: state.subtitle } : {}),
    ...(state.prompt ? { prompt: state.prompt } : {}),
    ...(state.status ? { status: state.status } : {}),
    ...(state.currentActivity ? { currentActivity: state.currentActivity } : {}),
    ...(state.stepCount > 0 ? { stepCount: state.stepCount } : {}),
    ...(state.steps.length > 0 ? { steps: state.steps.map((s) => ({ ...s })) } : {}),
    ...(state.result ? { result: state.result } : {}),
    ...(state.startedAt !== undefined ? { startedAt: state.startedAt } : {}),
    ...(state.updatedAt !== undefined ? { updatedAt: state.updatedAt } : {}),
    ...(state.truncated ? { truncated: true } : {}),
  };
  return {
    kiteon: {
      ...(state.toolName ? { toolName: state.toolName } : {}),
      subagent,
    },
  };
}

function buildToolMeta(toolName: string, subagent?: ZCodeSubagentState): Record<string, unknown> | undefined {
  if (subagent) {
    return buildSubagentMeta(subagent);
  }
  const cleanName = toolName.trim();
  if (!cleanName) return undefined;
  return { kiteon: { toolName: cleanName } };
}

function readTrimmedString(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function subagentLabel(payload: Record<string, unknown>, fallback?: string): string {
  const type =
    readTrimmedString(payload.agentType) ??
    readTrimmedString(payload.subagentType);
  const description = readTrimmedString(payload.description);
  if (type) {
    return description ? `${type}: ${description}` : (fallback ?? type);
  }
  if (fallback) return fallback;
  return description ? `Subagent: ${description}` : "Subagent";
}

function appendSubagentText(
  tracker: SessionToolTracker,
  parentToolCallId: string,
  line: string,
): string {
  tracker.subagentTextById ??= new Map();
  const previous = tracker.subagentTextById.get(parentToolCallId) ?? "";
  let next = previous.length > 0 ? `${previous}\n${line}` : line;
  if (next.length > MAX_SUBAGENT_TEXT_CHARS) {
    next = `...[earlier subagent output truncated]\n${next.slice(next.length - MAX_SUBAGENT_TEXT_CHARS)}`;
  }
  tracker.subagentTextById.set(parentToolCallId, next);
  boundMapSize(tracker.subagentTextById, MAX_SUBAGENT_TRACKED);
  return next;
}

function subagentContent(text: string): AcpToolContentItem[] {
  return [{ type: "content", content: { type: "text", text } }];
}

function rememberSubagentResult(
  tracker: SessionToolTracker,
  keys: Array<string | undefined>,
  text: string,
): void {
  tracker.subagentResultById ??= new Map();
  for (const key of keys) {
    if (key && !tracker.subagentResultById.has(key)) {
      tracker.subagentResultById.set(key, text);
    }
  }
  boundMapSize(tracker.subagentResultById, MAX_SUBAGENT_TRACKED * 2);
  const resultsSeen = (tracker.subagentResultsSeen ??= new Set());
  resultsSeen.add(normalizeForCompare(text));
  boundSetSize(resultsSeen, MAX_SUBAGENT_TRACKED * 2);
}

function findSubagentResult(
  tracker: SessionToolTracker,
  keys: Array<string | undefined>,
): string | undefined {
  for (const key of keys) {
    const value = key ? tracker.subagentResultById?.get(key) : undefined;
    if (value) return value;
  }
  return undefined;
}

function normalizeForCompare(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

function firstLineSnippet(text: string, maxChars = 160): string | undefined {
  const line = text.split(/\r?\n/).map((entry) => entry.trim()).find((entry) => entry.length > 0);
  if (!line) return undefined;
  return line.length > maxChars ? `${line.slice(0, maxChars - 3)}...` : line;
}

function decodeXmlEntities(value: string): string {
  return value
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&amp;/g, "&");
}

function readXmlTag(body: string, tag: string): string | undefined {
  const match = new RegExp(`<${tag}>([\\s\\S]*?)</${tag}>`).exec(body);
  return match ? decodeXmlEntities(match[1]!.trim()) : undefined;
}

function normalizeToolToken(name: string): string {
  return name.trim().toLowerCase().replace(/[^a-z0-9]+/g, "");
}

/**
 * ZCode exposes MCP tools as `mcp__<server>__<tool>`. Strip that prefix so a
 * Paseo `mcp__paseo__create_agent` call is still recognized as a subagent
 * spawn instead of collapsing into the generic "other" kind.
 */
function stripMcpServerPrefix(toolName: string): string {
  if (!/^mcp__/i.test(toolName)) return toolName;
  const separator = toolName.lastIndexOf("__");
  return separator > 5 ? toolName.slice(separator + 2) : toolName;
}

function isSubagentToolName(toolName: string): boolean {
  const token = normalizeToolToken(stripMcpServerPrefix(toolName));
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
  const effective = stripMcpServerPrefix(toolName).trim().toLowerCase();
  const token = normalizeToolToken(effective);
  // ACP ToolKind is strictly: read | edit | delete | move | search | execute | think | fetch | switch_mode | other.
  // Keep _meta.kiteon.toolName attached so Kiteon UI still renders specialized cards cleanly.
  if (isSubagentToolName(toolName)) return "other";
  if (
    token === "todowrite" ||
    token === "todoread" ||
    token === "updateplan" ||
    token === "taskcreate" ||
    token === "taskupdate"
  ) {
    return "other";
  }
  if (token === "websearch" || (effective.includes("web") && effective.includes("search"))) return "search";
  if (effective.includes("web") || effective.includes("fetch")) return "fetch";
  if (effective.includes("write") || effective.includes("edit") || effective.includes("replace")) return "edit";
  if (effective.includes("grep") || effective.includes("glob") || effective.includes("search")) return "search";
  if (effective.includes("read")) return "read";
  if (effective.includes("bash") || effective.includes("shell") || effective.includes("exec") || effective.includes("terminal")) {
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
  const lowerMap = new Map<string, string>();
  for (const [k, v] of Object.entries(input)) {
    if (typeof v === "string" && v.trim().length > 0) {
      const lk = k.toLowerCase();
      if (!lowerMap.has(lk)) lowerMap.set(lk, v.trim());
    }
  }
  for (const key of keys) {
    const found = lowerMap.get(key.toLowerCase());
    if (found) return found;
  }
  return undefined;
}

function isBackgroundInput(input: Record<string, unknown> | undefined): boolean {
  if (!input) return false;
  return input.run_in_background === true || input.runInBackground === true || input.background === true;
}

function buildToolTitle(toolName: string, input: Record<string, unknown> | undefined, locations: Array<{ path: string }>): string {
  if (isSubagentToolName(toolName)) {
    const agentType = readInputString(input, ["subagent_type", "subAgentType", "role", "type"]);
    const prompt = readInputString(input, ["prompt", "message", "instruction", "initialPrompt"]);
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
    const lower = resultType.trim().toLowerCase();
    if (lower.includes("cancel") || lower.includes("abort") || lower.includes("stop")) return "cancelled";
    if (lower.includes("max_token") || lower.includes("length")) return "max_tokens";
    if (lower.includes("max_turn") || lower.includes("max_tool_call")) return "max_turn_requests";
    if (lower.includes("refus") || lower.includes("deny") || lower.startsWith("error")) return "refusal";
  }
  return "end_turn";
}

function extractZCodeErrorText(value: unknown, maxChars = 4_000): string | undefined {
  if (typeof value === "string") {
    const trimmed = value.trim();
    return trimmed.length > 0 ? truncateHistoryText(trimmed, maxChars) : undefined;
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    return undefined;
  }
  const obj = value as Record<string, unknown>;
  const underlying = readTrimmedString(obj.underlyingErrorMessage);
  const message = readTrimmedString(obj.message);
  const detail = readTrimmedString(obj.detail);
  const errType = readTrimmedString(obj.type);
  const code =
    typeof obj.code === "string" || typeof obj.code === "number"
      ? String(obj.code).trim()
      : undefined;

  const primary = underlying ?? message ?? detail;
  if (primary) {
    const parts = [primary];
    if (message && underlying && message !== underlying && !primary.includes(message)) {
      parts.unshift(message);
    }
    if (detail && detail !== primary && !primary.includes(detail)) {
      parts.push(detail);
    }
    return truncateHistoryText(parts.join(": "), maxChars);
  }
  if (errType && code) {
    return truncateHistoryText(`${errType} (${code})`, maxChars);
  }
  if (errType) return truncateHistoryText(errType, maxChars);
  if (code) return truncateHistoryText(code, maxChars);
  if (obj.error !== undefined && obj.error !== value) {
    return extractZCodeErrorText(obj.error, maxChars);
  }
  return undefined;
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
  readSubagentOutput?: (hostPath: string) => string | undefined,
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

      // Native ZCode subagents are child sessions anchored to the parent's
      // Agent tool call. Project their lifecycle onto that tool call so the
      // conversation shows a running/completed subagent instead of dropping it.
      const childSessionId = readTrimmedString(payload.childSessionId);
      const anchor =
        readTrimmedString(payload.parentToolCallId) ??
        (payload.taskKind === "subagent" ? readTrimmedString(payload.toolCallId) : undefined);
      const status = readTrimmedString(payload.status);
      if (childSessionId && anchor && status) {
        const seen = (tracker.subagentLinesSeen ??= new Set<string>());
        const labelKey = childSessionId ?? readTrimmedString(payload.agentId);
        const knownLabel = labelKey ? tracker.subagentLabelById?.get(labelKey) : undefined;
        const label = subagentLabel(payload, knownLabel ?? tracker.titleById.get(anchor));
        if (labelKey && !knownLabel) {
          const labels = (tracker.subagentLabelById ??= new Map());
          labels.set(labelKey, label);
          boundMapSize(labels, MAX_SUBAGENT_TRACKED * 2);
        }
        const subState = ensureSubagentState(tracker, anchor);
        subState.id = subState.id ?? childSessionId;
        subState.toolName = subState.toolName ?? "Agent";
        const eventAgentType =
          readTrimmedString(payload.agentType) ?? readTrimmedString(payload.subagentType);
        const eventDesc = readTrimmedString(payload.description);
        if (eventAgentType && !subState.agentType) subState.agentType = eventAgentType;
        if (eventDesc && !subState.description) subState.description = eventDesc;
        if (!subState.title && label) subState.title = label;

        if (status === "running") {
          const key = `start:${childSessionId}`;
          if (!seen.has(key)) {
            seen.add(key);
            boundSetSize(seen, MAX_SUBAGENT_SEEN_KEYS);
            const text = appendSubagentText(tracker, anchor, `[${label}] running`);
            subState.status = "in_progress";
            if (!subState.currentActivity) subState.currentActivity = "Running";
            subState.updatedAt = Date.now();
            updates.push({
              sessionUpdate: "tool_call_update",
              toolCallId: anchor,
              status: "in_progress",
              content: subagentContent(text),
              _meta: buildSubagentMeta(subState),
            });
          }
        } else if (status === "completed" || status === "failed" || status === "cancelled") {
          const key = `done:${childSessionId}:${status}`;
          if (!seen.has(key)) {
            seen.add(key);
            boundSetSize(seen, MAX_SUBAGENT_SEEN_KEYS);
            const durationMs =
              typeof payload.totalDurationMs === "number" ? payload.totalDurationMs : undefined;
            const toolUses =
              typeof payload.totalToolUseCount === "number" ? payload.totalToolUseCount : undefined;
            const details = [
              durationMs !== undefined ? `${(durationMs / 1000).toFixed(1)}s` : undefined,
              toolUses !== undefined ? `${toolUses} tool${toolUses === 1 ? "" : "s"}` : undefined,
            ].filter(Boolean);
            let text = appendSubagentText(
              tracker,
              anchor,
              `[${label}] ${status}${details.length > 0 ? ` (${details.join(", ")})` : ""}`,
            );

            // ZCode writes the subagent's final answer to output.txt. Surface it
            // even when the parent ends its turn before the task notification.
            const outputPath =
              readTrimmedString(payload.outputFile) ?? readTrimmedString(payload.outputPath);
            const agentId = readTrimmedString(payload.agentId) ?? readTrimmedString(payload.taskId);
            const resultKeys = [childSessionId, agentId];
            const alreadySurfaced = findSubagentResult(tracker, resultKeys);
            if (status === "completed" && outputPath && !alreadySurfaced && readSubagentOutput) {
              const rawOutput = readSubagentOutput(outputPath);
              const resultText = rawOutput
                ? truncateHistoryText(rawOutput.trim(), MAX_HISTORY_TOOL_OUTPUT_CHARS)
                : undefined;
              if (resultText) {
                rememberSubagentResult(tracker, resultKeys, resultText);
                text = appendSubagentText(tracker, anchor, `Subagent final result:\n${resultText}`);
                subState.result = clipSubagentText(resultText, MAX_SUBAGENT_RESULT_CHARS);
              }
            }

            subState.childDone = true;
            subState.status = status;
            if (details.length > 0) subState.subtitle = details.join(" · ");
            subState.currentActivity = details.length > 0 ? `${status} (${details.join(", ")})` : status;
            subState.updatedAt = Date.now();
            updates.push({
              sessionUpdate: "tool_call_update",
              toolCallId: anchor,
              status: status === "completed" ? "completed" : "failed",
              content: subagentContent(text),
              _meta: buildSubagentMeta(subState),
            });
          }
        }
        return { updates };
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
        let subState: ZCodeSubagentState | undefined;
        if (isSubagentToolName(toolName)) {
          subState = ensureSubagentState(tracker, toolCallId);
          subState.toolName = toolName;
          subState.title = title;
          const agentType = readInputString(input, ["subagent_type", "subAgentType", "role", "typeName", "type", "provider"]);
          const desc = readInputString(input, ["description", "title", "task", "goal"]);
          const prompt = readInputString(input, ["prompt", "initialPrompt", "message", "instruction", "brief"]);
          if (agentType) subState.agentType = agentType;
          if (desc) subState.description = desc;
          if (prompt) subState.prompt = clipSubagentText(prompt, MAX_SUBAGENT_PROMPT_CHARS);
          subState.status = "pending";
          subState.background = isBackgroundInput(input);
          subState.updatedAt = Date.now();
        }
        const toolMeta = buildToolMeta(toolName, subState);
        updates.push({
          sessionUpdate: "tool_call",
          toolCallId,
          title,
          kind: toolKind,
          status: "pending",
          ...(meta.locations.length > 0 ? { locations: meta.locations } : {}),
          ...(content.length > 0 ? { content } : {}),
          ...(input ? { rawInput: input } : {}),
          ...(toolMeta ? { _meta: toolMeta } : {}),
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

      // Child tool calls of a native subagent carry parentToolCallId and
      // source:"subagent". Fold them into the parent Agent tool call instead
      // of emitting orphan tool_call updates the client cannot anchor.
      const parentToolCallId = readTrimmedString(payload.parentToolCallId);
      const isSubagentChild =
        parentToolCallId !== undefined &&
        (payload.source === "subagent" || typeof payload.childSessionId === "string");
      if (isSubagentChild) {
        const seen = (tracker.subagentLinesSeen ??= new Set<string>());
        const labelKey = readTrimmedString(payload.childSessionId) ?? readTrimmedString(payload.agentId);
        const knownLabel = labelKey ? tracker.subagentLabelById?.get(labelKey) : undefined;
        const label = subagentLabel(payload, knownLabel ?? tracker.titleById.get(parentToolCallId));
        if (labelKey && !knownLabel) {
          const labels = (tracker.subagentLabelById ??= new Map());
          labels.set(labelKey, label);
          boundMapSize(labels, MAX_SUBAGENT_TRACKED * 2);
        }
        const subState = ensureSubagentState(tracker, parentToolCallId);
        subState.id = subState.id ?? labelKey;
        subState.toolName = subState.toolName ?? "Agent";
        const childAgentType =
          readTrimmedString(payload.agentType) ?? readTrimmedString(payload.subagentType);
        const childDesc = readTrimmedString(payload.description);
        if (childAgentType && !subState.agentType) subState.agentType = childAgentType;
        if (childDesc && !subState.description) subState.description = childDesc;
        if (!subState.title && label) subState.title = label;

        if (kind === "scheduled" || kind === "started") {
          const key = `tool-start:${toolCallId}`;
          if (!seen.has(key)) {
            seen.add(key);
            boundSetSize(seen, MAX_SUBAGENT_SEEN_KEYS);
            const input =
              typeof payload.input === "object" && payload.input !== null && !Array.isArray(payload.input)
                ? (payload.input as Record<string, unknown>)
                : undefined;
            const childTitle = buildToolTitle(toolName ?? "Tool", input, []);
            const text = appendSubagentText(tracker, parentToolCallId, `[${label}] ${childTitle}`);
            upsertSubagentStep(subState, {
              id: toolCallId,
              kind: "tool",
              title: childTitle,
              toolKind: inferToolKind(toolName ?? "Tool"),
              status: "in_progress",
              ts: Date.now(),
            });
            subState.status = "in_progress";
            subState.currentActivity = childTitle;
            subState.updatedAt = Date.now();
            updates.push({
              sessionUpdate: "tool_call_update",
              toolCallId: parentToolCallId,
              status: "in_progress",
              content: subagentContent(text),
              _meta: buildSubagentMeta(subState),
            });
          }
        } else if (kind === "result" || kind === "error") {
          const key = `tool-result:${toolCallId}`;
          if (!seen.has(key)) {
            seen.add(key);
            boundSetSize(seen, MAX_SUBAGENT_SEEN_KEYS);
            const resObj =
              typeof payload.result === "object" && payload.result !== null && !Array.isArray(payload.result)
                ? (payload.result as Record<string, unknown>)
                : {};
            const success = kind === "error" ? false : resObj.success !== false;
            const outputText =
              typeof resObj.content === "string"
                ? resObj.content
                : extractZCodeErrorText(payload.error ?? payload.message);
            const snippet = outputText ? firstLineSnippet(outputText) : undefined;
            const line = `[${label}] ${toolName ?? "Tool"} ${success ? "ok" : "failed"}${
              snippet ? `: ${snippet}` : ""
            }`;
            const text = appendSubagentText(tracker, parentToolCallId, line);
            const hadStep = subState.steps.some((s) => s.id === toolCallId);
            upsertSubagentStep(subState, {
              id: toolCallId,
              kind: "tool",
              ...(hadStep ? {} : { title: toolName ?? "Tool" }),
              toolKind: inferToolKind(toolName ?? "Tool"),
              status: success ? "completed" : "failed",
              ...(snippet ? { text: clipSubagentText(snippet, MAX_SUBAGENT_STEP_TEXT_CHARS) } : {}),
              ts: Date.now(),
            });
            subState.updatedAt = Date.now();
            updates.push({
              sessionUpdate: "tool_call_update",
              toolCallId: parentToolCallId,
              status: "in_progress",
              content: subagentContent(text),
              _meta: buildSubagentMeta(subState),
            });
          }
        }
        return { updates };
      }

      if (kind === "scheduled" || kind === "started") {
        const subState = tracker.subagentStateById?.get(toolCallId);
        if (subState) {
          subState.status = "in_progress";
          subState.updatedAt = Date.now();
        }
        updates.push({
          sessionUpdate: "tool_call_update",
          toolCallId,
          ...(existingTitle ? { title: existingTitle } : {}),
          ...(existingKind ? { kind: existingKind } : {}),
          status: "in_progress",
          ...(subState ? { _meta: buildSubagentMeta(subState) } : {}),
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
        const subagentText = tracker.subagentTextById?.get(toolCallId);
        const mergedOutput =
          subagentText && boundedOutput
            ? `${subagentText}\n${boundedOutput}`
            : (subagentText ?? boundedOutput);
        const subState = tracker.subagentStateById?.get(toolCallId);
        if (subState) {
          subState.updatedAt = Date.now();
          if (!success) {
            subState.status = "failed";
            if (boundedOutput) subState.result = clipSubagentText(boundedOutput, MAX_SUBAGENT_RESULT_CHARS);
          } else if (subState.background && !subState.childDone) {
            subState.status = "in_progress";
            const launchLine = boundedOutput ? firstLineSnippet(boundedOutput) : undefined;
            if (launchLine) subState.subtitle = launchLine;
          } else {
            subState.status = subState.childDone && subState.status ? subState.status : "completed";
            if (!subState.result && boundedOutput) {
              subState.result = clipSubagentText(boundedOutput, MAX_SUBAGENT_RESULT_CHARS);
            }
          }
        }
        updates.push({
          sessionUpdate: "tool_call_update",
          toolCallId,
          ...(existingTitle ? { title: existingTitle } : {}),
          ...(existingKind ? { kind: existingKind } : {}),
          status: success ? "completed" : "failed",
          ...(mergedOutput
            ? {
                content: [{ type: "content", content: { type: "text", text: mergedOutput } }],
                ...(subagentText ? {} : { rawOutput: mergedOutput }),
              }
            : {}),
          ...(subState ? { _meta: buildSubagentMeta(subState) } : {}),
        });
      } else if (kind === "error") {
        tracker.titleById.delete(toolCallId);
        tracker.kindById.delete(toolCallId);
        const resObj =
          typeof payload.result === "object" && payload.result !== null && !Array.isArray(payload.result)
            ? (payload.result as Record<string, unknown>)
            : undefined;
        const errorText =
          extractZCodeErrorText(payload.error ?? payload.message) ??
          extractZCodeErrorText(resObj?.error ?? resObj?.content);
        const boundedOutput = errorText ? truncateHistoryText(errorText, MAX_HISTORY_TOOL_OUTPUT_CHARS) : undefined;
        const subagentText = tracker.subagentTextById?.get(toolCallId);
        const mergedOutput =
          subagentText && boundedOutput
            ? `${subagentText}\n${boundedOutput}`
            : (subagentText ?? boundedOutput);
        const subState = tracker.subagentStateById?.get(toolCallId);
        if (subState) {
          subState.updatedAt = Date.now();
          subState.status = "failed";
          if (boundedOutput) subState.result = clipSubagentText(boundedOutput, MAX_SUBAGENT_RESULT_CHARS);
        }
        updates.push({
          sessionUpdate: "tool_call_update",
          toolCallId,
          ...(existingTitle ? { title: existingTitle } : {}),
          ...(existingKind ? { kind: existingKind } : {}),
          status: "failed",
          ...(mergedOutput
            ? {
                content: [{ type: "content", content: { type: "text", text: mergedOutput } }],
                ...(subagentText ? {} : { rawOutput: mergedOutput }),
              }
            : {}),
          ...(subState ? { _meta: buildSubagentMeta(subState) } : {}),
        });
      }
      return { updates };
    }

    case "turn.started": {
      // When a background subagent finishes, ZCode starts a synthetic parent
      // turn whose input starts with <task-notification> blocks carrying child results.
      // Surface each result on its parent Agent tool call.
      const input = typeof payload.input === "string" ? payload.input : "";
      if (!input.trimStart().startsWith("<task-notification>")) return { updates };
      const blocks = input.split("<task-notification>").slice(1);
      for (const rawBlock of blocks) {
        const endIdx = rawBlock.indexOf("</task-notification>");
        const body = endIdx >= 0 ? rawBlock.slice(0, endIdx) : rawBlock;
        const anchor = readXmlTag(body, "tool-use-id");
        if (!anchor) continue;

        const status = readXmlTag(body, "status") ?? "completed";
        const summary = readXmlTag(body, "summary");
        const note = readXmlTag(body, "note");
        const rawResult = readXmlTag(body, "result");
        const result = status === "failed" && note !== undefined ? undefined : rawResult;
        const outputFile = readXmlTag(body, "output-file");
        const taskId = readXmlTag(body, "task-id");
        const priorResult = findSubagentResult(tracker, [taskId, anchor]);
        const normalizedResult = result ? normalizeForCompare(result) : undefined;
        const normalizedPrior = priorResult ? normalizeForCompare(priorResult) : undefined;
        const duplicate =
          normalizedResult !== undefined &&
          ((tracker.subagentResultsSeen?.has(normalizedResult) ?? false) ||
            (normalizedPrior !== undefined &&
              (normalizedPrior === normalizedResult || normalizedPrior.includes(normalizedResult))));
        const seen = (tracker.subagentLinesSeen ??= new Set<string>());
        const key = `note:${anchor}:${outputFile ?? ""}:${(result ?? summary ?? note ?? "").slice(0, 120)}`;
        if (!seen.has(key) && !duplicate) {
          seen.add(key);
          boundSetSize(seen, MAX_SUBAGENT_SEEN_KEYS);
          const header = summary ? `Subagent finished: ${summary}` : "Subagent finished";
          const text = appendSubagentText(
            tracker,
            anchor,
            `${header}${result ? `\n${result}` : ""}`,
          );
          if (result) {
            rememberSubagentResult(
              tracker,
              [taskId, anchor],
              truncateHistoryText(result, MAX_HISTORY_TOOL_OUTPUT_CHARS),
            );
          }
          const subState = ensureSubagentState(tracker, anchor);
          subState.id = subState.id ?? taskId;
          subState.toolName = subState.toolName ?? "Agent";
          subState.childDone = true;
          subState.status = status === "completed" ? "completed" : "failed";
          if (summary) subState.subtitle = summary;
          if (result) subState.result = clipSubagentText(result, MAX_SUBAGENT_RESULT_CHARS);
          subState.currentActivity = summary ?? (status === "completed" ? "Completed" : "Failed");
          subState.updatedAt = Date.now();
          updates.push({
            sessionUpdate: "tool_call_update",
            toolCallId: anchor,
            status: status === "completed" ? "completed" : "failed",
            content: subagentContent(text),
            _meta: buildSubagentMeta(subState),
          });
        }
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
      const errText = !wasCancelled ? extractZCodeErrorText(payload.error ?? payload.message) : undefined;
      const stopReason =
        payload.resultType !== undefined
          ? mapZCodeResultTypeToStopReason(payload.resultType, wasCancelled)
          : !wasCancelled && extractZCodeErrorText(payload.error)
            ? "refusal"
            : mapZCodeResultTypeToStopReason(payload.resultType, wasCancelled);
      if (errText && stopReason === "refusal") {
        updates.push({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: errText },
        });
      }
      return {
        updates,
        turnCompleted: {
          stopReason,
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
        extractZCodeErrorText(payload.message) ??
        extractZCodeErrorText(payload.error) ??
        "Turn failed";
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

const DATA_BASE64_URI_RE = /^data:([^;,]+)?(?:;[^,]*)?;base64,(.+)$/is;

function translateZCodeUserAttachmentPart(
  part: Record<string, unknown>,
  partType: string,
  workspaceCwd: string,
): AcpContentBlock | null {
  const sourceObj =
    typeof part.source === "object" && part.source !== null && !Array.isArray(part.source)
      ? (part.source as Record<string, unknown>)
      : undefined;
  const mimeType =
    readTrimmedString(part.mimeType) ??
    readTrimmedString(part.mime) ??
    readTrimmedString(part.media_type) ??
    (sourceObj ? readTrimmedString(sourceObj.media_type) ?? readTrimmedString(sourceObj.mimeType) : undefined);
  const name =
    readTrimmedString(part.filename) ??
    readTrimmedString(part.fileName) ??
    readTrimmedString(part.name);
  const imageUrlObj =
    typeof part.image_url === "object" && part.image_url !== null && !Array.isArray(part.image_url)
      ? (part.image_url as Record<string, unknown>)
      : undefined;
  const rawUrl =
    readTrimmedString(part.url) ??
    readTrimmedString(part.uri) ??
    (typeof part.image_url === "string"
      ? readTrimmedString(part.image_url)
      : imageUrlObj
        ? readTrimmedString(imageUrlObj.url)
        : undefined);
  const rawData =
    readTrimmedString(part.data) ??
    readTrimmedString(part.dataBase64) ??
    (sourceObj ? readTrimmedString(sourceObj.data) : undefined);

  if (rawUrl && rawUrl.toLowerCase().startsWith("data:")) {
    const match = DATA_BASE64_URI_RE.exec(rawUrl);
    if (match) {
      const dataUrlMime = match[1]?.trim().toLowerCase();
      const dataUrlB64 = match[2]!.replace(/\s+/g, "");
      const effectiveMime = mimeType ?? dataUrlMime ?? "image/png";
      if (
        dataUrlB64.length > 0 &&
        (effectiveMime.toLowerCase().startsWith("image/") || partType === "image" || partType === "input_image")
      ) {
        return { type: "image", mimeType: effectiveMime, data: dataUrlB64 };
      }
      return {
        type: "text",
        text: `[Attachment: ${name ?? effectiveMime}]`,
      };
    }
  }

  if (rawData) {
    const cleanData = rawData.replace(/\s+/g, "");
    const effectiveMime = mimeType ?? "image/png";
    if (
      cleanData.length > 0 &&
      (effectiveMime.toLowerCase().startsWith("image/") || partType === "image" || partType === "input_image")
    ) {
      const nonDataUri = rawUrl && !rawUrl.toLowerCase().startsWith("data:") ? rawUrl : undefined;
      return {
        type: "image",
        mimeType: effectiveMime,
        data: cleanData,
        ...(nonDataUri ? { uri: nonDataUri } : {}),
      };
    }
  }

  if (rawUrl && !rawUrl.toLowerCase().startsWith("data:")) {
    return {
      type: "resource_link",
      uri: rawUrl,
      ...(name ? { name } : {}),
      ...(mimeType ? { mimeType } : {}),
    };
  }

  const rawFilePath = readTrimmedString(part.path) ?? readTrimmedString(part.filePath);
  if (rawFilePath) {
    const normPath = resolveWorkspacePath(rawFilePath, workspaceCwd).normalizedPath;
    return {
      type: "resource_link",
      uri: normPath,
      ...(name ? { name } : {}),
      ...(mimeType ? { mimeType } : {}),
    };
  }

  if (name) {
    return { type: "text", text: `[Attachment: ${name}]` };
  }
  return null;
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
        } else if (partType === "file" || partType === "image" || partType === "input_image") {
          const contentBlock = translateZCodeUserAttachmentPart(part, partType, workspaceCwd);
          if (contentBlock) {
            updates.push({
              sessionUpdate: "user_message_chunk",
              content: contentBlock,
            });
          }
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
      } else if (
        partType === "tool" ||
        partType === "tool_call" ||
        partType === "tool-call" ||
        partType === "subagent" ||
        partType === "agent"
      ) {
        const isExplicitSubagentPart = partType === "subagent" || partType === "agent";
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
                : isExplicitSubagentPart
                  ? "Agent"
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
        let histSubState: ZCodeSubagentState | undefined;
        if (isExplicitSubagentPart || isSubagentToolName(toolName)) {
          const histAgentType =
            readTrimmedString(state?.agentType) ??
            readTrimmedString(part.agentType) ??
            readInputString(input, ["subagent_type", "subAgentType", "role", "typeName", "type", "provider"]);
          const histDesc =
            readTrimmedString(state?.description) ??
            readTrimmedString(part.description) ??
            readInputString(input, ["description", "title", "task", "goal"]);
          const histPrompt =
            readTrimmedString(state?.prompt) ??
            readTrimmedString(part.prompt) ??
            readInputString(input, ["prompt", "initialPrompt", "message", "instruction", "brief"]);
          histSubState = {
            id: readTrimmedString(part.childSessionId) ?? readTrimmedString(part.agentId),
            toolName,
            ...(histAgentType ? { agentType: histAgentType } : {}),
            title,
            ...(histDesc ? { description: histDesc } : {}),
            ...(histPrompt ? { prompt: clipSubagentText(histPrompt, MAX_SUBAGENT_PROMPT_CHARS) } : {}),
            status,
            stepCount: 0,
            steps: [],
            ...(boundedOutput ? { result: clipSubagentText(boundedOutput, MAX_SUBAGENT_RESULT_CHARS) } : {}),
          };
        }
        const toolMeta = buildToolMeta(toolName, histSubState);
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
          ...(toolMeta ? { _meta: toolMeta } : {}),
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
    let kind: string;
    if (typeof obj.kind === "string") {
      kind = obj.kind;
    } else if (
      typeof obj.response === "object" &&
      obj.response !== null &&
      !Array.isArray(obj.response) &&
      (obj.response as Record<string, unknown>).decision === "allow"
    ) {
      const respObj = obj.response as Record<string, unknown>;
      const hasUpdates = Array.isArray(respObj.permissionUpdates) && respObj.permissionUpdates.length > 0;
      kind = hasUpdates || ALWAYS_PERMISSION_TOKEN_RE.test(optionId) ? "allow_always" : "allow_once";
    } else {
      kind = inferPermissionKindFromId(optionId);
    }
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

  const toolMeta = buildToolMeta(toolName);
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
      ...(toolMeta ? { _meta: toolMeta } : {}),
    },
    options,
  };
}

const VALID_ZCODE_PERMISSION_DECISIONS = new Set(["allow", "deny", "escalate", "modify"]);

function sanitizeZCodePermissionResponse(
  rawResponse: unknown,
  fallbackReason?: string,
): Record<string, unknown> | undefined {
  if (typeof rawResponse !== "object" || rawResponse === null || Array.isArray(rawResponse)) {
    return undefined;
  }
  const resp = rawResponse as Record<string, unknown>;
  const decision = typeof resp.decision === "string" ? resp.decision : undefined;
  if (!decision || !VALID_ZCODE_PERMISSION_DECISIONS.has(decision)) {
    return undefined;
  }
  const out: Record<string, unknown> = { decision };
  const reason =
    typeof resp.reason === "string" && resp.reason.trim().length > 0
      ? resp.reason.trim()
      : fallbackReason;
  if (reason) {
    out.reason = reason;
  }
  if (resp.modifiedInput !== undefined) {
    out.modifiedInput = resp.modifiedInput;
  }
  if (Array.isArray(resp.permissionUpdates)) {
    out.permissionUpdates = resp.permissionUpdates;
  }
  return out;
}

function findRawPermissionOptionResponse(
  params: Record<string, unknown> | undefined,
  optionId: string,
): unknown {
  if (!params || !Array.isArray(params.options)) return undefined;
  for (const item of params.options) {
    if (typeof item !== "object" || item === null || Array.isArray(item)) continue;
    const obj = item as Record<string, unknown>;
    const rawId =
      typeof obj.optionId === "string"
        ? obj.optionId
        : typeof obj.id === "string"
          ? obj.id
          : typeof obj.value === "string"
            ? obj.value
            : "";
    if (rawId === optionId) {
      return obj.response;
    }
  }
  return undefined;
}

/**
 * Translates an ACP `session/request_permission` outcome back into a strict ZCode
 * `interaction/requestPermission` response object:
 * `{ decision: "allow" | "deny" | "escalate" | "modify", reason?, modifiedInput?, permissionUpdates? }`.
 */
export function translateAcpOutcomeToZCode(
  outcome: AcpPermissionOutcome,
  offeredOptions?: AcpPermissionOption[],
  params?: Record<string, unknown>,
): Record<string, unknown> {
  const reason =
    typeof outcome.message === "string" && outcome.message.trim().length > 0
      ? outcome.message.trim()
      : undefined;

  if (outcome.outcome !== "selected") {
    return {
      decision: "deny",
      ...(reason ? { reason } : {}),
    };
  }

  const matchedRawResponse = findRawPermissionOptionResponse(params, outcome.optionId);
  const sanitizedOptionResponse = sanitizeZCodePermissionResponse(matchedRawResponse, reason);
  if (sanitizedOptionResponse) {
    return sanitizedOptionResponse;
  }

  const matched = offeredOptions?.find((o) => o.optionId === outcome.optionId);
  const effectiveKind = matched?.kind ?? inferPermissionKindFromId(outcome.optionId);
  const toolName =
    readTrimmedString(params?.toolName) ?? readTrimmedString(params?.tool);

  if (effectiveKind === "allow_always") {
    return {
      decision: "allow",
      ...(toolName
        ? {
            permissionUpdates: [
              { type: "addRules", behavior: "allow", rules: [{ toolName }] },
            ],
          }
        : {}),
      ...(reason ? { reason } : {}),
    };
  }
  if (effectiveKind === "allow_once") {
    return {
      decision: "allow",
      ...(reason ? { reason } : {}),
    };
  }
  return {
    decision: "deny",
    ...(reason ? { reason } : {}),
  };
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
    ...(typeof params.plan === "string" && params.plan.trim().length > 0 && input?.plan === undefined
      ? { plan: params.plan }
      : {}),
    ...(rawQuestions.length > 0 ? { questions: rawQuestions } : {}),
    ...(promptText ? { prompt: promptText } : {}),
  };

  const content: AcpToolContentItem[] = promptText
    ? [{ type: "content", content: { type: "text", text: promptText } }]
    : [];
  const toolMeta = buildToolMeta(toolName);

  return {
    sessionId,
    toolCall: {
      toolCallId,
      title,
      kind: "other",
      status: "pending",
      ...(content.length > 0 ? { content } : {}),
      rawInput,
      ...(toolMeta ? { _meta: toolMeta } : {}),
    },
    options,
  };
}

const QUESTION_OPTION_ID_RE = /^q:(\d+):(\d+)$/;

/**
 * Translates an ACP `session/request_permission` outcome back into a strict ZCode
 * `interaction/requestUserInput` response payload:
 * `{ action: "accept" | "decline" | "cancel", content?: Record<string, unknown>, reason?: string }`.
 */
export function translateAcpOutcomeToZCodeUserInput(
  outcome: AcpPermissionOutcome,
  params: Record<string, unknown>,
  offeredOptions?: AcpPermissionOption[],
): Record<string, unknown> {
  const reason =
    typeof outcome.message === "string" && outcome.message.trim().length > 0
      ? outcome.message.trim()
      : undefined;

  if (outcome.outcome !== "selected") {
    return {
      action: "cancel",
      ...(reason ? { reason } : {}),
    };
  }

  const matched = offeredOptions?.find((o) => o.optionId === outcome.optionId);
  if (matched?.kind.startsWith("reject") || outcome.optionId === "decline") {
    return {
      action: "decline",
      ...(reason ? { reason } : {}),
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

  const content: Record<string, unknown> = {};
  if (outcome.updatedInput) {
    for (const [k, v] of Object.entries(outcome.updatedInput)) {
      if (FORBIDDEN_ZCODE_KEYS.has(k) || k.length === 0) continue;
      if (k === "questions" || k === "plan") continue;
      content[k] = v;
    }
  }
  if (Object.keys(answers).length > 0 || rawQuestions.length > 0) {
    content.answers = answers;
  }

  return {
    action: "accept",
    ...(Object.keys(content).length > 0 ? { content } : {}),
    ...(reason ? { reason } : {}),
  };
}
