import { ChildProcessWithoutNullStreams, spawn } from "node:child_process";
import { EventEmitter } from "node:events";
import { PromptImageAttachment, PROTOCOL_VERSION } from "@kiteon/protocol";

export interface AcpEngineConfig {
  id: string;
  name?: string;
  command: string;
  args: string[];
  env?: Record<string, string>;
}

export interface JsonRpcRequest {
  jsonrpc: "2.0";
  id: number | string;
  method: string;
  params?: Record<string, unknown>;
}

export interface JsonRpcResponse {
  jsonrpc?: "2.0";
  id: number | string;
  result?: unknown;
  error?: { code: number; message: string; data?: unknown };
}

export interface JsonRpcNotification {
  jsonrpc?: "2.0";
  method: string;
  params?: Record<string, unknown>;
}

export interface AcpPermissionOutcome {
  outcome: "selected" | "cancelled";
  optionId?: string;
}

export type PermissionRequestHandler = (
  params: Record<string, unknown>,
) => Promise<AcpPermissionOutcome>;

interface PendingCall {
  resolve: (value: unknown) => void;
  reject: (err: Error) => void;
  timer: NodeJS.Timeout;
}

const DEFAULT_RPC_TIMEOUT_MS = 60_000;
const PROMPT_RPC_TIMEOUT_MS = 10 * 60_000;
const MAX_STDOUT_LINE_BYTES = 16 * 1024 * 1024; // 16 MiB safety cap

export class AcpClient extends EventEmitter {
  private readonly config: AcpEngineConfig;
  private readonly cwd: string;
  private proc: ChildProcessWithoutNullStreams | null = null;
  private nextId = 1;
  private stdoutBuf = "";
  private closed = false;
  private readonly pending = new Map<number, PendingCall>();
  private permissionHandler: PermissionRequestHandler | null = null;

  constructor(config: AcpEngineConfig, cwd: string) {
    super();
    this.config = config;
    this.cwd = cwd;
  }

  setPermissionHandler(handler: PermissionRequestHandler): void {
    this.permissionHandler = handler;
  }

  get isAlive(): boolean {
    return !this.closed && this.proc !== null && this.proc.exitCode === null;
  }

  start(): void {
    if (this.proc || this.closed) return;
    const env = { ...process.env, ...(this.config.env ?? {}) };
    const proc = spawn(this.config.command, this.config.args, {
      cwd: this.cwd,
      env,
      stdio: ["pipe", "pipe", "pipe"],
      shell: false,
      windowsHide: true,
    });
    this.proc = proc;

    // Prevent uncaught EPIPE if child fails to spawn (ENOENT) or exits before stdin write finishes
    proc.stdin.on("error", (err) => {
      this.failAllPending(new Error(`ACP stdin error (${this.config.id}): ${err.message}`));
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
      this.failAllPending(new Error(`ACP process error (${this.config.id}): ${err.message}`));
      this.emit("exit", { code: null, signal: null, error: err.message });
    });

    proc.on("exit", (code, signal) => {
      if (this.proc === proc) {
        this.proc = null;
      }
      this.failAllPending(
        new Error(`ACP process exited (${this.config.id}, code=${String(code)}, signal=${String(signal)})`),
      );
      this.emit("exit", { code, signal });
    });
  }

  private onStdoutChunk(chunk: string): void {
    this.stdoutBuf += chunk;
    if (this.stdoutBuf.length > MAX_STDOUT_LINE_BYTES && !this.stdoutBuf.includes("\n")) {
      this.stdoutBuf = "";
      this.emit("stderr", "ACP stdout line exceeded safety cap and was discarded\n");
      return;
    }

    let start = 0;
    let newlineIdx = this.stdoutBuf.indexOf("\n", start);
    while (newlineIdx !== -1) {
      const line = this.stdoutBuf.slice(start, newlineIdx).trim();
      start = newlineIdx + 1;
      if (line.length > 0 && line.length <= MAX_STDOUT_LINE_BYTES) {
        this.handleLine(line);
      }
      newlineIdx = this.stdoutBuf.indexOf("\n", start);
    }
    if (start > 0) {
      this.stdoutBuf = this.stdoutBuf.slice(start);
    }
  }

  private handleLine(line: string): void {
    let msg: Record<string, unknown>;
    try {
      const parsed: unknown = JSON.parse(line);
      if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
        return;
      }
      msg = parsed as Record<string, unknown>;
    } catch {
      return;
    }

    const hasId = "id" in msg && msg.id !== undefined && msg.id !== null;
    const hasMethod = typeof msg.method === "string";

    if (hasId && !hasMethod) {
      const id = Number(msg.id);
      const pending = this.pending.get(id);
      if (!pending) return;
      this.pending.delete(id);
      clearTimeout(pending.timer);
      if (msg.error && typeof msg.error === "object") {
        const errObj = msg.error as { code?: number; message?: string };
        pending.reject(new Error(`ACP error ${String(errObj.code ?? "")}: ${errObj.message ?? "Unknown error"}`));
      } else {
        pending.resolve(msg.result);
      }
      return;
    }

    if (hasId && hasMethod) {
      void this.handleServerRequest(msg as unknown as JsonRpcRequest);
      return;
    }

    if (hasMethod) {
      this.emit("notification", msg as unknown as JsonRpcNotification);
    }
  }

  private async handleServerRequest(req: JsonRpcRequest): Promise<void> {
    if (req.method === "session/request_permission") {
      if (!this.permissionHandler) {
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          result: { outcome: { outcome: "cancelled" } },
        });
        return;
      }
      try {
        const outcome = await this.permissionHandler(req.params ?? {});
        if (this.closed || !this.proc) return;
        const wireOutcome =
          outcome.outcome === "selected" && outcome.optionId
            ? { outcome: "selected", optionId: outcome.optionId }
            : { outcome: "cancelled" };
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          result: { outcome: wireOutcome },
        });
      } catch {
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          result: { outcome: { outcome: "cancelled" } },
        });
      }
      return;
    }

    this.trySendRaw({
      jsonrpc: "2.0",
      id: req.id,
      error: {
        code: -32601,
        message: `Kiteon daemon does not implement client method: ${req.method}`,
      },
    });
  }

  private trySendRaw(obj: unknown): boolean {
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

  private sendRaw(obj: unknown): void {
    if (!this.trySendRaw(obj)) {
      throw new Error("ACP subprocess stdin is not writable");
    }
  }

  call<T = Record<string, unknown>>(
    method: string,
    params?: Record<string, unknown>,
    timeoutMs = DEFAULT_RPC_TIMEOUT_MS,
  ): Promise<T> {
    if (!this.proc || this.closed) {
      return Promise.reject(new Error("ACP subprocess not started"));
    }
    const id = this.nextId;
    this.nextId += 1;

    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`ACP RPC timeout (${method}, ${timeoutMs}ms)`));
      }, timeoutMs);

      this.pending.set(id, {
        resolve: resolve as (v: unknown) => void,
        reject,
        timer,
      });

      try {
        this.sendRaw({
          jsonrpc: "2.0",
          id,
          method,
          ...(params !== undefined ? { params } : {}),
        });
      } catch (err) {
        this.pending.delete(id);
        clearTimeout(timer);
        reject(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }

  notify(method: string, params?: Record<string, unknown>): boolean {
    return this.trySendRaw({
      jsonrpc: "2.0",
      method,
      ...(params !== undefined ? { params } : {}),
    });
  }

  async initialize(): Promise<Record<string, unknown>> {
    this.start();
    return this.call("initialize", {
      protocolVersion: PROTOCOL_VERSION,
      clientCapabilities: {
        fs: { readTextFile: false, writeTextFile: false },
        terminal: false,
      },
      clientInfo: { name: "kiteon-daemon", version: "0.1.0" },
    });
  }

  async newSession(cwd: string): Promise<Record<string, unknown>> {
    return this.call("session/new", { cwd, mcpServers: [] });
  }

  async loadSession(sessionId: string, cwd: string): Promise<Record<string, unknown>> {
    return this.call("session/load", { sessionId, cwd, mcpServers: [] });
  }

  async prompt(
    sessionId: string,
    text: string,
    attachments?: PromptImageAttachment[],
  ): Promise<Record<string, unknown>> {
    const blocks: Record<string, unknown>[] = [];
    if (text.length > 0) {
      blocks.push({ type: "text", text });
    }
    if (attachments && attachments.length > 0) {
      for (const att of attachments) {
        blocks.push({
          type: "image",
          mimeType: att.mimeType,
          data: att.data,
        });
      }
    }
    return this.call(
      "session/prompt",
      {
        sessionId,
        prompt: blocks,
      },
      PROMPT_RPC_TIMEOUT_MS,
    );
  }

  cancel(sessionId: string): boolean {
    return this.notify("session/cancel", { sessionId });
  }

  async setMode(sessionId: string, modeId: string): Promise<Record<string, unknown>> {
    return this.call("session/set_mode", { sessionId, modeId });
  }

  async setConfigOption(
    sessionId: string,
    configId: string,
    value: string,
  ): Promise<Record<string, unknown>> {
    return this.call("session/set_config_option", { sessionId, configId, value });
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    const proc = this.proc;
    this.failAllPending(new Error("ACP client closing"));
    if (!proc || proc.exitCode !== null) {
      this.proc = null;
      return;
    }

    await new Promise<void>((resolve) => {
      let settled = false;
      const done = () => {
        if (settled) return;
        settled = true;
        clearTimeout(killTimer);
        if (this.proc === proc) this.proc = null;
        resolve();
      };

      proc.once("exit", done);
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
      }, 3000);
    });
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
