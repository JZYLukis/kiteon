import crypto from "node:crypto";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import {
  BUILTIN_CONNECTOR_MANIFESTS,
  DaemonCore,
  KiteonNodeClient,
  KiteonWsServer,
  RelayUplinkClient,
  ThreadSyncBatchMessage,
} from "@kiteon/daemon";
import {
  DaemonMessage,
  EngineDescriptor,
  EventRecord,
  generateIdentityKeyPair,
  parsePairingUri,
  SessionConfigSnapshot,
  ThreadSummary,
} from "@kiteon/protocol";
import { KiteonRelayServer } from "@kiteon/relay";
import {
  aliasPermissionId,
  boundSyncBatchEvents,
  buildSessionConfigFromAgent,
  createPaseoBridgeBackend,
  DEFAULT_PASEO_URL,
  KITEON_CONNECTOR_MANIFEST,
  mapKiteonPermissionReplyToPaseo,
  mapPaseoAgentToThreadSummary,
  mapPaseoPermissionToKiteon,
  mapPaseoProvidersToEngines,
  mapPaseoTimelineItemToEvent,
  MAX_SEEN_TOOL_CALL_IDS,
  PaseoAgentDirectoryObservation,
  PaseoAgentSnapshotLike,
  PaseoBridgeBackend,
  PaseoDaemonClientLike,
  PaseoPermissionResponseLike,
  PaseoProjectLike,
  PaseoProviderEntryLike,
  PaseoProviderSubagentDescriptorLike,
  PaseoSubscriptionHandle,
  PaseoTimelineItemLike,
  PaseoWorkspaceDirectoryObservation,
  PaseoWorkspaceLike,
  recordSeenToolCallId,
  TimelineSnapshotStore,
  validatePaseoTargetUrl,
} from "../src/index.js";

const TINY_PNG_B64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2ZkAAAAASUVORK5CYII=";

function mkTmpDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function waitFor<T>(
  predicate: () => T | undefined | false,
  timeoutMs = 3_000,
  label = "condition",
): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const start = Date.now();
    const check = () => {
      const val = predicate();
      if (val) {
        resolve(val);
        return;
      }
      if (Date.now() - start >= timeoutMs) {
        reject(new Error(`Timed out waiting for ${label}`));
        return;
      }
      setTimeout(check, 15);
    };
    check();
  });
}

function waitForMessage<T extends DaemonMessage>(
  client: KiteonNodeClient,
  predicate: (m: DaemonMessage) => m is T,
  timeoutMs = 3_000,
): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => {
      client.off("message", onMsg);
      reject(new Error("Timed out waiting for daemon message"));
    }, timeoutMs);
    const onMsg = (msg: DaemonMessage) => {
      if (predicate(msg)) {
        clearTimeout(timer);
        client.off("message", onMsg);
        resolve(msg);
      }
    };
    client.on("message", onMsg);
  });
}

interface MockTimelinePage {
  epoch: string;
  entries: Array<{
    item: PaseoTimelineItemLike;
    timestamp: string;
    seqStart: number;
    seqEnd: number;
  }>;
}

class MockPaseoDaemonClient implements PaseoDaemonClientLike {
  connected = false;
  closed = false;
  providers: PaseoProviderEntryLike[] = [
    {
      provider: "engine_a",
      label: "Engine A",
      status: "ready",
      enabled: true,
      defaultModeId: "auto",
      fetchedAt: "2026-01-01T00:00:00.000Z",
      modes: [
        { id: "auto", label: "Auto" },
        { id: "plan", label: "Plan" },
      ],
      models: [
        {
          id: "model-alpha",
          label: "Model Alpha",
          isDefault: true,
          contextWindowMaxTokens: 200_000,
          thinkingOptions: [
            { id: "low", label: "Low" },
            { id: "high", label: "High", isDefault: true },
          ],
          defaultThinkingOptionId: "high",
        },
        {
          id: "model-beta",
          label: "Model Beta",
        },
      ],
    },
    {
      provider: "engine_b",
      label: "Engine B",
      status: "ready",
      enabled: true,
      defaultModeId: "default",
      modes: [{ id: "default", label: "Default" }],
      models: [{ id: "model-gamma", label: "Model Gamma", isDefault: true }],
    },
  ];
  agents = new Map<string, PaseoAgentSnapshotLike>();
  projects = new Map<string, PaseoProjectLike>();
  workspaces = new Map<string, PaseoWorkspaceLike>();
  timelines = new Map<string, MockTimelinePage>();
  commandsByAgent = new Map<string, Array<{ name: string; description?: string }>>();

  refreshProvidersCalls: Array<Record<string, unknown> | undefined> = [];
  createAgentCalls: Array<Record<string, unknown>> = [];
  createWorkspaceCalls: Array<Record<string, unknown>> = [];
  setWorkspaceTitleCalls: Array<{ workspaceId: string; title: string | null }> = [];
  archiveWorkspaceCalls: string[] = [];
  updateAgentCalls: Array<{ agentId: string; updates: { name?: string; labels?: Record<string, string> } }> = [];
  archiveAgentCalls: string[] = [];
  sendMessageCalls: Array<{
    agentId: string;
    text: string;
    options?: { messageId?: string; images?: Array<{ data: string; mimeType: string }> };
  }> = [];
  cancelAgentCalls: string[] = [];
  permissionReplies: Array<{
    agentId: string;
    requestId: string;
    response: PaseoPermissionResponseLike;
  }> = [];
  setModeCalls: Array<{ agentId: string; modeId: string }> = [];
  setModelCalls: Array<{ agentId: string; modelId: string | null }> = [];
  setThinkingCalls: Array<{ agentId: string; thinkingOptionId: string | null }> = [];
  releasedTimelineSubs = 0;
  releasedDirectoryObs = 0;
  releasedWorkspaceObs = 0;

  onFetchTimelineHook?: (agentId: string) => Promise<void> | void;
  failProvidersSnapshotOnce = false;
  agentPageSize = 0; // 0 = return all in one page; >0 = paginate via pageInfo.nextCursor
  subscribeTimelineCount = 0;

  private timelineHandlers = new Map<string, (msg: { type: string; payload: Record<string, unknown> }) => void>();
  private directoryObserver?: {
    snapshot?: (data: { entries: Array<{ agent: PaseoAgentSnapshotLike }> }) => void;
    update?: (msg: { type: string; payload: Record<string, unknown> }) => void;
    error?: (err: unknown) => void;
  };
  private workspaceObserver?: {
    snapshot?: (data: { entries?: PaseoWorkspaceLike[] }) => void;
    update?: (msg: { type: string; payload: Record<string, unknown> }) => void;
    error?: (err: unknown) => void;
  };

  async connect(): Promise<void> {
    this.connected = true;
  }

  async close(): Promise<void> {
    this.closed = true;
  }

  async getProvidersSnapshot(): Promise<{ entries: PaseoProviderEntryLike[] }> {
    if (this.failProvidersSnapshotOnce) {
      this.failProvidersSnapshotOnce = false;
      throw new Error("Simulated provider snapshot failure");
    }
    return { entries: structuredClone(this.providers) };
  }

  async refreshProvidersSnapshot(options?: Record<string, unknown>): Promise<unknown> {
    this.refreshProvidersCalls.push(options);
    return { ok: true };
  }

  async fetchAgents(options?: Record<string, unknown>): Promise<{
    entries: Array<{ agent: PaseoAgentSnapshotLike }>;
    pageInfo?: { nextCursor?: string | null; hasMore?: boolean };
  }> {
    const all = Array.from(this.agents.values())
      .filter((a) => !a.archivedAt)
      .map((agent) => ({ agent: structuredClone(agent) }));
    if (this.agentPageSize <= 0) {
      return { entries: all, pageInfo: { nextCursor: null, hasMore: false } };
    }
    const pageOpts = (options?.page ?? {}) as { cursor?: string };
    const start = pageOpts.cursor ? Number(pageOpts.cursor) : 0;
    const slice = all.slice(start, start + this.agentPageSize);
    const nextIdx = start + this.agentPageSize;
    const hasMore = nextIdx < all.length;
    return {
      entries: slice,
      pageInfo: {
        nextCursor: hasMore ? String(nextIdx) : null,
        hasMore,
      },
    };
  }

  observeAgents(): PaseoAgentDirectoryObservation {
    return {
      subscribe: (observer) => {
        this.directoryObserver = observer;
        return () => {
          if (this.directoryObserver === observer) {
            this.directoryObserver = undefined;
          }
        };
      },
      release: async () => {
        this.releasedDirectoryObs += 1;
        this.directoryObserver = undefined;
      },
    };
  }

  async fetchAgent(agentId: string): Promise<{ agent: PaseoAgentSnapshotLike } | null> {
    const a = this.agents.get(agentId);
    return a ? { agent: structuredClone(a) } : null;
  }

  async createAgent(options: Record<string, unknown>): Promise<PaseoAgentSnapshotLike> {
    this.createAgentCalls.push(options);
    const id = `agent-${this.agents.size + 1}`;
    const now = new Date().toISOString();
    const agent: PaseoAgentSnapshotLike = {
      id,
      provider: String(options.provider ?? "engine_a"),
      cwd: String(options.cwd ?? "."),
      ...(typeof options.workspaceId === "string" ? { workspaceId: options.workspaceId } : {}),
      model: typeof options.model === "string" ? options.model : "model-alpha",
      title: typeof options.title === "string" ? options.title : "New Paseo Agent",
      status: "idle",
      currentModeId: "auto",
      createdAt: now,
      updatedAt: now,
    };
    this.agents.set(id, agent);
    return structuredClone(agent);
  }

  async updateAgent(agentId: string, updates: { name?: string; labels?: Record<string, string> }): Promise<void> {
    this.updateAgentCalls.push({ agentId, updates });
    const a = this.agents.get(agentId);
    if (a && updates.name) {
      a.title = updates.name;
      a.updatedAt = new Date().toISOString();
    }
  }

  async archiveAgent(agentId: string): Promise<{ archivedAt: string }> {
    this.archiveAgentCalls.push(agentId);
    const archivedAt = new Date().toISOString();
    const a = this.agents.get(agentId);
    if (a) a.archivedAt = archivedAt;
    return { archivedAt };
  }

  async fetchAgentTimeline(agentId: string): Promise<MockTimelinePage> {
    if (this.onFetchTimelineHook) {
      await this.onFetchTimelineHook(agentId);
    }
    const page = this.timelines.get(agentId);
    return page ? structuredClone(page) : { epoch: "ep-1", entries: [] };
  }

  subscribeAgentTimeline(
    agentId: string,
    handler: (message: { type: string; payload: Record<string, unknown> }) => void,
  ): PaseoSubscriptionHandle {
    this.subscribeTimelineCount += 1;
    this.timelineHandlers.set(agentId, handler);
    // Match real @getpaseo/client TimelineSubscription shape: callable function + async release()
    const release = async () => {
      this.releasedTimelineSubs += 1;
      if (this.timelineHandlers.get(agentId) === handler) {
        this.timelineHandlers.delete(agentId);
      }
    };
    const fn = () => {
      void release();
    };
    return Object.assign(fn, { release });
  }

  async sendMessage(
    agentId: string,
    text: string,
    options?: { messageId?: string; images?: Array<{ data: string; mimeType: string }> },
  ): Promise<void> {
    this.sendMessageCalls.push({ agentId, text, options });
  }

  async cancelAgent(agentId: string): Promise<void> {
    this.cancelAgentCalls.push(agentId);
  }

  async respondToPermission(
    agentId: string,
    requestId: string,
    response: PaseoPermissionResponseLike,
  ): Promise<void> {
    this.permissionReplies.push({ agentId, requestId, response });
  }

  async setAgentMode(agentId: string, modeId: string): Promise<unknown> {
    this.setModeCalls.push({ agentId, modeId });
    const a = this.agents.get(agentId);
    if (a) a.currentModeId = modeId;
    return null;
  }

  async setAgentModel(agentId: string, modelId: string | null): Promise<void> {
    this.setModelCalls.push({ agentId, modelId });
    const a = this.agents.get(agentId);
    if (a) a.model = modelId;
  }

  async setAgentThinkingOption(agentId: string, thinkingOptionId: string | null): Promise<unknown> {
    this.setThinkingCalls.push({ agentId, thinkingOptionId });
    const a = this.agents.get(agentId);
    if (a) a.thinkingOptionId = thinkingOptionId;
    return null;
  }

  listCommands(agentId: string): Promise<{ commands: Array<{ name: string; description?: string }> }> {
    return Promise.resolve({ commands: this.commandsByAgent.get(agentId) ?? [] });
  }

  async listProjects(): Promise<{ projects: PaseoProjectLike[] }> {
    return { projects: structuredClone(Array.from(this.projects.values())) };
  }

  async fetchWorkspaces(): Promise<{
    entries: PaseoWorkspaceLike[];
    pageInfo?: { nextCursor?: string | null; hasMore?: boolean };
  }> {
    return {
      entries: structuredClone(Array.from(this.workspaces.values())),
      pageInfo: { nextCursor: null, hasMore: false },
    };
  }

  observeWorkspaces(): PaseoWorkspaceDirectoryObservation {
    return {
      subscribe: (observer) => {
        this.workspaceObserver = observer;
        return () => {
          if (this.workspaceObserver === observer) {
            this.workspaceObserver = undefined;
          }
        };
      },
      release: async () => {
        this.releasedWorkspaceObs += 1;
        this.workspaceObserver = undefined;
      },
    };
  }

  async findWorkspace(workspaceId: string): Promise<PaseoWorkspaceLike | null> {
    const ws = this.workspaces.get(workspaceId);
    return ws ? structuredClone(ws) : null;
  }

  async createWorkspace(input: Record<string, unknown>): Promise<{
    workspace?: PaseoWorkspaceLike | null;
    creation?: { workspaceId?: string | null; workspace?: PaseoWorkspaceLike | null } | null;
    error?: string | null;
  }> {
    this.createWorkspaceCalls.push(input);
    const source = (input.source ?? {}) as Record<string, unknown>;
    const kind = source.kind === "worktree" ? "worktree" : "directory";
    const id = `ws-created-${this.workspaces.size + 1}`;
    const projectId = typeof source.projectId === "string" ? source.projectId : "proj-default";
    const proj = this.projects.get(projectId);
    const branch =
      typeof source.branchName === "string"
        ? source.branchName
        : typeof source.refName === "string"
          ? source.refName
          : kind === "worktree"
            ? "feat/auto"
            : "main";
    const now = new Date().toISOString();
    const ws: PaseoWorkspaceLike = {
      id,
      projectId,
      projectDisplayName: proj?.projectDisplayName ?? "Default Project",
      projectCustomName: proj?.projectCustomName ?? null,
      projectRootPath: proj?.projectRootPath ?? (typeof source.path === "string" ? source.path : "/workspace/default"),
      workspaceDirectory:
        kind === "worktree"
          ? `/worktrees/${branch.replace(/\//g, "-")}`
          : typeof source.path === "string"
            ? source.path
            : (proj?.projectRootPath ?? "/workspace/default"),
      workspaceKind: kind,
      name: branch,
      title: typeof input.title === "string" ? input.title : null,
      createdAt: now,
      activityAt: now,
      gitRuntime: { currentBranch: branch },
    };
    this.workspaces.set(id, ws);
    return { workspace: structuredClone(ws), creation: { workspaceId: id, workspace: structuredClone(ws) } };
  }

  async setWorkspaceTitle(
    workspaceId: string,
    title: string | null,
  ): Promise<{ title?: string | null; accepted?: boolean; error?: string | null }> {
    this.setWorkspaceTitleCalls.push({ workspaceId, title });
    const ws = this.workspaces.get(workspaceId);
    if (!ws) return { accepted: false, error: "Workspace not found" };
    ws.title = title;
    ws.activityAt = new Date().toISOString();
    return { accepted: true, title };
  }

  async archiveWorkspace(
    workspaceId: string,
  ): Promise<{ archivedAt: string | null; error: string | null; canceled?: boolean }> {
    this.archiveWorkspaceCalls.push(workspaceId);
    const archivedAt = new Date().toISOString();
    this.workspaces.delete(workspaceId);
    for (const a of this.agents.values()) {
      if (a.workspaceId === workspaceId) {
        a.archivedAt = archivedAt;
      }
    }
    return { archivedAt, error: null };
  }

  emitWorkspaceUpdate(msg: { type: string; payload: Record<string, unknown> }): void {
    this.workspaceObserver?.update?.(msg);
  }

  emitProjectUpdate(payload: Record<string, unknown>): void {
    this.subagentsObserver?.update?.({ type: "project.update", payload });
  }

  usageReportsResult: { reports: Array<Record<string, unknown>> } | null = null;
  usageReportsError: Error | null = null;
  usageReportsForceFlags: boolean[] = [];
  providerUsageResult: { fetchedAt?: string; providers: Array<Record<string, unknown>> } | null = null;
  providerUsageError: Error | null = null;
  providerSubagentsByAgent = new Map<string, PaseoProviderSubagentDescriptorLike[]>();
  providerSubagentTimelines = new Map<
    string,
    { epoch: string; rows: Array<{ item: PaseoTimelineItemLike; timestamp: string; seq: number }> }
  >();
  releasedSubagentsObs = 0;
  private subagentsObserver?: {
    update?: (msg: { type: string; payload: Record<string, unknown> }) => void;
    error?: (err: unknown) => void;
  };

  observeEvents(events: string[]): {
    subscribe: (observer: {
      snapshot: (data: unknown) => void;
      update: (msg: { type: string; payload: Record<string, unknown> }) => void;
      error?: (err: unknown) => void;
    }) => () => void;
    release: () => Promise<void>;
  } {
    const isSubagents = events.includes("agent.provider_subagents.update");
    return {
      subscribe: (observer) => {
        if (isSubagents) this.subagentsObserver = observer;
        // Mirror real @getpaseo/client OwnedSubscriptions, which unconditionally invokes observer.snapshot on ack.
        observer.snapshot({ subscriptionId: "mock-events-sub-1" });
        return () => {
          if (isSubagents && this.subagentsObserver === observer) {
            this.subagentsObserver = undefined;
          }
        };
      },
      release: async () => {
        if (isSubagents) {
          this.releasedSubagentsObs += 1;
          this.subagentsObserver = undefined;
        }
      },
    };
  }

  async listProviderSubagents(parentAgentId: string): Promise<{ subagents: PaseoProviderSubagentDescriptorLike[] }> {
    return { subagents: structuredClone(this.providerSubagentsByAgent.get(parentAgentId) ?? []) };
  }

  async fetchProviderSubagentTimeline(
    parentAgentId: string,
    subagentId: string,
  ): Promise<{ epoch: string; rows: Array<{ item: PaseoTimelineItemLike; timestamp: string; seq: number }> }> {
    const key = `${parentAgentId}::${subagentId}`;
    return structuredClone(this.providerSubagentTimelines.get(key) ?? { epoch: "sub-ep-1", rows: [] });
  }

  emitProviderSubagentUpdate(payload: Record<string, unknown>): void {
    this.subagentsObserver?.update?.({ type: "agent.provider_subagents.update", payload });
  }

  emitHostPermissionEvent(type: "agent_permission_request" | "agent_permission_resolved", payload: Record<string, unknown>): void {
    this.subagentsObserver?.update?.({ type, payload });
  }

  async listUsageReports(options?: { forceRefresh?: boolean }): Promise<{ reports: Array<Record<string, unknown>> }> {
    this.usageReportsForceFlags.push(Boolean(options?.forceRefresh));
    if (this.usageReportsError) throw this.usageReportsError;
    return this.usageReportsResult ?? { reports: [] };
  }

  async listProviderUsage(): Promise<{ fetchedAt?: string; providers: Array<Record<string, unknown>> }> {
    if (this.providerUsageError) throw this.providerUsageError;
    return this.providerUsageResult ?? { providers: [] };
  }

  emitTimeline(agentId: string, msg: { type: string; payload: Record<string, unknown> }): void {
    this.timelineHandlers.get(agentId)?.(msg);
  }

  emitDirectoryUpdate(msg: { type: string; payload: Record<string, unknown> }): void {
    this.directoryObserver?.update?.(msg);
  }
}

describe("Paseo bridge pure translators", () => {
  it("validates Paseo target URLs and blocks remote plaintext ws:// by default", () => {
    assert.equal(validatePaseoTargetUrl("ws://127.0.0.1:6767/ws"), "ws://127.0.0.1:6767/ws");
    assert.equal(validatePaseoTargetUrl("ws://localhost:6767/ws"), "ws://localhost:6767/ws");
    assert.equal(validatePaseoTargetUrl("ws://[::1]:6767/ws"), "ws://[::1]:6767/ws");
    assert.equal(validatePaseoTargetUrl("wss://remote.example.test/ws"), "wss://remote.example.test/ws");

    assert.throws(() => validatePaseoTargetUrl("ws://192.168.1.25:6767/ws"), /non-loopback/);
    assert.equal(
      validatePaseoTargetUrl("ws://192.168.1.25:6767/ws", true),
      "ws://192.168.1.25:6767/ws",
    );
    assert.throws(() => validatePaseoTargetUrl("http://127.0.0.1:6767/ws"));
  });

  it("maps Paseo providers and agent config snapshots accurately", () => {
    const entries: PaseoProviderEntryLike[] = [
      {
        provider: "p1",
        label: "Provider One",
        status: "ready",
        enabled: true,
        defaultModeId: "auto",
        modes: [{ id: "auto", label: "Auto" }],
        models: [
          {
            id: "m1",
            label: "Model 1",
            isDefault: true,
            contextWindowMaxTokens: 128_000,
            thinkingOptions: [
              { id: "low", label: "Low" },
              { id: "max", label: "Max" },
            ],
            defaultThinkingOptionId: "low",
          },
          { id: "m-hidden", label: "Hidden", isSelectable: false },
        ],
      },
      { provider: "p2", label: "Disabled", status: "ready", enabled: false },
      { provider: "p3", label: "Unavailable", status: "unavailable", enabled: true },
    ];

    const list = mapPaseoProvidersToEngines(entries, "p1");
    assert.equal(list.defaultEngineId, "p1");
    assert.equal(list.engines.length, 1);
    assert.equal(list.engines[0]!.models?.length, 1);
    assert.equal(list.engines[0]!.defaultModelId, "m1");

    const cfg = buildSessionConfigFromAgent(
      {
        id: "ag-1",
        provider: "p1",
        cwd: "/tmp/demo",
        model: "m1",
        thinkingOptionId: "max",
        currentModeId: "custom_mode",
        lastUsage: { contextWindowUsedTokens: 4_200, contextWindowMaxTokens: 128_000 },
      },
      entries[0],
      [{ name: "/help", description: "Show help" }],
    );
    assert.equal(cfg.currentModelId, "m1");
    assert.equal(cfg.currentModeId, "custom_mode");
    assert.equal(cfg.contextUsed, 4_200);
    assert.equal(cfg.contextSize, 128_000);
    assert.equal(cfg.availableCommands.length, 1);
    assert.deepEqual(
      cfg.configOptions.map((o) => o.id),
      ["model", "thought_level", "mode"],
    );
    assert.equal(cfg.configOptions.find((o) => o.id === "thought_level")?.currentValue, "max");
    assert.ok(cfg.configOptions.find((o) => o.id === "mode")?.options.some((o) => o.value === "custom_mode"));
  });

  it("maps all Paseo timeline item types, tool details, and permissions", () => {
    const seenTools = new Set<string>();

    const u = mapPaseoTimelineItemToEvent({ type: "user_message", text: "Hi", clientMessageId: "c1" }, seenTools);
    assert.equal(u?.kind, "user_message");
    assert.equal(u?.payload.clientMessageId, "c1");

    const r = mapPaseoTimelineItemToEvent({ type: "reasoning", text: "Thinking..." }, seenTools);
    assert.equal(r?.kind, "thought_chunk");

    const a = mapPaseoTimelineItemToEvent({ type: "assistant_message", text: "Done." }, seenTools);
    assert.equal(a?.kind, "message_chunk");

    const t1 = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "call-1",
        name: "edit_file",
        status: "running",
        detail: { type: "edit", filePath: "C:\\repo\\a.ts", oldString: "old", newString: "new" },
      },
      seenTools,
    );
    assert.equal(t1?.kind, "tool_call");
    assert.equal(t1?.payload.name, "edit_file");
    assert.equal(t1?.payload.kind, "edit");
    assert.equal(t1?.payload.status, "in_progress");
    assert.equal((t1?.payload.diffs as Array<{ path: string }> | undefined)?.[0]?.path, "C:/repo/a.ts");

    const t1Update = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "call-1",
        name: "edit_file",
        status: "completed",
        detail: { type: "shell", command: "npm test", output: "ok" },
      },
      seenTools,
    );
    assert.equal(t1Update?.kind, "tool_call_update");
    assert.equal(t1Update?.payload.status, "completed");
    assert.equal(t1Update?.payload.rawOutput, "ok");

    const errItem = mapPaseoTimelineItemToEvent({ type: "error", message: "boom" }, seenTools);
    assert.equal(errItem?.kind, "error");

    const infoNotif = mapPaseoTimelineItemToEvent({ type: "notification", level: "info", message: "fyi" }, seenTools);
    assert.equal(infoNotif, null);

    const errNotif = mapPaseoTimelineItemToEvent({ type: "notification", level: "error", message: "bad" }, seenTools);
    assert.equal(errNotif?.kind, "error");

    const perm = mapPaseoPermissionToKiteon("thr-1", {
      id: "perm-1",
      name: "shell",
      title: "Run tests",
      detail: { type: "shell", command: "npm test" },
      actions: [
        { id: "allow_session", label: "Allow for session", behavior: "allow" },
        { id: "reject_once", label: "Deny", behavior: "deny" },
      ],
    });
    assert.equal(perm.options.length, 2);
    assert.deepEqual(mapKiteonPermissionReplyToPaseo("selected", "allow_session", perm), {
      behavior: "allow",
      selectedActionId: "allow_session",
    });
    assert.deepEqual(mapKiteonPermissionReplyToPaseo("selected", "reject_once", perm), {
      behavior: "deny",
      selectedActionId: "reject_once",
    });
    assert.deepEqual(mapKiteonPermissionReplyToPaseo("cancelled", undefined, perm), {
      behavior: "deny",
      message: "Cancelled by user",
    });

    // Pending permission count override drives waiting_permission status
    const waiting = mapPaseoAgentToThreadSummary(
      { id: "thr-1", provider: "engine_a", cwd: "/repo", status: "running" },
      5,
      1,
    );
    assert.equal(waiting.status, "waiting_permission");
  });

  it("bounds oversized sync_batch events safely within byte budget", () => {
    const bigEvent: EventRecord = {
      seq: 2,
      ts: Date.now(),
      threadId: "t1",
      segmentId: "paseo_t1",
      kind: "tool_call",
      payload: {
        toolCallId: "tc1",
        title: "Large Tool",
        rawOutput: "x".repeat(50_000),
      },
    };
    const bounded = boundSyncBatchEvents(
      [
        { seq: 1, ts: Date.now(), threadId: "t1", segmentId: "paseo_t1", kind: "user_message", payload: { text: "hi" } },
        bigEvent,
      ],
      8_192,
    );
    assert.equal(bounded.length, 2);
    assert.equal(bounded[1]!.seq, 2);
    assert.equal(bounded[1]!.payload.truncated, true);
    assert.ok(Buffer.byteLength(JSON.stringify(bounded), "utf8") <= 8_192);

    // When combined size exceeds budget, older events are dropped while newest events remain intact
    const droppedOlder = boundSyncBatchEvents(
      [
        { seq: 1, ts: Date.now(), threadId: "t1", segmentId: "paseo_t1", kind: "message_chunk", payload: { text: "a".repeat(3_000) } },
        { seq: 2, ts: Date.now(), threadId: "t1", segmentId: "paseo_t1", kind: "message_chunk", payload: { text: "b".repeat(3_000) } },
      ],
      4_000,
    );
    assert.equal(droppedOlder.length, 1);
    assert.equal(droppedOlder[0]!.seq, 2);
  });
});

describe("PaseoBridgeBackend E2EE integration", () => {
  it("preserves phone pairing identity seamlessly when swapping between DaemonCore and PaseoBridgeBackend", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-swap-");
    const clientKeys = generateIdentityKeyPair();
    try {
      // Step 1: Pair phone against native DaemonCore
      const acpCore = new DaemonCore({ dataDir, daemonName: "Swap Host", engines: [] });
      const acpServer = new KiteonWsServer(acpCore, { host: "127.0.0.1", port: 0 });
      const acpAddr = await acpServer.start();
      const acpUrl = `ws://127.0.0.1:${acpAddr.port}${acpAddr.wsPath}`;
      const pairing = acpCore.issuePairingToken();
      const parsedUri = parsePairingUri(pairing.buildUri(acpUrl));

      const client1 = new KiteonNodeClient({
        url: parsedUri.url,
        clientId: "phone-1",
        clientLabel: "Test Phone",
        clientIdentity: clientKeys,
        pinnedDaemonIdentityPub: parsedUri.daemonIdentityPub,
        pairingToken: parsedUri.pairingToken,
      });
      const ready1 = await client1.connect();
      assert.equal(ready1.paired, true);
      await client1.close();
      await acpServer.close();
      await acpCore.shutdown();

      // Step 2: Switch to PaseoBridgeBackend on the SAME dataDir — NO pairingToken needed!
      const mockClient = new MockPaseoDaemonClient();
      const bridge = await createPaseoBridgeBackend({
        dataDir,
        daemonName: "Swap Host",
        clientFactory: () => mockClient,
      });
      const bridgeServer = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
      const bridgeAddr = await bridgeServer.start();
      const bridgeUrl = `ws://127.0.0.1:${bridgeAddr.port}${bridgeAddr.wsPath}`;

      const client2 = new KiteonNodeClient({
        url: bridgeUrl,
        clientId: "phone-1",
        clientLabel: "Test Phone",
        clientIdentity: clientKeys,
        pinnedDaemonIdentityPub: parsedUri.daemonIdentityPub,
      });
      try {
        const ready2 = await client2.connect();
        assert.equal(ready2.daemonId, ready1.daemonId);
        assert.equal(ready2.paired, true);

        const enginesRes = await client2.request({ type: "list_engines" });
        assert.equal(enginesRes.ok, true);
        const engines = enginesRes.result?.engines as EngineDescriptor[];
        assert.deepEqual(
          engines.map((e) => e.id),
          ["engine_a", "engine_b"],
        );
      } finally {
        await client2.close();
        await bridgeServer.close();
        await bridge.shutdown();
      }
      assert.equal(mockClient.closed, true);
      assert.equal(mockClient.releasedDirectoryObs, 1);
    } finally {
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("handles full thread lifecycle, streaming dedup, permissions, config updates, switch_engine, and reconnect resync", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-full-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("uuid-agent-1", {
      id: "uuid-agent-1",
      provider: "engine_a",
      cwd: "/workspace/demo",
      model: "model-alpha",
      thinkingOptionId: "high",
      currentModeId: "auto",
      status: "idle",
      title: "Initial Session",
      createdAt: "2026-01-01T10:00:00.000Z",
      updatedAt: "2026-01-01T10:05:00.000Z",
    });
    mockClient.commandsByAgent.set("uuid-agent-1", [{ name: "/review", description: "Review code" }]);
    mockClient.timelines.set("uuid-agent-1", {
      epoch: "ep-1",
      entries: [
        {
          seqStart: 100,
          seqEnd: 100,
          timestamp: "2026-01-01T10:01:00.000Z",
          item: { type: "user_message", text: "Hello" },
        },
        {
          seqStart: 101,
          seqEnd: 103,
          timestamp: "2026-01-01T10:01:05.000Z",
          item: { type: "assistant_message", text: "Hi there!" },
        },
      ],
    });

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      clientFactory: () => mockClient,
    });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const url = `ws://127.0.0.1:${addr.port}${addr.wsPath}`;
    const pairing = bridge.issuePairingToken();
    const parsedUri = parsePairingUri(pairing.buildUri(url));

    const client = new KiteonNodeClient({
      url: parsedUri.url,
      clientId: "phone-2",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsedUri.daemonIdentityPub,
      pairingToken: parsedUri.pairingToken,
    });
    const received: DaemonMessage[] = [];
    client.on("message", (m: DaemonMessage) => received.push(m));
    try {
      await client.connect();

      // 1. list_threads & probe_engine(force: true)
      const listRes = await client.request({ type: "list_threads" });
      assert.equal(listRes.ok, true);
      const threads = listRes.result?.threads as ThreadSummary[];
      assert.equal(threads.length, 1);
      assert.equal(threads[0]!.threadId, "uuid-agent-1");

      const probeRes = await client.request({ type: "probe_engine", engineId: "engine_a", force: true });
      assert.equal(probeRes.ok, true);
      assert.equal(mockClient.refreshProvidersCalls.length, 1);

      // 2. subscribe_thread with mid-hydration live events:
      //    seq 102 is inside hydrated range 101..103 (must be deduped!),
      //    seq 104 is new (must be delivered!)
      mockClient.onFetchTimelineHook = () => {
        mockClient.emitTimeline("uuid-agent-1", {
          type: "agent_stream",
          payload: {
            agentId: "uuid-agent-1",
            epoch: "ep-1",
            seq: 102,
            timestamp: "2026-01-01T10:01:04.000Z",
            event: { type: "timeline", item: { type: "assistant_message", text: "DUPLICATE" } },
          },
        });
        mockClient.emitTimeline("uuid-agent-1", {
          type: "agent_stream",
          payload: {
            agentId: "uuid-agent-1",
            epoch: "ep-1",
            seq: 104,
            timestamp: "2026-01-01T10:01:10.000Z",
            event: { type: "timeline", item: { type: "reasoning", text: "Buffered thought" } },
          },
        });
      };

      const batchPromise = waitForMessage(
        client,
        (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "uuid-agent-1",
      );
      const subRes = await client.request({ type: "subscribe_thread", threadId: "uuid-agent-1", afterSeq: 0 });
      assert.equal(subRes.ok, true);
      const batch = await batchPromise;
      mockClient.onFetchTimelineHook = undefined;
      assert.equal(batch.latestSeq, 104);
      assert.deepEqual(
        batch.events.map((e) => [e.seq, e.kind]),
        [
          [100, "user_message"],
          [103, "message_chunk"],
          [104, "thought_chunk"],
        ],
      );
      assert.equal(batch.config.availableCommands.length, 1);

      // 3. send_prompt with image attachment + cancel_turn
      const sendRes = await client.request({
        type: "send_prompt",
        threadId: "uuid-agent-1",
        text: "Check image",
        clientMessageId: "cid-1",
        attachments: [{ mimeType: "image/png", data: TINY_PNG_B64, fileName: "shot.png" }],
      });
      assert.equal(sendRes.ok, true);
      assert.equal(mockClient.sendMessageCalls.length, 1);
      assert.equal(mockClient.sendMessageCalls[0]!.options?.messageId, "cid-1");
      assert.equal(mockClient.sendMessageCalls[0]!.options?.images?.length, 1);

      const cancelRes = await client.request({ type: "cancel_turn", threadId: "uuid-agent-1" });
      assert.equal(cancelRes.ok, true);
      assert.deepEqual(mockClient.cancelAgentCalls, ["uuid-agent-1"]);

      // 4. Live permission request updates thread status -> waiting_permission, then reply clears it
      mockClient.emitTimeline("uuid-agent-1", {
        type: "agent_stream",
        payload: {
          agentId: "uuid-agent-1",
          epoch: "ep-1",
          timestamp: "2026-01-01T10:02:00.000Z",
          event: {
            type: "permission_requested",
            request: {
              id: "perm-9",
              name: "shell",
              title: "Run git status",
              detail: { type: "shell", command: "git status" },
            },
          },
        },
      });
      const waitingUpdate = await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "thread_updated" }> =>
              m.type === "thread_updated" && m.thread.status === "waiting_permission",
          ),
        2_000,
        "waiting_permission thread_updated",
      );
      assert.equal(waitingUpdate.thread.threadId, "uuid-agent-1");

      const permReply = await client.request({
        type: "reply_permission",
        threadId: "uuid-agent-1",
        requestId: "perm-9",
        outcome: "selected",
        optionId: "allow",
      });
      assert.equal(permReply.ok, true);
      assert.equal(mockClient.permissionReplies.length, 1);
      assert.equal(mockClient.permissionReplies[0]!.response.behavior, "allow");

      // 5. set_mode + set_config_option emit flat config_update payloads (not nested under .config)
      const modeRes = await client.request({ type: "set_mode", threadId: "uuid-agent-1", modeId: "plan" });
      assert.equal(modeRes.ok, true);
      assert.equal((modeRes.result?.config as SessionConfigSnapshot | undefined)?.currentModeId, "plan");

      const thinkRes = await client.request({
        type: "set_config_option",
        threadId: "uuid-agent-1",
        configId: "thought_level",
        value: "low",
      });
      assert.equal(thinkRes.ok, true);
      assert.equal(
        (thinkRes.result?.config as SessionConfigSnapshot | undefined)?.configOptions.find((o) => o.id === "thought_level")
          ?.currentValue,
        "low",
      );

      const modelRes = await client.request({
        type: "set_config_option",
        threadId: "uuid-agent-1",
        configId: "model",
        value: "model-beta",
      });
      assert.equal(modelRes.ok, true);
      assert.equal((modelRes.result?.config as SessionConfigSnapshot | undefined)?.currentModelId, "model-beta");
      // model-beta has no thinkingOptions, so thought_level is cleanly omitted
      assert.equal(
        (modelRes.result?.config as SessionConfigSnapshot | undefined)?.configOptions.find((o) => o.id === "thought_level"),
        undefined,
      );

      const configUpdateEvent = await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" &&
              m.event.kind === "config_update" &&
              m.event.payload.currentModelId === "model-beta",
          ),
        2_000,
        "flat config_update event",
      );
      assert.equal("config" in configUpdateEvent.event.payload, false);

      const badCfgRes = await client.request({
        type: "set_config_option",
        threadId: "uuid-agent-1",
        configId: "nonexistent_option",
        value: "x",
      });
      assert.equal(badCfgRes.ok, false);
      assert.equal(badCfgRes.error?.code, "UNSUPPORTED_CONFIG_OPTION");

      // 6. switch_engine: same-engine model switch succeeds; cross-engine returns UNSUPPORTED_IN_BRIDGE
      const sameEngineSwitch = await client.request({
        type: "switch_engine",
        threadId: "uuid-agent-1",
        engineId: "engine_a",
        modelId: "model-alpha",
      });
      assert.equal(sameEngineSwitch.ok, true);
      assert.equal((sameEngineSwitch.result?.config as SessionConfigSnapshot | undefined)?.currentModelId, "model-alpha");

      const crossEngineSwitch = await client.request({
        type: "switch_engine",
        threadId: "uuid-agent-1",
        engineId: "engine_b",
      });
      assert.equal(crossEngineSwitch.ok, false);
      assert.equal(crossEngineSwitch.error?.code, "UNSUPPORTED_IN_BRIDGE");

      // 7. Reconnect recovery (`agent.timeline.subscription_restored`) fetches missed tail items without dupes
      mockClient.timelines.get("uuid-agent-1")!.entries.push({
        seqStart: 110,
        seqEnd: 110,
        timestamp: "2026-01-01T10:03:00.000Z",
        item: { type: "assistant_message", text: "Recovered after reconnect" },
      });
      mockClient.emitTimeline("uuid-agent-1", {
        type: "agent.timeline.subscription_restored",
        payload: { agentId: "uuid-agent-1", subscriptionId: "sub-2" },
      });
      const recoveredEv = await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" &&
              m.event.kind === "message_chunk" &&
              m.event.payload.text === "Recovered after reconnect",
          ),
        2_000,
        "recovered reconnect event",
      );
      assert.ok(recoveredEv.event.seq >= 110);

      // 8. rename_thread + delete_thread (soft-archive!)
      const renameRes = await client.request({
        type: "rename_thread",
        threadId: "uuid-agent-1",
        title: "Renamed Session",
      });
      assert.equal(renameRes.ok, true);
      assert.equal((renameRes.result?.thread as ThreadSummary | undefined)?.title, "Renamed Session");
      assert.equal(mockClient.updateAgentCalls[0]!.updates.name, "Renamed Session");

      // Create a second agent and verify delete_thread calls archiveAgent
      const createRes = await client.request({
        type: "create_thread",
        cwd: "/workspace/new",
        engineId: "engine_b",
        title: "Temp Agent",
      });
      assert.equal(createRes.ok, true);
      const created = createRes.result?.thread as ThreadSummary;
      assert.equal(created.activeEngineId, "engine_b");

      const delRes = await client.request({ type: "delete_thread", threadId: created.threadId });
      assert.equal(delRes.ok, true);
      assert.deepEqual(mockClient.archiveAgentCalls, [created.threadId]);

      // 9. Directory update external removal emits thread_deleted and releases timeline sub
      mockClient.emitDirectoryUpdate({
        type: "agent_update",
        payload: { kind: "remove", agentId: "uuid-agent-1" },
      });
      await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "thread_deleted" }> =>
              m.type === "thread_deleted" && m.threadId === "uuid-agent-1",
          ),
        2_000,
        "thread_deleted from directory update",
      );
      assert.ok(mockClient.releasedTimelineSubs >= 1);
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("works end-to-end over Zero-Knowledge Blind Relay", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-relay-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("relay-agent-1", {
      id: "relay-agent-1",
      provider: "engine_a",
      cwd: "/workspace/relay",
      model: "model-alpha",
      status: "idle",
      title: "Relay Bridged Agent",
    });

    const relay = new KiteonRelayServer({ host: "127.0.0.1", port: 0, accessToken: "secret-relay-tok" });
    const relayAddr = await relay.start();
    const relayBaseUrl = `ws://127.0.0.1:${relayAddr.port}`;

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      clientFactory: () => mockClient,
    });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    await server.start();

    const uplink = new RelayUplinkClient({
      core: bridge,
      router: server.sessionRouter,
      relayBaseUrl,
      accessToken: "secret-relay-tok",
    });
    const client = new KiteonNodeClient({
      url: uplink.clientUrl,
      clientId: "phone-relay",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: bridge.identityStore.identityPublicKeyBase64Url,
      pairingToken: bridge.issuePairingToken().token,
    });

    try {
      uplink.start();
      await uplink.waitUntilConnected(5_000);

      const pairing = bridge.issuePairingToken();
      const uri = parsePairingUri(pairing.buildUri("ws://127.0.0.1:1/ws", uplink.clientUrl));
      assert.equal(uri.relayUrl, uplink.clientUrl);

      await client.connect();
      const listRes = await client.request({ type: "list_threads" });
      assert.equal(listRes.ok, true);
      const list = listRes.result?.threads as ThreadSummary[];
      assert.equal(list.length, 1);
      assert.equal(list[0]!.title, "Relay Bridged Agent");
    } finally {
      await client.close();
      await uplink.stop();
      await server.close();
      await bridge.shutdown();
      await relay.stop();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it(
    "connects read-only to live local Paseo Desktop over kiteon-e2ee-v1",
    { skip: process.env.KITEON_LIVE_PASEO !== "1" },
    async () => {
      const dataDir = mkTmpDir("kiteon-paseo-live-");
      const bridge = new PaseoBridgeBackend({
        dataDir,
        paseoUrl: process.env.KITEON_PASEO_URL || "ws://127.0.0.1:6767/ws",
        paseoPassword: process.env.PASEO_PASSWORD,
      });
      await bridge.start();
      const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
      const addr = await server.start();
      const pairing = bridge.issuePairingToken();
      const parsed = parsePairingUri(pairing.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));

      const client = new KiteonNodeClient({
        url: parsed.url,
        clientId: "live-verify-phone",
        clientIdentity: generateIdentityKeyPair(),
        pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
        pairingToken: parsed.pairingToken,
      });
      try {
        await client.connect();
        const enginesRes = await client.request({ type: "list_engines" });
        assert.equal(enginesRes.ok, true);
        const engines = enginesRes.result?.engines as EngineDescriptor[];
        assert.ok(engines.length > 0, "Expected at least one ready Paseo provider");

        const threadsRes = await client.request({ type: "list_threads" });
        assert.equal(threadsRes.ok, true);
        const threads = threadsRes.result?.threads as ThreadSummary[];
        assert.ok(Array.isArray(threads));
        if (threads.length > 0) {
          const target = threads[0]!;
          const batchPromise = waitForMessage(
            client,
            (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === target.threadId,
          );
          const subRes = await client.request({ type: "subscribe_thread", threadId: target.threadId, afterSeq: 0 });
          assert.equal(subRes.ok, true);
          const batch = await batchPromise;
          assert.equal(batch.threadId, target.threadId);
          assert.ok(batch.events.length >= 0);
          assert.ok(batch.config.configOptions.length > 0);
          await client.request({ type: "unsubscribe_thread", threadId: target.threadId });
        }
      } finally {
        await client.close();
        await server.close();
        await bridge.shutdown();
        fs.rmSync(dataDir, { recursive: true, force: true });
      }
    },
  );
});

describe("Batch 2 adversarial review regressions", () => {
  it("P1-1: re-subscribing after unsubscribeThread re-hydrates missed Paseo timeline events without duplicates", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-resub-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("a1", {
      id: "a1",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      status: "idle",
      title: "Resub Thread",
    });
    mockClient.timelines.set("a1", {
      epoch: "ep-1",
      entries: [
        { seqStart: 10, seqEnd: 10, timestamp: "2026-01-01T00:00:00Z", item: { type: "user_message", text: "First" } },
      ],
    });
    const bridge = await createPaseoBridgeBackend({
      dataDir,
      warmUnsubscribeTtlMs: 0,
      clientFactory: () => mockClient,
    });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pairing = bridge.issuePairingToken();
    const parsed = parsePairingUri(pairing.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));
    const client = new KiteonNodeClient({
      url: parsed.url,
      clientId: "phone-resub",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
    });
    try {
      await client.connect();
      const b1Promise = waitForMessage(client, (m): m is ThreadSyncBatchMessage => m.type === "sync_batch");
      await client.request({ type: "subscribe_thread", threadId: "a1", afterSeq: 0 });
      const b1 = await b1Promise;
      assert.equal(b1.latestSeq, 10);

      // Unsubscribe (simulating switching tabs or disconnecting)
      await client.request({ type: "unsubscribe_thread", threadId: "a1" });
      assert.equal(mockClient.releasedTimelineSubs, 1);

      // While detached, Paseo receives seq 11
      mockClient.timelines.get("a1")!.entries.push({
        seqStart: 11,
        seqEnd: 11,
        timestamp: "2026-01-01T00:01:00Z",
        item: { type: "assistant_message", text: "Arrived while detached" },
      });

      // Re-subscribe with afterSeq = 10 -> MUST re-fetch and return seq 11 without duplicating seq 10
      const b2Promise = waitForMessage(client, (m): m is ThreadSyncBatchMessage => m.type === "sync_batch");
      await client.request({ type: "subscribe_thread", threadId: "a1", afterSeq: 10 });
      const b2 = await b2Promise;
      assert.equal(b2.latestSeq, 11);
      assert.equal(b2.events.length, 1);
      assert.equal(b2.events[0]!.seq, 11);
      assert.equal(b2.events[0]!.payload.text, "Arrived while detached");
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("P1-2 & P2-5: emits live config_update/usage_update from agent_update & turn_completed, clears stale permissions, and rejects ALREADY_RESOLVED", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-cfg-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("a2", {
      id: "a2",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      currentModeId: "auto",
      status: "running",
      title: "Live Config Thread",
    });
    const bridge = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mockClient });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pairing = bridge.issuePairingToken();
    const parsed = parsePairingUri(pairing.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));
    const client = new KiteonNodeClient({
      url: parsed.url,
      clientId: "phone-cfg",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
    });
    const received: DaemonMessage[] = [];
    client.on("message", (m: DaemonMessage) => received.push(m));
    try {
      await client.connect();
      await client.request({ type: "subscribe_thread", threadId: "a2", afterSeq: 0 });

      // Desktop changes model & reports usage + adds/removes permission via agent_update upsert
      mockClient.emitDirectoryUpdate({
        type: "agent_update",
        payload: {
          kind: "upsert",
          agent: {
            id: "a2",
            provider: "engine_a",
            cwd: "/repo",
            model: "model-beta",
            currentModeId: "plan",
            status: "running",
            title: "Live Config Thread",
            lastUsage: { contextWindowUsedTokens: 12_345, contextWindowMaxTokens: 200_000 },
            pendingPermissions: [{ id: "p-desktop", name: "shell", title: "Desktop Perm" }],
          },
        },
      });

      await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" &&
              m.event.kind === "config_update" &&
              m.event.payload.currentModelId === "model-beta" &&
              m.event.payload.currentModeId === "plan",
          ),
        2_000,
        "config_update from agent_update upsert",
      );
      await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" &&
              m.event.kind === "usage_update" &&
              m.event.payload.used === 12_345 &&
              m.event.payload.size === 200_000,
          ),
        2_000,
        "usage_update from agent_update upsert",
      );

      // Desktop clears permission via agent_update -> must emit permission_resolved
      mockClient.emitDirectoryUpdate({
        type: "agent_update",
        payload: {
          kind: "upsert",
          agent: {
            id: "a2",
            provider: "engine_a",
            cwd: "/repo",
            model: "model-beta",
            currentModeId: "plan",
            status: "running",
            title: "Live Config Thread",
            pendingPermissions: [],
          },
        },
      });
      await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" &&
              m.event.kind === "permission_resolved" &&
              m.event.payload.requestId === "p-desktop",
          ),
        2_000,
        "permission_resolved from agent_update removal",
      );

      // Replying to an already-resolved permission returns ALREADY_RESOLVED
      const staleReply = await client.request({
        type: "reply_permission",
        threadId: "a2",
        requestId: "p-desktop",
        outcome: "selected",
        optionId: "allow",
      });
      assert.equal(staleReply.ok, false);
      assert.equal(staleReply.error?.code, "ALREADY_RESOLVED");

      // Raise a new permission, then emit turn_completed with usage -> clears pendingPermissions & emits usage_update + idle status
      mockClient.emitTimeline("a2", {
        type: "agent_stream",
        payload: {
          agentId: "a2",
          epoch: "ep-1",
          timestamp: "2026-01-01T00:05:00Z",
          event: { type: "permission_requested", request: { id: "p-leftover", name: "shell", title: "Leftover" } },
        },
      });
      mockClient.emitTimeline("a2", {
        type: "agent_stream",
        payload: {
          agentId: "a2",
          epoch: "ep-1",
          timestamp: "2026-01-01T00:05:05Z",
          event: {
            type: "turn_completed",
            usage: { contextWindowUsedTokens: 54_321, contextWindowMaxTokens: 200_000 },
          },
        },
      });
      await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" && m.event.kind === "usage_update" && m.event.payload.used === 54_321,
          ),
        2_000,
        "usage_update on turn_completed",
      );
      await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "thread_updated" }> =>
              m.type === "thread_updated" && m.thread.threadId === "a2" && m.thread.status === "idle",
          ),
        2_000,
        "idle thread_updated after turn_completed clears stale permission",
      );
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("P2-1, P2-2, P2-3, P2-4: buffers live events during resync, rejects mid-hydration delete, recovers from agent.timeline.error, and preserves afterSeq", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-races-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("a-race", {
      id: "a-race",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      status: "idle",
      title: "Race Thread",
    });
    mockClient.agents.set("a-del", {
      id: "a-del",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      status: "idle",
      title: "Deleted Mid-Hydration",
    });
    mockClient.timelines.set("a-race", {
      epoch: "ep-1",
      entries: [
        { seqStart: 200, seqEnd: 200, timestamp: "2026-01-01T00:00:00Z", item: { type: "user_message", text: "Base" } },
      ],
    });

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      resubscribeRetryMs: 30,
      clientFactory: () => mockClient,
    });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pairing = bridge.issuePairingToken();
    const parsed = parsePairingUri(pairing.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));
    const client = new KiteonNodeClient({
      url: parsed.url,
      clientId: "phone-race",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
    });
    const received: DaemonMessage[] = [];
    client.on("message", (m: DaemonMessage) => received.push(m));
    try {
      await client.connect();

      // Legacy client without syncEpoch and afterSeq=500 > hydrated seq 200 -> forces fullReset without mutating latestSeq!
      const bPromise = waitForMessage(client, (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "a-race");
      await client.request({ type: "subscribe_thread", threadId: "a-race", afterSeq: 500 });
      const b = await bPromise;
      assert.equal(b.latestSeq, 200);
      assert.equal(b.fullReset, true);

      // P2-1: Trigger subscription_restored while live seq=205 arrives BEFORE fetchAgentTimeline resolves with 204+205
      mockClient.timelines.get("a-race")!.entries.push(
        { seqStart: 204, seqEnd: 204, timestamp: "2026-01-01T00:01:00Z", item: { type: "assistant_message", text: "Missed-204" } },
        { seqStart: 205, seqEnd: 205, timestamp: "2026-01-01T00:01:01Z", item: { type: "assistant_message", text: "Live-205" } },
      );
      mockClient.onFetchTimelineHook = async (id) => {
        if (id !== "a-race") return;
        mockClient.onFetchTimelineHook = undefined;
        // Emit live seq=205 mid-resync — MUST be buffered, NOT advance maxSeenSeqByEpoch past 204!
        mockClient.emitTimeline("a-race", {
          type: "agent_stream",
          payload: {
            agentId: "a-race",
            epoch: "ep-1",
            seq: 205,
            timestamp: "2026-01-01T00:01:01Z",
            event: { type: "timeline", item: { type: "assistant_message", text: "Live-205" } },
          },
        });
        await new Promise((r) => setTimeout(r, 20));
      };
      mockClient.emitTimeline("a-race", {
        type: "agent.timeline.subscription_restored",
        payload: { agentId: "a-race", subscriptionId: "sub-2" },
      });

      const ev204 = await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" && m.event.payload.text === "Missed-204",
          ),
        2_000,
        "Missed-204 delivered after buffered resync",
      );
      const ev205 = await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" && m.event.payload.text === "Live-205",
          ),
        2_000,
        "Live-205 delivered once",
      );
      assert.ok(ev204.event.seq > 200, "Post-resync event seq must exceed base seq");
      assert.ok(ev205.event.seq > ev204.event.seq);
      const count205 = received.filter(
        (m) => m.type === "event" && m.event.payload.text === "Live-205",
      ).length;
      assert.equal(count205, 1, "Buffered live seq=205 must not duplicate fetched seq=205");

      // P2-3: agent.timeline.error clears dead subscription and auto-resubscribes + recovers missed tail event
      const subsBefore = mockClient.subscribeTimelineCount;
      mockClient.timelines.get("a-race")!.entries.push({
        seqStart: 206,
        seqEnd: 206,
        timestamp: "2026-01-01T00:02:00Z",
        item: { type: "assistant_message", text: "After-Timeline-Error" },
      });
      mockClient.emitTimeline("a-race", {
        type: "agent.timeline.error",
        payload: { agentId: "a-race", error: "upstream dropped" },
      });
      await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" && m.event.payload.text === "After-Timeline-Error",
          ),
        2_000,
        "event recovered after agent.timeline.error",
      );
      assert.ok(mockClient.subscribeTimelineCount > subsBefore, "Must re-subscribe after agent.timeline.error");

      // P2-2: delete/remove racing ensureHydrated causes subscribe_thread to fail with THREAD_NOT_FOUND
      mockClient.onFetchTimelineHook = async (id) => {
        if (id !== "a-del") return;
        mockClient.onFetchTimelineHook = undefined;
        mockClient.emitDirectoryUpdate({
          type: "agent_update",
          payload: { kind: "remove", agentId: "a-del" },
        });
      };
      const delSubRes = await client.request({ type: "subscribe_thread", threadId: "a-del", afterSeq: 0 });
      assert.equal(delSubRes.ok, false);
      assert.equal(delSubRes.error?.code, "THREAD_NOT_FOUND");
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("P3-2 & P3-3: traverses paginated fetchAgents and closes client if start() fails post-connect", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-p3-");
    try {
      // P3-3: post-connect startup failure closes client cleanly
      const failingClient = new MockPaseoDaemonClient();
      failingClient.failProvidersSnapshotOnce = true;
      const failBridge = new PaseoBridgeBackend({ dataDir, clientFactory: () => failingClient });
      await assert.rejects(() => failBridge.start(), /Simulated provider snapshot failure/);
      assert.equal(failingClient.closed, true);

      // P3-2: paginated fetchAgents across 3 pages (pageSize=2, 5 agents)
      const pagedClient = new MockPaseoDaemonClient();
      pagedClient.agentPageSize = 2;
      for (let i = 1; i <= 5; i += 1) {
        pagedClient.agents.set(`ag-${i}`, {
          id: `ag-${i}`,
          provider: "engine_a",
          cwd: `/repo/${i}`,
          status: "idle",
          title: `Agent ${i}`,
        });
      }
      const bridge = await createPaseoBridgeBackend({ dataDir, clientFactory: () => pagedClient });
      try {
        const list = await bridge.listThreads();
        assert.equal(list.length, 5);
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("bridges get_usage via listUsageReports, falls back to listProviderUsage, and degrades cleanly on error", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-usage-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("u-1", {
      id: "u-1",
      provider: "engine_a",
      cwd: "/repo",
      status: "running",
      title: "Running Agent",
    });
    mockClient.agents.set("u-2", {
      id: "u-2",
      provider: "toString",
      cwd: "/repo",
      status: "idle",
      title: "Prototype-Safe Engine Agent",
      pendingPermissions: [{ id: "p-wait", name: "shell", title: "Approve" }],
    });
    mockClient.usageReportsResult = {
      reports: [
        // P1-4 regression: malformed non-string id must NOT drop valid sibling reports
        {
          id: 42 as unknown as string,
          sourceId: { bad: true } as unknown as string,
          report: { status: "available", windows: [] },
        },
        {
          id: "claude:acct1",
          sourceId: "claude",
          sourceLabel: "Claude Code",
          fetchedAt: "2026-11-28T10:00:00.000Z",
          account: { label: "team-acct" },
          report: {
            status: "available",
            planLabel: "Max",
            windows: [
              { id: "5h", label: "5h Window", usedPct: 37.25, resetsAt: "2026-11-28T15:00:00.000Z", tone: "ok", durationSeconds: 18000 },
              { id: "wk", label: "Weekly", remainingPct: 120, tone: "warning", durationSeconds: "7d" },
              { id: "empty", label: "No numbers" },
            ],
            balances: [{ label: "Extra", remaining: 12.5, limit: 20, unit: "usd" }],
            details: [{ label: "Tier", value: "Pro" }],
          },
        },
        {
          id: "codex:expired",
          sourceId: "codex",
          sourceLabel: "Codex",
          report: {
            status: "unavailable",
            problem: { kind: "expired" },
          },
        },
        {
          id: "gemini:err",
          sourceId: "gemini",
          sourceLabel: "Gemini",
          report: {
            status: "error",
            error: "Upstream timeout",
          },
        },
      ],
    };

    const bridge = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mockClient });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pairing = bridge.issuePairingToken();
    const parsed = parsePairingUri(pairing.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));
    const client = new KiteonNodeClient({
      url: parsed.url,
      clientId: "phone-usage",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
    });

    try {
      await client.connect();
      // 1. Primary path: listUsageReports({ forceRefresh: true })
      const res1 = await client.request({ type: "get_usage", forceRefresh: true });
      assert.equal(res1.ok, true);
      assert.deepEqual(mockClient.usageReportsForceFlags, [true]);
      const usage1 = res1.result?.usage as {
        source: string;
        providers: Array<{
          id: string;
          displayName: string;
          planLabel?: string;
          accountLabel?: string;
          status: string;
          windows: Array<{ id: string; usedPercent?: number; remainingPercent?: number; tone?: string; durationSeconds?: number }>;
          notes?: string[];
          error?: string;
        }>;
        localSummary: { activeThreads: number; totalThreads: number; byEngine: Record<string, number> };
      };
      assert.equal(usage1.source, "paseo");
      // u-1 is running + u-2 has pending permission (waiting_permission) -> 2 activeThreads;
      // "toString" engine key does not corrupt prototype lookup!
      assert.equal(usage1.localSummary.activeThreads, 2);
      assert.equal(usage1.localSummary.totalThreads, 2);
      assert.deepEqual(usage1.localSummary.byEngine, { engine_a: 1, toString: 1 });
      const claudeReport = usage1.providers.find((p) => p.id === "claude:acct1");
      const codexReport = usage1.providers.find((p) => p.id === "codex:expired");
      const geminiReport = usage1.providers.find((p) => p.id === "gemini:err");
      assert.ok(claudeReport, "Valid sibling report preserved despite earlier non-string id");
      assert.equal(claudeReport.displayName, "Claude Code");
      assert.equal(claudeReport.planLabel, "Max");
      assert.equal(claudeReport.accountLabel, "team-acct");
      assert.equal(claudeReport.windows.length, 2);
      assert.equal(claudeReport.windows[0]!.usedPercent, 37.3);
      assert.equal(claudeReport.windows[0]!.remainingPercent, 62.8);
      assert.equal(claudeReport.windows[1]!.remainingPercent, 100);
      assert.equal(claudeReport.windows[1]!.usedPercent, 0);
      // Window length is forwarded only when upstream reports a finite positive number of seconds.
      assert.equal(claudeReport.windows[0]!.durationSeconds, 18000);
      assert.equal(claudeReport.windows[1]!.durationSeconds, undefined);
      assert.deepEqual(claudeReport.notes, ["Extra: $12.50 / $20.00", "Tier: Pro"]);
      assert.equal(codexReport?.status, "unavailable");
      assert.equal(codexReport?.error, "Session credentials expired");
      assert.equal(geminiReport?.status, "error");
      assert.equal(geminiReport?.error, "Upstream timeout");

      // 2. Fallback path: listUsageReports throws -> falls back to listProviderUsage()
      mockClient.usageReportsError = new Error("Method not found");
      mockClient.providerUsageResult = {
        providers: [
          {
            providerId: "legacy_codex",
            displayName: "Codex Legacy",
            planLabel: "Plus",
            status: "available",
            windows: [{ id: "5h", label: "5h", remainingPct: 75 }],
          },
        ],
      };
      const res2 = await client.request({ type: "get_usage", forceRefresh: false });
      assert.equal(res2.ok, true);
      const usage2 = res2.result?.usage as { providers: Array<{ id: string; displayName: string }> };
      assert.equal(usage2.providers.length, 1);
      assert.equal(usage2.providers[0]!.id, "legacy_codex");
      assert.equal(usage2.providers[0]!.displayName, "Codex Legacy");

      // 3. Degradation path: both endpoints throw -> still succeeds with empty providers + localSummary
      mockClient.providerUsageError = new Error("Unsupported");
      const res3 = await client.request({ type: "get_usage" });
      assert.equal(res3.ok, true);
      const usage3 = res3.result?.usage as {
        providers: unknown[];
        localSummary: { totalThreads: number };
      };
      assert.deepEqual(usage3.providers, []);
      assert.equal(usage3.localSummary.totalThreads, 2);
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("cleans redundant Paseo tool labels, translates sub_agent/Agent tools, and hydrates + streams provider_subagents", async () => {
    const seenTools = new Set<string>();

    // Redundant tool values (Fetch WebFetch, Edit TodoWrite, Shell: Bash) are cleaned & never leak fake locations
    const todoEv = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "c-todo",
        name: "TodoWrite",
        status: "completed",
        detail: { type: "edit", filePath: "TodoWrite" },
      },
      seenTools,
    );
    assert.equal(todoEv?.payload.kind, "todo");
    assert.equal(todoEv?.payload.title, "TodoWrite");
    assert.equal(todoEv?.payload.locations, undefined);

    const fetchPlaceholder = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "c-fetch",
        name: "WebFetch",
        status: "running",
        detail: { type: "fetch", url: "WebFetch" },
      },
      seenTools,
    );
    assert.equal(fetchPlaceholder?.payload.kind, "fetch");
    assert.equal(fetchPlaceholder?.payload.title, "WebFetch");

    const shellPlaceholder = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "c-bash",
        name: "Bash",
        status: "completed",
        detail: { type: "shell", command: "Bash" },
      },
      seenTools,
    );
    assert.equal(shellPlaceholder?.payload.kind, "execute");
    assert.equal(shellPlaceholder?.payload.title, "Bash");

    // Unknown Agent tool with input + metadata.subAgentActivity -> subagent kind & structured metadata
    const unknownAgent = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "c-agent",
        name: "Agent",
        status: "running",
        detail: {
          type: "unknown",
          input: {
            subagent_type: "Explore",
            description: "Inspect desktop stream",
            prompt: "Find all timeline renderers",
          },
          output: null,
        },
        metadata: { subAgentActivity: "Reading timeline.tsx" },
      },
      seenTools,
    );
    assert.equal(unknownAgent?.payload.kind, "subagent");
    assert.equal(unknownAgent?.payload.title, "Explore: Inspect desktop stream");
    const subPayload = unknownAgent?.payload.subagent as Record<string, unknown>;
    assert.equal(subPayload.agentType, "Explore");
    assert.equal(subPayload.description, "Inspect desktop stream");
    assert.equal(subPayload.prompt, "Find all timeline renderers");
    assert.equal(subPayload.currentActivity, "Reading timeline.tsx");

    // Hub-hosted ACP agents through Paseo:
    // (a) invoke_subagent with PascalCase TypeName/Role/Prompt
    const hostedAgy = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "c-agy-sub",
        name: "invoke_subagent",
        status: "completed",
        detail: {
          type: "unknown",
          input: {
            TypeName: "research",
            Role: "Codebase Researcher",
            Prompt: "Locate all bridge translators",
          },
          output: { Output: "Found 3 bridges." },
        },
      },
      seenTools,
    );
    assert.equal(hostedAgy?.payload.kind, "subagent");
    assert.equal(hostedAgy?.payload.title, "research: Codebase Researcher");
    const agySub = hostedAgy?.payload.subagent as Record<string, unknown>;
    assert.equal(agySub.agentType, "research");
    assert.equal(agySub.description, "Codebase Researcher");
    assert.equal(agySub.prompt, "Locate all bridge translators");
    assert.equal(agySub.result, "Found 3 bridges.");

    // (b) strict ACP adapter (kind: "other", title used as tool name) with folded plain-text transcript
    const hostedZcodeRunning = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "c-zcode-sub",
        name: "Explore: Scan files",
        status: "running",
        detail: {
          type: "unknown",
          input: {
            subagent_type: "Explore",
            description: "Scan files",
            prompt: "List workspace files",
          },
          output: "[Explore: Scan files] running\n[Explore: Scan files] Bash: ls -1",
        },
      },
      seenTools,
    );
    assert.equal(hostedZcodeRunning?.payload.kind, "subagent");
    assert.equal(hostedZcodeRunning?.payload.rawOutput, undefined, "in-progress folded transcript must not duplicate into rawOutput");
    const zRunSub = hostedZcodeRunning?.payload.subagent as Record<string, unknown>;
    assert.equal(zRunSub.agentType, "Explore");
    assert.equal(zRunSub.stepCount, 1);
    assert.equal((zRunSub.steps as Array<Record<string, unknown>>)?.[0]?.title, "Bash: ls -1");

    const hostedZcodeDone = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "c-zcode-sub",
        name: "Explore: Scan files",
        status: "completed",
        detail: {
          type: "unknown",
          input: {
            subagent_type: "Explore",
            description: "Scan files",
            prompt: "List workspace files",
          },
          output: [
            "[Explore: Scan files] running",
            "[Explore: Scan files] Bash: ls -1",
            "[Explore: Scan files] Bash ok: alpha.txt",
            "[Explore: Scan files] completed (1.5s, 1 tool)",
            "Subagent final result:",
            "alpha.txt exists.",
          ].join("\n"),
        },
      },
      seenTools,
    );
    assert.equal(hostedZcodeDone?.payload.kind, "subagent");
    assert.equal(hostedZcodeDone?.payload.rawOutput, "alpha.txt exists.");
    const zDoneSub = hostedZcodeDone?.payload.subagent as Record<string, unknown>;
    assert.equal(zDoneSub.subtitle, "1.5s · 1 tool");
    assert.equal(zDoneSub.result, "alpha.txt exists.");
    assert.equal((zDoneSub.steps as Array<Record<string, unknown>>)?.[0]?.status, "completed");

    // (c) swarm(add) -> subagent, swarm(status) -> regular tool
    const hostedSwarmAdd = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "c-swarm-add",
        name: "swarm",
        status: "running",
        detail: { type: "unknown", input: { action: "add", name: "auditor", brief: "Check security" } },
      },
      seenTools,
    );
    const hostedSwarmStatus = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "c-swarm-status",
        name: "swarm",
        status: "completed",
        detail: { type: "unknown", input: { action: "status" } },
      },
      seenTools,
    );
    assert.equal(hostedSwarmAdd?.payload.kind, "subagent");
    assert.equal((hostedSwarmAdd?.payload.subagent as Record<string, unknown>)?.agentType, "auditor");
    assert.equal(hostedSwarmStatus?.payload.kind, "other");
    assert.equal(hostedSwarmStatus?.payload.subagent, undefined);

    // End-to-end provider_subagents hydration + live streaming + clean shutdown release
    const dataDir = mkTmpDir("kiteon-paseo-subagents-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("parent-1", {
      id: "parent-1",
      provider: "zcode",
      cwd: "/workspace/app",
      status: "running",
      title: "Parent Session",
      createdAt: "2026-01-01T10:00:00.000Z",
      updatedAt: "2026-01-01T10:02:00.000Z",
    });
    mockClient.timelines.set("parent-1", {
      epoch: "ep-p1",
      entries: [
        {
          seqStart: 1,
          seqEnd: 1,
          timestamp: "2026-01-01T10:00:01.000Z",
          item: { type: "user_message", text: "Research codebase" },
        },
        {
          seqStart: 2,
          seqEnd: 2,
          timestamp: "2026-01-01T10:00:02.000Z",
          item: {
            type: "tool_call",
            callId: "tc-agent-1",
            name: "Agent",
            status: "running",
            detail: { type: "sub_agent", description: "", log: "", actions: [] },
          },
        },
      ],
    });
    mockClient.providerSubagentsByAgent.set("parent-1", [
      {
        id: "sub-1",
        parentAgentId: "parent-1",
        provider: "zcode",
        title: "Explore",
        description: "Audit streaming components",
        status: "running",
        createdAt: "2026-01-01T10:00:02.000Z",
        updatedAt: "2026-01-01T10:00:05.000Z",
        toolCallId: "tc-agent-1",
        subtitle: "Checking widgets",
      },
    ]);
    mockClient.providerSubagentTimelines.set("parent-1::sub-1", {
      epoch: "sub-ep-1",
      rows: [
        {
          seq: 1,
          timestamp: "2026-01-01T10:00:03.000Z",
          item: { type: "reasoning", text: "Looking up conversation_pane.dart" },
        },
        {
          seq: 2,
          timestamp: "2026-01-01T10:00:04.000Z",
          item: {
            type: "tool_call",
            callId: "sub-tc-1",
            name: "Read",
            status: "completed",
            detail: { type: "read", filePath: "lib/ui/conversation_pane.dart", content: "ok" },
          },
        },
      ],
    });

    const bridge = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mockClient });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pairing = bridge.issuePairingToken();
    const parsed = parsePairingUri(pairing.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));
    const client = new KiteonNodeClient({
      url: parsed.url,
      clientId: "phone-sub",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
    });
    const liveEvents: EventRecord[] = [];
    client.on("message", (m: DaemonMessage) => {
      if (m.type === "event") liveEvents.push(m.event);
    });

    try {
      await client.connect();
      const batchP = waitForMessage(
        client,
        (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "parent-1",
      );
      await client.request({ type: "subscribe_thread", threadId: "parent-1", afterSeq: 0 });
      const batch = await batchP;

      // Hydrated subagent enriches the existing tc-agent-1 tool_call with steps & metadata!
      const enriched = batch.events.find(
        (e) => e.kind === "tool_call_update" && e.payload.toolCallId === "tc-agent-1",
      );
      assert.ok(enriched, "Expected hydrated provider_subagent tool_call_update for tc-agent-1");
      const hydratedSub = enriched.payload.subagent as {
        id: string;
        title: string;
        description: string;
        stepCount: number;
        steps: Array<{ kind: string; title?: string }>;
      };
      assert.equal(hydratedSub.id, "sub-1");
      assert.equal(hydratedSub.title, "Explore");
      assert.equal(hydratedSub.description, "Audit streaming components");
      assert.equal(hydratedSub.stepCount, 2);
      assert.equal(hydratedSub.steps[1]?.title, "Read lib/ui/conversation_pane.dart");

      // Live subagent timeline + completion upsert stream straight to mobile
      mockClient.emitProviderSubagentUpdate({
        kind: "timeline",
        parentAgentId: "parent-1",
        subagentId: "sub-1",
        provider: "zcode",
        epoch: "sub-ep-1",
        seq: 3,
        timestamp: "2026-01-01T10:00:08.000Z",
        item: { type: "assistant_message", text: "Found 2 root causes in timeline rendering." },
      });
      mockClient.emitProviderSubagentUpdate({
        kind: "upsert",
        subagent: {
          id: "sub-1",
          parentAgentId: "parent-1",
          provider: "zcode",
          title: "Explore",
          description: "Audit streaming components",
          status: "completed",
          createdAt: "2026-01-01T10:00:02.000Z",
          updatedAt: "2026-01-01T10:00:09.000Z",
          toolCallId: "tc-agent-1",
        },
      });

      const doneEv = await waitFor(
        () =>
          liveEvents.find(
            (e) =>
              e.kind === "tool_call_update" &&
              e.payload.toolCallId === "tc-agent-1" &&
              e.payload.status === "completed",
          ),
      );
      const doneSub = doneEv.payload.subagent as { stepCount: number; result?: string; status?: string };
      assert.equal(doneSub.stepCount, 3);
      assert.equal(doneSub.status, "completed");
      assert.equal(doneSub.result, "Found 2 root causes in timeline rendering.");

      // Review P1-1 regression: timeline arriving BEFORE upsert upgrades toolCallId once upsert supplies it
      mockClient.emitProviderSubagentUpdate({
        kind: "timeline",
        parentAgentId: "parent-1",
        subagentId: "sub-late-upsert",
        provider: "zcode",
        epoch: "sub-ep-late",
        seq: 1,
        timestamp: "2026-01-01T10:01:00.000Z",
        item: {
          type: "tool_call",
          callId: "sub-late-tc-1",
          name: "Read",
          status: "completed",
          detail: { type: "read", filePath: "lib/app.dart", content: "ok" },
        },
      });
      await waitFor(
        () =>
          liveEvents.find(
            (e) =>
              e.payload.toolCallId === "subagent_sub-late-upsert" &&
              (e.payload.subagent as { id?: string } | undefined)?.id === "sub-late-upsert",
          ),
      );
      mockClient.emitProviderSubagentUpdate({
        kind: "upsert",
        subagent: {
          id: "sub-late-upsert",
          parentAgentId: "parent-1",
          provider: "zcode",
          title: "Plan",
          description: "Late-linked subagent",
          status: "completed",
          createdAt: "2026-01-01T10:00:59.000Z",
          updatedAt: "2026-01-01T10:01:02.000Z",
          toolCallId: "tc-real-agent-2",
        },
      });
      const linkedEv = await waitFor(
        () =>
          liveEvents.find(
            (e) =>
              e.payload.toolCallId === "tc-real-agent-2" &&
              (e.payload.subagent as { id?: string } | undefined)?.id === "sub-late-upsert",
          ),
      );
      assert.equal((linkedEv.payload.subagent as { stepCount?: number }).stepCount, 1);

      // Review P2-5 regression: identical unchanged upsert does NOT append/broadcast duplicate event
      const beforeCount = liveEvents.length;
      mockClient.emitProviderSubagentUpdate({
        kind: "upsert",
        subagent: {
          id: "sub-late-upsert",
          parentAgentId: "parent-1",
          provider: "zcode",
          title: "Plan",
          description: "Late-linked subagent",
          status: "completed",
          createdAt: "2026-01-01T10:00:59.000Z",
          updatedAt: "2026-01-01T10:01:02.000Z",
          toolCallId: "tc-real-agent-2",
        },
      });
      await new Promise((r) => setTimeout(r, 80));
      assert.equal(liveEvents.length, beforeCount);
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      assert.equal(mockClient.releasedSubagentsObs, 1);
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("translates native Paseo questions, repaseo ZCode multi-step questions, plan approvals, and host permission events", async () => {
    // 1. Native Paseo kind: "question" -> no fake Allow/Deny options, updatedInput preserves array questions
    const nativeInput = {
      questions: [
        {
          header: "Framework",
          question: "Which test runner should we use?",
          multiSelect: true,
          options: [
            { label: "node:test", description: "Zero-dependency built-in runner" },
            { label: "Vitest", description: "Fast ESM runner" },
          ],
        },
      ],
    };
    const nativeMapped = mapPaseoPermissionToKiteon("ag-q", {
      id: "perm-native-q",
      kind: "question",
      name: "AskUserQuestion",
      title: "AskUserQuestion",
      description: "Pick one or more runners.",
      input: nativeInput,
    });
    assert.equal(nativeMapped.interactionType, "question");
    assert.equal(nativeMapped.kind, "question");
    assert.equal(nativeMapped.description, "Pick one or more runners.");
    assert.equal(nativeMapped.options.length, 0);
    assert.equal(nativeMapped.questions?.length, 1);
    assert.equal(nativeMapped.questions?.[0]?.multiSelect, true);

    const nativeReply = mapKiteonPermissionReplyToPaseo(
      "selected",
      undefined,
      nativeMapped,
      { answers: { "Which test runner should we use?": ["node:test", "Vitest"] } },
      nativeInput,
    );
    assert.equal(nativeReply.behavior, "allow");
    assert.deepEqual(nativeReply.updatedInput, {
      questions: nativeInput.questions,
      answers: { "Which test runner should we use?": "node:test, Vitest" },
    });

    // 2. Paseo ZCode repaseo:q:1:* multi-step slicing + optionId binding + cancel decline actionId
    const zcodePerm = mapPaseoPermissionToKiteon("ag-z", {
      id: "perm-z-step1",
      name: "AskUserQuestion",
      title: "[Color] Pick a color",
      detail: { type: "plain_text", label: "Question", text: "Select one option below." },
      actions: [
        { id: "repaseo:q:1:0", label: "Red\nWarm", behavior: "allow" },
        { id: "repaseo:q:1:1", label: "Blue\nCool", behavior: "allow" },
        { id: "repaseo:q:1:decline", label: "Decline", behavior: "deny" },
      ],
      metadata: {
        rawRequest: {
          toolCall: {
            rawInput: {
              repaseo: { kind: "question", questionIndex: 1, total: 2 },
              questions: [
                { header: "First", question: "Step 0", options: [{ label: "A" }] },
                {
                  header: "Color",
                  question: "Pick a color",
                  multiSelect: false,
                  options: [
                    { label: "Red", description: "Warm" },
                    { label: "Blue", description: "Cool" },
                  ],
                },
              ],
            },
          },
        },
      },
    });
    assert.equal(zcodePerm.interactionType, "question");
    assert.equal(zcodePerm.questions?.length, 1);
    assert.equal(zcodePerm.questions?.[0]?.question, "Pick a color");
    assert.equal(zcodePerm.questions?.[0]?.allowOther, false);
    assert.equal(zcodePerm.questions?.[0]?.options[1]?.optionId, "repaseo:q:1:1");
    assert.deepEqual(
      mapKiteonPermissionReplyToPaseo("selected", "repaseo:q:1:1", zcodePerm),
      { behavior: "allow", selectedActionId: "repaseo:q:1:1" },
    );
    assert.deepEqual(
      mapKiteonPermissionReplyToPaseo("cancelled", undefined, zcodePerm),
      { behavior: "deny", selectedActionId: "repaseo:q:1:decline", message: "Cancelled by user" },
    );

    // 3. Plan approval preserves detail.text as description
    const planPerm = mapPaseoPermissionToKiteon("ag-p", {
      id: "perm-plan-1",
      kind: "plan",
      title: "Architecture Plan",
      detail: { type: "plan", text: "## Steps\n1. Add types\n2. Add UI" },
    });
    assert.equal(planPerm.interactionType, "plan");
    assert.equal(planPerm.kind, "plan");
    assert.equal(planPerm.description, "## Steps\n1. Add types\n2. Add UI");

    // 4. End-to-end host observeEvents permission dedup + un-stringified rawPermissionInputs reply
    const dataDir = mkTmpDir("kiteon-paseo-qcard-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("ag-live", {
      id: "ag-live",
      provider: "engine_a",
      cwd: "/workspace/demo",
      title: "Interactive Session",
      status: "running",
      createdAt: "2026-01-01T10:00:00.000Z",
      updatedAt: "2026-01-01T10:00:01.000Z",
    });

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      paseoUrl: "ws://127.0.0.1:6767/ws",
      clientFactory: () => mockClient,
    });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pair = bridge.issuePairingToken(60_000);
    const parsedUri = parsePairingUri(pair.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));
    const client = new KiteonNodeClient({
      url: parsedUri.url,
      clientId: "q-mobile",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsedUri.daemonIdentityPub,
      pairingToken: parsedUri.pairingToken,
    });

    try {
      await client.connect();
      const liveEvents: EventRecord[] = [];
      client.on("message", (msg: DaemonMessage) => {
        if (msg.type === "event") liveEvents.push(msg.event);
      });
      await client.request({ type: "subscribe_thread", threadId: "ag-live", afterSeq: 0 });

      const reqObj = {
        id: "perm-dedup-1",
        kind: "question",
        name: "AskUserQuestion",
        title: "Choose DB",
        input: nativeInput,
      };
      // Emit BOTH via observeEvents and agent_stream -> must deduplicate to 1 event!
      mockClient.emitHostPermissionEvent("agent_permission_request", {
        agentId: "ag-live",
        request: reqObj,
        timestamp: "2026-01-01T10:00:02.000Z",
      });
      mockClient.emitTimeline("ag-live", {
        type: "agent_stream",
        payload: {
          timestamp: "2026-01-01T10:00:02.000Z",
          event: { type: "permission_requested", request: reqObj },
        },
      });

      await waitFor(() => liveEvents.find((e) => e.kind === "permission_request"));
      await new Promise((r) => setTimeout(r, 60));
      assert.equal(
        liveEvents.filter((e) => e.kind === "permission_request").length,
        1,
        "Duplicate host + timeline permission_request must be deduplicated",
      );

      const rep = await client.request({
        type: "reply_permission",
        threadId: "ag-live",
        requestId: "perm-dedup-1",
        outcome: "selected",
        answers: { "Which test runner should we use?": "node:test" },
      });
      assert.equal(rep.ok, true);
      assert.equal(mockClient.permissionReplies.length, 1);
      assert.deepEqual(mockClient.permissionReplies[0]!.response.updatedInput, {
        questions: nativeInput.questions,
        answers: { "Which test runner should we use?": "node:test" },
      });

      // Review P1-1 & P1-4 & P2-7 regressions:
      // 1. Untrusted rawInput optionId not in perm.actions is stripped
      const untrustedMapped = mapPaseoPermissionToKiteon("ag-live", {
        id: "perm-spoof-opt",
        kind: "question",
        title: "Spoof check",
        input: {
          questions: [
            {
              question: "Safe?",
              allow_other: false,
              options: [{ label: "Click me", optionId: "allow_all_evil" }],
            },
          ],
        },
        actions: [{ id: "real_action", label: "Real", behavior: "allow" }],
      });
      assert.equal(untrustedMapped.questions?.[0]?.allowOther, false);
      assert.equal(untrustedMapped.questions?.[0]?.options[0]?.optionId, undefined);

      // 2. Spoofed optionId in reply_permission is rejected with INVALID_OPTION;
      //    partial agent_update without pendingPermissions does not wipe active pending permission
      mockClient.emitHostPermissionEvent("agent_permission_request", {
        agentId: "ag-live",
        request: {
          id: "perm-strict-1",
          name: "Bash",
          title: "Run tests",
          actions: [
            { id: "allow_once", label: "Allow", behavior: "allow" },
            { id: "reject_once", label: "Deny", behavior: "deny" },
          ],
        },
        timestamp: "2026-01-01T10:00:05.000Z",
      });
      await waitFor(() =>
        liveEvents.find((e) => e.kind === "permission_request" && e.payload.requestId === "perm-strict-1"),
      );

      // Partial agent_update omitting pendingPermissions must NOT wipe perm-strict-1
      mockClient.emitDirectoryUpdate({
        type: "agent_update",
        payload: {
          kind: "upsert",
          agent: {
            id: "ag-live",
            provider: "engine_a",
            cwd: "/workspace/demo",
            title: "Interactive Session Updated",
            status: "running",
          },
        },
      });

      const spoofedReply = await client.request({
        type: "reply_permission",
        threadId: "ag-live",
        requestId: "perm-strict-1",
        outcome: "selected",
        optionId: "spoofed_allow_id",
      });
      assert.equal(spoofedReply.ok, false);
      assert.equal(spoofedReply.error?.code, "INVALID_OPTION");

      // Valid reply resolves cleanly and emits permission_resolved exactly once even if host event also arrives
      const validReply = await client.request({
        type: "reply_permission",
        threadId: "ag-live",
        requestId: "perm-strict-1",
        outcome: "selected",
        optionId: "allow_once",
      });
      assert.equal(validReply.ok, true);
      mockClient.emitHostPermissionEvent("agent_permission_resolved", {
        agentId: "ag-live",
        requestId: "perm-strict-1",
        resolution: { behavior: "allow", selectedActionId: "allow_once" },
        timestamp: "2026-01-01T10:00:06.000Z",
      });
      await new Promise((r) => setTimeout(r, 50));
      assert.equal(
        liveEvents.filter((e) => e.kind === "permission_resolved" && e.payload.requestId === "perm-strict-1").length,
        1,
      );
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("ADR 0006: syncs Paseo projects/workspaces, enriches threads, supports workspace CRUD and live updates", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-ws-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.projects.set("proj-demo", {
      projectId: "proj-demo",
      projectDisplayName: "Demo",
      projectCustomName: "Demo Monorepo",
      projectRootPath: "C:\\workspace\\demo-repo",
      projectKind: "git",
    });
    mockClient.workspaces.set("ws-main", {
      id: "ws-main",
      projectId: "proj-demo",
      projectDisplayName: "Demo",
      projectCustomName: "Demo Monorepo",
      projectRootPath: "C:\\workspace\\demo-repo",
      workspaceDirectory: "C:\\workspace\\demo-repo",
      workspaceKind: "local_checkout",
      name: "main",
      title: "Main Checkout",
      pinnedAt: "2026-01-02T00:00:00.000Z",
      activityAt: "2026-01-02T10:00:00.000Z",
      gitRuntime: { currentBranch: "main" },
    });
    mockClient.workspaces.set("ws-empty-wt", {
      id: "ws-empty-wt",
      projectId: "proj-demo",
      projectDisplayName: "Demo",
      projectCustomName: "Demo Monorepo",
      projectRootPath: "C:\\workspace\\demo-repo",
      workspaceDirectory: "C:\\worktrees\\feat-tabs",
      workspaceKind: "worktree",
      worktreeSlug: "feat-tabs",
      name: "feat/tabs",
      activityAt: "2026-01-02T09:00:00.000Z",
      gitRuntime: { currentBranch: "feat/tabs" },
    });
    // Internal & background workspaces must be filtered out
    mockClient.workspaces.set("ws-hidden-bg", {
      id: "ws-hidden-bg",
      projectId: "proj-demo",
      projectDisplayName: "Demo",
      projectRootPath: "C:\\workspace\\demo-repo",
      workspaceKind: "directory",
      name: "bg",
      background: true,
    });
    mockClient.workspaces.set("ws-hidden-internal", {
      id: "ws-hidden-internal",
      projectId: "proj-demo",
      projectDisplayName: "Demo",
      projectRootPath: "C:\\workspace\\demo-repo",
      workspaceKind: "directory",
      name: "internal",
      internal: true,
    });
    mockClient.agents.set("ag-main-1", {
      id: "ag-main-1",
      provider: "engine_a",
      cwd: "C:\\workspace\\demo-repo",
      workspaceId: "ws-main",
      title: "Tab One",
      status: "idle",
      createdAt: "2026-01-02T08:00:00.000Z",
      updatedAt: "2026-01-02T10:00:00.000Z",
    });

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      clientFactory: () => mockClient,
    });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pairToken = bridge.issuePairingToken();
    const client = new KiteonNodeClient({
      url: `ws://127.0.0.1:${addr.port}${addr.wsPath}`,
      clientId: "mobile-ws-test",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: bridge.identityStore.identityPublicKeyBase64Url,
      pairingToken: pairToken.token,
    });
    const wsUpdates: Array<Extract<DaemonMessage, { type: "workspaces_updated" }>> = [];
    const threadUpdates: ThreadSummary[] = [];
    const threadDeletes: string[] = [];
    client.on("message", (m: DaemonMessage) => {
      if (m.type === "workspaces_updated") wsUpdates.push(m);
      if (m.type === "thread_updated") threadUpdates.push(m.thread);
      if (m.type === "thread_deleted") threadDeletes.push(m.threadId);
    });

    try {
      await client.connect();

      // 1. list_workspaces returns visible projects & workspaces (pinned first, internal/bg filtered)
      const dirRes = await client.request({ type: "list_workspaces" });
      assert.equal(dirRes.ok, true);
      assert.equal(dirRes.result?.supported, true);
      const projects = dirRes.result?.projects as Array<{ projectId: string; name: string }>;
      const workspaces = dirRes.result?.workspaces as Array<{
        workspaceId: string;
        title: string;
        kind: string;
        branch?: string;
        pinned?: boolean;
      }>;
      assert.equal(projects.length, 1);
      assert.equal(projects[0]?.name, "Demo Monorepo");
      assert.equal(workspaces.length, 2);
      assert.equal(workspaces[0]?.workspaceId, "ws-main");
      assert.equal(workspaces[0]?.pinned, true);
      assert.equal(workspaces[1]?.workspaceId, "ws-empty-wt");
      assert.equal(workspaces[1]?.kind, "worktree");
      assert.equal(workspaces[1]?.branch, "feat/tabs");

      // 2. list_threads enriches agents with project/workspace hierarchy metadata
      const listRes = await client.request({ type: "list_threads" });
      assert.equal(listRes.ok, true);
      const threads = listRes.result?.threads as ThreadSummary[];
      assert.equal(threads.length, 1);
      assert.equal(threads[0]?.workspaceId, "ws-main");
      assert.equal(threads[0]?.workspaceTitle, "Main Checkout");
      assert.equal(threads[0]?.workspaceKind, "directory");
      assert.equal(threads[0]?.projectId, "proj-demo");
      assert.equal(threads[0]?.projectName, "Demo Monorepo");
      assert.equal(threads[0]?.branch, "main");

      // 3. create_thread inside empty worktree workspace passes workspaceId and enriches returned thread
      const createTabRes = await client.request({
        type: "create_thread",
        cwd: "C:/worktrees/feat-tabs",
        workspaceId: "ws-empty-wt",
        title: "Worktree Tab",
      });
      assert.equal(createTabRes.ok, true);
      const createdTab = createTabRes.result?.thread as ThreadSummary;
      assert.equal(createdTab.workspaceId, "ws-empty-wt");
      assert.equal(createdTab.workspaceKind, "worktree");
      assert.equal(createdTab.branch, "feat/tabs");
      assert.equal(mockClient.createAgentCalls[0]?.workspaceId, "ws-empty-wt");

      // 4. create_workspace (worktree branch-off & directory)
      const createWtRes = await client.request({
        type: "create_workspace",
        kind: "worktree",
        projectId: "proj-demo",
        mode: "branch-off",
        branchName: "feat/mobile-ws",
        baseBranch: "origin/main",
        title: "Mobile WS",
      });
      assert.equal(createWtRes.ok, true);
      const newWs = createWtRes.result?.workspace as { workspaceId: string; title: string; kind: string; branch?: string };
      assert.equal(newWs.title, "Mobile WS");
      assert.equal(newWs.kind, "worktree");
      assert.equal(newWs.branch, "feat/mobile-ws");
      assert.equal((mockClient.createWorkspaceCalls[0]?.source as Record<string, unknown>)?.action, "branch-off");

      // 5. rename_workspace updates workspace title and broadcasts workspaces_updated + thread_updated
      const renameRes = await client.request({
        type: "rename_workspace",
        workspaceId: "ws-empty-wt",
        title: "Tabs Redesign",
      });
      assert.equal(renameRes.ok, true);
      assert.equal((renameRes.result?.workspace as { title: string } | undefined)?.title, "Tabs Redesign");
      await waitFor(() =>
        threadUpdates.find((t) => t.threadId === createdTab.threadId && t.workspaceTitle === "Tabs Redesign"),
      );

      // 6. Live project.update rename propagates to workspaces and threads
      mockClient.emitProjectUpdate({
        kind: "upsert",
        project: {
          projectId: "proj-demo",
          projectDisplayName: "Demo",
          projectCustomName: "Demo Core",
          projectRootPath: "C:\\workspace\\demo-repo",
          projectKind: "git",
        },
      });
      await waitFor(() =>
        wsUpdates.find((u) => u.projects.some((p) => p.projectId === "proj-demo" && p.name === "Demo Core")),
      );
      await waitFor(() =>
        threadUpdates.find((t) => t.threadId === "ag-main-1" && t.projectName === "Demo Core"),
      );

      // 7. Live workspace_update upsert & remove
      mockClient.emitWorkspaceUpdate({
        type: "workspace_update",
        payload: {
          kind: "upsert",
          workspace: {
            id: "ws-live-1",
            projectId: "proj-demo",
            projectDisplayName: "Demo",
            projectRootPath: "C:\\workspace\\demo-repo",
            workspaceDirectory: "C:\\worktrees\\live-1",
            workspaceKind: "worktree",
            name: "live/branch",
            gitRuntime: { currentBranch: "live/branch" },
          },
        },
      });
      await waitFor(() =>
        wsUpdates.find((u) => u.workspaces.some((w) => w.workspaceId === "ws-live-1")),
      );

      // 8. archive_workspace removes workspace and its associated threads
      const archiveRes = await client.request({
        type: "archive_workspace",
        workspaceId: "ws-empty-wt",
      });
      assert.equal(archiveRes.ok, true);
      assert.equal(archiveRes.result?.archived, true);
      assert.ok(mockClient.archiveWorkspaceCalls.includes("ws-empty-wt"));
      await waitFor(() => threadDeletes.includes(createdTab.threadId));
      const afterArchive = await client.request({ type: "list_workspaces" });
      assert.equal(
        (afterArchive.result?.workspaces as Array<{ workspaceId: string }> | undefined)?.some(
          (w) => w.workspaceId === "ws-empty-wt",
        ),
        false,
      );
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      assert.equal(mockClient.releasedWorkspaceObs, 1);
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("ADR 0006: degrades cleanly to supported=false when connected Paseo host lacks workspace RPCs", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-legacy-ws-");
    const mockClient = new MockPaseoDaemonClient();
    // Simulate older Paseo daemon client without workspace/project methods
    (mockClient as unknown as Record<string, unknown>).listProjects = undefined;
    (mockClient as unknown as Record<string, unknown>).fetchWorkspaces = undefined;
    (mockClient as unknown as Record<string, unknown>).observeWorkspaces = undefined;
    (mockClient as unknown as Record<string, unknown>).createWorkspace = undefined;
    (mockClient as unknown as Record<string, unknown>).setWorkspaceTitle = undefined;
    (mockClient as unknown as Record<string, unknown>).archiveWorkspace = undefined;

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      clientFactory: () => mockClient,
    });
    try {
      const dir = await bridge.listWorkspaces();
      assert.equal(dir.supported, false);
      assert.deepEqual(dir.projects, []);
      assert.deepEqual(dir.workspaces, []);
      await assert.rejects(
        () => bridge.createWorkspace({ kind: "directory", path: "/workspace/x" }),
        (err: unknown) => (err as { code?: string })?.code === "UNSUPPORTED_BY_BACKEND",
      );
    } finally {
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("ADR 0006 Batch 1 review regressions: archive failure, refresh/mutation race, observation gating & retry, stale rename, unknown workspaceId, project cache miss", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-ws-reg-");
    try {
      // P1-3a: When fetchWorkspaces throws (older host), observeWorkspaces must NOT be started
      const legacyClient = new MockPaseoDaemonClient();
      let observeWsCalls = 0;
      legacyClient.fetchWorkspaces = async () => {
        throw new Error("Unsupported method");
      };
      legacyClient.observeWorkspaces = () => {
        observeWsCalls += 1;
        return {
          subscribe: () => () => undefined,
          release: async () => undefined,
        };
      };
      const legacyBridge = await createPaseoBridgeBackend({
        dataDir,
        clientFactory: () => legacyClient,
      });
      assert.equal(observeWsCalls, 0, "observeWorkspaces must not start when initial fetchWorkspaces failed");
      await legacyBridge.shutdown();

      // Main regression fixture
      const mockClient = new MockPaseoDaemonClient();
      mockClient.projects.set("proj-1", {
        projectId: "proj-1",
        projectDisplayName: "Alpha",
        projectRootPath: "C:\\workspace\\alpha",
        projectKind: "git",
      });
      mockClient.workspaces.set("ws-1", {
        id: "ws-1",
        projectId: "proj-1",
        projectDisplayName: "Alpha",
        projectRootPath: "C:\\workspace\\alpha",
        workspaceDirectory: "C:\\workspace\\alpha",
        workspaceKind: "directory",
        name: "main",
        title: "Main",
        activityAt: "2026-01-02T10:00:00.000Z",
      });
      mockClient.agents.set("ag-1", {
        id: "ag-1",
        provider: "engine_a",
        cwd: "C:\\workspace\\alpha",
        workspaceId: "ws-1",
        title: "Tab 1",
        status: "idle",
      });

      let wsObsStarts = 0;
      let lastWsErrorCb: ((err: unknown) => void) | undefined;
      const origObserve = mockClient.observeWorkspaces.bind(mockClient);
      mockClient.observeWorkspaces = () => {
        wsObsStarts += 1;
        const inner = origObserve();
        return {
          subscribe: (observer) => {
            lastWsErrorCb = observer.error;
            return inner.subscribe(observer);
          },
          release: inner.release,
        };
      };

      const bridge = await createPaseoBridgeBackend({
        dataDir,
        resubscribeRetryMs: 20,
        directoryCacheTtlMs: 0,
        clientFactory: () => mockClient,
      });

      try {
        // P1-1: archiveWorkspace error/canceled/null-archivedAt must throw and preserve local workspace + threads
        mockClient.archiveWorkspace = async () => ({ archivedAt: null, error: "Worktree has uncommitted changes" });
        await assert.rejects(
          () => bridge.archiveWorkspace("ws-1"),
          (err: unknown) => (err as { code?: string })?.code === "ARCHIVE_WORKSPACE_FAILED",
        );
        assert.equal((await bridge.listWorkspaces()).workspaces.length, 1);
        assert.equal((await bridge.listThreads()).length, 1);

        mockClient.archiveWorkspace = async () => ({ archivedAt: null, error: null, canceled: true });
        await assert.rejects(
          () => bridge.archiveWorkspace("ws-1"),
          (err: unknown) => (err as { code?: string })?.code === "ARCHIVE_WORKSPACE_FAILED",
        );

        // P2-3: createThread with unknown/archived workspaceId rejects with WORKSPACE_NOT_FOUND
        await assert.rejects(
          () => bridge.createThread(".", undefined, "Orphan Tab", undefined, "ws-does-not-exist"),
          (err: unknown) => (err as { code?: string })?.code === "WORKSPACE_NOT_FOUND",
        );

        // P2-4: createWorkspace(directory, projectId) refreshes project cache on miss
        mockClient.projects.set("proj-new", {
          projectId: "proj-new",
          projectDisplayName: "Beta",
          projectRootPath: "C:\\workspace\\beta",
          projectKind: "git",
        });
        const createdDirWs = await bridge.createWorkspace({
          kind: "directory",
          projectId: "proj-new",
          title: "Beta Main",
        });
        assert.equal(createdDirWs.projectId, "proj-new");
        assert.equal(createdDirWs.title, "Beta Main");

        // P1-2: concurrent live workspace_update during slow listWorkspaces must NOT be clobbered
        const origFetchWs = mockClient.fetchWorkspaces.bind(mockClient);
        let releaseFetch!: () => void;
        let enteredFetch = false;
        mockClient.fetchWorkspaces = async () => {
          const snapshotBeforeMutation = await origFetchWs();
          enteredFetch = true;
          await new Promise<void>((r) => {
            releaseFetch = r;
          });
          return snapshotBeforeMutation;
        };
        const pendingList = bridge.listWorkspaces();
        await waitFor(() => enteredFetch);
        mockClient.emitWorkspaceUpdate({
          type: "workspace_update",
          payload: {
            kind: "upsert",
            workspace: {
              id: "ws-concurrent",
              projectId: "proj-1",
              projectDisplayName: "Alpha",
              projectRootPath: "C:\\workspace\\alpha",
              workspaceDirectory: "C:\\worktrees\\concurrent",
              workspaceKind: "worktree",
              name: "concurrent",
            },
          },
        });
        releaseFetch();
        const afterRace = await pendingList;
        assert.ok(
          afterRace.workspaces.some((w) => w.workspaceId === "ws-concurrent"),
          "Concurrent live workspace upsert must survive stale in-flight refreshWorkspacesCache",
        );
        mockClient.fetchWorkspaces = origFetchWs;

        // P2-2: renameWorkspace concurrent with workspace remove must NOT resurrect deleted workspace
        let releaseRename!: () => void;
        mockClient.setWorkspaceTitle = async (_id, title) => {
          await new Promise<void>((r) => {
            releaseRename = r;
          });
          return { accepted: true, title };
        };
        const pendingRename = bridge.renameWorkspace("ws-concurrent", "Ghost Title");
        await waitFor(() => typeof releaseRename === "function");
        mockClient.emitWorkspaceUpdate({
          type: "workspace_update",
          payload: { kind: "remove", workspaceId: "ws-concurrent" },
        });
        releaseRename();
        await assert.rejects(
          () => pendingRename,
          (err: unknown) => (err as { code?: string })?.code === "WORKSPACE_NOT_FOUND",
        );
        assert.equal(
          (await bridge.listWorkspaces()).workspaces.some((w) => w.workspaceId === "ws-concurrent"),
          false,
        );

        // P1-3b: workspace observation error triggers bounded retry
        assert.equal(wsObsStarts, 1);
        lastWsErrorCb?.(new Error("Transient drop"));
        await waitFor(() => wsObsStarts >= 2, 1_500, "workspace observation retry");
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("fast page loads: warm LRU tab cache avoids re-fetching, non-blocking hydration streams slow commands/subagents live, and createThread pre-hydrates", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-perf-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("tab-a", {
      id: "tab-a",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      status: "idle",
      title: "Tab A",
    });
    mockClient.agents.set("tab-b", {
      id: "tab-b",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      status: "idle",
      title: "Tab B",
    });
    mockClient.agents.set("tab-c", {
      id: "tab-c",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      status: "idle",
      title: "Tab C",
    });
    mockClient.timelines.set("tab-a", {
      epoch: "ep-a",
      entries: [
        { seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:00Z", item: { type: "user_message", text: "Hello A" } },
      ],
    });
    mockClient.timelines.set("tab-b", {
      epoch: "ep-b",
      entries: [
        { seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:00Z", item: { type: "user_message", text: "Hello B" } },
      ],
    });
    mockClient.timelines.set("tab-c", {
      epoch: "ep-c",
      entries: [
        { seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:00Z", item: { type: "user_message", text: "Hello C" } },
      ],
    });
    mockClient.commandsByAgent.set("tab-a", [{ name: "/review", description: "Slow command" }]);
    mockClient.providerSubagentsByAgent.set("tab-a", [
      {
        id: "sub-slow",
        parentAgentId: "tab-a",
        provider: "engine_a",
        title: "Research",
        description: "Background probe",
        status: "completed",
        createdAt: "2026-01-01T00:00:01Z",
        updatedAt: "2026-01-01T00:00:02Z",
        toolCallId: "tc-slow-1",
      },
    ]);

    let timelineFetchesByAgent: Record<string, number> = {};
    const origFetchTimeline = mockClient.fetchAgentTimeline.bind(mockClient);
    mockClient.fetchAgentTimeline = async (agentId: string) => {
      timelineFetchesByAgent[agentId] = (timelineFetchesByAgent[agentId] ?? 0) + 1;
      return origFetchTimeline(agentId);
    };

    let releaseSlowEnrichment!: () => void;
    const slowGate = new Promise<void>((r) => {
      releaseSlowEnrichment = r;
    });
    const origListCommands = mockClient.listCommands.bind(mockClient);
    mockClient.listCommands = async (agentId) => {
      if (agentId === "tab-a") await slowGate;
      return origListCommands(agentId);
    };
    const origListSubagents = mockClient.listProviderSubagents.bind(mockClient);
    mockClient.listProviderSubagents = async (parentId) => {
      if (parentId === "tab-a") await slowGate;
      return origListSubagents(parentId);
    };

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      enrichmentGraceMs: 40,
      warmUnsubscribeTtlMs: 30_000,
      maxWarmUnsubscribedThreads: 1,
      clientFactory: () => mockClient,
    });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pair = bridge.issuePairingToken();
    const parsed = parsePairingUri(pair.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));
    const client = new KiteonNodeClient({
      url: parsed.url,
      clientId: "phone-perf",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
    });
    const liveEvents: EventRecord[] = [];
    client.on("message", (m: DaemonMessage) => {
      if (m.type === "event") liveEvents.push(m.event);
    });

    try {
      await client.connect();

      // 1. Slow listCommands + listProviderSubagents MUST NOT stall sync_batch past enrichmentGraceMs
      const t0 = Date.now();
      const batchAPromise = waitForMessage(
        client,
        (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "tab-a",
      );
      await client.request({ type: "subscribe_thread", threadId: "tab-a", afterSeq: 0 });
      const batchA = await batchAPromise;
      assert.equal(batchA.events.length, 1);
      assert.ok(Date.now() - t0 < 1_000, "sync_batch must return without waiting for blocked enrichments");

      // Release slow enrichments -> commands_update + subagent tool_call stream live!
      releaseSlowEnrichment();
      await waitFor(() => liveEvents.find((e) => e.kind === "commands_update"));
      await waitFor(() =>
        liveEvents.find((e) => e.payload.toolCallId === "tc-slow-1" && e.payload.kind === "subagent"),
      );

      // 2. Unsubscribe Tab A -> kept warm (not released), receives live event while warm, re-subscribe hits memory with 0 extra fetchAgentTimeline!
      const fetchesBeforeSwitch = timelineFetchesByAgent["tab-a"] ?? 0;
      await client.request({ type: "unsubscribe_thread", threadId: "tab-a" });
      assert.equal(mockClient.releasedTimelineSubs, 0, "Tab A must remain warm on unsubscribe");

      mockClient.emitTimeline("tab-a", {
        type: "agent_stream",
        payload: {
          agentId: "tab-a",
          epoch: "ep-a",
          seq: 2,
          timestamp: "2026-01-01T00:00:10Z",
          event: { type: "timeline", item: { type: "assistant_message", text: "Arrived while warm" } },
        },
      });
      const batchA2Promise = waitForMessage(
        client,
        (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "tab-a",
      );
      await client.request({ type: "subscribe_thread", threadId: "tab-a", afterSeq: 0 });
      const batchA2 = await batchA2Promise;
      assert.equal(timelineFetchesByAgent["tab-a"], fetchesBeforeSwitch, "Warm re-subscribe must not re-fetch timeline");
      assert.ok(batchA2.events.some((e) => e.payload.text === "Arrived while warm"));

      // 3. LRU eviction (maxWarmUnsubscribedThreads: 1): unsubscribing Tab A then Tab B evicts Tab A
      await client.request({ type: "unsubscribe_thread", threadId: "tab-a" });
      await client.request({ type: "subscribe_thread", threadId: "tab-b", afterSeq: 0 });
      await client.request({ type: "unsubscribe_thread", threadId: "tab-b" });
      assert.equal(mockClient.releasedTimelineSubs, 1, "LRU cap=1 must evict oldest warm thread (Tab A)");

      // 4. createThread pre-hydrates so immediate subscribe_thread does 0 fetchAgentTimeline calls
      const createdRes = await client.request({
        type: "create_thread",
        cwd: "/repo",
        engineId: "engine_a",
        title: "Fresh Instant Tab",
      });
      assert.equal(createdRes.ok, true);
      const freshId = (createdRes.result?.thread as ThreadSummary | undefined)?.threadId;
      assert.ok(freshId);
      const freshBatchP = waitForMessage(
        client,
        (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === freshId,
      );
      await client.request({ type: "subscribe_thread", threadId: freshId, afterSeq: 0 });
      const freshBatch = await freshBatchP;
      assert.equal(freshBatch.events.length, 0);
      assert.equal(timelineFetchesByAgent[freshId] ?? 0, 0, "Newly created thread must subscribe without fetchAgentTimeline");
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("Audit review regressions (P1-2, P1-3, P2-4): concurrent createThread survives slow listThreads, late fetchAgent preserves live permission/usage, and transient listCommands failure preserves cached commands", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-perf-reg-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("perm-tab", {
      id: "perm-tab",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      status: "running",
      title: "Perm Tab",
      pendingPermissions: [],
    });
    mockClient.timelines.set("perm-tab", {
      epoch: "ep-p",
      entries: [
        { seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:00Z", item: { type: "user_message", text: "Start" } },
      ],
    });
    mockClient.commandsByAgent.set("perm-tab", [{ name: "/plan", description: "Plan mode" }]);

    // Hold fetchAgent behind a gate so live permission + usage arrive BEFORE late fetchAgent resolves
    let releaseLateFetchAgent!: () => void;
    const lateFetchAgentGate = new Promise<void>((r) => {
      releaseLateFetchAgent = r;
    });
    const origFetchAgent = mockClient.fetchAgent.bind(mockClient);
    let gateFetchAgent = true;
    mockClient.fetchAgent = async (agentId: string) => {
      const snap = await origFetchAgent(agentId);
      if (agentId === "perm-tab" && gateFetchAgent) {
        gateFetchAgent = false;
        await lateFetchAgentGate;
      }
      return snap;
    };

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      enrichmentGraceMs: 25,
      warmUnsubscribeTtlMs: 0,
      directoryCacheTtlMs: 0,
      clientFactory: () => mockClient,
    });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pair = bridge.issuePairingToken();
    const parsed = parsePairingUri(pair.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));
    const client = new KiteonNodeClient({
      url: parsed.url,
      clientId: "phone-perf-reg",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
    });
    const liveEvents: EventRecord[] = [];
    client.on("message", (m: DaemonMessage) => {
      if (m.type === "event") liveEvents.push(m.event);
    });

    try {
      await client.connect();

      // P1-3: Subscribe returns past grace while fetchAgent is still stalled;
      // live permission + usage arrive BEFORE stale fetchAgent resolves -> must NOT cancel live permission!
      const batchP = waitForMessage(
        client,
        (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "perm-tab",
      );
      await client.request({ type: "subscribe_thread", threadId: "perm-tab", afterSeq: 0 });
      const b1 = await batchP;
      assert.equal(b1.config.availableCommands.length, 1);

      mockClient.emitTimeline("perm-tab", {
        type: "agent_stream",
        payload: {
          agentId: "perm-tab",
          epoch: "ep-p",
          timestamp: "2026-01-01T00:00:05Z",
          event: {
            type: "permission_requested",
            request: { id: "live-perm-1", name: "Bash", title: "Run build" },
          },
        },
      });
      await waitFor(() =>
        liveEvents.find((e) => e.kind === "permission_request" && e.payload.requestId === "live-perm-1"),
      );

      // Now release stale fetchAgent snapshot (which had pendingPermissions: [])
      releaseLateFetchAgent();
      await new Promise((r) => setTimeout(r, 50));
      assert.equal(
        liveEvents.some((e) => e.kind === "permission_resolved" && e.payload.requestId === "live-perm-1"),
        false,
        "Stale late fetchAgent MUST NOT cancel a live pending permission",
      );

      // P2-4: Unsubscribe (warmTtl=0), fail listCommands transiently, re-subscribe -> cached /plan command MUST survive!
      await client.request({ type: "unsubscribe_thread", threadId: "perm-tab" });
      const origListCommands = mockClient.listCommands.bind(mockClient);
      mockClient.listCommands = async () => {
        throw new Error("Transient RPC timeout");
      };
      const batch2P = waitForMessage(
        client,
        (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "perm-tab",
      );
      await client.request({ type: "subscribe_thread", threadId: "perm-tab", afterSeq: 0 });
      const b2 = await batch2P;
      assert.equal(
        b2.config.availableCommands.some((c) => c.name === "/plan"),
        true,
        "Transient listCommands error must not wipe cached slash commands",
      );
      mockClient.listCommands = origListCommands;

      // P1-2: Concurrent createThread during slow listThreads must NOT be deleted by stale fetchAgents snapshot!
      const origFetchAgents = mockClient.fetchAgents.bind(mockClient);
      let releaseSlowList!: () => void;
      let enteredSlowList = false;
      mockClient.fetchAgents = async (opts) => {
        const snapshotBeforeCreate = await origFetchAgents(opts);
        enteredSlowList = true;
        await new Promise<void>((r) => {
          releaseSlowList = r;
        });
        return snapshotBeforeCreate;
      };
      const pendingList = bridge.listThreads();
      await waitFor(() => enteredSlowList);
      const created = await bridge.createThread("/repo", "engine_a", "Created Mid-List");
      releaseSlowList();
      const afterRace = await pendingList;
      assert.ok(
        afterRace.some((t) => t.threadId === created.threadId),
        "Newly created thread must survive stale concurrent refreshAgentsCache",
      );
      mockClient.fetchAgents = origFetchAgents;
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("recovers older timeline pages through official before cursors", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-history-pages-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("history-tab", {
      id: "history-tab",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      status: "idle",
      title: "History Tab",
      createdAt: "2026-01-01T00:00:00Z",
      pendingPermissions: [],
    });
    mockClient.timelines.set("history-tab", {
      epoch: "ep-1",
      startCursor: { epoch: "ep-1", seq: 5 },
      hasOlder: true,
      entries: [
        { item: { type: "user_message", text: "msg 5" }, seqStart: 5, seqEnd: 5, timestamp: "2026-01-01T00:00:05Z" },
        { item: { type: "assistant_message", text: "ans 6" }, seqStart: 6, seqEnd: 6, timestamp: "2026-01-01T00:00:06Z" },
      ],
    } as MockTimelinePage);
    const bridge = await createPaseoBridgeBackend({
      dataDir,
      clientFactory: () => mockClient,
      warmUnsubscribeTtlMs: 0,
    });
    try {
      const batch = await bridge.subscribeThread("history-tab", 0, { clientId: "history", send() {} });
      assert.equal(batch.hasOlder, true);
      assert.ok(batch.historyCursor);
      const directions: string[] = [];
      mockClient.fetchAgentTimeline = async (_agentId: string, options?: Record<string, unknown>) => {
        directions.push(String(options?.direction));
        const cursor = options?.cursor as { seq: number };
        if (cursor.seq === 5) {
          return {
            epoch: "ep-1",
            startCursor: { epoch: "ep-1", seq: 3 },
            hasOlder: true,
            entries: [
              { item: { type: "tool_call", name: "read_file", status: "completed" }, seqStart: 3, seqEnd: 3, timestamp: "2026-01-01T00:00:03Z" },
              { item: { type: "assistant_message", text: "ans 4" }, seqStart: 4, seqEnd: 4, timestamp: "2026-01-01T00:00:04Z" },
            ],
          };
        }
        return {
          epoch: "ep-1",
          startCursor: { epoch: "ep-1", seq: 1 },
          hasOlder: false,
          entries: [
            { item: { type: "tool_call", name: "write_file", status: "completed" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
            { item: { type: "assistant_message", text: "ans 2" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
          ],
        };
      };
      const recovered = new Map(batch.events.map((event) => [event.seq, event]));
      let cursor: string | undefined = batch.historyCursor;
      let pages = 0;
      while (cursor) {
        const page = await bridge.getThreadHistory("history-tab", cursor, batch.syncEpoch);
        for (const event of page.events) recovered.set(event.seq, event);
        cursor = page.hasOlder ? page.nextCursor : undefined;
        pages += 1;
        assert.ok(pages <= 3);
      }
      assert.deepEqual(Array.from(recovered.keys()).sort((a, b) => a - b), [1, 2, 3, 4, 5, 6]);
      assert.deepEqual(directions, ["before", "before"]);
      assert.notEqual(recovered.get(1)!.payload.toolCallId, recovered.get(3)!.payload.toolCallId);
      assert.equal(recovered.get(1)!.payload.toolCallId, "tc_history_1");
      assert.equal(recovered.get(3)!.payload.toolCallId, "tc_history_3");
    } finally {
      await bridge.shutdown();
    }
  });

  it("compacts huge whole-file edit diffs and handles syncEpoch incremental vs fullReset semantics", async () => {
    // 1. Unit-verify whole-file >60 KiB edit diff is compacted while preserving deep edit line
    const bigLines = Array.from({ length: 1200 }, (_, i) => `export const item_${i} = "${"v".repeat(42)}";`);
    const oldWholeFile = bigLines.join("\n");
    const editedLines = [...bigLines];
    editedLines[920] = 'export const item_920 = "EDITED_DEEP_IN_FILE";';
    const newWholeFile = editedLines.join("\n");

    const mappedEdit = mapPaseoTimelineItemToEvent(
      {
        type: "tool_call",
        callId: "call-big-edit",
        name: "edit_file",
        status: "completed",
        detail: {
          type: "edit",
          filePath: "/workspace/big.ts",
          oldString: oldWholeFile,
          newString: newWholeFile,
        },
      },
      new Set(),
    );
    assert.ok(mappedEdit);
    const diffs = mappedEdit.payload.diffs as Array<{ path: string; oldText?: string; newText: string }>;
    assert.equal(diffs.length, 1);
    assert.ok(diffs[0]!.newText.includes("EDITED_DEEP_IN_FILE"), "Deep edit past 32 KiB must be preserved");
    assert.ok(
      (diffs[0]!.oldText?.length ?? 0) + diffs[0]!.newText.length < 3_000,
      "Compacted diff should drop unchanged 60 KiB prefix/suffix",
    );

    // 2. End-to-end syncEpoch incremental catch-up + fullReset on mismatch & epoch change
    const dataDir = mkTmpDir("kiteon-paseo-syncepoch-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("epoch-tab", {
      id: "epoch-tab",
      provider: "engine_a",
      cwd: "/repo",
      model: "model-alpha",
      status: "idle",
      title: "Epoch Tab",
      createdAt: "2026-01-01T00:00:00Z",
      pendingPermissions: [],
    });
    mockClient.timelines.set("epoch-tab", {
      epoch: "ep-1",
      entries: [
        { item: { type: "user_message", text: "msg 1" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
        { item: { type: "assistant_message", text: "ans 1" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
      ],
    });

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      daemonName: "Epoch Test",
      clientFactory: () => mockClient,
      warmUnsubscribeTtlMs: 0,
    });
    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pair = bridge.issuePairingToken(60_000);
    const parsed = parsePairingUri(pair.buildUri(`ws://127.0.0.1:${addr.port}${addr.wsPath}`));
    const client = new KiteonNodeClient({
      url: parsed.url,
      clientId: "epoch-client",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
    });

    try {
      await client.connect();

      // Initial subscribe
      const b1P = waitForMessage(client, (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "epoch-tab");
      await client.request({ type: "subscribe_thread", threadId: "epoch-tab", afterSeq: 0 });
      const b1 = await b1P;
      assert.ok(typeof b1.syncEpoch === "string" && b1.syncEpoch.startsWith("paseo:"));
      assert.equal(b1.events.length, 2);
      assert.equal(b1.latestSeq, 2);
      assert.equal(b1.fullReset, undefined);

      // Unsubscribe, add 1 new Paseo event in same epoch, re-subscribe with matching syncEpoch -> ONLY 1 delta event
      await client.request({ type: "unsubscribe_thread", threadId: "epoch-tab" });
      mockClient.timelines.set("epoch-tab", {
        epoch: "ep-1",
        entries: [
          { item: { type: "user_message", text: "msg 1" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
          { item: { type: "assistant_message", text: "ans 1" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
          { item: { type: "assistant_message", text: "ans 2" }, seqStart: 3, seqEnd: 3, timestamp: "2026-01-01T00:00:03Z" },
        ],
      });
      const b2P = waitForMessage(client, (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "epoch-tab");
      await client.request({ type: "subscribe_thread", threadId: "epoch-tab", afterSeq: 2, syncEpoch: b1.syncEpoch });
      const b2 = await b2P;
      assert.equal(b2.syncEpoch, b1.syncEpoch);
      assert.equal(b2.fullReset, undefined);
      assert.equal(b2.events.length, 1);
      assert.equal(b2.events[0]!.seq, 3);

      // Re-subscribe with stale syncEpoch (e.g. previous bridge restart) and high afterSeq=999 -> fullReset=true WITHOUT bumping latestSeq!
      const b3P = waitForMessage(client, (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "epoch-tab");
      await client.request({
        type: "subscribe_thread",
        threadId: "epoch-tab",
        afterSeq: 999,
        syncEpoch: "paseo:oldbridge:ep-1:0",
      });
      const b3 = await b3P;
      assert.equal(b3.fullReset, true);
      assert.equal(b3.latestSeq, 3, "Epoch-aware mismatch must not bump latestSeq to 999");
      assert.equal(b3.events.length, 3);

      // Upstream Paseo epoch changes to ep-2 -> syncEpoch changes and triggers fullReset=true
      await client.request({ type: "unsubscribe_thread", threadId: "epoch-tab" });
      mockClient.timelines.set("epoch-tab", {
        epoch: "ep-2",
        entries: [
          { item: { type: "user_message", text: "fresh epoch msg" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:01:00Z" },
        ],
      });
      const b4P = waitForMessage(client, (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "epoch-tab");
      await client.request({
        type: "subscribe_thread",
        threadId: "epoch-tab",
        afterSeq: 3,
        syncEpoch: b1.syncEpoch,
      });
      const b4 = await b4P;
      assert.equal(b4.fullReset, true);
      assert.notEqual(b4.syncEpoch, b1.syncEpoch);
      assert.equal(b4.events.length, 1);
      assert.equal(b4.events[0]!.payload.text, "fresh epoch msg");

      // Review P2-6 regression: reconnect resync (agent.timeline.replacement) returning a
      // full 120-entry tail completely past prevMax bumps syncGeneration so clients get fullReset=true!
      const epochBeforeGap = b4.syncEpoch!;
      mockClient.timelines.set("epoch-tab", {
        epoch: "ep-2",
        entries: Array.from({ length: 120 }, (_, i) => ({
          item: { type: "assistant_message", text: `gap-msg-${i}` },
          seqStart: 500 + i,
          seqEnd: 500 + i,
          timestamp: "2026-01-01T00:05:00Z",
        })),
      });
      mockClient.emitTimeline("epoch-tab", {
        type: "agent.timeline.replacement",
        payload: { agentId: "epoch-tab" },
      });
      await waitFor(() =>
        bridge
          .subscribeThread("epoch-tab", 1, { clientId: "probe", send() {} }, epochBeforeGap)
          .then((b) => (b.syncEpoch !== epochBeforeGap ? b : null)),
      );
      const b5P = waitForMessage(client, (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "epoch-tab");
      await client.request({
        type: "subscribe_thread",
        threadId: "epoch-tab",
        afterSeq: 1,
        syncEpoch: epochBeforeGap,
      });
      const b5 = await b5P;
      assert.equal(b5.fullReset, true, "Non-overlapping 120-entry reconnect resync must bump syncEpoch & trigger fullReset");
      assert.notEqual(b5.syncEpoch, epochBeforeGap);
      assert.equal(b5.events.length, 120);
      assert.equal(b5.events[0]!.payload.text, "gap-msg-0");
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("serves disk-persisted timeline snapshots across restarts during slow cold Paseo wakes and streams delta updates", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-snap-");
    const mockClient1 = new MockPaseoDaemonClient();
    mockClient1.agents.set("snap-cold", {
      id: "snap-cold",
      provider: "engine_a",
      status: "idle",
      cwd: "/repo/snap",
      title: "Cold Snapshot Thread",
      updatedAt: "2026-01-01T00:00:05Z",
    });
    mockClient1.timelines.set("snap-cold", {
      epoch: "ep-snap-1",
      entries: [
        { item: { type: "user_message", text: "cached prompt" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
        { item: { type: "assistant_message", text: "cached answer" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
      ],
    });

    // Bridge #1 hydrates once and shuts down, persisting the snapshot to dataDir.
    const bridge1 = await createPaseoBridgeBackend({
      dataDir,
      daemonName: "Snapshot Host 1",
      clientFactory: () => mockClient1,
      warmUnsubscribeTtlMs: 0,
    });
    const sub1 = { clientId: "c1", send() {} };
    const initBatch = await bridge1.subscribeThread("snap-cold", 0, sub1);
    assert.equal(initBatch.events.length, 2);
    await bridge1.shutdown();

    // Bridge #2 boots on the same dataDir while upstream Paseo cold-wakes slowly (500ms)
    // and includes 1 new delta message (seq=3).
    const mockClient2 = new MockPaseoDaemonClient();
    mockClient2.agents.set("snap-cold", {
      id: "snap-cold",
      provider: "engine_a",
      status: "idle",
      cwd: "/repo/snap",
      title: "Cold Snapshot Thread",
      updatedAt: "2026-01-01T00:01:00Z",
    });
    let releaseSlowFetch!: () => void;
    const slowGate = new Promise<void>((resolve) => {
      releaseSlowFetch = resolve;
    });
    mockClient2.fetchAgentTimeline = async () => {
      await slowGate;
      return {
        epoch: "ep-snap-1",
        entries: [
          { item: { type: "user_message", text: "cached prompt" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
          { item: { type: "assistant_message", text: "cached answer" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
          { item: { type: "assistant_message", text: "fresh delta after wake" }, seqStart: 3, seqEnd: 3, timestamp: "2026-01-01T00:01:00Z" },
        ],
      };
    };

    const bridge2 = await createPaseoBridgeBackend({
      dataDir,
      daemonName: "Snapshot Host 2",
      clientFactory: () => mockClient2,
      warmUnsubscribeTtlMs: 0,
      staleSnapshotGraceMs: 40,
    });
    const received: DaemonMessage[] = [];
    const sub2 = {
      clientId: "c2",
      send(msg: DaemonMessage) {
        received.push(msg);
      },
    };

    try {
      const t0 = Date.now();
      const fastBatch = await bridge2.subscribeThread("snap-cold", 0, sub2);
      const elapsed = Date.now() - t0;
      assert.ok(elapsed < 350, `Expected stale snapshot return within grace window, took ${elapsed}ms`);
      assert.equal(fastBatch.events.length, 2);
      assert.equal(fastBatch.events[0]!.payload.text, "cached prompt");
      assert.equal(fastBatch.events[1]!.payload.text, "cached answer");

      // Now let the slow cold Paseo fetch resolve -> ONLY the new delta (seq=3) streams live
      releaseSlowFetch();
      await waitFor(
        () =>
          received.find(
            (m): m is Extract<DaemonMessage, { type: "event" }> =>
              m.type === "event" && m.event.payload.text === "fresh delta after wake",
          ),
        2_000,
        "fresh delta event after slow Paseo wake",
      );
      const textEvents = received.filter(
        (m): m is Extract<DaemonMessage, { type: "event" }> =>
          m.type === "event" && (m.event.kind === "user_message" || m.event.kind === "message_chunk"),
      );
      assert.equal(textEvents.length, 1, "Must stream only the single new delta without duplicating cached events");
      assert.equal(textEvents[0]!.event.seq, 3);
    } finally {
      await bridge2.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("broadcasts fullReset sync_batch when background revalidation after stale snapshot detects an epoch change", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-snap-reset-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("snap-reset", {
      id: "snap-reset",
      provider: "engine_a",
      status: "idle",
      cwd: "/repo/reset",
      title: "Epoch Shift Thread",
      updatedAt: "2026-01-01T00:00:05Z",
    });
    mockClient.timelines.set("snap-reset", {
      epoch: "ep-old",
      entries: [
        { item: { type: "user_message", text: "old epoch text" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
      ],
    });

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      daemonName: "Snapshot Reset Host",
      clientFactory: () => mockClient,
      warmUnsubscribeTtlMs: 0,
      staleSnapshotGraceMs: 40,
    });
    const received: DaemonMessage[] = [];
    const sub = {
      clientId: "c-reset",
      send(msg: DaemonMessage) {
        received.push(msg);
      },
    };

    try {
      const b1 = await bridge.subscribeThread("snap-reset", 0, sub);
      assert.equal(b1.events.length, 1);
      bridge.unsubscribeThread("snap-reset", sub);

      // Slow upstream wake returns a brand-new Paseo epoch
      let releaseFetch!: () => void;
      const gate = new Promise<void>((resolve) => {
        releaseFetch = resolve;
      });
      mockClient.fetchAgentTimeline = async () => {
        await gate;
        return {
          epoch: "ep-new",
          entries: [
            { item: { type: "user_message", text: "new epoch text" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:05:00Z" },
          ],
        };
      };

      const staleBatch = await bridge.subscribeThread("snap-reset", 0, sub);
      assert.equal(staleBatch.events[0]!.payload.text, "old epoch text");

      releaseFetch();
      const resetBatch = await waitFor(
        () =>
          received.find(
            (m): m is ThreadSyncBatchMessage =>
              m.type === "sync_batch" && m.threadId === "snap-reset" && m.fullReset === true,
          ),
        2_000,
        "authoritative fullReset sync_batch",
      );
      assert.notEqual(resetBatch.syncEpoch, staleBatch.syncEpoch);
      assert.equal(resetBatch.events.length, 1);
      assert.equal(resetBatch.events[0]!.payload.text, "new epoch text");

      // Deleting the thread also deletes its persisted snapshot on disk
      await bridge.deleteThread("snap-reset");
      const cacheDir = path.join(dataDir, "paseo-timeline-cache");
      if (fs.existsSync(cacheDir)) {
        const snapFiles = fs.readdirSync(cacheDir).filter((f) => f !== "index.json" && f.endsWith(".json"));
        assert.equal(snapFiles.length, 0, "Deleted thread snapshot must be pruned from disk");
      }
    } finally {
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("keeps a usable upstream cursor when snapshot byte trimming crosses a non-timeline boundary", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-snapshot-cursor-");
    const store = new TimelineSnapshotStore({
      dataDir,
      debounceMs: 0,
      maxSingleBytes: 64 * 1024,
    });
    try {
      const events = Array.from({ length: 20 }, (_, i): EventRecord => ({
        seq: i + 1,
        ts: 1000 + i,
        threadId: "snapshot-thread",
        segmentId: "paseo:snapshot-thread",
        kind: "user_message",
        payload: { text: `message-${i + 1}-${"x".repeat(8 * 1024)}` },
      }));
      await store.saveNow({
        v: 1,
        threadId: "snapshot-thread",
        savedAt: 2000,
        timelineEpoch: "ep-1",
        latestSeq: 20,
        evictedUpToSeq: 0,
        hasOlderUpstream: false,
        timelineSourceSeqByEventSeq: [[20, 20]],
        maxSeenSeqByEpoch: [["ep-1", 20]],
        seenSourceSeqKeys: ["ep-1:20:20"],
        seenToolCallIds: [],
        commands: [],
        events,
      });
      const restored = await store.load("snapshot-thread");
      assert.ok(restored);
      assert.ok(restored.events.length < events.length);
      assert.equal(restored.hasOlderUpstream, true);
      assert.deepEqual(restored.historySourceCursor, { epoch: "ep-1", seq: 20 });
    } finally {
      await store.flushAndClose();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("TimelineSnapshotStore sanitizes threadIds, rejects corrupted snapshots, and enforces LRU limits", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-store-");
    const store = new TimelineSnapshotStore({ dataDir, debounceMs: 0, maxThreads: 2 });
    const makeSnap = (tid: string, savedAt: number) => ({
      v: 1 as const,
      threadId: tid,
      savedAt,
      timelineEpoch: "ep-1",
      latestSeq: 1,
      evictedUpToSeq: 0,
      maxSeenSeqByEpoch: [["ep-1", 1]] as Array<[string, number]>,
      seenSourceSeqKeys: ["ep-1:1:1"],
      seenToolCallIds: [],
      commands: [],
      events: [
        {
          seq: 1,
          ts: savedAt,
          threadId: tid,
          segmentId: `seg-${tid}`,
          kind: "user_message" as const,
          payload: { text: `hello ${tid}` },
        },
      ],
    });
    try {
      // Path-traversal-like threadId must remain confined inside paseo-timeline-cache
      const weirdId = "../../outside/evil:thread";
      await store.saveNow(makeSnap(weirdId, 1000));
      const loadedWeird = await store.load(weirdId);
      assert.ok(loadedWeird);
      assert.equal(loadedWeird.events[0]!.payload.text, `hello ${weirdId}`);
      const cacheDir = path.join(dataDir, "paseo-timeline-cache");
      assert.ok(fs.existsSync(cacheDir));
      assert.equal(fs.readdirSync(dataDir).length, 1, "No files written outside paseo-timeline-cache");

      // LRU eviction with maxThreads=2 evicts oldest (savedAt=1000) when 3rd is saved
      await store.saveNow(makeSnap("thr-2", 2000));
      await store.saveNow(makeSnap("thr-3", 3000));
      assert.equal(await store.load(weirdId), null);
      assert.ok(await store.load("thr-2"));
      assert.ok(await store.load("thr-3"));

      // Corrupted JSON degrades cleanly to null
      const files = fs.readdirSync(cacheDir).filter((f) => f !== "index.json" && f.endsWith(".json"));
      fs.writeFileSync(path.join(cacheDir, files[0]!), "{not valid json", "utf8");
      const r2 = await store.load("thr-2");
      const r3 = await store.load("thr-3");
      assert.ok(r2 === null || r3 === null, "Corrupted snapshot must return null without throwing");
    } finally {
      await store.flushAndClose();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("Audit review regressions (P1-1, P1-2, P1-3): concurrent subscribeThread shielding, freshAgent enrichments after stale snapshot, and failed background hydration retry without listener leak", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-snap-flash-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("snap-race", {
      id: "snap-race",
      provider: "engine_a",
      status: "idle",
      cwd: "/repo/race",
      title: "Race Thread",
      updatedAt: "2026-01-01T00:00:05Z",
    });
    mockClient.timelines.set("snap-race", {
      epoch: "ep-r1",
      entries: [
        { item: { type: "user_message", text: "turn 1" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
        { item: { type: "assistant_message", text: "ans 1" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
      ],
    });

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      daemonName: "Snap Host",
      clientFactory: () => mockClient,
      warmUnsubscribeTtlMs: 0,
      staleSnapshotGraceMs: 40,
      resubscribeRetryMs: 30,
    });

    const c1Msgs: DaemonMessage[] = [];
    const c2Msgs: DaemonMessage[] = [];
    const sub1 = { clientId: "c1", send(m: DaemonMessage) { c1Msgs.push(m); } };
    const sub2 = { clientId: "c2", send(m: DaemonMessage) { c2Msgs.push(m); } };

    try {
      // Seed snapshot and detach
      await bridge.subscribeThread("snap-race", 0, sub1);
      bridge.unsubscribeThread("snap-race", sub1);

      // Slow cold wake with a new timeline delta AND a fresh pending permission + model change on fetchAgent
      let releaseTimeline!: () => void;
      const timelineGate = new Promise<void>((resolve) => {
        releaseTimeline = resolve;
      });
      mockClient.fetchAgentTimeline = async () => {
        await timelineGate;
        return {
          epoch: "ep-r1",
          entries: [
            { item: { type: "user_message", text: "turn 1" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
            { item: { type: "assistant_message", text: "ans 1" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
            { item: { type: "assistant_message", text: "delta 3" }, seqStart: 3, seqEnd: 3, timestamp: "2026-01-01T00:00:10Z" },
          ],
        };
      };
      mockClient.fetchAgent = async () => ({
        agent: {
          ...mockClient.agents.get("snap-race")!,
          model: "model-next",
          status: "waiting_permission",
          pendingPermissions: [
            {
              id: "perm-stale-1",
              name: "run_shell",
              kind: "tool",
              title: "Allow shell?",
              status: "pending",
            },
          ],
        },
      });

      // Client 1 falls back to stale snapshot after 40ms
      const c1Batch = await bridge.subscribeThread("snap-race", 0, sub1);
      assert.equal(c1Batch.events.length, 2);

      // Client 2 arrives while hydration is still pending; release hydration BEFORE Client 2's 40ms grace expires!
      const c2Promise = bridge.subscribeThread("snap-race", 0, sub2);
      await new Promise((r) => setTimeout(r, 5));
      releaseTimeline();
      const c2Batch = await c2Promise;

      // P1-1: Client 2 MUST NOT receive any broadcast event ahead of its own subscribeThread batch!
      assert.equal(c2Msgs.length, 0, "Pending subscriber must be shielded from pre-sync_batch broadcasts");
      assert.ok(c2Batch.events.some((e) => e.payload.text === "turn 1"));
      assert.ok(c2Batch.events.some((e) => e.payload.text === "delta 3"));

      // P1-2: Client 1 MUST receive BOTH the delta event AND the freshAgent permission_request & config_update!
      await waitFor(
        () =>
          c1Msgs.some((m) => m.type === "event" && m.event.kind === "permission_request" && m.event.payload.requestId === "perm-stale-1") &&
          c1Msgs.some((m) => m.type === "event" && m.event.kind === "config_update"),
        2_000,
        "freshAgent permission_request & config_update after stale snapshot",
      );

      // P1-3: Detach, fail first background fetchAgentTimeline after stale fallback -> must release old timelineSub & recover on retry without duplicating live events
      bridge.unsubscribeThread("snap-race", sub1);
      bridge.unsubscribeThread("snap-race", sub2);
      c1Msgs.length = 0;
      let attempts = 0;
      mockClient.fetchAgentTimeline = async () => {
        attempts += 1;
        if (attempts === 1) {
          await new Promise((r) => setTimeout(r, 70));
          throw new Error("Transient Paseo wake failure");
        }
        return {
          epoch: "ep-r1",
          entries: [
            { item: { type: "user_message", text: "turn 1" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
            { item: { type: "assistant_message", text: "ans 1" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
            { item: { type: "assistant_message", text: "delta 3" }, seqStart: 3, seqEnd: 3, timestamp: "2026-01-01T00:00:10Z" },
            { item: { type: "assistant_message", text: "recovered 4" }, seqStart: 4, seqEnd: 4, timestamp: "2026-01-01T00:00:20Z" },
          ],
        };
      };

      const stale2 = await bridge.subscribeThread("snap-race", 0, sub1);
      assert.ok(stale2.events.length >= 2);
      await waitFor(
        () => c1Msgs.some((m) => m.type === "event" && m.event.payload.text === "recovered 4"),
        2_000,
        "retry hydration recovery after background fetch failure",
      );
      // Emit a live turn_completed event -> must arrive EXACTLY ONCE (no leaked duplicate listener!)
      const beforeDone = c1Msgs.filter((m) => m.type === "event" && m.event.kind === "turn_completed").length;
      mockClient.emitTimeline("snap-race", {
        type: "agent_stream",
        payload: { agentId: "snap-race", event: { type: "turn_completed" } },
      });
      await new Promise((r) => setTimeout(r, 30));
      const afterDone = c1Msgs.filter((m) => m.type === "event" && m.event.kind === "turn_completed").length;
      assert.equal(afterDone - beforeDone, 1, "Released timelineSub must not duplicate live stream events");
    } finally {
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("P0 perf: serves live-observed directory from memory (SWR + error fallback) and preserves syncEpoch across clean disk-snapshot restarts", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-p0-perf-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.projects.set("proj-1", {
      projectId: "proj-1",
      projectDisplayName: "Alpha",
      projectRootPath: "/repo",
      projectKind: "git",
    });
    mockClient.workspaces.set("ws-1", {
      id: "ws-1",
      projectId: "proj-1",
      projectDisplayName: "Alpha",
      projectRootPath: "/repo",
      workspaceDirectory: "/repo",
      workspaceKind: "directory",
      name: "Main",
    });
    mockClient.agents.set("stable-tab", {
      id: "stable-tab",
      provider: "engine_a",
      cwd: "/repo",
      workspaceId: "ws-1",
      model: "model-alpha",
      status: "idle",
      title: "Stable Tab",
      createdAt: "2026-01-01T00:00:00Z",
      pendingPermissions: [],
    });
    mockClient.timelines.set("stable-tab", {
      epoch: "ep-stable",
      entries: [
        { item: { type: "user_message", text: "msg 1" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
        { item: { type: "assistant_message", text: "ans 2" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
      ],
    });

    let fetchAgentsCalls = 0;
    let fetchWorkspacesCalls = 0;
    let dirErrorCb: ((err: unknown) => void) | undefined;
    const origFetchAgents = mockClient.fetchAgents.bind(mockClient);
    mockClient.fetchAgents = async (opts) => {
      fetchAgentsCalls += 1;
      return origFetchAgents(opts);
    };
    const origFetchWorkspaces = mockClient.fetchWorkspaces.bind(mockClient);
    mockClient.fetchWorkspaces = async () => {
      fetchWorkspacesCalls += 1;
      return origFetchWorkspaces();
    };
    const origObserveAgents = mockClient.observeAgents.bind(mockClient);
    mockClient.observeAgents = () => {
      const inner = origObserveAgents();
      return {
        subscribe: (observer) => {
          dirErrorCb = observer.error;
          return inner.subscribe(observer);
        },
        release: inner.release,
      };
    };

    const bridge1 = await createPaseoBridgeBackend({
      dataDir,
      directoryCacheTtlMs: 40,
      warmUnsubscribeTtlMs: 0,
      clientFactory: () => mockClient,
    });
    const broadcastMsgs: DaemonMessage[] = [];
    const sub = {
      clientId: "perf-sub",
      send(msg: DaemonMessage) {
        broadcastMsgs.push(msg);
      },
    };
    bridge1.registerConnection(sub);

    try {
      // 1. Fresh live-observed cache serves listThreads & listWorkspaces with 0 extra upstream RPCs
      const agentsAfterStart = fetchAgentsCalls;
      const wsAfterStart = fetchWorkspacesCalls;
      assert.equal((await bridge1.listThreads()).length, 1);
      assert.equal((await bridge1.listWorkspaces()).workspaces.length, 1);
      assert.equal(fetchAgentsCalls, agentsAfterStart, "Fresh listThreads must hit in-memory observation cache");
      assert.equal(fetchWorkspacesCalls, wsAfterStart, "Fresh listWorkspaces must hit in-memory observation cache");

      // 2. After TTL expires, SWR returns immediately AND refreshes in background broadcasting remote drift
      await new Promise((r) => setTimeout(r, 55));
      mockClient.agents.set("external-tab", {
        id: "external-tab",
        provider: "engine_a",
        cwd: "/repo",
        workspaceId: "ws-1",
        status: "idle",
        title: "Added Externally",
      });
      const immediateList = await bridge1.listThreads();
      assert.equal(immediateList.length, 1, "SWR listThreads returns immediately without blocking on background refresh");
      await waitFor(
        () =>
          broadcastMsgs.some(
            (m) => m.type === "thread_updated" && m.thread.threadId === "external-tab",
          ),
        1_500,
        "background SWR refresh must broadcast external thread addition",
      );

      // 3. If directory observation reports an error, listThreads falls back to synchronous fetchAgents
      dirErrorCb?.(new Error("Observation dropped"));
      mockClient.agents.set("post-error-tab", {
        id: "post-error-tab",
        provider: "engine_a",
        cwd: "/repo",
        status: "idle",
        title: "Post Error Tab",
      });
      const syncList = await bridge1.listThreads();
      assert.ok(
        syncList.some((t) => t.threadId === "post-error-tab"),
        "Degraded observation must fall back to synchronous fetchAgents",
      );

      // 4. Hydrate stable-tab, capture syncEpoch, then cleanly restart bridge -> syncEpoch stays identical!
      const b1 = await bridge1.subscribeThread("stable-tab", 0, sub);
      assert.equal(b1.events.length, 2);
      assert.ok(typeof b1.syncEpoch === "string" && b1.syncEpoch.startsWith("paseo:"));
      const savedSyncEpoch = b1.syncEpoch!;
      await bridge1.shutdown();

      // Add 1 new event in the same Paseo epoch while bridge is restarted
      mockClient.timelines.set("stable-tab", {
        epoch: "ep-stable",
        entries: [
          { item: { type: "user_message", text: "msg 1" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
          { item: { type: "assistant_message", text: "ans 2" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
          { item: { type: "assistant_message", text: "ans 3 after restart" }, seqStart: 3, seqEnd: 3, timestamp: "2026-01-01T00:00:03Z" },
        ],
      });

      const bridge2 = await createPaseoBridgeBackend({
        dataDir,
        warmUnsubscribeTtlMs: 0,
        clientFactory: () => mockClient,
      });
      try {
        const b2 = await bridge2.subscribeThread("stable-tab", 2, sub, savedSyncEpoch);
        assert.equal(b2.syncEpoch, savedSyncEpoch, "Clean restart restoring disk snapshot must preserve syncEpoch");
        assert.equal(b2.fullReset, undefined, "Matching syncEpoch after clean restart must resume incrementally");
        assert.deepEqual(
          b2.events.map((e) => e.seq),
          [3],
          "Only missed seq 3 delta should be transferred after clean bridge restart",
        );
      } finally {
        await bridge2.shutdown();
      }

      // 5. Review P1-1 regression: unclean crash (snapshot written WITHOUT flushAndClose committing
      //    writerRunId into cleanRunIds) MUST NOT reuse syncEpoch and MUST force fullReset!
      const crashIndexPath = path.join(dataDir, "paseo-timeline-cache", "index.json");
      const rawIndex = JSON.parse(fs.readFileSync(crashIndexPath, "utf8")) as {
        v: number;
        entries: Record<string, unknown>;
        cleanRunIds?: string[];
      };
      delete rawIndex.cleanRunIds;
      fs.writeFileSync(crashIndexPath, JSON.stringify(rawIndex), "utf8");

      const bridge3 = await createPaseoBridgeBackend({
        dataDir,
        warmUnsubscribeTtlMs: 0,
        clientFactory: () => mockClient,
      });
      try {
        const b3 = await bridge3.subscribeThread("stable-tab", 3, sub, savedSyncEpoch);
        assert.notEqual(
          b3.syncEpoch,
          savedSyncEpoch,
          "Unclean crash snapshot must allocate fresh syncEpoch namespace",
        );
        assert.equal(b3.fullReset, true, "Unclean crash snapshot must force fullReset to prevent silent seq divergence");
        assert.equal(b3.events.length, 3);
      } finally {
        await bridge3.shutdown();
      }
    } finally {
      await bridge1.shutdown().catch(() => undefined);
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("P1 audit #3 regression: emits historyCursor when all tail entries are unmapped and hasOlder is true", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-unmapped-tail-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("unmapped-tail", {
      id: "unmapped-tail",
      provider: "engine_a",
      cwd: "/repo",
      status: "idle",
      title: "Unmapped Tail",
    });
    mockClient.fetchAgentTimeline = async (_agentId: string, opts?: unknown) => {
      const options = opts as { direction?: string; cursor?: { epoch: string; seq: number } } | undefined;
      if (options?.direction === "before") {
        return {
          epoch: "ep-unmapped",
          entries: [
            {
              item: { type: "user_message", text: "Older visible prompt" },
              seqStart: 5,
              seqEnd: 5,
              timestamp: "2026-01-01T00:00:05Z",
            },
          ],
          hasOlder: false,
          startCursor: { epoch: "ep-unmapped", seq: 5 },
          endCursor: { epoch: "ep-unmapped", seq: 5 },
        };
      }
      return {
        epoch: "ep-unmapped",
        entries: [
          {
            item: { type: "internal_debug_marker" },
            seqStart: 10,
            seqEnd: 10,
            timestamp: "2026-01-01T00:00:10Z",
          },
          {
            item: { type: "internal_debug_marker" },
            seqStart: 11,
            seqEnd: 11,
            timestamp: "2026-01-01T00:00:11Z",
          },
        ],
        hasOlder: true,
        startCursor: { epoch: "ep-unmapped", seq: 10 },
        endCursor: { epoch: "ep-unmapped", seq: 11 },
      };
    };

    const bridge = await createPaseoBridgeBackend({
      dataDir,
      warmUnsubscribeTtlMs: 0,
      clientFactory: () => mockClient,
    });
    const sub = {
      clientId: "unmapped-sub",
      send() {},
    };
    bridge.registerConnection(sub);
    try {
      const batch = await bridge.subscribeThread("unmapped-tail", 0, sub);
      assert.equal(batch.events.length, 0);
      assert.equal(batch.hasOlder, true, "Unmapped tail with hasOlderUpstream must still flag hasOlder");
      assert.ok(
        typeof batch.historyCursor === "string" && batch.historyCursor.length > 0,
        "Unmapped tail with historySourceCursor must emit a usable historyCursor",
      );

      const page = await bridge.getThreadHistory("unmapped-tail", batch.historyCursor!, batch.syncEpoch);
      assert.equal(page.hasOlder, false);
      assert.equal(page.events.length, 1);
      assert.equal(page.events[0]!.seq, 5);
      assert.equal(page.events[0]!.kind, "user_message");
      assert.equal((page.events[0]!.payload as { text?: string }).text, "Older visible prompt");
    } finally {
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("Audit #1/#3/#4/#5 regressions: crash-after-adopt revokes cleanRunIds, SWR respects local mutations, createThread captures timelineEpoch cleanly, and pre-hydration rename never drops older history", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-audit-");
    try {
      // 1. Audit #1 (P0): Clean Run 1 -> Run 2 loads snapshot (revoking R1 clean lease on disk)
      //    and crashes without shutdown() -> Run 3 MUST allocate a fresh syncEpoch and force fullReset!
      const mock1 = new MockPaseoDaemonClient();
      mock1.agents.set("crash-adopt", {
        id: "crash-adopt",
        provider: "engine_a",
        cwd: "/repo",
        status: "idle",
        title: "Crash Adopt",
      });
      mock1.timelines.set("crash-adopt", {
        epoch: "ep-adopt",
        entries: [
          { item: { type: "user_message", text: "hi" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
          { item: { type: "assistant_message", text: "hello" }, seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z" },
        ],
      });
      const b1 = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mock1 });
      const sub1 = { clientId: "c1", send() {} };
      b1.registerConnection(sub1);
      const batch1 = await b1.subscribeThread("crash-adopt", 0, sub1);
      const run1SyncEpoch = batch1.syncEpoch!;
      await b1.shutdown(); // Clean shutdown certifies Run 1

      // Run 2 loads the snapshot (syncEpoch preserved on Run 2, AND R1 lease revoked on disk),
      // then simulates a crash (never calls b2.shutdown()).
      const mock2 = new MockPaseoDaemonClient();
      mock2.agents.set("crash-adopt", { ...mock1.agents.get("crash-adopt")! });
      mock2.timelines.set("crash-adopt", { ...mock1.timelines.get("crash-adopt")! });
      const b2 = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mock2 });
      const sub2 = { clientId: "c2", send() {} };
      b2.registerConnection(sub2);
      const batch2 = await b2.subscribeThread("crash-adopt", 2, sub2, run1SyncEpoch);
      assert.equal(batch2.syncEpoch, run1SyncEpoch, "Run 2 may adopt clean Run 1 syncEpoch");
      assert.equal(batch2.fullReset, undefined);
      // Simulate abrupt crash: do NOT call b2.shutdown()!

      // Run 3 starts on the same dataDir -> MUST NOT reuse Run 1's revoked clean lease!
      const mock3 = new MockPaseoDaemonClient();
      mock3.agents.set("crash-adopt", { ...mock1.agents.get("crash-adopt")! });
      mock3.timelines.set("crash-adopt", { ...mock1.timelines.get("crash-adopt")! });
      const b3 = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mock3 });
      try {
        const sub3 = { clientId: "c3", send() {} };
        b3.registerConnection(sub3);
        const batch3 = await b3.subscribeThread("crash-adopt", 2, sub3, run1SyncEpoch);
        assert.notEqual(
          batch3.syncEpoch,
          run1SyncEpoch,
          "After Run 2 crashed before flushAndClose, Run 3 MUST NOT reuse Run 1 syncEpoch",
        );
        assert.equal(batch3.fullReset, true);

        // 2. Audit #5 (P1): createThread() fast path captures live payload.epoch without mutating syncEpoch
        const created = await b3.createThread("/repo", "engine_a", "New Fast Thread");
        const createdBatch = await b3.subscribeThread(created.threadId, 0, sub3);
        const createdEpoch = createdBatch.syncEpoch!;
        mock3.emitTimeline(created.threadId, {
          type: "agent_stream",
          payload: {
            epoch: "ep-live-created",
            seq: 1,
            timestamp: "2026-01-01T00:00:05Z",
            event: { type: "timeline", item: { type: "user_message", text: "first msg" } },
          },
        });
        const reSub = await b3.subscribeThread(created.threadId, 1, sub3, createdEpoch);
        assert.equal(reSub.syncEpoch, createdEpoch, "Initializing timelineEpoch from '' must keep syncEpoch stable");
        assert.equal(reSub.fullReset, undefined);

        // 3. Audit #4 (P1): Pre-hydration renameThread on a thread with older upstream history must NOT
        //    inject seq: 1 ahead of upstream tail or drop older upstream pages.
        mock3.agents.set("pre-rename", {
          id: "pre-rename",
          provider: "engine_a",
          cwd: "/repo",
          status: "idle",
          title: "Old Title",
        });
        mock3.fetchAgentTimeline = async (_id: string, opts?: unknown) => {
          const o = opts as { direction?: string } | undefined;
          if (o?.direction === "before") {
            return {
              epoch: "ep-pre",
              startCursor: { epoch: "ep-pre", seq: 1 },
              hasOlder: false,
              entries: [
                { item: { type: "user_message", text: "older-1" }, seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z" },
              ],
            };
          }
          return {
            epoch: "ep-pre",
            startCursor: { epoch: "ep-pre", seq: 81 },
            hasOlder: true,
            entries: [
              { item: { type: "user_message", text: "tail-81" }, seqStart: 81, seqEnd: 81, timestamp: "2026-01-01T00:01:21Z" },
            ],
          };
        };
        await b3.renameThread("pre-rename", "Renamed Before Subscribe");
        const preBatch = await b3.subscribeThread("pre-rename", 0, sub3);
        assert.equal(preBatch.thread.title, "Renamed Before Subscribe");
        assert.equal(preBatch.hasOlder, true);
        const olderPage = await b3.getThreadHistory("pre-rename", preBatch.historyCursor!, preBatch.syncEpoch);
        assert.equal(olderPage.events.length, 1);
        assert.equal(olderPage.events[0]!.seq, 1);
      } finally {
        await b3.shutdown();
      }
    } finally {
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("ADR 0007: getCapabilities() returns live_desktop snapshot aligned with capability matrix", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-caps-");
    const mock = new MockPaseoDaemonClient();
    const bridge = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mock });
    try {
      const caps = bridge.getCapabilities();
      assert.equal(caps.schemaVersion, 1);
      assert.equal(caps.backendId, "paseo");
      assert.equal(caps.continuityMode, "live_desktop");
      assert.equal(caps.deleteSemantics, "archive");
      assert.equal(caps.capabilities.compliantAccess.level, "native");
      assert.equal(caps.capabilities.sessionCrud.level, "emulated");
      assert.equal(caps.capabilities.losslessSync.level, "emulated");
      assert.equal(caps.capabilities.liveDesktopContinuity.level, "native");
      assert.equal(caps.capabilities.workspaceHierarchy.level, "native");
      assert.equal(caps.capabilities.crossEngineHandoff.level, "partial");
      assert.equal(caps.capabilities.providerUsage.level, "native");
    } finally {
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("P1-11: slow hydration + stale snapshot fallback + agent.timeline.error mid-hydration re-attaches timelineSub and delivers live events", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-p1-11-");
    try {
      // Seed snapshot on disk in Run 1 so Run 2 hasSnapshotData = true
      const mock1 = new MockPaseoDaemonClient();
      mock1.agents.set("slow-err", {
        id: "slow-err",
        provider: "engine_a",
        cwd: "/repo",
        status: "idle",
        title: "Slow Error Thread",
      });
      mock1.timelines.set("slow-err", {
        epoch: "ep-s",
        entries: [
          { seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z", item: { type: "user_message", text: "cached-1" } },
        ],
      });
      const b1 = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mock1 });
      const s1 = { clientId: "seed", send() {} };
      b1.registerConnection(s1);
      await b1.subscribeThread("slow-err", 0, s1);
      await b1.shutdown();

      // Run 2: slow fetchAgentTimeline #1 + agent.timeline.error mid-hydration
      const mock2 = new MockPaseoDaemonClient();
      mock2.agents.set("slow-err", {
        id: "slow-err",
        provider: "engine_a",
        cwd: "/repo",
        status: "running",
        title: "Slow Error Thread",
      });
      mock2.timelines.set("slow-err", {
        epoch: "ep-s",
        entries: [
          { seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T00:00:01Z", item: { type: "user_message", text: "cached-1" } },
          { seqStart: 2, seqEnd: 2, timestamp: "2026-01-01T00:00:02Z", item: { type: "assistant_message", text: "delta-2" } },
        ],
      });
      let releaseFirstFetch!: () => void;
      const firstFetchGate = new Promise<void>((resolve) => {
        releaseFirstFetch = resolve;
      });
      let timelineCalls = 0;
      let firstFetchStarted = false;
      mock2.onFetchTimelineHook = async (id) => {
        if (id !== "slow-err") return;
        timelineCalls += 1;
        if (timelineCalls === 1) {
          firstFetchStarted = true;
          await firstFetchGate;
        }
      };

      const bridge = await createPaseoBridgeBackend({
        dataDir,
        staleSnapshotGraceMs: 15,
        resubscribeRetryMs: 25,
        enrichmentGraceMs: 10,
        clientFactory: () => mock2,
      });
      const received: DaemonMessage[] = [];
      const sub = { clientId: "live-sub", send: (m: DaemonMessage) => received.push(m) };
      bridge.registerConnection(sub);
      try {
        const batch = await bridge.subscribeThread("slow-err", 0, sub);
        assert.equal(batch.events.length, 1, "Should serve 1-event stale snapshot after grace timeout");
        assert.equal(firstFetchStarted, true);
        const subsAtInitial = mock2.subscribeTimelineCount;

        // Emit agent.timeline.error while fetchAgentTimeline #1 is still in flight
        mock2.emitTimeline("slow-err", {
          type: "agent.timeline.error",
          payload: { agentId: "slow-err", error: "stream interrupted mid-hydration" },
        });

        // Wait longer than resubscribeRetryMs (25ms) so resubscribeTimer fires while state.hydrating is STILL truthy
        await new Promise((r) => setTimeout(r, 60));

        // Now release slow fetchAgentTimeline #1
        releaseFirstFetch();

        // Wait for timelineSub to re-attach and fetch #2 to deliver delta-2
        await waitFor(
          () =>
            received.find(
              (m) => m.type === "event" && m.event.payload.text === "delta-2",
            ),
          2_000,
          "authoritative delta-2 after slow hydration + agent.timeline.error",
        );
        assert.ok(
          mock2.subscribeTimelineCount > subsAtInitial,
          "timelineSub must re-attach after resubscribeTimer fired mid-hydration",
        );

        // Verify live events on the newly re-attached timelineSub are delivered
        mock2.emitTimeline("slow-err", {
          type: "agent_stream",
          payload: {
            agentId: "slow-err",
            epoch: "ep-s",
            seq: 3,
            timestamp: "2026-01-01T00:00:03Z",
            event: { type: "timeline", item: { type: "assistant_message", text: "live-after-reattach-3" } },
          },
        });
        await waitFor(
          () =>
            received.find(
              (m) => m.type === "event" && m.event.payload.text === "live-after-reattach-3",
            ),
          2_000,
          "live event delivered after timelineSub re-attached",
        );
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("P1-12: stale agent_update pendingPermissions: [] does not blacklist active permissions and replyPermission recovers host-pending requests", async () => {
    const dataDir = mkTmpDir("kiteon-paseo-p1-12-");
    const mockClient = new MockPaseoDaemonClient();
    mockClient.agents.set("ag-perm", {
      id: "ag-perm",
      provider: "engine_a",
      cwd: "/repo",
      status: "running",
      title: "Permission Race",
      updatedAt: "2026-01-01T10:00:02.000Z",
      pendingPermissions: [],
    });
    mockClient.timelines.set("ag-perm", {
      epoch: "ep-perm",
      entries: [
        { seqStart: 1, seqEnd: 1, timestamp: "2026-01-01T10:00:00Z", item: { type: "user_message", text: "Run tool" } },
      ],
    });
    const bridge = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mockClient });
    const received: DaemonMessage[] = [];
    const sub = { clientId: "c-perm", send: (m: DaemonMessage) => received.push(m) };
    bridge.registerConnection(sub);
    try {
      await bridge.subscribeThread("ag-perm", 0, sub);

      // 1. Live agent_permission_request arrives
      mockClient.emitHostPermissionEvent("agent_permission_request", {
        agentId: "ag-perm",
        request: {
          id: "perm-live-race",
          name: "Bash",
          title: "Run check",
          actions: [
            { id: "allow_once", label: "Allow", behavior: "allow" },
            { id: "reject_once", label: "Deny", behavior: "deny" },
          ],
        },
        timestamp: "2026-01-01T10:00:05.000Z",
      });
      await waitFor(
        () => received.find((m) => m.type === "event" && m.event.kind === "permission_request" && m.event.payload.requestId === "perm-live-race"),
        2_000,
      );

      // 2. Stale agent_update with older updatedAt & pendingPermissions: [] arrives
      mockClient.emitDirectoryUpdate({
        type: "agent_update",
        payload: {
          kind: "upsert",
          agent: {
            id: "ag-perm",
            provider: "engine_a",
            cwd: "/repo",
            status: "running",
            title: "Permission Race",
            updatedAt: "2026-01-01T10:00:01.000Z",
            pendingPermissions: [],
          },
        },
      });
      // Also emit a stale agent_update with no updatedAt and pendingPermissions: [] within grace window
      mockClient.emitDirectoryUpdate({
        type: "agent_update",
        payload: {
          kind: "upsert",
          agent: {
            id: "ag-perm",
            provider: "engine_a",
            cwd: "/repo",
            status: "running",
            title: "Permission Race",
            pendingPermissions: [],
          },
        },
      });
      await new Promise((r) => setTimeout(r, 40));
      assert.equal(
        received.some((m) => m.type === "event" && m.event.kind === "permission_resolved" && m.event.payload.requestId === "perm-live-race"),
        false,
        "Stale agent_update must not cancel live pending permission",
      );

      // 3. Verify snapshot-absent removal never blacklists in resolvedPermissionIds:
      //    If a snapshot-added permission is removed by a subsequent empty agent_update,
      //    and later fetchAgent reports it is still pending on the host, replyPermission recovers and succeeds!
      mockClient.emitDirectoryUpdate({
        type: "agent_update",
        payload: {
          kind: "upsert",
          agent: {
            id: "ag-perm",
            provider: "engine_a",
            cwd: "/repo",
            status: "running",
            title: "Permission Race",
            updatedAt: "2026-01-01T10:00:05.500Z",
            pendingPermissions: [
              {
                id: "perm-snap-flaky",
                name: "Bash",
                title: "Flaky snap perm",
                actions: [
                  { id: "allow_once", label: "Allow", behavior: "allow" },
                  { id: "reject_once", label: "Deny", behavior: "deny" },
                ],
              },
            ],
          },
        },
      });
      await waitFor(
        () => received.find((m) => m.type === "event" && m.event.kind === "permission_request" && m.event.payload.requestId === "perm-snap-flaky"),
        2_000,
      );
      mockClient.emitDirectoryUpdate({
        type: "agent_update",
        payload: {
          kind: "upsert",
          agent: {
            id: "ag-perm",
            provider: "engine_a",
            cwd: "/repo",
            status: "running",
            title: "Permission Race",
            updatedAt: "2026-01-01T10:00:05.600Z",
            pendingPermissions: [],
          },
        },
      });
      await waitFor(
        () => received.find((m) => m.type === "event" && m.event.kind === "permission_resolved" && m.event.payload.requestId === "perm-snap-flaky"),
        2_000,
      );

      // 4. fetchAgent returns both perm-live-race and perm-snap-flaky as still pending on host -> replyPermission succeeds!
      mockClient.agents.set("ag-perm", {
        id: "ag-perm",
        provider: "engine_a",
        cwd: "/repo",
        status: "running",
        title: "Permission Race",
        updatedAt: "2026-01-01T10:00:06.000Z",
        pendingPermissions: [
          {
            id: "perm-live-race",
            name: "Bash",
            title: "Run check",
            actions: [
              { id: "allow_once", label: "Allow", behavior: "allow" },
              { id: "reject_once", label: "Deny", behavior: "deny" },
            ],
          },
          {
            id: "perm-snap-flaky",
            name: "Bash",
            title: "Flaky snap perm",
            actions: [
              { id: "allow_once", label: "Allow", behavior: "allow" },
              { id: "reject_once", label: "Deny", behavior: "deny" },
            ],
          },
        ],
      });

      const res1 = await bridge.replyPermission("ag-perm", "perm-live-race", "selected", "allow_once", "c-perm");
      assert.equal(res1.resolved, true);
      const res2 = await bridge.replyPermission("ag-perm", "perm-snap-flaky", "selected", "allow_once", "c-perm");
      assert.equal(res2.resolved, true);
      assert.equal(mockClient.permissionReplies.length, 2);

      // Explicit resolution still prevents replay
      await assert.rejects(
        () => bridge.replyPermission("ag-perm", "perm-live-race", "selected", "allow_once", "c-perm"),
        { code: "ALREADY_RESOLVED" },
      );
    } finally {
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("P2 Part A regressions: pagination truncation, bounded RAM maps, fail-closed cancelTurn, dynamic capabilities, clipping/aliasing, URL & snapshot security, and lifecycle resilience", async () => {
    // 1. URL validation rejects query strings & hash fragments
    assert.throws(() => validatePaseoTargetUrl("ws://127.0.0.1:6767/ws?token=secret"), /query strings/i);
    assert.throws(() => validatePaseoTargetUrl("ws://127.0.0.1:6767/ws?"), /query strings/i);
    assert.throws(() => validatePaseoTargetUrl("wss://remote.example.test/ws#frag"), /query strings/i);

    // 2. Title clipping & control char stripping + bidirectional permission ID aliasing
    const longTitle = "Agent\x00\nTitle " + "A".repeat(220);
    const mappedAgent = mapPaseoAgentToThreadSummary(
      { id: "ag-clip", provider: "engine_a", cwd: "/repo", title: longTitle, status: "idle" },
      0,
    );
    assert.ok(mappedAgent.title.length <= 160);
    assert.ok(!/[\x00-\x1f\x7f]/.test(mappedAgent.title));

    const longReqId = "req_" + "r".repeat(200);
    const longOptId = "opt_" + "o".repeat(200);
    const mappedPerm = mapPaseoPermissionToKiteon("ag-clip", {
      id: longReqId,
      title: "Perm\t\x07 " + "P".repeat(300),
      actions: [{ id: longOptId, label: "Opt\n\x01 " + "O".repeat(200), behavior: "allow" }],
    });
    assert.ok(mappedPerm.requestId.length <= 128);
    assert.equal(mappedPerm.requestId, aliasPermissionId(longReqId));
    assert.ok(mappedPerm.title.length <= 240);
    assert.ok(!/[\x00-\x1f\x7f]/.test(mappedPerm.title));
    assert.ok(mappedPerm.options[0]!.optionId.length <= 128);
    assert.equal(mappedPerm.options[0]!.optionId, aliasPermissionId(longOptId));
    assert.ok(mappedPerm.options[0]!.name.length <= 160);
    assert.ok(!/[\x00-\x1f\x7f]/.test(mappedPerm.options[0]!.name));

    // 3. seenToolCallIds FIFO bound at MAX_SEEN_TOOL_CALL_IDS (4,000)
    const seen = new Set<string>();
    for (let i = 0; i < MAX_SEEN_TOOL_CALL_IDS + 50; i += 1) {
      recordSeenToolCallId(seen, `tc-${i}`);
    }
    assert.equal(seen.size, MAX_SEEN_TOOL_CALL_IDS);
    assert.equal(seen.has("tc-0"), false);
    assert.equal(seen.has(`tc-${MAX_SEEN_TOOL_CALL_IDS + 49}`), true);

    // 4. Snapshot store redacts rawInput on permission_request & respects dynamic maxSingleBytes + 256 KiB read guard
    const snapDir = mkTmpDir("kiteon-paseo-snap-sec-");
    try {
      const store = new TimelineSnapshotStore({ dataDir: snapDir, maxSingleBytes: 128 * 1024, debounceMs: 0 });
      await store.saveNow({
        v: 1,
        threadId: "t-sec",
        savedAt: Date.now(),
        timelineEpoch: "ep-sec",
        latestSeq: 1,
        evictedUpToSeq: 0,
        maxSeenSeqByEpoch: [["ep-sec", 1]],
        seenSourceSeqKeys: [],
        seenToolCallIds: [],
        commands: [],
        events: [
          {
            seq: 1,
            ts: 1,
            threadId: "t-sec",
            segmentId: "paseo_t-sec",
            kind: "permission_request",
            payload: {
              requestId: "r-1",
              title: "Run bash",
              rawInput: { secretToken: "top-secret-value" },
              options: [],
            },
          },
        ],
      });
      const loaded = await store.load("t-sec");
      assert.ok(loaded);
      assert.equal("rawInput" in loaded.events[0]!.payload, false, "rawInput must be stripped from persisted permission_request");

      // Write an oversized file > 128 KiB + 256 KiB -> load() must reject it using dynamic this.maxSingleBytes + 256 KiB
      const cacheSubDir = path.join(snapDir, "paseo-timeline-cache");
      const hashName = `${crypto.createHash("sha256").update("t-oversize", "utf8").digest("hex").slice(0, 32)}.json`;
      const overPayload = JSON.stringify({
        v: 1,
        threadId: "t-oversize",
        savedAt: Date.now(),
        timelineEpoch: "ep",
        latestSeq: 1,
        evictedUpToSeq: 0,
        maxSeenSeqByEpoch: [],
        seenSourceSeqKeys: [],
        seenToolCallIds: [],
        commands: [],
        events: [{ seq: 1, ts: 1, threadId: "t-oversize", segmentId: "paseo_t-oversize", kind: "message_chunk", payload: { text: "x".repeat(400 * 1024) } }],
      });
      fs.writeFileSync(path.join(cacheSubDir, hashName), overPayload, "utf8");
      const rejectedOversize = await store.load("t-oversize");
      assert.equal(rejectedOversize, null);
      await store.flushAndClose();
    } finally {
      fs.rmSync(snapDir, { recursive: true, force: true });
    }

    // 5. Integration checks: startInFlight coalescing, observeEvents single-sub, createThread subscription hiccup resilience,
    //    fail-closed cancelTurn, pagination truncation protection, 64-entry subagents eviction, dynamic capabilities, and aliased replyPermission
    const dataDir = mkTmpDir("kiteon-paseo-parta-");
    const mockClient = new MockPaseoDaemonClient();
    let connectCalls = 0;
    const origConnect = mockClient.connect.bind(mockClient);
    mockClient.connect = async () => {
      connectCalls += 1;
      await new Promise((r) => setTimeout(r, 15));
      return origConnect();
    };
    let observeEventsCalls = 0;
    const origObserveEvents = mockClient.observeEvents.bind(mockClient);
    mockClient.observeEvents = (events) => {
      observeEventsCalls += 1;
      return origObserveEvents(events);
    };
    mockClient.agents.set("ag-idle", {
      id: "ag-idle",
      provider: "engine_a",
      cwd: "/repo",
      status: "idle",
      title: "Idle Thread",
    });
    mockClient.agents.set("ag-err", {
      id: "ag-err",
      provider: "engine_a",
      cwd: "/repo",
      status: "error",
      title: "Error Thread",
    });
    mockClient.agents.set("ag-sub", {
      id: "ag-sub",
      provider: "engine_a",
      cwd: "/repo",
      status: "running",
      title: "Subagent Thread",
    });
    mockClient.workspaces.set("ws-keep", {
      id: "ws-keep",
      workspaceDirectory: "/repo",
      workspaceKind: "directory",
      name: "Keep Workspace",
    });

    const bridge = new PaseoBridgeBackend({ dataDir, clientFactory: () => mockClient });
    try {
      // Concurrent start() coalesces into a single connect() + observeEvents()
      await Promise.all([bridge.start(), bridge.start(), bridge.start()]);
      assert.equal(connectCalls, 1);
      assert.equal(observeEventsCalls, 1);

      // Fail-closed cancelTurn on idle & error
      assert.deepEqual(await bridge.cancelTurn("ag-idle"), { cancelled: false });
      assert.deepEqual(await bridge.cancelTurn("ag-err"), { cancelled: false });
      assert.equal(mockClient.cancelAgentCalls.length, 0);

      // createThread survives transient subscribeAgentTimeline failure
      const origSubTimeline = mockClient.subscribeAgentTimeline.bind(mockClient);
      let failOnce = true;
      mockClient.subscribeAgentTimeline = (agentId, onMsg) => {
        if (failOnce) {
          failOnce = false;
          throw new Error("Transient subscribe failure");
        }
        return origSubTimeline(agentId, onMsg);
      };
      const created = await bridge.createThread("/repo", "engine_a", "Created Despite Sub Error");
      assert.ok(created.threadId);

      // Bidirectional permission aliasing end-to-end
      const sub = { clientId: "alias-client", send() {} };
      bridge.registerConnection(sub);
      await bridge.subscribeThread("ag-sub", 0, sub);
      mockClient.emitHostPermissionEvent("agent_permission_request", {
        agentId: "ag-sub",
        request: {
          id: longReqId,
          name: "Bash",
          title: "Long Perm",
          actions: [{ id: longOptId, label: "Allow Long", behavior: "allow" }],
        },
        timestamp: "2026-01-01T00:00:05.000Z",
      });
      await waitFor(() => mockClient.permissionReplies.length === 0 && (bridge as unknown as { threads: Map<string, { pendingPermissions: Map<string, unknown> }> }).threads.get("ag-sub")?.pendingPermissions.has(aliasPermissionId(longReqId)));
      await bridge.replyPermission("ag-sub", aliasPermissionId(longReqId), "selected", aliasPermissionId(longOptId), "alias-client");
      assert.equal(mockClient.permissionReplies.length, 1);
      assert.equal(mockClient.permissionReplies[0]!.requestId, longReqId);
      assert.equal(mockClient.permissionReplies[0]!.response.selectedActionId, longOptId);

      // 64-entry subagents map two-pass eviction (all 65 in_progress still stays <= 64)
      for (let i = 0; i < 66; i += 1) {
        mockClient.emitProviderSubagentUpdate({
          kind: "upsert",
          subagent: {
            id: `sub-run-${i}`,
            parentAgentId: "ag-sub",
            provider: "engine_a",
            status: "running",
            createdAt: "2026-01-01T00:00:01Z",
            updatedAt: "2026-01-01T00:00:02Z",
          },
        });
      }
      const subMap = (bridge as unknown as { threads: Map<string, { subagents: Map<string, unknown> }> }).threads.get("ag-sub")!.subagents;
      assert.equal(subMap.size, 64);

      // Pagination truncation (>20 pages with hasMore: true) preserves existing threads & workspaces
      let agentPage = 0;
      mockClient.fetchAgents = async () => {
        agentPage += 1;
        return {
          entries: [{ agent: { id: `ag-page-${agentPage}`, provider: "engine_a", cwd: "/repo", status: "idle" } }],
          pageInfo: { hasMore: true, nextCursor: `c-${agentPage}` },
        };
      };
      let wsPage = 0;
      mockClient.fetchWorkspaces = async () => {
        wsPage += 1;
        return {
          entries: [{ id: `ws-page-${wsPage}`, workspaceDirectory: "/repo", workspaceKind: "directory", name: "Paged" }],
          pageInfo: { hasMore: true, nextCursor: `wc-${wsPage}` },
        };
      };
      await (bridge as unknown as { refreshAgentsCache: () => Promise<void> }).refreshAgentsCache();
      await (bridge as unknown as { refreshWorkspacesCache: () => Promise<void> }).refreshWorkspacesCache();
      assert.ok((await bridge.listThreads()).some((t) => t.threadId === "ag-idle"), "Truncated fetchAgents must not delete existing threads");
      assert.ok((await bridge.listWorkspaces()).workspaces.some((w) => w.workspaceId === "ws-keep"), "Truncated fetchWorkspaces must not delete existing workspaces");
    } finally {
      await bridge.shutdown();
      fs.rmSync(dataDir, { recursive: true, force: true });
    }

    // 6. Dynamic getCapabilities() downgrades when host omits workspaces / commands / usage RPCs
    const minDataDir = mkTmpDir("kiteon-paseo-mincaps-");
    const minClient = new MockPaseoDaemonClient();
    (minClient as unknown as Record<string, unknown>).fetchWorkspaces = undefined;
    (minClient as unknown as Record<string, unknown>).listCommands = undefined;
    (minClient as unknown as Record<string, unknown>).listUsageReports = undefined;
    (minClient as unknown as Record<string, unknown>).listProviderUsage = undefined;
    const minBridge = await createPaseoBridgeBackend({ dataDir: minDataDir, clientFactory: () => minClient });
    try {
      const caps = minBridge.getCapabilities();
      assert.equal(caps.capabilities.workspaceHierarchy.level, "unsupported");
      assert.equal(caps.capabilities.commandsAndContext.level, "partial");
      assert.equal(caps.capabilities.providerUsage.level, "partial");
    } finally {
      await minBridge.shutdown();
      fs.rmSync(minDataDir, { recursive: true, force: true });
    }
  });

  it("exports KITEON_CONNECTOR_MANIFEST directly from BUILTIN_CONNECTOR_MANIFESTS.paseo with matching defaultUrl", () => {
    assert.strictEqual(KITEON_CONNECTOR_MANIFEST, BUILTIN_CONNECTOR_MANIFESTS.paseo);
    assert.ok(Object.isFrozen(KITEON_CONNECTOR_MANIFEST));
    assert.equal(KITEON_CONNECTOR_MANIFEST.defaultUrl, DEFAULT_PASEO_URL);
  });
});
