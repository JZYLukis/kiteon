import {
  BACKEND_EXTENSION_KEYS,
  BackendCapabilitiesSnapshot,
  BackendCapabilityExtensions,
  WorkspaceChangesSnapshot,
  WorkspaceFileDiffResult,
} from "@kiteon/protocol";
import {
  createDaemonError,
  KiteonSessionBackend,
  QueueActionOptions,
  QueueActionResult,
  SkipAsyncQuestionResult,
  WorkspaceChangesOptions,
  WorkspaceFileDiffOptions,
} from "./backend.js";

export interface ExtensionRouteSlot {
  connectorId: string;
  displayName: string;
  status: "online" | "offline";
  backend: KiteonSessionBackend | null;
  lastError?: string | null;
  consecutiveFailures: number;
}

export interface AggregateExtensionDeps<TSlot extends ExtensionRouteSlot> {
  decodeNamespacedId: (externalId: string) => { connectorId: string; rawId: string } | null;
  encodeNamespacedId: (connectorId: string, rawId: string) => string;
  getSlot: (connectorId: string) => TSlot | undefined;
  withTimeout: <T>(promise: Promise<T> | T, ms: number, label: string) => Promise<T>;
  fanoutRpcTimeoutMs: number;
  isFatalTransportError: (err: unknown) => boolean;
  recordSlotFailure: (slot: TSlot, err: unknown) => void;
}

export function rewriteActivityCardEventPayload(
  encode: (connectorId: string, rawId: string) => string,
  connectorId: string,
  rawPayload: Record<string, unknown>,
): Record<string, unknown> {
  const isBareNumber = (val: string) => /^[1-9]\d{0,9}$/.test(val);
  let mutated = false;
  const next: Record<string, unknown> = { ...rawPayload };
  if (typeof next.targetThreadId === "string" && next.targetThreadId.length > 0) {
    next.targetThreadId = encode(connectorId, next.targetThreadId);
    mutated = true;
  }
  if (typeof next.targetItemRef === "string" && next.targetItemRef.length > 0 && !isBareNumber(next.targetItemRef)) {
    next.targetItemRef = encode(connectorId, next.targetItemRef);
    mutated = true;
  }
  if (Array.isArray(next.items)) {
    const rewrittenItems = next.items.map((rawItem) => {
      if (!rawItem || typeof rawItem !== "object") return rawItem;
      const item = rawItem as Record<string, unknown>;
      if (typeof item.itemRef === "string" && item.itemRef.length > 0 && !isBareNumber(item.itemRef)) {
        mutated = true;
        return { ...item, itemRef: encode(connectorId, item.itemRef) };
      }
      return rawItem;
    });
    if (mutated) next.items = rewrittenItems;
  }
  return mutated ? next : rawPayload;
}

export function mergeCapabilityExtensions(
  onlineCaps: readonly BackendCapabilitiesSnapshot[],
): BackendCapabilityExtensions | undefined {
  const merged: BackendCapabilityExtensions = {};
  let hasAny = false;
  for (const key of BACKEND_EXTENSION_KEYS) {
    if (onlineCaps.some((cap) => cap.extensions?.[key] === true)) {
      merged[key] = true;
      hasAny = true;
    }
  }
  return hasAny ? merged : undefined;
}

export interface ResolvedExtensionTarget<TSlot extends ExtensionRouteSlot> {
  slot: TSlot;
  backend: KiteonSessionBackend;
  rawWorkspaceId?: string;
  rawThreadId?: string;
}

export function resolveWorkspaceOrThreadRoute<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  options: { workspaceId?: string; threadId?: string },
): ResolvedExtensionTarget<TSlot> {
  const wsParsed = options.workspaceId ? deps.decodeNamespacedId(options.workspaceId) : null;
  const threadParsed = options.threadId ? deps.decodeNamespacedId(options.threadId) : null;

  if (options.workspaceId && !wsParsed) {
    throw createDaemonError("WORKSPACE_NOT_FOUND", `Unknown workspaceId: ${options.workspaceId}`);
  }
  if (options.threadId && !threadParsed) {
    throw createDaemonError("THREAD_NOT_FOUND", `Unknown threadId: ${options.threadId}`);
  }
  if (wsParsed && threadParsed && wsParsed.connectorId !== threadParsed.connectorId) {
    throw createDaemonError(
      "INVALID_MESSAGE",
      "workspaceId and threadId must belong to the same connector",
    );
  }
  const connectorId = wsParsed?.connectorId ?? threadParsed?.connectorId;
  if (!connectorId) {
    throw createDaemonError("INVALID_MESSAGE", "Either workspaceId or threadId is required");
  }
  const slot = deps.getSlot(connectorId);
  if (!slot) {
    const code = wsParsed ? "WORKSPACE_NOT_FOUND" : "THREAD_NOT_FOUND";
    throw createDaemonError(code, `Unknown connector "${connectorId}"`);
  }
  if (slot.status !== "online" || !slot.backend) {
    throw createDaemonError(
      "CONNECTOR_OFFLINE",
      `Connector "${slot.displayName}" is currently offline${slot.lastError ? ` (${slot.lastError})` : ""}`,
    );
  }
  return {
    slot,
    backend: slot.backend,
    ...(wsParsed ? { rawWorkspaceId: wsParsed.rawId } : {}),
    ...(threadParsed ? { rawThreadId: threadParsed.rawId } : {}),
  };
}

const NON_FATAL_APP_ERROR_CODES = new Set([
  "RPC_TIMEOUT",
  "ORCA_RECONNECTING",
  "ORCA_UNPAIRED",
  "THREAD_NOT_FOUND",
  "WORKSPACE_NOT_FOUND",
  "method_not_found",
]);

export function isSlotFatalError<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  err: unknown,
): boolean {
  if ((err as { isRpcError?: unknown } | null)?.isRpcError === true) {
    return false;
  }
  const code = (err as { code?: unknown } | null)?.code;
  // Single-RPC timeouts and known business/application errors must never evict the connector slot.
  if (typeof code === "string") {
    if (
      NON_FATAL_APP_ERROR_CODES.has(code) ||
      code.startsWith("QUEUE_") ||
      code.startsWith("WORK_ITEM_") ||
      code.startsWith("INVALID_") ||
      code.startsWith("UNSUPPORTED_") ||
      code.startsWith("agent_session_")
    ) {
      return false;
    }
  }
  return deps.isFatalTransportError(err);
}

export async function aggregateGetWorkspaceChanges<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  options: WorkspaceChangesOptions,
): Promise<WorkspaceChangesSnapshot> {
  const { slot, backend, rawWorkspaceId, rawThreadId } = resolveWorkspaceOrThreadRoute(deps, options);
  if (!backend.getWorkspaceChanges) {
    return { supported: false, entries: [] };
  }
  try {
    const res = await deps.withTimeout(
      backend.getWorkspaceChanges({
        ...(rawWorkspaceId !== undefined ? { workspaceId: rawWorkspaceId } : {}),
        ...(rawThreadId !== undefined ? { threadId: rawThreadId } : {}),
        ...(options.includeBranchCompare !== undefined
          ? { includeBranchCompare: options.includeBranchCompare }
          : {}),
        ...(options.baseRef !== undefined ? { baseRef: options.baseRef } : {}),
      }),
      Math.max(deps.fanoutRpcTimeoutMs, 10_000),
      `connector "${slot.connectorId}" getWorkspaceChanges()`,
    );
    slot.consecutiveFailures = 0;
    return {
      ...res,
      ...(res.workspaceId
        ? { workspaceId: deps.encodeNamespacedId(slot.connectorId, res.workspaceId) }
        : {}),
    };
  } catch (err) {
    if (isSlotFatalError(deps, err)) {
      deps.recordSlotFailure(slot, err);
    }
    throw err;
  }
}

export async function aggregateGetWorkspaceFileDiff<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  options: WorkspaceFileDiffOptions,
): Promise<WorkspaceFileDiffResult> {
  const { slot, backend, rawWorkspaceId, rawThreadId } = resolveWorkspaceOrThreadRoute(deps, options);
  if (!backend.getWorkspaceFileDiff) {
    throw createDaemonError(
      "UNSUPPORTED_BY_BACKEND",
      `Workspace diff is not supported by connector "${slot.displayName}"`,
    );
  }
  try {
    const res = await deps.withTimeout(
      backend.getWorkspaceFileDiff({
        ...(rawWorkspaceId !== undefined ? { workspaceId: rawWorkspaceId } : {}),
        ...(rawThreadId !== undefined ? { threadId: rawThreadId } : {}),
        path: options.path,
        ...(options.area !== undefined ? { area: options.area } : {}),
        ...(options.staged !== undefined ? { staged: options.staged } : {}),
        ...(options.oldPath !== undefined ? { oldPath: options.oldPath } : {}),
        ...(options.baseRef !== undefined ? { baseRef: options.baseRef } : {}),
      }),
      Math.max(deps.fanoutRpcTimeoutMs, 15_000),
      `connector "${slot.connectorId}" getWorkspaceFileDiff()`,
    );
    slot.consecutiveFailures = 0;
    return res;
  } catch (err) {
    if (isSlotFatalError(deps, err)) {
      deps.recordSlotFailure(slot, err);
    }
    throw err;
  }
}

export async function aggregatePerformQueueAction<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  threadId: string,
  options: QueueActionOptions,
): Promise<QueueActionResult> {
  const { slot, backend, rawThreadId } = resolveWorkspaceOrThreadRoute(deps, { threadId });
  if (!backend.performQueueAction || !rawThreadId) {
    throw createDaemonError(
      "UNSUPPORTED_BY_BACKEND",
      `Server queue actions are not supported by connector "${slot.displayName}"`,
    );
  }
  try {
    const res = await deps.withTimeout(
      backend.performQueueAction(rawThreadId, options),
      Math.max(deps.fanoutRpcTimeoutMs, 10_000),
      `connector "${slot.connectorId}" performQueueAction()`,
    );
    slot.consecutiveFailures = 0;
    return res;
  } catch (err) {
    if (isSlotFatalError(deps, err)) {
      deps.recordSlotFailure(slot, err);
    }
    throw err;
  }
}

export async function aggregateSkipAsyncQuestion<TSlot extends ExtensionRouteSlot>(
  deps: AggregateExtensionDeps<TSlot>,
  threadId: string,
  itemId: string,
): Promise<SkipAsyncQuestionResult> {
  const { slot, backend, rawThreadId } = resolveWorkspaceOrThreadRoute(deps, { threadId });
  if (!backend.skipAsyncQuestion || !rawThreadId) {
    throw createDaemonError(
      "UNSUPPORTED_BY_BACKEND",
      `Async questions are not supported by connector "${slot.displayName}"`,
    );
  }
  try {
    const res = await deps.withTimeout(
      backend.skipAsyncQuestion(rawThreadId, itemId),
      Math.max(deps.fanoutRpcTimeoutMs, 10_000),
      `connector "${slot.connectorId}" skipAsyncQuestion()`,
    );
    slot.consecutiveFailures = 0;
    return res;
  } catch (err) {
    if (isSlotFatalError(deps, err)) {
      deps.recordSlotFailure(slot, err);
    }
    throw err;
  }
}
