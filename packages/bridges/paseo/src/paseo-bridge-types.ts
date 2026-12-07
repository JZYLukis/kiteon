import { DaemonClient } from "@getpaseo/client/internal/daemon-client";
import { WebSocket } from "ws";
import { ClientSubscriber, createDaemonError, KiteonDaemonIdentityHost } from "@kiteon/daemon";
import { EventRecord, PendingPermission, SlashCommandInfo } from "@kiteon/protocol";
import {
  PaseoAgentSnapshotLike,
  PaseoPermissionResponseLike,
  PaseoProjectLike,
  PaseoProviderEntryLike,
  PaseoProviderSubagentDescriptorLike,
  PaseoTimelineItemLike,
  PaseoWorkspaceLike,
  SubagentStepSummary,
} from "./translator.js";

export const DEFAULT_PASEO_URL = "ws://127.0.0.1:6767/ws";
export const MAX_CACHED_EVENTS_PER_THREAD = 800;
export const DEFAULT_INITIAL_TIMELINE_ENTRIES = 120;
export const RECONNECT_RESYNC_TIMELINE_ENTRIES = 120;
export const MAX_SEEN_SOURCE_KEYS = 4_000;
export const MAX_BUFFERED_STREAM_EVENTS = 2_000;
export const MAX_RESOLVED_PERMISSION_IDS = 512;
export const MAX_PENDING_PERMISSIONS_PER_THREAD = 32;
export const LIVE_PERMISSION_SNAPSHOT_GRACE_MS = 5_000;
export const MAX_RAW_PERMISSION_INPUT_BYTES = 64 * 1024;
export const FORBIDDEN_INPUT_KEYS = new Set(["__proto__", "constructor", "prototype"]);
export const MAX_AGENT_LIST_PAGES = 20;
export const AGENT_LIST_PAGE_LIMIT = 100;
export const MAX_WORKSPACE_LIST_PAGES = 20;
export const WORKSPACE_LIST_PAGE_LIMIT = 100;
export const DEFAULT_RESUBSCRIBE_RETRY_MS = 1_000;
export const DEFAULT_ENRICHMENT_GRACE_MS = 50;
export const DEFAULT_STALE_SNAPSHOT_GRACE_MS = 40;
export const DEFAULT_DIRECTORY_CACHE_TTL_MS = 10_000;
export const DEFAULT_WARM_UNSUBSCRIBE_TTL_MS = 300_000;
export const DEFAULT_MAX_WARM_UNSUBSCRIBED_THREADS = 16;
export const MAX_HYDRATED_SUBAGENTS_PER_THREAD = 12;
export const MAX_SUBAGENT_TIMELINE_ROWS = 60;
export const MAX_SUBAGENT_STEPS_PER_ITEM = 40;
export const MAX_SUBAGENT_SOURCE_KEYS = 512;
export const MAX_SUBAGENTS_PER_THREAD = 64;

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
  respondToPermission(agentId: string, requestId: string, response: PaseoPermissionResponseLike): Promise<void>;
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

export interface SubagentBridgeState {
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

export interface PaseoTimelineCursor {
  epoch: string;
  seq: number;
}

export interface PaseoHistoryCursor {
  v: 1;
  epoch: string;
  beforeSeq: number;
  beforeSourceSeq?: number;
  sourceCursor?: PaseoTimelineCursor;
  hasOlder: boolean;
}

export interface ThreadBridgeState {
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

export interface HydratedProviderSubagentsData {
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

export type AppendEventFn = (
  state: ThreadBridgeState,
  kind: EventRecord["kind"],
  payload: Record<string, unknown>,
  ts?: number,
  broadcast?: boolean,
  sourceSeqEnd?: number,
) => EventRecord;

export function configFingerprint(agent: PaseoAgentSnapshotLike): string {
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

export function encodePaseoHistoryCursor(cursor: PaseoHistoryCursor): string {
  return JSON.stringify(cursor);
}

export function decodePaseoHistoryCursor(raw: string): PaseoHistoryCursor {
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
      (beforeSourceSeq !== undefined && (!Number.isSafeInteger(beforeSourceSeq) || beforeSourceSeq <= 0)) ||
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

export function releaseSubscriptionHandle(sub: PaseoSubscriptionHandle): Promise<void> {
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

export function defaultPaseoClientFactory(config: {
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
