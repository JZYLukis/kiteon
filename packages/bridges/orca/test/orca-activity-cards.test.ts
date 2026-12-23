import assert from "node:assert/strict";
import test from "node:test";
import { filterQuietOrcaJournalItems } from "../src/orca-quiet-turns.js";
import { translateJournalItem } from "../src/orca-translator.js";
import type { OrcaJournalRenderItem } from "../src/orca-types.js";

function item(itemId: string, revision: number, body: Record<string, unknown>, observedAt = 1766000000.8): OrcaJournalRenderItem {
  return { itemId, revision, sequence: 1, observedAt, body };
}

test("translates all 7 Orca activity card kinds and enforces non-collapsible guardrails", () => {
  const prev = new Map<string, string>();

  // 1. bot-item-note -> work_item_prompt (ask, non-collapsible, attention)
  const promptRes = translateJournalItem(
    item("n1", 1, {
      kind: "bot-item-note",
      noteId: "note_1",
      by: "bot",
      owner: { botId: "b1", name: "Helper" },
      entries: [
        {
          uid: "itm_28",
          number: 28,
          title: "Release sign-off",
          status: "needs_you",
          event: "commented",
          text: "Ship Wave 2?",
          question: { id: "e9", text: "Ship Wave 2?" },
          images: [{ path: "/fixture/shot.png", name: "shot.png", bytes: 100 }],
        },
      ],
    }),
    "t1", "seg_1", prev, { isBotThread: true },
  );
  assert.equal(promptRes.events[0]?.kind, "activity_card");
  assert.equal(promptRes.events[0]?.payload.cardKind, "work_item_prompt");
  assert.equal(promptRes.events[0]?.payload.collapsible, false);
  assert.equal(promptRes.events[0]?.payload.tone, "attention");
  assert.equal(promptRes.events[0]?.payload.targetItemRef, "itm_28");
  assert.equal(promptRes.events[0]?.payload.imageRef, "/fixture/shot.png");
  assert.equal(promptRes.events[0]?.payload.timestamp, 1766000000);

  // 2. bot-item-note -> work_item_note (bot status, collapsible) vs owner note (dropped)
  const noteRes = translateJournalItem(
    item("n2", 1, {
      kind: "bot-item-note",
      noteId: "note_2",
      by: "bot",
      entries: [{ uid: "itm_29", number: 29, title: "Docs updated", status: "working", event: "status", from: "planned", to: "working" }],
    }),
    "t1", "seg_1", prev, { isBotThread: true },
  );
  assert.equal(noteRes.events[0]?.payload.cardKind, "work_item_note");
  assert.equal(noteRes.events[0]?.payload.collapsible, true);

  const ownerDrop = translateJournalItem(
    item("n3", 1, {
      kind: "bot-item-note",
      noteId: "note_3",
      by: "owner",
      entries: [{ uid: "itm_29", number: 29, title: "Docs", status: "done", event: "status", from: "working", to: "done" }],
    }),
    "t1", "seg_1", prev, { isBotThread: true },
  );
  assert.equal(ownerDrop.dropped, true);
  assert.equal(ownerDrop.events.length, 0);

  // 3. agent-start -> agent_dispatch strips "orca_session_id:" prefix & keeps followUp label
  const startRes = translateJournalItem(
    item("s1", 1, {
      kind: "agent-start",
      dispatchId: "ctx_1",
      worker: { party: { orcaSessionId: "orca_session_id:6732eff6-f6e4-4edb-9409-0b9d50942eab" }, name: "Worker-A", agent: "claude" },
      task: "Run audit",
      followUp: { of: "ctx_0", reopened: true },
    }),
    "t1", "seg_1", prev, { isBotThread: true },
  );
  assert.equal(startRes.events[0]?.payload.cardKind, "agent_dispatch");
  assert.equal(startRes.events[0]?.payload.targetThreadId, "6732eff6-f6e4-4edb-9409-0b9d50942eab");
  assert.equal(startRes.events[0]?.payload.collapsible, true);
  assert.match(String(startRes.events[0]?.payload.title), /^Reopened worker/);

  // 4. automation-saved: persistent webhook (including once: null) is non-collapsible; regular is collapsible
  const webhookRes = translateJournalItem(
    item("a1", 1, {
      kind: "automation-saved",
      change: "created",
      automation: { id: "au1", name: "Hook", once: null, on: [{ source: "webhook", hookId: "wh_1" }] },
    }),
    "t1", "seg_1", prev, { isBotThread: true },
  );
  assert.equal(webhookRes.events[0]?.payload.cardKind, "automation");
  assert.equal(webhookRes.events[0]?.payload.collapsible, false);

  const schedRes = translateJournalItem(
    item("a2", 1, {
      kind: "automation-saved",
      change: "updated",
      automation: { id: "au2", name: "Once", once: { by: 100 } },
    }),
    "t1", "seg_1", prev, { isBotThread: true },
  );
  assert.equal(schedRes.events[0]?.payload.collapsible, true);

  // 5. automation-run-not-started -> tone error, non-collapsible
  const failRes = translateJournalItem(
    item("a3", 1, {
      kind: "automation-run-not-started",
      run: { runId: "r1", automation: { id: "au3", name: "Nightly" } },
      error: "Busy",
      text: "Check logs",
      at: 1766000010.5,
    }),
    "t1", "seg_1", prev, { isBotThread: true },
  );
  assert.equal(failRes.events[0]?.payload.tone, "error");
  assert.equal(failRes.events[0]?.payload.collapsible, false);
  assert.equal(failRes.events[0]?.payload.timestamp, 1766000010);

  // 6. wait-ended
  const waitRes = translateJournalItem(
    item("w1", 1, { kind: "wait-ended", automation: { id: "au4", name: "CI" }, ending: { kind: "ran", at: 1766000020 } }),
    "t1", "seg_1", prev, { isBotThread: true },
  );
  assert.equal(waitRes.events[0]?.payload.cardKind, "wait_ended");
  assert.equal(waitRes.events[0]?.payload.collapsible, true);

  // 7. tool-added
  const toolRes = translateJournalItem(
    item("tl1", 1, { kind: "tool-added", tool: { name: "github", detail: "MCP" }, addedAt: 1766000030 }),
    "t1", "seg_1", prev, { isBotThread: true },
  );
  assert.equal(toolRes.events[0]?.payload.cardKind, "tool_added");
  assert.equal(toolRes.events[0]?.payload.collapsible, true);
});

test("quiet turn filter preserves work_item_prompt and automation-run-not-started even with NO_REPLY", () => {
  const opener = item("u1", 1, {
    kind: "message",
    role: "user",
    origin: "automation-run",
    blocks: [{ type: "text", text: "tick" }],
  });
  const promptCard = item("n_ask", 1, {
    kind: "bot-item-note",
    noteId: "n1",
    by: "bot",
    entries: [{ uid: "itm_1", number: 1, title: "Need ok", status: "needs_you", event: "commented", text: "Ok?", question: { id: "q1", text: "Ok?" } }],
  });
  const quietReply = item("asst1", 1, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO_REPLY" }] });
  const turnEnd = item("t1", 1, { kind: "turn", state: "completed" });

  const kept = filterQuietOrcaJournalItems([opener, promptCard, quietReply, turnEnd], { isBotThread: true });
  assert.equal(kept.length, 4);

  const errCard = item("ae1", 1, { kind: "automation-run-not-started", run: { automation: { name: "Sync" } }, error: "Failed" });
  const keptErr = filterQuietOrcaJournalItems([opener, errCard, quietReply, turnEnd], { isBotThread: true });
  assert.equal(keptErr.length, 4);

  // Plain quiet turn with no urgent card still gets silenced
  const silenced = filterQuietOrcaJournalItems([opener, quietReply, turnEnd], { isBotThread: true });
  assert.equal(silenced.length, 0);

  // P0-1: routine commented bot-item-note WITHOUT question must NOT become urgent prompt or block quiet silencing
  const routineComment = item("n_routine", 1, {
    kind: "bot-item-note",
    noteId: "n_r",
    by: "bot",
    entries: [
      null,
      "bad",
      { uid: "itm_9", number: 9, title: "Progress", status: "working", event: "commented", text: "Still working" },
    ],
  });
  const routineRes = translateJournalItem(routineComment, "t1", "seg_1", new Map(), { isBotThread: true });
  assert.equal(routineRes.events.length, 0);
  assert.equal(routineRes.dropped, true);
  const silencedRoutine = filterQuietOrcaJournalItems([opener, routineComment, quietReply, turnEnd], { isBotThread: true });
  assert.equal(silencedRoutine.length, 0);

  // P0-2 & P1-2: agent_mail strips "agent-session:" / "orca_session_id:" prefix, and inline cards clamp UTF-8 bytes & title chars
  const cjkLong = "中".repeat(7000);
  const autoCard = translateJournalItem(
    item("auto_cjk", 1, {
      kind: "message",
      role: "user",
      origin: "automation-run",
      automationRun: { automation: { name: "名".repeat(300) } },
      blocks: [{ type: "text", text: cjkLong }],
    }),
    "t1", "seg_1", new Map(), { isBotThread: true },
  );
  assert.equal(autoCard.events[0]?.kind, "activity_card");
  assert.ok(String(autoCard.events[0]?.payload.title).length <= 240);
  assert.ok(Buffer.byteLength(String(autoCard.events[0]?.payload.body), "utf8") <= 16384);

  const mailCard = translateJournalItem(
    item("mail_norm", 1, {
      kind: "message",
      role: "user",
      from: {
        kind: "agent",
        senders: [{ name: "Worker", party: { orcaSessionId: "agent-session:abc-123" }, toConversation: true }],
        orchestration: { message: "mail-notice" },
      },
      blocks: [{ type: "text", text: "Done" }],
    }),
    "t1", "seg_1", new Map(), { isBotThread: true },
  );
  assert.equal(mailCard.events[0]?.payload.targetThreadId, "abc-123");
});
