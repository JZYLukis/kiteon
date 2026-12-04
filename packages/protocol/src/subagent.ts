export interface SubagentStepSnapshot {
  id: string;
  kind: "tool" | "message" | "thought" | "error";
  title?: string;
  toolKind?: string;
  status?: string;
  text?: string;
  ts?: number;
}

export interface SubagentSnapshot {
  id?: string;
  parentSubagentId?: string;
  agentType?: string;
  title?: string;
  description?: string;
  subtitle?: string;
  prompt?: string;
  status?: string;
  currentActivity?: string;
  stepCount?: number;
  steps?: SubagentStepSnapshot[];
  result?: string;
  startedAt?: number;
  updatedAt?: number;
  truncated?: boolean;
}

export interface KiteonToolMeta {
  toolName?: string;
  subagent?: Record<string, unknown>;
}

const MAX_PROMPT_CHARS = 4_000;
const MAX_RESULT_CHARS = 6_000;
const MAX_STEP_TITLE_CHARS = 200;
const MAX_STEP_TEXT_CHARS = 600;
const MAX_SUBAGENT_STEPS = 40;

function clipBounded(text: string, maxChars: number): string {
  const trimmed = text.trim();
  if (trimmed.length <= maxChars) return trimmed;
  return `${trimmed.slice(0, maxChars)}\n... [truncated]`;
}

function normalizeToken(value: string): string {
  return value.trim().toLowerCase().replace(/[^a-z0-9]+/g, "");
}

function stripToolServerPrefix(name: string): string {
  const trimmed = name.trim();
  if (/^mcp__/i.test(trimmed)) {
    const idx = trimmed.lastIndexOf("__");
    if (idx > 5) return trimmed.slice(idx + 2);
  }
  const dotIdx = trimmed.lastIndexOf(".");
  if (dotIdx > 0 && dotIdx < trimmed.length - 1) {
    return trimmed.slice(dotIdx + 1);
  }
  return trimmed;
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value && typeof value === "object" && !Array.isArray(value));
}

/**
 * Reads the first non-empty string value from `obj` matching any candidate key.
 * Exact key matches take precedence, followed by case-insensitive fallback so
 * PascalCase (e.g. `Role`, `TypeName`, `Prompt`), camelCase, and snake_case
 * tool payloads all resolve consistently across hubs and ACP adapters.
 */
export function readFirstStringCI(
  obj: Record<string, unknown> | undefined,
  keys: readonly string[],
  maxChars?: number,
): string | undefined {
  if (!obj) return undefined;
  for (const key of keys) {
    const val = obj[key];
    if (typeof val === "string" && val.trim().length > 0) {
      return maxChars !== undefined ? clipBounded(val, maxChars) : val.trim();
    }
  }
  const lowerMap = new Map<string, string>();
  for (const [k, v] of Object.entries(obj)) {
    if (typeof v === "string" && v.trim().length > 0) {
      const lk = k.toLowerCase();
      if (!lowerMap.has(lk)) lowerMap.set(lk, v.trim());
    }
  }
  for (const key of keys) {
    const found = lowerMap.get(key.toLowerCase());
    if (found) {
      return maxChars !== undefined ? clipBounded(found, maxChars) : found;
    }
  }
  return undefined;
}

/**
 * Extracts readable text from heterogeneous tool output shapes (string,
 * `{ text | result | output | message | summary | preview | content }` in any
 * casing, content block arrays, or bounded JSON fallback).
 */
export function extractReadableToolOutput(raw: unknown, maxChars = 8_000): string | undefined {
  if (raw === undefined || raw === null) return undefined;
  if (typeof raw === "string") {
    return raw.trim().length > 0 ? clipBounded(raw, maxChars) : undefined;
  }
  if (isPlainObject(raw)) {
    const direct = readFirstStringCI(
      raw,
      ["text", "result", "output", "message", "summary", "preview"],
      maxChars,
    );
    if (direct) return direct;
    const contentVal = raw.content ?? raw.Content;
    if (typeof contentVal === "string" && contentVal.trim().length > 0) {
      return clipBounded(contentVal, maxChars);
    }
    if (Array.isArray(contentVal)) {
      const parts: string[] = [];
      for (const item of contentVal) {
        if (typeof item === "string" && item.trim().length > 0) {
          parts.push(item);
        } else if (isPlainObject(item)) {
          const t = readFirstStringCI(item, ["text"]);
          if (t) parts.push(t);
        }
      }
      if (parts.length > 0) {
        return clipBounded(parts.join("\n"), maxChars);
      }
    }
  }
  try {
    const serialized = JSON.stringify(raw);
    return serialized && serialized !== "{}" && serialized !== "[]"
      ? clipBounded(serialized, maxChars)
      : undefined;
  } catch {
    const text = String(raw);
    return text.trim().length > 0 ? clipBounded(text, maxChars) : undefined;
  }
}

/**
 * Extracts optional Kiteon tool/subagent metadata from a standard ACP `_meta` bag.
 */
export function extractKiteonToolMeta(rawMeta: unknown): KiteonToolMeta | undefined {
  if (!isPlainObject(rawMeta)) return undefined;
  const kiteon = rawMeta.kiteon;
  if (!isPlainObject(kiteon)) return undefined;
  const toolName =
    typeof kiteon.toolName === "string" && kiteon.toolName.trim().length > 0
      ? kiteon.toolName.trim()
      : undefined;
  const subagent = isPlainObject(kiteon.subagent) ? kiteon.subagent : undefined;
  if (!toolName && !subagent) return undefined;
  return {
    ...(toolName ? { toolName } : {}),
    ...(subagent ? { subagent } : {}),
  };
}

export function normalizeSubagentStatus(raw: string | undefined): string {
  const lower = (raw ?? "running").trim().toLowerCase();
  if (lower === "completed" || lower === "done") return "completed";
  if (lower === "failed" || lower === "error") return "failed";
  if (lower === "canceled" || lower === "cancelled" || lower === "denied" || lower === "rejected") {
    return "cancelled";
  }
  if (lower === "pending") return "pending";
  return "in_progress";
}

export function inferSubagentStepToolKind(toolName: string): string {
  const effective = stripToolServerPrefix(toolName).toLowerCase();
  const token = normalizeToken(effective);
  if (
    token === "todowrite" ||
    token === "todoread" ||
    token === "updateplan" ||
    token === "taskcreate" ||
    token === "taskupdate"
  ) {
    return "todo";
  }
  if (token === "websearch" || (effective.includes("web") && effective.includes("search"))) {
    return "web_search";
  }
  if (effective.includes("web") || effective.includes("fetch") || effective.includes("http")) {
    return "fetch";
  }
  if (effective.includes("grep") || effective.includes("glob") || effective.includes("search") || effective.includes("find")) {
    return "search";
  }
  if (effective.includes("read") || effective.includes("view") || effective.includes("list") || effective.includes("cat")) {
    return "read";
  }
  if (
    effective.includes("bash") ||
    effective.includes("shell") ||
    effective.includes("exec") ||
    effective.includes("terminal") ||
    effective.includes("command")
  ) {
    return "execute";
  }
  if (effective.includes("write") || effective.includes("edit") || effective.includes("replace") || effective.includes("patch")) {
    return "edit";
  }
  return "other";
}

function isSwarmSubagentSpawn(rawInput: Record<string, unknown> | undefined): boolean {
  if (!rawInput) return false;
  const action = readFirstStringCI(rawInput, ["action"], 32);
  if (action?.toLowerCase() === "add") return true;
  const brief = readFirstStringCI(rawInput, ["brief"], 64);
  return Boolean(brief);
}

function hasSubagentRawInputSignature(rawInput: Record<string, unknown> | undefined): boolean {
  if (!rawInput) return false;
  if (
    readFirstStringCI(rawInput, [
      "subagent_type",
      "subAgentType",
      "agent_type",
      "agentType",
      "childSessionId",
      "child_session_id",
      "initialPrompt",
      "initial_prompt",
    ])
  ) {
    return true;
  }
  const hasPrompt = Boolean(readFirstStringCI(rawInput, ["prompt", "brief", "instruction"]));
  if (hasPrompt && readFirstStringCI(rawInput, ["typeName", "type_name", "role"])) {
    return true;
  }
  return false;
}

const MANAGEMENT_TOOL_TOKENS = new Set([
  "taskoutput",
  "taskstop",
  "tasklist",
  "taskget",
  "managesubagents",
]);

const SUBAGENT_SPAWN_TOKENS = new Set([
  "agent",
  "task",
  "subagent",
  "invokesubagent",
  "dispatchagent",
  "createagent",
  "spawnagent",
  "delegate",
  "delegatetask",
  "runsubagent",
]);

/**
 * Determines whether a tool call represents a subagent delegation across
 * direct ACP agents AND desktop aggregator hubs (Paseo, OpenCode, Qwen, etc.)
 * that host third-party ACP/native agents.
 */
export function isSubagentToolCall(params: {
  name?: string;
  title?: string;
  kind?: string;
  rawInput?: Record<string, unknown>;
  hasExplicitSubagent?: boolean;
  hasSubagentActivity?: boolean;
}): boolean {
  if (params.hasExplicitSubagent) return true;
  const rawName = (params.name ?? "").trim();
  const strippedToken = normalizeToken(stripToolServerPrefix(rawName));
  const fullToken = normalizeToken(rawName);
  if (MANAGEMENT_TOOL_TOKENS.has(strippedToken) || MANAGEMENT_TOOL_TOKENS.has(fullToken)) {
    return false;
  }
  if (params.hasSubagentActivity) return true;
  const normKind = (params.kind ?? "").trim().toLowerCase();
  if (normKind === "subagent" || normKind === "sub_agent") return true;
  if (strippedToken === "swarm" || fullToken === "swarm") {
    return isSwarmSubagentSpawn(params.rawInput);
  }
  if (SUBAGENT_SPAWN_TOKENS.has(strippedToken) || SUBAGENT_SPAWN_TOKENS.has(fullToken)) {
    return true;
  }
  const titleLower = (params.title ?? "").trim().toLowerCase();
  const titleToken = normalizeToken(titleLower);
  if (titleLower.startsWith("subagent:") || titleToken === "subagent") {
    return true;
  }
  return hasSubagentRawInputSignature(params.rawInput);
}

export interface ParsedFoldedSubagentTranscript {
  steps: SubagentStepSnapshot[];
  stepCount: number;
  status?: string;
  subtitle?: string;
  currentActivity?: string;
  result?: string;
  truncated?: boolean;
}

const FOLDED_RUNNING_RE = /^\[([^\]]+)\]\s+running$/i;
const FOLDED_DONE_RE = /^\[([^\]]+)\]\s+(completed|failed|cancelled)(?:\s+\(([^)]+)\))?$/i;
const FOLDED_TOOL_RESULT_RE = /^\[([^\]]+)\]\s+(.+?)\s+(ok|failed)(?::\s*(.*))?$/i;
const FOLDED_TOOL_START_RE = /^\[([^\]]+)\]\s+(.+)$/;
const FOLDED_FINAL_RESULT_RE = /^Subagent final result:\s*(.*)$/i;
const FOLDED_FINISHED_RE = /^Subagent finished(?::\s*(.*))?$/i;
const FOLDED_TRUNCATED_RE = /^\.\.\.\[earlier subagent output truncated\]$/i;

/**
 * Reconstructs structured steps, live activity, status, and clean final result
 * from plain-text folded subagent transcripts (such as ACP adapters emitting
 * standard `content` text through strict ACP desktop hubs that strip `_meta`).
 *
 * Returns `undefined` when `output` does not match a folded subagent transcript,
 * leaving ordinary tool/subagent results untouched.
 */
export function parseFoldedSubagentTranscript(
  output: string | undefined,
): ParsedFoldedSubagentTranscript | undefined {
  if (!output || output.trim().length === 0) return undefined;
  const lines = output.split(/\r?\n/);

  // Pass 1: confirm at least one unambiguous folded-transcript marker exists
  // and collect known subagent labels so Markdown brackets inside final answers
  // cannot be mistaken for lifecycle markers.
  let hasStrongMarker = false;
  const knownLabels = new Set<string>();
  for (const rawLine of lines) {
    const trimmed = rawLine.trim();
    if (
      FOLDED_TRUNCATED_RE.test(trimmed) ||
      FOLDED_FINAL_RESULT_RE.test(trimmed) ||
      FOLDED_FINISHED_RE.test(trimmed)
    ) {
      hasStrongMarker = true;
      continue;
    }
    const m =
      FOLDED_RUNNING_RE.exec(trimmed) ??
      FOLDED_DONE_RE.exec(trimmed) ??
      FOLDED_TOOL_RESULT_RE.exec(trimmed);
    if (m) {
      hasStrongMarker = true;
      knownLabels.add(m[1]!.trim());
    }
  }
  if (!hasStrongMarker) return undefined;

  const steps: SubagentStepSnapshot[] = [];
  let stepCount = 0;
  let status: string | undefined;
  let subtitle: string | undefined;
  let currentActivity: string | undefined;
  let truncated = false;
  let captureMode: "none" | "final" | "finished" = "none";
  const finalResultLines: string[] = [];
  const finishedResultLines: string[] = [];

  for (const rawLine of lines) {
    const line = rawLine.trimEnd();
    const trimmed = line.trim();
    if (FOLDED_TRUNCATED_RE.test(trimmed)) {
      truncated = true;
      continue;
    }

    const finalMatch = FOLDED_FINAL_RESULT_RE.exec(trimmed);
    if (finalMatch) {
      captureMode = "final";
      finalResultLines.length = 0;
      const inline = finalMatch[1]?.trim();
      if (inline) finalResultLines.push(inline);
      continue;
    }

    const finishedMatch = FOLDED_FINISHED_RE.exec(trimmed);
    if (finishedMatch) {
      captureMode = "finished";
      finishedResultLines.length = 0;
      const summary = finishedMatch[1]?.trim();
      if (summary) {
        subtitle = summary;
        currentActivity = summary;
      }
      if (!status || status === "in_progress") {
        status = "completed";
      }
      continue;
    }

    if (captureMode !== "none") {
      // Only break out of result capture when a lifecycle marker carries a known subagent label.
      const bracketProbe = /^\[([^\]]+)\]\s+/.exec(trimmed);
      const isKnownLabelLine = bracketProbe !== null && knownLabels.has(bracketProbe[1]!.trim());
      if (!isKnownLabelLine) {
        if (captureMode === "final") {
          finalResultLines.push(rawLine);
        } else {
          finishedResultLines.push(rawLine);
        }
        continue;
      }
      captureMode = "none";
    }

    const runMatch = FOLDED_RUNNING_RE.exec(trimmed);
    if (runMatch) {
      if (!status) status = "in_progress";
      if (!currentActivity) currentActivity = "Running";
      continue;
    }

    const doneMatch = FOLDED_DONE_RE.exec(trimmed);
    if (doneMatch) {
      const doneStatus = normalizeSubagentStatus(doneMatch[2]);
      status = doneStatus;
      const detailStr = doneMatch[3]?.trim();
      if (detailStr) {
        subtitle = detailStr.replace(/\s*,\s*/g, " · ");
        currentActivity = `${doneStatus} (${detailStr})`;
      } else {
        currentActivity = doneStatus;
      }
      continue;
    }

    const resMatch = FOLDED_TOOL_RESULT_RE.exec(trimmed);
    if (resMatch) {
      const toolLabel = resMatch[2]!.trim();
      const stepStatus = resMatch[3]!.toLowerCase() === "ok" ? "completed" : "failed";
      const snippet = resMatch[4]?.trim();
      const toolNorm = normalizeToken(toolLabel);
      // Match the most recent in-progress step for this tool label to update in place.
      let matchedIdx = -1;
      for (let i = steps.length - 1; i >= 0; i -= 1) {
        const s = steps[i]!;
        if (s.status !== "in_progress") continue;
        const stepPrefix = (s.title ?? "").split(/[:\s]/)[0] ?? "";
        if (normalizeToken(stepPrefix) === toolNorm || normalizeToken(s.title ?? "") === toolNorm) {
          matchedIdx = i;
          break;
        }
      }
      if (matchedIdx >= 0) {
        const prev = steps[matchedIdx]!;
        steps[matchedIdx] = {
          ...prev,
          status: stepStatus,
          ...(snippet ? { text: clipBounded(snippet, MAX_STEP_TEXT_CHARS) } : {}),
        };
      } else {
        stepCount += 1;
        steps.push({
          id: `folded_${stepCount}`,
          kind: "tool",
          title: clipBounded(toolLabel, MAX_STEP_TITLE_CHARS),
          toolKind: inferSubagentStepToolKind(toolLabel),
          status: stepStatus,
          ...(snippet ? { text: clipBounded(snippet, MAX_STEP_TEXT_CHARS) } : {}),
        });
        if (steps.length > MAX_SUBAGENT_STEPS) {
          steps.splice(0, steps.length - MAX_SUBAGENT_STEPS);
          truncated = true;
        }
      }
      continue;
    }

    const startMatch = FOLDED_TOOL_START_RE.exec(trimmed);
    if (startMatch) {
      const lbl = startMatch[1]!.trim();
      const body = startMatch[2]!.trim();
      if (body.length > 0 && (knownLabels.size === 0 || knownLabels.has(lbl))) {
        stepCount += 1;
        const toolPrefix = body.split(/[:\s]/)[0] ?? body;
        steps.push({
          id: `folded_${stepCount}`,
          kind: "tool",
          title: clipBounded(body, MAX_STEP_TITLE_CHARS),
          toolKind: inferSubagentStepToolKind(toolPrefix),
          status: "in_progress",
        });
        if (steps.length > MAX_SUBAGENT_STEPS) {
          steps.splice(0, steps.length - MAX_SUBAGENT_STEPS);
          truncated = true;
        }
        currentActivity = clipBounded(body, 200);
        if (!status) status = "in_progress";
      }
    }
  }

  const finalText = finalResultLines.join("\n").trim();
  const finishedText = finishedResultLines.join("\n").trim();
  const result = finalText || finishedText || undefined;

  return {
    steps,
    stepCount,
    ...(status ? { status } : {}),
    ...(subtitle ? { subtitle: clipBounded(subtitle, 200) } : {}),
    ...(currentActivity ? { currentActivity: clipBounded(currentActivity, 200) } : {}),
    ...(result ? { result: clipBounded(result, MAX_RESULT_CHARS) } : {}),
    ...(truncated ? { truncated: true } : {}),
  };
}

function firstLine(text: string | undefined, maxChars = 100): string | undefined {
  if (!text) return undefined;
  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (trimmed.length > 0) return clipBounded(trimmed, maxChars);
  }
  return undefined;
}

function buildSubagentDisplayTitle(
  agentType: string | undefined,
  description: string | undefined,
  fallback: string,
): string {
  const cleanType = agentType?.trim();
  const cleanDesc = description?.trim();
  if (cleanType && cleanDesc) {
    if (cleanDesc.toLowerCase().startsWith(cleanType.toLowerCase())) {
      return clipBounded(cleanDesc, 120);
    }
    return clipBounded(`${cleanType}: ${cleanDesc}`, 120);
  }
  if (cleanDesc) return clipBounded(cleanDesc, 120);
  if (cleanType) return clipBounded(cleanType, 80);
  return fallback;
}

export interface SynthesizedSubagentResult {
  title: string;
  subagent: SubagentSnapshot;
  /** Clean result text suitable for `rawOutput` (omits in-progress folded transcripts). */
  cleanOutput?: string;
  /** Whether plain-text `rawOutput` was parsed as a folded subagent transcript. */
  fromFoldedTranscript: boolean;
}

/**
 * Synthesizes a canonical `SubagentSnapshot` + concise display title from any
 * bridge/ACP tool call payload (`name`, `title`, `status`, `rawInput`,
 * `rawOutput`, optional `metadata`).
 */
export function synthesizeSubagentSnapshot(params: {
  name?: string;
  title?: string;
  status?: string;
  rawInput?: Record<string, unknown>;
  rawOutput?: unknown;
  metadata?: Record<string, unknown>;
}): SynthesizedSubagentResult {
  const input = params.rawInput;
  const meta = params.metadata;

  const explicitAgentType = readFirstStringCI(
    input,
    [
      "subagent_type",
      "subAgentType",
      "agent_type",
      "agentType",
      "typeName",
      "type_name",
      "type",
      "provider",
      "agent",
    ],
    80,
  );
  const roleVal = readFirstStringCI(input, ["role", "name"], 80);
  const explicitDesc = readFirstStringCI(input, ["description", "title", "task", "goal"], 240);
  const prompt = readFirstStringCI(
    input,
    ["prompt", "initialPrompt", "initial_prompt", "brief", "message", "instruction"],
    MAX_PROMPT_CHARS,
  );

  // When both a short type (e.g. "research") and a descriptive role (e.g.
  // "Codebase Researcher") are present, keep the short type as the badge and
  // promote Role to the headline unless an explicit description was given.
  let agentType: string | undefined;
  let description: string | undefined;
  if (explicitAgentType) {
    agentType = explicitAgentType;
    description =
      explicitDesc ??
      (roleVal && roleVal.toLowerCase() !== explicitAgentType.toLowerCase() ? roleVal : undefined);
  } else {
    agentType = roleVal;
    description = explicitDesc;
  }
  if (!description && prompt) {
    description = firstLine(prompt, 100);
  }

  const childId =
    readFirstStringCI(input, ["childSessionId", "child_session_id", "agentId", "sessionId"], 120) ??
    readFirstStringCI(meta, ["childSessionId", "sessionId", "agentId", "subagentId"], 120);
  const metaActivity = readFirstStringCI(meta, ["subAgentActivity", "currentActivity"], 200);
  const metaSubtitle = readFirstStringCI(meta, ["subtitle", "summary"], 200);

  const readableOut = extractReadableToolOutput(params.rawOutput, 16_000);
  const folded = parseFoldedSubagentTranscript(readableOut);

  const effectiveStatus = folded?.status ?? (params.status ? normalizeSubagentStatus(params.status) : undefined);
  const effectiveResult = folded
    ? folded.result
    : readableOut
      ? clipBounded(readableOut, MAX_RESULT_CHARS)
      : undefined;
  const effectiveActivity = metaActivity ?? folded?.currentActivity;
  const effectiveSubtitle = folded?.subtitle ?? metaSubtitle;

  const fallbackTitle = params.title?.trim() || params.name?.trim() || "Subagent";
  const displayTitle = buildSubagentDisplayTitle(agentType, description, fallbackTitle);

  const subagent: SubagentSnapshot = {
    ...(childId ? { id: childId } : {}),
    ...(agentType ? { agentType } : {}),
    ...(displayTitle ? { title: displayTitle } : {}),
    ...(description ? { description } : {}),
    ...(effectiveSubtitle ? { subtitle: effectiveSubtitle } : {}),
    ...(prompt ? { prompt } : {}),
    ...(effectiveStatus ? { status: effectiveStatus } : {}),
    ...(effectiveActivity ? { currentActivity: effectiveActivity } : {}),
    ...(folded && folded.stepCount > 0 ? { stepCount: folded.stepCount } : {}),
    ...(folded && folded.steps.length > 0 ? { steps: folded.steps } : {}),
    ...(effectiveResult ? { result: effectiveResult } : {}),
    ...(folded?.truncated ? { truncated: true } : {}),
  };

  return {
    title: displayTitle,
    subagent,
    ...(effectiveResult ? { cleanOutput: effectiveResult } : {}),
    fromFoldedTranscript: Boolean(folded),
  };
}
