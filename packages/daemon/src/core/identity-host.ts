import {
  buildPairingUri,
  computePairingTokenId,
  PROTOCOL_VERSION,
  randomBytes,
  timingSafeEqualBytes,
  toBase64Url,
  verifyPairingProof,
} from "@kiteon/protocol";
import { IdentityAndTrustStore } from "../store/event-journal.js";

export interface IssuedPairingToken {
  token: string;
  tokenId: string;
  expiresAt: number;
  buildUri(wsUrl: string, relayUrl?: string): string;
}

export interface KiteonDaemonIdentityHost {
  readonly identityStore: IdentityAndTrustStore;
  issuePairingToken(ttlMs?: number): IssuedPairingToken;
  hasValidPairingTokenId(candidateTokenId: string): boolean;
  verifyAndConsumePairingProof(
    candidateTokenId: string,
    transcriptHash: Uint8Array,
    proofBytes: Uint8Array,
  ): boolean;
}

const MAX_ACTIVE_PAIRING_TOKENS = 32;

/**
 * Shared Ed25519 host identity, paired-client trust store, and single-use
 * HMAC-bound pairing token issuer. Decoupled from the execution backend so
 * switching between native ACP (`--backend acp`) and external bridges
 * (`--backend paseo`) preserves the host identity, paired devices, and
 * blind-relay channel ID without re-pairing.
 */
export class DaemonIdentityHost implements KiteonDaemonIdentityHost {
  readonly identityStore: IdentityAndTrustStore;
  // Keyed by canonical base64url(pairingTokenId); stores raw 32B secret token for HMAC verification
  private readonly pairingTokens = new Map<string, { rawToken: Uint8Array; expiresAt: number }>();

  constructor(dataDir: string, daemonName = "Kiteon Host") {
    this.identityStore = new IdentityAndTrustStore(dataDir, daemonName);
  }

  issuePairingToken(ttlMs = 5 * 60_000): IssuedPairingToken {
    if (!Number.isFinite(ttlMs) || ttlMs <= 0) {
      throw new Error(`Invalid pairing token TTL: ${String(ttlMs)}`);
    }
    this.pruneExpiredTokens();
    while (this.pairingTokens.size >= MAX_ACTIVE_PAIRING_TOKENS) {
      const oldestKey = this.pairingTokens.keys().next().value;
      if (oldestKey === undefined) break;
      const oldest = this.pairingTokens.get(oldestKey);
      oldest?.rawToken.fill(0);
      this.pairingTokens.delete(oldestKey);
    }
    const rawToken = randomBytes(32);
    const token = toBase64Url(rawToken);
    const tokenId = toBase64Url(computePairingTokenId(rawToken));
    const expiresAt = Date.now() + ttlMs;
    this.pairingTokens.set(tokenId, { rawToken, expiresAt });

    return {
      token,
      tokenId,
      expiresAt,
      buildUri: (wsUrl: string, relayUrl?: string) =>
        buildPairingUri({
          v: PROTOCOL_VERSION,
          url: wsUrl,
          daemonIdentityPub: this.identityStore.identityPublicKeyBase64Url,
          pairingToken: token,
          daemonName: this.identityStore.daemonName,
          ...(relayUrl ? { relayUrl } : {}),
        }),
    };
  }

  hasValidPairingTokenId(candidateTokenId: string): boolean {
    return this.findMatchingTokenIdKey(candidateTokenId) !== null;
  }

  verifyAndConsumePairingProof(
    candidateTokenId: string,
    transcriptHash: Uint8Array,
    proofBytes: Uint8Array,
  ): boolean {
    const matchedKey = this.findMatchingTokenIdKey(candidateTokenId);
    if (!matchedKey) return false;
    const entry = this.pairingTokens.get(matchedKey);
    if (!entry) return false;
    if (!verifyPairingProof(entry.rawToken, transcriptHash, proofBytes)) {
      return false;
    }
    // Consume atomically and wipe raw secret bytes after valid HMAC proof bound to transcript
    entry.rawToken.fill(0);
    this.pairingTokens.delete(matchedKey);
    return true;
  }

  private findMatchingTokenIdKey(candidateTokenId: string): string | null {
    this.pruneExpiredTokens();
    const candBuf = Buffer.from(candidateTokenId, "utf8");
    let matched: string | null = null;
    for (const key of this.pairingTokens.keys()) {
      const keyBuf = Buffer.from(key, "utf8");
      if (keyBuf.length === candBuf.length && timingSafeEqualBytes(keyBuf, candBuf)) {
        matched = key;
      }
    }
    return matched;
  }

  private pruneExpiredTokens(): void {
    const now = Date.now();
    for (const [key, entry] of this.pairingTokens.entries()) {
      if (!Number.isFinite(entry.expiresAt) || entry.expiresAt <= now) {
        entry.rawToken.fill(0);
        this.pairingTokens.delete(key);
      }
    }
  }
}
