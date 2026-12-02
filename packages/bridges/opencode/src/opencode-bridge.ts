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
  normalizeAgentPath,
  PendingPermission,
  PermissionOption,
  PromptImageAttachment,
  SessionConfigSnapshot,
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
  DEFAULT_OPENCODE_URL,
  OpenCodeHttpClient,
  OpenCodeMessageEntry,
  OpenCodeMessagePart,
  OpenCodeProviderInfo,
  OpenCodeSessionRecord,
  OpenCodeSseEvent,
} from "./opencode-http.js";

export interface OpenCodeBridgeOptions {
  dataDir: string;
  daemonName?: string;
  identityHost?: KiteonDaemonIdentityHost;
  opencodeUrl?: string;
  opencodeUsername?: string;
  opencodePassword?: string;
  allowInsecureRemote?: boolean;
  defaultEngineId?: string;
  requestTimeoutMs?: number;
}

interface BridgedThreadState {
  summary: ThreadSummary;
  syncEpoch: string;
  hydrated: boolean;
  hydratingPromise?: Promise<void>;
  hydratingSseBuffer: OpenCodeSseEvent[];
  segments: EngineSegment[];
  segmentCounter: number;
  events: EventRecord[];
  evictedUpToSeq: number;
  subscribers: Set<ClientSubscriber>;
  pendingPermissions: Map<string, PendingPermission>;
  selectedProviderId?: string;
  selectedModelId?: string;
  selectedModeId: string;
  hasLocalModelOverride: boolean;
  contextUsed?: number;
  contextSize?: number;
  // Turn & deduplication state for live SSE streaming vs snapshot hydration
  lastAssistantMessageId?: string;
  activeTurnCompleted: boolean;
  seenUserMessageIds: Set<string>;
  seenCompletedAssistantIds: Set<string>;
  emittedPartLength: Map<string, number>;
  seenToolCallIds: Set<string>;
  lastToolSignature: Map<string, string>;
  messageRoleById: Map<string, string>;
}

const MAX_CACHED_EVENTS_PER_THREAD = 800;
const MAX_SYNC_BATCH_BYTES = 2 * 1024 * 1024;

const DEFAULT_PERMISSION_OPTIONS: PermissionOption[] = [
  { optionId: "allow_once", name: "Allow once", kind: "allow_once" },
  { optionId: "allow_always", name: "Always allow", kind: "allow_always" },
  { optionId: "reject_once", name: "Reject", kind: "reject_once" },
];

const ALLOWED_PERMISSION_OPTION_IDS = new Set([
  "allow_once",
  "allow_always",
  "reject_once",
  "reject_always",
]);

const DEFAULT_MODE_OPTIONS: ConfigOptionValue[] = [
  { value: "build", name: "Build" },
  { value: "plan", name: "Plan" },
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

function normalizeTimestampMs(val: unknown, fallback: number): number {
  const n = asNumber(val);
  if (n === undefined || n <= 0) return fallback;
  // Handle seconds vs milliseconds defensively
  return n < 10_000_000_000 ? Math.round(n * 1000) : Math.round(n);
}

function extractDiffsFromPart(part: OpenCodeMessagePart): DiffContent[] {
  const out: DiffContent[] = [];
  const pushPair = (rawPath: unknown, oldRaw: unknown, newRaw: unknown) => {
    const p = asString(rawPath);
    if (!p) return;
    if (typeof newRaw !== "string" && typeof oldRaw !== "string") return;
    const oldText = typeof oldRaw === "string" ? oldRaw : undefined;
    const newText = typeof newRaw === "string" ? newRaw : "";
    const compacted = compactDiffTexts(oldText, newText);
    out.push({
      path: normalizeAgentPath(p),
      ...(compacted.oldText !== undefined ? { oldText: compacted.oldText } : {}),
      newText: compacted.newText,
    });
  };

  if (Array.isArray(part.files)) {
    for (const f of part.files) {
      pushPair(f.path ?? f.file, f.oldText ?? f.before, f.newText ?? f.after);
    }
  }
  const meta = asRecord(part.state?.metadata);
  if (meta) {
    const fd = asRecord(meta.filediff);
    if (fd) {
      pushPair(fd.file ?? fd.path, fd.before ?? fd.oldText, fd.after ?? fd.newText);
    }
    const diffs = meta.diffs;
    if (Array.isArray(diffs)) {
      for (const item of diffs) {
        const d = asRecord(item);
        if (d) pushPair(d.path ?? d.file, d.oldText ?? d.before, d.newText ?? d.after);
      }
    }
  }
  return out;
}

function mapToolStatus(rawStatus: string | undefined): "pending" | "in_progress" | "completed" | "failed" {
  switch ((rawStatus ?? "").toLowerCase()) {
    case "pending":
      return "pending";
    case "running":
    case "in_progress":
      return "in_progress";
    case "error":
    case "failed":
      return "failed";
    default:
      return "completed";
  }
}

/**
 * Standalone, zero-core-coupling Live Desktop Continuity bridge for OpenCode Server (`opencode serve`).
 * Implements `KiteonSessionBackend` over OpenCode's official MIT-licensed HTTP REST + SSE API.
 */
export class OpenCodeBridgeBackend implements KiteonSessionBackend {
  private readonly identityHost: KiteonDaemonIdentityHost;
  private readonly httpClient: OpenCodeHttpClient;
  private readonly bootId: string = crypto.randomBytes(6).toString("hex");
  private readonly requestedDefaultEngineId?: string;

  private readonly connections = new Set<ClientSubscriber>();
  private readonly threads = new Map<string, BridgedThreadState>();
  private engines: EngineDescriptor[] = [];
  private defaultEngineId = "opencode";
  private modelLimitByKey = new Map<string, number>();
  private serverVersion?: string;
  private sseHandle: { stop: () => void } | null = null;
  private started = false;
  private shuttingDown = false;

  constructor(options: OpenCodeBridgeOptions) {
    this.identityHost =
      options.identityHost ?? new DaemonIdentityHost(options.dataDir, options.daemonName ?? "Kiteon Host");
    this.requestedDefaultEngineId = options.defaultEngineId?.trim() || undefined;
    this.httpClient = new OpenCodeHttpClient({
      baseUrl: options.opencodeUrl ?? DEFAULT_OPENCODE_URL,
      username: options.opencodeUsername,
      password: options.opencodePassword,
      allowInsecureRemote: options.allowInsecureRemote,
      timeoutMs: options.requestTimeoutMs,
    });
  }

  async start(): Promise<void> {
    if (this.started) return;
    const health = await this.httpClient.getHealth();
    if (!health.healthy) {
      throw new Error(`OpenCode server at ${this.httpClient.baseUrl} reported unhealthy`);
    }
    this.serverVersion = health.version;

    await Promise.all([this.refreshProviders(), this.refreshSessions()]);

    if (this.shuttingDown) return;
    this.sseHandle = this.httpClient.connectEventStream({
      onEvent: (ev) => this.handleSseEvent(ev),
      onConnected: (reconnected) => {
        if (reconnected && !this.shuttingDown) {
          void this.refreshProviders().catch(() => undefined);
          void this.refreshSessions({ broadcast: true })
            .then(() => this.resyncHydratedThreadsAfterReconnect())
            .catch(() => undefined);
        }
      },
    });
    this.started = true;
  }

  private assertReady(): void {
    if (this.shuttingDown) {
      throw createDaemonError("BRIDGE_SHUTTING_DOWN", "OpenCode bridge is shutting down");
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
      state.subscribers.delete(sub);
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

  private emitToThread(state: BridgedThreadState, msg: DaemonMessage): void {
    for (const sub of state.subscribers) {
      try {
        sub.send(msg);
      } catch {
        // ignore closed subscriber
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Providers & Sessions Synchronization
  // ---------------------------------------------------------------------------

  private parseProviders(providers: OpenCodeProviderInfo[], defaults?: Record<string, string>): EngineListResult {
    this.modelLimitByKey.clear();
    const out: EngineDescriptor[] = [];
    for (const prov of providers) {
      const pid = asString(prov.id);
      if (!pid) continue;
      const pname = asString(prov.name) ?? pid;
      const modelsList: ConfigOptionValue[] = [];
      const rawModels = prov.models;
      const modelEntries: Array<[string, { name?: string; limit?: { context?: number } }]> = Array.isArray(rawModels)
        ? rawModels.filter((m) => Boolean(m?.id)).map((m) => [m.id, m])
        : rawModels && typeof rawModels === "object"
          ? Object.entries(rawModels)
          : [];

      for (const [mid, mInfo] of modelEntries) {
        if (!mid) continue;
        const compositeValue = `${pid}/${mid}`;
        modelsList.push({
          value: compositeValue,
          name: asString(mInfo?.name) ?? mid,
        });
        const ctxLimit = asNumber(mInfo?.limit?.context);
        if (ctxLimit && ctxLimit > 0) {
          this.modelLimitByKey.set(compositeValue, ctxLimit);
          this.modelLimitByKey.set(mid, ctxLimit);
        }
      }

      const defaultModelRaw = defaults?.[pid];
      const defaultModelId = defaultModelRaw
        ? defaultModelRaw.includes("/")
          ? defaultModelRaw
          : `${pid}/${defaultModelRaw}`
        : modelsList[0]?.value;

      out.push({
        id: pid,
        name: pname,
        models: modelsList,
        ...(defaultModelId ? { defaultModelId } : {}),
        modelsUpdatedAt: Date.now(),
        verificationTier: "contract_verified",
      });
    }

    if (out.length === 0) {
      out.push({
        id: "opencode",
        name: "OpenCode",
        isDefault: true,
        models: [],
        verificationTier: "contract_verified",
      });
    }

    const reqDef = this.requestedDefaultEngineId;
    const defId =
      reqDef && out.some((e) => e.id === reqDef) ? reqDef : out[0]!.id;
    for (const eng of out) {
      eng.isDefault = eng.id === defId;
    }
    return { engines: out, defaultEngineId: defId };
  }

  private async refreshProviders(options?: { broadcast?: boolean }): Promise<EngineListResult> {
    try {
      const resp = await this.httpClient.listProviders();
      const catalog = this.parseProviders(resp.providers, resp.default);
      this.engines = catalog.engines;
      this.defaultEngineId = catalog.defaultEngineId;
    } catch {
      if (this.engines.length === 0) {
        this.engines = [
          {
            id: "opencode",
            name: "OpenCode",
            isDefault: true,
            models: [],
            verificationTier: "contract_verified",
          },
        ];
        this.defaultEngineId = "opencode";
      }
    }
    if (options?.broadcast) {
      this.broadcastAll({
        type: "engines_updated",
        engines: this.engines,
        defaultEngineId: this.defaultEngineId,
      });
    }
    return { engines: this.engines, defaultEngineId: this.defaultEngineId };
  }

  private makeSyncEpoch(threadId: string): string {
    return `opencode:${this.identityHost.identityStore.daemonId}:${this.bootId}:${threadId}`;
  }

  private upsertSessionRecord(rec: OpenCodeSessionRecord, broadcast = false): BridgedThreadState {
    const now = Date.now();
    const id = rec.id;
    const existing = this.threads.get(id);
    const createdAt = normalizeTimestampMs(rec.time?.created, existing?.summary.createdAt ?? now);
    const updatedAt = normalizeTimestampMs(rec.time?.updated, existing?.summary.updatedAt ?? createdAt);
    const cwd = rec.directory ? normalizeAgentPath(rec.directory) : existing?.summary.cwd ?? ".";
    const title = asString(rec.title) ?? existing?.summary.title ?? `OpenCode ${id.slice(0, 8)}`;

    if (existing) {
      const changed =
        existing.summary.title !== title ||
        existing.summary.cwd !== cwd ||
        existing.summary.updatedAt !== updatedAt;
      existing.summary = {
        ...existing.summary,
        title,
        cwd,
        updatedAt,
      };
      if (broadcast && changed) {
        this.broadcastAll({ type: "thread_updated", thread: { ...existing.summary } });
      }
      return existing;
    }

    const defaultModelId = this.engines.find((e) => e.id === this.defaultEngineId)?.defaultModelId;
    const initialSegment: EngineSegment = {
      segmentId: "seg_opencode_1",
      engineId: this.defaultEngineId,
      engineSessionId: id,
      cwd,
      startedAt: createdAt,
      ...(defaultModelId ? { modelId: defaultModelId } : {}),
      modeId: "build",
    };
    const state: BridgedThreadState = {
      summary: {
        threadId: id,
        title,
        cwd,
        activeSegmentId: initialSegment.segmentId,
        activeEngineId: this.defaultEngineId,
        status: "idle",
        latestSeq: 0,
        createdAt,
        updatedAt,
      },
      syncEpoch: this.makeSyncEpoch(id),
      hydrated: false,
      hydratingSseBuffer: [],
      segments: [initialSegment],
      segmentCounter: 1,
      events: [],
      evictedUpToSeq: 0,
      subscribers: new Set(),
      pendingPermissions: new Map(),
      selectedProviderId: this.defaultEngineId,
      selectedModelId: defaultModelId,
      selectedModeId: "build",
      hasLocalModelOverride: false,
      activeTurnCompleted: false,
      seenUserMessageIds: new Set(),
      seenCompletedAssistantIds: new Set(),
      emittedPartLength: new Map(),
      seenToolCallIds: new Set(),
      lastToolSignature: new Map(),
      messageRoleById: new Map(),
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
      if (!rec?.id) continue;
      // Hide subagent child sessions from top-level thread list when parentID is set
      if (rec.parentID) continue;
      seenIds.add(rec.id);
      this.upsertSessionRecord(rec, options?.broadcast === true);
    }
    for (const existingId of Array.from(this.threads.keys())) {
      if (!seenIds.has(existingId)) {
        this.threads.delete(existingId);
        if (options?.broadcast) {
          this.broadcastAll({ type: "thread_deleted", threadId: existingId });
        }
      }
    }
  }

  private appendEvent(
    state: BridgedThreadState,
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
    state.events.push(ev);
    if (state.events.length > MAX_CACHED_EVENTS_PER_THREAD) {
      const overflow = state.events.length - MAX_CACHED_EVENTS_PER_THREAD;
      const dropped = state.events.splice(0, overflow);
      const lastDropped = dropped[dropped.length - 1];
      if (lastDropped) {
        state.evictedUpToSeq = Math.max(state.evictedUpToSeq, lastDropped.seq);
      }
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
    state: BridgedThreadState,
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

  private buildConfigSnapshot(state: BridgedThreadState): SessionConfigSnapshot {
    const allModels: ConfigOptionValue[] = [];
    for (const eng of this.engines) {
      for (const m of eng.models ?? []) {
        allModels.push(m);
      }
    }
    const configOptions: ConfigOption[] = [
      {
        id: "mode",
        name: "Agent",
        category: "mode",
        currentValue: state.selectedModeId,
        options: DEFAULT_MODE_OPTIONS,
      },
    ];
    if (allModels.length > 0) {
      configOptions.push({
        id: "model",
        name: "Model",
        category: "model",
        currentValue: state.selectedModelId ?? allModels[0]!.value,
        options: allModels,
      });
    }
    return {
      ...(state.selectedModelId ? { currentModelId: state.selectedModelId } : {}),
      currentModeId: state.selectedModeId,
      configOptions,
      availableCommands: [],
      ...(state.contextUsed !== undefined ? { contextUsed: state.contextUsed } : {}),
      ...(state.contextSize !== undefined ? { contextSize: state.contextSize } : {}),
    };
  }

  private applyMessagePart(
    state: BridgedThreadState,
    part: OpenCodeMessagePart,
    role: string,
    ts: number,
    emitLive: boolean,
  ): void {
    const partId = asString(part.id) ?? `${asString(part.messageID) ?? "msg"}_${part.type}`;
    const pType = (part.type ?? "").toLowerCase();

    if (role === "user") {
      const msgId = asString(part.messageID) ?? partId;
      if (pType === "text" && typeof part.text === "string" && part.text.length > 0) {
        if (!state.seenUserMessageIds.has(msgId)) {
          state.seenUserMessageIds.add(msgId);
          this.appendEvent(state, "user_message", { text: part.text }, ts, emitLive);
        }
      }
      return;
    }

    if (pType === "text" || pType === "reasoning") {
      const fullText = typeof part.text === "string" ? part.text : "";
      const prevLen = state.emittedPartLength.get(partId) ?? 0;
      if (fullText.length > prevLen) {
        const delta = fullText.slice(prevLen);
        state.emittedPartLength.set(partId, fullText.length);
        const kind: ThreadEventKind = pType === "reasoning" ? "thought_chunk" : "message_chunk";
        this.appendEvent(state, kind, { text: delta }, ts, emitLive);
      }
      return;
    }

    if (pType === "tool") {
      const toolCallId = asString(part.callID) ?? partId;
      const toolName = asString(part.tool) ?? "tool";
      const title = asString(part.state?.title) ?? toolName;
      const status = mapToolStatus(part.state?.status);
      const diffs = extractDiffsFromPart(part);
      const outputText =
        typeof part.state?.output === "string"
          ? part.state.output
          : part.state?.error
            ? part.state.error
            : part.state?.output !== undefined
              ? JSON.stringify(part.state.output)
              : undefined;
      const sig = `${status}|${title}|${outputText?.length ?? 0}|${diffs.length}`;
      if (state.lastToolSignature.get(toolCallId) === sig) return;
      state.lastToolSignature.set(toolCallId, sig);

      const content: Array<Record<string, unknown>> = [];
      if (outputText && outputText.length > 0) {
        content.push({ type: "text", text: outputText });
      }
      const isFirst = !state.seenToolCallIds.has(toolCallId);
      state.seenToolCallIds.add(toolCallId);
      const payload: Record<string, unknown> = {
        toolCallId,
        title,
        kind: toolName,
        status,
        ...(part.state?.input ? { rawInput: part.state.input } : {}),
        ...(content.length > 0 ? { content } : {}),
        ...(diffs.length > 0 ? { diffs } : {}),
      };
      this.appendEvent(state, isFirst ? "tool_call" : "tool_call_update", payload, ts, emitLive);
      return;
    }

    if (pType === "patch" || pType === "filediff") {
      const diffs = extractDiffsFromPart(part);
      if (diffs.length === 0) return;
      const toolCallId = `diff_${partId}`;
      const sig = `patch|${diffs.length}`;
      if (state.lastToolSignature.get(toolCallId) === sig) return;
      state.lastToolSignature.set(toolCallId, sig);
      const isFirst = !state.seenToolCallIds.has(toolCallId);
      state.seenToolCallIds.add(toolCallId);
      this.appendEvent(
        state,
        isFirst ? "tool_call" : "tool_call_update",
        {
          toolCallId,
          title: diffs.length === 1 ? `Edit ${diffs[0]!.path}` : `Edit ${diffs.length} files`,
          kind: "edit",
          status: "completed",
          diffs,
        },
        ts,
        emitLive,
      );
    }
  }

  private applyMessageEntries(
    state: BridgedThreadState,
    entries: OpenCodeMessageEntry[],
    emitLive: boolean,
    options?: { respectLocalModelOverride?: boolean },
  ): { latestAssistantCompleted: boolean } {
    let latestAssistantCompleted = false;
    let sawAssistant = false;
    const respectOverride = options?.respectLocalModelOverride === true && state.hasLocalModelOverride;
    for (const entry of entries) {
      const info = entry?.info;
      if (!info?.id) continue;
      state.messageRoleById.set(info.id, info.role);
      const ts = normalizeTimestampMs(info.time?.created, state.summary.createdAt);
      if (info.providerID && !respectOverride) {
        state.selectedProviderId = info.providerID;
        state.summary = { ...state.summary, activeEngineId: info.providerID };
        if (info.modelID) {
          state.selectedModelId = info.modelID.includes("/")
            ? info.modelID
            : `${info.providerID}/${info.modelID}`;
        }
        const activeSeg = state.segments[state.segments.length - 1];
        if (activeSeg) {
          activeSeg.engineId = info.providerID;
          if (state.selectedModelId) activeSeg.modelId = state.selectedModelId;
        }
      }
      if (info.agent && !respectOverride) {
        state.selectedModeId = info.agent;
        const activeSeg = state.segments[state.segments.length - 1];
        if (activeSeg) activeSeg.modeId = info.agent;
      }
      if (info.tokens) {
        const used = (info.tokens.input ?? 0) + (info.tokens.output ?? 0) + (info.tokens.cache?.read ?? 0);
        if (used > 0) {
          const prevUsed = state.contextUsed;
          state.contextUsed = used;
          const limit =
            (state.selectedModelId ? this.modelLimitByKey.get(state.selectedModelId) : undefined) ??
            (info.modelID ? this.modelLimitByKey.get(info.modelID) : undefined);
          if (limit) state.contextSize = limit;
          if (emitLive && used !== prevUsed) {
            this.appendEvent(
              state,
              "usage_update",
              {
                used: state.contextUsed,
                ...(state.contextSize ? { size: state.contextSize } : {}),
              },
              ts,
              true,
            );
          }
        }
      }
      for (const part of entry.parts ?? []) {
        this.applyMessagePart(
          state,
          { ...part, messageID: part.messageID ?? info.id },
          info.role,
          ts,
          emitLive,
        );
      }
      if (info.role === "assistant") {
        sawAssistant = true;
        state.lastAssistantMessageId = info.id;
        if (info.time?.completed) {
          latestAssistantCompleted = true;
          if (!state.seenCompletedAssistantIds.has(info.id)) {
            state.seenCompletedAssistantIds.add(info.id);
            state.activeTurnCompleted = true;
            this.appendEvent(
              state,
              "turn_completed",
              { stopReason: info.error ? "error" : "end_turn" },
              normalizeTimestampMs(info.time.completed, ts),
              emitLive,
            );
          }
        } else {
          latestAssistantCompleted = false;
        }
      }
    }
    return { latestAssistantCompleted: sawAssistant && latestAssistantCompleted };
  }

  private async ensureHydrated(state: BridgedThreadState): Promise<void> {
    if (state.hydrated) return;
    if (state.hydratingPromise) {
      await state.hydratingPromise;
      return;
    }
    state.hydratingSseBuffer = [];
    const task = (async () => {
      const entries: OpenCodeMessageEntry[] = await this.httpClient.getSessionMessages(
        state.summary.threadId,
      );
      if (state.hydrated) return;
      // Rebuild timeline cleanly from canonical history if pre-subscription SSE events arrived
      // before initial hydration (no subscribers exist yet, so this preserves strict chronological order).
      if (state.events.length > 0) {
        state.events = [];
        state.evictedUpToSeq = 0;
        state.summary = { ...state.summary, latestSeq: 0 };
        state.seenUserMessageIds.clear();
        state.seenCompletedAssistantIds.clear();
        state.emittedPartLength.clear();
        state.seenToolCallIds.clear();
        state.lastToolSignature.clear();
        state.syncEpoch = this.makeSyncEpoch(state.summary.threadId);
      }
      this.applyMessageEntries(state, entries, false);
      // Re-append active permission_request frames so timeline matches pendingPermissions
      for (const pending of state.pendingPermissions.values()) {
        this.appendEvent(
          state,
          "permission_request",
          {
            requestId: pending.requestId,
            threadId: pending.threadId,
            title: pending.title,
            ...(pending.kind ? { kind: pending.kind } : {}),
            interactionType: pending.interactionType,
            options: pending.options,
            ...(pending.rawInput ? { rawInput: pending.rawInput } : {}),
          },
          pending.createdAt,
          false,
        );
      }
      state.hydrated = true;
      const buffered = state.hydratingSseBuffer.splice(0);
      state.hydratingPromise = undefined;
      for (const bufferedEv of buffered) {
        this.handleSseEvent(bufferedEv);
      }
    })().finally(() => {
      state.hydratingPromise = undefined;
      state.hydratingSseBuffer = [];
    });
    state.hydratingPromise = task;
    await task;
  }

  private failClosedPendingPermissions(
    state: BridgedThreadState,
    resolvedByClientId: string,
  ): void {
    for (const permId of Array.from(state.pendingPermissions.keys())) {
      state.pendingPermissions.delete(permId);
      this.appendEvent(state, "permission_resolved", {
        requestId: permId,
        outcome: "cancelled",
        resolvedByClientId,
      });
    }
  }

  private async resyncHydratedThreadsAfterReconnect(): Promise<void> {
    if (this.shuttingDown) return;
    const targets = Array.from(this.threads.values()).filter(
      (s) => s.hydrated || s.subscribers.size > 0,
    );
    await Promise.allSettled(
      targets.map(async (state) => {
        if (this.shuttingDown) return;
        const entries = await this.httpClient.getSessionMessages(state.summary.threadId);
        if (this.shuttingDown || !this.threads.has(state.summary.threadId)) return;
        const { latestAssistantCompleted } = this.applyMessageEntries(state, entries, true, {
          respectLocalModelOverride: true,
        });
        if (latestAssistantCompleted) {
          this.failClosedPendingPermissions(state, "reconnect_resync");
          if (state.summary.status !== "idle") {
            this.setThreadStatus(state, "idle");
          }
        }
      }),
    );
  }

  // ---------------------------------------------------------------------------
  // Live SSE Event Dispatcher
  // ---------------------------------------------------------------------------

  private extractSseSessionId(ev: OpenCodeSseEvent): string | undefined {
    const props = ev.properties;
    const direct = asString(props.sessionID);
    if (direct) return direct;
    const info = asRecord(props.info);
    if (info) {
      const fromInfo = asString(info.sessionID);
      if (fromInfo) return fromInfo;
    }
    const part = asRecord(props.part);
    if (part) {
      const fromPart = asString(part.sessionID);
      if (fromPart) return fromPart;
    }
    return undefined;
  }

  private handleSseEvent(ev: OpenCodeSseEvent): void {
    if (this.shuttingDown) return;
    const props = ev.properties;

    // Buffer thread-scoped live SSE frames while initial history hydration is in flight
    // so chunks/permissions arriving mid-fetch are never discarded.
    if (
      ev.type !== "server.connected" &&
      ev.type !== "server.heartbeat" &&
      ev.type !== "session.created" &&
      ev.type !== "session.updated" &&
      ev.type !== "session.deleted"
    ) {
      const targetSid = this.extractSseSessionId(ev);
      const targetState = targetSid ? this.threads.get(targetSid) : undefined;
      if (targetState?.hydratingPromise) {
        if (targetState.hydratingSseBuffer.length < 512) {
          targetState.hydratingSseBuffer.push(ev);
        }
        return;
      }
    }

    switch (ev.type) {
      case "server.connected":
      case "server.heartbeat":
        return;

      case "session.created":
      case "session.updated": {
        const info = asRecord(props.info) ?? props;
        const id = asString(info.id);
        if (!id || asString(info.parentID)) return;
        this.upsertSessionRecord(info as unknown as OpenCodeSessionRecord, true);
        return;
      }

      case "session.deleted": {
        const info = asRecord(props.info) ?? props;
        const id = asString(info.id) ?? asString(props.sessionID);
        if (!id) return;
        if (!this.threads.delete(id)) return;
        this.broadcastAll({ type: "thread_deleted", threadId: id });
        return;
      }

      case "session.status": {
        const sessionId = asString(props.sessionID);
        const state = sessionId ? this.threads.get(sessionId) : undefined;
        if (!state) return;
        const statusObj = asRecord(props.status);
        const stType = asString(statusObj?.type) ?? asString(props.status);
        if (stType === "busy" || stType === "running" || stType === "retry") {
          state.activeTurnCompleted = false;
          this.setThreadStatus(state, "running");
        } else if (stType === "idle") {
          this.setThreadStatus(state, state.pendingPermissions.size > 0 ? "waiting_permission" : "idle");
        }
        return;
      }

      case "session.idle": {
        const sessionId = asString(props.sessionID);
        const state = sessionId ? this.threads.get(sessionId) : undefined;
        if (!state) return;
        this.failClosedPendingPermissions(state, "session_idle");
        if (state.lastAssistantMessageId) {
          state.seenCompletedAssistantIds.add(state.lastAssistantMessageId);
        }
        if (
          !state.activeTurnCompleted &&
          state.summary.status !== "idle" &&
          state.summary.status !== "error"
        ) {
          state.activeTurnCompleted = true;
          this.appendEvent(state, "turn_completed", { stopReason: "end_turn" });
        }
        this.setThreadStatus(state, "idle");
        return;
      }

      case "session.error": {
        const sessionId = asString(props.sessionID);
        const state = sessionId ? this.threads.get(sessionId) : undefined;
        if (!state) return;
        this.failClosedPendingPermissions(state, "session_error");
        if (state.lastAssistantMessageId) {
          state.seenCompletedAssistantIds.add(state.lastAssistantMessageId);
        }
        const errObj = asRecord(props.error);
        const errData = asRecord(errObj?.data);
        const message =
          asString(errData?.message) ??
          asString(errObj?.message) ??
          asString(props.message) ??
          "OpenCode session error";
        this.appendEvent(state, "error", { message });
        if (!state.activeTurnCompleted) {
          state.activeTurnCompleted = true;
          this.appendEvent(state, "turn_completed", { stopReason: "error" });
        }
        this.setThreadStatus(state, "error");
        return;
      }

      case "message.updated": {
        const info = asRecord(props.info) ?? props;
        const sessionId = asString(info.sessionID);
        const msgId = asString(info.id);
        const role = asString(info.role);
        if (!sessionId || !msgId || !role) return;
        const state = this.threads.get(sessionId);
        if (!state) return;
        state.messageRoleById.set(msgId, role);

        if (role === "assistant") {
          if (state.lastAssistantMessageId !== msgId) {
            state.lastAssistantMessageId = msgId;
            state.activeTurnCompleted = false;
          }
          state.hasLocalModelOverride = false;
          const timeObj = asRecord(info.time);
          if (asNumber(timeObj?.completed)) {
            state.seenCompletedAssistantIds.add(msgId);
          }
        }

        const provId = asString(info.providerID);
        const modelId = asString(info.modelID);
        if (provId) {
          state.selectedProviderId = provId;
          state.summary = { ...state.summary, activeEngineId: provId };
          if (modelId) {
            state.selectedModelId = modelId.includes("/") ? modelId : `${provId}/${modelId}`;
          }
        }
        const tokens = asRecord(info.tokens);
        if (tokens) {
          const cache = asRecord(tokens.cache);
          const used =
            (asNumber(tokens.input) ?? 0) +
            (asNumber(tokens.output) ?? 0) +
            (asNumber(cache?.read) ?? 0);
          if (used > 0) {
            state.contextUsed = used;
            const limit =
              (state.selectedModelId ? this.modelLimitByKey.get(state.selectedModelId) : undefined) ??
              (modelId ? this.modelLimitByKey.get(modelId) : undefined);
            if (limit) state.contextSize = limit;
            this.appendEvent(state, "usage_update", {
              used: state.contextUsed,
              ...(state.contextSize ? { size: state.contextSize } : {}),
            });
          }
        }
        return;
      }

      case "message.part.delta": {
        const sessionId = asString(props.sessionID);
        const state = sessionId ? this.threads.get(sessionId) : undefined;
        if (!state) return;
        const msgId = asString(props.messageID);
        const role = asString(props.role) ?? (msgId ? state.messageRoleById.get(msgId) : undefined);
        if (role === "user") return;
        const partId = asString(props.partID) ?? asString(props.id);
        if (!partId) return;
        const field = (asString(props.field) ?? "text").toLowerCase();
        if (field !== "text" && field !== "reasoning") return;
        const delta = typeof props.delta === "string" ? props.delta : "";
        if (!delta) return;
        if (msgId && role !== "user") {
          state.lastAssistantMessageId = msgId;
        }
        state.activeTurnCompleted = false;
        const prevLen = state.emittedPartLength.get(partId) ?? 0;
        state.emittedPartLength.set(partId, prevLen + delta.length);
        const kind: ThreadEventKind = field === "reasoning" ? "thought_chunk" : "message_chunk";
        this.appendEvent(state, kind, { text: delta });
        if (state.summary.status !== "running" && state.pendingPermissions.size === 0) {
          this.setThreadStatus(state, "running");
        }
        return;
      }

      case "message.part.updated": {
        const part = (asRecord(props.part) ?? props) as unknown as OpenCodeMessagePart;
        const sessionId = asString(part.sessionID) ?? asString(props.sessionID);
        const state = sessionId ? this.threads.get(sessionId) : undefined;
        if (!state) return;
        const msgId = asString(part.messageID);
        const role =
          asString(props.role) ??
          (msgId ? state.messageRoleById.get(msgId) : undefined) ??
          "assistant";
        if (msgId && role === "assistant") {
          state.lastAssistantMessageId = msgId;
          state.activeTurnCompleted = false;
        }
        this.applyMessagePart(state, part, role, Date.now(), true);
        if (role === "assistant" && state.summary.status !== "running" && state.pendingPermissions.size === 0) {
          this.setThreadStatus(state, "running");
        }
        return;
      }

      case "permission.asked":
      case "permission.updated": {
        const sessionId = asString(props.sessionID);
        const permId = asString(props.id) ?? asString(props.permissionID);
        if (!sessionId || !permId) return;
        const state = this.threads.get(sessionId);
        if (!state) return;
        if (state.pendingPermissions.has(permId)) return;

        const permissionType = asString(props.permission) ?? asString(props.type) ?? "tool";
        const patterns = Array.isArray(props.patterns)
          ? props.patterns.filter((p): p is string => typeof p === "string")
          : [];
        const title =
          asString(props.title) ??
          (patterns.length > 0 ? `${permissionType}: ${patterns.join(", ")}` : `Approve ${permissionType}`);
        const metadata = asRecord(props.metadata) ?? {};

        const pending: PendingPermission = {
          requestId: permId,
          threadId: sessionId,
          segmentId: state.summary.activeSegmentId,
          title,
          kind: permissionType,
          interactionType: "permission",
          ...(patterns.length > 0 ? { description: patterns.join("\n") } : {}),
          ...(Object.keys(metadata).length > 0 ? { rawInput: metadata } : {}),
          options: DEFAULT_PERMISSION_OPTIONS,
          createdAt: Date.now(),
        };
        state.pendingPermissions.set(permId, pending);
        this.appendEvent(state, "permission_request", { ...pending });
        this.setThreadStatus(state, "waiting_permission");
        return;
      }

      case "permission.replied": {
        const sessionId = asString(props.sessionID);
        const permId = asString(props.requestID) ?? asString(props.permissionID) ?? asString(props.id);
        if (!sessionId || !permId) return;
        const state = this.threads.get(sessionId);
        if (!state || !state.pendingPermissions.has(permId)) return;
        state.pendingPermissions.delete(permId);
        const replyVal = asString(props.reply) ?? asString(props.response) ?? "once";
        const outcome: "selected" | "cancelled" = replyVal === "reject" ? "cancelled" : "selected";
        const optionId =
          replyVal === "always" ? "allow_always" : replyVal === "reject" ? "reject_once" : "allow_once";
        this.appendEvent(state, "permission_resolved", {
          requestId: permId,
          outcome,
          optionId,
          resolvedByClientId: "opencode_desktop",
        });
        if (state.pendingPermissions.size === 0 && state.summary.status === "waiting_permission") {
          this.setThreadStatus(state, "running");
        }
        return;
      }

      default:
        return;
    }
  }

  // ---------------------------------------------------------------------------
  // KiteonSessionBackend RPCs
  // ---------------------------------------------------------------------------

  async listEngines(): Promise<EngineListResult> {
    this.assertReady();
    if (this.engines.length === 0) {
      return this.refreshProviders();
    }
    return { engines: this.engines, defaultEngineId: this.defaultEngineId };
  }

  async probeEngineModels(): Promise<EngineListResult> {
    this.assertReady();
    return this.refreshProviders({ broadcast: true });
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
    engineId?: string,
    title?: string,
    modelId?: string,
  ): Promise<ThreadSummary> {
    this.assertReady();
    const hostCwd = toHostOsPath(cwdInput.trim());
    const cwd = normalizeAgentPath(cwdInput.trim());
    const rec = await this.httpClient.createSession(hostCwd, title?.trim() || undefined);
    const state = this.upsertSessionRecord(rec, false);
    state.hydrated = true;

    const chosenEngine =
      engineId && this.engines.some((e) => e.id === engineId) ? engineId : this.defaultEngineId;
    state.selectedProviderId = chosenEngine;
    state.summary = {
      ...state.summary,
      cwd: rec.directory ? normalizeAgentPath(rec.directory) : cwd,
      activeEngineId: chosenEngine,
    };
    if (modelId?.trim()) {
      state.selectedModelId = modelId.trim().includes("/")
        ? modelId.trim()
        : `${chosenEngine}/${modelId.trim()}`;
    } else {
      state.selectedModelId = this.engines.find((e) => e.id === chosenEngine)?.defaultModelId;
    }
    const firstSeg = state.segments[0];
    if (firstSeg) {
      firstSeg.engineId = chosenEngine;
      firstSeg.cwd = state.summary.cwd;
      if (state.selectedModelId) firstSeg.modelId = state.selectedModelId;
    }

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
    const state = this.upsertSessionRecord({ ...rec, id: rec.id || threadId, title }, true);
    return { ...state.summary };
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    this.assertReady();
    await this.httpClient.deleteSession(threadId);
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
    options?: { modelId?: string; includeHandoffContext?: boolean; handoffNote?: string },
  ): Promise<SwitchEngineResult> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown OpenCode session: ${threadId}`);
    }
    const target = this.engines.find((e) => e.id === targetEngineId);
    if (!target) {
      throw createDaemonError("ENGINE_NOT_FOUND", `Unknown OpenCode provider: ${targetEngineId}`);
    }
    const prevEngine = state.summary.activeEngineId;
    state.selectedProviderId = target.id;
    state.selectedModelId = options?.modelId?.trim()
      ? options.modelId.trim().includes("/")
        ? options.modelId.trim()
        : `${target.id}/${options.modelId.trim()}`
      : target.defaultModelId;
    state.hasLocalModelOverride = true;

    state.segmentCounter += 1;
    const segId = `seg_opencode_${state.segmentCounter}`;
    state.summary = {
      ...state.summary,
      activeSegmentId: segId,
      activeEngineId: target.id,
      updatedAt: Date.now(),
    };
    const segment: EngineSegment = {
      segmentId: segId,
      engineId: target.id,
      engineSessionId: threadId,
      cwd: state.summary.cwd,
      startedAt: Date.now(),
      ...(state.selectedModelId ? { modelId: state.selectedModelId } : {}),
      modeId: state.selectedModeId,
      handoffFromEngineId: prevEngine,
    };
    state.segments.push(segment);
    this.appendEvent(state, "segment_started", {
      engineId: target.id,
      previousEngineId: prevEngine,
      ...(state.selectedModelId ? { modelId: state.selectedModelId } : {}),
    });
    const config = this.buildConfigSnapshot(state);
    this.appendEvent(state, "config_update", { ...config });
    this.broadcastAll({ type: "thread_updated", thread: { ...state.summary } });
    return {
      thread: { ...state.summary },
      segment,
      config,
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
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown OpenCode session: ${threadId}`);
    }
    await this.ensureHydrated(state);
    state.subscribers.add(sub);

    const evictedGap = afterSeq > 0 && afterSeq < state.evictedUpToSeq;
    const epochMismatch =
      (clientSyncEpoch !== undefined && clientSyncEpoch !== state.syncEpoch) ||
      afterSeq > state.summary.latestSeq ||
      evictedGap;
    const effectiveAfterSeq = epochMismatch ? 0 : Math.max(0, afterSeq);
    const matching = state.events.filter((ev) => ev.seq > effectiveAfterSeq);

    // Bound sync_batch payload to MAX_SYNC_BATCH_BYTES (keeping newest tail)
    let byteBudget = 0;
    const boundedRev: EventRecord[] = [];
    for (let i = matching.length - 1; i >= 0; i -= 1) {
      const ev = matching[i]!;
      const evBytes = Buffer.byteLength(JSON.stringify(ev), "utf8");
      if (boundedRev.length > 0 && byteBudget + evBytes > MAX_SYNC_BATCH_BYTES) {
        break;
      }
      byteBudget += evBytes;
      boundedRev.push(ev);
    }
    const events = boundedRev.reverse();
    const truncatedBySize = events.length < matching.length;
    const fullReset = epochMismatch || truncatedBySize;

    return {
      type: "sync_batch",
      threadId,
      thread: { ...state.summary },
      segments: state.segments.map((s) => ({ ...s })),
      events,
      latestSeq: state.summary.latestSeq,
      pendingPermissions: Array.from(state.pendingPermissions.values()),
      config: this.buildConfigSnapshot(state),
      syncEpoch: state.syncEpoch,
      ...(fullReset ? { fullReset: true } : {}),
      hasOlder: false,
    };
  }

  getThreadHistory(threadId: string): ThreadHistoryPage {
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown OpenCode session: ${threadId}`);
    }
    return {
      threadId,
      events: [],
      hasOlder: false,
      syncEpoch: state.syncEpoch,
    };
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    this.threads.get(threadId)?.subscribers.delete(sub);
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
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown OpenCode session: ${threadId}`);
    }
    const parts: Array<Record<string, unknown>> = [];
    if (text.trim().length > 0) {
      parts.push({ type: "text", text });
    }
    for (const att of attachments ?? []) {
      parts.push({
        type: "file",
        mime: att.mimeType,
        url: `data:${att.mimeType};base64,${att.data}`,
        ...(att.fileName ? { filename: att.fileName } : {}),
      });
    }
    if (parts.length === 0) {
      throw createDaemonError("INVALID_MESSAGE", "Prompt must contain text or at least one image attachment");
    }

    let modelSpec: { providerID: string; modelID: string } | undefined;
    if (state.selectedModelId) {
      const slashIdx = state.selectedModelId.indexOf("/");
      if (slashIdx > 0) {
        modelSpec = {
          providerID: state.selectedModelId.slice(0, slashIdx),
          modelID: state.selectedModelId.slice(slashIdx + 1),
        };
      } else if (state.selectedProviderId) {
        modelSpec = {
          providerID: state.selectedProviderId,
          modelID: state.selectedModelId,
        };
      }
    }

    const prevStatus = state.summary.status;
    state.activeTurnCompleted = false;
    this.setThreadStatus(state, "running");
    try {
      await this.httpClient.sendPromptAsync(threadId, {
        parts,
        ...(modelSpec ? { model: modelSpec } : {}),
        ...(state.selectedModeId ? { agent: state.selectedModeId } : {}),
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
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown OpenCode session: ${threadId}`);
    }
    const cancelled = await this.httpClient.abortSession(threadId);
    if (cancelled) {
      this.failClosedPendingPermissions(state, "cancel_turn");
      if (state.lastAssistantMessageId) {
        state.seenCompletedAssistantIds.add(state.lastAssistantMessageId);
      }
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
    extra?: PermissionReplyExtra,
  ): Promise<{ resolved: true }> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown OpenCode session: ${threadId}`);
    }
    if (outcome === "selected" && (!optionId || !ALLOWED_PERMISSION_OPTION_IDS.has(optionId))) {
      throw createDaemonError(
        "INVALID_OPTION",
        `Unknown permission optionId "${optionId ?? ""}" for OpenCode permission reply`,
      );
    }
    const decision: "once" | "always" | "reject" =
      outcome === "cancelled" || optionId === "reject_once" || optionId === "reject_always"
        ? "reject"
        : optionId === "allow_always"
          ? "always"
          : "once";

    await this.httpClient.replyPermission(threadId, requestId, decision, extra?.message);

    if (state.pendingPermissions.delete(requestId)) {
      this.appendEvent(state, "permission_resolved", {
        requestId,
        outcome: decision === "reject" ? "cancelled" : "selected",
        ...(optionId ? { optionId } : {}),
        resolvedByClientId,
      });
      if (state.pendingPermissions.size === 0 && state.summary.status === "waiting_permission") {
        this.setThreadStatus(state, "running");
      }
    }
    return { resolved: true };
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown OpenCode session: ${threadId}`);
    }
    state.selectedModeId = modeId.trim() || "build";
    const cfg = this.buildConfigSnapshot(state);
    this.appendEvent(state, "config_update", { ...cfg });
    return cfg;
  }

  async setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown OpenCode session: ${threadId}`);
    }
    if (configId === "mode") {
      return this.setMode(threadId, value);
    }
    let engineChanged = false;
    if (configId === "model") {
      const cleaned = value.trim();
      if (cleaned) {
        state.selectedModelId = cleaned;
        state.hasLocalModelOverride = true;
        const slashIdx = cleaned.indexOf("/");
        if (slashIdx > 0) {
          const nextProvider = cleaned.slice(0, slashIdx);
          state.selectedProviderId = nextProvider;
          if (state.summary.activeEngineId !== nextProvider) {
            state.summary = {
              ...state.summary,
              activeEngineId: nextProvider,
              updatedAt: Date.now(),
            };
            engineChanged = true;
          }
        }
        const activeSeg = state.segments[state.segments.length - 1];
        if (activeSeg) {
          activeSeg.modelId = state.selectedModelId;
          if (state.selectedProviderId) activeSeg.engineId = state.selectedProviderId;
        }
      }
    }
    const cfg = this.buildConfigSnapshot(state);
    this.appendEvent(state, "config_update", { ...cfg });
    if (engineChanged) {
      this.broadcastAll({ type: "thread_updated", thread: { ...state.summary } });
    }
    return cfg;
  }

  getUsage(): UsageReportSnapshot {
    const byEngine = Object.create(null) as Record<string, number>;
    let activeThreads = 0;
    for (const state of this.threads.values()) {
      if (state.summary.status === "running" || state.summary.status === "waiting_permission") {
        activeThreads += 1;
      }
      const eng = state.summary.activeEngineId || "opencode";
      byEngine[eng] = (byEngine[eng] ?? 0) + 1;
    }
    return {
      fetchedAt: Date.now(),
      source: "opencode",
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
      backendId: "opencode",
      displayName: "OpenCode Server Bridge",
      continuityMode: "live_desktop",
      protocolSummary: `Official OpenCode HTTP REST + SSE API${versionSuffix} (Official-Spec & Contract-Tested)`,
      deleteSemantics: "delete",
      verificationTier: "contract_verified",
      capabilities: {
        compliantAccess: { level: "native" },
        sessionCrud: { level: "native" },
        turnStreaming: { level: "native" },
        losslessSync: {
          level: "emulated",
          reason: "Process-lifetime monotonic seq with syncEpoch full resync on bridge restart.",
        },
        liveDesktopContinuity: {
          level: "native",
          reason: "Shares live sessions and permission prompts with OpenCode Desktop, Web, and TUI clients.",
        },
        processTransparency: { level: "native" },
        structuredDiff: { level: "native" },
        permissionApproval: {
          level: "native",
          reason: "Tool permission prompts stay synchronized bidirectionally with OpenCode Server.",
        },
        runtimeControls: { level: "native" },
        imageAttachments: {
          level: "emulated",
          reason: "Encoded as OpenCode data-URI file parts; actual vision support depends on active model.",
        },
        historyPagination: {
          level: "unsupported",
          reason: "OpenCode loads session message history as a single snapshot window.",
        },
        commandsAndContext: {
          level: "partial",
          reason: "Reports token usage when emitted by the provider; slash commands depend on server version.",
        },
        workspaceHierarchy: {
          level: "unsupported",
          reason: "Organizes sessions cleanly by working directory without worktree hierarchy.",
        },
        crossEngineHandoff: {
          level: "emulated",
          reason: "Applies per-prompt provider/model override within the same live OpenCode session.",
        },
        providerUsage: {
          level: "partial",
          reason: "Reports local session activity only; OpenCode does not expose upstream subscription quota windows.",
        },
      },
    };
  }

  async shutdown(): Promise<void> {
    this.shuttingDown = true;
    this.sseHandle?.stop();
    this.sseHandle = null;
    this.connections.clear();
    for (const state of this.threads.values()) {
      state.subscribers.clear();
    }
  }
}

export async function createOpenCodeBridgeBackend(
  options: OpenCodeBridgeOptions,
): Promise<OpenCodeBridgeBackend> {
  const bridge = new OpenCodeBridgeBackend(options);
  await bridge.start();
  return bridge;
}
