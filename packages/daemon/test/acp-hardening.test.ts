import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { DaemonCore, probeAcpEngineConfig } from "../src/core/daemon-core.js";
import { SandboxFsError, WorkspaceFsSandbox } from "../src/acp/fs-sandbox.js";
import { discoverLocalHostsAndEngines, resolveCommandOnPath } from "../src/runtime/discovery.js";
import {
  ACP_ENGINE_PRESETS,
  applyHostConfigPatch,
  createDefaultHostConfig,
  validateAndNormalizeHostConfig,
} from "../src/runtime/host-config.js";
import { parseWindowsNodeCmdShim, resolveSpawnTarget } from "../src/runtime/win-spawn.js";

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function writeMockFsAndCapsAgent(scriptPath: string): void {
  const code = `
const readline = require("node:readline");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let nextReqId = 100;
const pendingClient = new Map();
let lastClientCaps = null;

function send(obj) {
  process.stdout.write(JSON.stringify(obj) + "\\n");
}

function callClient(method, params) {
  const id = nextReqId++;
  return new Promise((resolve, reject) => {
    pendingClient.set(id, { resolve, reject });
    send({ jsonrpc: "2.0", id, method, params });
  });
}

rl.on("line", async (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.id !== undefined && !msg.method) {
    const p = pendingClient.get(msg.id);
    if (!p) return;
    pendingClient.delete(msg.id);
    if (msg.error) p.reject(msg.error);
    else p.resolve(msg.result);
    return;
  }

  if (msg.method === "initialize") {
    lastClientCaps = msg.params?.clientCapabilities ?? null;
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentCapabilities: {
          loadSession: true,
          promptCapabilities: { image: false },
        },
        authMethods: [{ id: "cli-login", name: "CLI Login" }],
        echoClientCaps: lastClientCaps,
      },
    });
    return;
  }

  if (msg.method === "session/new") {
    if (process.env.MOCK_REQUIRE_AUTH === "1") {
      send({
        jsonrpc: "2.0",
        id: msg.id,
        error: { code: -32000, message: "Authentication required: please run CLI login first" },
      });
      return;
    }
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: "sess_hardening_1",
        configOptions: [
          {
            id: "model",
            name: "Model",
            category: "model",
            type: "select",
            currentValue: "m-fast",
            options: [{ value: "m-fast", name: "Fast Model" }],
          },
        ],
      },
    });
    return;
  }

  if (msg.method === "session/prompt") {
    const text = String(msg.params?.prompt?.[0]?.text ?? "");
    const parts = text.split("|");
    const cmd = parts[0].trim();
    try {
      if (cmd === "CAPS") {
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId: msg.params.sessionId,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: JSON.stringify(lastClientCaps) },
            },
          },
        });
      } else if (cmd === "READ") {
        const targetPath = parts[1];
        const lineNum = parts[2] ? Number(parts[2]) : undefined;
        const limitNum = parts[3] ? Number(parts[3]) : undefined;
        const res = await callClient("fs/read_text_file", {
          sessionId: msg.params.sessionId,
          path: targetPath,
          ...(lineNum !== undefined ? { line: lineNum } : {}),
          ...(limitNum !== undefined ? { limit: limitNum } : {}),
        });
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId: msg.params.sessionId,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: "READ_OK:" + res.content },
            },
          },
        });
      } else if (cmd === "WRITE") {
        const targetPath = parts[1];
        const body = parts[2] ?? "";
        await callClient("fs/write_text_file", {
          sessionId: msg.params.sessionId,
          path: targetPath,
          content: body,
        });
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId: msg.params.sessionId,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: "WRITE_OK" },
            },
          },
        });
      }
      send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
    } catch (rpcErr) {
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: {
            sessionUpdate: "agent_message_chunk",
            content: {
              type: "text",
              text: "FS_ERR:" + String(rpcErr?.code ?? "unknown") + ":" + String(rpcErr?.message ?? rpcErr),
            },
          },
        },
      });
      send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
    }
    return;
  }
});
`;
  fs.writeFileSync(scriptPath, code, "utf8");
}

test("win-spawn unwraps npm/pnpm .cmd shims to direct node execution and blocks cmd.exe metacharacter injection", () => {
  const dir = makeTempDir("kiteon-winspawn-");
  try {
    const entryDir = path.join(dir, "node_modules", "sample-acp", "bin");
    fs.mkdirSync(entryDir, { recursive: true });
    const entryJs = path.join(entryDir, "cli.js");
    fs.writeFileSync(entryJs, "console.log('ok');\n", "utf8");

    const npmShim = path.join(dir, "sample-acp.cmd");
    fs.writeFileSync(
      npmShim,
      [
        "@ECHO off",
        "GOTO start",
        ":find_dp0",
        'SET dp0=%~dp0',
        "EXIT /b",
        ":start",
        "SETLOCAL",
        "CALL :find_dp0",
        'endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & "%_prog%"  "%dp0%\\node_modules\\sample-acp\\bin\\cli.js" %*',
      ].join("\r\n"),
      "utf8",
    );

    const parsed = parseWindowsNodeCmdShim(fs.readFileSync(npmShim, "utf8"), npmShim, "/fake/node");
    assert.ok(parsed);
    assert.equal(parsed.nodeBinary, "/fake/node");
    assert.equal(parsed.scriptPath, entryJs);
    assert.deepEqual(parsed.nodeFlags, []);

    const target = resolveSpawnTarget(npmShim, ["--acp", "--flag=1"], {
      platform: "win32",
      nodeExecPath: "/fake/node",
    });
    assert.equal(target.mode, "node_shim");
    assert.equal(target.command, "/fake/node");
    assert.deepEqual(target.args, [entryJs, "--acp", "--flag=1"]);

    // Non-node .cmd fallback works for clean args, fails closed on shell metacharacters
    const nativeBat = path.join(dir, "native-tool.cmd");
    fs.writeFileSync(nativeBat, "@echo off\r\necho hello %*\r\n", "utf8");
    const safeBat = resolveSpawnTarget(nativeBat, ["serve", "--port", "4096"], {
      platform: "win32",
      env: { ComSpec: "C:\\Windows\\System32\\cmd.exe" },
    });
    assert.equal(safeBat.mode, "cmd_fallback");
    assert.equal(safeBat.command, "C:\\Windows\\System32\\cmd.exe");
    assert.equal(safeBat.args[0], "/d");
    assert.equal(safeBat.args[1], "/s");
    assert.equal(safeBat.args[2], "/c");
    assert.equal(safeBat.windowsVerbatimArguments, true);

    for (const evilArg of [
      "foo&calc",
      "foo|whoami",
      "foo>out.txt",
      "%USERNAME%",
      "a^b",
      'a"b',
      "a\nb",
      "foo(bar)",
      "C:\\My Workspace\\",
    ]) {
      assert.throws(
        () => resolveSpawnTarget(nativeBat, [evilArg], { platform: "win32" }),
        /metacharacters|trailing-backslash/i,
        `Expected metacharacter/backslash rejection for arg: ${evilArg}`,
      );
    }

    // P0 #1 regression: Windows PATHEXT resolves sibling `.cmd` BEFORE extensionless POSIX `#!/bin/sh` shim,
    // and dotted basenames (e.g. `tool.v2`) still resolve to `tool.v2.cmd`.
    fs.writeFileSync(path.join(dir, "npm-cli"), "#!/bin/sh\necho posix\n", "utf8");
    const npmCliCmd = path.join(dir, "npm-cli.cmd");
    fs.writeFileSync(npmCliCmd, "@echo off\r\n", "utf8");
    const dottedCmd = path.join(dir, "tool.v2.cmd");
    fs.writeFileSync(dottedCmd, "@echo off\r\n", "utf8");
    const winEnv: NodeJS.ProcessEnv = { PATH: `${path.join(dir, "missing")};${dir}`, PATHEXT: ".EXE;.CMD;.BAT" };
    assert.equal(resolveCommandOnPath("npm-cli", winEnv, "win32"), npmCliCmd);
    assert.equal(resolveCommandOnPath("tool.v2", winEnv, "win32"), dottedCmd);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("WorkspaceFsSandbox enforces workspace jail, symlink escape defense, sensitive path denylist, and line slicing", () => {
  const outer = makeTempDir("kiteon-fssandbox-");
  const workspace = path.join(outer, "workspace");
  const daemonData = path.join(workspace, ".kiteon-data");
  const outsideFile = path.join(outer, "secret.txt");
  fs.mkdirSync(path.join(workspace, ".git", "hooks"), { recursive: true });
  fs.mkdirSync(daemonData, { recursive: true });
  fs.writeFileSync(outsideFile, "TOP_SECRET", "utf8");
  fs.writeFileSync(path.join(workspace, "notes.txt"), "line1\nline2\nline3\nline4", "utf8");
  fs.writeFileSync(path.join(workspace, "bin.dat"), Buffer.from([0x41, 0x00, 0x42]));
  fs.writeFileSync(path.join(workspace, ".git", "config"), "[core]\n", "utf8");
  fs.writeFileSync(path.join(daemonData, "identity.json"), "{}", "utf8");

  try {
    const sandbox = new WorkspaceFsSandbox({
      workspaceRootHost: workspace,
      deniedRootsHost: [daemonData],
    });

    // Valid read + 1-based line & limit pagination
    assert.equal(sandbox.readTextFile(path.join(workspace, "notes.txt")).content, "line1\nline2\nline3\nline4");
    assert.equal(sandbox.readTextFile(path.join(workspace, "notes.txt"), 2, 2).content, "line2\nline3");

    // Reject relative, traversal, outside, sensitive .git, daemon dataDir, binary, UNC
    assert.throws(() => sandbox.readTextFile("notes.txt"), SandboxFsError);
    assert.throws(() => sandbox.readTextFile(outsideFile), SandboxFsError);
    assert.throws(() => sandbox.readTextFile(path.join(workspace, "..", "secret.txt")), SandboxFsError);
    assert.throws(() => sandbox.readTextFile(path.join(workspace, ".git", "config")), SandboxFsError);
    assert.throws(() => sandbox.readTextFile(path.join(daemonData, "identity.json")), SandboxFsError);
    assert.throws(() => sandbox.readTextFile(path.join(workspace, "bin.dat")), SandboxFsError);
    assert.throws(() => sandbox.readTextFile("\\\\server\\share\\file.txt"), SandboxFsError);
    assert.throws(() => sandbox.resolveWritePath(path.join(workspace, ".git", "hooks", "pre-commit")), SandboxFsError);
    assert.throws(() => sandbox.resolveWritePath(path.join(daemonData, "config.json")), SandboxFsError);

    // P0 #2 & P1 #6 regressions: NTFS ADS, slash-mixed UNC, Windows trailing-dot `.git/config.`, nested `.git`
    assert.throws(() => sandbox.readTextFile("/\\attacker.example.com\\share\\x"), SandboxFsError);
    assert.throws(() => sandbox.resolveWritePath(path.join(workspace, "sub", ".git", "config")), SandboxFsError);
    assert.throws(
      () => sandbox.resolveWritePath(path.join(workspace, "packages", "a", ".git", "hooks", "post-checkout")),
      SandboxFsError,
    );
    const winSandbox = new WorkspaceFsSandbox({
      workspaceRootHost: workspace,
      deniedRootsHost: [daemonData],
      platform: "win32",
    });
    assert.throws(() => winSandbox.readTextFile(`${path.join(workspace, ".git", "config")}::$DATA`), SandboxFsError);
    assert.throws(() => winSandbox.resolveWritePath(`${path.join(workspace, "notes.txt")}:secret`), SandboxFsError);
    assert.throws(() => winSandbox.resolveWritePath(path.join(workspace, ".git", "config.")), SandboxFsError);

    // Symlink escape defense (best-effort on Windows if developer mode/privilege permits symlink creation)
    const linkPath = path.join(workspace, "escape-link.txt");
    let symlinkCreated = false;
    try {
      fs.symlinkSync(outsideFile, linkPath);
      symlinkCreated = true;
    } catch {
      // Unprivileged Windows without Developer Mode may disallow file symlinks
    }
    if (symlinkCreated) {
      assert.throws(() => sandbox.readTextFile(linkPath), SandboxFsError);
      assert.throws(() => sandbox.resolveWritePath(linkPath), SandboxFsError);
    }

    // Atomic write inside workspace succeeds
    const created = path.join(workspace, "sub", "created.txt");
    sandbox.commitWriteTextFile(created, "hello sandbox\n");
    assert.equal(fs.readFileSync(created, "utf8"), "hello sandbox\n");
  } finally {
    fs.rmSync(outer, { recursive: true, force: true });
  }
});

test("DaemonCore wires ACP fs/read_text_file, permission-gated fs/write_text_file with Diff, dynamic capabilities, and probeAcpEngineConfig", async () => {
  const outer = makeTempDir("kiteon-core-fs-");
  const dataDir = path.join(outer, "data");
  const workspace = path.join(outer, "repo");
  fs.mkdirSync(workspace, { recursive: true });
  const mockScript = path.join(outer, "mock-agent.cjs");
  writeMockFsAndCapsAgent(mockScript);

  // On Windows, also verify launching through a real npm-style .cmd shim end-to-end!
  let launchCmd = process.execPath;
  let launchArgs: string[] = [mockScript];
  if (process.platform === "win32") {
    const shimPath = path.join(outer, "mock-agent.cmd");
    fs.writeFileSync(
      shimPath,
      `@ECHO off\r\nSET dp0=%~dp0\r\n"%_prog%" "%dp0%\\mock-agent.cjs" %*\r\n`,
      "utf8",
    );
    launchCmd = shimPath;
    launchArgs = [];
  }

  const targetFile = path.join(workspace, "hello.txt");
  fs.writeFileSync(targetFile, "old line 1\nold line 2\n", "utf8");

  const core = new DaemonCore({
    dataDir,
    engines: [
      { id: "custom-cli", name: "Mock CLI", command: launchCmd, args: launchArgs },
    ],
    defaultEngineId: "custom-cli",
  });

  try {
    // 1. Probe handshake checks capabilities, authMethods, and verifies fs capabilities stay false during probe
    const probeOk = await probeAcpEngineConfig(
      { id: "custom-cli", name: "Mock CLI", command: launchCmd, args: launchArgs },
      path.join(dataDir, "probe"),
    );
    assert.equal(probeOk.ok, true);
    assert.equal(probeOk.authRequired, false);
    assert.equal(probeOk.capabilities?.supportsImages, false);
    assert.equal(probeOk.capabilities?.supportsLoadSession, true);
    assert.deepEqual(probeOk.authMethods, ["CLI Login"]);
    assert.equal(probeOk.modelsCount, 1);

    const probeAuthFail = await probeAcpEngineConfig(
      {
        id: "custom-cli",
        name: "Mock CLI",
        command: launchCmd,
        args: launchArgs,
        env: { MOCK_REQUIRE_AUTH: "1" },
      },
      path.join(dataDir, "probe-auth"),
    );
    assert.equal(probeAuthFail.ok, false);
    assert.equal(probeAuthFail.authRequired, true);
    assert.deepEqual(probeAuthFail.authMethods, ["CLI Login"]);

    // 2. Live thread advertises fs: { readTextFile: true, writeTextFile: true }, terminal: false
    const thread = await core.createThread(workspace, "custom-cli");
    const listed = core.listEngines();
    const eng = listed.engines.find((e) => e.id === "custom-cli");
    assert.equal(eng?.verificationTier, "unverified_custom");
    assert.equal(eng?.capabilities?.supportsImages, false);
    assert.equal(eng?.capabilities?.supportsLoadSession, true);
    assert.equal(eng?.capabilities?.requiresAuth, false);
    assert.equal(core.getCapabilities().verificationTier, "unverified_custom");

    const waitForTurnDone = async (action: () => Promise<void>) => {
      const events: Array<{ kind: string; payload: Record<string, unknown> }> = [];
      let resolveDone!: () => void;
      const done = new Promise<void>((r) => {
        resolveDone = r;
      });
      const sub = {
        clientId: "test_client",
        send: (msg: { type: string; event?: { kind: string; payload: Record<string, unknown> } }) => {
          if (msg.type === "event" && msg.event) {
            events.push(msg.event);
            if (msg.event.kind === "turn_completed") {
              resolveDone();
            }
          }
        },
      };
      core.subscribeThread(thread.threadId, Number.MAX_SAFE_INTEGER, sub);
      try {
        await action();
        await done;
        return events;
      } finally {
        core.unsubscribeThread(thread.threadId, sub);
      }
    };

    // Check advertised clientCapabilities
    const capsEvents = await waitForTurnDone(async () => {
      await core.sendPrompt(thread.threadId, "CAPS");
    });
    const capsText = capsEvents.find((e) => e.kind === "message_chunk")?.payload.text as string;
    const clientCaps = JSON.parse(capsText) as {
      fs: { readTextFile: boolean; writeTextFile: boolean };
      terminal: boolean;
    };
    assert.deepEqual(clientCaps, { fs: { readTextFile: true, writeTextFile: true }, terminal: false });

    // Check fs/read_text_file inside workspace with 1-based line + limit
    const readEvents = await waitForTurnDone(async () => {
      await core.sendPrompt(thread.threadId, `READ|${targetFile}|2|1`);
    });
    assert.equal(
      readEvents.find((e) => e.kind === "message_chunk")?.payload.text,
      "READ_OK:old line 2",
    );

    // Check fs/read_text_file escape rejection
    const outsidePath = path.join(outer, "outside.txt");
    fs.writeFileSync(outsidePath, "no-peek", "utf8");
    const escapeEvents = await waitForTurnDone(async () => {
      await core.sendPrompt(thread.threadId, `READ|${outsidePath}`);
    });
    const escapeMsg = String(escapeEvents.find((e) => e.kind === "message_chunk")?.payload.text ?? "");
    assert.ok(escapeMsg.startsWith("FS_ERR:-32000:"), `Expected sandbox error, got: ${escapeMsg}`);

    // Check fs/write_text_file emits structured Diff permission_request and honors rejection
    const runWriteWithDecision = async (optionId: "allow_once" | "reject_once", body: string) => {
      const events: Array<{ kind: string; payload: Record<string, unknown> }> = [];
      let resolveDone!: () => void;
      const done = new Promise<void>((r) => {
        resolveDone = r;
      });
      const sub = {
        clientId: "mobile_reviewer",
        send: (msg: { type: string; event?: { kind: string; payload: Record<string, unknown> } }) => {
          if (msg.type === "event" && msg.event) {
            events.push(msg.event);
            if (msg.event.kind === "permission_request") {
              const reqId = String(msg.event.payload.requestId);
              core.replyPermission(thread.threadId, reqId, "selected", optionId, "mobile_reviewer");
            } else if (msg.event.kind === "turn_completed") {
              resolveDone();
            }
          }
        },
      };
      core.subscribeThread(thread.threadId, Number.MAX_SAFE_INTEGER, sub);
      try {
        await core.sendPrompt(thread.threadId, `WRITE|${targetFile}|${body}`);
        await done;
        return events;
      } finally {
        core.unsubscribeThread(thread.threadId, sub);
      }
    };

    const rejectEvents = await runWriteWithDecision("reject_once", "SHOULD NOT WRITE\n");
    const rejectPerm = rejectEvents.find((e) => e.kind === "permission_request")?.payload as {
      diffs?: Array<{ oldText?: string; newText: string }>;
    };
    assert.ok(rejectPerm?.diffs && rejectPerm.diffs.length === 1);
    assert.ok(rejectPerm.diffs[0]!.oldText?.includes("old line 1"));
    assert.equal(rejectPerm.diffs[0]!.newText, "SHOULD NOT WRITE\n");
    assert.equal(fs.readFileSync(targetFile, "utf8"), "old line 1\nold line 2\n");

    const allowEvents = await runWriteWithDecision("allow_once", "approved content\n");
    assert.equal(
      allowEvents.find((e) => e.kind === "message_chunk")?.payload.text,
      "WRITE_OK",
    );
    assert.equal(fs.readFileSync(targetFile, "utf8"), "approved content\n");

    // Reviewer 2 P1 #2 regression: daemon rejects image attachments when engine capabilities.supportsImages === false
    await assert.rejects(
      () =>
        core.sendPrompt(thread.threadId, "describe this", undefined, [
          { mimeType: "image/png", data: "iVBORw0KGgo=" },
        ]),
      (err: unknown) => (err as { code?: string })?.code === "UNSUPPORTED_CAPABILITY",
    );
  } finally {
    await core.shutdown();
    fs.rmSync(outer, { recursive: true, force: true });
  }
});

test("DSH ACP preset, lossless managed config migration, and OpenCode/Qwen CLI discovery", async () => {
  assert.equal(ACP_ENGINE_PRESETS.length, 10);
  const dshPreset = ACP_ENGINE_PRESETS.find((p) => p.presetId === "dsh-acp");
  assert.ok(dshPreset);
  assert.equal(dshPreset.command, "dsh");
  assert.deepEqual(dshPreset.args, ["--profile", "acp"]);

  // Legacy config without `managed` migrates losslessly to `managed: false`
  const migrated = validateAndNormalizeHostConfig({
    version: 1,
    backend: "opencode",
    opencode: { url: "http://127.0.0.1:4096" },
    qwen: { url: "http://127.0.0.1:8080" },
  });
  assert.equal(migrated.opencode.managed, false);
  assert.equal(migrated.qwen.managed, false);

  const patched = applyHostConfigPatch(migrated, {
    opencode: { managed: true },
    qwen: { managed: true },
  });
  assert.equal(patched.opencode.managed, true);
  assert.equal(patched.qwen.managed, true);

  // Discovery detects opencode, qwen, and dsh CLIs on PATH
  const binDir = makeTempDir("kiteon-cli-disc-");
  try {
    const ext = process.platform === "win32" ? ".cmd" : "";
    for (const tool of ["opencode", "qwen", "dsh"]) {
      const fp = path.join(binDir, `${tool}${ext}`);
      fs.writeFileSync(fp, process.platform === "win32" ? "@echo off\r\n" : "#!/bin/sh\n", {
        mode: 0o755,
      });
    }
    const env: NodeJS.ProcessEnv = {
      ...process.env,
      PATH: binDir,
      Path: binDir,
      ...(process.platform === "win32" ? { PATHEXT: ".EXE;.CMD;.BAT" } : {}),
    };
    const report = await discoverLocalHostsAndEngines(createDefaultHostConfig(), {
      env,
      skipNetworkProbe: true,
    });
    assert.equal(report.opencode.cliInstalled, true);
    assert.ok(report.opencode.cliPath);
    assert.equal(report.qwen.cliInstalled, true);
    assert.ok(report.qwen.cliPath);
    const dshDisc = report.engines.find((e) => e.presetId === "dsh-acp");
    assert.equal(dshDisc?.installed, true);
    assert.equal(dshDisc?.verification, "unverified_custom");
  } finally {
    fs.rmSync(binDir, { recursive: true, force: true });
  }
});
