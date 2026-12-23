import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import {
  BACKEND_CAPABILITY_KEYS,
  BackendCapabilitiesSnapshot,
  generateIdentityKeyPair,
  SendPromptDelivery,
} from "@kiteon/protocol";
import {
  AggregateSessionBackend,
  createDaemonError,
  DaemonIdentityHost,
  encodeNamespacedId,
  KiteonNodeClient,
  KiteonSessionBackend,
  KiteonWsServer,
  QueueActionOptions,
} from "../src/index.js";

function makeCaps(
  backendId: string,
  displayName: string,
  extensions?: BackendCapabilitiesSnapshot["extensions"],
): BackendCapabilitiesSnapshot {
  const capabilities = {} as BackendCapabilitiesSnapshot["capabilities"];
  for (const k of BACKEND_CAPABILITY_KEYS) {
    capabilities[k] = { level: "native" };
  }
  return {
    schemaVersion: 1,
    backendId,
    displayName,
    continuityMode: "live_desktop",
    protocolSummary: `${displayName} proto`,
    deleteSemantics: "archive",
    capabilities,
    ...(extensions ? { extensions } : {}),
  };
}

function makeStubBackend(
  host: DaemonIdentityHost,
  opts: {
    caps: BackendCapabilitiesSnapshot;
    sendPrompt?: KiteonSessionBackend["sendPrompt"];
    performQueueAction?: KiteonSessionBackend["performQueueAction"];
    skipAsyncQuestion?: KiteonSessionBackend["skipAsyncQuestion"];
    subscribeThread?: KiteonSessionBackend["subscribeThread"];
  },
): KiteonSessionBackend {
  return {
    identityStore: host.identityStore,
    issuePairingToken: (ttl) => host.issuePairingToken(ttl),
    hasValidPairingTokenId: (id) => host.hasValidPairingTokenId(id),
    verifyAndConsumePairingProof: (a, b, c) => host.verifyAndConsumePairingProof(a, b, c),
    registerConnection() {},
    unregisterConnection() {},
    listEngines: () => ({ engines: [], defaultEngineId: "default" }),
    probeEngineModels: async () => ({ engines: [], defaultEngineId: "default" }),
    listThreads: () => [],
    createThread: async () => { throw new Error("unused"); },
    renameThread: async () => { throw new Error("unused"); },
    deleteThread: async () => { throw new Error("unused"); },
    switchEngine: async () => { throw new Error("unused"); },
    subscribeThread: opts.subscribeThread ?? (async () => { throw new Error("unused"); }),
    getThreadHistory: async () => { throw new Error("unused"); },
    unsubscribeThread() {},
    sendPrompt: opts.sendPrompt ?? (async () => ({ accepted: true })),
    cancelTurn: () => ({ cancelled: true }),
    replyPermission: () => ({ resolved: true }),
    setMode: async () => ({ configOptions: [], availableCommands: [] }),
    setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
    getCapabilities: () => opts.caps,
    ...(opts.performQueueAction ? { performQueueAction: opts.performQueueAction } : {}),
    ...(opts.skipAsyncQuestion ? { skipAsyncQuestion: opts.skipAsyncQuestion } : {}),
    shutdown: async () => {},
  };
}

describe("AggregateSessionBackend Phase 2B queue & async question routing", () => {
  it("routes delivery, queue_action, skip_async_question, and syncBatch fields while keeping slots alive on RPC_TIMEOUT", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-agg-p2b-"));
    try {
      const host = new DaemonIdentityHost(tmpDir, "Agg P2B Host");
      let gotDelivery: SendPromptDelivery | undefined;
      let gotAction: { threadId: string; opts: QueueActionOptions } | undefined;
      let gotSkip: { threadId: string; itemId: string } | undefined;
      let shouldTimeout = false;

      const orca = makeStubBackend(host, {
        caps: makeCaps("orca", "Orca", {
          workspaceDiff: true,
          resolvedByDevice: true,
          serverQueue: true,
          turnSteering: true,
          asyncQuestions: true,
        }),
        sendPrompt: async (_tid, _text, _cid, _att, options) => {
          gotDelivery = options?.delivery;
          return { accepted: true };
        },
        performQueueAction: async (tid, opts) => {
          if (shouldTimeout) {
            throw createDaemonError("RPC_TIMEOUT", "simulated slow queue mutation");
          }
          gotAction = { threadId: tid, opts };
          return { ok: true, serverQueue: { items: [], pausedReason: null, nextMessageId: null } };
        },
        skipAsyncQuestion: async (tid, itemId) => {
          gotSkip = { threadId: tid, itemId };
          return { skipped: true, asyncQuestion: null };
        },
        subscribeThread: async (tid) => ({
          type: "sync_batch",
          threadId: tid,
          thread: {
            threadId: tid,
            title: "Orca Thread",
            cwd: "/repo",
            activeSegmentId: "seg_1",
            activeEngineId: "codex",
            status: "running",
            latestSeq: 1,
            createdAt: 1,
            updatedAt: 2,
          },
          segments: [],
          events: [],
          latestSeq: 1,
          pendingPermissions: [],
          config: { configOptions: [], availableCommands: [] },
          serverQueue: {
            items: [{ messageId: "m1", position: 0, text: "Queued", state: "waiting", sendActionHint: "steer" }],
            pausedReason: null,
            nextMessageId: "m1",
            steeringMode: "inject",
          },
          asyncQuestion: { itemId: "aq1", text: "Need input?", nonBlocking: true },
        }),
      });

      const acp = makeStubBackend(host, {
        caps: makeCaps("acp", "Native ACP"),
      });

      const agg = await AggregateSessionBackend.create({
        identityHost: host,
        connectors: [
          { connectorId: "orca", displayName: "Orca", continuityMode: "live_desktop", protocolSummary: "E2EE v2", deleteSemantics: "archive", create: async () => orca },
          { connectorId: "acp", displayName: "Native ACP", continuityMode: "headless_local", protocolSummary: "stdio ACP", deleteSemantics: "delete", create: async () => acp },
        ],
      });

      const orcaTid = encodeNamespacedId("orca", "s1");
      const acpTid = encodeNamespacedId("acp", "a1");

      await agg.sendPrompt(orcaTid, "hi", undefined, undefined, { delivery: "queue" });
      assert.equal(gotDelivery, "queue");

      const qRes = await agg.performQueueAction(orcaTid, { action: "send_now", messageId: "m1" });
      assert.equal(qRes.ok, true);
      assert.deepEqual(gotAction, { threadId: "s1", opts: { action: "send_now", messageId: "m1" } });

      const sRes = await agg.skipAsyncQuestion(orcaTid, "aq1");
      assert.equal(sRes.skipped, true);
      assert.deepEqual(gotSkip, { threadId: "s1", itemId: "aq1" });

      const batch = await agg.subscribeThread(orcaTid, 0, { clientId: "c1", send() {} });
      assert.equal(batch.serverQueue?.items[0]?.messageId, "m1");
      assert.equal(batch.asyncQuestion?.itemId, "aq1");
      assert.equal(batch.asyncQuestion?.nonBlocking, true);

      // Unsupported connector rejects loudly
      await assert.rejects(
        () => agg.performQueueAction(acpTid, { action: "resume" }),
        (err: { code?: string }) => err.code === "UNSUPPORTED_BY_BACKEND",
      );
      await assert.rejects(
        () => agg.skipAsyncQuestion(acpTid, "aq1"),
        (err: { code?: string }) => err.code === "UNSUPPORTED_BY_BACKEND",
      );

      // RPC_TIMEOUT must NOT mark the connector slot offline
      shouldTimeout = true;
      await assert.rejects(
        () => agg.performQueueAction(orcaTid, { action: "resume" }),
        (err: { code?: string }) => err.code === "RPC_TIMEOUT",
      );
      let capsAfter = await agg.getCapabilities();
      assert.equal(capsAfter.connectors?.find((c) => c.connectorId === "orca")?.status, "online");

      // P1-2: business error containing "unavailable" must NOT kill the healthy connector slot
      await assert.rejects(
        () =>
          agg.performQueueAction(orcaTid, {
            action: "edit",
            messageId: "stale_m",
            text: "x",
          }),
        (err: { code?: string }) => err.code === "RPC_TIMEOUT",
      );
      capsAfter = await agg.getCapabilities();
      assert.equal(capsAfter.connectors?.find((c) => c.connectorId === "orca")?.status, "online");

      await agg.shutdown();
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("keeps Orca slot online on QUEUE_ITEM_NOT_FOUND with 'unavailable' wording and serializes queue_action in KiteonSessionRouter", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-router-p2b-"));
    try {
      const host = new DaemonIdentityHost(tmpDir, "Router P2B Host");
      const order: string[] = [];
      let releaseFirstPrompt!: () => void;
      const firstPromptGate = new Promise<void>((resolve) => {
        releaseFirstPrompt = resolve;
      });

      const orca = makeStubBackend(host, {
        caps: makeCaps("orca", "Orca", { serverQueue: true, turnSteering: true, asyncQuestions: true }),
        sendPrompt: async () => {
          order.push("send_start");
          await firstPromptGate;
          order.push("send_end");
          return { accepted: true };
        },
        performQueueAction: async (_tid, opts) => {
          order.push(`queue_${opts.action}`);
          if (opts.messageId === "gone") {
            throw createDaemonError("QUEUE_ITEM_NOT_FOUND", 'Queued message "gone" is unavailable in snapshot');
          }
          if (opts.messageId === "conflict") {
            throw createDaemonError("QUEUE_EDIT_CONFLICT", "conflict");
          }
          return { ok: true };
        },
        skipAsyncQuestion: async (_tid, itemId) => {
          order.push(`skip_${itemId}`);
          return { skipped: true, asyncQuestion: null };
        },
      });

      const agg = await AggregateSessionBackend.create({
        identityHost: host,
        connectors: [
          { connectorId: "orca", displayName: "Orca", continuityMode: "live_desktop", protocolSummary: "E2EE v2", deleteSemantics: "archive", create: async () => orca },
        ],
      });
      const orcaTid = encodeNamespacedId("orca", "s1");

      await assert.rejects(
        () => agg.performQueueAction(orcaTid, { action: "edit", messageId: "gone", text: "x" }),
        (err: { code?: string }) => err.code === "QUEUE_ITEM_NOT_FOUND",
      );
      await assert.rejects(
        () => agg.performQueueAction(orcaTid, { action: "edit", messageId: "conflict", text: "x" }),
        (err: { code?: string }) => err.code === "QUEUE_EDIT_CONFLICT",
      );
      assert.equal(
        (await agg.getCapabilities()).connectors?.find((c) => c.connectorId === "orca")?.status,
        "online",
      );

      // Verify KiteonWsServer + KiteonSessionRouter serializes queue_action behind send_prompt on same threadId over real E2EE
      const wsServer = new KiteonWsServer(agg, { host: "127.0.0.1", port: 0 });
      const addr = await wsServer.start();
      const pair = host.issuePairingToken(60_000);
      const client = new KiteonNodeClient({
        url: `ws://127.0.0.1:${addr.port}${addr.wsPath}`,
        clientId: "c_p2b_router",
        clientIdentity: generateIdentityKeyPair(),
        pinnedDaemonIdentityPub: host.identityStore.identityPublicKeyBase64Url,
        pairingToken: pair.token,
      });
      await client.connect();
      try {
        const p1 = client.request({ type: "send_prompt", threadId: orcaTid, text: "first", delivery: "queue" } as never);
        const p2 = client.request({ type: "queue_action", threadId: orcaTid, action: "resume" } as never);
        const p3 = client.request({ type: "skip_async_question", threadId: orcaTid, itemId: "aq_9" } as never);
        const r3 = await p3;
        assert.equal(r3.ok, true);
        assert.equal(order.includes("queue_resume"), false, "queue_action must wait behind in-flight send_prompt");
        assert.equal(order.includes("skip_aq_9"), true, "skip_async_question must not block behind send_prompt");

        releaseFirstPrompt();
        const [r1, r2] = await Promise.all([p1, p2]);
        assert.equal(r1.ok, true);
        assert.equal(r2.ok, true);
        assert.ok(order.indexOf("send_end") < order.indexOf("queue_resume"));
      } finally {
        await client.close();
        await wsServer.close();
      }
      await agg.shutdown();
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
