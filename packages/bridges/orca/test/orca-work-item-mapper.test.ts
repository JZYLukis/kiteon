import assert from "node:assert/strict";
import test from "node:test";
import {
  extractCommentAttachments,
  mapOrcaBotItemDetail,
  mapOrcaBotItemStatus,
  mapOrcaWorkItemError,
} from "../src/orca-work-item-mapper.js";

const SAMPLE_MD_PATH = "/fixture/.orca/agent-session-attachments/12345678-1234-1234-1234-123456789abc/audit.md";
const SAMPLE_PNG_PATH = "C:\\fixture\\agent-session-attachments\\12345678-1234-1234-1234-123456789abc\\shot.png";

test("extractCommentAttachments extracts POSIX and Windows store paths and cleans text", () => {
  const res = extractCommentAttachments(`Please review @${SAMPLE_MD_PATH}\nand @${SAMPLE_PNG_PATH}\nIgnore @/not/store/file.ts`);
  assert.equal(res.attachments.length, 2);
  assert.equal(res.attachments[0]?.kind, "text");
  assert.equal(res.attachments[0]?.name, "audit.md");
  assert.equal(res.attachments[0]?.mimeType, "text/markdown");
  assert.equal(res.attachments[1]?.kind, "image");
  assert.equal(res.attachments[1]?.name, "shot.png");
  assert.equal(res.attachments[1]?.mimeType, "image/png");
  assert.ok(!res.cleanText.includes(SAMPLE_MD_PATH));
  assert.ok(res.cleanText.includes("@/not/store/file.ts"));
});

test("mapOrcaBotItemStatus normalizes waiting and needs_you accurately", () => {
  assert.equal(mapOrcaBotItemStatus("needs_you"), "needs_attention");
  assert.equal(mapOrcaBotItemStatus("working"), "in_progress");
  assert.equal(mapOrcaBotItemStatus("waiting"), "waiting");
  assert.equal(mapOrcaBotItemStatus("planned"), "planned");
  assert.equal(mapOrcaBotItemStatus("done"), "done");
  assert.equal(mapOrcaBotItemStatus("canceled"), "canceled");
  assert.equal(mapOrcaBotItemStatus("future_unknown"), "in_progress");
});

test("mapOrcaBotItemDetail maps multi-question ask, integer timestamps, and worker threadId links", () => {
  const detail = mapOrcaBotItemDetail(
    {
      uid: "itm_28",
      number: 28,
      owner: { botId: "bot_1", name: "Helper" },
      title: "Phase 3 approval",
      description: "Full desc",
      doneMeans: "All tests green",
      status: "needs_you",
      chat: { id: "chat_home", kind: "home", title: "Home" },
      question: { eventId: "e413", text: "Confirm Wave 1 scope" },
      links: [
        { kind: "dispatch", ref: "ctx_1", latest: "sess_worker_1", title: "Worker", state: "working", agent: "claude", report: null },
        { kind: "file", ref: "docs/report.md" },
        { kind: "pr", ref: "org/repo#9", pr: { shown: true, number: 9, url: "https://github.com/org/repo/pull/9", state: "open", checks: "passing", title: "PR 9" } },
      ],
      version: 3.9,
      lastEventId: "e413",
      lastActivityAt: 1766000001.75,
      createdAt: 1766000000.25,
      updatedAt: 1766000001.99,
      closedAt: null,
    },
    [
      {
        id: "e413",
        kind: "commented",
        actor: { kind: "bot", botId: "bot_1", chatId: "chat_home" },
        at: 1766000001.88,
        data: {
          text: `Summary @${SAMPLE_MD_PATH}`,
          ask: {
            context: "Choose rollout plan",
            questions: [
              {
                prompt: "Scope?",
                options: [
                  { label: "Wave 1", detail: "Core only" },
                  { label: "Wave 1+2" },
                ],
                recommended: 0,
              },
              {
                prompt: "Platforms?",
                options: [{ label: "Android" }, { label: "iOS" }],
                multi: true,
              },
            ],
          },
        },
      },
    ],
    {
      hostCapabilities: [
        "bots.items.v1",
        "bots.item-comment-question-id.v1",
        "bots.item-comment-request-id.v1",
        "bots.item-comment-plain.v1",
        "bots.item-comment-skipped.v1",
        "bots.item-waiting.v1",
      ],
      resolveWorkspaceId: () => "wt_bot_1",
      resolveOriginThreadId: () => "sess_home_1",
      resolveThreadId: (ref) => (ref === "sess_worker_1" ? "sess_worker_1" : undefined),
    },
  );

  assert.ok(detail);
  assert.equal(detail.summary.itemId, "itm_28");
  assert.equal(detail.summary.number, 28);
  assert.equal(detail.summary.workspaceId, "wt_bot_1");
  assert.equal(detail.summary.originThreadId, "sess_home_1");
  assert.equal(detail.summary.needsAttention, true);
  assert.equal(detail.summary.createdAt, 1766000000);
  assert.equal(detail.summary.updatedAt, 1766000001);
  assert.equal(detail.summary.lastActivityAt, 1766000001);
  assert.equal(detail.summary.version, 3);
  assert.equal(detail.links[0]?.threadId, "sess_worker_1");
  assert.equal(detail.links[1]?.filePath, "docs/report.md");
  assert.equal(detail.links[2]?.url, "https://github.com/org/repo/pull/9");
  assert.ok(detail.activePrompt);
  assert.equal(detail.activePrompt.promptId, "e413");
  assert.equal(detail.activePrompt.createdAt, 1766000001);
  assert.equal(detail.activePrompt.questions.length, 2);
  assert.equal(detail.activePrompt.questions[0]?.options[0]?.recommended, true);
  assert.equal(detail.activePrompt.questions[1]?.multi, true);
  assert.equal(detail.events[0]?.attachments?.[0]?.name, "audit.md");
  assert.equal(detail.capabilities.canReplyToPrompt, true);
});

test("mapOrcaWorkItemError maps item_changed to WORK_ITEM_CHANGED with isRpcError", () => {
  const err = Object.assign(new Error("item_changed"), { code: "item_changed" });
  const mapped = mapOrcaWorkItemError(err) as Error & { code?: string; isRpcError?: boolean };
  assert.equal(mapped.code, "WORK_ITEM_CHANGED");
  assert.equal(mapped.isRpcError, true);
});

test("mapOrcaBotItemDetail maps waiting status, non-comment events, url/automation links, and fallback prompt", () => {
  const detail = mapOrcaBotItemDetail(
    {
      uid: "itm_29",
      number: 29,
      owner: { botId: "bot_1", name: "Helper" },
      title: "Waiting on CI",
      status: "needs_you",
      wait: { text: "CI run", at: 100 },
      question: { eventId: "e5", text: "Free-text question?" },
      links: [
        { kind: "url", ref: "https://example.com/issue/7", issue: { title: "Issue 7", state: "open" } },
        { kind: "automation", ref: "auto_1", name: "Watch CI", active: true },
      ],
      version: 1,
      lastActivityAt: 200,
      createdAt: 100,
      updatedAt: 200,
    },
    [
      { id: "e1", kind: "made", actor: { kind: "orca", why: "rule" }, at: 100, data: {} },
      { id: "e2", kind: "status", actor: { kind: "owner", person: { accountId: "u1", name: "Owner" } }, at: 110, data: { from: "planned", to: "working" } },
      { id: "e3", kind: "linked", actor: { kind: "bot", botId: "bot_1" }, at: 120, data: { ref: "docs/a.md" } },
      { id: "e4", kind: "snoozed", actor: { kind: "owner" }, at: 130, data: {} },
      { id: "e5", kind: "wait_ended", actor: { kind: "orca" }, at: 140, data: {} },
    ],
    { hostCapabilities: ["bots.items.v1"] },
  );
  assert.ok(detail);
  assert.equal(detail.summary.waitReason, "CI run");
  assert.equal(detail.links[0]?.kind, "url");
  assert.equal(detail.links[0]?.title, "Issue 7");
  assert.equal(detail.links[1]?.kind, "automation");
  assert.equal(detail.links[1]?.status, "active");
  assert.equal(detail.activePrompt?.promptId, "e5");
  assert.equal(detail.activePrompt?.questions.length, 0);
  assert.equal(detail.activePrompt?.fallbackText, "Free-text question?");
  assert.equal(detail.events.length, 5);
  assert.equal(detail.events[1]?.summary, "Status changed to working");
  assert.equal(detail.events[2]?.summary, "Linked docs/a.md");
  assert.equal(detail.events[3]?.summary, "Snoozed");
  assert.equal(detail.events[4]?.summary, "Wait ended");
});

test("P0-3/P1-5/Wave2: off-page decisions, quickPrompt, data.answers suppression, closed suppression, and linked data.links", () => {
  const decisions = [
    {
      question: "Ship Wave 2?",
      replies: [
        { label: "Ship now", detail: "Full parity", recommended: true },
        { label: "Hold" },
      ],
    },
    {
      question: "Include polish?",
      replies: [{ label: "Yes", recommended: false }, { label: "No", recommended: false }],
    },
  ];
  const offPage = mapOrcaBotItemDetail(
    {
      uid: "itm_30",
      number: 30,
      owner: { botId: "bot_1", name: "Helper" },
      title: "Off-page ask",
      status: "needs_you",
      question: { eventId: "e1", text: "Ship Wave 2?", decisions },
      version: 2,
      lastActivityAt: 300,
      createdAt: 100,
      updatedAt: 300,
    },
    [
      { id: "e55", kind: "linked", actor: { kind: "bot", botId: "bot_1" }, at: 200, data: { links: ["pr:org/repo#1", "docs/a.md"] } },
    ],
    { hostCapabilities: ["bots.items.v1", "bots.item-comment-question-id.v1"] },
  );
  assert.ok(offPage);
  assert.equal(offPage.summary.quickPrompt?.promptId, "e1");
  assert.equal(offPage.summary.quickPrompt?.questions.length, 2);
  assert.equal(offPage.summary.quickPrompt?.questions[0]?.options[0]?.recommended, true);
  assert.equal(offPage.activePrompt?.promptId, "e1");
  assert.equal(offPage.activePrompt?.questions.length, 2);
  assert.equal(offPage.events[0]?.summary, "Linked pr:org/repo#1, docs/a.md");

  // Closed item suppresses activePrompt
  const closed = mapOrcaBotItemDetail(
    {
      uid: "itm_31",
      number: 31,
      owner: { botId: "bot_1" },
      title: "Already done",
      status: "done",
      question: { eventId: "e1", text: "Old q", decisions },
      version: 3,
      lastActivityAt: 400,
      createdAt: 100,
      updatedAt: 400,
    },
    [],
    { hostCapabilities: ["bots.items.v1"] },
  );
  assert.equal(closed?.activePrompt, undefined);
  assert.equal(closed?.summary.quickPrompt, undefined);

  // Answered owner comment via data.answers links answeredPromptId and suppresses activePrompt
  const answered = mapOrcaBotItemDetail(
    {
      uid: "itm_32",
      number: 32,
      owner: { botId: "bot_1" },
      title: "Answered ask",
      status: "needs_you",
      question: { eventId: "e10", text: "Go?", decisions: [decisions[0]!] },
      version: 2,
      lastActivityAt: 500,
      createdAt: 100,
      updatedAt: 500,
    },
    [
      { id: "e10", kind: "commented", actor: { kind: "bot", botId: "bot_1" }, at: 200, data: { text: "Go?" } },
      { id: "e11", kind: "commented", actor: { kind: "owner" }, at: 250, data: { text: "Ship now", answers: "e10" } },
    ],
    { hostCapabilities: ["bots.items.v1"] },
  );
  assert.equal(answered?.events[1]?.answeredPromptId, "e10");
  assert.equal(answered?.activePrompt, undefined);

  // Partial skip filters skipped sub-question index on multi-question ask
  const partialSkipped = mapOrcaBotItemDetail(
    {
      uid: "itm_33",
      number: 33,
      owner: { botId: "bot_1" },
      title: "Multi skip",
      status: "needs_you",
      question: { eventId: "e20", text: "Choose", decisions },
      version: 2,
      lastActivityAt: 500,
      createdAt: 100,
      updatedAt: 500,
    },
    [
      { id: "e20", kind: "commented", actor: { kind: "bot", botId: "bot_1" }, at: 200, data: { text: "Choose" } },
      { id: "e21", kind: "commented", actor: { kind: "owner" }, at: 250, data: { text: "skip 0", skipped: [0] } },
    ],
    { hostCapabilities: ["bots.items.v1"] },
  );
  assert.equal(partialSkipped?.activePrompt?.questions.length, 1);
  assert.equal(partialSkipped?.activePrompt?.questions[0]?.prompt, "Include polish?");

  // P1-1: unknown future event preceding qEventId must NOT shift raw data pairing,
  // and off-page qEventId answered explicitly via data.answers suppresses activePrompt.
  const misalignedSafe = mapOrcaBotItemDetail(
    {
      uid: "itm_34",
      number: 34,
      owner: { botId: "bot_1" },
      title: "Unknown event before ask",
      status: "needs_you",
      question: { eventId: "e50", text: "Proceed?", decisions: [decisions[0]!] },
      version: 2,
      lastActivityAt: 600,
      createdAt: 100,
      updatedAt: 600,
    },
    [
      { id: "e49", kind: "future_kind_v9", actor: { kind: "orca" }, at: 150, data: { plain: true } },
      { id: "e50", kind: "commented", actor: { kind: "bot", botId: "bot_1" }, at: 200, data: { text: "Proceed?" } },
      { id: "e51", kind: "commented", actor: { kind: "owner" }, at: 250, data: { text: "Side comment", plain: true } },
    ],
    { hostCapabilities: ["bots.items.v1"] },
  );
  assert.equal(misalignedSafe?.activePrompt?.promptId, "e50");

  const offPageAnswered = mapOrcaBotItemDetail(
    {
      uid: "itm_35",
      number: 35,
      owner: { botId: "bot_1" },
      title: "Off-page answered",
      status: "needs_you",
      question: { eventId: "e1", text: "Old q", decisions: [decisions[0]!] },
      version: 2,
      lastActivityAt: 700,
      createdAt: 100,
      updatedAt: 700,
    },
    [
      { id: "e60", kind: "commented", actor: { kind: "owner" }, at: 650, data: { text: "Ship now", answers: "e1" } },
    ],
    { hostCapabilities: ["bots.items.v1"] },
  );
  assert.equal(offPageAnswered?.activePrompt, undefined);
});
