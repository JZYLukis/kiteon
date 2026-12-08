import fs from "node:fs";
import path from "node:path";
import {
  BackendCapabilitiesSnapshot,
  EngineDescriptor,
  EngineRuntimeCapabilities,
  SessionConfigSnapshot,
  toHostOsPath,
  VerificationTier,
} from "@kiteon/protocol";
import { AcpClient, AcpEngineConfig, JsonRpcNotification } from "../acp/acp-client.js";
import { EventJournal } from "../store/event-journal.js";
import {
  EarlyNotificationBuffer,
  extractEngineModelCatalog,
  extractInitialConfig,
  mergeConfigOptions,
  mergeEarlyConfigNotifications,
  parseConfigOptions,
} from "./daemon-acp-parsers.js";

export const DEFAULT_AGY_ENGINE: AcpEngineConfig = {
  id: "agy",
  name: "Antigravity (agy)",
  command: "agy",
  args: ["acp", "--stdio", "--disable-telemetry"],
};

export interface AcpHandshakeProbeResult {
  engineId: string;
  ok: boolean;
  latencyMs: number;
  capabilities?: EngineRuntimeCapabilities;
  authRequired: boolean;
  authMethods?: string[];
  modelsCount?: number;
  error?: string;
}

const AUTH_ERROR_RE =
  /\b(auth(?:enticat\w*|oriz\w*)?|login|log\s+in|sign\s+in|api[_\s-]?key|token\s+(?:expired|invalid|missing)|credentials?|unauthenticated|unauthorized|401)\b/i;

export function isLikelyAuthError(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err ?? "");
  return AUTH_ERROR_RE.test(msg);
}

export function engineVerificationTier(engineId: string): VerificationTier {
  return engineId === "agy" || engineId === "zcode" ? "gate0_verified" : "unverified_custom";
}

/**
 * Performs a bounded, non-destructive ACP handshake probe (`initialize` + `session/new`)
 * against an engine configuration, returning detected capabilities, auth requirements,
 * and actionable diagnostics without modifying persistent thread history.
 */
export async function probeAcpEngineConfig(
  engineConfig: AcpEngineConfig,
  probeCwd: string,
  options: { timeoutMs?: number } = {},
): Promise<AcpHandshakeProbeResult> {
  const started = Date.now();
  const timeoutMs = Math.max(2_000, Math.min(options.timeoutMs ?? 12_000, 30_000));
  fs.mkdirSync(probeCwd, { recursive: true, mode: 0o700 });

  const acp = new AcpClient(engineConfig, probeCwd);
  const earlyNotifications = new EarlyNotificationBuffer();
  const onNotif = (notif: JsonRpcNotification) => {
    earlyNotifications.push(notif);
  };
  const stderrChunks: string[] = [];
  const onStderr = (chunk: string) => {
    if (stderrChunks.join("").length < 2048) {
      stderrChunks.push(chunk);
    }
  };
  acp.on("notification", onNotif);
  acp.on("stderr", onStderr);

  let timer: NodeJS.Timeout | undefined;
  const withTimeout = <T>(p: Promise<T>, step: string): Promise<T> =>
    new Promise<T>((resolve, reject) => {
      timer = setTimeout(() => {
        reject(new Error(`ACP ${step} timed out after ${timeoutMs}ms`));
      }, timeoutMs);
      p.then(
        (v) => {
          if (timer) clearTimeout(timer);
          resolve(v);
        },
        (e) => {
          if (timer) clearTimeout(timer);
          reject(e);
        },
      );
    });

  try {
    await withTimeout(acp.initialize(), "initialize");
    const initCaps = acp.initCapabilities ?? { probedAt: Date.now() };
    try {
      const newRes = await withTimeout(acp.newSession(probeCwd), "session/new");
      const config = extractInitialConfig(newRes);
      mergeEarlyConfigNotifications(config, earlyNotifications.values());
      const extracted = extractEngineModelCatalog(config, newRes);
      const finalCaps: EngineRuntimeCapabilities = {
        ...initCaps,
        requiresAuth: false,
        probedAt: Date.now(),
      };
      return {
        engineId: engineConfig.id,
        ok: true,
        latencyMs: Date.now() - started,
        capabilities: finalCaps,
        authRequired: false,
        ...(finalCaps.authMethods ? { authMethods: finalCaps.authMethods } : {}),
        modelsCount: extracted.models.length,
      };
    } catch (sessionErr) {
      const authRequired =
        isLikelyAuthError(sessionErr) || Boolean(initCaps.authMethods && initCaps.authMethods.length > 0);
      const errText = sessionErr instanceof Error ? sessionErr.message : String(sessionErr);
      const finalCaps: EngineRuntimeCapabilities = {
        ...initCaps,
        requiresAuth: authRequired,
        probedAt: Date.now(),
      };
      return {
        engineId: engineConfig.id,
        ok: false,
        latencyMs: Date.now() - started,
        capabilities: finalCaps,
        authRequired,
        ...(finalCaps.authMethods ? { authMethods: finalCaps.authMethods } : {}),
        error: errText,
      };
    }
  } catch (err) {
    const rawErr = err instanceof Error ? err.message : String(err);
    const stderrHint = stderrChunks.join("").trim().slice(0, 240);
    const combined = stderrHint && !rawErr.includes(stderrHint) ? `${rawErr} (${stderrHint})` : rawErr;
    return {
      engineId: engineConfig.id,
      ok: false,
      latencyMs: Date.now() - started,
      authRequired: isLikelyAuthError(combined),
      error: combined,
    };
  } finally {
    if (timer) clearTimeout(timer);
    acp.off("notification", onNotif);
    acp.off("stderr", onStderr);
    await acp.close();
  }
}

export function buildAcpBackendCapabilities(engineIds: string[]): BackendCapabilitiesSnapshot {
  const hasVerifiedEngines = engineIds.some((id) => id === "agy" || id === "zcode");
  const hasCustomEngines = engineIds.some((id) => id !== "agy" && id !== "zcode");
  const protocolSummary =
    hasVerifiedEngines && hasCustomEngines
      ? "Standard ACP over stdio (Gate-0 verified engines + user-configured custom ACP CLI)"
      : hasCustomEngines
        ? "Standard ACP over stdio (user-configured custom ACP CLI)"
        : "Standard ACP over stdio (agy acp / zcode-acp)";

  return {
    schemaVersion: 1,
    backendId: "acp",
    displayName: "Native ACP Host",
    continuityMode: "headless_local",
    protocolSummary,
    deleteSemantics: "delete",
    verificationTier: hasVerifiedEngines && !hasCustomEngines ? "gate0_verified" : "unverified_custom",
    capabilities: {
      compliantAccess: { level: "native" },
      sessionCrud: { level: "native" },
      turnStreaming: { level: "native" },
      losslessSync: { level: "native" },
      liveDesktopContinuity: {
        level: "unsupported",
        reason:
          "Local repository files and git state stay shared on disk, while the conversation timeline lives in Kiteon Daemon rather than a desktop GUI sidebar.",
      },
      processTransparency: { level: "native" },
      structuredDiff: { level: "native" },
      permissionApproval: {
        level: "native",
        reason:
          "Tool approvals use ACP session/request_permission with daemon multi-client arbitration; structured question/plan cards depend on the active ACP engine.",
      },
      runtimeControls: { level: "native" },
      imageAttachments: { level: "native" },
      historyPagination: { level: "native" },
      commandsAndContext: { level: "native" },
      workspaceHierarchy: {
        level: "unsupported",
        reason: "Native ACP organizes threads cleanly by working directory (cwd) without workspace/worktree hierarchy.",
      },
      crossEngineHandoff: { level: "native" },
      providerUsage: {
        level: "partial",
        reason:
          "Reports local daemon activity summary only; standard ACP does not expose upstream subscription quota windows.",
      },
    },
  };
}

export interface DaemonEngineCatalogHost {
  readonly dataDir: string;
  readonly journal: EventJournal;
  readonly engines: ReadonlyMap<string, AcpEngineConfig>;
  readonly defaultEngineId: string;
  readonly trackStartingClient: (acp: AcpClient) => () => void;
  readonly isShuttingDown: () => boolean;
  readonly broadcastEnginesUpdated: () => void;
}

export class DaemonEngineCatalogController {
  private readonly probingEngines = new Map<string, Promise<void>>();

  constructor(private readonly host: DaemonEngineCatalogHost) {}

  listEngines(): { engines: EngineDescriptor[]; defaultEngineId: string } {
    const engines: EngineDescriptor[] = Array.from(this.host.engines.values()).map((eng) => {
      const cat = this.host.journal.getEngineCatalog(eng.id);
      return {
        id: eng.id,
        name: eng.name ?? eng.id,
        isDefault: eng.id === this.host.defaultEngineId,
        verificationTier: engineVerificationTier(eng.id),
        ...(cat && cat.models.length > 0 ? { models: cat.models } : {}),
        ...(cat?.defaultModelId ? { defaultModelId: cat.defaultModelId } : {}),
        ...(cat?.lastModelId ? { lastModelId: cat.lastModelId } : {}),
        ...(cat && cat.updatedAt > 0 ? { modelsUpdatedAt: cat.updatedAt } : {}),
        ...(cat?.capabilities ? { capabilities: cat.capabilities } : {}),
      };
    });
    return { engines, defaultEngineId: this.host.defaultEngineId };
  }

  recordEngineCapabilities(engineId: string, acp: AcpClient, overrides?: Partial<EngineRuntimeCapabilities>): void {
    const base = acp.initCapabilities;
    if (!base && !overrides) return;
    const merged: EngineRuntimeCapabilities = {
      ...(base ?? {}),
      ...(overrides ?? {}),
      probedAt: Date.now(),
    };
    if (this.host.journal.upsertEngineCapabilities(engineId, merged)) {
      this.host.broadcastEnginesUpdated();
    }
  }

  /**
   * Probes configured ACP engines once on setup (or on explicit `force: true`
   * refresh) to discover available model lists and default models, persisting
   * the catalog in `EventJournal` for instant subsequent engine switches.
   */
  async probeEngineModels(
    options: { engineId?: string; force?: boolean; cwd?: string } = {},
  ): Promise<{ engines: EngineDescriptor[]; defaultEngineId: string }> {
    if (this.host.isShuttingDown()) {
      const err = new Error("Daemon is shutting down") as Error & { code?: string };
      err.code = "SHUTTING_DOWN";
      throw err;
    }
    const explicitSingle = options.engineId !== undefined;
    if (explicitSingle && !this.host.engines.has(options.engineId!)) {
      const err = new Error(`Unknown ACP engine: ${options.engineId}`) as Error & { code?: string };
      err.code = "UNKNOWN_ENGINE";
      throw err;
    }

    const targetIds = explicitSingle ? [options.engineId!] : Array.from(this.host.engines.keys());
    const probeCwd = options.cwd
      ? path.resolve(toHostOsPath(options.cwd))
      : path.join(this.host.dataDir, "probe-workspace");
    fs.mkdirSync(probeCwd, { recursive: true, mode: 0o700 });

    const tasks = targetIds.map(async (id) => {
      const cached = this.host.journal.getEngineCatalog(id);
      if (!options.force && cached && cached.models.length > 0 && cached.capabilities !== undefined) {
        return;
      }
      const inflight = this.probingEngines.get(id);
      if (inflight) {
        await inflight;
        return;
      }
      const engineConfig = this.host.engines.get(id)!;
      const run = this.probeSingleEngine(engineConfig, probeCwd).finally(() => {
        if (this.probingEngines.get(id) === run) {
          this.probingEngines.delete(id);
        }
      });
      this.probingEngines.set(id, run);
      if (explicitSingle) {
        await run;
      } else {
        await run.catch(() => {
          // Non-fatal during bulk startup probe: unavailable engines refresh on first real use
        });
      }
    });

    await Promise.all(tasks);
    return this.listEngines();
  }

  private async probeSingleEngine(engineConfig: AcpEngineConfig, probeCwd: string): Promise<void> {
    if (this.host.isShuttingDown()) return;
    const acp = new AcpClient(engineConfig, probeCwd);
    const untrackClient = this.host.trackStartingClient(acp);
    const earlyNotifications = new EarlyNotificationBuffer();
    const onEarlyNotif = (notif: JsonRpcNotification) => {
      earlyNotifications.push(notif);
    };
    acp.on("notification", onEarlyNotif);
    try {
      await acp.initialize();
      if (this.host.isShuttingDown()) return;
      this.recordEngineCapabilities(engineConfig.id, acp);
      try {
        const newRes = await acp.newSession(probeCwd);
        if (this.host.isShuttingDown()) return;
        this.recordEngineCapabilities(engineConfig.id, acp, { requiresAuth: false });
        const config = extractInitialConfig(newRes);
        mergeEarlyConfigNotifications(config, earlyNotifications.values());
        this.recordEngineCatalog(engineConfig.id, config, newRes, { updateDefault: true });
      } catch (sessionErr) {
        if (isLikelyAuthError(sessionErr)) {
          this.recordEngineCapabilities(engineConfig.id, acp, { requiresAuth: true });
        }
        throw sessionErr;
      }
    } finally {
      acp.off("notification", onEarlyNotif);
      untrackClient();
      await acp.close();
    }
  }

  recordEngineCatalog(
    engineId: string,
    config: SessionConfigSnapshot,
    rawSessionRes?: Record<string, unknown>,
    opts: { updateDefault?: boolean; explicitLastModelId?: string } = {},
  ): void {
    const extracted = extractEngineModelCatalog(config, rawSessionRes);
    let changed = false;
    if (extracted.models.length > 0 || (opts.updateDefault && extracted.defaultModelId)) {
      if (
        this.host.journal.upsertEngineModels(
          engineId,
          extracted.models,
          opts.updateDefault ? extracted.defaultModelId : undefined,
          { preserveRicherList: !opts.updateDefault },
        )
      ) {
        changed = true;
      }
    }
    if (opts.explicitLastModelId) {
      if (this.host.journal.setEngineLastModel(engineId, opts.explicitLastModelId)) {
        changed = true;
      }
    }
    if (changed) {
      this.host.broadcastEnginesUpdated();
    }
  }

  async applyInitialRequestedModel(
    acp: AcpClient,
    engineSessionId: string,
    engineId: string,
    config: SessionConfigSnapshot,
    rawSessionRes: Record<string, unknown> | undefined,
    requestedModelId: string | undefined,
  ): Promise<void> {
    // Always refresh cached models + true engine default BEFORE overriding the active model.
    this.recordEngineCatalog(engineId, config, rawSessionRes, { updateDefault: true });
    const cleanModel = requestedModelId?.trim();
    if (!cleanModel) return;

    if (config.currentModelId === cleanModel) {
      this.recordEngineCatalog(engineId, config, undefined, { explicitLastModelId: cleanModel });
      return;
    }

    const modelOptionId = config.configOptions.find((o) => o.id === "model" || o.category === "model")?.id ?? "model";

    try {
      const res = await acp.setConfigOption(engineSessionId, modelOptionId, cleanModel);
      if (this.host.isShuttingDown()) return;
      if (Array.isArray(res.configOptions)) {
        config.configOptions = mergeConfigOptions(config.configOptions, parseConfigOptions(res.configOptions));
      } else {
        for (const opt of config.configOptions) {
          if (opt.id === modelOptionId || opt.id === "model" || opt.category === "model") {
            opt.currentValue = cleanModel;
          }
        }
      }
      const modelOpt = config.configOptions.find(
        (o) => o.id === modelOptionId || o.id === "model" || o.category === "model",
      );
      config.currentModelId = modelOpt?.currentValue || cleanModel;
      this.recordEngineCatalog(engineId, config, undefined, { explicitLastModelId: config.currentModelId });
    } catch {
      // Stale or unsupported cached model: gracefully keep the engine's live default
      // (fresh model catalog from newSession has already replaced stale cached entries).
    }
  }
}
