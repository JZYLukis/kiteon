import http from "node:http";
import https from "node:https";
import { StringDecoder } from "node:string_decoder";
import { createBridgeError } from "./timeline.js";
import { CONTROL_CHARS_RE, validateBridgeHttpUrl } from "./url-guard.js";

const DEFAULT_MAX_JSON_RESPONSE_BYTES = 8 * 1024 * 1024;
const DEFAULT_MAX_STREAMED_HISTORY_BYTES = 128 * 1024 * 1024;
const DEFAULT_MAX_STREAMED_ELEMENT_CHARS = 24 * 1024 * 1024;
const DEFAULT_MAX_SSE_EVENT_BYTES = 2 * 1024 * 1024;
const DEFAULT_REQUEST_TIMEOUT_MS = 20_000;
const DEFAULT_SSE_INACTIVITY_TIMEOUT_MS = 90_000;
const DEFAULT_SSE_RECONNECT_BASE_MS = 500;
const DEFAULT_SSE_HEALTHY_DURATION_MS = 5_000;
const DEFAULT_MAX_CONSECUTIVE_NON_SSE_200 = 3;

export function mapBridgeHttpErrorCode(statusCode: number, routePath?: string): string {
  if (statusCode === 404) {
    return routePath && /\/session\//.test(routePath) ? "THREAD_NOT_FOUND" : "NOT_FOUND";
  }
  if (statusCode === 401 || statusCode === 403) return "UNAUTHORIZED";
  if (statusCode === 429) return "RATE_LIMITED";
  if (statusCode >= 500 && statusCode < 600) return "BACKEND_UNAVAILABLE";
  return `HTTP_${statusCode}`;
}

export class BridgeHttpError extends Error {
  readonly code: string;

  constructor(
    public readonly statusCode: number,
    message: string,
    code?: string,
  ) {
    super(message);
    this.name = "BridgeHttpError";
    this.code = code ?? mapBridgeHttpErrorCode(statusCode);
  }
}

export class BridgeResponseTooLargeError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "BridgeResponseTooLargeError";
  }
}

export interface BridgeHttpClientOptions {
  baseUrl: string;
  label?: string;
  secretHint?: string;
  authHeader?: string;
  allowInsecureRemote?: boolean;
  timeoutMs?: number;
  maxJsonBytes?: number;
  maxStreamedHistoryBytes?: number;
  maxStreamedElementChars?: number;
  maxSseEventBytes?: number;
  sseInactivityTimeoutMs?: number;
  sseReconnectBaseMs?: number;
  sseHealthyDurationMs?: number;
  maxConsecutiveNonSse200?: number;
}

export interface BridgeJsonRequestOptions {
  query?: Record<string, string | undefined>;
  body?: unknown;
  headers?: Record<string, string>;
  allowEmpty?: boolean;
  allowEmptyOn202?: boolean;
  emptyReturnsObject?: boolean;
  timeoutMs?: number;
}

export interface StreamJsonArrayTailOptions<T> {
  method: "GET" | "POST";
  routePath: string;
  query?: Record<string, string | undefined>;
  body?: unknown;
  mode: "root_array" | "root_array_or_object_field";
  objectArrayKeys?: readonly string[];
  maxItems: number;
  timeoutMs?: number;
  allowStatus405Undefined?: boolean;
  transformItem?: (raw: unknown) => T | null;
}

export interface SseRawFrame {
  eventName: string;
  eventId: string;
  data: string;
}

export interface SseStreamOptions {
  getRoute: () => string;
  getQuery?: () => Record<string, string | undefined> | undefined;
  getLastEventId?: () => string | undefined;
  headers?: Record<string, string>;
  /**
   * Optional hook for non-2xx HTTP status codes (excluding 401/403 which
   * always fail closed). Return `"retry_now"` to reconnect immediately (e.g.
   * fallback route), `"stop"` to stop permanently, or `"reconnect"` /
   * `undefined` to use exponential backoff.
   */
  onHttpStatus?: (status: number) => "stop" | "retry_now" | "reconnect" | undefined;
  /**
   * Invoked for each parsed SSE frame. Returning `true` marks the stream healthy
   * and resets reconnect backoff.
   */
  onFrame: (frame: SseRawFrame) => boolean | void;
  onConnected?: (reconnected: boolean) => void;
  onDisconnected?: (reason: string) => void;
  onError?: (err: Error) => void;
}

export interface SseStreamHandle {
  stop: () => void;
}

/**
 * Zero-dependency Node.js HTTP/HTTPS + streaming JSON tail + bounded SSE client
 * enforcing Kiteon bridge security invariants:
 * - Loopback or HTTPS-only by default (SSRF/plaintext guard)
 * - Strict 3xx redirect refusal (no credential leak to foreign origins)
 * - Bounded JSON, streaming history, and UTF-8 SSE frame buffers
 * - Tracked AbortControllers & handles so `abortAll()` leaves zero open sockets
 */
export class BridgeHttpClient {
  readonly baseUrl: string;
  readonly label: string;
  private readonly authHeader?: string;
  private readonly timeoutMs: number;
  private readonly maxJsonBytes: number;
  private readonly maxStreamedHistoryBytes: number;
  private readonly maxStreamedElementChars: number;
  private readonly maxSseEventBytes: number;
  private readonly sseInactivityTimeoutMs: number;
  private readonly sseReconnectBaseMs: number;
  private readonly sseHealthyDurationMs: number;
  private readonly maxConsecutiveNonSse200: number;
  private readonly activeControllers = new Set<AbortController>();
  private readonly activeSseHandles = new Set<SseStreamHandle>();
  private closed = false;

  constructor(options: BridgeHttpClientOptions) {
    this.label = options.label ?? "Bridge";
    this.baseUrl = validateBridgeHttpUrl(options.baseUrl, {
      label: `${this.label} server`,
      allowInsecureRemote: options.allowInsecureRemote,
      secretHint: options.secretHint,
    });
    if (options.authHeader !== undefined) {
      if (CONTROL_CHARS_RE.test(options.authHeader)) {
        throw new Error(`${this.label} Authorization header must not contain control characters`);
      }
      this.authHeader = options.authHeader;
    }
    this.timeoutMs = options.timeoutMs ?? DEFAULT_REQUEST_TIMEOUT_MS;
    this.maxJsonBytes = options.maxJsonBytes ?? DEFAULT_MAX_JSON_RESPONSE_BYTES;
    this.maxStreamedHistoryBytes = options.maxStreamedHistoryBytes ?? DEFAULT_MAX_STREAMED_HISTORY_BYTES;
    this.maxStreamedElementChars = options.maxStreamedElementChars ?? DEFAULT_MAX_STREAMED_ELEMENT_CHARS;
    this.maxSseEventBytes = options.maxSseEventBytes ?? DEFAULT_MAX_SSE_EVENT_BYTES;
    this.sseInactivityTimeoutMs = options.sseInactivityTimeoutMs ?? DEFAULT_SSE_INACTIVITY_TIMEOUT_MS;
    this.sseReconnectBaseMs = options.sseReconnectBaseMs ?? DEFAULT_SSE_RECONNECT_BASE_MS;
    this.sseHealthyDurationMs = options.sseHealthyDurationMs ?? DEFAULT_SSE_HEALTHY_DURATION_MS;
    this.maxConsecutiveNonSse200 = options.maxConsecutiveNonSse200 ?? DEFAULT_MAX_CONSECUTIVE_NON_SSE_200;
  }

  get isClosed(): boolean {
    return this.closed;
  }

  abortAll(): void {
    this.closed = true;
    for (const handle of Array.from(this.activeSseHandles)) {
      handle.stop();
    }
    this.activeSseHandles.clear();
    for (const controller of Array.from(this.activeControllers)) {
      controller.abort();
    }
    this.activeControllers.clear();
  }

  buildUrl(routePath: string, query?: Record<string, string | undefined>): URL {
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
    method: "GET" | "POST" | "PATCH" | "PUT" | "DELETE",
    routePath: string,
    options?: BridgeJsonRequestOptions,
  ): Promise<T> {
    if (this.closed) {
      return Promise.reject(createBridgeError("BRIDGE_SHUTTING_DOWN", `${this.label} HTTP client is shut down`));
    }
    const url = this.buildUrl(routePath, options?.query);
    const payload = options?.body !== undefined ? JSON.stringify(options.body) : undefined;
    const headers: Record<string, string> = {
      Accept: "application/json",
      ...(options?.headers ?? {}),
    };
    if (this.authHeader) {
      headers.Authorization = this.authHeader;
    }
    if (payload !== undefined) {
      headers["Content-Type"] = "application/json; charset=utf-8";
      headers["Content-Length"] = String(Buffer.byteLength(payload, "utf8"));
    }

    const transport = url.protocol === "https:" ? https : http;
    const timeoutMs = options?.timeoutMs ?? this.timeoutMs;

    return new Promise<T>((resolve, reject) => {
      const controller = new AbortController();
      this.activeControllers.add(controller);
      let settled = false;
      const onAbort = () => {
        req.destroy(createBridgeError("BRIDGE_SHUTTING_DOWN", `${this.label} ${method} ${routePath} aborted`));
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
        { method, headers, timeout: timeoutMs },
        (res) => {
          const status = res.statusCode ?? 0;
          if (status >= 300 && status < 400) {
            res.resume();
            done(new BridgeHttpError(status, `Unexpected HTTP redirect (${status}) from ${this.label} server`));
            return;
          }

          const chunks: Buffer[] = [];
          let totalBytes = 0;
          res.on("data", (chunk: Buffer | string) => {
            const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
            totalBytes += buf.length;
            if (totalBytes > this.maxJsonBytes) {
              req.destroy();
              done(
                new BridgeResponseTooLargeError(
                  `${this.label} HTTP response exceeded ${this.maxJsonBytes} bytes`,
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
              if (text) {
                try {
                  const parsedErr = JSON.parse(text) as { error?: unknown; message?: unknown };
                  if (typeof parsedErr.message === "string" && parsedErr.message.trim()) {
                    detail = parsedErr.message.trim().slice(0, 300);
                  } else if (typeof parsedErr.error === "string" && parsedErr.error.trim()) {
                    detail = parsedErr.error.trim().slice(0, 300);
                  }
                } catch {
                  // keep plain text detail
                }
              }
              done(
                new BridgeHttpError(
                  status,
                  detail || `${this.label} server HTTP ${status} on ${method} ${routePath}`,
                  mapBridgeHttpErrorCode(status, routePath),
                ),
              );
              return;
            }
            if (!text || status === 204) {
              if (options?.allowEmpty) {
                done(null, undefined as unknown as T);
                return;
              }
              if (options?.emptyReturnsObject) {
                done(null, {} as T);
                return;
              }
              if (status === 204 || (options?.allowEmptyOn202 && status === 202)) {
                done(null, undefined as unknown as T);
                return;
              }
              done(new BridgeHttpError(status, `Empty JSON body on ${method} ${routePath}`));
              return;
            }
            try {
              done(null, JSON.parse(text) as T);
            } catch {
              done(new BridgeHttpError(status, `Invalid JSON response from ${this.label} ${method} ${routePath}`));
            }
          });
        },
      );

      const hardTimer = setTimeout(() => {
        req.destroy(new Error(`${this.label} ${method} ${routePath} timed out after ${timeoutMs}ms`));
      }, timeoutMs);
      hardTimer.unref?.();

      controller.signal.addEventListener("abort", onAbort, { once: true });
      req.on("timeout", () => {
        req.destroy(new Error(`${this.label} socket timed out (${method} ${routePath})`));
      });
      req.on("error", (err) => done(err));
      if (payload !== undefined) {
        req.write(payload);
      }
      req.end();
    });
  }

  /**
   * Streams a large JSON array (or top-level object containing a target array
   * field) keeping only the bounded tail of parsed & optionally compacted items.
   */
  streamJsonArrayTail<T>(options: StreamJsonArrayTailOptions<T>): Promise<T[] | undefined> {
    if (this.closed) {
      return Promise.reject(createBridgeError("BRIDGE_SHUTTING_DOWN", `${this.label} HTTP client is shut down`));
    }
    const url = this.buildUrl(options.routePath, options.query);
    const payload = options.body !== undefined ? JSON.stringify(options.body) : undefined;
    const headers: Record<string, string> = { Accept: "application/json" };
    if (this.authHeader) {
      headers.Authorization = this.authHeader;
    }
    if (payload !== undefined) {
      headers["Content-Type"] = "application/json; charset=utf-8";
      headers["Content-Length"] = String(Buffer.byteLength(payload, "utf8"));
    }
    const transport = url.protocol === "https:" ? https : http;
    const timeoutMs = options.timeoutMs ?? Math.max(this.timeoutMs, 60_000);
    const targetKeys = new Set(options.objectArrayKeys ?? ["events", "data", "messages"]);

    return new Promise<T[] | undefined>((resolve, reject) => {
      const controller = new AbortController();
      this.activeControllers.add(controller);
      let settled = false;
      const onAbort = () => {
        req.destroy(
          createBridgeError("BRIDGE_SHUTTING_DOWN", `${this.label} ${options.method} ${options.routePath} aborted`),
        );
      };
      const done = (err: Error | null, val?: T[]) => {
        if (settled) return;
        settled = true;
        clearTimeout(hardTimer);
        this.activeControllers.delete(controller);
        controller.signal.removeEventListener("abort", onAbort);
        if (err) reject(err);
        else resolve(val);
      };

      const req = transport.request(url, { method: options.method, headers, timeout: timeoutMs }, (res) => {
        const status = res.statusCode ?? 0;
        if (status >= 300 && status < 400) {
          res.resume();
          done(new BridgeHttpError(status, `Unexpected HTTP redirect (${status}) from ${this.label} server`));
          return;
        }
        if (options.allowStatus405Undefined && status === 405) {
          res.resume();
          done(null, undefined);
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
              new BridgeHttpError(
                status,
                text || `${this.label} HTTP ${status} on ${options.method} ${options.routePath}`,
                mapBridgeHttpErrorCode(status, options.routePath),
              ),
            );
          });
          res.on("error", (err) => done(err));
          return;
        }

        const decoder = new StringDecoder("utf8");
        const tail: T[] = [];
        let totalBytes = 0;
        let rootKind: "unknown" | "array" | "object" = "unknown";
        let depth = 0;
        let inString = false;
        let escaped = false;
        let inTargetArray = false;
        let targetArrayDepth = 0;
        let finishedTarget = false;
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
            const transformed = options.transformItem ? options.transformItem(parsed) : (parsed as T);
            if (transformed !== null && transformed !== undefined) {
              if (tail.length >= options.maxItems) {
                tail.shift();
              }
              tail.push(transformed);
            }
          } catch {
            // Skip malformed element in streamed recovery
          }
        };

        const processText = (str: string) => {
          if (finishedTarget) return;
          let elemStart = inTargetArray && depth >= targetArrayDepth + 1 ? 0 : -1;
          for (let i = 0; i < str.length; i += 1) {
            const code = str.charCodeAt(i);
            if (rootKind === "unknown") {
              if (code === 32 || code === 9 || code === 10 || code === 13) continue;
              if (code === 91 /* '[' */) {
                rootKind = "array";
                inTargetArray = true;
                targetArrayDepth = 1;
                depth = 1;
                continue;
              }
              if (options.mode === "root_array_or_object_field" && code === 123 /* '{' */) {
                rootKind = "object";
                depth = 1;
                expectingKeyAtDepth1 = true;
                continue;
              }
              req.destroy();
              done(
                new BridgeHttpError(
                  status,
                  `Expected JSON ${options.mode === "root_array" ? "array" : "array/object"} from ${this.label} ${options.method} ${options.routePath}`,
                ),
              );
              return;
            }

            if (inTargetArray) {
              if (depth === targetArrayDepth) {
                if (code === 32 || code === 9 || code === 10 || code === 13 || code === 44 /* ',' */) {
                  continue;
                }
                if (code === 93 /* ']' */) {
                  inTargetArray = false;
                  finishedTarget = true;
                  depth -= 1;
                  return;
                }
                if (code === 123 /* '{' */ || code === 91 /* '[' */) {
                  depth = targetArrayDepth + 1;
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
                if (depth === targetArrayDepth) {
                  if (!discardElem) {
                    const piece = str.slice(elemStart, i + 1);
                    if (elemChars + piece.length <= this.maxStreamedElementChars) {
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

            // Root object scanning for top-level target array key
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
                if (afterKeyColon && targetKeys.has(lastKey)) {
                  inTargetArray = true;
                  targetArrayDepth = 2;
                  depth = 2;
                } else {
                  depth = 2;
                }
              } else if (code === 123 /* '{' */) {
                depth = 2;
              } else if (code === 125 /* '}' */) {
                depth = 0;
                finishedTarget = true;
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

          if (inTargetArray && depth >= targetArrayDepth + 1 && elemStart !== -1 && !discardElem) {
            const rem = str.slice(elemStart);
            elemChars += rem.length;
            if (elemChars > this.maxStreamedElementChars) {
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
          if (totalBytes > this.maxStreamedHistoryBytes) {
            req.destroy();
            done(
              new BridgeResponseTooLargeError(
                `${this.label} streamed history exceeded ${this.maxStreamedHistoryBytes} bytes`,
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

      const hardTimer = setTimeout(() => {
        req.destroy(new Error(`${this.label} ${options.method} ${options.routePath} timed out after ${timeoutMs}ms`));
      }, timeoutMs);
      hardTimer.unref?.();

      controller.signal.addEventListener("abort", onAbort, { once: true });
      req.on("timeout", () => {
        req.destroy(new Error(`${this.label} socket timed out (${options.method} ${options.routePath})`));
      });
      req.on("error", (err) => done(err));
      if (payload !== undefined) {
        req.write(payload);
      }
      req.end();
    });
  }

  /**
   * Opens a persistent Server-Sent Events (SSE) stream with strict UTF-8 byte
   * bounds, inactivity timeout, exponential reconnect backoff, and `Last-Event-ID`
   * support.
   */
  connectSseStream(options: SseStreamOptions): SseStreamHandle {
    let stopped = this.closed;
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

    const stopInternal = () => {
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
      this.activeSseHandles.delete(handle);
    };

    const handle: SseStreamHandle = { stop: stopInternal };

    const scheduleReconnect = (reason: string) => {
      if (stopped || reconnectTimer !== null) return;
      clearInactivityTimer();
      clearHealthTimers();
      options.onDisconnected?.(reason);
      if (stopped || reconnectTimer !== null || activeReq !== null) return;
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
      const route = options.getRoute();
      const url = this.buildUrl(route, options.getQuery?.());
      const headers: Record<string, string> = {
        Accept: "text/event-stream",
        "Cache-Control": "no-cache",
        ...(options.headers ?? {}),
      };
      if (this.authHeader) {
        headers.Authorization = this.authHeader;
      }
      const lastId = options.getLastEventId?.();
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
        if (status === 401 || status === 403) {
          stopInternal();
          const errMsg = `SSE authentication failed (HTTP ${status})`;
          options.onDisconnected?.(errMsg);
          options.onError?.(new BridgeHttpError(status, errMsg, "UNAUTHORIZED"));
          return;
        }
        if (status < 200 || status >= 300) {
          activeReq = null;
          res.resume();
          const action = options.onHttpStatus?.(status);
          if (action === "stop") {
            stopInternal();
            return;
          }
          if (action === "retry_now") {
            if (!stopped) connectOnce();
            return;
          }
          scheduleReconnect(`SSE HTTP ${status}`);
          return;
        }
        const contentType = String(res.headers["content-type"] ?? "").toLowerCase();
        if (!contentType.includes("text/event-stream")) {
          activeReq = null;
          res.resume();
          req.destroy();
          consecutiveNonSse200 += 1;
          if (consecutiveNonSse200 >= this.maxConsecutiveNonSse200) {
            stopInternal();
            const reason = `SSE unexpected content-type repeated ${consecutiveNonSse200} times: ${contentType || "none"}`;
            options.onDisconnected?.(reason);
            options.onError?.(new Error(reason));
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
          options.onConnected?.(reconnected);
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
              req.destroy(new Error(`${this.label} SSE inactivity timeout`));
            }
          }, this.sseInactivityTimeoutMs);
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
          const rawData = dataLines.join("\n").trim();
          dataLines = [];
          dataBytes = 0;
          if (!rawData) return;
          const healthy = options.onFrame({
            eventName: currentName,
            eventId: currentId,
            data: rawData,
          });
          if (healthy === true) {
            markStreamHealthy();
          }
        };

        res.setEncoding("utf8");
        res.on("data", (chunk: string) => {
          if (stopped || activeReq !== req) return;
          bumpInactivityTimer();
          lineBuf += chunk;
          const hardChunkCap = Math.max(this.maxSseEventBytes * 4, 64 * 1024);
          if (Buffer.byteLength(lineBuf, "utf8") > hardChunkCap) {
            req.destroy(new Error(`${this.label} SSE line buffer exceeded limit`));
            return;
          }
          let nl = lineBuf.indexOf("\n");
          while (nl !== -1) {
            const rawLine = lineBuf.slice(0, nl).replace(/\r$/, "");
            lineBuf = lineBuf.slice(nl + 1);
            if (rawLine === "") {
              dispatchFrame();
              if (stopped || activeReq !== req) return;
            } else if (rawLine.startsWith("event:")) {
              eventName = rawLine.slice(6).trim().slice(0, 256);
            } else if (rawLine.startsWith("id:")) {
              eventId = rawLine.slice(3).trim().slice(0, 256);
            } else if (rawLine.startsWith("data:")) {
              if (discardFrame) {
                nl = lineBuf.indexOf("\n");
                continue;
              }
              const part = rawLine.slice(5).trimStart();
              dataBytes += Buffer.byteLength(part, "utf8");
              if (dataBytes <= this.maxSseEventBytes) {
                dataLines.push(part);
              } else {
                discardFrame = true;
                dataLines = [];
                dataBytes = 0;
              }
            }
            nl = lineBuf.indexOf("\n");
          }
          if (stopped || activeReq !== req) return;
          if (Buffer.byteLength(lineBuf, "utf8") > this.maxSseEventBytes) {
            req.destroy(new Error(`${this.label} SSE line buffer exceeded limit`));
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
      // Arm pre-header connect timeout so a blackholed socket triggers reconnect cleanly
      inactivityTimer = setTimeout(() => {
        if (activeReq === req && !stopped) {
          req.destroy(new Error(`${this.label} SSE connect/response timeout`));
        }
      }, this.sseInactivityTimeoutMs);
      inactivityTimer.unref?.();
      req.on("error", (err) => {
        if (stopped || activeReq !== req) return;
        activeReq = null;
        scheduleReconnect(err.message);
      });
      req.end();
    };

    if (!stopped) {
      this.activeSseHandles.add(handle);
      connectOnce();
    }
    return handle;
  }
}
