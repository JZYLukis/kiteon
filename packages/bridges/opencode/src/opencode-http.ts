import {
  BridgeHttpClient,
  BridgeHttpError,
  BridgeResponseTooLargeError,
  buildBasicAuthHeader,
  isLoopbackHostname,
  mapBridgeHttpErrorCode,
  validateBridgeHttpUrl,
} from "@kiteon/bridge-sdk";
import { createDaemonError } from "@kiteon/daemon";

export const DEFAULT_OPENCODE_URL = "http://127.0.0.1:4096";
export const DEFAULT_OPENCODE_USERNAME = "opencode";

const MAX_COMPACTED_PART_CHARS = 64 * 1024;
const MAX_STREAMED_TAIL_MESSAGES = 800;

export {
  BridgeHttpError as OpenCodeHttpError,
  BridgeResponseTooLargeError as OpenCodeResponseTooLargeError,
  isLoopbackHostname,
  mapBridgeHttpErrorCode as mapOpenCodeHttpErrorCode,
};

/**
 * Validates and normalizes an OpenCode Server base HTTP/HTTPS URL.
 * Rejects embedded credentials, query/hash fragments, non-HTTP schemes, and
 * non-loopback plaintext `http://` unless `allowInsecureRemote` is explicitly true.
 */
export function validateOpenCodeServerUrl(
  rawUrl: string,
  options: { allowInsecureRemote?: boolean } = {},
): string {
  return validateBridgeHttpUrl(rawUrl, {
    label: "OpenCode server",
    allowInsecureRemote: options.allowInsecureRemote,
    secretHint: "OPENCODE_SERVER_PASSWORD",
  });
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

/**
 * Zero-dependency Node.js HTTP/HTTPS + SSE client for OpenCode Server (`opencode serve`),
 * backed by `@kiteon/bridge-sdk`.
 */
export class OpenCodeHttpClient {
  readonly baseUrl: string;
  private readonly http: BridgeHttpClient;
  private readonly timeoutMs: number;

  constructor(options: OpenCodeHttpClientOptions) {
    const authHeader =
      options.password !== undefined && options.password.trim().length > 0
        ? buildBasicAuthHeader(
            options.username?.trim() || DEFAULT_OPENCODE_USERNAME,
            options.password,
            "OpenCode",
          )
        : undefined;
    this.http = new BridgeHttpClient({
      baseUrl: options.baseUrl,
      label: "OpenCode",
      secretHint: "OPENCODE_SERVER_PASSWORD",
      ...(authHeader ? { authHeader } : {}),
      allowInsecureRemote: options.allowInsecureRemote,
      timeoutMs: options.timeoutMs,
      sseReconnectBaseMs: options.sseReconnectBaseMs,
      sseHealthyDurationMs: options.sseHealthyDurationMs,
    });
    this.baseUrl = this.http.baseUrl;
    this.timeoutMs = options.timeoutMs ?? 20_000;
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
      emptyReturnsObject: true,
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
      if (!(err instanceof BridgeResponseTooLargeError)) {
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
          if (!(err2 instanceof BridgeResponseTooLargeError)) {
            throw err2;
          }
        }
      }
      const streamed = await this.http.streamJsonArrayTail<OpenCodeMessageEntry>({
        method: "GET",
        routePath,
        query: { limit: String(options?.limit ?? 200) },
        mode: "root_array",
        maxItems: MAX_STREAMED_TAIL_MESSAGES,
        transformItem: compactMessageEntry,
      });
      return streamed ?? [];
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
      if (err instanceof BridgeHttpError && (err.statusCode === 404 || err.statusCode === 405)) {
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
        err instanceof BridgeHttpError &&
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
      if (err instanceof BridgeHttpError && err.statusCode === 404) {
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
          if (v1Err instanceof BridgeHttpError && (v1Err.statusCode === 404 || v1Err.statusCode === 409)) {
            throw createDaemonError("PERMISSION_STALE", v1Err.message);
          }
          throw v1Err;
        }
      }
      if (err instanceof BridgeHttpError && err.statusCode === 409) {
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
    let useGlobalPath = false;
    return this.http.connectSseStream({
      getRoute: () => (useGlobalPath ? "/global/event" : "/event"),
      onHttpStatus: (status) => {
        if (status === 404 && !useGlobalPath) {
          useGlobalPath = true;
          return "retry_now";
        }
        return undefined;
      },
      onFrame: (frame) => {
        try {
          const parsed = JSON.parse(frame.data) as Record<string, unknown>;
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
            return true;
          }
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
