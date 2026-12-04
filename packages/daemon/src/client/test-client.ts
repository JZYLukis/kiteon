import { EventEmitter } from "node:events";
import { WebSocket } from "ws";
import {
  ClientAuthFrame,
  ClientHelloFrame,
  ClientMessage,
  computeHandshakeTranscript,
  computePairingProof,
  computePairingTokenId,
  computeSharedSecret,
  DaemonMessage,
  deriveTransportKeys,
  EncryptedChannel,
  fromBase64Url,
  generateEphemeralKeyPair,
  isHandshakeError,
  KEY_BYTES,
  NONCE_BYTES,
  parseEncryptedEnvelope,
  parseServerHello,
  parseServerReady,
  PROTOCOL_VERSION,
  randomBytes,
  RawKeyPair,
  ServerReadyFrame,
  SIGNATURE_BYTES,
  signHandshake,
  timingSafeEqualBytes,
  toBase64Url,
  verifyHandshake,
} from "@kiteon/protocol";

export interface KiteonNodeClientOptions {
  url: string;
  clientId: string;
  clientLabel?: string;
  clientIdentity: RawKeyPair;
  pinnedDaemonIdentityPub: string; // canonical base64url(32B Ed25519 pubkey)
  pairingToken?: string; // raw 32B base64url token from QR URI (never transmitted raw!)
  connectTimeoutMs?: number;
  requestTimeoutMs?: number;
}

/**
 * Reference Node.js E2EE client mirroring the handshake & framing flow that
 * Dart `kiteon_client` implements in Phase 1 Batch 2.
 */
export class KiteonNodeClient extends EventEmitter {
  private readonly opts: KiteonNodeClientOptions;
  private ws: WebSocket | null = null;
  private channel: EncryptedChannel | null = null;
  private nextReqId = 1;
  private readonly pendingReqs = new Map<
    string,
    {
      resolve: (msg: Extract<DaemonMessage, { type: "response" }>) => void;
      reject: (err: Error) => void;
      timer: NodeJS.Timeout;
    }
  >();

  constructor(opts: KiteonNodeClientOptions) {
    super();
    this.opts = opts;
  }

  async connect(): Promise<ServerReadyFrame> {
    const pinnedDaemonPubBytes = fromBase64Url(this.opts.pinnedDaemonIdentityPub, KEY_BYTES);
    const pairingTokenBytes = this.opts.pairingToken
      ? fromBase64Url(this.opts.pairingToken, KEY_BYTES)
      : undefined;
    const pairingTokenId = pairingTokenBytes
      ? toBase64Url(computePairingTokenId(pairingTokenBytes))
      : undefined;
    const clientEph = generateEphemeralKeyPair();
    const clientNonce = randomBytes(NONCE_BYTES);
    const timeoutMs = this.opts.connectTimeoutMs ?? 10_000;

    return new Promise<ServerReadyFrame>((resolve, reject) => {
      const ws = new WebSocket(this.opts.url);
      this.ws = ws;
      let phase: "await_server_hello" | "await_server_ready" | "established" | "closed" =
        "await_server_hello";
      let pendingChannel: EncryptedChannel | null = null;
      let settled = false;

      const failConnect = (err: Error) => {
        clearTimeout(connectTimer);
        phase = "closed";
        pendingChannel?.dispose();
        pendingChannel = null;
        this.channel?.dispose();
        this.channel = null;
        if (!settled) {
          settled = true;
          reject(err);
        }
        try {
          ws.close();
        } catch {
          // ignore
        }
      };

      const connectTimer = setTimeout(() => {
        failConnect(new Error(`Handshake connect timeout (${timeoutMs}ms)`));
      }, timeoutMs);

      ws.once("error", (err) => failConnect(err instanceof Error ? err : new Error(String(err))));

      ws.once("open", () => {
        const hello: ClientHelloFrame = {
          type: "client_hello",
          v: PROTOCOL_VERSION,
          clientId: this.opts.clientId,
          clientIdentityPub: toBase64Url(this.opts.clientIdentity.publicKey),
          clientEphPub: toBase64Url(clientEph.publicKey),
          clientNonce: toBase64Url(clientNonce),
          ...(this.opts.clientLabel ? { clientLabel: this.opts.clientLabel } : {}),
          ...(pairingTokenId ? { pairingTokenId } : {}),
        };
        ws.send(JSON.stringify(hello));
      });

      ws.on("close", (code, reason) => {
        clearTimeout(connectTimer);
        phase = "closed";
        pendingChannel?.dispose();
        pendingChannel = null;
        this.channel?.dispose();
        this.channel = null;
        const msg = `Connection closed (${code}: ${reason.toString("utf8")})`;
        if (!settled) {
          settled = true;
          reject(new Error(msg));
        }
        for (const [id, p] of this.pendingReqs.entries()) {
          clearTimeout(p.timer);
          this.pendingReqs.delete(id);
          p.reject(new Error(msg));
        }
        this.emit("close", { code, reason: reason.toString("utf8") });
      });

      ws.on("message", (rawData) => {
        if (phase === "closed") return;
        let parsed: unknown;
        try {
          parsed = JSON.parse(typeof rawData === "string" ? rawData : rawData.toString("utf8"));
        } catch {
          failConnect(new Error("Invalid JSON from daemon"));
          return;
        }

        if (phase !== "established" && isHandshakeError(parsed)) {
          failConnect(new Error(`Handshake error (${parsed.code}): ${parsed.message}`));
          return;
        }

        if (phase === "await_server_hello") {
          try {
            const sHello = parseServerHello(parsed);
            const daemonPubBytes = fromBase64Url(sHello.daemonIdentityPub, KEY_BYTES);
            if (!timingSafeEqualBytes(daemonPubBytes, pinnedDaemonPubBytes)) {
              failConnect(new Error("Daemon identity public key mismatch (possible MITM)"));
              return;
            }
            const daemonEphPub = fromBase64Url(sHello.daemonEphPub, KEY_BYTES);
            const daemonNonce = fromBase64Url(sHello.daemonNonce, NONCE_BYTES);
            const serverSig = fromBase64Url(sHello.serverSig, SIGNATURE_BYTES);

            const transcriptHash = computeHandshakeTranscript({
              clientIdentityPub: this.opts.clientIdentity.publicKey,
              daemonIdentityPub: daemonPubBytes,
              clientEphPub: clientEph.publicKey,
              daemonEphPub,
              clientNonce,
              daemonNonce,
              clientId: this.opts.clientId,
              clientLabel: this.opts.clientLabel ?? "",
            });

            if (!verifyHandshake("server", transcriptHash, serverSig, daemonPubBytes)) {
              failConnect(new Error("Invalid daemon handshake signature"));
              return;
            }

            let sharedSecret: Uint8Array | null = null;
            try {
              sharedSecret = computeSharedSecret(clientEph.privateKey, daemonEphPub);
              const keys = deriveTransportKeys(sharedSecret, transcriptHash);
              pendingChannel = new EncryptedChannel("client", keys);
            } finally {
              sharedSecret?.fill(0);
              clientEph.privateKey.fill(0);
            }

            const clientSig = signHandshake("client", transcriptHash, this.opts.clientIdentity.privateKey);
            const pairingProof = pairingTokenBytes
              ? toBase64Url(computePairingProof(pairingTokenBytes, transcriptHash))
              : undefined;
            const authFrame: ClientAuthFrame = {
              type: "client_auth",
              v: PROTOCOL_VERSION,
              clientSig: toBase64Url(clientSig),
              ...(pairingProof ? { pairingProof } : {}),
            };
            phase = "await_server_ready";
            ws.send(JSON.stringify(authFrame));
          } catch (err) {
            failConnect(err instanceof Error ? err : new Error(String(err)));
          }
          return;
        }

        if (phase === "await_server_ready" && pendingChannel) {
          try {
            const ready = parseServerReady(parsed);
            clearTimeout(connectTimer);
            this.channel = pendingChannel;
            pendingChannel = null;
            phase = "established";
            settled = true;
            resolve(ready);
          } catch (err) {
            failConnect(err instanceof Error ? err : new Error(String(err)));
          }
          return;
        }

        if (phase === "established" && this.channel) {
          try {
            const envelope = parseEncryptedEnvelope(parsed);
            const msg = this.channel.decryptJson<DaemonMessage>(envelope);
            if (msg.type === "response") {
              const p = this.pendingReqs.get(msg.reqId);
              if (p) {
                clearTimeout(p.timer);
                this.pendingReqs.delete(msg.reqId);
                p.resolve(msg);
              }
            }
            this.emit("message", msg);
          } catch (err) {
            phase = "closed";
            ws.close(1008, "Decrypt failed");
            this.emit("protocol_error", err);
            if (this.listenerCount("error") > 0) {
              this.emit("error", err);
            }
          }
        }
      });
    });
  }

  sendRawFrame(frame: unknown): void {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) {
      throw new Error("WebSocket not open");
    }
    this.ws.send(JSON.stringify(frame));
  }

  encryptMessage(msg: ClientMessage) {
    if (!this.channel) throw new Error("Channel not established");
    return this.channel.encryptJson(msg);
  }

  async request(
    msgWithoutReqId:
      | { type: "list_engines" }
      | { type: "probe_engine"; engineId?: string; force?: boolean }
      | { type: "list_threads" }
      | {
          type: "create_thread";
          cwd: string;
          engineId?: string;
          modelId?: string;
          title?: string;
          workspaceId?: string;
        }
      | { type: "list_workspaces" }
      | {
          type: "create_workspace";
          kind: "directory" | "worktree";
          path?: string;
          projectId?: string;
          title?: string;
          mode?: "branch-off" | "checkout";
          branchName?: string;
          baseBranch?: string;
        }
      | { type: "rename_workspace"; workspaceId: string; title: string }
      | { type: "archive_workspace"; workspaceId: string }
      | { type: "rename_thread"; threadId: string; title: string }
      | { type: "delete_thread"; threadId: string }
      | {
          type: "switch_engine";
          threadId: string;
          engineId: string;
          modelId?: string;
          includeHandoffContext?: boolean;
          handoffNote?: string;
        }
      | { type: "subscribe_thread"; threadId: string; afterSeq: number; syncEpoch?: string }
      | { type: "unsubscribe_thread"; threadId: string }
      | {
          type: "send_prompt";
          threadId: string;
          text: string;
          attachments?: Extract<ClientMessage, { type: "send_prompt" }>["attachments"];
          clientMessageId?: string;
        }
      | { type: "cancel_turn"; threadId: string }
      | {
          type: "reply_permission";
          threadId: string;
          requestId: string;
          outcome: "selected" | "cancelled";
          optionId?: string;
          answers?: Record<string, string | string[]>;
          updatedInput?: Record<string, unknown>;
          message?: string;
        }
      | { type: "set_mode"; threadId: string; modeId: string }
      | { type: "set_config_option"; threadId: string; configId: string; value: string }
      | { type: "get_usage"; forceRefresh?: boolean }
      | { type: "get_capabilities" },
    options?: { timeoutMs?: number },
  ): Promise<Extract<DaemonMessage, { type: "response" }>> {
    if (!this.ws || !this.channel || this.ws.readyState !== WebSocket.OPEN) {
      throw new Error("Client not connected");
    }
    const reqId = `req_${this.nextReqId++}`;
    const full = { ...msgWithoutReqId, reqId } as ClientMessage;
    const envelope = this.channel.encryptJson(full);
    const timeoutMs = Math.max(50, options?.timeoutMs ?? this.opts.requestTimeoutMs ?? 30_000);

    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pendingReqs.delete(reqId);
        reject(new Error(`Request timeout (${timeoutMs}ms): ${msgWithoutReqId.type}`));
      }, timeoutMs);
      timer.unref?.();
      this.pendingReqs.set(reqId, { resolve, reject, timer });
      try {
        this.ws!.send(JSON.stringify(envelope));
      } catch (err) {
        clearTimeout(timer);
        this.pendingReqs.delete(reqId);
        reject(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }

  async close(): Promise<void> {
    if (!this.ws) {
      this.channel?.dispose();
      this.channel = null;
      return;
    }
    const ws = this.ws;
    this.ws = null;
    if (ws.readyState === WebSocket.CLOSED) {
      this.channel?.dispose();
      this.channel = null;
      return;
    }
    await new Promise<void>((resolve) => {
      ws.once("close", () => resolve());
      ws.close(1000, "Client closing");
    });
    this.channel?.dispose();
    this.channel = null;
  }
}
