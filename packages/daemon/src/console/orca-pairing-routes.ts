import crypto from "node:crypto";
import { isLoopbackHostname } from "@kiteon/bridge-sdk";
import { DaemonHub } from "../runtime/daemon-hub.js";
import { LocalOrcaCliError } from "../runtime/orca-local-cli-pair.js";
import { timingSafeStringEqual } from "./security.js";

const MAX_PENDING_ORCA_PREVIEWS = 8;
const ORCA_PREVIEW_TTL_MS = 120_000;
const MAX_PAIRING_INPUT_BYTES = 48 * 1024;

interface PendingOrcaPreview {
  consoleSid: string;
  parsed: unknown;
  hostKeyFingerprint: string;
  hostPublicKeyB64: string;
  requiresInsecureRemoteConfirm: boolean;
  expiresAt: number;
}

export interface OrcaPairingRouteResult {
  status: number;
  body: Record<string, unknown>;
}

/**
 * In-memory, session-bound two-step Orca pairing route handler.
 *
 * Security invariants (Ruling 2):
 * - `/api/orca/pair/preview` performs ZERO network I/O and immediately scrubs secrets.
 * - Preview tokens are CSPRNG, TTL 120s, capped at 8, bound to `consoleSid`, and never persisted.
 * - `/api/orca/pair/confirm` requires exact `consoleSid` + `expectedFingerprint` + single-use consumption.
 */
export class OrcaPairingRouteHandler {
  private readonly hub: DaemonHub;
  private readonly previews = new Map<string, PendingOrcaPreview>();
  private pairingOpInFlight = false;

  constructor(hub: DaemonHub) {
    this.hub = hub;
  }

  clear(): void {
    this.previews.clear();
  }

  private pruneExpired(now = Date.now()): void {
    for (const [token, entry] of this.previews.entries()) {
      if (entry.expiresAt <= now) {
        this.previews.delete(token);
      }
    }
  }

  private findAndVerifyPreview(
    previewToken: string,
    consoleSid: string,
    expectedFingerprint: string,
    allowInsecureRemote: boolean,
  ): { ok: true; entry: PendingOrcaPreview; key: string } | { ok: false; status: number; error: string } {
    this.pruneExpired();
    if (!previewToken || previewToken.length > 128) {
      return { ok: false, status: 400, error: "Invalid previewToken" };
    }
    let matchedKey: string | null = null;
    for (const key of this.previews.keys()) {
      if (timingSafeStringEqual(key, previewToken)) {
        matchedKey = key;
      }
    }
    if (!matchedKey) {
      return { ok: false, status: 400, error: "Pairing preview expired or already used" };
    }
    const entry = this.previews.get(matchedKey)!;
    if (!timingSafeStringEqual(entry.consoleSid, consoleSid)) {
      return { ok: false, status: 403, error: "Pairing preview does not belong to this console session" };
    }
    if (!expectedFingerprint || expectedFingerprint.trim().toUpperCase() !== entry.hostKeyFingerprint) {
      return { ok: false, status: 400, error: "Host key fingerprint confirmation mismatch" };
    }
    if (entry.requiresInsecureRemoteConfirm && !allowInsecureRemote) {
      return {
        ok: false,
        status: 400,
        error: "Non-loopback plaintext Orca endpoint or relay URL requires explicit allowInsecureRemote confirmation",
      };
    }
    return { ok: true, entry, key: matchedKey };
  }

  async handle(
    pathname: string,
    body: Record<string, unknown>,
    consoleSid: string,
  ): Promise<OrcaPairingRouteResult | null> {
    if (pathname === "/api/orca/pair/preview") {
      return this.handlePreview(body, consoleSid);
    }
    if (pathname === "/api/orca/pair/confirm") {
      return this.handleConfirm(body, consoleSid);
    }
    if (pathname === "/api/orca/pair/local-cli") {
      return this.handleLocalCliPair(body);
    }
    if (pathname === "/api/orca/unpair") {
      return this.handleUnpair(body);
    }
    return null;
  }

  private async handleLocalCliPair(body: Record<string, unknown>): Promise<OrcaPairingRouteResult> {
    const rawMode = body.mode;
    if (rawMode !== undefined && rawMode !== "merge" && rawMode !== "replace") {
      return { status: 400, body: { ok: false, error: "Invalid mode (expected 'merge' or 'replace')" } };
    }
    const mode: "merge" | "replace" = rawMode === "replace" ? "replace" : "merge";

    if (this.pairingOpInFlight) {
      return {
        status: 409,
        body: {
          ok: false,
          code: "ORCA_PAIR_IN_PROGRESS",
          error: "Another Orca pairing operation is already in progress. Please wait and retry.",
        },
      };
    }

    this.pairingOpInFlight = true;
    try {
      const mod = await this.hub.loadOrcaModule();
      const offer = await this.hub.fetchLocalOrcaOffer((rawInput, opts) =>
        mod.parseOrcaPairingInput(rawInput, opts),
      );
      if (offer.pairingUrl) {
        this.hub.logHub.addRedactedSecret(offer.pairingUrl.trim());
      }
      const parsed = (offer.parsed ?? {}) as {
        endpoint?: string;
        endpointKind?: string;
        hostKeyFingerprint?: string;
        deviceToken?: string;
        relay?: { inviteToken?: string };
        requiresInsecureRemoteConfirm?: boolean;
      };
      if (parsed.deviceToken) this.hub.logHub.addRedactedSecret(parsed.deviceToken);
      if (parsed.relay?.inviteToken) this.hub.logHub.addRedactedSecret(parsed.relay.inviteToken);

      const endpoint = typeof parsed.endpoint === "string" ? parsed.endpoint.trim() : offer.endpoint;
      let endpointUrl: URL;
      try {
        endpointUrl = new URL(endpoint);
      } catch {
        return {
          status: 400,
          body: {
            ok: false,
            code: "ORCA_PAIR_INVALID_OUTPUT",
            error: "Local Orca CLI returned an invalid endpoint URL.",
          },
        };
      }
      if (!isLoopbackHostname(endpointUrl.hostname) || parsed.requiresInsecureRemoteConfirm === true) {
        return {
          status: 400,
          body: {
            ok: false,
            code: "ORCA_PAIR_NON_LOOPBACK",
            error:
              "Local Orca CLI returned a non-loopback endpoint. Automatic trust was refused; please use the manual pairing flow to verify the host key fingerprint.",
          },
        };
      }

      const result = await this.hub.confirmOrcaPairingSerialized(offer.parsed, {
        allowInsecureRemote: false,
        enabledBackendsMode: mode,
      });
      const status = await this.hub.getStatusSnapshot();
      const pairingFingerprint =
        typeof parsed.hostKeyFingerprint === "string"
          ? parsed.hostKeyFingerprint
          : typeof result.pairing.hostKeyFingerprint === "string"
            ? result.pairing.hostKeyFingerprint
            : undefined;
      return {
        status: 200,
        body: {
          ok: true,
          endpoint,
          ...(pairingFingerprint ? { fingerprint: pairingFingerprint } : {}),
          status,
        },
      };
    } catch (err) {
      if (err instanceof LocalOrcaCliError) {
        return {
          status: 400,
          body: {
            ok: false,
            code: err.code,
            error: this.hub.logHub.redactText(err.message),
          },
        };
      }
      return {
        status: 400,
        body: {
          ok: false,
          error: this.hub.logHub.redactText(err instanceof Error ? err.message : String(err)),
        },
      };
    } finally {
      this.pairingOpInFlight = false;
    }
  }

  private async handlePreview(
    body: Record<string, unknown>,
    consoleSid: string,
  ): Promise<OrcaPairingRouteResult> {
    const pairingInput = typeof body.pairingInput === "string" ? body.pairingInput : "";
    if (!pairingInput.trim()) {
      return { status: 400, body: { ok: false, error: "pairingInput is required" } };
    }
    if (Buffer.byteLength(pairingInput, "utf8") > MAX_PAIRING_INPUT_BYTES) {
      return {
        status: 400,
        body: { ok: false, error: `Orca pairing input exceeds ${MAX_PAIRING_INPUT_BYTES} bytes limit` },
      };
    }
    // Scrub raw input immediately after length guard, before any parsing or error logging (P2-3).
    this.hub.logHub.addRedactedSecret(pairingInput.trim());

    const allowInsecureRemote = body.allowInsecureRemote === true;
    const mod = await this.hub.loadOrcaModule();
    const parsed = mod.parseOrcaPairingInput(pairingInput, {
      allowInsecureRemote,
    }) as {
      endpoint: string;
      endpointKind: string;
      hostPublicKeyB64: string;
      hostKeyFingerprint: string;
      deviceToken?: string;
      scope?: string;
      hasRelay: boolean;
      relay?: { inviteToken?: string };
      installationIdPrefix?: string;
      requiresInsecureRemoteConfirm: boolean;
    };

    if (parsed.deviceToken) this.hub.logHub.addRedactedSecret(parsed.deviceToken);
    if (parsed.relay?.inviteToken) this.hub.logHub.addRedactedSecret(parsed.relay.inviteToken);

    const existing = this.hub.getOrcaPairingStatus();
    const existingHostKeyChanged = Boolean(
      existing.paired &&
        typeof existing.hostKeyFingerprint === "string" &&
        existing.hostKeyFingerprint !== parsed.hostKeyFingerprint,
    );

    this.pruneExpired();
    while (this.previews.size >= MAX_PENDING_ORCA_PREVIEWS) {
      const oldest = this.previews.keys().next().value;
      if (oldest === undefined) break;
      this.previews.delete(oldest);
    }

    const previewToken = crypto.randomBytes(24).toString("base64url");
    const expiresAt = Date.now() + ORCA_PREVIEW_TTL_MS;
    this.previews.set(previewToken, {
      consoleSid,
      parsed,
      hostKeyFingerprint: parsed.hostKeyFingerprint,
      hostPublicKeyB64: parsed.hostPublicKeyB64,
      requiresInsecureRemoteConfirm: parsed.requiresInsecureRemoteConfirm,
      expiresAt,
    });

    return {
      status: 200,
      body: {
        ok: true,
        preview: {
          previewToken,
          endpoint: parsed.endpoint,
          endpointKind: parsed.endpointKind,
          hostKeyFingerprint: parsed.hostKeyFingerprint,
          ...(parsed.scope ? { scope: parsed.scope } : {}),
          hasRelay: parsed.hasRelay,
          ...(parsed.installationIdPrefix ? { installationIdPrefix: parsed.installationIdPrefix } : {}),
          existingHostKeyChanged,
          requiresInsecureRemoteConfirm: parsed.requiresInsecureRemoteConfirm,
          expiresAt,
        },
      },
    };
  }

  private async handleConfirm(
    body: Record<string, unknown>,
    consoleSid: string,
  ): Promise<OrcaPairingRouteResult> {
    const previewToken = typeof body.previewToken === "string" ? body.previewToken : "";
    const expectedFingerprint =
      typeof body.expectedFingerprint === "string" ? body.expectedFingerprint : "";
    const allowInsecureRemote = body.allowInsecureRemote === true;

    const verified = this.findAndVerifyPreview(
      previewToken,
      consoleSid,
      expectedFingerprint,
      allowInsecureRemote,
    );
    if (!verified.ok) {
      return {
        status: verified.status,
        body: { ok: false, error: verified.error, previewConsumed: false },
      };
    }

    if (this.pairingOpInFlight) {
      return {
        status: 409,
        body: {
          ok: false,
          code: "ORCA_PAIR_IN_PROGRESS",
          error: "Another Orca pairing operation is already in progress. Please wait and retry.",
          previewConsumed: false,
        },
      };
    }

    // Consume strictly once before network handshake (prevents replay / double-click).
    this.previews.delete(verified.key);
    this.pairingOpInFlight = true;

    try {
      const result = await this.hub.confirmOrcaPairingSerialized(verified.entry.parsed, {
        allowInsecureRemote,
      });
      const status = await this.hub.getStatusSnapshot();
      return {
        status: 200,
        body: { ok: true, pairing: result.pairing, config: result.config, status },
      };
    } catch (err) {
      return {
        status: 400,
        body: {
          ok: false,
          error: this.hub.logHub.redactText(err instanceof Error ? err.message : String(err)),
          previewConsumed: true,
        },
      };
    } finally {
      this.pairingOpInFlight = false;
    }
  }

  private async handleUnpair(body: Record<string, unknown>): Promise<OrcaPairingRouteResult> {
    const fallbackToAcp = body.fallbackToAcp === true;
    const result = await this.hub.unpairOrcaSerialized({ fallbackToAcp });
    const status = await this.hub.getStatusSnapshot();
    return {
      status: 200,
      body: { ok: true, unpaired: result.unpaired, pairing: result.pairing, config: result.config, status },
    };
  }
}
