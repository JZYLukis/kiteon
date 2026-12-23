import assert from "node:assert/strict";
import crypto from "node:crypto";
import { describe, it } from "node:test";
import zlib from "node:zlib";
import nacl from "tweetnacl";
import {
  decodePossiblyCompressedOrcaPayload,
  decryptOrcaFrame,
  deriveMobileE2EEV2Keys,
  deriveMobileE2EEV2KeysFromSharedSecret,
  deriveOrcaEd25519PublicKeyB64,
  encodeMobileE2EEV2Transcript,
  encryptOrcaFrame,
  generateOrcaDeviceEd25519KeyPair,
  MAX_CONSECUTIVE_DECRYPT_FAILURES,
  ORCA_COMPRESSED_FRAME_HEADER_BYTES,
  ORCA_COMPRESSED_FRAME_MAGIC,
  ORCA_COMPRESSED_PAYLOAD_KIND_TEXT,
  OrcaE2EEV2Session,
  signOrcaDeviceProof,
  validateMobileE2EEV2Hello,
  validateMobileE2EEV2Ready,
  verifyOrcaDeviceProof,
} from "../src/orca-e2ee-v2.js";
import { decodeCanonicalBase64, encodeCanonicalBase64 } from "../src/orca-types.js";

function makeHelloReadyPair(options: {
  transport: "direct" | "relay";
  relayHostId?: string;
  ciphers?: ("xsalsa20-poly1305" | "aes-256-gcm")[];
  selectedCipher?: "xsalsa20-poly1305" | "aes-256-gcm";
}) {
  const clientKp = nacl.box.keyPair();
  const desktopKp = nacl.box.keyPair();
  const clientNonce = new Uint8Array(crypto.randomBytes(32));
  const desktopNonce = new Uint8Array(crypto.randomBytes(32));
  const context =
    options.transport === "relay"
      ? {
          protocol: "orca-mobile-e2ee" as const,
          initiator: "mobile" as const,
          responder: "desktop" as const,
          transport: "relay" as const,
          relayHostId: options.relayHostId ?? "AbCdEfGhIjKlMnOp",
        }
      : {
          protocol: "orca-mobile-e2ee" as const,
          initiator: "mobile" as const,
          responder: "desktop" as const,
          transport: "direct" as const,
        };
  const hello = {
    type: "e2ee_hello" as const,
    v: 2 as const,
    clientPublicKeyB64: encodeCanonicalBase64(clientKp.publicKey),
    clientNonceB64: encodeCanonicalBase64(clientNonce),
    capabilities: {
      framing: [2] as [2],
      payloadKinds: ["text", "binary"] as ["text", "binary"],
      ...(options.ciphers ? { ciphers: options.ciphers } : {}),
    },
    context,
  };
  const ready = {
    type: "e2ee_ready" as const,
    v: 2 as const,
    desktopPublicKeyB64: encodeCanonicalBase64(desktopKp.publicKey),
    clientNonceB64: encodeCanonicalBase64(clientNonce),
    desktopNonceB64: encodeCanonicalBase64(desktopNonce),
    selection: {
      framing: 2 as const,
      payloadKinds: ["text", "binary"] as ["text", "binary"],
      ...(options.ciphers ? { cipher: options.selectedCipher ?? options.ciphers[0] } : {}),
    },
    context,
  };
  return { clientKp, desktopKp, hello, ready };
}

describe("Orca E2EE v2 transcript, key schedule & framing", () => {
  it("validates exact key sets and rejects extra/undefined cipher keys", () => {
    const direct = makeHelloReadyPair({ transport: "direct" });
    assert.ok(validateMobileE2EEV2Hello(direct.hello));
    assert.ok(validateMobileE2EEV2Ready(direct.ready, direct.hello));

    // Reject explicit ciphers: undefined
    const badHello = {
      ...direct.hello,
      capabilities: { ...direct.hello.capabilities, ciphers: undefined },
    };
    assert.equal(validateMobileE2EEV2Hello(badHello), null);

    // Reject direct context carrying relayHostId
    const badCtxHello = {
      ...direct.hello,
      context: { ...direct.hello.context, relayHostId: "AbCdEfGhIjKlMnOp" },
    };
    assert.equal(validateMobileE2EEV2Hello(badCtxHello), null);

    // Reject ready carrying cipher when hello omitted ciphers
    const badReady = {
      ...direct.ready,
      selection: { ...direct.ready.selection, cipher: "xsalsa20-poly1305" },
    };
    assert.equal(validateMobileE2EEV2Ready(badReady, direct.hello), null);

    // Reject ready with wrong clientNonceB64, wrong context, or non-offered cipher
    assert.equal(
      validateMobileE2EEV2Ready(
        { ...direct.ready, clientNonceB64: encodeCanonicalBase64(new Uint8Array(32).fill(9)) },
        direct.hello,
      ),
      null,
    );
    assert.equal(
      validateMobileE2EEV2Ready(
        {
          ...direct.ready,
          context: { ...direct.ready.context, transport: "relay", relayHostId: "AbCdEfGhIjKlMnOp" },
        },
        direct.hello,
      ),
      null,
    );
    const offered = makeHelloReadyPair({ transport: "direct", ciphers: ["xsalsa20-poly1305"] });
    assert.equal(
      validateMobileE2EEV2Ready(
        { ...offered.ready, selection: { ...offered.ready.selection, cipher: "aes-256-gcm" } },
        offered.hello,
      ),
      null,
    );

    // Reject unknown extra key
    assert.equal(validateMobileE2EEV2Hello({ ...direct.hello, extra: 1 }), null);
  });

  it("encodes 24 TLV items without ciphers and 26 TLV items with ciphers, always writing relay-host-id", () => {
    const countTlv = (buf: Uint8Array): string[] => {
      const names: string[] = [];
      const view = Buffer.from(buf);
      let off = 0;
      while (off < view.byteLength) {
        const nameLen = view.readUInt32BE(off);
        off += 4;
        const name = view.subarray(off, off + nameLen).toString("utf8");
        off += nameLen;
        const valLen = view.readUInt32BE(off);
        off += 4 + valLen;
        names.push(name);
      }
      assert.equal(off, view.byteLength);
      return names;
    };

    const directNoCiphers = makeHelloReadyPair({ transport: "direct" });
    const fields24 = countTlv(encodeMobileE2EEV2Transcript(directNoCiphers));
    assert.equal(fields24.length, 24);
    assert.ok(fields24.includes("mobile-to-desktop.context.relay-host-id"));
    assert.ok(fields24.includes("desktop-to-mobile.context.relay-host-id"));
    assert.ok(!fields24.includes("mobile-to-desktop.capabilities.ciphers"));
    assert.ok(!fields24.includes("desktop-to-mobile.selection.cipher"));

    const relayWithCiphers = makeHelloReadyPair({
      transport: "relay",
      ciphers: ["aes-256-gcm", "xsalsa20-poly1305"],
      selectedCipher: "aes-256-gcm",
    });
    const fields26 = countTlv(encodeMobileE2EEV2Transcript(relayWithCiphers));
    assert.equal(fields26.length, 26);
    assert.equal(fields26[7], "mobile-to-desktop.capabilities.ciphers");
    assert.equal(fields26[20], "desktop-to-mobile.selection.cipher");
  });

  it("derives identical keys for client and desktop under both xsalsa20-poly1305 and aes-256-gcm", () => {
    for (const cfg of [
      { transport: "direct" as const },
      {
        transport: "direct" as const,
        ciphers: ["aes-256-gcm", "xsalsa20-poly1305"] as ("aes-256-gcm" | "xsalsa20-poly1305")[],
        selectedCipher: "aes-256-gcm" as const,
      },
    ]) {
      const pair = makeHelloReadyPair(cfg);
      const clientKeys = deriveMobileE2EEV2Keys(pair, pair.desktopKp.publicKey, pair.clientKp.secretKey);
      const desktopKeys = deriveMobileE2EEV2Keys(pair, pair.clientKp.publicKey, pair.desktopKp.secretKey);
      assert.equal(clientKeys.transcriptHashHex, desktopKeys.transcriptHashHex);
      assert.deepEqual(clientKeys.mobileToDesktopKey, desktopKeys.mobileToDesktopKey);
      assert.deepEqual(clientKeys.desktopToMobileKey, desktopKeys.desktopToMobileKey);
      assert.deepEqual(clientKeys.sessionId, desktopKeys.sessionId);

      const plaintext = Buffer.from('{"ok":true,"msg":"hello"}', "utf8");
      const wire = encryptOrcaFrame(clientKeys, "mobile-to-desktop", "text", 0n, plaintext);
      if (clientKeys.cipher === "aes-256-gcm") {
        assert.equal(wire.byteLength, 12 + 16 + plaintext.byteLength);
      } else {
        assert.equal(wire.byteLength, 24 + 16 + 42 + plaintext.byteLength);
      }
      const decrypted = decryptOrcaFrame(desktopKeys, "mobile-to-desktop", "text", 0n, wire);
      assert.deepEqual(Buffer.from(decrypted!), plaintext);

      // Counter replay/skip rejected
      assert.equal(decryptOrcaFrame(desktopKeys, "mobile-to-desktop", "text", 1n, wire), null);
      // Wrong direction / payload kind rejected
      assert.equal(decryptOrcaFrame(desktopKeys, "desktop-to-mobile", "text", 0n, wire), null);
      assert.equal(decryptOrcaFrame(desktopKeys, "mobile-to-desktop", "binary", 0n, wire), null);
      // Tampered tag rejected
      const tampered = wire.slice();
      tampered[tampered.byteLength - 1]! ^= 0xff;
      assert.equal(decryptOrcaFrame(desktopKeys, "mobile-to-desktop", "text", 0n, tampered), null);
    }
  });

  it("rejects legacy v1 downgrade and pinned host public key mismatch", () => {
    const desktopKp = nacl.box.keyPair();
    const wrongKp = nacl.box.keyPair();
    const pinnedB64 = encodeCanonicalBase64(desktopKp.publicKey);
    const session = new OrcaE2EEV2Session({ pinnedHostPublicKeyB64: pinnedB64 });

    const v1Res = session.acceptReady({ type: "e2ee_ready", v: 1 });
    assert.equal(v1Res.ok, false);
    if (!v1Res.ok) assert.equal(v1Res.code, "downgrade_refused");

    const mismatchRes = session.acceptReady({
      type: "e2ee_ready",
      v: 2,
      desktopPublicKeyB64: encodeCanonicalBase64(wrongKp.publicKey),
      clientNonceB64: session.pendingHello.clientNonceB64,
      desktopNonceB64: encodeCanonicalBase64(new Uint8Array(crypto.randomBytes(32))),
      selection: { framing: 2, payloadKinds: ["text", "binary"] },
      context: session.pendingHello.context,
    });
    assert.equal(mismatchRes.ok, false);
    if (!mismatchRes.ok) assert.equal(mismatchRes.code, "host_key_mismatch");
  });

  it("triggers disconnect after 5 consecutive decrypt failures and rejects non-canonical base64", () => {
    const desktopKp = nacl.box.keyPair();
    const pinnedB64 = encodeCanonicalBase64(desktopKp.publicKey);
    const session = new OrcaE2EEV2Session({ pinnedHostPublicKeyB64: pinnedB64 });
    const accepted = session.acceptReady({
      type: "e2ee_ready",
      v: 2,
      desktopPublicKeyB64: pinnedB64,
      clientNonceB64: session.pendingHello.clientNonceB64,
      desktopNonceB64: encodeCanonicalBase64(new Uint8Array(crypto.randomBytes(32))),
      selection: { framing: 2, payloadKinds: ["text", "binary"] },
      context: session.pendingHello.context,
    });
    assert.equal(accepted.ok, true);

    for (let i = 1; i < MAX_CONSECUTIVE_DECRYPT_FAILURES; i += 1) {
      const r = session.openIncoming("not!canonical", false);
      assert.equal(r.ok, false);
      if (!r.ok) assert.equal(r.shouldDisconnect, false);
    }
    const last = session.openIncoming("AAAA", false);
    assert.equal(last.ok, false);
    if (!last.ok) assert.equal(last.shouldDisconnect, true);
  });

  it("signs and verifies Ed25519 device proofs with domain separation", () => {
    const kp = generateOrcaDeviceEd25519KeyPair();
    assert.equal(deriveOrcaEd25519PublicKeyB64(kp.privateKeyB64), kp.publicKeyB64);
    const transcriptHash = new Uint8Array(crypto.randomBytes(32));
    const regProof = signOrcaDeviceProof("register", transcriptHash, kp.privateKeyB64);
    assert.equal(verifyOrcaDeviceProof("register", transcriptHash, kp.publicKeyB64, regProof), true);
    assert.equal(verifyOrcaDeviceProof("auth", transcriptHash, kp.publicKeyB64, regProof), false);
    const authProof = signOrcaDeviceProof("auth", transcriptHash, kp.privateKeyB64);
    assert.equal(verifyOrcaDeviceProof("auth", transcriptHash, kp.publicKeyB64, authProof), true);
  });

  it("decompresses 6-byte header 0x7a binary frames safely and rejects malformed, wrong kind, length mismatch, and bombs", () => {
    const payload = Buffer.from("hello compressed orca ".repeat(50), "utf8");
    const gz = zlib.gzipSync(payload);
    const header = Buffer.alloc(ORCA_COMPRESSED_FRAME_HEADER_BYTES);
    header[0] = ORCA_COMPRESSED_FRAME_MAGIC;
    header[1] = ORCA_COMPRESSED_PAYLOAD_KIND_TEXT;
    header.writeUInt32LE(payload.byteLength, 2);
    const framed = Buffer.concat([header, gz]);
    assert.equal(decodePossiblyCompressedOrcaPayload(framed, true, 4096), payload.toString("utf8"));
    // Oversize bomb guard
    assert.throws(() => decodePossiblyCompressedOrcaPayload(framed, true, 128), /exceeds limit/i);
    // Truncated header (< 6 bytes)
    assert.throws(() => decodePossiblyCompressedOrcaPayload(Buffer.from([0x7a, 0x01, 0x00]), true, 4096), /expected at least 6 bytes/i);
    // Unknown / non-text payloadKind
    const badKind = Buffer.from(framed);
    badKind[1] = 2;
    assert.throws(() => decodePossiblyCompressedOrcaPayload(badKind, true, 4096), /payloadKind/i);
    // Declared inflatedByteLength mismatch
    const badLen = Buffer.from(framed);
    badLen.writeUInt32LE(payload.byteLength + 1, 2);
    assert.throws(() => decodePossiblyCompressedOrcaPayload(badLen, true, 4096), /length mismatch/i);
  });

  it("matches official MIT mobile-e2ee-v2-fixtures.ts golden vector byte-for-byte (P1-3)", () => {
    const rep = (b: number) => Buffer.alloc(32, b).toString("base64");
    const context = {
      protocol: "orca-mobile-e2ee" as const,
      initiator: "mobile" as const,
      responder: "desktop" as const,
      transport: "relay" as const,
      relayHostId: "AbCdEf0123_-xyZ9",
    };
    const derived = deriveMobileE2EEV2KeysFromSharedSecret(
      {
        hello: {
          type: "e2ee_hello",
          v: 2,
          clientPublicKeyB64: rep(1),
          clientNonceB64: rep(2),
          capabilities: { framing: [2], payloadKinds: ["text", "binary"] },
          context,
        },
        ready: {
          type: "e2ee_ready",
          v: 2,
          desktopPublicKeyB64: rep(3),
          clientNonceB64: rep(2),
          desktopNonceB64: rep(4),
          selection: { framing: 2, payloadKinds: ["text", "binary"] },
          context,
        },
      },
      new Uint8Array(32).fill(5),
    );
    assert.equal(derived.transcriptLength, 1347);
    assert.equal(derived.transcriptHashHex, "ca6385f8bbf64a223fdd59587bfb67e2373891ce9e6d85ab41df8b7a20a168e3");
    assert.equal(Buffer.from(derived.mobileToDesktopKey).toString("hex"), "df17ff534df77fd3a30999f4e6200c8fcedefbb15d369301ca62c3cdfea9559a");
    assert.equal(Buffer.from(derived.desktopToMobileKey).toString("hex"), "71365fcf8212a6d63caf909ee28de3c8f689682ef298a374136055e0ab1cde4a");
    assert.equal(Buffer.from(derived.sessionId).toString("hex"), "339ae1f2bdff63481857d2813c2f19dd1f5aa4824705d5e5daeb25dae7b9196e");
  });

  it("rejects non-canonical base64 unused bits, whitespace/padding, shares recvCounter across text+binary, guards sealText overflow for both ciphers, and requires relayHostId", () => {
    assert.equal(decodeCanonicalBase64("AB=="), null);
    assert.equal(decodeCanonicalBase64("AAB="), null);
    assert.equal(decodeCanonicalBase64("AA AA"), null);
    assert.equal(decodeCanonicalBase64("AAAA\n"), null);
    assert.equal(decodeCanonicalBase64("AA=A"), null);
    assert.equal(decodeCanonicalBase64("AA==="), null);

    const desktopKp = nacl.box.keyPair();
    const pinnedB64 = encodeCanonicalBase64(desktopKp.publicKey);
    assert.throws(() => new OrcaE2EEV2Session({ pinnedHostPublicKeyB64: pinnedB64, transportKind: "relay" }), /relayHostId/);

    // Also verify aes-256-gcm sealText overflow does not advance sendCounter
    const gcmSession = new OrcaE2EEV2Session({
      pinnedHostPublicKeyB64: pinnedB64,
      offerCiphers: ["aes-256-gcm", "xsalsa20-poly1305"],
    });
    const gcmDesktopNonce = encodeCanonicalBase64(new Uint8Array(crypto.randomBytes(32)));
    const gcmReady = {
      type: "e2ee_ready" as const,
      v: 2 as const,
      desktopPublicKeyB64: pinnedB64,
      clientNonceB64: gcmSession.pendingHello.clientNonceB64,
      desktopNonceB64: gcmDesktopNonce,
      selection: { framing: 2 as const, payloadKinds: ["text", "binary"] as ["text", "binary"], cipher: "aes-256-gcm" as const },
      context: gcmSession.pendingHello.context,
    };
    assert.equal(gcmSession.acceptReady(gcmReady).ok, true);
    assert.throws(() => gcmSession.sealText("b".repeat(2000), 1024), /exceeds/);
    const gcmWire = decodeCanonicalBase64(gcmSession.sealText('{"gcm":1}', 1024))!;
    const gcmDesktopKeys = deriveMobileE2EEV2Keys(
      { hello: gcmSession.pendingHello, ready: gcmReady },
      decodeCanonicalBase64(gcmSession.pendingHello.clientPublicKeyB64, 32)!,
      desktopKp.secretKey,
    );
    assert.equal(Buffer.from(decryptOrcaFrame(gcmDesktopKeys, "mobile-to-desktop", "text", 0n, gcmWire)!).toString("utf8"), '{"gcm":1}');

    // Corrupted 0x7a compressed frame returns compressed-frame reason
    const badCompressed = encryptOrcaFrame(
      gcmDesktopKeys,
      "desktop-to-mobile",
      "binary",
      0n,
      Buffer.from([ORCA_COMPRESSED_FRAME_MAGIC, 0x00, 0x01, 0x02]),
    );
    const badRes = gcmSession.openIncoming(badCompressed, true);
    assert.equal(badRes.ok, false);
    if (!badRes.ok) {
      assert.equal(badRes.shouldDisconnect, true);
      assert.match(badRes.reason, /compressed/i);
    }

    const session = new OrcaE2EEV2Session({ pinnedHostPublicKeyB64: pinnedB64 });
    const desktopNonce = encodeCanonicalBase64(new Uint8Array(crypto.randomBytes(32)));
    const accepted = session.acceptReady({
      type: "e2ee_ready",
      v: 2,
      desktopPublicKeyB64: pinnedB64,
      clientNonceB64: session.pendingHello.clientNonceB64,
      desktopNonceB64: desktopNonce,
      selection: { framing: 2, payloadKinds: ["text", "binary"] },
      context: session.pendingHello.context,
    });
    assert.equal(accepted.ok, true);
    if (!accepted.ok) return;

    // P0-1: oversized sealText MUST throw without advancing sendCounter
    assert.throws(() => session.sealText("a".repeat(2000), 1024), /exceeds/);
    const okWire = decodeCanonicalBase64(session.sealText('{"ok":1}', 1024))!;
    const desktopKeys = deriveMobileE2EEV2Keys(
      {
        hello: session.pendingHello,
        ready: {
          type: "e2ee_ready",
          v: 2,
          desktopPublicKeyB64: pinnedB64,
          clientNonceB64: session.pendingHello.clientNonceB64,
          desktopNonceB64: desktopNonce,
          selection: { framing: 2, payloadKinds: ["text", "binary"] },
          context: session.pendingHello.context,
        },
      },
      decodeCanonicalBase64(session.pendingHello.clientPublicKeyB64, 32)!,
      desktopKp.secretKey,
    );
    assert.equal(Buffer.from(decryptOrcaFrame(desktopKeys, "mobile-to-desktop", "text", 0n, okWire)!).toString("utf8"), '{"ok":1}');

    // Interleaved text (0n) + binary (1n) + text (2n) sharing recvCounter
    const t0 = encodeCanonicalBase64(encryptOrcaFrame(desktopKeys, "desktop-to-mobile", "text", 0n, Buffer.from('{"n":0}')));
    const b1 = encryptOrcaFrame(desktopKeys, "desktop-to-mobile", "binary", 1n, Buffer.from('{"n":1}'));
    const t2 = encodeCanonicalBase64(encryptOrcaFrame(desktopKeys, "desktop-to-mobile", "text", 2n, Buffer.from('{"n":2}')));
    assert.deepEqual(session.openIncoming(t0, false), { ok: true, text: '{"n":0}' });
    assert.deepEqual(session.openIncoming(b1, true), { ok: true, text: '{"n":1}' });
    assert.deepEqual(session.openIncoming(t2, false), { ok: true, text: '{"n":2}' });
  });
});
