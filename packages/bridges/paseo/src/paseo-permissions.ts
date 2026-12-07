import { createDaemonError, PermissionReplyExtra } from "@kiteon/daemon";
import { DaemonMessage, ThreadSummary } from "@kiteon/protocol";
import {
  AppendEventFn,
  FORBIDDEN_INPUT_KEYS,
  LIVE_PERMISSION_SNAPSHOT_GRACE_MS,
  MAX_PENDING_PERMISSIONS_PER_THREAD,
  MAX_RAW_PERMISSION_INPUT_BYTES,
  MAX_RESOLVED_PERMISSION_IDS,
  PaseoDaemonClientLike,
  ThreadBridgeState,
} from "./paseo-bridge-types.js";
import {
  aliasPermissionId,
  mapKiteonPermissionReplyToPaseo,
  mapPaseoPermissionToKiteon,
  parseIsoTimestampMs,
  PaseoAgentSnapshotLike,
  PaseoPermissionRequestLike,
} from "./translator.js";

export interface PaseoPermissionHooks {
  bumpAgentMutationEpoch: () => void;
  appendEvent: AppendEventFn;
  broadcastAll: (msg: DaemonMessage) => void;
  summaryFor: (state: ThreadBridgeState) => ThreadSummary;
}

function markPermissionResolvedId(state: ThreadBridgeState, requestId: string): void {
  state.resolvedPermissionIds.add(requestId);
  if (state.resolvedPermissionIds.size > MAX_RESOLVED_PERMISSION_IDS) {
    const oldest = state.resolvedPermissionIds.values().next().value;
    if (oldest !== undefined) state.resolvedPermissionIds.delete(oldest);
  }
}

export function clearAllPendingPermissionsAsResolved(state: ThreadBridgeState): void {
  for (const reqId of state.pendingPermissions.keys()) {
    markPermissionResolvedId(state, reqId);
  }
  state.pendingPermissions.clear();
  state.permissionUpstreamRequestIds.clear();
  state.permissionUpstreamOptionIds.clear();
  state.rawPermissionInputs.clear();
  state.livePermissionRecordedAt.clear();
}

function cloneBoundedRawInput(input: Record<string, unknown> | undefined): Record<string, unknown> | undefined {
  if (!input || typeof input !== "object" || Array.isArray(input)) return undefined;
  const strip = (val: unknown, depth: number): unknown => {
    if (depth > 10) return undefined;
    if (Array.isArray(val)) return val.map((item) => strip(item, depth + 1));
    if (val && typeof val === "object") {
      const clean: Record<string, unknown> = {};
      for (const [k, v] of Object.entries(val as Record<string, unknown>)) {
        if (FORBIDDEN_INPUT_KEYS.has(k)) continue;
        clean[k] = strip(v, depth + 1);
      }
      return clean;
    }
    return val;
  };
  const cleaned = strip(input, 0) as Record<string, unknown>;
  try {
    if (Buffer.byteLength(JSON.stringify(cleaned), "utf8") > MAX_RAW_PERMISSION_INPUT_BYTES) {
      return undefined;
    }
  } catch {
    return undefined;
  }
  return Object.keys(cleaned).length > 0 ? cleaned : undefined;
}

export function recordPendingPermission(
  state: ThreadBridgeState,
  perm: PaseoPermissionRequestLike,
  ts: number,
  emitEvent: boolean,
  broadcastThreadUpdate: boolean,
  hooks: PaseoPermissionHooks,
  fromLiveStream = false,
): boolean {
  if (!perm?.id) return false;
  const rawRequestId = perm.id;
  const requestId = aliasPermissionId(rawRequestId);
  if (state.resolvedPermissionIds.has(requestId)) return false;
  if (fromLiveStream) {
    state.livePermissionRecordedAt.set(requestId, { eventTs: ts, recordedAt: Date.now() });
  }
  const existing = state.pendingPermissions.get(requestId);
  const boundedInput = cloneBoundedRawInput(perm.input);
  if (boundedInput) {
    state.rawPermissionInputs.set(requestId, boundedInput);
  }
  state.permissionUpstreamRequestIds.set(requestId, rawRequestId);
  const optionAliasMap = new Map<string, string>();
  for (const act of perm.actions ?? []) {
    const aliasedOpt = aliasPermissionId(act.id);
    if (aliasedOpt !== act.id) {
      optionAliasMap.set(aliasedOpt, act.id);
    }
  }
  if (optionAliasMap.size > 0) {
    state.permissionUpstreamOptionIds.set(requestId, optionAliasMap);
  }
  const mapped = mapPaseoPermissionToKiteon(state.agent.id, perm, existing?.createdAt ?? ts);
  if (existing) {
    // Allow a richer event (e.g. carrying questions or description) to enrich an earlier sparse snapshot entry.
    const gainedRichData =
      (mapped.questions?.length ?? 0) > (existing.questions?.length ?? 0) ||
      (Boolean(mapped.description) && !existing.description) ||
      (mapped.interactionType !== "permission" && existing.interactionType === "permission");
    if (gainedRichData) {
      state.pendingPermissions.set(requestId, mapped);
      state.agentSnapshotVersion += 1;
      hooks.bumpAgentMutationEpoch();
    }
    return false;
  }
  if (state.pendingPermissions.size >= MAX_PENDING_PERMISSIONS_PER_THREAD) {
    const oldestId = state.pendingPermissions.keys().next().value;
    if (oldestId !== undefined) {
      state.pendingPermissions.delete(oldestId);
      state.rawPermissionInputs.delete(oldestId);
      state.livePermissionRecordedAt.delete(oldestId);
      state.permissionUpstreamRequestIds.delete(oldestId);
      state.permissionUpstreamOptionIds.delete(oldestId);
    }
  }
  state.pendingPermissions.set(requestId, mapped);
  state.agentSnapshotVersion += 1;
  hooks.bumpAgentMutationEpoch();
  if (emitEvent) {
    hooks.appendEvent(state, "permission_request", { ...mapped }, ts, true);
  }
  if (broadcastThreadUpdate) {
    hooks.broadcastAll({
      type: "thread_updated",
      thread: hooks.summaryFor(state),
    });
  }
  return true;
}

export function resolvePendingPermissionFromHost(
  state: ThreadBridgeState,
  rawRequestId: string,
  resolution: { behavior?: string; selectedActionId?: string } | undefined,
  ts: number,
  emitEvent: boolean,
  hooks: PaseoPermissionHooks,
): void {
  const requestId = aliasPermissionId(rawRequestId);
  const alreadyEmitted = state.resolvedPermissionIds.has(requestId);
  const wasPending = state.pendingPermissions.delete(requestId);
  state.rawPermissionInputs.delete(requestId);
  state.livePermissionRecordedAt.delete(requestId);
  state.permissionUpstreamRequestIds.delete(requestId);
  state.permissionUpstreamOptionIds.delete(requestId);
  if (wasPending || !alreadyEmitted) {
    state.agentSnapshotVersion += 1;
    hooks.bumpAgentMutationEpoch();
  }
  if (!alreadyEmitted) {
    markPermissionResolvedId(state, requestId);
    if (emitEvent) {
      const mappedOptionId = resolution?.selectedActionId ? aliasPermissionId(resolution.selectedActionId) : undefined;
      hooks.appendEvent(
        state,
        "permission_resolved",
        {
          requestId,
          outcome: resolution?.behavior === "deny" ? "cancelled" : "selected",
          ...(mappedOptionId ? { optionId: mappedOptionId } : {}),
        },
        ts,
        true,
      );
    }
  }
  if (wasPending || !alreadyEmitted) {
    hooks.broadcastAll({
      type: "thread_updated",
      thread: hooks.summaryFor(state),
    });
  }
}

export function syncPendingPermissionsFromSnapshot(
  state: ThreadBridgeState,
  emitEvents: boolean,
  hooks: PaseoPermissionHooks,
): void {
  // Only reconcile against an authoritative pendingPermissions array; partial agent_update
  // snapshots that omit `pendingPermissions` must NOT wipe active pending permissions.
  if (!Array.isArray(state.agent.pendingPermissions)) return;
  const incoming = state.agent.pendingPermissions;
  const activeIds = new Set<string>();
  const now = Date.now();
  const snapshotUpdatedAtMs = state.agent.updatedAt ? parseIsoTimestampMs(state.agent.updatedAt, 0) : 0;
  for (const perm of incoming) {
    if (!perm?.id) continue;
    const canonicalId = aliasPermissionId(perm.id);
    if (state.resolvedPermissionIds.has(canonicalId)) continue;
    activeIds.add(canonicalId);
    recordPendingPermission(state, perm, now, emitEvents && state.hydrated, false, hooks);
  }
  for (const existingId of Array.from(state.pendingPermissions.keys())) {
    if (!activeIds.has(existingId)) {
      if (state.replyingPermissionIds.has(existingId)) continue;
      const liveMeta = state.livePermissionRecordedAt.get(existingId);
      if (
        liveMeta &&
        ((snapshotUpdatedAtMs > 0 && snapshotUpdatedAtMs < liveMeta.eventTs) ||
          now - liveMeta.recordedAt < LIVE_PERMISSION_SNAPSHOT_GRACE_MS)
      ) {
        continue;
      }
      state.pendingPermissions.delete(existingId);
      state.rawPermissionInputs.delete(existingId);
      state.livePermissionRecordedAt.delete(existingId);
      state.permissionUpstreamRequestIds.delete(existingId);
      state.permissionUpstreamOptionIds.delete(existingId);
      if (emitEvents && state.hydrated && !state.resolvedPermissionIds.has(existingId)) {
        hooks.appendEvent(state, "permission_resolved", { requestId: existingId, outcome: "cancelled" }, now, true);
      }
    }
  }
}

export async function executeReplyPermission(params: {
  client: PaseoDaemonClientLike;
  state: ThreadBridgeState;
  threadId: string;
  rawOrAliasRequestId: string;
  outcome: "selected" | "cancelled";
  optionId: string | undefined;
  extra?: PermissionReplyExtra;
  upsertAgentState: (agent: PaseoAgentSnapshotLike, broadcast: boolean, emitHydratedEvents?: boolean) => void;
  hooks: PaseoPermissionHooks;
}): Promise<{ resolved: true }> {
  const { client, state, threadId, rawOrAliasRequestId, outcome, optionId, extra, hooks } = params;
  const requestId = aliasPermissionId(rawOrAliasRequestId);
  if (state.replyingPermissionIds.has(requestId)) {
    throw createDaemonError("ALREADY_RESOLVED", `Permission request ${requestId} is already being resolved`);
  }
  let pending = state.pendingPermissions.get(requestId);
  if (!pending && !state.resolvedPermissionIds.has(requestId)) {
    const fresh = await client.fetchAgent(threadId).catch(() => null);
    if (fresh?.agent) {
      params.upsertAgentState(fresh.agent, false, false);
      const hostPerm = Array.isArray(fresh.agent.pendingPermissions)
        ? fresh.agent.pendingPermissions.find((p) => p?.id && aliasPermissionId(p.id) === requestId)
        : undefined;
      if (hostPerm && !state.pendingPermissions.has(requestId)) {
        recordPendingPermission(state, hostPerm, Date.now(), false, false, hooks);
      }
      pending = state.pendingPermissions.get(requestId);
    }
  }
  if (!pending) {
    throw createDaemonError("ALREADY_RESOLVED", `Permission request ${requestId} is no longer pending`);
  }

  const canonicalOptionId = optionId !== undefined && optionId.length > 0 ? aliasPermissionId(optionId) : optionId;
  const hasStructuredAnswer = Boolean(
    (extra?.answers && Object.keys(extra.answers).length > 0) ||
      (extra?.updatedInput && Object.keys(extra.updatedInput).length > 0),
  );
  if (outcome === "selected") {
    if (canonicalOptionId !== undefined && canonicalOptionId.length > 0) {
      const matchedOpt = pending.options.find((o) => o.optionId === canonicalOptionId);
      const validOption = pending.options.length === 0 ? hasStructuredAnswer : Boolean(matchedOpt);
      if (!validOption) {
        throw createDaemonError("INVALID_OPTION", `Invalid optionId: ${optionId}`);
      }
      if (
        matchedOpt &&
        hasStructuredAnswer &&
        (matchedOpt.kind.toLowerCase().startsWith("reject") || matchedOpt.kind.toLowerCase().startsWith("deny"))
      ) {
        throw createDaemonError(
          "INVALID_OPTION",
          `Cannot combine reject optionId "${optionId}" with structured answers`,
        );
      }
    } else if (!hasStructuredAnswer) {
      throw createDaemonError("INVALID_OPTION", "Selected permission reply requires a valid optionId or answers");
    }
  }

  const origInput = state.rawPermissionInputs.get(requestId);
  const response = mapKiteonPermissionReplyToPaseo(outcome, canonicalOptionId, pending, extra, origInput);
  const optionAliasMap = state.permissionUpstreamOptionIds.get(requestId);
  if (response.selectedActionId && optionAliasMap?.has(response.selectedActionId)) {
    response.selectedActionId = optionAliasMap.get(response.selectedActionId)!;
  }
  const upstreamRequestId = state.permissionUpstreamRequestIds.get(requestId) ?? rawOrAliasRequestId;
  state.replyingPermissionIds.add(requestId);
  try {
    await client.respondToPermission(threadId, upstreamRequestId, response);
  } finally {
    state.replyingPermissionIds.delete(requestId);
  }
  state.pendingPermissions.delete(requestId);
  state.rawPermissionInputs.delete(requestId);
  state.livePermissionRecordedAt.delete(requestId);
  state.permissionUpstreamRequestIds.delete(requestId);
  state.permissionUpstreamOptionIds.delete(requestId);
  state.agentSnapshotVersion += 1;
  hooks.bumpAgentMutationEpoch();
  if (!state.resolvedPermissionIds.has(requestId)) {
    markPermissionResolvedId(state, requestId);
    if (state.hydrated || state.hasSnapshotData) {
      hooks.appendEvent(
        state,
        "permission_resolved",
        {
          requestId,
          outcome,
          ...(outcome === "selected" && canonicalOptionId ? { optionId: canonicalOptionId } : {}),
        },
        Date.now(),
        true,
      );
    }
  }
  hooks.broadcastAll({
    type: "thread_updated",
    thread: hooks.summaryFor(state),
  });
  return { resolved: true };
}
