import { createBridgeError } from "@kiteon/bridge-sdk";
import { ClientSubscriber } from "@kiteon/daemon";
import { EngineDescriptor, EngineSegment, ProjectDescriptor, ThreadSummary, WorkspaceDescriptor } from "@kiteon/protocol";
import { OrcaCatalogCache } from "./orca-catalog.js";
import { saveOrcaPairingCredentials } from "./orca-pairing.js";
import { OrcaCipherSuite, OrcaPairingCredentials } from "./orca-types.js";

export function broadcastThreadUpdated(
  clients: ReadonlySet<ClientSubscriber>,
  thread: ThreadSummary,
): void {
  if (clients.size === 0) return;
  const msg = { type: "thread_updated" as const, thread };
  for (const sub of clients) sub.send(msg);
}

export function broadcastThreadDeleted(
  clients: ReadonlySet<ClientSubscriber>,
  threadId: string,
): void {
  if (clients.size === 0) return;
  const msg = { type: "thread_deleted" as const, threadId };
  for (const sub of clients) sub.send(msg);
}

export function broadcastWorkspacesUpdated(
  clients: ReadonlySet<ClientSubscriber>,
  directory: { projects: ProjectDescriptor[]; workspaces: WorkspaceDescriptor[] },
): void {
  if (clients.size === 0) return;
  const msg = { type: "workspaces_updated" as const, projects: directory.projects, workspaces: directory.workspaces };
  for (const sub of clients) sub.send(msg);
}

export function broadcastEnginesUpdated(
  clients: ReadonlySet<ClientSubscriber>,
  engines: EngineDescriptor[],
  defaultEngineId: string,
): void {
  if (clients.size === 0) return;
  const msg = { type: "engines_updated" as const, engines, defaultEngineId };
  for (const sub of clients) sub.send(msg);
}

function threadDigest(t: ThreadSummary): string {
  return JSON.stringify([
    t.title,
    t.status,
    t.cwd,
    t.activeEngineId,
    t.workspaceId ?? "",
    t.workspaceTitle ?? "",
    t.branch ?? "",
    t.workspaceCategory ?? "",
    t.isHomeThread === true,
    t.latestSeq,
  ]);
}

export function snapshotThreadDigests(threads: readonly ThreadSummary[]): Map<string, string> {
  const out = new Map<string, string>();
  for (const t of threads) {
    out.set(t.threadId, threadDigest(t));
  }
  return out;
}

export function diffAndBroadcastThreads(
  clients: ReadonlySet<ClientSubscriber>,
  prevDigests: ReadonlyMap<string, string>,
  nextThreads: readonly ThreadSummary[],
): void {
  if (clients.size === 0) return;
  const nextIds = new Set<string>();
  for (const t of nextThreads) {
    nextIds.add(t.threadId);
    const prev = prevDigests.get(t.threadId);
    if (prev !== threadDigest(t)) {
      broadcastThreadUpdated(clients, t);
    }
  }
  for (const prevId of prevDigests.keys()) {
    if (!nextIds.has(prevId)) {
      broadcastThreadDeleted(clients, prevId);
    }
  }
}

export function snapshotWorkspacesKey(
  catalog: OrcaCatalogCache,
  includeBotHome: boolean,
): string {
  const dir = catalog.listProjectsAndWorkspaces(includeBotHome);
  return JSON.stringify([
    dir.projects.map((p) => [p.projectId, p.name]),
    dir.workspaces.map((w) => [
      w.workspaceId,
      w.title,
      w.cwd,
      w.branch ?? "",
      w.projectId ?? "",
      w.parentWorkspaceId ?? "",
      w.unread === true,
      w.dirtyCount ?? 0,
      w.category ?? "",
    ]),
  ]);
}

/**
 * Resolves the required `repo` selector for Orca `worktree.create` from catalog metadata.
 */
export function resolveOrcaWorktreeRepoSelector(
  catalog: OrcaCatalogCache,
  projectId?: string,
  fallbackPath?: string,
): string {
  if (projectId) {
    const project = catalog.projects.get(projectId);
    if (project) {
      for (const repoId of project.sourceRepoIds) {
        const repo = catalog.repos.get(repoId);
        if (repo?.path) return repo.path;
        if (repo?.id) return repo.id;
        if (repoId) return repoId;
      }
    }
    const directRepo = catalog.repos.get(projectId);
    if (directRepo?.path) return directRepo.path;
    if (directRepo?.id) return directRepo.id;
    for (const wt of catalog.worktrees.values()) {
      if (wt.projectId === projectId) {
        if (wt.repoId) {
          const repo = catalog.repos.get(wt.repoId);
          if (repo?.path) return repo.path;
          return wt.repoId;
        }
        if (wt.path) return wt.path;
      }
    }
  }
  if (fallbackPath?.trim()) {
    return fallbackPath.trim();
  }
  if (projectId) {
    return projectId;
  }
  throw createBridgeError(
    "INVALID_REQUEST",
    "Orca worktree.create requires a valid repository selector (projectId or path)",
  );
}

export function persistOrcaPreferredCipher(params: {
  dataDir: string;
  creds: OrcaPairingCredentials | null;
  capabilities: readonly string[] | undefined;
  activeCipher: OrcaCipherSuite;
  onLog?: (level: "info" | "warn" | "error", message: string) => void;
}): void {
  if (!params.creds) return;
  const hostSupportsGcm = params.capabilities?.includes("pairing.e2ee-v2-aes256gcm.v1") === true;
  const nextPreferred: OrcaCipherSuite = hostSupportsGcm ? "aes-256-gcm" : params.activeCipher;
  if (nextPreferred === params.creds.preferredCipher) return;
  params.creds.preferredCipher = nextPreferred;
  params.creds.updatedAt = Date.now();
  try {
    saveOrcaPairingCredentials(params.dataDir, params.creds);
  } catch (err) {
    params.onLog?.("warn", `Failed to persist updated preferredCipher: ${err instanceof Error ? err.message : String(err)}`);
  }
}

export function buildOrcaThreadSummary(params: {
  catalog: OrcaCatalogCache;
  includeBotHome: boolean;
  threadId: string;
  latestSeq: number;
  defaultEngineId: string;
  hasPendingPermissions: boolean;
}): ThreadSummary {
  const existing = params.catalog.listVisibleThreads(params.includeBotHome).find((t) => t.threadId === params.threadId);
  if (existing) return { ...existing, latestSeq: params.latestSeq };
  const now = Date.now();
  return {
    threadId: params.threadId,
    title: params.threadId,
    cwd: "",
    activeSegmentId: "seg_1",
    activeEngineId: params.defaultEngineId,
    status: params.hasPendingPermissions ? "waiting_permission" : "idle",
    latestSeq: params.latestSeq,
    createdAt: now,
    updatedAt: now,
  };
}

export function buildOrcaSegments(summary: ThreadSummary): EngineSegment[] {
  return [{ segmentId: "seg_1", engineId: summary.activeEngineId, engineSessionId: summary.threadId, cwd: summary.cwd, startedAt: summary.createdAt }];
}
