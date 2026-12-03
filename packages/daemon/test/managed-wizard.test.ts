import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { CONSOLE_APP_HTML, CONSOLE_APP_JS, CONSOLE_LOCKED_JS } from "../src/console/console-assets.js";
import { KiteonConsoleServer } from "../src/console/console-server.js";
import { DaemonHub } from "../src/runtime/daemon-hub.js";
import { ACP_ENGINE_PRESETS, configFilePath, createDefaultHostConfig, loadHostConfig } from "../src/runtime/host-config.js";
import { DaemonLogHub } from "../src/runtime/log-hub.js";
import { ManagedServerSupervisor, parseLoopbackHttpTarget } from "../src/runtime/managed-servers.js";
import { KiteonWsServer } from "../src/server/ws-server.js";
import { DaemonCore } from "../src/core/daemon-core.js";

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function getFreeLoopbackPort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.once("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      const port = addr && typeof addr !== "string" ? addr.port : 0;
      srv.close(() => resolve(port));
    });
  });
}

function isPortListening(port: number): Promise<boolean> {
  return new Promise((resolve) => {
    const sock = net.createConnection({ host: "127.0.0.1", port });
    let done = false;
    const finish = (ok: boolean) => {
      if (done) return;
      done = true;
      sock.destroy();
      resolve(ok);
    };
    sock.setTimeout(300);
    sock.once("connect", () => finish(true));
    sock.once("timeout", () => finish(false));
    sock.once("error", () => finish(false));
  });
}

function writeMockManagedServerScript(scriptPath: string): void {
  const code = `
const http = require("node:http");
const fs = require("node:fs");
const args = process.argv.slice(2);
let host = "127.0.0.1";
let port = 0;
for (let i = 0; i < args.length; i++) {
  if ((args[i] === "--hostname" || args[i] === "--host") && args[i + 1]) host = args[++i];
  else if (args[i] === "--port" && args[i + 1]) port = Number(args[++i]);
}
const mode = process.env.MOCK_MODE || "opencode";
const recordFile = process.env.MOCK_RECORD_FILE;
if (recordFile) {
  fs.writeFileSync(recordFile, JSON.stringify({
    argv: args,
    host,
    port,
    hasOpenCodePass: Boolean(process.env.OPENCODE_SERVER_PASSWORD),
    hasQwenToken: Boolean(process.env.QWEN_SERVER_TOKEN),
  }), "utf8");
}

const server = http.createServer((req, res) => {
  if (mode === "opencode") {
    const expectedPass = process.env.OPENCODE_SERVER_PASSWORD;
    if (expectedPass) {
      const user = process.env.OPENCODE_SERVER_USERNAME || "opencode";
      const expected = "Basic " + Buffer.from(user + ":" + expectedPass, "utf8").toString("base64");
      if (req.headers.authorization !== expected) {
        res.writeHead(401, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "unauthorized" }));
        return;
      }
    }
    if (req.url === "/global/health") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ healthy: true, version: "1.0.0-mock" }));
      return;
    }
    if (req.url === "/config/providers" || req.url === "/provider") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ providers: [], default: {} }));
      return;
    }
    if (req.url === "/session") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify([]));
      return;
    }
    if (req.url === "/event") {
      res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache" });
      res.write(": ok\\n\\n");
      return;
    }
  } else {
    const expectedTok = process.env.QWEN_SERVER_TOKEN;
    if (expectedTok && req.headers.authorization !== "Bearer " + expectedTok) {
      res.writeHead(401, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "unauthorized" }));
      return;
    }
    if (req.url === "/health") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ status: "ok", version: "1.0.0-mock", models: [] }));
      return;
    }
    if (req.url === "/sessions") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ sessions: [] }));
      return;
    }
  }
  res.writeHead(404);
  res.end();
});

server.listen(port, host);
process.on("SIGTERM", () => server.close(() => process.exit(0)));
`;
  fs.writeFileSync(scriptPath, code, "utf8");
}

function writeMockProbeAcpScript(scriptPath: string): void {
  const code = `
const readline = require("node:readline");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    process.stdout.write(JSON.stringify({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentCapabilities: { loadSession: false, promptCapabilities: { image: false } },
      },
    }) + "\\n");
  } else if (msg.method === "session/new") {
    process.stdout.write(JSON.stringify({
      jsonrpc: "2.0",
      id: msg.id,
      result: { sessionId: "sess_wiz_probe" },
    }) + "\\n");
  }
});
`;
  fs.writeFileSync(scriptPath, code, "utf8");
}

function httpReq(
  url: string,
  options: { method?: string; headers?: Record<string, string>; body?: string } = {},
): Promise<{ status: number; headers: http.IncomingHttpHeaders; body: string }> {
  return new Promise((resolve, reject) => {
    const req = http.request(
      url,
      { method: options.method ?? "GET", headers: options.headers },
      (res) => {
        const chunks: Buffer[] = [];
        res.on("data", (c: Buffer) => chunks.push(c));
        res.on("end", () => {
          resolve({
            status: res.statusCode ?? 0,
            headers: res.headers,
            body: Buffer.concat(chunks).toString("utf8"),
          });
        });
      },
    );
    req.on("error", reject);
    if (options.body) req.write(options.body);
    req.end();
  });
}

test("Console wizard assets parse cleanly and uphold DOM safety invariants", () => {
  // Syntax validation of embedded browser scripts
  assert.doesNotThrow(() => new Function(CONSOLE_APP_JS));
  assert.doesNotThrow(() => new Function(CONSOLE_LOCKED_JS));

  // Strict DOM & CSP safety: zero innerHTML / eval / inline style= attributes
  assert.equal(CONSOLE_APP_JS.includes("innerHTML"), false);
  assert.equal(CONSOLE_LOCKED_JS.includes("innerHTML"), false);
  assert.equal(/\sstyle=/.test(CONSOLE_APP_HTML), false, "CONSOLE_APP_HTML must not use inline style= under strict CSP");

  // Required linear two-track onboarding screens + Advanced Settings toggle + shortcuts cards exist in HTML
  for (const id of [
    'id="wizard-shell"',
    'id="wiz-step-0"',
    'id="wiz-step-ai"',
    'id="wiz-step-1"',
    'id="wiz-step-2"',
    'id="wiz-step-3"',
    'id="wiz-step-4"',
    'id="btn-wiz-track-ai"',
    'id="btn-wiz-track-manual"',
    'id="btn-wiz-copy-prompt"',
    'id="btn-wiz-ai-reprobe"',
    'id="btn-wiz-qr-expired-refresh"',
    'id="wiz-shortcuts-card"',
    'id="adv-shortcuts-card"',
    'id="btn-view-mode"',
    'id="opencode-managed-check"',
    'id="qwen-managed-check"',
  ]) {
    assert.ok(CONSOLE_APP_HTML.includes(id), `Expected ${id} in CONSOLE_APP_HTML`);
  }

  // Regression for P0 #1: every key returned by getSurveyRecommendation() MUST exist in catalog keys
  const validCatalogKeys = new Set<string>([
    "bridge:paseo",
    "bridge:opencode",
    "bridge:qwen",
    "acp:agy",
    "acp:zcode",
    ...ACP_ENGINE_PRESETS.map((p) => `acp:${p.id}`),
  ]);
  const recSectionMatch = /function getSurveyRecommendation\(\)[\s\S]*?\n  \}/.exec(CONSOLE_APP_JS);
  assert.ok(recSectionMatch, "Expected getSurveyRecommendation() in CONSOLE_APP_JS");
  const keyMatches = [...recSectionMatch[0].matchAll(/key:\s*"([^"]+)"/g)].map((m) => m[1]!);
  assert.ok(keyMatches.length >= 5, `Expected at least 5 recommendation keys, got ${keyMatches.length}`);
  for (const key of keyMatches) {
    assert.ok(validCatalogKeys.has(key), `Survey recommendation key '${key}' does not match any valid catalog key`);
  }
});

test("KiteonWsServer.start rejects cleanly with EADDRINUSE instead of throwing unhandled WebSocketServer error", async () => {
  const dir = makeTempDir("kiteon-ws-eaddrinuse-");
  const blocker = net.createServer();
  await new Promise<void>((r) => blocker.listen(0, "127.0.0.1", r));
  const addr = blocker.address();
  const busyPort = addr && typeof addr !== "string" ? addr.port : 0;
  const core = new DaemonCore({ dataDir: dir });
  const srv = new KiteonWsServer(core, { host: "127.0.0.1", port: busyPort });
  try {
    await assert.rejects(
      () => srv.start(),
      (err: unknown) => (err as NodeJS.ErrnoException | null)?.code === "EADDRINUSE",
    );
  } finally {
    await srv.close().catch(() => undefined);
    await core.shutdown().catch(() => undefined);
    await new Promise<void>((r) => blocker.close(() => r()));
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("ManagedServerSupervisor enforces loopback-only spawn, reuses external servers untouched, injects env-only secrets, and cleans up zombies on exit", async () => {
  // 1. Refuse non-loopback and non-http URLs; preserve IPv6 [::1] and dual-probe localhost
  assert.throws(() => parseLoopbackHttpTarget("http://192.168.1.50:4096"), /non-loopback/i);
  assert.throws(() => parseLoopbackHttpTarget("https://127.0.0.1:4096"), /http:\/\//i);
  const ipv6Target = parseLoopbackHttpTarget("http://[::1]:4096");
  assert.equal(ipv6Target.host, "::1");
  assert.deepEqual(ipv6Target.probeHosts, ["::1"]);
  const localTarget = parseLoopbackHttpTarget("http://localhost:4096");
  assert.deepEqual(localTarget.probeHosts, ["127.0.0.1", "::1"]);

  const dir = makeTempDir("kiteon-managed-");
  const mockServerScript = path.join(dir, "mock-managed-server.cjs");
  writeMockManagedServerScript(mockServerScript);

  // 2. External server reuse: pre-start an external server and ensure stopAll() never kills it
  const extServer = http.createServer((req, res) => {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ healthy: true }));
  });
  await new Promise<void>((r) => extServer.listen(0, "127.0.0.1", r));
  const extAddr = extServer.address();
  const extPort = extAddr && typeof extAddr !== "string" ? extAddr.port : 0;

  const managedPort = await getFreeLoopbackPort();
  const recordFile = path.join(dir, "spawn-record.json");
  const logHub = new DaemonLogHub();
  const ocSecret = "super-secret-oc-password-999";
  logHub.addRedactedSecret(ocSecret);

  const supervisor = new ManagedServerSupervisor({
    env: { ...process.env, MOCK_MODE: "opencode", MOCK_RECORD_FILE: recordFile },
    logHub,
    readyTimeoutMs: 8_000,
    commandOverrides: {
      opencode: { command: process.execPath, argsPrefix: [mockServerScript] },
      qwen: { command: process.execPath, argsPrefix: [mockServerScript] },
    },
  });

  try {
    // External reuse on qwen port + Kiteon-managed spawn on opencode port
    const cfg = createDefaultHostConfig("Managed Test");
    cfg.enabledBackends = ["opencode", "qwen"];
    cfg.backend = "opencode";
    cfg.opencode.url = `http://127.0.0.1:${managedPort}`;
    cfg.opencode.managed = true;
    cfg.qwen.url = `http://127.0.0.1:${extPort}`;
    cfg.qwen.managed = true;

    const statuses = await supervisor.reconcile(cfg, {
      relayTokenSource: "none",
      paseoPasswordSource: "none",
      opencodePassword: ocSecret,
      opencodePasswordSource: "config",
      qwenTokenSource: "none",
    });

    assert.equal(statuses.qwen.state, "external");
    assert.equal(statuses.opencode.state, "managed");
    assert.ok(statuses.opencode.pid && statuses.opencode.pid > 0);
    assert.equal(await isPortListening(managedPort), true);

    // Verify secret was passed strictly via env, NEVER argv, and host bound strictly to 127.0.0.1
    const rec = JSON.parse(fs.readFileSync(recordFile, "utf8")) as {
      argv: string[];
      host: string;
      port: number;
      hasOpenCodePass: boolean;
    };
    assert.equal(rec.host, "127.0.0.1");
    assert.equal(rec.port, managedPort);
    assert.equal(rec.hasOpenCodePass, true);
    assert.equal(rec.argv.join(" ").includes(ocSecret), false);

    // Clean exit teardown kills managed server while keeping external server alive!
    await supervisor.stopAll();
    await new Promise<void>((r) => setTimeout(r, 300));
    assert.equal(await isPortListening(managedPort), false);
    assert.equal(await isPortListening(extPort), true);
  } finally {
    await supervisor.stopAll();
    await new Promise<void>((r) => extServer.close(() => r()));
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("DaemonHub auto-relaunches managed server across restarts and exposes CSRF-protected POST /api/probe/all", async () => {
  const dir = makeTempDir("kiteon-hub-wiz-");
  const dataDir = path.join(dir, "data");
  const mockServerScript = path.join(dir, "mock-opencode.cjs");
  const mockAcpScript = path.join(dir, "mock-acp.cjs");
  writeMockManagedServerScript(mockServerScript);
  writeMockProbeAcpScript(mockAcpScript);

  const ocPort = await getFreeLoopbackPort();
  const initial = createDefaultHostConfig("Wizard Host");
  initial.backend = "acp";
  initial.enabledBackends = ["acp"];
  initial.acp.enableAgy = false;
  initial.acp.enableZcode = false;
  initial.acp.customEngines = [
    { id: "mock-cli", name: "Mock CLI", command: process.execPath, args: [mockAcpScript] },
  ];
  initial.opencode.url = `http://127.0.0.1:${ocPort}`;
  initial.opencode.managed = false;

  const hub1 = new DaemonHub({
    dataDir,
    wsHost: "127.0.0.1",
    wsPort: 0,
    initialConfig: initial,
    env: { ...process.env, MOCK_MODE: "opencode" },
    managedServerOptions: {
      readyTimeoutMs: 8_000,
      commandOverrides: {
        opencode: { command: process.execPath, argsPrefix: [mockServerScript] },
      },
    },
  });
  const consoleSrv = new KiteonConsoleServer({ hub: hub1, port: 0 });

  try {
    await hub1.start();
    const { baseUrl } = await consoleSrv.start();

    // Reject unauthenticated POST /api/probe/all
    const unauth = await httpReq(`${baseUrl}/api/probe/all`, {
      method: "POST",
      headers: { Origin: baseUrl, "Content-Type": "application/json" },
      body: "{}",
    });
    assert.equal(unauth.status, 401);

    // Exchange one-time launch token for HttpOnly cookie
    const { token } = consoleSrv.issueLaunchToken();
    const authRes = await httpReq(`${baseUrl}/auth?token=${encodeURIComponent(token)}`);
    assert.equal(authRes.status, 303);
    const cookie = (authRes.headers["set-cookie"]?.[0] ?? "").split(";")[0]!;

    // Reject missing Origin (CSRF protection)
    const noOrigin = await httpReq(`${baseUrl}/api/probe/all`, {
      method: "POST",
      headers: { Cookie: cookie, "Content-Type": "application/json" },
      body: "{}",
    });
    assert.equal(noOrigin.status, 403);

    // Enable managed opencode alongside ACP via POST /api/config
    const cfgRes = await httpReq(`${baseUrl}/api/config`, {
      method: "POST",
      headers: { Cookie: cookie, Origin: baseUrl, "Content-Type": "application/json" },
      body: JSON.stringify({
        backend: "opencode",
        enabledBackends: ["opencode", "acp"],
        opencode: { managed: true },
      }),
    });
    assert.equal(cfgRes.status, 200);
    const cfgJson = JSON.parse(cfgRes.body) as {
      ok: boolean;
      status: { managedServers: { opencode: { state: string } } };
    };
    assert.equal(cfgJson.ok, true);
    assert.equal(cfgJson.status.managedServers.opencode.state, "managed");

    // Live handshake probe checks both OpenCode bridge and ACP engine and persists supportsImages: false
    const probeRes = await httpReq(`${baseUrl}/api/probe/all`, {
      method: "POST",
      headers: { Cookie: cookie, Origin: baseUrl, "Content-Type": "application/json" },
      body: "{}",
    });
    assert.equal(probeRes.status, 200);
    const probeJson = JSON.parse(probeRes.body) as {
      ok: boolean;
      results: Array<{
        id: string;
        ok: boolean;
        managedState?: string;
        capabilities?: { supportsImages?: boolean };
      }>;
    };
    assert.equal(probeJson.ok, true);
    const ocProbe = probeJson.results.find((r) => r.id === "opencode");
    const acpProbe = probeJson.results.find((r) => r.id === "mock-cli");
    assert.equal(ocProbe?.ok, true);
    assert.equal(ocProbe?.managedState, "managed");
    assert.equal(acpProbe?.ok, true);
    assert.equal(acpProbe?.capabilities?.supportsImages, false);

    // P1 #3 regression: probeAllConfigured refuses plaintext http:// probe to non-loopback host
    const cfgRemote = createDefaultHostConfig("Remote Probe Guard");
    cfgRemote.enabledBackends = ["opencode"];
    cfgRemote.backend = "opencode";
    cfgRemote.opencode.url = "http://192.0.2.10:4096";
    cfgRemote.opencode.allowInsecureRemote = false;
    cfgRemote.opencode.password = "never-leak-over-plaintext";
    const remoteHub = new DaemonHub({
      dataDir: path.join(dir, "remote-data"),
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: cfgRemote,
      backendFactory: async () => hub1.sessionBackend,
    });
    try {
      await remoteHub.start();
      const remoteProbes = await remoteHub.probeAllConfigured();
      assert.equal(remoteProbes.length, 1);
      assert.equal(remoteProbes[0]?.ok, false);
      assert.match(remoteProbes[0]?.error ?? "", /plaintext http:\/\//i);
    } finally {
      // Do not shut down hub1's shared backend; only stop remoteHub's ws server cleanly
      await remoteHub.managedServers.stopAll();
      await remoteHub.server.close();
    }

    // Shut down hub1 -> managed server exits cleanly
    await consoleSrv.close();
    await hub1.shutdown();
    await new Promise<void>((r) => setTimeout(r, 300));
    assert.equal(await isPortListening(ocPort), false);

    // Reboot hub2 from saved config.json -> managed server auto-relaunches!
    const reloadedConfig = loadHostConfig(dataDir);
    assert.equal(reloadedConfig.opencode.managed, true);
    const hub2 = new DaemonHub({
      dataDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: reloadedConfig,
      env: { ...process.env, MOCK_MODE: "opencode" },
      managedServerOptions: {
        readyTimeoutMs: 8_000,
        commandOverrides: {
          opencode: { command: process.execPath, argsPrefix: [mockServerScript] },
        },
      },
    });
    try {
      await hub2.start();
      const snap2 = await hub2.getStatusSnapshot();
      assert.equal(snap2.managedServers.opencode.state, "managed");
      assert.equal(await isPortListening(ocPort), true);
    } finally {
      await hub2.shutdown();
    }
    await new Promise<void>((r) => setTimeout(r, 300));
    assert.equal(await isPortListening(ocPort), false);
  } finally {
    await consoleSrv.close().catch(() => undefined);
    await hub1.shutdown().catch(() => undefined);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("AI-agent onboarding: /api/onboarding/sync-disk hot-reloads external config.json updates and rejects malformed JSON safely", async () => {
  const dir = makeTempDir("kiteon-sync-disk-");
  const dataDir = path.join(dir, "data");
  const initialCfg = createDefaultHostConfig("InitialName");
  const hub = new DaemonHub({
    dataDir,
    wsHost: "127.0.0.1",
    wsPort: 0,
    initialConfig: initialCfg,
    backendFactory: async ({ config, identityHost }) =>
      new DaemonCore({
        dataDir,
        daemonName: config.daemonName,
        identityHost,
        engines: [],
      }),
  });
  const consoleSrv = new KiteonConsoleServer({ hub, port: 0 });
  await hub.start();
  await consoleSrv.start();

  try {
    const base = consoleSrv.baseUrl;
    const origDaemonId = hub.identityHost.identityStore.daemonId;

    // 1. Unauthenticated request blocked with 401
    const unauth = await fetch(`${base}/api/onboarding/sync-disk`, {
      method: "POST",
      headers: { Origin: base, "Content-Type": "application/json" },
      body: "{}",
    });
    assert.equal(unauth.status, 401);

    const { token } = consoleSrv.issueLaunchToken();
    const authRes = await fetch(`${base}/auth?token=${encodeURIComponent(token)}`, { redirect: "manual" });
    const cookie = authRes.headers.get("set-cookie")?.split(";")[0] ?? "";
    assert.ok(cookie);

    // 2. Missing Origin blocked with 403
    const noOrigin = await fetch(`${base}/api/onboarding/sync-disk`, {
      method: "POST",
      headers: { Cookie: cookie, "Content-Type": "application/json" },
      body: "{}",
    });
    assert.equal(noOrigin.status, 403);

    // 3. No config.json yet -> changed=false, configExists=false
    const res0 = await fetch(`${base}/api/onboarding/sync-disk`, {
      method: "POST",
      headers: { Cookie: cookie, Origin: base, "Content-Type": "application/json" },
      body: "{}",
    });
    assert.equal(res0.status, 200);
    const json0 = (await res0.json()) as {
      ok: boolean;
      changed: boolean;
      reloaded: boolean;
      status: { configExists: boolean; configPath: string };
    };
    assert.equal(json0.changed, false);
    assert.equal(json0.reloaded, false);
    assert.equal(json0.status.configExists, false);
    assert.equal(json0.status.configPath, configFilePath(dataDir));

    // 4. Malformed external JSON returns changed=true, reloaded=false with error and keeps hub alive
    fs.writeFileSync(configFilePath(dataDir), "{ invalid json", "utf8");
    const resBad = await fetch(`${base}/api/onboarding/sync-disk`, {
      method: "POST",
      headers: { Cookie: cookie, Origin: base, "Content-Type": "application/json" },
      body: "{}",
    });
    assert.equal(resBad.status, 200);
    const jsonBad = (await resBad.json()) as { changed: boolean; reloaded: boolean; error?: string };
    assert.equal(jsonBad.changed, true);
    assert.equal(jsonBad.reloaded, false);
    assert.ok(jsonBad.error && jsonBad.error.length > 0);

    // 5. Valid external config.json update (simulating user's AI agent) hot-reloads while preserving daemonId
    const aiWritten = createDefaultHostConfig("AI Configured Host");
    aiWritten.ui.language = "zh";
    fs.writeFileSync(configFilePath(dataDir), JSON.stringify(aiWritten, null, 2), "utf8");
    const resGood = await fetch(`${base}/api/onboarding/sync-disk`, {
      method: "POST",
      headers: { Cookie: cookie, Origin: base, "Content-Type": "application/json" },
      body: "{}",
    });
    assert.equal(resGood.status, 200);
    const jsonGood = (await resGood.json()) as {
      changed: boolean;
      reloaded: boolean;
      status: { daemonId: string; daemonName: string; configExists: boolean; config: { ui: { language: string } } };
    };
    assert.equal(jsonGood.changed, true);
    assert.equal(jsonGood.reloaded, true);
    assert.equal(jsonGood.status.daemonId, origDaemonId);
    assert.equal(jsonGood.status.daemonName, "AI Configured Host");
    assert.equal(jsonGood.status.configExists, true);
    assert.equal(jsonGood.status.config.ui.language, "zh");

    // 6. Second poll with no further disk edits is idempotent (changed=false)
    const resIdle = await fetch(`${base}/api/onboarding/sync-disk`, {
      method: "POST",
      headers: { Cookie: cookie, Origin: base, "Content-Type": "application/json" },
      body: "{}",
    });
    const jsonIdle = (await resIdle.json()) as { changed: boolean; reloaded: boolean };
    assert.equal(jsonIdle.changed, false);
    assert.equal(jsonIdle.reloaded, false);
  } finally {
    await consoleSrv.close().catch(() => undefined);
    await hub.shutdown().catch(() => undefined);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
