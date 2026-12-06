import crypto from "node:crypto";
import { DaemonClient } from "@getpaseo/client/internal/daemon-client";
import { WebSocket } from "ws";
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
  PendingPermission,
  ProjectDescriptor,
  PromptImageAttachment,
  SessionConfigSnapshot,
  SlashCommandInfo,
  ThreadSummary,
  ThreadHistoryPage,
  toHostOsPath,
  UsageProviderReport,
  UsageReportSnapshot,
  UsageWindowMetric,
  WorkspaceDescriptor,
  WorkspaceDirectorySnapshot,
} from "@kiteon/protocol";
import {
  aliasPermissionId,
  boundSyncBatchEvents,
  buildSessionConfigFromAgent,
  clipLabelBounded,
  clipStringBounded,
  isVisiblePaseoWorkspace,
  mapKiteonPermissionReplyToPaseo,
  mapPaseoAgentToThreadSummary,
  mapPaseoPermissionToKiteon,
  mapPaseoProjectToDescriptor,
  mapPaseoProvidersToEngines,
  mapPaseoStatusToKiteon,
  mapPaseoTimelineItemToEvent,
  mapPaseoTimelineItemToSubagentStep,
  mapPaseoWorkspaceToDescriptor,
  MAX_SYNC_BATCH_BYTES,
  normalizePaseoSubagentStatus,
  parseIsoTimestampMs,
  PaseoAgentSnapshotLike,
  PaseoPermissionRequestLike,
  PaseoPermissionResponseLike,
  PaseoProjectLike,
  PaseoProviderEntryLike,
  PaseoProviderSubagentDescriptorLike,
  PaseoTimelineItemLike,
  PaseoWorkspaceLike,
  recordSeenToolCallId,
  segmentIdForAgent,
  SubagentSnapshotPayload,
  SubagentStepSummary,
  validatePaseoTargetUrl,
} from "./translator.js";
import { PersistedThreadSnapshot, TimelineSnapshotStore } from "./timeline-snapshot-store.js";

export const DEFAULT_PASEO_URL = "ws://127.0.0.1:6767/ws";
const MAX_CACHED_EVENTS_PER_THREAD = 800;
const DEFAULT_INITIAL_TIMELINE_ENTRIES = 120;
const RECONNECT_RESYNC_TIMELINE_ENTRIES = 120;
const MAX_SEEN_SOURCE_KEYS = 4_000;
const MAX_BUFFERED_STREAM_EVENTS = 2_000;
const MAX_RESOLVED_PERMISSION_IDS = 512;
const MAX_PENDING_PERMISSIONS_PER_THREAD = 32;
const LIVE_PERMISSION_SNAPSHOT_GRACE_MS = 5_000;
const MAX_RAW_PERMISSION_INPUT_BYTES = 64 * 1024;
const FORBIDDEN_INPUT_KEYS = new Set(["__proto__", "constructor", "prototype"]);
const MAX_AGENT_LIST_PAGES = 20;
const AGENT_LIST_PAGE_LIMIT = 100;
const MAX_WORKSPACE_LIST_PAGES = 20;
const WORKSPACE_LIST_PAGE_LIMIT = 100;
const DEFAULT_RESUBSCRIBE_RETRY_MS = 1_000;
const DEFAULT_ENRICHMENT_GRACE_MS = 50;
const DEFAULT_STALE_SNAPSHOT_GRACE_MS = 40;
const DEFAULT_DIRECTORY_CACHE_TTL_MS = 10_000;
const DEFAULT_WARM_UNSUBSCRIBE_TTL_MS = 300_000;
const DEFAULT_MAX_WARM_UNSUBSCRIBED_THREADS = 16;
const MAX_HYDRATED_SUBAGENTS_PER_THREAD = 12;
const MAX_SUBAGENT_TIMELINE_ROWS = 60;
const MAX_SUBAGENT_STEPS_PER_ITEM = 40;
const MAX_SUBAGENT_SOURCE_KEYS = 512;
const MAX_SUBAGENTS_PER_THREAD = 64;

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

export interface PaseoWorkspaceDirectoryObservation {
  subscribe(observer: {
    snapshot?: (data: { entries?: PaseoWorkspaceLike[] }) => void;
    update?: (msg: { type: string; payload: Record<string, unknown> }) => void;
    error?: (err: unknown) => void;
  }): () => void;
  release(): Promise<void>;
}

export interface PaseoEventObservation {
  subscribe(observer: {
    snapshot: (data: unknown) => void;
    update: (msg: { type: string; payload: Record<string, unknown> }) => void;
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
    startCursor?: { epoch: string; seq: number } | null;
    hasOlder?: boolean;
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
    response: PaseoPermissionResponseLike,
  ): Promise<void>;
  setAgentMode(agentId: string, modeId: string): Promise<unknown>;
  setAgentModel(agentId: string, modelId: string | null): Promise<void>;
  setAgentThinkingOption(agentId: string, thinkingOptionId: string | null): Promise<unknown>;
  listCommands?(agentId: string): Promise<{ commands?: Array<{ name: string; description?: string }> }>;
  listProjects?(options?: Record<string, unknown>): Promise<{ projects?: PaseoProjectLike[] }>;
  fetchWorkspaces?(options?: Record<string, unknown>): Promise<{
    entries?: PaseoWorkspaceLike[];
    pageInfo?: { nextCursor?: string | null; hasMore?: boolean };
  }>;
  observeWorkspaces?(options?: Record<string, unknown>): PaseoWorkspaceDirectoryObservation;
  findWorkspace?(workspaceId: string): Promise<PaseoWorkspaceLike | null>;
  createWorkspace?(input: Record<string, unknown>): Promise<{
    workspace?: PaseoWorkspaceLike | null;
    creation?: { workspaceId?: string | null; workspace?: PaseoWorkspaceLike | null } | null;
    error?: string | null;
  }>;
  setWorkspaceTitle?(
    workspaceId: string,
    title: string | null,
  ): Promise<{ title?: string | null; accepted?: boolean; error?: string | null }>;
  archiveWorkspace?(
    workspaceId: string,
  ): Promise<{ archivedAt?: string | null; error?: string | null; canceled?: boolean } | void>;
  observeEvents?(events: string[], options?: Record<string, unknown>): PaseoEventObservation;
  listProviderSubagents?(
    parentAgentId: string,
    options?: Record<string, unknown>,
  ): Promise<{ subagents?: PaseoProviderSubagentDescriptorLike[] }>;
  fetchProviderSubagentTimeline?(
    parentAgentId: string,
    subagentId: string,
    options?: Record<string, unknown>,
  ): Promise<{
    epoch?: string;
    rows?: Array<{
      item?: PaseoTimelineItemLike;
      timestamp?: string;
      seq?: number;
      seqStart?: number;
      seqEnd?: number;
    }>;
  }>;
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
          durationSeconds?: number | null;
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
        durationSeconds?: number | null;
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
  enrichmentGraceMs?: number;
  staleSnapshotGraceMs?: number;
  directoryCacheTtlMs?: number;
  timelineSnapshotCacheEnabled?: boolean;
  warmUnsubscribeTtlMs?: number;
  maxWarmUnsubscribedThreads?: number;
  clientFactory?: (config: { url: string; clientId: string; password?: string }) => PaseoDaemonClientLike;
}

interface SubagentBridgeState {
  id: string;
  toolCallId: string;
  descriptor: PaseoProviderSubagentDescriptorLike;
  steps: SubagentStepSummary[];
  stepIndexById: Map<string, number>;
  seenSourceSeqKeys: Set<string>;
  maxSeenSeqByEpoch: Map<string, number>;
  totalStepCount: number;
  lastActivity?: string;
  lastResult?: string;
  startedAt?: number;
  updatedAt?: number;
  lastEmittedSignature?: string;
}

interface PaseoTimelineCursor {
  epoch: string;
  seq: number;
}

interface PaseoHistoryCursor {
  v: 1;
  epoch: string;
  beforeSeq: number;
  beforeSourceSeq?: number;
  sourceCursor?: PaseoTimelineCursor;
  hasOlder: boolean;
}

interface ThreadBridgeState {
  agent: PaseoAgentSnapshotLike;
  agentSnapshotVersion: number;
  events: EventRecord[];
  latestSeq: number;
  timelineEpoch: string;
  syncEpochNamespace: string;
  syncGeneration: number;
  evictedUpToSeq: number;
  timelineSourceSeqByEventSeq: Map<number, number>;
  historySourceCursor?: PaseoTimelineCursor;
  hasOlderUpstream: boolean;
  seenToolCallIds: Set<string>;
  seenSourceSeqKeys: Set<string>;
  maxSeenSeqByEpoch: Map<string, number>;
  pendingPermissions: Map<string, PendingPermission>;
  permissionUpstreamRequestIds: Map<string, string>;
  permissionUpstreamOptionIds: Map<string, Map<string, string>>;
  rawPermissionInputs: Map<string, Record<string, unknown>>;
  livePermissionRecordedAt: Map<string, { eventTs: number; recordedAt: number }>;
  resolvedPermissionIds: Set<string>;
  replyingPermissionIds: Set<string>;
  lastUpstreamSnapshotUpdatedAtMs: number;
  commands: SlashCommandInfo[];
  subagents: Map<string, SubagentBridgeState>;
  timelineSub?: PaseoSubscriptionHandle;
  hydrating?: Promise<void>;
  hydratingGeneration?: number;
  hydrationGeneration: number;
  isResyncing: boolean;
  resyncing?: Promise<void>;
  pendingResync: boolean;
  resubscribeTimer?: ReturnType<typeof setTimeout>;
  warmReleaseTimer?: ReturnType<typeof setTimeout>;
  bufferedStreamEvents: Array<{ type: string; payload: Record<string, unknown> }>;
  hydrated: boolean;
  hasSnapshotData: boolean;
  snapshotLoadedFromDisk: boolean;
  loadingSnapshot?: Promise<void>;
  staleSnapshotServed: boolean;
  pendingSyncBatchSubscribers: Set<ClientSubscriber>;
}

interface HydratedProviderSubagentsData {
  valid: PaseoProviderSubagentDescriptorLike[];
  timelinesById: Map<
    string,
    {
      epoch?: string;
      rows?: Array<{
        item?: PaseoTimelineItemLike;
        timestamp?: string;
        seq?: number;
        seqStart?: number;
        seqEnd?: number;
      }>;
    }
  >;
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

function encodePaseoHistoryCursor(cursor: PaseoHistoryCursor): string {
  return JSON.stringify(cursor);
}

function decodePaseoHistoryCursor(raw: string): PaseoHistoryCursor {
  try {
    const parsed = JSON.parse(raw) as Partial<PaseoHistoryCursor>;
    const source = parsed.sourceCursor;
    const beforeSourceSeq = parsed.beforeSourceSeq;
    if (
      parsed.v !== 1 ||
      typeof parsed.epoch !== "string" ||
      !Number.isSafeInteger(parsed.beforeSeq) ||
      (parsed.beforeSeq ?? 0) <= 0 ||
      typeof parsed.hasOlder !== "boolean" ||
      (parsed.hasOlder && !parsed.epoch) ||
      (beforeSourceSeq !== undefined &&
        (!Number.isSafeInteger(beforeSourceSeq) || beforeSourceSeq <= 0)) ||
      (source !== undefined &&
        (!source ||
          typeof source.epoch !== "string" ||
          !source.epoch ||
          !Number.isSafeInteger(source.seq) ||
          source.seq < 0))
    ) {
      throw new Error("invalid shape");
    }
    return parsed as PaseoHistoryCursor;
  } catch {
    throw createDaemonError("INVALID_HISTORY_CURSOR", "Invalid Paseo history cursor");
  }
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
  private readonly warmUnsubscribedOrder = new Set<string>();
  private readonly providers = new Map<string, PaseoProviderEntryLike>();
  private readonly projects = new Map<string, ProjectDescriptor>();
  private readonly workspaces = new Map<string, WorkspaceDescriptor>();
  private readonly threads = new Map<string, ThreadBridgeState>();
  private agentsRefreshInFlight: { epoch: number; promise: Promise<void> } | null = null;
  private workspacesRefreshInFlight: { epoch: number; promise: Promise<void> } | null = null;
  private projectsRefreshInFlight: { epoch: number; promise: Promise<void> } | null = null;
  private workspacesDirBgRefreshInFlight: Promise<void> | null = null;
  private providersRefreshInFlight: Promise<void> | null = null;
  private directoryObservation: PaseoAgentDirectoryObservation | null = null;
  private directoryUnsubscribe: (() => void) | null = null;
  private directoryObservationHealthy = false;
  private directoryObsRetryTimer?: ReturnType<typeof setTimeout>;
  private lastAgentsRefreshAt = 0;
  private workspaceObservation: PaseoWorkspaceDirectoryObservation | null = null;
  private workspaceUnsubscribe: (() => void) | null = null;
  private workspaceObservationHealthy = false;
  private lastWorkspacesRefreshAt = 0;
  private workspaceObsRetryTimer?: ReturnType<typeof setTimeout>;
  private subagentsObservation: PaseoEventObservation | null = null;
  private subagentsUnsubscribe: (() => void) | null = null;
  private workspaceSupportDetected = false;
  private providerUsageSupport: "native" | "partial" = "partial";
  private commandsSupported = false;
  private workspaceMutationEpoch = 0;
  private agentMutationEpoch = 0;
  private started = false;
  private startInFlight: Promise<void> | null = null;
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
    this.enrichmentGraceMs = Math.max(
      0,
      Math.min(5_000, options.enrichmentGraceMs ?? DEFAULT_ENRICHMENT_GRACE_MS),
    );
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
      typeof this.client.listUsageReports === "function" ||
      typeof this.client.listProviderUsage === "function"
        ? "native"
        : "partial";
    this.commandsSupported = typeof this.client.listCommands === "function";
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
          this.refreshProjectsCache(),
          this.refreshWorkspacesCache(),
          this.refreshAgentsCache(),
        ]);
        checkNotShuttingDown();
        this.startDirectoryObservation();
        if (this.workspaceSupportDetected) {
          this.startWorkspaceObservation();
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
    const ws = wsId ? this.workspaces.get(wsId) : undefined;
    const proj = ws?.projectId ? this.projects.get(ws.projectId) : undefined;
    return mapPaseoAgentToThreadSummary(
      state.agent,
      state.latestSeq,
      state.pendingPermissions.size,
      ws,
      proj,
    );
  }

  private buildSortedWorkspaceDirectory(): WorkspaceDirectorySnapshot {
    const projects = Array.from(this.projects.values()).sort((a, b) =>
      a.name.localeCompare(b.name, undefined, { sensitivity: "base" }) || a.projectId.localeCompare(b.projectId),
    );
    const workspaces = Array.from(this.workspaces.values()).sort((a, b) => {
      const pinA = a.pinned ? 1 : 0;
      const pinB = b.pinned ? 1 : 0;
      if (pinA !== pinB) return pinB - pinA;
      const updA = a.updatedAt ?? a.createdAt ?? 0;
      const updB = b.updatedAt ?? b.createdAt ?? 0;
      if (updA !== updB) return updB - updA;
      return a.title.localeCompare(b.title, undefined, { sensitivity: "base" }) || a.workspaceId.localeCompare(b.workspaceId);
    });
    return {
      supported: this.workspaceSupportDetected,
      projects,
      workspaces,
    };
  }

  private broadcastWorkspaceDirectory(): void {
    if (!this.workspaceSupportDetected) return;
    const snap = this.buildSortedWorkspaceDirectory();
    this.broadcastAll({
      type: "workspaces_updated",
      projects: snap.projects,
      workspaces: snap.workspaces,
    });
  }

  private broadcastThreadsForWorkspace(workspaceId: string): void {
    for (const state of this.threads.values()) {
      if (state.agent.workspaceId?.trim() === workspaceId) {
        this.broadcastAll({
          type: "thread_updated",
          thread: this.summaryFor(state),
        });
      }
    }
  }

  private broadcastThreadsForProject(projectId: string): void {
    for (const state of this.threads.values()) {
      const wsId = state.agent.workspaceId?.trim();
      const ws = wsId ? this.workspaces.get(wsId) : undefined;
      if (ws?.projectId === projectId) {
        this.broadcastAll({
          type: "thread_updated",
          thread: this.summaryFor(state),
        });
      }
    }
  }

  private ensureProjectFromWorkspace(
    ws: PaseoWorkspaceLike,
  ): { project?: ProjectDescriptor; renamed: boolean } {
    const projectId = ws.projectId?.trim();
    if (!projectId) return { project: undefined, renamed: false };
    const existing = this.projects.get(projectId);
    const customName = ws.projectCustomName?.trim();
    const displayName = ws.projectDisplayName?.trim();
    const nextName = customName || displayName;
    if (existing) {
      if (nextName && nextName !== existing.name) {
        const updated: ProjectDescriptor = { ...existing, name: clipStringBounded(nextName, 160) };
        this.projects.set(projectId, updated);
        for (const [sibId, sib] of this.workspaces.entries()) {
          if (sib.projectId === projectId && sib.projectName !== updated.name) {
            this.workspaces.set(sibId, { ...sib, projectName: updated.name });
          }
        }
        return { project: updated, renamed: true };
      }
      return { project: existing, renamed: false };
    }
    const created = mapPaseoProjectToDescriptor({
      projectId,
      projectDisplayName: displayName,
      projectCustomName: customName ?? null,
      projectRootPath: ws.projectRootPath || ws.workspaceDirectory,
      projectKind: ws.projectKind,
    });
    this.projects.set(projectId, created);
    return { project: created, renamed: false };
  }

  private upsertWorkspaceFromPaseo(
    raw: PaseoWorkspaceLike | null | undefined,
    broadcast: boolean,
  ): WorkspaceDescriptor | null {
    const rawId = typeof raw?.id === "string" ? raw.id.trim() : "";
    if (!isVisiblePaseoWorkspace(raw)) {
      if (rawId) {
        this.removeWorkspaceById(rawId, broadcast);
      }
      return null;
    }
    this.workspaceMutationEpoch += 1;
    const { project: proj, renamed: projectRenamed } = this.ensureProjectFromWorkspace(raw);
    const desc = mapPaseoWorkspaceToDescriptor(raw, proj);
    this.workspaces.set(desc.workspaceId, desc);
    if (broadcast) {
      this.broadcastWorkspaceDirectory();
      if (projectRenamed && proj) {
        this.broadcastThreadsForProject(proj.projectId);
      } else {
        this.broadcastThreadsForWorkspace(desc.workspaceId);
      }
    }
    return desc;
  }

  private removeWorkspaceById(workspaceId: string, broadcast: boolean): void {
    if (!workspaceId) return;
    this.workspaceMutationEpoch += 1;
    const existed = this.workspaces.delete(workspaceId);
    if (existed && broadcast) {
      this.broadcastWorkspaceDirectory();
      this.broadcastThreadsForWorkspace(workspaceId);
    }
  }

  private async refreshProjectsCache(): Promise<void> {
    if (typeof this.client.listProjects !== "function") return;
    const startEpoch = this.workspaceMutationEpoch;
    if (this.projectsRefreshInFlight && this.projectsRefreshInFlight.epoch === startEpoch) {
      return this.projectsRefreshInFlight.promise;
    }
    const task = (async () => {
      try {
        const res = await this.client.listProjects!({});
        if (this.shuttingDown || this.workspaceMutationEpoch !== startEpoch) return;
        const incoming = res?.projects ?? [];
        const seen = new Set<string>();
        for (const proj of incoming) {
          if (!proj || typeof proj.projectId !== "string" || !proj.projectId.trim()) continue;
          const mapped = mapPaseoProjectToDescriptor(proj);
          seen.add(mapped.projectId);
          this.projects.set(mapped.projectId, mapped);
        }
        for (const existingId of Array.from(this.projects.keys())) {
          if (!seen.has(existingId)) {
            this.projects.delete(existingId);
          }
        }
        // Keep already-loaded workspaces aligned when refreshProjectsCache and
        // refreshWorkspacesCache complete concurrently.
        for (const [wsId, ws] of this.workspaces.entries()) {
          if (ws.projectId) {
            const proj = this.projects.get(ws.projectId);
            if (proj && ws.projectName !== proj.name) {
              this.workspaces.set(wsId, { ...ws, projectName: proj.name });
            }
          }
        }
      } catch {
        // Best-effort: older Paseo hosts without project.list degrade cleanly
      }
    })().finally(() => {
      if (this.projectsRefreshInFlight?.promise === task) {
        this.projectsRefreshInFlight = null;
      }
    });
    this.projectsRefreshInFlight = { epoch: startEpoch, promise: task };
    return task;
  }

  private async refreshWorkspacesCache(options?: {
    broadcastDiff?: boolean;
    forceFresh?: boolean;
  }): Promise<void> {
    const fetchWorkspaces = this.client.fetchWorkspaces;
    if (typeof fetchWorkspaces !== "function") return;
    const startEpoch = this.workspaceMutationEpoch;
    if (
      !options?.forceFresh &&
      this.workspacesRefreshInFlight &&
      this.workspacesRefreshInFlight.epoch === startEpoch
    ) {
      return this.workspacesRefreshInFlight.promise;
    }
    const broadcastDiff = options?.broadcastDiff === true;
    const task = (async () => {
      try {
        const fetchedRaw: PaseoWorkspaceLike[] = [];
        const seenCursors = new Set<string>();
        let cursor: string | undefined;
        let paginationTruncated = false;

        for (let pageIndex = 0; pageIndex < MAX_WORKSPACE_LIST_PAGES; pageIndex += 1) {
          const res = await fetchWorkspaces.call(this.client, {
            filter: { includeInternal: false, includeBackground: false },
            page: {
              limit: WORKSPACE_LIST_PAGE_LIMIT,
              ...(cursor ? { cursor } : {}),
            },
          });
          if (this.shuttingDown) return;
          const entries = res?.entries ?? [];
          for (const ws of entries) {
            if (isVisiblePaseoWorkspace(ws)) {
              fetchedRaw.push(ws);
            }
          }
          const hasMore = res?.pageInfo?.hasMore === true;
          const nextCursor = res?.pageInfo?.nextCursor ?? undefined;
          if (!hasMore) {
            break;
          }
          if (!nextCursor || seenCursors.has(nextCursor) || pageIndex === MAX_WORKSPACE_LIST_PAGES - 1) {
            paginationTruncated = true;
            break;
          }
          seenCursors.add(nextCursor);
          cursor = nextCursor;
        }

        this.workspaceSupportDetected = true;
        // Avoid clobbering or resurrecting workspaces touched by a concurrent
        // create/rename/archive or live workspace_update while pagination was in flight.
        if (this.shuttingDown || this.workspaceMutationEpoch !== startEpoch) {
          return;
        }
        const prevSig = broadcastDiff ? JSON.stringify(this.buildSortedWorkspaceDirectory()) : "";
        const prevThreadSigs = broadcastDiff ? this.snapshotWorkspaceThreadSummarySigs() : null;
        const seen = new Set<string>();
        for (const ws of fetchedRaw) {
          const { project: proj } = this.ensureProjectFromWorkspace(ws);
          const desc = mapPaseoWorkspaceToDescriptor(ws, proj);
          seen.add(desc.workspaceId);
          this.workspaces.set(desc.workspaceId, desc);
        }
        if (!paginationTruncated) {
          for (const existingId of Array.from(this.workspaces.keys())) {
            if (!seen.has(existingId)) {
              this.workspaces.delete(existingId);
            }
          }
        }
        this.lastWorkspacesRefreshAt = Date.now();
        if (broadcastDiff && JSON.stringify(this.buildSortedWorkspaceDirectory()) !== prevSig) {
          this.broadcastWorkspaceDirectory();
          if (prevThreadSigs) {
            this.broadcastChangedWorkspaceThreads(prevThreadSigs);
          }
        }
      } catch {
        // Best-effort: older Paseo hosts without fetch_workspaces fall back to flat cwd grouping
      }
    })().finally(() => {
      if (this.workspacesRefreshInFlight?.promise === task) {
        this.workspacesRefreshInFlight = null;
      }
    });
    this.workspacesRefreshInFlight = { epoch: startEpoch, promise: task };
    return task;
  }

  private snapshotWorkspaceThreadSummarySigs(): Map<string, string> {
    const sigs = new Map<string, string>();
    for (const [tid, state] of this.threads.entries()) {
      if (state.agent.workspaceId?.trim()) {
        sigs.set(tid, JSON.stringify(this.summaryFor(state)));
      }
    }
    return sigs;
  }

  private broadcastChangedWorkspaceThreads(prevSigs: Map<string, string>): void {
    for (const [tid, state] of this.threads.entries()) {
      if (!state.agent.workspaceId?.trim()) continue;
      const summary = this.summaryFor(state);
      if (JSON.stringify(summary) !== prevSigs.get(tid)) {
        this.broadcastAll({ type: "thread_updated", thread: summary });
      }
    }
  }

  private scheduleWorkspaceObservationRetry(): void {
    if (this.shuttingDown || !this.workspaceSupportDetected || this.workspaceObsRetryTimer) return;
    const timer = setTimeout(() => {
      this.workspaceObsRetryTimer = undefined;
      if (this.shuttingDown || !this.workspaceSupportDetected || this.workspaceObservation) return;
      this.startWorkspaceObservation();
    }, this.resubscribeRetryMs);
    timer.unref?.();
    this.workspaceObsRetryTimer = timer;
  }

  private startWorkspaceObservation(): void {
    if (
      this.shuttingDown ||
      !this.workspaceSupportDetected ||
      this.workspaceObservation ||
      typeof this.client.observeWorkspaces !== "function"
    ) {
      return;
    }
    let obs: PaseoWorkspaceDirectoryObservation | null = null;
    try {
      obs = this.client.observeWorkspaces({
        filter: { includeInternal: false, includeBackground: false },
      });
      this.workspaceObservation = obs;
      this.workspaceObservationHealthy = true;
      const unsub = obs.subscribe({
        snapshot: ({ entries }) => {
          if (this.shuttingDown) return;
          this.workspaceSupportDetected = true;
          this.workspaceObservationHealthy = true;
          this.lastWorkspacesRefreshAt = Date.now();
          this.workspaceMutationEpoch += 1;
          const seen = new Set<string>();
          for (const ws of entries ?? []) {
            if (!isVisiblePaseoWorkspace(ws)) continue;
            const { project: proj } = this.ensureProjectFromWorkspace(ws);
            const desc = mapPaseoWorkspaceToDescriptor(ws, proj);
            seen.add(desc.workspaceId);
            this.workspaces.set(desc.workspaceId, desc);
          }
          for (const existingId of Array.from(this.workspaces.keys())) {
            if (!seen.has(existingId)) {
              this.workspaces.delete(existingId);
            }
          }
          this.broadcastWorkspaceDirectory();
          for (const state of this.threads.values()) {
            if (state.agent.workspaceId) {
              this.broadcastAll({
                type: "thread_updated",
                thread: this.summaryFor(state),
              });
            }
          }
        },
        update: (msg) => {
          if (this.shuttingDown || msg.type !== "workspace_update") return;
          this.workspaceSupportDetected = true;
          const payload = msg.payload;
          if (payload.kind === "upsert" && payload.workspace && typeof payload.workspace === "object") {
            const ws = payload.workspace as PaseoWorkspaceLike;
            this.upsertWorkspaceFromPaseo(ws, true);
          } else if (payload.kind === "remove" && typeof payload.workspaceId === "string") {
            this.removeWorkspaceById(payload.workspaceId.trim(), true);
          }
        },
        error: () => {
          if (this.workspaceObservation === obs) {
            this.workspaceObservationHealthy = false;
            try {
              this.workspaceUnsubscribe?.();
            } catch {
              // ignore
            }
            this.workspaceUnsubscribe = null;
            this.workspaceObservation = null;
            void obs!.release().catch(() => undefined);
          }
          this.scheduleWorkspaceObservationRetry();
        },
      });
      if (this.workspaceObservation === obs) {
        this.workspaceUnsubscribe = unsub;
      } else {
        try {
          unsub();
        } catch {
          // ignore
        }
      }
    } catch {
      if (obs && this.workspaceObservation === obs) {
        this.workspaceObservation = null;
        this.workspaceUnsubscribe = null;
        void obs.release().catch(() => undefined);
      }
      this.workspaceObservationHealthy = false;
      // Older Paseo hosts without workspace observation still work via fetchWorkspaces
    }
  }

  registerConnection(sub: ClientSubscriber): void {
    this.allSubscribers.add(sub);
  }

  unregisterConnection(sub: ClientSubscriber): void {
    this.allSubscribers.delete(sub);
    for (const [threadId, set] of this.threadSubscribers.entries()) {
      if (set.delete(sub) && set.size === 0) {
        this.threadSubscribers.delete(threadId);
        this.scheduleWarmReleaseOrDetach(threadId);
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
            const kind = typeof payload.kind === "string" ? payload.kind : "";
            if (kind === "upsert" && payload.project && typeof payload.project === "object") {
              const rawProj = payload.project as PaseoProjectLike;
              if (typeof rawProj.projectId !== "string" || !rawProj.projectId.trim()) return;
              this.workspaceMutationEpoch += 1;
              const mapped = mapPaseoProjectToDescriptor(rawProj);
              this.projects.set(mapped.projectId, mapped);
              for (const [wsId, ws] of this.workspaces.entries()) {
                if (ws.projectId === mapped.projectId && ws.projectName !== mapped.name) {
                  this.workspaces.set(wsId, { ...ws, projectName: mapped.name });
                }
              }
              this.broadcastWorkspaceDirectory();
              this.broadcastThreadsForProject(mapped.projectId);
            } else if (kind === "remove" && typeof payload.projectId === "string") {
              const pid = payload.projectId.trim();
              if (pid && this.projects.delete(pid)) {
                this.workspaceMutationEpoch += 1;
                this.broadcastWorkspaceDirectory();
              }
            }
            return;
          }

          if (msg.type === "agent_permission_request") {
            const agentId = typeof payload.agentId === "string" ? payload.agentId : "";
            const req = (payload.request ?? payload.permission) as PaseoPermissionRequestLike | undefined;
            if (!agentId || !req?.id) return;
            const state = this.threads.get(agentId);
            if (!state) return;
            if (state.isResyncing || (!state.hydrated && state.hydrating !== undefined)) {
              this.pushBufferedStreamEvent(state, msg);
              return;
            }
            const ts = parseIsoTimestampMs(typeof payload.timestamp === "string" ? payload.timestamp : undefined);
            this.recordPendingPermission(state, req, ts, state.hydrated, true, true);
            return;
          }

          if (msg.type === "agent_permission_resolved") {
            const agentId = typeof payload.agentId === "string" ? payload.agentId : "";
            const requestId = typeof payload.requestId === "string" ? payload.requestId : "";
            if (!agentId || !requestId) return;
            const state = this.threads.get(agentId);
            if (!state) return;
            if (state.isResyncing || (!state.hydrated && state.hydrating !== undefined)) {
              this.pushBufferedStreamEvent(state, msg);
              return;
            }
            const ts = parseIsoTimestampMs(typeof payload.timestamp === "string" ? payload.timestamp : undefined);
            const resolution = payload.resolution as { behavior?: string; selectedActionId?: string } | undefined;
            this.resolvePendingPermissionFromHost(state, requestId, resolution, ts, state.hydrated);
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
            this.pushBufferedStreamEvent(state, msg);
            return;
          }
          this.handleProviderSubagentUpdate(state, payload, true);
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

  private ensureSubagentState(
    state: ThreadBridgeState,
    descriptor: PaseoProviderSubagentDescriptorLike,
  ): SubagentBridgeState {
    let sub = state.subagents.get(descriptor.id);
    const createdAtMs = descriptor.createdAt ? parseIsoTimestampMs(descriptor.createdAt) : undefined;
    const updatedAtMs = descriptor.updatedAt ? parseIsoTimestampMs(descriptor.updatedAt) : undefined;
    if (!sub) {
      const preferredCallId =
        typeof descriptor.toolCallId === "string" && descriptor.toolCallId.trim().length > 0
          ? descriptor.toolCallId.trim()
          : `subagent_${descriptor.id}`;
      sub = {
        id: descriptor.id,
        toolCallId: preferredCallId,
        descriptor,
        steps: [],
        stepIndexById: new Map(),
        seenSourceSeqKeys: new Set(),
        maxSeenSeqByEpoch: new Map(),
        totalStepCount: 0,
        startedAt: createdAtMs,
        updatedAt: updatedAtMs,
      };
      state.subagents.set(descriptor.id, sub);
      if (state.subagents.size > MAX_SUBAGENTS_PER_THREAD) {
        // Pass 1: prefer evicting oldest completed/failed/cancelled subagents
        for (const [oldId, oldSub] of state.subagents.entries()) {
          if (oldId === descriptor.id) continue;
          const st = normalizePaseoSubagentStatus(oldSub.descriptor.status);
          if (st !== "in_progress") {
            state.subagents.delete(oldId);
            if (state.subagents.size <= MAX_SUBAGENTS_PER_THREAD) break;
          }
        }
      }
      if (state.subagents.size > MAX_SUBAGENTS_PER_THREAD) {
        // Pass 2: if all remaining entries are in_progress, evict oldest overall
        for (const oldId of state.subagents.keys()) {
          if (oldId === descriptor.id) continue;
          state.subagents.delete(oldId);
          if (state.subagents.size <= MAX_SUBAGENTS_PER_THREAD) break;
        }
      }
    } else {
      if (
        sub.toolCallId.startsWith("subagent_") &&
        typeof descriptor.toolCallId === "string" &&
        descriptor.toolCallId.trim().length > 0
      ) {
        sub.toolCallId = descriptor.toolCallId.trim();
      }
      const incomingNewerOrEqual =
        updatedAtMs === undefined || sub.updatedAt === undefined || updatedAtMs >= sub.updatedAt;
      sub.descriptor = {
        ...sub.descriptor,
        ...descriptor,
        status: incomingNewerOrEqual ? descriptor.status : sub.descriptor.status,
        title: descriptor.title ?? sub.descriptor.title,
        description: descriptor.description ?? sub.descriptor.description,
        subtitle: descriptor.subtitle ?? sub.descriptor.subtitle,
        toolCallId: descriptor.toolCallId ?? sub.descriptor.toolCallId,
      };
      if (createdAtMs !== undefined && sub.startedAt === undefined) sub.startedAt = createdAtMs;
      if (updatedAtMs !== undefined && incomingNewerOrEqual) sub.updatedAt = updatedAtMs;
    }
    return sub;
  }

  private recordOrSkipSubagentSeq(
    sub: SubagentBridgeState,
    epoch: string,
    seqStart: number | undefined,
    seqEnd: number | undefined,
  ): boolean {
    const effectiveEnd = seqEnd ?? seqStart;
    if (effectiveEnd !== undefined) {
      const prevMax = sub.maxSeenSeqByEpoch.get(epoch);
      if (prevMax !== undefined && effectiveEnd <= prevMax) {
        return true;
      }
      const key = `${epoch}:${seqStart ?? effectiveEnd}:${effectiveEnd}`;
      if (sub.seenSourceSeqKeys.has(key)) {
        return true;
      }
      sub.seenSourceSeqKeys.add(key);
      if (sub.seenSourceSeqKeys.size > MAX_SUBAGENT_SOURCE_KEYS) {
        const oldest = sub.seenSourceSeqKeys.values().next().value;
        if (oldest !== undefined) sub.seenSourceSeqKeys.delete(oldest);
      }
      sub.maxSeenSeqByEpoch.set(epoch, Math.max(prevMax ?? 0, effectiveEnd));
    }
    return false;
  }

  private applySubagentStep(sub: SubagentBridgeState, step: SubagentStepSummary): void {
    if (step.kind === "tool") {
      const existingIdx = sub.stepIndexById.get(step.id);
      if (existingIdx !== undefined && existingIdx < sub.steps.length) {
        const prev = sub.steps[existingIdx]!;
        sub.steps[existingIdx] = {
          ...prev,
          ...step,
          title: step.title || prev.title,
          toolKind: step.toolKind || prev.toolKind,
          text: step.text || prev.text,
        };
      } else {
        sub.stepIndexById.set(step.id, sub.steps.length);
        sub.steps.push(step);
        sub.totalStepCount += 1;
      }
      if (step.title) {
        sub.lastActivity = clipStringBounded(step.title, 160);
      }
    } else {
      sub.steps.push(step);
      sub.totalStepCount += 1;
      if (step.kind === "message" && step.text) {
        sub.lastResult = clipStringBounded(step.text, 6_000);
      } else if (step.kind === "thought" && step.text) {
        const firstLine = step.text.split(/\r?\n/).find((l) => l.trim().length > 0)?.trim();
        if (firstLine) sub.lastActivity = clipStringBounded(firstLine, 160);
      } else if (step.kind === "error" && step.text) {
        sub.lastActivity = clipStringBounded(step.text, 160);
        sub.lastResult = clipStringBounded(step.text, 6_000);
      }
    }

    if (sub.steps.length > MAX_SUBAGENT_STEPS_PER_ITEM) {
      sub.steps.splice(0, sub.steps.length - MAX_SUBAGENT_STEPS_PER_ITEM);
      sub.stepIndexById.clear();
      for (let i = 0; i < sub.steps.length; i += 1) {
        const st = sub.steps[i]!;
        if (st.kind === "tool") {
          sub.stepIndexById.set(st.id, i);
        }
      }
    }
  }

  private emitSubagentToolEvent(
    state: ThreadBridgeState,
    sub: SubagentBridgeState,
    ts: number,
    broadcast: boolean,
  ): void {
    const desc = sub.descriptor;
    const status = normalizePaseoSubagentStatus(desc.status);
    const titleStr = desc.title?.trim() || "";
    const descStr = desc.description?.trim() || "";
    const subtitleStr = desc.subtitle?.trim() || "";
    const displayTitle = titleStr && descStr && titleStr.toLowerCase() !== descStr.toLowerCase()
      ? clipStringBounded(`${titleStr}: ${descStr}`, 120)
      : clipStringBounded(titleStr || descStr || "Subagent", 120);

    const lastStep = sub.steps.length > 0 ? sub.steps[sub.steps.length - 1]! : undefined;
    const signature = [
      sub.toolCallId,
      status,
      displayTitle,
      subtitleStr,
      sub.lastActivity ?? "",
      String(sub.totalStepCount),
      String(sub.steps.length),
      lastStep?.id ?? "",
      lastStep?.status ?? "",
      String(lastStep?.text?.length ?? 0),
      String(sub.lastResult?.length ?? 0),
    ].join("|");
    if (sub.lastEmittedSignature === signature) {
      return;
    }
    sub.lastEmittedSignature = signature;

    const payloadSubagent: SubagentSnapshotPayload = {
      id: sub.id,
      ...(desc.parentSubagentId ? { parentSubagentId: desc.parentSubagentId } : {}),
      ...(titleStr ? { title: clipStringBounded(titleStr, 120) } : {}),
      ...(descStr ? { description: clipStringBounded(descStr, 200) } : {}),
      ...(subtitleStr ? { subtitle: clipStringBounded(subtitleStr, 160) } : {}),
      status,
      ...(sub.lastActivity || subtitleStr
        ? { currentActivity: clipStringBounded(sub.lastActivity || subtitleStr, 160) }
        : {}),
      ...(sub.totalStepCount > 0 ? { stepCount: sub.totalStepCount } : {}),
      ...(sub.steps.length > 0 ? { steps: sub.steps.map((s) => ({ ...s })) } : {}),
      ...(sub.lastResult ? { result: sub.lastResult } : {}),
      ...(sub.startedAt !== undefined ? { startedAt: sub.startedAt } : {}),
      ...(sub.updatedAt !== undefined ? { updatedAt: sub.updatedAt } : {}),
    };

    const alreadySeen = recordSeenToolCallId(state.seenToolCallIds, sub.toolCallId);
    this.appendEvent(
      state,
      alreadySeen ? "tool_call_update" : "tool_call",
      {
        toolCallId: sub.toolCallId,
        name: "Agent",
        title: displayTitle,
        kind: "subagent",
        status,
        ...(sub.lastResult ? { rawOutput: sub.lastResult } : {}),
        subagent: payloadSubagent,
      },
      ts,
      broadcast,
    );
  }

  private handleProviderSubagentUpdate(
    state: ThreadBridgeState,
    payload: Record<string, unknown>,
    broadcast: boolean,
  ): void {
    const kind = typeof payload.kind === "string" ? payload.kind : "";
    if (kind === "upsert" && payload.subagent && typeof payload.subagent === "object") {
      const rawDesc = payload.subagent as PaseoProviderSubagentDescriptorLike;
      if (typeof rawDesc.id !== "string" || rawDesc.id.length === 0) return;
      const sub = this.ensureSubagentState(state, rawDesc);
      const ts = parseIsoTimestampMs(rawDesc.updatedAt);
      sub.updatedAt = ts;
      this.emitSubagentToolEvent(state, sub, ts, broadcast);
      return;
    }
    if (kind === "timeline") {
      const subagentId = typeof payload.subagentId === "string" ? payload.subagentId : "";
      const item = payload.item as PaseoTimelineItemLike | undefined;
      if (!subagentId || !item) return;
      const epoch = typeof payload.epoch === "string" ? payload.epoch : "";
      const seq = typeof payload.seq === "number" ? payload.seq : undefined;
      const ts = parseIsoTimestampMs(typeof payload.timestamp === "string" ? payload.timestamp : undefined);
      const sub =
        state.subagents.get(subagentId) ??
        this.ensureSubagentState(state, {
          id: subagentId,
          parentAgentId: state.agent.id,
          status: "running",
          createdAt: new Date(ts).toISOString(),
          updatedAt: new Date(ts).toISOString(),
        });
      if (seq !== undefined && this.recordOrSkipSubagentSeq(sub, epoch, seq, seq)) {
        return;
      }
      const step = mapPaseoTimelineItemToSubagentStep(item, `sub_${subagentId}_${seq ?? sub.totalStepCount + 1}`, ts);
      if (!step) return;
      this.applySubagentStep(sub, step);
      sub.updatedAt = ts;
      this.emitSubagentToolEvent(state, sub, ts, broadcast);
      return;
    }
    if (kind === "remove" && typeof payload.subagentId === "string") {
      state.subagents.delete(payload.subagentId);
    }
  }

  private async fetchProviderSubagentsData(threadId: string): Promise<HydratedProviderSubagentsData | null> {
    if (typeof this.client.listProviderSubagents !== "function") return null;
    let listed: { subagents?: PaseoProviderSubagentDescriptorLike[] } | null = null;
    try {
      listed = await this.client.listProviderSubagents(threadId);
    } catch {
      return null;
    }
    if (this.shuttingDown) return null;
    const rawList = Array.isArray(listed?.subagents) ? listed.subagents : [];
    const valid = rawList.filter(
      (s): s is PaseoProviderSubagentDescriptorLike =>
        Boolean(s && typeof s === "object" && typeof s.id === "string" && s.id.length > 0),
    );
    if (valid.length === 0) return null;

    // Fetch timelines for the most recently updated subagents in parallel (bounded).
    const newestFirst = [...valid].sort(
      (a, b) => parseIsoTimestampMs(b.updatedAt, 0) - parseIsoTimestampMs(a.updatedAt, 0),
    );
    const toFetch = newestFirst.slice(0, MAX_HYDRATED_SUBAGENTS_PER_THREAD);
    const timelinesById: HydratedProviderSubagentsData["timelinesById"] = new Map();
    if (typeof this.client.fetchProviderSubagentTimeline === "function") {
      await Promise.all(
        toFetch.map(async (desc) => {
          try {
            const tl = await this.client.fetchProviderSubagentTimeline!(threadId, desc.id, {
              direction: "tail",
              limit: MAX_SUBAGENT_TIMELINE_ROWS,
            });
            if (tl) timelinesById.set(desc.id, tl);
          } catch {
            // Non-fatal: descriptor metadata still enriches the subagent card
          }
        }),
      );
    }
    return { valid, timelinesById };
  }

  private applyHydratedProviderSubagents(
    state: ThreadBridgeState,
    data: HydratedProviderSubagentsData | null,
    broadcast: boolean,
  ): void {
    if (!data || data.valid.length === 0) return;
    // Apply oldest-first so synthesized entries stay chronological.
    const oldestFirst = [...data.valid].sort(
      (a, b) => parseIsoTimestampMs(a.createdAt, 0) - parseIsoTimestampMs(b.createdAt, 0),
    );
    for (const desc of oldestFirst) {
      const sub = this.ensureSubagentState(state, desc);
      const tl = data.timelinesById.get(desc.id);
      if (tl && Array.isArray(tl.rows)) {
        const epoch = typeof tl.epoch === "string" ? tl.epoch : "";
        for (const row of tl.rows) {
          if (!row?.item) continue;
          const seqStart = typeof row.seqStart === "number" ? row.seqStart : row.seq;
          const seqEnd = typeof row.seqEnd === "number" ? row.seqEnd : seqStart;
          if (this.recordOrSkipSubagentSeq(sub, epoch, seqStart, seqEnd)) {
            continue;
          }
          const rowTs = parseIsoTimestampMs(row.timestamp);
          const step = mapPaseoTimelineItemToSubagentStep(
            row.item,
            `sub_${desc.id}_${seqEnd ?? sub.totalStepCount + 1}`,
            rowTs,
          );
          if (step) {
            this.applySubagentStep(sub, step);
          }
        }
      }
      const ts = parseIsoTimestampMs(desc.updatedAt ?? desc.createdAt);
      this.emitSubagentToolEvent(state, sub, ts, broadcast);
    }
  }

  private async hydrateProviderSubagents(
    state: ThreadBridgeState,
    gen: number,
    broadcast: boolean,
  ): Promise<void> {
    const threadId = state.agent.id;
    const data = await this.fetchProviderSubagentsData(threadId);
    if (
      this.shuttingDown ||
      this.threads.get(threadId) !== state ||
      state.hydrationGeneration !== gen
    ) {
      return;
    }
    this.applyHydratedProviderSubagents(state, data, broadcast);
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
      this.syncPendingPermissionsFromSnapshot(state, false);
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
      this.syncPendingPermissionsFromSnapshot(state, emitHydratedEvents);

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
    void this.releaseTimelineSubscription(agentId);
    if (this.snapshotStore) {
      void this.snapshotStore.delete(agentId);
    }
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

  private cloneBoundedRawInput(input: Record<string, unknown> | undefined): Record<string, unknown> | undefined {
    if (!input || typeof input !== "object" || Array.isArray(input)) return undefined;
    const strip = (val: unknown, depth: number): unknown => {
      if (depth > 10) return undefined;
      if (Array.isArray(val)) return val.map((item) => strip(item, depth + 1));
      if (val && typeof val === "object") {
        const clean: Record<string, unknown> = {};
        for (const [k, v] of Object.entries(val as Record<string, unknown>)) {
          if (FORBIDDEN_INPUT_KEYS.has(k)) continue;
          clean[k] = strip(v, depth + 1);
        }
        return clean;
      }
      return val;
    };
    const cleaned = strip(input, 0) as Record<string, unknown>;
    try {
      if (Buffer.byteLength(JSON.stringify(cleaned), "utf8") > MAX_RAW_PERMISSION_INPUT_BYTES) {
        return undefined;
      }
    } catch {
      return undefined;
    }
    return Object.keys(cleaned).length > 0 ? cleaned : undefined;
  }

  private recordPendingPermission(
    state: ThreadBridgeState,
    perm: PaseoPermissionRequestLike,
    ts: number,
    emitEvent: boolean,
    broadcastThreadUpdate: boolean,
    fromLiveStream = false,
  ): boolean {
    if (!perm?.id) return false;
    const rawRequestId = perm.id;
    const requestId = aliasPermissionId(rawRequestId);
    if (state.resolvedPermissionIds.has(requestId)) return false;
    if (fromLiveStream) {
      state.livePermissionRecordedAt.set(requestId, { eventTs: ts, recordedAt: Date.now() });
    }
    const existing = state.pendingPermissions.get(requestId);
    const boundedInput = this.cloneBoundedRawInput(perm.input);
    if (boundedInput) {
      state.rawPermissionInputs.set(requestId, boundedInput);
    }
    state.permissionUpstreamRequestIds.set(requestId, rawRequestId);
    const optionAliasMap = new Map<string, string>();
    for (const act of perm.actions ?? []) {
      const aliasedOpt = aliasPermissionId(act.id);
      if (aliasedOpt !== act.id) {
        optionAliasMap.set(aliasedOpt, act.id);
      }
    }
    if (optionAliasMap.size > 0) {
      state.permissionUpstreamOptionIds.set(requestId, optionAliasMap);
    }
    const mapped = mapPaseoPermissionToKiteon(state.agent.id, perm, existing?.createdAt ?? ts);
    if (existing) {
      // Allow a richer event (e.g. carrying questions or description) to enrich an earlier sparse snapshot entry.
      const gainedRichData =
        ((mapped.questions?.length ?? 0) > (existing.questions?.length ?? 0)) ||
        (Boolean(mapped.description) && !existing.description) ||
        (mapped.interactionType !== "permission" && existing.interactionType === "permission");
      if (gainedRichData) {
        state.pendingPermissions.set(requestId, mapped);
        state.agentSnapshotVersion += 1;
        this.agentMutationEpoch += 1;
      }
      return false;
    }
    if (state.pendingPermissions.size >= MAX_PENDING_PERMISSIONS_PER_THREAD) {
      const oldestId = state.pendingPermissions.keys().next().value;
      if (oldestId !== undefined) {
        state.pendingPermissions.delete(oldestId);
        state.rawPermissionInputs.delete(oldestId);
        state.livePermissionRecordedAt.delete(oldestId);
        state.permissionUpstreamRequestIds.delete(oldestId);
        state.permissionUpstreamOptionIds.delete(oldestId);
      }
    }
    state.pendingPermissions.set(requestId, mapped);
    state.agentSnapshotVersion += 1;
    this.agentMutationEpoch += 1;
    if (emitEvent) {
      this.appendEvent(state, "permission_request", { ...mapped }, ts, true);
    }
    if (broadcastThreadUpdate) {
      this.broadcastAll({
        type: "thread_updated",
        thread: this.summaryFor(state),
      });
    }
    return true;
  }

  private resolvePendingPermissionFromHost(
    state: ThreadBridgeState,
    rawRequestId: string,
    resolution: { behavior?: string; selectedActionId?: string } | undefined,
    ts: number,
    emitEvent: boolean,
  ): void {
    const requestId = aliasPermissionId(rawRequestId);
    const alreadyEmitted = state.resolvedPermissionIds.has(requestId);
    const wasPending = state.pendingPermissions.delete(requestId);
    state.rawPermissionInputs.delete(requestId);
    state.livePermissionRecordedAt.delete(requestId);
    state.permissionUpstreamRequestIds.delete(requestId);
    state.permissionUpstreamOptionIds.delete(requestId);
    if (wasPending || !alreadyEmitted) {
      state.agentSnapshotVersion += 1;
      this.agentMutationEpoch += 1;
    }
    if (!alreadyEmitted) {
      this.markPermissionResolvedId(state, requestId);
      if (emitEvent) {
        const mappedOptionId = resolution?.selectedActionId
          ? aliasPermissionId(resolution.selectedActionId)
          : undefined;
        this.appendEvent(
          state,
          "permission_resolved",
          {
            requestId,
            outcome: resolution?.behavior === "deny" ? "cancelled" : "selected",
            ...(mappedOptionId ? { optionId: mappedOptionId } : {}),
          },
          ts,
          true,
        );
      }
    }
    if (wasPending || !alreadyEmitted) {
      this.broadcastAll({
        type: "thread_updated",
        thread: this.summaryFor(state),
      });
    }
  }

  private syncPendingPermissionsFromSnapshot(state: ThreadBridgeState, emitEvents: boolean): void {
    // Only reconcile against an authoritative pendingPermissions array; partial agent_update
    // snapshots that omit `pendingPermissions` must NOT wipe active pending permissions.
    if (!Array.isArray(state.agent.pendingPermissions)) return;
    const incoming = state.agent.pendingPermissions;
    const activeIds = new Set<string>();
    const now = Date.now();
    const snapshotUpdatedAtMs = state.agent.updatedAt ? parseIsoTimestampMs(state.agent.updatedAt, 0) : 0;
    for (const perm of incoming) {
      if (!perm?.id) continue;
      const canonicalId = aliasPermissionId(perm.id);
      if (state.resolvedPermissionIds.has(canonicalId)) continue;
      activeIds.add(canonicalId);
      this.recordPendingPermission(state, perm, now, emitEvents && state.hydrated, false);
    }
    for (const existingId of Array.from(state.pendingPermissions.keys())) {
      if (!activeIds.has(existingId)) {
        if (state.replyingPermissionIds.has(existingId)) continue;
        const liveMeta = state.livePermissionRecordedAt.get(existingId);
        if (
          liveMeta &&
          ((snapshotUpdatedAtMs > 0 && snapshotUpdatedAtMs < liveMeta.eventTs) ||
            now - liveMeta.recordedAt < LIVE_PERMISSION_SNAPSHOT_GRACE_MS)
        ) {
          continue;
        }
        state.pendingPermissions.delete(existingId);
        state.rawPermissionInputs.delete(existingId);
        state.livePermissionRecordedAt.delete(existingId);
        state.permissionUpstreamRequestIds.delete(existingId);
        state.permissionUpstreamOptionIds.delete(existingId);
        if (emitEvents && state.hydrated && !state.resolvedPermissionIds.has(existingId)) {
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
    if (
      this.directoryCacheTtlMs > 0 &&
      this.directoryObservationHealthy &&
      this.lastAgentsRefreshAt > 0
    ) {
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
    let ws = cleanWsId ? this.workspaces.get(cleanWsId) : undefined;
    if (cleanWsId && !ws && typeof this.client.findWorkspace === "function") {
      const found = await this.client.findWorkspace(cleanWsId).catch(() => null);
      if (found && isVisiblePaseoWorkspace(found)) {
        ws = this.upsertWorkspaceFromPaseo(found, false) ?? undefined;
      }
    }
    const rawCwd = cwdInput.trim();
    if (cleanWsId && !ws && (this.workspaceSupportDetected || rawCwd === "" || rawCwd === ".")) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", `Workspace not found in Paseo: ${cleanWsId}`);
    }
    const resolvedCwd = rawCwd && rawCwd !== "." ? rawCwd : (ws?.cwd || rawCwd || ".");
    const hostCwd = toHostOsPath(resolvedCwd);
    const providerEntry = this.providers.get(chosenProvider);
    const chosenModel =
      modelId?.trim() ||
      providerEntry?.models?.find((m) => m.isDefault)?.id ||
      providerEntry?.models?.[0]?.id;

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
        this.ensureTimelineSubscription(state);
        state.hydrated = true;
        state.hasSnapshotData = true;
        state.snapshotLoadedFromDisk = true;
        this.scheduleWarmReleaseOrDetach(state.agent.id);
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
              this.applyCommandsResult(state, cmdRes, true);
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
      const latestWs = this.workspaces.get(cleanWsId);
      if (latestWs) {
        const createdAtMs = parseIsoTimestampMs(normalizedCreated.updatedAt ?? normalizedCreated.createdAt);
        if (createdAtMs > (latestWs.updatedAt ?? 0)) {
          this.workspaceMutationEpoch += 1;
          this.workspaces.set(cleanWsId, { ...latestWs, updatedAt: createdAtMs });
          this.broadcastWorkspaceDirectory();
        }
      }
    }
    return this.summaryFor(state);
  }

  async listWorkspaces(): Promise<WorkspaceDirectorySnapshot> {
    this.assertReady();
    if (
      this.directoryCacheTtlMs > 0 &&
      this.workspaceSupportDetected &&
      this.workspaceObservationHealthy &&
      this.lastWorkspacesRefreshAt > 0
    ) {
      if (Date.now() - this.lastWorkspacesRefreshAt >= this.directoryCacheTtlMs) {
        void this.refreshWorkspacesDirectoryBackground().catch(() => undefined);
      }
    } else {
      await Promise.all([this.refreshProjectsCache(), this.refreshWorkspacesCache()]);
      if (this.workspaceSupportDetected && !this.workspaceObservation && !this.shuttingDown) {
        this.startWorkspaceObservation();
      }
    }
    return this.buildSortedWorkspaceDirectory();
  }

  private async refreshWorkspacesDirectoryBackground(): Promise<void> {
    if (this.workspacesDirBgRefreshInFlight) {
      return this.workspacesDirBgRefreshInFlight;
    }
    const task = (async () => {
      const startEpoch = this.workspaceMutationEpoch;
      const prevSig = JSON.stringify(this.buildSortedWorkspaceDirectory());
      const prevThreadSigs = this.snapshotWorkspaceThreadSummarySigs();
      await Promise.all([this.refreshProjectsCache(), this.refreshWorkspacesCache()]);
      if (this.shuttingDown || this.workspaceMutationEpoch !== startEpoch) return;
      if (JSON.stringify(this.buildSortedWorkspaceDirectory()) !== prevSig) {
        this.broadcastWorkspaceDirectory();
        this.broadcastChangedWorkspaceThreads(prevThreadSigs);
      }
    })().finally(() => {
      if (this.workspacesDirBgRefreshInFlight === task) {
        this.workspacesDirBgRefreshInFlight = null;
      }
    });
    this.workspacesDirBgRefreshInFlight = task;
    return task;
  }

  async createWorkspace(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor> {
    this.assertReady();
    if (typeof this.client.createWorkspace !== "function") {
      throw createDaemonError(
        "UNSUPPORTED_BY_BACKEND",
        "Connected Paseo host does not support workspace creation",
      );
    }

    let source: Record<string, unknown>;
    if (options.kind === "directory") {
      let targetPath = options.path?.trim();
      if (!targetPath && options.projectId) {
        let proj = this.projects.get(options.projectId);
        if (!proj) {
          await this.refreshProjectsCache();
          proj = this.projects.get(options.projectId);
        }
        targetPath = proj?.rootPath;
        if (!targetPath) {
          for (const ws of this.workspaces.values()) {
            if (ws.projectId === options.projectId && ws.cwd) {
              targetPath = ws.cwd;
              break;
            }
          }
        }
      }
      if (!targetPath) {
        throw createDaemonError(
          "INVALID_WORKSPACE",
          "Directory workspace requires a path or a known projectId",
        );
      }
      source = {
        kind: "directory",
        path: toHostOsPath(targetPath),
        ...(options.projectId ? { projectId: options.projectId } : {}),
      };
    } else {
      const cwd = options.path?.trim() ? toHostOsPath(options.path.trim()) : undefined;
      if (!cwd && !options.projectId) {
        throw createDaemonError(
          "INVALID_WORKSPACE",
          "Worktree workspace requires a projectId or repository path",
        );
      }
      const action = options.mode ?? "branch-off";
      source = {
        kind: "worktree",
        ...(cwd ? { cwd } : {}),
        ...(options.projectId ? { projectId: options.projectId } : {}),
        action,
        ...(options.branchName
          ? action === "checkout"
            ? { refName: options.branchName, branchName: options.branchName }
            : { branchName: options.branchName }
          : {}),
        ...(options.baseBranch ? { baseBranch: options.baseBranch } : {}),
      };
    }

    const res = await this.client.createWorkspace({
      source,
      ...(options.title?.trim() ? { title: options.title.trim() } : {}),
    });
    if (typeof res?.error === "string" && res.error.trim().length > 0) {
      throw createDaemonError("CREATE_WORKSPACE_FAILED", res.error.trim());
    }

    let rawWs = res?.creation?.workspace ?? res?.workspace ?? null;
    const createdId = res?.creation?.workspaceId?.trim() || rawWs?.id?.trim();
    if (!rawWs && createdId && typeof this.client.findWorkspace === "function") {
      rawWs = await this.client.findWorkspace(createdId).catch(() => null);
    }
    if (!rawWs && createdId) {
      await this.refreshWorkspacesCache({ forceFresh: true });
      const cached = this.workspaces.get(createdId);
      if (cached) {
        this.broadcastWorkspaceDirectory();
        return cached;
      }
    }
    if (!rawWs || !isVisiblePaseoWorkspace(rawWs)) {
      throw createDaemonError(
        "CREATE_WORKSPACE_FAILED",
        "Paseo did not return the created workspace details",
      );
    }
    this.workspaceSupportDetected = true;
    if (!this.workspaceObservation && !this.shuttingDown) {
      this.startWorkspaceObservation();
    }
    const desc = this.upsertWorkspaceFromPaseo(rawWs, true);
    if (!desc) {
      throw createDaemonError("CREATE_WORKSPACE_FAILED", "Created workspace is not visible");
    }
    return desc;
  }

  async renameWorkspace(workspaceId: string, titleInput: string): Promise<WorkspaceDescriptor> {
    this.assertReady();
    if (typeof this.client.setWorkspaceTitle !== "function") {
      throw createDaemonError(
        "UNSUPPORTED_BY_BACKEND",
        "Connected Paseo host does not support workspace renaming",
      );
    }
    const cleanId = workspaceId.trim();
    const trimmed = titleInput.trim();
    if (!cleanId) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", "Workspace ID must not be empty");
    }
    if (!trimmed) {
      throw createDaemonError("INVALID_TITLE", "Workspace title must not be empty");
    }
    let existing = this.workspaces.get(cleanId);
    if (!existing && typeof this.client.findWorkspace === "function") {
      const found = await this.client.findWorkspace(cleanId).catch(() => null);
      if (found && isVisiblePaseoWorkspace(found)) {
        existing = this.upsertWorkspaceFromPaseo(found, false) ?? undefined;
      }
    }
    if (!existing) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", `Workspace not found in Paseo: ${cleanId}`);
    }
    const res = await this.client.setWorkspaceTitle(cleanId, trimmed);
    if (res && res.accepted === false) {
      throw createDaemonError(
        "RENAME_WORKSPACE_FAILED",
        res.error?.trim() || "Failed to rename workspace in Paseo",
      );
    }
    const latest = this.workspaces.get(cleanId);
    if (!latest) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", `Workspace was removed during rename: ${cleanId}`);
    }
    this.workspaceMutationEpoch += 1;
    const updated: WorkspaceDescriptor = {
      ...latest,
      title: clipStringBounded(res?.title?.trim() || trimmed, 160),
    };
    this.workspaces.set(cleanId, updated);
    this.broadcastWorkspaceDirectory();
    this.broadcastThreadsForWorkspace(cleanId);
    return updated;
  }

  async archiveWorkspace(workspaceId: string): Promise<{ archived: true; workspaceId: string }> {
    this.assertReady();
    if (typeof this.client.archiveWorkspace !== "function") {
      throw createDaemonError(
        "UNSUPPORTED_BY_BACKEND",
        "Connected Paseo host does not support workspace archiving",
      );
    }
    const cleanId = workspaceId.trim();
    if (!cleanId) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", "Workspace ID must not be empty");
    }
    if (!this.workspaces.has(cleanId) && typeof this.client.findWorkspace === "function") {
      const found = await this.client.findWorkspace(cleanId).catch(() => null);
      if (!found || !isVisiblePaseoWorkspace(found)) {
        throw createDaemonError("WORKSPACE_NOT_FOUND", `Workspace not found in Paseo: ${cleanId}`);
      }
    }
    const res = await this.client.archiveWorkspace(cleanId);
    if (res && typeof res === "object") {
      if (typeof res.error === "string" && res.error.trim().length > 0) {
        throw createDaemonError("ARCHIVE_WORKSPACE_FAILED", res.error.trim());
      }
      if (res.canceled === true) {
        throw createDaemonError("ARCHIVE_WORKSPACE_FAILED", "Workspace archive was canceled");
      }
      if ("archivedAt" in res && (res.archivedAt === null || res.archivedAt === "")) {
        throw createDaemonError("ARCHIVE_WORKSPACE_FAILED", "Workspace could not be archived");
      }
    }
    this.workspaceMutationEpoch += 1;
    this.workspaces.delete(cleanId);
    for (const [tid, state] of Array.from(this.threads.entries())) {
      if (state.agent.workspaceId?.trim() === cleanId) {
        this.removeAgentState(tid, true);
      }
    }
    this.broadcastWorkspaceDirectory();
    return { archived: true, workspaceId: cleanId };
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
  // Timeline Subscription & Event Translation
  // -------------------------------------------------------------------------

  private syncEpochFor(state: ThreadBridgeState): string {
    const cleanNs =
      (state.syncEpochNamespace || this.bridgeInstanceId).replace(/[\x00-\x1f\x7f\s:]/g, "").slice(0, 64) ||
      this.bridgeInstanceId;
    return `paseo:${cleanNs}:${state.syncGeneration}`;
  }

  private buildSyncBatchMessage(
    state: ThreadBridgeState,
    afterSeq: number,
    clientSyncEpoch?: string,
    forceFullReset = false,
  ): ThreadSyncBatchMessage {
    const threadId = state.agent.id;
    const syncEpoch = this.syncEpochFor(state);
    let effectiveAfterSeq = forceFullReset ? 0 : afterSeq;
    let fullReset = forceFullReset;

    if (!forceFullReset) {
      if (clientSyncEpoch !== undefined) {
        // Epoch-aware client: signal explicit fullReset if bridge restarted, Paseo
        // timeline epoch shifted, ring buffer evicted missed events, or client seq
        // outpaced host seq. Otherwise serve strictly incremental delta events.
        if (
          afterSeq > 0 &&
          (clientSyncEpoch !== syncEpoch ||
            afterSeq > state.latestSeq ||
            (state.evictedUpToSeq > 0 && afterSeq < state.evictedUpToSeq))
        ) {
          effectiveAfterSeq = 0;
          fullReset = true;
        }
      } else if (
        afterSeq > 0 &&
        (afterSeq > state.latestSeq ||
          (state.evictedUpToSeq > 0 && afterSeq < state.evictedUpToSeq))
      ) {
        // Legacy client without syncEpoch whose afterSeq cannot be reconciled with
        // current state: never mutate state.latestSeq; force a clean fullReset instead.
        effectiveAfterSeq = 0;
        fullReset = true;
      }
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
      syncEpoch,
    };
    const baseOverheadBytes = Buffer.byteLength(JSON.stringify({ ...baseEnvelope, fullReset: true }), "utf8");
    const eventBudgetBytes = Math.max(64 * 1024, MAX_SYNC_BATCH_BYTES - baseOverheadBytes);
    const filteredEvents = state.events.filter((e) => e.seq > effectiveAfterSeq);
    const boundedEvents = boundSyncBatchEvents(filteredEvents, eventBudgetBytes);
    const locallyTruncated = boundedEvents.length < filteredEvents.length;
    if (clientSyncEpoch !== undefined && effectiveAfterSeq > 0 && locallyTruncated) {
      fullReset = true;
    }
    const hasOlder =
      locallyTruncated ||
      (effectiveAfterSeq === 0 && (state.hasOlderUpstream || state.evictedUpToSeq > 0));
    const firstSeq =
      boundedEvents[0]?.seq ??
      (effectiveAfterSeq === 0
        ? state.events[0]?.seq ??
          (state.historySourceCursor
            ? Math.max(1, state.latestSeq + 1, state.historySourceCursor.seq + 1)
            : undefined)
        : undefined);
    const beforeSourceSeq =
      state.historySourceCursor && state.historySourceCursor.seq > 0
        ? state.historySourceCursor.seq
        : undefined;
    const historyCursor = hasOlder && firstSeq !== undefined
      ? encodePaseoHistoryCursor({
          v: 1,
          epoch: state.timelineEpoch,
          beforeSeq: firstSeq,
          ...(beforeSourceSeq !== undefined ? { beforeSourceSeq } : {}),
          ...(state.historySourceCursor ? { sourceCursor: state.historySourceCursor } : {}),
          hasOlder: state.hasOlderUpstream || state.evictedUpToSeq > 0,
        })
      : undefined;

    return {
      ...baseEnvelope,
      events: boundedEvents,
      ...(fullReset ? { fullReset: true } : {}),
      ...(hasOlder ? { hasOlder: true } : {}),
      ...(historyCursor ? { historyCursor } : {}),
    };
  }

  private async maybeRestoreThreadSnapshotFromDisk(state: ThreadBridgeState): Promise<void> {
    if (state.hasSnapshotData || state.snapshotLoadedFromDisk || !this.snapshotStore) {
      return;
    }
    if (state.loadingSnapshot) {
      await state.loadingSnapshot;
      return;
    }
    const threadId = state.agent.id;
    const task = (async () => {
      const snap = await this.snapshotStore!.load(threadId).catch(() => null);
      if (this.shuttingDown || this.threads.get(threadId) !== state) return;
      state.snapshotLoadedFromDisk = true;
      if (!snap || state.hydrated || state.hasSnapshotData || state.events.length > 0) return;
      if ((snap.evictedUpToSeq > 0 || snap.hasOlderUpstream === true) && !snap.historySourceCursor) {
        void this.snapshotStore!.delete(threadId);
        return;
      }
      state.events = snap.events.slice(-MAX_CACHED_EVENTS_PER_THREAD);
      state.latestSeq = Math.max(state.latestSeq, snap.latestSeq);
      state.timelineEpoch = snap.timelineEpoch;
      // Only reuse the persisted syncEpoch across restarts when the previous run
      // completed a clean flushAndClose(); unclean/crashed snapshots keep a fresh
      // bridgeInstanceId namespace so mobile clients safely perform fullReset.
      if (snap.syncEpochPreservable) {
        if (snap.syncEpochNamespace) {
          state.syncEpochNamespace = snap.syncEpochNamespace;
        }
        if (typeof snap.syncGeneration === "number") {
          state.syncGeneration = snap.syncGeneration;
        }
      }
      state.evictedUpToSeq = snap.evictedUpToSeq;
      state.hasOlderUpstream = snap.hasOlderUpstream === true;
      state.historySourceCursor = snap.historySourceCursor
        ? { ...snap.historySourceCursor }
        : undefined;
      state.timelineSourceSeqByEventSeq.clear();
      for (const [eventSeq, sourceSeq] of snap.timelineSourceSeqByEventSeq ?? []) {
        state.timelineSourceSeqByEventSeq.set(eventSeq, sourceSeq);
      }
      state.maxSeenSeqByEpoch.clear();
      for (const [ep, maxSeq] of snap.maxSeenSeqByEpoch) {
        state.maxSeenSeqByEpoch.set(ep, maxSeq);
      }
      state.seenSourceSeqKeys.clear();
      for (const key of snap.seenSourceSeqKeys) {
        state.seenSourceSeqKeys.add(key);
      }
      state.seenToolCallIds.clear();
      for (const toolId of snap.seenToolCallIds) {
        recordSeenToolCallId(state.seenToolCallIds, toolId);
      }
      if (state.commands.length === 0 && snap.commands.length > 0) {
        state.commands = snap.commands.map((c) => ({ ...c }));
      }
      state.hasSnapshotData = state.events.length > 0;
      if (snap.syncEpochPreservable && state.hasSnapshotData) {
        // SnapshotStore.load() revoked the prior run's clean lease on disk before
        // returning syncEpochPreservable: true; schedule a rewrite under this runId
        // so clean shutdown re-certifies this snapshot without relying on stale runIds.
        this.scheduleSnapshotPersist(state);
      }
    })().finally(() => {
      if (state.loadingSnapshot === task) {
        state.loadingSnapshot = undefined;
      }
    });
    state.loadingSnapshot = task;
    await task;
  }

  private scheduleSnapshotPersist(state: ThreadBridgeState): void {
    if (!this.snapshotStore || this.shuttingDown || !state.hasSnapshotData || state.events.length === 0) {
      return;
    }
    const snapshot: PersistedThreadSnapshot = {
      v: 1,
      threadId: state.agent.id,
      savedAt: Date.now(),
      ...(state.agent.updatedAt ? { agentUpdatedAt: state.agent.updatedAt } : {}),
      timelineEpoch: state.timelineEpoch,
      syncEpochNamespace: state.syncEpochNamespace,
      syncGeneration: state.syncGeneration,
      latestSeq: state.latestSeq,
      evictedUpToSeq: state.evictedUpToSeq,
      hasOlderUpstream: state.hasOlderUpstream,
      ...(state.historySourceCursor ? { historySourceCursor: { ...state.historySourceCursor } } : {}),
      timelineSourceSeqByEventSeq: Array.from(state.timelineSourceSeqByEventSeq.entries()),
      maxSeenSeqByEpoch: Array.from(state.maxSeenSeqByEpoch.entries()),
      seenSourceSeqKeys: Array.from(state.seenSourceSeqKeys),
      seenToolCallIds: Array.from(state.seenToolCallIds),
      commands: state.commands.map((c) => ({ ...c })),
      events: state.events.slice(),
    };
    this.snapshotStore.scheduleSave(snapshot);
  }

  async subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
    clientSyncEpoch?: string,
  ): Promise<ThreadSyncBatchMessage> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);

    // Register subscriber and attach upstream Paseo timeline stream BEFORE
    // hydrating history so live events emitted during hydration are buffered without gaps.
    // Mark `sub` as pending its initial sync_batch so concurrent background hydration
    // broadcasts can never arrive ahead of this caller's subscribeThread response.
    this.clearWarmUnsubscribed(threadId);
    let set = this.threadSubscribers.get(threadId);
    if (!set) {
      set = new Set();
      this.threadSubscribers.set(threadId, set);
    }
    set.add(sub);
    state.pendingSyncBatchSubscribers.add(sub);

    try {
      for (let attempt = 0; attempt < 2; attempt += 1) {
        this.ensureTimelineSubscription(state);
        if (!state.hydrated) {
          await this.maybeRestoreThreadSnapshotFromDisk(state);
          if (this.shuttingDown) {
            throw createDaemonError("SHUTTING_DOWN", "Paseo bridge is shutting down");
          }
          if (this.threads.get(threadId) !== state) {
            throw createDaemonError("THREAD_NOT_FOUND", `Thread was removed during subscription: ${threadId}`);
          }
        }

        let servedStaleSnapshot = false;
        if (!state.hydrated && state.hasSnapshotData) {
          const gen = state.hydrationGeneration;
          const hydrateWork = this.ensureHydrated(state);
          // Attach an observer so background failure after stale snapshot fallback
          // never turns into an unhandled promise rejection.
          void hydrateWork.catch(() => {
            if (
              state.staleSnapshotServed &&
              !this.shuttingDown &&
              this.threads.get(threadId) === state &&
              state.hydrationGeneration === gen
            ) {
              this.handleTimelineSubscriptionError(state, /* preserveStaleRetry = */ true);
            }
          });

          if (this.staleSnapshotGraceMs === 0) {
            state.staleSnapshotServed = true;
            servedStaleSnapshot = true;
          } else {
            let graceTimer: ReturnType<typeof setTimeout> | undefined;
            const outcome = await Promise.race<
              { kind: "resolved" } | { kind: "rejected"; err: unknown } | { kind: "timeout" }
            >([
              hydrateWork.then(
                () => ({ kind: "resolved" as const }),
                (err: unknown) => ({ kind: "rejected" as const, err }),
              ),
              new Promise<{ kind: "timeout" }>((resolve) => {
                graceTimer = setTimeout(() => resolve({ kind: "timeout" }), this.staleSnapshotGraceMs);
              }),
            ]);
            if (graceTimer) clearTimeout(graceTimer);
            if (outcome.kind === "rejected") {
              throw outcome.err;
            }
            if (outcome.kind === "timeout") {
              state.staleSnapshotServed = true;
              servedStaleSnapshot = true;
            }
          }
        } else {
          await this.ensureHydrated(state);
        }

        if (this.shuttingDown) {
          throw createDaemonError("SHUTTING_DOWN", "Paseo bridge is shutting down");
        }
        if (this.threads.get(threadId) !== state) {
          throw createDaemonError("THREAD_NOT_FOUND", `Thread was removed during subscription: ${threadId}`);
        }
        if ((state.hydrated || servedStaleSnapshot) && state.timelineSub) {
          break;
        }
      }
    } catch (err) {
      state.pendingSyncBatchSubscribers.delete(sub);
      this.unsubscribeThread(threadId, sub);
      throw err;
    }

    const batch = this.buildSyncBatchMessage(state, afterSeq, clientSyncEpoch);
    state.pendingSyncBatchSubscribers.delete(sub);
    return batch;
  }

  async getThreadHistory(
    threadId: string,
    rawCursor: string,
    clientSyncEpoch?: string,
  ): Promise<ThreadHistoryPage> {
    this.assertReady();
    const state = await this.ensureThreadState(threadId);
    const syncEpoch = this.syncEpochFor(state);
    if (clientSyncEpoch !== undefined && clientSyncEpoch !== syncEpoch) {
      throw createDaemonError("SYNC_EPOCH_CHANGED", "Timeline changed while reading older history");
    }
    const cursor = decodePaseoHistoryCursor(rawCursor);
    if (cursor.hasOlder && cursor.epoch !== state.timelineEpoch) {
      throw createDaemonError("INVALID_HISTORY_CURSOR", "History cursor belongs to a different timeline");
    }
    if (!cursor.hasOlder && cursor.epoch && state.timelineEpoch && cursor.epoch !== state.timelineEpoch) {
      throw createDaemonError("INVALID_HISTORY_CURSOR", "History cursor belongs to a different timeline");
    }
    const eventBudgetBytes = Math.max(64 * 1024, MAX_SYNC_BATCH_BYTES - 64 * 1024);
    const localEvents = state.events.filter((event) => event.seq < cursor.beforeSeq);
    if (localEvents.length > 0) {
      const events = boundSyncBatchEvents(localEvents, eventBudgetBytes);
      const hasOlder = events.length < localEvents.length || cursor.hasOlder;
      return {
        threadId,
        events,
        hasOlder,
        ...(hasOlder && events.length > 0
          ? { nextCursor: encodePaseoHistoryCursor({ ...cursor, beforeSeq: events[0]!.seq }) }
          : {}),
        syncEpoch,
      };
    }
    if (!cursor.hasOlder) {
      return { threadId, events: [], hasOlder: false, syncEpoch };
    }
    const sourceCursor = cursor.sourceCursor;
    if (!sourceCursor || sourceCursor.epoch !== state.timelineEpoch) {
      throw createDaemonError("HISTORY_CURSOR_UNAVAILABLE", "Older Paseo history requires timeline rehydration");
    }

    const page = await this.client.fetchAgentTimeline(threadId, {
      direction: "before",
      cursor: { ...sourceCursor },
      limit: this.maxInitialTimelineEntries,
    });
    if (typeof page.epoch === "string" && page.epoch !== state.timelineEpoch) {
      throw createDaemonError("SYNC_EPOCH_CHANGED", "Paseo timeline changed while reading older history");
    }
    const nextSourceCursor = page.startCursor &&
      typeof page.startCursor.epoch === "string" &&
      Number.isSafeInteger(page.startCursor.seq)
      ? { ...page.startCursor }
      : undefined;
    const sourceBound = cursor.beforeSourceSeq ?? cursor.beforeSeq;
    const seenToolCallIds = new Set<string>();
    const mappedEvents: EventRecord[] = [];
    for (const entry of page.entries ?? []) {
      if (!entry?.item) continue;
      const sourceSeq = typeof entry.seqEnd === "number" ? entry.seqEnd : entry.seqStart;
      if (!Number.isSafeInteger(sourceSeq) || (sourceSeq ?? 0) <= 0) {
        throw createDaemonError("INVALID_HISTORY_PAGE", "Paseo history entry is missing its source sequence");
      }
      if (sourceSeq! >= sourceBound) continue;
      const mapped = mapPaseoTimelineItemToEvent(
        entry.item,
        seenToolCallIds,
        `tc_history_${sourceSeq}`,
      );
      if (!mapped) continue;
      mappedEvents.push({
        seq: sourceSeq!,
        ts: parseIsoTimestampMs(entry.timestamp),
        threadId,
        segmentId: segmentIdForAgent(threadId),
        kind: mapped.kind,
        payload: mapped.payload,
      });
    }
    mappedEvents.sort((a, b) => a.seq - b.seq);
    if (mappedEvents.length === 0) {
      const hasOlder = page.hasOlder === true;
      if (hasOlder && (!nextSourceCursor || nextSourceCursor.seq === sourceCursor.seq)) {
        throw createDaemonError("HISTORY_CURSOR_STALLED", "Paseo history cursor did not advance");
      }
      const nextBeforeSourceSeq =
        nextSourceCursor && nextSourceCursor.seq > 0
          ? Math.min(sourceBound, nextSourceCursor.seq)
          : sourceBound;
      return {
        threadId,
        events: [],
        hasOlder,
        ...(hasOlder
          ? {
              nextCursor: encodePaseoHistoryCursor({
                ...cursor,
                beforeSourceSeq: nextBeforeSourceSeq,
                sourceCursor: nextSourceCursor,
                hasOlder: true,
              }),
            }
          : {}),
        syncEpoch,
      };
    }

    const events = boundSyncBatchEvents(mappedEvents, eventBudgetBytes);
    const pageTruncated = events.length < mappedEvents.length;
    const hasOlder = pageTruncated || page.hasOlder === true;
    const continuationSource = pageTruncated ? sourceCursor : nextSourceCursor;
    if (hasOlder && !continuationSource) {
      throw createDaemonError("HISTORY_CURSOR_STALLED", "Paseo history page has no continuation cursor");
    }
    const nextBeforeSourceSeq = pageTruncated
      ? events[0]!.seq
      : continuationSource && continuationSource.seq > 0
        ? Math.min(events[0]!.seq, continuationSource.seq)
        : events[0]!.seq;
    return {
      threadId,
      events,
      hasOlder,
      ...(hasOlder
        ? {
            nextCursor: encodePaseoHistoryCursor({
              ...cursor,
              beforeSeq: Math.min(cursor.beforeSeq, events[0]!.seq),
              beforeSourceSeq: nextBeforeSourceSeq,
              sourceCursor: continuationSource,
              hasOlder: true,
            }),
          }
        : {}),
      syncEpoch,
    };
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    const state = this.threads.get(threadId);
    state?.pendingSyncBatchSubscribers.delete(sub);
    const set = this.threadSubscribers.get(threadId);
    if (!set) return;
    set.delete(sub);
    if (set.size === 0) {
      this.threadSubscribers.delete(threadId);
      this.scheduleWarmReleaseOrDetach(threadId);
    }
  }

  private clearWarmUnsubscribed(threadId: string): void {
    this.warmUnsubscribedOrder.delete(threadId);
    const state = this.threads.get(threadId);
    if (state?.warmReleaseTimer) {
      clearTimeout(state.warmReleaseTimer);
      state.warmReleaseTimer = undefined;
    }
  }

  private scheduleWarmReleaseOrDetach(threadId: string): void {
    const state = this.threads.get(threadId);
    if (!state) return;
    if (
      this.shuttingDown ||
      this.warmUnsubscribeTtlMs <= 0 ||
      this.maxWarmUnsubscribedThreads <= 0 ||
      !state.hydrated ||
      !state.timelineSub
    ) {
      void this.releaseTimelineSubscription(threadId);
      return;
    }
    // Keep recently viewed threads warm in memory so tab switching & quick
    // reconnects hit `state.hydrated === true` with zero upstream round-trips.
    this.clearWarmUnsubscribed(threadId);
    this.warmUnsubscribedOrder.add(threadId);
    const timer = setTimeout(() => {
      state.warmReleaseTimer = undefined;
      this.warmUnsubscribedOrder.delete(threadId);
      if (this.threads.get(threadId) !== state) return;
      if ((this.threadSubscribers.get(threadId)?.size ?? 0) === 0) {
        void this.releaseTimelineSubscription(threadId);
      }
    }, this.warmUnsubscribeTtlMs);
    timer.unref?.();
    state.warmReleaseTimer = timer;

    while (this.warmUnsubscribedOrder.size > this.maxWarmUnsubscribedThreads) {
      const oldestId = this.warmUnsubscribedOrder.values().next().value;
      if (!oldestId) break;
      this.warmUnsubscribedOrder.delete(oldestId);
      if (oldestId === threadId) continue;
      if ((this.threadSubscribers.get(oldestId)?.size ?? 0) === 0) {
        void this.releaseTimelineSubscription(oldestId);
      }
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
    if (state.resubscribeTimer) {
      clearTimeout(state.resubscribeTimer);
      state.resubscribeTimer = undefined;
    }
    if (state.timelineSub) return;
    const threadId = state.agent.id;
    let handle: PaseoSubscriptionHandle | undefined;
    handle = this.client.subscribeAgentTimeline(threadId, (msg) => {
      if (this.shuttingDown || this.threads.get(threadId) !== state || state.timelineSub !== handle) return;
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
    state.timelineSub = handle;
  }

  private handleTimelineSubscriptionError(state: ThreadBridgeState, preserveStaleRetry = false): void {
    const threadId = state.agent.id;
    this.clearWarmUnsubscribed(threadId);
    const prevSub = state.timelineSub;
    state.timelineSub = undefined;
    if (prevSub) {
      void releaseSubscriptionHandle(prevSub);
    }
    const wasHydrated = state.hydrated;
    state.hydrated = false;
    // Preserve staleSnapshotServed while any already-served subscriber remains
    // attached so a subsequent hydration (e.g., triggered by another subscriber
    // before resubscribeTimer fires) still broadcasts authoritative deltas.
    const activeSubs = this.threadSubscribers.get(threadId);
    let hasActiveServedSubscriber = false;
    if (activeSubs) {
      for (const s of activeSubs) {
        if (!state.pendingSyncBatchSubscribers.has(s)) {
          hasActiveServedSubscriber = true;
          break;
        }
      }
    }
    if (!hasActiveServedSubscriber) {
      state.staleSnapshotServed = false;
    }
    const shouldRehydrate = preserveStaleRetry || !wasHydrated || state.staleSnapshotServed;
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

    const executeResubscribe = () => {
      if (
        this.shuttingDown ||
        this.threads.get(threadId) !== state ||
        (this.threadSubscribers.get(threadId)?.size ?? 0) === 0
      ) {
        return;
      }
      this.ensureTimelineSubscription(state);
      if (shouldRehydrate) {
        // Retry full hydration and only mark hydrated once fetchAgentTimeline succeeds.
        const retryGen = state.hydrationGeneration;
        if (preserveStaleRetry || hasActiveServedSubscriber) {
          state.staleSnapshotServed = true;
        }
        void this.ensureHydrated(state).catch(() => {
          if (
            !this.shuttingDown &&
            this.threads.get(threadId) === state &&
            state.hydrationGeneration === retryGen
          ) {
            this.handleTimelineSubscriptionError(state, preserveStaleRetry || hasActiveServedSubscriber);
          }
        });
      } else {
        state.hydrated = true;
        this.resyncThreadAfterReconnect(state);
      }
    };

    const scheduleTimer = () => {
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
        if (state.hydrating) {
          const inFlight = state.hydrating;
          const genAtFire = state.hydrationGeneration;
          void inFlight.catch(() => undefined).finally(() => {
            if (
              this.shuttingDown ||
              this.threads.get(threadId) !== state ||
              (this.threadSubscribers.get(threadId)?.size ?? 0) === 0 ||
              state.hydrationGeneration !== genAtFire ||
              state.timelineSub ||
              state.resubscribeTimer
            ) {
              return;
            }
            if (state.hydrating) {
              scheduleTimer();
              return;
            }
            executeResubscribe();
          });
          return;
        }
        executeResubscribe();
      }, this.resubscribeRetryMs);
      timer.unref?.();
      state.resubscribeTimer = timer;
    };

    scheduleTimer();
  }

  private releaseTimelineSubscription(threadId: string): Promise<void> {
    this.clearWarmUnsubscribed(threadId);
    const state = this.threads.get(threadId);
    if (!state) return Promise.resolve();
    if (state.resubscribeTimer) {
      clearTimeout(state.resubscribeTimer);
      state.resubscribeTimer = undefined;
    }
    // Mark unhydrated so any future re-subscription fetches events emitted while detached
    state.hydrationGeneration += 1;
    state.hydrated = false;
    state.staleSnapshotServed = false;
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
      startCursor?: PaseoTimelineCursor | null;
      hasOlder?: boolean;
      entries?: Array<{
        item?: PaseoTimelineItemLike;
        timestamp?: string;
        seqStart?: number;
        seqEnd?: number;
      }>;
    } | null | undefined,
    broadcast: boolean,
    pageLimit = this.maxInitialTimelineEntries,
  ): { fullReset: boolean; appendedEvents: EventRecord[] } {
    const epoch = typeof page?.epoch === "string" ? page.epoch : "";
    const entries = page?.entries ?? [];
    const hadRetainedEvents = state.events.length > 0;
    let fullReset = false;
    if (epoch) {
      if (state.timelineEpoch && state.timelineEpoch !== epoch) {
        state.events.length = 0;
        state.evictedUpToSeq = 0;
        state.seenToolCallIds.clear();
        state.timelineSourceSeqByEventSeq.clear();
        state.timelineEpoch = epoch;
        state.syncGeneration += 1;
        fullReset = true;
      } else if (!state.timelineEpoch) {
        state.timelineEpoch = epoch;
      }
    }
    if (!fullReset && state.events.length > 0 && pageLimit > 0 && entries.length >= pageLimit) {
      const prevMax = state.maxSeenSeqByEpoch.get(epoch);
      let firstEffectiveEnd: number | undefined;
      for (const entry of entries) {
        const sEnd = typeof entry?.seqEnd === "number" ? entry.seqEnd : typeof entry?.seqStart === "number" ? entry.seqStart : undefined;
        if (sEnd !== undefined) {
          firstEffectiveEnd = sEnd;
          break;
        }
      }
      if (prevMax !== undefined && firstEffectiveEnd !== undefined && firstEffectiveEnd > prevMax) {
        // Entire fetched tail window advanced beyond our last cached seq while detached
        // or reconnecting; drop pre-gap events and bump syncGeneration so clients get fullReset.
        state.events.length = 0;
        state.evictedUpToSeq = 0;
        state.seenToolCallIds.clear();
        state.timelineSourceSeqByEventSeq.clear();
        state.syncGeneration += 1;
        fullReset = true;
      }
    }
    const appendedEvents: EventRecord[] = [];
    const validStartCursor = page?.startCursor &&
      typeof page.startCursor.epoch === "string" &&
      Number.isSafeInteger(page.startCursor.seq)
      ? page.startCursor
      : undefined;
    if (!hadRetainedEvents || fullReset) {
      state.hasOlderUpstream = page?.hasOlder === true;
      state.historySourceCursor = validStartCursor ? { ...validStartCursor } : undefined;
    } else if (
      !state.historySourceCursor &&
      validStartCursor &&
      state.evictedUpToSeq === 0 &&
      page?.hasOlder === true
    ) {
      state.historySourceCursor = { ...validStartCursor };
      state.hasOlderUpstream = true;
    }
    for (const entry of entries) {
      if (!entry?.item) continue;
      const seqStart = typeof entry.seqStart === "number" ? entry.seqStart : undefined;
      const seqEnd = typeof entry.seqEnd === "number" ? entry.seqEnd : seqStart;
      if (this.recordOrSkipSourceEntry(state, epoch, seqStart, seqEnd)) {
        continue;
      }
      const mapped = mapPaseoTimelineItemToEvent(entry.item, state.seenToolCallIds);
      if (!mapped) {
        if (typeof seqEnd === "number" && Number.isSafeInteger(seqEnd) && seqEnd > state.latestSeq) {
          state.latestSeq = seqEnd;
        }
        continue;
      }
      const rec = this.appendEvent(
        state,
        mapped.kind,
        mapped.payload,
        parseIsoTimestampMs(entry.timestamp),
        broadcast,
        seqEnd,
      );
      appendedEvents.push(rec);
    }
    if (
      state.hasOlderUpstream &&
      validStartCursor &&
      Number.isSafeInteger(validStartCursor.seq) &&
      validStartCursor.seq > state.latestSeq
    ) {
      state.latestSeq = validStartCursor.seq;
    }
    return { fullReset, appendedEvents };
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

  private applyCommandsResult(
    state: ThreadBridgeState,
    cmdRes: { commands?: Array<{ name: string; description?: string }> } | null | undefined,
    broadcast: boolean,
  ): void {
    if (!Array.isArray(cmdRes?.commands)) return;
    const nextCommands: SlashCommandInfo[] = cmdRes.commands
      .filter((c) => typeof c.name === "string" && c.name.trim().length > 0)
      .map((c) => ({
        name: c.name.trim(),
        ...(c.description ? { description: c.description } : {}),
      }));
    const changed =
      nextCommands.length !== state.commands.length ||
      nextCommands.some(
        (c, i) =>
          c.name !== state.commands[i]?.name ||
          (c.description ?? "") !== (state.commands[i]?.description ?? ""),
      );
    if (!changed) return;
    state.commands = nextCommands;
    if (broadcast) {
      this.appendEvent(state, "commands_update", { commands: nextCommands }, Date.now(), true);
    }
    if (state.hydrated) {
      this.scheduleSnapshotPersist(state);
    }
  }

  private async ensureHydrated(state: ThreadBridgeState): Promise<void> {
    if (state.hydrated) return;
    while (state.hydrating) {
      const activeGen = state.hydratingGeneration;
      await state.hydrating.catch(() => undefined);
      if (state.hydrated) return;
      if (activeGen === state.hydrationGeneration) return;
    }
    const threadId = state.agent.id;
    const gen = state.hydrationGeneration;
    const startAgentVersion = state.agentSnapshotVersion;
    const isStillValid = (): boolean =>
      !this.shuttingDown && this.threads.get(threadId) === state && state.hydrationGeneration === gen;

    const work = (async () => {
      // Kick off timeline + optional enrichments in parallel so slow listCommands
      // or multi-subagent timeline queries never create a sequential waterfall.
      const agentBox: { settled: boolean; value: { agent: PaseoAgentSnapshotLike } | null } = {
        settled: false,
        value: null,
      };
      const agentPromise = this.client
        .fetchAgent(threadId)
        .catch(() => null)
        .then((res) => {
          agentBox.value = res;
          agentBox.settled = true;
          return res;
        });

      const commandsBox: {
        settled: boolean;
        value: { commands?: Array<{ name: string; description?: string }> } | null;
      } = { settled: false, value: null };
      const commandsPromise =
        typeof this.client.listCommands === "function"
          ? this.client
              .listCommands(threadId)
              .then((res) => {
                this.commandsSupported = true;
                commandsBox.value = res;
                commandsBox.settled = true;
                return res;
              })
              .catch((err) => {
                const msg = err instanceof Error ? err.message : String(err);
                if (/unsupported|not\s+implemented|unknown\s+method|method\s+not\s+found/i.test(msg)) {
                  this.commandsSupported = false;
                }
                commandsBox.value = null;
                commandsBox.settled = true;
                return null;
              })
          : (() => {
              commandsBox.settled = true;
              return Promise.resolve(null);
            })();

      const subagentsBox: { settled: boolean; value: HydratedProviderSubagentsData | null } = {
        settled: false,
        value: null,
      };
      const subagentsPromise = this.fetchProviderSubagentsData(threadId)
        .catch(() => null)
        .then((res) => {
          subagentsBox.value = res;
          subagentsBox.settled = true;
          return res;
        });

      // Critical path: await the conversation timeline itself.
      const page = await this.client.fetchAgentTimeline(threadId, {
        direction: "tail",
        limit: this.maxInitialTimelineEntries,
      });
      if (!isStillValid()) return;

      // Apply timeline first so seenToolCallIds is populated before subagent enrichment.
      const pageResult = this.applyTimelinePage(state, page, false);
      state.hasSnapshotData = state.events.length > 0;
      if (pageResult.fullReset && state.events.length === 0 && this.snapshotStore) {
        void this.snapshotStore.delete(threadId);
      }

      // If a client already received a stale cached snapshot while Paseo was cold-waking,
      // push the authoritative delta (or fullReset sync_batch on epoch/gap shift) live now.
      if (state.staleSnapshotServed) {
        if (pageResult.fullReset) {
          this.broadcastThread(threadId, this.buildSyncBatchMessage(state, 0, undefined, true));
        } else {
          for (const ev of pageResult.appendedEvents) {
            this.broadcastThread(threadId, { type: "event", event: ev });
          }
        }
      }

      // Give fast enrichments a brief grace window to ride in the initial sync_batch;
      // slow enrichments complete in the background and stream live updates instead
      // of stalling mobile conversation load. Skip the extra wait when a stale snapshot
      // was already served so buffered live events drain immediately.
      if (!state.staleSnapshotServed && (!agentBox.settled || !commandsBox.settled || !subagentsBox.settled)) {
        if (this.enrichmentGraceMs > 0) {
          let graceTimer: ReturnType<typeof setTimeout> | undefined;
          try {
            await Promise.race([
              Promise.all([agentPromise, commandsPromise, subagentsPromise]),
              new Promise<void>((resolve) => {
                graceTimer = setTimeout(resolve, this.enrichmentGraceMs);
                graceTimer.unref?.();
              }),
            ]);
          } finally {
            if (graceTimer) clearTimeout(graceTimer);
          }
        }
      }
      if (!isStillValid()) return;

      const broadcastEnrichments = state.staleSnapshotServed;
      // Mark hydrated BEFORE applying settled broadcastEnrichments so upsertAgentState
      // and syncPendingPermissionsFromSnapshot emit live permission/config/usage events
      // to clients that already received a stale snapshot, while pendingSyncBatchSubscribers
      // stay shielded until their own subscribeThread sync_batch is built.
      state.staleSnapshotServed = false;
      state.hydrated = true;

      if (agentBox.settled) {
        const freshAgent = agentBox.value;
        if (freshAgent?.agent && state.agentSnapshotVersion === startAgentVersion) {
          if (broadcastEnrichments) {
            this.upsertAgentState(freshAgent.agent, true);
          } else {
            this.upsertAgentState(freshAgent.agent, false, false);
          }
        }
      } else {
        void agentPromise.then((res) => {
          if (!isStillValid() || !state.hydrated || !res?.agent) return;
          if (state.agentSnapshotVersion !== startAgentVersion) return;
          this.upsertAgentState(res.agent, true);
        });
      }

      if (commandsBox.settled) {
        this.applyCommandsResult(state, commandsBox.value, broadcastEnrichments);
      } else {
        void commandsPromise.then((res) => {
          if (!isStillValid() || !state.hydrated) return;
          this.applyCommandsResult(state, res, true);
        });
      }

      if (subagentsBox.settled) {
        this.applyHydratedProviderSubagents(state, subagentsBox.value, broadcastEnrichments);
      } else {
        void subagentsPromise.then((data) => {
          if (!isStillValid() || !state.hydrated) return;
          this.applyHydratedProviderSubagents(state, data, true);
        });
      }

      this.drainBufferedStreamEvents(state);
      this.scheduleSnapshotPersist(state);
    })()
      .catch((err) => {
        state.bufferedStreamEvents.length = 0;
        throw err;
      })
      .finally(() => {
        if (state.hydrating === work) {
          state.hydrating = undefined;
          state.hydratingGeneration = undefined;
        }
      });

    state.hydrating = work;
    state.hydratingGeneration = gen;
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
          const resyncRes = this.applyTimelinePage(state, page, false, RECONNECT_RESYNC_TIMELINE_ENTRIES);
          state.hasSnapshotData = state.events.length > 0;
          if (resyncRes.fullReset) {
            if (state.events.length === 0 && this.snapshotStore) {
              void this.snapshotStore.delete(threadId);
            }
            this.broadcastThread(threadId, this.buildSyncBatchMessage(state, 0, undefined, true));
          } else {
            for (const ev of resyncRes.appendedEvents) {
              this.broadcastThread(threadId, { type: "event", event: ev });
            }
          }
          this.scheduleSnapshotPersist(state);
        }
        await this.hydrateProviderSubagents(state, gen, true);
        if (
          this.shuttingDown ||
          this.threads.get(threadId) !== state ||
          state.hydrationGeneration !== gen
        ) {
          return;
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
    if (typeof sourceSeqEnd === "number" && Number.isSafeInteger(sourceSeqEnd) && sourceSeqEnd > 0) {
      state.timelineSourceSeqByEventSeq.set(seq, sourceSeqEnd);
    }
    if (state.events.length > MAX_CACHED_EVENTS_PER_THREAD) {
      const removed = state.events.splice(0, state.events.length - MAX_CACHED_EVENTS_PER_THREAD);
      const lastRemoved = removed[removed.length - 1];
      if (lastRemoved) {
        state.evictedUpToSeq = Math.max(state.evictedUpToSeq, lastRemoved.seq);
        state.hasOlderUpstream = true;
      }
      let maxRemovedSourceSeq: number | undefined;
      for (const event of removed) {
        const s = state.timelineSourceSeqByEventSeq.get(event.seq);
        if (s !== undefined && (maxRemovedSourceSeq === undefined || s > maxRemovedSourceSeq)) {
          maxRemovedSourceSeq = s;
        }
        state.timelineSourceSeqByEventSeq.delete(event.seq);
      }
      const oldestRetained = state.events.find(
        (event) => state.timelineSourceSeqByEventSeq.has(event.seq),
      );
      const oldestSourceSeq = oldestRetained
        ? state.timelineSourceSeqByEventSeq.get(oldestRetained.seq)
        : undefined;
      if (oldestSourceSeq !== undefined && state.timelineEpoch) {
        state.historySourceCursor = { epoch: state.timelineEpoch, seq: oldestSourceSeq };
      } else if (maxRemovedSourceSeq !== undefined && state.timelineEpoch) {
        state.historySourceCursor = { epoch: state.timelineEpoch, seq: maxRemovedSourceSeq + 1 };
      } else {
        state.historySourceCursor = undefined;
      }
    }
    if (broadcast) {
      this.broadcastThread(state.agent.id, { type: "event", event: record });
    }
    if (state.hydrated || state.hasSnapshotData) {
      state.hasSnapshotData = true;
      this.scheduleSnapshotPersist(state);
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

    if (msg.type === "agent.provider_subagents.update") {
      this.handleProviderSubagentUpdate(state, msg.payload, true);
      return;
    }

    if (msg.type === "agent_permission_request") {
      const req = (msg.payload.request ?? msg.payload.permission) as PaseoPermissionRequestLike | undefined;
      if (req?.id) {
        const ts = parseIsoTimestampMs(typeof msg.payload.timestamp === "string" ? msg.payload.timestamp : undefined);
        this.recordPendingPermission(state, req, ts, true, true, true);
      }
      return;
    }

    if (msg.type === "agent_permission_resolved") {
      const requestId = typeof msg.payload.requestId === "string" ? msg.payload.requestId : "";
      if (requestId) {
        const ts = parseIsoTimestampMs(typeof msg.payload.timestamp === "string" ? msg.payload.timestamp : undefined);
        const resolution = msg.payload.resolution as { behavior?: string; selectedActionId?: string } | undefined;
        this.resolvePendingPermissionFromHost(state, requestId, resolution, ts, true);
      }
      return;
    }

    if (msg.type !== "agent_stream") return;
    const payload = msg.payload;
    const event = payload.event as Record<string, unknown> | undefined;
    if (!event || typeof event.type !== "string") return;

    const ts = parseIsoTimestampMs(typeof payload.timestamp === "string" ? payload.timestamp : undefined);
    const epoch = typeof payload.epoch === "string" ? payload.epoch : "";
    const streamSeq = typeof payload.seq === "number" ? payload.seq : undefined;
    if (epoch) {
      if (!state.timelineEpoch) {
        state.timelineEpoch = epoch;
      } else if (state.timelineEpoch !== epoch) {
        this.resyncThreadAfterReconnect(state);
        return;
      }
    }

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
        state.agentSnapshotVersion += 1;
        this.agentMutationEpoch += 1;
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
        for (const reqId of state.pendingPermissions.keys()) {
          this.markPermissionResolvedId(state, reqId);
        }
        state.pendingPermissions.clear();
        state.permissionUpstreamRequestIds.clear();
        state.permissionUpstreamOptionIds.clear();
        state.rawPermissionInputs.clear();
        state.livePermissionRecordedAt.clear();
        state.agent = { ...state.agent, status: "idle", updatedAt: new Date(ts).toISOString() };
        state.agentSnapshotVersion += 1;
        this.agentMutationEpoch += 1;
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
        for (const reqId of state.pendingPermissions.keys()) {
          this.markPermissionResolvedId(state, reqId);
        }
        state.pendingPermissions.clear();
        state.permissionUpstreamRequestIds.clear();
        state.permissionUpstreamOptionIds.clear();
        state.rawPermissionInputs.clear();
        state.livePermissionRecordedAt.clear();
        state.agent = { ...state.agent, status: "error", updatedAt: new Date(ts).toISOString() };
        state.agentSnapshotVersion += 1;
        this.agentMutationEpoch += 1;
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
        state.agentSnapshotVersion += 1;
        this.agentMutationEpoch += 1;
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
        const req = event.request as PaseoPermissionRequestLike | undefined;
        if (!req?.id) return;
        this.recordPendingPermission(state, req, ts, true, true, true);
        return;
      }
      case "permission_resolved": {
        const requestId = typeof event.requestId === "string" ? event.requestId : "";
        if (!requestId) return;
        const resolution = event.resolution as { behavior?: string; selectedActionId?: string } | undefined;
        this.resolvePendingPermissionFromHost(state, requestId, resolution, ts, true);
        return;
      }
      case "mode_changed": {
        const modeId = typeof event.currentModeId === "string" ? event.currentModeId : null;
        const availableModes = Array.isArray(event.availableModes)
          ? (event.availableModes as PaseoAgentSnapshotLike["availableModes"])
          : state.agent.availableModes;
        state.agent = { ...state.agent, currentModeId: modeId, availableModes };
        state.agentSnapshotVersion += 1;
        this.agentMutationEpoch += 1;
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
        state.agentSnapshotVersion += 1;
        this.agentMutationEpoch += 1;
        const cfg = this.buildConfigForState(state);
        this.appendEvent(state, "config_update", { ...cfg }, ts, true);
        return;
      }
      case "thinking_option_changed": {
        const thinkingOptionId =
          typeof event.thinkingOptionId === "string" ? event.thinkingOptionId : null;
        state.agent = { ...state.agent, thinkingOptionId };
        state.agentSnapshotVersion += 1;
        this.agentMutationEpoch += 1;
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
    const requestId = aliasPermissionId(rawOrAliasRequestId);
    if (state.replyingPermissionIds.has(requestId)) {
      throw createDaemonError("ALREADY_RESOLVED", `Permission request ${requestId} is already being resolved`);
    }
    let pending = state.pendingPermissions.get(requestId);
    if (!pending && !state.resolvedPermissionIds.has(requestId)) {
      const fresh = await this.client.fetchAgent(threadId).catch(() => null);
      if (fresh?.agent) {
        this.upsertAgentState(fresh.agent, false, false);
        const hostPerm = Array.isArray(fresh.agent.pendingPermissions)
          ? fresh.agent.pendingPermissions.find((p) => p?.id && aliasPermissionId(p.id) === requestId)
          : undefined;
        if (hostPerm && !state.pendingPermissions.has(requestId)) {
          this.recordPendingPermission(state, hostPerm, Date.now(), false, false);
        }
        pending = state.pendingPermissions.get(requestId);
      }
    }
    if (!pending) {
      throw createDaemonError("ALREADY_RESOLVED", `Permission request ${requestId} is no longer pending`);
    }

    const canonicalOptionId =
      optionId !== undefined && optionId.length > 0 ? aliasPermissionId(optionId) : optionId;
    const hasStructuredAnswer = Boolean(
      (extra?.answers && Object.keys(extra.answers).length > 0) ||
        (extra?.updatedInput && Object.keys(extra.updatedInput).length > 0),
    );
    if (outcome === "selected") {
      if (canonicalOptionId !== undefined && canonicalOptionId.length > 0) {
        const matchedOpt = pending.options.find((o) => o.optionId === canonicalOptionId);
        const validOption = pending.options.length === 0 ? hasStructuredAnswer : Boolean(matchedOpt);
        if (!validOption) {
          throw createDaemonError("INVALID_OPTION", `Invalid optionId: ${optionId}`);
        }
        if (
          matchedOpt &&
          hasStructuredAnswer &&
          (matchedOpt.kind.toLowerCase().startsWith("reject") || matchedOpt.kind.toLowerCase().startsWith("deny"))
        ) {
          throw createDaemonError("INVALID_OPTION", `Cannot combine reject optionId "${optionId}" with structured answers`);
        }
      } else if (!hasStructuredAnswer) {
        throw createDaemonError("INVALID_OPTION", "Selected permission reply requires a valid optionId or answers");
      }
    }

    const origInput = state.rawPermissionInputs.get(requestId);
    const response = mapKiteonPermissionReplyToPaseo(outcome, canonicalOptionId, pending, extra, origInput);
    const optionAliasMap = state.permissionUpstreamOptionIds.get(requestId);
    if (response.selectedActionId && optionAliasMap?.has(response.selectedActionId)) {
      response.selectedActionId = optionAliasMap.get(response.selectedActionId)!;
    }
    const upstreamRequestId = state.permissionUpstreamRequestIds.get(requestId) ?? rawOrAliasRequestId;
    state.replyingPermissionIds.add(requestId);
    try {
      await this.client.respondToPermission(threadId, upstreamRequestId, response);
    } finally {
      state.replyingPermissionIds.delete(requestId);
    }
    state.pendingPermissions.delete(requestId);
    state.rawPermissionInputs.delete(requestId);
    state.livePermissionRecordedAt.delete(requestId);
    state.permissionUpstreamRequestIds.delete(requestId);
    state.permissionUpstreamOptionIds.delete(requestId);
    state.agentSnapshotVersion += 1;
    this.agentMutationEpoch += 1;
    if (!state.resolvedPermissionIds.has(requestId)) {
      this.markPermissionResolvedId(state, requestId);
      if (state.hydrated || state.hasSnapshotData) {
        this.appendEvent(
          state,
          "permission_resolved",
          {
            requestId,
            outcome,
            ...(outcome === "selected" && canonicalOptionId ? { optionId: canonicalOptionId } : {}),
          },
          Date.now(),
          true,
        );
      }
    }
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
    state.agentSnapshotVersion += 1;
    this.agentMutationEpoch += 1;
    const cfg = this.buildConfigForState(state);
    if (state.hydrated || state.hasSnapshotData) {
      this.appendEvent(state, "config_update", { ...cfg }, Date.now(), true);
    }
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
        durationSeconds?: number | null;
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
        // Window length lets the client tell 5h / weekly / monthly bars apart; only whole positive seconds pass.
        const durationSeconds = typeof w.durationSeconds === "number" && Number.isFinite(w.durationSeconds) && w.durationSeconds > 0
          ? Math.round(w.durationSeconds)
          : undefined;
        out.push({
          id: clipStringBounded(winId, 64),
          label: clipStringBounded(rawLabel, 80),
          ...(usedPercent !== undefined ? { usedPercent } : {}),
          ...(remainingPercent !== undefined ? { remainingPercent } : {}),
          ...(resetsAt ? { resetsAt: clipStringBounded(resetsAt, 64) } : {}),
          tone,
          ...(durationSeconds !== undefined ? { durationSeconds } : {}),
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

    let usageRpcSucceeded = false;
    if (typeof this.client.listUsageReports === "function") {
      try {
        const res = await this.client.listUsageReports({ forceRefresh: Boolean(options?.forceRefresh) });
        usageRpcSucceeded = true;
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
        usageRpcSucceeded = true;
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

    this.providerUsageSupport = usageRpcSucceeded ? "native" : "partial";

    return {
      fetchedAt: now,
      source: "paseo",
      providers,
      localSummary,
    };
  }

  getCapabilities(): BackendCapabilitiesSnapshot {
    return {
      schemaVersion: 1,
      backendId: "paseo",
      displayName: "Paseo Desktop Bridge",
      continuityMode: "live_desktop",
      protocolSummary: "Official Apache-2.0 @getpaseo/client over loopback WebSocket",
      deleteSemantics: "archive",
      verificationTier: "gate0_verified",
      capabilities: {
        compliantAccess: { level: "native" },
        sessionCrud: {
          level: "emulated",
          reason: "Mobile delete maps to reversible Paseo archiveAgent to protect active desktop sessions.",
        },
        turnStreaming: { level: "native" },
        losslessSync: {
          level: "emulated",
          reason: "Process-lifetime monotonic seq with syncEpoch full resync on bridge restart.",
        },
        liveDesktopContinuity: { level: "native" },
        processTransparency: { level: "native" },
        structuredDiff: { level: "native" },
        permissionApproval: {
          level: "native",
          reason: "Tool approvals and structured question/plan/mode cards stay synchronized bidirectionally with desktop.",
        },
        runtimeControls: { level: "native" },
        imageAttachments: { level: "native" },
        historyPagination: { level: "native" },
        commandsAndContext: this.commandsSupported
          ? { level: "native" }
          : {
              level: "partial",
              reason: "Reports context usage when emitted by Paseo; connected host does not expose slash commands.",
            },
        workspaceHierarchy: this.workspaceSupportDetected
          ? { level: "native" }
          : {
              level: "unsupported",
              reason: "Connected Paseo host does not expose workspace directory endpoints.",
            },
        crossEngineHandoff: {
          level: "partial",
          reason: "Same-provider model switching is supported; cross-provider handoff inside one session is not supported by Paseo.",
        },
        providerUsage:
          this.providerUsageSupport === "native"
            ? { level: "native" }
            : {
                level: "partial",
                reason: "Reports local bridge activity summary; connected Paseo host does not expose upstream quota reports.",
              },
      },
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
    try {
      this.workspaceUnsubscribe?.();
    } catch {
      // ignore
    }
    this.workspaceUnsubscribe = null;
    this.workspaceObservationHealthy = false;
    if (this.workspaceObsRetryTimer) {
      clearTimeout(this.workspaceObsRetryTimer);
      this.workspaceObsRetryTimer = undefined;
    }
    if (this.workspaceObservation) {
      const obs = this.workspaceObservation;
      this.workspaceObservation = null;
      releases.push(obs.release().catch(() => undefined));
    }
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
