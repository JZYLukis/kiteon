import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import {
  buildCancelEnvelope,
  buildCreateWorktreeEnvelope,
  buildRespondToApprovalEnvelope,
  buildRespondToQuestionEnvelope,
  buildSendEnvelope,
  buildSetOptionEnvelope,
  buildSetTargetSelectionEnvelope,
  canonicalizeOrcaValue,
  computeOrcaPayloadFingerprint,
  normalizeOrcaSendText,
  ORCA_OPERATION_ID_RE,
  OrcaOperationTracker,
} from "../src/orca-mutation.js";

function sha256(str: string): string {
  return crypto.createHash("sha256").update(str, "utf8").digest("hex");
}

describe("Orca mutation envelope & payloadFingerprint contract (H1)", () => {
  it("canonicalizes objects (UTF-16 sort, drop undefined, keep null) and arrays (undefined -> null)", () => {
    assert.equal(
      canonicalizeOrcaValue({ b: 1, a: undefined, c: null, arr: [1, undefined, "x"] }),
      '{"arr":[1,null,"x"],"b":1,"c":null}',
    );
    // UTF-16 code unit order: "Z" (90) < "a" (97)
    assert.equal(canonicalizeOrcaValue({ a: 1, Z: 2 }), '{"Z":2,"a":1}');
  });

  it("matches exact H1 §1.3 fingerprints including colon-form respondTo methods", () => {
    const createEnv = buildCreateWorktreeEnvelope("sess_1", {
      worktree: "id:wt_1",
      agent: "codex",
    });
    assert.equal(createEnv.expectedRuntimeFence, null);
    assert.match(createEnv.clientOperationId, ORCA_OPERATION_ID_RE);
    assert.equal(
      createEnv.payloadFingerprint,
      sha256('{"fields":{"agent":"codex","worktree":"id:wt_1"},"method":"agentSession.create","sessionId":"sess_1"}'),
    );

    const cancelEnv = buildCancelEnvelope("sess_1");
    assert.equal(
      cancelEnv.payloadFingerprint,
      sha256('{"fields":{},"method":"agentSession.cancel","sessionId":"sess_1"}'),
    );

    const approvalEnv = buildRespondToApprovalEnvelope("sess_1", {
      itemId: "item_1",
      expectedRevision: 1,
      optionId: "allow_once",
    });
    assert.equal(
      approvalEnv.payloadFingerprint,
      sha256(
        '{"fields":{"expectedRevision":1,"itemId":"item_1","optionId":"allow_once"},"method":"agentSession.respondTo:approval","sessionId":"sess_1"}',
      ),
    );

    // Must NOT trim questionId or other
    const questionEnv = buildRespondToQuestionEnvelope("sess_1", {
      itemId: "item_2",
      expectedRevision: 1,
      answers: [{ questionId: "q1", optionIds: ["opt_a"], other: "raw text " }],
    });
    assert.equal(
      questionEnv.payloadFingerprint,
      sha256(
        '{"fields":{"answers":[{"optionIds":["opt_a"],"other":"raw text ","questionId":"q1"}],"expectedRevision":1,"itemId":"item_2"},"method":"agentSession.respondTo:question","sessionId":"sess_1"}',
      ),
    );

    const optEnv = buildSetOptionEnvelope("sess_1", "model", "o3");
    assert.equal(
      optEnv.payloadFingerprint,
      sha256('{"fields":{"key":"model","value":"o3"},"method":"agentSession.setOption","sessionId":"sess_1"}'),
    );

    const clearTargetEnv = buildSetTargetSelectionEnvelope("sess_1", null);
    assert.equal(
      clearTargetEnv.payloadFingerprint,
      sha256('{"fields":{"targetSelection":null},"method":"agentSession.setTargetSelection","sessionId":"sess_1"}'),
    );
  });

  it("strips sender metadata keys in send envelope and preserves trailing spaces only for whitespace-only text", () => {
    assert.equal(normalizeOrcaSendText("hello   "), "hello");
    assert.equal(normalizeOrcaSendText("   "), "   ");
    const env = buildSendEnvelope("sess_1", {
      blocks: [{ type: "text", text: "hi" }],
      from: "ignored",
      typedBy: "ignored",
      triggeredBy: "ignored",
    });
    assert.equal(
      env.payloadFingerprint,
      computeOrcaPayloadFingerprint("agentSession.send", "sess_1", {
        body: { blocks: [{ type: "text", text: "hi" }] },
      }),
    );
  });

  it("rejects respondToQuestion when both or neither optionId/answers are provided", () => {
    assert.throws(() =>
      buildRespondToQuestionEnvelope("sess_1", { itemId: "i1", expectedRevision: 0 }),
    );
    assert.throws(() =>
      buildRespondToQuestionEnvelope("sess_1", {
        itemId: "i1",
        expectedRevision: 0,
        optionId: "a",
        answers: [],
      }),
    );
  });

  it("persists session-scoped clientMessageId -> orcaOperationId mapping and caches body on unknown replay", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-ops-"));
    try {
      const tracker1 = new OrcaOperationTracker(tmpDir);
      const first = tracker1.getOrCreateOperationId("client_msg_1", "sess_1");
      const otherSession = tracker1.getOrCreateOperationId("client_msg_1", "sess_2");
      assert.match(first.operationId, ORCA_OPERATION_ID_RE);
      assert.notEqual(first.operationId, otherSession.operationId);
      assert.equal(first.replayedUnknown, false);

      tracker1.cacheBody("client_msg_1", "sess_1", { blocks: [{ type: "image-ref", path: "/tmp/a.png" }] });
      tracker1.markStatus("client_msg_1", "unknown", "sess_1");

      const tracker2 = new OrcaOperationTracker(tmpDir);
      const replay = tracker2.getOrCreateOperationId("client_msg_1", "sess_1");
      assert.equal(replay.operationId, first.operationId);
      assert.equal(replay.replayedUnknown, true);
      assert.deepEqual(replay.cachedBody, { blocks: [{ type: "image-ref", path: "/tmp/a.png" }] });
      assert.equal(tracker2.getStatus("client_msg_1", "sess_1"), "unknown");
      assert.equal(tracker2.getStatus("client_msg_1", "sess_2"), "pending");

      // R2 P1-7: persisted pending record with cachedBody is promoted to unknown on load()
      const crashOp = tracker2.getOrCreateOperationId("crash_msg", "sess_1");
      tracker2.cacheBody("crash_msg", "sess_1", { blocks: [{ type: "image-ref", path: "/tmp/crash.png" }] });
      const tracker3 = new OrcaOperationTracker(tmpDir);
      const recovered = tracker3.getOrCreateOperationId("crash_msg", "sess_1");
      assert.equal(recovered.operationId, crashOp.operationId);
      assert.equal(recovered.replayedUnknown, true);
      assert.deepEqual(recovered.cachedBody, { blocks: [{ type: "image-ref", path: "/tmp/crash.png" }] });

      // clearCachedBody(..., true) discards pending record
      tracker3.getOrCreateOperationId("oversized_msg", "sess_1");
      tracker3.cacheBody("oversized_msg", "sess_1", { blocks: [{ type: "text", text: "big" }] });
      tracker3.clearCachedBody("oversized_msg", "sess_1", true);
      assert.equal(tracker3.getStatus("oversized_msg", "sess_1"), undefined);

      // R2 P2-4: colon delimiter collision safety
      const colA = tracker3.getOrCreateOperationId("b:c", "a");
      const colB = tracker3.getOrCreateOperationId("c", "a:b");
      assert.notEqual(colA.operationId, colB.operationId);
      assert.equal(tracker3.getStatus("c"), "pending");
      assert.equal(tracker3.getStatus("c", "a:b"), "pending");

      // R2 P2-4: true LRU eviction (touching oldest refreshes it so second-oldest is evicted)
      const lruTracker = new OrcaOperationTracker();
      const firstLru = lruTracker.getOrCreateOperationId("lru_0", "s");
      lruTracker.getOrCreateOperationId("lru_1", "s");
      for (let i = 2; i < 512; i += 1) {
        lruTracker.getOrCreateOperationId(`lru_${i}`, "s");
      }
      // Refresh lru_0 so lru_1 becomes oldest
      assert.equal(lruTracker.getOrCreateOperationId("lru_0", "s").operationId, firstLru.operationId);
      lruTracker.getOrCreateOperationId("lru_512", "s");
      assert.equal(lruTracker.getStatus("lru_0", "s"), "pending");
      assert.equal(lruTracker.getStatus("lru_1", "s"), undefined);
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
