import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { writeJsonAtomic } from "../store/event-journal.js";

export interface InstanceLockRecord {
  version: 1;
  pid: number;
  startedAt: number;
  consolePort: number;
  wsPort: number;
  ipcSecret: string;
}

export interface InstanceLockHandle {
  readonly lockPath: string;
  readonly ipcSecret: string;
  updateEndpoints(endpoints: { consolePort?: number; wsPort?: number }): void;
  release(): void;
}

export type AcquireInstanceLockResult =
  | {
      acquired: true;
      handle: InstanceLockHandle;
    }
  | {
      acquired: false;
      focusedExisting: boolean;
      existingPid: number;
      consolePort?: number;
    };

export function instanceLockPath(dataDir: string): string {
  return path.join(dataDir, "daemon.lock.json");
}

export function isProcessAlive(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    const code = (err as NodeJS.ErrnoException | null)?.code;
    // EPERM means the process exists but belongs to another privilege boundary
    return code === "EPERM";
  }
}

export type FocusAttemptStatus = "focused" | "connection_refused" | "wrong_service" | "failed";

function readLockSnapshot(lockPath: string): {
  record: InstanceLockRecord | null;
  rawText: string | null;
  stat: fs.Stats | null;
  transientError: boolean;
} {
  let stat: fs.Stats | null = null;
  try {
    stat = fs.statSync(lockPath);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException | null)?.code;
    return {
      record: null,
      rawText: null,
      stat: null,
      transientError: code === "EBUSY" || code === "EACCES" || code === "EPERM",
    };
  }
  let rawText: string;
  try {
    rawText = fs.readFileSync(lockPath, "utf8");
  } catch (err) {
    const code = (err as NodeJS.ErrnoException | null)?.code;
    return {
      record: null,
      rawText: null,
      stat,
      transientError: code === "EBUSY" || code === "EACCES" || code === "EPERM",
    };
  }
  try {
    const parsed = JSON.parse(rawText) as Partial<InstanceLockRecord>;
    if (
      parsed &&
      parsed.version === 1 &&
      typeof parsed.pid === "number" &&
      Number.isInteger(parsed.pid) &&
      parsed.pid > 0 &&
      typeof parsed.ipcSecret === "string" &&
      parsed.ipcSecret.length >= 16
    ) {
      return {
        record: {
          version: 1,
          pid: parsed.pid,
          startedAt: typeof parsed.startedAt === "number" ? parsed.startedAt : 0,
          consolePort: typeof parsed.consolePort === "number" ? parsed.consolePort : 0,
          wsPort: typeof parsed.wsPort === "number" ? parsed.wsPort : 0,
          ipcSecret: parsed.ipcSecret,
        },
        rawText,
        stat,
        transientError: false,
      };
    }
  } catch {
    // Corrupt or mid-write JSON
  }
  return { record: null, rawText, stat, transientError: false };
}

function readExistingLock(lockPath: string): InstanceLockRecord | null {
  return readLockSnapshot(lockPath).record;
}

function safeUnlinkIfUnchanged(
  lockPath: string,
  expectedRawText: string | null,
  expectedStat: fs.Stats | null,
): boolean {
  try {
    const currentStat = fs.statSync(lockPath);
    if (
      expectedStat &&
      (currentStat.mtimeMs !== expectedStat.mtimeMs ||
        currentStat.size !== expectedStat.size ||
        (expectedStat.ino !== 0 && currentStat.ino !== expectedStat.ino))
    ) {
      return false;
    }
    if (expectedRawText !== null) {
      const currentRaw = fs.readFileSync(lockPath, "utf8");
      if (currentRaw !== expectedRawText) {
        return false;
      }
    }
    fs.unlinkSync(lockPath);
    return true;
  } catch {
    return false;
  }
}

function delayMs(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export function requestExistingInstanceFocusDetailed(
  consolePort: number,
  ipcSecret: string,
  timeoutMs = 1500,
): Promise<FocusAttemptStatus> {
  if (!Number.isInteger(consolePort) || consolePort <= 0 || !ipcSecret) {
    return Promise.resolve("failed");
  }
  return new Promise((resolve) => {
    let settled = false;
    const finish = (status: FocusAttemptStatus) => {
      if (settled) return;
      settled = true;
      resolve(status);
    };
    const req = http.request(
      {
        host: "127.0.0.1",
        port: consolePort,
        path: "/internal/focus",
        method: "POST",
        timeout: timeoutMs,
        headers: {
          Host: `127.0.0.1:${consolePort}`,
          "X-Kiteon-Ipc": ipcSecret,
          "Content-Length": "0",
        },
      },
      (res) => {
        res.resume();
        const code = res.statusCode ?? 0;
        if (code === 200) {
          finish("focused");
        } else if (code === 400 || code === 401 || code === 403 || code === 404 || code === 405) {
          // Port is occupied by another HTTP service (or a different Kiteon instance with a
          // different ipcSecret) rather than the instance described by this stale lock.
          finish("wrong_service");
        } else {
          finish("failed");
        }
      },
    );
    req.on("timeout", () => {
      req.destroy();
      finish("failed");
    });
    req.on("error", (err: NodeJS.ErrnoException) => {
      finish(err.code === "ECONNREFUSED" ? "connection_refused" : "failed");
    });
    req.end();
  });
}

export async function requestExistingInstanceFocus(
  consolePort: number,
  ipcSecret: string,
  timeoutMs = 1500,
): Promise<boolean> {
  return (await requestExistingInstanceFocusDetailed(consolePort, ipcSecret, timeoutMs)) === "focused";
}

/**
 * Acquires a per-`--data-dir` exclusive single-instance lock (`0o600`).
 * If another live Kiteon Daemon owns this directory, asks it to focus/open its
 * local console via verified loopback IPC instead of colliding on ports.
 */
export async function acquireInstanceLock(
  dataDir: string,
  options?: {
    ipcSecret?: string;
    focusTimeoutMs?: number;
    startupWaitMaxMs?: number;
    isAliveFn?: (pid: number) => boolean;
    focusFn?: (consolePort: number, ipcSecret: string) => Promise<boolean | FocusAttemptStatus>;
  },
): Promise<AcquireInstanceLockResult> {
  fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  const lockPath = instanceLockPath(dataDir);
  const ipcSecret = options?.ipcSecret ?? crypto.randomBytes(32).toString("base64url");
  const checkAlive = options?.isAliveFn ?? isProcessAlive;
  const focusExisting = async (consolePort: number, secret: string): Promise<FocusAttemptStatus> => {
    if (options?.focusFn) {
      const res = await options.focusFn(consolePort, secret);
      if (typeof res === "boolean") {
        return res ? "focused" : "failed";
      }
      return res;
    }
    return requestExistingInstanceFocusDetailed(consolePort, secret, options?.focusTimeoutMs ?? 1500);
  };

  let record: InstanceLockRecord = {
    version: 1,
    pid: process.pid,
    startedAt: Date.now(),
    consolePort: 0,
    wsPort: 0,
    ipcSecret,
  };

  for (let attempt = 0; attempt < 6; attempt += 1) {
    try {
      const fd = fs.openSync(lockPath, "wx", 0o600);
      try {
        fs.writeSync(fd, `${JSON.stringify(record, null, 2)}\n`, 0, "utf8");
        fs.fsyncSync(fd);
      } finally {
        fs.closeSync(fd);
      }

      let released = false;
      const handle: InstanceLockHandle = {
        lockPath,
        ipcSecret,
        updateEndpoints(endpoints) {
          if (released) return;
          record = {
            ...record,
            ...(endpoints.consolePort !== undefined ? { consolePort: endpoints.consolePort } : {}),
            ...(endpoints.wsPort !== undefined ? { wsPort: endpoints.wsPort } : {}),
          };
          writeJsonAtomic(lockPath, record, 0o600);
        },
        release() {
          if (released) return;
          released = true;
          const current = readExistingLock(lockPath);
          if (current && current.pid === process.pid && current.ipcSecret === ipcSecret) {
            try {
              fs.unlinkSync(lockPath);
            } catch {
              // ignore cleanup errors
            }
          }
        },
      };

      return { acquired: true, handle };
    } catch (err) {
      const code = (err as NodeJS.ErrnoException | null)?.code;
      if (code !== "EEXIST") {
        throw err;
      }

      const snap = readLockSnapshot(lockPath);
      if (!snap.record) {
        // Avoid deleting a freshly created 0-byte / mid-write lockfile from a concurrent sibling launch
        const ageMs = snap.stat ? Math.max(0, Date.now() - snap.stat.mtimeMs) : 0;
        if ((snap.transientError || (snap.stat && ageMs < 2_000)) && attempt < 4) {
          await delayMs(60 * (attempt + 1));
          continue;
        }
        safeUnlinkIfUnchanged(lockPath, snap.rawText, snap.stat);
        continue;
      }

      let existing = snap.record;
      if (existing.pid !== process.pid && checkAlive(existing.pid)) {
        // If the first instance is still starting up (e.g., managed-server reconcile can take
        // up to 15s) and has not published consolePort yet, wait cleanly while the PID stays alive
        // so rapid relaunches hand off focus instead of aborting.
        const maxStartupWaitMs = options?.startupWaitMaxMs ?? 20_000;
        if (existing.consolePort <= 0 && Date.now() - existing.startedAt < maxStartupWaitMs) {
          const waitDeadline = Math.min(existing.startedAt + maxStartupWaitMs, Date.now() + maxStartupWaitMs);
          while (Date.now() < waitDeadline) {
            await delayMs(150);
            if (!checkAlive(existing.pid)) break;
            const refreshed = readExistingLock(lockPath);
            if (!refreshed || refreshed.pid !== existing.pid) break;
            existing = refreshed;
            if (existing.consolePort > 0) break;
          }
          if (!checkAlive(existing.pid)) {
            safeUnlinkIfUnchanged(lockPath, snap.rawText, snap.stat);
            continue;
          }
        }
        if (existing.consolePort > 0) {
          const focusStatus = await focusExisting(existing.consolePort, existing.ipcSecret);
          if (focusStatus === "focused") {
            return {
              acquired: false,
              focusedExisting: true,
              existingPid: existing.pid,
              consolePort: existing.consolePort,
            };
          }
          // If the old lock already published a console port (>5s ago) yet nothing is
          // listening on 127.0.0.1:<consolePort> (ECONNREFUSED) OR an unrelated service/instance
          // now owns that port (400/401/403/404/405), the OS likely recycled that stale PID —
          // confirm once and safely reclaim the stale lockfile.
          const isReclaimableMismatch =
            focusStatus === "connection_refused" || focusStatus === "wrong_service";
          if (isReclaimableMismatch && Date.now() - existing.startedAt > 5_000) {
            await delayMs(100);
            const confirmStatus = await focusExisting(existing.consolePort, existing.ipcSecret);
            if (confirmStatus === "connection_refused" || confirmStatus === "wrong_service") {
              safeUnlinkIfUnchanged(lockPath, snap.rawText, snap.stat);
              continue;
            }
            if (confirmStatus === "focused") {
              return {
                acquired: false,
                focusedExisting: true,
                existingPid: existing.pid,
                consolePort: existing.consolePort,
              };
            }
          }
        }
        return {
          acquired: false,
          focusedExisting: false,
          existingPid: existing.pid,
          ...(existing.consolePort > 0 ? { consolePort: existing.consolePort } : {}),
        };
      }

      // Stale lockfile from a terminated process: unlink ONLY if untouched since our read
      safeUnlinkIfUnchanged(lockPath, snap.rawText, snap.stat);
    }
  }

  const finalExisting = readExistingLock(lockPath);
  return {
    acquired: false,
    focusedExisting: false,
    existingPid: finalExisting?.pid ?? -1,
    ...(finalExisting && finalExisting.consolePort > 0
      ? { consolePort: finalExisting.consolePort }
      : {}),
  };
}
