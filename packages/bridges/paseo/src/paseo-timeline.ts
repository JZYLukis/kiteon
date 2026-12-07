import { ClientSubscriber, createDaemonError, ThreadSyncBatchMessage } from "@kiteon/daemon";
import { DaemonMessage, EventRecord, SessionConfigSnapshot, SlashCommandInfo, ThreadSummary } from "@kiteon/protocol";
import {
  AppendEventFn,
  HydratedProviderSubagentsData,
  MAX_BUFFERED_STREAM_EVENTS,
  MAX_SEEN_SOURCE_KEYS,
  PaseoDaemonClientLike,
  PaseoSubscriptionHandle,
  PaseoTimelineCursor,
  RECONNECT_RESYNC_TIMELINE_ENTRIES,
  releaseSubscriptionHandle,
  ThreadBridgeState,
} from "./paseo-bridge-types.js";
import { buildSyncBatchMessage, maybeRestoreThreadSnapshotFromDisk, scheduleSnapshotPersist } from "./paseo-history.js";
import {
  clearAllPendingPermissionsAsResolved,
  PaseoPermissionHooks,
  recordPendingPermission,
  resolvePendingPermissionFromHost,
} from "./paseo-permissions.js";
import {
  applyHydratedProviderSubagents,
  fetchProviderSubagentsData,
  handleProviderSubagentUpdate,
  hydrateProviderSubagents,
} from "./paseo-subagents.js";
import { TimelineSnapshotStore } from "./timeline-snapshot-store.js";
import {
  clipStringBounded,
  mapPaseoTimelineItemToEvent,
  parseIsoTimestampMs,
  PaseoAgentSnapshotLike,
  PaseoPermissionRequestLike,
  PaseoTimelineItemLike,
} from "./translator.js";

export interface PaseoTimelineHost {
  readonly bridgeInstanceId: string;
  readonly client: PaseoDaemonClientLike;
  readonly threads: Map<string, ThreadBridgeState>;
  readonly threadSubscribers: Map<string, Set<ClientSubscriber>>;
  readonly snapshotStore: TimelineSnapshotStore | null;
  readonly maxInitialTimelineEntries: number;
  readonly resubscribeRetryMs: number;
  readonly enrichmentGraceMs: number;
  readonly staleSnapshotGraceMs: number;
  readonly warmUnsubscribeTtlMs: number;
  readonly maxWarmUnsubscribedThreads: number;
  isShuttingDown(): boolean;
  assertReady(): void;
  setCommandsSupported(supported: boolean): void;
  bumpAgentMutationEpoch(): void;
  summaryFor(state: ThreadBridgeState): ThreadSummary;
  buildConfigForState(state: ThreadBridgeState): SessionConfigSnapshot;
  ensureThreadState(threadId: string): Promise<ThreadBridgeState>;
  upsertAgentState(agent: PaseoAgentSnapshotLike, broadcast: boolean, emitHydratedEvents?: boolean): ThreadBridgeState;
  broadcastAll(msg: DaemonMessage): void;
  broadcastThread(threadId: string, msg: DaemonMessage): void;
  appendEvent: AppendEventFn;
  permissionHooks: PaseoPermissionHooks;
}

/**
 * Coordinates per-thread timeline subscriptions, warm-unsubscribed keepalive
 * eviction, disk snapshot fallback, initial hydration, reconnect resync, and
 * live `agent_stream` translation.
 */
export class PaseoTimelineController {
  private readonly host: PaseoTimelineHost;
  private readonly warmUnsubscribedOrder = new Set<string>();

  constructor(host: PaseoTimelineHost) {
    this.host = host;
  }

  private buildSyncBatch(
    state: ThreadBridgeState,
    afterSeq: number,
    clientSyncEpoch?: string,
    forceFullReset = false,
  ): ThreadSyncBatchMessage {
    return buildSyncBatchMessage({
      state,
      afterSeq,
      bridgeInstanceId: this.host.bridgeInstanceId,
      summary: this.host.summaryFor(state),
      config: this.host.buildConfigForState(state),
      clientSyncEpoch,
      forceFullReset,
    });
  }

  private scheduleSnapshotPersist(state: ThreadBridgeState): void {
    scheduleSnapshotPersist(state, this.host.snapshotStore, this.host.isShuttingDown());
  }

  async subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
    clientSyncEpoch?: string,
  ): Promise<ThreadSyncBatchMessage> {
    this.host.assertReady();
    const state = await this.host.ensureThreadState(threadId);

    // Register subscriber and attach upstream Paseo timeline stream BEFORE
    // hydrating history so live events emitted during hydration are buffered without gaps.
    // Mark `sub` as pending its initial sync_batch so concurrent background hydration
    // broadcasts can never arrive ahead of this caller's subscribeThread response.
    this.clearWarmUnsubscribed(threadId);
    let set = this.host.threadSubscribers.get(threadId);
    if (!set) {
      set = new Set();
      this.host.threadSubscribers.set(threadId, set);
    }
    set.add(sub);
    state.pendingSyncBatchSubscribers.add(sub);

    try {
      for (let attempt = 0; attempt < 2; attempt += 1) {
        this.ensureTimelineSubscription(state);
        if (!state.hydrated) {
          await maybeRestoreThreadSnapshotFromDisk({
            state,
            snapshotStore: this.host.snapshotStore,
            isStillOwned: () => this.host.threads.get(threadId) === state,
            isShuttingDown: () => this.host.isShuttingDown(),
          });
          if (this.host.isShuttingDown()) {
            throw createDaemonError("SHUTTING_DOWN", "Paseo bridge is shutting down");
          }
          if (this.host.threads.get(threadId) !== state) {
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
              !this.host.isShuttingDown() &&
              this.host.threads.get(threadId) === state &&
              state.hydrationGeneration === gen
            ) {
              this.handleTimelineSubscriptionError(state, /* preserveStaleRetry = */ true);
            }
          });

          if (this.host.staleSnapshotGraceMs === 0) {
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
                graceTimer = setTimeout(() => resolve({ kind: "timeout" }), this.host.staleSnapshotGraceMs);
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

        if (this.host.isShuttingDown()) {
          throw createDaemonError("SHUTTING_DOWN", "Paseo bridge is shutting down");
        }
        if (this.host.threads.get(threadId) !== state) {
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

    const batch = this.buildSyncBatch(state, afterSeq, clientSyncEpoch);
    state.pendingSyncBatchSubscribers.delete(sub);
    return batch;
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    const state = this.host.threads.get(threadId);
    state?.pendingSyncBatchSubscribers.delete(sub);
    const set = this.host.threadSubscribers.get(threadId);
    if (!set) return;
    set.delete(sub);
    if (set.size === 0) {
      this.host.threadSubscribers.delete(threadId);
      this.scheduleWarmReleaseOrDetach(threadId);
    }
  }

  private clearWarmUnsubscribed(threadId: string): void {
    this.warmUnsubscribedOrder.delete(threadId);
    const state = this.host.threads.get(threadId);
    if (state?.warmReleaseTimer) {
      clearTimeout(state.warmReleaseTimer);
      state.warmReleaseTimer = undefined;
    }
  }

  scheduleWarmReleaseOrDetach(threadId: string): void {
    const state = this.host.threads.get(threadId);
    if (!state) return;
    if (
      this.host.isShuttingDown() ||
      this.host.warmUnsubscribeTtlMs <= 0 ||
      this.host.maxWarmUnsubscribedThreads <= 0 ||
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
      if (this.host.threads.get(threadId) !== state) return;
      if ((this.host.threadSubscribers.get(threadId)?.size ?? 0) === 0) {
        void this.releaseTimelineSubscription(threadId);
      }
    }, this.host.warmUnsubscribeTtlMs);
    timer.unref?.();
    state.warmReleaseTimer = timer;

    while (this.warmUnsubscribedOrder.size > this.host.maxWarmUnsubscribedThreads) {
      const oldestId = this.warmUnsubscribedOrder.values().next().value;
      if (!oldestId) break;
      this.warmUnsubscribedOrder.delete(oldestId);
      if (oldestId === threadId) continue;
      if ((this.host.threadSubscribers.get(oldestId)?.size ?? 0) === 0) {
        void this.releaseTimelineSubscription(oldestId);
      }
    }
  }

  pushBufferedStreamEvent(state: ThreadBridgeState, msg: { type: string; payload: Record<string, unknown> }): void {
    state.bufferedStreamEvents.push(msg);
    if (state.bufferedStreamEvents.length > MAX_BUFFERED_STREAM_EVENTS) {
      state.bufferedStreamEvents.splice(0, state.bufferedStreamEvents.length - MAX_BUFFERED_STREAM_EVENTS);
    }
  }

  ensureTimelineSubscription(state: ThreadBridgeState): void {
    if (state.resubscribeTimer) {
      clearTimeout(state.resubscribeTimer);
      state.resubscribeTimer = undefined;
    }
    if (state.timelineSub) return;
    const threadId = state.agent.id;
    let handle: PaseoSubscriptionHandle | undefined;
    handle = this.host.client.subscribeAgentTimeline(threadId, (msg) => {
      if (this.host.isShuttingDown() || this.host.threads.get(threadId) !== state || state.timelineSub !== handle) {
        return;
      }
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
    const activeSubs = this.host.threadSubscribers.get(threadId);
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
      this.host.isShuttingDown() ||
      this.host.threads.get(threadId) !== state ||
      (this.host.threadSubscribers.get(threadId)?.size ?? 0) === 0 ||
      state.resubscribeTimer
    ) {
      return;
    }

    const executeResubscribe = () => {
      if (
        this.host.isShuttingDown() ||
        this.host.threads.get(threadId) !== state ||
        (this.host.threadSubscribers.get(threadId)?.size ?? 0) === 0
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
            !this.host.isShuttingDown() &&
            this.host.threads.get(threadId) === state &&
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
        this.host.isShuttingDown() ||
        this.host.threads.get(threadId) !== state ||
        (this.host.threadSubscribers.get(threadId)?.size ?? 0) === 0 ||
        state.resubscribeTimer
      ) {
        return;
      }
      const timer = setTimeout(() => {
        state.resubscribeTimer = undefined;
        if (
          this.host.isShuttingDown() ||
          this.host.threads.get(threadId) !== state ||
          (this.host.threadSubscribers.get(threadId)?.size ?? 0) === 0
        ) {
          return;
        }
        if (state.hydrating) {
          const inFlight = state.hydrating;
          const genAtFire = state.hydrationGeneration;
          void inFlight
            .catch(() => undefined)
            .finally(() => {
              if (
                this.host.isShuttingDown() ||
                this.host.threads.get(threadId) !== state ||
                (this.host.threadSubscribers.get(threadId)?.size ?? 0) === 0 ||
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
      }, this.host.resubscribeRetryMs);
      timer.unref?.();
      state.resubscribeTimer = timer;
    };

    scheduleTimer();
  }

  releaseTimelineSubscription(threadId: string): Promise<void> {
    this.clearWarmUnsubscribed(threadId);
    const state = this.host.threads.get(threadId);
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
    page:
      | {
          epoch?: string;
          startCursor?: PaseoTimelineCursor | null;
          hasOlder?: boolean;
          entries?: Array<{
            item?: PaseoTimelineItemLike;
            timestamp?: string;
            seqStart?: number;
            seqEnd?: number;
          }>;
        }
      | null
      | undefined,
    broadcast: boolean,
    pageLimit = this.host.maxInitialTimelineEntries,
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
        const sEnd =
          typeof entry?.seqEnd === "number"
            ? entry.seqEnd
            : typeof entry?.seqStart === "number"
              ? entry.seqStart
              : undefined;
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
    const validStartCursor =
      page?.startCursor && typeof page.startCursor.epoch === "string" && Number.isSafeInteger(page.startCursor.seq)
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
      const rec = this.host.appendEvent(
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
    while (
      state.bufferedStreamEvents.length > 0 &&
      state.hydrated &&
      !state.isResyncing &&
      !this.host.isShuttingDown()
    ) {
      const batch = state.bufferedStreamEvents.splice(0, state.bufferedStreamEvents.length);
      for (const msg of batch) {
        if (!state.hydrated || state.isResyncing || this.host.isShuttingDown()) break;
        this.handleTimelineMessage(state, msg);
      }
    }
  }

  applyCommandsResult(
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
          c.name !== state.commands[i]?.name || (c.description ?? "") !== (state.commands[i]?.description ?? ""),
      );
    if (!changed) return;
    state.commands = nextCommands;
    if (broadcast) {
      this.host.appendEvent(state, "commands_update", { commands: nextCommands }, Date.now(), true);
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
      !this.host.isShuttingDown() && this.host.threads.get(threadId) === state && state.hydrationGeneration === gen;

    const work = (async () => {
      // Kick off timeline + optional enrichments in parallel so slow listCommands
      // or multi-subagent timeline queries never create a sequential waterfall.
      const agentBox: { settled: boolean; value: { agent: PaseoAgentSnapshotLike } | null } = {
        settled: false,
        value: null,
      };
      const agentPromise = this.host.client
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
        typeof this.host.client.listCommands === "function"
          ? this.host.client
              .listCommands(threadId)
              .then((res) => {
                this.host.setCommandsSupported(true);
                commandsBox.value = res;
                commandsBox.settled = true;
                return res;
              })
              .catch((err) => {
                const msg = err instanceof Error ? err.message : String(err);
                if (/unsupported|not\s+implemented|unknown\s+method|method\s+not\s+found/i.test(msg)) {
                  this.host.setCommandsSupported(false);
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
      const subagentsPromise = fetchProviderSubagentsData(this.host.client, threadId, () => this.host.isShuttingDown())
        .catch(() => null)
        .then((res) => {
          subagentsBox.value = res;
          subagentsBox.settled = true;
          return res;
        });

      // Critical path: await the conversation timeline itself.
      const page = await this.host.client.fetchAgentTimeline(threadId, {
        direction: "tail",
        limit: this.host.maxInitialTimelineEntries,
      });
      if (!isStillValid()) return;

      // Apply timeline first so seenToolCallIds is populated before subagent enrichment.
      const pageResult = this.applyTimelinePage(state, page, false);
      state.hasSnapshotData = state.events.length > 0;
      if (pageResult.fullReset && state.events.length === 0 && this.host.snapshotStore) {
        void this.host.snapshotStore.delete(threadId);
      }

      // If a client already received a stale cached snapshot while Paseo was cold-waking,
      // push the authoritative delta (or fullReset sync_batch on epoch/gap shift) live now.
      if (state.staleSnapshotServed) {
        if (pageResult.fullReset) {
          this.host.broadcastThread(threadId, this.buildSyncBatch(state, 0, undefined, true));
        } else {
          for (const ev of pageResult.appendedEvents) {
            this.host.broadcastThread(threadId, { type: "event", event: ev });
          }
        }
      }

      // Give fast enrichments a brief grace window to ride in the initial sync_batch;
      // slow enrichments complete in the background and stream live updates instead
      // of stalling mobile conversation load. Skip the extra wait when a stale snapshot
      // was already served so buffered live events drain immediately.
      if (!state.staleSnapshotServed && (!agentBox.settled || !commandsBox.settled || !subagentsBox.settled)) {
        if (this.host.enrichmentGraceMs > 0) {
          let graceTimer: ReturnType<typeof setTimeout> | undefined;
          try {
            await Promise.race([
              Promise.all([agentPromise, commandsPromise, subagentsPromise]),
              new Promise<void>((resolve) => {
                graceTimer = setTimeout(resolve, this.host.enrichmentGraceMs);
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
            this.host.upsertAgentState(freshAgent.agent, true);
          } else {
            this.host.upsertAgentState(freshAgent.agent, false, false);
          }
        }
      } else {
        void agentPromise.then((res) => {
          if (!isStillValid() || !state.hydrated || !res?.agent) return;
          if (state.agentSnapshotVersion !== startAgentVersion) return;
          this.host.upsertAgentState(res.agent, true);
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
        applyHydratedProviderSubagents(state, subagentsBox.value, broadcastEnrichments, this.host.appendEvent);
      } else {
        void subagentsPromise.then((data) => {
          if (!isStillValid() || !state.hydrated) return;
          applyHydratedProviderSubagents(state, data, true, this.host.appendEvent);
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
    if (this.host.isShuttingDown()) return;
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
          this.host.client.fetchAgent(threadId).catch(() => null),
          this.host.client
            .fetchAgentTimeline(threadId, {
              direction: "tail",
              limit: RECONNECT_RESYNC_TIMELINE_ENTRIES,
            })
            .catch(() => null),
        ]);
        if (
          this.host.isShuttingDown() ||
          this.host.threads.get(threadId) !== state ||
          state.hydrationGeneration !== gen
        ) {
          return;
        }
        if (freshAgent?.agent) {
          this.host.upsertAgentState(freshAgent.agent, true);
        }
        if (page) {
          const resyncRes = this.applyTimelinePage(state, page, false, RECONNECT_RESYNC_TIMELINE_ENTRIES);
          state.hasSnapshotData = state.events.length > 0;
          if (resyncRes.fullReset) {
            if (state.events.length === 0 && this.host.snapshotStore) {
              void this.host.snapshotStore.delete(threadId);
            }
            this.host.broadcastThread(threadId, this.buildSyncBatch(state, 0, undefined, true));
          } else {
            for (const ev of resyncRes.appendedEvents) {
              this.host.broadcastThread(threadId, { type: "event", event: ev });
            }
          }
          this.scheduleSnapshotPersist(state);
        }
        await hydrateProviderSubagents({
          client: this.host.client,
          state,
          broadcast: true,
          isStillValid: () =>
            !this.host.isShuttingDown() &&
            this.host.threads.get(threadId) === state &&
            state.hydrationGeneration === gen,
          isShuttingDown: () => this.host.isShuttingDown(),
          appendEvent: this.host.appendEvent,
        });
        if (
          this.host.isShuttingDown() ||
          this.host.threads.get(threadId) !== state ||
          state.hydrationGeneration !== gen
        ) {
          return;
        }
        if (!freshAgent?.agent) {
          this.host.broadcastAll({
            type: "thread_updated",
            thread: this.host.summaryFor(state),
          });
        }
      } while (
        state.pendingResync &&
        !this.host.isShuttingDown() &&
        this.host.threads.get(threadId) === state &&
        state.hydrationGeneration === gen
      );
    })()
      .catch(() => undefined)
      .finally(() => {
        if (state.resyncing === task) {
          state.resyncing = undefined;
          state.isResyncing = false;
          if (
            !this.host.isShuttingDown() &&
            this.host.threads.get(threadId) === state &&
            state.hydrationGeneration === gen
          ) {
            this.drainBufferedStreamEvents(state);
          }
        }
      });
    state.resyncing = task;
  }

  private handleTimelineMessage(
    state: ThreadBridgeState,
    msg: { type: string; payload: Record<string, unknown> },
  ): void {
    if (msg.type === "agent.timeline.error") {
      this.handleTimelineSubscriptionError(state);
      return;
    }
    if (msg.type === "agent.timeline.replacement" || msg.type === "agent.timeline.subscription_restored") {
      this.resyncThreadAfterReconnect(state);
      return;
    }

    if (msg.type === "agent.provider_subagents.update") {
      handleProviderSubagentUpdate(state, msg.payload, true, this.host.appendEvent);
      return;
    }

    if (msg.type === "agent_permission_request") {
      const req = (msg.payload.request ?? msg.payload.permission) as PaseoPermissionRequestLike | undefined;
      if (req?.id) {
        const ts = parseIsoTimestampMs(typeof msg.payload.timestamp === "string" ? msg.payload.timestamp : undefined);
        recordPendingPermission(state, req, ts, true, true, this.host.permissionHooks, true);
      }
      return;
    }

    if (msg.type === "agent_permission_resolved") {
      const requestId = typeof msg.payload.requestId === "string" ? msg.payload.requestId : "";
      if (requestId) {
        const ts = parseIsoTimestampMs(typeof msg.payload.timestamp === "string" ? msg.payload.timestamp : undefined);
        const resolution = msg.payload.resolution as { behavior?: string; selectedActionId?: string } | undefined;
        resolvePendingPermissionFromHost(state, requestId, resolution, ts, true, this.host.permissionHooks);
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
        this.host.appendEvent(state, mapped.kind, mapped.payload, ts, true, streamSeq);
        return;
      }
      case "turn_started": {
        state.agent = { ...state.agent, status: "running", updatedAt: new Date(ts).toISOString() };
        state.agentSnapshotVersion += 1;
        this.host.bumpAgentMutationEpoch();
        this.host.broadcastAll({
          type: "thread_updated",
          thread: this.host.summaryFor(state),
        });
        return;
      }
      case "turn_completed":
      case "turn_canceled": {
        const usage = event.usage as PaseoAgentSnapshotLike["lastUsage"] | undefined;
        if (usage && typeof usage === "object") {
          state.agent = { ...state.agent, lastUsage: usage };
          if (typeof usage.contextWindowUsedTokens === "number" || typeof usage.contextWindowMaxTokens === "number") {
            this.host.appendEvent(
              state,
              "usage_update",
              {
                ...(typeof usage.contextWindowUsedTokens === "number" ? { used: usage.contextWindowUsedTokens } : {}),
                ...(typeof usage.contextWindowMaxTokens === "number" ? { size: usage.contextWindowMaxTokens } : {}),
              },
              ts,
              true,
            );
          }
        }
        clearAllPendingPermissionsAsResolved(state);
        state.agent = { ...state.agent, status: "idle", updatedAt: new Date(ts).toISOString() };
        state.agentSnapshotVersion += 1;
        this.host.bumpAgentMutationEpoch();
        this.host.appendEvent(
          state,
          "turn_completed",
          {
            stopReason: event.type === "turn_canceled" ? "cancelled" : "end_turn",
            ...(usage ? { usage } : {}),
          },
          ts,
          true,
        );
        this.host.broadcastAll({
          type: "thread_updated",
          thread: this.host.summaryFor(state),
        });
        return;
      }
      case "turn_failed": {
        const errText =
          typeof event.error === "string" && event.error.trim().length > 0
            ? clipStringBounded(event.error, 4096)
            : "Turn failed";
        clearAllPendingPermissionsAsResolved(state);
        state.agent = { ...state.agent, status: "error", updatedAt: new Date(ts).toISOString() };
        state.agentSnapshotVersion += 1;
        this.host.bumpAgentMutationEpoch();
        this.host.appendEvent(
          state,
          "error",
          { code: typeof event.code === "string" ? event.code : "TURN_FAILED", message: errText },
          ts,
          true,
        );
        this.host.broadcastAll({
          type: "thread_updated",
          thread: this.host.summaryFor(state),
        });
        return;
      }
      case "usage_updated": {
        const usage = event.usage as PaseoAgentSnapshotLike["lastUsage"] | undefined;
        if (!usage || typeof usage !== "object") return;
        state.agent = { ...state.agent, lastUsage: usage };
        state.agentSnapshotVersion += 1;
        this.host.bumpAgentMutationEpoch();
        this.host.appendEvent(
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
        recordPendingPermission(state, req, ts, true, true, this.host.permissionHooks, true);
        return;
      }
      case "permission_resolved": {
        const requestId = typeof event.requestId === "string" ? event.requestId : "";
        if (!requestId) return;
        const resolution = event.resolution as { behavior?: string; selectedActionId?: string } | undefined;
        resolvePendingPermissionFromHost(state, requestId, resolution, ts, true, this.host.permissionHooks);
        return;
      }
      case "mode_changed": {
        const modeId = typeof event.currentModeId === "string" ? event.currentModeId : null;
        const availableModes = Array.isArray(event.availableModes)
          ? (event.availableModes as PaseoAgentSnapshotLike["availableModes"])
          : state.agent.availableModes;
        state.agent = { ...state.agent, currentModeId: modeId, availableModes };
        state.agentSnapshotVersion += 1;
        this.host.bumpAgentMutationEpoch();
        const cfg = this.host.buildConfigForState(state);
        this.host.appendEvent(state, "config_update", { ...cfg }, ts, true);
        return;
      }
      case "model_changed": {
        const runtimeInfo = event.runtimeInfo as PaseoAgentSnapshotLike["runtimeInfo"] | undefined;
        state.agent = {
          ...state.agent,
          ...(runtimeInfo ? { runtimeInfo } : {}),
          ...(runtimeInfo?.model !== undefined ? { model: runtimeInfo.model } : {}),
          ...(runtimeInfo?.thinkingOptionId !== undefined ? { thinkingOptionId: runtimeInfo.thinkingOptionId } : {}),
        };
        state.agentSnapshotVersion += 1;
        this.host.bumpAgentMutationEpoch();
        const cfg = this.host.buildConfigForState(state);
        this.host.appendEvent(state, "config_update", { ...cfg }, ts, true);
        return;
      }
      case "thinking_option_changed": {
        const thinkingOptionId = typeof event.thinkingOptionId === "string" ? event.thinkingOptionId : null;
        state.agent = { ...state.agent, thinkingOptionId };
        state.agentSnapshotVersion += 1;
        this.host.bumpAgentMutationEpoch();
        const cfg = this.host.buildConfigForState(state);
        this.host.appendEvent(state, "config_update", { ...cfg }, ts, true);
        return;
      }
      default:
        return;
    }
  }
}
