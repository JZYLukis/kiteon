import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { BridgePermissionMediator, BridgeThreadTimeline } from "@kiteon/bridge-sdk";
import { computeOrcaPayloadFingerprint, OrcaOperationTracker } from "../src/orca-mutation.js";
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
  mergeQueueFieldsFromSources,
  projectAsyncQuestionFromStatus,
  resetOrcaThreadQueueState,
} from "../src/orca-queue.js";
import {
  BridgedOrcaThread,
  handleJournalStreamEvent,
  syncThreadStatusDerivedState,
} from "../src/orca-stream.js";
import { OrcaTextAppendReader } from "../src/orca-translator.js";

function makeThreadState(pushed: unknown[]): BridgedOrcaThread {
  return {
    threadId: "s1",
    timeline: new BridgeThreadTimeline({ syncEpochPrefix: "orca" }),
    subscribers: new Set([{ clientId: "c1", send: (m) => pushed.push(m) }]),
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
}

function makeStreamDeps(steeringFn: () => "inject" | "queue" | undefined = () => "inject") {
  return {
    permissionMediator: new BridgePermissionMediator(),
    buildThreadSummary: () => ({
      threadId: "s1", title: "S1", cwd: "", activeSegmentId: "seg_1", activeEngineId: "codex",
      status: "running" as const, latestSeq: 0, createdAt: 1, updatedAt: 1,
    }),
    buildSegments: () => [],
    isThreadRunning: () => true,
    getSteeringMode: steeringFn,
    requestResubscribe: () => {},
  };
}

describe("Orca Phase 2B serverQueue, steering, and async questions", () => {
  it("computes exact H1 payloadFingerprints for all 5 queue mutations", () => {
    const sid = "sess_h1";

    assert.equal(
      buildQueuedMessageSendEnvelope(sid, "msg_1").payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessageSend", sid, { messageId: "msg_1" }),
    );
    assert.equal(
      buildQueuedMessageDeleteEnvelope(sid, "msg_2").payloadFingerprint,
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

    assert.equal(
      buildQueuedMessageUpdateEnvelope(sid, {
        messageId: "msg_3",
        expectedBodyFingerprint: expectedBodyFp,
        text: "  Updated verbatim  ",
        skills: [{ name: "s", path: "/s" }],
      }).payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessageUpdate", sid, {
        messageId: "msg_3",
        expectedBodyFingerprint: expectedBodyFp,
        text: "  Updated verbatim  ",
        skills: [{ name: "s", path: "/s" }],
      }),
    );

    assert.equal(
      buildQueuedMessageMoveEnvelope(sid, { messageId: "msg_4", beforeMessageId: null }).payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessageMove", sid, { messageId: "msg_4", beforeMessageId: null }),
    );
    assert.equal(
      buildQueuedMessageMoveEnvelope(sid, { messageId: "msg_4", afterMessageId: "msg_1" }).payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessageMove", sid, { messageId: "msg_4", afterMessageId: "msg_1" }),
    );
    assert.equal(
      buildQueuedMessagesResumeEnvelope(sid).payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.queuedMessagesResume", sid, {}),
    );
  });

  it("maps send_prompt delivery strictly and caches delivery for unknown replay", () => {
    assert.equal(mapSendPromptDeliveryToOrca("queue"), "queue-if-active");
    assert.equal(mapSendPromptDeliveryToOrca("steer"), undefined);
    assert.equal(mapSendPromptDeliveryToOrca("auto"), undefined);
    assert.equal(mapSendPromptDeliveryToOrca(undefined), undefined);

    const tracker = new OrcaOperationTracker();
    const op1 = tracker.getOrCreateOperationId("cid_1", "s1");
    tracker.cacheBody("cid_1", "s1", { blocks: [{ type: "text", text: "hi" }] }, "queue-if-active");
    tracker.markStatus("cid_1", "unknown", "s1");
    const replay = tracker.getOrCreateOperationId("cid_1", "s1");
    assert.equal(replay.operationId, op1.operationId);
    assert.equal(replay.replayedUnknown, true);
    assert.equal(replay.cachedDelivery, "queue-if-active");
    tracker.markStatus("cid_1", "committed", "s1");
    const after = tracker.getOrCreateOperationId("cid_1", "s1");
    assert.equal(after.cachedDelivery, undefined);
  });

  it("handles real boundedFrames top-level queue fields over page/batch (P0-1)", () => {
    const merged = mergeQueueFieldsFromSources(
      { queuedMessages: [{ messageId: "top" }], queuePause: null },
      { queuedMessages: [{ messageId: "page" }], nextQueuedMessageId: "page_next" },
      { queuedMessages: [{ messageId: "batch" }], queuePause: { reason: "failed" }, nextQueuedMessageId: "batch_next" },
    );
    assert.deepEqual(merged, {
      queuedMessages: [{ messageId: "top" }],
      queuePause: null,
      nextQueuedMessageId: "page_next",
    });

    const pushed: Array<{ type: string; serverQueue?: { items: Array<{ messageId: string }> }; event?: { kind: string; payload: { items?: Array<{ messageId: string }> } } }> = [];
    const state = makeThreadState(pushed);
    const deps = makeStreamDeps();

    // Real Orca boundedFrames sequence: snapshot (no queue) -> side-frame batch with top-level queue fields
    handleJournalStreamEvent(state, {
      type: "snapshot",
      page: { epoch: "ep_1", cursor: { epoch: "ep_1", sequence: 1 }, items: [] },
    }, deps);
    assert.equal(state.queueState.lastSnapshot, undefined);

    handleJournalStreamEvent(state, {
      type: "batch",
      sessionId: "s1",
      batch: { cursor: { epoch: "ep_1", sequence: 2 }, items: [], removedItemIds: [], submissions: [] },
      queuedMessages: [{ messageId: "qm_real", body: { blocks: [{ type: "text", text: "Queued via side-frame" }, { type: "image-ref", id: "img_1" }] } }],
      queuePause: { reason: "stopped" },
      nextQueuedMessageId: "qm_real",
    }, deps);
    const ev = pushed.find((p) => p.event?.kind === "server_queue_updated");
    assert.ok(ev);
    const snapAfterSide = state.queueState.lastSnapshot as
      | { items: Array<{ messageId: string; attachmentCount?: number; editable?: boolean }> }
      | undefined;
    assert.equal(snapAfterSide?.items[0]?.messageId, "qm_real");
    assert.equal(snapAfterSide?.items[0]?.attachmentCount, 1);
    assert.equal(snapAfterSide?.items[0]?.editable, true);

    // Non-reset snapshot fullReset (pendingDesyncReset) must reset stale queue before applying new top-level queue
    state.pendingDesyncReset = true;
    handleJournalStreamEvent(state, {
      type: "snapshot",
      page: { epoch: "ep_2", cursor: { epoch: "ep_2", sequence: 1 }, items: [] },
    }, deps);
    assert.equal(state.queueState.lastSnapshot, undefined);
  });

  it("enforces AgentSessionMutationResult refusals/conflicts, editable rules, and capability-gated strict skills (P1-1, P1-4, P2-3)", async () => {
    const q = createOrcaThreadQueueState();
    let nextResult: unknown = { ok: true, value: { status: "updated" } };
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const callRpc = async <T = unknown>(method: string, params: Record<string, unknown>) => {
      calls.push({ method, params });
      return nextResult as T;
    };

    const textCardBody = {
      blocks: [
        { type: "text", text: "First draft" },
        { type: "image-ref", imageId: "img_1" },
      ],
      skills: [{ name: "test-skill", path: "/skills/test", extraDropped: true }],
      origin: "mobile",
    };
    const snap = applyQueueContainerUpdate(
      q,
      {
        queuedMessages: [
          { messageId: "m1", body: textCardBody },
          { messageId: "m_cmd", body: { command: "compact", blocks: [{ type: "text", text: "/compact" }] } },
          { messageId: "m_auto", body: { origin: "automation-run", blocks: [{ type: "text", text: "auto" }] } },
          { messageId: "m_custom", body: { blocks: [{ type: "file-card", path: "a" }] } },
        ],
      },
      { isRunning: true, steeringMode: "inject" },
    );
    assert.equal(snap.snapshot?.items[0]?.attachmentCount, 1);
    assert.equal(snap.snapshot?.items[0]?.editable, true);
    assert.equal(snap.snapshot?.items[1]?.editable, false);
    assert.equal(snap.snapshot?.items[2]?.editable, false);
    assert.equal(snap.snapshot?.items[3]?.editable, false);

    const depsNoSkills = {
      callRpc,
      isRunning: () => true,
      getSteeringMode: () => "inject" as const,
      hostCapabilities: ["agent-session.queued-messages.v2"],
    };

    // Missing card fails without "unavailable" word (P1-2)
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "edit", messageId: "missing", text: "x" }, depsNoSkills),
      (err: { code?: string; message: string }) =>
        err.code === "QUEUE_ITEM_NOT_FOUND" && !/unavailable/i.test(err.message),
    );
    // Non-editable command card rejected locally
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "edit", messageId: "m_cmd", text: "x" }, depsNoSkills),
      (err: { code?: string }) => err.code === "QUEUE_NOT_EDITABLE",
    );
    // Double move anchor rejected internally
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "move", messageId: "m1", beforeMessageId: "m_cmd", afterMessageId: "m_auto" }, depsNoSkills),
      (err: { code?: string }) => err.code === "INVALID_REQUEST",
    );

    // Without skills-edit capability, edit omits BOTH images and skills
    await executeOrcaQueueAction("s1", q, { action: "edit", messageId: "m1", text: "  Second  " }, depsNoSkills);
    assert.equal("images" in calls.at(-1)!.params, false);
    assert.equal("skills" in calls.at(-1)!.params, false);
    assert.equal(calls.at(-1)!.params.expectedBodyFingerprint, computeExpectedBodyFingerprint("s1", textCardBody));

    // With skills-edit capability, skills are stripped to strict { name, path }
    await executeOrcaQueueAction("s1", q, { action: "edit", messageId: "m1", text: "Third" }, {
      ...depsNoSkills,
      hostCapabilities: ["agent-session.queued-messages.v2", "agent-session.queued-message-skills-edit.v1"],
    });
    assert.deepEqual(calls.at(-1)!.params.skills, [{ name: "test-skill", path: "/skills/test" }]);
    assert.equal("images" in calls.at(-1)!.params, false);

    // MutationResult refusal & conflict handling (P1-1)
    nextResult = { ok: false, refusal: { code: "approval_pending", message: "Approve pending tool first" } };
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "send_now", messageId: "m1" }, depsNoSkills),
      (err: { code?: string; message: string }) => err.code === "QUEUE_REFUSED" && /Approve pending/.test(err.message),
    );
    nextResult = { ok: true, value: { status: "changed", messageId: "m1" } };
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "edit", messageId: "m1", text: "x" }, depsNoSkills),
      (err: { code?: string }) => err.code === "QUEUE_EDIT_CONFLICT",
    );
    nextResult = { ok: true, value: { status: "not-editable", messageId: "m1" } };
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "edit", messageId: "m1", text: "x" }, depsNoSkills),
      (err: { code?: string }) => err.code === "QUEUE_NOT_EDITABLE",
    );
    nextResult = { ok: true, value: { status: "gone", messageId: "m1" } };
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "edit", messageId: "m1", text: "x" }, depsNoSkills),
      (err: { code?: string }) => err.code === "QUEUE_ITEM_NOT_FOUND",
    );
    nextResult = { ok: true, value: { status: "stale" } };
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "move", messageId: "m1", beforeMessageId: null }, depsNoSkills),
      (err: { code?: string }) => err.code === "QUEUE_MOVE_STALE",
    );
    nextResult = { ok: true, value: { deleted: false, disposition: "dispatched" } };
    await assert.rejects(
      () => executeOrcaQueueAction("s1", q, { action: "delete", messageId: "m1" }, depsNoSkills),
      (err: { code?: string }) => err.code === "QUEUE_ITEM_ALREADY_SENT",
    );
  });

  it("handles live status.steering override, awaitsQuestion isolation, and skipAsyncQuestions method_not_found mapping", async () => {
    const catalog = new OrcaCatalogCache();
    catalog.agents.set("codex", {
      agent: "codex",
      capabilities: { rewind: false, compact: false, threadGoal: false, contextUsage: false, imagePrompts: false, steering: "queue", approvalEnforcement: "orca" },
    });
    assert.equal(catalog.hasAnySteeringCapability(), false, "queue-only steering must not advertise turnSteering without queued-messages.v2");

    catalog.tabsByWorktree.set("wt1", [{ tabId: "s1", sessionId: "s1", kind: "agent-session" }]);
    catalog.applyStatusEvent({
      session: {
        sessionId: "s1",
        status: "working",
        steering: "inject",
        awaitsAnswer: true,
        awaitsQuestion: { itemId: "aq_1", text: "Prefer tabs or spaces?" },
      },
    });
    assert.equal(catalog.listVisibleThreads(true)[0]?.status, "running");
    assert.equal(projectAsyncQuestionFromStatus(catalog.statusBySessionId.get("s1"))?.itemId, "aq_1");

    const pushed: Array<{ event?: { kind: string; payload: { items?: Array<{ sendActionHint?: string }> } } }> = [];
    const state = makeThreadState(pushed);
    state.steeringMode = "queue"; // stale cached option
    applyQueueContainerUpdate(
      state.queueState,
      { queuedMessages: [{ messageId: "m1", body: { blocks: [{ type: "text", text: "hi" }] } }] },
      { isRunning: true, steeringMode: "queue" },
    );
    syncThreadStatusDerivedState(state, catalog.statusBySessionId.get("s1"), {
      isRunning: true,
      steeringMode: "inject", // live status overrides stale cached state.steeringMode
    });
    assert.equal(state.queueState.lastSnapshot?.items[0]?.sendActionHint, "steer");

    resetOrcaThreadQueueState(state.queueState);
    assert.equal(state.queueState.lastSnapshot, undefined);

    await assert.rejects(
      () => executeSkipAsyncQuestion("s1", "aq_1", async () => {
        const err = new Error("missing") as Error & { code: string };
        err.code = "method_not_found";
        throw err;
      }, () => {}),
      (err: { code?: string }) => err.code === "UNSUPPORTED_BY_BACKEND",
    );
  });

  it("gates extensions strictly by host capabilities and offline state", () => {
    const full = buildOrcaCapabilitiesSnapshot({
      displayName: "Orca",
      protocolSummary: "E2EE v2",
      unpaired: false,
      authFailed: false,
      disconnectedAt: null,
      hardOfflineMs: 15_000,
      hostCapabilities: ["agent-session.queued-messages.v2", "agent-session.skip-async-questions.v1"],
      hasAnySteering: false,
    });
    assert.deepEqual(full.extensions, {
      workspaceDiff: true,
      resolvedByDevice: true,
      serverQueue: true,
      turnSteering: true,
      asyncQuestions: true,
      activityCards: true,
    });

    const minimal = buildOrcaCapabilitiesSnapshot({
      displayName: "Orca",
      protocolSummary: "E2EE v2",
      unpaired: false,
      authFailed: false,
      disconnectedAt: null,
      hardOfflineMs: 15_000,
      hostCapabilities: ["pairing.device-key.v1"],
      hasAnySteering: false,
    });
    assert.equal(minimal.extensions?.serverQueue, undefined);
    assert.equal(minimal.extensions?.turnSteering, undefined);
    assert.equal(minimal.extensions?.asyncQuestions, undefined);

    const offline = buildOrcaCapabilitiesSnapshot({
      displayName: "Orca",
      protocolSummary: "E2EE v2",
      unpaired: false,
      authFailed: true,
      disconnectedAt: Date.now() - 20_000,
      hardOfflineMs: 15_000,
      hostCapabilities: ["agent-session.queued-messages.v2", "agent-session.skip-async-questions.v1"],
      hasAnySteering: true,
    });
    assert.equal(offline.extensions, undefined);
  });
});
