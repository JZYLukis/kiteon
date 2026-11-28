import { fromBase64 } from "./e2ee.js";
import {
  ALLOWED_IMAGE_MIME_TYPES,
  AllowedImageMimeType,
  ClientAuthFrame,
  ClientHelloFrame,
  ClientMessage,
  EncryptedEnvelopeFrame,
  HandshakeErrorFrame,
  MAX_ATTACHMENT_BASE64_CHARS,
  MAX_PROMPT_ATTACHMENTS,
  MAX_TOTAL_ATTACHMENTS_BASE64_CHARS,
  PromptImageAttachment,
  PROTOCOL_VERSION,
  ServerHelloFrame,
  ServerReadyFrame,
} from "./types.js";

const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;

function isAllowedImageMime(v: unknown): v is AllowedImageMimeType {
  return typeof v === "string" && (ALLOWED_IMAGE_MIME_TYPES as readonly string[]).includes(v);
}

function detectImageMagicMime(bytes: Uint8Array): AllowedImageMimeType | null {
  if (
    bytes.length >= 8 &&
    bytes[0] === 0x89 &&
    bytes[1] === 0x50 &&
    bytes[2] === 0x4e &&
    bytes[3] === 0x47 &&
    bytes[4] === 0x0d &&
    bytes[5] === 0x0a &&
    bytes[6] === 0x1a &&
    bytes[7] === 0x0a
  ) {
    return "image/png";
  }
  if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return "image/jpeg";
  }
  if (
    bytes.length >= 12 &&
    bytes[0] === 0x52 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    return "image/webp";
  }
  return null;
}

function parseAttachments(raw: unknown): PromptImageAttachment[] | undefined {
  if (raw === undefined) return undefined;
  if (!Array.isArray(raw)) {
    throw new Error("send_prompt attachments must be an array");
  }
  if (raw.length > MAX_PROMPT_ATTACHMENTS) {
    throw new Error(`send_prompt allows at most ${MAX_PROMPT_ATTACHMENTS} attachments`);
  }
  let totalChars = 0;
  const out: PromptImageAttachment[] = [];
  for (const item of raw) {
    if (!isRecord(item)) {
      throw new Error("Each attachment must be an object");
    }
    if (!isAllowedImageMime(item.mimeType)) {
      throw new Error(`Unsupported attachment mimeType: ${String(item.mimeType)}`);
    }
    if (
      typeof item.data !== "string" ||
      item.data.length === 0 ||
      item.data.length > MAX_ATTACHMENT_BASE64_CHARS
    ) {
      throw new Error("Invalid or oversized attachment base64 data");
    }
    let decodedBytes: Uint8Array;
    try {
      decodedBytes = fromBase64(item.data);
    } catch {
      throw new Error("Attachment data must be canonical base64");
    }
    const detectedMime = detectImageMagicMime(decodedBytes);
    if (detectedMime !== item.mimeType) {
      throw new Error(`Attachment content does not match declared mimeType (${item.mimeType})`);
    }
    totalChars += item.data.length;
    if (totalChars > MAX_TOTAL_ATTACHMENTS_BASE64_CHARS) {
      throw new Error("Total attachment payload exceeds limit");
    }
    let fileName: string | undefined;
    if (item.fileName !== undefined) {
      if (
        !isNonEmptyString(item.fileName, 128) ||
        item.fileName === "." ||
        item.fileName === ".." ||
        item.fileName.includes("/") ||
        item.fileName.includes("\\") ||
        CONTROL_CHARS_RE.test(item.fileName)
      ) {
        throw new Error("Invalid attachment fileName");
      }
      fileName = item.fileName;
    }
    out.push({
      mimeType: item.mimeType,
      data: item.data,
      ...(fileName ? { fileName } : {}),
    });
  }
  return out;
}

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
      if (typeof raw.ts !== "number" || !Number.isFinite(raw.ts)) throw new Error("ping requires finite numeric ts");
      return {
        type: "ping",
        ts: raw.ts,
        ...(isNonEmptyString(raw.reqId, 128) ? { reqId: raw.reqId } : {}),
      };
    case "list_engines":
      if (!isNonEmptyString(raw.reqId, 128)) throw new Error("list_engines requires reqId");
      return { type: "list_engines", reqId: raw.reqId };
    case "probe_engine": {
      if (!isNonEmptyString(raw.reqId, 128)) throw new Error("probe_engine requires reqId");
      let engineId: string | undefined;
      if (raw.engineId !== undefined) {
        if (
          !isNonEmptyString(raw.engineId, 128) ||
          raw.engineId.trim().length === 0 ||
          CONTROL_CHARS_RE.test(raw.engineId)
        ) {
          throw new Error("probe_engine engineId must be a valid non-empty string");
        }
        engineId = raw.engineId.trim();
      }
      if (raw.force !== undefined && typeof raw.force !== "boolean") {
        throw new Error("probe_engine force must be a boolean");
      }
      return {
        type: "probe_engine",
        reqId: raw.reqId,
        ...(engineId !== undefined ? { engineId } : {}),
        ...(raw.force !== undefined ? { force: raw.force } : {}),
      };
    }
    case "list_threads":
      if (!isNonEmptyString(raw.reqId, 128)) throw new Error("list_threads requires reqId");
      return { type: "list_threads", reqId: raw.reqId };
    case "create_thread": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.cwd, 2048) ||
        raw.cwd.trim().length === 0 ||
        CONTROL_CHARS_RE.test(raw.cwd)
      ) {
        throw new Error("create_thread requires reqId and valid cwd");
      }
      let modelId: string | undefined;
      if (raw.modelId !== undefined) {
        if (typeof raw.modelId !== "string" || raw.modelId.length > 256 || CONTROL_CHARS_RE.test(raw.modelId)) {
          throw new Error("create_thread modelId must be a string <= 256 chars without control characters");
        }
        const trimmedModel = raw.modelId.trim();
        if (trimmedModel.length > 0) {
          modelId = trimmedModel;
        }
      }
      let title: string | undefined;
      if (raw.title !== undefined) {
        if (typeof raw.title !== "string" || raw.title.length > 160 || CONTROL_CHARS_RE.test(raw.title)) {
          throw new Error("create_thread title must be a string <= 160 chars without control characters");
        }
        const trimmed = raw.title.trim();
        if (trimmed.length > 0) {
          title = trimmed;
        }
      }
      return {
        type: "create_thread",
        reqId: raw.reqId,
        cwd: raw.cwd,
        ...(isNonEmptyString(raw.engineId, 128) ? { engineId: raw.engineId } : {}),
        ...(modelId !== undefined ? { modelId } : {}),
        ...(title !== undefined ? { title } : {}),
      };
    }
    case "rename_thread": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, 128) ||
        typeof raw.title !== "string" ||
        raw.title.trim().length === 0 ||
        raw.title.length > 160 ||
        CONTROL_CHARS_RE.test(raw.title)
      ) {
        throw new Error("rename_thread requires reqId, threadId, and valid non-empty title (<= 160 chars)");
      }
      return {
        type: "rename_thread",
        reqId: raw.reqId,
        threadId: raw.threadId,
        title: raw.title.trim(),
      };
    }
    case "delete_thread":
      if (!isNonEmptyString(raw.reqId, 128) || !isNonEmptyString(raw.threadId, 128)) {
        throw new Error("delete_thread requires reqId and threadId");
      }
      return {
        type: "delete_thread",
        reqId: raw.reqId,
        threadId: raw.threadId,
      };
    case "switch_engine": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, 128) ||
        !isNonEmptyString(raw.engineId, 128) ||
        raw.engineId.trim().length === 0 ||
        CONTROL_CHARS_RE.test(raw.engineId)
      ) {
        throw new Error("switch_engine requires reqId, threadId, and valid engineId");
      }
      if (raw.includeHandoffContext !== undefined && typeof raw.includeHandoffContext !== "boolean") {
        throw new Error("switch_engine includeHandoffContext must be a boolean");
      }
      let modelId: string | undefined;
      if (raw.modelId !== undefined) {
        if (typeof raw.modelId !== "string" || raw.modelId.length > 256 || CONTROL_CHARS_RE.test(raw.modelId)) {
          throw new Error("switch_engine modelId must be a string <= 256 chars without control characters");
        }
        const trimmedModel = raw.modelId.trim();
        if (trimmedModel.length > 0) {
          modelId = trimmedModel;
        }
      }
      if (raw.handoffNote !== undefined) {
        if (
          typeof raw.handoffNote !== "string" ||
          raw.handoffNote.length > 2000 ||
          /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(raw.handoffNote)
        ) {
          throw new Error("switch_engine handoffNote must be a string <= 2000 chars without control characters");
        }
      }
      const trimmedNote = typeof raw.handoffNote === "string" ? raw.handoffNote.trim() : "";
      return {
        type: "switch_engine",
        reqId: raw.reqId,
        threadId: raw.threadId,
        engineId: raw.engineId.trim(),
        ...(modelId !== undefined ? { modelId } : {}),
        ...(raw.includeHandoffContext !== undefined ? { includeHandoffContext: raw.includeHandoffContext } : {}),
        ...(trimmedNote.length > 0 ? { handoffNote: trimmedNote } : {}),
      };
    }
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
    case "send_prompt": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, 128) ||
        typeof raw.text !== "string" ||
        Buffer.byteLength(raw.text, "utf8") > 512 * 1024
      ) {
        throw new Error("send_prompt requires reqId, threadId, and string text within 512 KiB UTF-8");
      }
      const attachments = parseAttachments(raw.attachments);
      if (raw.text.trim().length === 0 && (!attachments || attachments.length === 0)) {
        throw new Error("send_prompt requires non-empty text or at least one attachment");
      }
      return {
        type: "send_prompt",
        reqId: raw.reqId,
        threadId: raw.threadId,
        text: raw.text,
        ...(attachments && attachments.length > 0 ? { attachments } : {}),
        ...(isNonEmptyString(raw.clientMessageId, 128) ? { clientMessageId: raw.clientMessageId } : {}),
      };
    }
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
    case "get_usage":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId)
      ) {
        throw new Error("get_usage requires a valid reqId");
      }
      if (raw.forceRefresh !== undefined && typeof raw.forceRefresh !== "boolean") {
        throw new Error("get_usage forceRefresh must be a boolean");
      }
      return {
        type: "get_usage",
        reqId: raw.reqId,
        ...(raw.forceRefresh !== undefined ? { forceRefresh: raw.forceRefresh } : {}),
      };
    default:
      throw new Error(`Unknown client message type: ${raw.type}`);
  }
}
