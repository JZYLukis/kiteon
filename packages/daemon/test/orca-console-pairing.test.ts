import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { CONSOLE_APP_JS } from "../src/console/console-client-js.js";
import { CONSOLE_ORCA_PAIRING_JS } from "../src/console/console-orca-js.js";
import { KiteonConsoleServer } from "../src/console/console-server.js";
import { KiteonSessionBackend } from "../src/core/backend.js";
import { DaemonCore } from "../src/core/daemon-core.js";
import { createBackendFromHostConfig, OrcaBridgeModuleLike } from "../src/runtime/backend-factory.js";
import { DaemonHub } from "../src/runtime/daemon-hub.js";
import { createDefaultHostConfig, loadHostConfig } from "../src/runtime/host-config.js";

function makeFakePairingInput(endpoint: string, pubSeed: number, token: string): {
  uri: string;
  fingerprint: string;
  pubB64: string;
} {
  const pubBytes = Buffer.alloc(32, pubSeed);
  const pubB64 = pubBytes.toString("base64");
  const hex = crypto.createHash("sha256").update(pubBytes).digest().subarray(0, 8).toString("hex").toUpperCase();
  const fingerprint = `${hex.slice(0, 4)} ${hex.slice(4, 8)} ${hex.slice(8, 12)} ${hex.slice(12, 16)}`;
  const code = Buffer.from(
    JSON.stringify({ v: 2, endpoint, publicKeyB64: pubB64, deviceToken: token, scope: "mobile", host: { installationId: "11111111-2222-4333-8444-555555555555" } }),
    "utf8",
  ).toString("base64url");
  return { uri: `orca://pair?code=${code}`, fingerprint, pubB64 };
}

function makeFakeOrcaModule(state: { failHandshake?: boolean; credSeq: number }): OrcaBridgeModuleLike {
  return {
    createOrcaBridgeBackend: async () => { throw new Error("not used directly"); },
    parseOrcaPairingInput: (raw: string) => {
      const code = new URL(raw).searchParams.get("code")!;
      const payload = JSON.parse(Buffer.from(code, "base64url").toString("utf8"));
      const pubBytes = Buffer.from(payload.publicKeyB64, "base64");
      const hex = crypto.createHash("sha256").update(pubBytes).digest().subarray(0, 8).toString("hex").toUpperCase();
      const fingerprint = `${hex.slice(0, 4)} ${hex.slice(4, 8)} ${hex.slice(8, 12)} ${hex.slice(12, 16)}`;
      const isLan = payload.endpoint.startsWith("ws://192.168.");
      return {
        endpoint: payload.endpoint, endpointKind: isLan ? "lan" : "loopback",
        hostPublicKeyB64: payload.publicKeyB64, hostKeyFingerprint: fingerprint,
        deviceToken: payload.deviceToken, scope: payload.scope, hasRelay: false,
        installationIdPrefix: "11111111", requiresInsecureRemoteConfirm: isLan,
      };
    },
    runOrcaPairingHandshake: async (parsed: unknown) => {
      if (state.failHandshake) throw new Error("Simulated handshake failure");
      const p = parsed as Record<string, unknown>;
      state.credSeq += 1;
      return {
        version: 1, v: 2, endpoint: p.endpoint, endpointKind: p.endpointKind,
        hostPublicKeyB64: p.hostPublicKeyB64, hostKeyFingerprint: p.hostKeyFingerprint,
        authKind: "device-key", deviceId: `dev_console_${state.credSeq}`,
        deviceEd25519PublicKeyB64: Buffer.alloc(32, 7).toString("base64"),
        deviceEd25519PrivateKeyB64: `priv_super_secret_seed_value_${state.credSeq}`,
        hasRelay: false, preferredCipher: "aes-256-gcm", v2Latched: true, pairedAt: 1000, updatedAt: 1000 + state.credSeq,
      };
    },
    readOrcaPairingCredentials: (dir: string) => {
      const fp = path.join(dir, "orca-pairing.json");
      return fs.existsSync(fp) ? JSON.parse(fs.readFileSync(fp, "utf8")) : null;
    },
    saveOrcaPairingCredentials: (dir: string, creds: unknown) => {
      fs.writeFileSync(path.join(dir, "orca-pairing.json"), JSON.stringify(creds), { mode: 0o600 });
      return creds;
    },
    deleteOrcaPairingCredentials: (dir: string) => {
      const fp = path.join(dir, "orca-pairing.json");
      if (!fs.existsSync(fp)) return false;
      fs.unlinkSync(fp);
      return true;
    },
    readOrcaPairingFileHash: () => "",
    toPublicOrcaPairingStatus: (creds: unknown) => {
      const c = creds as Record<string, unknown> | null;
      return c ? { paired: true, authKind: c.authKind, endpoint: c.endpoint, hostKeyFingerprint: c.hostKeyFingerprint } : { paired: false };
    },
    extractOrcaSecrets: (creds: unknown) => {
      const c = creds as Record<string, unknown> | null;
      return c && typeof c.deviceEd25519PrivateKeyB64 === "string" ? [c.deviceEd25519PrivateKeyB64] : [];
    },
  };
}

async function loginConsole(server: KiteonConsoleServer): Promise<string> {
  const res = await fetch(server.buildOneTimeLaunchTicket().url, { redirect: "manual" });
  assert.equal(res.status, 303);
  return res.headers.get("set-cookie")!.split(";")[0]!;
}

describe("Orca console two-step pairing routes, CSP hygiene & P0-3 reload/unpair", () => {
  it("enforces session binding, fingerprint, single-use, LAN confirm, >48 KiB reject, 8-entry eviction, same-URL re-pair reload, rollback, and secret isolation", async () => {
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("style="), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("checkbox-row"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("kiteonSyncExternalStatus"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("confirmBtn.disabled = true"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("parseJsonSafe"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("installationIdPrefix"), true);

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-console-"));
    const cfg = createDefaultHostConfig("Test Hub");
    cfg.backend = "acp";
    cfg.enabledBackends = ["acp"];
    cfg.acp.enableAgy = false;
    cfg.acp.enableZcode = false;
    cfg.acp.customEngines = [{ id: "echo", name: "Echo", command: process.execPath, args: ["-e", ""] }];

    const modState = { failHandshake: false, credSeq: 0 };
    let backendFactoryCalls = 0;
    let failNextReload = false;
    const hub = new DaemonHub({
      dataDir: tmpDir, wsHost: "127.0.0.1", wsPort: 0, initialConfig: cfg,
      backendFactory: async (params): Promise<KiteonSessionBackend> => {
        backendFactoryCalls += 1;
        if (failNextReload) { failNextReload = false; throw new Error("Simulated reload failure"); }
        return new DaemonCore({
          dataDir: params.dataDir, daemonName: params.config.daemonName, identityHost: params.identityHost,
          engines: [{ id: "echo", name: "Echo", command: process.execPath, args: ["-e", ""] }], defaultEngineId: "echo",
        });
      },
      orcaBridgeLoader: async () => makeFakeOrcaModule(modState),
    });
    await hub.start();
    const server = new KiteonConsoleServer({ hub, port: 0 });
    await server.start();

    try {
      const sidA = await loginConsole(server);
      const sidB = await loginConsole(server);
      const origin = server.baseUrl;
      const sample = makeFakePairingInput("ws://127.0.0.1:6768", 9, "tok_secret_pair_987654");
      const post = (p: string, body: unknown, cookie: string) =>
        fetch(`${origin}${p}`, { method: "POST", headers: { "Content-Type": "application/json", Origin: origin, Cookie: cookie }, body: JSON.stringify(body) });

      // >48 KiB input rejected
      const tooBig = await post("/api/orca/pair/preview", { pairingInput: "a".repeat(50 * 1024) }, sidA);
      assert.equal(tooBig.status, 400);

      // Non-loopback ws:// requires explicit allowInsecureRemote confirm (previewConsumed: false)
      const lan = makeFakePairingInput("ws://192.168.1.40:6768", 4, "tok_lan_secret_1111");
      const lanPrev = (await (await post("/api/orca/pair/preview", { pairingInput: lan.uri }, sidA)).json()) as { preview: { previewToken: string; requiresInsecureRemoteConfirm: boolean } };
      assert.equal(lanPrev.preview.requiresInsecureRemoteConfirm, true);
      const lanDenyRes = await post("/api/orca/pair/confirm", { previewToken: lanPrev.preview.previewToken, expectedFingerprint: lan.fingerprint }, sidA);
      assert.equal(lanDenyRes.status, 400);
      assert.equal(((await lanDenyRes.json()) as { previewConsumed?: boolean }).previewConsumed, false);

      // Preview 9 times evicts oldest token (max 8)
      const tokens: string[] = [];
      for (let i = 0; i < 9; i += 1) {
        const r = (await (await post("/api/orca/pair/preview", { pairingInput: sample.uri }, sidA)).json()) as { preview: { previewToken: string } };
        tokens.push(r.preview.previewToken);
      }
      assert.equal((await post("/api/orca/pair/confirm", { previewToken: tokens[0], expectedFingerprint: sample.fingerprint }, sidA)).status, 400);

      // Cross-session rejected & wrong fingerprint rejected
      const previewToken = tokens[8]!;
      assert.equal((await post("/api/orca/pair/confirm", { previewToken, expectedFingerprint: sample.fingerprint }, sidB)).status, 403);
      assert.equal((await post("/api/orca/pair/confirm", { previewToken, expectedFingerprint: "0000 0000 0000 0000" }, sidA)).status, 400);

      // Handshake failure leaves disk untouched & consumes previewToken (previewConsumed: true)
      modState.failHandshake = true;
      const hsFailRes = await post("/api/orca/pair/confirm", { previewToken, expectedFingerprint: sample.fingerprint }, sidA);
      assert.equal(hsFailRes.status, 400);
      assert.equal(((await hsFailRes.json()) as { previewConsumed?: boolean }).previewConsumed, true);
      assert.equal(fs.existsSync(path.join(tmpDir, "orca-pairing.json")), false);
      assert.equal((await post("/api/orca/pair/confirm", { previewToken, expectedFingerprint: sample.fingerprint }, sidA)).status, 400);

      // Reload failure on fresh pair deletes orca-pairing.json
      modState.failHandshake = false;
      failNextReload = true;
      const pFail = (await (await post("/api/orca/pair/preview", { pairingInput: sample.uri }, sidA)).json()) as { preview: { previewToken: string } };
      assert.equal((await post("/api/orca/pair/confirm", { previewToken: pFail.preview.previewToken, expectedFingerprint: sample.fingerprint }, sidA)).status, 400);
      assert.equal(fs.existsSync(path.join(tmpDir, "orca-pairing.json")), false);

      // Populate startup discovery cache while unpaired (paired: false)
      await hub.discoverLocal({ skipNetworkProbe: true });
      const getStatus = async () =>
        ((await (await fetch(`${origin}/api/status`, { headers: { Cookie: sidA } })).json()) as {
          status: { orcaPairing: { paired: boolean }; discovery?: { orca: { paired: boolean } } };
        }).status;
      const beforePairStatus = await getStatus();
      assert.equal(beforePairStatus.orcaPairing.paired, false);
      assert.equal(beforePairStatus.discovery?.orca.paired, false);

      // Fresh confirm succeeds & loopback pairing never persists allowInsecureRemote: true even if sent
      const pOk = (await (await post("/api/orca/pair/preview", { pairingInput: sample.uri }, sidA)).json()) as { preview: { previewToken: string } };
      assert.equal((await post("/api/orca/pair/confirm", { previewToken: pOk.preview.previewToken, expectedFingerprint: sample.fingerprint, allowInsecureRemote: true }, sidA)).status, 200);
      assert.equal(loadHostConfig(tmpDir).orca.allowInsecureRemote, false);
      const afterPairStatus = await getStatus();
      assert.equal(afterPairStatus.orcaPairing.paired, true);
      assert.equal(afterPairStatus.discovery?.orca.paired, true);
      const callsAfterFirstPair = backendFactoryCalls;
      const firstCredRaw = fs.readFileSync(path.join(tmpDir, "orca-pairing.json"), "utf8");
      assert.equal(fs.readFileSync(path.join(tmpDir, "config.json"), "utf8").includes("priv_super_secret"), false);

      // P0-3: same-URL re-pair MUST trigger backendFactory rebuild!
      const pRepair = (await (await post("/api/orca/pair/preview", { pairingInput: sample.uri }, sidA)).json()) as { preview: { previewToken: string } };
      assert.equal((await post("/api/orca/pair/confirm", { previewToken: pRepair.preview.previewToken, expectedFingerprint: sample.fingerprint }, sidA)).status, 200);
      assert.equal(backendFactoryCalls, callsAfterFirstPair + 1);
      const secondCredRaw = fs.readFileSync(path.join(tmpDir, "orca-pairing.json"), "utf8");
      assert.notEqual(secondCredRaw, firstCredRaw);

      // Reload failure on re-pair atomically restores previous orca-pairing.json
      failNextReload = true;
      const pRollback = (await (await post("/api/orca/pair/preview", { pairingInput: sample.uri }, sidA)).json()) as { preview: { previewToken: string } };
      assert.equal((await post("/api/orca/pair/confirm", { previewToken: pRollback.preview.previewToken, expectedFingerprint: sample.fingerprint }, sidA)).status, 400);
      assert.equal(fs.readFileSync(path.join(tmpDir, "orca-pairing.json"), "utf8"), secondCredRaw);

      // Logs scrub secrets including relayInviteToken
      hub.logHub.info("security", `leaked? ${sample.uri} priv_super_secret_seed_value_2 {"relayInviteToken":"inv_secret_9999"}`);
      for (const entry of hub.listLogs({ limit: 50 })) {
        assert.equal(entry.message.includes("tok_secret_pair_987654"), false);
        assert.equal(entry.message.includes("priv_super_secret_seed_value_2"), false);
        assert.equal(entry.message.includes("inv_secret_9999"), false);
      }

      // Unpair cleanly & verify /api/status discovery.orca.paired resets immediately
      assert.equal((await post("/api/orca/unpair", {}, sidA)).status, 200);
      assert.equal(fs.existsSync(path.join(tmpDir, "orca-pairing.json")), false);
      assert.equal(loadHostConfig(tmpDir).enabledBackends.includes("orca"), false);
      const afterUnpairStatus = await getStatus();
      assert.equal(afterUnpairStatus.orcaPairing.paired, false);
      assert.equal(afterUnpairStatus.discovery?.orca.paired, false);
    } finally {
      await server.close();
      await hub.shutdown();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("P0-3 real backendFactory: sole-backend orca unpair runs cleanly in unpaired state without ORCA_UNPAIRED", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-sole-"));
    const cfg = createDefaultHostConfig("Sole Orca");
    cfg.backend = "orca";
    cfg.enabledBackends = ["orca"];
    const hub = new DaemonHub({
      dataDir: tmpDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: cfg,
      backendFactory: createBackendFromHostConfig,
    });
    await hub.start();
    try {
      const caps = await hub.sessionBackend.getCapabilities?.();
      assert.equal(caps?.backendId, "orca");
      const threads = await hub.sessionBackend.listThreads();
      assert.deepEqual(threads, []);
      const unpairRes = await hub.unpairOrcaSerialized({});
      assert.equal(unpairRes.unpaired, false);
      assert.equal(unpairRes.pairing.paired, false);

      // R3 P2-4: corrupt orca-pairing.json reports paired: false in getOrcaPairingStatus and discovery
      fs.writeFileSync(path.join(tmpDir, "orca-pairing.json"), "{not-valid-json", { mode: 0o600 });
      assert.equal(hub.getOrcaPairingStatus().paired, false);
      const disc = await hub.discoverLocal({ skipNetworkProbe: true });
      assert.equal(disc.orca?.paired, false);
    } finally {
      await hub.shutdown();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("R3 P1-1: orca with enabled external bridge stays cleanly unpaired instead of ORCA_UNPAIRED", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-ext-"));
    const cfg = createDefaultHostConfig("Orca Plus Ext");
    cfg.backend = "orca";
    cfg.enabledBackends = ["orca"];
    cfg.externalBridges = [{
      connectorId: "ext-dummy",
      packageName: "kiteon-bridge-dummy-nonexistent",
      displayName: "Dummy External",
      enabled: true,
    }];
    const hub = new DaemonHub({
      dataDir: tmpDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: cfg,
      backendFactory: createBackendFromHostConfig,
    });
    await hub.start();
    try {
      const caps = await hub.sessionBackend.getCapabilities?.();
      const orcaConn = caps?.connectors?.find((c) => c.connectorId === "orca");
      assert.ok(orcaConn, "Expected orca connector slot");
      assert.equal(orcaConn.status, "online");
      assert.equal(orcaConn.error, undefined);
      const unpairRes = await hub.unpairOrcaSerialized({});
      assert.equal(unpairRes.pairing.paired, false);
    } finally {
      await hub.shutdown();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("Phase 2A-0: probeAllConfigured uses live getConnectionHealth() in single-backend Orca mode", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-probe-"));
    const cfg = createDefaultHostConfig("Orca Single");
    cfg.backend = "orca";
    cfg.enabledBackends = ["orca"];
    cfg.externalBridges = [];

    let healthState = { ok: true, authRequired: false, latencyMs: 12 };
    const pairingPath = path.join(tmpDir, "orca-pairing.json");
    fs.writeFileSync(
      pairingPath,
      JSON.stringify({
        version: 1,
        v: 2,
        endpoint: "ws://127.0.0.1:19999",
        endpointKind: "loopback",
        hostPublicKeyB64: Buffer.alloc(32, 7).toString("base64"),
        hostKeyFingerprint: "abcd:1234",
        authKind: "token",
        deviceToken: "tok_test",
        hasRelay: false,
        preferredCipher: "xsalsa20-poly1305",
        v2Latched: true,
        pairedAt: Date.now(),
        updatedAt: Date.now(),
      }),
    );

    const hub = new DaemonHub({
      dataDir: tmpDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: cfg,
      backendFactory: async (params) => {
        const host = params.identityHost;
        return {
          identityStore: host.identityStore,
          issuePairingToken: (ttl) => host.issuePairingToken(ttl),
          hasValidPairingTokenId: (id) => host.hasValidPairingTokenId(id),
          verifyAndConsumePairingProof: (a, b, c) => host.verifyAndConsumePairingProof(a, b, c),
          registerConnection: () => {},
          unregisterConnection: () => {},
          listEngines: () => ({ engines: [], defaultEngineId: "codex" }),
          probeEngineModels: async () => ({ engines: [], defaultEngineId: "codex" }),
          listThreads: () => [],
          createThread: async () => { throw new Error("unused"); },
          renameThread: async () => { throw new Error("unused"); },
          deleteThread: async () => { throw new Error("unused"); },
          switchEngine: async () => { throw new Error("unused"); },
          subscribeThread: async () => { throw new Error("unused"); },
          getThreadHistory: async () => { throw new Error("unused"); },
          unsubscribeThread: () => {},
          sendPrompt: async () => ({ accepted: true }),
          cancelTurn: () => ({ cancelled: true }),
          replyPermission: () => ({ resolved: true }),
          setMode: async () => ({ configOptions: [], availableCommands: [] }),
          setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
          getConnectionHealth: () => healthState,
          getCapabilities: () => ({
            schemaVersion: 1,
            backendId: "orca",
            displayName: "Orca",
            continuityMode: "live_desktop",
            protocolSummary: "Orca",
            deleteSemantics: "archive",
            capabilities: {
              compliantAccess: { level: "native" },
              sessionCrud: { level: "emulated" },
              turnStreaming: { level: "native" },
              losslessSync: { level: "native" },
              liveDesktopContinuity: { level: "native" },
              processTransparency: { level: "native" },
              structuredDiff: { level: "native" },
              permissionApproval: { level: "native" },
              runtimeControls: { level: "native" },
              imageAttachments: { level: "emulated" },
              historyPagination: { level: "emulated" },
              commandsAndContext: { level: "native" },
              workspaceHierarchy: { level: "native" },
              crossEngineHandoff: { level: "unsupported" },
              providerUsage: { level: "partial" },
            },
          }),
          shutdown: async () => {},
        };
      },
    });
    await hub.start();
    try {
      const onlineItems = await hub.probeAllConfigured();
      const onlineOrca = onlineItems.find((i) => i.id === "orca");
      assert.equal(onlineOrca?.ok, true);

      healthState = { ok: false, authRequired: true, latencyMs: 0, error: "Orca authentication rejected" } as never;
      const offlineItems = await hub.probeAllConfigured();
      const offlineOrca = offlineItems.find((i) => i.id === "orca");
      assert.equal(offlineOrca?.ok, false);
      assert.equal(offlineOrca?.authRequired, true);
      assert.match(offlineOrca?.error ?? "", /authentication rejected/i);
    } finally {
      await hub.shutdown();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("P1-2: probeAllConfigured reads live Orca health in multi-connector AggregateSessionBackend mode", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-aggprobe-"));
    const cfg = createDefaultHostConfig("Orca Multi");
    cfg.backend = "orca";
    cfg.enabledBackends = ["orca"];
    cfg.externalBridges = [{
      connectorId: "ext-dummy",
      packageName: "kiteon-bridge-dummy-nonexistent",
      displayName: "Dummy External",
      enabled: true,
    }];
    fs.writeFileSync(
      path.join(tmpDir, "orca-pairing.json"),
      JSON.stringify({
        version: 1,
        v: 2,
        endpoint: "ws://127.0.0.1:19999",
        endpointKind: "loopback",
        hostPublicKeyB64: Buffer.alloc(32, 7).toString("base64"),
        hostKeyFingerprint: "abcd:1234",
        authKind: "token",
        deviceToken: "tok_test",
        hasRelay: false,
        preferredCipher: "xsalsa20-poly1305",
        v2Latched: true,
        pairedAt: Date.now(),
        updatedAt: Date.now(),
      }),
    );

    const { AggregateSessionBackend } = await import("../src/core/aggregate-backend.js");
    let health = { ok: true, authRequired: false, latencyMs: 5 } as { ok: boolean; authRequired?: boolean; latencyMs?: number; error?: string };
    const hub = new DaemonHub({
      dataDir: tmpDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: cfg,
      backendFactory: async (params) => {
        const host = params.identityHost;
        return AggregateSessionBackend.create({
          identityHost: host,
          allowAllOffline: true,
          connectors: [
            {
              connectorId: "orca",
              displayName: "Orca",
              continuityMode: "live_desktop",
              protocolSummary: "Orca",
              deleteSemantics: "archive",
              create: async () => ({
                identityStore: host.identityStore,
                issuePairingToken: (ttl) => host.issuePairingToken(ttl),
                hasValidPairingTokenId: (id) => host.hasValidPairingTokenId(id),
                verifyAndConsumePairingProof: (a, b, c) => host.verifyAndConsumePairingProof(a, b, c),
                registerConnection: () => {},
                unregisterConnection: () => {},
                listEngines: () => ({ engines: [], defaultEngineId: "codex" }),
                probeEngineModels: async () => ({ engines: [], defaultEngineId: "codex" }),
                listThreads: () => [],
                createThread: async () => { throw new Error("unused"); },
                renameThread: async () => { throw new Error("unused"); },
                deleteThread: async () => { throw new Error("unused"); },
                switchEngine: async () => { throw new Error("unused"); },
                subscribeThread: async () => { throw new Error("unused"); },
                getThreadHistory: async () => { throw new Error("unused"); },
                unsubscribeThread: () => {},
                sendPrompt: async () => ({ accepted: true }),
                cancelTurn: () => ({ cancelled: true }),
                replyPermission: () => ({ resolved: true }),
                setMode: async () => ({ configOptions: [], availableCommands: [] }),
                setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
                getConnectionHealth: () => health,
                getCapabilities: () => ({
                  schemaVersion: 1,
                  backendId: "orca",
                  displayName: "Orca",
                  continuityMode: "live_desktop",
                  protocolSummary: "Orca",
                  deleteSemantics: "archive",
                  capabilities: {
                    compliantAccess: { level: "native" },
                    sessionCrud: { level: "emulated" },
                    turnStreaming: { level: "native" },
                    losslessSync: { level: "native" },
                    liveDesktopContinuity: { level: "native" },
                    processTransparency: { level: "native" },
                    structuredDiff: { level: "native" },
                    permissionApproval: { level: "native" },
                    runtimeControls: { level: "native" },
                    imageAttachments: { level: "emulated" },
                    historyPagination: { level: "emulated" },
                    commandsAndContext: { level: "native" },
                    workspaceHierarchy: { level: "native" },
                    crossEngineHandoff: { level: "unsupported" },
                    providerUsage: { level: "partial" },
                  },
                }),
                shutdown: async () => {},
              }),
            },
          ],
        });
      },
    });
    await hub.start();
    try {
      const okItem = (await hub.probeAllConfigured()).find((i) => i.id === "orca");
      assert.equal(okItem?.ok, true);

      health = { ok: false, authRequired: true, error: "Orca revoked" };
      const revokedItem = (await hub.probeAllConfigured()).find((i) => i.id === "orca");
      assert.equal(revokedItem?.ok, false);
      assert.equal(revokedItem?.authRequired, true);
      assert.match(revokedItem?.error ?? "", /revoked/i);

      health = { ok: false, authRequired: false, error: "Orca host unreachable past grace window" };
      const offlineItem = (await hub.probeAllConfigured()).find((i) => i.id === "orca");
      assert.equal(offlineItem?.ok, false);
      assert.equal(offlineItem?.authRequired, false);
      assert.match(offlineItem?.error ?? "", /unreachable/i);
    } finally {
      await hub.shutdown();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("Phase 2B-3: console exposes #choice-orca card, #orca-settings linkage, CSP hygiene, zero secret echo, and in-place endpoint update", async () => {
    const { CONSOLE_APP_HTML } = await import("../src/console/console-style.js");
    const { CONSOLE_APP_JS } = await import("../src/console/console-client-js.js");

    assert.equal(CONSOLE_APP_HTML.includes('id="choice-orca"'), true);
    assert.equal(CONSOLE_APP_HTML.includes('id="orca-settings"'), true);
    assert.equal(CONSOLE_APP_HTML.includes('id="orca-pairing-panel"'), true);
    assert.equal(CONSOLE_APP_HTML.includes('style='), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("style="), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("deviceEd25519PrivateKeyB64"), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("deviceToken"), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("btn-orca-update-endpoint"), true);
    assert.equal(CONSOLE_APP_JS.includes('toggleConnectorSelection("orca")'), true);
    assert.equal(CONSOLE_APP_JS.includes("kiteonReadOrcaPatch"), true);
    assert.equal(CONSOLE_APP_JS.includes("kiteonSyncOrcaCardLang"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("Orca 桌面桥接"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("Orca Desktop Bridge"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("&#39;"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("escapeHtml(currentUrl)"), true);

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-endpoint-"));
    const cfg = createDefaultHostConfig("Orca Multi Endpoint");
    cfg.backend = "acp";
    cfg.enabledBackends = ["acp", "orca"];
    cfg.orca = { url: "ws://127.0.0.1:4199/ws", allowInsecureRemote: false };
    fs.writeFileSync(
      path.join(tmpDir, "orca-pairing.json"),
      JSON.stringify({
        version: 1,
        v: 2,
        endpoint: "ws://127.0.0.1:4199/ws",
        endpointKind: "loopback",
        hostPublicKeyB64: Buffer.alloc(32, 7).toString("base64"),
        hostKeyFingerprint: "abcd:1234",
        authKind: "token",
        deviceToken: "tok_test",
        hasRelay: false,
        preferredCipher: "xsalsa20-poly1305",
        v2Latched: true,
        pairedAt: Date.now(),
        updatedAt: Date.now(),
      }),
    );

    const { AggregateSessionBackend } = await import("../src/core/aggregate-backend.js");
    const makeStub = (host: { identityStore: unknown; issuePairingToken: (ttl?: number) => unknown; hasValidPairingTokenId: (id: string) => boolean; verifyAndConsumePairingProof: (a: string, b: Uint8Array, c: Uint8Array) => boolean }, health: { ok: boolean; error?: string }) => ({
      identityStore: host.identityStore,
      issuePairingToken: (ttl?: number) => host.issuePairingToken(ttl),
      hasValidPairingTokenId: (id: string) => host.hasValidPairingTokenId(id),
      verifyAndConsumePairingProof: (a: string, b: Uint8Array, c: Uint8Array) => host.verifyAndConsumePairingProof(a, b, c),
      registerConnection: () => {},
      unregisterConnection: () => {},
      listEngines: () => ({ engines: [], defaultEngineId: "codex" }),
      probeEngineModels: async () => ({ engines: [], defaultEngineId: "codex" }),
      listThreads: () => [],
      createThread: async () => { throw new Error("unused"); },
      renameThread: async () => { throw new Error("unused"); },
      deleteThread: async () => { throw new Error("unused"); },
      switchEngine: async () => { throw new Error("unused"); },
      subscribeThread: async () => { throw new Error("unused"); },
      getThreadHistory: async () => { throw new Error("unused"); },
      unsubscribeThread: () => {},
      sendPrompt: async () => ({ accepted: true as const }),
      cancelTurn: () => ({ cancelled: true }),
      replyPermission: () => ({ resolved: true as const }),
      setMode: async () => ({ configOptions: [], availableCommands: [] }),
      setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
      getConnectionHealth: () => health,
      shutdown: async () => {},
    });

    const hub = new DaemonHub({
      dataDir: tmpDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: cfg,
      backendFactory: async (params) => {
        const orcaOk = params.config.orca.url !== "ws://127.0.0.1:4999/bad";
        return AggregateSessionBackend.create({
          identityHost: params.identityHost,
          allowAllOffline: true,
          connectors: [
            {
              connectorId: "acp",
              displayName: "ACP",
              continuityMode: "headless_local",
              protocolSummary: "ACP",
              deleteSemantics: "delete",
              create: async () => makeStub(params.identityHost, { ok: true }) as never,
            },
            {
              connectorId: "orca",
              displayName: "Orca",
              continuityMode: "live_desktop",
              protocolSummary: "Orca",
              deleteSemantics: "archive",
              create: async () =>
                makeStub(
                  params.identityHost,
                  orcaOk ? { ok: true } : { ok: false, error: "bad endpoint handshake" },
                ) as never,
            },
          ],
        });
      },
    });
    await hub.start();
    const server = new KiteonConsoleServer({ hub, port: 0 });
    await server.start();
    try {
      const cookie = await loginConsole(server);
      const postConfig = (body: unknown) =>
        fetch(`${server.baseUrl}/api/config`, {
          method: "POST",
          headers: { "Content-Type": "application/json", Cookie: cookie, Origin: server.baseUrl },
          body: JSON.stringify(body),
        });

      // P1-3: Non-loopback plaintext ws:// without allowInsecureRemote MUST be rejected via HTTP 400
      const insecureRes = await postConfig({
        orca: { url: "ws://192.168.1.50:4199/ws", allowInsecureRemote: false },
      });
      assert.equal(insecureRes.status, 400);
      assert.match(await insecureRes.text(), /allowInsecureRemote/i);

      // P1-3: Multi-connector failing Orca endpoint rolls back atomically & preserves config.json
      const badRes = await postConfig({
        orca: { url: "ws://127.0.0.1:4999/bad", allowInsecureRemote: false },
      });
      assert.equal(badRes.status, 400);
      assert.match(await badRes.text(), /failed health verification/i);
      const statusAfterFail = await hub.getStatusSnapshot();
      assert.equal(statusAfterFail.config.orca.url, "ws://127.0.0.1:4199/ws");

      // Valid in-place loopback update succeeds
      const okRes = await postConfig({
        orca: { url: "ws://127.0.0.1:4201/ws", allowInsecureRemote: false },
      });
      assert.equal(okRes.status, 200);
      const okBody = (await okRes.json()) as { config: { orca: { url?: string }; enabledBackends: string[] } };
      assert.equal(okBody.config.orca.url, "ws://127.0.0.1:4201/ws");
      assert.deepEqual(okBody.config.enabledBackends, ["acp", "orca"]);

      const emptyRes = await postConfig({ enabledBackends: [] });
      assert.equal(emptyRes.status, 400);
    } finally {
      await server.close();
      await hub.shutdown();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("R1: disabled-Orca endpoint verification, isRpcError slot safety, aggregate offline status, CLI non-loopback rejection, and console guards", async () => {
    const { execFile } = await import("node:child_process");
    const { promisify } = await import("node:util");
    const execFileAsync = promisify(execFile);
    const { CONSOLE_APP_JS } = await import("../src/console/console-client-js.js");
    const { CONSOLE_CSS } = await import("../src/console/console-style.js");
    const { AggregateSessionBackend } = await import("../src/core/aggregate-backend.js");

    // 1. Console R1 invariants
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("ws://127.0.0.1:6768"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("ws://127.0.0.1:4199/ws"), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("Settings > Mobile (local-only)"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("preserveDraft: true"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("orca-feedback-err"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("choice-orca"), true);
    assert.equal(CONSOLE_APP_JS.includes("continuityBadgeInfo"), true);
    assert.equal(CONSOLE_APP_JS.includes("unpairedBadge"), true);
    assert.equal(CONSOLE_APP_JS.includes("preserveDraft"), true);
    assert.equal(CONSOLE_CSS.includes("white-space: nowrap"), true);
    assert.equal(CONSOLE_CSS.includes("min-width: 0"), true);

    // 2. Disabled-Orca paired endpoint update MUST verify health & NOT leak probeBackend
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-r1-disabled-"));
    try {
      const cfg = createDefaultHostConfig("R1 Disabled Orca");
      cfg.backend = "acp";
      cfg.enabledBackends = ["acp"];
      cfg.orca = { url: "ws://127.0.0.1:6768", allowInsecureRemote: false };
      fs.writeFileSync(
        path.join(tmpDir, "orca-pairing.json"),
        JSON.stringify({
          version: 1, v: 2, endpoint: "ws://127.0.0.1:6768", endpointKind: "loopback",
          hostPublicKeyB64: Buffer.alloc(32, 3).toString("base64"), hostKeyFingerprint: "1111:2222",
          authKind: "token", deviceToken: "tok", hasRelay: false, preferredCipher: "xsalsa20-poly1305",
          v2Latched: true, pairedAt: Date.now(), updatedAt: Date.now(),
        }),
      );
      let probeShutdowns = 0;
      const makeStub = (host: { identityStore: unknown; issuePairingToken: (ttl?: number) => unknown; hasValidPairingTokenId: (id: string) => boolean; verifyAndConsumePairingProof: (a: string, b: Uint8Array, c: Uint8Array) => boolean }, health: { ok: boolean; error?: string }) => ({
        identityStore: host.identityStore,
        issuePairingToken: (ttl?: number) => host.issuePairingToken(ttl),
        hasValidPairingTokenId: (id: string) => host.hasValidPairingTokenId(id),
        verifyAndConsumePairingProof: (a: string, b: Uint8Array, c: Uint8Array) => host.verifyAndConsumePairingProof(a, b, c),
        registerConnection: () => {}, unregisterConnection: () => {},
        listEngines: () => ({ engines: [], defaultEngineId: "codex" }),
        probeEngineModels: async () => ({ engines: [], defaultEngineId: "codex" }),
        listThreads: () => [],
        createThread: async () => { throw new Error("unused"); },
        renameThread: async () => { throw new Error("unused"); },
        deleteThread: async () => { throw new Error("unused"); },
        switchEngine: async () => { throw new Error("unused"); },
        subscribeThread: async () => { throw new Error("unused"); },
        getThreadHistory: async () => { throw new Error("unused"); },
        unsubscribeThread: () => {},
        sendPrompt: async () => ({ accepted: true as const }),
        cancelTurn: () => ({ cancelled: true }),
        replyPermission: () => ({ resolved: true as const }),
        setMode: async () => ({ configOptions: [], availableCommands: [] }),
        setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
        getConnectionHealth: () => health,
        shutdown: async () => { probeShutdowns += 1; },
      });
      const hub = new DaemonHub({
        dataDir: tmpDir, wsHost: "127.0.0.1", wsPort: 0, initialConfig: cfg,
        backendFactory: async (params) => {
          const isBad = Boolean(params.config.orca.url && params.config.orca.url.startsWith("ws://127.0.0.1:1"));
          return makeStub(params.identityHost, isBad ? { ok: false, error: "dead port" } : { ok: true }) as never;
        },
      });
      await hub.start();
      const srv = new KiteonConsoleServer({ hub, port: 0 });
      await srv.start();
      try {
        const cookie = await loginConsole(srv);
        const res = await fetch(`${srv.baseUrl}/api/config`, {
          method: "POST",
          headers: { "Content-Type": "application/json", Cookie: cookie, Origin: srv.baseUrl },
          body: JSON.stringify({ orca: { url: "ws://127.0.0.1:1", allowInsecureRemote: false } }),
        });
        assert.equal(res.status, 400);
        assert.match(await res.text(), /failed health verification/i);
        assert.equal((await hub.getStatusSnapshot()).config.orca.url, "ws://127.0.0.1:6768");
        assert.ok(probeShutdowns >= 1, "Probe backend must shut down cleanly on failure");
      } finally {
        await srv.close();
        await hub.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }

    // 3. Aggregate: isRpcError never evicts slot; unhealthy liveDesktopContinuity reports offline
    const { DaemonIdentityHost } = await import("../src/core/identity-host.js");
    const aggDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-r1-agg-"));
    try {
      const idHost = new DaemonIdentityHost(aggDir, "Agg R1");
      let healthy = true;
      const rpcErr = Object.assign(new Error("git_unavailable"), { code: "git_unavailable", isRpcError: true });
      const agg = await AggregateSessionBackend.create({
        identityHost: idHost,
        allowAllOffline: true,
        connectors: [
          {
            connectorId: "acp", displayName: "ACP", continuityMode: "headless_local",
            protocolSummary: "ACP", deleteSemantics: "delete",
            create: async () => ({
              identityStore: idHost.identityStore,
              issuePairingToken: (t?: number) => idHost.issuePairingToken(t),
              hasValidPairingTokenId: (id: string) => idHost.hasValidPairingTokenId(id),
              verifyAndConsumePairingProof: (a: string, b: Uint8Array, c: Uint8Array) => idHost.verifyAndConsumePairingProof(a, b, c),
              registerConnection: () => {}, unregisterConnection: () => {},
              listEngines: () => ({ engines: [], defaultEngineId: "" }),
              probeEngineModels: async () => ({ engines: [], defaultEngineId: "" }),
              listThreads: () => [],
              createThread: async () => { throw new Error("unused"); },
              renameThread: async () => { throw new Error("unused"); },
              deleteThread: async () => { throw new Error("unused"); },
              switchEngine: async () => { throw new Error("unused"); },
              subscribeThread: async () => { throw new Error("unused"); },
              getThreadHistory: async () => { throw new Error("unused"); },
              unsubscribeThread: () => {},
              sendPrompt: async () => ({ accepted: true as const }),
              cancelTurn: () => ({ cancelled: true }),
              replyPermission: () => ({ resolved: true as const }),
              setMode: async () => ({ configOptions: [], availableCommands: [] }),
              setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
              shutdown: async () => {},
            }) as never,
          },
          {
            connectorId: "orca", displayName: "Orca", continuityMode: "live_desktop",
            protocolSummary: "Orca", deleteSemantics: "archive",
            create: async () => ({
              identityStore: idHost.identityStore,
              issuePairingToken: (t?: number) => idHost.issuePairingToken(t),
              hasValidPairingTokenId: (id: string) => idHost.hasValidPairingTokenId(id),
              verifyAndConsumePairingProof: (a: string, b: Uint8Array, c: Uint8Array) => idHost.verifyAndConsumePairingProof(a, b, c),
              registerConnection: () => {}, unregisterConnection: () => {},
              listEngines: () => ({ engines: [], defaultEngineId: "codex" }),
              probeEngineModels: async () => ({ engines: [], defaultEngineId: "codex" }),
              listThreads: () => [],
              getWorkspaceChanges: async () => { throw rpcErr; },
              createThread: async () => { throw new Error("unused"); },
              renameThread: async () => { throw new Error("unused"); },
              deleteThread: async () => { throw new Error("unused"); },
              switchEngine: async () => { throw new Error("unused"); },
              subscribeThread: async () => { throw new Error("unused"); },
              getThreadHistory: async () => { throw new Error("unused"); },
              unsubscribeThread: () => {},
              sendPrompt: async () => ({ accepted: true as const }),
              cancelTurn: () => ({ cancelled: true }),
              replyPermission: () => ({ resolved: true as const }),
              setMode: async () => ({ configOptions: [], availableCommands: [] }),
              setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
              getConnectionHealth: () => (healthy ? { ok: true, authRequired: false } : { ok: false, authRequired: false, error: "Orca host unreachable past grace window" }),
              getCapabilities: () => ({
                schemaVersion: 1, backendId: "orca", displayName: "Orca", continuityMode: "live_desktop",
                protocolSummary: "Orca", deleteSemantics: "archive", verificationTier: "contract_verified",
                capabilities: {
                  compliantAccess: { level: "native" }, sessionCrud: { level: "emulated" }, turnStreaming: { level: "native" },
                  losslessSync: { level: "native" },
                  liveDesktopContinuity: healthy ? { level: "native" } : { level: "unsupported", reason: "Orca host unreachable past grace window" },
                  processTransparency: { level: "native" }, structuredDiff: { level: "native" }, permissionApproval: { level: "native" },
                  runtimeControls: { level: "native" }, imageAttachments: { level: "native" }, historyPagination: { level: "emulated" },
                  commandsAndContext: { level: "native" }, workspaceHierarchy: { level: "native" }, crossEngineHandoff: { level: "unsupported" },
                  providerUsage: { level: "partial" },
                },
              }),
              shutdown: async () => {},
            }) as never,
          },
        ],
      });
      try {
        await assert.rejects(() => agg.getWorkspaceChanges({ workspaceId: "kconn::orca::wt_1" }), /git_unavailable/);
        const capsOk = await agg.getCapabilities();
        assert.equal(capsOk.connectors?.find((c) => c.connectorId === "orca")?.status, "online");
        healthy = false;
        const capsDown = await agg.getCapabilities();
        assert.equal(capsDown.connectors?.find((c) => c.connectorId === "orca")?.status, "offline");
      } finally {
        await agg.shutdown();
      }
    } finally {
      fs.rmSync(aggDir, { recursive: true, force: true });
    }

    // 4. CLI cold start rejects non-loopback ws:// --orca-url when unpaired
    const cliDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-r1-cli-"));
    try {
      const { fileURLToPath } = await import("node:url");
      const cliEntry = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../src/cli.js");
      await assert.rejects(
        () =>
          execFileAsync(process.execPath, [
            cliEntry, "--backend", "orca", "--orca-url", "ws://192.168.1.50:6768",
            "--data-dir", cliDir, "--host", "127.0.0.1", "--port", "0", "--console-port", "0",
            "--no-open", "--no-tray", "--no-qr",
          ], { timeout: 10_000 }),
        (err: { stderr?: string; message?: string }) => /allowInsecureRemote/i.test(`${err.stderr ?? ""} ${err.message ?? ""}`),
      );
    } finally {
      fs.rmSync(cliDir, { recursive: true, force: true });
    }
  });

  it("R2 P1-D2: includes Orca in wizard/discovery/AI prompt with zero inline style and preserves URL hash tabs on refresh", () => {
    assert.equal(/style\s*=/i.test(CONSOLE_ORCA_PAIRING_JS), false);
    assert.equal(/style\s*=/i.test(CONSOLE_APP_JS), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("kiteonBuildOrcaDiscoveryRow"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("kiteonBuildOrcaWizardMeta"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("kiteonBuildOrcaAiPromptLines"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("orca://pair"), true);
    assert.equal(CONSOLE_APP_JS.includes("kiteonBuildOrcaDiscoveryRow(d.orca"), true);
    assert.equal(CONSOLE_APP_JS.includes('key: "bridge:orca"'), true);
    assert.equal(CONSOLE_APP_JS.includes("kiteonBuildOrcaAiPromptLines"), true);
    assert.equal(CONSOLE_APP_JS.includes("needsOrcaPairing"), true);
    assert.equal(CONSOLE_APP_JS.includes("resolveInitialHashTab"), true);
    assert.equal(CONSOLE_APP_JS.includes('h === "#pair" || h === "#pairing"'), true);
    assert.equal(CONSOLE_APP_JS.includes('h === "#backend" || h === "#relay" || h === "#diagnostics"'), true);
    assert.equal(CONSOLE_APP_JS.includes("history.replaceState"), true);
  });

  it("final polish: force-redraws Orca panel on pair/unpair, guides empty preview, and syncs discovery row immediately", () => {
    assert.equal(/style\s*=/i.test(CONSOLE_ORCA_PAIRING_JS), false);
    assert.equal(/style\s*=/i.test(CONSOLE_APP_JS), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("emptyPairInput"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes('renderOrcaPanel(data.status || { orcaPairing: { paired: false } }, effectiveLang, { force: true });'), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes('renderOrcaPanel(data.status || status, effectiveLang, { force: true });'), true);
    assert.equal(CONSOLE_APP_JS.includes("var orcaPaired = Boolean(nextStatus.orcaPairing && nextStatus.orcaPairing.paired);"), true);
    assert.equal(CONSOLE_APP_JS.includes("Object.assign({}, nextStatus.discovery.orca, { paired: orcaPaired })"), true);
    assert.equal(CONSOLE_APP_JS.includes("renderDiscovery();"), true);
    // Ensure kiteonSyncExternalStatus itself invokes renderDiscovery with orcaPairing.paired as source of truth
    const syncStart = CONSOLE_APP_JS.indexOf("window.kiteonSyncExternalStatus = function");
    assert.ok(syncStart !== -1);
    const syncBody = CONSOLE_APP_JS.slice(syncStart, syncStart + 700);
    assert.equal(syncBody.includes("orcaPaired"), true);
    assert.equal(syncBody.includes("renderDiscovery();"), true);
  });

  it("one-click local CLI pairing helper: constant args, env scrubbing, loopback check, error codes, zero leaks", async () => {
    const {
      fetchLocalOrcaPairingOffer,
      LocalOrcaCliError,
      ORCA_LOCAL_PAIR_ARGS,
      scrubLocalOrcaCliMessage,
    } = await import("../src/runtime/orca-local-cli-pair.js");
    const fakeMod = makeFakeOrcaModule({ credSeq: 0 });
    const loopback = makeFakePairingInput("ws://127.0.0.1:6768", 5, "tok_local_cli_secret_123");
    const lan = makeFakePairingInput("ws://192.168.1.40:6768", 6, "tok_lan_cli_secret_456");

    let capturedArgs: readonly string[] = [];
    let capturedEnv: NodeJS.ProcessEnv = {};
    const okOffer = await fetchLocalOrcaPairingOffer({
      parseOrcaPairingInput: fakeMod.parseOrcaPairingInput,
      env: {
        ...process.env,
        ORCA_TERMINAL_HANDLE: "term_abc",
        ORCA_PAIRING_CODE: "old_code",
        ORCA_ENVIRONMENT: "remote",
      },
      execOrcaCli: async (_file, args, opts) => {
        capturedArgs = args;
        capturedEnv = opts.env;
        return { stdout: JSON.stringify({ result: { pairingUrl: loopback.uri } }), stderr: "" };
      },
    });
    assert.deepEqual(capturedArgs, ORCA_LOCAL_PAIR_ARGS);
    assert.equal(capturedEnv.ORCA_TERMINAL_HANDLE, undefined);
    assert.equal(capturedEnv.ORCA_PAIRING_CODE, undefined);
    assert.equal(capturedEnv.ORCA_ENVIRONMENT, undefined);
    assert.equal(okOffer.endpoint, "ws://127.0.0.1:6768");
    assert.equal(okOffer.fingerprint, loopback.fingerprint);

    // Top-level pairingUrl also accepted
    const topOffer = await fetchLocalOrcaPairingOffer({
      parseOrcaPairingInput: fakeMod.parseOrcaPairingInput,
      execOrcaCli: async () => ({ stdout: JSON.stringify({ pairingUrl: loopback.uri }), stderr: "" }),
    });
    assert.equal(topOffer.endpoint, "ws://127.0.0.1:6768");

    // Non-loopback refused with zero secret leak
    await assert.rejects(
      () =>
        fetchLocalOrcaPairingOffer({
          parseOrcaPairingInput: fakeMod.parseOrcaPairingInput,
          execOrcaCli: async () => ({ stdout: JSON.stringify({ result: { pairingUrl: lan.uri } }), stderr: "" }),
        }),
      (err: unknown) =>
        err instanceof LocalOrcaCliError &&
        err.code === "ORCA_PAIR_NON_LOOPBACK" &&
        !err.message.includes("tok_lan_cli_secret_456") &&
        !err.message.includes("orca://pair"),
    );

    // available: false -> ORCA_LOCAL_UNAVAILABLE with scrubbed reason
    await assert.rejects(
      () =>
        fetchLocalOrcaPairingOffer({
          parseOrcaPairingInput: fakeMod.parseOrcaPairingInput,
          execOrcaCli: async () => ({
            stdout: JSON.stringify({
              result: {
                available: false,
                reason: `Orca desktop is not running deviceToken=secret_tok_999 ${loopback.uri}`,
                guidance: "Open Orca Desktop",
              },
            }),
            stderr: "",
          }),
        }),
      (err: unknown) =>
        err instanceof LocalOrcaCliError &&
        err.code === "ORCA_LOCAL_UNAVAILABLE" &&
        !err.message.includes("secret_tok_999") &&
        !err.message.includes("tok_local_cli_secret_123") &&
        err.message.includes("Open Orca Desktop"),
    );

    // ENOENT -> ORCA_CLI_NOT_FOUND
    await assert.rejects(
      () =>
        fetchLocalOrcaPairingOffer({
          parseOrcaPairingInput: fakeMod.parseOrcaPairingInput,
          execOrcaCli: async () => {
            const e = new Error("spawn orca ENOENT") as NodeJS.ErrnoException;
            e.code = "ENOENT";
            throw e;
          },
        }),
      (err: unknown) => err instanceof LocalOrcaCliError && err.code === "ORCA_CLI_NOT_FOUND",
    );

    // Invalid JSON -> ORCA_PAIR_INVALID_OUTPUT with zero stdout leak
    await assert.rejects(
      () =>
        fetchLocalOrcaPairingOffer({
          parseOrcaPairingInput: fakeMod.parseOrcaPairingInput,
          execOrcaCli: async () => ({ stdout: "NOT_JSON tok_should_not_leak", stderr: "" }),
        }),
      (err: unknown) =>
        err instanceof LocalOrcaCliError &&
        err.code === "ORCA_PAIR_INVALID_OUTPUT" &&
        !err.message.includes("tok_should_not_leak"),
    );

    assert.equal(scrubLocalOrcaCliMessage(`code=abcdefghijklm ${loopback.uri}`).includes("tok_local_cli_secret_123"), false);
  });

  it("POST /api/orca/pair/local-cli: merge/replace success, non-loopback reject, CLI errors, atomic rollback, and UI hooks", async () => {
    const { LocalOrcaCliError } = await import("../src/runtime/orca-local-cli-pair.js");
    // UI & CSP hygiene assertions for one-click flow
    assert.equal(/style\s*=/i.test(CONSOLE_ORCA_PAIRING_JS), false);
    assert.equal(/style\s*=/i.test(CONSOLE_APP_JS), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("btn-orca-local-connect"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("btn-wiz-orca-connect"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("orca-manual-details"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("btn-disc-orca-local"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("btn-disc-orca-manual"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("/api/orca/pair/local-cli"), true);
    assert.equal(CONSOLE_APP_JS.includes("kiteonBuildOrcaWizardInlineBox"), true);
    assert.equal(CONSOLE_APP_JS.includes("kiteonConnectLocalOrca"), true);

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-oneclick-"));
    const cfg = createDefaultHostConfig("OneClick Hub");
    cfg.backend = "acp";
    cfg.enabledBackends = ["acp"];
    cfg.acp.enableAgy = false;
    cfg.acp.enableZcode = false;
    cfg.acp.customEngines = [{ id: "echo", name: "Echo", command: process.execPath, args: ["-e", ""] }];

    const modState = { failHandshake: false, credSeq: 0 };
    const fakeMod = makeFakeOrcaModule(modState);
    const localSample = makeFakePairingInput("ws://127.0.0.1:6768", 11, "tok_oneclick_secret_777");
    const lanSample = makeFakePairingInput("ws://192.168.1.99:6768", 12, "tok_oneclick_lan_888");
    let nextCliBehavior: "ok" | "lan" | "not_found" | "unavailable" = "ok";

    const hub = new DaemonHub({
      dataDir: tmpDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: cfg,
      backendFactory: async (params): Promise<KiteonSessionBackend> =>
        new DaemonCore({
          dataDir: params.dataDir,
          daemonName: params.config.daemonName,
          identityHost: params.identityHost,
          engines: [{ id: "echo", name: "Echo", command: process.execPath, args: ["-e", ""] }],
          defaultEngineId: "echo",
        }),
      orcaBridgeLoader: async () => fakeMod,
      fetchLocalOrcaPairingOffer: async ({ parseOrcaPairingInput }) => {
        if (nextCliBehavior === "not_found") {
          throw new LocalOrcaCliError("ORCA_CLI_NOT_FOUND", "Orca CLI not found");
        }
        if (nextCliBehavior === "unavailable") {
          throw new LocalOrcaCliError("ORCA_LOCAL_UNAVAILABLE", "Orca desktop not running");
        }
        if (nextCliBehavior === "lan") {
          return {
            pairingUrl: lanSample.uri,
            endpoint: "ws://192.168.1.99:6768",
            fingerprint: lanSample.fingerprint,
            parsed: parseOrcaPairingInput(lanSample.uri, { allowInsecureRemote: false }),
          };
        }
        return {
          pairingUrl: localSample.uri,
          endpoint: "ws://127.0.0.1:6768",
          fingerprint: localSample.fingerprint,
          parsed: parseOrcaPairingInput(localSample.uri, { allowInsecureRemote: false }),
        };
      },
    });
    await hub.start();
    const server = new KiteonConsoleServer({ hub, port: 0 });
    await server.start();

    try {
      const sid = await loginConsole(server);
      const origin = server.baseUrl;
      const post = (p: string, body: unknown) =>
        fetch(`${origin}${p}`, {
          method: "POST",
          headers: { "Content-Type": "application/json", Origin: origin, Cookie: sid },
          body: JSON.stringify(body),
        });

      await hub.discoverLocal({ skipNetworkProbe: true });

      // Invalid mode rejected
      assert.equal((await post("/api/orca/pair/local-cli", { mode: "bogus" })).status, 400);

      // ORCA_CLI_NOT_FOUND & ORCA_LOCAL_UNAVAILABLE leave config untouched
      nextCliBehavior = "not_found";
      const nfRes = await post("/api/orca/pair/local-cli", {});
      assert.equal(nfRes.status, 400);
      assert.equal(((await nfRes.json()) as { code?: string }).code, "ORCA_CLI_NOT_FOUND");
      assert.deepEqual(loadHostConfig(tmpDir).enabledBackends, ["acp"]);

      nextCliBehavior = "unavailable";
      const unavailRes = await post("/api/orca/pair/local-cli", {});
      assert.equal(unavailRes.status, 400);
      assert.equal(((await unavailRes.json()) as { code?: string }).code, "ORCA_LOCAL_UNAVAILABLE");
      assert.deepEqual(loadHostConfig(tmpDir).enabledBackends, ["acp"]);

      // Non-loopback endpoint rejected without mutating config or writing pairing file
      nextCliBehavior = "lan";
      const lanRes = await post("/api/orca/pair/local-cli", {});
      const lanText = await lanRes.text();
      assert.equal(lanRes.status, 400);
      assert.equal((JSON.parse(lanText) as { code?: string }).code, "ORCA_PAIR_NON_LOOPBACK");
      assert.equal(lanText.includes("tok_oneclick_lan_888"), false);
      assert.equal(fs.existsSync(path.join(tmpDir, "orca-pairing.json")), false);

      // Handshake failure rolls back atomically (no orca-pairing.json, config untouched)
      nextCliBehavior = "ok";
      modState.failHandshake = true;
      const hsFail = await post("/api/orca/pair/local-cli", { mode: "replace" });
      assert.equal(hsFail.status, 400);
      assert.equal(fs.existsSync(path.join(tmpDir, "orca-pairing.json")), false);
      assert.deepEqual(loadHostConfig(tmpDir).enabledBackends, ["acp"]);

      // Merge success: keeps "acp", adds "orca", updates discovery.orca.paired === true, zero secret leak
      modState.failHandshake = false;
      const mergeRes = await post("/api/orca/pair/local-cli", {});
      const mergeRaw = await mergeRes.text();
      assert.equal(mergeRes.status, 200);
      assert.equal(mergeRaw.includes("tok_oneclick_secret_777"), false);
      assert.equal(mergeRaw.includes("priv_super_secret"), false);
      assert.equal(mergeRaw.includes("orca://pair"), false);
      const mergeBody = JSON.parse(mergeRaw) as {
        ok: boolean;
        endpoint: string;
        fingerprint: string;
        status: { orcaPairing: { paired: boolean }; discovery?: { orca: { paired: boolean } } };
      };
      assert.equal(mergeBody.ok, true);
      assert.equal(mergeBody.endpoint, "ws://127.0.0.1:6768");
      assert.equal(mergeBody.fingerprint, localSample.fingerprint);
      assert.equal(mergeBody.status.orcaPairing.paired, true);
      assert.equal(mergeBody.status.discovery?.orca.paired, true);
      assert.deepEqual(loadHostConfig(tmpDir).enabledBackends, ["acp", "orca"]);
      const prevCredRaw = fs.readFileSync(path.join(tmpDir, "orca-pairing.json"), "utf8");

      // Handshake failure on re-pair preserves previous pairing file & config
      modState.failHandshake = true;
      assert.equal((await post("/api/orca/pair/local-cli", { mode: "replace" })).status, 400);
      assert.equal(fs.readFileSync(path.join(tmpDir, "orca-pairing.json"), "utf8"), prevCredRaw);
      assert.deepEqual(loadHostConfig(tmpDir).enabledBackends, ["acp", "orca"]);

      // Replace success: sets enabledBackends: ["orca"] & backend: "orca"
      modState.failHandshake = false;
      const repRes = await post("/api/orca/pair/local-cli", { mode: "replace" });
      assert.equal(repRes.status, 200);
      assert.deepEqual(loadHostConfig(tmpDir).enabledBackends, ["orca"]);
      assert.equal(loadHostConfig(tmpDir).backend, "orca");
    } finally {
      await server.close();
      await hub.shutdown();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("audit P1-1/P1-2/P2-1/P2-2/P2-3: 409 single-flight lock, stderr/non-zero JSON extraction, PATH isolation, and live DOM feedback guards", async () => {
    const {
      fetchLocalOrcaPairingOffer,
      LocalOrcaCliError,
      ORCA_LOCAL_PAIR_ARGS,
    } = await import("../src/runtime/orca-local-cli-pair.js");
    const fakeMod = makeFakeOrcaModule({ credSeq: 0 });
    const loopback = makeFakePairingInput("ws://127.0.0.1:6768", 21, "tok_audit_loopback_321");

    // 1. P2-2: injected execOrcaCli is 100% isolated from host PATH even if orca.cmd exists on PATH
    const fakeBinDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-fake-orca-bin-"));
    try {
      fs.writeFileSync(path.join(fakeBinDir, "orca.cmd"), "@echo off\r\necho SHOULD_NOT_RUN\r\n");
      let capturedArgs: readonly string[] = [];
      let capturedFile = "";
      const isolatedOffer = await fetchLocalOrcaPairingOffer({
        parseOrcaPairingInput: fakeMod.parseOrcaPairingInput,
        env: { ...process.env, PATH: `${fakeBinDir}${path.delimiter}${process.env.PATH ?? ""}` },
        platform: "win32",
        execOrcaCli: async (file, args) => {
          capturedFile = file;
          capturedArgs = args;
          return { stdout: `(node:999) ExperimentalWarning: test\n${JSON.stringify({ result: { pairingUrl: loopback.uri } })}`, stderr: "" };
        },
      });
      assert.equal(capturedFile, "orca");
      assert.deepEqual(capturedArgs, ORCA_LOCAL_PAIR_ARGS);
      assert.equal(isolatedOffer.endpoint, "ws://127.0.0.1:6768");
    } finally {
      fs.rmSync(fakeBinDir, { recursive: true, force: true });
    }

    // 2. P2-1: non-zero exit extracts JSON from stderr AND from stdout omitting available:false (with redaction)
    await assert.rejects(
      () =>
        fetchLocalOrcaPairingOffer({
          parseOrcaPairingInput: fakeMod.parseOrcaPairingInput,
          execOrcaCli: async () => {
            const err = Object.assign(new Error("exit 1"), {
              stdout: "",
              stderr: JSON.stringify({ result: { available: false, reason: "Mobile server disabled deviceToken=secret_abc", guidance: "Enable Settings > Mobile" } }),
            });
            throw err;
          },
        }),
      (err: unknown) =>
        err instanceof LocalOrcaCliError &&
        err.code === "ORCA_LOCAL_UNAVAILABLE" &&
        err.message.includes("Mobile server disabled") &&
        err.message.includes("Enable Settings > Mobile") &&
        !err.message.includes("secret_abc"),
    );

    await assert.rejects(
      () =>
        fetchLocalOrcaPairingOffer({
          parseOrcaPairingInput: fakeMod.parseOrcaPairingInput,
          execOrcaCli: async () => {
            const err = Object.assign(new Error("exit 2"), {
              stdout: JSON.stringify({ ok: false, error: "Desktop asleep", reason: "Daemon stopped", guidance: "Start Orca" }),
              stderr: "",
            });
            throw err;
          },
        }),
      (err: unknown) =>
        err instanceof LocalOrcaCliError &&
        err.code === "ORCA_LOCAL_UNAVAILABLE" &&
        err.message.includes("Daemon stopped") &&
        err.message.includes("Start Orca"),
    );

    // 3. P1-1/P1-2/P2-3 frontend source invariants (0 inline style=, single-flight lock, live DOM lookup, toast & dynamic err re-translation)
    assert.equal(/style\s*=/i.test(CONSOLE_ORCA_PAIRING_JS), false);
    assert.equal(/style\s*=/i.test(CONSOLE_APP_JS), false);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("localPairInFlight"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("kiteonIsLocalOrcaPairInFlight"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("writeLiveLocalFeedback"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("extractErrorDetail"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("ORCA_PAIR_IN_PROGRESS"), true);
    assert.equal(CONSOLE_ORCA_PAIRING_JS.includes("lastLocalOrcaErr = { code:"), true);
    assert.equal(CONSOLE_APP_JS.includes("kiteonIsLocalOrcaPairInFlight"), true);
    assert.equal(CONSOLE_APP_JS.includes("onBusyChange"), true);
    assert.equal(CONSOLE_APP_JS.includes("onError: function (msg) {"), true);
    // Ensure discovery click handler no longer mutates enabledBackends before local-cli succeeds
    const discIdx = CONSOLE_APP_JS.indexOf("window.kiteonBuildOrcaDiscoveryRow(d.orca");
    assert.ok(discIdx !== -1);
    const discBlock = CONSOLE_APP_JS.slice(discIdx, discIdx + 550);
    assert.ok(discBlock.indexOf("if (paired)") < discBlock.indexOf('state.enabledBackends.push("orca")'));

    // 4. P1-1: Server single-flight mutex returns 409 for concurrent local-cli AND manual confirm (previewConsumed: false)
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-mutex-"));
    const cfg = createDefaultHostConfig("Mutex Hub");
    cfg.backend = "acp";
    cfg.enabledBackends = ["acp"];
    cfg.acp.enableAgy = false;
    cfg.acp.enableZcode = false;
    cfg.acp.customEngines = [{ id: "echo", name: "Echo", command: process.execPath, args: ["-e", ""] }];

    let releaseCli!: () => void;
    let cliStarted!: () => void;
    const cliStartedPromise = new Promise<void>((r) => { cliStarted = r; });
    const cliGate = new Promise<void>((r) => { releaseCli = r; });
    let cliCalls = 0;

    const hub = new DaemonHub({
      dataDir: tmpDir,
      wsHost: "127.0.0.1",
      wsPort: 0,
      initialConfig: cfg,
      backendFactory: async (params): Promise<KiteonSessionBackend> =>
        new DaemonCore({
          dataDir: params.dataDir,
          daemonName: params.config.daemonName,
          identityHost: params.identityHost,
          engines: [{ id: "echo", name: "Echo", command: process.execPath, args: ["-e", ""] }],
          defaultEngineId: "echo",
        }),
      orcaBridgeLoader: async () => fakeMod,
      fetchLocalOrcaPairingOffer: async ({ parseOrcaPairingInput }) => {
        cliCalls += 1;
        cliStarted();
        await cliGate;
        return {
          pairingUrl: loopback.uri,
          endpoint: "ws://127.0.0.1:6768",
          fingerprint: loopback.fingerprint,
          parsed: parseOrcaPairingInput(loopback.uri, { allowInsecureRemote: false }),
        };
      },
    });
    await hub.start();
    const server = new KiteonConsoleServer({ hub, port: 0 });
    await server.start();

    try {
      const sid = await loginConsole(server);
      const origin = server.baseUrl;
      const post = (p: string, body: unknown) =>
        fetch(`${origin}${p}`, {
          method: "POST",
          headers: { "Content-Type": "application/json", Origin: origin, Cookie: sid },
          body: JSON.stringify(body),
        });

      const prevRes = (await (await post("/api/orca/pair/preview", { pairingInput: loopback.uri })).json()) as {
        preview: { previewToken: string };
      };

      const firstPromise = post("/api/orca/pair/local-cli", { mode: "replace" });
      await cliStartedPromise;

      // Concurrent local-cli and manual confirm both return 409 without spawning another CLI or consuming previewToken
      const secondLocalRes = await post("/api/orca/pair/local-cli", { mode: "merge" });
      assert.equal(secondLocalRes.status, 409);
      assert.equal(((await secondLocalRes.json()) as { code?: string }).code, "ORCA_PAIR_IN_PROGRESS");

      const concurrentConfirmRes = await post("/api/orca/pair/confirm", {
        previewToken: prevRes.preview.previewToken,
        expectedFingerprint: loopback.fingerprint,
      });
      assert.equal(concurrentConfirmRes.status, 409);
      const concurrentConfirmBody = (await concurrentConfirmRes.json()) as { code?: string; previewConsumed?: boolean };
      assert.equal(concurrentConfirmBody.code, "ORCA_PAIR_IN_PROGRESS");
      assert.equal(concurrentConfirmBody.previewConsumed, false);

      releaseCli();
      const firstRes = await firstPromise;
      assert.equal(firstRes.status, 200);
      assert.equal(cliCalls, 1);

      // Preview token remained unconsumed after 409 and succeeds once lock is released
      const laterConfirm = await post("/api/orca/pair/confirm", {
        previewToken: prevRes.preview.previewToken,
        expectedFingerprint: loopback.fingerprint,
      });
      assert.equal(laterConfirm.status, 200);
    } finally {
      await server.close();
      await hub.shutdown();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
