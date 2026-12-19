import { asRecord, asString } from "@kiteon/bridge-sdk";
import {
  EngineDescriptor,
  ProjectDescriptor,
  ThreadSummary,
  UsageProviderReport,
  WorkspaceDescriptor,
} from "@kiteon/protocol";
import { OrcaTransport } from "./orca-transport.js";
import {
  OrcaFolderWorkspaceRecord,
  OrcaModelCatalogResult,
  OrcaModelOption,
  OrcaProjectRecord,
  OrcaRegisteredAgent,
  OrcaRepoRecord,
  OrcaSessionStatusSummary,
  OrcaSessionTab,
  OrcaSessionTabsSnapshot,
  OrcaWorktreeRecord,
} from "./orca-types.js";

const DEFAULT_USAGE_PROVIDERS = ["codex", "claude", "antigravity"] as const;

export interface OrcaCatalogSnapshot {
  agents: OrcaRegisteredAgent[];
  modelsByAgent: Map<string, OrcaModelOption[]>;
  projects: OrcaProjectRecord[];
  repos: OrcaRepoRecord[];
  worktrees: OrcaWorktreeRecord[];
  folders: OrcaFolderWorkspaceRecord[];
  tabsByWorktree: Map<string, OrcaSessionTab[]>;
  statusBySessionId: Map<string, OrcaSessionStatusSummary>;
  usageProviders: UsageProviderReport[];
  usageFetchedAt: number;
}

/**
 * SWR catalog and projection cache for Orca.
 *
 * H2 §1 invariant: `session.tabs.listAll` / `subscribeAll` (`tabsByWorktree`)
 * is the SOLE authority for visible thread membership. `statusBySessionId`
 * (from `agentSession.subscribeStatus`) only overlays runtime status/title/preview
 * and NEVER resurrects a closed session.
 */
export class OrcaCatalogCache {
  readonly agents = new Map<string, OrcaRegisteredAgent>();
  readonly modelsByAgent = new Map<string, OrcaModelOption[]>();
  readonly projects = new Map<string, OrcaProjectRecord>();
  readonly repos = new Map<string, OrcaRepoRecord>();
  readonly worktrees = new Map<string, OrcaWorktreeRecord>();
  readonly folders = new Map<string, OrcaFolderWorkspaceRecord>();
  readonly tabsByWorktree = new Map<string, OrcaSessionTab[]>();
  readonly statusBySessionId = new Map<string, OrcaSessionStatusSummary>();
  readonly tabRefBySessionId = new Map<string, { worktree: string; tabId: string }>();

  private usageProviders: UsageProviderReport[] = [];
  private usageFetchedAt = 0;
  private usageRefreshInFlight = false;
  private modelsFetchedAt = 0;
  private modelsRefreshInFlight = false;

  clearAll(): void {
    this.agents.clear();
    this.modelsByAgent.clear();
    this.projects.clear();
    this.repos.clear();
    this.worktrees.clear();
    this.folders.clear();
    this.tabsByWorktree.clear();
    this.statusBySessionId.clear();
    this.tabRefBySessionId.clear();
  }

  async refreshLightweight(transport: OrcaTransport): Promise<void> {
    const [agentsRes, projectsRes, reposRes, worktreesRes, foldersRes, tabsRes] =
      await Promise.allSettled([
        transport.call<{ agents?: OrcaRegisteredAgent[] }>("agentSession.agents", {}, { timeoutMs: 4_000 }),
        transport.call<unknown>("project.list", {}, { timeoutMs: 4_000 }),
        transport.call<unknown>("repo.list", {}, { timeoutMs: 4_000 }),
        transport.call<{ worktrees?: unknown[] }>("worktree.ps", {}, { timeoutMs: 4_000 }),
        transport.call<{ folderWorkspaces?: OrcaFolderWorkspaceRecord[] }>(
          "folderWorkspace.list",
          {},
          { timeoutMs: 4_000 },
        ),
        transport.call<{ snapshots?: OrcaSessionTabsSnapshot[] }>(
          "session.tabs.listAll",
          {},
          { timeoutMs: 4_000 },
        ),
      ]);

    if (agentsRes.status === "fulfilled" && Array.isArray(agentsRes.value?.agents)) {
      this.agents.clear();
      for (const a of agentsRes.value.agents) {
        if (a && typeof a.agent === "string" && a.agent) {
          this.agents.set(a.agent, a);
        }
      }
    }

    if (projectsRes.status === "fulfilled") {
      const list = Array.isArray(projectsRes.value)
        ? projectsRes.value
        : asRecord(projectsRes.value)?.projects;
      if (Array.isArray(list)) {
        this.projects.clear();
        for (const entry of list) {
          const rec = asRecord(entry);
          const id = asString(rec?.id);
          if (!id) continue;
          this.projects.set(id, {
            id,
            displayName: asString(rec?.displayName) ?? id,
            sourceRepoIds: Array.isArray(rec?.sourceRepoIds)
              ? rec.sourceRepoIds.filter((s): s is string => typeof s === "string")
              : [],
          });
        }
      }
    }

    if (reposRes.status === "fulfilled") {
      const list = Array.isArray(reposRes.value)
        ? reposRes.value
        : asRecord(reposRes.value)?.repos;
      if (Array.isArray(list)) {
        this.repos.clear();
        for (const entry of list) {
          const rec = asRecord(entry);
          const id = asString(rec?.id);
          if (!id) continue;
          this.repos.set(id, {
            id,
            path: asString(rec?.path) ?? "",
            displayName: asString(rec?.displayName) ?? id,
          });
        }
      }
    }

    if (worktreesRes.status === "fulfilled" && Array.isArray(worktreesRes.value?.worktrees)) {
      this.worktrees.clear();
      for (const entry of worktreesRes.value.worktrees) {
        const rec = asRecord(entry);
        const id = asString(rec?.id);
        if (!id) continue;
        this.worktrees.set(id, {
          id,
          path: asString(rec?.path) ?? "",
          ...(asString(rec?.repoId) ? { repoId: asString(rec?.repoId) } : {}),
          ...(asString(rec?.projectId) ? { projectId: asString(rec?.projectId) } : {}),
          ...(asString(rec?.displayName) ? { displayName: asString(rec?.displayName) } : {}),
          ...(asString(rec?.branch) ? { branch: asString(rec?.branch) } : {}),
          isArchived: rec?.isArchived === true,
          botHome: rec?.botHome === true,
          pinned: rec?.pinned === true,
          ...(typeof rec?.updatedAt === "number" ? { updatedAt: rec.updatedAt } : {}),
          ...(typeof rec?.createdAt === "number" ? { createdAt: rec.createdAt } : {}),
        });
      }
    }

    if (foldersRes.status === "fulfilled" && Array.isArray(foldersRes.value?.folderWorkspaces)) {
      this.folders.clear();
      for (const f of foldersRes.value.folderWorkspaces) {
        if (!f || typeof f.id !== "string") continue;
        this.folders.set(f.id, f);
      }
    }

    if (tabsRes.status === "fulfilled" && Array.isArray(tabsRes.value?.snapshots)) {
      this.applyTabsSnapshots(tabsRes.value.snapshots, true);
    }
  }

  applyTabsSnapshots(snapshots: readonly OrcaSessionTabsSnapshot[], replaceAll: boolean): void {
    if (replaceAll) {
      this.tabsByWorktree.clear();
      this.tabRefBySessionId.clear();
    }
    for (const snap of snapshots) {
      if (!snap || typeof snap.worktree !== "string") continue;
      const normKey = snap.worktree.startsWith("id:") ? snap.worktree.slice(3) : snap.worktree;
      if (!replaceAll) {
        for (const [sid, ref] of Array.from(this.tabRefBySessionId.entries())) {
          const refNorm = ref.worktree.startsWith("id:") ? ref.worktree.slice(3) : ref.worktree;
          if (refNorm === normKey) this.tabRefBySessionId.delete(sid);
        }
      }
      const tabs = Array.isArray(snap.tabs) ? snap.tabs : [];
      this.tabsByWorktree.set(normKey, tabs);
      for (const tab of tabs) {
        const sid = tab.sessionId ?? (tab.kind === "agent-session" ? tab.tabId : undefined);
        if (sid) {
          this.tabRefBySessionId.set(sid, { worktree: snap.worktree, tabId: tab.tabId });
        }
      }
    }
  }

  applyStatusEvent(event: unknown): void {
    const rec = asRecord(event);
    if (!rec) return;
    if (rec.type === "removed" && Array.isArray(rec.sessionIds)) {
      for (const id of rec.sessionIds) {
        if (typeof id === "string") this.statusBySessionId.delete(id);
      }
      return;
    }
    const sessions = Array.isArray(rec.sessions)
      ? rec.sessions
      : rec.session
        ? [rec.session]
        : typeof rec.sessionId === "string"
          ? [rec]
          : [];
    for (const entry of sessions) {
      const s = asRecord(entry);
      const sessionId = asString(s?.sessionId);
      if (!sessionId) continue;
      this.statusBySessionId.set(sessionId, s as unknown as OrcaSessionStatusSummary);
    }
  }

  removeSessionLocally(sessionId: string): void {
    this.statusBySessionId.delete(sessionId);
    const ref = this.tabRefBySessionId.get(sessionId);
    this.tabRefBySessionId.delete(sessionId);
    if (ref) {
      const normKey = ref.worktree.startsWith("id:") ? ref.worktree.slice(3) : ref.worktree;
      const existing = this.tabsByWorktree.get(normKey);
      if (existing) {
        this.tabsByWorktree.set(
          normKey,
          existing.filter((t) => (t.sessionId ?? t.tabId) !== sessionId),
        );
      }
    }
  }

  listEngines(): EngineDescriptor[] {
    const out: EngineDescriptor[] = [];
    for (const agent of this.agents.values()) {
      const models = this.modelsByAgent.get(agent.agent) ?? [];
      out.push({
        id: agent.agent,
        name: agent.agent,
        models: models.map((m) => ({
          value: m.id,
          name: m.label || m.id,
          ...(m.description ? { description: m.description } : {}),
        })),
        defaultModelId: models.find((m) => m.isDefault)?.id ?? models[0]?.id,
      });
    }
    return out;
  }

  async probeModels(
    transport: OrcaTransport,
    options?: { engineId?: string; force?: boolean },
  ): Promise<void> {
    if (!options?.force && this.modelsRefreshInFlight) return;
    if (!options?.force && Date.now() - this.modelsFetchedAt < 30_000 && this.modelsByAgent.size > 0) {
      return;
    }
    this.modelsRefreshInFlight = true;
    try {
      const targets = options?.engineId
        ? [options.engineId]
        : Array.from(this.agents.keys());
      await Promise.allSettled(
        targets.map(async (agent) => {
          const res = await transport.call<OrcaModelCatalogResult>(
            "agentSession.modelCatalog",
            { agent, waitForListing: false },
            { timeoutMs: 5_000 },
          );
          if (res && res.origin !== "unknown" && Array.isArray(res.models)) {
            this.modelsByAgent.set(agent, res.models);
          }
        }),
      );
      this.modelsFetchedAt = Date.now();
    } finally {
      this.modelsRefreshInFlight = false;
    }
  }

  listProjectsAndWorkspaces(includeBotHome = false): {
    projects: ProjectDescriptor[];
    workspaces: WorkspaceDescriptor[];
  } {
    const projects: ProjectDescriptor[] = Array.from(this.projects.values()).map((p) => {
      const primaryRepo = p.sourceRepoIds.map((rid) => this.repos.get(rid)).find((r) => Boolean(r));
      return {
        projectId: p.id,
        name: p.displayName,
        rootPath: primaryRepo?.path ?? "",
        kind: "git",
      };
    });
    const projectByRepo = new Map<string, ProjectDescriptor>();
    for (const p of this.projects.values()) {
      const primaryRepo = p.sourceRepoIds.map((rid) => this.repos.get(rid)).find((r) => Boolean(r));
      for (const repoId of p.sourceRepoIds) {
        projectByRepo.set(repoId, {
          projectId: p.id,
          name: p.displayName,
          rootPath: primaryRepo?.path ?? "",
          kind: "git",
        });
      }
    }

    const workspaces: WorkspaceDescriptor[] = [];
    for (const wt of this.worktrees.values()) {
      if (wt.isArchived) continue;
      if (!includeBotHome && wt.botHome === true) continue;
      const proj =
        (wt.projectId ? this.projects.get(wt.projectId) : undefined) ??
        (wt.repoId ? projectByRepo.get(wt.repoId) : undefined);
      const projId = proj && "id" in proj ? proj.id : proj?.projectId;
      const projName = proj && "displayName" in proj ? proj.displayName : proj?.name;
      workspaces.push({
        workspaceId: wt.id,
        title: wt.displayName || wt.branch || wt.path || wt.id,
        cwd: wt.path,
        ...(projId ? { projectId: projId } : {}),
        ...(projName ? { projectName: projName } : {}),
        kind: "worktree",
        ...(wt.branch ? { branch: wt.branch } : {}),
        ...(wt.pinned ? { pinned: true } : {}),
        ...(wt.createdAt ? { createdAt: wt.createdAt } : {}),
        ...(wt.updatedAt ? { updatedAt: wt.updatedAt } : {}),
      });
    }

    for (const f of this.folders.values()) {
      if (f.isArchived) continue;
      if (!includeBotHome && f.botHome === true) continue;
      const proj = f.projectId ? this.projects.get(f.projectId) : undefined;
      workspaces.push({
        workspaceId: `folder:${f.id}`,
        title: f.name || f.folderPath || f.id,
        cwd: f.folderPath,
        ...(proj ? { projectId: proj.id, projectName: proj.displayName } : {}),
        kind: "directory",
      });
    }

    return { projects, workspaces };
  }

  /**
   * Lists visible threads strictly from `tabsByWorktree` (H2 §1).
   * `statusBySessionId` only decorates status/title/timestamps.
   */
  listVisibleThreads(includeBotHome = false): ThreadSummary[] {
    const out: ThreadSummary[] = [];
    const seen = new Set<string>();
    const defaultAgent = this.agents.keys().next().value ?? "codex";

    for (const [worktreeKey, tabs] of this.tabsByWorktree.entries()) {
      const normalizedWtId = worktreeKey.startsWith("id:") ? worktreeKey.slice(3) : worktreeKey;
      const wt = this.worktrees.get(normalizedWtId);
      const folderId = normalizedWtId.startsWith("folder:") ? normalizedWtId.slice(7) : normalizedWtId;
      const folder = !wt ? this.folders.get(folderId) : undefined;
      if (wt?.isArchived || folder?.isArchived) continue;
      if (!includeBotHome && (wt?.botHome === true || folder?.botHome === true)) continue;

      for (const tab of tabs) {
        if (!includeBotHome && tab.botHome === true) continue;
        const sessionId = tab.sessionId ?? (tab.kind === "agent-session" ? tab.tabId : undefined);
        if (!sessionId || seen.has(sessionId)) continue;
        seen.add(sessionId);

        const st = this.statusBySessionId.get(sessionId);
        const mappedStatus: ThreadSummary["status"] =
          st?.awaitsApproval || st?.awaitsQuestion
            ? "waiting_permission"
            : st?.status === "running" || st?.status === "busy" || st?.stopping
              ? "running"
              : st?.status === "error"
                ? "error"
                : "idle";
        const now = Date.now();
        out.push({
          threadId: sessionId,
          title: st?.title || tab.title || sessionId,
          cwd: wt?.path ?? folder?.folderPath ?? "",
          activeSegmentId: "seg_1",
          activeEngineId: st?.agent || tab.agent || defaultAgent,
          status: mappedStatus,
          latestSeq: 0,
          createdAt: st?.createdAt ?? tab.createdAt ?? wt?.createdAt ?? now,
          updatedAt: st?.updatedAt ?? tab.updatedAt ?? wt?.updatedAt ?? now,
          ...(wt
            ? { workspaceId: wt.id, workspaceTitle: wt.displayName || wt.branch || wt.id, workspaceKind: "worktree" }
            : folder
              ? { workspaceId: `folder:${folder.id}`, workspaceTitle: folder.name || folder.folderPath || folder.id, workspaceKind: "directory" }
              : {}),
          ...(wt?.branch ? { branch: wt.branch } : {}),
        });
      }
    }

    return out.sort((a, b) => b.updatedAt - a.updatedAt);
  }

  getCachedUsage(): { fetchedAt: number; providers: UsageProviderReport[] } {
    return {
      fetchedAt: this.usageFetchedAt,
      providers: this.usageProviders,
    };
  }

  triggerBackgroundUsageRefresh(transport: OrcaTransport, force = false): void {
    if (this.usageRefreshInFlight) return;
    if (!force && Date.now() - this.usageFetchedAt < 60_000 && this.usageProviders.length > 0) {
      return;
    }
    this.usageRefreshInFlight = true;
    const targets = DEFAULT_USAGE_PROVIDERS.slice(0, 3);
    void Promise.allSettled(
      targets.map(async (provider): Promise<UsageProviderReport> => {
        try {
          const res = await transport.call<Record<string, unknown>>(
            "agentSession.accountUsage",
            { provider },
            { timeoutMs: 10_000 },
          );
          const windows = Array.isArray(res?.windows)
            ? res.windows
                .map((w) => asRecord(w))
                .filter((w): w is Record<string, unknown> => Boolean(w))
                .map((w, idx) => ({
                  id: asString(w.id) ?? `${provider}_${idx}`,
                  label: asString(w.label) ?? asString(w.name) ?? `Window ${idx + 1}`,
                  ...(typeof w.usedPercent === "number" ? { usedPercent: w.usedPercent } : {}),
                  ...(typeof w.remainingPercent === "number" ? { remainingPercent: w.remainingPercent } : {}),
                  ...(asString(w.resetsAt) ? { resetsAt: asString(w.resetsAt) } : {}),
                }))
            : [];
          return {
            id: provider,
            providerId: provider,
            displayName: provider,
            status: "available",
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
    )
      .then((settled) => {
        this.usageProviders = settled
          .filter((r): r is PromiseFulfilledResult<UsageProviderReport> => r.status === "fulfilled")
          .map((r) => r.value);
        this.usageFetchedAt = Date.now();
      })
      .finally(() => {
        this.usageRefreshInFlight = false;
      });
  }

  async syncDirectEndpoints(transport: OrcaTransport): Promise<string[]> {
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
    } catch {
      return [];
    }
  }
}
