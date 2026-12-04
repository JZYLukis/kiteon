import assert from "node:assert/strict";
import crypto from "node:crypto";
import net from "node:net";
import test from "node:test";
import { WebSocket, type ClientOptions } from "ws";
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
  normalizeClientIpKey,
  ObservedRelayFrame,
  verifyRelayDaemonAuthWebCrypto,
} from "../src/index.js";
import { resolveRelayCliConfig } from "../src/cli.js";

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

function openWs(url: string, options?: ClientOptions): Promise<{ ws: WebSocket; q: MessageQueue }> {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url, options);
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

function expectUpgradeHttpError(url: string, expectedStatus: number, options?: ClientOptions): Promise<void> {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url, options);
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
  wsOptions?: ClientOptions,
): Promise<{ ws: WebSocket; q: MessageQueue }> {
  const conn = await openWs(daemonUrl, wsOptions);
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
    assert.deepEqual(await healthRes.json(), {
      ok: true,
      service: "kiteon-relay",
      v: 1,
      channels: 0,
      maxChannels: 64,
      pendingDaemonAuth: 0,
      maxPendingDaemonAuth: 64,
      totalClients: 0,
      maxTotalClients: 256,
      degraded: false,
    });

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

test("P0-03 regression: per-IP pending daemon auth quota, IP normalization, reserved token slots, eviction, and /health telemetry", async () => {
  assert.equal(normalizeClientIpKey("::ffff:192.0.2.10"), "v4:192.0.2.10");
  assert.equal(normalizeClientIpKey("2001:db8:0001:0002::1"), "v6:2001:0db8:0001:0002/64");
  assert.equal(normalizeClientIpKey("2001:db8:1:2:dead:beef::99%eth0"), "v6:2001:0db8:0001:0002/64");

  // 1. Default trustProxy=false ignores spoofed X-Forwarded-For and isolates single-IP flood
  const strictRelay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    maxPendingDaemonAuth: 8,
    maxPendingDaemonAuthPerIp: 2,
    accessToken: "relay-owner-secret",
  });
  const strictInfo = await strictRelay.start();
  try {
    const id1 = generateIdentityKeyPair();
    const id2 = generateIdentityKeyPair();
    const id3 = generateIdentityKeyPair();
    const idLegit = generateIdentityKeyPair();
    const ch1 = computeRelayChannelId(id1.publicKey);
    const ch2 = computeRelayChannelId(id2.publicKey);
    const ch3 = computeRelayChannelId(id3.publicKey);
    const chLegit = computeRelayChannelId(idLegit.publicKey);

    const p1 = await openWs(`${strictInfo.baseUrl}/d/${ch1}`, { headers: { "x-forwarded-for": "198.51.100.1" } });
    const p2 = await openWs(`${strictInfo.baseUrl}/d/${ch2}`, { headers: { "x-forwarded-for": "198.51.100.2" } });
    // Even with a different spoofed XFF, 3rd unauthenticated pending handshake from same TCP peer is 429
    await expectUpgradeHttpError(`${strictInfo.baseUrl}/d/${ch3}`, 429, {
      headers: { "x-forwarded-for": "198.51.100.3" },
    });

    // Wrong x-kiteon-relay-token header rejected with 401 without consuming pending slot
    await expectUpgradeHttpError(`${strictInfo.baseUrl}/d/${chLegit}`, 401, {
      headers: { "x-kiteon-relay-token": "wrong-header-token" },
    });

    // Legitimate daemon with valid x-kiteon-relay-token header succeeds even from the saturated IP!
    const legit = await authenticateDaemon(
      `${strictInfo.baseUrl}/d/${chLegit}`,
      idLegit,
      chLegit,
      "relay-owner-secret",
      { headers: { "x-kiteon-relay-token": "relay-owner-secret" } },
    );
    assert.equal(strictRelay.activeChannelCount, 1);

    p1.ws.close();
    p2.ws.close();
    legit.ws.close();
    await waitUntil(() => strictRelay.pendingDaemonAuthCount === 0 && strictRelay.activeChannelCount === 0);
  } finally {
    await strictRelay.stop();
  }

  // 2. trustProxy=true: global unauth saturation evicts oldest unauth slot rather than 503ing new IPs,
  // while reserved slots guarantee token-prechecked daemons always connect; /health reflects saturation.
  const proxyRelay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    trustProxy: true,
    maxChannels: 1,
    maxPendingDaemonAuth: 4, // 1 reserved for token-prechecked, 3 unauth
    maxPendingDaemonAuthPerIp: 2,
    accessToken: "relay-owner-secret",
  });
  const proxyInfo = await proxyRelay.start();
  try {
    const mkChan = () => computeRelayChannelId(generateIdentityKeyPair().publicKey);
    const a1 = await openWs(`${proxyInfo.baseUrl}/d/${mkChan()}`, { headers: { "x-forwarded-for": "203.0.113.1" } });
    assert.equal((await a1.q.nextJson<{ type: string }>()).type, "relay_challenge");
    const a2 = await openWs(`${proxyInfo.baseUrl}/d/${mkChan()}`, { headers: { "x-forwarded-for": "203.0.113.1" } });
    const b1 = await openWs(`${proxyInfo.baseUrl}/d/${mkChan()}`, { headers: { "x-forwarded-for": "203.0.113.2" } });

    assert.equal(proxyRelay.pendingDaemonAuthCount, 3);

    // 4th unauthenticated IP C triggers eviction of oldest multi-slot unauthenticated IP (a1) instead of 503
    const a1Closed = waitClose(a1.ws);
    const c1 = await openWs(`${proxyInfo.baseUrl}/d/${mkChan()}`, { headers: { "x-forwarded-for": "203.0.113.3" } });
    const a1Err = await a1.q.nextJson<{ type: string; code: string }>();
    assert.equal(a1Err.code, "LIMIT_EXCEEDED");
    assert.equal((await a1Closed).code, 1013);
    assert.equal(proxyRelay.pendingDaemonAuthCount, 3);

    // Reserved slot lets token-prechecked daemon authenticate while 3 unauth slots are held
    const legitId = generateIdentityKeyPair();
    const legitCh = computeRelayChannelId(legitId.publicKey);
    const legit = await authenticateDaemon(
      `${proxyInfo.baseUrl}/d/${legitCh}`,
      legitId,
      legitCh,
      "relay-owner-secret",
      {
        headers: {
          "x-forwarded-for": "203.0.113.4",
          "x-kiteon-relay-token": "relay-owner-secret",
        },
      },
    );
    assert.equal(proxyRelay.activeChannelCount, 1);

    // /health reports degraded: true because maxChannels=1 is saturated
    const healthRes = await fetch(`${proxyInfo.baseUrl.replace(/^ws:/, "http:")}/health`);
    const health = (await healthRes.json()) as Record<string, unknown>;
    assert.equal(health.ok, true);
    assert.equal(health.channels, 1);
    assert.equal(health.maxChannels, 1);
    assert.equal(health.pendingDaemonAuth, 3);
    assert.equal(health.maxPendingDaemonAuth, 4);
    assert.equal(health.degraded, true);

    a2.ws.close();
    b1.ws.close();
    c1.ws.close();
    legit.ws.close();
  } finally {
    await proxyRelay.stop();
  }
});

test("P1-03 regression: /c/ per-IP & global caps, handshake_error on channel full, ping heartbeat eviction, closeAllConnections, and daemon_to_client isolation", async () => {
  // 1. /c/ caps, handshake_error on maxClientsPerChannel, rapid stop() with idle HTTP keep-alive socket,
  // and daemon_to_client oversized payload isolation
  const relay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    trustProxy: true,
    maxChannels: 2,
    maxClientsPerChannel: 2,
    maxTotalClients: 3,
    maxClientsPerIp: 2,
    clientUpgradeRateLimitPerIp: 3,
    clientUpgradeRateWindowMs: 5_000,
    maxClientPayloadBytes: 1024,
  });
  const info = await relay.start();
  let keepAliveSocket: net.Socket | null = null;
  try {
    const id1 = generateIdentityKeyPair();
    const ch1 = computeRelayChannelId(id1.publicKey);
    const id2 = generateIdentityKeyPair();
    const ch2 = computeRelayChannelId(id2.publicKey);
    const d1 = await authenticateDaemon(`${info.baseUrl}/d/${ch1}`, id1, ch1);
    const d2 = await authenticateDaemon(`${info.baseUrl}/d/${ch2}`, id2, ch2);

    // Per-IP cap = 2 on ch1
    const c1 = await openWs(`${info.baseUrl}/c/${ch1}`, { headers: { "x-forwarded-for": "198.51.100.10" } });
    const open1 = await d1.q.nextJson<{ type: string; connId: string }>();
    const c2 = await openWs(`${info.baseUrl}/c/${ch1}`, { headers: { "x-forwarded-for": "198.51.100.10" } });
    const open2 = await d1.q.nextJson<{ type: string; connId: string }>();
    await expectUpgradeHttpError(`${info.baseUrl}/c/${ch1}`, 429, {
      headers: { "x-forwarded-for": "198.51.100.10" },
    });

    // Different IP hits maxClientsPerChannel = 2 -> receives handshake_error + 1013
    {
      const cOver = await openWs(`${info.baseUrl}/c/${ch1}`, { headers: { "x-forwarded-for": "198.51.100.11" } });
      const closed = waitClose(cOver.ws);
      const err = await cOver.q.nextJson<{ type: string; code: string; message: string }>();
      assert.equal(err.type, "handshake_error");
      assert.equal(err.code, "UNAUTHORIZED");
      assert.equal(err.message, "Too many clients connected to relay channel");
      assert.equal((await closed).code, 1013);
    }

    // Different IP connects to ch2 (totalClients = 3 == maxTotalClients), then 4th client gets 503
    const c3 = await openWs(`${info.baseUrl}/c/${ch2}`, { headers: { "x-forwarded-for": "198.51.100.12" } });
    await d2.q.nextJson<{ type: string; connId: string }>();
    assert.equal(relay.activeClientCount, 3);
    await expectUpgradeHttpError(`${info.baseUrl}/c/${ch2}`, 503, {
      headers: { "x-forwarded-for": "198.51.100.13" },
    });

    // daemon_to_client oversized payload isolates ONLY c2 without dropping d1 or c1
    const c2Closed = waitClose(c2.ws);
    d1.ws.send(JSON.stringify({ type: "data", connId: open2.connId, payload: "x".repeat(2048) }));
    assert.equal((await c2Closed).code, 1009);
    const closeAck = await d1.q.nextJson<{ type: string; connId: string; code: number; reason: string }>();
    assert.equal(closeAck.type, "close");
    assert.equal(closeAck.connId, open2.connId);
    assert.equal(closeAck.code, 1009);
    assert.equal(closeAck.reason, "payload_too_large");

    // c1 + d1 remain healthy
    d1.ws.send(JSON.stringify({ type: "data", connId: open1.connId, payload: "ok-after-isolation" }));
    assert.equal(await c1.q.next(), "ok-after-isolation");

    // Open an idle HTTP keep-alive TCP connection to verify stop() doesn't hang waiting for keep-alive timeout
    keepAliveSocket = await new Promise<net.Socket>((resolve, reject) => {
      const sock = net.createConnection({ host: "127.0.0.1", port: info.port }, () => {
        sock.write("GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n");
      });
      sock.once("data", () => resolve(sock));
      sock.once("error", reject);
    });

    c1.ws.close();
    c3.ws.close();
    await waitUntil(() => relay.activeClientCount === 0);

    // Per-IP /c/ upgrade rate limit (3 upgrades per window -> 4th gets 429 even when slots are free)
    for (let i = 0; i < 3; i += 1) {
      const tmp = await openWs(`${info.baseUrl}/c/${ch1}`, { headers: { "x-forwarded-for": "198.51.100.14" } });
      await d1.q.nextJson<{ type: string; connId: string }>();
      tmp.ws.close();
      await waitClose(tmp.ws);
    }
    await expectUpgradeHttpError(`${info.baseUrl}/c/${ch1}`, 429, {
      headers: { "x-forwarded-for": "198.51.100.14" },
    });

    d1.ws.close();
    d2.ws.close();
  } finally {
    const t0 = Date.now();
    await relay.stop();
    const stopElapsedMs = Date.now() - t0;
    assert.ok(stopElapsedMs < 1000, `Expected relay.stop() to finish promptly, took ${stopElapsedMs}ms`);
    keepAliveSocket?.destroy();
  }

  // 2. WebSocket ping() heartbeat evicts unresponsive half-open client sockets while keeping healthy ones alive
  const hbRelay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    maxClientsPerChannel: 1,
    heartbeatIntervalMs: 45,
  });
  const hbInfo = await hbRelay.start();
  let silentRawSock: net.Socket | null = null;
  try {
    const id = generateIdentityKeyPair();
    const ch = computeRelayChannelId(id.publicKey);
    const daemon = await authenticateDaemon(`${hbInfo.baseUrl}/d/${ch}`, id, ch);

    // Connect a raw WebSocket TCP client that never responds to protocol ping frames (simulates half-open network switch)
    silentRawSock = await new Promise<net.Socket>((resolve, reject) => {
      const key = crypto.randomBytes(16).toString("base64");
      const sock = net.createConnection({ host: "127.0.0.1", port: hbInfo.port }, () => {
        sock.write(
          `GET /c/${ch} HTTP/1.1\r\n` +
            `Host: 127.0.0.1:${hbInfo.port}\r\n` +
            `Upgrade: websocket\r\n` +
            `Connection: Upgrade\r\n` +
            `Sec-WebSocket-Key: ${key}\r\n` +
            `Sec-WebSocket-Version: 13\r\n\r\n`,
        );
      });
      let headAcc = "";
      const onData = (chunk: Buffer) => {
        headAcc += chunk.toString("utf8");
        if (headAcc.includes("\r\n\r\n")) {
          sock.off("data", onData);
          resolve(sock);
        }
      };
      sock.on("data", onData);
      sock.once("error", reject);
    });

    const openSilent = await daemon.q.nextJson<{ type: string; connId: string }>();
    assert.equal(openSilent.type, "open");
    assert.equal(hbRelay.getClientCount(ch), 1);

    // Wait for heartbeat sweep to ping + evict the silent socket and notify daemon
    const closeNotif = await daemon.q.nextJson<{ type: string; connId: string }> (2000);
    assert.equal(closeNotif.type, "close");
    assert.equal(closeNotif.connId, openSilent.connId);
    await waitUntil(() => hbRelay.getClientCount(ch) === 0, 1000);

    // Healthy client can now claim the freed slot and stays alive across multiple heartbeat rounds
    const healthy = await openWs(`${hbInfo.baseUrl}/c/${ch}`);
    const openHealthy = await daemon.q.nextJson<{ type: string; connId: string }>();
    assert.equal(openHealthy.type, "open");
    await new Promise((r) => setTimeout(r, 150));
    assert.equal(healthy.ws.readyState, WebSocket.OPEN);
    assert.equal(hbRelay.getClientCount(ch), 1);

    healthy.ws.close();
    daemon.ws.close();
  } finally {
    silentRawSock?.destroy();
    await hbRelay.stop();
  }
});

test("P1-04 regression: CLI safe-by-default bind guard, RELAY_MAX_PAYLOAD_BYTES, oracle elimination, and CF Worker allowlist/precheck", async () => {
  // 1. CLI config guard: non-loopback host without RELAY_ACCESS_TOKEN refuses unless RELAY_ALLOW_PUBLIC_OPEN=1
  assert.throws(
    () => resolveRelayCliConfig([], { HOST: "0.0.0.0" }),
    /Refusing to bind non-loopback host/,
  );
  assert.throws(
    () => resolveRelayCliConfig(["--host", "192.168.1.50"], {}),
    /RELAY_ACCESS_TOKEN/,
  );

  // Loopback hosts without token are allowed
  assert.equal(resolveRelayCliConfig([], { HOST: "127.0.0.1" }).serverOptions.host, "127.0.0.1");
  assert.equal(resolveRelayCliConfig(["--host", "::1"], {}).serverOptions.host, "::1");
  assert.equal(resolveRelayCliConfig(["--host", "localhost"], {}).serverOptions.host, "localhost");

  // Non-loopback with RELAY_ACCESS_TOKEN or RELAY_ALLOW_PUBLIC_OPEN=1 is allowed, and RELAY_MAX_PAYLOAD_BYTES is wired
  const tokenCfg = resolveRelayCliConfig([], {
    HOST: "0.0.0.0",
    RELAY_ACCESS_TOKEN: "owner-token",
    RELAY_MAX_PAYLOAD_BYTES: "2097152",
  });
  assert.equal(tokenCfg.accessTokenEnabled, true);
  assert.equal(tokenCfg.serverOptions.maxClientPayloadBytes, 2097152);

  const openCfg = resolveRelayCliConfig(["--max-payload-bytes", "1048576"], {
    HOST: "0.0.0.0",
    RELAY_ALLOW_PUBLIC_OPEN: "1",
  });
  assert.equal(openCfg.accessTokenEnabled, false);
  assert.equal(openCfg.serverOptions.maxClientPayloadBytes, 1048576);

  assert.throws(
    () => resolveRelayCliConfig([], { HOST: "127.0.0.1", RELAY_MAX_PAYLOAD_BYTES: "0" }),
    /Invalid max-payload-bytes/,
  );

  // 2. Node oracle elimination + per-IP auth failure throttling
  const oracleRelay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    accessToken: "top-secret-token",
    authFailureLimitPerIp: 4,
    authFailureWindowMs: 10_000,
  });
  const oracleInfo = await oracleRelay.start();
  try {
    const idA = generateIdentityKeyPair();
    const idB = generateIdentityKeyPair();
    const chA = computeRelayChannelId(idA.publicKey);
    const probes: Array<Record<string, unknown>> = [
      // Wrong token + valid channel/sig
      {
        type: "relay_auth",
        v: 1,
        daemonIdentityPub: toBase64Url(idA.publicKey),
        sig: toBase64Url(signRelayDaemonAuth(chA, randomBytes(32), idA.privateKey)),
        accessToken: "guess-1",
      },
      // Wrong token + mismatched channel
      {
        type: "relay_auth",
        v: 1,
        daemonIdentityPub: toBase64Url(idB.publicKey),
        sig: toBase64Url(signRelayDaemonAuth(chA, randomBytes(32), idB.privateKey)),
        accessToken: "guess-2",
      },
      // Wrong token + missing pub/sig
      {
        type: "relay_auth",
        v: 1,
        accessToken: "guess-3",
      },
      // Wrong token + malformed pub/sig
      {
        type: "relay_auth",
        v: 1,
        daemonIdentityPub: "!!!",
        sig: "!!!",
        accessToken: "guess-4",
      },
    ];

    const responses: Array<{ code: string; message: string }> = [];
    for (const probe of probes) {
      const { ws, q } = await openWs(`${oracleInfo.baseUrl}/d/${chA}`);
      await q.nextJson(); // challenge
      const closed = waitClose(ws);
      ws.send(JSON.stringify(probe));
      const err = await q.nextJson<{ type: string; code: string; message: string }>();
      assert.equal(err.code, "UNAUTHORIZED");
      responses.push({ code: err.code, message: err.message });
      assert.equal((await closed).code, 1008);
    }
    // Every failed-token probe must produce identical code & message
    for (const resp of responses) {
      assert.deepEqual(resp, responses[0]);
    }
    // 5th attempt from same IP is throttled at HTTP upgrade with 429
    await expectUpgradeHttpError(`${oracleInfo.baseUrl}/d/${chA}`, 429);
  } finally {
    await oracleRelay.stop();
  }

  // 3. CF Worker RELAY_ALLOWED_CHANNELS, x-kiteon-relay-token pre-check, oracle elimination, and daemon_to_client isolation
  class CfMockSocket implements CfWebSocket {
    peer!: CfMockSocket;
    closed = false;
    closeCode?: number;
    readonly sent: string[] = [];
    private readonly listeners: Record<string, Array<(ev: unknown) => void>> = { message: [], close: [], error: [] };
    accept(): void {}
    addEventListener(type: "message" | "close" | "error", listener: (ev: never) => void): void {
      this.listeners[type]!.push(listener as (ev: unknown) => void);
    }
    send(data: string): void {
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

  const allowedId = generateIdentityKeyPair();
  const allowedCh = computeRelayChannelId(allowedId.publicKey);
  const blockedCh = computeRelayChannelId(generateIdentityKeyPair().publicKey);
  let idFromNameCalls = 0;
  const cfPairs: CfMockSocket[] = [];
  const cfEnv: CfRelayEnv = {
    RELAY_ACCESS_TOKEN: "cf-owner-token",
    RELAY_ALLOWED_CHANNELS: allowedCh,
    RELAY_ROOM: {
      idFromName: (name) => {
        idFromNameCalls += 1;
        return name;
      },
      get: () => roomRef,
    },
  };
  const roomRef = new KiteonRelayRoom({}, cfEnv, {
    maxClientPayloadBytes: 1024,
    createWebSocketPair: () => {
      const a = new CfMockSocket();
      const b = new CfMockSocket();
      a.peer = b;
      b.peer = a;
      cfPairs.push(a);
      return { 0: a, 1: b };
    },
    createUpgradeResponse: () => new Response(null, { status: 200 }),
  });

  try {
    // Unlisted channel rejected with 403 BEFORE idFromName()
    const deniedDaemon = await handleCfRelayFetch(
      new Request(`https://relay.example.com/d/${blockedCh}`, { headers: { upgrade: "websocket" } }),
      cfEnv,
    );
    assert.equal(deniedDaemon.status, 403);
    const deniedClient = await handleCfRelayFetch(
      new Request(`https://relay.example.com/c/${blockedCh}`, { headers: { upgrade: "websocket" } }),
      cfEnv,
    );
    assert.equal(deniedClient.status, 403);
    assert.equal(idFromNameCalls, 0);

    // Wrong x-kiteon-relay-token on /d/ rejected with 401 BEFORE idFromName()
    const badHeader = await handleCfRelayFetch(
      new Request(`https://relay.example.com/d/${allowedCh}`, {
        headers: { upgrade: "websocket", "x-kiteon-relay-token": "wrong" },
      }),
      cfEnv,
    );
    assert.equal(badHeader.status, 401);
    assert.equal(idFromNameCalls, 0);

    // Oracle check in CF Room: wrong token + missing pub/sig -> UNAUTHORIZED (not INVALID_FRAME)
    const oracleAttempt = await handleCfRelayFetch(
      new Request(`https://relay.example.com/d/${allowedCh}`, { headers: { upgrade: "websocket" } }),
      cfEnv,
    );
    assert.equal(oracleAttempt.status, 200);
    assert.equal(idFromNameCalls, 1);
    const badDaemonSock = cfPairs.pop()!;
    badDaemonSock.sent.shift(); // challenge
    badDaemonSock.send(JSON.stringify({ type: "relay_auth", v: 1, accessToken: "wrong" }));
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(JSON.parse(badDaemonSock.sent.shift()!).code, "UNAUTHORIZED");

    // Valid x-kiteon-relay-token proceeds and authenticates
    const goodUpgrade = await handleCfRelayFetch(
      new Request(`https://relay.example.com/d/${allowedCh}`, {
        headers: { upgrade: "websocket", "x-kiteon-relay-token": "cf-owner-token" },
      }),
      cfEnv,
    );
    assert.equal(goodUpgrade.status, 200);
    const daemonSock = cfPairs.pop()!;
    const chFrame = JSON.parse(daemonSock.sent.shift()!) as { challenge: string };
    const sig = signRelayDaemonAuth(allowedCh, fromBase64Url(chFrame.challenge, 32), allowedId.privateKey);
    daemonSock.send(
      JSON.stringify({
        type: "relay_auth",
        v: 1,
        daemonIdentityPub: toBase64Url(allowedId.publicKey),
        sig: toBase64Url(sig),
        accessToken: "cf-owner-token",
      }),
    );
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(JSON.parse(daemonSock.sent.shift()!).type, "relay_ready");

    // CF daemon_to_client oversized payload isolates only the target client
    await handleCfRelayFetch(
      new Request(`https://relay.example.com/c/${allowedCh}`, { headers: { upgrade: "websocket" } }),
      cfEnv,
    );
    const clientSock = cfPairs.pop()!;
    const openMsg = JSON.parse(daemonSock.sent.shift()!) as { type: string; connId: string };
    daemonSock.send(JSON.stringify({ type: "data", connId: openMsg.connId, payload: "x".repeat(2048) }));
    assert.equal(clientSock.closeCode, 1009);
    const closeMsg = JSON.parse(daemonSock.sent.shift()!) as { type: string; connId: string; code: number };
    assert.equal(closeMsg.type, "close");
    assert.equal(closeMsg.connId, openMsg.connId);
    assert.equal(closeMsg.code, 1009);
    assert.equal(daemonSock.closed, false);
  } finally {
    roomRef?.dispose();
  }
});

test("Client maxPayload overflow notifies daemon with 1009 (payload_too_large) on Node and CF Worker", async () => {
  // 1. Node KiteonRelayServer: ws maxPayload exceeded (WS_ERR_UNSUPPORTED_MESSAGE_LENGTH)
  const relay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    maxClientPayloadBytes: 512,
  });
  const info = await relay.start();
  try {
    const daemonId = generateIdentityKeyPair();
    const channelId = computeRelayChannelId(daemonId.publicKey);
    const { daemonUrl, clientUrl } = buildRelayEndpoints(info.baseUrl, channelId);
    const daemon = await authenticateDaemon(daemonUrl, daemonId, channelId);

    const client = await openWs(clientUrl);
    const openMsg = await daemon.q.nextJson<{ type: string; connId: string }>();
    assert.equal(openMsg.type, "open");

    const clientClosed = waitClose(client.ws);
    client.ws.send("a".repeat(1024));
    await clientClosed;

    const closeMsg = await daemon.q.nextJson<{ type: string; connId: string; code: number; reason: string }>();
    assert.equal(closeMsg.type, "close");
    assert.equal(closeMsg.connId, openMsg.connId);
    assert.equal(closeMsg.code, 1009);
    assert.equal(closeMsg.reason, "payload_too_large");
    assert.equal(relay.getClientCount(channelId), 0);
  } finally {
    await relay.stop();
  }

  // 2. Cloudflare Worker KiteonRelayRoom: raw payload overflow notifies daemon with 1009 (payload_too_large)
  class CfMockSocket implements CfWebSocket {
    peer!: CfMockSocket;
    closed = false;
    closeCode?: number;
    readonly sent: string[] = [];
    private readonly listeners: Record<string, Array<(ev: unknown) => void>> = { message: [], close: [], error: [] };
    accept(): void {}
    addEventListener(type: "message" | "close" | "error", listener: (ev: never) => void): void {
      this.listeners[type]!.push(listener as (ev: unknown) => void);
    }
    send(data: string): void {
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

  const daemonId = generateIdentityKeyPair();
  const channelId = computeRelayChannelId(daemonId.publicKey);
  const cfPairs: CfMockSocket[] = [];
  const cfEnv: CfRelayEnv = {
    RELAY_ROOM: {
      idFromName: (name) => name,
      get: () => roomRef,
    },
  };
  const roomRef = new KiteonRelayRoom({}, cfEnv, {
    maxClientPayloadBytes: 512,
    createWebSocketPair: () => {
      const a = new CfMockSocket();
      const b = new CfMockSocket();
      a.peer = b;
      b.peer = a;
      cfPairs.push(a);
      return { 0: a, 1: b };
    },
    createUpgradeResponse: () => new Response(null, { status: 200 }),
  });

  try {
    await handleCfRelayFetch(
      new Request(`https://relay.example.com/d/${channelId}`, { headers: { upgrade: "websocket" } }),
      cfEnv,
    );
    const daemonSock = cfPairs.pop()!;
    const chFrame = JSON.parse(daemonSock.sent.shift()!) as { challenge: string };
    const sig = signRelayDaemonAuth(channelId, fromBase64Url(chFrame.challenge, 32), daemonId.privateKey);
    daemonSock.send(
      JSON.stringify({
        type: "relay_auth",
        v: PROTOCOL_VERSION,
        daemonIdentityPub: toBase64Url(daemonId.publicKey),
        sig: toBase64Url(sig),
      }),
    );
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(JSON.parse(daemonSock.sent.shift()!).type, "relay_ready");

    await handleCfRelayFetch(
      new Request(`https://relay.example.com/c/${channelId}`, { headers: { upgrade: "websocket" } }),
      cfEnv,
    );
    const clientSock = cfPairs.pop()!;
    const openMsg = JSON.parse(daemonSock.sent.shift()!) as { type: string; connId: string };
    assert.equal(openMsg.type, "open");

    clientSock.send("b".repeat(1024));
    assert.equal(clientSock.closeCode, 1009);
    const closeFrames = daemonSock.sent.map((raw) => JSON.parse(raw) as { type: string; connId: string; code: number; reason: string });
    assert.equal(closeFrames.length, 1);
    assert.deepEqual(closeFrames[0], {
      type: "close",
      connId: openMsg.connId,
      code: 1009,
      reason: "payload_too_large",
    });
  } finally {
    roomRef.dispose();
  }
});

test("onObservedFrame debug hook is disabled when NODE_ENV === production", async () => {
  const prevNodeEnv = process.env.NODE_ENV;
  const observed: ObservedRelayFrame[] = [];
  process.env.NODE_ENV = "production";
  const relay = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    onObservedFrame: (ev) => observed.push(ev),
  });

  try {
    const info = await relay.start();
    const daemonId = generateIdentityKeyPair();
    const channelId = computeRelayChannelId(daemonId.publicKey);
    const { daemonUrl, clientUrl } = buildRelayEndpoints(info.baseUrl, channelId);
    const daemon = await authenticateDaemon(daemonUrl, daemonId, channelId);
    const client = await openWs(clientUrl);
    const openMsg = await daemon.q.nextJson<{ type: string; connId: string }>();

    client.ws.send("opaque-c2d");
    const c2d = await daemon.q.nextJson<{ type: string; connId: string; payload: string }>();
    assert.equal(c2d.payload, "opaque-c2d");

    daemon.ws.send(JSON.stringify({ type: "data", connId: openMsg.connId, payload: "opaque-d2c" }));
    const d2c = await client.q.next();
    assert.equal(d2c, "opaque-d2c");

    assert.equal(observed.length, 0);
  } finally {
    if (prevNodeEnv === undefined) {
      delete process.env.NODE_ENV;
    } else {
      process.env.NODE_ENV = prevNodeEnv;
    }
    await relay.stop();
  }
});
