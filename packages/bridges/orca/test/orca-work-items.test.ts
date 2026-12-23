import assert from "node:assert/strict";
import test from "node:test";
import type { ClientSubscriber } from "@kiteon/daemon";
import type { DaemonMessage } from "@kiteon/protocol";
import { OrcaCatalogCache } from "../src/orca-catalog.js";
import { attachOrcaGlobalSubscriptions } from "../src/orca-global-subs.js";
import { buildOrcaCapabilitiesSnapshot } from "../src/orca-queue.js";
import type { OrcaTransport } from "../src/orca-transport.js";
import { OrcaWorkItemsManager } from "../src/orca-work-items.js";

const MD_STORE_PATH = "/fixture/.orca/agent-session-attachments/12345678-1234-1234-1234-123456789abc/report.md";
const PNG_STORE_PATH = "/fixture/.orca/agent-session-attachments/12345678-1234-1234-1234-123456789abc/img.png";

function makeStrictCommentChecker(allowedKeys: string[]) {
  const allowed = new Set(["item", "text", ...allowedKeys]);
  return (params: Record<string, unknown>) => {
    for (const k of Object.keys(params)) {
      if (!allowed.has(k)) {
        const err = new Error(`Unrecognized key in strictObject: ${k}`) as Error & { code: string };
        err.code = "invalid_params";
        throw err;
      }
    }
  };
}

test("capabilities expose workItems and activityCards cleanly", () => {
  const oldSnap = buildOrcaCapabilitiesSnapshot({
    displayName: "Orca",
    protocolSummary: "v2",
    unpaired: false,
    authFailed: false,
    disconnectedAt: null,
    hardOfflineMs: 15_000,
    hostCapabilities: [],
    hasAnySteering: false,
  });
  assert.equal(oldSnap.extensions?.workItems, undefined);
  assert.equal(oldSnap.extensions?.workItemAttachments, undefined);
  assert.equal(oldSnap.extensions?.activityCards, true);

  const modernSnap = buildOrcaCapabilitiesSnapshot({
    displayName: "Orca",
    protocolSummary: "v2",
    unpaired: false,
    authFailed: false,
    disconnectedAt: null,
    hardOfflineMs: 15_000,
    hostCapabilities: ["bots.items.v1"],
    hasAnySteering: false,
  });
  assert.equal(modernSnap.extensions?.workItems, true);
  assert.equal(modernSnap.extensions?.workItemAttachments, true);
  assert.equal(modernSnap.extensions?.activityCards, true);
});

test("P0-1/P0-2/P1-1/P1-2/P1-3/P1-6/P2-1: real folder:fw_1, id: prefixes, flat botsChanged, global fan-out, and cross-bot show/comment", async () => {
  const catalog = new OrcaCatalogCache();
  // Real stablyai/orca worktree.ps shapes: id = "folder:<id>", bot = display name, tabRef = "id:folder:<id>"
  catalog.worktrees.set("folder:fw_1", { id: "folder:fw_1", path: "/bots/helper", botHome: true, bot: "HelperBot" });
  catalog.worktrees.set("folder:fw_2", { id: "folder:fw_2", path: "/bots/ops", botHome: true, bot: "OpsBot" });
  catalog.tabRefBySessionId.set("sess_secondary", { worktree: "id:folder:fw_1", tabId: "tab_2" });

  const received: DaemonMessage[] = [];
  const clients = new Set<ClientSubscriber>([{ clientId: "c1", send: (m) => received.push(m) }]);
  let hostCaps: string[] = ["bots.items.v1"];
  let failNextCommentWithChanged = false;
  const listCalls: Record<string, unknown>[] = [];
  const commentCalls: Record<string, unknown>[] = [];
  const openedCalls: Record<string, unknown>[] = [];
  const showCalls: Record<string, unknown>[] = [];

  const mgr = new OrcaWorkItemsManager({
    catalog,
    clients,
    getHostCapabilities: () => hostCaps,
    isUnpaired: () => false,
    callRpc: async (method, params) => {
      if (method === "bots.list") {
        return {
          bots: [
            { id: "bot_1", name: "HelperBot", folder: "helper", folderWorkspaceId: "fw_1", chatSessionId: "sess_1" },
            { id: "bot_2", name: "OpsBot", folder: "ops", folderWorkspaceId: "fw_2", chatSessionId: "sess_2" },
          ],
          needsYou: { bot_1: 2, bot_2: 1 },
          needsYouAt: 1766000000.5,
        } as never;
      }
      if (method === "bots.items.owner.list") {
        listCalls.push(params);
        const bid = String(params.botId);
        return {
          items: [
            {
              uid: bid === "bot_1" ? "itm_28" : "itm_42",
              number: bid === "bot_1" ? 28 : 42,
              owner: { botId: bid, name: bid === "bot_1" ? "HelperBot" : "OpsBot" },
              title: bid === "bot_1" ? "Approve rollout" : "Check alerts",
              status: "needs_you",
              version: 1,
              lastActivityAt: bid === "bot_1" ? 2000 : 3000,
              createdAt: 1000,
              updatedAt: bid === "bot_1" ? 2000 : 3000,
            },
          ],
          counts: { needs_you: bid === "bot_1" ? 2 : 1 },
          seenEventId: "e10",
        } as never;
      }
      if (method === "bots.items.owner.show") {
        showCalls.push(params);
        assert.equal("botId" in params, false, "show must omit botId for cross-bot links");
        return {
          item: {
            uid: "itm_28",
            number: 28,
            owner: { botId: "bot_1", name: "HelperBot" },
            title: "Approve rollout",
            status: "needs_you",
            question: { eventId: "e413", text: "Go ahead?" },
            version: 2,
            lastActivityAt: 1766000001,
            createdAt: 1766000000,
            updatedAt: 1766000001,
          },
          events: [{ id: "e413", kind: "commented", actor: { kind: "bot", botId: "bot_1" }, at: 1766000001, data: { text: "Go ahead?" } }],
        } as never;
      }
      if (method === "bots.items.owner.comment") {
        assert.equal("botId" in params, false, "comment must omit botId for cross-bot links");
        const extra = hostCaps.includes("bots.item-comment-question-id.v1")
          ? ["questionId", "requestId", "plain", "skipped"]
          : [];
        makeStrictCommentChecker(extra)(params);
        commentCalls.push(params);
        if (failNextCommentWithChanged) {
          failNextCommentWithChanged = false;
          const err = new Error("item_changed") as Error & { code: string };
          err.code = "item_changed";
          throw err;
        }
        return { eventId: "e414" } as never;
      }
      if (method === "bots.items.owner.opened") {
        openedCalls.push(params);
        return { seenEventId: "e414" } as never;
      }
      throw new Error(`Unexpected RPC: ${method}`);
    },
  });

  // P1-6: lazy syncBotsCatalog on markWorkItemsOpened before explicit sync
  const opened = await mgr.markWorkItemsOpened({ workspaceId: "folder:fw_1", seenEventId: "e10" });
  assert.equal(opened.seenEventId, "e414");
  assert.equal(openedCalls[0]?.botId, "bot_1");

  // P0-2: keys are "folder:fw_1", NOT bare "fw_1"
  assert.equal(mgr.botIdByWorkspaceId.get("folder:fw_1"), "bot_1");
  assert.equal(mgr.workspaceIdByBotId.get("bot_1"), "folder:fw_1");
  assert.equal(mgr.getAttentionSnapshot()?.byWorkspace["folder:fw_1"], 2);

  // P0-2: secondary session with "id:folder:fw_1" resolves bot_1
  const secondaryList = await mgr.listWorkItems({ threadId: "sess_secondary" });
  assert.equal(secondaryList.items[0]?.ownerId, "bot_1");
  assert.equal(listCalls[0]?.summary, true); // P2-1

  // P1-3: global listWorkItems fan-out merges both bots sorted by lastActivityAt desc
  const globalList = await mgr.listWorkItems({ needsAttentionOnly: true });
  assert.equal(globalList.supported, true);
  assert.equal(globalList.items.length, 2);
  assert.equal(globalList.items[0]?.itemId, "itm_42");
  assert.equal(globalList.items[1]?.itemId, "itm_28");
  assert.equal(globalList.counts.needs_attention, 3);

  // P1-1 & P1-2: backward pagination keeps newest: true + before, and omits botId
  await mgr.getWorkItem({ itemRef: "28", workspaceId: "folder:fw_2", beforeCursor: "e10" });
  assert.equal(showCalls[0]?.item, "28");
  assert.equal(showCalls[0]?.newest, true);
  assert.equal(showCalls[0]?.before, "e10");

  // Old host strictObject check
  const oldReply = await mgr.replyWorkItem({
    itemId: "itm_28",
    workspaceId: "folder:fw_1",
    text: "Proceed",
    promptId: "e413",
    clientRequestId: "req-1",
    skippedIndices: [1],
  });
  assert.equal(oldReply.eventId, "e414");
  assert.deepEqual(Object.keys(commentCalls[0]!).sort(), ["item", "text"]);

  // Modern host strictObject check
  hostCaps = [
    "bots.items.v1",
    "bots.item-comment-question-id.v1",
    "bots.item-comment-request-id.v1",
    "bots.item-comment-plain.v1",
    "bots.item-comment-skipped.v1",
  ];
  await mgr.replyWorkItem({
    itemId: "itm_28",
    text: "Proceed",
    promptId: "e413",
    clientRequestId: "req-2",
    skippedIndices: [1],
  });
  assert.equal(commentCalls[1]?.questionId, "e413");
  assert.equal(commentCalls[1]?.requestId, "req-2");
  assert.deepEqual(commentCalls[1]?.skipped, [1]);

  failNextCommentWithChanged = true;
  await assert.rejects(
    () => mgr.replyWorkItem({ itemId: "itm_28", text: "Stale", promptId: "e400" }),
    (err: { code?: string }) => err.code === "WORK_ITEM_CHANGED",
  );

  // P0-1: flat top-level botsChanged routed through attachOrcaGlobalSubscriptions!
  let clientEventsHandler: ((ev: unknown) => void) | undefined;
  const fakeTransport = {
    subscribe: async (method: string, _params: unknown, cb: (ev: unknown) => void) => {
      if (method === "runtime.clientEvents.subscribe") clientEventsHandler = cb;
      return { subscriptionId: method, unsubscribe: async () => undefined };
    },
  } as unknown as OrcaTransport;
  await attachOrcaGlobalSubscriptions({
    transport: fakeTransport,
    globalSubs: [],
    catalog,
    clients,
    includeBotHome: true,
    onSyncDirectEndpoints: () => undefined,
    onStatusTouched: () => undefined,
    onBotsChanged: (scope) => mgr.handleBotsChanged(scope),
  });
  received.length = 0;
  assert.ok(clientEventsHandler);
  clientEventsHandler({
    type: "botsChanged",
    botIds: ["bot_1"],
    kinds: ["items"],
    needsYou: { counts: { bot_1: 1, bot_2: 1 }, at: 1766000010.9 },
    itemUids: { bot_1: ["itm_28"] },
  });
  assert.equal(received.length, 1);
  assert.equal(received[0]?.type, "work_items_updated");
  if (received[0]?.type === "work_items_updated") {
    assert.equal(received[0].attention.totalNeedsAttention, 2);
    assert.equal(received[0].attention.byWorkspace["folder:fw_1"], 1);
    assert.deepEqual(received[0].changedWorkspaceIds, ["folder:fw_1"]);
    assert.deepEqual(received[0].changedItemIds, ["itm_28"]);
  }
});

test("P0-4/P2-2: files.readChunk uses id:folder:<id>, bot-folder images use files.readPreview, and 4 MiB cap enforced", async () => {
  const catalog = new OrcaCatalogCache();
  catalog.worktrees.set("folder:fw_1", { id: "folder:fw_1", path: "/bot", botHome: true });
  const mgr = new OrcaWorkItemsManager({
    catalog,
    clients: new Set(),
    getHostCapabilities: () => ["bots.items.v1"],
    isUnpaired: () => false,
    callRpc: async (method, params) => {
      if (method === "agentSessionAttachment.readTextChunk") {
        assert.equal(params.path, MD_STORE_PATH);
        return {
          snapshot: "a".repeat(64),
          size: 11,
          contentBase64: Buffer.from("hello world", "utf8").toString("base64"),
          bytesRead: 11,
          eof: true,
        } as never;
      }
      if (method === "files.readChunk") {
        assert.equal(params.worktree, "id:folder:fw_1");
        assert.equal(params.relativePath, "docs/note.md");
        return {
          contentBase64: Buffer.from("# Note", "utf8").toString("base64"),
          bytesRead: 6,
          eof: true,
          size: 6,
        } as never;
      }
      if (method === "files.readPreview") {
        assert.equal(params.worktree, "id:folder:fw_1");
        assert.equal(params.relativePath, "charts/summary.png");
        return {
          content: "iVBORw0KGgo=",
          mimeType: "image/png",
        } as never;
      }
      if (method === "agentSessionAttachment.read") {
        assert.equal(params.path, PNG_STORE_PATH);
        return {
          content: "A".repeat(4 * 1024 * 1024 + 16),
          mimeType: "image/png",
        } as never;
      }
      throw new Error(`Unexpected RPC: ${method}`);
    },
  });

  const md = await mgr.readWorkItemAttachment({ itemId: "itm_1", attachmentRef: MD_STORE_PATH, kind: "text" });
  assert.equal(md.text, "hello world");

  const file = await mgr.readWorkItemAttachment({ itemId: "itm_1", workspaceId: "folder:fw_1", attachmentRef: "docs/note.md", kind: "text" });
  assert.equal(file.text, "# Note");

  const folderImg = await mgr.readWorkItemAttachment({ itemId: "itm_1", workspaceId: "folder:fw_1", attachmentRef: "charts/summary.png", kind: "image" });
  assert.equal(folderImg.base64, "iVBORw0KGgo=");
  assert.equal(folderImg.mimeType, "image/png");

  const oversizedImg = await mgr.readWorkItemAttachment({ itemId: "itm_1", attachmentRef: PNG_STORE_PATH, kind: "image" });
  assert.equal(oversizedImg.truncated, true);
  assert.equal(oversizedImg.base64, undefined);
});

test("readWorkItemAttachment preserves multi-byte CJK UTF-8 characters split across 64 KiB chunk boundaries", async () => {
  // Craft a buffer where a 3-byte CJK char ('明' = e6 98 8e) straddles byte 65536 (e6 98 | 8e).
  const prefix = Buffer.alloc(65_534, 0x61); // 'a' * 65534
  const cjk = Buffer.from("中文说明 🚀 结束\n", "utf8");
  const fullBuf = Buffer.concat([prefix, cjk]);
  assert.equal(fullBuf[65_534], 0xe4); // '中' starts at 65534 (e4 b8 | ad)
  const expected = fullBuf.toString("utf8");

  const catalog = new OrcaCatalogCache();
  catalog.worktrees.set("folder:fw_1", { id: "folder:fw_1", path: "/bot", botHome: true });

  const serveChunk = (params: Record<string, unknown>) => {
    const off = Number(params.offset ?? 0);
    const len = Number(params.length ?? 65_536);
    const slice = fullBuf.subarray(off, off + len);
    return {
      contentBase64: slice.toString("base64"),
      bytesRead: slice.length,
      eof: off + slice.length >= fullBuf.length,
      size: fullBuf.length,
    };
  };

  const mgr = new OrcaWorkItemsManager({
    catalog,
    clients: new Set(),
    getHostCapabilities: () => ["bots.items.v1"],
    isUnpaired: () => false,
    callRpc: async (method, params) => {
      if (method === "agentSessionAttachment.readTextChunk" || method === "files.readChunk") {
        return serveChunk(params) as never;
      }
      throw new Error(`Unexpected RPC: ${method}`);
    },
  });

  // 1) agentSessionAttachment.readTextChunk round-trip
  const s1 = await mgr.readWorkItemAttachment({ itemId: "itm_1", attachmentRef: MD_STORE_PATH, kind: "text", offset: 0, length: 65_536 });
  assert.equal(s1.hasMore, true);
  assert.equal(s1.text?.includes("\uFFFD"), false);
  assert.equal(s1.nextOffset, 65_534);
  const s2 = await mgr.readWorkItemAttachment({ itemId: "itm_1", attachmentRef: MD_STORE_PATH, kind: "text", offset: s1.nextOffset, length: 65_536 });
  assert.equal(s2.hasMore, false);
  assert.equal(s2.text?.includes("\uFFFD"), false);
  assert.equal((s1.text ?? "") + (s2.text ?? ""), expected);

  // 2) files.readChunk round-trip with 3-byte '明' split 2+1 and 4-byte emoji split 2+2
  const emojiPrefix = Buffer.alloc(65_534, 0x62);
  const emojiTail = Buffer.from("🚀ok", "utf8");
  const emojiBuf = Buffer.concat([emojiPrefix, emojiTail]);
  const emojiMgr = new OrcaWorkItemsManager({
    catalog,
    clients: new Set(),
    getHostCapabilities: () => ["bots.items.v1"],
    isUnpaired: () => false,
    callRpc: async (method, params) => {
      assert.equal(method, "files.readChunk");
      const off = Number(params.offset ?? 0);
      const len = Number(params.length ?? 65_536);
      const slice = emojiBuf.subarray(off, off + len);
      return {
        contentBase64: slice.toString("base64"),
        bytesRead: slice.length,
        eof: off + slice.length >= emojiBuf.length,
        size: emojiBuf.length,
      } as never;
    },
  });

  const f1 = await emojiMgr.readWorkItemAttachment({ itemId: "itm_1", workspaceId: "folder:fw_1", attachmentRef: "docs/cjk.md", kind: "text", offset: 0, length: 65_536 });
  assert.equal(f1.hasMore, true);
  assert.equal(f1.text?.includes("\uFFFD"), false);
  assert.equal(f1.nextOffset, 65_534);
  const f2 = await emojiMgr.readWorkItemAttachment({ itemId: "itm_1", workspaceId: "folder:fw_1", attachmentRef: "docs/cjk.md", kind: "text", offset: f1.nextOffset, length: 65_536 });
  assert.equal(f2.hasMore, false);
  assert.equal(f2.text?.includes("\uFFFD"), false);
  assert.equal((f1.text ?? "") + (f2.text ?? ""), emojiBuf.toString("utf8"));
});
