import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { BridgeThreadTimeline } from "@kiteon/bridge-sdk";
import { ClientSubscriber } from "@kiteon/daemon";
import { OrcaCatalogCache } from "../src/orca-catalog.js";
import { extractLatestPromptTitle } from "../src/orca-catalog-helpers.js";
import {
  cleanOrcaPromptTitle,
  codexHeartbeatDisplayText,
  isHumanUserMessageBody,
  isQuietBotResult,
  stripAntigravityOrcaContextPrefix,
  stripDispatchTaskPreamble,
  stripOrchestrationMailEnvelope,
  stripQuietBotMarker,
} from "../src/orca-orchestration-filter.js";
import { createOrcaThreadQueueState } from "../src/orca-queue.js";
import { fetchOrcaThreadHistoryPage } from "../src/orca-history.js";
import { filterQuietOrcaJournalItems, OrcaQuietStreamBuffer } from "../src/orca-quiet-turns.js";
import { BridgedOrcaThread, handleJournalStreamEvent } from "../src/orca-stream.js";
import { OrcaTextAppendReader, translateJournalItem } from "../src/orca-translator.js";
import { OrcaJournalRenderItem } from "../src/orca-types.js";
import { convertEditPatchHunksToDiffContents, parseUnifiedPatchToDiffContents } from "../src/unified-patch-to-diff.js";

function makeItem(
  itemId: string,
  sequence: number,
  body: Record<string, unknown>,
): OrcaJournalRenderItem {
  return { itemId, revision: 1, sequence, observedAt: 1000 + sequence, body };
}

function makeThreadState(threadId: string): BridgedOrcaThread {
  return {
    threadId,
    timeline: new BridgeThreadTimeline({ syncEpochPrefix: "orca" }),
    subscribers: new Set<ClientSubscriber>(),
    attachGeneration: 0,
    desyncResubscribeAttempts: 0,
    textAppendReader: new OrcaTextAppendReader(),
    toolOutputAppendEnabled: false,
    previousTextByItemId: new Map(),
    pendingPermissions: new Map(),
    activePermissionRequestIdByItemId: new Map(),
    resolvedPermissionRequestIdByItemId: new Map(),
    pendingDesyncReset: false,
    config: { currentModeId: "default", configOptions: [], availableCommands: [] },
    queueState: createOrcaThreadQueueState(),
    asyncQuestion: null,
    quietStreamBuffer: new OrcaQuietStreamBuffer(),
  };
}

function makeStreamDeps(isBotThread: boolean) {
  return {
    permissionMediator: { add: () => undefined, remove: () => undefined, reconcile: () => undefined, list: () => [] } as never,
    buildThreadSummary: (s: BridgedOrcaThread) => ({
      threadId: s.threadId,
      title: "T",
      cwd: "",
      activeSegmentId: "seg_1",
      activeEngineId: "codex",
      status: "idle" as const,
      latestSeq: 0,
      createdAt: 0,
      updatedAt: 0,
    }),
    buildSegments: () => [],
    isBotThread: () => isBotThread,
    requestResubscribe: () => undefined,
  };
}

describe("Orca mobile orchestration, bot mail & worker filtering", () => {
  it("Group 1: zero-false-positive human protection preserves literal NO_REPLY, envelope, and TASK text", () => {
    for (const text of ["NO_REPLY", "──── From: fake ────", "=== TASK ===\nDo work"]) {
      const item = makeItem("h1", 1, {
        kind: "message",
        role: "user",
        blocks: [{ type: "text", text }],
      });
      assert.equal(isHumanUserMessageBody(item.body), true);
      const res = translateJournalItem(item, "s1", "seg_1", new Map(), { isBotThread: true });
      assert.equal(res.events.length, 1);
      assert.equal(res.events[0]?.kind, "user_message");
      assert.equal(res.events[0]?.payload.text, text);
    }

    // Connector-origin messages are also human.
    const connItem = makeItem("hc1", 2, {
      kind: "message",
      role: "user",
      origin: "connector",
      blocks: [{ type: "text", text: "From Slack human" }],
    });
    assert.equal(isHumanUserMessageBody(connItem.body), true);
    assert.equal(translateJournalItem(connItem, "s1", "seg_1", new Map()).events[0]?.kind, "user_message");
  });

  it("Group 2: drops orca:items mail, command.idle, card-answer, and internal status entries", () => {
    const itemMail = makeItem("im1", 1, {
      kind: "message",
      role: "user",
      from: {
        kind: "agent",
        senders: [{ party: { address: "orca:items" }, name: "Items" }],
        orchestration: { message: "mail-notice", messages: [{ messageId: "m1", from: "orca:items" }] },
      },
      blocks: [{ type: "text", text: "[Orca: Item updated]" }],
    });
    assert.equal(translateJournalItem(itemMail, "s1", "seg_1", new Map(), { isBotThread: false }).events.length, 0);

    const idleCmd = makeItem("ic1", 2, {
      kind: "message",
      role: "user",
      command: { idle: true },
      blocks: [{ type: "text", text: "/compact" }],
    });
    assert.equal(translateJournalItem(idleCmd, "s1", "seg_1", new Map()).events.length, 0);

    const cardAns = makeItem("ca1", 3, {
      kind: "message",
      role: "user",
      origin: "card-answer",
      blocks: [{ type: "text", text: "selected:yes" }],
    });
    assert.equal(translateJournalItem(cardAns, "s1", "seg_1", new Map()).events.length, 0);

    for (const statusBody of [
      { kind: "status", turnLifecycle: { state: "started" }, message: "starting" },
      { kind: "status", presentation: "history-catch-up", message: "catching up" },
      { kind: "status", presentation: "poisoned-session", message: "poisoned" },
    ]) {
      const ev = translateJournalItem(makeItem("st1", 4, statusBody), "s1", "seg_1", new Map());
      assert.equal(ev.events.length, 0);
    }
  });

  it("Group 3: strips mail-notice (exact spans & legacy) and task preamble, emits activity_card with collapsible rules", () => {
    // Exact content spans (skipping internal botRequest JSON payload)
    const rawSpanMail = "HEADER\nBuild passed\nTests are green.\n{\"botRequest\":true}";
    const subjStart = rawSpanMail.indexOf("Build passed");
    const bodyStart = rawSpanMail.indexOf("Tests are green.");
    const payStart = rawSpanMail.indexOf("{\"botRequest\":true}");
    const spanFrom = {
      kind: "agent",
      senders: [{ party: { address: "worker-1" }, name: "Worker A" }],
      orchestration: {
        message: "mail-notice",
        messages: [
          {
            messageId: "m_span",
            from: "worker-1",
            content: {
              subject: [subjStart, subjStart + "Build passed".length],
              body: [bodyStart, bodyStart + "Tests are green.".length],
              payload: [payStart, rawSpanMail.length],
            },
          },
        ],
      },
    };
    const spanClean = stripOrchestrationMailEnvelope(rawSpanMail, spanFrom);
    assert.equal(spanClean, "Build passed\n\nTests are green.");
    const spanRes = translateJournalItem(
      makeItem("mn_span", 1, { kind: "message", role: "user", from: spanFrom, blocks: [{ type: "text", text: rawSpanMail }] }),
      "s1", "seg_1", new Map(), { isBotThread: false },
    );
    assert.equal(spanRes.events[0]?.kind, "activity_card");
    assert.equal(spanRes.events[0]?.payload.cardId, "orca-mail:mn_span");
    assert.equal(spanRes.events[0]?.payload.cardKind, "agent_mail");
    assert.equal(spanRes.events[0]?.payload.collapsible, true);
    assert.equal(spanRes.events[0]?.payload.title, "Agent mail · Worker A · Build passed");
    assert.equal(spanRes.events[0]?.payload.body, "Build passed\n\nTests are green.");

    // Bot thread emits non-toConversation mail-notice as collapsible agent_mail card (folds into "N updates")
    const botFolded = translateJournalItem(
      makeItem("mn_bot_hide", 2, { kind: "message", role: "user", from: spanFrom, blocks: [{ type: "text", text: rawSpanMail }] }),
      "s_bot", "seg_1", new Map(), { isBotThread: true },
    );
    assert.equal(botFolded.events[0]?.kind, "activity_card");
    assert.equal(botFolded.events[0]?.payload.collapsible, true);

    // Bot thread keeps explicit toConversation: true as non-collapsible agent_mail card
    const convFrom = {
      ...spanFrom,
      senders: [{ party: { address: "helper" }, name: "Helper", toConversation: true }],
    };
    const botShown = translateJournalItem(
      makeItem("mn_bot_show", 3, { kind: "message", role: "user", from: convFrom, blocks: [{ type: "text", text: rawSpanMail }] }),
      "s_bot", "seg_1", new Map(), { isBotThread: true },
    );
    assert.equal(botShown.events[0]?.kind, "activity_card");
    assert.equal(botShown.events[0]?.payload.collapsible, false);
    assert.equal(botShown.events[0]?.payload.title, "Helper · Build passed");

    // Legacy envelope fallback
    const legacyRaw = [
      "──── From: WORKER-2 (worker-2) (worker_done) ────",
      "Subject: Re: Re: CI green",
      "All checks passed cleanly.",
      "[Reply: orca orchestration reply --id m_leg --body \"...\"]",
      "─".repeat(60),
    ].join("\n");
    assert.equal(
      stripOrchestrationMailEnvelope(legacyRaw, null),
      "Re: CI green\nAll checks passed cleanly.",
    );

    // 4KB dispatch task preamble stripped
    const taskRaw = `You are working inside Orca, a multi-agent IDE.\n${"x".repeat(4096)}\n=== TASK ===\nFix wire protocol\nDetails here`;
    assert.equal(stripDispatchTaskPreamble(taskRaw), "Fix wire protocol\nDetails here");
    const taskRes = translateJournalItem(
      makeItem("t_1", 4, {
        kind: "message",
        role: "user",
        from: { kind: "agent", senders: [{ name: "Coordinator" }], orchestration: { message: "task" } },
        blocks: [{ type: "text", text: taskRaw }],
      }),
      "s1", "seg_1", new Map(), { isBotThread: false },
    );
    assert.equal(taskRes.events[0]?.kind, "activity_card");
    assert.equal(taskRes.events[0]?.payload.cardKind, "agent_mail");
    assert.equal(taskRes.events[0]?.payload.title, "Task · Fix wire protocol");
    assert.equal(taskRes.events[0]?.payload.body, "Fix wire protocol\nDetails here");

    // took-over with goal emits non-collapsible Handover card; without goal drops
    const hoGoal = translateJournalItem(
      makeItem("ho1", 5, { kind: "message", role: "user", origin: "took-over", tookOver: { workspace: "demo", goal: "Ship v2" }, blocks: [{ type: "text", text: "handover" }] }),
      "s1", "seg_1", new Map(), { isBotThread: false },
    );
    assert.equal(hoGoal.events[0]?.kind, "activity_card");
    assert.equal(hoGoal.events[0]?.payload.collapsible, false);
    assert.equal(hoGoal.events[0]?.payload.title, "Handover · demo");
    const hoEmpty = translateJournalItem(
      makeItem("ho2", 6, { kind: "message", role: "user", origin: "took-over", blocks: [{ type: "text", text: "handover" }] }),
      "s1", "seg_1", new Map(), { isBotThread: false },
    );
    assert.equal(hoEmpty.events.length, 0);
  });

  it("Group 4: silences quiet NO_REPLY turns (batch + mixed strip + human safety + live anti-flicker buffer)", () => {
    assert.equal(isQuietBotResult("NO_REPLY"), true);
    assert.equal(isQuietBotResult("`NO_REPLY`"), true);
    assert.equal(isQuietBotResult("**NO_REPLY**"), true);
    assert.equal(isQuietBotResult("NO_REPLYgm"), true);
    assert.equal(isQuietBotResult("NO_REPLY_TOKEN"), false);
    assert.equal(stripQuietBotMarker("Summary ready.\nNO_REPLY"), "Summary ready.");

    const quietBatch: OrcaJournalRenderItem[] = [
      makeItem("u_auto", 1, {
        kind: "message",
        role: "user",
        origin: "automation-run",
        blocks: [{ type: "text", text: "Check queue" }],
      }),
      makeItem("tc_1", 2, { kind: "tool-call", callId: "c1", name: "Read", state: "completed" }),
      makeItem("a_quiet", 3, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO_REPLYgm" }] }),
      makeItem("turn_1", 4, { kind: "turn", state: "completed" }),
      // Human turn with literal NO_REPLY must survive!
      makeItem("u_human", 5, { kind: "message", role: "user", blocks: [{ type: "text", text: "NO_REPLY" }] }),
      makeItem("a_human_rep", 6, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Heard you" }] }),
      makeItem("turn_2", 7, { kind: "turn", state: "completed" }),
    ];
    const filtered = filterQuietOrcaJournalItems(quietBatch, { isBotThread: true });
    assert.deepEqual(filtered.map((i) => i.itemId), ["u_human", "a_human_rep", "turn_2"]);

    // Mixed assistant text preserves substantive text and strips trailing NO_REPLY
    const mixed = translateJournalItem(
      makeItem("a_mix", 1, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Important alert!\nNO_REPLY" }] }),
      "s_bot", "seg_1", new Map(), { isBotThread: true },
    );
    assert.equal(mixed.events[0]?.payload.text, "Important alert!");

    // Live streaming anti-flicker: "NO" -> "_REP" -> "LY" emits ZERO message_chunk
    const sQuiet = makeThreadState("s_bot_live");
    const deps = makeStreamDeps(true);
    handleJournalStreamEvent(sQuiet, {
      batch: {
        cursor: { epoch: "ep", sequence: 1 },
        items: [
          makeItem("u_bg", 1, { kind: "message", role: "user", origin: "automation-run", blocks: [{ type: "text", text: "bg" }] }),
        ],
      },
    }, deps);
    handleJournalStreamEvent(sQuiet, {
      batch: {
        cursor: { epoch: "ep", sequence: 2 },
        items: [makeItem("a_live", 2, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO" }] })],
      },
    }, deps);
    handleJournalStreamEvent(sQuiet, {
      batch: {
        cursor: { epoch: "ep", sequence: 3 },
        items: [makeItem("a_live", 3, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO_REP" }] })],
      },
    }, deps);
    handleJournalStreamEvent(sQuiet, {
      batch: {
        cursor: { epoch: "ep", sequence: 4 },
        items: [makeItem("a_live", 4, { kind: "message", role: "assistant", completedAt: 1004, blocks: [{ type: "text", text: "NO_REPLY" }] })],
      },
    }, deps);
    assert.equal(sQuiet.timeline.events.filter((e) => e.kind === "message_chunk").length, 0);

    // Live streaming non-quiet: "NO" -> " problem" flushes cleanly with zero text loss
    const sFlush = makeThreadState("s_flush");
    handleJournalStreamEvent(sFlush, {
      batch: {
        cursor: { epoch: "ep", sequence: 1 },
        items: [
          makeItem("u_bg2", 1, {
            kind: "message",
            role: "user",
            from: { kind: "agent", senders: [{ name: "W1" }], orchestration: { message: "mail-notice", messages: [{ messageId: "m2", from: "w1" }] } },
            blocks: [{ type: "text", text: "hi" }],
          }),
          makeItem("a_f", 2, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO" }] }),
          makeItem("a_f", 3, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO problem" }] }),
        ],
      },
    }, makeStreamDeps(false));
    assert.equal(
      sFlush.timeline.events.filter((e) => e.kind === "message_chunk").map((e) => String(e.payload.text)).join(""),
      "NO problem",
    );
  });

  it("Group 5: handles Codex heartbeat XML (<automation_id>), legacy-only Antigravity echoes & context false-positive guards", () => {
    assert.equal(codexHeartbeatDisplayText("<heartbeat><automation_id>auto_1</automation_id><decision>DONT_NOTIFY</decision><message>skip</message></heartbeat>"), null);
    assert.equal(codexHeartbeatDisplayText("<heartbeat><automation_id>auto_1</automation_id><decision>NOTIFY</decision><message>Disk 95%</message></heartbeat>"), "Disk 95%");
    assert.equal(codexHeartbeatDisplayText("<automation_id>auto_1</automation_id><decision>DONT_NOTIFY</decision>\nExtra note"), "Extra note");
    assert.equal(codexHeartbeatDisplayText("<heartbeat><decision>DONT_NOTIFY</decision></heartbeat>"), undefined);

    const hbDrop = translateJournalItem(
      makeItem("hb1", 1, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "<heartbeat><automation_id>a1</automation_id><decision>DONT_NOTIFY</decision></heartbeat>" }] }),
      "s1", "seg_1", new Map(),
    );
    assert.equal(hbDrop.events.length, 0);

    const hbShow = translateJournalItem(
      makeItem("hb2", 2, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "<heartbeat><automation_id>a2</automation_id><decision>NOTIFY</decision><message>Alert!</message></heartbeat>" }] }),
      "s1", "seg_1", new Map(),
    );
    assert.equal(hbShow.events[0]?.payload.text, "Alert!");

    // Legacy Antigravity echo IS stripped; non-legacy Codex coding discussion IS preserved!
    const echo = translateJournalItem(
      makeItem("legacy:antigravity:sess:step:3", 3, {
        kind: "message",
        role: "assistant",
        blocks: [{ type: "text", text: "<USER_REQUEST>──── From: A ────</USER_REQUEST><ADDITIONAL_METADATA>meta</ADDITIONAL_METADATA>\nNO_REPLY" }],
      }),
      "s1", "seg_1", new Map(),
    );
    assert.equal(echo.events.length, 0);

    const codexDiscuss = translateJournalItem(
      makeItem("codex:msg:1", 3, {
        kind: "message",
        role: "assistant",
        blocks: [{ type: "text", text: "The parser handles <USER_REQUEST> tags carefully." }],
      }),
      "s1", "seg_1", new Map(),
    );
    assert.equal(codexDiscuss.events[0]?.payload.text, "The parser handles <USER_REQUEST> tags carefully.");

    // Human message "[Orca: check this]" in a bot thread MUST be 100% preserved!
    const humanBracket = translateJournalItem(
      makeItem("u_bot_human", 4, { kind: "message", role: "user", blocks: [{ type: "text", text: "[Orca: check this]" }] }),
      "s_bot", "seg_1", new Map(), { isBotThread: true },
    );
    assert.equal(humanBracket.events.length, 1);
    assert.equal(humanBracket.events[0]?.kind, "user_message");
    assert.equal(humanBracket.events[0]?.payload.text, "[Orca: check this]");

    const ctxText = "[Orca: your items in Needs you\n<<<\nitem-1\n>>>\nend note]\n[Your MEMORY.md changed]\nActual human prompt";
    assert.equal(stripAntigravityOrcaContextPrefix(ctxText), "Actual human prompt");
    const legacyUser = translateJournalItem(
      makeItem("legacy:antigravity:sess:step:1", 4, { kind: "message", role: "user", blocks: [{ type: "text", text: ctxText }] }),
      "s1", "seg_1", new Map(),
    );
    assert.equal(legacyUser.events[0]?.kind, "user_message");
    assert.equal(legacyUser.events[0]?.payload.text, "Actual human prompt");
  });

  it("Group 6: applies real structured-agent-session paneKey and orca_session_id address verdicts", async () => {
    const catalog = new OrcaCatalogCache();
    await catalog.refreshLightweight({
      async call(method: string) {
        if (method === "worktree.ps") {
          return {
            worktrees: [
              {
                worktreeId: "wt_1",
                path: "/srv/repo",
                displayName: "Main",
                agents: [
                  { paneKey: "structured-agent-session-s_hidden:abcdef01", activity: { listed: false } },
                  { address: "orca_session_id:s_folded_idle", activity: { listed: true, foldedChild: true, title: "Done Worker" } },
                  { paneKey: "structured-agent-session-s_folded_run:12345678", activity: { listed: true, foldedChild: true, title: "Active Worker" } },
                  { paneKey: "agent-session:s_folded_wait", activity: { listed: true, foldedChild: true, title: "Needs You Worker" } },
                ],
              },
              { worktreeId: "wt_bot", path: "/srv/bot", displayName: "Helper Bot", botHome: true },
            ],
          };
        }
        if (method === "session.tabs.listAll") {
          return {
            snapshots: [
              {
                worktree: "id:wt_1",
                activeTabId: "agent-session:s_main",
                tabs: [
                  { id: "agent-session:s_main", type: "agent-session", sessionId: "s_main", title: "Main Chat", agent: "codex" },
                  { id: "agent-session:s_hidden", type: "agent-session", sessionId: "s_hidden", title: "Hidden", agent: "codex" },
                  { id: "agent-session:s_folded_idle", type: "agent-session", sessionId: "s_folded_idle", title: "Idle W", agent: "codex" },
                  { id: "agent-session:s_folded_run", type: "agent-session", sessionId: "s_folded_run", title: "Run W", agent: "codex" },
                  { id: "agent-session:s_folded_wait", type: "agent-session", sessionId: "s_folded_wait", title: "Wait W", agent: "codex" },
                ],
              },
              {
                worktree: "id:wt_bot",
                activeTabId: "agent-session:s_bot",
                tabs: [{ id: "agent-session:s_bot", type: "agent-session", sessionId: "s_bot", title: "Bot Home", agent: "codex" }],
              },
            ],
          };
        }
        return {};
      },
    } as never);

    catalog.applyStatusEvent({ sessionId: "s_folded_run", status: "working" });
    catalog.applyStatusEvent({ sessionId: "s_folded_wait", status: "attention", awaitsApproval: true });

    const threads = catalog.listVisibleThreads(true);
    const ids = threads.map((t) => t.threadId);
    assert.equal(ids.includes("s_hidden"), false);
    assert.equal(ids.includes("s_folded_idle"), false);
    assert.equal(ids.includes("s_folded_run"), true);
    assert.equal(ids.includes("s_folded_wait"), true);
    assert.equal(threads.find((t) => t.threadId === "s_folded_run")?.title, "Active Worker");
    assert.equal(threads.find((t) => t.threadId === "s_bot")?.workspaceCategory, "assistant");
    assert.equal(catalog.isAssistantThread("s_bot"), true);
    assert.equal(catalog.isAssistantThread("s_main"), false);
  });

  it("Group 7: cleans orchestration prompt titles (incl. truncated preamble) and strips leading slash on Windows diff paths", () => {
    assert.equal(
      extractLatestPromptTitle(`You are working inside Orca.\n${"=".repeat(32)}\n=== TASK ===\nImplement parser\nMore`),
      "Implement parser",
    );
    assert.equal(cleanOrcaPromptTitle("You are working inside Orca, a multi-agent IDE. truncated before marker"), undefined);
    assert.equal(
      cleanOrcaPromptTitle("──── From: A (a) (status) ────\nSubject: Re: Re: Build fixed\nBody\n" + "─".repeat(60)),
      "Re: Build fixed",
    );
    assert.equal(cleanOrcaPromptTitle("[Orca: note]\nNO_REPLY"), undefined);

    const parsed = parseUnifiedPatchToDiffContents("--- a//C:/repo/src/app.ts\n+++ b//C:/repo/src/app.ts\n@@ -1 +1 @@\n-a\n+b\n");
    assert.equal(parsed[0]?.path, "C:/repo/src/app.ts");
    const edited = convertEditPatchHunksToDiffContents({ path: "/C:/repo/src/file.ts", hunks: [{ oldLines: ["a"], newLines: ["b"] }] });
    assert.equal(edited[0]?.path, "C:/repo/src/file.ts");
  });

  it("Audit b07e31a regressions: P0-1 buffer flush/discard/mid-turn, P0-2 no duplication, P1-2 history hops, P1-3 toConversation", async () => {
    const deps = makeStreamDeps(true);
    const nonHumanOpener = makeItem("u_nh", 1, { kind: "message", role: "user", origin: "automation-run", blocks: [{ type: "text", text: "check" }] });

    // P0-1 (a): live "NO" + turn(completed) flushes "NO"
    const sA = makeThreadState("s_flush_short");
    handleJournalStreamEvent(sA, { batch: { cursor: { epoch: "ep", sequence: 1 }, items: [nonHumanOpener] } }, deps);
    handleJournalStreamEvent(sA, { batch: { cursor: { epoch: "ep", sequence: 2 }, items: [makeItem("a_s", 2, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO" }] })] } }, deps);
    assert.equal(sA.timeline.events.filter((e) => e.kind === "message_chunk").length, 0);
    handleJournalStreamEvent(sA, { batch: { cursor: { epoch: "ep", sequence: 3 }, items: [makeItem("t_s", 3, { kind: "turn", state: "completed" })] } }, deps);
    assert.deepEqual(sA.timeline.events.filter((e) => e.kind === "message_chunk").map((e) => e.payload.text), ["NO"]);

    // P0-1 (b): live "NO" -> "NO_REPLY" + turn(completed) emits 0 chunks
    const sB = makeThreadState("s_drop_clean");
    handleJournalStreamEvent(sB, { batch: { cursor: { epoch: "ep", sequence: 1 }, items: [nonHumanOpener] } }, deps);
    handleJournalStreamEvent(sB, { batch: { cursor: { epoch: "ep", sequence: 2 }, items: [makeItem("a_b", 2, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO" }] })] } }, deps);
    handleJournalStreamEvent(sB, { batch: { cursor: { epoch: "ep", sequence: 3 }, items: [makeItem("a_b", 3, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO_REPLY" }] })] } }, deps);
    handleJournalStreamEvent(sB, { batch: { cursor: { epoch: "ep", sequence: 4 }, items: [makeItem("t_b", 4, { kind: "turn", state: "completed" })] } }, deps);
    assert.equal(sB.timeline.events.filter((e) => e.kind === "message_chunk").length, 0);

    // P0-1 (c): live "NO" -> "NO_REPLY" -> "NO_REPLY\nReal alert!" emits exact "Real alert!"
    const sC = makeThreadState("s_no_stale");
    handleJournalStreamEvent(sC, { batch: { cursor: { epoch: "ep", sequence: 1 }, items: [nonHumanOpener] } }, deps);
    handleJournalStreamEvent(sC, { batch: { cursor: { epoch: "ep", sequence: 2 }, items: [makeItem("a_c", 2, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO" }] })] } }, deps);
    handleJournalStreamEvent(sC, { batch: { cursor: { epoch: "ep", sequence: 3 }, items: [makeItem("a_c", 3, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO_REPLY" }] })] } }, deps);
    handleJournalStreamEvent(sC, { batch: { cursor: { epoch: "ep", sequence: 4 }, items: [makeItem("a_c", 4, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO_REPLY\nReal alert!" }] })] } }, deps);
    assert.equal(sC.timeline.events.filter((e) => e.kind === "message_chunk").map((e) => String(e.payload.text)).join(""), "Real alert!");

    // P0-1 (d): snapshot ending in an open non-human turn still buffers live "NO" -> "NO_REPLY"
    const sD = makeThreadState("s_mid_turn");
    handleJournalStreamEvent(sD, { type: "snapshot", page: { epoch: "ep", items: [nonHumanOpener] } }, deps);
    handleJournalStreamEvent(sD, { batch: { cursor: { epoch: "ep", sequence: 2 }, items: [makeItem("a_d", 2, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO" }] })] } }, deps);
    assert.equal(sD.timeline.events.filter((e) => e.kind === "message_chunk").length, 0);
    handleJournalStreamEvent(sD, { batch: { cursor: { epoch: "ep", sequence: 3 }, items: [makeItem("a_d", 3, { kind: "message", role: "assistant", completedAt: 1003, blocks: [{ type: "text", text: "NO_REPLY" }] })] } }, deps);
    assert.equal(sD.timeline.events.filter((e) => e.kind === "message_chunk").length, 0);

    // P0-2: "Summary ready." -> "Summary ready.\nNO_REPLY" emits single "Summary ready." (NO duplication!)
    const sDup = makeThreadState("s_no_dup");
    handleJournalStreamEvent(sDup, { batch: { cursor: { epoch: "ep", sequence: 1 }, items: [makeItem("a_dup", 1, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Summary ready." }] })] } }, deps);
    handleJournalStreamEvent(sDup, { batch: { cursor: { epoch: "ep", sequence: 2 }, items: [makeItem("a_dup", 2, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Summary ready.\nNO_REPLY" }] })] } }, deps);
    assert.equal(sDup.timeline.events.filter((e) => e.kind === "message_chunk").map((e) => String(e.payload.text)).join(""), "Summary ready.");

    // P2-2: removedItemIds clears display:<id> and quietStreamBuffer
    handleJournalStreamEvent(sDup, { batch: { cursor: { epoch: "ep", sequence: 3 }, removedItemIds: ["a_dup"], items: [] } }, deps);
    assert.equal(sDup.previousTextByItemId.has("display:a_dup"), false);

    // P1-2: 6 consecutive all-quiet older pages keep hasOlder: true so older human messages aren't stranded
    const sHist = makeThreadState("s_hist_quiet");
    sHist.timeline.reset(undefined, 1_000_000);
    sHist.timeline.append({ threadId: "s_hist_quiet", segmentId: "seg_1", kind: "user_message", payload: { text: "tail" } });
    sHist.hasOlder = true;
    sHist.oldestCursor = { epoch: "ep_h", sequence: 100 };
    let seqCursor = 100;
    const histTransport = {
      async call() {
        seqCursor -= 10;
        return {
          ok: true,
          page: {
            epoch: "ep_h",
            hasOlder: true,
            window: { oldest: { epoch: "ep_h", sequence: seqCursor } },
            items: [
              makeItem(`q_u_${seqCursor}`, seqCursor, { kind: "message", role: "user", origin: "automation-run", blocks: [{ type: "text", text: "bg" }] }),
              makeItem(`q_a_${seqCursor}`, seqCursor + 1, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO_REPLY" }] }),
              makeItem(`q_t_${seqCursor}`, seqCursor + 2, { kind: "turn", state: "completed" }),
            ],
          },
        };
      },
    } as never;
    const hPage = await fetchOrcaThreadHistoryPage({
      state: sHist,
      historyCursor: "1000001",
      syncEpoch: sHist.timeline.syncEpoch,
      transport: histTransport,
      isBotThread: true,
    });
    assert.equal(hPage.events.length, 0);
    assert.equal(hPage.hasOlder, true);
    assert.equal(hPage.nextCursor, "1000001");

    // P1-3: toConversation: true opener in Bot thread survives NO_REPLY reply
    const convItems: OrcaJournalRenderItem[] = [
      makeItem("u_conv", 1, {
        kind: "message",
        role: "user",
        from: {
          kind: "agent",
          senders: [{ name: "Helper", toConversation: true }],
          orchestration: { message: "mail-notice", messages: [{ messageId: "m_c", from: "helper" }] },
        },
        blocks: [{ type: "text", text: "Visible bot update" }],
      }),
      makeItem("a_conv_q", 2, { kind: "message", role: "assistant", blocks: [{ type: "text", text: "NO_REPLY" }] }),
      makeItem("t_conv", 3, { kind: "turn", state: "completed" }),
    ];
    const convKept = filterQuietOrcaJournalItems(convItems, { isBotThread: true });
    assert.deepEqual(convKept.map((i) => i.itemId), ["u_conv"]);
  });
});
