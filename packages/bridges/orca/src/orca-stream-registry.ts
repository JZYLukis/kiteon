import { asRecord } from "@kiteon/bridge-sdk";
import { OrcaSubscribeOptions, OrcaSubscriptionHandle, OrcaTransportError } from "./orca-rpc-helpers.js";
import { isPlainObject } from "./orca-types.js";

export interface ActiveOrcaStream {
  requestId: string;
  method: string;
  onEvent: (event: unknown) => void;
  unsubscribeMethod?: string;
  unsubscribeParams?: (subscriptionId: string) => Record<string, unknown>;
  onEnded?: (err?: OrcaTransportError) => void;
  serverSubscriptionId?: string;
  settledFirstFrame: boolean;
  closed: boolean;
  firstFrameTimer: NodeJS.Timeout | null;
  resolveFirst: (handle: OrcaSubscriptionHandle) => void;
  rejectFirst: (err: Error) => void;
  handle: OrcaSubscriptionHandle;
}

export class OrcaStreamRegistry {
  private readonly streams = new Map<string, ActiveOrcaStream>();

  constructor(private readonly onLog?: (level: "info" | "warn" | "error", message: string) => void) {}

  open(params: {
    requestId: string;
    method: string;
    onEvent: (event: unknown) => void;
    options: OrcaSubscribeOptions;
    send: () => void;
    onUnsubscribe: (method: string, unsubParams: Record<string, unknown>) => Promise<void>;
  }): Promise<OrcaSubscriptionHandle> {
    const { requestId, method, onEvent, options, send, onUnsubscribe } = params;
    const timeoutMs = options.firstFrameTimeoutMs ?? 12_000;
    return new Promise<OrcaSubscriptionHandle>((resolveFirst, rejectFirst) => {
      const entry: ActiveOrcaStream = {
        requestId,
        method,
        onEvent,
        unsubscribeMethod: options.unsubscribeMethod,
        unsubscribeParams: options.unsubscribeParams,
        onEnded: options.onEnded,
        settledFirstFrame: false,
        closed: false,
        firstFrameTimer: null,
        resolveFirst,
        rejectFirst,
        handle: null as unknown as OrcaSubscriptionHandle,
      };
      entry.handle = {
        get subscriptionId() {
          return entry.serverSubscriptionId ?? entry.requestId;
        },
        get closed() {
          return entry.closed;
        },
        unsubscribe: async () => {
          const wasClosed = entry.closed;
          entry.closed = true;
          this.streams.delete(requestId);
          if (entry.firstFrameTimer) {
            clearTimeout(entry.firstFrameTimer);
            entry.firstFrameTimer = null;
          }
          if (!wasClosed && entry.unsubscribeMethod) {
            const subId = entry.serverSubscriptionId ?? entry.requestId;
            const unsubParams = entry.unsubscribeParams ? entry.unsubscribeParams(subId) : { subscriptionId: subId };
            await onUnsubscribe(entry.unsubscribeMethod, unsubParams);
          }
        },
      };
      const timer = setTimeout(() => {
        if (entry.settledFirstFrame || entry.closed) return;
        entry.closed = true;
        entry.settledFirstFrame = true;
        entry.firstFrameTimer = null;
        this.streams.delete(requestId);
        rejectFirst(
          new OrcaTransportError(
            "RPC_TIMEOUT",
            `Orca stream '${method}' timed out waiting for first frame after ${timeoutMs}ms`,
            true,
          ),
        );
      }, timeoutMs);
      timer.unref();
      entry.firstFrameTimer = timer;
      this.streams.set(requestId, entry);
      try {
        send();
      } catch (err) {
        entry.closed = true;
        entry.settledFirstFrame = true;
        clearTimeout(timer);
        entry.firstFrameTimer = null;
        this.streams.delete(requestId);
        rejectFirst(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }

  dispatch(msg: Record<string, unknown>): boolean {
    if (typeof msg.id !== "string") return false;
    const entry = this.streams.get(msg.id);
    if (!entry) return false;
    if (msg.ok === false || isPlainObject(msg.error)) {
      this.streams.delete(msg.id);
      entry.closed = true;
      if (entry.firstFrameTimer) {
        clearTimeout(entry.firstFrameTimer);
        entry.firstFrameTimer = null;
      }
      const errObj = isPlainObject(msg.error) ? msg.error : {};
      const code = typeof errObj.code === "string" ? errObj.code : "rpc_error";
      const message = typeof errObj.message === "string" ? errObj.message : `Orca stream error (${entry.method})`;
      const err = new OrcaTransportError(code, message, false, true, errObj.data);
      if (!entry.settledFirstFrame) {
        entry.settledFirstFrame = true;
        entry.rejectFirst(err);
      } else {
        this.onLog?.("warn", `Orca stream '${entry.method}' ended with error (${code}): ${message}`);
      }
      try {
        entry.onEnded?.(err);
      } catch (cbErr) {
        this.onLog?.("warn", `Orca stream onEnded callback error for '${entry.method}': ${cbErr instanceof Error ? cbErr.message : String(cbErr)}`);
      }
      return true;
    }
    const result = "result" in msg ? msg.result : msg;
    const rec = asRecord(result);
    if (rec?.type === "end") {
      this.streams.delete(msg.id);
      entry.closed = true;
      if (entry.firstFrameTimer) {
        clearTimeout(entry.firstFrameTimer);
        entry.firstFrameTimer = null;
      }
      if (!entry.settledFirstFrame) {
        entry.settledFirstFrame = true;
        entry.resolveFirst(entry.handle);
      }
      try {
        entry.onEnded?.();
      } catch (cbErr) {
        this.onLog?.("warn", `Orca stream onEnded callback error for '${entry.method}': ${cbErr instanceof Error ? cbErr.message : String(cbErr)}`);
      }
      return true;
    }
    if (rec?.type === "ready" && typeof rec.subscriptionId === "string" && rec.subscriptionId.length > 0) {
      entry.serverSubscriptionId = rec.subscriptionId;
    }
    try {
      entry.onEvent(result);
    } catch (err) {
      this.onLog?.(
        "warn",
        `Orca stream listener error for '${entry.method}': ${err instanceof Error ? err.message : String(err)}`,
      );
    }
    if (!entry.settledFirstFrame) {
      entry.settledFirstFrame = true;
      if (entry.firstFrameTimer) {
        clearTimeout(entry.firstFrameTimer);
        entry.firstFrameTimer = null;
      }
      entry.resolveFirst(entry.handle);
    }
    return true;
  }

  clear(err?: Error): void {
    const rejectErr = err ?? new OrcaTransportError("CLOSED", "Orca stream closed", true);
    for (const entry of this.streams.values()) {
      entry.closed = true;
      if (entry.firstFrameTimer) {
        clearTimeout(entry.firstFrameTimer);
        entry.firstFrameTimer = null;
      }
      if (!entry.settledFirstFrame) {
        entry.settledFirstFrame = true;
        entry.rejectFirst(rejectErr);
      }
    }
    this.streams.clear();
  }
}
