import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import test from "node:test";
import {
  ACP_PROTOCOL_VERSION,
  AcpAdapterHandler,
  AcpPlanSessionUpdate,
  AcpRpcError,
  AcpSessionUpdate,
  AcpTerminalContent,
  AcpToolContentItem,
  extractToolMetadata,
  JSONRPC_INVALID_PARAMS,
  JSONRPC_INVALID_REQUEST,
  JSONRPC_METHOD_NOT_FOUND,
  JSONRPC_PARSE_ERROR,
  LineJsonRpcSubprocess,
  readWorkspaceFileSafely,
  resolveWorkspacePath,
  runAcpConformanceSuite,
  StdioAcpServer,
} from "../src/index.js";

function createStreamHarness(handler: AcpAdapterHandler) {
  const input = new PassThrough();
  const output = new PassThrough();
  const stderr = new PassThrough();
  const server = new StdioAcpServer(handler, { input, output, stderr, debug: true });
  server.start();

  const received: Record<string, unknown>[] = [];
  const unread: Record<string, unknown>[] = [];
  const waiters: Array<(msg: Record<string, unknown>) => void> = [];
  let buf = "";
  output.setEncoding("utf8");
  output.on("data", (chunk: string) => {
    buf += chunk;
    let nl = buf.indexOf("\n");
    while (nl !== -1) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (line) {
        const parsed = JSON.parse(line) as Record<string, unknown>;
        received.push(parsed);
        const w = waiters.shift();
        if (w) w(parsed);
        else unread.push(parsed);
      }
      nl = buf.indexOf("\n");
    }
  });

  const send = (obj: unknown) => input.write(`${JSON.stringify(obj)}\n`, "utf8");
  const nextMessage = (timeoutMs = 3000) => {
    if (unread.length > 0) {
      return Promise.resolve(unread.shift()!);
    }
    return new Promise<Record<string, unknown>>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("Timed out waiting for server frame")), timeoutMs);
      waiters.push((m) => {
        clearTimeout(timer);
        resolve(m);
      });
    });
  };

  return { input, output, stderr, server, received, send, nextMessage };
}

test("StdioAcpServer handles initialize, session lifecycle, reverse permission RPC, invalid frames, and clean EOF shutdown", async () => {
  let shutdownCalled = false;
  let cancelledSession: string | null = null;

  const handler: AcpAdapterHandler = {
    async initialize() {
      return {
        protocolVersion: ACP_PROTOCOL_VERSION,
        agentInfo: { name: "test-adapter", version: "0.1.0" },
        agentCapabilities: { loadSession: true, promptCapabilities: { image: true } },
      };
    },
    async newSession(params, ctx) {
      ctx.sendSessionUpdate("sess_1", {
        sessionUpdate: "available_commands_update",
        availableCommands: [{ name: "plan", description: "Switch to plan mode" }],
      });
      return {
        sessionId: "sess_1",
        modes: { currentModeId: "build", availableModes: [{ id: "build", name: "Build" }] },
        configOptions: [
          {
            id: "model",
            name: "Model",
            category: "model",
            type: "select",
            currentValue: "m1",
            options: [{ value: "m1", name: "Model 1" }],
          },
        ],
      };
    },
    async prompt(params, ctx) {
      const outcome = await ctx.requestPermission({
        sessionId: params.sessionId,
        toolCall: { toolCallId: "tc_1", title: "Edit a.ts" },
        options: [
          { optionId: "allow_once", name: "Allow", kind: "allow_once" },
          { optionId: "reject_once", name: "Reject", kind: "reject_once" },
        ],
      });
      ctx.sendSessionUpdate(params.sessionId, {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: `perm=${outcome.outcome}:${outcome.outcome === "selected" ? outcome.optionId : ""}` },
      });
      return { stopReason: "end_turn" };
    },
    cancel(params) {
      cancelledSession = params.sessionId;
    },
    async shutdown() {
      shutdownCalled = true;
    },
  };

  const h = createStreamHarness(handler);

  // Invalid JSON -> -32700
  const parseErrP = h.nextMessage();
  h.input.write("{bad json\n", "utf8");
  const parseErr = await parseErrP;
  assert.equal((parseErr.error as { code: number }).code, JSONRPC_PARSE_ERROR);

  // Unknown method -> -32601
  const nfP = h.nextMessage();
  h.send({ jsonrpc: "2.0", id: 1, method: "does/not/exist" });
  const nf = await nfP;
  assert.equal((nf.error as { code: number }).code, JSONRPC_METHOD_NOT_FOUND);

  // Invalid params -> -32602
  const invP = h.nextMessage();
  h.send({ jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: "   " } });
  const inv = await invP;
  assert.equal((inv.error as { code: number }).code, JSONRPC_INVALID_PARAMS);

  // initialize
  const initP = h.nextMessage();
  h.send({ jsonrpc: "2.0", id: 3, method: "initialize", params: { protocolVersion: 1 } });
  const init = await initP;
  assert.equal((init.result as { protocolVersion: number }).protocolVersion, 1);

  // session/new emits early notification + response
  const notifP = h.nextMessage();
  h.send({ jsonrpc: "2.0", id: 4, method: "session/new", params: { cwd: "/workspace" } });
  const notif = await notifP;
  assert.equal(notif.method, "session/update");
  const newRes = await h.nextMessage();
  assert.equal((newRes.result as { sessionId: string }).sessionId, "sess_1");

  // session/prompt triggers reverse session/request_permission -> reply -> chunk -> prompt result
  const permReqP = h.nextMessage();
  h.send({
    jsonrpc: "2.0",
    id: 5,
    method: "session/prompt",
    params: { sessionId: "sess_1", prompt: [{ type: "text", text: "go" }] },
  });
  const permReq = await permReqP;
  assert.equal(permReq.method, "session/request_permission");
  assert.equal(typeof permReq.id, "string");

  const chunkP = h.nextMessage();
  h.send({
    jsonrpc: "2.0",
    id: permReq.id,
    result: { outcome: { outcome: "selected", optionId: "allow_once" } },
  });
  const chunk = await chunkP;
  assert.equal(
    ((chunk.params as { update: { content: { text: string } } }).update.content.text),
    "perm=selected:allow_once",
  );
  const promptRes = await h.nextMessage();
  assert.equal((promptRes.result as { stopReason: string }).stopReason, "end_turn");

  // cancel notification
  h.send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId: "sess_1" } });
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(cancelledSession, "sess_1");

  // EOF triggers shutdown cleanly
  h.input.end();
  await new Promise((r) => setTimeout(r, 30));
  assert.equal(shutdownCalled, true);
});

test("extractToolMetadata normalizes paths, extracts Write/Edit/MultiEdit diffs, and blocks out-of-workspace file reads", () => {
  let readerCalled = false;
  const outside = extractToolMetadata(
    "Write",
    { file_path: "C:\\Windows\\System32\\drivers\\etc\\hosts", content: "x" },
    "C:\\workspace\\proj",
    () => {
      readerCalled = true;
      return "secret";
    },
  );
  assert.equal(readerCalled, false, "Must NEVER invoke existing-file reader for paths outside workspace");
  assert.equal(outside.diffs[0]?.oldText, undefined);
  assert.equal(outside.diffs[0]?.path, "C:/Windows/System32/drivers/etc/hosts");

  const inside = extractToolMetadata(
    "Write",
    { file_path: "/c%3A/workspace/proj/src/app.ts", content: "new code" },
    "C:\\workspace\\proj",
    () => {
      readerCalled = true;
      return "old code";
    },
  );
  assert.equal(readerCalled, true);
  assert.deepEqual(inside.diffs, [
    { type: "diff", path: "C:/workspace/proj/src/app.ts", oldText: "old code", newText: "new code" },
  ]);

  const multi = extractToolMetadata(
    "MultiEdit",
    {
      file_path: "src/a.ts",
      edits: [
        { old_string: "a", new_string: "b" },
        { old_string: "c", new_string: "d" },
      ],
    },
    "/workspace/proj",
  );
  assert.equal(multi.diffs.length, 2);
  assert.equal(multi.diffs[0]?.path, "/workspace/proj/src/a.ts");

  const rel = resolveWorkspacePath("src\\index.ts", "C:\\workspace\\proj", "win32");
  assert.equal(rel.normalizedPath, "C:/workspace/proj/src/index.ts");
  assert.equal(rel.insideWorkspace, true);
});

test("LineJsonRpcSubprocess supports non-jsonrpc dialect (includeJsonRpcVersion: false) and reverse RPC", async () => {
  const echoScript = `
    let buf = "";
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", (c) => {
      buf += c;
      let nl;
      while ((nl = buf.indexOf("\\n")) !== -1) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line) continue;
        const msg = JSON.parse(line);
        if (msg.method === "ping") {
          if ("jsonrpc" in msg) {
            process.stdout.write(JSON.stringify({ id: msg.id, error: { code: -32600, message: "jsonrpc forbidden" } }) + "\\n");
          } else {
            process.stdout.write(JSON.stringify({ id: "rev_1", method: "ask/prefs", params: { ok: true } }) + "\\n");
            process.stdout.write(JSON.stringify({ id: msg.id, result: { pong: true } }) + "\\n");
          }
        } else if (msg.id === "rev_1") {
          process.stdout.write(JSON.stringify({ method: "prefs/ack", params: { hasJsonRpc: "jsonrpc" in msg, res: msg.result } }) + "\\n");
        }
      }
    });
  `;
  const sub = new LineJsonRpcSubprocess({
    command: process.execPath,
    args: ["-e", echoScript],
    cwd: process.cwd(),
    includeJsonRpcVersion: false,
  });
  const ackP = new Promise<Record<string, unknown>>((resolve) => {
    sub.on("notification", (m: { method: string; params?: Record<string, unknown> }) => {
      if (m.method === "prefs/ack") resolve(m.params ?? {});
    });
  });
  sub.setRequestHandler(async (method) => {
    if (method === "ask/prefs") return { accepted: true };
    throw new AcpRpcError(-32601, "unknown");
  });
  sub.start();
  try {
    const res = await sub.call<{ pong: boolean }>("ping", {});
    assert.equal(res.pong, true);
    const ack = await ackP;
    assert.equal(ack.hasJsonRpc, false);
    assert.deepEqual(ack.res, { accepted: true });
  } finally {
    await sub.close();
  }
});

test("Adversarial review regressions: symlink escape blocked, split oversized line framing, half-close EOF flush, idempotent stop, null-id ignored", async () => {
  // P1-1: Symlink / directory junction pointing outside workspace must NEVER leak external file contents
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-symlink-test-"));
  const wsDir = path.join(tmpRoot, "workspace");
  const outsideDir = path.join(tmpRoot, "outside");
  fs.mkdirSync(wsDir, { recursive: true });
  fs.mkdirSync(outsideDir, { recursive: true });
  const secretFile = path.join(outsideDir, "secret.txt");
  const localFile = path.join(wsDir, "local.txt");
  fs.writeFileSync(secretFile, "TOP_SECRET_HOST_KEY", "utf8");
  fs.writeFileSync(localFile, "SAFE_LOCAL_FILE", "utf8");

  try {
    // Directory junction works unprivileged on Windows; dir symlink on POSIX
    const linkDir = path.join(wsDir, "escape_dir");
    fs.symlinkSync(outsideDir, linkDir, process.platform === "win32" ? "junction" : "dir");
    const escapedRead = readWorkspaceFileSafely(path.join(linkDir, "secret.txt"), wsDir);
    assert.equal(escapedRead.content, undefined, "Symlink/junction outside workspace must not be read");
    const safeRead = readWorkspaceFileSafely(localFile, wsDir);
    assert.equal(safeRead.content, "SAFE_LOCAL_FILE");
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }

  // P1-7 & P3-16: Split oversized line emits exactly one -32600 error without corrupting subsequent frame; null-id error ignored
  let shutdownCount = 0;
  let shutdownFinished = false;
  const input = new PassThrough();
  const output = new PassThrough();
  const server = new StdioAcpServer(
    {
      async initialize() {
        await new Promise((r) => setTimeout(r, 20));
        return {
          protocolVersion: ACP_PROTOCOL_VERSION,
          agentInfo: { name: "cap-test", version: "0.1.0" },
          agentCapabilities: {},
        };
      },
      async newSession() {
        return { sessionId: "s1" };
      },
      async prompt() {
        return { stopReason: "end_turn" };
      },
      cancel() {},
      async shutdown() {
        shutdownCount += 1;
        await new Promise((r) => setTimeout(r, 30));
        shutdownFinished = true;
      },
    },
    { input, output, maxLineBytes: 80 },
  );
  server.start();

  const frames: Record<string, unknown>[] = [];
  let outBuf = "";
  output.setEncoding("utf8");
  output.on("data", (c: string) => {
    outBuf += c;
    let nl = outBuf.indexOf("\n");
    while (nl !== -1) {
      const line = outBuf.slice(0, nl).trim();
      outBuf = outBuf.slice(nl + 1);
      if (line) frames.push(JSON.parse(line) as Record<string, unknown>);
      nl = outBuf.indexOf("\n");
    }
  });

  // Unsolicited null-id error frame -> silently ignored
  input.write('{"jsonrpc":"2.0","id":null,"error":{"code":-1,"message":"ignore"}}\n', "utf8");
  // Split 160-byte line across two chunks -> exactly 1 oversized error, followed by valid initialize + immediate half-close EOF
  input.write("a".repeat(90), "utf8");
  input.write(`${"b".repeat(70)}\n{"jsonrpc":"2.0","id":7,"method":"initialize","params":{}}\n`, "utf8");
  input.end();
  // Yield one tick so PassThrough emits queued data + EOF ("end") before concurrent stop() calls join stopPromise
  await new Promise((r) => setImmediate(r));

  // P1-2: Concurrent stop() calls must await the same shutdown promise
  await Promise.all([server.stop(), server.stop()]);
  assert.equal(shutdownCount, 1);
  assert.equal(shutdownFinished, true);
  assert.equal(frames.length, 2, `Expected [oversized error, initialize result], got ${JSON.stringify(frames)}`);
  assert.equal((frames[0]!.error as { code: number }).code, JSONRPC_INVALID_REQUEST);
  assert.equal(frames[1]!.id, 7);
  assert.equal((frames[1]!.result as { protocolVersion: number }).protocolVersion, ACP_PROTOCOL_VERSION);

  // Round 1 audit: Multi-byte UTF-8 characters split across Buffer chunks must decode cleanly without corruption
  let receivedPromptText = "";
  const utf8In = new PassThrough();
  const utf8Out = new PassThrough();
  const utf8Server = new StdioAcpServer(
    {
      async initialize() {
        return {
          protocolVersion: ACP_PROTOCOL_VERSION,
          agentInfo: { name: "utf8-test", version: "0.1.0" },
          agentCapabilities: {},
        };
      },
      async newSession() {
        return { sessionId: "s_utf8" };
      },
      async prompt(params) {
        const first = params.prompt[0];
        if (first && first.type === "text" && typeof first.text === "string") {
          receivedPromptText = first.text;
        }
        return { stopReason: "end_turn" };
      },
      cancel() {},
    },
    { input: utf8In, output: utf8Out },
  );
  utf8Server.start();
  const utf8Frames: Record<string, unknown>[] = [];
  let utf8Acc = "";
  utf8Out.setEncoding("utf8");
  utf8Out.on("data", (c: string) => {
    utf8Acc += c;
    let nl = utf8Acc.indexOf("\n");
    while (nl !== -1) {
      const line = utf8Acc.slice(0, nl).trim();
      utf8Acc = utf8Acc.slice(nl + 1);
      if (line) utf8Frames.push(JSON.parse(line) as Record<string, unknown>);
      nl = utf8Acc.indexOf("\n");
    }
  });
  const payload = Buffer.from(
    `${JSON.stringify({
      jsonrpc: "2.0",
      id: 99,
      method: "session/prompt",
      params: { sessionId: "s_utf8", prompt: [{ type: "text", text: "你好世界🚀端到端加密" }] },
    })}\n`,
    "utf8",
  );
  // Split right inside a 3-byte UTF-8 character ("你" starts with 0xE4 0xBD 0xA0)
  const splitIdx = payload.indexOf(Buffer.from("你", "utf8")) + 1;
  assert.ok(splitIdx > 1);
  utf8In.write(payload.subarray(0, splitIdx));
  utf8In.write(payload.subarray(splitIdx));
  utf8In.end();
  await new Promise((r) => setImmediate(r));
  await utf8Server.stop({ drainInFlight: true });
  assert.equal(receivedPromptText, "你好世界🚀端到端加密");
  assert.equal(utf8Frames.length, 1);
  assert.equal(utf8Frames[0]!.id, 99);

  // Round 2 audit: Trailing unterminated JSON-RPC frame (EOF without final '\n') must be flushed before stop()
  const eofIn = new PassThrough();
  const eofOut = new PassThrough();
  const eofServer = new StdioAcpServer(
    {
      async initialize() {
        return {
          protocolVersion: ACP_PROTOCOL_VERSION,
          agentInfo: { name: "eof-flush", version: "0.1.0" },
          agentCapabilities: {},
        };
      },
      async newSession() {
        return { sessionId: "s_eof" };
      },
      async prompt() {
        return { stopReason: "end_turn" };
      },
      cancel() {},
    },
    { input: eofIn, output: eofOut },
  );
  eofServer.start();
  const eofFrames: Record<string, unknown>[] = [];
  let eofAcc = "";
  eofOut.setEncoding("utf8");
  eofOut.on("data", (c: string) => {
    eofAcc += c;
    let nl = eofAcc.indexOf("\n");
    while (nl !== -1) {
      const line = eofAcc.slice(0, nl).trim();
      eofAcc = eofAcc.slice(nl + 1);
      if (line) eofFrames.push(JSON.parse(line) as Record<string, unknown>);
      nl = eofAcc.indexOf("\n");
    }
  });
  eofIn.write(JSON.stringify({ jsonrpc: "2.0", id: 101, method: "initialize", params: { protocolVersion: 1 } }), "utf8");
  eofIn.end();
  await new Promise((r) => setImmediate(r));
  await eofServer.stop({ drainInFlight: true });
  assert.equal(eofFrames.length, 1);
  assert.equal(eofFrames[0]!.id, 101);
});

test("P2 regressions: invalid JSON-RPC id (-32600), initialize protocolVersion (-32602), plan/terminal types, and extractToolMetadata realpath containment", async () => {
  const h = createStreamHarness({
    async initialize() {
      return {
        protocolVersion: ACP_PROTOCOL_VERSION,
        agentInfo: { name: "validation-test", version: "0.1.0" },
        agentCapabilities: {},
      };
    },
    async newSession() {
      return { sessionId: "s1" };
    },
    async prompt() {
      return { stopReason: "end_turn" };
    },
    cancel() {},
  });

  // Invalid request ids (boolean, null with method, float, object) must be rejected with -32600
  for (const badId of [true, null, 1.5, {}]) {
    const errP = h.nextMessage();
    h.send({ jsonrpc: "2.0", id: badId, method: "initialize", params: { protocolVersion: 1 } });
    const errMsg = await errP;
    assert.equal(errMsg.id, null);
    assert.equal((errMsg.error as { code: number }).code, JSONRPC_INVALID_REQUEST);
  }

  // Non-notification without method and invalid id must also be rejected with -32600
  const badNoMethodP = h.nextMessage();
  h.send({ jsonrpc: "2.0", id: true });
  const badNoMethod = await badNoMethodP;
  assert.equal((badNoMethod.error as { code: number }).code, JSONRPC_INVALID_REQUEST);

  // Invalid protocolVersion on initialize must be rejected with -32602
  for (const badVersion of [0, -1, 1.5, "1", null, false]) {
    const errP = h.nextMessage();
    h.send({ jsonrpc: "2.0", id: "init_bad", method: "initialize", params: { protocolVersion: badVersion } });
    const errMsg = await errP;
    assert.equal(errMsg.id, "init_bad");
    assert.equal((errMsg.error as { code: number }).code, JSONRPC_INVALID_PARAMS);
  }

  // Valid string id and positive integer protocolVersion succeed
  const okP = h.nextMessage();
  h.send({ jsonrpc: "2.0", id: "init_ok", method: "initialize", params: { protocolVersion: 1 } });
  const okMsg = await okP;
  assert.equal(okMsg.id, "init_ok");
  assert.equal((okMsg.result as { protocolVersion: number }).protocolVersion, ACP_PROTOCOL_VERSION);

  h.input.end();
  await h.server.stop({ drainInFlight: true });

  // Type & shape checks for AcpPlanSessionUpdate and AcpTerminalContent
  const planUpdate: AcpPlanSessionUpdate = {
    sessionUpdate: "plan",
    entries: [
      { content: "Inspect codebase", priority: "high", status: "completed" },
      { content: "Write tests", priority: "medium", status: "in_progress" },
    ],
  };
  const asSessionUpdate: AcpSessionUpdate = planUpdate;
  assert.equal(asSessionUpdate.sessionUpdate, "plan");
  const termContent: AcpTerminalContent = { type: "terminal", terminalId: "term_1" };
  const asToolContent: AcpToolContentItem = termContent;
  assert.equal(asToolContent.type, "terminal");

  // extractToolMetadata safeReadExisting realpath containment blocks symlink/junction escapes on disk
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-meta-realpath-"));
  const wsDir = path.join(tmpRoot, "workspace");
  const outsideDir = path.join(tmpRoot, "outside");
  fs.mkdirSync(wsDir, { recursive: true });
  fs.mkdirSync(outsideDir, { recursive: true });
  const outsideSecret = path.join(outsideDir, "secret.txt");
  const localFile = path.join(wsDir, "inside.txt");
  fs.writeFileSync(outsideSecret, "OUTSIDE_SECRET", "utf8");
  fs.writeFileSync(localFile, "LOCAL_ORIGINAL", "utf8");
  const linkDir = path.join(wsDir, "escape_dir");
  fs.symlinkSync(outsideDir, linkDir, process.platform === "win32" ? "junction" : "dir");

  try {
    let readerCalled = false;
    const escapedExisting = extractToolMetadata(
      "Write",
      { file_path: path.join(linkDir, "secret.txt"), content: "overwrite" },
      wsDir,
      () => {
        readerCalled = true;
        return "LEAKED";
      },
    );
    assert.equal(readerCalled, false, "extractToolMetadata must NOT call reader for symlinked external files");
    assert.equal(escapedExisting.diffs[0]?.oldText, undefined);

    const escapedNew = extractToolMetadata(
      "Write",
      { file_path: path.join(linkDir, "new_file.txt"), content: "create" },
      wsDir,
      () => {
        readerCalled = true;
        return "LEAKED";
      },
    );
    assert.equal(readerCalled, false, "extractToolMetadata must NOT call reader when parent symlink escapes workspace");
    assert.equal(escapedNew.diffs[0]?.oldText, undefined);

    const safeInside = extractToolMetadata(
      "Write",
      { file_path: "inside.txt", content: "updated" },
      wsDir,
      (_norm, host) => {
        readerCalled = true;
        return fs.readFileSync(host, "utf8");
      },
    );
    assert.equal(readerCalled, true);
    assert.equal(safeInside.diffs[0]?.oldText, "LOCAL_ORIGINAL");
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test("runAcpConformanceSuite auto-probes advertised capabilities, checks prompt-phase updates, prefers allow_once, and runs negative assertions", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-conf-suite-"));
  const adapterScript = path.join(tmpDir, "mock-acp.mjs");
  const logFile = path.join(tmpDir, "calls.json");

  fs.writeFileSync(
    adapterScript,
    `
import fs from "node:fs";
const calls = [];
const sessions = new Map();
let buf = "";
function send(obj) {
  process.stdout.write(JSON.stringify(obj) + "\\n");
}
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  buf += chunk;
  let nl;
  while ((nl = buf.indexOf("\\n")) !== -1) {
    const line = buf.slice(0, nl).trim();
    buf = buf.slice(nl + 1);
    if (!line) continue;
    const msg = JSON.parse(line);
    if (msg.id !== undefined && !msg.method) {
      if (msg.id === "perm_1") {
        const chosen = msg.result?.outcome?.optionId;
        calls.push("perm:" + String(chosen));
        fs.writeFileSync(${JSON.stringify(logFile)}, JSON.stringify(calls));
        send({ jsonrpc: "2.0", id: msg._promptReqId || sessions.get("s1").permReqId, result: { stopReason: "end_turn" } });
      }
      continue;
    }
    calls.push(msg.method);
    fs.writeFileSync(${JSON.stringify(logFile)}, JSON.stringify(calls));
    if (msg.method === "initialize") {
      send({
        jsonrpc: "2.0",
        id: msg.id,
        result: {
          protocolVersion: 1,
          agentInfo: { name: "mock-acp", version: "1.0.0" },
          agentCapabilities: { loadSession: true },
        },
      });
    } else if (msg.method === "session/new") {
      if (!msg.params?.cwd || !String(msg.params.cwd).trim()) {
        send({ jsonrpc: "2.0", id: msg.id, error: { code: -32602, message: "empty cwd" } });
        continue;
      }
      sessions.set("s1", { cancelReqId: null, permReqId: null });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: { sessionId: "s1", update: { sessionUpdate: "available_commands_update", availableCommands: [] } },
      });
      send({
        jsonrpc: "2.0",
        id: msg.id,
        result: {
          sessionId: "s1",
          modes: { currentModeId: "ask", availableModes: [{ id: "ask", name: "Ask" }, { id: "auto", name: "Auto" }] },
          configOptions: [{ id: "level", name: "Level", type: "select", currentValue: "low", options: [{ value: "low", name: "Low" }, { value: "high", name: "High" }] }],
        },
      });
    } else if (msg.method === "session/list") {
      send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: "s1", cwd: msg.params.cwd }] } });
    } else if (msg.method === "session/set_mode") {
      calls.push("set_mode:" + msg.params.modeId);
      fs.writeFileSync(${JSON.stringify(logFile)}, JSON.stringify(calls));
      send({ jsonrpc: "2.0", id: msg.id, result: {} });
    } else if (msg.method === "session/set_config_option") {
      calls.push("set_cfg:" + msg.params.configId + "=" + msg.params.value);
      fs.writeFileSync(${JSON.stringify(logFile)}, JSON.stringify(calls));
      send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: [] } });
    } else if (msg.method === "session/load") {
      send({ jsonrpc: "2.0", id: msg.id, result: {} });
    } else if (msg.method === "session/prompt") {
      const s = sessions.get(msg.params?.sessionId);
      if (!s) {
        send({ jsonrpc: "2.0", id: msg.id, error: { code: -32602, message: "unknown session" } });
        continue;
      }
      const txt = msg.params.prompt?.[0]?.text || "";
      if (txt === "PERM") {
        s.permReqId = msg.id;
        send({
          jsonrpc: "2.0",
          id: "perm_1",
          method: "session/request_permission",
          params: {
            sessionId: "s1",
            toolCall: { toolCallId: "tc_1", title: "Run" },
            options: [
              { optionId: "deny_opt", name: "Deny", kind: "reject_once" },
              { optionId: "allow_opt", name: "Allow", kind: "allow_once" },
            ],
          },
        });
      } else if (txt === "SLOW") {
        s.cancelReqId = msg.id;
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: { sessionId: "s1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "working" } } },
        });
      } else {
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: { sessionId: "s1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "ok" } } },
        });
        send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
      }
    } else if (msg.method === "session/cancel") {
      const s = sessions.get(msg.params?.sessionId);
      if (s && s.cancelReqId !== null) {
        const rid = s.cancelReqId;
        s.cancelReqId = null;
        send({ jsonrpc: "2.0", id: rid, result: { stopReason: "cancelled" } });
      }
    } else {
      send({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "Method not found" } });
    }
  }
});
process.stdin.on("end", () => process.exit(0));
`,
    "utf8",
  );

  try {
    const report = await runAcpConformanceSuite({
      command: process.execPath,
      args: [adapterScript],
      cwd: tmpDir,
      promptText: "HI",
      permissionPromptText: "PERM",
      cancelPromptText: "SLOW",
    });
    assert.equal(report.exitCode, 0);
    const calls = JSON.parse(fs.readFileSync(logFile, "utf8")) as string[];
    assert.ok(calls.includes("set_mode:auto"), "Expected auto-probed session/set_mode");
    assert.ok(calls.includes("set_cfg:level=high"), "Expected auto-probed session/set_config_option");
    assert.ok(calls.includes("session/load"), "Expected auto-probed session/load");
    assert.ok(calls.includes("perm:allow_opt"), "Expected default permission handler to prefer allow_once over options[0]");
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});
