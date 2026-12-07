import { createDaemonError, CreateWorkspaceOptions } from "@kiteon/daemon";
import {
  DaemonMessage,
  ProjectDescriptor,
  ThreadSummary,
  toHostOsPath,
  WorkspaceDescriptor,
  WorkspaceDirectorySnapshot,
} from "@kiteon/protocol";
import {
  MAX_WORKSPACE_LIST_PAGES,
  PaseoDaemonClientLike,
  PaseoWorkspaceDirectoryObservation,
  ThreadBridgeState,
  WORKSPACE_LIST_PAGE_LIMIT,
} from "./paseo-bridge-types.js";
import {
  clipStringBounded,
  isVisiblePaseoWorkspace,
  mapPaseoProjectToDescriptor,
  mapPaseoWorkspaceToDescriptor,
  PaseoProjectLike,
  PaseoWorkspaceLike,
} from "./translator.js";

export interface PaseoWorkspaceHost {
  readonly client: PaseoDaemonClientLike;
  readonly threads: Map<string, ThreadBridgeState>;
  readonly resubscribeRetryMs: number;
  readonly directoryCacheTtlMs: number;
  isShuttingDown(): boolean;
  assertReady(): void;
  summaryFor(state: ThreadBridgeState): ThreadSummary;
  broadcastAll(msg: DaemonMessage): void;
  removeAgentState(agentId: string, broadcast: boolean): void;
}

/**
 * Manages Paseo project & workspace directory caches, live workspace
 * observation, mutation epochs, and workspace CRUD operations.
 */
export class PaseoWorkspaceManager {
  private readonly host: PaseoWorkspaceHost;
  private readonly projects = new Map<string, ProjectDescriptor>();
  private readonly workspaces = new Map<string, WorkspaceDescriptor>();
  private workspacesRefreshInFlight: { epoch: number; promise: Promise<void> } | null = null;
  private projectsRefreshInFlight: { epoch: number; promise: Promise<void> } | null = null;
  private workspacesDirBgRefreshInFlight: Promise<void> | null = null;
  private workspaceObservation: PaseoWorkspaceDirectoryObservation | null = null;
  private workspaceUnsubscribe: (() => void) | null = null;
  private workspaceObservationHealthy = false;
  private lastWorkspacesRefreshAt = 0;
  private workspaceObsRetryTimer?: ReturnType<typeof setTimeout>;
  private workspaceSupportDetected = false;
  private workspaceMutationEpoch = 0;

  constructor(host: PaseoWorkspaceHost) {
    this.host = host;
  }

  get isSupported(): boolean {
    return this.workspaceSupportDetected;
  }

  getWorkspace(workspaceId: string): WorkspaceDescriptor | undefined {
    return this.workspaces.get(workspaceId);
  }

  getProject(projectId: string): ProjectDescriptor | undefined {
    return this.projects.get(projectId);
  }

  private buildSortedWorkspaceDirectory(): WorkspaceDirectorySnapshot {
    const projects = Array.from(this.projects.values()).sort(
      (a, b) =>
        a.name.localeCompare(b.name, undefined, { sensitivity: "base" }) || a.projectId.localeCompare(b.projectId),
    );
    const workspaces = Array.from(this.workspaces.values()).sort((a, b) => {
      const pinA = a.pinned ? 1 : 0;
      const pinB = b.pinned ? 1 : 0;
      if (pinA !== pinB) return pinB - pinA;
      const updA = a.updatedAt ?? a.createdAt ?? 0;
      const updB = b.updatedAt ?? b.createdAt ?? 0;
      if (updA !== updB) return updB - updA;
      return (
        a.title.localeCompare(b.title, undefined, { sensitivity: "base" }) || a.workspaceId.localeCompare(b.workspaceId)
      );
    });
    return {
      supported: this.workspaceSupportDetected,
      projects,
      workspaces,
    };
  }

  private broadcastWorkspaceDirectory(): void {
    if (!this.workspaceSupportDetected) return;
    const snap = this.buildSortedWorkspaceDirectory();
    this.host.broadcastAll({
      type: "workspaces_updated",
      projects: snap.projects,
      workspaces: snap.workspaces,
    });
  }

  private broadcastThreadsForWorkspace(workspaceId: string): void {
    for (const state of this.host.threads.values()) {
      if (state.agent.workspaceId?.trim() === workspaceId) {
        this.host.broadcastAll({
          type: "thread_updated",
          thread: this.host.summaryFor(state),
        });
      }
    }
  }

  private broadcastThreadsForProject(projectId: string): void {
    for (const state of this.host.threads.values()) {
      const wsId = state.agent.workspaceId?.trim();
      const ws = wsId ? this.workspaces.get(wsId) : undefined;
      if (ws?.projectId === projectId) {
        this.host.broadcastAll({
          type: "thread_updated",
          thread: this.host.summaryFor(state),
        });
      }
    }
  }

  private ensureProjectFromWorkspace(ws: PaseoWorkspaceLike): { project?: ProjectDescriptor; renamed: boolean } {
    const projectId = ws.projectId?.trim();
    if (!projectId) return { project: undefined, renamed: false };
    const existing = this.projects.get(projectId);
    const customName = ws.projectCustomName?.trim();
    const displayName = ws.projectDisplayName?.trim();
    const nextName = customName || displayName;
    if (existing) {
      if (nextName && nextName !== existing.name) {
        const updated: ProjectDescriptor = { ...existing, name: clipStringBounded(nextName, 160) };
        this.projects.set(projectId, updated);
        for (const [sibId, sib] of this.workspaces.entries()) {
          if (sib.projectId === projectId && sib.projectName !== updated.name) {
            this.workspaces.set(sibId, { ...sib, projectName: updated.name });
          }
        }
        return { project: updated, renamed: true };
      }
      return { project: existing, renamed: false };
    }
    const created = mapPaseoProjectToDescriptor({
      projectId,
      projectDisplayName: displayName,
      projectCustomName: customName ?? null,
      projectRootPath: ws.projectRootPath || ws.workspaceDirectory,
      projectKind: ws.projectKind,
    });
    this.projects.set(projectId, created);
    return { project: created, renamed: false };
  }

  upsertWorkspaceFromPaseo(raw: PaseoWorkspaceLike | null | undefined, broadcast: boolean): WorkspaceDescriptor | null {
    const rawId = typeof raw?.id === "string" ? raw.id.trim() : "";
    if (!isVisiblePaseoWorkspace(raw)) {
      if (rawId) {
        this.removeWorkspaceById(rawId, broadcast);
      }
      return null;
    }
    this.workspaceMutationEpoch += 1;
    const { project: proj, renamed: projectRenamed } = this.ensureProjectFromWorkspace(raw);
    const desc = mapPaseoWorkspaceToDescriptor(raw, proj);
    this.workspaces.set(desc.workspaceId, desc);
    if (broadcast) {
      this.broadcastWorkspaceDirectory();
      if (projectRenamed && proj) {
        this.broadcastThreadsForProject(proj.projectId);
      } else {
        this.broadcastThreadsForWorkspace(desc.workspaceId);
      }
    }
    return desc;
  }

  private removeWorkspaceById(workspaceId: string, broadcast: boolean): void {
    if (!workspaceId) return;
    this.workspaceMutationEpoch += 1;
    const existed = this.workspaces.delete(workspaceId);
    if (existed && broadcast) {
      this.broadcastWorkspaceDirectory();
      this.broadcastThreadsForWorkspace(workspaceId);
    }
  }

  handleProjectUpdateEvent(payload: Record<string, unknown>): void {
    const kind = typeof payload.kind === "string" ? payload.kind : "";
    if (kind === "upsert" && payload.project && typeof payload.project === "object") {
      const rawProj = payload.project as PaseoProjectLike;
      if (typeof rawProj.projectId !== "string" || !rawProj.projectId.trim()) return;
      this.workspaceMutationEpoch += 1;
      const mapped = mapPaseoProjectToDescriptor(rawProj);
      this.projects.set(mapped.projectId, mapped);
      for (const [wsId, ws] of this.workspaces.entries()) {
        if (ws.projectId === mapped.projectId && ws.projectName !== mapped.name) {
          this.workspaces.set(wsId, { ...ws, projectName: mapped.name });
        }
      }
      this.broadcastWorkspaceDirectory();
      this.broadcastThreadsForProject(mapped.projectId);
    } else if (kind === "remove" && typeof payload.projectId === "string") {
      const pid = payload.projectId.trim();
      if (pid && this.projects.delete(pid)) {
        this.workspaceMutationEpoch += 1;
        this.broadcastWorkspaceDirectory();
      }
    }
  }

  noteThreadCreatedInWorkspace(workspaceId: string, createdAtMs: number): void {
    const latestWs = this.workspaces.get(workspaceId);
    if (latestWs && createdAtMs > (latestWs.updatedAt ?? 0)) {
      this.workspaceMutationEpoch += 1;
      this.workspaces.set(workspaceId, { ...latestWs, updatedAt: createdAtMs });
      this.broadcastWorkspaceDirectory();
    }
  }

  async refreshProjectsCache(): Promise<void> {
    if (typeof this.host.client.listProjects !== "function") return;
    const startEpoch = this.workspaceMutationEpoch;
    if (this.projectsRefreshInFlight && this.projectsRefreshInFlight.epoch === startEpoch) {
      return this.projectsRefreshInFlight.promise;
    }
    const task = (async () => {
      try {
        const res = await this.host.client.listProjects!({});
        if (this.host.isShuttingDown() || this.workspaceMutationEpoch !== startEpoch) return;
        const incoming = res?.projects ?? [];
        const seen = new Set<string>();
        for (const proj of incoming) {
          if (!proj || typeof proj.projectId !== "string" || !proj.projectId.trim()) continue;
          const mapped = mapPaseoProjectToDescriptor(proj);
          seen.add(mapped.projectId);
          this.projects.set(mapped.projectId, mapped);
        }
        for (const existingId of Array.from(this.projects.keys())) {
          if (!seen.has(existingId)) {
            this.projects.delete(existingId);
          }
        }
        // Keep already-loaded workspaces aligned when refreshProjectsCache and
        // refreshWorkspacesCache complete concurrently.
        for (const [wsId, ws] of this.workspaces.entries()) {
          if (ws.projectId) {
            const proj = this.projects.get(ws.projectId);
            if (proj && ws.projectName !== proj.name) {
              this.workspaces.set(wsId, { ...ws, projectName: proj.name });
            }
          }
        }
      } catch {
        // Best-effort: older Paseo hosts without project.list degrade cleanly
      }
    })().finally(() => {
      if (this.projectsRefreshInFlight?.promise === task) {
        this.projectsRefreshInFlight = null;
      }
    });
    this.projectsRefreshInFlight = { epoch: startEpoch, promise: task };
    return task;
  }

  async refreshWorkspacesCache(options?: { broadcastDiff?: boolean; forceFresh?: boolean }): Promise<void> {
    const fetchWorkspaces = this.host.client.fetchWorkspaces;
    if (typeof fetchWorkspaces !== "function") return;
    const startEpoch = this.workspaceMutationEpoch;
    if (!options?.forceFresh && this.workspacesRefreshInFlight && this.workspacesRefreshInFlight.epoch === startEpoch) {
      return this.workspacesRefreshInFlight.promise;
    }
    const broadcastDiff = options?.broadcastDiff === true;
    const task = (async () => {
      try {
        const fetchedRaw: PaseoWorkspaceLike[] = [];
        const seenCursors = new Set<string>();
        let cursor: string | undefined;
        let paginationTruncated = false;

        for (let pageIndex = 0; pageIndex < MAX_WORKSPACE_LIST_PAGES; pageIndex += 1) {
          const res = await fetchWorkspaces.call(this.host.client, {
            filter: { includeInternal: false, includeBackground: false },
            page: {
              limit: WORKSPACE_LIST_PAGE_LIMIT,
              ...(cursor ? { cursor } : {}),
            },
          });
          if (this.host.isShuttingDown()) return;
          const entries = res?.entries ?? [];
          for (const ws of entries) {
            if (isVisiblePaseoWorkspace(ws)) {
              fetchedRaw.push(ws);
            }
          }
          const hasMore = res?.pageInfo?.hasMore === true;
          const nextCursor = res?.pageInfo?.nextCursor ?? undefined;
          if (!hasMore) {
            break;
          }
          if (!nextCursor || seenCursors.has(nextCursor) || pageIndex === MAX_WORKSPACE_LIST_PAGES - 1) {
            paginationTruncated = true;
            break;
          }
          seenCursors.add(nextCursor);
          cursor = nextCursor;
        }

        this.workspaceSupportDetected = true;
        // Avoid clobbering or resurrecting workspaces touched by a concurrent
        // create/rename/archive or live workspace_update while pagination was in flight.
        if (this.host.isShuttingDown() || this.workspaceMutationEpoch !== startEpoch) {
          return;
        }
        const prevSig = broadcastDiff ? JSON.stringify(this.buildSortedWorkspaceDirectory()) : "";
        const prevThreadSigs = broadcastDiff ? this.snapshotWorkspaceThreadSummarySigs() : null;
        const seen = new Set<string>();
        for (const ws of fetchedRaw) {
          const { project: proj } = this.ensureProjectFromWorkspace(ws);
          const desc = mapPaseoWorkspaceToDescriptor(ws, proj);
          seen.add(desc.workspaceId);
          this.workspaces.set(desc.workspaceId, desc);
        }
        if (!paginationTruncated) {
          for (const existingId of Array.from(this.workspaces.keys())) {
            if (!seen.has(existingId)) {
              this.workspaces.delete(existingId);
            }
          }
        }
        this.lastWorkspacesRefreshAt = Date.now();
        if (broadcastDiff && JSON.stringify(this.buildSortedWorkspaceDirectory()) !== prevSig) {
          this.broadcastWorkspaceDirectory();
          if (prevThreadSigs) {
            this.broadcastChangedWorkspaceThreads(prevThreadSigs);
          }
        }
      } catch {
        // Best-effort: older Paseo hosts without fetch_workspaces fall back to flat cwd grouping
      }
    })().finally(() => {
      if (this.workspacesRefreshInFlight?.promise === task) {
        this.workspacesRefreshInFlight = null;
      }
    });
    this.workspacesRefreshInFlight = { epoch: startEpoch, promise: task };
    return task;
  }

  private snapshotWorkspaceThreadSummarySigs(): Map<string, string> {
    const sigs = new Map<string, string>();
    for (const [tid, state] of this.host.threads.entries()) {
      if (state.agent.workspaceId?.trim()) {
        sigs.set(tid, JSON.stringify(this.host.summaryFor(state)));
      }
    }
    return sigs;
  }

  private broadcastChangedWorkspaceThreads(prevSigs: Map<string, string>): void {
    for (const [tid, state] of this.host.threads.entries()) {
      if (!state.agent.workspaceId?.trim()) continue;
      const summary = this.host.summaryFor(state);
      if (JSON.stringify(summary) !== prevSigs.get(tid)) {
        this.host.broadcastAll({ type: "thread_updated", thread: summary });
      }
    }
  }

  private scheduleWorkspaceObservationRetry(): void {
    if (this.host.isShuttingDown() || !this.workspaceSupportDetected || this.workspaceObsRetryTimer) return;
    const timer = setTimeout(() => {
      this.workspaceObsRetryTimer = undefined;
      if (this.host.isShuttingDown() || !this.workspaceSupportDetected || this.workspaceObservation) return;
      this.startWorkspaceObservation();
    }, this.host.resubscribeRetryMs);
    timer.unref?.();
    this.workspaceObsRetryTimer = timer;
  }

  startWorkspaceObservation(): void {
    if (
      this.host.isShuttingDown() ||
      !this.workspaceSupportDetected ||
      this.workspaceObservation ||
      typeof this.host.client.observeWorkspaces !== "function"
    ) {
      return;
    }
    let obs: PaseoWorkspaceDirectoryObservation | null = null;
    try {
      obs = this.host.client.observeWorkspaces({
        filter: { includeInternal: false, includeBackground: false },
      });
      this.workspaceObservation = obs;
      this.workspaceObservationHealthy = true;
      const unsub = obs.subscribe({
        snapshot: ({ entries }) => {
          if (this.host.isShuttingDown()) return;
          this.workspaceSupportDetected = true;
          this.workspaceObservationHealthy = true;
          this.lastWorkspacesRefreshAt = Date.now();
          this.workspaceMutationEpoch += 1;
          const seen = new Set<string>();
          for (const ws of entries ?? []) {
            if (!isVisiblePaseoWorkspace(ws)) continue;
            const { project: proj } = this.ensureProjectFromWorkspace(ws);
            const desc = mapPaseoWorkspaceToDescriptor(ws, proj);
            seen.add(desc.workspaceId);
            this.workspaces.set(desc.workspaceId, desc);
          }
          for (const existingId of Array.from(this.workspaces.keys())) {
            if (!seen.has(existingId)) {
              this.workspaces.delete(existingId);
            }
          }
          this.broadcastWorkspaceDirectory();
          for (const state of this.host.threads.values()) {
            if (state.agent.workspaceId) {
              this.host.broadcastAll({
                type: "thread_updated",
                thread: this.host.summaryFor(state),
              });
            }
          }
        },
        update: (msg) => {
          if (this.host.isShuttingDown() || msg.type !== "workspace_update") return;
          this.workspaceSupportDetected = true;
          const payload = msg.payload;
          if (payload.kind === "upsert" && payload.workspace && typeof payload.workspace === "object") {
            const ws = payload.workspace as PaseoWorkspaceLike;
            this.upsertWorkspaceFromPaseo(ws, true);
          } else if (payload.kind === "remove" && typeof payload.workspaceId === "string") {
            this.removeWorkspaceById(payload.workspaceId.trim(), true);
          }
        },
        error: () => {
          if (this.workspaceObservation === obs) {
            this.workspaceObservationHealthy = false;
            try {
              this.workspaceUnsubscribe?.();
            } catch {
              // ignore
            }
            this.workspaceUnsubscribe = null;
            this.workspaceObservation = null;
            void obs!.release().catch(() => undefined);
          }
          this.scheduleWorkspaceObservationRetry();
        },
      });
      if (this.workspaceObservation === obs) {
        this.workspaceUnsubscribe = unsub;
      } else {
        try {
          unsub();
        } catch {
          // ignore
        }
      }
    } catch {
      if (obs && this.workspaceObservation === obs) {
        this.workspaceObservation = null;
        this.workspaceUnsubscribe = null;
        void obs.release().catch(() => undefined);
      }
      this.workspaceObservationHealthy = false;
      // Older Paseo hosts without workspace observation still work via fetchWorkspaces
    }
  }

  async listWorkspaces(): Promise<WorkspaceDirectorySnapshot> {
    this.host.assertReady();
    if (
      this.host.directoryCacheTtlMs > 0 &&
      this.workspaceSupportDetected &&
      this.workspaceObservationHealthy &&
      this.lastWorkspacesRefreshAt > 0
    ) {
      if (Date.now() - this.lastWorkspacesRefreshAt >= this.host.directoryCacheTtlMs) {
        void this.refreshWorkspacesDirectoryBackground().catch(() => undefined);
      }
    } else {
      await Promise.all([this.refreshProjectsCache(), this.refreshWorkspacesCache()]);
      if (this.workspaceSupportDetected && !this.workspaceObservation && !this.host.isShuttingDown()) {
        this.startWorkspaceObservation();
      }
    }
    return this.buildSortedWorkspaceDirectory();
  }

  private async refreshWorkspacesDirectoryBackground(): Promise<void> {
    if (this.workspacesDirBgRefreshInFlight) {
      return this.workspacesDirBgRefreshInFlight;
    }
    const task = (async () => {
      const startEpoch = this.workspaceMutationEpoch;
      const prevSig = JSON.stringify(this.buildSortedWorkspaceDirectory());
      const prevThreadSigs = this.snapshotWorkspaceThreadSummarySigs();
      await Promise.all([this.refreshProjectsCache(), this.refreshWorkspacesCache()]);
      if (this.host.isShuttingDown() || this.workspaceMutationEpoch !== startEpoch) return;
      if (JSON.stringify(this.buildSortedWorkspaceDirectory()) !== prevSig) {
        this.broadcastWorkspaceDirectory();
        this.broadcastChangedWorkspaceThreads(prevThreadSigs);
      }
    })().finally(() => {
      if (this.workspacesDirBgRefreshInFlight === task) {
        this.workspacesDirBgRefreshInFlight = null;
      }
    });
    this.workspacesDirBgRefreshInFlight = task;
    return task;
  }

  async createWorkspace(options: CreateWorkspaceOptions): Promise<WorkspaceDescriptor> {
    this.host.assertReady();
    if (typeof this.host.client.createWorkspace !== "function") {
      throw createDaemonError("UNSUPPORTED_BY_BACKEND", "Connected Paseo host does not support workspace creation");
    }

    let source: Record<string, unknown>;
    if (options.kind === "directory") {
      let targetPath = options.path?.trim();
      if (!targetPath && options.projectId) {
        let proj = this.projects.get(options.projectId);
        if (!proj) {
          await this.refreshProjectsCache();
          proj = this.projects.get(options.projectId);
        }
        targetPath = proj?.rootPath;
        if (!targetPath) {
          for (const ws of this.workspaces.values()) {
            if (ws.projectId === options.projectId && ws.cwd) {
              targetPath = ws.cwd;
              break;
            }
          }
        }
      }
      if (!targetPath) {
        throw createDaemonError("INVALID_WORKSPACE", "Directory workspace requires a path or a known projectId");
      }
      source = {
        kind: "directory",
        path: toHostOsPath(targetPath),
        ...(options.projectId ? { projectId: options.projectId } : {}),
      };
    } else {
      const cwd = options.path?.trim() ? toHostOsPath(options.path.trim()) : undefined;
      if (!cwd && !options.projectId) {
        throw createDaemonError("INVALID_WORKSPACE", "Worktree workspace requires a projectId or repository path");
      }
      const action = options.mode ?? "branch-off";
      source = {
        kind: "worktree",
        ...(cwd ? { cwd } : {}),
        ...(options.projectId ? { projectId: options.projectId } : {}),
        action,
        ...(options.branchName
          ? action === "checkout"
            ? { refName: options.branchName, branchName: options.branchName }
            : { branchName: options.branchName }
          : {}),
        ...(options.baseBranch ? { baseBranch: options.baseBranch } : {}),
      };
    }

    const res = await this.host.client.createWorkspace({
      source,
      ...(options.title?.trim() ? { title: options.title.trim() } : {}),
    });
    if (typeof res?.error === "string" && res.error.trim().length > 0) {
      throw createDaemonError("CREATE_WORKSPACE_FAILED", res.error.trim());
    }

    let rawWs = res?.creation?.workspace ?? res?.workspace ?? null;
    const createdId = res?.creation?.workspaceId?.trim() || rawWs?.id?.trim();
    if (!rawWs && createdId && typeof this.host.client.findWorkspace === "function") {
      rawWs = await this.host.client.findWorkspace(createdId).catch(() => null);
    }
    if (!rawWs && createdId) {
      await this.refreshWorkspacesCache({ forceFresh: true });
      const cached = this.workspaces.get(createdId);
      if (cached) {
        this.broadcastWorkspaceDirectory();
        return cached;
      }
    }
    if (!rawWs || !isVisiblePaseoWorkspace(rawWs)) {
      throw createDaemonError("CREATE_WORKSPACE_FAILED", "Paseo did not return the created workspace details");
    }
    this.workspaceSupportDetected = true;
    if (!this.workspaceObservation && !this.host.isShuttingDown()) {
      this.startWorkspaceObservation();
    }
    const desc = this.upsertWorkspaceFromPaseo(rawWs, true);
    if (!desc) {
      throw createDaemonError("CREATE_WORKSPACE_FAILED", "Created workspace is not visible");
    }
    return desc;
  }

  async renameWorkspace(workspaceId: string, titleInput: string): Promise<WorkspaceDescriptor> {
    this.host.assertReady();
    if (typeof this.host.client.setWorkspaceTitle !== "function") {
      throw createDaemonError("UNSUPPORTED_BY_BACKEND", "Connected Paseo host does not support workspace renaming");
    }
    const cleanId = workspaceId.trim();
    const trimmed = titleInput.trim();
    if (!cleanId) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", "Workspace ID must not be empty");
    }
    if (!trimmed) {
      throw createDaemonError("INVALID_TITLE", "Workspace title must not be empty");
    }
    let existing = this.workspaces.get(cleanId);
    if (!existing && typeof this.host.client.findWorkspace === "function") {
      const found = await this.host.client.findWorkspace(cleanId).catch(() => null);
      if (found && isVisiblePaseoWorkspace(found)) {
        existing = this.upsertWorkspaceFromPaseo(found, false) ?? undefined;
      }
    }
    if (!existing) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", `Workspace not found in Paseo: ${cleanId}`);
    }
    const res = await this.host.client.setWorkspaceTitle(cleanId, trimmed);
    if (res && res.accepted === false) {
      throw createDaemonError("RENAME_WORKSPACE_FAILED", res.error?.trim() || "Failed to rename workspace in Paseo");
    }
    const latest = this.workspaces.get(cleanId);
    if (!latest) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", `Workspace was removed during rename: ${cleanId}`);
    }
    this.workspaceMutationEpoch += 1;
    const updated: WorkspaceDescriptor = {
      ...latest,
      title: clipStringBounded(res?.title?.trim() || trimmed, 160),
    };
    this.workspaces.set(cleanId, updated);
    this.broadcastWorkspaceDirectory();
    this.broadcastThreadsForWorkspace(cleanId);
    return updated;
  }

  async archiveWorkspace(workspaceId: string): Promise<{ archived: true; workspaceId: string }> {
    this.host.assertReady();
    if (typeof this.host.client.archiveWorkspace !== "function") {
      throw createDaemonError("UNSUPPORTED_BY_BACKEND", "Connected Paseo host does not support workspace archiving");
    }
    const cleanId = workspaceId.trim();
    if (!cleanId) {
      throw createDaemonError("WORKSPACE_NOT_FOUND", "Workspace ID must not be empty");
    }
    if (!this.workspaces.has(cleanId) && typeof this.host.client.findWorkspace === "function") {
      const found = await this.host.client.findWorkspace(cleanId).catch(() => null);
      if (!found || !isVisiblePaseoWorkspace(found)) {
        throw createDaemonError("WORKSPACE_NOT_FOUND", `Workspace not found in Paseo: ${cleanId}`);
      }
    }
    const res = await this.host.client.archiveWorkspace(cleanId);
    if (res && typeof res === "object") {
      if (typeof res.error === "string" && res.error.trim().length > 0) {
        throw createDaemonError("ARCHIVE_WORKSPACE_FAILED", res.error.trim());
      }
      if (res.canceled === true) {
        throw createDaemonError("ARCHIVE_WORKSPACE_FAILED", "Workspace archive was canceled");
      }
      if ("archivedAt" in res && (res.archivedAt === null || res.archivedAt === "")) {
        throw createDaemonError("ARCHIVE_WORKSPACE_FAILED", "Workspace could not be archived");
      }
    }
    this.workspaceMutationEpoch += 1;
    this.workspaces.delete(cleanId);
    for (const [tid, state] of Array.from(this.host.threads.entries())) {
      if (state.agent.workspaceId?.trim() === cleanId) {
        this.host.removeAgentState(tid, true);
      }
    }
    this.broadcastWorkspaceDirectory();
    return { archived: true, workspaceId: cleanId };
  }

  shutdown(): Promise<void>[] {
    const releases: Promise<void>[] = [];
    try {
      this.workspaceUnsubscribe?.();
    } catch {
      // ignore
    }
    this.workspaceUnsubscribe = null;
    this.workspaceObservationHealthy = false;
    if (this.workspaceObsRetryTimer) {
      clearTimeout(this.workspaceObsRetryTimer);
      this.workspaceObsRetryTimer = undefined;
    }
    if (this.workspaceObservation) {
      const obs = this.workspaceObservation;
      this.workspaceObservation = null;
      releases.push(obs.release().catch(() => undefined));
    }
    return releases;
  }
}
