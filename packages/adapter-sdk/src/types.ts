export const ACP_PROTOCOL_VERSION = 1 as const;

export const JSONRPC_PARSE_ERROR = -32700;
export const JSONRPC_INVALID_REQUEST = -32600;
export const JSONRPC_METHOD_NOT_FOUND = -32601;
export const JSONRPC_INVALID_PARAMS = -32602;
export const JSONRPC_INTERNAL_ERROR = -32603;

export type JsonRpcId = number | string;

export interface JsonRpcErrorObject {
  code: number;
  message: string;
  data?: unknown;
}

export interface JsonRpcRequestMessage {
  jsonrpc?: "2.0";
  id: JsonRpcId;
  method: string;
  params?: Record<string, unknown>;
}

export interface JsonRpcNotificationMessage {
  jsonrpc?: "2.0";
  method: string;
  params?: Record<string, unknown>;
}

export interface JsonRpcResponseMessage {
  jsonrpc?: "2.0";
  id: JsonRpcId | null;
  result?: unknown;
  error?: JsonRpcErrorObject;
}

export class AcpRpcError extends Error {
  readonly code: number;
  readonly data?: unknown;

  constructor(code: number, message: string, data?: unknown) {
    super(message);
    this.name = "AcpRpcError";
    this.code = code;
    this.data = data;
  }
}

// ---------------------------------------------------------------------------
// Standard ACP Payloads (Protocol v1)
// ---------------------------------------------------------------------------

export interface AcpInitializeParams {
  protocolVersion?: number;
  clientCapabilities?: Record<string, unknown>;
  clientInfo?: { name?: string; version?: string };
}

export interface AcpInitializeResult {
  protocolVersion: number;
  agentInfo: {
    name: string;
    version: string;
    title?: string;
  };
  agentCapabilities: {
    loadSession?: boolean;
    promptCapabilities?: {
      image?: boolean;
      audio?: boolean;
      embeddedContext?: boolean;
    };
    mcpCapabilities?: {
      http?: boolean;
      sse?: boolean;
    };
    sessionCapabilities?: Record<string, unknown>;
  };
  authMethods?: Array<{
    id: string;
    name: string;
    description?: string;
  }>;
}

export interface AcpModeInfo {
  id: string;
  name: string;
  description?: string;
}

export interface AcpConfigOptionValue {
  value: string;
  name: string;
  description?: string;
}

export interface AcpConfigOption {
  id: string;
  name: string;
  description?: string;
  category?: "model" | "thought_level" | "mode" | string;
  type: "select";
  currentValue: string;
  options: AcpConfigOptionValue[];
}

export interface AcpAvailableCommand {
  name: string;
  description: string;
  input?: { hint?: string };
}

export interface AcpNewSessionParams {
  cwd: string;
  mcpServers?: unknown[];
}

export interface AcpModelInfo {
  modelId: string;
  name: string;
  description?: string;
}

export interface AcpNewSessionResult {
  sessionId: string;
  modes?: {
    currentModeId: string;
    availableModes: AcpModeInfo[];
  };
  models?: {
    currentModelId: string;
    availableModels: AcpModelInfo[];
  };
  configOptions?: AcpConfigOption[];
}

export interface AcpLoadSessionParams {
  sessionId: string;
  cwd: string;
  mcpServers?: unknown[];
}

export interface AcpLoadSessionResult {
  modes?: {
    currentModeId: string;
    availableModes: AcpModeInfo[];
  };
  models?: {
    currentModelId: string;
    availableModels: AcpModelInfo[];
  };
  configOptions?: AcpConfigOption[];
}

export interface AcpListSessionsParams {
  cwd?: string;
  cursor?: string;
}

export interface AcpSessionInfo {
  sessionId: string;
  cwd: string;
  title?: string;
  updatedAt?: string;
}

export interface AcpListSessionsResult {
  sessions: AcpSessionInfo[];
  nextCursor?: string | null;
}

export interface AcpTextContentBlock {
  type: "text";
  text: string;
}

export interface AcpImageContentBlock {
  type: "image";
  mimeType: string;
  data: string;
  uri?: string;
}

export interface AcpResourceLinkBlock {
  type: "resource_link";
  uri: string;
  name?: string;
  mimeType?: string;
}

export type AcpContentBlock =
  | AcpTextContentBlock
  | AcpImageContentBlock
  | AcpResourceLinkBlock
  | { type: string; [key: string]: unknown };

export interface AcpPromptParams {
  sessionId: string;
  prompt: AcpContentBlock[];
}

export type AcpStopReason = "end_turn" | "max_tokens" | "max_turn_requests" | "refusal" | "cancelled";

export interface AcpPromptResult {
  stopReason: AcpStopReason;
}

export interface AcpCancelParams {
  sessionId: string;
}

export interface AcpSetModeParams {
  sessionId: string;
  modeId: string;
}

export interface AcpSetModeResult {
  [key: string]: unknown;
}

export interface AcpSetConfigOptionParams {
  sessionId: string;
  configId: string;
  value: string;
}

export interface AcpSetConfigOptionResult {
  configOptions?: AcpConfigOption[];
}

export interface AcpDiffContent {
  type: "diff";
  path: string;
  oldText?: string;
  newText: string;
}

export interface AcpToolCallContent {
  type: "content";
  content: AcpContentBlock;
}

export interface AcpTerminalContent {
  type: "terminal";
  terminalId: string;
}

export type AcpToolContentItem = AcpDiffContent | AcpToolCallContent | AcpTerminalContent;

export interface AcpPlanEntry {
  content: string;
  priority?: "high" | "medium" | "low";
  status?: "pending" | "in_progress" | "completed";
}

export interface AcpPlanSessionUpdate {
  sessionUpdate: "plan";
  entries: AcpPlanEntry[];
}

export type AcpSessionUpdate =
  | {
      sessionUpdate: "agent_thought_chunk" | "agent_message_chunk" | "user_message_chunk";
      content: AcpContentBlock;
    }
  | {
      sessionUpdate: "tool_call" | "tool_call_update";
      toolCallId: string;
      title?: string;
      kind?: string;
      status?: "pending" | "in_progress" | "completed" | "failed";
      locations?: Array<{ path: string; line?: number }>;
      content?: AcpToolContentItem[];
      rawInput?: Record<string, unknown>;
      rawOutput?: unknown;
      /** Standard ACP extension metadata bag (ignored by clients that do not recognize keys). */
      _meta?: Record<string, unknown>;
    }
  | {
      sessionUpdate: "available_commands_update";
      availableCommands: AcpAvailableCommand[];
    }
  | {
      sessionUpdate: "usage_update";
      used: number;
      size: number;
    }
  | {
      sessionUpdate: "session_info_update";
      title?: string;
      updatedAt?: string;
    }
  | {
      sessionUpdate: "current_mode_update";
      currentModeId: string;
    }
  | {
      sessionUpdate: "config_option_update";
      configOptions: AcpConfigOption[];
    }
  | AcpPlanSessionUpdate;

export interface AcpPermissionOption {
  optionId: string;
  name: string;
  kind: "allow_once" | "allow_always" | "reject_once" | "reject_always" | string;
}

export interface AcpPermissionRequestParams {
  sessionId: string;
  toolCall: {
    toolCallId: string;
    title?: string;
    kind?: string;
    status?: string;
    locations?: Array<{ path: string; line?: number }>;
    content?: AcpToolContentItem[];
    rawInput?: Record<string, unknown>;
    _meta?: Record<string, unknown>;
  };
  options: AcpPermissionOption[];
}

export type AcpPermissionOutcome =
  | {
      outcome: "selected";
      optionId: string;
      answers?: Record<string, string | string[]>;
      updatedInput?: Record<string, unknown>;
      message?: string;
    }
  | { outcome: "cancelled"; message?: string };

export interface AcpServerContext {
  sendSessionUpdate(sessionId: string, update: AcpSessionUpdate): boolean;
  requestPermission(
    params: AcpPermissionRequestParams,
    timeoutMs?: number,
  ): Promise<AcpPermissionOutcome>;
  logStderr(message: string): void;
}

export interface AcpAdapterHandler {
  initialize(params: AcpInitializeParams, ctx: AcpServerContext): Promise<AcpInitializeResult>;
  newSession(params: AcpNewSessionParams, ctx: AcpServerContext): Promise<AcpNewSessionResult>;
  loadSession?(params: AcpLoadSessionParams, ctx: AcpServerContext): Promise<AcpLoadSessionResult>;
  listSessions?(params: AcpListSessionsParams, ctx: AcpServerContext): Promise<AcpListSessionsResult>;
  prompt(params: AcpPromptParams, ctx: AcpServerContext): Promise<AcpPromptResult>;
  cancel(params: AcpCancelParams, ctx: AcpServerContext): Promise<void> | void;
  setMode?(params: AcpSetModeParams, ctx: AcpServerContext): Promise<AcpSetModeResult>;
  setConfigOption?(
    params: AcpSetConfigOptionParams,
    ctx: AcpServerContext,
  ): Promise<AcpSetConfigOptionResult>;
  shutdown?(): Promise<void> | void;
}
