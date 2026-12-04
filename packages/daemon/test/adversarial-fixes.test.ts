import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  BackendCapabilitiesSnapshot,
  EngineDescriptor,
  generateIdentityKeyPair,
  ThreadSummary,
} from "@kiteon/protocol";
import {
  AcpClient,
  AggregateConnectorSpec,
  AggregateSessionBackend,
  buildSanitizedChildEnv,
  ClientSubscriber,
  DaemonCore,
  DaemonIdentityHost,
  EngineListResult,
  acquireInstanceLock,
  KiteonSessionBackend,
  KiteonSessionRouter,
  KiteonTransportSocket,
} from "../src/index.js";
import { SandboxFsError, WorkspaceFsSandbox } from "../src/acp/fs-sandbox.js";

function makeMinimalBackend(
  id: string,
  opts: {
    threads?: ThreadSummary[];
    failListThreads?: () => Error | null;
    hangListThreads?: boolean;
    onShutdown?: () => void;
  } = {},
): KiteonSessionBackend {
  const subs = new Set<ClientSubscriber>();
  const threads = opts.threads ?? [
    {
      threadId: `${id}-t1`,
      title: `${id} thread`,
      cwd: "/repo",
      activeSegmentId: "seg-1",
      activeEngineId: `${id}-eng`,
      status: "idle",
      latestSeq: 1,
      createdAt: 1000,
      updatedAt: 2000,
    },
  ];
  const engines: EngineDescriptor[] = [
    {
      id: `${id}-eng`,
      name: `${id} Engine`,
      isDefault: true,
    },
  ];
  const caps: BackendCapabilitiesSnapshot = {
    schemaVersion: 1,
    backendId: id,
    displayName: `${id} Connector`,
    continuityMode: "headless_local",
    protocolSummary: "Test connector",
    deleteSemantics: "delete",
    capabilities: {
      compliantAccess: { level: "native" },
      sessionCrud: { level: "native" },
      turnStreaming: { level: "native" },
      losslessSync: { level: "native" },
      liveDesktopContinuity: { level: "unsupported" },
      processTransparency: { level: "native" },
      structuredDiff: { level: "native" },
      permissionApproval: { level: "native" },
      runtimeControls: { level: "native" },
      imageAttachments: { level: "unsupported" },
      historyPagination: { level: "unsupported" },
      commandsAndContext: { level: "unsupported" },
      workspaceHierarchy: { level: "unsupported" },
      crossEngineHandoff: { level: "unsupported" },
      providerUsage: { level: "unsupported" },
    },
  };
  return {
    identityStore: null as unknown as KiteonSessionBackend["identityStore"],
    issuePairingToken: () => {
      throw new Error("not used");
    },
    hasValidPairingTokenId: () => false,
    verifyAndConsumePairingProof: () => false,
    registerConnection: (sub) => subs.add(sub),
    unregisterConnection: (sub) => subs.delete(sub),
    listEngines: async (): Promise<EngineListResult> => ({ engines, defaultEngineId: engines[0]!.id }),
    probeEngineModels: async (): Promise<EngineListResult> => ({ engines, defaultEngineId: engines[0]!.id }),
    listThreads: async () => {
      if (opts.hangListThreads) {
        return new Promise<ThreadSummary[]>(() => {});
      }
      const err = opts.failListThreads?.();
      if (err) throw err;
      return threads;
    },
    createThread: async () => threads[0]!,
    renameThread: async () => threads[0]!,
    deleteThread: async (tid) => ({ deleted: true, threadId: tid }),
    switchEngine: async () => {
      throw new Error("not used");
    },
    subscribeThread: async () => {
      throw new Error("not used");
    },
    getThreadHistory: async () => {
      throw new Error("not used");
    },
    unsubscribeThread: async () => {},
    sendPrompt: async () => ({ accepted: true }),
    cancelTurn: async () => ({ cancelled: false }),
    replyPermission: async () => ({ resolved: true }),
    setMode: async () => ({ configOptions: [], availableCommands: [] }),
    setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
    getCapabilities: async () => caps,
    shutdown: async () => {
      opts.onShutdown?.();
    },
  };
}

test("P0-01 & P1-01: AggregateSessionBackend bounds hanging create/listThreads, preserves cached offline threads, transitions runtime failures offline, and recovers", async () => {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-agg-adv-"));
  try {
    const identityHost = new DaemonIdentityHost(dataDir, "Agg Test");
    let flakyShouldFail = false;
    let flakyStartCount = 0;

    const specs: AggregateConnectorSpec[] = [
      {
        connectorId: "healthy",
        displayName: "Healthy",
        continuityMode: "headless_local",
        protocolSummary: "Test",
        deleteSemantics: "delete",
        create: async () => makeMinimalBackend("healthy"),
      },
      {
        connectorId: "hanging",
        displayName: "Hanging",
        continuityMode: "headless_local",
        protocolSummary: "Test",
        deleteSemantics: "delete",
        create: () => new Promise<KiteonSessionBackend>(() => {}),
      },
      {
        connectorId: "flaky",
        displayName: "Flaky",
        continuityMode: "headless_local",
        protocolSummary: "Test",
        deleteSemantics: "delete",
        create: async () => {
          flakyStartCount += 1;
          return makeMinimalBackend("flaky", {
            failListThreads: () => (flakyShouldFail ? new Error("ECONNREFUSED upstream lost") : null),
          });
        },
      },
    ];

    const t0 = Date.now();
    const agg = await AggregateSessionBackend.create({
      identityHost,
      connectors: specs,
      slotStartTimeoutMs: 180,
      fanoutRpcTimeoutMs: 180,
      recoveryIntervalMs: 0,
    });
    try {
      assert.ok(Date.now() - t0 < 2000, "hanging connector must not block startup indefinitely");

      const initialThreads = await agg.listThreads();
      assert.equal(initialThreads.length, 2);
      assert.ok(initialThreads.some((t) => t.connectorId === "flaky"));
      assert.ok(initialThreads.some((t) => t.connectorId === "healthy"));

      const initialCaps = await agg.getCapabilities();
      assert.equal(initialCaps.connectors?.find((c) => c.connectorId === "hanging")?.status, "offline");
      assert.equal(initialCaps.connectors?.find((c) => c.connectorId === "flaky")?.status, "online");

      // Simulate runtime disconnect on flaky connector
      flakyShouldFail = true;
      const threadsDuringOutage = await agg.listThreads();
      // P0-01: cached flaky threads MUST STILL BE RETURNED while offline
      assert.equal(threadsDuringOutage.length, 2);
      assert.ok(
        threadsDuringOutage.some((t) => t.connectorId === "flaky" && t.threadId === "kconn::flaky::flaky-t1"),
        "offline connector's cached threads must remain present in listThreads",
      );

      // P1-01: runtime transport failure must transition flaky slot online -> offline
      const capsDuringOutage = await agg.getCapabilities();
      assert.equal(capsDuringOutage.connectors?.find((c) => c.connectorId === "flaky")?.status, "offline");

      // Attempting a write RPC on the offline thread fails cleanly with CONNECTOR_OFFLINE
      await assert.rejects(
        () => agg.sendPrompt("kconn::flaky::flaky-t1", "hi"),
        (err: { code?: string }) => err.code === "CONNECTOR_OFFLINE",
      );

      // Subsequent listThreads while already offline STILL returns cached threads
      const threadsWhileOffline = await agg.listThreads();
      assert.ok(threadsWhileOffline.some((t) => t.threadId === "kconn::flaky::flaky-t1"));

      // Recovery re-mounts flaky connector even while hanging connector stays wedged
      flakyShouldFail = false;
      await agg.retryOfflineConnectors();
      assert.equal(flakyStartCount, 2);
      const capsAfterRecovery = await agg.getCapabilities();
      assert.equal(capsAfterRecovery.connectors?.find((c) => c.connectorId === "flaky")?.status, "online");
    } finally {
      await agg.shutdown();
    }
  } finally {
    fs.rmSync(dataDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 50 });
  }
});

test("P1-02: silent unauthenticated relay sockets are evicted oldest-first and cannot starve legitimate handshakes", async () => {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-router-adv-"));
  try {
    const core = new DaemonCore({ dataDir, daemonName: "Router Test" });
    const router = new KiteonSessionRouter(core, {
      maxPendingHandshakes: 6,
      maxPendingRelayHandshakes: 4,
      maxRelayHandshakesPerMinute: 10,
      preHelloTimeoutMs: 5_000,
    });
    const closedSockets: number[] = [];
    const makeMockSock = (idx: number): KiteonTransportSocket & { emitText: (t: string) => void } => {
      let open = true;
      let closed = false;
      let msgHandler: ((t: string) => void) | null = null;
      const closeHandlers: Array<() => void> = [];
      return {
        get isOpen() {
          return open;
        },
        get isClosed() {
          return closed;
        },
        get bufferedAmount() {
          return 0;
        },
        sendText() {},
        close() {
          if (closed) return;
          open = false;
          closed = true;
          closedSockets.push(idx);
          for (const h of closeHandlers) h();
        },
        terminate() {
          this.close();
        },
        onMessage(h) {
          msgHandler = h;
        },
        onClose(h) {
          closeHandlers.push(h);
        },
        onError() {},
        emitText(t: string) {
          msgHandler?.(t);
        },
      };
    };

    try {
      // Open 8 silent relay sockets (2x maxPendingRelayHandshakes=4)
      const silentSocks: Array<ReturnType<typeof makeMockSock>> = [];
      for (let i = 0; i < 8; i += 1) {
        const s = makeMockSock(i);
        silentSocks.push(s);
        router.handleConnection(s, "relay", { isRelay: true });
      }
      // Oldest 4 silent sockets should have been evicted to stay within limit
      assert.deepEqual(closedSockets.slice(0, 4), [0, 1, 2, 3]);

      // A 9th socket (legitimate client) must NOT be rejected with 1013 rate-limit
      let sentFrames: string[] = [];
      const realSock: KiteonTransportSocket & { emitText: (t: string) => void } = {
        ...makeMockSock(99),
        sendText(d: string) {
          sentFrames.push(d);
        },
      };
      router.handleConnection(realSock, "relay", { isRelay: true });
      assert.equal(realSock.isClosed, false, "legitimate relay client must be admitted by evicting silent socket");
      assert.equal(sentFrames.length, 0, "must not immediately emit UNAUTHORIZED rate-limit error");
    } finally {
      router.closeAll();
      await core.shutdown();
    }
  } finally {
    fs.rmSync(dataDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 50 });
  }
});

test("P1-05: acquireInstanceLock waits for slow startup consolePort publication and reclaims stale lock pointing at unrelated HTTP service", async () => {
  const lockDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-lock-adv-"));
  const unrelatedServer = http.createServer((_req, res) => {
    res.writeHead(404, { "content-type": "text/plain" });
    res.end("Not Kiteon");
  });
  await new Promise<void>((resolve) => unrelatedServer.listen(0, "127.0.0.1", resolve));
  const unrelatedPort = (unrelatedServer.address() as { port: number }).port;

  try {
    // Case 1: Stale lock (>5s old) with recycled live PID pointing at unrelated 404 server is reclaimed
    const staleLockPath = path.join(lockDir, "daemon.lock.json");
    fs.writeFileSync(
      staleLockPath,
      JSON.stringify({
        version: 1,
        pid: 999999,
        startedAt: Date.now() - 15_000,
        consolePort: unrelatedPort,
        wsPort: 8765,
        ipcSecret: "stale-secret-0123456789abcdef",
      }),
      "utf8",
    );
    const reclaimed = await acquireInstanceLock(lockDir, {
      isAliveFn: (pid) => pid === 999999,
    });
    assert.equal(reclaimed.acquired, true, "stale lock pointing to unrelated 404 HTTP service must be reclaimed");
    if (reclaimed.acquired) {
      reclaimed.handle.release();
    }

    // Case 2: Slow-starting first instance publishes consolePort after 1.8s (> old 1.5s cap)
    const firstLockPath = path.join(lockDir, "daemon.lock.json");
    const secret = "fresh-secret-0123456789abcdef";
    const startTs = Date.now();
    fs.writeFileSync(
      firstLockPath,
      JSON.stringify({
        version: 1,
        pid: 888888,
        startedAt: startTs,
        consolePort: 0,
        wsPort: 0,
        ipcSecret: secret,
      }),
      "utf8",
    );
    const publishTimer = setTimeout(() => {
      fs.writeFileSync(
        firstLockPath,
        JSON.stringify({
          version: 1,
          pid: 888888,
          startedAt: startTs,
          consolePort: 45678,
          wsPort: 8765,
          ipcSecret: secret,
        }),
        "utf8",
      );
    }, 1800);
    try {
      const second = await acquireInstanceLock(lockDir, {
        startupWaitMaxMs: 4_000,
        isAliveFn: (pid) => pid === 888888,
        focusFn: async (port, s) => (port === 45678 && s === secret ? "focused" : "failed"),
      });
      assert.equal(second.acquired, false);
      assert.equal(second.focusedExisting, true, "must wait >1.5s for slow startup consolePort and focus cleanly");
    } finally {
      clearTimeout(publishTimer);
    }
  } finally {
    await new Promise<void>((resolve) => unrelatedServer.close(() => resolve()));
    fs.rmSync(lockDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 50 });
  }
});

test("P1-06 & P1-09: AcpClient refreshes session/prompt timeout on session/update & permission waits, and strips daemon secrets from child env", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-acp-adv-"));
  const fakeScript = path.join(tmpDir, "fake-agent.mjs");
  fs.writeFileSync(
    fakeScript,
    `
import readline from "node:readline";
const rl = readline.createInterface({ input: process.stdin });
function send(obj) { process.stdout.write(JSON.stringify(obj) + "\\n"); }
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, envCheck: {
      relay: process.env.KITEON_RELAY_TOKEN ?? null,
      paseo: process.env.PASEO_PASSWORD ?? null,
      opencode: process.env.OPENCODE_SERVER_PASSWORD ?? null,
      qwen: process.env.QWEN_SERVER_TOKEN ?? null,
      relayAccess: process.env.RELAY_ACCESS_TOKEN ?? null,
      safeUserVar: process.env.SAFE_USER_VAR ?? null,
    }}});
    return;
  }
  if (msg.method === "session/new") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: "s1" }});
    return;
  }
  if (msg.method === "session/prompt") {
    const text = msg.params?.prompt?.[0]?.text ?? "";
    if (text === "stream") {
      let ticks = 0;
      const iv = setInterval(() => {
        ticks += 1;
        send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: "s1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "x" } } } });
        if (ticks >= 5) {
          clearInterval(iv);
          send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" }});
        }
      }, 90);
      return;
    }
    if (text === "perm") {
      send({ jsonrpc: "2.0", id: 9001, method: "session/request_permission", params: { sessionId: "s1", options: [{ optionId: "ok", name: "Allow", kind: "allow_once" }] }});
      globalThis.__pendingPromptId = msg.id;
      return;
    }
    if (text === "hang") {
      return;
    }
  }
  if (msg.id === 9001 && globalThis.__pendingPromptId) {
    const pid = globalThis.__pendingPromptId;
    globalThis.__pendingPromptId = null;
    send({ jsonrpc: "2.0", id: pid, result: { stopReason: "end_turn" }});
  }
});
`,
    "utf8",
  );

  // Unit check for buildSanitizedChildEnv
  const sanitized = buildSanitizedChildEnv({
    PATH: "/usr/bin",
    KITEON_RELAY_TOKEN: "secret-relay",
    RELAY_ACCESS_TOKEN: "secret-access",
    PASEO_PASSWORD: "secret-paseo",
    OPENCODE_SERVER_PASSWORD: "secret-oc",
    OPENCODE_SERVER_USERNAME: "user-oc",
    QWEN_SERVER_TOKEN: "secret-qwen",
    KITEON_IPC_SECRET: "secret-ipc",
    KITEON_CUSTOM_INTERNAL: "secret-internal",
    SAFE_USER_VAR: "keep-me",
  });
  assert.equal(sanitized.KITEON_RELAY_TOKEN, undefined);
  assert.equal(sanitized.RELAY_ACCESS_TOKEN, undefined);
  assert.equal(sanitized.PASEO_PASSWORD, undefined);
  assert.equal(sanitized.OPENCODE_SERVER_PASSWORD, undefined);
  assert.equal(sanitized.OPENCODE_SERVER_USERNAME, undefined);
  assert.equal(sanitized.QWEN_SERVER_TOKEN, undefined);
  assert.equal(sanitized.KITEON_IPC_SECRET, undefined);
  assert.equal(sanitized.KITEON_CUSTOM_INTERNAL, undefined);
  assert.equal(sanitized.SAFE_USER_VAR, "keep-me");

  const prevEnv = {
    KITEON_RELAY_TOKEN: process.env.KITEON_RELAY_TOKEN,
    PASEO_PASSWORD: process.env.PASEO_PASSWORD,
    OPENCODE_SERVER_PASSWORD: process.env.OPENCODE_SERVER_PASSWORD,
    QWEN_SERVER_TOKEN: process.env.QWEN_SERVER_TOKEN,
    RELAY_ACCESS_TOKEN: process.env.RELAY_ACCESS_TOKEN,
    SAFE_USER_VAR: process.env.SAFE_USER_VAR,
  };
  process.env.KITEON_RELAY_TOKEN = "leak-relay";
  process.env.PASEO_PASSWORD = "leak-paseo";
  process.env.OPENCODE_SERVER_PASSWORD = "leak-oc";
  process.env.QWEN_SERVER_TOKEN = "leak-qwen";
  process.env.RELAY_ACCESS_TOKEN = "leak-access";
  process.env.SAFE_USER_VAR = "ok-user-var";

  const client = new AcpClient(
    {
      id: "fake",
      command: process.execPath,
      args: [fakeScript],
      promptTimeoutMs: 250,
    },
    tmpDir,
  );
  client.setPermissionHandler(async () => {
    await new Promise((r) => setTimeout(r, 420));
    return { outcome: "selected", optionId: "ok" };
  });

  try {
    const initRes = await client.initialize();
    const envCheck = initRes.envCheck as Record<string, string | null>;
    assert.equal(envCheck.relay, null);
    assert.equal(envCheck.paseo, null);
    assert.equal(envCheck.opencode, null);
    assert.equal(envCheck.qwen, null);
    assert.equal(envCheck.relayAccess, null);
    assert.equal(envCheck.safeUserVar, "ok-user-var");

    await client.newSession(tmpDir);

    // 1. Streaming updates every 90ms for ~450ms (> 250ms timeout) must succeed
    const streamRes = await client.prompt("s1", "stream");
    assert.equal(streamRes.stopReason, "end_turn");

    // 2. Permission approval taking 420ms (> 250ms timeout) must pause inactivity timer and succeed
    const permRes = await client.prompt("s1", "perm");
    assert.equal(permRes.stopReason, "end_turn");

    // 3. Truly silent hang still times out cleanly
    await assert.rejects(() => client.prompt("s1", "hang"), /ACP RPC timeout/);
  } finally {
    await client.close();
    for (const [k, v] of Object.entries(prevEnv)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
    fs.rmSync(tmpDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 50 });
  }
});

test("P1-07 & P1-08: WorkspaceFsSandbox supports Gate 0 Windows paths and junction workspaces while blocking .git submodules, worktrees, bare repos, and .git junctions", () => {
  const baseDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-fs-adv-"));
  try {
    const realWs = path.join(baseDir, "real-ws");
    const outsideDir = path.join(baseDir, "outside");
    fs.mkdirSync(path.join(realWs, "src"), { recursive: true });
    fs.mkdirSync(outsideDir, { recursive: true });
    fs.writeFileSync(path.join(realWs, "src", "hello.txt"), "hello world", "utf8");
    fs.writeFileSync(path.join(outsideDir, "secret.txt"), "secret", "utf8");

    // 1. Gate 0 Windows path forms (run on Windows where drive letters exist)
    if (process.platform === "win32") {
      const sandbox = new WorkspaceFsSandbox({ workspaceRootHost: realWs, platform: "win32" });
      const targetWin = path.join(realWs, "src", "hello.txt");
      const targetSlash = targetWin.replace(/\\/g, "/"); // C:/...
      const variants = [
        `/${targetSlash}`, // /C:/...
        `//${targetSlash}`, // //C:/...
        `\\${targetWin}`, // \C:\...
        `\\\\?\\${targetWin}`, // \\?\C:\...
        `file:///${targetSlash}`, // file:///C:/...
      ];
      for (const v of variants) {
        const res = sandbox.readTextFile(v);
        assert.equal(res.content, "hello world", `expected Gate 0 variant to succeed: ${v}`);
      }
      // Still reject UNC, device, ADS, remote file URI, relative
      assert.throws(() => sandbox.readTextFile("\\\\server\\share\\file.txt"), SandboxFsError);
      assert.throws(() => sandbox.readTextFile("\\/server\\share\\file.txt"), SandboxFsError);
      assert.throws(() => sandbox.readTextFile("file://evil/share/file.txt"), SandboxFsError);
      assert.throws(() => sandbox.readTextFile("\\\\.\\PhysicalDrive0"), SandboxFsError);
      assert.throws(() => sandbox.readTextFile(`/${targetSlash}:ads`), SandboxFsError);
      assert.throws(() => sandbox.readTextFile(`${targetWin}::$DATA`), SandboxFsError);
    }

    // 2. Junction / symlinked workspace root works while internal symlink escape stays blocked
    const linkWs = path.join(baseDir, "junction-ws");
    fs.symlinkSync(realWs, linkWs, process.platform === "win32" ? "junction" : "dir");
    const linkSandbox = new WorkspaceFsSandbox({ workspaceRootHost: linkWs });
    const readViaLink = linkSandbox.readTextFile(path.join(linkWs, "src", "hello.txt"));
    assert.equal(readViaLink.content, "hello world");
    const writeViaLink = linkSandbox.commitWriteTextFile(path.join(linkWs, "src", "new.txt"), "ok");
    assert.equal(fs.readFileSync(writeViaLink.hostPath, "utf8"), "ok");

    const escapeLink = path.join(realWs, "escape-dir");
    fs.symlinkSync(outsideDir, escapeLink, process.platform === "win32" ? "junction" : "dir");
    assert.throws(() => linkSandbox.readTextFile(path.join(linkWs, "escape-dir", "secret.txt")), SandboxFsError);

    // 3. P1-08: .git submodule hooks, worktrees, HEAD, refs, and .git directory junction bypass
    fs.mkdirSync(path.join(realWs, ".git-real", "hooks"), { recursive: true });
    fs.writeFileSync(path.join(realWs, ".git-real", "config"), "[core]\n", "utf8");
    fs.symlinkSync(
      path.join(realWs, ".git-real"),
      path.join(realWs, ".git"),
      process.platform === "win32" ? "junction" : "dir",
    );
    // Access through `.git` junction must be blocked even though realpath is `.git-real/...`
    assert.throws(() => linkSandbox.readTextFile(path.join(linkWs, ".git", "config")), SandboxFsError);
    assert.throws(
      () => linkSandbox.resolveWritePath(path.join(linkWs, ".git", "hooks", "pre-commit")),
      SandboxFsError,
    );
    assert.throws(
      () => linkSandbox.resolveWritePath(path.join(linkWs, ".git", "modules", "sub", "hooks", "pre-commit")),
      SandboxFsError,
    );
    assert.throws(
      () => linkSandbox.resolveWritePath(path.join(linkWs, ".git", "worktrees", "wt1", "config")),
      SandboxFsError,
    );
    assert.throws(() => linkSandbox.resolveWritePath(path.join(linkWs, ".git", "HEAD")), SandboxFsError);

    // 4. Worktree `.git` regular file cannot be overwritten
    const wtWs = path.join(baseDir, "wt-ws");
    fs.mkdirSync(wtWs, { recursive: true });
    fs.writeFileSync(path.join(wtWs, ".git"), "gitdir: ../real/.git/worktrees/wt\n", "utf8");
    const wtSandbox = new WorkspaceFsSandbox({ workspaceRootHost: wtWs });
    assert.throws(() => wtSandbox.resolveWritePath(path.join(wtWs, ".git")), SandboxFsError);

    // 5. Bare git repository root protects top-level config, hooks, HEAD, refs
    const bareWs = path.join(baseDir, "bare.git");
    fs.mkdirSync(path.join(bareWs, "objects"), { recursive: true });
    fs.mkdirSync(path.join(bareWs, "refs"), { recursive: true });
    fs.mkdirSync(path.join(bareWs, "hooks"), { recursive: true });
    fs.writeFileSync(path.join(bareWs, "HEAD"), "ref: refs/heads/main\n", "utf8");
    fs.writeFileSync(path.join(bareWs, "config"), "[core]\n\tbare = true\n", "utf8");
    const bareSandbox = new WorkspaceFsSandbox({ workspaceRootHost: bareWs });
    assert.throws(() => bareSandbox.readTextFile(path.join(bareWs, "config")), SandboxFsError);
    assert.throws(() => bareSandbox.resolveWritePath(path.join(bareWs, "hooks", "pre-receive")), SandboxFsError);
    assert.throws(() => bareSandbox.resolveWritePath(path.join(bareWs, "HEAD")), SandboxFsError);
  } finally {
    fs.rmSync(baseDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 50 });
  }
});
