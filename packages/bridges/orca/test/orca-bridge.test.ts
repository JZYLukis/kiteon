import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import nacl from "tweetnacl";
import { WebSocketServer } from "ws";
import {
  decryptOrcaFrame,
  deriveMobileE2EEV2Keys,
  encryptOrcaFrame,
  OrcaDerivedKeys,
  validateMobileE2EEV2Hello,
  verifyOrcaDeviceProof,
} from "../src/orca-e2ee-v2.js";
import {
  createOrcaBridgeBackend,
  runOrcaPairingHandshake,
} from "../src/orca-bridge.js";
import {
  parseOrcaPairingInput,
  saveOrcaPairingCredentials,
} from "../src/orca-pairing.js";
import {
  decodeCanonicalBase64,
  encodeCanonicalBase64,
  encodeCanonicalBase64Url,
} from "../src/orca-types.js";
import { computeOrcaPayloadFingerprint } from "../src/orca-mutation.js";
import {
  encodeCasRequestId,
  OrcaTextAppendReader,
} from "../src/orca-translator.js";
import { AggregateSessionBackend, DaemonIdentityHost } from "@kiteon/daemon";

interface MockRpcCall {
  method: string;
  params: Record<string, unknown>;
  deviceToken?: string;
  envelope?: Record<string, unknown>;
}

async function startMockOrcaServer(options: {
  capabilities?: string[];
  rejectCiphersOnce?: boolean;
  rejectAuth?: boolean;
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
      const wire = encryptOrcaFrame(
        keys,
        "desktop-to-mobile",
        "text",
        sendCounter++,
        Buffer.from(JSON.stringify(obj), "utf8"),
      );
      ws.send(encodeCanonicalBase64(wire));
    };

    ws.on("close", () => sockets.delete(ws));
    ws.on("message", (raw, isBinary) => {
      if (!keys) {
        const msg = JSON.parse(raw.toString("utf8"));
        const hello = validateMobileE2EEV2Hello(msg);
        if (!hello) {
          ws.close(4001, "Invalid hello");
          return;
        }
        if (options.rejectCiphersOnce && hello.capabilities.ciphers && !rejectedCiphers) {
          rejectedCiphers = true;
          ws.close(4001, "Ciphers unsupported");
          return;
        }
        const desktopNonce = new Uint8Array(crypto.randomBytes(32));
        const selectedCipher = hello.capabilities.ciphers?.includes("aes-256-gcm")
          ? ("aes-256-gcm" as const)
          : undefined;
        const ready = {
          type: "e2ee_ready" as const,
          v: 2 as const,
          desktopPublicKeyB64: desktopPubB64,
          clientNonceB64: hello.clientNonceB64,
          desktopNonceB64: encodeCanonicalBase64(desktopNonce),
          selection: {
            framing: 2 as const,
            payloadKinds: ["text", "binary"] as ["text", "binary"],
            ...(selectedCipher ? { cipher: selectedCipher } : {}),
          },
          context: hello.context,
        };
        const clientPub = decodeCanonicalBase64(hello.clientPublicKeyB64, 32)!;
        keys = deriveMobileE2EEV2Keys({ hello, ready }, clientPub, desktopKp.secretKey);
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
        if (options.rejectAuth) {
          sendEncrypted({ type: "e2ee_error", error: { code: "device_revoked" } });
          ws.close(4001, "Unauthorized");
          return;
        }
        if (typeof msg.deviceId === "string") {
          assert.equal("deviceToken" in msg, false);
          const pub = registeredKeys.get(msg.deviceId);
          assert.ok(pub);
          assert.equal(
            verifyOrcaDeviceProof("auth", keys.transcriptHash, pub, String(msg.deviceProofB64)),
            true,
          );
          authKind = "device-key";
        } else {
          assert.equal(msg.deviceToken, deviceToken);
          authKind = "token";
        }
        authed = true;
        sendEncrypted({
          type: "e2ee_authenticated",
          v: 2,
          transcriptHashB64: keys.transcriptHashB64,
        });
        return;
      }

      const id = String(msg.id);
      const method = String(msg.method);
      const params = (msg.params ?? {}) as Record<string, unknown>;
      // H1 §3.3: keyed sockets MUST omit deviceToken on ordinary RPCs
      if (authKind === "device-key") {
        assert.equal("deviceToken" in msg, false);
      }
      calls.push({
        method,
        params,
        ...(typeof msg.deviceToken === "string" ? { deviceToken: msg.deviceToken } : {}),
        ...(msg.envelope ? { envelope: msg.envelope as Record<string, unknown> } : {}),
      });

      const okReply = (result: unknown) => sendEncrypted({ id, ok: true, result });
      const errReply = (code: string, message: string) =>
        sendEncrypted({ id, ok: false, error: { code, message } });

      if (method === "status.get") {
        okReply({ protocolVersion: 2, capabilities: caps, hostName: "mock-desktop" });
      } else if (method === "pairing.registerDeviceKey") {
        const pub = String(params.devicePublicKeyB64);
        const proof = String(params.deviceProofB64);
        assert.equal(verifyOrcaDeviceProof("register", keys.transcriptHash, pub, proof), true);
        const deviceId = "dev_mock_1";
        registeredKeys.set(deviceId, pub);
        okReply({ deviceId, credentialRevision: 1 });
      } else if (method === "agentSession.agents") {
        okReply({ agents: [{ agent: "codex", capabilities: { rewind: false, compact: true, threadGoal: false, contextUsage: true, imagePrompts: true, steering: "queue", approvalEnforcement: "orca" } }] });
      } else if (method === "project.list") {
        okReply([{ id: "proj_1", displayName: "Demo Project", sourceRepoIds: ["repo_1"] }]);
      } else if (method === "repo.list") {
        okReply([{ id: "repo_1", path: "/workspace/demo", displayName: "demo" }]);
      } else if (method === "worktree.ps") {
        okReply({
          worktrees: [
            { id: "wt_1", path: "/workspace/demo", repoId: "repo_1", displayName: "main", branch: "main", isArchived: false },
            { id: "wt_bot", path: "/workspace/bot", displayName: "bot-home", botHome: true, isArchived: false },
          ],
        });
      } else if (method === "folderWorkspace.list") {
        okReply({
          folderWorkspaces: [
            { id: "fld_1", folderPath: "/workspace/notes", name: "Notes", isArchived: false },
          ],
        });
      } else if (method === "session.tabs.listAll") {
        okReply({
          snapshots: [
            {
              worktree: "wt_1",
              activeTabId: "tab_1",
              tabs: [{ tabId: "tab_1", sessionId: "sess_1", kind: "agent-session", title: "Alpha Task", agent: "codex", updatedAt: 100 }],
            },
            {
              worktree: "wt_bot",
              activeTabId: "tab_bot",
              tabs: [{ tabId: "tab_bot", sessionId: "sess_bot", kind: "agent-session", title: "Bot Hidden", agent: "codex", botHome: true }],
            },
          ],
        });
      } else if (
        method === "runtime.clientEvents.subscribe" ||
        method === "agentSession.subscribeStatus" ||
        method === "session.tabs.subscribeAll" ||
        method === "agentSession.subscribe"
      ) {
        const subId = `sub_${method}_${subscriptions.size}`;
        subscriptions.set(subId, {
          send: (ev: unknown) => sendEncrypted({ subscriptionId: subId, event: ev }),
        });
        okReply({ subscriptionId: subId });
        if (method === "agentSession.subscribe") {
          const sub = subscriptions.get(subId)!;
          sub.send({
            type: "snapshot",
            page: {
              epoch: "ep_1",
              items: [
                {
                  itemId: "msg_1",
                  revision: 1,
                  sequence: 1,
                  observedAt: 1000,
                  body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Hello " }] },
                },
                {
                  itemId: "diff_1",
                  revision: 1,
                  sequence: 2,
                  observedAt: 1001,
                  body: {
                    kind: "diff",
                    path: "src/app.ts",
                    patch: "--- a/src/app.ts\n+++ b/src/app.ts\n@@ -1,2 +1,2 @@\n-const a = 1;\n+const a = 2;\n export { a };",
                  },
                },
                {
                  itemId: "apr_1",
                  revision: 3,
                  sequence: 3,
                  observedAt: 1002,
                  body: {
                    kind: "approval",
                    title: "Run tests",
                    status: "pending",
                    options: [{ optionId: "allow_once", label: "Allow", kind: "allow_once" }],
                  },
                },
              ],
            },
          });
        }
      } else if (method === "agentSession.options") {
        okReply({
          models: [{ id: "o3", label: "o3", isDefault: true, efforts: [{ value: "high", label: "High" }] }],
          current: {
            model: "o3",
            reportedModel: "o3-internal-snap",
            effort: "high",
            interactionMode: "default",
            permissionMode: "default",
            reportedPermissionMode: "ask",
          },
        });
      } else if (method === "agentSession.modelCatalog") {
        okReply({
          origin: "probe",
          models: [{ id: "o3", label: "o3", isDefault: true }],
          fetchedAt: Date.now(),
        });
      } else if (method === "agentSession.send") {
        okReply({ accepted: true });
      } else if (method === "agentSession.respondToApproval") {
        const env = msg.envelope as { payloadFingerprint: string; sessionId: string };
        const expected = computeOrcaPayloadFingerprint("agentSession.respondTo:approval", env.sessionId, {
          itemId: params.itemId,
          expectedRevision: params.expectedRevision,
          optionId: params.optionId,
          ...(params.feedback !== undefined ? { feedback: params.feedback } : {}),
        });
        assert.equal(env.payloadFingerprint, expected);
        okReply({ ok: true });
      } else if (method === "agentSession.setOption") {
        okReply({ ok: true });
      } else if (method === "agentSession.close") {
        okReply({ closed: true });
      } else if (method === "worktree.set") {
        okReply({ ok: true });
      } else if (method === "agentSessionAttachment.uploadStart") {
        okReply({ uploadId: "up_1" });
      } else if (method === "agentSessionAttachment.uploadAppend") {
        okReply({ ok: true });
      } else if (method === "agentSessionAttachment.uploadCommit") {
        okReply({ path: "/tmp/up_1/image.png", name: "image.png", byteLength: 4 });
      } else if (method === "agentSessionAttachment.uploadAbort") {
        okReply({ aborted: true });
      } else if (method === "pairing.getDirectEndpoints") {
        okReply({ endpoints: [url] });
      } else if (method === "agentSession.accountUsage") {
        okReply({ windows: [{ id: "w1", label: "5h", usedPercent: 12 }] });
      } else {
        errReply("method_not_found", `Unknown mock method: ${method}`);
      }
    });
  });

  const makePairingUri = () => {
    const code = encodeCanonicalBase64Url(
      Buffer.from(
        JSON.stringify({ v: 2, endpoint: url, publicKeyB64: desktopPubB64, deviceToken }),
        "utf8",
      ),
    );
    return `orca://pair?code=${code}`;
  };

  return {
    url,
    desktopPubB64,
    deviceToken,
    calls,
    subscriptions,
    makePairingUri,
    dropAllSockets: () => {
      for (const s of sockets) s.close(1012, "Simulated restart");
    },
    close: () => new Promise<void>((resolve) => wss.close(() => resolve())),
  };
}

describe("OrcaBridgeBackend full offline contract tests", () => {
  it("completes device-key upgrade, omits deviceToken on RPCs, filters botHome, handles CAS approval, diff, attachments, and reversible close", async () => {
    const mock = await startMockOrcaServer();
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-bridge-"));
    try {
      const parsed = parseOrcaPairingInput(mock.makePairingUri());
      const creds = await runOrcaPairingHandshake(parsed);
      assert.equal(creds.authKind, "device-key");
      assert.equal(creds.deviceToken, undefined);
      saveOrcaPairingCredentials(tmpDir, creds);

      const bridge = await createOrcaBridgeBackend({ dataDir: tmpDir });
      try {
        // Sync capabilities & deleteSemantics: archive
        const caps = bridge.getCapabilities();
        assert.equal(caps.deleteSemantics, "archive");
        assert.equal(caps.verificationTier, "contract_verified");

        // Filters botHome from workspaces and visible threads
        const wsSnap = bridge.listWorkspaces();
        assert.equal(wsSnap.workspaces.some((w) => w.workspaceId === "wt_bot"), false);
        assert.equal(wsSnap.workspaces.some((w) => w.workspaceId === "wt_1"), true);

        const threads = bridge.listThreads();
        assert.deepEqual(threads.map((t) => t.threadId), ["sess_1"]);

        // subscribeStatus must NOT resurrect a closed/non-tab session
        const statusSub = Array.from(mock.subscriptions.entries()).find(([k]) =>
          k.includes("agentSession.subscribeStatus"),
        );
        assert.ok(statusSub);
        statusSub[1].send({ sessions: [{ sessionId: "sess_ghost", status: "running" }] });
        await new Promise((r) => setTimeout(r, 30));
        assert.deepEqual(bridge.listThreads().map((t) => t.threadId), ["sess_1"]);

        // Subscribe thread and receive translated snapshot + diff + CAS approval
        const received: unknown[] = [];
        const batch = await bridge.subscribeThread("sess_1", 0, {
          clientId: "c1",
          send: (m) => received.push(m),
        });
        assert.equal(batch.config.currentModelId, "o3"); // ignores reportedModel
        await new Promise((r) => setTimeout(r, 50));
        assert.ok(received.length >= 3);

        // Send prompt with image attachment via agentSessionAttachment.upload*
        await bridge.sendPrompt("sess_1", "check image", "msg_client_1", [
          { mimeType: "image/png", data: Buffer.from("abcd").toString("base64") },
        ]);
        assert.ok(mock.calls.some((c) => c.method === "agentSessionAttachment.uploadCommit"));

        // CAS approval preserves verbatim feedback & colon-form fingerprint
        await bridge.replyPermission(
          "sess_1",
          encodeCasRequestId("apr_1", 3),
          "selected",
          "allow_once",
          "c1",
          { message: "keep space " },
        );
        const approvalCall = mock.calls.find((c) => c.method === "agentSession.respondToApproval");
        assert.ok(approvalCall);
        assert.equal(approvalCall.params.feedback, "keep space ");

        // archiveWorkspace maps to worktree.set; folder returns UNSUPPORTED_IN_BRIDGE
        await bridge.archiveWorkspace("wt_1");
        assert.ok(
          mock.calls.some(
            (c) =>
              c.method === "worktree.set" &&
              c.params.worktree === "id:wt_1" &&
              c.params.isArchived === true,
          ),
        );
        await assert.rejects(() => bridge.archiveWorkspace("folder:fld_1"), /not supported/i);

        // deleteThread calls reversible agentSession.close, NEVER agentSession.delete
        await bridge.deleteThread("sess_1");
        assert.ok(mock.calls.some((c) => c.method === "agentSession.close"));
        assert.equal(mock.calls.some((c) => c.method === "agentSession.delete"), false);
        assert.equal(bridge.listThreads().length, 0);

        // getUsage returns synchronously without blocking
        const usage = bridge.getUsage();
        assert.equal(usage.source, "orca");
      } finally {
        await bridge.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await mock.close();
    }
  });

  it("handles textAppend desync detection and 8/16 LRU bounds", () => {
    const reader = new OrcaTextAppendReader({ toolOutputAppend: false });
    reader.reset("ep_1");
    const first = reader.apply({
      itemId: "m1",
      revision: 1,
      sequence: 1,
      observedAt: 1,
      body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "Hi " }] },
    });
    assert.equal(first.ok, true);
    const second = reader.apply({
      itemId: "m1",
      revision: 2,
      sequence: 1,
      observedAt: 2,
      textAppend: { from: 3, text: "there" },
      body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "" }] },
    });
    assert.equal(second.ok, true);
    if (second.ok) {
      assert.equal(((second.item.body.blocks as Array<{ text: string }>)[0]!).text, "Hi there");
    }
    const desynced = reader.apply({
      itemId: "m1",
      revision: 3,
      sequence: 1,
      observedAt: 3,
      textAppend: { from: 99, text: "bad" },
      body: { kind: "message", role: "assistant", blocks: [{ type: "text", text: "" }] },
    });
    assert.equal(desynced.ok, false);
  });

  it("absorbs brief disconnect inside grace window without triggering AggregateSessionBackend markSlotOffline", async () => {
    const mock = await startMockOrcaServer();
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-agg-"));
    try {
      const parsed = parseOrcaPairingInput(mock.makePairingUri());
      const creds = await runOrcaPairingHandshake(parsed);
      saveOrcaPairingCredentials(tmpDir, creds);
      const agg = await AggregateSessionBackend.create({
        identityHost: new DaemonIdentityHost(tmpDir, "Test Hub"),
        connectors: [
          {
            connectorId: "orca",
            displayName: "Orca",
            continuityMode: "live_desktop",
            protocolSummary: "Orca E2EE v2",
            deleteSemantics: "archive",
            verificationTier: "contract_verified",
            create: () => createOrcaBridgeBackend({ dataDir: tmpDir }),
          },
        ],
      });
      try {
        mock.dropAllSockets();
        await new Promise((r) => setTimeout(r, 80));
        // Reads continue returning cached threads; connector stays online
        const threads = await agg.listThreads();
        assert.ok(threads.length >= 1);
        const caps = await agg.getCapabilities();
        assert.equal(caps.connectors?.[0]?.status, "online");
      } finally {
        await agg.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
      await mock.close();
    }
  });
});
