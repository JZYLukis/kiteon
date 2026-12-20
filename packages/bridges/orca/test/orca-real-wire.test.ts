import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import zlib from "node:zlib";
import nacl from "tweetnacl";
import { WebSocketServer } from "ws";
import { createOrcaBridgeBackend, OrcaBridgeBackend } from "../src/orca-bridge.js";
import { ORCA_KITEON_CLIENT_CAPABILITIES } from "../src/orca-capabilities.js";
import { extractOrcaTabSessionId, extractOrcaTabUpdatedAt, parseOrcaUsageWindows } from "../src/orca-catalog-helpers.js";
import { OrcaCatalogCache } from "../src/orca-catalog.js";
import {
  decryptOrcaFrame,
  deriveMobileE2EEV2Keys,
  encryptOrcaFrame,
  ORCA_COMPRESSED_FRAME_HEADER_BYTES,
  ORCA_COMPRESSED_FRAME_MAGIC,
  ORCA_COMPRESSED_PAYLOAD_KIND_TEXT,
  OrcaDerivedKeys,
  validateMobileE2EEV2Hello,
} from "../src/orca-e2ee-v2.js";
import { saveOrcaPairingCredentials } from "../src/orca-pairing.js";
import { OrcaTransportError } from "../src/orca-rpc-helpers.js";
import { extractCursor, handleJournalStreamEvent } from "../src/orca-stream.js";
import { readStagedOrcaReply } from "../src/orca-staged-reply.js";
import { buildSessionConfigSnapshot, OrcaTextAppendReader, translateJournalItem } from "../src/orca-translator.js";
import { OrcaTransport } from "../src/orca-transport.js";
import { decodeCanonicalBase64, encodeCanonicalBase64 } from "../src/orca-types.js";
import { BridgeThreadTimeline } from "@kiteon/bridge-sdk";
import { createOrcaThreadQueueState } from "../src/orca-queue.js";

function packCompressedText(text: string): Uint8Array {
  const payload = Buffer.from(text, "utf8");
  const gz = zlib.gzipSync(payload);
  const header = Buffer.alloc(ORCA_COMPRESSED_FRAME_HEADER_BYTES);
  header[0] = ORCA_COMPRESSED_FRAME_MAGIC;
  header[1] = ORCA_COMPRESSED_PAYLOAD_KIND_TEXT;
  header.writeUInt32LE(payload.byteLength, 2);
  return Buffer.concat([header, gz]);
}

async function startRealOrcaHost(opts: {
  relayHostId?: string;
  capabilitiesUpdateError?: string;
  compressRepliesOverBytes?: number;
  stagedResult?: unknown;
  historyPages?: Record<string, { items: unknown[]; oldest?: { epoch: string; sequence: number }; hasOlder: boolean }>;
  historyRawResponses?: Record<string, unknown>;
  snapshotHasOlder?: boolean;
  snapshotOldest?: { epoch: string; sequence: number };
  endImmediatelyOnSubscribe?: boolean;
  forbidDirectEndpoints?: boolean;
} = {}) {
  const desktopKp = nacl.box.keyPair();
  const desktopPubB64 = encodeCanonicalBase64(desktopKp.publicKey);
  const deviceToken = "tok_real_wire_0123456789";
  const authFrames: Array<Record<string, unknown>> = [];
  const callOrder: string[] = [];
  const calls: Array<{ id: string; method: string; params: Record<string, unknown> }> = [];
  const unsubCalls: Array<{ method: string; params: Record<string, unknown> }> = [];
  const streams = new Map<string, { method: string; send: (ev: unknown) => void }>();
  const requestIdsByMethod = new Map<string, string>();
  const stagedStore = new Map<string, string>();

  const wss = new WebSocketServer({ host: "127.0.0.1", port: 0 });
  await new Promise<void>((resolve) => wss.once("listening", () => resolve()));
  const addr = wss.address() as { port: number };
  const url = `ws://127.0.0.1:${addr.port}`;

  wss.on("connection", (ws) => {
    let keys: OrcaDerivedKeys | null = null;
    let sendCounter = 0n;
    let recvCounter = 0n;
    let authed = false;
    let clientCapabilities: string[] = [];

    const sendEncrypted = (obj: unknown) => {
      if (!keys) return;
      const json = JSON.stringify(obj);
      const buf = Buffer.from(json, "utf8");
      if (opts.compressRepliesOverBytes !== undefined && buf.byteLength > opts.compressRepliesOverBytes) {
        const compressed = packCompressedText(json);
        const wire = encryptOrcaFrame(keys, "desktop-to-mobile", "binary", sendCounter++, compressed);
        ws.send(Buffer.from(wire), { binary: true });
        return;
      }
      const wire = encryptOrcaFrame(keys, "desktop-to-mobile", "text", sendCounter++, buf);
      ws.send(encodeCanonicalBase64(wire));
    };

    ws.on("message", (raw) => {
      if (!keys) {
        const hello = validateMobileE2EEV2Hello(JSON.parse(raw.toString("utf8")));
        assert.ok(hello, "Invalid e2ee_hello");
        const desktopNonce = new Uint8Array(crypto.randomBytes(32));
        const ready = {
          type: "e2ee_ready" as const,
          v: 2 as const,
          desktopPublicKeyB64: desktopPubB64,
          clientNonceB64: hello.clientNonceB64,
          desktopNonceB64: encodeCanonicalBase64(desktopNonce),
          selection: { framing: 2 as const, payloadKinds: ["text", "binary"] as ["text", "binary"] },
          context: hello.context,
        };
        keys = deriveMobileE2EEV2Keys({ hello, ready }, decodeCanonicalBase64(hello.clientPublicKeyB64, 32)!, desktopKp.secretKey);
        ws.send(JSON.stringify(ready));
        return;
      }
      const wire = decodeCanonicalBase64(raw.toString("utf8"));
      assert.ok(wire);
      const plain = decryptOrcaFrame(keys, "mobile-to-desktop", "text", recvCounter++, wire);
      assert.ok(plain);
      const msg = JSON.parse(Buffer.from(plain).toString("utf8")) as Record<string, unknown>;

      if (!authed) {
        authFrames.push(msg);
        if (Array.isArray(msg.clientCapabilities)) {
          clientCapabilities = msg.clientCapabilities.filter((c): c is string => typeof c === "string");
        }
        authed = true;
        sendEncrypted({ type: "e2ee_authenticated", v: 2, transcriptHashB64: keys.transcriptHashB64 });
        return;
      }

      const id = String(msg.id);
      const method = String(msg.method);
      const params = (msg.params ?? {}) as Record<string, unknown>;
      callOrder.push(method);
      calls.push({ id, method, params });

      const okReply = (result: unknown) => sendEncrypted({ id, ok: true, result });
      const streamReply = (result: unknown) => sendEncrypted({ id, ok: true, streaming: true, result });
      const errReply = (code: string, message: string, data?: unknown) =>
        sendEncrypted({ id, ok: false, error: { code, message, ...(data !== undefined ? { data } : {}) } });

      const hasStructured = clientCapabilities.includes("agent-session.structured.v1");
      const hasRegistered = clientCapabilities.includes("agent-session.structured.registered-agents.v1");

      if (method === "runtime.clientCapabilities.update") {
        if (opts.capabilitiesUpdateError) {
          errReply(opts.capabilitiesUpdateError, "Unsupported update");
          return;
        }
        if (Array.isArray(params.clientCapabilities)) {
          clientCapabilities = params.clientCapabilities.filter((c): c is string => typeof c === "string");
        }
        okReply({ ok: true });
        return;
      }

      if (method === "status.get") {
        okReply({ protocolVersion: 2, capabilities: [], hostName: "real-mock" });
        return;
      }

      if (method === "rpc.readStagedReply") {
        const replyId = String(params.replyId ?? "");
        const offset = Number(params.offset ?? 0);
        const full = stagedStore.get(replyId);
        if (!full) {
          errReply("not_found", "Unknown staged reply");
          return;
        }
        okReply({ text: full.slice(offset, offset + 12) });
        return;
      }

      if (method === "pairing.getDirectEndpoints" && opts.forbidDirectEndpoints) {
        errReply("forbidden", "Mobile scope cannot read direct endpoints");
        return;
      }

      if (method.startsWith("agentSession.") && !hasStructured) {
        errReply("structured_agent_session_unsupported", "Missing agent-session.structured.v1", {
          reason: "clientCapabilityMissing",
        });
        return;
      }

      if (method === "agentSession.agents") {
        okReply({
          agents: [
            {
              agent: "antigravity",
              capabilities: { rewind: false, compact: false, threadGoal: false, contextUsage: true, imagePrompts: true, steering: "queue", approvalEnforcement: "orca" },
            },
          ],
        });
        return;
      }
      if (method === "project.list") {
        okReply({ projects: [{ id: "p1", displayName: "Demo", sourceRepoIds: ["r1"] }] });
        return;
      }
      if (method === "repo.list") {
        okReply({ repos: [{ id: "r1", path: "/srv/demo", displayName: "demo" }] });
        return;
      }
      if (method === "worktree.ps") {
        if (opts.stagedResult !== undefined) {
          // Real stablyai/orca stages the FULL RpcResponse envelope `{ id, ok: true, result }`.
          const envelope = JSON.stringify({ id, ok: true, result: opts.stagedResult });
          stagedStore.set("st_1", envelope);
          errReply("reply_staged", "Reply staged", { replyId: "st_1", length: envelope.length });
          return;
        }
        okReply({ worktrees: [{ worktreeId: "wt_1", path: "/srv/demo", repoId: "r1", projectId: "p1", displayName: "Main" }] });
        return;
      }
      if (method === "folderWorkspace.list") {
        okReply({ folderWorkspaces: [] });
        return;
      }
      if (method === "session.tabs.listAll") {
        const title = hasStructured && hasRegistered ? "Real Thread Title" : "Update mobile";
        okReply({
          authoritative: true,
          snapshots: [
            {
              worktree: "id:wt_1",
              activeTabId: "agent-session:sess_1",
              tabs: [
                {
                  id: "agent-session:sess_1",
                  type: "agent-session",
                  sessionId: "sess_1",
                  title,
                  agent: "antigravity",
                  isActive: true,
                  isPinned: true,
                  chatStatus: { state: "idle", updatedAt: 500 },
                },
                { id: "term:1", type: "terminal", title: "Shell", isActive: false },
              ],
            },
          ],
        });
        return;
      }
      if (method === "runtime.clientEvents.subscribe") {
        streams.set("ce_1", { method, send: streamReply });
        streamReply({ type: "ready", subscriptionId: "ce_1", snapshot: {} });
        return;
      }
      if (method === "runtime.clientEvents.unsubscribe" || method === "session.tabs.unsubscribeAll" || method === "agentSession.unsubscribe") {
        unsubCalls.push({ method, params });
        okReply({ ok: true });
        return;
      }
      if (method === "session.tabs.subscribeAll") {
        requestIdsByMethod.set(method, id);
        streams.set(id, { method, send: streamReply });
        streamReply({
          type: "snapshots",
          authoritative: true,
          snapshots: [
            {
              worktree: "id:wt_1",
              activeTabId: "agent-session:sess_1",
              tabs: [
                {
                  id: "agent-session:sess_1",
                  type: "agent-session",
                  sessionId: "sess_1",
                  title: "Real Thread Title",
                  agent: "antigravity",
                  isActive: true,
                  isPinned: true,
                  chatStatus: { state: "idle", updatedAt: 500 },
                },
              ],
            },
          ],
        });
        return;
      }
      if (method === "agentSession.subscribeStatus") {
        requestIdsByMethod.set(method, id);
        streams.set(id, { method, send: streamReply });
        streamReply({
          type: "snapshot",
          sessions: [],
          conversationNames: [{ sessionId: "sess_1", conversationName: "Named From Status Feed", agent: "antigravity" }],
        });
        streamReply({
          type: "snapshot",
          sessions: [{ sessionId: "sess_1", agent: "antigravity", status: "idle", latestPrompt: "Prompt fallback", updatedAt: 600 }],
        });
        return;
      }
      if (method === "agentSession.subscribe") {
        if (params.cursor !== undefined) {
          assert.deepEqual(Object.keys(params.cursor as Record<string, unknown>).sort(), ["epoch", "sequence"]);
        }
        requestIdsByMethod.set(method, id);
        streams.set(id, { method, send: streamReply });
        if (opts.endImmediatelyOnSubscribe) {
          streamReply({ type: "end" });
          return;
        }
        streamReply({
          type: "snapshot",
          page: {
            epoch: "ep_real",
            liveCursor: { epoch: "ep_real", sequence: 20 },
            window: {
              oldest: opts.snapshotOldest ?? { epoch: "ep_real", sequence: 11 },
              newest: { epoch: "ep_real", sequence: 20 },
              nextCursor: { epoch: "ep_real", sequence: 20 },
            },
            hasOlder: opts.snapshotHasOlder === true,
            items: [
              { itemId: "u_11", revision: 1, sequence: 11, observedAt: 1100, body: { kind: "message", role: "user", blocks: [{ type: "text", text: "Tail user" }] } },
              { itemId: "a_12", revision: 1, sequence: 12, observedAt: 1200, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Tail assistant" }] } },
            ],
          },
        });
        return;
      }
      if (method === "agentSession.history") {
        const cursor = params.cursor as Record<string, unknown>;
        assert.deepEqual(Object.keys(cursor).sort(), ["epoch", "sequence"]);
        assert.equal(params.direction, "before");
        const key = `${String(cursor.epoch)}:${String(cursor.sequence)}`;
        if (opts.historyRawResponses && key in opts.historyRawResponses) {
          okReply(opts.historyRawResponses[key]);
          return;
        }
        const page = opts.historyPages?.[key] ?? { items: [], hasOlder: false };
        okReply({
          ok: true,
          page: {
            epoch: "ep_real",
            items: page.items,
            hasOlder: page.hasOlder,
            window: page.oldest ? { oldest: page.oldest } : {},
          },
        });
        return;
      }
      if (method === "agentSession.options") {
        okReply({
          models: [{ id: "m_fast", label: "Fast", isDefault: true, supportsFastMode: true }],
          current: { model: "m_fast", interactionMode: "default", fastMode: false },
          // Real stablyai/orca returns string[] conversationCommands!
          conversationCommands: ["clear", "compact"],
          contextUsage: { current: { window: { tokens: 200_000 }, used: { kind: "report", usedTokens: 42_000, windowTokens: 200_000 } } },
        });
        return;
      }
      if (method === "agentSession.setOption") {
        if (params.key === "fastMode" && params.value !== "true" && params.value !== "false") {
          errReply("invalid_params", "fastMode requires 'true' or 'false'");
          return;
        }
        okReply({ ok: true });
        return;
      }
      if (method === "agentSession.close") {
        errReply("method_not_found", "Use session.tabs.close");
        return;
      }
      okReply({ ok: true });
    });
  });

  return {
    url,
    desktopPubB64,
    deviceToken,
    authFrames,
    callOrder,
    calls,
    unsubCalls,
    streams,
    requestIdsByMethod,
    close: () => new Promise<void>((resolve) => wss.close(() => resolve())),
  };
}

describe("Orca real stablyai/orca wire protocol contracts", () => {
  it("advertises exact 18 safe capabilities and excludes forbidden side-effect capabilities", () => {
    const expected = [
      "agent-session.structured.v1",
      "agent-session.structured.claude.v1",
      "agent-session.structured.registered-agents.v1",
      "agent-session.structured.pi-dialogs.v1",
      "agent-session.turn-item.v1",
      "agent-session.options.optional-model.v1",
      "agent-session.coherent-model-catalog.v1",
      "agent-session.pending-send-result.v1",
      "agent-session.queued-image-cards.v1",
      "agent-session.background-task-stop.v1",
      "agent-session.background-task-row-stop.v1",
      "agent-session.background-task-child-views.v1",
      "session-tabs.authoritative-inventory.v1",
      "rpc.staged-reply.v1",
      "transport.compressed-frames.v1",
      "bots.persistent-needs-you.v1",
      "bots.item-waiting.v1",
      "items.wait-ended.v1",
    ];
    assert.deepEqual([...ORCA_KITEON_CLIENT_CAPABILITIES], expected);
    for (const forbidden of [
      "agent-session.current-requests.v1",
      "agent-session.commands-on-request.v1",
      "agentSession.create.message.v1",
      "session-tabs.tab-delta.v1",
      "session-tabs.split-group-placement.v1",
    ]) {
      assert.equal(ORCA_KITEON_CLIENT_CAPABILITIES.includes(forbidden), false, `Forbidden cap present: ${forbidden}`);
    }
  });

  it("enforces capability gate: bare client gets 'Update mobile' + structured_agent_session_unsupported, OrcaBridgeBackend recovers full titles + history", async () => {
    const host = await startRealOrcaHost({ forbidDirectEndpoints: true });
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-capgate-"));
    const logs: Array<{ level: string; message: string }> = [];
    try {
      // Bare transport with NO clientCapabilities
      const bare = new OrcaTransport({
        endpoint: host.url,
        pinnedHostPublicKeyB64: host.desktopPubB64,
        auth: { authKind: "token", deviceToken: host.deviceToken },
        autoReconnect: false,
      });
      await bare.connect(4_000);
      const bareTabs = await bare.call<{ snapshots: Array<{ tabs: Array<{ title: string }> }> }>("session.tabs.listAll", {});
      assert.equal(bareTabs.snapshots[0]!.tabs[0]!.title, "Update mobile");
      await assert.rejects(
        () => bare.call("agentSession.agents", {}),
        (err: unknown) => err instanceof OrcaTransportError && err.code === "structured_agent_session_unsupported",
      );
      bare.close();

      // Full OrcaBridgeBackend negotiates capabilities before status.get & business RPCs
      host.callOrder.length = 0;
      saveOrcaPairingCredentials(tmpDir, {
        version: 1,
        v: 2,
        endpoint: host.url,
        endpointKind: "loopback",
        hostPublicKeyB64: host.desktopPubB64,
        hostKeyFingerprint: "fp_test",
        authKind: "token",
        deviceToken: host.deviceToken,
        hasRelay: false,
        preferredCipher: "xsalsa20-poly1305",
        v2Latched: true,
        pairedAt: Date.now(),
        updatedAt: Date.now(),
      });
      const backend: OrcaBridgeBackend = await createOrcaBridgeBackend({
        dataDir: tmpDir,
        onLog: (level, message) => logs.push({ level, message }),
      });
      try {
        const capIdx = host.callOrder.indexOf("runtime.clientCapabilities.update");
        const statusIdx = host.callOrder.indexOf("status.get");
        assert.equal(capIdx >= 0 && statusIdx > capIdx, true, "capabilities.update must precede status.get");
        assert.equal(backend.listEngines().engines[0]?.id, "antigravity");
        const threads = backend.listThreads();
        assert.equal(threads.length, 1);
        assert.equal(threads[0]!.title, "Named From Status Feed");
        // forbidden on pairing.getDirectEndpoints stays quiet (no warn log)
        assert.equal(logs.some((l) => l.message.includes("pairing.getDirectEndpoints")), false);

        // First subscribeThread() returns full opening snapshot synchronously before resolving
        const sub = { clientId: "c1", send: () => undefined };
        const sync = await backend.subscribeThread("sess_1", 0, sub);
        assert.equal(sync.events.length, 2);
        // LIVE-P0-01: string[] conversationCommands must normalize to [{ name: "clear" }, { name: "compact" }], never {}!
        assert.deepEqual(sync.config.availableCommands, [{ name: "clear" }, { name: "compact" }]);
        // LIVE-P2-02: options models backfill engine catalog
        assert.equal(backend.listEngines().engines[0]?.models?.[0]?.value, "m_fast");

        // fastMode maps "on"/"off" -> "true"/"false"
        await backend.setConfigOption("sess_1", "fast_mode", "on");
        const setOptCall = host.calls.find((c) => c.method === "agentSession.setOption");
        assert.equal(setOptCall?.params.key, "fastMode");
        assert.equal(setOptCall?.params.value, "true");

        // Flat session.tabs.subscribeAll updated + removed works
        const tabsReqId = host.requestIdsByMethod.get("session.tabs.subscribeAll")!;
        host.streams.get(tabsReqId)!.send({
          type: "updated",
          worktree: "id:wt_1",
          tabs: [{ id: "agent-session:sess_2", type: "agent-session", sessionId: "sess_2", title: "Live Tab", agent: "antigravity", isActive: true }],
        });
        await new Promise((r) => setTimeout(r, 20));
        assert.equal(backend.listThreads()[0]?.threadId, "sess_2");
        host.streams.get(tabsReqId)!.send({ type: "updated", worktree: "id:wt_1", removed: true });
        await new Promise((r) => setTimeout(r, 20));
        assert.deepEqual(backend.listThreads(), []);

        // session.tabs.close fallback gets real tab.id (re-add sess_1 first)
        host.streams.get(tabsReqId)!.send({
          type: "updated",
          worktree: "id:wt_1",
          tabs: [{ id: "agent-session:sess_1", type: "agent-session", sessionId: "sess_1", title: "Back", agent: "antigravity", isActive: true }],
        });
        await new Promise((r) => setTimeout(r, 20));
        await backend.deleteThread("sess_1");
        const closeCall = host.calls.find((c) => c.method === "session.tabs.close");
        assert.equal(closeCall?.params.tabId, "agent-session:sess_1");

        // Unsubscribe checks: exact original requestId for agentSession/tabs, server ID for clientEvents, NONE for subscribeStatus
        await backend.shutdown();
        const sessUnsub = host.unsubCalls.find((c) => c.method === "agentSession.unsubscribe");
        assert.deepEqual(sessUnsub?.params, { sessionId: "sess_1", subscriptionId: host.requestIdsByMethod.get("agentSession.subscribe") });
        const tabsUnsub = host.unsubCalls.find((c) => c.method === "session.tabs.unsubscribeAll");
        assert.deepEqual(tabsUnsub?.params, { subscriptionId: tabsReqId });
        const ceUnsub = host.unsubCalls.find((c) => c.method === "runtime.clientEvents.unsubscribe");
        assert.deepEqual(ceUnsub?.params, { subscriptionId: "ce_1" });
        assert.equal(host.unsubCalls.some((c) => c.method.includes("subscribeStatus")), false);
      } finally {
        await backend.shutdown().catch(() => undefined);
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await host.close();
    }
  });

  it("omits clientCapabilities in e2ee_auth for relay+token mode and negotiates via runtime.clientCapabilities.update", async () => {
    const host = await startRealOrcaHost({ relayHostId: "AbCdEf0123_-xyZ9" });
    try {
      const transport = new OrcaTransport({
        endpoint: host.url,
        pinnedHostPublicKeyB64: host.desktopPubB64,
        transportKind: "relay",
        relayHostId: "AbCdEf0123_-xyZ9",
        auth: { authKind: "token", deviceToken: host.deviceToken },
        clientCapabilities: [...ORCA_KITEON_CLIENT_CAPABILITIES],
        autoReconnect: false,
      });
      await transport.connect(4_000);
      assert.equal("clientCapabilities" in host.authFrames[0]!, false);
      assert.equal(host.calls[0]?.method, "runtime.clientCapabilities.update");
      transport.close();
    } finally {
      await host.close();
    }
  });

  it("handles unsupported capabilities update gracefully, compressed binary RPC replies, staged RpcResponse envelope reassembly, and immediate end stream", async () => {
    const bigResult = { worktrees: [{ worktreeId: "wt_big", path: "/srv/big", displayName: "B".repeat(60) }] };
    const host = await startRealOrcaHost({
      capabilitiesUpdateError: "client_capabilities_update_unsupported",
      compressRepliesOverBytes: 64,
      stagedResult: bigResult,
      endImmediatelyOnSubscribe: true,
    });
    const logs: string[] = [];
    try {
      const transport = new OrcaTransport({
        endpoint: host.url,
        pinnedHostPublicKeyB64: host.desktopPubB64,
        auth: { authKind: "token", deviceToken: host.deviceToken },
        clientCapabilities: [...ORCA_KITEON_CLIENT_CAPABILITIES],
        autoReconnect: false,
        onLog: (_lvl, msg) => logs.push(msg),
      });
      await transport.connect(4_000);
      assert.equal(logs.some((m) => m.includes("client_capabilities_update_unsupported")), true);
      // Staged reply unwraps full RpcResponse envelope over multiple chunks (and 6-byte compressed frames!)
      const wt = await transport.call<{ worktrees: Array<{ worktreeId: string }> }>("worktree.ps", {});
      assert.equal(wt.worktrees[0]!.worktreeId, "wt_big");
      // Stream ending immediately with { type: "end" } resolves cleanly with handle.closed === true
      const handle = await transport.subscribe("agentSession.subscribe", { sessionId: "s_end" }, () => undefined);
      assert.equal(handle.closed, true);
      await handle.unsubscribe();
      transport.close();
    } finally {
      await host.close();
    }

    // Invalid staged reply guards + envelope error/id/ok validation + total timeout budget
    await assert.rejects(() => readStagedOrcaReply({ replyId: "x", length: 0 }, async () => ({ text: "" })), /invalid/i);
    await assert.rejects(() => readStagedOrcaReply({ replyId: "x", length: 10 }, async () => ({ text: "" })), /prematurely/i);
    await assert.rejects(() => readStagedOrcaReply({ replyId: "x", length: 4 }, async () => ({ text: "abcdef" })), /exceeded declared length/i);
    const errEnv = JSON.stringify({ id: "r_1", ok: false, error: { code: "boom_code", message: "staged boom", data: { detail: 42 } } });
    await assert.rejects(
      () => readStagedOrcaReply({ replyId: "e", length: errEnv.length }, async () => ({ text: errEnv }), { expectedRequestId: "r_1" }),
      (err: unknown) => err instanceof OrcaTransportError && err.code === "boom_code" && err.message === "staged boom" && (err.data as { detail?: number })?.detail === 42,
    );
    const mismatchEnv = JSON.stringify({ id: "r_other", ok: true, result: { ok: 1 } });
    await assert.rejects(
      () => readStagedOrcaReply({ replyId: "m", length: mismatchEnv.length }, async () => ({ text: mismatchEnv }), { expectedRequestId: "r_1" }),
      (err: unknown) => err instanceof OrcaTransportError && err.code === "reply_staged_invalid",
    );
    const noOkEnv = JSON.stringify({ worktrees: [] });
    await assert.rejects(
      () => readStagedOrcaReply({ replyId: "n", length: noOkEnv.length }, async () => ({ text: noOkEnv })),
      (err: unknown) => err instanceof OrcaTransportError && err.code === "reply_staged_invalid",
    );
    // P2-2: total deadline budget stops multi-chunk staged reply
    const slowEnv = JSON.stringify({ id: "r_slow", ok: true, result: { pad: "z".repeat(40) } });
    await assert.rejects(
      () => readStagedOrcaReply(
        { replyId: "s", length: slowEnv.length },
        async (_id, off) => {
          await new Promise((r) => setTimeout(r, 25));
          return { text: slowEnv.slice(off, off + 10) };
        },
        { expectedRequestId: "r_slow", totalTimeoutMs: 15 },
      ),
      (err: unknown) => err instanceof OrcaTransportError && err.code === "RPC_TIMEOUT",
    );
  });

  it("audit regressions: P1-1 incremental hasOlder guard, P1-3 history epoch reset, P1-4 ended subHandle cleanup, P2-3 image-ref alt/url, P2-4 tab prefix & conversationNames clear", async () => {
    // P1-1: incremental reconnect (afterSeq > 0) MUST NOT set hasOlder: true
    const host1 = await startRealOrcaHost({
      snapshotHasOlder: true,
      snapshotOldest: { epoch: "ep_real", sequence: 11 },
      historyRawResponses: {
        // P1-3: history returning { ok: false, reset, page: { direction: "tail" } }
        "ep_real:11": {
          ok: false,
          reset: "compacted",
          page: {
            direction: "tail",
            epoch: "ep_new",
            items: [{ itemId: "t_new", revision: 1, sequence: 1, observedAt: 9999, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Tail reset" }] } }],
          },
        },
      },
    });
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-audit-"));
    try {
      saveOrcaPairingCredentials(tmpDir, {
        version: 1, v: 2, endpoint: host1.url, endpointKind: "loopback",
        hostPublicKeyB64: host1.desktopPubB64, hostKeyFingerprint: "fp_a",
        authKind: "token", deviceToken: host1.deviceToken, hasRelay: false,
        preferredCipher: "xsalsa20-poly1305", v2Latched: true, pairedAt: Date.now(), updatedAt: Date.now(),
      });
      const backend = await createOrcaBridgeBackend({ dataDir: tmpDir });
      try {
        const initial = await backend.subscribeThread("sess_1", 0, { clientId: "c1", send: () => undefined });
        assert.equal(initial.hasOlder, true);
        assert.ok(initial.historyCursor);

        // Push 1 live event, then reconnect incrementally with afterSeq = initial.latestSeq
        const subReqId = host1.requestIdsByMethod.get("agentSession.subscribe")!;
        host1.streams.get(subReqId)!.send({
          batch: {
            cursor: { epoch: "ep_real", sequence: 21 },
            items: [{ itemId: "a_21", revision: 1, sequence: 21, observedAt: 2100, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Live delta" }] } }],
          },
        });
        await new Promise((r) => setTimeout(r, 20));
        const inc = await backend.subscribeThread("sess_1", initial.latestSeq, { clientId: "c2", send: () => undefined }, initial.syncEpoch);
        assert.equal(inc.events.length, 1);
        assert.equal(inc.hasOlder, false, "Incremental batch must not carry hasOlder: true");
        assert.equal(inc.fullReset, undefined);

        // P1-3: history epoch reset throws SYNC_EPOCH_CHANGED and never prepends tail items
        await assert.rejects(
          () => backend.getThreadHistory("sess_1", initial.historyCursor!, initial.syncEpoch),
          (err: unknown) => (err as { code?: string }).code === "SYNC_EPOCH_CHANGED",
        );

        // P1-4: mid-stream { type: "end" } clears subHandle so next subscribeThread re-subscribes
        const subsBefore = host1.calls.filter((c) => c.method === "agentSession.subscribe").length;
        host1.streams.get(subReqId)!.send({ type: "end" });
        await new Promise((r) => setTimeout(r, 20));
        await backend.subscribeThread("sess_1", 0, { clientId: "c3", send: () => undefined });
        assert.equal(host1.calls.filter((c) => c.method === "agentSession.subscribe").length, subsBefore + 1);
      } finally {
        await backend.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await host1.close();
    }

    // P1-4: initial { type: "end" } does NOT store zombie subHandle
    const hostEnd = await startRealOrcaHost({ endImmediatelyOnSubscribe: true });
    const tmpDirEnd = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-end-"));
    try {
      saveOrcaPairingCredentials(tmpDirEnd, {
        version: 1, v: 2, endpoint: hostEnd.url, endpointKind: "loopback",
        hostPublicKeyB64: hostEnd.desktopPubB64, hostKeyFingerprint: "fp_e",
        authKind: "token", deviceToken: hostEnd.deviceToken, hasRelay: false,
        preferredCipher: "xsalsa20-poly1305", v2Latched: true, pairedAt: Date.now(), updatedAt: Date.now(),
      });
      const backend = await createOrcaBridgeBackend({ dataDir: tmpDirEnd });
      try {
        await backend.subscribeThread("sess_1", 0, { clientId: "c1", send: () => undefined });
        await backend.subscribeThread("sess_1", 0, { clientId: "c2", send: () => undefined });
        assert.equal(hostEnd.calls.filter((c) => c.method === "agentSession.subscribe").length, 2);
      } finally {
        await backend.shutdown();
      }
    } finally {
      fs.rmSync(tmpDirEnd, { recursive: true, force: true });
      await hostEnd.close();
    }

    // P2-3: image-ref reads alt and url
    const imgAlt = translateJournalItem(
      { itemId: "i1", revision: 1, sequence: 1, observedAt: 1, body: { kind: "message", role: "user", blocks: [{ type: "image-ref", alt: "diagram.png", url: "https://example.com/d.png" }] } },
      "s", "seg_1", new Map(),
    );
    assert.equal((imgAlt.events[0]?.payload as { text?: string } | undefined)?.text, "[image: diagram.png]");
    const imgUrl = translateJournalItem(
      { itemId: "i2", revision: 1, sequence: 2, observedAt: 2, body: { kind: "message", role: "user", blocks: [{ type: "image-ref", url: "https://example.com/u.png" }] } },
      "s", "seg_1", new Map(),
    );
    assert.equal((imgUrl.events[0]?.payload as { text?: string } | undefined)?.text, "[image: https://example.com/u.png]");

    // P2-4: extractOrcaTabSessionId strips "agent-session:" prefix & clearStatusState clears conversationNames
    assert.equal(extractOrcaTabSessionId({ id: "agent-session:sess_xyz", type: "agent-session" }), "sess_xyz");
    const cat = new OrcaCatalogCache();
    cat.applyTabsSnapshots([{ worktree: "id:w", activeTabId: "t", tabs: [{ id: "agent-session:s1", type: "agent-session", sessionId: "s1", title: "Orig", agent: "codex" }] }], true);
    cat.applyStatusEvent({ type: "snapshot", sessions: [], conversationNames: [{ sessionId: "s1", conversationName: "Stale Name" }] });
    assert.equal(cat.listVisibleThreads(true)[0]?.title, "Stale Name");
    cat.clearStatusState();
    assert.equal(cat.listVisibleThreads(true)[0]?.title, "Orig");
  });

  it("LIVE-P0-01, model/effort hardening, integer timestamps & LIVE-P2-02 savedOnly probeModels", async () => {
    // 1) conversationCommands normalization (strings, objects, empty/invalid, duplicates)
    const cfg = buildSessionConfigSnapshot({
      models: [
        { id: "", label: "Bad Empty" } as never,
        null as never,
        {
          id: "m1",
          label: "",
          isDefault: true,
          efforts: [] as never,
          chatEfforts: [
            "low" as never,
            { value: "high", label: "High" },
            { value: "high", label: "High Dup" },
            { value: "", label: "Empty" },
            {} as never,
          ],
        },
      ],
      conversationCommands: [
        " clear ",
        "compact",
        "clear",
        "",
        "   ",
        { name: "status", description: " Show status " },
        { name: "compact", description: "dup" },
        {},
        { description: "missing name" },
        null as never,
      ],
    });
    assert.deepEqual(cfg.availableCommands, [
      { name: "clear" },
      { name: "compact" },
      { name: "status", description: "Show status" },
    ]);
    const modelOpt = cfg.configOptions.find((o) => o.id === "model");
    assert.deepEqual(modelOpt?.options, [{ value: "m1", name: "m1" }]);
    const effortOpt = cfg.configOptions.find((o) => o.id === "effort");
    assert.deepEqual(effortOpt?.options, [
      { value: "low", name: "low" },
      { value: "high", name: "High" },
    ]);

    // 2) Float timestamps truncated to integers matching Dart _reqInt
    const floatEv = translateJournalItem(
      { itemId: "f1", revision: 1, sequence: 1, observedAt: 1700000000123.78, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "ok" }] } },
      "s1", "seg_1", new Map(),
    );
    assert.equal(floatEv.events[0]?.ts, 1700000000123);
    const tl = new BridgeThreadTimeline({ syncEpochPrefix: "int" });
    const appEv = tl.append({ threadId: "s1", segmentId: "seg_1", kind: "message_chunk", payload: { text: "x" }, ts: 12345.9 });
    assert.equal(appEv.ts, 12345);
    assert.equal(extractOrcaTabUpdatedAt({ id: "t1", chatStatus: { updatedAt: 98765.4 } }), 98765);
    const tsCat = new OrcaCatalogCache();
    tsCat.applyTabsSnapshots([{ worktree: "id:w1", activeTabId: "t1", tabs: [{ id: "t1", type: "agent-session", sessionId: "s1", agent: "codex", createdAt: 111.9, chatStatus: { updatedAt: 222.8 } }] }], true);
    assert.equal(tsCat.listVisibleThreads(true)[0]?.createdAt, 111);
    assert.equal(tsCat.listVisibleThreads(true)[0]?.updatedAt, 222);

    // 3) probeModels sends savedOnly: true on startup warmup and force: true uses waitForListing: true
    const probeCalls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const fakeTransport = {
      async call(method: string, params: Record<string, unknown>) {
        probeCalls.push({ method, params });
        if (params.savedOnly === true) {
          return { origin: "saved", models: [{ id: "saved-m1", label: "Saved M1" }] };
        }
        return { origin: "probe", models: [{ id: "live-m1", label: "Live M1" }] };
      },
    } as unknown as OrcaTransport;
    const probeCat = new OrcaCatalogCache();
    probeCat.agents.set("codex", {
      agent: "codex",
      capabilities: { rewind: false, compact: false, threadGoal: false, contextUsage: false, imagePrompts: false, steering: "queue", approvalEnforcement: "orca" },
    });
    const warmed = await probeCat.probeModels(fakeTransport, {
      force: false,
      hostCapabilities: ["agent-session.model-catalog.saved-only.v1"],
    });
    assert.equal(warmed, true);
    assert.deepEqual(probeCalls[0]?.params, { agent: "codex", savedOnly: true });
    assert.equal(probeCat.modelsByAgent.get("codex")?.[0]?.id, "saved-m1");
    await probeCat.probeModels(fakeTransport, { engineId: "codex", force: true });
    assert.deepEqual(probeCalls[1]?.params, { agent: "codex", waitForListing: true });
    assert.equal(probeCat.modelsByAgent.get("codex")?.[0]?.id, "live-m1");
    assert.equal(probeCat.backfillModelsFromOptions("codex", [{ id: "x", label: "X" }]), false);
    assert.equal(probeCat.backfillModelsFromOptions("claude", [{ id: "c1", label: "Claude" }]), true);

    // 4) warmOrcaModelCatalog broadcasts engines_updated when warmup populates models
    const { warmOrcaModelCatalog } = await import("../src/orca-global-subs.js");
    const warmCat = new OrcaCatalogCache();
    warmCat.agents.set("codex", {
      agent: "codex",
      capabilities: { rewind: false, compact: false, threadGoal: false, contextUsage: false, imagePrompts: false, steering: "queue", approvalEnforcement: "orca" },
    });
    const sent: unknown[] = [];
    warmOrcaModelCatalog({
      transport: fakeTransport,
      catalog: warmCat,
      clients: new Set([{ clientId: "c1", send: (m) => sent.push(m) }]),
      hostCapabilities: ["agent-session.model-catalog.saved-only.v1"],
      isShuttingDown: () => false,
    });
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(sent.some((m) => (m as { type?: string })?.type === "engines_updated"), true);
  });

  it("paginates older history via agentSession.history({ direction: 'before' }) with strict cursor and loop guard", async () => {
    const host = await startRealOrcaHost({
      snapshotHasOlder: true,
      snapshotOldest: { epoch: "ep_real", sequence: 11 },
      historyPages: {
        "ep_real:11": {
          items: [
            { itemId: "u_1", revision: 1, sequence: 1, observedAt: 100, body: { kind: "message", role: "user", blocks: [{ type: "text", text: "Older user" }] } },
            { itemId: "a_2", revision: 1, sequence: 2, observedAt: 200, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Older reply" }] } },
          ],
          // Returning identical oldest cursor must terminate pagination safely!
          oldest: { epoch: "ep_real", sequence: 11 },
          hasOlder: true,
        },
      },
    });
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-hist-"));
    try {
      saveOrcaPairingCredentials(tmpDir, {
        version: 1, v: 2, endpoint: host.url, endpointKind: "loopback",
        hostPublicKeyB64: host.desktopPubB64, hostKeyFingerprint: "fp_h",
        authKind: "token", deviceToken: host.deviceToken, hasRelay: false,
        preferredCipher: "xsalsa20-poly1305", v2Latched: true, pairedAt: Date.now(), updatedAt: Date.now(),
      });
      const backend = await createOrcaBridgeBackend({ dataDir: tmpDir });
      try {
        const sync = await backend.subscribeThread("sess_1", 0, { clientId: "c1", send: () => undefined });
        assert.equal(sync.hasOlder, true);
        assert.ok(sync.historyCursor);
        const page = await backend.getThreadHistory("sess_1", sync.historyCursor!, sync.syncEpoch);
        assert.equal(page.events.length, 2);
        assert.equal(page.events[0]!.seq > 0 && page.events[0]!.seq < sync.events[0]!.seq, true);
        assert.equal((page.events[0]!.payload as { text: string }).text, "Older user");
        assert.equal(page.hasOlder, false, "Duplicate oldest cursor must stop further pagination");
      } finally {
        await backend.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await host.close();
    }
  });

  it("handles secondary field fixes: strict cursor, turn states, callId, intent, freeTextQuestionId, contextUsage.current, rateLimits, live batch order", () => {
    // Strict JournalCursor strips extra keys
    assert.deepEqual(
      extractCursor({ epoch: "ep1", sequence: 9, sequenceIndex: 2, itemId: "x" }),
      { epoch: "ep1", sequence: 9 },
    );
    // turn interrupted & unverifiable
    const inter = translateJournalItem({ itemId: "t1", revision: 1, sequence: 1, observedAt: 1, body: { kind: "turn", state: "interrupted" } }, "s", "seg_1", new Map());
    assert.equal(inter.events[0]?.payload.stopReason, "cancelled");
    const unv = translateJournalItem({ itemId: "t2", revision: 1, sequence: 2, observedAt: 2, body: { kind: "turn", state: "unverifiable" } }, "s", "seg_1", new Map());
    assert.equal(unv.events[0]?.payload.stopReason, "end_turn");
    // tool-call callId
    const tc = translateJournalItem({ itemId: "tc_item", revision: 1, sequence: 3, observedAt: 3, body: { kind: "tool-call", callId: "call_real_9", name: "Bash", state: "running" } }, "s", "seg_1", new Map());
    assert.equal(tc.events[0]?.payload.toolCallId, "call_real_9");
    // approval options intent
    const apr = translateJournalItem({ itemId: "a1", revision: 2, sequence: 4, observedAt: 4, body: { kind: "approval", options: [{ optionId: "ok", label: "Yes", intent: "allow_once" }] } }, "s", "seg_1", new Map());
    assert.equal(apr.pendingPermission?.options[0]?.kind, "allow_once");
    // question.question + freeTextQuestionId (top-level single question)
    const q = translateJournalItem({ itemId: "q1", revision: 1, sequence: 5, observedAt: 5, body: { kind: "question", question: "Enter branch?", freeTextQuestionId: "ft_1" } }, "s", "seg_1", new Map());
    assert.equal(q.pendingPermission?.title, "Enter branch?");
    assert.equal(q.pendingPermission?.questions?.[0]?.allowOther, true);
    assert.equal(q.pendingPermission?.questions?.[0]?.id, "ft_1");
    // contextUsage.current: report, estimate, percentage
    assert.equal(buildSessionConfigSnapshot({ models: [], contextUsage: { current: { window: { tokens: 1000 }, used: { kind: "report", usedTokens: 250 } } } }).contextUsed, 250);
    const est = buildSessionConfigSnapshot({ models: [], contextUsage: { current: { window: { tokens: 1000 }, used: { kind: "estimate", usage: { inputTokens: 100, cacheCreationInputTokens: 20, cacheReadInputTokens: 30 } } } } });
    assert.equal(est.contextUsed, 150);
    assert.equal(est.contextSize, 1000);
    const pct = buildSessionConfigSnapshot({ models: [], contextUsage: { current: { window: { tokens: 2000 }, used: { kind: "percentage", percentage: 25 } } } });
    assert.equal(pct.contextUsed, 500);
    // accountUsage rateLimits
    assert.equal(parseOrcaUsageWindows("codex", { rateLimits: [{ key: "five_hour", label: "5h", usedPercentage: 33 }] })[0]?.usedPercent, 33);
    assert.equal(parseOrcaUsageWindows("codex", { rateLimits: { weekly: { utilization: 70 } } })[0]?.usedPercent, 70);
    // live batch consumes items in exact server emission order (protects textAppend)
    const state = {
      threadId: "s_ord",
      timeline: new BridgeThreadTimeline({ syncEpochPrefix: "orca" }),
      subscribers: new Set<import("@kiteon/daemon").ClientSubscriber>(),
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
    };
    const deps = {
      permissionMediator: { add: () => undefined, remove: () => undefined, reconcile: () => undefined, list: () => [] } as never,
      buildThreadSummary: () => ({ threadId: "s_ord", title: "T", cwd: "", activeSegmentId: "seg_1", activeEngineId: "codex", status: "idle" as const, latestSeq: 0, createdAt: 0, updatedAt: 0 }),
      buildSegments: () => [],
      requestResubscribe: () => undefined,
    };
    handleJournalStreamEvent(state, {
      batch: {
        cursor: { epoch: "ep", sequence: 2 },
        items: [
          { itemId: "m1", revision: 1, sequence: 5, observedAt: 1, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "A" }] } },
          // Lower sequence number intentionally sent second to verify emission order is preserved!
          { itemId: "m1", revision: 2, sequence: 4, observedAt: 2, textAppend: { from: 1, text: "B" }, body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "" }] } },
        ],
      },
    }, deps);
    assert.equal(state.timeline.events.map((e) => (e.payload as { text?: string }).text).join(""), "AB");
    // conversationNames removal via null
    const catalog = new OrcaCatalogCache();
    catalog.applyTabsSnapshots([{ worktree: "id:w", activeTabId: "t", tabs: [{ id: "t", type: "agent-session", sessionId: "s_cn", title: "TabTitle", agent: "codex" }] }], true);
    catalog.applyStatusEvent({ type: "snapshot", sessions: [], conversationNames: [{ sessionId: "s_cn", conversationName: "Named" }] });
    assert.equal(catalog.listVisibleThreads(true)[0]?.title, "Named");
    catalog.applyStatusEvent({ type: "snapshot", sessions: [], conversationNames: [{ sessionId: "s_cn", conversationName: null }] });
    assert.equal(catalog.listVisibleThreads(true)[0]?.title, "TabTitle");
  });
});
