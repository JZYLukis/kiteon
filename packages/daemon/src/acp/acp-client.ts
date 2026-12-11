import { ChildProcessWithoutNullStreams, spawn } from "node:child_process";
import { EventEmitter } from "node:events";
import { EngineRuntimeCapabilities, PromptImageAttachment, PROTOCOL_VERSION } from "@kiteon/protocol";
import { resolveSpawnTarget } from "../runtime/win-spawn.js";
import { buildSanitizedChildEnv } from "../runtime/child-env.js";
import { SandboxFsError } from "./fs-sandbox.js";

export interface AcpEngineConfig {
  id: string;
  name?: string;
  command: string;
  args: string[];
  env?: Record<string, string>;
  stripEnvKeys?: string[];
  promptTimeoutMs?: number;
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
  answers?: Record<string, string | string[]>;
  updatedInput?: Record<string, unknown>;
  message?: string;
}

export type PermissionRequestHandler = (
  params: Record<string, unknown>,
) => Promise<AcpPermissionOutcome>;

export type FsReadTextFileHandler = (
  params: Record<string, unknown>,
) => Promise<{ content: string }>;

export type FsWriteTextFileHandler = (
  params: Record<string, unknown>,
) => Promise<null>;

const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;

/**
 * Extracts dynamically advertised engine runtime capabilities (`promptCapabilities.image`,
 * `loadSession`, `authMethods`) from an ACP `initialize` response.
 */
export function extractInitializeCapabilities(
  initRes: Record<string, unknown>,
): EngineRuntimeCapabilities {
  const rawAgentCaps =
    (initRes.agentCapabilities && typeof initRes.agentCapabilities === "object"
      ? initRes.agentCapabilities
      : initRes.agent_capabilities && typeof initRes.agent_capabilities === "object"
        ? initRes.agent_capabilities
        : undefined) as Record<string, unknown> | undefined;

  const rawPromptCaps =
    rawAgentCaps &&
    ((rawAgentCaps.promptCapabilities && typeof rawAgentCaps.promptCapabilities === "object"
      ? rawAgentCaps.promptCapabilities
      : rawAgentCaps.prompt_capabilities && typeof rawAgentCaps.prompt_capabilities === "object"
        ? rawAgentCaps.prompt_capabilities
        : undefined) as Record<string, unknown> | undefined);

  const supportsImages =
    typeof rawPromptCaps?.image === "boolean" ? rawPromptCaps.image : undefined;
  const rawLoad = rawAgentCaps?.loadSession ?? rawAgentCaps?.load_session;
  const supportsLoadSession = typeof rawLoad === "boolean" ? rawLoad : undefined;

  const rawAuth = Array.isArray(initRes.authMethods)
    ? initRes.authMethods
    : Array.isArray(initRes.auth_methods)
      ? initRes.auth_methods
      : undefined;
  let authMethods: string[] | undefined;
  if (rawAuth) {
    const seen = new Set<string>();
    const parsed: string[] = [];
    for (const item of rawAuth) {
      let label = "";
      if (typeof item === "string") {
        label = item.trim();
      } else if (item && typeof item === "object") {
        const rec = item as Record<string, unknown>;
        const name = typeof rec.name === "string" ? rec.name.trim() : "";
        const id = typeof rec.id === "string" ? rec.id.trim() : "";
        label = name || id;
      }
      if (!label || label.length > 128 || CONTROL_CHARS_RE.test(label) || seen.has(label)) {
        continue;
      }
      seen.add(label);
      parsed.push(label);
      if (parsed.length >= 16) break;
    }
    if (parsed.length > 0) {
      authMethods = parsed;
    }
  }

  return {
    ...(supportsImages !== undefined ? { supportsImages } : {}),
    ...(supportsLoadSession !== undefined ? { supportsLoadSession } : {}),
    ...(authMethods ? { authMethods } : {}),
    probedAt: Date.now(),
  };
}

interface PendingCall {
  method: string;
  timeoutMs: number;
  activityRefreshed: boolean;
  resolve: (value: unknown) => void;
  reject: (err: Error) => void;
  timer: NodeJS.Timeout | null;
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
  private discardingOversizedLine = false;
  private closed = false;
  private closePromise: Promise<void> | null = null;
  private exitEmitted = false;
  private startError: Error | null = null;
  private activeReverseRequests = 0;
  private readonly pending = new Map<number, PendingCall>();
  private permissionHandler: PermissionRequestHandler | null = null;
  private fsReadHandler: FsReadTextFileHandler | null = null;
  private fsWriteHandler: FsWriteTextFileHandler | null = null;
  private lastInitCapabilities: EngineRuntimeCapabilities | null = null;

  constructor(config: AcpEngineConfig, cwd: string) {
    super();
    this.config = config;
    this.cwd = cwd;
  }

  setPermissionHandler(handler: PermissionRequestHandler): void {
    this.permissionHandler = handler;
  }

  setFsHandlers(handlers: {
    readTextFile?: FsReadTextFileHandler | null;
    writeTextFile?: FsWriteTextFileHandler | null;
  }): void {
    if ("readTextFile" in handlers) {
      this.fsReadHandler = handlers.readTextFile ?? null;
    }
    if ("writeTextFile" in handlers) {
      this.fsWriteHandler = handlers.writeTextFile ?? null;
    }
  }

  get initCapabilities(): EngineRuntimeCapabilities | null {
    return this.lastInitCapabilities;
  }

  get isAlive(): boolean {
    return !this.closed && this.proc !== null && this.proc.exitCode === null;
  }

  start(): void {
    if (this.proc || this.closed) return;
    this.startError = null;
    const env = buildSanitizedChildEnv(process.env, this.config.env, this.config.stripEnvKeys);
    let proc: ChildProcessWithoutNullStreams;
    try {
      const target = resolveSpawnTarget(this.config.command, this.config.args, { env });
      proc = spawn(target.command, target.args, {
        cwd: this.cwd,
        env,
        stdio: ["pipe", "pipe", "pipe"],
        shell: false,
        windowsHide: true,
        ...(target.windowsVerbatimArguments ? { windowsVerbatimArguments: true } : {}),
        detached: process.platform !== "win32",
      });
    } catch (err) {
      const spawnErr = err instanceof Error ? err : new Error(String(err));
      this.startError = new Error(`Failed to spawn ACP engine (${this.config.id}): ${spawnErr.message}`);
      this.failAllPending(this.startError);
      this.emitExitOnce({ code: null, signal: null, error: spawnErr.message });
      return;
    }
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
      this.emitExitOnce({ code: null, signal: null, error: err.message });
    });

    // Listen to "close" instead of "exit" so stdout flushes all trailing JSON-RPC frames
    // before pending RPCs fail or consumers observe process teardown.
    proc.on("close", (code, signal) => {
      if (this.proc === proc) {
        this.proc = null;
      }
      this.failAllPending(
        new Error(`ACP process exited (${this.config.id}, code=${String(code)}, signal=${String(signal)})`),
      );
      this.emitExitOnce({ code, signal });
    });
  }

  private emitExitOnce(info: { code: number | null; signal: NodeJS.Signals | null; error?: string }): void {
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
      if (line.length > MAX_STDOUT_LINE_BYTES) {
        this.emit("stderr", "ACP stdout line exceeded safety cap and was discarded\n");
      } else if (line.length > 0) {
        this.handleLine(line);
      }
      newlineIdx = this.stdoutBuf.indexOf("\n", start);
    }

    const remainder = start > 0 ? this.stdoutBuf.slice(start) : this.stdoutBuf;
    if (remainder.length > MAX_STDOUT_LINE_BYTES) {
      this.stdoutBuf = "";
      this.discardingOversizedLine = true;
      this.emit("stderr", "ACP stdout line exceeded safety cap and was discarded\n");
    } else {
      this.stdoutBuf = remainder;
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
      if (typeof msg.id !== "number" || !Number.isInteger(msg.id)) return;
      const pending = this.pending.get(msg.id);
      if (!pending) return;
      this.pending.delete(msg.id);
      if (pending.timer) {
        clearTimeout(pending.timer);
        pending.timer = null;
      }
      if (msg.error && typeof msg.error === "object") {
        const errObj = msg.error as { code?: number; message?: string };
        pending.reject(new Error(`ACP error ${String(errObj.code ?? "")}: ${errObj.message ?? "Unknown error"}`));
      } else {
        pending.resolve(msg.result);
      }
      return;
    }

    if (hasId && hasMethod) {
      this.touchActivityTimers();
      void this.handleServerRequest(msg as unknown as JsonRpcRequest);
      return;
    }

    if (hasMethod) {
      this.touchActivityTimers();
      this.emit("notification", msg as unknown as JsonRpcNotification);
    }
  }

  private armPendingTimer(id: number, entry: PendingCall): void {
    if (entry.timer) {
      clearTimeout(entry.timer);
      entry.timer = null;
    }
    if (entry.activityRefreshed && this.activeReverseRequests > 0) {
      return;
    }
    entry.timer = setTimeout(() => {
      this.pending.delete(id);
      entry.timer = null;
      entry.reject(new Error(`ACP RPC timeout (${entry.method}, ${entry.timeoutMs}ms)`));
    }, entry.timeoutMs);
  }

  private touchActivityTimers(): void {
    for (const [id, entry] of this.pending.entries()) {
      if (!entry.activityRefreshed) continue;
      this.armPendingTimer(id, entry);
    }
  }

  private async handleServerRequest(req: JsonRpcRequest): Promise<void> {
    this.activeReverseRequests += 1;
    // Pause inactivity timers on active prompts while waiting on human permission or fs I/O
    for (const entry of this.pending.values()) {
      if (entry.activityRefreshed && entry.timer) {
        clearTimeout(entry.timer);
        entry.timer = null;
      }
    }
    try {
      await this.dispatchServerRequest(req);
    } finally {
      this.activeReverseRequests = Math.max(0, this.activeReverseRequests - 1);
      if (this.activeReverseRequests === 0 && !this.closed) {
        this.touchActivityTimers();
      }
    }
  }

  private async dispatchServerRequest(req: JsonRpcRequest): Promise<void> {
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
        const hasStructuredAnswer = Boolean(outcome.answers || outcome.updatedInput);
        const wireOutcome =
          outcome.outcome === "selected" && (outcome.optionId || hasStructuredAnswer)
            ? {
                outcome: "selected",
                optionId: outcome.optionId || "submitted",
                ...(outcome.answers ? { answers: outcome.answers } : {}),
                ...(outcome.updatedInput ? { updatedInput: outcome.updatedInput } : {}),
                ...(outcome.message ? { message: outcome.message } : {}),
              }
            : {
                outcome: "cancelled",
                ...(outcome.message ? { message: outcome.message } : {}),
              };
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          result: { outcome: wireOutcome },
        });
      } catch (err) {
        if (this.closed || !this.proc) return;
        if (err instanceof SandboxFsError) {
          this.trySendRaw({
            jsonrpc: "2.0",
            id: req.id,
            error: { code: err.code, message: err.message },
          });
          return;
        }
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          result: { outcome: { outcome: "cancelled" } },
        });
      }
      return;
    }

    if (req.method === "fs/read_text_file") {
      if (!this.fsReadHandler) {
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          error: {
            code: -32601,
            message: "Client fs/read_text_file capability is not enabled for this session",
          },
        });
        return;
      }
      try {
        const result = await this.fsReadHandler(req.params ?? {});
        if (this.closed || !this.proc) return;
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          result,
        });
      } catch (err) {
        if (this.closed || !this.proc) return;
        const code = err instanceof SandboxFsError ? err.code : -32000;
        const message = err instanceof Error ? err.message : "Failed to read text file";
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          error: { code, message },
        });
      }
      return;
    }

    if (req.method === "fs/write_text_file") {
      if (!this.fsWriteHandler) {
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          error: {
            code: -32601,
            message: "Client fs/write_text_file capability is not enabled for this session",
          },
        });
        return;
      }
      try {
        const result = await this.fsWriteHandler(req.params ?? {});
        if (this.closed || !this.proc) return;
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          result,
        });
      } catch (err) {
        if (this.closed || !this.proc) return;
        const code = err instanceof SandboxFsError ? err.code : -32000;
        const message = err instanceof Error ? err.message : "Failed to write text file";
        this.trySendRaw({
          jsonrpc: "2.0",
          id: req.id,
          error: { code, message },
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
    options?: { activityRefreshed?: boolean },
  ): Promise<T> {
    if (!this.proc || this.closed) {
      return Promise.reject(this.startError ?? new Error("ACP subprocess not started"));
    }
    const id = this.nextId;
    this.nextId += 1;
    const activityRefreshed = options?.activityRefreshed === true;

    return new Promise<T>((resolve, reject) => {
      const entry: PendingCall = {
        method,
        timeoutMs,
        activityRefreshed,
        resolve: resolve as (v: unknown) => void,
        reject,
        timer: null,
      };
      this.pending.set(id, entry);
      this.armPendingTimer(id, entry);

      try {
        this.sendRaw({
          jsonrpc: "2.0",
          id,
          method,
          ...(params !== undefined ? { params } : {}),
        });
      } catch (err) {
        this.pending.delete(id);
        if (entry.timer) {
          clearTimeout(entry.timer);
          entry.timer = null;
        }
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
    const res = await this.call<Record<string, unknown>>("initialize", {
      protocolVersion: PROTOCOL_VERSION,
      clientCapabilities: {
        fs: {
          readTextFile: Boolean(this.fsReadHandler),
          writeTextFile: Boolean(this.fsWriteHandler),
        },
        terminal: false,
      },
      clientInfo: { name: "kiteon-daemon", version: "1.0.2" },
    });
    if (res && typeof res === "object" && "protocolVersion" in res && res.protocolVersion !== undefined) {
      const pv = res.protocolVersion;
      if (typeof pv !== "number" || !Number.isInteger(pv) || pv !== PROTOCOL_VERSION) {
        await this.close().catch(() => undefined);
        throw new Error(
          `Unsupported ACP protocolVersion: ${String(pv)} (expected ${PROTOCOL_VERSION})`,
        );
      }
    }
    this.lastInitCapabilities = extractInitializeCapabilities(res ?? {});
    return res;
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
      this.config.promptTimeoutMs ?? PROMPT_RPC_TIMEOUT_MS,
      { activityRefreshed: true },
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

  close(): Promise<void> {
    if (this.closePromise) return this.closePromise;
    this.closed = true;
    const proc = this.proc;
    this.failAllPending(new Error("ACP client closing"));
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
      }, 3000);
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
      // Kill the entire detached process group on POSIX so grandchild agent workers are never stranded.
      if (proc.pid) {
        try {
          process.kill(-proc.pid, "SIGKILL");
          return;
        } catch {
          // Fallback to direct child signal if process group already exited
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
      if (entry.timer) {
        clearTimeout(entry.timer);
        entry.timer = null;
      }
      this.pending.delete(id);
      entry.reject(err);
    }
  }
}
