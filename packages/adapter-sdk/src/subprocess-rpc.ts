import { ChildProcessWithoutNullStreams, spawn } from "node:child_process";
import { EventEmitter } from "node:events";
import { AcpRpcError, JsonRpcId, JsonRpcNotificationMessage, JsonRpcRequestMessage } from "./types.js";
import { resolveSpawnTarget } from "./win-spawn.js";

export interface LineJsonRpcSubprocessOptions {
  command: string;
  args: string[];
  cwd: string;
  env?: Record<string, string | undefined>;
  /**
   * Whether outbound frames include `"jsonrpc": "2.0"`.
   * Set `false` for strict non-jsonrpc NDJSON protocols (such as ZCode Protocol v1).
   * @default true
   */
  includeJsonRpcVersion?: boolean;
  defaultTimeoutMs?: number;
  maxLineBytes?: number;
  shutdownGraceMs?: number;
}

export type SubprocessRequestHandler = (
  method: string,
  params: Record<string, unknown> | undefined,
  id: JsonRpcId,
) => Promise<unknown> | unknown;

interface PendingRpc {
  method: string;
  resolve: (value: unknown) => void;
  reject: (err: Error) => void;
  timer: NodeJS.Timeout;
}

const DEFAULT_TIMEOUT_MS = 60_000;
const DEFAULT_MAX_LINE_BYTES = 16 * 1024 * 1024; // 16 MiB
const DEFAULT_SHUTDOWN_GRACE_MS = 3_000;

/**
 * Supervises a child stdio process communicating via newline-delimited JSON-RPC.
 * Supports both standard JSON-RPC 2.0 and non-`jsonrpc` dialects, absorbs `EPIPE`
 * and `ENOENT` cleanly on Windows, handles reverse RPC requests, and ensures clean
 * process tree teardown.
 */
export class LineJsonRpcSubprocess extends EventEmitter {
  private readonly opts: LineJsonRpcSubprocessOptions;
  private readonly includeJsonRpcVersion: boolean;
  private readonly defaultTimeoutMs: number;
  private readonly maxLineBytes: number;
  private readonly shutdownGraceMs: number;
  private proc: ChildProcessWithoutNullStreams | null = null;
  private stdoutBuf = "";
  private discardingOversizedLine = false;
  private nextId = 1;
  private closed = false;
  private exitEmitted = false;
  private closePromise: Promise<void> | null = null;
  private readonly pending = new Map<JsonRpcId, PendingRpc>();
  private requestHandler: SubprocessRequestHandler | null = null;

  constructor(opts: LineJsonRpcSubprocessOptions) {
    super();
    this.opts = opts;
    this.includeJsonRpcVersion = opts.includeJsonRpcVersion ?? true;
    this.defaultTimeoutMs = opts.defaultTimeoutMs ?? DEFAULT_TIMEOUT_MS;
    this.maxLineBytes = opts.maxLineBytes ?? DEFAULT_MAX_LINE_BYTES;
    this.shutdownGraceMs = opts.shutdownGraceMs ?? DEFAULT_SHUTDOWN_GRACE_MS;
  }

  get isAlive(): boolean {
    return !this.closed && this.proc !== null && this.proc.exitCode === null;
  }

  setRequestHandler(handler: SubprocessRequestHandler): void {
    this.requestHandler = handler;
  }

  start(): void {
    if (this.proc || this.closed) return;

    const mergedEnv: NodeJS.ProcessEnv = { ...process.env };
    if (this.opts.env) {
      for (const [k, v] of Object.entries(this.opts.env)) {
        if (v === undefined) {
          delete mergedEnv[k];
        } else {
          mergedEnv[k] = v;
        }
      }
    }

    let proc: ChildProcessWithoutNullStreams;
    try {
      const target = resolveSpawnTarget(this.opts.command, this.opts.args, { env: mergedEnv });
      proc = spawn(target.command, target.args, {
        cwd: this.opts.cwd,
        env: mergedEnv,
        stdio: ["pipe", "pipe", "pipe"],
        shell: false,
        windowsHide: true,
        ...(target.windowsVerbatimArguments ? { windowsVerbatimArguments: true } : {}),
        detached: process.platform !== "win32",
      });
    } catch (caught) {
      const err = caught instanceof Error ? caught : new Error(String(caught));
      this.failAllPending(new Error(`Subprocess error (${this.opts.command}): ${err.message}`));
      this.emitExitOnce({ code: null, signal: null, error: err.message });
      return;
    }
    this.proc = proc;

    proc.stdin.on("error", (err) => {
      this.failAllPending(new Error(`Subprocess stdin error: ${err.message}`));
    });

    proc.stdout.setEncoding("utf8");
    proc.stdout.on("data", (chunk: string) => this.onStdoutChunk(chunk));

    proc.stderr.setEncoding("utf8");
    proc.stderr.on("data", (chunk: string) => {
      this.emit("stderr", chunk);
    });

    proc.on("error", (err) => {
      if (this.proc === proc) {
        this.proc = null;
      }
      this.failAllPending(new Error(`Subprocess error (${this.opts.command}): ${err.message}`));
      this.emitExitOnce({ code: null, signal: null, error: err.message });
    });

    // Use "close" so stdout drains completely before failing pending RPCs or emitting exit
    proc.on("close", (code, signal) => {
      if (this.proc === proc) {
        this.proc = null;
      }
      this.failAllPending(
        new Error(`Subprocess exited (${this.opts.command}, code=${String(code)}, signal=${String(signal)})`),
      );
      this.emitExitOnce({ code, signal });
    });
  }

  private emitExitOnce(info: { code: number | null; signal: string | null; error?: string }): void {
    if (this.exitEmitted) return;
    this.exitEmitted = true;
    this.emit("exit", info);
  }

  private onStdoutChunk(chunk: string): void {
    let data = chunk;
    if (this.discardingOversizedLine) {
      const nl = data.indexOf("\n");
      if (nl === -1) return;
      this.discardingOversizedLine = false;
      data = data.slice(nl + 1);
      if (data.length === 0) return;
    }

    this.stdoutBuf += data;
    let start = 0;
    let newlineIdx = this.stdoutBuf.indexOf("\n", start);
    while (newlineIdx !== -1) {
      const line = this.stdoutBuf.slice(start, newlineIdx).trim();
      start = newlineIdx + 1;
      if (line.length > this.maxLineBytes) {
        this.emit("stderr", "[adapter-sdk] Subprocess stdout line exceeded safety cap and was discarded\n");
      } else if (line.length > 0) {
        this.handleLine(line);
      }
      newlineIdx = this.stdoutBuf.indexOf("\n", start);
    }

    const remainder = start > 0 ? this.stdoutBuf.slice(start) : this.stdoutBuf;
    if (remainder.length > this.maxLineBytes) {
      this.stdoutBuf = "";
      this.discardingOversizedLine = true;
      this.emit("stderr", "[adapter-sdk] Subprocess stdout line exceeded safety cap and was discarded\n");
    } else {
      this.stdoutBuf = remainder;
    }
  }

  private handleLine(line: string): void {
    let parsed: unknown;
    try {
      parsed = JSON.parse(line);
    } catch {
      return;
    }
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      return;
    }
    const msg = parsed as Record<string, unknown>;
    const hasId = "id" in msg && (typeof msg.id === "number" || typeof msg.id === "string");
    const hasMethod = typeof msg.method === "string";

    if (hasId && !hasMethod) {
      const id = msg.id as JsonRpcId;
      const entry = this.pending.get(id);
      if (!entry) return;
      this.pending.delete(id);
      clearTimeout(entry.timer);
      if (msg.error && typeof msg.error === "object") {
        const errObj = msg.error as { code?: number; message?: string; data?: unknown };
        entry.reject(
          new AcpRpcError(
            typeof errObj.code === "number" ? errObj.code : -32603,
            `${entry.method}: ${errObj.message ?? "Unknown RPC error"}`,
            errObj.data,
          ),
        );
      } else {
        entry.resolve(msg.result);
      }
      return;
    }

    if (hasId && hasMethod) {
      void this.dispatchReverseRequest(msg as unknown as JsonRpcRequestMessage);
      return;
    }

    if (hasMethod) {
      this.emit("notification", msg as unknown as JsonRpcNotificationMessage);
    }
  }

  private async dispatchReverseRequest(req: JsonRpcRequestMessage): Promise<void> {
    if (!this.requestHandler) {
      this.sendError(req.id, -32601, `No reverse request handler registered for ${req.method}`);
      return;
    }
    try {
      const result = await this.requestHandler(req.method, req.params, req.id);
      if (this.closed || !this.proc) return;
      this.sendResponse(req.id, result);
    } catch (err) {
      if (this.closed || !this.proc) return;
      if (err instanceof AcpRpcError) {
        this.sendError(req.id, err.code, err.message, err.data);
      } else {
        this.sendError(req.id, -32603, err instanceof Error ? err.message : String(err));
      }
    }
  }

  private formatFrame(fields: Record<string, unknown>): Record<string, unknown> {
    if (this.includeJsonRpcVersion) {
      return { jsonrpc: "2.0", ...fields };
    }
    return fields;
  }

  private tryWrite(obj: Record<string, unknown>): boolean {
    if (!this.proc || this.closed || !this.proc.stdin.writable || this.proc.stdin.destroyed) {
      return false;
    }
    try {
      this.proc.stdin.write(`${JSON.stringify(obj)}\n`, "utf8");
      return true;
    } catch {
      return false;
    }
  }

  sendResponse(id: JsonRpcId, result: unknown): boolean {
    return this.tryWrite(this.formatFrame({ id, result: result ?? {} }));
  }

  sendError(id: JsonRpcId, code: number, message: string, data?: unknown): boolean {
    return this.tryWrite(
      this.formatFrame({
        id,
        error: data !== undefined ? { code, message, data } : { code, message },
      }),
    );
  }

  call<T = Record<string, unknown>>(
    method: string,
    params?: Record<string, unknown>,
    timeoutMs = this.defaultTimeoutMs,
  ): Promise<T> {
    if (!this.proc || this.closed) {
      return Promise.reject(new Error("Subprocess not started or already closed"));
    }
    const id = this.nextId;
    this.nextId += 1;

    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`Subprocess RPC timeout (${method}, ${timeoutMs}ms)`));
      }, timeoutMs);

      this.pending.set(id, {
        method,
        resolve: resolve as (v: unknown) => void,
        reject,
        timer,
      });

      const ok = this.tryWrite(
        this.formatFrame({
          id,
          method,
          ...(params !== undefined ? { params } : {}),
        }),
      );
      if (!ok) {
        this.pending.delete(id);
        clearTimeout(timer);
        reject(new Error(`Failed to write RPC request (${method}): stdin not writable`));
      }
    });
  }

  notify(method: string, params?: Record<string, unknown>): boolean {
    return this.tryWrite(
      this.formatFrame({
        method,
        ...(params !== undefined ? { params } : {}),
      }),
    );
  }

  close(): Promise<void> {
    if (this.closePromise) return this.closePromise;
    this.closed = true;
    this.stdoutBuf = "";
    this.discardingOversizedLine = false;
    const proc = this.proc;
    this.failAllPending(new Error("Subprocess closing"));
    if (!proc || proc.exitCode !== null) {
      this.proc = null;
      this.closePromise = Promise.resolve();
      return this.closePromise;
    }

    this.closePromise = new Promise<void>((resolve) => {
      let settled = false;
      const done = () => {
        if (settled) return;
        settled = true;
        clearTimeout(killTimer);
        if (this.proc === proc) this.proc = null;
        resolve();
      };

      proc.once("close", done);
      proc.once("error", done);

      try {
        proc.stdin.end();
      } catch {
        // ignore
      }

      const killTimer = setTimeout(() => {
        if (proc.exitCode === null) {
          this.forceKill(proc);
        }
        setTimeout(done, 500);
      }, this.shutdownGraceMs);
    });
    return this.closePromise;
  }

  private forceKill(proc: ChildProcessWithoutNullStreams): void {
    if (process.platform === "win32" && proc.pid) {
      const killer = spawn("taskkill", ["/PID", String(proc.pid), "/T", "/F"], {
        stdio: "ignore",
        windowsHide: true,
      });
      killer.on("error", () => {
        try {
          proc.kill();
        } catch {
          // ignore
        }
      });
    } else {
      if (proc.pid) {
        try {
          process.kill(-proc.pid, "SIGKILL");
          return;
        } catch {
          // Fallback to direct child kill if process group already exited
        }
      }
      try {
        proc.kill("SIGKILL");
      } catch {
        // ignore
      }
    }
  }

  private failAllPending(err: Error): void {
    for (const [id, entry] of this.pending.entries()) {
      clearTimeout(entry.timer);
      this.pending.delete(id);
      entry.reject(err);
    }
  }
}
