import crypto from "node:crypto";
import {
  assertStrictWebSocketUrl,
  compactDiffTexts,
  ConfigOption,
  ConfigOptionValue,
  DiffContent,
  EngineDescriptor,
  EventRecord,
  extractReadableToolOutput,
  InteractionQuestion,
  InteractionQuestionOption,
  InteractionType,
  isSubagentToolCall,
  normalizeAgentPath,
  parseFoldedSubagentTranscript,
  PendingPermission,
  PermissionOption,
  ProjectDescriptor,
  ProjectKind,
  readFirstStringCI,
  SessionConfigSnapshot,
  SlashCommandInfo,
  synthesizeSubagentSnapshot,
  ThreadEventKind,
  ThreadSummary,
  WorkspaceDescriptor,
  WorkspaceKind,
} from "@kiteon/protocol";

const MAX_TEXT_CHARS = 32_768;
const MAX_INPUT_FIELD_CHARS = 4_096;
const MAX_INPUT_FIELDS = 24;
export const MAX_SEEN_TOOL_CALL_IDS = 4_000;
export const MAX_PERMISSION_ID_CHARS = 128;
const MAX_SUBAGENT_STEPS = 40;
const MAX_SUBAGENT_STEP_TITLE_CHARS = 200;
const MAX_SUBAGENT_STEP_TEXT_CHARS = 1_500;
const MAX_SUBAGENT_RESULT_CHARS = 6_000;
// Match DaemonCore's 2 MiB plaintext budget (~2.68 MiB base64 AES-256-GCM) so
// mobile clients decrypt rapidly and tab switches stay well below socket caps.
export const MAX_SYNC_BATCH_BYTES = 2 * 1024 * 1024;

export interface SubagentStepSummary {
  id: string;
  kind: "thought" | "message" | "tool" | "error";
  title?: string;
  toolKind?: string;
  status?: string;
  text?: string;
  ts?: number;
}

export interface SubagentSnapshotPayload {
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
  steps?: SubagentStepSummary[];
  result?: string;
  startedAt?: number;
  updatedAt?: number;
}

export interface PaseoProviderSubagentDescriptorLike {
  id: string;
  parentAgentId: string;
  parentSubagentId?: string | null;
  provider?: string;
  title?: string | null;
  description?: string | null;
  status?: string;
  createdAt?: string;
  updatedAt?: string;
  toolCallId?: string | null;
  cwd?: string | null;
  subtitle?: string | null;
}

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
  metadata?: Record<string, unknown>;
}

export interface PaseoPermissionResponseLike {
  behavior: "allow" | "deny";
  selectedActionId?: string;
  updatedInput?: Record<string, unknown>;
  message?: string;
}

export interface PaseoProjectLike {
  projectId: string;
  projectKey?: string;
  projectDisplayName?: string;
  projectCustomName?: string | null;
  projectRootPath?: string;
  projectKind?: string;
}

export interface PaseoWorkspaceLike {
  id: string;
  parentWorkspaceId?: string;
  projectId?: string;
  projectDisplayName?: string;
  projectCustomName?: string | null;
  projectRootPath?: string;
  workspaceDirectory?: string;
  worktreeSlug?: string;
  projectKind?: string;
  workspaceKind?: string;
  name?: string;
  title?: string | null;
  pinnedAt?: string | null;
  labels?: string[];
  internal?: boolean;
  background?: boolean;
  archivingAt?: string | null;
  status?: string;
  activityAt?: string | null;
  createdAt?: string;
  gitRuntime?: {
    currentBranch?: string | null;
    isPaseoOwnedWorktree?: boolean;
    isDirty?: boolean | null;
  } | null;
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
  const trimmed = rawUrl.trim();
  if (trimmed.includes("?") || trimmed.includes("#")) {
    throw new Error("paseoUrl must not include query strings or hash fragments");
  }
  const parsed = assertStrictWebSocketUrl(trimmed, "paseoUrl");
  if (parsed.search || parsed.hash) {
    throw new Error("paseoUrl must not include query strings or hash fragments");
  }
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

export function clipLabelBounded(value: string, maxChars: number): string {
  const cleaned = value.replace(/[\x00-\x1f\x7f]/g, " ").replace(/\s+/g, " ").trim();
  if (cleaned.length <= maxChars) return cleaned;
  let cut = maxChars;
  if (cut > 0) {
    const code = cleaned.charCodeAt(cut - 1);
    if (code >= 0xd800 && code <= 0xdbff) {
      cut -= 1;
    }
  }
  if (maxChars > 3 && cut > 3) {
    let end = cut - 3;
    if (end > 0) {
      const code = cleaned.charCodeAt(end - 1);
      if (code >= 0xd800 && code <= 0xdbff) {
        end -= 1;
      }
    }
    return `${cleaned.slice(0, end)}...`;
  }
  return cleaned.slice(0, cut);
}

export function aliasPermissionId(rawId: string): string {
  if (rawId.length <= MAX_PERMISSION_ID_CHARS && !/[\x00-\x1f\x7f]/.test(rawId)) {
    return rawId;
  }
  const hash = crypto.createHash("sha256").update(rawId, "utf8").digest("hex").slice(0, 24);
  const safePrefix = rawId.replace(/[\x00-\x1f\x7f]/g, "_").slice(0, MAX_PERMISSION_ID_CHARS - 26);
  return `${safePrefix}__${hash}`;
}

export function recordSeenToolCallId(
  seenToolCallIds: Set<string>,
  callId: string,
  maxSize = MAX_SEEN_TOOL_CALL_IDS,
): boolean {
  const alreadySeen = seenToolCallIds.has(callId);
  seenToolCallIds.add(callId);
  while (seenToolCallIds.size > maxSize) {
    const oldest = seenToolCallIds.values().next().value;
    if (oldest === undefined) break;
    seenToolCallIds.delete(oldest);
  }
  return alreadySeen;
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

const FORBIDDEN_OBJECT_KEYS = new Set(["__proto__", "constructor", "prototype"]);

export function sanitizeRawInput(input: unknown): Record<string, unknown> | undefined {
  if (!input || typeof input !== "object" || Array.isArray(input)) return undefined;
  const out: Record<string, unknown> = {};
  let count = 0;
  for (const [key, val] of Object.entries(input as Record<string, unknown>)) {
    if (FORBIDDEN_OBJECT_KEYS.has(key)) continue;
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

function leafLabelForPath(normalizedPath: string, fallback = "Workspace"): string {
  const trimmed = normalizedPath.trim().replace(/\/+$/, "");
  if (!trimmed) return fallback;
  const idx = trimmed.lastIndexOf("/");
  const tail = idx >= 0 ? trimmed.substring(idx + 1) : trimmed;
  return tail || trimmed || fallback;
}

function normalizeProjectKind(raw: string | undefined): ProjectKind | undefined {
  if (raw === "directory" || raw === "git" || raw === "non_git") return raw;
  return undefined;
}

export function isVisiblePaseoWorkspace(
  ws: PaseoWorkspaceLike | undefined | null,
): ws is PaseoWorkspaceLike {
  return Boolean(
    ws &&
      typeof ws.id === "string" &&
      ws.id.trim().length > 0 &&
      ws.internal !== true &&
      ws.background !== true &&
      !ws.archivingAt,
  );
}

export function mapPaseoProjectToDescriptor(project: PaseoProjectLike): ProjectDescriptor {
  const rootPath = normalizeAgentPath(project.projectRootPath?.trim() || ".");
  const name =
    project.projectCustomName?.trim() ||
    project.projectDisplayName?.trim() ||
    leafLabelForPath(rootPath, project.projectId);
  const kind = normalizeProjectKind(project.projectKind);
  return {
    projectId: project.projectId.trim(),
    name: clipStringBounded(name, 160),
    rootPath,
    ...(kind ? { kind } : {}),
  };
}

export function mapPaseoWorkspaceToDescriptor(
  ws: PaseoWorkspaceLike,
  project?: ProjectDescriptor,
): WorkspaceDescriptor {
  const rawPath =
    ws.workspaceDirectory?.trim() ||
    ws.projectRootPath?.trim() ||
    project?.rootPath ||
    ".";
  const cwd = normalizeAgentPath(rawPath);
  const kind: WorkspaceKind = ws.workspaceKind === "worktree" ? "worktree" : "directory";
  const title =
    ws.title?.trim() ||
    ws.name?.trim() ||
    ws.worktreeSlug?.trim() ||
    leafLabelForPath(cwd, ws.id);
  const projectId = ws.projectId?.trim() || project?.projectId || undefined;
  const projectName =
    project?.name ||
    ws.projectCustomName?.trim() ||
    ws.projectDisplayName?.trim() ||
    undefined;
  const branch = ws.gitRuntime?.currentBranch?.trim() || undefined;
  const pinned = Boolean(ws.pinnedAt);
  const createdAt = ws.createdAt ? parseIsoTimestampMs(ws.createdAt, 0) : 0;
  const activityAt = ws.activityAt ? parseIsoTimestampMs(ws.activityAt, 0) : 0;
  const updatedAt = activityAt > 0 ? activityAt : createdAt;

  return {
    workspaceId: ws.id.trim(),
    title: clipStringBounded(title, 160),
    cwd,
    ...(projectId ? { projectId } : {}),
    ...(projectName ? { projectName: clipStringBounded(projectName, 160) } : {}),
    kind,
    ...(branch ? { branch: clipStringBounded(branch, 200) } : {}),
    ...(pinned ? { pinned: true } : {}),
    ...(createdAt > 0 ? { createdAt } : {}),
    ...(updatedAt > 0 ? { updatedAt } : {}),
  };
}

export function mapPaseoAgentToThreadSummary(
  agent: PaseoAgentSnapshotLike,
  latestSeq: number,
  pendingPermissionsCount?: number,
  workspace?: WorkspaceDescriptor,
  project?: ProjectDescriptor,
): ThreadSummary {
  const now = Date.now();
  const createdAt = parseIsoTimestampMs(agent.createdAt, now);
  const updatedAt = parseIsoTimestampMs(agent.updatedAt, createdAt);
  const rawTitle = agent.title?.trim() || "Untitled Session";
  const title = clipLabelBounded(rawTitle, 160) || "Untitled Session";
  const permCount = pendingPermissionsCount ?? agent.pendingPermissions?.length ?? 0;
  const workspaceId = agent.workspaceId?.trim() || workspace?.workspaceId || undefined;
  const projectId = workspace?.projectId || project?.projectId || undefined;
  const projectName = project?.name || workspace?.projectName || undefined;
  const workspaceTitle = workspace?.title || undefined;
  const workspaceKind = workspace?.kind || undefined;
  const branch = workspace?.branch || undefined;
  return {
    threadId: agent.id,
    title,
    cwd: normalizeAgentPath(agent.cwd || workspace?.cwd || "."),
    activeSegmentId: segmentIdForAgent(agent.id),
    activeEngineId: agent.provider,
    status: mapPaseoStatusToKiteon(agent.status, permCount),
    latestSeq,
    createdAt,
    updatedAt,
    ...(projectId ? { projectId } : {}),
    ...(projectName ? { projectName } : {}),
    ...(workspaceId ? { workspaceId } : {}),
    ...(workspaceTitle ? { workspaceTitle } : {}),
    ...(workspaceKind ? { workspaceKind } : {}),
    ...(branch ? { branch } : {}),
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
      verificationTier: "gate0_verified",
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

function normalizeToolToken(value: string): string {
  return value.trim().toLowerCase().replace(/[^a-z0-9]+/g, "");
}

function isTodoToolName(name: string): boolean {
  const token = normalizeToolToken(name);
  return (
    token === "todowrite" ||
    token === "todoread" ||
    token === "updateplan" ||
    token === "taskcreate" ||
    token === "taskupdate"
  );
}

export function isSubagentToolName(name: string): boolean {
  const lower = name.trim().toLowerCase();
  if (!lower) return false;
  const token = normalizeToolToken(lower);
  if (token === "taskoutput" || token === "taskstop" || token === "tasklist" || token === "taskget") {
    return false;
  }
  if (
    token === "agent" ||
    token === "task" ||
    token === "subagent" ||
    token === "invokesubagent" ||
    token === "dispatchagent" ||
    token === "createagent" ||
    token === "spawnagent"
  ) {
    return true;
  }
  return (
    lower === "mcp__paseo__create_agent" ||
    lower === "paseo.create_agent" ||
    lower.endsWith("__create_agent") ||
    lower.endsWith(".create_agent")
  );
}

function isRedundantToolValue(toolName: string, value: string): boolean {
  const trimmed = value.trim();
  if (!trimmed) return true;
  const valTok = normalizeToolToken(trimmed);
  if (!valTok) return true;
  const toolTok = normalizeToolToken(toolName);
  if (toolTok && valTok === toolTok) return true;
  return (
    valTok === "bash" ||
    valTok === "shell" ||
    valTok === "terminal" ||
    valTok === "webfetch" ||
    valTok === "websearch" ||
    valTok === "fetch" ||
    valTok === "todowrite" ||
    valTok === "todoread" ||
    valTok === "read" ||
    valTok === "edit" ||
    valTok === "write" ||
    valTok === "search" ||
    valTok === "grep" ||
    valTok === "glob" ||
    valTok === "agent" ||
    valTok === "task"
  );
}

function inferToolKindFromName(name: string): string {
  const lower = name.trim().toLowerCase();
  if (!lower) return "other";
  if (isSubagentToolName(lower)) return "subagent";
  if (isTodoToolName(lower)) return "todo";
  const token = normalizeToolToken(lower);
  if (token === "websearch") return "web_search";
  if (token === "webfetch" || lower.includes("fetch") || lower.includes("http")) return "fetch";
  if (lower.includes("grep") || lower.includes("glob") || lower.includes("search") || lower.includes("find")) {
    return "search";
  }
  if (lower.includes("read") || lower.includes("view") || lower.includes("list") || lower.includes("cat")) {
    return "read";
  }
  if (lower.includes("bash") || lower.includes("shell") || lower.includes("exec") || lower.includes("terminal") || lower.includes("command")) {
    return "execute";
  }
  if (lower.includes("write") || lower.includes("edit") || lower.includes("replace") || lower.includes("patch")) {
    return "edit";
  }
  return "other";
}

function readFirstNonEmptyString(obj: Record<string, unknown> | undefined, keys: readonly string[]): string | undefined {
  return readFirstStringCI(obj, keys);
}

function extractReadableOutput(raw: unknown, maxChars = MAX_TEXT_CHARS): string | undefined {
  return extractReadableToolOutput(raw, maxChars);
}

export function normalizePaseoSubagentStatus(raw: string | undefined): string {
  const lower = (raw ?? "running").trim().toLowerCase();
  if (lower === "completed" || lower === "done") return "completed";
  if (lower === "failed" || lower === "error") return "failed";
  if (lower === "canceled" || lower === "cancelled") return "cancelled";
  return "in_progress";
}

function buildSubagentTitle(agentType: string | undefined, description: string | undefined, fallback: string): string {
  const cleanType = agentType?.trim();
  const cleanDesc = description?.trim();
  if (cleanType && cleanDesc) {
    if (cleanDesc.toLowerCase().startsWith(cleanType.toLowerCase())) {
      return clipStringBounded(cleanDesc, 120);
    }
    return clipStringBounded(`${cleanType}: ${cleanDesc}`, 120);
  }
  if (cleanDesc) return clipStringBounded(cleanDesc, 120);
  if (cleanType) return clipStringBounded(cleanType, 80);
  return fallback;
}

export function mapPaseoTimelineItemToSubagentStep(
  item: PaseoTimelineItemLike,
  fallbackId: string,
  ts?: number,
): SubagentStepSummary | null {
  if (!item || typeof item !== "object" || typeof item.type !== "string") return null;
  switch (item.type) {
    case "reasoning": {
      const text = typeof item.text === "string" ? item.text.trim() : "";
      if (!text) return null;
      return {
        id: fallbackId,
        kind: "thought",
        text: clipStringBounded(text, MAX_SUBAGENT_STEP_TEXT_CHARS),
        ...(ts !== undefined ? { ts } : {}),
      };
    }
    case "assistant_message": {
      const text = typeof item.text === "string" ? item.text.trim() : "";
      if (!text) return null;
      return {
        id: fallbackId,
        kind: "message",
        text: clipStringBounded(text, MAX_SUBAGENT_STEP_TEXT_CHARS),
        ...(ts !== undefined ? { ts } : {}),
      };
    }
    case "tool_call": {
      const callId = typeof item.callId === "string" && item.callId.length > 0 ? item.callId : fallbackId;
      const meta = extractToolDetailMetadata(item.name || "Tool", item.detail, item.error, item.metadata);
      const rawStatus = (item.status ?? "running").toLowerCase();
      const status =
        rawStatus === "completed"
          ? "completed"
          : rawStatus === "failed" || rawStatus === "canceled" || rawStatus === "cancelled"
            ? "failed"
            : "in_progress";
      return {
        id: callId,
        kind: "tool",
        title: clipStringBounded(meta.title, MAX_SUBAGENT_STEP_TITLE_CHARS),
        toolKind: meta.kind,
        status,
        ...(meta.output ? { text: clipStringBounded(meta.output, MAX_SUBAGENT_STEP_TEXT_CHARS) } : {}),
        ...(ts !== undefined ? { ts } : {}),
      };
    }
    case "error": {
      const msg = typeof item.message === "string" ? item.message.trim() : "";
      if (!msg) return null;
      return {
        id: fallbackId,
        kind: "error",
        text: clipStringBounded(msg, MAX_SUBAGENT_STEP_TEXT_CHARS),
        ...(ts !== undefined ? { ts } : {}),
      };
    }
    case "notification": {
      if (item.level === "error" && typeof item.message === "string" && item.message.trim().length > 0) {
        return {
          id: fallbackId,
          kind: "error",
          text: clipStringBounded(item.message.trim(), MAX_SUBAGENT_STEP_TEXT_CHARS),
          ...(ts !== undefined ? { ts } : {}),
        };
      }
      return null;
    }
    default:
      return null;
  }
}

function extractToolDetailMetadata(
  name: string,
  detail: Record<string, unknown> | undefined,
  errorVal?: unknown,
  metadata?: Record<string, unknown>,
  rawStatus?: string,
): {
  title: string;
  kind: string;
  locations: string[];
  diffs: DiffContent[];
  rawInput?: Record<string, unknown>;
  output?: string;
  subagent?: SubagentSnapshotPayload;
} {
  const detailType = typeof detail?.type === "string" ? detail.type : "unknown";
  const locations: string[] = [];
  const diffs: DiffContent[] = [];
  let title = name || "Tool";
  let kind = "other";
  let rawInput: Record<string, unknown> | undefined;
  let output: string | undefined;
  let subagent: SubagentSnapshotPayload | undefined;

  if (detailType === "shell") {
    kind = "execute";
    const cmd = typeof detail?.command === "string" ? detail.command.trim() : "";
    const hasMeaningfulCmd = cmd.length > 0 && !isRedundantToolValue(name, cmd);
    title = hasMeaningfulCmd ? `Shell: ${clipStringBounded(cmd, 120)}` : (name || "Bash");
    rawInput = sanitizeRawInput({
      ...(hasMeaningfulCmd ? { command: cmd } : {}),
      cwd: detail?.cwd,
    });
    if (typeof detail?.output === "string" && detail.output.length > 0) {
      output = clipStringBounded(detail.output);
    }
  } else if (detailType === "read") {
    kind = "read";
    const fp = normalizeDetailPath(detail?.filePath);
    if (fp && !isRedundantToolValue(name, fp)) {
      locations.push(fp);
      title = `Read ${fp}`;
    } else {
      title = name || "Read";
    }
    rawInput = sanitizeRawInput({
      ...(fp && !isRedundantToolValue(name, fp) ? { filePath: fp } : {}),
      offset: detail?.offset,
      limit: detail?.limit,
    });
    if (typeof detail?.content === "string" && detail.content.length > 0) {
      output = clipStringBounded(detail.content);
    }
  } else if (detailType === "edit") {
    const fp = normalizeDetailPath(detail?.filePath);
    const hasDiff = typeof detail?.newString === "string" || (typeof detail?.unifiedDiff === "string" && detail.unifiedDiff.length > 0);
    if (isTodoToolName(name) && !hasDiff) {
      kind = "todo";
      title = name || "TodoWrite";
    } else {
      kind = "edit";
      if (fp && !isRedundantToolValue(name, fp)) {
        locations.push(fp);
        title = `Edit ${fp}`;
      } else {
        title = name || "Edit";
      }
      if (fp && !isRedundantToolValue(name, fp) && typeof detail?.newString === "string") {
        const compacted = compactDiffTexts(
          typeof detail.oldString === "string" ? detail.oldString : undefined,
          detail.newString,
          { contextLines: 5, maxChars: 16_384 },
        );
        diffs.push({
          path: fp,
          ...(compacted.oldText !== undefined ? { oldText: compacted.oldText } : {}),
          newText: compacted.newText,
        });
      } else if (typeof detail?.unifiedDiff === "string" && detail.unifiedDiff.length > 0) {
        output = clipStringBounded(detail.unifiedDiff);
      }
      rawInput = sanitizeRawInput(fp && !isRedundantToolValue(name, fp) ? { filePath: fp } : undefined);
    }
  } else if (detailType === "write") {
    const fp = normalizeDetailPath(detail?.filePath);
    const hasContent = typeof detail?.content === "string";
    if (isTodoToolName(name) && !hasContent) {
      kind = "todo";
      title = name || "TodoWrite";
    } else {
      kind = "edit";
      if (fp && !isRedundantToolValue(name, fp)) {
        locations.push(fp);
        title = `Write ${fp}`;
      } else {
        title = name || "Write";
      }
      if (fp && !isRedundantToolValue(name, fp) && typeof detail?.content === "string") {
        const compacted = compactDiffTexts(undefined, detail.content, { maxChars: 16_384 });
        diffs.push({
          path: fp,
          newText: compacted.newText,
        });
      }
      rawInput = sanitizeRawInput(fp && !isRedundantToolValue(name, fp) ? { filePath: fp } : undefined);
    }
  } else if (detailType === "search") {
    const isWebSearch = detail?.toolName === "web_search" || normalizeToolToken(name) === "websearch";
    kind = isWebSearch ? "web_search" : "search";
    const query = typeof detail?.query === "string" ? detail.query.trim() : "";
    const hasMeaningfulQuery = query.length > 0 && !isRedundantToolValue(name, query);
    title = hasMeaningfulQuery ? `Search: ${clipStringBounded(query, 100)}` : (name || "Search");
    if (Array.isArray(detail?.filePaths)) {
      for (const p of detail.filePaths.slice(0, 16)) {
        const norm = normalizeDetailPath(p);
        if (norm && !isRedundantToolValue(name, norm)) locations.push(norm);
      }
    }
    rawInput = sanitizeRawInput({
      ...(hasMeaningfulQuery ? { query } : {}),
      toolName: detail?.toolName,
    });
    if (typeof detail?.content === "string" && detail.content.length > 0) {
      output = clipStringBounded(detail.content);
    }
  } else if (detailType === "fetch") {
    kind = "fetch";
    const url = typeof detail?.url === "string" ? detail.url.trim() : "";
    const hasMeaningfulUrl = url.length > 0 && !isRedundantToolValue(name, url);
    title = hasMeaningfulUrl ? `Fetch ${clipStringBounded(url, 100)}` : (name || "WebFetch");
    rawInput = sanitizeRawInput({
      ...(hasMeaningfulUrl ? { url } : {}),
      prompt: detail?.prompt,
    });
    if (typeof detail?.result === "string" && detail.result.length > 0) {
      output = clipStringBounded(detail.result);
    }
  } else if (detailType === "sub_agent") {
    kind = "subagent";
    const agentType = typeof detail?.subAgentType === "string" && detail.subAgentType.trim().length > 0
      ? detail.subAgentType.trim()
      : undefined;
    const desc = typeof detail?.description === "string" && detail.description.trim().length > 0
      ? detail.description.trim()
      : undefined;
    const childId = typeof detail?.childSessionId === "string" && detail.childSessionId.trim().length > 0
      ? detail.childSessionId.trim()
      : undefined;
    const logText = typeof detail?.log === "string" && detail.log.trim().length > 0
      ? clipStringBounded(detail.log, MAX_SUBAGENT_RESULT_CHARS)
      : undefined;
    const metaActivity = typeof metadata?.subAgentActivity === "string" && metadata.subAgentActivity.trim().length > 0
      ? clipStringBounded(metadata.subAgentActivity.trim(), 200)
      : undefined;
    const steps: SubagentStepSummary[] = [];
    if (Array.isArray(detail?.actions)) {
      for (const act of detail.actions.slice(-MAX_SUBAGENT_STEPS)) {
        if (!act || typeof act !== "object") continue;
        const rec = act as Record<string, unknown>;
        const toolName = typeof rec.toolName === "string" ? rec.toolName.trim() : "";
        const summary = typeof rec.summary === "string" ? rec.summary.trim() : "";
        const idx = typeof rec.index === "number" ? rec.index : steps.length + 1;
        if (!toolName && !summary) continue;
        steps.push({
          id: `act_${idx}`,
          kind: "tool",
          title: clipStringBounded(summary ? `${toolName}: ${summary}` : toolName, MAX_SUBAGENT_STEP_TITLE_CHARS),
          toolKind: inferToolKindFromName(toolName),
          status: "completed",
        });
      }
    }
    title = buildSubagentTitle(agentType, desc, name || "Subagent");
    const foldedLog = steps.length === 0 ? parseFoldedSubagentTranscript(logText) : undefined;
    const effectiveSteps: SubagentStepSummary[] =
      steps.length > 0 ? steps : (foldedLog?.steps ?? []);
    const effectiveStepCount =
      steps.length > 0 ? steps.length : (foldedLog?.stepCount ?? 0);
    const effectiveResult = foldedLog ? foldedLog.result : logText;
    if (effectiveResult) output = effectiveResult;
    const lastStepTitle = effectiveSteps.length > 0 ? effectiveSteps[effectiveSteps.length - 1]!.title : undefined;
    subagent = {
      ...(childId ? { id: childId } : {}),
      ...(agentType ? { agentType: clipStringBounded(agentType, 80) } : {}),
      ...(desc ? { description: clipStringBounded(desc, 200) } : {}),
      ...(foldedLog?.subtitle ? { subtitle: foldedLog.subtitle } : {}),
      ...(foldedLog?.status
        ? { status: foldedLog.status }
        : rawStatus
          ? { status: normalizePaseoSubagentStatus(rawStatus) }
          : {}),
      ...(metaActivity || foldedLog?.currentActivity || lastStepTitle
        ? { currentActivity: metaActivity ?? foldedLog?.currentActivity ?? lastStepTitle }
        : {}),
      ...(effectiveStepCount > 0 ? { stepCount: effectiveStepCount } : {}),
      ...(effectiveSteps.length > 0 ? { steps: effectiveSteps } : {}),
      ...(effectiveResult ? { result: effectiveResult } : {}),
      ...(foldedLog?.truncated ? { truncated: true } : {}),
    };
  } else if (detailType === "plain_text") {
    const lbl = typeof detail?.label === "string" ? detail.label.trim() : "";
    if (lbl) title = clipStringBounded(lbl, 120);
    const rawText = typeof detail?.text === "string" && detail.text.length > 0 ? detail.text : undefined;
    const foldedText = parseFoldedSubagentTranscript(rawText);
    const isPlainSubagent =
      Boolean(foldedText) ||
      isSubagentToolCall({
        name,
        title: lbl || name,
        hasSubagentActivity: Boolean(metadata?.subAgentActivity),
      });
    if (isPlainSubagent) {
      kind = "subagent";
      const synth = synthesizeSubagentSnapshot({
        name,
        title: lbl || name,
        status: rawStatus,
        rawOutput: rawText,
        metadata,
      });
      title = synth.title;
      subagent = synth.subagent;
      output = synth.fromFoldedTranscript ? synth.cleanOutput : rawText ? clipStringBounded(rawText) : undefined;
    } else {
      if (rawText) output = clipStringBounded(rawText);
      kind = inferToolKindFromName(name);
    }
  } else if (detailType === "plan") {
    title = "Plan";
    kind = "todo";
    if (typeof detail?.text === "string" && detail.text.length > 0) {
      output = clipStringBounded(detail.text);
    }
  } else {
    const inputObj =
      detail?.input && typeof detail.input === "object" && !Array.isArray(detail.input)
        ? (detail.input as Record<string, unknown>)
        : undefined;
    rawInput = sanitizeRawInput(detail?.input);
    output = extractReadableOutput(detail?.output);
    kind = inferToolKindFromName(name);
    const foldedOut = parseFoldedSubagentTranscript(output);
    const isGenericSubagent =
      kind === "subagent" ||
      Boolean(foldedOut) ||
      isSubagentToolCall({
        name,
        title,
        kind,
        rawInput: inputObj,
        hasSubagentActivity: Boolean(metadata?.subAgentActivity),
      });

    if (isGenericSubagent) {
      kind = "subagent";
      const synth = synthesizeSubagentSnapshot({
        name,
        title,
        status: rawStatus,
        rawInput: inputObj,
        rawOutput: detail?.output,
        metadata,
      });
      title = synth.title;
      subagent = synth.subagent;
      if (synth.fromFoldedTranscript) {
        output = synth.cleanOutput;
      }
    } else if (kind === "fetch") {
      const url = readFirstNonEmptyString(inputObj, ["url", "uri", "href"]);
      if (url && !isRedundantToolValue(name, url)) {
        title = `Fetch ${clipStringBounded(url, 100)}`;
      }
    } else if (kind === "search" || kind === "web_search") {
      const q = readFirstNonEmptyString(inputObj, ["query", "pattern", "search_term", "regex"]);
      if (q && !isRedundantToolValue(name, q)) {
        title = `Search: ${clipStringBounded(q, 100)}`;
      }
    } else if (kind === "execute") {
      const cmd = readFirstNonEmptyString(inputObj, ["command", "cmd", "script"]);
      if (cmd && !isRedundantToolValue(name, cmd)) {
        title = `Shell: ${clipStringBounded(cmd, 120)}`;
      }
    } else if (kind === "read" || kind === "edit") {
      const fp = normalizeDetailPath(readFirstNonEmptyString(inputObj, ["filePath", "file_path", "path"]));
      if (fp && !isRedundantToolValue(name, fp)) {
        locations.push(fp);
        title = `${kind === "read" ? "Read" : "Edit"} ${fp}`;
      }
    } else if (normalizeToolToken(name) === "taskoutput") {
      const desc = readFirstNonEmptyString(inputObj, ["description", "task_id", "taskId", "agent_id"]);
      if (desc) {
        title = `TaskOutput: ${clipStringBounded(desc, 80)}`;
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
      if (subagent) {
        subagent = {
          ...subagent,
          status: "failed",
          result: clipStringBounded(output, MAX_SUBAGENT_RESULT_CHARS),
        };
      }
    }
  }

  return { title, kind, locations, diffs, rawInput, output, subagent };
}

const MAX_INTERACTION_QUESTIONS = 16;
const MAX_INTERACTION_OPTIONS = 24;
const MAX_PERMISSION_DESCRIPTION_CHARS = 16_000;
const REPASEO_ACTION_RE = /^repaseo:q:(\d+):(\d+)$/;

function isPlainRecord(val: unknown): val is Record<string, unknown> {
  return Boolean(val && typeof val === "object" && !Array.isArray(val));
}

function parseSingleInteractionQuestion(raw: unknown): InteractionQuestion | null {
  if (!isPlainRecord(raw)) return null;
  const questionText =
    typeof raw.question === "string" && raw.question.trim().length > 0
      ? clipStringBounded(raw.question.trim(), 2_000)
      : typeof raw.prompt === "string" && raw.prompt.trim().length > 0
        ? clipStringBounded(raw.prompt.trim(), 2_000)
        : "";
  if (!questionText) return null;

  const id = typeof raw.id === "string" && raw.id.trim().length > 0 ? clipStringBounded(raw.id.trim(), 128) : undefined;
  const header =
    typeof raw.header === "string" && raw.header.trim().length > 0
      ? clipStringBounded(raw.header.trim(), 128)
      : undefined;
  const multiSelect = raw.multiSelect === true || raw.is_multi_select === true;
  const options: InteractionQuestionOption[] = [];
  if (Array.isArray(raw.options)) {
    for (const opt of raw.options) {
      if (options.length >= MAX_INTERACTION_OPTIONS) break;
      if (typeof opt === "string" && opt.trim().length > 0) {
        options.push({ label: clipStringBounded(opt.trim(), 400) });
      } else if (isPlainRecord(opt)) {
        const label =
          typeof opt.label === "string" && opt.label.trim().length > 0
            ? clipStringBounded(opt.label.trim(), 400)
            : typeof opt.name === "string" && opt.name.trim().length > 0
              ? clipStringBounded(opt.name.trim(), 400)
              : typeof opt.value === "string" && opt.value.trim().length > 0
                ? clipStringBounded(opt.value.trim(), 400)
                : "";
        if (!label) continue;
        const description =
          typeof opt.description === "string" && opt.description.trim().length > 0
            ? clipStringBounded(opt.description.trim(), 1_000)
            : undefined;
        const value =
          typeof opt.value === "string" && opt.value.trim().length > 0
            ? clipStringBounded(opt.value.trim(), 400)
            : undefined;
        const optionId =
          typeof opt.optionId === "string" && opt.optionId.trim().length > 0
            ? clipStringBounded(opt.optionId.trim(), 128)
            : undefined;
        options.push({
          label,
          ...(description ? { description } : {}),
          ...(value ? { value } : {}),
          ...(optionId ? { optionId } : {}),
        });
      }
    }
  }

  return {
    ...(id ? { id } : {}),
    ...(header ? { header } : {}),
    question: questionText,
    ...(multiSelect ? { multiSelect: true } : {}),
    ...(raw.allowOther === false || raw.allow_other === false ? { allowOther: false } : {}),
    options,
  };
}

function extractStructuredQuestionsFromPaseoPermission(perm: PaseoPermissionRequestLike): {
  questions: InteractionQuestion[];
  isRepaseoQuestion: boolean;
} {
  const detailInput = isPlainRecord(perm.detail?.input) ? perm.detail.input : undefined;
  const rawReq = isPlainRecord(perm.metadata?.rawRequest) ? perm.metadata.rawRequest : undefined;
  const rawToolCall = isPlainRecord(rawReq?.toolCall) ? rawReq.toolCall : undefined;
  const rawToolInput = isPlainRecord(rawToolCall?.rawInput) ? rawToolCall.rawInput : undefined;

  const repaseoMeta =
    (isPlainRecord(rawToolInput?.repaseo) ? rawToolInput.repaseo : undefined) ??
    (isPlainRecord(perm.input?.repaseo) ? perm.input.repaseo : undefined) ??
    (isPlainRecord(detailInput?.repaseo) ? detailInput.repaseo : undefined);

  const actions = Array.isArray(perm.actions) ? perm.actions : [];
  const actionIds = new Set(actions.map((a) => a.id));
  const repaseoActionMatches = actions
    .map((act) => ({ act, match: REPASEO_ACTION_RE.exec(act.id) }))
    .filter((x): x is { act: PaseoPermissionActionLike; match: RegExpExecArray } => x.match !== null);

  const isRepaseoQuestion =
    (Boolean(repaseoMeta) && repaseoMeta!.kind === "question") || repaseoActionMatches.length > 0;
  const repaseoQuestionIndex =
    repaseoMeta &&
    typeof repaseoMeta.questionIndex === "number" &&
    Number.isInteger(repaseoMeta.questionIndex) &&
    repaseoMeta.questionIndex >= 0
      ? repaseoMeta.questionIndex
      : repaseoActionMatches.length > 0
        ? Number(repaseoActionMatches[0]!.match[1])
        : undefined;

  const rawQuestionsSource = Array.isArray(perm.input?.questions)
    ? perm.input.questions
    : Array.isArray(detailInput?.questions)
      ? detailInput.questions
      : Array.isArray(rawToolInput?.questions)
        ? rawToolInput.questions
        : undefined;

  const questions: InteractionQuestion[] = [];
  if (rawQuestionsSource && rawQuestionsSource.length > 0) {
    const sliced =
      isRepaseoQuestion &&
      repaseoQuestionIndex !== undefined &&
      repaseoQuestionIndex < rawQuestionsSource.length
        ? [{ raw: rawQuestionsSource[repaseoQuestionIndex], qIdx: repaseoQuestionIndex }]
        : rawQuestionsSource
            .slice(0, MAX_INTERACTION_QUESTIONS)
            .map((raw, idx) => ({ raw, qIdx: idx }));

    for (const { raw, qIdx } of sliced) {
      const parsed = parseSingleInteractionQuestion(raw);
      if (!parsed) continue;
      let boundCount = 0;
      const boundOptions: InteractionQuestionOption[] = parsed.options.map((opt, optIdx) => {
        const repaseoId = `repaseo:q:${qIdx}:${optIdx}`;
        if (actionIds.has(repaseoId)) {
          boundCount += 1;
          return { ...opt, optionId: repaseoId };
        }
        const directId = `q:${qIdx}:${optIdx}`;
        if (actionIds.has(directId)) {
          boundCount += 1;
          return { ...opt, optionId: directId };
        }
        // Only trust an embedded optionId from rawInput if it matches an authoritative Paseo action.
        if (opt.optionId && actionIds.has(opt.optionId)) {
          boundCount += 1;
          return { ...opt, optionId: aliasPermissionId(opt.optionId) };
        }
        if (opt.optionId) {
          const { optionId: _ignored, ...rest } = opt;
          return rest;
        }
        return opt;
      });
      const allBoundToRepaseo =
        isRepaseoQuestion && boundOptions.length > 0 && boundCount === boundOptions.length;
      questions.push({
        ...parsed,
        ...(allBoundToRepaseo ? { allowOther: false } : {}),
        options: boundOptions,
      });
    }
  } else if (repaseoActionMatches.length > 0) {
    // Fallback when a Paseo ACP bridge forwards `repaseo:q:<qIdx>:<optIdx>` actions
    // without embedding the original `rawInput.questions` metadata. Restrict to the
    // active `repaseoQuestionIndex` group so distinct step indices are never merged.
    const activeGroupIdx = repaseoQuestionIndex ?? Number(repaseoActionMatches[0]!.match[1]);
    const groupMatches = repaseoActionMatches.filter(({ match }) => Number(match[1]) === activeGroupIdx);
    const opts: InteractionQuestionOption[] = groupMatches
      .slice(0, MAX_INTERACTION_OPTIONS)
      .map(({ act }) => {
        const rawLabel = (act.label ?? act.id).trim();
        const nlIdx = rawLabel.indexOf("\n");
        const label = nlIdx >= 0 ? rawLabel.slice(0, nlIdx).trim() : rawLabel;
        const desc = nlIdx >= 0 ? rawLabel.slice(nlIdx + 1).trim() : undefined;
        return {
          label: clipStringBounded(label || act.id, 400),
          ...(desc ? { description: clipStringBounded(desc, 1_000) } : {}),
          optionId: aliasPermissionId(act.id),
        };
      });
    if (opts.length > 0) {
      const rawTitle = perm.title?.trim() || perm.name?.trim() || "Question";
      const headerMatch = /^\[([^\]]{1,60})\]\s+(.+)$/.exec(rawTitle);
      const parsedHeader = headerMatch ? headerMatch[1]!.trim() : undefined;
      const parsedQuestion = headerMatch ? headerMatch[2]!.trim() : rawTitle;
      questions.push({
        ...(parsedHeader ? { header: parsedHeader } : {}),
        question: clipStringBounded(parsedQuestion, 2_000),
        allowOther: false,
        options: opts,
      });
    }
  }

  return { questions, isRepaseoQuestion };
}

export function mapPaseoPermissionToKiteon(
  threadId: string,
  perm: PaseoPermissionRequestLike,
  createdAt = Date.now(),
): PendingPermission {
  const meta = extractToolDetailMetadata(perm.title || perm.name || "Permission", perm.detail);
  const { questions, isRepaseoQuestion } = extractStructuredQuestionsFromPaseoPermission(perm);

  const rawPermKind = (perm.kind ?? "").trim().toLowerCase();
  const interactionType: InteractionType =
    rawPermKind === "question" || isRepaseoQuestion || questions.length > 0
      ? "question"
      : rawPermKind === "plan" || perm.detail?.type === "plan"
        ? "plan"
        : rawPermKind === "mode"
          ? "mode"
          : "permission";

  const hasExplicitActions = Boolean(perm.actions && perm.actions.length > 0);
  const options: PermissionOption[] = hasExplicitActions
    ? perm.actions!.map((act) => ({
        optionId: aliasPermissionId(act.id),
        name: clipLabelBounded(act.label?.trim() || act.id, 160) || "Option",
        kind: act.behavior === "deny" ? "reject_once" : "allow_once",
      }))
    : interactionType === "question" && questions.length > 0
      ? []
      : [
          { optionId: "allow", name: "Allow", kind: "allow_once" },
          { optionId: "deny", name: "Deny", kind: "reject_once" },
        ];

  const detailText =
    (perm.detail?.type === "plan" || perm.detail?.type === "plain_text") &&
    typeof perm.detail.text === "string" &&
    perm.detail.text.trim().length > 0
      ? clipStringBounded(perm.detail.text.trim(), MAX_PERMISSION_DESCRIPTION_CHARS)
      : undefined;
  const description =
    typeof perm.description === "string" && perm.description.trim().length > 0
      ? clipStringBounded(perm.description.trim(), MAX_PERMISSION_DESCRIPTION_CHARS)
      : detailText;

  const rawInput = sanitizeRawInput(perm.input) ?? meta.rawInput;
  const resolvedKind = interactionType !== "permission" ? interactionType : meta.kind;

  return {
    requestId: aliasPermissionId(perm.id),
    threadId,
    segmentId: segmentIdForAgent(threadId),
    title: clipLabelBounded(perm.title?.trim() || meta.title || perm.name || "Permission Request", 240) || "Permission Request",
    kind: resolvedKind,
    interactionType,
    ...(description ? { description } : {}),
    ...(questions.length > 0 ? { questions } : {}),
    ...(meta.locations.length > 0 ? { locations: meta.locations } : {}),
    ...(meta.diffs.length > 0 ? { diffs: meta.diffs } : {}),
    ...(rawInput ? { rawInput } : {}),
    options,
    createdAt,
  };
}

function copySafeRecord(src: Record<string, unknown> | undefined): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  if (!src) return out;
  for (const [k, v] of Object.entries(src)) {
    if (FORBIDDEN_OBJECT_KEYS.has(k)) continue;
    out[k] = v;
  }
  return out;
}

function normalizeAnswersToStringMap(
  answers: Record<string, string | string[]> | undefined,
): Record<string, string> | undefined {
  if (!answers) return undefined;
  const out: Record<string, string> = {};
  for (const [key, val] of Object.entries(answers)) {
    if (FORBIDDEN_OBJECT_KEYS.has(key) || key.length === 0) continue;
    if (typeof val === "string") {
      out[key] = val;
    } else if (Array.isArray(val)) {
      out[key] = val.filter((v) => typeof v === "string" && v.trim().length > 0).join(", ");
    }
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

export function mapKiteonPermissionReplyToPaseo(
  outcome: "selected" | "cancelled",
  optionId: string | undefined,
  pending?: PendingPermission,
  extra?: {
    answers?: Record<string, string | string[]>;
    updatedInput?: Record<string, unknown>;
    message?: string;
  },
  originalRawInput?: Record<string, unknown>,
): PaseoPermissionResponseLike {
  const hasCustomActions = Boolean(
    pending?.options.some((o) => o.optionId !== "allow" && o.optionId !== "deny"),
  );

  if (outcome === "cancelled") {
    const repaseoDecline = pending?.options.find(
      (o) =>
        /^repaseo:q:\d+:decline$/i.test(o.optionId) &&
        (o.kind.toLowerCase().startsWith("reject") || o.kind.toLowerCase().startsWith("deny")),
    );
    const message = extra?.message?.trim() || "Cancelled by user";
    return {
      behavior: "deny",
      ...(repaseoDecline ? { selectedActionId: repaseoDecline.optionId } : {}),
      message,
    };
  }

  const normalizedAnswers = normalizeAnswersToStringMap(extra?.answers);
  const hasStructuredUpdate = Boolean(
    normalizedAnswers || (extra?.updatedInput && Object.keys(extra.updatedInput).length > 0),
  );
  if (hasStructuredUpdate) {
    const mergedUpdatedInput: Record<string, unknown> = {
      ...copySafeRecord(originalRawInput),
      ...copySafeRecord(extra?.updatedInput),
    };
    if (normalizedAnswers) {
      const existingAnswers = isPlainRecord(mergedUpdatedInput.answers)
        ? copySafeRecord(mergedUpdatedInput.answers as Record<string, unknown>)
        : {};
      mergedUpdatedInput.answers = { ...existingAnswers, ...normalizedAnswers };
    }
    const matchedAction =
      optionId && hasCustomActions
        ? pending?.options.find((opt) => opt.optionId === optionId)
        : undefined;
    const message = extra?.message?.trim();
    return {
      behavior: "allow",
      ...(matchedAction ? { selectedActionId: matchedAction.optionId } : {}),
      updatedInput: mergedUpdatedInput,
      ...(message ? { message } : {}),
    };
  }

  if (!optionId) {
    return { behavior: "deny", message: extra?.message?.trim() || "No option selected" };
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

  const message = extra?.message?.trim();
  return {
    behavior: isDeny ? "deny" : "allow",
    ...(optionId && hasCustomActions ? { selectedActionId: optionId } : {}),
    ...(message ? { message } : {}),
  };
}

export function mapPaseoTimelineItemToEvent(
  item: PaseoTimelineItemLike,
  seenToolCallIds: Set<string>,
  fallbackToolCallId?: string,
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
      const callId = typeof item.callId === "string" && item.callId.length > 0
        ? item.callId
        : fallbackToolCallId ?? `tc_${seenToolCallIds.size + 1}`;
      const alreadySeen = recordSeenToolCallId(seenToolCallIds, callId);
      const rawStatus = (item.status ?? "running").toLowerCase();
      const status =
        rawStatus === "completed"
          ? "completed"
          : rawStatus === "failed" || rawStatus === "canceled" || rawStatus === "cancelled"
            ? (rawStatus === "failed" ? "failed" : "cancelled")
            : "in_progress";
      const meta = extractToolDetailMetadata(item.name || "Tool", item.detail, item.error, item.metadata, item.status);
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
          ...(meta.subagent ? { subagent: meta.subagent } : {}),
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
  if (payload.subagent && typeof payload.subagent === "object" && !Array.isArray(payload.subagent)) {
    const sub = payload.subagent as Record<string, unknown>;
    const rawSteps = Array.isArray(sub.steps) ? sub.steps : [];
    payload.subagent = {
      ...(typeof sub.id === "string" ? { id: sub.id } : {}),
      ...(typeof sub.agentType === "string" ? { agentType: sub.agentType } : {}),
      ...(typeof sub.title === "string" ? { title: clipStringBounded(sub.title, 160) } : {}),
      ...(typeof sub.description === "string" ? { description: clipStringBounded(sub.description, 200) } : {}),
      ...(typeof sub.subtitle === "string" ? { subtitle: clipStringBounded(sub.subtitle, 160) } : {}),
      ...(typeof sub.status === "string" ? { status: sub.status } : {}),
      ...(typeof sub.currentActivity === "string" ? { currentActivity: clipStringBounded(sub.currentActivity, 160) } : {}),
      ...(typeof sub.stepCount === "number" ? { stepCount: sub.stepCount } : {}),
      ...(typeof sub.prompt === "string" ? { prompt: clipStringBounded(sub.prompt, 512) } : {}),
      ...(typeof sub.result === "string" ? { result: clipStringBounded(sub.result, 1024) } : {}),
      ...(rawSteps.length > 0
        ? {
            steps: rawSteps.slice(-8).map((st) =>
              st && typeof st === "object"
                ? {
                    id: typeof (st as Record<string, unknown>).id === "string" ? (st as Record<string, unknown>).id : "",
                    kind: typeof (st as Record<string, unknown>).kind === "string" ? (st as Record<string, unknown>).kind : "tool",
                    ...(typeof (st as Record<string, unknown>).title === "string"
                      ? { title: clipStringBounded((st as Record<string, unknown>).title as string, 120) }
                      : {}),
                    ...(typeof (st as Record<string, unknown>).status === "string"
                      ? { status: (st as Record<string, unknown>).status }
                      : {}),
                  }
                : st,
            ),
          }
        : {}),
    };
  }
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
