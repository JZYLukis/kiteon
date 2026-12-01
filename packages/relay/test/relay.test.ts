import assert from "node:assert/strict";
import net from "node:net";
import test from "node:test";
import { WebSocket } from "ws";
import {
  buildRelayEndpoints,
  computeHandshakeTranscript,
  computeRelayChannelId,
  computeSharedSecret,
  deriveTransportKeys,
  EncryptedChannel,
  fromBase64Url,
  generateEphemeralKeyPair,
  generateIdentityKeyPair,
  NONCE_BYTES,
  PROTOCOL_VERSION,
  randomBytes,
  signRelayDaemonAuth,
  toBase64Url,
} from "@kiteon/protocol";
import {
  CfRelayEnv,
  CfWebSocket,
  CfWebSocketPair,
  computeRelayChannelIdWebCrypto,
  handleCfRelayFetch,
  KiteonRelayRoom,
  KiteonRelayServer,
  ObservedRelayFrame,
  verifyRelayDaemonAuthWebCrypto,
} from "../src/index.js";

class MessageQueue {
  private readonly items: string[] = [];
  private readonly waiters: Array<(msg: string) => void> = [];
  private closed = false;

  constructor(ws: WebSocket) {
    ws.on("message", (data) => {
      const text = typeof data === "string" ? data : Buffer.isBuffer(data) ? data.toString("utf8") : Buffer.from(data as ArrayBuffer).toString("utf8");
      const waiter = this.waiters.shift();
      if (waiter) {
        waiter(text);
      } else {
        this.items.push(text);
      }
    });
    ws.on("close", () => {
      this.closed = true;
    });
  }

  next(timeoutMs = 3000): Promise<string> {
    const existing = this.items.shift();
    if (existing !== undefined) return Promise.resolve(existing);
    if (this.closed) return Promise.reject(new Error("WebSocket closed before message arrived"));
    return new Promise<string>((resolve, reject) => {
      const timer = setTimeout(() => {
        const idx = this.waiters.indexOf(onMsg);
        if (idx >= 0) this.waiters.splice(idx, 1);
        reject(new Error("Timed out waiting for WebSocket message"));
      }, timeoutMs);
      const onMsg = (msg: string) => {
        clearTimeout(timer);
        resolve(msg);
      };
      this.waiters.push(onMsg);
    });
  }

  async nextJson<T = Record<string, unknown>>(timeoutMs = 3000): Promise<T> {
    return JSON.parse(await this.next(timeoutMs)) as T;
  }
}

function openWs(url: string): Promise<{ ws: WebSocket; q: MessageQueue }> {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url);
    const q = new MessageQueue(ws);
    ws.once("open", () => resolve({ ws, q }));
    ws.once("error", reject);
  });
}

async function waitUntil(predicate: () => boolean, timeoutMs = 1000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await new Promise((r) => setTimeout(r, 10));
  }
  assert.ok(predicate(), "Timed out waiting for condition");
}

function waitClose(ws: WebSocket, timeoutMs = 3000): Promise<{ code: number; reason: string }> {
  if (ws.readyState === WebSocket.CLOSED) {
    return Promise.resolve({ code: 1000, reason: "" });
  }
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("Timed out waiting for WebSocket close")), timeoutMs);
    ws.once("close", (code, reasonBuf) => {
      clearTimeout(timer);
      resolve({ code, reason: reasonBuf.toString("utf8") });
    });
  });
}

function expectUpgradeHttpError(url: string, expectedStatus: number): Promise<void> {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url);
    ws.once("unexpected-response", (_req, res) => {
      try {
        assert.equal(res.statusCode, expectedStatus);
        res.resume();
        resolve();
      } catch (err) {
        reject(err);
      }
    });
    ws.once("open", () => {
      ws.close();
      reject(new Error(`Expected HTTP ${expectedStatus} rejection, but WebSocket opened`));
    });
    ws.once("error", () => {
      // Expected after unexpected-response
    });
  });
}

async function authenticateDaemon(
  daemonUrl: string,
  daemonId: { publicKey: Uint8Array; privateKey: Uint8Array },
  channelId: string,
  accessToken?: string,
): Promise<{ ws: WebSocket; q: MessageQueue }> {
  const conn = await openWs(daemonUrl);
  const challengeFrame = await conn.q.nextJson<{ type: string; v: number; challenge: string }>();
  assert.equal(challengeFrame.type, "relay_challenge");
  assert.equal(challengeFrame.v, PROTOCOL_VERSION);
  const challengeBytes = fromBase64Url(challengeFrame.challenge, NONCE_BYTES);
  const sig = signRelayDaemonAuth(channelId, challengeBytes, daemonId.privateKey);
  conn.ws.send(
    JSON.stringify({
      type: "relay_auth",
      v: PROTOCOL_VERSION,
      daemonIdentityPub: toBase64Url(daemonId.publicKey),
      sig: toBase64Url(sig),
      ...(accessToken ? { accessToken } : {}),
    }),
  );
  const readyFrame = await conn.q.nextJson<{ type: string; v: number; channelId: string }>();
  assert.equal(readyFrame.type, "relay_ready");
  assert.equal(readyFrame.channelId, channelId);
  return conn;
}

test("Relay health endpoint, custom basePath, and HTTP upgrade hardening (query & bad channel rejection)", async () => {
  const relay = new KiteonRelayServer({ host: "127.0.0.1", port: 0, basePath: "/kiteon-relay/" });
  const info = await relay.start();
  try {
    const httpBase = info.baseUrl.replace(/^ws:/, "http:");
    const healthRes = await fetch(`${httpBase}/health`);
    assert.equal(healthRes.status, 200);
    assert.deepEqual(await healthRes.json(), { ok: true, service: "kiteon-relay", v: 1 });

    const notFound = await fetch(`${httpBase}/unknown`);
    assert.equal(notFound.status, 404);

    const daemonId = generateIdentityKeyPair();
    const channelId = computeRelayChannelId(daemonId.publicKey);

    // Query parameters on /d/ or /c/ must be rejected with 400 (prevents token leaks in proxy logs)
    await expectUpgradeHttpError(`${info.baseUrl}/d/${channelId}?token=should_never_be_in_url`, 400);
    await expectUpgradeHttpError(`${info.baseUrl}/c/${channelId}?foo=bar`, 400);

    // Invalid channelId rejected with 404
    await expectUpgradeHttpError(`${info.baseUrl}/d/not-a-valid-channel`, 404);
    await expectUpgradeHttpError(`${info.baseUrl}/c/not-a-valid-channel`, 404);
  } finally {
    await relay.stop();
  }
});

test("Relay daemon authentication enforces accessToken, channel binding, Ed25519 signature, timeout, and text frames", async () => {
  const relay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    accessToken: "top-secret-owner-token-2026",
    authTimeoutMs: 180,
  });
  const info = await relay.start();
  try {
    const daemonA = generateIdentityKeyPair();
    const daemonB = generateIdentityKeyPair();
    const channelA = computeRelayChannelId(daemonA.publicKey);
    const { daemonUrl } = buildRelayEndpoints(info.baseUrl, channelA);

    // 1. Missing accessToken -> UNAUTHORIZED
    {
      const { ws, q } = await openWs(daemonUrl);
      const ch = await q.nextJson<{ challenge: string }>();
      const sig = signRelayDaemonAuth(channelA, fromBase64Url(ch.challenge, 32), daemonA.privateKey);
      const closed = waitClose(ws);
      ws.send(
        JSON.stringify({
          type: "relay_auth",
          v: 1,
          daemonIdentityPub: toBase64Url(daemonA.publicKey),
          sig: toBase64Url(sig),
        }),
      );
      const err = await q.nextJson<{ type: string; code: string }>();
      assert.equal(err.type, "relay_error");
      assert.equal(err.code, "UNAUTHORIZED");
      assert.equal((await closed).code, 1008);
    }

    // 2. Wrong accessToken -> UNAUTHORIZED
    {
      const { ws, q } = await openWs(daemonUrl);
      const ch = await q.nextJson<{ challenge: string }>();
      const sig = signRelayDaemonAuth(channelA, fromBase64Url(ch.challenge, 32), daemonA.privateKey);
      const closed = waitClose(ws);
      ws.send(
        JSON.stringify({
          type: "relay_auth",
          v: 1,
          daemonIdentityPub: toBase64Url(daemonA.publicKey),
          sig: toBase64Url(sig),
          accessToken: "wrong-token",
        }),
      );
      const err = await q.nextJson<{ type: string; code: string }>();
      assert.equal(err.code, "UNAUTHORIZED");
      assert.equal((await closed).code, 1008);
    }

    // 3. Channel mismatch (daemonB trying to claim daemonA's channelId) -> CHANNEL_MISMATCH
    {
      const { ws, q } = await openWs(daemonUrl);
      const ch = await q.nextJson<{ challenge: string }>();
      const sig = signRelayDaemonAuth(channelA, fromBase64Url(ch.challenge, 32), daemonB.privateKey);
      const closed = waitClose(ws);
      ws.send(
        JSON.stringify({
          type: "relay_auth",
          v: 1,
          daemonIdentityPub: toBase64Url(daemonB.publicKey),
          sig: toBase64Url(sig),
          accessToken: "top-secret-owner-token-2026",
        }),
      );
      const err = await q.nextJson<{ type: string; code: string }>();
      assert.equal(err.code, "CHANNEL_MISMATCH");
      assert.equal((await closed).code, 1008);
    }

    // 4. Tampered Ed25519 signature -> INVALID_SIGNATURE
    {
      const { ws, q } = await openWs(daemonUrl);
      const ch = await q.nextJson<{ challenge: string }>();
      const sig = signRelayDaemonAuth(channelA, fromBase64Url(ch.challenge, 32), daemonA.privateKey);
      sig[0] = sig[0]! ^ 0xff;
      const closed = waitClose(ws);
      ws.send(
        JSON.stringify({
          type: "relay_auth",
          v: 1,
          daemonIdentityPub: toBase64Url(daemonA.publicKey),
          sig: toBase64Url(sig),
          accessToken: "top-secret-owner-token-2026",
        }),
      );
      const err = await q.nextJson<{ type: string; code: string }>();
      assert.equal(err.code, "INVALID_SIGNATURE");
      assert.equal((await closed).code, 1008);
    }

    // 5. Silent daemon -> AUTH_TIMEOUT
    {
      const { ws, q } = await openWs(daemonUrl);
      await q.nextJson(); // challenge
      const closed = waitClose(ws);
      const err = await q.nextJson<{ type: string; code: string }>();
      assert.equal(err.code, "AUTH_TIMEOUT");
      assert.equal((await closed).code, 1008);
    }

    // 6. Binary frame rejected with 1003
    {
      const { ws, q } = await openWs(daemonUrl);
      await q.nextJson(); // challenge
      const closed = waitClose(ws);
      ws.send(Buffer.from([0xde, 0xad, 0xbe, 0xef]));
      const err = await q.nextJson<{ type: string; code: string }>();
      assert.equal(err.code, "INVALID_FRAME");
      assert.equal((await closed).code, 1003);
    }

    assert.equal(relay.activeChannelCount, 0);
  } finally {
    await relay.stop();
  }
});

test("Relay DAEMON_OFFLINE fast-fail, multi-client blind E2EE forwarding, zero-plaintext wire capture, and takeover", async () => {
  const observed: ObservedRelayFrame[] = [];
  const relay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    maxChannels: 2,
    maxClientsPerChannel: 2,
    onObservedFrame: (ev) => observed.push(ev),
  });
  const info = await relay.start();

  try {
    const daemonId = generateIdentityKeyPair();
    const channelId = computeRelayChannelId(daemonId.publicKey);
    const { daemonUrl, clientUrl } = buildRelayEndpoints(info.baseUrl, channelId);

    // 1. Offline client fast-fail -> DAEMON_OFFLINE + close 1013
    {
      const { ws, q } = await openWs(clientUrl);
      const closed = waitClose(ws);
      const err = await q.nextJson<{ type: string; v: number; code: string }>();
      assert.equal(err.type, "handshake_error");
      assert.equal(err.v, PROTOCOL_VERSION);
      assert.equal(err.code, "DAEMON_OFFLINE");
      assert.equal((await closed).code, 1013);
    }

    // 2. Authenticate daemon uplink & verify keepalive ping/pong
    const daemon = await authenticateDaemon(daemonUrl, daemonId, channelId);
    assert.equal(relay.activeChannelCount, 1);
    daemon.ws.send(JSON.stringify({ type: "ping", ts: 123456 }));
    assert.deepEqual(await daemon.q.nextJson(), { type: "pong", ts: 123456 });

    // 3. Connect two concurrent clients and exchange real E2EE AES-256-GCM frames
    const client1 = await openWs(clientUrl);
    const open1 = await daemon.q.nextJson<{ type: string; connId: string }>();
    assert.equal(open1.type, "open");

    const client2 = await openWs(clientUrl);
    const open2 = await daemon.q.nextJson<{ type: string; connId: string }>();
    assert.equal(open2.type, "open");
    assert.notEqual(open1.connId, open2.connId);
    assert.equal(relay.getClientCount(channelId), 2);

    // 3rd client hits maxClientsPerChannel = 2 -> rejected with 1013
    {
      const { ws } = await openWs(clientUrl);
      assert.equal((await waitClose(ws)).code, 1013);
    }

    // Derive independent E2EE channels for client1 and client2
    const makePair = (clientName: string) => {
      const cId = generateIdentityKeyPair();
      const cEph = generateEphemeralKeyPair();
      const dEph = generateEphemeralKeyPair();
      const transcript = computeHandshakeTranscript({
        clientIdentityPub: cId.publicKey,
        daemonIdentityPub: daemonId.publicKey,
        clientEphPub: cEph.publicKey,
        daemonEphPub: dEph.publicKey,
        clientNonce: randomBytes(32),
        daemonNonce: randomBytes(32),
        clientId: clientName,
      });
      const ss = computeSharedSecret(cEph.privateKey, dEph.publicKey);
      const keys = deriveTransportKeys(ss, transcript);
      return {
        clientEnc: new EncryptedChannel("client", keys),
        daemonEnc: new EncryptedChannel("daemon", keys),
      };
    };

    const e2ee1 = makePair("mobile-1");
    const e2ee2 = makePair("mobile-2");

    const sentinels = [
      "SECRET_USER_PROMPT_ALPHA_9911",
      "SECRET_ASSISTANT_REPLY_BETA_8822",
      "SECRET_DIFF_PAYLOAD_GAMMA_7733",
      "SECRET_SECOND_CLIENT_DELTA_6644",
    ];

    // client1 -> daemon
    client1.ws.send(JSON.stringify(e2ee1.clientEnc.encryptJson({ prompt: sentinels[0], diff: sentinels[2] })));
    const fwd1 = await daemon.q.nextJson<{ type: string; connId: string; payload: string }>();
    assert.equal(fwd1.type, "data");
    assert.equal(fwd1.connId, open1.connId);
    assert.deepEqual(e2ee1.daemonEnc.decryptJson(JSON.parse(fwd1.payload)), {
      prompt: sentinels[0],
      diff: sentinels[2],
    });

    // client2 -> daemon (also send raw non-JSON opaque string to prove relay never JSON.parses client payloads!)
    client2.ws.send(JSON.stringify(e2ee2.clientEnc.encryptJson({ prompt: sentinels[3] })));
    const fwd2 = await daemon.q.nextJson<{ type: string; connId: string; payload: string }>();
    assert.equal(fwd2.connId, open2.connId);
    assert.deepEqual(e2ee2.daemonEnc.decryptJson(JSON.parse(fwd2.payload)), { prompt: sentinels[3] });

    const opaqueNonJson = "<<<opaque-not-json-frame>>>";
    client2.ws.send(opaqueNonJson);
    const fwdOpaque = await daemon.q.nextJson<{ type: string; connId: string; payload: string }>();
    assert.equal(fwdOpaque.payload, opaqueNonJson);

    // daemon -> client1
    const replyEnv = e2ee1.daemonEnc.encryptJson({ reply: sentinels[1] });
    daemon.ws.send(JSON.stringify({ type: "data", connId: open1.connId, payload: JSON.stringify(replyEnv) }));
    const client1Got = await client1.q.nextJson();
    assert.deepEqual(e2ee1.clientEnc.decryptJson(client1Got as never), { reply: sentinels[1] });

    // ZERO-KNOWLEDGE WIRE CAPTURE ASSERTION:
    // None of the plaintext sentinels may appear anywhere in any frame observed by the relay.
    assert.ok(observed.length >= 4);
    for (const frame of observed) {
      for (const secret of sentinels) {
        assert.equal(frame.payload.includes(secret), false, `Relay wire leaked plaintext sentinel: ${secret}`);
      }
    }

    // 4. Daemon-initiated close disconnects client2 cleanly without echoing close back
    const c2Closed = waitClose(client2.ws);
    daemon.ws.send(JSON.stringify({ type: "close", connId: open2.connId, code: 4000, reason: "session_ended" }));
    const c2CloseInfo = await c2Closed;
    assert.equal(c2CloseInfo.code, 4000);
    assert.equal(relay.getClientCount(channelId), 1);

    // 5. Stale daemon uplink takeover: new authenticated daemon replaces old uplink & disconnects old clients
    const oldDaemonClosed = waitClose(daemon.ws);
    const oldClient1Closed = waitClose(client1.ws);
    const daemon2 = await authenticateDaemon(daemonUrl, daemonId, channelId);
    assert.equal((await oldDaemonClosed).code, 4001);
    assert.equal((await oldClient1Closed).code, 1012);
    assert.equal(relay.activeChannelCount, 1);

    // New client attaches cleanly to replacement daemon
    const client3 = await openWs(clientUrl);
    const open3 = await daemon2.q.nextJson<{ type: string; connId: string }>();
    assert.equal(open3.type, "open");

    // Client-initiated close notifies daemon2
    client3.ws.close(1000, "done");
    const closeNotif = await daemon2.q.nextJson<{ type: string; connId: string; code: number }>();
    assert.equal(closeNotif.type, "close");
    assert.equal(closeNotif.connId, open3.connId);
    assert.equal(closeNotif.code, 1000);

    // 6. maxChannels = 2 limit enforcement (channel1 + channel2 succeed; channel3 gets LIMIT_EXCEEDED)
    const daemonExtra1 = generateIdentityKeyPair();
    const channelExtra1 = computeRelayChannelId(daemonExtra1.publicKey);
    const dExtra1 = await authenticateDaemon(
      buildRelayEndpoints(info.baseUrl, channelExtra1).daemonUrl,
      daemonExtra1,
      channelExtra1,
    );
    assert.equal(relay.activeChannelCount, 2);

    const daemonExtra2 = generateIdentityKeyPair();
    const channelExtra2 = computeRelayChannelId(daemonExtra2.publicKey);
    const overLimit = await openWs(buildRelayEndpoints(info.baseUrl, channelExtra2).daemonUrl);
    const overLimitClosed = waitClose(overLimit.ws);
    const overLimitErr = await overLimit.q.nextJson<{ type: string; code: string }>();
    assert.equal(overLimitErr.type, "relay_error");
    assert.equal(overLimitErr.code, "LIMIT_EXCEEDED");
    assert.equal((await overLimitClosed).code, 1013);

    dExtra1.ws.close();
    await waitUntil(() => relay.activeChannelCount === 1);

    // Daemon2 disconnect frees remaining channel
    daemon2.ws.close();
    await waitUntil(() => relay.activeChannelCount === 0);
  } finally {
    await relay.stop();
  }
});

test("Cloudflare Workers KiteonRelayRoom + WebCrypto Ed25519 achieves exact protocol parity", async () => {
  const daemonId = generateIdentityKeyPair();
  const nodeChannelId = computeRelayChannelId(daemonId.publicKey);
  const webCryptoChannelId = await computeRelayChannelIdWebCrypto(daemonId.publicKey);
  assert.equal(webCryptoChannelId, nodeChannelId);

  const challenge = randomBytes(32);
  const sig = signRelayDaemonAuth(nodeChannelId, challenge, daemonId.privateKey);
  assert.equal(await verifyRelayDaemonAuthWebCrypto(nodeChannelId, challenge, sig, daemonId.publicKey), true);
  const badSig = new Uint8Array(sig);
  badSig[1] = badSig[1]! ^ 0x01;
  assert.equal(await verifyRelayDaemonAuthWebCrypto(nodeChannelId, challenge, badSig, daemonId.publicKey), false);

  // Build in-memory linked CfWebSocketPair to exercise KiteonRelayRoom + handleCfRelayFetch
  class MockCfSocket implements CfWebSocket {
    peer!: MockCfSocket;
    closed = false;
    closeCode?: number;
    readonly sent: string[] = [];
    private readonly listeners: Record<string, Array<(ev: unknown) => void>> = {
      message: [],
      close: [],
      error: [],
    };
    accept(): void {}
    addEventListener(type: "message" | "close" | "error", listener: (ev: never) => void): void {
      this.listeners[type]!.push(listener as (ev: unknown) => void);
    }
    send(data: string): void {
      if (this.closed) return;
      this.peer.sent.push(data);
      for (const fn of this.peer.listeners.message!) {
        fn({ data });
      }
    }
    close(code = 1000, reason = ""): void {
      if (this.closed) return;
      this.closed = true;
      this.closeCode = code;
      if (!this.peer.closed) {
        this.peer.closed = true;
        this.peer.closeCode = code;
        for (const fn of this.peer.listeners.close!) {
          fn({ code, reason });
        }
      }
    }
  }

  const socketsByReq: MockCfSocket[] = [];
  const createPair = (): CfWebSocketPair => {
    const a = new MockCfSocket();
    const b = new MockCfSocket();
    a.peer = b;
    b.peer = a;
    socketsByReq.push(a);
    return { 0: a, 1: b };
  };

  const rooms = new Map<string, KiteonRelayRoom>();
  const env: CfRelayEnv = {
    RELAY_ACCESS_TOKEN: "cf-secret-token",
    RELAY_ROOM: {
      idFromName: (name) => name,
      get: (id) => {
        const key = String(id);
        let room = rooms.get(key);
        if (!room) {
          room = new KiteonRelayRoom({}, env, {
            createWebSocketPair: createPair,
            createUpgradeResponse: () => new Response(null, { status: 200 }),
          });
          rooms.set(key, room);
        }
        return room;
      },
    },
  };

  try {
    // Health & query rejection
    const health = await handleCfRelayFetch(new Request("https://relay.example.com/health"), env);
    assert.equal(health.status, 200);
    assert.deepEqual(await health.json(), { ok: true, service: "kiteon-relay", v: 1 });

    const badQuery = await handleCfRelayFetch(
      new Request(`https://relay.example.com/d/${nodeChannelId}?token=leak`, { headers: { upgrade: "websocket" } }),
      env,
    );
    assert.equal(badQuery.status, 400);

    // Offline client fast-fail
    await handleCfRelayFetch(
      new Request(`https://relay.example.com/c/${nodeChannelId}`, { headers: { upgrade: "websocket" } }),
      env,
    );
    const offlineClient = socketsByReq.pop()!;
    assert.equal(JSON.parse(offlineClient.sent[0]!).code, "DAEMON_OFFLINE");
    assert.equal(offlineClient.closeCode, 1013);

    // Daemon WebCrypto auth
    await handleCfRelayFetch(
      new Request(`https://relay.example.com/d/${nodeChannelId}`, { headers: { upgrade: "websocket" } }),
      env,
    );
    const daemonClientSide = socketsByReq.pop()!;
    const cfChallenge = JSON.parse(daemonClientSide.sent.shift()!) as { type: string; challenge: string };
    assert.equal(cfChallenge.type, "relay_challenge");
    const cfSig = signRelayDaemonAuth(nodeChannelId, fromBase64Url(cfChallenge.challenge, 32), daemonId.privateKey);
    daemonClientSide.send(
      JSON.stringify({
        type: "relay_auth",
        v: 1,
        daemonIdentityPub: toBase64Url(daemonId.publicKey),
        sig: toBase64Url(cfSig),
        accessToken: "cf-secret-token",
      }),
    );
    // Allow async WebCrypto verification microtasks to settle
    await new Promise((r) => setTimeout(r, 30));
    const ready = JSON.parse(daemonClientSide.sent.shift()!) as { type: string; channelId: string };
    assert.equal(ready.type, "relay_ready");
    assert.equal(ready.channelId, nodeChannelId);

    // Blind client forwarding through CF Worker Durable Object
    await handleCfRelayFetch(
      new Request(`https://relay.example.com/c/${nodeChannelId}`, { headers: { upgrade: "websocket" } }),
      env,
    );
    const phoneClientSide = socketsByReq.pop()!;
    const openMsg = JSON.parse(daemonClientSide.sent.shift()!) as { type: string; connId: string };
    assert.equal(openMsg.type, "open");

    phoneClientSide.send('{"type":"enc","v":1,"n":1,"ct":"ciphertext-c2d"}');
    const dataToDaemon = JSON.parse(daemonClientSide.sent.shift()!) as { type: string; connId: string; payload: string };
    assert.equal(dataToDaemon.type, "data");
    assert.equal(dataToDaemon.connId, openMsg.connId);
    assert.equal(dataToDaemon.payload, '{"type":"enc","v":1,"n":1,"ct":"ciphertext-c2d"}');

    daemonClientSide.send(
      JSON.stringify({ type: "data", connId: openMsg.connId, payload: '{"type":"enc","v":1,"n":1,"ct":"ciphertext-d2c"}' }),
    );
    assert.equal(phoneClientSide.sent.shift(), '{"type":"enc","v":1,"n":1,"ct":"ciphertext-d2c"}');

    // Keepalive ping/pong
    daemonClientSide.send(JSON.stringify({ type: "ping", ts: 987654 }));
    assert.deepEqual(JSON.parse(daemonClientSide.sent.shift()!), { type: "pong", ts: 987654 });
  } finally {
    for (const room of rooms.values()) {
      room.dispose();
    }
  }
});

test("Adversarial review regressions: malformed HTTP target (P1-1), escape-expansion cap (P1-4), send failure safety (P1-5), CF pending auth cap (P2-6), non-GET upgrade (P2-8)", async () => {
  // P1-1 + P1-4 on Node server
  const relay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    maxClientPayloadBytes: 1024, // maxDaemonPayloadBytes = 1024 + 256 KiB -> test with small custom payload? Wait:
  });
  const info = await relay.start();
  try {
    // P1-1: Send malformed HTTP request target via raw TCP; relay must reply 400 and stay alive
    const rawResp = await new Promise<string>((resolve, reject) => {
      const sock = net.createConnection({ host: "127.0.0.1", port: info.port }, () => {
        sock.write("GET http://[invalid HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
      });
      let acc = "";
      sock.on("data", (chunk) => {
        acc += chunk.toString("utf8");
      });
      sock.on("end", () => resolve(acc));
      sock.on("error", reject);
    });
    assert.match(rawResp, /^HTTP\/1\.1 400 /);

    // Server must still respond 200 to /health
    const health = await fetch(`http://127.0.0.1:${info.port}/health`);
    assert.equal(health.status, 200);
  } finally {
    await relay.stop();
  }

  // P1-4 on Node server: JSON escape inflation (\u0000 expands 1 byte -> 6 bytes) must isolate offending client (1009) without dropping daemon
  const smallRelay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    maxClientPayloadBytes: 64 * 1024, // 64 KiB raw -> maxDaemonPayloadBytes = 320 KiB; 60 KiB of \x00 expands to ~360 KiB!
  });
  const smallInfo = await smallRelay.start();
  try {
    const daemonId = generateIdentityKeyPair();
    const channelId = computeRelayChannelId(daemonId.publicKey);
    const { daemonUrl, clientUrl } = buildRelayEndpoints(smallInfo.baseUrl, channelId);
    const daemon = await authenticateDaemon(daemonUrl, daemonId, channelId);
    const goodClient = await openWs(clientUrl);
    const goodOpen = await daemon.q.nextJson<{ type: string; connId: string }>();
    const evilClient = await openWs(clientUrl);
    const evilOpen = await daemon.q.nextJson<{ type: string; connId: string }>();

    const evilClosed = waitClose(evilClient.ws);
    // 60 KiB raw (< 64 KiB client cap), but JSON.stringify escapes each \x00 to \u0000 (~360 KiB > 320 KiB daemon cap)
    evilClient.ws.send("\u0000".repeat(60 * 1024));
    assert.equal((await evilClosed).code, 1009);
    const daemonCloseNotif = await daemon.q.nextJson<{ type: string; connId: string; code: number }>();
    assert.equal(daemonCloseNotif.type, "close");
    assert.equal(daemonCloseNotif.connId, evilOpen.connId);
    assert.equal(daemonCloseNotif.code, 1009);

    // Legitimate client and daemon remain completely healthy
    goodClient.ws.send("still-alive");
    const goodFwd = await daemon.q.nextJson<{ type: string; connId: string; payload: string }>();
    assert.equal(goodFwd.connId, goodOpen.connId);
    assert.equal(goodFwd.payload, "still-alive");

    goodClient.ws.close();
    daemon.ws.close();
  } finally {
    await smallRelay.stop();
  }

  // P1-4, P1-5, P2-6, P2-8 on Cloudflare Workers KiteonRelayRoom
  class ThrowCapableCfSocket implements CfWebSocket {
    peer!: ThrowCapableCfSocket;
    closed = false;
    closeCode?: number;
    throwOnNextSend = false;
    readonly sent: string[] = [];
    private readonly listeners: Record<string, Array<(ev: unknown) => void>> = { message: [], close: [], error: [] };
    accept(): void {}
    addEventListener(type: "message" | "close" | "error", listener: (ev: never) => void): void {
      this.listeners[type]!.push(listener as (ev: unknown) => void);
    }
    send(data: string): void {
      if (this.throwOnNextSend) {
        this.throwOnNextSend = false;
        throw new Error("Simulated broken WebSocket send");
      }
      if (this.closed) return;
      this.peer.sent.push(data);
      for (const fn of this.peer.listeners.message!) fn({ data });
    }
    close(code = 1000, reason = ""): void {
      if (this.closed) return;
      this.closed = true;
      this.closeCode = code;
      if (!this.peer.closed) {
        this.peer.closed = true;
        this.peer.closeCode = code;
        for (const fn of this.peer.listeners.close!) fn({ code, reason });
      }
    }
  }

  const cfDaemonId = generateIdentityKeyPair();
  const cfChannelId = computeRelayChannelId(cfDaemonId.publicKey);
  const createdPairs: Array<{ client: ThrowCapableCfSocket; server: ThrowCapableCfSocket }> = [];
  const room = new KiteonRelayRoom(
    {},
    {},
    {
      maxClientsPerChannel: 1,
      maxPendingDaemonAuth: 2,
      maxClientPayloadBytes: 64 * 1024,
      createWebSocketPair: () => {
        const a = new ThrowCapableCfSocket();
        const b = new ThrowCapableCfSocket();
        a.peer = b;
        b.peer = a;
        createdPairs.push({ client: a, server: b });
        return { 0: a, 1: b };
      },
      createUpgradeResponse: () => new Response(null, { status: 200 }),
    },
  );
  const cfEnv: CfRelayEnv = {
    RELAY_ROOM: { idFromName: (n) => n, get: () => room },
  };

  try {
    // P2-8: Non-GET WebSocket upgrade must be rejected with 405 before creating sockets or emitting open
    const postUpgrade = await handleCfRelayFetch(
      new Request(`https://relay.example.com/c/${cfChannelId}`, {
        method: "POST",
        headers: { upgrade: "websocket" },
      }),
      cfEnv,
    );
    assert.equal(postUpgrade.status, 405);
    assert.equal(createdPairs.length, 0);

    // P2-6: maxPendingDaemonAuth = 2 -> 3rd unauthenticated daemon upgrade returns 503
    const p1 = await room.fetch(
      new Request(`https://relay.example.com/d/${cfChannelId}`, { headers: { upgrade: "websocket" } }),
    );
    const p2 = await room.fetch(
      new Request(`https://relay.example.com/d/${cfChannelId}`, { headers: { upgrade: "websocket" } }),
    );
    const p3 = await room.fetch(
      new Request(`https://relay.example.com/d/${cfChannelId}`, { headers: { upgrade: "websocket" } }),
    );
    assert.equal(p1.status, 200);
    assert.equal(p2.status, 200);
    assert.equal(p3.status, 503);

    // Authenticate first pending daemon (frees pending slot) and close second pending daemon
    const dPair1 = createdPairs[0]!;
    const dPair2 = createdPairs[1]!;
    dPair2.client.close();
    const ch = JSON.parse(dPair1.client.sent.shift()!) as { challenge: string };
    const sig = signRelayDaemonAuth(cfChannelId, fromBase64Url(ch.challenge, 32), cfDaemonId.privateKey);
    dPair1.client.send(
      JSON.stringify({
        type: "relay_auth",
        v: 1,
        daemonIdentityPub: toBase64Url(cfDaemonId.publicKey),
        sig: toBase64Url(sig),
      }),
    );
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(JSON.parse(dPair1.client.sent.shift()!).type, "relay_ready");

    // P1-5: If daemonWs.send throws during client `open`, client gets DAEMON_OFFLINE (1013) and slot is NOT leaked!
    dPair1.server.throwOnNextSend = true;
    await room.fetch(new Request(`https://relay.example.com/c/${cfChannelId}`, { headers: { upgrade: "websocket" } }));
    const failedClient = createdPairs[createdPairs.length - 1]!.client;
    assert.equal(JSON.parse(failedClient.sent[0]!).code, "DAEMON_OFFLINE");
    assert.equal(failedClient.closeCode, 1013);

    // Next client MUST still succeed (proving the single maxClientsPerChannel=1 slot was NOT leaked)
    await room.fetch(new Request(`https://relay.example.com/c/${cfChannelId}`, { headers: { upgrade: "websocket" } }));
    const healthyClient = createdPairs[createdPairs.length - 1]!.client;
    const openFrame = JSON.parse(dPair1.client.sent.shift()!) as { type: string; connId: string };
    assert.equal(openFrame.type, "open");

    // P1-4 on CF Worker: JSON escape inflation isolates client (1009) without dropping daemon
    healthyClient.send("\u0000".repeat(60 * 1024));
    assert.equal(healthyClient.closeCode, 1009);
    const cfCloseNotif = JSON.parse(dPair1.client.sent.shift()!) as { type: string; connId: string; code: number };
    assert.equal(cfCloseNotif.type, "close");
    assert.equal(cfCloseNotif.connId, openFrame.connId);
    assert.equal(cfCloseNotif.code, 1009);

    // Round 1 audit: Unauthenticated > 16 KiB frame on CF Worker /d/<channelId> is rejected immediately with LIMIT_EXCEEDED (1009)
    await room.fetch(new Request(`https://relay.example.com/d/${cfChannelId}`, { headers: { upgrade: "websocket" } }));
    const bigPreAuthCf = createdPairs[createdPairs.length - 1]!.client;
    assert.equal(JSON.parse(bigPreAuthCf.sent.shift()!).type, "relay_challenge");
    bigPreAuthCf.send(`{"type":"relay_auth","pad":"${"x".repeat(20 * 1024)}"}`);
    assert.equal(JSON.parse(bigPreAuthCf.sent.shift()!).code, "LIMIT_EXCEEDED");
    assert.equal(bigPreAuthCf.closeCode, 1009);
  } finally {
    room.dispose();
  }

  // Round 1 audit: Unauthenticated > 16 KiB frame on Node /d/<channelId> is rejected with LIMIT_EXCEEDED (1009)
  const preAuthRelay = new KiteonRelayServer({ host: "127.0.0.1", port: 0 });
  const preAuthInfo = await preAuthRelay.start();
  try {
    const id = generateIdentityKeyPair();
    const chId = computeRelayChannelId(id.publicKey);
    const { daemonUrl } = buildRelayEndpoints(preAuthInfo.baseUrl, chId);
    const { ws, q } = await openWs(daemonUrl);
    const chFrame = await q.nextJson<{ type: string }>();
    assert.equal(chFrame.type, "relay_challenge");
    const closedP = waitClose(ws);
    ws.send(`{"type":"relay_auth","pad":"${"x".repeat(20 * 1024)}"}`);
    const errFrame = await q.nextJson<{ type: string; code: string }>();
    assert.equal(errFrame.type, "relay_error");
    assert.equal(errFrame.code, "LIMIT_EXCEEDED");
    assert.equal((await closedP).code, 1009);
  } finally {
    await preAuthRelay.stop();
  }

  // Round 2 audit: O(1)-memory JSON-escape pre-check rejects lone surrogates and control-char amplification
  // BEFORE JSON.stringify on both Node and CF Worker while passing normal 60 KiB frames.
  const r2NodeRelay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    maxClientPayloadBytes: 64 * 1024,
  });
  const r2NodeInfo = await r2NodeRelay.start();
  try {
    const id = generateIdentityKeyPair();
    const chId = computeRelayChannelId(id.publicKey);
    const { daemonUrl, clientUrl } = buildRelayEndpoints(r2NodeInfo.baseUrl, chId);
    const daemon = await authenticateDaemon(daemonUrl, id, chId);
    const okClient = await openWs(clientUrl);
    const okOpen = await daemon.q.nextJson<{ type: string; connId: string }>();
    const ctrlClient = await openWs(clientUrl);
    await daemon.q.nextJson<{ type: string; connId: string }>();

    const normal60k = "a".repeat(60 * 1024);
    okClient.ws.send(normal60k);
    const okFwd = await daemon.q.nextJson<{ type: string; connId: string; payload: string }>();
    assert.equal(okFwd.connId, okOpen.connId);
    assert.equal(okFwd.payload.length, 60 * 1024);

    const ctrlClosed = waitClose(ctrlClient.ws);
    ctrlClient.ws.send("\u0007".repeat(60 * 1024));
    assert.equal((await ctrlClosed).code, 1009);
    okClient.ws.close();
    daemon.ws.close();
  } finally {
    await r2NodeRelay.stop();
  }

  // Round 2 CF Worker lone-surrogate & control-char pre-check
  const r2CfPairs: Array<{ client: ThrowCapableCfSocket; server: ThrowCapableCfSocket }> = [];
  const r2CfRoom = new KiteonRelayRoom(
    {},
    {},
    {
      maxClientPayloadBytes: 64 * 1024,
      createWebSocketPair: () => {
        const a = new ThrowCapableCfSocket();
        const b = new ThrowCapableCfSocket();
        a.peer = b;
        b.peer = a;
        r2CfPairs.push({ client: a, server: b });
        return { 0: a, 1: b };
      },
      createUpgradeResponse: () => new Response(null, { status: 200 }),
    },
  );
  try {
    const id = generateIdentityKeyPair();
    const chId = computeRelayChannelId(id.publicKey);
    await r2CfRoom.fetch(new Request(`https://relay.example.com/d/${chId}`, { headers: { upgrade: "websocket" } }));
    const dPair = r2CfPairs[0]!;
    const ch = JSON.parse(dPair.client.sent.shift()!) as { challenge: string };
    const sig = signRelayDaemonAuth(chId, fromBase64Url(ch.challenge, 32), id.privateKey);
    dPair.client.send(
      JSON.stringify({
        type: "relay_auth",
        v: 1,
        daemonIdentityPub: toBase64Url(id.publicKey),
        sig: toBase64Url(sig),
      }),
    );
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(JSON.parse(dPair.client.sent.shift()!).type, "relay_ready");

    // 60 KiB ASCII passes
    await r2CfRoom.fetch(new Request(`https://relay.example.com/c/${chId}`, { headers: { upgrade: "websocket" } }));
    const okCfClient = r2CfPairs[r2CfPairs.length - 1]!.client;
    assert.equal(JSON.parse(dPair.client.sent.shift()!).type, "open");
    okCfClient.send("z".repeat(60 * 1024));
    const okData = JSON.parse(dPair.client.sent.shift()!) as { type: string; payload: string };
    assert.equal(okData.type, "data");
    assert.equal(okData.payload.length, 60 * 1024);

    // Lone high surrogate (60 KiB UTF-16 -> 60K * 6 = 360 KiB JSON-escaped) rejected with 1009 before stringify
    okCfClient.send("\ud800".repeat(60 * 1024));
    assert.equal(okCfClient.closeCode, 1009);
  } finally {
    r2CfRoom.dispose();
  }
});

test("Audit #2 regression: Node relay ignores pipelined relay_auth frames after ws.close() (CLOSING state)", async () => {
  const relay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    accessToken: "secret-relay-token",
    maxPendingDaemonAuth: 4,
  });
  const info = await relay.start();
  try {
    const daemonId = generateIdentityKeyPair();
    const channelId = computeRelayChannelId(daemonId.publicKey);
    const { daemonUrl } = buildRelayEndpoints(info.baseUrl, channelId);

    // Legitimate daemon connects first.
    const legit = await authenticateDaemon(daemonUrl, daemonId, channelId, "secret-relay-token");
    assert.equal(relay.activeChannelCount, 1);

    // Attacker connects, sends invalid token followed IMMEDIATELY by pipelined valid auth
    // on the same socket before Close handshake finishes: second frame MUST be ignored!
    const attacker = await openWs(daemonUrl);
    const ch = await attacker.q.nextJson<{ challenge: string }>();
    const validSig = signRelayDaemonAuth(channelId, fromBase64Url(ch.challenge, 32), daemonId.privateKey);
    const closed = waitClose(attacker.ws);
    attacker.ws.send(
      JSON.stringify({
        type: "relay_auth",
        v: 1,
        daemonIdentityPub: toBase64Url(daemonId.publicKey),
        sig: toBase64Url(validSig),
        accessToken: "wrong-token",
      }),
    );
    attacker.ws.send(
      JSON.stringify({
        type: "relay_auth",
        v: 1,
        daemonIdentityPub: toBase64Url(daemonId.publicKey),
        sig: toBase64Url(validSig),
        accessToken: "secret-relay-token",
      }),
    );

    const err = await attacker.q.nextJson<{ type: string; code: string }>();
    assert.equal(err.type, "relay_error");
    assert.equal(err.code, "UNAUTHORIZED");
    assert.equal((await closed).code, 1008);

    // Legitimate daemon MUST remain active and responsive (not evicted).
    legit.ws.send(JSON.stringify({ type: "ping", ts: 999 }));
    assert.deepEqual(await legit.q.nextJson(), { type: "pong", ts: 999 });
    legit.ws.close();
  } finally {
    await relay.stop();
  }
});
