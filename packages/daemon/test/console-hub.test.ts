import assert from "node:assert/strict";
import { spawn as nodeSpawn } from "node:child_process";
import { EventEmitter } from "node:events";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import test from "node:test";
import {
  BackendCapabilitiesSnapshot,
  generateIdentityKeyPair,
  parseBackendCapabilitiesSnapshot,
  parsePairingUri,
  toBase64Url,
} from "@kiteon/protocol";
import { KiteonRelayServer } from "@kiteon/relay";
import {
  ACP_ENGINE_PRESETS,
  acquireInstanceLock,
  buildDataDirHiddenLauncherScript,
  buildKiteonIcoBuffer,
  buildMacOsTrayScript,
  buildWindowsBrowserOpenScript,
  buildWindowsTrayScript,
  configFilePath,
  createDefaultHostConfig,
  DaemonCore,
  DaemonHub,
  DaemonLogHub,
  discoverLocalHostsAndEngines,
  getDesktopShortcutStatus,
  instanceLockPath,
  isValidLoopbackConsoleUrl,
  isValidLoopbackHostHeader,
  isValidLoopbackOriginHeader,
  KiteonConsoleServer,
  KiteonNodeClient,
  KiteonSessionBackend,
  loadHostConfig,
  openConsoleUrlWithFallback,
  openLoopbackBrowserUrl,
  parseDaemonCliArgs,
  redactSensitiveText,
  resolveDaemonLaunchTarget,
  saveHostConfig,
  shouldEnableSystemTray,
  SystemTrayController,
  toPublicHostConfig,
  updateDesktopShortcuts,
  TrayAction,
} from "../src/index.js";

function mkTmpDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

async function waitUntil(
  predicate: () => boolean | Promise<boolean>,
  timeoutMs = 4_000,
  intervalMs = 15,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await predicate()) return;
    await new Promise<void>((r) => setTimeout(r, intervalMs));
  }
  assert.equal(await predicate(), true, `Timed out waiting after ${timeoutMs}ms`);
}

interface HttpResult {
  statusCode: number;
  headers: http.IncomingHttpHeaders;
  body: string;
}

function rawHttpRequest(options: {
  port: number;
  method?: string;
  path?: string;
  headers?: Record<string, string>;
  body?: string;
}): Promise<HttpResult> {
  return new Promise((resolve, reject) => {
    const bodyBuf = options.body !== undefined ? Buffer.from(options.body, "utf8") : undefined;
    const req = http.request(
      {
        host: "127.0.0.1",
        port: options.port,
        method: options.method ?? "GET",
        path: options.path ?? "/",
        headers: {
          ...(bodyBuf !== undefined ? { "Content-Length": String(bodyBuf.byteLength) } : {}),
          ...(options.headers ?? {}),
        },
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on("data", (c: Buffer) => chunks.push(c));
        res.on("end", () => {
          resolve({
            statusCode: res.statusCode ?? 0,
            headers: res.headers,
            body: Buffer.concat(chunks).toString("utf8"),
          });
        });
      },
    );
    req.on("error", reject);
    if (bodyBuf) req.write(bodyBuf);
    req.end();
  });
}

function extractCookiePair(setCookie: string | string[] | undefined): string {
  const first = Array.isArray(setCookie) ? setCookie[0] : setCookie;
  assert.ok(first, "Expected Set-Cookie header");
  assert.match(first, /HttpOnly/i);
  assert.match(first, /SameSite=Strict/i);
  return first.split(";", 1)[0]!;
}

function assertStrictSecurityHeaders(headers: http.IncomingHttpHeaders): void {
  const csp = String(headers["content-security-policy"] ?? "");
  assert.ok(csp.includes("default-src 'self'"), `Missing default-src 'self' in CSP: ${csp}`);
  assert.ok(csp.includes("frame-ancestors 'none'"), `Missing frame-ancestors 'none' in CSP: ${csp}`);
  assert.equal(headers["x-content-type-options"], "nosniff");
  assert.equal(headers["referrer-policy"], "no-referrer");
  assert.equal(headers["cache-control"], "no-store");
  assert.equal(headers["x-frame-options"], "DENY");
}

test("Console security guards enforce strict loopback Host, Origin, and secret redaction", () => {
  assert.equal(isValidLoopbackHostHeader("127.0.0.1:8766", 8766), true);
  assert.equal(isValidLoopbackHostHeader("localhost:8766", 8766), true);
  assert.equal(isValidLoopbackHostHeader("LOCALHOST:8766", 8766), true);
  assert.equal(isValidLoopbackHostHeader("127.0.0.1", 80), true);
  assert.equal(isValidLoopbackHostHeader("localhost", 80), true);
  assert.equal(isValidLoopbackHostHeader("127.0.0.1", 8766), false);
  assert.equal(isValidLoopbackHostHeader("127.0.0.1:8765", 8766), false);
  assert.equal(isValidLoopbackHostHeader("evil.example:8766", 8766), false);
  assert.equal(isValidLoopbackHostHeader("127.0.0.1.evil.test:8766", 8766), false);
  assert.equal(isValidLoopbackHostHeader(undefined, 8766), false);

  assert.equal(isValidLoopbackOriginHeader("http://127.0.0.1:8766", 8766), true);
  assert.equal(isValidLoopbackOriginHeader("http://localhost:8766", 8766), true);
  assert.equal(isValidLoopbackOriginHeader("http://127.0.0.1", 80), true);
  assert.equal(isValidLoopbackOriginHeader("http://localhost", 80), true);
  assert.equal(isValidLoopbackOriginHeader("http://127.0.0.1", 8766), false);
  assert.equal(isValidLoopbackOriginHeader("http://127.0.0.1:3000", 8766), false);
  assert.equal(isValidLoopbackOriginHeader("http://localhost:8765", 8766), false);
  assert.equal(isValidLoopbackOriginHeader("https://127.0.0.1:8766", 8766), false);
  assert.equal(isValidLoopbackOriginHeader("null", 8766), false);
  assert.equal(isValidLoopbackOriginHeader(undefined, 8766), false);

  const hub = new DaemonLogHub();
  hub.setRedactedSecrets(["super-secret-relay-token-999", "paseo-bridge-secret-xyz"]);
  const e1 = hub.info(
    "relay",
    "Failed with super-secret-relay-token-999 and uri kiteon://pair?v=1&url=ws://x&token=RAW_PAIR_TOK&tok=RAW_TOK_2&pub=abc and https://user1:pass123@proxy.example.com/path",
  );
  assert.ok(!e1.message.includes("super-secret-relay-token-999"));
  assert.ok(!e1.message.includes("RAW_PAIR_TOK"));
  assert.ok(!e1.message.includes("RAW_TOK_2"));
  assert.ok(!e1.message.includes("pass123"));
  assert.ok(e1.message.includes("[REDACTED]"));

  const scrubbed = redactSensitiveText(
    'Authorization: Bearer abcdef123456 {"paseoPassword":"p1","accessToken":"t2"} KITEON_RELAY_TOKEN=envTok',
  );
  assert.ok(!scrubbed.includes("abcdef123456"));
  assert.ok(!scrubbed.includes('"p1"'));
  assert.ok(!scrubbed.includes('"t2"'));
  assert.ok(!scrubbed.includes("envTok"));
});

test("Host config uses 0o600 permissions, honors env secret precedence, and never echoes secrets", () => {
  const dataDir = mkTmpDir("kiteon-cfg-test-");
  try {
    const cfg = createDefaultHostConfig("Desk Host");
    cfg.relay.enabled = true;
    cfg.relay.baseUrl = "wss://relay.example.test";
    cfg.relay.accessToken = "disk-relay-secret";
    cfg.paseo.password = "disk-paseo-secret";
    saveHostConfig(dataDir, cfg);

    if (process.platform !== "win32") {
      const mode = fs.statSync(configFilePath(dataDir)).mode & 0o777;
      assert.equal(mode, 0o600, "config.json must have restrictive 0o600 permissions on POSIX");
    }

    const loaded = loadHostConfig(dataDir);
    assert.equal(loaded.daemonName, "Desk Host");
    assert.equal(loaded.relay.accessToken, "disk-relay-secret");

    // Public view with no env -> reports config source without leaking raw secrets
    const pubDisk = toPublicHostConfig(loaded, {}, {});
    const pubDiskJson = JSON.stringify(pubDisk);
    assert.ok(!pubDiskJson.includes("disk-relay-secret"));
    assert.ok(!pubDiskJson.includes("disk-paseo-secret"));
    assert.equal(pubDisk.relay.tokenStatus.source, "config");
    assert.equal(pubDisk.relay.tokenStatus.configured, true);
    assert.equal(pubDisk.paseo.passwordStatus.source, "config");

    // Env injection overrides config without requiring secrets on disk
    const pubEnv = toPublicHostConfig(
      loaded,
      {},
      { KITEON_RELAY_TOKEN: "env-relay-secret", PASEO_PASSWORD: "env-paseo-secret" },
    );
    const pubEnvJson = JSON.stringify(pubEnv);
    assert.ok(!pubEnvJson.includes("env-relay-secret"));
    assert.ok(!pubEnvJson.includes("env-paseo-secret"));
    assert.equal(pubEnv.relay.tokenStatus.source, "env");
    assert.equal(pubEnv.relay.tokenStatus.hasEnvSecret, true);
    assert.equal(pubEnv.paseo.passwordStatus.source, "env");
  } finally {
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("Hardened 127.0.0.1 console enforces anti-DNS-rebinding, single-use token, anti-cross-port CSRF, QR SVG, relay wizard probe, hot switch & instant revocation", async () => {
  const dataDir = mkTmpDir("kiteon-console-e2e-");
  const fakeAgent = path.resolve(import.meta.dirname, "../../test/fake-acp-agent.mjs");
  const relayToken = "relay-test-token-super-secret";
  const relayServer = new KiteonRelayServer({
    host: "127.0.0.1",
    port: 0,
    accessToken: relayToken,
  });
  const relayAddr = await relayServer.start();
  const relayBaseWs = `ws://127.0.0.1:${relayAddr.port}`;

  // Local redirect server to verify SSRF redirect rejection in relay probe
  const redirectSrv = http.createServer((_req, res) => {
    res.writeHead(302, { Location: `http://127.0.0.1:${relayAddr.port}/health` });
    res.end();
  });
  await new Promise<void>((resolve) => redirectSrv.listen(0, "127.0.0.1", () => resolve()));
  const redirectPort = (redirectSrv.address() as { port: number }).port;

  let failNextPaseo = true;
  const mockLiveCaps: BackendCapabilitiesSnapshot = {
    schemaVersion: 1,
    backendId: "paseo",
    displayName: "Paseo Desktop Bridge",
    continuityMode: "live_desktop",
    protocolSummary: "Official @getpaseo/client (mocked)",
    deleteSemantics: "archive",
    capabilities: {
      compliantAccess: { level: "native" },
      sessionCrud: { level: "emulated", reason: "Reversible archive" },
      turnStreaming: { level: "native" },
      losslessSync: { level: "emulated" },
      liveDesktopContinuity: { level: "native" },
      processTransparency: { level: "native" },
      structuredDiff: { level: "native" },
      permissionApproval: { level: "native" },
      runtimeControls: { level: "native" },
      imageAttachments: { level: "native" },
      historyPagination: { level: "native" },
      commandsAndContext: { level: "native" },
      workspaceHierarchy: { level: "native" },
      crossEngineHandoff: { level: "partial" },
      providerUsage: { level: "native" },
    },
  };

  const initialCfg = createDefaultHostConfig("Console Test Host");
  initialCfg.acp.enableAgy = false;
  initialCfg.acp.enableZcode = false;
  initialCfg.acp.customEngines = [
    { id: "fake-acp", name: "Fake Custom ACP", command: process.execPath, args: [fakeAgent] },
  ];
  initialCfg.acp.defaultEngineId = "fake-acp";

  const hub = new DaemonHub({
    dataDir,
    wsHost: "127.0.0.1",
    wsPort: 0,
    initialConfig: initialCfg,
    env: {},
    backendFactory: async ({ config, identityHost }) => {
      if (config.backend === "paseo") {
        if (failNextPaseo) {
          throw new Error("Simulated Paseo offline");
        }
        const liveCore = new DaemonCore({
          dataDir,
          daemonName: config.daemonName,
          identityHost,
          engines: [{ id: "fake-acp", command: process.execPath, args: [fakeAgent] }],
          defaultEngineId: "fake-acp",
        });
        const proxied: KiteonSessionBackend = Object.create(liveCore) as KiteonSessionBackend;
        proxied.getCapabilities = () => mockLiveCaps;
        return proxied;
      }
      return new DaemonCore({
        dataDir,
        daemonName: config.daemonName,
        identityHost,
        engines: config.acp.customEngines.map((e) => ({
          id: e.id,
          name: e.name,
          command: e.command,
          args: e.args,
        })),
        defaultEngineId: config.acp.defaultEngineId ?? config.acp.customEngines[0]!.id,
      });
    },
  });

  let focusTriggered = 0;
  const wsAddr = await hub.start();
  const consoleServer = new KiteonConsoleServer({
    hub,
    port: 0,
    explicitPort: true,
    onFocusRequest: () => {
      focusTriggered += 1;
    },
  });
  const conAddr = await consoleServer.start();

  try {
    assert.equal(conAddr.host, "127.0.0.1");

    // 1. Anti-DNS-rebinding: wrong Host header rejected with 403 + strict headers
    const badHostRes = await rawHttpRequest({
      port: conAddr.port,
      path: "/",
      headers: { Host: `evil.rebind.test:${conAddr.port}` },
    });
    assert.equal(badHostRes.statusCode, 403);
    assertStrictSecurityHeaders(badHostRes.headers);

    const wrongPortHostRes = await rawHttpRequest({
      port: conAddr.port,
      path: "/",
      headers: { Host: `127.0.0.1:${conAddr.port + 1}` },
    });
    assert.equal(wrongPortHostRes.statusCode, 403);

    // 2. Unauthenticated GET / returns 401 locked page + strict CSP
    const unauthRoot = await rawHttpRequest({
      port: conAddr.port,
      path: "/",
      headers: { Host: `127.0.0.1:${conAddr.port}` },
    });
    assert.equal(unauthRoot.statusCode, 401);
    assertStrictSecurityHeaders(unauthRoot.headers);

    const unauthApi = await rawHttpRequest({
      port: conAddr.port,
      path: "/api/status",
      headers: { Host: `127.0.0.1:${conAddr.port}` },
    });
    assert.equal(unauthApi.statusCode, 401);

    // 3. Single-use CSPRNG Launch Token -> 303 redirect scrubbing URL + HttpOnly SameSite=Strict cookie
    const ticket = consoleServer.buildOneTimeLaunchTicket(undefined, 60_000);
    const { token } = ticket;
    assert.equal(consoleServer.isLaunchTokenPending(token), true);
    const authRes = await rawHttpRequest({
      port: conAddr.port,
      path: `/auth?token=${encodeURIComponent(token)}`,
      headers: { Host: `127.0.0.1:${conAddr.port}` },
    });
    assert.equal(authRes.statusCode, 303);
    assert.equal(authRes.headers.location, "/");
    assert.equal(consoleServer.isLaunchTokenPending(token), false);
    assertStrictSecurityHeaders(authRes.headers);
    const cookie = extractCookiePair(authRes.headers["set-cookie"]);

    // Replay of the exact same single-use token MUST fail with 401
    const replayAuth = await rawHttpRequest({
      port: conAddr.port,
      path: `/auth?token=${encodeURIComponent(token)}`,
      headers: { Host: `127.0.0.1:${conAddr.port}` },
    });
    assert.equal(replayAuth.statusCode, 401);

    // Authenticated GET / serves console HTML with strict headers
    const okRoot = await rawHttpRequest({
      port: conAddr.port,
      path: "/",
      headers: { Host: `127.0.0.1:${conAddr.port}`, Cookie: cookie },
    });
    assert.equal(okRoot.statusCode, 200);
    assertStrictSecurityHeaders(okRoot.headers);
    assert.ok(okRoot.body.includes("Kiteon Daemon Console"));

    // 4. Anti-cross-port CSRF on mutating POST routes
    const missingOrigin = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/pairing/issue",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Cookie: cookie,
        "Content-Type": "application/json",
      },
      body: "{}",
    });
    assert.equal(missingOrigin.statusCode, 403);

    const crossPortOrigin = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/pairing/issue",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Origin: `http://127.0.0.1:${wsAddr.port}`, // Different localhost port!
        Cookie: cookie,
        "Content-Type": "application/json",
      },
      body: "{}",
    });
    assert.equal(crossPortOrigin.statusCode, 403);

    const wrongContentType = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/pairing/issue",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Origin: `http://127.0.0.1:${conAddr.port}`,
        Cookie: cookie,
        "Content-Type": "text/plain",
      },
      body: "{}",
    });
    assert.equal(wrongContentType.statusCode, 415);

    // 5. Legitimate pairing offer + opaque SVG fetch + pair real E2EE client
    const issueRes = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/pairing/issue",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Origin: `http://127.0.0.1:${conAddr.port}`,
        Cookie: cookie,
        "Content-Type": "application/json",
      },
      body: "{}",
    });
    assert.equal(issueRes.statusCode, 200);
    const issuedJson = JSON.parse(issueRes.body) as {
      ok: boolean;
      offer: { svgUrl: string; uri: string; wsUrl: string };
    };
    assert.equal(issuedJson.ok, true);
    assert.match(issuedJson.offer.svgUrl, /^\/api\/pairing\/qr\/[a-f0-9]+\.svg$/);
    // Raw pairing token must NEVER appear in the SVG URL
    assert.ok(!issuedJson.offer.svgUrl.includes("token="));

    const svgRes = await rawHttpRequest({
      port: conAddr.port,
      path: issuedJson.offer.svgUrl,
      headers: { Host: `127.0.0.1:${conAddr.port}`, Cookie: cookie },
    });
    assert.equal(svgRes.statusCode, 200);
    assert.ok(String(svgRes.headers["content-type"]).includes("image/svg+xml"));
    assert.ok(svgRes.body.includes("<svg"));
    assertStrictSecurityHeaders(svgRes.headers);

    // Pair an E2EE client and verify get_capabilities over encrypted channel
    const parsedPairing = parsePairingUri(issuedJson.offer.uri);
    const pairingToken = parsedPairing.pairingToken;
    const daemonPub = parsedPairing.daemonIdentityPub;
    const clientIdentity = generateIdentityKeyPair();
    const client = new KiteonNodeClient({
      url: `ws://127.0.0.1:${wsAddr.port}/ws`,
      clientId: "phone-console-1",
      clientLabel: "Test Phone",
      clientIdentity,
      pinnedDaemonIdentityPub: daemonPub,
      pairingToken,
    });
    const ready = await client.connect();
    assert.equal(ready.paired, true);

    const capResp = await client.request({ type: "get_capabilities" });
    assert.equal(capResp.ok, true);
    const parsedCaps = parseBackendCapabilitiesSnapshot(capResp.result?.capabilities);
    assert.equal(parsedCaps.backendId, "acp");
    assert.equal(parsedCaps.continuityMode, "headless_local");

    // 6. Status endpoint shows custom engine clearly distinguished as unverified_custom
    const statusRes = await rawHttpRequest({
      port: conAddr.port,
      path: "/api/status",
      headers: { Host: `127.0.0.1:${conAddr.port}`, Cookie: cookie },
    });
    assert.equal(statusRes.statusCode, 200);
    const statusJson = JSON.parse(statusRes.body) as {
      status: {
        engines: Array<{ id: string; verification: string }>;
        connectedClients: Array<{ clientId: string; transport: string }>;
      };
    };
    assert.equal(statusJson.status.engines[0]?.verification, "unverified_custom");
    assert.equal(statusJson.status.connectedClients.length, 1);
    assert.equal(statusJson.status.connectedClients[0]?.clientId, "phone-console-1");

    // 7. Failed backend switch preserves existing backend & config cleanly
    const failedSwitch = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/config",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Origin: `http://127.0.0.1:${conAddr.port}`,
        Cookie: cookie,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ backend: "paseo" }),
    });
    assert.equal(failedSwitch.statusCode, 400);
    assert.match(failedSwitch.body, /Simulated Paseo offline/);
    assert.equal(hub.currentConfig.backend, "acp");

    // 8. Successful hot switch reuses DaemonIdentityHost -> mobile reconnects with ZERO re-pairing!
    failNextPaseo = false;
    const closedPromise = new Promise<{ code: number }>((resolve) => {
      client.once("close", (info: { code: number }) => resolve(info));
    });
    const okSwitch = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/config",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Origin: `http://127.0.0.1:${conAddr.port}`,
        Cookie: cookie,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ backend: "paseo" }),
    });
    assert.equal(okSwitch.statusCode, 200);
    const closeInfo = await closedPromise;
    assert.equal(closeInfo.code, 1012);

    // Reconnect WITHOUT pairingToken using exact same pinned daemon identity
    const reconnected = new KiteonNodeClient({
      url: `ws://127.0.0.1:${wsAddr.port}/ws`,
      clientId: "phone-console-1",
      clientIdentity,
      pinnedDaemonIdentityPub: daemonPub,
    });
    await reconnected.connect();
    const liveCapResp = await reconnected.request({ type: "get_capabilities" });
    assert.equal(liveCapResp.ok, true);
    assert.equal(parseBackendCapabilitiesSnapshot(liveCapResp.result?.capabilities).continuityMode, "live_desktop");

    // 9. Blind Relay probe (success + SSRF redirect rejection) + live relay enablement without echoing token
    const probeOk = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/relay/probe",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Origin: `http://127.0.0.1:${conAddr.port}`,
        Cookie: cookie,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ baseUrl: relayBaseWs }),
    });
    assert.equal(probeOk.statusCode, 200);
    assert.equal(JSON.parse(probeOk.body).probe.ok, true);

    const probeRedirect = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/relay/probe",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Origin: `http://127.0.0.1:${conAddr.port}`,
        Cookie: cookie,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ baseUrl: `ws://127.0.0.1:${redirectPort}` }),
    });
    assert.equal(probeRedirect.statusCode, 200);
    assert.equal(JSON.parse(probeRedirect.body).probe.ok, false);

    const enableRelayRes = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/config",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Origin: `http://127.0.0.1:${conAddr.port}`,
        Cookie: cookie,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        relay: {
          enabled: true,
          baseUrl: relayBaseWs,
          tokenPatch: { mode: "set", value: relayToken },
        },
      }),
    });
    assert.equal(enableRelayRes.statusCode, 200);
    // Secret must NEVER be echoed back in API responses or logs!
    assert.ok(!enableRelayRes.body.includes(relayToken));

    const logsRes = await rawHttpRequest({
      port: conAddr.port,
      path: "/api/logs",
      headers: { Host: `127.0.0.1:${conAddr.port}`, Cookie: cookie },
    });
    assert.equal(logsRes.statusCode, 200);
    assert.ok(!logsRes.body.includes(relayToken));
    assert.ok(!logsRes.body.includes(token));
    assert.ok(!logsRes.body.includes(pairingToken));

    // 10. One-tap revocation removes trust AND immediately kicks active client socket
    const revokedClose = new Promise<void>((resolve) => {
      reconnected.once("close", () => resolve());
    });
    const revokeRes = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/api/clients/revoke",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        Origin: `http://127.0.0.1:${conAddr.port}`,
        Cookie: cookie,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ clientIdentityPub: toBase64Url(clientIdentity.publicKey) }),
    });
    assert.equal(revokeRes.statusCode, 200);
    const revJson = JSON.parse(revokeRes.body) as { revoked: boolean; disconnectedCount: number };
    assert.equal(revJson.revoked, true);
    assert.equal(revJson.disconnectedCount, 1);
    await revokedClose;

    const afterRevoke = new KiteonNodeClient({
      url: `ws://127.0.0.1:${wsAddr.port}/ws`,
      clientId: "phone-console-1",
      clientIdentity,
      pinnedDaemonIdentityPub: daemonPub,
    });
    await assert.rejects(() => afterRevoke.connect(), /UNAUTHORIZED/);

    // 11. Authenticated IPC focus endpoint rejects invalid secrets & triggers callback with valid secret
    const badIpc = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/internal/focus",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        "X-Kiteon-Ipc": "wrong-secret",
      },
    });
    assert.equal(badIpc.statusCode, 401);

    const goodIpc = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/internal/focus",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        "X-Kiteon-Ipc": consoleServer.ipcSecret,
      },
    });
    assert.equal(goodIpc.statusCode, 200);
    assert.equal(focusTriggered, 1);
  } finally {
    await consoleServer.close();
    await hub.shutdown();
    await relayServer.stop();
    await new Promise<void>((resolve) => redirectSrv.close(() => resolve()));
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("Single-instance lock prevents collisions, focuses live instance via IPC, and reclaims stale locks", async () => {
  const dataDir = mkTmpDir("kiteon-lock-test-");
  try {
    const first = await acquireInstanceLock(dataDir);
    assert.equal(first.acquired, true);
    if (!first.acquired) return;
    first.handle.updateEndpoints({ consolePort: 18766, wsPort: 18765 });

    // Simulated live rival instance (different PID alive) triggers focus callback
    let receivedFocus: { port: number; secret: string } | null = null;
    const rawLock = JSON.parse(fs.readFileSync(instanceLockPath(dataDir), "utf8")) as {
      pid: number;
      ipcSecret: string;
    };
    fs.writeFileSync(
      instanceLockPath(dataDir),
      JSON.stringify({ ...rawLock, pid: process.pid + 100000 }),
      "utf8",
    );

    const second = await acquireInstanceLock(dataDir, {
      isAliveFn: () => true,
      focusFn: async (port, secret) => {
        receivedFocus = { port, secret };
        return true;
      },
    });
    assert.equal(second.acquired, false);
    if (!second.acquired) {
      assert.equal(second.focusedExisting, true);
      assert.equal(second.consolePort, 18766);
    }
    assert.deepEqual(receivedFocus, { port: 18766, secret: first.handle.ipcSecret });

    // Stale lock (owner PID dead) is cleanly reclaimed
    const third = await acquireInstanceLock(dataDir, {
      isAliveFn: () => false,
    });
    assert.equal(third.acquired, true);
    if (third.acquired) {
      third.handle.release();
      assert.equal(fs.existsSync(instanceLockPath(dataDir)), false);
    }
  } finally {
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("Zero-binary OS tray availability, loopback URL validation, and action dispatch", async () => {
  assert.equal(shouldEnableSystemTray({ platform: "win32", env: {} }).enabled, true);
  assert.equal(shouldEnableSystemTray({ platform: "darwin", env: {} }).enabled, true);
  assert.equal(shouldEnableSystemTray({ platform: "linux", env: {} }).enabled, false);
  assert.equal(shouldEnableSystemTray({ platform: "win32", env: { CI: "true" } }).enabled, false);
  assert.equal(shouldEnableSystemTray({ platform: "darwin", env: { SSH_CONNECTION: "1" } }).enabled, false);
  assert.equal(shouldEnableSystemTray({ platform: "win32", disabledByFlag: true, env: {} }).enabled, false);

  assert.equal(isValidLoopbackConsoleUrl("http://127.0.0.1:8766/auth?token=abc"), true);
  assert.equal(isValidLoopbackConsoleUrl("https://evil.example/auth"), false);
  assert.equal(isValidLoopbackConsoleUrl("http://0.0.0.0:8766/"), false);
  assert.equal(isValidLoopbackConsoleUrl("file:///C:/Windows/notepad.exe"), false);

  assert.ok(buildWindowsTrayScript().includes("System.Windows.Forms.NotifyIcon"));
  assert.ok(buildWindowsTrayScript().includes("[Console]::InputEncoding = [System.Text.Encoding]::UTF8"));
  assert.ok(buildWindowsTrayScript().includes("DestroyIcon"));
  assert.ok(buildMacOsTrayScript().includes("NSStatusBar"));
  assert.ok(buildMacOsTrayScript().includes("NSFileHandleReadCompletionNotification"));

  const fakeStdin = new PassThrough();
  const fakeStdout = new PassThrough();
  const writtenLines: string[] = [];
  fakeStdin.on("data", (c: Buffer) => writtenLines.push(c.toString("utf8")));

  const fakeProc = Object.assign(new EventEmitter(), {
    stdin: fakeStdin,
    stdout: fakeStdout,
    stderr: new PassThrough(),
    exitCode: null as number | null,
    kill() {
      this.exitCode = 0;
    },
  });

  const actions: TrayAction[] = [];
  const tray = new SystemTrayController({
    platform: "win32",
    env: {},
    initialStatus: "Kiteon (ACP · LAN)",
    spawnFn: (() => fakeProc) as unknown as typeof import("node:child_process").spawn,
    onAction: (act) => actions.push(act),
  });
  assert.equal(tray.start(), true);
  tray.updateStatus("Kiteon (Paseo · Relay: connected)");
  fakeStdout.write("ACTION:open_console\nACTION:open_pairing\nACTION:quit\n");
  await waitUntil(() => actions.length === 3);
  assert.deepEqual(actions, ["open_console", "open_pairing", "quit"]);
  tray.stop();
  assert.ok(writtenLines.join("").includes("STATUS:Kiteon (Paseo · Relay: connected)"));
  assert.ok(writtenLines.join("").includes("QUIT"));

  // Local discovery skips network safely and distinguishes Gate-0 verified vs presets
  const discovery = await discoverLocalHostsAndEngines(createDefaultHostConfig(), {
    env: { PATH: "" },
    skipNetworkProbe: true,
  });
  assert.equal(discovery.engines.find((e) => e.id === "agy")?.verification, "gate0_verified");
  assert.equal(discovery.engines.find((e) => e.id === "zcode")?.verification, "gate0_verified");
  assert.equal(discovery.engines.find((e) => e.presetId === "claude-agent-acp")?.verification, "unverified_custom");
});

test("Adversarial review regressions: pinned log redaction, recycled-PID lock recovery, macOS tray stdin, >8KiB probe abort, async shutdown & custom-only summary", async () => {
  // 1. Finding #3: setRedactedSecrets must NOT wipe pinned ipcSecret or ephemeral tokens
  const logHub = new DaemonLogHub();
  logHub.pinRedactedSecret("pinned-ipc-secret-123456");
  logHub.addRedactedSecret("ephemeral-cookie-654321");
  logHub.setRedactedSecrets(["initial-relay-tok-111"]);
  logHub.setRedactedSecrets(["updated-relay-tok-222"]);
  const entry = logHub.info(
    "security",
    "Leak check pinned-ipc-secret-123456 ephemeral-cookie-654321 updated-relay-tok-222",
  );
  assert.ok(!entry.message.includes("pinned-ipc-secret-123456"));
  assert.ok(!entry.message.includes("ephemeral-cookie-654321"));
  assert.ok(!entry.message.includes("updated-relay-tok-222"));

  // 2. Finding #5: macOS tray receives live STATUS updates and QUIT over stdin
  const macStdin = new PassThrough();
  const macWrites: string[] = [];
  macStdin.on("data", (c: Buffer) => macWrites.push(c.toString("utf8")));
  const macProc = Object.assign(new EventEmitter(), {
    stdin: macStdin,
    stdout: new PassThrough(),
    stderr: new PassThrough(),
    exitCode: null as number | null,
    kill() {
      this.exitCode = 0;
    },
  });
  const macTray = new SystemTrayController({
    platform: "darwin",
    env: {},
    spawnFn: (() => macProc) as unknown as typeof import("node:child_process").spawn,
    onAction: () => {},
  });
  assert.equal(macTray.start(), true);
  macTray.updateStatus("Kiteon (Paseo · Relay: connected)");
  macTray.stop();
  assert.ok(macWrites.join("").includes("STATUS:Kiteon (Paseo · Relay: connected)"));
  assert.ok(macWrites.join("").includes("QUIT"));

  // 3. Finding #2: recycled-PID lockfile with ECONNREFUSED on published consolePort is safely reclaimed
  const lockDir = mkTmpDir("kiteon-lock-recycled-");
  try {
    fs.writeFileSync(
      instanceLockPath(lockDir),
      JSON.stringify({
        version: 1,
        pid: process.pid + 200000,
        startedAt: Date.now() - 30_000,
        consolePort: 19999,
        wsPort: 19998,
        ipcSecret: "stale-secret-0123456789abcdef",
      }),
      "utf8",
    );
    const reclaimed = await acquireInstanceLock(lockDir, {
      isAliveFn: () => true,
      focusFn: async () => "connection_refused",
    });
    assert.equal(reclaimed.acquired, true);
    if (reclaimed.acquired) reclaimed.handle.release();
  } finally {
    fs.rmSync(lockDir, { recursive: true, force: true });
  }

  // 4. Finding #4, #6, #8: shutdown mid-backendFactory, >8KiB probe abort, tray-action 400, custom-only summary
  const dataDir = mkTmpDir("kiteon-regress-hub-");
  const fakeAgent = path.resolve(import.meta.dirname, "../../test/fake-acp-agent.mjs");
  const oversizeSrv = http.createServer((_req, res) => {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.write("x".repeat(16 * 1024));
    // Intentionally keep stream open; probeRelayHealth must abort immediately on >8 KiB
  });
  await new Promise<void>((resolve) => oversizeSrv.listen(0, "127.0.0.1", () => resolve()));
  const oversizePort = (oversizeSrv.address() as { port: number }).port;

  let resolveSlowBackend!: (b: KiteonSessionBackend) => void;
  let slowBackendShutdownCalled = false;
  let switchCalls = 0;

  const cfg = createDefaultHostConfig("Regression Host");
  cfg.acp.enableAgy = false;
  cfg.acp.enableZcode = false;
  cfg.acp.customEngines = [
    { id: "only-custom", name: "Only Custom", command: process.execPath, args: [fakeAgent] },
  ];
  cfg.acp.defaultEngineId = "only-custom";

  const hub = new DaemonHub({
    dataDir,
    wsHost: "127.0.0.1",
    wsPort: 0,
    initialConfig: cfg,
    env: {},
    backendFactory: async ({ config, identityHost }) => {
      switchCalls += 1;
      if (switchCalls === 1) {
        return new DaemonCore({
          dataDir,
          daemonName: config.daemonName,
          identityHost,
          engines: [{ id: "only-custom", command: process.execPath, args: [fakeAgent] }],
          defaultEngineId: "only-custom",
        });
      }
      return new Promise<KiteonSessionBackend>((resolve) => {
        resolveSlowBackend = resolve;
      });
    },
  });

  await hub.start();
  const consoleSrv = new KiteonConsoleServer({ hub, port: 0, explicitPort: true });
  const conAddr = await consoleSrv.start();
  try {
    // Custom-only protocolSummary must NOT claim Gate-0 verified engines
    const caps = await hub.sessionBackend.getCapabilities();
    assert.ok(!caps.protocolSummary.includes("Gate-0 verified"));
    assert.ok(caps.protocolSummary.includes("custom ACP CLI"));

    // Oversized unclosed relay health stream must abort immediately (<2s)
    const probeStart = Date.now();
    const probe = await hub.probeRelayHealth(`ws://127.0.0.1:${oversizePort}`);
    assert.equal(probe.ok, false);
    assert.ok(Date.now() - probeStart < 2_500, "Oversized relay probe must abort immediately");
    assert.match(probe.error ?? "", /8 KiB/i);

    // Malformed JSON on /internal/tray-action must return 400, not 500
    const badTrayRes = await rawHttpRequest({
      port: conAddr.port,
      method: "POST",
      path: "/internal/tray-action",
      headers: {
        Host: `127.0.0.1:${conAddr.port}`,
        "X-Kiteon-Ipc": consoleSrv.ipcSecret,
        "Content-Type": "application/json",
      },
      body: "{bad-json",
    });
    assert.equal(badTrayRes.statusCode, 400);

    // Trigger backend swap, then shut down hub BEFORE slow backend resolves -> must clean up leaked backend
    let slowSwapStarted = false;
    const swapPromise = hub.applyConfigAndReload({ backend: "paseo" });
    await waitUntil(() => {
      slowSwapStarted = hub.listLogs().some((l) => l.message.includes("Switching active connectors"));
      return slowSwapStarted;
    });
    const shutPromise = hub.shutdown();
    const dummyLateBackend = {
      shutdown: async () => {
        slowBackendShutdownCalled = true;
      },
    } as unknown as KiteonSessionBackend;
    resolveSlowBackend(dummyLateBackend);
    await assert.rejects(() => swapPromise, /shutting down/i);
    await shutPromise;
    assert.equal(slowBackendShutdownCalled, true);
  } finally {
    await consoleSrv.close();
    await hub.shutdown();
    oversizeSrv.closeAllConnections?.();
    await new Promise<void>((resolve) => oversizeSrv.close(() => resolve()));
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("OpenCode connector: CLI flags, lossless v1 config migration, secret masking/redaction, discovery & contract_verified status", async () => {
  // 1. CLI parsing for single & multi-backend OpenCode + env overrides + strict URL validation
  const cli = parseDaemonCliArgs(
    [
      "--backends",
      "paseo,opencode,acp",
      "--opencode-url",
      "http://127.0.0.1:4199/",
      "--opencode-username",
      "devuser",
      "--opencode-password",
      "cli-oc-secret-999",
      "--allow-insecure-remote-opencode",
    ],
    {},
  );
  assert.deepEqual(cli.enabledBackends, ["paseo", "opencode", "acp"]);
  assert.equal(cli.backend, "paseo");
  assert.equal(cli.opencodeUrl, "http://127.0.0.1:4199");
  assert.equal(cli.opencodeUsername, "devuser");
  assert.equal(cli.opencodePassword, "cli-oc-secret-999");
  assert.equal(cli.allowInsecureRemoteOpenCode, true);

  const envCli = parseDaemonCliArgs(
    ["--backend", "opencode"],
    {
      KITEON_OPENCODE_URL: "http://127.0.0.1:4098/",
      OPENCODE_SERVER_USERNAME: "envuser",
      OPENCODE_SERVER_PASSWORD: "env-oc-secret-777",
    },
  );
  assert.deepEqual(envCli.enabledBackends, ["opencode"]);
  assert.equal(envCli.opencodeUrl, "http://127.0.0.1:4098");
  assert.equal(envCli.opencodeUsername, "envuser");
  assert.equal(envCli.opencodePassword, "env-oc-secret-777");

  assert.throws(
    () => parseDaemonCliArgs(["--opencode-url", "http://user:pass@127.0.0.1:4096"], {}),
    /must not embed credentials/i,
  );
  assert.throws(
    () => parseDaemonCliArgs(["--opencode-url", "http://127.0.0.1:4096/?foo=bar"], {}),
    /must not contain query parameters/i,
  );
  assert.throws(
    () => parseDaemonCliArgs(["--opencode-url", "ws://127.0.0.1:4096"], {}),
    /must use http:\/\/ or https:\/\//i,
  );

  // 2. Lossless v1 config migration (config.json without `opencode` block loads cleanly)
  const dataDir = mkTmpDir("kiteon-opencode-cfg-");
  try {
    fs.writeFileSync(
      configFilePath(dataDir),
      JSON.stringify({
        version: 1,
        daemonName: "Legacy Host",
        backend: "acp",
        paseo: { url: "ws://127.0.0.1:6767/ws", allowInsecureRemote: false },
      }),
      "utf8",
    );
    const loaded = loadHostConfig(dataDir);
    assert.equal(loaded.opencode.url, "http://127.0.0.1:4096");
    assert.equal(loaded.opencode.allowInsecureRemote, false);
    assert.equal(loaded.opencode.password, undefined);

    // 3. Secret masking & precedence (env overrides saved config; raw password NEVER appears in public view)
    loaded.opencode.password = "saved-oc-secret-123";
    saveHostConfig(dataDir, loaded);
    const publicSaved = toPublicHostConfig(loaded, {}, {});
    assert.equal(publicSaved.opencode.passwordStatus.configured, true);
    assert.equal(publicSaved.opencode.passwordStatus.source, "config");
    assert.equal(publicSaved.opencode.passwordStatus.hasSavedConfigSecret, true);
    assert.ok(!JSON.stringify(publicSaved).includes("saved-oc-secret-123"));

    const publicEnv = toPublicHostConfig(loaded, {}, { OPENCODE_SERVER_PASSWORD: "env-oc-secret-456" });
    assert.equal(publicEnv.opencode.passwordStatus.source, "env");
    assert.equal(publicEnv.opencode.passwordStatus.hasEnvSecret, true);
    assert.ok(!JSON.stringify(publicEnv).includes("env-oc-secret-456"));

    // 4. Local discovery reports OpenCode host safely
    const disc = await discoverLocalHostsAndEngines(loaded, { env: { PATH: "" }, skipNetworkProbe: true });
    assert.equal(disc.opencode.url, "http://127.0.0.1:4096");
    assert.equal(disc.opencode.reachable, false);
    assert.equal(typeof disc.opencode.bridgeAvailable, "boolean");

    // 5. DaemonHub redacts OpenCode password in logs & marks OpenCode engines `contract_verified`
    const fakeAgent = path.resolve(import.meta.dirname, "../../test/fake-acp-agent.mjs");
    const hub = new DaemonHub({
      dataDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: {
        ...loaded,
        backend: "opencode",
        enabledBackends: ["opencode"],
      },
      cliSecrets: { opencodePassword: "cli-super-secret-oc" },
      env: {},
      backendFactory: async ({ identityHost }) => {
        const inner = new DaemonCore({
          dataDir,
          daemonName: loaded.daemonName,
          identityHost,
          engines: [{ id: "anthropic", name: "Anthropic", command: process.execPath, args: [fakeAgent] }],
          defaultEngineId: "anthropic",
        });
        return {
          identityStore: inner.identityStore,
          issuePairingToken: (ttl) => inner.issuePairingToken(ttl),
          hasValidPairingTokenId: (id) => inner.hasValidPairingTokenId(id),
          verifyAndConsumePairingProof: (id, hash, proof) =>
            inner.verifyAndConsumePairingProof(id, hash, proof),
          registerConnection: (s) => inner.registerConnection(s),
          unregisterConnection: (s) => inner.unregisterConnection(s),
          listEngines: async () => ({
            engines: [{ id: "anthropic", name: "Anthropic", connectorId: "opencode", connectorName: "OpenCode Server Bridge", models: [{ value: "anthropic/claude-sonnet-4", name: "Claude Sonnet 4" }] }],
            defaultEngineId: "anthropic",
          }),
          probeEngineModels: (o) => inner.probeEngineModels(o),
          listThreads: () => inner.listThreads(),
          createThread: (c, e, t, m) => inner.createThread(c, e, t, m),
          renameThread: (id, t) => inner.renameThread(id, t),
          deleteThread: (id) => inner.deleteThread(id),
          switchEngine: (id, t, o) => inner.switchEngine(id, t, o),
          subscribeThread: (id, s, sub, ep) => inner.subscribeThread(id, s, sub, ep),
          getThreadHistory: (id, cur, ep) => inner.getThreadHistory(id, cur, ep),
          unsubscribeThread: (id, sub) => inner.unsubscribeThread(id, sub),
          sendPrompt: (id, txt, cm, att) => inner.sendPrompt(id, txt, cm, att),
          cancelTurn: (id) => inner.cancelTurn(id),
          replyPermission: (id, r, o, opt, by, ex) => inner.replyPermission(id, r, o, opt, by, ex),
          setMode: (id, m) => inner.setMode(id, m),
          setConfigOption: (id, k, v) => inner.setConfigOption(id, k, v),
          getCapabilities: () => inner.getCapabilities(),
          shutdown: () => inner.shutdown(),
        };
      },
    });
    await hub.start();
    try {
      const logEntry = hub.logHub.info("backend", "Leak check cli-super-secret-oc saved-oc-secret-123");
      assert.ok(!logEntry.message.includes("cli-super-secret-oc"));
      assert.ok(!logEntry.message.includes("saved-oc-secret-123"));

      // Static pattern redaction catches short OpenCode secrets & HTTP Basic Authorization headers
      const staticRedacted = redactSensitiveText(
        'Authorization: Basic dXNlcjpwYXNz OPENCODE_SERVER_PASSWORD=abc {"opencodePassword":"xyz"}',
      );
      assert.ok(!staticRedacted.includes("dXNlcjpwYXNz"));
      assert.ok(!staticRedacted.includes("=abc"));
      assert.ok(!staticRedacted.includes('"xyz"'));

      const snap = await hub.getStatusSnapshot();
      assert.equal(snap.engines.length, 1);
      assert.equal(snap.engines[0]?.verification, "contract_verified");
      assert.equal(snap.engines[0]?.source, "bridge");
      assert.ok(!JSON.stringify(snap).includes("cli-super-secret-oc"));
      assert.ok(!JSON.stringify(snap).includes("saved-oc-secret-123"));
    } finally {
      await hub.shutdown();
    }
  } finally {
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("Parallel review regressions: shared EventJournal hot-swap, nextSecrets redaction on factory failure & commutative --backend/--backends", async () => {
  // 1. Commutative --backend + --backends even when --backend is not inside --backends
  const a = parseDaemonCliArgs(["--backend", "opencode", "--backends", "paseo,acp"], {});
  const b = parseDaemonCliArgs(["--backends", "paseo,acp", "--backend", "opencode"], {});
  assert.equal(a.backend, "opencode");
  assert.equal(b.backend, "opencode");
  assert.deepEqual(a.enabledBackends, ["opencode", "paseo", "acp"]);
  assert.deepEqual(b.enabledBackends, ["opencode", "paseo", "acp"]);

  // 2. Shared EventJournal prevents split-brain across hot-swaps AND redacts nextSecrets on factory failure
  const dataDir = mkTmpDir("kiteon-hotswap-journal-");
  const fakeAgent = path.resolve(import.meta.dirname, "../../test/fake-acp-agent.mjs");
  const cfg = createDefaultHostConfig("HotSwap Host");
  cfg.acp.enableAgy = false;
  cfg.acp.enableZcode = false;
  cfg.acp.customEngines = [
    { id: "only-custom", name: "Only Custom", command: process.execPath, args: [fakeAgent] },
  ];
  cfg.acp.defaultEngineId = "only-custom";

  let buildCount = 0;
  let releaseSecondBuild!: () => void;
  const secondBuildGate = new Promise<void>((r) => {
    releaseSecondBuild = r;
  });

  const hub = new DaemonHub({
    dataDir,
    wsHost: "127.0.0.1",
    wsPort: 0,
    initialConfig: cfg,
    env: {},
    backendFactory: async ({ config, identityHost, journal, secrets }) => {
      buildCount += 1;
      if (buildCount === 2) {
        // Simulate failing backend factory logging/throwing newly submitted secret
        throw new Error(`Upstream rejected secret ${secrets.opencodePassword ?? ""}`);
      }
      if (buildCount === 3) {
        await secondBuildGate;
      }
      return new DaemonCore({
        dataDir,
        daemonName: config.daemonName,
        identityHost,
        journal,
        engines: [{ id: "only-custom", command: process.execPath, args: [fakeAgent] }],
        defaultEngineId: "only-custom",
      });
    },
  });

  await hub.start();
  try {
    // 2a. Failed swap with newly submitted opencodePassword MUST redact secret in logHub
    await assert.rejects(
      () =>
        hub.applyConfigAndReload({
          backend: "opencode",
          enabledBackends: ["opencode"],
          opencode: {
            url: "http://127.0.0.1:4096",
            passwordPatch: { mode: "set", value: "brand-new-oc-secret-xyz" },
          },
        }),
      /Upstream rejected/,
    );
    const leaked = hub.logHub.warn("console", "Error: brand-new-oc-secret-xyz");
    assert.ok(!leaked.message.includes("brand-new-oc-secret-xyz"));

    // 2b. Create a thread on oldBackend WHILE nextBackend is starting; after swap + oldBackend.shutdown(),
    //     shared EventJournal MUST retain the thread with zero overwrite!
    const swapPromise = hub.applyConfigAndReload({
      acp: { agyCommand: "agy-updated" },
    });
    const createdMidSwap = await hub.sessionBackend.createThread(dataDir, "only-custom", "Mid-Swap Thread");
    releaseSecondBuild();
    await swapPromise;

    const afterThreads = await hub.sessionBackend.listThreads();
    assert.ok(
      afterThreads.some((t) => t.threadId === createdMidSwap.threadId && t.title === "Mid-Swap Thread"),
      "Shared EventJournal must retain threads created during hot-swap",
    );
  } finally {
    await hub.shutdown();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("Qwen connector & Chinese ACP presets: CLI flags, lossless v1 migration, token masking/redaction, discovery & contract_verified status", async () => {
  // 1. Verify all 6 Chinese ecosystem standard ACP CLI presets are registered cleanly
  const presetIds = new Set(ACP_ENGINE_PRESETS.map((p) => p.presetId));
  for (const expectedId of ["qwen-code", "kimi-code", "qoder-cli", "codebuddy", "iflow-cli", "trae-cli"]) {
    assert.ok(presetIds.has(expectedId), `Expected Chinese ACP preset "${expectedId}" in ACP_ENGINE_PRESETS`);
  }

  // 2. CLI parsing for Qwen single/multi-backend + env overrides + strict URL checks
  const cli = parseDaemonCliArgs(
    [
      "--backends",
      "qwen,paseo,acp",
      "--qwen-url",
      "http://127.0.0.1:4190/",
      "--qwen-token",
      "cli-qwen-secret-999",
      "--allow-insecure-remote-qwen",
    ],
    {},
  );
  assert.deepEqual(cli.enabledBackends, ["qwen", "paseo", "acp"]);
  assert.equal(cli.backend, "qwen");
  assert.equal(cli.qwenUrl, "http://127.0.0.1:4190");
  assert.equal(cli.qwenToken, "cli-qwen-secret-999");
  assert.equal(cli.allowInsecureRemoteQwen, true);

  const envCli = parseDaemonCliArgs(
    ["--backend", "qwen"],
    {
      KITEON_QWEN_URL: "http://127.0.0.1:4175/",
      QWEN_SERVER_TOKEN: "env-qwen-secret-777",
    },
  );
  assert.deepEqual(envCli.enabledBackends, ["qwen"]);
  assert.equal(envCli.qwenUrl, "http://127.0.0.1:4175");
  assert.equal(envCli.qwenToken, "env-qwen-secret-777");

  assert.throws(
    () => parseDaemonCliArgs(["--qwen-url", "http://user:tok@127.0.0.1:4170"], {}),
    /must not embed credentials/i,
  );
  assert.throws(
    () => parseDaemonCliArgs(["--qwen-url", "ws://127.0.0.1:4170"], {}),
    /must use http:\/\/ or https:\/\//i,
  );

  // 3. Lossless v1 config migration (legacy config.json without `qwen` block loads cleanly)
  const dataDir = mkTmpDir("kiteon-qwen-cfg-");
  try {
    fs.writeFileSync(
      configFilePath(dataDir),
      JSON.stringify({
        version: 1,
        daemonName: "Legacy Host",
        backend: "acp",
        paseo: { url: "ws://127.0.0.1:6767/ws", allowInsecureRemote: false },
      }),
      "utf8",
    );
    const loaded = loadHostConfig(dataDir);
    assert.equal(loaded.qwen.url, "http://127.0.0.1:4170");
    assert.equal(loaded.qwen.allowInsecureRemote, false);
    assert.equal(loaded.qwen.token, undefined);

    // 4. Token masking & precedence (env overrides saved config; raw token NEVER leaks)
    loaded.qwen.token = "saved-qwen-token-123";
    saveHostConfig(dataDir, loaded);
    const publicSaved = toPublicHostConfig(loaded, {}, {});
    assert.equal(publicSaved.qwen.tokenStatus.configured, true);
    assert.equal(publicSaved.qwen.tokenStatus.source, "config");
    assert.equal(publicSaved.qwen.tokenStatus.hasSavedConfigSecret, true);
    assert.ok(!JSON.stringify(publicSaved).includes("saved-qwen-token-123"));

    const publicEnv = toPublicHostConfig(loaded, {}, { QWEN_SERVER_TOKEN: "env-qwen-token-456" });
    assert.equal(publicEnv.qwen.tokenStatus.source, "env");
    assert.equal(publicEnv.qwen.tokenStatus.hasEnvSecret, true);
    assert.ok(!JSON.stringify(publicEnv).includes("env-qwen-token-456"));

    // 5. Local discovery reports Qwen host and all Chinese ACP presets safely
    const disc = await discoverLocalHostsAndEngines(loaded, { env: { PATH: "" }, skipNetworkProbe: true });
    assert.equal(disc.qwen.url, "http://127.0.0.1:4170");
    assert.equal(disc.qwen.reachable, false);
    assert.equal(typeof disc.qwen.bridgeAvailable, "boolean");
    const discPresetIds = new Set(disc.engines.map((e) => e.presetId).filter(Boolean));
    for (const expectedId of ["qwen-code", "kimi-code", "qoder-cli", "codebuddy", "iflow-cli", "trae-cli"]) {
      assert.ok(discPresetIds.has(expectedId), `Discovery missing preset "${expectedId}"`);
    }

    // 6. DaemonHub redacts Qwen token in logs & marks Qwen engines `contract_verified`
    const fakeAgent = path.resolve(import.meta.dirname, "../../test/fake-acp-agent.mjs");
    const hub = new DaemonHub({
      dataDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: {
        ...loaded,
        backend: "qwen",
        enabledBackends: ["qwen"],
      },
      cliSecrets: { qwenToken: "cli-super-secret-qwen" },
      env: {},
      backendFactory: async ({ identityHost }) => {
        const inner = new DaemonCore({
          dataDir,
          daemonName: loaded.daemonName,
          identityHost,
          engines: [{ id: "qwen", name: "Qwen Code", command: process.execPath, args: [fakeAgent] }],
          defaultEngineId: "qwen",
        });
        return {
          identityStore: inner.identityStore,
          issuePairingToken: (ttl) => inner.issuePairingToken(ttl),
          hasValidPairingTokenId: (id) => inner.hasValidPairingTokenId(id),
          verifyAndConsumePairingProof: (id, hash, proof) =>
            inner.verifyAndConsumePairingProof(id, hash, proof),
          registerConnection: (s) => inner.registerConnection(s),
          unregisterConnection: (s) => inner.unregisterConnection(s),
          listEngines: async () => ({
            engines: [
              {
                id: "qwen",
                name: "Qwen Code",
                connectorId: "qwen",
                connectorName: "Qwen Code Server Bridge",
                models: [{ value: "qwen3-coder-plus", name: "Qwen3 Coder Plus" }],
              },
            ],
            defaultEngineId: "qwen",
          }),
          probeEngineModels: (o) => inner.probeEngineModels(o),
          listThreads: () => inner.listThreads(),
          createThread: (c, e, t, m) => inner.createThread(c, e, t, m),
          renameThread: (id, t) => inner.renameThread(id, t),
          deleteThread: (id) => inner.deleteThread(id),
          switchEngine: (id, t, o) => inner.switchEngine(id, t, o),
          subscribeThread: (id, s, sub, ep) => inner.subscribeThread(id, s, sub, ep),
          getThreadHistory: (id, cur, ep) => inner.getThreadHistory(id, cur, ep),
          unsubscribeThread: (id, sub) => inner.unsubscribeThread(id, sub),
          sendPrompt: (id, txt, cm, att) => inner.sendPrompt(id, txt, cm, att),
          cancelTurn: (id) => inner.cancelTurn(id),
          replyPermission: (id, r, o, opt, by, ex) => inner.replyPermission(id, r, o, opt, by, ex),
          setMode: (id, m) => inner.setMode(id, m),
          setConfigOption: (id, k, v) => inner.setConfigOption(id, k, v),
          getCapabilities: () => inner.getCapabilities(),
          shutdown: () => inner.shutdown(),
        };
      },
    });
    await hub.start();
    try {
      const logEntry = hub.logHub.info("backend", "Leak check cli-super-secret-qwen saved-qwen-token-123");
      assert.ok(!logEntry.message.includes("cli-super-secret-qwen"));
      assert.ok(!logEntry.message.includes("saved-qwen-token-123"));

      const staticRedacted = redactSensitiveText(
        'Authorization: Bearer qwen-raw-tok QWEN_SERVER_TOKEN=abc {"qwenToken":"xyz"}',
      );
      assert.ok(!staticRedacted.includes("qwen-raw-tok"));
      assert.ok(!staticRedacted.includes("=abc"));
      assert.ok(!staticRedacted.includes('"xyz"'));

      const snap = await hub.getStatusSnapshot();
      assert.equal(snap.engines.length, 1);
      assert.equal(snap.engines[0]?.verification, "contract_verified");
      assert.equal(snap.engines[0]?.source, "bridge");
      assert.ok(!JSON.stringify(snap).includes("cli-super-secret-qwen"));
      assert.ok(!JSON.stringify(snap).includes("saved-qwen-token-123"));
    } finally {
      await hub.shutdown();
    }
  } finally {
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("Windows tray non-blocking WinForms pump, stderr draining, and resilient browser opener", async () => {
  // 1. Static regression: NEVER call SyncTextReader.ReadLineAsync() on the WinForms STA thread
  const winScript = buildWindowsTrayScript();
  assert.ok(
    !winScript.includes("ReadLineAsync"),
    "Windows tray script must not call Console.In.ReadLineAsync() which blocks the STA UI thread in .NET Framework 4.x",
  );
  assert.ok(winScript.includes("ConcurrentQueue"));
  assert.ok(winScript.includes("StartStdinReader"));
  assert.ok(winScript.includes("TRAY:READY"));
  assert.ok(winScript.includes("GetProcessById"));
  assert.ok(!winScript.includes("Get-Process"));

  // 2. Strict loopback URL validation rejects whitespace/quotes/shell chars
  assert.equal(isValidLoopbackConsoleUrl("http://127.0.0.1:8766/auth?token=abc_123-XYZ&tab=pairing"), true);
  assert.equal(isValidLoopbackConsoleUrl('http://127.0.0.1:8766/auth?token=abc"bad'), false);
  assert.equal(isValidLoopbackConsoleUrl("http://127.0.0.1:8766/auth?token=abc bad"), false);
  assert.equal(isValidLoopbackConsoleUrl("http://127.0.0.1:8766/auth?token=abc\u0000bad"), false);

  // 3. SystemTrayController tracks TRAY:READY and drains stderr (ignoring CLIXML noise, logging real errors)
  const fakeStdin = new PassThrough();
  const fakeStdout = new PassThrough();
  const fakeStderr = new PassThrough();
  const fakeProc = Object.assign(new EventEmitter(), {
    stdin: fakeStdin,
    stdout: fakeStdout,
    stderr: fakeStderr,
    exitCode: null as number | null,
    kill() {
      this.exitCode = 0;
    },
  });
  const logs: Array<{ level: string; message: string }> = [];
  const tray = new SystemTrayController({
    platform: "win32",
    env: {},
    spawnFn: (() => fakeProc) as unknown as typeof import("node:child_process").spawn,
    onAction: () => {},
    onLog: (level, message) => logs.push({ level, message }),
  });
  assert.equal(tray.start(), true);
  assert.equal(tray.isReady, false);
  fakeStdout.write("TRAY:READY\n");
  fakeStderr.write("#< CLIXML\r\n<Objs Version=\"1.1.0.1\"></Objs>\n");
  fakeStderr.write("Unexpected tray warning line\n");
  await waitUntil(() => tray.isReady && logs.some((l) => l.message.includes("Unexpected tray warning line")));
  assert.equal(tray.isReady, true);
  assert.ok(logs.some((l) => l.level === "warn" && l.message.includes("Unexpected tray warning line")));
  assert.ok(!logs.some((l) => l.message.includes("CLIXML")));
  tray.stop();

  // 4. Windows browser opener passes validated URL only via KITEON_OPEN_URL env var + EncodedCommand fallback
  let capturedCmd = "";
  let capturedArgs: string[] = [];
  let capturedEnvUrl = "";
  let capturedDetached: boolean | undefined;
  let capturedWindowsHide: boolean | undefined;
  const okOpen = openLoopbackBrowserUrl("http://127.0.0.1:8766/auth?token=validTok_1", {
    platform: "win32",
    spawnFn: ((
      cmd: string,
      args: string[],
      opts: { env?: NodeJS.ProcessEnv; detached?: boolean; windowsHide?: boolean },
    ) => {
      capturedCmd = cmd;
      capturedArgs = args;
      capturedEnvUrl = opts?.env?.KITEON_OPEN_URL ?? "";
      capturedDetached = opts?.detached;
      capturedWindowsHide = opts?.windowsHide;
      return Object.assign(new EventEmitter(), { unref() {} });
    }) as unknown as typeof import("node:child_process").spawn,
  });
  assert.equal(okOpen, true);
  assert.equal(capturedCmd, "powershell.exe");
  assert.equal(capturedEnvUrl, "http://127.0.0.1:8766/auth?token=validTok_1");
  // Regression: detached:true on win32 causes PowerShell 5.1 to silently exit 0 without executing
  assert.notEqual(capturedDetached, true);
  assert.equal(capturedWindowsHide, true);
  const encIdx = capturedArgs.indexOf("-EncodedCommand");
  assert.ok(encIdx >= 0 && typeof capturedArgs[encIdx + 1] === "string");
  const decodedOpenScript = Buffer.from(capturedArgs[encIdx + 1]!, "base64").toString("utf16le");
  assert.ok(decodedOpenScript.includes("UseShellExecute = $true"));
  assert.ok(decodedOpenScript.includes("ExitCode -eq 0 -or $p.ExitCode -eq 24"));
  assert.ok(decodedOpenScript.includes("App Paths"));
  assert.ok(decodedOpenScript.includes("$httpExe"));

  // 4b. Mode separation: default_only omits App Paths fallback; fallback_only skips default URL launch
  const defaultOnlyScript = buildWindowsBrowserOpenScript({ mode: "default_only" });
  assert.ok(defaultOnlyScript.includes("$psi.FileName = $u"));
  assert.ok(!defaultOnlyScript.includes("App Paths"));

  const fallbackOnlyScript = buildWindowsBrowserOpenScript({ fallbackOnly: true });
  assert.ok(!fallbackOnlyScript.includes("$psi.FileName = $u"));
  assert.ok(fallbackOnlyScript.includes("$httpExe"));
  assert.ok(fallbackOnlyScript.includes("OrdinalIgnoreCase"));

  // 4c. Token-verified browser fallback triggers ONLY when default browser did not consume launch token
  const callsPending: Array<{ url: string; mode?: string; fallbackOnly?: boolean }> = [];
  let fallbackNotified = 0;
  openConsoleUrlWithFallback({
    url: "http://127.0.0.1:8766/auth?token=stillPendingTok",
    token: "stillPendingTok",
    platform: "win32",
    fallbackDelayMs: 60,
    isTokenPending: () => true,
    openFn: (url, opts) => {
      callsPending.push({ url, mode: opts?.mode, fallbackOnly: opts?.fallbackOnly });
      return true;
    },
    onFallback: () => {
      fallbackNotified += 1;
    },
  });
  await waitUntil(() => callsPending.length === 2);
  assert.equal(callsPending.length, 2);
  assert.equal(callsPending[0]?.mode, "default_only");
  assert.equal(callsPending[1]?.mode, "fallback_only");
  assert.equal(callsPending[1]?.fallbackOnly, true);
  assert.equal(fallbackNotified, 1);

  const callsConsumed: Array<{ url: string; fallbackOnly?: boolean }> = [];
  let consumedSettled = false;
  openConsoleUrlWithFallback({
    url: "http://127.0.0.1:8766/auth?token=consumedTok",
    token: "consumedTok",
    platform: "win32",
    fallbackDelayMs: 60,
    isTokenPending: () => false,
    openFn: (url, opts) => {
      callsConsumed.push({ url, fallbackOnly: opts?.fallbackOnly });
      return true;
    },
    onSettled: () => {
      consumedSettled = true;
    },
  });
  await waitUntil(() => consumedSettled);
  assert.equal(callsConsumed.length, 1);

  const callsCancelled: Array<{ url: string; fallbackOnly?: boolean }> = [];
  let cancelSettled = false;
  const cancelHandle = openConsoleUrlWithFallback({
    url: "http://127.0.0.1:8766/auth?token=cancelTok",
    token: "cancelTok",
    platform: "win32",
    fallbackDelayMs: 80,
    isTokenPending: () => true,
    openFn: (url, opts) => {
      callsCancelled.push({ url, fallbackOnly: opts?.fallbackOnly });
      return true;
    },
    onSettled: () => {
      cancelSettled = true;
    },
  });
  cancelHandle.cancelFallback();
  await waitUntil(() => cancelSettled);
  assert.equal(callsCancelled.length, 1);

  // 5. Real Windows live regression: WinForms message pump MUST emit TRAY:READY with stdin left open & silent
  if (process.platform === "win32") {
    const encoded = Buffer.from(winScript, "utf16le").toString("base64");
    const proc = nodeSpawn(
      "powershell.exe",
      ["-NoProfile", "-NonInteractive", "-STA", "-WindowStyle", "Hidden", "-EncodedCommand", encoded],
      {
        env: { ...process.env, KITEON_PARENT_PID: String(process.pid), KITEON_TRAY_STATUS: "Kiteon Regression" },
        stdio: ["pipe", "pipe", "pipe"],
        shell: false,
        windowsHide: true,
      },
    );
    try {
      let stdoutBuf = "";
      let stderrBuf = "";
      proc.stderr?.setEncoding("utf8");
      proc.stderr?.on("data", (d: string) => {
        stderrBuf += d;
      });
      await new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => {
          reject(new Error(`Windows tray message pump deadlocked (no TRAY:READY within 5s); stderr=${stderrBuf}`));
        }, 5000);
        proc.stdout?.setEncoding("utf8");
        proc.stdout?.on("data", (chunk: string) => {
          stdoutBuf += chunk;
          if (stdoutBuf.includes("TRAY:READY")) {
            clearTimeout(timer);
            resolve();
          }
        });
        proc.once("close", (code) => {
          clearTimeout(timer);
          reject(new Error(`Windows tray exited prematurely (code=${code}) before TRAY:READY; stderr=${stderrBuf}`));
        });
      });

      // Live STATUS update while running, followed by clean QUIT
      proc.stdin?.write("STATUS:Kiteon (2 Backends · LAN)\n");
      await new Promise((r) => setTimeout(r, 250));
      assert.equal(proc.exitCode, null, "Tray should remain alive after STATUS update");

      const exitCode = await new Promise<number | null>((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error("Tray did not exit cleanly after QUIT")), 4000);
        proc.once("close", (code) => {
          clearTimeout(timer);
          resolve(code);
        });
        proc.stdin?.write("QUIT\n");
        proc.stdin?.end();
      });
      assert.equal(exitCode, 0);
    } finally {
      if (proc.exitCode === null) {
        proc.kill();
      }
    }

    // 6. Real Windows regression: PowerShell -EncodedCommand with stdio:ignore + windowsHide:true + detached:false MUST execute
    const probeDir = mkTmpDir("kiteon-ps-exec-");
    const markerFile = path.join(probeDir, "ran.txt");
    try {
      const probeScript = "Set-Content -LiteralPath $env:KITEON_MARKER_FILE -Value 'RAN_OK'";
      const probeEncoded = Buffer.from(probeScript, "utf16le").toString("base64");
      const probeProc = nodeSpawn(
        "powershell.exe",
        ["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-EncodedCommand", probeEncoded],
        {
          env: { ...process.env, KITEON_MARKER_FILE: markerFile },
          stdio: "ignore",
          shell: false,
          windowsHide: true,
          detached: false,
        },
      );
      await new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error("PowerShell probe timed out")), 5000);
        probeProc.once("close", (code) => {
          clearTimeout(timer);
          if (code === 0) resolve();
          else reject(new Error(`PowerShell probe exited with code ${code}`));
        });
      });
      assert.equal(fs.existsSync(markerFile), true, "PowerShell script must actually execute (not no-op)");
      assert.equal(fs.readFileSync(markerFile, "utf8").trim(), "RAN_OK");
    } finally {
      fs.rmSync(probeDir, { recursive: true, force: true });
    }
  }
});

test("Desktop shortcuts: ICO generator, launch target resolution, isolated Windows .lnk lifecycle, and Console /api/shortcuts guards", async () => {
  // 0. --foreground CLI flag is accepted cleanly for Windows launcher parity
  const fgParsed = parseDaemonCliArgs(["--foreground", "--no-open"]);
  assert.equal(fgParsed.openBrowser, false);

  // 1. Deterministic PNG-in-ICO generator
  const ico1 = buildKiteonIcoBuffer();
  const ico2 = buildKiteonIcoBuffer();
  assert.deepEqual(ico1, ico2, "Kiteon ICO generation must be byte-deterministic");
  assert.equal(ico1.readUInt16LE(0), 0);
  assert.equal(ico1.readUInt16LE(2), 1); // ICO type
  assert.equal(ico1.readUInt16LE(4), 1); // 1 image
  assert.equal(ico1[6], 32);
  assert.equal(ico1[7], 32);
  assert.deepEqual(ico1.subarray(22, 30), Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]));

  // 2. Non-Windows platform returns supported=false gracefully
  const linuxStatus = await getDesktopShortcutStatus({
    dataDir: mkTmpDir("kiteon-sc-linux-"),
    platform: "linux",
  });
  assert.equal(linuxStatus.supported, false);
  assert.equal(linuxStatus.desktopShortcut, false);
  assert.equal(linuxStatus.autoStart, false);

  // 3. Launch target resolution distinguishes standalone vs portable bundles
  const fakeRoot = mkTmpDir("kiteon-sc-layout-");
  try {
    const standaloneEntry = path.join(fakeRoot, "win", "app", "bin", "kiteon-daemon.mjs");
    const standalonePs = path.join(fakeRoot, "win", "app", "bin", "launch-hidden.ps1");
    const standaloneNode = path.join(fakeRoot, "win", "app", "runtime", "node", "node.exe");
    const standaloneBat = path.join(fakeRoot, "win", "Start Kiteon.bat");
    fs.mkdirSync(path.dirname(standaloneEntry), { recursive: true });
    fs.mkdirSync(path.dirname(standaloneNode), { recursive: true });
    fs.writeFileSync(standaloneEntry, "// entry", "utf8");
    fs.writeFileSync(standalonePs, "# ps", "utf8");
    fs.writeFileSync(standaloneNode, "MZ", "utf8");
    fs.writeFileSync(standaloneBat, "@echo off", "utf8");

    const resolvedStandalone = resolveDaemonLaunchTarget({
      dataDir: path.join(fakeRoot, "data"),
      argv1: standaloneEntry,
      execPath: process.execPath,
    });
    assert.ok(resolvedStandalone);
    assert.equal(resolvedStandalone.kind, "standalone");
    assert.equal(resolvedStandalone.nodeExe, standaloneNode);
    assert.equal(resolvedStandalone.hiddenScriptPath, standalonePs);

    const portableEntry = path.join(fakeRoot, "port", "bin", "kiteon-daemon.mjs");
    const portablePs = path.join(fakeRoot, "port", "bin", "launch-hidden.ps1");
    fs.mkdirSync(path.dirname(portableEntry), { recursive: true });
    fs.writeFileSync(portableEntry, "// entry", "utf8");
    fs.writeFileSync(portablePs, "# ps", "utf8");

    const resolvedPortable = resolveDaemonLaunchTarget({
      dataDir: path.join(fakeRoot, "data"),
      argv1: portableEntry,
      execPath: process.execPath,
    });
    assert.ok(resolvedPortable);
    assert.equal(resolvedPortable.kind, "portable");
    assert.equal(resolvedPortable.hiddenScriptPath, portablePs);

    // 4. Real Windows isolated .lnk lifecycle + .NET Icon validation + PowerShell parse check
    if (process.platform === "win32") {
      const isoData = path.join(fakeRoot, "iso-data");
      const isoDesktop = path.join(fakeRoot, "iso-desktop");
      const isoStartup = path.join(fakeRoot, "iso-startup");
      fs.mkdirSync(isoDesktop, { recursive: true });
      fs.mkdirSync(isoStartup, { recursive: true });

      const initial = await getDesktopShortcutStatus({
        dataDir: isoData,
        argv1: standaloneEntry,
        execPath: process.execPath,
        // Inherited KITEON_SC_* env vars must be ignored on status reads
        env: { ...process.env, KITEON_SC_ACTION: "apply", KITEON_SC_SET_DESKTOP: "1" },
        desktopDirOverride: isoDesktop,
        startupDirOverride: isoStartup,
      });
      assert.equal(initial.supported, true);
      assert.equal(initial.desktopShortcut, false);
      assert.equal(initial.autoStart, false);

      const enabled = await updateDesktopShortcuts(
        {
          dataDir: isoData,
          argv1: standaloneEntry,
          execPath: process.execPath,
          desktopDirOverride: isoDesktop,
          startupDirOverride: isoStartup,
        },
        { desktopShortcut: true, autoStart: true },
      );
      assert.equal(enabled.desktopShortcut, true);
      assert.equal(enabled.autoStart, true);
      assert.equal(fs.existsSync(path.join(isoDesktop, "Kiteon.lnk")), true);
      assert.equal(fs.existsSync(path.join(isoStartup, "Kiteon.lnk")), true);
      assert.equal(fs.existsSync(path.join(isoData, "kiteon.ico")), true);

      // Verify .NET loads generated ICO and Startup .lnk has -NoOpen while Desktop .lnk does not
      const inspectScript = [
        "$ErrorActionPreference = 'Stop'",
        "Add-Type -AssemblyName System.Drawing",
        "$ic = New-Object System.Drawing.Icon($env:KITEON_TEST_ICO)",
        "if ($ic.Width -ne 32 -or $ic.Height -ne 32) { throw 'Bad ICO dimensions' }",
        "$ic.Dispose()",
        "$sh = New-Object -ComObject WScript.Shell",
        "$d = $sh.CreateShortcut($env:KITEON_TEST_DLNK)",
        "$s = $sh.CreateShortcut($env:KITEON_TEST_SLNK)",
        "if ($d.WindowStyle -ne 7 -or $s.WindowStyle -ne 7) { throw 'Expected minimized WindowStyle=7' }",
        "if ($d.Arguments -match '-NoOpen') { throw 'Desktop shortcut must not pass -NoOpen' }",
        "if ($s.Arguments -notmatch '-NoOpen') { throw 'Startup shortcut must pass -NoOpen' }",
        "if ($d.Arguments -notmatch '-DataDir') { throw 'Desktop shortcut must preserve -DataDir' }",
        "if ($s.Arguments -notmatch '-DataDir') { throw 'Startup shortcut must preserve -DataDir' }",
        "$errs = $null",
        "[System.Management.Automation.Language.Parser]::ParseFile($env:KITEON_TEST_PS_FILE, [ref]$null, [ref]$errs) | Out-Null",
        "if ($errs.Count -gt 0) { throw $errs[0].Message }",
        "Write-Output 'WIN_SHORTCUTS_OK'",
      ].join("\n");
      const psFileProbe = path.join(isoData, "parse-check-launch.ps1");
      fs.writeFileSync(psFileProbe, `\ufeff${buildDataDirHiddenLauncherScript()}`, { encoding: "utf8" });
      const inspectEncoded = Buffer.from(inspectScript, "utf16le").toString("base64");
      const out = await new Promise<string>((resolve, reject) => {
        const p = nodeSpawn(
          "powershell.exe",
          ["-NoProfile", "-NonInteractive", "-EncodedCommand", inspectEncoded],
          {
            env: {
              ...process.env,
              KITEON_TEST_ICO: path.join(isoData, "kiteon.ico"),
              KITEON_TEST_DLNK: path.join(isoDesktop, "Kiteon.lnk"),
              KITEON_TEST_SLNK: path.join(isoStartup, "Kiteon.lnk"),
              KITEON_TEST_PS_FILE: psFileProbe,
            },
            stdio: ["ignore", "pipe", "pipe"],
            windowsHide: true,
          },
        );
        let stdout = "";
        let stderr = "";
        p.stdout?.on("data", (d) => (stdout += String(d)));
        p.stderr?.on("data", (d) => (stderr += String(d)));
        p.once("close", (code) =>
          code === 0 ? resolve(stdout.trim()) : reject(new Error(`Inspect failed (${code}): ${stderr}`)),
        );
      });
      assert.equal(out, "WIN_SHORTCUTS_OK");

      const disabled = await updateDesktopShortcuts(
        {
          dataDir: isoData,
          argv1: standaloneEntry,
          execPath: process.execPath,
          desktopDirOverride: isoDesktop,
          startupDirOverride: isoStartup,
        },
        { desktopShortcut: false, autoStart: false },
      );
      assert.equal(disabled.desktopShortcut, false);
      assert.equal(disabled.autoStart, false);
      assert.equal(fs.existsSync(path.join(isoDesktop, "Kiteon.lnk")), false);
      assert.equal(fs.existsSync(path.join(isoStartup, "Kiteon.lnk")), false);
    }
  } finally {
    fs.rmSync(fakeRoot, { recursive: true, force: true });
  }

  // 5. Console /api/shortcuts auth, CSRF, and mutation validation
  const dataDir = mkTmpDir("kiteon-sc-api-");
  const hub = new DaemonHub({
    dataDir,
    wsHost: "127.0.0.1",
    wsPort: 0,
    initialConfig: createDefaultHostConfig("ShortcutTestHost"),
    backendFactory: async ({ identityHost }) =>
      new DaemonCore({
        dataDir,
        daemonName: "ShortcutTestHost",
        identityHost,
        engines: [],
      }),
  });
  let mockDesktop = false;
  let mockAutoStart = false;
  const consoleServer = new KiteonConsoleServer({
    hub,
    port: 0,
    getShortcuts: async () => ({
      supported: true,
      platform: "win32",
      desktopShortcut: mockDesktop,
      autoStart: mockAutoStart,
      launchKind: "standalone",
    }),
    setShortcuts: async (mutation) => {
      if (typeof mutation.desktopShortcut === "boolean") mockDesktop = mutation.desktopShortcut;
      if (typeof mutation.autoStart === "boolean") mockAutoStart = mutation.autoStart;
      return {
        supported: true,
        platform: "win32",
        desktopShortcut: mockDesktop,
        autoStart: mockAutoStart,
        launchKind: "standalone",
      };
    },
  });
  await hub.start();
  await consoleServer.start();
  try {
    const base = consoleServer.baseUrl;
    const unauth = await fetch(`${base}/api/shortcuts`);
    assert.equal(unauth.status, 401);

    const { token } = consoleServer.issueLaunchToken();
    const authRes = await fetch(`${base}/auth?token=${encodeURIComponent(token)}`, { redirect: "manual" });
    const cookie = authRes.headers.get("set-cookie")?.split(";")[0] ?? "";
    assert.ok(cookie);

    const getRes = await fetch(`${base}/api/shortcuts`, { headers: { Cookie: cookie } });
    assert.equal(getRes.status, 200);
    const getJson = (await getRes.json()) as { ok: boolean; shortcuts: { desktopShortcut: boolean; autoStart: boolean } };
    assert.equal(getJson.shortcuts.desktopShortcut, false);

    // Reject missing Origin (CSRF protection)
    const noOrigin = await fetch(`${base}/api/shortcuts`, {
      method: "POST",
      headers: { Cookie: cookie, "Content-Type": "application/json" },
      body: JSON.stringify({ desktopShortcut: true }),
    });
    assert.equal(noOrigin.status, 403);

    // Reject empty mutation payload
    const badBody = await fetch(`${base}/api/shortcuts`, {
      method: "POST",
      headers: { Cookie: cookie, Origin: base, "Content-Type": "application/json" },
      body: JSON.stringify({}),
    });
    assert.equal(badBody.status, 400);

    // Valid mutation succeeds
    const okPost = await fetch(`${base}/api/shortcuts`, {
      method: "POST",
      headers: { Cookie: cookie, Origin: base, "Content-Type": "application/json" },
      body: JSON.stringify({ desktopShortcut: true, autoStart: true }),
    });
    assert.equal(okPost.status, 200);
    const postJson = (await okPost.json()) as { ok: boolean; shortcuts: { desktopShortcut: boolean; autoStart: boolean } };
    assert.equal(postJson.shortcuts.desktopShortcut, true);
    assert.equal(postJson.shortcuts.autoStart, true);
  } finally {
    await consoleServer.close();
    await hub.shutdown();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test("Console cookie-tossing resilience, error redaction, session TTL expiry, KITEON_LOCAL_ONLY=1 bind, and CLI silent-launch & corrupt config.json resilience", async () => {
  const dir = mkTmpDir("kiteon-console-p2-");
  const dataDir = path.join(dir, "data");
  const cfg = createDefaultHostConfig("SecTest");
  cfg.relay.accessToken = "secret-relay-token-abc123";
  const hub = new DaemonHub({
    dataDir,
    wsHost: "127.0.0.1",
    wsPort: 0,
    initialConfig: cfg,
    backendFactory: async ({ identityHost }) =>
      new DaemonCore({ dataDir, daemonName: "SecTest", identityHost, engines: [] }),
  });
  const consoleSrv = new KiteonConsoleServer({
    hub,
    port: 0,
    sessionIdleTtlMs: 90,
    sessionMaxTtlMs: 180,
    setShortcuts: async () => {
      throw new Error(`Failed with https://bob:superPass99@host/path and ${cfg.relay.accessToken}`);
    },
  });

  await hub.start();
  await consoleSrv.start();
  try {
    const base = consoleSrv.baseUrl;
    const { token } = consoleSrv.issueLaunchToken();
    const authRes = await fetch(`${base}/auth?token=${encodeURIComponent(token)}`, { redirect: "manual" });
    const realCookie = authRes.headers.get("set-cookie")?.split(";")[0] ?? "";
    assert.ok(realCookie);

    // 1. Cookie-tossing resilience: decoy cookies before OR after real cookie still authenticate
    const tossedBefore = await fetch(`${base}/api/status`, {
      headers: { Cookie: `kiteon_console=evil_decoy; ${realCookie}` },
    });
    assert.equal(tossedBefore.status, 200);
    const tossedAfter = await fetch(`${base}/api/status`, {
      headers: { Cookie: `${realCookie}; kiteon_console=evil_decoy_2` },
    });
    assert.equal(tossedAfter.status, 200);

    // 2. Console error responses redact secrets and scheme://user:pass@ URLs
    const errRes = await fetch(`${base}/api/shortcuts`, {
      method: "POST",
      headers: { Cookie: realCookie, Origin: base, "Content-Type": "application/json" },
      body: JSON.stringify({ desktopShortcut: true }),
    });
    assert.equal(errRes.status, 400);
    const errJson = (await errRes.json()) as { error: string };
    assert.equal(errJson.error.includes("superPass99"), false);
    assert.equal(errJson.error.includes("secret-relay-token-abc123"), false);
    assert.ok(errJson.error.includes("[REDACTED]"));

    // 3. Session TTL expiry rejects cookie after idle/max TTL elapses
    await waitUntil(async () => {
      const probe = await fetch(`${base}/api/status`, { headers: { Cookie: realCookie } });
      return probe.status === 401;
    }, 2_000, 30);
  } finally {
    await consoleSrv.close();
    await hub.shutdown();
  }

  // 4. Real KITEON_LOCAL_ONLY=1 loopback bind check
  const localOpts = parseDaemonCliArgs([], { KITEON_LOCAL_ONLY: "1" });
  assert.equal(localOpts.host, "127.0.0.1");
  const localHub = new DaemonHub({
    dataDir: path.join(dir, "local-data"),
    wsHost: localOpts.host,
    wsPort: 0,
    initialConfig: createDefaultHostConfig("LocalOnlyHost"),
    backendFactory: async ({ identityHost }) =>
      new DaemonCore({ dataDir: path.join(dir, "local-data"), daemonName: "LocalOnlyHost", identityHost, engines: [] }),
  });
  try {
    const addr = await localHub.start();
    assert.equal(addr.host, "127.0.0.1");
    const endpoints = localHub.getLanEndpoints();
    assert.equal(endpoints.length, 1);
    assert.match(endpoints[0]!.url, /^ws:\/\/127\.0\.0\.1:\d+\/ws$/);
  } finally {
    await localHub.shutdown();
  }

  // 5. Real CLI KITEON_SILENT_LAUNCH=1 stdout redaction + corrupt config.json fallback without overwriting disk
  const cliDataDir = path.join(dir, "cli-silent-data");
  fs.mkdirSync(cliDataDir, { recursive: true });
  const corruptCfgPath = configFilePath(cliDataDir);
  const corruptPayload = "{ invalid json from external edit";
  fs.writeFileSync(corruptCfgPath, corruptPayload, "utf8");
  const cliEntry = path.resolve(import.meta.dirname, "../src/cli.js");
  const cliProc = nodeSpawn(
    process.execPath,
    [
      cliEntry,
      "--data-dir",
      cliDataDir,
      "--port",
      "0",
      "--console-port",
      "0",
      "--no-open",
      "--no-tray",
      "--no-qr",
    ],
    {
      env: { ...process.env, KITEON_SILENT_LAUNCH: "1" },
      stdio: ["ignore", "pipe", "pipe"],
      windowsHide: true,
    },
  );
  try {
    let cliStdout = "";
    let cliStderr = "";
    cliProc.stdout?.on("data", (d) => (cliStdout += String(d)));
    cliProc.stderr?.on("data", (d) => (cliStderr += String(d)));
    await waitUntil(() => cliStdout.includes("Primary URI:"), 6_000, 30);
    // Neither raw pairing tok= nor raw one-time console token= may appear in stdout!
    assert.equal(/[?&]tok=[A-Za-z0-9_-]{8,}/.test(cliStdout), false, `Raw pairing tok leaked in stdout: ${cliStdout}`);
    assert.equal(/[?&]token=[A-Za-z0-9_-]{8,}/.test(cliStdout), false, `Raw console token leaked in stdout: ${cliStdout}`);
    assert.ok(cliStdout.includes("[REDACTED]") || cliStdout.includes("suppressed in silent launch"));
    assert.match(cliStderr, /Failed to load config\.json/i);
    // Corrupt config.json on disk must NOT be overwritten
    assert.equal(fs.readFileSync(corruptCfgPath, "utf8"), corruptPayload);
  } finally {
    cliProc.kill("SIGTERM");
    await new Promise<void>((resolve) => {
      const t = setTimeout(resolve, 1500);
      cliProc.once("close", () => {
        clearTimeout(t);
        resolve();
      });
    });
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
