import crypto from "node:crypto";
import http from "node:http";
import type { Duplex } from "node:stream";
import { RawData, WebSocket, WebSocketServer } from "ws";
import {
  computeRelayChannelId,
  fromBase64Url,
  HandshakeErrorFrame,
  isValidRelayChannelId,
  KEY_BYTES,
  NONCE_BYTES,
  PROTOCOL_VERSION,
  randomBytes,
  RelayChallengeFrame,
  RelayCloseFrame,
  RelayDataFrame,
  RelayErrorFrame,
  RelayOpenFrame,
  RelayPongFrame,
  RelayReadyFrame,
  SIGNATURE_BYTES,
  timingSafeEqualBytes,
  toBase64Url,
  verifyRelayDaemonAuth,
} from "@kiteon/protocol";

export interface ObservedRelayFrame {
  direction: "client_to_daemon" | "daemon_to_client";
  channelId: string;
  connId: string;
  payload: string;
}

export interface KiteonRelayServerOptions {
  host?: string;
  port?: number;
  basePath?: string;
  accessToken?: string;
  authTimeoutMs?: number;
  maxChannels?: number;
  maxClientsPerChannel?: number;
  maxPendingDaemonAuth?: number;
  maxClientPayloadBytes?: number;
  maxBufferedBytes?: number;
  onObservedFrame?: (event: ObservedRelayFrame) => void;
}

interface ActiveChannel {
  channelId: string;
  daemonWs: WebSocket;
  clients: Map<string, WebSocket>;
}

const VALID_CLOSE_CODES = new Set([1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014]);
const MAX_PRE_AUTH_FRAME_BYTES = 16 * 1024;

function rawDataByteLength(data: RawData): number {
  if (typeof data === "string") return Buffer.byteLength(data, "utf8");
  if (Buffer.isBuffer(data)) return data.byteLength;
  if (Array.isArray(data)) return data.reduce((sum, buf) => sum + buf.byteLength, 0);
  return data.byteLength;
}

function normalizeBasePath(raw?: string): string {
  if (!raw) return "";
  const trimmed = raw.trim().replace(/\/+$/, "");
  if (!trimmed || trimmed === "/") return "";
  return trimmed.startsWith("/") ? trimmed : `/${trimmed}`;
}

function sanitizeCloseCode(code: unknown): number {
  if (typeof code === "number" && Number.isInteger(code)) {
    if (VALID_CLOSE_CODES.has(code) || (code >= 3000 && code <= 4999)) {
      return code;
    }
  }
  return 1000;
}

function sanitizeCloseReason(reason: unknown): string {
  if (typeof reason !== "string" || reason.length === 0) return "";
  const clean = reason.replace(/[\x00-\x1f\x7f]/g, " ").trim();
  const buf = Buffer.from(clean, "utf8");
  if (buf.length <= 120) return clean;
  // Truncate safely on UTF-8 codepoint boundary
  let out = "";
  let bytes = 0;
  for (const ch of clean) {
    const chBytes = Buffer.byteLength(ch, "utf8");
    if (bytes + chBytes > 120) break;
    out += ch;
    bytes += chBytes;
  }
  return out;
}

function computeJsonEscapedUtf8ByteLength(str: string, limit: number): number {
  let bytes = 0;
  for (let i = 0; i < str.length; i += 1) {
    const code = str.charCodeAt(i);
    if (
      code === 0x22 ||
      code === 0x5c ||
      code === 0x08 ||
      code === 0x0c ||
      code === 0x0a ||
      code === 0x0d ||
      code === 0x09
    ) {
      bytes += 2;
    } else if (code < 0x20) {
      bytes += 6;
    } else if (code < 0x80) {
      bytes += 1;
    } else if (code < 0x800) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff) {
      if (i + 1 < str.length && str.charCodeAt(i + 1) >= 0xdc00 && str.charCodeAt(i + 1) <= 0xdfff) {
        bytes += 4;
        i += 1;
      } else {
        bytes += 6;
      }
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      bytes += 6;
    } else {
      bytes += 3;
    }
    if (bytes > limit) return bytes;
  }
  return bytes;
}

function rawDataToUtf8(data: RawData): string {
  if (typeof data === "string") return data;
  if (Buffer.isBuffer(data)) return data.toString("utf8");
  if (Array.isArray(data)) return Buffer.concat(data).toString("utf8");
  return Buffer.from(data).toString("utf8");
}

function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

function rejectUpgrade(socket: Duplex, statusCode: number, statusText: string): void {
  if (!socket.destroyed) {
    try {
      socket.write(
        `HTTP/1.1 ${statusCode} ${statusText}\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: ${statusText.length}\r\n\r\n${statusText}`,
      );
    } catch {
      // Ignore write failures on half-closed sockets
    }
    socket.destroy();
  }
}

export class KiteonRelayServer {
  private readonly host: string;
  private readonly requestedPort: number;
  private readonly basePath: string;
  private readonly accessTokenHash: Buffer | null;
  private readonly authTimeoutMs: number;
  private readonly maxChannels: number;
  private readonly maxClientsPerChannel: number;
  private readonly maxPendingDaemonAuth: number;
  private readonly maxClientPayloadBytes: number;
  private readonly maxDaemonPayloadBytes: number;
  private readonly maxBufferedBytes: number;
  private readonly onObservedFrame?: (event: ObservedRelayFrame) => void;

  private httpServer: http.Server | null = null;
  private daemonWss: WebSocketServer | null = null;
  private clientWss: WebSocketServer | null = null;
  private readonly channels = new Map<string, ActiveChannel>();
  private readonly pendingAuthTimers = new Set<NodeJS.Timeout>();
  private pendingDaemonAuthCount = 0;

  constructor(options: KiteonRelayServerOptions = {}) {
    this.host = options.host ?? "127.0.0.1";
    this.requestedPort = options.port ?? 8787;
    this.basePath = normalizeBasePath(options.basePath);
    const trimmedToken = options.accessToken?.trim() ?? "";
    this.accessTokenHash =
      trimmedToken.length > 0 ? crypto.createHash("sha256").update(trimmedToken, "utf8").digest() : null;
    this.authTimeoutMs = options.authTimeoutMs ?? 10_000;
    this.maxChannels = options.maxChannels ?? 64;
    this.maxClientsPerChannel = options.maxClientsPerChannel ?? 16;
    this.maxPendingDaemonAuth = options.maxPendingDaemonAuth ?? 64;
    this.maxClientPayloadBytes = options.maxClientPayloadBytes ?? 12 * 1024 * 1024;
    this.maxDaemonPayloadBytes = this.maxClientPayloadBytes + 256 * 1024;
    this.maxBufferedBytes = options.maxBufferedBytes ?? 16 * 1024 * 1024;
    this.onObservedFrame = options.onObservedFrame;
  }

  async start(): Promise<{ host: string; port: number; basePath: string; baseUrl: string }> {
    if (this.httpServer) {
      return this.addressInfo();
    }

    const httpServer = http.createServer((req, res) => {
      let reqUrl: URL;
      try {
        reqUrl = new URL(req.url ?? "/", "http://localhost");
      } catch {
        res.writeHead(400, { "content-type": "text/plain" });
        res.end("Bad Request");
        return;
      }
      if (req.method === "GET" && reqUrl.pathname === `${this.basePath}/health`) {
        res.writeHead(200, { "content-type": "application/json", "cache-control": "no-store" });
        res.end(JSON.stringify({ ok: true, service: "kiteon-relay", v: PROTOCOL_VERSION }));
        return;
      }
      res.writeHead(404, { "content-type": "text/plain" });
      res.end("Not Found");
    });

    const daemonWss = new WebSocketServer({ noServer: true, maxPayload: this.maxDaemonPayloadBytes });
    const clientWss = new WebSocketServer({ noServer: true, maxPayload: this.maxClientPayloadBytes });

    httpServer.on("upgrade", (req, socket, head) => {
      let reqUrl: URL;
      try {
        reqUrl = new URL(req.url ?? "/", "http://localhost");
      } catch {
        rejectUpgrade(socket, 400, "Bad Request");
        return;
      }

      // Reject query parameters on relay WebSocket endpoints so credentials
      // (such as RELAY_ACCESS_TOKEN) can never leak into reverse-proxy URL logs.
      if (reqUrl.search.length > 0) {
        rejectUpgrade(socket, 400, "Query parameters are not allowed on relay endpoints");
        return;
      }

      const route = this.matchWsRoute(reqUrl.pathname);
      if (!route) {
        rejectUpgrade(socket, 404, "Not Found");
        return;
      }

      if (route.role === "daemon") {
        if (this.pendingDaemonAuthCount >= this.maxPendingDaemonAuth) {
          rejectUpgrade(socket, 503, "Too Many Pending Daemon Handshakes");
          return;
        }
        if ("setNoDelay" in socket && typeof socket.setNoDelay === "function") {
          socket.setNoDelay(true);
        }
        daemonWss.handleUpgrade(req, socket, head, (ws) => {
          this.handleDaemonSocket(ws, route.channelId);
        });
        return;
      }

      if ("setNoDelay" in socket && typeof socket.setNoDelay === "function") {
        socket.setNoDelay(true);
      }
      clientWss.handleUpgrade(req, socket, head, (ws) => {
        this.handleClientSocket(ws, route.channelId);
      });
    });

    await new Promise<void>((resolve, reject) => {
      httpServer.once("error", reject);
      httpServer.listen(this.requestedPort, this.host, () => {
        httpServer.off("error", reject);
        resolve();
      });
    });

    httpServer.on("error", () => {});
    daemonWss.on("error", () => {});
    clientWss.on("error", () => {});

    this.httpServer = httpServer;
    this.daemonWss = daemonWss;
    this.clientWss = clientWss;
    return this.addressInfo();
  }

  addressInfo(): { host: string; port: number; basePath: string; baseUrl: string } {
    const addr = this.httpServer?.address();
    if (!addr || typeof addr === "string") {
      throw new Error("Relay server is not listening");
    }
    const displayHost = addr.address === "::" || addr.address === "0.0.0.0" ? "127.0.0.1" : addr.address;
    const hostPart = displayHost.includes(":") ? `[${displayHost}]` : displayHost;
    return {
      host: addr.address,
      port: addr.port,
      basePath: this.basePath,
      baseUrl: `ws://${hostPart}:${addr.port}${this.basePath}`,
    };
  }

  get activeChannelCount(): number {
    return this.channels.size;
  }

  getClientCount(channelId: string): number {
    return this.channels.get(channelId)?.clients.size ?? 0;
  }

  async stop(): Promise<void> {
    for (const timer of this.pendingAuthTimers) {
      clearTimeout(timer);
    }
    this.pendingAuthTimers.clear();
    this.pendingDaemonAuthCount = 0;

    for (const channel of this.channels.values()) {
      for (const clientWs of channel.clients.values()) {
        try {
          clientWs.close(1001, "Relay shutting down");
        } catch {
          // ignore
        }
      }
      channel.clients.clear();
      try {
        channel.daemonWs.close(1001, "Relay shutting down");
      } catch {
        // ignore
      }
    }
    this.channels.clear();

    const daemonWss = this.daemonWss;
    const clientWss = this.clientWss;
    const httpServer = this.httpServer;
    this.daemonWss = null;
    this.clientWss = null;
    this.httpServer = null;

    if (daemonWss) {
      for (const ws of daemonWss.clients) {
        try {
          ws.terminate();
        } catch {
          // ignore
        }
      }
      daemonWss.close();
    }
    if (clientWss) {
      for (const ws of clientWss.clients) {
        try {
          ws.terminate();
        } catch {
          // ignore
        }
      }
      clientWss.close();
    }
    if (httpServer) {
      await new Promise<void>((resolve) => httpServer.close(() => resolve()));
    }
  }

  private matchWsRoute(pathname: string): { role: "daemon" | "client"; channelId: string } | null {
    let rel = pathname;
    if (this.basePath.length > 0) {
      if (!rel.startsWith(`${this.basePath}/`)) return null;
      rel = rel.slice(this.basePath.length);
    }
    const match = /^\/(d|c)\/([A-Za-z0-9_-]{43})$/.exec(rel);
    if (!match) return null;
    const channelId = match[2]!;
    if (!isValidRelayChannelId(channelId)) return null;
    return {
      role: match[1] === "d" ? "daemon" : "client",
      channelId,
    };
  }

  private verifyAccessToken(candidate: unknown): boolean {
    if (!this.accessTokenHash) return true;
    if (typeof candidate !== "string" || candidate.length === 0) return false;
    const actualHash = crypto.createHash("sha256").update(candidate, "utf8").digest();
    return timingSafeEqualBytes(this.accessTokenHash, actualHash);
  }

  private sendRelayErrorAndClose(ws: WebSocket, code: RelayErrorFrame["code"], message: string, closeCode = 1008): void {
    const frame: RelayErrorFrame = { type: "relay_error", v: PROTOCOL_VERSION, code, message };
    try {
      if (ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify(frame));
      }
    } catch {
      // ignore
    }
    try {
      ws.close(closeCode, sanitizeCloseReason(message));
    } catch {
      try {
        ws.terminate();
      } catch {
        // ignore
      }
      return;
    }
    if (ws.readyState !== WebSocket.CLOSED) {
      const killTimer = setTimeout(() => {
        if (ws.readyState !== WebSocket.CLOSED) {
          try {
            ws.terminate();
          } catch {
            // ignore
          }
        }
      }, 250);
      killTimer.unref();
      ws.once("close", () => clearTimeout(killTimer));
    }
  }

  private handleDaemonSocket(ws: WebSocket, channelId: string): void {
    ws.on("error", () => {});

    // Check channel limit early if this is a brand-new channel
    if (!this.channels.has(channelId) && this.channels.size >= this.maxChannels) {
      this.sendRelayErrorAndClose(ws, "LIMIT_EXCEEDED", "Relay active channel limit reached", 1013);
      return;
    }

    const challengeBytes = randomBytes(NONCE_BYTES);
    let authenticated = false;
    let closed = false;
    let activeChannel: ActiveChannel | null = null;
    let authSettled = false;

    this.pendingDaemonAuthCount += 1;
    const releasePending = (): void => {
      if (authSettled) return;
      authSettled = true;
      this.pendingDaemonAuthCount = Math.max(0, this.pendingDaemonAuthCount - 1);
      clearTimeout(authTimer);
      this.pendingAuthTimers.delete(authTimer);
    };

    const failDaemon = (
      code: RelayErrorFrame["code"],
      message: string,
      closeCode: number,
    ): void => {
      if (closed) return;
      closed = true;
      releasePending();
      if (activeChannel && this.channels.get(channelId) === activeChannel) {
        this.channels.delete(channelId);
        for (const clientWs of activeChannel.clients.values()) {
          try {
            clientWs.close(1001, "Daemon disconnected");
          } catch {
            // ignore
          }
        }
        activeChannel.clients.clear();
        activeChannel = null;
      }
      this.sendRelayErrorAndClose(ws, code, message, closeCode);
    };

    const authTimer = setTimeout(() => {
      if (!authenticated && !closed) {
        failDaemon("AUTH_TIMEOUT", "Daemon authentication timed out", 1008);
      } else {
        releasePending();
      }
    }, this.authTimeoutMs);
    this.pendingAuthTimers.add(authTimer);

    const challengeFrame: RelayChallengeFrame = {
      type: "relay_challenge",
      v: PROTOCOL_VERSION,
      challenge: toBase64Url(challengeBytes),
    };
    try {
      ws.send(JSON.stringify(challengeFrame));
    } catch {
      closed = true;
      releasePending();
      try {
        ws.terminate();
      } catch {
        // ignore
      }
      return;
    }

    ws.on("message", (data, isBinary) => {
      if (closed || ws.readyState !== WebSocket.OPEN) return;
      if (isBinary) {
        failDaemon("INVALID_FRAME", "Binary frames are not supported", 1003);
        return;
      }

      if (!authenticated && rawDataByteLength(data) > MAX_PRE_AUTH_FRAME_BYTES) {
        failDaemon("LIMIT_EXCEEDED", "Pre-auth control frame exceeds size limit", 1009);
        return;
      }

      let frame: unknown;
      try {
        frame = JSON.parse(rawDataToUtf8(data));
      } catch {
        failDaemon("INVALID_FRAME", "Malformed JSON control frame", 1008);
        return;
      }

      if (!isRecord(frame) || typeof frame.type !== "string") {
        failDaemon("INVALID_FRAME", "Missing frame type", 1008);
        return;
      }

      if (!authenticated) {
        releasePending();
        if (frame.type !== "relay_auth") {
          failDaemon("INVALID_FRAME", "Expected relay_auth frame", 1008);
          return;
        }
        if (frame.v !== PROTOCOL_VERSION) {
          failDaemon("UNSUPPORTED_VERSION", "Unsupported relay protocol version", 1008);
          return;
        }
        if (!this.verifyAccessToken(frame.accessToken)) {
          failDaemon("UNAUTHORIZED", "Invalid or missing relay access token", 1008);
          return;
        }
        if (typeof frame.daemonIdentityPub !== "string" || typeof frame.sig !== "string") {
          failDaemon("INVALID_FRAME", "Missing daemonIdentityPub or sig", 1008);
          return;
        }

        let pubBytes: Uint8Array;
        let sigBytes: Uint8Array;
        try {
          pubBytes = fromBase64Url(frame.daemonIdentityPub, KEY_BYTES);
          sigBytes = fromBase64Url(frame.sig, SIGNATURE_BYTES);
        } catch {
          failDaemon("INVALID_FRAME", "Malformed daemonIdentityPub or sig encoding", 1008);
          return;
        }

        const expectedChannelId = computeRelayChannelId(pubBytes);
        if (!timingSafeEqualBytes(Buffer.from(expectedChannelId, "utf8"), Buffer.from(channelId, "utf8"))) {
          failDaemon("CHANNEL_MISMATCH", "Daemon identity does not match channelId", 1008);
          return;
        }

        if (!verifyRelayDaemonAuth(channelId, challengeBytes, sigBytes, pubBytes)) {
          failDaemon("INVALID_SIGNATURE", "Daemon challenge signature verification failed", 1008);
          return;
        }

        // Re-check channel cap at install time (prevents race across concurrent auths)
        const existing = this.channels.get(channelId);
        if (!existing && this.channels.size >= this.maxChannels) {
          failDaemon("LIMIT_EXCEEDED", "Relay active channel limit reached", 1013);
          return;
        }

        // Cleanly replace any stale prior uplink for this channelId
        if (existing) {
          this.channels.delete(channelId);
          for (const clientWs of existing.clients.values()) {
            try {
              clientWs.close(1012, "Daemon uplink replaced");
            } catch {
              // ignore
            }
          }
          existing.clients.clear();
          try {
            existing.daemonWs.close(4001, "Replaced by newer daemon uplink");
          } catch {
            // ignore
          }
        }

        authenticated = true;
        activeChannel = {
          channelId,
          daemonWs: ws,
          clients: new Map(),
        };
        this.channels.set(channelId, activeChannel);

        const readyFrame: RelayReadyFrame = {
          type: "relay_ready",
          v: PROTOCOL_VERSION,
          channelId,
        };
        try {
          ws.send(JSON.stringify(readyFrame));
        } catch {
          closed = true;
          if (this.channels.get(channelId) === activeChannel) {
            this.channels.delete(channelId);
          }
          activeChannel = null;
          try {
            ws.terminate();
          } catch {
            // ignore
          }
        }
        return;
      }

      // Post-auth multiplexing frames (payload is strictly opaque, NEVER JSON.parsed)
      const channel = activeChannel;
      if (!channel) return;

      switch (frame.type) {
        case "data": {
          if (typeof frame.connId !== "string" || typeof frame.payload !== "string") {
            failDaemon("INVALID_FRAME", "Malformed data frame", 1008);
            return;
          }
          if (Buffer.byteLength(frame.payload, "utf8") > this.maxClientPayloadBytes) {
            failDaemon("LIMIT_EXCEEDED", "Forwarded payload exceeds relay size limit", 1009);
            return;
          }
          const clientWs = channel.clients.get(frame.connId);
          if (!clientWs || clientWs.readyState !== WebSocket.OPEN) return;
          if (clientWs.bufferedAmount > this.maxBufferedBytes) {
            channel.clients.delete(frame.connId);
            try {
              clientWs.close(1013, "Client backpressure limit exceeded");
            } catch {
              // ignore
            }
            this.sendDaemonFrame(ws, {
              type: "close",
              connId: frame.connId,
              code: 1013,
              reason: "client_backpressure",
            });
            return;
          }
          this.onObservedFrame?.({
            direction: "daemon_to_client",
            channelId,
            connId: frame.connId,
            payload: frame.payload,
          });
          try {
            clientWs.send(frame.payload);
          } catch {
            // Client socket dropped concurrently; close handler will clean up
          }
          return;
        }
        case "close": {
          if (typeof frame.connId !== "string") {
            failDaemon("INVALID_FRAME", "Malformed close frame", 1008);
            return;
          }
          const clientWs = channel.clients.get(frame.connId);
          if (!clientWs) return;
          // Remove before closing so client's close event doesn't echo back to daemon
          channel.clients.delete(frame.connId);
          try {
            clientWs.close(sanitizeCloseCode(frame.code), sanitizeCloseReason(frame.reason));
          } catch {
            // ignore
          }
          return;
        }
        case "ping": {
          if (typeof frame.ts !== "number" || !Number.isFinite(frame.ts)) {
            failDaemon("INVALID_FRAME", "ping requires finite numeric ts", 1008);
            return;
          }
          const pong: RelayPongFrame = { type: "pong", ts: frame.ts };
          this.sendDaemonFrame(ws, pong);
          return;
        }
        case "pong":
          return;
        default:
          failDaemon("INVALID_FRAME", `Unsupported daemon relay frame: ${frame.type}`, 1008);
          return;
      }
    });

    ws.on("close", () => {
      closed = true;
      releasePending();
      if (activeChannel && this.channels.get(channelId) === activeChannel) {
        this.channels.delete(channelId);
        for (const clientWs of activeChannel.clients.values()) {
          try {
            clientWs.close(1001, "Daemon disconnected");
          } catch {
            // ignore
          }
        }
        activeChannel.clients.clear();
      }
    });
  }

  private handleClientSocket(ws: WebSocket, channelId: string): void {
    ws.on("error", () => {});

    const channel = this.channels.get(channelId);
    if (!channel || channel.daemonWs.readyState !== WebSocket.OPEN) {
      const offlineFrame: HandshakeErrorFrame = {
        type: "handshake_error",
        v: PROTOCOL_VERSION,
        code: "DAEMON_OFFLINE",
        message: "Daemon is not currently connected to relay",
      };
      try {
        ws.send(JSON.stringify(offlineFrame));
      } catch {
        // ignore
      }
      try {
        ws.close(1013, "Daemon offline");
      } catch {
        // ignore
      }
      return;
    }

    if (channel.clients.size >= this.maxClientsPerChannel) {
      try {
        ws.close(1013, "Channel client limit exceeded");
      } catch {
        // ignore
      }
      return;
    }

    const connId = `c_${crypto.randomBytes(8).toString("hex")}`;
    channel.clients.set(connId, ws);

    const openFrame: RelayOpenFrame = { type: "open", connId };
    this.sendDaemonFrame(channel.daemonWs, openFrame);

    ws.on("message", (data, isBinary) => {
      if (ws.readyState !== WebSocket.OPEN) return;
      if (isBinary) {
        channel.clients.delete(connId);
        try {
          ws.close(1003, "Binary frames are not supported");
        } catch {
          // ignore
        }
        this.sendDaemonFrame(channel.daemonWs, {
          type: "close",
          connId,
          code: 1003,
          reason: "binary_not_supported",
        });
        return;
      }
      if (channel.daemonWs.readyState !== WebSocket.OPEN || !channel.clients.has(connId)) {
        try {
          ws.close(1001, "Daemon unavailable");
        } catch {
          // ignore
        }
        return;
      }
      if (channel.daemonWs.bufferedAmount > this.maxBufferedBytes) {
        channel.clients.delete(connId);
        try {
          ws.close(1013, "Relay backpressure limit exceeded");
        } catch {
          // ignore
        }
        this.sendDaemonFrame(channel.daemonWs, {
          type: "close",
          connId,
          code: 1013,
          reason: "daemon_backpressure",
        });
        return;
      }

      // Strictly blind: NEVER parse client payloads (all application frames are E2EE).
      // Pre-check JSON-escaped byte length in O(1) memory BEFORE calling JSON.stringify.
      const payload = rawDataToUtf8(data);
      const envelopeOverhead = 40 + connId.length;
      if (
        computeJsonEscapedUtf8ByteLength(payload, Math.max(0, this.maxDaemonPayloadBytes - envelopeOverhead)) >
        Math.max(0, this.maxDaemonPayloadBytes - envelopeOverhead)
      ) {
        channel.clients.delete(connId);
        try {
          ws.close(1009, "Serialized payload exceeds relay frame limit");
        } catch {
          // ignore
        }
        this.sendDaemonFrame(channel.daemonWs, {
          type: "close",
          connId,
          code: 1009,
          reason: "payload_too_large",
        });
        return;
      }
      const dataFrame: RelayDataFrame = { type: "data", connId, payload };
      const serialized = JSON.stringify(dataFrame);
      this.onObservedFrame?.({
        direction: "client_to_daemon",
        channelId,
        connId,
        payload,
      });
      if (channel.daemonWs.readyState === WebSocket.OPEN) {
        try {
          channel.daemonWs.send(serialized);
        } catch {
          // ignore
        }
      }
    });

    ws.on("close", (code, reasonBuf) => {
      if (!channel.clients.delete(connId)) return;
      const closeFrame: RelayCloseFrame = {
        type: "close",
        connId,
        code: sanitizeCloseCode(code),
        reason: sanitizeCloseReason(reasonBuf.toString("utf8")),
      };
      this.sendDaemonFrame(channel.daemonWs, closeFrame);
    });
  }

  private sendDaemonFrame(daemonWs: WebSocket, frame: RelayOpenFrame | RelayDataFrame | RelayCloseFrame | RelayPongFrame): void {
    if (daemonWs.readyState !== WebSocket.OPEN) return;
    try {
      daemonWs.send(JSON.stringify(frame));
    } catch {
      // ignore
    }
  }
}
