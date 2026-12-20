import assert from "node:assert/strict";
import test from "node:test";
import type { ClientSubscriber } from "@kiteon/daemon";
import type { DaemonMessage } from "@kiteon/protocol";
import { OrcaCatalogCache } from "../src/orca-catalog.js";
import { buildOrcaCapabilitiesSnapshot } from "../src/orca-queue.js";
import { OrcaWorkItemsManager } from "../src/orca-work-items.js";

const MD_STORE_PATH = "/fixture/.orca/agent-session-attachments/12345678-1234-1234-1234-123456789abc/report.md";
const PNG_STORE_PATH = "/fixture/.orca/agent-session-attachments/12345678-1234-1234-1234-123456789abc/img.png";

function makeStrictCommentChecker(allowedKeys: string[]) {
  const allowed = new Set(["item", "botId", "text", ...allowedKeys]);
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

test("capabilities expose workItems only when host advertises bots.items.v1", () => {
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
});

test("strict comment payload gating on old vs modern host + item_changed + botsChanged broadcast", async () => {
  const catalog = new OrcaCatalogCache();
  catalog.worktrees.set("wt_bot_1", { id: "wt_bot_1", path: "/bot1", botHome: true, bot: "bot_1" });
  const received: DaemonMessage[] = [];
  const clients = new Set<ClientSubscriber>([{ clientId: "c1", send: (m) => received.push(m) }]);
  let hostCaps: string[] = ["bots.items.v1"];
  let failNextCommentWithChanged = false;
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
          bots: [{ id: "bot_1", name: "Helper", folder: "helper", folderWorkspaceId: "wt_bot_1", chatSessionId: "sess_1" }],
          needsYou: { bot_1: 2 },
          needsYouAt: 1766000000.5,
        } as never;
      }
      if (method === "bots.items.owner.list") {
        return {
          items: [
            {
              uid: "itm_28",
              number: 28,
              owner: { botId: "bot_1", name: "Helper" },
              title: "Approve rollout",
              status: "needs_you",
              version: 1,
              lastActivityAt: 1766000000,
              createdAt: 1766000000,
              updatedAt: 1766000000,
            },
          ],
          counts: { needs_you: 2 },
          seenEventId: "e10",
        } as never;
      }
      if (method === "bots.items.owner.show") {
        showCalls.push(params);
        return {
          item: {
            uid: "itm_28",
            number: 28,
            owner: { botId: "bot_1", name: "Helper" },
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

  await mgr.syncBotsCatalog();
  assert.equal(mgr.botIdByWorkspaceId.get("wt_bot_1"), "bot_1");
  assert.equal(mgr.getAttentionSnapshot()?.byWorkspace.wt_bot_1, 2);

  const list = await mgr.listWorkItems({ workspaceId: "wt_bot_1" });
  assert.equal(list.supported, true);
  assert.equal(list.items.length, 1);
  assert.equal(list.counts.needs_attention, 2);

  // Lookup by bare item number "28"
  const shown = await mgr.getWorkItem({ itemRef: "28", workspaceId: "wt_bot_1" });
  assert.equal(shown.summary.itemId, "itm_28");
  assert.equal(showCalls[0]?.item, "28");

  // Old host without comment cap flags: strictObject MUST NOT receive questionId/requestId/plain/skipped
  const oldReply = await mgr.replyWorkItem({
    itemId: "itm_28",
    workspaceId: "wt_bot_1",
    text: "Proceed",
    promptId: "e413",
    clientRequestId: "req-1",
    skippedIndices: [1],
  });
  assert.equal(oldReply.eventId, "e414");
  assert.deepEqual(Object.keys(commentCalls[0]!).sort(), ["botId", "item", "text"]);
  assert.equal(oldReply.detail?.summary.itemId, "itm_28");

  // Modern host with all comment cap flags
  hostCaps = [
    "bots.items.v1",
    "bots.item-comment-question-id.v1",
    "bots.item-comment-request-id.v1",
    "bots.item-comment-plain.v1",
    "bots.item-comment-skipped.v1",
  ];
  await mgr.replyWorkItem({
    itemId: "itm_28",
    workspaceId: "wt_bot_1",
    text: "Proceed",
    promptId: "e413",
    clientRequestId: "req-2",
    skippedIndices: [1],
  });
  assert.equal(commentCalls[1]?.questionId, "e413");
  assert.equal(commentCalls[1]?.requestId, "req-2");
  assert.deepEqual(commentCalls[1]?.skipped, [1]);

  await mgr.replyWorkItem({
    itemId: "itm_28",
    workspaceId: "wt_bot_1",
    text: "Side note",
    plainComment: true,
  });
  assert.equal(commentCalls[2]?.plain, true);

  // item_changed maps to WORK_ITEM_CHANGED
  failNextCommentWithChanged = true;
  await assert.rejects(
    () => mgr.replyWorkItem({ itemId: "itm_28", workspaceId: "wt_bot_1", text: "Stale", promptId: "e400" }),
    (err: { code?: string }) => err.code === "WORK_ITEM_CHANGED",
  );

  // markWorkItemsOpened
  const opened = await mgr.markWorkItemsOpened({ workspaceId: "wt_bot_1", seenEventId: "e414" });
  assert.equal(opened.seenEventId, "e414");
  assert.equal(openedCalls[0]?.botId, "bot_1");

  // Live botsChanged updates counts and broadcasts workspace/item IDs
  received.length = 0;
  mgr.handleBotsChanged({
    botIds: ["bot_1"],
    kinds: ["items"],
    needsYou: { counts: { bot_1: 1 }, at: 1766000010.9 },
    itemUids: { bot_1: ["itm_28"] },
  });
  assert.equal(received.length, 1);
  assert.equal(received[0]?.type, "work_items_updated");
  if (received[0]?.type === "work_items_updated") {
    assert.equal(received[0].attention.totalNeedsAttention, 1);
    assert.equal(received[0].attention.byWorkspace.wt_bot_1, 1);
    assert.equal(received[0].attention.updatedAt, 1766000010);
    assert.deepEqual(received[0].changedWorkspaceIds, ["wt_bot_1"]);
    assert.deepEqual(received[0].changedItemIds, ["itm_28"]);
  }
});

test("readWorkItemAttachment reads text chunks, falls back to files.readChunk, and caps oversized images", async () => {
  const catalog = new OrcaCatalogCache();
  catalog.worktrees.set("wt_1", { id: "wt_1", path: "/bot", botHome: true });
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
        assert.equal(params.worktree, "wt_1");
        assert.equal(params.relativePath, "docs/note.md");
        return {
          contentBase64: Buffer.from("# Note", "utf8").toString("base64"),
          bytesRead: 6,
          eof: true,
          size: 6,
        } as never;
      }
      if (method === "agentSessionAttachment.read") {
        assert.equal(params.path, PNG_STORE_PATH);
        return {
          content: "A".repeat(6 * 1024 * 1024 + 16),
          mimeType: "image/png",
        } as never;
      }
      throw new Error(`Unexpected RPC: ${method}`);
    },
  });

  const md = await mgr.readWorkItemAttachment({ itemId: "itm_1", attachmentRef: MD_STORE_PATH, kind: "text" });
  assert.equal(md.text, "hello world");
  assert.equal(md.hasMore, false);
  assert.equal(md.totalBytes, 11);

  const file = await mgr.readWorkItemAttachment({ itemId: "itm_1", workspaceId: "wt_1", attachmentRef: "docs/note.md", kind: "text" });
  assert.equal(file.text, "# Note");

  const img = await mgr.readWorkItemAttachment({ itemId: "itm_1", attachmentRef: PNG_STORE_PATH, kind: "image" });
  assert.equal(img.truncated, true);
  assert.equal(img.base64, undefined);
});
