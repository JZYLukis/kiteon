import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  BackendCapabilitiesSnapshot,
  DaemonMessage,
  generateIdentityKeyPair,
  parseBackendCapabilitiesSnapshot,
  ThreadSummary,
} from "@kiteon/protocol";
import {
  AggregateSessionBackend,
  DaemonCore,
  DaemonIdentityHost,
  KiteonNodeClient,
  KiteonWsServer,
  ThreadSyncBatchMessage,
} from "@kiteon/daemon";
import {
  createOpenCodeBridgeBackend,
  OpenCodeHttpClient,
  validateOpenCodeServerUrl,
} from "../src/index.js";

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

interface FakeOpenCodeServer {
  baseUrl: string;
  emitSse(event: { type: string; properties: Record<string, unknown> }): void;
  dropSseClients(): void;
  pushHistoryMessage(sessionId: string, entry: Record<string, unknown>): void;
  setAbortResult(result: boolean): void;
  receivedPrompts: Array<{ sessionId: string; body: Record<string, unknown> }>;
  receivedPermissions: Array<{ route: string; body: Record<string, unknown> }>;
  abortedSessions: string[];
  close(): Promise<void>;
}

async function startFakeOpenCodeServer(options?: {
  password?: string;
  username?: string;
  useV1PermissionRoute?: boolean;
  useGlobalEventRouteOnly?: boolean;
}): Promise<FakeOpenCodeServer> {
  const sseClients = new Set<http.ServerResponse>();
  const receivedPrompts: Array<{ sessionId: string; body: Record<string, unknown> }> = [];
  const receivedPermissions: Array<{ route: string; body: Record<string, unknown> }> = [];
  const abortedSessions: string[] = [];
  let abortResult = true;

  const sessions = new Map<
    string,
    {
      id: string;
      title: string;
      directory: string;
      parentID?: string;
      time: { created: number; updated: number };
    }
  >();

  sessions.set("ses_initial", {
    id: "ses_initial",
    title: "Refactor auth middleware",
    directory: "/workspace/demo-app",
    time: { created: 1763000000000, updated: 1763000100000 },
  });
  sessions.set("ses_subagent", {
    id: "ses_subagent",
    title: "Internal child",
    directory: "/workspace/demo-app",
    parentID: "ses_initial",
    time: { created: 1763000050000, updated: 1763000060000 },
  });

  const messagesBySession = new Map<string, unknown[]>([
    [
      "ses_initial",
      [
        {
          info: {
            id: "msg_u1",
            sessionID: "ses_initial",
            role: "user",
            time: { created: 1763000010000 },
          },
          parts: [{ id: "p_u1", type: "text", text: "Fix token expiry check" }],
        },
        {
          info: {
            id: "msg_a1",
            sessionID: "ses_initial",
            role: "assistant",
            providerID: "anthropic",
            modelID: "claude-sonnet-4",
            agent: "build",
            time: { created: 1763000020000, completed: 1763000050000 },
            tokens: { input: 1200, output: 300, cache: { read: 500 } },
          },
          parts: [
            { id: "p_r1", type: "reasoning", text: "Checking JWT exp boundary." },
            {
              id: "p_t1",
              type: "tool",
              callID: "call_edit_1",
              tool: "edit",
              state: {
                status: "completed",
                title: "Edit src/auth.ts",
                input: { path: "src/auth.ts" },
                output: "Updated 1 line",
                metadata: {
                  filediff: {
                    file: "src/auth.ts",
                    before: "if (exp < now) return false;",
                    after: "if (exp <= now) return false;",
                  },
                },
              },
            },
            { id: "p_m1", type: "text", text: "Fixed boundary condition in `src/auth.ts`." },
          ],
        },
      ],
    ],
  ]);

  const expectedAuth = options?.password
    ? `Basic ${Buffer.from(`${options.username ?? "opencode"}:${options.password}`, "utf8").toString("base64")}`
    : undefined;

  function emitSse(event: { type: string; properties: Record<string, unknown> }): void {
    const payload = options?.useGlobalEventRouteOnly
      ? JSON.stringify({ directory: "/workspace/demo-app", payload: event })
      : JSON.stringify(event);
    const frame = `data: ${payload}\n\n`;
    for (const res of sseClients) {
      res.write(frame);
    }
  }

  function readBody(req: http.IncomingMessage): Promise<Record<string, unknown>> {
    return new Promise((resolve) => {
      const chunks: Buffer[] = [];
      req.on("data", (c) => chunks.push(Buffer.isBuffer(c) ? c : Buffer.from(c)));
      req.on("end", () => {
        const raw = Buffer.concat(chunks).toString("utf8").trim();
        if (!raw) return resolve({});
        try {
          resolve(JSON.parse(raw) as Record<string, unknown>);
        } catch {
          resolve({});
        }
      });
    });
  }

  const server = http.createServer(async (req, res) => {
    if (expectedAuth && req.headers.authorization !== expectedAuth) {
      res.writeHead(401, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "Unauthorized" }));
      return;
    }

    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    const pathname = url.pathname;
    const method = req.method ?? "GET";

    if (method === "GET" && pathname === "/redirect-trap") {
      res.writeHead(302, { Location: "http://169.254.169.254/latest/meta-data" });
      res.end();
      return;
    }

    if (method === "GET" && pathname === "/global/health") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ healthy: true, version: "1.2.3-spec" }));
      return;
    }

    if (method === "GET" && pathname === "/config/providers") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          providers: [
            {
              id: "anthropic",
              name: "Anthropic",
              models: {
                "claude-sonnet-4": { id: "claude-sonnet-4", name: "Claude Sonnet 4", limit: { context: 200000 } },
              },
            },
            {
              id: "openai",
              name: "OpenAI",
              models: {
                "gpt-5": { id: "gpt-5", name: "GPT-5", limit: { context: 128000 } },
              },
            },
          ],
          default: { anthropic: "claude-sonnet-4", openai: "gpt-5" },
        }),
      );
      return;
    }

    if (method === "GET" && (pathname === "/event" || pathname === "/global/event")) {
      if (pathname === "/event" && options?.useGlobalEventRouteOnly) {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Not found" }));
        return;
      }
      res.writeHead(200, {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        Connection: "keep-alive",
      });
      sseClients.add(res);
      res.write(`data: ${JSON.stringify({ type: "server.connected", properties: {} })}\n\n`);
      req.on("close", () => sseClients.delete(res));
      return;
    }

    if (method === "GET" && pathname === "/session") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify(Array.from(sessions.values())));
      return;
    }

    if (method === "POST" && pathname === "/session") {
      const body = await readBody(req);
      const id = `ses_${sessions.size + 1}`;
      const now = Date.now();
      const created = {
        id,
        title: typeof body.title === "string" && body.title.trim() ? body.title.trim() : "New OpenCode Session",
        directory: url.searchParams.get("directory") ?? "/workspace",
        time: { created: now, updated: now },
      };
      sessions.set(id, created);
      messagesBySession.set(id, []);
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify(created));
      return;
    }

    const sesMatch = /^\/session\/([^/]+)(?:\/(.+))?$/.exec(pathname);
    if (sesMatch) {
      const sessionId = decodeURIComponent(sesMatch[1]!);
      const sub = sesMatch[2];
      const existing = sessions.get(sessionId);

      if (!sub && method === "PATCH") {
        const body = await readBody(req);
        if (!existing) {
          res.writeHead(404);
          res.end();
          return;
        }
        existing.title = String(body.title ?? existing.title);
        existing.time.updated = Date.now();
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(existing));
        return;
      }

      if (!sub && method === "DELETE") {
        sessions.delete(sessionId);
        messagesBySession.delete(sessionId);
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end("true");
        return;
      }

      if (sub === "message" && method === "GET") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(messagesBySession.get(sessionId) ?? []));
        return;
      }

      if ((sub === "prompt_async" || sub === "message") && method === "POST") {
        const body = await readBody(req);
        receivedPrompts.push({ sessionId, body });
        res.writeHead(204);
        res.end();
        return;
      }

      if (sub === "abort" && method === "POST") {
        abortedSessions.push(sessionId);
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(abortResult ? "true" : "false");
        return;
      }

      const v1Perm = /^permissions\/([^/]+)$/.exec(sub ?? "");
      if (v1Perm && method === "POST") {
        const body = await readBody(req);
        receivedPermissions.push({ route: pathname, body });
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end("true");
        return;
      }
    }

    const v2Perm = /^\/permission\/([^/]+)\/reply$/.exec(pathname);
    if (v2Perm && method === "POST") {
      if (options?.useV1PermissionRoute) {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Legacy server" }));
        return;
      }
      const body = await readBody(req);
      receivedPermissions.push({ route: pathname, body });
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end("true");
      return;
    }

    res.writeHead(404, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ error: `Unhandled ${method} ${pathname}` }));
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
  const addr = server.address();
  assert.ok(addr && typeof addr === "object");

  return {
    baseUrl: `http://127.0.0.1:${addr.port}`,
    emitSse,
    dropSseClients: () => {
      for (const r of sseClients) {
        r.end();
      }
      sseClients.clear();
    },
    pushHistoryMessage: (sessionId: string, entry: Record<string, unknown>) => {
      const list = messagesBySession.get(sessionId) ?? [];
      list.push(entry);
      messagesBySession.set(sessionId, list);
    },
    setAbortResult: (result: boolean) => {
      abortResult = result;
    },
    receivedPrompts,
    receivedPermissions,
    abortedSessions,
    close: async () => {
      for (const r of sseClients) {
        r.end();
      }
      sseClients.clear();
      await new Promise<void>((resolve) => server.close(() => resolve()));
    },
  };
}

test("validateOpenCodeServerUrl enforces loopback/TLS security and OpenCodeHttpClient rejects redirects", async () => {
  assert.equal(validateOpenCodeServerUrl("http://127.0.0.1:4096/"), "http://127.0.0.1:4096");
  assert.equal(validateOpenCodeServerUrl("http://127.0.0.2:4096/"), "http://127.0.0.2:4096");
  assert.equal(validateOpenCodeServerUrl("http://[::1]:4096/"), "http://[::1]:4096");
  assert.equal(validateOpenCodeServerUrl("http://localhost:4096"), "http://localhost:4096");
  assert.equal(validateOpenCodeServerUrl("https://opencode.example.com/api/"), "https://opencode.example.com/api");
  assert.throws(() => validateOpenCodeServerUrl("http://192.168.1.50:4096"), /Refusing insecure/);
  // Regression (P1 #1): hostnames merely starting with "127." must NOT bypass loopback guard
  assert.throws(() => validateOpenCodeServerUrl("http://127.evil.com:4096"), /Refusing insecure/);
  assert.throws(() => validateOpenCodeServerUrl("http://127.0.0.1.nip.io:4096"), /Refusing insecure/);
  assert.equal(
    validateOpenCodeServerUrl("http://192.168.1.50:4096", { allowInsecureRemote: true }),
    "http://192.168.1.50:4096",
  );
  assert.throws(() => validateOpenCodeServerUrl("http://user:pass@127.0.0.1:4096"), /embed credentials/);
  assert.throws(() => validateOpenCodeServerUrl("ws://127.0.0.1:4096"), /http:\/\/ or https:\/\//);
  assert.throws(() => validateOpenCodeServerUrl("http://127.0.0.1:4096/?foo=bar"), /query parameters/);

  const fake = await startFakeOpenCodeServer();
  try {
    const httpClient = new OpenCodeHttpClient({ baseUrl: fake.baseUrl });
    await assert.rejects(() => httpClient.requestJson("GET", "/redirect-trap"), /Unexpected HTTP redirect/);
  } finally {
    await fake.close();
  }
});

test("OpenCodeBridgeBackend full E2EE loop: Basic Auth, history hydration + diffs, deduplicated SSE streaming, permissions, cancel & switchEngine", async () => {
  const dir = makeTempDir("kiteon-opencode-e2ee-");
  const fake = await startFakeOpenCodeServer({ password: "secret-test-password" });

  try {
    // Missing/wrong password fails cleanly at start
    await assert.rejects(
      () =>
        createOpenCodeBridgeBackend({
          dataDir: dir,
          opencodeUrl: fake.baseUrl,
          opencodePassword: "wrong-password",
        }),
      /Unauthorized/,
    );

    const idHost = new DaemonIdentityHost(dir, "OpenCode Hub");
    const bridge = await createOpenCodeBridgeBackend({
      dataDir: dir,
      identityHost: idHost,
      opencodeUrl: fake.baseUrl,
      opencodePassword: "secret-test-password",
    });

    const server = new KiteonWsServer(bridge, { host: "127.0.0.1", port: 0 });
    const addr = await server.start();
    const pairing = bridge.issuePairingToken(60_000);
    const client = new KiteonNodeClient({
      url: `ws://127.0.0.1:${addr.port}${addr.wsPath}`,
      clientId: "opencode_mobile_1",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: idHost.identityStore.identityPublicKeyBase64Url,
      pairingToken: pairing.token,
    });

    const receivedMsgs: DaemonMessage[] = [];
    client.on("message", (m: DaemonMessage) => receivedMsgs.push(m));

    async function rpcOk<T>(msg: Parameters<KiteonNodeClient["request"]>[0]): Promise<T> {
      const resp = await client.request(msg);
      if (!resp.ok) throw new Error(`${resp.error?.code}: ${resp.error?.message}`);
      return resp.result as T;
    }

    try {
      await client.connect();

      // 1. Capabilities conform strictly to protocol validator
      const capsRes = await rpcOk<{ capabilities: BackendCapabilitiesSnapshot }>({ type: "get_capabilities" });
      const validated = parseBackendCapabilitiesSnapshot(capsRes.capabilities);
      assert.equal(validated.backendId, "opencode");
      assert.equal(validated.continuityMode, "live_desktop");
      assert.equal(validated.deleteSemantics, "delete");
      assert.equal(validated.capabilities.liveDesktopContinuity.level, "native");

      // 2. Providers & models catalog
      const engRes = await rpcOk<{ engines: Array<{ id: string; models?: Array<{ value: string }> }>; defaultEngineId: string }>({
        type: "list_engines",
      });
      assert.deepEqual(
        engRes.engines.map((e) => e.id),
        ["anthropic", "openai"],
      );
      assert.equal(engRes.engines[0]?.models?.[0]?.value, "anthropic/claude-sonnet-4");

      // 3. List sessions filters out subagent child sessions
      const listRes = await rpcOk<{ threads: ThreadSummary[] }>({ type: "list_threads" });
      assert.equal(listRes.threads.length, 1);
      assert.equal(listRes.threads[0]?.threadId, "ses_initial");

      // 4. Subscribe hydrates messages + reasoning + tool call + structured diff
      const batchPromise = new Promise<ThreadSyncBatchMessage>((resolve) => {
        const onMsg = (m: DaemonMessage) => {
          if (m.type === "sync_batch" && m.threadId === "ses_initial") {
            client.off("message", onMsg);
            resolve(m);
          }
        };
        client.on("message", onMsg);
      });
      await rpcOk({ type: "subscribe_thread", threadId: "ses_initial", afterSeq: 0 });
      const batch = await batchPromise;
      assert.ok(batch.events.some((e) => e.kind === "user_message" && e.payload.text === "Fix token expiry check"));
      assert.ok(batch.events.some((e) => e.kind === "thought_chunk" && e.payload.text === "Checking JWT exp boundary."));
      const toolEv = batch.events.find((e) => e.kind === "tool_call");
      assert.ok(toolEv);
      const diffs = toolEv.payload.diffs as Array<{ path: string; newText: string }>;
      assert.equal(diffs[0]?.path, "src/auth.ts");
      assert.match(diffs[0]?.newText ?? "", /exp <= now/);
      assert.equal(batch.config.contextUsed, 2000);
      assert.equal(batch.config.contextSize, 200000);

      // 5. Send prompt with text + image attachment & verify OpenCode file part format
      await rpcOk({
        type: "send_prompt",
        threadId: "ses_initial",
        text: "Explain this screenshot",
        attachments: [{ mimeType: "image/png", data: "iVBORw0KGgo=", fileName: "ui.png" }],
      });
      assert.equal(fake.receivedPrompts.length, 1);
      const sentParts = fake.receivedPrompts[0]!.body.parts as Array<Record<string, unknown>>;
      assert.equal(sentParts[0]?.type, "text");
      assert.equal(sentParts[1]?.type, "file");
      assert.equal(sentParts[1]?.url, "data:image/png;base64,iVBORw0KGgo=");

      // 6. Stream incremental delta + cumulative part snapshot -> ZERO duplicate text!
      const idleWait = new Promise<void>((resolve) => {
        const onMsg = (m: DaemonMessage) => {
          if (m.type === "event" && m.event.kind === "turn_completed" && m.event.seq > batch.latestSeq) {
            client.off("message", onMsg);
            resolve();
          }
        };
        client.on("message", onMsg);
      });
      fake.emitSse({
        type: "message.part.delta",
        properties: { sessionID: "ses_initial", partID: "p_live_1", field: "text", delta: "Hello " },
      });
      fake.emitSse({
        type: "message.part.updated",
        properties: {
          part: { id: "p_live_1", sessionID: "ses_initial", messageID: "msg_a2", type: "text", text: "Hello world!" },
        },
      });
      fake.emitSse({ type: "session.idle", properties: { sessionID: "ses_initial" } });
      await idleWait;

      const liveChunks = receivedMsgs
        .filter((m): m is Extract<DaemonMessage, { type: "event" }> => m.type === "event" && m.event.kind === "message_chunk")
        .map((m) => String(m.event.payload.text ?? ""))
        .join("");
      assert.equal(liveChunks, "Hello world!");

      // 7. Bidirectional permission prompt & reply
      const permWait = new Promise<void>((resolve) => {
        const onMsg = (m: DaemonMessage) => {
          if (m.type === "event" && m.event.kind === "permission_request") {
            client.off("message", onMsg);
            resolve();
          }
        };
        client.on("message", onMsg);
      });
      fake.emitSse({
        type: "permission.asked",
        properties: {
          id: "perm_99",
          sessionID: "ses_initial",
          permission: "bash",
          patterns: ["npm test"],
        },
      });
      await permWait;

      await rpcOk({
        type: "reply_permission",
        threadId: "ses_initial",
        requestId: "perm_99",
        outcome: "selected",
        optionId: "allow_once",
      });
      assert.equal(fake.receivedPermissions.length, 1);
      assert.equal(fake.receivedPermissions[0]?.route, "/permission/perm_99/reply");
      assert.equal(fake.receivedPermissions[0]?.body.reply, "once");

      // 8. Cancel turn aborts upstream and fails closed on pending permissions
      const permWait2 = new Promise<void>((resolve) => {
        const onMsg = (m: DaemonMessage) => {
          if (m.type === "event" && m.event.kind === "permission_request" && m.event.payload.requestId === "perm_100") {
            client.off("message", onMsg);
            resolve();
          }
        };
        client.on("message", onMsg);
      });
      fake.emitSse({
        type: "permission.asked",
        properties: { id: "perm_100", sessionID: "ses_initial", permission: "edit", patterns: ["a.ts"] },
      });
      await permWait2;
      await rpcOk({ type: "cancel_turn", threadId: "ses_initial" });
      assert.deepEqual(fake.abortedSessions, ["ses_initial"]);
      assert.ok(
        receivedMsgs.some(
          (m) =>
            m.type === "event" &&
            m.event.kind === "permission_resolved" &&
            m.event.payload.requestId === "perm_100" &&
            m.event.payload.outcome === "cancelled",
        ),
      );

      // 9. Switch engine updates provider/model mid-session
      const switched = await rpcOk<{ thread: ThreadSummary }>({
        type: "switch_engine",
        threadId: "ses_initial",
        engineId: "openai",
      });
      assert.equal(switched.thread.activeEngineId, "openai");

      // 10. Create, rename, and delete session
      const created = await rpcOk<{ thread: ThreadSummary }>({
        type: "create_thread",
        cwd: "/workspace/new",
        title: "Created from Mobile",
      });
      const renamed = await rpcOk<{ thread: ThreadSummary }>({
        type: "rename_thread",
        threadId: created.thread.threadId,
        title: "Renamed from Mobile",
      });
      assert.equal(renamed.thread.title, "Renamed from Mobile");
      await rpcOk({ type: "delete_thread", threadId: created.thread.threadId });
    } finally {
      await client.close();
      await server.close();
      await bridge.shutdown();
    }
  } finally {
    await fake.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("OpenCodeBridgeBackend falls back cleanly to /global/event + v1 permission route and mounts inside AggregateSessionBackend with Native ACP", async () => {
  const dir = makeTempDir("kiteon-opencode-agg-");
  const fake = await startFakeOpenCodeServer({
    useV1PermissionRoute: true,
    useGlobalEventRouteOnly: true,
  });

  try {
    const idHost = new DaemonIdentityHost(dir, "Combined Hub");
    const agg = await AggregateSessionBackend.create({
      identityHost: idHost,
      defaultConnectorId: "opencode",
      recoveryIntervalMs: 0,
      connectors: [
        {
          connectorId: "opencode",
          displayName: "OpenCode Server Bridge",
          continuityMode: "live_desktop",
          protocolSummary: "Official OpenCode HTTP REST + SSE API",
          deleteSemantics: "delete",
          create: () =>
            createOpenCodeBridgeBackend({
              dataDir: dir,
              identityHost: idHost,
              opencodeUrl: fake.baseUrl,
            }),
        },
        {
          connectorId: "acp",
          displayName: "Native ACP Host",
          continuityMode: "headless_local",
          protocolSummary: "Standard ACP over stdio",
          deleteSemantics: "delete",
          create: async () =>
            new DaemonCore({
              dataDir: dir,
              identityHost: idHost,
              engines: [{ id: "agy", name: "Antigravity", command: "agy", args: ["acp"] }],
              defaultEngineId: "agy",
            }),
        },
      ],
    });

    try {
      const caps = await agg.getCapabilities();
      assert.equal(caps.backendId, "aggregate");
      assert.equal(caps.connectors?.length, 2);
      assert.equal(caps.connectors?.[0]?.connectorId, "opencode");
      assert.equal(caps.connectors?.[0]?.status, "online");
      assert.equal(caps.connectors?.[1]?.connectorId, "acp");
      assert.equal(caps.connectors?.[1]?.status, "online");

      const threads = await agg.listThreads();
      assert.ok(threads.some((t) => t.threadId === "kconn::opencode::ses_initial" && t.connectorId === "opencode"));

      // Verify v1 permission fallback route works through AggregateSessionBackend
      await agg.replyPermission("kconn::opencode::ses_initial", "perm_v1", "selected", "allow_always", "c1");
      assert.equal(fake.receivedPermissions[0]?.route, "/session/ses_initial/permissions/perm_v1");
      assert.equal(fake.receivedPermissions[0]?.body.response, "always");
    } finally {
      await agg.shutdown();
    }
  } finally {
    await fake.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("OpenCodeBridgeBackend adversarial review regressions: fullReset, hydration race, user delta filter, SSE reconnect resync, segments, model broadcast, subagent delete & abort=false", async () => {
  const dir = makeTempDir("kiteon-opencode-regress-");
  const fake = await startFakeOpenCodeServer();
  try {
    const bridge = await createOpenCodeBridgeBackend({
      dataDir: dir,
      opencodeUrl: fake.baseUrl,
    });
    try {
      const broadcasts: DaemonMessage[] = [];
      const subEvents: DaemonMessage[] = [];
      const connSub = { clientId: "c_conn", send: (m: DaemonMessage) => broadcasts.push(m) };
      const threadSub = { clientId: "c_sub", send: (m: DaemonMessage) => subEvents.push(m) };
      bridge.registerConnection(connSub);

      // P1 #3: Emit live SSE BEFORE initial subscribeThread, then subscribe concurrently twice
      fake.emitSse({
        type: "message.part.delta",
        properties: { sessionID: "ses_initial", messageID: "msg_pre", partID: "p_pre", field: "text", delta: "Stale pre-sub" },
      });
      await new Promise((r) => setTimeout(r, 20));
      const [b1, b2] = await Promise.all([
        bridge.subscribeThread("ses_initial", 0, threadSub),
        bridge.subscribeThread("ses_initial", 0, { clientId: "c_sub2", send: () => {} }),
      ]);
      // Canonical history must be strictly chronological with exactly ONE user_message and ONE turn_completed
      assert.equal(b1.events.filter((e) => e.kind === "user_message").length, 1);
      assert.equal(b1.events.filter((e) => e.kind === "turn_completed").length, 1);
      assert.equal(b1.events[0]?.kind, "user_message");
      assert.equal(b1.events.length, b2.events.length);

      // P1 #2: fullReset must be true on mismatched syncEpoch AND on afterSeq > latestSeq
      const resetEpoch = await bridge.subscribeThread("ses_initial", 1, threadSub, "stale-epoch");
      assert.equal(resetEpoch.fullReset, true);
      const resetSeq = await bridge.subscribeThread("ses_initial", b1.latestSeq + 99, threadSub, b1.syncEpoch);
      assert.equal(resetSeq.fullReset, true);

      // P1 #3: message.part.delta for a known user message must NOT emit message_chunk
      const beforeUserDelta = subEvents.length;
      fake.emitSse({
        type: "message.updated",
        properties: { info: { id: "msg_user_2", sessionID: "ses_initial", role: "user" } },
      });
      fake.emitSse({
        type: "message.part.delta",
        properties: { sessionID: "ses_initial", messageID: "msg_user_2", partID: "p_u2", field: "text", delta: "User echo" },
      });
      await new Promise((r) => setTimeout(r, 25));
      assert.equal(
        subEvents.slice(beforeUserDelta).some((m) => m.type === "event" && m.event.kind === "message_chunk"),
        false,
      );

      // P2 #4: session.deleted for untracked subagent session must NOT broadcast thread_deleted
      const beforeDel = broadcasts.length;
      fake.emitSse({
        type: "session.deleted",
        properties: { info: { id: "ses_subagent" } },
      });
      await new Promise((r) => setTimeout(r, 25));
      assert.equal(
        broadcasts.slice(beforeDel).some((m) => m.type === "thread_deleted" && m.threadId === "ses_subagent"),
        false,
      );

      // P2 #2: multiple switchEngine calls preserve distinct segment history in subscribeThread
      await bridge.switchEngine("ses_initial", "openai");
      await bridge.switchEngine("ses_initial", "anthropic");
      const postSwitch = await bridge.subscribeThread("ses_initial", 0, threadSub);
      assert.equal(postSwitch.segments.length, 3);
      assert.equal(new Set(postSwitch.segments.map((s) => s.segmentId)).size, 3);

      // P2 #3: setConfigOption("model", ...) changing provider broadcasts thread_updated
      const beforeModel = broadcasts.length;
      await bridge.setConfigOption("ses_initial", "model", "openai/gpt-5");
      assert.ok(
        broadcasts
          .slice(beforeModel)
          .some((m) => m.type === "thread_updated" && m.thread.activeEngineId === "openai"),
      );

      // P2 #5: cancelTurn does NOT emit turn_completed when upstream abort returns false
      await bridge.sendPrompt("ses_initial", "Start task");
      fake.setAbortResult(false);
      const beforeAbort = subEvents.length;
      const cancelRes = await bridge.cancelTurn("ses_initial");
      assert.equal(cancelRes.cancelled, false);
      assert.equal(
        subEvents.slice(beforeAbort).some((m) => m.type === "event" && m.event.kind === "turn_completed"),
        false,
      );

      // P1 #4: SSE reconnect gap recovery re-hydrates missed messages and delivers them live
      fake.pushHistoryMessage("ses_initial", {
        info: {
          id: "msg_missed_1",
          sessionID: "ses_initial",
          role: "assistant",
          providerID: "openai",
          modelID: "gpt-5",
          time: { created: Date.now(), completed: Date.now() + 10 },
        },
        parts: [{ id: "p_missed_1", type: "text", text: "Recovered after SSE drop!" }],
      });
      fake.dropSseClients();
      // Wait for SSE reconnect (initial backoff ~500ms) + re-hydration
      const deadline = Date.now() + 4_000;
      while (Date.now() < deadline) {
        if (
          subEvents.some(
            (m) => m.type === "event" && m.event.kind === "message_chunk" && m.event.payload.text === "Recovered after SSE drop!",
          )
        ) {
          break;
        }
        await new Promise((r) => setTimeout(r, 50));
      }
      assert.ok(
        subEvents.some(
          (m) => m.type === "event" && m.event.kind === "message_chunk" && m.event.payload.text === "Recovered after SSE drop!",
        ),
        "Expected SSE reconnect to re-hydrate missed assistant output",
      );
      assert.ok(
        subEvents.some(
          (m) => m.type === "event" && m.event.kind === "turn_completed" && m.event.payload.stopReason === "end_turn",
        ),
        "Expected SSE reconnect to emit turn_completed for missed completed turn",
      );

      // Parallel review regressions:
      // 1. session.error followed by session.idle must NOT emit a second turn_completed
      await bridge.sendPrompt("ses_initial", "Trigger error turn");
      const beforeErrCount = subEvents.filter(
        (m) => m.type === "event" && m.event.kind === "turn_completed",
      ).length;
      fake.emitSse({
        type: "session.error",
        properties: { sessionID: "ses_initial", message: "Upstream model failure" },
      });
      fake.emitSse({
        type: "session.idle",
        properties: { sessionID: "ses_initial" },
      });
      await new Promise((r) => setTimeout(r, 30));
      const afterErrCount = subEvents.filter(
        (m) => m.type === "event" && m.event.kind === "turn_completed",
      ).length;
      assert.equal(afterErrCount - beforeErrCount, 1);

      // 2. replyPermission rejects unknown optionId with INVALID_OPTION
      await assert.rejects(
        () => bridge.replyPermission("ses_initial", "perm_x", "selected", "bogus_option", "c1"),
        (err: unknown) => (err as { code?: string })?.code === "INVALID_OPTION",
      );

      // 3. message.part.delta ignores non-text fields and missing partID
      const beforeNoise = subEvents.length;
      fake.emitSse({
        type: "message.part.delta",
        properties: { sessionID: "ses_initial", partID: "p_meta", field: "state.output", delta: "ignored" },
      });
      fake.emitSse({
        type: "message.part.delta",
        properties: { sessionID: "ses_initial", field: "text", delta: "no-part-id" },
      });
      await new Promise((r) => setTimeout(r, 20));
      assert.equal(
        subEvents.slice(beforeNoise).some((m) => m.type === "event" && m.event.kind === "message_chunk"),
        false,
      );

      // 4. switchEngine local model override survives SSE reconnect resync without reverting
      await bridge.switchEngine("ses_initial", "anthropic", { modelId: "claude-sonnet-4" });
      fake.dropSseClients();
      await new Promise((r) => setTimeout(r, 700));
      const afterReconnect = await bridge.subscribeThread("ses_initial", 0, threadSub);
      assert.equal(afterReconnect.thread.activeEngineId, "anthropic");

      // 5. OpenCodeHttpClient rejects ':' in username and redacts malformed credential URLs
      assert.throws(
        () => new OpenCodeHttpClient({ baseUrl: fake.baseUrl, username: "bad:user", password: "secret" }),
        /must not contain ':'/i,
      );
      assert.throws(
        () => validateOpenCodeServerUrl("http://alice:supersecret@:badport"),
        (err: unknown) => {
          const msg = err instanceof Error ? err.message : String(err);
          return !msg.includes("supersecret") && msg.includes("[REDACTED]");
        },
      );
    } finally {
      await bridge.shutdown();
    }
  } finally {
    await fake.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
