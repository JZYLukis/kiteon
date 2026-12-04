import http from "node:http";
import https from "node:https";
import net from "node:net";
import { StringDecoder } from "node:string_decoder";
import { createDaemonError } from "@kiteon/daemon";

export const DEFAULT_QWEN_SERVER_URL = "http://127.0.0.1:4170";

const MAX_JSON_RESPONSE_BYTES = 8 * 1024 * 1024;
const MAX_STREAMED_HISTORY_BYTES = 128 * 1024 * 1024;
const MAX_STREAMED_ELEMENT_CHARS = 24 * 1024 * 1024;
const MAX_COMPACTED_STRING_CHARS = 64 * 1024;
const MAX_STREAMED_TAIL_EVENTS = 4_000;
const MAX_SSE_EVENT_BYTES = 2 * 1024 * 1024;
const DEFAULT_REQUEST_TIMEOUT_MS = 20_000;
const SSE_INACTIVITY_TIMEOUT_MS = 90_000;
const DEFAULT_SSE_RECONNECT_BASE_MS = 500;
const DEFAULT_SSE_HEALTHY_DURATION_MS = 5_000;
const MAX_CONSECUTIVE_NON_SSE_200 = 3;
const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const IPV4_MAPPED_LOOPBACK_HEX_RE = /^::ffff:7f[0-9a-f]{2}:[0-9a-f]{1,4}$/;

export function isQwenLoopbackHostname(hostname: string): boolean {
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
 * Validates and normalizes a Qwen Code Server (`qwen serve`) HTTP/HTTPS base URL.
 * Rejects embedded credentials, query/hash fragments, non-HTTP schemes, and
 * non-loopback plaintext `http://` unless `allowInsecureRemote` is explicitly true.
 */
export function validateQwenServerUrl(
  rawUrl: string,
  options: { allowInsecureRemote?: boolean } = {},
): string {
  const trimmed = rawUrl.trim();
  if (!trimmed) {
    throw new Error("Qwen server URL must not be empty");
  }
  if (trimmed.includes("?") || trimmed.includes("#")) {
    throw new Error("Qwen server URL must not contain query parameters or fragments");
  }
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    const safeForLog = trimmed.includes("://")
      ? trimmed.replace(/\/\/[^/?#]*@/, "//[REDACTED]@")
      : "[INVALID_URL]";
    throw new Error(`Invalid Qwen server URL: ${safeForLog}`);
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw new Error(`Qwen server URL must use http:// or https:// (got ${parsed.protocol})`);
  }
  if (parsed.username || parsed.password) {
    throw new Error("Qwen server URL must not embed credentials; use QWEN_SERVER_TOKEN instead");
  }
  if (parsed.search || parsed.hash) {
    throw new Error("Qwen server URL must not contain query parameters or fragments");
  }
  if (parsed.protocol === "http:" && !isQwenLoopbackHostname(parsed.hostname) && !options.allowInsecureRemote) {
    throw new Error(
      `Refusing insecure non-loopback http:// Qwen URL "${parsed.origin}". Use https:// or enable allowInsecureRemote explicitly.`,
    );
  }
  return parsed.toString().replace(/\/+$/, "");
}

export interface QwenHealthResponse {
  ok?: boolean;
  status?: string;
  version?: string;
  workspace?: string;
  workspaces?: string[];
  models?: Array<{ id: string; name?: string } | string>;
  defaultModel?: string;
}

export interface QwenSessionRecord {
  id?: string;
  sessionId?: string;
  displayName?: string;
  title?: string;
  cwd?: string;
  workspace?: string;
  status?: string;
  model?: string;
  mode?: string;
  createdAt?: number | string;
  updatedAt?: number | string;
}

export interface QwenSseEnvelope {
  id?: string | number;
  v?: number;
  type: string;
  data: Record<string, unknown>;
  originatorClientId?: string;
}

export interface QwenHttpClientOptions {
  baseUrl: string;
  token?: string;
  allowInsecureRemote?: boolean;
  timeoutMs?: number;
  sseReconnectBaseMs?: number;
  sseHealthyDurationMs?: number;
}

export class QwenResponseTooLargeError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "QwenResponseTooLargeError";
  }
}

function compactQwenValue(val: unknown, depth = 0): unknown {
  if (depth > 8) return undefined;
  if (typeof val === "string") {
    return val.length > MAX_COMPACTED_STRING_CHARS
      ? `${val.slice(0, MAX_COMPACTED_STRING_CHARS)}\n... [truncated]`
      : val;
  }
  if (Array.isArray(val)) {
    return val.map((item) => compactQwenValue(item, depth + 1));
  }
  if (val && typeof val === "object") {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(val as Record<string, unknown>)) {
      if (k === "__proto__" || k === "constructor" || k === "prototype") continue;
      out[k] = compactQwenValue(v, depth + 1);
    }
    return out;
  }
  return val;
}

export function mapQwenHttpErrorCode(statusCode: number, routePath?: string): string {
  if (statusCode === 404) {
    return routePath && /\/session\//.test(routePath) ? "THREAD_NOT_FOUND" : "NOT_FOUND";
  }
  if (statusCode === 401 || statusCode === 403) return "UNAUTHORIZED";
  if (statusCode === 429) return "RATE_LIMITED";
  if (statusCode >= 500 && statusCode < 600) return "BACKEND_UNAVAILABLE";
  return `HTTP_${statusCode}`;
}

export class QwenHttpError extends Error {
  readonly code: string;
  constructor(
    public readonly statusCode: number,
    message: string,
    code?: string,
  ) {
    super(message);
    this.name = "QwenHttpError";
    this.code = code ?? mapQwenHttpErrorCode(statusCode);
  }
}

/**
 * Zero-dependency Node.js HTTP/HTTPS + SSE client for Qwen Code Server (`qwen serve`).
 */
export class QwenHttpClient {
  readonly baseUrl: string;
  private readonly authHeader?: string;
  private readonly timeoutMs: number;
  private readonly sseReconnectBaseMs: number;
  private readonly sseHealthyDurationMs: number;
  private readonly activeControllers = new Set<AbortController>();
  private closed = false;

  constructor(options: QwenHttpClientOptions) {
    this.baseUrl = validateQwenServerUrl(options.baseUrl, {
      allowInsecureRemote: options.allowInsecureRemote,
    });
    const token = options.token?.trim();
    if (token) {
      if (CONTROL_CHARS_RE.test(token)) {
        throw new Error("Qwen server token must not contain control characters");
      }
      this.authHeader = `Bearer ${token}`;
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
    const bodyStr = options?.body !== undefined ? JSON.stringify(options.body) : undefined;
    const headers: Record<string, string> = {
      Accept: "application/json",
    };
    if (this.authHeader) {
      headers.Authorization = this.authHeader;
    }
    if (bodyStr !== undefined) {
      headers["Content-Type"] = "application/json; charset=utf-8";
      headers["Content-Length"] = String(Buffer.byteLength(bodyStr, "utf8"));
    }

    const timeout = options?.timeoutMs ?? this.timeoutMs;
    const transport = url.protocol === "https:" ? https : http;
    if (this.closed) {
      return Promise.reject(createDaemonError("BRIDGE_SHUTTING_DOWN", "Qwen HTTP client is shut down"));
    }

    return new Promise<T>((resolve, reject) => {
      const controller = new AbortController();
      this.activeControllers.add(controller);
      let settled = false;
      const onAbort = () => {
        req.destroy(createDaemonError("BRIDGE_SHUTTING_DOWN", `Qwen ${method} ${routePath} aborted`));
      };
      const done = (err: Error | null, val?: T) => {
        if (settled) return;
        settled = true;
        clearTimeout(hardTimer);
        this.activeControllers.delete(controller);
        controller.signal.removeEventListener("abort", onAbort);
        if (err) reject(err);
        else resolve(val as T);
      };

      const req = transport.request(
        url,
        { method, headers, timeout },
        (res) => {
          const status = res.statusCode ?? 0;
          if (status >= 300 && status < 400) {
            res.resume();
            done(new QwenHttpError(status, `Unexpected HTTP redirect (${status}) from Qwen server`));
            return;
          }
          const chunks: Buffer[] = [];
          let totalBytes = 0;
          res.on("data", (chunk: Buffer) => {
            totalBytes += chunk.length;
            if (totalBytes > MAX_JSON_RESPONSE_BYTES) {
              req.destroy();
              done(new QwenResponseTooLargeError(`Qwen response exceeded ${MAX_JSON_RESPONSE_BYTES} byte limit`));
              return;
            }
            chunks.push(chunk);
          });
          res.on("end", () => {
            const text = Buffer.concat(chunks).toString("utf8").trim();
            if (status < 200 || status >= 300) {
              let msg = `Qwen server HTTP ${status} on ${method} ${routePath}`;
              if (text) {
                try {
                  const errJson = JSON.parse(text) as Record<string, unknown>;
                  const detail =
                    typeof errJson.error === "string"
                      ? errJson.error
                      : typeof errJson.message === "string"
                        ? errJson.message
                        : undefined;
                  if (detail) msg = `${msg}: ${detail.slice(0, 240)}`;
                } catch {
                  msg = `${msg}: ${text.slice(0, 200)}`;
                }
              }
              done(new QwenHttpError(status, msg, mapQwenHttpErrorCode(status, routePath)));
              return;
            }
            if (!text) {
              if (options?.allowEmpty || status === 204 || status === 202) {
                done(null, undefined as unknown as T);
                return;
              }
              done(new QwenHttpError(status, `Empty JSON body on ${method} ${routePath}`));
              return;
            }
            try {
              done(null, JSON.parse(text) as T);
            } catch {
              done(new QwenHttpError(status, `Invalid JSON response on ${method} ${routePath}`));
            }
          });
          res.on("error", (err) => done(err));
        },
      );

      const hardTimer = setTimeout(() => {
        req.destroy(new Error(`Qwen request timed out after ${timeout}ms (${method} ${routePath})`));
      }, timeout);
      hardTimer.unref?.();

      controller.signal.addEventListener("abort", onAbort, { once: true });
      req.on("timeout", () => {
        req.destroy(new Error(`Qwen socket timed out (${method} ${routePath})`));
      });
      req.on("error", (err) => done(err));
      if (bodyStr !== undefined) {
        req.write(bodyStr);
      }
      req.end();
    });
  }

  async getHealth(): Promise<QwenHealthResponse> {
    const res = await this.requestJson<QwenHealthResponse | undefined>("GET", "/health", {
      allowEmpty: true,
    });
    return res ?? { ok: true };
  }

  async listSessions(): Promise<QwenSessionRecord[]> {
    let res: unknown;
    try {
      res = await this.requestJson<unknown>("GET", "/sessions");
    } catch (err) {
      if (err instanceof QwenHttpError && err.statusCode === 404) {
        res = await this.requestJson<unknown>("GET", "/session");
      } else {
        throw err;
      }
    }
    if (Array.isArray(res)) return res as QwenSessionRecord[];
    if (res && typeof res === "object") {
      const rec = res as Record<string, unknown>;
      if (Array.isArray(rec.sessions)) return rec.sessions as QwenSessionRecord[];
      if (Array.isArray(rec.data)) return rec.data as QwenSessionRecord[];
    }
    return [];
  }

  async createSession(options: { cwd?: string; title?: string }): Promise<QwenSessionRecord> {
    const body: Record<string, unknown> = {
      sessionScope: "thread",
      ...(options.cwd ? { cwd: options.cwd, workspace: options.cwd } : {}),
      ...(options.title ? { displayName: options.title, title: options.title } : {}),
    };
    const res = await this.requestJson<Record<string, unknown>>("POST", "/session", { body });
    if (res && typeof res.session === "object" && res.session !== null) {
      return res.session as QwenSessionRecord;
    }
    return res as unknown as QwenSessionRecord;
  }

  async renameSession(sessionId: string, title: string): Promise<QwenSessionRecord> {
    const enc = encodeURIComponent(sessionId);
    try {
      return await this.requestJson<QwenSessionRecord>("PATCH", `/session/${enc}/metadata`, {
        body: { displayName: title, title },
        allowEmpty: true,
      });
    } catch (err) {
      if (err instanceof QwenHttpError && (err.statusCode === 404 || err.statusCode === 405)) {
        return this.requestJson<QwenSessionRecord>("PATCH", `/session/${enc}`, {
          body: { displayName: title, title },
          allowEmpty: true,
        });
      }
      throw err;
    }
  }

  async deleteSession(sessionId: string): Promise<void> {
    const enc = encodeURIComponent(sessionId);
    await this.requestJson<unknown>("DELETE", `/session/${enc}`, { allowEmpty: true });
  }

  private streamLoadSessionTail(
    sessionId: string,
    maxItems = MAX_STREAMED_TAIL_EVENTS,
  ): Promise<{ events: Record<string, unknown>[] } | undefined> {
    const enc = encodeURIComponent(sessionId);
    const routePath = `/session/${enc}/load`;
    const url = this.buildUrl(routePath);
    const bodyStr = "{}";
    const headers: Record<string, string> = {
      Accept: "application/json",
      "Content-Type": "application/json; charset=utf-8",
      "Content-Length": String(Buffer.byteLength(bodyStr, "utf8")),
    };
    if (this.authHeader) {
      headers.Authorization = this.authHeader;
    }
    const timeout = Math.max(this.timeoutMs, 60_000);
    const transport = url.protocol === "https:" ? https : http;
    if (this.closed) {
      return Promise.reject(createDaemonError("BRIDGE_SHUTTING_DOWN", "Qwen HTTP client is shut down"));
    }

    return new Promise<{ events: Record<string, unknown>[] } | undefined>((resolve, reject) => {
      const controller = new AbortController();
      this.activeControllers.add(controller);
      let settled = false;
      const onAbort = () => {
        req.destroy(createDaemonError("BRIDGE_SHUTTING_DOWN", `Qwen POST ${routePath} aborted`));
      };
      const done = (err: Error | null, val?: { events: Record<string, unknown>[] }) => {
        if (settled) return;
        settled = true;
        clearTimeout(hardTimer);
        this.activeControllers.delete(controller);
        controller.signal.removeEventListener("abort", onAbort);
        if (err) reject(err);
        else resolve(val);
      };

      const req = transport.request(url, { method: "POST", headers, timeout }, (res) => {
        const status = res.statusCode ?? 0;
        if (status >= 300 && status < 400) {
          res.resume();
          done(new QwenHttpError(status, `Unexpected HTTP redirect (${status}) from Qwen server`));
          return;
        }
        if (status === 405) {
          res.resume();
          done(null, undefined);
          return;
        }
        if (status < 200 || status >= 300) {
          const errChunks: Buffer[] = [];
          let errBytes = 0;
          res.on("data", (c: Buffer) => {
            if (errBytes >= 4096) return;
            errChunks.push(c);
            errBytes += c.length;
          });
          res.on("end", () => {
            const text = Buffer.concat(errChunks).toString("utf8").trim().slice(0, 200);
            done(
              new QwenHttpError(
                status,
                `Qwen server HTTP ${status} on POST ${routePath}${text ? `: ${text}` : ""}`,
                mapQwenHttpErrorCode(status, routePath),
              ),
            );
          });
          res.on("error", (err) => done(err));
          return;
        }

        const decoder = new StringDecoder("utf8");
        const tail: Record<string, unknown>[] = [];
        let totalBytes = 0;
        let rootKind: "unknown" | "array" | "object" = "unknown";
        let depth = 0;
        let inString = false;
        let escaped = false;
        let inEventsArray = false;
        let eventsArrayDepth = 0;
        let finishedEvents = false;
        let expectingKeyAtDepth1 = false;
        let afterKeyColon = false;
        let capturingKey = false;
        let keyBuf = "";
        let lastKey = "";
        let elemChunks: string[] = [];
        let elemChars = 0;
        let discardElem = false;

        const flushElement = (rawJson: string) => {
          try {
            const parsed = JSON.parse(rawJson);
            const compacted = compactQwenValue(parsed);
            if (compacted && typeof compacted === "object" && !Array.isArray(compacted)) {
              if (tail.length >= maxItems) {
                tail.shift();
              }
              tail.push(compacted as Record<string, unknown>);
            }
          } catch {
            // Skip malformed element in streamed recovery
          }
        };

        const processText = (str: string) => {
          if (finishedEvents) return;
          let elemStart = inEventsArray && depth >= eventsArrayDepth + 1 ? 0 : -1;
          for (let i = 0; i < str.length; i += 1) {
            const code = str.charCodeAt(i);
            if (rootKind === "unknown") {
              if (code === 32 || code === 9 || code === 10 || code === 13) continue;
              if (code === 91 /* '[' */) {
                rootKind = "array";
                inEventsArray = true;
                eventsArrayDepth = 1;
                depth = 1;
                continue;
              }
              if (code === 123 /* '{' */) {
                rootKind = "object";
                depth = 1;
                expectingKeyAtDepth1 = true;
                continue;
              }
              req.destroy();
              done(new QwenHttpError(status, `Invalid JSON response on POST ${routePath}`));
              return;
            }

            if (inEventsArray) {
              if (depth === eventsArrayDepth) {
                if (code === 32 || code === 9 || code === 10 || code === 13 || code === 44 /* ',' */) {
                  continue;
                }
                if (code === 93 /* ']' */) {
                  inEventsArray = false;
                  finishedEvents = true;
                  depth -= 1;
                  return;
                }
                if (code === 123 /* '{' */ || code === 91 /* '[' */) {
                  depth = eventsArrayDepth + 1;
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
                if (depth === eventsArrayDepth) {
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
              continue;
            }

            // Root object scanning for top-level "events": [...]
            if (inString) {
              if (escaped) {
                escaped = false;
                if (capturingKey && keyBuf.length < 64) keyBuf += str[i];
              } else if (code === 92 /* '\\' */) {
                escaped = true;
              } else if (code === 34 /* '"' */) {
                inString = false;
                if (capturingKey) {
                  lastKey = keyBuf;
                  capturingKey = false;
                  expectingKeyAtDepth1 = false;
                }
              } else if (capturingKey && keyBuf.length < 64) {
                keyBuf += str[i];
              }
              continue;
            }

            if (code === 34 /* '"' */) {
              inString = true;
              if (depth === 1 && expectingKeyAtDepth1) {
                capturingKey = true;
                keyBuf = "";
              }
              continue;
            }

            if (depth === 1) {
              if (code === 58 /* ':' */) {
                afterKeyColon = true;
                expectingKeyAtDepth1 = false;
              } else if (code === 44 /* ',' */) {
                expectingKeyAtDepth1 = true;
                afterKeyColon = false;
                lastKey = "";
              } else if (code === 91 /* '[' */) {
                if (afterKeyColon && (lastKey === "events" || lastKey === "data" || lastKey === "messages")) {
                  inEventsArray = true;
                  eventsArrayDepth = 2;
                  depth = 2;
                } else {
                  depth = 2;
                }
              } else if (code === 123 /* '{' */) {
                depth = 2;
              } else if (code === 125 /* '}' */) {
                depth = 0;
                finishedEvents = true;
                return;
              }
            } else if (depth >= 2) {
              if (code === 123 /* '{' */ || code === 91 /* '[' */) {
                depth += 1;
              } else if (code === 125 /* '}' */ || code === 93 /* ']' */) {
                depth -= 1;
              }
            }
          }

          if (inEventsArray && depth >= eventsArrayDepth + 1 && elemStart !== -1 && !discardElem) {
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

        res.on("data", (chunk: Buffer) => {
          totalBytes += chunk.length;
          if (totalBytes > MAX_STREAMED_HISTORY_BYTES) {
            req.destroy(
              new QwenResponseTooLargeError(
                `Qwen streamed session exceeded ${MAX_STREAMED_HISTORY_BYTES} byte limit`,
              ),
            );
            return;
          }
          processText(decoder.write(chunk));
        });
        res.on("end", () => {
          const rem = decoder.end();
          if (rem) processText(rem);
          done(null, { events: tail });
        });
        res.on("error", (err) => done(err));
      });

      const hardTimer = setTimeout(() => {
        req.destroy(new Error(`Qwen request timed out after ${timeout}ms (POST ${routePath})`));
      }, timeout);
      hardTimer.unref?.();

      controller.signal.addEventListener("abort", onAbort, { once: true });
      req.on("timeout", () => {
        req.destroy(new Error(`Qwen socket timed out (POST ${routePath})`));
      });
      req.on("error", (err) => done(err));
      req.write(bodyStr);
      req.end();
    });
  }

  async loadSession(sessionId: string): Promise<unknown> {
    const enc = encodeURIComponent(sessionId);
    try {
      return await this.requestJson<unknown>("POST", `/session/${enc}/load`, {
        body: {},
        allowEmpty: true,
      });
    } catch (err) {
      if (err instanceof QwenResponseTooLargeError) {
        return this.streamLoadSessionTail(sessionId);
      }
      if (err instanceof QwenHttpError && err.statusCode === 405) {
        return undefined;
      }
      throw err;
    }
  }

  async sendPrompt(
    sessionId: string,
    payload: {
      prompt: Array<Record<string, unknown>>;
      text?: string;
    },
  ): Promise<{ promptId?: string; lastEventId?: string | number }> {
    const enc = encodeURIComponent(sessionId);
    const res = await this.requestJson<{ promptId?: string; lastEventId?: string | number } | undefined>(
      "POST",
      `/session/${enc}/prompt`,
      {
        body: payload,
        allowEmpty: true,
      },
    );
    return res ?? {};
  }

  async cancelSession(sessionId: string): Promise<boolean> {
    const enc = encodeURIComponent(sessionId);
    const res = await this.requestJson<unknown>(
      "POST",
      `/session/${enc}/cancel`,
      { body: {}, allowEmpty: true },
    );
    if (res === true) return true;
    if (res && typeof res === "object" && !Array.isArray(res)) {
      const rec = res as Record<string, unknown>;
      return rec.cancelled === true || rec.ok === true;
    }
    return false;
  }

  async replyPermission(
    sessionId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId?: string,
  ): Promise<void> {
    const encSession = encodeURIComponent(sessionId);
    const encReq = encodeURIComponent(requestId);
    const body =
      outcome === "selected" && optionId
        ? { outcome: { outcome: "selected", optionId } }
        : { outcome: { outcome: "cancelled" } };
    try {
      await this.requestJson<unknown>("POST", `/session/${encSession}/permission/${encReq}`, {
        body,
        allowEmpty: true,
      });
    } catch (err) {
      if (err instanceof QwenHttpError && (err.statusCode === 404 || err.statusCode === 409)) {
        throw createDaemonError("PERMISSION_STALE", err.message);
      }
      throw err;
    }
  }

  async setSessionModel(sessionId: string, modelId: string): Promise<boolean> {
    const enc = encodeURIComponent(sessionId);
    try {
      await this.requestJson<unknown>("POST", `/session/${enc}/model`, {
        body: { modelId, model: modelId },
        allowEmpty: true,
      });
      return true;
    } catch (err) {
      if (err instanceof QwenHttpError && (err.statusCode === 404 || err.statusCode === 405)) {
        return false;
      }
      throw err;
    }
  }

  async setSessionMode(sessionId: string, modeId: string): Promise<boolean> {
    const enc = encodeURIComponent(sessionId);
    try {
      await this.requestJson<unknown>("POST", `/session/${enc}/mode`, {
        body: { modeId, mode: modeId },
        allowEmpty: true,
      });
      return true;
    } catch (err) {
      if (err instanceof QwenHttpError && (err.statusCode === 404 || err.statusCode === 405)) {
        return false;
      }
      throw err;
    }
  }

  /**
   * Opens a persistent per-session SSE stream to `GET /session/:id/events`
   * supporting standard `Last-Event-ID` lossless replay on reconnect.
   */
  connectSessionEventStream(
    sessionId: string,
    callbacks: {
      getLastEventId?: () => string | undefined;
      onEvent: (event: QwenSseEnvelope, sseId?: string) => void;
      onConnected?: (reconnected: boolean) => void;
      onDisconnected?: (reason: string) => void;
      onSessionMissing?: () => void;
      onError?: (err: Error) => void;
    },
  ): { stop: () => void } {
    const enc = encodeURIComponent(sessionId);
    let stopped = false;
    let activeReq: http.ClientRequest | null = null;
    let reconnectTimer: NodeJS.Timeout | null = null;
    let inactivityTimer: NodeJS.Timeout | null = null;
    let healthTimer: NodeJS.Timeout | null = null;
    let connectSettleTimer: NodeJS.Timeout | null = null;
    let attempt = 0;
    let consecutiveNonSse200 = 0;
    let hasConnectedOnce = false;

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
      const url = this.buildUrl(`/session/${enc}/events`);
      const headers: Record<string, string> = {
        Accept: "text/event-stream",
        "Cache-Control": "no-cache",
      };
      if (this.authHeader) {
        headers.Authorization = this.authHeader;
      }
      const lastId = callbacks.getLastEventId?.();
      if (lastId && lastId.length <= 256 && !CONTROL_CHARS_RE.test(lastId)) {
        headers["Last-Event-ID"] = lastId;
      }

      const transport = url.protocol === "https:" ? https : http;
      const req = transport.request(url, { method: "GET", headers }, (res) => {
        if (stopped || activeReq !== req) {
          res.resume();
          return;
        }
        const status = res.statusCode ?? 0;
        if (status === 404) {
          // Session no longer exists on server; stop retrying cleanly
          stopped = true;
          activeReq = null;
          res.resume();
          clearInactivityTimer();
          clearHealthTimers();
          callbacks.onDisconnected?.("SSE HTTP 404 (session closed)");
          callbacks.onSessionMissing?.();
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
          callbacks.onError?.(new QwenHttpError(status, errMsg, "UNAUTHORIZED"));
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
              req.destroy(new Error("Qwen SSE inactivity timeout"));
            }
          }, SSE_INACTIVITY_TIMEOUT_MS);
          inactivityTimer.unref?.();
        };
        bumpInactivityTimer();

        let lineBuf = "";
        let eventName = "";
        let eventId = "";
        let dataLines: string[] = [];
        let dataBytes = 0;
        let discardFrame = false;

        const dispatchFrame = () => {
          const currentName = eventName;
          const currentId = eventId;
          eventName = "";
          eventId = "";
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
            const type =
              typeof parsed.type === "string" && parsed.type.trim().length > 0
                ? parsed.type.trim()
                : currentName || "session_update";
            const dataObj =
              parsed.data && typeof parsed.data === "object" && !Array.isArray(parsed.data)
                ? (parsed.data as Record<string, unknown>)
                : parsed;
            const resolvedId =
              currentId ||
              (typeof parsed.id === "string" || typeof parsed.id === "number"
                ? String(parsed.id)
                : undefined);
            markStreamHealthy();
            callbacks.onEvent(
              {
                ...(resolvedId !== undefined ? { id: resolvedId } : {}),
                ...(typeof parsed.v === "number" ? { v: parsed.v } : {}),
                type,
                data: dataObj,
                ...(typeof parsed.originatorClientId === "string"
                  ? { originatorClientId: parsed.originatorClientId }
                  : {}),
              },
              resolvedId,
            );
          } catch {
            // Ignore malformed SSE JSON chunk safely
          }
        };

        res.setEncoding("utf8");
        res.on("data", (chunk: string) => {
          if (stopped || activeReq !== req) return;
          bumpInactivityTimer();
          lineBuf += chunk;
          if (Buffer.byteLength(lineBuf, "utf8") > MAX_SSE_EVENT_BYTES) {
            req.destroy(new Error("Qwen SSE line buffer exceeded limit"));
            return;
          }
          let nl = lineBuf.indexOf("\n");
          while (nl !== -1) {
            const rawLine = lineBuf.slice(0, nl).replace(/\r$/, "");
            lineBuf = lineBuf.slice(nl + 1);
            if (rawLine === "") {
              dispatchFrame();
            } else if (rawLine.startsWith("event:")) {
              eventName = rawLine.slice(6).trim();
            } else if (rawLine.startsWith("id:")) {
              eventId = rawLine.slice(3).trim();
            } else if (rawLine.startsWith("data:")) {
              if (discardFrame) {
                nl = lineBuf.indexOf("\n");
                continue;
              }
              const part = rawLine.slice(5).trimStart();
              dataBytes += Buffer.byteLength(part, "utf8");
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
