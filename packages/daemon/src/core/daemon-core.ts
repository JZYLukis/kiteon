import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {
  BackendCapabilitiesSnapshot,
  compactDiffTexts,
  DaemonMessage,
  DiffContent,
  EngineDescriptor,
  EngineSegment,
  EventRecord,
  extractKiteonToolMeta,
  InteractionType,
  isSubagentToolCall,
  normalizeAgentPath,
  PendingPermission,
  PermissionOption,
  PromptAttachmentSummary,
  PromptImageAttachment,
  SessionConfigSnapshot,
  SlashCommandInfo,
  synthesizeSubagentSnapshot,
  ThreadEventKind,
  ThreadHistoryPage,
  ThreadSummary,
  toHostOsPath,
  UsageReportSnapshot,
} from "@kiteon/protocol";
import { AcpClient, AcpEngineConfig, AcpPermissionOutcome, JsonRpcNotification } from "../acp/acp-client.js";
import { MAX_SANDBOX_FILE_BYTES, SandboxFsError, WorkspaceFsSandbox } from "../acp/fs-sandbox.js";
import { EventJournal, IdentityAndTrustStore } from "../store/event-journal.js";
import {
  ClientSubscriber,
  createDaemonError,
  KiteonSessionBackend,
  PermissionReplyExtra,
  ThreadSyncBatchMessage,
} from "./backend.js";
import {
  boundSubagentPayload,
  boundSyncBatchEvents,
  boundToolIoValue,
  DIFF_PREVIEW_TRUNC_MARKER,
  EarlyNotificationBuffer,
  extractChunkText,
  extractInitialConfig,
  extractNormalizedDiffs,
  extractNormalizedLocations,
  extractStructuredQuestionsFromInput,
  extractToolContentText,
  MAX_LIVE_CHUNK_UTF8_BYTES,
  MAX_SYNC_BATCH_JSON_BYTES,
  mergeConfigOptions,
  mergeEarlyConfigNotifications,
  normalizeTitlePaths,
  parseConfigOptions,
  pathLeaf,
  sanitizeThreadTitle,
  splitTextByUtf8Bytes,
  truncateByUtf8Bytes,
} from "./daemon-acp-parsers.js";
import {
  buildAcpBackendCapabilities,
  DaemonEngineCatalogController,
  DEFAULT_AGY_ENGINE,
  isLikelyAuthError,
} from "./daemon-engine-catalog.js";
import { buildHandoffContext } from "./handoff.js";
import { DaemonIdentityHost, IssuedPairingToken, KiteonDaemonIdentityHost } from "./identity-host.js";

export { boundSubagentPayload } from "./daemon-acp-parsers.js";
export type { AcpHandshakeProbeResult } from "./daemon-engine-catalog.js";
export {
  DEFAULT_AGY_ENGINE,
  engineVerificationTier,
  isLikelyAuthError,
  probeAcpEngineConfig,
} from "./daemon-engine-catalog.js";
export type { ClientSubscriber, IssuedPairingToken };

interface PendingPermissionEntry {
  info: PendingPermission;
  resolve: (outcome: AcpPermissionOutcome) => void;
  timer?: NodeJS.Timeout;
}

interface ThreadRuntime {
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

export interface DaemonCoreOptions {
  dataDir: string;
  daemonName?: string;
  engines?: AcpEngineConfig[];
  defaultEngineId?: string;
  identityHost?: KiteonDaemonIdentityHost;
  journal?: EventJournal;
  cancelGraceTimeoutMs?: number;
  pendingPermissionTimeoutMs?: number;
}

const MAX_PENDING_PERMISSIONS_PER_THREAD = 16;
const DEFAULT_CANCEL_GRACE_TIMEOUT_MS = 8_000;
const DEFAULT_PENDING_PERMISSION_TIMEOUT_MS = 30 * 60_000;

export class DaemonCore implements KiteonSessionBackend {
  readonly identityHost: KiteonDaemonIdentityHost;
  readonly identityStore: IdentityAndTrustStore;
  readonly journal: EventJournal;
  private readonly dataDir: string;
  private readonly engines = new Map<string, AcpEngineConfig>();
  private readonly defaultEngineId: string;
  private readonly runtimes = new Map<string, ThreadRuntime>();
  private readonly ensuringRuntimes = new Map<string, Promise<ThreadRuntime>>();
  private readonly startingClients = new Set<AcpClient>();
  private readonly configQueues = new Map<string, Promise<void>>();
  private readonly pendingPromptTokens = new Map<string, Set<{ cancelled: boolean }>>();
  private readonly deletingThreads = new Set<string>();
  private readonly cancelGraceTimeoutMs: number;
  private readonly pendingPermissionTimeoutMs: number;
  private shuttingDown = false;
  private readonly subscribers = new Map<string, Set<ClientSubscriber>>();
  private readonly allSubscribers = new Set<ClientSubscriber>();
  private readonly engineCatalog: DaemonEngineCatalogController;

  constructor(options: DaemonCoreOptions) {
    this.dataDir = options.dataDir;
    this.cancelGraceTimeoutMs = Math.max(50, options.cancelGraceTimeoutMs ?? DEFAULT_CANCEL_GRACE_TIMEOUT_MS);
    this.pendingPermissionTimeoutMs = Math.max(
      50,
      options.pendingPermissionTimeoutMs ?? DEFAULT_PENDING_PERMISSION_TIMEOUT_MS,
    );
    this.identityHost =
      options.identityHost ?? new DaemonIdentityHost(options.dataDir, options.daemonName ?? "Kiteon Host");
    this.identityStore = this.identityHost.identityStore;
    this.journal = options.journal ?? new EventJournal(options.dataDir);
    const engineList = options.engines && options.engines.length > 0 ? options.engines : [DEFAULT_AGY_ENGINE];
    for (const eng of engineList) {
      this.engines.set(eng.id, eng);
    }
    this.defaultEngineId = options.defaultEngineId ?? engineList[0]!.id;
    if (!this.engines.has(this.defaultEngineId)) {
      throw new Error(
        `Default ACP engine "${this.defaultEngineId}" is not registered (available: ${Array.from(this.engines.keys()).join(", ")})`,
      );
    }

    this.engineCatalog = new DaemonEngineCatalogController({
      dataDir: this.dataDir,
      journal: this.journal,
      engines: this.engines,
      defaultEngineId: this.defaultEngineId,
      trackStartingClient: (acp) => {
        this.startingClients.add(acp);
        return () => {
          this.startingClients.delete(acp);
        };
      },
      isShuttingDown: () => this.shuttingDown,
      broadcastEnginesUpdated: () => this.broadcastEnginesUpdated(),
    });
  }

  registerConnection(sub: ClientSubscriber): void {
    this.allSubscribers.add(sub);
  }

  unregisterConnection(sub: ClientSubscriber): void {
    this.allSubscribers.delete(sub);
    for (const [threadId, set] of this.subscribers.entries()) {
      set.delete(sub);
      if (set.size === 0) {
        this.subscribers.delete(threadId);
      }
    }
  }

  // -------------------------------------------------------------------------
  // Pairing Tokens (Delegated to shared DaemonIdentityHost)
  // -------------------------------------------------------------------------

  issuePairingToken(ttlMs = 5 * 60_000): IssuedPairingToken {
    return this.identityHost.issuePairingToken(ttlMs);
  }

  getUsage(): UsageReportSnapshot {
    const threads = this.listThreads();
    let activeThreads = 0;
    const byEngine = Object.create(null) as Record<string, number>;
    for (const t of threads) {
      if (t.status === "running" || t.status === "waiting_permission") {
        activeThreads += 1;
      }
      const eng = (t.activeEngineId || "acp").trim() || "acp";
      byEngine[eng] = (byEngine[eng] ?? 0) + 1;
    }
    return {
      fetchedAt: Date.now(),
      source: "acp",
      providers: [],
      localSummary: {
        activeThreads,
        totalThreads: threads.length,
        byEngine: { ...byEngine },
      },
    };
  }

  getCapabilities(): BackendCapabilitiesSnapshot {
    return buildAcpBackendCapabilities(Array.from(this.engines.keys()));
  }

  hasValidPairingTokenId(candidateTokenId: string): boolean {
    return this.identityHost.hasValidPairingTokenId(candidateTokenId);
  }

  verifyAndConsumePairingProof(candidateTokenId: string, transcriptHash: Uint8Array, proofBytes: Uint8Array): boolean {
    return this.identityHost.verifyAndConsumePairingProof(candidateTokenId, transcriptHash, proofBytes);
  }

  // -------------------------------------------------------------------------
  // Engines, Workspace FS Sandbox & Permission Arbitration
  // -------------------------------------------------------------------------

  listEngines(): { engines: EngineDescriptor[]; defaultEngineId: string } {
    return this.engineCatalog.listEngines();
  }

  /**
   * Probes configured ACP engines once on setup (or on explicit `force: true`
   * refresh) to discover available model lists and default models, persisting
   * the catalog in `EventJournal` for instant subsequent engine switches.
   */
  async probeEngineModels(
    options: { engineId?: string; force?: boolean; cwd?: string } = {},
  ): Promise<{ engines: EngineDescriptor[]; defaultEngineId: string }> {
    return this.engineCatalog.probeEngineModels(options);
  }

  private installWorkspaceFsHandlers(acp: AcpClient, hostCwd: string, getRuntime: () => ThreadRuntime | null): void {
    const sandbox = new WorkspaceFsSandbox({
      workspaceRootHost: hostCwd,
      deniedRootsHost: [this.dataDir],
    });
    acp.setFsHandlers({
      readTextFile: async (params) => {
        const runtime = getRuntime();
        if (this.shuttingDown || runtime?.detached) {
          throw new SandboxFsError(-32000, "Session is no longer active");
        }
        const res = sandbox.readTextFile(params.path, params.line, params.limit);
        return { content: res.content };
      },
      writeTextFile: async (params) => {
        const runtime = getRuntime();
        if (!runtime || runtime.detached || this.shuttingDown) {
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

        const outcome = await this.requestLocalPermission(runtime, {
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
          this.shuttingDown ||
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

  private armPermissionTimeout(runtime: ThreadRuntime, requestId: string): NodeJS.Timeout {
    const timer = setTimeout(() => {
      const entry = runtime.pendingPermissions.get(requestId);
      if (!entry) return;
      runtime.pendingPermissions.delete(requestId);
      entry.resolve({ outcome: "cancelled", message: "Permission request timed out" });
      if (!runtime.detached && !this.shuttingDown && this.journal.getThread(runtime.threadId)) {
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_resolved", {
          requestId,
          outcome: "cancelled",
          reason: "timeout",
        });
        if (runtime.pendingPermissions.size === 0) {
          const updated = this.journal.updateThread(runtime.threadId, {
            status: runtime.inFlightTurn ? "running" : "idle",
          });
          this.broadcastThreadUpdated(updated);
        }
      }
    }, this.pendingPermissionTimeoutMs);
    timer.unref?.();
    return timer;
  }

  private requestLocalPermission(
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
    if (runtime.detached || this.shuttingDown) {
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
      const timer = this.armPermissionTimeout(runtime, requestId);
      runtime.pendingPermissions.set(requestId, { info, resolve, timer });
      const waitingThread = this.journal.updateThread(runtime.threadId, { status: "waiting_permission" });
      this.broadcastThreadUpdated(waitingThread);
      this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_request", {
        ...info,
      });
    });
  }

  private async startNewAcpSession(params: {
    engineId: string;
    engineConfig: AcpEngineConfig;
    hostCwd: string;
    requestedModelId?: string;
    getRuntime: () => ThreadRuntime | null;
    missingSessionIdError: string;
    shutdownCodeOnModelApply?: boolean;
  }): Promise<{
    acp: AcpClient;
    engineSessionId: string;
    config: SessionConfigSnapshot;
    earlyList: JsonRpcNotification[];
    onEarlyNotif: (notif: JsonRpcNotification) => void;
  }> {
    const acp = new AcpClient(params.engineConfig, params.hostCwd);
    this.installWorkspaceFsHandlers(acp, params.hostCwd, params.getRuntime);
    this.startingClients.add(acp);
    const earlyNotifications = new EarlyNotificationBuffer();
    const onEarlyNotif = (notif: JsonRpcNotification) => {
      earlyNotifications.push(notif);
    };
    acp.on("notification", onEarlyNotif);

    let newRes: Record<string, unknown>;
    try {
      await acp.initialize();
      if (this.shuttingDown) {
        throw new Error("Daemon is shutting down");
      }
      this.engineCatalog.recordEngineCapabilities(params.engineId, acp);
      try {
        newRes = await acp.newSession(params.hostCwd);
      } catch (sessionErr) {
        if (isLikelyAuthError(sessionErr)) {
          this.engineCatalog.recordEngineCapabilities(params.engineId, acp, { requiresAuth: true });
        }
        throw sessionErr;
      }
      if (this.shuttingDown) {
        throw new Error("Daemon is shutting down");
      }
      this.engineCatalog.recordEngineCapabilities(params.engineId, acp, { requiresAuth: false });
    } catch (err) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      throw err;
    }

    const engineSessionId = typeof newRes.sessionId === "string" ? newRes.sessionId : "";
    if (!engineSessionId) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      throw new Error(params.missingSessionIdError);
    }

    const earlyList = earlyNotifications.values();
    const config = extractInitialConfig(newRes);
    mergeEarlyConfigNotifications(config, earlyList);
    await this.engineCatalog.applyInitialRequestedModel(
      acp,
      engineSessionId,
      params.engineId,
      config,
      newRes,
      params.requestedModelId,
    );
    if (this.shuttingDown) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      const err = new Error("Daemon is shutting down") as Error & { code?: string };
      if (params.shutdownCodeOnModelApply) {
        err.code = "SHUTTING_DOWN";
      }
      throw err;
    }

    return { acp, engineSessionId, config, earlyList, onEarlyNotif };
  }

  // -------------------------------------------------------------------------
  // Threads, Auto-Recovery Runtime, Subscriptions & Monotonic Seq Broadcast
  // -------------------------------------------------------------------------

  listThreads(): ThreadSummary[] {
    return this.journal.listThreads();
  }

  async createThread(
    cwdInput: string,
    engineId?: string,
    title?: string,
    modelId?: string,
    workspaceId?: string,
  ): Promise<ThreadSummary> {
    if (typeof workspaceId === "string" && workspaceId.trim().length > 0) {
      throw createDaemonError(
        "UNSUPPORTED_BY_BACKEND",
        "Native ACP does not support workspaceId; create threads by cwd instead",
      );
    }
    const chosenEngineId = engineId ?? this.defaultEngineId;
    const engineConfig = this.engines.get(chosenEngineId);
    if (!engineConfig) {
      throw new Error(`Unknown ACP engine: ${chosenEngineId}`);
    }

    const hostCwd = path.resolve(toHostOsPath(cwdInput));
    if (!fs.existsSync(hostCwd) || !fs.statSync(hostCwd).isDirectory()) {
      throw new Error(`Workspace directory does not exist: ${cwdInput}`);
    }
    const canonicalCwd = normalizeAgentPath(hostCwd);

    const threadId = `thr_${crypto.randomBytes(8).toString("hex")}`;
    const segmentId = `seg_${crypto.randomBytes(6).toString("hex")}`;

    let activeRuntime: ThreadRuntime | null = null;
    const {
      acp,
      engineSessionId,
      config: initialConfig,
      earlyList,
      onEarlyNotif,
    } = await this.startNewAcpSession({
      engineId: chosenEngineId,
      engineConfig,
      hostCwd,
      requestedModelId: modelId,
      getRuntime: () => activeRuntime,
      missingSessionIdError: "ACP session/new did not return a sessionId",
    });

    const now = Date.now();
    const segment: EngineSegment = {
      segmentId,
      engineId: chosenEngineId,
      engineSessionId,
      cwd: canonicalCwd,
      startedAt: now,
      ...(initialConfig.currentModelId ? { modelId: initialConfig.currentModelId } : {}),
      ...(initialConfig.currentModeId ? { modeId: initialConfig.currentModeId } : {}),
    };

    const summary: ThreadSummary = {
      threadId,
      title: sanitizeThreadTitle(title) || sanitizeThreadTitle(pathLeaf(canonicalCwd)) || "Workspace",
      cwd: canonicalCwd,
      activeSegmentId: segmentId,
      activeEngineId: chosenEngineId,
      status: "idle",
      latestSeq: 0,
      createdAt: now,
      updatedAt: now,
    };

    this.journal.createThread(summary, segment, initialConfig);

    const runtime: ThreadRuntime = {
      threadId,
      segmentId,
      engineId: chosenEngineId,
      engineSessionId,
      client: acp,
      inFlightTurn: false,
      pendingPermissions: new Map(),
      config: initialConfig,
    };
    activeRuntime = runtime;
    this.startingClients.delete(acp);
    this.runtimes.set(threadId, runtime);
    acp.off("notification", onEarlyNotif);
    this.attachAcpHandlers(runtime);

    this.appendAndBroadcast(threadId, segmentId, "segment_started", {
      engineId: chosenEngineId,
      engineSessionId,
      cwd: canonicalCwd,
      ...(initialConfig.currentModelId ? { modelId: initialConfig.currentModelId } : {}),
      ...(initialConfig.currentModeId ? { modeId: initialConfig.currentModeId } : {}),
    });

    if (initialConfig.configOptions.length > 0 || initialConfig.currentModelId || initialConfig.currentModeId) {
      this.appendAndBroadcast(threadId, segmentId, "config_update", {
        ...initialConfig,
      });
    }

    // Replay non-config early notifications emitted during session/new (e.g. available_commands_update)
    for (const notif of earlyList) {
      const su = (notif.params?.update as Record<string, unknown> | undefined)?.sessionUpdate;
      if (su === "config_option_update" || su === "current_mode_update") continue;
      this.dispatchNotification(runtime, notif);
    }

    const updated = this.journal.getThread(threadId)!;
    this.broadcastThreadUpdated(updated);
    return updated;
  }

  async renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    return this.runSerializedConfig(threadId, async () => {
      if (this.shuttingDown) {
        const err = new Error("Daemon is shutting down") as Error & { code?: string };
        err.code = "SHUTTING_DOWN";
        throw err;
      }
      const existing = this.journal.getThread(threadId);
      if (!existing || this.deletingThreads.has(threadId)) {
        const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
        err.code = "THREAD_NOT_FOUND";
        throw err;
      }
      const trimmed = titleInput.trim();
      if (trimmed.length === 0 || trimmed.length > 160 || /[\x00-\x1f\x7f]/.test(trimmed)) {
        const err = new Error("Invalid thread title") as Error & { code?: string };
        err.code = "INVALID_TITLE";
        throw err;
      }
      this.journal.setUserRenamed(threadId, true);
      const updated = this.journal.updateThread(threadId, { title: trimmed });
      this.appendAndBroadcast(threadId, updated.activeSegmentId, "session_info", { title: trimmed });
      const latest = this.journal.getThread(threadId) ?? updated;
      this.broadcastThreadUpdated(latest);
      return latest;
    });
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    return this.runSerializedConfig(threadId, async () => {
      if (this.shuttingDown) {
        const err = new Error("Daemon is shutting down") as Error & { code?: string };
        err.code = "SHUTTING_DOWN";
        throw err;
      }
      const existing = this.journal.getThread(threadId);
      if (!existing) {
        const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
        err.code = "THREAD_NOT_FOUND";
        throw err;
      }
      this.deletingThreads.add(threadId);
      try {
        // Wait for any concurrent rehydration to settle before tearing down runtime
        const inflightEnsure = this.ensuringRuntimes.get(threadId);
        if (inflightEnsure) {
          await inflightEnsure.catch(() => {});
        }
        const runtime = this.runtimes.get(threadId);
        if (runtime) {
          this.runtimes.delete(threadId);
          this.detachRuntime(runtime, true);
          if (runtime.inFlightTurn) {
            runtime.client.cancel(runtime.engineSessionId);
          }
          this.startingClients.add(runtime.client);
          try {
            await runtime.client.close();
          } finally {
            this.startingClients.delete(runtime.client);
          }
        }
        this.subscribers.delete(threadId);
        this.journal.deleteThread(threadId);
        this.broadcastThreadDeleted(threadId);
        return { deleted: true, threadId };
      } finally {
        this.deletingThreads.delete(threadId);
      }
    });
  }

  /**
   * Ensures a persisted thread has a live ACP runtime, transparently recovering
   * after daemon restart or child subprocess crash (attempting `session/load`
   * first when supported, otherwise starting a fresh `EngineSegment`).
   */
  async ensureRuntime(threadId: string): Promise<ThreadRuntime> {
    const existing = this.runtimes.get(threadId);
    if (existing && existing.client.isAlive) {
      return existing;
    }

    const inFlight = this.ensuringRuntimes.get(threadId);
    if (inFlight) return inFlight;

    const promise = this.rehydrateRuntime(threadId).finally(() => {
      this.ensuringRuntimes.delete(threadId);
    });
    this.ensuringRuntimes.set(threadId, promise);
    return promise;
  }

  private async rehydrateRuntime(threadId: string): Promise<ThreadRuntime> {
    const thread = this.journal.getThread(threadId);
    if (!thread || this.deletingThreads.has(threadId)) {
      const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
      err.code = "THREAD_NOT_FOUND";
      throw err;
    }
    const engineConfig = this.engines.get(thread.activeEngineId);
    if (!engineConfig) {
      throw new Error(`Configured ACP engine not available: ${thread.activeEngineId}`);
    }
    const hostCwd = path.resolve(toHostOsPath(thread.cwd));
    if (!fs.existsSync(hostCwd) || !fs.statSync(hostCwd).isDirectory()) {
      throw new Error(`Workspace directory no longer exists: ${thread.cwd}`);
    }

    const segments = this.journal.getSegments(threadId);
    const lastSeg = segments[segments.length - 1];
    const savedConfig = this.journal.getConfig(threadId);

    const acp = new AcpClient(engineConfig, hostCwd);
    let recoveredRuntime: ThreadRuntime | null = null;
    this.installWorkspaceFsHandlers(acp, hostCwd, () => recoveredRuntime);
    this.startingClients.add(acp);
    const earlyNotifications = new EarlyNotificationBuffer();
    const onEarlyNotif = (notif: JsonRpcNotification) => {
      earlyNotifications.push(notif);
    };
    acp.on("notification", onEarlyNotif);

    let segmentId = lastSeg?.segmentId ?? `seg_${crypto.randomBytes(6).toString("hex")}`;
    let engineSessionId = lastSeg?.engineSessionId ?? "";
    let openedNewSegment = false;
    let runtimeConfig: SessionConfigSnapshot = savedConfig;
    const loadConfigNotifications: JsonRpcNotification[] = [];

    try {
      const initRes = await acp.initialize();
      if (this.shuttingDown) throw new Error("Daemon is shutting down");
      this.engineCatalog.recordEngineCapabilities(thread.activeEngineId, acp);
      const caps = (initRes.agentCapabilities ?? {}) as Record<string, unknown>;
      const supportsLoad = caps.loadSession === true || caps.load_session === true;

      let loaded = false;
      if (supportsLoad && engineSessionId) {
        try {
          earlyNotifications.clear();
          await acp.loadSession(engineSessionId, hostCwd);
          if (this.shuttingDown) throw new Error("Daemon is shutting down");
          loaded = true;
          // Preserve config/command notifications emitted during session/load while dropping
          // historical replay text/thought/tool chunks (EventJournal is the source of truth).
          for (const notif of earlyNotifications.values()) {
            const su = (notif.params?.update as Record<string, unknown> | undefined)?.sessionUpdate;
            if (su === "available_commands_update" || su === "current_mode_update" || su === "config_option_update") {
              loadConfigNotifications.push(notif);
            }
          }
          earlyNotifications.clear();
        } catch (err) {
          if (this.shuttingDown) throw err;
          loaded = false;
        }
      }

      if (!loaded) {
        earlyNotifications.clear();
        const newRes = await acp.newSession(hostCwd);
        if (this.shuttingDown) throw new Error("Daemon is shutting down");
        engineSessionId = typeof newRes.sessionId === "string" ? newRes.sessionId : "";
        if (!engineSessionId) {
          throw new Error("ACP session/new during recovery did not return a sessionId");
        }
        segmentId = `seg_${crypto.randomBytes(6).toString("hex")}`;
        runtimeConfig = extractInitialConfig(newRes);
        mergeEarlyConfigNotifications(runtimeConfig, earlyNotifications.values());
        await this.engineCatalog.applyInitialRequestedModel(
          acp,
          engineSessionId,
          thread.activeEngineId,
          runtimeConfig,
          newRes,
          lastSeg?.modelId ?? savedConfig.currentModelId,
        );
        openedNewSegment = true;
      }
    } catch (err) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      throw err;
    }

    if (this.shuttingDown || this.deletingThreads.has(threadId) || !this.journal.getThread(threadId)) {
      acp.off("notification", onEarlyNotif);
      this.startingClients.delete(acp);
      await acp.close();
      const err = new Error(`Thread deleted or unavailable: ${threadId}`) as Error & { code?: string };
      err.code = "THREAD_NOT_FOUND";
      throw err;
    }

    if (openedNewSegment) {
      const seg: EngineSegment = {
        segmentId,
        engineId: thread.activeEngineId,
        engineSessionId,
        cwd: thread.cwd,
        startedAt: Date.now(),
        ...(runtimeConfig.currentModelId ? { modelId: runtimeConfig.currentModelId } : {}),
        ...(runtimeConfig.currentModeId ? { modeId: runtimeConfig.currentModeId } : {}),
      };
      this.journal.addSegment(threadId, seg);
      this.journal.updateConfig(threadId, runtimeConfig);
    }

    const runtime: ThreadRuntime = {
      threadId,
      segmentId,
      engineId: thread.activeEngineId,
      engineSessionId,
      client: acp,
      inFlightTurn: false,
      pendingPermissions: new Map(),
      config: runtimeConfig,
    };
    recoveredRuntime = runtime;
    this.startingClients.delete(acp);
    this.runtimes.set(threadId, runtime);
    acp.off("notification", onEarlyNotif);
    this.attachAcpHandlers(runtime);

    if (openedNewSegment) {
      this.appendAndBroadcast(threadId, segmentId, "segment_started", {
        engineId: thread.activeEngineId,
        engineSessionId,
        cwd: thread.cwd,
        recovered: true,
      });
      if (runtimeConfig.configOptions.length > 0) {
        this.appendAndBroadcast(threadId, segmentId, "config_update", { ...runtimeConfig });
      }
      for (const notif of earlyNotifications.values()) {
        this.dispatchNotification(runtime, notif);
      }
      const updated = this.journal.getThread(threadId)!;
      this.broadcastThreadUpdated(updated);
    }

    for (const notif of loadConfigNotifications) {
      this.dispatchNotification(runtime, notif);
    }
    this.engineCatalog.recordEngineCatalog(thread.activeEngineId, runtime.config);

    if (thread.status === "error") {
      const recovered = this.journal.updateThread(threadId, { status: "idle" });
      this.broadcastThreadUpdated(recovered);
    }

    return runtime;
  }

  subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
    clientSyncEpoch?: string,
  ): ThreadSyncBatchMessage {
    const thread = this.journal.getThread(threadId);
    if (!thread || this.deletingThreads.has(threadId)) {
      const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
      err.code = "THREAD_NOT_FOUND";
      throw err;
    }
    let set = this.subscribers.get(threadId);
    if (!set) {
      set = new Set();
      this.subscribers.set(threadId, set);
    }
    set.add(sub);

    const syncEpoch = `acp:${this.identityStore.daemonId}:${thread.createdAt}`;
    let effectiveAfterSeq = afterSeq;
    let fullReset = false;
    if (
      afterSeq > 0 &&
      clientSyncEpoch !== undefined &&
      (clientSyncEpoch !== syncEpoch || afterSeq > thread.latestSeq)
    ) {
      effectiveAfterSeq = 0;
      fullReset = true;
    }

    const segments = this.journal.getSegments(threadId);
    const runtime = this.runtimes.get(threadId);
    const pendingPermissions = runtime ? Array.from(runtime.pendingPermissions.values()).map((p) => p.info) : [];
    const config: SessionConfigSnapshot = runtime ? structuredClone(runtime.config) : this.journal.getConfig(threadId);
    const baseOverheadBytes = Buffer.byteLength(
      JSON.stringify({
        type: "sync_batch",
        threadId,
        thread,
        segments,
        events: [],
        latestSeq: thread.latestSeq,
        pendingPermissions,
        config,
        syncEpoch,
        fullReset: true,
        hasOlder: true,
        historyCursor: "1",
      }),
      "utf8",
    );
    const eventBudgetBytes = Math.max(64 * 1024, MAX_SYNC_BATCH_JSON_BYTES - baseOverheadBytes);
    const page = this.journal.readEventPageBefore(
      threadId,
      Number.MAX_SAFE_INTEGER,
      eventBudgetBytes,
      effectiveAfterSeq,
    );
    const events = boundSyncBatchEvents(page.events, eventBudgetBytes);
    const hasOlder = page.hasOlder || events.length < page.events.length;
    if (clientSyncEpoch !== undefined && effectiveAfterSeq > 0 && hasOlder) {
      fullReset = true;
    }

    return {
      type: "sync_batch",
      threadId,
      thread,
      segments,
      events,
      latestSeq: thread.latestSeq,
      pendingPermissions,
      config,
      syncEpoch,
      ...(fullReset ? { fullReset: true } : {}),
      ...(hasOlder && events.length > 0 ? { hasOlder: true, historyCursor: String(events[0]!.seq) } : {}),
    };
  }

  getThreadHistory(threadId: string, historyCursor: string, clientSyncEpoch?: string): ThreadHistoryPage {
    const thread = this.journal.getThread(threadId);
    if (!thread || this.deletingThreads.has(threadId)) {
      const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
      err.code = "THREAD_NOT_FOUND";
      throw err;
    }
    const syncEpoch = `acp:${this.identityStore.daemonId}:${thread.createdAt}`;
    if (clientSyncEpoch !== undefined && clientSyncEpoch !== syncEpoch) {
      const err = new Error("Timeline changed while reading older history") as Error & { code?: string };
      err.code = "SYNC_EPOCH_CHANGED";
      throw err;
    }
    const beforeSeq = Number(historyCursor);
    if (!Number.isSafeInteger(beforeSeq) || beforeSeq <= 0 || historyCursor !== String(beforeSeq)) {
      const err = new Error("Invalid native history cursor") as Error & { code?: string };
      err.code = "INVALID_HISTORY_CURSOR";
      throw err;
    }
    const page = this.journal.readEventPageBefore(threadId, beforeSeq, MAX_SYNC_BATCH_JSON_BYTES - 64 * 1024);
    const events = boundSyncBatchEvents(page.events, MAX_SYNC_BATCH_JSON_BYTES - 64 * 1024);
    const hasOlder = page.hasOlder || events.length < page.events.length;
    return {
      threadId,
      events,
      hasOlder,
      ...(hasOlder && events.length > 0 ? { nextCursor: String(events[0]!.seq) } : {}),
      syncEpoch,
    };
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    const set = this.subscribers.get(threadId);
    if (!set) return;
    set.delete(sub);
    if (set.size === 0) {
      this.subscribers.delete(threadId);
    }
  }

  async sendPrompt(
    threadId: string,
    text: string,
    clientMessageId?: string,
    attachments?: PromptImageAttachment[],
  ): Promise<{ accepted: true }> {
    const preToken = { cancelled: false };
    let tokenSet = this.pendingPromptTokens.get(threadId);
    if (!tokenSet) {
      tokenSet = new Set();
      this.pendingPromptTokens.set(threadId, tokenSet);
    }
    tokenSet.add(preToken);

    return this.runSerializedConfig(threadId, async () => {
      try {
        if (this.shuttingDown || this.deletingThreads.has(threadId) || !this.journal.getThread(threadId)) {
          const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
          err.code = "THREAD_NOT_FOUND";
          throw err;
        }
        if (preToken.cancelled) {
          return { accepted: true };
        }
        const runtime = await this.ensureRuntime(threadId);
        if (
          runtime.detached ||
          this.shuttingDown ||
          this.deletingThreads.has(threadId) ||
          !this.journal.getThread(threadId)
        ) {
          const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
          err.code = "THREAD_NOT_FOUND";
          throw err;
        }
        if (preToken.cancelled) {
          return { accepted: true };
        }
        if (runtime.inFlightTurn) {
          const err = new Error("A turn is already in progress on this thread") as Error & { code?: string };
          err.code = "TURN_IN_PROGRESS";
          throw err;
        }
        if (
          attachments &&
          attachments.length > 0 &&
          this.journal.getEngineCatalog(runtime.engineId)?.capabilities?.supportsImages === false
        ) {
          const err = new Error(`Image attachments are not supported by engine "${runtime.engineId}"`) as Error & {
            code?: string;
          };
          err.code = "UNSUPPORTED_CAPABILITY";
          throw err;
        }
        runtime.inFlightTurn = true;
        runtime.activePlanToolId = undefined;

        const runningThread = this.journal.updateThread(threadId, { status: "running" });
        this.broadcastThreadUpdated(runningThread);

        const attachmentSummaries: PromptAttachmentSummary[] = (attachments ?? []).map((att) => {
          const pad = att.data.endsWith("==") ? 2 : att.data.endsWith("=") ? 1 : 0;
          const sizeBytes = Math.max(0, Math.floor((att.data.length * 3) / 4) - pad);
          return {
            mimeType: att.mimeType,
            ...(att.fileName ? { fileName: att.fileName } : {}),
            sizeBytes,
          };
        });

        this.appendAndBroadcast(threadId, runtime.segmentId, "user_message", {
          text,
          ...(attachmentSummaries.length > 0 ? { attachments: attachmentSummaries } : {}),
          ...(clientMessageId ? { clientMessageId } : {}),
        });

        const pendingHandoff = this.journal.getPendingHandoffContext(threadId);
        const effectivePromptText =
          pendingHandoff && pendingHandoff.length > 0
            ? text.length > 0
              ? `${pendingHandoff}\n\n[User message]\n${text}`
              : pendingHandoff
            : text;

        void runtime.client
          .prompt(runtime.engineSessionId, effectivePromptText, attachments)
          .then((res) => {
            if (runtime.cancelGraceTimer) {
              clearTimeout(runtime.cancelGraceTimer);
              runtime.cancelGraceTimer = undefined;
            }
            runtime.inFlightTurn = false;
            if (runtime.detached || this.deletingThreads.has(threadId) || !this.journal.getThread(threadId)) {
              this.cancelAllPendingPermissions(runtime, true);
              return;
            }
            this.cancelAllPendingPermissions(runtime);
            if (pendingHandoff) {
              this.journal.setPendingHandoffContext(threadId, undefined);
            }
            this.appendAndBroadcast(threadId, runtime.segmentId, "turn_completed", {
              stopReason: typeof res.stopReason === "string" ? res.stopReason : "end_turn",
              ...(res.usage && typeof res.usage === "object" ? { usage: res.usage } : {}),
            });
            // Refresh cached engine model catalog after an actual conversation turn completes.
            this.engineCatalog.recordEngineCatalog(runtime.engineId, runtime.config);
            const idleThread = this.journal.updateThread(threadId, { status: "idle" });
            this.broadcastThreadUpdated(idleThread);
          })
          .catch((err: unknown) => {
            if (runtime.cancelGraceTimer) {
              clearTimeout(runtime.cancelGraceTimer);
              runtime.cancelGraceTimer = undefined;
            }
            runtime.inFlightTurn = false;
            if (runtime.detached || this.deletingThreads.has(threadId) || !this.journal.getThread(threadId)) {
              this.cancelAllPendingPermissions(runtime, true);
              return;
            }
            this.cancelAllPendingPermissions(runtime);
            if (this.shuttingDown) {
              // Clean daemon shutdown must not corrupt active threads into permanent "error" state
              const idleThread = this.journal.updateThread(threadId, { status: "idle" });
              this.broadcastThreadUpdated(idleThread);
              return;
            }
            // Send cancel if prompt timed out while ACP subprocess is still running
            runtime.client.cancel(runtime.engineSessionId);
            const msg = err instanceof Error ? err.message : String(err);
            this.appendAndBroadcast(threadId, runtime.segmentId, "error", {
              code: "PROMPT_FAILED",
              message: msg,
            });
            const errThread = this.journal.updateThread(threadId, { status: "error" });
            this.broadcastThreadUpdated(errThread);
          });

        return { accepted: true };
      } finally {
        const set = this.pendingPromptTokens.get(threadId);
        if (set) {
          set.delete(preToken);
          if (set.size === 0) {
            this.pendingPromptTokens.delete(threadId);
          }
        }
      }
    });
  }

  cancelTurn(threadId: string): { cancelled: boolean } {
    let cancelledPre = false;
    const preTokens = this.pendingPromptTokens.get(threadId);
    if (preTokens) {
      for (const token of preTokens) {
        if (!token.cancelled) {
          token.cancelled = true;
          cancelledPre = true;
        }
      }
    }
    const runtime = this.runtimes.get(threadId);
    if (!runtime || (!runtime.inFlightTurn && runtime.pendingPermissions.size === 0)) {
      return { cancelled: cancelledPre };
    }
    const hadPending = runtime.pendingPermissions.size > 0;
    this.cancelAllPendingPermissions(runtime);
    if (hadPending) {
      const updated = this.journal.updateThread(threadId, {
        status: runtime.inFlightTurn ? "running" : "idle",
      });
      this.broadcastThreadUpdated(updated);
    }
    const sent = runtime.inFlightTurn ? runtime.client.cancel(runtime.engineSessionId) : false;
    if (runtime.inFlightTurn && !runtime.cancelGraceTimer && !this.shuttingDown) {
      runtime.cancelGraceTimer = setTimeout(() => {
        runtime.cancelGraceTimer = undefined;
        if (runtime.detached || !runtime.inFlightTurn || this.shuttingDown || this.runtimes.get(threadId) !== runtime) {
          return;
        }
        runtime.inFlightTurn = false;
        this.runtimes.delete(threadId);
        this.detachRuntime(runtime);
        void runtime.client.close().catch(() => undefined);
        if (!this.deletingThreads.has(threadId) && this.journal.getThread(threadId)) {
          this.appendAndBroadcast(threadId, runtime.segmentId, "turn_completed", {
            stopReason: "cancelled",
          });
          const idleThread = this.journal.updateThread(threadId, { status: "idle" });
          this.broadcastThreadUpdated(idleThread);
        }
      }, this.cancelGraceTimeoutMs);
      runtime.cancelGraceTimer.unref?.();
    }
    return { cancelled: sent || hadPending || cancelledPre };
  }

  replyPermission(
    threadId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    resolvedByClientId: string,
    extra?: PermissionReplyExtra,
  ): { resolved: true } {
    const runtime = this.runtimes.get(threadId);
    if (!runtime) {
      const err = new Error(`Thread runtime not found: ${threadId}`) as Error & { code?: string };
      err.code = "NOT_FOUND";
      throw err;
    }

    const pending = runtime.pendingPermissions.get(requestId);
    if (!pending) {
      const err = new Error(`Permission request already resolved or unknown: ${requestId}`) as Error & {
        code?: string;
      };
      err.code = "ALREADY_RESOLVED";
      throw err;
    }

    const hasStructuredAnswer = Boolean(
      (extra?.answers && Object.keys(extra.answers).length > 0) ||
        (extra?.updatedInput && Object.keys(extra.updatedInput).length > 0),
    );
    if (outcome === "selected") {
      if (optionId !== undefined && optionId.length > 0) {
        const matchedOpt = pending.info.options.find((o) => o.optionId === optionId);
        const validOption = pending.info.options.length === 0 ? hasStructuredAnswer : Boolean(matchedOpt);
        if (!validOption) {
          const err = new Error(`Invalid optionId: ${String(optionId)}`) as Error & { code?: string };
          err.code = "INVALID_OPTION";
          throw err;
        }
        if (
          matchedOpt &&
          hasStructuredAnswer &&
          (matchedOpt.kind.toLowerCase().startsWith("reject") || matchedOpt.kind.toLowerCase().startsWith("deny"))
        ) {
          const err = new Error(`Cannot combine reject optionId "${optionId}" with structured answers`) as Error & {
            code?: string;
          };
          err.code = "INVALID_OPTION";
          throw err;
        }
      } else if (!hasStructuredAnswer) {
        const err = new Error(`Invalid optionId: ${String(optionId)}`) as Error & { code?: string };
        err.code = "INVALID_OPTION";
        throw err;
      }
    }

    if (pending.timer) {
      clearTimeout(pending.timer);
      pending.timer = undefined;
    }
    runtime.pendingPermissions.delete(requestId);
    pending.resolve({
      outcome,
      ...(optionId ? { optionId } : {}),
      ...(extra?.answers ? { answers: extra.answers } : {}),
      ...(extra?.updatedInput ? { updatedInput: extra.updatedInput } : {}),
      ...(extra?.message ? { message: extra.message } : {}),
    });

    this.appendAndBroadcast(threadId, runtime.segmentId, "permission_resolved", {
      requestId,
      outcome,
      ...(optionId ? { optionId } : {}),
      resolvedByClientId,
    });

    if (runtime.pendingPermissions.size === 0 && !runtime.detached && !this.shuttingDown) {
      const updated = this.journal.updateThread(threadId, {
        status: runtime.inFlightTurn ? "running" : "idle",
      });
      this.broadcastThreadUpdated(updated);
    }

    return { resolved: true };
  }

  private runSerializedConfig<T>(threadId: string, op: () => Promise<T>): Promise<T> {
    const prev = this.configQueues.get(threadId) ?? Promise.resolve();
    const run = prev.then(op, op);
    const tail = run.then(
      () => undefined,
      () => undefined,
    );
    this.configQueues.set(threadId, tail);
    void tail.finally(() => {
      if (this.configQueues.get(threadId) === tail) {
        this.configQueues.delete(threadId);
      }
    });
    return run;
  }

  async switchEngine(
    threadId: string,
    targetEngineId: string,
    options: { modelId?: string; includeHandoffContext?: boolean; handoffNote?: string } = {},
  ): Promise<{ thread: ThreadSummary; segment: EngineSegment; config: SessionConfigSnapshot }> {
    return this.runSerializedConfig(threadId, async () => {
      if (this.shuttingDown) {
        const err = new Error("Daemon is shutting down") as Error & { code?: string };
        err.code = "SHUTTING_DOWN";
        throw err;
      }
      const existingThread = this.journal.getThread(threadId);
      if (!existingThread) {
        const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
        err.code = "THREAD_NOT_FOUND";
        throw err;
      }
      const targetEngine = this.engines.get(targetEngineId);
      if (!targetEngine) {
        const err = new Error(`Unknown ACP engine: ${targetEngineId}`) as Error & { code?: string };
        err.code = "UNKNOWN_ENGINE";
        throw err;
      }
      if (existingThread.activeEngineId === targetEngineId) {
        const err = new Error(`Thread is already using engine: ${targetEngineId}`) as Error & { code?: string };
        err.code = "SAME_ENGINE";
        throw err;
      }

      // Wait for any concurrent rehydration to settle before inspecting live runtime state
      const inflightEnsure = this.ensuringRuntimes.get(threadId);
      if (inflightEnsure) {
        await inflightEnsure.catch(() => {});
      }

      const oldRuntime = this.runtimes.get(threadId);
      if (oldRuntime?.inFlightTurn) {
        const err = new Error("Cannot switch engine while a turn is in progress") as Error & { code?: string };
        err.code = "TURN_IN_PROGRESS";
        throw err;
      }

      const previousEngineId = existingThread.activeEngineId;
      const hostCwd = path.resolve(toHostOsPath(existingThread.cwd));
      if (!fs.existsSync(hostCwd) || !fs.statSync(hostCwd).isDirectory()) {
        throw new Error(`Workspace directory no longer exists: ${existingThread.cwd}`);
      }

      const includeHandoff = options.includeHandoffContext !== false;
      const builtHandoff = includeHandoff
        ? await buildHandoffContext({
            thread: existingThread,
            segments: this.journal.getSegments(threadId),
            events: this.journal.readRecentEvents(threadId),
            previousEngineId,
            targetEngineId,
            cwdHost: hostCwd,
            handoffNote: options.handoffNote,
          })
        : null;

      // Spawn & initialize target engine FIRST so spawn failures leave the current engine intact!
      let switchedRuntime: ThreadRuntime | null = null;
      const {
        acp: newAcp,
        engineSessionId,
        config: newConfig,
        earlyList,
        onEarlyNotif,
      } = await this.startNewAcpSession({
        engineId: targetEngineId,
        engineConfig: targetEngine,
        hostCwd,
        requestedModelId: options.modelId,
        getRuntime: () => switchedRuntime,
        missingSessionIdError: `ACP session/new for ${targetEngineId} did not return a sessionId`,
        shutdownCodeOnModelApply: true,
      });

      const currentRuntime = this.runtimes.get(threadId);
      if (currentRuntime?.inFlightTurn) {
        newAcp.off("notification", onEarlyNotif);
        this.startingClients.delete(newAcp);
        await newAcp.close();
        const err = new Error("Cannot switch engine while a turn is in progress") as Error & { code?: string };
        err.code = "TURN_IN_PROGRESS";
        throw err;
      }
      if (this.deletingThreads.has(threadId) || !this.journal.getThread(threadId)) {
        newAcp.off("notification", onEarlyNotif);
        this.startingClients.delete(newAcp);
        await newAcp.close();
        const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
        err.code = "THREAD_NOT_FOUND";
        throw err;
      }

      // Now commit switch atomically: detach & close old runtime FIRST, then re-verify shutdown
      const runtimeToDetach = currentRuntime ?? oldRuntime;
      if (runtimeToDetach) {
        this.runtimes.delete(threadId);
        this.detachRuntime(runtimeToDetach);
        this.startingClients.add(runtimeToDetach.client);
        try {
          await runtimeToDetach.client.close();
        } finally {
          this.startingClients.delete(runtimeToDetach.client);
        }
      }

      if (this.shuttingDown) {
        newAcp.off("notification", onEarlyNotif);
        this.startingClients.delete(newAcp);
        await newAcp.close();
        const err = new Error("Daemon is shutting down") as Error & { code?: string };
        err.code = "SHUTTING_DOWN";
        throw err;
      }

      const segmentId = `seg_${crypto.randomBytes(6).toString("hex")}`;
      const newSegment: EngineSegment = {
        segmentId,
        engineId: targetEngineId,
        engineSessionId,
        cwd: existingThread.cwd,
        startedAt: Date.now(),
        handoffFromEngineId: previousEngineId,
        ...(newConfig.currentModelId ? { modelId: newConfig.currentModelId } : {}),
        ...(newConfig.currentModeId ? { modeId: newConfig.currentModeId } : {}),
      };

      this.journal.addSegment(threadId, newSegment);
      this.journal.updateConfig(threadId, newConfig);
      this.journal.setPendingHandoffContext(threadId, builtHandoff?.contextText);

      const newRuntime: ThreadRuntime = {
        threadId,
        segmentId,
        engineId: targetEngineId,
        engineSessionId,
        client: newAcp,
        inFlightTurn: false,
        pendingPermissions: new Map(),
        config: newConfig,
      };
      switchedRuntime = newRuntime;
      this.startingClients.delete(newAcp);
      this.runtimes.set(threadId, newRuntime);
      newAcp.off("notification", onEarlyNotif);
      this.attachAcpHandlers(newRuntime);

      this.appendAndBroadcast(threadId, segmentId, "segment_started", {
        engineId: targetEngineId,
        previousEngineId,
        engineSessionId,
        cwd: existingThread.cwd,
        handoff: true,
        handoffContextIncluded: builtHandoff !== null,
        ...(builtHandoff ? { handoffPreview: builtHandoff.preview } : {}),
        ...(newConfig.currentModelId ? { modelId: newConfig.currentModelId } : {}),
        ...(newConfig.currentModeId ? { modeId: newConfig.currentModeId } : {}),
      });

      this.appendAndBroadcast(threadId, segmentId, "config_update", {
        ...newRuntime.config,
      });

      for (const notif of earlyList) {
        const su = (notif.params?.update as Record<string, unknown> | undefined)?.sessionUpdate;
        if (su === "config_option_update" || su === "current_mode_update") continue;
        this.dispatchNotification(newRuntime, notif);
      }

      const updatedThread = this.journal.updateThread(threadId, { status: "idle" });
      this.broadcastThreadUpdated(updatedThread);

      return {
        thread: updatedThread,
        segment: newSegment,
        config: structuredClone(newRuntime.config),
      };
    });
  }

  async setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    return this.runSerializedConfig(threadId, async () => {
      const runtime = await this.ensureRuntime(threadId);
      await runtime.client.setMode(runtime.engineSessionId, modeId);
      runtime.config.currentModeId = modeId;
      for (const opt of runtime.config.configOptions) {
        if (opt.id === "mode" || opt.category === "mode") {
          opt.currentValue = modeId;
        }
      }
      this.journal.updateActiveSegment(threadId, runtime.segmentId, { modeId });
      this.journal.updateConfig(threadId, runtime.config);
      this.appendAndBroadcast(threadId, runtime.segmentId, "config_update", { ...runtime.config });
      return structuredClone(runtime.config);
    });
  }

  async setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot> {
    return this.runSerializedConfig(threadId, async () => {
      const runtime = await this.ensureRuntime(threadId);
      const res = await runtime.client.setConfigOption(runtime.engineSessionId, configId, value);
      if (Array.isArray(res.configOptions)) {
        runtime.config.configOptions = mergeConfigOptions(
          runtime.config.configOptions,
          parseConfigOptions(res.configOptions),
        );
      } else {
        for (const opt of runtime.config.configOptions) {
          if (opt.id === configId) opt.currentValue = value;
        }
      }
      const matchedOpt = runtime.config.configOptions.find((o) => o.id === configId);
      const isModelOpt = configId === "model" || matchedOpt?.category === "model";
      const isModeOpt = configId === "mode" || matchedOpt?.category === "mode";
      if (isModelOpt) {
        runtime.config.currentModelId = matchedOpt?.currentValue || value;
        this.journal.updateActiveSegment(threadId, runtime.segmentId, { modelId: runtime.config.currentModelId });
        this.engineCatalog.recordEngineCatalog(runtime.engineId, runtime.config, undefined, {
          explicitLastModelId: runtime.config.currentModelId,
        });
      } else if (isModeOpt) {
        runtime.config.currentModeId = matchedOpt?.currentValue || value;
        this.journal.updateActiveSegment(threadId, runtime.segmentId, { modeId: runtime.config.currentModeId });
      } else {
        this.engineCatalog.recordEngineCatalog(runtime.engineId, runtime.config);
      }
      this.journal.updateConfig(threadId, runtime.config);
      this.appendAndBroadcast(threadId, runtime.segmentId, "config_update", { ...runtime.config });
      return structuredClone(runtime.config);
    });
  }

  async shutdown(): Promise<void> {
    this.shuttingDown = true;
    const closes: Promise<void>[] = [];
    for (const runtime of this.runtimes.values()) {
      if (runtime.cancelGraceTimer) {
        clearTimeout(runtime.cancelGraceTimer);
        runtime.cancelGraceTimer = undefined;
      }
      this.cancelAllPendingPermissions(runtime);
      closes.push(runtime.client.close());
    }
    for (const starting of this.startingClients) {
      closes.push(starting.close());
    }
    this.startingClients.clear();
    await Promise.allSettled(closes);
    for (const thread of this.journal.listThreads()) {
      if (thread.status === "running" || thread.status === "waiting_permission") {
        this.journal.updateThread(thread.threadId, { status: "idle" });
      }
    }
    this.runtimes.clear();
    this.journal.close();
    this.journal.flush();
  }

  // -------------------------------------------------------------------------
  // ACP Notification & Permission Translation
  // -------------------------------------------------------------------------

  private detachRuntime(runtime: ThreadRuntime, silent = false): void {
    runtime.detached = true;
    if (runtime.cancelGraceTimer) {
      clearTimeout(runtime.cancelGraceTimer);
      runtime.cancelGraceTimer = undefined;
    }
    this.cancelAllPendingPermissions(runtime, silent);
    runtime.client.removeAllListeners("notification");
    runtime.client.setPermissionHandler(async () => ({ outcome: "cancelled" }));
    runtime.client.setFsHandlers({ readTextFile: null, writeTextFile: null });
  }

  private attachAcpHandlers(runtime: ThreadRuntime): void {
    runtime.client.setPermissionHandler((params) => {
      if (runtime.detached || this.shuttingDown) {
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

        const timer = this.armPermissionTimeout(runtime, requestId);
        runtime.pendingPermissions.set(requestId, { info, resolve, timer });
        const waitingThread = this.journal.updateThread(runtime.threadId, { status: "waiting_permission" });
        this.broadcastThreadUpdated(waitingThread);
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_request", {
          ...info,
        });
      });
    });

    runtime.client.on("notification", (notif: JsonRpcNotification) => {
      if (runtime.detached || this.shuttingDown) return;
      this.dispatchNotification(runtime, notif);
    });

    runtime.client.on("exit", () => {
      if (runtime.cancelGraceTimer) {
        clearTimeout(runtime.cancelGraceTimer);
        runtime.cancelGraceTimer = undefined;
      }
      this.cancelAllPendingPermissions(runtime);
      if (this.runtimes.get(runtime.threadId) === runtime) {
        this.runtimes.delete(runtime.threadId);
      }
    });
  }

  private dispatchNotification(runtime: ThreadRuntime, notif: JsonRpcNotification): void {
    if (notif.method !== "session/update") return;
    const update = notif.params?.update;
    if (!update || typeof update !== "object") return;
    this.handleAcpSessionUpdate(runtime, update as Record<string, unknown>);
  }

  private handleAcpSessionUpdate(runtime: ThreadRuntime, update: Record<string, unknown>): void {
    const su = update.sessionUpdate;
    if (typeof su !== "string") return;

    switch (su) {
      case "agent_thought_chunk": {
        const text = extractChunkText(update.content);
        if (text) {
          for (const piece of splitTextByUtf8Bytes(text, MAX_LIVE_CHUNK_UTF8_BYTES)) {
            this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "thought_chunk", { text: piece });
          }
        }
        break;
      }
      case "agent_message_chunk": {
        const text = extractChunkText(update.content);
        if (text) {
          for (const piece of splitTextByUtf8Bytes(text, MAX_LIVE_CHUNK_UTF8_BYTES)) {
            this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "message_chunk", { text: piece });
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
        this.appendAndBroadcast(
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
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "usage_update", {
          ...(used !== undefined ? { used } : {}),
          ...(size !== undefined ? { size } : {}),
        });
        break;
      }
      case "available_commands_update": {
        const rawCmds = Array.isArray(update.availableCommands) ? update.availableCommands : [];
        const commands: SlashCommandInfo[] = rawCmds
          .filter(
            (c): c is Record<string, unknown> => typeof c === "object" && c !== null && typeof c.name === "string",
          )
          .map((c) => ({
            name: String(c.name),
            ...(typeof c.description === "string" ? { description: c.description } : {}),
          }));
        runtime.config.availableCommands = commands;
        this.journal.updateConfig(runtime.threadId, runtime.config);
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "commands_update", { commands });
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
          if (this.journal.isUserRenamed(runtime.threadId)) {
            break;
          }
          const segments = this.journal.getSegments(runtime.threadId);
          const currentThread = this.journal.getThread(runtime.threadId);
          const defaultLeaf = currentThread ? pathLeaf(currentThread.cwd) : "";
          const hasEstablishedTitle = Boolean(currentThread?.title) && currentThread!.title !== defaultLeaf;
          if (segments.length > 1 && hasEstablishedTitle) {
            break;
          }
          const updated = this.journal.updateThread(runtime.threadId, { title });
          this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "session_info", { title });
          this.broadcastThreadUpdated(updated);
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
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, isFirst ? "tool_call" : "tool_call_update", {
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
          this.journal.updateConfig(runtime.threadId, runtime.config);
          this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "config_update", { ...runtime.config });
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
          this.journal.updateConfig(runtime.threadId, runtime.config);
          this.engineCatalog.recordEngineCatalog(runtime.engineId, runtime.config);
          this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "config_update", { ...runtime.config });
        }
        break;
      }
      default:
        break;
    }
  }

  private cancelAllPendingPermissions(runtime: ThreadRuntime, silent = false): void {
    for (const [requestId, entry] of runtime.pendingPermissions.entries()) {
      if (entry.timer) {
        clearTimeout(entry.timer);
        entry.timer = undefined;
      }
      runtime.pendingPermissions.delete(requestId);
      entry.resolve({ outcome: "cancelled" });
      if (!silent && this.journal.getThread(runtime.threadId)) {
        this.appendAndBroadcast(runtime.threadId, runtime.segmentId, "permission_resolved", {
          requestId,
          outcome: "cancelled",
        });
      }
    }
  }

  private appendAndBroadcast(
    threadId: string,
    segmentId: string,
    kind: ThreadEventKind,
    payload: Record<string, unknown>,
  ): EventRecord {
    const event = this.journal.appendEvent(threadId, segmentId, kind, payload);
    const subs = this.subscribers.get(threadId);
    if (subs) {
      const msg: DaemonMessage = { type: "event", event };
      for (const sub of subs) {
        sub.send(msg);
      }
    }
    return event;
  }

  private broadcastThreadUpdated(thread: ThreadSummary): void {
    const msg: DaemonMessage = { type: "thread_updated", thread };
    for (const sub of this.allSubscribers) {
      sub.send(msg);
    }
  }

  private broadcastThreadDeleted(threadId: string): void {
    const msg: DaemonMessage = { type: "thread_deleted", threadId };
    for (const sub of this.allSubscribers) {
      sub.send(msg);
    }
  }

  private broadcastEnginesUpdated(): void {
    const { engines, defaultEngineId } = this.listEngines();
    const msg: DaemonMessage = { type: "engines_updated", engines, defaultEngineId };
    for (const sub of this.allSubscribers) {
      sub.send(msg);
    }
  }
}
