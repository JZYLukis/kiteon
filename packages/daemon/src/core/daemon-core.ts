import {
  BackendCapabilitiesSnapshot,
  DaemonMessage,
  EngineDescriptor,
  EngineSegment,
  EventRecord,
  PromptAttachmentSummary,
  PromptImageAttachment,
  SessionConfigSnapshot,
  ThreadEventKind,
  ThreadHistoryPage,
  ThreadSummary,
  UsageReportSnapshot,
} from "@kiteon/protocol";
import { AcpClient, AcpEngineConfig } from "../acp/acp-client.js";
import { EventJournal, IdentityAndTrustStore } from "../store/event-journal.js";
import { ClientSubscriber, KiteonSessionBackend, PermissionReplyExtra, ThreadSyncBatchMessage } from "./backend.js";
import { cancelAllPendingPermissions, detachRuntime, ThreadRuntime } from "./daemon-acp-bridge.js";
import {
  boundSyncBatchEvents,
  MAX_SYNC_BATCH_JSON_BYTES,
  mergeConfigOptions,
  parseConfigOptions,
} from "./daemon-acp-parsers.js";
import {
  buildAcpBackendCapabilities,
  DaemonEngineCatalogController,
  DEFAULT_AGY_ENGINE,
} from "./daemon-engine-catalog.js";
import {
  createThreadSession,
  DaemonSessionLifecycleHost,
  rehydrateThreadRuntime,
  switchThreadEngine,
} from "./daemon-session-lifecycle.js";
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
  private readonly lifecycleHost: DaemonSessionLifecycleHost;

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
      startingClients: this.startingClients,
      isShuttingDown: () => this.shuttingDown,
      broadcastEnginesUpdated: () => this.broadcastEnginesUpdated(),
    });

    this.lifecycleHost = {
      dataDir: this.dataDir,
      journal: this.journal,
      runtimes: this.runtimes,
      pendingPermissionTimeoutMs: this.pendingPermissionTimeoutMs,
      isShuttingDown: () => this.shuttingDown,
      appendAndBroadcast: (threadId, segmentId, kind, payload) =>
        this.appendAndBroadcast(threadId, segmentId, kind, payload),
      broadcastThreadUpdated: (thread) => this.broadcastThreadUpdated(thread),
      recordEngineCatalog: (engineId, config) => this.engineCatalog.recordEngineCatalog(engineId, config),
      engines: this.engines,
      defaultEngineId: this.defaultEngineId,
      ensuringRuntimes: this.ensuringRuntimes,
      startingClients: this.startingClients,
      deletingThreads: this.deletingThreads,
      engineCatalog: this.engineCatalog,
    };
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
  // Threads, Auto-Recovery Runtime, Subscriptions & Monotonic Seq Broadcast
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
    return createThreadSession(this.lifecycleHost, cwdInput, engineId, title, modelId, workspaceId);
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
          detachRuntime(this.lifecycleHost, runtime, true);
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

    const promise = rehydrateThreadRuntime(this.lifecycleHost, threadId).finally(() => {
      this.ensuringRuntimes.delete(threadId);
    });
    this.ensuringRuntimes.set(threadId, promise);
    return promise;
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
              cancelAllPendingPermissions(this.lifecycleHost, runtime, true);
              return;
            }
            cancelAllPendingPermissions(this.lifecycleHost, runtime);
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
              cancelAllPendingPermissions(this.lifecycleHost, runtime, true);
              return;
            }
            cancelAllPendingPermissions(this.lifecycleHost, runtime);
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
    cancelAllPendingPermissions(this.lifecycleHost, runtime);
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
        detachRuntime(this.lifecycleHost, runtime);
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
    return this.runSerializedConfig(threadId, () =>
      switchThreadEngine(this.lifecycleHost, threadId, targetEngineId, options),
    );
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
      cancelAllPendingPermissions(this.lifecycleHost, runtime);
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
