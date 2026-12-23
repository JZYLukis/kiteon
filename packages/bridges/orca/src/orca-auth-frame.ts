import crypto from "node:crypto";
import { shouldIncludeCapabilitiesInAuthFrame } from "./orca-capabilities.js";
import { OrcaDerivedKeys, signOrcaDeviceProof } from "./orca-e2ee-v2.js";
import { OrcaTransportAuthConfig, OrcaTransportError } from "./orca-rpc-helpers.js";
import { isExactRecord, OrcaTransportKind } from "./orca-types.js";

export function verifyOrcaAuthenticatedTranscript(
  msg: Record<string, unknown>,
  expectedTranscriptHashB64: string,
): boolean {
  const expectedHashBuf = Buffer.from(expectedTranscriptHashB64, "utf8");
  const receivedHashBuf =
    typeof msg.transcriptHashB64 === "string" ? Buffer.from(msg.transcriptHashB64, "utf8") : Buffer.alloc(0);
  return (
    isExactRecord(msg, ["type", "v", "transcriptHashB64"]) &&
    expectedHashBuf.byteLength === receivedHashBuf.byteLength &&
    crypto.timingSafeEqual(expectedHashBuf, receivedHashBuf)
  );
}

export function buildOrcaAuthFrame(params: {
  keys: OrcaDerivedKeys;
  auth: OrcaTransportAuthConfig;
  clientCapabilities: readonly string[];
  transportKind: OrcaTransportKind;
}): Record<string, unknown> {
  const { keys, auth, clientCapabilities, transportKind } = params;
  const includeCaps = shouldIncludeCapabilitiesInAuthFrame({
    clientCapabilities,
    authKind: auth.authKind,
    isRelay: transportKind === "relay",
  });
  if (auth.authKind === "device-key") {
    if (!auth.deviceId || !auth.deviceEd25519PrivateKeyB64) {
      throw new OrcaTransportError("auth_failed", "Missing device-key credentials for Orca auth");
    }
    let proof: string;
    try {
      proof = signOrcaDeviceProof("auth", keys.transcriptHash, auth.deviceEd25519PrivateKeyB64);
    } catch (err) {
      throw new OrcaTransportError(
        "auth_failed",
        `Invalid device-key credential (${err instanceof Error ? err.message : String(err)})`,
      );
    }
    // MUST omit deviceToken in device-key mode
    return {
      type: "e2ee_auth",
      v: 2,
      transcriptHashB64: keys.transcriptHashB64,
      deviceId: auth.deviceId,
      deviceProofB64: proof,
      ...(includeCaps ? { clientCapabilities: [...clientCapabilities] } : {}),
    };
  }
  if (!auth.deviceToken) {
    throw new OrcaTransportError("auth_failed", "Missing deviceToken for Orca auth");
  }
  return {
    type: "e2ee_auth",
    v: 2,
    transcriptHashB64: keys.transcriptHashB64,
    deviceToken: auth.deviceToken,
    ...(includeCaps ? { clientCapabilities: [...clientCapabilities] } : {}),
  };
}
