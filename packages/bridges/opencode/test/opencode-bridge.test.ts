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
  BUILTIN_CONNECTOR_MANIFESTS,
  DaemonCore,
  DaemonIdentityHost,
  KiteonNodeClient,
  KiteonWsServer,
  ThreadSyncBatchMessage,
} from "@kiteon/daemon";
import {
  createOpenCodeBridgeBackend,
  DEFAULT_OPENCODE_URL,
  KITEON_CONNECTOR_MANIFEST,
  OpenCodeHttpClient,
  validateOpenCodeServerUrl,
} from "../src/index.js";

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

async function waitFor<T>(
  fn: () => Promise<T | undefined | false | null> | T | undefined | false | null,
  timeoutMs = 4000,
): Promise<T> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const val = await fn();
    if (val !== undefined && val !== false && val !== null) return val;
    await new Promise((r) => setTimeout(r, 15));
  }
  throw new Error("Timed out waiting for condition");
}

interface FakeOpenCodeServer {
  baseUrl: string;
  emitSse(event: { type: string; properties: Record<string, unknown> }): void;
  dropSseClients(): void;
  getSseConnectCount(): number;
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
  let sseConnectCount = 0;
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
      sseConnectCount += 1;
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
    getSseConnectCount: () => sseConnectCount,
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
      const sseBeforeDrop = fake.getSseConnectCount();
      fake.dropSseClients();
      await waitFor(() => fake.getSseConnectCount() > sseBeforeDrop);
      const afterReconnect = await bridge.subscribeThread("ses_initial", 0, threadSub);
      assert.equal(afterReconnect.thread.activeEngineId, "anthropic");

      // 4b. OpenCode `task` subagent tool emits name, kind="subagent", structured subagent & rawOutput
      fake.emitSse({
        type: "message.part.updated",
        properties: {
          part: {
            id: "prt_task_sub_1",
            sessionID: "ses_initial",
            messageID: "msg_a1",
            type: "tool",
            tool: "task",
            callID: "call_oc_task_1",
            state: {
              status: "completed",
              title: "Explore auth flow",
              input: {
                subagent_type: "explore",
                description: "Explore auth flow",
                prompt: "Trace JWT validation",
              },
              output: "JWT check is in src/auth.ts.",
              metadata: { sessionId: "ses_subagent" },
            },
          },
        },
      });
      const ocTaskEv = await waitFor(() =>
        subEvents.find(
          (m) =>
            m.type === "event" &&
            (m.event.kind === "tool_call" || m.event.kind === "tool_call_update") &&
            m.event.payload.toolCallId === "call_oc_task_1",
        ),
      );
      assert.ok(ocTaskEv && ocTaskEv.type === "event", "Expected OpenCode task subagent event");
      assert.equal(ocTaskEv.event.payload.name, "task");
      assert.equal(ocTaskEv.event.payload.kind, "subagent");
      assert.equal(ocTaskEv.event.payload.rawOutput, "JWT check is in src/auth.ts.");
      const ocSub = ocTaskEv.event.payload.subagent as Record<string, unknown>;
      assert.equal(ocSub.id, "ses_subagent");
      assert.equal(ocSub.agentType, "explore");
      assert.equal(ocSub.description, "Explore auth flow");
      assert.equal(ocSub.prompt, "Trace JWT validation");
      assert.equal(ocSub.result, "JWT check is in src/auth.ts.");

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

test("OpenCodeBridgeBackend P1-13..P1-17 regressions: history pagination, fail-closed abort, SSE backoff, >8 MiB history, and stale permission reconciliation", async () => {
  // P1-13: >800 events (1,200 events) retain archive and paginate back to seq 1
  {
    const dir = makeTempDir("kiteon-opencode-p1-13-");
    const fake = await startFakeOpenCodeServer();
    try {
      const bridge = await createOpenCodeBridgeBackend({ dataDir: dir, opencodeUrl: fake.baseUrl });
      try {
        const created = await bridge.createThread("/workspace", "anthropic", "Long Thread");
        for (let i = 0; i < 1200; i += 1) {
          fake.emitSse({
            type: "message.part.delta",
            properties: {
              sessionID: created.threadId,
              messageID: "msg_long",
              partID: "part_long",
              field: "text",
              delta: `c${i} `,
            },
          });
        }
        const sub = { clientId: "c-hist", send() {} };
        const batch = await waitFor(async () => {
          const b = await bridge.subscribeThread(created.threadId, 0, sub);
          return b.latestSeq >= 1200 ? b : false;
        });
        assert.equal(batch.hasOlder, true);
        assert.ok(batch.historyCursor);
        assert.equal(batch.events.length, 400);
        assert.equal(batch.events[0]!.seq, 801);
        assert.equal(batch.events[batch.events.length - 1]!.seq, 1200);

        const collected = [...batch.events];
        let cursor: string | undefined = batch.historyCursor;
        let hasOlder: boolean = Boolean(batch.hasOlder);
        while (hasOlder && cursor) {
          const page = bridge.getThreadHistory(created.threadId, cursor, batch.syncEpoch);
          collected.unshift(...page.events);
          hasOlder = page.hasOlder;
          cursor = page.nextCursor;
        }
        assert.equal(collected.length, 1200);
        assert.equal(collected[0]!.seq, 1);
        assert.equal(collected[1199]!.seq, 1200);

        assert.throws(
          () => bridge.getThreadHistory(created.threadId, "10", "wrong-epoch"),
          { code: "SYNC_EPOCH_CHANGED" },
        );
        assert.throws(
          () => bridge.getThreadHistory(created.threadId, "not-a-seq", batch.syncEpoch),
          { code: "INVALID_HISTORY_CURSOR" },
        );
      } finally {
        await bridge.shutdown();
      }
    } finally {
      await fake.close();
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }

  // P1-14: fail-closed abortSession parsing
  {
    let abortStatus = 200;
    let abortBody = "false";
    const srv = http.createServer((req, res) => {
      if (req.url === "/session/s1/abort" && req.method === "POST") {
        res.writeHead(abortStatus, abortStatus === 204 ? undefined : { "Content-Type": "application/json" });
        res.end(abortBody);
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const addr = srv.address() as { port: number };
    try {
      const client = new OpenCodeHttpClient({ baseUrl: `http://127.0.0.1:${addr.port}` });
      for (const [status, body] of [
        [200, "false"],
        [200, JSON.stringify({ aborted: false })],
        [200, JSON.stringify({ ok: false })],
        [200, JSON.stringify({ cancelled: false })],
        [200, "{}"],
        [204, ""],
      ] as Array<[number, string]>) {
        abortStatus = status;
        abortBody = body;
        assert.equal(await client.abortSession("s1"), false, `Expected false for ${status} ${body}`);
      }
      for (const body of [
        "true",
        JSON.stringify({ aborted: true }),
        JSON.stringify({ cancelled: true }),
        JSON.stringify({ ok: true }),
      ]) {
        abortStatus = 200;
        abortBody = body;
        assert.equal(await client.abortSession("s1"), true, `Expected true for ${body}`);
      }
    } finally {
      await new Promise<void>((r) => srv.close(() => r()));
    }
  }

  // P1-15: SSE backoff grows when HTTP 200 immediately closes or returns non-SSE content-type, without resync storm
  {
    const connectTimes: number[] = [];
    let mode: "bad-ctype" | "immediate-end" = "bad-ctype";
    const srv = http.createServer((req, res) => {
      if (req.url === "/event") {
        connectTimes.push(Date.now());
        if (mode === "bad-ctype") {
          res.writeHead(200, { "Content-Type": "text/html" });
          res.end("<html>not sse</html>");
        } else {
          res.writeHead(200, { "Content-Type": "text/event-stream" });
          res.end();
        }
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const addr = srv.address() as { port: number };
    try {
      const client = new OpenCodeHttpClient({
        baseUrl: `http://127.0.0.1:${addr.port}`,
        sseReconnectBaseMs: 30,
        sseHealthyDurationMs: 5_000,
      });
      let connectedCalls = 0;
      const handle = client.connectEventStream({
        onEvent: () => {},
        onConnected: () => {
          connectedCalls += 1;
        },
      });
      await waitFor(() => connectTimes.length >= 2);
      mode = "immediate-end";
      await waitFor(() => connectTimes.length >= 4);
      handle.stop();

      assert.equal(connectedCalls, 0, "Immediate-close / wrong-content-type stream must not call onConnected");
      assert.ok(connectTimes.length >= 3 && connectTimes.length <= 5, `Expected exponential backoff, got ${connectTimes.length} attempts`);
      const gap1 = connectTimes[1]! - connectTimes[0]!;
      const lastGap = connectTimes[connectTimes.length - 1]! - connectTimes[connectTimes.length - 2]!;
      assert.ok(lastGap > gap1 * 1.5, `Expected growing backoff (${gap1}ms -> ${lastGap}ms)`);
    } finally {
      await new Promise<void>((r) => srv.close(() => r()));
    }
  }

  // P1-16: >8 MiB /session/:id/message response (even ignoring ?limit) opens cleanly via streaming tail reader
  {
    const dir = makeTempDir("kiteon-opencode-p1-16-");
    const bigPayloadEntries = Array.from({ length: 120 }, (_, idx) => ({
      info: {
        id: `msg_big_${idx}`,
        sessionID: "ses_big",
        role: idx % 2 === 0 ? "user" : "assistant",
        time: { created: 1_700_000_000_000 + idx * 1000, ...(idx % 2 === 1 ? { completed: 1_700_000_000_500 + idx * 1000 } : {}) },
      },
      parts: [
        {
          id: `prt_big_${idx}`,
          type: "text",
          text: `entry-${idx}-` + "X".repeat(80_000),
        },
      ],
    }));
    const bigJson = JSON.stringify(bigPayloadEntries);
    assert.ok(Buffer.byteLength(bigJson, "utf8") > 8 * 1024 * 1024);

    const activeSse = new Set<http.ServerResponse>();
    const srv = http.createServer((req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      if (url.pathname === "/global/health") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ healthy: true }));
        return;
      }
      if (url.pathname === "/config/providers") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ providers: [{ id: "anthropic", name: "Anthropic", models: [] }] }));
        return;
      }
      if (url.pathname === "/session") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify([{ id: "ses_big", title: "Huge History", directory: "/repo", time: { created: 1, updated: 2 } }]));
        return;
      }
      if (url.pathname === "/session/ses_big/message") {
        // Deliberately ignore ?limit to exercise streaming tail fallback
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(bigJson);
        return;
      }
      if (url.pathname === "/event") {
        res.writeHead(200, { "Content-Type": "text/event-stream" });
        res.write(`data: ${JSON.stringify({ type: "server.connected", properties: {} })}\n\n`);
        activeSse.add(res);
        req.on("close", () => activeSse.delete(res));
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const addr = srv.address() as { port: number };
    try {
      const bridge = await createOpenCodeBridgeBackend({
        dataDir: dir,
        opencodeUrl: `http://127.0.0.1:${addr.port}`,
      });
      try {
        const sub = { clientId: "c-big", send() {} };
        const batch = await bridge.subscribeThread("ses_big", 0, sub);
        assert.ok(batch.events.length > 0, "Expected >8 MiB session to open cleanly with bounded events");
        assert.ok(
          batch.events.some((e) => typeof e.payload.text === "string" && e.payload.text.includes("entry-119-")),
          "Expected newest entries to be preserved",
        );
      } finally {
        await bridge.shutdown();
      }
    } finally {
      for (const r of activeSse) r.end();
      await new Promise<void>((r) => srv.close(() => r()));
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }

  // P1-17: 404 on permission reply -> PERMISSION_STALE cleanup & reconnect GET /permission reconciliation while turn running
  {
    const dir = makeTempDir("kiteon-opencode-p1-17-");
    let serverPermissions: Array<{ id: string; sessionID: string; permission: string }> = [];
    let return404ForPerm = false;
    const sseClients = new Set<http.ServerResponse>();
    const srv = http.createServer((req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      if (url.pathname === "/global/health") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ healthy: true }));
        return;
      }
      if (url.pathname === "/config/providers") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ providers: [{ id: "anthropic", name: "Anthropic", models: [] }] }));
        return;
      }
      if (url.pathname === "/session") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify([{ id: "ses_p", title: "Perm Sync", directory: "/repo", time: { created: 1, updated: 2 } }]));
        return;
      }
      if (url.pathname === "/session/ses_p/message") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify([]));
        return;
      }
      if (url.pathname === "/permission" && req.method === "GET") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(serverPermissions));
        return;
      }
      if (url.pathname === "/permission/perm_gone/reply" || url.pathname === "/session/ses_p/permissions/perm_gone") {
        if (return404ForPerm) {
          res.writeHead(404, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: "Permission not found" }));
          return;
        }
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end("true");
        return;
      }
      if (url.pathname === "/event") {
        res.writeHead(200, { "Content-Type": "text/event-stream" });
        sseClients.add(res);
        res.write(`data: ${JSON.stringify({ type: "server.connected", properties: {} })}\n\n`);
        req.on("close", () => sseClients.delete(res));
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const addr = srv.address() as { port: number };
    const emit = (ev: { type: string; properties: Record<string, unknown> }) => {
      const frame = `data: ${JSON.stringify(ev)}\n\n`;
      for (const r of sseClients) r.write(frame);
    };
    try {
      const bridge = await createOpenCodeBridgeBackend({
        dataDir: dir,
        opencodeUrl: `http://127.0.0.1:${addr.port}`,
        sseReconnectBaseMs: 30,
        reconnectResyncCooldownMs: 10,
      });
      const events: DaemonMessage[] = [];
      const sub = { clientId: "c-p17", send: (m: DaemonMessage) => events.push(m) };
      bridge.registerConnection(sub);
      try {
        await bridge.subscribeThread("ses_p", 0, sub);

        // 1. 404 on both v2 & v1 reply -> PERMISSION_STALE cleanup
        emit({ type: "session.status", properties: { sessionID: "ses_p", status: { type: "busy" } } });
        emit({ type: "permission.asked", properties: { sessionID: "ses_p", id: "perm_gone", permission: "bash" } });
        await waitFor(() =>
          events.some((m) => m.type === "event" && m.event.kind === "permission_request" && m.event.payload.requestId === "perm_gone"),
        );
        return404ForPerm = true;
        await assert.rejects(
          () => bridge.replyPermission("ses_p", "perm_gone", "selected", "allow_once", "c-p17"),
          { code: "PERMISSION_STALE" },
        );
        const postStaleBatch = await bridge.subscribeThread("ses_p", 0, sub);
        assert.equal(postStaleBatch.pendingPermissions.length, 0);
        assert.equal(postStaleBatch.thread.status, "running");

        // 2. Desktop resolves permission while SSE dropped & turn is STILL running -> reconnect GET /permission reconciles
        serverPermissions = [{ id: "perm_desktop_done", sessionID: "ses_p", permission: "edit" }];
        emit({ type: "permission.asked", properties: { sessionID: "ses_p", id: "perm_desktop_done", permission: "edit" } });
        await waitFor(() =>
          events.some((m) => m.type === "event" && m.event.kind === "permission_request" && m.event.payload.requestId === "perm_desktop_done"),
        );
        // Desktop answers while SSE disconnects
        serverPermissions = [];
        for (const r of Array.from(sseClients)) r.end();
        sseClients.clear();

        const deadline = Date.now() + 2_000;
        while (Date.now() < deadline) {
          if (
            events.some(
              (m) => m.type === "event" && m.event.kind === "permission_resolved" && m.event.payload.requestId === "perm_desktop_done",
            )
          ) {
            break;
          }
          await new Promise((r) => setTimeout(r, 25));
        }
        const reconciled = await bridge.subscribeThread("ses_p", 0, sub);
        assert.equal(reconciled.pendingPermissions.length, 0);
        assert.equal(reconciled.thread.status, "running");
      } finally {
        await bridge.shutdown();
      }
    } finally {
      for (const r of sseClients) r.end();
      await new Promise<void>((r) => srv.close(() => r()));
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }
});

test("OpenCodeBridgeBackend P2 Part B regressions: deletion broadcast, role buffering, prompt_async 405, URL/SSE errors, memory/dedup bounds, CRUD/config/switchEngine, hydration & shutdown abort", async () => {
  // 1. URL validation rejects ? / # and redacts passwords containing '@'
  assert.throws(() => validateOpenCodeServerUrl("http://127.0.0.1:4096?"), /query parameters or fragments/i);
  assert.throws(() => validateOpenCodeServerUrl("http://127.0.0.1:4096#frag"), /query parameters or fragments/i);
  assert.throws(
    () => validateOpenCodeServerUrl("http://alice:p@ss@word@:badport"),
    (err: unknown) => {
      const msg = err instanceof Error ? err.message : String(err);
      return msg.includes("[REDACTED]") && !msg.includes("p@ss") && !msg.includes("word");
    },
  );

  // 2. Typed HTTP error mapping (404, 401/403, 429, 5xx) + prompt_async 405 fallback + SSE 401/403 & 3x non-SSE 200 cap + abortAll on shutdown
  {
    let statusToReturn = 404;
    let promptAsyncHits = 0;
    let messageFallbackHits = 0;
    let sseMode: "401" | "non-sse" = "401";
    let sseAttempts = 0;
    let hangTimer: NodeJS.Timeout | undefined;
    const srv = http.createServer((req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      if (url.pathname === "/session/ses_x/prompt_async") {
        promptAsyncHits += 1;
        res.writeHead(405, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Method Not Allowed" }));
        return;
      }
      if (url.pathname === "/session/ses_x/message" && req.method === "POST") {
        messageFallbackHits += 1;
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end("{}");
        return;
      }
      if (url.pathname === "/session/missing_s") {
        res.writeHead(statusToReturn, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "status error" }));
        return;
      }
      if (url.pathname === "/hang") {
        hangTimer = setTimeout(() => {
          res.writeHead(200);
          res.end("{}");
        }, 10_000);
        return;
      }
      if (url.pathname === "/event") {
        sseAttempts += 1;
        if (sseMode === "401") {
          res.writeHead(401, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: "Unauthorized" }));
        } else {
          res.writeHead(200, { "Content-Type": "text/html" });
          res.end("<html>not sse</html>");
        }
        return;
      }
      res.writeHead(statusToReturn, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "err" }));
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as { port: number }).port;
    try {
      const client = new OpenCodeHttpClient({
        baseUrl: `http://127.0.0.1:${port}`,
        sseReconnectBaseMs: 10,
      });

      // prompt_async 405 -> falls back to POST /message
      await client.sendPromptAsync("ses_x", { parts: [{ type: "text", text: "hi" }] });
      assert.equal(promptAsyncHits, 1);
      assert.equal(messageFallbackHits, 1);

      // Typed HTTP error codes
      statusToReturn = 404;
      await assert.rejects(() => client.requestJson("GET", "/session/missing_s"), { code: "THREAD_NOT_FOUND" });
      await assert.rejects(() => client.requestJson("GET", "/other"), { code: "NOT_FOUND" });
      statusToReturn = 403;
      await assert.rejects(() => client.requestJson("GET", "/other"), { code: "UNAUTHORIZED" });
      statusToReturn = 429;
      await assert.rejects(() => client.requestJson("GET", "/other"), { code: "RATE_LIMITED" });
      statusToReturn = 503;
      await assert.rejects(() => client.requestJson("GET", "/other"), { code: "BACKEND_UNAVAILABLE" });

      // SSE stops on 401 and wires onDisconnected + onError
      const sse401Reasons: string[] = [];
      const sse401Errors: Error[] = [];
      const h1 = client.connectEventStream({
        onEvent: () => {},
        onDisconnected: (r) => sse401Reasons.push(r),
        onError: (e) => sse401Errors.push(e),
      });
      await waitFor(() => sse401Errors.length === 1);
      await new Promise((r) => setTimeout(r, 40));
      assert.equal(sseAttempts, 1, "Terminal 401 must stop SSE retries immediately");
      assert.equal(sse401Reasons.length, 1);
      h1.stop();

      // SSE stops after 3 consecutive non-SSE 200 responses
      sseMode = "non-sse";
      sseAttempts = 0;
      const nonSseErrors: Error[] = [];
      const h2 = client.connectEventStream({
        onEvent: () => {},
        onError: (e) => nonSseErrors.push(e),
      });
      await waitFor(() => nonSseErrors.length === 1);
      await new Promise((r) => setTimeout(r, 60));
      assert.equal(sseAttempts, 3, "Must stop retrying after 3 consecutive non-SSE 200 responses");
      h2.stop();

      // abortAll() aborts in-flight HTTP requests immediately
      const pendingHang = client.requestJson("GET", "/hang");
      await new Promise((r) => setTimeout(r, 15));
      client.abortAll();
      await assert.rejects(() => pendingHang, { code: "BRIDGE_SHUTTING_DOWN" });
    } finally {
      if (hangTimer) clearTimeout(hangTimer);
      await new Promise<void>((r) => srv.close(() => r()));
    }
  }

  // 3. Full bridge behaviors: deletion broadcast on listThreads, role buffering, same-length SHA-256 tool diff dedup,
  //    deleteThread 404 idempotency, setConfigOption INVALID_CONFIG_OPTION, switchEngine model validation,
  //    reconnect usage_update suppression + concurrency<=4, hydration error/cap high-priority preservation,
  //    16 MiB retained byte cap & 8000 dedup cap & dynamic getThreadHistory overhead, shutdown threads.clear()
  {
    const dir = makeTempDir("kiteon-opencode-p2-partb-");
    let sessionsList: Array<Record<string, unknown>> = [
      { id: "ses_main", title: "Main", directory: "/repo", time: { created: 1, updated: 2 } },
      { id: "ses_gone", title: "Gone", directory: "/repo", time: { created: 1, updated: 2 } },
      { id: "ses_h1", title: "H1", directory: "/repo", time: { created: 1, updated: 2 } },
      { id: "ses_h2", title: "H2", directory: "/repo", time: { created: 1, updated: 2 } },
      { id: "ses_h3", title: "H3", directory: "/repo", time: { created: 1, updated: 2 } },
      { id: "ses_h4", title: "H4", directory: "/repo", time: { created: 1, updated: 2 } },
      { id: "ses_h5", title: "H5", directory: "/repo", time: { created: 1, updated: 2 } },
      { id: "ses_h6", title: "H6", directory: "/repo", time: { created: 1, updated: 2 } },
    ];
    let inFlightMsgFetches = 0;
    let maxConcurrentMsgFetches = 0;
    let failHydrateId: string | null = null;
    let releaseFailHydrate: (() => void) | undefined;
    const sseClients = new Set<http.ServerResponse>();

    const srv = http.createServer(async (req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      if (url.pathname === "/global/health") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ healthy: true }));
        return;
      }
      if (url.pathname === "/config/providers") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(
          JSON.stringify({
            providers: [
              { id: "anthropic", name: "Anthropic", models: { "claude-sonnet-4": { id: "claude-sonnet-4", name: "Claude Sonnet 4", limit: { context: 200000 } } } },
              { id: "openai", name: "OpenAI", models: { "gpt-5": { id: "gpt-5", name: "GPT-5", limit: { context: 128000 } } } },
            ],
            default: { anthropic: "claude-sonnet-4", openai: "gpt-5" },
          }),
        );
        return;
      }
      if (url.pathname === "/session" && req.method === "GET") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify(sessionsList));
        return;
      }
      if (url.pathname === "/session/ses_404" && req.method === "DELETE") {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Already deleted" }));
        return;
      }
      const msgMatch = /^\/session\/([^/]+)\/message$/.exec(url.pathname);
      if (msgMatch && req.method === "GET") {
        const sid = decodeURIComponent(msgMatch[1]!);
        inFlightMsgFetches += 1;
        maxConcurrentMsgFetches = Math.max(maxConcurrentMsgFetches, inFlightMsgFetches);
        try {
          if (sid === failHydrateId) {
            await new Promise<void>((resolve) => {
              releaseFailHydrate = resolve;
            });
            res.writeHead(500, { "Content-Type": "application/json" });
            res.end(JSON.stringify({ error: "Hydration failed" }));
            return;
          }
          await new Promise((r) => setTimeout(r, 15));
          res.writeHead(200, { "Content-Type": "application/json" });
          if (sid === "ses_main") {
            res.end(
              JSON.stringify([
                {
                  info: { id: "m1", sessionID: sid, role: "assistant", time: { created: 10, completed: 11 }, tokens: { input: 100 } },
                  parts: [{ id: "p1", type: "text", text: "hi 1" }],
                },
                {
                  info: { id: "m2", sessionID: sid, role: "assistant", time: { created: 12, completed: 13 }, tokens: { input: 200 } },
                  parts: [{ id: "p2", type: "text", text: "hi 2" }],
                },
                {
                  info: { id: "m3", sessionID: sid, role: "assistant", time: { created: 14, completed: 15 }, tokens: { input: 300 } },
                  parts: [{ id: "p3", type: "text", text: "hi 3" }],
                },
              ]),
            );
          } else {
            res.end("[]");
          }
        } finally {
          inFlightMsgFetches -= 1;
        }
        return;
      }
      if (url.pathname === "/event") {
        res.writeHead(200, { "Content-Type": "text/event-stream" });
        res.write(`data: ${JSON.stringify({ type: "server.connected", properties: {} })}\n\n`);
        sseClients.add(res);
        req.on("close", () => sseClients.delete(res));
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as { port: number }).port;
    const emit = (ev: { type: string; properties: Record<string, unknown> }) => {
      const frame = `data: ${JSON.stringify(ev)}\n\n`;
      for (const c of sseClients) c.write(frame);
    };

    try {
      const bridge = await createOpenCodeBridgeBackend({
        dataDir: dir,
        opencodeUrl: `http://127.0.0.1:${port}`,
        sseReconnectBaseMs: 15,
        reconnectResyncCooldownMs: 5,
      });
      const broadcasts: DaemonMessage[] = [];
      const subEvents: DaemonMessage[] = [];
      const connSub = { clientId: "c-conn", send: (m: DaemonMessage) => broadcasts.push(m) };
      const mainSub = { clientId: "c-main", send: (m: DaemonMessage) => subEvents.push(m) };
      bridge.registerConnection(connSub);
      try {
        // a) listThreads() broadcasts thread_deleted when upstream removes ses_gone
        sessionsList = sessionsList.filter((s) => s.id !== "ses_gone");
        await bridge.listThreads();
        assert.ok(
          broadcasts.some((m) => m.type === "thread_deleted" && m.threadId === "ses_gone"),
          "listThreads refreshSessions must broadcast thread_deleted for removed sessions",
        );

        // b) deleteThread 404 is idempotent
        assert.deepEqual(await bridge.deleteThread("ses_404"), { deleted: true, threadId: "ses_404" });

        // c) setConfigOption rejects unknown configId with INVALID_CONFIG_OPTION
        await assert.rejects(
          () => bridge.setConfigOption("ses_main", "unknown_key", "val"),
          { code: "INVALID_CONFIG_OPTION" },
        );

        // d) switchEngine validates modelId & falls back cleanly on whitespace
        await assert.rejects(
          () => bridge.switchEngine("ses_main", "openai", { modelId: "nonexistent-model" }),
          { code: "INVALID_MODEL" },
        );
        const switchedWhitespace = await bridge.switchEngine("ses_main", "openai", { modelId: "   " });
        assert.equal(switchedWhitespace.config.currentModelId, "openai/gpt-5");

        // e) Role buffering: message.part.delta + message.part.updated arriving before message.updated (user)
        await bridge.subscribeThread("ses_main", 0, mainSub);
        const beforeRoleBuf = subEvents.length;
        emit({
          type: "message.part.delta",
          properties: { sessionID: "ses_main", messageID: "msg_user_race", partID: "p_ur", field: "text", delta: "User echo" },
        });
        emit({
          type: "message.part.updated",
          properties: { part: { id: "p_ur", sessionID: "ses_main", messageID: "msg_user_race", type: "text", text: "User echo" } },
        });
        emit({
          type: "message.updated",
          properties: { info: { id: "msg_user_race", sessionID: "ses_main", role: "user" } },
        });
        await waitFor(() =>
          subEvents.slice(beforeRoleBuf).some((m) => m.type === "event" && m.event.kind === "user_message"),
        );
        assert.equal(
          subEvents.slice(beforeRoleBuf).some((m) => m.type === "event" && m.event.kind === "message_chunk"),
          false,
          "Buffered user part must never emit assistant message_chunk",
        );

        // f) Same-length tool diffs are NOT dropped due to SHA-256 content/diff digest
        emit({
          type: "message.part.updated",
          properties: {
            role: "assistant",
            part: {
              id: "p_edit_hash",
              sessionID: "ses_main",
              messageID: "msg_a_hash",
              type: "tool",
              tool: "edit",
              callID: "call_same_len",
              state: {
                status: "completed",
                title: "Edit file",
                output: "abc",
                metadata: { filediff: { file: "a.ts", before: "111", after: "222" } },
              },
            },
          },
        });
        emit({
          type: "message.part.updated",
          properties: {
            role: "assistant",
            part: {
              id: "p_edit_hash",
              sessionID: "ses_main",
              messageID: "msg_a_hash",
              type: "tool",
              tool: "edit",
              callID: "call_same_len",
              state: {
                status: "completed",
                title: "Edit file",
                output: "xyz",
                metadata: { filediff: { file: "a.ts", before: "111", after: "333" } },
              },
            },
          },
        });
        await waitFor(
          () =>
            subEvents.filter(
              (m) => m.type === "event" && m.event.payload.toolCallId === "call_same_len",
            ).length === 2,
        );

        // g) Reconnect resync: concurrency <= 4 AND usage_update emitted at most once (when changed), not per-message
        for (const sid of ["ses_h1", "ses_h2", "ses_h3", "ses_h4", "ses_h5", "ses_h6"]) {
          await bridge.subscribeThread(sid, 0, { clientId: `c-${sid}`, send() {} });
        }
        maxConcurrentMsgFetches = 0;
        const sseCountBefore = sseClients.size;
        for (const c of Array.from(sseClients)) c.end();
        sseClients.clear();
        await waitFor(() => sseClients.size > 0 && sseCountBefore > 0);
        // Trigger a new usage value on reconnect by mutating nothing — verify maxConcurrentMsgFetches <= 4 and no spam
        await new Promise((r) => setTimeout(r, 80));
        assert.ok(maxConcurrentMsgFetches <= 4, `Expected <=4 concurrent resyncs, got ${maxConcurrentMsgFetches}`);
        const reconnectUsageCount = subEvents.filter(
          (m) => m.type === "event" && m.event.kind === "usage_update",
        ).length;
        assert.ok(reconnectUsageCount <= 1, `Expected <=1 usage_update after reconnect, got ${reconnectUsageCount}`);

        // h) Hydration error preserves high-priority permission.* events (even if >512 low-priority deltas arrived)
        sessionsList.push({ id: "ses_fail_hyd", title: "Fail Hyd", directory: "/repo", time: { created: 1, updated: 2 } });
        await bridge.listThreads();
        failHydrateId = "ses_fail_hyd";
        const failHydPromise = bridge.subscribeThread("ses_fail_hyd", 0, { clientId: "c-fh", send() {} });
        await waitFor(() => Boolean(releaseFailHydrate));
        for (let i = 0; i < 520; i += 1) {
          emit({
            type: "message.part.delta",
            properties: { sessionID: "ses_fail_hyd", messageID: "m_fh", partID: "p_fh", field: "text", delta: "x" },
          });
        }
        emit({
          type: "permission.asked",
          properties: { sessionID: "ses_fail_hyd", id: "perm_hp", permission: "bash" },
        });
        const threadsMap = (
          bridge as unknown as {
            threads: Map<string, { hydratingSseBuffer: Array<{ type: string }> }>;
          }
        ).threads;
        const permissionsMediator = (
          bridge as unknown as {
            permissions: { has(threadId: string, requestId: string): boolean };
          }
        ).permissions;
        await waitFor(() => threadsMap.get("ses_fail_hyd")?.hydratingSseBuffer.some((e) => e.type === "permission.asked"));
        releaseFailHydrate!();
        await assert.rejects(() => failHydPromise, { code: "BACKEND_UNAVAILABLE" });
        assert.equal(permissionsMediator.has("ses_fail_hyd", "perm_hp"), true);

        // i) 16 MiB per-thread retained byte cap & 8,000 dedup cap & shutdown clears threads
        const mainState = (
          bridge as unknown as {
            threads: Map<
              string,
              {
                timeline: {
                  events: readonly Array<{ seq: number }>[number][];
                  retainedBytes: number;
                };
                seenUserMessageIds: Set<string>;
              }
            >;
          }
        ).threads.get("ses_main")!;
        const huge = "B".repeat(1_850 * 1024);
        for (let i = 0; i < 12; i += 1) {
          emit({
            type: "message.updated",
            properties: { info: { id: `m_big_${i}`, sessionID: "ses_main", role: "user" } },
          });
          emit({
            type: "message.part.updated",
            properties: {
              role: "user",
              part: { id: `p_big_${i}`, sessionID: "ses_main", messageID: `m_big_${i}`, type: "text", text: huge },
            },
          });
        }
        await waitFor(() => mainState.seenUserMessageIds.has("m_big_11"));
        assert.ok(
          mainState.timeline.retainedBytes <= 16 * 1024 * 1024,
          `retainedBytes=${mainState.timeline.retainedBytes} must be <= 16 MiB`,
        );
        const histPage = bridge.getThreadHistory(
          "ses_main",
          String(mainState.timeline.events[mainState.timeline.events.length - 1]!.seq),
        );
        assert.ok(Buffer.byteLength(JSON.stringify(histPage), "utf8") <= 2 * 1024 * 1024);

        // j) 8,000 dedup cap on OpenCode's 6 dedup Maps/Sets (e.g. messageRoleById)
        for (let i = 0; i < 8_020; i += 1) {
          emit({
            type: "message.updated",
            properties: { info: { id: `m_cap_${i}`, sessionID: "ses_main", role: "user" } },
          });
        }
        const roleMap = (
          bridge as unknown as {
            threads: Map<string, { messageRoleById: Map<string, string> }>;
          }
        ).threads.get("ses_main")!.messageRoleById;
        await waitFor(() => roleMap.has("m_cap_8019"));
        assert.equal(roleMap.size, 8_000);
      } finally {
        await bridge.shutdown();
        assert.equal(
          (bridge as unknown as { threads: Map<string, unknown> }).threads.size,
          0,
          "shutdown() must clear threads map",
        );
      }
    } finally {
      for (const c of sseClients) c.end();
      await new Promise<void>((r) => srv.close(() => r()));
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }
});

test("OpenCode bridge exports KITEON_CONNECTOR_MANIFEST from BUILTIN_CONNECTOR_MANIFESTS.opencode with matching defaultUrl", () => {
  assert.strictEqual(KITEON_CONNECTOR_MANIFEST, BUILTIN_CONNECTOR_MANIFESTS.opencode);
  assert.ok(Object.isFrozen(KITEON_CONNECTOR_MANIFEST));
  assert.equal(KITEON_CONNECTOR_MANIFEST.defaultUrl, DEFAULT_OPENCODE_URL);
});
