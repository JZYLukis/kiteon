import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  computePairingProof,
  computeRelayChannelId,
  DaemonMessage,
  EngineDescriptor,
  EventRecord,
  fromBase64Url,
  generateIdentityKeyPair,
  KEY_BYTES,
  SessionConfigSnapshot,
  ThreadSummary,
} from "@kiteon/protocol";
import { KiteonRelayServer } from "@kiteon/relay";
import {
  ClientSubscriber,
  createDaemonError,
  DaemonCore,
  DaemonIdentityHost,
  DEFAULT_PASEO_DAEMON_URL,
  KiteonNodeClient,
  KiteonSessionBackend,
  KiteonWsServer,
  parseDaemonCliArgs,
  RelayUplinkClient,
  ThreadSyncBatchMessage,
} from "../src/index.js";

function waitForClientMessage(
  client: KiteonNodeClient,
  predicate: (msg: DaemonMessage) => boolean,
  timeoutMs = 5_000,
): Promise<DaemonMessage> {
  return new Promise((resolve, reject) => {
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

class MockAsyncBridgeBackend extends DaemonIdentityHost implements KiteonSessionBackend {
  readonly connections = new Set<ClientSubscriber>();
  readonly subscriptions = new Map<string, Set<ClientSubscriber>>();
  readonly unsubscribeCalls: string[] = [];
  readonly sentPrompts: string[] = [];
  private readonly threads = new Map<string, ThreadSummary>();
  private readonly events = new Map<string, EventRecord[]>();
  private readonly engines: EngineDescriptor[] = [
    {
      id: "bridge-engine",
      name: "Bridge Engine",
      isDefault: true,
      models: [{ value: "model-a", name: "Model A" }],
      defaultModelId: "model-a",
    },
  ];
  subscribeDelayMs = 0;
  onSubscribeEntered?: () => void;

  constructor(dataDir: string, daemonName = "Kiteon Host") {
    super(dataDir, daemonName);
    const now = Date.now();
    this.threads.set("thr_bridge_1", {
      threadId: "thr_bridge_1",
      title: "Bridge Session",
      cwd: "/workspace/demo",
      activeSegmentId: "seg_1",
      activeEngineId: "bridge-engine",
      status: "idle",
      latestSeq: 1,
      createdAt: now,
      updatedAt: now,
    });
    this.events.set("thr_bridge_1", [
      {
        seq: 1,
        ts: now,
        threadId: "thr_bridge_1",
        segmentId: "seg_1",
        kind: "user_message",
        payload: { text: "Hello from desktop" },
      },
    ]);
  }

  registerConnection(sub: ClientSubscriber): void {
    this.connections.add(sub);
  }

  unregisterConnection(sub: ClientSubscriber): void {
    this.connections.delete(sub);
    for (const [tid, set] of this.subscriptions.entries()) {
      set.delete(sub);
      if (set.size === 0) this.subscriptions.delete(tid);
    }
  }

  async listEngines() {
    return { engines: this.engines, defaultEngineId: "bridge-engine" };
  }

  async probeEngineModels() {
    return this.listEngines();
  }

  async listThreads(): Promise<ThreadSummary[]> {
    return Array.from(this.threads.values());
  }

  async createThread(cwd: string, engineId = "bridge-engine", title = "New Bridge"): Promise<ThreadSummary> {
    const now = Date.now();
    const t: ThreadSummary = {
      threadId: `thr_${this.threads.size + 1}`,
      title,
      cwd,
      activeSegmentId: "seg_1",
      activeEngineId: engineId,
      status: "idle",
      latestSeq: 0,
      createdAt: now,
      updatedAt: now,
    };
    this.threads.set(t.threadId, t);
    this.events.set(t.threadId, []);
    return t;
  }

  async renameThread(threadId: string, title: string): Promise<ThreadSummary> {
    const t = this.threads.get(threadId);
    if (!t) throw createDaemonError("THREAD_NOT_FOUND", "Thread not found");
    t.title = title;
    return { ...t };
  }

  async deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }> {
    this.threads.delete(threadId);
    return { deleted: true, threadId };
  }

  async switchEngine(): Promise<never> {
    throw createDaemonError("UNSUPPORTED_IN_BRIDGE", "Cross-engine switch requires a new session");
  }

  async subscribeThread(threadId: string, afterSeq: number, sub: ClientSubscriber): Promise<ThreadSyncBatchMessage> {
    this.onSubscribeEntered?.();
    if (this.subscribeDelayMs > 0) {
      await new Promise((r) => setTimeout(r, this.subscribeDelayMs));
    }
    const thread = this.threads.get(threadId);
    if (!thread) throw createDaemonError("THREAD_NOT_FOUND", "Thread not found");
    let set = this.subscriptions.get(threadId);
    if (!set) {
      set = new Set();
      this.subscriptions.set(threadId, set);
    }
    set.add(sub);
    const evs = (this.events.get(threadId) ?? []).filter((e) => e.seq > afterSeq);
    return {
      type: "sync_batch",
      threadId,
      thread,
      segments: [
        {
          segmentId: thread.activeSegmentId,
          engineId: thread.activeEngineId,
          engineSessionId: threadId,
          cwd: thread.cwd,
          startedAt: thread.createdAt,
        },
      ],
      events: evs,
      latestSeq: thread.latestSeq,
      pendingPermissions: [],
      config: {
        currentModelId: "model-a",
        currentModeId: "build",
        configOptions: [],
        availableCommands: [],
      },
    };
  }

  unsubscribeThread(threadId: string, sub: ClientSubscriber): void {
    this.unsubscribeCalls.push(threadId);
    const set = this.subscriptions.get(threadId);
    if (!set) return;
    set.delete(sub);
    if (set.size === 0) this.subscriptions.delete(threadId);
  }

  async sendPrompt(threadId: string, text: string): Promise<{ accepted: true }> {
    this.sentPrompts.push(text);
    const thread = this.threads.get(threadId);
    if (!thread) throw createDaemonError("THREAD_NOT_FOUND", "Thread not found");
    const nextSeq = thread.latestSeq + 1;
    thread.latestSeq = nextSeq;
    const ev: EventRecord = {
      seq: nextSeq,
      ts: Date.now(),
      threadId,
      segmentId: thread.activeSegmentId,
      kind: "message_chunk",
      payload: { text: `echo:${text}` },
    };
    this.events.get(threadId)?.push(ev);
    for (const sub of this.subscriptions.get(threadId) ?? []) {
      sub.send({ type: "event", event: ev });
    }
    return { accepted: true };
  }

  async cancelTurn(): Promise<{ cancelled: boolean }> {
    return { cancelled: true };
  }

  async replyPermission(): Promise<{ resolved: true }> {
    return { resolved: true };
  }

  async setMode(_threadId: string, modeId: string): Promise<SessionConfigSnapshot> {
    return { currentModeId: modeId, configOptions: [], availableCommands: [] };
  }

  async setConfigOption(_threadId: string, _configId: string, value: string): Promise<SessionConfigSnapshot> {
    return { currentModelId: value, configOptions: [], availableCommands: [] };
  }

  async shutdown(): Promise<void> {
    this.connections.clear();
    this.subscriptions.clear();
  }
}

test("Pluggable KiteonSessionBackend shares DaemonIdentityHost across ACP <-> Bridge swap with zero re-pairing & cleans up mid-async disconnect", async () => {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-backend-swap-"));
  try {
    // 1. Pair client once against native DaemonCore (ACP backend)
    const acpCore = new DaemonCore({ dataDir, daemonName: "Swappable Host" });
    const acpServer = new KiteonWsServer(acpCore, { host: "127.0.0.1", port: 0 });
    const acpAddr = await acpServer.start();
    const acpUrl = `ws://127.0.0.1:${acpAddr.port}${acpAddr.wsPath}`;
    const originalDaemonId = acpCore.identityStore.daemonId;
    const originalChannelId = computeRelayChannelId(acpCore.identityStore.identityKeyPair.publicKey);

    const pairing = acpCore.issuePairingToken();
    const phoneIdentity = generateIdentityKeyPair();
    const client = new KiteonNodeClient({
      url: acpUrl,
      clientId: "phone_swap_1",
      clientLabel: "Test Phone",
      clientIdentity: phoneIdentity,
      pinnedDaemonIdentityPub: acpCore.identityStore.identityPublicKeyBase64Url,
      pairingToken: pairing.token,
    });
    const pairReady = await client.connect();
    assert.equal(pairReady.daemonId, originalDaemonId);
    assert.equal(pairReady.paired, true);

    // Native ACP DaemonCore.getUsage() returns local thread/engine summary with zero outbound calls
    const acpUsageRes = await client.request({ type: "get_usage", forceRefresh: true });
    assert.equal(acpUsageRes.ok, true);
    const acpUsage = acpUsageRes.result?.usage as {
      source: string;
      providers: unknown[];
      localSummary: { activeThreads: number; totalThreads: number; byEngine: Record<string, number> };
    };
    assert.equal(acpUsage.source, "acp");
    assert.deepEqual(acpUsage.providers, []);
    assert.equal(acpUsage.localSummary.activeThreads, 0);
    assert.equal(acpUsage.localSummary.totalThreads, 0);

    await client.close();
    await acpServer.close();
    await acpCore.shutdown();

    // 2. Restart with a completely different async KiteonSessionBackend on the SAME dataDir
    const bridge = new MockAsyncBridgeBackend(dataDir, "Swappable Host");
    assert.equal(bridge.identityStore.daemonId, originalDaemonId);
    assert.equal(computeRelayChannelId(bridge.identityStore.identityKeyPair.publicKey), originalChannelId);

    const bridgeServer = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const bridgeAddr = await bridgeServer.start();
    const bridgeUrl = `ws://127.0.0.1:${bridgeAddr.port}${bridgeAddr.wsPath}`;

    try {
      // Reconnect WITHOUT pairingToken -> succeeds via persisted shared Ed25519 trust store!
      const reconnectedClient = new KiteonNodeClient({
        url: bridgeUrl,
        clientId: "phone_swap_1",
        clientLabel: "Test Phone",
        clientIdentity: phoneIdentity,
        pinnedDaemonIdentityPub: bridge.identityStore.identityPublicKeyBase64Url,
      });
      const reconReady = await reconnectedClient.connect();
      assert.equal(reconReady.daemonId, originalDaemonId);

      // Async listEngines, listThreads, subscribeThread, sendPrompt, cancelTurn, replyPermission, switchEngine error
      const engRes = await reconnectedClient.request({ type: "list_engines" });
      assert.equal(engRes.ok, true);
      assert.equal((engRes.result?.engines as EngineDescriptor[])[0]?.id, "bridge-engine");

      const listRes = await reconnectedClient.request({ type: "list_threads" });
      assert.equal(listRes.ok, true);
      assert.equal((listRes.result?.threads as ThreadSummary[])[0]?.threadId, "thr_bridge_1");

      const syncPromise = waitForClientMessage(
        reconnectedClient,
        (m) => m.type === "sync_batch" && m.threadId === "thr_bridge_1",
      );
      const subRes = await reconnectedClient.request({
        type: "subscribe_thread",
        threadId: "thr_bridge_1",
        afterSeq: 0,
      });
      assert.equal(subRes.ok, true);
      const syncBatch = await syncPromise;
      assert.equal(syncBatch.type, "sync_batch");
      if (syncBatch.type === "sync_batch") {
        assert.equal(syncBatch.events.length, 1);
      }

      const evPromise = waitForClientMessage(
        reconnectedClient,
        (m) => m.type === "event" && m.event.seq === 2,
      );
      const sendRes = await reconnectedClient.request({
        type: "send_prompt",
        threadId: "thr_bridge_1",
        text: "ping",
      });
      assert.equal(sendRes.ok, true);
      const ev = await evPromise;
      assert.equal(ev.type, "event");
      if (ev.type === "event") {
        assert.equal(ev.event.payload.text, "echo:ping");
      }

      const cancelRes = await reconnectedClient.request({ type: "cancel_turn", threadId: "thr_bridge_1" });
      assert.equal(cancelRes.ok, true);
      assert.equal(cancelRes.result?.cancelled, true);

      const permRes = await reconnectedClient.request({
        type: "reply_permission",
        threadId: "thr_bridge_1",
        requestId: "p1",
        outcome: "selected",
        optionId: "allow",
      });
      assert.equal(permRes.ok, true);

      const switchRes = await reconnectedClient.request({
        type: "switch_engine",
        threadId: "thr_bridge_1",
        engineId: "other",
      });
      assert.equal(switchRes.ok, false);
      assert.equal(switchRes.error?.code, "UNSUPPORTED_IN_BRIDGE");

      // Backend omitting optional getUsage still returns an accurate localSummary fallback
      const bridgeUsageRes = await reconnectedClient.request({ type: "get_usage" });
      assert.equal(bridgeUsageRes.ok, true);
      const bridgeUsage = bridgeUsageRes.result?.usage as {
        source: string;
        providers: unknown[];
        localSummary: { totalThreads: number; byEngine: Record<string, number> };
      };
      assert.equal(bridgeUsage.source, "acp");
      assert.deepEqual(bridgeUsage.providers, []);
      assert.equal(bridgeUsage.localSummary.totalThreads, 1);
      assert.deepEqual(bridgeUsage.localSummary.byEngine, { "bridge-engine": 1 });

      await reconnectedClient.close();

      // 3. Mid-flight disconnect during async subscribeThread cleans up leaked subscriber
      const client2 = new KiteonNodeClient({
        url: bridgeUrl,
        clientId: "phone_swap_1",
        clientLabel: "Test Phone",
        clientIdentity: phoneIdentity,
        pinnedDaemonIdentityPub: bridge.identityStore.identityPublicKeyBase64Url,
      });
      await client2.connect();
      bridge.subscribeDelayMs = 150;
      let enteredResolve!: () => void;
      const enteredPromise = new Promise<void>((r) => {
        enteredResolve = r;
      });
      bridge.onSubscribeEntered = () => enteredResolve();
      const pendingSub = client2
        .request({ type: "subscribe_thread", threadId: "thr_bridge_1", afterSeq: 0 })
        .catch(() => undefined);
      await enteredPromise;
      await client2.close();
      await pendingSub;
      await new Promise((r) => setTimeout(r, 250));
      assert.equal(bridge.subscriptions.size, 0, "Disconnected socket must never remain in backend subscriptions");
      assert.ok(bridge.unsubscribeCalls.includes("thr_bridge_1"));

      // 4. P1-2 regression: fast-lane cancel_turn aborts a send_prompt still queued behind an earlier slow op
      const client3 = new KiteonNodeClient({
        url: bridgeUrl,
        clientId: "phone_swap_1",
        clientLabel: "Test Phone",
        clientIdentity: phoneIdentity,
        pinnedDaemonIdentityPub: bridge.identityStore.identityPublicKeyBase64Url,
      });
      await client3.connect();
      bridge.subscribeDelayMs = 150;
      const beforeCount = bridge.sentPrompts.length;
      const slowSub = client3.request({ type: "subscribe_thread", threadId: "thr_bridge_1", afterSeq: 0 });
      const queuedPrompt = client3.request({
        type: "send_prompt",
        threadId: "thr_bridge_1",
        text: "must-not-execute",
      });
      const fastCancel = await client3.request({ type: "cancel_turn", threadId: "thr_bridge_1" });
      assert.equal(fastCancel.ok, true);
      assert.equal(fastCancel.result?.cancelled, true);
      await slowSub;
      const queuedPromptRes = await queuedPrompt;
      assert.equal(queuedPromptRes.ok, true);
      assert.equal(bridge.sentPrompts.length, beforeCount, "Cancelled queued prompt must never reach backend.sendPrompt");
      await client3.close();

      // 5. P3-6 regression: RelayUplinkClient works over KiteonSessionBackend (MockAsyncBridgeBackend)
      const relayServer = new KiteonRelayServer({ host: "127.0.0.1", port: 0 });
      const relayAddr = await relayServer.start();
      const relayBase = `ws://127.0.0.1:${relayAddr.port}`;
      const uplink = new RelayUplinkClient({
        core: bridge,
        router: bridgeServer.sessionRouter,
        relayBaseUrl: relayBase,
      });
      try {
        uplink.start();
        await uplink.waitUntilConnected(5_000);
        const relayClient = new KiteonNodeClient({
          url: uplink.clientUrl,
          clientId: "phone_swap_1",
          clientLabel: "Relay Phone",
          clientIdentity: phoneIdentity,
          pinnedDaemonIdentityPub: bridge.identityStore.identityPublicKeyBase64Url,
        });
        const relayReady = await relayClient.connect();
        assert.equal(relayReady.daemonId, originalDaemonId);
        const relayEngines = await relayClient.request({ type: "list_engines" });
        assert.equal(relayEngines.ok, true);
        assert.equal((relayEngines.result?.engines as EngineDescriptor[])[0]?.id, "bridge-engine");
        await relayClient.close();
      } finally {
        await uplink.stop();
        await relayServer.stop();
      }
    } finally {
      await bridgeServer.close();
      await bridge.shutdown();
    }

    // 6. P2-3 regression: DaemonIdentityHost rejects invalid TTLs, caps active tokens at 32, and consumes atomically
    const idHost = new DaemonIdentityHost(dataDir, "Bounds Host");
    assert.throws(() => idHost.issuePairingToken(Number.NaN), /Invalid pairing token TTL/);
    assert.throws(() => idHost.issuePairingToken(0), /Invalid pairing token TTL/);
    assert.throws(() => idHost.issuePairingToken(-100), /Invalid pairing token TTL/);
    const issuedTokens = [];
    for (let i = 0; i < 35; i += 1) {
      issuedTokens.push(idHost.issuePairingToken(60_000));
    }
    assert.equal(idHost.hasValidPairingTokenId(issuedTokens[0]!.tokenId), false, "Oldest token must be evicted past cap");
    assert.equal(idHost.hasValidPairingTokenId(issuedTokens[34]!.tokenId), true, "Newest token must remain valid");
    const newest = issuedTokens[34]!;
    const fakeTranscript = Buffer.alloc(32, 7);
    const validProof = computePairingProof(fromBase64Url(newest.token, KEY_BYTES), fakeTranscript);
    assert.equal(idHost.verifyAndConsumePairingProof(newest.tokenId, fakeTranscript, validProof), true);
    assert.equal(idHost.verifyAndConsumePairingProof(newest.tokenId, fakeTranscript, validProof), false, "Token must be single-use");
  } finally {
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("parseDaemonCliArgs parses --backend paseo, env overrides, and rejects invalid backends", () => {
  const defaultOpts = parseDaemonCliArgs([], {});
  assert.equal(defaultOpts.backend, "acp");
  assert.equal(defaultOpts.paseoUrl, DEFAULT_PASEO_DAEMON_URL);
  assert.equal(defaultOpts.allowInsecureRemotePaseo, false);

  const envOpts = parseDaemonCliArgs([], {
    KITEON_BACKEND: "paseo",
    KITEON_PASEO_URL: "wss://paseo.example.test/ws",
    PASEO_PASSWORD: "secret-pass",
  });
  assert.equal(envOpts.backend, "paseo");
  assert.equal(envOpts.paseoUrl, "wss://paseo.example.test/ws");
  assert.equal(envOpts.paseoPassword, "secret-pass");

  const flagOpts = parseDaemonCliArgs(
    [
      "--backend",
      "paseo",
      "--paseo-url",
      "ws://127.0.0.1:6868/ws",
      "--paseo-password",
      "cli-pass",
      "--allow-insecure-remote-paseo",
      "--default-engine",
      "zcode",
    ],
    {},
  );
  assert.equal(flagOpts.backend, "paseo");
  assert.equal(flagOpts.paseoUrl, "ws://127.0.0.1:6868/ws");
  assert.equal(flagOpts.paseoPassword, "cli-pass");
  assert.equal(flagOpts.allowInsecureRemotePaseo, true);
  assert.equal(flagOpts.defaultEngine, "zcode");

  assert.throws(() => parseDaemonCliArgs(["--backend", "unknown"], {}), /Invalid --backend/);
  assert.throws(() => parseDaemonCliArgs([], { KITEON_BACKEND: "invalid" }), /Invalid KITEON_BACKEND/);
  assert.throws(() => parseDaemonCliArgs(["--backend", "paseo", "--paseo-url", "http://127.0.0.1:6767"], {}));
});
