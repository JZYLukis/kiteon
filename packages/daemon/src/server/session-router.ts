import {
  BackendCapabilitiesSnapshot,
  computeHandshakeTranscript,
  computeSharedSecret,
  DaemonMessage,
  deriveTransportKeys,
  EncryptedChannel,
  fromBase64Url,
  generateEphemeralKeyPair,
  HandshakeErrorFrame,
  KEY_BYTES,
  NONCE_BYTES,
  PAIRING_PROOF_BYTES,
  parseClientAuth,
  parseClientHello,
  parseClientMessage,
  parseEncryptedEnvelope,
  PROTOCOL_VERSION,
  randomBytes,
  ServerHelloFrame,
  ServerReadyFrame,
  SIGNATURE_BYTES,
  signHandshake,
  toBase64Url,
  verifyHandshake,
} from "@kiteon/protocol";
import { ClientSubscriber, createDaemonError, KiteonSessionBackend } from "../core/backend.js";

export interface KiteonTransportSocket {
  readonly isOpen: boolean;
  readonly isClosed: boolean;
  readonly bufferedAmount: number;
  sendText(data: string): void;
  close(code?: number, reason?: string): void;
  terminate(): void;
  onMessage(handler: (text: string) => void): void;
  onClose(handler: () => void): void;
  onError(handler: () => void): void;
}

export interface KiteonSessionRouterOptions {
  handshakeTimeoutMs?: number;
  preHelloTimeoutMs?: number;
  maxBufferedBytes?: number;
  maxConnections?: number;
  maxPendingHandshakes?: number;
  maxPendingHandshakesPerIp?: number;
  maxPendingRelayHandshakes?: number;
  maxHandshakesPerMinutePerIp?: number;
  maxRelayHandshakesPerMinute?: number;
}

export interface HandleConnectionOptions {
  isRelay?: boolean;
}

export interface ConnectedClientInfo {
  clientId: string;
  clientIdentityPub: string;
  clientLabel: string;
  transport: "lan" | "relay";
  connectedAt: number;
}

interface PendingHandshakeState {
  clientId: string;
  clientIdentityPubCanonical: string;
  clientIdentityPub: Uint8Array;
  clientLabel: string;
  pairingTokenId?: string;
  transcriptHash: Uint8Array;
  channel: EncryptedChannel;
}

/**
 * Transport-agnostic `kiteon-e2ee-v1` session router shared by both direct LAN
 * WebSocket servers (`KiteonWsServer`) and outbound blind relay uplinks
 * (`RelayUplinkClient`).
 */
export class KiteonSessionRouter {
  private readonly core: KiteonSessionBackend;
  private readonly handshakeTimeoutMs: number;
  private readonly preHelloTimeoutMs: number;
  private readonly maxBufferedBytes: number;
  private readonly maxConnections: number;
  private readonly maxPendingHandshakes: number;
  private readonly maxPendingHandshakesPerIp: number;
  private readonly maxPendingRelayHandshakes: number;
  private readonly maxHandshakesPerMinutePerIp: number;
  private readonly maxRelayHandshakesPerMinute: number;

  private readonly activeSockets = new Set<KiteonTransportSocket>();
  private readonly establishedClients = new Map<KiteonTransportSocket, ConnectedClientInfo>();
  private readonly terminateTimers = new Set<NodeJS.Timeout>();
  private resetGeneration = 0;
  private pendingHandshakeCount = 0;
  private pendingRelayHandshakeCount = 0;
  private readonly pendingHandshakesByIp = new Map<string, number>();
  private readonly handshakeAttemptsByIp = new Map<string, number[]>();
  private handshakeSweepTick = 0;
  // Ordered FIFO of unauthenticated relay sockets still in `await_hello`, so silent
  // `/c/` connections can be evicted oldest-first instead of starving real mobile clients.
  private readonly pendingRelayPreHello: Array<{ sock: KiteonTransportSocket; evict: () => void }> = [];

  constructor(core: KiteonSessionBackend, options: KiteonSessionRouterOptions = {}) {
    this.core = core;
    this.handshakeTimeoutMs = options.handshakeTimeoutMs ?? 10_000;
    this.preHelloTimeoutMs = Math.min(options.preHelloTimeoutMs ?? 8_000, this.handshakeTimeoutMs);
    this.maxBufferedBytes = options.maxBufferedBytes ?? 16 * 1024 * 1024;
    this.maxConnections = options.maxConnections ?? 32;
    this.maxPendingHandshakes = options.maxPendingHandshakes ?? 16;
    this.maxPendingHandshakesPerIp = options.maxPendingHandshakesPerIp ?? 4;
    this.maxPendingRelayHandshakes =
      options.maxPendingRelayHandshakes ?? Math.min(8, Math.max(4, Math.floor(this.maxPendingHandshakes / 2)));
    this.maxHandshakesPerMinutePerIp = options.maxHandshakesPerMinutePerIp ?? 30;
    this.maxRelayHandshakesPerMinute = options.maxRelayHandshakesPerMinute ?? Math.max(60, this.maxHandshakesPerMinutePerIp * 2);
  }

  get activeConnectionCount(): number {
    return this.activeSockets.size;
  }

  listConnectedClients(): ConnectedClientInfo[] {
    return Array.from(this.establishedClients.values()).map((c) => ({ ...c }));
  }

  disconnectClientByIdentityPub(
    canonicalIdentityPub: string,
    reason = "Device access revoked",
  ): number {
    let disconnected = 0;
    for (const [sock, info] of Array.from(this.establishedClients.entries())) {
      if (info.clientIdentityPub === canonicalIdentityPub) {
        this.establishedClients.delete(sock);
        disconnected += 1;
        this.closeWithTerminateFallback(sock, 1008, reason, 250);
      }
    }
    return disconnected;
  }

  closeAll(code = 1001, reason = "Daemon shutting down"): void {
    this.resetGeneration += 1;
    for (const timer of this.terminateTimers) {
      clearTimeout(timer);
    }
    this.terminateTimers.clear();
    const sockets = Array.from(this.activeSockets);
    this.activeSockets.clear();
    this.establishedClients.clear();
    this.pendingHandshakeCount = 0;
    this.pendingRelayHandshakeCount = 0;
    this.pendingHandshakesByIp.clear();
    this.handshakeAttemptsByIp.clear();
    this.pendingRelayPreHello.length = 0;
    for (const sock of sockets) {
      this.closeWithTerminateFallback(sock, code, reason, 500);
    }
  }

  private pruneHandshakeAttempts(cutoff: number): void {
    for (const [k, v] of this.handshakeAttemptsByIp.entries()) {
      if (v.length === 0 || v[v.length - 1]! <= cutoff) {
        this.handshakeAttemptsByIp.delete(k);
      }
    }
    // Hard cap oldest keys if an attacker sprays distinct source keys within 60s.
    while (this.handshakeAttemptsByIp.size > 1024) {
      const oldestKey = this.handshakeAttemptsByIp.keys().next().value;
      if (oldestKey === undefined) break;
      this.handshakeAttemptsByIp.delete(oldestKey);
    }
  }

  private allowHandshakeFromKey(remoteKey: string, maxPerMinute: number): number | null {
    const now = Date.now();
    const cutoff = now - 60_000;
    const recent = (this.handshakeAttemptsByIp.get(remoteKey) ?? []).filter((t) => t > cutoff);
    if (recent.length >= maxPerMinute) {
      this.handshakeAttemptsByIp.set(remoteKey, recent);
      return null;
    }
    recent.push(now);
    this.handshakeAttemptsByIp.set(remoteKey, recent);
    this.handshakeSweepTick += 1;
    if (this.handshakeSweepTick >= 32 || this.handshakeAttemptsByIp.size > 128) {
      this.handshakeSweepTick = 0;
      this.pruneHandshakeAttempts(cutoff);
    }
    return now;
  }

  private refundHandshakeAttempt(remoteKey: string, recordedAt: number | null): void {
    if (recordedAt === null) return;
    const list = this.handshakeAttemptsByIp.get(remoteKey);
    if (!list || list.length === 0) return;
    const idx = list.lastIndexOf(recordedAt);
    if (idx >= 0) {
      list.splice(idx, 1);
      if (list.length === 0) {
        this.handshakeAttemptsByIp.delete(remoteKey);
      }
    }
  }

  private evictOldestSilentRelaySocket(): boolean {
    const entry = this.pendingRelayPreHello.shift();
    if (!entry) return false;
    entry.evict();
    return true;
  }

  private closeWithTerminateFallback(sock: KiteonTransportSocket, code: number, reason: string, graceMs = 1000): void {
    if (sock.isClosed) return;
    try {
      sock.close(code, reason);
    } catch {
      try {
        sock.terminate();
      } catch {
        // ignore
      }
      return;
    }
    if (sock.isClosed) return;
    const timer = setTimeout(() => {
      this.terminateTimers.delete(timer);
      if (!sock.isClosed) {
        try {
          sock.terminate();
        } catch {
          // ignore
        }
      }
    }, graceMs);
    timer.unref();
    this.terminateTimers.add(timer);
    sock.onClose(() => {
      clearTimeout(timer);
      this.terminateTimers.delete(timer);
    });
  }

  private sendJsonSafe(sock: KiteonTransportSocket, obj: unknown, isControlFrame = false): boolean {
    if (!sock.isOpen) return false;
    const limit = isControlFrame ? this.maxBufferedBytes + 4 * 1024 * 1024 : this.maxBufferedBytes;
    if (sock.bufferedAmount > limit) {
      this.closeWithTerminateFallback(sock, 1008, "Slow consumer backpressure limit exceeded", 500);
      return false;
    }
    try {
      sock.sendText(JSON.stringify(obj));
      return true;
    } catch {
      try {
        sock.terminate();
      } catch {
        // ignore
      }
      return false;
    }
  }

  handleConnection(sock: KiteonTransportSocket, remoteKey: string, opts: HandleConnectionOptions = {}): void {
    if (this.activeSockets.size >= this.maxConnections) {
      this.closeWithTerminateFallback(sock, 1013, "Too many connections", 250);
      return;
    }

    const isRelay = opts.isRelay === true;
    const rateLimit = isRelay ? this.maxRelayHandshakesPerMinute : this.maxHandshakesPerMinutePerIp;

    // If relay handshake slots (or total pending slots) are saturated by silent unauthenticated
    // `/c/` sockets still in `await_hello`, evict the oldest silent relay socket first so a
    // legitimate mobile client is never locked out by unauthenticated probes.
    while (
      isRelay &&
      (this.pendingRelayHandshakeCount >= this.maxPendingRelayHandshakes ||
        this.pendingHandshakeCount >= this.maxPendingHandshakes)
    ) {
      if (!this.evictOldestSilentRelaySocket()) break;
    }

    const ipPending = isRelay ? 0 : (this.pendingHandshakesByIp.get(remoteKey) ?? 0);
    const pendingLimitExceeded = isRelay
      ? this.pendingRelayHandshakeCount >= this.maxPendingRelayHandshakes
      : ipPending >= this.maxPendingHandshakesPerIp;

    // For LAN connections enforce per-IP rate limit up front; for relay connections defer rate-limit
    // accounting until `client_hello` so silent unauthenticated `/c/` opens cannot burn the shared
    // `"relay"` budget.
    let recordedAttemptAt: number | null = null;
    if (this.pendingHandshakeCount >= this.maxPendingHandshakes || pendingLimitExceeded) {
      const frame: HandshakeErrorFrame = {
        type: "handshake_error",
        v: PROTOCOL_VERSION,
        code: "UNAUTHORIZED",
        message: "Too many concurrent or frequent handshakes",
      };
      this.sendJsonSafe(sock, frame, true);
      this.closeWithTerminateFallback(sock, 1013, "Rate limited", 250);
      return;
    }
    if (!isRelay) {
      recordedAttemptAt = this.allowHandshakeFromKey(remoteKey, rateLimit);
      if (recordedAttemptAt === null) {
        const frame: HandshakeErrorFrame = {
          type: "handshake_error",
          v: PROTOCOL_VERSION,
          code: "UNAUTHORIZED",
          message: "Too many concurrent or frequent handshakes",
        };
        this.sendJsonSafe(sock, frame, true);
        this.closeWithTerminateFallback(sock, 1013, "Rate limited", 250);
        return;
      }
    }

    const connGeneration = this.resetGeneration;
    this.activeSockets.add(sock);
    let phase: "await_hello" | "await_auth" | "established" | "closed" = "await_hello";
    let pendingHandshake: PendingHandshakeState | null = null;
    let channel: EncryptedChannel | null = null;
    let subscriber: ClientSubscriber | null = null;
    let countedAsPending = true;
    // Serialize thread-scoped mutations/subscriptions per threadId (and workspace
    // mutations on their own lane) instead of one connection-wide FIFO so slow
    // thread hydration or usage/probe queries never HOL-block switching tabs or
    // initial directory fetches.
    const threadQueues = new Map<string, Promise<void>>();
    let workspaceQueue: Promise<void> = Promise.resolve();
    // Tracks unstarted queued send_prompt calls per thread so fast-lane cancel_turn
    // cannot overtake and miss a prompt still waiting in that thread's queue.
    const queuedPromptsByThread = new Map<string, Set<{ cancelled: boolean }>>();
    this.pendingHandshakeCount += 1;
    if (isRelay) {
      this.pendingRelayHandshakeCount += 1;
    } else {
      this.pendingHandshakesByIp.set(remoteKey, ipPending + 1);
    }

    const releasePending = () => {
      if (!countedAsPending) return;
      countedAsPending = false;
      if (connGeneration !== this.resetGeneration) return;
      this.pendingHandshakeCount = Math.max(0, this.pendingHandshakeCount - 1);
      if (isRelay) {
        this.pendingRelayHandshakeCount = Math.max(0, this.pendingRelayHandshakeCount - 1);
      } else {
        const cur = (this.pendingHandshakesByIp.get(remoteKey) ?? 1) - 1;
        if (cur <= 0) {
          this.pendingHandshakesByIp.delete(remoteKey);
        } else {
          this.pendingHandshakesByIp.set(remoteKey, cur);
        }
      }
    };

    let handshakeTimer: NodeJS.Timeout;

    const removeRelayPreHello = () => {
      if (!isRelay) return;
      const idx = this.pendingRelayPreHello.findIndex((item) => item.sock === sock);
      if (idx >= 0) {
        this.pendingRelayPreHello.splice(idx, 1);
      }
    };

    const cleanupState = () => {
      phase = "closed";
      clearTimeout(handshakeTimer);
      removeRelayPreHello();
      releasePending();
      this.activeSockets.delete(sock);
      this.establishedClients.delete(sock);
      pendingHandshake?.channel.dispose();
      pendingHandshake = null;
      channel?.dispose();
      channel = null;
      for (const tokens of queuedPromptsByThread.values()) {
        for (const token of tokens) {
          token.cancelled = true;
        }
      }
      queuedPromptsByThread.clear();
      threadQueues.clear();
      if (subscriber) {
        const subToRemove = subscriber;
        subscriber = null;
        try {
          this.core.unregisterConnection(subToRemove);
        } catch {
          // Never allow backend cleanup errors to escape socket close/error listeners
        }
      }
    };

    const failAndClose = (code: HandshakeErrorFrame["code"], message: string) => {
      if (phase === "closed") return;
      const frame: HandshakeErrorFrame = { type: "handshake_error", v: PROTOCOL_VERSION, code, message };
      this.sendJsonSafe(sock, frame, true);
      cleanupState();
      this.closeWithTerminateFallback(sock, 1008, code, 250);
    };

    handshakeTimer = setTimeout(() => {
      if (phase !== "established" && phase !== "closed") {
        failAndClose("HANDSHAKE_TIMEOUT", "Handshake timed out");
      }
    }, this.preHelloTimeoutMs);

    if (isRelay) {
      this.pendingRelayPreHello.push({
        sock,
        evict: () => {
          if (phase === "await_hello") {
            failAndClose("HANDSHAKE_TIMEOUT", "Evicted idle unauthenticated relay handshake");
          }
        },
      });
    }

    sock.onClose(cleanupState);
    sock.onError(cleanupState);

    sock.onMessage((text) => {
      if (phase === "closed") return;

      let parsed: unknown;
      try {
        parsed = JSON.parse(text);
      } catch {
        cleanupState();
        this.closeWithTerminateFallback(sock, 1008, "Invalid JSON", 250);
        return;
      }

      if (phase === "await_hello") {
        removeRelayPreHello();
        if (isRelay) {
          recordedAttemptAt = this.allowHandshakeFromKey(remoteKey, rateLimit);
          if (recordedAttemptAt === null) {
            const frame: HandshakeErrorFrame = {
              type: "handshake_error",
              v: PROTOCOL_VERSION,
              code: "UNAUTHORIZED",
              message: "Too many concurrent or frequent handshakes",
            };
            this.sendJsonSafe(sock, frame, true);
            cleanupState();
            this.closeWithTerminateFallback(sock, 1013, "Rate limited", 250);
            return;
          }
        }
        try {
          const hello = parseClientHello(parsed);
          const clientIdentityPub = fromBase64Url(hello.clientIdentityPub, KEY_BYTES);
          const clientIdentityPubCanonical = toBase64Url(clientIdentityPub);
          const clientEphPub = fromBase64Url(hello.clientEphPub, KEY_BYTES);
          const clientNonce = fromBase64Url(hello.clientNonce, NONCE_BYTES);

          const pairedRecord = this.core.identityStore.getPairedClient(clientIdentityPubCanonical);
          if (pairedRecord) {
            if (hello.clientId !== pairedRecord.clientId) {
              failAndClose("UNAUTHORIZED", "clientId does not match registered identity");
              return;
            }
          } else {
            if (!hello.pairingTokenId) {
              failAndClose("UNAUTHORIZED", "Client is not paired and no pairingTokenId provided");
              return;
            }
            fromBase64Url(hello.pairingTokenId, KEY_BYTES);
            if (!this.core.hasValidPairingTokenId(hello.pairingTokenId)) {
              failAndClose("INVALID_PAIRING_TOKEN", "Pairing token is invalid or expired");
              return;
            }
          }

          const daemonIdentity = this.core.identityStore.identityKeyPair;
          const daemonEph = generateEphemeralKeyPair();
          const daemonNonce = randomBytes(NONCE_BYTES);

          let sharedSecret: Uint8Array | null = null;
          let transcriptHash: Uint8Array;
          let serverSig: Uint8Array;
          let keys: ReturnType<typeof deriveTransportKeys>;
          try {
            sharedSecret = computeSharedSecret(daemonEph.privateKey, clientEphPub);
            transcriptHash = computeHandshakeTranscript({
              clientIdentityPub,
              daemonIdentityPub: daemonIdentity.publicKey,
              clientEphPub,
              daemonEphPub: daemonEph.publicKey,
              clientNonce,
              daemonNonce,
              clientId: hello.clientId,
              clientLabel: hello.clientLabel ?? "",
            });
            serverSig = signHandshake("server", transcriptHash, daemonIdentity.privateKey);
            keys = deriveTransportKeys(sharedSecret, transcriptHash);
          } finally {
            sharedSecret?.fill(0);
            daemonEph.privateKey.fill(0);
            daemonIdentity.privateKey.fill(0);
          }

          pendingHandshake = {
            clientId: pairedRecord ? pairedRecord.clientId : hello.clientId,
            clientIdentityPubCanonical,
            clientIdentityPub,
            clientLabel: hello.clientLabel ?? hello.clientId,
            ...(hello.pairingTokenId ? { pairingTokenId: hello.pairingTokenId } : {}),
            transcriptHash,
            channel: new EncryptedChannel("daemon", keys),
          };
          phase = "await_auth";
          clearTimeout(handshakeTimer);
          handshakeTimer = setTimeout(() => {
            if (phase !== "established" && phase !== "closed") {
              failAndClose("HANDSHAKE_TIMEOUT", "Handshake timed out");
            }
          }, this.handshakeTimeoutMs);

          const serverHello: ServerHelloFrame = {
            type: "server_hello",
            v: PROTOCOL_VERSION,
            daemonIdentityPub: toBase64Url(daemonIdentity.publicKey),
            daemonEphPub: toBase64Url(daemonEph.publicKey),
            daemonNonce: toBase64Url(daemonNonce),
            serverSig: toBase64Url(serverSig),
          };
          this.sendJsonSafe(sock, serverHello);
        } catch (err) {
          failAndClose("INVALID_FRAME", err instanceof Error ? err.message : "Invalid client_hello");
        }
        return;
      }

      if (phase === "await_auth" && pendingHandshake) {
        try {
          const auth = parseClientAuth(parsed);
          const sigBytes = fromBase64Url(auth.clientSig, SIGNATURE_BYTES);
          const ok = verifyHandshake(
            "client",
            pendingHandshake.transcriptHash,
            sigBytes,
            pendingHandshake.clientIdentityPub,
          );
          if (!ok) {
            failAndClose("INVALID_SIGNATURE", "Client handshake signature verification failed");
            return;
          }

          const existingPaired = this.core.identityStore.getPairedClient(
            pendingHandshake.clientIdentityPubCanonical,
          );
          let authoritativeClientId = pendingHandshake.clientId;
          if (existingPaired) {
            authoritativeClientId = existingPaired.clientId;
          } else {
            if (!pendingHandshake.pairingTokenId || !auth.pairingProof) {
              failAndClose("INVALID_PAIRING_TOKEN", "Missing pairing proof for unpaired client");
              return;
            }
            const proofBytes = fromBase64Url(auth.pairingProof, PAIRING_PROOF_BYTES);
            const verifiedAndConsumed = this.core.verifyAndConsumePairingProof(
              pendingHandshake.pairingTokenId,
              pendingHandshake.transcriptHash,
              proofBytes,
            );
            if (!verifiedAndConsumed) {
              failAndClose("INVALID_PAIRING_TOKEN", "Invalid, expired, or already consumed pairing token");
              return;
            }
            this.core.identityStore.registerPairedClient({
              clientId: authoritativeClientId,
              clientIdentityPub: pendingHandshake.clientIdentityPubCanonical,
              label: pendingHandshake.clientLabel,
              pairedAt: Date.now(),
            });
          }

          clearTimeout(handshakeTimer);
          this.refundHandshakeAttempt(remoteKey, recordedAttemptAt);
          recordedAttemptAt = null;
          releasePending();
          const establishedIdentityPub = pendingHandshake.clientIdentityPubCanonical;
          const establishedLabel = existingPaired ? existingPaired.label : pendingHandshake.clientLabel;
          channel = pendingHandshake.channel;
          pendingHandshake = null;
          phase = "established";
          this.establishedClients.set(sock, {
            clientId: authoritativeClientId,
            clientIdentityPub: establishedIdentityPub,
            clientLabel: establishedLabel,
            transport: isRelay ? "relay" : "lan",
            connectedAt: Date.now(),
          });

          const activeChannel = channel;
          subscriber = {
            clientId: authoritativeClientId,
            send: (msg: DaemonMessage) => {
              if (phase !== "established" || !sock.isOpen) return;
              try {
                const env = activeChannel.encryptJson(msg);
                const isControl = msg.type === "response" || msg.type === "pong";
                this.sendJsonSafe(sock, env, isControl);
              } catch (err) {
                const detail = err instanceof Error ? `${err.name}: ${err.message}` : "unknown error";
                console.warn(`[kiteon-daemon] encryptJson failed; closing client socket (1011): ${detail.slice(0, 200)}`);
                cleanupState();
                this.closeWithTerminateFallback(sock, 1011, "Encryption error", 250);
              }
            },
          };
          this.core.registerConnection(subscriber);

          const ready: ServerReadyFrame = {
            type: "server_ready",
            v: PROTOCOL_VERSION,
            daemonId: this.core.identityStore.daemonId,
            daemonName: this.core.identityStore.daemonName,
            paired: true,
          };
          this.sendJsonSafe(sock, ready);
          const initialAttention = this.core.getWorkItemsAttention?.() ?? null;
          if (initialAttention && subscriber) {
            subscriber.send({ type: "work_items_updated", attention: initialAttention });
          }
        } catch (err) {
          failAndClose("INVALID_FRAME", err instanceof Error ? err.message : "Invalid client_auth");
        }
        return;
      }

      if (phase === "established" && channel && subscriber) {
        let decrypted: unknown;
        try {
          const envelope = parseEncryptedEnvelope(parsed);
          decrypted = channel.decryptJson(envelope);
        } catch (err) {
          const detail = err instanceof Error ? `${err.name}: ${err.message}` : "unknown error";
          console.warn(`[kiteon-daemon] decryptJson failed; closing client socket (1008): ${detail.slice(0, 200)}`);
          cleanupState();
          this.closeWithTerminateFallback(sock, 1008, "Encrypted envelope validation failed", 250);
          return;
        }
        const activeSub = subscriber;
        const msgObj =
          decrypted && typeof decrypted === "object"
            ? (decrypted as Record<string, unknown>)
            : undefined;
        const msgType = msgObj?.type;
        const isAlive = () => phase === "established" && sock.isOpen;
        const isThreadScopedQueued =
          msgType === "subscribe_thread" ||
          msgType === "unsubscribe_thread" ||
          msgType === "send_prompt" ||
          msgType === "queue_action" ||
          msgType === "rename_thread" ||
          msgType === "delete_thread" ||
          msgType === "switch_engine" ||
          msgType === "set_mode" ||
          msgType === "set_config_option";
        const isWorkspaceMutation =
          msgType === "create_workspace" ||
          msgType === "rename_workspace" ||
          msgType === "archive_workspace" ||
          (msgType === "create_thread" &&
            typeof msgObj?.workspaceId === "string" &&
            msgObj.workspaceId.trim().length > 0);

        if (isThreadScopedQueued) {
          const tid = typeof msgObj?.threadId === "string" ? msgObj.threadId : "";
          if (tid.length > 0) {
            let queuedPromptToken: { cancelled: boolean } | undefined;
            if (msgType === "send_prompt") {
              queuedPromptToken = { cancelled: false };
              let set = queuedPromptsByThread.get(tid);
              if (!set) {
                set = new Set();
                queuedPromptsByThread.set(tid, set);
              }
              set.add(queuedPromptToken);
            }
            const prev = threadQueues.get(tid) ?? Promise.resolve();
            const next = prev
              .then(() => {
                if (queuedPromptToken) {
                  const set = queuedPromptsByThread.get(tid);
                  set?.delete(queuedPromptToken);
                  if (set && set.size === 0) {
                    queuedPromptsByThread.delete(tid);
                  }
                }
                if (!isAlive()) return;
                return this.handleClientMessage(
                  decrypted,
                  activeSub,
                  isAlive,
                  queuedPromptsByThread,
                  queuedPromptToken,
                );
              })
              .catch(() => {
                // Errors are already reported back via encrypted response frames
              });
            const tail = next.finally(() => {
              if (threadQueues.get(tid) === tail) {
                threadQueues.delete(tid);
              }
            });
            threadQueues.set(tid, tail);
            return;
          }
        }

        if (isWorkspaceMutation) {
          workspaceQueue = workspaceQueue
            .then(() => {
              if (!isAlive()) return;
              return this.handleClientMessage(decrypted, activeSub, isAlive, queuedPromptsByThread);
            })
            .catch(() => {
              // Errors are already reported back via encrypted response frames
            });
          return;
        }

        // Dispatch control frames (ping, cancel_turn, reply_permission), read/discovery
        // queries (list_threads, list_engines, list_workspaces, probe_engine, get_usage),
        // create_thread, and malformed frames concurrently without HOL blocking.
        void this.handleClientMessage(decrypted, activeSub, isAlive, queuedPromptsByThread).catch(() => {
          // Errors are already reported back via encrypted response frames
        });
      }
    });
  }

  private async handleClientMessage(
    raw: unknown,
    sub: ClientSubscriber,
    isAlive: () => boolean,
    queuedPromptsByThread: Map<string, Set<{ cancelled: boolean }>>,
    queuedPromptToken?: { cancelled: boolean },
  ): Promise<void> {
    let msg: ReturnType<typeof parseClientMessage>;
    try {
      msg = parseClientMessage(raw);
    } catch (err) {
      const reqId =
        raw && typeof raw === "object" && typeof (raw as Record<string, unknown>).reqId === "string"
          ? ((raw as Record<string, unknown>).reqId as string)
          : "unknown";
      sub.send({
        type: "response",
        reqId,
        ok: false,
        error: { code: "INVALID_MESSAGE", message: err instanceof Error ? err.message : "Invalid message" },
      });
      return;
    }

    try {
      switch (msg.type) {
        case "ping":
          sub.send({ type: "pong", ...(msg.reqId ? { reqId: msg.reqId } : {}), ts: msg.ts, serverTs: Date.now() });
          return;
        case "list_engines": {
          const engines = await this.core.listEngines();
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { ...engines },
          });
          return;
        }
        case "probe_engine": {
          const result = await this.core.probeEngineModels({
            engineId: msg.engineId,
            force: msg.force,
          });
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { ...result },
          });
          return;
        }
        case "list_threads": {
          const threads = await this.core.listThreads();
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { threads },
          });
          return;
        }
        case "create_thread": {
          const thread = await this.core.createThread(
            msg.cwd,
            msg.engineId,
            msg.title,
            msg.modelId,
            msg.workspaceId,
          );
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { thread },
          });
          return;
        }
        case "list_workspaces": {
          const directory = this.core.listWorkspaces
            ? await this.core.listWorkspaces()
            : { supported: false, projects: [], workspaces: [] };
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { ...directory },
          });
          return;
        }
        case "create_workspace": {
          if (!this.core.createWorkspace) {
            throw createDaemonError(
              "UNSUPPORTED_BY_BACKEND",
              "Workspace creation is not supported by this backend",
            );
          }
          const workspace = await this.core.createWorkspace({
            kind: msg.kind,
            ...(msg.path !== undefined ? { path: msg.path } : {}),
            ...(msg.projectId !== undefined ? { projectId: msg.projectId } : {}),
            ...(msg.title !== undefined ? { title: msg.title } : {}),
            ...(msg.mode !== undefined ? { mode: msg.mode } : {}),
            ...(msg.branchName !== undefined ? { branchName: msg.branchName } : {}),
            ...(msg.baseBranch !== undefined ? { baseBranch: msg.baseBranch } : {}),
          });
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { workspace },
          });
          return;
        }
        case "rename_workspace": {
          if (!this.core.renameWorkspace) {
            throw createDaemonError(
              "UNSUPPORTED_BY_BACKEND",
              "Workspace renaming is not supported by this backend",
            );
          }
          const workspace = await this.core.renameWorkspace(msg.workspaceId, msg.title);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { workspace },
          });
          return;
        }
        case "archive_workspace": {
          if (!this.core.archiveWorkspace) {
            throw createDaemonError(
              "UNSUPPORTED_BY_BACKEND",
              "Workspace archiving is not supported by this backend",
            );
          }
          const result = await this.core.archiveWorkspace(msg.workspaceId);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result,
          });
          return;
        }
        case "rename_thread": {
          const thread = await this.core.renameThread(msg.threadId, msg.title);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { thread },
          });
          return;
        }
        case "delete_thread": {
          const result = await this.core.deleteThread(msg.threadId);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result,
          });
          return;
        }
        case "switch_engine": {
          const switched = await this.core.switchEngine(msg.threadId, msg.engineId, {
            modelId: msg.modelId,
            includeHandoffContext: msg.includeHandoffContext,
            handoffNote: msg.handoffNote,
          });
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { ...switched },
          });
          return;
        }
        case "subscribe_thread": {
          const batch = await this.core.subscribeThread(msg.threadId, msg.afterSeq, sub, msg.syncEpoch);
          // Guard against socket closing mid-async subscription hydration so backend
          // subscriber sets never retain disconnected sockets.
          if (!isAlive()) {
            try {
              await this.core.unsubscribeThread(msg.threadId, sub);
            } catch {
              // Best-effort cleanup after socket close
            }
            return;
          }
          sub.send(batch);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { subscribed: true, threadId: msg.threadId },
          });
          return;
        }
        case "get_thread_history": {
          const page = await this.core.getThreadHistory(msg.threadId, msg.cursor, msg.syncEpoch);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { ...page },
          });
          return;
        }
        case "unsubscribe_thread":
          await this.core.unsubscribeThread(msg.threadId, sub);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { unsubscribed: true, threadId: msg.threadId },
          });
          return;
        case "send_prompt": {
          if (queuedPromptToken?.cancelled) {
            sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { accepted: true } });
            return;
          }
          const result = await this.core.sendPrompt(
            msg.threadId,
            msg.text,
            msg.clientMessageId,
            msg.attachments,
            msg.delivery !== undefined ? { delivery: msg.delivery } : undefined,
          );
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result });
          return;
        }
        case "queue_action": {
          if (!this.core.performQueueAction) {
            throw createDaemonError(
              "UNSUPPORTED_BY_BACKEND",
              "Server queue actions are not supported by this backend",
            );
          }
          const result = await this.core.performQueueAction(msg.threadId, {
            action: msg.action,
            ...(msg.messageId !== undefined ? { messageId: msg.messageId } : {}),
            ...(msg.text !== undefined ? { text: msg.text } : {}),
            ...(msg.beforeMessageId !== undefined ? { beforeMessageId: msg.beforeMessageId } : {}),
            ...(msg.afterMessageId !== undefined ? { afterMessageId: msg.afterMessageId } : {}),
          });
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { ...result } });
          return;
        }
        case "skip_async_question": {
          if (!this.core.skipAsyncQuestion) {
            throw createDaemonError(
              "UNSUPPORTED_BY_BACKEND",
              "Async questions are not supported by this backend",
            );
          }
          const result = await this.core.skipAsyncQuestion(msg.threadId, msg.itemId);
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { ...result } });
          return;
        }
        case "cancel_turn": {
          let cancelledQueued = false;
          const queuedTokens = queuedPromptsByThread.get(msg.threadId);
          if (queuedTokens) {
            for (const token of queuedTokens) {
              if (!token.cancelled) {
                token.cancelled = true;
                cancelledQueued = true;
              }
            }
          }
          const result = await this.core.cancelTurn(msg.threadId);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { cancelled: result.cancelled || cancelledQueued },
          });
          return;
        }
        case "reply_permission": {
          const extra =
            msg.answers || msg.updatedInput || msg.message
              ? {
                  ...(msg.answers ? { answers: msg.answers } : {}),
                  ...(msg.updatedInput ? { updatedInput: msg.updatedInput } : {}),
                  ...(msg.message ? { message: msg.message } : {}),
                }
              : undefined;
          const result = await this.core.replyPermission(
            msg.threadId,
            msg.requestId,
            msg.outcome,
            msg.optionId,
            sub.clientId,
            extra,
          );
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result });
          return;
        }
        case "set_mode": {
          const config = await this.core.setMode(msg.threadId, msg.modeId);
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { config } });
          return;
        }
        case "set_config_option": {
          const config = await this.core.setConfigOption(msg.threadId, msg.configId, msg.value);
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { config } });
          return;
        }
        case "get_usage": {
          let usage: Awaited<ReturnType<NonNullable<KiteonSessionBackend["getUsage"]>>>;
          if (this.core.getUsage) {
            usage = await this.core.getUsage({ forceRefresh: msg.forceRefresh });
          } else {
            const threads = await Promise.resolve()
              .then(() => this.core.listThreads())
              .catch(() => []);
            const byEngine = Object.create(null) as Record<string, number>;
            let activeThreads = 0;
            for (const t of threads) {
              if (t.status === "running" || t.status === "waiting_permission") {
                activeThreads += 1;
              }
              const eng = t.activeEngineId?.trim() || "acp";
              byEngine[eng] = (byEngine[eng] ?? 0) + 1;
            }
            usage = {
              fetchedAt: Date.now(),
              source: "acp" as const,
              providers: [],
              localSummary: { activeThreads, totalThreads: threads.length, byEngine: { ...byEngine } },
            };
          }
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { usage } });
          return;
        }
        case "get_capabilities": {
          const undeclaredReason = "Capability not explicitly declared by backend";
          const capabilities: BackendCapabilitiesSnapshot = this.core.getCapabilities
            ? await this.core.getCapabilities()
            : {
                schemaVersion: 1,
                backendId: "custom",
                displayName: "Custom Backend",
                continuityMode: "headless_local",
                protocolSummary: "Custom KiteonSessionBackend",
                deleteSemantics: "delete",
                capabilities: {
                  compliantAccess: { level: "partial", reason: undeclaredReason },
                  sessionCrud: { level: "partial", reason: undeclaredReason },
                  turnStreaming: { level: "partial", reason: undeclaredReason },
                  losslessSync: { level: "partial", reason: undeclaredReason },
                  liveDesktopContinuity: { level: "unsupported", reason: undeclaredReason },
                  processTransparency: { level: "partial", reason: undeclaredReason },
                  structuredDiff: { level: "partial", reason: undeclaredReason },
                  permissionApproval: { level: "partial", reason: undeclaredReason },
                  runtimeControls: { level: "partial", reason: undeclaredReason },
                  imageAttachments: { level: "partial", reason: undeclaredReason },
                  historyPagination: { level: "partial", reason: undeclaredReason },
                  commandsAndContext: { level: "partial", reason: undeclaredReason },
                  workspaceHierarchy: {
                    level: this.core.listWorkspaces ? "partial" : "unsupported",
                    reason: undeclaredReason,
                  },
                  crossEngineHandoff: { level: "partial", reason: undeclaredReason },
                  providerUsage: {
                    level: this.core.getUsage ? "partial" : "unsupported",
                    reason: undeclaredReason,
                  },
                },
              };
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { capabilities } });
          return;
        }
        case "get_workspace_changes": {
          const snapshot = this.core.getWorkspaceChanges
            ? await this.core.getWorkspaceChanges({
                ...(msg.workspaceId !== undefined ? { workspaceId: msg.workspaceId } : {}),
                ...(msg.threadId !== undefined ? { threadId: msg.threadId } : {}),
                ...(msg.includeBranchCompare !== undefined
                  ? { includeBranchCompare: msg.includeBranchCompare }
                  : {}),
                ...(msg.baseRef !== undefined ? { baseRef: msg.baseRef } : {}),
              })
            : { supported: false, entries: [] };
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { ...snapshot } });
          return;
        }
        case "get_workspace_file_diff": {
          if (!this.core.getWorkspaceFileDiff) {
            throw createDaemonError(
              "UNSUPPORTED_BY_BACKEND",
              "Workspace diff is not supported by this backend",
            );
          }
          const diffResult = await this.core.getWorkspaceFileDiff({
            ...(msg.workspaceId !== undefined ? { workspaceId: msg.workspaceId } : {}),
            ...(msg.threadId !== undefined ? { threadId: msg.threadId } : {}),
            path: msg.path,
            ...(msg.area !== undefined ? { area: msg.area } : {}),
            ...(msg.staged !== undefined ? { staged: msg.staged } : {}),
            ...(msg.oldPath !== undefined ? { oldPath: msg.oldPath } : {}),
            ...(msg.baseRef !== undefined ? { baseRef: msg.baseRef } : {}),
          });
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { ...diffResult } });
          return;
        }
        case "list_work_items": {
          const result = this.core.listWorkItems
            ? await this.core.listWorkItems({
                ...(msg.workspaceId !== undefined ? { workspaceId: msg.workspaceId } : {}),
                ...(msg.threadId !== undefined ? { threadId: msg.threadId } : {}),
                ...(msg.ownerId !== undefined ? { ownerId: msg.ownerId } : {}),
                ...(msg.needsAttentionOnly !== undefined ? { needsAttentionOnly: msg.needsAttentionOnly } : {}),
                ...(msg.closedCursor !== undefined ? { closedCursor: msg.closedCursor } : {}),
                ...(msg.closedOnly !== undefined ? { closedOnly: msg.closedOnly } : {}),
              })
            : { supported: false, items: [], counts: {} };
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { ...result } });
          return;
        }
        case "get_work_item": {
          if (!this.core.getWorkItem) {
            throw createDaemonError("UNSUPPORTED_BY_BACKEND", "Work items are not supported by this backend");
          }
          const detail = await this.core.getWorkItem({
            itemRef: msg.itemRef,
            ...(msg.workspaceId !== undefined ? { workspaceId: msg.workspaceId } : {}),
            ...(msg.threadId !== undefined ? { threadId: msg.threadId } : {}),
            ...(msg.ownerId !== undefined ? { ownerId: msg.ownerId } : {}),
            ...(msg.beforeCursor !== undefined ? { beforeCursor: msg.beforeCursor } : {}),
          });
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { detail } });
          return;
        }
        case "reply_work_item": {
          if (!this.core.replyWorkItem) {
            throw createDaemonError("UNSUPPORTED_BY_BACKEND", "Work items are not supported by this backend");
          }
          const result = await this.core.replyWorkItem({
            itemId: msg.itemId,
            ...(msg.workspaceId !== undefined ? { workspaceId: msg.workspaceId } : {}),
            ...(msg.threadId !== undefined ? { threadId: msg.threadId } : {}),
            text: msg.text,
            ...(msg.promptId !== undefined ? { promptId: msg.promptId } : {}),
            ...(msg.skippedIndices !== undefined ? { skippedIndices: msg.skippedIndices } : {}),
            ...(msg.plainComment !== undefined ? { plainComment: msg.plainComment } : {}),
            ...(msg.clientRequestId !== undefined ? { clientRequestId: msg.clientRequestId } : {}),
          });
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { ...result } });
          return;
        }
        case "read_work_item_attachment": {
          if (!this.core.readWorkItemAttachment) {
            throw createDaemonError(
              "UNSUPPORTED_BY_BACKEND",
              "Work item attachments are not supported by this backend",
            );
          }
          const content = await this.core.readWorkItemAttachment({
            itemId: msg.itemId,
            ...(msg.workspaceId !== undefined ? { workspaceId: msg.workspaceId } : {}),
            ...(msg.threadId !== undefined ? { threadId: msg.threadId } : {}),
            attachmentRef: msg.attachmentRef,
            kind: msg.kind,
            ...(msg.offset !== undefined ? { offset: msg.offset } : {}),
            ...(msg.length !== undefined ? { length: msg.length } : {}),
          });
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { content } });
          return;
        }
        case "mark_work_items_opened": {
          if (!this.core.markWorkItemsOpened) {
            throw createDaemonError("UNSUPPORTED_BY_BACKEND", "Work items are not supported by this backend");
          }
          const result = await this.core.markWorkItemsOpened({
            ...(msg.workspaceId !== undefined ? { workspaceId: msg.workspaceId } : {}),
            ...(msg.ownerId !== undefined ? { ownerId: msg.ownerId } : {}),
            ...(msg.seenEventId !== undefined ? { seenEventId: msg.seenEventId } : {}),
          });
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result: { ...result } });
          return;
        }
      }
    } catch (err) {
      const code =
        err instanceof Error && typeof (err as Error & { code?: string }).code === "string"
          ? ((err as Error & { code?: string }).code as string)
          : "INTERNAL_ERROR";
      sub.send({
        type: "response",
        reqId: msg.reqId ?? "unknown",
        ok: false,
        error: { code, message: err instanceof Error ? err.message : String(err) },
      });
    }
  }
}
