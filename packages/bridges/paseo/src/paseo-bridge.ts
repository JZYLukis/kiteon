import crypto from "node:crypto";
import {
  ClientSubscriber,
  createDaemonError,
  CreateWorkspaceOptions,
  DaemonIdentityHost,
  EngineListResult,
  IssuedPairingToken,
  KiteonDaemonIdentityHost,
  KiteonSessionBackend,
  PermissionReplyExtra,
  SwitchEngineResult,
  ThreadSyncBatchMessage,
} from "@kiteon/daemon";
import {
  BackendCapabilitiesSnapshot,
  DaemonMessage,
  EngineDescriptor,
  EventRecord,
  PromptImageAttachment,
  SessionConfigSnapshot,
  ThreadHistoryPage,
  ThreadSummary,
  toHostOsPath,
  UsageReportSnapshot,
  WorkspaceDescriptor,
  WorkspaceDirectorySnapshot,
} from "@kiteon/protocol";
import {
  AGENT_LIST_PAGE_LIMIT,
  AppendEventFn,
  configFingerprint,
  DEFAULT_DIRECTORY_CACHE_TTL_MS,
  DEFAULT_ENRICHMENT_GRACE_MS,
  DEFAULT_INITIAL_TIMELINE_ENTRIES,
  DEFAULT_MAX_WARM_UNSUBSCRIBED_THREADS,
  DEFAULT_PASEO_URL,
  DEFAULT_RESUBSCRIBE_RETRY_MS,
  DEFAULT_STALE_SNAPSHOT_GRACE_MS,
  DEFAULT_WARM_UNSUBSCRIBE_TTL_MS,
  defaultPaseoClientFactory,
  MAX_AGENT_LIST_PAGES,
  PaseoAgentDirectoryObservation,
  PaseoBridgeOptions,
  PaseoDaemonClientLike,
  PaseoEventObservation,
  ThreadBridgeState,
} from "./paseo-bridge-types.js";
import { appendThreadEvent, fetchPaseoThreadHistory, scheduleSnapshotPersist } from "./paseo-history.js";
import {
  executeReplyPermission,
  PaseoPermissionHooks,
  recordPendingPermission,
  resolvePendingPermissionFromHost,
  syncPendingPermissionsFromSnapshot,
} from "./paseo-permissions.js";
import { handleProviderSubagentUpdate } from "./paseo-subagents.js";
import { PaseoTimelineController } from "./paseo-timeline.js";
import { buildPaseoCapabilitiesSnapshot, buildPaseoUsageReport } from "./paseo-usage.js";
import { PaseoWorkspaceManager } from "./paseo-workspaces.js";
import { TimelineSnapshotStore } from "./timeline-snapshot-store.js";
import {
  buildSessionConfigFromAgent,
  clipLabelBounded,
  isVisiblePaseoWorkspace,
  mapPaseoAgentToThreadSummary,
  mapPaseoProvidersToEngines,
  mapPaseoStatusToKiteon,
  parseIsoTimestampMs,
  PaseoAgentSnapshotLike,
  PaseoPermissionRequestLike,
  PaseoProviderEntryLike,
  validatePaseoTargetUrl,
} from "./translator.js";

export {
  DEFAULT_PASEO_URL,
  type PaseoAgentDirectoryObservation,
  type PaseoBridgeOptions,
  type PaseoDaemonClientLike,
  type PaseoEventObservation,
  type PaseoSubscriptionHandle,
  type PaseoWorkspaceDirectoryObservation,
} from "./paseo-bridge-types.js";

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

  private readonly bridgeInstanceId = crypto.randomBytes(6).toString("hex");
  private readonly client: PaseoDaemonClientLike;
  private readonly defaultEngineId?: string;
  private readonly maxInitialTimelineEntries: number;
  private readonly resubscribeRetryMs: number;
  private readonly enrichmentGraceMs: number;
  private readonly staleSnapshotGraceMs: number;
  private readonly directoryCacheTtlMs: number;
  private readonly warmUnsubscribeTtlMs: number;
  private readonly maxWarmUnsubscribedThreads: number;
  private readonly snapshotStore: TimelineSnapshotStore | null;
  private readonly allSubscribers = new Set<ClientSubscriber>();
  private readonly threadSubscribers = new Map<string, Set<ClientSubscriber>>();
  private readonly providers = new Map<string, PaseoProviderEntryLike>();
  private readonly threads = new Map<string, ThreadBridgeState>();
  private readonly workspaceManager: PaseoWorkspaceManager;
  private readonly timeline: PaseoTimelineController;
  private readonly permissionHooks: PaseoPermissionHooks;
  private readonly appendEventHooks: {
    broadcastThread: (threadId: string, msg: DaemonMessage) => void;
    scheduleSnapshotPersist: (state: ThreadBridgeState) => void;
  };
  private readonly boundAppendEvent: AppendEventFn;

  private agentsRefreshInFlight: { epoch: number; promise: Promise<void> } | null = null;
  private providersRefreshInFlight: Promise<void> | null = null;
  private directoryObservation: PaseoAgentDirectoryObservation | null = null;
  private directoryUnsubscribe: (() => void) | null = null;
  private directoryObservationHealthy = false;
  private directoryObsRetryTimer?: ReturnType<typeof setTimeout>;
  private lastAgentsRefreshAt = 0;
  private subagentsObservation: PaseoEventObservation | null = null;
  private subagentsUnsubscribe: (() => void) | null = null;
  private providerUsageSupport: "native" | "partial" = "partial";
  private commandsSupported = false;
  private agentMutationEpoch = 0;
  private started = false;
  private startInFlight: Promise<void> | null = null;
  private shuttingDown = false;

  constructor(options: PaseoBridgeOptions) {
    this.paseoUrl = validatePaseoTargetUrl(options.paseoUrl ?? DEFAULT_PASEO_URL, options.allowInsecureRemote === true);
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
    this.enrichmentGraceMs = Math.max(0, Math.min(5_000, options.enrichmentGraceMs ?? DEFAULT_ENRICHMENT_GRACE_MS));
    this.staleSnapshotGraceMs = Math.max(
      0,
      Math.min(5_000, options.staleSnapshotGraceMs ?? DEFAULT_STALE_SNAPSHOT_GRACE_MS),
    );
    this.directoryCacheTtlMs = Math.max(
      0,
      Math.min(60_000, options.directoryCacheTtlMs ?? DEFAULT_DIRECTORY_CACHE_TTL_MS),
    );
    this.warmUnsubscribeTtlMs = Math.max(
      0,
      Math.min(600_000, options.warmUnsubscribeTtlMs ?? DEFAULT_WARM_UNSUBSCRIBE_TTL_MS),
    );
    this.maxWarmUnsubscribedThreads = Math.max(
      0,
      Math.min(32, options.maxWarmUnsubscribedThreads ?? DEFAULT_MAX_WARM_UNSUBSCRIBED_THREADS),
    );
    this.snapshotStore =
      options.timelineSnapshotCacheEnabled !== false && options.dataDir?.trim()
        ? new TimelineSnapshotStore({ dataDir: options.dataDir })
        : null;
    const factory = options.clientFactory ?? defaultPaseoClientFactory;
    const trimmedPassword = options.paseoPassword?.trim();
    this.client = factory({
      url: this.paseoUrl,
      clientId: `kiteon-bridge-${this.identityStore.daemonId}`,
      ...(trimmedPassword ? { password: trimmedPassword } : {}),
    });
    this.providerUsageSupport =
      typeof this.client.listUsageReports === "function" || typeof this.client.listProviderUsage === "function"
        ? "native"
        : "partial";
    this.commandsSupported = typeof this.client.listCommands === "function";

    this.appendEventHooks = {
      broadcastThread: (threadId, msg) => this.broadcastThread(threadId, msg),
      scheduleSnapshotPersist: (target) => scheduleSnapshotPersist(target, this.snapshotStore, this.shuttingDown),
    };

    this.boundAppendEvent = (state, kind, payload, ts = Date.now(), broadcast = true, sourceSeqEnd?: number) =>
      this.appendEvent(state, kind, payload, ts, broadcast, sourceSeqEnd);

    this.permissionHooks = {
      bumpAgentMutationEpoch: () => {
        this.agentMutationEpoch += 1;
      },
      appendEvent: this.boundAppendEvent,
      broadcastAll: (msg) => this.broadcastAll(msg),
      summaryFor: (state) => this.summaryFor(state),
    };

    this.workspaceManager = new PaseoWorkspaceManager({
      client: this.client,
      threads: this.threads,
      resubscribeRetryMs: this.resubscribeRetryMs,
      directoryCacheTtlMs: this.directoryCacheTtlMs,
      isShuttingDown: () => this.shuttingDown,
      assertReady: () => this.assertReady(),
      summaryFor: (state) => this.summaryFor(state),
      broadcastAll: (msg) => this.broadcastAll(msg),
      removeAgentState: (agentId, broadcast) => this.removeAgentState(agentId, broadcast),
    });

    this.timeline = new PaseoTimelineController({
      bridgeInstanceId: this.bridgeInstanceId,
      client: this.client,
      threads: this.threads,
      threadSubscribers: this.threadSubscribers,
      snapshotStore: this.snapshotStore,
      maxInitialTimelineEntries: this.maxInitialTimelineEntries,
      resubscribeRetryMs: this.resubscribeRetryMs,
      enrichmentGraceMs: this.enrichmentGraceMs,
      staleSnapshotGraceMs: this.staleSnapshotGraceMs,
      warmUnsubscribeTtlMs: this.warmUnsubscribeTtlMs,
      maxWarmUnsubscribedThreads: this.maxWarmUnsubscribedThreads,
      isShuttingDown: () => this.shuttingDown,
      assertReady: () => this.assertReady(),
      setCommandsSupported: (supported) => {
        this.commandsSupported = supported;
      },
      bumpAgentMutationEpoch: () => {
        this.agentMutationEpoch += 1;
      },
      summaryFor: (state) => this.summaryFor(state),
      buildConfigForState: (state) => this.buildConfigForState(state),
      ensureThreadState: (threadId) => this.ensureThreadState(threadId),
      upsertAgentState: (agent, broadcast, emitHydratedEvents) =>
        this.upsertAgentState(agent, broadcast, emitHydratedEvents),
      broadcastAll: (msg) => this.broadcastAll(msg),
      broadcastThread: (threadId, msg) => this.broadcastThread(threadId, msg),
      appendEvent: this.boundAppendEvent,
      permissionHooks: this.permissionHooks,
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

  verifyAndConsumePairingProof(candidateTokenId: string, transcriptHash: Uint8Array, proofBytes: Uint8Array): boolean {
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
    if (this.startInFlight) {
      return this.startInFlight;
    }
    const task = (async () => {
      await this.client.connect();
      try {
        const checkNotShuttingDown = () => {
          if (this.shuttingDown) {
            throw createDaemonError("SHUTTING_DOWN", "Paseo bridge is shutting down");
          }
        };
        checkNotShuttingDown();
        await Promise.all([
          this.refreshProvidersCache(),
          this.workspaceManager.refreshProjectsCache(),
          this.refreshWorkspacesCache(),
          this.refreshAgentsCache(),
        ]);
        checkNotShuttingDown();
        this.startDirectoryObservation();
        if (this.workspaceManager.isSupported) {
          this.workspaceManager.startWorkspaceObservation();
        }
        this.startProviderSubagentsObservation();
        this.started = true;
      } catch (err) {
        await this.client.close().catch(() => undefined);
        throw err;
      }
    })().finally(() => {
      if (this.startInFlight === task) {
        this.startInFlight = null;
      }
    });
    this.startInFlight = task;
    return task;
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
    const wsId = state.agent.workspaceId?.trim();
    const ws = wsId ? this.workspaceManager.getWorkspace(wsId) : undefined;
    const proj = ws?.projectId ? this.workspaceManager.getProject(ws.projectId) : undefined;
    return mapPaseoAgentToThreadSummary(state.agent, state.latestSeq, state.pendingPermissions.size, ws, proj);
  }

  registerConnection(sub: ClientSubscriber): void {
    this.allSubscribers.add(sub);
  }

  unregisterConnection(sub: ClientSubscriber): void {
    this.allSubscribers.delete(sub);
    for (const [threadId, set] of this.threadSubscribers.entries()) {
      if (set.delete(sub) && set.size === 0) {
        this.threadSubscribers.delete(threadId);
        this.timeline.scheduleWarmReleaseOrDetach(threadId);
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
    const pending = this.threads.get(threadId)?.pendingSyncBatchSubscribers;
    for (const sub of subs) {
      // Never emit live events or unsolicited sync_batches ahead of a subscriber's
      // own in-flight subscribeThread sync_batch response.
      if (pending?.has(sub)) continue;
      sub.send(msg);
    }
  }

  private appendEvent(
    state: ThreadBridgeState,
    kind: EventRecord["kind"],
    payload: Record<string, unknown>,
    ts = Date.now(),
    broadcast = true,
    sourceSeqEnd?: number,
  ): EventRecord {
    return appendThreadEvent(state, kind, payload, ts, broadcast, sourceSeqEnd, this.appendEventHooks);
  }

  private refreshWorkspacesCache(options?: { broadcastDiff?: boolean; forceFresh?: boolean }): Promise<void> {
    return this.workspaceManager.refreshWorkspacesCache(options);
  }

  private async refreshProvidersCache(): Promise<void> {
    if (this.providersRefreshInFlight) {
      return this.providersRefreshInFlight;
    }
    const task = (async () => {
      const snap = await this.client.getProvidersSnapshot({});
      const entries = snap?.entries ?? [];
      this.providers.clear();
      for (const entry of entries) {
        if (entry && typeof entry.provider === "string" && entry.provider.length > 0) {
          this.providers.set(entry.provider, entry);
        }
      }
    })().finally(() => {
      if (this.providersRefreshInFlight === task) {
        this.providersRefreshInFlight = null;
      }
    });
    this.providersRefreshInFlight = task;
    return task;
  }

  private async refreshAgentsCache(options?: { broadcastDiff?: boolean }): Promise<void> {
    const startEpoch = this.agentMutationEpoch;
    if (this.agentsRefreshInFlight && this.agentsRefreshInFlight.epoch === startEpoch) {
      return this.agentsRefreshInFlight.promise;
    }
    const broadcastDiff = options?.broadcastDiff === true;
    const task = (async () => {
      const fetched: PaseoAgentSnapshotLike[] = [];
      const seen = new Set<string>();
      const seenCursors = new Set<string>();
      let cursor: string | undefined;
      let paginationTruncated = false;

      for (let pageIndex = 0; pageIndex < MAX_AGENT_LIST_PAGES; pageIndex += 1) {
        const res = await this.client.fetchAgents({
          filter: { includeArchived: false },
          page: {
            limit: AGENT_LIST_PAGE_LIMIT,
            ...(cursor ? { cursor } : {}),
          },
        });
        if (this.shuttingDown) return;
        const entries = res?.entries ?? [];
        for (const item of entries) {
          if (!item?.agent || item.agent.archivedAt) continue;
          seen.add(item.agent.id);
          fetched.push(item.agent);
        }
        const hasMore = res?.pageInfo?.hasMore === true;
        const nextCursor = res?.pageInfo?.nextCursor ?? undefined;
        if (!hasMore) {
          break;
        }
        if (!nextCursor || seenCursors.has(nextCursor) || pageIndex === MAX_AGENT_LIST_PAGES - 1) {
          paginationTruncated = true;
          break;
        }
        seenCursors.add(nextCursor);
        cursor = nextCursor;
      }

      // Avoid deleting concurrently created threads or resurrecting concurrently
      // deleted/archived threads when mutations happened while fetchAgents ran.
      if (this.shuttingDown || this.agentMutationEpoch !== startEpoch) {
        return;
      }
      for (const agent of fetched) {
        const prevState = this.threads.get(agent.id);
        const prevSig = broadcastDiff && prevState ? JSON.stringify(this.summaryFor(prevState)) : "";
        const nextState = this.upsertAgentState(agent, false, broadcastDiff);
        if (broadcastDiff && (!prevState || JSON.stringify(this.summaryFor(nextState)) !== prevSig)) {
          this.broadcastAll({
            type: "thread_updated",
            thread: this.summaryFor(nextState),
          });
        }
      }
      if (!paginationTruncated) {
        for (const existingId of Array.from(this.threads.keys())) {
          if (!seen.has(existingId)) {
            this.removeAgentState(existingId, broadcastDiff);
          }
        }
      }
      this.lastAgentsRefreshAt = Date.now();
    })().finally(() => {
      if (this.agentsRefreshInFlight?.promise === task) {
        this.agentsRefreshInFlight = null;
      }
    });
    this.agentsRefreshInFlight = { epoch: startEpoch, promise: task };
    return task;
  }

  private scheduleDirectoryObservationRetry(): void {
    if (this.shuttingDown || this.directoryObsRetryTimer) return;
    const timer = setTimeout(() => {
      this.directoryObsRetryTimer = undefined;
      if (this.shuttingDown || this.directoryObservation) return;
      this.startDirectoryObservation();
    }, this.resubscribeRetryMs);
    timer.unref?.();
    this.directoryObsRetryTimer = timer;
  }

  private startDirectoryObservation(): void {
    if (this.shuttingDown || this.directoryObservation) return;
    let obs: PaseoAgentDirectoryObservation | null = null;
    try {
      obs = this.client.observeAgents({ filter: { includeArchived: false } });
      this.directoryObservation = obs;
      this.directoryObservationHealthy = true;
      const unsub = obs.subscribe({
        snapshot: ({ entries }) => {
          if (this.shuttingDown) return;
          this.directoryObservationHealthy = true;
          this.lastAgentsRefreshAt = Date.now();
          this.agentMutationEpoch += 1;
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
          this.directoryObservationHealthy = true;
          this.agentMutationEpoch += 1;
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
          // Observation degraded: tear down dead handle, fall back to synchronous
          // fetchAgents() on listThreads(), and schedule automatic re-attachment.
          if (this.directoryObservation === obs) {
            this.directoryObservationHealthy = false;
            try {
              this.directoryUnsubscribe?.();
            } catch {
              // ignore
            }
            this.directoryUnsubscribe = null;
            this.directoryObservation = null;
            void obs!.release().catch(() => undefined);
          }
          this.scheduleDirectoryObservationRetry();
        },
      });
      if (this.directoryObservation === obs) {
        this.directoryUnsubscribe = unsub;
      } else {
        try {
          unsub();
        } catch {
          // ignore
        }
      }
    } catch {
      if (obs && this.directoryObservation === obs) {
        this.directoryObservation = null;
        this.directoryUnsubscribe = null;
        void obs.release().catch(() => undefined);
      }
      // Older Paseo hosts without directory observation still work via fetchAgents
      this.directoryObservationHealthy = false;
    }
  }

  private startProviderSubagentsObservation(): void {
    if (this.shuttingDown || this.subagentsObservation || typeof this.client.observeEvents !== "function") return;
    let obs: PaseoEventObservation | null = null;
    try {
      obs = this.client.observeEvents([
        "agent.provider_subagents.update",
        "agent_permission_request",
        "agent_permission_resolved",
        "project.update",
      ]);
      this.subagentsObservation = obs;
      const unsub = obs.subscribe({
        snapshot: () => {
          // @getpaseo/client OwnedSubscriptions unconditionally invokes observer.snapshot on ack.
        },
        update: (msg) => {
          if (this.shuttingDown) return;
          const payload = msg.payload;
          if (!payload || typeof payload !== "object") return;

          if (msg.type === "project.update") {
            this.workspaceManager.handleProjectUpdateEvent(payload);
            return;
          }

          if (msg.type === "agent_permission_request") {
            const agentId = typeof payload.agentId === "string" ? payload.agentId : "";
            const req = (payload.request ?? payload.permission) as PaseoPermissionRequestLike | undefined;
            if (!agentId || !req?.id) return;
            const state = this.threads.get(agentId);
            if (!state) return;
            if (state.isResyncing || (!state.hydrated && state.hydrating !== undefined)) {
              this.timeline.pushBufferedStreamEvent(state, msg);
              return;
            }
            const ts = parseIsoTimestampMs(typeof payload.timestamp === "string" ? payload.timestamp : undefined);
            recordPendingPermission(state, req, ts, state.hydrated, true, this.permissionHooks, true);
            return;
          }

          if (msg.type === "agent_permission_resolved") {
            const agentId = typeof payload.agentId === "string" ? payload.agentId : "";
            const requestId = typeof payload.requestId === "string" ? payload.requestId : "";
            if (!agentId || !requestId) return;
            const state = this.threads.get(agentId);
            if (!state) return;
            if (state.isResyncing || (!state.hydrated && state.hydrating !== undefined)) {
              this.timeline.pushBufferedStreamEvent(state, msg);
              return;
            }
            const ts = parseIsoTimestampMs(typeof payload.timestamp === "string" ? payload.timestamp : undefined);
            const resolution = payload.resolution as { behavior?: string; selectedActionId?: string } | undefined;
            resolvePendingPermissionFromHost(state, requestId, resolution, ts, state.hydrated, this.permissionHooks);
            return;
          }

          if (msg.type !== "agent.provider_subagents.update") return;
          const kind = typeof payload.kind === "string" ? payload.kind : "";
          const parentAgentId =
            kind === "upsert" && payload.subagent && typeof payload.subagent === "object"
              ? String((payload.subagent as Record<string, unknown>).parentAgentId ?? "")
              : typeof payload.parentAgentId === "string"
                ? payload.parentAgentId
                : "";
          if (!parentAgentId) return;
          const state = this.threads.get(parentAgentId);
          if (!state) return;
          const hasDemand =
            state.hydrated ||
            state.hydrating !== undefined ||
            state.isResyncing ||
            (this.threadSubscribers.get(parentAgentId)?.size ?? 0) > 0;
          if (!hasDemand) return;
          if (!state.hydrated || state.isResyncing) {
            this.timeline.pushBufferedStreamEvent(state, msg);
            return;
          }
          handleProviderSubagentUpdate(state, payload, true, this.boundAppendEvent);
        },
        error: () => {
          // Best-effort: older hosts without observeEvents degrade cleanly
          if (obs && this.subagentsObservation === obs) {
            try {
              this.subagentsUnsubscribe?.();
            } catch {
              // ignore
            }
            this.subagentsUnsubscribe = null;
            this.subagentsObservation = null;
            void obs.release().catch(() => undefined);
          }
        },
      });
      if (this.subagentsObservation === obs) {
        this.subagentsUnsubscribe = unsub;
      } else {
        try {
          unsub();
        } catch {
          // ignore
        }
      }
    } catch {
      if (obs && this.subagentsObservation === obs) {
        this.subagentsUnsubscribe = null;
        this.subagentsObservation = null;
        void obs.release().catch(() => undefined);
      }
      // Older Paseo hosts without observeEvents still work
    }
  }

  private upsertAgentState(
    agent: PaseoAgentSnapshotLike,
    broadcast: boolean,
    emitHydratedEvents = broadcast,
  ): ThreadBridgeState {
    let state = this.threads.get(agent.id);
    if (!state) {
      state = {
        agent,
        agentSnapshotVersion: 0,
        events: [],
        latestSeq: 0,
        timelineEpoch: "",
        syncEpochNamespace: this.bridgeInstanceId,
        syncGeneration: 0,
        evictedUpToSeq: 0,
        timelineSourceSeqByEventSeq: new Map(),
        hasOlderUpstream: false,
        seenToolCallIds: new Set(),
        seenSourceSeqKeys: new Set(),
        maxSeenSeqByEpoch: new Map(),
        pendingPermissions: new Map(),
        permissionUpstreamRequestIds: new Map(),
        permissionUpstreamOptionIds: new Map(),
        rawPermissionInputs: new Map(),
        livePermissionRecordedAt: new Map(),
        resolvedPermissionIds: new Set(),
        replyingPermissionIds: new Set(),
        lastUpstreamSnapshotUpdatedAtMs: agent.updatedAt ? parseIsoTimestampMs(agent.updatedAt, 0) : 0,
        commands: [],
        subagents: new Map(),
        hydrationGeneration: 0,
        isResyncing: false,
        pendingResync: false,
        bufferedStreamEvents: [],
        hydrated: false,
        hasSnapshotData: false,
        snapshotLoadedFromDisk: false,
        staleSnapshotServed: false,
        pendingSyncBatchSubscribers: new Set(),
      };
      this.threads.set(agent.id, state);
      syncPendingPermissionsFromSnapshot(state, false, this.permissionHooks);
    } else {
      const incomingUpdatedAtMs = agent.updatedAt ? parseIsoTimestampMs(agent.updatedAt, 0) : 0;
      if (
        incomingUpdatedAtMs > 0 &&
        state.lastUpstreamSnapshotUpdatedAtMs > 0 &&
        incomingUpdatedAtMs < state.lastUpstreamSnapshotUpdatedAtMs
      ) {
        return state;
      }
      if (incomingUpdatedAtMs > state.lastUpstreamSnapshotUpdatedAtMs) {
        state.lastUpstreamSnapshotUpdatedAtMs = incomingUpdatedAtMs;
      }
      const prevTitle = state.agent.title?.trim() ?? "";
      const nextTitle = agent.title?.trim() ?? "";
      const prevCfgSig = configFingerprint(state.agent);
      const prevUsed = state.agent.lastUsage?.contextWindowUsedTokens;
      const prevMax = state.agent.lastUsage?.contextWindowMaxTokens;

      state.agent = agent;
      state.agentSnapshotVersion += 1;
      syncPendingPermissionsFromSnapshot(state, emitHydratedEvents, this.permissionHooks);

      if (emitHydratedEvents && state.hydrated) {
        const clippedNextTitle = clipLabelBounded(nextTitle, 160);
        if (clippedNextTitle && nextTitle !== prevTitle) {
          this.appendEvent(state, "session_info", { title: clippedNextTitle }, Date.now(), true);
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
    this.agentMutationEpoch += 1;
    void this.timeline.releaseTimelineSubscription(agentId);
    if (this.snapshotStore) {
      void this.snapshotStore.delete(agentId);
    }
    this.threadSubscribers.delete(agentId);
    const existed = this.threads.delete(agentId);
    if (existed && broadcast) {
      this.broadcastAll({ type: "thread_deleted", threadId: agentId });
    }
  }

  // -------------------------------------------------------------------------
  // Engines, Threads & Workspaces
  // -------------------------------------------------------------------------

  listEngines(): EngineListResult {
    return mapPaseoProvidersToEngines(Array.from(this.providers.values()), this.defaultEngineId);
  }

  async probeEngineModels(options?: { engineId?: string; force?: boolean; cwd?: string }): Promise<EngineListResult> {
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
    if (this.directoryCacheTtlMs > 0 && this.directoryObservationHealthy && this.lastAgentsRefreshAt > 0) {
      if (Date.now() - this.lastAgentsRefreshAt >= this.directoryCacheTtlMs) {
        void this.refreshAgentsCache({ broadcastDiff: true }).catch(() => undefined);
      }
    } else {
      try {
        await this.refreshAgentsCache();
      } catch {
        // Return last known threads if transient fetch error occurs
      }
      if (!this.directoryObservation && !this.shuttingDown) {
        this.startDirectoryObservation();
      }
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
    workspaceId?: string,
  ): Promise<ThreadSummary> {
    this.assertReady();
    const { engines, defaultEngineId } = this.listEngines();
    const chosenProvider = engineId?.trim() || defaultEngineId;
    if (!chosenProvider || (engines.length > 0 && !engines.some((e: EngineDescriptor) => e.id === chosenProvider))) {
      throw createDaemonError("UNKNOWN_ENGINE", `Unknown Paseo provider: ${chosenProvider}`);
    }
    const cleanWsId = workspaceId?.trim() || undefined;
    let ws = cleanWsId ? this.workspaceManager.getWorkspace(cleanWsId) : undefined;
    if (cleanWsId && !ws && typeof this.client.findWorkspace === "function") {
      const found = await this.client.findWorkspace(cleanWsId).catch(() => null);
      if (found && isVisiblePaseoWorkspace(found)) {
        ws = this.workspaceManager.upsertWorkspaceFromPaseo(found, false) ?? undefined;
      }
    }
    const rawCwd = cwdInput.trim();
    if (cleanWsId && !ws && (this.workspaceManager.isSupported || rawCwd === "" || rawCwd === ".")) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", `Workspace not found in Paseo: ${cleanWsId}`);
    }
    const resolvedCwd = rawCwd && rawCwd !== "." ? rawCwd : ws?.cwd || rawCwd || ".";
    const hostCwd = toHostOsPath(resolvedCwd);
    const providerEntry = this.providers.get(chosenProvider);
    const chosenModel =
      modelId?.trim() || providerEntry?.models?.find((m) => m.isDefault)?.id || providerEntry?.models?.[0]?.id;

    const created = await this.client.createAgent({
      provider: chosenProvider,
      cwd: hostCwd,
      ...(cleanWsId ? { workspaceId: cleanWsId } : {}),
      ...(chosenModel ? { model: chosenModel } : {}),
      ...(title?.trim() ? { title: title.trim() } : {}),
    });
    const normalizedCreated: PaseoAgentSnapshotLike =
      cleanWsId && !created.workspaceId ? { ...created, workspaceId: cleanWsId } : created;
    this.agentMutationEpoch += 1;
    const state = this.upsertAgentState(normalizedCreated, true);
    if (this.warmUnsubscribeTtlMs > 0 && this.maxWarmUnsubscribedThreads > 0 && !this.shuttingDown) {
      // A freshly created agent has zero prior history: attach its live stream and
      // mark it hydrated immediately so mobile's subsequent subscribe_thread completes
      // in <1ms without blocking on fetchAgentTimeline or listCommands.
      try {
        this.timeline.ensureTimelineSubscription(state);
        state.hydrated = true;
        state.hasSnapshotData = true;
        state.snapshotLoadedFromDisk = true;
        this.timeline.scheduleWarmReleaseOrDetach(state.agent.id);
        const gen = state.hydrationGeneration;
        const tid = state.agent.id;
        if (typeof this.client.listCommands === "function") {
          void this.client
            .listCommands(tid)
            .then((cmdRes) => {
              this.commandsSupported = true;
              if (
                this.shuttingDown ||
                this.threads.get(tid) !== state ||
                state.hydrationGeneration !== gen ||
                !state.hydrated
              ) {
                return;
              }
              this.timeline.applyCommandsResult(state, cmdRes, true);
            })
            .catch((err) => {
              const msg = err instanceof Error ? err.message : String(err);
              if (/unsupported|not\s+implemented|unknown\s+method|method\s+not\s+found/i.test(msg)) {
                this.commandsSupported = false;
              }
            });
        }
      } catch {
        // Transient subscription hiccup must not fail an already-created thread;
        // leave hydrated=false so the subsequent subscribeThread performs full hydration.
      }
    }
    if (cleanWsId) {
      const createdAtMs = parseIsoTimestampMs(normalizedCreated.updatedAt ?? normalizedCreated.createdAt);
      this.workspaceManager.noteThreadCreatedInWorkspace(cleanWsId, createdAtMs);
    }
    return this.summaryFor(state);
  }

  listWorkspaces(): Promise<WorkspaceDirectorySnapshot> {
    return this.workspaceManager.listWorkspaces();
  }

  createWorkspace(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor> {
    return this.workspaceManager.createWorkspace(options);
  }

  renameWorkspace(workspaceId: string, titleInput: string): Promise<WorkspaceDescriptor> {
    return this.workspaceManager.renameWorkspace(workspaceId, titleInput);
  }

  archiveWorkspace(workspaceId: string): Promise<{ archived: true; workspaceId: string }> {
    return this.workspaceManager.archiveWorkspace(workspaceId);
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
    state.agentSnapshotVersion += 1;
    this.agentMutationEpoch += 1;
    if (state.hydrated || state.hasSnapshotData) {
      this.appendEvent(state, "session_info", { title: trimmed }, Date.now(), true);
    }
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
      state.agentSnapshotVersion += 1;
      this.agentMutationEpoch += 1;
      if (state.hydrated || state.hasSnapshotData) {
        const cfg = this.buildConfigForState(state);
        this.appendEvent(state, "config_update", { ...cfg }, Date.now(), true);
      }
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
  // Timeline Subscription & History Delegation
  // -------------------------------------------------------------------------

  subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
    clientSyncEpoch?: string,
  ): Promise<ThreadSyncBatchMessage> {
    return this.timeline.subscribeThread(threadId, afterSeq, sub, clientSyncEpoch);
  }

  async getThreadHistory(threadId: string, rawCursor: string, clientSyncEpoch?: string): Promise<ThreadHistoryPage> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    return fetchPaseoThreadHistory({
      client: this.client,
      state,
      threadId,
      rawCursor,
      bridgeInstanceId: this.bridgeInstanceId,
      maxInitialTimelineEntries: this.maxInitialTimelineEntries,
      clientSyncEpoch,
    });
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    this.timeline.unsubscribeThread(threadId, sub);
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
    state.agentSnapshotVersion += 1;
    this.agentMutationEpoch += 1;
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
    const status = mapPaseoStatusToKiteon(state.agent.status, state.pendingPermissions.size);
    if (status === "idle" || status === "error") {
      return { cancelled: false };
    }
    await this.client.cancelAgent(threadId);
    return { cancelled: true };
  }

  async replyPermission(
    threadId: string,
    rawOrAliasRequestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    _resolvedByClientId: string,
    extra?: PermissionReplyExtra,
  ): Promise<{ resolved: true }> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    return executeReplyPermission({
      client: this.client,
      state,
      threadId,
      rawOrAliasRequestId,
      outcome,
      optionId,
      extra,
      upsertAgentState: (agent, broadcast, emitHydratedEvents) =>
        this.upsertAgentState(agent, broadcast, emitHydratedEvents),
      hooks: this.permissionHooks,
    });
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    await this.client.setAgentMode(threadId, modeId);
    state.agent = { ...state.agent, currentModeId: modeId };
    state.agentSnapshotVersion += 1;
    this.agentMutationEpoch += 1;
    const cfg = this.buildConfigForState(state);
    if (state.hydrated || state.hasSnapshotData) {
      this.appendEvent(state, "config_update", { ...cfg }, Date.now(), true);
    }
    return cfg;
  }

  async setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    if (configId === "mode") {
      return this.setMode(threadId, value);
    }
    if (configId === "model") {
      await this.client.setAgentModel(threadId, value);
      state.agent = { ...state.agent, model: value };
      state.agentSnapshotVersion += 1;
      this.agentMutationEpoch += 1;
    } else if (configId === "thought_level") {
      await this.client.setAgentThinkingOption(threadId, value);
      state.agent = { ...state.agent, thinkingOptionId: value };
      state.agentSnapshotVersion += 1;
      this.agentMutationEpoch += 1;
    } else {
      throw createDaemonError("UNSUPPORTED_CONFIG_OPTION", `Unsupported config option in Paseo bridge: ${configId}`);
    }
    const cfg = this.buildConfigForState(state);
    if (state.hydrated || state.hasSnapshotData) {
      this.appendEvent(state, "config_update", { ...cfg }, Date.now(), true);
    }
    return cfg;
  }

  async getUsage(options?: { forceRefresh?: boolean }): Promise<UsageReportSnapshot> {
    this.assertReady();
    const { snapshot, usageRpcSucceeded } = await buildPaseoUsageReport({
      client: this.client,
      threads: this.threads.values(),
      totalThreads: this.threads.size,
      summaryFor: (state) => this.summaryFor(state),
      forceRefresh: options?.forceRefresh,
    });
    this.providerUsageSupport = usageRpcSucceeded ? "native" : "partial";
    return snapshot;
  }

  getCapabilities(): BackendCapabilitiesSnapshot {
    return buildPaseoCapabilitiesSnapshot({
      commandsSupported: this.commandsSupported,
      workspaceSupportDetected: this.workspaceManager.isSupported,
      providerUsageSupport: this.providerUsageSupport,
    });
  }

  async shutdown(): Promise<void> {
    this.shuttingDown = true;
    const releases: Promise<void>[] = [];
    for (const threadId of Array.from(this.threads.keys())) {
      releases.push(this.timeline.releaseTimelineSubscription(threadId));
    }
    try {
      this.directoryUnsubscribe?.();
    } catch {
      // ignore
    }
    this.directoryUnsubscribe = null;
    this.directoryObservationHealthy = false;
    if (this.directoryObsRetryTimer) {
      clearTimeout(this.directoryObsRetryTimer);
      this.directoryObsRetryTimer = undefined;
    }
    if (this.directoryObservation) {
      const obs = this.directoryObservation;
      this.directoryObservation = null;
      releases.push(obs.release().catch(() => undefined));
    }
    releases.push(...this.workspaceManager.shutdown());
    try {
      this.subagentsUnsubscribe?.();
    } catch {
      // ignore
    }
    this.subagentsUnsubscribe = null;
    if (this.subagentsObservation) {
      const obs = this.subagentsObservation;
      this.subagentsObservation = null;
      releases.push(obs.release().catch(() => undefined));
    }
    await Promise.allSettled(releases);
    if (this.snapshotStore) {
      await this.snapshotStore.flushAndClose();
    }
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
    return buildSessionConfigFromAgent(state.agent, this.providers.get(state.agent.provider), state.commands);
  }
}

export async function createPaseoBridgeBackend(options: PaseoBridgeOptions): Promise<PaseoBridgeBackend> {
  const backend = new PaseoBridgeBackend(options);
  await backend.start();
  return backend;
}
