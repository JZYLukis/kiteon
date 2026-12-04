import http from "node:http";
import https from "node:https";
import net from "node:net";
import { StringDecoder } from "node:string_decoder";
import { createDaemonError } from "@kiteon/daemon";

export const DEFAULT_OPENCODE_URL = "http://127.0.0.1:4096";
export const DEFAULT_OPENCODE_USERNAME = "opencode";

const MAX_JSON_RESPONSE_BYTES = 8 * 1024 * 1024;
const MAX_STREAMED_HISTORY_BYTES = 128 * 1024 * 1024;
const MAX_STREAMED_ELEMENT_CHARS = 24 * 1024 * 1024;
const MAX_COMPACTED_PART_CHARS = 64 * 1024;
const MAX_STREAMED_TAIL_MESSAGES = 800;
const MAX_SSE_EVENT_BYTES = 2 * 1024 * 1024;
const DEFAULT_REQUEST_TIMEOUT_MS = 20_000;
const SSE_INACTIVITY_TIMEOUT_MS = 90_000;
const DEFAULT_SSE_RECONNECT_BASE_MS = 500;
const DEFAULT_SSE_HEALTHY_DURATION_MS = 5_000;
const MAX_CONSECUTIVE_NON_SSE_200 = 3;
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
  if (trimmed.includes("?") || trimmed.includes("#")) {
    throw new Error("OpenCode server URL must not contain query parameters or fragments");
  }
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    const safeForLog = trimmed.includes("://")
      ? trimmed.replace(/\/\/[^/?#]*@/, "//[REDACTED]@")
      : "[INVALID_URL]";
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
  sseReconnectBaseMs?: number;
  sseHealthyDurationMs?: number;
}

export class OpenCodeResponseTooLargeError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "OpenCodeResponseTooLargeError";
  }
}

function truncateOversizedString(val: string, limit = MAX_COMPACTED_PART_CHARS): string {
  return val.length > limit ? `${val.slice(0, limit)}\n... [truncated]` : val;
}

function compactMessageEntry(raw: unknown): OpenCodeMessageEntry | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const entry = raw as OpenCodeMessageEntry;
  if (!entry.info || typeof entry.info !== "object" || typeof entry.info.id !== "string") return null;
  const parts = Array.isArray(entry.parts)
    ? entry.parts.map((part) => {
        if (!part || typeof part !== "object") return part;
        let next = part;
        if (typeof part.text === "string" && part.text.length > MAX_COMPACTED_PART_CHARS) {
          next = { ...next, text: truncateOversizedString(part.text) };
        }
        if (part.state && typeof part.state === "object") {
          let nextState = part.state;
          let stateChanged = false;
          if (typeof part.state.output === "string" && part.state.output.length > MAX_COMPACTED_PART_CHARS) {
            nextState = { ...nextState, output: truncateOversizedString(part.state.output) };
            stateChanged = true;
          }
          if (typeof part.state.error === "string" && part.state.error.length > MAX_COMPACTED_PART_CHARS) {
            nextState = { ...nextState, error: truncateOversizedString(part.state.error) };
            stateChanged = true;
          }
          if (stateChanged) {
            next = { ...next, state: nextState };
          }
        }
        return next;
      })
    : [];
  return { ...entry, parts };
}

export function mapOpenCodeHttpErrorCode(statusCode: number, routePath?: string): string {
  if (statusCode === 404) {
    return routePath && /\/session\//.test(routePath) ? "THREAD_NOT_FOUND" : "NOT_FOUND";
  }
  if (statusCode === 401 || statusCode === 403) return "UNAUTHORIZED";
  if (statusCode === 429) return "RATE_LIMITED";
  if (statusCode >= 500 && statusCode < 600) return "BACKEND_UNAVAILABLE";
  return `HTTP_${statusCode}`;
}

export class OpenCodeHttpError extends Error {
  readonly code: string;
  constructor(
    public readonly statusCode: number,
    message: string,
    code?: string,
  ) {
    super(message);
    this.name = "OpenCodeHttpError";
    this.code = code ?? mapOpenCodeHttpErrorCode(statusCode);
  }
}

/**
 * Zero-dependency Node.js HTTP/HTTPS + SSE client for OpenCode Server (`opencode serve`).
 */
export class OpenCodeHttpClient {
  readonly baseUrl: string;
  private readonly authHeader?: string;
  private readonly timeoutMs: number;
  private readonly sseReconnectBaseMs: number;
  private readonly sseHealthyDurationMs: number;
  private readonly activeControllers = new Set<AbortController>();
  private closed = false;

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
    this.sseReconnectBaseMs = options.sseReconnectBaseMs ?? DEFAULT_SSE_RECONNECT_BASE_MS;
    this.sseHealthyDurationMs = options.sseHealthyDurationMs ?? DEFAULT_SSE_HEALTHY_DURATION_MS;
  }

  abortAll(): void {
    this.closed = true;
    for (const controller of Array.from(this.activeControllers)) {
      controller.abort();
    }
    this.activeControllers.clear();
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
    if (this.closed) {
      return Promise.reject(createDaemonError("BRIDGE_SHUTTING_DOWN", "OpenCode HTTP client is shut down"));
    }

    return new Promise<T>((resolve, reject) => {
      const controller = new AbortController();
      this.activeControllers.add(controller);
      let settled = false;
      const onAbort = () => {
        req.destroy(createDaemonError("BRIDGE_SHUTTING_DOWN", `OpenCode ${method} ${routePath} aborted`));
      };
      const done = (err: Error | null, val?: T) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        this.activeControllers.delete(controller);
        controller.signal.removeEventListener("abort", onAbort);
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
              done(
                new OpenCodeResponseTooLargeError(
                  `OpenCode HTTP response exceeded ${MAX_JSON_RESPONSE_BYTES} bytes`,
                ),
              );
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
              done(
                new OpenCodeHttpError(
                  status,
                  detail || `OpenCode HTTP ${status}`,
                  mapOpenCodeHttpErrorCode(status, routePath),
                ),
              );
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

      controller.signal.addEventListener("abort", onAbort, { once: true });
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

  private streamSessionMessagesTail(
    sessionId: string,
    options?: { limit?: number; maxItems?: number },
  ): Promise<OpenCodeMessageEntry[]> {
    const routePath = `/session/${encodeURIComponent(sessionId)}/message`;
    const url = this.buildUrl(
      routePath,
      options?.limit ? { limit: String(options.limit) } : undefined,
    );
    const maxItems = options?.maxItems ?? MAX_STREAMED_TAIL_MESSAGES;
    const headers: Record<string, string> = { Accept: "application/json" };
    if (this.authHeader) {
      headers.Authorization = this.authHeader;
    }
    const transport = url.protocol === "https:" ? https : http;
    const timeoutMs = Math.max(this.timeoutMs, 60_000);
    if (this.closed) {
      return Promise.reject(createDaemonError("BRIDGE_SHUTTING_DOWN", "OpenCode HTTP client is shut down"));
    }

    return new Promise<OpenCodeMessageEntry[]>((resolve, reject) => {
      const controller = new AbortController();
      this.activeControllers.add(controller);
      let settled = false;
      const onAbort = () => {
        req.destroy(createDaemonError("BRIDGE_SHUTTING_DOWN", `OpenCode GET ${routePath} aborted`));
      };
      const done = (err: Error | null, val?: OpenCodeMessageEntry[]) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        this.activeControllers.delete(controller);
        controller.signal.removeEventListener("abort", onAbort);
        if (err) reject(err);
        else resolve(val ?? []);
      };

      const req = transport.request(url, { method: "GET", headers }, (res) => {
        const status = res.statusCode ?? 0;
        if (status >= 300 && status < 400) {
          res.resume();
          done(new OpenCodeHttpError(status, `Unexpected HTTP redirect (${status}) from OpenCode server`));
          return;
        }
        if (status < 200 || status >= 300) {
          const errChunks: Buffer[] = [];
          let errBytes = 0;
          res.on("data", (c: Buffer | string) => {
            if (errBytes >= 4096) return;
            const buf = Buffer.isBuffer(c) ? c : Buffer.from(c);
            errChunks.push(buf);
            errBytes += buf.length;
          });
          res.on("end", () => {
            const text = Buffer.concat(errChunks).toString("utf8").trim().slice(0, 300);
            done(
              new OpenCodeHttpError(
                status,
                text || `OpenCode HTTP ${status}`,
                mapOpenCodeHttpErrorCode(status, routePath),
              ),
            );
          });
          res.on("error", (err) => done(err));
          return;
        }

        const decoder = new StringDecoder("utf8");
        const tail: OpenCodeMessageEntry[] = [];
        let totalBytes = 0;
        let startedArray = false;
        let finishedArray = false;
        let depth = 0;
        let inString = false;
        let escaped = false;
        let elemChunks: string[] = [];
        let elemChars = 0;
        let discardElem = false;

        const flushElement = (rawJson: string) => {
          try {
            const parsed = JSON.parse(rawJson);
            const compacted = compactMessageEntry(parsed);
            if (compacted) {
              if (tail.length >= maxItems) {
                tail.shift();
              }
              tail.push(compacted);
            }
          } catch {
            // Skip malformed element in streamed recovery
          }
        };

        const processText = (str: string) => {
          if (finishedArray) return;
          let elemStart = depth >= 2 ? 0 : -1;
          for (let i = 0; i < str.length; i += 1) {
            const code = str.charCodeAt(i);
            if (!startedArray) {
              if (code === 32 || code === 9 || code === 10 || code === 13) continue;
              if (code === 91 /* '[' */) {
                startedArray = true;
                depth = 1;
                continue;
              }
              req.destroy();
              done(new Error(`Expected JSON array from OpenCode GET ${routePath}`));
              return;
            }

            if (depth === 1) {
              if (code === 32 || code === 9 || code === 10 || code === 13 || code === 44 /* ',' */) {
                continue;
              }
              if (code === 93 /* ']' */) {
                finishedArray = true;
                return;
              }
              if (code === 123 /* '{' */ || code === 91 /* '[' */) {
                depth = 2;
                elemStart = i;
                elemChunks = [];
                elemChars = 0;
                discardElem = false;
              }
              continue;
            }

            if (inString) {
              if (escaped) {
                escaped = false;
              } else if (code === 92 /* '\\' */) {
                escaped = true;
              } else if (code === 34 /* '"' */) {
                inString = false;
              }
              continue;
            }

            if (code === 34 /* '"' */) {
              inString = true;
            } else if (code === 123 /* '{' */ || code === 91 /* '[' */) {
              depth += 1;
            } else if (code === 125 /* '}' */ || code === 93 /* ']' */) {
              depth -= 1;
              if (depth === 1) {
                if (!discardElem) {
                  const piece = str.slice(elemStart, i + 1);
                  if (elemChars + piece.length <= MAX_STREAMED_ELEMENT_CHARS) {
                    elemChunks.push(piece);
                    flushElement(elemChunks.length === 1 ? piece : elemChunks.join(""));
                  }
                }
                elemChunks = [];
                elemChars = 0;
                discardElem = false;
                elemStart = -1;
              }
            }
          }

          if (depth >= 2 && elemStart !== -1 && !discardElem) {
            const rem = str.slice(elemStart);
            elemChars += rem.length;
            if (elemChars > MAX_STREAMED_ELEMENT_CHARS) {
              discardElem = true;
              elemChunks = [];
            } else if (rem.length > 0) {
              elemChunks.push(rem);
            }
          }
        };

        res.on("data", (chunk: Buffer | string) => {
          const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
          totalBytes += buf.length;
          if (totalBytes > MAX_STREAMED_HISTORY_BYTES) {
            req.destroy();
            done(
              new OpenCodeResponseTooLargeError(
                `OpenCode streamed history exceeded ${MAX_STREAMED_HISTORY_BYTES} bytes`,
              ),
            );
            return;
          }
          processText(decoder.write(buf));
        });
        res.on("end", () => {
          const rem = decoder.end();
          if (rem) processText(rem);
          done(null, tail);
        });
        res.on("error", (err) => done(err));
      });

      const timer = setTimeout(() => {
        req.destroy();
        done(new Error(`OpenCode GET ${routePath} timed out after ${timeoutMs}ms`));
      }, timeoutMs);
      timer.unref?.();

      controller.signal.addEventListener("abort", onAbort, { once: true });
      req.on("error", (err) => done(err));
      req.end();
    });
  }

  async getSessionMessages(
    sessionId: string,
    options?: { limit?: number },
  ): Promise<OpenCodeMessageEntry[]> {
    const routePath = `/session/${encodeURIComponent(sessionId)}/message`;
    try {
      const raw = await this.requestJson<unknown>("GET", routePath, {
        ...(options?.limit ? { query: { limit: String(options.limit) } } : {}),
      });
      if (Array.isArray(raw)) {
        return raw as OpenCodeMessageEntry[];
      }
      return [];
    } catch (err) {
      if (!(err instanceof OpenCodeResponseTooLargeError)) {
        throw err;
      }
      if (options?.limit === undefined) {
        try {
          const rawLimited = await this.requestJson<unknown>("GET", routePath, {
            query: { limit: "200" },
          });
          if (Array.isArray(rawLimited)) {
            return rawLimited as OpenCodeMessageEntry[];
          }
          return [];
        } catch (err2) {
          if (!(err2 instanceof OpenCodeResponseTooLargeError)) {
            throw err2;
          }
        }
      }
      return this.streamSessionMessagesTail(sessionId, {
        limit: options?.limit ?? 200,
        maxItems: MAX_STREAMED_TAIL_MESSAGES,
      });
    }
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
      if (err instanceof OpenCodeHttpError && (err.statusCode === 404 || err.statusCode === 405)) {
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
    if (raw === true) return true;
    if (raw && typeof raw === "object" && !Array.isArray(raw)) {
      const rec = raw as Record<string, unknown>;
      return rec.aborted === true || rec.cancelled === true || rec.ok === true;
    }
    return false;
  }

  async listPermissions(): Promise<Array<Record<string, unknown>> | null> {
    try {
      const raw = await this.requestJson<unknown>("GET", "/permission");
      if (Array.isArray(raw)) {
        return raw.filter((item): item is Record<string, unknown> => Boolean(item && typeof item === "object"));
      }
      if (raw && typeof raw === "object" && Array.isArray((raw as Record<string, unknown>).permissions)) {
        return ((raw as Record<string, unknown>).permissions as unknown[]).filter(
          (item): item is Record<string, unknown> => Boolean(item && typeof item === "object"),
        );
      }
      return [];
    } catch (err) {
      if (
        err instanceof OpenCodeHttpError &&
        (err.statusCode === 404 || err.statusCode === 405 || err.statusCode === 501)
      ) {
        return null;
      }
      throw err;
    }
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
          if (v1Err instanceof OpenCodeHttpError && (v1Err.statusCode === 404 || v1Err.statusCode === 409)) {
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
    onError?: (err: Error) => void;
  }): { stop: () => void } {
    let stopped = false;
    let activeReq: http.ClientRequest | null = null;
    let reconnectTimer: NodeJS.Timeout | null = null;
    let inactivityTimer: NodeJS.Timeout | null = null;
    let healthTimer: NodeJS.Timeout | null = null;
    let connectSettleTimer: NodeJS.Timeout | null = null;
    let attempt = 0;
    let consecutiveNonSse200 = 0;
    let hasConnectedOnce = false;
    let useGlobalPath = false;

    const clearInactivityTimer = () => {
      if (inactivityTimer) {
        clearTimeout(inactivityTimer);
        inactivityTimer = null;
      }
    };

    const clearHealthTimers = () => {
      if (healthTimer) {
        clearTimeout(healthTimer);
        healthTimer = null;
      }
      if (connectSettleTimer) {
        clearTimeout(connectSettleTimer);
        connectSettleTimer = null;
      }
    };

    const scheduleReconnect = (reason: string) => {
      if (stopped || reconnectTimer !== null) return;
      clearInactivityTimer();
      clearHealthTimers();
      callbacks.onDisconnected?.(reason);
      const delay = Math.min(10_000, this.sseReconnectBaseMs * 2 ** Math.min(attempt, 5));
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
      clearHealthTimers();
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
        if (status === 401 || status === 403) {
          stopped = true;
          activeReq = null;
          res.resume();
          clearInactivityTimer();
          clearHealthTimers();
          const errMsg = `SSE authentication failed (HTTP ${status})`;
          callbacks.onDisconnected?.(errMsg);
          callbacks.onError?.(new OpenCodeHttpError(status, errMsg, "UNAUTHORIZED"));
          return;
        }
        if (status < 200 || status >= 300) {
          activeReq = null;
          res.resume();
          scheduleReconnect(`SSE HTTP ${status}`);
          return;
        }
        const contentType = String(res.headers["content-type"] ?? "").toLowerCase();
        if (!contentType.includes("text/event-stream")) {
          activeReq = null;
          res.resume();
          req.destroy();
          consecutiveNonSse200 += 1;
          if (consecutiveNonSse200 >= MAX_CONSECUTIVE_NON_SSE_200) {
            stopped = true;
            clearInactivityTimer();
            clearHealthTimers();
            const reason = `SSE unexpected content-type repeated ${consecutiveNonSse200} times: ${contentType || "none"}`;
            callbacks.onDisconnected?.(reason);
            callbacks.onError?.(new Error(reason));
            return;
          }
          scheduleReconnect(`SSE unexpected content-type: ${contentType || "none"}`);
          return;
        }
        consecutiveNonSse200 = 0;

        let streamHealthy = false;
        let connectedNotified = false;
        const notifyConnected = () => {
          if (connectedNotified || stopped || activeReq !== req) return;
          connectedNotified = true;
          if (connectSettleTimer) {
            clearTimeout(connectSettleTimer);
            connectSettleTimer = null;
          }
          const reconnected = hasConnectedOnce;
          hasConnectedOnce = true;
          callbacks.onConnected?.(reconnected);
        };
        const markStreamHealthy = () => {
          if (stopped || activeReq !== req) return;
          if (!streamHealthy) {
            streamHealthy = true;
            attempt = 0;
            if (healthTimer) {
              clearTimeout(healthTimer);
              healthTimer = null;
            }
          }
          notifyConnected();
        };

        connectSettleTimer = setTimeout(() => {
          connectSettleTimer = null;
          notifyConnected();
        }, Math.min(100, this.sseHealthyDurationMs));
        connectSettleTimer.unref?.();

        healthTimer = setTimeout(() => {
          healthTimer = null;
          markStreamHealthy();
        }, this.sseHealthyDurationMs);
        healthTimer.unref?.();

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
              markStreamHealthy();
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
        clearHealthTimers();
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
