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
  JSONRPC_INTERNAL_ERROR,
  JSONRPC_INVALID_PARAMS,
  normalizeAgentPath,
  readWorkspaceFileSafely,
  toHostOsPath,
} from "@kiteon/adapter-sdk";
import { resolveZCodeLaunchSpec, ZCodeDiscoveryOptions } from "./discovery.js";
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

export interface ZCodeAcpAdapterOptions extends ZCodeDiscoveryOptions {
  replyLanguage?: string;
  nativeSearchEnhancementsEnabled?: boolean;
  defaultMode?: string;
}

interface ActiveTurnState {
  resolve: (result: AcpPromptResult) => void;
  reject: (err: Error) => void;
  cancelled: boolean;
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
}

const ADAPTER_VERSION = "0.1.0";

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
          session.activeTurn = null;
          if (turn.cancelled || this.shuttingDown) {
            turn.resolve({ stopReason: "cancelled" });
          } else {
            turn.reject(err);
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
        return { decision: "deny", behavior: "deny", approved: false };
      }
      const acpReq = translateZCodePermissionRequest(
        session.sessionId,
        params,
        session.cwdNormalized,
        (normPath) => readWorkspaceFileSafely(normPath, session.cwdNormalized).content,
      );
      const outcome = await this.ctx.requestPermission(acpReq);
      return translateAcpOutcomeToZCode(outcome, acpReq.options);
    });

    client.setUserInputHandler(async (params) => {
      const sessionId =
        typeof params.sessionId === "string" && params.sessionId.length > 0
          ? params.sessionId
          : this.findFirstRunningSessionId();
      const session = sessionId ? this.sessions.get(sessionId) : undefined;
      if (!session || !this.ctx) {
        return { decision: "deny", behavior: "deny", approved: false, cancelled: true };
      }
      const acpReq = translateZCodeUserInputRequest(session.sessionId, params);
      const outcome = await this.ctx.requestPermission(acpReq);
      return translateAcpOutcomeToZCodeUserInput(outcome, params, acpReq.options);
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
      const snapshot = await client.resumeSession(session.sessionId);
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

      const translated = translateZCodeSessionEvent(
        params,
        session.cwdNormalized,
        session.config.contextWindow,
        session.toolTracker,
        session.activeTurn?.cancelled === true,
        (normPath) => readWorkspaceFileSafely(normPath, session.cwdNormalized).content,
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
        session.activeTurn = null;
        if (translated.turnCompleted.errorMessage && !turn.cancelled) {
          turn.reject(new AcpRpcError(JSONRPC_INTERNAL_ERROR, translated.turnCompleted.errorMessage));
        } else {
          turn.resolve({ stopReason: translated.turnCompleted.stopReason });
        }
      }
      return;
    }

    if (method === "state.updated") {
      const sessionId = typeof params.sessionId === "string" ? params.sessionId : "";
      const session = this.sessions.get(sessionId);
      if (!session) return;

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
      },
    };
  }

  async newSession(params: AcpNewSessionParams, ctx: AcpServerContext): Promise<AcpNewSessionResult> {
    const cwdNormalized = normalizeAgentPath(params.cwd);
    const cwdHost = toHostOsPath(cwdNormalized);
    const client = this.ensureClient(cwdHost, ctx);

    let snapshot = await client.createSession(cwdHost);
    const sessionId = snapshot.session?.sessionId;
    if (!sessionId) {
      throw new AcpRpcError(JSONRPC_INTERNAL_ERROR, "zcode session/create did not return session.sessionId");
    }

    const createdConfig = buildAcpConfigFromSnapshot(snapshot);
    const config =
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
    };
    this.sessions.set(sessionId, managed);

    try {
      await client.subscribeSession(sessionId, "desktop-continuous");
    } catch (err) {
      this.sessions.delete(sessionId);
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
    const snapshot = await client.resumeSession(params.sessionId);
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
      existing.activeTurn = null;
      prevTurn.resolve({ stopReason: "cancelled" });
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
      turnState = { resolve, reject, cancelled: false };
      session.activeTurn = turnState;
    });
    turnPromise.catch(() => {});

    try {
      const client = await this.ensureSessionReady(session, ctx);
      if (turnState.cancelled) {
        if (session.activeTurn === turnState) {
          session.activeTurn = null;
        }
        return { stopReason: "cancelled" };
      }
      await client.sendPrompt(session.sessionId, content, attachments);
    } catch (err) {
      if (session.activeTurn === turnState) {
        session.activeTurn = null;
      }
      if (turnState.cancelled) {
        return { stopReason: "cancelled" };
      }
      throw err;
    }

    return turnPromise;
  }

  async cancel(params: AcpCancelParams): Promise<void> {
    const session = this.sessions.get(params.sessionId);
    if (!session) return;
    if (session.activeTurn) {
      session.activeTurn.cancelled = true;
    }
    if (this.client && this.client.isAlive) {
      try {
        await this.client.stopSession(session.sessionId);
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
        session.activeTurn = null;
        turn.resolve({ stopReason: "cancelled" });
      }
    }

    const client = this.client;
    this.client = null;
    if (client) {
      await client.close();
    }
  }
}
