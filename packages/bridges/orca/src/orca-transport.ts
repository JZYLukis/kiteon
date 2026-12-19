import crypto from "node:crypto";
import { validateBridgeWsUrl } from "@kiteon/bridge-sdk";
import WebSocket, { type RawData } from "ws";
import { OrcaE2EEV2Session, signOrcaDeviceProof } from "./orca-e2ee-v2.js";
import { isExactRecord, isPlainObject, OrcaAuthKind, OrcaCipherSuite, OrcaStatusResult } from "./orca-types.js";

export const ORCA_MAX_OUTBOUND_FRAME_BYTES = 1_048_576; // 1 MiB
export const ORCA_MAX_INBOUND_FRAME_BYTES = 8 * 1024 * 1024 + 64; // 8 MiB + 64 B
export const ORCA_HANDSHAKE_TIMEOUT_MS = 10_000;
export const ORCA_WATCHDOG_IDLE_MS = 20_000;
export const ORCA_WATCHDOG_PROBE_TIMEOUT_MS = 8_000;
export const ORCA_WATCHDOG_MAX_MISSES = 3;
export const ORCA_BACKOFF_SCHEDULE_MS = [500, 1_000, 2_000, 4_000, 8_000] as const;

export type OrcaTransportState = "idle" | "connecting" | "handshaking" | "authenticated" | "reconnecting" | "auth_failed" | "closed";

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

export interface OrcaSubscriptionHandle {
  subscriptionId: string;
  unsubscribe(): Promise<void>;
}

export class OrcaTransportError extends Error {
  readonly code: string;
  readonly retryable: boolean;
  constructor(code: string, message: string, retryable = false) {
    super(message);
    this.code = code;
    this.retryable = retryable;
  }
}

export interface OrcaTransportOptions {
  endpoint: string;
  pinnedHostPublicKeyB64: string;
  auth: OrcaTransportAuthConfig;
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

function rawDataToInput(data: RawData, isBinary: boolean): string | Uint8Array {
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

interface PendingRpc {
  resolve: (value: unknown) => void;
  reject: (err: Error) => void;
  timer: NodeJS.Timeout;
  method: string;
}

interface ActiveSubscription {
  id: string;
  onEvent: (event: unknown) => void;
  unsubscribeMethod?: string;
}

export class OrcaTransport {
  private endpoint: string;
  private readonly pinnedHostPublicKeyB64: string;
  private auth: OrcaTransportAuthConfig;
  private readonly allowInsecureRemote: boolean;
  private readonly autoReconnect: boolean;
  private readonly watchdogIdleMs: number;
  private readonly watchdogProbeTimeoutMs: number;
  private readonly handshakeTimeoutMs: number;
  private readonly webSocketFactory: OrcaWebSocketFactory;
  private readonly clientCapabilities: string[];
  private readonly onAuthenticated?: (status: OrcaStatusResult | null, cipher: OrcaCipherSuite) => void;
  private readonly onDisconnected?: (reason: string, authFailed: boolean, code?: string) => void;
  private readonly onEvent?: (method: string, params: unknown) => void;
  private readonly onLog?: (level: "info" | "warn" | "error", message: string) => void;

  private ws: OrcaWebSocketLike | null = null;
  private e2ee: OrcaE2EEV2Session | null = null;
  private state: OrcaTransportState = "idle";
  private authFailureCode: string | null = null;
  private cipherOfferAllowed = false;
  private retriedWithoutCiphers = false;
  private preferredCipher: OrcaCipherSuite = "xsalsa20-poly1305";
  private serverAdvertisedGcm = false;
  private lastStatus: OrcaStatusResult | null = null;
  private rpcSeq = 1;
  private pending = new Map<string, PendingRpc>();
  private subscriptions = new Map<string, ActiveSubscription>();
  private earlySubEvents = new Map<string, Array<{ ts: number; event: unknown }>>();
  private reconnectAttempt = 0;
  private reconnectTimer: NodeJS.Timeout | null = null;
  private healthyResetTimer: NodeJS.Timeout | null = null;
  private watchdogTimer: NodeJS.Timeout | null = null;
  private handshakeTimer: NodeJS.Timeout | null = null;
  private watchdogMisses = 0;
  private probeInFlight = false;
  private lastInboundActivityMs = Date.now();
  private closedByCaller = false;
  private offeredCiphersOnThisAttempt = false;
  private connectEpoch = 0;
  private pendingConnectAbort: ((err: Error) => void) | null = null;

  constructor(options: OrcaTransportOptions) {
    this.endpoint = validateBridgeWsUrl(options.endpoint, {
      label: "Orca WebSocket endpoint",
      allowInsecureRemote: Boolean(options.allowInsecureRemote),
    });
    this.pinnedHostPublicKeyB64 = options.pinnedHostPublicKeyB64;
    this.auth = { ...options.auth };
    this.allowInsecureRemote = Boolean(options.allowInsecureRemote);
    this.autoReconnect = options.autoReconnect !== false;
    this.watchdogIdleMs = options.watchdogIdleMs ?? ORCA_WATCHDOG_IDLE_MS;
    this.watchdogProbeTimeoutMs = options.watchdogProbeTimeoutMs ?? ORCA_WATCHDOG_PROBE_TIMEOUT_MS;
    this.handshakeTimeoutMs = options.handshakeTimeoutMs ?? ORCA_HANDSHAKE_TIMEOUT_MS;
    this.preferredCipher = options.preferredCipher ?? "xsalsa20-poly1305";
    if (this.preferredCipher === "aes-256-gcm") {
      this.serverAdvertisedGcm = true;
      this.cipherOfferAllowed = true;
    }
    this.clientCapabilities = options.clientCapabilities ?? [];
    this.onAuthenticated = options.onAuthenticated;
    this.onDisconnected = options.onDisconnected;
    this.onEvent = options.onEvent;
    this.onLog = options.onLog;
    this.webSocketFactory = options.webSocketFactory ?? ((url, opts) => new WebSocket(url, opts) as unknown as OrcaWebSocketLike);
  }

  get currentState(): OrcaTransportState { return this.state; }
  get activeCipher(): OrcaCipherSuite { return this.e2ee?.activeCipher ?? this.preferredCipher; }
  get lastErrorCode(): string | null { return this.authFailureCode; }
  get serverStatus(): OrcaStatusResult | null { return this.lastStatus; }
  get activeTranscriptHash(): Uint8Array | null { return this.e2ee?.derivedKeys?.transcriptHash ?? null; }

  updateEndpoint(nextEndpoint: string): void {
    this.endpoint = validateBridgeWsUrl(nextEndpoint, {
      label: "Orca WebSocket endpoint",
      allowInsecureRemote: this.allowInsecureRemote,
    });
  }

  updateAuth(nextAuth: OrcaTransportAuthConfig): void {
    this.auth = { ...nextAuth };
    // Preserve host key pinning / v2 downgrade latches; only reset credential failures.
    if (
      this.authFailureCode &&
      this.authFailureCode !== "host_key_mismatch" &&
      this.authFailureCode !== "downgrade_refused"
    ) {
      this.authFailureCode = null;
      this.state = "idle";
    }
  }

  async connect(timeoutMs = this.handshakeTimeoutMs): Promise<OrcaStatusResult | null> {
    if (this.state === "authenticated") return this.lastStatus;
    if (this.state === "auth_failed") {
      throw new OrcaTransportError(this.authFailureCode ?? "auth_failed", `Orca connection rejected (${this.authFailureCode ?? "auth_failed"})`);
    }
    this.closedByCaller = false;
    this.clearReconnectTimer();
    return this.openAttempt(timeoutMs);
  }

  private openAttempt(timeoutMs: number, isFallbackRetry = false, deadlineMs?: number): Promise<OrcaStatusResult | null> {
    const attemptEpoch = ++this.connectEpoch;
    const effectiveDeadlineMs = deadlineMs ?? Date.now() + timeoutMs;
    const effectiveTimeoutMs = isFallbackRetry ? Math.max(1, effectiveDeadlineMs - Date.now()) : timeoutMs;
    if (!isFallbackRetry) {
      this.pendingConnectAbort?.(new OrcaTransportError("connect_superseded", "Connection attempt superseded", true));
      this.pendingConnectAbort = null;
    }
    this.cleanupSocketOnly();
    this.state = this.reconnectAttempt > 0 ? "reconnecting" : "connecting";

    const offerCiphers: OrcaCipherSuite[] | undefined =
      this.cipherOfferAllowed && this.serverAdvertisedGcm && !this.retriedWithoutCiphers
        ? ["aes-256-gcm", "xsalsa20-poly1305"]
        : undefined;
    this.offeredCiphersOnThisAttempt = Boolean(offerCiphers);

    const session = new OrcaE2EEV2Session({
      pinnedHostPublicKeyB64: this.pinnedHostPublicKeyB64,
      transportKind: "direct",
      ...(offerCiphers ? { offerCiphers } : {}),
    });
    this.e2ee = session;

    return new Promise<OrcaStatusResult | null>((resolve, reject) => {
      let settled = false;
      const finishOk = (status: OrcaStatusResult | null) => {
        if (settled) return;
        settled = true;
        if (this.pendingConnectAbort === finishErr) this.pendingConnectAbort = null;
        this.clearHandshakeTimer();
        resolve(status);
      };
      const finishErr = (err: Error) => {
        if (settled) return;
        settled = true;
        if (this.pendingConnectAbort === finishErr) this.pendingConnectAbort = null;
        this.clearHandshakeTimer();
        reject(err);
      };
      this.pendingConnectAbort = finishErr;

      this.handshakeTimer = setTimeout(() => {
        if (attemptEpoch !== this.connectEpoch) return;
        this.ws?.close(4000, "Handshake timeout");
        finishErr(new OrcaTransportError("handshake_timeout", "Orca E2EE v2 handshake timed out", true));
      }, effectiveTimeoutMs);
      this.handshakeTimer.unref();

      let socket: OrcaWebSocketLike;
      try {
        socket = this.webSocketFactory(this.endpoint, {
          perMessageDeflate: false,
          maxPayload: ORCA_MAX_INBOUND_FRAME_BYTES,
          handshakeTimeout: Math.min(effectiveTimeoutMs, 10_000),
        });
      } catch (err) {
        finishErr(new OrcaTransportError("connect_failed", err instanceof Error ? err.message : String(err), true));
        return;
      }
      this.ws = socket;

      socket.on("open", () => {
        if (attemptEpoch !== this.connectEpoch) return;
        try { socket._socket?.setNoDelay?.(true); } catch { /* ignore */ }
        this.state = "handshaking";
        this.lastInboundActivityMs = Date.now();
        try { socket.send(JSON.stringify(session.pendingHello)); } catch (err) {
          try { socket.close(4004, "Hello send failed"); } catch { /* ignore */ }
          finishErr(err instanceof Error ? err : new Error(String(err)));
        }
      });

      socket.on("message", (raw: RawData, isBinary: boolean) => {
        if (attemptEpoch !== this.connectEpoch) return;
        this.handleIncomingFrame(session, socket, rawDataToInput(raw, isBinary), isBinary, attemptEpoch, finishOk, finishErr);
      });

      socket.on("error", (err: Error) => {
        if (attemptEpoch !== this.connectEpoch) return;
        this.onLog?.("warn", `Orca WebSocket error: ${err.message}`);
        if (!settled) finishErr(new OrcaTransportError("connect_error", err.message, true));
      });

      socket.on("close", (code: number, reasonBuf: Buffer) => {
        if (attemptEpoch !== this.connectEpoch) return;
        const reason = reasonBuf?.toString("utf8") || `code=${code}`;
        const wasAuth = this.state === "authenticated";
        const hadDerivedKeys = Boolean(session.derivedKeys);
        this.cleanupTimers();
        this.clearSubscriptions();
        this.probeInFlight = false;
        this.watchdogMisses = 0;
        this.ws = null;
        this.e2ee = null;
        this.rejectAllPending(new OrcaTransportError("ORCA_RECONNECTING", `Orca stream paused (${reason})`, true));

        // Single automatic fallback ONLY if host rejected ciphers in hello (before e2ee_ready / auth_failed).
        if (!wasAuth && this.state !== "auth_failed" && !hadDerivedKeys && code === 4001 && this.offeredCiphersOnThisAttempt && !this.retriedWithoutCiphers) {
          this.retriedWithoutCiphers = true;
          this.cipherOfferAllowed = false;
          this.serverAdvertisedGcm = false;
          this.preferredCipher = "xsalsa20-poly1305";
          const remainingBudgetMs = effectiveDeadlineMs - Date.now();
          if (remainingBudgetMs <= 0) {
            finishErr(new OrcaTransportError("handshake_timeout", "Orca E2EE v2 handshake timed out before cipher fallback", true));
            return;
          }
          this.onLog?.("info", "Orca rejected ciphers negotiation with 4001; falling back once to xsalsa20-poly1305");
          void this.openAttempt(remainingBudgetMs, true, effectiveDeadlineMs).then(finishOk, finishErr);
          return;
        }
        if (code === 4001 && this.state !== "auth_failed") {
          this.latchAuthFailure("auth_failed", `Orca closed connection with 4001 (${reason})`, false);
        }
        if (!settled) {
          finishErr(new OrcaTransportError(this.state === "auth_failed" ? (this.authFailureCode ?? "auth_failed") : "closed", `Orca closed before auth (${reason})`, this.state !== "auth_failed"));
        }
        if (this.closedByCaller) {
          this.state = "closed";
          return;
        }
        const isAuthFailed = this.state === "auth_failed";
        this.onDisconnected?.(reason, isAuthFailed, this.authFailureCode ?? undefined);
        if (!isAuthFailed && this.autoReconnect) this.scheduleReconnect();
      });
    });
  }

  private handleIncomingFrame(
    session: OrcaE2EEV2Session,
    socket: OrcaWebSocketLike,
    input: string | Uint8Array,
    isBinary: boolean,
    attemptEpoch: number,
    finishOk: (status: OrcaStatusResult | null) => void,
    finishErr: (err: Error) => void,
  ): void {
    if (!session.derivedKeys) {
      if (isBinary || typeof input !== "string") {
        this.latchAuthFailure("downgrade_refused", "Unexpected binary frame before E2EE ready");
        finishErr(new OrcaTransportError("downgrade_refused", "Unexpected binary frame before E2EE ready"));
        return;
      }
      let parsed: unknown;
      try { parsed = JSON.parse(input); } catch {
        this.latchAuthFailure("downgrade_refused", "Malformed handshake JSON from Orca host");
        finishErr(new OrcaTransportError("downgrade_refused", "Malformed handshake JSON"));
        return;
      }
      this.lastInboundActivityMs = Date.now();
      const accepted = session.acceptReady(parsed);
      if (!accepted.ok) {
        this.latchAuthFailure(accepted.code, accepted.message);
        finishErr(new OrcaTransportError(accepted.code, accepted.message));
        return;
      }
      try { this.sendAuthFrame(session); } catch (err) {
        const mapped = err instanceof Error ? err : new Error(String(err));
        if (mapped instanceof OrcaTransportError && mapped.code === "auth_failed") {
          this.latchAuthFailure("auth_failed", mapped.message);
        } else {
          try { socket.close(4004, "Auth frame send failed"); } catch { /* ignore */ }
        }
        finishErr(mapped);
      }
      return;
    }

    const opened = session.openIncoming(input, isBinary);
    if (!opened.ok) {
      this.onLog?.("warn", opened.reason);
      if (opened.shouldDisconnect) {
        const closeReason = opened.reason.includes("compressed")
          ? "Invalid or oversized compressed frame"
          : "Decrypt failure threshold reached";
        socket.close(4002, closeReason);
      }
      return;
    }
    this.lastInboundActivityMs = Date.now();
    let msg: unknown;
    try { msg = JSON.parse(opened.text); } catch {
      this.onLog?.("warn", "Ignored malformed decrypted JSON frame from Orca");
      return;
    }
    if (!isPlainObject(msg)) return;

    if (this.state !== "authenticated") {
      if (msg.type === "e2ee_authenticated" && msg.v === 2) {
        const expectedHashBuf = Buffer.from(session.derivedKeys.transcriptHashB64, "utf8");
        const receivedHashBuf = typeof msg.transcriptHashB64 === "string" ? Buffer.from(msg.transcriptHashB64, "utf8") : Buffer.alloc(0);
        const hashMatches =
          isExactRecord(msg, ["type", "v", "transcriptHashB64"]) &&
          expectedHashBuf.byteLength === receivedHashBuf.byteLength &&
          crypto.timingSafeEqual(expectedHashBuf, receivedHashBuf);
        if (!hashMatches) {
          this.latchAuthFailure("auth_mismatch", "Transcript hash mismatch in e2ee_authenticated");
          finishErr(new OrcaTransportError("auth_mismatch", "Transcript hash mismatch"));
          return;
        }
        this.state = "authenticated";
        this.preferredCipher = session.activeCipher;
        this.watchdogMisses = 0;
        this.scheduleHealthyReset();
        this.startWatchdog();
        void this.call<OrcaStatusResult>("status.get", { probe: false }, { timeoutMs: 4_000 })
          .then((status) => {
            if (attemptEpoch !== this.connectEpoch || this.state !== "authenticated") {
              finishErr(new OrcaTransportError("closed", "Orca connection closed during status probe", true));
              return;
            }
            this.lastStatus = status;
            if (status?.capabilities?.includes("pairing.e2ee-v2-aes256gcm.v1")) {
              this.serverAdvertisedGcm = true;
              this.cipherOfferAllowed = true;
            }
            this.onAuthenticated?.(status, session.activeCipher);
            finishOk(status);
          })
          .catch((err) => {
            if (attemptEpoch !== this.connectEpoch || this.state !== "authenticated") {
              finishErr(err instanceof Error ? err : new OrcaTransportError("closed", "Orca connection closed during status probe", true));
              return;
            }
            this.onAuthenticated?.(null, session.activeCipher);
            finishOk(null);
          });
        return;
      }
      if (msg.type === "e2ee_error") {
        const code = typeof (isPlainObject(msg.error) ? msg.error.code : undefined) === "string" ? String((msg.error as { code: string }).code) : "auth_failed";
        this.latchAuthFailure(code, `Orca rejected authentication (${code})`);
        finishErr(new OrcaTransportError(code, `Orca rejected authentication (${code})`));
      }
      return;
    }

    this.dispatchAuthenticatedMessage(msg);
  }

  private sendAuthFrame(session: OrcaE2EEV2Session): void {
    const keys = session.derivedKeys;
    if (!keys) throw new Error("Missing derived keys before e2ee_auth");
    let authFrame: Record<string, unknown>;
    if (this.auth.authKind === "device-key") {
      if (!this.auth.deviceId || !this.auth.deviceEd25519PrivateKeyB64) {
        throw new OrcaTransportError("auth_failed", "Missing device-key credentials for Orca auth");
      }
      let proof: string;
      try {
        proof = signOrcaDeviceProof("auth", keys.transcriptHash, this.auth.deviceEd25519PrivateKeyB64);
      } catch (err) {
        throw new OrcaTransportError("auth_failed", `Invalid device-key credential (${err instanceof Error ? err.message : String(err)})`);
      }
      // MUST omit deviceToken in device-key mode (H1 §3.2)
      authFrame = {
        type: "e2ee_auth",
        v: 2,
        transcriptHashB64: keys.transcriptHashB64,
        deviceId: this.auth.deviceId,
        deviceProofB64: proof,
        ...(this.clientCapabilities.length > 0 ? { clientCapabilities: this.clientCapabilities } : {}),
      };
    } else {
      if (!this.auth.deviceToken) {
        throw new OrcaTransportError("auth_failed", "Missing deviceToken for Orca auth");
      }
      authFrame = {
        type: "e2ee_auth",
        v: 2,
        transcriptHashB64: keys.transcriptHashB64,
        deviceToken: this.auth.deviceToken,
        ...(this.clientCapabilities.length > 0 ? { clientCapabilities: this.clientCapabilities } : {}),
      };
    }
    this.sendEncryptedJson(authFrame, session);
  }

  private sendEncryptedJson(payload: Record<string, unknown>, session = this.e2ee): void {
    if (!this.ws || !session || !session.derivedKeys) {
      throw new OrcaTransportError("ORCA_RECONNECTING", "Orca transport is currently reconnecting", true);
    }
    let sealed: string;
    try {
      sealed = session.sealText(JSON.stringify(payload), ORCA_MAX_OUTBOUND_FRAME_BYTES);
    } catch (err) {
      if ((err as { code?: string }).code === "OUTBOUND_FRAME_TOO_LARGE") {
        throw new OrcaTransportError("OUTBOUND_FRAME_TOO_LARGE", (err as Error).message);
      }
      throw err;
    }
    try {
      this.ws.send(sealed);
    } catch (err) {
      // Counter already incremented before send(); close socket to force clean re-key on reconnect.
      try { this.ws.close(4004, "Send failed"); } catch { /* ignore */ }
      throw new OrcaTransportError("ORCA_RECONNECTING", `Orca send failed (${err instanceof Error ? err.message : String(err)})`, true);
    }
  }

  private dispatchAuthenticatedMessage(msg: Record<string, unknown>): void {
    if (typeof msg.id === "string" && this.pending.has(msg.id)) {
      const pending = this.pending.get(msg.id)!;
      this.pending.delete(msg.id);
      clearTimeout(pending.timer);
      if (msg.ok === false || isPlainObject(msg.error)) {
        const errObj = isPlainObject(msg.error) ? msg.error : {};
        pending.reject(new OrcaTransportError(typeof errObj.code === "string" ? errObj.code : "rpc_error", typeof errObj.message === "string" ? errObj.message : `Orca RPC error (${pending.method})`));
      } else {
        pending.resolve("result" in msg ? msg.result : msg);
      }
      return;
    }

    const subId = typeof msg.subscriptionId === "string" ? msg.subscriptionId : typeof msg.streamId === "string" ? msg.streamId : undefined;
    if (subId) {
      const payload = "event" in msg ? msg.event : "data" in msg ? msg.data : msg;
      const active = this.subscriptions.get(subId);
      if (active) {
        active.onEvent(payload);
      } else {
        let queue = this.earlySubEvents.get(subId);
        if (!queue) {
          if (this.earlySubEvents.size >= 32) {
            const oldest = this.earlySubEvents.keys().next().value;
            if (oldest !== undefined) this.earlySubEvents.delete(oldest);
          }
          queue = [];
          this.earlySubEvents.set(subId, queue);
        }
        queue.push({ ts: Date.now(), event: payload });
        if (queue.length > 64) queue.shift();
      }
      return;
    }

    if (typeof msg.method === "string") this.onEvent?.(msg.method, msg.params);
  }

  call<T = unknown>(method: string, params: Record<string, unknown> = {}, options: OrcaRpcCallOptions = {}): Promise<T> {
    if (this.state === "auth_failed") {
      return Promise.reject(new OrcaTransportError(this.authFailureCode ?? "auth_failed", `Orca authentication failed (${this.authFailureCode ?? "auth_failed"})`));
    }
    if (this.state !== "authenticated" || !this.ws || !this.e2ee) {
      return Promise.reject(new OrcaTransportError("ORCA_RECONNECTING", "Orca transport is currently reconnecting", true));
    }
    const id = `r_${this.rpcSeq++}_${crypto.randomBytes(4).toString("hex")}`;
    const timeoutMs = options.timeoutMs ?? 15_000;
    // H1 §3.3: top-level RPC frame is { id, method, params } (plus deviceToken only on non-keyed sockets).
    const request: Record<string, unknown> = this.auth.authKind === "device-key"
      ? { id, method, params }
      : { id, deviceToken: this.auth.deviceToken, method, params };

    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        if (!this.pending.has(id)) return;
        this.pending.delete(id);
        reject(new OrcaTransportError("RPC_TIMEOUT", `Orca RPC '${method}' exceeded ${timeoutMs}ms`, true));
      }, timeoutMs);
      timer.unref();
      this.pending.set(id, { resolve: resolve as (v: unknown) => void, reject, timer, method });
      try { this.sendEncryptedJson(request); } catch (err) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }

  async subscribe(method: string, params: Record<string, unknown>, onEvent: (event: unknown) => void, unsubscribeMethod?: string): Promise<OrcaSubscriptionHandle> {
    const subEpoch = this.connectEpoch;
    const subSocket = this.ws;
    const res = await this.call<Record<string, unknown>>(method, params, { timeoutMs: 8_000 });
    if (subEpoch !== this.connectEpoch || this.ws !== subSocket || this.state !== "authenticated") {
      throw new OrcaTransportError("ORCA_RECONNECTING", "Orca connection changed during subscribe", true);
    }
    const subscriptionId = typeof res?.subscriptionId === "string"
      ? res.subscriptionId
      : typeof res?.streamId === "string"
        ? res.streamId
        : `${method}:${crypto.randomBytes(6).toString("hex")}`;
    this.subscriptions.set(subscriptionId, { id: subscriptionId, onEvent, unsubscribeMethod });
    const buffered = this.earlySubEvents.get(subscriptionId);
    if (buffered) {
      this.earlySubEvents.delete(subscriptionId);
      for (const entry of buffered) onEvent(entry.event);
    }
    return {
      subscriptionId,
      unsubscribe: async () => {
        this.subscriptions.delete(subscriptionId);
        if (unsubscribeMethod && this.state === "authenticated" && this.connectEpoch === subEpoch) {
          await this.call(unsubscribeMethod, { subscriptionId }, { timeoutMs: 4_000 }).catch(() => undefined);
        }
      },
    };
  }

  clearSubscriptions(): void {
    this.subscriptions.clear();
    this.earlySubEvents.clear();
  }

  private latchAuthFailure(code: string, message: string, closeSocket = true): void {
    this.authFailureCode = code;
    this.state = "auth_failed";
    this.clearReconnectTimer();
    this.cleanupTimers();
    this.onLog?.("error", message);
    if (closeSocket && this.ws) {
      try { this.ws.close(4001, "Authentication rejected"); } catch { /* ignore */ }
    }
  }

  private scheduleHealthyReset(): void {
    if (this.healthyResetTimer) clearTimeout(this.healthyResetTimer);
    this.healthyResetTimer = setTimeout(() => {
      if (this.state === "authenticated") this.reconnectAttempt = 0;
    }, 5_000);
    this.healthyResetTimer.unref();
  }

  private startWatchdog(): void {
    if (this.watchdogTimer) clearInterval(this.watchdogTimer);
    const intervalMs = Math.max(100, Math.min(5_000, Math.floor(this.watchdogIdleMs / 4)));
    this.watchdogTimer = setInterval(() => {
      if (this.state !== "authenticated" || this.probeInFlight || Date.now() - this.lastInboundActivityMs < this.watchdogIdleMs) return;
      const probeEpoch = this.connectEpoch;
      const probeSocket = this.ws;
      this.probeInFlight = true;
      void this.call("status.get", { probe: true }, { timeoutMs: this.watchdogProbeTimeoutMs })
        .then(() => {
          if (probeEpoch !== this.connectEpoch || this.ws !== probeSocket) return;
          this.watchdogMisses = 0;
        })
        .catch(() => {
          if (probeEpoch !== this.connectEpoch || this.ws !== probeSocket) return;
          this.watchdogMisses += 1;
          if (this.watchdogMisses >= ORCA_WATCHDOG_MAX_MISSES) {
            this.watchdogMisses = 0;
            this.onLog?.("warn", "Orca liveness watchdog missed 3 probes; reconnecting");
            this.ws?.close(4003, "Watchdog timeout");
          }
        })
        .finally(() => {
          if (probeEpoch !== this.connectEpoch || this.ws !== probeSocket) return;
          this.probeInFlight = false;
        });
    }, intervalMs);
    this.watchdogTimer.unref();
  }

  private scheduleReconnect(): void {
    if (this.closedByCaller || this.state === "auth_failed") return;
    this.clearReconnectTimer();
    const delay = ORCA_BACKOFF_SCHEDULE_MS[Math.min(this.reconnectAttempt, ORCA_BACKOFF_SCHEDULE_MS.length - 1)]!;
    this.reconnectAttempt += 1;
    this.state = "reconnecting";
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      if (!this.closedByCaller && this.state !== "auth_failed") {
        void this.openAttempt(this.handshakeTimeoutMs).catch(() => undefined);
      }
    }, delay);
    this.reconnectTimer.unref();
  }

  private rejectAllPending(err: Error): void {
    for (const entry of this.pending.values()) {
      clearTimeout(entry.timer);
      entry.reject(err);
    }
    this.pending.clear();
  }

  private clearHandshakeTimer(): void {
    if (this.handshakeTimer) { clearTimeout(this.handshakeTimer); this.handshakeTimer = null; }
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer) { clearTimeout(this.reconnectTimer); this.reconnectTimer = null; }
  }

  private cleanupTimers(): void {
    this.clearHandshakeTimer();
    if (this.healthyResetTimer) { clearTimeout(this.healthyResetTimer); this.healthyResetTimer = null; }
    if (this.watchdogTimer) { clearInterval(this.watchdogTimer); this.watchdogTimer = null; }
  }

  private cleanupSocketOnly(): void {
    this.cleanupTimers();
    this.probeInFlight = false;
    this.watchdogMisses = 0;
    if (this.ws) { try { this.ws.close(1000, "Replacing connection"); } catch { /* ignore */ } this.ws = null; }
    this.e2ee = null;
  }

  close(): void {
    this.closedByCaller = true;
    this.state = "closed";
    this.connectEpoch += 1;
    this.probeInFlight = false;
    this.watchdogMisses = 0;
    this.pendingConnectAbort?.(new OrcaTransportError("CLOSED", "Orca transport closed"));
    this.pendingConnectAbort = null;
    this.clearReconnectTimer();
    this.cleanupTimers();
    this.clearSubscriptions();
    this.rejectAllPending(new OrcaTransportError("CLOSED", "Orca transport closed"));
    if (this.ws) { try { this.ws.close(1000, "Client closing"); } catch { /* ignore */ } this.ws = null; }
    this.e2ee = null;
  }
}
