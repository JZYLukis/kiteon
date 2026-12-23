import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  generateIdentityKeyPair,
  type BackendCapabilitiesSnapshot,
  type DaemonMessage,
  type WorkItemDetail,
  type WorkItemsAttentionSnapshot,
} from "@kiteon/protocol";
import {
  AggregateSessionBackend,
  type ClientSubscriber,
  DaemonIdentityHost,
  encodeNamespacedId,
  KiteonNodeClient,
  type KiteonSessionBackend,
  KiteonWsServer,
} from "../src/index.js";

function makeCaps(backendId: string, withWorkItems: boolean): BackendCapabilitiesSnapshot {
  return {
    schemaVersion: 1,
    backendId,
    displayName: backendId,
    continuityMode: "live_desktop",
    protocolSummary: "test",
    deleteSemantics: "archive",
    ...(withWorkItems ? { extensions: { workItems: true, workItemAttachments: true } } : {}),
    capabilities: {
      compliantAccess: { level: "native" },
      sessionCrud: { level: "native" },
      turnStreaming: { level: "native" },
      losslessSync: { level: "native" },
      liveDesktopContinuity: { level: "native" },
      processTransparency: { level: "native" },
      structuredDiff: { level: "native" },
      permissionApproval: { level: "native" },
      runtimeControls: { level: "native" },
      imageAttachments: { level: "native" },
      historyPagination: { level: "native" },
      commandsAndContext: { level: "native" },
      workspaceHierarchy: { level: "native" },
      crossEngineHandoff: { level: "unsupported" },
      providerUsage: { level: "partial" },
    },
  };
}

function makeWorkItemBackend(identityHost: DaemonIdentityHost, id: string, attentionCount: number): KiteonSessionBackend {
  const subs = new Set<ClientSubscriber>();
  let attention: WorkItemsAttentionSnapshot = {
    byWorkspace: { ws_1: attentionCount },
    byOwner: { bot_1: attentionCount },
    totalNeedsAttention: attentionCount,
    updatedAt: 1000,
  };
  const makeDetail = (itemId: string): WorkItemDetail => ({
    summary: {
      itemId,
      number: 28,
      ownerId: "bot_1",
      workspaceId: "ws_1",
      originThreadId: "th_1",
      title: `Item from ${id}`,
      status: "needs_attention",
      needsAttention: true,
      version: 1,
      lastActivityAt: 1000,
      createdAt: 1000,
      updatedAt: 1000,
    },
    links: [{ kind: "worker", ref: "w1", threadId: "th_worker" }],
    events: [],
    capabilities: {
      canReplyToPrompt: true,
      supportsRequestId: true,
      supportsPlainComment: true,
      supportsSkippedQuestions: true,
      supportsWaitingStatus: true,
      supportsReadAttachments: true,
    },
  });

  return {
    get identityStore() { return identityHost.identityStore; },
    issuePairingToken: (t) => identityHost.issuePairingToken(t),
    hasValidPairingTokenId: (id2) => identityHost.hasValidPairingTokenId(id2),
    verifyAndConsumePairingProof: (a, b, c) => identityHost.verifyAndConsumePairingProof(a, b, c),
    registerConnection: (s) => { subs.add(s); },
    unregisterConnection: (s) => { subs.delete(s); },
    listEngines: () => ({ engines: [{ id: "eng", name: id }], defaultEngineId: "eng" }),
    probeEngineModels: async () => ({ engines: [{ id: "eng", name: id }], defaultEngineId: "eng" }),
    listThreads: () => [],
    createThread: async () => { throw new Error("unused"); },
    renameThread: async () => { throw new Error("unused"); },
    deleteThread: async () => ({ deleted: true, threadId: "x" }),
    switchEngine: async () => { throw new Error("unused"); },
    subscribeThread: async () => { throw new Error("unused"); },
    getThreadHistory: async () => ({ threadId: "x", events: [], hasOlder: false }),
    unsubscribeThread: () => undefined,
    sendPrompt: async () => ({ accepted: true }),
    cancelTurn: () => ({ cancelled: true }),
    replyPermission: () => ({ resolved: true }),
    setMode: async () => ({ configOptions: [], availableCommands: [] }),
    setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
    getCapabilities: () => makeCaps(id, true),
    listWorkItems: async () => ({
      supported: true,
      items: [makeDetail("itm_28").summary],
      counts: { needs_attention: attentionCount },
    }),
    getWorkItem: async (opts) => makeDetail(opts.itemRef === "28" ? "itm_28" : opts.itemRef),
    replyWorkItem: async (opts) => ({
      itemId: opts.itemId,
      eventId: "e99",
      detail: makeDetail(opts.itemId),
    }),
    readWorkItemAttachment: async (opts) => ({
      ref: opts.attachmentRef,
      kind: opts.kind,
      mimeType: "text/plain",
      text: `from:${id}`,
      hasMore: false,
    }),
    markWorkItemsOpened: async (opts) => ({ seenEventId: opts.seenEventId ?? "e1" }),
    getWorkItemsAttention: () => attention,
    shutdown: async () => {
      subs.clear();
      attention = { byWorkspace: {}, byOwner: {}, totalNeedsAttention: 0, updatedAt: 1001 };
    },
  };
}

test("AggregateSessionBackend namespaces work items across connectors with zero collision", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-agg-wi-"));
  const identityHost = new DaemonIdentityHost(dir, "Test Agg");
  try {
    const agg = await AggregateSessionBackend.create({
      identityHost,
      connectors: [
        {
          connectorId: "orca-a",
          displayName: "Orca A",
          continuityMode: "live_desktop",
          protocolSummary: "test",
          deleteSemantics: "archive",
          create: async () => makeWorkItemBackend(identityHost, "a", 2),
        },
        {
          connectorId: "orca-b",
          displayName: "Orca B",
          continuityMode: "live_desktop",
          protocolSummary: "test",
          deleteSemantics: "archive",
          create: async () => makeWorkItemBackend(identityHost, "b", 3),
        },
      ],
    });
    try {
      const wsA = encodeNamespacedId("orca-a", "ws_1");
      const wsB = encodeNamespacedId("orca-b", "ws_1");

      const detailA = await agg.getWorkItem({ itemRef: "28", workspaceId: wsA });
      const detailB = await agg.getWorkItem({ itemRef: "28", workspaceId: wsB });
      assert.equal(detailA.summary.itemId, encodeNamespacedId("orca-a", "itm_28"));
      assert.equal(detailB.summary.itemId, encodeNamespacedId("orca-b", "itm_28"));
      assert.equal(detailA.summary.title, "Item from a");
      assert.equal(detailB.summary.title, "Item from b");
      assert.equal(detailA.links[0]?.threadId, encodeNamespacedId("orca-a", "th_worker"));

      const att = agg.getWorkItemsAttention();
      assert.ok(att);
      assert.equal(att.totalNeedsAttention, 5);
      assert.equal(att.byWorkspace[wsA], 2);
      assert.equal(att.byWorkspace[wsB], 3);

      const replied = await agg.replyWorkItem({ itemId: detailA.summary.itemId, text: "Approve" });
      assert.equal(replied.itemId, encodeNamespacedId("orca-a", "itm_28"));
      assert.equal(replied.eventId, "e99");

      const attachment = await agg.readWorkItemAttachment({
        itemId: detailB.summary.itemId,
        attachmentRef: "report.md",
        kind: "text",
      });
      assert.equal(attachment.text, "from:b");

      const opened = await agg.markWorkItemsOpened({ workspaceId: wsA, seenEventId: "e55" });
      assert.equal(opened.seenEventId, "e55");

      // Verify activity_card event rewriting namespaces targetThreadId & non-numeric itemRefs while keeping "28" bare
      const { rewriteActivityCardEventPayload } = await import("../src/core/aggregate-extensions.js");
      const rewrittenCard = rewriteActivityCardEventPayload(encodeNamespacedId, "orca-a", {
        cardId: "orca-card:c1",
        cardKind: "work_item_prompt",
        collapsible: false,
        title: "Need ok",
        timestamp: 1000,
        targetThreadId: "th_w1",
        targetItemRef: "itm_28",
        items: [
          { itemRef: "itm_28", number: 28, title: "A", status: "needs_attention" },
          { itemRef: "28", number: 28, title: "B", status: "needs_attention" },
        ],
      });
      assert.equal(rewrittenCard.targetThreadId, encodeNamespacedId("orca-a", "th_w1"));
      assert.equal(rewrittenCard.targetItemRef, encodeNamespacedId("orca-a", "itm_28"));
      const items = rewrittenCard.items as Array<{ itemRef: string }>;
      assert.equal(items[0]?.itemRef, encodeNamespacedId("orca-a", "itm_28"));
      assert.equal(items[1]?.itemRef, "28");

      // Cross-connector ID mismatch must be rejected
      await assert.rejects(
        () => agg.getWorkItem({ itemRef: detailA.summary.itemId, workspaceId: wsB }),
        (err: { code?: string }) => err.code === "INVALID_MESSAGE",
      );

      // Verify initial work_items_updated is pushed right after server_ready over real WS (port 0!)
      const wsServer = new KiteonWsServer(agg, { host: "127.0.0.1", port: 0 });
      const addr = await wsServer.start();
      const pushes: DaemonMessage[] = [];
      const token = agg.issuePairingToken(60_000);
      const client = new KiteonNodeClient({
        url: `ws://127.0.0.1:${addr.port}${addr.wsPath}`,
        clientId: "test-phone",
        clientIdentity: generateIdentityKeyPair(),
        pinnedDaemonIdentityPub: identityHost.identityStore.identityPublicKeyBase64Url,
        pairingToken: token.token,
      });
      client.on("message", (m: DaemonMessage) => pushes.push(m));
      try {
        await client.connect();
        await new Promise((r) => setTimeout(r, 80));
        const initPush = pushes.find((m) => m.type === "work_items_updated");
        assert.ok(initPush && initPush.type === "work_items_updated");
        assert.equal(initPush.attention.totalNeedsAttention, 5);
      } finally {
        await client.close();
        await wsServer.close();
      }
    } finally {
      await agg.shutdown();
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
