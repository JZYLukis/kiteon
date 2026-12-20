import { createBridgeError } from "@kiteon/bridge-sdk";
import type { RawData } from "ws";
import { isPlainObject, OrcaAuthKind, OrcaCipherSuite, OrcaStatusResult, OrcaTransportKind } from "./orca-types.js";

export type OrcaTransportState =
  | "idle"
  | "connecting"
  | "handshaking"
  | "authenticated"
  | "reconnecting"
  | "auth_failed"
  | "closed";

export interface OrcaTransportAuthConfig {
  authKind: OrcaAuthKind;
  deviceToken?: string;
  deviceId?: string;
  deviceEd25519PrivateKeyB64?: string;
}

export interface OrcaWebSocketLike {
  send(data: string | Uint8Array): void;
  close(code?: number, reason?: string): void;
  on(event: "open", listener: () => void): unknown;
  on(event: "message", listener: (data: RawData, isBinary: boolean) => void): unknown;
  on(event: "close", listener: (code: number, reason: Buffer) => void): unknown;
  on(event: "error", listener: (err: Error) => void): unknown;
  _socket?: { setNoDelay?: (noDelay: boolean) => void };
}

export type OrcaWebSocketFactory = (
  url: string,
  options: { perMessageDeflate: false; maxPayload: number; handshakeTimeout: number },
) => OrcaWebSocketLike;

export interface OrcaRpcCallOptions {
  timeoutMs?: number;
}

export interface OrcaSubscribeOptions {
  unsubscribeMethod?: string;
  unsubscribeParams?: (subscriptionId: string) => Record<string, unknown>;
  firstFrameTimeoutMs?: number;
  onEnded?: (err?: OrcaTransportError) => void;
}

export interface OrcaSubscriptionHandle {
  readonly subscriptionId: string;
  readonly closed?: boolean;
  unsubscribe(): Promise<void>;
}

export class OrcaTransportError extends Error {
  readonly code: string;
  readonly retryable: boolean;
  readonly isRpcError: boolean;
  readonly data?: unknown;

  constructor(code: string, message: string, retryable = false, isRpcError = false, data?: unknown) {
    super(message);
    this.code = code;
    this.retryable = retryable;
    this.isRpcError = isRpcError;
    if (data !== undefined) this.data = data;
  }
}

export interface OrcaTransportOptions {
  endpoint: string;
  pinnedHostPublicKeyB64: string;
  auth: OrcaTransportAuthConfig;
  transportKind?: OrcaTransportKind;
  relayHostId?: string;
  allowInsecureRemote?: boolean;
  preferredCipher?: OrcaCipherSuite;
  clientCapabilities?: string[];
  autoReconnect?: boolean;
  watchdogIdleMs?: number;
  watchdogProbeTimeoutMs?: number;
  handshakeTimeoutMs?: number;
  webSocketFactory?: OrcaWebSocketFactory;
  onAuthenticated?: (status: OrcaStatusResult | null, cipher: OrcaCipherSuite) => void;
  onDisconnected?: (reason: string, authFailed: boolean, code?: string) => void;
  onEvent?: (method: string, params: unknown) => void;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}

export function rawDataToInput(data: RawData, isBinary: boolean): string | Uint8Array {
  if (!isBinary) {
    if (typeof data === "string") return data;
    if (Buffer.isBuffer(data)) return data.toString("utf8");
    return (Array.isArray(data) ? Buffer.concat(data) : Buffer.from(data)).toString("utf8");
  }
  if (Buffer.isBuffer(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
  if (Array.isArray(data)) {
    const merged = Buffer.concat(data);
    return new Uint8Array(merged.buffer, merged.byteOffset, merged.byteLength);
  }
  return new Uint8Array(data);
}

const PERMISSION_STALE_RE = /stale|conflict|revision|already|resolved|closed|not[_\s-]?found|gone|expired/i;

export interface AssertOrcaMutationOptions {
  defaultCode?: string;
  allowedPrefix?: string;
  permission?: boolean;
  label?: string;
}

/**
 * Validates Orca mutation RPC return envelopes. Real `stablyai/orca` returns
 * `{ ok: false, refusal: { code, message } }` inside a successful JSON-RPC envelope
 * for CAS conflicts, closed sessions, invalid states, and unknown operations.
 */
export function assertOrcaMutationAccepted(
  method: string,
  rawResult: unknown,
  opts: AssertOrcaMutationOptions = {},
): void {
  if (!isPlainObject(rawResult) || rawResult.ok !== false) return;
  const refusal = isPlainObject(rawResult.refusal) ? rawResult.refusal : undefined;
  const defaultCode = opts.defaultCode ?? "ORCA_MUTATION_REFUSED";
  const rawCode =
    typeof refusal?.code === "string" && refusal.code.trim().length > 0
      ? refusal.code.trim()
      : defaultCode;
  const label = opts.label ? ` ${opts.label}` : "";
  const safeMsg =
    typeof refusal?.message === "string" && refusal.message.trim().length > 0
      ? refusal.message.slice(0, 240)
      : `Orca host refused ${method}${label} (${rawCode})`;

  let code = defaultCode;
  if (rawCode === "agent_session_operation_unknown") {
    code = "agent_session_operation_unknown";
  } else if (
    opts.permission &&
    (PERMISSION_STALE_RE.test(rawCode) || PERMISSION_STALE_RE.test(safeMsg))
  ) {
    code = "PERMISSION_STALE";
  } else if (
    rawCode.startsWith("agent_session_") ||
    (opts.allowedPrefix && rawCode.startsWith(opts.allowedPrefix))
  ) {
    code = rawCode;
  }

  const err = createBridgeError(code, safeMsg) as Error & { isRpcError?: boolean };
  err.isRpcError = true;
  throw err;
}

export function formatOrcaErrorForLog(err: unknown): string {
  if (err instanceof OrcaTransportError) {
    return `${err.code}: ${err.message}`;
  }
  const code = (err as { code?: unknown } | null)?.code;
  const msg = err instanceof Error ? err.message : String(err);
  return typeof code === "string" && code.length > 0 ? `${code}: ${msg}` : msg;
}

export function mapOrcaBridgeError(err: unknown): Error {
  if (err instanceof OrcaTransportError) {
    if (err.code === "RPC_TIMEOUT") {
      return createBridgeError("RPC_TIMEOUT", err.message || "Orca RPC request timed out");
    }
    if (err.code === "ORCA_RECONNECTING" || err.code === "closed") {
      return createBridgeError(
        "ORCA_RECONNECTING",
        "Orca bridge is briefly re-syncing; please retry shortly",
      );
    }
    const mapped = createBridgeError(err.code, err.message) as Error & { isRpcError?: boolean };
    if (err.isRpcError) mapped.isRpcError = true;
    return mapped;
  }
  return err instanceof Error ? err : new Error(String(err));
}
