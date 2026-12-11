import {
  BridgeHttpClient,
  BridgeHttpError,
  BridgeResponseTooLargeError,
  buildBearerAuthHeader,
  isLoopbackHostname,
  mapBridgeHttpErrorCode,
  validateBridgeHttpUrl,
} from "@kiteon/bridge-sdk";
import { createDaemonError } from "@kiteon/daemon";

export const DEFAULT_QWEN_SERVER_URL = "http://127.0.0.1:4170";

const MAX_COMPACTED_STRING_CHARS = 64 * 1024;
const MAX_STREAMED_TAIL_EVENTS = 4_000;

export {
  BridgeHttpError as QwenHttpError,
  BridgeResponseTooLargeError as QwenResponseTooLargeError,
  isLoopbackHostname as isQwenLoopbackHostname,
  mapBridgeHttpErrorCode as mapQwenHttpErrorCode,
};

/**
 * Validates and normalizes a Qwen Code Server (`qwen serve`) HTTP/HTTPS base URL.
 * Rejects embedded credentials, query/hash fragments, non-HTTP schemes, and
 * non-loopback plaintext `http://` unless `allowInsecureRemote` is explicitly true.
 */
export function validateQwenServerUrl(
  rawUrl: string,
  options: { allowInsecureRemote?: boolean } = {},
): string {
  return validateBridgeHttpUrl(rawUrl, {
    label: "Qwen server",
    allowInsecureRemote: options.allowInsecureRemote,
    secretHint: "QWEN_SERVER_TOKEN",
  });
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

/**
 * Zero-dependency Node.js HTTP/HTTPS + SSE client for Qwen Code Server (`qwen serve`),
 * backed by `@kiteon/bridge-sdk`.
 */
export class QwenHttpClient {
  readonly baseUrl: string;
  private readonly http: BridgeHttpClient;

  constructor(options: QwenHttpClientOptions) {
    const authHeader =
      options.token !== undefined && options.token.trim().length > 0
        ? buildBearerAuthHeader(options.token, "Qwen server")
        : undefined;
    this.http = new BridgeHttpClient({
      baseUrl: options.baseUrl,
      label: "Qwen",
      secretHint: "QWEN_SERVER_TOKEN",
      ...(authHeader ? { authHeader } : {}),
      allowInsecureRemote: options.allowInsecureRemote,
      timeoutMs: options.timeoutMs,
      sseReconnectBaseMs: options.sseReconnectBaseMs,
      sseHealthyDurationMs: options.sseHealthyDurationMs,
    });
    this.baseUrl = this.http.baseUrl;
  }

  abortAll(): void {
    this.http.abortAll();
  }

  requestJson<T>(
    method: "GET" | "POST" | "PATCH" | "DELETE",
    routePath: string,
    options?: {
      query?: Record<string, string | undefined>;
      body?: unknown;
      allowEmpty?: boolean;
      timeoutMs?: number;
    },
  ): Promise<T> {
    return this.http.requestJson<T>(method, routePath, {
      ...options,
      allowEmptyOn202: true,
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
      if (err instanceof BridgeHttpError && err.statusCode === 404) {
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
      if (err instanceof BridgeHttpError && (err.statusCode === 404 || err.statusCode === 405)) {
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

  async loadSession(sessionId: string): Promise<unknown> {
    const enc = encodeURIComponent(sessionId);
    const routePath = `/session/${enc}/load`;
    try {
      return await this.requestJson<unknown>("POST", routePath, {
        body: {},
        allowEmpty: true,
      });
    } catch (err) {
      if (err instanceof BridgeResponseTooLargeError) {
        const events = await this.http.streamJsonArrayTail<Record<string, unknown>>({
          method: "POST",
          routePath,
          body: {},
          mode: "root_array_or_object_field",
          objectArrayKeys: ["events", "data", "messages"],
          maxItems: MAX_STREAMED_TAIL_EVENTS,
          allowStatus405Undefined: true,
          transformItem: (raw) => {
            const compacted = compactQwenValue(raw);
            return compacted && typeof compacted === "object" && !Array.isArray(compacted)
              ? (compacted as Record<string, unknown>)
              : null;
          },
        });
        return events ? { events } : undefined;
      }
      if (err instanceof BridgeHttpError && err.statusCode === 405) {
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
      if (err instanceof BridgeHttpError && (err.statusCode === 404 || err.statusCode === 409)) {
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
      if (err instanceof BridgeHttpError && (err.statusCode === 404 || err.statusCode === 405)) {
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
      if (err instanceof BridgeHttpError && (err.statusCode === 404 || err.statusCode === 405)) {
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
    return this.http.connectSseStream({
      getRoute: () => `/session/${enc}/events`,
      getLastEventId: callbacks.getLastEventId,
      onHttpStatus: (status) => {
        if (status === 404) {
          callbacks.onDisconnected?.("SSE HTTP 404 (session closed)");
          callbacks.onSessionMissing?.();
          return "stop";
        }
        return undefined;
      },
      onFrame: (frame) => {
        try {
          const parsed = JSON.parse(frame.data) as Record<string, unknown>;
          const type =
            typeof parsed.type === "string" && parsed.type.trim().length > 0
              ? parsed.type.trim()
              : frame.eventName || "session_update";
          const dataObj =
            parsed.data && typeof parsed.data === "object" && !Array.isArray(parsed.data)
              ? (parsed.data as Record<string, unknown>)
              : parsed;
          const resolvedId =
            frame.eventId ||
            (typeof parsed.id === "string" || typeof parsed.id === "number"
              ? String(parsed.id)
              : undefined);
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
          return true;
        } catch {
          // Ignore malformed SSE JSON chunk safely
        }
        return false;
      },
      onConnected: callbacks.onConnected,
      onDisconnected: callbacks.onDisconnected,
      onError: callbacks.onError,
    });
  }
}
