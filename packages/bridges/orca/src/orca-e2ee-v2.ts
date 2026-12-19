import crypto from "node:crypto";
import zlib from "node:zlib";
import nacl from "tweetnacl";
import {
  decodeCanonicalBase64,
  encodeCanonicalBase64,
  isExactRecord,
  isPlainObject,
  OrcaCipherSuite,
  OrcaTransportKind,
} from "./orca-types.js";

export const ORCA_E2EE_V2_DOMAIN = "orca-mobile-e2ee/v2/transcript";
export const ORCA_E2EE_PROTOCOL = "orca-mobile-e2ee";
export const ORCA_E2EE_INITIATOR = "mobile";
export const ORCA_E2EE_RESPONDER = "desktop";
export const ORCA_E2EE_SALT_LABEL = Buffer.from("orca-mobile-e2ee/v2/salt\0", "utf8");
export const ORCA_E2EE_INFO_LABEL = Buffer.from("orca-mobile-e2ee/v2/session\0", "utf8");
export const ORCA_DEVICE_PROOF_PREFIX = "orca-device-proof/v1\0";
export const ORCA_FRAME_VERSION = 2;
export const ORCA_HEADER_BYTES = 42;
export const ORCA_COMPRESSED_FRAME_MAGIC = 0x7a;
export const MAX_DECOMPRESSED_FRAME_BYTES = 8 * 1024 * 1024 + 64;
export const MAX_CONSECUTIVE_DECRYPT_FAILURES = 5;

const RELAY_HOST_ID_RE = /^[A-Za-z0-9_-]{16}$/;
const ED25519_SPKI_PREFIX = Buffer.from("302a300506032b6570032100", "hex");
const ED25519_PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");

export type OrcaPayloadKind = "text" | "binary";
export type OrcaDirection = "mobile-to-desktop" | "desktop-to-mobile";

export interface OrcaE2EEContext {
  protocol: "orca-mobile-e2ee";
  initiator: "mobile";
  responder: "desktop";
  transport: OrcaTransportKind;
  relayHostId?: string;
}

export interface OrcaE2EEHello {
  type: "e2ee_hello";
  v: 2;
  clientPublicKeyB64: string;
  clientNonceB64: string;
  capabilities: {
    framing: [2];
    payloadKinds: ["text", "binary"];
    ciphers?: OrcaCipherSuite[];
  };
  context: OrcaE2EEContext;
}

export interface OrcaE2EEReady {
  type: "e2ee_ready";
  v: 2;
  desktopPublicKeyB64: string;
  clientNonceB64: string;
  desktopNonceB64: string;
  selection: {
    framing: 2;
    payloadKinds: ["text", "binary"];
    cipher?: OrcaCipherSuite;
  };
  context: OrcaE2EEContext;
}

export interface OrcaE2EEHandshake {
  hello: OrcaE2EEHello;
  ready: OrcaE2EEReady;
}

export interface OrcaDerivedKeys {
  transcriptLength: number;
  transcriptHash: Uint8Array;
  transcriptHashB64: string;
  transcriptHashHex: string;
  mobileToDesktopKey: Uint8Array;
  desktopToMobileKey: Uint8Array;
  sessionId: Uint8Array;
  cipher: OrcaCipherSuite;
}

export interface OrcaDeviceEd25519KeyPair {
  publicKeyB64: string;
  privateKeyB64: string;
}

export function deriveOrcaEd25519PublicKeyB64(privateKeySeedB64: string): string {
  const seed = decodeCanonicalBase64(privateKeySeedB64, 32);
  if (!seed) {
    throw new Error("device Ed25519 private key seed must be canonical 32-byte base64");
  }
  const pkcs8Der = Buffer.concat([ED25519_PKCS8_PREFIX, Buffer.from(seed)]);
  const privKey = crypto.createPrivateKey({ key: pkcs8Der, format: "der", type: "pkcs8" });
  const pubKey = crypto.createPublicKey(privKey);
  const spkiDer = pubKey.export({ format: "der", type: "spki" });
  const rawPub = spkiDer.subarray(spkiDer.length - 32);
  return encodeCanonicalBase64(new Uint8Array(rawPub));
}

export function generateOrcaDeviceEd25519KeyPair(): OrcaDeviceEd25519KeyPair {
  const seed = crypto.randomBytes(32);
  const privateKeyB64 = encodeCanonicalBase64(new Uint8Array(seed));
  return {
    publicKeyB64: deriveOrcaEd25519PublicKeyB64(privateKeyB64),
    privateKeyB64,
  };
}

export function signOrcaDeviceProof(
  purpose: "register" | "auth",
  transcriptHash: Uint8Array,
  privateKeySeedB64: string,
): string {
  if (transcriptHash.byteLength !== 32) {
    throw new Error("transcriptHash must be exactly 32 raw bytes");
  }
  const seed = decodeCanonicalBase64(privateKeySeedB64, 32);
  if (!seed) {
    throw new Error("device Ed25519 private key seed must be canonical 32-byte base64");
  }
  const pkcs8Der = Buffer.concat([ED25519_PKCS8_PREFIX, Buffer.from(seed)]);
  const privKey = crypto.createPrivateKey({ key: pkcs8Der, format: "der", type: "pkcs8" });
  const message = Buffer.concat([
    Buffer.from(`${ORCA_DEVICE_PROOF_PREFIX}${purpose}\0`, "utf8"),
    Buffer.from(transcriptHash),
  ]);
  const sig = crypto.sign(null, message, privKey);
  return encodeCanonicalBase64(new Uint8Array(sig));
}

export function verifyOrcaDeviceProof(
  purpose: "register" | "auth",
  transcriptHash: Uint8Array,
  publicKeyB64: string,
  proofB64: string,
): boolean {
  if (transcriptHash.byteLength !== 32) return false;
  const rawPub = decodeCanonicalBase64(publicKeyB64, 32);
  const sig = decodeCanonicalBase64(proofB64, 64);
  if (!rawPub || !sig) return false;
  try {
    const spkiDer = Buffer.concat([ED25519_SPKI_PREFIX, Buffer.from(rawPub)]);
    const pubKey = crypto.createPublicKey({ key: spkiDer, format: "der", type: "spki" });
    const message = Buffer.concat([
      Buffer.from(`${ORCA_DEVICE_PROOF_PREFIX}${purpose}\0`, "utf8"),
      Buffer.from(transcriptHash),
    ]);
    return crypto.verify(null, message, pubKey, Buffer.from(sig));
  } catch {
    return false;
  }
}

function uint32be(value: number): Buffer {
  const buf = Buffer.allocUnsafe(4);
  buf.writeUInt32BE(value >>> 0, 0);
  return buf;
}

function uint64be(value: bigint): Buffer {
  const buf = Buffer.allocUnsafe(8);
  buf.writeBigUInt64BE(value, 0);
  return buf;
}

function tlv(name: string, value: Uint8Array | Buffer): Buffer {
  const nameBytes = Buffer.from(name, "utf8");
  return Buffer.concat([uint32be(nameBytes.length), nameBytes, uint32be(value.byteLength), value]);
}

function encodeNumberList(values: readonly number[]): Buffer {
  return Buffer.concat([uint32be(values.length), ...values.map((v) => uint32be(v))]);
}

function encodeStringList(values: readonly string[]): Buffer {
  const parts: Buffer[] = [uint32be(values.length)];
  for (const s of values) {
    const b = Buffer.from(s, "utf8");
    parts.push(uint32be(b.length), b);
  }
  return Buffer.concat(parts);
}

function isValidCipherList(value: unknown): value is OrcaCipherSuite[] {
  if (!Array.isArray(value) || value.length < 1 || value.length > 2) return false;
  const seen = new Set<string>();
  for (const entry of value) {
    if (entry !== "xsalsa20-poly1305" && entry !== "aes-256-gcm") return false;
    if (seen.has(entry)) return false;
    seen.add(entry);
  }
  return true;
}

function isValidContext(value: unknown): value is OrcaE2EEContext {
  if (!isPlainObject(value)) return false;
  const transport = value.transport;
  if (transport === "direct") {
    if (!isExactRecord(value, ["protocol", "initiator", "responder", "transport"])) {
      return false;
    }
    return (
      value.protocol === ORCA_E2EE_PROTOCOL &&
      value.initiator === ORCA_E2EE_INITIATOR &&
      value.responder === ORCA_E2EE_RESPONDER
    );
  }
  if (transport === "relay") {
    if (!isExactRecord(value, ["protocol", "initiator", "responder", "transport", "relayHostId"])) {
      return false;
    }
    return (
      value.protocol === ORCA_E2EE_PROTOCOL &&
      value.initiator === ORCA_E2EE_INITIATOR &&
      value.responder === ORCA_E2EE_RESPONDER &&
      typeof value.relayHostId === "string" &&
      RELAY_HOST_ID_RE.test(value.relayHostId)
    );
  }
  return false;
}

function isPayloadKindsTuple(value: unknown): value is ["text", "binary"] {
  return Array.isArray(value) && value.length === 2 && value[0] === "text" && value[1] === "binary";
}

export function validateMobileE2EEV2Hello(value: unknown): OrcaE2EEHello | null {
  if (
    !isExactRecord(value, [
      "type",
      "v",
      "clientPublicKeyB64",
      "clientNonceB64",
      "capabilities",
      "context",
    ])
  ) {
    return null;
  }
  if (value.type !== "e2ee_hello" || value.v !== 2) return null;
  if (!decodeCanonicalBase64(value.clientPublicKeyB64, 32)) return null;
  if (!decodeCanonicalBase64(value.clientNonceB64, 32)) return null;
  if (!isPlainObject(value.capabilities)) return null;
  const hasCiphers = "ciphers" in value.capabilities;
  const capKeys = hasCiphers
    ? ["framing", "payloadKinds", "ciphers"]
    : ["framing", "payloadKinds"];
  if (!isExactRecord(value.capabilities, capKeys)) return null;
  const framing = value.capabilities.framing;
  if (!Array.isArray(framing) || framing.length !== 1 || framing[0] !== 2) return null;
  if (!isPayloadKindsTuple(value.capabilities.payloadKinds)) return null;
  if (hasCiphers && !isValidCipherList(value.capabilities.ciphers)) return null;
  if (!isValidContext(value.context)) return null;
  return value as unknown as OrcaE2EEHello;
}

export function validateMobileE2EEV2Ready(
  value: unknown,
  hello: OrcaE2EEHello,
): OrcaE2EEReady | null {
  if (
    !isExactRecord(value, [
      "type",
      "v",
      "desktopPublicKeyB64",
      "clientNonceB64",
      "desktopNonceB64",
      "selection",
      "context",
    ])
  ) {
    return null;
  }
  if (value.type !== "e2ee_ready" || value.v !== 2) return null;
  if (!decodeCanonicalBase64(value.desktopPublicKeyB64, 32)) return null;
  if (!decodeCanonicalBase64(value.clientNonceB64, 32)) return null;
  if (value.clientNonceB64 !== hello.clientNonceB64) return null;
  if (!decodeCanonicalBase64(value.desktopNonceB64, 32)) return null;
  if (!isPlainObject(value.selection)) return null;
  const offeredCiphers = hello.capabilities.ciphers;
  const expectCipher = offeredCiphers !== undefined;
  const selKeys = expectCipher ? ["framing", "payloadKinds", "cipher"] : ["framing", "payloadKinds"];
  if (!isExactRecord(value.selection, selKeys)) return null;
  if (value.selection.framing !== 2) return null;
  if (!isPayloadKindsTuple(value.selection.payloadKinds)) return null;
  if (expectCipher) {
    const cipher = value.selection.cipher;
    if (
      (cipher !== "xsalsa20-poly1305" && cipher !== "aes-256-gcm") ||
      !offeredCiphers.includes(cipher)
    ) {
      return null;
    }
  }
  if (!isValidContext(value.context)) return null;
  if (
    value.context.transport !== hello.context.transport ||
    value.context.relayHostId !== hello.context.relayHostId
  ) {
    return null;
  }
  return value as unknown as OrcaE2EEReady;
}

/**
 * Exact TLV transcript encoding matching Orca E2EE v2 wire contract:
 * 24 items when ciphers/cipher are omitted, 26 items when negotiated.
 * `relay-host-id` is always written (empty byte slice in direct mode).
 */
export function encodeMobileE2EEV2Transcript(handshake: OrcaE2EEHandshake): Uint8Array {
  const { hello, ready } = handshake;
  const clientPub = decodeCanonicalBase64(hello.clientPublicKeyB64, 32);
  const clientNonce = decodeCanonicalBase64(hello.clientNonceB64, 32);
  const desktopPub = decodeCanonicalBase64(ready.desktopPublicKeyB64, 32);
  const clientNonceEcho = decodeCanonicalBase64(ready.clientNonceB64, 32);
  const desktopNonce = decodeCanonicalBase64(ready.desktopNonceB64, 32);
  if (!clientPub || !clientNonce || !desktopPub || !clientNonceEcho || !desktopNonce) {
    throw new Error("Invalid canonical 32-byte key or nonce in E2EE v2 handshake");
  }

  const parts: Buffer[] = [
    tlv("domain", Buffer.from(ORCA_E2EE_V2_DOMAIN, "utf8")),
    tlv("mobile-to-desktop.type", Buffer.from("e2ee_hello", "utf8")),
    tlv("mobile-to-desktop.version", uint32be(2)),
    tlv("mobile-to-desktop.client-public-key", clientPub),
    tlv("mobile-to-desktop.client-nonce", clientNonce),
    tlv("mobile-to-desktop.capabilities.framing", encodeNumberList(hello.capabilities.framing)),
    tlv("mobile-to-desktop.capabilities.payload-kinds", encodeStringList(hello.capabilities.payloadKinds)),
  ];
  if (hello.capabilities.ciphers !== undefined) {
    parts.push(
      tlv("mobile-to-desktop.capabilities.ciphers", encodeStringList(hello.capabilities.ciphers)),
    );
  }
  parts.push(
    tlv("mobile-to-desktop.context.protocol", Buffer.from(hello.context.protocol, "utf8")),
    tlv("mobile-to-desktop.context.initiator", Buffer.from(hello.context.initiator, "utf8")),
    tlv("mobile-to-desktop.context.responder", Buffer.from(hello.context.responder, "utf8")),
    tlv("mobile-to-desktop.context.transport", Buffer.from(hello.context.transport, "utf8")),
    tlv("mobile-to-desktop.context.relay-host-id", Buffer.from(hello.context.relayHostId ?? "", "utf8")),
    tlv("desktop-to-mobile.type", Buffer.from("e2ee_ready", "utf8")),
    tlv("desktop-to-mobile.version", uint32be(2)),
    tlv("desktop-to-mobile.desktop-public-key", desktopPub),
    tlv("desktop-to-mobile.client-nonce-echo", clientNonceEcho),
    tlv("desktop-to-mobile.desktop-nonce", desktopNonce),
    tlv("desktop-to-mobile.selection.framing", uint32be(ready.selection.framing)),
    tlv("desktop-to-mobile.selection.payload-kinds", encodeStringList(ready.selection.payloadKinds)),
  );
  if (ready.selection.cipher !== undefined) {
    parts.push(tlv("desktop-to-mobile.selection.cipher", Buffer.from(ready.selection.cipher, "utf8")));
  }
  parts.push(
    tlv("desktop-to-mobile.context.protocol", Buffer.from(ready.context.protocol, "utf8")),
    tlv("desktop-to-mobile.context.initiator", Buffer.from(ready.context.initiator, "utf8")),
    tlv("desktop-to-mobile.context.responder", Buffer.from(ready.context.responder, "utf8")),
    tlv("desktop-to-mobile.context.transport", Buffer.from(ready.context.transport, "utf8")),
    tlv("desktop-to-mobile.context.relay-host-id", Buffer.from(ready.context.relayHostId ?? "", "utf8")),
  );

  const out = Buffer.concat(parts);
  return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
}

export function deriveMobileE2EEV2KeysFromSharedSecret(
  handshake: OrcaE2EEHandshake,
  sharedSecret: Uint8Array,
): OrcaDerivedKeys {
  const clientNonce = decodeCanonicalBase64(handshake.hello.clientNonceB64, 32);
  const desktopNonce = decodeCanonicalBase64(handshake.ready.desktopNonceB64, 32);
  if (!clientNonce || !desktopNonce) {
    throw new Error("Invalid nonce in E2EE v2 key derivation");
  }
  const transcript = encodeMobileE2EEV2Transcript(handshake);
  const transcriptHashBuf = crypto.createHash("sha256").update(transcript).digest();
  const saltBuf = crypto
    .createHash("sha256")
    .update(Buffer.concat([ORCA_E2EE_SALT_LABEL, Buffer.from(clientNonce), Buffer.from(desktopNonce)]))
    .digest();
  const infoBuf = Buffer.concat([ORCA_E2EE_INFO_LABEL, transcriptHashBuf]);
  const expanded = new Uint8Array(crypto.hkdfSync("sha256", sharedSecret, saltBuf, infoBuf, 96));
  const transcriptHash = new Uint8Array(transcriptHashBuf.buffer, transcriptHashBuf.byteOffset, transcriptHashBuf.byteLength);
  return {
    transcriptLength: transcript.byteLength,
    transcriptHash,
    transcriptHashB64: encodeCanonicalBase64(transcriptHash),
    transcriptHashHex: transcriptHashBuf.toString("hex"),
    mobileToDesktopKey: expanded.slice(0, 32),
    desktopToMobileKey: expanded.slice(32, 64),
    sessionId: expanded.slice(64, 96),
    cipher: handshake.ready.selection.cipher ?? "xsalsa20-poly1305",
  };
}

export function deriveMobileE2EEV2Keys(
  handshake: OrcaE2EEHandshake,
  peerPublicKey: Uint8Array,
  ourSecretKey: Uint8Array,
): OrcaDerivedKeys {
  return deriveMobileE2EEV2KeysFromSharedSecret(handshake, nacl.box.before(peerPublicKey, ourSecretKey));
}

function buildHeader(
  sessionId: Uint8Array,
  direction: OrcaDirection,
  payloadKind: OrcaPayloadKind,
  counter: bigint,
): Buffer {
  const header = Buffer.allocUnsafe(ORCA_HEADER_BYTES);
  header.set(sessionId, 0);
  header[32] = direction === "mobile-to-desktop" ? 0x00 : 0x01;
  header[33] = payloadKind === "text" ? 0x00 : 0x01;
  header.set(uint64be(counter), 34);
  return header;
}

function buildXsalsaNonce(
  sessionId: Uint8Array,
  direction: OrcaDirection,
  payloadKind: OrcaPayloadKind,
  counter: bigint,
): Uint8Array {
  const nonce = new Uint8Array(24);
  nonce.set(sessionId.subarray(0, 12), 0);
  nonce[12] = ORCA_FRAME_VERSION;
  nonce[13] = direction === "mobile-to-desktop" ? 0x00 : 0x01;
  nonce[14] = payloadKind === "text" ? 0x00 : 0x01;
  nonce[15] = 0x00;
  nonce.set(uint64be(counter), 16);
  return nonce;
}

function buildGcmIv(
  sessionId: Uint8Array,
  direction: OrcaDirection,
  payloadKind: OrcaPayloadKind,
  counter: bigint,
): Buffer {
  const iv = Buffer.allocUnsafe(12);
  const dirByte = direction === "mobile-to-desktop" ? 0 : 1;
  const kindByte = payloadKind === "text" ? 0 : 1;
  iv[0] = sessionId[0]!;
  iv[1] = sessionId[1]!;
  iv[2] = ORCA_FRAME_VERSION;
  iv[3] = (dirByte << 1) | kindByte;
  iv.set(uint64be(counter), 4);
  return iv;
}

export function encryptOrcaFrame(
  keys: OrcaDerivedKeys,
  direction: OrcaDirection,
  payloadKind: OrcaPayloadKind,
  counter: bigint,
  payload: Uint8Array,
): Uint8Array {
  const key = direction === "mobile-to-desktop" ? keys.mobileToDesktopKey : keys.desktopToMobileKey;
  const header = buildHeader(keys.sessionId, direction, payloadKind, counter);

  if (keys.cipher === "aes-256-gcm") {
    const iv = buildGcmIv(keys.sessionId, direction, payloadKind, counter);
    const cipher = crypto.createCipheriv("aes-256-gcm", key, iv);
    cipher.setAAD(header);
    const ct = Buffer.concat([cipher.update(payload), cipher.final()]);
    const tag = cipher.getAuthTag();
    // Wire layout: [12B IV][16B Tag][Ciphertext]
    const out = Buffer.concat([iv, tag, ct]);
    return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
  }

  const nonce = buildXsalsaNonce(keys.sessionId, direction, payloadKind, counter);
  const plaintext = new Uint8Array(ORCA_HEADER_BYTES + payload.byteLength);
  plaintext.set(header, 0);
  plaintext.set(payload, ORCA_HEADER_BYTES);
  const boxed = nacl.secretbox(plaintext, nonce, key);
  // Wire layout: [24B Nonce][16B Poly1305 Tag][Ciphertext(42 + len)]
  const out = new Uint8Array(nonce.byteLength + boxed.byteLength);
  out.set(nonce, 0);
  out.set(boxed, nonce.byteLength);
  return out;
}

export function decryptOrcaFrame(
  keys: OrcaDerivedKeys,
  direction: OrcaDirection,
  payloadKind: OrcaPayloadKind,
  expectedCounter: bigint,
  wireFrame: Uint8Array,
): Uint8Array | null {
  const key = direction === "mobile-to-desktop" ? keys.mobileToDesktopKey : keys.desktopToMobileKey;
  const expectedHeader = buildHeader(keys.sessionId, direction, payloadKind, expectedCounter);

  if (keys.cipher === "aes-256-gcm") {
    if (wireFrame.byteLength < 28) return null;
    const expectedIv = buildGcmIv(keys.sessionId, direction, payloadKind, expectedCounter);
    const iv = wireFrame.subarray(0, 12);
    if (!crypto.timingSafeEqual(expectedIv, iv)) return null;
    const tag = wireFrame.subarray(12, 28);
    const ct = wireFrame.subarray(28);
    try {
      const decipher = crypto.createDecipheriv("aes-256-gcm", key, iv);
      decipher.setAAD(expectedHeader);
      decipher.setAuthTag(tag);
      const pt = Buffer.concat([decipher.update(ct), decipher.final()]);
      return new Uint8Array(pt.buffer, pt.byteOffset, pt.byteLength);
    } catch {
      return null;
    }
  }

  if (wireFrame.byteLength < 24 + 16 + ORCA_HEADER_BYTES) return null;
  const expectedNonce = buildXsalsaNonce(keys.sessionId, direction, payloadKind, expectedCounter);
  const nonce = wireFrame.subarray(0, 24);
  if (!crypto.timingSafeEqual(expectedNonce, nonce)) return null;
  const boxed = wireFrame.subarray(24);
  const opened = nacl.secretbox.open(boxed, nonce, key);
  if (!opened || opened.byteLength < ORCA_HEADER_BYTES) return null;
  const header = opened.subarray(0, ORCA_HEADER_BYTES);
  if (!crypto.timingSafeEqual(expectedHeader, header)) return null;
  return opened.slice(ORCA_HEADER_BYTES);
}

export function decodePossiblyCompressedOrcaPayload(
  plaintext: Uint8Array,
  isBinary: boolean,
  maxOutputLength = MAX_DECOMPRESSED_FRAME_BYTES,
): string {
  if (isBinary && plaintext.byteLength >= 1 && plaintext[0] === ORCA_COMPRESSED_FRAME_MAGIC) {
    const decompressed = zlib.gunzipSync(plaintext.subarray(1), { maxOutputLength });
    return decompressed.toString("utf8");
  }
  return Buffer.from(plaintext.buffer, plaintext.byteOffset, plaintext.byteLength).toString("utf8");
}

export interface OrcaE2EEV2SessionOptions {
  pinnedHostPublicKeyB64: string;
  transportKind?: OrcaTransportKind;
  relayHostId?: string;
  offerCiphers?: OrcaCipherSuite[];
}

export class OrcaE2EEV2Session {
  readonly keyPair: nacl.BoxKeyPair;
  readonly clientNonce: Uint8Array;
  readonly pinnedHostPublicKeyBytes: Uint8Array;
  readonly pendingHello: OrcaE2EEHello;

  private keys: OrcaDerivedKeys | null = null;
  private sendCounter = 0n;
  private recvCounter = 0n;
  private consecutiveDecryptFailures = 0;

  constructor(options: OrcaE2EEV2SessionOptions) {
    const pinned = decodeCanonicalBase64(options.pinnedHostPublicKeyB64, 32);
    if (!pinned) {
      throw new Error("Invalid pinned Orca host public key (expected canonical 32-byte base64)");
    }
    this.pinnedHostPublicKeyBytes = pinned;
    this.keyPair = nacl.box.keyPair();
    this.clientNonce = new Uint8Array(crypto.randomBytes(32));

    const transport: OrcaTransportKind = options.transportKind ?? "direct";
    if (transport === "relay" && !options.relayHostId) {
      throw new Error("relay transport requires relayHostId");
    }
    const context: OrcaE2EEContext =
      transport === "relay"
        ? { protocol: ORCA_E2EE_PROTOCOL, initiator: ORCA_E2EE_INITIATOR, responder: ORCA_E2EE_RESPONDER, transport: "relay", relayHostId: options.relayHostId }
        : { protocol: ORCA_E2EE_PROTOCOL, initiator: ORCA_E2EE_INITIATOR, responder: ORCA_E2EE_RESPONDER, transport: "direct" };

    const capabilities: OrcaE2EEHello["capabilities"] = {
      framing: [2],
      payloadKinds: ["text", "binary"],
      ...(options.offerCiphers && options.offerCiphers.length > 0
        ? { ciphers: [...options.offerCiphers] }
        : {}),
    };

    this.pendingHello = {
      type: "e2ee_hello",
      v: 2,
      clientPublicKeyB64: encodeCanonicalBase64(this.keyPair.publicKey),
      clientNonceB64: encodeCanonicalBase64(this.clientNonce),
      capabilities,
      context,
    };
  }

  get derivedKeys(): OrcaDerivedKeys | null {
    return this.keys;
  }

  get activeCipher(): OrcaCipherSuite {
    return this.keys?.cipher ?? "xsalsa20-poly1305";
  }

  acceptReady(rawMessage: unknown): { ok: true; keys: OrcaDerivedKeys } | { ok: false; code: string; message: string } {
    if (isPlainObject(rawMessage) && (rawMessage.v === 1 || rawMessage.type === "e2ee_error")) {
      const isDowngrade = rawMessage.v === 1;
      return {
        ok: false,
        code: isDowngrade ? "downgrade_refused" : "handshake_error",
        message: isDowngrade
          ? "Host offered legacy E2EE v1; refused by v2 latch"
          : String((rawMessage.error as { code?: unknown } | undefined)?.code ?? "e2ee_error"),
      };
    }

    const ready = validateMobileE2EEV2Ready(rawMessage, this.pendingHello);
    if (!ready) {
      return {
        ok: false,
        code: "downgrade_refused",
        message: "Invalid or incompatible e2ee_ready handshake message",
      };
    }

    const desktopPub = decodeCanonicalBase64(ready.desktopPublicKeyB64, 32)!;
    if (!crypto.timingSafeEqual(desktopPub, this.pinnedHostPublicKeyBytes)) {
      return {
        ok: false,
        code: "host_key_mismatch",
        message: "Desktop host public key does not match pinned pairing fingerprint",
      };
    }

    this.keys = deriveMobileE2EEV2Keys({ hello: this.pendingHello, ready }, desktopPub, this.keyPair.secretKey);
    this.sendCounter = 0n;
    this.recvCounter = 0n;
    this.consecutiveDecryptFailures = 0;
    return { ok: true, keys: this.keys };
  }

  sealText(jsonText: string, maxWireBytes?: number): string {
    if (!this.keys) throw new Error("E2EE v2 session is not established");
    const payload = Buffer.from(jsonText, "utf8");
    const overhead = this.keys.cipher === "aes-256-gcm" ? 12 + 16 : 24 + 16 + ORCA_HEADER_BYTES;
    const expectedB64Bytes = Math.ceil((overhead + payload.byteLength) / 3) * 4;
    if (maxWireBytes !== undefined && expectedB64Bytes > maxWireBytes) {
      const err = new Error(`Outbound Orca frame (${expectedB64Bytes} bytes) exceeds ${maxWireBytes} byte limit`) as Error & { code?: string };
      err.code = "OUTBOUND_FRAME_TOO_LARGE";
      throw err;
    }
    const wire = encryptOrcaFrame(this.keys, "mobile-to-desktop", "text", this.sendCounter, payload);
    this.sendCounter += 1n;
    return encodeCanonicalBase64(wire);
  }

  openIncoming(
    data: string | Uint8Array | Buffer,
    isBinary: boolean,
  ): { ok: true; text: string } | { ok: false; shouldDisconnect: boolean; reason: string } {
    if (!this.keys) {
      return { ok: false, shouldDisconnect: true, reason: "E2EE v2 session not ready" };
    }
    let wireFrame: Uint8Array | null;
    if (isBinary) {
      wireFrame =
        data instanceof Uint8Array
          ? data
          : Buffer.isBuffer(data)
            ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength)
            : null;
    } else {
      if (typeof data !== "string") {
        wireFrame = null;
      } else {
        wireFrame = decodeCanonicalBase64(data);
      }
    }

    const kind: OrcaPayloadKind = isBinary ? "binary" : "text";
    const plaintext = wireFrame
      ? decryptOrcaFrame(this.keys, "desktop-to-mobile", kind, this.recvCounter, wireFrame)
      : null;

    if (!plaintext) {
      this.consecutiveDecryptFailures += 1;
      return {
        ok: false,
        shouldDisconnect: this.consecutiveDecryptFailures >= MAX_CONSECUTIVE_DECRYPT_FAILURES,
        reason: "Failed to decrypt or verify incoming E2EE v2 frame",
      };
    }

    this.recvCounter += 1n;
    this.consecutiveDecryptFailures = 0;
    try {
      const text = decodePossiblyCompressedOrcaPayload(plaintext, isBinary);
      return { ok: true, text };
    } catch {
      return { ok: false, shouldDisconnect: true, reason: "Invalid or oversized compressed frame" };
    }
  }
}
