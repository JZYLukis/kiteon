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
  createQwenBridgeBackend,
  DEFAULT_QWEN_SERVER_URL,
  KITEON_CONNECTOR_MANIFEST,
  QwenHttpClient,
  validateQwenServerUrl,
} from "../src/index.js";

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

interface FakeQwenEvent {
  id: number;
  v: number;
  type: string;
  data: Record<string, unknown>;
  originatorClientId?: string;
}

interface FakeQwenServer {
  baseUrl: string;
  emitSessionEvent(sessionId: string, type: string, data: Record<string, unknown>, originatorClientId?: string): number;
  dropSseClients(sessionId?: string): void;
  setCancelResult(result: boolean): void;
  setStalePermissionIds(ids: string[]): void;
  receivedPrompts: Array<{ sessionId: string; body: Record<string, unknown> }>;
  receivedPermissions: Array<{ sessionId: string; requestId: string; body: Record<string, unknown> }>;
  receivedLastEventIds: string[];
  cancelledSessions: string[];
  modelChanges: Array<{ sessionId: string; modelId: string }>;
  modeChanges: Array<{ sessionId: string; modeId: string }>;
  close(): Promise<void>;
}

async function startFakeQwenServer(options?: {
  token?: string;
  useSingularSessionList?: boolean;
}): Promise<FakeQwenServer> {
  const sseClientsBySession = new Map<string, Set<http.ServerResponse>>();
  const eventHistoryBySession = new Map<string, FakeQwenEvent[]>();
  let nextEventId = 10;

  const receivedPrompts: Array<{ sessionId: string; body: Record<string, unknown> }> = [];
  const receivedPermissions: Array<{ sessionId: string; requestId: string; body: Record<string, unknown> }> = [];
  const receivedLastEventIds: string[] = [];
  const cancelledSessions: string[] = [];
  const modelChanges: Array<{ sessionId: string; modelId: string }> = [];
  const modeChanges: Array<{ sessionId: string; modeId: string }> = [];
  let cancelResult = true;
  let stalePermissionIds = new Set<string>();

  const sessions = new Map<
    string,
    {
      id: string;
      displayName: string;
      cwd: string;
      status: string;
      model: string;
      mode: string;
      createdAt: number;
      updatedAt: number;
    }
  >();

  sessions.set("qwen_ses_1", {
    id: "qwen_ses_1",
    displayName: "Optimize CJK parser",
    cwd: "/workspace/qwen-demo",
    status: "idle",
    model: "qwen3-coder-plus",
    mode: "default",
    createdAt: 1764000000000,
    updatedAt: 1764000100000,
  });

  eventHistoryBySession.set("qwen_ses_1", [
    {
      id: 1,
      v: 1,
      type: "session_update",
      data: {
        sessionUpdate: "user_message_chunk",
        content: { type: "text", text: "检查 UTF-8 切片边界" },
      },
    },
    {
      id: 2,
      v: 1,
      type: "session_update",
      data: {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "已定位到多字节字符截断问题。" },
      },
    },
    {
      id: 3,
      v: 1,
      type: "turn_complete",
      data: { stopReason: "end_turn" },
    },
  ]);

  const expectedAuth = options?.token ? `Bearer ${options.token}` : undefined;

  function writeSseFrame(res: http.ServerResponse, ev: FakeQwenEvent): void {
    res.write(`id: ${ev.id}\nevent: ${ev.type}\ndata: ${JSON.stringify(ev)}\n\n`);
  }

  function emitSessionEvent(
    sessionId: string,
    type: string,
    data: Record<string, unknown>,
    originatorClientId?: string,
  ): number {
    const id = nextEventId++;
    const ev: FakeQwenEvent = {
      id,
      v: 1,
      type,
      data,
      ...(originatorClientId ? { originatorClientId } : {}),
    };
    const hist = eventHistoryBySession.get(sessionId) ?? [];
    hist.push(ev);
    eventHistoryBySession.set(sessionId, hist);
    const clients = sseClientsBySession.get(sessionId);
    if (clients) {
      for (const res of clients) {
        writeSseFrame(res, ev);
      }
    }
    return id;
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

    if (method === "GET" && pathname === "/health") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          ok: true,
          version: "0.4.2",
          workspace: "/workspace/qwen-demo",
          defaultModel: "qwen3-coder-plus",
          models: [
            { id: "qwen3-coder-plus", name: "Qwen3 Coder Plus" },
            { id: "qwen3-coder-flash", name: "Qwen3 Coder Flash" },
          ],
        }),
      );
      return;
    }

    if (method === "GET" && pathname === "/sessions") {
      if (options?.useSingularSessionList) {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Not found" }));
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ sessions: Array.from(sessions.values()) }));
      return;
    }

    if (method === "GET" && pathname === "/session") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify(Array.from(sessions.values())));
      return;
    }

    if (method === "POST" && pathname === "/session") {
      const body = await readBody(req);
      const id = `qwen_ses_${sessions.size + 1}`;
      const now = Date.now();
      const created = {
        id,
        displayName: typeof body.displayName === "string" ? body.displayName : "New Qwen Session",
        cwd: typeof body.cwd === "string" ? body.cwd : "/workspace/qwen-demo",
        status: "idle",
        model: "qwen3-coder-plus",
        mode: "default",
        createdAt: now,
        updatedAt: now,
      };
      sessions.set(id, created);
      eventHistoryBySession.set(id, []);
      res.writeHead(201, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ session: created }));
      return;
    }

    const eventsMatch = /^\/session\/([^/]+)\/events$/.exec(pathname);
    if (method === "GET" && eventsMatch) {
      const sessionId = decodeURIComponent(eventsMatch[1]!);
      if (!sessions.has(sessionId)) {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Session not found" }));
        return;
      }
      res.writeHead(200, {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        Connection: "keep-alive",
      });
      res.write(": connected\n\n");
      let set = sseClientsBySession.get(sessionId);
      if (!set) {
        set = new Set();
        sseClientsBySession.set(sessionId, set);
      }
      set.add(res);

      const lastIdHeader = req.headers["last-event-id"];
      const lastIdStr = Array.isArray(lastIdHeader) ? lastIdHeader[0] : lastIdHeader;
      if (lastIdStr) {
        receivedLastEventIds.push(lastIdStr);
        const afterNum = Number(lastIdStr);
        const hist = eventHistoryBySession.get(sessionId) ?? [];
        for (const ev of hist) {
          if (Number.isFinite(afterNum) && ev.id >= afterNum) {
            // Deliberately re-send boundary id >= afterNum to test client deduplication
            writeSseFrame(res, ev);
          }
        }
      }

      req.on("close", () => {
        set?.delete(res);
      });
      return;
    }

    const loadMatch = /^\/session\/([^/]+)\/load$/.exec(pathname);
    if (method === "POST" && loadMatch) {
      const sessionId = decodeURIComponent(loadMatch[1]!);
      const hist = eventHistoryBySession.get(sessionId) ?? [];
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ sessionId, events: hist }));
      return;
    }

    const metaMatch = /^\/session\/([^/]+)\/metadata$/.exec(pathname);
    if (method === "PATCH" && metaMatch) {
      const sessionId = decodeURIComponent(metaMatch[1]!);
      const body = await readBody(req);
      const existing = sessions.get(sessionId);
      if (!existing) {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Session not found" }));
        return;
      }
      if (typeof body.displayName === "string") existing.displayName = body.displayName;
      existing.updatedAt = Date.now();
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify(existing));
      return;
    }

    const promptMatch = /^\/session\/([^/]+)\/prompt$/.exec(pathname);
    if (method === "POST" && promptMatch) {
      const sessionId = decodeURIComponent(promptMatch[1]!);
      const body = await readBody(req);
      receivedPrompts.push({ sessionId, body });
      const hist = eventHistoryBySession.get(sessionId) ?? [];
      const lastEventId = hist.length > 0 ? hist[hist.length - 1]!.id : 0;
      res.writeHead(202, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ promptId: `pmt_${Date.now()}`, lastEventId }));
      return;
    }

    const cancelMatch = /^\/session\/([^/]+)\/cancel$/.exec(pathname);
    if (method === "POST" && cancelMatch) {
      const sessionId = decodeURIComponent(cancelMatch[1]!);
      cancelledSessions.push(sessionId);
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ cancelled: cancelResult }));
      return;
    }

    const permMatch = /^\/session\/([^/]+)\/permission\/([^/]+)$/.exec(pathname);
    if (method === "POST" && permMatch) {
      const sessionId = decodeURIComponent(permMatch[1]!);
      const requestId = decodeURIComponent(permMatch[2]!);
      const body = await readBody(req);
      if (stalePermissionIds.has(requestId)) {
        res.writeHead(409, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Permission already resolved by another client" }));
        return;
      }
      receivedPermissions.push({ sessionId, requestId, body });
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ ok: true }));
      return;
    }

    const modelMatch = /^\/session\/([^/]+)\/model$/.exec(pathname);
    if (method === "POST" && modelMatch) {
      const sessionId = decodeURIComponent(modelMatch[1]!);
      const body = await readBody(req);
      const modelId = String(body.modelId ?? body.model ?? "");
      modelChanges.push({ sessionId, modelId });
      const s = sessions.get(sessionId);
      if (s && modelId) s.model = modelId;
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ ok: true, modelId }));
      return;
    }

    const modeMatch = /^\/session\/([^/]+)\/mode$/.exec(pathname);
    if (method === "POST" && modeMatch) {
      const sessionId = decodeURIComponent(modeMatch[1]!);
      const body = await readBody(req);
      const modeId = String(body.modeId ?? body.mode ?? "");
      modeChanges.push({ sessionId, modeId });
      const s = sessions.get(sessionId);
      if (s && modeId) s.mode = modeId;
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ ok: true, modeId }));
      return;
    }

    const singleMatch = /^\/session\/([^/]+)$/.exec(pathname);
    if (method === "DELETE" && singleMatch) {
      const sessionId = decodeURIComponent(singleMatch[1]!);
      sessions.delete(sessionId);
      eventHistoryBySession.delete(sessionId);
      res.writeHead(204);
      res.end();
      return;
    }

    res.writeHead(404, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ error: `Unhandled ${method} ${pathname}` }));
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const addr = server.address();
  assert.ok(addr && typeof addr === "object");

  return {
    baseUrl: `http://127.0.0.1:${addr.port}`,
    emitSessionEvent,
    dropSseClients(sessionId?: string) {
      if (sessionId) {
        const set = sseClientsBySession.get(sessionId);
        if (set) {
          for (const res of Array.from(set)) res.end();
          set.clear();
        }
        return;
      }
      for (const set of sseClientsBySession.values()) {
        for (const res of Array.from(set)) res.end();
        set.clear();
      }
    },
    setCancelResult(result: boolean) {
      cancelResult = result;
    },
    setStalePermissionIds(ids: string[]) {
      stalePermissionIds = new Set(ids);
    },
    receivedPrompts,
    receivedPermissions,
    receivedLastEventIds,
    cancelledSessions,
    modelChanges,
    modeChanges,
    async close() {
      for (const set of sseClientsBySession.values()) {
        for (const res of set) res.end();
        set.clear();
      }
      await new Promise<void>((resolve) => server.close(() => resolve()));
    },
  };
}

async function waitFor<T>(fn: () => T | undefined | false, timeoutMs = 4000): Promise<T> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const val = fn();
    if (val) return val;
    await new Promise((r) => setTimeout(r, 20));
  }
  throw new Error("Timed out waiting for condition");
}

test("Qwen URL & token security validation enforces loopback/TLS, rejects redirects and credential leaks", async () => {
  assert.equal(validateQwenServerUrl("http://127.0.0.1:4170/"), "http://127.0.0.1:4170");
  assert.equal(validateQwenServerUrl("http://localhost:4170"), "http://localhost:4170");
  assert.equal(validateQwenServerUrl("http://[::1]:4170"), "http://[::1]:4170");
  assert.equal(validateQwenServerUrl("http://[::ffff:127.0.0.1]:4170"), "http://[::ffff:7f00:1]:4170");
  assert.throws(
    () => validateQwenServerUrl("http://[::ffff:192.168.1.10]:4170"),
    /Refusing insecure non-loopback/,
  );
  assert.equal(validateQwenServerUrl("https://qwen.example.internal:8443"), "https://qwen.example.internal:8443");

  // Non-loopback plaintext rejected by default (including 127.evil.com spoofing)
  assert.throws(() => validateQwenServerUrl("http://192.168.1.20:4170"), /Refusing insecure non-loopback/);
  assert.throws(() => validateQwenServerUrl("http://127.evil.com:4170"), /Refusing insecure non-loopback/);
  assert.equal(
    validateQwenServerUrl("http://192.168.1.20:4170", { allowInsecureRemote: true }),
    "http://192.168.1.20:4170",
  );

  // Embedded credentials, query, fragment, non-HTTP schemes rejected
  assert.throws(() => validateQwenServerUrl("http://user:secret@127.0.0.1:4170"), /must not embed credentials/);
  assert.throws(() => validateQwenServerUrl("http://127.0.0.1:4170?token=abc"), /query parameters or fragments/);
  assert.throws(() => validateQwenServerUrl("http://127.0.0.1:4170#frag"), /query parameters or fragments/);
  assert.throws(() => validateQwenServerUrl("ws://127.0.0.1:4170"), /must use http:\/\/ or https:\/\//);

  // Malformed URL with embedded credentials redacts secret in error
  assert.throws(
    () => validateQwenServerUrl("http://user:super_secret_pw@bad host:4170"),
    (err: unknown) =>
      err instanceof Error &&
      err.message.includes("[REDACTED]") &&
      !err.message.includes("super_secret_pw"),
  );

  // Control characters in Bearer token rejected
  assert.throws(
    () => new QwenHttpClient({ baseUrl: "http://127.0.0.1:4170", token: "tok\r\nX-Injected: 1" }),
    /control characters/,
  );

  // HTTP 3xx redirect refused to prevent SSRF / Bearer token leakage
  const fake = await startFakeQwenServer();
  try {
    const client = new QwenHttpClient({ baseUrl: fake.baseUrl });
    await assert.rejects(() => client.requestJson("GET", "/redirect-trap"), /Unexpected HTTP redirect \(302\)/);
  } finally {
    await fake.close();
  }
});

test("QwenBridgeBackend end-to-end over kiteon-e2ee-v1: auth, load, streaming ACP updates, diff, Last-Event-ID replay, permissions, cancel & CRUD", async () => {
  const fake = await startFakeQwenServer({ token: "qwen-secret-token-42" });
  const dataDir = makeTempDir("kiteon-qwen-bridge-");

  try {
    // Reject wrong Bearer token before mounting
    await assert.rejects(
      () =>
        createQwenBridgeBackend({
          dataDir,
          qwenUrl: fake.baseUrl,
          qwenToken: "wrong-token",
        }),
      /Unauthorized/,
    );

    const idHost = new DaemonIdentityHost(dataDir, "Qwen Test Host");
    const backend = await createQwenBridgeBackend({
      dataDir,
      daemonName: "Qwen Test Host",
      identityHost: idHost,
      qwenUrl: fake.baseUrl,
      qwenToken: "qwen-secret-token-42",
    });
    const wsServer = new KiteonWsServer(backend, { host: "127.0.0.1", port: 0 });
    const addr = await wsServer.start();

    const pairing = backend.issuePairingToken(60_000);
    const client = new KiteonNodeClient({
      url: `ws://127.0.0.1:${addr.port}${addr.wsPath}`,
      clientId: "qwen_mobile_1",
      clientIdentity: generateIdentityKeyPair(),
      pinnedDaemonIdentityPub: idHost.identityStore.identityPublicKeyBase64Url,
      pairingToken: pairing.token,
    });
    const received: DaemonMessage[] = [];
    client.on("message", (msg: DaemonMessage) => received.push(msg));

    async function rpcOk<T>(msg: Parameters<KiteonNodeClient["request"]>[0]): Promise<T> {
      const resp = await client.request(msg);
      if (!resp.ok) throw new Error(`${resp.error?.code}: ${resp.error?.message}`);
      return resp.result as T;
    }

    try {
      await client.connect();

      // 1. Capabilities contract validation (strict parser parity)
      const capsRes = await rpcOk<{ capabilities: BackendCapabilitiesSnapshot }>({ type: "get_capabilities" });
      const caps = parseBackendCapabilitiesSnapshot(capsRes.capabilities);
      assert.equal(caps.backendId, "qwen");
      assert.equal(caps.continuityMode, "live_desktop");
      assert.equal(caps.capabilities.liveDesktopContinuity.level, "native");
      assert.equal(caps.capabilities.structuredDiff.level, "native");
      assert.equal(caps.capabilities.permissionApproval.level, "native");
      assert.equal(caps.capabilities.imageAttachments.level, "native");
      assert.equal(caps.capabilities.workspaceHierarchy.level, "unsupported");

      // 2. Engines & threads
      const engRes = await rpcOk<{
        engines: Array<{ id: string; models?: Array<{ value: string }> }>;
        defaultEngineId: string;
      }>({ type: "list_engines" });
      assert.equal(engRes.defaultEngineId, "qwen");
      assert.equal(engRes.engines[0]?.models?.length, 2);

      const threadsRes = await rpcOk<{ threads: ThreadSummary[] }>({ type: "list_threads" });
      assert.equal(threadsRes.threads.length, 1);
      assert.equal(threadsRes.threads[0]?.threadId, "qwen_ses_1");
      assert.equal(threadsRes.threads[0]?.title, "Optimize CJK parser");

      // 3. Subscribe triggers POST /session/:id/load + SSE open and hydrates history
      const nextSyncBatch = (): Promise<ThreadSyncBatchMessage> =>
        new Promise<ThreadSyncBatchMessage>((resolve) => {
          const onMsg = (m: DaemonMessage) => {
            if (m.type === "sync_batch" && m.threadId === "qwen_ses_1") {
              client.off("message", onMsg);
              resolve(m);
            }
          };
          client.on("message", onMsg);
        });

      const firstBatchPromise = nextSyncBatch();
      await rpcOk({ type: "subscribe_thread", threadId: "qwen_ses_1", afterSeq: 0 });
      const sync = await firstBatchPromise;
      assert.equal(sync.events.length, 3);
      assert.equal(sync.events[0]?.kind, "user_message");
      assert.equal(sync.events[1]?.kind, "message_chunk");
      assert.equal(sync.events[2]?.kind, "turn_completed");

      // 4. Send prompt with text + ACP image block
      const sendRes = await rpcOk<{ accepted: boolean }>({
        type: "send_prompt",
        threadId: "qwen_ses_1",
        text: "重构 parser 并附上 diff",
        attachments: [{ mimeType: "image/png", data: "iVBORw0KGgo=", fileName: "bug.png" }],
      });
      assert.equal(sendRes.accepted, true);
      assert.equal(fake.receivedPrompts.length, 1);
      const promptBlocks = fake.receivedPrompts[0]!.body.prompt as Array<Record<string, unknown>>;
      assert.equal(promptBlocks.length, 2);
      assert.equal(promptBlocks[0]?.type, "text");
      assert.equal(promptBlocks[1]?.type, "image");
      assert.equal(promptBlocks[1]?.mimeType, "image/png");

      // 5. Stream ACP thought, tool_call with DiffContent, commands, usage, and message_chunk
      fake.emitSessionEvent("qwen_ses_1", "session_update", {
        sessionUpdate: "agent_thought_chunk",
        content: { type: "text", text: "分析 UTF-8 字节计数逻辑..." },
      });
      fake.emitSessionEvent("qwen_ses_1", "session_update", {
        sessionUpdate: "tool_call",
        toolCallId: "tc_1",
        title: "Edit src/parser.ts",
        kind: "edit",
        status: "completed",
        locations: [{ path: "C:\\repo\\src\\parser.ts" }],
        content: [
          { type: "content", content: { type: "text", text: "Updated 1 line cleanly" } },
          {
            type: "diff",
            path: "src/parser.ts",
            oldText: "const n = chunk.length;",
            newText: "const n = Buffer.byteLength(chunk, 'utf8');",
          },
        ],
      });
      fake.emitSessionEvent("qwen_ses_1", "session_update", {
        sessionUpdate: "available_commands_update",
        availableCommands: [{ name: "compact", description: "Compact context" }],
      });
      fake.emitSessionEvent("qwen_ses_1", "session_update", {
        sessionUpdate: "usage_update",
        used: 4096,
        size: 131072,
      });
      fake.emitSessionEvent("qwen_ses_1", "session_update", {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "已完成 UTF-8 字节统计修复。" },
      });

      await waitFor(() =>
        received.some(
          (m) =>
            m.type === "event" &&
            m.event.kind === "message_chunk" &&
            String(m.event.payload.text ?? "").includes("UTF-8 字节统计修复"),
        ),
      );
      const toolEv = received.find((m) => m.type === "event" && m.event.kind === "tool_call");
      assert.ok(toolEv && toolEv.type === "event");
      const diffs = toolEv.event.payload.diffs as Array<{ path: string; newText: string }>;
      assert.equal(diffs.length, 1);
      assert.equal(diffs[0]?.path, "src/parser.ts");
      assert.deepEqual(toolEv.event.payload.locations, ["C:/repo/src/parser.ts"]);
      assert.equal(toolEv.event.payload.rawOutput, "Updated 1 line cleanly");

      // 5b. Qwen bridge lifts ACP `_meta.kiteon` subagent & synthesizes PascalCase invoke_subagent
      fake.emitSessionEvent("qwen_ses_1", "session_update", {
        sessionUpdate: "tool_call",
        toolCallId: "tc_qwen_sub_meta",
        title: "Explore: Audit routes",
        kind: "other",
        status: "in_progress",
        content: [{ type: "content", content: { type: "text", text: "[Explore: Audit routes] running" } }],
        _meta: {
          kiteon: {
            toolName: "Agent",
            subagent: { agentType: "Explore", description: "Audit routes", status: "in_progress" },
          },
        },
      });
      fake.emitSessionEvent("qwen_ses_1", "session_update", {
        sessionUpdate: "tool_call",
        toolCallId: "tc_qwen_sub_inv",
        name: "invoke_subagent",
        title: "invoke_subagent",
        kind: "other",
        status: "completed",
        rawInput: { TypeName: "research", Role: "API Auditor", Prompt: "List endpoints" },
        rawOutput: { Output: "3 endpoints." },
      });
      await waitFor(() =>
        received.some((m) => m.type === "event" && m.event.payload.toolCallId === "tc_qwen_sub_inv"),
      );
      const qwenMetaSub = received.find(
        (m) => m.type === "event" && m.event.payload.toolCallId === "tc_qwen_sub_meta",
      );
      assert.ok(qwenMetaSub && qwenMetaSub.type === "event");
      assert.equal(qwenMetaSub.event.payload.name, "Agent");
      assert.equal(qwenMetaSub.event.payload.kind, "subagent");
      assert.equal(qwenMetaSub.event.payload.rawOutput, undefined);
      const qwenInvSub = received.find(
        (m) => m.type === "event" && m.event.payload.toolCallId === "tc_qwen_sub_inv",
      );
      assert.ok(qwenInvSub && qwenInvSub.type === "event");
      assert.equal(qwenInvSub.event.payload.kind, "subagent");
      assert.equal((qwenInvSub.event.payload.subagent as Record<string, unknown>)?.agentType, "research");
      assert.equal((qwenInvSub.event.payload.subagent as Record<string, unknown>)?.description, "API Auditor");

      const cmdEv = received.find((m) => m.type === "event" && m.event.kind === "commands_update");
      assert.ok(cmdEv && cmdEv.type === "event");
      assert.deepEqual(cmdEv.event.payload.commands, [{ name: "compact", description: "Compact context" }]);

      // 6. Drop SSE connection and verify Last-Event-ID reconnect replays missed events WITHOUT duplicates
      const countBeforeDrop = received.filter((m) => m.type === "event").length;
      fake.dropSseClients("qwen_ses_1");
      fake.emitSessionEvent("qwen_ses_1", "session_update", {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "断线重连后补发的一条消息" },
      });
      await waitFor(() =>
        received.some(
          (m) =>
            m.type === "event" &&
            m.event.kind === "message_chunk" &&
            String(m.event.payload.text ?? "").includes("断线重连后补发"),
        ),
      );
      assert.ok(fake.receivedLastEventIds.length >= 1, "Expected Last-Event-ID header on SSE reconnect");
      const afterReconnectEvents = received.filter((m) => m.type === "event");
      assert.equal(afterReconnectEvents.length, countBeforeDrop + 1, "Duplicate boundary event must be deduplicated");

      // 7. Bidirectional permission approval + INVALID_OPTION + stale 409 fail-closed
      fake.emitSessionEvent("qwen_ses_1", "permission_request", {
        requestId: "perm_1",
        toolCall: { title: "Run npm test", kind: "execute" },
        options: [
          { optionId: "allow_once", name: "Allow once", kind: "allow_once" },
          { optionId: "reject_once", name: "Reject", kind: "reject_once" },
        ],
      });
      await waitFor(() =>
        received.some(
          (m) => m.type === "event" && m.event.kind === "permission_request" && m.event.payload.requestId === "perm_1",
        ),
      );
      await assert.rejects(
        () =>
          rpcOk({
            type: "reply_permission",
            threadId: "qwen_ses_1",
            requestId: "perm_1",
            outcome: "selected",
            optionId: "bogus_option",
          }),
        /Unknown permission optionId/,
      );
      await rpcOk({
        type: "reply_permission",
        threadId: "qwen_ses_1",
        requestId: "perm_1",
        outcome: "selected",
        optionId: "allow_once",
      });
      assert.equal(fake.receivedPermissions.length, 1);
      assert.deepEqual(fake.receivedPermissions[0]!.body, {
        outcome: { outcome: "selected", optionId: "allow_once" },
      });

      // Stale permission (409 from server after another client already answered)
      fake.setStalePermissionIds(["perm_stale"]);
      fake.emitSessionEvent("qwen_ses_1", "permission_request", {
        requestId: "perm_stale",
        toolCall: { title: "Edit package.json", kind: "edit" },
      });
      await waitFor(() =>
        received.some(
          (m) =>
            m.type === "event" &&
            m.event.kind === "permission_request" &&
            m.event.payload.requestId === "perm_stale",
        ),
      );
      await assert.rejects(
        () =>
          rpcOk({
            type: "reply_permission",
            threadId: "qwen_ses_1",
            requestId: "perm_stale",
            outcome: "selected",
            optionId: "allow_once",
          }),
        /PERMISSION_STALE/,
      );
      const staleResyncPromise = nextSyncBatch();
      await rpcOk({ type: "subscribe_thread", threadId: "qwen_ses_1", afterSeq: 0 });
      const resyncAfterStale = await staleResyncPromise;
      assert.equal(resyncAfterStale.pendingPermissions.length, 0);
      assert.equal(resyncAfterStale.thread.status, "running");

      // 8. Cancel turn (fail-closed when false, transitions to idle when true)
      fake.setCancelResult(false);
      const cancelFalse = await rpcOk<{ cancelled: boolean }>({ type: "cancel_turn", threadId: "qwen_ses_1" });
      assert.equal(cancelFalse.cancelled, false);
      fake.setCancelResult(true);
      const cancelTrue = await rpcOk<{ cancelled: boolean }>({ type: "cancel_turn", threadId: "qwen_ses_1" });
      assert.equal(cancelTrue.cancelled, true);

      // 9. Mode & Model switching + cross-engine rejection
      const modeCfg = await rpcOk<{ config: { currentModeId?: string } }>({
        type: "set_mode",
        threadId: "qwen_ses_1",
        modeId: "plan",
      });
      assert.equal(modeCfg.config.currentModeId, "plan");
      assert.equal(fake.modeChanges.at(-1)?.modeId, "plan");

      const modelCfg = await rpcOk<{ config: { currentModelId?: string } }>({
        type: "set_config_option",
        threadId: "qwen_ses_1",
        configId: "model",
        value: "qwen3-coder-flash",
      });
      assert.equal(modelCfg.config.currentModelId, "qwen3-coder-flash");
      assert.equal(fake.modelChanges.at(-1)?.modelId, "qwen3-coder-flash");

      await assert.rejects(
        () => rpcOk({ type: "switch_engine", threadId: "qwen_ses_1", engineId: "claude" }),
        /UNSUPPORTED_IN_BRIDGE/,
      );

      // 10. Create, Rename, Delete session CRUD
      const created = await rpcOk<{ thread: ThreadSummary }>({
        type: "create_thread",
        cwd: "/workspace/new-proj",
        title: "Mobile created Qwen task",
      });
      assert.equal(created.thread.title, "Mobile created Qwen task");

      const renamed = await rpcOk<{ thread: ThreadSummary }>({
        type: "rename_thread",
        threadId: created.thread.threadId,
        title: "Renamed Qwen task",
      });
      assert.equal(renamed.thread.title, "Renamed Qwen task");

      const deleted = await rpcOk<{ deleted: boolean; threadId: string }>({
        type: "delete_thread",
        threadId: created.thread.threadId,
      });
      assert.equal(deleted.deleted, true);

      // 11. Local usage snapshot
      const usageRes = await rpcOk<{ usage: { source: string; localSummary: { totalThreads: number } } }>({
        type: "get_usage",
      });
      assert.equal(usageRes.usage.source, "qwen");
      assert.equal(usageRes.usage.localSummary.totalThreads, 1);
    } finally {
      await client.close();
      await wsServer.close();
      await backend.shutdown();
    }
  } finally {
    await fake.close();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("AggregateSessionBackend mounts QwenBridgeBackend alongside Native ACP with clean namespacing", async () => {
  const fake = await startFakeQwenServer({ useSingularSessionList: true });
  const dataDir = makeTempDir("kiteon-qwen-agg-");
  const identityHost = new DaemonIdentityHost(dataDir, "Multi-Connector Hub");

  try {
    const aggregate = await AggregateSessionBackend.create({
      identityHost,
      defaultConnectorId: "qwen",
      recoveryIntervalMs: 0,
      connectors: [
        {
          connectorId: "qwen",
          displayName: "Qwen Code Server Bridge",
          continuityMode: "live_desktop",
          protocolSummary: "Official Apache-2.0 Qwen Code HTTP/SSE Daemon (qwen serve)",
          deleteSemantics: "delete",
          create: () =>
            createQwenBridgeBackend({
              dataDir,
              identityHost,
              qwenUrl: fake.baseUrl,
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
              dataDir: path.join(dataDir, "acp"),
              identityHost,
              engines: [{ id: "agy", name: "Antigravity", command: "agy", args: ["acp"] }],
              defaultEngineId: "agy",
            }),
        },
      ],
    });

    try {
      const caps = parseBackendCapabilitiesSnapshot(await aggregate.getCapabilities());
      assert.equal(caps.backendId, "aggregate");
      assert.ok(
        caps.connectors?.some(
          (c) => c.connectorId === "qwen" && c.continuityMode === "live_desktop" && c.status === "online",
        ),
      );

      const threads = await aggregate.listThreads();
      const qwenThread = threads.find((t: ThreadSummary) => t.connectorId === "qwen");
      assert.ok(qwenThread, "Expected namespaced Qwen thread in aggregate list");
      assert.equal(qwenThread.threadId, "kconn::qwen::qwen_ses_1");
      assert.equal(qwenThread.activeEngineId, "qwen::qwen");
    } finally {
      await aggregate.shutdown();
    }
  } finally {
    await fake.close();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("QwenBridgeBackend adversarial review regressions: hydration SSE buffering, malformed config_option_update, 405 mode/model rejection, control-char Last-Event-ID & 404 cleanup", async () => {
  let releaseLoad!: () => void;
  const loadGate = new Promise<void>((r) => {
    releaseLoad = r;
  });
  let loadStarted!: () => void;
  const loadStartedPromise = new Promise<void>((r) => {
    loadStarted = r;
  });
  const sseClients = new Set<http.ServerResponse>();
  let return404OnEvents = false;
  let receivedLastEventId: string | undefined;

  const srv = http.createServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    const method = req.method ?? "GET";
    if (method === "GET" && url.pathname === "/health") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          ok: true,
          defaultModel: "qwen3-coder-plus",
          models: [{ id: "qwen3-coder-plus", name: "Qwen3 Coder Plus" }],
        }),
      );
      return;
    }
    if (method === "GET" && url.pathname === "/sessions") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          sessions: return404OnEvents ? [] : [{ id: "race_ses", displayName: "Race Test", cwd: "/repo" }],
        }),
      );
      return;
    }
    if (method === "GET" && url.pathname === "/session/race_ses/events") {
      if (return404OnEvents) {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "gone" }));
        return;
      }
      const hdr = req.headers["last-event-id"];
      receivedLastEventId = Array.isArray(hdr) ? hdr[0] : hdr;
      res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache" });
      res.write(": ok\n\n");
      sseClients.add(res);
      req.on("close", () => sseClients.delete(res));
      return;
    }
    if (method === "POST" && url.pathname === "/session/race_ses/load") {
      loadStarted();
      void loadGate.then(() => {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(
          JSON.stringify({
            events: [
              {
                // Malicious control-char id must not crash reconnect Last-Event-ID header
                id: "bad\r\nX-Injected: 1",
                type: "session_update",
                data: { sessionUpdate: "user_message_chunk", content: { type: "text", text: "HIST_1" } },
              },
              {
                id: "100",
                type: "session_update",
                data: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "HIST_2" } },
              },
            ],
          }),
        );
      });
      return;
    }
    if (method === "POST" && (url.pathname === "/session/race_ses/mode" || url.pathname === "/session/race_ses/model")) {
      res.writeHead(405, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "Method Not Allowed" }));
      return;
    }
    if (method === "DELETE" && url.pathname === "/session/race_ses") {
      res.writeHead(404, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "Already deleted" }));
      return;
    }
    res.writeHead(404);
    res.end();
  });

  await new Promise<void>((resolve) => srv.listen(0, "127.0.0.1", resolve));
  const port = (srv.address() as { port: number }).port;
  const dataDir = makeTempDir("kiteon-qwen-regress-");
  const backend = await createQwenBridgeBackend({ dataDir, qwenUrl: `http://127.0.0.1:${port}` });
  const eventsSeen: DaemonMessage[] = [];
  const sub = {
    clientId: "c1",
    send: (m: DaemonMessage) => eventsSeen.push(m),
  };
  backend.registerConnection(sub);

  try {
    // 1. Trigger subscribeThread while loadSession is blocked; emit a live SSE event during hydration
    const subPromise = backend.subscribeThread("race_ses", 0, sub);
    await loadStartedPromise;
    await waitFor(() => sseClients.size > 0);
    for (const c of sseClients) {
      c.write(
        `id: 101\ndata: ${JSON.stringify({
          id: 101,
          type: "session_update",
          data: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "LIVE_3" } },
        })}\n\n`,
      );
    }
    await new Promise((r) => setTimeout(r, 40));
    releaseLoad();
    const sync = await subPromise;

    // Historical events MUST appear strictly BEFORE buffered live event
    const texts = sync.events.map((e) => String(e.payload.text ?? ""));
    assert.deepEqual(texts, ["HIST_1", "HIST_2", "LIVE_3"]);

    // 2. Malformed config_option_update must NOT crash, and mode-only update must keep model option
    for (const c of sseClients) {
      c.write(
        `id: 102\ndata: ${JSON.stringify({
          id: 102,
          type: "session_update",
          data: {
            sessionUpdate: "config_option_update",
            configOptions: [
              null,
              { id: "broken", name: "Broken", currentValue: "x" },
              {
                id: "mode",
                name: "Mode",
                category: "mode",
                currentValue: "plan",
                options: [{ value: "plan", name: "Plan" }],
              },
            ],
          },
        })}\n\n`,
      );
    }
    await waitFor(() => eventsSeen.some((m) => m.type === "event" && m.event.kind === "config_update"));
    const cfgSync = await backend.subscribeThread("race_ses", 0, sub);
    assert.equal(cfgSync.config.currentModeId, "plan");
    assert.ok(cfgSync.config.configOptions.some((o) => o.id === "model"), "Model selector must be preserved");

    // 3. 405 on setMode / setConfigOption("model") MUST throw UNSUPPORTED_IN_BRIDGE without mutating state
    await assert.rejects(() => backend.setMode("race_ses", "auto-edit"), /does not expose POST/);
    await assert.rejects(
      () => backend.setConfigOption("race_ses", "model", "other-model"),
      /does not expose POST/,
    );
    const afterReject = await backend.subscribeThread("race_ses", 0, sub);
    assert.equal(afterReject.config.currentModeId, "plan");
    assert.equal(afterReject.config.currentModelId, "qwen3-coder-plus");

    // 4. Reconnect with sanitized Last-Event-ID (102, never the injected \r\n id) succeeds cleanly
    for (const c of Array.from(sseClients)) c.end();
    await waitFor(() => receivedLastEventId === "102", 3000);

    // 5. SSE HTTP 404 removes stale session & broadcasts thread_deleted
    return404OnEvents = true;
    for (const c of Array.from(sseClients)) c.end();
    await waitFor(
      () => eventsSeen.some((m) => m.type === "thread_deleted" && m.threadId === "race_ses"),
      3000,
    );

    // 6. 404 on deleteThread still succeeds idempotently with local cleanup
    const delRes = await backend.deleteThread("race_ses");
    assert.deepEqual(delRes, { deleted: true, threadId: "race_ses" });
  } finally {
    await backend.shutdown();
    for (const c of sseClients) c.end();
    await new Promise<void>((resolve) => srv.close(() => resolve()));
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("QwenBridgeBackend P1-13..P1-17 regressions: history pagination, fail-closed cancel, SSE backoff, >8 MiB loadSession, and PERMISSION_STALE idle transition", async () => {
  // P1-13: >800 events (1,200 events) retain archive and paginate back to seq 1
  {
    const sseClients = new Set<http.ServerResponse>();
    const srv = http.createServer((req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      if (url.pathname === "/health") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: true }));
        return;
      }
      if (url.pathname === "/sessions") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ sessions: [{ id: "q_long", displayName: "Long Qwen", cwd: "/repo", status: "idle" }] }));
        return;
      }
      if (url.pathname === "/session/q_long/load") {
        const events = Array.from({ length: 1200 }, (_, i) => ({
          id: i + 1,
          type: "session_update",
          data: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `q${i} ` } },
        }));
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ sessionId: "q_long", events }));
        return;
      }
      if (url.pathname === "/session/q_long/events") {
        res.writeHead(200, { "Content-Type": "text/event-stream" });
        res.write(": connected\n\n");
        sseClients.add(res);
        req.on("close", () => sseClients.delete(res));
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as { port: number }).port;
    const dataDir = makeTempDir("kiteon-qwen-p1-13-");
    try {
      const backend = await createQwenBridgeBackend({ dataDir, qwenUrl: `http://127.0.0.1:${port}` });
      try {
        const sub = { clientId: "c-q13", send() {} };
        const batch = await backend.subscribeThread("q_long", 0, sub);
        assert.equal(batch.hasOlder, true);
        assert.ok(batch.historyCursor);
        assert.equal(batch.events.length, 400);
        assert.equal(batch.events[0]!.seq, 801);
        assert.equal(batch.events[batch.events.length - 1]!.seq, 1200);

        const collected = [...batch.events];
        let cursor: string | undefined = batch.historyCursor;
        let hasOlder: boolean = Boolean(batch.hasOlder);
        while (hasOlder && cursor) {
          const page = backend.getThreadHistory("q_long", cursor, batch.syncEpoch);
          collected.unshift(...page.events);
          hasOlder = page.hasOlder;
          cursor = page.nextCursor;
        }
        assert.equal(collected.length, 1200);
        assert.equal(collected[0]!.seq, 1);
        assert.equal(collected[1199]!.seq, 1200);

        assert.throws(
          () => backend.getThreadHistory("q_long", "10", "wrong-epoch"),
          { code: "SYNC_EPOCH_CHANGED" },
        );
        assert.throws(
          () => backend.getThreadHistory("q_long", "bad", batch.syncEpoch),
          { code: "INVALID_HISTORY_CURSOR" },
        );
      } finally {
        await backend.shutdown();
      }
    } finally {
      for (const c of sseClients) c.end();
      await new Promise<void>((r) => srv.close(() => r()));
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  }

  // P1-14: fail-closed cancelSession parsing
  {
    let cancelStatus = 200;
    let cancelBody = "false";
    const srv = http.createServer((req, res) => {
      if (req.url === "/session/s1/cancel" && req.method === "POST") {
        res.writeHead(cancelStatus, cancelStatus === 204 ? undefined : { "Content-Type": "application/json" });
        res.end(cancelBody);
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const addr = srv.address() as { port: number };
    try {
      const client = new QwenHttpClient({ baseUrl: `http://127.0.0.1:${addr.port}` });
      for (const [status, body] of [
        [200, "false"],
        [200, JSON.stringify({ cancelled: false })],
        [200, JSON.stringify({ ok: false })],
        [200, JSON.stringify({ accepted: false })],
        [202, JSON.stringify({ accepted: true })],
        [200, "{}"],
        [200, ""],
        [204, ""],
      ] as Array<[number, string]>) {
        cancelStatus = status;
        cancelBody = body;
        assert.equal(await client.cancelSession("s1"), false, `Expected false for ${status} ${body}`);
      }
      for (const body of [
        "true",
        JSON.stringify({ cancelled: true }),
        JSON.stringify({ ok: true }),
      ]) {
        cancelStatus = 200;
        cancelBody = body;
        assert.equal(await client.cancelSession("s1"), true, `Expected true for ${body}`);
      }
    } finally {
      await new Promise<void>((r) => srv.close(() => r()));
    }
  }

  // P1-15: SSE backoff grows on HTTP 200 immediate-end / wrong-content-type without resetting attempt
  {
    const connectTimes: number[] = [];
    let mode: "bad-ctype" | "immediate-end" = "bad-ctype";
    const srv = http.createServer((req, res) => {
      if (req.url === "/session/s1/events") {
        connectTimes.push(Date.now());
        if (mode === "bad-ctype") {
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end("{}");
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
      const client = new QwenHttpClient({
        baseUrl: `http://127.0.0.1:${addr.port}`,
        sseReconnectBaseMs: 30,
        sseHealthyDurationMs: 5_000,
      });
      let connectedCalls = 0;
      const handle = client.connectSessionEventStream("s1", {
        onEvent: () => {},
        onConnected: () => {
          connectedCalls += 1;
        },
      });
      await waitFor(() => connectTimes.length >= 2);
      mode = "immediate-end";
      await waitFor(() => connectTimes.length >= 4);
      handle.stop();

      assert.equal(connectedCalls, 0);
      assert.ok(connectTimes.length >= 3 && connectTimes.length <= 5, `Expected exponential backoff, got ${connectTimes.length} attempts`);
      const gap1 = connectTimes[1]! - connectTimes[0]!;
      const lastGap = connectTimes[connectTimes.length - 1]! - connectTimes[connectTimes.length - 2]!;
      assert.ok(lastGap > gap1 * 1.5, `Expected growing backoff (${gap1}ms -> ${lastGap}ms)`);
    } finally {
      await new Promise<void>((r) => srv.close(() => r()));
    }
  }

  // P1-16 & P1-17: >8 MiB loadSession opens cleanly AND PERMISSION_STALE sets idle when turn already completed
  {
    const bigEvents = Array.from({ length: 120 }, (_, i) => ({
      id: i + 1,
      type: "session_update",
      data: {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: `qwen-big-${i}-` + "Y".repeat(80_000) },
      },
    }));
    const bigLoadJson = JSON.stringify({ sessionId: "q_big", events: bigEvents });
    assert.ok(Buffer.byteLength(bigLoadJson, "utf8") > 8 * 1024 * 1024);

    const sseClients = new Set<http.ServerResponse>();
    const srv = http.createServer((req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      if (url.pathname === "/health") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: true }));
        return;
      }
      if (url.pathname === "/sessions") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ sessions: [{ id: "q_big", displayName: "Huge Qwen", cwd: "/repo", status: "idle" }] }));
        return;
      }
      if (url.pathname === "/session/q_big/load") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(bigLoadJson);
        return;
      }
      if (url.pathname === "/session/q_big/events") {
        res.writeHead(200, { "Content-Type": "text/event-stream" });
        res.write(": connected\n\n");
        sseClients.add(res);
        req.on("close", () => sseClients.delete(res));
        return;
      }
      if (url.pathname === "/session/q_big/permission/perm_stale_after_turn") {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "Permission expired" }));
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as { port: number }).port;
    const dataDir = makeTempDir("kiteon-qwen-p1-16-");
    try {
      const backend = await createQwenBridgeBackend({ dataDir, qwenUrl: `http://127.0.0.1:${port}` });
      try {
        const sub = { clientId: "c-qbig", send() {} };
        const batch = await backend.subscribeThread("q_big", 0, sub);
        assert.ok(batch.events.length > 0, "Expected >8 MiB Qwen session to load cleanly");
        assert.ok(
          batch.events.some((e) => typeof e.payload.text === "string" && e.payload.text.includes("qwen-big-119-")),
          "Expected newest events from >8 MiB loadSession to be retained",
        );

        // P1-17: If activeTurnCompleted is true and permission was still waiting_permission, PERMISSION_STALE sets status -> idle
        for (const c of sseClients) {
          c.write(
            `id: 500\ndata: ${JSON.stringify({
              id: 500,
              type: "turn_complete",
              data: { stopReason: "end_turn" },
            })}\n\n`,
          );
          c.write(
            `id: 501\ndata: ${JSON.stringify({
              id: 501,
              type: "permission_request",
              data: { requestId: "perm_stale_after_turn", toolCall: { title: "Edit", kind: "edit" } },
            })}\n\n`,
          );
        }
        await waitFor(async () => {
          const b = await backend.subscribeThread("q_big", 0, sub);
          return b.pendingPermissions.length === 1;
        });
        await assert.rejects(
          () => backend.replyPermission("q_big", "perm_stale_after_turn", "selected", "allow_once", "c-qbig"),
          { code: "PERMISSION_STALE" },
        );
        const afterStale = await backend.subscribeThread("q_big", 0, sub);
        assert.equal(afterStale.pendingPermissions.length, 0);
        assert.equal(afterStale.thread.status, "idle");
      } finally {
        await backend.shutdown();
      }
    } finally {
      for (const c of sseClients) c.end();
      await new Promise<void>((r) => srv.close(() => r()));
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  }
});

test("QwenBridgeBackend P2 Part B regressions: deletion broadcast, verified SSE 404, user chunk coalescing, /load 404 vs 405 & shapes, URL/SSE errors, SSE unsubscribe close, 16 MiB cap, probeEngineModels, setConfigOption & abortAll", async () => {
  // 1. URL validation rejects ? / # and redacts passwords containing '@'
  assert.throws(() => validateQwenServerUrl("http://127.0.0.1:4170?"), /query parameters or fragments/i);
  assert.throws(() => validateQwenServerUrl("http://127.0.0.1:4170#frag"), /query parameters or fragments/i);
  assert.throws(
    () => validateQwenServerUrl("http://user:p@ss@word@bad host:4170"),
    (err: unknown) =>
      err instanceof Error &&
      err.message.includes("[REDACTED]") &&
      !err.message.includes("p@ss") &&
      !err.message.includes("word"),
  );

  // 2. Typed HTTP error codes, SSE 401/403 & 3x non-SSE 200 cap, and abortAll
  {
    let statusToReturn = 404;
    let sseMode: "403" | "non-sse" = "403";
    let sseAttempts = 0;
    let hangTimer: NodeJS.Timeout | undefined;
    const srv = http.createServer((req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      if (url.pathname === "/hang") {
        hangTimer = setTimeout(() => {
          res.writeHead(200);
          res.end("{}");
        }, 10_000);
        return;
      }
      if (url.pathname === "/session/s1/events") {
        sseAttempts += 1;
        if (sseMode === "403") {
          res.writeHead(403, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: "Forbidden" }));
        } else {
          res.writeHead(200, { "Content-Type": "text/plain" });
          res.end("not sse");
        }
        return;
      }
      res.writeHead(statusToReturn, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "status error" }));
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as { port: number }).port;
    try {
      const client = new QwenHttpClient({ baseUrl: `http://127.0.0.1:${port}`, sseReconnectBaseMs: 10 });
      statusToReturn = 404;
      await assert.rejects(() => client.requestJson("GET", "/session/missing_s"), { code: "THREAD_NOT_FOUND" });
      await assert.rejects(() => client.requestJson("GET", "/other"), { code: "NOT_FOUND" });
      statusToReturn = 401;
      await assert.rejects(() => client.requestJson("GET", "/other"), { code: "UNAUTHORIZED" });
      statusToReturn = 429;
      await assert.rejects(() => client.requestJson("GET", "/other"), { code: "RATE_LIMITED" });
      statusToReturn = 502;
      await assert.rejects(() => client.requestJson("GET", "/other"), { code: "BACKEND_UNAVAILABLE" });

      const errs403: Error[] = [];
      const h1 = client.connectSessionEventStream("s1", {
        onEvent: () => {},
        onError: (e) => errs403.push(e),
      });
      await waitFor(() => errs403.length === 1);
      await new Promise((r) => setTimeout(r, 40));
      assert.equal(sseAttempts, 1);
      h1.stop();

      sseMode = "non-sse";
      sseAttempts = 0;
      const errsNonSse: Error[] = [];
      const h2 = client.connectSessionEventStream("s1", {
        onEvent: () => {},
        onError: (e) => errsNonSse.push(e),
      });
      await waitFor(() => errsNonSse.length === 1);
      await new Promise((r) => setTimeout(r, 60));
      assert.equal(sseAttempts, 3);
      h2.stop();

      const hangReq = client.requestJson("GET", "/hang");
      await new Promise((r) => setTimeout(r, 15));
      client.abortAll();
      await assert.rejects(() => hangReq, { code: "BRIDGE_SHUTTING_DOWN" });
    } finally {
      if (hangTimer) clearTimeout(hangTimer);
      await new Promise<void>((r) => srv.close(() => r()));
    }
  }

  // 3. Full bridge behaviors: deletion broadcast, verified SSE 404 (preserve if still listed), user chunk coalescing,
  //    /load 404 vs 405 & payload shapes (array, {data}, {messages}), SSE close on unsubscribe + reopen on resubscribe,
  //    probeEngineModels, setConfigOption INVALID_CONFIG_OPTION, 16 MiB cap & dynamic getThreadHistory
  {
    let healthModels = [{ id: "qwen3-coder-plus", name: "Qwen3 Coder Plus" }];
    let healthDefault = "qwen3-coder-plus";
    let sessionsList: Array<Record<string, unknown>> = [
      { id: "q_main", displayName: "Main", cwd: "/repo", status: "idle" },
      { id: "q_gone", displayName: "Gone", cwd: "/repo", status: "idle" },
      { id: "q_404_load", displayName: "404 Load", cwd: "/repo", status: "idle" },
      { id: "q_405_load", displayName: "405 Load", cwd: "/repo", status: "idle" },
      { id: "q_arr", displayName: "Array Load", cwd: "/repo", status: "idle" },
      { id: "q_data", displayName: "Data Load", cwd: "/repo", status: "idle" },
      { id: "q_msgs", displayName: "Msgs Load", cwd: "/repo", status: "idle" },
    ];
    let qMainEvents404 = false;
    const sseClientsBySession = new Map<string, Set<http.ServerResponse>>();
    let sseOpenCountMain = 0;

    const srv = http.createServer((req, res) => {
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      const method = req.method ?? "GET";
      if (method === "GET" && url.pathname === "/health") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: true, defaultModel: healthDefault, models: healthModels }));
        return;
      }
      if (method === "GET" && url.pathname === "/sessions") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ sessions: sessionsList }));
        return;
      }
      const eventsMatch = /^\/session\/([^/]+)\/events$/.exec(url.pathname);
      if (eventsMatch && method === "GET") {
        const sid = decodeURIComponent(eventsMatch[1]!);
        if (sid === "q_main" && qMainEvents404) {
          res.writeHead(404, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: "transient 404" }));
          return;
        }
        if (sid === "q_main") sseOpenCountMain += 1;
        res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache" });
        res.write(": ok\n\n");
        let set = sseClientsBySession.get(sid);
        if (!set) {
          set = new Set();
          sseClientsBySession.set(sid, set);
        }
        set.add(res);
        req.on("close", () => set!.delete(res));
        return;
      }
      const loadMatch = /^\/session\/([^/]+)\/load$/.exec(url.pathname);
      if (loadMatch && method === "POST") {
        const sid = decodeURIComponent(loadMatch[1]!);
        if (sid === "q_404_load") {
          sessionsList = sessionsList.filter((s) => s.id !== "q_404_load");
          res.writeHead(404, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: "Not found" }));
          return;
        }
        if (sid === "q_405_load") {
          res.writeHead(405, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: "Method Not Allowed" }));
          return;
        }
        if (sid === "q_arr") {
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(
            JSON.stringify([
              { id: 1, type: "session_update", data: { sessionUpdate: "user_message_chunk", messageId: "u1", content: { type: "text", text: "Hello " } } },
              { id: 2, type: "session_update", data: { sessionUpdate: "user_message_chunk", messageId: "u1", content: { type: "text", text: "Qwen!" } } },
              { id: 3, type: "session_update", data: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Hi!" } } },
            ]),
          );
          return;
        }
        if (sid === "q_data") {
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(
            JSON.stringify({
              data: [
                { id: 1, sessionUpdate: "agent_message_chunk", content: { type: "text", text: "From data[]" } },
              ],
            }),
          );
          return;
        }
        if (sid === "q_msgs") {
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(
            JSON.stringify({
              messages: [
                { id: "m1", role: "user", content: "User msg" },
                { id: "m2", role: "assistant", parts: [{ text: "Assistant msg" }] },
              ],
            }),
          );
          return;
        }
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ events: [] }));
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as { port: number }).port;
    const dataDir = makeTempDir("kiteon-qwen-p2-partb-");
    try {
      const backend = await createQwenBridgeBackend({ dataDir, qwenUrl: `http://127.0.0.1:${port}` });
      const broadcasts: DaemonMessage[] = [];
      const subEvents: DaemonMessage[] = [];
      const connSub = { clientId: "q-conn", send: (m: DaemonMessage) => broadcasts.push(m) };
      const mainSub = { clientId: "q-main", send: (m: DaemonMessage) => subEvents.push(m) };
      backend.registerConnection(connSub);
      try {
        // a) listThreads() broadcasts thread_deleted when upstream removes q_gone
        sessionsList = sessionsList.filter((s) => s.id !== "q_gone");
        await backend.listThreads();
        assert.ok(broadcasts.some((m) => m.type === "thread_deleted" && m.threadId === "q_gone"));

        // b) /load 404 verifies missing and throws THREAD_NOT_FOUND (not cached loaded=true), while 405 succeeds
        await assert.rejects(() => backend.subscribeThread("q_404_load", 0, mainSub), { code: "THREAD_NOT_FOUND" });
        const b405 = await backend.subscribeThread("q_405_load", 0, mainSub);
        assert.equal(b405.events.length, 0);

        // c) /load payload shapes: array (with user_message_chunk coalescing), { data }, and { messages }
        const bArr = await backend.subscribeThread("q_arr", 0, mainSub);
        assert.equal(bArr.events.length, 2);
        assert.equal(bArr.events[0]!.kind, "user_message");
        assert.equal(bArr.events[0]!.payload.text, "Hello Qwen!");
        assert.equal(bArr.events[1]!.kind, "message_chunk");

        const bData = await backend.subscribeThread("q_data", 0, mainSub);
        assert.equal(bData.events[0]!.payload.text, "From data[]");

        const bMsgs = await backend.subscribeThread("q_msgs", 0, mainSub);
        assert.equal(bMsgs.events[0]!.kind, "user_message");
        assert.equal(bMsgs.events[0]!.payload.text, "User msg");
        assert.equal(bMsgs.events[1]!.kind, "message_chunk");
        assert.equal(bMsgs.events[1]!.payload.text, "Assistant msg");

        // d) Live user_message_chunk coalescing into single user_message
        await backend.subscribeThread("q_main", 0, mainSub);
        await waitFor(() => (sseClientsBySession.get("q_main")?.size ?? 0) === 1);
        for (const c of sseClientsBySession.get("q_main") ?? []) {
          c.write(`id: 10\ndata: ${JSON.stringify({ id: 10, type: "session_update", data: { sessionUpdate: "user_message_chunk", messageId: "lu1", content: { type: "text", text: "Live " } } })}\n\n`);
          c.write(`id: 11\ndata: ${JSON.stringify({ id: 11, type: "session_update", data: { sessionUpdate: "user_message_chunk", messageId: "lu1", content: { type: "text", text: "Chunk" } } })}\n\n`);
        }
        const liveUserMsg = await waitFor(() =>
          subEvents.find((m) => m.type === "event" && m.event.threadId === "q_main" && m.event.kind === "user_message"),
        );
        assert.equal(liveUserMsg.type === "event" && liveUserMsg.event.payload.text, "Live Chunk");

        // e) unsubscribeThread closes SSE stream when subscribers.size === 0, and resubscribe re-opens it
        const opensBeforeUnsub = sseOpenCountMain;
        backend.unsubscribeThread("q_main", mainSub);
        await waitFor(() => (sseClientsBySession.get("q_main")?.size ?? 0) === 0);
        await backend.subscribeThread("q_main", 0, mainSub);
        await waitFor(() => sseOpenCountMain > opensBeforeUnsub && (sseClientsBySession.get("q_main")?.size ?? 0) === 1);

        // f) SSE 404 does NOT delete thread locally when listSessions() still includes q_main
        qMainEvents404 = true;
        for (const c of Array.from(sseClientsBySession.get("q_main") ?? [])) c.end();
        await waitFor(() => (sseClientsBySession.get("q_main")?.size ?? 0) === 0);
        await new Promise((r) => setTimeout(r, 40));
        assert.equal(
          broadcasts.some((m) => m.type === "thread_deleted" && m.threadId === "q_main"),
          false,
          "SSE 404 must not delete thread if listSessions() still reports it present",
        );

        // g) probeEngineModels re-fetches /health and updates advertised models
        healthModels = [
          { id: "qwen3-coder-plus", name: "Qwen3 Coder Plus" },
          { id: "qwen3-max", name: "Qwen3 Max" },
        ];
        healthDefault = "qwen3-max";
        const probed = await backend.probeEngineModels();
        assert.equal(probed.engines[0]?.defaultModelId, "qwen3-max");
        assert.equal(probed.engines[0]?.models?.length, 2);
        assert.ok(broadcasts.some((m) => m.type === "engines_updated"));

        // h) setConfigOption rejects unknown configId with INVALID_CONFIG_OPTION
        await assert.rejects(
          () => backend.setConfigOption("q_main", "unknown_opt", "x"),
          { code: "INVALID_CONFIG_OPTION" },
        );

        // i) 16 MiB per-thread retained byte cap & dynamic getThreadHistory overhead
        qMainEvents404 = false;
        await backend.subscribeThread("q_main", 0, mainSub);
        await waitFor(() => (sseClientsBySession.get("q_main")?.size ?? 0) === 1);
        const bigChunk = "Q".repeat(1_850 * 1024);
        for (let i = 0; i < 12; i += 1) {
          for (const c of sseClientsBySession.get("q_main") ?? []) {
            c.write(`id: ${100 + i}\ndata: ${JSON.stringify({ id: 100 + i, type: "session_update", data: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: bigChunk } } })}\n\n`);
          }
        }
        const qMainState = (
          backend as unknown as {
            threads: Map<string, { timeline: { events: readonly { seq: number }[]; retainedBytes: number } }>;
          }
        ).threads.get("q_main")!;
        await waitFor(() => qMainState.timeline.events.some((e) => e.seq >= 13));
        assert.ok(qMainState.timeline.retainedBytes <= 16 * 1024 * 1024);
        const histPage = backend.getThreadHistory(
          "q_main",
          String(qMainState.timeline.events[qMainState.timeline.events.length - 1]!.seq),
        );
        assert.ok(Buffer.byteLength(JSON.stringify(histPage), "utf8") <= 2 * 1024 * 1024);
      } finally {
        await backend.shutdown();
      }
    } finally {
      for (const set of sseClientsBySession.values()) {
        for (const c of set) c.end();
      }
      await new Promise<void>((r) => srv.close(() => r()));
      fs.rmSync(dataDir, { recursive: true, force: true });
    }
  }
});

test("Qwen bridge exports KITEON_CONNECTOR_MANIFEST from BUILTIN_CONNECTOR_MANIFESTS.qwen with matching defaultUrl", () => {
  assert.strictEqual(KITEON_CONNECTOR_MANIFEST, BUILTIN_CONNECTOR_MANIFESTS.qwen);
  assert.ok(Object.isFrozen(KITEON_CONNECTOR_MANIFEST));
  assert.equal(KITEON_CONNECTOR_MANIFEST.defaultUrl, DEFAULT_QWEN_SERVER_URL);
});
