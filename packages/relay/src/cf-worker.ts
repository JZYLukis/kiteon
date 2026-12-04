/**
 * Zero-Knowledge Blind Relay for Cloudflare Workers + Durable Objects.
 *
 * Uses ONLY standard Web APIs (WebCrypto Ed25519 + SHA-256) with zero Node
 * dependencies so it deploys directly via `wrangler deploy` without needing
 * `nodejs_compat`.
 */

const PROTOCOL_VERSION = 1 as const;
const KEY_BYTES = 32;
const NONCE_BYTES = 32;
const SIGNATURE_BYTES = 64;
const RELAY_CHANNEL_DOMAIN = "kiteon-relay-channel-v1";
const RELAY_DAEMON_AUTH_PREFIX = "kiteon-relay-daemon-v1|";
const RELAY_CHANNEL_ID_RE = /^[A-Za-z0-9_-]{43}$/;
const VALID_CLOSE_CODES = new Set([1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014]);
const MAX_PRE_AUTH_FRAME_BYTES = 16 * 1024;

const textEncoder = new TextEncoder();

/**
 * Computes exact UTF-8 byte length of `str` (and its JSON-escaped byte length
 * without outer quotes) in O(1) memory, aborting early once either exceeds
 * its respective ceiling. Prevents OOM amplification on Cloudflare Workers
 * Durable Objects when abusive clients send escape-heavy payloads (`\u0000`).
 */
function measurePayloadBytes(
  str: string,
  maxRawBytes: number,
  maxJsonEscapedBytes: number,
): { ok: true } | { ok: false; reason: "raw" | "escaped" } {
  let rawBytes = 0;
  let escapedBytes = 0;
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
      rawBytes += 1;
      escapedBytes += 2;
    } else if (code < 0x20) {
      rawBytes += 1;
      escapedBytes += 6;
    } else if (code < 0x80) {
      rawBytes += 1;
      escapedBytes += 1;
    } else if (code < 0x800) {
      rawBytes += 2;
      escapedBytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff) {
      if (i + 1 < str.length) {
        const next = str.charCodeAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          rawBytes += 4;
          escapedBytes += 4;
          i += 1;
        } else {
          rawBytes += 3;
          escapedBytes += 6;
        }
      } else {
        rawBytes += 3;
        escapedBytes += 6;
      }
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      rawBytes += 3;
      escapedBytes += 6;
    } else {
      rawBytes += 3;
      escapedBytes += 3;
    }
    if (rawBytes > maxRawBytes) return { ok: false, reason: "raw" };
    if (escapedBytes > maxJsonEscapedBytes) return { ok: false, reason: "escaped" };
  }
  return { ok: true };
}

export interface CfWebSocket {
  accept(): void;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  addEventListener(type: "message", listener: (ev: { data: unknown }) => void): void;
  addEventListener(type: "close", listener: (ev: { code?: number; reason?: string }) => void): void;
  addEventListener(type: "error", listener: (ev: unknown) => void): void;
}

export interface CfWebSocketPair {
  0: CfWebSocket;
  1: CfWebSocket;
}

export interface CfDurableObjectStub {
  fetch(request: Request): Promise<Response>;
}

export interface CfDurableObjectNamespace {
  idFromName(name: string): unknown;
  get(id: unknown): CfDurableObjectStub;
}

export interface CfRelayEnv {
  RELAY_ROOM: CfDurableObjectNamespace;
  RELAY_ACCESS_TOKEN?: string;
  RELAY_ALLOWED_CHANNELS?: string;
  RELAY_BASE_PATH?: string;
  RELAY_MAX_CLIENTS_PER_CHANNEL?: string;
  RELAY_MAX_PAYLOAD_BYTES?: string;
}

export interface CfRelayRoomOptions {
  authTimeoutMs?: number;
  maxClientsPerChannel?: number;
  maxPendingDaemonAuth?: number;
  maxClientPayloadBytes?: number;
  createWebSocketPair?: () => CfWebSocketPair;
  createUpgradeResponse?: (clientSocket: CfWebSocket) => Response;
}

function bytesToBase64Url(bytes: Uint8Array): string {
  let bin = "";
  for (let i = 0; i < bytes.length; i += 1) {
    bin += String.fromCharCode(bytes[i]!);
  }
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function base64UrlToBytes(str: string, expectedBytes?: number): Uint8Array {
  if (typeof str !== "string" || str.length === 0 || !/^[A-Za-z0-9_-]+$/.test(str)) {
    throw new Error("Invalid base64url encoding");
  }
  const pad = (4 - (str.length % 4)) % 4;
  const std = str.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat(pad);
  const bin = atob(std);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i += 1) {
    out[i] = bin.charCodeAt(i);
  }
  if (bytesToBase64Url(out) !== str) {
    throw new Error("Non-canonical base64url encoding");
  }
  if (expectedBytes !== undefined && out.length !== expectedBytes) {
    throw new Error(`Expected ${expectedBytes} bytes, got ${out.length}`);
  }
  return out;
}

function constantTimeEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) {
    diff |= a[i]! ^ b[i]!;
  }
  return diff === 0;
}

function concatBytes(a: Uint8Array, b: Uint8Array): Uint8Array {
  const out = new Uint8Array(a.length + b.length);
  out.set(a, 0);
  out.set(b, a.length);
  return out;
}

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  return copy.buffer;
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
  let out = "";
  let bytes = 0;
  for (const ch of clean) {
    const chBytes = textEncoder.encode(ch).byteLength;
    if (bytes + chBytes > 120) break;
    out += ch;
    bytes += chBytes;
  }
  return out;
}

function normalizeBasePath(raw?: string): string {
  if (!raw) return "";
  const trimmed = raw.trim().replace(/\/+$/, "");
  if (!trimmed || trimmed === "/") return "";
  return trimmed.startsWith("/") ? trimmed : `/${trimmed}`;
}

export function parseRelayRoute(
  urlStr: string,
  basePath?: string,
): { kind: "health" } | { kind: "ws"; role: "daemon" | "client"; channelId: string } | { kind: "bad_query" } | null {
  let url: URL;
  try {
    url = new URL(urlStr);
  } catch {
    return null;
  }
  const prefix = normalizeBasePath(basePath);
  let rel = url.pathname;
  if (prefix.length > 0) {
    if (rel === `${prefix}/health`) return { kind: "health" };
    if (!rel.startsWith(`${prefix}/`)) return null;
    rel = rel.slice(prefix.length);
  } else if (rel === "/health") {
    return { kind: "health" };
  }

  const match = /^\/(d|c)\/([A-Za-z0-9_-]{43})$/.exec(rel);
  if (!match) return null;
  if (url.search.length > 0) return { kind: "bad_query" };
  const channelId = match[2]!;
  if (!RELAY_CHANNEL_ID_RE.test(channelId)) return null;
  try {
    base64UrlToBytes(channelId, KEY_BYTES);
  } catch {
    return null;
  }
  return { kind: "ws", role: match[1] === "d" ? "daemon" : "client", channelId };
}

export async function computeRelayChannelIdWebCrypto(daemonIdentityPub: Uint8Array): Promise<string> {
  if (daemonIdentityPub.length !== KEY_BYTES) {
    throw new Error("daemonIdentityPub must be 32 bytes");
  }
  const input = concatBytes(textEncoder.encode(RELAY_CHANNEL_DOMAIN), daemonIdentityPub);
  const digest = await globalThis.crypto.subtle.digest("SHA-256", toArrayBuffer(input));
  return bytesToBase64Url(new Uint8Array(digest));
}

export async function constantTimeTokenEqualWebCrypto(expectedToken: string, candidateToken: unknown): Promise<boolean> {
  const trimmed = expectedToken.trim();
  if (trimmed.length === 0) return true;
  if (typeof candidateToken !== "string" || candidateToken.length === 0) return false;
  const expectedDigest = new Uint8Array(
    await globalThis.crypto.subtle.digest("SHA-256", toArrayBuffer(textEncoder.encode(trimmed))),
  );
  const actualDigest = new Uint8Array(
    await globalThis.crypto.subtle.digest("SHA-256", toArrayBuffer(textEncoder.encode(candidateToken))),
  );
  return constantTimeEqual(expectedDigest, actualDigest);
}

export async function verifyRelayDaemonAuthWebCrypto(
  channelId: string,
  challengeBytes: Uint8Array,
  sig: Uint8Array,
  daemonIdentityPub: Uint8Array,
): Promise<boolean> {
  if (!RELAY_CHANNEL_ID_RE.test(channelId)) return false;
  if (challengeBytes.length !== NONCE_BYTES || sig.length !== SIGNATURE_BYTES || daemonIdentityPub.length !== KEY_BYTES) {
    return false;
  }
  try {
    const expectedChannelId = await computeRelayChannelIdWebCrypto(daemonIdentityPub);
    if (!constantTimeEqual(textEncoder.encode(expectedChannelId), textEncoder.encode(channelId))) {
      return false;
    }
    const msg = concatBytes(textEncoder.encode(`${RELAY_DAEMON_AUTH_PREFIX}${channelId}`), challengeBytes);
    const key = await globalThis.crypto.subtle.importKey(
      "raw",
      toArrayBuffer(daemonIdentityPub),
      { name: "Ed25519" },
      false,
      ["verify"],
    );
    return await globalThis.crypto.subtle.verify("Ed25519", key, toArrayBuffer(sig), toArrayBuffer(msg));
  } catch {
    return false;
  }
}

function createDefaultWebSocketPair(): CfWebSocketPair {
  const PairCtor = (globalThis as unknown as { WebSocketPair?: new () => CfWebSocketPair }).WebSocketPair;
  if (!PairCtor) {
    throw new Error("WebSocketPair is only available inside Cloudflare Workers runtime");
  }
  return new PairCtor();
}

function createDefaultUpgradeResponse(clientSocket: CfWebSocket): Response {
  return new Response(null, { status: 101, webSocket: clientSocket } as ResponseInit);
}

function randomConnId(): string {
  const buf = new Uint8Array(8);
  globalThis.crypto.getRandomValues(buf);
  let hex = "";
  for (let i = 0; i < buf.length; i += 1) {
    hex += buf[i]!.toString(16).padStart(2, "0");
  }
  return `c_${hex}`;
}

function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

export class KiteonRelayRoom {
  private readonly env: Partial<CfRelayEnv>;
  private readonly authTimeoutMs: number;
  private readonly maxClientsPerChannel: number;
  private readonly maxPendingDaemonAuth: number;
  private readonly maxClientPayloadBytes: number;
  private readonly maxDaemonPayloadBytes: number;
  private readonly createWebSocketPair: () => CfWebSocketPair;
  private readonly createUpgradeResponse: (clientSocket: CfWebSocket) => Response;

  private daemonWs: CfWebSocket | null = null;
  private pendingDaemonAuthCount = 0;
  private readonly clients = new Map<string, CfWebSocket>();
  private readonly activeTimers = new Set<ReturnType<typeof setTimeout>>();

  constructor(_state: unknown, env: Partial<CfRelayEnv>, options: CfRelayRoomOptions = {}) {
    this.env = env;
    this.authTimeoutMs = options.authTimeoutMs ?? 10_000;
    const envMaxClients = Number(env.RELAY_MAX_CLIENTS_PER_CHANNEL);
    this.maxClientsPerChannel =
      options.maxClientsPerChannel ?? (Number.isInteger(envMaxClients) && envMaxClients > 0 ? envMaxClients : 16);
    this.maxPendingDaemonAuth = options.maxPendingDaemonAuth ?? 64;
    const envMaxPayload = Number(env.RELAY_MAX_PAYLOAD_BYTES);
    this.maxClientPayloadBytes =
      options.maxClientPayloadBytes ??
      (Number.isInteger(envMaxPayload) && envMaxPayload > 0 ? envMaxPayload : 12 * 1024 * 1024);
    // Keep serialized JSON envelope strictly below Cloudflare Workers' 32 MiB WebSocket frame limit.
    this.maxDaemonPayloadBytes = Math.min(this.maxClientPayloadBytes + 256 * 1024, 16 * 1024 * 1024);
    this.createWebSocketPair = options.createWebSocketPair ?? createDefaultWebSocketPair;
    this.createUpgradeResponse = options.createUpgradeResponse ?? createDefaultUpgradeResponse;
  }

  async fetch(request: Request): Promise<Response> {
    if (request.method !== "GET") {
      return new Response("Method Not Allowed", { status: 405 });
    }
    if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
      return new Response("Expected WebSocket upgrade", { status: 426 });
    }
    const route = parseRelayRoute(request.url, this.env.RELAY_BASE_PATH);
    if (!route || route.kind === "health") {
      return new Response("Not Found", { status: 404 });
    }
    if (route.kind === "bad_query") {
      return new Response("Query parameters are not allowed on relay endpoints", { status: 400 });
    }
    if (route.role === "daemon" && this.pendingDaemonAuthCount >= this.maxPendingDaemonAuth) {
      return new Response("Too Many Pending Daemon Handshakes", { status: 503 });
    }

    const pair = this.createWebSocketPair();
    const clientSide = pair[0];
    const serverSide = pair[1];
    serverSide.accept();

    if (route.role === "daemon") {
      this.handleDaemonSocket(serverSide, route.channelId);
    } else {
      this.handleClientSocket(serverSide);
    }
    return this.createUpgradeResponse(clientSide);
  }

  dispose(): void {
    for (const timer of this.activeTimers) {
      clearTimeout(timer);
    }
    this.activeTimers.clear();
    this.pendingDaemonAuthCount = 0;
    for (const ws of this.clients.values()) {
      try {
        ws.close(1001, "Relay shutting down");
      } catch {
        // ignore
      }
    }
    this.clients.clear();
    if (this.daemonWs) {
      try {
        this.daemonWs.close(1001, "Relay shutting down");
      } catch {
        // ignore
      }
      this.daemonWs = null;
    }
  }

  private sendRelayErrorAndClose(ws: CfWebSocket, code: string, message: string, closeCode = 1008): void {
    try {
      ws.send(JSON.stringify({ type: "relay_error", v: PROTOCOL_VERSION, code, message }));
    } catch {
      // ignore
    }
    try {
      ws.close(closeCode, sanitizeCloseReason(message));
    } catch {
      // ignore
    }
  }

  private handleDaemonSocket(ws: CfWebSocket, channelId: string): void {
    const challengeBytes = new Uint8Array(NONCE_BYTES);
    globalThis.crypto.getRandomValues(challengeBytes);

    let authenticated = false;
    let authInFlight = false;
    let authSettled = false;
    let closed = false;

    this.pendingDaemonAuthCount += 1;
    const releasePending = (): void => {
      if (authSettled) return;
      authSettled = true;
      this.pendingDaemonAuthCount = Math.max(0, this.pendingDaemonAuthCount - 1);
      clearTimeout(authTimer);
      this.activeTimers.delete(authTimer);
    };

    const authTimer = setTimeout(() => {
      releasePending();
      if (!authenticated && !closed) {
        closed = true;
        this.sendRelayErrorAndClose(ws, "AUTH_TIMEOUT", "Daemon authentication timed out", 1008);
      }
    }, this.authTimeoutMs);
    this.activeTimers.add(authTimer);

    try {
      ws.send(
        JSON.stringify({
          type: "relay_challenge",
          v: PROTOCOL_VERSION,
          challenge: bytesToBase64Url(challengeBytes),
        }),
      );
    } catch {
      closed = true;
      releasePending();
      try {
        ws.close(1011, "Failed to send relay challenge");
      } catch {
        // ignore
      }
      return;
    }

    ws.addEventListener("message", (ev) => {
      if (closed) return;
      if (typeof ev.data !== "string") {
        releasePending();
        closed = true;
        this.sendRelayErrorAndClose(ws, "INVALID_FRAME", "Binary frames are not supported", 1003);
        return;
      }

      if (
        !authenticated &&
        (ev.data.length > MAX_PRE_AUTH_FRAME_BYTES || textEncoder.encode(ev.data).byteLength > MAX_PRE_AUTH_FRAME_BYTES)
      ) {
        releasePending();
        closed = true;
        this.sendRelayErrorAndClose(ws, "LIMIT_EXCEEDED", "Pre-auth control frame exceeds size limit", 1009);
        return;
      }

      let frame: unknown;
      try {
        frame = JSON.parse(ev.data);
      } catch {
        releasePending();
        closed = true;
        this.sendRelayErrorAndClose(ws, "INVALID_FRAME", "Malformed JSON control frame", 1008);
        return;
      }

      if (!isRecord(frame) || typeof frame.type !== "string") {
        releasePending();
        closed = true;
        this.sendRelayErrorAndClose(ws, "INVALID_FRAME", "Missing frame type", 1008);
        return;
      }

      if (!authenticated) {
        if (authInFlight) {
          closed = true;
          this.sendRelayErrorAndClose(ws, "INVALID_FRAME", "Unexpected frame while authenticating", 1008);
          return;
        }
        releasePending();
        authInFlight = true;
        void this.completeDaemonAuth(ws, channelId, challengeBytes, frame, () => closed, () => {
          authenticated = true;
        }, () => {
          closed = true;
        });
        return;
      }

      switch (frame.type) {
        case "data": {
          if (typeof frame.connId !== "string" || typeof frame.payload !== "string") {
            closed = true;
            this.sendRelayErrorAndClose(ws, "INVALID_FRAME", "Malformed data frame", 1008);
            return;
          }
          const clientWs = this.clients.get(frame.connId);
          const measured = measurePayloadBytes(
            frame.payload,
            this.maxClientPayloadBytes,
            Number.MAX_SAFE_INTEGER,
          );
          if (!measured.ok) {
            if (clientWs) {
              this.clients.delete(frame.connId);
              try {
                clientWs.close(1009, "Forwarded payload exceeds relay size limit");
              } catch {
                // ignore
              }
            }
            try {
              ws.send(
                JSON.stringify({
                  type: "close",
                  connId: frame.connId,
                  code: 1009,
                  reason: "payload_too_large",
                }),
              );
            } catch {
              // ignore
            }
            return;
          }
          if (!clientWs) return;
          try {
            clientWs.send(frame.payload);
          } catch {
            // ignore
          }
          return;
        }
        case "close": {
          if (typeof frame.connId !== "string") {
            closed = true;
            this.sendRelayErrorAndClose(ws, "INVALID_FRAME", "Malformed close frame", 1008);
            return;
          }
          const clientWs = this.clients.get(frame.connId);
          if (!clientWs) return;
          this.clients.delete(frame.connId);
          try {
            clientWs.close(sanitizeCloseCode(frame.code), sanitizeCloseReason(frame.reason));
          } catch {
            // ignore
          }
          return;
        }
        case "ping": {
          if (typeof frame.ts !== "number" || !Number.isFinite(frame.ts)) {
            closed = true;
            this.sendRelayErrorAndClose(ws, "INVALID_FRAME", "ping requires finite numeric ts", 1008);
            return;
          }
          try {
            ws.send(JSON.stringify({ type: "pong", ts: frame.ts }));
          } catch {
            // ignore
          }
          return;
        }
        case "pong":
          return;
        default:
          closed = true;
          this.sendRelayErrorAndClose(ws, "INVALID_FRAME", `Unsupported daemon relay frame: ${frame.type}`, 1008);
          return;
      }
    });

    const onDisconnect = (): void => {
      closed = true;
      releasePending();
      if (this.daemonWs === ws) {
        this.daemonWs = null;
        for (const clientWs of this.clients.values()) {
          try {
            clientWs.close(1001, "Daemon disconnected");
          } catch {
            // ignore
          }
        }
        this.clients.clear();
      }
    };
    ws.addEventListener("close", onDisconnect);
    ws.addEventListener("error", onDisconnect);
  }

  private async completeDaemonAuth(
    ws: CfWebSocket,
    channelId: string,
    challengeBytes: Uint8Array,
    frame: Record<string, unknown>,
    isClosed: () => boolean,
    markAuthenticated: () => void,
    markClosed: () => void,
  ): Promise<void> {
    if (frame.type !== "relay_auth") {
      markClosed();
      this.sendRelayErrorAndClose(ws, "INVALID_FRAME", "Expected relay_auth frame", 1008);
      return;
    }
    if (frame.v !== PROTOCOL_VERSION) {
      markClosed();
      this.sendRelayErrorAndClose(ws, "UNSUPPORTED_VERSION", "Unsupported relay protocol version", 1008);
      return;
    }
    const tokenOk = await constantTimeTokenEqualWebCrypto(this.env.RELAY_ACCESS_TOKEN ?? "", frame.accessToken);
    if (isClosed()) return;

    let pubBytes: Uint8Array | null = null;
    let sigBytes: Uint8Array | null = null;
    let pubSigFormatError: string | null = null;
    if (typeof frame.daemonIdentityPub !== "string" || typeof frame.sig !== "string") {
      pubSigFormatError = "Missing daemonIdentityPub or sig";
    } else {
      try {
        pubBytes = base64UrlToBytes(frame.daemonIdentityPub, KEY_BYTES);
        sigBytes = base64UrlToBytes(frame.sig, SIGNATURE_BYTES);
      } catch {
        pubSigFormatError = "Malformed daemonIdentityPub or sig encoding";
      }
    }

    let channelMatches = false;
    let sigValid = false;
    if (pubBytes && sigBytes) {
      const expectedChannelId = await computeRelayChannelIdWebCrypto(pubBytes);
      if (isClosed()) return;
      channelMatches = constantTimeEqual(textEncoder.encode(expectedChannelId), textEncoder.encode(channelId));
      if (channelMatches) {
        sigValid = await verifyRelayDaemonAuthWebCrypto(channelId, challengeBytes, sigBytes, pubBytes);
        if (isClosed()) return;
      }
    }

    // Uniform UNAUTHORIZED response when accessToken fails prevents online channel/signature oracle probing.
    if (!tokenOk) {
      markClosed();
      this.sendRelayErrorAndClose(ws, "UNAUTHORIZED", "Invalid or missing relay access token", 1008);
      return;
    }
    if (pubSigFormatError) {
      markClosed();
      this.sendRelayErrorAndClose(ws, "INVALID_FRAME", pubSigFormatError, 1008);
      return;
    }
    if (!channelMatches) {
      markClosed();
      this.sendRelayErrorAndClose(ws, "CHANNEL_MISMATCH", "Daemon identity does not match channelId", 1008);
      return;
    }
    if (!sigValid) {
      markClosed();
      this.sendRelayErrorAndClose(ws, "INVALID_SIGNATURE", "Daemon challenge signature verification failed", 1008);
      return;
    }

    const previousDaemon = this.daemonWs;
    this.daemonWs = null;
    if (previousDaemon) {
      for (const clientWs of this.clients.values()) {
        try {
          clientWs.close(1012, "Daemon uplink replaced");
        } catch {
          // ignore
        }
      }
      this.clients.clear();
      try {
        previousDaemon.close(4001, "Replaced by newer daemon uplink");
      } catch {
        // ignore
      }
    }

    markAuthenticated();
    this.daemonWs = ws;
    try {
      ws.send(JSON.stringify({ type: "relay_ready", v: PROTOCOL_VERSION, channelId }));
    } catch {
      markClosed();
      if (this.daemonWs === ws) {
        this.daemonWs = null;
      }
      try {
        ws.close(1011, "Failed to deliver relay_ready");
      } catch {
        // ignore
      }
    }
  }

  private sendClientOfflineAndClose(ws: CfWebSocket): void {
    try {
      ws.send(
        JSON.stringify({
          type: "handshake_error",
          v: PROTOCOL_VERSION,
          code: "DAEMON_OFFLINE",
          message: "Daemon is not currently connected to relay",
        }),
      );
    } catch {
      // ignore
    }
    try {
      ws.close(1013, "Daemon offline");
    } catch {
      // ignore
    }
  }

  private handleClientSocket(ws: CfWebSocket): void {
    const daemonWs = this.daemonWs;
    if (!daemonWs) {
      this.sendClientOfflineAndClose(ws);
      return;
    }

    if (this.clients.size >= this.maxClientsPerChannel) {
      try {
        ws.send(
          JSON.stringify({
            type: "handshake_error",
            v: PROTOCOL_VERSION,
            code: "UNAUTHORIZED",
            message: "Too many clients connected to relay channel",
          }),
        );
      } catch {
        // ignore
      }
      try {
        ws.close(1013, "Too many clients connected to relay channel");
      } catch {
        // ignore
      }
      return;
    }

    const connId = randomConnId();
    this.clients.set(connId, ws);
    try {
      daemonWs.send(JSON.stringify({ type: "open", connId }));
    } catch {
      this.clients.delete(connId);
      this.sendClientOfflineAndClose(ws);
      return;
    }

    ws.addEventListener("message", (ev) => {
      if (typeof ev.data !== "string") {
        try {
          ws.close(1003, "Binary frames are not supported");
        } catch {
          // ignore
        }
        return;
      }
      // Pre-check BOTH raw UTF-8 length and JSON-escaped length in O(1) memory
      // BEFORE allocating JSON.stringify / Uint8Array copies.
      const envelopeOverhead = 40 + connId.length;
      const measured = measurePayloadBytes(
        ev.data,
        this.maxClientPayloadBytes,
        Math.max(0, this.maxDaemonPayloadBytes - envelopeOverhead),
      );
      if (!measured.ok) {
        const closeReason =
          measured.reason === "escaped"
            ? "Serialized payload exceeds relay frame limit"
            : "Payload exceeds relay size limit";
        if (this.daemonWs === daemonWs && this.clients.delete(connId)) {
          try {
            daemonWs.send(
              JSON.stringify({
                type: "close",
                connId,
                code: 1009,
                reason: "payload_too_large",
              }),
            );
          } catch {
            // ignore
          }
        } else {
          this.clients.delete(connId);
        }
        try {
          ws.close(1009, closeReason);
        } catch {
          // ignore
        }
        return;
      }
      if (this.daemonWs !== daemonWs || !this.clients.has(connId)) {
        try {
          ws.close(1001, "Daemon unavailable");
        } catch {
          // ignore
        }
        return;
      }
      // Strictly blind forwarding: never inspect or parse client E2EE payloads.
      const serialized = JSON.stringify({ type: "data", connId, payload: ev.data });
      try {
        daemonWs.send(serialized);
      } catch {
        this.clients.delete(connId);
        try {
          ws.close(1001, "Daemon unavailable");
        } catch {
          // ignore
        }
      }
    });

    const onDisconnect = (ev?: { code?: number; reason?: string }): void => {
      if (!this.clients.delete(connId)) return;
      if (this.daemonWs === daemonWs) {
        try {
          daemonWs.send(
            JSON.stringify({
              type: "close",
              connId,
              code: sanitizeCloseCode(ev?.code),
              reason: sanitizeCloseReason(ev?.reason),
            }),
          );
        } catch {
          // ignore
        }
      }
    };
    ws.addEventListener("close", onDisconnect);
    ws.addEventListener("error", () => onDisconnect());
  }
}

export async function handleCfRelayFetch(request: Request, env: CfRelayEnv): Promise<Response> {
  const route = parseRelayRoute(request.url, env.RELAY_BASE_PATH);
  if (!route) {
    return new Response("Not Found", { status: 404 });
  }
  if (request.method !== "GET") {
    return new Response("Method Not Allowed", { status: 405 });
  }
  if (route.kind === "health") {
    return new Response(JSON.stringify({ ok: true, service: "kiteon-relay", v: PROTOCOL_VERSION }), {
      status: 200,
      headers: { "content-type": "application/json", "cache-control": "no-store" },
    });
  }
  if (route.kind === "bad_query") {
    return new Response("Query parameters are not allowed on relay endpoints", { status: 400 });
  }
  if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
    return new Response("Expected WebSocket upgrade", { status: 426 });
  }
  const allowedRaw = env.RELAY_ALLOWED_CHANNELS?.trim() ?? "";
  if (allowedRaw.length > 0) {
    const allowedChannels = new Set(
      allowedRaw
        .split(",")
        .map((s) => s.trim())
        .filter((s) => s.length > 0),
    );
    if (!allowedChannels.has(route.channelId)) {
      return new Response("Forbidden", { status: 403 });
    }
  }
  const configuredToken = env.RELAY_ACCESS_TOKEN?.trim() ?? "";
  if (route.role === "daemon" && configuredToken.length > 0 && request.headers.has("x-kiteon-relay-token")) {
    const tokenOk = await constantTimeTokenEqualWebCrypto(
      configuredToken,
      request.headers.get("x-kiteon-relay-token"),
    );
    if (!tokenOk) {
      return new Response("Unauthorized", { status: 401 });
    }
  }
  const roomId = env.RELAY_ROOM.idFromName(route.channelId);
  return env.RELAY_ROOM.get(roomId).fetch(request);
}

export default {
  fetch: handleCfRelayFetch,
};
