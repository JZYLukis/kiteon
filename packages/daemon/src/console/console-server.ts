import crypto from "node:crypto";
import http, { IncomingMessage, ServerResponse } from "node:http";
import {
  DesktopShortcutStatus,
  getDesktopShortcutStatus,
  updateDesktopShortcuts,
} from "../runtime/desktop-shortcuts.js";
import { DaemonHostConfigPatch } from "../runtime/host-config.js";
import { DaemonHub, PairingOfferSnapshot } from "../runtime/daemon-hub.js";
import { DaemonLogLevel } from "../runtime/log-hub.js";
import { CONSOLE_APP_JS, CONSOLE_LOCKED_JS } from "./console-client-js.js";
import { CONSOLE_ORCA_PAIRING_JS } from "./console-orca-js.js";
import { OrcaPairingRouteHandler } from "./orca-pairing-routes.js";
import {
  BRAND_MARK_SVG,
  CONSOLE_APP_HTML,
  CONSOLE_CSS,
  CONSOLE_LOCKED_HTML,
} from "./console-style.js";
import {
  buildConsoleHeaders,
  CONSOLE_COOKIE_NAME,
  isJsonContentType,
  isValidLoopbackHostHeader,
  isValidLoopbackOriginHeader,
  parseCookieValues,
  stripForbiddenObjectKeys,
  timingSafeStringEqual,
} from "./security.js";

export interface KiteonConsoleServerOptions {
  hub: DaemonHub;
  port?: number;
  explicitPort?: boolean;
  ipcSecret?: string;
  sessionIdleTtlMs?: number;
  sessionMaxTtlMs?: number;
  onFocusRequest?: (targetTab?: "pairing") => void;
  onRequestQuit?: () => void;
  getShortcuts?: () => Promise<DesktopShortcutStatus>;
  setShortcuts?: (mutation: { desktopShortcut?: boolean; autoStart?: boolean }) => Promise<DesktopShortcutStatus>;
}

interface PendingLaunchToken {
  expiresAt: number;
}

interface ActiveSession {
  createdAt: number;
  lastSeenAt: number;
}

interface CachedPairingSvg {
  svg: string;
  expiresAt: number;
}

const DEFAULT_CONSOLE_PORT = 8766;
const MAX_JSON_BODY_BYTES = 64 * 1024;
const MAX_PENDING_LAUNCH_TOKENS = 16;
const MAX_ACTIVE_SESSIONS = 16;
const SESSION_IDLE_TTL_MS = 24 * 60 * 60 * 1000;
const SESSION_MAX_TTL_MS = 7 * 24 * 60 * 60 * 1000;
const MAX_CACHED_PAIRING_SVGS = 16;
const OFFER_ID_RE = /^[a-f0-9]{16,32}$/;

/**
 * Router-style local management HTTP console bound strictly to `127.0.0.1`.
 *
 * Security invariants (ADR 0007 §2.5):
 * - Hardcoded loopback-only bind (`127.0.0.1`, never `0.0.0.0`)
 * - Strict `Host` validation on every request (anti-DNS-rebinding)
 * - Exact port-matched `Origin` + `application/json` validation on every mutation (anti-cross-port CSRF)
 * - Single-use CSPRNG launch token exchanged once for `HttpOnly; SameSite=Strict` cookie and scrubbed via 303 redirect
 * - Strict CSP (`default-src 'self'; frame-ancestors 'none'`), `nosniff`, `no-referrer`, `no-store`
 */
export class KiteonConsoleServer {
  readonly ipcSecret: string;

  private readonly hub: DaemonHub;
  private readonly requestedPort: number;
  private readonly explicitPort: boolean;
  private readonly sessionIdleTtlMs: number;
  private readonly sessionMaxTtlMs: number;
  private readonly onFocusRequest?: (targetTab?: "pairing") => void;
  private readonly onRequestQuit?: () => void;
  private readonly getShortcuts: () => Promise<DesktopShortcutStatus>;
  private readonly setShortcuts: (mutation: {
    desktopShortcut?: boolean;
    autoStart?: boolean;
  }) => Promise<DesktopShortcutStatus>;

  private httpServer: http.Server | null = null;
  private boundPort = 0;

  private readonly launchTokens = new Map<string, PendingLaunchToken>();
  private readonly sessions = new Map<string, ActiveSession>();
  private readonly pairingSvgs = new Map<string, CachedPairingSvg>();
  private readonly orcaPairingRoutes: OrcaPairingRouteHandler;

  constructor(options: KiteonConsoleServerOptions) {
    this.hub = options.hub;
    this.requestedPort = options.port ?? DEFAULT_CONSOLE_PORT;
    this.explicitPort = options.explicitPort === true;
    this.sessionIdleTtlMs = Math.max(10, options.sessionIdleTtlMs ?? SESSION_IDLE_TTL_MS);
    this.sessionMaxTtlMs = Math.max(10, options.sessionMaxTtlMs ?? SESSION_MAX_TTL_MS);
    this.ipcSecret = options.ipcSecret ?? crypto.randomBytes(32).toString("base64url");
    this.onFocusRequest = options.onFocusRequest;
    this.onRequestQuit = options.onRequestQuit;
    this.getShortcuts =
      options.getShortcuts ??
      (() => getDesktopShortcutStatus({ dataDir: this.hub.dataDir }));
    this.setShortcuts =
      options.setShortcuts ??
      ((mutation) => updateDesktopShortcuts({ dataDir: this.hub.dataDir }, mutation));
    this.hub.logHub.pinRedactedSecret(this.ipcSecret);
    this.orcaPairingRoutes = new OrcaPairingRouteHandler(this.hub);
  }

  get port(): number {
    if (this.boundPort <= 0) {
      throw new Error("Console server is not listening");
    }
    return this.boundPort;
  }

  get baseUrl(): string {
    return `http://127.0.0.1:${this.port}`;
  }

  issueLaunchToken(ttlMs = 120_000): { token: string; expiresAt: number } {
    this.pruneExpiredLaunchTokens();
    while (this.launchTokens.size >= MAX_PENDING_LAUNCH_TOKENS) {
      const oldest = this.launchTokens.keys().next().value;
      if (oldest === undefined) break;
      this.launchTokens.delete(oldest);
    }
    const token = crypto.randomBytes(32).toString("base64url");
    const expiresAt = Date.now() + Math.max(5_000, ttlMs);
    this.launchTokens.set(token, { expiresAt });
    this.hub.logHub.addRedactedSecret(token);
    return { token, expiresAt };
  }

  buildOneTimeLaunchTicket(
    targetTab?: "pairing",
    ttlMs = 120_000,
  ): { url: string; token: string; expiresAt: number } {
    const { token, expiresAt } = this.issueLaunchToken(ttlMs);
    const params = new URLSearchParams({ token });
    if (targetTab === "pairing") {
      params.set("tab", "pairing");
    }
    return {
      url: `${this.baseUrl}/auth?${params.toString()}`,
      token,
      expiresAt,
    };
  }

  buildOneTimeLaunchUrl(targetTab?: "pairing", ttlMs = 120_000): string {
    return this.buildOneTimeLaunchTicket(targetTab, ttlMs).url;
  }

  isLaunchTokenPending(token: string): boolean {
    this.pruneExpiredLaunchTokens();
    return this.launchTokens.has(token);
  }

  async start(): Promise<{ host: "127.0.0.1"; port: number; baseUrl: string }> {
    if (this.httpServer && this.boundPort > 0) {
      return { host: "127.0.0.1", port: this.boundPort, baseUrl: this.baseUrl };
    }

    const listenOn = (port: number): Promise<http.Server> =>
      new Promise((resolve, reject) => {
        const srv = http.createServer((req, res) => {
          void this.handleRequest(req, res).catch((err) => {
            this.hub.logHub.error(
              "console",
              `Unhandled console error: ${err instanceof Error ? err.message : String(err)}`,
            );
            if (!res.headersSent) {
              this.sendJson(res, 500, { ok: false, error: "Internal console error" });
            }
          });
        });
        srv.once("error", reject);
        // Hardcoded loopback-only bind: NEVER 0.0.0.0
        srv.listen(port, "127.0.0.1", () => {
          srv.off("error", reject);
          resolve(srv);
        });
      });

    let server: http.Server;
    try {
      server = await listenOn(this.requestedPort);
    } catch (err) {
      const code = (err as NodeJS.ErrnoException | null)?.code;
      if (!this.explicitPort && this.requestedPort !== 0 && code === "EADDRINUSE") {
        this.hub.logHub.warn(
          "console",
          `Default console port ${this.requestedPort} is busy; binding an ephemeral 127.0.0.1 port instead`,
        );
        server = await listenOn(0);
      } else {
        throw err;
      }
    }

    server.on("error", () => {
      // Absorb transient post-listen socket errors cleanly
    });

    const addr = server.address();
    if (!addr || typeof addr === "string") {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      throw new Error("Failed to resolve bound console address");
    }
    this.httpServer = server;
    this.boundPort = addr.port;
    this.hub.logHub.info("console", `Local management console listening on ${this.baseUrl} (loopback only)`);
    return { host: "127.0.0.1", port: this.boundPort, baseUrl: this.baseUrl };
  }

  async close(): Promise<void> {
    this.launchTokens.clear();
    this.sessions.clear();
    this.pairingSvgs.clear();
    this.orcaPairingRoutes.clear();
    if (!this.httpServer) return;
    const srv = this.httpServer;
    this.httpServer = null;
    this.boundPort = 0;
    await new Promise<void>((resolve) => {
      srv.close(() => resolve());
      srv.closeAllConnections?.();
    });
  }

  private pruneExpiredLaunchTokens(): void {
    const now = Date.now();
    for (const [k, v] of this.launchTokens.entries()) {
      if (v.expiresAt <= now) {
        this.launchTokens.delete(k);
      }
    }
  }

  private consumeLaunchToken(candidate: string): boolean {
    this.pruneExpiredLaunchTokens();
    if (!candidate || candidate.length > 256) return false;
    let matchedKey: string | null = null;
    for (const key of this.launchTokens.keys()) {
      if (timingSafeStringEqual(key, candidate)) {
        matchedKey = key;
      }
    }
    if (!matchedKey) return false;
    this.launchTokens.delete(matchedKey);
    return true;
  }

  private pruneExpiredSessions(now = Date.now()): void {
    for (const [k, s] of this.sessions.entries()) {
      if (now - s.lastSeenAt > this.sessionIdleTtlMs || now - s.createdAt > this.sessionMaxTtlMs) {
        this.sessions.delete(k);
      }
    }
  }

  private createSessionCookieValue(): string {
    const now = Date.now();
    this.pruneExpiredSessions(now);
    while (this.sessions.size >= MAX_ACTIVE_SESSIONS) {
      // Evict least-recently-used session rather than insertion-oldest
      let lruKey: string | undefined;
      let lruSeen = Number.POSITIVE_INFINITY;
      for (const [k, s] of this.sessions.entries()) {
        if (s.lastSeenAt < lruSeen) {
          lruSeen = s.lastSeenAt;
          lruKey = k;
        }
      }
      if (lruKey === undefined) break;
      this.sessions.delete(lruKey);
    }
    const sid = crypto.randomBytes(32).toString("base64url");
    this.sessions.set(sid, { createdAt: now, lastSeenAt: now });
    this.hub.logHub.addRedactedSecret(sid);
    return sid;
  }

  private getAuthenticatedSessionId(req: IncomingMessage): string | null {
    const now = Date.now();
    this.pruneExpiredSessions(now);
    const candidates = parseCookieValues(req.headers.cookie, CONSOLE_COOKIE_NAME);
    if (candidates.length === 0) return null;
    let matchedKey: string | null = null;
    for (const candidate of candidates) {
      if (!candidate || candidate.length > 256) continue;
      for (const key of this.sessions.keys()) {
        if (timingSafeStringEqual(key, candidate)) {
          matchedKey = key;
        }
      }
    }
    if (!matchedKey) return null;
    const entry = this.sessions.get(matchedKey);
    if (!entry) return null;
    entry.lastSeenAt = now;
    return matchedKey;
  }

  private cachePairingSvg(offer: PairingOfferSnapshot): string {
    const now = Date.now();
    for (const [k, v] of this.pairingSvgs.entries()) {
      if (v.expiresAt <= now) {
        this.pairingSvgs.delete(k);
      }
    }
    while (this.pairingSvgs.size >= MAX_CACHED_PAIRING_SVGS) {
      const oldest = this.pairingSvgs.keys().next().value;
      if (oldest === undefined) break;
      this.pairingSvgs.delete(oldest);
    }
    const offerId = crypto.randomBytes(12).toString("hex");
    this.pairingSvgs.set(offerId, { svg: offer.svg, expiresAt: offer.expiresAt });
    return offerId;
  }

  private sendText(
    res: ServerResponse,
    status: number,
    contentType: string,
    body: string,
    extraHeaders: Record<string, string | string[]> = {},
  ): void {
    const buf = Buffer.from(body, "utf8");
    res.writeHead(
      status,
      buildConsoleHeaders({
        "Content-Type": contentType,
        "Content-Length": String(buf.byteLength),
        ...extraHeaders,
      }),
    );
    res.end(buf);
  }

  private sendJson(
    res: ServerResponse,
    status: number,
    data: unknown,
    extraHeaders: Record<string, string | string[]> = {},
  ): void {
    this.sendText(res, status, "application/json; charset=utf-8", JSON.stringify(data), extraHeaders);
  }

  private readJsonBody(req: IncomingMessage): Promise<Record<string, unknown>> {
    return new Promise((resolve, reject) => {
      const chunks: Buffer[] = [];
      let total = 0;
      let finished = false;
      req.on("data", (chunk: Buffer) => {
        if (finished) return;
        total += chunk.length;
        if (total > MAX_JSON_BODY_BYTES) {
          finished = true;
          const err = new Error("Request body too large") as Error & { statusCode?: number };
          err.statusCode = 413;
          reject(err);
          req.resume();
          return;
        }
        chunks.push(chunk);
      });
      req.on("end", () => {
        if (finished) return;
        finished = true;
        const rawText = Buffer.concat(chunks).toString("utf8").trim();
        if (!rawText) {
          resolve({});
          return;
        }
        try {
          const parsed = JSON.parse(rawText) as unknown;
          if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
            const err = new Error("JSON body must be an object") as Error & { statusCode?: number };
            err.statusCode = 400;
            reject(err);
            return;
          }
          resolve(stripForbiddenObjectKeys(parsed) as Record<string, unknown>);
        } catch {
          const err = new Error("Invalid JSON body") as Error & { statusCode?: number };
          err.statusCode = 400;
          reject(err);
        }
      });
      req.on("error", (err) => {
        if (finished) return;
        finished = true;
        reject(err);
      });
    });
  }

  private verifyMutationGuards(req: IncomingMessage, res: ServerResponse): boolean {
    if (!isValidLoopbackOriginHeader(req.headers.origin, this.boundPort)) {
      this.hub.logHub.warn("security", "Rejected console mutation with missing or mismatched Origin");
      this.sendJson(res, 403, {
        ok: false,
        error: "Forbidden: invalid or missing loopback Origin header",
      });
      return false;
    }
    const secFetchSite = req.headers["sec-fetch-site"];
    if (typeof secFetchSite === "string" && secFetchSite.toLowerCase() === "cross-site") {
      this.hub.logHub.warn("security", "Rejected cross-site console mutation");
      this.sendJson(res, 403, { ok: false, error: "Forbidden: cross-site request rejected" });
      return false;
    }
    if (!isJsonContentType(req.headers["content-type"])) {
      this.sendJson(res, 415, {
        ok: false,
        error: "Unsupported Media Type: expected application/json",
      });
      return false;
    }
    return true;
  }

  private verifyIpcSecret(req: IncomingMessage): boolean {
    const headerVal = req.headers["x-kiteon-ipc"];
    if (typeof headerVal !== "string" || !headerVal) return false;
    return timingSafeStringEqual(headerVal, this.ipcSecret);
  }

  private async handleRequest(req: IncomingMessage, res: ServerResponse): Promise<void> {
    // 1. Strict Host header check on EVERY request (blocks DNS rebinding)
    if (!isValidLoopbackHostHeader(req.headers.host, this.boundPort)) {
      this.hub.logHub.warn("security", "Rejected console request with invalid Host header");
      this.sendJson(res, 403, { ok: false, error: "Forbidden: invalid Host header" });
      return;
    }

    const method = (req.method ?? "GET").toUpperCase();
    if (method !== "GET" && method !== "HEAD" && method !== "POST") {
      this.sendJson(res, 405, { ok: false, error: "Method not allowed" });
      return;
    }

    let parsedUrl: URL;
    try {
      parsedUrl = new URL(req.url ?? "/", `http://127.0.0.1:${this.boundPort}`);
    } catch {
      this.sendJson(res, 400, { ok: false, error: "Malformed request URL" });
      return;
    }
    const pathname = parsedUrl.pathname;

    // 2. Authenticated local IPC routes (used by single-instance lock & OS-native tray)
    if (pathname === "/internal/focus" || pathname === "/internal/tray-action") {
      if (method !== "POST") {
        this.sendJson(res, 405, { ok: false, error: "POST required" });
        return;
      }
      if (!this.verifyIpcSecret(req)) {
        this.hub.logHub.warn("security", `Rejected unauthorized IPC call to ${pathname}`);
        this.sendJson(res, 401, { ok: false, error: "Unauthorized IPC request" });
        return;
      }
      if (pathname === "/internal/focus") {
        const tab = parsedUrl.searchParams.get("tab") === "pairing" ? "pairing" : undefined;
        this.onFocusRequest?.(tab);
        this.sendJson(res, 200, { ok: true, focused: true });
        return;
      }
      let body: Record<string, unknown> = {};
      if (isJsonContentType(req.headers["content-type"])) {
        try {
          body = await this.readJsonBody(req);
        } catch (err) {
          const statusCode = (err as { statusCode?: number }).statusCode ?? 400;
          this.sendJson(res, statusCode, { ok: false, error: (err as Error).message });
          return;
        }
      }
      const action = typeof body.action === "string" ? body.action : "";
      if (action === "open_console") {
        this.onFocusRequest?.();
        this.sendJson(res, 200, { ok: true });
        return;
      }
      if (action === "open_pairing") {
        this.onFocusRequest?.("pairing");
        this.sendJson(res, 200, { ok: true });
        return;
      }
      if (action === "quit") {
        this.sendJson(res, 200, { ok: true });
        setTimeout(() => this.onRequestQuit?.(), 20);
        return;
      }
      this.sendJson(res, 400, { ok: false, error: "Unknown tray action" });
      return;
    }

    // 3. Static public assets (CSS, brand mark, locked-screen script)
    if (method === "GET" || method === "HEAD") {
      if (pathname === "/console.css") {
        this.sendText(res, 200, "text/css; charset=utf-8", method === "HEAD" ? "" : CONSOLE_CSS);
        return;
      }
      if (pathname === "/brand.svg") {
        this.sendText(res, 200, "image/svg+xml; charset=utf-8", method === "HEAD" ? "" : BRAND_MARK_SVG);
        return;
      }
      if (pathname === "/locked.js") {
        this.sendText(
          res,
          200,
          "application/javascript; charset=utf-8",
          method === "HEAD" ? "" : CONSOLE_LOCKED_JS,
        );
        return;
      }
    }

    // 4. Single-use CSPRNG Launch Token Exchange (GET /auth?token=... -> 303 redirect stripping URL token)
    if (pathname === "/auth" && method === "GET") {
      const token = parsedUrl.searchParams.get("token") ?? "";
      const tab = parsedUrl.searchParams.get("tab") === "pairing" ? "#pairing" : "";
      if (!this.consumeLaunchToken(token)) {
        this.hub.logHub.warn("security", "Rejected invalid or already-used console launch token");
        this.sendText(res, 401, "text/html; charset=utf-8", CONSOLE_LOCKED_HTML);
        return;
      }
      const sid = this.createSessionCookieValue();
      const cookie = `${CONSOLE_COOKIE_NAME}=${sid}; HttpOnly; SameSite=Strict; Path=/`;
      res.writeHead(
        303,
        buildConsoleHeaders({
          Location: `/${tab}`,
          "Set-Cookie": cookie,
        }),
      );
      res.end();
      return;
    }

    // 5. Manual Launch Token Exchange via locked screen (POST /api/auth/exchange)
    if (pathname === "/api/auth/exchange" && method === "POST") {
      if (!this.verifyMutationGuards(req, res)) return;
      let body: Record<string, unknown>;
      try {
        body = await this.readJsonBody(req);
      } catch (err) {
        const statusCode = (err as { statusCode?: number }).statusCode ?? 400;
        this.sendJson(res, statusCode, { ok: false, error: (err as Error).message });
        return;
      }
      const token = typeof body.token === "string" ? body.token.trim() : "";
      if (!this.consumeLaunchToken(token)) {
        this.hub.logHub.warn("security", "Rejected invalid manual launch token exchange");
        this.sendJson(res, 401, { ok: false, error: "Invalid or expired one-time launch token" });
        return;
      }
      const sid = this.createSessionCookieValue();
      const cookie = `${CONSOLE_COOKIE_NAME}=${sid}; HttpOnly; SameSite=Strict; Path=/`;
      this.sendJson(res, 200, { ok: true }, { "Set-Cookie": cookie });
      return;
    }

    // 6. Session Gate for Console UI & Authenticated APIs
    const consoleSid = this.getAuthenticatedSessionId(req);
    const authed = consoleSid !== null;

    if ((method === "GET" || method === "HEAD") && (pathname === "/" || pathname === "/index.html")) {
      if (!authed) {
        this.sendText(res, 401, "text/html; charset=utf-8", method === "HEAD" ? "" : CONSOLE_LOCKED_HTML);
        return;
      }
      this.sendText(res, 200, "text/html; charset=utf-8", method === "HEAD" ? "" : CONSOLE_APP_HTML);
      return;
    }

    if ((method === "GET" || method === "HEAD") && pathname === "/console.js") {
      if (!authed) {
        this.sendJson(res, 401, { ok: false, error: "Authentication required" });
        return;
      }
      this.sendText(
        res,
        200,
        "application/javascript; charset=utf-8",
        method === "HEAD" ? "" : CONSOLE_APP_JS,
      );
      return;
    }

    if ((method === "GET" || method === "HEAD") && pathname === "/console-orca.js") {
      if (!authed) {
        this.sendJson(res, 401, { ok: false, error: "Authentication required" });
        return;
      }
      this.sendText(
        res,
        200,
        "application/javascript; charset=utf-8",
        method === "HEAD" ? "" : CONSOLE_ORCA_PAIRING_JS,
      );
      return;
    }

    if (!authed) {
      this.sendJson(res, 401, { ok: false, error: "Console session required" });
      return;
    }

    // 7. Authenticated GET API routes
    if (method === "GET") {
      if (pathname === "/api/status") {
        const status = await this.hub.getStatusSnapshot();
        this.sendJson(res, 200, { ok: true, status });
        return;
      }
      if (pathname === "/api/discovery") {
        const discovery = await this.hub.discoverLocal();
        this.sendJson(res, 200, { ok: true, discovery });
        return;
      }
      if (pathname === "/api/shortcuts") {
        try {
          const shortcuts = await this.getShortcuts();
          this.sendJson(res, 200, { ok: true, shortcuts });
        } catch (err) {
          const safeError = this.hub.logHub.redactText(err instanceof Error ? err.message : String(err));
          this.sendJson(res, 500, {
            ok: false,
            error: safeError,
          });
        }
        return;
      }
      if (pathname === "/api/logs") {
        const rawLevel = parsedUrl.searchParams.get("level");
        const level: DaemonLogLevel | undefined =
          rawLevel === "info" || rawLevel === "warn" || rawLevel === "error" ? rawLevel : undefined;
        const limitRaw = Number(parsedUrl.searchParams.get("limit") ?? "200");
        const limit = Number.isInteger(limitRaw) && limitRaw > 0 ? Math.min(limitRaw, 300) : 200;
        const logs = this.hub.listLogs({ limit, ...(level ? { level } : {}) });
        this.sendJson(res, 200, { ok: true, logs });
        return;
      }
      const qrMatch = /^\/api\/pairing\/qr\/([a-f0-9]{16,32})\.svg$/.exec(pathname);
      if (qrMatch) {
        const offerId = qrMatch[1]!;
        if (!OFFER_ID_RE.test(offerId)) {
          this.sendJson(res, 404, { ok: false, error: "QR offer not found" });
          return;
        }
        const cached = this.pairingSvgs.get(offerId);
        if (!cached || cached.expiresAt <= Date.now()) {
          this.pairingSvgs.delete(offerId);
          this.sendJson(res, 404, { ok: false, error: "Pairing QR offer expired" });
          return;
        }
        this.sendText(res, 200, "image/svg+xml; charset=utf-8", cached.svg);
        return;
      }
      this.sendJson(res, 404, { ok: false, error: "Not found" });
      return;
    }

    // 8. Authenticated POST mutation routes (strict Origin + Content-Type + JSON)
    if (method === "POST") {
      if (!this.verifyMutationGuards(req, res)) return;
      let body: Record<string, unknown>;
      try {
        body = await this.readJsonBody(req);
      } catch (err) {
        const statusCode = (err as { statusCode?: number }).statusCode ?? 400;
        this.sendJson(res, statusCode, { ok: false, error: (err as Error).message });
        return;
      }

      try {
        if (pathname.startsWith("/api/orca/")) {
          const orcaRes = await this.orcaPairingRoutes.handle(pathname, body, consoleSid!);
          if (orcaRes) {
            this.sendJson(res, orcaRes.status, orcaRes.body);
            return;
          }
        }

        if (pathname === "/api/pairing/issue") {
          const interfaceUrl = typeof body.interfaceUrl === "string" ? body.interfaceUrl : undefined;
          const ttlSeconds = typeof body.ttlSeconds === "number" ? body.ttlSeconds : undefined;
          const offer = this.hub.issuePairingOffer({ interfaceUrl, ttlSeconds });
          const offerId = this.cachePairingSvg(offer);
          this.sendJson(res, 200, {
            ok: true,
            offer: {
              offerId,
              svgUrl: `/api/pairing/qr/${offerId}.svg`,
              uri: offer.uri,
              wsUrl: offer.wsUrl,
              interfaceName: offer.interfaceName,
              ...(offer.relayUrl ? { relayUrl: offer.relayUrl } : {}),
              expiresAt: offer.expiresAt,
              ttlSeconds: offer.ttlSeconds,
            },
          });
          return;
        }

        if (pathname === "/api/clients/revoke") {
          const pub = typeof body.clientIdentityPub === "string" ? body.clientIdentityPub : "";
          const result = this.hub.revokePairedClient(pub);
          this.sendJson(res, 200, { ok: true, ...result });
          return;
        }

        if (pathname === "/api/config") {
          const patch = body as unknown as DaemonHostConfigPatch;
          const updated = await this.hub.applyConfigAndReload(patch);
          const status = await this.hub.getStatusSnapshot();
          this.sendJson(res, 200, { ok: true, ...updated, status });
          return;
        }

        if (pathname === "/api/relay/probe") {
          const rawUrl = typeof body.baseUrl === "string" ? body.baseUrl : undefined;
          const probe = await this.hub.probeRelayHealth(rawUrl);
          this.sendJson(res, 200, { ok: true, probe });
          return;
        }

        if (pathname === "/api/diagnostics/probe") {
          const result = await this.hub.probeActiveBackend();
          const status = await this.hub.getStatusSnapshot();
          this.sendJson(res, 200, { ok: true, ...result, status });
          return;
        }

        if (pathname === "/api/probe/all") {
          const results = await this.hub.probeAllConfigured();
          const status = await this.hub.getStatusSnapshot();
          this.sendJson(res, 200, { ok: true, results, status });
          return;
        }

        if (pathname === "/api/onboarding/sync-disk") {
          const force = body.force === true;
          const sync = await this.hub.syncConfigFromDiskIfChanged({ force });
          const status = await this.hub.getStatusSnapshot();
          this.sendJson(res, 200, { ok: true, ...sync, status });
          return;
        }

        if (pathname === "/api/logs/clear") {
          this.hub.logHub.clear();
          this.sendJson(res, 200, { ok: true });
          return;
        }

        if (pathname === "/api/shortcuts") {
          const mutation: { desktopShortcut?: boolean; autoStart?: boolean } = {};
          if (typeof body.desktopShortcut === "boolean") {
            mutation.desktopShortcut = body.desktopShortcut;
          }
          if (typeof body.autoStart === "boolean") {
            mutation.autoStart = body.autoStart;
          }
          if (mutation.desktopShortcut === undefined && mutation.autoStart === undefined) {
            this.sendJson(res, 400, {
              ok: false,
              error: "Provide desktopShortcut and/or autoStart boolean fields",
            });
            return;
          }
          const shortcuts = await this.setShortcuts(mutation);
          this.hub.logHub.info(
            "console",
            `Updated desktop shortcuts (desktop=${shortcuts.desktopShortcut}, autoStart=${shortcuts.autoStart})`,
          );
          this.sendJson(res, 200, { ok: true, shortcuts });
          return;
        }

        if (pathname === "/api/daemon/quit") {
          this.hub.logHub.info("console", "Daemon quit requested from local management console");
          this.sendJson(res, 200, { ok: true, quitting: true });
          setTimeout(() => {
            this.onRequestQuit?.();
            this.hub.requestQuit();
          }, 30);
          return;
        }
      } catch (err) {
        const message = this.hub.logHub.redactText(err instanceof Error ? err.message : String(err));
        this.hub.logHub.warn("console", `API ${pathname} rejected: ${message}`);
        this.sendJson(res, 400, { ok: false, error: message });
        return;
      }

      this.sendJson(res, 404, { ok: false, error: "Not found" });
      return;
    }

    this.sendJson(res, 404, { ok: false, error: "Not found" });
  }
}
