import { createBridgeError } from "@kiteon/bridge-sdk";
import { QueueActionOptions, QueueActionResult, SkipAsyncQuestionResult } from "@kiteon/daemon";
import {
  AsyncQuestionNotice,
  BackendCapabilitiesSnapshot,
  MAX_ASYNC_QUESTION_ITEM_ID_CHARS,
  MAX_ASYNC_QUESTION_TEXT_CHARS,
  MAX_QUEUE_RETURNED_REASON_CHARS,
  MAX_SERVER_QUEUE_ITEMS,
  ServerQueuedMessageItem,
  ServerQueuePauseReason,
  ServerQueueSendMode,
  ServerQueueSnapshot,
} from "@kiteon/protocol";
import {
  buildOrcaMutationEnvelope,
  computeOrcaPayloadFingerprint,
  stripOrcaSenderMetadata,
} from "./orca-mutation.js";
import {
  isPlainObject,
  OrcaMutationEnvelope,
  OrcaSessionStatusSummary,
} from "./orca-types.js";

export interface OrcaQueuedMessageCard {
  messageId: string;
  body?: Record<string, unknown>;
  text?: string;
  images?: unknown[];
  skills?: unknown[];
  state?: string;
  returned?: boolean;
  steers?: boolean;
  delivery?: string;
  paused?: boolean;
  pauseReason?: string;
  returnedReason?: string;
  reason?: string;
  error?: string;
  editable?: boolean;
  [key: string]: unknown;
}

export interface OrcaThreadQueueState {
  hasReceivedQueue: boolean;
  rawCardsById: Map<string, OrcaQueuedMessageCard>;
  orderedMessageIds: string[];
  pausedReason: ServerQueuePauseReason | null;
  nextMessageId: string | null;
  steeringMode?: "inject" | "queue";
  lastEmittedSnapshotJson?: string;
  lastSnapshot?: ServerQueueSnapshot;
}

export function createOrcaThreadQueueState(): OrcaThreadQueueState {
  return {
    hasReceivedQueue: false,
    rawCardsById: new Map(),
    orderedMessageIds: [],
    pausedReason: null,
    nextMessageId: null,
  };
}

export function resetOrcaThreadQueueState(q: OrcaThreadQueueState): void {
  q.hasReceivedQueue = false;
  q.rawCardsById.clear();
  q.orderedMessageIds = [];
  q.pausedReason = null;
  q.nextMessageId = null;
  q.lastEmittedSnapshotJson = undefined;
  q.lastSnapshot = undefined;
}

// ---------------------------------------------------------------------------
// H1 exact payloadFingerprint envelope builders (no duplicate sessionId)
// ---------------------------------------------------------------------------

export function computeExpectedBodyFingerprint(
  sessionId: string,
  rawBody: Record<string, unknown>,
): string {
  return computeOrcaPayloadFingerprint("agentSession.send", sessionId, {
    body: stripOrcaSenderMetadata(rawBody),
  });
}

export function buildQueuedMessageSendEnvelope(
  sessionId: string,
  messageId: string,
  clientOperationId?: string,
): OrcaMutationEnvelope {
  return buildOrcaMutationEnvelope(
    "agentSession.queuedMessageSend",
    sessionId,
    { messageId },
    { clientOperationId },
  );
}

export function buildQueuedMessageDeleteEnvelope(
  sessionId: string,
  messageId: string,
  clientOperationId?: string,
): OrcaMutationEnvelope {
  return buildOrcaMutationEnvelope(
    "agentSession.queuedMessageDelete",
    sessionId,
    { messageId },
    { clientOperationId },
  );
}

export function buildQueuedMessageUpdateEnvelope(
  sessionId: string,
  params: {
    messageId: string;
    expectedBodyFingerprint: string;
    text: string;
    images?: unknown[];
    skills?: unknown[];
  },
  clientOperationId?: string,
): OrcaMutationEnvelope {
  // H1 §1.2: text MUST NOT be trimmed before hashing.
  const fields: Record<string, unknown> = {
    messageId: params.messageId,
    expectedBodyFingerprint: params.expectedBodyFingerprint,
    text: params.text,
    ...(params.images !== undefined ? { images: params.images } : {}),
    ...(params.skills !== undefined ? { skills: params.skills } : {}),
  };
  return buildOrcaMutationEnvelope("agentSession.queuedMessageUpdate", sessionId, fields, {
    clientOperationId,
  });
}

export function buildQueuedMessageMoveEnvelope(
  sessionId: string,
  params:
    | { messageId: string; beforeMessageId: string | null; afterMessageId?: undefined }
    | { messageId: string; afterMessageId: string; beforeMessageId?: undefined },
  clientOperationId?: string,
): OrcaMutationEnvelope {
  const hasBefore = params.beforeMessageId !== undefined;
  const hasAfter = params.afterMessageId !== undefined;
  if (hasBefore === hasAfter) {
    throw createBridgeError(
      "INVALID_REQUEST",
      "queuedMessageMove requires strictly one of beforeMessageId or afterMessageId",
    );
  }
  const fields: Record<string, unknown> = hasBefore
    ? { messageId: params.messageId, beforeMessageId: params.beforeMessageId ?? null }
    : { messageId: params.messageId, afterMessageId: params.afterMessageId };
  return buildOrcaMutationEnvelope("agentSession.queuedMessageMove", sessionId, fields, {
    clientOperationId,
  });
}

export function buildQueuedMessagesResumeEnvelope(
  sessionId: string,
  clientOperationId?: string,
): OrcaMutationEnvelope {
  return buildOrcaMutationEnvelope("agentSession.queuedMessagesResume", sessionId, {}, {
    clientOperationId,
  });
}

export function mapSendPromptDeliveryToOrca(
  delivery: "auto" | "queue" | "steer" | undefined,
): "queue-if-active" | undefined {
  return delivery === "queue" ? "queue-if-active" : undefined;
}

// ---------------------------------------------------------------------------
// Stream / History queue translation (omitted = unchanged, []/null = cleared)
// ---------------------------------------------------------------------------

function hasOwn(obj: Record<string, unknown>, key: string): boolean {
  return Object.prototype.hasOwnProperty.call(obj, key) && obj[key] !== undefined;
}

function normalizePauseReason(raw: unknown): ServerQueuePauseReason | null {
  if (raw === null) return null;
  const rec = isPlainObject(raw) ? raw : undefined;
  const reason = typeof rec?.reason === "string" ? rec.reason : typeof raw === "string" ? raw : "";
  if (reason === "stopped" || reason === "failed" || reason === "restarted") return reason;
  return "other";
}

function extractCardText(card: OrcaQueuedMessageCard): string {
  if (typeof card.text === "string") return card.text;
  const body = isPlainObject(card.body) ? card.body : undefined;
  if (body) {
    if (Array.isArray(body.blocks)) {
      const texts: string[] = [];
      for (const blk of body.blocks) {
        if (isPlainObject(blk) && blk.type === "text" && typeof blk.text === "string") {
          texts.push(blk.text);
        }
      }
      if (texts.length > 0) return texts.join("\n");
    }
    if (typeof body.text === "string") return body.text;
  }
  return "";
}

function extractCardAttachmentCount(card: OrcaQueuedMessageCard): number {
  let count = 0;
  if (Array.isArray(card.images)) count += card.images.length;
  const body = isPlainObject(card.body) ? card.body : undefined;
  if (count === 0 && body && Array.isArray(body.images)) count += body.images.length;
  if (count === 0 && body && Array.isArray(body.blocks)) {
    for (const blk of body.blocks) {
      if (!isPlainObject(blk)) continue;
      if (
        blk.type === "image-ref" ||
        blk.type === "image_ref" ||
        blk.type === "image" ||
        blk.type === "attachment"
      ) {
        count += 1;
      }
    }
  }
  return count;
}

function isQueuedCardEditable(card: OrcaQueuedMessageCard): boolean {
  if (card.editable === false) return false;
  const body = isPlainObject(card.body) ? card.body : undefined;
  if (!body) return false;
  if (body.command !== undefined && body.command !== null) return false;
  if (body.origin === "automation-run") return false;
  if (!Array.isArray(body.blocks)) return false;
  for (const blk of body.blocks) {
    if (!isPlainObject(blk)) return false;
    if (blk.type !== "text" && blk.type !== "image-ref") return false;
  }
  return true;
}

function extractStrictSkillsForEdit(rawSkills: unknown): Array<{ name: string; path: string }> | undefined {
  if (!Array.isArray(rawSkills) || rawSkills.length === 0) return undefined;
  const out: Array<{ name: string; path: string }> = [];
  for (const entry of rawSkills) {
    if (out.length >= 16) break;
    if (!isPlainObject(entry)) continue;
    const name = typeof entry.name === "string" ? entry.name : "";
    const skillPath = typeof entry.path === "string" ? entry.path : "";
    if (!name || !skillPath) continue;
    out.push({ name, path: skillPath });
  }
  return out.length > 0 ? out : undefined;
}

const QUEUE_FRAME_KEYS = ["queuedMessages", "queuePause", "nextQueuedMessageId"] as const;

/**
 * Merges Orca queue state fields per-key with exact wire precedence:
 * top-level `ev` (real Orca `boundedFrames` & subscriber frames) -> `page` -> `batch`.
 */
export function mergeQueueFieldsFromSources(
  ev: Record<string, unknown>,
  page?: Record<string, unknown>,
  batch?: Record<string, unknown>,
): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const key of QUEUE_FRAME_KEYS) {
    if (hasOwn(ev, key)) out[key] = ev[key];
    else if (page && hasOwn(page, key)) out[key] = page[key];
    else if (batch && hasOwn(batch, key)) out[key] = batch[key];
  }
  return out;
}

function computeSendActionHint(
  isRunning: boolean,
  steeringMode: "inject" | "queue" | undefined,
): ServerQueueSendMode {
  if (!isRunning) return "send";
  return steeringMode === "inject" ? "steer" : "interrupt";
}

export function applyQueueContainerUpdate(
  q: OrcaThreadQueueState,
  container: Record<string, unknown> | undefined,
  options: { isRunning: boolean; steeringMode?: "inject" | "queue" },
): { changed: boolean; snapshot?: ServerQueueSnapshot } {
  if (!container) return { changed: false };
  const hasMessages = hasOwn(container, "queuedMessages");
  const hasPause = hasOwn(container, "queuePause");
  const hasNext = hasOwn(container, "nextQueuedMessageId");
  if (!hasMessages && !hasPause && !hasNext) {
    return { changed: false };
  }

  q.hasReceivedQueue = true;
  if (hasMessages) {
    q.rawCardsById.clear();
    q.orderedMessageIds = [];
    const rawList = container.queuedMessages;
    if (Array.isArray(rawList)) {
      for (const entry of rawList) {
        if (!isPlainObject(entry)) continue;
        const msgId = typeof entry.messageId === "string"
          ? entry.messageId
          : typeof entry.id === "string"
            ? entry.id
            : "";
        if (!msgId || q.rawCardsById.has(msgId)) continue;
        const card = { ...entry, messageId: msgId } as OrcaQueuedMessageCard;
        q.rawCardsById.set(msgId, card);
        q.orderedMessageIds.push(msgId);
      }
    }
  }
  if (hasPause) {
    q.pausedReason = normalizePauseReason(container.queuePause);
  }
  if (hasNext) {
    q.nextMessageId = typeof container.nextQueuedMessageId === "string"
      ? container.nextQueuedMessageId
      : null;
  }
  if (options.steeringMode) {
    q.steeringMode = options.steeringMode;
  }

  const snapshot = buildServerQueueSnapshot(q, options);
  const json = JSON.stringify(snapshot);
  const changed = json !== q.lastEmittedSnapshotJson;
  q.lastEmittedSnapshotJson = json;
  q.lastSnapshot = snapshot;
  return { changed, snapshot };
}

export function buildServerQueueSnapshot(
  q: OrcaThreadQueueState,
  options: { isRunning: boolean; steeringMode?: "inject" | "queue" },
): ServerQueueSnapshot {
  const effectiveSteering = options.steeringMode ?? q.steeringMode;
  const hint = computeSendActionHint(options.isRunning, effectiveSteering);
  const items: ServerQueuedMessageItem[] = [];
  const limit = Math.min(q.orderedMessageIds.length, MAX_SERVER_QUEUE_ITEMS);
  for (let i = 0; i < limit; i += 1) {
    const id = q.orderedMessageIds[i]!;
    const card = q.rawCardsById.get(id);
    if (!card) continue;
    const attachmentCount = extractCardAttachmentCount(card);
    const rawReason =
      typeof card.returnedReason === "string"
        ? card.returnedReason
        : typeof card.reason === "string"
          ? card.reason
          : typeof card.error === "string"
            ? card.error
            : undefined;
    const returnedReason = rawReason
      ? rawReason.slice(0, MAX_QUEUE_RETURNED_REASON_CHARS)
      : undefined;
    const isReturned = card.state === "returned" || card.returned === true;
    const steers = card.steers === true || card.delivery === "steer";
    const paused = card.paused === true || Boolean(card.pauseReason);
    const editable = isQueuedCardEditable(card);
    items.push({
      messageId: id,
      position: i,
      text: extractCardText(card),
      ...(attachmentCount > 0 ? { attachmentCount } : {}),
      state: isReturned ? "returned" : "waiting",
      ...(steers ? { steers: true } : {}),
      ...(paused ? { paused: true } : {}),
      ...(returnedReason ? { returnedReason } : {}),
      sendActionHint: hint,
      editable,
    });
  }
  return {
    items,
    pausedReason: q.pausedReason,
    nextMessageId: q.nextMessageId,
    ...(effectiveSteering ? { steeringMode: effectiveSteering } : {}),
  };
}

// ---------------------------------------------------------------------------
// Queue mutation & async question execution
// ---------------------------------------------------------------------------

export interface OrcaQueueRpcDeps {
  callRpc: <T = unknown>(method: string, params: Record<string, unknown>, timeoutMs: number) => Promise<T>;
  isRunning: () => boolean;
  getSteeringMode: () => "inject" | "queue" | undefined;
  hostCapabilities?: readonly string[];
}

function assertOrcaQueueMutationResult(
  action: QueueActionOptions["action"],
  rawResult: unknown,
  messageId?: string,
): void {
  if (!isPlainObject(rawResult)) return;
  if (rawResult.ok === false) {
    const refusal = isPlainObject(rawResult.refusal) ? rawResult.refusal : undefined;
    const rawCode = typeof refusal?.code === "string" && refusal.code ? refusal.code : "QUEUE_REFUSED";
    const safeMsg = typeof refusal?.message === "string" && refusal.message
      ? refusal.message.slice(0, 240)
      : `Queue action "${action}" was rejected by host (${rawCode})`;
    const normalizedCode = rawCode.startsWith("QUEUE_") || rawCode.startsWith("agent_session_")
      ? rawCode
      : "QUEUE_REFUSED";
    throw createBridgeError(normalizedCode, safeMsg);
  }
  const value = isPlainObject(rawResult.value) ? rawResult.value : undefined;
  if (!value) return;
  const label = messageId ? `"${messageId}" ` : "";
  if (action === "edit") {
    if (value.status === "changed") {
      throw createBridgeError("QUEUE_EDIT_CONFLICT", `Queued message ${label}was modified elsewhere; refresh and retry`);
    }
    if (value.status === "not-editable") {
      throw createBridgeError("QUEUE_NOT_EDITABLE", `Queued message ${label}cannot be edited`);
    }
    if (value.status === "gone") {
      throw createBridgeError("QUEUE_ITEM_NOT_FOUND", `Queued message ${label}is no longer present in the host queue snapshot`);
    }
  } else if (action === "move") {
    if (value.status === "gone") {
      throw createBridgeError("QUEUE_ITEM_NOT_FOUND", `Queued message ${label}is no longer present in the host queue snapshot`);
    }
    if (value.status === "stale") {
      throw createBridgeError("QUEUE_MOVE_STALE", `Queue order changed while moving ${label}; refresh and retry`);
    }
  } else if (action === "delete") {
    if (value.deleted === false && value.disposition === "dispatched") {
      throw createBridgeError("QUEUE_ITEM_ALREADY_SENT", `Queued message ${label}was already sent`);
    }
  }
}

export async function executeOrcaQueueAction(
  threadId: string,
  queueState: OrcaThreadQueueState,
  options: QueueActionOptions,
  deps: OrcaQueueRpcDeps,
): Promise<QueueActionResult> {
  const { action } = options;
  switch (action) {
    case "send_now": {
      const messageId = options.messageId!;
      const envelope = buildQueuedMessageSendEnvelope(threadId, messageId);
      const res = await deps.callRpc("agentSession.queuedMessageSend", { messageId, envelope }, 10_000);
      assertOrcaQueueMutationResult("send_now", res, messageId);
      return { ok: true, ...(queueState.lastSnapshot ? { serverQueue: queueState.lastSnapshot } : {}) };
    }
    case "delete": {
      const messageId = options.messageId!;
      const envelope = buildQueuedMessageDeleteEnvelope(threadId, messageId);
      const res = await deps.callRpc("agentSession.queuedMessageDelete", { messageId, envelope }, 10_000);
      assertOrcaQueueMutationResult("delete", res, messageId);
      return { ok: true, ...(queueState.lastSnapshot ? { serverQueue: queueState.lastSnapshot } : {}) };
    }
    case "edit": {
      const messageId = options.messageId!;
      const card = queueState.rawCardsById.get(messageId);
      if (!card || !isPlainObject(card.body)) {
        throw createBridgeError(
          "QUEUE_ITEM_NOT_FOUND",
          `Queued message "${messageId}" is no longer present in the host queue snapshot`,
        );
      }
      if (!isQueuedCardEditable(card)) {
        throw createBridgeError(
          "QUEUE_NOT_EDITABLE",
          `Queued message "${messageId}" cannot be edited`,
        );
      }
      const expectedBodyFingerprint = computeExpectedBodyFingerprint(threadId, card.body);
      const allowSkillsEdit =
        deps.hostCapabilities?.includes("agent-session.queued-message-skills-edit.v1") === true;
      // Omit `images` on text edit so Orca automatically preserves existing image-ref blocks.
      const skills = allowSkillsEdit ? extractStrictSkillsForEdit(card.body.skills) : undefined;
      const text = options.text!;
      const fields = {
        messageId,
        expectedBodyFingerprint,
        text,
        ...(skills !== undefined ? { skills } : {}),
      };
      const envelope = buildQueuedMessageUpdateEnvelope(threadId, fields);
      const res = await deps.callRpc("agentSession.queuedMessageUpdate", { ...fields, envelope }, 10_000);
      assertOrcaQueueMutationResult("edit", res, messageId);
      return { ok: true, ...(queueState.lastSnapshot ? { serverQueue: queueState.lastSnapshot } : {}) };
    }
    case "move": {
      const messageId = options.messageId!;
      const hasBefore = options.beforeMessageId !== undefined;
      const hasAfter = options.afterMessageId !== undefined;
      if (hasBefore === hasAfter) {
        throw createBridgeError(
          "INVALID_REQUEST",
          "queuedMessageMove requires strictly one of beforeMessageId or afterMessageId",
        );
      }
      const moveParams = hasBefore
        ? { messageId, beforeMessageId: options.beforeMessageId ?? null }
        : { messageId, afterMessageId: options.afterMessageId! };
      const envelope = buildQueuedMessageMoveEnvelope(threadId, moveParams);
      const res = await deps.callRpc("agentSession.queuedMessageMove", { ...moveParams, envelope }, 10_000);
      assertOrcaQueueMutationResult("move", res, messageId);
      return { ok: true, ...(queueState.lastSnapshot ? { serverQueue: queueState.lastSnapshot } : {}) };
    }
    case "resume": {
      const envelope = buildQueuedMessagesResumeEnvelope(threadId);
      const res = await deps.callRpc("agentSession.queuedMessagesResume", { envelope }, 10_000);
      assertOrcaQueueMutationResult("resume", res);
      return { ok: true, ...(queueState.lastSnapshot ? { serverQueue: queueState.lastSnapshot } : {}) };
    }
  }
}

export function projectAsyncQuestionFromStatus(
  status: OrcaSessionStatusSummary | undefined,
): AsyncQuestionNotice | null {
  if (!status || status.awaitsAnswer !== true) return null;
  if (!isPlainObject(status.awaitsQuestion)) return null;
  const itemId = typeof status.awaitsQuestion.itemId === "string" ? status.awaitsQuestion.itemId : "";
  const rawText = typeof status.awaitsQuestion.text === "string" ? status.awaitsQuestion.text : "";
  if (!itemId || itemId.length > MAX_ASYNC_QUESTION_ITEM_ID_CHARS || !rawText) return null;
  if (status.asyncQuestionsSkippedThrough === itemId) return null;
  const text = rawText.length > MAX_ASYNC_QUESTION_TEXT_CHARS
    ? rawText.slice(0, MAX_ASYNC_QUESTION_TEXT_CHARS)
    : rawText;
  const createdAt = typeof status.awaitsQuestion.createdAt === "number" && Number.isFinite(status.awaitsQuestion.createdAt)
    ? status.awaitsQuestion.createdAt
    : undefined;
  return {
    itemId,
    text,
    nonBlocking: true,
    ...(createdAt !== undefined ? { createdAt } : {}),
  };
}

export async function executeSkipAsyncQuestion(
  threadId: string,
  itemId: string,
  callRpc: <T = unknown>(method: string, params: Record<string, unknown>, timeoutMs: number) => Promise<T>,
  onCleared: () => void,
): Promise<SkipAsyncQuestionResult> {
  // H1 §1.2: agentSession.skipAsyncQuestions does NOT use MutationEnvelope.
  try {
    await callRpc("agentSession.skipAsyncQuestions", { sessionId: threadId, itemId }, 8_000);
  } catch (err) {
    if ((err as { code?: unknown } | null)?.code === "method_not_found") {
      throw createBridgeError("UNSUPPORTED_BY_BACKEND", "Async question skipping is not supported by this host");
    }
    throw err;
  }
  onCleared();
  return { skipped: true, asyncQuestion: null };
}

export function buildOrcaCapabilitiesSnapshot(params: {
  displayName: string;
  protocolSummary: string;
  unpaired: boolean;
  authFailed: boolean;
  disconnectedAt: number | null;
  hardOfflineMs: number;
  hostCapabilities: readonly string[];
  hasAnySteering: boolean;
}): BackendCapabilitiesSnapshot {
  if (params.unpaired) {
    const reason = "Not paired yet";
    return {
      schemaVersion: 1, backendId: "orca", displayName: params.displayName,
      continuityMode: "live_desktop", protocolSummary: params.protocolSummary,
      deleteSemantics: "archive", verificationTier: "contract_verified",
      capabilities: {
        compliantAccess: { level: "native", reason: "Not paired yet — paste an orca://pair code in the console" },
        sessionCrud: { level: "emulated", reason }, turnStreaming: { level: "unsupported", reason },
        losslessSync: { level: "unsupported", reason }, liveDesktopContinuity: { level: "unsupported", reason },
        processTransparency: { level: "unsupported", reason }, structuredDiff: { level: "unsupported", reason },
        permissionApproval: { level: "unsupported", reason }, runtimeControls: { level: "unsupported", reason },
        imageAttachments: { level: "unsupported", reason }, historyPagination: { level: "unsupported", reason },
        commandsAndContext: { level: "unsupported", reason }, workspaceHierarchy: { level: "unsupported", reason },
        crossEngineHandoff: { level: "unsupported" }, providerUsage: { level: "unsupported", reason },
      },
    };
  }
  const hardOffline = params.authFailed || (params.disconnectedAt !== null && Date.now() - params.disconnectedAt >= params.hardOfflineMs);
  const offlineReason = params.authFailed ? "Orca authentication rejected; re-pair in console" : "Orca host unreachable past grace window";
  const hasSessionAttach = params.hostCapabilities.includes("agent-session.attachments.v1") && params.hostCapabilities.includes("agent-session.attachments.phone.v1");
  const hasServerQueue = params.hostCapabilities.includes("agent-session.queued-messages.v2");
  const hasTurnSteering = hasServerQueue || params.hasAnySteering;
  const hasAsyncQuestions = params.hostCapabilities.includes("agent-session.skip-async-questions.v1");
  return {
    schemaVersion: 1, backendId: "orca", displayName: params.displayName,
    continuityMode: "live_desktop", protocolSummary: params.protocolSummary,
    deleteSemantics: "archive", verificationTier: "contract_verified",
    ...(hardOffline ? {} : {
      extensions: {
        workspaceDiff: true,
        resolvedByDevice: true,
        ...(hasServerQueue ? { serverQueue: true } : {}),
        ...(hasTurnSteering ? { turnSteering: true } : {}),
        ...(hasAsyncQuestions ? { asyncQuestions: true } : {}),
      },
    }),
    capabilities: {
      compliantAccess: { level: "native" }, sessionCrud: { level: "emulated", reason: "delete_thread closes tab via agentSession.close" },
      turnStreaming: { level: "native" }, losslessSync: { level: "native" },
      liveDesktopContinuity: hardOffline ? { level: "unsupported", reason: offlineReason } : { level: "native" },
      processTransparency: { level: "native" }, structuredDiff: { level: "native" }, permissionApproval: { level: "native" },
      runtimeControls: { level: "native" }, imageAttachments: { level: hasSessionAttach ? "native" : "emulated" },
      historyPagination: { level: "emulated", reason: "Paginates bounded in-memory timeline" },
      commandsAndContext: { level: "native" }, workspaceHierarchy: { level: "native" },
      crossEngineHandoff: { level: "unsupported" }, providerUsage: { level: "partial" },
    },
  };
}
