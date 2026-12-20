import {
  BACKEND_CAPABILITY_KEYS,
  BackendCapabilitiesMap,
  BackendCapabilitiesSnapshot,
  BackendCapabilityKey,
  BackendContinuityMode,
  CapabilityItemStatus,
  CapabilitySupportLevel,
  ConnectorCapabilitySummary,
  DaemonMessage,
  EngineDescriptor,
  EngineSegment,
  EventRecord,
  PendingPermission,
  ProjectDescriptor,
  PromptImageAttachment,
  SessionConfigSnapshot,
  ThreadDeleteSemantics,
  ThreadHistoryPage,
  ThreadSummary,
  UsageProviderReport,
  UsageReportSnapshot,
  VerificationTier,
  WorkspaceChangesSnapshot,
  WorkspaceDescriptor,
  WorkspaceDirectorySnapshot,
  WorkspaceFileDiffResult,
  WorkItemAttachmentContent,
  WorkItemDetail,
  WorkItemReplyResult,
  WorkItemsAttentionSnapshot,
  WorkItemsListResult,
} from "@kiteon/protocol";
import {
  aggregateGetWorkspaceChanges,
  aggregateGetWorkspaceFileDiff,
  aggregatePerformQueueAction,
  aggregateSkipAsyncQuestion,
  mergeCapabilityExtensions,
  rewriteActivityCardEventPayload,
} from "./aggregate-extensions.js";
import {
  aggregateGetWorkItem,
  aggregateListWorkItems,
  aggregateMarkWorkItemsOpened,
  aggregateReadWorkItemAttachment,
  aggregateReplyWorkItem,
  mergeWorkItemsAttentionSnapshots,
  rewriteWorkItemsAttention,
} from "./aggregate-work-items.js";
import {
  BackendConnectionHealth,
  ClientSubscriber,
  createDaemonError,
  CreateWorkspaceOptions,
  EngineListResult,
  GetWorkItemOptions,
  KiteonSessionBackend,
  ListWorkItemsOptions,
  MarkWorkItemsOpenedOptions,
  PermissionReplyExtra,
  QueueActionOptions,
  QueueActionResult,
  ReadWorkItemAttachmentOptions,
  ReplyWorkItemOptions,
  SendPromptOptions,
  SkipAsyncQuestionResult,
  SwitchEngineResult,
  ThreadSyncBatchMessage,
  WorkspaceChangesOptions,
  WorkspaceFileDiffOptions,
} from "./backend.js";
import { IssuedPairingToken, KiteonDaemonIdentityHost } from "./identity-host.js";
import { IdentityAndTrustStore } from "../store/event-journal.js";

export const CONNECTOR_ID_RE = /^[a-z0-9][a-z0-9_-]{0,31}$/;
const KCONN_PREFIX = "kconn::";
const SYNC_EPOCH_PREFIX = "agg:";

export function assertValidConnectorId(connectorId: string): string {
  const cleaned = connectorId.trim().toLowerCase();
  if (!CONNECTOR_ID_RE.test(cleaned)) {
    throw new Error(
      `Invalid connectorId "${connectorId}" (expected lowercase alphanumeric, '-' or '_', max 32 chars)`,
    );
  }
  return cleaned;
}

export function encodeNamespacedId(connectorId: string, rawId: string): string {
  return `${KCONN_PREFIX}${connectorId}::${rawId}`;
}

export function decodeNamespacedId(externalId: string): { connectorId: string; rawId: string } | null {
  if (!externalId.startsWith(KCONN_PREFIX)) return null;
  const rest = externalId.slice(KCONN_PREFIX.length);
  const sep = rest.indexOf("::");
  if (sep <= 0) return null;
  const connectorId = rest.slice(0, sep);
  const rawId = rest.slice(sep + 2);
  if (!CONNECTOR_ID_RE.test(connectorId) || rawId.length === 0) return null;
  return { connectorId, rawId };
}

export function encodeEngineId(connectorId: string, rawEngineId: string): string {
  return `${connectorId}::${rawEngineId}`;
}

export function decodeEngineId(externalEngineId: string): { connectorId: string; rawEngineId: string } | null {
  const sep = externalEngineId.indexOf("::");
  if (sep <= 0) return null;
  const connectorId = externalEngineId.slice(0, sep);
  const rawEngineId = externalEngineId.slice(sep + 2);
  if (!CONNECTOR_ID_RE.test(connectorId) || rawEngineId.length === 0) return null;
  return { connectorId, rawEngineId };
}

export function encodeSyncEpoch(connectorId: string, rawSyncEpoch: string): string {
  return `${SYNC_EPOCH_PREFIX}${connectorId}:${rawSyncEpoch}`;
}

export function decodeSyncEpoch(connectorId: string, clientSyncEpoch?: string): string | undefined {
  if (clientSyncEpoch === undefined) return undefined;
  const expectedPrefix = `${SYNC_EPOCH_PREFIX}${connectorId}:`;
  if (clientSyncEpoch.startsWith(expectedPrefix)) {
    return clientSyncEpoch.slice(expectedPrefix.length);
  }
  // Mismatched prefix forces the child connector to perform a safe full resync.
  return "__mismatched_aggregate_epoch__";
}

export interface AggregateConnectorSpec {
  connectorId: string;
  displayName: string;
  continuityMode: BackendContinuityMode;
  protocolSummary: string;
  deleteSemantics: ThreadDeleteSemantics;
  verificationTier?: VerificationTier;
  create: () => Promise<KiteonSessionBackend>;
}

export interface AggregateBackendOptions {
  identityHost: KiteonDaemonIdentityHost;
  connectors: AggregateConnectorSpec[];
  defaultConnectorId?: string;
  recoveryIntervalMs?: number;
  slotStartTimeoutMs?: number;
  fanoutRpcTimeoutMs?: number;
  slotFailureThreshold?: number;
  allowAllOffline?: boolean;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}

interface ConnectorSlot {
  spec: AggregateConnectorSpec;
  connectorId: string;
  displayName: string;
  backend: KiteonSessionBackend | null;
  status: "online" | "offline";
  lastError?: string;
  lastCapabilities?: BackendCapabilitiesSnapshot;
  cachedEngines?: EngineListResult;
  cachedWorkspaces?: WorkspaceDirectorySnapshot;
  cachedWorkItemsAttention?: WorkItemsAttentionSnapshot | null;
  cachedThreads: Map<string, ThreadSummary>;
  consecutiveFailures: number;
  broadcastProxy: ClientSubscriber | null;
  threadProxies: Map<ClientSubscriber, { proxy: ClientSubscriber; threads: Set<string> }>;
}

const DEFAULT_SLOT_START_TIMEOUT_MS = 15_000;
const DEFAULT_FANOUT_RPC_TIMEOUT_MS = 8_000;
const DEFAULT_SLOT_FAILURE_THRESHOLD = 2;

const TRANSPORT_FAILURE_RE =
  /timed out|econnrefused|econnreset|etimedout|epipe|ehostunreach|enetunreach|socket hang up|not connected|connection closed|broken pipe|disconnected|offline|unavailable|shutting down/i;

function withTimeout<T>(valueOrPromise: T | Promise<T>, timeoutMs: number, label: string): Promise<T> {
  const promise = Promise.resolve(valueOrPromise);
  if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
    return promise;
  }
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => {
      reject(createDaemonError("RPC_TIMEOUT", `${label} timed out after ${timeoutMs}ms`));
    }, timeoutMs);
    promise.then(
      (val) => {
        clearTimeout(timer);
        resolve(val);
      },
      (err) => {
        clearTimeout(timer);
        reject(err);
      },
    );
  });
}

function isFatalTransportError(err: unknown): boolean {
  if ((err as { isRpcError?: unknown } | null)?.isRpcError === true) {
    return false;
  }
  const code = (err as { code?: unknown } | null)?.code;
  if (
    typeof code === "string" &&
    (code === "CONNECTOR_OFFLINE" ||
      code === "ECONNREFUSED" ||
      code === "ECONNRESET" ||
      code === "ETIMEDOUT" ||
      code === "EPIPE" ||
      code === "ERR_IPC_CHANNEL_CLOSED")
  ) {
    return true;
  }
  const msg = err instanceof Error ? err.message : String(err);
  return TRANSPORT_FAILURE_RE.test(msg);
}

const UNDECLARED_CAPABILITY_REASON = "Capability not explicitly declared by backend";

const VERIFICATION_TIER_RANK: Record<VerificationTier, number> = {
  unverified_custom: 0,
  contract_verified: 1,
  gate0_verified: 2,
};

function clampVerificationTier(
  reported: VerificationTier | undefined,
  ceiling: VerificationTier | undefined,
): VerificationTier | undefined {
  if (!reported) return ceiling;
  if (!ceiling) return reported;
  return VERIFICATION_TIER_RANK[reported] <= VERIFICATION_TIER_RANK[ceiling] ? reported : ceiling;
}

function defaultOfflineCapabilities(spec: AggregateConnectorSpec): BackendCapabilitiesMap {
  const offlineReason = `${spec.displayName} is currently offline.`;
  return {
    compliantAccess: { level: "native" },
    sessionCrud: { level: "unsupported", reason: offlineReason },
    turnStreaming: { level: "unsupported", reason: offlineReason },
    losslessSync: { level: "unsupported", reason: offlineReason },
    liveDesktopContinuity: {
      level: "unsupported",
      reason: offlineReason,
    },
    processTransparency: { level: "unsupported", reason: offlineReason },
    structuredDiff: { level: "unsupported", reason: offlineReason },
    permissionApproval: { level: "unsupported", reason: offlineReason },
    runtimeControls: { level: "unsupported", reason: offlineReason },
    imageAttachments: { level: "unsupported", reason: offlineReason },
    historyPagination: { level: "unsupported", reason: offlineReason },
    commandsAndContext: { level: "unsupported", reason: offlineReason },
    workspaceHierarchy: { level: "unsupported", reason: offlineReason },
    crossEngineHandoff: { level: "unsupported", reason: offlineReason },
    providerUsage: { level: "unsupported", reason: offlineReason },
  };
}

function defaultFallbackCapabilities(
  spec: AggregateConnectorSpec,
  backend: KiteonSessionBackend,
): BackendCapabilitiesSnapshot {
  return {
    schemaVersion: 1,
    backendId: spec.connectorId,
    displayName: spec.displayName,
    continuityMode: spec.continuityMode,
    protocolSummary: spec.protocolSummary,
    deleteSemantics: spec.deleteSemantics,
    ...(spec.verificationTier ? { verificationTier: spec.verificationTier } : {}),
    capabilities: {
      compliantAccess: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      sessionCrud: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      turnStreaming: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      losslessSync: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      liveDesktopContinuity: {
        level: spec.continuityMode === "live_desktop" ? "partial" : "unsupported",
        reason: UNDECLARED_CAPABILITY_REASON,
      },
      processTransparency: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      structuredDiff: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      permissionApproval: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      runtimeControls: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      imageAttachments: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      historyPagination: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      commandsAndContext: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      workspaceHierarchy: {
        level: backend.listWorkspaces ? "partial" : "unsupported",
        reason: UNDECLARED_CAPABILITY_REASON,
      },
      crossEngineHandoff: { level: "partial", reason: UNDECLARED_CAPABILITY_REASON },
      providerUsage: {
        level: backend.getUsage ? "partial" : "unsupported",
        reason: UNDECLARED_CAPABILITY_REASON,
      },
    },
  };
}

function sanitizeErrorText(err: unknown): string {
  const msg = err instanceof Error ? err.message : String(err);
  const cleaned = msg.replace(/[\x00-\x1f\x7f]/g, " ").trim();
  if (!cleaned) return "Connector unavailable";
  return cleaned.length > 240 ? `${cleaned.slice(0, 237)}...` : cleaned;
}

/**
 * Single-Daemon Multi-Backend Aggregator (ADR 0008).
 *
 * Mounts N >= 2 `KiteonSessionBackend` connectors concurrently behind one
 * `DaemonIdentityHost`, one QR pairing code, and one E2EE tunnel, with
 * deterministic ID namespacing, fault isolation, and background auto-recovery.
 */
export class AggregateSessionBackend implements KiteonSessionBackend {
  private readonly identityHost: KiteonDaemonIdentityHost;
  private readonly slots: ConnectorSlot[] = [];
  private readonly slotsById = new Map<string, ConnectorSlot>();
  private readonly connections = new Set<ClientSubscriber>();
  private readonly defaultConnectorId: string;
  private readonly recoveryIntervalMs: number;
  private readonly slotStartTimeoutMs: number;
  private readonly fanoutRpcTimeoutMs: number;
  private readonly slotFailureThreshold: number;
  private readonly onLog?: (level: "info" | "warn" | "error", message: string) => void;
  private recoveryTimer: NodeJS.Timeout | null = null;
  private recoveryInFlight: Promise<void> | null = null;
  private shuttingDown = false;

  private constructor(options: AggregateBackendOptions) {
    this.identityHost = options.identityHost;
    this.recoveryIntervalMs = options.recoveryIntervalMs ?? 15_000;
    this.slotStartTimeoutMs = options.slotStartTimeoutMs ?? DEFAULT_SLOT_START_TIMEOUT_MS;
    this.fanoutRpcTimeoutMs = options.fanoutRpcTimeoutMs ?? DEFAULT_FANOUT_RPC_TIMEOUT_MS;
    this.slotFailureThreshold = Math.max(1, options.slotFailureThreshold ?? DEFAULT_SLOT_FAILURE_THRESHOLD);
    this.onLog = options.onLog;

    if (options.connectors.length === 0) {
      throw new Error("AggregateSessionBackend requires at least one connector");
    }

    for (const rawSpec of options.connectors) {
      const connectorId = assertValidConnectorId(rawSpec.connectorId);
      if (this.slotsById.has(connectorId)) {
        throw new Error(`Duplicate connectorId in AggregateSessionBackend: "${connectorId}"`);
      }
      const spec: AggregateConnectorSpec = {
        ...rawSpec,
        connectorId,
      };
      const slot: ConnectorSlot = {
        spec,
        connectorId,
        displayName: spec.displayName,
        backend: null,
        status: "offline",
        cachedThreads: new Map(),
        consecutiveFailures: 0,
        broadcastProxy: null,
        threadProxies: new Map(),
      };
      this.slots.push(slot);
      this.slotsById.set(connectorId, slot);
    }

    const reqDefault = options.defaultConnectorId?.trim().toLowerCase();
    this.defaultConnectorId =
      reqDefault && this.slotsById.has(reqDefault) ? reqDefault : this.slots[0]!.connectorId;
  }

  static async create(options: AggregateBackendOptions): Promise<AggregateSessionBackend> {
    const agg = new AggregateSessionBackend(options);
    await agg.initializeAll(options.allowAllOffline === true);
    return agg;
  }

  private log(level: "info" | "warn" | "error", message: string): void {
    this.onLog?.(level, message);
  }

  private async initializeAll(allowAllOffline: boolean): Promise<void> {
    await Promise.allSettled(this.slots.map((slot) => this.tryStartSlot(slot)));

    const onlineCount = this.slots.filter((s) => s.status === "online").length;
    if (onlineCount === 0 && !allowAllOffline) {
      const reasons = this.slots.map((s) => `${s.connectorId}: ${s.lastError ?? "failed"}`).join("; ");
      throw new Error(`All configured connectors failed to start (${reasons})`);
    }

    if (this.recoveryIntervalMs > 0 && !this.shuttingDown) {
      this.recoveryTimer = setInterval(() => {
        void this.retryOfflineConnectors();
      }, this.recoveryIntervalMs);
      this.recoveryTimer.unref?.();
    }
  }

  private async tryStartSlot(slot: ConnectorSlot): Promise<boolean> {
    if (this.shuttingDown || slot.status === "online") return false;
    let createdBackend: KiteonSessionBackend | null = null;
    let createTimedOut = false;
    try {
      const createPromise = Promise.resolve().then(() => slot.spec.create());
      // If create() resolves after a timeout or shutdown, ensure the late backend is shut down cleanly.
      createPromise.then(
        (lateBackend) => {
          if (createTimedOut || this.shuttingDown) {
            void lateBackend.shutdown().catch(() => undefined);
          }
        },
        () => undefined,
      );
      const backend = await withTimeout(
        createPromise,
        this.slotStartTimeoutMs,
        `connector "${slot.connectorId}" create()`,
      ).catch((err) => {
        createTimedOut = true;
        throw err;
      });
      createdBackend = backend;
      if (this.shuttingDown) {
        await backend.shutdown().catch(() => undefined);
        return false;
      }

      let nextCapabilities: BackendCapabilitiesSnapshot;
      let nextDisplayName = slot.spec.displayName;
      if (backend.getCapabilities) {
        try {
          const cap = await withTimeout(
            Promise.resolve(backend.getCapabilities()),
            this.fanoutRpcTimeoutMs,
            `connector "${slot.connectorId}" getCapabilities()`,
          );
          nextCapabilities = cap;
          nextDisplayName = cap.displayName || slot.spec.displayName;
        } catch (capErr) {
          // Never fabricate all-native capabilities when getCapabilities() explicitly fails (ADR 0007).
          throw capErr;
        }
      } else {
        nextCapabilities = defaultFallbackCapabilities(slot.spec, backend);
      }

      // Prime sibling directory caches BEFORE marking slot online and registering the shared
      // broadcast proxy so concurrent callers never see a half-primed online slot.
      const prevDisplayName = slot.displayName;
      const prevCapabilities = slot.lastCapabilities;
      slot.displayName = nextDisplayName;
      slot.lastCapabilities = nextCapabilities;
      let primedEngines: EngineListResult | undefined;
      try {
        const engRes = await withTimeout(
          backend.listEngines(),
          this.fanoutRpcTimeoutMs,
          `connector "${slot.connectorId}" listEngines()`,
        );
        primedEngines = {
          engines: engRes.engines.map((e) => this.rewriteEngine(slot, e)),
          defaultEngineId: engRes.defaultEngineId,
        };
      } catch {
        // best effort
      }
      let primedWorkspaces: WorkspaceDirectorySnapshot | undefined;
      if (backend.listWorkspaces) {
        try {
          const wsRes = await withTimeout(
            backend.listWorkspaces(),
            this.fanoutRpcTimeoutMs,
            `connector "${slot.connectorId}" listWorkspaces()`,
          );
          primedWorkspaces = {
            supported: wsRes.supported,
            projects: wsRes.projects.map((p) => this.rewriteProject(slot, p)),
            workspaces: wsRes.workspaces.map((w) => this.rewriteWorkspace(slot, w)),
          };
        } catch {
          // best effort
        }
      }
      try {
        const initialThreads = await withTimeout(
          backend.listThreads(),
          this.fanoutRpcTimeoutMs,
          `connector "${slot.connectorId}" listThreads()`,
        );
        this.replaceCachedThreads(slot, initialThreads);
      } catch {
        // best effort
      }

      if (this.shuttingDown) {
        slot.displayName = prevDisplayName;
        slot.lastCapabilities = prevCapabilities;
        await backend.shutdown().catch(() => undefined);
        return false;
      }

      // Register ONE shared connection-level broadcast proxy per online connector,
      // then atomically publish the primed slot as online.
      const sharedProxy = this.createBroadcastProxy(slot);
      const primedAttention = backend.getWorkItemsAttention?.() ?? null;
      slot.lastCapabilities = nextCapabilities;
      if (primedEngines) slot.cachedEngines = primedEngines;
      if (primedWorkspaces) slot.cachedWorkspaces = primedWorkspaces;
      slot.cachedWorkItemsAttention = primedAttention
        ? rewriteWorkItemsAttention(encodeNamespacedId, slot.connectorId, primedAttention)
        : null;
      slot.backend = backend;
      slot.broadcastProxy = sharedProxy;
      slot.lastError = undefined;
      slot.consecutiveFailures = 0;
      backend.registerConnection(sharedProxy);
      slot.status = "online";

      this.log("info", `Connector "${slot.connectorId}" (${slot.displayName}) is online`);
      return true;
    } catch (err) {
      if (createdBackend && slot.backend !== createdBackend) {
        void createdBackend.shutdown().catch(() => undefined);
      }
      slot.backend = null;
      slot.status = "offline";
      slot.lastError = sanitizeErrorText(err);
      this.log("warn", `Connector "${slot.connectorId}" offline: ${slot.lastError}`);
      return false;
    }
  }

  private replaceCachedThreads(slot: ConnectorSlot, rawThreads: ThreadSummary[]): void {
    const next = new Map<string, ThreadSummary>();
    for (const t of rawThreads) {
      const rewritten = this.rewriteThread(slot, t);
      next.set(rewritten.threadId, rewritten);
    }
    slot.cachedThreads = next;
  }

  private markSlotOffline(slot: ConnectorSlot, err: unknown): void {
    if (this.shuttingDown || slot.status !== "online") return;
    const prevBackend = slot.backend;
    const prevBroadcast = slot.broadcastProxy;
    slot.status = "offline";
    slot.lastError = sanitizeErrorText(err);
    slot.backend = null;
    slot.broadcastProxy = null;
    slot.threadProxies.clear();
    const hadAttention = (slot.cachedWorkItemsAttention?.totalNeedsAttention ?? 0) > 0;
    slot.cachedWorkItemsAttention = null;
    slot.consecutiveFailures = 0;
    this.log("warn", `Connector "${slot.connectorId}" transitioned offline: ${slot.lastError}`);
    if (prevBackend && prevBroadcast) {
      try {
        prevBackend.unregisterConnection(prevBroadcast);
      } catch {
        // ignore
      }
    }
    if (prevBackend) {
      void prevBackend.shutdown().catch(() => undefined);
    }
    if (this.connections.size > 0) {
      const mergedEngines = this.mergeCachedEngines();
      this.broadcastAll({
        type: "engines_updated",
        engines: mergedEngines.engines,
        defaultEngineId: mergedEngines.defaultEngineId,
      });
      if (hadAttention) {
        const attention =
          mergeWorkItemsAttentionSnapshots(this.slots) ?? {
            byWorkspace: {},
            byOwner: {},
            totalNeedsAttention: 0,
            updatedAt: Date.now(),
          };
        this.broadcastAll({ type: "work_items_updated", attention });
      }
    }
  }

  private recordSlotFailure(slot: ConnectorSlot, err: unknown): void {
    if (this.shuttingDown || slot.status !== "online") return;
    slot.consecutiveFailures += 1;
    if (isFatalTransportError(err) || slot.consecutiveFailures >= this.slotFailureThreshold) {
      this.markSlotOffline(slot, err);
    }
  }

  /**
   * Attempts to start any currently offline connectors. When one or more
   * recover, broadcasts refreshed directory snapshots to connected clients.
   */
  async retryOfflineConnectors(): Promise<void> {
    if (this.shuttingDown) return;
    if (this.recoveryInFlight) return this.recoveryInFlight;
    const offline = this.slots.filter((s) => s.status === "offline");
    if (offline.length === 0) return;

    this.recoveryInFlight = (async () => {
      const newlyOnline: ConnectorSlot[] = [];
      await Promise.allSettled(
        offline.map(async (slot) => {
          if (this.shuttingDown) return;
          const ok = await this.tryStartSlot(slot);
          if (ok) {
            newlyOnline.push(slot);
          }
        }),
      );
      const recoveredAny = newlyOnline.length > 0;
      if (!recoveredAny || this.shuttingDown || this.connections.size === 0) return;

      // Broadcast refreshed engines, workspaces, and threads from recovered connectors.
      try {
        const engines = await this.listEngines();
        this.broadcastAll({
          type: "engines_updated",
          engines: engines.engines,
          defaultEngineId: engines.defaultEngineId,
        });
      } catch {
        // best effort
      }
      try {
        const ws = await this.listWorkspaces();
        if (ws.supported) {
          this.broadcastAll({
            type: "workspaces_updated",
            projects: ws.projects,
            workspaces: ws.workspaces,
          });
        }
      } catch {
        // best effort
      }
      for (const slot of newlyOnline) {
        if (!slot.backend) continue;
        try {
          const threads = await withTimeout(
            slot.backend.listThreads(),
            this.fanoutRpcTimeoutMs,
            `connector "${slot.connectorId}" listThreads()`,
          );
          this.replaceCachedThreads(slot, threads);
          for (const t of slot.cachedThreads.values()) {
            this.broadcastAll({
              type: "thread_updated",
              thread: t,
            });
          }
        } catch {
          // best effort
        }
      }
    })().finally(() => {
      this.recoveryInFlight = null;
    });

    return this.recoveryInFlight;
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

  // ---------------------------------------------------------------------------
  // Identity Host delegation (pinned Ed25519 identity & trust store)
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
  // Rewriting helpers
  // ---------------------------------------------------------------------------

  private rewriteThread(slot: ConnectorSlot, thread: ThreadSummary): ThreadSummary {
    return {
      ...thread,
      threadId: encodeNamespacedId(slot.connectorId, thread.threadId),
      activeEngineId: encodeEngineId(slot.connectorId, thread.activeEngineId),
      ...(thread.projectId ? { projectId: encodeNamespacedId(slot.connectorId, thread.projectId) } : {}),
      ...(thread.workspaceId ? { workspaceId: encodeNamespacedId(slot.connectorId, thread.workspaceId) } : {}),
      connectorId: slot.connectorId,
      connectorName: slot.displayName,
    };
  }

  private rewriteEngine(slot: ConnectorSlot, engine: EngineDescriptor): EngineDescriptor {
    const reportedTier = engine.verificationTier ?? slot.lastCapabilities?.verificationTier;
    const inheritedTier = clampVerificationTier(reportedTier, slot.spec.verificationTier);
    return {
      ...engine,
      id: encodeEngineId(slot.connectorId, engine.id),
      connectorId: slot.connectorId,
      connectorName: slot.displayName,
      ...(inheritedTier ? { verificationTier: inheritedTier } : {}),
    };
  }

  private rewriteSegment(slot: ConnectorSlot, segment: EngineSegment): EngineSegment {
    return {
      ...segment,
      engineId: encodeEngineId(slot.connectorId, segment.engineId),
      ...(segment.handoffFromEngineId
        ? { handoffFromEngineId: encodeEngineId(slot.connectorId, segment.handoffFromEngineId) }
        : {}),
    };
  }

  private rewriteEvent(slot: ConnectorSlot, ev: EventRecord): EventRecord {
    let payload = ev.payload;
    if (ev.kind === "permission_request" && typeof ev.payload.threadId === "string" && ev.payload.threadId.length > 0) {
      payload = {
        ...ev.payload,
        threadId: encodeNamespacedId(slot.connectorId, ev.payload.threadId),
      };
    } else if (ev.kind === "segment_started") {
      const nextPayload: Record<string, unknown> = { ...ev.payload };
      let mutated = false;
      if (typeof nextPayload.engineId === "string" && nextPayload.engineId.length > 0) {
        nextPayload.engineId = encodeEngineId(slot.connectorId, nextPayload.engineId);
        mutated = true;
      }
      if (typeof nextPayload.previousEngineId === "string" && nextPayload.previousEngineId.length > 0) {
        nextPayload.previousEngineId = encodeEngineId(slot.connectorId, nextPayload.previousEngineId);
        mutated = true;
      }
      if (mutated) {
        payload = nextPayload;
      }
    } else if (ev.kind === "activity_card") {
      payload = rewriteActivityCardEventPayload(encodeNamespacedId, slot.connectorId, ev.payload);
    }
    return {
      ...ev,
      threadId: encodeNamespacedId(slot.connectorId, ev.threadId),
      payload,
    };
  }

  private rewritePermission(slot: ConnectorSlot, perm: PendingPermission): PendingPermission {
    return {
      ...perm,
      threadId: encodeNamespacedId(slot.connectorId, perm.threadId),
    };
  }

  private rewriteProject(slot: ConnectorSlot, project: ProjectDescriptor): ProjectDescriptor {
    return {
      ...project,
      projectId: encodeNamespacedId(slot.connectorId, project.projectId),
      connectorId: slot.connectorId,
      connectorName: slot.displayName,
    };
  }

  private rewriteWorkspace(slot: ConnectorSlot, ws: WorkspaceDescriptor): WorkspaceDescriptor {
    return {
      ...ws,
      workspaceId: encodeNamespacedId(slot.connectorId, ws.workspaceId),
      ...(ws.projectId ? { projectId: encodeNamespacedId(slot.connectorId, ws.projectId) } : {}),
      ...(ws.parentWorkspaceId
        ? { parentWorkspaceId: encodeNamespacedId(slot.connectorId, ws.parentWorkspaceId) }
        : {}),
      connectorId: slot.connectorId,
      connectorName: slot.displayName,
    };
  }

  private rewriteSyncBatch(slot: ConnectorSlot, batch: ThreadSyncBatchMessage): ThreadSyncBatchMessage {
    return {
      ...batch,
      threadId: encodeNamespacedId(slot.connectorId, batch.threadId),
      thread: this.rewriteThread(slot, batch.thread),
      segments: batch.segments.map((seg) => this.rewriteSegment(slot, seg)),
      events: batch.events.map((ev) => this.rewriteEvent(slot, ev)),
      pendingPermissions: batch.pendingPermissions.map((p) => this.rewritePermission(slot, p)),
      ...(batch.syncEpoch ? { syncEpoch: encodeSyncEpoch(slot.connectorId, batch.syncEpoch) } : {}),
    };
  }

  private mergeCachedEngines(): EngineListResult {
    const engines: EngineDescriptor[] = [];
    let defaultEngineId = "";
    for (const slot of this.slots) {
      if (slot.status !== "online" || !slot.cachedEngines) continue;
      for (const eng of slot.cachedEngines.engines) {
        const isPrimaryDefault =
          slot.connectorId === this.defaultConnectorId &&
          eng.id === encodeEngineId(slot.connectorId, slot.cachedEngines.defaultEngineId);
        if (isPrimaryDefault) {
          defaultEngineId = eng.id;
        }
        engines.push({ ...eng, isDefault: isPrimaryDefault });
      }
    }
    if (!defaultEngineId && engines.length > 0) {
      defaultEngineId = engines[0]!.id;
      engines[0] = { ...engines[0]!, isDefault: true };
    }
    return { engines, defaultEngineId };
  }

  private mergeCachedWorkspaces(): WorkspaceDirectorySnapshot {
    let supported = false;
    const projects: ProjectDescriptor[] = [];
    const workspaces: WorkspaceDescriptor[] = [];
    for (const slot of this.slots) {
      if (slot.status !== "online" || !slot.cachedWorkspaces) continue;
      if (slot.cachedWorkspaces.supported) {
        supported = true;
        projects.push(...slot.cachedWorkspaces.projects);
        workspaces.push(...slot.cachedWorkspaces.workspaces);
      }
    }
    return { supported, projects, workspaces };
  }

  private createBroadcastProxy(slot: ConnectorSlot): ClientSubscriber {
    return {
      clientId: `__kiteon_agg_broadcast_${slot.connectorId}`,
      send: (msg: DaemonMessage) => {
        if (this.shuttingDown) return;
        switch (msg.type) {
          case "thread_updated": {
            const rewritten = this.rewriteThread(slot, msg.thread);
            slot.cachedThreads.set(rewritten.threadId, rewritten);
            this.broadcastAll({
              type: "thread_updated",
              thread: rewritten,
            });
            return;
          }
          case "thread_deleted": {
            const extId = encodeNamespacedId(slot.connectorId, msg.threadId);
            slot.cachedThreads.delete(extId);
            this.pruneThreadFromProxies(slot, msg.threadId);
            this.broadcastAll({
              type: "thread_deleted",
              threadId: extId,
            });
            return;
          }
          case "engines_updated": {
            slot.cachedEngines = {
              engines: msg.engines.map((e) => this.rewriteEngine(slot, e)),
              defaultEngineId: msg.defaultEngineId,
            };
            const merged = this.mergeCachedEngines();
            this.broadcastAll({
              type: "engines_updated",
              engines: merged.engines,
              defaultEngineId: merged.defaultEngineId,
            });
            return;
          }
          case "workspaces_updated": {
            slot.cachedWorkspaces = {
              supported: true,
              projects: msg.projects.map((p) => this.rewriteProject(slot, p)),
              workspaces: msg.workspaces.map((w) => this.rewriteWorkspace(slot, w)),
            };
            const merged = this.mergeCachedWorkspaces();
            this.broadcastAll({
              type: "workspaces_updated",
              projects: merged.projects,
              workspaces: merged.workspaces,
            });
            return;
          }
          case "work_items_updated": {
            slot.cachedWorkItemsAttention = rewriteWorkItemsAttention(
              encodeNamespacedId,
              slot.connectorId,
              msg.attention,
            );
            const merged = mergeWorkItemsAttentionSnapshots(this.slots);
            if (merged) {
              this.broadcastAll({
                type: "work_items_updated",
                attention: merged,
                ...(msg.changedWorkspaceIds
                  ? {
                      changedWorkspaceIds: msg.changedWorkspaceIds.map((id) =>
                        encodeNamespacedId(slot.connectorId, id),
                      ),
                    }
                  : {}),
                ...(msg.changedItemIds
                  ? {
                      changedItemIds: msg.changedItemIds.map((id) =>
                        encodeNamespacedId(slot.connectorId, id),
                      ),
                    }
                  : {}),
              });
            }
            return;
          }
          default:
            // Thread-scoped events are delivered via per-subscriber thread proxies.
            return;
        }
      },
    };
  }

  private pruneThreadFromProxies(slot: ConnectorSlot, rawThreadId: string): void {
    for (const [sub, entry] of slot.threadProxies.entries()) {
      entry.threads.delete(rawThreadId);
      if (entry.threads.size === 0) {
        slot.threadProxies.delete(sub);
      }
    }
  }

  private getOrCreateThreadProxyEntry(
    slot: ConnectorSlot,
    sub: ClientSubscriber,
  ): { proxy: ClientSubscriber; threads: Set<string> } {
    let entry = slot.threadProxies.get(sub);
    if (!entry) {
      const proxy: ClientSubscriber = {
        clientId: sub.clientId,
        send: (msg: DaemonMessage) => {
          switch (msg.type) {
            case "event":
              sub.send({
                type: "event",
                event: this.rewriteEvent(slot, msg.event),
              });
              return;
            case "sync_batch":
              sub.send(this.rewriteSyncBatch(slot, msg));
              return;
            default:
              // Connection-level broadcasts arrive once via slot.broadcastProxy.
              return;
          }
        },
      };
      entry = { proxy, threads: new Set<string>() };
      slot.threadProxies.set(sub, entry);
    }
    return entry;
  }

  private resolveThreadRoute(externalThreadId: string): { slot: ConnectorSlot; backend: KiteonSessionBackend; rawThreadId: string } {
    const parsed = decodeNamespacedId(externalThreadId);
    if (!parsed) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown threadId: ${externalThreadId}`);
    }
    const slot = this.slotsById.get(parsed.connectorId);
    if (!slot) {
      throw createDaemonError("THREAD_NOT_FOUND", `Unknown connector "${parsed.connectorId}" for thread`);
    }
    if (slot.status !== "online" || !slot.backend) {
      throw createDaemonError(
        "CONNECTOR_OFFLINE",
        `Connector "${slot.displayName}" is currently offline${slot.lastError ? ` (${slot.lastError})` : ""}`,
      );
    }
    return { slot, backend: slot.backend, rawThreadId: parsed.rawId };
  }

  private resolveWorkspaceRoute(externalWorkspaceId: string): {
    slot: ConnectorSlot;
    backend: KiteonSessionBackend;
    rawWorkspaceId: string;
  } {
    const parsed = decodeNamespacedId(externalWorkspaceId);
    if (!parsed) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", `Unknown workspaceId: ${externalWorkspaceId}`);
    }
    const slot = this.slotsById.get(parsed.connectorId);
    if (!slot) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", `Unknown connector "${parsed.connectorId}" for workspace`);
    }
    if (slot.status !== "online" || !slot.backend) {
      throw createDaemonError(
        "CONNECTOR_OFFLINE",
        `Connector "${slot.displayName}" is currently offline${slot.lastError ? ` (${slot.lastError})` : ""}`,
      );
    }
    return { slot, backend: slot.backend, rawWorkspaceId: parsed.rawId };
  }

  private getPrimaryOnlineSlot(): ConnectorSlot {
    const preferred = this.slotsById.get(this.defaultConnectorId);
    if (preferred && preferred.status === "online" && preferred.backend) {
      return preferred;
    }
    const firstOnline = this.slots.find((s) => s.status === "online" && s.backend);
    if (!firstOnline) {
      throw createDaemonError("CONNECTOR_OFFLINE", "No connectors are currently online");
    }
    return firstOnline;
  }

  // ---------------------------------------------------------------------------
  // Connection lifecycle
  // ---------------------------------------------------------------------------

  registerConnection(sub: ClientSubscriber): void {
    this.connections.add(sub);
  }

  unregisterConnection(sub: ClientSubscriber): void {
    this.connections.delete(sub);
    for (const slot of this.slots) {
      const entry = slot.threadProxies.get(sub);
      if (!entry) continue;
      const subscribedRawIds = Array.from(entry.threads);
      entry.threads.clear();
      slot.threadProxies.delete(sub);
      if (slot.backend) {
        for (const rawTid of subscribedRawIds) {
          try {
            void Promise.resolve(slot.backend.unsubscribeThread(rawTid, entry.proxy)).catch(() => undefined);
          } catch {
            // ignore
          }
        }
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Aggregated directory & fan-out RPCs (fault-isolated)
  // ---------------------------------------------------------------------------

  async listEngines(): Promise<EngineListResult> {
    await Promise.allSettled(
      this.slots.map(async (slot) => {
        if (slot.status !== "online" || !slot.backend) return;
        const backend = slot.backend;
        try {
          const res = await withTimeout(
            backend.listEngines(),
            this.fanoutRpcTimeoutMs,
            `connector "${slot.connectorId}" listEngines()`,
          );
          slot.consecutiveFailures = 0;
          slot.cachedEngines = {
            engines: res.engines.map((e) => this.rewriteEngine(slot, e)),
            defaultEngineId: res.defaultEngineId,
          };
        } catch (err) {
          this.log("warn", `listEngines failed on "${slot.connectorId}": ${sanitizeErrorText(err)}`);
          this.recordSlotFailure(slot, err);
        }
      }),
    );
    return this.mergeCachedEngines();
  }

  async probeEngineModels(options?: {
    engineId?: string;
    force?: boolean;
    cwd?: string;
  }): Promise<EngineListResult> {
    if (options?.engineId) {
      const parsed = decodeEngineId(options.engineId);
      if (!parsed) {
        throw createDaemonError("INVALID_MESSAGE", `Unknown engineId: ${options.engineId}`);
      }
      const slot = this.slotsById.get(parsed.connectorId);
      if (!slot) {
        throw createDaemonError("INVALID_MESSAGE", `Unknown connector for engineId: ${options.engineId}`);
      }
      if (slot.status !== "online" || !slot.backend) {
        throw createDaemonError("CONNECTOR_OFFLINE", `Connector "${parsed.connectorId}" is offline`);
      }
      const res = await slot.backend.probeEngineModels({
        ...options,
        engineId: parsed.rawEngineId,
      });
      slot.cachedEngines = {
        engines: res.engines.map((e) => this.rewriteEngine(slot, e)),
        defaultEngineId: res.defaultEngineId,
      };
      return this.mergeCachedEngines();
    }

    await Promise.allSettled(
      this.slots.map(async (slot) => {
        if (slot.status !== "online" || !slot.backend) return;
        const backend = slot.backend;
        try {
          const res = await withTimeout(
            backend.probeEngineModels(options),
            this.fanoutRpcTimeoutMs,
            `connector "${slot.connectorId}" probeEngineModels()`,
          );
          slot.consecutiveFailures = 0;
          slot.cachedEngines = {
            engines: res.engines.map((e) => this.rewriteEngine(slot, e)),
            defaultEngineId: res.defaultEngineId,
          };
        } catch (err) {
          this.log("warn", `probeEngineModels failed on "${slot.connectorId}": ${sanitizeErrorText(err)}`);
          this.recordSlotFailure(slot, err);
        }
      }),
    );
    return this.mergeCachedEngines();
  }

  async listThreads(): Promise<ThreadSummary[]> {
    const aggregated: ThreadSummary[] = [];
    await Promise.allSettled(
      this.slots.map(async (slot) => {
        if (slot.status !== "online" || !slot.backend) {
          // Preserve last-known cached threads for offline connectors so mobile clients
          // never mistake temporary connector downtime for permanent thread deletion.
          for (const cached of slot.cachedThreads.values()) {
            aggregated.push(cached);
          }
          return;
        }
        const backend = slot.backend;
        try {
          const items = await withTimeout(
            backend.listThreads(),
            this.fanoutRpcTimeoutMs,
            `connector "${slot.connectorId}" listThreads()`,
          );
          slot.consecutiveFailures = 0;
          this.replaceCachedThreads(slot, items);
          for (const t of slot.cachedThreads.values()) {
            aggregated.push(t);
          }
        } catch (err) {
          this.log("warn", `listThreads failed on "${slot.connectorId}": ${sanitizeErrorText(err)}`);
          for (const cached of slot.cachedThreads.values()) {
            aggregated.push(cached);
          }
          this.recordSlotFailure(slot, err);
        }
      }),
    );
    aggregated.sort((a, b) => b.updatedAt - a.updatedAt || a.threadId.localeCompare(b.threadId));
    return aggregated;
  }

  async createThread(
    cwdInput: string,
    engineId?: string,
    title?: string,
    modelId?: string,
    workspaceId?: string,
  ): Promise<ThreadSummary> {
    let targetSlot: ConnectorSlot | undefined;
    let rawWorkspaceId: string | undefined;
    let rawEngineId: string | undefined;

    if (workspaceId) {
      const wsRoute = this.resolveWorkspaceRoute(workspaceId);
      targetSlot = wsRoute.slot;
      rawWorkspaceId = wsRoute.rawWorkspaceId;
    }

    if (engineId) {
      const parsedEng = decodeEngineId(engineId);
      if (parsedEng) {
        const engSlot = this.slotsById.get(parsedEng.connectorId);
        if (!engSlot) {
          throw createDaemonError("INVALID_MESSAGE", `Unknown connector for engineId: ${engineId}`);
        }
        if (targetSlot && targetSlot.connectorId !== engSlot.connectorId) {
          throw createDaemonError(
            "INVALID_MESSAGE",
            `Engine "${engineId}" does not belong to workspace connector "${targetSlot.connectorId}"`,
          );
        }
        targetSlot = engSlot;
        rawEngineId = parsedEng.rawEngineId;
      } else {
        if (!targetSlot) {
          // Unprefixed engineId in multi-connector mode: resolve unambiguously if exactly
          // one online connector owns it; otherwise reject cleanly instead of guessing.
          const matchingSlots = this.slots.filter(
            (s) =>
              s.status === "online" &&
              s.cachedEngines?.engines.some((e) => e.id === encodeEngineId(s.connectorId, engineId)),
          );
          if (matchingSlots.length === 1) {
            targetSlot = matchingSlots[0]!;
            rawEngineId = engineId;
          } else {
            throw createDaemonError(
              "INVALID_MESSAGE",
              `Ambiguous or unknown unprefixed engineId "${engineId}"; specify "<connectorId>::<engineId>"`,
            );
          }
        } else {
          if (
            targetSlot.cachedEngines &&
            targetSlot.cachedEngines.engines.length > 0 &&
            !targetSlot.cachedEngines.engines.some(
              (e) => e.id === encodeEngineId(targetSlot!.connectorId, engineId),
            )
          ) {
            throw createDaemonError(
              "INVALID_MESSAGE",
              `Engine "${engineId}" does not belong to workspace connector "${targetSlot.connectorId}"`,
            );
          }
          rawEngineId = engineId;
        }
      }
    }

    if (!targetSlot) {
      targetSlot = this.getPrimaryOnlineSlot();
    }
    if (targetSlot.status !== "online" || !targetSlot.backend) {
      throw createDaemonError("CONNECTOR_OFFLINE", `Connector "${targetSlot.displayName}" is currently offline`);
    }

    const created = await targetSlot.backend.createThread(
      cwdInput,
      rawEngineId,
      title,
      modelId,
      rawWorkspaceId,
    );
    const rewritten = this.rewriteThread(targetSlot, created);
    targetSlot.cachedThreads.set(rewritten.threadId, rewritten);
    return rewritten;
  }

  async renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    const { slot, backend, rawThreadId } = this.resolveThreadRoute(threadId);
    const updated = await backend.renameThread(rawThreadId, titleInput);
    const rewritten = this.rewriteThread(slot, updated);
    slot.cachedThreads.set(rewritten.threadId, rewritten);
    return rewritten;
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    const { slot, backend, rawThreadId } = this.resolveThreadRoute(threadId);
    await backend.deleteThread(rawThreadId);
    slot.cachedThreads.delete(threadId);
    this.pruneThreadFromProxies(slot, rawThreadId);
    return { deleted: true, threadId };
  }

  async listWorkspaces(): Promise<WorkspaceDirectorySnapshot> {
    await Promise.allSettled(
      this.slots.map(async (slot) => {
        if (slot.status !== "online" || !slot.backend) return;
        const backend = slot.backend;
        if (!backend.listWorkspaces) {
          slot.cachedWorkspaces = { supported: false, projects: [], workspaces: [] };
          return;
        }
        try {
          const dir = await withTimeout(
            backend.listWorkspaces(),
            this.fanoutRpcTimeoutMs,
            `connector "${slot.connectorId}" listWorkspaces()`,
          );
          slot.consecutiveFailures = 0;
          slot.cachedWorkspaces = {
            supported: dir.supported,
            projects: dir.projects.map((p) => this.rewriteProject(slot, p)),
            workspaces: dir.workspaces.map((w) => this.rewriteWorkspace(slot, w)),
          };
        } catch (err) {
          this.log("warn", `listWorkspaces failed on "${slot.connectorId}": ${sanitizeErrorText(err)}`);
          this.recordSlotFailure(slot, err);
        }
      }),
    );
    return this.mergeCachedWorkspaces();
  }

  async createWorkspace(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor> {
    let targetSlot: ConnectorSlot | undefined;
    let forwardedOptions: CreateWorkspaceOptions = { ...options };

    if (options.projectId) {
      const parsed = decodeNamespacedId(options.projectId);
      if (!parsed) {
        throw createDaemonError("WORKSPACE_NOT_FOUND", `Unknown projectId: ${options.projectId}`);
      }
      const slot = this.slotsById.get(parsed.connectorId);
      if (!slot || slot.status !== "online" || !slot.backend) {
        throw createDaemonError("CONNECTOR_OFFLINE", `Connector "${parsed.connectorId}" is currently offline`);
      }
      targetSlot = slot;
      forwardedOptions = { ...options, projectId: parsed.rawId };
    } else {
      targetSlot = this.slots.find((s) => s.status === "online" && s.backend?.createWorkspace);
    }

    if (!targetSlot?.backend?.createWorkspace) {
      throw createDaemonError("UNSUPPORTED_BY_BACKEND", "Workspace creation is not supported by any online connector");
    }
    const created = await targetSlot.backend.createWorkspace(forwardedOptions);
    return this.rewriteWorkspace(targetSlot, created);
  }

  async renameWorkspace(workspaceId: string, titleInput: string): Promise<WorkspaceDescriptor> {
    const { slot, backend, rawWorkspaceId } = this.resolveWorkspaceRoute(workspaceId);
    if (!backend.renameWorkspace) {
      throw createDaemonError("UNSUPPORTED_BY_BACKEND", `Connector "${slot.displayName}" does not support workspace rename`);
    }
    const updated = await backend.renameWorkspace(rawWorkspaceId, titleInput);
    return this.rewriteWorkspace(slot, updated);
  }

  async archiveWorkspace(workspaceId: string): Promise<{ archived: true; workspaceId: string }> {
    const { slot, backend, rawWorkspaceId } = this.resolveWorkspaceRoute(workspaceId);
    if (!backend.archiveWorkspace) {
      throw createDaemonError("UNSUPPORTED_BY_BACKEND", `Connector "${slot.displayName}" does not support workspace archive`);
    }
    await backend.archiveWorkspace(rawWorkspaceId);
    return { archived: true, workspaceId };
  }

  async switchEngine(
    threadId: string,
    targetEngineId: string,
    options?: { modelId?: string; includeHandoffContext?: boolean; handoffNote?: string },
  ): Promise<SwitchEngineResult> {
    const { slot, backend, rawThreadId } = this.resolveThreadRoute(threadId);
    const parsedEng = decodeEngineId(targetEngineId);
    let rawEngineId = targetEngineId;
    if (parsedEng) {
      if (parsedEng.connectorId !== slot.connectorId) {
        throw createDaemonError(
          "UNSUPPORTED_IN_BRIDGE",
          `Cannot hand off a "${slot.displayName}" thread to an engine owned by connector "${parsedEng.connectorId}". Create a new thread instead.`,
        );
      }
      rawEngineId = parsedEng.rawEngineId;
    }
    const res = await backend.switchEngine(rawThreadId, rawEngineId, options);
    const rewrittenThread = this.rewriteThread(slot, res.thread);
    slot.cachedThreads.set(rewrittenThread.threadId, rewrittenThread);
    return {
      thread: rewrittenThread,
      segment: this.rewriteSegment(slot, res.segment),
      config: res.config,
    };
  }

  async subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
    syncEpoch?: string,
  ): Promise<ThreadSyncBatchMessage> {
    const { slot, backend, rawThreadId } = this.resolveThreadRoute(threadId);
    const wasRegisteredConnection = this.connections.has(sub);
    const entry = this.getOrCreateThreadProxyEntry(slot, sub);
    entry.threads.add(rawThreadId);
    const rawEpoch = decodeSyncEpoch(slot.connectorId, syncEpoch);
    try {
      const batch = await backend.subscribeThread(rawThreadId, afterSeq, entry.proxy, rawEpoch);
      const stillSubscribed =
        !this.shuttingDown &&
        slot.threadProxies.get(sub) === entry &&
        entry.threads.has(rawThreadId) &&
        (!wasRegisteredConnection || this.connections.has(sub));
      if (!stillSubscribed) {
        await Promise.resolve(backend.unsubscribeThread(rawThreadId, entry.proxy)).catch(() => undefined);
      }
      return this.rewriteSyncBatch(slot, batch);
    } catch (err) {
      entry.threads.delete(rawThreadId);
      if (entry.threads.size === 0 && slot.threadProxies.get(sub) === entry) {
        slot.threadProxies.delete(sub);
      }
      await Promise.resolve(backend.unsubscribeThread(rawThreadId, entry.proxy)).catch(() => undefined);
      if (isFatalTransportError(err)) {
        this.recordSlotFailure(slot, err);
      }
      throw err;
    }
  }

  async getThreadHistory(
    threadId: string,
    historyCursor: string,
    syncEpoch?: string,
  ): Promise<ThreadHistoryPage> {
    const { slot, backend, rawThreadId } = this.resolveThreadRoute(threadId);
    const rawEpoch = decodeSyncEpoch(slot.connectorId, syncEpoch);
    const page = await backend.getThreadHistory(rawThreadId, historyCursor, rawEpoch);
    return {
      ...page,
      threadId,
      events: page.events.map((ev) => this.rewriteEvent(slot, ev)),
      ...(page.syncEpoch ? { syncEpoch: encodeSyncEpoch(slot.connectorId, page.syncEpoch) } : {}),
    };
  }

  async unsubscribeThread(threadId: string, sub: ClientSubscriber): Promise<void> {
    const parsed = decodeNamespacedId(threadId);
    if (!parsed) return;
    const slot = this.slotsById.get(parsed.connectorId);
    if (!slot) return;
    const entry = slot.threadProxies.get(sub);
    if (!entry) return;
    entry.threads.delete(parsed.rawId);
    if (entry.threads.size === 0) {
      slot.threadProxies.delete(sub);
    }
    if (!slot.backend) return;
    await slot.backend.unsubscribeThread(parsed.rawId, entry.proxy);
  }

  async sendPrompt(
    threadId: string,
    text: string,
    clientMessageId?: string,
    attachments?: PromptImageAttachment[],
    options?: SendPromptOptions,
  ): Promise<{ accepted: true }> {
    const { backend, rawThreadId } = this.resolveThreadRoute(threadId);
    return backend.sendPrompt(rawThreadId, text, clientMessageId, attachments, options);
  }

  performQueueAction(threadId: string, options: QueueActionOptions): Promise<QueueActionResult> {
    return aggregatePerformQueueAction(this.getExtensionDeps(), threadId, options);
  }

  skipAsyncQuestion(threadId: string, itemId: string): Promise<SkipAsyncQuestionResult> {
    return aggregateSkipAsyncQuestion(this.getExtensionDeps(), threadId, itemId);
  }

  async cancelTurn(threadId: string): Promise<{ cancelled: boolean }> {
    const { backend, rawThreadId } = this.resolveThreadRoute(threadId);
    return backend.cancelTurn(rawThreadId);
  }

  async replyPermission(
    threadId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    resolvedByClientId: string,
    extra?: PermissionReplyExtra,
  ): Promise<{ resolved: true }> {
    const { backend, rawThreadId } = this.resolveThreadRoute(threadId);
    return backend.replyPermission(rawThreadId, requestId, outcome, optionId, resolvedByClientId, extra);
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    const { backend, rawThreadId } = this.resolveThreadRoute(threadId);
    return backend.setMode(rawThreadId, modeId);
  }

  async setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    const { backend, rawThreadId } = this.resolveThreadRoute(threadId);
    return backend.setConfigOption(rawThreadId, configId, value);
  }

  async getUsage(options?: { forceRefresh?: boolean }): Promise<UsageReportSnapshot> {
    const providers: UsageProviderReport[] = [];
    const byEngine = Object.create(null) as Record<string, number>;
    let activeThreads = 0;
    let totalThreads = 0;

    await Promise.allSettled(
      this.slots.map(async (slot) => {
        if (slot.status !== "online" || !slot.backend) return;
        const backend = slot.backend;
        try {
          if (backend.getUsage) {
            const snap = await withTimeout(
              backend.getUsage(options),
              this.fanoutRpcTimeoutMs,
              `connector "${slot.connectorId}" getUsage()`,
            );
            slot.consecutiveFailures = 0;
            for (const p of snap.providers) {
              providers.push({
                ...p,
                id: `${slot.connectorId}:${p.id}`,
              });
            }
            activeThreads += snap.localSummary.activeThreads;
            totalThreads += snap.localSummary.totalThreads;
            for (const [eng, count] of Object.entries(snap.localSummary.byEngine)) {
              const key = encodeEngineId(slot.connectorId, eng);
              byEngine[key] = (byEngine[key] ?? 0) + count;
            }
          } else {
            const threads = await withTimeout(
              backend.listThreads(),
              this.fanoutRpcTimeoutMs,
              `connector "${slot.connectorId}" listThreads()`,
            );
            slot.consecutiveFailures = 0;
            totalThreads += threads.length;
            for (const t of threads) {
              if (t.status === "running" || t.status === "waiting_permission") {
                activeThreads += 1;
              }
              const key = encodeEngineId(slot.connectorId, t.activeEngineId || slot.connectorId);
              byEngine[key] = (byEngine[key] ?? 0) + 1;
            }
          }
        } catch (err) {
          this.log("warn", `getUsage failed on "${slot.connectorId}": ${sanitizeErrorText(err)}`);
          this.recordSlotFailure(slot, err);
        }
      }),
    );

    return {
      fetchedAt: Date.now(),
      source: "aggregate",
      providers,
      localSummary: {
        activeThreads,
        totalThreads,
        byEngine: { ...byEngine },
      },
    };
  }

  async getCapabilities(): Promise<BackendCapabilitiesSnapshot> {
    const perSlotResults = await Promise.all(
      this.slots.map(async (slot): Promise<{ summary: ConnectorCapabilitySummary; onlineCap?: BackendCapabilitiesSnapshot }> => {
        if (slot.status === "online" && slot.backend) {
          const backend = slot.backend;
          let cap: BackendCapabilitiesSnapshot | null = null;
          if (backend.getCapabilities) {
            try {
              cap = await withTimeout(
                Promise.resolve(backend.getCapabilities()),
                this.fanoutRpcTimeoutMs,
                `connector "${slot.connectorId}" getCapabilities()`,
              );
              slot.consecutiveFailures = 0;
              slot.lastCapabilities = cap;
              slot.displayName = cap.displayName || slot.spec.displayName;
            } catch (err) {
              this.log("warn", `getCapabilities failed on "${slot.connectorId}": ${sanitizeErrorText(err)}`);
              this.recordSlotFailure(slot, err);
              if ((slot.status as "online" | "offline") === "online" && slot.lastCapabilities) {
                cap = slot.lastCapabilities;
              }
            }
          } else {
            cap = defaultFallbackCapabilities(slot.spec, backend);
          }

          if ((slot.status as "online" | "offline") === "online" && cap) {
            const onlineTier = clampVerificationTier(cap.verificationTier, slot.spec.verificationTier);
            let slotHealthy = true;
            let unhealthyReason: string | undefined;
            if (backend.getConnectionHealth) {
              try {
                const h = await withTimeout(backend.getConnectionHealth(), 2_000, "getConnectionHealth");
                if (h && !h.ok && h.error && !/reconnecting|not paired/i.test(h.error)) {
                  slotHealthy = false;
                  unhealthyReason = h.error;
                }
              } catch { /* keep capability check */ }
            }
            if (
              slotHealthy &&
              cap.continuityMode === "live_desktop" &&
              cap.capabilities.liveDesktopContinuity?.level === "unsupported" &&
              !/not paired/i.test(cap.capabilities.liveDesktopContinuity.reason ?? "")
            ) {
              slotHealthy = false;
              unhealthyReason = cap.capabilities.liveDesktopContinuity.reason;
            }
            return {
              onlineCap: onlineTier ? { ...cap, verificationTier: onlineTier } : cap,
              summary: {
                connectorId: slot.connectorId,
                displayName: cap.displayName,
                status: slotHealthy ? "online" : "offline",
                ...(slotHealthy ? {} : unhealthyReason ? { error: unhealthyReason } : {}),
                continuityMode: cap.continuityMode,
                protocolSummary: cap.protocolSummary,
                deleteSemantics: cap.deleteSemantics,
                ...(onlineTier ? { verificationTier: onlineTier } : {}),
                capabilities: cap.capabilities,
                ...(cap.extensions ? { extensions: cap.extensions } : {}),
              },
            };
          }
        }

        const offlineTier = clampVerificationTier(
          slot.lastCapabilities?.verificationTier,
          slot.spec.verificationTier,
        );
        return {
          summary: {
            connectorId: slot.connectorId,
            displayName: slot.displayName,
            status: "offline",
            ...(slot.lastError ? { error: slot.lastError } : {}),
            continuityMode: slot.spec.continuityMode,
            protocolSummary: slot.spec.protocolSummary,
            deleteSemantics: slot.spec.deleteSemantics,
            ...(offlineTier ? { verificationTier: offlineTier } : {}),
            capabilities: slot.lastCapabilities?.capabilities ?? defaultOfflineCapabilities(slot.spec),
          },
        };
      }),
    );

    const connectorSummaries: ConnectorCapabilitySummary[] = [];
    const onlineCaps: BackendCapabilitiesSnapshot[] = [];
    for (const item of perSlotResults) {
      connectorSummaries.push(item.summary);
      if (item.onlineCap) {
        onlineCaps.push(item.onlineCap);
      }
    }

    const mergedMap = {} as BackendCapabilitiesMap;
    for (const key of BACKEND_CAPABILITY_KEYS) {
      mergedMap[key] = this.aggregateCapabilityKey(key, onlineCaps);
    }

    const anyOnlineLive = onlineCaps.some((c) => c.continuityMode === "live_desktop");
    const allOnlineArchive =
      onlineCaps.length > 0 && onlineCaps.every((c) => c.deleteSemantics === "archive");
    const names = connectorSummaries.map((c) => c.displayName).join(" + ");
    const distinctTiers = new Set<VerificationTier>(
      connectorSummaries
        .map((c) => c.verificationTier)
        .filter((t): t is VerificationTier => t !== undefined),
    );
    const uniformTier =
      distinctTiers.size === 1 && connectorSummaries.every((c) => c.verificationTier !== undefined)
        ? Array.from(distinctTiers)[0]
        : undefined;

    const mergedExtensions = mergeCapabilityExtensions(onlineCaps);

    return {
      schemaVersion: 1,
      backendId: "aggregate",
      displayName: `Multi-Backend Hub (${onlineCaps.length}/${connectorSummaries.length} online)`,
      continuityMode: anyOnlineLive ? "live_desktop" : "headless_local",
      protocolSummary: names.length > 240 ? `${names.slice(0, 237)}...` : names,
      deleteSemantics: allOnlineArchive ? "archive" : "delete",
      ...(uniformTier ? { verificationTier: uniformTier } : {}),
      capabilities: mergedMap,
      ...(mergedExtensions ? { extensions: mergedExtensions } : {}),
      connectors: connectorSummaries,
    };
  }

  private getExtensionDeps() {
    return {
      decodeNamespacedId,
      encodeNamespacedId,
      getSlot: (id: string) => this.slotsById.get(id),
      withTimeout,
      fanoutRpcTimeoutMs: this.fanoutRpcTimeoutMs,
      isFatalTransportError,
      recordSlotFailure: (slot: ConnectorSlot, err: unknown) => this.recordSlotFailure(slot, err),
    };
  }

  getConnectorConnectionHealth(
    connectorId: string,
  ): Promise<BackendConnectionHealth> | BackendConnectionHealth | undefined {
    const slot = this.slotsById.get(connectorId);
    if (!slot) return undefined;
    if (slot.status !== "online" || !slot.backend) {
      return { ok: false, error: slot.lastError ?? `${slot.displayName} is offline` };
    }
    if (slot.backend.getConnectionHealth) {
      return slot.backend.getConnectionHealth();
    }
    return { ok: true };
  }

  getWorkspaceChanges(options: WorkspaceChangesOptions): Promise<WorkspaceChangesSnapshot> {
    return aggregateGetWorkspaceChanges(this.getExtensionDeps(), options);
  }

  getWorkspaceFileDiff(options: WorkspaceFileDiffOptions): Promise<WorkspaceFileDiffResult> {
    return aggregateGetWorkspaceFileDiff(this.getExtensionDeps(), options);
  }

  listWorkItems(options: ListWorkItemsOptions): Promise<WorkItemsListResult> {
    return aggregateListWorkItems(this.getExtensionDeps(), this.slots, options);
  }

  getWorkItem(options: GetWorkItemOptions): Promise<WorkItemDetail> {
    return aggregateGetWorkItem(this.getExtensionDeps(), options);
  }

  replyWorkItem(options: ReplyWorkItemOptions): Promise<WorkItemReplyResult> {
    return aggregateReplyWorkItem(this.getExtensionDeps(), options);
  }

  readWorkItemAttachment(options: ReadWorkItemAttachmentOptions): Promise<WorkItemAttachmentContent> {
    return aggregateReadWorkItemAttachment(this.getExtensionDeps(), options);
  }

  markWorkItemsOpened(options: MarkWorkItemsOpenedOptions): Promise<{ seenEventId?: string }> {
    return aggregateMarkWorkItemsOpened(this.getExtensionDeps(), options);
  }

  getWorkItemsAttention(): WorkItemsAttentionSnapshot | null {
    return mergeWorkItemsAttentionSnapshots(this.slots);
  }

  private aggregateCapabilityKey(
    key: BackendCapabilityKey,
    onlineCaps: BackendCapabilitiesSnapshot[],
  ): CapabilityItemStatus {
    if (onlineCaps.length === 0) {
      return { level: "unsupported", reason: "No connectors are currently online." };
    }
    if (onlineCaps.length === 1) {
      return onlineCaps[0]!.capabilities[key];
    }
    const levels = new Set<CapabilitySupportLevel>(onlineCaps.map((c) => c.capabilities[key].level));
    if (levels.size === 1) {
      const onlyLevel = onlineCaps[0]!.capabilities[key].level;
      return { level: onlyLevel };
    }
    return {
      level: "partial",
      reason: "Varies across mounted connectors; inspect per-connector breakdown.",
    };
  }

  async shutdown(): Promise<void> {
    this.shuttingDown = true;
    if (this.recoveryTimer) {
      clearInterval(this.recoveryTimer);
      this.recoveryTimer = null;
    }
    if (this.recoveryInFlight) {
      await this.recoveryInFlight.catch(() => undefined);
    }
    this.connections.clear();
    await Promise.allSettled(
      this.slots.map(async (slot) => {
        const b = slot.backend;
        const bp = slot.broadcastProxy;
        slot.broadcastProxy = null;
        slot.threadProxies.clear();
        slot.backend = null;
        slot.status = "offline";
        if (b && bp) {
          try {
            b.unregisterConnection(bp);
          } catch {
            // ignore
          }
        }
        if (b) {
          await b.shutdown().catch(() => undefined);
        }
      }),
    );
  }
}
