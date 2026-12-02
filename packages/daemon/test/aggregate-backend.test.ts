import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  BackendCapabilitiesSnapshot,
  DaemonMessage,
  EngineDescriptor,
  EventRecord,
  generateIdentityKeyPair,
  SessionConfigSnapshot,
  ThreadHistoryPage,
  ThreadSummary,
  UsageReportSnapshot,
  WorkspaceDescriptor,
  WorkspaceDirectorySnapshot,
} from "@kiteon/protocol";
import {
  AggregateSessionBackend,
  ClientSubscriber,
  createDaemonError,
  CreateWorkspaceOptions,
  DaemonHub,
  DaemonIdentityHost,
  decodeEngineId,
  decodeNamespacedId,
  decodeSyncEpoch,
  encodeEngineId,
  encodeNamespacedId,
  encodeSyncEpoch,
  EngineListResult,
  KiteonDaemonIdentityHost,
  KiteonNodeClient,
  KiteonSessionBackend,
  KiteonWsServer,
  loadHostConfig,
  parseDaemonCliArgs,
  saveHostConfig,
  SwitchEngineResult,
  ThreadSyncBatchMessage,
  validateAndNormalizeHostConfig,
} from "../src/index.js";
import { IdentityAndTrustStore } from "../src/store/event-journal.js";

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function makeCaps(overrides: Partial<BackendCapabilitiesSnapshot> & {
  backendId: string;
  displayName: string;
  continuityMode: "live_desktop" | "headless_local";
  deleteSemantics: "delete" | "archive";
  workspaceHierarchy?: "native" | "unsupported";
  crossEngineHandoff?: "native" | "partial" | "unsupported";
}): BackendCapabilitiesSnapshot {
  return {
    schemaVersion: 1,
    backendId: overrides.backendId,
    displayName: overrides.displayName,
    continuityMode: overrides.continuityMode,
    protocolSummary: overrides.protocolSummary ?? `${overrides.displayName} protocol`,
    deleteSemantics: overrides.deleteSemantics,
    capabilities: {
      compliantAccess: { level: "native" },
      sessionCrud: { level: overrides.deleteSemantics === "archive" ? "emulated" : "native" },
      turnStreaming: { level: "native" },
      losslessSync: { level: "native" },
      liveDesktopContinuity: {
        level: overrides.continuityMode === "live_desktop" ? "native" : "unsupported",
      },
      processTransparency: { level: "native" },
      structuredDiff: { level: "native" },
      permissionApproval: { level: "native" },
      runtimeControls: { level: "native" },
      imageAttachments: { level: "native" },
      historyPagination: { level: "native" },
      commandsAndContext: { level: "native" },
      workspaceHierarchy: { level: overrides.workspaceHierarchy ?? "unsupported" },
      crossEngineHandoff: { level: overrides.crossEngineHandoff ?? "native" },
      providerUsage: { level: overrides.continuityMode === "live_desktop" ? "native" : "partial" },
    },
  };
}

class MockConnectorBackend implements KiteonSessionBackend {
  readonly connections = new Set<ClientSubscriber>();
  readonly threadSubs = new Map<string, Set<ClientSubscriber>>();
  readonly promptsSent: Array<{ threadId: string; text: string }> = [];
  readonly deletedThreads: string[] = [];
  readonly renamedThreads: Array<{ threadId: string; title: string }> = [];
  readonly switchedEngines: Array<{ threadId: string; engineId: string }> = [];
  shutdownCalls = 0;

  constructor(
    private readonly identityHost: KiteonDaemonIdentityHost,
    private readonly opts: {
      caps: BackendCapabilitiesSnapshot;
      engines: EngineDescriptor[];
      defaultEngineId: string;
      threads: ThreadSummary[];
      workspaces?: WorkspaceDirectorySnapshot;
      failOnListThreads?: boolean;
    },
  ) {}

  get identityStore(): IdentityAndTrustStore {
    return this.identityHost.identityStore;
  }
  issuePairingToken(ttlMs?: number) {
    return this.identityHost.issuePairingToken(ttlMs);
  }
  hasValidPairingTokenId(id: string) {
    return this.identityHost.hasValidPairingTokenId(id);
  }
  verifyAndConsumePairingProof(id: string, hash: Uint8Array, proof: Uint8Array) {
    return this.identityHost.verifyAndConsumePairingProof(id, hash, proof);
  }

  registerConnection(sub: ClientSubscriber): void {
    this.connections.add(sub);
  }
  unregisterConnection(sub: ClientSubscriber): void {
    this.connections.delete(sub);
    for (const set of this.threadSubs.values()) {
      set.delete(sub);
    }
  }

  emitToAll(msg: DaemonMessage): void {
    for (const sub of this.connections) {
      sub.send(msg);
    }
  }

  emitToThread(threadId: string, msg: DaemonMessage): void {
    const subs = this.threadSubs.get(threadId);
    if (!subs) return;
    for (const sub of subs) {
      sub.send(msg);
    }
  }

  listEngines(): EngineListResult {
    return {
      engines: this.opts.engines,
      defaultEngineId: this.opts.defaultEngineId,
    };
  }

  async probeEngineModels(): Promise<EngineListResult> {
    return this.listEngines();
  }

  listThreads(): ThreadSummary[] {
    if (this.opts.failOnListThreads) {
      throw new Error("Simulated connector listThreads failure");
    }
    return [...this.opts.threads];
  }

  async createThread(
    cwdInput: string,
    engineId?: string,
    title?: string,
    _modelId?: string,
    workspaceId?: string,
  ): Promise<ThreadSummary> {
    const created: ThreadSummary = {
      threadId: `raw_${this.opts.caps.backendId}_${this.opts.threads.length + 1}`,
      title: title ?? "Created Thread",
      cwd: cwdInput,
      activeSegmentId: "seg_1",
      activeEngineId: engineId ?? this.opts.defaultEngineId,
      status: "idle",
      latestSeq: 1,
      createdAt: 1000,
      updatedAt: 2000,
      ...(workspaceId ? { workspaceId } : {}),
    };
    this.opts.threads.push(created);
    return created;
  }

  async renameThread(threadId: string, titleInput: string): Promise<ThreadSummary> {
    const t = this.opts.threads.find((x) => x.threadId === threadId);
    if (!t) throw createDaemonError("THREAD_NOT_FOUND", `Missing ${threadId}`);
    t.title = titleInput;
    this.renamedThreads.push({ threadId, title: titleInput });
    return { ...t };
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    this.deletedThreads.push(threadId);
    const idx = this.opts.threads.findIndex((x) => x.threadId === threadId);
    if (idx >= 0) this.opts.threads.splice(idx, 1);
    return { deleted: true, threadId };
  }

  listWorkspaces(): WorkspaceDirectorySnapshot {
    return this.opts.workspaces ?? { supported: false, projects: [], workspaces: [] };
  }

  async createWorkspace(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor> {
    if (!this.opts.workspaces?.supported) {
      throw createDaemonError("UNSUPPORTED_BY_BACKEND", "No workspace support");
    }
    const ws: WorkspaceDescriptor = {
      workspaceId: `ws_${this.opts.workspaces.workspaces.length + 1}`,
      title: options.title ?? "New WS",
      cwd: options.path ?? "/repo/new",
      kind: options.kind,
      ...(options.projectId ? { projectId: options.projectId } : {}),
    };
    this.opts.workspaces.workspaces.push(ws);
    return ws;
  }

  async switchEngine(threadId: string, targetEngineId: string): Promise<SwitchEngineResult> {
    const t = this.opts.threads.find((x) => x.threadId === threadId);
    if (!t) throw createDaemonError("THREAD_NOT_FOUND", `Missing ${threadId}`);
    this.switchedEngines.push({ threadId, engineId: targetEngineId });
    t.activeEngineId = targetEngineId;
    return {
      thread: { ...t },
      segment: {
        segmentId: "seg_2",
        engineId: targetEngineId,
        engineSessionId: "sess_2",
        cwd: t.cwd,
        startedAt: Date.now(),
      },
      config: { configOptions: [], availableCommands: [] },
    };
  }

  subscribeThread(
    threadId: string,
    _afterSeq: number,
    sub: ClientSubscriber,
    syncEpoch?: string,
  ): Promise<ThreadSyncBatchMessage> | ThreadSyncBatchMessage {
    const t = this.opts.threads.find((x) => x.threadId === threadId);
    if (!t) throw createDaemonError("THREAD_NOT_FOUND", `Missing ${threadId}`);
    let set = this.threadSubs.get(threadId);
    if (!set) {
      set = new Set();
      this.threadSubs.set(threadId, set);
    }
    set.add(sub);
    const ev: EventRecord = {
      seq: 1,
      ts: 1500,
      threadId,
      segmentId: "seg_1",
      kind: "message_chunk",
      payload: { text: `epoch=${syncEpoch ?? "none"}` },
    };
    return {
      type: "sync_batch",
      threadId,
      thread: { ...t },
      segments: [
        {
          segmentId: "seg_1",
          engineId: t.activeEngineId,
          engineSessionId: "sess_1",
          cwd: t.cwd,
          startedAt: 1000,
        },
      ],
      events: [ev],
      latestSeq: 1,
      pendingPermissions: [],
      config: { configOptions: [], availableCommands: [] },
      syncEpoch: `raw_epoch_${this.opts.caps.backendId}`,
    };
  }

  getThreadHistory(threadId: string, historyCursor: string): ThreadHistoryPage {
    return {
      threadId,
      events: [
        {
          seq: 1,
          ts: 1100,
          threadId,
          segmentId: "seg_1",
          kind: "user_message",
          payload: { text: `history:${historyCursor}` },
        },
      ],
      hasOlder: false,
      syncEpoch: `raw_epoch_${this.opts.caps.backendId}`,
    };
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    this.threadSubs.get(threadId)?.delete(sub);
  }

  async sendPrompt(threadId: string, text: string): Promise<{ accepted: true }> {
    this.promptsSent.push({ threadId, text });
    return { accepted: true };
  }

  cancelTurn(): { cancelled: boolean } {
    return { cancelled: true };
  }

  replyPermission(): { resolved: true } {
    return { resolved: true };
  }

  async setMode(): Promise<SessionConfigSnapshot> {
    return { configOptions: [], availableCommands: [] };
  }

  async setConfigOption(): Promise<SessionConfigSnapshot> {
    return { configOptions: [], availableCommands: [] };
  }

  getUsage(): UsageReportSnapshot {
    return {
      fetchedAt: Date.now(),
      source: this.opts.caps.backendId,
      providers: [
        {
          id: "prov_1",
          providerId: this.opts.caps.backendId,
          displayName: this.opts.caps.displayName,
          status: "available",
          windows: [],
        },
      ],
      localSummary: {
        activeThreads: this.opts.threads.filter((t) => t.status === "running").length,
        totalThreads: this.opts.threads.length,
        byEngine: { [this.opts.defaultEngineId]: this.opts.threads.length },
      },
    };
  }

  getCapabilities(): BackendCapabilitiesSnapshot {
    return this.opts.caps;
  }

  async shutdown(): Promise<void> {
    this.shutdownCalls += 1;
  }
}

test("Namespacing helpers handle raw IDs containing '::' safely and reject malformed inputs", () => {
  const encoded = encodeNamespacedId("paseo", "agent::with::colons");
  assert.equal(encoded, "kconn::paseo::agent::with::colons");
  assert.deepEqual(decodeNamespacedId(encoded), {
    connectorId: "paseo",
    rawId: "agent::with::colons",
  });
  assert.equal(decodeNamespacedId("plain_thread_id"), null);
  assert.equal(decodeNamespacedId("kconn::BAD_CAPS::t1"), null);
  assert.equal(decodeNamespacedId("kconn::paseo::"), null);

  assert.deepEqual(decodeEngineId(encodeEngineId("acp", "custom::v1")), {
    connectorId: "acp",
    rawEngineId: "custom::v1",
  });
  assert.equal(decodeEngineId("plain_engine"), null);

  const encEpoch = encodeSyncEpoch("paseo", "p1:42");
  assert.equal(decodeSyncEpoch("paseo", encEpoch), "p1:42");
  assert.equal(decodeSyncEpoch("acp", encEpoch), "__mismatched_aggregate_epoch__");
  assert.equal(decodeSyncEpoch("acp", undefined), undefined);
});

test("AggregateSessionBackend routes RPCs, rewrites push events, merges directories, and isolates failures over E2EE", async () => {
  const dir = makeTempDir("kiteon-agg-e2ee-");
  try {
    const idHost = new DaemonIdentityHost(dir, "Agg Hub");

    const paseoCaps = makeCaps({
      backendId: "paseo",
      displayName: "Paseo Desktop Bridge",
      continuityMode: "live_desktop",
      deleteSemantics: "archive",
      workspaceHierarchy: "native",
      crossEngineHandoff: "partial",
    });
    const acpCaps = makeCaps({
      backendId: "acp",
      displayName: "Native ACP Host",
      continuityMode: "headless_local",
      deleteSemantics: "delete",
      workspaceHierarchy: "unsupported",
      crossEngineHandoff: "native",
    });

    const paseoBackend = new MockConnectorBackend(idHost, {
      caps: paseoCaps,
      engines: [{ id: "claude", name: "Claude", isDefault: true }],
      defaultEngineId: "claude",
      threads: [
        {
          threadId: "ag_1",
          title: "Paseo Live Task",
          cwd: "/repo/app",
          activeSegmentId: "s1",
          activeEngineId: "claude",
          status: "running",
          latestSeq: 2,
          createdAt: 100,
          updatedAt: 500,
          projectId: "proj_1",
          workspaceId: "ws_1",
        },
      ],
      workspaces: {
        supported: true,
        projects: [{ projectId: "proj_1", name: "App", rootPath: "/repo/app", kind: "git" }],
        workspaces: [{ workspaceId: "ws_1", title: "main", cwd: "/repo/app", kind: "directory", projectId: "proj_1" }],
      },
    });

    const acpBackend = new MockConnectorBackend(idHost, {
      caps: acpCaps,
      engines: [
        { id: "agy", name: "Antigravity", isDefault: true },
        { id: "zcode", name: "ZCode" },
      ],
      defaultEngineId: "agy",
      threads: [
        {
          threadId: "thr_acp_1",
          title: "ACP Local Task",
          cwd: "/repo/cli",
          activeSegmentId: "s1",
          activeEngineId: "agy",
          status: "idle",
          latestSeq: 1,
          createdAt: 100,
          updatedAt: 900,
        },
      ],
    });

    const agg = await AggregateSessionBackend.create({
      identityHost: idHost,
      defaultConnectorId: "paseo",
      recoveryIntervalMs: 0,
      connectors: [
        {
          connectorId: "paseo",
          displayName: "Paseo Desktop Bridge",
          continuityMode: "live_desktop",
          protocolSummary: "Official @getpaseo/client",
          deleteSemantics: "archive",
          create: async () => paseoBackend,
        },
        {
          connectorId: "acp",
          displayName: "Native ACP Host",
          continuityMode: "headless_local",
          protocolSummary: "Standard ACP over stdio",
          deleteSemantics: "delete",
          create: async () => acpBackend,
        },
      ],
    });

    const server = new KiteonWsServer(agg, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pairing = agg.issuePairingToken(60_000);
    const client = new KiteonNodeClient({
      url: `ws://127.0.0.1:${addr.port}${addr.wsPath}`,
      clientId: "agg_test_client",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: idHost.identityStore.identityPublicKeyBase64Url,
      pairingToken: pairing.token,
    });

    async function rpcOk<T>(msg: Parameters<KiteonNodeClient["request"]>[0]): Promise<T> {
      const resp = await client.request(msg);
      if (!resp.ok) {
        throw new Error(`${resp.error?.code ?? "ERROR"}: ${resp.error?.message ?? "failed"}`);
      }
      return resp.result as T;
    }

    try {
      await client.connect();

      // 1. Capabilities include both connectors and mixed top-level levels
      const capsRes = await rpcOk<{ capabilities: BackendCapabilitiesSnapshot }>({
        type: "get_capabilities",
      });
      const caps = capsRes.capabilities;
      assert.equal(caps.backendId, "aggregate");
      assert.equal(caps.continuityMode, "live_desktop");
      assert.equal(caps.capabilities.liveDesktopContinuity.level, "partial");
      assert.equal(caps.capabilities.workspaceHierarchy.level, "partial");
      assert.equal(caps.connectors?.length, 2);
      assert.equal(caps.connectors?.[0]?.connectorId, "paseo");
      assert.equal(caps.connectors?.[0]?.deleteSemantics, "archive");
      assert.equal(caps.connectors?.[1]?.connectorId, "acp");
      assert.equal(caps.connectors?.[1]?.deleteSemantics, "delete");

      // 2. Unified threads sorted by updatedAt desc with connector metadata & namespaced IDs
      const threadsRes = await rpcOk<{ threads: ThreadSummary[] }>({ type: "list_threads" });
      const threads = threadsRes.threads;
      assert.equal(threads.length, 2);
      assert.equal(threads[0]?.threadId, "kconn::acp::thr_acp_1");
      assert.equal(threads[0]?.connectorId, "acp");
      assert.equal(threads[0]?.activeEngineId, "acp::agy");
      assert.equal(threads[1]?.threadId, "kconn::paseo::ag_1");
      assert.equal(threads[1]?.connectorId, "paseo");
      assert.equal(threads[1]?.workspaceId, "kconn::paseo::ws_1");

      // 3. Engines are prefixed and tagged
      const enginesRes = await rpcOk<EngineListResult>({ type: "list_engines" });
      assert.deepEqual(
        enginesRes.engines.map((e) => e.id),
        ["paseo::claude", "acp::agy", "acp::zcode"],
      );
      assert.equal(enginesRes.defaultEngineId, "paseo::claude");

      // 4. Workspaces are aggregated & namespaced
      const wsDir = await rpcOk<WorkspaceDirectorySnapshot>({ type: "list_workspaces" });
      assert.equal(wsDir.supported, true);
      assert.equal(wsDir.projects[0]?.projectId, "kconn::paseo::proj_1");
      assert.equal(wsDir.workspaces[0]?.workspaceId, "kconn::paseo::ws_1");

      // 5. createThread routes by engineId, workspaceId, and rejects mismatch
      const newAcpRes = await rpcOk<{ thread: ThreadSummary }>({
        type: "create_thread",
        cwd: "/repo/cli",
        engineId: "acp::zcode",
        title: "ZCode Run",
      });
      assert.equal(newAcpRes.thread.connectorId, "acp");
      assert.equal(newAcpRes.thread.activeEngineId, "acp::zcode");

      const newPaseoRes = await rpcOk<{ thread: ThreadSummary }>({
        type: "create_thread",
        cwd: "/repo/app",
        title: "Workspace Tab",
        workspaceId: "kconn::paseo::ws_1",
      });
      assert.equal(newPaseoRes.thread.connectorId, "paseo");
      assert.equal(newPaseoRes.thread.workspaceId, "kconn::paseo::ws_1");

      await assert.rejects(
        () =>
          rpcOk({
            type: "create_thread",
            cwd: "/repo/app",
            engineId: "acp::agy",
            title: "Bad Mix",
            workspaceId: "kconn::paseo::ws_1",
          }),
        /does not belong to workspace connector/,
      );

      // 6. Subscribe + live event rewriting + sendPrompt + syncEpoch isolation
      const batchWait = new Promise<ThreadSyncBatchMessage>((resolve) => {
        const handler = (m: DaemonMessage) => {
          if (m.type === "sync_batch" && m.threadId === "kconn::acp::thr_acp_1") {
            client.off("message", handler);
            resolve(m);
          }
        };
        client.on("message", handler);
      });
      await rpcOk({ type: "subscribe_thread", threadId: "kconn::acp::thr_acp_1", afterSeq: 0 });
      const batch = await batchWait;
      assert.equal(batch.threadId, "kconn::acp::thr_acp_1");
      assert.equal(batch.syncEpoch, "agg:acp:raw_epoch_acp");

      await rpcOk({ type: "send_prompt", threadId: "kconn::acp::thr_acp_1", text: "Hello ACP" });
      assert.deepEqual(acpBackend.promptsSent, [{ threadId: "thr_acp_1", text: "Hello ACP" }]);
      assert.equal(paseoBackend.promptsSent.length, 0);

      // Push event emitted by child arrives rewritten in aggregated namespace
      const pushWait = new Promise<DaemonMessage>((resolve) => {
        const handler = (m: DaemonMessage) => {
          if (m.type === "event" && m.event.seq === 99) {
            client.off("message", handler);
            resolve(m);
          }
        };
        client.on("message", handler);
      });
      acpBackend.emitToThread("thr_acp_1", {
        type: "event",
        event: {
          seq: 99,
          ts: Date.now(),
          threadId: "thr_acp_1",
          segmentId: "s1",
          kind: "message_chunk",
          payload: { text: "streamed" },
        },
      });
      const pushed = await pushWait;
      assert.equal(pushed.type, "event");
      if (pushed.type === "event") {
        assert.equal(pushed.event.threadId, "kconn::acp::thr_acp_1");
      }

      // 7. Same-connector switchEngine works; cross-connector switchEngine rejected cleanly
      const switched = await rpcOk<SwitchEngineResult>({
        type: "switch_engine",
        threadId: "kconn::acp::thr_acp_1",
        engineId: "acp::zcode",
      });
      assert.equal(switched.thread.activeEngineId, "acp::zcode");
      await assert.rejects(
        () =>
          rpcOk({
            type: "switch_engine",
            threadId: "kconn::acp::thr_acp_1",
            engineId: "paseo::claude",
          }),
        /Cannot hand off/,
      );

      // 8. Usage aggregates across both connectors
      const usageRes = await rpcOk<{ usage: UsageReportSnapshot }>({ type: "get_usage" });
      assert.equal(usageRes.usage.source, "aggregate");
      assert.equal(usageRes.usage.providers.length, 2);
      assert.equal(usageRes.usage.localSummary.activeThreads, 1);
      assert.equal(usageRes.usage.localSummary.totalThreads, 4);

      // 9. Delete routes cleanly to owning connector
      await rpcOk({ type: "delete_thread", threadId: "kconn::paseo::ag_1" });
      assert.deepEqual(paseoBackend.deletedThreads, ["ag_1"]);
      assert.equal(acpBackend.deletedThreads.length, 0);
    } finally {
      await client.close();
      await server.close();
      await agg.shutdown();
      assert.equal(paseoBackend.shutdownCalls, 1);
      assert.equal(acpBackend.shutdownCalls, 1);
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("AggregateSessionBackend isolates an offline connector at boot and auto-recovers when it comes online", async () => {
  const dir = makeTempDir("kiteon-agg-fault-");
  try {
    const idHost = new DaemonIdentityHost(dir, "Fault Hub");
    let paseoReachable = false;

    const acpBackend = new MockConnectorBackend(idHost, {
      caps: makeCaps({
        backendId: "acp",
        displayName: "Native ACP Host",
        continuityMode: "headless_local",
        deleteSemantics: "delete",
      }),
      engines: [{ id: "agy", name: "Antigravity", isDefault: true }],
      defaultEngineId: "agy",
      threads: [
        {
          threadId: "t_acp",
          title: "Healthy ACP",
          cwd: "/repo",
          activeSegmentId: "s1",
          activeEngineId: "agy",
          status: "idle",
          latestSeq: 1,
          createdAt: 1,
          updatedAt: 10,
        },
      ],
    });
    const paseoBackend = new MockConnectorBackend(idHost, {
      caps: makeCaps({
        backendId: "paseo",
        displayName: "Paseo Desktop Bridge",
        continuityMode: "live_desktop",
        deleteSemantics: "archive",
        workspaceHierarchy: "native",
      }),
      engines: [{ id: "claude", name: "Claude", isDefault: true }],
      defaultEngineId: "claude",
      threads: [
        {
          threadId: "t_paseo",
          title: "Recovered Paseo",
          cwd: "/repo/paseo",
          activeSegmentId: "s1",
          activeEngineId: "claude",
          status: "idle",
          latestSeq: 1,
          createdAt: 2,
          updatedAt: 20,
        },
      ],
    });

    const agg = await AggregateSessionBackend.create({
      identityHost: idHost,
      recoveryIntervalMs: 0,
      connectors: [
        {
          connectorId: "paseo",
          displayName: "Paseo Desktop Bridge",
          continuityMode: "live_desktop",
          protocolSummary: "Official @getpaseo/client",
          deleteSemantics: "archive",
          create: async () => {
            if (!paseoReachable) throw new Error("ECONNREFUSED 127.0.0.1:6767");
            return paseoBackend;
          },
        },
        {
          connectorId: "acp",
          displayName: "Native ACP Host",
          continuityMode: "headless_local",
          protocolSummary: "Standard ACP over stdio",
          deleteSemantics: "delete",
          create: async () => acpBackend,
        },
      ],
    });

    const received: DaemonMessage[] = [];
    const sub: ClientSubscriber = { clientId: "c1", send: (m) => received.push(m) };
    agg.registerConnection(sub);

    // Initially Paseo is offline, ACP works cleanly
    const initialCaps = await agg.getCapabilities();
    assert.equal(initialCaps.connectors?.[0]?.status, "offline");
    assert.match(initialCaps.connectors?.[0]?.error ?? "", /ECONNREFUSED/);
    assert.equal(initialCaps.connectors?.[1]?.status, "online");

    const initialThreads = await agg.listThreads();
    assert.equal(initialThreads.length, 1);
    assert.equal(initialThreads[0]?.threadId, "kconn::acp::t_acp");

    await assert.rejects(() => agg.sendPrompt("kconn::paseo::t_paseo", "hi"), (err: unknown) => {
      return (err as { code?: string })?.code === "CONNECTOR_OFFLINE";
    });

    // Bring Paseo online and trigger recovery
    paseoReachable = true;
    await agg.retryOfflineConnectors();

    const recoveredCaps = await agg.getCapabilities();
    assert.equal(recoveredCaps.connectors?.[0]?.status, "online");
    const recoveredThreads = await agg.listThreads();
    assert.equal(recoveredThreads.length, 2);
    assert.ok(received.some((m) => m.type === "thread_updated" && m.thread.threadId === "kconn::paseo::t_paseo"));
    assert.ok(received.some((m) => m.type === "engines_updated" && m.engines.length === 2));

    await agg.shutdown();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("Lossless config.json migration, --backends CLI parsing, and DaemonHub hot multi-connector switch preserve identity", async () => {
  const dir = makeTempDir("kiteon-agg-cfg-");
  try {
    // Legacy v1 config without enabledBackends migrates losslessly
    const migrated = validateAndNormalizeHostConfig({
      version: 1,
      daemonName: "Legacy Studio",
      backend: "paseo",
      paseo: { url: "ws://127.0.0.1:6767/ws", allowInsecureRemote: false },
    });
    assert.equal(migrated.backend, "paseo");
    assert.deepEqual(migrated.enabledBackends, ["paseo"]);

    saveHostConfig(dir, migrated);
    const loaded = loadHostConfig(dir);
    assert.deepEqual(loaded.enabledBackends, ["paseo"]);

    // CLI --backends and KITEON_BACKENDS
    const cliOpts = parseDaemonCliArgs(["--backends", "paseo,acp"]);
    assert.deepEqual(cliOpts.enabledBackends, ["paseo", "acp"]);
    assert.equal(cliOpts.backend, "paseo");

    const envOpts = parseDaemonCliArgs([], { KITEON_BACKENDS: "acp,paseo" });
    assert.deepEqual(envOpts.enabledBackends, ["acp", "paseo"]);
    assert.equal(envOpts.backend, "acp");

    // DaemonHub hot-switches from single-backend to multi-backend preserving Ed25519 identity
    const hub = new DaemonHub({
      dataDir: dir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: validateAndNormalizeHostConfig({ backend: "acp" }),
      backendFactory: async ({ config, identityHost }) => {
        const makeAcp = () =>
          new MockConnectorBackend(identityHost, {
            caps: makeCaps({
              backendId: "acp",
              displayName: "Native ACP Host",
              continuityMode: "headless_local",
              deleteSemantics: "delete",
            }),
            engines: [{ id: "agy", name: "Antigravity", isDefault: true }],
            defaultEngineId: "agy",
            threads: [],
          });
        const makePaseo = () =>
          new MockConnectorBackend(identityHost, {
            caps: makeCaps({
              backendId: "paseo",
              displayName: "Paseo Desktop Bridge",
              continuityMode: "live_desktop",
              deleteSemantics: "archive",
              workspaceHierarchy: "native",
            }),
            engines: [{ id: "claude", name: "Claude", isDefault: true }],
            defaultEngineId: "claude",
            threads: [],
          });
        if (config.enabledBackends.length === 1) {
          return config.enabledBackends[0] === "paseo" ? makePaseo() : makeAcp();
        }
        return AggregateSessionBackend.create({
          identityHost,
          recoveryIntervalMs: 0,
          connectors: config.enabledBackends.map((k) => ({
            connectorId: k,
            displayName: k === "paseo" ? "Paseo Desktop Bridge" : "Native ACP Host",
            continuityMode: k === "paseo" ? "live_desktop" : "headless_local",
            protocolSummary: k,
            deleteSemantics: k === "paseo" ? "archive" : "delete",
            create: async () => (k === "paseo" ? makePaseo() : makeAcp()),
          })),
        });
      },
    });

    try {
      await hub.start();
      const originalPub = hub.identityHost.identityStore.identityPublicKeyBase64Url;
      const before = await hub.getStatusSnapshot();
      assert.equal(before.capabilities.backendId, "acp");
      assert.equal(before.capabilities.connectors, undefined);

      const res = await hub.applyConfigAndReload({
        enabledBackends: ["paseo", "acp"],
      });
      assert.equal(res.backendSwitched, true);
      assert.deepEqual(res.config.enabledBackends, ["paseo", "acp"]);
      assert.equal(hub.identityHost.identityStore.identityPublicKeyBase64Url, originalPub);

      const after = await hub.getStatusSnapshot();
      assert.equal(after.capabilities.backendId, "aggregate");
      assert.equal(after.capabilities.connectors?.length, 2);
      assert.equal(after.engines.length, 2);
    } finally {
      await hub.shutdown();
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("Batch 5.6-B review regressions: payload ID rewriting, pre-primed directory push merge, in-flight unsubscribe cleanup & commutative CLI flags", async () => {
  const dir = makeTempDir("kiteon-agg-reg-");
  try {
    // 1. --backend and --backends are order-independent (commutative)
    const orderA = parseDaemonCliArgs(["--backend", "acp", "--backends", "paseo,acp"]);
    const orderB = parseDaemonCliArgs(["--backends", "paseo,acp", "--backend", "acp"]);
    assert.deepEqual(orderA.enabledBackends, ["paseo", "acp"]);
    assert.deepEqual(orderB.enabledBackends, ["paseo", "acp"]);
    assert.equal(orderA.backend, "acp");
    assert.equal(orderB.backend, "acp");

    const idHost = new DaemonIdentityHost(dir, "Reg Hub");
    let releaseHydration!: () => void;
    const hydrationGate = new Promise<void>((r) => {
      releaseHydration = r;
    });

    const paseoBackend = new MockConnectorBackend(idHost, {
      caps: makeCaps({
        backendId: "paseo",
        displayName: "Paseo Desktop Bridge",
        continuityMode: "live_desktop",
        deleteSemantics: "archive",
        workspaceHierarchy: "native",
      }),
      engines: [{ id: "claude", name: "Claude", isDefault: true }],
      defaultEngineId: "claude",
      threads: [
        {
          threadId: "ag_slow",
          title: "Slow Hydrate",
          cwd: "/repo/a",
          activeSegmentId: "s1",
          activeEngineId: "claude",
          status: "idle",
          latestSeq: 1,
          createdAt: 1,
          updatedAt: 10,
        },
      ],
      workspaces: {
        supported: true,
        projects: [{ projectId: "p1", name: "Alpha", rootPath: "/repo/a", kind: "git" }],
        workspaces: [{ workspaceId: "w1", title: "main", cwd: "/repo/a", kind: "directory", projectId: "p1" }],
      },
    });
    const origSub = paseoBackend.subscribeThread.bind(paseoBackend);
    paseoBackend.subscribeThread = (async (tid, afterSeq, sub, epoch) => {
      await hydrationGate;
      return origSub(tid, afterSeq, sub, epoch);
    }) as typeof paseoBackend.subscribeThread;

    const acpBackend = new MockConnectorBackend(idHost, {
      caps: makeCaps({
        backendId: "acp",
        displayName: "Native ACP Host",
        continuityMode: "headless_local",
        deleteSemantics: "delete",
      }),
      engines: [{ id: "agy", name: "Antigravity", isDefault: true }],
      defaultEngineId: "agy",
      threads: [
        {
          threadId: "t_acp",
          title: "ACP Task",
          cwd: "/repo/b",
          activeSegmentId: "s1",
          activeEngineId: "agy",
          status: "idle",
          latestSeq: 1,
          createdAt: 1,
          updatedAt: 20,
        },
      ],
    });

    const agg = await AggregateSessionBackend.create({
      identityHost: idHost,
      recoveryIntervalMs: 0,
      connectors: [
        {
          connectorId: "paseo",
          displayName: "Paseo Desktop Bridge",
          continuityMode: "live_desktop",
          protocolSummary: "Official @getpaseo/client",
          deleteSemantics: "archive",
          create: async () => paseoBackend,
        },
        {
          connectorId: "acp",
          displayName: "Native ACP Host",
          continuityMode: "headless_local",
          protocolSummary: "Standard ACP over stdio",
          deleteSemantics: "delete",
          create: async () => acpBackend,
        },
      ],
    });

    try {
      const c1Msgs: DaemonMessage[] = [];
      const c2Msgs: DaemonMessage[] = [];
      const c1: ClientSubscriber = { clientId: "c1", send: (m) => c1Msgs.push(m) };
      const c2: ClientSubscriber = { clientId: "c2", send: (m) => c2Msgs.push(m) };
      agg.registerConnection(c1);
      agg.registerConnection(c2);

      // 2. Early engines_updated from ACP before any listEngines() STILL preserves primed Paseo engines
      acpBackend.emitToAll({
        type: "engines_updated",
        engines: [{ id: "agy", name: "Antigravity", isDefault: true }],
        defaultEngineId: "agy",
      });
      const engMsg = c1Msgs.find((m) => m.type === "engines_updated");
      assert.ok(engMsg && engMsg.type === "engines_updated");
      assert.deepEqual(
        engMsg.engines.map((e) => e.id),
        ["paseo::claude", "acp::agy"],
      );
      // Broadcast proxy registered once per slot (not N times per client)
      assert.equal(acpBackend.connections.size, 1);

      // 3. permission_request & segment_started payloads rewrite inner threadId / engineId / previousEngineId
      await agg.subscribeThread("kconn::acp::t_acp", 0, c1);
      acpBackend.emitToThread("t_acp", {
        type: "event",
        event: {
          seq: 2,
          ts: Date.now(),
          threadId: "t_acp",
          segmentId: "s2",
          kind: "segment_started",
          payload: { engineId: "zcode", previousEngineId: "agy" },
        },
      });
      acpBackend.emitToThread("t_acp", {
        type: "event",
        event: {
          seq: 3,
          ts: Date.now(),
          threadId: "t_acp",
          segmentId: "s2",
          kind: "permission_request",
          payload: { requestId: "req_1", threadId: "t_acp", title: "Run tests" },
        },
      });
      const segEv = c1Msgs.find((m) => m.type === "event" && m.event.kind === "segment_started");
      assert.ok(segEv && segEv.type === "event");
      assert.equal(segEv.event.payload.engineId, "acp::zcode");
      assert.equal(segEv.event.payload.previousEngineId, "acp::agy");

      const permEv = c1Msgs.find((m) => m.type === "event" && m.event.kind === "permission_request");
      assert.ok(permEv && permEv.type === "event");
      assert.equal(permEv.event.payload.threadId, "kconn::acp::t_acp");

      // 4. Unregistering while subscribeThread hydration is in-flight immediately cleans up child subscription
      const pendingSub = agg.subscribeThread("kconn::paseo::ag_slow", 0, c2);
      agg.unregisterConnection(c2);
      releaseHydration();
      await pendingSub;
      assert.equal(paseoBackend.threadSubs.get("ag_slow")?.size ?? 0, 0);

      // 5. Unknown unprefixed engineId rejected cleanly instead of silently routing to default
      await assert.rejects(
        () => agg.createThread("/repo", "unknown_raw_engine"),
        /Ambiguous or unknown unprefixed engineId/,
      );

      // 6. Parallel review regressions: unknown connector in probeEngineModels throws INVALID_MESSAGE
      //    and mismatched unprefixed engineId with workspaceId is rejected cleanly.
      await assert.rejects(
        () => agg.probeEngineModels({ engineId: "ghost::eng" }),
        (err: unknown) => (err as { code?: string })?.code === "INVALID_MESSAGE",
      );
      await assert.rejects(
        () => agg.createThread("/repo", "agy", "Bad combo", undefined, "kconn::paseo::ws_1"),
        (err: unknown) => (err as { code?: string })?.code === "INVALID_MESSAGE",
      );
    } finally {
      await agg.shutdown();
      assert.equal(acpBackend.connections.size, 0);
      assert.equal(paseoBackend.connections.size, 0);
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
