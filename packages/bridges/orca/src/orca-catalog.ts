import { asRecord, asString } from "@kiteon/bridge-sdk";
import {
  EngineDescriptor,
  ProjectDescriptor,
  ThreadSummary,
  UsageProviderReport,
  WorkspaceDescriptor,
} from "@kiteon/protocol";
import {
  buildReviewBadge,
  extractLatestPromptTitle,
  extractOrcaTabId,
  extractOrcaTabSessionId,
  extractOrcaTabType,
  extractOrcaTabUpdatedAt,
  extractWorktreeAgentMetaEntries,
  isPositiveInt,
} from "./orca-catalog-helpers.js";
import { fetchOrcaAccountUsageReports, fetchOrcaAgentModelCatalog, fetchOrcaDirectEndpoints } from "./orca-catalog-usage.js";
import { formatOrcaErrorForLog } from "./orca-rpc-helpers.js";
import { OrcaTransport } from "./orca-transport.js";
import {
  OrcaAgentRowMeta,
  OrcaFolderWorkspaceRecord,
  OrcaLinkedPR,
  OrcaModelOption,
  OrcaProjectRecord,
  OrcaRegisteredAgent,
  OrcaRepoRecord,
  OrcaSessionStatusSummary,
  OrcaSessionTab,
  OrcaSessionTabsSnapshot,
  OrcaWorktreeRecord,
} from "./orca-types.js";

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
  readonly conversationNameBySessionId = new Map<string, string>();
  readonly tabRefBySessionId = new Map<string, { worktree: string; tabId: string }>();
  readonly agentMetaBySessionId = new Map<string, OrcaAgentRowMeta>();
  readonly dirtyCountByWorktreeId = new Map<string, number>();

  private usageProviders: UsageProviderReport[] = [];
  private usageFetchedAt = 0;
  private usageRefreshInFlight = false;
  private modelsFetchedAt = 0;
  private modelsRefreshInFlight = false;

  clearStatusState(): void {
    this.statusBySessionId.clear();
    this.conversationNameBySessionId.clear();
  }

  clearAll(): void {
    this.agents.clear();
    this.modelsByAgent.clear();
    this.projects.clear();
    this.repos.clear();
    this.worktrees.clear();
    this.folders.clear();
    this.tabsByWorktree.clear();
    this.statusBySessionId.clear();
    this.conversationNameBySessionId.clear();
    this.tabRefBySessionId.clear();
    this.agentMetaBySessionId.clear();
    this.dirtyCountByWorktreeId.clear();
  }

  async refreshLightweight(
    transport: OrcaTransport,
    onLog?: (level: "info" | "warn" | "error", message: string) => void,
  ): Promise<void> {
    const [agentsRes, projectsRes, reposRes, worktreesRes, foldersRes, tabsRes] =
      await Promise.allSettled([
        transport.call<{ agents?: OrcaRegisteredAgent[] }>("agentSession.agents", {}, { timeoutMs: 8_000 }),
        transport.call<unknown>("project.list", {}, { timeoutMs: 8_000 }),
        transport.call<unknown>("repo.list", {}, { timeoutMs: 8_000 }),
        transport.call<{ worktrees?: unknown[] }>("worktree.ps", {}, { timeoutMs: 12_000 }),
        transport.call<{ folderWorkspaces?: OrcaFolderWorkspaceRecord[] }>(
          "folderWorkspace.list",
          {},
          { timeoutMs: 8_000 },
        ),
        transport.call<{ snapshots?: OrcaSessionTabsSnapshot[] }>(
          "session.tabs.listAll",
          {},
          { timeoutMs: 12_000 },
        ),
      ]);
    const labeled: Array<[string, PromiseSettledResult<unknown>]> = [
      ["agentSession.agents", agentsRes],
      ["project.list", projectsRes],
      ["repo.list", reposRes],
      ["worktree.ps", worktreesRes],
      ["folderWorkspace.list", foldersRes],
      ["session.tabs.listAll", tabsRes],
    ];
    for (const [method, settled] of labeled) {
      if (settled.status === "rejected") {
        onLog?.("warn", `Orca catalog RPC '${method}' failed: ${formatOrcaErrorForLog(settled.reason)}`);
      }
    }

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
      this.agentMetaBySessionId.clear();
      for (const entry of worktreesRes.value.worktrees) {
        const rec = asRecord(entry);
        const id = asString(rec?.worktreeId) ?? asString(rec?.id);
        if (!id) continue;
        for (const [k, meta] of extractWorktreeAgentMetaEntries(rec?.agents)) {
          this.agentMetaBySessionId.set(k, meta);
        }
        const linkedPrRec = asRecord(rec?.linkedPR);
        const linkedPR: OrcaLinkedPR | null =
          linkedPrRec && isPositiveInt(linkedPrRec.number)
            ? {
                number: linkedPrRec.number, state: asString(linkedPrRec.state) ?? "unknown",
                ...(asString(linkedPrRec.title) ? { title: asString(linkedPrRec.title) } : {}),
                ...(asString(linkedPrRec.url) ? { url: asString(linkedPrRec.url) } : {}),
                ...(asString(linkedPrRec.checksStatus) ? { checksStatus: asString(linkedPrRec.checksStatus) } : {}),
                ...(asString(linkedPrRec.checksSummary) ? { checksSummary: asString(linkedPrRec.checksSummary) } : {}),
              }
            : null;
        const rawKind = asString(rec?.workspaceKind);
        const workspaceKind = rawKind === "folder-workspace" ? "folder-workspace" : rawKind === "git" ? "git" : undefined;
        const updatedAt =
          typeof rec?.lastActivityAt === "number" && Number.isFinite(rec.lastActivityAt) ? Math.trunc(rec.lastActivityAt)
            : typeof rec?.updatedAt === "number" && Number.isFinite(rec.updatedAt) ? Math.trunc(rec.updatedAt) : undefined;
        this.worktrees.set(id, {
          id,
          path: asString(rec?.path) ?? "",
          ...(asString(rec?.repoId) ? { repoId: asString(rec?.repoId) } : {}),
          ...(asString(rec?.projectId) ? { projectId: asString(rec?.projectId) } : {}),
          ...(asString(rec?.displayName) ? { displayName: asString(rec?.displayName) } : {}),
          ...(asString(rec?.branch) ? { branch: asString(rec?.branch) } : {}),
          isArchived: rec?.isArchived === true,
          ...(workspaceKind ? { workspaceKind } : {}),
          ...(typeof rec?.parentWorktreeId === "string" || rec?.parentWorktreeId === null
            ? { parentWorktreeId: rec.parentWorktreeId as string | null }
            : {}),
          ...(linkedPR ? { linkedPR } : {}),
          ...(isPositiveInt(rec?.linkedGitLabMR)
            ? { linkedGitLabMR: rec.linkedGitLabMR }
            : {}),
          unread: rec?.unread === true,
          botHome: rec?.botHome === true,
          ...(asString(rec?.bot) ? { bot: asString(rec?.bot) } : {}),
          pinned: rec?.isPinned === true || rec?.pinned === true,
          ...(updatedAt !== undefined ? { updatedAt } : {}),
          ...(typeof rec?.createdAt === "number" && Number.isFinite(rec.createdAt)
            ? { createdAt: Math.trunc(rec.createdAt) }
            : {}),
        });
      }
      for (const staleId of Array.from(this.dirtyCountByWorktreeId.keys())) {
        const wt = this.worktrees.get(staleId);
        if (!wt || wt.isArchived) {
          this.dirtyCountByWorktreeId.delete(staleId);
        }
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

  removeWorktreeTabs(worktree: string): void {
    const normKey = worktree.startsWith("id:") ? worktree.slice(3) : worktree;
    this.tabsByWorktree.delete(normKey);
    for (const [sid, ref] of Array.from(this.tabRefBySessionId.entries())) {
      const refNorm = ref.worktree.startsWith("id:") ? ref.worktree.slice(3) : ref.worktree;
      if (refNorm === normKey) this.tabRefBySessionId.delete(sid);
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
        const tabType = extractOrcaTabType(tab);
        const sid = extractOrcaTabSessionId(tab);
        if (tabType && tabType !== "agent-session" && !sid) continue;
        if (sid) {
          this.tabRefBySessionId.set(sid, { worktree: snap.worktree, tabId: extractOrcaTabId(tab) ?? "" });
        }
      }
    }
  }

  hasAnySteeringCapability(): boolean {
    for (const agent of this.agents.values()) {
      if (agent.capabilities?.steering === "inject") {
        return true;
      }
    }
    return false;
  }

  getSteeringModeForSession(sessionId: string, stateSteeringMode?: "inject" | "queue"): "inject" | "queue" | undefined {
    const st = this.statusBySessionId.get(sessionId);
    if (st?.steering === "inject" || st?.steering === "queue") return st.steering;
    if (stateSteeringMode === "inject" || stateSteeringMode === "queue") return stateSteeringMode;
    const agentId = st?.agent ?? this.listVisibleThreads(true).find((t) => t.threadId === sessionId)?.activeEngineId;
    const agent = agentId ? this.agents.get(agentId) : undefined;
    const capSteering = agent?.capabilities?.steering;
    if (capSteering === "inject" || capSteering === "queue") return capSteering;
    return undefined;
  }

  isSessionRunning(sessionId: string): boolean {
    const st = this.statusBySessionId.get(sessionId);
    return st?.status === "working" || st?.status === "running" || st?.status === "busy" || st?.stopping === true;
  }

  applyStatusEvent(event: unknown): string[] {
    const touchedIds: string[] = [];
    const rec = asRecord(event);
    if (!rec) return touchedIds;
    if (rec.type === "removed" && Array.isArray(rec.sessionIds)) {
      for (const id of rec.sessionIds) {
        if (typeof id === "string") {
          this.statusBySessionId.delete(id);
          this.conversationNameBySessionId.delete(id);
          touchedIds.push(id);
        }
      }
      return touchedIds;
    }
    if (Array.isArray(rec.conversationNames)) {
      for (const entry of rec.conversationNames) {
        const cn = asRecord(entry);
        const sessionId = asString(cn?.sessionId);
        if (!sessionId) continue;
        const name = typeof cn?.conversationName === "string" ? cn.conversationName.trim() : "";
        if (name.length > 0) {
          this.conversationNameBySessionId.set(sessionId, name);
        } else {
          this.conversationNameBySessionId.delete(sessionId);
        }
        touchedIds.push(sessionId);
      }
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
      const inlineName = typeof s?.conversationName === "string" ? s.conversationName.trim() : "";
      if (inlineName.length > 0) {
        this.conversationNameBySessionId.set(sessionId, inlineName);
      }
      touchedIds.push(sessionId);
    }
    return touchedIds;
  }

  removeSessionLocally(sessionId: string): void {
    this.statusBySessionId.delete(sessionId);
    this.conversationNameBySessionId.delete(sessionId);
    const ref = this.tabRefBySessionId.get(sessionId);
    this.tabRefBySessionId.delete(sessionId);
    if (ref) {
      const normKey = ref.worktree.startsWith("id:") ? ref.worktree.slice(3) : ref.worktree;
      const existing = this.tabsByWorktree.get(normKey);
      if (existing) {
        this.tabsByWorktree.set(
          normKey,
          existing.filter((t) => (extractOrcaTabSessionId(t) ?? extractOrcaTabId(t)) !== sessionId),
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

  backfillModelsFromOptions(agent: string | undefined, rawModels: readonly OrcaModelOption[] | undefined): boolean {
    if (!agent || !Array.isArray(rawModels) || rawModels.length === 0) return false;
    const valid = rawModels.filter((m) => m && typeof m.id === "string" && m.id.trim().length > 0);
    if (valid.length === 0) return false;
    const hadModels = (this.modelsByAgent.get(agent)?.length ?? 0) > 0;
    this.modelsByAgent.set(agent, valid);
    return !hadModels;
  }

  async probeModels(
    transport: OrcaTransport,
    options?: { engineId?: string; force?: boolean; hostCapabilities?: readonly string[] },
    onLog?: (level: "info" | "warn" | "error", message: string) => void,
  ): Promise<boolean> {
    if (!options?.force && this.modelsRefreshInFlight) return false;
    if (!options?.force && Date.now() - this.modelsFetchedAt < 30_000 && this.modelsByAgent.size > 0) {
      return false;
    }
    this.modelsRefreshInFlight = true;
    let updatedCount = 0;
    try {
      const targets = options?.engineId
        ? [options.engineId]
        : Array.from(this.agents.keys());
      const forceSingle = options?.force === true && Boolean(options?.engineId);
      const hostSupportsSavedOnly =
        options?.hostCapabilities?.includes("agent-session.model-catalog.saved-only.v1") === true;
      const settled = await Promise.allSettled(
        targets.map(async (agent) => {
          const res = await fetchOrcaAgentModelCatalog(transport, agent, {
            forceSingle,
            hostSupportsSavedOnly,
          });
          if (res && Array.isArray(res.models) && res.models.length > 0) {
            const valid = res.models.filter((m) => m && typeof m.id === "string" && m.id.trim().length > 0);
            if (valid.length > 0) {
              this.modelsByAgent.set(agent, valid);
              updatedCount += 1;
            }
          }
        }),
      );
      for (let i = 0; i < settled.length; i += 1) {
        const entry = settled[i]!;
        if (entry.status === "rejected") {
          onLog?.("warn", `Orca agentSession.modelCatalog failed for '${targets[i]}': ${formatOrcaErrorForLog(entry.reason)}`);
        }
      }
      this.modelsFetchedAt = Date.now();
      return updatedCount > 0;
    } finally {
      this.modelsRefreshInFlight = false;
    }
  }

  listProjectsAndWorkspaces(includeBotHome = true): {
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

    const visibleWorktreeIds = new Set<string>();
    const eligibleParentIds = new Set<string>();
    for (const wt of this.worktrees.values()) {
      if (wt.isArchived) continue;
      if (!includeBotHome && wt.botHome === true) continue;
      visibleWorktreeIds.add(wt.id);
      if (wt.botHome !== true) eligibleParentIds.add(wt.id);
    }

    const resolveSafeParentId = (wt: OrcaWorktreeRecord): string | undefined => {
      if (wt.botHome === true) return undefined;
      const directParent = typeof wt.parentWorktreeId === "string" ? wt.parentWorktreeId : "";
      if (!directParent || directParent === wt.id || !eligibleParentIds.has(directParent)) {
        return undefined;
      }
      // Bounded cycle check: reject direct parent if walking ancestor links hits any cycle.
      const visited = new Set<string>([wt.id]);
      let cursor: string | undefined = directParent;
      let steps = 0;
      while (cursor && steps < 64) {
        if (visited.has(cursor)) return undefined;
        visited.add(cursor);
        const parentWt = this.worktrees.get(cursor);
        if (!parentWt || !eligibleParentIds.has(cursor)) break;
        const nextParent = typeof parentWt.parentWorktreeId === "string" ? parentWt.parentWorktreeId : "";
        if (!nextParent || !eligibleParentIds.has(nextParent)) break;
        cursor = nextParent;
        steps += 1;
      }
      return directParent;
    };

    const workspaces: WorkspaceDescriptor[] = [];
    for (const wt of this.worktrees.values()) {
      if (!visibleWorktreeIds.has(wt.id)) continue;
      const isAssistant = wt.botHome === true;
      const isFolder = wt.workspaceKind === "folder-workspace";
      const proj = isAssistant
        ? undefined
        : (wt.projectId ? this.projects.get(wt.projectId) : undefined) ??
          (wt.repoId ? projectByRepo.get(wt.repoId) : undefined);
      const projId = proj && "id" in proj ? proj.id : proj?.projectId;
      const projName = proj && "displayName" in proj ? proj.displayName : proj?.name;
      const reviewBadge = isAssistant ? undefined : buildReviewBadge(wt);
      const dirtyCount = this.dirtyCountByWorktreeId.get(wt.id);
      const parentId = resolveSafeParentId(wt);
      workspaces.push({
        workspaceId: wt.id,
        title: wt.displayName || wt.branch || wt.path || wt.id,
        cwd: wt.path,
        ...(projId ? { projectId: projId } : {}),
        ...(projName ? { projectName: projName } : {}),
        kind: isAssistant || isFolder ? "directory" : "worktree",
        ...(isAssistant ? { category: "assistant" as const } : {}),
        ...(parentId ? { parentWorkspaceId: parentId } : {}),
        ...(reviewBadge ? { reviewBadge } : {}),
        ...(dirtyCount !== undefined ? { dirtyCount } : {}),
        ...(wt.unread === true ? { unread: true } : {}),
        ...(wt.branch ? { branch: wt.branch } : {}),
        ...(wt.pinned ? { pinned: true } : {}),
        ...(wt.createdAt ? { createdAt: wt.createdAt } : {}),
        ...(wt.updatedAt ? { updatedAt: wt.updatedAt } : {}),
      });
    }

    for (const f of this.folders.values()) {
      if (f.isArchived) continue;
      if (!includeBotHome && f.botHome === true) continue;
      // Avoid duplicating folder-workspace entries already emitted by worktree.ps
      if (visibleWorktreeIds.has(f.id) || visibleWorktreeIds.has(`folder:${f.id}`)) continue;
      const isAssistant = f.botHome === true;
      const proj = !isAssistant && f.projectId ? this.projects.get(f.projectId) : undefined;
      workspaces.push({
        workspaceId: `folder:${f.id}`,
        title: f.name || f.folderPath || f.id,
        cwd: f.folderPath,
        ...(proj ? { projectId: proj.id, projectName: proj.displayName } : {}),
        kind: "directory",
        ...(isAssistant ? { category: "assistant" as const } : {}),
      });
    }

    return { projects, workspaces };
  }

  isAssistantThread(sessionId: string): boolean {
    const ref = this.tabRefBySessionId.get(sessionId);
    if (!ref) return false;
    const normWtId = ref.worktree.startsWith("id:") ? ref.worktree.slice(3) : ref.worktree;
    const wt = this.worktrees.get(normWtId);
    if (wt?.botHome === true) return true;
    const folderId = normWtId.startsWith("folder:") ? normWtId.slice(7) : normWtId;
    if (!wt && this.folders.get(folderId)?.botHome === true) return true;
    const tab = this.tabsByWorktree.get(normWtId)?.find((t) => extractOrcaTabSessionId(t) === sessionId);
    return tab?.botHome === true;
  }

  /**
   * Lists visible threads strictly from `tabsByWorktree`, filtered by `worktree.ps`
   * `agents[].activity` verdicts (`listed === false` and idle `foldedChild === true`).
   */
  listVisibleThreads(includeBotHome = true): ThreadSummary[] {
    const out: ThreadSummary[] = [];
    const seen = new Set<string>();
    const defaultAgent = this.agents.keys().next().value ?? "codex";

    for (const [worktreeKey, tabs] of this.tabsByWorktree.entries()) {
      const normalizedWtId = worktreeKey.startsWith("id:") ? worktreeKey.slice(3) : worktreeKey;
      const wt = this.worktrees.get(normalizedWtId);
      const folderId = normalizedWtId.startsWith("folder:") ? normalizedWtId.slice(7) : normalizedWtId;
      const folder = !wt ? this.folders.get(folderId) : undefined;
      if (wt?.isArchived || folder?.isArchived) continue;
      const isAssistantWorkspace = wt?.botHome === true || folder?.botHome === true;
      if (!includeBotHome && isAssistantWorkspace) continue;

      for (const tab of tabs) {
        if (!includeBotHome && tab.botHome === true) continue;
        const tabType = extractOrcaTabType(tab);
        const sessionId = extractOrcaTabSessionId(tab);
        if (tabType && tabType !== "agent-session" && !sessionId) continue;
        if (!sessionId || seen.has(sessionId)) continue;
        seen.add(sessionId);

        const st = this.statusBySessionId.get(sessionId);
        const meta = this.agentMetaBySessionId.get(sessionId);
        if (meta?.listed === false) continue;
        const mappedStatus: ThreadSummary["status"] =
          st?.awaitsApproval ||
          st?.awaitsBlockingQuestion ||
          st?.status === "attention"
            ? "waiting_permission"
            : st?.status === "working" || st?.status === "running" || st?.status === "busy" || st?.stopping
              ? "running"
              : st?.status === "error"
                ? "error"
                : "idle";
        if (meta?.foldedChild === true && mappedStatus !== "running" && mappedStatus !== "waiting_permission") {
          continue;
        }
        const now = Date.now();
        const isAssistantThread = isAssistantWorkspace || tab.botHome === true;
        out.push({
          threadId: sessionId,
          title:
            st?.conversationName ||
            this.conversationNameBySessionId.get(sessionId) ||
            meta?.verdictTitle ||
            st?.title ||
            extractLatestPromptTitle(st?.latestPrompt) ||
            tab.title ||
            sessionId,
          cwd: wt?.path ?? folder?.folderPath ?? "",
          activeSegmentId: "seg_1",
          activeEngineId: st?.agent || tab.agent || defaultAgent,
          status: mappedStatus,
          latestSeq: 0,
          createdAt: Math.trunc(st?.createdAt ?? tab.createdAt ?? wt?.createdAt ?? now),
          updatedAt: Math.trunc(st?.updatedAt ?? extractOrcaTabUpdatedAt(tab) ?? wt?.updatedAt ?? now),
          ...(wt
            ? {
                workspaceId: wt.id,
                workspaceTitle: wt.displayName || wt.branch || wt.id,
                workspaceKind:
                  wt.botHome === true || wt.workspaceKind === "folder-workspace" ? "directory" : "worktree",
              }
            : folder
              ? { workspaceId: `folder:${folder.id}`, workspaceTitle: folder.name || folder.folderPath || folder.id, workspaceKind: "directory" }
              : {}),
          ...(wt?.branch ? { branch: wt.branch } : {}),
          ...(st?.keepRunningOnClose === true ? { isHomeThread: true } : {}),
          ...(isAssistantThread ? { workspaceCategory: "assistant" as const } : {}),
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
    const targets: Array<{ provider: string; sessionId: string }> = [];
    const seenProviders = new Set<string>();
    for (const t of this.listVisibleThreads(true)) {
      if (!t.threadId || seenProviders.has(t.activeEngineId)) continue;
      seenProviders.add(t.activeEngineId);
      targets.push({ provider: t.activeEngineId, sessionId: t.threadId });
      if (targets.length >= 3) break;
    }
    if (targets.length === 0) return;
    this.usageRefreshInFlight = true;
    void fetchOrcaAccountUsageReports(transport, targets)
      .then((reports) => {
        this.usageProviders = reports;
        this.usageFetchedAt = Date.now();
      })
      .finally(() => {
        this.usageRefreshInFlight = false;
      });
  }

  syncDirectEndpoints(
    transport: OrcaTransport,
    onLog?: (level: "info" | "warn" | "error", message: string) => void,
  ): Promise<string[]> {
    return fetchOrcaDirectEndpoints(transport, onLog);
  }
}
