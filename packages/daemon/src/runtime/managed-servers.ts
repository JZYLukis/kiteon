import { ChildProcess, spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import path from "node:path";
import { writeJsonAtomic } from "../store/event-journal.js";
import { buildSanitizedChildEnv } from "./child-env.js";
import { DaemonHostConfig, EffectiveSecrets } from "./host-config.js";
import { isProcessAlive } from "./instance-lock.js";
import { DaemonLogHub, redactSensitiveText } from "./log-hub.js";
import { resolveSpawnTarget } from "./win-spawn.js";

export type ManagedServerKind = "opencode" | "qwen";

export type ManagedServerState = "stopped" | "external" | "managed" | "error";

export interface ManagedServerStatus {
  kind: ManagedServerKind;
  state: ManagedServerState;
  url: string;
  pid?: number;
  startedAt?: number;
  error?: string;
}

export interface ManagedServerCommandOverride {
  command: string;
  argsPrefix?: string[];
}

export interface ManagedServerSupervisorOptions {
  dataDir?: string;
  env?: NodeJS.ProcessEnv;
  logHub?: DaemonLogHub;
  readyTimeoutMs?: number;
  commandOverrides?: Partial<Record<ManagedServerKind, ManagedServerCommandOverride>>;
}

interface OwnedProcessEntry {
  kind: ManagedServerKind;
  url: string;
  envHash: string;
  proc: ChildProcess;
  startedAt: number;
  ready: boolean;
  stderrLineRemainder: string;
  stderrTail: string[];
  exited: boolean;
  exitInfo?: string;
}

interface ManagedServerPidRecord {
  pid: number;
  kind: ManagedServerKind;
  port: number;
  url: string;
  startedAt: number;
}

interface ManagedServersStateFile {
  version: 1;
  servers: Partial<Record<ManagedServerKind, ManagedServerPidRecord>>;
}

const IPV4_MAPPED_LOOPBACK_HEX_RE = /^::ffff:7f[0-9a-f]{2}:[0-9a-f]{1,4}$/;

export function isLoopbackHostname(hostname: string): boolean {
  const lower = hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (lower === "localhost" || lower === "::1") return true;
  if (net.isIPv4(lower)) return lower.startsWith("127.");
  if (IPV4_MAPPED_LOOPBACK_HEX_RE.test(lower)) return true;
  if (lower.startsWith("::ffff:")) {
    const mapped = lower.slice(7);
    return net.isIPv4(mapped) && mapped.startsWith("127.");
  }
  return false;
}

export function formatHttpBaseUrl(host: string, port: number, basePath = ""): string {
  const cleanHost = host.replace(/^\[|\]$/g, "");
  const hostPart = cleanHost.includes(":") ? `[${cleanHost}]` : cleanHost;
  return `http://${hostPart}:${port}${basePath}`;
}

export function parseLoopbackHttpTarget(rawUrl: string): {
  host: string;
  probeHosts: string[];
  port: number;
  basePath: string;
  baseUrl: string;
} {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    throw new Error(`Invalid server URL for managed launch: ${rawUrl}`);
  }
  if (parsed.protocol !== "http:") {
    throw new Error("Managed local servers only support http:// on loopback (127.0.0.1)");
  }
  if (parsed.username || parsed.password) {
    throw new Error("Managed local server URL must not embed credentials");
  }
  if (parsed.search || parsed.hash) {
    throw new Error("Managed local server URL must not contain query parameters or fragments");
  }
  const rawHost = parsed.hostname.replace(/^\[|\]$/g, "").toLowerCase();
  if (!isLoopbackHostname(rawHost)) {
    throw new Error("Refusing to launch managed server on non-loopback host (must be 127.0.0.1, localhost, or ::1)");
  }
  const port = parsed.port ? Number(parsed.port) : 80;
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error(`Invalid port for managed server: ${rawUrl}`);
  }
  const basePath = parsed.pathname.replace(/\/+$/, "");
  if (rawHost === "::1") {
    return {
      host: "::1",
      probeHosts: ["::1"],
      port,
      basePath,
      baseUrl: formatHttpBaseUrl("::1", port, basePath),
    };
  }
  if (rawHost === "localhost") {
    return {
      host: "127.0.0.1",
      probeHosts: ["127.0.0.1", "::1"],
      port,
      basePath,
      baseUrl: formatHttpBaseUrl("127.0.0.1", port, basePath),
    };
  }
  const bindHost = net.isIPv4(rawHost) ? rawHost : "127.0.0.1";
  return {
    host: bindHost,
    probeHosts: [bindHost],
    port,
    basePath,
    baseUrl: formatHttpBaseUrl(bindHost, port, basePath),
  };
}

function probeTcp(host: string, port: number, timeoutMs = 500): Promise<boolean> {
  return new Promise((resolve) => {
    const sock = net.createConnection({ host, port });
    let settled = false;
    const finish = (ok: boolean) => {
      if (settled) return;
      settled = true;
      sock.destroy();
      resolve(ok);
    };
    sock.setTimeout(timeoutMs);
    sock.once("connect", () => finish(true));
    sock.once("timeout", () => finish(false));
    sock.once("error", () => finish(false));
  });
}

function probeHttpHealth(
  url: string,
  headers: Record<string, string>,
  timeoutMs = 1_500,
): Promise<{ reachable: boolean; ok: boolean; statusCode?: number; error?: string }> {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (res: { reachable: boolean; ok: boolean; statusCode?: number; error?: string }) => {
      if (settled) return;
      settled = true;
      resolve(res);
    };
    const req = http.request(
      url,
      {
        method: "GET",
        timeout: timeoutMs,
        headers,
      },
      (res) => {
        res.resume();
        const code = res.statusCode ?? 0;
        // 2xx means healthy; 401/403 means a server is actively listening on that port
        finish({
          reachable: code > 0,
          ok: code >= 200 && code < 300,
          statusCode: code,
          ...(code >= 400 ? { error: `HTTP ${code}` } : {}),
        });
      },
    );
    req.on("timeout", () => {
      req.destroy();
      finish({ reachable: false, ok: false, error: "Health check timed out" });
    });
    req.on("error", (err) => {
      finish({ reachable: false, ok: false, error: err.message });
    });
    req.end();
  });
}

function buildAuthHeaders(
  kind: ManagedServerKind,
  config: DaemonHostConfig,
  secrets: EffectiveSecrets,
): Record<string, string> {
  const headers: Record<string, string> = { Accept: "application/json" };
  if (kind === "opencode" && secrets.opencodePassword) {
    const user = config.opencode.username?.trim() || "opencode";
    const basic = Buffer.from(`${user}:${secrets.opencodePassword}`, "utf8").toString("base64");
    headers.Authorization = `Basic ${basic}`;
  } else if (kind === "qwen" && secrets.qwenToken) {
    headers.Authorization = `Bearer ${secrets.qwenToken}`;
  }
  return headers;
}

function healthPathForKind(kind: ManagedServerKind): string {
  return kind === "opencode" ? "/global/health" : "/health";
}

function killProcessTree(proc: ChildProcess): Promise<void> {
  if (proc.exitCode !== null || proc.killed) {
    return Promise.resolve();
  }
  return new Promise<void>((resolve) => {
    let settled = false;
    const done = () => {
      if (settled) return;
      settled = true;
      clearTimeout(fallbackTimer);
      resolve();
    };
    proc.once("close", done);
    proc.once("error", done);

    if (process.platform === "win32" && proc.pid) {
      const killer = spawn("taskkill", ["/PID", String(proc.pid), "/T", "/F"], {
        stdio: "ignore",
        windowsHide: true,
      });
      killer.on("error", () => {
        try {
          proc.kill();
        } catch {
          // ignore
        }
      });
    } else if (proc.pid) {
      try {
        process.kill(-proc.pid, "SIGTERM");
      } catch {
        try {
          proc.kill("SIGTERM");
        } catch {
          // ignore
        }
      }
      setTimeout(() => {
        if (proc.exitCode === null && proc.pid) {
          try {
            process.kill(-proc.pid, "SIGKILL");
          } catch {
            try {
              proc.kill("SIGKILL");
            } catch {
              // ignore
            }
          }
        }
      }, 2_000).unref();
    } else {
      try {
        proc.kill("SIGTERM");
      } catch {
        // ignore
      }
    }

    const fallbackTimer = setTimeout(done, 3_500);
    fallbackTimer.unref();
  });
}

async function killPidTree(pid: number): Promise<void> {
  if (!Number.isInteger(pid) || pid <= 0 || pid === process.pid) return;
  if (process.platform === "win32") {
    await new Promise<void>((resolve) => {
      const killer = spawn("taskkill", ["/PID", String(pid), "/T", "/F"], {
        stdio: "ignore",
        windowsHide: true,
      });
      const timer = setTimeout(resolve, 3_000);
      timer.unref?.();
      killer.once("close", () => {
        clearTimeout(timer);
        resolve();
      });
      killer.once("error", () => {
        clearTimeout(timer);
        resolve();
      });
    });
    return;
  }
  try {
    process.kill(-pid, "SIGTERM");
  } catch {
    try {
      process.kill(pid, "SIGTERM");
    } catch {
      return;
    }
  }
  const deadline = Date.now() + 1_200;
  while (Date.now() < deadline && isProcessAlive(pid)) {
    await new Promise<void>((r) => setTimeout(r, 50));
  }
  if (isProcessAlive(pid)) {
    try {
      process.kill(-pid, "SIGKILL");
    } catch {
      try {
        process.kill(pid, "SIGKILL");
      } catch {
        // ignore
      }
    }
  }
}

export class ManagedServerSupervisor {
  private readonly dataDir?: string;
  private readonly env: NodeJS.ProcessEnv;
  private readonly logHub?: DaemonLogHub;
  private readonly readyTimeoutMs: number;
  private readonly commandOverrides: Partial<Record<ManagedServerKind, ManagedServerCommandOverride>>;
  private readonly owned = new Map<ManagedServerKind, OwnedProcessEntry>();
  private readonly statuses = new Map<ManagedServerKind, ManagedServerStatus>();
  private readonly kindQueues = new Map<ManagedServerKind, Promise<unknown>>();
  private stopAllEpoch = 0;

  constructor(options: ManagedServerSupervisorOptions = {}) {
    this.dataDir = options.dataDir;
    this.env = options.env ?? process.env;
    this.logHub = options.logHub;
    this.readyTimeoutMs = Math.max(1_500, Math.min(options.readyTimeoutMs ?? 15_000, 60_000));
    this.commandOverrides = options.commandOverrides ?? {};
  }

  private stateFilePath(): string | null {
    return this.dataDir ? path.join(this.dataDir, "managed-servers.json") : null;
  }

  private readPidState(): ManagedServersStateFile {
    const fp = this.stateFilePath();
    if (!fp) return { version: 1, servers: {} };
    try {
      if (!fs.existsSync(fp)) return { version: 1, servers: {} };
      const parsed = JSON.parse(fs.readFileSync(fp, "utf8")) as Partial<ManagedServersStateFile>;
      if (!parsed || parsed.version !== 1 || !parsed.servers || typeof parsed.servers !== "object") {
        return { version: 1, servers: {} };
      }
      const servers: Partial<Record<ManagedServerKind, ManagedServerPidRecord>> = {};
      for (const kind of ["opencode", "qwen"] as const) {
        const rec = (parsed.servers as Record<string, unknown>)[kind] as Partial<ManagedServerPidRecord> | undefined;
        if (
          rec &&
          typeof rec.pid === "number" &&
          Number.isInteger(rec.pid) &&
          rec.pid > 0 &&
          typeof rec.port === "number" &&
          Number.isInteger(rec.port) &&
          rec.port > 0 &&
          typeof rec.url === "string"
        ) {
          servers[kind] = {
            pid: rec.pid,
            kind,
            port: rec.port,
            url: rec.url,
            startedAt: typeof rec.startedAt === "number" ? rec.startedAt : 0,
          };
        }
      }
      return { version: 1, servers };
    } catch {
      return { version: 1, servers: {} };
    }
  }

  private writePidState(state: ManagedServersStateFile): void {
    const fp = this.stateFilePath();
    if (!fp) return;
    try {
      writeJsonAtomic(fp, state, 0o600);
    } catch {
      // best effort
    }
  }

  private savePidRecord(record: ManagedServerPidRecord): void {
    if (!this.dataDir) return;
    const state = this.readPidState();
    state.servers[record.kind] = record;
    this.writePidState(state);
  }

  private clearPidRecord(kind: ManagedServerKind): void {
    if (!this.dataDir) return;
    const state = this.readPidState();
    if (state.servers[kind]) {
      delete state.servers[kind];
      this.writePidState(state);
    }
  }

  private async reclaimOrphanIfPresent(
    kind: ManagedServerKind,
    target: { probeHosts: string[]; port: number; basePath: string },
    authHeaders: Record<string, string>,
  ): Promise<void> {
    if (!this.dataDir) return;
    const state = this.readPidState();
    const rec = state.servers[kind];
    if (!rec) return;
    if (rec.pid === process.pid || !isProcessAlive(rec.pid)) {
      this.clearPidRecord(kind);
      return;
    }
    if (rec.port !== target.port) {
      return;
    }
    const healthPath = healthPathForKind(kind);
    let matchesManagedHealth = false;
    for (const h of target.probeHosts) {
      const url = `${formatHttpBaseUrl(h, rec.port, target.basePath)}${healthPath}`;
      const probe = await probeHttpHealth(url, authHeaders, 600);
      if (probe.reachable && (probe.ok || probe.statusCode === 401 || probe.statusCode === 403)) {
        matchesManagedHealth = true;
        break;
      }
    }
    if (!matchesManagedHealth) {
      // Unrelated process or closed port; clear stale metadata without touching the PID.
      this.clearPidRecord(kind);
      return;
    }
    await killPidTree(rec.pid);
    this.clearPidRecord(kind);
    this.logHub?.warn("backend", `Reclaimed orphaned managed ${kind} process (PID ${rec.pid}) on port ${rec.port}`);
    const releaseDeadline = Date.now() + 1_500;
    while (Date.now() < releaseDeadline) {
      if (!(await this.findListeningHost(target.probeHosts, target.port, 150))) {
        break;
      }
      await new Promise<void>((r) => setTimeout(r, 80));
    }
  }

  private formatRedactedStderrTail(entry: OwnedProcessEntry): string {
    const lines = [...entry.stderrTail];
    const rem = entry.stderrLineRemainder.trim();
    if (rem) lines.push(rem);
    const joined = lines.join(" ").trim();
    if (!joined) return "";
    const redacted = this.logHub ? this.logHub.redactText(joined) : redactSensitiveText(joined);
    return redacted.slice(0, 240);
  }

  private enqueueKind<T>(kind: ManagedServerKind, fn: () => Promise<T>): Promise<T> {
    const prev = this.kindQueues.get(kind) ?? Promise.resolve();
    const run = prev.then(fn, fn);
    this.kindQueues.set(
      kind,
      run.catch(() => undefined),
    );
    return run;
  }

  private async findListeningHost(
    hosts: readonly string[],
    port: number,
    timeoutMs: number,
  ): Promise<string | null> {
    for (const h of hosts) {
      if (await probeTcp(h, port, timeoutMs)) {
        return h;
      }
    }
    return null;
  }

  getStatus(kind: ManagedServerKind, fallbackUrl = ""): ManagedServerStatus {
    const ownedEntry = this.owned.get(kind);
    if (ownedEntry && ownedEntry.ready && !ownedEntry.exited && ownedEntry.proc.exitCode === null) {
      return {
        kind,
        state: "managed",
        url: ownedEntry.url,
        ...(ownedEntry.proc.pid ? { pid: ownedEntry.proc.pid } : {}),
        startedAt: ownedEntry.startedAt,
      };
    }
    const recorded = this.statuses.get(kind);
    if (recorded) {
      return { ...recorded };
    }
    return { kind, state: "stopped", url: ownedEntry?.url ?? fallbackUrl };
  }

  getAllStatuses(config: DaemonHostConfig): Record<ManagedServerKind, ManagedServerStatus> {
    return {
      opencode: this.getStatus("opencode", config.opencode.url),
      qwen: this.getStatus("qwen", config.qwen.url),
    };
  }

  async reconcile(
    config: DaemonHostConfig,
    secrets: EffectiveSecrets,
  ): Promise<Record<ManagedServerKind, ManagedServerStatus>> {
    const kinds: ManagedServerKind[] = ["opencode", "qwen"];
    for (const kind of kinds) {
      const enabled = config.enabledBackends.includes(kind);
      const managedFlag = kind === "opencode" ? Boolean(config.opencode.managed) : Boolean(config.qwen.managed);
      const url = kind === "opencode" ? config.opencode.url : config.qwen.url;

      if (!enabled || !managedFlag) {
        await this.enqueueKind(kind, async () => {
          await this.stopOwnedInner(kind);
          if (enabled) {
            try {
              const target = parseLoopbackHttpTarget(url);
              const listeningHost = await this.findListeningHost(target.probeHosts, target.port, 350);
              this.statuses.set(kind, {
                kind,
                state: listeningHost ? "external" : "stopped",
                url: listeningHost ? formatHttpBaseUrl(listeningHost, target.port, target.basePath) : url,
              });
            } catch {
              this.statuses.set(kind, { kind, state: "stopped", url });
            }
          } else {
            this.statuses.set(kind, { kind, state: "stopped", url });
          }
        });
        continue;
      }

      await this.ensureRunning(kind, config, secrets);
    }

    return this.getAllStatuses(config);
  }

  ensureRunning(
    kind: ManagedServerKind,
    config: DaemonHostConfig,
    secrets: EffectiveSecrets,
  ): Promise<ManagedServerStatus> {
    const epoch = this.stopAllEpoch;
    return this.enqueueKind(kind, () => this.ensureRunningInner(kind, config, secrets, epoch));
  }

  private async ensureRunningInner(
    kind: ManagedServerKind,
    config: DaemonHostConfig,
    secrets: EffectiveSecrets,
    epoch: number,
  ): Promise<ManagedServerStatus> {
    const url = kind === "opencode" ? config.opencode.url : config.qwen.url;
    if (epoch !== this.stopAllEpoch) {
      return { kind, state: "stopped", url };
    }
    let target: { host: string; probeHosts: string[]; port: number; basePath: string; baseUrl: string };
    try {
      target = parseLoopbackHttpTarget(url);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      const status: ManagedServerStatus = { kind, state: "error", url, error: msg };
      this.statuses.set(kind, status);
      this.logHub?.warn("backend", `Managed ${kind} skipped: ${msg}`);
      return status;
    }

    const authHeaders = buildAuthHeaders(kind, config, secrets);
    const envMaterial =
      kind === "opencode"
        ? `${config.opencode.username ?? ""}\0${secrets.opencodePassword ?? ""}`
        : `${secrets.qwenToken ?? ""}`;
    const envHash = crypto.createHash("sha256").update(envMaterial).digest("hex");

    // 1. If we already own a healthy managed process on the exact same URL + auth config, keep it running.
    const existingOwned = this.owned.get(kind);
    if (existingOwned) {
      if (
        existingOwned.ready &&
        !existingOwned.exited &&
        existingOwned.proc.exitCode === null &&
        existingOwned.url === target.baseUrl &&
        existingOwned.envHash === envHash
      ) {
        return this.getStatus(kind, url);
      }
      await this.stopOwnedInner(kind);
    }

    // 1b. Reclaim any orphaned Kiteon-managed server left by an ungraceful crash.
    await this.reclaimOrphanIfPresent(kind, target, authHeaders);
    if (epoch !== this.stopAllEpoch) {
      return { kind, state: "stopped", url };
    }

    // 2. External reuse rule: if another process is ALREADY listening on this loopback port,
    //    reuse it untouched and NEVER kill it when Kiteon exits.
    const listeningHost = await this.findListeningHost(target.probeHosts, target.port, 450);
    if (epoch !== this.stopAllEpoch) {
      return { kind, state: "stopped", url };
    }
    if (listeningHost) {
      const actualUrl = formatHttpBaseUrl(listeningHost, target.port, target.basePath);
      const status: ManagedServerStatus = { kind, state: "external", url: actualUrl };
      this.statuses.set(kind, status);
      this.logHub?.info(
        "backend",
        `Detected existing external ${kind} server on ${actualUrl}; reusing untouched`,
      );
      return status;
    }

    // 3. Spawn Kiteon-managed loopback server strictly on loopback host with env-only auth secrets.
    if (target.basePath.length > 0) {
      const msg = `Managed ${kind} server requires a root URL path without subpath (got ${target.baseUrl})`;
      const status: ManagedServerStatus = { kind, state: "error", url: target.baseUrl, error: msg };
      this.statuses.set(kind, status);
      this.logHub?.warn("backend", msg);
      return status;
    }
    const override = this.commandOverrides[kind];
    const baseCmd = override?.command ?? kind;
    const serveArgs =
      kind === "opencode"
        ? [...(override?.argsPrefix ?? []), "serve", "--hostname", target.host, "--port", String(target.port)]
        : [...(override?.argsPrefix ?? []), "serve", "--host", target.host, "--port", String(target.port)];

    const childEnv: NodeJS.ProcessEnv = buildSanitizedChildEnv(this.env);
    if (kind === "opencode") {
      if (secrets.opencodePassword) {
        childEnv.OPENCODE_SERVER_PASSWORD = secrets.opencodePassword;
      } else {
        delete childEnv.OPENCODE_SERVER_PASSWORD;
      }
      if (config.opencode.username) {
        childEnv.OPENCODE_SERVER_USERNAME = config.opencode.username;
      } else {
        delete childEnv.OPENCODE_SERVER_USERNAME;
      }
    } else {
      if (secrets.qwenToken) {
        childEnv.QWEN_SERVER_TOKEN = secrets.qwenToken;
      } else {
        delete childEnv.QWEN_SERVER_TOKEN;
      }
    }

    let spawnTarget: ReturnType<typeof resolveSpawnTarget>;
    try {
      spawnTarget = resolveSpawnTarget(baseCmd, serveArgs, { env: childEnv });
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      const status: ManagedServerStatus = { kind, state: "error", url: target.baseUrl, error: msg };
      this.statuses.set(kind, status);
      this.logHub?.error("backend", `Failed to resolve managed ${kind} CLI: ${msg}`);
      return status;
    }

    this.logHub?.info(
      "backend",
      `Starting Kiteon-managed ${kind} local server on ${target.baseUrl} (loopback only)`,
    );

    const proc = spawn(spawnTarget.command, spawnTarget.args, {
      env: childEnv,
      stdio: ["ignore", "pipe", "pipe"],
      shell: false,
      windowsHide: true,
      ...(spawnTarget.windowsVerbatimArguments ? { windowsVerbatimArguments: true } : {}),
      detached: process.platform !== "win32",
    });

    const entry: OwnedProcessEntry = {
      kind,
      url: target.baseUrl,
      envHash,
      proc,
      startedAt: Date.now(),
      ready: false,
      stderrLineRemainder: "",
      stderrTail: [],
      exited: false,
    };
    this.owned.set(kind, entry);
    if (proc.pid) {
      this.savePidRecord({
        pid: proc.pid,
        kind,
        port: target.port,
        url: target.baseUrl,
        startedAt: entry.startedAt,
      });
    }

    const pushDiagnostic = (chunk: Buffer) => {
      const combined = entry.stderrLineRemainder + chunk.toString("utf8");
      const lines = combined.split(/\r?\n/);
      entry.stderrLineRemainder = (lines.pop() ?? "").slice(-4096);
      for (const rawLine of lines) {
        const line = rawLine.trim();
        if (!line) continue;
        entry.stderrTail.push(line.slice(0, 512));
        if (entry.stderrTail.length > 16) {
          entry.stderrTail.shift();
        }
      }
    };
    proc.stderr?.on("data", pushDiagnostic);
    proc.stdout?.on("data", (chunk: Buffer) => {
      // Drain stdout so child process never blocks on a full pipe buffer
      void chunk;
    });
    proc.on("error", (err) => {
      entry.exited = true;
      entry.ready = false;
      entry.exitInfo = err.message;
      if (this.owned.get(kind) === entry) {
        this.owned.delete(kind);
        this.clearPidRecord(kind);
        this.statuses.set(kind, {
          kind,
          state: "error",
          url: entry.url,
          error: this.logHub
            ? this.logHub.redactText(`Managed ${kind} spawn failed: ${err.message}`)
            : redactSensitiveText(`Managed ${kind} spawn failed: ${err.message}`),
        });
      }
    });
    proc.on("close", (code, signal) => {
      entry.exited = true;
      entry.ready = false;
      entry.exitInfo = `code=${String(code)}, signal=${String(signal)}`;
      if (this.owned.get(kind) === entry) {
        this.owned.delete(kind);
        this.clearPidRecord(kind);
        const tail = this.formatRedactedStderrTail(entry);
        this.statuses.set(kind, {
          kind,
          state: "error",
          url: entry.url,
          error: `Managed ${kind} exited (${entry.exitInfo})${tail ? `: ${tail.slice(0, 180)}` : ""}`,
        });
        this.logHub?.warn("backend", `Managed ${kind} server exited (${entry.exitInfo})`);
      }
    });

    // Poll health endpoint until ready or timeout/early-exit/shutdown
    const healthPath = healthPathForKind(kind);
    const healthUrl = `${target.baseUrl}${healthPath}`;
    const deadline = Date.now() + this.readyTimeoutMs;
    while (Date.now() < deadline) {
      if (epoch !== this.stopAllEpoch) {
        await this.stopOwnedInner(kind);
        return { kind, state: "stopped", url: target.baseUrl };
      }
      if (entry.exited || proc.exitCode !== null) {
        break;
      }
      let readyUrl: string | null = null;
      for (const probeHost of target.probeHosts) {
        const candidateBase = formatHttpBaseUrl(probeHost, target.port, target.basePath);
        const probe = await probeHttpHealth(`${candidateBase}${healthPath}`, authHeaders, 800);
        if (probe.ok || probe.statusCode === 401 || probe.statusCode === 403) {
          readyUrl = candidateBase;
          break;
        }
      }
      if (epoch !== this.stopAllEpoch) {
        await this.stopOwnedInner(kind);
        return { kind, state: "stopped", url: target.baseUrl };
      }
      if (readyUrl) {
        entry.url = readyUrl;
        entry.ready = true;
        const status: ManagedServerStatus = {
          kind,
          state: "managed",
          url: readyUrl,
          ...(proc.pid ? { pid: proc.pid } : {}),
          startedAt: entry.startedAt,
        };
        this.statuses.set(kind, status);
        this.logHub?.info(
          "backend",
          `Managed ${kind} server ready on ${readyUrl} (PID ${String(proc.pid ?? "?")})`,
        );
        return status;
      }
      await new Promise<void>((r) => setTimeout(r, 200));
    }

    // Startup failed or timed out — clean up owned child process so no zombie remains
    const tail = this.formatRedactedStderrTail(entry);
    const failReason = entry.exited
      ? `Managed ${kind} exited before becoming ready (${entry.exitInfo ?? "unknown"})${tail ? `: ${tail.slice(0, 180)}` : ""}`
      : `Managed ${kind} did not become healthy on ${healthUrl} within ${this.readyTimeoutMs}ms${tail ? ` (${tail.slice(0, 180)})` : ""}`;
    await this.stopOwnedInner(kind);
    const errStatus: ManagedServerStatus = {
      kind,
      state: "error",
      url: target.baseUrl,
      error: failReason,
    };
    this.statuses.set(kind, errStatus);
    this.logHub?.error("backend", failReason);
    return errStatus;
  }

  private async stopOwnedInner(kind: ManagedServerKind): Promise<void> {
    const entry = this.owned.get(kind);
    if (!entry) return;
    this.owned.delete(kind);
    entry.ready = false;
    await killProcessTree(entry.proc);
    this.clearPidRecord(kind);
    this.logHub?.info("backend", `Stopped Kiteon-managed ${kind} server cleanly`);
  }

  stopOwned(kind: ManagedServerKind): Promise<void> {
    return this.enqueueKind(kind, () => this.stopOwnedInner(kind));
  }

  async stopAll(): Promise<void> {
    this.stopAllEpoch += 1;
    const kinds: ManagedServerKind[] = ["opencode", "qwen"];
    await Promise.allSettled(
      kinds.map((k) =>
        this.enqueueKind(k, async () => {
          await this.stopOwnedInner(k);
          const cur = this.statuses.get(k);
          if (cur && cur.state === "managed") {
            this.statuses.set(k, { kind: k, state: "stopped", url: cur.url });
          }
        }),
      ),
    );
  }
}
