import fs from "node:fs";
import path from "node:path";
import {
  ACP_PROTOCOL_VERSION,
  AcpAdapterHandler,
  AcpCancelParams,
  AcpInitializeParams,
  AcpInitializeResult,
  AcpListSessionsParams,
  AcpListSessionsResult,
  AcpLoadSessionParams,
  AcpLoadSessionResult,
  AcpNewSessionParams,
  AcpNewSessionResult,
  AcpPromptParams,
  AcpPromptResult,
  AcpRpcError,
  AcpServerContext,
  AcpSetConfigOptionParams,
  AcpSetConfigOptionResult,
  AcpSetModeParams,
  AcpSetModeResult,
  isPathInsideWorkspace,
  JSONRPC_INTERNAL_ERROR,
  JSONRPC_INVALID_PARAMS,
  normalizeAgentPath,
  readWorkspaceFileSafely,
  toHostOsPath,
} from "@kiteon/adapter-sdk";
import { resolveZCodeDataDir, resolveZCodeLaunchSpec, ZCodeDiscoveryOptions } from "./discovery.js";
import {
  buildAcpConfigFromSnapshot,
  parseModelConfigValue,
  SessionToolTracker,
  TranslatedSessionConfig,
  translateAcpOutcomeToZCode,
  translateAcpOutcomeToZCodeUserInput,
  translateAcpPromptBlocks,
  translateZCodeHistoryMessages,
  translateZCodePermissionRequest,
  translateZCodeSessionEvent,
  translateZCodeUserInputRequest,
} from "./translator.js";
import { ZCodeAppServerClient, ZCodeModelRef, ZCodeSessionSnapshot } from "./zcode-client.js";
import { translateAcpMcpServersToZCode, type ZCodeMcpServer } from "./mcp-servers.js";

export interface ZCodeAcpAdapterOptions extends ZCodeDiscoveryOptions {
  replyLanguage?: string;
  nativeSearchEnhancementsEnabled?: boolean;
  defaultMode?: string;
  /** Inactivity watchdog timeout (ms) for an active turn. Default: 15 minutes. */
  turnInactivityTimeoutMs?: number;
  /** Grace timeout (ms) after cancel() before resolving a wedged turn as cancelled. Default: 8 seconds. */
  cancelGraceTimeoutMs?: number;
}

interface ActiveTurnState {
  resolve: (result: AcpPromptResult) => void;
  reject: (err: Error) => void;
  cancelled: boolean;
  inactivityTimer: NodeJS.Timeout | null;
  cancelGraceTimer: NodeJS.Timeout | null;
  settled: boolean;
}

interface ManagedZCodeSession {
  sessionId: string;
  cwdNormalized: string;
  cwdHost: string;
  config: TranslatedSessionConfig;
  toolTracker: SessionToolTracker;
  activeTurn: ActiveTurnState | null;
  needsResume: boolean;
  boundClient: ZCodeAppServerClient | null;
  /** ACP-provided MCP servers, re-sent whenever ZCode re-opens the session. */
  mcpServers?: ZCodeMcpServer[];
}

const ADAPTER_VERSION = "1.0.2";
const MAX_SUBAGENT_OUTPUT_BYTES = 512 * 1024;
const DEFAULT_TURN_INACTIVITY_TIMEOUT_MS = 15 * 60_000;
const DEFAULT_CANCEL_GRACE_TIMEOUT_MS = 8_000;

function isSameNormalizedWorkspace(a: string, b: string): boolean {
  const normA = normalizeAgentPath(a);
  const normB = normalizeAgentPath(b);
  if (!normA || !normB) return false;
  return isPathInsideWorkspace(normA, normB) && isPathInsideWorkspace(normB, normA);
}

/**
 * ZCode stores native-subagent answers under its own data dir:
 *   <ZCODE_DATA_DIR>/cli/agents/<parentSessionId>/<agentId>/output.txt
 * Anchors strictly under the resolved ZCode data dir, rejects relative paths
 * and symlink escapes, and reads via an open file descriptor to avoid TOCTOU.
 */
export function readZCodeSubagentOutput(
  hostPath: string,
  options: ZCodeDiscoveryOptions = {},
): string | undefined {
  try {
    if (!hostPath || !path.isAbsolute(hostPath)) return undefined;
    const dataDir = resolveZCodeDataDir(options);
    if (!dataDir) return undefined;

    const agentsRoot = path.join(dataDir, "cli", "agents");
    const realAgentsRoot = fs.realpathSync(agentsRoot);
    const realTarget = fs.realpathSync(hostPath);
    if (!isPathInsideWorkspace(normalizeAgentPath(realAgentsRoot), normalizeAgentPath(realTarget))) {
      return undefined;
    }

    const rel = path.relative(realAgentsRoot, realTarget);
    if (!rel || rel.startsWith("..") || path.isAbsolute(rel)) return undefined;
    const parts = rel.split(path.sep);
    if (parts.length !== 3) return undefined;
    const [parentSessionId, agentId, fileName] = parts;
    if (
      !parentSessionId ||
      !agentId ||
      parentSessionId === "." ||
      parentSessionId === ".." ||
      agentId === "." ||
      agentId === ".."
    ) {
      return undefined;
    }
    if (fileName!.toLowerCase() !== "output.txt") return undefined;

    const noFollowFlag = typeof fs.constants.O_NOFOLLOW === "number" ? fs.constants.O_NOFOLLOW : 0;
    const fd = fs.openSync(realTarget, fs.constants.O_RDONLY | noFollowFlag);
    try {
      const stat = fs.fstatSync(fd);
      if (!stat.isFile() || stat.size <= 0 || stat.size > MAX_SUBAGENT_OUTPUT_BYTES) {
        return undefined;
      }
      return fs.readFileSync(fd, "utf8");
    } finally {
      fs.closeSync(fd);
    }
  } catch {
    return undefined;
  }
}

/**
 * Standard ACP adapter bridging `zcode app-server` (ZCode Protocol v1) over stdio.
 * Standalone and UI-agnostic: works identically inside `Kiteon Daemon` or any
 * third-party ACP client (Zed, JetBrains, Paseo, Harnss, etc.).
 */
export class ZCodeAcpAdapter implements AcpAdapterHandler {
  private readonly options: ZCodeAcpAdapterOptions;
  private client: ZCodeAppServerClient | null = null;
  private ctx: AcpServerContext | null = null;
  private readonly sessions = new Map<string, ManagedZCodeSession>();
  private readonly loadReplayBuffers = new Map<string, Array<{ method: string; params: Record<string, unknown> }>>();
  private shuttingDown = false;

  constructor(options: ZCodeAcpAdapterOptions = {}) {
    this.options = options;
  }

  private clearTurnTimers(turn: ActiveTurnState): void {
    if (turn.inactivityTimer) {
      clearTimeout(turn.inactivityTimer);
      turn.inactivityTimer = null;
    }
    if (turn.cancelGraceTimer) {
      clearTimeout(turn.cancelGraceTimer);
      turn.cancelGraceTimer = null;
    }
  }

  private settleTurn(
    session: ManagedZCodeSession,
    turn: ActiveTurnState,
    outcome: { resolve: AcpPromptResult } | { reject: Error },
  ): void {
    if (turn.settled) return;
    turn.settled = true;
    this.clearTurnTimers(turn);
    if (session.activeTurn === turn) {
      session.activeTurn = null;
    }
    if ("resolve" in outcome) {
      turn.resolve(outcome.resolve);
    } else {
      turn.reject(outcome.reject);
    }
  }

  private pauseTurnWatchdog(turn: ActiveTurnState): void {
    if (turn.inactivityTimer) {
      clearTimeout(turn.inactivityTimer);
      turn.inactivityTimer = null;
    }
  }

  private refreshTurnWatchdog(session: ManagedZCodeSession, turn: ActiveTurnState): void {
    if (turn.settled || turn.cancelled) return;
    this.pauseTurnWatchdog(turn);
    const timeoutMs = this.options.turnInactivityTimeoutMs ?? DEFAULT_TURN_INACTIVITY_TIMEOUT_MS;
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) return;
    turn.inactivityTimer = setTimeout(() => {
      if (turn.settled || session.activeTurn !== turn) return;
      this.ctx?.logStderr(
        `[zcode-acp] Turn inactivity timeout (${timeoutMs}ms) reached for session ${session.sessionId}`,
      );
      if (session.boundClient?.isAlive) {
        void session.boundClient.stopSession(session.sessionId).catch(() => {});
      }
      this.settleTurn(session, turn, {
        reject: new AcpRpcError(
          JSONRPC_INTERNAL_ERROR,
          `zcode turn timed out after ${timeoutMs}ms of inactivity`,
        ),
      });
    }, timeoutMs);
  }

  private ensureClient(cwdHost: string, ctx: AcpServerContext): ZCodeAppServerClient {
    if (this.shuttingDown) {
      throw new AcpRpcError(JSONRPC_INTERNAL_ERROR, "Adapter is shutting down");
    }
    this.ctx = ctx;
    if (this.client && this.client.isAlive) {
      return this.client;
    }

    const launch = resolveZCodeLaunchSpec(this.options);
    const client = new ZCodeAppServerClient({
      launch,
      cwd: cwdHost,
      replyLanguage: this.options.replyLanguage,
      nativeSearchEnhancementsEnabled: this.options.nativeSearchEnhancementsEnabled,
    });

    client.on("stderr", (chunk: string) => {
      ctx.logStderr(`[zcode] ${chunk}`);
    });

    client.on("notification", (msg: { method: string; params?: Record<string, unknown> }) => {
      this.handleZCodeNotification(msg.method, msg.params ?? {});
    });

    client.on("exit", (info: { code: number | null; signal: string | null; error?: string }) => {
      if (this.client === client) {
        this.client = null;
      }
      const err = new AcpRpcError(
        JSONRPC_INTERNAL_ERROR,
        `zcode app-server exited unexpectedly (code=${String(info.code)}, signal=${String(info.signal)}${info.error ? `, ${info.error}` : ""})`,
      );
      for (const session of this.sessions.values()) {
        // Ignore delayed pipe-close "exit" from an older replaced client so we
        // never clobber sessions or turns already running on the replacement client.
        if (session.boundClient !== client) continue;
        session.boundClient = null;
        session.needsResume = true;
        if (session.activeTurn) {
          const turn = session.activeTurn;
          if (turn.cancelled || this.shuttingDown) {
            this.settleTurn(session, turn, { resolve: { stopReason: "cancelled" } });
          } else {
            this.settleTurn(session, turn, { reject: err });
          }
        }
      }
    });

    client.setPermissionHandler(async (params) => {
      const sessionId =
        typeof params.sessionId === "string" && params.sessionId.length > 0
          ? params.sessionId
          : this.findFirstRunningSessionId();
      const session = sessionId ? this.sessions.get(sessionId) : undefined;
      if (!session || !this.ctx) {
        return { decision: "deny" };
      }
      const turn = session.activeTurn;
      if (turn) {
        this.pauseTurnWatchdog(turn);
      }
      try {
        const acpReq = translateZCodePermissionRequest(
          session.sessionId,
          params,
          session.cwdNormalized,
          (normPath) => readWorkspaceFileSafely(normPath, session.cwdNormalized).content,
        );
        const outcome = await this.ctx.requestPermission(acpReq);
        return translateAcpOutcomeToZCode(outcome, acpReq.options, params);
      } finally {
        if (turn && session.activeTurn === turn) {
          this.refreshTurnWatchdog(session, turn);
        }
      }
    });

    client.setUserInputHandler(async (params) => {
      const sessionId =
        typeof params.sessionId === "string" && params.sessionId.length > 0
          ? params.sessionId
          : this.findFirstRunningSessionId();
      const session = sessionId ? this.sessions.get(sessionId) : undefined;
      if (!session || !this.ctx) {
        return { action: "cancel" };
      }
      const turn = session.activeTurn;
      if (turn) {
        this.pauseTurnWatchdog(turn);
      }
      try {
        const acpReq = translateZCodeUserInputRequest(session.sessionId, params);
        const outcome = await this.ctx.requestPermission(acpReq);
        return translateAcpOutcomeToZCodeUserInput(outcome, params, acpReq.options);
      } finally {
        if (turn && session.activeTurn === turn) {
          this.refreshTurnWatchdog(session, turn);
        }
      }
    });

    client.start();
    this.client = client;
    return client;
  }

  private async ensureSessionReady(
    session: ManagedZCodeSession,
    ctx: AcpServerContext,
  ): Promise<ZCodeAppServerClient> {
    const client = this.ensureClient(session.cwdHost, ctx);
    if (session.needsResume || session.boundClient !== client) {
      const snapshot = await client.resumeSession(session.sessionId, session.mcpServers);
      await client.subscribeSession(session.sessionId, "desktop-continuous");
      session.config = buildAcpConfigFromSnapshot(snapshot, session.config);
      session.needsResume = false;
      session.boundClient = client;
    }
    return client;
  }

  private findFirstRunningSessionId(): string | undefined {
    const running: string[] = [];
    for (const session of this.sessions.values()) {
      if (session.activeTurn) running.push(session.sessionId);
    }
    if (running.length === 1) return running[0];
    if (running.length > 1) return undefined;
    return this.sessions.size === 1 ? this.sessions.keys().next().value : undefined;
  }

  private handleZCodeNotification(method: string, params: Record<string, unknown>): void {
    const ctx = this.ctx;
    if (!ctx) return;

    const rawSid = typeof params.sessionId === "string" && params.sessionId.length > 0 ? params.sessionId : undefined;
    if (rawSid && this.loadReplayBuffers.has(rawSid)) {
      this.loadReplayBuffers.get(rawSid)!.push({ method, params });
      return;
    }

    if (method === "session/event") {
      const sessionId = typeof params.sessionId === "string" ? params.sessionId : "";
      const session = this.sessions.get(sessionId);
      if (!session) return;

      if (session.activeTurn) {
        this.refreshTurnWatchdog(session, session.activeTurn);
      }

      const translated = translateZCodeSessionEvent(
        params,
        session.cwdNormalized,
        session.config.contextWindow,
        session.toolTracker,
        session.activeTurn?.cancelled === true,
        (normPath) => readWorkspaceFileSafely(normPath, session.cwdNormalized).content,
        (hostPath) => readZCodeSubagentOutput(hostPath, this.options),
      );

      for (const update of translated.updates) {
        if (update.sessionUpdate === "current_mode_update") {
          session.config = {
            ...session.config,
            modes: { ...session.config.modes, currentModeId: update.currentModeId },
          };
        }
        ctx.sendSessionUpdate(session.sessionId, update);
      }

      if (translated.turnCompleted && session.activeTurn) {
        const turn = session.activeTurn;
        if (translated.turnCompleted.errorMessage && !turn.cancelled) {
          this.settleTurn(session, turn, {
            reject: new AcpRpcError(JSONRPC_INTERNAL_ERROR, translated.turnCompleted.errorMessage),
          });
        } else {
          this.settleTurn(session, turn, {
            resolve: { stopReason: translated.turnCompleted.stopReason },
          });
        }
      }
      return;
    }

    if (method === "state.updated") {
      const sessionId = typeof params.sessionId === "string" ? params.sessionId : "";
      const session = this.sessions.get(sessionId);
      if (!session) return;
      if (session.activeTurn) {
        this.refreshTurnWatchdog(session, session.activeTurn);
      }

      const patch =
        typeof params.patch === "object" && params.patch !== null && !Array.isArray(params.patch)
          ? (params.patch as Record<string, unknown>)
          : undefined;
      if (!patch) return;

      const syntheticSnapshot: ZCodeSessionSnapshot = {
        settings: {
          ...(typeof patch.mode === "object" && patch.mode !== null
            ? { mode: patch.mode as { current?: string } }
            : {}),
          ...(typeof patch.model === "object" && patch.model !== null
            ? { model: patch.model as NonNullable<ZCodeSessionSnapshot["settings"]>["model"] }
            : {}),
          ...(typeof patch.thoughtLevel === "object" && patch.thoughtLevel !== null
            ? { thoughtLevel: patch.thoughtLevel as NonNullable<ZCodeSessionSnapshot["settings"]>["thoughtLevel"] }
            : {}),
        },
      };

      if (patch.mode || patch.model || patch.thoughtLevel) {
        session.config = buildAcpConfigFromSnapshot(syntheticSnapshot, session.config);
        ctx.sendSessionUpdate(session.sessionId, {
          sessionUpdate: "config_option_update",
          configOptions: session.config.configOptions,
        });
      }
    }
  }

  async initialize(_params: AcpInitializeParams, ctx: AcpServerContext): Promise<AcpInitializeResult> {
    this.ctx = ctx;
    return {
      protocolVersion: ACP_PROTOCOL_VERSION,
      agentInfo: {
        name: "zcode-acp",
        version: ADAPTER_VERSION,
        title: "ZCode ACP Adapter",
      },
      agentCapabilities: {
        loadSession: true,
        promptCapabilities: {
          image: true,
          audio: false,
          embeddedContext: false,
        },
        mcpCapabilities: {
          http: true,
          sse: true,
        },
      },
    };
  }

  async newSession(params: AcpNewSessionParams, ctx: AcpServerContext): Promise<AcpNewSessionResult> {
    const cwdNormalized = normalizeAgentPath(params.cwd);
    const cwdHost = toHostOsPath(cwdNormalized);
    const client = this.ensureClient(cwdHost, ctx);
    const mcpServers =
      params.mcpServers === undefined
        ? undefined
        : translateAcpMcpServersToZCode(params.mcpServers, (msg) => ctx.logStderr(msg));

    let snapshot = await client.createSession(cwdHost, mcpServers);
    const sessionId = snapshot.session?.sessionId;
    if (!sessionId) {
      throw new AcpRpcError(JSONRPC_INTERNAL_ERROR, "zcode session/create did not return session.sessionId");
    }

    const createdConfig = buildAcpConfigFromSnapshot(snapshot);
    let config: TranslatedSessionConfig;
    try {
      config =
        this.options.defaultMode && snapshot.session?.mode !== this.options.defaultMode
          ? buildAcpConfigFromSnapshot(await client.setMode(sessionId, this.options.defaultMode), createdConfig)
          : createdConfig;
      const managed: ManagedZCodeSession = {
        sessionId,
        cwdNormalized,
        cwdHost,
        config,
        toolTracker: { titleById: new Map(), kindById: new Map() },
        activeTurn: null,
        needsResume: false,
        boundClient: client,
        ...(mcpServers !== undefined ? { mcpServers } : {}),
      };
      this.sessions.set(sessionId, managed);
      await client.subscribeSession(sessionId, "desktop-continuous");
    } catch (err) {
      this.sessions.delete(sessionId);
      await client.closeSession(sessionId).catch(() => client.stopSession(sessionId).catch(() => {}));
      throw err;
    }

    if (config.availableCommands.length > 0) {
      ctx.sendSessionUpdate(sessionId, {
        sessionUpdate: "available_commands_update",
        availableCommands: config.availableCommands,
      });
    }
    if (config.contextUsed > 0) {
      ctx.sendSessionUpdate(sessionId, {
        sessionUpdate: "usage_update",
        used: config.contextUsed,
        size: config.contextWindow,
      });
    }

    const modelOpt = config.configOptions.find((o) => o.id === "model");
    return {
      sessionId,
      modes: config.modes,
      ...(modelOpt
        ? {
            models: {
              currentModelId: modelOpt.currentValue,
              availableModels: modelOpt.options.map((o) => ({ modelId: o.value, name: o.name })),
            },
          }
        : {}),
      configOptions: config.configOptions,
    };
  }

  async loadSession(params: AcpLoadSessionParams, ctx: AcpServerContext): Promise<AcpLoadSessionResult> {
    const cwdNormalized = normalizeAgentPath(params.cwd);
    const cwdHost = toHostOsPath(cwdNormalized);
    const client = this.ensureClient(cwdHost, ctx);

    const existing = this.sessions.get(params.sessionId);
    if (existing && !isSameNormalizedWorkspace(existing.cwdNormalized, cwdNormalized)) {
      throw new AcpRpcError(
        JSONRPC_INVALID_PARAMS,
        `session/load cwd "${cwdNormalized}" does not match session workspace "${existing.cwdNormalized}"`,
      );
    }
    // Clients that omit mcpServers on load must keep whatever the session was
    // created with; an explicit array (even empty) replaces it.
    const mcpServers =
      params.mcpServers === undefined
        ? existing?.mcpServers
        : translateAcpMcpServersToZCode(params.mcpServers, (msg) => ctx.logStderr(msg));
    const snapshot = await client.resumeSession(params.sessionId, mcpServers);
    const persistedWorkspaceRaw = snapshot.session?.workspace?.workspacePath;
    if (typeof persistedWorkspaceRaw === "string" && persistedWorkspaceRaw.trim().length > 0) {
      const persistedNorm = normalizeAgentPath(persistedWorkspaceRaw);
      if (!isSameNormalizedWorkspace(persistedNorm, cwdNormalized)) {
        throw new AcpRpcError(
          JSONRPC_INVALID_PARAMS,
          `session/load cwd "${cwdNormalized}" does not match persisted session workspace "${persistedNorm}"`,
        );
      }
    }
    const config = buildAcpConfigFromSnapshot(snapshot);
    const managed: ManagedZCodeSession = {
      sessionId: params.sessionId,
      cwdNormalized,
      cwdHost,
      config,
      toolTracker: { titleById: new Map(), kindById: new Map() },
      activeTurn: null,
      needsResume: false,
      boundClient: client,
      ...(mcpServers !== undefined ? { mcpServers } : {}),
    };

    // Buffer any live notifications arriving during subscribeSession so historical
    // replay always precedes live stream events, and preserve any prior session on error.
    const buffered: Array<{ method: string; params: Record<string, unknown> }> = [];
    this.loadReplayBuffers.set(params.sessionId, buffered);
    try {
      await client.subscribeSession(params.sessionId, "desktop-continuous");
    } catch (err) {
      this.loadReplayBuffers.delete(params.sessionId);
      throw err;
    }

    if (existing?.activeTurn) {
      const prevTurn = existing.activeTurn;
      this.settleTurn(existing, prevTurn, { resolve: { stopReason: "cancelled" } });
    }
    this.sessions.set(params.sessionId, managed);

    if (typeof snapshot.session?.title === "string" && snapshot.session.title.trim().length > 0) {
      ctx.sendSessionUpdate(params.sessionId, {
        sessionUpdate: "session_info_update",
        title: snapshot.session.title.trim(),
      });
    }
    const replayUpdates = translateZCodeHistoryMessages(snapshot.messages, cwdNormalized);
    for (const update of replayUpdates) {
      ctx.sendSessionUpdate(params.sessionId, update);
    }
    if (config.availableCommands.length > 0) {
      ctx.sendSessionUpdate(params.sessionId, {
        sessionUpdate: "available_commands_update",
        availableCommands: config.availableCommands,
      });
    }
    if (config.contextUsed > 0) {
      ctx.sendSessionUpdate(params.sessionId, {
        sessionUpdate: "usage_update",
        used: config.contextUsed,
        size: config.contextWindow,
      });
    }

    this.loadReplayBuffers.delete(params.sessionId);
    for (const pendingNotif of buffered) {
      this.handleZCodeNotification(pendingNotif.method, pendingNotif.params);
    }

    const modelOpt = config.configOptions.find((o) => o.id === "model");
    return {
      modes: config.modes,
      ...(modelOpt
        ? {
            models: {
              currentModelId: modelOpt.currentValue,
              availableModels: modelOpt.options.map((o) => ({ modelId: o.value, name: o.name })),
            },
          }
        : {}),
      configOptions: config.configOptions,
    };
  }

  async listSessions(params: AcpListSessionsParams, ctx: AcpServerContext): Promise<AcpListSessionsResult> {
    const cwdHost = params.cwd ? toHostOsPath(normalizeAgentPath(params.cwd)) : process.cwd();
    const client = this.ensureClient(cwdHost, ctx);
    const listed = await client.listSessions();
    const filterCwd = params.cwd ? normalizeAgentPath(params.cwd).toLowerCase() : undefined;

    const sessions = (listed.sessions ?? [])
      .map((item) => {
        const normalizedCwd = item.workspace?.workspacePath
          ? normalizeAgentPath(item.workspace.workspacePath)
          : "";
        return {
          sessionId: item.sessionId,
          cwd: normalizedCwd,
          ...(item.title ? { title: item.title } : {}),
          ...(typeof item.updatedAt === "number" ? { updatedAt: new Date(item.updatedAt).toISOString() } : {}),
        };
      })
      .filter((item) => !filterCwd || item.cwd.toLowerCase() === filterCwd);

    return { sessions };
  }

  async prompt(params: AcpPromptParams, ctx: AcpServerContext): Promise<AcpPromptResult> {
    const session = this.sessions.get(params.sessionId);
    if (!session) {
      throw new AcpRpcError(JSONRPC_INVALID_PARAMS, `Unknown sessionId: ${params.sessionId}`);
    }
    if (session.activeTurn) {
      throw new AcpRpcError(-32010, `A prompt is already running for session: ${params.sessionId}`);
    }

    const { content, attachments } = translateAcpPromptBlocks(params.prompt);
    if (content.length === 0 && attachments.length === 0) {
      throw new AcpRpcError(JSONRPC_INVALID_PARAMS, "session/prompt requires non-empty text or image content");
    }

    // Reserve activeTurn synchronously BEFORE any await so concurrent prompts
    // on the same session cannot race during ensureSessionReady(), and attach
    // an immediate error absorber so subprocess crashes while awaiting
    // sendPrompt() never cause an UnhandledPromiseRejection.
    let turnState!: ActiveTurnState;
    const turnPromise = new Promise<AcpPromptResult>((resolve, reject) => {
      turnState = {
        resolve,
        reject,
        cancelled: false,
        inactivityTimer: null,
        cancelGraceTimer: null,
        settled: false,
      };
      session.activeTurn = turnState;
    });
    turnPromise.catch(() => {});
    this.refreshTurnWatchdog(session, turnState);

    try {
      const client = await this.ensureSessionReady(session, ctx);
      if (turnState.cancelled) {
        this.settleTurn(session, turnState, { resolve: { stopReason: "cancelled" } });
        return { stopReason: "cancelled" };
      }
      await client.sendPrompt(session.sessionId, content, attachments);
      this.refreshTurnWatchdog(session, turnState);
    } catch (err) {
      if (turnState.cancelled) {
        this.settleTurn(session, turnState, { resolve: { stopReason: "cancelled" } });
        return { stopReason: "cancelled" };
      }
      this.settleTurn(session, turnState, {
        reject: err instanceof Error ? err : new Error(String(err)),
      });
      throw err;
    }

    return turnPromise;
  }

  async cancel(params: AcpCancelParams): Promise<void> {
    const session = this.sessions.get(params.sessionId);
    if (!session) return;
    const turn = session.activeTurn;
    if (turn && !turn.settled) {
      turn.cancelled = true;
      this.pauseTurnWatchdog(turn);
      if (!turn.cancelGraceTimer) {
        const graceMs = this.options.cancelGraceTimeoutMs ?? DEFAULT_CANCEL_GRACE_TIMEOUT_MS;
        if (Number.isFinite(graceMs) && graceMs > 0) {
          turn.cancelGraceTimer = setTimeout(() => {
            if (turn.settled || session.activeTurn !== turn) return;
            this.ctx?.logStderr(
              `[zcode-acp] Cancel grace timeout (${graceMs}ms) reached for session ${session.sessionId}; clearing wedged turn`,
            );
            this.settleTurn(session, turn, { resolve: { stopReason: "cancelled" } });
          }, graceMs);
        }
      }
    }
    const client = session.boundClient;
    if (client && client.isAlive) {
      try {
        await client.stopSession(session.sessionId);
      } catch {
        // Ignore stop errors if the turn already finished
      }
    }
  }

  async setMode(params: AcpSetModeParams, ctx: AcpServerContext): Promise<AcpSetModeResult> {
    const session = this.sessions.get(params.sessionId);
    if (!session) {
      throw new AcpRpcError(JSONRPC_INVALID_PARAMS, `Unknown sessionId: ${params.sessionId}`);
    }
    const client = await this.ensureSessionReady(session, ctx);
    const snapshot = await client.setMode(session.sessionId, params.modeId);
    session.config = buildAcpConfigFromSnapshot(snapshot, session.config);
    ctx.sendSessionUpdate(session.sessionId, {
      sessionUpdate: "current_mode_update",
      currentModeId: session.config.modes.currentModeId,
    });
    ctx.sendSessionUpdate(session.sessionId, {
      sessionUpdate: "config_option_update",
      configOptions: session.config.configOptions,
    });
    return {};
  }

  async setConfigOption(
    params: AcpSetConfigOptionParams,
    ctx: AcpServerContext,
  ): Promise<AcpSetConfigOptionResult> {
    const session = this.sessions.get(params.sessionId);
    if (!session) {
      throw new AcpRpcError(JSONRPC_INVALID_PARAMS, `Unknown sessionId: ${params.sessionId}`);
    }
    const client = await this.ensureSessionReady(session, ctx);

    if (params.configId === "mode") {
      await this.setMode({ sessionId: params.sessionId, modeId: params.value }, ctx);
      return { configOptions: session.config.configOptions };
    }

    if (params.configId === "model") {
      const parsed = parseModelConfigValue(params.value);
      if (!parsed) {
        throw new AcpRpcError(
          JSONRPC_INVALID_PARAMS,
          `Invalid model value "${params.value}" (expected "providerId/modelId")`,
        );
      }
      const targetMeta = session.config.availableModels.find(
        (m) => m.ref.providerId === parsed.providerId && m.ref.modelId === parsed.modelId,
      );
      const targetLevels = targetMeta?.reasoning?.levels ?? [];
      let chosenReasoningLevel: string | undefined;
      if (targetLevels.length > 0) {
        if (
          session.config.currentReasoningLevel &&
          targetLevels.some((l) => l.value === session.config.currentReasoningLevel)
        ) {
          chosenReasoningLevel = session.config.currentReasoningLevel;
        } else if (
          targetMeta?.reasoning?.defaultLevel &&
          targetLevels.some((l) => l.value === targetMeta.reasoning?.defaultLevel)
        ) {
          chosenReasoningLevel = targetMeta.reasoning.defaultLevel;
        } else {
          chosenReasoningLevel = targetLevels[0]!.value;
        }
      }
      const nextModel: ZCodeModelRef = {
        providerId: parsed.providerId,
        modelId: parsed.modelId,
        ...(chosenReasoningLevel ? { options: { reasoningLevel: chosenReasoningLevel } } : {}),
      };
      const snapshot = await client.setModel(session.sessionId, nextModel);
      session.config = buildAcpConfigFromSnapshot(snapshot, session.config);
      ctx.sendSessionUpdate(session.sessionId, {
        sessionUpdate: "config_option_update",
        configOptions: session.config.configOptions,
      });
      return { configOptions: session.config.configOptions };
    }

    if (params.configId === "thought_level") {
      const cur = session.config.currentModel;
      if (!cur) {
        throw new AcpRpcError(JSONRPC_INVALID_PARAMS, "No active model available to update thought_level");
      }
      const nextModel: ZCodeModelRef = {
        providerId: cur.providerId,
        modelId: cur.modelId,
        options: { ...(cur.options ?? {}), reasoningLevel: params.value },
      };
      const snapshot = await client.setModel(session.sessionId, nextModel);
      session.config = buildAcpConfigFromSnapshot(snapshot, session.config);
      ctx.sendSessionUpdate(session.sessionId, {
        sessionUpdate: "config_option_update",
        configOptions: session.config.configOptions,
      });
      return { configOptions: session.config.configOptions };
    }

    throw new AcpRpcError(JSONRPC_INVALID_PARAMS, `Unsupported configId: ${params.configId}`);
  }

  async shutdown(): Promise<void> {
    if (this.shuttingDown) return;
    this.shuttingDown = true;

    for (const session of this.sessions.values()) {
      if (session.activeTurn) {
        const turn = session.activeTurn;
        this.settleTurn(session, turn, { resolve: { stopReason: "cancelled" } });
      }
    }

    const client = this.client;
    this.client = null;
    if (client) {
      await client.close();
    }
  }
}
