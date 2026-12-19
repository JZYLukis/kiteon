import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  parseClientMessage,
  QUEUE_ACTION_TYPES,
  SEND_PROMPT_DELIVERIES,
  SERVER_QUEUE_ITEM_STATES,
  SERVER_QUEUE_PAUSE_REASONS,
  SERVER_QUEUE_SEND_MODES,
} from "../src/index.js";

describe("Phase 2B queue & async question protocol validation", () => {
  it("exports expected enum arrays", () => {
    assert.deepEqual(SERVER_QUEUE_ITEM_STATES, ["waiting", "returned"]);
    assert.deepEqual(SERVER_QUEUE_PAUSE_REASONS, ["stopped", "failed", "restarted", "other"]);
    assert.deepEqual(SERVER_QUEUE_SEND_MODES, ["steer", "interrupt", "send"]);
    assert.deepEqual(SEND_PROMPT_DELIVERIES, ["auto", "queue", "steer"]);
    assert.deepEqual(QUEUE_ACTION_TYPES, ["send_now", "delete", "edit", "move", "resume"]);
  });

  it("validates send_prompt.delivery strictly", () => {
    for (const delivery of ["auto", "queue", "steer"] as const) {
      const parsed = parseClientMessage({
        type: "send_prompt",
        reqId: "r1",
        threadId: "t1",
        text: "hello",
        delivery,
      });
      assert.equal(parsed.type, "send_prompt");
      if (parsed.type === "send_prompt") {
        assert.equal(parsed.delivery, delivery);
      }
    }

    const omitted = parseClientMessage({
      type: "send_prompt",
      reqId: "r2",
      threadId: "t1",
      text: "hello",
    });
    assert.equal(omitted.type, "send_prompt");
    if (omitted.type === "send_prompt") {
      assert.equal(omitted.delivery, undefined);
    }

    assert.throws(() =>
      parseClientMessage({
        type: "send_prompt",
        reqId: "r3",
        threadId: "t1",
        text: "hello",
        delivery: "queue-if-active",
      }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "send_prompt",
        reqId: "r4",
        threadId: "t1",
        text: "hello",
        delivery: 123,
      }),
    );
  });

  it("validates queue_action for send_now, delete, edit, move, and resume", () => {
    const sendNow = parseClientMessage({
      type: "queue_action",
      reqId: "q1",
      threadId: "t1",
      action: "send_now",
      messageId: "msg_1",
    });
    assert.deepEqual(sendNow, {
      type: "queue_action",
      reqId: "q1",
      threadId: "t1",
      action: "send_now",
      messageId: "msg_1",
    });

    const del = parseClientMessage({
      type: "queue_action",
      reqId: "q2",
      threadId: "t1",
      action: "delete",
      messageId: "msg_1",
    });
    assert.equal(del.type, "queue_action");

    // Edit preserves exact text without trimming
    const edit = parseClientMessage({
      type: "queue_action",
      reqId: "q3",
      threadId: "t1",
      action: "edit",
      messageId: "msg_1",
      text: "  keep spacing  ",
    });
    assert.equal(edit.type, "queue_action");
    if (edit.type === "queue_action") {
      assert.equal(edit.text, "  keep spacing  ");
    }

    // Move accepts strictly one of beforeMessageId (string | null) or afterMessageId (string)
    const moveEnd = parseClientMessage({
      type: "queue_action",
      reqId: "q4",
      threadId: "t1",
      action: "move",
      messageId: "msg_1",
      beforeMessageId: null,
    });
    assert.deepEqual(moveEnd, {
      type: "queue_action",
      reqId: "q4",
      threadId: "t1",
      action: "move",
      messageId: "msg_1",
      beforeMessageId: null,
    });

    const moveBefore = parseClientMessage({
      type: "queue_action",
      reqId: "q5",
      threadId: "t1",
      action: "move",
      messageId: "msg_1",
      beforeMessageId: "msg_2",
    });
    assert.equal(moveBefore.type, "queue_action");

    const moveAfter = parseClientMessage({
      type: "queue_action",
      reqId: "q6",
      threadId: "t1",
      action: "move",
      messageId: "msg_1",
      afterMessageId: "msg_0",
    });
    assert.equal(moveAfter.type, "queue_action");

    const resume = parseClientMessage({
      type: "queue_action",
      reqId: "q7",
      threadId: "t1",
      action: "resume",
    });
    assert.deepEqual(resume, {
      type: "queue_action",
      reqId: "q7",
      threadId: "t1",
      action: "resume",
    });
  });

  it("rejects invalid queue_action payloads and boundary violations", () => {
    // Unknown action
    assert.throws(() =>
      parseClientMessage({ type: "queue_action", reqId: "e1", threadId: "t1", action: "clear" }),
    );
    // Missing messageId for non-resume
    assert.throws(() =>
      parseClientMessage({ type: "queue_action", reqId: "e2", threadId: "t1", action: "delete" }),
    );
    // Oversized messageId (> 128 chars) or control char / outer whitespace
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e3",
        threadId: "t1",
        action: "delete",
        messageId: "m".repeat(129),
      }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e4",
        threadId: "t1",
        action: "delete",
        messageId: " msg_1 ",
      }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e5",
        threadId: "t1",
        action: "delete",
        messageId: "msg\x01",
      }),
    );
    // resume forbids extra fields
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e6",
        threadId: "t1",
        action: "resume",
        messageId: "msg_1",
      }),
    );
    // edit requires non-empty text within 512 KiB
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e7",
        threadId: "t1",
        action: "edit",
        messageId: "msg_1",
        text: "   ",
      }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e8",
        threadId: "t1",
        action: "edit",
        messageId: "msg_1",
        text: "a".repeat(512 * 1024 + 1),
      }),
    );
    // move requires strict XOR of beforeMessageId and afterMessageId
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e9",
        threadId: "t1",
        action: "move",
        messageId: "msg_1",
      }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e10",
        threadId: "t1",
        action: "move",
        messageId: "msg_1",
        beforeMessageId: "msg_2",
        afterMessageId: "msg_3",
      }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e11",
        threadId: "t1",
        action: "move",
        messageId: "msg_1",
        afterMessageId: null,
      }),
    );
    // Non-edit forbids text
    assert.throws(() =>
      parseClientMessage({
        type: "queue_action",
        reqId: "e12",
        threadId: "t1",
        action: "send_now",
        messageId: "msg_1",
        text: "nope",
      }),
    );
    // Whitespace-only or padded threadId rejected; non-whitespace control chars rejected in edit.text while \t\n\r allowed
    assert.throws(() =>
      parseClientMessage({ type: "queue_action", reqId: "e13", threadId: "   ", action: "resume" }),
    );
    assert.throws(() =>
      parseClientMessage({ type: "queue_action", reqId: "e14", threadId: " t1 ", action: "resume" }),
    );
    assert.throws(() =>
      parseClientMessage({ type: "queue_action", reqId: "e15", threadId: "t1", action: "edit", messageId: "m1", text: "bad\x07text" }),
    );
    const multilineEdit = parseClientMessage({
      type: "queue_action",
      reqId: "e16",
      threadId: "t1",
      action: "edit",
      messageId: "m1",
      text: "line1\n\tline2\r\n",
    });
    assert.equal(multilineEdit.type, "queue_action");
    assert.throws(() =>
      parseClientMessage({ type: "skip_async_question", reqId: "e17", threadId: "   ", itemId: "aq_1" }),
    );
  });

  it("validates skip_async_question strictly", () => {
    const ok = parseClientMessage({
      type: "skip_async_question",
      reqId: "s1",
      threadId: "t1",
      itemId: "q_item_1",
    });
    assert.deepEqual(ok, {
      type: "skip_async_question",
      reqId: "s1",
      threadId: "t1",
      itemId: "q_item_1",
    });

    assert.throws(() =>
      parseClientMessage({
        type: "skip_async_question",
        reqId: "s2",
        threadId: "t1",
        itemId: "",
      }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "skip_async_question",
        reqId: "s3",
        threadId: "t1",
        itemId: "q".repeat(513),
      }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "skip_async_question",
        reqId: "s4",
        threadId: "t1",
        itemId: "q\x001",
      }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "skip_async_question",
        reqId: "s5",
        threadId: "t1",
        itemId: " trimmed ",
      }),
    );
  });
});
