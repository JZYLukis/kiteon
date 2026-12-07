import {
  AppendEventFn,
  HydratedProviderSubagentsData,
  MAX_HYDRATED_SUBAGENTS_PER_THREAD,
  MAX_SUBAGENT_SOURCE_KEYS,
  MAX_SUBAGENT_STEPS_PER_ITEM,
  MAX_SUBAGENT_TIMELINE_ROWS,
  MAX_SUBAGENTS_PER_THREAD,
  PaseoDaemonClientLike,
  SubagentBridgeState,
  ThreadBridgeState,
} from "./paseo-bridge-types.js";
import {
  clipStringBounded,
  mapPaseoTimelineItemToSubagentStep,
  normalizePaseoSubagentStatus,
  parseIsoTimestampMs,
  PaseoProviderSubagentDescriptorLike,
  PaseoTimelineItemLike,
  recordSeenToolCallId,
  SubagentSnapshotPayload,
  SubagentStepSummary,
} from "./translator.js";

function ensureSubagentState(
  state: ThreadBridgeState,
  descriptor: PaseoProviderSubagentDescriptorLike,
): SubagentBridgeState {
  let sub = state.subagents.get(descriptor.id);
  const createdAtMs = descriptor.createdAt ? parseIsoTimestampMs(descriptor.createdAt) : undefined;
  const updatedAtMs = descriptor.updatedAt ? parseIsoTimestampMs(descriptor.updatedAt) : undefined;
  if (!sub) {
    const preferredCallId =
      typeof descriptor.toolCallId === "string" && descriptor.toolCallId.trim().length > 0
        ? descriptor.toolCallId.trim()
        : `subagent_${descriptor.id}`;
    sub = {
      id: descriptor.id,
      toolCallId: preferredCallId,
      descriptor,
      steps: [],
      stepIndexById: new Map(),
      seenSourceSeqKeys: new Set(),
      maxSeenSeqByEpoch: new Map(),
      totalStepCount: 0,
      startedAt: createdAtMs,
      updatedAt: updatedAtMs,
    };
    state.subagents.set(descriptor.id, sub);
    if (state.subagents.size > MAX_SUBAGENTS_PER_THREAD) {
      // Pass 1: prefer evicting oldest completed/failed/cancelled subagents
      for (const [oldId, oldSub] of state.subagents.entries()) {
        if (oldId === descriptor.id) continue;
        const st = normalizePaseoSubagentStatus(oldSub.descriptor.status);
        if (st !== "in_progress") {
          state.subagents.delete(oldId);
          if (state.subagents.size <= MAX_SUBAGENTS_PER_THREAD) break;
        }
      }
    }
    if (state.subagents.size > MAX_SUBAGENTS_PER_THREAD) {
      // Pass 2: if all remaining entries are in_progress, evict oldest overall
      for (const oldId of state.subagents.keys()) {
        if (oldId === descriptor.id) continue;
        state.subagents.delete(oldId);
        if (state.subagents.size <= MAX_SUBAGENTS_PER_THREAD) break;
      }
    }
  } else {
    if (
      sub.toolCallId.startsWith("subagent_") &&
      typeof descriptor.toolCallId === "string" &&
      descriptor.toolCallId.trim().length > 0
    ) {
      sub.toolCallId = descriptor.toolCallId.trim();
    }
    const incomingNewerOrEqual =
      updatedAtMs === undefined || sub.updatedAt === undefined || updatedAtMs >= sub.updatedAt;
    sub.descriptor = {
      ...sub.descriptor,
      ...descriptor,
      status: incomingNewerOrEqual ? descriptor.status : sub.descriptor.status,
      title: descriptor.title ?? sub.descriptor.title,
      description: descriptor.description ?? sub.descriptor.description,
      subtitle: descriptor.subtitle ?? sub.descriptor.subtitle,
      toolCallId: descriptor.toolCallId ?? sub.descriptor.toolCallId,
    };
    if (createdAtMs !== undefined && sub.startedAt === undefined) sub.startedAt = createdAtMs;
    if (updatedAtMs !== undefined && incomingNewerOrEqual) sub.updatedAt = updatedAtMs;
  }
  return sub;
}

function recordOrSkipSubagentSeq(
  sub: SubagentBridgeState,
  epoch: string,
  seqStart: number | undefined,
  seqEnd: number | undefined,
): boolean {
  const effectiveEnd = seqEnd ?? seqStart;
  if (effectiveEnd !== undefined) {
    const prevMax = sub.maxSeenSeqByEpoch.get(epoch);
    if (prevMax !== undefined && effectiveEnd <= prevMax) {
      return true;
    }
    const key = `${epoch}:${seqStart ?? effectiveEnd}:${effectiveEnd}`;
    if (sub.seenSourceSeqKeys.has(key)) {
      return true;
    }
    sub.seenSourceSeqKeys.add(key);
    if (sub.seenSourceSeqKeys.size > MAX_SUBAGENT_SOURCE_KEYS) {
      const oldest = sub.seenSourceSeqKeys.values().next().value;
      if (oldest !== undefined) sub.seenSourceSeqKeys.delete(oldest);
    }
    sub.maxSeenSeqByEpoch.set(epoch, Math.max(prevMax ?? 0, effectiveEnd));
  }
  return false;
}

function applySubagentStep(sub: SubagentBridgeState, step: SubagentStepSummary): void {
  if (step.kind === "tool") {
    const existingIdx = sub.stepIndexById.get(step.id);
    if (existingIdx !== undefined && existingIdx < sub.steps.length) {
      const prev = sub.steps[existingIdx]!;
      sub.steps[existingIdx] = {
        ...prev,
        ...step,
        title: step.title || prev.title,
        toolKind: step.toolKind || prev.toolKind,
        text: step.text || prev.text,
      };
    } else {
      sub.stepIndexById.set(step.id, sub.steps.length);
      sub.steps.push(step);
      sub.totalStepCount += 1;
    }
    if (step.title) {
      sub.lastActivity = clipStringBounded(step.title, 160);
    }
  } else {
    sub.steps.push(step);
    sub.totalStepCount += 1;
    if (step.kind === "message" && step.text) {
      sub.lastResult = clipStringBounded(step.text, 6_000);
    } else if (step.kind === "thought" && step.text) {
      const firstLine = step.text
        .split(/\r?\n/)
        .find((l) => l.trim().length > 0)
        ?.trim();
      if (firstLine) sub.lastActivity = clipStringBounded(firstLine, 160);
    } else if (step.kind === "error" && step.text) {
      sub.lastActivity = clipStringBounded(step.text, 160);
      sub.lastResult = clipStringBounded(step.text, 6_000);
    }
  }

  if (sub.steps.length > MAX_SUBAGENT_STEPS_PER_ITEM) {
    sub.steps.splice(0, sub.steps.length - MAX_SUBAGENT_STEPS_PER_ITEM);
    sub.stepIndexById.clear();
    for (let i = 0; i < sub.steps.length; i += 1) {
      const st = sub.steps[i]!;
      if (st.kind === "tool") {
        sub.stepIndexById.set(st.id, i);
      }
    }
  }
}

function emitSubagentToolEvent(
  state: ThreadBridgeState,
  sub: SubagentBridgeState,
  ts: number,
  broadcast: boolean,
  appendEvent: AppendEventFn,
): void {
  const desc = sub.descriptor;
  const status = normalizePaseoSubagentStatus(desc.status);
  const titleStr = desc.title?.trim() || "";
  const descStr = desc.description?.trim() || "";
  const subtitleStr = desc.subtitle?.trim() || "";
  const displayTitle =
    titleStr && descStr && titleStr.toLowerCase() !== descStr.toLowerCase()
      ? clipStringBounded(`${titleStr}: ${descStr}`, 120)
      : clipStringBounded(titleStr || descStr || "Subagent", 120);

  const lastStep = sub.steps.length > 0 ? sub.steps[sub.steps.length - 1]! : undefined;
  const signature = [
    sub.toolCallId,
    status,
    displayTitle,
    subtitleStr,
    sub.lastActivity ?? "",
    String(sub.totalStepCount),
    String(sub.steps.length),
    lastStep?.id ?? "",
    lastStep?.status ?? "",
    String(lastStep?.text?.length ?? 0),
    String(sub.lastResult?.length ?? 0),
  ].join("|");
  if (sub.lastEmittedSignature === signature) {
    return;
  }
  sub.lastEmittedSignature = signature;

  const payloadSubagent: SubagentSnapshotPayload = {
    id: sub.id,
    ...(desc.parentSubagentId ? { parentSubagentId: desc.parentSubagentId } : {}),
    ...(titleStr ? { title: clipStringBounded(titleStr, 120) } : {}),
    ...(descStr ? { description: clipStringBounded(descStr, 200) } : {}),
    ...(subtitleStr ? { subtitle: clipStringBounded(subtitleStr, 160) } : {}),
    status,
    ...(sub.lastActivity || subtitleStr
      ? { currentActivity: clipStringBounded(sub.lastActivity || subtitleStr, 160) }
      : {}),
    ...(sub.totalStepCount > 0 ? { stepCount: sub.totalStepCount } : {}),
    ...(sub.steps.length > 0 ? { steps: sub.steps.map((s) => ({ ...s })) } : {}),
    ...(sub.lastResult ? { result: sub.lastResult } : {}),
    ...(sub.startedAt !== undefined ? { startedAt: sub.startedAt } : {}),
    ...(sub.updatedAt !== undefined ? { updatedAt: sub.updatedAt } : {}),
  };

  const alreadySeen = recordSeenToolCallId(state.seenToolCallIds, sub.toolCallId);
  appendEvent(
    state,
    alreadySeen ? "tool_call_update" : "tool_call",
    {
      toolCallId: sub.toolCallId,
      name: "Agent",
      title: displayTitle,
      kind: "subagent",
      status,
      ...(sub.lastResult ? { rawOutput: sub.lastResult } : {}),
      subagent: payloadSubagent,
    },
    ts,
    broadcast,
  );
}

export function handleProviderSubagentUpdate(
  state: ThreadBridgeState,
  payload: Record<string, unknown>,
  broadcast: boolean,
  appendEvent: AppendEventFn,
): void {
  const kind = typeof payload.kind === "string" ? payload.kind : "";
  if (kind === "upsert" && payload.subagent && typeof payload.subagent === "object") {
    const rawDesc = payload.subagent as PaseoProviderSubagentDescriptorLike;
    if (typeof rawDesc.id !== "string" || rawDesc.id.length === 0) return;
    const sub = ensureSubagentState(state, rawDesc);
    const ts = parseIsoTimestampMs(rawDesc.updatedAt);
    sub.updatedAt = ts;
    emitSubagentToolEvent(state, sub, ts, broadcast, appendEvent);
    return;
  }
  if (kind === "timeline") {
    const subagentId = typeof payload.subagentId === "string" ? payload.subagentId : "";
    const item = payload.item as PaseoTimelineItemLike | undefined;
    if (!subagentId || !item) return;
    const epoch = typeof payload.epoch === "string" ? payload.epoch : "";
    const seq = typeof payload.seq === "number" ? payload.seq : undefined;
    const ts = parseIsoTimestampMs(typeof payload.timestamp === "string" ? payload.timestamp : undefined);
    const sub =
      state.subagents.get(subagentId) ??
      ensureSubagentState(state, {
        id: subagentId,
        parentAgentId: state.agent.id,
        status: "running",
        createdAt: new Date(ts).toISOString(),
        updatedAt: new Date(ts).toISOString(),
      });
    if (seq !== undefined && recordOrSkipSubagentSeq(sub, epoch, seq, seq)) {
      return;
    }
    const step = mapPaseoTimelineItemToSubagentStep(item, `sub_${subagentId}_${seq ?? sub.totalStepCount + 1}`, ts);
    if (!step) return;
    applySubagentStep(sub, step);
    sub.updatedAt = ts;
    emitSubagentToolEvent(state, sub, ts, broadcast, appendEvent);
    return;
  }
  if (kind === "remove" && typeof payload.subagentId === "string") {
    state.subagents.delete(payload.subagentId);
  }
}

export async function fetchProviderSubagentsData(
  client: PaseoDaemonClientLike,
  threadId: string,
  isShuttingDown: () => boolean,
): Promise<HydratedProviderSubagentsData | null> {
  if (typeof client.listProviderSubagents !== "function") return null;
  let listed: { subagents?: PaseoProviderSubagentDescriptorLike[] } | null = null;
  try {
    listed = await client.listProviderSubagents(threadId);
  } catch {
    return null;
  }
  if (isShuttingDown()) return null;
  const rawList = Array.isArray(listed?.subagents) ? listed.subagents : [];
  const valid = rawList.filter((s): s is PaseoProviderSubagentDescriptorLike =>
    Boolean(s && typeof s === "object" && typeof s.id === "string" && s.id.length > 0),
  );
  if (valid.length === 0) return null;

  // Fetch timelines for the most recently updated subagents in parallel (bounded).
  const newestFirst = [...valid].sort(
    (a, b) => parseIsoTimestampMs(b.updatedAt, 0) - parseIsoTimestampMs(a.updatedAt, 0),
  );
  const toFetch = newestFirst.slice(0, MAX_HYDRATED_SUBAGENTS_PER_THREAD);
  const timelinesById: HydratedProviderSubagentsData["timelinesById"] = new Map();
  if (typeof client.fetchProviderSubagentTimeline === "function") {
    await Promise.all(
      toFetch.map(async (desc) => {
        try {
          const tl = await client.fetchProviderSubagentTimeline!(threadId, desc.id, {
            direction: "tail",
            limit: MAX_SUBAGENT_TIMELINE_ROWS,
          });
          if (tl) timelinesById.set(desc.id, tl);
        } catch {
          // Non-fatal: descriptor metadata still enriches the subagent card
        }
      }),
    );
  }
  return { valid, timelinesById };
}

export function applyHydratedProviderSubagents(
  state: ThreadBridgeState,
  data: HydratedProviderSubagentsData | null,
  broadcast: boolean,
  appendEvent: AppendEventFn,
): void {
  if (!data || data.valid.length === 0) return;
  // Apply oldest-first so synthesized entries stay chronological.
  const oldestFirst = [...data.valid].sort(
    (a, b) => parseIsoTimestampMs(a.createdAt, 0) - parseIsoTimestampMs(b.createdAt, 0),
  );
  for (const desc of oldestFirst) {
    const sub = ensureSubagentState(state, desc);
    const tl = data.timelinesById.get(desc.id);
    if (tl && Array.isArray(tl.rows)) {
      const epoch = typeof tl.epoch === "string" ? tl.epoch : "";
      for (const row of tl.rows) {
        if (!row?.item) continue;
        const seqStart = typeof row.seqStart === "number" ? row.seqStart : row.seq;
        const seqEnd = typeof row.seqEnd === "number" ? row.seqEnd : seqStart;
        if (recordOrSkipSubagentSeq(sub, epoch, seqStart, seqEnd)) {
          continue;
        }
        const rowTs = parseIsoTimestampMs(row.timestamp);
        const step = mapPaseoTimelineItemToSubagentStep(
          row.item,
          `sub_${desc.id}_${seqEnd ?? sub.totalStepCount + 1}`,
          rowTs,
        );
        if (step) {
          applySubagentStep(sub, step);
        }
      }
    }
    const ts = parseIsoTimestampMs(desc.updatedAt ?? desc.createdAt);
    emitSubagentToolEvent(state, sub, ts, broadcast, appendEvent);
  }
}

export async function hydrateProviderSubagents(params: {
  client: PaseoDaemonClientLike;
  state: ThreadBridgeState;
  broadcast: boolean;
  isStillValid: () => boolean;
  isShuttingDown: () => boolean;
  appendEvent: AppendEventFn;
}): Promise<void> {
  const data = await fetchProviderSubagentsData(params.client, params.state.agent.id, params.isShuttingDown);
  if (!params.isStillValid()) {
    return;
  }
  applyHydratedProviderSubagents(params.state, data, params.broadcast, params.appendEvent);
}
