import { asRecord, asString, createBridgeError } from "@kiteon/bridge-sdk";
import type {
  ClientSubscriber,
  GetWorkItemOptions,
  ListWorkItemsOptions,
  MarkWorkItemsOpenedOptions,
  ReadWorkItemAttachmentOptions,
  ReplyWorkItemOptions,
} from "@kiteon/daemon";
import type {
  WorkItemAttachmentContent,
  WorkItemDetail,
  WorkItemReplyResult,
  WorkItemsAttentionSnapshot,
  WorkItemsListResult,
  WorkItemStatus,
  WorkItemSummary,
} from "@kiteon/protocol";
import type { OrcaCatalogCache } from "./orca-catalog.js";
import { readOrcaWorkItemAttachment } from "./orca-work-item-attachments.js";
import {
  buildWorkItemCapabilities,
  mapOrcaBotItemDetail,
  mapOrcaBotItemStatus,
  mapOrcaBotItemSummary,
  mapOrcaWorkItemError,
  toIntTimestamp,
} from "./orca-work-item-mapper.js";

export interface OrcaBotRecord {
  id: string;
  name: string;
  folder?: string;
  folderWorkspaceId?: string;
  chatSessionId?: string | null;
}

export interface OrcaWorkItemsDeps {
  catalog: OrcaCatalogCache;
  clients: ReadonlySet<ClientSubscriber>;
  getHostCapabilities: () => readonly string[];
  isUnpaired: () => boolean;
  callRpc: <T = unknown>(method: string, params: Record<string, unknown>, timeoutMs: number) => Promise<T>;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}

export class OrcaWorkItemsManager {
  private readonly deps: OrcaWorkItemsDeps;
  readonly botsById = new Map<string, OrcaBotRecord>();
  readonly botIdByWorkspaceId = new Map<string, string>();
  readonly workspaceIdByBotId = new Map<string, string>();
  private needsYouByBotId = new Map<string, number>();
  private attentionSnapshot: WorkItemsAttentionSnapshot | null = null;
  private syncInFlight: Promise<void> | null = null;

  constructor(deps: OrcaWorkItemsDeps) {
    this.deps = deps;
  }

  clearAll(): void {
    this.botsById.clear();
    this.botIdByWorkspaceId.clear();
    this.workspaceIdByBotId.clear();
    this.needsYouByBotId.clear();
    this.attentionSnapshot = null;
  }

  getAttentionSnapshot(): WorkItemsAttentionSnapshot | null {
    return this.attentionSnapshot;
  }

  private hasWorkItemsHostCapability(): boolean {
    return this.deps.getHostCapabilities().includes("bots.items.v1");
  }

  private matchWorkspaceIdForBot(bot: OrcaBotRecord): string | undefined {
    const { catalog } = this.deps;
    if (bot.folderWorkspaceId) {
      const folderKey = bot.folderWorkspaceId.startsWith("folder:")
        ? bot.folderWorkspaceId
        : `folder:${bot.folderWorkspaceId}`;
      const bareId = bot.folderWorkspaceId.startsWith("folder:")
        ? bot.folderWorkspaceId.slice("folder:".length)
        : bot.folderWorkspaceId;
      if (catalog.worktrees.has(folderKey)) return folderKey;
      if (catalog.folders.has(bareId)) return folderKey;
      if (catalog.worktrees.has(bareId)) return bareId;
    }
    for (const wt of catalog.worktrees.values()) {
      if (wt.botHome && (wt.bot === bot.name || wt.bot === bot.id || wt.displayName === bot.name)) {
        return wt.id;
      }
    }
    for (const folder of catalog.folders.values()) {
      if (folder.botHome && folder.name === bot.name) {
        return `folder:${folder.id}`;
      }
    }
    return bot.folderWorkspaceId
      ? bot.folderWorkspaceId.startsWith("folder:")
        ? bot.folderWorkspaceId
        : `folder:${bot.folderWorkspaceId}`
      : undefined;
  }

  private rebuildAttentionSnapshot(updatedAt = Date.now()): WorkItemsAttentionSnapshot {
    const byWorkspace: Record<string, number> = {};
    const byOwner: Record<string, number> = {};
    let totalNeedsAttention = 0;
    for (const [botId, rawCount] of this.needsYouByBotId.entries()) {
      const count = typeof rawCount === "number" && Number.isFinite(rawCount) && rawCount > 0 ? Math.trunc(rawCount) : 0;
      if (count <= 0) continue;
      byOwner[botId] = count;
      totalNeedsAttention += count;
      const wsId = this.workspaceIdByBotId.get(botId);
      if (wsId) {
        byWorkspace[wsId] = (byWorkspace[wsId] ?? 0) + count;
      }
    }
    const snap: WorkItemsAttentionSnapshot = {
      byWorkspace,
      byOwner,
      totalNeedsAttention,
      updatedAt: toIntTimestamp(updatedAt, Date.now()),
    };
    this.attentionSnapshot = snap;
    return snap;
  }

  private broadcastAttention(
    attention: WorkItemsAttentionSnapshot,
    changedWorkspaceIds?: string[],
    changedItemIds?: string[],
  ): void {
    if (this.deps.clients.size === 0) return;
    const msg = {
      type: "work_items_updated" as const,
      attention,
      ...(changedWorkspaceIds && changedWorkspaceIds.length > 0 ? { changedWorkspaceIds } : {}),
      ...(changedItemIds && changedItemIds.length > 0 ? { changedItemIds } : {}),
    };
    for (const sub of this.deps.clients) sub.send(msg);
  }

  async syncBotsCatalog(): Promise<void> {
    if (this.deps.isUnpaired()) return;
    if (this.syncInFlight) return this.syncInFlight;
    const task = (async () => {
      try {
        const raw = await this.deps.callRpc<unknown>("bots.list", {}, 8_000);
        const rec = asRecord(raw);
        if (!rec || !Array.isArray(rec.bots)) return;

        this.botsById.clear();
        this.botIdByWorkspaceId.clear();
        this.workspaceIdByBotId.clear();
        for (const botRaw of rec.bots) {
          const bRec = asRecord(botRaw);
          const id = asString(bRec?.id);
          const name = asString(bRec?.name);
          if (!bRec || !id || !name) continue;
          const bot: OrcaBotRecord = {
            id,
            name,
            ...(asString(bRec.folder) ? { folder: asString(bRec.folder) } : {}),
            ...(asString(bRec.folderWorkspaceId) ? { folderWorkspaceId: asString(bRec.folderWorkspaceId) } : {}),
            ...(bRec.chatSessionId === null || typeof bRec.chatSessionId === "string"
              ? { chatSessionId: bRec.chatSessionId }
              : {}),
          };
          this.botsById.set(id, bot);
          const wsId = this.matchWorkspaceIdForBot(bot);
          if (wsId) {
            this.workspaceIdByBotId.set(id, wsId);
            this.botIdByWorkspaceId.set(wsId, id);
            if (bot.folderWorkspaceId && bot.folderWorkspaceId !== wsId) {
              this.botIdByWorkspaceId.set(bot.folderWorkspaceId, id);
            }
          }
        }
        const needsYouRec = asRecord(rec.needsYou);
        if (needsYouRec) {
          this.needsYouByBotId.clear();
          for (const [botId, count] of Object.entries(needsYouRec)) {
            if (typeof count === "number" && Number.isFinite(count) && count >= 0) {
              this.needsYouByBotId.set(botId, Math.trunc(count));
            }
          }
        }
        if (this.hasWorkItemsHostCapability() || this.needsYouByBotId.size > 0) {
          const snap = this.rebuildAttentionSnapshot(toIntTimestamp(rec.needsYouAt, Date.now()));
          this.broadcastAttention(snap);
        }
      } catch (err) {
        this.deps.onLog?.("warn", `Orca bots.list sync skipped: ${err instanceof Error ? err.message : String(err)}`);
      }
    })().finally(() => {
      if (this.syncInFlight === task) this.syncInFlight = null;
    });
    this.syncInFlight = task;
    return task;
  }

  private resolveBotId(params: { ownerId?: string; workspaceId?: string; threadId?: string }): string | undefined {
    const lookupWorkspace = (rawWs: string): string | undefined => {
      const noIdPrefix = rawWs.startsWith("id:") ? rawWs.slice(3) : rawWs;
      const direct = this.botIdByWorkspaceId.get(noIdPrefix);
      if (direct) return direct;
      if (noIdPrefix.startsWith("folder:")) {
        return this.botIdByWorkspaceId.get(noIdPrefix.slice("folder:".length));
      }
      return this.botIdByWorkspaceId.get(`folder:${noIdPrefix}`);
    };
    if (params.ownerId) return params.ownerId;
    if (params.workspaceId) {
      const found = lookupWorkspace(params.workspaceId);
      if (found) return found;
    }
    if (params.threadId) {
      const tabRef = this.deps.catalog.tabRefBySessionId.get(params.threadId);
      if (tabRef?.worktree) {
        const byWt = lookupWorkspace(tabRef.worktree);
        if (byWt) return byWt;
      }
      for (const bot of this.botsById.values()) {
        if (bot.chatSessionId === params.threadId) return bot.id;
      }
    }
    return undefined;
  }

  private resolveOriginThreadId(botId: string, chatId?: string): string | undefined {
    if (chatId && this.deps.catalog.tabRefBySessionId.has(chatId)) return chatId;
    const bot = this.botsById.get(botId);
    if (bot?.chatSessionId) return bot.chatSessionId;
    return undefined;
  }

  private resolveThreadIdByDispatch(dispatchRef: string): string | undefined {
    if (this.deps.catalog.tabRefBySessionId.has(dispatchRef) || this.deps.catalog.statusBySessionId.has(dispatchRef)) {
      return dispatchRef;
    }
    return undefined;
  }

  async listWorkItems(options: ListWorkItemsOptions): Promise<WorkItemsListResult> {
    if (this.deps.isUnpaired() || !this.hasWorkItemsHostCapability()) {
      return { supported: false, items: [], counts: {} };
    }
    const isGlobal = !options.ownerId && !options.workspaceId && !options.threadId;
    if (isGlobal) {
      if (this.botsById.size === 0) await this.syncBotsCatalog();
      const items: WorkItemSummary[] = [];
      const counts: Partial<Record<WorkItemStatus, number>> = {};
      await Promise.all(
        Array.from(this.botsById.keys()).map(async (botId) => {
          try {
            const sub = await this.listWorkItems({
              ownerId: botId,
              ...(options.needsAttentionOnly !== undefined ? { needsAttentionOnly: options.needsAttentionOnly } : {}),
              ...(options.closedCursor !== undefined ? { closedCursor: options.closedCursor } : {}),
              ...(options.closedOnly !== undefined ? { closedOnly: options.closedOnly } : {}),
            });
            items.push(...sub.items);
            for (const [k, v] of Object.entries(sub.counts)) {
              if (typeof v === "number" && v > 0) {
                const st = k as WorkItemStatus;
                counts[st] = (counts[st] ?? 0) + v;
              }
            }
          } catch {
            // Isolate per-bot list errors during global fan-out
          }
        }),
      );
      items.sort((a, b) => b.lastActivityAt - a.lastActivityAt);
      return {
        supported: true,
        items,
        counts,
        capabilities: buildWorkItemCapabilities(this.deps.getHostCapabilities()),
      };
    }
    let botId = this.resolveBotId(options);
    if (!botId && this.botsById.size === 0) {
      await this.syncBotsCatalog();
      botId = this.resolveBotId(options);
    }
    if (!botId) {
      return { supported: true, items: [], counts: {} };
    }
    const rpcParams: Record<string, unknown> = {
      botId,
      summary: true,
      ...(options.needsAttentionOnly === true ? { needsYouOnly: true } : {}),
      ...(options.closedCursor ? { closedCursor: options.closedCursor } : {}),
      ...(options.closedOnly === true ? { closedOnly: true } : {}),
    };
    const raw = await this.deps.callRpc<unknown>("bots.items.owner.list", rpcParams, 10_000);
    const rec = asRecord(raw) ?? {};
    const items: WorkItemSummary[] = [];
    for (const itemRaw of Array.isArray(rec.items) ? rec.items : []) {
      const mapped = mapOrcaBotItemSummary(itemRaw, {
        resolveWorkspaceId: (id) => this.workspaceIdByBotId.get(id),
        resolveOriginThreadId: (id, chatId) => this.resolveOriginThreadId(id, chatId),
      });
      if (mapped) items.push(mapped);
    }
    const counts: Partial<Record<WorkItemStatus, number>> = {};
    const rawCounts = asRecord(rec.counts);
    if (rawCounts) {
      for (const [k, v] of Object.entries(rawCounts)) {
        if (typeof v === "number" && Number.isFinite(v) && v >= 0) {
          const status = mapOrcaBotItemStatus(k);
          counts[status] = (counts[status] ?? 0) + Math.trunc(v);
        }
      }
    }
    const seenEventId = asString(rec.seenEventId);
    const nextClosedCursor = asString(rec.nextClosedCursor);
    return {
      supported: true,
      items,
      counts,
      ...(seenEventId ? { seenEventId } : {}),
      ...(nextClosedCursor ? { nextClosedCursor } : {}),
      capabilities: buildWorkItemCapabilities(this.deps.getHostCapabilities()),
    };
  }

  async getWorkItem(options: GetWorkItemOptions): Promise<WorkItemDetail> {
    if (!this.hasWorkItemsHostCapability()) {
      throw createBridgeError("UNSUPPORTED_BY_BACKEND", "Work items are not supported by this Orca host");
    }
    if (this.botsById.size === 0) {
      await this.syncBotsCatalog();
    }
    // Omit botId so globally unique item:<N>/uid links work across bots without not_owner.
    const rpcParams: Record<string, unknown> = {
      item: options.itemRef,
      newest: true,
      ...(options.beforeCursor ? { before: options.beforeCursor } : {}),
    };
    const raw = await this.deps.callRpc<unknown>("bots.items.owner.show", rpcParams, 10_000);
    const rec = asRecord(raw);
    const detail = mapOrcaBotItemDetail(rec?.item, Array.isArray(rec?.events) ? rec.events : [], {
      hostCapabilities: this.deps.getHostCapabilities(),
      earlierCursor: asString(rec?.earlierCursor),
      resolveWorkspaceId: (id) => this.workspaceIdByBotId.get(id),
      resolveOriginThreadId: (id, chatId) => this.resolveOriginThreadId(id, chatId),
      resolveThreadId: (ref) => this.resolveThreadIdByDispatch(ref),
    });
    if (!detail) {
      throw createBridgeError("INVALID_RESPONSE", "Malformed response from bots.items.owner.show");
    }
    return detail;
  }

  async replyWorkItem(options: ReplyWorkItemOptions): Promise<WorkItemReplyResult> {
    if (!this.hasWorkItemsHostCapability()) {
      throw createBridgeError("UNSUPPORTED_BY_BACKEND", "Work items are not supported by this Orca host");
    }
    const hostCaps = this.deps.getHostCapabilities();
    // Omit botId so replies to cross-bot item links do not fail with not_owner.
    const payload: Record<string, unknown> = {
      item: options.itemId,
      text: options.text,
    };
    if (options.promptId && hostCaps.includes("bots.item-comment-question-id.v1")) {
      payload.questionId = options.promptId;
    }
    if (options.clientRequestId && hostCaps.includes("bots.item-comment-request-id.v1")) {
      payload.requestId = options.clientRequestId;
    }
    if (options.plainComment === true && !options.promptId && hostCaps.includes("bots.item-comment-plain.v1")) {
      payload.plain = true;
    }
    if (
      options.skippedIndices &&
      options.skippedIndices.length > 0 &&
      options.promptId &&
      hostCaps.includes("bots.item-comment-skipped.v1")
    ) {
      payload.skipped = options.skippedIndices;
    }
    let rawRes: unknown;
    try {
      rawRes = await this.deps.callRpc<unknown>("bots.items.owner.comment", payload, 15_000);
    } catch (err) {
      throw mapOrcaWorkItemError(err);
    }
    const eventId = asString(asRecord(rawRes)?.eventId);
    let detail: WorkItemDetail | undefined;
    try {
      detail = await this.getWorkItem({
        itemRef: options.itemId,
        ...(options.workspaceId ? { workspaceId: options.workspaceId } : {}),
        ...(options.threadId ? { threadId: options.threadId } : {}),
      });
    } catch {
      // Best-effort refresh so reply still succeeds if follow-up show races
    }
    return {
      itemId: options.itemId,
      ...(eventId ? { eventId } : {}),
      ...(detail ? { detail } : {}),
    };
  }

  readWorkItemAttachment(options: ReadWorkItemAttachmentOptions): Promise<WorkItemAttachmentContent> {
    if (!this.hasWorkItemsHostCapability()) {
      return Promise.reject(
        createBridgeError("UNSUPPORTED_BY_BACKEND", "Work item attachments are not supported by this Orca host"),
      );
    }
    return readOrcaWorkItemAttachment({
      catalog: this.deps.catalog,
      callRpc: (m, p, t) => this.deps.callRpc(m, p, t),
      options,
      fallbackWorkspaceId: () => {
        const botId = this.resolveBotId(options);
        return botId ? this.workspaceIdByBotId.get(botId) : undefined;
      },
    });
  }

  async markWorkItemsOpened(options: MarkWorkItemsOpenedOptions): Promise<{ seenEventId?: string }> {
    if (!this.hasWorkItemsHostCapability()) {
      throw createBridgeError("UNSUPPORTED_BY_BACKEND", "Work items are not supported by this Orca host");
    }
    let botId = this.resolveBotId(options);
    if (!botId && this.botsById.size === 0) {
      await this.syncBotsCatalog();
      botId = this.resolveBotId(options);
    }
    if (!botId) {
      return {};
    }
    const raw = await this.deps.callRpc<unknown>(
      "bots.items.owner.opened",
      { botId, ...(options.seenEventId ? { seenEventId: options.seenEventId } : {}) },
      8_000,
    );
    const seenEventId = asString(asRecord(raw)?.seenEventId);
    return seenEventId ? { seenEventId } : {};
  }

  handleBotsChanged(rawScope: unknown): void {
    const scope = asRecord(rawScope);
    const botIds = Array.isArray(scope?.botIds)
      ? scope.botIds.filter((id): id is string => typeof id === "string" && id.length > 0)
      : [];
    const unknownBot = botIds.some((id) => !this.botsById.has(id));
    const needsYouRec = asRecord(scope?.needsYou);
    const countsRec = asRecord(needsYouRec?.counts);
    if (countsRec) {
      this.needsYouByBotId.clear();
      for (const [botId, count] of Object.entries(countsRec)) {
        if (typeof count === "number" && Number.isFinite(count) && count >= 0) {
          this.needsYouByBotId.set(botId, Math.trunc(count));
        }
      }
    }
    const changedWorkspaceIds: string[] = [];
    for (const botId of botIds) {
      const wsId = this.workspaceIdByBotId.get(botId);
      if (wsId) changedWorkspaceIds.push(wsId);
    }
    const changedItemIds: string[] = [];
    const itemUidsRec = asRecord(scope?.itemUids);
    if (itemUidsRec) {
      for (const list of Object.values(itemUidsRec)) {
        if (!Array.isArray(list)) continue;
        for (const uid of list) {
          if (typeof uid === "string" && uid.length > 0) changedItemIds.push(uid);
        }
      }
    }
    if (countsRec || changedWorkspaceIds.length > 0 || changedItemIds.length > 0) {
      const snap = this.rebuildAttentionSnapshot(toIntTimestamp(needsYouRec?.at, Date.now()));
      this.broadcastAttention(snap, changedWorkspaceIds, changedItemIds);
    }
    if (unknownBot) {
      void this.syncBotsCatalog();
    }
  }
}
