import {
  BackendCapabilitiesSnapshot,
  ThreadSummary,
  UsageProviderReport,
  UsageReportSnapshot,
  UsageWindowMetric,
} from "@kiteon/protocol";
import { PaseoDaemonClientLike, ThreadBridgeState } from "./paseo-bridge-types.js";
import { clipStringBounded, parseIsoTimestampMs } from "./translator.js";

function nonEmptyStr(v: unknown): string {
  return typeof v === "string" ? v.trim() : "";
}

function normalizeUsageWindows(
  rawWindows?: Array<{
    id?: string;
    label?: string;
    shortLabel?: string;
    usedPct?: number | null;
    remainingPct?: number | null;
    resetsAt?: string | null;
    tone?: "default" | "ok" | "warning" | "danger";
    durationSeconds?: number | null;
  }>,
): UsageWindowMetric[] {
  if (!Array.isArray(rawWindows)) return [];
  const out: UsageWindowMetric[] = [];
  for (const w of rawWindows) {
    if (out.length >= 12) break;
    if (!w || typeof w !== "object") continue;
    const rawLabel = nonEmptyStr(w.label) || nonEmptyStr(w.shortLabel);
    if (!rawLabel) continue;
    const usedNum =
      typeof w.usedPct === "number" && Number.isFinite(w.usedPct) ? Math.min(100, Math.max(0, w.usedPct)) : undefined;
    const remNum =
      typeof w.remainingPct === "number" && Number.isFinite(w.remainingPct)
        ? Math.min(100, Math.max(0, w.remainingPct))
        : undefined;
    const usedPercent =
      usedNum !== undefined
        ? Math.round(usedNum * 10) / 10
        : remNum !== undefined
          ? Math.round((100 - remNum) * 10) / 10
          : undefined;
    const remainingPercent =
      remNum !== undefined
        ? Math.round(remNum * 10) / 10
        : usedNum !== undefined
          ? Math.round((100 - usedNum) * 10) / 10
          : undefined;
    if (usedPercent === undefined && remainingPercent === undefined) continue;
    const tone = w.tone === "ok" || w.tone === "warning" || w.tone === "danger" ? w.tone : "default";
    const winId = nonEmptyStr(w.id) || `win_${out.length}`;
    const resetsAt = nonEmptyStr(w.resetsAt);
    // Window length lets the client tell 5h / weekly / monthly bars apart; only whole positive seconds pass.
    const durationSeconds =
      typeof w.durationSeconds === "number" && Number.isFinite(w.durationSeconds) && w.durationSeconds > 0
        ? Math.round(w.durationSeconds)
        : undefined;
    out.push({
      id: clipStringBounded(winId, 64),
      label: clipStringBounded(rawLabel, 80),
      ...(usedPercent !== undefined ? { usedPercent } : {}),
      ...(remainingPercent !== undefined ? { remainingPercent } : {}),
      ...(resetsAt ? { resetsAt: clipStringBounded(resetsAt, 64) } : {}),
      tone,
      ...(durationSeconds !== undefined ? { durationSeconds } : {}),
    });
  }
  return out;
}

function normalizeUsageNotes(
  balances?: Array<{
    label?: string;
    used?: number | null;
    remaining?: number | null;
    limit?: number | null;
    unit?: string;
  }>,
  details?: Array<{ label?: string; value?: string }>,
): string[] {
  const notes: string[] = [];
  if (Array.isArray(balances)) {
    for (const b of balances) {
      if (notes.length >= 6 || !b || typeof b !== "object") break;
      const label = nonEmptyStr(b.label);
      const unit = nonEmptyStr(b.unit);
      const fmt = (v: number): string =>
        unit === "usd" ? `$${v.toFixed(2)}` : `${Math.round(v * 10) / 10}${unit ? ` ${unit}` : ""}`;
      if (typeof b.remaining === "number" && Number.isFinite(b.remaining)) {
        const limitPart =
          typeof b.limit === "number" && Number.isFinite(b.limit) && b.limit > 0 ? ` / ${fmt(b.limit)}` : "";
        notes.push(clipStringBounded(`${label ? `${label}: ` : ""}${fmt(b.remaining)}${limitPart}`, 120));
      } else if (typeof b.used === "number" && Number.isFinite(b.used)) {
        const limitPart =
          typeof b.limit === "number" && Number.isFinite(b.limit) && b.limit > 0 ? ` / ${fmt(b.limit)}` : "";
        notes.push(clipStringBounded(`${label ? `${label}: ` : ""}${fmt(b.used)}${limitPart}`, 120));
      }
    }
  }
  if (Array.isArray(details)) {
    for (const d of details) {
      if (notes.length >= 6 || !d || typeof d !== "object") break;
      const dLabel = nonEmptyStr(d.label);
      const dVal = nonEmptyStr(d.value);
      if (dLabel && dVal) {
        notes.push(clipStringBounded(`${dLabel}: ${dVal}`, 120));
      }
    }
  }
  return notes;
}

export async function buildPaseoUsageReport(params: {
  client: PaseoDaemonClientLike;
  threads: Iterable<ThreadBridgeState>;
  totalThreads: number;
  summaryFor: (state: ThreadBridgeState) => ThreadSummary;
  forceRefresh?: boolean;
}): Promise<{ snapshot: UsageReportSnapshot; usageRpcSucceeded: boolean }> {
  const now = Date.now();
  let activeThreads = 0;
  const byEngine = Object.create(null) as Record<string, number>;
  for (const state of params.threads) {
    const summary = params.summaryFor(state);
    if (summary.status === "running" || summary.status === "waiting_permission") {
      activeThreads += 1;
    }
    const eng = (summary.activeEngineId || "paseo").trim() || "paseo";
    byEngine[eng] = (byEngine[eng] ?? 0) + 1;
  }
  const localSummary = {
    activeThreads,
    totalThreads: params.totalThreads,
    byEngine: { ...byEngine },
  };

  const providers: UsageProviderReport[] = [];
  const seenIds = new Set<string>();
  let usageRpcSucceeded = false;

  if (typeof params.client.listUsageReports === "function") {
    try {
      const res = await params.client.listUsageReports({ forceRefresh: Boolean(params.forceRefresh) });
      usageRpcSucceeded = true;
      const rawReports = Array.isArray(res?.reports) ? res.reports : [];
      for (const entry of rawReports) {
        if (providers.length >= 32) break;
        try {
          if (!entry || typeof entry !== "object" || !entry.report || typeof entry.report !== "object") continue;
          const rawId = nonEmptyStr(entry.id) || nonEmptyStr(entry.sourceId) || `usage_${providers.length}`;
          const id = clipStringBounded(rawId, 96);
          if (!id || seenIds.has(id)) continue;
          seenIds.add(id);
          const providerId = clipStringBounded(nonEmptyStr(entry.sourceId) || id, 64);
          const displayName = clipStringBounded(nonEmptyStr(entry.sourceLabel) || providerId, 96);
          const rep = entry.report;
          const status = rep.status === "available" || rep.status === "error" ? rep.status : "unavailable";
          const windows = status === "available" ? normalizeUsageWindows(rep.windows) : [];
          const notes = status === "available" ? normalizeUsageNotes(rep.balances, rep.details) : [];
          let errMsg: string | undefined;
          const repErr = nonEmptyStr(rep.error);
          if (status === "error" && repErr) {
            errMsg = clipStringBounded(repErr, 160);
          } else if (status === "unavailable" && rep.problem && typeof rep.problem === "object") {
            const probDetail = nonEmptyStr(rep.problem.detail);
            if (rep.problem.kind === "expired") errMsg = "Session credentials expired";
            else if (rep.problem.kind === "rejected") errMsg = `Rejected (${rep.problem.status ?? "auth"})`;
            else if (probDetail) {
              errMsg = clipStringBounded(probDetail, 160);
            }
          }
          const entryFetchedAt = typeof entry.fetchedAt === "string" ? parseIsoTimestampMs(entry.fetchedAt) : undefined;
          const planLabel = nonEmptyStr(rep.planLabel);
          const accountLabel =
            entry.account && typeof entry.account === "object" ? nonEmptyStr(entry.account.label) : "";
          providers.push({
            id,
            providerId,
            displayName,
            ...(planLabel ? { planLabel: clipStringBounded(planLabel, 64) } : {}),
            ...(accountLabel ? { accountLabel: clipStringBounded(accountLabel, 64) } : {}),
            status,
            windows,
            ...(notes.length > 0 ? { notes } : {}),
            ...(errMsg ? { error: errMsg } : {}),
            ...(entryFetchedAt ? { fetchedAt: entryFetchedAt } : {}),
          });
        } catch {
          // Skip malformed report entry without discarding sibling providers
        }
      }
    } catch {
      // Fall through to legacy listProviderUsage() on older Paseo daemons
    }
  }

  if (providers.length === 0 && typeof params.client.listProviderUsage === "function") {
    try {
      const res = await params.client.listProviderUsage();
      usageRpcSucceeded = true;
      const rawProviders = Array.isArray(res?.providers) ? res.providers : [];
      for (const p of rawProviders) {
        if (providers.length >= 32) break;
        try {
          if (!p || typeof p !== "object") continue;
          const providerId = clipStringBounded(nonEmptyStr(p.providerId) || `provider_${providers.length}`, 64);
          if (!providerId || seenIds.has(providerId)) continue;
          seenIds.add(providerId);
          const displayName = clipStringBounded(nonEmptyStr(p.displayName) || providerId, 96);
          const status = p.status === "available" || p.status === "error" ? p.status : "unavailable";
          const windows = normalizeUsageWindows(p.windows);
          const notes = normalizeUsageNotes(p.balances, p.details);
          const entryFetchedAt = typeof p.fetchedAt === "string" ? parseIsoTimestampMs(p.fetchedAt) : undefined;
          const planLabel = nonEmptyStr(p.planLabel);
          const accountLabel = nonEmptyStr(p.sourceLabel);
          const errStr = nonEmptyStr(p.error);
          providers.push({
            id: providerId,
            providerId,
            displayName,
            ...(planLabel ? { planLabel: clipStringBounded(planLabel, 64) } : {}),
            ...(accountLabel ? { accountLabel: clipStringBounded(accountLabel, 64) } : {}),
            status,
            windows,
            ...(notes.length > 0 ? { notes } : {}),
            ...(errStr ? { error: clipStringBounded(errStr, 160) } : {}),
            ...(entryFetchedAt ? { fetchedAt: entryFetchedAt } : {}),
          });
        } catch {
          // Skip malformed legacy provider entry
        }
      }
    } catch {
      // Best-effort: return localSummary when Paseo host does not expose provider usage
    }
  }

  return {
    snapshot: {
      fetchedAt: now,
      source: "paseo",
      providers,
      localSummary,
    },
    usageRpcSucceeded,
  };
}

export function buildPaseoCapabilitiesSnapshot(flags: {
  commandsSupported: boolean;
  workspaceSupportDetected: boolean;
  providerUsageSupport: "native" | "partial";
}): BackendCapabilitiesSnapshot {
  return {
    schemaVersion: 1,
    backendId: "paseo",
    displayName: "Paseo Desktop Bridge",
    continuityMode: "live_desktop",
    protocolSummary: "Official Apache-2.0 @getpaseo/client over loopback WebSocket",
    deleteSemantics: "archive",
    verificationTier: "gate0_verified",
    capabilities: {
      compliantAccess: { level: "native" },
      sessionCrud: {
        level: "emulated",
        reason: "Mobile delete maps to reversible Paseo archiveAgent to protect active desktop sessions.",
      },
      turnStreaming: { level: "native" },
      losslessSync: {
        level: "emulated",
        reason: "Process-lifetime monotonic seq with syncEpoch full resync on bridge restart.",
      },
      liveDesktopContinuity: { level: "native" },
      processTransparency: { level: "native" },
      structuredDiff: { level: "native" },
      permissionApproval: {
        level: "native",
        reason:
          "Tool approvals and structured question/plan/mode cards stay synchronized bidirectionally with desktop.",
      },
      runtimeControls: { level: "native" },
      imageAttachments: { level: "native" },
      historyPagination: { level: "native" },
      commandsAndContext: flags.commandsSupported
        ? { level: "native" }
        : {
            level: "partial",
            reason: "Reports context usage when emitted by Paseo; connected host does not expose slash commands.",
          },
      workspaceHierarchy: flags.workspaceSupportDetected
        ? { level: "native" }
        : {
            level: "unsupported",
            reason: "Connected Paseo host does not expose workspace directory endpoints.",
          },
      crossEngineHandoff: {
        level: "partial",
        reason:
          "Same-provider model switching is supported; cross-provider handoff inside one session is not supported by Paseo.",
      },
      providerUsage:
        flags.providerUsageSupport === "native"
          ? { level: "native" }
          : {
              level: "partial",
              reason:
                "Reports local bridge activity summary; connected Paseo host does not expose upstream quota reports.",
            },
    },
  };
}
