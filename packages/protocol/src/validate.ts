import {
  ClientAuthFrame,
  ClientHelloFrame,
  ClientMessage,
  EncryptedEnvelopeFrame,
  HandshakeErrorFrame,
  PROTOCOL_VERSION,
  ServerHelloFrame,
  ServerReadyFrame,
} from "./types.js";

function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

function isNonEmptyString(v: unknown, maxLen = 65536): v is string {
  return typeof v === "string" && v.length > 0 && v.length <= maxLen;
}

export function parseClientHello(raw: unknown): ClientHelloFrame {
  if (!isRecord(raw) || raw.type !== "client_hello") {
    throw new Error("Expected client_hello frame");
  }
  if (raw.v !== PROTOCOL_VERSION) {
    throw new Error(`Unsupported protocol version: ${String(raw.v)}`);
  }
  if (
    !isNonEmptyString(raw.clientId, 128) ||
    !isNonEmptyString(raw.clientIdentityPub, 128) ||
    !isNonEmptyString(raw.clientEphPub, 128) ||
    !isNonEmptyString(raw.clientNonce, 128)
  ) {
    throw new Error("Invalid client_hello fields");
  }
  if (raw.clientLabel !== undefined && !isNonEmptyString(raw.clientLabel, 128)) {
    throw new Error("Invalid clientLabel");
  }
  if (raw.pairingTokenId !== undefined && !isNonEmptyString(raw.pairingTokenId, 128)) {
    throw new Error("Invalid pairingTokenId");
  }
  if ("pairingToken" in raw && raw.pairingToken !== undefined) {
    throw new Error("Raw pairingToken must not be transmitted in client_hello; use pairingTokenId");
  }
  return {
    type: "client_hello",
    v: PROTOCOL_VERSION,
    clientId: raw.clientId,
    clientIdentityPub: raw.clientIdentityPub,
    clientEphPub: raw.clientEphPub,
    clientNonce: raw.clientNonce,
    ...(raw.clientLabel ? { clientLabel: raw.clientLabel } : {}),
    ...(raw.pairingTokenId ? { pairingTokenId: raw.pairingTokenId } : {}),
  };
}

export function parseServerHello(raw: unknown): ServerHelloFrame {
  if (!isRecord(raw) || raw.type !== "server_hello" || raw.v !== PROTOCOL_VERSION) {
    throw new Error("Expected valid server_hello frame");
  }
  if (
    !isNonEmptyString(raw.daemonIdentityPub, 128) ||
    !isNonEmptyString(raw.daemonEphPub, 128) ||
    !isNonEmptyString(raw.daemonNonce, 128) ||
    !isNonEmptyString(raw.serverSig, 256)
  ) {
    throw new Error("Invalid server_hello fields");
  }
  return {
    type: "server_hello",
    v: PROTOCOL_VERSION,
    daemonIdentityPub: raw.daemonIdentityPub,
    daemonEphPub: raw.daemonEphPub,
    daemonNonce: raw.daemonNonce,
    serverSig: raw.serverSig,
  };
}

export function parseClientAuth(raw: unknown): ClientAuthFrame {
  if (!isRecord(raw) || raw.type !== "client_auth" || raw.v !== PROTOCOL_VERSION) {
    throw new Error("Expected valid client_auth frame");
  }
  if (!isNonEmptyString(raw.clientSig, 256)) {
    throw new Error("Invalid clientSig");
  }
  if (raw.pairingProof !== undefined && !isNonEmptyString(raw.pairingProof, 128)) {
    throw new Error("Invalid pairingProof");
  }
  return {
    type: "client_auth",
    v: PROTOCOL_VERSION,
    clientSig: raw.clientSig,
    ...(raw.pairingProof ? { pairingProof: raw.pairingProof } : {}),
  };
}

export function parseServerReady(raw: unknown): ServerReadyFrame {
  if (!isRecord(raw) || raw.type !== "server_ready" || raw.v !== PROTOCOL_VERSION) {
    throw new Error("Expected valid server_ready frame");
  }
  if (
    !isNonEmptyString(raw.daemonId, 128) ||
    !isNonEmptyString(raw.daemonName, 128) ||
    typeof raw.paired !== "boolean"
  ) {
    throw new Error("Invalid server_ready fields");
  }
  return {
    type: "server_ready",
    v: PROTOCOL_VERSION,
    daemonId: raw.daemonId,
    daemonName: raw.daemonName,
    paired: raw.paired,
  };
}

export function isHandshakeError(raw: unknown): raw is HandshakeErrorFrame {
  return isRecord(raw) && raw.type === "handshake_error" && typeof raw.code === "string";
}

export function parseEncryptedEnvelope(raw: unknown): EncryptedEnvelopeFrame {
  if (!isRecord(raw) || raw.type !== "enc" || raw.v !== PROTOCOL_VERSION) {
    throw new Error("Expected valid encrypted envelope");
  }
  if (typeof raw.n !== "number" || !Number.isSafeInteger(raw.n) || raw.n < 1) {
    throw new Error("Invalid encrypted envelope counter");
  }
  if (!isNonEmptyString(raw.ct, 16 * 1024 * 1024)) {
    throw new Error("Invalid encrypted envelope ciphertext");
  }
  return {
    type: "enc",
    v: PROTOCOL_VERSION,
    n: raw.n,
    ct: raw.ct,
  };
}

export function parseClientMessage(raw: unknown): ClientMessage {
  if (!isRecord(raw) || typeof raw.type !== "string") {
    throw new Error("Invalid client message");
  }
  switch (raw.type) {
    case "ping":
      if (typeof raw.ts !== "number") throw new Error("ping requires numeric ts");
      return {
        type: "ping",
        ts: raw.ts,
        ...(isNonEmptyString(raw.reqId, 128) ? { reqId: raw.reqId } : {}),
      };
    case "list_threads":
      if (!isNonEmptyString(raw.reqId, 128)) throw new Error("list_threads requires reqId");
      return { type: "list_threads", reqId: raw.reqId };
    case "create_thread":
      if (!isNonEmptyString(raw.reqId, 128) || !isNonEmptyString(raw.cwd, 2048)) {
        throw new Error("create_thread requires reqId and cwd");
      }
      return {
        type: "create_thread",
        reqId: raw.reqId,
        cwd: raw.cwd,
        ...(isNonEmptyString(raw.engineId, 128) ? { engineId: raw.engineId } : {}),
        ...(isNonEmptyString(raw.title, 256) ? { title: raw.title } : {}),
      };
    case "subscribe_thread":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, 128) ||
        typeof raw.afterSeq !== "number" ||
        !Number.isSafeInteger(raw.afterSeq) ||
        raw.afterSeq < 0
      ) {
        throw new Error("subscribe_thread requires reqId, threadId, non-negative afterSeq");
      }
      return {
        type: "subscribe_thread",
        reqId: raw.reqId,
        threadId: raw.threadId,
        afterSeq: raw.afterSeq,
      };
    case "unsubscribe_thread":
      if (!isNonEmptyString(raw.reqId, 128) || !isNonEmptyString(raw.threadId, 128)) {
        throw new Error("unsubscribe_thread requires reqId and threadId");
      }
      return { type: "unsubscribe_thread", reqId: raw.reqId, threadId: raw.threadId };
    case "send_prompt":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, 128) ||
        !isNonEmptyString(raw.text, 512 * 1024)
      ) {
        throw new Error("send_prompt requires reqId, threadId, and text");
      }
      return {
        type: "send_prompt",
        reqId: raw.reqId,
        threadId: raw.threadId,
        text: raw.text,
        ...(isNonEmptyString(raw.clientMessageId, 128) ? { clientMessageId: raw.clientMessageId } : {}),
      };
    case "cancel_turn":
      if (!isNonEmptyString(raw.reqId, 128) || !isNonEmptyString(raw.threadId, 128)) {
        throw new Error("cancel_turn requires reqId and threadId");
      }
      return { type: "cancel_turn", reqId: raw.reqId, threadId: raw.threadId };
    case "reply_permission":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, 128) ||
        !isNonEmptyString(raw.requestId, 128) ||
        (raw.outcome !== "selected" && raw.outcome !== "cancelled")
      ) {
        throw new Error("Invalid reply_permission payload");
      }
      if (raw.outcome === "selected" && !isNonEmptyString(raw.optionId, 128)) {
        throw new Error("reply_permission outcome=selected requires optionId");
      }
      return {
        type: "reply_permission",
        reqId: raw.reqId,
        threadId: raw.threadId,
        requestId: raw.requestId,
        outcome: raw.outcome,
        ...(isNonEmptyString(raw.optionId, 128) ? { optionId: raw.optionId } : {}),
      };
    case "set_mode":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, 128) ||
        !isNonEmptyString(raw.modeId, 128)
      ) {
        throw new Error("set_mode requires reqId, threadId, modeId");
      }
      return { type: "set_mode", reqId: raw.reqId, threadId: raw.threadId, modeId: raw.modeId };
    case "set_config_option":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, 128) ||
        !isNonEmptyString(raw.configId, 128) ||
        !isNonEmptyString(raw.value, 256)
      ) {
        throw new Error("set_config_option requires reqId, threadId, configId, value");
      }
      return {
        type: "set_config_option",
        reqId: raw.reqId,
        threadId: raw.threadId,
        configId: raw.configId,
        value: raw.value,
      };
    default:
      throw new Error(`Unknown client message type: ${raw.type}`);
  }
}
