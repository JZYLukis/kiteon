import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { BridgePermissionMediator, BridgeThreadTimeline } from "@kiteon/bridge-sdk";
import { computeOrcaPayloadFingerprint } from "../src/orca-mutation.js";
import { OrcaCatalogCache } from "../src/orca-catalog.js";
import {
  applyQueueContainerUpdate,
  buildOrcaCapabilitiesSnapshot,
  buildQueuedMessageDeleteEnvelope,
  buildQueuedMessageMoveEnvelope,
  buildQueuedMessageSendEnvelope,
  buildQueuedMessagesResumeEnvelope,
  buildQueuedMessageUpdateEnvelope,
  computeExpectedBodyFingerprint,
  createOrcaThreadQueueState,
  executeOrcaQueueAction,
  executeSkipAsyncQuestion,
  mapSendPromptDeliveryToOrca,
  projectAsyncQuestionFromStatus,
} from "../src/orca-queue.js";
import {
  BridgedOrcaThread,
  handleJournalStreamEvent,
  syncThreadStatusDerivedState,
} from "../src/orca-stream.js";
import { OrcaTextAppendReader } from "../src/orca-translator.js";

describe("Orca Phase 2B serverQueue, steering, and async questions", () => {
  it("computes exact H1 payloadFingerprints for all 5 queue mutations", () => {
    const sid = "sess_h1";

    const sendEnv = buildQueuedMessageSendEnvelope(sid, "msg_1");
    assert.equal(
      sendEnv.payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessageSend", sid, { messageId: "msg_1" }),
    );

    const delEnv = buildQueuedMessageDeleteEnvelope(sid, "msg_2");
    assert.equal(
      delEnv.payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessageDelete", sid, { messageId: "msg_2" }),
    );

    const rawBody = {
      blocks: [{ type: "text", text: "Hello" }],
      from: "sender_meta_should_be_stripped",
      typedBy: "user",
    };
    const expectedBodyFp = computeExpectedBodyFingerprint(sid, rawBody);
    assert.equal(
      expectedBodyFp,
      computeOrcaPayloadFingerprint("agentSession.send", sid, {
        body: { blocks: [{ type: "text", text: "Hello" }] },
      }),
    );

    const updateEnv = buildQueuedMessageUpdateEnvelope(sid, {
      messageId: "msg_3",
      expectedBodyFingerprint: expectedBodyFp,
      text: "  Updated verbatim  ",
      images: [{ id: "img_1" }],
      skills: ["skill_a"],
    });
    assert.equal(
      updateEnv.payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessageUpdate", sid, {
        messageId: "msg_3",
        expectedBodyFingerprint: expectedBodyFp,
        text: "  Updated verbatim  ",
        images: [{ id: "img_1" }],
        skills: ["skill_a"],
      }),
    );

    const moveEndEnv = buildQueuedMessageMoveEnvelope(sid, {
      messageId: "msg_4",
      beforeMessageId: null,
    });
    assert.equal(
      moveEndEnv.payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessageMove", sid, {
        messageId: "msg_4",
        beforeMessageId: null,
      }),
    );

    const moveAfterEnv = buildQueuedMessageMoveEnvelope(sid, {
      messageId: "msg_4",
      afterMessageId: "msg_1",
    });
    assert.equal(
      moveAfterEnv.payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessageMove", sid, {
        messageId: "msg_4",
        afterMessageId: "msg_1",
      }),
    );

    const resumeEnv = buildQueuedMessagesResumeEnvelope(sid);
    assert.equal(
      resumeEnv.payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessagesResume", sid, {}),
    );
  });

  it("maps send_prompt delivery strictly to queue-if-active or omitted", () => {
    assert.equal(mapSendPromptDeliveryToOrca("queue"), "queue-if-active");
    assert.equal(mapSendPromptDeliveryToOrca("steer"), undefined);
    assert.equal(mapSendPromptDeliveryToOrca("auto"), undefined);
    assert.equal(mapSendPromptDeliveryToOrca(undefined), undefined);
  });

  it("executes queue actions without duplicate sessionId and refuses edit when raw card missing", async () => {
    const q = createOrcaThreadQueueState();
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const callRpc = async <T = unknown>(method: string, params: Record<string, unknown>) => {
      calls.push({ method, params });
      return {} as T;
    };
    const deps = {
      callRpc,
      isRunning: () => true,
      getSteeringMode: () => "inject" as const,
    };

    // Hydrate a real raw card so edit can compute real expectedBodyFingerprint
    const cardBody = { blocks: [{ type: "text", text: "First draft" }], origin: "mobile" };
    applyQueueContainerUpdate(
      q,
      {
        queuedMessages: [{ messageId: "m1", body: cardBody, images: [{ ref: "i1" }] }],
        queuePause: { reason: "stopped" },
        nextQueuedMessageId: "m1",
      },
      { isRunning: true, steeringMode: "inject" },
    );

    // Edit missing card must fail loudly (never fabricate fingerprint)
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "edit", messageId: "missing", text: "x" }, deps),
      (err: { code?: string }) => err.code === "QUEUE_ITEM_NOT_FOUND",
    );

    await executeOrcaQueueAction("s1", q, { action: "send_now", messageId: "m1" }, deps);
    await executeOrcaQueueAction("s1", q, { action: "delete", messageId: "m1" }, deps);
    await executeOrcaQueueAction("s1", q, { action: "edit", messageId: "m1", text: "  Second  " }, deps);
    await executeOrcaQueueAction("s1", q, { action: "move", messageId: "m1", beforeMessageId: null }, deps);
    await executeOrcaQueueAction("s1", q, { action: "resume" }, deps);

    assert.equal(calls.length, 5);
    for (const c of calls) {
      assert.equal("sessionId" in c.params, false, `${c.method} must not duplicate params.sessionId`);
      assert.ok(c.params.envelope, `${c.method} must attach params.envelope`);
    }
    const editCall = calls[2]!;
    assert.equal(editCall.method, "agentSession.queuedMessageUpdate");
    assert.equal(editCall.params.text, "  Second  ");
    assert.equal(
      editCall.params.expectedBodyFingerprint,
      computeExpectedBodyFingerprint("s1", cardBody),
    );
    assert.deepEqual(editCall.params.images, [{ ref: "i1" }]);
    const moveCall = calls[3]!;
    assert.equal(moveCall.params.beforeMessageId, null);
    assert.equal("afterMessageId" in moveCall.params, false);
  });

  it("handles omitted-means-unchanged vs []/null cleared and steering hints", () => {
    const q = createOrcaThreadQueueState();
    const first = applyQueueContainerUpdate(
      q,
      {
        queuedMessages: [{ messageId: "m1", body: { blocks: [{ type: "text", text: "hello" }] } }],
        queuePause: { reason: "failed" },
        nextQueuedMessageId: "m1",
      },
      { isRunning: true, steeringMode: "inject" },
    );
    assert.equal(first.changed, true);
    assert.equal(first.snapshot?.items.length, 1);
    assert.equal(first.snapshot?.items[0]?.sendActionHint, "steer");
    assert.equal(first.snapshot?.pausedReason, "failed");
    assert.equal(first.snapshot?.nextMessageId, "m1");

    // Omission keeps state intact
    const omitted = applyQueueContainerUpdate(q, {}, { isRunning: true, steeringMode: "queue" });
    assert.equal(omitted.changed, false);
    assert.equal(q.lastSnapshot?.items.length, 1);
    assert.equal(q.lastSnapshot?.pausedReason, "failed");

    // Empty array + nulls clear explicitly
    const cleared = applyQueueContainerUpdate(
      q,
      { queuedMessages: [], queuePause: null, nextQueuedMessageId: null },
      { isRunning: false, steeringMode: "queue" },
    );
    assert.equal(cleared.changed, true);
    assert.deepEqual(cleared.snapshot?.items, []);
    assert.equal(cleared.snapshot?.pausedReason, null);
    assert.equal(cleared.snapshot?.nextMessageId, null);

    // Hint switches cleanly between steer / interrupt / send
    const interruptSnap = applyQueueContainerUpdate(
      q,
      { queuedMessages: [{ messageId: "m2", body: { blocks: [{ type: "text", text: "two" }] } }] },
      { isRunning: true, steeringMode: "queue" },
    );
    assert.equal(interruptSnap.snapshot?.items[0]?.sendActionHint, "interrupt");

    const idleSnap = applyQueueContainerUpdate(
      q,
      { queuedMessages: [{ messageId: "m2", body: { blocks: [{ type: "text", text: "two" }] } }] },
      { isRunning: false, steeringMode: "inject" },
    );
    assert.equal(idleSnap.snapshot?.items[0]?.sendActionHint, "send");
  });

  it("isolates non-blocking awaitsQuestion from waiting_permission and skips without envelope", async () => {
    const catalog = new OrcaCatalogCache();
    catalog.tabsByWorktree.set("wt1", [{ tabId: "s1", sessionId: "s1", kind: "agent-session" }]);
    catalog.applyStatusEvent({
      session: {
        sessionId: "s1",
        status: "working",
        awaitsAnswer: true,
        awaitsQuestion: { itemId: "aq_1", text: "Prefer tabs or spaces?" },
      },
    });
    const threads = catalog.listVisibleThreads(true);
    assert.equal(threads[0]?.status, "running", "non-blocking awaitsQuestion MUST NOT become waiting_permission");

    const projected = projectAsyncQuestionFromStatus(catalog.statusBySessionId.get("s1"));
    assert.deepEqual(projected, {
      itemId: "aq_1",
      text: "Prefer tabs or spaces?",
      nonBlocking: true,
    });

    // Skipped-through hides the notice
    catalog.applyStatusEvent({
      session: {
        sessionId: "s1",
        status: "working",
        awaitsAnswer: true,
        awaitsQuestion: { itemId: "aq_1", text: "Prefer tabs or spaces?" },
        asyncQuestionsSkippedThrough: "aq_1",
      },
    });
    assert.equal(projectAsyncQuestionFromStatus(catalog.statusBySessionId.get("s1")), null);

    // Stream emits async_question_updated and skip sends no envelope
    const pushed: Array<{ type: string; event?: { kind: string; payload: Record<string, unknown> } }> = [];
    const state: BridgedOrcaThread = {
      threadId: "s1",
      timeline: new BridgeThreadTimeline({ syncEpochPrefix: "orca" }),
      subscribers: new Set([{ clientId: "c1", send: (m) => pushed.push(m as never) }]),
      attachGeneration: 0,
      desyncResubscribeAttempts: 0,
      textAppendReader: new OrcaTextAppendReader(),
      toolOutputAppendEnabled: false,
      previousTextByItemId: new Map(),
      pendingPermissions: new Map(),
      activePermissionRequestIdByItemId: new Map(),
      resolvedPermissionRequestIdByItemId: new Map(),
      pendingDesyncReset: false,
      config: { configOptions: [], availableCommands: [] },
      queueState: createOrcaThreadQueueState(),
      asyncQuestion: null,
    };

    syncThreadStatusDerivedState(
      state,
      {
        sessionId: "s1",
        status: "working",
        awaitsAnswer: true,
        awaitsQuestion: { itemId: "aq_2", text: "Continue?" },
      },
      { isRunning: true, steeringMode: "inject" },
    );
    assert.equal(state.pendingPermissions.size, 0);
    assert.equal(state.asyncQuestion?.itemId, "aq_2");
    assert.equal(pushed.at(-1)?.event?.kind, "async_question_updated");

    const skipCalls: Array<{ method: string; params: Record<string, unknown> }> = [];
    await executeSkipAsyncQuestion(
      "s1",
      "aq_2",
      async <T = unknown>(m: string, p: Record<string, unknown>) => {
        skipCalls.push({ method: m, params: p });
        return {} as T;
      },
      () => {
        state.asyncQuestion = null;
      },
    );
    assert.deepEqual(skipCalls, [
      { method: "agentSession.skipAsyncQuestions", params: { sessionId: "s1", itemId: "aq_2" } },
    ]);
    assert.equal("envelope" in skipCalls[0]!.params, false);
    assert.equal(state.asyncQuestion, null);

    // Journal batch emits server_queue_updated
    handleJournalStreamEvent(
      state,
      {
        batch: {
          cursor: { epoch: "ep_1", sequence: 1 },
          queuedMessages: [{ messageId: "qm1", body: { blocks: [{ type: "text", text: "later" }] } }],
          items: [],
        },
      },
      {
        permissionMediator: new BridgePermissionMediator(),
        buildThreadSummary: () => ({
          threadId: "s1", title: "S1", cwd: "", activeSegmentId: "seg_1", activeEngineId: "codex",
          status: "running", latestSeq: 0, createdAt: 1, updatedAt: 1,
        }),
        buildSegments: () => [],
        isThreadRunning: () => true,
        getSteeringMode: () => "inject",
        requestResubscribe: () => {},
      },
    );
    assert.equal(pushed.some((p) => p.event?.kind === "server_queue_updated"), true);
  });

  it("reports extensions honestly based on host capabilities and offline state", () => {
    const withQueue = buildOrcaCapabilitiesSnapshot({
      displayName: "Orca",
      protocolSummary: "E2EE v2",
      unpaired: false,
      authFailed: false,
      disconnectedAt: null,
      hardOfflineMs: 15_000,
      hostCapabilities: ["agent-session.queued-messages.v2"],
      hasAnySteering: true,
    });
    assert.deepEqual(withQueue.extensions, {
      workspaceDiff: true,
      resolvedByDevice: true,
      serverQueue: true,
      turnSteering: true,
      asyncQuestions: true,
    });

    const withoutQueue = buildOrcaCapabilitiesSnapshot({
      displayName: "Orca",
      protocolSummary: "E2EE v2",
      unpaired: false,
      authFailed: false,
      disconnectedAt: null,
      hardOfflineMs: 15_000,
      hostCapabilities: ["pairing.device-key.v1"],
      hasAnySteering: false,
    });
    assert.equal(withoutQueue.extensions?.serverQueue, undefined);
    assert.equal(withoutQueue.extensions?.turnSteering, undefined);
    assert.equal(withoutQueue.extensions?.asyncQuestions, true);

    const offline = buildOrcaCapabilitiesSnapshot({
      displayName: "Orca",
      protocolSummary: "E2EE v2",
      unpaired: false,
      authFailed: true,
      disconnectedAt: Date.now() - 20_000,
      hardOfflineMs: 15_000,
      hostCapabilities: ["agent-session.queued-messages.v2"],
      hasAnySteering: true,
    });
    assert.equal(offline.extensions, undefined);
  });
});
