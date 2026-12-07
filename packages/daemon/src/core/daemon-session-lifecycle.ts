import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {
  EngineSegment,
  normalizeAgentPath,
  SessionConfigSnapshot,
  ThreadSummary,
  toHostOsPath,
} from "@kiteon/protocol";
import { AcpClient, AcpEngineConfig, JsonRpcNotification } from "../acp/acp-client.js";
import { createDaemonError } from "./backend.js";
import {
  attachAcpHandlers,
  DaemonRuntimeHost,
  detachRuntime,
  dispatchNotification,
  installWorkspaceFsHandlers,
  ThreadRuntime,
} from "./daemon-acp-bridge.js";
import {
  EarlyNotificationBuffer,
  extractInitialConfig,
  mergeEarlyConfigNotifications,
  pathLeaf,
  sanitizeThreadTitle,
} from "./daemon-acp-parsers.js";
import { DaemonEngineCatalogController, isLikelyAuthError } from "./daemon-engine-catalog.js";
import { buildHandoffContext } from "./handoff.js";

export interface DaemonSessionLifecycleHost extends DaemonRuntimeHost {
  readonly engines: Map<string, AcpEngineConfig>;
  readonly defaultEngineId: string;
  readonly ensuringRuntimes: Map<string, Promise<ThreadRuntime>>;
  readonly startingClients: Set<AcpClient>;
  readonly deletingThreads: Set<string>;
  readonly engineCatalog: DaemonEngineCatalogController;
}

export async function createThreadSession(
  host: DaemonSessionLifecycleHost,
  cwdInput: string,
  engineId?: string,
  title?: string,
  modelId?: string,
  workspaceId?: string,
): Promise<ThreadSummary> {
  if (typeof workspaceId === "string" && workspaceId.trim().length > 0) {
    throw createDaemonError(
      "UNSUPPORTED_BY_BACKEND",
      "Native ACP does not support workspaceId; create threads by cwd instead",
    );
  }
  const chosenEngineId = engineId ?? host.defaultEngineId;
  const engineConfig = host.engines.get(chosenEngineId);
  if (!engineConfig) {
    throw new Error(`Unknown ACP engine: ${chosenEngineId}`);
  }

  const hostCwd = path.resolve(toHostOsPath(cwdInput));
  if (!fs.existsSync(hostCwd) || !fs.statSync(hostCwd).isDirectory()) {
    throw new Error(`Workspace directory does not exist: ${cwdInput}`);
  }
  const canonicalCwd = normalizeAgentPath(hostCwd);

  const threadId = `thr_${crypto.randomBytes(8).toString("hex")}`;
  const segmentId = `seg_${crypto.randomBytes(6).toString("hex")}`;

  const acp = new AcpClient(engineConfig, hostCwd);
  let activeRuntime: ThreadRuntime | null = null;
  installWorkspaceFsHandlers(host, acp, hostCwd, () => activeRuntime);
  host.startingClients.add(acp);
  const earlyNotifications = new EarlyNotificationBuffer();
  const onEarlyNotif = (notif: JsonRpcNotification) => {
    earlyNotifications.push(notif);
  };
  acp.on("notification", onEarlyNotif);

  let newRes: Record<string, unknown>;
  try {
    await acp.initialize();
    if (host.isShuttingDown()) {
      throw new Error("Daemon is shutting down");
    }
    host.engineCatalog.recordEngineCapabilities(chosenEngineId, acp);
    try {
      newRes = await acp.newSession(hostCwd);
    } catch (sessionErr) {
      if (isLikelyAuthError(sessionErr)) {
        host.engineCatalog.recordEngineCapabilities(chosenEngineId, acp, { requiresAuth: true });
      }
      throw sessionErr;
    }
    if (host.isShuttingDown()) {
      throw new Error("Daemon is shutting down");
    }
    host.engineCatalog.recordEngineCapabilities(chosenEngineId, acp, { requiresAuth: false });
  } catch (err) {
    acp.off("notification", onEarlyNotif);
    host.startingClients.delete(acp);
    await acp.close();
    throw err;
  }

  const engineSessionId = typeof newRes.sessionId === "string" ? newRes.sessionId : "";
  if (!engineSessionId) {
    acp.off("notification", onEarlyNotif);
    host.startingClients.delete(acp);
    await acp.close();
    throw new Error("ACP session/new did not return a sessionId");
  }

  const now = Date.now();
  const earlyList = earlyNotifications.values();
  const initialConfig = extractInitialConfig(newRes);
  mergeEarlyConfigNotifications(initialConfig, earlyList);
  await host.engineCatalog.applyInitialRequestedModel(
    acp,
    engineSessionId,
    chosenEngineId,
    initialConfig,
    newRes,
    modelId,
  );
  if (host.isShuttingDown()) {
    acp.off("notification", onEarlyNotif);
    host.startingClients.delete(acp);
    await acp.close();
    throw new Error("Daemon is shutting down");
  }

  const segment: EngineSegment = {
    segmentId,
    engineId: chosenEngineId,
    engineSessionId,
    cwd: canonicalCwd,
    startedAt: now,
    ...(initialConfig.currentModelId ? { modelId: initialConfig.currentModelId } : {}),
    ...(initialConfig.currentModeId ? { modeId: initialConfig.currentModeId } : {}),
  };

  const summary: ThreadSummary = {
    threadId,
    title: sanitizeThreadTitle(title) || sanitizeThreadTitle(pathLeaf(canonicalCwd)) || "Workspace",
    cwd: canonicalCwd,
    activeSegmentId: segmentId,
    activeEngineId: chosenEngineId,
    status: "idle",
    latestSeq: 0,
    createdAt: now,
    updatedAt: now,
  };

  host.journal.createThread(summary, segment, initialConfig);

  const runtime: ThreadRuntime = {
    threadId,
    segmentId,
    engineId: chosenEngineId,
    engineSessionId,
    client: acp,
    inFlightTurn: false,
    pendingPermissions: new Map(),
    config: initialConfig,
  };
  activeRuntime = runtime;
  host.startingClients.delete(acp);
  host.runtimes.set(threadId, runtime);
  acp.off("notification", onEarlyNotif);
  attachAcpHandlers(host, runtime);

  host.appendAndBroadcast(threadId, segmentId, "segment_started", {
    engineId: chosenEngineId,
    engineSessionId,
    cwd: canonicalCwd,
    ...(initialConfig.currentModelId ? { modelId: initialConfig.currentModelId } : {}),
    ...(initialConfig.currentModeId ? { modeId: initialConfig.currentModeId } : {}),
  });

  if (initialConfig.configOptions.length > 0 || initialConfig.currentModelId || initialConfig.currentModeId) {
    host.appendAndBroadcast(threadId, segmentId, "config_update", {
      ...initialConfig,
    });
  }

  // Replay non-config early notifications emitted during session/new (e.g. available_commands_update)
  for (const notif of earlyList) {
    const su = (notif.params?.update as Record<string, unknown> | undefined)?.sessionUpdate;
    if (su === "config_option_update" || su === "current_mode_update") continue;
    dispatchNotification(host, runtime, notif);
  }

  const updated = host.journal.getThread(threadId)!;
  host.broadcastThreadUpdated(updated);
  return updated;
}

export async function rehydrateThreadRuntime(
  host: DaemonSessionLifecycleHost,
  threadId: string,
): Promise<ThreadRuntime> {
  const thread = host.journal.getThread(threadId);
  if (!thread || host.deletingThreads.has(threadId)) {
    const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
    err.code = "THREAD_NOT_FOUND";
    throw err;
  }
  const engineConfig = host.engines.get(thread.activeEngineId);
  if (!engineConfig) {
    throw new Error(`Configured ACP engine not available: ${thread.activeEngineId}`);
  }
  const hostCwd = path.resolve(toHostOsPath(thread.cwd));
  if (!fs.existsSync(hostCwd) || !fs.statSync(hostCwd).isDirectory()) {
    throw new Error(`Workspace directory no longer exists: ${thread.cwd}`);
  }

  const segments = host.journal.getSegments(threadId);
  const lastSeg = segments[segments.length - 1];
  const savedConfig = host.journal.getConfig(threadId);

  const acp = new AcpClient(engineConfig, hostCwd);
  let recoveredRuntime: ThreadRuntime | null = null;
  installWorkspaceFsHandlers(host, acp, hostCwd, () => recoveredRuntime);
  host.startingClients.add(acp);
  const earlyNotifications = new EarlyNotificationBuffer();
  const onEarlyNotif = (notif: JsonRpcNotification) => {
    earlyNotifications.push(notif);
  };
  acp.on("notification", onEarlyNotif);

  let segmentId = lastSeg?.segmentId ?? `seg_${crypto.randomBytes(6).toString("hex")}`;
  let engineSessionId = lastSeg?.engineSessionId ?? "";
  let openedNewSegment = false;
  let runtimeConfig: SessionConfigSnapshot = savedConfig;
  const loadConfigNotifications: JsonRpcNotification[] = [];

  try {
    const initRes = await acp.initialize();
    if (host.isShuttingDown()) throw new Error("Daemon is shutting down");
    host.engineCatalog.recordEngineCapabilities(thread.activeEngineId, acp);
    const caps = (initRes.agentCapabilities ?? {}) as Record<string, unknown>;
    const supportsLoad = caps.loadSession === true || caps.load_session === true;

    let loaded = false;
    if (supportsLoad && engineSessionId) {
      try {
        earlyNotifications.clear();
        await acp.loadSession(engineSessionId, hostCwd);
        if (host.isShuttingDown()) throw new Error("Daemon is shutting down");
        loaded = true;
        // Preserve config/command notifications emitted during session/load while dropping
        // historical replay text/thought/tool chunks (EventJournal is the source of truth).
        for (const notif of earlyNotifications.values()) {
          const su = (notif.params?.update as Record<string, unknown> | undefined)?.sessionUpdate;
          if (su === "available_commands_update" || su === "current_mode_update" || su === "config_option_update") {
            loadConfigNotifications.push(notif);
          }
        }
        earlyNotifications.clear();
      } catch (err) {
        if (host.isShuttingDown()) throw err;
        loaded = false;
      }
    }

    if (!loaded) {
      earlyNotifications.clear();
      const newRes = await acp.newSession(hostCwd);
      if (host.isShuttingDown()) throw new Error("Daemon is shutting down");
      engineSessionId = typeof newRes.sessionId === "string" ? newRes.sessionId : "";
      if (!engineSessionId) {
        throw new Error("ACP session/new during recovery did not return a sessionId");
      }
      segmentId = `seg_${crypto.randomBytes(6).toString("hex")}`;
      runtimeConfig = extractInitialConfig(newRes);
      mergeEarlyConfigNotifications(runtimeConfig, earlyNotifications.values());
      await host.engineCatalog.applyInitialRequestedModel(
        acp,
        engineSessionId,
        thread.activeEngineId,
        runtimeConfig,
        newRes,
        lastSeg?.modelId ?? savedConfig.currentModelId,
      );
      openedNewSegment = true;
    }
  } catch (err) {
    acp.off("notification", onEarlyNotif);
    host.startingClients.delete(acp);
    await acp.close();
    throw err;
  }

  if (host.isShuttingDown() || host.deletingThreads.has(threadId) || !host.journal.getThread(threadId)) {
    acp.off("notification", onEarlyNotif);
    host.startingClients.delete(acp);
    await acp.close();
    const err = new Error(`Thread deleted or unavailable: ${threadId}`) as Error & { code?: string };
    err.code = "THREAD_NOT_FOUND";
    throw err;
  }

  if (openedNewSegment) {
    const seg: EngineSegment = {
      segmentId,
      engineId: thread.activeEngineId,
      engineSessionId,
      cwd: thread.cwd,
      startedAt: Date.now(),
      ...(runtimeConfig.currentModelId ? { modelId: runtimeConfig.currentModelId } : {}),
      ...(runtimeConfig.currentModeId ? { modeId: runtimeConfig.currentModeId } : {}),
    };
    host.journal.addSegment(threadId, seg);
    host.journal.updateConfig(threadId, runtimeConfig);
  }

  const runtime: ThreadRuntime = {
    threadId,
    segmentId,
    engineId: thread.activeEngineId,
    engineSessionId,
    client: acp,
    inFlightTurn: false,
    pendingPermissions: new Map(),
    config: runtimeConfig,
  };
  recoveredRuntime = runtime;
  host.startingClients.delete(acp);
  host.runtimes.set(threadId, runtime);
  acp.off("notification", onEarlyNotif);
  attachAcpHandlers(host, runtime);

  if (openedNewSegment) {
    host.appendAndBroadcast(threadId, segmentId, "segment_started", {
      engineId: thread.activeEngineId,
      engineSessionId,
      cwd: thread.cwd,
      recovered: true,
    });
    if (runtimeConfig.configOptions.length > 0) {
      host.appendAndBroadcast(threadId, segmentId, "config_update", { ...runtimeConfig });
    }
    for (const notif of earlyNotifications.values()) {
      dispatchNotification(host, runtime, notif);
    }
    const updated = host.journal.getThread(threadId)!;
    host.broadcastThreadUpdated(updated);
  }

  for (const notif of loadConfigNotifications) {
    dispatchNotification(host, runtime, notif);
  }
  host.engineCatalog.recordEngineCatalog(thread.activeEngineId, runtime.config);

  if (thread.status === "error") {
    const recovered = host.journal.updateThread(threadId, { status: "idle" });
    host.broadcastThreadUpdated(recovered);
  }

  return runtime;
}

export async function switchThreadEngine(
  host: DaemonSessionLifecycleHost,
  threadId: string,
  targetEngineId: string,
  options: { modelId?: string; includeHandoffContext?: boolean; handoffNote?: string } = {},
): Promise<{ thread: ThreadSummary; segment: EngineSegment; config: SessionConfigSnapshot }> {
  if (host.isShuttingDown()) {
    const err = new Error("Daemon is shutting down") as Error & { code?: string };
    err.code = "SHUTTING_DOWN";
    throw err;
  }
  const existingThread = host.journal.getThread(threadId);
  if (!existingThread) {
    const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
    err.code = "THREAD_NOT_FOUND";
    throw err;
  }
  const targetEngine = host.engines.get(targetEngineId);
  if (!targetEngine) {
    const err = new Error(`Unknown ACP engine: ${targetEngineId}`) as Error & { code?: string };
    err.code = "UNKNOWN_ENGINE";
    throw err;
  }
  if (existingThread.activeEngineId === targetEngineId) {
    const err = new Error(`Thread is already using engine: ${targetEngineId}`) as Error & { code?: string };
    err.code = "SAME_ENGINE";
    throw err;
  }

  // Wait for any concurrent rehydration to settle before inspecting live runtime state
  const inflightEnsure = host.ensuringRuntimes.get(threadId);
  if (inflightEnsure) {
    await inflightEnsure.catch(() => {});
  }

  const oldRuntime = host.runtimes.get(threadId);
  if (oldRuntime?.inFlightTurn) {
    const err = new Error("Cannot switch engine while a turn is in progress") as Error & { code?: string };
    err.code = "TURN_IN_PROGRESS";
    throw err;
  }

  const previousEngineId = existingThread.activeEngineId;
  const hostCwd = path.resolve(toHostOsPath(existingThread.cwd));
  if (!fs.existsSync(hostCwd) || !fs.statSync(hostCwd).isDirectory()) {
    throw new Error(`Workspace directory no longer exists: ${existingThread.cwd}`);
  }

  const includeHandoff = options.includeHandoffContext !== false;
  const builtHandoff = includeHandoff
    ? await buildHandoffContext({
        thread: existingThread,
        segments: host.journal.getSegments(threadId),
        events: host.journal.readRecentEvents(threadId),
        previousEngineId,
        targetEngineId,
        cwdHost: hostCwd,
        handoffNote: options.handoffNote,
      })
    : null;

  // Spawn & initialize target engine FIRST so spawn failures leave the current engine intact!
  const newAcp = new AcpClient(targetEngine, hostCwd);
  let switchedRuntime: ThreadRuntime | null = null;
  installWorkspaceFsHandlers(host, newAcp, hostCwd, () => switchedRuntime);
  host.startingClients.add(newAcp);
  const earlyNotifications = new EarlyNotificationBuffer();
  const onEarlyNotif = (notif: JsonRpcNotification) => {
    earlyNotifications.push(notif);
  };
  newAcp.on("notification", onEarlyNotif);

  let newRes: Record<string, unknown>;
  try {
    await newAcp.initialize();
    if (host.isShuttingDown()) {
      throw new Error("Daemon is shutting down");
    }
    host.engineCatalog.recordEngineCapabilities(targetEngineId, newAcp);
    try {
      newRes = await newAcp.newSession(hostCwd);
    } catch (sessionErr) {
      if (isLikelyAuthError(sessionErr)) {
        host.engineCatalog.recordEngineCapabilities(targetEngineId, newAcp, { requiresAuth: true });
      }
      throw sessionErr;
    }
    if (host.isShuttingDown()) {
      throw new Error("Daemon is shutting down");
    }
    host.engineCatalog.recordEngineCapabilities(targetEngineId, newAcp, { requiresAuth: false });
  } catch (err) {
    newAcp.off("notification", onEarlyNotif);
    host.startingClients.delete(newAcp);
    await newAcp.close();
    throw err;
  }

  const engineSessionId = typeof newRes.sessionId === "string" ? newRes.sessionId : "";
  if (!engineSessionId) {
    newAcp.off("notification", onEarlyNotif);
    host.startingClients.delete(newAcp);
    await newAcp.close();
    throw new Error(`ACP session/new for ${targetEngineId} did not return a sessionId`);
  }

  const earlyList = earlyNotifications.values();
  const newConfig = extractInitialConfig(newRes);
  mergeEarlyConfigNotifications(newConfig, earlyList);
  await host.engineCatalog.applyInitialRequestedModel(
    newAcp,
    engineSessionId,
    targetEngineId,
    newConfig,
    newRes,
    options.modelId,
  );
  if (host.isShuttingDown()) {
    newAcp.off("notification", onEarlyNotif);
    host.startingClients.delete(newAcp);
    await newAcp.close();
    const err = new Error("Daemon is shutting down") as Error & { code?: string };
    err.code = "SHUTTING_DOWN";
    throw err;
  }

  const currentRuntime = host.runtimes.get(threadId);
  if (currentRuntime?.inFlightTurn) {
    newAcp.off("notification", onEarlyNotif);
    host.startingClients.delete(newAcp);
    await newAcp.close();
    const err = new Error("Cannot switch engine while a turn is in progress") as Error & { code?: string };
    err.code = "TURN_IN_PROGRESS";
    throw err;
  }
  if (host.deletingThreads.has(threadId) || !host.journal.getThread(threadId)) {
    newAcp.off("notification", onEarlyNotif);
    host.startingClients.delete(newAcp);
    await newAcp.close();
    const err = new Error(`Thread not found: ${threadId}`) as Error & { code?: string };
    err.code = "THREAD_NOT_FOUND";
    throw err;
  }

  // Now commit switch atomically: detach & close old runtime FIRST, then re-verify shutdown
  const runtimeToDetach = currentRuntime ?? oldRuntime;
  if (runtimeToDetach) {
    host.runtimes.delete(threadId);
    detachRuntime(host, runtimeToDetach);
    host.startingClients.add(runtimeToDetach.client);
    try {
      await runtimeToDetach.client.close();
    } finally {
      host.startingClients.delete(runtimeToDetach.client);
    }
  }

  if (host.isShuttingDown()) {
    newAcp.off("notification", onEarlyNotif);
    host.startingClients.delete(newAcp);
    await newAcp.close();
    const err = new Error("Daemon is shutting down") as Error & { code?: string };
    err.code = "SHUTTING_DOWN";
    throw err;
  }

  const segmentId = `seg_${crypto.randomBytes(6).toString("hex")}`;
  const newSegment: EngineSegment = {
    segmentId,
    engineId: targetEngineId,
    engineSessionId,
    cwd: existingThread.cwd,
    startedAt: Date.now(),
    handoffFromEngineId: previousEngineId,
    ...(newConfig.currentModelId ? { modelId: newConfig.currentModelId } : {}),
    ...(newConfig.currentModeId ? { modeId: newConfig.currentModeId } : {}),
  };

  host.journal.addSegment(threadId, newSegment);
  host.journal.updateConfig(threadId, newConfig);
  host.journal.setPendingHandoffContext(threadId, builtHandoff?.contextText);

  const newRuntime: ThreadRuntime = {
    threadId,
    segmentId,
    engineId: targetEngineId,
    engineSessionId,
    client: newAcp,
    inFlightTurn: false,
    pendingPermissions: new Map(),
    config: newConfig,
  };
  switchedRuntime = newRuntime;
  host.startingClients.delete(newAcp);
  host.runtimes.set(threadId, newRuntime);
  newAcp.off("notification", onEarlyNotif);
  attachAcpHandlers(host, newRuntime);

  host.appendAndBroadcast(threadId, segmentId, "segment_started", {
    engineId: targetEngineId,
    previousEngineId,
    engineSessionId,
    cwd: existingThread.cwd,
    handoff: true,
    handoffContextIncluded: builtHandoff !== null,
    ...(builtHandoff ? { handoffPreview: builtHandoff.preview } : {}),
    ...(newConfig.currentModelId ? { modelId: newConfig.currentModelId } : {}),
    ...(newConfig.currentModeId ? { modeId: newConfig.currentModeId } : {}),
  });

  host.appendAndBroadcast(threadId, segmentId, "config_update", {
    ...newRuntime.config,
  });

  for (const notif of earlyList) {
    const su = (notif.params?.update as Record<string, unknown> | undefined)?.sessionUpdate;
    if (su === "config_option_update" || su === "current_mode_update") continue;
    dispatchNotification(host, newRuntime, notif);
  }

  const updatedThread = host.journal.updateThread(threadId, { status: "idle" });
  host.broadcastThreadUpdated(updatedThread);

  return {
    thread: updatedThread,
    segment: newSegment,
    config: structuredClone(newRuntime.config),
  };
}
