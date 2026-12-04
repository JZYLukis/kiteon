import { StringDecoder } from "node:string_decoder";
import {
  AcpAdapterHandler,
  AcpCancelParams,
  AcpInitializeParams,
  AcpListSessionsParams,
  AcpLoadSessionParams,
  AcpNewSessionParams,
  AcpPermissionOutcome,
  AcpPermissionRequestParams,
  AcpPromptParams,
  AcpRpcError,
  AcpServerContext,
  AcpSessionUpdate,
  AcpSetConfigOptionParams,
  AcpSetModeParams,
  JSONRPC_INTERNAL_ERROR,
  JSONRPC_INVALID_PARAMS,
  JSONRPC_INVALID_REQUEST,
  JSONRPC_METHOD_NOT_FOUND,
  JSONRPC_PARSE_ERROR,
  JsonRpcId,
} from "./types.js";

export interface StdioAcpServerOptions {
  input?: NodeJS.ReadableStream;
  output?: NodeJS.WritableStream;
  stderr?: NodeJS.WritableStream;
  debug?: boolean;
  maxLineBytes?: number;
  defaultPermissionTimeoutMs?: number;
  /**
   * When true (default for CLI usage), attaches `SIGINT`/`SIGTERM` listeners
   * and exits cleanly when `input` closes. Set `false` for in-process stream tests.
   */
  manageProcessSignals?: boolean;
}

interface PendingReverseCall {
  resolve: (outcome: AcpPermissionOutcome) => void;
  timer: NodeJS.Timeout;
}

const DEFAULT_MAX_LINE_BYTES = 16 * 1024 * 1024;
const DEFAULT_PERMISSION_TIMEOUT_MS = 10 * 60_000;

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isValidJsonRpcId(id: unknown): id is JsonRpcId {
  return typeof id === "string" || (typeof id === "number" && Number.isSafeInteger(id));
}

/**
 * Standard JSON-RPC 2.0 NDJSON server implementing the Agent Client Protocol
 * (ACP) over stdio (or arbitrary streams for deterministic testing).
 */
export class StdioAcpServer {
  private readonly handler: AcpAdapterHandler;
  private readonly input: NodeJS.ReadableStream;
  private readonly output: NodeJS.WritableStream;
  private readonly stderr: NodeJS.WritableStream;
  private readonly debug: boolean;
  private readonly maxLineBytes: number;
  private readonly defaultPermissionTimeoutMs: number;
  private readonly manageProcessSignals: boolean;

  private started = false;
  private stopped = false;
  private inputClosed = false;
  private stopPromise: Promise<void> | null = null;
  private inputDecoder = new StringDecoder("utf8");
  private inputBuf = "";
  private discardingOversizedLine = false;
  private nextServerReqId = 1;
  private readonly inFlightRequests = new Set<Promise<void>>();
  private readonly pendingReverse = new Map<string, PendingReverseCall>();
  private readonly ctx: AcpServerContext;

  private readonly onDataBound = (chunk: string | Buffer) => {
    this.onInputChunk(typeof chunk === "string" ? chunk : this.inputDecoder.write(chunk));
  };
  private readonly onEndBound = () => {
    const trailing = this.inputDecoder.end();
    if (trailing.length > 0) {
      this.onInputChunk(trailing);
    }
    if (this.inputBuf.trim().length > 0 && !this.discardingOversizedLine) {
      this.onInputChunk("\n");
    }
    const p = this.stop({ drainInFlight: true });
    if (this.manageProcessSignals) {
      void p.finally(() => process.exit(0));
    }
  };
  private readonly onSignalBound = () => {
    void this.stop({ drainInFlight: false }).finally(() => {
      if (this.manageProcessSignals) process.exit(0);
    });
  };

  constructor(handler: AcpAdapterHandler, options: StdioAcpServerOptions = {}) {
    this.handler = handler;
    this.input = options.input ?? process.stdin;
    this.output = options.output ?? process.stdout;
    this.stderr = options.stderr ?? process.stderr;
    this.debug = options.debug ?? false;
    this.maxLineBytes = options.maxLineBytes ?? DEFAULT_MAX_LINE_BYTES;
    this.defaultPermissionTimeoutMs = options.defaultPermissionTimeoutMs ?? DEFAULT_PERMISSION_TIMEOUT_MS;
    this.manageProcessSignals = options.manageProcessSignals ?? false;

    this.ctx = {
      sendSessionUpdate: (sessionId, update) => this.sendSessionUpdate(sessionId, update),
      requestPermission: (params, timeoutMs) => this.requestPermission(params, timeoutMs),
      logStderr: (message) => this.logStderr(message),
    };
  }

  start(): void {
    if (this.started || this.stopped) return;
    this.started = true;

    this.input.on("data", this.onDataBound);
    this.input.on("end", this.onEndBound);
    this.input.on("close", this.onEndBound);
    this.input.on("error", this.onEndBound);

    if (this.manageProcessSignals) {
      process.on("SIGINT", this.onSignalBound);
      process.on("SIGTERM", this.onSignalBound);
    }
  }

  stop(options: { drainInFlight?: boolean } = {}): Promise<void> {
    if (this.stopPromise) return this.stopPromise;
    this.inputClosed = true;
    this.inputDecoder = new StringDecoder("utf8");
    this.inputBuf = "";
    this.discardingOversizedLine = false;

    this.input.off("data", this.onDataBound);
    this.input.off("end", this.onEndBound);
    this.input.off("close", this.onEndBound);
    this.input.off("error", this.onEndBound);

    if (this.manageProcessSignals) {
      process.off("SIGINT", this.onSignalBound);
      process.off("SIGTERM", this.onSignalBound);
    }

    for (const [id, entry] of this.pendingReverse.entries()) {
      clearTimeout(entry.timer);
      this.pendingReverse.delete(id);
      entry.resolve({ outcome: "cancelled" });
    }

    this.stopPromise = (async () => {
      if (options.drainInFlight && this.inFlightRequests.size > 0) {
        // Give quick in-flight requests (e.g. initialize/session/new followed by half-close EOF)
        // a brief window to flush their responses before shutting down the handler.
        await Promise.race([
          Promise.allSettled(Array.from(this.inFlightRequests)),
          new Promise<void>((r) => setTimeout(r, 250)),
        ]);
      }
      this.stopped = true;
      try {
        await this.handler.shutdown?.();
      } catch (err) {
        this.logStderr(`Shutdown error: ${err instanceof Error ? err.message : String(err)}`);
      }
    })();

    return this.stopPromise;
  }

  logStderr(message: string): void {
    if (!this.debug && !message.startsWith("[error]")) return;
    try {
      this.stderr.write(`${message.endsWith("\n") ? message : `${message}\n`}`);
    } catch {
      // ignore stderr write failures
    }
  }

  private writeFrame(frame: Record<string, unknown>): boolean {
    if (this.stopped) return false;
    try {
      this.output.write(`${JSON.stringify(frame)}\n`, "utf8");
      return true;
    } catch {
      return false;
    }
  }

  sendNotification(method: string, params?: Record<string, unknown>): boolean {
    return this.writeFrame({
      jsonrpc: "2.0",
      method,
      ...(params !== undefined ? { params } : {}),
    });
  }

  sendSessionUpdate(sessionId: string, update: AcpSessionUpdate): boolean {
    return this.sendNotification("session/update", {
      sessionId,
      update,
    });
  }

  requestPermission(
    params: AcpPermissionRequestParams,
    timeoutMs = this.defaultPermissionTimeoutMs,
  ): Promise<AcpPermissionOutcome> {
    if (this.stopped || this.inputClosed) {
      return Promise.resolve({ outcome: "cancelled" });
    }
    const id = `srv_perm_${this.nextServerReqId}`;
    this.nextServerReqId += 1;

    return new Promise<AcpPermissionOutcome>((resolve) => {
      const timer = setTimeout(() => {
        this.pendingReverse.delete(id);
        resolve({ outcome: "cancelled" });
      }, timeoutMs);

      this.pendingReverse.set(id, { resolve, timer });
      const ok = this.writeFrame({
        jsonrpc: "2.0",
        id,
        method: "session/request_permission",
        params: params as unknown as Record<string, unknown>,
      });
      if (!ok) {
        clearTimeout(timer);
        this.pendingReverse.delete(id);
        resolve({ outcome: "cancelled" });
      }
    });
  }

  private sendResult(id: JsonRpcId, result: unknown): void {
    this.writeFrame({
      jsonrpc: "2.0",
      id,
      result: result ?? {},
    });
  }

  private sendError(id: JsonRpcId | null, code: number, message: string, data?: unknown): void {
    this.writeFrame({
      jsonrpc: "2.0",
      id,
      error: data !== undefined ? { code, message, data } : { code, message },
    });
  }

  private onInputChunk(chunk: string): void {
    let data = chunk;
    if (this.discardingOversizedLine) {
      const nl = data.indexOf("\n");
      if (nl === -1) return;
      this.discardingOversizedLine = false;
      data = data.slice(nl + 1);
      if (data.length === 0) return;
    }

    this.inputBuf += data;
    let start = 0;
    let nl = this.inputBuf.indexOf("\n", start);
    while (nl !== -1) {
      const line = this.inputBuf.slice(start, nl).trim();
      start = nl + 1;
      if (line.length > this.maxLineBytes) {
        this.sendError(null, JSONRPC_INVALID_REQUEST, "JSON-RPC line exceeded maximum frame size");
      } else if (line.length > 0) {
        this.handleLine(line);
      }
      nl = this.inputBuf.indexOf("\n", start);
    }

    const remainder = start > 0 ? this.inputBuf.slice(start) : this.inputBuf;
    if (remainder.length > this.maxLineBytes) {
      this.inputBuf = "";
      this.discardingOversizedLine = true;
      this.sendError(null, JSONRPC_INVALID_REQUEST, "JSON-RPC line exceeded maximum frame size");
    } else {
      this.inputBuf = remainder;
    }
  }

  private handleLine(line: string): void {
    let parsed: unknown;
    try {
      parsed = JSON.parse(line);
    } catch {
      this.sendError(null, JSONRPC_PARSE_ERROR, "Parse error: invalid JSON");
      return;
    }
    if (!isRecord(parsed)) {
      this.sendError(null, JSONRPC_INVALID_REQUEST, "Invalid Request: expected JSON object");
      return;
    }

    const hasMethod = typeof parsed.method === "string";
    const idProvided = "id" in parsed && parsed.id !== undefined;

    // Ignore unsolicited null-id JSON-RPC response/error frames to prevent error loops
    if (!hasMethod && parsed.id === null && ("error" in parsed || "result" in parsed)) {
      return;
    }

    if (idProvided && !isValidJsonRpcId(parsed.id)) {
      this.sendError(null, JSONRPC_INVALID_REQUEST, "Invalid Request: id must be a string or safe integer");
      return;
    }

    const hasId = idProvided && isValidJsonRpcId(parsed.id);

    // Response to our server-initiated reverse RPC (e.g. session/request_permission)
    if (hasId && !hasMethod && ("result" in parsed || "error" in parsed)) {
      this.handleReverseResponse(String(parsed.id), parsed);
      return;
    }

    if (!hasMethod) {
      this.sendError(hasId ? (parsed.id as JsonRpcId) : null, JSONRPC_INVALID_REQUEST, "Invalid Request: missing method");
      return;
    }

    const method = parsed.method as string;
    const params = parsed.params === undefined ? {} : parsed.params;
    if (!isRecord(params)) {
      if (hasId) {
        this.sendError(parsed.id as JsonRpcId, JSONRPC_INVALID_PARAMS, "Invalid params: expected object");
      }
      return;
    }

    if (hasId) {
      const task = this.handleRequest(parsed.id as JsonRpcId, method, params).finally(() => {
        this.inFlightRequests.delete(task);
      });
      this.inFlightRequests.add(task);
    } else {
      void this.handleNotification(method, params);
    }
  }

  private handleReverseResponse(id: string, msg: Record<string, unknown>): void {
    const entry = this.pendingReverse.get(id);
    if (!entry) return;
    this.pendingReverse.delete(id);
    clearTimeout(entry.timer);

    if (isRecord(msg.error) || !isRecord(msg.result)) {
      entry.resolve({ outcome: "cancelled" });
      return;
    }

    const forbiddenKeys = new Set(["__proto__", "constructor", "prototype"]);
    const sanitizeObj = (val: unknown, depth: number): unknown => {
      if (depth > 12) return undefined;
      if (Array.isArray(val)) return val.map((item) => sanitizeObj(item, depth + 1));
      if (isRecord(val)) {
        const clean: Record<string, unknown> = {};
        for (const [k, v] of Object.entries(val)) {
          if (forbiddenKeys.has(k)) continue;
          clean[k] = sanitizeObj(v, depth + 1);
        }
        return clean;
      }
      return val;
    };
    const parseExtra = (src: Record<string, unknown>) => {
      let answers: Record<string, string | string[]> | undefined;
      if (isRecord(src.answers)) {
        const cleanAnswers: Record<string, string | string[]> = {};
        for (const [k, v] of Object.entries(src.answers)) {
          if (forbiddenKeys.has(k) || k.length === 0) continue;
          if (typeof v === "string" && v.trim().length > 0) {
            cleanAnswers[k] = v;
          } else if (Array.isArray(v)) {
            const list = v.filter((item): item is string => typeof item === "string" && item.trim().length > 0);
            if (list.length > 0) cleanAnswers[k] = list;
          }
        }
        if (Object.keys(cleanAnswers).length > 0) answers = cleanAnswers;
      }
      let updatedInput: Record<string, unknown> | undefined;
      if (isRecord(src.updatedInput)) {
        const cleaned = sanitizeObj(src.updatedInput, 0) as Record<string, unknown>;
        if (Object.keys(cleaned).length > 0) updatedInput = cleaned;
      }
      const message = typeof src.message === "string" && src.message.trim().length > 0 ? src.message.trim() : undefined;
      return {
        ...(answers ? { answers } : {}),
        ...(updatedInput ? { updatedInput } : {}),
        ...(message ? { message } : {}),
      };
    };

    const rawOutcome = msg.result.outcome;
    if (isRecord(rawOutcome)) {
      const extra = { ...parseExtra(msg.result), ...parseExtra(rawOutcome) };
      if (rawOutcome.outcome === "selected") {
        const optionId =
          typeof rawOutcome.optionId === "string" && rawOutcome.optionId.length > 0
            ? rawOutcome.optionId
            : extra.answers || extra.updatedInput
              ? "submitted"
              : "";
        if (optionId.length > 0) {
          entry.resolve({ outcome: "selected", optionId, ...extra });
          return;
        }
      }
      entry.resolve({ outcome: "cancelled", ...(extra.message ? { message: extra.message } : {}) });
      return;
    }

    // Fallback for flattened `{ outcome: "selected", optionId }` clients
    const flatExtra = parseExtra(msg.result);
    if (msg.result.outcome === "selected") {
      const optionId =
        typeof msg.result.optionId === "string" && msg.result.optionId.length > 0
          ? msg.result.optionId
          : flatExtra.answers || flatExtra.updatedInput
            ? "submitted"
            : "";
      if (optionId.length > 0) {
        entry.resolve({ outcome: "selected", optionId, ...flatExtra });
        return;
      }
    }

    entry.resolve({ outcome: "cancelled", ...(flatExtra.message ? { message: flatExtra.message } : {}) });
  }

  private async handleNotification(method: string, params: Record<string, unknown>): Promise<void> {
    try {
      if (method === "session/cancel") {
        if (typeof params.sessionId === "string" && params.sessionId.trim().length > 0) {
          await this.handler.cancel({ sessionId: params.sessionId } as AcpCancelParams, this.ctx);
        }
      }
    } catch (err) {
      this.logStderr(`[error] Notification ${method} failed: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  private async handleRequest(id: JsonRpcId, method: string, params: Record<string, unknown>): Promise<void> {
    try {
      switch (method) {
        case "initialize": {
          if (
            params.protocolVersion !== undefined &&
            (typeof params.protocolVersion !== "number" ||
              !Number.isSafeInteger(params.protocolVersion) ||
              params.protocolVersion < 1)
          ) {
            throw new AcpRpcError(
              JSONRPC_INVALID_PARAMS,
              "initialize protocolVersion must be a finite integer >= 1",
            );
          }
          const result = await this.handler.initialize(params as AcpInitializeParams, this.ctx);
          this.sendResult(id, result);
          return;
        }
        case "session/new": {
          if (typeof params.cwd !== "string" || params.cwd.trim().length === 0) {
            throw new AcpRpcError(JSONRPC_INVALID_PARAMS, "session/new requires non-empty string cwd");
          }
          const result = await this.handler.newSession(params as unknown as AcpNewSessionParams, this.ctx);
          this.sendResult(id, result);
          return;
        }
        case "session/load": {
          if (!this.handler.loadSession) {
            throw new AcpRpcError(JSONRPC_METHOD_NOT_FOUND, "session/load is not supported by this adapter");
          }
          if (typeof params.sessionId !== "string" || params.sessionId.trim().length === 0) {
            throw new AcpRpcError(JSONRPC_INVALID_PARAMS, "session/load requires non-empty sessionId");
          }
          if (typeof params.cwd !== "string" || params.cwd.trim().length === 0) {
            throw new AcpRpcError(JSONRPC_INVALID_PARAMS, "session/load requires non-empty cwd");
          }
          const result = await this.handler.loadSession(params as unknown as AcpLoadSessionParams, this.ctx);
          this.sendResult(id, result);
          return;
        }
        case "session/list": {
          if (!this.handler.listSessions) {
            throw new AcpRpcError(JSONRPC_METHOD_NOT_FOUND, "session/list is not supported by this adapter");
          }
          const result = await this.handler.listSessions(params as AcpListSessionsParams, this.ctx);
          this.sendResult(id, result);
          return;
        }
        case "session/prompt": {
          if (typeof params.sessionId !== "string" || params.sessionId.trim().length === 0) {
            throw new AcpRpcError(JSONRPC_INVALID_PARAMS, "session/prompt requires non-empty sessionId");
          }
          if (!Array.isArray(params.prompt)) {
            throw new AcpRpcError(JSONRPC_INVALID_PARAMS, "session/prompt requires prompt array");
          }
          const result = await this.handler.prompt(params as unknown as AcpPromptParams, this.ctx);
          this.sendResult(id, result);
          return;
        }
        case "session/cancel": {
          if (typeof params.sessionId !== "string" || params.sessionId.trim().length === 0) {
            throw new AcpRpcError(JSONRPC_INVALID_PARAMS, "session/cancel requires non-empty sessionId");
          }
          await this.handler.cancel({ sessionId: params.sessionId }, this.ctx);
          this.sendResult(id, {});
          return;
        }
        case "session/set_mode": {
          if (!this.handler.setMode) {
            throw new AcpRpcError(JSONRPC_METHOD_NOT_FOUND, "session/set_mode is not supported by this adapter");
          }
          if (
            typeof params.sessionId !== "string" ||
            params.sessionId.trim().length === 0 ||
            typeof params.modeId !== "string" ||
            params.modeId.trim().length === 0
          ) {
            throw new AcpRpcError(JSONRPC_INVALID_PARAMS, "session/set_mode requires sessionId and modeId");
          }
          const result = await this.handler.setMode(params as unknown as AcpSetModeParams, this.ctx);
          this.sendResult(id, result);
          return;
        }
        case "session/set_config_option": {
          if (!this.handler.setConfigOption) {
            throw new AcpRpcError(
              JSONRPC_METHOD_NOT_FOUND,
              "session/set_config_option is not supported by this adapter",
            );
          }
          if (
            typeof params.sessionId !== "string" ||
            params.sessionId.trim().length === 0 ||
            typeof params.configId !== "string" ||
            params.configId.trim().length === 0 ||
            typeof params.value !== "string"
          ) {
            throw new AcpRpcError(
              JSONRPC_INVALID_PARAMS,
              "session/set_config_option requires sessionId, configId, and string value",
            );
          }
          const result = await this.handler.setConfigOption(
            params as unknown as AcpSetConfigOptionParams,
            this.ctx,
          );
          this.sendResult(id, result);
          return;
        }
        default:
          throw new AcpRpcError(JSONRPC_METHOD_NOT_FOUND, `Method not found: ${method}`);
      }
    } catch (err) {
      if (err instanceof AcpRpcError) {
        this.sendError(id, err.code, err.message, err.data);
      } else {
        this.sendError(id, JSONRPC_INTERNAL_ERROR, err instanceof Error ? err.message : String(err));
      }
    }
  }
}
