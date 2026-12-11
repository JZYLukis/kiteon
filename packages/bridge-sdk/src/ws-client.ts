import { createBridgeError } from "./timeline.js";
import { validateBridgeWsUrl } from "./url-guard.js";

const DEFAULT_MAX_WS_MESSAGE_BYTES = 4 * 1024 * 1024;
const DEFAULT_WS_RECONNECT_BASE_MS = 500;
const DEFAULT_WS_RECONNECT_MAX_MS = 10_000;
const DEFAULT_WS_HEALTHY_DURATION_MS = 5_000;

export interface BridgeWebSocketLike {
  readonly readyState: number;
  binaryType?: string;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  addEventListener(type: "open", listener: () => void): void;
  addEventListener(type: "message", listener: (ev: { data: unknown }) => void): void;
  addEventListener(type: "close", listener: (ev: { code?: number; reason?: string }) => void): void;
  addEventListener(type: "error", listener: (ev: unknown) => void): void;
}

export type BridgeWebSocketFactory = (url: string, protocols?: string | string[]) => BridgeWebSocketLike;

export interface BridgeWsClientOptions {
  url: string;
  label?: string;
  secretHint?: string;
  allowInsecureRemote?: boolean;
  allowQuery?: boolean;
  protocols?: string | string[];
  maxMessageBytes?: number;
  reconnectBaseMs?: number;
  reconnectMaxMs?: number;
  healthyDurationMs?: number;
  inactivityTimeoutMs?: number;
  webSocketFactory?: BridgeWebSocketFactory;
  onOpen?: (reconnected: boolean) => void;
  onMessage: (text: string) => void;
  onClose?: (reason: string) => void;
  onError?: (err: Error) => void;
}

const WS_OPEN = 1;

function defaultWebSocketFactory(url: string, protocols?: string | string[]): BridgeWebSocketLike {
  const GlobalWs = (
    globalThis as unknown as {
      WebSocket?: new (u: string, p?: string | string[]) => BridgeWebSocketLike;
    }
  ).WebSocket;
  if (!GlobalWs) {
    throw createBridgeError(
      "WEBSOCKET_UNAVAILABLE",
      "Global WebSocket is unavailable in this Node.js runtime (requires Node 22+ or a custom webSocketFactory)",
    );
  }
  const sock = protocols !== undefined ? new GlobalWs(url, protocols) : new GlobalWs(url);
  try {
    sock.binaryType = "arraybuffer";
  } catch {
    // ignore if readonly on custom polyfill
  }
  return sock;
}

function measureWsMessageBytes(data: unknown): number | null {
  if (typeof data === "string") {
    return Buffer.byteLength(data, "utf8");
  }
  if (Buffer.isBuffer(data)) {
    return data.length;
  }
  if (data instanceof ArrayBuffer) {
    return data.byteLength;
  }
  if (ArrayBuffer.isView(data)) {
    return data.byteLength;
  }
  if (
    data &&
    typeof data === "object" &&
    "size" in data &&
    typeof (data as { size?: unknown }).size === "number"
  ) {
    return (data as { size: number }).size;
  }
  return null;
}

function decodeWsMessageText(data: unknown): string | null {
  if (typeof data === "string") {
    return data;
  }
  if (Buffer.isBuffer(data)) {
    return data.toString("utf8");
  }
  if (data instanceof ArrayBuffer) {
    return Buffer.from(data).toString("utf8");
  }
  if (ArrayBuffer.isView(data)) {
    return Buffer.from(data.buffer, data.byteOffset, data.byteLength).toString("utf8");
  }
  return null;
}

/**
 * Zero-dependency bounded reconnecting WebSocket client enforcing Kiteon
 * bridge security invariants (loopback or `wss://` by default, bounded frame
 * sizes with fail-closed close code 1009, healthy-duration backoff reset,
 * optional inactivity watchdog, and deterministic timer/socket teardown).
 */
export class BridgeWsClient {
  readonly url: string;
  readonly label: string;
  private readonly protocols?: string | string[];
  private readonly maxMessageBytes: number;
  private readonly reconnectBaseMs: number;
  private readonly reconnectMaxMs: number;
  private readonly healthyDurationMs: number;
  private readonly inactivityTimeoutMs?: number;
  private readonly wsFactory: BridgeWebSocketFactory;
  private readonly onOpenCb?: (reconnected: boolean) => void;
  private readonly onMessageCb: (text: string) => void;
  private readonly onCloseCb?: (reason: string) => void;
  private readonly onErrorCb?: (err: Error) => void;

  private ws: BridgeWebSocketLike | null = null;
  private stopped = true;
  private hasConnectedOnce = false;
  private attempt = 0;
  private reconnectTimer: NodeJS.Timeout | null = null;
  private healthTimer: NodeJS.Timeout | null = null;
  private inactivityTimer: NodeJS.Timeout | null = null;

  constructor(options: BridgeWsClientOptions) {
    this.label = options.label ?? "Bridge WS";
    this.url = validateBridgeWsUrl(options.url, {
      label: this.label,
      allowInsecureRemote: options.allowInsecureRemote,
      secretHint: options.secretHint,
      allowQuery: options.allowQuery,
    });
    this.protocols = options.protocols;
    this.maxMessageBytes = options.maxMessageBytes ?? DEFAULT_MAX_WS_MESSAGE_BYTES;
    this.reconnectBaseMs = options.reconnectBaseMs ?? DEFAULT_WS_RECONNECT_BASE_MS;
    this.reconnectMaxMs = options.reconnectMaxMs ?? DEFAULT_WS_RECONNECT_MAX_MS;
    this.healthyDurationMs = options.healthyDurationMs ?? DEFAULT_WS_HEALTHY_DURATION_MS;
    this.inactivityTimeoutMs = options.inactivityTimeoutMs;
    this.wsFactory = options.webSocketFactory ?? defaultWebSocketFactory;
    this.onOpenCb = options.onOpen;
    this.onMessageCb = options.onMessage;
    this.onCloseCb = options.onClose;
    this.onErrorCb = options.onError;
  }

  get isConnected(): boolean {
    return this.ws !== null && this.ws.readyState === WS_OPEN;
  }

  start(): void {
    if (!this.stopped) return;
    this.stopped = false;
    this.connectOnce();
  }

  stop(): void {
    this.stopped = true;
    this.clearTimers();
    if (this.ws) {
      const sock = this.ws;
      this.ws = null;
      try {
        sock.close(1000, "bridge shutdown");
      } catch {
        // ignore close error on teardown
      }
    }
  }

  sendText(text: string): void {
    if (!this.ws || this.ws.readyState !== WS_OPEN) {
      throw createBridgeError("BACKEND_UNAVAILABLE", `${this.label} WebSocket is not connected`);
    }
    const bytes = Buffer.byteLength(text, "utf8");
    if (bytes > this.maxMessageBytes) {
      throw createBridgeError(
        "PAYLOAD_TOO_LARGE",
        `${this.label} outbound message exceeded ${this.maxMessageBytes} bytes`,
      );
    }
    this.ws.send(text);
  }

  sendJson(value: unknown): void {
    this.sendText(JSON.stringify(value));
  }

  private clearTimers(): void {
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.healthTimer) {
      clearTimeout(this.healthTimer);
      this.healthTimer = null;
    }
    if (this.inactivityTimer) {
      clearTimeout(this.inactivityTimer);
      this.inactivityTimer = null;
    }
  }

  private bumpInactivityTimer(sock: BridgeWebSocketLike): void {
    if (this.inactivityTimer) {
      clearTimeout(this.inactivityTimer);
      this.inactivityTimer = null;
    }
    if (!this.inactivityTimeoutMs || this.stopped || this.ws !== sock) return;
    this.inactivityTimer = setTimeout(() => {
      if (this.ws === sock && !this.stopped) {
        this.ws = null;
        try {
          sock.close(4000, "inactivity timeout");
        } catch {
          // ignore
        }
        this.scheduleReconnect("WS inactivity timeout");
      }
    }, this.inactivityTimeoutMs);
    this.inactivityTimer.unref?.();
  }

  private scheduleReconnect(reason: string): void {
    if (this.stopped || this.reconnectTimer !== null) return;
    if (this.healthTimer) {
      clearTimeout(this.healthTimer);
      this.healthTimer = null;
    }
    if (this.inactivityTimer) {
      clearTimeout(this.inactivityTimer);
      this.inactivityTimer = null;
    }
    this.onCloseCb?.(reason);
    if (this.stopped || this.reconnectTimer !== null || this.ws !== null) return;
    const delay = Math.min(this.reconnectMaxMs, this.reconnectBaseMs * 2 ** Math.min(this.attempt, 5));
    this.attempt += 1;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      if (!this.stopped) this.connectOnce();
    }, delay);
    this.reconnectTimer.unref?.();
  }

  private connectOnce(): void {
    if (this.stopped) return;
    let sock: BridgeWebSocketLike;
    try {
      sock = this.wsFactory(this.url, this.protocols);
    } catch (err) {
      const error = err instanceof Error ? err : new Error(String(err));
      this.onErrorCb?.(error);
      this.scheduleReconnect(error.message);
      return;
    }
    this.ws = sock;

    sock.addEventListener("open", () => {
      if (this.stopped || this.ws !== sock) {
        try {
          sock.close(1000, "stale socket");
        } catch {
          // ignore
        }
        return;
      }
      const reconnected = this.hasConnectedOnce;
      this.hasConnectedOnce = true;
      this.bumpInactivityTimer(sock);
      this.healthTimer = setTimeout(() => {
        this.healthTimer = null;
        if (this.ws === sock && !this.stopped) {
          this.attempt = 0;
        }
      }, this.healthyDurationMs);
      this.healthTimer.unref?.();
      this.onOpenCb?.(reconnected);
    });

    sock.addEventListener("message", (ev) => {
      if (this.stopped || this.ws !== sock) return;
      this.bumpInactivityTimer(sock);
      const bytes = measureWsMessageBytes(ev.data);
      if (bytes === null) return;
      if (bytes > this.maxMessageBytes) {
        this.ws = null;
        const err = createBridgeError(
          "PAYLOAD_TOO_LARGE",
          `${this.label} inbound WebSocket frame exceeded ${this.maxMessageBytes} bytes`,
        );
        this.onErrorCb?.(err);
        try {
          sock.close(1009, "message too large");
        } catch {
          // ignore
        }
        this.scheduleReconnect("WS closed (1009: message too large)");
        return;
      }
      const text = decodeWsMessageText(ev.data);
      if (text === null) return;
      this.onMessageCb(text);
    });

    sock.addEventListener("error", (ev) => {
      if (this.stopped || this.ws !== sock) return;
      const msg =
        ev && typeof ev === "object" && "message" in ev && typeof (ev as { message?: unknown }).message === "string"
          ? (ev as { message: string }).message
          : `${this.label} WebSocket error`;
      this.onErrorCb?.(new Error(msg));
    });

    sock.addEventListener("close", (ev) => {
      if (this.stopped || this.ws !== sock) return;
      this.ws = null;
      const reason = ev.reason
        ? `WS closed (${ev.code ?? 0}: ${ev.reason})`
        : `WS closed (${ev.code ?? 0})`;
      this.scheduleReconnect(reason);
    });
  }
}
