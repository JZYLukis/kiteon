import { EventEmitter } from "node:events";
import { LineJsonRpcSubprocess } from "@kiteon/adapter-sdk";
import { ZCodeLaunchSpec } from "./discovery.js";
import type { ZCodeMcpServer } from "./mcp-servers.js";

export interface ZCodeWorkspace {
  workspacePath: string;
  workspaceKey: string;
}

export interface ZCodeModelRef {
  providerId: string;
  modelId: string;
  options?: {
    reasoningLevel?: string;
    [key: string]: unknown;
  };
}

export interface ZCodeAvailableModel {
  ref: { providerId: string; modelId: string };
  label?: string;
  providerLabel?: string;
  contextWindow?: number;
  maxOutputTokens?: number;
  reasoning?: {
    levels?: Array<{ value: string; label?: string }>;
    defaultLevel?: string;
  };
  properties?: {
    inputFormat?: {
      supportsText?: boolean;
      supportsImage?: boolean;
      supportsVideo?: boolean;
      supportsAudio?: boolean;
      supportsPdf?: boolean;
    };
  };
}

export interface ZCodeSlashCommand {
  name: string;
  description?: string;
  inputHint?: string;
  source?: string;
}

export interface ZCodeSessionSnapshot {
  messages?: Array<Record<string, unknown>>;
  projection?: {
    contextUsed?: number;
    contextWindow?: number;
    mode?: string;
    status?: string;
    pendingPermissions?: Array<Record<string, unknown>>;
  };
  session?: {
    sessionId: string;
    mode?: string;
    model?: ZCodeModelRef;
    status?: string;
    title?: string;
    createdAt?: number;
    updatedAt?: number;
    workspace?: ZCodeWorkspace;
  };
  settings?: {
    mode?: { current?: string };
    model?: {
      available?: ZCodeAvailableModel[];
      current?: ZCodeModelRef;
      lastUsed?: ZCodeModelRef;
    };
    thoughtLevel?: {
      available?: Array<{ value: string; label?: string }>;
      current?: string;
      enabled?: boolean;
    };
  };
  slashCommands?: ZCodeSlashCommand[];
}

export interface ZCodeSessionListResult {
  sessions?: Array<{
    sessionId: string;
    title?: string;
    status?: string;
    mode?: string;
    createdAt?: number;
    updatedAt?: number;
    workspace?: ZCodeWorkspace;
  }>;
}

export interface ZCodeClientOptions {
  launch: ZCodeLaunchSpec;
  cwd: string;
  replyLanguage?: string;
  nativeSearchEnhancementsEnabled?: boolean;
}

export type ZCodePermissionHandler = (
  params: Record<string, unknown>,
) => Promise<Record<string, unknown>> | Record<string, unknown>;

const IGNORED_NOTIFICATION_PREFIXES = ["v4/telemetry/", "process/mcpTelemetry"];

/**
 * Typed stdio client for `zcode app-server` (ZCode Protocol v1).
 * Strictly omits `"jsonrpc": "2.0"`, answers mandatory reverse preferences/auth
 * requests, and suppresses internal telemetry notifications.
 */
export class ZCodeAppServerClient extends EventEmitter {
  private readonly sub: LineJsonRpcSubprocess;
  private readonly replyLanguage: string;
  private readonly nativeSearchEnhancementsEnabled: boolean;
  private permissionHandler: ZCodePermissionHandler | null = null;
  private userInputHandler: ZCodePermissionHandler | null = null;

  constructor(options: ZCodeClientOptions) {
    super();
    this.replyLanguage = options.replyLanguage ?? "auto";
    this.nativeSearchEnhancementsEnabled = options.nativeSearchEnhancementsEnabled ?? false;

    this.sub = new LineJsonRpcSubprocess({
      command: options.launch.command,
      args: options.launch.args,
      cwd: options.cwd,
      env: options.launch.env,
      includeJsonRpcVersion: false,
      defaultTimeoutMs: 60_000,
    });

    this.sub.setRequestHandler((method, params) => this.handleReverseRequest(method, params));
    this.sub.on("notification", (msg: { method: string; params?: Record<string, unknown> }) => {
      if (IGNORED_NOTIFICATION_PREFIXES.some((prefix) => msg.method.startsWith(prefix))) {
        return;
      }
      this.emit("notification", msg);
    });
    this.sub.on("stderr", (chunk: string) => this.emit("stderr", chunk));
    this.sub.on("exit", (info: { code: number | null; signal: string | null; error?: string }) => {
      this.emit("exit", info);
    });
  }

  get isAlive(): boolean {
    return this.sub.isAlive;
  }

  setPermissionHandler(handler: ZCodePermissionHandler): void {
    this.permissionHandler = handler;
  }

  setUserInputHandler(handler: ZCodePermissionHandler): void {
    this.userInputHandler = handler;
  }

  start(): void {
    this.sub.start();
  }

  private async handleReverseRequest(
    method: string,
    params: Record<string, unknown> | undefined,
  ): Promise<unknown> {
    switch (method) {
      case "session/requestRuntimePreferences":
        return { nativeSearchEnhancementsEnabled: this.nativeSearchEnhancementsEnabled };
      case "session/readReplyLanguage":
        return { replyLanguage: this.replyLanguage };
      case "interaction/requestOfficialMcpAuthHeaders":
        return { headers: {} };
      case "interaction/requestPermission":
        if (this.permissionHandler) {
          return this.permissionHandler(params ?? {});
        }
        return { decision: "deny" };
      case "interaction/requestUserInput":
        if (this.userInputHandler) {
          return this.userInputHandler(params ?? {});
        }
        return { action: "cancel" };
      default:
        return {};
    }
  }

  createSession(workspacePath: string, mcpServers?: ZCodeMcpServer[]): Promise<ZCodeSessionSnapshot> {
    return this.sub.call<ZCodeSessionSnapshot>("session/create", {
      workspace: { workspacePath, workspaceKey: workspacePath },
      ...(mcpServers !== undefined ? { mcpServers } : {}),
    });
  }

  resumeSession(sessionId: string, mcpServers?: ZCodeMcpServer[]): Promise<ZCodeSessionSnapshot> {
    return this.sub.call<ZCodeSessionSnapshot>("session/resume", {
      sessionId,
      ...(mcpServers !== undefined ? { mcpServers } : {}),
    });
  }

  listSessions(): Promise<ZCodeSessionListResult> {
    return this.sub.call<ZCodeSessionListResult>("session/list", {});
  }

  subscribeSession(
    sessionId: string,
    deliveryKind: "desktop-continuous" | "web-remote-replayable" = "desktop-continuous",
  ): Promise<Record<string, unknown>> {
    return this.sub.call<Record<string, unknown>>("session/subscribe", {
      sessionId,
      deliveryKind,
    });
  }

  sendPrompt(
    sessionId: string,
    content: string,
    attachments?: Array<Record<string, unknown>>,
  ): Promise<Record<string, unknown>> {
    return this.sub.call<Record<string, unknown>>("session/send", {
      sessionId,
      content,
      ...(attachments && attachments.length > 0 ? { attachments } : {}),
    });
  }

  stopSession(sessionId: string): Promise<Record<string, unknown>> {
    return this.sub.call<Record<string, unknown>>("session/stop", { sessionId });
  }

  closeSession(sessionId: string): Promise<Record<string, unknown>> {
    return this.sub.call<Record<string, unknown>>("session/close", { sessionId });
  }

  setMode(sessionId: string, mode: string): Promise<ZCodeSessionSnapshot> {
    return this.sub.call<ZCodeSessionSnapshot>("session/setMode", { sessionId, mode });
  }

  setModel(sessionId: string, model: ZCodeModelRef): Promise<ZCodeSessionSnapshot> {
    return this.sub.call<ZCodeSessionSnapshot>("session/setModel", { sessionId, model });
  }

  close(): Promise<void> {
    return this.sub.close();
  }
}
