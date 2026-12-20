import { asRecord, asString } from "@kiteon/bridge-sdk";
import { UsageProviderReport } from "@kiteon/protocol";
import { parseOrcaUsageWindows } from "./orca-catalog-helpers.js";
import { formatOrcaErrorForLog, OrcaTransportError } from "./orca-rpc-helpers.js";
import { OrcaTransport } from "./orca-transport.js";
import { OrcaModelCatalogResult } from "./orca-types.js";

export async function fetchOrcaAgentModelCatalog(
  transport: OrcaTransport,
  agent: string,
  opts: { forceSingle: boolean; hostSupportsSavedOnly: boolean },
): Promise<OrcaModelCatalogResult | undefined> {
  if (opts.forceSingle) {
    return transport.call<OrcaModelCatalogResult>(
      "agentSession.modelCatalog",
      { agent, waitForListing: true },
      { timeoutMs: 15_000 },
    );
  }
  if (opts.hostSupportsSavedOnly) {
    return transport.call<OrcaModelCatalogResult>(
      "agentSession.modelCatalog",
      { agent, savedOnly: true },
      { timeoutMs: 8_000 },
    );
  }
  try {
    return await transport.call<OrcaModelCatalogResult>(
      "agentSession.modelCatalog",
      { agent, savedOnly: true },
      { timeoutMs: 8_000 },
    );
  } catch (err) {
    if (err instanceof OrcaTransportError && (err.code === "invalid_params" || err.code === "unsupported")) {
      return transport.call<OrcaModelCatalogResult>(
        "agentSession.modelCatalog",
        { agent, waitForListing: false },
        { timeoutMs: 8_000 },
      );
    }
    throw err;
  }
}

export async function fetchOrcaAccountUsageReports(
  transport: OrcaTransport,
  targets: ReadonlyArray<{ provider: string; sessionId: string }>,
): Promise<UsageProviderReport[]> {
  const settled = await Promise.allSettled(
    targets.map(async ({ provider, sessionId }): Promise<UsageProviderReport> => {
      try {
        const res = await transport.call<Record<string, unknown>>(
          "agentSession.accountUsage",
          { sessionId },
          { timeoutMs: 10_000 },
        );
        const windows = parseOrcaUsageWindows(provider, res);
        const rawStatus = asString(res?.status);
        const reportStatus: UsageProviderReport["status"] =
          rawStatus === "unsupported"
            ? "unavailable"
            : rawStatus === "failed"
              ? "error"
              : "available";
        return {
          id: provider,
          providerId: provider,
          displayName: provider,
          status: reportStatus,
          windows,
          fetchedAt: Date.now(),
        };
      } catch (err) {
        return {
          id: provider,
          providerId: provider,
          displayName: provider,
          status: "error",
          windows: [],
          error: err instanceof Error ? err.message : String(err),
          fetchedAt: Date.now(),
        };
      }
    }),
  );
  return settled
    .filter((r): r is PromiseFulfilledResult<UsageProviderReport> => r.status === "fulfilled")
    .map((r) => r.value);
}

export function selectMatchingOrcaDirectEndpoint(
  currentEndpoint: string,
  candidates: readonly string[],
): string | null {
  let currentUrl: URL;
  try {
    currentUrl = new URL(currentEndpoint);
  } catch {
    return null;
  }
  const currentHost = currentUrl.hostname.toLowerCase();
  // Only update persisted endpoint on same-host AND same-protocol port change;
  // never hijack LAN pairing to 127.0.0.1 or downgrade wss:// to ws://.
  const match = candidates.find((u) => {
    try {
      const parsed = new URL(u);
      return parsed.protocol === currentUrl.protocol && parsed.hostname.toLowerCase() === currentHost;
    } catch {
      return false;
    }
  });
  return match && match !== currentEndpoint ? match : null;
}

export async function fetchOrcaDirectEndpoints(
  transport: OrcaTransport,
  onLog?: (level: "info" | "warn" | "error", message: string) => void,
): Promise<string[]> {
  try {
    const res = await transport.call<{ endpoints?: unknown[] }>(
      "pairing.getDirectEndpoints",
      {},
      { timeoutMs: 4_000 },
    );
    if (!Array.isArray(res?.endpoints)) return [];
    const urls: string[] = [];
    for (const entry of res.endpoints) {
      if (typeof entry === "string" && entry.trim()) {
        urls.push(entry.trim());
      } else {
        const rec = asRecord(entry);
        const u = asString(rec?.url) ?? asString(rec?.endpoint);
        if (u) urls.push(u);
      }
    }
    return urls;
  } catch (err) {
    // Expected `forbidden` on mobile-scoped pairings; stay quiet to avoid log noise.
    if (!(err instanceof OrcaTransportError && err.code === "forbidden")) {
      onLog?.("warn", `Orca pairing.getDirectEndpoints failed: ${formatOrcaErrorForLog(err)}`);
    }
    return [];
  }
}
