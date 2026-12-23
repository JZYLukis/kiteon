import assert from "node:assert/strict";
import http from "node:http";
import { AddressInfo } from "node:net";
import test from "node:test";
import {
  addBoundedSet,
  BridgeHttpClient,
  BridgeHttpError,
  BridgePermissionMediator,
  BridgeResponseTooLargeError,
  BridgeThreadTimeline,
  BridgeWebSocketLike,
  BridgeWsClient,
  buildBasicAuthHeader,
  buildBearerAuthHeader,
  compactOversizedEvent,
  DEFAULT_BRIDGE_PERMISSION_OPTIONS,
  isLoopbackHostname,
  parseConnectorManifest,
  setBoundedMap,
  validateBridgeHttpUrl,
  validateBridgeWsUrl,
  validateExternalBridgePackageConfig,
  validateNpmPackageName,
} from "../src/index.js";

function listenServer(
  handler: (req: http.IncomingMessage, res: http.ServerResponse) => void,
): Promise<{ server: http.Server; baseUrl: string; close: () => Promise<void> }> {
  return new Promise((resolve, reject) => {
    const server = http.createServer(handler);
    server.on("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address() as AddressInfo;
      resolve({
        server,
        baseUrl: `http://127.0.0.1:${addr.port}`,
        close: () =>
          new Promise<void>((resClose) => {
            server.closeAllConnections?.();
            server.close(() => resClose());
          }),
      });
    });
  });
}

test("url-guard: loopback detection and HTTP/WS SSRF validation", () => {
  // Loopback positives
  assert.equal(isLoopbackHostname("localhost"), true);
  assert.equal(isLoopbackHostname("127.0.0.1"), true);
  assert.equal(isLoopbackHostname("127.42.99.1"), true);
  assert.equal(isLoopbackHostname("::1"), true);
  assert.equal(isLoopbackHostname("[::1]"), true);
  assert.equal(isLoopbackHostname("0:0:0:0:0:0:0:1"), true);
  assert.equal(isLoopbackHostname("::ffff:127.0.0.1"), true);
  assert.equal(isLoopbackHostname("::ffff:7f00:1"), true);

  // Loopback negatives / spoofs
  assert.equal(isLoopbackHostname(""), false);
  assert.equal(isLoopbackHostname("127.evil.com"), false);
  assert.equal(isLoopbackHostname("localhost.evil.com"), false);
  assert.equal(isLoopbackHostname("0.0.0.0"), false);
  assert.equal(isLoopbackHostname("192.168.1.10"), false);
  assert.equal(isLoopbackHostname("::ffff:192.168.1.10"), false);

  // HTTP URL validation
  assert.equal(validateBridgeHttpUrl("http://127.0.0.1:4096/"), "http://127.0.0.1:4096");
  assert.equal(validateBridgeHttpUrl("https://remote.example.com/api/"), "https://remote.example.com/api");
  assert.equal(
    validateBridgeHttpUrl("http://192.168.1.50:3080", { allowInsecureRemote: true }),
    "http://192.168.1.50:3080",
  );
  assert.throws(() => validateBridgeHttpUrl(""), /must not be empty/);
  assert.throws(() => validateBridgeHttpUrl("http://127.0.0.1:4096\r\n"), /control characters/);
  assert.throws(() => validateBridgeHttpUrl("http://127.0.0.1:4096?a=1"), /query parameters/);
  assert.throws(() => validateBridgeHttpUrl("http://127.0.0.1:4096#frag"), /fragments/);
  assert.throws(() => validateBridgeHttpUrl("ws://127.0.0.1:4096"), /must use http:\/\/ or https:\/\//);
  assert.throws(
    () => validateBridgeHttpUrl("http://user:topsecret@127.0.0.1:4096", { secretHint: "MY_TOKEN" }),
    /MY_TOKEN/,
  );
  assert.throws(() => validateBridgeHttpUrl("http://192.168.1.50:4096"), /Refusing insecure non-loopback/);
  try {
    validateBridgeHttpUrl("http://user:supersecret@:badport");
    assert.fail("expected invalid url throw");
  } catch (err) {
    assert.ok(!String(err).includes("supersecret"), "must redact embedded secrets from error");
  }

  // WS URL validation
  assert.equal(validateBridgeWsUrl("ws://127.0.0.1:3773/ws"), "ws://127.0.0.1:3773/ws");
  assert.equal(validateBridgeWsUrl("ws://127.0.0.1:3773/"), "ws://127.0.0.1:3773");
  assert.equal(validateBridgeWsUrl("wss://host.example.com/rpc"), "wss://host.example.com/rpc");
  assert.equal(
    validateBridgeWsUrl("ws://127.0.0.1:3773/ws?token=ok", { allowQuery: true }),
    "ws://127.0.0.1:3773/ws?token=ok",
  );
  assert.throws(() => validateBridgeWsUrl("ws://127.0.0.1:3773/ws?a=1"), /query parameters/);
  assert.throws(() => validateBridgeWsUrl("ws://10.0.0.5:3773/ws"), /Refusing insecure non-loopback/);
  assert.throws(() => validateBridgeWsUrl("http://127.0.0.1:3773"), /must use ws:\/\/ or wss:\/\//);

  // Auth headers
  assert.equal(
    buildBasicAuthHeader("opencode", "pw123"),
    `Basic ${Buffer.from("opencode:pw123", "utf8").toString("base64")}`,
  );
  assert.equal(buildBearerAuthHeader("tok_abc"), "Bearer tok_abc");
  assert.throws(() => buildBasicAuthHeader("bad:user", "pw"), /must not contain ':'/);
  assert.throws(() => buildBearerAuthHeader("tok\r\nX-Inject: 1"), /control characters/);
});

test("http-client: requestJson, redirects, size limits, error mapping, and streaming JSON tails", async () => {
  const srv = await listenServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    if (url.pathname === "/ok") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ auth: req.headers.authorization ?? null, q: url.searchParams.get("k") }));
      return;
    }
    if (url.pathname === "/redirect") {
      res.writeHead(302, { Location: "http://127.0.0.1/other" });
      res.end();
      return;
    }
    if (url.pathname === "/huge") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ blob: "x".repeat(4096) }));
      return;
    }
    if (url.pathname === "/session/missing/detail") {
      res.writeHead(404, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ message: "No such session" }));
      return;
    }
    if (url.pathname === "/tail-array") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify([{ id: 1 }, { id: 2 }, { id: 3 }, { id: 4 }]));
      return;
    }
    if (url.pathname === "/tail-object") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ ok: true, ignored: [9, 9], events: [{ id: "a" }, { id: "b" }, { id: "c" }] }));
      return;
    }
    if (url.pathname === "/tail-405") {
      res.writeHead(405);
      res.end();
      return;
    }
    res.writeHead(204);
    res.end();
  });

  const client = new BridgeHttpClient({
    baseUrl: srv.baseUrl,
    label: "TestBridge",
    authHeader: buildBearerAuthHeader("secret-tok"),
    maxJsonBytes: 512,
  });

  try {
    const ok = await client.requestJson<{ auth: string; q: string }>("GET", "/ok", { query: { k: "v1" } });
    assert.equal(ok.auth, "Bearer secret-tok");
    assert.equal(ok.q, "v1");

    const empty = await client.requestJson<undefined>("DELETE", "/empty", { allowEmpty: true });
    assert.equal(empty, undefined);

    await assert.rejects(
      () => client.requestJson("GET", "/redirect"),
      (err: unknown) => err instanceof BridgeHttpError && err.statusCode === 302,
    );

    await assert.rejects(
      () => client.requestJson("GET", "/huge"),
      (err: unknown) => err instanceof BridgeResponseTooLargeError,
    );

    await assert.rejects(
      () => client.requestJson("GET", "/session/missing/detail"),
      (err: unknown) => err instanceof BridgeHttpError && err.code === "THREAD_NOT_FOUND",
    );

    const arrTail = await client.streamJsonArrayTail<{ id: number }>({
      method: "GET",
      routePath: "/tail-array",
      mode: "root_array",
      maxItems: 2,
    });
    assert.deepEqual(arrTail, [{ id: 3 }, { id: 4 }]);

    const objTail = await client.streamJsonArrayTail<{ id: string }>({
      method: "POST",
      routePath: "/tail-object",
      body: {},
      mode: "root_array_or_object_field",
      objectArrayKeys: ["events"],
      maxItems: 2,
    });
    assert.deepEqual(objTail, [{ id: "b" }, { id: "c" }]);

    const notAllowed = await client.streamJsonArrayTail<unknown>({
      method: "POST",
      routePath: "/tail-405",
      body: {},
      mode: "root_array_or_object_field",
      maxItems: 5,
      allowStatus405Undefined: true,
    });
    assert.equal(notAllowed, undefined);

    client.abortAll();
    await assert.rejects(
      () => client.requestJson("GET", "/ok"),
      (err: unknown) => (err as { code?: string }).code === "BRIDGE_SHUTTING_DOWN",
    );
  } finally {
    client.abortAll();
    await srv.close();
  }
});

test("http-client: SSE fallback route, Last-Event-ID replay, oversized frame discard, and auth halt", async () => {
  let seenLastEventId: string | undefined;
  let globalHits = 0;

  const srv = await listenServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    if (url.pathname === "/event") {
      res.writeHead(404);
      res.end();
      return;
    }
    if (url.pathname === "/global/event") {
      globalHits += 1;
      seenLastEventId = typeof req.headers["last-event-id"] === "string" ? req.headers["last-event-id"] : undefined;
      res.writeHead(200, { "Content-Type": "text/event-stream; charset=utf-8" });
      if (globalHits === 1) {
        res.write("event: msg\nid: ev-1\ndata: {\"n\":1}\n\n");
        res.write(`data: ${"z".repeat(400)}\n\n`);
        res.write("id: ev-2\ndata: {\"n\":2}\n\n");
        res.end();
      } else {
        res.write("id: ev-3\ndata: {\"n\":3}\n\n");
      }
      return;
    }
    if (url.pathname === "/unauth") {
      res.writeHead(401);
      res.end();
      return;
    }
    res.writeHead(200, { "Content-Type": "text/html" });
    res.end("<html>not sse</html>");
  });

  const client = new BridgeHttpClient({
    baseUrl: srv.baseUrl,
    label: "SseTest",
    maxSseEventBytes: 256,
    sseReconnectBaseMs: 25,
    sseHealthyDurationMs: 50,
    maxConsecutiveNonSse200: 2,
  });

  try {
    let useGlobal = false;
    let lastId: string | undefined;
    const frames: Array<{ id: string; data: string }> = [];

    await new Promise<void>((resolve, reject) => {
      const timeout = setTimeout(() => reject(new Error("SSE test timed out")), 5000);
      const handle = client.connectSseStream({
        getRoute: () => (useGlobal ? "/global/event" : "/event"),
        getLastEventId: () => lastId,
        onHttpStatus: (status) => {
          if (status === 404 && !useGlobal) {
            useGlobal = true;
            return "retry_now";
          }
          return undefined;
        },
        onFrame: (frame) => {
          if (frame.eventId) lastId = frame.eventId;
          frames.push({ id: frame.eventId, data: frame.data });
          if (frames.length === 3) {
            clearTimeout(timeout);
            handle.stop();
            resolve();
          }
          return true;
        },
      });
    });

    assert.equal(useGlobal, true);
    assert.deepEqual(
      frames.map((f) => f.id),
      ["ev-1", "ev-2", "ev-3"],
    );
    assert.equal(seenLastEventId, "ev-2");

    // 401 halts permanently with UNAUTHORIZED
    const unauthErr = await new Promise<Error>((resolve) => {
      client.connectSseStream({
        getRoute: () => "/unauth",
        onFrame: () => true,
        onError: (err) => resolve(err),
      });
    });
    assert.ok(unauthErr instanceof BridgeHttpError);
    assert.equal(unauthErr.code, "UNAUTHORIZED");

    // Repeated non-SSE 200 fails closed
    const badCtErr = await new Promise<Error>((resolve) => {
      client.connectSseStream({
        getRoute: () => "/html",
        onFrame: () => true,
        onError: (err) => resolve(err),
      });
    });
    assert.match(badCtErr.message, /unexpected content-type repeated 2 times/);
  } finally {
    client.abortAll();
    await srv.close();
  }
});

test("ws-client: bounded frames, reconnect, and fail-closed oversized close", async () => {
  class FakeWebSocket implements BridgeWebSocketLike {
    readyState = 0;
    sent: string[] = [];
    closedWith?: { code?: number; reason?: string };
    private readonly listeners = new Map<string, Array<(arg?: any) => void>>();

    send(data: string): void {
      this.sent.push(data);
    }
    close(code?: number, reason?: string): void {
      this.readyState = 3;
      this.closedWith = { code, reason };
      this.emit("close", { code, reason });
    }
    addEventListener(type: string, listener: (arg?: any) => void): void {
      const list = this.listeners.get(type) ?? [];
      list.push(listener);
      this.listeners.set(type, list);
    }
    emit(type: string, arg?: unknown): void {
      for (const fn of this.listeners.get(type) ?? []) {
        fn(arg);
      }
    }
    openNow(): void {
      this.readyState = 1;
      this.emit("open");
    }
  }

  const sockets: FakeWebSocket[] = [];
  const received: string[] = [];
  const errors: Error[] = [];
  const opens: boolean[] = [];

  const wsClient = new BridgeWsClient({
    url: "ws://127.0.0.1:3773/ws",
    maxMessageBytes: 64,
    reconnectBaseMs: 20,
    healthyDurationMs: 25,
    webSocketFactory: () => {
      const s = new FakeWebSocket();
      sockets.push(s);
      return s;
    },
    onOpen: (reconnected) => opens.push(reconnected),
    onMessage: (text) => received.push(text),
    onError: (err) => errors.push(err),
  });

  try {
    wsClient.start();
    assert.equal(sockets.length, 1);
    sockets[0]!.openNow();
    assert.equal(wsClient.isConnected, true);
    assert.deepEqual(opens, [false]);

    wsClient.sendJson({ hello: "world" });
    assert.deepEqual(sockets[0]!.sent, ['{"hello":"world"}']);

    assert.throws(
      () => wsClient.sendText("x".repeat(100)),
      (err: unknown) => (err as { code?: string }).code === "PAYLOAD_TOO_LARGE",
    );

    sockets[0]!.emit("message", { data: '{"ok":1}' });
    assert.deepEqual(received, ['{"ok":1}']);

    // Oversized inbound frame triggers fail-closed 1009 close + reconnect
    sockets[0]!.emit("message", { data: "y".repeat(120) });
    assert.equal(sockets[0]!.closedWith?.code, 1009);
    assert.equal((errors[0] as { code?: string }).code, "PAYLOAD_TOO_LARGE");

    await new Promise((r) => setTimeout(r, 60));
    assert.equal(sockets.length, 2);
    sockets[1]!.openNow();
    assert.deepEqual(opens, [false, true]);
  } finally {
    wsClient.stop();
  }
});

test("timeline: monotonic seq, retention eviction, sync_batch fullReset/delta, and history pagination", () => {
  const timeline = new BridgeThreadTimeline({
    syncEpochPrefix: "test",
    maxRetainedEvents: 5,
    maxInitialSyncBatchEvents: 3,
    maxHistoryPageEvents: 2,
  });

  const baseThread = {
    threadId: "t1",
    title: "Test",
    cwd: "/workspace",
    status: "idle" as const,
    activeEngineId: "eng",
    activeSegmentId: "seg-1",
    latestSeq: 0,
    createdAt: 1000,
    updatedAt: 1000,
  };
  const segments = [
    {
      segmentId: "seg-1",
      engineId: "eng",
      engineSessionId: "sess-1",
      cwd: "/workspace",
      startedAtSeq: 1,
      startedAt: 1000,
    },
  ];
  const config = { modeId: "default", configOptions: [], availableCommands: [] };

  for (let i = 1; i <= 7; i += 1) {
    timeline.append({
      threadId: "t1",
      segmentId: "seg-1",
      kind: "message_chunk",
      payload: { text: `msg-${i}` },
      ts: 1000 + i,
    });
  }
  // Retained last 5: seq 3..7, evictedUpToSeq = 2
  assert.equal(timeline.latestSeq, 7);
  assert.equal(timeline.evictedUpToSeq, 2);

  // Initial sync returns window of last 3 (seq 5..7) with hasOlder + cursor
  const initial = timeline.buildSyncBatch({
    thread: baseThread,
    segments,
    afterSeq: 0,
    pendingPermissions: [],
    config,
  });
  assert.deepEqual(
    initial.events.map((e) => e.seq),
    [5, 6, 7],
  );
  assert.equal(initial.hasOlder, true);
  assert.equal(initial.historyCursor, "5");
  assert.equal(initial.fullReset, undefined);

  // Delta sync within retained window
  const delta = timeline.buildSyncBatch({
    thread: baseThread,
    segments,
    afterSeq: 5,
    clientSyncEpoch: timeline.syncEpoch,
    pendingPermissions: [],
    config,
  });
  assert.deepEqual(
    delta.events.map((e) => e.seq),
    [6, 7],
  );
  assert.equal(delta.fullReset, undefined);

  // Evicted gap forces fullReset
  const gap = timeline.buildSyncBatch({
    thread: baseThread,
    segments,
    afterSeq: 1,
    clientSyncEpoch: timeline.syncEpoch,
    pendingPermissions: [],
    config,
  });
  assert.equal(gap.fullReset, true);

  // Upward history page
  const page = timeline.buildHistoryPage({
    threadId: "t1",
    historyCursor: "5",
    clientSyncEpoch: timeline.syncEpoch,
    label: "Test",
  });
  assert.deepEqual(
    page.events.map((e) => e.seq),
    [3, 4],
  );
  assert.equal(page.hasOlder, false);

  assert.throws(
    () => timeline.buildHistoryPage({ threadId: "t1", historyCursor: "5", clientSyncEpoch: "wrong" }),
    (err: unknown) => (err as { code?: string }).code === "SYNC_EPOCH_CHANGED",
  );
  assert.throws(
    () => timeline.buildHistoryPage({ threadId: "t1", historyCursor: "0", clientSyncEpoch: timeline.syncEpoch }),
    (err: unknown) => (err as { code?: string }).code === "INVALID_HISTORY_CURSOR",
  );

  // Oversized event compaction + bounded helpers
  const huge = compactOversizedEvent(
    {
      seq: 1,
      ts: 1,
      threadId: "t1",
      segmentId: "seg-1",
      kind: "tool_call",
      payload: { text: "a".repeat(20_000), rawOutput: "b".repeat(20_000) },
    },
    2048,
  );
  assert.equal(huge.payload.truncated, true);
  assert.ok(Buffer.byteLength(JSON.stringify(huge), "utf8") <= 2048);

  const boundedSet = new Set<number>();
  addBoundedSet(boundedSet, 1, 2);
  addBoundedSet(boundedSet, 2, 2);
  addBoundedSet(boundedSet, 3, 2);
  assert.deepEqual(Array.from(boundedSet), [2, 3]);

  const boundedMap = new Map<string, number>();
  setBoundedMap(boundedMap, "a", 1, 2);
  setBoundedMap(boundedMap, "b", 2, 2);
  setBoundedMap(boundedMap, "c", 3, 2);
  assert.deepEqual(Array.from(boundedMap.keys()), ["b", "c"]);
});

test("permission-mediator: first-responder-wins claim, rollback, reconcile, and failClosedAll", () => {
  const mediator = new BridgePermissionMediator({ maxPerThread: 4 });
  const perm = (id: string) => ({
    requestId: id,
    threadId: "t1",
    segmentId: "seg-1",
    title: `Allow ${id}`,
    options: [...DEFAULT_BRIDGE_PERMISSION_OPTIONS],
    createdAt: Date.now(),
  });

  assert.equal(mediator.add("t1", perm("p1")), true);
  assert.equal(mediator.add("t1", perm("p1")), false); // duplicate
  assert.equal(mediator.add("t1", perm("p2")), true);
  assert.equal(mediator.list("t1").length, 2);

  // First-responder-wins claim blocks concurrent second responder
  const claim1 = mediator.claim("t1", "p1");
  assert.equal(claim1.permission.requestId, "p1");
  assert.throws(
    () => mediator.claim("t1", "p1"),
    (err: unknown) => (err as { code?: string }).code === "PERMISSION_STALE",
  );

  // Rollback restores claimability on transient error
  claim1.rollback();
  const claim2 = mediator.claim("t1", "p1");
  assert.equal(claim2.commit(), true);
  assert.equal(claim2.commit(), false);
  assert.equal(mediator.has("t1", "p1"), false);

  // External removal while in-flight makes commit() return false (no duplicate event)
  mediator.add("t1", perm("p_ext"));
  const claimExt = mediator.claim("t1", "p_ext");
  assert.ok(mediator.remove("t1", "p_ext"));
  assert.equal(claimExt.commit(), false);

  // Reconcile drops permissions absent on server
  mediator.add("t1", perm("p3"));
  const stale: string[] = [];
  const removed = mediator.reconcile("t1", new Set(["p3"]), (p) => stale.push(p.requestId));
  assert.equal(removed, 1);
  assert.deepEqual(stale, ["p2"]);

  // Fail-closed cancels all remaining
  const cancelled: string[] = [];
  assert.equal(mediator.failClosedAll("t1", (p) => cancelled.push(p.requestId)), 1);
  assert.deepEqual(cancelled, ["p3"]);
  assert.equal(mediator.list("t1").length, 0);
});

test("manifest: strict validation, external verification clamping, and npm package name guards", () => {
  const builtin = parseConnectorManifest(
    {
      schemaVersion: 1,
      connectorId: "paseo",
      displayName: "Paseo Desktop Bridge",
      continuityMode: "live_desktop",
      protocolSummary: "Official Apache-2.0 @getpaseo/client",
      deleteSemantics: "archive",
      verificationTier: "gate0_verified",
      source: "builtin",
      packageName: "@kiteon/bridge-paseo",
      exportName: "createPaseoBridgeBackend",
      envSecretVars: ["PASEO_PASSWORD"],
    },
    { enforceSource: "builtin" },
  );
  assert.equal(builtin.verificationTier, "gate0_verified");

  // External npm package cannot spoof gate0_verified
  const ext = parseConnectorManifest(
    {
      schemaVersion: 1,
      connectorId: "my-harness",
      displayName: "My Harness Bridge",
      continuityMode: "live_desktop",
      protocolSummary: "Custom HTTP/SSE bridge",
      deleteSemantics: "delete",
      verificationTier: "gate0_verified",
      source: "npm_package",
      packageName: "@acme/kiteon-bridge-harness",
    },
    { enforceSource: "npm_package" },
  );
  assert.equal(ext.verificationTier, "unverified_custom");

  // npm package name security checks
  assert.equal(validateNpmPackageName("@acme/bridge-foo"), "@acme/bridge-foo");
  assert.equal(validateNpmPackageName("kiteon-bridge-custom"), "kiteon-bridge-custom");
  assert.throws(() => validateNpmPackageName("../evil-plugin"), /strict npm package name/);
  assert.throws(() => validateNpmPackageName("./local.js"), /valid npm package name/);
  assert.throws(() => validateNpmPackageName("file:///tmp/x.js"), /strict npm package name/);
  assert.throws(() => validateNpmPackageName("http://evil.com/x.js"), /strict npm package name/);

  // External bridge config validation
  const cfg = validateExternalBridgePackageConfig({
    connectorId: "custom-harness",
    packageName: "@acme/kiteon-bridge-harness",
    enabled: true,
    url: "http://127.0.0.1:9090",
    secretEnvVar: "HARNESS_TOKEN",
    options: { timeoutMs: 5000, mode: "strict", __proto__: { hacked: true } },
  });
  assert.equal(cfg.connectorId, "custom-harness");
  assert.equal(cfg.secretEnvVar, "HARNESS_TOKEN");
  assert.equal(cfg.options?.timeoutMs, 5000);
  assert.equal(Object.hasOwn(cfg.options!, "__proto__"), false);

  assert.throws(
    () =>
      validateExternalBridgePackageConfig({
        connectorId: "paseo",
        packageName: "kiteon-bridge-fake",
      }),
    /reserved for a built-in connector/,
  );
  assert.throws(
    () =>
      validateExternalBridgePackageConfig({
        connectorId: "custom-a",
        packageName: "kiteon-bridge-a",
        url: "http://user:pw@127.0.0.1:9090",
      }),
    /must not embed credentials/,
  );
});

test("adversarial review regressions: built-in modules, 204 emptyReturnsObject, URL redaction, SSE stop-in-chunk, WS re-entrancy & Blob 1009, permission ABA & reconcile, manifest defaultUrl", async () => {
  // P1-2 & P2-5 & P3-11: Node built-ins, prototype export names, KITEON_* secrets, defaultUrl validation
  for (const builtin of ["process", "fs", "child_process", "os", "vm"]) {
    assert.throws(() => validateNpmPackageName(builtin), /built-in module/);
  }
  for (const badExport of ["constructor", "__proto__", "prototype", "toString", "valueOf"]) {
    assert.throws(
      () =>
        validateExternalBridgePackageConfig({
          connectorId: "ext-bad-exp",
          packageName: "kiteon-bridge-sample",
          exportName: badExport,
        }),
      /Invalid externalBridge\.exportName/,
    );
  }
  for (const badEnv of ["KITEON_IPC_SECRET", "RELAY_ACCESS_TOKEN", "OPENCODE_SERVER_USERNAME", "KITEON_CUSTOM_SECRET"]) {
    assert.throws(
      () =>
        validateExternalBridgePackageConfig({
          connectorId: "ext-bad-env",
          packageName: "kiteon-bridge-sample",
          secretEnvVar: badEnv,
        }),
      /reserved and cannot be used/,
    );
  }
  assert.throws(
    () =>
      parseConnectorManifest({
        schemaVersion: 1,
        connectorId: "ext-url",
        displayName: "Bad URL",
        continuityMode: "live_desktop",
        protocolSummary: "Test",
        deleteSemantics: "delete",
        verificationTier: "unverified_custom",
        source: "npm_package",
        packageName: "kiteon-bridge-sample",
        defaultUrl: "javascript:alert(1)",
      }),
    /must use http\/https\/ws\/wss/,
  );

  // P2-4: redactUrlForError strips query tokens & passwords containing '/'
  try {
    validateBridgeWsUrl("ws://:badport/ws?token=supersecret123", { allowQuery: true });
    assert.fail("expected throw");
  } catch (err) {
    assert.ok(!String(err).includes("supersecret123"), `Leaked query secret: ${String(err)}`);
  }
  try {
    validateBridgeHttpUrl("http://user:sec/ret@:badport");
    assert.fail("expected throw");
  } catch (err) {
    assert.ok(!String(err).includes("sec/ret"), `Leaked slash password: ${String(err)}`);
  }

  // P1-3 & P2-6: 204 returns {} when emptyReturnsObject is true; SSE stop() inside onFrame halts same-chunk dispatch
  const srv = await listenServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    if (url.pathname === "/no-content") {
      res.writeHead(204);
      res.end();
      return;
    }
    if (url.pathname === "/two-frames") {
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      res.write('data: {"n":1}\n\ndata: {"n":2}\n\n');
      return;
    }
    res.writeHead(404);
    res.end();
  });
  const httpClient = new BridgeHttpClient({
    baseUrl: srv.baseUrl,
    sseReconnectBaseMs: 20,
    sseHealthyDurationMs: 50,
  });
  try {
    const emptyObj = await httpClient.requestJson<Record<string, unknown>>("GET", "/no-content", {
      emptyReturnsObject: true,
    });
    assert.deepEqual(emptyObj, {});
    const emptyUndef = await httpClient.requestJson<undefined>("GET", "/no-content", {
      emptyReturnsObject: true,
      allowEmpty: true,
    });
    assert.equal(emptyUndef, undefined);

    const seen: string[] = [];
    await new Promise<void>((resolve, reject) => {
      const t = setTimeout(() => reject(new Error("SSE two-frames timed out")), 3000);
      const handle = httpClient.connectSseStream({
        getRoute: () => "/two-frames",
        onFrame: (f) => {
          seen.push(f.data);
          handle.stop();
          setTimeout(() => {
            clearTimeout(t);
            resolve();
          }, 40);
          return true;
        },
      });
    });
    assert.deepEqual(seen, ['{"n":1}']);
  } finally {
    httpClient.abortAll();
    await srv.close();
  }

  // P2-7 & P2-8: WS onClose stop()+start() does not leak socket #2; oversized Blob fails closed with 1009; half-open inactivity timeout reconnects without close event
  class HalfOpenMockWs implements BridgeWebSocketLike {
    readyState = 0;
    binaryType?: string;
    closedWith?: { code?: number; reason?: string };
    suppressCloseEvent = false;
    private readonly listeners = new Map<string, Array<(arg?: any) => void>>();
    send(): void {}
    close(code?: number, reason?: string): void {
      this.readyState = 3;
      this.closedWith = { code, reason };
      if (!this.suppressCloseEvent) {
        this.emit("close", { code, reason });
      }
    }
    addEventListener(type: string, listener: (arg?: any) => void): void {
      const list = this.listeners.get(type) ?? [];
      list.push(listener);
      this.listeners.set(type, list);
    }
    emit(type: string, arg?: unknown): void {
      for (const fn of this.listeners.get(type) ?? []) fn(arg);
    }
    openNow(): void {
      this.readyState = 1;
      this.emit("open");
    }
  }

  const wsSockets: HalfOpenMockWs[] = [];
  let restartedOnce = false;
  const wsErrors: Error[] = [];
  const wsClient = new BridgeWsClient({
    url: "ws://127.0.0.1:3773/ws",
    maxMessageBytes: 32,
    reconnectBaseMs: 20,
    healthyDurationMs: 50,
    inactivityTimeoutMs: 40,
    webSocketFactory: () => {
      const s = new HalfOpenMockWs();
      wsSockets.push(s);
      return s;
    },
    onMessage: () => {},
    onError: (e) => wsErrors.push(e),
    onClose: () => {
      if (!restartedOnce) {
        restartedOnce = true;
        wsClient.stop();
        wsClient.start();
      }
    },
  });
  try {
    wsClient.start();
    wsSockets[0]!.openNow();
    wsSockets[0]!.close(1006, "drop");
    assert.equal(wsSockets.length, 2);
    wsSockets[1]!.openNow();
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(wsSockets.length, 2, "Must not overwrite restarted socket #2 via stale reconnect timer");

    // Oversized Blob-like frame triggers 1009 immediately even when close event is suppressed
    wsSockets[1]!.suppressCloseEvent = true;
    wsSockets[1]!.emit("message", { data: { size: 1024 } });
    assert.equal(wsSockets[1]!.closedWith?.code, 1009);
    assert.equal((wsErrors[0] as { code?: string }).code, "PAYLOAD_TOO_LARGE");

    // Reconnect fires automatically even with suppressCloseEvent
    await new Promise((r) => setTimeout(r, 40));
    assert.equal(wsSockets.length, 3);
    wsSockets[2]!.suppressCloseEvent = true;
    wsSockets[2]!.openNow();
    // Half-open inactivity timeout closes with 4000 and reconnects to socket #4 without awaiting close event
    await new Promise((r) => setTimeout(r, 90));
    assert.equal(wsSockets[2]!.closedWith?.code, 4000);
    assert.ok(wsSockets.length >= 4, "Half-open socket must reconnect after inactivity timeout");
  } finally {
    wsClient.stop();
  }

  // P2-9: Permission mediator ABA safety & reconcile skipping in-flight claims
  const med = new BridgePermissionMediator();
  const makePerm = (id: string, title: string) => ({
    requestId: id,
    threadId: "t1",
    segmentId: "s1",
    title,
    options: [...DEFAULT_BRIDGE_PERMISSION_OPTIONS],
    createdAt: Date.now(),
  });
  med.add("t1", makePerm("p1", "old"));
  const c1 = med.claim("t1", "p1");
  // Reconcile must NOT drop in-flight claimed p1
  const staleDuringFlight: string[] = [];
  assert.equal(med.reconcile("t1", new Set(), (p) => staleDuringFlight.push(p.requestId)), 0);
  assert.deepEqual(staleDuringFlight, []);
  // ABA: external remove + re-add new p1 + new claim c2; stale c1.commit() must return false and preserve c2
  med.remove("t1", "p1");
  med.add("t1", makePerm("p1", "new"));
  const c2 = med.claim("t1", "p1");
  assert.equal(c1.commit(), false);
  assert.equal(med.get("t1", "p1")?.title, "new");
  assert.throws(() => med.claim("t1", "p1"), { code: "PERMISSION_STALE" });
  assert.equal(c2.commit(), true);
  assert.equal(med.has("t1", "p1"), false);
});

test("timeline: prependEvents enforces maxRetainedBytes and stays strictly above evictedUpToSeq", () => {
  // 1) maxRetainedBytes cap
  const byteTl = new BridgeThreadTimeline({
    syncEpochPrefix: "b",
    initialSeq: 100,
    maxRetainedEvents: 50,
    maxRetainedBytes: 420,
  });
  byteTl.append({ threadId: "t1", segmentId: "s1", kind: "message_chunk", payload: { text: "tail-".padEnd(100, "x") } });
  const initialBytes = byteTl.retainedBytes;
  const prepended = byteTl.prependEvents([
    { ts: 1, threadId: "t1", segmentId: "s1", kind: "message_chunk", payload: { text: "old-1-".padEnd(100, "a") } },
    { ts: 2, threadId: "t1", segmentId: "s1", kind: "message_chunk", payload: { text: "old-2-".padEnd(100, "b") } },
    { ts: 3, threadId: "t1", segmentId: "s1", kind: "message_chunk", payload: { text: "old-3-".padEnd(100, "c") } },
  ]);
  assert.equal(prepended.length, 1, "Must keep only newest older item that fits in maxRetainedBytes");
  assert.equal(byteTl.retainedBytes <= 420, true, `retainedBytes ${byteTl.retainedBytes} must not exceed 420`);
  assert.equal(byteTl.retainedBytes > initialBytes, true);
  assert.equal(byteTl.events[0]!.seq, 100);
  assert.equal(byteTl.events[1]!.seq, 101);
  // Subsequent append must NOT immediately evict the prepended item due to budget overshoot
  assert.equal(byteTl.evictedUpToSeq, 0);

  // 2) _evictedUpToSeq lower bound
  const evTl = new BridgeThreadTimeline({
    syncEpochPrefix: "e",
    maxRetainedEvents: 2,
    maxRetainedBytes: 64 * 1024,
  });
  evTl.append({ threadId: "t1", segmentId: "s1", kind: "message_chunk", payload: { text: "1" } });
  evTl.append({ threadId: "t1", segmentId: "s1", kind: "message_chunk", payload: { text: "2" } });
  evTl.append({ threadId: "t1", segmentId: "s1", kind: "message_chunk", payload: { text: "3" } });
  evTl.append({ threadId: "t1", segmentId: "s1", kind: "message_chunk", payload: { text: "4" } });
  assert.equal(evTl.evictedUpToSeq, 2);
  assert.equal(evTl.events[0]!.seq, 3);
  const blocked = evTl.prependEvents([
    { ts: 0, threadId: "t1", segmentId: "s1", kind: "message_chunk", payload: { text: "stale" } },
  ]);
  assert.equal(blocked.length, 0, "Must never prepend at or below evictedUpToSeq");
  assert.equal(evTl.events[0]!.seq > evTl.evictedUpToSeq, true);
});
