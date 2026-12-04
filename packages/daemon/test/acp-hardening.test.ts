import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { AcpClient } from "../src/acp/acp-client.js";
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
    if (process.env.MOCK_CAPS_FILE) {
      require("node:fs").writeFileSync(process.env.MOCK_CAPS_FILE, JSON.stringify(lastClientCaps), "utf8");
    }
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

    // Unconditional directory-junction / dir-symlink escape test (works without Windows Developer Mode)
    const dirJunction = path.join(workspace, "escape-junction");
    fs.symlinkSync(outer, dirJunction, process.platform === "win32" ? "junction" : "dir");
    assert.throws(() => sandbox.readTextFile(path.join(dirJunction, "secret.txt")), SandboxFsError);
    assert.throws(() => sandbox.resolveWritePath(path.join(dirJunction, "secret.txt")), SandboxFsError);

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

    // CAS pre-write verification rejects stale writes if target file changed while awaiting approval
    const casTarget = path.join(workspace, "cas.txt");
    fs.writeFileSync(casTarget, "v1\n", "utf8");
    const preApproval = sandbox.readExistingForDiff(casTarget);
    fs.writeFileSync(casTarget, "v2-modified\n", "utf8");
    assert.throws(
      () =>
        sandbox.commitWriteTextFile(casTarget, "v3-approved\n", {
          expectedExisted: preApproval.existed,
          expectedSha256: preApproval.sha256,
        }),
      (err: unknown) => err instanceof SandboxFsError && err.code === -32000 && /changed while awaiting approval/i.test(err.message),
    );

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
    const probeCapsFile = path.join(outer, "probe-caps.json");
    const probeOk = await probeAcpEngineConfig(
      {
        id: "custom-cli",
        name: "Mock CLI",
        command: launchCmd,
        args: launchArgs,
        env: { MOCK_CAPS_FILE: probeCapsFile },
      },
      path.join(dataDir, "probe"),
    );
    assert.equal(probeOk.ok, true);
    assert.equal(probeOk.authRequired, false);
    assert.equal(probeOk.capabilities?.supportsImages, false);
    assert.equal(probeOk.capabilities?.supportsLoadSession, true);
    assert.deepEqual(probeOk.authMethods, ["CLI Login"]);
    assert.equal(probeOk.modelsCount, 1);
    const probedClientCaps = JSON.parse(fs.readFileSync(probeCapsFile, "utf8")) as {
      fs: { readTextFile: boolean; writeTextFile: boolean };
    };
    assert.deepEqual(probedClientCaps.fs, { readTextFile: false, writeTextFile: false });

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

test("ACP client & DaemonCore hardening: protocolVersion validation, CAS write conflict, truncated diff label, plan update, title sanitization, workspaceId guard, permission cap/timeout, and cancelTurn grace timer", async () => {
  const outer = makeTempDir("kiteon-acp-p2-");
  const dataDir = path.join(outer, "data");
  const workspace = path.join(outer, "ws");
  fs.mkdirSync(workspace, { recursive: true });

  const badVerScript = path.join(outer, "bad-ver.cjs");
  fs.writeFileSync(
    badVerScript,
    `
const readline = require("node:readline");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 2 } }) + "\\n");
  }
});
`,
    "utf8",
  );

  // 1. AcpClient rejects non-1 protocolVersion and terminates child cleanly
  const badClient = new AcpClient({ id: "bad", command: process.execPath, args: [badVerScript] }, workspace);
  await assert.rejects(() => badClient.initialize(), /Unsupported ACP protocolVersion/i);
  assert.equal(badClient.isAlive, false);

  // 2. Comprehensive DaemonCore ACP hardening tests
  const hardScript = path.join(outer, "hard-agent.cjs");
  fs.writeFileSync(
    hardScript,
    `
const readline = require("node:readline");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let nextReqId = 500;
const pendingClient = new Map();
function send(obj) { process.stdout.write(JSON.stringify(obj) + "\\n"); }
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
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentCapabilities: { loadSession: false } } });
    return;
  }
  if (msg.method === "session/new") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: "sess_hard_2" } });
    return;
  }
  if (msg.method === "session/prompt") {
    const text = String(msg.params?.prompt?.[0]?.text ?? "");
    const [cmd, arg1] = text.split("|");
    if (cmd === "PLAN_AND_TITLE") {
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: { sessionUpdate: "session_info_update", title: "Hello\\x00World\\n" + "x".repeat(200) },
        },
      });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: {
            sessionUpdate: "plan",
            entries: [
              { content: "Step one", priority: "high", status: "completed" },
              { content: "Step two", priority: "medium", status: "in_progress" },
            ],
          },
        },
      });
      send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
      return;
    }
    if (cmd === "BIG_WRITE") {
      try {
        await callClient("fs/write_text_file", {
          sessionId: msg.params.sessionId,
          path: arg1,
          content: "A".repeat(20000),
        });
        send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: msg.params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "BIG_OK" } } } });
      } catch (e) {
        send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: msg.params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "ERR:" + String(e?.code) + ":" + String(e?.message) } } } });
      }
      send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
      return;
    }
    if (cmd === "CAS_WRITE") {
      try {
        await callClient("fs/write_text_file", {
          sessionId: msg.params.sessionId,
          path: arg1,
          content: "approved-write\\n",
        });
        send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: msg.params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "CAS_UNEXPECTED_OK" } } } });
      } catch (e) {
        send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: msg.params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "CAS_ERR:" + String(e?.code) + ":" + String(e?.message) } } } });
      }
      send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
      return;
    }
    if (cmd === "FLOOD_PERMS") {
      const results = [];
      for (let i = 0; i < 17; i++) {
        callClient("session/request_permission", {
          sessionId: msg.params.sessionId,
          toolCall: { toolCallId: "tc_" + i, title: "Perm " + i },
          options: [{ optionId: "allow", name: "Allow", kind: "allow_once" }],
        }).then(
          (r) => results.push("ok:" + i),
          (e) => results.push("err:" + String(e?.code)),
        );
      }
      setTimeout(() => {
        send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: msg.params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: results.join(",") } } } });
        send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
      }, 220);
      return;
    }
    if (cmd === "IGNORE_CANCEL") {
      // Intentionally ignore session/cancel and never settle prompt
      return;
    }
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
});
`,
    "utf8",
  );

  const core = new DaemonCore({
    dataDir,
    engines: [{ id: "hard", name: "Hard Agent", command: process.execPath, args: [hardScript] }],
    defaultEngineId: "hard",
    cancelGraceTimeoutMs: 120,
    pendingPermissionTimeoutMs: 120,
  });

  try {
    // Reject non-empty workspaceId on native ACP
    await assert.rejects(
      () => core.createThread(workspace, "hard", "Title", undefined, "ws_123"),
      (err: unknown) => (err as { code?: string })?.code === "UNSUPPORTED_BY_BACKEND",
    );

    // Title sanitized & truncated to 160 chars on createThread & session_info_update
    const thread = await core.createThread(workspace, "hard", "Init\x00Title\n" + "z".repeat(200));
    assert.equal(thread.title.length, 160);
    assert.equal(/[\x00-\x1f\x7f]/.test(thread.title), false);

    const events: Array<{ kind: string; payload: Record<string, unknown> }> = [];
    const sub = {
      clientId: "hard_client",
      send: (msg: { type: string; event?: { kind: string; payload: Record<string, unknown> } }) => {
        if (msg.type === "event" && msg.event) {
          events.push(msg.event);
        }
      },
    };
    core.subscribeThread(thread.threadId, 0, sub);

    const runTurn = async (prompt: string) => {
      events.length = 0;
      await core.sendPrompt(thread.threadId, prompt);
      const deadline = Date.now() + 4000;
      while (!events.some((e) => e.kind === "turn_completed") && Date.now() < deadline) {
        await new Promise((r) => setTimeout(r, 15));
      }
      return [...events];
    };

    // Plan update + session_info_update title sanitization
    const planEvents = await runTurn("PLAN_AND_TITLE");
    const updatedAfterPlan = core.journal.getThread(thread.threadId)!;
    assert.equal(updatedAfterPlan.title.length, 160);
    assert.equal(/[\x00-\x1f\x7f]/.test(updatedAfterPlan.title), false);
    assert.ok(updatedAfterPlan.title.startsWith("Hello World"));
    const planCard = planEvents.find((e) => e.kind === "tool_call" && e.payload.kind === "plan");
    assert.ok(planCard, "Expected structured plan tool_call event");
    assert.match(String(planCard.payload.title), /Plan \(1\/2\)/);
    assert.match(String(planCard.payload.rawOutput), /\[x\] Step one/);

    // Truncated approval preview annotation & CAS conflict during approval
    const bigFile = path.join(workspace, "big.txt");
    const casFile = path.join(workspace, "cas_live.txt");
    fs.writeFileSync(casFile, "original\n", "utf8");

    // Test BIG_WRITE approval title annotation
    let seenBigTitle = "";
    const bigSub = {
      clientId: "reviewer",
      send: (msg: { type: string; event?: { kind: string; payload: Record<string, unknown> } }) => {
        if (msg.type === "event" && msg.event?.kind === "permission_request") {
          seenBigTitle = String(msg.event.payload.title ?? "");
          core.replyPermission(thread.threadId, String(msg.event.payload.requestId), "selected", "allow_once", "reviewer");
        }
      },
    };
    core.subscribeThread(thread.threadId, Number.MAX_SAFE_INTEGER, bigSub);
    const bigEvents = await runTurn(`BIG_WRITE|${bigFile}`);
    core.unsubscribeThread(thread.threadId, bigSub);
    assert.ok(seenBigTitle.includes("[truncated preview]"), `Expected [truncated preview] in title: ${seenBigTitle}`);
    assert.equal(bigEvents.find((e) => e.kind === "message_chunk")?.payload.text, "BIG_OK");

    // Test CAS conflict when file changes while awaiting approval
    const casSub = {
      clientId: "cas_reviewer",
      send: (msg: { type: string; event?: { kind: string; payload: Record<string, unknown> } }) => {
        if (msg.type === "event" && msg.event?.kind === "permission_request") {
          fs.writeFileSync(casFile, "modified-externally\n", "utf8");
          core.replyPermission(thread.threadId, String(msg.event.payload.requestId), "selected", "allow_once", "cas_reviewer");
        }
      },
    };
    core.subscribeThread(thread.threadId, Number.MAX_SAFE_INTEGER, casSub);
    const casEvents = await runTurn(`CAS_WRITE|${casFile}`);
    core.unsubscribeThread(thread.threadId, casSub);
    const casMsg = String(casEvents.find((e) => e.kind === "message_chunk")?.payload.text ?? "");
    assert.match(casMsg, /CAS_ERR:-32000:.*changed while awaiting approval/i);
    assert.equal(fs.readFileSync(casFile, "utf8"), "modified-externally\n");

    // Test pending permission cap (17th rejected with -32000) & inactivity timeout (remaining 16 expire cleanly)
    const floodEvents = await runTurn("FLOOD_PERMS");
    const floodMsg = String(floodEvents.find((e) => e.kind === "message_chunk")?.payload.text ?? "");
    assert.ok(floodMsg.includes("err:-32000"), `Expected 17th permission to be rejected with -32000, got: ${floodMsg}`);

    // Test cancelTurn grace timer recycles uncooperative ACP runtime and emits turn_completed(cancelled) + idle
    events.length = 0;
    await core.sendPrompt(thread.threadId, "IGNORE_CANCEL");
    const cancelRes = core.cancelTurn(thread.threadId);
    assert.equal(cancelRes.cancelled, true);
    const cancelDeadline = Date.now() + 3000;
    while (!events.some((e) => e.kind === "turn_completed") && Date.now() < cancelDeadline) {
      await new Promise((r) => setTimeout(r, 15));
    }
    const cancelDone = events.find((e) => e.kind === "turn_completed");
    assert.equal(cancelDone?.payload.stopReason, "cancelled");
    assert.equal(core.journal.getThread(thread.threadId)?.status, "idle");

    // Verify recycled runtime recovers seamlessly on the next prompt
    const recoveredEvents = await runTurn("OK");
    assert.equal(recoveredEvents.some((e) => e.kind === "turn_completed"), true);
  } finally {
    await core.shutdown();
    fs.rmSync(outer, { recursive: true, force: true });
  }
});
