import crypto from "node:crypto";
import {
  Direction,
  EncryptedEnvelopeFrame,
  PairingUriData,
  PROTOCOL_VERSION,
} from "./types.js";

// ASN.1 DER prefixes for raw 32-byte Ed25519 & X25519 keys (RFC 8410)
const ED25519_SPKI_PREFIX = Buffer.from("302a300506032b6570032100", "hex");
const ED25519_PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
const X25519_SPKI_PREFIX = Buffer.from("302a300506032b656e032100", "hex");
const X25519_PKCS8_PREFIX = Buffer.from("302e020100300506032b656e04220420", "hex");

const TRANSCRIPT_DOMAIN = Buffer.from("kiteon-e2ee-v1-transcript", "utf8");
const SERVER_AUTH_DOMAIN = Buffer.from("kiteon-server-auth", "utf8");
const CLIENT_AUTH_DOMAIN = Buffer.from("kiteon-client-auth", "utf8");
const PAIR_ID_DOMAIN = Buffer.from("kiteon-pair-id", "utf8");
const PAIR_AUTH_DOMAIN = Buffer.from("kiteon-pair-auth", "utf8");
const HKDF_INFO = Buffer.from("kiteon-e2ee-v1-keys", "utf8");

export const KEY_BYTES = 32;
export const NONCE_BYTES = 32;
export const SIGNATURE_BYTES = 64;
export const PAIRING_PROOF_BYTES = 32;
export const GCM_TAG_BYTES = 16;
export const NONCE_PREFIX_BYTES = 4;
export const MAX_FRAME_COUNTER = Number.MAX_SAFE_INTEGER;

export interface RawKeyPair {
  publicKey: Uint8Array; // 32 bytes
  privateKey: Uint8Array; // 32 bytes (Ed25519 seed or X25519 scalar)
}

export interface TransportKeys {
  c2dKey: Uint8Array; // 32 bytes
  d2cKey: Uint8Array; // 32 bytes
  c2dNoncePrefix: Uint8Array; // 4 bytes
  d2cNoncePrefix: Uint8Array; // 4 bytes
}

export interface HandshakeTranscriptInput {
  clientIdentityPub: Uint8Array;
  daemonIdentityPub: Uint8Array;
  clientEphPub: Uint8Array;
  daemonEphPub: Uint8Array;
  clientNonce: Uint8Array;
  daemonNonce: Uint8Array;
  clientId: string;
  clientLabel?: string;
}

export function toBase64Url(bytes: Uint8Array): string {
  return Buffer.from(bytes).toString("base64url");
}

export function fromBase64Url(str: string, expectedBytes?: number): Uint8Array {
  if (typeof str !== "string" || str.length === 0 || !/^[A-Za-z0-9_-]+$/.test(str)) {
    throw new Error("Invalid base64url encoding");
  }
  const buf = Buffer.from(str, "base64url");
  // Enforce canonical encoding (reject non-zero trailing unused bits)
  if (buf.toString("base64url") !== str) {
    throw new Error("Non-canonical base64url encoding");
  }
  if (expectedBytes !== undefined && buf.length !== expectedBytes) {
    throw new Error(`Expected ${expectedBytes} bytes, got ${buf.length}`);
  }
  return new Uint8Array(buf);
}

export function toBase64(bytes: Uint8Array): string {
  return Buffer.from(bytes).toString("base64");
}

export function fromBase64(str: string): Uint8Array {
  if (
    typeof str !== "string" ||
    str.length === 0 ||
    str.length % 4 !== 0 ||
    !/^[A-Za-z0-9+/]+={0,2}$/.test(str)
  ) {
    throw new Error("Invalid base64 encoding");
  }
  const buf = Buffer.from(str, "base64");
  if (buf.toString("base64") !== str) {
    throw new Error("Non-canonical base64 encoding");
  }
  return new Uint8Array(buf);
}

export function randomBytes(length: number): Uint8Array {
  return new Uint8Array(crypto.randomBytes(length));
}

export function timingSafeEqualBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  return crypto.timingSafeEqual(Buffer.from(a), Buffer.from(b));
}

function assertLength(bytes: Uint8Array, expected: number, label: string): void {
  if (!(bytes instanceof Uint8Array) || bytes.length !== expected) {
    throw new Error(`${label} must be ${expected} bytes`);
  }
}

function importEd25519Private(seed: Uint8Array): crypto.KeyObject {
  assertLength(seed, KEY_BYTES, "Ed25519 private seed");
  const der = Buffer.concat([ED25519_PKCS8_PREFIX, Buffer.from(seed)]);
  return crypto.createPrivateKey({ key: der, format: "der", type: "pkcs8" });
}

function importEd25519Public(pub: Uint8Array): crypto.KeyObject {
  assertLength(pub, KEY_BYTES, "Ed25519 public key");
  const der = Buffer.concat([ED25519_SPKI_PREFIX, Buffer.from(pub)]);
  return crypto.createPublicKey({ key: der, format: "der", type: "spki" });
}

function importX25519Private(priv: Uint8Array): crypto.KeyObject {
  assertLength(priv, KEY_BYTES, "X25519 private key");
  const der = Buffer.concat([X25519_PKCS8_PREFIX, Buffer.from(priv)]);
  return crypto.createPrivateKey({ key: der, format: "der", type: "pkcs8" });
}

function importX25519Public(pub: Uint8Array): crypto.KeyObject {
  assertLength(pub, KEY_BYTES, "X25519 public key");
  const der = Buffer.concat([X25519_SPKI_PREFIX, Buffer.from(pub)]);
  return crypto.createPublicKey({ key: der, format: "der", type: "spki" });
}

export function ed25519KeyPairFromSeed(seed: Uint8Array): RawKeyPair {
  const privObj = importEd25519Private(seed);
  const pubObj = crypto.createPublicKey(privObj);
  const spki = pubObj.export({ format: "der", type: "spki" }) as Buffer;
  return {
    privateKey: new Uint8Array(seed),
    publicKey: new Uint8Array(spki.subarray(ED25519_SPKI_PREFIX.length)),
  };
}

export function x25519KeyPairFromPrivate(priv: Uint8Array): RawKeyPair {
  const privObj = importX25519Private(priv);
  const pubObj = crypto.createPublicKey(privObj);
  const spki = pubObj.export({ format: "der", type: "spki" }) as Buffer;
  return {
    privateKey: new Uint8Array(priv),
    publicKey: new Uint8Array(spki.subarray(X25519_SPKI_PREFIX.length)),
  };
}

export function generateIdentityKeyPair(): RawKeyPair {
  return ed25519KeyPairFromSeed(randomBytes(KEY_BYTES));
}

export function generateEphemeralKeyPair(): RawKeyPair {
  return x25519KeyPairFromPrivate(randomBytes(KEY_BYTES));
}

export function computeSharedSecret(myEphPriv: Uint8Array, peerEphPub: Uint8Array): Uint8Array {
  const privObj = importX25519Private(myEphPriv);
  const pubObj = importX25519Public(peerEphPub);
  let shared: Buffer;
  try {
    shared = crypto.diffieHellman({ privateKey: privObj, publicKey: pubObj });
  } catch (err) {
    throw new Error(
      `Rejected invalid or low-order X25519 public key (${err instanceof Error ? err.message : String(err)})`,
    );
  }
  // RFC 7748 §6.1: defense-in-depth check against all-zero shared secret
  let orAcc = 0;
  for (let i = 0; i < shared.length; i += 1) {
    orAcc |= shared[i]!;
  }
  if (orAcc === 0) {
    throw new Error("Rejected invalid or low-order X25519 public key (all-zero shared secret)");
  }
  return new Uint8Array(shared);
}

function encodeLengthPrefixedUtf8(str: string, label: string): Buffer {
  const bytes = Buffer.from(str, "utf8");
  if (bytes.length > 0xffff) {
    throw new Error(`${label} exceeds uint16 UTF-8 byte length`);
  }
  const lenBuf = Buffer.alloc(2);
  lenBuf.writeUInt16BE(bytes.length, 0);
  return Buffer.concat([lenBuf, bytes]);
}

export function computeHandshakeTranscript(input: HandshakeTranscriptInput): Uint8Array {
  assertLength(input.clientIdentityPub, KEY_BYTES, "clientIdentityPub");
  assertLength(input.daemonIdentityPub, KEY_BYTES, "daemonIdentityPub");
  assertLength(input.clientEphPub, KEY_BYTES, "clientEphPub");
  assertLength(input.daemonEphPub, KEY_BYTES, "daemonEphPub");
  assertLength(input.clientNonce, NONCE_BYTES, "clientNonce");
  assertLength(input.daemonNonce, NONCE_BYTES, "daemonNonce");
  if (typeof input.clientId !== "string" || input.clientId.length === 0) {
    throw new Error("clientId must be a non-empty string");
  }

  const versionBuf = Buffer.alloc(2);
  versionBuf.writeUInt16BE(PROTOCOL_VERSION, 0);

  const hash = crypto.createHash("sha256");
  hash.update(TRANSCRIPT_DOMAIN);
  hash.update(versionBuf);
  hash.update(input.clientIdentityPub);
  hash.update(input.daemonIdentityPub);
  hash.update(input.clientEphPub);
  hash.update(input.daemonEphPub);
  hash.update(input.clientNonce);
  hash.update(input.daemonNonce);
  hash.update(encodeLengthPrefixedUtf8(input.clientId, "clientId"));
  hash.update(encodeLengthPrefixedUtf8(input.clientLabel ?? "", "clientLabel"));
  return new Uint8Array(hash.digest());
}

/**
 * Derives a non-secret 32-byte lookup identifier from a pairing token so raw
 * pairing tokens are NEVER transmitted in cleartext during handshake.
 */
export function computePairingTokenId(pairingTokenBytes: Uint8Array): Uint8Array {
  assertLength(pairingTokenBytes, KEY_BYTES, "pairingTokenBytes");
  const hash = crypto.createHash("sha256");
  hash.update(PAIR_ID_DOMAIN);
  hash.update(pairingTokenBytes);
  return new Uint8Array(hash.digest());
}

/**
 * Proves possession of `pairingTokenBytes` bound to the specific handshake
 * transcript `H` (which pins clientIdentityPub, daemonIdentityPub, nonces, and clientId).
 */
export function computePairingProof(pairingTokenBytes: Uint8Array, transcriptHash: Uint8Array): Uint8Array {
  assertLength(pairingTokenBytes, KEY_BYTES, "pairingTokenBytes");
  assertLength(transcriptHash, 32, "transcriptHash");
  const hmac = crypto.createHmac("sha256", Buffer.from(pairingTokenBytes));
  hmac.update(PAIR_AUTH_DOMAIN);
  hmac.update(transcriptHash);
  return new Uint8Array(hmac.digest());
}

export function verifyPairingProof(
  pairingTokenBytes: Uint8Array,
  transcriptHash: Uint8Array,
  candidateProof: Uint8Array,
): boolean {
  if (candidateProof.length !== PAIRING_PROOF_BYTES) return false;
  try {
    const expected = computePairingProof(pairingTokenBytes, transcriptHash);
    return timingSafeEqualBytes(expected, candidateProof);
  } catch {
    return false;
  }
}

export function signHandshake(
  role: "server" | "client",
  transcriptHash: Uint8Array,
  identityPriv: Uint8Array,
): Uint8Array {
  assertLength(transcriptHash, 32, "transcriptHash");
  const privObj = importEd25519Private(identityPriv);
  const domain = role === "server" ? SERVER_AUTH_DOMAIN : CLIENT_AUTH_DOMAIN;
  const payload = Buffer.concat([domain, Buffer.from(transcriptHash)]);
  return new Uint8Array(crypto.sign(null, payload, privObj));
}

export function verifyHandshake(
  role: "server" | "client",
  transcriptHash: Uint8Array,
  signature: Uint8Array,
  identityPub: Uint8Array,
): boolean {
  if (transcriptHash.length !== 32 || signature.length !== SIGNATURE_BYTES || identityPub.length !== KEY_BYTES) {
    return false;
  }
  try {
    const pubObj = importEd25519Public(identityPub);
    const domain = role === "server" ? SERVER_AUTH_DOMAIN : CLIENT_AUTH_DOMAIN;
    const payload = Buffer.concat([domain, Buffer.from(transcriptHash)]);
    return crypto.verify(null, payload, pubObj, Buffer.from(signature));
  } catch {
    return false;
  }
}

export function deriveTransportKeys(sharedSecret: Uint8Array, transcriptHash: Uint8Array): TransportKeys {
  assertLength(sharedSecret, KEY_BYTES, "sharedSecret");
  assertLength(transcriptHash, 32, "transcriptHash");

  const okm = new Uint8Array(
    crypto.hkdfSync("sha256", Buffer.from(sharedSecret), Buffer.from(transcriptHash), HKDF_INFO, 72),
  );
  return {
    c2dKey: okm.slice(0, 32),
    d2cKey: okm.slice(32, 64),
    c2dNoncePrefix: okm.slice(64, 68),
    d2cNoncePrefix: okm.slice(68, 72),
  };
}

function buildGcmNonce(prefix: Uint8Array, counter: number): Buffer {
  assertLength(prefix, NONCE_PREFIX_BYTES, "noncePrefix");
  if (!Number.isSafeInteger(counter) || counter < 1 || counter > MAX_FRAME_COUNTER) {
    throw new Error(`Invalid frame counter: ${counter}`);
  }
  const nonce = Buffer.alloc(12);
  Buffer.from(prefix).copy(nonce, 0, 0, NONCE_PREFIX_BYTES);
  nonce.writeBigUInt64BE(BigInt(counter), 4);
  return nonce;
}

function buildAad(dir: Direction, counter: number): Buffer {
  return Buffer.from(`kiteon-v${PROTOCOL_VERSION}|${dir}|${counter}`, "utf8");
}

export function encryptRecord(
  key: Uint8Array,
  noncePrefix: Uint8Array,
  dir: Direction,
  counter: number,
  plaintextUtf8: string,
): EncryptedEnvelopeFrame {
  assertLength(key, KEY_BYTES, "AES-256-GCM key");
  const nonce = buildGcmNonce(noncePrefix, counter);
  const aad = buildAad(dir, counter);
  const cipher = crypto.createCipheriv("aes-256-gcm", Buffer.from(key), nonce);
  cipher.setAAD(aad);
  const encrypted = Buffer.concat([cipher.update(plaintextUtf8, "utf8"), cipher.final()]);
  const tag = cipher.getAuthTag();
  const combined = Buffer.concat([encrypted, tag]);
  return {
    type: "enc",
    v: PROTOCOL_VERSION,
    n: counter,
    ct: combined.toString("base64"),
  };
}

export function decryptRecord(
  key: Uint8Array,
  noncePrefix: Uint8Array,
  dir: Direction,
  expectedCounter: number,
  envelope: EncryptedEnvelopeFrame,
): string {
  assertLength(key, KEY_BYTES, "AES-256-GCM key");
  if (envelope.type !== "enc" || envelope.v !== PROTOCOL_VERSION) {
    throw new Error("Unsupported encrypted envelope version");
  }
  if (envelope.n !== expectedCounter) {
    throw new Error(`Frame counter mismatch: expected ${expectedCounter}, got ${envelope.n}`);
  }
  const combined = Buffer.from(fromBase64(envelope.ct));
  if (combined.length < GCM_TAG_BYTES) {
    throw new Error("Ciphertext shorter than GCM tag");
  }
  const ciphertext = combined.subarray(0, combined.length - GCM_TAG_BYTES);
  const tag = combined.subarray(combined.length - GCM_TAG_BYTES);
  const nonce = buildGcmNonce(noncePrefix, expectedCounter);
  const aad = buildAad(dir, expectedCounter);

  const decipher = crypto.createDecipheriv("aes-256-gcm", Buffer.from(key), nonce);
  decipher.setAAD(aad);
  decipher.setAuthTag(tag);
  const plain = Buffer.concat([decipher.update(ciphertext), decipher.final()]);
  return plain.toString("utf8");
}

export class EncryptedChannel {
  private readonly sendKey: Uint8Array;
  private readonly recvKey: Uint8Array;
  private readonly sendPrefix: Uint8Array;
  private readonly recvPrefix: Uint8Array;
  private readonly sendDir: Direction;
  private readonly recvDir: Direction;
  private sendCounter = 0;
  private expectedRecvCounter = 1;

  constructor(role: "client" | "daemon", keys: TransportKeys) {
    if (role === "client") {
      this.sendKey = keys.c2dKey;
      this.sendPrefix = keys.c2dNoncePrefix;
      this.sendDir = "c2d";
      this.recvKey = keys.d2cKey;
      this.recvPrefix = keys.d2cNoncePrefix;
      this.recvDir = "d2c";
    } else {
      this.sendKey = keys.d2cKey;
      this.sendPrefix = keys.d2cNoncePrefix;
      this.sendDir = "d2c";
      this.recvKey = keys.c2dKey;
      this.recvPrefix = keys.c2dNoncePrefix;
      this.recvDir = "c2d";
    }
  }

  encryptJson(payload: unknown): EncryptedEnvelopeFrame {
    if (this.sendCounter >= MAX_FRAME_COUNTER) {
      throw new Error("Frame counter exhausted; rekey required");
    }
    const serialized = JSON.stringify(payload);
    if (typeof serialized !== "string") {
      throw new Error("Payload is not JSON-serializable");
    }
    const nextCounter = this.sendCounter + 1;
    const frame = encryptRecord(this.sendKey, this.sendPrefix, this.sendDir, nextCounter, serialized);
    // Advance counter only after serialization & encryption succeed
    this.sendCounter = nextCounter;
    return frame;
  }

  decryptJson<T = unknown>(envelope: EncryptedEnvelopeFrame): T {
    const plain = decryptRecord(
      this.recvKey,
      this.recvPrefix,
      this.recvDir,
      this.expectedRecvCounter,
      envelope,
    );
    this.expectedRecvCounter += 1;
    return JSON.parse(plain) as T;
  }
}

export function buildPairingUri(data: PairingUriData): string {
  const params = new URLSearchParams();
  params.set("v", String(data.v));
  params.set("url", data.url);
  params.set("dpk", data.daemonIdentityPub);
  params.set("tok", data.pairingToken);
  if (data.daemonName) {
    params.set("name", data.daemonName);
  }
  return `kiteon://pair?${params.toString()}`;
}

export function parsePairingUri(uri: string): PairingUriData {
  let parsed: URL;
  try {
    parsed = new URL(uri);
  } catch {
    throw new Error("Invalid pairing URI syntax");
  }
  if (parsed.protocol !== "kiteon:" || parsed.hostname !== "pair") {
    throw new Error("Pairing URI must start with kiteon://pair");
  }
  const v = Number(parsed.searchParams.get("v"));
  if (v !== PROTOCOL_VERSION) {
    throw new Error(`Unsupported pairing URI version: ${v}`);
  }
  const url = parsed.searchParams.get("url") ?? "";
  let wsUrl: URL;
  try {
    wsUrl = new URL(url);
  } catch {
    throw new Error("Invalid pairing WebSocket URL");
  }
  if (wsUrl.protocol !== "ws:" && wsUrl.protocol !== "wss:") {
    throw new Error("Pairing URL must use ws:// or wss://");
  }
  const dpk = parsed.searchParams.get("dpk") ?? "";
  const tok = parsed.searchParams.get("tok") ?? "";
  fromBase64Url(dpk, KEY_BYTES);
  fromBase64Url(tok, KEY_BYTES);
  const name = parsed.searchParams.get("name") ?? undefined;
  return {
    v: PROTOCOL_VERSION,
    url,
    daemonIdentityPub: dpk,
    pairingToken: tok,
    ...(name ? { daemonName: name } : {}),
  };
}
