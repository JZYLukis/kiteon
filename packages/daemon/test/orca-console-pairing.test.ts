import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { KiteonConsoleServer } from "../src/console/console-server.js";
import { createBackendFromHostConfig, OrcaBridgeModuleLike } from "../src/runtime/backend-factory.js";
import { DaemonHub } from "../src/runtime/daemon-hub.js";
import { createDefaultHostConfig, loadHostConfig } from "../src/runtime/host-config.js";
import { DaemonCore } from "../src/core/daemon-core.js";
import { KiteonSessionBackend } from "../src/core/backend.js";

function makeFakePairingInput(endpoint: string, pubSeed: number, token: string): {
  uri: string;
  fingerprint: string;
  pubB64: string;
} {
  const pubBytes = Buffer.alloc(32, pubSeed);
  const pubB64 = pubBytes.toString("base64");
  const digest = crypto.createHash("sha256").update(pubBytes).digest();
  const hex = digest.subarray(0, 8).toString("hex").toUpperCase();
  const fingerprint = `${hex.slice(0, 4)} ${hex.slice(4, 8)} ${hex.slice(8, 12)} ${hex.slice(12, 16)}`;
  const code = Buffer.from(
    JSON.stringify({
      v: 2,
      endpoint,
      publicKeyB64: pubB64,
      deviceToken: token,
      scope: "mobile",
      host: { installationId: "11111111-2222-4333-8444-555555555555" },
    }),
    "utf8",
  ).toString("base64url");
  return { uri: `orca://pair?code=${code}`, fingerprint, pubB64 };
}

function makeFakeOrcaModule(options: { failHandshake?: boolean } = {}): OrcaBridgeModuleLike {
  return {
    createOrcaBridgeBackend: async () => {
      throw new Error("not used directly");
    },
    parseOrcaPairingInput: (raw: string) => {
      const code = new URL(raw).searchParams.get("code")!;
      const payload = JSON.parse(Buffer.from(code, "base64url").toString("utf8"));
      const pubBytes = Buffer.from(payload.publicKeyB64, "base64");
      const hex = crypto.createHash("sha256").update(pubBytes).digest().subarray(0, 8).toString("hex").toUpperCase();
      const fingerprint = `${hex.slice(0, 4)} ${hex.slice(4, 8)} ${hex.slice(8, 12)} ${hex.slice(12, 16)}`;
      const isLan = payload.endpoint.startsWith("ws://192.168.");
      return {
        endpoint: payload.endpoint,
        endpointKind: isLan ? "lan" : "loopback",
        hostPublicKeyB64: payload.publicKeyB64,
        hostKeyFingerprint: fingerprint,
        deviceToken: payload.deviceToken,
        scope: payload.scope,
        hasRelay: false,
        installationIdPrefix: "11111111",
        requiresInsecureRemoteConfirm: isLan,
      };
    },
    runOrcaPairingHandshake: async (parsed: unknown) => {
      if (options.failHandshake) {
        throw new Error("Simulated handshake failure");
      }
      const p = parsed as Record<string, unknown>;
      return {
        version: 1,
        v: 2,
        endpoint: p.endpoint,
        endpointKind: p.endpointKind,
        hostPublicKeyB64: p.hostPublicKeyB64,
        hostKeyFingerprint: p.hostKeyFingerprint,
        authKind: "device-key",
        deviceId: "dev_console_1",
        deviceEd25519PublicKeyB64: Buffer.alloc(32, 7).toString("base64"),
        deviceEd25519PrivateKeyB64: "priv_super_secret_seed_value_123456",
        hasRelay: false,
        preferredCipher: "aes-256-gcm",
        v2Latched: true,
        pairedAt: 1000,
        updatedAt: 1000,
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
      if (!c) return { paired: false };
      return {
        paired: true,
        authKind: c.authKind,
        endpoint: c.endpoint,
        hostKeyFingerprint: c.hostKeyFingerprint,
      };
    },
    extractOrcaSecrets: (creds: unknown) => {
      const c = creds as Record<string, unknown> | null;
      return c && typeof c.deviceEd25519PrivateKeyB64 === "string"
        ? [c.deviceEd25519PrivateKeyB64]
        : [];
    },
  };
}

async function loginConsole(server: KiteonConsoleServer): Promise<string> {
  const ticket = server.buildOneTimeLaunchTicket();
  const res = await fetch(ticket.url, { redirect: "manual" });
  assert.equal(res.status, 303);
  const cookie = res.headers.get("set-cookie");
  assert.ok(cookie);
  return cookie.split(";")[0]!;
}

describe("Orca console two-step pairing routes & secret isolation", () => {
  it("enforces session binding, fingerprint match, single-use previewToken, rollback on failure, and sole-backend unpair", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-console-"));
    const cfg = createDefaultHostConfig("Test Hub");
    cfg.backend = "acp";
    cfg.enabledBackends = ["acp"];
    cfg.acp.enableAgy = false;
    cfg.acp.enableZcode = false;
    cfg.acp.customEngines = [{ id: "echo", name: "Echo", command: process.execPath, args: ["-e", ""] }];

    let failHandshake = false;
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
      orcaBridgeLoader: async () => makeFakeOrcaModule({ failHandshake }),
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
        fetch(`${origin}${p}`, {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Origin: origin,
            Cookie: cookie,
          },
          body: JSON.stringify(body),
        });

      // 1. Preview returns sanitized fingerprint with zero network writes
      const prevRes = await post("/api/orca/pair/preview", { pairingInput: sample.uri }, sidA);
      assert.equal(prevRes.status, 200);
      const prevData = (await prevRes.json()) as { ok: boolean; preview: Record<string, unknown> };
      assert.equal(prevData.ok, true);
      assert.equal(prevData.preview.hostKeyFingerprint, sample.fingerprint);
      assert.equal(fs.existsSync(path.join(tmpDir, "orca-pairing.json")), false);

      const previewToken = String(prevData.preview.previewToken);

      // 2. Cross-session confirm rejected (403)
      const crossRes = await post(
        "/api/orca/pair/confirm",
        { previewToken, expectedFingerprint: sample.fingerprint },
        sidB,
      );
      assert.equal(crossRes.status, 403);

      // 3. Wrong fingerprint rejected (400)
      const badFpRes = await post(
        "/api/orca/pair/confirm",
        { previewToken, expectedFingerprint: "0000 0000 0000 0000" },
        sidA,
      );
      assert.equal(badFpRes.status, 400);

      // 4. Failed handshake leaves disk untouched
      failHandshake = true;
      const failRes = await post(
        "/api/orca/pair/confirm",
        { previewToken, expectedFingerprint: sample.fingerprint },
        sidA,
      );
      assert.equal(failRes.status, 400);
      assert.equal(fs.existsSync(path.join(tmpDir, "orca-pairing.json")), false);

      // 5. Reusing consumed previewToken is rejected
      const replayRes = await post(
        "/api/orca/pair/confirm",
        { previewToken, expectedFingerprint: sample.fingerprint },
        sidA,
      );
      assert.equal(replayRes.status, 400);

      // 6. Fresh preview + confirm succeeds, persists secrets ONLY in orca-pairing.json (NOT config.json)
      failHandshake = false;
      const prev2 = (await (await post("/api/orca/pair/preview", { pairingInput: sample.uri }, sidA)).json()) as {
        preview: { previewToken: string };
      };
      const okRes = await post(
        "/api/orca/pair/confirm",
        { previewToken: prev2.preview.previewToken, expectedFingerprint: sample.fingerprint },
        sidA,
      );
      assert.equal(okRes.status, 200);
      assert.equal(fs.existsSync(path.join(tmpDir, "orca-pairing.json")), true);

      const savedCfgRaw = fs.readFileSync(path.join(tmpDir, "config.json"), "utf8");
      assert.equal(savedCfgRaw.includes("priv_super_secret_seed_value"), false);
      assert.equal(savedCfgRaw.includes("tok_secret_pair_987654"), false);
      assert.ok(loadHostConfig(tmpDir).enabledBackends.includes("orca"));

      // 7. Logs scrub Orca secrets
      hub.logHub.info("security", `leaked? ${sample.uri} priv_super_secret_seed_value_123456`);
      const logs = hub.listLogs({ limit: 50 });
      for (const entry of logs) {
        assert.equal(entry.message.includes("tok_secret_pair_987654"), false);
        assert.equal(entry.message.includes("priv_super_secret_seed_value_123456"), false);
      }

      // 8. Unpair removes pairing file cleanly
      const unpairRes = await post("/api/orca/unpair", {}, sidA);
      assert.equal(unpairRes.status, 200);
      assert.equal(fs.existsSync(path.join(tmpDir, "orca-pairing.json")), false);
      assert.equal(loadHostConfig(tmpDir).enabledBackends.includes("orca"), false);

      // Also verify sole-backend unpair does NOT throw "At least one backend connector must be enabled"
      const soleCfg = createDefaultHostConfig("Sole Orca");
      soleCfg.backend = "orca";
      soleCfg.enabledBackends = ["orca"];
      await hub.applyConfigAndReload({ backend: "orca", enabledBackends: ["orca"] });
      const soleUnpair = await hub.unpairOrcaSerialized({});
      assert.equal(soleUnpair.pairing.paired, false);
    } finally {
      await server.close();
      await hub.shutdown();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});

// Keep imported symbol referenced only for type completeness
void createBackendFromHostConfig;
