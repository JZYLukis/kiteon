import { asRecord } from "@kiteon/bridge-sdk";
import { ClientSubscriber } from "@kiteon/daemon";
import { OrcaCatalogCache } from "./orca-catalog.js";
import {
  broadcastEnginesUpdated,
  broadcastWorkspacesUpdated,
  diffAndBroadcastThreads,
  snapshotThreadDigests,
  snapshotWorkspacesKey,
} from "./orca-events.js";
import { formatOrcaErrorForLog } from "./orca-rpc-helpers.js";
import { BridgedOrcaThread } from "./orca-stream.js";
import { buildSessionConfigSnapshot } from "./orca-translator.js";
import { OrcaSubscriptionHandle, OrcaTransport } from "./orca-transport.js";
import { OrcaSessionOptionsResult, OrcaSessionTabsSnapshot } from "./orca-types.js";

export function handleOrcaTabsStreamEvent(params: {
  ev: unknown;
  catalog: OrcaCatalogCache;
  clients: Set<ClientSubscriber>;
  includeBotHome: boolean;
}): void {
  const { ev, catalog, clients, includeBotHome } = params;
  const rec = asRecord(ev);
  if (!rec) return;
  const prev = snapshotThreadDigests(catalog.listVisibleThreads(includeBotHome));
  const prevWs = snapshotWorkspacesKey(catalog, includeBotHome);
  let changed = false;
  if (Array.isArray(rec.snapshots) && (rec.type === "snapshots" || rec.replaceAll === true || rec.snapshots.length > 0)) {
    catalog.applyTabsSnapshots(rec.snapshots as OrcaSessionTabsSnapshot[], rec.type === "snapshots" || rec.replaceAll === true);
    changed = true;
  } else if (rec.type === "updated" && typeof rec.worktree === "string") {
    if (rec.removed === true) {
      catalog.removeWorktreeTabs(rec.worktree);
    } else {
      catalog.applyTabsSnapshots([rec as unknown as OrcaSessionTabsSnapshot], false);
    }
    changed = true;
  }
  if (!changed) return;
  diffAndBroadcastThreads(clients, prev, catalog.listVisibleThreads(includeBotHome));
  if (snapshotWorkspacesKey(catalog, includeBotHome) !== prevWs) {
    broadcastWorkspacesUpdated(clients, catalog.listProjectsAndWorkspaces(includeBotHome));
  }
}

export async function attachOrcaGlobalSubscriptions(params: {
  transport: OrcaTransport;
  globalSubs: OrcaSubscriptionHandle[];
  catalog: OrcaCatalogCache;
  clients: Set<ClientSubscriber>;
  includeBotHome: boolean;
  onSyncDirectEndpoints: () => void;
  onStatusTouched: (threadId: string) => void;
  onBotsChanged?: (scope: unknown) => void;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}): Promise<void> {
  const { transport, globalSubs, catalog, clients, includeBotHome, onSyncDirectEndpoints, onStatusTouched, onBotsChanged, onLog } = params;
  for (const h of globalSubs.splice(0)) await h.unsubscribe().catch(() => undefined);
  const [clientEv, statusEv, tabsEv] = await Promise.allSettled([
    transport.subscribe(
      "runtime.clientEvents.subscribe",
      {},
      (ev) => {
        const rec = asRecord(ev);
        if (rec?.type === "endpointsChanged") onSyncDirectEndpoints();
        else if (rec?.type === "botsChanged") onBotsChanged?.(rec.scope ?? rec);
      },
      {
        unsubscribeMethod: "runtime.clientEvents.unsubscribe",
        unsubscribeParams: (subscriptionId) => ({ subscriptionId }),
      },
    ),
    transport.subscribe("agentSession.subscribeStatus", {}, (ev) => {
      const prev = snapshotThreadDigests(catalog.listVisibleThreads(includeBotHome));
      for (const tid of catalog.applyStatusEvent(ev)) onStatusTouched(tid);
      diffAndBroadcastThreads(clients, prev, catalog.listVisibleThreads(includeBotHome));
    }),
    transport.subscribe(
      "session.tabs.subscribeAll",
      { scope: "agent-sessions" },
      (ev) => handleOrcaTabsStreamEvent({ ev, catalog, clients, includeBotHome }),
      {
        unsubscribeMethod: "session.tabs.unsubscribeAll",
        unsubscribeParams: (subscriptionId) => ({ subscriptionId }),
      },
    ),
  ]);
  const subs: Array<[string, PromiseSettledResult<OrcaSubscriptionHandle>]> = [
    ["runtime.clientEvents.subscribe", clientEv],
    ["agentSession.subscribeStatus", statusEv],
    ["session.tabs.subscribeAll", tabsEv],
  ];
  for (const [name, settled] of subs) {
    if (settled.status === "fulfilled") {
      globalSubs.push(settled.value);
    } else {
      onLog?.("warn", `Orca global subscription '${name}' failed: ${formatOrcaErrorForLog(settled.reason)}`);
    }
  }
}

export function warmOrcaModelCatalog(params: {
  transport: OrcaTransport;
  catalog: OrcaCatalogCache;
  clients: Set<ClientSubscriber>;
  hostCapabilities: readonly string[];
  defaultEngineId?: string;
  isShuttingDown: () => boolean;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}): void {
  const { transport, catalog, clients, hostCapabilities, defaultEngineId, isShuttingDown, onLog } = params;
  void catalog
    .probeModels(transport, { force: false, hostCapabilities }, onLog)
    .then((updated) => {
      if (isShuttingDown()) return;
      const engines = catalog.listEngines();
      const defId = defaultEngineId && engines.some((e) => e.id === defaultEngineId) ? defaultEngineId : (engines[0]?.id ?? "");
      onLog?.("info", `Orca model catalog warmup done: ${catalog.modelsByAgent.size}/${engines.length} engine(s)`);
      if (updated) broadcastEnginesUpdated(clients, engines, defId);
    })
    .catch(() => undefined);
}

export function applyOrcaSessionOptionsToThread(params: {
  state: BridgedOrcaThread;
  opts: OrcaSessionOptionsResult;
  catalog: OrcaCatalogCache;
  clients: Set<ClientSubscriber>;
  includeBotHome: boolean;
  defaultEngineId?: string;
}): void {
  const { state, opts, catalog, clients, includeBotHome, defaultEngineId } = params;
  const engines = catalog.listEngines();
  const fallbackDef = defaultEngineId && engines.some((e) => e.id === defaultEngineId) ? defaultEngineId : (engines[0]?.id ?? "");
  const agent = catalog.listVisibleThreads(includeBotHome).find((t) => t.threadId === state.threadId)?.activeEngineId ?? fallbackDef;
  if (catalog.backfillModelsFromOptions(agent, opts.models)) {
    const nextEngines = catalog.listEngines();
    const nextDef = defaultEngineId && nextEngines.some((e) => e.id === defaultEngineId) ? defaultEngineId : (nextEngines[0]?.id ?? "");
    broadcastEnginesUpdated(clients, nextEngines, nextDef);
  }
  state.config = buildSessionConfigSnapshot(opts, undefined, catalog.modelsByAgent.get(agent));
  if (opts.steering === "inject" || opts.steering === "queue") state.steeringMode = opts.steering;
}
