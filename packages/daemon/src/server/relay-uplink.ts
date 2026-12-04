import { RawData, WebSocket } from "ws";
import {
  buildRelayEndpoints,
  computeRelayChannelId,
  fromBase64Url,
  NONCE_BYTES,
  PROTOCOL_VERSION,
  RelayAuthFrame,
  RelayCloseFrame,
  RelayDataFrame,
  RelayPingFrame,
  signRelayDaemonAuth,
  toBase64Url,
} from "@kiteon/protocol";
import { KiteonSessionBackend } from "../core/backend.js";
import { KiteonSessionRouter, KiteonTransportSocket } from "./session-router.js";

export type RelayUplinkStatus = "stopped" | "connecting" | "connected" | "reconnecting" | "auth_failed";

export interface RelayUplinkOptions {
  core: KiteonSessionBackend;
  relayBaseUrl: string;
  router?: KiteonSessionRouter;
  accessToken?: string;
  reconnectDelaysMs?: number[];
  keepaliveIntervalMs?: number;
  keepaliveTimeoutMs?: number;
  authTimeoutMs?: number;
  maxClientPayloadBytes?: number;
  maxUplinkBufferedBytes?: number;
  onStatusChange?: (status: RelayUplinkStatus, detail?: string) => void;
}

const DEFAULT_RECONNECT_DELAYS_MS = [1_000, 2_000, 4_000, 8_000, 15_000, 30_000];
const FATAL_RELAY_AUTH_CODES = new Set(["UNAUTHORIZED", "UNSUPPORTED_VERSION", "CHANNEL_MISMATCH", "INVALID_SIGNATURE"]);

function rawDataToUtf8(data: RawData): string {
  if (typeof data === "string") return data;
  if (Buffer.isBuffer(data)) return data.toString("utf8");
  if (Array.isArray(data)) return Buffer.concat(data).toString("utf8");
  return Buffer.from(data).toString("utf8");
}

function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

class RelayVirtualSocket implements KiteonTransportSocket {
  private open = true;
  private inFlightBytes = 0;
  private readonly messageHandlers: Array<(text: string) => void> = [];
  private readonly closeHandlers: Array<() => void> = [];
  private readonly errorHandlers: Array<() => void> = [];

  constructor(
    private readonly connId: string,
    private readonly getParentWs: () => WebSocket | null,
    private readonly maxClientPayloadBytes: number,
    private readonly maxDaemonPayloadBytes: number,
    private readonly maxUplinkBufferedBytes: number,
    private readonly onLocalClose: (connId: string, code: number, reason: string) => void,
  ) {}

  get isOpen(): boolean {
    const parent = this.getParentWs();
    return this.open && parent !== null && parent.readyState === WebSocket.OPEN;
  }

  get isClosed(): boolean {
    return !this.open;
  }

  /**
   * Per-virtual-socket unflushed byte counter so one slow/bursty relayed
   * client never triggers backpressure disconnects on sibling healthy clients.
   */
  get bufferedAmount(): number {
    return this.inFlightBytes;
  }

  sendText(data: string): void {
    if (!this.open) return;
    const parent = this.getParentWs();
    if (!parent || parent.readyState !== WebSocket.OPEN) {
      throw new Error("Relay uplink is not open");
    }
    // Enforce BOTH raw payload limit (matching relay's maxClientPayloadBytes)
    // and serialized envelope limit so a single oversized frame closes ONLY this
    // virtual client instead of terminating the shared daemon uplink.
    const rawBytes = Buffer.byteLength(data, "utf8");
    if (rawBytes > this.maxClientPayloadBytes) {
      this.close(1009, "Outbound payload exceeds relay payload limit");
      throw new Error("Outbound payload exceeds relay payload limit");
    }
    const frame: RelayDataFrame = { type: "data", connId: this.connId, payload: data };
    const serialized = JSON.stringify(frame);
    const wireBytes = Buffer.byteLength(serialized, "utf8");
    if (wireBytes > this.maxDaemonPayloadBytes) {
      this.close(1009, "Outbound frame exceeds relay envelope limit");
      throw new Error("Outbound frame exceeds relay envelope limit");
    }
    if (parent.bufferedAmount > this.maxUplinkBufferedBytes) {
      this.close(1013, "Relay uplink backpressure limit exceeded");
      throw new Error("Relay uplink backpressure limit exceeded");
    }
    this.inFlightBytes += wireBytes;
    parent.send(serialized, () => {
      this.inFlightBytes = Math.max(0, this.inFlightBytes - wireBytes);
    });
  }

  close(code = 1000, reason = ""): void {
    if (!this.open) return;
    this.open = false;
    this.inFlightBytes = 0;
    this.onLocalClose(this.connId, code, reason);
    this.emitClose();
  }

  terminate(): void {
    this.close(1001, "Terminated");
  }

  onMessage(handler: (text: string) => void): void {
    this.messageHandlers.push(handler);
  }

  onClose(handler: () => void): void {
    this.closeHandlers.push(handler);
  }

  onError(handler: () => void): void {
    this.errorHandlers.push(handler);
  }

  emitMessage(payload: string): void {
    if (!this.open) return;
    for (const handler of [...this.messageHandlers]) {
      handler(payload);
    }
  }

  closeFromRemote(): void {
    if (!this.open) return;
    this.open = false;
    this.inFlightBytes = 0;
    this.emitClose();
  }

  private emitClose(): void {
    for (const handler of [...this.closeHandlers]) {
      try {
        handler();
      } catch {
        // ignore
      }
    }
    this.messageHandlers.length = 0;
    this.closeHandlers.length = 0;
    this.errorHandlers.length = 0;
  }
}

/**
 * Outbound zero-knowledge relay uplink for `@kiteon/daemon`.
 *
 * Authenticates to `wss://<relay>/d/<channelId>` via stateless Ed25519
 * challenge-response (+ optional owner `RELAY_ACCESS_TOKEN`), then multiplexes
 * incoming virtual client connections into the shared `KiteonSessionRouter`
 * where full `kiteon-e2ee-v1` end-to-end encryption runs unchanged.
 */
export class RelayUplinkClient {
  readonly channelId: string;
  readonly daemonUrl: string;
  readonly clientUrl: string;

  private readonly core: KiteonSessionBackend;
  private readonly router: KiteonSessionRouter;
  private readonly accessToken?: string;
  private readonly reconnectDelaysMs: number[];
  private readonly keepaliveIntervalMs: number;
  private readonly keepaliveTimeoutMs: number;
  private readonly authTimeoutMs: number;
  private readonly maxClientPayloadBytes: number;
  private readonly maxDaemonPayloadBytes: number;
  private readonly maxUplinkBufferedBytes: number;
  private readonly onStatusChange?: (status: RelayUplinkStatus, detail?: string) => void;

  private currentStatus: RelayUplinkStatus = "stopped";
  private stopped = true;
  private ws: WebSocket | null = null;
  private reconnectAttempt = 0;
  private reconnectTimer: NodeJS.Timeout | null = null;
  private authTimer: NodeJS.Timeout | null = null;
  private keepaliveTimer: NodeJS.Timeout | null = null;
  private pongTimer: NodeJS.Timeout | null = null;
  private sendStallTimer: NodeJS.Timeout | null = null;
  private pingInFlight = false;
  private readonly virtualSockets = new Map<string, RelayVirtualSocket>();
  private readonly readyWaiters: Array<{ resolve: () => void; reject: (err: Error) => void }> = [];

  constructor(options: RelayUplinkOptions) {
    this.core = options.core;
    this.router = options.router ?? new KiteonSessionRouter(options.core);
    this.channelId = computeRelayChannelId(options.core.identityStore.identityKeyPair.publicKey);
    const endpoints = buildRelayEndpoints(options.relayBaseUrl, this.channelId);
    this.daemonUrl = endpoints.daemonUrl;
    this.clientUrl = endpoints.clientUrl;
    const trimmedToken = options.accessToken?.trim() ?? "";
    this.accessToken = trimmedToken.length > 0 ? trimmedToken : undefined;
    this.reconnectDelaysMs =
      options.reconnectDelaysMs && options.reconnectDelaysMs.length > 0
        ? [...options.reconnectDelaysMs]
        : DEFAULT_RECONNECT_DELAYS_MS;
    this.keepaliveIntervalMs = options.keepaliveIntervalMs ?? 25_000;
    this.keepaliveTimeoutMs = options.keepaliveTimeoutMs ?? 10_000;
    this.authTimeoutMs = options.authTimeoutMs ?? 10_000;
    this.maxClientPayloadBytes = options.maxClientPayloadBytes ?? 12 * 1024 * 1024;
    this.maxDaemonPayloadBytes = this.maxClientPayloadBytes + 256 * 1024;
    this.maxUplinkBufferedBytes = options.maxUplinkBufferedBytes ?? 32 * 1024 * 1024;
    this.onStatusChange = options.onStatusChange;
  }

  get status(): RelayUplinkStatus {
    return this.currentStatus;
  }

  get activeClientCount(): number {
    return this.virtualSockets.size;
  }

  start(): void {
    if (!this.stopped) return;
    this.stopped = false;
    this.reconnectAttempt = 0;
    this.connectOnce();
  }

  waitUntilConnected(timeoutMs = 10_000): Promise<void> {
    if (this.currentStatus === "connected") return Promise.resolve();
    if (this.currentStatus === "auth_failed") {
      return Promise.reject(new Error("Relay daemon authentication failed"));
    }
    if (this.stopped) {
      return Promise.reject(new Error("Relay uplink is stopped"));
    }
    return new Promise<void>((resolve, reject) => {
      const waiter = {
        resolve: () => {
          clearTimeout(timer);
          resolve();
        },
        reject: (err: Error) => {
          clearTimeout(timer);
          reject(err);
        },
      };
      const timer = setTimeout(() => {
        const idx = this.readyWaiters.indexOf(waiter);
        if (idx >= 0) this.readyWaiters.splice(idx, 1);
        reject(new Error("Timed out waiting for relay uplink connection"));
      }, timeoutMs);
      this.readyWaiters.push(waiter);
    });
  }

  async stop(): Promise<void> {
    this.stopped = true;
    this.clearTimers();
    this.closeAllVirtualSockets();
    this.rejectReadyWaiters(new Error("Relay uplink stopped"));

    const activeWs = this.ws;
    this.ws = null;
    if (activeWs) {
      await new Promise<void>((resolve) => {
        if (activeWs.readyState === WebSocket.CLOSED) {
          resolve();
          return;
        }
        const timer = setTimeout(() => {
          try {
            activeWs.terminate();
          } catch {
            // ignore
          }
          resolve();
        }, 1000);
        activeWs.once("close", () => {
          clearTimeout(timer);
          resolve();
        });
        try {
          activeWs.close(1000, "Daemon shutting down");
        } catch {
          clearTimeout(timer);
          try {
            activeWs.terminate();
          } catch {
            // ignore
          }
          resolve();
        }
      });
    }
    if (this.stopped) {
      this.setStatus("stopped");
    }
  }

  private setStatus(next: RelayUplinkStatus, detail?: string): void {
    if (this.currentStatus === next && detail === undefined) return;
    this.currentStatus = next;
    try {
      this.onStatusChange?.(next, detail);
    } catch {
      // ignore callback errors
    }
  }

  private resolveReadyWaiters(): void {
    for (const waiter of this.readyWaiters.splice(0)) {
      waiter.resolve();
    }
  }

  private rejectReadyWaiters(err: Error): void {
    for (const waiter of this.readyWaiters.splice(0)) {
      waiter.reject(err);
    }
  }

  private clearTimers(): void {
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.authTimer) {
      clearTimeout(this.authTimer);
      this.authTimer = null;
    }
    if (this.keepaliveTimer) {
      clearInterval(this.keepaliveTimer);
      this.keepaliveTimer = null;
    }
    if (this.pongTimer) {
      clearTimeout(this.pongTimer);
      this.pongTimer = null;
    }
    if (this.sendStallTimer) {
      clearInterval(this.sendStallTimer);
      this.sendStallTimer = null;
    }
    this.pingInFlight = false;
  }

  private closeAllVirtualSockets(): void {
    for (const vsock of Array.from(this.virtualSockets.values())) {
      vsock.closeFromRemote();
    }
    this.virtualSockets.clear();
  }

  private scheduleReconnect(reason?: string): void {
    if (this.stopped || this.currentStatus === "auth_failed") return;
    if (this.reconnectTimer) return;
    const idx = Math.min(this.reconnectAttempt, this.reconnectDelaysMs.length - 1);
    const delayMs = this.reconnectDelaysMs[idx]!;
    this.reconnectAttempt += 1;
    this.setStatus("reconnecting", reason ?? `Retrying in ${delayMs}ms`);
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      if (!this.stopped && this.currentStatus !== "auth_failed") {
        this.connectOnce();
      }
    }, delayMs);
    this.reconnectTimer.unref();
  }

  private connectOnce(): void {
    if (this.stopped) return;
    this.clearTimers();
    this.setStatus(this.reconnectAttempt === 0 ? "connecting" : "reconnecting");

    const ws = new WebSocket(this.daemonUrl, {
      maxPayload: this.maxDaemonPayloadBytes,
      ...(this.accessToken ? { headers: { "x-kiteon-relay-token": this.accessToken } } : {}),
    });
    this.ws = ws;
    let authenticated = false;
    let authSent = false;
    let fatalAuthError: string | null = null;

    this.authTimer = setTimeout(() => {
      if (this.ws === ws && !authenticated) {
        try {
          ws.terminate();
        } catch {
          // ignore
        }
      }
    }, this.authTimeoutMs);

    ws.on("open", () => {
      const rawSock = (ws as unknown as { _socket?: { setNoDelay?: (noDelay?: boolean) => void } })._socket;
      rawSock?.setNoDelay?.(true);
    });

    ws.on("unexpected-response", (_req, res) => {
      res.resume();
      if (this.ws !== ws) return;
      const status = res.statusCode ?? 0;
      if (status === 401 || status === 403) {
        fatalAuthError = `UNAUTHORIZED: Relay rejected daemon upgrade (HTTP ${status})`;
        this.stopped = true;
        this.ws = null;
        this.clearTimers();
        this.closeAllVirtualSockets();
        this.setStatus("auth_failed", fatalAuthError);
        this.rejectReadyWaiters(new Error(`Relay authentication failed (${fatalAuthError})`));
      } else {
        this.ws = null;
        this.clearTimers();
        this.closeAllVirtualSockets();
        if (!this.stopped) {
          this.scheduleReconnect(`Unexpected HTTP ${status} during relay upgrade`);
        }
      }
      try {
        ws.terminate();
      } catch {
        // ignore
      }
    });

    ws.on("error", () => {
      // Handled uniformly in close listener
    });

    ws.on("message", (rawData, isBinary) => {
      if (this.ws !== ws || this.stopped || ws.readyState !== WebSocket.OPEN) return;
      if (isBinary) {
        try {
          ws.close(1003, "Binary frames are not supported");
        } catch {
          // ignore
        }
        return;
      }

      this.pingInFlight = false;
      if (this.pongTimer) {
        clearTimeout(this.pongTimer);
        this.pongTimer = null;
      }
      if (this.sendStallTimer) {
        clearInterval(this.sendStallTimer);
        this.sendStallTimer = null;
      }

      let frame: unknown;
      try {
        frame = JSON.parse(rawDataToUtf8(rawData));
      } catch {
        try {
          ws.close(1008, "Malformed JSON from relay");
        } catch {
          // ignore
        }
        return;
      }

      if (!isRecord(frame) || typeof frame.type !== "string") {
        try {
          ws.close(1008, "Invalid relay frame");
        } catch {
          // ignore
        }
        return;
      }

      if (frame.type === "relay_error") {
        const code = typeof frame.code === "string" ? frame.code : "RELAY_ERROR";
        const message = typeof frame.message === "string" ? frame.message : code;
        if (FATAL_RELAY_AUTH_CODES.has(code)) {
          fatalAuthError = `${code}: ${message}`;
          this.stopped = true;
          this.setStatus("auth_failed", fatalAuthError);
          this.rejectReadyWaiters(new Error(`Relay authentication failed (${fatalAuthError})`));
        }
        try {
          ws.close(1008, code);
        } catch {
          // ignore
        }
        return;
      }

      if (!authenticated) {
        if (frame.type === "relay_challenge") {
          if (authSent || frame.v !== PROTOCOL_VERSION || typeof frame.challenge !== "string") {
            try {
              ws.close(1008, "Invalid or duplicate relay_challenge");
            } catch {
              // ignore
            }
            return;
          }
          try {
            const challengeBytes = fromBase64Url(frame.challenge, NONCE_BYTES);
            const sig = signRelayDaemonAuth(
              this.channelId,
              challengeBytes,
              this.core.identityStore.identityKeyPair.privateKey,
            );
            const authFrame: RelayAuthFrame = {
              type: "relay_auth",
              v: PROTOCOL_VERSION,
              daemonIdentityPub: this.core.identityStore.identityPublicKeyBase64Url,
              sig: toBase64Url(sig),
              ...(this.accessToken ? { accessToken: this.accessToken } : {}),
            };
            authSent = true;
            ws.send(JSON.stringify(authFrame));
          } catch {
            try {
              ws.close(1008, "Failed to process relay challenge");
            } catch {
              // ignore
            }
          }
          return;
        }

        if (frame.type === "relay_ready") {
          if (!authSent || frame.v !== PROTOCOL_VERSION || frame.channelId !== this.channelId) {
            try {
              ws.close(1008, "Unexpected or invalid relay_ready");
            } catch {
              // ignore
            }
            return;
          }
          authenticated = true;
          this.reconnectAttempt = 0;
          if (this.authTimer) {
            clearTimeout(this.authTimer);
            this.authTimer = null;
          }
          this.startKeepalive(ws);
          this.setStatus("connected");
          this.resolveReadyWaiters();
          return;
        }

        // Reject any unexpected pre-auth control or multiplexing frame strictly
        try {
          ws.close(1008, `Unexpected pre-auth relay frame: ${frame.type}`);
        } catch {
          // ignore
        }
        return;
      }

      // Authenticated multiplexing frames
      switch (frame.type) {
        case "open": {
          if (typeof frame.connId !== "string" || frame.connId.length === 0 || frame.connId.length > 128) {
            return;
          }
          const existing = this.virtualSockets.get(frame.connId);
          if (existing) {
            this.virtualSockets.delete(frame.connId);
            existing.closeFromRemote();
          }
          const vsock = new RelayVirtualSocket(
            frame.connId,
            () => (this.ws === ws ? ws : null),
            this.maxClientPayloadBytes,
            this.maxDaemonPayloadBytes,
            this.maxUplinkBufferedBytes,
            (connId, code, reason) => {
              this.virtualSockets.delete(connId);
              if (this.ws === ws && ws.readyState === WebSocket.OPEN) {
                const closeFrame: RelayCloseFrame = {
                  type: "close",
                  connId,
                  code,
                  ...(reason ? { reason } : {}),
                };
                try {
                  ws.send(JSON.stringify(closeFrame));
                } catch {
                  // ignore
                }
              }
            },
          );
          this.virtualSockets.set(frame.connId, vsock);
          this.router.handleConnection(vsock, "relay", { isRelay: true });
          return;
        }
        case "data": {
          if (typeof frame.connId !== "string" || typeof frame.payload !== "string") return;
          if (Buffer.byteLength(frame.payload, "utf8") > this.maxClientPayloadBytes) {
            const vsock = this.virtualSockets.get(frame.connId);
            vsock?.close(1009, "Payload exceeds daemon size limit");
            return;
          }
          const vsock = this.virtualSockets.get(frame.connId);
          vsock?.emitMessage(frame.payload);
          return;
        }
        case "close": {
          if (typeof frame.connId !== "string") return;
          const vsock = this.virtualSockets.get(frame.connId);
          if (vsock) {
            this.virtualSockets.delete(frame.connId);
            vsock.closeFromRemote();
          }
          return;
        }
        case "ping": {
          if (typeof frame.ts === "number" && Number.isFinite(frame.ts) && ws.readyState === WebSocket.OPEN) {
            try {
              ws.send(JSON.stringify({ type: "pong", ts: frame.ts }));
            } catch {
              // ignore
            }
          }
          return;
        }
        case "pong":
          return;
        default:
          return;
      }
    });

    ws.on("close", (code, reasonBuf) => {
      if (this.ws !== ws) return;
      this.ws = null;
      this.clearTimers();
      this.closeAllVirtualSockets();

      if (this.stopped || fatalAuthError) {
        return;
      }
      const reason = reasonBuf.toString("utf8");
      this.scheduleReconnect(reason ? `Closed (${code}): ${reason}` : `Closed (${code})`);
    });
  }

  private startKeepalive(ws: WebSocket): void {
    if (this.keepaliveIntervalMs <= 0) return;
    const readBytesWritten = (): number | undefined => {
      const sock = (ws as unknown as { _socket?: { bytesWritten?: unknown } })._socket;
      return typeof sock?.bytesWritten === "number" ? sock.bytesWritten : undefined;
    };
    this.keepaliveTimer = setInterval(() => {
      if (this.ws !== ws || ws.readyState !== WebSocket.OPEN) return;
      if (this.pingInFlight) return;

      this.pingInFlight = true;
      const pingFrame: RelayPingFrame = { type: "ping", ts: Date.now() };
      let flushed = false;
      let lastBuffered = ws.bufferedAmount;
      let lastBytesWritten = readBytesWritten();
      const startedAt = Date.now();
      const stallCheckMs = Math.max(50, this.keepaliveTimeoutMs);
      const maxFlushMs = Math.max(this.keepaliveTimeoutMs * 6, 60_000);

      // Watchdog while queued outbound frames drain before the ping hits the wire:
      // measure real kernel socket bytesWritten progress (or buffer drain) so
      // concurrent active writes never trigger false disconnects, while genuinely
      // stalled/blackholed sockets still terminate cleanly.
      if (this.sendStallTimer) {
        clearInterval(this.sendStallTimer);
        this.sendStallTimer = null;
      }
      const stallTimer = setInterval(() => {
        if (flushed || this.ws !== ws || ws.readyState !== WebSocket.OPEN) {
          clearInterval(stallTimer);
          if (this.sendStallTimer === stallTimer) {
            this.sendStallTimer = null;
          }
          return;
        }
        const currentBuffered = ws.bufferedAmount;
        const currentBytesWritten = readBytesWritten();
        const bytesAdvanced =
          currentBytesWritten !== undefined &&
          lastBytesWritten !== undefined &&
          currentBytesWritten > lastBytesWritten;
        const bufferDrained = currentBuffered < lastBuffered;
        if ((bytesAdvanced || bufferDrained) && Date.now() - startedAt < maxFlushMs) {
          lastBuffered = currentBuffered;
          lastBytesWritten = currentBytesWritten;
          return;
        }
        clearInterval(stallTimer);
        if (this.sendStallTimer === stallTimer) {
          this.sendStallTimer = null;
        }
        this.pingInFlight = false;
        try {
          ws.terminate();
        } catch {
          // ignore
        }
      }, stallCheckMs);
      stallTimer.unref();
      this.sendStallTimer = stallTimer;

      try {
        ws.send(JSON.stringify(pingFrame), (err) => {
          flushed = true;
          clearInterval(stallTimer);
          if (this.ws !== ws) return;
          if (this.sendStallTimer === stallTimer) {
            this.sendStallTimer = null;
          }
          if (err) {
            this.pingInFlight = false;
            try {
              ws.terminate();
            } catch {
              // ignore
            }
            return;
          }
          // An inbound relay frame may already have proved liveness while flushing
          if (!this.pingInFlight) return;
          if (!this.pongTimer) {
            this.pongTimer = setTimeout(() => {
              this.pongTimer = null;
              this.pingInFlight = false;
              if (this.ws === ws) {
                try {
                  ws.terminate();
                } catch {
                  // ignore
                }
              }
            }, this.keepaliveTimeoutMs);
            this.pongTimer.unref();
          }
        });
      } catch {
        flushed = true;
        clearInterval(stallTimer);
        if (this.sendStallTimer === stallTimer) {
          this.sendStallTimer = null;
        }
        this.pingInFlight = false;
        try {
          ws.terminate();
        } catch {
          // ignore
        }
      }
    }, this.keepaliveIntervalMs);
    this.keepaliveTimer.unref();
  }
}
