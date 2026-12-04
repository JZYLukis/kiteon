import crypto from "node:crypto";
import http from "node:http";
import net from "node:net";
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

/** @internal Test-only hook payload for inspecting forwarded relay frames. */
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
  maxTotalClients?: number;
  maxClientsPerIp?: number;
  clientUpgradeRateLimitPerIp?: number;
  clientUpgradeRateWindowMs?: number;
  maxPendingDaemonAuth?: number;
  maxPendingDaemonAuthPerIp?: number;
  authFailureLimitPerIp?: number;
  authFailureWindowMs?: number;
  heartbeatIntervalMs?: number;
  trustProxy?: boolean;
  maxClientPayloadBytes?: number;
  maxBufferedBytes?: number;
  /** @internal Test-only hook; ignored when NODE_ENV === "production". */
  onObservedFrame?: (event: ObservedRelayFrame) => void;
}

interface ActiveChannel {
  channelId: string;
  daemonWs: WebSocket;
  clients: Map<string, WebSocket>;
}

interface PendingDaemonEntry {
  ws: WebSocket;
  ipKey: string;
  tokenPrechecked: boolean;
  evict: () => void;
}

const VALID_CLOSE_CODES = new Set([1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014]);
const MAX_PRE_AUTH_FRAME_BYTES = 16 * 1024;
const MAX_TRACKED_IPS = 4096;

function expandIpv6ToGroups(ip: string): string[] | null {
  const parts = ip.split("::");
  if (parts.length > 2) return null;

  const parseSegment = (seg: string): string[] | null => {
    if (!seg) return [];
    const tokens = seg.split(":");
    const out: string[] = [];
    for (let i = 0; i < tokens.length; i += 1) {
      const tok = tokens[i]!;
      if (tok.includes(".")) {
        if (i !== tokens.length - 1 || !net.isIPv4(tok)) return null;
        const octets = tok.split(".").map((o) => Number(o));
        out.push(((octets[0]! << 8) | octets[1]!).toString(16).padStart(4, "0"));
        out.push(((octets[2]! << 8) | octets[3]!).toString(16).padStart(4, "0"));
      } else {
        if (!/^[0-9a-fA-F]{1,4}$/.test(tok)) return null;
        out.push(tok.toLowerCase().padStart(4, "0"));
      }
    }
    return out;
  };

  if (parts.length === 1) {
    const groups = parseSegment(parts[0]!);
    return groups && groups.length === 8 ? groups : null;
  }

  const left = parseSegment(parts[0]!);
  const right = parseSegment(parts[1]!);
  if (!left || !right) return null;
  const missing = 8 - left.length - right.length;
  if (missing < 1) return null;
  return [...left, ...Array<string>(missing).fill("0000"), ...right];
}

export function normalizeClientIpKey(rawIp: string | undefined): string {
  if (!rawIp) return "unknown";
  let ip = rawIp.trim();
  const zoneIdx = ip.indexOf("%");
  if (zoneIdx >= 0) {
    ip = ip.slice(0, zoneIdx);
  }
  if (ip.toLowerCase().startsWith("::ffff:")) {
    const v4Candidate = ip.slice(7);
    if (net.isIPv4(v4Candidate)) {
      return `v4:${v4Candidate}`;
    }
  }
  if (net.isIPv4(ip)) {
    return `v4:${ip}`;
  }
  if (net.isIPv6(ip)) {
    const groups = expandIpv6ToGroups(ip);
    if (groups) {
      return `v6:${groups.slice(0, 4).join(":")}/64`;
    }
    return `v6:${ip.toLowerCase()}`;
  }
  return "unknown";
}

function getHeaderSingleValue(value: string | string[] | undefined): string | null {
  if (value === undefined) return null;
  if (Array.isArray(value)) {
    return value.length === 1 ? value[0]! : "";
  }
  return value;
}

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
  private readonly maxTotalClients: number;
  private readonly maxClientsPerIp: number;
  private readonly clientUpgradeRateLimitPerIp: number;
  private readonly clientUpgradeRateWindowMs: number;
  private readonly maxPendingDaemonAuth: number;
  private readonly maxPendingDaemonAuthPerIp: number;
  private readonly authFailureLimitPerIp: number;
  private readonly authFailureWindowMs: number;
  private readonly heartbeatIntervalMs: number;
  private readonly trustProxy: boolean;
  private readonly maxClientPayloadBytes: number;
  private readonly maxDaemonPayloadBytes: number;
  private readonly maxBufferedBytes: number;
  private readonly onObservedFrame?: (event: ObservedRelayFrame) => void;

  private httpServer: http.Server | null = null;
  private daemonWss: WebSocketServer | null = null;
  private clientWss: WebSocketServer | null = null;
  private heartbeatTimer: NodeJS.Timeout | null = null;
  private readonly channels = new Map<string, ActiveChannel>();
  private readonly pendingAuthTimers = new Set<NodeJS.Timeout>();
  private readonly pendingDaemonEntries = new Set<PendingDaemonEntry>();
  private readonly pendingDaemonPerIp = new Map<string, number>();
  private readonly clientsPerIp = new Map<string, number>();
  private readonly clientUpgradeHistory = new Map<string, number[]>();
  private readonly daemonUpgradeHistory = new Map<string, number[]>();
  private readonly authFailuresByIp = new Map<string, number[]>();
  private readonly socketAlive = new WeakMap<WebSocket, boolean>();
  private totalClientCount = 0;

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
    this.maxTotalClients = options.maxTotalClients ?? 256;
    this.maxClientsPerIp = options.maxClientsPerIp ?? 16;
    this.clientUpgradeRateLimitPerIp = options.clientUpgradeRateLimitPerIp ?? 60;
    this.clientUpgradeRateWindowMs = options.clientUpgradeRateWindowMs ?? 10_000;
    this.maxPendingDaemonAuth = options.maxPendingDaemonAuth ?? 64;
    this.maxPendingDaemonAuthPerIp = options.maxPendingDaemonAuthPerIp ?? 4;
    this.authFailureLimitPerIp = options.authFailureLimitPerIp ?? 10;
    this.authFailureWindowMs = options.authFailureWindowMs ?? 60_000;
    this.heartbeatIntervalMs = options.heartbeatIntervalMs ?? 30_000;
    this.trustProxy = options.trustProxy ?? false;
    this.maxClientPayloadBytes = options.maxClientPayloadBytes ?? 12 * 1024 * 1024;
    this.maxDaemonPayloadBytes = this.maxClientPayloadBytes + 256 * 1024;
    this.maxBufferedBytes = options.maxBufferedBytes ?? 16 * 1024 * 1024;
    this.onObservedFrame = process.env.NODE_ENV === "production" ? undefined : options.onObservedFrame;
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
        const channels = this.channels.size;
        const pendingDaemonAuth = this.pendingDaemonEntries.size;
        const totalClients = this.totalClientCount;
        const degraded =
          channels >= this.maxChannels ||
          pendingDaemonAuth >= this.maxPendingDaemonAuth ||
          totalClients >= this.maxTotalClients;
        res.writeHead(200, { "content-type": "application/json", "cache-control": "no-store" });
        res.end(
          JSON.stringify({
            ok: true,
            service: "kiteon-relay",
            v: PROTOCOL_VERSION,
            channels,
            maxChannels: this.maxChannels,
            pendingDaemonAuth,
            maxPendingDaemonAuth: this.maxPendingDaemonAuth,
            totalClients,
            maxTotalClients: this.maxTotalClients,
            degraded,
          }),
        );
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

      const ipKey = this.getClientIpKey(req);
      const now = Date.now();

      if (route.role === "daemon") {
        if (this.isIpAuthThrottled(ipKey, now)) {
          rejectUpgrade(socket, 429, "Too Many Failed Daemon Auth Attempts");
          return;
        }

        let tokenPrechecked = false;
        const rawHeaderToken = req.headers["x-kiteon-relay-token"];
        if (rawHeaderToken !== undefined) {
          const singleHeaderToken = getHeaderSingleValue(rawHeaderToken);
          if (this.accessTokenHash) {
            if (!singleHeaderToken || !this.verifyAccessToken(singleHeaderToken)) {
              this.recordIpAuthFailure(ipKey, now);
              rejectUpgrade(socket, 401, "Unauthorized");
              return;
            }
            tokenPrechecked = true;
          }
        }

        if (!tokenPrechecked) {
          const ipPending = this.pendingDaemonPerIp.get(ipKey) ?? 0;
          if (ipPending >= this.maxPendingDaemonAuthPerIp) {
            rejectUpgrade(socket, 429, "Too Many Pending Daemon Handshakes");
            return;
          }
          const daemonRateLimit = Math.max(20, this.maxPendingDaemonAuthPerIp * 5);
          if (!this.consumeRateLimit(this.daemonUpgradeHistory, ipKey, daemonRateLimit, this.clientUpgradeRateWindowMs, now)) {
            rejectUpgrade(socket, 429, "Too Many Daemon Upgrade Requests");
            return;
          }
        }

        const reservedSlots =
          this.accessTokenHash && this.maxPendingDaemonAuth >= 2
            ? Math.max(1, Math.floor(this.maxPendingDaemonAuth * 0.25))
            : 0;
        const unauthPoolLimit = Math.max(1, this.maxPendingDaemonAuth - reservedSlots);
        let unauthPendingCount = 0;
        for (const entry of this.pendingDaemonEntries) {
          if (!entry.tokenPrechecked) {
            unauthPendingCount += 1;
          }
        }

        if (tokenPrechecked) {
          if (this.pendingDaemonEntries.size >= this.maxPendingDaemonAuth) {
            const victim = this.selectPendingDaemonEvictionVictim();
            if (!victim) {
              rejectUpgrade(socket, 503, "Too Many Pending Daemon Handshakes");
              return;
            }
            victim.evict();
          }
        } else if (unauthPendingCount >= unauthPoolLimit || this.pendingDaemonEntries.size >= this.maxPendingDaemonAuth) {
          const victim = this.selectPendingDaemonEvictionVictim();
          if (!victim) {
            rejectUpgrade(socket, 503, "Too Many Pending Daemon Handshakes");
            return;
          }
          victim.evict();
        }

        if ("setNoDelay" in socket && typeof socket.setNoDelay === "function") {
          socket.setNoDelay(true);
        }
        daemonWss.handleUpgrade(req, socket, head, (ws) => {
          this.handleDaemonSocket(ws, route.channelId, ipKey, tokenPrechecked);
        });
        return;
      }

      if (!this.consumeRateLimit(this.clientUpgradeHistory, ipKey, this.clientUpgradeRateLimitPerIp, this.clientUpgradeRateWindowMs, now)) {
        rejectUpgrade(socket, 429, "Too Many Client Upgrade Requests");
        return;
      }
      if ((this.clientsPerIp.get(ipKey) ?? 0) >= this.maxClientsPerIp) {
        rejectUpgrade(socket, 429, "Too Many Client Connections From IP");
        return;
      }
      if (this.totalClientCount >= this.maxTotalClients) {
        rejectUpgrade(socket, 503, "Relay Client Capacity Reached");
        return;
      }

      if ("setNoDelay" in socket && typeof socket.setNoDelay === "function") {
        socket.setNoDelay(true);
      }
      clientWss.handleUpgrade(req, socket, head, (ws) => {
        this.handleClientSocket(ws, route.channelId, ipKey);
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
    if (this.heartbeatIntervalMs > 0) {
      this.heartbeatTimer = setInterval(() => {
        this.runHeartbeatSweep();
      }, this.heartbeatIntervalMs);
      this.heartbeatTimer.unref();
    }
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

  get pendingDaemonAuthCount(): number {
    return this.pendingDaemonEntries.size;
  }

  get activeClientCount(): number {
    return this.totalClientCount;
  }

  getClientCount(channelId: string): number {
    return this.channels.get(channelId)?.clients.size ?? 0;
  }

  async stop(): Promise<void> {
    if (this.heartbeatTimer) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = null;
    }

    for (const timer of this.pendingAuthTimers) {
      clearTimeout(timer);
    }
    this.pendingAuthTimers.clear();
    this.pendingDaemonEntries.clear();
    this.pendingDaemonPerIp.clear();
    this.clientsPerIp.clear();
    this.clientUpgradeHistory.clear();
    this.daemonUpgradeHistory.clear();
    this.authFailuresByIp.clear();
    this.totalClientCount = 0;

    for (const channel of this.channels.values()) {
      for (const clientWs of channel.clients.values()) {
        this.closeSocketWithTerminateFallback(clientWs, 1001, "Relay shutting down");
      }
      channel.clients.clear();
      this.closeSocketWithTerminateFallback(channel.daemonWs, 1001, "Relay shutting down");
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
      await new Promise<void>((resolve) => {
        httpServer.close(() => resolve());
        httpServer.closeAllConnections?.();
      });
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

  private getClientIpKey(req: http.IncomingMessage): string {
    if (this.trustProxy) {
      const xff = getHeaderSingleValue(req.headers["x-forwarded-for"]);
      if (xff) {
        const firstHop = xff.split(",")[0]?.trim();
        if (firstHop && net.isIP(firstHop) !== 0) {
          return normalizeClientIpKey(firstHop);
        }
      }
    }
    return normalizeClientIpKey(req.socket.remoteAddress);
  }

  private consumeRateLimit(
    map: Map<string, number[]>,
    key: string,
    limit: number,
    windowMs: number,
    now: number,
  ): boolean {
    if (limit <= 0) return false;
    const cutoff = now - windowMs;
    const existing = map.get(key);
    const active = existing ? existing.filter((ts) => ts > cutoff) : [];
    if (active.length >= limit) {
      map.set(key, active);
      return false;
    }
    if (!existing && map.size >= MAX_TRACKED_IPS) {
      this.pruneTimestampMap(map, cutoff);
      if (map.size >= MAX_TRACKED_IPS) {
        const oldestKey = map.keys().next().value;
        if (oldestKey !== undefined) map.delete(oldestKey);
      }
    }
    active.push(now);
    map.set(key, active);
    return true;
  }

  private pruneTimestampMap(map: Map<string, number[]>, cutoff: number): void {
    for (const [k, list] of map) {
      const kept = list.filter((ts) => ts > cutoff);
      if (kept.length === 0) {
        map.delete(k);
      } else if (kept.length !== list.length) {
        map.set(k, kept);
      }
    }
  }

  private isIpAuthThrottled(ipKey: string, now: number): boolean {
    const existing = this.authFailuresByIp.get(ipKey);
    if (!existing) return false;
    const cutoff = now - this.authFailureWindowMs;
    const active = existing.filter((ts) => ts > cutoff);
    if (active.length === 0) {
      this.authFailuresByIp.delete(ipKey);
      return false;
    }
    if (active.length !== existing.length) {
      this.authFailuresByIp.set(ipKey, active);
    }
    return active.length >= this.authFailureLimitPerIp;
  }

  private recordIpAuthFailure(ipKey: string, now: number): void {
    const cutoff = now - this.authFailureWindowMs;
    const existing = this.authFailuresByIp.get(ipKey);
    const active = existing ? existing.filter((ts) => ts > cutoff) : [];
    if (!existing && this.authFailuresByIp.size >= MAX_TRACKED_IPS) {
      this.pruneTimestampMap(this.authFailuresByIp, cutoff);
      if (this.authFailuresByIp.size >= MAX_TRACKED_IPS) {
        const oldestKey = this.authFailuresByIp.keys().next().value;
        if (oldestKey !== undefined) this.authFailuresByIp.delete(oldestKey);
      }
    }
    active.push(now);
    this.authFailuresByIp.set(ipKey, active);
  }

  private selectPendingDaemonEvictionVictim(): PendingDaemonEntry | null {
    let fallback: PendingDaemonEntry | null = null;
    for (const entry of this.pendingDaemonEntries) {
      if (entry.tokenPrechecked) continue;
      if (!fallback) fallback = entry;
      if ((this.pendingDaemonPerIp.get(entry.ipKey) ?? 0) > 1) {
        return entry;
      }
    }
    return fallback;
  }

  private runHeartbeatSweep(): void {
    for (const channel of this.channels.values()) {
      const daemonWs = channel.daemonWs;
      if (daemonWs.readyState === WebSocket.OPEN) {
        if (this.socketAlive.get(daemonWs) === false) {
          try {
            daemonWs.terminate();
          } catch {
            // ignore
          }
        } else {
          this.socketAlive.set(daemonWs, false);
          try {
            daemonWs.ping();
          } catch {
            // ignore
          }
        }
      }

      for (const clientWs of channel.clients.values()) {
        if (clientWs.readyState === WebSocket.OPEN) {
          if (this.socketAlive.get(clientWs) === false) {
            try {
              clientWs.terminate();
            } catch {
              // ignore
            }
          } else {
            this.socketAlive.set(clientWs, false);
            try {
              clientWs.ping();
            } catch {
              // ignore
            }
          }
        } else if (clientWs.readyState === WebSocket.CLOSING && this.socketAlive.get(clientWs) === false) {
          try {
            clientWs.terminate();
          } catch {
            // ignore
          }
        }
      }
    }
  }

  private closeSocketWithTerminateFallback(
    ws: WebSocket,
    code: number,
    reason: string,
    graceMs = 250,
  ): void {
    if (ws.readyState === WebSocket.CLOSED) return;
    try {
      ws.close(sanitizeCloseCode(code), sanitizeCloseReason(reason));
    } catch {
      try {
        ws.terminate();
      } catch {
        // ignore
      }
      return;
    }
    if ((ws.readyState as number) !== WebSocket.CLOSED) {
      const killTimer = setTimeout(() => {
        if (ws.readyState !== WebSocket.CLOSED) {
          try {
            ws.terminate();
          } catch {
            // ignore
          }
        }
      }, graceMs);
      killTimer.unref();
      ws.once("close", () => clearTimeout(killTimer));
    }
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
    this.closeSocketWithTerminateFallback(ws, closeCode, message);
  }

  private handleDaemonSocket(ws: WebSocket, channelId: string, ipKey: string, tokenPrechecked: boolean): void {
    ws.on("error", () => {});
    this.socketAlive.set(ws, true);
    ws.on("pong", () => {
      this.socketAlive.set(ws, true);
    });
    ws.on("ping", () => {
      this.socketAlive.set(ws, true);
    });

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

    const releasePending = (): void => {
      if (authSettled) return;
      authSettled = true;
      this.pendingDaemonEntries.delete(pendingEntry);
      const currentIpCount = this.pendingDaemonPerIp.get(ipKey) ?? 0;
      if (currentIpCount <= 1) {
        this.pendingDaemonPerIp.delete(ipKey);
      } else {
        this.pendingDaemonPerIp.set(ipKey, currentIpCount - 1);
      }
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
          this.closeSocketWithTerminateFallback(clientWs, 1001, "Daemon disconnected");
        }
        activeChannel.clients.clear();
        activeChannel = null;
      }
      this.sendRelayErrorAndClose(ws, code, message, closeCode);
    };

    const pendingEntry: PendingDaemonEntry = {
      ws,
      ipKey,
      tokenPrechecked,
      evict: () => {
        failDaemon("LIMIT_EXCEEDED", "Pending daemon handshake evicted due to relay capacity", 1013);
      },
    };
    this.pendingDaemonEntries.add(pendingEntry);
    this.pendingDaemonPerIp.set(ipKey, (this.pendingDaemonPerIp.get(ipKey) ?? 0) + 1);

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
      this.socketAlive.set(ws, true);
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

        const tokenOk = this.verifyAccessToken(frame.accessToken);
        let pubBytes: Uint8Array | null = null;
        let sigBytes: Uint8Array | null = null;
        let pubSigFormatError: string | null = null;
        if (typeof frame.daemonIdentityPub !== "string" || typeof frame.sig !== "string") {
          pubSigFormatError = "Missing daemonIdentityPub or sig";
        } else {
          try {
            pubBytes = fromBase64Url(frame.daemonIdentityPub, KEY_BYTES);
            sigBytes = fromBase64Url(frame.sig, SIGNATURE_BYTES);
          } catch {
            pubSigFormatError = "Malformed daemonIdentityPub or sig encoding";
          }
        }

        let channelMatches = false;
        let sigValid = false;
        if (pubBytes && sigBytes) {
          const expectedChannelId = computeRelayChannelId(pubBytes);
          channelMatches = timingSafeEqualBytes(Buffer.from(expectedChannelId, "utf8"), Buffer.from(channelId, "utf8"));
          if (channelMatches) {
            sigValid = verifyRelayDaemonAuth(channelId, challengeBytes, sigBytes, pubBytes);
          }
        }

        // Uniform UNAUTHORIZED response when accessToken fails prevents online channel/signature oracle probing.
        if (!tokenOk) {
          this.recordIpAuthFailure(ipKey, Date.now());
          failDaemon("UNAUTHORIZED", "Invalid or missing relay access token", 1008);
          return;
        }
        if (pubSigFormatError) {
          failDaemon("INVALID_FRAME", pubSigFormatError, 1008);
          return;
        }
        if (!channelMatches) {
          failDaemon("CHANNEL_MISMATCH", "Daemon identity does not match channelId", 1008);
          return;
        }
        if (!sigValid) {
          this.recordIpAuthFailure(ipKey, Date.now());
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
            this.closeSocketWithTerminateFallback(clientWs, 1012, "Daemon uplink replaced");
          }
          existing.clients.clear();
          this.closeSocketWithTerminateFallback(existing.daemonWs, 4001, "Replaced by newer daemon uplink");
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
          const clientWs = channel.clients.get(frame.connId);
          if (Buffer.byteLength(frame.payload, "utf8") > this.maxClientPayloadBytes) {
            if (clientWs) {
              channel.clients.delete(frame.connId);
              this.closeSocketWithTerminateFallback(clientWs, 1009, "Forwarded payload exceeds relay size limit");
            }
            this.sendDaemonFrame(ws, {
              type: "close",
              connId: frame.connId,
              code: 1009,
              reason: "payload_too_large",
            });
            return;
          }
          if (!clientWs || clientWs.readyState !== WebSocket.OPEN) return;
          if (clientWs.bufferedAmount > this.maxBufferedBytes) {
            channel.clients.delete(frame.connId);
            this.closeSocketWithTerminateFallback(clientWs, 1013, "Client backpressure limit exceeded");
            this.sendDaemonFrame(ws, {
              type: "close",
              connId: frame.connId,
              code: 1013,
              reason: "client_backpressure",
            });
            return;
          }
          this.notifyObservedFrame({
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
          this.closeSocketWithTerminateFallback(
            clientWs,
            sanitizeCloseCode(frame.code),
            sanitizeCloseReason(frame.reason),
          );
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
          this.closeSocketWithTerminateFallback(clientWs, 1001, "Daemon disconnected");
        }
        activeChannel.clients.clear();
      }
    });
  }

  private handleClientSocket(ws: WebSocket, channelId: string, ipKey: string): void {
    let payloadTooLargeError = false;
    ws.on("error", (err: Error & { code?: unknown }) => {
      if (err && err.code === "WS_ERR_UNSUPPORTED_MESSAGE_LENGTH") {
        payloadTooLargeError = true;
        this.closeSocketWithTerminateFallback(ws, 1009, "Payload exceeds relay size limit");
      }
    });
    this.socketAlive.set(ws, true);
    ws.on("pong", () => {
      this.socketAlive.set(ws, true);
    });
    ws.on("ping", () => {
      this.socketAlive.set(ws, true);
    });

    this.totalClientCount += 1;
    this.clientsPerIp.set(ipKey, (this.clientsPerIp.get(ipKey) ?? 0) + 1);
    let clientSlotReleased = false;
    const releaseClientSlot = (): void => {
      if (clientSlotReleased) return;
      clientSlotReleased = true;
      this.totalClientCount = Math.max(0, this.totalClientCount - 1);
      const currentIpClients = this.clientsPerIp.get(ipKey) ?? 0;
      if (currentIpClients <= 1) {
        this.clientsPerIp.delete(ipKey);
      } else {
        this.clientsPerIp.set(ipKey, currentIpClients - 1);
      }
    };
    ws.once("close", releaseClientSlot);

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
      this.closeSocketWithTerminateFallback(ws, 1013, "Daemon offline");
      return;
    }

    if (channel.clients.size >= this.maxClientsPerChannel) {
      const limitFrame: HandshakeErrorFrame = {
        type: "handshake_error",
        v: PROTOCOL_VERSION,
        code: "UNAUTHORIZED",
        message: "Too many clients connected to relay channel",
      };
      try {
        ws.send(JSON.stringify(limitFrame));
      } catch {
        // ignore
      }
      this.closeSocketWithTerminateFallback(ws, 1013, "Too many clients connected to relay channel");
      return;
    }

    const connId = `c_${crypto.randomBytes(8).toString("hex")}`;
    channel.clients.set(connId, ws);

    const openFrame: RelayOpenFrame = { type: "open", connId };
    this.sendDaemonFrame(channel.daemonWs, openFrame);

    ws.on("message", (data, isBinary) => {
      this.socketAlive.set(ws, true);
      if (ws.readyState !== WebSocket.OPEN) return;
      if (isBinary) {
        channel.clients.delete(connId);
        this.closeSocketWithTerminateFallback(ws, 1003, "Binary frames are not supported");
        this.sendDaemonFrame(channel.daemonWs, {
          type: "close",
          connId,
          code: 1003,
          reason: "binary_not_supported",
        });
        return;
      }
      if (channel.daemonWs.readyState !== WebSocket.OPEN || !channel.clients.has(connId)) {
        this.closeSocketWithTerminateFallback(ws, 1001, "Daemon unavailable");
        return;
      }
      if (channel.daemonWs.bufferedAmount > this.maxBufferedBytes) {
        channel.clients.delete(connId);
        this.closeSocketWithTerminateFallback(ws, 1013, "Relay backpressure limit exceeded");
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
        this.closeSocketWithTerminateFallback(ws, 1009, "Serialized payload exceeds relay frame limit");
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
      this.notifyObservedFrame({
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
      const closeFrame: RelayCloseFrame = payloadTooLargeError
        ? {
            type: "close",
            connId,
            code: 1009,
            reason: "payload_too_large",
          }
        : {
            type: "close",
            connId,
            code: sanitizeCloseCode(code),
            reason: sanitizeCloseReason(reasonBuf.toString("utf8")),
          };
      this.sendDaemonFrame(channel.daemonWs, closeFrame);
    });
  }

  private notifyObservedFrame(event: ObservedRelayFrame): void {
    if (!this.onObservedFrame || process.env.NODE_ENV === "production") return;
    this.onObservedFrame(event);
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
