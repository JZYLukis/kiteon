import http from "node:http";
import https from "node:https";
import net from "node:net";
import { createDaemonError } from "@kiteon/daemon";

export const DEFAULT_OPENCODE_URL = "http://127.0.0.1:4096";
export const DEFAULT_OPENCODE_USERNAME = "opencode";

const MAX_JSON_RESPONSE_BYTES = 8 * 1024 * 1024;
const MAX_SSE_EVENT_BYTES = 2 * 1024 * 1024;
const DEFAULT_REQUEST_TIMEOUT_MS = 20_000;
const SSE_INACTIVITY_TIMEOUT_MS = 90_000;
const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const IPV4_MAPPED_LOOPBACK_HEX_RE = /^::ffff:7f[0-9a-f]{2}:[0-9a-f]{1,4}$/;

export function isLoopbackHostname(hostname: string): boolean {
  const clean = hostname.trim().toLowerCase().replace(/^\[|\]$/g, "");
  if (clean === "localhost" || clean === "::1") return true;
  if (net.isIPv4(clean)) return clean.startsWith("127.");
  if (IPV4_MAPPED_LOOPBACK_HEX_RE.test(clean)) return true;
  if (clean.startsWith("::ffff:")) {
    const mapped = clean.slice(7);
    return net.isIPv4(mapped) && mapped.startsWith("127.");
  }
  return false;
}

/**
 * Validates and normalizes an OpenCode Server base HTTP/HTTPS URL.
 * Rejects embedded credentials, query/hash fragments, non-HTTP schemes, and
 * non-loopback plaintext `http://` unless `allowInsecureRemote` is explicitly true.
 */
export function validateOpenCodeServerUrl(
  rawUrl: string,
  options: { allowInsecureRemote?: boolean } = {},
): string {
  const trimmed = rawUrl.trim();
  if (!trimmed) {
    throw new Error("OpenCode server URL must not be empty");
  }
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    const safeForLog = trimmed.replace(/\/\/[^/@\s]+@/, "//[REDACTED]@");
    throw new Error(`Invalid OpenCode server URL: ${safeForLog}`);
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw new Error(`OpenCode server URL must use http:// or https:// (got ${parsed.protocol})`);
  }
  if (parsed.username || parsed.password) {
    throw new Error("OpenCode server URL must not embed credentials; use OPENCODE_SERVER_PASSWORD instead");
  }
  if (parsed.search || parsed.hash) {
    throw new Error("OpenCode server URL must not contain query parameters or fragments");
  }
  if (parsed.protocol === "http:" && !isLoopbackHostname(parsed.hostname) && !options.allowInsecureRemote) {
    throw new Error(
      `Refusing insecure non-loopback http:// OpenCode URL "${parsed.origin}". Use https:// or enable allowInsecureRemote explicitly.`,
    );
  }
  return parsed.toString().replace(/\/+$/, "");
}

export interface OpenCodeHealthResponse {
  healthy: boolean;
  version?: string;
}

export interface OpenCodeModelInfo {
  id: string;
  name?: string;
  limit?: {
    context?: number;
    output?: number;
  };
}

export interface OpenCodeProviderInfo {
  id: string;
  name?: string;
  models?: Record<string, OpenCodeModelInfo> | OpenCodeModelInfo[];
}

export interface OpenCodeProvidersResponse {
  providers: OpenCodeProviderInfo[];
  default?: Record<string, string>;
}

export interface OpenCodeSessionRecord {
  id: string;
  title?: string;
  directory?: string;
  projectID?: string;
  parentID?: string;
  time?: {
    created?: number;
    updated?: number;
  };
}

export interface OpenCodeMessagePart {
  id?: string;
  sessionID?: string;
  messageID?: string;
  type: string;
  text?: string;
  tool?: string;
  callID?: string;
  state?: {
    status?: string;
    title?: string;
    input?: Record<string, unknown>;
    output?: unknown;
    error?: string;
    metadata?: Record<string, unknown>;
  };
  files?: Array<{
    path?: string;
    file?: string;
    before?: string;
    after?: string;
    oldText?: string;
    newText?: string;
  }>;
  [key: string]: unknown;
}

export interface OpenCodeMessageEntry {
  info: {
    id: string;
    sessionID?: string;
    role: "user" | "assistant" | string;
    providerID?: string;
    modelID?: string;
    agent?: string;
    time?: {
      created?: number;
      completed?: number;
    };
    tokens?: {
      input?: number;
      output?: number;
      reasoning?: number;
      cache?: { read?: number; write?: number };
    };
    error?: {
      name?: string;
      message?: string;
      data?: { message?: string };
    };
  };
  parts: OpenCodeMessagePart[];
}

export interface OpenCodeSseEvent {
  type: string;
  properties: Record<string, unknown>;
}

export interface OpenCodeHttpClientOptions {
  baseUrl: string;
  username?: string;
  password?: string;
  allowInsecureRemote?: boolean;
  timeoutMs?: number;
}

export class OpenCodeHttpError extends Error {
  constructor(
    public readonly statusCode: number,
    message: string,
  ) {
    super(message);
    this.name = "OpenCodeHttpError";
  }
}

/**
 * Zero-dependency Node.js HTTP/HTTPS + SSE client for OpenCode Server (`opencode serve`).
 */
export class OpenCodeHttpClient {
  readonly baseUrl: string;
  private readonly authHeader?: string;
  private readonly timeoutMs: number;

  constructor(options: OpenCodeHttpClientOptions) {
    this.baseUrl = validateOpenCodeServerUrl(options.baseUrl, {
      allowInsecureRemote: options.allowInsecureRemote,
    });
    const password = options.password?.trim();
    if (password) {
      if (CONTROL_CHARS_RE.test(password)) {
        throw new Error("OpenCode password must not contain control characters");
      }
      const user = options.username?.trim() || DEFAULT_OPENCODE_USERNAME;
      if (user.includes(":") || CONTROL_CHARS_RE.test(user)) {
        throw new Error("OpenCode username must not contain ':' or control characters");
      }
      this.authHeader = `Basic ${Buffer.from(`${user}:${password}`, "utf8").toString("base64")}`;
    }
    this.timeoutMs = options.timeoutMs ?? DEFAULT_REQUEST_TIMEOUT_MS;
  }

  private buildUrl(routePath: string, query?: Record<string, string | undefined>): URL {
    const cleanRoute = routePath.startsWith("/") ? routePath : `/${routePath}`;
    const url = new URL(`${this.baseUrl}${cleanRoute}`);
    if (query) {
      for (const [k, v] of Object.entries(query)) {
        if (v !== undefined && v.length > 0) {
          url.searchParams.set(k, v);
        }
      }
    }
    return url;
  }

  async requestJson<T>(
    method: "GET" | "POST" | "PATCH" | "DELETE",
    routePath: string,
    options?: {
      query?: Record<string, string | undefined>;
      body?: unknown;
      allowEmpty?: boolean;
      timeoutMs?: number;
    },
  ): Promise<T> {
    const url = this.buildUrl(routePath, options?.query);
    const payload = options?.body !== undefined ? JSON.stringify(options.body) : undefined;
    const headers: Record<string, string> = {
      Accept: "application/json",
    };
    if (this.authHeader) {
      headers.Authorization = this.authHeader;
    }
    if (payload !== undefined) {
      headers["Content-Type"] = "application/json";
      headers["Content-Length"] = String(Buffer.byteLength(payload, "utf8"));
    }

    const transport = url.protocol === "https:" ? https : http;
    const timeoutMs = options?.timeoutMs ?? this.timeoutMs;

    return new Promise<T>((resolve, reject) => {
      let settled = false;
      const done = (err: Error | null, val?: T) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (err) reject(err);
        else resolve(val as T);
      };

      const req = transport.request(
        url,
        {
          method,
          headers,
        },
        (res) => {
          const status = res.statusCode ?? 0;
          // Refuse redirects to prevent SSRF or credential leakage to another host
          if (status >= 300 && status < 400) {
            res.resume();
            done(new OpenCodeHttpError(status, `Unexpected HTTP redirect (${status}) from OpenCode server`));
            return;
          }

          const chunks: Buffer[] = [];
          let totalBytes = 0;
          res.on("data", (chunk: Buffer | string) => {
            const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
            totalBytes += buf.length;
            if (totalBytes > MAX_JSON_RESPONSE_BYTES) {
              req.destroy();
              done(new Error(`OpenCode HTTP response exceeded ${MAX_JSON_RESPONSE_BYTES} bytes`));
              return;
            }
            chunks.push(buf);
          });
          res.on("error", (err) => done(err));
          res.on("end", () => {
            const text = Buffer.concat(chunks).toString("utf8").trim();
            if (status < 200 || status >= 300) {
              let detail = text.slice(0, 300);
              try {
                const parsedErr = JSON.parse(text) as { error?: string; message?: string };
                if (typeof parsedErr.message === "string" && parsedErr.message.trim()) {
                  detail = parsedErr.message.trim();
                } else if (typeof parsedErr.error === "string" && parsedErr.error.trim()) {
                  detail = parsedErr.error.trim();
                }
              } catch {
                // keep plain text detail
              }
              done(new OpenCodeHttpError(status, detail || `OpenCode HTTP ${status}`));
              return;
            }
            if (!text || status === 204) {
              if (options?.allowEmpty) {
                done(null, undefined as T);
                return;
              }
              done(null, {} as T);
              return;
            }
            try {
              done(null, JSON.parse(text) as T);
            } catch {
              done(new Error(`Invalid JSON response from OpenCode ${method} ${routePath}`));
            }
          });
        },
      );

      const timer = setTimeout(() => {
        req.destroy();
        done(new Error(`OpenCode ${method} ${routePath} timed out after ${timeoutMs}ms`));
      }, timeoutMs);
      timer.unref?.();

      req.on("error", (err) => done(err));
      if (payload !== undefined) {
        req.write(payload);
      }
      req.end();
    });
  }

  async getHealth(): Promise<OpenCodeHealthResponse> {
    const raw = await this.requestJson<Record<string, unknown>>("GET", "/global/health", {
      timeoutMs: Math.min(this.timeoutMs, 8_000),
    });
    return {
      healthy: raw.healthy !== false,
      ...(typeof raw.version === "string" ? { version: raw.version } : {}),
    };
  }

  async listProviders(): Promise<OpenCodeProvidersResponse> {
    const raw = await this.requestJson<unknown>("GET", "/config/providers");
    if (Array.isArray(raw)) {
      return { providers: raw as OpenCodeProviderInfo[] };
    }
    if (raw && typeof raw === "object") {
      const rec = raw as Record<string, unknown>;
      const providers = Array.isArray(rec.providers)
        ? (rec.providers as OpenCodeProviderInfo[])
        : Array.isArray(rec.all)
          ? (rec.all as OpenCodeProviderInfo[])
          : [];
      const defaults =
        rec.default && typeof rec.default === "object" && !Array.isArray(rec.default)
          ? (rec.default as Record<string, string>)
          : undefined;
      return { providers, ...(defaults ? { default: defaults } : {}) };
    }
    return { providers: [] };
  }

  async listSessions(): Promise<OpenCodeSessionRecord[]> {
    const raw = await this.requestJson<unknown>("GET", "/session");
    if (Array.isArray(raw)) {
      return raw as OpenCodeSessionRecord[];
    }
    if (raw && typeof raw === "object" && Array.isArray((raw as Record<string, unknown>).sessions)) {
      return (raw as { sessions: OpenCodeSessionRecord[] }).sessions;
    }
    return [];
  }

  async createSession(directory: string, title?: string): Promise<OpenCodeSessionRecord> {
    return this.requestJson<OpenCodeSessionRecord>("POST", "/session", {
      query: { directory },
      body: title ? { title } : {},
    });
  }

  async renameSession(sessionId: string, title: string): Promise<OpenCodeSessionRecord> {
    return this.requestJson<OpenCodeSessionRecord>(
      "PATCH",
      `/session/${encodeURIComponent(sessionId)}`,
      { body: { title } },
    );
  }

  async deleteSession(sessionId: string): Promise<void> {
    await this.requestJson<unknown>("DELETE", `/session/${encodeURIComponent(sessionId)}`, {
      allowEmpty: true,
    });
  }

  async getSessionMessages(sessionId: string): Promise<OpenCodeMessageEntry[]> {
    const raw = await this.requestJson<unknown>(
      "GET",
      `/session/${encodeURIComponent(sessionId)}/message`,
    );
    if (Array.isArray(raw)) {
      return raw as OpenCodeMessageEntry[];
    }
    return [];
  }

  async sendPromptAsync(
    sessionId: string,
    body: {
      parts: Array<Record<string, unknown>>;
      model?: { providerID: string; modelID: string };
      agent?: string;
    },
  ): Promise<void> {
    const encodedId = encodeURIComponent(sessionId);
    try {
      await this.requestJson<unknown>("POST", `/session/${encodedId}/prompt_async`, {
        body,
        allowEmpty: true,
      });
    } catch (err) {
      if (err instanceof OpenCodeHttpError && err.statusCode === 404) {
        await this.requestJson<unknown>("POST", `/session/${encodedId}/message`, {
          body,
          allowEmpty: true,
        });
        return;
      }
      throw err;
    }
  }

  async abortSession(sessionId: string): Promise<boolean> {
    const raw = await this.requestJson<unknown>(
      "POST",
      `/session/${encodeURIComponent(sessionId)}/abort`,
      { body: {}, allowEmpty: true },
    );
    return raw !== false;
  }

  async replyPermission(
    sessionId: string,
    permissionId: string,
    decision: "once" | "always" | "reject",
    message?: string,
  ): Promise<void> {
    const encodedPerm = encodeURIComponent(permissionId);
    const encodedSession = encodeURIComponent(sessionId);
    try {
      await this.requestJson<unknown>("POST", `/permission/${encodedPerm}/reply`, {
        body: {
          reply: decision,
          ...(message ? { message } : {}),
        },
        allowEmpty: true,
      });
    } catch (err) {
      if (err instanceof OpenCodeHttpError && err.statusCode === 404) {
        try {
          await this.requestJson<unknown>(
            "POST",
            `/session/${encodedSession}/permissions/${encodedPerm}`,
            {
              body: { response: decision },
              allowEmpty: true,
            },
          );
          return;
        } catch (v1Err) {
          if (v1Err instanceof OpenCodeHttpError && v1Err.statusCode === 409) {
            throw createDaemonError("PERMISSION_STALE", v1Err.message);
          }
          throw v1Err;
        }
      }
      if (err instanceof OpenCodeHttpError && err.statusCode === 409) {
        throw createDaemonError("PERMISSION_STALE", err.message);
      }
      throw err;
    }
  }

  /**
   * Opens a persistent Server-Sent Events (SSE) subscription to `/event`
   * (falling back to `/global/event` on 404) with bounded line buffering and
   * automatic exponential reconnect backoff.
   */
  connectEventStream(callbacks: {
    onEvent: (event: OpenCodeSseEvent) => void;
    onConnected?: (reconnected: boolean) => void;
    onDisconnected?: (reason: string) => void;
  }): { stop: () => void } {
    let stopped = false;
    let activeReq: http.ClientRequest | null = null;
    let reconnectTimer: NodeJS.Timeout | null = null;
    let inactivityTimer: NodeJS.Timeout | null = null;
    let attempt = 0;
    let hasConnectedOnce = false;
    let useGlobalPath = false;

    const clearInactivityTimer = () => {
      if (inactivityTimer) {
        clearTimeout(inactivityTimer);
        inactivityTimer = null;
      }
    };

    const scheduleReconnect = (reason: string) => {
      if (stopped || reconnectTimer !== null) return;
      clearInactivityTimer();
      callbacks.onDisconnected?.(reason);
      const delay = Math.min(10_000, 500 * 2 ** Math.min(attempt, 5));
      attempt += 1;
      reconnectTimer = setTimeout(() => {
        reconnectTimer = null;
        if (!stopped) connectOnce();
      }, delay);
      reconnectTimer.unref?.();
    };

    const connectOnce = () => {
      if (stopped) return;
      clearInactivityTimer();
      const route = useGlobalPath ? "/global/event" : "/event";
      const url = this.buildUrl(route);
      const headers: Record<string, string> = {
        Accept: "text/event-stream",
        "Cache-Control": "no-cache",
      };
      if (this.authHeader) {
        headers.Authorization = this.authHeader;
      }
      const transport = url.protocol === "https:" ? https : http;
      const req = transport.request(url, { method: "GET", headers }, (res) => {
        if (stopped || activeReq !== req) {
          res.resume();
          return;
        }
        const status = res.statusCode ?? 0;
        if (status === 404 && !useGlobalPath) {
          useGlobalPath = true;
          activeReq = null;
          res.resume();
          if (!stopped) connectOnce();
          return;
        }
        if (status < 200 || status >= 300) {
          activeReq = null;
          res.resume();
          scheduleReconnect(`SSE HTTP ${status}`);
          return;
        }

        const reconnected = hasConnectedOnce;
        hasConnectedOnce = true;
        attempt = 0;
        callbacks.onConnected?.(reconnected);

        const bumpInactivityTimer = () => {
          clearInactivityTimer();
          if (stopped || activeReq !== req) return;
          inactivityTimer = setTimeout(() => {
            if (activeReq === req) {
              req.destroy(new Error("SSE inactivity timeout"));
            }
          }, SSE_INACTIVITY_TIMEOUT_MS);
          inactivityTimer.unref?.();
        };
        bumpInactivityTimer();

        let lineBuf = "";
        let dataLines: string[] = [];
        let dataBytes = 0;
        let discardFrame = false;

        const dispatchFrame = () => {
          if (discardFrame) {
            discardFrame = false;
            dataLines = [];
            dataBytes = 0;
            return;
          }
          if (dataLines.length === 0) return;
          const rawJson = dataLines.join("\n").trim();
          dataLines = [];
          dataBytes = 0;
          if (!rawJson) return;
          try {
            const parsed = JSON.parse(rawJson) as Record<string, unknown>;
            // `/global/event` may wrap `{ directory, payload: { type, properties } }`
            const inner =
              parsed.payload &&
              typeof parsed.payload === "object" &&
              typeof (parsed.payload as Record<string, unknown>).type === "string"
                ? (parsed.payload as Record<string, unknown>)
                : parsed;
            if (typeof inner.type === "string") {
              const props =
                inner.properties && typeof inner.properties === "object" && !Array.isArray(inner.properties)
                  ? (inner.properties as Record<string, unknown>)
                  : {};
              callbacks.onEvent({ type: inner.type, properties: props });
            }
          } catch {
            // Ignore malformed SSE JSON chunk safely
          }
        };

        res.setEncoding("utf8");
        res.on("data", (chunk: string) => {
          if (stopped || activeReq !== req) return;
          bumpInactivityTimer();
          lineBuf += chunk;
          if (lineBuf.length > MAX_SSE_EVENT_BYTES) {
            req.destroy(new Error("SSE line buffer exceeded limit"));
            return;
          }
          let nl = lineBuf.indexOf("\n");
          while (nl !== -1) {
            const rawLine = lineBuf.slice(0, nl).replace(/\r$/, "");
            lineBuf = lineBuf.slice(nl + 1);
            if (rawLine === "") {
              dispatchFrame();
            } else if (rawLine.startsWith("data:")) {
              if (discardFrame) {
                nl = lineBuf.indexOf("\n");
                continue;
              }
              const part = rawLine.slice(5).trimStart();
              dataBytes += part.length;
              if (dataBytes <= MAX_SSE_EVENT_BYTES) {
                dataLines.push(part);
              } else {
                discardFrame = true;
                dataLines = [];
                dataBytes = 0;
              }
            }
            nl = lineBuf.indexOf("\n");
          }
        });

        res.on("end", () => {
          if (stopped || activeReq !== req) return;
          dispatchFrame();
          activeReq = null;
          scheduleReconnect("SSE stream ended");
        });
        res.on("error", (err) => {
          if (stopped || activeReq !== req) return;
          activeReq = null;
          scheduleReconnect(err.message);
        });
      });

      activeReq = req;
      req.on("error", (err) => {
        if (stopped || activeReq !== req) return;
        activeReq = null;
        scheduleReconnect(err.message);
      });
      req.end();
    };

    connectOnce();

    return {
      stop: () => {
        stopped = true;
        clearInactivityTimer();
        if (reconnectTimer) {
          clearTimeout(reconnectTimer);
          reconnectTimer = null;
        }
        if (activeReq) {
          const req = activeReq;
          activeReq = null;
          req.destroy();
        }
      },
    };
  }
}
