import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  LineJsonRpcSubprocess,
  parseWindowsNodeCmdShim,
  readWorkspaceFileSafely,
  resolveCommandOnPath,
  resolveSpawnTarget,
} from "../src/index.js";

test("win-spawn unwraps npm Node .cmd shims, resolves PATHEXT, and fails closed on metacharacters", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-sdk-winspawn-"));
  try {
    const entryJs = path.join(dir, "node_modules", "sample-acp", "bin", "cli.js");
    fs.mkdirSync(path.dirname(entryJs), { recursive: true });
    fs.writeFileSync(entryJs, "// cli\n", "utf8");

    const npmShim = path.join(dir, "sample-acp.cmd");
    fs.writeFileSync(
      npmShim,
      [
        "@ECHO off",
        "GOTO start",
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

    // Non-Node .cmd fallback works for clean args and rejects shell metacharacters
    const nativeBat = path.join(dir, "native-tool.cmd");
    fs.writeFileSync(nativeBat, "@echo off\r\necho hello %*\r\n", "utf8");
    const safeBat = resolveSpawnTarget(nativeBat, ["serve", "--port", "4096"], {
      platform: "win32",
      env: { ComSpec: "C:\\Windows\\System32\\cmd.exe" },
    });
    assert.equal(safeBat.mode, "cmd_fallback");
    assert.equal(safeBat.command, "C:\\Windows\\System32\\cmd.exe");
    assert.deepEqual(safeBat.args.slice(0, 3), ["/d", "/s", "/c"]);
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
      );
    }

    // Windows PATHEXT resolves sibling `.cmd` before extensionless POSIX shim
    fs.writeFileSync(path.join(dir, "npm-cli"), "#!/bin/sh\necho posix\n", "utf8");
    const npmCliCmd = path.join(dir, "npm-cli.cmd");
    fs.writeFileSync(npmCliCmd, "@echo off\r\n", "utf8");
    const winEnv: NodeJS.ProcessEnv = { PATH: `${path.join(dir, "missing")};${dir}`, PATHEXT: ".EXE;.CMD;.BAT" };
    assert.equal(resolveCommandOnPath("npm-cli", winEnv, "win32"), npmCliCmd);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("LineJsonRpcSubprocess emits clean exit event on synchronous spawn failure and unwraps .cmd shims", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-sdk-rpc-spawn-"));
  try {
    // Synchronous failure (e.g. NUL byte in command or metacharacter in .cmd arg on win32) must NOT throw uncaught
    const badProc = new LineJsonRpcSubprocess({
      command: "bad\0cmd",
      args: [],
      cwd: dir,
    });
    const exitInfo = await new Promise<{ code: number | null; signal: string | null; error?: string }>((resolve) => {
      badProc.once("exit", resolve);
      assert.doesNotThrow(() => badProc.start());
    });
    assert.equal(exitInfo.code, null);
    assert.equal(exitInfo.signal, null);
    assert.ok(typeof exitInfo.error === "string" && exitInfo.error.length > 0);
    await assert.rejects(() => badProc.call("ping", {}), /not started or already closed/i);
    await badProc.close();

    if (process.platform === "win32") {
      // Non-Node .cmd with metacharacter arg triggers sync resolveSpawnTarget error -> clean exit
      const nativeCmd = path.join(dir, "fail-meta.cmd");
      fs.writeFileSync(nativeCmd, "@echo off\r\n", "utf8");
      const metaProc = new LineJsonRpcSubprocess({
        command: nativeCmd,
        args: ["bad&calc"],
        cwd: dir,
      });
      const metaExit = await new Promise<{ code: number | null; signal: string | null; error?: string }>((resolve) => {
        metaProc.once("exit", resolve);
        assert.doesNotThrow(() => metaProc.start());
      });
      assert.equal(metaExit.code, null);
      assert.match(metaExit.error ?? "", /metacharacters/i);
      await metaProc.close();

      // Node .cmd shim launches cleanly via LineJsonRpcSubprocess without cmd.exe
      const shimTarget = path.join(dir, "echo-rpc.js");
      fs.writeFileSync(
        shimTarget,
        `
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
            process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { ok: true } }) + "\\n");
          }
        });
        `,
        "utf8",
      );
      const shimCmd = path.join(dir, "echo-rpc.cmd");
      fs.writeFileSync(shimCmd, `@ECHO off\r\n"%_prog%" "%dp0%\\echo-rpc.js" %*\r\n`, "utf8");
      const shimProc = new LineJsonRpcSubprocess({ command: shimCmd, args: [], cwd: dir });
      shimProc.start();
      try {
        const res = await shimProc.call<{ ok: boolean }>("ping", {});
        assert.equal(res.ok, true);
      } finally {
        await shimProc.close();
      }
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("readWorkspaceFileSafely accepts canonicalized paths when workspaceCwd is a junction/symlink and blocks escapes", () => {
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-ws-junction-"));
  const realWs = path.join(tmpRoot, "real-ws");
  const linkWs = path.join(tmpRoot, "link-ws");
  const outsideDir = path.join(tmpRoot, "outside");
  fs.mkdirSync(path.join(realWs, "src"), { recursive: true });
  fs.mkdirSync(outsideDir, { recursive: true });
  const targetFile = path.join(realWs, "src", "app.ts");
  const secretFile = path.join(outsideDir, "secret.txt");
  fs.writeFileSync(targetFile, "export const ok = true;\n", "utf8");
  fs.writeFileSync(secretFile, "SECRET\n", "utf8");

  try {
    fs.symlinkSync(realWs, linkWs, process.platform === "win32" ? "junction" : "dir");
    const escapeLink = path.join(realWs, "escape");
    fs.symlinkSync(outsideDir, escapeLink, process.platform === "win32" ? "junction" : "dir");

    // Canonicalized path inside realWs should be accepted when workspaceCwd is linkWs
    const canonicalRead = readWorkspaceFileSafely(targetFile, linkWs);
    assert.equal(canonicalRead.content, "export const ok = true;\n");

    // Symlink escape inside linkWs or realWs must still be rejected
    assert.equal(readWorkspaceFileSafely(path.join(escapeLink, "secret.txt"), linkWs).content, undefined);
    assert.equal(readWorkspaceFileSafely(path.join(linkWs, "escape", "secret.txt"), linkWs).content, undefined);
    assert.equal(readWorkspaceFileSafely(secretFile, linkWs).content, undefined);
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
});
