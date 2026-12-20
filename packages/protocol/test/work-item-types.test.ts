import assert from "node:assert/strict";
import test from "node:test";
import {
  BACKEND_CAPABILITY_KEYS,
  BACKEND_EXTENSION_KEYS,
  parseCapabilityExtensions,
  parseClientMessage,
  WORK_ITEM_CHANGED_ERROR_CODE,
} from "../src/index.js";

test("BACKEND_CAPABILITY_KEYS stays strictly 15 and BACKEND_EXTENSION_KEYS includes workItems", () => {
  assert.equal(BACKEND_CAPABILITY_KEYS.length, 15);
  assert.ok(BACKEND_EXTENSION_KEYS.includes("workItems"));
  assert.ok(BACKEND_EXTENSION_KEYS.includes("workItemAttachments"));
  assert.deepEqual(
    parseCapabilityExtensions({
      workspaceDiff: true,
      workItems: true,
      workItemAttachments: true,
      unknownFutureFlag: true,
    }),
    {
      workspaceDiff: true,
      workItems: true,
      workItemAttachments: true,
    },
  );
  assert.equal(WORK_ITEM_CHANGED_ERROR_CODE, "WORK_ITEM_CHANGED");
});

test("validates all 5 work-item ClientMessage shapes", () => {
  const listMsg = parseClientMessage({
    type: "list_work_items",
    reqId: "r1",
    workspaceId: "ws_1",
    needsAttentionOnly: true,
    closedOnly: false,
    closedCursor: "c_1",
  });
  assert.equal(listMsg.type, "list_work_items");
  assert.equal(listMsg.reqId, "r1");

  const getMsg = parseClientMessage({
    type: "get_work_item",
    reqId: "r2",
    itemRef: "28",
    workspaceId: "ws_1",
    beforeCursor: "e12",
  });
  assert.equal(getMsg.type, "get_work_item");
  assert.equal(getMsg.itemRef, "28");

  const replyMsg = parseClientMessage({
    type: "reply_work_item",
    reqId: "r3",
    itemId: "itm_28",
    text: "Ship Wave 1",
    promptId: "e413",
    skippedIndices: [1, 2],
    plainComment: false,
    clientRequestId: "uuid-1",
  });
  assert.equal(replyMsg.type, "reply_work_item");
  assert.deepEqual(replyMsg.skippedIndices, [1, 2]);

  const attachMsg = parseClientMessage({
    type: "read_work_item_attachment",
    reqId: "r4",
    itemId: "itm_28",
    attachmentRef: "/host/agent-session-attachments/11111111-1111-1111-1111-111111111111/report.md",
    kind: "text",
    offset: 0,
    length: 65536,
  });
  assert.equal(attachMsg.type, "read_work_item_attachment");

  const openedMsg = parseClientMessage({
    type: "mark_work_items_opened",
    reqId: "r5",
    workspaceId: "ws_1",
    seenEventId: "e55",
  });
  assert.equal(openedMsg.type, "mark_work_items_opened");
});

test("rejects malformed or oversized work-item ClientMessage payloads", () => {
  assert.throws(() => parseClientMessage({ type: "list_work_items", reqId: "" }));
  assert.throws(() => parseClientMessage({ type: "get_work_item", reqId: "r1", itemRef: "" }));
  assert.throws(() => parseClientMessage({ type: "get_work_item", reqId: "r1", itemRef: "x".repeat(257) }));
  assert.throws(() => parseClientMessage({ type: "reply_work_item", reqId: "r1", itemId: "i1", text: "   " }));
  assert.throws(() => parseClientMessage({ type: "reply_work_item", reqId: "r1", itemId: "i1", text: "a".repeat(65537) }));
  assert.throws(() => parseClientMessage({ type: "reply_work_item", reqId: "r1", itemId: "i1", text: "ok", promptId: "p".repeat(129) }));
  assert.throws(() => parseClientMessage({ type: "reply_work_item", reqId: "r1", itemId: "i1", text: "ok", clientRequestId: "c".repeat(129) }));
  assert.throws(() => parseClientMessage({ type: "reply_work_item", reqId: "r1", itemId: "i1", text: "ok", skippedIndices: [-1] }));
  assert.throws(() => parseClientMessage({ type: "reply_work_item", reqId: "r1", itemId: "i1", text: "ok", skippedIndices: Array(21).fill(0) }));
  assert.throws(() => parseClientMessage({ type: "read_work_item_attachment", reqId: "r1", itemId: "i1", attachmentRef: "", kind: "text" }));
  assert.throws(() => parseClientMessage({ type: "read_work_item_attachment", reqId: "r1", itemId: "i1", attachmentRef: "a".repeat(4097), kind: "text" }));
  assert.throws(() => parseClientMessage({ type: "read_work_item_attachment", reqId: "r1", itemId: "i1", attachmentRef: "a.md", kind: "video" }));
  assert.throws(() => parseClientMessage({ type: "read_work_item_attachment", reqId: "r1", itemId: "i1", attachmentRef: "a.md", kind: "text", offset: -1 }));
  assert.throws(() => parseClientMessage({ type: "read_work_item_attachment", reqId: "r1", itemId: "i1", attachmentRef: "a.md", kind: "text", length: 0 }));
  assert.throws(() => parseClientMessage({ type: "read_work_item_attachment", reqId: "r1", itemId: "i1", attachmentRef: "a.md", kind: "text", length: 262145 }));
});
