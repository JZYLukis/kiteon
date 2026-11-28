import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import {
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
  boundSyncBatchEvents,
  buildSessionConfigFromAgent,
  createPaseoBridgeBackend,
  mapKiteonPermissionReplyToPaseo,
  mapPaseoAgentToThreadSummary,
  mapPaseoPermissionToKiteon,
  mapPaseoProvidersToEngines,
  mapPaseoTimelineItemToEvent,
  PaseoAgentDirectoryObservation,
  PaseoAgentSnapshotLike,
  PaseoBridgeBackend,
  PaseoDaemonClientLike,
  PaseoProviderEntryLike,
  PaseoSubscriptionHandle,
  PaseoTimelineItemLike,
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
  timelines = new Map<string, MockTimelinePage>();
  commandsByAgent = new Map<string, Array<{ name: string; description?: string }>>();

  refreshProvidersCalls: Array<Record<string, unknown> | undefined> = [];
  createAgentCalls: Array<Record<string, unknown>> = [];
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
    response: { behavior: "allow" | "deny"; selectedActionId?: string; message?: string };
  }> = [];
  setModeCalls: Array<{ agentId: string; modeId: string }> = [];
  setModelCalls: Array<{ agentId: string; modelId: string | null }> = [];
  setThinkingCalls: Array<{ agentId: string; thinkingOptionId: string | null }> = [];
  releasedTimelineSubs = 0;
  releasedDirectoryObs = 0;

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
    response: { behavior: "allow" | "deny"; selectedActionId?: string; message?: string },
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

  usageReportsResult: { reports: Array<Record<string, unknown>> } | null = null;
  usageReportsError: Error | null = null;
  usageReportsForceFlags: boolean[] = [];
  providerUsageResult: { fetchedAt?: string; providers: Array<Record<string, unknown>> } | null = null;
  providerUsageError: Error | null = null;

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
    assert.equal((t1?.payload.diffs as Array<{ path: string }>)[0]!.path, "C:/repo/a.ts");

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
      assert.equal((modeRes.result?.config as SessionConfigSnapshot).currentModeId, "plan");

      const thinkRes = await client.request({
        type: "set_config_option",
        threadId: "uuid-agent-1",
        configId: "thought_level",
        value: "low",
      });
      assert.equal(thinkRes.ok, true);
      assert.equal(
        (thinkRes.result?.config as SessionConfigSnapshot).configOptions.find((o) => o.id === "thought_level")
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
      assert.equal((modelRes.result?.config as SessionConfigSnapshot).currentModelId, "model-beta");
      // model-beta has no thinkingOptions, so thought_level is cleanly omitted
      assert.equal(
        (modelRes.result?.config as SessionConfigSnapshot).configOptions.find((o) => o.id === "thought_level"),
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
      assert.equal((sameEngineSwitch.result?.config as SessionConfigSnapshot).currentModelId, "model-alpha");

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
      assert.equal((renameRes.result?.thread as ThreadSummary).title, "Renamed Session");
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
    const bridge = await createPaseoBridgeBackend({ dataDir, clientFactory: () => mockClient });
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

      // P2-4: Subscribe with afterSeq=500 > hydrated seq 200 -> latestSeq advances to 500 so next event > 500
      const bPromise = waitForMessage(client, (m): m is ThreadSyncBatchMessage => m.type === "sync_batch" && m.threadId === "a-race");
      await client.request({ type: "subscribe_thread", threadId: "a-race", afterSeq: 500 });
      const b = await bPromise;
      assert.equal(b.latestSeq, 500);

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
      assert.ok(ev204.event.seq > 500, "Post-restart event seq must exceed client afterSeq");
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
              { id: "5h", label: "5h Window", usedPct: 37.25, resetsAt: "2026-11-28T15:00:00.000Z", tone: "ok" },
              { id: "wk", label: "Weekly", remainingPct: 120, tone: "warning" },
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
          windows: Array<{ id: string; usedPercent?: number; remainingPercent?: number; tone?: string }>;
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
});
