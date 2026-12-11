import { PendingPermission, PermissionOption } from "@kiteon/protocol";
import { createBridgeError } from "./timeline.js";

export const DEFAULT_BRIDGE_PERMISSION_OPTIONS: readonly PermissionOption[] = [
  { optionId: "allow_once", name: "Allow once", kind: "allow_once" },
  { optionId: "allow_always", name: "Always allow", kind: "allow_always" },
  { optionId: "reject_once", name: "Reject", kind: "reject_once" },
];

export const STANDARD_PERMISSION_OPTION_IDS: ReadonlySet<string> = new Set([
  "allow_once",
  "allow_always",
  "reject_once",
  "reject_always",
]);

export interface PermissionClaimHandle {
  permission: PendingPermission;
  /** Returns `true` if the permission was still pending and removed by this commit. */
  commit(): boolean;
  rollback(): void;
}

/**
 * Multi-client first-responder-wins permission mediator for Kiteon bridges.
 * Prevents concurrent reply races across multiple paired clients, bounds
 * pending prompts per thread, and provides deterministic reconnect
 * reconciliation and fail-closed cancellation.
 */
export class BridgePermissionMediator {
  private readonly byThread = new Map<string, Map<string, PendingPermission>>();
  private readonly inFlight = new Map<string, symbol>();
  private readonly maxPerThread: number;

  constructor(options: { maxPerThread?: number } = {}) {
    this.maxPerThread = options.maxPerThread ?? 256;
  }

  private key(threadId: string, requestId: string): string {
    return `${threadId}\0${requestId}`;
  }

  private getThreadMap(threadId: string, create = false): Map<string, PendingPermission> | undefined {
    let map = this.byThread.get(threadId);
    if (!map && create) {
      map = new Map<string, PendingPermission>();
      this.byThread.set(threadId, map);
    }
    return map;
  }

  /**
   * Registers a pending permission if not already tracked.
   * Returns `true` when newly added, `false` if duplicate.
   */
  add(threadId: string, permission: PendingPermission): boolean {
    const map = this.getThreadMap(threadId, true)!;
    if (map.has(permission.requestId)) {
      return false;
    }
    while (map.size >= this.maxPerThread) {
      const oldest = map.keys().next().value;
      if (oldest === undefined) break;
      map.delete(oldest);
      this.inFlight.delete(this.key(threadId, oldest));
    }
    map.set(permission.requestId, permission);
    return true;
  }

  get(threadId: string, requestId: string): PendingPermission | undefined {
    return this.byThread.get(threadId)?.get(requestId);
  }

  has(threadId: string, requestId: string): boolean {
    return this.byThread.get(threadId)?.has(requestId) ?? false;
  }

  list(threadId: string): PendingPermission[] {
    const map = this.byThread.get(threadId);
    return map ? Array.from(map.values()) : [];
  }

  /**
   * Removes a pending permission (e.g., resolved externally on the desktop host).
   * Returns the removed `PendingPermission` if it existed, otherwise `undefined`.
   */
  remove(threadId: string, requestId: string): PendingPermission | undefined {
    const map = this.byThread.get(threadId);
    if (!map) return undefined;
    const existing = map.get(requestId);
    if (!existing) return undefined;
    map.delete(requestId);
    this.inFlight.delete(this.key(threadId, requestId));
    if (map.size === 0) {
      this.byThread.delete(threadId);
    }
    return existing;
  }

  /**
   * Atomically claims a pending permission for an outgoing reply.
   * Concurrent replies from another mobile/desktop client fail immediately with
   * `PERMISSION_STALE` (first-responder-wins). Call `commit()` on success or
   * permanent staleness, or `rollback()` if a transient transport error occurs
   * before upstream confirmation.
   */
  claim(threadId: string, requestId: string): PermissionClaimHandle {
    const map = this.byThread.get(threadId);
    const permission = map?.get(requestId);
    const inflightKey = this.key(threadId, requestId);
    if (!permission || this.inFlight.has(inflightKey)) {
      throw createBridgeError("PERMISSION_STALE", `Permission request already resolved: ${requestId}`);
    }
    const token = Symbol("permission_claim");
    this.inFlight.set(inflightKey, token);
    let settled = false;
    return {
      permission,
      commit: () => {
        if (settled) return false;
        settled = true;
        if (this.inFlight.get(inflightKey) === token) {
          this.inFlight.delete(inflightKey);
        }
        const cur = this.byThread.get(threadId);
        if (!cur || cur.get(requestId) !== permission) {
          return false;
        }
        cur.delete(requestId);
        if (cur.size === 0) {
          this.byThread.delete(threadId);
        }
        return true;
      },
      rollback: () => {
        if (settled) return;
        settled = true;
        if (this.inFlight.get(inflightKey) === token) {
          this.inFlight.delete(inflightKey);
        }
      },
    };
  }

  /**
   * Reconciles locally tracked pending permissions against a fresh snapshot of
   * server-active permission IDs (e.g. after SSE reconnect), invoking `onStale`
   * for any local permission that is no longer pending on the server.
   * Skips permissions with an active in-flight reply so reconcile never races
   * with a client's outgoing approval.
   */
  reconcile(
    threadId: string,
    serverActiveIds: ReadonlySet<string>,
    onStale: (permission: PendingPermission) => void,
  ): number {
    const map = this.byThread.get(threadId);
    if (!map || map.size === 0) return 0;
    let removed = 0;
    for (const [reqId, perm] of Array.from(map.entries())) {
      const inflightKey = this.key(threadId, reqId);
      if (this.inFlight.has(inflightKey)) {
        continue;
      }
      if (!serverActiveIds.has(reqId)) {
        map.delete(reqId);
        removed += 1;
        onStale(perm);
      }
    }
    if (map.size === 0) {
      this.byThread.delete(threadId);
    }
    return removed;
  }

  /**
   * Cancels and removes all locally tracked pending permissions for a thread
   * (fail-closed on turn abort, session close, or teardown).
   */
  failClosedAll(threadId: string, onCancel: (permission: PendingPermission) => void): number {
    const map = this.byThread.get(threadId);
    if (!map || map.size === 0) return 0;
    const entries = Array.from(map.values());
    map.clear();
    this.byThread.delete(threadId);
    for (const perm of entries) {
      this.inFlight.delete(this.key(threadId, perm.requestId));
      onCancel(perm);
    }
    return entries.length;
  }

  clearThread(threadId: string): void {
    const map = this.byThread.get(threadId);
    if (!map) return;
    for (const reqId of map.keys()) {
      this.inFlight.delete(this.key(threadId, reqId));
    }
    map.clear();
    this.byThread.delete(threadId);
  }

  clearAll(): void {
    this.byThread.clear();
    this.inFlight.clear();
  }
}
