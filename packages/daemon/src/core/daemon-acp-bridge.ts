import crypto from "node:crypto";
import {
  compactDiffTexts,
  DiffContent,
  EventRecord,
  extractKiteonToolMeta,
  InteractionType,
  isSubagentToolCall,
  normalizeAgentPath,
  PendingPermission,
  PermissionOption,
  SessionConfigSnapshot,
  SlashCommandInfo,
  synthesizeSubagentSnapshot,
  ThreadEventKind,
  ThreadSummary,
} from "@kiteon/protocol";
import { AcpClient, AcpPermissionOutcome, JsonRpcNotification } from "../acp/acp-client.js";
import { MAX_SANDBOX_FILE_BYTES, SandboxFsError, WorkspaceFsSandbox } from "../acp/fs-sandbox.js";
import { EventJournal } from "../store/event-journal.js";
import {
  boundSubagentPayload,
  boundToolIoValue,
  DIFF_PREVIEW_TRUNC_MARKER,
  extractChunkText,
  extractNormalizedDiffs,
  extractNormalizedLocations,
  extractStructuredQuestionsFromInput,
  extractToolContentText,
  MAX_LIVE_CHUNK_UTF8_BYTES,
  mergeConfigOptions,
  normalizeTitlePaths,
  parseConfigOptions,
  pathLeaf,
  sanitizeThreadTitle,
  splitTextByUtf8Bytes,
  truncateByUtf8Bytes,
} from "./daemon-acp-parsers.js";

const MAX_PENDING_PERMISSIONS_PER_THREAD = 16;

export interface PendingPermissionEntry {
  info: PendingPermission;
  resolve: (outcome: AcpPermissionOutcome) => void;
  timer?: NodeJS.Timeout;
}

export interface ThreadRuntime {
  threadId: string;
  segmentId: string;
  engineId: string;
  engineSessionId: string;
  client: AcpClient;
  inFlightTurn: boolean;
  detached?: boolean;
  cancelGraceTimer?: NodeJS.Timeout;
  activePlanToolId?: string;
  pendingPermissions: Map<string, PendingPermissionEntry>;
  config: SessionConfigSnapshot;
}

export interface DaemonRuntimeHost {
  readonly dataDir: string;
  readonly journal: EventJournal;
  readonly runtimes: Map<string, ThreadRuntime>;
  readonly pendingPermissionTimeoutMs: number;
  readonly isShuttingDown: () => boolean;
  readonly appendAndBroadcast: (
    threadId: string,
    segmentId: string,
    kind: ThreadEventKind,
    payload: Record<string, unknown>,
  ) => EventRecord;
  readonly broadcastThreadUpdated: (thread: ThreadSummary) => void;
  readonly recordEngineCatalog: (engineId: string, config: SessionConfigSnapshot) => void;
}

export function installWorkspaceFsHandlers(
  host: DaemonRuntimeHost,
  acp: AcpClient,
  hostCwd: string,
  getRuntime: () => ThreadRuntime | null,
): void {
  const sandbox = new WorkspaceFsSandbox({
    workspaceRootHost: hostCwd,
    deniedRootsHost: [host.dataDir],
  });
  acp.setFsHandlers({
    readTextFile: async (params) => {
      const runtime = getRuntime();
      if (host.isShuttingDown() || runtime?.detached) {
        throw new SandboxFsError(-32000, "Session is no longer active");
      }
      const res = sandbox.readTextFile(params.path, params.line, params.limit);
      return { content: res.content };
    },
    writeTextFile: async (params) => {
      const runtime = getRuntime();
      if (!runtime || runtime.detached || host.isShuttingDown()) {
        throw new SandboxFsError(-32000, "File writes require an active thread session");
      }
      if (typeof params.content !== "string") {
        throw new SandboxFsError(-32602, "fs/write_text_file content must be a string");
      }
      if (Buffer.byteLength(params.content, "utf8") > MAX_SANDBOX_FILE_BYTES) {
        throw new SandboxFsError(-32000, `Write payload exceeds safety size limit (${MAX_SANDBOX_FILE_BYTES} bytes)`);
      }

      const existing = sandbox.readExistingForDiff(params.path);
      const compacted = compactDiffTexts(existing.oldText, params.content);
      const normalizedPath = normalizeAgentPath(existing.hostPath);
      const diffEntry: DiffContent = {
        path: normalizedPath,
        ...(compacted.oldText !== undefined ? { oldText: compacted.oldText } : {}),
        newText: compacted.newText,
      };
      const contentBytes = Buffer.byteLength(params.content, "utf8");
      const isPreviewTruncated =
        compacted.newText.endsWith(DIFF_PREVIEW_TRUNC_MARKER) ||
        (compacted.oldText?.endsWith(DIFF_PREVIEW_TRUNC_MARKER) ?? false);
      const baseTitle = existing.existed
        ? `Write file: ${existing.relativePath}`
        : `Create file: ${existing.relativePath}`;
      const sizeKb = Math.max(1, Math.ceil(contentBytes / 1024));
      const title = isPreviewTruncated
        ? `${baseTitle} (${contentBytes} bytes / ~${sizeKb} KiB — [truncated preview])`
        : baseTitle;
      const description = isPreviewTruncated
        ? `Approval diff preview was truncated; full write payload is ${contentBytes} bytes (~${sizeKb} KiB).`
        : undefined;

      const outcome = await requestLocalPermission(host, runtime, {
        title,
        ...(description ? { description } : {}),
        kind: "edit",
        locations: [normalizedPath],
        diffs: [diffEntry],
        options: [
          { optionId: "allow_once", name: "Allow", kind: "allow_once" },
          { optionId: "reject_once", name: "Reject", kind: "reject_once" },
        ],
      });

      if (
        runtime.detached ||
        host.isShuttingDown() ||
        outcome.outcome !== "selected" ||
        outcome.optionId !== "allow_once"
      ) {
        throw new SandboxFsError(-32000, "File write rejected by user");
      }

      sandbox.commitWriteTextFile(params.path, params.content, {
        expectedExisted: existing.existed,
        ...(existing.sha256 ? { expectedSha256: existing.sha256 } : {}),
      });
      return null;
    },
  });
}

function armPermissionTimeout(host: DaemonRuntimeHost, runtime: ThreadRuntime, requestId: string): NodeJS.Timeout {
  const timer = setTimeout(() => {
    const entry = runtime.pendingPermissions.get(requestId);
    if (!entry) return;
    runtime.pendingPermissions.delete(requestId);
    entry.resolve({ outcome: "cancelled", message: "Permission request timed out" });
    if (!runtime.detached && !host.isShuttingDown() && host.journal.getThread(runtime.threadId)) {
      host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_resolved", {
        requestId,
        outcome: "cancelled",
        reason: "timeout",
      });
      if (runtime.pendingPermissions.size === 0) {
        const updated = host.journal.updateThread(runtime.threadId, {
          status: runtime.inFlightTurn ? "running" : "idle",
        });
        host.broadcastThreadUpdated(updated);
      }
    }
  }, host.pendingPermissionTimeoutMs);
  timer.unref?.();
  return timer;
}

function requestLocalPermission(
  host: DaemonRuntimeHost,
  runtime: ThreadRuntime,
  spec: {
    title: string;
    description?: string;
    kind: string;
    locations: string[];
    diffs: DiffContent[];
    options: PermissionOption[];
  },
): Promise<AcpPermissionOutcome> {
  if (runtime.detached || host.isShuttingDown()) {
    return Promise.resolve({ outcome: "cancelled" });
  }
  if (runtime.pendingPermissions.size >= MAX_PENDING_PERMISSIONS_PER_THREAD) {
    return Promise.reject(
      new SandboxFsError(
        -32000,
        `Too many pending permission requests on thread (max ${MAX_PENDING_PERMISSIONS_PER_THREAD})`,
      ),
    );
  }
  return new Promise<AcpPermissionOutcome>((resolve) => {
    const requestId = `perm_${crypto.randomBytes(6).toString("hex")}`;
    const info: PendingPermission = {
      requestId,
      threadId: runtime.threadId,
      segmentId: runtime.segmentId,
      title: spec.title,
      kind: spec.kind,
      interactionType: "permission",
      ...(spec.description ? { description: spec.description } : {}),
      ...(spec.locations.length > 0 ? { locations: spec.locations } : {}),
      ...(spec.diffs.length > 0 ? { diffs: spec.diffs } : {}),
      options: spec.options,
      createdAt: Date.now(),
    };
    const timer = armPermissionTimeout(host, runtime, requestId);
    runtime.pendingPermissions.set(requestId, { info, resolve, timer });
    const waitingThread = host.journal.updateThread(runtime.threadId, { status: "waiting_permission" });
    host.broadcastThreadUpdated(waitingThread);
    host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_request", {
      ...info,
    });
  });
}

export function cancelAllPendingPermissions(host: DaemonRuntimeHost, runtime: ThreadRuntime, silent = false): void {
  for (const [requestId, entry] of runtime.pendingPermissions.entries()) {
    if (entry.timer) {
      clearTimeout(entry.timer);
      entry.timer = undefined;
    }
    runtime.pendingPermissions.delete(requestId);
    entry.resolve({ outcome: "cancelled" });
    if (!silent && host.journal.getThread(runtime.threadId)) {
      host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_resolved", {
        requestId,
        outcome: "cancelled",
      });
    }
  }
}

export function detachRuntime(host: DaemonRuntimeHost, runtime: ThreadRuntime, silent = false): void {
  runtime.detached = true;
  if (runtime.cancelGraceTimer) {
    clearTimeout(runtime.cancelGraceTimer);
    runtime.cancelGraceTimer = undefined;
  }
  cancelAllPendingPermissions(host, runtime, silent);
  runtime.client.removeAllListeners("notification");
  runtime.client.setPermissionHandler(async () => ({ outcome: "cancelled" }));
  runtime.client.setFsHandlers({ readTextFile: null, writeTextFile: null });
}

export function attachAcpHandlers(host: DaemonRuntimeHost, runtime: ThreadRuntime): void {
  runtime.client.setPermissionHandler((params) => {
    if (runtime.detached || host.isShuttingDown()) {
      return Promise.resolve<AcpPermissionOutcome>({ outcome: "cancelled" });
    }
    if (runtime.pendingPermissions.size >= MAX_PENDING_PERMISSIONS_PER_THREAD) {
      return Promise.reject(
        new SandboxFsError(
          -32000,
          `Too many pending permission requests on thread (max ${MAX_PENDING_PERMISSIONS_PER_THREAD})`,
        ),
      );
    }
    return new Promise<AcpPermissionOutcome>((resolve) => {
      const requestId = `perm_${crypto.randomBytes(6).toString("hex")}`;
      const toolCall = (params.toolCall && typeof params.toolCall === "object" ? params.toolCall : {}) as Record<
        string,
        unknown
      >;
      const rawOptions = Array.isArray(params.options) ? params.options : [];
      const options: PermissionOption[] = rawOptions
        .filter((o): o is Record<string, unknown> => typeof o === "object" && o !== null)
        .map((o) => ({
          optionId: String(o.optionId ?? ""),
          name: String(o.name ?? o.optionId ?? ""),
          kind: String(o.kind ?? "other"),
        }))
        .filter((o) => o.optionId.length > 0);

      const locations = extractNormalizedLocations(toolCall.locations);
      const diffs = extractNormalizedDiffs(toolCall.content);
      const rawInputObj =
        toolCall.rawInput && typeof toolCall.rawInput === "object" && !Array.isArray(toolCall.rawInput)
          ? (toolCall.rawInput as Record<string, unknown>)
          : undefined;
      const boundedRawInput = rawInputObj
        ? (boundToolIoValue(rawInputObj) as Record<string, unknown> | undefined)
        : undefined;
      const rawContentText = extractToolContentText(toolCall.content);
      const description =
        rawContentText && rawContentText.trim().length > 0
          ? truncateByUtf8Bytes(rawContentText.trim(), 16 * 1024)
          : typeof toolCall.description === "string" && toolCall.description.trim().length > 0
            ? truncateByUtf8Bytes(toolCall.description.trim(), 16 * 1024)
            : undefined;
      const questions = extractStructuredQuestionsFromInput(rawInputObj, options);
      const rawKind = typeof toolCall.kind === "string" ? toolCall.kind.trim().toLowerCase() : "";
      const rawNameToken =
        typeof toolCall.name === "string"
          ? toolCall.name
              .trim()
              .toLowerCase()
              .replace(/[^a-z0-9]+/g, "")
          : "";
      const interactionType: InteractionType =
        rawKind === "question" ||
        questions.length > 0 ||
        rawNameToken === "askquestion" ||
        rawNameToken === "askuserquestion" ||
        rawNameToken === "requestuserinput"
          ? "question"
          : rawKind === "plan" || rawNameToken === "exitplanmode"
            ? "plan"
            : rawKind === "mode"
              ? "mode"
              : "permission";

      const info: PendingPermission = {
        requestId,
        threadId: runtime.threadId,
        segmentId: runtime.segmentId,
        ...(typeof toolCall.toolCallId === "string" ? { toolCallId: toolCall.toolCallId } : {}),
        title: typeof toolCall.title === "string" ? toolCall.title : String(toolCall.name ?? "Permission required"),
        ...(typeof toolCall.kind === "string" ? { kind: toolCall.kind } : {}),
        interactionType,
        ...(description ? { description } : {}),
        ...(questions.length > 0 ? { questions } : {}),
        ...(locations.length > 0 ? { locations } : {}),
        ...(diffs.length > 0 ? { diffs } : {}),
        ...(boundedRawInput ? { rawInput: boundedRawInput } : {}),
        options,
        createdAt: Date.now(),
      };

      const timer = armPermissionTimeout(host, runtime, requestId);
      runtime.pendingPermissions.set(requestId, { info, resolve, timer });
      const waitingThread = host.journal.updateThread(runtime.threadId, { status: "waiting_permission" });
      host.broadcastThreadUpdated(waitingThread);
      host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_request", {
        ...info,
      });
    });
  });

  runtime.client.on("notification", (notif: JsonRpcNotification) => {
    if (runtime.detached || host.isShuttingDown()) return;
    dispatchNotification(host, runtime, notif);
  });

  runtime.client.on("exit", () => {
    if (runtime.cancelGraceTimer) {
      clearTimeout(runtime.cancelGraceTimer);
      runtime.cancelGraceTimer = undefined;
    }
    cancelAllPendingPermissions(host, runtime);
    if (host.runtimes.get(runtime.threadId) === runtime) {
      host.runtimes.delete(runtime.threadId);
    }
  });
}

export function dispatchNotification(
  host: DaemonRuntimeHost,
  runtime: ThreadRuntime,
  notif: JsonRpcNotification,
): void {
  if (notif.method !== "session/update") return;
  const update = notif.params?.update;
  if (!update || typeof update !== "object") return;
  handleAcpSessionUpdate(host, runtime, update as Record<string, unknown>);
}

function handleAcpSessionUpdate(
  host: DaemonRuntimeHost,
  runtime: ThreadRuntime,
  update: Record<string, unknown>,
): void {
  const su = update.sessionUpdate;
  if (typeof su !== "string") return;

  switch (su) {
    case "agent_thought_chunk": {
      const text = extractChunkText(update.content);
      if (text) {
        for (const piece of splitTextByUtf8Bytes(text, MAX_LIVE_CHUNK_UTF8_BYTES)) {
          host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "thought_chunk", { text: piece });
        }
      }
      break;
    }
    case "agent_message_chunk": {
      const text = extractChunkText(update.content);
      if (text) {
        for (const piece of splitTextByUtf8Bytes(text, MAX_LIVE_CHUNK_UTF8_BYTES)) {
          host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "message_chunk", { text: piece });
        }
      }
      break;
    }
    case "tool_call":
    case "tool_call_update": {
      const locations = extractNormalizedLocations(update.locations);
      const diffs = extractNormalizedDiffs(update.content);
      const contentText = extractToolContentText(update.content);
      const rawTitle = typeof update.title === "string" ? update.title : undefined;
      const rawInputObj =
        update.rawInput && typeof update.rawInput === "object" && !Array.isArray(update.rawInput)
          ? (update.rawInput as Record<string, unknown>)
          : undefined;
      const kiteonMeta = extractKiteonToolMeta(update._meta);
      const effectiveName =
        typeof update.name === "string" && update.name.trim().length > 0 ? update.name.trim() : kiteonMeta?.toolName;
      const hasDirectSubagent = Boolean(
        update.subagent && typeof update.subagent === "object" && !Array.isArray(update.subagent),
      );
      const fromKiteonMetaSubagent = !hasDirectSubagent && Boolean(kiteonMeta?.subagent);
      const explicitRawSubagent = hasDirectSubagent
        ? (update.subagent as Record<string, unknown>)
        : fromKiteonMetaSubagent
          ? kiteonMeta!.subagent
          : undefined;
      const synthesizedSubagent =
        !explicitRawSubagent &&
        isSubagentToolCall({
          name: effectiveName,
          title: rawTitle,
          kind: typeof update.kind === "string" ? update.kind : undefined,
          rawInput: rawInputObj,
        })
          ? synthesizeSubagentSnapshot({
              name: effectiveName,
              title: rawTitle,
              status: typeof update.status === "string" ? update.status : undefined,
              rawInput: rawInputObj,
              rawOutput: update.rawOutput !== undefined ? update.rawOutput : contentText,
            })
          : undefined;
      const rawSubagent =
        explicitRawSubagent ??
        (synthesizedSubagent ? (synthesizedSubagent.subagent as Record<string, unknown>) : undefined);
      const rawBoundedSubagent = rawSubagent ? boundSubagentPayload(rawSubagent) : undefined;
      const boundedSubagent =
        rawBoundedSubagent && Object.keys(rawBoundedSubagent).length > 0 ? rawBoundedSubagent : undefined;
      // When an adapter supplies structured `_meta.kiteon.subagent` or a folded transcript,
      // plain-text `content` is only a fallback for third-party ACP clients; avoid duplicating
      // it into `rawOutput` before a structured `subagent.result` is available.
      const effectiveRawOutput =
        update.rawOutput !== undefined
          ? boundToolIoValue(update.rawOutput)
          : fromKiteonMetaSubagent && boundedSubagent !== undefined
            ? typeof boundedSubagent.result === "string" && boundedSubagent.result.trim().length > 0
              ? boundedSubagent.result
              : undefined
            : synthesizedSubagent?.fromFoldedTranscript
              ? synthesizedSubagent.cleanOutput !== undefined
                ? boundToolIoValue(synthesizedSubagent.cleanOutput)
                : undefined
              : contentText;
      const effectiveKind =
        boundedSubagent !== undefined ? "subagent" : typeof update.kind === "string" ? update.kind : undefined;
      const effectiveTitle = rawTitle
        ? normalizeTitlePaths(rawTitle)
        : synthesizedSubagent?.title
          ? normalizeTitlePaths(synthesizedSubagent.title)
          : undefined;
      const payload: Record<string, unknown> = {
        toolCallId: String(update.toolCallId ?? ""),
        ...(effectiveName ? { name: effectiveName } : {}),
        ...(effectiveTitle ? { title: effectiveTitle } : {}),
        ...(effectiveKind ? { kind: effectiveKind } : {}),
        ...(typeof update.status === "string" ? { status: update.status } : {}),
        ...(locations.length > 0 ? { locations } : {}),
        ...(diffs.length > 0 ? { diffs } : {}),
        ...(rawInputObj ? { rawInput: boundToolIoValue(rawInputObj) } : {}),
        ...(effectiveRawOutput !== undefined ? { rawOutput: effectiveRawOutput } : {}),
        ...(boundedSubagent !== undefined ? { subagent: boundedSubagent } : {}),
      };
      host.appendAndBroadcast(
        runtime.threadId,
        runtime.segmentId,
        su === "tool_call" ? "tool_call" : "tool_call_update",
        payload,
      );
      break;
    }
    case "usage_update": {
      const used = typeof update.used === "number" ? update.used : undefined;
      const size = typeof update.size === "number" ? update.size : undefined;
      runtime.config.contextUsed = used;
      runtime.config.contextSize = size;
      host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "usage_update", {
        ...(used !== undefined ? { used } : {}),
        ...(size !== undefined ? { size } : {}),
      });
      break;
    }
    case "available_commands_update": {
      const rawCmds = Array.isArray(update.availableCommands) ? update.availableCommands : [];
      const commands: SlashCommandInfo[] = rawCmds
        .filter((c): c is Record<string, unknown> => typeof c === "object" && c !== null && typeof c.name === "string")
        .map((c) => ({
          name: String(c.name),
          ...(typeof c.description === "string" ? { description: c.description } : {}),
        }));
      runtime.config.availableCommands = commands;
      host.journal.updateConfig(runtime.threadId, runtime.config);
      host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "commands_update", { commands });
      break;
    }
    case "session_info_update": {
      if (typeof update.title === "string") {
        const rawTitle = update.title.trim();
        // Never allow an injected handoff context wrapper or a post-handoff segment
        // to clobber an already-established thread title.
        if (rawTitle.includes("<kiteon_handoff_context>") || rawTitle.includes("</kiteon_handoff_context>")) {
          break;
        }
        const title = sanitizeThreadTitle(rawTitle);
        if (!title) {
          break;
        }
        if (host.journal.isUserRenamed(runtime.threadId)) {
          break;
        }
        const segments = host.journal.getSegments(runtime.threadId);
        const currentThread = host.journal.getThread(runtime.threadId);
        const defaultLeaf = currentThread ? pathLeaf(currentThread.cwd) : "";
        const hasEstablishedTitle = Boolean(currentThread?.title) && currentThread!.title !== defaultLeaf;
        if (segments.length > 1 && hasEstablishedTitle) {
          break;
        }
        const updated = host.journal.updateThread(runtime.threadId, { title });
        host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "session_info", { title });
        host.broadcastThreadUpdated(updated);
      }
      break;
    }
    case "plan": {
      const rawEntries = Array.isArray(update.entries) ? update.entries : [];
      const entries: Array<{ content: string; priority?: string; status?: string }> = [];
      const lines: string[] = [];
      let completedCount = 0;
      for (const rawEntry of rawEntries.slice(0, 64)) {
        if (!rawEntry || typeof rawEntry !== "object" || Array.isArray(rawEntry)) continue;
        const rec = rawEntry as Record<string, unknown>;
        const content = typeof rec.content === "string" ? truncateByUtf8Bytes(rec.content.trim(), 1024) : "";
        if (!content) continue;
        const status =
          rec.status === "completed" || rec.status === "in_progress" || rec.status === "pending"
            ? rec.status
            : "pending";
        if (status === "completed") {
          completedCount += 1;
        }
        const priority =
          rec.priority === "high" || rec.priority === "medium" || rec.priority === "low" ? rec.priority : undefined;
        entries.push({
          content,
          status,
          ...(priority ? { priority } : {}),
        });
        const box = status === "completed" ? "[x]" : status === "in_progress" ? "[~]" : "[ ]";
        lines.push(`- ${box} ${content}${priority ? ` (${priority})` : ""}`);
      }
      if (entries.length === 0) {
        break;
      }
      const isFirst = !runtime.activePlanToolId;
      const toolCallId =
        runtime.activePlanToolId ?? `plan_${runtime.segmentId}_${crypto.randomBytes(4).toString("hex")}`;
      runtime.activePlanToolId = toolCallId;
      const allCompleted = completedCount === entries.length;
      host.appendAndBroadcast(runtime.threadId, runtime.segmentId, isFirst ? "tool_call" : "tool_call_update", {
        toolCallId,
        name: "plan",
        kind: "plan",
        title: `Plan (${completedCount}/${entries.length})`,
        status: allCompleted ? "completed" : "in_progress",
        rawInput: { entries },
        rawOutput: lines.join("\n"),
      });
      break;
    }
    case "current_mode_update": {
      if (typeof update.currentModeId === "string") {
        runtime.config.currentModeId = update.currentModeId;
        host.journal.updateConfig(runtime.threadId, runtime.config);
        host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "config_update", { ...runtime.config });
      }
      break;
    }
    case "config_option_update": {
      if (Array.isArray(update.configOptions)) {
        runtime.config.configOptions = mergeConfigOptions(
          runtime.config.configOptions,
          parseConfigOptions(update.configOptions),
        );
        const modelOpt = runtime.config.configOptions.find((o) => o.id === "model" || o.category === "model");
        if (modelOpt?.currentValue) {
          runtime.config.currentModelId = modelOpt.currentValue;
        }
        const modeOpt = runtime.config.configOptions.find((o) => o.id === "mode" || o.category === "mode");
        if (modeOpt?.currentValue) {
          runtime.config.currentModeId = modeOpt.currentValue;
        }
        host.journal.updateConfig(runtime.threadId, runtime.config);
        host.recordEngineCatalog(runtime.engineId, runtime.config);
        host.appendAndBroadcast(runtime.threadId, runtime.segmentId, "config_update", { ...runtime.config });
      }
      break;
    }
    default:
      break;
  }
}
