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
  saveOrcaPairingCredentials,
  toPublicOrcaPairingStatus,
  validateOrcaPairingCredentials,
} from "../src/orca-pairing.js";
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
  });

  it("rejects scheme/host spoofing, legacy v1, oversized input, and expired relay invites", () => {
    const code = makeCode({
      v: 2,
      endpoint: "ws://127.0.0.1:6768",
      publicKeyB64: SAMPLE_PUB,
      deviceToken: "tok_abc123",
    });
    assert.throws(() => parseOrcaPairingInput(`orca://pairing?code=${code}`));
    assert.throws(() => parseOrcaPairingInput(`orca://pair/extra?code=${code}`));
    assert.throws(() => parseOrcaPairingInput("x".repeat(MAX_ORCA_PAIRING_INPUT_BYTES + 1)));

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
  });

  it("flags non-loopback ws:// endpoints and requires explicit confirmation when enforced", () => {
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
  });

  it("saves, reads, hashes, redacts, and deletes orca-pairing.json cleanly", () => {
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
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
