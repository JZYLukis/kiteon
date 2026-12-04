import crypto from "node:crypto";
import {
  BackendCapabilitiesSnapshot,
  compactDiffTexts,
  ConfigOption,
  ConfigOptionValue,
  DaemonMessage,
  DiffContent,
  EngineDescriptor,
  EngineSegment,
  EventRecord,
  extractKiteonToolMeta,
  isSubagentToolCall,
  normalizeAgentPath,
  PendingPermission,
  PermissionOption,
  PromptImageAttachment,
  SessionConfigSnapshot,
  SlashCommandInfo,
  synthesizeSubagentSnapshot,
  ThreadEventKind,
  ThreadHistoryPage,
  ThreadSummary,
  toHostOsPath,
  UsageReportSnapshot,
  WorkspaceDirectorySnapshot,
} from "@kiteon/protocol";
import {
  ClientSubscriber,
  createDaemonError,
  DaemonIdentityHost,
  EngineListResult,
  IdentityAndTrustStore,
  IssuedPairingToken,
  KiteonDaemonIdentityHost,
  KiteonSessionBackend,
  PermissionReplyExtra,
  SwitchEngineResult,
  ThreadSyncBatchMessage,
} from "@kiteon/daemon";
import {
  DEFAULT_QWEN_SERVER_URL,
  QwenHealthResponse,
  QwenHttpClient,
  QwenHttpError,
  QwenSessionRecord,
  QwenSseEnvelope,
} from "./qwen-http.js";

export interface QwenBridgeOptions {
  dataDir: string;
  daemonName?: string;
  identityHost?: KiteonDaemonIdentityHost;
  qwenUrl?: string;
  qwenToken?: string;
  allowInsecureRemote?: boolean;
  defaultEngineId?: string;
  requestTimeoutMs?: number;
  sseReconnectBaseMs?: number;
  sseHealthyDurationMs?: number;
}

interface PendingUserChunk {
  text: string;
  messageId?: string;
  ts: number;
  emitLive: boolean;
  timer?: NodeJS.Timeout;
}

interface QwenThreadState {
  summary: ThreadSummary;
  syncEpoch: string;
  loaded: boolean;
  loadingPromise?: Promise<void>;
  segments: EngineSegment[];
  events: EventRecord[];
  eventByteSizes: number[];
  retainedBytes: number;
  evictedUpToSeq: number;
  subscribers: Set<ClientSubscriber>;
  pendingPermissions: Map<string, PendingPermission>;
  selectedModelId?: string;
  selectedModeId: string;
  availableCommands: SlashCommandInfo[];
  configOptions: ConfigOption[];
  contextUsed?: number;
  contextSize?: number;
  activeTurnCompleted: boolean;
  lastEventId?: string;
  seenUpstreamEventIds: Set<string>;
  hydratingSseBuffer?: Array<{ env: QwenSseEnvelope; sseId?: string }>;
  pendingUserChunk?: PendingUserChunk;
  sseHandle: { stop: () => void } | null;
  sseConnected: boolean;
  lastSseDisconnectReason?: string;
}

const MAX_RETAINED_EVENTS_PER_THREAD = 8_000;
const MAX_RETAINED_BYTES_PER_THREAD = 16 * 1024 * 1024;
const MAX_INITIAL_SYNC_BATCH_EVENTS = 400;
const MAX_HISTORY_PAGE_EVENTS = 400;
const MAX_SEEN_EVENT_IDS = 10_000;
const MAX_HYDRATING_SSE_BUFFER = 4000;
const USER_CHUNK_COALESCE_MS = 25;
const MAX_TOOL_OUTPUT_CHARS = 65_536;
const MAX_SYNC_BATCH_BYTES = 2 * 1024 * 1024;
const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const QWEN_ENGINE_ID = "qwen";

function clipTextBounded(value: string, maxChars: number): string {
  if (value.length <= maxChars) return value;
  return `${value.slice(0, maxChars)}\n... [truncated]`;
}

function compactOversizedEvent(ev: EventRecord, maxBytes: number): EventRecord {
  const payload: Record<string, unknown> = { ...ev.payload, truncated: true };
  if (typeof payload.text === "string") payload.text = clipTextBounded(payload.text, 4096);
  if (typeof payload.rawOutput === "string") payload.rawOutput = clipTextBounded(payload.rawOutput, 4096);
  if ("rawInput" in payload) payload.rawInput = { truncated: true };
  if ("content" in payload) delete payload.content;
  if (Array.isArray(payload.diffs)) {
    payload.diffs = payload.diffs.slice(0, 2).map((d) =>
      d && typeof d === "object"
        ? {
            path: typeof (d as Record<string, unknown>).path === "string" ? (d as Record<string, unknown>).path : "",
            ...(typeof (d as Record<string, unknown>).oldText === "string"
              ? { oldText: clipTextBounded((d as Record<string, unknown>).oldText as string, 2048) }
              : {}),
            newText:
              typeof (d as Record<string, unknown>).newText === "string"
                ? clipTextBounded((d as Record<string, unknown>).newText as string, 2048)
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
      ...(typeof ev.payload.title === "string" ? { title: clipTextBounded(ev.payload.title, 256) } : {}),
      ...(typeof ev.payload.status === "string" ? { status: ev.payload.status } : {}),
      ...(typeof ev.payload.text === "string" ? { text: clipTextBounded(ev.payload.text, 1024) } : {}),
    },
  };
}

function boundTailEvents(events: EventRecord[], maxBytes: number): EventRecord[] {
  let byteBudget = 0;
  const boundedRev: EventRecord[] = [];
  for (let i = events.length - 1; i >= 0; i -= 1) {
    let ev = events[i]!;
    let evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8");
    if (evBytes > maxBytes) {
      ev = compactOversizedEvent(ev, Math.max(2048, maxBytes));
      evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8");
    }
    if (boundedRev.length > 0 && byteBudget + evBytes > maxBytes) {
      break;
    }
    byteBudget += evBytes;
    boundedRev.push(ev);
  }
  return boundedRev.reverse();
}

const DEFAULT_PERMISSION_OPTIONS: PermissionOption[] = [
  { optionId: "allow_once", name: "Allow once", kind: "allow_once" },
  { optionId: "allow_always", name: "Always allow", kind: "allow_always" },
  { optionId: "reject_once", name: "Reject", kind: "reject_once" },
];

const DEFAULT_MODE_OPTIONS: ConfigOptionValue[] = [
  { value: "default", name: "Default" },
  { value: "plan", name: "Plan" },
  { value: "auto-edit", name: "Auto Edit" },
];

function asRecord(val: unknown): Record<string, unknown> | null {
  return val && typeof val === "object" && !Array.isArray(val) ? (val as Record<string, unknown>) : null;
}

function asString(val: unknown): string | undefined {
  return typeof val === "string" && val.trim().length > 0 ? val.trim() : undefined;
}

function asNumber(val: unknown): number | undefined {
  return typeof val === "number" && Number.isFinite(val) ? val : undefined;
}

function parseTimestamp(val: unknown, fallback: number): number {
  if (typeof val === "number" && Number.isFinite(val) && val > 0) {
    return val < 10_000_000_000 ? Math.round(val * 1000) : Math.round(val);
  }
  if (typeof val === "string" && val.trim().length > 0) {
    const parsed = Date.parse(val);
    if (Number.isFinite(parsed) && parsed > 0) return parsed;
  }
  return fallback;
}

function extractDiffsFromAcpContent(content: unknown): DiffContent[] {
  if (!Array.isArray(content)) return [];
  const diffs: DiffContent[] = [];
  for (const item of content) {
    const rec = asRecord(item);
    if (!rec) continue;
    if (rec.type === "diff") {
      const p = asString(rec.path);
      if (!p) continue;
      const oldText = typeof rec.oldText === "string" ? rec.oldText : undefined;
      const newText = typeof rec.newText === "string" ? rec.newText : "";
      const compacted = compactDiffTexts(oldText, newText);
      diffs.push({
        path: normalizeAgentPath(p),
        ...(compacted.oldText !== undefined ? { oldText: compacted.oldText } : {}),
        newText: compacted.newText,
      });
    }
  }
  return diffs;
}

function extractLocationsFromAcp(rawLocations: unknown): string[] {
  if (!Array.isArray(rawLocations)) return [];
  const out: string[] = [];
  for (const loc of rawLocations) {
    if (typeof loc === "string" && loc.trim().length > 0) {
      out.push(normalizeAgentPath(loc.trim()));
      continue;
    }
    const rec = asRecord(loc);
    const p = asString(rec?.path) ?? asString(rec?.uri);
    if (p) {
      out.push(normalizeAgentPath(p));
    }
  }
  return out;
}

function boundToolOutput(val: unknown): unknown {
  if (val === undefined || val === null) return undefined;
  if (typeof val === "string") {
    return val.length > MAX_TOOL_OUTPUT_CHARS ? `${val.slice(0, MAX_TOOL_OUTPUT_CHARS)}…` : val;
  }
  try {
    const json = JSON.stringify(val);
    if (json.length <= MAX_TOOL_OUTPUT_CHARS) return val;
    return `${json.slice(0, MAX_TOOL_OUTPUT_CHARS)}…`;
  } catch {
    return undefined;
  }
}

function sanitizeConfigOptions(raw: unknown): ConfigOption[] {
  if (!Array.isArray(raw)) return [];
  const out: ConfigOption[] = [];
  for (const item of raw) {
    const rec = asRecord(item);
    if (!rec) continue;
    const id = asString(rec.id);
    const currentValue = asString(rec.currentValue);
    if (!id || !currentValue || !Array.isArray(rec.options)) continue;
    const opts: ConfigOptionValue[] = [];
    for (const opt of rec.options) {
      const oRec = asRecord(opt);
      const value = asString(oRec?.value);
      if (!value) continue;
      opts.push({
        value,
        name: asString(oRec?.name) ?? value,
        ...(asString(oRec?.description) ? { description: asString(oRec?.description) } : {}),
      });
    }
    if (opts.length === 0) continue;
    out.push({
      id,
      name: asString(rec.name) ?? id,
      ...(asString(rec.category) ? { category: asString(rec.category) } : {}),
      ...(asString(rec.description) ? { description: asString(rec.description) } : {}),
      currentValue,
      options: opts,
    });
  }
  return out;
}

function sanitizeUpstreamEventId(raw: unknown): string | undefined {
  if (typeof raw !== "string" && typeof raw !== "number") return undefined;
  const str = String(raw).trim();
  if (!str || str.length > 256 || CONTROL_CHARS_RE.test(str)) return undefined;
  return str;
}

function mapPermissionOptions(raw: unknown): PermissionOption[] {
  if (!Array.isArray(raw) || raw.length === 0) return DEFAULT_PERMISSION_OPTIONS;
  const out: PermissionOption[] = [];
  for (const item of raw) {
    const rec = asRecord(item);
    if (!rec) continue;
    const optionId = asString(rec.optionId) ?? asString(rec.id);
    if (!optionId) continue;
    const name = asString(rec.name) ?? asString(rec.label) ?? optionId;
    const rawKind = asString(rec.kind);
    const kind: PermissionOption["kind"] =
      rawKind === "allow_once" ||
      rawKind === "allow_always" ||
      rawKind === "reject_once" ||
      rawKind === "reject_always"
        ? rawKind
        : optionId.includes("always") && optionId.includes("reject")
          ? "reject_always"
          : optionId.includes("reject")
            ? "reject_once"
            : optionId.includes("always")
              ? "allow_always"
              : "allow_once";
    out.push({ optionId, name, kind });
  }
  return out.length > 0 ? out : DEFAULT_PERMISSION_OPTIONS;
}

/**
 * Zero-core-coupling Live Desktop Continuity bridge for Alibaba's open-source
 * Qwen Code Server (`qwen serve`, Apache-2.0, default `http://127.0.0.1:4170`).
 *
 * Bridges Qwen Code's official HTTP REST + per-session SSE EventBus (`Last-Event-ID`)
 * and `MultiClientPermissionMediator` onto Kiteon's `KiteonSessionBackend` contract
 * so Qwen Code's desktop Web Shell UI and Kiteon Mobile share the exact same live
 * sessions and bidirectional permission prompts over `kiteon-e2ee-v1`.
 */
export class QwenBridgeBackend implements KiteonSessionBackend {
  readonly identityHost: KiteonDaemonIdentityHost;
  private readonly httpClient: QwenHttpClient;
  private readonly processEpoch: string;
  private readonly connections = new Set<ClientSubscriber>();
  private readonly threads = new Map<string, QwenThreadState>();
  private engines: EngineDescriptor[] = [];
  private defaultEngineId = QWEN_ENGINE_ID;
  private defaultWorkspaceCwd = "/workspace";
  private serverVersion?: string;
  private started = false;
  private shuttingDown = false;

  constructor(options: QwenBridgeOptions) {
    this.identityHost =
      options.identityHost ?? new DaemonIdentityHost(options.dataDir, options.daemonName ?? "Kiteon Host");
    this.processEpoch = `qwen-${crypto.randomBytes(6).toString("hex")}`;
    this.httpClient = new QwenHttpClient({
      baseUrl: options.qwenUrl ?? DEFAULT_QWEN_SERVER_URL,
      token: options.qwenToken,
      allowInsecureRemote: options.allowInsecureRemote,
      timeoutMs: options.requestTimeoutMs,
      sseReconnectBaseMs: options.sseReconnectBaseMs,
      sseHealthyDurationMs: options.sseHealthyDurationMs,
    });
  }

  private applyHealthSnapshot(health: QwenHealthResponse): void {
    this.serverVersion = asString(health.version);
    const firstWorkspace =
      asString(health.workspace) ??
      (Array.isArray(health.workspaces) ? asString(health.workspaces[0]) : undefined);
    if (firstWorkspace) {
      this.defaultWorkspaceCwd = normalizeAgentPath(firstWorkspace);
    }

    const models: ConfigOptionValue[] = [];
    if (Array.isArray(health.models)) {
      for (const m of health.models) {
        if (typeof m === "string" && m.trim()) {
          models.push({ value: m.trim(), name: m.trim() });
        } else {
          const rec = asRecord(m);
          const id = asString(rec?.id);
          if (id) {
            models.push({ value: id, name: asString(rec?.name) ?? id });
          }
        }
      }
    }
    const defaultModelId = asString(health.defaultModel) ?? models[0]?.value;
    this.engines = [
      {
        id: QWEN_ENGINE_ID,
        name: "Qwen Code",
        isDefault: true,
        verificationTier: "contract_verified",
        ...(models.length > 0 ? { models } : {}),
        ...(defaultModelId ? { defaultModelId } : {}),
        modelsUpdatedAt: Date.now(),
      },
    ];
    this.defaultEngineId = QWEN_ENGINE_ID;
  }

  async start(): Promise<void> {
    if (this.started) return;
    const health = await this.httpClient.getHealth();
    if (health.ok === false || health.status === "unhealthy") {
      throw new Error(`Qwen Code server at ${this.httpClient.baseUrl} reported unhealthy`);
    }
    this.applyHealthSnapshot(health);

    await this.refreshSessions();
    this.started = true;
  }

  private assertReady(): void {
    if (this.shuttingDown) {
      throw createDaemonError("BRIDGE_SHUTTING_DOWN", "Qwen bridge is shutting down");
    }
  }

  // ---------------------------------------------------------------------------
  // Identity Host delegation
  // ---------------------------------------------------------------------------

  get identityStore(): IdentityAndTrustStore {
    return this.identityHost.identityStore;
  }

  issuePairingToken(ttlMs?: number): IssuedPairingToken {
    return this.identityHost.issuePairingToken(ttlMs);
  }

  hasValidPairingTokenId(candidateTokenId: string): boolean {
    return this.identityHost.hasValidPairingTokenId(candidateTokenId);
  }

  verifyAndConsumePairingProof(
    candidateTokenId: string,
    transcriptHash: Uint8Array,
    proofBytes: Uint8Array,
  ): boolean {
    return this.identityHost.verifyAndConsumePairingProof(candidateTokenId, transcriptHash, proofBytes);
  }

  // ---------------------------------------------------------------------------
  // Connection lifecycle
  // ---------------------------------------------------------------------------

  registerConnection(sub: ClientSubscriber): void {
    this.connections.add(sub);
  }

  unregisterConnection(sub: ClientSubscriber): void {
    this.connections.delete(sub);
    for (const state of this.threads.values()) {
      if (state.subscribers.delete(sub) && state.subscribers.size === 0 && !state.loadingPromise) {
        state.sseHandle?.stop();
        state.sseHandle = null;
        state.sseConnected = false;
      }
    }
  }

  private broadcastAll(msg: DaemonMessage): void {
    for (const sub of this.connections) {
      try {
        sub.send(msg);
      } catch {
        // ignore closed subscriber
      }
    }
  }

  private emitToThread(state: QwenThreadState, msg: DaemonMessage): void {
    for (const sub of state.subscribers) {
      try {
        sub.send(msg);
      } catch {
        // ignore closed subscriber
      }
    }
  }

  private makeSyncEpoch(threadId: string): string {
    return `${this.processEpoch}:${threadId}`;
  }

  // ---------------------------------------------------------------------------
  // Session & Event Management
  // ---------------------------------------------------------------------------

  private upsertSessionRecord(rec: QwenSessionRecord, broadcast = false): QwenThreadState | null {
    const id = asString(rec.id) ?? asString(rec.sessionId);
    if (!id) return null;
    const now = Date.now();
    const createdAt = parseTimestamp(rec.createdAt, now);
    const updatedAt = parseTimestamp(rec.updatedAt, createdAt);
    const title = asString(rec.displayName) ?? asString(rec.title) ?? "Qwen Code Session";
    const cwd = normalizeAgentPath(asString(rec.cwd) ?? asString(rec.workspace) ?? this.defaultWorkspaceCwd);

    const existing = this.threads.get(id);
    if (existing) {
      const changed =
        existing.summary.title !== title ||
        existing.summary.cwd !== cwd ||
        updatedAt > existing.summary.updatedAt;
      existing.summary = {
        ...existing.summary,
        title,
        cwd,
        updatedAt: Math.max(existing.summary.updatedAt, updatedAt),
      };
      if (asString(rec.model)) existing.selectedModelId = asString(rec.model);
      if (asString(rec.mode)) existing.selectedModeId = asString(rec.mode)!;
      if (broadcast && changed) {
        this.broadcastAll({ type: "thread_updated", thread: { ...existing.summary } });
      }
      return existing;
    }

    const defaultModelId = asString(rec.model) ?? this.engines[0]?.defaultModelId;
    const modeId = asString(rec.mode) ?? "default";
    const initialSegment: EngineSegment = {
      segmentId: "seg_qwen_1",
      engineId: QWEN_ENGINE_ID,
      engineSessionId: id,
      cwd,
      startedAt: createdAt,
      ...(defaultModelId ? { modelId: defaultModelId } : {}),
      modeId,
    };

    const state: QwenThreadState = {
      summary: {
        threadId: id,
        title,
        cwd,
        activeSegmentId: initialSegment.segmentId,
        activeEngineId: QWEN_ENGINE_ID,
        status: rec.status === "running" || rec.status === "busy" ? "running" : "idle",
        latestSeq: 0,
        createdAt,
        updatedAt,
      },
      syncEpoch: this.makeSyncEpoch(id),
      loaded: false,
      segments: [initialSegment],
      events: [],
      eventByteSizes: [],
      retainedBytes: 0,
      evictedUpToSeq: 0,
      subscribers: new Set(),
      pendingPermissions: new Map(),
      selectedModelId: defaultModelId,
      selectedModeId: modeId,
      availableCommands: [],
      configOptions: [],
      activeTurnCompleted: false,
      seenUpstreamEventIds: new Set(),
      sseHandle: null,
      sseConnected: false,
    };
    this.threads.set(id, state);
    if (broadcast) {
      this.broadcastAll({ type: "thread_updated", thread: { ...state.summary } });
    }
    return state;
  }

  private async refreshSessions(options?: { broadcast?: boolean }): Promise<void> {
    const list = await this.httpClient.listSessions();
    const seenIds = new Set<string>();
    for (const rec of list) {
      const state = this.upsertSessionRecord(rec, options?.broadcast === true);
      if (state) seenIds.add(state.summary.threadId);
    }
    for (const existingId of Array.from(this.threads.keys())) {
      if (!seenIds.has(existingId)) {
        const removed = this.threads.get(existingId);
        if (removed) {
          this.clearPendingUserChunk(removed);
          removed.sseHandle?.stop();
          removed.sseHandle = null;
          removed.sseConnected = false;
        }
        this.threads.delete(existingId);
        this.broadcastAll({ type: "thread_deleted", threadId: existingId });
      }
    }
  }

  private clearPendingUserChunk(state: QwenThreadState): void {
    if (state.pendingUserChunk?.timer) {
      clearTimeout(state.pendingUserChunk.timer);
    }
    state.pendingUserChunk = undefined;
  }

  private flushPendingUserChunk(state: QwenThreadState): void {
    const pending = state.pendingUserChunk;
    if (!pending) return;
    if (pending.timer) {
      clearTimeout(pending.timer);
    }
    state.pendingUserChunk = undefined;
    if (!pending.text) return;
    this.appendEvent(state, "user_message", { text: pending.text }, pending.ts, pending.emitLive);
  }

  private appendEvent(
    state: QwenThreadState,
    kind: ThreadEventKind,
    payload: Record<string, unknown>,
    ts = Date.now(),
    emitLive = true,
  ): EventRecord {
    const seq = state.summary.latestSeq + 1;
    const ev: EventRecord = {
      seq,
      ts,
      threadId: state.summary.threadId,
      segmentId: state.summary.activeSegmentId,
      kind,
      payload,
    };
    const evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8");
    state.events.push(ev);
    state.eventByteSizes.push(evBytes);
    state.retainedBytes += evBytes;
    while (
      state.events.length > MAX_RETAINED_EVENTS_PER_THREAD ||
      (state.events.length > 1 && state.retainedBytes > MAX_RETAINED_BYTES_PER_THREAD)
    ) {
      const dropped = state.events.shift()!;
      const droppedBytes = state.eventByteSizes.shift() ?? 0;
      state.retainedBytes = Math.max(0, state.retainedBytes - droppedBytes);
      state.evictedUpToSeq = Math.max(state.evictedUpToSeq, dropped.seq);
    }
    state.summary = {
      ...state.summary,
      latestSeq: seq,
      updatedAt: Math.max(state.summary.updatedAt, ts),
    };
    if (emitLive) {
      this.emitToThread(state, { type: "event", event: ev });
    }
    return ev;
  }

  private setThreadStatus(
    state: QwenThreadState,
    status: ThreadSummary["status"],
    broadcast = true,
  ): void {
    if (state.summary.status === status) return;
    state.summary = {
      ...state.summary,
      status,
      updatedAt: Math.max(state.summary.updatedAt, Date.now()),
    };
    if (broadcast) {
      this.broadcastAll({ type: "thread_updated", thread: { ...state.summary } });
    }
  }

  private failClosedPendingPermissions(
    state: QwenThreadState,
    resolvedByClientId: string,
    emitLive = true,
  ): void {
    for (const permId of Array.from(state.pendingPermissions.keys())) {
      state.pendingPermissions.delete(permId);
      this.appendEvent(
        state,
        "permission_resolved",
        {
          requestId: permId,
          outcome: "cancelled",
          resolvedByClientId,
        },
        Date.now(),
        emitLive,
      );
    }
  }

  private buildConfigSnapshot(state: QwenThreadState): SessionConfigSnapshot {
    const options: ConfigOption[] = state.configOptions.map((o) => ({
      ...o,
      options: o.options.map((v) => ({ ...v })),
    }));
    const hasModeOpt = options.some((o) => o.category === "mode" || o.id === "mode");
    const hasModelOpt = options.some((o) => o.category === "model" || o.id === "model");
    if (!hasModeOpt) {
      options.push({
        id: "mode",
        name: "Mode",
        category: "mode",
        currentValue: state.selectedModeId,
        options: DEFAULT_MODE_OPTIONS,
      });
    }
    if (!hasModelOpt && this.engines[0]?.models && this.engines[0].models.length > 0) {
      options.push({
        id: "model",
        name: "Model",
        category: "model",
        currentValue: state.selectedModelId ?? this.engines[0].models[0]!.value,
        options: this.engines[0].models.map((m) => ({ ...m })),
      });
    }

    return {
      ...(state.selectedModelId ? { currentModelId: state.selectedModelId } : {}),
      currentModeId: state.selectedModeId,
      configOptions: options,
      availableCommands: state.availableCommands.map((c) => ({ ...c })),
      ...(state.contextUsed !== undefined ? { contextUsed: state.contextUsed } : {}),
      ...(state.contextSize !== undefined ? { contextSize: state.contextSize } : {}),
    };
  }

  private ensureSessionStream(state: QwenThreadState): void {
    if (this.shuttingDown || state.sseHandle) return;
    const handle = this.httpClient.connectSessionEventStream(state.summary.threadId, {
      getLastEventId: () => state.lastEventId,
      onEvent: (env, sseId) => this.handleSessionSseEvent(state, env, sseId),
      onConnected: () => {
        state.sseConnected = true;
        state.lastSseDisconnectReason = undefined;
      },
      onDisconnected: (reason) => {
        state.sseConnected = false;
        state.lastSseDisconnectReason = reason;
      },
      onError: (err) => {
        if (state.sseHandle === handle) {
          state.sseHandle = null;
        }
        state.sseConnected = false;
        state.lastSseDisconnectReason = err.message;
        const errCode = (err as { code?: string }).code ?? "SSE_ERROR";
        this.appendEvent(state, "error", { code: errCode, message: err.message });
        if (state.summary.status === "running") {
          this.setThreadStatus(state, "error");
        }
      },
      onSessionMissing: async () => {
        if (state.sseHandle === handle) {
          state.sseHandle = null;
        }
        state.sseConnected = false;
        if (this.shuttingDown) return;
        const sessions = await this.httpClient.listSessions().catch(() => null);
        if (this.shuttingDown || sessions === null) return;
        const stillExists = sessions.some(
          (s) => (asString(s.id) ?? asString(s.sessionId)) === state.summary.threadId,
        );
        if (!stillExists) {
          this.clearPendingUserChunk(state);
          if (this.threads.delete(state.summary.threadId)) {
            this.broadcastAll({ type: "thread_deleted", threadId: state.summary.threadId });
          }
        }
      },
    });
    state.sseHandle = handle;
  }

  private extractLoadItems(loaded: unknown): unknown[] {
    if (Array.isArray(loaded)) return loaded;
    const rec = asRecord(loaded);
    if (!rec) return [];
    if (Array.isArray(rec.events)) return rec.events;
    if (Array.isArray(rec.data)) return rec.data;
    if (Array.isArray(rec.messages)) return rec.messages;
    return [];
  }

  private extractMessageText(rec: Record<string, unknown>): string {
    if (typeof rec.text === "string") return rec.text;
    if (typeof rec.content === "string") return rec.content;
    const contentObj = asRecord(rec.content);
    if (contentObj && typeof contentObj.text === "string") return contentObj.text;
    const parts = Array.isArray(rec.parts)
      ? rec.parts
      : Array.isArray(rec.content)
        ? rec.content
        : null;
    if (parts) {
      const texts: string[] = [];
      for (const p of parts) {
        if (typeof p === "string") {
          texts.push(p);
          continue;
        }
        const pRec = asRecord(p);
        if (pRec && typeof pRec.text === "string") texts.push(pRec.text);
      }
      return texts.join("");
    }
    return "";
  }

  private async ensureLoaded(state: QwenThreadState): Promise<void> {
    if (state.loaded) {
      this.ensureSessionStream(state);
      return;
    }
    if (state.loadingPromise) {
      await state.loadingPromise;
      return;
    }
    const task = (async () => {
      // Buffer live SSE frames arriving while loadSession() is in flight so
      // historical events are always appended in strictly monotonic order first.
      state.hydratingSseBuffer = [];
      this.ensureSessionStream(state);
      try {
        let loaded: unknown;
        try {
          loaded = await this.httpClient.loadSession(state.summary.threadId);
        } catch (err) {
          if (err instanceof QwenHttpError && err.statusCode === 404) {
            const sessions = await this.httpClient.listSessions().catch(() => null);
            const missingOnServer =
              sessions !== null &&
              !sessions.some((s) => (asString(s.id) ?? asString(s.sessionId)) === state.summary.threadId);
            if (missingOnServer) {
              this.clearPendingUserChunk(state);
              state.sseHandle?.stop();
              state.sseHandle = null;
              if (this.threads.delete(state.summary.threadId)) {
                this.broadcastAll({ type: "thread_deleted", threadId: state.summary.threadId });
              }
              throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${state.summary.threadId}`);
            }
            if (sessions === null) {
              throw err;
            }
            loaded = undefined;
          } else {
            throw err;
          }
        }
        const rawItems = this.extractLoadItems(loaded);
        for (const rawEv of rawItems) {
          const evRec = asRecord(rawEv);
          if (!evRec) continue;
          const evId = sanitizeUpstreamEventId(evRec.id);
          const explicitType = asString(evRec.type);
          if (explicitType) {
            const dataObj = asRecord(evRec.data) ?? evRec;
            this.handleSessionSseEvent(
              state,
              { ...(evId ? { id: evId } : {}), type: explicitType, data: dataObj },
              evId,
              false,
            );
            continue;
          }
          const sessionUpdate = asString(evRec.sessionUpdate);
          if (sessionUpdate) {
            this.handleSessionSseEvent(
              state,
              { ...(evId ? { id: evId } : {}), type: "session_update", data: evRec },
              evId,
              false,
            );
            continue;
          }
          const role = asString(evRec.role)?.toLowerCase();
          if (role === "user" || role === "assistant") {
            const msgText = this.extractMessageText(evRec);
            if (msgText) {
              this.handleSessionSseEvent(
                state,
                {
                  ...(evId ? { id: evId } : {}),
                  type: "session_update",
                  data: {
                    sessionUpdate: role === "user" ? "user_message_chunk" : "agent_message_chunk",
                    ...(evId ? { messageId: evId } : {}),
                    content: { type: "text", text: msgText },
                  },
                },
                evId,
                false,
              );
            }
          }
        }
        this.flushPendingUserChunk(state);
        state.loaded = true;
      } catch (err) {
        this.clearPendingUserChunk(state);
        state.hydratingSseBuffer = undefined;
        state.sseHandle?.stop();
        state.sseHandle = null;
        throw err;
      }
      const buffered = state.hydratingSseBuffer ?? [];
      state.hydratingSseBuffer = undefined;
      for (const item of buffered) {
        this.handleSessionSseEvent(state, item.env, item.sseId, true);
      }
      this.flushPendingUserChunk(state);
    })().finally(() => {
      state.loadingPromise = undefined;
    });
    state.loadingPromise = task;
    await task;
  }

  private handleSessionSseEvent(
    state: QwenThreadState,
    env: QwenSseEnvelope,
    sseId?: string,
    emitLive = true,
  ): void {
    if (this.shuttingDown || !this.threads.has(state.summary.threadId)) return;

    // Defer live SSE events while initial loadSession() hydration is in flight
    if (emitLive && state.hydratingSseBuffer !== undefined) {
      if (state.hydratingSseBuffer.length < MAX_HYDRATING_SSE_BUFFER) {
        state.hydratingSseBuffer.push({ env, sseId });
      }
      return;
    }

    // Deduplicate upstream monotonic EventBus IDs across Last-Event-ID replays
    const dedupId = sanitizeUpstreamEventId(sseId) ?? sanitizeUpstreamEventId(env.id);
    if (dedupId) {
      if (state.seenUpstreamEventIds.has(dedupId)) return;
      state.seenUpstreamEventIds.add(dedupId);
      if (state.seenUpstreamEventIds.size > MAX_SEEN_EVENT_IDS) {
        const oldest = state.seenUpstreamEventIds.values().next().value;
        if (oldest !== undefined) state.seenUpstreamEventIds.delete(oldest);
      }
      state.lastEventId = dedupId;
    }

    const data = env.data;
    if (env.type !== "session_update" && env.type !== "session/update") {
      this.flushPendingUserChunk(state);
    }
    switch (env.type) {
      case "session_update":
      case "session/update": {
        this.applyAcpSessionUpdate(state, data, emitLive);
        return;
      }

      case "permission_request": {
        const requestId = asString(data.requestId) ?? asString(data.id);
        if (!requestId || state.pendingPermissions.has(requestId)) return;
        const toolCall = asRecord(data.toolCall);
        const title =
          asString(toolCall?.title) ?? asString(data.title) ?? "Approve tool action";
        const kind = asString(toolCall?.kind) ?? asString(data.kind) ?? "tool";
        const options = mapPermissionOptions(data.options);
        const diffs = extractDiffsFromAcpContent(toolCall?.content);
        const rawInput = asRecord(toolCall?.rawInput) ?? asRecord(data.rawInput) ?? undefined;
        const pending: PendingPermission = {
          requestId,
          threadId: state.summary.threadId,
          segmentId: state.summary.activeSegmentId,
          title,
          kind,
          interactionType: "permission",
          options,
          ...(rawInput ? { rawInput } : {}),
          ...(diffs.length > 0 ? { diffs } : {}),
          createdAt: Date.now(),
        };
        state.pendingPermissions.set(requestId, pending);
        this.appendEvent(
          state,
          "permission_request",
          {
            requestId: pending.requestId,
            threadId: pending.threadId,
            title: pending.title,
            kind: pending.kind,
            interactionType: pending.interactionType,
            options: pending.options,
            ...(pending.rawInput ? { rawInput: pending.rawInput } : {}),
            ...(pending.diffs ? { diffs: pending.diffs } : {}),
          },
          pending.createdAt,
          emitLive,
        );
        this.setThreadStatus(state, "waiting_permission", emitLive);
        return;
      }

      case "permission_resolved": {
        const requestId = asString(data.requestId) ?? asString(data.id);
        if (!requestId) return;
        if (state.pendingPermissions.delete(requestId)) {
          const outcomeObj = asRecord(data.outcome);
          const rawOutcome = asString(outcomeObj?.outcome) ?? asString(data.outcome);
          const optionId = asString(outcomeObj?.optionId) ?? asString(data.optionId);
          this.appendEvent(
            state,
            "permission_resolved",
            {
              requestId,
              outcome: rawOutcome === "cancelled" ? "cancelled" : "selected",
              ...(optionId ? { optionId } : {}),
              resolvedByClientId: asString(env.originatorClientId) ?? "qwen_host",
            },
            Date.now(),
            emitLive,
          );
          if (state.pendingPermissions.size === 0 && state.summary.status === "waiting_permission") {
            this.setThreadStatus(state, "running", emitLive);
          }
        }
        return;
      }

      case "turn_complete":
      case "turn_completed": {
        this.failClosedPendingPermissions(state, "turn_complete", emitLive);
        if (!state.activeTurnCompleted) {
          state.activeTurnCompleted = true;
          const stopReason = asString(data.stopReason) ?? "end_turn";
          this.appendEvent(state, "turn_completed", { stopReason }, Date.now(), emitLive);
        }
        this.setThreadStatus(state, "idle", emitLive);
        return;
      }

      case "turn_error": {
        this.failClosedPendingPermissions(state, "turn_error", emitLive);
        const message = asString(data.message) ?? asString(data.error) ?? "Qwen turn error";
        this.appendEvent(state, "error", { message }, Date.now(), emitLive);
        if (!state.activeTurnCompleted) {
          state.activeTurnCompleted = true;
          this.appendEvent(state, "turn_completed", { stopReason: "error" }, Date.now(), emitLive);
        }
        this.setThreadStatus(state, "error", emitLive);
        return;
      }

      case "session_closed": {
        this.clearPendingUserChunk(state);
        state.sseHandle?.stop();
        state.sseHandle = null;
        if (this.threads.delete(state.summary.threadId)) {
          this.broadcastAll({ type: "thread_deleted", threadId: state.summary.threadId });
        }
        return;
      }

      default:
        return;
    }
  }

  private applyAcpSessionUpdate(
    state: QwenThreadState,
    data: Record<string, unknown>,
    emitLive: boolean,
  ): void {
    const update = asRecord(data.update) ?? data;
    const kind = asString(update.sessionUpdate);
    if (!kind) return;
    if (kind !== "user_message_chunk") {
      this.flushPendingUserChunk(state);
    }

    const extractText = (): string => {
      const content = asRecord(update.content);
      if (content && typeof content.text === "string") return content.text;
      if (typeof update.text === "string") return update.text;
      return "";
    };

    switch (kind) {
      case "agent_message_chunk": {
        const text = extractText();
        if (!text) return;
        state.activeTurnCompleted = false;
        this.appendEvent(state, "message_chunk", { text }, Date.now(), emitLive);
        if (state.summary.status !== "running" && state.pendingPermissions.size === 0) {
          this.setThreadStatus(state, "running", emitLive);
        }
        return;
      }

      case "agent_thought_chunk": {
        const text = extractText();
        if (!text) return;
        state.activeTurnCompleted = false;
        this.appendEvent(state, "thought_chunk", { text }, Date.now(), emitLive);
        if (state.summary.status !== "running" && state.pendingPermissions.size === 0) {
          this.setThreadStatus(state, "running", emitLive);
        }
        return;
      }

      case "user_message_chunk": {
        const text = extractText();
        if (!text) return;
        const messageId = asString(update.messageId) ?? asString(update.messageID);
        const ts = Date.now();
        const existing = state.pendingUserChunk;
        if (
          existing &&
          existing.emitLive === emitLive &&
          (messageId === undefined || existing.messageId === undefined || existing.messageId === messageId)
        ) {
          existing.text += text;
          if (!existing.messageId && messageId) existing.messageId = messageId;
          return;
        }
        this.flushPendingUserChunk(state);
        const next: PendingUserChunk = {
          text,
          ...(messageId ? { messageId } : {}),
          ts,
          emitLive,
        };
        if (emitLive) {
          next.timer = setTimeout(() => {
            if (!this.shuttingDown && this.threads.has(state.summary.threadId)) {
              this.flushPendingUserChunk(state);
            }
          }, USER_CHUNK_COALESCE_MS);
          next.timer.unref?.();
        }
        state.pendingUserChunk = next;
        return;
      }

      case "tool_call":
      case "tool_call_update": {
        const toolCallId = asString(update.toolCallId) ?? `tc_${Date.now()}`;
        const rawTitle = asString(update.title) ?? asString(update.kind) ?? "Tool";
        const rawToolKind = asString(update.kind) ?? "other";
        const rawStatus = asString(update.status) ?? "in_progress";
        const locations = extractLocationsFromAcp(update.locations);
        const diffs = extractDiffsFromAcpContent(update.content);
        const contentItems: Array<Record<string, unknown>> = [];
        const contentTextParts: string[] = [];
        if (Array.isArray(update.content)) {
          for (const c of update.content) {
            const cRec = asRecord(c);
            if (!cRec || cRec.type === "diff") continue;
            const nested = asRecord(cRec.content);
            if (nested && typeof nested.text === "string") {
              contentItems.push({ type: "text", text: nested.text });
              contentTextParts.push(nested.text);
            } else if (typeof cRec.text === "string") {
              contentItems.push({ type: "text", text: cRec.text });
              contentTextParts.push(cRec.text);
            }
          }
        }
        const kiteonMeta = extractKiteonToolMeta(update._meta);
        const effectiveName = asString(update.name) ?? kiteonMeta?.toolName;
        const rawInputObj = asRecord(update.rawInput) ?? undefined;
        const contentJoined = contentTextParts.length > 0 ? contentTextParts.join("\n") : undefined;
        const explicitSubagent = asRecord(update.subagent) ?? kiteonMeta?.subagent;
        const fromKiteonMetaSubagent = !asRecord(update.subagent) && Boolean(kiteonMeta?.subagent);
        const synthesizedSubagent =
          !explicitSubagent &&
          isSubagentToolCall({
            name: effectiveName,
            title: rawTitle,
            kind: rawToolKind,
            rawInput: rawInputObj,
          })
            ? synthesizeSubagentSnapshot({
                name: effectiveName,
                title: rawTitle,
                status: rawStatus,
                rawInput: rawInputObj,
                rawOutput: update.rawOutput ?? contentJoined,
              })
            : undefined;
        const effectiveSubagent = explicitSubagent ?? synthesizedSubagent?.subagent;
        const effectiveTitle = synthesizedSubagent?.title ?? rawTitle;
        const effectiveKind = effectiveSubagent ? "subagent" : rawToolKind;
        const effectiveRawOutput =
          update.rawOutput !== undefined
            ? boundToolOutput(update.rawOutput)
            : fromKiteonMetaSubagent && explicitSubagent
              ? typeof explicitSubagent.result === "string" && explicitSubagent.result.trim().length > 0
                ? boundToolOutput(explicitSubagent.result)
                : undefined
              : synthesizedSubagent?.fromFoldedTranscript
                ? synthesizedSubagent.cleanOutput !== undefined
                  ? boundToolOutput(synthesizedSubagent.cleanOutput)
                  : undefined
                : contentJoined !== undefined
                  ? boundToolOutput(contentJoined)
                  : undefined;
        state.activeTurnCompleted = false;
        this.appendEvent(
          state,
          kind === "tool_call" ? "tool_call" : "tool_call_update",
          {
            toolCallId,
            ...(effectiveName ? { name: effectiveName } : {}),
            title: effectiveTitle,
            kind: effectiveKind,
            status: rawStatus,
            ...(locations.length > 0 ? { locations } : {}),
            ...(rawInputObj ? { rawInput: rawInputObj } : {}),
            ...(effectiveRawOutput !== undefined ? { rawOutput: effectiveRawOutput } : {}),
            ...(contentItems.length > 0 ? { content: contentItems } : {}),
            ...(diffs.length > 0 ? { diffs } : {}),
            ...(effectiveSubagent ? { subagent: effectiveSubagent } : {}),
          },
          Date.now(),
          emitLive,
        );
        return;
      }

      case "available_commands_update": {
        const rawCmds = Array.isArray(update.availableCommands) ? update.availableCommands : [];
        const cmds: SlashCommandInfo[] = [];
        for (const item of rawCmds) {
          const r = asRecord(item);
          const name = asString(r?.name);
          if (name) {
            cmds.push({ name, ...(asString(r?.description) ? { description: asString(r?.description) } : {}) });
          }
        }
        state.availableCommands = cmds;
        this.appendEvent(state, "commands_update", { commands: cmds }, Date.now(), emitLive);
        return;
      }

      case "usage_update": {
        const used = asNumber(update.used);
        const size = asNumber(update.size);
        if (used !== undefined) state.contextUsed = used;
        if (size !== undefined) state.contextSize = size;
        this.appendEvent(
          state,
          "usage_update",
          {
            ...(state.contextUsed !== undefined ? { used: state.contextUsed } : {}),
            ...(state.contextSize !== undefined ? { size: state.contextSize } : {}),
          },
          Date.now(),
          emitLive,
        );
        return;
      }

      case "current_mode_update": {
        const modeId = asString(update.currentModeId) ?? asString(update.modeId);
        if (modeId) {
          state.selectedModeId = modeId;
          for (const opt of state.configOptions) {
            if (opt.category === "mode" || opt.id === "mode") {
              opt.currentValue = modeId;
            }
          }
          const cfg = this.buildConfigSnapshot(state);
          this.appendEvent(state, "config_update", { ...cfg }, Date.now(), emitLive);
        }
        return;
      }

      case "config_option_update": {
        const sanitized = sanitizeConfigOptions(update.configOptions);
        if (sanitized.length > 0) {
          state.configOptions = sanitized;
          const modelOpt = state.configOptions.find((o) => o.category === "model" || o.id === "model");
          if (modelOpt?.currentValue) state.selectedModelId = modelOpt.currentValue;
          const modeOpt = state.configOptions.find((o) => o.category === "mode" || o.id === "mode");
          if (modeOpt?.currentValue) state.selectedModeId = modeOpt.currentValue;
          const cfg = this.buildConfigSnapshot(state);
          this.appendEvent(state, "config_update", { ...cfg }, Date.now(), emitLive);
        }
        return;
      }

      case "session_info_update": {
        const nextTitle = asString(update.title) ?? asString(update.displayName);
        if (nextTitle && nextTitle !== state.summary.title) {
          state.summary = {
            ...state.summary,
            title: nextTitle,
            updatedAt: Date.now(),
          };
          if (emitLive) {
            this.broadcastAll({ type: "thread_updated", thread: { ...state.summary } });
          }
        }
        return;
      }

      default:
        return;
    }
  }

  // ---------------------------------------------------------------------------
  // KiteonSessionBackend RPC Implementations
  // ---------------------------------------------------------------------------

  async listEngines(): Promise<EngineListResult> {
    this.assertReady();
    return {
      engines: this.engines.map((e) => ({ ...e, ...(e.models ? { models: [...e.models] } : {}) })),
      defaultEngineId: this.defaultEngineId,
    };
  }

  async probeEngineModels(): Promise<EngineListResult> {
    this.assertReady();
    const health = await this.httpClient.getHealth();
    if (health.ok === false || health.status === "unhealthy") {
      throw createDaemonError("BACKEND_UNAVAILABLE", `Qwen Code server at ${this.httpClient.baseUrl} reported unhealthy`);
    }
    this.applyHealthSnapshot(health);
    const result = await this.listEngines();
    this.broadcastAll({
      type: "engines_updated",
      engines: result.engines,
      defaultEngineId: result.defaultEngineId,
    });
    return result;
  }

  async listThreads(): Promise<ThreadSummary[]> {
    this.assertReady();
    await this.refreshSessions();
    const list = Array.from(this.threads.values()).map((s) => ({ ...s.summary }));
    list.sort((a, b) => b.updatedAt - a.updatedAt || a.threadId.localeCompare(b.threadId));
    return list;
  }

  async createThread(
    cwdInput: string,
    _engineId?: string,
    title?: string,
    modelId?: string,
  ): Promise<ThreadSummary> {
    this.assertReady();
    const trimmedCwd = cwdInput.trim();
    if (!trimmedCwd) {
      throw createDaemonError("INVALID_CWD", "Workspace directory must not be empty");
    }
    const hostCwd = toHostOsPath(trimmedCwd);
    const cwd = normalizeAgentPath(trimmedCwd);
    const rec = await this.httpClient.createSession({
      cwd: hostCwd,
      title: title?.trim() || undefined,
    });
    const state = this.upsertSessionRecord(rec, false);
    if (!state) {
      throw createDaemonError("UPSTREAM_ERROR", "Qwen server did not return a valid session ID");
    }
    state.loaded = true;
    state.summary = { ...state.summary, cwd: rec.cwd || rec.workspace ? state.summary.cwd : cwd };
    if (modelId?.trim()) {
      const requestedModel = modelId.trim();
      const applied = await this.httpClient.setSessionModel(state.summary.threadId, requestedModel).catch(() => false);
      if (applied) {
        state.selectedModelId = requestedModel;
        const firstSeg = state.segments[0];
        if (firstSeg) firstSeg.modelId = requestedModel;
      }
    }
    this.ensureSessionStream(state);
    this.broadcastAll({ type: "thread_updated", thread: { ...state.summary } });
    return { ...state.summary };
  }

  async renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    this.assertReady();
    const title = titleInput.trim();
    if (!title || title.length > 160) {
      throw createDaemonError("INVALID_THREAD_TITLE", "Thread title must be 1..160 characters");
    }
    const rec = await this.httpClient.renameSession(threadId, title);
    const state = this.upsertSessionRecord({ ...(rec ?? {}), id: threadId, displayName: title }, true);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${threadId}`);
    }
    return { ...state.summary };
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    this.assertReady();
    try {
      await this.httpClient.deleteSession(threadId);
    } catch (err) {
      if (!(err instanceof QwenHttpError && err.statusCode === 404)) {
        throw err;
      }
    }
    const existing = this.threads.get(threadId);
    if (existing) {
      this.clearPendingUserChunk(existing);
      existing.sseHandle?.stop();
      existing.sseHandle = null;
      existing.sseConnected = false;
    }
    this.threads.delete(threadId);
    this.broadcastAll({ type: "thread_deleted", threadId });
    return { deleted: true, threadId };
  }

  listWorkspaces(): WorkspaceDirectorySnapshot {
    return { supported: false, projects: [], workspaces: [] };
  }

  async switchEngine(
    threadId: string,
    targetEngineId: string,
    options?: { modelId?: string },
  ): Promise<SwitchEngineResult> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${threadId}`);
    }
    if (targetEngineId !== QWEN_ENGINE_ID) {
      throw createDaemonError(
        "UNSUPPORTED_IN_BRIDGE",
        `Qwen Code Server bridge binds sessions to Qwen Code; cross-engine handoff to "${targetEngineId}" is not supported inside this bridge.`,
      );
    }
    if (options?.modelId?.trim()) {
      await this.setConfigOption(threadId, "model", options.modelId.trim());
    }
    const seg = state.segments[state.segments.length - 1]!;
    return {
      thread: { ...state.summary },
      segment: { ...seg },
      config: this.buildConfigSnapshot(state),
    };
  }

  async subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
    clientSyncEpoch?: string,
  ): Promise<ThreadSyncBatchMessage> {
    this.assertReady();
    let state = this.threads.get(threadId);
    if (!state) {
      await this.refreshSessions();
      state = this.threads.get(threadId);
    }
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${threadId}`);
    }
    await this.ensureLoaded(state);
    this.flushPendingUserChunk(state);
    state.subscribers.add(sub);

    const evictedGap = afterSeq > 0 && afterSeq < state.evictedUpToSeq;
    const epochMismatch =
      (clientSyncEpoch !== undefined && clientSyncEpoch !== state.syncEpoch) ||
      afterSeq > state.summary.latestSeq ||
      evictedGap;
    const effectiveAfterSeq = epochMismatch ? 0 : Math.max(0, afterSeq);
    const matching = state.events.filter((ev) => ev.seq > effectiveAfterSeq);

    const config = this.buildConfigSnapshot(state);
    const pendingPermissions = Array.from(state.pendingPermissions.values());
    const baseOverheadBytes = Buffer.byteLength(
      JSON.stringify({
        type: "sync_batch",
        threadId,
        thread: state.summary,
        segments: state.segments,
        events: [],
        latestSeq: state.summary.latestSeq,
        pendingPermissions,
        config,
        syncEpoch: state.syncEpoch,
        fullReset: true,
        hasOlder: true,
        historyCursor: String(state.summary.latestSeq),
      }),
      "utf8",
    );
    const eventBudgetBytes = Math.max(64 * 1024, MAX_SYNC_BATCH_BYTES - baseOverheadBytes);
    const windowed =
      effectiveAfterSeq === 0 && matching.length > MAX_INITIAL_SYNC_BATCH_EVENTS
        ? matching.slice(-MAX_INITIAL_SYNC_BATCH_EVENTS)
        : matching;
    const events = boundTailEvents(windowed, eventBudgetBytes);
    const truncatedByWindowOrSize = events.length < matching.length;
    const hasOlder = truncatedByWindowOrSize && events.length > 0;
    const fullReset = epochMismatch || (effectiveAfterSeq > 0 && truncatedByWindowOrSize);

    return {
      type: "sync_batch",
      threadId,
      thread: { ...state.summary },
      segments: state.segments.map((s) => ({ ...s })),
      events,
      latestSeq: state.summary.latestSeq,
      pendingPermissions,
      config,
      syncEpoch: state.syncEpoch,
      ...(fullReset ? { fullReset: true } : {}),
      ...(hasOlder ? { hasOlder: true, historyCursor: String(events[0]!.seq) } : { hasOlder: false }),
    };
  }

  getThreadHistory(
    threadId: string,
    historyCursor: string,
    clientSyncEpoch?: string,
  ): ThreadHistoryPage {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${threadId}`);
    }
    if (clientSyncEpoch !== undefined && clientSyncEpoch !== state.syncEpoch) {
      throw createDaemonError("SYNC_EPOCH_CHANGED", "Timeline changed while reading older history");
    }
    const beforeSeq = Number(historyCursor);
    if (!Number.isSafeInteger(beforeSeq) || beforeSeq <= 0 || historyCursor !== String(beforeSeq)) {
      throw createDaemonError("INVALID_HISTORY_CURSOR", "Invalid Qwen history cursor");
    }
    const olderMatching = state.events.filter((ev) => ev.seq < beforeSeq);
    const windowed =
      olderMatching.length > MAX_HISTORY_PAGE_EVENTS
        ? olderMatching.slice(-MAX_HISTORY_PAGE_EVENTS)
        : olderMatching;
    const overheadBytes = Buffer.byteLength(
      JSON.stringify({
        threadId,
        events: [],
        hasOlder: true,
        nextCursor: String(beforeSeq),
        syncEpoch: state.syncEpoch,
      }),
      "utf8",
    );
    const eventBudgetBytes = Math.max(64 * 1024, MAX_SYNC_BATCH_BYTES - overheadBytes);
    const events = boundTailEvents(windowed, eventBudgetBytes);
    const hasOlder = events.length < olderMatching.length;
    return {
      threadId,
      events,
      hasOlder,
      ...(hasOlder && events.length > 0 ? { nextCursor: String(events[0]!.seq) } : {}),
      syncEpoch: state.syncEpoch,
    };
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    const state = this.threads.get(threadId);
    if (!state) return;
    state.subscribers.delete(sub);
    if (state.subscribers.size === 0 && !state.loadingPromise) {
      state.sseHandle?.stop();
      state.sseHandle = null;
      state.sseConnected = false;
    }
  }

  async sendPrompt(
    threadId: string,
    text: string,
    _clientMessageId?: string,
    attachments?: PromptImageAttachment[],
  ): Promise<{ accepted: true }> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${threadId}`);
    }
    const promptBlocks: Array<Record<string, unknown>> = [];
    if (text.trim().length > 0) {
      promptBlocks.push({ type: "text", text });
    }
    for (const att of attachments ?? []) {
      promptBlocks.push({
        type: "image",
        mimeType: att.mimeType,
        data: att.data,
      });
    }
    if (promptBlocks.length === 0) {
      throw createDaemonError("INVALID_MESSAGE", "Prompt must contain text or at least one image attachment");
    }

    await this.ensureLoaded(state);
    const prevStatus = state.summary.status;
    state.activeTurnCompleted = false;
    this.setThreadStatus(state, "running");
    try {
      await this.httpClient.sendPrompt(threadId, {
        prompt: promptBlocks,
        ...(text.trim().length > 0 ? { text } : {}),
      });
    } catch (err) {
      if (state.summary.status === "running" && state.pendingPermissions.size === 0) {
        this.setThreadStatus(state, prevStatus);
      }
      throw err;
    }

    return { accepted: true };
  }

  async cancelTurn(threadId: string): Promise<{ cancelled: boolean }> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${threadId}`);
    }
    const cancelled = await this.httpClient.cancelSession(threadId);
    if (cancelled) {
      this.failClosedPendingPermissions(state, "cancel_turn");
      if (!state.activeTurnCompleted && state.summary.status !== "idle") {
        state.activeTurnCompleted = true;
        this.appendEvent(state, "turn_completed", { stopReason: "cancelled" });
      }
      this.setThreadStatus(state, "idle");
    }
    return { cancelled };
  }

  async replyPermission(
    threadId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    resolvedByClientId: string,
    _extra?: PermissionReplyExtra,
  ): Promise<{ resolved: true }> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${threadId}`);
    }
    const pending = state.pendingPermissions.get(requestId);
    if (outcome === "selected") {
      const allowedIds = new Set(
        (pending?.options ?? DEFAULT_PERMISSION_OPTIONS).map((o) => o.optionId),
      );
      if (!optionId || !allowedIds.has(optionId)) {
        throw createDaemonError(
          "INVALID_OPTION",
          `Unknown permission optionId "${optionId ?? ""}" for Qwen permission reply`,
        );
      }
    }

    try {
      await this.httpClient.replyPermission(threadId, requestId, outcome, optionId);
    } catch (err) {
      if ((err as { code?: string })?.code === "PERMISSION_STALE") {
        if (state.pendingPermissions.delete(requestId)) {
          this.appendEvent(state, "permission_resolved", {
            requestId,
            outcome: "cancelled",
            resolvedByClientId: "qwen_host_stale",
          });
          if (state.pendingPermissions.size === 0 && state.summary.status === "waiting_permission") {
            this.setThreadStatus(state, state.activeTurnCompleted ? "idle" : "running");
          }
        }
      }
      throw err;
    }

    if (state.pendingPermissions.delete(requestId)) {
      this.appendEvent(state, "permission_resolved", {
        requestId,
        outcome,
        ...(optionId ? { optionId } : {}),
        resolvedByClientId,
      });
      if (state.pendingPermissions.size === 0 && state.summary.status === "waiting_permission") {
        this.setThreadStatus(state, state.activeTurnCompleted ? "idle" : "running");
      }
    }
    return { resolved: true };
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${threadId}`);
    }
    const cleaned = modeId.trim() || "default";
    const applied = await this.httpClient.setSessionMode(threadId, cleaned);
    if (!applied) {
      throw createDaemonError(
        "UNSUPPORTED_IN_BRIDGE",
        "Qwen Code server does not expose POST /session/:id/mode for mode switching.",
      );
    }
    state.selectedModeId = cleaned;
    for (const opt of state.configOptions) {
      if (opt.category === "mode" || opt.id === "mode") {
        opt.currentValue = cleaned;
      }
    }
    const activeSeg = state.segments[state.segments.length - 1];
    if (activeSeg) activeSeg.modeId = cleaned;
    const cfg = this.buildConfigSnapshot(state);
    this.appendEvent(state, "config_update", { ...cfg });
    return cfg;
  }

  async setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown Qwen session: ${threadId}`);
    }
    if (configId === "mode") {
      return this.setMode(threadId, value);
    }
    if (configId !== "model") {
      throw createDaemonError("INVALID_CONFIG_OPTION", `Unknown config option "${configId}" in Qwen bridge`);
    }
    {
      const cleaned = value.trim();
      if (cleaned) {
        const applied = await this.httpClient.setSessionModel(threadId, cleaned);
        if (!applied) {
          throw createDaemonError(
            "UNSUPPORTED_IN_BRIDGE",
            "Qwen Code server does not expose POST /session/:id/model for model switching.",
          );
        }
        state.selectedModelId = cleaned;
        for (const opt of state.configOptions) {
          if (opt.category === "model" || opt.id === "model") {
            opt.currentValue = cleaned;
          }
        }
        const activeSeg = state.segments[state.segments.length - 1];
        if (activeSeg) activeSeg.modelId = cleaned;
      }
    }
    const cfg = this.buildConfigSnapshot(state);
    this.appendEvent(state, "config_update", { ...cfg });
    return cfg;
  }

  getUsage(): UsageReportSnapshot {
    const byEngine = Object.create(null) as Record<string, number>;
    let activeThreads = 0;
    for (const state of this.threads.values()) {
      if (state.summary.status === "running" || state.summary.status === "waiting_permission") {
        activeThreads += 1;
      }
      byEngine[QWEN_ENGINE_ID] = (byEngine[QWEN_ENGINE_ID] ?? 0) + 1;
    }
    return {
      fetchedAt: Date.now(),
      source: "qwen",
      providers: [],
      localSummary: {
        activeThreads,
        totalThreads: this.threads.size,
        byEngine: { ...byEngine },
      },
    };
  }

  getCapabilities(): BackendCapabilitiesSnapshot {
    const versionSuffix = this.serverVersion ? ` (v${this.serverVersion})` : "";
    return {
      schemaVersion: 1,
      backendId: "qwen",
      displayName: "Qwen Code Server Bridge",
      continuityMode: "live_desktop",
      protocolSummary: `Official Apache-2.0 Qwen Code HTTP/SSE Daemon (qwen serve${versionSuffix})`,
      deleteSemantics: "delete",
      verificationTier: "contract_verified",
      capabilities: {
        compliantAccess: { level: "native" },
        sessionCrud: { level: "native" },
        turnStreaming: { level: "native" },
        losslessSync: {
          level: "emulated",
          reason: "Uses Qwen EventBus Last-Event-ID replay + process-lifetime seq/syncEpoch.",
        },
        liveDesktopContinuity: {
          level: "native",
          reason: "Shares live sessions and multi-client permission prompts with Qwen Code Web Shell UI.",
        },
        processTransparency: { level: "native" },
        structuredDiff: { level: "native" },
        permissionApproval: { level: "native" },
        runtimeControls: { level: "native" },
        imageAttachments: {
          level: "native",
          reason: "Forwards standard ACP image blocks in POST /session/:id/prompt (subject to active model).",
        },
        historyPagination: {
          level: "unsupported",
          reason: "Qwen serve replays its bounded session EventBus ring buffer on load/subscribe.",
        },
        commandsAndContext: { level: "native" },
        workspaceHierarchy: {
          level: "unsupported",
          reason: "Sessions are organized cleanly by workspace path (cwd) in Task Home.",
        },
        crossEngineHandoff: {
          level: "partial",
          reason: "Supports model switching inside Qwen Code; cross-provider handoff requires Native ACP.",
        },
        providerUsage: {
          level: "partial",
          reason: "Shows local bridge activity summary; Qwen serve exposes no upstream subscription quota RPC.",
        },
      },
    };
  }

  async shutdown(): Promise<void> {
    if (this.shuttingDown) return;
    this.shuttingDown = true;
    for (const state of this.threads.values()) {
      this.clearPendingUserChunk(state);
      state.sseHandle?.stop();
      state.sseHandle = null;
      state.sseConnected = false;
      state.subscribers.clear();
    }
    this.httpClient.abortAll();
    this.connections.clear();
    this.threads.clear();
  }
}

export async function createQwenBridgeBackend(options: QwenBridgeOptions): Promise<QwenBridgeBackend> {
  const backend = new QwenBridgeBackend(options);
  await backend.start();
  return backend;
}
