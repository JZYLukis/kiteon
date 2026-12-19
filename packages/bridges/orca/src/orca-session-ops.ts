import crypto from "node:crypto";
import { asString, createBridgeError } from "@kiteon/bridge-sdk";
import {
  ClientSubscriber,
  CreateWorkspaceOptions,
  SendPromptOptions,
} from "@kiteon/daemon";
import {
  PromptImageAttachment,
  ThreadSummary,
  WorkspaceDescriptor,
} from "@kiteon/protocol";
import { uploadPromptImagesToOrca } from "./orca-attachments.js";
import { OrcaCatalogCache } from "./orca-catalog.js";
import {
  broadcastThreadDeleted,
  broadcastThreadUpdated,
  broadcastWorkspacesUpdated,
  resolveOrcaWorktreeRepoSelector,
} from "./orca-events.js";
import {
  buildCreateWorktreeEnvelope,
  buildSendEnvelope,
  normalizeOrcaSendText,
  OrcaOperationTracker,
} from "./orca-mutation.js";
import { mapSendPromptDeliveryToOrca } from "./orca-queue.js";
import { assertOrcaMutationAccepted, mapOrcaBridgeError } from "./orca-rpc-helpers.js";
import { OrcaTransport, OrcaTransportError } from "./orca-transport.js";

function normalizeWorktreeId(rawId: string): string {
  return rawId.startsWith("id:") ? rawId.slice(3) : rawId;
}

export interface OrcaCrudDeps {
  catalog: OrcaCatalogCache;
  clients: ReadonlySet<ClientSubscriber>;
  getTransport: () => OrcaTransport | null;
  getDefaultEngineId: () => string;
  includeBotHome: boolean;
  callRpc: <T = unknown>(method: string, params: Record<string, unknown>, timeoutMs: number) => Promise<T>;
  requireWriteTransport: () => OrcaTransport;
}

export async function executeOrcaCreateWorkspace(
  deps: OrcaCrudDeps,
  options: CreateWorkspaceOptions,
): Promise<WorkspaceDescriptor> {
  if (options.kind === "directory") {
    throw createBridgeError(
      "UNSUPPORTED_IN_BRIDGE",
      "Creating folder workspaces is not supported by the Orca bridge yet",
    );
  }
  const repo = resolveOrcaWorktreeRepoSelector(deps.catalog, options.projectId, options.path);
  const res = await deps.callRpc<Record<string, unknown>>(
    "worktree.create",
    {
      repo,
      ...(options.title ? { name: options.title } : {}),
      ...(options.branchName ? { branchNameOverride: options.branchName } : {}),
    },
    12_000,
  );
  const transport = deps.getTransport();
  if (transport) await deps.catalog.refreshLightweight(transport).catch(() => undefined);
  broadcastWorkspacesUpdated(deps.clients, deps.catalog.listProjectsAndWorkspaces(deps.includeBotHome));
  const id = asString(res?.id) ?? asString(res?.worktreeId) ?? crypto.randomUUID();
  return {
    workspaceId: id,
    title: options.title || asString(res?.displayName) || id,
    cwd: asString(res?.path) ?? options.path ?? "",
    kind: "worktree",
    ...(options.branchName ? { branch: options.branchName } : {}),
  };
}

export async function executeOrcaRenameWorkspace(
  deps: OrcaCrudDeps,
  workspaceId: string,
  titleInput: string,
): Promise<WorkspaceDescriptor> {
  const normId = normalizeWorktreeId(workspaceId);
  const existing = deps.catalog.worktrees.get(normId);
  if (normId.startsWith("folder:") || existing?.workspaceKind === "folder-workspace" || deps.catalog.folders.has(normId)) {
    throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Renaming folder workspaces is not supported via mobile RPC");
  }
  if (existing?.botHome) {
    throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Renaming bot home workspace is not permitted");
  }
  const title = titleInput.trim();
  await deps.callRpc("worktree.set", { worktree: `id:${normId}`, displayName: title }, 6_000);
  if (existing) existing.displayName = title;
  broadcastWorkspacesUpdated(deps.clients, deps.catalog.listProjectsAndWorkspaces(deps.includeBotHome));
  return { workspaceId: normId, title, cwd: existing?.path ?? "", kind: "worktree" };
}

export async function executeOrcaArchiveWorkspace(
  deps: OrcaCrudDeps,
  workspaceId: string,
): Promise<{ archived: true; workspaceId: string }> {
  const normId = normalizeWorktreeId(workspaceId);
  const wt = deps.catalog.worktrees.get(normId);
  if (normId.startsWith("folder:") || wt?.workspaceKind === "folder-workspace" || deps.catalog.folders.has(normId)) {
    throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Archiving folder workspaces is not supported");
  }
  if (wt?.botHome) {
    throw createBridgeError("UNSUPPORTED_IN_BRIDGE", "Archiving bot home workspace is not permitted");
  }
  await deps.callRpc("worktree.set", { worktree: `id:${normId}`, isArchived: true }, 6_000);
  if (wt) wt.isArchived = true;
  broadcastWorkspacesUpdated(deps.clients, deps.catalog.listProjectsAndWorkspaces(deps.includeBotHome));
  return { archived: true, workspaceId: normId };
}

export async function executeOrcaCreateThread(
  deps: OrcaCrudDeps,
  cwdInput: string,
  engineId?: string,
  title?: string,
  modelId?: string,
  workspaceId?: string,
): Promise<ThreadSummary> {
  const sessionId = `sess_${crypto.randomUUID().replace(/-/g, "")}`;
  const agent = engineId || deps.getDefaultEngineId();
  const isFolder = workspaceId?.startsWith("folder:") ?? false;
  const folder = isFolder ? deps.catalog.folders.get(workspaceId!.slice(7)) : undefined;
  const worktreeRef = isFolder
    ? (folder?.folderPath || cwdInput)
    : workspaceId
      ? `id:${normalizeWorktreeId(workspaceId)}`
      : cwdInput;
  const fields = { worktree: worktreeRef, agent, ...(modelId ? { options: { model: modelId } } : {}) };
  const envelope = buildCreateWorktreeEnvelope(sessionId, fields);
  const createRes = await deps.callRpc("agentSession.create", { ...fields, envelope }, 12_000);
  assertOrcaMutationAccepted("agentSession.create", createRes);
  if (title?.trim()) {
    await deps.callRpc("agentSession.rename", { sessionId, name: title.trim() }, 5_000).catch(() => undefined);
  }
  const transport = deps.getTransport();
  if (transport) await deps.catalog.refreshLightweight(transport).catch(() => undefined);
  const now = Date.now();
  const summary: ThreadSummary = {
    threadId: sessionId,
    title: title?.trim() || sessionId,
    cwd: folder?.folderPath ?? cwdInput,
    activeSegmentId: "seg_1",
    activeEngineId: agent,
    status: "idle",
    latestSeq: 0,
    createdAt: now,
    updatedAt: now,
    ...(workspaceId ? { workspaceId } : {}),
  };
  broadcastThreadUpdated(deps.clients, summary);
  return summary;
}

export async function executeOrcaRenameThread(
  deps: OrcaCrudDeps,
  threadId: string,
  titleInput: string,
): Promise<ThreadSummary> {
  const nextTitle = titleInput.trim();
  await deps.callRpc("agentSession.rename", { sessionId: threadId, name: nextTitle }, 6_000);
  const st = deps.catalog.statusBySessionId.get(threadId);
  if (st) {
    st.title = nextTitle;
    st.conversationName = nextTitle;
  }
  const summary = deps.catalog.listVisibleThreads(deps.includeBotHome).find((x) => x.threadId === threadId) ?? {
    threadId,
    title: nextTitle,
    cwd: "",
    activeSegmentId: "seg_1",
    activeEngineId: deps.getDefaultEngineId() || "codex",
    status: "idle",
    latestSeq: 0,
    createdAt: Date.now(),
    updatedAt: Date.now(),
  };
  broadcastThreadUpdated(deps.clients, summary);
  return summary;
}

export async function executeOrcaDeleteThread(
  deps: OrcaCrudDeps,
  threadId: string,
  onCleanupThread: (threadId: string) => Promise<void>,
): Promise<{ deleted: true; threadId: string }> {
  const transport = deps.requireWriteTransport();
  try {
    await transport.call("agentSession.close", { sessionId: threadId }, { timeoutMs: 6_000 });
  } catch (err) {
    if (err instanceof OrcaTransportError && err.code === "method_not_found") {
      const ref = deps.catalog.tabRefBySessionId.get(threadId);
      if (!ref) throw err;
      await deps.callRpc("session.tabs.close", { worktree: ref.worktree, tabId: ref.tabId, reason: "user" }, 6_000);
    } else {
      throw mapOrcaBridgeError(err);
    }
  }
  deps.catalog.removeSessionLocally(threadId);
  await onCleanupThread(threadId);
  broadcastThreadDeleted(deps.clients, threadId);
  return { deleted: true, threadId };
}

export async function executeOrcaSendPrompt(params: {
  transport: OrcaTransport;
  operations: OrcaOperationTracker;
  hostCapabilities: readonly string[];
  threadId: string;
  text: string;
  clientMessageId?: string;
  attachments?: PromptImageAttachment[];
  options?: SendPromptOptions;
}): Promise<{ accepted: true }> {
  const { transport, operations, hostCapabilities, threadId, text, clientMessageId, attachments, options } = params;
  const op = operations.getOrCreateOperationId(clientMessageId, threadId);
  const supportsQueue = hostCapabilities.includes("agent-session.queued-messages.v2");
  const requestedDelivery = supportsQueue ? mapSendPromptDeliveryToOrca(options?.delivery) : undefined;
  let sendDispatched = false;
  try {
    let body: Record<string, unknown>;
    let orcaDelivery: "queue-if-active" | undefined;
    if (op.replayedUnknown && op.cachedBody) {
      body = op.cachedBody;
      orcaDelivery = op.cachedDelivery === "queue-if-active" ? "queue-if-active" : undefined;
    } else {
      const imageBlocks = attachments && attachments.length > 0
        ? await uploadPromptImagesToOrca(transport, threadId, attachments, hostCapabilities)
        : [];
      const blocks: Record<string, unknown>[] = [];
      if (text.trim().length > 0 || imageBlocks.length === 0) {
        blocks.push({ type: "text", text: normalizeOrcaSendText(text) });
      }
      for (const b of imageBlocks) blocks.push({ ...b });
      body = { kind: "message", role: "user", blocks };
      orcaDelivery = requestedDelivery;
      operations.cacheBody(clientMessageId, threadId, body, orcaDelivery);
    }
    const envelope = buildSendEnvelope(
      threadId,
      body,
      orcaDelivery ? { delivery: orcaDelivery } : {},
      op.operationId,
    );
    sendDispatched = true;
    // Envelope belongs ONLY in params.envelope, no duplicate params.sessionId.
    const sendRes = await transport.call(
      "agentSession.send",
      { body, ...(orcaDelivery ? { delivery: orcaDelivery } : {}), envelope },
      { timeoutMs: 12_000 },
    );
    assertOrcaMutationAccepted("agentSession.send", sendRes);
    operations.markStatus(clientMessageId, "committed", threadId);
    return { accepted: true };
  } catch (err) {
    const code = (err as { code?: unknown } | null)?.code;
    if (
      sendDispatched &&
      (code === "agent_session_operation_unknown" ||
        (err instanceof OrcaTransportError &&
          (err.retryable || err.code === "RPC_TIMEOUT" || err.code === "ORCA_RECONNECTING" || err.code === "closed")))
    ) {
      operations.markStatus(clientMessageId, "unknown", threadId);
    } else {
      operations.clearCachedBody(
        clientMessageId,
        threadId,
        !sendDispatched || (err instanceof OrcaTransportError && err.code === "OUTBOUND_FRAME_TOO_LARGE"),
      );
    }
    throw mapOrcaBridgeError(err);
  }
}
