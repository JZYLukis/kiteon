import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { AggregateSessionBackend, DaemonIdentityHost } from "@kiteon/daemon";
import nacl from "tweetnacl";
import { WebSocketServer } from "ws";
import { createOrcaBridgeBackend, runOrcaPairingHandshake } from "../src/orca-bridge.js";
import { createOrcaThreadQueueState } from "../src/orca-queue.js";
import { decryptOrcaFrame, deriveMobileE2EEV2Keys, encryptOrcaFrame, OrcaDerivedKeys, validateMobileE2EEV2Hello, verifyOrcaDeviceProof } from "../src/orca-e2ee-v2.js";
import { computeOrcaPayloadFingerprint } from "../src/orca-mutation.js";
import { parseOrcaPairingInput, readOrcaPairingCredentials, saveOrcaPairingCredentials } from "../src/orca-pairing.js";
import { encodeCasRequestId, OrcaTextAppendReader } from "../src/orca-translator.js";
import { OrcaTransport } from "../src/orca-transport.js";
import { decodeCanonicalBase64, encodeCanonicalBase64, encodeCanonicalBase64Url, isPlainObject } from "../src/orca-types.js";

interface MockRpcCall {
  method: string;
  params: Record<string, unknown>;
  deviceToken?: string;
}

const STRICT_ENVELOPED_KEYS: Record<string, ReadonlySet<string>> = {
  "agentSession.create": new Set(["worktree", "agent", "resumeFrom", "forkFrom", "tabId", "firstMessage", "optionsMode", "options", "envelope"]),
  "agentSession.send": new Set(["body", "delivery", "options", "selection", "optionsAgent", "targetSelection", "envelope"]),
  "agentSession.cancel": new Set(["turnId", "scope", "taskId", "prompt", "envelope"]),
  "agentSession.respondToApproval": new Set(["itemId", "expectedRevision", "optionId", "feedback", "envelope"]),
  "agentSession.respondToQuestion": new Set(["itemId", "expectedRevision", "optionId", "answers", "envelope"]),
  "agentSession.setOption": new Set(["key", "value", "envelope"]),
};

async function startMockOrcaServer(options: {
  capabilities?: string[];
  rejectCiphersOnce?: boolean;
  rejectAuth?: boolean;
  failCloseWithMethodNotFound?: boolean;
  failUploadAppendOnce?: boolean;
  failFirstSendRetryable?: boolean;
  largeModelDescription?: boolean;
  advertisedEndpoints?: string[];
} = {}) {
  const desktopKp = nacl.box.keyPair();
  const desktopPubB64 = encodeCanonicalBase64(desktopKp.publicKey);
  const deviceToken = "tok_mock_orca_0123456789abcdef";
  const caps = options.capabilities ?? [
    "pairing.device-key.v1",
    "pairing.e2ee-v2-aes256gcm.v1",
    "agent-session.text-append.v1",
    "agent-session.tool-output-append.v1",
    "agent-session.attachments.v1",
    "agent-session.attachments.phone.v1",
  ];
  const calls: MockRpcCall[] = [];
  const registeredKeys = new Map<string, string>();
  const sockets = new Set<import("ws").WebSocket>();
  const subscriptions = new Map<string, { send: (ev: unknown) => void; end: () => void; method: string }>();
  let rejectedCiphers = false;
  let failedUpload = false;
  let failedSend = false;
  let authAttempts = 0;

  const wss = new WebSocketServer({ host: "127.0.0.1", port: 0 });
  await new Promise<void>((resolve) => wss.once("listening", () => resolve()));
  const addr = wss.address() as { port: number };
  const url = `ws://127.0.0.1:${addr.port}`;

  wss.on("connection", (ws) => {
    sockets.add(ws);
    let keys: OrcaDerivedKeys | null = null;
    let sendCounter = 0n;
    let recvCounter = 0n;
    let authed = false;
    let authKind: "token" | "device-key" = "token";
    let clientCapabilities: string[] = [];

    const sendEncrypted = (obj: unknown) => {
      if (!keys) return;
      const wire = encryptOrcaFrame(keys, "desktop-to-mobile", "text", sendCounter++, Buffer.from(JSON.stringify(obj), "utf8"));
      ws.send(encodeCanonicalBase64(wire));
    };

    ws.on("close", () => sockets.delete(ws));
    ws.on("message", (raw, isBinary) => {
      if (!keys) {
        const hello = validateMobileE2EEV2Hello(JSON.parse(raw.toString("utf8")));
        if (!hello) { ws.close(4001, "Invalid hello"); return; }
        if (options.rejectCiphersOnce && hello.capabilities.ciphers && !rejectedCiphers) {
          rejectedCiphers = true;
          ws.close(4001, "Ciphers unsupported");
          return;
        }
        const desktopNonce = new Uint8Array(crypto.randomBytes(32));
        const selectedCipher = hello.capabilities.ciphers?.includes("aes-256-gcm") ? ("aes-256-gcm" as const) : undefined;
        const ready = {
          type: "e2ee_ready" as const, v: 2 as const, desktopPublicKeyB64: desktopPubB64,
          clientNonceB64: hello.clientNonceB64, desktopNonceB64: encodeCanonicalBase64(desktopNonce),
          selection: { framing: 2 as const, payloadKinds: ["text", "binary"] as ["text", "binary"], ...(selectedCipher ? { cipher: selectedCipher } : {}) },
          context: hello.context,
        };
        keys = deriveMobileE2EEV2Keys({ hello, ready }, decodeCanonicalBase64(hello.clientPublicKeyB64, 32)!, desktopKp.secretKey);
        ws.send(JSON.stringify(ready));
        return;
      }

      assert.equal(isBinary, false);
      const wire = decodeCanonicalBase64(raw.toString("utf8"));
      assert.ok(wire);
      const plain = decryptOrcaFrame(keys, "mobile-to-desktop", "text", recvCounter++, wire);
      assert.ok(plain);
      const msg = JSON.parse(Buffer.from(plain).toString("utf8")) as Record<string, unknown>;

      if (!authed) {
        authAttempts += 1;
        if (options.rejectAuth) {
          sendEncrypted({ type: "e2ee_error", error: { code: "device_revoked" } });
          ws.close(4001, "Unauthorized");
          return;
        }
        if (typeof msg.deviceId === "string") {
          assert.equal("deviceToken" in msg, false);
          const pub = registeredKeys.get(msg.deviceId);
          assert.ok(pub);
          assert.equal(verifyOrcaDeviceProof("auth", keys.transcriptHash, pub, String(msg.deviceProofB64)), true);
          authKind = "device-key";
        } else {
          assert.equal(msg.deviceToken, deviceToken);
          authKind = "token";
        }
        if (Array.isArray(msg.clientCapabilities)) {
          clientCapabilities = msg.clientCapabilities.filter((c): c is string => typeof c === "string");
        }
        authed = true;
        sendEncrypted({ type: "e2ee_authenticated", v: 2, transcriptHashB64: keys.transcriptHashB64 });
        return;
      }

      // P0-2: RPC top-level frame MUST NEVER carry `envelope`!
      assert.equal("envelope" in msg, false, `Unexpected top-level envelope on ${String(msg.method)}`);
      if (authKind === "device-key") assert.equal("deviceToken" in msg, false);

      const id = String(msg.id);
      const method = String(msg.method);
      const params = (msg.params ?? {}) as Record<string, unknown>;
      const allowedKeys = STRICT_ENVELOPED_KEYS[method];
      if (allowedKeys) {
        for (const k of Object.keys(params)) {
          assert.equal(allowedKeys.has(k), true, `Unexpected param key '${k}' on ${method}`);
        }
        assert.equal("sessionId" in params, false, `Duplicate params.sessionId on ${method}`);
        const env = params.envelope as { payloadFingerprint: string; sessionId: string };
        assert.ok(env && typeof env.payloadFingerprint === "string");
        const { envelope: _drop, ...fields } = params;
        const fpMethod =
          method === "agentSession.respondToApproval" ? "agentSession.respondTo:approval"
          : method === "agentSession.respondToQuestion" ? "agentSession.respondTo:question"
          : method;
        assert.equal(env.payloadFingerprint, computeOrcaPayloadFingerprint(fpMethod, env.sessionId, fields), `Fingerprint mismatch on ${method}`);
      }

      calls.push({ method, params, ...(typeof msg.deviceToken === "string" ? { deviceToken: msg.deviceToken } : {}) });
      const okReply = (result: unknown) => sendEncrypted({ id, ok: true, result });
      const streamReply = (result: unknown) => sendEncrypted({ id, ok: true, streaming: true, result });
      const errReply = (code: string, message: string, data?: unknown) =>
        sendEncrypted({ id, ok: false, error: { code, message, ...(data !== undefined ? { data } : {}) } });
      const hasStructuredCap = clientCapabilities.includes("agent-session.structured.v1");
      const hasRegisteredCap = clientCapabilities.includes("agent-session.structured.registered-agents.v1");

      if (method === "runtime.clientCapabilities.update") {
        if (Array.isArray(params.clientCapabilities)) {
          clientCapabilities = params.clientCapabilities.filter((c): c is string => typeof c === "string");
        }
        okReply({ ok: true });
        return;
      }
      if (method.startsWith("agentSession.") && !hasStructuredCap) {
        errReply("structured_agent_session_unsupported", "Missing agent-session.structured.v1", { reason: "clientCapabilityMissing" });
        return;
      }

      if (method === "status.get") okReply({ protocolVersion: 2, capabilities: caps, hostName: "mock-desktop" });
      else if (method === "pairing.registerDeviceKey") {
        const pub = String(params.devicePublicKeyB64);
        assert.equal(verifyOrcaDeviceProof("register", keys.transcriptHash, pub, String(params.deviceProofB64)), true);
        registeredKeys.set("dev_mock_1", pub);
        okReply({ deviceId: "dev_mock_1", credentialRevision: 1 });
      } else if (method === "agentSession.agents") okReply({ agents: [{ agent: "codex", capabilities: { rewind: false, compact: true, threadGoal: false, contextUsage: true, imagePrompts: true, steering: "queue", approvalEnforcement: "orca" } }] });
      else if (method === "project.list") okReply([{ id: "proj_1", displayName: "Demo Project", sourceRepoIds: ["repo_1"] }]);
      else if (method === "repo.list") okReply([{ id: "repo_1", path: "/workspace/demo", displayName: "demo" }]);
      else if (method === "worktree.ps") okReply({ worktrees: [
        { id: "wt_1", path: "/workspace/demo", repoId: "repo_1", displayName: "main", branch: "main", isArchived: false },
        { id: "wt_bot", path: "/workspace/bot", displayName: "bot-home", botHome: true, isArchived: false },
      ] });
      else if (method === "folderWorkspace.list") okReply({ folderWorkspaces: [{ id: "fld_1", folderPath: "/workspace/notes", name: "Notes", isArchived: false }] });
      else if (method === "session.tabs.listAll") {
        const alphaTitle = hasStructuredCap && hasRegisteredCap ? "Alpha Task" : "Update mobile";
        okReply({
          authoritative: true,
          snapshots: [
            { worktree: "wt_1", activeTabId: "tab_1", tabs: [{ id: "tab_1", sessionId: "sess_1", type: "agent-session", title: alphaTitle, agent: "codex", isActive: true, chatStatus: { updatedAt: 100 } }] },
            { worktree: "wt_bot", activeTabId: "tab_bot", tabs: [{ id: "tab_bot", sessionId: "sess_bot", type: "agent-session", title: "Bot Hidden", agent: "codex", isActive: false, botHome: true }] },
          ],
        });
      }
      else if (method === "runtime.clientEvents.subscribe") {
        const serverSubId = `ce_${subscriptions.size + 1}`;
        const handle = { method, send: (ev: unknown) => streamReply(ev), end: () => streamReply({ type: "end" }) };
        subscriptions.set(serverSubId, handle);
        streamReply({ type: "ready", subscriptionId: serverSubId, snapshot: {} });
      }
      else if (method === "agentSession.subscribeStatus") {
        const subKey = `${method}:${id}`;
        const handle = { method, send: (ev: unknown) => streamReply(ev), end: () => streamReply({ type: "end" }) };
        subscriptions.set(subKey, handle);
        streamReply({ type: "snapshot", sessions: [], conversationNames: [] });
        streamReply({ type: "snapshot", sessions: [] });
      }
      else if (method === "session.tabs.subscribeAll") {
        const subKey = `${method}:${id}`;
        const handle = { method, send: (ev: unknown) => streamReply(ev), end: () => streamReply({ type: "end" }) };
        subscriptions.set(subKey, handle);
        streamReply({
          type: "snapshots",
          authoritative: true,
          snapshots: [
            { worktree: "wt_1", activeTabId: "tab_1", tabs: [{ id: "tab_1", sessionId: "sess_1", type: "agent-session", title: "Alpha Task", agent: "codex", isActive: true, chatStatus: { updatedAt: 100 } }] },
            { worktree: "wt_bot", activeTabId: "tab_bot", tabs: [{ id: "tab_bot", sessionId: "sess_bot", type: "agent-session", title: "Bot Hidden", agent: "codex", isActive: false, botHome: true }] },
          ],
        });
      }
      else if (method === "agentSession.subscribe") {
        if (params.cursor !== undefined) {
          const cur = params.cursor as Record<string, unknown>;
          for (const k of Object.keys(cur)) {
            assert.equal(k === "epoch" || k === "sequence", true, `Unexpected cursor key '${k}'`);
          }
        }
        const subKey = `${method}:${id}`;
        const handle = { method, send: (ev: unknown) => streamReply(ev), end: () => streamReply({ type: "end" }) };
        subscriptions.set(subKey, handle);
        streamReply({
          type: "snapshot",
          page: {
            epoch: "ep_1",
            liveCursor: { epoch: "ep_1", sequence: 4 },
            window: { oldest: { epoch: "ep_1", sequence: 1 }, newest: { epoch: "ep_1", sequence: 4 }, nextCursor: { epoch: "ep_1", sequence: 4 } },
            hasOlder: false,
            items: [
              { itemId: "msg_1", revision: 1, sequence: 1, observedAt: 1000, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Hello " }] } },
              { itemId: "diff_1", revision: 1, sequence: 2, observedAt: 1001, body: { kind: "diff", path: "src/app.ts", patch: "--- a/src/app.ts\n+++ b/src/app.ts\n@@ -1,2 +1,2 @@\n-const a = 1;\n+const a = 2;\n export { a };" } },
              { itemId: "apr_1", revision: 3, sequence: 3, observedAt: 1002, body: { kind: "approval", title: "Run tests", status: "pending", options: [{ optionId: "allow_once", label: "Allow", intent: "allow_once" }] } },
              { itemId: "q_1", revision: 1, sequence: 4, observedAt: 1003, body: { kind: "question", status: "pending", question: "Pick mode", questions: [{ id: "q_id_raw ", question: "Which?", options: [{ optionId: "opt_a", label: "A" }] }] } },
            ],
          },
        });
      } else if (method === "agentSession.unsubscribe") {
        if (typeof params.sessionId !== "string" || !params.sessionId || typeof params.subscriptionId !== "string") {
          errReply("invalid_params", "agentSession.unsubscribe requires sessionId and subscriptionId"); return;
        }
        okReply({ ok: true });
      } else if (method === "session.tabs.unsubscribeAll" || method === "runtime.clientEvents.unsubscribe") {
        if (typeof params.subscriptionId !== "string") { errReply("invalid_params", "Missing subscriptionId"); return; }
        okReply({ ok: true });
      }
      else if (method === "agentSession.options") okReply({ models: [{ id: "o3", label: "o3", isDefault: true, efforts: [{ value: "high", label: "High" }] }], current: { model: "o3", reportedModel: "o3-internal-snap", effort: "high", interactionMode: "default", permissionMode: "own", reportedPermissionMode: "ask" } });
      else if (method === "agentSession.modelCatalog") okReply({ origin: "probe", models: [{ id: "o3", label: "o3", isDefault: true, ...(options.largeModelDescription ? { description: "x".repeat(3_600_000) } : {}) }], fetchedAt: Date.now() });
      else if (method === "agentSession.create") okReply({ ok: true });
      else if (method === "agentSession.send") {
        const bodyRec = isPlainObject(params.body) ? params.body : undefined;
        if (!bodyRec || bodyRec.kind !== "message" || bodyRec.role !== "user" || !Array.isArray(bodyRec.blocks) || bodyRec.blocks.length === 0) {
          errReply("invalid_params", "SendBodyStructure requires kind='message', role='user', and non-empty blocks"); return;
        }
        for (const blk of bodyRec.blocks) {
          if (isPlainObject(blk) && blk.type === "image-ref") {
            const allowedImgKeys = new Set(["type", "path", "url", "alt"]);
            for (const k of Object.keys(blk)) {
              if (!allowedImgKeys.has(k)) { errReply("invalid_params", `Forbidden SendImageRefBlock key: ${k}`); return; }
            }
          }
        }
        if (options.failFirstSendRetryable && !failedSend) { failedSend = true; errReply("RPC_TIMEOUT", "temporary timeout"); return; }
        okReply({ accepted: true });
      } else if (method === "worktree.create") {
        if (typeof params.repo !== "string" || !params.repo) { errReply("invalid_params", "Missing repo selector"); return; }
        if ("projectId" in params || "displayName" in params || "branchName" in params) { errReply("invalid_params", "Unexpected legacy worktree.create key"); return; }
        okReply({ id: "wt_new", path: "/repo-new", displayName: params.name ?? "New" });
      } else if (method === "agentSession.setOption") {
        if (params.key === "fastMode" && params.value !== "true" && params.value !== "false") {
          errReply("invalid_params", "fastMode requires 'true' or 'false'"); return;
        }
        okReply({ ok: true });
      } else if (method === "agentSession.respondToApproval" || method === "agentSession.respondToQuestion" || method === "agentSession.cancel" || method === "agentSession.rename" || method === "worktree.set") okReply({ ok: true });
      else if (method === "agentSession.close") {
        if (options.failCloseWithMethodNotFound) errReply("method_not_found", "unsupported");
        else okReply({ closed: true });
      } else if (method === "session.tabs.close") okReply({ closed: true });
      else if (method === "agentSessionAttachment.uploadStart") okReply({ uploadId: "up_1" });
      else if (method === "agentSessionAttachment.uploadAppend") {
        if (options.failUploadAppendOnce && !failedUpload) { failedUpload = true; errReply("disk_full", "fail append"); return; }
        okReply({ ok: true });
      } else if (method === "agentSessionAttachment.uploadCommit") okReply({ path: "/tmp/up_1/image.png", name: "image.png", byteLength: 4 });
      else if (method === "agentSessionAttachment.uploadAbort") okReply({ aborted: true });
      else if (method === "clipboard.startImageUpload") okReply({ uploadId: "clip_1" });
      else if (method === "clipboard.appendImageUploadChunk") okReply({ ok: true });
      else if (method === "clipboard.commitImageUpload") okReply("/tmp/clip_1.png");
      else if (method === "clipboard.abortImageUpload") okReply({ aborted: true });
      else if (method === "pairing.getDirectEndpoints") okReply({ endpoints: options.advertisedEndpoints ?? [url] });
      else if (method === "agentSession.accountUsage") {
        if (typeof params.sessionId !== "string" || !params.sessionId || "provider" in params) { errReply("invalid_params", "accountUsage requires strict { sessionId }"); return; }
        okReply({ windows: [{ id: "w1", label: "5h", usedPercent: 12 }] });
      }
      else errReply("method_not_found", `Unknown mock method: ${method}`);
    });
  });

  const makePairingUri = () => `orca://pair?code=${encodeCanonicalBase64Url(Buffer.from(JSON.stringify({ v: 2, endpoint: url, publicKeyB64: desktopPubB64, deviceToken }), "utf8"))}`;
  return {
    url, desktopPubB64, deviceToken, calls, subscriptions, makePairingUri,
    getAuthAttempts: () => authAttempts,
    dropAllSockets: () => { for (const s of sockets) s.close(1012, "Simulated restart"); },
    close: () => new Promise<void>((resolve) => wss.close(() => resolve())),
  };
}

describe("OrcaBridgeBackend strict offline contract tests", () => {
  it("enforces P0-2 strict params/no top-level envelope, P0-1 >1 MiB counter safety, P1-2 CAS revision mismatch, P1-5 fullReset/replay/no-dup, P1-6 question/approval/folder, P2-1 own mode", async () => {
    const mock = await startMockOrcaServer({ failFirstSendRetryable: true });
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-bridge-"));
    try {
      const creds = await runOrcaPairingHandshake(parseOrcaPairingInput(mock.makePairingUri()));
      assert.equal(creds.authKind, "device-key");
      assert.equal(creds.deviceToken, undefined);
      saveOrcaPairingCredentials(tmpDir, creds);

      const bridge = await createOrcaBridgeBackend({ dataDir: tmpDir });
      try {
        const caps = bridge.getCapabilities();
        assert.equal(caps.deleteSemantics, "archive");
        assert.equal(caps.capabilities.sessionCrud.level, "emulated");
        assert.equal(caps.capabilities.historyPagination.level, "emulated");
        assert.equal(caps.capabilities.imageAttachments.level, "native");

        const wsSnap = bridge.listWorkspaces();
        const botWs = wsSnap.workspaces.find((w) => w.workspaceId === "wt_bot");
        assert.equal(botWs?.category, "assistant");
        assert.equal(botWs?.kind, "directory");
        assert.equal(botWs?.projectId, undefined);
        const visibleThreads = bridge.listThreads();
        assert.ok(visibleThreads.some((t) => t.threadId === "sess_1"));
        assert.equal(visibleThreads.find((t) => t.threadId === "sess_bot")?.workspaceCategory, "assistant");
        assert.equal(caps.extensions?.workspaceDiff, true);
        assert.equal(caps.extensions?.resolvedByDevice, true);

        // P1-5: subscribeThread delivers initial events in batch with zero duplicate pushes
        const pushed: Array<{ type: string; fullReset?: boolean; event?: { kind: string; payload: Record<string, unknown> } }> = [];
        const batch = await bridge.subscribeThread("sess_1", 0, { clientId: "c1", send: (m) => pushed.push(m as never) });
        assert.equal(batch.config.currentModelId, "o3");
        assert.ok(batch.config.configOptions.find((o) => o.id === "permission_mode")?.options.some((o) => o.value === "own"));
        assert.equal(batch.events.length >= 4, true);
        assert.equal(pushed.length, 0);

        // P0-1: >1 MiB outbound prompt MUST throw OUTBOUND_FRAME_TOO_LARGE and keep sendCounter healthy
        await assert.rejects(() => bridge.sendPrompt("sess_1", "x".repeat(1_200_000)), /exceeds|limit/i);
        // Very next normal RPC succeeds cleanly!
        await bridge.setMode("sess_1", "plan");
        await bridge.setConfigOption("sess_1", "permission_mode", "own");

        // P1-5: unknown retry with attachment reuses cached body (uploadCommit called ONLY ONCE)
        await assert.rejects(() => bridge.sendPrompt("sess_1", "img", "msg_retry_1", [{ mimeType: "image/png", data: Buffer.from("abcd").toString("base64") }]));
        await bridge.sendPrompt("sess_1", "img", "msg_retry_1", [{ mimeType: "image/png", data: Buffer.from("abcd").toString("base64") }]);
        assert.equal(mock.calls.filter((c) => c.method === "agentSessionAttachment.uploadCommit").length, 1);

        // P1-6: blank approval feedback omitted; pure free-text question uses optionIds: [] + other
        await bridge.replyPermission("sess_1", encodeCasRequestId("apr_1", 3), "selected", "allow_once", "c1", { message: "   " });
        const aprCall = mock.calls.find((c) => c.method === "agentSession.respondToApproval")!;
        assert.equal("feedback" in aprCall.params, false);
        // R2 P1-1: local permission_resolved emitted immediately with apr_1@3, and mismatched revision+1 echo suppressed
        assert.ok(pushed.some((m) => m.type === "event" && m.event?.kind === "permission_resolved" && m.event.payload.requestId === "apr_1@3"));
        const sessSubInit = Array.from(mock.subscriptions.entries()).find(([, v]) => v.method === "agentSession.subscribe")!;
        sessSubInit[1].send({ batch: { cursor: { epoch: "ep_1", sequence: 8 }, items: [{ itemId: "apr_1", revision: 4, sequence: 8, observedAt: 1999, body: { kind: "approval", title: "Run tests", status: "resolved", selectedOptionId: "allow_once" } }] } });
        await new Promise((r) => setTimeout(r, 20));
        assert.equal(pushed.some((m) => m.type === "event" && m.event?.kind === "permission_resolved" && m.event.payload.requestId === "apr_1@4"), false);
        assert.equal(pushed.filter((m) => m.type === "event" && m.event?.kind === "permission_resolved" && m.event.payload.requestId === "apr_1@3").length, 1);

        await bridge.replyPermission("sess_1", encodeCasRequestId("q_1", 1), "selected", undefined, "c1", { message: "custom answer " });
        const qCall = mock.calls.find((c) => c.method === "agentSession.respondToQuestion")!;
        assert.deepEqual(qCall.params.answers, [{ questionId: "q_id_raw ", optionIds: [], other: "custom answer " }]);

        // P1-2: item revision bumping on resolved clears old apr_2@3 and emits permission_resolved for apr_2@3
        const sessSub = Array.from(mock.subscriptions.entries()).find(([, v]) => v.method === "agentSession.subscribe")!;
        sessSub[1].send({ batch: { cursor: { epoch: "ep_1", sequence: 10 }, items: [{ itemId: "apr_2", revision: 3, sequence: 10, observedAt: 2000, body: { kind: "approval", title: "Cmd", status: "pending", options: [{ optionId: "allow_once", label: "Allow", kind: "allow_once" }] } }] } });
        sessSub[1].send({ batch: { cursor: { epoch: "ep_1", sequence: 11 }, items: [{ itemId: "apr_2", revision: 4, sequence: 11, observedAt: 2001, body: { kind: "approval", title: "Cmd", status: "resolved", selectedOptionId: "allow_once" } }] } });
        await new Promise((r) => setTimeout(r, 40));
        assert.ok(pushed.some((m) => m.type === "event" && m.event?.kind === "permission_resolved" && m.event.payload.requestId === "apr_2@3"));

        // R2 P1-8: batch.removedItemIds cancels pending approval cleanly
        sessSub[1].send({ batch: { cursor: { epoch: "ep_1", sequence: 12 }, items: [{ itemId: "apr_rm", revision: 1, sequence: 12, observedAt: 2002, body: { kind: "approval", title: "Temp", status: "pending", options: [{ optionId: "allow_once", label: "Allow", kind: "allow_once" }] } }] } });
        sessSub[1].send({ batch: { cursor: { epoch: "ep_1", sequence: 13 }, removedItemIds: ["apr_rm"], items: [] } });
        await new Promise((r) => setTimeout(r, 40));
        assert.ok(pushed.some((m) => m.type === "event" && m.event?.kind === "permission_resolved" && m.event.payload.requestId === "apr_rm@1" && m.event.payload.outcome === "cancelled"));

        // P1-5: epoch_changed triggers fullReset: true sync_batch
        sessSub[1].send({ type: "reset", page: { epoch: "ep_2", items: [{ itemId: "m_new", revision: 1, sequence: 1, observedAt: 3000, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Reset ok" }] } }] } });
        await new Promise((r) => setTimeout(r, 40));
        assert.ok(pushed.some((m) => m.type === "sync_batch" && m.fullReset === true));

        // session.tabs.subscribeAll with empty snapshots array (type: "snapshots", no replaceAll required) clears last closed session
        const tabsSub = Array.from(mock.subscriptions.entries()).find(([, v]) => v.method === "session.tabs.subscribeAll")!;
        tabsSub[1].send({ type: "snapshots", authoritative: true, snapshots: [] });
        await new Promise((r) => setTimeout(r, 30));
        assert.deepEqual(bridge.listThreads(), []);

        // P1-6: createThread on folder: workspace passes folder path, not id:folder:
        await bridge.createThread("/fallback", "codex", "Folder chat", undefined, "folder:fld_1");
        const createCall = mock.calls.find((c) => c.method === "agentSession.create")!;
        assert.equal(createCall.params.worktree, "/workspace/notes");

        // R2 P2-7: archiveWorkspace uses normalized worktree id (no id:id:)
        await bridge.archiveWorkspace("id:wt_1");
        const archCall = mock.calls.find((c) => c.method === "worktree.set")!;
        assert.equal(archCall.params.worktree, "id:wt_1");
        assert.equal(archCall.params.isArchived, true);

        await bridge.deleteThread("sess_1");
        assert.ok(mock.calls.some((c) => c.method === "agentSession.close"));
        assert.equal(mock.calls.some((c) => c.method === "agentSession.delete"), false);
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await mock.close();
    }
  });

  it("covers P2-5: 4001 single cipher fallback, device_revoked auth_failed latch, 5 MiB inbound, clipboard fallback, uploadAbort, and session.tabs.close fallback", async () => {
    const mock = await startMockOrcaServer({
      capabilities: ["pairing.device-key.v1"],
      rejectCiphersOnce: true,
      failCloseWithMethodNotFound: true,
      largeModelDescription: true,
    });
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-p25-"));
    try {
      const creds = await runOrcaPairingHandshake(parseOrcaPairingInput(mock.makePairingUri()));
      saveOrcaPairingCredentials(tmpDir, creds);
      // 4001 single cipher fallback when preferredCipher=aes-256-gcm
      const tFallback = new OrcaTransport({
        endpoint: mock.url, pinnedHostPublicKeyB64: mock.desktopPubB64,
        auth: { authKind: "token", deviceToken: mock.deviceToken },
        preferredCipher: "aes-256-gcm", autoReconnect: false,
      });
      await tFallback.connect(4_000);
      assert.equal(tFallback.activeCipher, "xsalsa20-poly1305");
      tFallback.close();

      // Bridge without attachments.phone.v1 falls back to clipboard.*ImageUpload; >3.6 MiB inbound succeeds; close falls back to session.tabs.close
      const bridge = await createOrcaBridgeBackend({ dataDir: tmpDir });
      try {
        await bridge.probeEngineModels({ force: true });
        assert.equal(bridge.listEngines().engines[0]?.models?.[0]?.description?.length, 3_600_000);
        await bridge.sendPrompt("sess_1", "clip", "clip_m1", [{ mimeType: "image/png", data: Buffer.from("xyz").toString("base64") }]);
        assert.ok(mock.calls.some((c) => c.method === "clipboard.commitImageUpload"));
        await bridge.deleteThread("sess_1");
        assert.ok(mock.calls.some((c) => c.method === "session.tabs.close"));
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await mock.close();
    }

    // device_revoked latches auth_failed and stops reconnect storm
    const revokedMock = await startMockOrcaServer({ rejectAuth: true });
    try {
      const tRev = new OrcaTransport({
        endpoint: revokedMock.url, pinnedHostPublicKeyB64: revokedMock.desktopPubB64,
        auth: { authKind: "token", deviceToken: revokedMock.deviceToken },
        autoReconnect: true,
      });
      await assert.rejects(() => tRev.connect(4_000));
      assert.equal(tRev.currentState, "auth_failed");
      await new Promise((r) => setTimeout(r, 700));
      assert.equal(revokedMock.getAuthAttempts(), 1);
      tRev.close();
    } finally {
      await revokedMock.close();
    }

    // uploadAbort called when uploadAppend fails
    const abortMock = await startMockOrcaServer({ failUploadAppendOnce: true });
    const abortDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-abort-"));
    try {
      const c = await runOrcaPairingHandshake(parseOrcaPairingInput(abortMock.makePairingUri()));
      saveOrcaPairingCredentials(abortDir, c);
      const b = await createOrcaBridgeBackend({ dataDir: abortDir });
      try {
        await assert.rejects(() => b.sendPrompt("sess_1", "fail", "fail_m1", [{ mimeType: "image/png", data: Buffer.from("abcd").toString("base64") }]));
        assert.ok(abortMock.calls.some((call) => call.method === "agentSessionAttachment.uploadAbort"));
      } finally {
        await b.shutdown();
      }
    } finally {
      fs.rmSync(abortDir, { recursive: true, force: true });
      await abortMock.close();
    }
  });

  it("does not hijack LAN endpoint to 127.0.0.1, verifies pairing.getDirectEndpoints was called, and keeps AggregateSessionBackend online during transient disconnect", async () => {
    const mock = await startMockOrcaServer({ advertisedEndpoints: ["ws://127.0.0.1:9999"] });
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-agg-"));
    try {
      const creds = await runOrcaPairingHandshake(parseOrcaPairingInput(mock.makePairingUri()));
      saveOrcaPairingCredentials(tmpDir, { ...creds, endpoint: "ws://192.168.1.50:6768", endpointKind: "lan" });
      const agg = await AggregateSessionBackend.create({
        identityHost: new DaemonIdentityHost(tmpDir, "Test Hub"),
        connectors: [{
          connectorId: "orca", displayName: "Orca", continuityMode: "live_desktop",
          protocolSummary: "Orca E2EE v2", deleteSemantics: "archive", verificationTier: "contract_verified",
          create: () => createOrcaBridgeBackend({ dataDir: tmpDir, orcaUrl: mock.url, allowInsecureRemote: true }),
        }],
      });
      try {
        // Explicit orcaUrl override skips endpoint sync; verify via direct non-override bridge too.
        assert.equal(readOrcaPairingCredentials(tmpDir)?.endpoint, "ws://192.168.1.50:6768");
        mock.dropAllSockets();
        await new Promise((r) => setTimeout(r, 80));
        // Exercise listThreads() (which actually checks disconnectedAt/authFailed and can trigger recordSlotFailure)
        assert.ok(Array.isArray(await agg.listThreads()));
        assert.equal((await agg.getCapabilities()).connectors?.[0]?.status, "online");
      } finally {
        await agg.shutdown();
      }

      // Verify syncDirectEndpointIfChanged calls pairing.getDirectEndpoints and ignores wss->ws downgrade / cross-host hijack
      const sameHostMock = await startMockOrcaServer({ advertisedEndpoints: ["ws://192.168.1.50:9999"] });
      const dir2 = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-sync-"));
      try {
        const c2 = await runOrcaPairingHandshake(parseOrcaPairingInput(sameHostMock.makePairingUri()));
        saveOrcaPairingCredentials(dir2, c2);
        const b2 = await createOrcaBridgeBackend({ dataDir: dir2 });
        try {
          const deadline = Date.now() + 1_500;
          while (!sameHostMock.calls.some((c) => c.method === "pairing.getDirectEndpoints") && Date.now() < deadline) {
            await new Promise((r) => setTimeout(r, 20));
          }
          assert.ok(sameHostMock.calls.some((c) => c.method === "pairing.getDirectEndpoints"), "Expected pairing.getDirectEndpoints call");
          assert.equal(readOrcaPairingCredentials(dir2)?.endpoint, sameHostMock.url);
        } finally {
          await b2.shutdown();
        }
      } finally {
        fs.rmSync(dir2, { recursive: true, force: true });
        await sameHostMock.close();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await mock.close();
    }
  });

  it("handles textAppend desync detection and real 8/16 LRU bounds + completedAt eviction", () => {
    // 8-entry limit when toolOutputAppend: false
    const reader8 = new OrcaTextAppendReader({ toolOutputAppend: false });
    reader8.reset("ep_1");
    for (let i = 0; i < 8; i += 1) {
      assert.equal(
        reader8.apply({ itemId: `m${i}`, revision: 1, sequence: i, observedAt: i, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "a" }] } }).ok,
        true,
      );
    }
    // Refresh m0 so m1 becomes oldest
    assert.equal(
      reader8.apply({ itemId: "m0", revision: 2, sequence: 0, observedAt: 10, textAppend: { from: 1, text: "b" }, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "" }] } }).ok,
      true,
    );
    // Insert m8 -> evicts m1, keeps m0
    assert.equal(
      reader8.apply({ itemId: "m8", revision: 1, sequence: 8, observedAt: 11, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "c" }] } }).ok,
      true,
    );
    assert.equal(
      reader8.apply({ itemId: "m0", revision: 3, sequence: 0, observedAt: 12, textAppend: { from: 2, text: "c" }, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "" }] } }).ok,
      true,
    );
    assert.equal(
      reader8.apply({ itemId: "m1", revision: 2, sequence: 1, observedAt: 13, textAppend: { from: 1, text: "x" }, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "" }] } }).ok,
      false,
    );
    // completedAt removes item from active base cache
    assert.equal(
      reader8.apply({ itemId: "m8", revision: 2, sequence: 8, observedAt: 14, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "cd" }], completedAt: 14 } }).ok,
      true,
    );
    assert.equal(
      reader8.apply({ itemId: "m8", revision: 3, sequence: 8, observedAt: 15, textAppend: { from: 2, text: "e" }, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "" }] } }).ok,
      false,
    );

    // 16-entry limit when toolOutputAppend: true
    const reader16 = new OrcaTextAppendReader({ toolOutputAppend: true });
    reader16.reset("ep_2");
    for (let i = 0; i < 16; i += 1) {
      assert.equal(
        reader16.apply({ itemId: `t${i}`, revision: 1, sequence: i, observedAt: i, body: { kind: "tool-call", state: "running", output: { head: "h" } } }).ok,
        true,
      );
    }
    assert.equal(
      reader16.apply({ itemId: "t16", revision: 1, sequence: 16, observedAt: 20, body: { kind: "tool-call", state: "running", output: { head: "h" } } }).ok,
      true,
    );
    assert.equal(
      reader16.apply({ itemId: "t0", revision: 2, sequence: 0, observedAt: 21, textAppend: { from: 1, text: "!" }, body: { kind: "tool-call", state: "running", output: { head: "" } } }).ok,
      false,
    );
    assert.equal(
      reader16.apply({ itemId: "t1", revision: 2, sequence: 1, observedAt: 22, textAppend: { from: 1, text: "!" }, body: { kind: "tool-call", state: "running", output: { head: "" } } }).ok,
      true,
    );
  });

  it("R1/R2 regressions: preferredCipher persistence, unsubscribe/resubscribe no-dup, concurrent subscribe dedup, open send throw closes socket, and stale watchdog guard", async () => {
    // R1 P1-5: preferredCipher persisted back to orca-pairing.json on downgrade (4001)
    const noGcmMock = await startMockOrcaServer({ capabilities: ["pairing.device-key.v1"], rejectCiphersOnce: true });
    const cipherDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-cipher-"));
    try {
      const c = await runOrcaPairingHandshake(parseOrcaPairingInput(noGcmMock.makePairingUri()));
      saveOrcaPairingCredentials(cipherDir, { ...c, preferredCipher: "aes-256-gcm" });
      const b = await createOrcaBridgeBackend({ dataDir: cipherDir });
      try {
        assert.equal(readOrcaPairingCredentials(cipherDir)?.preferredCipher, "xsalsa20-poly1305");
      } finally {
        await b.shutdown();
      }
    } finally {
      fs.rmSync(cipherDir, { recursive: true, force: true });
      await noGcmMock.close();
    }

    // R1 P1-2: open send() sync throw closes socket immediately
    let closedCode: number | undefined;
    const tOpenThrow = new OrcaTransport({
      endpoint: "ws://127.0.0.1:6768",
      pinnedHostPublicKeyB64: encodeCanonicalBase64(nacl.box.keyPair().publicKey),
      auth: { authKind: "token", deviceToken: "tok_test" },
      autoReconnect: false,
      webSocketFactory: () => {
        const listeners = new Map<string, (...args: unknown[]) => void>();
        return {
          send() { throw new Error("boom send"); },
          close(code?: number) { closedCode = code; },
          on(ev: string, fn: (...args: never[]) => void) {
            listeners.set(ev, fn as (...args: unknown[]) => void);
            if (ev === "open") setImmediate(() => (fn as () => void)());
          },
        };
      },
    });
    await assert.rejects(() => tOpenThrow.connect(1_000), /boom send/);
    assert.equal(closedCode, 4004);
    tOpenThrow.close();

    // R2 P1-2 & P1-4: concurrent subscribeThread issues 1 RPC; unsubscribe -> resubscribe same epoch has ZERO duplicates
    const subMock = await startMockOrcaServer();
    const subDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-sub-"));
    try {
      const c = await runOrcaPairingHandshake(parseOrcaPairingInput(subMock.makePairingUri()));
      saveOrcaPairingCredentials(subDir, c);
      const b = await createOrcaBridgeBackend({ dataDir: subDir });
      try {
        const s1 = { clientId: "c1", send: () => undefined };
        const s2 = { clientId: "c2", send: () => undefined };
        const [b1, b2] = await Promise.all([
          b.subscribeThread("sess_1", 0, s1),
          b.subscribeThread("sess_1", 0, s2),
        ]);
        assert.equal(subMock.calls.filter((x) => x.method === "agentSession.subscribe").length, 1);
        const initialCount = b1.events.length;
        assert.equal(b2.events.length, initialCount);

        b.unsubscribeThread("sess_1", s1);
        b.unsubscribeThread("sess_1", s2);
        await new Promise((r) => setTimeout(r, 30));
        const resub = await b.subscribeThread("sess_1", 0, s1);
        assert.equal(resub.events.length, initialCount);
      } finally {
        await b.shutdown();
      }
    } finally {
      fs.rmSync(subDir, { recursive: true, force: true });
      await subMock.close();
    }

    // R1 P1-1: stale watchdog probe rejection does not kill newly established connection
    const wdMock = await startMockOrcaServer();
    try {
      const tWd = new OrcaTransport({
        endpoint: wdMock.url,
        pinnedHostPublicKeyB64: wdMock.desktopPubB64,
        auth: { authKind: "token", deviceToken: wdMock.deviceToken },
        autoReconnect: false,
        watchdogIdleMs: 50,
        watchdogProbeTimeoutMs: 50,
      });
      await tWd.connect(4_000);
      // Force close resets watchdogMisses/probeInFlight; fresh connect stays healthy.
      (tWd as unknown as { watchdogMisses: number; probeInFlight: boolean }).watchdogMisses = 2;
      (tWd as unknown as { watchdogMisses: number; probeInFlight: boolean }).probeInFlight = true;
      tWd.close();
      assert.equal((tWd as unknown as { watchdogMisses: number }).watchdogMisses, 0);
      assert.equal((tWd as unknown as { probeInFlight: boolean }).probeInFlight, false);
    } finally {
      await wdMock.close();
    }
  });

  it("R2 P1-3, P1-5 & P2-6: batch epoch change keeps in-flight claim without old-epoch cancel event, reconnect survives closed thread, and clipboard fallback aborts uploadId", async () => {
    const mock = await startMockOrcaServer({ capabilities: ["pairing.device-key.v1"] });
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-r2extra-"));
    try {
      const creds = await runOrcaPairingHandshake(parseOrcaPairingInput(mock.makePairingUri()));
      saveOrcaPairingCredentials(tmpDir, creds);
      const bridge = await createOrcaBridgeBackend({ dataDir: tmpDir });
      try {
        const pushed: Array<{ type: string; fullReset?: boolean; pendingPermissions?: Array<{ requestId: string }>; events?: Array<{ kind: string }> }> = [];
        await bridge.subscribeThread("sess_1", 0, { clientId: "c1", send: (m) => pushed.push(m as never) });
        const sessSub = Array.from(mock.subscriptions.entries()).find(([, v]) => v.method === "agentSession.subscribe")!;
        // Claim apr_1@3 in-flight via permissionMediator directly to simulate concurrent reply across epoch switch
        const mediator = (bridge as unknown as { permissionMediator: { claim: (t: string, r: string) => { rollback: () => void } } }).permissionMediator;
        const claim = mediator.claim("sess_1", "apr_1@3");
        try {
          sessSub[1].send({
            batch: {
              cursor: { epoch: "ep_next", sequence: 1 },
              items: [{ itemId: "m_after", revision: 1, sequence: 1, observedAt: 5000, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "New epoch" }] } }],
            },
          });
          await new Promise((r) => setTimeout(r, 40));
          const resetMsg = pushed.find((m) => m.type === "sync_batch" && m.fullReset === true);
          assert.ok(resetMsg, "Expected fullReset sync_batch on batch epoch change");
          assert.ok(resetMsg.pendingPermissions?.some((p) => p.requestId === "apr_1@3"), "In-flight claimed permission must survive epoch reset");
          assert.equal(resetMsg.events?.some((e) => e.kind === "permission_resolved"), false, "Must not emit old-epoch permission_resolved into fresh timeline");
        } finally {
          claim.rollback();
        }
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await mock.close();
    }

    // R2 P2-6: clipboard.saveImageAsTempFile fallback after startImageUpload still calls clipboard.abortImageUpload
    const { uploadPromptImagesToOrca } = await import("../src/orca-attachments.js");
    const clipCalls: string[] = [];
    const fakeTransport = {
      async call(method: string) {
        clipCalls.push(method);
        if (method === "clipboard.startImageUpload") return { uploadId: "clip_orphan_1" };
        if (method === "clipboard.appendImageUploadChunk") {
          const { OrcaTransportError } = await import("../src/orca-transport.js");
          throw new OrcaTransportError("method_not_found", "unsupported");
        }
        if (method === "clipboard.saveImageAsTempFile") return "/tmp/fallback.png";
        if (method === "clipboard.abortImageUpload") return { aborted: true };
        throw new Error(`unexpected ${method}`);
      },
    } as unknown as OrcaTransport;
    const blocks = await uploadPromptImagesToOrca(fakeTransport, "s1", [{ mimeType: "image/png", data: Buffer.from("hi").toString("base64") }], []);
    assert.equal(blocks[0]?.path, "/tmp/fallback.png");
    assert.ok(clipCalls.includes("clipboard.abortImageUpload"), "Must abort orphaned uploadId after fallback");
  });

  it("Phase 2A-0 & 2A-2: real worktree.ps fields, resolution/plan/patch.head, resolvedByDevice perspectives, and dual plan+permission config", async () => {
    const { OrcaCatalogCache } = await import("../src/orca-catalog.js");
    const { buildSessionConfigSnapshot, normalizeQuestionAnswerValues, translateJournalItem } = await import("../src/orca-translator.js");

    const catalog = new OrcaCatalogCache();
    await catalog.refreshLightweight({
      call: async (method: string) => {
        if (method === "agentSession.agents") return { agents: [{ agent: "codex", capabilities: { rewind: false, compact: false, threadGoal: false, contextUsage: false, imagePrompts: false, steering: "queue", approvalEnforcement: "orca" } }] };
        if (method === "project.list") return [{ id: "p1", displayName: "Proj", sourceRepoIds: [] }];
        if (method === "repo.list") return [];
        if (method === "worktree.ps") {
          return {
            worktrees: [
              {
                worktreeId: "wt_root",
                path: "/repo",
                projectId: "p1",
                displayName: "Main",
                workspaceKind: "git",
                isPinned: true,
                lastActivityAt: 999,
                unread: true,
                linkedPR: { number: 7, state: "open", checksStatus: "passing", url: "https://github.com/org/repo/pull/7" },
              },
              {
                worktreeId: "wt_child",
                path: "/repo-child",
                projectId: "p1",
                parentWorktreeId: "wt_root",
                linkedPR: { number: 8, state: "draft", url: "javascript:alert(1)" },
              },
              {
                worktreeId: "wt_bot",
                path: "/bot",
                projectId: "p1",
                workspaceKind: "folder-workspace",
                botHome: true,
                displayName: "Helper Bot",
              },
              {
                worktreeId: "wt_archived",
                path: "/old",
                projectId: "p1",
                isArchived: true,
              },
              {
                worktreeId: "wt_dangling",
                path: "/dangling",
                projectId: "p1",
                parentWorktreeId: "wt_archived",
              },
            ],
          };
        }
        if (method === "folderWorkspace.list") {
          return { folderWorkspaces: [{ id: "wt_bot", folderPath: "/bot", name: "Helper Bot", isArchived: false, botHome: true }] };
        }
        if (method === "session.tabs.listAll") {
          return {
            snapshots: [
              { worktree: "id:wt_bot", activeTabId: "t_home", tabs: [{ tabId: "t_home", sessionId: "s_home", kind: "agent-session", agent: "codex" }] },
              { worktree: "id:wt_root", activeTabId: "t_work", tabs: [{ tabId: "t_work", sessionId: "s_work", kind: "agent-session", agent: "codex" }] },
            ],
          };
        }
        return {};
      },
    } as never);

    catalog.applyStatusEvent({ sessionId: "s_home", status: "working", conversationName: "Home Chat", keepRunningOnClose: true, updatedAt: 200 });
    catalog.applyStatusEvent({ sessionId: "s_work", status: "attention", latestPrompt: { text: "Fix build" }, updatedAt: 300 });

    const { workspaces } = catalog.listProjectsAndWorkspaces(true);
    const root = workspaces.find((w) => w.workspaceId === "wt_root");
    const child = workspaces.find((w) => w.workspaceId === "wt_child");
    const bot = workspaces.find((w) => w.workspaceId === "wt_bot");
    const dangling = workspaces.find((w) => w.workspaceId === "wt_dangling");
    assert.equal(root?.pinned, true);
    assert.equal(root?.updatedAt, 999);
    assert.equal(root?.unread, true);
    assert.equal(root?.reviewBadge?.url, "https://github.com/org/repo/pull/7");
    assert.equal(child?.parentWorkspaceId, "wt_root");
    assert.equal(child?.reviewBadge?.url, undefined, "Unsafe javascript: URL must be dropped");
    assert.equal(bot?.category, "assistant");
    assert.equal(bot?.kind, "directory");
    assert.equal(bot?.projectId, undefined, "Assistant workspace must not belong to code project");
    assert.equal(workspaces.filter((w) => w.workspaceId === "wt_bot" || w.workspaceId === "folder:wt_bot").length, 1);
    assert.equal(dangling?.parentWorkspaceId, undefined, "Archived parent reference must be omitted");

    const threads = catalog.listVisibleThreads(true);
    const home = threads.find((t) => t.threadId === "s_home");
    const work = threads.find((t) => t.threadId === "s_work");
    assert.equal(home?.status, "running");
    assert.equal(home?.title, "Home Chat");
    assert.equal(home?.isHomeThread, true);
    assert.equal(home?.workspaceCategory, "assistant");
    assert.equal(work?.status, "waiting_permission");
    assert.equal(work?.title, "Fix build");

    // Diff bounded payload { head }
    const diffRes = translateJournalItem(
      { itemId: "d1", revision: 1, sequence: 1, observedAt: 10, body: { kind: "diff", path: "a.ts", patch: { head: "--- a/a.ts\n+++ b/a.ts\n@@ -1 +1 @@\n-old\n+new\n", byteLength: 42, truncated: false } } },
      "s1",
      "seg_1",
      new Map(),
    );
    assert.equal(diffRes.events.length, 1);

    // Plan approval + desktop resolvedByDevice
    const planRes = translateJournalItem(
      {
        itemId: "p1",
        revision: 2,
        sequence: 2,
        observedAt: 20,
        body: {
          kind: "approval",
          subject: { kind: "plan" },
          title: "Plan review",
          resolution: { state: "resolved", selectedOptionId: "approve", resolvedBy: "local:desktop", resolvedByDevice: { kind: "named", name: "Workstation" } },
        },
      },
      "s1",
      "seg_1",
      new Map(),
    );
    assert.equal(planRes.events[0]?.payload.interactionType, "plan");
    assert.deepEqual(planRes.events[0]?.payload.resolvedByDevice, { kind: "desktop", name: "Workstation" });
    assert.equal(planRes.events[0]?.payload.summaryLabel, "Approved plan");

    // Other device + current mobile + cancelCause
    const otherRes = translateJournalItem(
      {
        itemId: "a2",
        revision: 1,
        sequence: 3,
        observedAt: 30,
        body: {
          kind: "approval",
          resolution: { state: "cancelled", cancelCause: "dismissed", resolvedBy: "peer:2", resolvedByDevice: { kind: "named", name: "Tablet" } },
        },
      },
      "s1",
      "seg_1",
      new Map(),
    );
    assert.deepEqual(otherRes.events[0]?.payload.resolvedByDevice, { kind: "other", name: "Tablet" });
    assert.equal(otherRes.events[0]?.payload.summaryLabel, "Dismissed");

    const mobileRes = translateJournalItem(
      {
        itemId: "a3",
        revision: 1,
        sequence: 4,
        observedAt: 40,
        body: { kind: "approval", resolution: { state: "resolved", resolvedByDevice: { kind: "current" } } },
      },
      "s1",
      "seg_1",
      new Map(),
    );
    assert.deepEqual(mobileRes.events[0]?.payload.resolvedByDevice, { kind: "mobile" });

    // Dual plan + permission config snapshot (no duplicate "plan" in permission_mode)
    const cfgSnap = buildSessionConfigSnapshot({
      models: [{ id: "m1", label: "M1", isDefault: true }],
      current: { model: "m1", interactionMode: "plan", permissionMode: "default", reportedPermissionMode: "ask" },
    });
    const planOpt = cfgSnap.configOptions.find((o) => o.category === "plan");
    const permOpt = cfgSnap.configOptions.find((o) => o.category === "permission");
    assert.ok(planOpt);
    assert.ok(permOpt);
    assert.equal(planOpt.currentValue, "plan");
    assert.deepEqual(
      permOpt.options.map((o) => o.value).slice(0, 5),
      ["ask", "accept-edits", "auto", "full-access", "own"],
    );
    assert.equal(permOpt.options.some((o) => o.value === "default"), true);
    assert.equal(permOpt.options.some((o) => o.value === "plan"), false);

    // Question optionId normalization fallback
    const mapped = normalizeQuestionAnswerValues(
      {
        requestId: "q1@1",
        threadId: "s1",
        segmentId: "seg_1",
        title: "Q",
        options: [],
        createdAt: 1,
        questions: [{ id: "q1", question: "Pick", options: [{ optionId: "opt_fast", label: "Fast mode" }] }],
      },
      { q1: "Fast mode" },
    );
    assert.deepEqual(mapped, { q1: "opt_fast" });
  });

  it("P1-3, P1-5, P1-6, P1-7, P2-1, P2-2 & P2-3: plan reject receipt, parent cycles/botHome, duplicate resolved dedup, renameThread conversationName, folder guard & integer PR number", async () => {
    const { OrcaCatalogCache } = await import("../src/orca-catalog.js");
    const { buildLocalReceiptMeta, translateJournalItem } = await import("../src/orca-translator.js");
    const { handleJournalStreamEvent } = await import("../src/orca-stream.js");
    const { OrcaTextAppendReader } = await import("../src/orca-translator.js");
    const { BridgePermissionMediator, BridgeThreadTimeline } = await import("@kiteon/bridge-sdk");

    // P1-5: Plan reject must NOT say "Approved plan"
    const localPlanReject = buildLocalReceiptMeta({
      pending: {
        requestId: "p1@1",
        threadId: "s1",
        segmentId: "seg_1",
        title: "Plan",
        interactionType: "plan",
        options: [
          { optionId: "allow_once", name: "Approve plan", kind: "allow_once" },
          { optionId: "reject_once", name: "Reject plan", kind: "reject_once" },
        ],
        createdAt: 1,
      },
      isQuestion: false,
      outcome: "selected",
      optionId: "reject_once",
    });
    assert.equal(localPlanReject.summaryLabel, "Reject plan");

    const remotePlanReject = translateJournalItem(
      {
        itemId: "p2",
        revision: 2,
        sequence: 1,
        observedAt: 10,
        body: {
          kind: "approval",
          subject: { kind: "plan" },
          resolution: { state: "resolved", selectedOptionId: "reject_once", resolvedBy: "local:desk", resolvedByDevice: { kind: "named", name: "  Dev\x00Box  " } },
        },
      },
      "s1",
      "seg_1",
      new Map(),
    );
    assert.equal(remotePlanReject.events[0]?.payload.summaryLabel, "Reject");
    assert.deepEqual(remotePlanReject.events[0]?.payload.resolvedByDevice, { kind: "desktop", name: "DevBox" });

    const remotePlanCustomReject = translateJournalItem(
      {
        itemId: "p3",
        revision: 2,
        sequence: 2,
        observedAt: 11,
        body: {
          kind: "approval",
          subject: { kind: "plan" },
          resolution: { state: "resolved", selectedOptionId: "deny_custom" },
        },
      },
      "s1",
      "seg_1",
      new Map(),
    );
    assert.equal(remotePlanCustomReject.events[0]?.payload.summaryLabel, "Rejected plan");

    // P1-6 & P2-2 #4 & P2-3: 2-node/3-node cycles, botHome parent ref, decimal/negative PR/MR, dirtyCount pruning
    const catalog = new OrcaCatalogCache();
    catalog.dirtyCountByWorktreeId.set("wt_gone", 9);
    await catalog.refreshLightweight({
      call: async (method: string) => {
        if (method === "worktree.ps") {
          return {
            worktrees: [
              { worktreeId: "c1", path: "/c1", parentWorktreeId: "c2" },
              { worktreeId: "c2", path: "/c2", parentWorktreeId: "c1" },
              { worktreeId: "t1", path: "/t1", parentWorktreeId: "t2" },
              { worktreeId: "t2", path: "/t2", parentWorktreeId: "t3" },
              { worktreeId: "t3", path: "/t3", parentWorktreeId: "t1" },
              { worktreeId: "bot_p", path: "/bot", botHome: true, workspaceKind: "folder-workspace" },
              { worktreeId: "child_of_bot", path: "/cb", parentWorktreeId: "bot_p", linkedPR: { number: 3.5, state: "open" }, linkedGitLabMR: -2 },
            ],
          };
        }
        return {};
      },
    } as never);
    assert.equal(catalog.dirtyCountByWorktreeId.has("wt_gone"), false);
    const wsList = catalog.listProjectsAndWorkspaces(true).workspaces;
    assert.equal(wsList.find((w) => w.workspaceId === "c1")?.parentWorkspaceId, undefined);
    assert.equal(wsList.find((w) => w.workspaceId === "t1")?.parentWorkspaceId, undefined);
    assert.equal(wsList.find((w) => w.workspaceId === "child_of_bot")?.parentWorkspaceId, undefined);
    assert.equal(wsList.find((w) => w.workspaceId === "child_of_bot")?.reviewBadge, undefined);

    // P1-7: Remote double push & local double echo emit only 1 permission_resolved receipt
    const pushed: Array<{ event?: { kind: string } }> = [];
    const threadState = {
      threadId: "s1",
      timeline: new BridgeThreadTimeline({ syncEpochPrefix: "orca" }),
      subscribers: new Set([{ clientId: "c1", send: (m: unknown) => pushed.push(m as never) }]),
      attachGeneration: 0,
      desyncResubscribeAttempts: 0,
      textAppendReader: new OrcaTextAppendReader(),
      toolOutputAppendEnabled: false,
      previousTextByItemId: new Map<string, string>(),
      pendingPermissions: new Map(),
      activePermissionRequestIdByItemId: new Map<string, string>(),
      resolvedPermissionRequestIdByItemId: new Map<string, string>(),
      pendingDesyncReset: false,
      config: { configOptions: [], availableCommands: [] },
      queueState: createOrcaThreadQueueState(),
      asyncQuestion: null,
    };
    const deps = {
      permissionMediator: new BridgePermissionMediator(),
      buildThreadSummary: () => ({ threadId: "s1", title: "S1", cwd: "", activeSegmentId: "seg_1", activeEngineId: "codex", status: "idle" as const, latestSeq: 0, createdAt: 1, updatedAt: 1 }),
      buildSegments: () => [],
      requestResubscribe: () => {},
    };
    handleJournalStreamEvent(threadState, { batch: { cursor: { epoch: "ep_1", sequence: 1 }, items: [{ itemId: "apr_dup", revision: 1, sequence: 1, observedAt: 10, body: { kind: "approval", status: "pending", options: [{ optionId: "allow", label: "Allow", kind: "allow_once" }] } }] } }, deps);
    handleJournalStreamEvent(threadState, { batch: { cursor: { epoch: "ep_1", sequence: 2 }, items: [{ itemId: "apr_dup", revision: 2, sequence: 2, observedAt: 20, body: { kind: "approval", resolution: { state: "resolved", selectedOptionId: "allow" } } }] } }, deps);
    handleJournalStreamEvent(threadState, { batch: { cursor: { epoch: "ep_1", sequence: 3 }, items: [{ itemId: "apr_dup", revision: 3, sequence: 3, observedAt: 30, body: { kind: "approval", resolution: { state: "resolved", selectedOptionId: "allow" } } }] } }, deps);
    assert.equal(pushed.filter((p) => p.event?.kind === "permission_resolved").length, 1);

    // P2-1 & P1-3 on real OrcaBridgeBackend (folder guard & renameThread conversationName)
    const mock = await startMockOrcaServer();
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-p2a-fixes-"));
    try {
      const creds = await runOrcaPairingHandshake(parseOrcaPairingInput(mock.makePairingUri()));
      saveOrcaPairingCredentials(tmpDir, creds);
      const bridge = await createOrcaBridgeBackend({ dataDir: tmpDir });
      try {
        await assert.rejects(() => bridge.renameWorkspace("id:folder:fld_1", "X"), (e: { code?: string }) => e.code === "UNSUPPORTED_IN_BRIDGE");
        await assert.rejects(() => bridge.archiveWorkspace("id:folder:fld_1"), (e: { code?: string }) => e.code === "UNSUPPORTED_IN_BRIDGE");
        await assert.rejects(() => bridge.renameWorkspace("wt_bot", "X"), (e: { code?: string }) => e.code === "UNSUPPORTED_IN_BRIDGE");
        const stMap = (bridge as unknown as { catalog: { statusBySessionId: Map<string, Record<string, unknown>> } }).catalog.statusBySessionId;
        stMap.set("sess_1", { sessionId: "sess_1", conversationName: "Old Name", title: "Old Name" });
        const renamed = await bridge.renameThread("sess_1", "New Name");
        assert.equal(renamed.title, "New Name");
        assert.equal(stMap.get("sess_1")?.conversationName, "New Name");
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await mock.close();
    }
  });
});
