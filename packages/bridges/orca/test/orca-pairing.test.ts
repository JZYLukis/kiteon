import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import {
  deleteOrcaPairingCredentials,
  extractOrcaSecrets,
  formatOrcaHostKeyFingerprint,
  MAX_ORCA_PAIRING_INPUT_BYTES,
  parseOrcaPairingInput,
  readOrcaPairingCredentials,
  readOrcaPairingFileHash,
  runOrcaPairingHandshake,
  saveOrcaPairingCredentials,
  toPublicOrcaPairingStatus,
  validateOrcaPairingCredentials,
} from "../src/orca-pairing.js";
import { generateOrcaDeviceEd25519KeyPair } from "../src/orca-e2ee-v2.js";
import { encodeCanonicalBase64, encodeCanonicalBase64Url } from "../src/orca-types.js";

function makeCode(payload: Record<string, unknown>): string {
  return encodeCanonicalBase64Url(Buffer.from(JSON.stringify(payload), "utf8"));
}

const SAMPLE_PUB = encodeCanonicalBase64(new Uint8Array(crypto.randomBytes(32)));

describe("Orca pairing URI parser, fingerprint & atomic 0o600 storage", () => {
  it("parses orca://pair?code=... and bare base64url and formats XXXX XXXX XXXX XXXX fingerprint", () => {
    const code = makeCode({
      v: 2,
      endpoint: "ws://127.0.0.1:6768",
      publicKeyB64: SAMPLE_PUB,
      deviceToken: "tok_synthetic_0123456789abcdef",
      scope: "mobile",
      host: { installationId: "11111111-2222-4333-8444-555555555555" },
    });
    const parsedUri = parseOrcaPairingInput(`orca://pair?code=${code}`);
    assert.equal(parsedUri.endpoint, "ws://127.0.0.1:6768");
    assert.equal(parsedUri.endpointKind, "loopback");
    assert.equal(parsedUri.requiresInsecureRemoteConfirm, false);
    assert.equal(parsedUri.installationIdPrefix, "11111111");
    assert.match(parsedUri.hostKeyFingerprint, /^[0-9A-F]{4} [0-9A-F]{4} [0-9A-F]{4} [0-9A-F]{4}$/);

    const parsedBare = parseOrcaPairingInput(code);
    assert.equal(parsedBare.hostKeyFingerprint, parsedUri.hostKeyFingerprint);
    assert.equal(parsedBare.hostKeyFingerprint, formatOrcaHostKeyFingerprint(parsedUri.hostPublicKeyBytes));

    // Fixed known SHA-256 fingerprint vector (32 bytes of 0x01)
    const fixedExpectedHex = crypto
      .createHash("sha256")
      .update(Buffer.alloc(32, 0x01))
      .digest()
      .subarray(0, 8)
      .toString("hex")
      .toUpperCase();
    assert.equal(
      formatOrcaHostKeyFingerprint(new Uint8Array(32).fill(0x01)),
      "72CD 6E84 22C4 07FB",
    );
    assert.equal(
      `${fixedExpectedHex.slice(0, 4)} ${fixedExpectedHex.slice(4, 8)} ${fixedExpectedHex.slice(8, 12)} ${fixedExpectedHex.slice(12, 16)}`,
      "72CD 6E84 22C4 07FB",
    );

    // Pure #fragment, #code=fragment, and orca://pair#code=... accepted
    assert.equal(parseOrcaPairingInput(`#${code}`).hostKeyFingerprint, parsedUri.hostKeyFingerprint);
    assert.equal(parseOrcaPairingInput(`#code=${code}`).hostKeyFingerprint, parsedUri.hostKeyFingerprint);
    assert.equal(parseOrcaPairingInput(`orca://pair#code=${code}`).hostKeyFingerprint, parsedUri.hostKeyFingerprint);
  });

  it("rejects scheme/host/fragment spoofing, userinfo/port, control chars, zero keys, non-finite expires, and expired relay invites", () => {
    const code = makeCode({
      v: 2,
      endpoint: "ws://127.0.0.1:6768",
      publicKeyB64: SAMPLE_PUB,
      deviceToken: "tok_abc123",
    });
    assert.throws(() => parseOrcaPairingInput(`orca://pairing?code=${code}`));
    assert.throws(() => parseOrcaPairingInput(`orca://pair/extra?code=${code}`));
    assert.throws(() => parseOrcaPairingInput(`orca://user:pass@pair?code=${code}`));
    assert.throws(() => parseOrcaPairingInput(`orca://pair:1234?code=${code}`));
    assert.throws(() => parseOrcaPairingInput(`https://evil.example/phish#${code}`));
    assert.throws(() => parseOrcaPairingInput(`orca-pair://#${code}`));
    assert.throws(() => parseOrcaPairingInput(`javascript:alert(1)#${code}`));
    assert.throws(() => parseOrcaPairingInput(`\n${code}`));
    assert.throws(() => parseOrcaPairingInput(`${code}\r`));
    assert.throws(() => parseOrcaPairingInput("x".repeat(MAX_ORCA_PAIRING_INPUT_BYTES + 1)));

    const zeroKeyCode = makeCode({
      v: 2,
      endpoint: "ws://127.0.0.1:6768",
      publicKeyB64: encodeCanonicalBase64(new Uint8Array(32)),
      deviceToken: "tok_abc123",
    });
    assert.throws(() => parseOrcaPairingInput(zeroKeyCode), /non-zero/);

    const v1Code = makeCode({
      v: 1,
      endpoint: "ws://127.0.0.1:6768",
      publicKeyB64: SAMPLE_PUB,
      deviceToken: "tok_abc123",
    });
    assert.throws(() => parseOrcaPairingInput(v1Code), /E2EE v2/);

    const expiredCode = makeCode({
      v: 2,
      endpoint: "ws://127.0.0.1:6768",
      publicKeyB64: SAMPLE_PUB,
      deviceToken: "tok_abc123",
      relay: { inviteExpiresAt: Date.now() - 10_000 },
    });
    assert.throws(() => parseOrcaPairingInput(expiredCode), /expired/);

    const nanExpiresCode = makeCode({
      v: 2,
      endpoint: "ws://127.0.0.1:6768",
      publicKeyB64: SAMPLE_PUB,
      deviceToken: "tok_abc123",
      relay: { inviteExpiresAt: "not-a-number" },
    });
    assert.throws(() => parseOrcaPairingInput(nanExpiresCode), /finite/);

    const badRelayUrl = makeCode({
      v: 2,
      endpoint: "ws://127.0.0.1:6768",
      publicKeyB64: SAMPLE_PUB,
      deviceToken: "tok_abc123",
      relay: { url: "not-a-url-secret-token-xyz" },
    });
    assert.throws(
      () => parseOrcaPairingInput(badRelayUrl),
      (err: unknown) => err instanceof Error && !err.message.includes("secret-token-xyz"),
    );
  });

  it("flags non-loopback ws:// endpoints and non-loopback plaintext relay URLs and enforces confirmation", () => {
    const lanCode = makeCode({
      v: 2,
      endpoint: "ws://192.168.1.25:6768",
      publicKeyB64: SAMPLE_PUB,
      deviceToken: "tok_lan_123456",
    });
    const preview = parseOrcaPairingInput(lanCode);
    assert.equal(preview.endpointKind, "lan");
    assert.equal(preview.requiresInsecureRemoteConfirm, true);
    assert.throws(() => parseOrcaPairingInput(lanCode, { enforceInsecureRemote: true }));
    const allowed = parseOrcaPairingInput(lanCode, {
      enforceInsecureRemote: true,
      allowInsecureRemote: true,
    });
    assert.equal(allowed.endpointKind, "lan");

    // Loopback endpoint + non-loopback http:// or ws:// relay MUST trigger requiresInsecureRemoteConfirm
    for (const relayUrl of ["http://relay.example.invalid:8080", "ws://relay.example.invalid:8080"]) {
      const code = makeCode({
        v: 2,
        endpoint: "ws://127.0.0.1:6768",
        publicKeyB64: SAMPLE_PUB,
        deviceToken: "tok_relay_plain",
        relay: { url: relayUrl },
      });
      const rPrev = parseOrcaPairingInput(code);
      assert.equal(rPrev.endpointKind, "loopback");
      assert.equal(rPrev.requiresInsecureRemoteConfirm, true);
      assert.equal(rPrev.relay?.url, relayUrl);
      assert.throws(() => parseOrcaPairingInput(code, { enforceInsecureRemote: true }));
      const rAllowed = parseOrcaPairingInput(code, {
        enforceInsecureRemote: true,
        allowInsecureRemote: true,
      });
      assert.equal(rAllowed.hasRelay, true);
    }
  });

  it("saves, reads, hashes, redacts, and deletes orca-pairing.json cleanly", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-orca-pair-"));
    try {
      const parsed = parseOrcaPairingInput(
        makeCode({
          v: 2,
          endpoint: "ws://127.0.0.1:6768",
          publicKeyB64: SAMPLE_PUB,
          deviceToken: "tok_secret_value_xyz",
        }),
      );
      const saved = saveOrcaPairingCredentials(tmpDir, {
        version: 1,
        v: 2,
        endpoint: parsed.endpoint,
        endpointKind: parsed.endpointKind,
        hostPublicKeyB64: parsed.hostPublicKeyB64,
        hostKeyFingerprint: parsed.hostKeyFingerprint,
        authKind: "token",
        deviceToken: "tok_secret_value_xyz",
        hasRelay: false,
        preferredCipher: "xsalsa20-poly1305",
        v2Latched: true,
        pairedAt: 1000,
        updatedAt: 2000,
      });
      const loaded = readOrcaPairingCredentials(tmpDir);
      assert.deepEqual(loaded, saved);
      assert.ok(readOrcaPairingFileHash(tmpDir).length === 64);
      if (process.platform !== "win32") {
        const mode = fs.statSync(path.join(tmpDir, "orca-pairing.json")).mode & 0o777;
        assert.equal(mode, 0o600);
      }

      const pub = toPublicOrcaPairingStatus(loaded);
      assert.equal(pub.paired, true);
      assert.equal("deviceToken" in pub, false);
      assert.deepEqual(extractOrcaSecrets(loaded), ["tok_secret_value_xyz"]);

      assert.equal(deleteOrcaPairingCredentials(tmpDir), true);
      assert.equal(readOrcaPairingCredentials(tmpDir), null);
      assert.equal(readOrcaPairingFileHash(tmpDir), "");

      // Accept https:// relay URL in preview and reject invalid non-32B Ed25519 private key seed (P2-3)
      const httpsRelay = parseOrcaPairingInput(
        makeCode({
          v: 2,
          endpoint: "ws://127.0.0.1:6768",
          publicKeyB64: SAMPLE_PUB,
          deviceToken: "tok_relay_https",
          relay: { url: "https://relay.example.invalid" },
        }),
      );
      assert.equal(httpsRelay.hasRelay, true);
      assert.throws(
        () =>
          validateOrcaPairingCredentials({
            version: 1,
            v: 2,
            endpoint: "ws://127.0.0.1:6768",
            hostPublicKeyB64: SAMPLE_PUB,
            authKind: "device-key",
            deviceId: "dev_1",
            deviceEd25519PublicKeyB64: SAMPLE_PUB,
            deviceEd25519PrivateKeyB64: "not-32-bytes",
            v2Latched: true,
          }),
        /Incomplete device-key/,
      );

      // Mismatched Ed25519 pub/priv rejected & residual deviceToken stripped in device-key mode
      const edKp = generateOrcaDeviceEd25519KeyPair();
      const edKp2 = generateOrcaDeviceEd25519KeyPair();
      assert.throws(
        () =>
          validateOrcaPairingCredentials({
            version: 1,
            v: 2,
            endpoint: "ws://127.0.0.1:6768",
            hostPublicKeyB64: SAMPLE_PUB,
            authKind: "device-key",
            deviceId: "dev_1",
            deviceEd25519PublicKeyB64: edKp2.publicKeyB64,
            deviceEd25519PrivateKeyB64: edKp.privateKeyB64,
            v2Latched: true,
          }),
        /does not match/,
      );
      const validKeyCreds = validateOrcaPairingCredentials({
        version: 1,
        v: 2,
        endpoint: "ws://127.0.0.1:6768",
        hostPublicKeyB64: SAMPLE_PUB,
        authKind: "device-key",
        deviceId: "dev_1",
        deviceEd25519PublicKeyB64: edKp.publicKeyB64,
        deviceEd25519PrivateKeyB64: edKp.privateKeyB64,
        deviceToken: "tok_should_be_stripped",
        v2Latched: true,
      });
      assert.equal(validKeyCreds.deviceToken, undefined);

      // runOrcaPairingHandshake shares total timeout budget
      const parsedSlow = parseOrcaPairingInput(
        makeCode({
          v: 2,
          endpoint: "ws://127.0.0.1:6768",
          publicKeyB64: SAMPLE_PUB,
          deviceToken: "tok_slow",
        }),
      );
      const keepAlive = setTimeout(() => undefined, 500);
      try {
        await assert.rejects(
          () =>
            runOrcaPairingHandshake(parsedSlow, {
              timeoutMs: 80,
              webSocketFactory: () => ({
                send() {},
                close() {},
                on() { return undefined; },
              }),
            }),
          /timed out|timeout/i,
        );
      } finally {
        clearTimeout(keepAlive);
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
