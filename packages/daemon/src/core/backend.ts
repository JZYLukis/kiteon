import {
  DaemonMessage,
  EngineDescriptor,
  EngineSegment,
  PromptImageAttachment,
  SessionConfigSnapshot,
  ThreadSummary,
  UsageReportSnapshot,
} from "@kiteon/protocol";
import { KiteonDaemonIdentityHost } from "./identity-host.js";

export interface ClientSubscriber {
  clientId: string;
  send(msg: DaemonMessage): void;
}

export interface EngineListResult {
  engines: EngineDescriptor[];
  defaultEngineId: string;
}

export type ThreadSyncBatchMessage = Extract<DaemonMessage, { type: "sync_batch" }>;

export interface SwitchEngineResult {
  thread: ThreadSummary;
  segment: EngineSegment;
  config: SessionConfigSnapshot;
}

/**
 * Pluggable backend contract consumed by `KiteonSessionRouter`, `KiteonWsServer`,
 * and `RelayUplinkClient`.
 *
 * Implementations can either orchestrate local stdio ACP servers directly
 * (`DaemonCore`, `--backend acp`) or bridge to an external local agent host
 * (e.g. `@kiteon/bridge-paseo`, `--backend paseo`) while sharing the exact same
 * `kiteon-e2ee-v1` transport, Ed25519 host identity, pairing store, and blind relay.
 */
export interface KiteonSessionBackend extends KiteonDaemonIdentityHost {
  registerConnection(sub: ClientSubscriber): void;
  unregisterConnection(sub: ClientSubscriber): void;

  listEngines(): Promise<EngineListResult> | EngineListResult;
  probeEngineModels(options?: {
    engineId?: string;
    force?: boolean;
    cwd?: string;
  }): Promise<EngineListResult>;

  listThreads(): Promise<ThreadSummary[]> | ThreadSummary[];
  createThread(
    cwdInput: string,
    engineId?: string,
    title?: string,
    modelId?: string,
  ): Promise<ThreadSummary>;
  renameThread(threadId: string, titleInput: string): Promise<ThreadSummary>;
  deleteThread(threadId: string): Promise<{ deleted: true; threadId: string }>;

  switchEngine(
    threadId: string,
    targetEngineId: string,
    options?: { modelId?: string; includeHandoffContext?: boolean; handoffNote?: string },
  ): Promise<SwitchEngineResult>;

  subscribeThread(
    threadId: string,
    afterSeq: number,
    sub: ClientSubscriber,
  ): Promise<ThreadSyncBatchMessage> | ThreadSyncBatchMessage;
  unsubscribeThread(threadId: string, sub: ClientSubscriber): Promise<void> | void;

  sendPrompt(
    threadId: string,
    text: string,
    clientMessageId?: string,
    attachments?: PromptImageAttachment[],
  ): Promise<{ accepted: true }>;
  cancelTurn(threadId: string): Promise<{ cancelled: boolean }> | { cancelled: boolean };
  replyPermission(
    threadId: string,
    requestId: string,
    outcome: "selected" | "cancelled",
    optionId: string | undefined,
    resolvedByClientId: string,
  ): Promise<{ resolved: true }> | { resolved: true };

  setMode(threadId: string, modeId: string): Promise<SessionConfigSnapshot>;
  setConfigOption(threadId: string, configId: string, value: string): Promise<SessionConfigSnapshot>;

  getUsage?(options?: { forceRefresh?: boolean }): Promise<UsageReportSnapshot> | UsageReportSnapshot;

  shutdown(): Promise<void>;
}

export function createDaemonError(code: string, message: string): Error & { code: string } {
  const err = new Error(message) as Error & { code: string };
  err.code = code;
  return err;
}
