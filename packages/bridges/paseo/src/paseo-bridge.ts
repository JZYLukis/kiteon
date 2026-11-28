import { DaemonClient } from "@getpaseo/client/internal/daemon-client";
import { WebSocket } from "ws";
import {
  ClientSubscriber,
  createDaemonError,
  DaemonIdentityHost,
  EngineListResult,
  IssuedPairingToken,
  KiteonDaemonIdentityHost,
  KiteonSessionBackend,
  SwitchEngineResult,
  ThreadSyncBatchMessage,
} from "@kiteon/daemon";
import {
  DaemonMessage,
  EngineDescriptor,
  EventRecord,
  PendingPermission,
  PromptImageAttachment,
  SessionConfigSnapshot,
  SlashCommandInfo,
  ThreadSummary,
  toHostOsPath,
  UsageProviderReport,
  UsageReportSnapshot,
  UsageWindowMetric,
} from "@kiteon/protocol";
import {
  boundSyncBatchEvents,
  buildSessionConfigFromAgent,
  clipStringBounded,
  mapKiteonPermissionReplyToPaseo,
  mapPaseoAgentToThreadSummary,
  mapPaseoPermissionToKiteon,
  mapPaseoProvidersToEngines,
  mapPaseoTimelineItemToEvent,
  MAX_SYNC_BATCH_BYTES,
  parseIsoTimestampMs,
  PaseoAgentSnapshotLike,
  PaseoProviderEntryLike,
  PaseoTimelineItemLike,
  segmentIdForAgent,
  validatePaseoTargetUrl,
} from "./translator.js";

export const DEFAULT_PASEO_URL = "ws://127.0.0.1:6767/ws";
const MAX_CACHED_EVENTS_PER_THREAD = 800;
const DEFAULT_INITIAL_TIMELINE_ENTRIES = 400;
const RECONNECT_RESYNC_TIMELINE_ENTRIES = 120;
const MAX_SEEN_SOURCE_KEYS = 4_000;
const MAX_BUFFERED_STREAM_EVENTS = 2_000;
const MAX_RESOLVED_PERMISSION_IDS = 512;
const MAX_AGENT_LIST_PAGES = 20;
const AGENT_LIST_PAGE_LIMIT = 100;
const DEFAULT_RESUBSCRIBE_RETRY_MS = 1_000;

/**
 * Compatible with `@getpaseo/client`'s `TimelineSubscription` (a callable stop
 * function with an async `.release()` method) as well as mock handles in tests.
 */
export type PaseoSubscriptionHandle =
  | ((() => void) & { release?: () => Promise<void> })
  | { stop?: () => void; release?: () => Promise<void> };

export interface PaseoAgentDirectoryObservation {
  subscribe(observer: {
    snapshot?: (data: { entries: Array<{ agent: PaseoAgentSnapshotLike }> }) => void;
    update?: (msg: { type: string; payload: Record<string, unknown> }) => void;
    error?: (err: unknown) => void;
  }): () => void;
  release(): Promise<void>;
}

/**
 * Minimal structural subset of `@getpaseo/client`'s `DaemonClient` consumed by
 * `PaseoBridgeBackend`. Kept structural for testability and version resilience.
 */
export interface PaseoDaemonClientLike {
  connect(): Promise<void>;
  close(): Promise<void>;
  getProvidersSnapshot(options?: Record<string, unknown>): Promise<{ entries?: PaseoProviderEntryLike[] }>;
  refreshProvidersSnapshot(options?: Record<string, unknown>): Promise<unknown>;
  fetchAgents(options?: Record<string, unknown>): Promise<{
    entries?: Array<{ agent: PaseoAgentSnapshotLike }>;
    pageInfo?: { nextCursor?: string | null; hasMore?: boolean };
  }>;
  observeAgents(options?: Record<string, unknown>): PaseoAgentDirectoryObservation;
  fetchAgent(agentId: string): Promise<{ agent: PaseoAgentSnapshotLike } | null>;
  createAgent(options: Record<string, unknown>): Promise<PaseoAgentSnapshotLike>;
  updateAgent(agentId: string, updates: { name?: string; labels?: Record<string, string> }): Promise<void>;
  archiveAgent(agentId: string): Promise<{ archivedAt: string }>;
  fetchAgentTimeline(
    agentId: string,
    options?: Record<string, unknown>,
  ): Promise<{
    epoch?: string;
    entries?: Array<{
      item?: PaseoTimelineItemLike;
      timestamp?: string;
      seqStart?: number;
      seqEnd?: number;
    }>;
  }>;
  subscribeAgentTimeline(
    agentId: string,
    handler: (message: { type: string; payload: Record<string, unknown> }) => void,
  ): PaseoSubscriptionHandle;
  sendMessage(
    agentId: string,
    text: string,
    options?: {
      messageId?: string;
      images?: Array<{ data: string; mimeType: string }>;
    },
  ): Promise<unknown>;
  cancelAgent(agentId: string): Promise<void>;
  respondToPermission(
    agentId: string,
    requestId: string,
    response: { behavior: "allow" | "deny"; selectedActionId?: string; message?: string },
  ): Promise<void>;
  setAgentMode(agentId: string, modeId: string): Promise<unknown>;
  setAgentModel(agentId: string, modelId: string | null): Promise<void>;
  setAgentThinkingOption(agentId: string, thinkingOptionId: string | null): Promise<unknown>;
  listCommands(agentId: string): Promise<{ commands?: Array<{ name: string; description?: string }> }>;
  listUsageReports?(options?: { forceRefresh?: boolean }): Promise<{
    reports?: Array<{
      id?: string;
      sourceId?: string;
      sourceLabel?: string;
      account?: { label?: string };
      fetchedAt?: string;
      report?: {
        status?: "available" | "unavailable" | "error";
        planLabel?: string | null;
        windows?: Array<{
          id?: string;
          label?: string;
          shortLabel?: string;
          usedPct?: number | null;
          remainingPct?: number | null;
          resetsAt?: string | null;
          tone?: "default" | "ok" | "warning" | "danger";
        }>;
        balances?: Array<{
          label?: string;
          used?: number | null;
          remaining?: number | null;
          limit?: number | null;
          unit?: string;
        }>;
        details?: Array<{ label?: string; value?: string }>;
        error?: string | null;
        problem?: { kind?: string; detail?: string; status?: number };
      };
    }>;
  }>;
  listProviderUsage?(): Promise<{
    fetchedAt?: string;
    providers?: Array<{
      providerId?: string;
      displayName?: string;
      status?: "available" | "unavailable" | "error";
      planLabel?: string | null;
      sourceLabel?: string | null;
      fetchedAt?: string | null;
      windows?: Array<{
        id?: string;
        label?: string;
        shortLabel?: string;
        usedPct?: number | null;
        remainingPct?: number | null;
        resetsAt?: string | null;
        tone?: "default" | "ok" | "warning" | "danger";
      }>;
      balances?: Array<{
        label?: string;
        used?: number | null;
        remaining?: number | null;
        limit?: number | null;
        unit?: string;
      }>;
      details?: Array<{ label?: string; value?: string }>;
      error?: string | null;
    }>;
  }>;
}

export interface PaseoBridgeOptions {
  dataDir: string;
  daemonName?: string;
  identityHost?: KiteonDaemonIdentityHost;
  paseoUrl?: string;
  paseoPassword?: string;
  allowInsecureRemote?: boolean;
  defaultEngineId?: string;
  maxInitialTimelineEntries?: number;
  resubscribeRetryMs?: number;
  clientFactory?: (config: { url: string; clientId: string; password?: string }) => PaseoDaemonClientLike;
}

interface ThreadBridgeState {
  agent: PaseoAgentSnapshotLike;
  events: EventRecord[];
  latestSeq: number;
  seenToolCallIds: Set<string>;
  seenSourceSeqKeys: Set<string>;
  maxSeenSeqByEpoch: Map<string, number>;
  pendingPermissions: Map<string, PendingPermission>;
  resolvedPermissionIds: Set<string>;
  commands: SlashCommandInfo[];
  timelineSub?: PaseoSubscriptionHandle;
  hydrating?: Promise<void>;
  hydrationGeneration: number;
  isResyncing: boolean;
  resyncing?: Promise<void>;
  pendingResync: boolean;
  resubscribeTimer?: ReturnType<typeof setTimeout>;
  bufferedStreamEvents: Array<{ type: string; payload: Record<string, unknown> }>;
  hydrated: boolean;
}

function configFingerprint(agent: PaseoAgentSnapshotLike): string {
  return JSON.stringify({
    model: agent.model ?? null,
    currentModeId: agent.currentModeId ?? null,
    thinkingOptionId: agent.thinkingOptionId ?? null,
    effectiveThinkingOptionId: agent.effectiveThinkingOptionId ?? null,
    rtModel: agent.runtimeInfo?.model ?? null,
    rtModeId: agent.runtimeInfo?.modeId ?? null,
    rtThinking: agent.runtimeInfo?.thinkingOptionId ?? null,
    modes: (agent.availableModes ?? []).map((m) => m.id),
  });
}

function releaseSubscriptionHandle(sub: PaseoSubscriptionHandle): Promise<void> {
  try {
    if (typeof sub.release === "function") {
      return Promise.resolve(sub.release()).catch(() => undefined);
    }
    if (typeof sub === "function") {
      sub();
      return Promise.resolve();
    }
    if (typeof sub.stop === "function") {
      sub.stop();
    }
  } catch {
    // Ignore upstream subscription release errors
  }
  return Promise.resolve();
}

function defaultPaseoClientFactory(config: {
  url: string;
  clientId: string;
  password?: string;
}): PaseoDaemonClientLike {
  const client = new DaemonClient({
    url: config.url,
    clientId: config.clientId,
    ...(config.password ? { password: config.password } : {}),
    webSocketFactory: (url, opts) =>
      new WebSocket(url, opts?.protocols, {
        headers: opts?.headers,
        maxPayload: 64 * 1024 * 1024,
      }) as unknown as ReturnType<NonNullable<ConstructorParameters<typeof DaemonClient>[0]["webSocketFactory"]>>,
    reconnect: {
      enabled: true,
      baseDelayMs: 1_000,
      maxDelayMs: 15_000,
    },
  });
  return client as unknown as PaseoDaemonClientLike;
}

/**
 * Standalone Paseo bridge implementing `KiteonSessionBackend`.
 *
 * Connects over loopback to a local Paseo daemon (`ws://127.0.0.1:6767/ws`) via
 * the official Apache-2.0 `@getpaseo/client` SDK while exposing the standard
 * `kiteon-e2ee-v1` host contract to Kiteon mobile/desktop clients.
 */
export class PaseoBridgeBackend implements KiteonSessionBackend {
  readonly identityHost: KiteonDaemonIdentityHost;
  readonly identityStore: KiteonDaemonIdentityHost["identityStore"];
  readonly paseoUrl: string;

  private readonly client: PaseoDaemonClientLike;
  private readonly defaultEngineId?: string;
  private readonly maxInitialTimelineEntries: number;
  private readonly resubscribeRetryMs: number;
  private readonly allSubscribers = new Set<ClientSubscriber>();
  private readonly threadSubscribers = new Map<string, Set<ClientSubscriber>>();
  private readonly providers = new Map<string, PaseoProviderEntryLike>();
  private readonly threads = new Map<string, ThreadBridgeState>();
  private directoryObservation: PaseoAgentDirectoryObservation | null = null;
  private directoryUnsubscribe: (() => void) | null = null;
  private started = false;
  private shuttingDown = false;

  constructor(options: PaseoBridgeOptions) {
    this.paseoUrl = validatePaseoTargetUrl(
      options.paseoUrl ?? DEFAULT_PASEO_URL,
      options.allowInsecureRemote === true,
    );
    this.identityHost =
      options.identityHost ?? new DaemonIdentityHost(options.dataDir, options.daemonName ?? "Kiteon Paseo Host");
    this.identityStore = this.identityHost.identityStore;
    this.defaultEngineId = options.defaultEngineId?.trim() || undefined;
    this.maxInitialTimelineEntries = Math.max(
      20,
      Math.min(1_000, options.maxInitialTimelineEntries ?? DEFAULT_INITIAL_TIMELINE_ENTRIES),
    );
    this.resubscribeRetryMs = Math.max(
      10,
      Math.min(30_000, options.resubscribeRetryMs ?? DEFAULT_RESUBSCRIBE_RETRY_MS),
    );
    const factory = options.clientFactory ?? defaultPaseoClientFactory;
    const trimmedPassword = options.paseoPassword?.trim();
    this.client = factory({
      url: this.paseoUrl,
      clientId: `kiteon-bridge-${this.identityStore.daemonId}`,
      ...(trimmedPassword ? { password: trimmedPassword } : {}),
    });
  }

  // -------------------------------------------------------------------------
  // Identity & Pairing Delegation
  // -------------------------------------------------------------------------

  issuePairingToken(ttlMs = 5 * 60_000): IssuedPairingToken {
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

  // -------------------------------------------------------------------------
  // Lifecycle
  // -------------------------------------------------------------------------

  async start(): Promise<void> {
    if (this.started) return;
    if (this.shuttingDown) {
      throw createDaemonError("SHUTTING_DOWN", "Paseo bridge is shutting down");
    }
    await this.client.connect();
    try {
      await this.refreshProvidersCache();
      await this.refreshAgentsCache();
      this.startDirectoryObservation();
      this.started = true;
    } catch (err) {
      await this.client.close().catch(() => undefined);
      throw err;
    }
  }

  private assertReady(): void {
    if (this.shuttingDown) {
      throw createDaemonError("SHUTTING_DOWN", "Paseo bridge is shutting down");
    }
    if (!this.started) {
      throw createDaemonError("BACKEND_NOT_READY", "Paseo bridge has not been started");
    }
  }

  private summaryFor(state: ThreadBridgeState): ThreadSummary {
    return mapPaseoAgentToThreadSummary(state.agent, state.latestSeq, state.pendingPermissions.size);
  }

  registerConnection(sub: ClientSubscriber): void {
    this.allSubscribers.add(sub);
  }

  unregisterConnection(sub: ClientSubscriber): void {
    this.allSubscribers.delete(sub);
    for (const [threadId, set] of this.threadSubscribers.entries()) {
      if (set.delete(sub) && set.size === 0) {
        this.threadSubscribers.delete(threadId);
        void this.releaseTimelineSubscription(threadId);
      }
    }
  }

  private broadcastAll(msg: DaemonMessage): void {
    for (const sub of this.allSubscribers) {
      sub.send(msg);
    }
  }

  private broadcastThread(threadId: string, msg: DaemonMessage): void {
    const subs = this.threadSubscribers.get(threadId);
    if (!subs) return;
    for (const sub of subs) {
      sub.send(msg);
    }
  }

  private async refreshProvidersCache(): Promise<void> {
    const snap = await this.client.getProvidersSnapshot({});
    const entries = snap?.entries ?? [];
    this.providers.clear();
    for (const entry of entries) {
      if (entry && typeof entry.provider === "string" && entry.provider.length > 0) {
        this.providers.set(entry.provider, entry);
      }
    }
  }

  private async refreshAgentsCache(): Promise<void> {
    const seen = new Set<string>();
    const seenCursors = new Set<string>();
    let cursor: string | undefined;

    for (let pageIndex = 0; pageIndex < MAX_AGENT_LIST_PAGES; pageIndex += 1) {
      const res = await this.client.fetchAgents({
        filter: { includeArchived: false },
        page: {
          limit: AGENT_LIST_PAGE_LIMIT,
          ...(cursor ? { cursor } : {}),
        },
      });
      const entries = res?.entries ?? [];
      for (const item of entries) {
        if (!item?.agent || item.agent.archivedAt) continue;
        seen.add(item.agent.id);
        this.upsertAgentState(item.agent, false);
      }
      const nextCursor = res?.pageInfo?.nextCursor ?? undefined;
      if (!res?.pageInfo?.hasMore || !nextCursor || seenCursors.has(nextCursor)) {
        break;
      }
      seenCursors.add(nextCursor);
      cursor = nextCursor;
    }

    for (const existingId of Array.from(this.threads.keys())) {
      if (!seen.has(existingId)) {
        this.removeAgentState(existingId, false);
      }
    }
  }

  private startDirectoryObservation(): void {
    try {
      const obs = this.client.observeAgents({ filter: { includeArchived: false } });
      this.directoryObservation = obs;
      this.directoryUnsubscribe = obs.subscribe({
        snapshot: ({ entries }) => {
          if (this.shuttingDown) return;
          const seen = new Set<string>();
          for (const item of entries ?? []) {
            if (!item?.agent || item.agent.archivedAt) continue;
            seen.add(item.agent.id);
            this.upsertAgentState(item.agent, true);
          }
          for (const existingId of Array.from(this.threads.keys())) {
            if (!seen.has(existingId)) {
              this.removeAgentState(existingId, true);
            }
          }
        },
        update: (msg) => {
          if (this.shuttingDown || msg.type !== "agent_update") return;
          const payload = msg.payload;
          if (payload.kind === "upsert" && payload.agent && typeof payload.agent === "object") {
            const agent = payload.agent as PaseoAgentSnapshotLike;
            if (agent.archivedAt) {
              this.removeAgentState(agent.id, true);
            } else {
              this.upsertAgentState(agent, true);
            }
          } else if (payload.kind === "remove" && typeof payload.agentId === "string") {
            this.removeAgentState(payload.agentId, true);
          }
        },
        error: () => {
          // Non-fatal: reconnect or explicit list_threads will resync
        },
      });
    } catch {
      // Older Paseo hosts without directory observation still work via fetchAgents
    }
  }

  private upsertAgentState(agent: PaseoAgentSnapshotLike, broadcast: boolean): ThreadBridgeState {
    let state = this.threads.get(agent.id);
    if (!state) {
      state = {
        agent,
        events: [],
        latestSeq: 0,
        seenToolCallIds: new Set(),
        seenSourceSeqKeys: new Set(),
        maxSeenSeqByEpoch: new Map(),
        pendingPermissions: new Map(),
        resolvedPermissionIds: new Set(),
        commands: [],
        hydrationGeneration: 0,
        isResyncing: false,
        pendingResync: false,
        bufferedStreamEvents: [],
        hydrated: false,
      };
      this.threads.set(agent.id, state);
      this.syncPendingPermissionsFromSnapshot(state, false);
    } else {
      const prevTitle = state.agent.title?.trim() ?? "";
      const nextTitle = agent.title?.trim() ?? "";
      const prevCfgSig = configFingerprint(state.agent);
      const prevUsed = state.agent.lastUsage?.contextWindowUsedTokens;
      const prevMax = state.agent.lastUsage?.contextWindowMaxTokens;

      state.agent = agent;
      this.syncPendingPermissionsFromSnapshot(state, broadcast);

      if (broadcast && state.hydrated) {
        if (nextTitle && nextTitle !== prevTitle) {
          this.appendEvent(state, "session_info", { title: nextTitle }, Date.now(), true);
        }
        // Paseo v0.18 delivers live model/mode/thinking and usage changes via agent_update upserts
        if (configFingerprint(state.agent) !== prevCfgSig) {
          const cfg = this.buildConfigForState(state);
          this.appendEvent(state, "config_update", { ...cfg }, Date.now(), true);
        }
        const nextUsed = state.agent.lastUsage?.contextWindowUsedTokens;
        const nextMax = state.agent.lastUsage?.contextWindowMaxTokens;
        if (
          (typeof nextUsed === "number" || typeof nextMax === "number") &&
          (nextUsed !== prevUsed || nextMax !== prevMax)
        ) {
          this.appendEvent(
            state,
            "usage_update",
            {
              ...(typeof nextUsed === "number" ? { used: nextUsed } : {}),
              ...(typeof nextMax === "number" ? { size: nextMax } : {}),
            },
            Date.now(),
            true,
          );
        }
      }
    }

    if (broadcast) {
      this.broadcastAll({
        type: "thread_updated",
        thread: this.summaryFor(state),
      });
    }
    return state;
  }

  private removeAgentState(agentId: string, broadcast: boolean): void {
    void this.releaseTimelineSubscription(agentId);
    this.threadSubscribers.delete(agentId);
    const existed = this.threads.delete(agentId);
    if (existed && broadcast) {
      this.broadcastAll({ type: "thread_deleted", threadId: agentId });
    }
  }

  private markPermissionResolvedId(state: ThreadBridgeState, requestId: string): void {
    state.resolvedPermissionIds.add(requestId);
    if (state.resolvedPermissionIds.size > MAX_RESOLVED_PERMISSION_IDS) {
      const oldest = state.resolvedPermissionIds.values().next().value;
      if (oldest !== undefined) state.resolvedPermissionIds.delete(oldest);
    }
  }

  private syncPendingPermissionsFromSnapshot(state: ThreadBridgeState, emitEvents: boolean): void {
    const incoming = state.agent.pendingPermissions ?? [];
    const activeIds = new Set<string>();
    const now = Date.now();
    for (const perm of incoming) {
      if (!perm?.id) continue;
      activeIds.add(perm.id);
      if (!state.pendingPermissions.has(perm.id)) {
        const mapped = mapPaseoPermissionToKiteon(state.agent.id, perm, now);
        state.pendingPermissions.set(perm.id, mapped);
        if (emitEvents && state.hydrated) {
          this.appendEvent(state, "permission_request", { ...mapped }, now, true);
        }
      }
    }
    for (const existingId of Array.from(state.pendingPermissions.keys())) {
      if (!activeIds.has(existingId)) {
        state.pendingPermissions.delete(existingId);
        if (emitEvents && state.hydrated && !state.resolvedPermissionIds.has(existingId)) {
          this.markPermissionResolvedId(state, existingId);
          this.appendEvent(
            state,
            "permission_resolved",
            { requestId: existingId, outcome: "cancelled" },
            now,
            true,
          );
        }
      }
    }
  }

  // -------------------------------------------------------------------------
  // Engines & Threads
  // -------------------------------------------------------------------------

  listEngines(): EngineListResult {
    return mapPaseoProvidersToEngines(Array.from(this.providers.values()), this.defaultEngineId);
  }

  async probeEngineModels(options?: {
    engineId?: string;
    force?: boolean;
    cwd?: string;
  }): Promise<EngineListResult> {
    this.assertReady();
    if (options?.force) {
      try {
        await this.client.refreshProvidersSnapshot({
          ...(options.cwd ? { cwd: toHostOsPath(options.cwd) } : {}),
          ...(options.engineId ? { providers: [options.engineId] } : {}),
        });
      } catch {
        // Fallback to reading current snapshot even if refresh fails
      }
    }
    await this.refreshProvidersCache();
    const res = this.listEngines();
    this.broadcastAll({
      type: "engines_updated",
      engines: res.engines,
      defaultEngineId: res.defaultEngineId,
    });
    return res;
  }

  async listThreads(): Promise<ThreadSummary[]> {
    this.assertReady();
    try {
      await this.refreshAgentsCache();
    } catch {
      // Return last known threads if transient fetch error occurs
    }
    return Array.from(this.threads.values())
      .map((s) => this.summaryFor(s))
      .sort((a, b) => b.updatedAt - a.updatedAt);
  }

  async createThread(
    cwdInput: string,
    engineId?: string,
    title?: string,
    modelId?: string,
  ): Promise<ThreadSummary> {
    this.assertReady();
    const { engines, defaultEngineId } = this.listEngines();
    const chosenProvider = engineId?.trim() || defaultEngineId;
    if (!chosenProvider || (engines.length > 0 && !engines.some((e: EngineDescriptor) => e.id === chosenProvider))) {
      throw createDaemonError("UNKNOWN_ENGINE", `Unknown Paseo provider: ${chosenProvider}`);
    }
    const hostCwd = toHostOsPath(cwdInput.trim() || ".");
    const providerEntry = this.providers.get(chosenProvider);
    const chosenModel =
      modelId?.trim() ||
      providerEntry?.models?.find((m) => m.isDefault)?.id ||
      providerEntry?.models?.[0]?.id;

    const created = await this.client.createAgent({
      provider: chosenProvider,
      cwd: hostCwd,
      ...(chosenModel ? { model: chosenModel } : {}),
      ...(title?.trim() ? { title: title.trim() } : {}),
    });
    const state = this.upsertAgentState(created, true);
    return this.summaryFor(state);
  }

  async renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    this.assertReady();
    const trimmed = titleInput.trim();
    if (!trimmed) {
      throw createDaemonError("INVALID_TITLE", "Thread title must not be empty");
    }
    const state = await this.ensureThreadState(threadId);
    await this.client.updateAgent(threadId, { name: trimmed });
    state.agent = {
      ...state.agent,
      title: trimmed,
      updatedAt: new Date().toISOString(),
    };
    this.appendEvent(state, "session_info", { title: trimmed }, Date.now(), true);
    const summary = this.summaryFor(state);
    this.broadcastAll({ type: "thread_updated", thread: summary });
    return summary;
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    this.assertReady();
    await this.ensureThreadState(threadId);
    // ADR 0005: map mobile delete_thread to reversible Paseo archiveAgent so desktop sessions stay safe
    await this.client.archiveAgent(threadId);
    this.removeAgentState(threadId, true);
    return { deleted: true, threadId };
  }

  async switchEngine(
    threadId: string,
    targetEngineId: string,
    options: { modelId?: string; includeHandoffContext?: boolean; handoffNote?: string } = {},
  ): Promise<SwitchEngineResult> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    const currentProvider = state.agent.provider;
    if (targetEngineId !== currentProvider) {
      throw createDaemonError(
        "UNSUPPORTED_IN_BRIDGE",
        `Paseo binds one provider per conversation (current: ${currentProvider}). Create a new conversation with "${targetEngineId}" instead.`,
      );
    }
    if (options.modelId?.trim()) {
      const nextModel = options.modelId.trim();
      await this.client.setAgentModel(threadId, nextModel);
      state.agent = {
        ...state.agent,
        model: nextModel,
        updatedAt: new Date().toISOString(),
      };
      const cfg = this.buildConfigForState(state);
      this.appendEvent(state, "config_update", { ...cfg }, Date.now(), true);
    }
    const summary = this.summaryFor(state);
    const config = this.buildConfigForState(state);
    this.broadcastAll({ type: "thread_updated", thread: summary });
    return {
      thread: summary,
      segment: {
        segmentId: summary.activeSegmentId,
        engineId: summary.activeEngineId,
        engineSessionId: state.agent.runtimeInfo?.sessionId ?? threadId,
        cwd: summary.cwd,
        startedAt: summary.createdAt,
        ...(config.currentModelId ? { modelId: config.currentModelId } : {}),
        ...(config.currentModeId ? { modeId: config.currentModeId } : {}),
      },
      config,
    };
  }

  // -------------------------------------------------------------------------
  // Timeline Subscription & Event Translation
  // -------------------------------------------------------------------------

  async subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
  ): Promise<ThreadSyncBatchMessage> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);

    // Register subscriber and attach upstream Paseo timeline stream BEFORE
    // hydrating history so live events emitted during hydration are buffered without gaps.
    let set = this.threadSubscribers.get(threadId);
    if (!set) {
      set = new Set();
      this.threadSubscribers.set(threadId, set);
    }
    set.add(sub);

    try {
      for (let attempt = 0; attempt < 2; attempt += 1) {
        this.ensureTimelineSubscription(state);
        await this.ensureHydrated(state);
        if (this.shuttingDown) {
          throw createDaemonError("SHUTTING_DOWN", "Paseo bridge is shutting down");
        }
        if (this.threads.get(threadId) !== state) {
          throw createDaemonError("THREAD_NOT_FOUND", `Thread was removed during subscription: ${threadId}`);
        }
        if (state.hydrated && state.timelineSub) {
          break;
        }
      }
    } catch (err) {
      this.unsubscribeThread(threadId, sub);
      throw err;
    }

    // Preserve monotonic seq continuity if the bridge restarted while mobile held a higher lastSeq
    if (
      afterSeq > state.latestSeq &&
      Number.isSafeInteger(afterSeq) &&
      afterSeq <= Number.MAX_SAFE_INTEGER - 1_000_000
    ) {
      state.latestSeq = afterSeq;
    }

    const summary = this.summaryFor(state);
    const config = this.buildConfigForState(state);
    const segments = [
      {
        segmentId: summary.activeSegmentId,
        engineId: summary.activeEngineId,
        engineSessionId: state.agent.runtimeInfo?.sessionId ?? threadId,
        cwd: summary.cwd,
        startedAt: summary.createdAt,
        ...(config.currentModelId ? { modelId: config.currentModelId } : {}),
        ...(config.currentModeId ? { modeId: config.currentModeId } : {}),
      },
    ];
    const pendingPermissions = Array.from(state.pendingPermissions.values());
    const baseEnvelope: ThreadSyncBatchMessage = {
      type: "sync_batch",
      threadId,
      thread: summary,
      segments,
      events: [],
      latestSeq: state.latestSeq,
      pendingPermissions,
      config,
    };
    const baseOverheadBytes = Buffer.byteLength(JSON.stringify(baseEnvelope), "utf8");
    const eventBudgetBytes = Math.max(64 * 1024, MAX_SYNC_BATCH_BYTES - baseOverheadBytes);
    const filteredEvents = state.events.filter((e) => e.seq > afterSeq);
    const boundedEvents = boundSyncBatchEvents(filteredEvents, eventBudgetBytes);

    return {
      ...baseEnvelope,
      events: boundedEvents,
    };
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    const set = this.threadSubscribers.get(threadId);
    if (!set) return;
    set.delete(sub);
    if (set.size === 0) {
      this.threadSubscribers.delete(threadId);
      void this.releaseTimelineSubscription(threadId);
    }
  }

  private pushBufferedStreamEvent(
    state: ThreadBridgeState,
    msg: { type: string; payload: Record<string, unknown> },
  ): void {
    state.bufferedStreamEvents.push(msg);
    if (state.bufferedStreamEvents.length > MAX_BUFFERED_STREAM_EVENTS) {
      state.bufferedStreamEvents.splice(0, state.bufferedStreamEvents.length - MAX_BUFFERED_STREAM_EVENTS);
    }
  }

  private ensureTimelineSubscription(state: ThreadBridgeState): void {
    if (state.timelineSub) return;
    const threadId = state.agent.id;
    state.timelineSub = this.client.subscribeAgentTimeline(threadId, (msg) => {
      if (this.shuttingDown || this.threads.get(threadId) !== state) return;
      if (msg.type === "agent.timeline.error") {
        this.handleTimelineSubscriptionError(state);
        return;
      }
      if (msg.type === "agent.timeline.replacement" || msg.type === "agent.timeline.subscription_restored") {
        if (state.hydrated) {
          this.resyncThreadAfterReconnect(state);
        }
        return;
      }
      if (!state.hydrated || state.isResyncing) {
        this.pushBufferedStreamEvent(state, msg);
        return;
      }
      this.handleTimelineMessage(state, msg);
    });
  }

  private handleTimelineSubscriptionError(state: ThreadBridgeState): void {
    const threadId = state.agent.id;
    state.timelineSub = undefined;
    state.hydrated = false;
    state.hydrationGeneration += 1;
    state.bufferedStreamEvents.length = 0;

    if (
      this.shuttingDown ||
      this.threads.get(threadId) !== state ||
      (this.threadSubscribers.get(threadId)?.size ?? 0) === 0 ||
      state.resubscribeTimer
    ) {
      return;
    }

    const timer = setTimeout(() => {
      state.resubscribeTimer = undefined;
      if (
        this.shuttingDown ||
        this.threads.get(threadId) !== state ||
        (this.threadSubscribers.get(threadId)?.size ?? 0) === 0
      ) {
        return;
      }
      this.ensureTimelineSubscription(state);
      state.hydrated = true;
      this.resyncThreadAfterReconnect(state);
    }, this.resubscribeRetryMs);
    timer.unref?.();
    state.resubscribeTimer = timer;
  }

  private releaseTimelineSubscription(threadId: string): Promise<void> {
    const state = this.threads.get(threadId);
    if (!state) return Promise.resolve();
    if (state.resubscribeTimer) {
      clearTimeout(state.resubscribeTimer);
      state.resubscribeTimer = undefined;
    }
    // Mark unhydrated so any future re-subscription fetches events emitted while detached
    state.hydrationGeneration += 1;
    state.hydrated = false;
    state.isResyncing = false;
    state.resyncing = undefined;
    state.pendingResync = false;
    state.bufferedStreamEvents.length = 0;

    if (!state.timelineSub) return Promise.resolve();
    const sub = state.timelineSub;
    state.timelineSub = undefined;
    return releaseSubscriptionHandle(sub);
  }

  private recordOrSkipSourceEntry(
    state: ThreadBridgeState,
    epoch: string,
    seqStart: number | undefined,
    seqEnd: number | undefined,
  ): boolean {
    const effectiveEnd = seqEnd ?? seqStart;
    if (effectiveEnd !== undefined) {
      const prevMax = state.maxSeenSeqByEpoch.get(epoch);
      if (prevMax !== undefined && effectiveEnd <= prevMax) {
        return true;
      }
      const key = `${epoch}:${seqStart ?? effectiveEnd}:${effectiveEnd}`;
      if (state.seenSourceSeqKeys.has(key)) {
        return true;
      }
      state.seenSourceSeqKeys.add(key);
      if (state.seenSourceSeqKeys.size > MAX_SEEN_SOURCE_KEYS) {
        const oldest = state.seenSourceSeqKeys.values().next().value;
        if (oldest !== undefined) state.seenSourceSeqKeys.delete(oldest);
      }
      state.maxSeenSeqByEpoch.set(epoch, Math.max(prevMax ?? 0, effectiveEnd));
    }
    return false;
  }

  private applyTimelinePage(
    state: ThreadBridgeState,
    page: {
      epoch?: string;
      entries?: Array<{
        item?: PaseoTimelineItemLike;
        timestamp?: string;
        seqStart?: number;
        seqEnd?: number;
      }>;
    } | null | undefined,
    broadcast: boolean,
  ): void {
    const epoch = typeof page?.epoch === "string" ? page.epoch : "";
    for (const entry of page?.entries ?? []) {
      if (!entry?.item) continue;
      const seqStart = typeof entry.seqStart === "number" ? entry.seqStart : undefined;
      const seqEnd = typeof entry.seqEnd === "number" ? entry.seqEnd : seqStart;
      if (this.recordOrSkipSourceEntry(state, epoch, seqStart, seqEnd)) {
        continue;
      }
      const mapped = mapPaseoTimelineItemToEvent(entry.item, state.seenToolCallIds);
      if (!mapped) continue;
      this.appendEvent(
        state,
        mapped.kind,
        mapped.payload,
        parseIsoTimestampMs(entry.timestamp),
        broadcast,
        seqEnd,
      );
    }
  }

  private drainBufferedStreamEvents(state: ThreadBridgeState): void {
    while (state.bufferedStreamEvents.length > 0 && state.hydrated && !state.isResyncing && !this.shuttingDown) {
      const batch = state.bufferedStreamEvents.splice(0, state.bufferedStreamEvents.length);
      for (const msg of batch) {
        if (!state.hydrated || state.isResyncing || this.shuttingDown) break;
        this.handleTimelineMessage(state, msg);
      }
    }
  }

  private async ensureHydrated(state: ThreadBridgeState): Promise<void> {
    if (state.hydrated) return;
    if (state.hydrating) {
      await state.hydrating;
      return;
    }
    const threadId = state.agent.id;
    const gen = state.hydrationGeneration;
    const work = (async () => {
      const [freshAgent, page, cmdRes] = await Promise.all([
        this.client.fetchAgent(threadId).catch(() => null),
        this.client.fetchAgentTimeline(threadId, {
          direction: "tail",
          limit: this.maxInitialTimelineEntries,
        }),
        this.client.listCommands(threadId).catch(() => ({ commands: [] })),
      ]);
      if (
        this.shuttingDown ||
        this.threads.get(threadId) !== state ||
        state.hydrationGeneration !== gen
      ) {
        return;
      }

      if (freshAgent?.agent) {
        state.agent = freshAgent.agent;
        this.syncPendingPermissionsFromSnapshot(state, false);
      }
      if (Array.isArray(cmdRes?.commands)) {
        state.commands = cmdRes.commands
          .filter((c) => typeof c.name === "string" && c.name.trim().length > 0)
          .map((c) => ({
            name: c.name.trim(),
            ...(c.description ? { description: c.description } : {}),
          }));
      }

      this.applyTimelinePage(state, page, false);

      state.hydrated = true;
      this.drainBufferedStreamEvents(state);
    })()
      .catch((err) => {
        state.bufferedStreamEvents.length = 0;
        throw err;
      })
      .finally(() => {
        if (state.hydrating === work) {
          state.hydrating = undefined;
        }
      });

    state.hydrating = work;
    await work;
  }

  private resyncThreadAfterReconnect(state: ThreadBridgeState): void {
    if (this.shuttingDown) return;
    if (state.isResyncing) {
      state.pendingResync = true;
      return;
    }
    const threadId = state.agent.id;
    const gen = state.hydrationGeneration;
    // Mark resyncing synchronously BEFORE starting async fetches so any live stream
    // event arriving before the first await is buffered rather than advancing maxSeenSeq.
    state.isResyncing = true;
    const task = (async () => {
      do {
        state.pendingResync = false;
        const [freshAgent, page] = await Promise.all([
          this.client.fetchAgent(threadId).catch(() => null),
          this.client
            .fetchAgentTimeline(threadId, {
              direction: "tail",
              limit: RECONNECT_RESYNC_TIMELINE_ENTRIES,
            })
            .catch(() => null),
        ]);
        if (
          this.shuttingDown ||
          this.threads.get(threadId) !== state ||
          state.hydrationGeneration !== gen
        ) {
          return;
        }
        if (freshAgent?.agent) {
          this.upsertAgentState(freshAgent.agent, true);
        }
        if (page) {
          this.applyTimelinePage(state, page, true);
        }
        if (!freshAgent?.agent) {
          this.broadcastAll({
            type: "thread_updated",
            thread: this.summaryFor(state),
          });
        }
      } while (
        state.pendingResync &&
        !this.shuttingDown &&
        this.threads.get(threadId) === state &&
        state.hydrationGeneration === gen
      );
    })()
      .catch(() => undefined)
      .finally(() => {
        if (state.resyncing === task) {
          state.resyncing = undefined;
          state.isResyncing = false;
          if (
            !this.shuttingDown &&
            this.threads.get(threadId) === state &&
            state.hydrationGeneration === gen
          ) {
            this.drainBufferedStreamEvents(state);
          }
        }
      });
    state.resyncing = task;
  }

  private appendEvent(
    state: ThreadBridgeState,
    kind: EventRecord["kind"],
    payload: Record<string, unknown>,
    ts = Date.now(),
    broadcast = true,
    sourceSeqEnd?: number,
  ): EventRecord {
    const seq =
      typeof sourceSeqEnd === "number" && Number.isSafeInteger(sourceSeqEnd) && sourceSeqEnd > 0
        ? Math.max(state.latestSeq + 1, sourceSeqEnd)
        : state.latestSeq + 1;
    state.latestSeq = seq;
    const record: EventRecord = {
      seq,
      ts,
      threadId: state.agent.id,
      segmentId: segmentIdForAgent(state.agent.id),
      kind,
      payload,
    };
    state.events.push(record);
    if (state.events.length > MAX_CACHED_EVENTS_PER_THREAD) {
      state.events.splice(0, state.events.length - MAX_CACHED_EVENTS_PER_THREAD);
    }
    if (broadcast) {
      this.broadcastThread(state.agent.id, { type: "event", event: record });
    }
    return record;
  }

  private handleTimelineMessage(
    state: ThreadBridgeState,
    msg: { type: string; payload: Record<string, unknown> },
  ): void {
    const threadId = state.agent.id;
    if (msg.type === "agent.timeline.error") {
      this.handleTimelineSubscriptionError(state);
      return;
    }
    if (msg.type === "agent.timeline.replacement" || msg.type === "agent.timeline.subscription_restored") {
      this.resyncThreadAfterReconnect(state);
      return;
    }

    if (msg.type !== "agent_stream") return;
    const payload = msg.payload;
    const event = payload.event as Record<string, unknown> | undefined;
    if (!event || typeof event.type !== "string") return;

    const ts = parseIsoTimestampMs(typeof payload.timestamp === "string" ? payload.timestamp : undefined);
    const epoch = typeof payload.epoch === "string" ? payload.epoch : "";
    const streamSeq = typeof payload.seq === "number" ? payload.seq : undefined;

    switch (event.type) {
      case "timeline": {
        if (streamSeq !== undefined && this.recordOrSkipSourceEntry(state, epoch, streamSeq, streamSeq)) {
          return;
        }
        const item = event.item as PaseoTimelineItemLike | undefined;
        if (!item) return;
        const mapped = mapPaseoTimelineItemToEvent(item, state.seenToolCallIds);
        if (!mapped) return;
        this.appendEvent(state, mapped.kind, mapped.payload, ts, true, streamSeq);
        return;
      }
      case "turn_started": {
        state.agent = { ...state.agent, status: "running", updatedAt: new Date(ts).toISOString() };
        this.broadcastAll({
          type: "thread_updated",
          thread: this.summaryFor(state),
        });
        return;
      }
      case "turn_completed":
      case "turn_canceled": {
        const usage = event.usage as PaseoAgentSnapshotLike["lastUsage"] | undefined;
        if (usage && typeof usage === "object") {
          state.agent = { ...state.agent, lastUsage: usage };
          if (
            typeof usage.contextWindowUsedTokens === "number" ||
            typeof usage.contextWindowMaxTokens === "number"
          ) {
            this.appendEvent(
              state,
              "usage_update",
              {
                ...(typeof usage.contextWindowUsedTokens === "number"
                  ? { used: usage.contextWindowUsedTokens }
                  : {}),
                ...(typeof usage.contextWindowMaxTokens === "number"
                  ? { size: usage.contextWindowMaxTokens }
                  : {}),
              },
              ts,
              true,
            );
          }
        }
        state.pendingPermissions.clear();
        state.agent = { ...state.agent, status: "idle", updatedAt: new Date(ts).toISOString() };
        this.appendEvent(
          state,
          "turn_completed",
          {
            stopReason: event.type === "turn_canceled" ? "cancelled" : "end_turn",
            ...(usage ? { usage } : {}),
          },
          ts,
          true,
        );
        this.broadcastAll({
          type: "thread_updated",
          thread: this.summaryFor(state),
        });
        return;
      }
      case "turn_failed": {
        const errText =
          typeof event.error === "string" && event.error.trim().length > 0
            ? clipStringBounded(event.error, 4096)
            : "Turn failed";
        state.pendingPermissions.clear();
        state.agent = { ...state.agent, status: "error", updatedAt: new Date(ts).toISOString() };
        this.appendEvent(
          state,
          "error",
          { code: typeof event.code === "string" ? event.code : "TURN_FAILED", message: errText },
          ts,
          true,
        );
        this.broadcastAll({
          type: "thread_updated",
          thread: this.summaryFor(state),
        });
        return;
      }
      case "usage_updated": {
        const usage = event.usage as PaseoAgentSnapshotLike["lastUsage"] | undefined;
        if (!usage || typeof usage !== "object") return;
        state.agent = { ...state.agent, lastUsage: usage };
        this.appendEvent(
          state,
          "usage_update",
          {
            ...(typeof usage.contextWindowUsedTokens === "number" ? { used: usage.contextWindowUsedTokens } : {}),
            ...(typeof usage.contextWindowMaxTokens === "number" ? { size: usage.contextWindowMaxTokens } : {}),
          },
          ts,
          true,
        );
        return;
      }
      case "permission_requested": {
        const req = event.request as { id?: string } | undefined;
        if (!req?.id) return;
        const pending = mapPaseoPermissionToKiteon(threadId, req as Parameters<typeof mapPaseoPermissionToKiteon>[1], ts);
        state.pendingPermissions.set(pending.requestId, pending);
        this.appendEvent(state, "permission_request", { ...pending }, ts, true);
        this.broadcastAll({
          type: "thread_updated",
          thread: this.summaryFor(state),
        });
        return;
      }
      case "permission_resolved": {
        const requestId = typeof event.requestId === "string" ? event.requestId : "";
        if (!requestId) return;
        const alreadyEmitted = state.resolvedPermissionIds.has(requestId);
        state.pendingPermissions.delete(requestId);
        if (!alreadyEmitted) {
          this.markPermissionResolvedId(state, requestId);
          const resolution = event.resolution as { behavior?: string; selectedActionId?: string } | undefined;
          this.appendEvent(
            state,
            "permission_resolved",
            {
              requestId,
              outcome: resolution?.behavior === "deny" ? "cancelled" : "selected",
              ...(resolution?.selectedActionId ? { optionId: resolution.selectedActionId } : {}),
            },
            ts,
            true,
          );
        }
        this.broadcastAll({
          type: "thread_updated",
          thread: this.summaryFor(state),
        });
        return;
      }
      case "mode_changed": {
        const modeId = typeof event.currentModeId === "string" ? event.currentModeId : null;
        const availableModes = Array.isArray(event.availableModes)
          ? (event.availableModes as PaseoAgentSnapshotLike["availableModes"])
          : state.agent.availableModes;
        state.agent = { ...state.agent, currentModeId: modeId, availableModes };
        const cfg = this.buildConfigForState(state);
        this.appendEvent(state, "config_update", { ...cfg }, ts, true);
        return;
      }
      case "model_changed": {
        const runtimeInfo = event.runtimeInfo as PaseoAgentSnapshotLike["runtimeInfo"] | undefined;
        state.agent = {
          ...state.agent,
          ...(runtimeInfo ? { runtimeInfo } : {}),
          ...(runtimeInfo?.model !== undefined ? { model: runtimeInfo.model } : {}),
          ...(runtimeInfo?.thinkingOptionId !== undefined
            ? { thinkingOptionId: runtimeInfo.thinkingOptionId }
            : {}),
        };
        const cfg = this.buildConfigForState(state);
        this.appendEvent(state, "config_update", { ...cfg }, ts, true);
        return;
      }
      case "thinking_option_changed": {
        const thinkingOptionId =
          typeof event.thinkingOptionId === "string" ? event.thinkingOptionId : null;
        state.agent = { ...state.agent, thinkingOptionId };
        const cfg = this.buildConfigForState(state);
        this.appendEvent(state, "config_update", { ...cfg }, ts, true);
        return;
      }
      default:
        return;
    }
  }

  // -------------------------------------------------------------------------
  // Prompt, Cancel, Permissions & Config Controls
  // -------------------------------------------------------------------------

  async sendPrompt(
    threadId: string,
    text: string,
    clientMessageId?: string,
    attachments?: PromptImageAttachment[],
  ): Promise<{ accepted: true }> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    const images =
      attachments && attachments.length > 0
        ? attachments.map((att) => ({ data: att.data, mimeType: att.mimeType }))
        : undefined;
    await this.client.sendMessage(threadId, text, {
      ...(clientMessageId ? { messageId: clientMessageId } : {}),
      ...(images ? { images } : {}),
    });
    state.agent = {
      ...state.agent,
      status: "running",
      updatedAt: new Date().toISOString(),
    };
    this.broadcastAll({
      type: "thread_updated",
      thread: this.summaryFor(state),
    });
    return { accepted: true };
  }

  async cancelTurn(threadId: string): Promise<{ cancelled: boolean }> {
    this.assertReady();
    const state = this.threads.get(threadId);
    if (!state) return { cancelled: false };
    await this.client.cancelAgent(threadId);
    return { cancelled: true };
  }

  async replyPermission(
    threadId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    _resolvedByClientId: string,
  ): Promise<{ resolved: true }> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    let pending = state.pendingPermissions.get(requestId);
    if (!pending) {
      const fresh = await this.client.fetchAgent(threadId).catch(() => null);
      if (fresh?.agent) {
        state.agent = fresh.agent;
        this.syncPendingPermissionsFromSnapshot(state, false);
        pending = state.pendingPermissions.get(requestId);
      }
    }
    if (!pending) {
      throw createDaemonError("ALREADY_RESOLVED", `Permission request ${requestId} is no longer pending`);
    }
    const response = mapKiteonPermissionReplyToPaseo(outcome, optionId, pending);
    await this.client.respondToPermission(threadId, requestId, response);
    state.pendingPermissions.delete(requestId);
    this.markPermissionResolvedId(state, requestId);
    this.appendEvent(
      state,
      "permission_resolved",
      {
        requestId,
        outcome,
        ...(outcome === "selected" && optionId ? { optionId } : {}),
      },
      Date.now(),
      true,
    );
    this.broadcastAll({
      type: "thread_updated",
      thread: this.summaryFor(state),
    });
    return { resolved: true };
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    await this.client.setAgentMode(threadId, modeId);
    state.agent = { ...state.agent, currentModeId: modeId };
    const cfg = this.buildConfigForState(state);
    this.appendEvent(state, "config_update", { ...cfg }, Date.now(), true);
    return cfg;
  }

  async setConfigOption(
    threadId: string,
    configId: string,
    value: string,
  ): Promise<SessionConfigSnapshot> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    if (configId === "mode") {
      return this.setMode(threadId, value);
    }
    if (configId === "model") {
      await this.client.setAgentModel(threadId, value);
      state.agent = { ...state.agent, model: value };
    } else if (configId === "thought_level") {
      await this.client.setAgentThinkingOption(threadId, value);
      state.agent = { ...state.agent, thinkingOptionId: value };
    } else {
      throw createDaemonError("UNSUPPORTED_CONFIG_OPTION", `Unsupported config option in Paseo bridge: ${configId}`);
    }
    const cfg = this.buildConfigForState(state);
    this.appendEvent(state, "config_update", { ...cfg }, Date.now(), true);
    return cfg;
  }

  async getUsage(options?: { forceRefresh?: boolean }): Promise<UsageReportSnapshot> {
    this.assertReady();
    const now = Date.now();
    let activeThreads = 0;
    const byEngine = Object.create(null) as Record<string, number>;
    for (const state of this.threads.values()) {
      const summary = this.summaryFor(state);
      if (summary.status === "running" || summary.status === "waiting_permission") {
        activeThreads += 1;
      }
      const eng = (summary.activeEngineId || "paseo").trim() || "paseo";
      byEngine[eng] = (byEngine[eng] ?? 0) + 1;
    }
    const localSummary = {
      activeThreads,
      totalThreads: this.threads.size,
      byEngine: { ...byEngine },
    };

    const providers: UsageProviderReport[] = [];
    const seenIds = new Set<string>();
    const nonEmptyStr = (v: unknown): string => (typeof v === "string" ? v.trim() : "");

    const normalizeWindows = (
      rawWindows?: Array<{
        id?: string;
        label?: string;
        shortLabel?: string;
        usedPct?: number | null;
        remainingPct?: number | null;
        resetsAt?: string | null;
        tone?: "default" | "ok" | "warning" | "danger";
      }>,
    ): UsageWindowMetric[] => {
      if (!Array.isArray(rawWindows)) return [];
      const out: UsageWindowMetric[] = [];
      for (const w of rawWindows) {
        if (out.length >= 12) break;
        if (!w || typeof w !== "object") continue;
        const rawLabel = nonEmptyStr(w.label) || nonEmptyStr(w.shortLabel);
        if (!rawLabel) continue;
        const usedNum = typeof w.usedPct === "number" && Number.isFinite(w.usedPct) ? Math.min(100, Math.max(0, w.usedPct)) : undefined;
        const remNum = typeof w.remainingPct === "number" && Number.isFinite(w.remainingPct) ? Math.min(100, Math.max(0, w.remainingPct)) : undefined;
        const usedPercent = usedNum !== undefined
          ? Math.round(usedNum * 10) / 10
          : remNum !== undefined
            ? Math.round((100 - remNum) * 10) / 10
            : undefined;
        const remainingPercent = remNum !== undefined
          ? Math.round(remNum * 10) / 10
          : usedNum !== undefined
            ? Math.round((100 - usedNum) * 10) / 10
            : undefined;
        if (usedPercent === undefined && remainingPercent === undefined) continue;
        const tone = w.tone === "ok" || w.tone === "warning" || w.tone === "danger" ? w.tone : "default";
        const winId = nonEmptyStr(w.id) || `win_${out.length}`;
        const resetsAt = nonEmptyStr(w.resetsAt);
        out.push({
          id: clipStringBounded(winId, 64),
          label: clipStringBounded(rawLabel, 80),
          ...(usedPercent !== undefined ? { usedPercent } : {}),
          ...(remainingPercent !== undefined ? { remainingPercent } : {}),
          ...(resetsAt ? { resetsAt: clipStringBounded(resetsAt, 64) } : {}),
          tone,
        });
      }
      return out;
    };

    const normalizeNotes = (
      balances?: Array<{ label?: string; used?: number | null; remaining?: number | null; limit?: number | null; unit?: string }>,
      details?: Array<{ label?: string; value?: string }>,
    ): string[] => {
      const notes: string[] = [];
      if (Array.isArray(balances)) {
        for (const b of balances) {
          if (notes.length >= 6 || !b || typeof b !== "object") break;
          const label = nonEmptyStr(b.label);
          const unit = nonEmptyStr(b.unit);
          const fmt = (v: number): string => (unit === "usd" ? `$${v.toFixed(2)}` : `${Math.round(v * 10) / 10}${unit ? ` ${unit}` : ""}`);
          if (typeof b.remaining === "number" && Number.isFinite(b.remaining)) {
            const limitPart = typeof b.limit === "number" && Number.isFinite(b.limit) && b.limit > 0 ? ` / ${fmt(b.limit)}` : "";
            notes.push(clipStringBounded(`${label ? `${label}: ` : ""}${fmt(b.remaining)}${limitPart}`, 120));
          } else if (typeof b.used === "number" && Number.isFinite(b.used)) {
            const limitPart = typeof b.limit === "number" && Number.isFinite(b.limit) && b.limit > 0 ? ` / ${fmt(b.limit)}` : "";
            notes.push(clipStringBounded(`${label ? `${label}: ` : ""}${fmt(b.used)}${limitPart}`, 120));
          }
        }
      }
      if (Array.isArray(details)) {
        for (const d of details) {
          if (notes.length >= 6 || !d || typeof d !== "object") break;
          const dLabel = nonEmptyStr(d.label);
          const dVal = nonEmptyStr(d.value);
          if (dLabel && dVal) {
            notes.push(clipStringBounded(`${dLabel}: ${dVal}`, 120));
          }
        }
      }
      return notes;
    };

    if (typeof this.client.listUsageReports === "function") {
      try {
        const res = await this.client.listUsageReports({ forceRefresh: Boolean(options?.forceRefresh) });
        const rawReports = Array.isArray(res?.reports) ? res.reports : [];
        for (const entry of rawReports) {
          if (providers.length >= 32) break;
          try {
            if (!entry || typeof entry !== "object" || !entry.report || typeof entry.report !== "object") continue;
            const rawId = nonEmptyStr(entry.id) || nonEmptyStr(entry.sourceId) || `usage_${providers.length}`;
            const id = clipStringBounded(rawId, 96);
            if (!id || seenIds.has(id)) continue;
            seenIds.add(id);
            const providerId = clipStringBounded(nonEmptyStr(entry.sourceId) || id, 64);
            const displayName = clipStringBounded(nonEmptyStr(entry.sourceLabel) || providerId, 96);
            const rep = entry.report;
            const status = rep.status === "available" || rep.status === "error" ? rep.status : "unavailable";
            const windows = status === "available" ? normalizeWindows(rep.windows) : [];
            const notes = status === "available" ? normalizeNotes(rep.balances, rep.details) : [];
            let errMsg: string | undefined;
            const repErr = nonEmptyStr(rep.error);
            if (status === "error" && repErr) {
              errMsg = clipStringBounded(repErr, 160);
            } else if (status === "unavailable" && rep.problem && typeof rep.problem === "object") {
              const probDetail = nonEmptyStr(rep.problem.detail);
              if (rep.problem.kind === "expired") errMsg = "Session credentials expired";
              else if (rep.problem.kind === "rejected") errMsg = `Rejected (${rep.problem.status ?? "auth"})`;
              else if (probDetail) {
                errMsg = clipStringBounded(probDetail, 160);
              }
            }
            const entryFetchedAt = typeof entry.fetchedAt === "string" ? parseIsoTimestampMs(entry.fetchedAt) : undefined;
            const planLabel = nonEmptyStr(rep.planLabel);
            const accountLabel = entry.account && typeof entry.account === "object" ? nonEmptyStr(entry.account.label) : "";
            providers.push({
              id,
              providerId,
              displayName,
              ...(planLabel ? { planLabel: clipStringBounded(planLabel, 64) } : {}),
              ...(accountLabel ? { accountLabel: clipStringBounded(accountLabel, 64) } : {}),
              status,
              windows,
              ...(notes.length > 0 ? { notes } : {}),
              ...(errMsg ? { error: errMsg } : {}),
              ...(entryFetchedAt ? { fetchedAt: entryFetchedAt } : {}),
            });
          } catch {
            // Skip malformed report entry without discarding sibling providers
          }
        }
      } catch {
        // Fall through to legacy listProviderUsage() on older Paseo daemons
      }
    }

    if (providers.length === 0 && typeof this.client.listProviderUsage === "function") {
      try {
        const res = await this.client.listProviderUsage();
        const rawProviders = Array.isArray(res?.providers) ? res.providers : [];
        for (const p of rawProviders) {
          if (providers.length >= 32) break;
          try {
            if (!p || typeof p !== "object") continue;
            const providerId = clipStringBounded(nonEmptyStr(p.providerId) || `provider_${providers.length}`, 64);
            if (!providerId || seenIds.has(providerId)) continue;
            seenIds.add(providerId);
            const displayName = clipStringBounded(nonEmptyStr(p.displayName) || providerId, 96);
            const status = p.status === "available" || p.status === "error" ? p.status : "unavailable";
            const windows = normalizeWindows(p.windows);
            const notes = normalizeNotes(p.balances, p.details);
            const entryFetchedAt = typeof p.fetchedAt === "string" ? parseIsoTimestampMs(p.fetchedAt) : undefined;
            const planLabel = nonEmptyStr(p.planLabel);
            const accountLabel = nonEmptyStr(p.sourceLabel);
            const errStr = nonEmptyStr(p.error);
            providers.push({
              id: providerId,
              providerId,
              displayName,
              ...(planLabel ? { planLabel: clipStringBounded(planLabel, 64) } : {}),
              ...(accountLabel ? { accountLabel: clipStringBounded(accountLabel, 64) } : {}),
              status,
              windows,
              ...(notes.length > 0 ? { notes } : {}),
              ...(errStr ? { error: clipStringBounded(errStr, 160) } : {}),
              ...(entryFetchedAt ? { fetchedAt: entryFetchedAt } : {}),
            });
          } catch {
            // Skip malformed legacy provider entry
          }
        }
      } catch {
        // Best-effort: return localSummary when Paseo host does not expose provider usage
      }
    }

    return {
      fetchedAt: now,
      source: "paseo",
      providers,
      localSummary,
    };
  }

  async shutdown(): Promise<void> {
    this.shuttingDown = true;
    const releases: Promise<void>[] = [];
    for (const threadId of Array.from(this.threads.keys())) {
      releases.push(this.releaseTimelineSubscription(threadId));
    }
    try {
      this.directoryUnsubscribe?.();
    } catch {
      // ignore
    }
    this.directoryUnsubscribe = null;
    if (this.directoryObservation) {
      const obs = this.directoryObservation;
      this.directoryObservation = null;
      releases.push(obs.release().catch(() => undefined));
    }
    await Promise.allSettled(releases);
    this.threadSubscribers.clear();
    this.allSubscribers.clear();
    await this.client.close().catch(() => undefined);
  }

  // -------------------------------------------------------------------------
  // Helpers
  // -------------------------------------------------------------------------

  private async ensureThreadState(threadId: string): Promise<ThreadBridgeState> {
    const existing = this.threads.get(threadId);
    if (existing) return existing;
    const fetched = await this.client.fetchAgent(threadId);
    if (!fetched?.agent || fetched.agent.archivedAt) {
      throw createDaemonError("THREAD_NOT_FOUND", `Thread not found in Paseo: ${threadId}`);
    }
    return this.upsertAgentState(fetched.agent, false);
  }

  private buildConfigForState(state: ThreadBridgeState): SessionConfigSnapshot {
    return buildSessionConfigFromAgent(
      state.agent,
      this.providers.get(state.agent.provider),
      state.commands,
    );
  }
}

export async function createPaseoBridgeBackend(options: PaseoBridgeOptions): Promise<PaseoBridgeBackend> {
  const backend = new PaseoBridgeBackend(options);
  await backend.start();
  return backend;
}
