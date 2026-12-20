import { asNumber, asRecord, asString } from "@kiteon/bridge-sdk";
import {
  sanitizeWorkspaceReviewUrl,
  UsageWindowMetric,
  WorkspaceReviewBadge,
  WorkspaceReviewChecks,
  WorkspaceReviewState,
} from "@kiteon/protocol";
import { cleanOrcaPromptTitle } from "./orca-orchestration-filter.js";
import { OrcaAgentRowMeta, OrcaSessionTab, OrcaWorktreeRecord } from "./orca-types.js";

function mapReviewState(raw: string | undefined): WorkspaceReviewState {
  const s = (raw ?? "").toLowerCase();
  if (s === "open" || s === "draft" || s === "merged" || s === "closed") return s;
  return "unknown";
}

function mapReviewChecks(raw: string | undefined): WorkspaceReviewChecks | undefined {
  const s = (raw ?? "").toLowerCase();
  if (s === "passing" || s === "success" || s === "passed") return "passing";
  if (s === "failing" || s === "failure" || s === "failed" || s === "error") return "failing";
  if (s === "pending" || s === "running" || s === "in_progress") return "pending";
  return undefined;
}

export function isPositiveInt(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value > 0;
}

export function buildReviewBadge(wt: OrcaWorktreeRecord): WorkspaceReviewBadge | undefined {
  if (wt.linkedPR && isPositiveInt(wt.linkedPR.number)) {
    const checks = mapReviewChecks(wt.linkedPR.checksStatus);
    const url = sanitizeWorkspaceReviewUrl(wt.linkedPR.url);
    return {
      kind: "pr",
      number: wt.linkedPR.number,
      state: mapReviewState(wt.linkedPR.state),
      ...(checks ? { checks } : {}),
      ...(url ? { url } : {}),
    };
  }
  if (isPositiveInt(wt.linkedGitLabMR)) {
    return { kind: "mr", number: wt.linkedGitLabMR, state: "unknown" };
  }
  return undefined;
}

export function extractLatestPromptTitle(prompt: unknown): string | undefined {
  if (typeof prompt === "string") {
    return cleanOrcaPromptTitle(prompt);
  }
  const rec = asRecord(prompt);
  if (!rec) return undefined;
  const raw = asString(rec.text) ?? asString(rec.title) ?? asString(rec.summary);
  return raw ? cleanOrcaPromptTitle(raw) : undefined;
}

const STRUCTURED_PANE_PREFIX = "structured-agent-session-";
const ORCA_SESSION_ADDRESS_PREFIX = "orca_session_id:";

function extractSessionIdFromAgentField(value: string): string | undefined {
  const trimmed = value.trim();
  if (!trimmed) return undefined;
  if (trimmed.startsWith(STRUCTURED_PANE_PREFIX)) {
    const lastColon = trimmed.lastIndexOf(":");
    if (lastColon > STRUCTURED_PANE_PREFIX.length) {
      return trimmed.slice(STRUCTURED_PANE_PREFIX.length, lastColon) || undefined;
    }
    return trimmed.slice(STRUCTURED_PANE_PREFIX.length) || undefined;
  }
  if (trimmed.startsWith(ORCA_SESSION_ADDRESS_PREFIX)) {
    return trimmed.slice(ORCA_SESSION_ADDRESS_PREFIX.length) || undefined;
  }
  if (trimmed.startsWith("agent-session:")) {
    return trimmed.slice("agent-session:".length) || undefined;
  }
  return trimmed;
}

export function extractWorktreeAgentMetaEntries(rawAgents: unknown): Array<[string, OrcaAgentRowMeta]> {
  if (!Array.isArray(rawAgents)) return [];
  const out: Array<[string, OrcaAgentRowMeta]> = [];
  for (const raw of rawAgents) {
    const rec = asRecord(raw);
    if (!rec) continue;
    const activity = asRecord(rec.activity);
    const meta: OrcaAgentRowMeta = {
      ...(typeof rec.parentPaneKey === "string" || rec.parentPaneKey === null
        ? { parentPaneKey: rec.parentPaneKey as string | null }
        : {}),
      ...(typeof activity?.listed === "boolean" ? { listed: activity.listed } : {}),
      ...(asString(activity?.childOf) ? { childOf: asString(activity?.childOf) } : {}),
      ...(typeof activity?.foldedChild === "boolean" ? { foldedChild: activity.foldedChild } : {}),
      ...(asString(activity?.title) ? { verdictTitle: asString(activity?.title) } : {}),
    };
    const keys = new Set<string>();
    const paneKey = asString(rec.paneKey);
    if (paneKey) {
      const sid = extractSessionIdFromAgentField(paneKey);
      if (sid) keys.add(sid);
    }
    const address = asString(rec.address);
    if (address) {
      const sid = extractSessionIdFromAgentField(address);
      if (sid) keys.add(sid);
    }
    const orcaSid = asString(rec.orcaSessionId);
    if (orcaSid) {
      const sid = extractSessionIdFromAgentField(orcaSid);
      if (sid) keys.add(sid);
    }
    for (const k of keys) {
      if (k) out.push([k, meta]);
    }
  }
  return out;
}

export function extractOrcaTabId(tab: OrcaSessionTab | Record<string, unknown>): string | undefined {
  const rec = tab as Record<string, unknown>;
  return asString(rec.id) ?? asString(rec.tabId);
}

export function extractOrcaTabType(tab: OrcaSessionTab | Record<string, unknown>): string | undefined {
  const rec = tab as Record<string, unknown>;
  return asString(rec.type) ?? asString(rec.kind);
}

export function extractOrcaTabSessionId(tab: OrcaSessionTab | Record<string, unknown>): string | undefined {
  const rec = tab as Record<string, unknown>;
  const tabType = extractOrcaTabType(rec);
  const direct = asString(rec.sessionId);
  if (direct) return direct;
  if (tabType === "agent-session") {
    const fallback = asString(rec.tabId) ?? asString(rec.id);
    if (!fallback) return undefined;
    return fallback.startsWith("agent-session:") ? fallback.slice("agent-session:".length) || undefined : fallback;
  }
  return undefined;
}

export function extractOrcaTabUpdatedAt(tab: OrcaSessionTab | Record<string, unknown>): number | undefined {
  const rec = tab as Record<string, unknown>;
  const raw = asNumber(asRecord(rec.chatStatus)?.updatedAt) ?? asNumber(rec.updatedAt);
  return raw !== undefined ? Math.trunc(raw) : undefined;
}

export function isOrcaTabPinned(tab: OrcaSessionTab | Record<string, unknown>): boolean {
  const rec = tab as Record<string, unknown>;
  return rec.isPinned === true || rec.pinned === true;
}

function normalizeUsageWindow(
  provider: string,
  raw: Record<string, unknown>,
  fallbackId: string,
  fallbackLabel: string,
): UsageWindowMetric {
  const usedPercent = asNumber(raw.usedPercent) ?? asNumber(raw.usedPercentage) ?? asNumber(raw.utilization);
  const remainingPercent = asNumber(raw.remainingPercent) ?? asNumber(raw.remainingPercentage);
  const rawReset = raw.resetsAt ?? raw.resetAt;
  const resetsAt =
    typeof rawReset === "string" && rawReset.trim().length > 0
      ? rawReset.trim()
      : typeof rawReset === "number" && Number.isFinite(rawReset)
        ? new Date(rawReset).toISOString()
        : undefined;
  return {
    id: asString(raw.id) ?? asString(raw.key) ?? `${provider}_${fallbackId}`,
    label: asString(raw.label) ?? asString(raw.name) ?? asString(raw.window) ?? fallbackLabel,
    ...(usedPercent !== undefined ? { usedPercent } : {}),
    ...(remainingPercent !== undefined ? { remainingPercent } : {}),
    ...(resetsAt ? { resetsAt } : {}),
  };
}

export function parseOrcaUsageWindows(provider: string, res: unknown): UsageWindowMetric[] {
  const rec = asRecord(res);
  if (!rec) return [];
  if (Array.isArray(rec.windows)) {
    return rec.windows
      .map((w) => asRecord(w))
      .filter((w): w is Record<string, unknown> => Boolean(w))
      .map((w, idx) => normalizeUsageWindow(provider, w, String(idx), `Window ${idx + 1}`));
  }
  if (Array.isArray(rec.rateLimits)) {
    return rec.rateLimits
      .map((w) => asRecord(w))
      .filter((w): w is Record<string, unknown> => Boolean(w))
      .map((w, idx) => normalizeUsageWindow(provider, w, String(idx), `Limit ${idx + 1}`));
  }
  const rlRec = asRecord(rec.rateLimits);
  if (rlRec) {
    const out: UsageWindowMetric[] = [];
    for (const [key, val] of Object.entries(rlRec)) {
      const entry = asRecord(val);
      if (!entry) continue;
      out.push(normalizeUsageWindow(provider, entry, key, key));
    }
    return out;
  }
  return [];
}
