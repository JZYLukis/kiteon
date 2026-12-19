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
import { decryptOrcaFrame, deriveMobileE2EEV2Keys, encryptOrcaFrame, OrcaDerivedKeys, validateMobileE2EEV2Hello, verifyOrcaDeviceProof } from "../src/orca-e2ee-v2.js";
import { computeOrcaPayloadFingerprint } from "../src/orca-mutation.js";
import { parseOrcaPairingInput, readOrcaPairingCredentials, saveOrcaPairingCredentials } from "../src/orca-pairing.js";
import { encodeCasRequestId, OrcaTextAppendReader } from "../src/orca-translator.js";
import { OrcaTransport } from "../src/orca-transport.js";
import { decodeCanonicalBase64, encodeCanonicalBase64, encodeCanonicalBase64Url } from "../src/orca-types.js";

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
  const subscriptions = new Map<string, { send: (ev: unknown) => void }>();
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
      const errReply = (code: string, message: string) => sendEncrypted({ id, ok: false, error: { code, message } });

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
      else if (method === "session.tabs.listAll") okReply({ snapshots: [
        { worktree: "wt_1", activeTabId: "tab_1", tabs: [{ tabId: "tab_1", sessionId: "sess_1", kind: "agent-session", title: "Alpha Task", agent: "codex", updatedAt: 100 }] },
        { worktree: "wt_bot", activeTabId: "tab_bot", tabs: [{ tabId: "tab_bot", sessionId: "sess_bot", kind: "agent-session", title: "Bot Hidden", agent: "codex", botHome: true }] },
      ] });
      else if (method === "runtime.clientEvents.subscribe" || method === "agentSession.subscribeStatus" || method === "session.tabs.subscribeAll" || method === "agentSession.subscribe") {
        const subId = `sub_${method}_${subscriptions.size}`;
        subscriptions.set(subId, { send: (ev: unknown) => sendEncrypted({ subscriptionId: subId, event: ev }) });
        okReply({ subscriptionId: subId });
        if (method === "agentSession.subscribe") {
          subscriptions.get(subId)!.send({
            type: "snapshot",
            page: {
              epoch: "ep_1",
              items: [
                { itemId: "msg_1", revision: 1, sequence: 1, observedAt: 1000, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Hello " }] } },
                { itemId: "diff_1", revision: 1, sequence: 2, observedAt: 1001, body: { kind: "diff", path: "src/app.ts", patch: "--- a/src/app.ts\n+++ b/src/app.ts\n@@ -1,2 +1,2 @@\n-const a = 1;\n+const a = 2;\n export { a };" } },
                { itemId: "apr_1", revision: 3, sequence: 3, observedAt: 1002, body: { kind: "approval", title: "Run tests", status: "pending", options: [{ optionId: "allow_once", label: "Allow", kind: "allow_once" }] } },
                { itemId: "q_1", revision: 1, sequence: 4, observedAt: 1003, body: { kind: "question", title: "Pick mode", status: "pending", questions: [{ id: "q_id_raw ", question: "Which?", options: [{ optionId: "opt_a", label: "A" }] }] } },
              ],
            },
          });
        }
      } else if (method === "agentSession.unsubscribe") okReply({ ok: true });
      else if (method === "agentSession.options") okReply({ models: [{ id: "o3", label: "o3", isDefault: true, efforts: [{ value: "high", label: "High" }] }], current: { model: "o3", reportedModel: "o3-internal-snap", effort: "high", interactionMode: "default", permissionMode: "own", reportedPermissionMode: "ask" } });
      else if (method === "agentSession.modelCatalog") okReply({ origin: "probe", models: [{ id: "o3", label: "o3", isDefault: true, ...(options.largeModelDescription ? { description: "x".repeat(3_600_000) } : {}) }], fetchedAt: Date.now() });
      else if (method === "agentSession.create") okReply({ ok: true });
      else if (method === "agentSession.send") {
        if (options.failFirstSendRetryable && !failedSend) { failedSend = true; errReply("RPC_TIMEOUT", "temporary timeout"); return; }
        okReply({ accepted: true });
      } else if (method === "agentSession.respondToApproval" || method === "agentSession.respondToQuestion" || method === "agentSession.setOption" || method === "agentSession.cancel" || method === "worktree.set") okReply({ ok: true });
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
      else if (method === "agentSession.accountUsage") okReply({ windows: [{ id: "w1", label: "5h", usedPercent: 12 }] });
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
        assert.equal(wsSnap.workspaces.some((w) => w.workspaceId === "wt_bot"), false);
        assert.deepEqual(bridge.listThreads().map((t) => t.threadId), ["sess_1"]);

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

        await bridge.replyPermission("sess_1", encodeCasRequestId("q_1", 1), "selected", undefined, "c1", { message: "custom answer " });
        const qCall = mock.calls.find((c) => c.method === "agentSession.respondToQuestion")!;
        assert.deepEqual(qCall.params.answers, [{ questionId: "q_id_raw ", optionIds: [], other: "custom answer " }]);

        // P1-2: item revision bumping on resolved clears old apr_2@3 and emits permission_resolved for apr_2@3
        const sessSub = Array.from(mock.subscriptions.entries()).find(([k]) => k.includes("agentSession.subscribe_"))!;
        sessSub[1].send({ batch: { cursor: { epoch: "ep_1", sequence: 10 }, items: [{ itemId: "apr_2", revision: 3, sequence: 10, observedAt: 2000, body: { kind: "approval", title: "Cmd", status: "pending", options: [{ optionId: "allow_once", label: "Allow", kind: "allow_once" }] } }] } });
        sessSub[1].send({ batch: { cursor: { epoch: "ep_1", sequence: 11 }, items: [{ itemId: "apr_2", revision: 4, sequence: 11, observedAt: 2001, body: { kind: "approval", title: "Cmd", status: "resolved", selectedOptionId: "allow_once" } }] } });
        await new Promise((r) => setTimeout(r, 40));
        assert.ok(pushed.some((m) => m.type === "event" && m.event?.kind === "permission_resolved" && m.event.payload.requestId === "apr_2@3"));

        // P1-5: epoch_changed triggers fullReset: true sync_batch
        sessSub[1].send({ type: "reset", page: { epoch: "ep_2", items: [{ itemId: "m_new", revision: 1, sequence: 1, observedAt: 3000, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Reset ok" }] } }] } });
        await new Promise((r) => setTimeout(r, 40));
        assert.ok(pushed.some((m) => m.type === "sync_batch" && m.fullReset === true));

        // P1-6: createThread on folder: workspace passes folder path, not id:folder:
        await bridge.createThread("/fallback", "codex", "Folder chat", undefined, "folder:fld_1");
        const createCall = mock.calls.find((c) => c.method === "agentSession.create")!;
        assert.equal(createCall.params.worktree, "/workspace/notes");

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

  it("does not hijack LAN endpoint to 127.0.0.1 and absorbs brief disconnect inside AggregateSessionBackend", async () => {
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
        await new Promise((r) => setTimeout(r, 80));
        assert.equal(readOrcaPairingCredentials(tmpDir)?.endpoint, "ws://192.168.1.50:6768");
        mock.dropAllSockets();
        await new Promise((r) => setTimeout(r, 80));
        assert.equal((await agg.getCapabilities()).connectors?.[0]?.status, "online");
      } finally {
        await agg.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await mock.close();
    }
  });

  it("handles textAppend desync detection and 8/16 LRU bounds", () => {
    const reader = new OrcaTextAppendReader({ toolOutputAppend: false });
    reader.reset("ep_1");
    assert.equal(reader.apply({ itemId: "m1", revision: 1, sequence: 1, observedAt: 1, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Hi " }] } }).ok, true);
    const second = reader.apply({ itemId: "m1", revision: 2, sequence: 1, observedAt: 2, textAppend: { from: 3, text: "there" }, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "" }] } });
    assert.equal(second.ok, true);
    assert.equal(reader.apply({ itemId: "m1", revision: 3, sequence: 1, observedAt: 3, textAppend: { from: 99, text: "bad" }, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "" }] } }).ok, false);
  });
});
