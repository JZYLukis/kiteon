import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import {
  assertStrictWebSocketUrl,
  buildPairingUri,
  buildRelayEndpoints,
  compactDiffTexts,
  computeHandshakeTranscript,
  computePairingProof,
  computePairingTokenId,
  computeRelayChannelId,
  computeSharedSecret,
  decryptRecord,
  deriveTransportKeys,
  ed25519KeyPairFromSeed,
  EncryptedChannel,
  encryptRecord,
  extractKiteonToolMeta,
  fromBase64,
  fromBase64Url,
  generateEphemeralKeyPair,
  generateIdentityKeyPair,
  isPathInsideWorkspace,
  isSubagentToolCall,
  isValidRelayChannelId,
  normalizeAgentPath,
  parseBackendCapabilitiesSnapshot,
  parseClientHello,
  parseClientMessage,
  parseFoldedSubagentTranscript,
  parsePairingUri,
  PROTOCOL_VERSION,
  randomBytes,
  signHandshake,
  signRelayDaemonAuth,
  synthesizeSubagentSnapshot,
  toBase64Url,
  toHostOsPath,
  verifyHandshake,
  verifyPairingProof,
  verifyRelayDaemonAuth,
  x25519KeyPairFromPrivate,
} from "../src/index.js";

test("E2EE full handshake, pairing proof, bidirectional encryption, replay & tamper defense", () => {
  const daemonId = generateIdentityKeyPair();
  const clientId = generateIdentityKeyPair();
  const daemonEph = generateEphemeralKeyPair();
  const clientEph = generateEphemeralKeyPair();
  const daemonNonce = randomBytes(32);
  const clientNonce = randomBytes(32);
  const pairingToken = randomBytes(32);

  const transcript = computeHandshakeTranscript({
    clientIdentityPub: clientId.publicKey,
    daemonIdentityPub: daemonId.publicKey,
    clientEphPub: clientEph.publicKey,
    daemonEphPub: daemonEph.publicKey,
    clientNonce,
    daemonNonce,
    clientId: "phone-1",
    clientLabel: "My Phone",
  });

  // Changing clientId or clientLabel changes transcript (prevents MITM metadata tampering)
  const alteredClientIdTranscript = computeHandshakeTranscript({
    clientIdentityPub: clientId.publicKey,
    daemonIdentityPub: daemonId.publicKey,
    clientEphPub: clientEph.publicKey,
    daemonEphPub: daemonEph.publicKey,
    clientNonce,
    daemonNonce,
    clientId: "phone-evil",
    clientLabel: "My Phone",
  });
  assert.notDeepEqual(transcript, alteredClientIdTranscript);

  // Pairing proof binds token possession to exact transcript
  const tokenId = computePairingTokenId(pairingToken);
  assert.equal(tokenId.length, 32);
  assert.notDeepEqual(tokenId, pairingToken);
  const proof = computePairingProof(pairingToken, transcript);
  assert.equal(verifyPairingProof(pairingToken, transcript, proof), true);
  assert.equal(verifyPairingProof(pairingToken, alteredClientIdTranscript, proof), false);
  assert.equal(verifyPairingProof(randomBytes(32), transcript, proof), false);

  const serverSig = signHandshake("server", transcript, daemonId.privateKey);
  const clientSig = signHandshake("client", transcript, clientId.privateKey);

  assert.equal(verifyHandshake("server", transcript, serverSig, daemonId.publicKey), true);
  assert.equal(verifyHandshake("client", transcript, clientSig, clientId.publicKey), true);
  assert.equal(verifyHandshake("client", transcript, serverSig, daemonId.publicKey), false);
  assert.equal(verifyHandshake("server", transcript, clientSig, clientId.publicKey), false);

  const ssClient = computeSharedSecret(clientEph.privateKey, daemonEph.publicKey);
  const ssDaemon = computeSharedSecret(daemonEph.privateKey, clientEph.publicKey);
  assert.deepEqual(ssClient, ssDaemon);

  const keysClient = deriveTransportKeys(ssClient, transcript);
  const keysDaemon = deriveTransportKeys(ssDaemon, transcript);
  assert.deepEqual(keysClient, keysDaemon);

  const clientChan = new EncryptedChannel("client", keysClient);
  const daemonChan = new EncryptedChannel("daemon", keysDaemon);

  const f1 = clientChan.encryptJson({ type: "ping", ts: 100 });
  const f2 = clientChan.encryptJson({ type: "ping", ts: 200 });
  assert.equal(f1.n, 1);
  assert.equal(f2.n, 2);

  // Failed encryptJson (non-serializable BigInt) must NOT advance sendCounter
  assert.throws(() => clientChan.encryptJson({ bad: 1n }));
  const f3 = clientChan.encryptJson({ type: "ping", ts: 300 });
  assert.equal(f3.n, 3);

  // Out-of-order rejected
  assert.throws(() => daemonChan.decryptJson(f2), /counter mismatch/);

  // In-order accepted
  assert.deepEqual(daemonChan.decryptJson(f1), { type: "ping", ts: 100 });
  // Replay rejected
  assert.throws(() => daemonChan.decryptJson(f1), /counter mismatch/);
  assert.deepEqual(daemonChan.decryptJson(f2), { type: "ping", ts: 200 });
  assert.deepEqual(daemonChan.decryptJson(f3), { type: "ping", ts: 300 });

  // Reverse direction (daemon -> client)
  const d1 = daemonChan.encryptJson({ type: "pong", ts: 100, serverTs: 101 });
  assert.deepEqual(clientChan.decryptJson(d1), { type: "pong", ts: 100, serverTs: 101 });

  // Ciphertext tamper rejected
  const d2 = daemonChan.encryptJson({ hello: "world" });
  const rawCt = Buffer.from(d2.ct, "base64");
  rawCt[0] = rawCt[0]! ^ 0xff;
  assert.throws(() => clientChan.decryptJson({ ...d2, ct: rawCt.toString("base64") }));
});

test("Canonical base64/base64url and raw pairingToken rejection", () => {
  const bytes = randomBytes(32);
  const canonical = toBase64Url(bytes);
  assert.deepEqual(fromBase64Url(canonical, 32), bytes);

  // Flip an unused trailing bit in the final base64url char -> must reject non-canonical encoding
  const lastChar = canonical[canonical.length - 1]!;
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
  const idx = alphabet.indexOf(lastChar);
  const mutated = canonical.slice(0, -1) + alphabet[idx ^ 1]!;
  assert.throws(() => fromBase64Url(mutated, 32), /Non-canonical/);

  // Unpadded base64 must be rejected (Dart parity)
  assert.throws(() => fromBase64("YWJjZA"), /Invalid base64/);

  // Raw pairingToken in client_hello must be rejected
  assert.throws(
    () =>
      parseClientHello({
        type: "client_hello",
        v: 1,
        clientId: "c1",
        clientIdentityPub: canonical,
        clientEphPub: canonical,
        clientNonce: canonical,
        pairingToken: canonical,
      }),
    /pairingTokenId/,
  );
});

test("X25519 rejects low-order public keys", () => {
  const eph = generateEphemeralKeyPair();
  const zeros = new Uint8Array(32);
  const one = new Uint8Array(32);
  one[0] = 1;
  assert.throws(() => computeSharedSecret(eph.privateKey, zeros), /low-order/i);
  assert.throws(() => computeSharedSecret(eph.privateKey, one), /low-order/i);
});

test("Deterministic cross-language E2EE golden test vector", () => {
  const vectorPath = path.resolve(import.meta.dirname, "../../test-vectors/e2ee-v1.json");
  const vector = JSON.parse(fs.readFileSync(vectorPath, "utf8")) as {
    v: number;
    clientId: string;
    clientLabel: string;
    clientIdentitySeedHex: string;
    daemonIdentitySeedHex: string;
    clientEphPrivHex: string;
    daemonEphPrivHex: string;
    clientNonceHex: string;
    daemonNonceHex: string;
    pairingTokenHex: string;
    plaintext: string;
    counter: number;
    expected: {
      clientIdentityPubHex: string;
      daemonIdentityPubHex: string;
      clientEphPubHex: string;
      daemonEphPubHex: string;
      transcriptHashHex: string;
      pairingTokenIdHex: string;
      pairingProofHex: string;
      serverSigHex: string;
      clientSigHex: string;
      sharedSecretHex: string;
      c2dKeyHex: string;
      d2cKeyHex: string;
      c2dNoncePrefixHex: string;
      d2cNoncePrefixHex: string;
      c2dCiphertextBase64: string;
    };
  };

  const cId = ed25519KeyPairFromSeed(Buffer.from(vector.clientIdentitySeedHex, "hex"));
  const dId = ed25519KeyPairFromSeed(Buffer.from(vector.daemonIdentitySeedHex, "hex"));
  const cEph = x25519KeyPairFromPrivate(Buffer.from(vector.clientEphPrivHex, "hex"));
  const dEph = x25519KeyPairFromPrivate(Buffer.from(vector.daemonEphPrivHex, "hex"));
  const cNonce = Buffer.from(vector.clientNonceHex, "hex");
  const dNonce = Buffer.from(vector.daemonNonceHex, "hex");
  const pairTok = Buffer.from(vector.pairingTokenHex, "hex");

  assert.equal(Buffer.from(cId.publicKey).toString("hex"), vector.expected.clientIdentityPubHex);
  assert.equal(Buffer.from(dId.publicKey).toString("hex"), vector.expected.daemonIdentityPubHex);
  assert.equal(Buffer.from(cEph.publicKey).toString("hex"), vector.expected.clientEphPubHex);
  assert.equal(Buffer.from(dEph.publicKey).toString("hex"), vector.expected.daemonEphPubHex);

  const transcript = computeHandshakeTranscript({
    clientIdentityPub: cId.publicKey,
    daemonIdentityPub: dId.publicKey,
    clientEphPub: cEph.publicKey,
    daemonEphPub: dEph.publicKey,
    clientNonce: cNonce,
    daemonNonce: dNonce,
    clientId: vector.clientId,
    clientLabel: vector.clientLabel,
  });
  assert.equal(Buffer.from(transcript).toString("hex"), vector.expected.transcriptHashHex);
  assert.equal(Buffer.from(computePairingTokenId(pairTok)).toString("hex"), vector.expected.pairingTokenIdHex);
  assert.equal(Buffer.from(computePairingProof(pairTok, transcript)).toString("hex"), vector.expected.pairingProofHex);

  const sSig = signHandshake("server", transcript, dId.privateKey);
  const cSig = signHandshake("client", transcript, cId.privateKey);
  assert.equal(Buffer.from(sSig).toString("hex"), vector.expected.serverSigHex);
  assert.equal(Buffer.from(cSig).toString("hex"), vector.expected.clientSigHex);

  const ss = computeSharedSecret(cEph.privateKey, dEph.publicKey);
  assert.equal(Buffer.from(ss).toString("hex"), vector.expected.sharedSecretHex);

  const keys = deriveTransportKeys(ss, transcript);
  assert.equal(Buffer.from(keys.c2dKey).toString("hex"), vector.expected.c2dKeyHex);
  assert.equal(Buffer.from(keys.d2cKey).toString("hex"), vector.expected.d2cKeyHex);
  assert.equal(Buffer.from(keys.c2dNoncePrefix).toString("hex"), vector.expected.c2dNoncePrefixHex);
  assert.equal(Buffer.from(keys.d2cNoncePrefix).toString("hex"), vector.expected.d2cNoncePrefixHex);

  const enc = encryptRecord(keys.c2dKey, keys.c2dNoncePrefix, "c2d", vector.counter, vector.plaintext);
  assert.equal(enc.ct, vector.expected.c2dCiphertextBase64);
  assert.equal(decryptRecord(keys.c2dKey, keys.c2dNoncePrefix, "c2d", vector.counter, enc), vector.plaintext);
});

test("Pairing URI build and parse validation (including optional relayUrl)", () => {
  const dpk = toBase64Url(randomBytes(32));
  const tok = toBase64Url(randomBytes(32));
  const uri = buildPairingUri({
    v: PROTOCOL_VERSION,
    url: "ws://192.168.1.50:8765/ws",
    daemonIdentityPub: dpk,
    pairingToken: tok,
    daemonName: "Workstation",
  });
  const parsed = parsePairingUri(uri);
  assert.equal(parsed.url, "ws://192.168.1.50:8765/ws");
  assert.equal(parsed.daemonIdentityPub, dpk);
  assert.equal(parsed.pairingToken, tok);
  assert.equal(parsed.daemonName, "Workstation");
  assert.equal(parsed.relayUrl, undefined);
  assert.equal(fromBase64Url(parsed.daemonIdentityPub).length, 32);

  // Round-trip with optional relayUrl
  const relayUrl = `wss://relay.example.com/c/${toBase64Url(randomBytes(32))}`;
  const withRelayUri = buildPairingUri({
    v: PROTOCOL_VERSION,
    url: "ws://192.168.1.50:8765/ws",
    daemonIdentityPub: dpk,
    pairingToken: tok,
    daemonName: "Workstation",
    relayUrl,
  });
  const parsedWithRelay = parsePairingUri(withRelayUri);
  assert.equal(parsedWithRelay.relayUrl, relayUrl);

  assert.throws(() => parsePairingUri("https://example.com/pair"));
  assert.throws(() => parsePairingUri(`kiteon://pair?v=1&url=http://1.2.3.4&dpk=${dpk}&tok=${tok}`));
  assert.throws(() => parsePairingUri(`kiteon://pair?v=1&url=ws://1.2.3.4:0/ws&dpk=${dpk}&tok=${tok}`));
  assert.throws(() => parsePairingUri(`kiteon://pair?v=1&url=ws://1.2.3.4&dpk=short&tok=${tok}`));
  assert.throws(() =>
    parsePairingUri(`kiteon://pair?v=1&url=ws://1.2.3.4/ws&dpk=${dpk}&tok=${tok}&relay=https://bad.example.com`),
  );
  assert.throws(() =>
    parsePairingUri(`kiteon://pair?v=1&url=ws://1.2.3.4/ws&dpk=${dpk}&tok=${tok}&relay=wss://user:pass@relay.example.com/c/x`),
  );
  assert.throws(() =>
    parsePairingUri(`kiteon://pair?v=1&url=ws://1.2.3.4/ws&dpk=${dpk}&tok=${tok}&relay=wss://a.example/c/1&relay=wss://b.example/c/2`),
  );
  assert.throws(() => assertStrictWebSocketUrl("ws://127.0.0.1:0/ws", "url"));
  // P3-9 parity regressions: trailing '#', empty ':', and bare '@' authority rejected identically to Dart
  assert.throws(() => assertStrictWebSocketUrl("ws://127.0.0.1:8765/ws#", "url"));
  assert.throws(() => assertStrictWebSocketUrl("ws://127.0.0.1:/ws", "url"));
  assert.throws(() => assertStrictWebSocketUrl("ws://@[::1]/ws", "url"));
});

test("Relay channelId derivation, Ed25519 daemon slot auth, and endpoint builder", () => {
  const daemonA = ed25519KeyPairFromSeed(
    Buffer.from("2122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f40", "hex"),
  );
  const daemonB = generateIdentityKeyPair();
  const channelId = computeRelayChannelId(daemonA.publicKey);
  assert.equal(channelId, "BDCywFe-5q2Ck5FjjTYW3-NHNGtfd-aVWmQxf381KHU");
  assert.equal(channelId.length, 43);
  assert.equal(isValidRelayChannelId(channelId), true);
  assert.equal(isValidRelayChannelId("too_short"), false);
  // Flip non-canonical trailing unused bit in 43-char base64url -> rejected
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
  const lastIdx = alphabet.indexOf(channelId[channelId.length - 1]!);
  const nonCanonicalChannelId = channelId.slice(0, -1) + alphabet[lastIdx ^ 1]!;
  assert.equal(isValidRelayChannelId(nonCanonicalChannelId), false);

  const challenge = randomBytes(32);
  const sig = signRelayDaemonAuth(channelId, challenge, daemonA.privateKey);
  assert.equal(verifyRelayDaemonAuth(channelId, challenge, sig, daemonA.publicKey), true);

  // Wrong key / wrong channel / tampered challenge / tampered sig all fail
  assert.equal(verifyRelayDaemonAuth(channelId, challenge, sig, daemonB.publicKey), false);
  assert.equal(verifyRelayDaemonAuth(computeRelayChannelId(daemonB.publicKey), challenge, sig, daemonA.publicKey), false);
  const badChallenge = new Uint8Array(challenge);
  badChallenge[0] = badChallenge[0]! ^ 0x01;
  assert.equal(verifyRelayDaemonAuth(channelId, badChallenge, sig, daemonA.publicKey), false);
  const badSig = new Uint8Array(sig);
  badSig[0] = badSig[0]! ^ 0x80;
  assert.equal(verifyRelayDaemonAuth(channelId, challenge, badSig, daemonA.publicKey), false);

  // Endpoint builder
  const endpoints1 = buildRelayEndpoints("wss://relay.example.com", channelId);
  assert.equal(endpoints1.daemonUrl, `wss://relay.example.com/d/${channelId}`);
  assert.equal(endpoints1.clientUrl, `wss://relay.example.com/c/${channelId}`);
  const endpoints2 = buildRelayEndpoints("wss://relay.example.com/subpath/", channelId);
  assert.equal(endpoints2.daemonUrl, `wss://relay.example.com/subpath/d/${channelId}`);
  assert.equal(endpoints2.clientUrl, `wss://relay.example.com/subpath/c/${channelId}`);
  assert.throws(() => buildRelayEndpoints("wss://relay.example.com/?token=leak", channelId));
  assert.throws(() => buildRelayEndpoints("https://relay.example.com", channelId));
  assert.throws(() => buildRelayEndpoints("ws://127.0.0.1:0", channelId));
});

test("Windows path normalizer handles Gate 0 quirks, UNC, file://host, bare drives, and literal %XX filenames", () => {
  assert.equal(normalizeAgentPath("C:\\workspace\\proj\\file.txt"), "C:/workspace/proj/file.txt");
  assert.equal(normalizeAgentPath("/C:/workspace/proj/file.txt"), "C:/workspace/proj/file.txt");
  assert.equal(normalizeAgentPath("//C:/workspace/proj/file.txt"), "C:/workspace/proj/file.txt");
  assert.equal(normalizeAgentPath("\\C:\\workspace\\proj\\file.txt"), "C:/workspace/proj/file.txt");
  assert.equal(normalizeAgentPath("\\\\?\\C:\\workspace\\proj\\file.txt"), "C:/workspace/proj/file.txt");
  assert.equal(normalizeAgentPath("/c%3A/workspace/proj/"), "C:/workspace/proj");
  assert.equal(normalizeAgentPath("file:///d:/repo/src/a.ts"), "D:/repo/src/a.ts");
  assert.equal(normalizeAgentPath("file://localhost/d:/repo/src/a.ts"), "D:/repo/src/a.ts");
  assert.equal(normalizeAgentPath("file://fileserver/share/a.ts"), "//fileserver/share/a.ts");
  assert.equal(normalizeAgentPath("\\\\fileserver\\share\\dir\\a.ts"), "//fileserver/share/dir/a.ts");
  assert.equal(normalizeAgentPath("\\\\?\\UNC\\fileserver\\share\\a.ts"), "//fileserver/share/a.ts");
  assert.equal(normalizeAgentPath("C:"), "C:/");
  assert.equal(normalizeAgentPath("/c:"), "C:/");
  assert.equal(normalizeAgentPath("/opt/projects/app/"), "/opt/projects/app");
  // Literal %20 or raw % in regular filesystem paths must NOT be mutated (even alongside leading /c%3A/)
  assert.equal(normalizeAgentPath("C:\\workspace\\100%20real.txt"), "C:/workspace/100%20real.txt");
  assert.equal(normalizeAgentPath("/c%3A/100%real/a.ts"), "C:/100%real/a.ts");
  assert.equal(normalizeAgentPath("/c%3a/100%20real/a.ts"), "C:/100%20real/a.ts");

  assert.equal(isPathInsideWorkspace("C:\\workspace\\proj", "/c%3A/workspace/proj/src/a.ts"), true);
  assert.equal(isPathInsideWorkspace("C:", "C:/foo/bar.txt"), true);
  assert.equal(isPathInsideWorkspace("C:/workspace", "C:workspace/a.txt"), false); // drive-relative rejected
  assert.equal(isPathInsideWorkspace("/share", "file://attacker/share/a.ts"), false); // remote host rejected
  assert.equal(isPathInsideWorkspace("C:\\workspace\\proj", "C:\\workspace\\proj-other\\a.ts"), false);
  assert.equal(isPathInsideWorkspace("C:\\workspace\\proj", "C:\\workspace\\proj\\..\\secret.txt"), false);
  assert.equal(toHostOsPath("/c%3A/workspace/proj", "win32"), "C:\\workspace\\proj");
  assert.equal(toHostOsPath("\\\\fileserver\\share\\a.ts", "win32"), "\\\\fileserver\\share\\a.ts");
  assert.equal(toHostOsPath("/opt/repo/a.ts", "linux"), "/opt/repo/a.ts");
});

test("ClientMessage strict runtime validation", () => {
  assert.deepEqual(
    parseClientMessage({ type: "subscribe_thread", reqId: "r1", threadId: "t1", afterSeq: 0 }),
    { type: "subscribe_thread", reqId: "r1", threadId: "t1", afterSeq: 0 },
  );
  assert.throws(() => parseClientMessage({ type: "subscribe_thread", reqId: "r1", threadId: "t1", afterSeq: -1 }));
  assert.deepEqual(
    parseClientMessage({
      type: "get_thread_history",
      reqId: "history_1",
      threadId: "t1",
      cursor: "18",
      syncEpoch: "acp:daemon:1",
    }),
    {
      type: "get_thread_history",
      reqId: "history_1",
      threadId: "t1",
      cursor: "18",
      syncEpoch: "acp:daemon:1",
    },
  );
  assert.throws(() =>
    parseClientMessage({ type: "get_thread_history", reqId: "history_2", threadId: "t1", cursor: "" }),
  );
  assert.throws(() =>
    parseClientMessage({ type: "reply_permission", reqId: "r2", threadId: "t1", requestId: "p1", outcome: "selected" }),
  );
  // Cross-phase audit: ping rejects non-finite ts; create_thread rejects blank/control-char cwd
  assert.throws(() => parseClientMessage({ type: "ping", ts: Number.NaN }));
  assert.throws(() => parseClientMessage({ type: "ping", ts: Number.POSITIVE_INFINITY }));
  assert.throws(() => parseClientMessage({ type: "create_thread", reqId: "r3", cwd: "   " }));
  assert.throws(() => parseClientMessage({ type: "create_thread", reqId: "r4", cwd: "/tmp/\x00evil" }));

  // Phase 3 Batch 2: list_engines & switch_engine validation
  assert.deepEqual(parseClientMessage({ type: "list_engines", reqId: "r5" }), {
    type: "list_engines",
    reqId: "r5",
  });
  assert.deepEqual(
    parseClientMessage({
      type: "switch_engine",
      reqId: "r6",
      threadId: "t1",
      engineId: "zcode",
      includeHandoffContext: true,
      handoffNote: "Continue implementing tests",
    }),
    {
      type: "switch_engine",
      reqId: "r6",
      threadId: "t1",
      engineId: "zcode",
      includeHandoffContext: true,
      handoffNote: "Continue implementing tests",
    },
  );
  assert.throws(() => parseClientMessage({ type: "switch_engine", reqId: "r7", threadId: "t1", engineId: "  " }));
  assert.throws(() =>
    parseClientMessage({
      type: "switch_engine",
      reqId: "r8",
      threadId: "t1",
      engineId: "zcode",
      includeHandoffContext: "yes",
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "switch_engine",
      reqId: "r9",
      threadId: "t1",
      engineId: "zcode",
      handoffNote: "x".repeat(2001),
    }),
  );
  // P1-1 regression: control characters in handoffNote are rejected while newlines/tabs remain allowed
  assert.throws(() =>
    parseClientMessage({
      type: "switch_engine",
      reqId: "r10",
      threadId: "t1",
      engineId: "zcode",
      handoffNote: "ok\x00injected",
    }),
  );
  assert.equal(
    parseClientMessage({
      type: "switch_engine",
      reqId: "r11",
      threadId: "t1",
      engineId: "zcode",
      handoffNote: "line 1\n\tline 2",
    }).type,
    "switch_engine",
  );

  // Round 1 audit: create_thread.title length/control-char parity & pairing URI length/daemonName bounds
  assert.throws(() =>
    parseClientMessage({ type: "create_thread", reqId: "r12", cwd: "/tmp/app", title: "a".repeat(161) }),
  );
  assert.throws(() =>
    parseClientMessage({ type: "create_thread", reqId: "r13", cwd: "/tmp/app", title: "bad\x00title" }),
  );
  const createdMsg = parseClientMessage({ type: "create_thread", reqId: "r14", cwd: "/tmp/app", title: "  Clean Title  " });
  assert.equal(createdMsg.type, "create_thread");
  if (createdMsg.type === "create_thread") {
    assert.equal(createdMsg.title, "Clean Title");
  }
  const dpk = toBase64Url(randomBytes(32));
  const tok = toBase64Url(randomBytes(32));
  assert.throws(() =>
    parsePairingUri(`kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=${dpk}&tok=${tok}&name=${"x".repeat(4200)}`),
  );
  const sanitizedUri = parsePairingUri(
    `kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=${dpk}&tok=${tok}&name=${encodeURIComponent("Host\n\x07" + "A".repeat(120))}`,
  );
  assert.ok(sanitizedUri.daemonName && sanitizedUri.daemonName.length <= 80);
  assert.equal(/[\x00-\x1f\x7f]/.test(sanitizedUri.daemonName!), false);

  // Engine model selection & probe_engine validation
  assert.deepEqual(parseClientMessage({ type: "probe_engine", reqId: "r15", engineId: " zcode ", force: true }), {
    type: "probe_engine",
    reqId: "r15",
    engineId: "zcode",
    force: true,
  });
  assert.throws(() => parseClientMessage({ type: "probe_engine", reqId: "r16", engineId: "bad\x00eng" }));
  assert.throws(() => parseClientMessage({ type: "probe_engine", reqId: "r17", force: "yes" }));
  const createWithModel = parseClientMessage({
    type: "create_thread",
    reqId: "r18",
    cwd: "/tmp/app",
    engineId: "zcode",
    modelId: " bigmodel/glm-5.4 ",
  });
  assert.equal(createWithModel.type === "create_thread" && createWithModel.modelId, "bigmodel/glm-5.4");
  assert.throws(() =>
    parseClientMessage({ type: "create_thread", reqId: "r19", cwd: "/tmp/app", modelId: "m\x00bad" }),
  );
  const switchWithModel = parseClientMessage({
    type: "switch_engine",
    reqId: "r20",
    threadId: "t1",
    engineId: "zcode",
    modelId: " moonshot-kimi/kimi-k3 ",
  });
  assert.equal(switchWithModel.type === "switch_engine" && switchWithModel.modelId, "moonshot-kimi/kimi-k3");
  assert.throws(() =>
    parseClientMessage({
      type: "switch_engine",
      reqId: "r21",
      threadId: "t1",
      engineId: "zcode",
      modelId: "x".repeat(257),
    }),
  );

  // Usage quick-view RPC validation
  assert.deepEqual(parseClientMessage({ type: "get_usage", reqId: "r22" }), {
    type: "get_usage",
    reqId: "r22",
  });
  assert.deepEqual(parseClientMessage({ type: "get_usage", reqId: "r23", forceRefresh: true }), {
    type: "get_usage",
    reqId: "r23",
    forceRefresh: true,
  });
  assert.throws(() => parseClientMessage({ type: "get_usage", reqId: "   " }));
  assert.throws(() => parseClientMessage({ type: "get_usage", reqId: " r22 " }));
  assert.throws(() => parseClientMessage({ type: "get_usage", reqId: "r\x00bad" }));
  assert.throws(() => parseClientMessage({ type: "get_usage", reqId: "r24", forceRefresh: "yes" }));

  // Interactive question/plan reply_permission validation (answers, updatedInput, message, prototype safety)
  const replyWithAnswers = parseClientMessage({
    type: "reply_permission",
    reqId: "r25",
    threadId: "t1",
    requestId: "p1",
    outcome: "selected",
    answers: { "Pick a color": "Blue", "Features": ["Auth", "Logs"] },
    message: "Confirmed from mobile",
  });
  assert.deepEqual(replyWithAnswers, {
    type: "reply_permission",
    reqId: "r25",
    threadId: "t1",
    requestId: "p1",
    outcome: "selected",
    answers: { "Pick a color": "Blue", Features: ["Auth", "Logs"] },
    message: "Confirmed from mobile",
  });

  const replyWithUpdatedInput = parseClientMessage({
    type: "reply_permission",
    reqId: "r26",
    threadId: "t1",
    requestId: "p2",
    outcome: "selected",
    updatedInput: JSON.parse('{"answers":{"q1":"yes"},"__proto__":{"polluted":true}}'),
  });
  assert.equal(replyWithUpdatedInput.type, "reply_permission");
  if (replyWithUpdatedInput.type === "reply_permission") {
    assert.deepEqual(replyWithUpdatedInput.updatedInput, { answers: { q1: "yes" } });
    assert.equal(Object.prototype.hasOwnProperty.call(replyWithUpdatedInput.updatedInput, "__proto__"), false);
  }

  // Prototype-polluting keys in answers are rejected; empty selected reply is rejected
  assert.throws(() =>
    parseClientMessage({
      type: "reply_permission",
      reqId: "r27",
      threadId: "t1",
      requestId: "p3",
      outcome: "selected",
      answers: JSON.parse('{"__proto__":"evil"}'),
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "reply_permission",
      reqId: "r28",
      threadId: "t1",
      requestId: "p4",
      outcome: "selected",
      answers: {},
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "reply_permission",
      reqId: "r29",
      threadId: "t1",
      requestId: "p5",
      outcome: "cancelled",
      message: "x".repeat(4097),
    }),
  );

  // Adversarial review regressions (P1-3, P2-11): >512 char question keys allowed up to 2048;
  // blank answer strings / empty arrays and null bytes in updatedInput rejected.
  const longKey = "Q".repeat(800);
  const longKeyMsg = parseClientMessage({
    type: "reply_permission",
    reqId: "r30",
    threadId: "t1",
    requestId: "p6",
    outcome: "selected",
    answers: { [longKey]: "Yes" },
  });
  assert.equal(longKeyMsg.type, "reply_permission");
  assert.throws(() =>
    parseClientMessage({
      type: "reply_permission",
      reqId: "r31",
      threadId: "t1",
      requestId: "p7",
      outcome: "selected",
      answers: { q1: "   " },
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "reply_permission",
      reqId: "r32",
      threadId: "t1",
      requestId: "p8",
      outcome: "selected",
      answers: { q1: [] },
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "reply_permission",
      reqId: "r33",
      threadId: "t1",
      requestId: "p9",
      outcome: "selected",
      updatedInput: { bad: "evil\x00byte" },
    }),
  );

  // ADR 0006: optional workspace hierarchy & management messages
  const createInWs = parseClientMessage({
    type: "create_thread",
    reqId: "r34",
    cwd: "/workspace/kiteon",
    workspaceId: " ws_123 ",
  });
  assert.equal(createInWs.type === "create_thread" && createInWs.workspaceId, "ws_123");
  assert.throws(() =>
    parseClientMessage({ type: "create_thread", reqId: "r35", cwd: "/workspace/kiteon", workspaceId: "   " }),
  );
  assert.throws(() =>
    parseClientMessage({ type: "create_thread", reqId: "r36", cwd: "/workspace/kiteon", workspaceId: "ws\x00bad" }),
  );

  assert.deepEqual(parseClientMessage({ type: "list_workspaces", reqId: "r37" }), {
    type: "list_workspaces",
    reqId: "r37",
  });
  assert.throws(() => parseClientMessage({ type: "list_workspaces", reqId: " r37 " }));

  assert.deepEqual(
    parseClientMessage({
      type: "create_workspace",
      reqId: "r38",
      kind: "directory",
      path: " /workspace/app ",
      projectId: " proj_1 ",
      title: " Main Checkout ",
    }),
    {
      type: "create_workspace",
      reqId: "r38",
      kind: "directory",
      path: "/workspace/app",
      projectId: "proj_1",
      title: "Main Checkout",
    },
  );
  assert.deepEqual(
    parseClientMessage({
      type: "create_workspace",
      reqId: "r39",
      kind: "worktree",
      projectId: "proj_1",
      mode: "branch-off",
      branchName: "feat/workspace-tabs",
      baseBranch: "origin/main",
      title: "Workspace Tabs",
    }),
    {
      type: "create_workspace",
      reqId: "r39",
      kind: "worktree",
      projectId: "proj_1",
      mode: "branch-off",
      branchName: "feat/workspace-tabs",
      baseBranch: "origin/main",
      title: "Workspace Tabs",
    },
  );
  // Missing both path and projectId rejected
  assert.throws(() => parseClientMessage({ type: "create_workspace", reqId: "r40", kind: "directory" }));
  // Invalid kind rejected
  assert.throws(() =>
    parseClientMessage({ type: "create_workspace", reqId: "r41", kind: "container", path: "/tmp/a" }),
  );
  // Worktree checkout requires branchName
  assert.throws(() =>
    parseClientMessage({
      type: "create_workspace",
      reqId: "r42",
      kind: "worktree",
      projectId: "proj_1",
      mode: "checkout",
    }),
  );
  // Git flag injection / invalid ref syntax rejected
  assert.throws(() =>
    parseClientMessage({
      type: "create_workspace",
      reqId: "r43",
      kind: "worktree",
      projectId: "proj_1",
      branchName: "--upload-pack=evil",
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "create_workspace",
      reqId: "r44",
      kind: "worktree",
      projectId: "proj_1",
      branchName: "feat/a..b",
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "create_workspace",
      reqId: "r45",
      kind: "worktree",
      projectId: "proj_1",
      baseBranch: "main branch",
    }),
  );
  // Batch 1 review P3-1 regressions: bare '@', dot-prefixed segments, intermediate .lock segments rejected
  assert.throws(() =>
    parseClientMessage({
      type: "create_workspace",
      reqId: "r45a",
      kind: "worktree",
      projectId: "proj_1",
      branchName: "@",
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "create_workspace",
      reqId: "r45b",
      kind: "worktree",
      projectId: "proj_1",
      branchName: "feat/.hidden",
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "create_workspace",
      reqId: "r45c",
      kind: "worktree",
      projectId: "proj_1",
      branchName: "foo.lock/bar",
    }),
  );

  assert.deepEqual(
    parseClientMessage({
      type: "rename_workspace",
      reqId: "r46",
      workspaceId: " ws_1 ",
      title: " Feature Worktree ",
    }),
    {
      type: "rename_workspace",
      reqId: "r46",
      workspaceId: "ws_1",
      title: "Feature Worktree",
    },
  );
  assert.throws(() =>
    parseClientMessage({ type: "rename_workspace", reqId: "r47", workspaceId: "ws_1", title: "   " }),
  );
  assert.throws(() =>
    parseClientMessage({ type: "rename_workspace", reqId: "r48", workspaceId: "ws_1", title: "x".repeat(161) }),
  );

  assert.deepEqual(parseClientMessage({ type: "archive_workspace", reqId: "r49", workspaceId: " ws_1 " }), {
    type: "archive_workspace",
    reqId: "r49",
    workspaceId: "ws_1",
  });
  assert.throws(() => parseClientMessage({ type: "archive_workspace", reqId: "r50", workspaceId: "  " }));

  // Incremental syncEpoch validation on subscribe_thread
  assert.deepEqual(
    parseClientMessage({
      type: "subscribe_thread",
      reqId: "r51",
      threadId: "t1",
      afterSeq: 42,
      syncEpoch: " paseo:abc123:7 ",
    }),
    {
      type: "subscribe_thread",
      reqId: "r51",
      threadId: "t1",
      afterSeq: 42,
      syncEpoch: "paseo:abc123:7",
    },
  );
  assert.throws(() =>
    parseClientMessage({ type: "subscribe_thread", reqId: "r52", threadId: "t1", afterSeq: 1, syncEpoch: "   " }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "subscribe_thread",
      reqId: "r53",
      threadId: "t1",
      afterSeq: 1,
      syncEpoch: "bad\x00epoch",
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "subscribe_thread",
      reqId: "r54",
      threadId: "t1",
      afterSeq: 1,
      syncEpoch: "x".repeat(257),
    }),
  );
  assert.throws(() =>
    parseClientMessage({
      type: "subscribe_thread",
      reqId: "r55",
      threadId: "t1",
      afterSeq: 1,
      syncEpoch: 12345,
    }),
  );
});

test("compactDiffTexts trims large identical prefix/suffix while preserving deep edits and UTF-16 safety", () => {
  // Small diff passes through unmodified
  const small = compactDiffTexts("a\nb\nc", "a\nB\nc");
  assert.deepEqual(small, { oldText: "a\nb\nc", newText: "a\nB\nc" });

  // Large 1200-line (~60 KiB) file edited at line 950 (past 32 KiB) preserves exact edit + context
  const baseLines = Array.from({ length: 1200 }, (_, i) => `const line_${String(i).padStart(4, "0")} = "${"x".repeat(40)}";`);
  const oldBig = baseLines.join("\n");
  const modifiedLines = [...baseLines];
  modifiedLines[950] = 'const line_0950 = "UPDATED_VALUE_AT_LINE_950";';
  const newBig = modifiedLines.join("\n");
  assert.ok(oldBig.length > 60_000);

  const compacted = compactDiffTexts(oldBig, newBig, { contextLines: 5 });
  assert.ok(compacted.oldText !== undefined);
  assert.ok(compacted.oldText!.length < 1_500, `Expected < 1500 chars, got ${compacted.oldText!.length}`);
  assert.ok(compacted.newText.length < 1_500, `Expected < 1500 chars, got ${compacted.newText.length}`);
  assert.ok(compacted.oldText!.includes("line_0945"));
  assert.ok(compacted.oldText!.includes("line_0950"));
  assert.ok(compacted.oldText!.includes("line_0955"));
  assert.ok(!compacted.oldText!.includes("line_0001"));
  assert.ok(!compacted.oldText!.includes("line_1199"));
  assert.ok(compacted.newText.includes("UPDATED_VALUE_AT_LINE_950"));

  // CRLF vs LF on huge unchanged file compacts to empty diff
  const crlfBig = baseLines.join("\r\n");
  assert.deepEqual(compactDiffTexts(crlfBig, oldBig), { oldText: "", newText: "" });

  // Undefined oldText (new file write) is bounded without splitting surrogate pairs
  const emojiChunk = "😀".repeat(200); // 400 UTF-16 code units
  const writeRes = compactDiffTexts(undefined, emojiChunk, { maxChars: 99 }); // 99 lands mid-surrogate pair!
  assert.equal(writeRes.oldText, undefined);
  assert.ok(writeRes.newText.includes("... [truncated]"));
  const prefixBeforeMarker = writeRes.newText.split("\n... [truncated]")[0]!;
  // No dangling high surrogate at boundary
  const lastCode = prefixBeforeMarker.charCodeAt(prefixBeforeMarker.length - 1);
  assert.equal(lastCode >= 0xd800 && lastCode <= 0xdbff, false);

  // Deleted file (non-empty -> empty) keeps bounded oldText and empty newText
  const delRes = compactDiffTexts("line\n".repeat(1000), "");
  assert.equal(delRes.newText, "");
  assert.ok(delRes.oldText && delRes.oldText.length > 0);

  // Upstream byte-truncated snapshots (e.g. `…[truncated 79.8 KB]` shifted by inserted lines)
  // align the shifted identical tail and drop both unchanged suffix & fake cutoff delta!
  const upstreamLines = Array.from({ length: 600 }, (_, i) => `  const entry_${String(i).padStart(3, "0")} = ${i};`);
  const upstreamOld = [...upstreamLines.slice(0, 500), "  partial_old…[truncated 79.8 KB]"].join("\n");
  const upstreamNew = [
    ...upstreamLines.slice(0, 77),
    "  const insertedA = 1;",
    "  const insertedB = 2;",
    "  const insertedC = 3;",
    ...upstreamLines.slice(77, 497),
    "  partial_new…[truncated 79.9 KB]",
  ].join("\n");
  const shiftedCompact = compactDiffTexts(upstreamOld, upstreamNew, { contextLines: 5 });
  assert.ok(shiftedCompact.oldText && shiftedCompact.oldText.length < 1_000, `Got ${shiftedCompact.oldText?.length}`);
  assert.ok(shiftedCompact.newText.length < 1_000, `Got ${shiftedCompact.newText.length}`);
  assert.ok(shiftedCompact.newText.includes("const insertedA = 1;"));
  assert.ok(shiftedCompact.newText.includes("const insertedC = 3;"));
  assert.ok(!shiftedCompact.oldText!.includes("truncated 79.8 KB"));
  assert.ok(!shiftedCompact.newText.includes("truncated 79.9 KB"));
});

test("parseClientMessage validates get_capabilities and parseBackendCapabilitiesSnapshot enforces 15-item contract", () => {
  assert.deepEqual(parseClientMessage({ type: "get_capabilities", reqId: "cap_1" }), {
    type: "get_capabilities",
    reqId: "cap_1",
  });
  assert.throws(() => parseClientMessage({ type: "get_capabilities", reqId: " bad " }));
  assert.throws(() => parseClientMessage({ type: "get_capabilities", reqId: "bad\x00id" }));
  assert.throws(() => parseClientMessage({ type: "get_capabilities" }));

  const valid = {
    schemaVersion: 1,
    backendId: "paseo",
    displayName: "Paseo Desktop Bridge",
    continuityMode: "live_desktop",
    protocolSummary: "Official Apache-2.0 @getpaseo/client",
    deleteSemantics: "archive",
    verificationTier: "gate0_verified",
    capabilities: {
      compliantAccess: { level: "native" },
      sessionCrud: { level: "emulated", reason: "Maps delete to reversible archive." },
      turnStreaming: { level: "native" },
      losslessSync: { level: "emulated", reason: "Process-local seq + syncEpoch." },
      liveDesktopContinuity: { level: "native" },
      processTransparency: { level: "native" },
      structuredDiff: { level: "native" },
      permissionApproval: { level: "native" },
      runtimeControls: { level: "native" },
      imageAttachments: { level: "native" },
      historyPagination: { level: "native" },
      commandsAndContext: { level: "native" },
      workspaceHierarchy: { level: "native" },
      crossEngineHandoff: { level: "partial", reason: "Same-provider model switch only." },
      providerUsage: { level: "native" },
    },
  };
  const parsed = parseBackendCapabilitiesSnapshot(valid);
  assert.equal(parsed.backendId, "paseo");
  assert.equal(parsed.continuityMode, "live_desktop");
  assert.equal(parsed.deleteSemantics, "archive");
  assert.equal(parsed.verificationTier, "gate0_verified");
  assert.equal(parsed.capabilities.sessionCrud.level, "emulated");
  assert.equal(parsed.capabilities.crossEngineHandoff.level, "partial");

  // Omitted verificationTier remains backwards-compatible
  const { verificationTier: _vt, ...withoutTier } = valid;
  assert.equal(parseBackendCapabilitiesSnapshot(withoutTier).verificationTier, undefined);

  // Reject invalid verificationTier on snapshot and connector
  assert.throws(() => parseBackendCapabilitiesSnapshot({ ...valid, verificationTier: "magic" }));
  assert.throws(() => parseBackendCapabilitiesSnapshot({ ...valid, verificationTier: 123 }));

  // Reject wrong schemaVersion
  assert.throws(() => parseBackendCapabilitiesSnapshot({ ...valid, schemaVersion: 2 }));
  // Reject unknown continuityMode / deleteSemantics / support level
  assert.throws(() => parseBackendCapabilitiesSnapshot({ ...valid, continuityMode: "unknown" }));
  assert.throws(() => parseBackendCapabilitiesSnapshot({ ...valid, deleteSemantics: "purge" }));
  assert.throws(() =>
    parseBackendCapabilitiesSnapshot({
      ...valid,
      capabilities: { ...valid.capabilities, providerUsage: { level: "unverified" } },
    }),
  );
  // Reject missing capability key
  const { providerUsage: _omitted, ...missingOne } = valid.capabilities;
  assert.throws(() => parseBackendCapabilitiesSnapshot({ ...valid, capabilities: missingOne }));
  // Reject control chars in reason
  assert.throws(() =>
    parseBackendCapabilitiesSnapshot({
      ...valid,
      capabilities: { ...valid.capabilities, providerUsage: { level: "partial", reason: "bad\x00note" } },
    }),
  );

  // Aggregated multi-connector capabilities (ADR 0008)
  const aggregated = parseBackendCapabilitiesSnapshot({
    ...valid,
    backendId: "aggregate",
    displayName: "Multi-Backend Hub (2 connectors)",
    connectors: [
      {
        connectorId: "paseo",
        displayName: "Paseo Desktop Bridge",
        status: "online",
        continuityMode: "live_desktop",
        protocolSummary: "Official @getpaseo/client",
        deleteSemantics: "archive",
        verificationTier: "gate0_verified",
        capabilities: valid.capabilities,
      },
      {
        connectorId: "acp",
        displayName: "Native ACP Host",
        status: "offline",
        error: "Host process unavailable",
        continuityMode: "headless_local",
        protocolSummary: "Standard ACP over stdio",
        deleteSemantics: "delete",
        verificationTier: "unverified_custom",
        capabilities: valid.capabilities,
      },
    ],
  });
  assert.equal(aggregated.connectors?.length, 2);
  assert.equal(aggregated.connectors?.[0]?.status, "online");
  assert.equal(aggregated.connectors?.[0]?.verificationTier, "gate0_verified");
  assert.equal(aggregated.connectors?.[1]?.status, "offline");
  assert.equal(aggregated.connectors?.[1]?.verificationTier, "unverified_custom");
  assert.equal(aggregated.connectors?.[1]?.error, "Host process unavailable");
  assert.throws(() =>
    parseBackendCapabilitiesSnapshot({
      ...valid,
      connectors: [
        {
          connectorId: "bad-tier",
          displayName: "Bad Tier",
          status: "online",
          continuityMode: "headless_local",
          protocolSummary: "x",
          deleteSemantics: "delete",
          verificationTier: "bogus",
          capabilities: valid.capabilities,
        },
      ],
    }),
  );
  assert.throws(() =>
    parseBackendCapabilitiesSnapshot({
      ...valid,
      connectors: [
        {
          connectorId: "bad",
          displayName: "Bad",
          status: "degraded",
          continuityMode: "headless_local",
          protocolSummary: "x",
          deleteSemantics: "delete",
          capabilities: valid.capabilities,
        },
      ],
    }),
  );
});

test("Universal subagent contract detects hub-hosted ACP/native subagents, PascalCase inputs, swarm add, and folded transcripts", () => {
  // 1. Positive & negative detection across direct ACP and desktop hub shapes
  assert.equal(
    isSubagentToolCall({
      name: "Explore: Scan files",
      kind: "other",
      rawInput: { subagent_type: "Explore", description: "Scan files", prompt: "List files" },
    }),
    true,
  );
  assert.equal(
    isSubagentToolCall({
      name: "invoke_subagent",
      kind: "other",
      rawInput: { TypeName: "research", Role: "Codebase Researcher", Prompt: "Find routes" },
    }),
    true,
  );
  assert.equal(
    isSubagentToolCall({ name: "swarm", rawInput: { action: "add", name: "reviewer", brief: "Audit PR" } }),
    true,
  );
  assert.equal(isSubagentToolCall({ name: "swarm", rawInput: { action: "status" } }), false);
  assert.equal(isSubagentToolCall({ name: "TaskOutput", rawInput: { task_id: "t1" } }), false);
  assert.equal(
    isSubagentToolCall({ name: "WebFetch", rawInput: { url: "https://example.com", prompt: "Summarize" } }),
    false,
  );

  // 2. PascalCase TypeName + Role pairing keeps short badge and descriptive headline
  const agySynth = synthesizeSubagentSnapshot({
    name: "invoke_subagent",
    title: "invoke_subagent",
    status: "completed",
    rawInput: { TypeName: "research", Role: "Codebase Researcher", Prompt: "Inspect auth" },
    rawOutput: { Output: "Done inspecting auth." },
  });
  assert.equal(agySynth.subagent.agentType, "research");
  assert.equal(agySynth.subagent.description, "Codebase Researcher");
  assert.equal(agySynth.subagent.prompt, "Inspect auth");
  assert.equal(agySynth.subagent.result, "Done inspecting auth.");
  assert.equal(agySynth.title, "research: Codebase Researcher");

  // 3. Folded plain-text subagent transcript (e.g. strict ACP adapter behind desktop hub):
  //    (a) Running state -> steps + live activity, cleanOutput omitted so Result is not duplicated
  const runningFolded = synthesizeSubagentSnapshot({
    name: "Explore: Scan files",
    status: "in_progress",
    rawInput: { subagent_type: "Explore", description: "Scan files", prompt: "List files" },
    rawOutput: "[Explore: Scan files] running\n[Explore: Scan files] Bash: ls -1",
  });
  assert.equal(runningFolded.fromFoldedTranscript, true);
  assert.equal(runningFolded.cleanOutput, undefined);
  assert.equal(runningFolded.subagent.stepCount, 1);
  assert.equal(runningFolded.subagent.steps?.[0]?.title, "Bash: ls -1");
  assert.equal(runningFolded.subagent.steps?.[0]?.toolKind, "execute");
  assert.equal(runningFolded.subagent.steps?.[0]?.status, "in_progress");
  assert.equal(runningFolded.subagent.currentActivity, "Bash: ls -1");

  //    (b) Completed state with Markdown bracketed checklist inside final result -> preserved intact
  const doneTranscript = [
    "[Explore: Scan files] running",
    "[Explore: Scan files] Bash: ls -1",
    "[Explore: Scan files] Bash ok: alpha.txt",
    "[Explore: Scan files] completed (1.5s, 1 tool)",
    "Subagent final result:",
    "Found files:",
    "[x] completed audit of alpha.txt",
  ].join("\n");
  const parsedDone = parseFoldedSubagentTranscript(doneTranscript);
  assert.ok(parsedDone);
  assert.equal(parsedDone.status, "completed");
  assert.equal(parsedDone.subtitle, "1.5s · 1 tool");
  assert.equal(parsedDone.steps.length, 1);
  assert.equal(parsedDone.steps[0]?.status, "completed");
  assert.equal(parsedDone.steps[0]?.text, "alpha.txt");
  assert.equal(parsedDone.result, "Found files:\n[x] completed audit of alpha.txt");

  //    (c) Ordinary output is NOT misclassified as a folded transcript
  assert.equal(parseFoldedSubagentTranscript("Regular summary with [note] inline."), undefined);

  // 4. Standard ACP _meta.kiteon extraction
  const meta = extractKiteonToolMeta({ kiteon: { toolName: "Agent", subagent: { agentType: "Plan" } } });
  assert.equal(meta?.toolName, "Agent");
  assert.equal(meta?.subagent?.agentType, "Plan");
});

test("Edge-case cross-language E2EE golden vectors (64-bit counter, empty & UTF-8 clientLabel, c2d+d2c)", () => {
  const vectorPath = path.resolve(import.meta.dirname, "../../test-vectors/e2ee-v1-edge-cases.json");
  const bundle = JSON.parse(fs.readFileSync(vectorPath, "utf8")) as {
    vectors: Array<{
      name: string;
      v: number;
      clientId: string;
      clientLabel: string;
      clientIdentitySeedHex: string;
      daemonIdentitySeedHex: string;
      clientEphPrivHex: string;
      daemonEphPrivHex: string;
      clientNonceHex: string;
      daemonNonceHex: string;
      pairingTokenHex: string;
      plaintext: string;
      counter: number;
      expected: {
        transcriptHashHex: string;
        pairingProofHex: string;
        serverSigHex: string;
        clientSigHex: string;
        c2dKeyHex: string;
        d2cKeyHex: string;
        c2dNoncePrefixHex: string;
        d2cNoncePrefixHex: string;
        c2dCiphertextBase64: string;
        d2cCiphertextBase64: string;
      };
    }>;
  };
  assert.equal(bundle.vectors.length, 3);
  for (const vector of bundle.vectors) {
    const cId = ed25519KeyPairFromSeed(Buffer.from(vector.clientIdentitySeedHex, "hex"));
    const dId = ed25519KeyPairFromSeed(Buffer.from(vector.daemonIdentitySeedHex, "hex"));
    const cEph = x25519KeyPairFromPrivate(Buffer.from(vector.clientEphPrivHex, "hex"));
    const dEph = x25519KeyPairFromPrivate(Buffer.from(vector.daemonEphPrivHex, "hex"));
    const cNonce = Buffer.from(vector.clientNonceHex, "hex");
    const dNonce = Buffer.from(vector.daemonNonceHex, "hex");
    const pairTok = Buffer.from(vector.pairingTokenHex, "hex");

    const transcript = computeHandshakeTranscript({
      clientIdentityPub: cId.publicKey,
      daemonIdentityPub: dId.publicKey,
      clientEphPub: cEph.publicKey,
      daemonEphPub: dEph.publicKey,
      clientNonce: cNonce,
      daemonNonce: dNonce,
      clientId: vector.clientId,
      clientLabel: vector.clientLabel,
    });
    assert.equal(Buffer.from(transcript).toString("hex"), vector.expected.transcriptHashHex, vector.name);
    assert.equal(
      Buffer.from(computePairingProof(pairTok, transcript)).toString("hex"),
      vector.expected.pairingProofHex,
      vector.name,
    );
    assert.equal(
      Buffer.from(signHandshake("server", transcript, dId.privateKey)).toString("hex"),
      vector.expected.serverSigHex,
      vector.name,
    );
    assert.equal(
      Buffer.from(signHandshake("client", transcript, cId.privateKey)).toString("hex"),
      vector.expected.clientSigHex,
      vector.name,
    );

    const ss = computeSharedSecret(cEph.privateKey, dEph.publicKey);
    const keys = deriveTransportKeys(ss, transcript);
    assert.equal(Buffer.from(keys.c2dKey).toString("hex"), vector.expected.c2dKeyHex, vector.name);
    assert.equal(Buffer.from(keys.d2cKey).toString("hex"), vector.expected.d2cKeyHex, vector.name);
    assert.equal(Buffer.from(keys.c2dNoncePrefix).toString("hex"), vector.expected.c2dNoncePrefixHex, vector.name);
    assert.equal(Buffer.from(keys.d2cNoncePrefix).toString("hex"), vector.expected.d2cNoncePrefixHex, vector.name);

    const encC2d = encryptRecord(keys.c2dKey, keys.c2dNoncePrefix, "c2d", vector.counter, vector.plaintext);
    assert.equal(encC2d.ct, vector.expected.c2dCiphertextBase64, vector.name);
    assert.equal(
      decryptRecord(keys.c2dKey, keys.c2dNoncePrefix, "c2d", vector.counter, encC2d),
      vector.plaintext,
      vector.name,
    );

    const encD2c = encryptRecord(keys.d2cKey, keys.d2cNoncePrefix, "d2c", vector.counter, vector.plaintext);
    assert.equal(encD2c.ct, vector.expected.d2cCiphertextBase64, vector.name);
    assert.equal(
      decryptRecord(keys.d2cKey, keys.d2cNoncePrefix, "d2c", vector.counter, encD2c),
      vector.plaintext,
      vector.name,
    );
  }
});

test("Protocol hardening: strict pairing URI parity, dispose key zeroing, recv counter rollback on invalid JSON, and aggregate ID length", () => {
  const dpk = toBase64Url(randomBytes(32));
  const tok = toBase64Url(randomBytes(32));

  // Strict pairing URI v, path, userinfo/port/fragment, and ws:///host parity with Dart
  for (const badV of ["1.0", "1e0", "0x1", "01", "+1", " 1 "]) {
    assert.throws(
      () => parsePairingUri(`kiteon://pair?v=${encodeURIComponent(badV)}&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=${dpk}&tok=${tok}`),
      /Unsupported pairing URI version/,
      `Expected bad version ${badV} to be rejected`,
    );
  }
  assert.throws(() =>
    parsePairingUri(`kiteon://pair/extra?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=${dpk}&tok=${tok}`),
  );
  assert.throws(
    () => parsePairingUri(`kiteon://user@pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=${dpk}&tok=${tok}`),
  );
  assert.throws(
    () => parsePairingUri(`kiteon://pair:8080?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=${dpk}&tok=${tok}`),
  );
  assert.throws(
    () => parsePairingUri(`kiteon://pair?v=1&url=ws%3A%2F%2F127.0.0.1%3A8765%2Fws&dpk=${dpk}&tok=${tok}#frag`),
  );
  assert.throws(() => assertStrictWebSocketUrl("ws:///127.0.0.1:8765/ws", "url"));
  assert.throws(
    () =>
      buildPairingUri({
        v: 9 as unknown as typeof PROTOCOL_VERSION,
        url: "ws://127.0.0.1:8765/ws",
        daemonIdentityPub: dpk,
        pairingToken: tok,
      }),
    /Unsupported pairing URI version/,
  );

  // client_hello rejects control chars / whitespace-only on clientId and clientLabel
  const key = toBase64Url(randomBytes(32));
  assert.throws(() =>
    parseClientHello({
      type: "client_hello",
      v: 1,
      clientId: "   ",
      clientIdentityPub: key,
      clientEphPub: key,
      clientNonce: key,
    }),
  );
  assert.throws(() =>
    parseClientHello({
      type: "client_hello",
      v: 1,
      clientId: "cli\x00bad",
      clientIdentityPub: key,
      clientEphPub: key,
      clientNonce: key,
    }),
  );
  assert.throws(() =>
    parseClientHello({
      type: "client_hello",
      v: 1,
      clientId: "cli-ok",
      clientLabel: "Phone\nSpoof",
      clientIdentityPub: key,
      clientEphPub: key,
      clientNonce: key,
    }),
  );

  // Aggregate namespaced IDs (>128 chars up to 256 chars) are accepted
  const longThreadId = `conn1::${"a".repeat(180)}`;
  const longWsId = `conn1::${"w".repeat(180)}`;
  const longEngineId = `conn1::${"e".repeat(180)}`;
  const subMsg = parseClientMessage({
    type: "subscribe_thread",
    reqId: "req_long_1",
    threadId: longThreadId,
    afterSeq: 0,
  });
  assert.equal(subMsg.type === "subscribe_thread" && subMsg.threadId, longThreadId);
  const createMsg = parseClientMessage({
    type: "create_thread",
    reqId: "req_long_2",
    cwd: "/workspace/repo",
    workspaceId: longWsId,
    engineId: longEngineId,
  });
  assert.equal(createMsg.type === "create_thread" && createMsg.workspaceId, longWsId);
  assert.equal(createMsg.type === "create_thread" && createMsg.engineId, longEngineId);
  assert.throws(() =>
    parseClientMessage({
      type: "subscribe_thread",
      reqId: "req_too_long",
      threadId: "x".repeat(257),
      afterSeq: 0,
    }),
  );

  // TS decryptJson must NOT advance expectedRecvCounter if decrypted plaintext is invalid JSON
  const keys = {
    c2dKey: randomBytes(32),
    d2cKey: randomBytes(32),
    c2dNoncePrefix: randomBytes(4),
    d2cNoncePrefix: randomBytes(4),
  };
  const daemonChan = new EncryptedChannel("daemon", keys);
  const badJsonFrame = encryptRecord(keys.c2dKey, keys.c2dNoncePrefix, "c2d", 1, "{not-json");
  assert.throws(() => daemonChan.decryptJson(badJsonFrame));
  const goodFrame1 = encryptRecord(keys.c2dKey, keys.c2dNoncePrefix, "c2d", 1, "{\"type\":\"ping\",\"ts\":1}");
  assert.deepEqual(daemonChan.decryptJson(goodFrame1), { type: "ping", ts: 1 });

  // EncryptedChannel.dispose() wipes key material and rejects subsequent operations
  daemonChan.dispose();
  assert.equal(keys.c2dKey.every((b) => b === 0), true);
  assert.equal(keys.d2cKey.every((b) => b === 0), true);
  assert.equal(keys.c2dNoncePrefix.every((b) => b === 0), true);
  assert.equal(keys.d2cNoncePrefix.every((b) => b === 0), true);
  assert.throws(() => daemonChan.encryptJson({ type: "pong" }), /disposed/);
  assert.throws(() => daemonChan.decryptJson(goodFrame1), /disposed/);
});
