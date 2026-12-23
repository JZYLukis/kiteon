import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { BridgePermissionMediator, BridgeThreadTimeline } from "@kiteon/bridge-sdk";
import nacl from "tweetnacl";
import { WebSocketServer } from "ws";
import { uploadPromptImagesToOrca } from "../src/orca-attachments.js";
import { createOrcaBridgeBackend, OrcaBridgeBackend, runOrcaPairingHandshake } from "../src/orca-bridge.js";
import { OrcaCatalogCache } from "../src/orca-catalog.js";
import {
  decryptOrcaFrame,
  deriveMobileE2EEV2Keys,
  encryptOrcaFrame,
  OrcaDerivedKeys,
  validateMobileE2EEV2Hello,
} from "../src/orca-e2ee-v2.js";
import { buildSendEnvelope, computeOrcaPayloadFingerprint } from "../src/orca-mutation.js";
import { parseOrcaPairingInput, saveOrcaPairingCredentials } from "../src/orca-pairing.js";
import { buildServerQueueSnapshot, createOrcaThreadQueueState } from "../src/orca-queue.js";
import { assertOrcaMutationAccepted, mapOrcaBridgeError } from "../src/orca-rpc-helpers.js";
import { BridgedOrcaThread, handleJournalStreamEvent } from "../src/orca-stream.js";
import { OrcaTextAppendReader } from "../src/orca-translator.js";
import { ORCA_MAX_INBOUND_FRAME_BYTES, OrcaTransport, OrcaTransportError } from "../src/orca-transport.js";
import { decodeCanonicalBase64, encodeCanonicalBase64, encodeCanonicalBase64Url, isPlainObject } from "../src/orca-types.js";

async function startStrictR1MockServer(opts: {
  refuseMutations?: boolean;
  refuseSendUnknown?: boolean;
  failStatusProbeOnce?: boolean;
  registryUnavailableOnce?: boolean;
  diffRawBytes?: number;
} = {}) {
  const desktopKp = nacl.box.keyPair();
  const hostPubB64 = encodeCanonicalBase64(desktopKp.publicKey);
  const deviceToken = "tok_r1_test";
  let statusCalls = 0;
  let regFailed = false;
  const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
  const subs = new Map<string, { send: (ev: unknown) => void }>();
  const sockets = new Set<{ close: (code?: number, reason?: string) => void }>();
  const wss = new WebSocketServer({ host: "127.0.0.1", port: 0, maxPayload: 24 * 1024 * 1024 });
  await new Promise<void>((r) => wss.once("listening", r));
  const addr = wss.address() as { port: number };
  const url = `ws://127.0.0.1:${addr.port}`;

  wss.on("connection", (ws) => {
    sockets.add(ws);
    ws.on("close", () => sockets.delete(ws));
    let keys: OrcaDerivedKeys | null = null;
    let authed = false;
    let sendCounter = 0n;
    let recvCounter = 0n;
    const sendEnc = (obj: Record<string, unknown>) => {
      if (!keys) return;
      const wire = encryptOrcaFrame(keys, "desktop-to-mobile", "text", sendCounter++, Buffer.from(JSON.stringify(obj), "utf8"));
      ws.send(encodeCanonicalBase64(wire));
    };
    ws.on("message", (raw, isBin) => {
      if (!keys) {
        const hello = validateMobileE2EEV2Hello(JSON.parse(raw.toString("utf8")));
        if (!hello) { ws.close(4001, "Invalid hello"); return; }
        const desktopNonce = new Uint8Array(crypto.randomBytes(32));
        const selectedCipher = hello.capabilities.ciphers?.includes("aes-256-gcm") ? ("aes-256-gcm" as const) : undefined;
        const ready = {
          type: "e2ee_ready" as const, v: 2 as const, desktopPublicKeyB64: hostPubB64,
          clientNonceB64: hello.clientNonceB64, desktopNonceB64: encodeCanonicalBase64(desktopNonce),
          selection: { framing: 2 as const, payloadKinds: ["text", "binary"] as ["text", "binary"], ...(selectedCipher ? { cipher: selectedCipher } : {}) },
          context: hello.context,
        };
        keys = deriveMobileE2EEV2Keys({ hello, ready }, decodeCanonicalBase64(hello.clientPublicKeyB64, 32)!, desktopKp.secretKey);
        ws.send(JSON.stringify(ready));
        return;
      }
      assert.equal(isBin, false);
      const wire = decodeCanonicalBase64(raw.toString("utf8"));
      assert.ok(wire);
      const plain = decryptOrcaFrame(keys, "mobile-to-desktop", "text", recvCounter++, wire);
      if (!plain) return;
      const msg = JSON.parse(Buffer.from(plain).toString("utf8")) as Record<string, unknown>;
      if (!authed) {
        if (opts.registryUnavailableOnce && !regFailed && msg.type === "e2ee_auth") {
          regFailed = true;
          sendEnc({ type: "e2ee_error", error: { code: "registry_unavailable", message: "Registry busy" } });
          return;
        }
        authed = true;
        sendEnc({ type: "e2ee_authenticated", v: 2, transcriptHashB64: keys.transcriptHashB64 });
        return;
      }
      const id = String(msg.id);
      const method = String(msg.method);
      const params = isPlainObject(msg.params) ? msg.params : {};
      calls.push({ method, params });
      const ok = (result: unknown) => sendEnc({ id, ok: true, result });
      const err = (code: string, message: string) => sendEnc({ id, ok: false, error: { code, message } });

      if (method === "status.get") {
        statusCalls += 1;
        if (opts.failStatusProbeOnce && statusCalls === 1) {
          err("transient_error", "temporary status hiccup");
          return;
        }
        ok({
          protocolVersion: 2,
          capabilities: [
            "pairing.e2ee-v2-aes256gcm.v1",
            "agent-session.attachments.v1",
            "agent-session.attachments.phone.v1",
            "agent-session.queued-messages.v2",
            "agent-session.skip-async-questions.v1",
          ],
        });
      } else if (method === "pairing.registerDeviceKey") {
        ok({ deviceId: "dev_r1", credentialRevision: 1 });
      } else if (method === "agentSession.agents") {
        ok({ agents: [{ agent: "codex", capabilities: { rewind: false, compact: false, threadGoal: false, contextUsage: false, imagePrompts: true, steering: "queue", approvalEnforcement: "orca" } }] });
      } else if (method === "project.list") {
        ok([{ id: "proj_1", displayName: "Repo One", sourceRepoIds: ["repo_1"] }]);
      } else if (method === "repo.list") {
        ok([{ id: "repo_1", path: "/srv/repo-one", displayName: "Repo One" }]);
      } else if (method === "worktree.ps") {
        ok({ worktrees: [{ worktreeId: "wt_1", path: "/srv/repo-one", repoId: "repo_1", projectId: "proj_1", displayName: "Main", workspaceKind: "git" }] });
      } else if (method === "folderWorkspace.list") {
        ok({ folderWorkspaces: [] });
      } else if (method === "runtime.clientCapabilities.update") {
        ok({ ok: true });
      } else if (method === "session.tabs.listAll") {
        ok({ authoritative: true, snapshots: [{ worktree: "id:wt_1", tabs: [{ id: "tab_1", sessionId: "sess_1", type: "agent-session", title: "Alpha", agent: "codex", isActive: true }] }] });
      } else if (method === "agentSession.modelCatalog") {
        ok({ origin: "probe", models: [{ id: "m1", label: "M1", isDefault: true }] });
      } else if (method === "agentSession.options") {
        ok({ models: [{ id: "m1", label: "M1", isDefault: true }], current: { model: "m1", permissionMode: "ask" }, steering: "inject" });
      } else if (method === "agentSession.accountUsage") {
        if (typeof params.sessionId !== "string" || "provider" in params) { err("invalid_params", "accountUsage requires { sessionId }"); return; }
        ok({ windows: [{ id: "w1", label: "5h", usedPercent: 10 }] });
      } else if (method === "pairing.getDirectEndpoints") {
        ok({ endpoints: [url] });
      } else if (method === "worktree.create") {
        if (typeof params.repo !== "string" || !params.repo || "projectId" in params || "displayName" in params || "branchName" in params) {
          err("invalid_params", "Bad WorktreeCreate params"); return;
        }
        ok({ id: "wt_created", path: "/srv/repo-wt", displayName: params.name });
      } else if (method === "agentSession.unsubscribe") {
        if (typeof params.sessionId !== "string" || !params.sessionId || typeof params.subscriptionId !== "string") {
          err("invalid_params", "Missing sessionId/subscriptionId"); return;
        }
        ok({ ok: true });
      } else if (method === "session.tabs.unsubscribeAll" || method === "runtime.clientEvents.unsubscribe") {
        ok({ ok: true });
      } else if (method === "agentSession.subscribe" || method === "agentSession.subscribeStatus" || method === "session.tabs.subscribeAll" || method === "runtime.clientEvents.subscribe") {
        const subId = `sub_${method}_${subs.size}`;
        subs.set(subId, { send: (ev) => sendEnc({ id, ok: true, streaming: true, result: ev }) });
        if (method === "runtime.clientEvents.subscribe") {
          sendEnc({ id, ok: true, streaming: true, result: { type: "ready", subscriptionId: subId, snapshot: {} } });
        } else if (method === "session.tabs.subscribeAll") {
          sendEnc({ id, ok: true, streaming: true, result: { type: "snapshots", authoritative: true, snapshots: [{ worktree: "id:wt_1", tabs: [{ id: "tab_1", sessionId: "sess_1", type: "agent-session", title: "Alpha", agent: "codex", isActive: true }] }] } });
        } else if (method === "agentSession.subscribeStatus") {
          sendEnc({ id, ok: true, streaming: true, result: { type: "snapshot", sessions: [], conversationNames: [] } });
          sendEnc({ id, ok: true, streaming: true, result: { type: "snapshot", sessions: [] } });
        } else {
          sendEnc({ id, ok: true, streaming: true, result: { type: "snapshot", page: { epoch: "ep_r1", items: [], liveCursor: { epoch: "ep_r1", sequence: 0 }, hasOlder: false } } });
        }
      } else if (method === "agentSession.send") {
        const body = isPlainObject(params.body) ? params.body : undefined;
        if (!body || body.kind !== "message" || body.role !== "user" || !Array.isArray(body.blocks) || body.blocks.length === 0) {
          err("invalid_params", "Missing kind/role"); return;
        }
        if (opts.refuseSendUnknown) { ok({ ok: false, refusal: { code: "agent_session_operation_unknown", message: "Outcome unknown" } }); return; }
        if (opts.refuseMutations) { ok({ ok: false, refusal: { code: "session_closed", message: "Session closed" } }); return; }
        ok({ ok: true });
      } else if (method === "agentSession.respondToApproval" || method === "agentSession.respondToQuestion") {
        if (opts.refuseMutations) { ok({ ok: false, refusal: { code: "revision_conflict", message: "Approval revision conflict" } }); return; }
        ok({ ok: true });
      } else if (method === "agentSession.create" || method === "agentSession.cancel" || method === "agentSession.setOption") {
        if (opts.refuseMutations) { ok({ ok: false, refusal: { code: "refused", message: `Refused ${method}` } }); return; }
        ok({ ok: true });
      } else if (method === "git.diff") {
        const sz = opts.diffRawBytes ?? 16;
        ok({ kind: "text", originalContent: "a", modifiedContent: "b".repeat(sz) });
      } else {
        ok({ ok: true });
      }
    });
  });

  const makeUri = () =>
    `orca://pair?code=${encodeCanonicalBase64Url(Buffer.from(JSON.stringify({ v: 2, endpoint: url, publicKeyB64: hostPubB64, deviceToken }), "utf8"))}`;
  return {
    url, calls, subs, makeUri,
    dropAll: () => { for (const s of sockets) s.close(1012, "drop"); },
    close: () => new Promise<void>((r) => wss.close(() => r())),
  };
}

describe("Orca Remediation R1 strict regressions", () => {
  it("P0-1 & P0-2: send body includes kind/role and fingerprint; image-ref omits mimeType/name", async () => {
    const blocks = await uploadPromptImagesToOrca(
      {
        call: async (m: string) => {
          if (m === "agentSessionAttachment.uploadStart") return { uploadId: "u1" };
          if (m === "agentSessionAttachment.uploadCommit") return { path: "/tmp/u1.png", name: "shot.png" };
          return { ok: true };
        },
      } as unknown as OrcaTransport,
      "sess_1",
      [{ mimeType: "image/png", data: Buffer.from("png").toString("base64") }],
      ["agent-session.attachments.v1", "agent-session.attachments.phone.v1"],
    );
    assert.deepEqual(blocks[0], { type: "image-ref", path: "/tmp/u1.png", alt: "shot.png" });
    assert.equal("mimeType" in blocks[0]!, false);
    assert.equal("name" in blocks[0]!, false);

    const body = { kind: "message", role: "user", blocks: [{ type: "text", text: "hi" }, blocks[0]] };
    const env = buildSendEnvelope("sess_1", body, {}, "1700000000000-0123456789abcdef0123456789abcdef");
    assert.equal(env.payloadFingerprint, computeOrcaPayloadFingerprint("agentSession.send", "sess_1", { body }));
  });

  it("P0-4: createOrcaBridgeBackend shuts down cleanly when start() fails (no leaked reconnect timer)", async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-p04-"));
    try {
      const host = nacl.box.keyPair();
      saveOrcaPairingCredentials(dir, {
        version: 1, v: 2, endpoint: "ws://127.0.0.1:1", endpointKind: "loopback",
        hostPublicKeyB64: encodeCanonicalBase64(host.publicKey), hostKeyFingerprint: "0000:0000",
        authKind: "token", deviceToken: "tok", hasRelay: false, preferredCipher: "xsalsa20-poly1305",
        v2Latched: true, pairedAt: Date.now(), updatedAt: Date.now(),
      });
      let wsAttempts = 0;
      await assert.rejects(() =>
        createOrcaBridgeBackend({
          dataDir: dir,
          webSocketFactory: () => {
            wsAttempts += 1;
            const handlers = new Map<string, Array<(...a: unknown[]) => void>>();
            const emit = (ev: string, ...args: unknown[]) => { for (const fn of handlers.get(ev) ?? []) fn(...args); };
            setTimeout(() => { emit("error", new Error("ECONNREFUSED")); emit("close", 1006, Buffer.from("refused")); }, 5);
            return {
              send: () => {},
              close: () => {},
              on: (ev: string, fn: (...a: unknown[]) => void) => { handlers.set(ev, [...(handlers.get(ev) ?? []), fn]); },
            } as never;
          },
        }),
      );
      await new Promise((r) => setTimeout(r, 650));
      assert.equal(wsAttempts, 1, "Failed start() must shut down transport and prevent reconnect timer leak");
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it("P0-5: mutation refusals throw explicit errors, never remove pendingPermissions, never mark unknown as committed", async () => {
    assert.throws(
      () => assertOrcaMutationAccepted("agentSession.respondToApproval", { ok: false, refusal: { code: "revision_conflict", message: "stale rev" } }, { permission: true }),
      (e: { code?: string; isRpcError?: boolean }) => e.code === "PERMISSION_STALE" && e.isRpcError === true,
    );

    const mock = await startStrictR1MockServer({ refuseMutations: true });
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-p05-"));
    try {
      saveOrcaPairingCredentials(dir, await runOrcaPairingHandshake(parseOrcaPairingInput(mock.makeUri())));
      const bridge = await createOrcaBridgeBackend({ dataDir: dir });
      try {
        await assert.rejects(() => bridge.sendPrompt("sess_1", "hi", "cm_ref"), (e: { code?: string }) => e.code === "ORCA_MUTATION_REFUSED");
        await assert.rejects(() => bridge.cancelTurn("sess_1"), (e: { code?: string }) => e.code === "ORCA_MUTATION_REFUSED");
        await assert.rejects(() => bridge.setConfigOption("sess_1", "permissionMode", "auto"), (e: { code?: string }) => e.code === "ORCA_MUTATION_REFUSED");
        await assert.rejects(() => bridge.createThread("/srv/repo-one", "codex"), (e: { code?: string }) => e.code === "ORCA_MUTATION_REFUSED");
        await assert.rejects(() => bridge.replyPermission("sess_1", "apr_1@1", "selected", "allow", "c1"), (e: { code?: string }) => e.code === "PERMISSION_STALE");
        const ops = (bridge as unknown as { operations: { getStatus: (id: string, sid: string) => string | undefined } }).operations;
        assert.notEqual(ops.getStatus("cm_ref", "sess_1"), "committed");
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
      await mock.close();
    }

    const mockUnk = await startStrictR1MockServer({ refuseSendUnknown: true });
    const dirUnk = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-p05-unk-"));
    try {
      saveOrcaPairingCredentials(dirUnk, await runOrcaPairingHandshake(parseOrcaPairingInput(mockUnk.makeUri())));
      const bridge = await createOrcaBridgeBackend({ dataDir: dirUnk });
      try {
        await assert.rejects(() => bridge.sendPrompt("sess_1", "hi", "cm_unk"), (e: { code?: string }) => e.code === "agent_session_operation_unknown");
        const ops = (bridge as unknown as { operations: { getStatus: (id: string, sid: string) => string | undefined } }).operations;
        assert.equal(ops.getStatus("cm_unk", "sess_1"), "unknown");
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(dirUnk, { recursive: true, force: true });
      await mockUnk.close();
    }
  });

  it("P1-B1..B8: 6.5 MiB WS diff, worktree.create repo, accountUsage sessionId, broadcast + reconnect, sync_batch asyncQuestion: null", async () => {
    assert.ok(ORCA_MAX_INBOUND_FRAME_BYTES >= 16 * 1024 * 1024);
    const mock = await startStrictR1MockServer({ diffRawBytes: 6.5 * 1024 * 1024 });
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-p1-"));
    try {
      saveOrcaPairingCredentials(dir, await runOrcaPairingHandshake(parseOrcaPairingInput(mock.makeUri())));
      const bridge = await createOrcaBridgeBackend({ dataDir: dir });
      try {
        const events: Array<{ type: string }> = [];
        bridge.registerConnection({ clientId: "c1", send: (m) => events.push(m as { type: string }) });

        const diffRes = await bridge.getWorkspaceFileDiff({ workspaceId: "wt_1", path: "big.txt" });
        assert.equal(diffRes.kind, "text");
        assert.equal(bridge.getConnectionHealth().ok, true);

        await bridge.createWorkspace({ projectId: "proj_1", title: "Feat", branchName: "feat/x", kind: "worktree" });
        const wtCall = mock.calls.find((c) => c.method === "worktree.create");
        assert.deepEqual(wtCall?.params, { repo: "/srv/repo-one", name: "Feat", branchNameOverride: "feat/x" });

        const sub = { clientId: "c2", send: () => {} };
        const batch = await bridge.subscribeThread("sess_1", 0, sub);
        assert.equal("asyncQuestion" in batch, true);
        assert.equal(batch.asyncQuestion, null);

        bridge.unsubscribeThread("sess_1", sub);
        await new Promise((r) => setTimeout(r, 30));
        const unsubCall = mock.calls.find((c) => c.method === "agentSession.unsubscribe");
        assert.equal(unsubCall?.params.sessionId, "sess_1");

        assert.ok(events.some((e) => e.type === "workspaces_updated"));
        events.length = 0;
        mock.dropAll();
        await new Promise((r) => setTimeout(r, 900));
        assert.ok(events.some((e) => e.type === "engines_updated"));
        assert.ok(events.some((e) => e.type === "workspaces_updated"));
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
      await mock.close();
    }
  });

  it("P1-B6 & P2: registry_unavailable non-latching, steering priority, batch epoch reset, unpaired contract, RPC_TIMEOUT", async () => {
    assert.equal((mapOrcaBridgeError(new OrcaTransportError("RPC_TIMEOUT", "slow diff", true)) as { code?: string }).code, "RPC_TIMEOUT");
    const unpaired = new OrcaBridgeBackend({ dataDir: os.tmpdir(), allowUnpaired: true }, null);
    assert.equal(unpaired.getCapabilities().capabilities.sessionCrud.level, "unsupported");
    assert.deepEqual(unpaired.listWorkspaces(), { supported: false, projects: [], workspaces: [] });
    assert.equal(unpaired.listEngines().defaultEngineId, "");
    assert.deepEqual(await unpaired.getWorkspaceChanges({ workspaceId: "wt_1" }), { supported: false, entries: [] });
    await assert.rejects(() => unpaired.createWorkspace({ kind: "directory", title: "D" }), (e: Error) => !/Phase 1/i.test(e.message));

    const cat = new OrcaCatalogCache();
    cat.agents.set("codex", { agent: "codex", capabilities: { rewind: false, compact: false, threadGoal: false, contextUsage: false, imagePrompts: false, steering: "queue", approvalEnforcement: "orca" } });
    assert.equal(cat.getSteeringModeForSession("s1", "inject"), "inject");
    cat.statusBySessionId.set("s1", { sessionId: "s1", steering: "queue" });
    assert.equal(cat.getSteeringModeForSession("s1", "inject"), "queue");

    const qState = createOrcaThreadQueueState();
    qState.orderedMessageIds.push("m1");
    qState.rawCardsById.set("m1", { messageId: "m1", text: "hi", pausedReason: "stopped" });
    assert.equal(buildServerQueueSnapshot(qState, { isRunning: true }).items[0]?.paused, true);

    const th: BridgedOrcaThread = {
      threadId: "s1", timeline: new BridgeThreadTimeline({ syncEpochPrefix: "orca" }), subscribers: new Set(),
      attachGeneration: 0, desyncResubscribeAttempts: 0, textAppendReader: new OrcaTextAppendReader(),
      toolOutputAppendEnabled: false, previousTextByItemId: new Map(), pendingPermissions: new Map(),
      activePermissionRequestIdByItemId: new Map(), resolvedPermissionRequestIdByItemId: new Map(),
      pendingDesyncReset: false, config: { configOptions: [], availableCommands: [] },
      queueState: qState, asyncQuestion: null,
    };
    th.textAppendReader.reset("ep_old");
    handleJournalStreamEvent(th, { batch: { cursor: { epoch: "ep_new", sequence: 1 }, items: [] } }, {
      permissionMediator: new BridgePermissionMediator(),
      buildThreadSummary: () => ({ threadId: "s1", title: "S1", cwd: "", activeSegmentId: "seg_1", activeEngineId: "codex", status: "idle", latestSeq: 0, createdAt: 1, updatedAt: 1 }),
      buildSegments: () => [],
      requestResubscribe: () => {},
    });
    assert.equal(th.queueState.orderedMessageIds.length, 0);

    const mockReg = await startStrictR1MockServer({ registryUnavailableOnce: true });
    const dirReg = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-reg-"));
    try {
      const parsed = parseOrcaPairingInput(mockReg.makeUri());
      const t = new OrcaTransport({
        endpoint: mockReg.url,
        pinnedHostPublicKeyB64: parsed.hostPublicKeyB64,
        auth: { authKind: "token", deviceToken: parsed.deviceToken },
        autoReconnect: false,
      });
      await assert.rejects(() => t.connect(4_000), (e: { code?: string }) => e.code === "registry_unavailable");
      assert.notEqual(t.currentState, "auth_failed");
      t.close();
    } finally {
      fs.rmSync(dirReg, { recursive: true, force: true });
      await mockReg.close();
    }

    // P1-B6: transient status.get failure on reconnect MUST retain previously negotiated hostCapabilities
    const mockStatus = await startStrictR1MockServer({ failStatusProbeOnce: true });
    const dirStatus = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-p1b6-"));
    try {
      saveOrcaPairingCredentials(dirStatus, await runOrcaPairingHandshake(parseOrcaPairingInput(mockStatus.makeUri())));
      const b = await createOrcaBridgeBackend({ dataDir: dirStatus });
      try {
        (b as unknown as { hostCapabilities: string[] }).hostCapabilities = ["agent-session.queued-messages.v2"];
        await (b as unknown as { handleReconnect: (h?: boolean) => Promise<void> }).handleReconnect(false);
        assert.equal(b.getCapabilities().extensions?.serverQueue, true);
      } finally {
        await b.shutdown();
      }
    } finally {
      fs.rmSync(dirStatus, { recursive: true, force: true });
      await mockStatus.close();
    }
  });
});
