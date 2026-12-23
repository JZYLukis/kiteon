import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { CONTROL_CHARS_RE, isLoopbackHostname, validateBridgeHttpUrl, validateBridgeWsUrl } from "@kiteon/bridge-sdk";
import { writeJsonAtomic } from "@kiteon/daemon";
import { deriveOrcaEd25519PublicKeyB64, generateOrcaDeviceEd25519KeyPair, signOrcaDeviceProof } from "./orca-e2ee-v2.js";
import { OrcaTransport, OrcaWebSocketFactory } from "./orca-transport.js";
import {
  decodeCanonicalBase64,
  decodeCanonicalBase64Url,
  isPlainObject,
  OrcaCipherSuite,
  OrcaEndpointKind,
  OrcaHostDescriptor,
  OrcaPairingCredentials,
  OrcaParsedPairing,
  OrcaRelayDescriptor,
  OrcaStatusResult,
  PublicOrcaPairingStatus,
} from "./orca-types.js";

export const ORCA_PAIRING_FILE_NAME = "orca-pairing.json";
export const MAX_ORCA_PAIRING_INPUT_BYTES = 48 * 1024;
export const ORCA_DEFAULT_WS_URL = "ws://127.0.0.1:6768";
const UUID_V4_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const MACHINE_BINDING_RE = /^[A-Za-z0-9_-]{43}$/;
const RELAY_HOST_ID_RE = /^[A-Za-z0-9_-]{16}$/;
const BARE_BASE64URL_RE = /^[A-Za-z0-9_-]+$/;

function isAllZeroBytes(bytes: Uint8Array): boolean {
  let acc = 0;
  for (let i = 0; i < bytes.byteLength; i += 1) acc |= bytes[i]!;
  return acc === 0;
}

export function getOrcaPairingFilePath(dataDir: string): string {
  return path.join(dataDir, ORCA_PAIRING_FILE_NAME);
}

export function formatOrcaHostKeyFingerprint(publicKeyBytes: Uint8Array): string {
  if (publicKeyBytes.byteLength !== 32) {
    throw new Error("Orca host public key must be exactly 32 bytes");
  }
  const digest = crypto.createHash("sha256").update(publicKeyBytes).digest();
  const hex = digest.subarray(0, 8).toString("hex").toUpperCase();
  return `${hex.slice(0, 4)} ${hex.slice(4, 8)} ${hex.slice(8, 12)} ${hex.slice(12, 16)}`;
}

export function classifyOrcaEndpointKind(endpoint: string): OrcaEndpointKind {
  const parsed = new URL(endpoint);
  if (parsed.protocol === "wss:") return "remote_tls";
  return isLoopbackHostname(parsed.hostname) ? "loopback" : "lan";
}

function extractCodeFromPairingInput(rawInput: string): string {
  if (CONTROL_CHARS_RE.test(rawInput)) {
    throw new Error("Orca pairing input must not contain control characters");
  }
  const trimmed = rawInput.trim();
  if (!trimmed) {
    throw new Error("Orca pairing input must not be empty");
  }
  if (trimmed.toLowerCase().startsWith("orca:")) {
    let parsed: URL;
    try {
      parsed = new URL(trimmed);
    } catch {
      throw new Error("Invalid orca:// pairing URI");
    }
    if (parsed.protocol !== "orca:") {
      throw new Error("Orca pairing URI must use the orca:// scheme");
    }
    if (parsed.username || parsed.password || parsed.port) {
      throw new Error("Orca pairing URI must not contain userinfo or port");
    }
    if (parsed.hostname !== "pair") {
      throw new Error("Orca pairing URI host must be exactly 'pair'");
    }
    if (parsed.pathname !== "" && parsed.pathname !== "/") {
      throw new Error("Orca pairing URI must not include an unexpected path");
    }
    const queryCode = parsed.searchParams.get("code");
    const rawHash = parsed.hash.startsWith("#") ? parsed.hash.slice(1).trim() : "";
    const hashCode = rawHash.startsWith("code=") ? rawHash.slice(5).trim() : rawHash;
    const candidate = queryCode?.trim() || hashCode;
    if (!candidate) {
      throw new Error("Orca pairing URI is missing the 'code' parameter");
    }
    return candidate;
  }

  const hashIdx = trimmed.indexOf("#");
  if (hashIdx === 0) {
    const afterHash = trimmed.slice(1).trim();
    const candidate = afterHash.startsWith("code=") ? afterHash.slice(5).trim() : afterHash;
    if (!candidate || !BARE_BASE64URL_RE.test(candidate)) {
      throw new Error("Orca pairing fragment must contain a canonical base64url code");
    }
    return candidate;
  }
  if (!BARE_BASE64URL_RE.test(trimmed)) {
    throw new Error("Orca pairing input must be an orca://pair URI, #fragment, or canonical base64url code");
  }
  return trimmed;
}

export interface ParseOrcaPairingOptions {
  allowInsecureRemote?: boolean;
  enforceInsecureRemote?: boolean;
  nowMs?: number;
}

export function parseOrcaPairingInput(
  rawInput: string,
  options: ParseOrcaPairingOptions = {},
): OrcaParsedPairing {
  if (typeof rawInput !== "string") {
    throw new Error("Orca pairing input must be a string");
  }
  const inputBytes = Buffer.byteLength(rawInput, "utf8");
  if (inputBytes > MAX_ORCA_PAIRING_INPUT_BYTES) {
    throw new Error(`Orca pairing input exceeds maximum length of ${MAX_ORCA_PAIRING_INPUT_BYTES} bytes`);
  }

  const code = extractCodeFromPairingInput(rawInput);
  const decodedBytes = decodeCanonicalBase64Url(code);
  if (!decodedBytes) {
    throw new Error("Orca pairing code must be canonical base64url");
  }

  let payload: unknown;
  try {
    payload = JSON.parse(Buffer.from(decodedBytes).toString("utf8"));
  } catch {
    throw new Error("Orca pairing code payload is not valid JSON");
  }
  if (!isPlainObject(payload)) {
    throw new Error("Orca pairing payload must be a JSON object");
  }

  if (payload.v !== 2) {
    throw new Error("Unsupported Orca pairing payload version (only E2EE v2 is accepted)");
  }

  if (typeof payload.endpoint !== "string" || CONTROL_CHARS_RE.test(payload.endpoint)) {
    throw new Error("Orca pairing payload is missing a valid 'endpoint'");
  }
  const rawEndpoint = payload.endpoint.trim();
  if (!rawEndpoint) {
    throw new Error("Orca pairing payload is missing 'endpoint'");
  }
  const normalizedEndpoint = validateBridgeWsUrl(rawEndpoint, {
    label: "Orca endpoint",
    allowInsecureRemote: true,
  });
  const endpointKind = classifyOrcaEndpointKind(normalizedEndpoint);
  let requiresInsecureRemoteConfirm = endpointKind === "lan";

  const rawPubKey =
    typeof payload.publicKeyB64 === "string"
      ? payload.publicKeyB64
      : typeof payload.desktopPublicKeyB64 === "string"
        ? payload.desktopPublicKeyB64
        : "";
  const hostPublicKeyBytes = decodeCanonicalBase64(rawPubKey, 32);
  if (!hostPublicKeyBytes || isAllZeroBytes(hostPublicKeyBytes)) {
    throw new Error("Orca pairing payload must contain a valid non-zero 32-byte base64 publicKeyB64");
  }
  const hostKeyFingerprint = formatOrcaHostKeyFingerprint(hostPublicKeyBytes);

  const deviceToken = typeof payload.deviceToken === "string" ? payload.deviceToken : "";
  if (!deviceToken || CONTROL_CHARS_RE.test(deviceToken) || deviceToken.length > 1024) {
    throw new Error("Orca pairing payload must contain a valid deviceToken");
  }

  let scope: string | undefined;
  if (payload.scope !== undefined) {
    if (typeof payload.scope !== "string" || CONTROL_CHARS_RE.test(payload.scope) || payload.scope.length > 128) {
      throw new Error("Orca pairing payload 'scope' is invalid");
    }
    scope = payload.scope.trim() || undefined;
  }

  let host: OrcaHostDescriptor | undefined;
  let installationIdPrefix: string | undefined;
  if (payload.host !== undefined && payload.host !== null) {
    if (!isPlainObject(payload.host)) {
      throw new Error("Orca pairing payload 'host' must be an object");
    }
    const instId = typeof payload.host.installationId === "string" ? payload.host.installationId.trim() : "";
    if (!UUID_V4_RE.test(instId)) {
      throw new Error("Orca pairing payload host.installationId must be a UUID v4");
    }
    const machineBinding =
      typeof payload.host.machineBinding === "string" ? payload.host.machineBinding : undefined;
    if (machineBinding !== undefined && !MACHINE_BINDING_RE.test(machineBinding)) {
      throw new Error("Orca pairing payload host.machineBinding must be 43-char base64url");
    }
    host = {
      installationId: instId,
      ...(machineBinding ? { machineBinding } : {}),
    };
    installationIdPrefix = instId.slice(0, 8);
  }

  let relay: OrcaRelayDescriptor | undefined;
  let hasRelay = false;
  if (payload.relay !== undefined && payload.relay !== null) {
    if (!isPlainObject(payload.relay)) {
      throw new Error("Orca pairing payload 'relay' must be an object");
    }
    hasRelay = true;
    const nowMs = options.nowMs ?? Date.now();
    let inviteExpiresAt: number | undefined;
    if (payload.relay.inviteExpiresAt !== undefined && payload.relay.inviteExpiresAt !== null) {
      if (typeof payload.relay.inviteExpiresAt !== "number" || !Number.isFinite(payload.relay.inviteExpiresAt)) {
        throw new Error("Orca pairing relay.inviteExpiresAt must be a finite number");
      }
      inviteExpiresAt = payload.relay.inviteExpiresAt;
      if (inviteExpiresAt <= nowMs) {
        throw new Error("Orca pairing relay invite has expired");
      }
    }
    const relayHostId =
      typeof payload.relay.hostId === "string" ? payload.relay.hostId.trim() : undefined;
    if (relayHostId !== undefined && !RELAY_HOST_ID_RE.test(relayHostId)) {
      throw new Error("Orca pairing relay.hostId must be 16 base64url characters");
    }
    let normalizedRelayUrl: string | undefined;
    if (payload.relay.url !== undefined && payload.relay.url !== null) {
      if (typeof payload.relay.url !== "string" || CONTROL_CHARS_RE.test(payload.relay.url)) {
        throw new Error("Orca pairing relay.url is invalid");
      }
      const trimmedRelayUrl = payload.relay.url.trim();
      if (trimmedRelayUrl) {
        let parsedRelay: URL;
        try {
          parsedRelay = new URL(trimmedRelayUrl);
        } catch {
          throw new Error("Orca pairing relay.url is not a valid URL");
        }
        const isHttp = parsedRelay.protocol === "http:" || parsedRelay.protocol === "https:";
        normalizedRelayUrl = isHttp
          ? validateBridgeHttpUrl(trimmedRelayUrl, { label: "Orca relay URL", allowInsecureRemote: true })
          : validateBridgeWsUrl(trimmedRelayUrl, { label: "Orca relay URL", allowInsecureRemote: true });
        if (
          (parsedRelay.protocol === "http:" || parsedRelay.protocol === "ws:") &&
          !isLoopbackHostname(parsedRelay.hostname)
        ) {
          requiresInsecureRemoteConfirm = true;
        }
      }
    }
    const inviteToken =
      typeof payload.relay.inviteToken === "string" ? payload.relay.inviteToken : undefined;
    if (inviteToken !== undefined && (CONTROL_CHARS_RE.test(inviteToken) || inviteToken.length > 2048)) {
      throw new Error("Orca pairing relay.inviteToken is invalid");
    }
    relay = {
      ...(normalizedRelayUrl ? { url: normalizedRelayUrl } : {}),
      ...(relayHostId ? { hostId: relayHostId } : {}),
      ...(inviteToken ? { inviteToken } : {}),
      ...(inviteExpiresAt !== undefined ? { inviteExpiresAt } : {}),
    };
  }

  if (requiresInsecureRemoteConfirm && options.enforceInsecureRemote && !options.allowInsecureRemote) {
    throw new Error(
      "Non-loopback plaintext Orca endpoint or relay URL requires explicit allowInsecureRemote confirmation",
    );
  }

  return {
    endpoint: normalizedEndpoint,
    endpointKind,
    hostPublicKeyB64: rawPubKey,
    hostPublicKeyBytes,
    hostKeyFingerprint,
    deviceToken,
    ...(scope ? { scope } : {}),
    ...(host ? { host } : {}),
    ...(installationIdPrefix ? { installationIdPrefix } : {}),
    hasRelay,
    ...(relay ? { relay } : {}),
    requiresInsecureRemoteConfirm,
  };
}

export function validateOrcaPairingCredentials(raw: unknown): OrcaPairingCredentials {
  if (!isPlainObject(raw)) {
    throw new Error("Invalid orca-pairing.json format");
  }
  if (raw.version !== 1 || raw.v !== 2 || raw.v2Latched !== true) {
    throw new Error("Unsupported or non-v2-latched orca-pairing.json");
  }
  const endpointRaw = typeof raw.endpoint === "string" ? raw.endpoint : "";
  const endpoint = validateBridgeWsUrl(endpointRaw, {
    label: "Orca pairing endpoint",
    allowInsecureRemote: true,
  });
  const hostPublicKeyB64 = typeof raw.hostPublicKeyB64 === "string" ? raw.hostPublicKeyB64 : "";
  const hostPubBytes = decodeCanonicalBase64(hostPublicKeyB64, 32);
  if (!hostPubBytes || isAllZeroBytes(hostPubBytes)) {
    throw new Error("Invalid hostPublicKeyB64 in orca-pairing.json");
  }
  const hostKeyFingerprint = formatOrcaHostKeyFingerprint(hostPubBytes);
  const authKind = raw.authKind === "device-key" ? "device-key" : raw.authKind === "token" ? "token" : null;
  if (!authKind) {
    throw new Error("Invalid authKind in orca-pairing.json");
  }
  if (authKind === "device-key") {
    const validDeviceId =
      typeof raw.deviceId === "string" &&
      raw.deviceId.length >= 1 &&
      raw.deviceId.length <= 128 &&
      !CONTROL_CHARS_RE.test(raw.deviceId);
    const pubBytes = decodeCanonicalBase64(raw.deviceEd25519PublicKeyB64, 32);
    const privBytes = decodeCanonicalBase64(raw.deviceEd25519PrivateKeyB64, 32);
    if (!validDeviceId || !pubBytes || !privBytes) {
      throw new Error("Incomplete device-key credentials in orca-pairing.json");
    }
    let derivedPubB64: string;
    try {
      derivedPubB64 = deriveOrcaEd25519PublicKeyB64(raw.deviceEd25519PrivateKeyB64 as string);
    } catch {
      throw new Error("Invalid Ed25519 private key seed in orca-pairing.json");
    }
    const derivedPubBytes = decodeCanonicalBase64(derivedPubB64, 32);
    if (!derivedPubBytes || !crypto.timingSafeEqual(derivedPubBytes, pubBytes)) {
      throw new Error("deviceEd25519PublicKeyB64 does not match private key seed in orca-pairing.json");
    }
  } else if (typeof raw.deviceToken !== "string" || !raw.deviceToken) {
    throw new Error("Missing deviceToken in token-mode orca-pairing.json");
  }

  const preferredCipher: OrcaCipherSuite =
    raw.preferredCipher === "aes-256-gcm" ? "aes-256-gcm" : "xsalsa20-poly1305";

  return {
    version: 1,
    v: 2,
    endpoint,
    endpointKind: classifyOrcaEndpointKind(endpoint),
    hostPublicKeyB64,
    hostKeyFingerprint,
    authKind,
    ...(typeof raw.deviceId === "string" && raw.deviceId ? { deviceId: raw.deviceId } : {}),
    ...(typeof raw.credentialRevision === "number" ? { credentialRevision: raw.credentialRevision } : {}),
    ...(authKind === "device-key" && typeof raw.deviceEd25519PublicKeyB64 === "string"
      ? { deviceEd25519PublicKeyB64: raw.deviceEd25519PublicKeyB64 }
      : {}),
    ...(authKind === "device-key" && typeof raw.deviceEd25519PrivateKeyB64 === "string"
      ? { deviceEd25519PrivateKeyB64: raw.deviceEd25519PrivateKeyB64 }
      : {}),
    // Drop any residual deviceToken in device-key mode.
    ...(authKind === "token" && typeof raw.deviceToken === "string" && raw.deviceToken ? { deviceToken: raw.deviceToken } : {}),
    ...(typeof raw.scope === "string" && raw.scope ? { scope: raw.scope } : {}),
    ...(typeof raw.installationId === "string" && raw.installationId
      ? { installationId: raw.installationId }
      : {}),
    ...(typeof raw.machineBinding === "string" && raw.machineBinding
      ? { machineBinding: raw.machineBinding }
      : {}),
    hasRelay: raw.hasRelay === true,
    ...(typeof raw.relayHostId === "string" && raw.relayHostId ? { relayHostId: raw.relayHostId } : {}),
    ...(typeof raw.relayUrl === "string" && raw.relayUrl ? { relayUrl: raw.relayUrl } : {}),
    ...(typeof raw.relayInviteToken === "string" && raw.relayInviteToken
      ? { relayInviteToken: raw.relayInviteToken }
      : {}),
    ...(typeof raw.relayInviteExpiresAt === "number" ? { relayInviteExpiresAt: raw.relayInviteExpiresAt } : {}),
    preferredCipher,
    v2Latched: true,
    pairedAt: typeof raw.pairedAt === "number" ? raw.pairedAt : Date.now(),
    updatedAt: typeof raw.updatedAt === "number" ? raw.updatedAt : Date.now(),
  };
}

export function hasOrcaPairingCredentials(dataDir: string): boolean {
  return fs.existsSync(getOrcaPairingFilePath(dataDir));
}

export function readOrcaPairingCredentials(dataDir: string): OrcaPairingCredentials | null {
  const fp = getOrcaPairingFilePath(dataDir);
  if (!fs.existsSync(fp)) return null;
  const raw = JSON.parse(fs.readFileSync(fp, "utf8")) as unknown;
  return validateOrcaPairingCredentials(raw);
}

export function saveOrcaPairingCredentials(
  dataDir: string,
  creds: OrcaPairingCredentials,
): OrcaPairingCredentials {
  const validated = validateOrcaPairingCredentials(creds);
  writeJsonAtomic(getOrcaPairingFilePath(dataDir), validated, 0o600);
  return validated;
}

export function deleteOrcaPairingCredentials(dataDir: string): boolean {
  const fp = getOrcaPairingFilePath(dataDir);
  if (!fs.existsSync(fp)) return false;
  fs.unlinkSync(fp);
  return true;
}

export function readOrcaPairingFileHash(dataDir: string): string {
  const fp = getOrcaPairingFilePath(dataDir);
  if (!fs.existsSync(fp)) return "";
  try {
    const content = fs.readFileSync(fp);
    return crypto.createHash("sha256").update(content).digest("hex");
  } catch {
    return "";
  }
}

export function toPublicOrcaPairingStatus(
  creds: OrcaPairingCredentials | null,
): PublicOrcaPairingStatus {
  if (!creds) {
    return { paired: false };
  }
  return {
    paired: true,
    authKind: creds.authKind,
    endpoint: creds.endpoint,
    endpointKind: creds.endpointKind,
    hostKeyFingerprint: creds.hostKeyFingerprint,
    ...(creds.scope ? { scope: creds.scope } : {}),
    hasRelay: creds.hasRelay,
    ...(creds.installationId ? { installationIdPrefix: creds.installationId.slice(0, 8) } : {}),
    ...(creds.deviceId ? { deviceId: creds.deviceId } : {}),
    preferredCipher: creds.preferredCipher,
    pairedAt: creds.pairedAt,
    updatedAt: creds.updatedAt,
  };
}

export function extractOrcaSecrets(creds: OrcaPairingCredentials | null): string[] {
  if (!creds) return [];
  const out: string[] = [];
  if (creds.deviceToken) out.push(creds.deviceToken);
  if (creds.deviceEd25519PrivateKeyB64) out.push(creds.deviceEd25519PrivateKeyB64);
  if (creds.relayInviteToken) out.push(creds.relayInviteToken);
  return out;
}

export async function runOrcaPairingHandshake(
  parsed: OrcaParsedPairing,
  options: {
    allowInsecureRemote?: boolean;
    deviceLabel?: string;
    timeoutMs?: number;
    webSocketFactory?: OrcaWebSocketFactory;
  } = {},
): Promise<OrcaPairingCredentials> {
  const timeoutMs = options.timeoutMs ?? 10_000;
  const deadline = Date.now() + timeoutMs;
  const remainingMs = () => {
    const left = deadline - Date.now();
    if (left <= 0) throw new Error("Orca pairing handshake exceeded total timeout budget");
    return left;
  };
  const transport = new OrcaTransport({
    endpoint: parsed.endpoint,
    pinnedHostPublicKeyB64: parsed.hostPublicKeyB64,
    auth: { authKind: "token", deviceToken: parsed.deviceToken },
    allowInsecureRemote: options.allowInsecureRemote,
    autoReconnect: false,
    handshakeTimeoutMs: timeoutMs,
    webSocketFactory: options.webSocketFactory,
  });

  try {
    const status: OrcaStatusResult | null = await transport.connect(remainingMs());
    const caps = new Set(status?.capabilities ?? []);
    const now = Date.now();
    const base: Omit<OrcaPairingCredentials, "authKind"> = {
      version: 1,
      v: 2,
      endpoint: parsed.endpoint,
      endpointKind: classifyOrcaEndpointKind(parsed.endpoint),
      hostPublicKeyB64: parsed.hostPublicKeyB64,
      hostKeyFingerprint: parsed.hostKeyFingerprint,
      ...(parsed.scope ? { scope: parsed.scope } : {}),
      ...(parsed.host?.installationId ? { installationId: parsed.host.installationId } : {}),
      ...(parsed.host?.machineBinding ? { machineBinding: parsed.host.machineBinding } : {}),
      hasRelay: parsed.hasRelay,
      ...(parsed.relay?.hostId ? { relayHostId: parsed.relay.hostId } : {}),
      ...(parsed.relay?.url ? { relayUrl: parsed.relay.url } : {}),
      ...(parsed.relay?.inviteExpiresAt !== undefined
        ? { relayInviteExpiresAt: parsed.relay.inviteExpiresAt }
        : {}),
      preferredCipher: caps.has("pairing.e2ee-v2-aes256gcm.v1")
        ? "aes-256-gcm"
        : "xsalsa20-poly1305",
      v2Latched: true,
      pairedAt: now,
      updatedAt: now,
    };

    if (caps.has("pairing.device-key.v1") && transport.activeTranscriptHash) {
      const keyPair = generateOrcaDeviceEd25519KeyPair();
      const proof = signOrcaDeviceProof("register", transport.activeTranscriptHash, keyPair.privateKeyB64);
      const reg = await transport.call<{ deviceId: string; credentialRevision?: number }>(
        "pairing.registerDeviceKey",
        {
          devicePublicKeyB64: keyPair.publicKeyB64,
          deviceProofB64: proof,
          deviceLabel: options.deviceLabel ?? "Kiteon Mobile Cockpit",
        },
        { timeoutMs: Math.min(6_000, remainingMs()) },
      );
      if (!reg?.deviceId) {
        throw new Error("Orca pairing.registerDeviceKey did not return deviceId");
      }
      return {
        ...base,
        authKind: "device-key",
        deviceId: reg.deviceId,
        credentialRevision: reg.credentialRevision ?? 0,
        deviceEd25519PublicKeyB64: keyPair.publicKeyB64,
        deviceEd25519PrivateKeyB64: keyPair.privateKeyB64,
      };
    }

    if (caps.has("pairing.ticket-exchange.v1")) {
      const exchanged = await transport.call<{ deviceToken?: string; token?: string }>(
        "pairing.exchangeTicket",
        {},
        { timeoutMs: Math.min(6_000, remainingMs()) },
      );
      const nextToken = exchanged?.deviceToken || exchanged?.token;
      if (nextToken) {
        return { ...base, authKind: "token", deviceToken: nextToken };
      }
    }

    return { ...base, authKind: "token", deviceToken: parsed.deviceToken };
  } finally {
    transport.close();
  }
}
