import http from "node:http";
import os from "node:os";
import { WebSocket, WebSocketServer } from "ws";
import {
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
import { ClientSubscriber, DaemonCore } from "../core/daemon-core.js";
import { rankLanAddresses } from "./lan-network.js";

export interface KiteonWsServerOptions {
  host?: string;
  port?: number;
  handshakeTimeoutMs?: number;
  preHelloTimeoutMs?: number;
  maxPayloadBytes?: number;
  maxBufferedBytes?: number;
  maxConnections?: number;
  maxPendingHandshakes?: number;
  maxPendingHandshakesPerIp?: number;
  maxHandshakesPerMinutePerIp?: number;
}

function normalizeRemoteIp(raw: string | undefined): string {
  if (!raw) return "unknown";
  return raw.startsWith("::ffff:") ? raw.slice("::ffff:".length) : raw;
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

export class KiteonWsServer {
  private readonly core: DaemonCore;
  private readonly host: string;
  private readonly requestedPort: number;
  private readonly handshakeTimeoutMs: number;
  private readonly preHelloTimeoutMs: number;
  private readonly maxPayloadBytes: number;
  private readonly maxBufferedBytes: number;
  private readonly maxConnections: number;
  private readonly maxPendingHandshakes: number;
  private readonly maxPendingHandshakesPerIp: number;
  private readonly maxHandshakesPerMinutePerIp: number;
  private httpServer: http.Server | null = null;
  private wss: WebSocketServer | null = null;
  private pendingHandshakeCount = 0;
  private readonly pendingHandshakesByIp = new Map<string, number>();
  private readonly handshakeAttemptsByIp = new Map<string, number[]>();

  constructor(core: DaemonCore, options: KiteonWsServerOptions = {}) {
    this.core = core;
    this.host = options.host ?? "127.0.0.1";
    this.requestedPort = options.port ?? 8765;
    this.handshakeTimeoutMs = options.handshakeTimeoutMs ?? 10_000;
    this.preHelloTimeoutMs = Math.min(options.preHelloTimeoutMs ?? 3_000, this.handshakeTimeoutMs);
    this.maxPayloadBytes = options.maxPayloadBytes ?? 12 * 1024 * 1024;
    this.maxBufferedBytes = options.maxBufferedBytes ?? 16 * 1024 * 1024;
    this.maxConnections = options.maxConnections ?? 32;
    this.maxPendingHandshakes = options.maxPendingHandshakes ?? 16;
    this.maxPendingHandshakesPerIp = options.maxPendingHandshakesPerIp ?? 2;
    this.maxHandshakesPerMinutePerIp = options.maxHandshakesPerMinutePerIp ?? 30;
  }

  async start(): Promise<{ host: string; port: number; wsPath: string }> {
    if (this.httpServer) {
      return this.addressInfo();
    }

    const httpServer = http.createServer((req, res) => {
      if (req.url === "/health") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: true, protocolVersion: PROTOCOL_VERSION }));
        return;
      }
      res.writeHead(404);
      res.end();
    });

    const wss = new WebSocketServer({
      server: httpServer,
      path: "/ws",
      maxPayload: this.maxPayloadBytes,
    });

    wss.on("connection", (ws, req) => this.handleConnection(ws, req));

    await new Promise<void>((resolve, reject) => {
      httpServer.once("error", reject);
      httpServer.listen(this.requestedPort, this.host, () => {
        httpServer.off("error", reject);
        resolve();
      });
    });

    // Attach persistent post-listen error listeners so transient socket/server errors never crash the daemon
    httpServer.on("error", () => {});
    wss.on("error", () => {});

    this.httpServer = httpServer;
    this.wss = wss;
    return this.addressInfo();
  }

  addressInfo(): { host: string; port: number; wsPath: string } {
    const addr = this.httpServer?.address();
    if (!addr || typeof addr === "string") {
      throw new Error("Server is not listening");
    }
    return { host: addr.address, port: addr.port, wsPath: "/ws" };
  }

  getLanWsEndpoints(): { url: string; interfaceName: string; isVirtual: boolean }[] {
    const { host, port, wsPath } = this.addressInfo();
    if (host === "127.0.0.1" || host === "::1" || host === "localhost") {
      return [{ url: `ws://127.0.0.1:${port}${wsPath}`, interfaceName: "loopback", isVirtual: false }];
    }
    if (host !== "0.0.0.0" && host !== "::") {
      return [{ url: `ws://${host}:${port}${wsPath}`, interfaceName: "bound", isVirtual: false }];
    }
    const ranked = rankLanAddresses(os.networkInterfaces());
    if (ranked.length === 0) {
      return [{ url: `ws://127.0.0.1:${port}${wsPath}`, interfaceName: "loopback", isVirtual: false }];
    }
    return ranked.map((item) => ({
      url: `ws://${item.address}:${port}${wsPath}`,
      interfaceName: item.interfaceName,
      isVirtual: item.isVirtual,
    }));
  }

  getLanWsUrls(): string[] {
    return this.getLanWsEndpoints().map((e) => e.url);
  }

  async close(): Promise<void> {
    if (this.wss) {
      for (const client of this.wss.clients) {
        try {
          client.close(1001, "Daemon shutting down");
        } catch {
          // ignore
        }
      }
      await new Promise<void>((resolve) => this.wss!.close(() => resolve()));
      this.wss = null;
    }
    if (this.httpServer) {
      await new Promise<void>((resolve) => this.httpServer!.close(() => resolve()));
      this.httpServer = null;
    }
    this.pendingHandshakeCount = 0;
    this.pendingHandshakesByIp.clear();
    this.handshakeAttemptsByIp.clear();
  }

  private allowHandshakeFromIp(ip: string): boolean {
    const now = Date.now();
    const cutoff = now - 60_000;
    const recent = (this.handshakeAttemptsByIp.get(ip) ?? []).filter((t) => t > cutoff);
    if (recent.length >= this.maxHandshakesPerMinutePerIp) {
      this.handshakeAttemptsByIp.set(ip, recent);
      return false;
    }
    recent.push(now);
    this.handshakeAttemptsByIp.set(ip, recent);
    // Keep IP map bounded
    if (this.handshakeAttemptsByIp.size > 512) {
      for (const [k, v] of this.handshakeAttemptsByIp.entries()) {
        if (v.length === 0 || v[v.length - 1]! <= cutoff) {
          this.handshakeAttemptsByIp.delete(k);
        }
      }
    }
    return true;
  }

  private closeWithTerminateFallback(ws: WebSocket, code: number, reason: string, graceMs = 1000): void {
    try {
      ws.close(code, reason);
    } catch {
      try {
        ws.terminate();
      } catch {
        // ignore
      }
      return;
    }
    const timer = setTimeout(() => {
      if (ws.readyState !== WebSocket.CLOSED) {
        try {
          ws.terminate();
        } catch {
          // ignore
        }
      }
    }, graceMs);
    timer.unref();
    ws.once("close", () => clearTimeout(timer));
  }

  private sendJsonSafe(ws: WebSocket, obj: unknown, isControlFrame = false): boolean {
    if (ws.readyState !== WebSocket.OPEN) return false;
    const limit = isControlFrame ? this.maxBufferedBytes + 4 * 1024 * 1024 : this.maxBufferedBytes;
    if (ws.bufferedAmount > limit) {
      this.closeWithTerminateFallback(ws, 1008, "Slow consumer backpressure limit exceeded", 500);
      return false;
    }
    try {
      ws.send(JSON.stringify(obj));
      return true;
    } catch {
      try {
        ws.terminate();
      } catch {
        // ignore
      }
      return false;
    }
  }

  private handleConnection(ws: WebSocket, req: http.IncomingMessage): void {
    const remoteIp = normalizeRemoteIp(req.socket.remoteAddress);
    if ((this.wss?.clients.size ?? 0) > this.maxConnections) {
      this.closeWithTerminateFallback(ws, 1013, "Too many connections", 250);
      return;
    }
    const ipPending = this.pendingHandshakesByIp.get(remoteIp) ?? 0;
    if (
      this.pendingHandshakeCount >= this.maxPendingHandshakes ||
      ipPending >= this.maxPendingHandshakesPerIp ||
      !this.allowHandshakeFromIp(remoteIp)
    ) {
      const frame: HandshakeErrorFrame = {
        type: "handshake_error",
        v: PROTOCOL_VERSION,
        code: "UNAUTHORIZED",
        message: "Too many concurrent or frequent handshakes",
      };
      this.sendJsonSafe(ws, frame, true);
      this.closeWithTerminateFallback(ws, 1013, "Rate limited", 250);
      return;
    }

    let phase: "await_hello" | "await_auth" | "established" | "closed" = "await_hello";
    let pendingHandshake: PendingHandshakeState | null = null;
    let channel: EncryptedChannel | null = null;
    let subscriber: ClientSubscriber | null = null;
    let countedAsPending = true;
    let msgQueue: Promise<void> = Promise.resolve();
    this.pendingHandshakeCount += 1;
    this.pendingHandshakesByIp.set(remoteIp, ipPending + 1);

    const releasePending = () => {
      if (countedAsPending) {
        countedAsPending = false;
        this.pendingHandshakeCount = Math.max(0, this.pendingHandshakeCount - 1);
        const cur = (this.pendingHandshakesByIp.get(remoteIp) ?? 1) - 1;
        if (cur <= 0) {
          this.pendingHandshakesByIp.delete(remoteIp);
        } else {
          this.pendingHandshakesByIp.set(remoteIp, cur);
        }
      }
    };

    let handshakeTimer: NodeJS.Timeout;

    const cleanupState = () => {
      phase = "closed";
      clearTimeout(handshakeTimer);
      releasePending();
      pendingHandshake = null;
      channel = null;
      if (subscriber) {
        this.core.unregisterConnection(subscriber);
        subscriber = null;
      }
    };

    const failAndClose = (code: HandshakeErrorFrame["code"], message: string) => {
      if (phase === "closed") return;
      const frame: HandshakeErrorFrame = { type: "handshake_error", v: PROTOCOL_VERSION, code, message };
      this.sendJsonSafe(ws, frame, true);
      cleanupState();
      this.closeWithTerminateFallback(ws, 1008, code, 250);
    };

    // Short pre-client_hello timeout blocks unauthenticated slowloris slot holding;
    // extended to full handshakeTimeoutMs once a valid client_hello arrives.
    handshakeTimer = setTimeout(() => {
      if (phase !== "established" && phase !== "closed") {
        failAndClose("HANDSHAKE_TIMEOUT", "Handshake timed out");
      }
    }, this.preHelloTimeoutMs);

    ws.on("close", cleanupState);
    ws.on("error", cleanupState);

    ws.on("message", (rawData) => {
      if (phase === "closed") return;

      let parsed: unknown;
      try {
        const text = typeof rawData === "string" ? rawData : rawData.toString("utf8");
        parsed = JSON.parse(text);
      } catch {
        cleanupState();
        ws.close(1008, "Invalid JSON");
        return;
      }

      if (phase === "await_hello") {
        try {
          const hello = parseClientHello(parsed);
          const clientIdentityPub = fromBase64Url(hello.clientIdentityPub, KEY_BYTES);
          const clientIdentityPubCanonical = toBase64Url(clientIdentityPub);
          const clientEphPub = fromBase64Url(hello.clientEphPub, KEY_BYTES);
          const clientNonce = fromBase64Url(hello.clientNonce, NONCE_BYTES);

          const pairedRecord = this.core.identityStore.getPairedClient(clientIdentityPubCanonical);
          if (pairedRecord) {
            // Prevent paired devices from spoofing another device's clientId
            if (hello.clientId !== pairedRecord.clientId) {
              failAndClose("UNAUTHORIZED", "clientId does not match registered identity");
              return;
            }
          } else {
            if (!hello.pairingTokenId) {
              failAndClose("UNAUTHORIZED", "Client is not paired and no pairingTokenId provided");
              return;
            }
            // Validate canonical 32-byte tokenId
            fromBase64Url(hello.pairingTokenId, KEY_BYTES);
            if (!this.core.hasValidPairingTokenId(hello.pairingTokenId)) {
              failAndClose("INVALID_PAIRING_TOKEN", "Pairing token is invalid or expired");
              return;
            }
          }

          const daemonIdentity = this.core.identityStore.identityKeyPair;
          const daemonEph = generateEphemeralKeyPair();
          const daemonNonce = randomBytes(NONCE_BYTES);

          const sharedSecret = computeSharedSecret(daemonEph.privateKey, clientEphPub);
          const transcriptHash = computeHandshakeTranscript({
            clientIdentityPub,
            daemonIdentityPub: daemonIdentity.publicKey,
            clientEphPub,
            daemonEphPub: daemonEph.publicKey,
            clientNonce,
            daemonNonce,
            clientId: hello.clientId,
            clientLabel: hello.clientLabel ?? "",
          });
          const serverSig = signHandshake("server", transcriptHash, daemonIdentity.privateKey);
          const keys = deriveTransportKeys(sharedSecret, transcriptHash);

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
          this.sendJsonSafe(ws, serverHello);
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
          releasePending();
          channel = pendingHandshake.channel;
          pendingHandshake = null;
          phase = "established";

          const activeChannel = channel;
          subscriber = {
            clientId: authoritativeClientId,
            send: (msg: DaemonMessage) => {
              if (phase !== "established" || ws.readyState !== WebSocket.OPEN) return;
              try {
                const env = activeChannel.encryptJson(msg);
                const isControl = msg.type === "response" || msg.type === "pong";
                this.sendJsonSafe(ws, env, isControl);
              } catch {
                cleanupState();
                this.closeWithTerminateFallback(ws, 1011, "Encryption error", 250);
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
          this.sendJsonSafe(ws, ready);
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
        } catch {
          cleanupState();
          ws.close(1008, "Encrypted envelope validation failed");
          return;
        }
        const activeSub = subscriber;
        // Serialize per-connection commands so async RPCs (e.g. set_mode + send_prompt) execute strictly in wire order
        msgQueue = msgQueue
          .then(() => {
            if (phase !== "established") return;
            return this.handleClientMessage(decrypted, activeSub);
          })
          .catch(() => {
            // Errors are already reported back via encrypted response frames
          });
      }
    });
  }

  private async handleClientMessage(raw: unknown, sub: ClientSubscriber): Promise<void> {
    let msg;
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
        case "list_engines":
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: this.core.listEngines(),
          });
          return;
        case "list_threads":
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { threads: this.core.listThreads() },
          });
          return;
        case "create_thread": {
          const thread = await this.core.createThread(msg.cwd, msg.engineId, msg.title);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { thread },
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
            includeHandoffContext: msg.includeHandoffContext,
            handoffNote: msg.handoffNote,
          });
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: switched,
          });
          return;
        }
        case "subscribe_thread": {
          const batch = this.core.subscribeThread(msg.threadId, msg.afterSeq, sub);
          sub.send(batch);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { subscribed: true, threadId: msg.threadId },
          });
          return;
        }
        case "unsubscribe_thread":
          this.core.unsubscribeThread(msg.threadId, sub);
          sub.send({
            type: "response",
            reqId: msg.reqId,
            ok: true,
            result: { unsubscribed: true, threadId: msg.threadId },
          });
          return;
        case "send_prompt": {
          const result = await this.core.sendPrompt(
            msg.threadId,
            msg.text,
            msg.clientMessageId,
            msg.attachments,
          );
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result });
          return;
        }
        case "cancel_turn": {
          const result = this.core.cancelTurn(msg.threadId);
          sub.send({ type: "response", reqId: msg.reqId, ok: true, result });
          return;
        }
        case "reply_permission": {
          const result = this.core.replyPermission(
            msg.threadId,
            msg.requestId,
            msg.outcome,
            msg.optionId,
            sub.clientId,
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
