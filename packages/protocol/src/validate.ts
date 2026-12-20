import { fromBase64 } from "./e2ee.js";
import {
  ALLOWED_IMAGE_MIME_TYPES,
  AllowedImageMimeType,
  BACKEND_CAPABILITY_KEYS,
  BACKEND_CONTINUITY_MODES,
  BackendCapabilitiesMap,
  BackendCapabilitiesSnapshot,
  BackendContinuityMode,
  CAPABILITY_SUPPORT_LEVELS,
  CapabilityItemStatus,
  CapabilitySupportLevel,
  ClientAuthFrame,
  ClientHelloFrame,
  ClientMessage,
  CONNECTOR_HEALTH_STATUSES,
  ConnectorCapabilitySummary,
  ConnectorHealthStatus,
  EncryptedEnvelopeFrame,
  HandshakeErrorFrame,
  MAX_ATTACHMENT_BASE64_CHARS,
  MAX_PROMPT_ATTACHMENTS,
  MAX_TOTAL_ATTACHMENTS_BASE64_CHARS,
  PromptImageAttachment,
  PROTOCOL_VERSION,
  ServerHelloFrame,
  ServerReadyFrame,
  THREAD_DELETE_SEMANTICS,
  ThreadDeleteSemantics,
  VERIFICATION_TIERS,
  VerificationTier,
} from "./types.js";
import {
  MAX_ASYNC_QUESTION_ITEM_ID_CHARS,
  MAX_QUEUE_EDIT_TEXT_BYTES,
  MAX_QUEUE_MESSAGE_ID_CHARS,
  QUEUE_ACTION_TYPES,
  QueueActionType,
  SEND_PROMPT_DELIVERIES,
  SendPromptDelivery,
} from "./queue-types.js";
import {
  BACKEND_EXTENSION_KEYS,
  BackendCapabilityExtensions,
  MAX_CAPABILITY_EXTENSION_KEYS,
  MAX_WORKSPACE_DIFF_PATH_CHARS,
  MAX_WORKSPACE_REVIEW_URL_CHARS,
  WORKSPACE_CHANGE_AREAS,
  WorkspaceChangeArea,
} from "./workspace-diff-types.js";
import { parseWorkItemClientMessage } from "./work-item-validate.js";

const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const WINDOWS_DRIVE_PREFIX_RE = /^[a-zA-Z]:/;
const HTTP_SCHEME_WITH_SLASHES_RE = /^https?:\/\//i;
const LEADING_WS_DASH_RE = /^\s*-/;
const GIT_PATHSPEC_PREFIX_RE = /^:\(/;
const INVALID_GIT_REF_CHARS_RE = /[\s~^:?*\[\\]/;

function parseOptionalEntityId(raw: unknown, fieldName: string): string | undefined {
  if (raw === undefined) return undefined;
  if (typeof raw !== "string" || raw.length > MAX_ENTITY_ID_CHARS || CONTROL_CHARS_RE.test(raw)) {
    throw new Error(`${fieldName} must be a valid string <= ${MAX_ENTITY_ID_CHARS} chars`);
  }
  const trimmed = raw.trim();
  if (trimmed.length === 0) {
    throw new Error(`${fieldName} must be a non-empty string <= ${MAX_ENTITY_ID_CHARS} chars`);
  }
  return trimmed;
}

export function parseWorkspaceRelativeFilePath(raw: unknown, fieldName: string): string {
  if (typeof raw !== "string" || raw.length === 0 || raw.length > MAX_WORKSPACE_DIFF_PATH_CHARS) {
    throw new Error(`${fieldName} must be a non-empty relative path <= ${MAX_WORKSPACE_DIFF_PATH_CHARS} chars`);
  }
  if (CONTROL_CHARS_RE.test(raw) || raw.trim().length === 0) {
    throw new Error(`${fieldName} contains invalid characters`);
  }
  if (
    LEADING_WS_DASH_RE.test(raw) ||
    GIT_PATHSPEC_PREFIX_RE.test(raw) ||
    raw.startsWith("/") ||
    raw.startsWith("\\") ||
    WINDOWS_DRIVE_PREFIX_RE.test(raw)
  ) {
    throw new Error(`${fieldName} must be a safe relative path`);
  }
  const segments = raw.split(/[\\/]/);
  for (const seg of segments) {
    if (
      seg.length === 0 ||
      seg === "." ||
      seg === ".." ||
      seg.endsWith(".") ||
      seg.endsWith(" ")
    ) {
      throw new Error(`${fieldName} must not contain empty, trailing-dot/space, or traversal path segments`);
    }
  }
  return segments.join("/");
}

export function sanitizeWorkspaceReviewUrl(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  const trimmed = raw.trim();
  if (
    trimmed.length === 0 ||
    trimmed.length > MAX_WORKSPACE_REVIEW_URL_CHARS ||
    CONTROL_CHARS_RE.test(trimmed) ||
    !HTTP_SCHEME_WITH_SLASHES_RE.test(trimmed)
  ) {
    return undefined;
  }
  try {
    const parsed = new URL(trimmed);
    if ((parsed.protocol !== "https:" && parsed.protocol !== "http:") || !parsed.hostname) {
      return undefined;
    }
    return parsed.href;
  } catch {
    return undefined;
  }
}

function parseOptionalGitRef(raw: unknown, fieldName: string): string | undefined {
  if (raw === undefined) return undefined;
  if (typeof raw !== "string" || raw.length > 200 || CONTROL_CHARS_RE.test(raw)) {
    throw new Error(`${fieldName} must be a valid git ref string <= 200 chars`);
  }
  const trimmed = raw.trim();
  if (trimmed.length === 0) return undefined;
  if (
    trimmed === "@" ||
    INVALID_GIT_REF_CHARS_RE.test(trimmed) ||
    trimmed.startsWith("-") ||
    trimmed.startsWith("/") ||
    trimmed.endsWith("/") ||
    trimmed.endsWith(".") ||
    trimmed.endsWith(".lock") ||
    trimmed.includes("..") ||
    trimmed.includes("//") ||
    trimmed.includes("@{") ||
    trimmed.split("/").some((seg) => seg.length === 0 || seg.startsWith(".") || seg.endsWith(".lock"))
  ) {
    throw new Error(`${fieldName} contains invalid git ref characters or syntax`);
  }
  return trimmed;
}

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

const FORBIDDEN_RECORD_KEYS = new Set(["__proto__", "constructor", "prototype"]);
const MAX_REPLY_ANSWER_ENTRIES = 24;
const MAX_REPLY_ANSWER_KEY_CHARS = 2048;
const MAX_REPLY_ANSWER_STR_CHARS = 4096;
const MAX_REPLY_ANSWER_LIST_ITEMS = 32;
const MAX_REPLY_ANSWER_LIST_ITEM_CHARS = 1024;
const MAX_REPLY_UPDATED_INPUT_BYTES = 64 * 1024;
const MAX_REPLY_MESSAGE_CHARS = 4096;

function parseReplyAnswers(raw: unknown): Record<string, string | string[]> | undefined {
  if (raw === undefined) return undefined;
  if (!isRecord(raw)) {
    throw new Error("reply_permission answers must be an object");
  }
  const entries = Object.entries(raw);
  if (entries.length > MAX_REPLY_ANSWER_ENTRIES) {
    throw new Error(`reply_permission answers allows at most ${MAX_REPLY_ANSWER_ENTRIES} entries`);
  }
  const out: Record<string, string | string[]> = {};
  for (const [key, val] of entries) {
    if (
      FORBIDDEN_RECORD_KEYS.has(key) ||
      key.length === 0 ||
      key.length > MAX_REPLY_ANSWER_KEY_CHARS ||
      key.includes("\x00")
    ) {
      throw new Error("Invalid reply_permission answer key");
    }
    if (typeof val === "string") {
      if (val.length > MAX_REPLY_ANSWER_STR_CHARS || val.includes("\x00")) {
        throw new Error("Invalid reply_permission answer string");
      }
      out[key] = val;
    } else if (Array.isArray(val)) {
      if (val.length > MAX_REPLY_ANSWER_LIST_ITEMS) {
        throw new Error("Too many items in reply_permission answer array");
      }
      const list: string[] = [];
      for (const item of val) {
        if (typeof item !== "string" || item.length > MAX_REPLY_ANSWER_LIST_ITEM_CHARS || item.includes("\x00")) {
          throw new Error("Invalid item in reply_permission answer array");
        }
        list.push(item);
      }
      out[key] = list;
    } else {
      throw new Error("reply_permission answer value must be string or string[]");
    }
  }
  return out;
}

function sanitizeUpdatedInput(raw: unknown): Record<string, unknown> | undefined {
  if (raw === undefined) return undefined;
  if (!isRecord(raw)) {
    throw new Error("reply_permission updatedInput must be an object");
  }
  let serialized: string;
  try {
    serialized = JSON.stringify(raw);
  } catch {
    throw new Error("reply_permission updatedInput must be JSON-serializable");
  }
  if (Buffer.byteLength(serialized, "utf8") > MAX_REPLY_UPDATED_INPUT_BYTES) {
    throw new Error("reply_permission updatedInput exceeds 64 KiB limit");
  }
  const stripForbidden = (val: unknown, depth: number): unknown => {
    if (depth > 12) return undefined;
    if (typeof val === "string") {
      if (val.includes("\x00")) {
        throw new Error("reply_permission updatedInput must not contain null bytes");
      }
      return val;
    }
    if (Array.isArray(val)) {
      return val.map((item) => stripForbidden(item, depth + 1));
    }
    if (isRecord(val)) {
      const clean: Record<string, unknown> = {};
      for (const [k, v] of Object.entries(val)) {
        if (FORBIDDEN_RECORD_KEYS.has(k)) continue;
        if (k.includes("\x00")) {
          throw new Error("reply_permission updatedInput key must not contain null bytes");
        }
        clean[k] = stripForbidden(v, depth + 1);
      }
      return clean;
    }
    return val;
  };
  return stripForbidden(raw, 0) as Record<string, unknown>;
}

function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

const MAX_ENTITY_ID_CHARS = 256;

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
    raw.clientId.trim().length === 0 ||
    CONTROL_CHARS_RE.test(raw.clientId) ||
    !isNonEmptyString(raw.clientIdentityPub, 128) ||
    !isNonEmptyString(raw.clientEphPub, 128) ||
    !isNonEmptyString(raw.clientNonce, 128)
  ) {
    throw new Error("Invalid client_hello fields");
  }
  if (
    raw.clientLabel !== undefined &&
    (!isNonEmptyString(raw.clientLabel, 128) ||
      raw.clientLabel.trim().length === 0 ||
      CONTROL_CHARS_RE.test(raw.clientLabel))
  ) {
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
          !isNonEmptyString(raw.engineId, MAX_ENTITY_ID_CHARS) ||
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
      let workspaceId: string | undefined;
      if (raw.workspaceId !== undefined) {
        if (
          typeof raw.workspaceId !== "string" ||
          raw.workspaceId.length > MAX_ENTITY_ID_CHARS ||
          raw.workspaceId.trim().length === 0 ||
          CONTROL_CHARS_RE.test(raw.workspaceId)
        ) {
          throw new Error(
            `create_thread workspaceId must be a non-empty string <= ${MAX_ENTITY_ID_CHARS} chars without control characters`,
          );
        }
        workspaceId = raw.workspaceId.trim();
      }
      return {
        type: "create_thread",
        reqId: raw.reqId,
        cwd: raw.cwd,
        ...(isNonEmptyString(raw.engineId, MAX_ENTITY_ID_CHARS) ? { engineId: raw.engineId } : {}),
        ...(modelId !== undefined ? { modelId } : {}),
        ...(title !== undefined ? { title } : {}),
        ...(workspaceId !== undefined ? { workspaceId } : {}),
      };
    }
    case "list_workspaces":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId)
      ) {
        throw new Error("list_workspaces requires a valid reqId");
      }
      return { type: "list_workspaces", reqId: raw.reqId };
    case "create_workspace": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId)
      ) {
        throw new Error("create_workspace requires a valid reqId");
      }
      if (raw.kind !== "directory" && raw.kind !== "worktree") {
        throw new Error('create_workspace kind must be "directory" or "worktree"');
      }
      let wsPath: string | undefined;
      if (raw.path !== undefined) {
        if (typeof raw.path !== "string" || raw.path.length > 2048 || CONTROL_CHARS_RE.test(raw.path)) {
          throw new Error("create_workspace path must be a string <= 2048 chars without control characters");
        }
        const trimmedPath = raw.path.trim();
        if (trimmedPath.length > 0) {
          wsPath = trimmedPath;
        }
      }
      let projectId: string | undefined;
      if (raw.projectId !== undefined) {
        if (
          typeof raw.projectId !== "string" ||
          raw.projectId.length > MAX_ENTITY_ID_CHARS ||
          CONTROL_CHARS_RE.test(raw.projectId)
        ) {
          throw new Error(
            `create_workspace projectId must be a string <= ${MAX_ENTITY_ID_CHARS} chars without control characters`,
          );
        }
        const trimmedProj = raw.projectId.trim();
        if (trimmedProj.length > 0) {
          projectId = trimmedProj;
        }
      }
      if (!wsPath && !projectId) {
        throw new Error("create_workspace requires either path or projectId");
      }
      let title: string | undefined;
      if (raw.title !== undefined) {
        if (typeof raw.title !== "string" || raw.title.length > 160 || CONTROL_CHARS_RE.test(raw.title)) {
          throw new Error("create_workspace title must be a string <= 160 chars without control characters");
        }
        const trimmedTitle = raw.title.trim();
        if (trimmedTitle.length > 0) {
          title = trimmedTitle;
        }
      }
      let mode: "branch-off" | "checkout" | undefined;
      if (raw.mode !== undefined) {
        if (raw.mode !== "branch-off" && raw.mode !== "checkout") {
          throw new Error('create_workspace mode must be "branch-off" or "checkout"');
        }
        mode = raw.mode;
      }
      const branchName = parseOptionalGitRef(raw.branchName, "create_workspace branchName");
      const baseBranch = parseOptionalGitRef(raw.baseBranch, "create_workspace baseBranch");
      if (raw.kind === "worktree" && mode === "checkout" && !branchName) {
        throw new Error("create_workspace worktree checkout mode requires branchName");
      }
      return {
        type: "create_workspace",
        reqId: raw.reqId,
        kind: raw.kind,
        ...(wsPath !== undefined ? { path: wsPath } : {}),
        ...(projectId !== undefined ? { projectId } : {}),
        ...(title !== undefined ? { title } : {}),
        ...(mode !== undefined ? { mode } : {}),
        ...(branchName !== undefined ? { branchName } : {}),
        ...(baseBranch !== undefined ? { baseBranch } : {}),
      };
    }
    case "rename_workspace": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId) ||
        !isNonEmptyString(raw.workspaceId, MAX_ENTITY_ID_CHARS) ||
        raw.workspaceId.trim().length === 0 ||
        CONTROL_CHARS_RE.test(raw.workspaceId) ||
        typeof raw.title !== "string" ||
        raw.title.trim().length === 0 ||
        raw.title.length > 160 ||
        CONTROL_CHARS_RE.test(raw.title)
      ) {
        throw new Error("rename_workspace requires reqId, workspaceId, and valid non-empty title (<= 160 chars)");
      }
      return {
        type: "rename_workspace",
        reqId: raw.reqId,
        workspaceId: raw.workspaceId.trim(),
        title: raw.title.trim(),
      };
    }
    case "archive_workspace": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId) ||
        !isNonEmptyString(raw.workspaceId, MAX_ENTITY_ID_CHARS) ||
        raw.workspaceId.trim().length === 0 ||
        CONTROL_CHARS_RE.test(raw.workspaceId)
      ) {
        throw new Error("archive_workspace requires valid reqId and workspaceId");
      }
      return {
        type: "archive_workspace",
        reqId: raw.reqId,
        workspaceId: raw.workspaceId.trim(),
      };
    }
    case "rename_thread": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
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
      if (!isNonEmptyString(raw.reqId, 128) || !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS)) {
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
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
        !isNonEmptyString(raw.engineId, MAX_ENTITY_ID_CHARS) ||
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
    case "subscribe_thread": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
        typeof raw.afterSeq !== "number" ||
        !Number.isSafeInteger(raw.afterSeq) ||
        raw.afterSeq < 0
      ) {
        throw new Error("subscribe_thread requires reqId, threadId, non-negative afterSeq");
      }
      let syncEpoch: string | undefined;
      if (raw.syncEpoch !== undefined) {
        if (
          typeof raw.syncEpoch !== "string" ||
          raw.syncEpoch.length > MAX_ENTITY_ID_CHARS ||
          raw.syncEpoch.trim().length === 0 ||
          CONTROL_CHARS_RE.test(raw.syncEpoch)
        ) {
          throw new Error(
            `subscribe_thread syncEpoch must be a non-empty string <= ${MAX_ENTITY_ID_CHARS} chars without control characters`,
          );
        }
        syncEpoch = raw.syncEpoch.trim();
      }
      return {
        type: "subscribe_thread",
        reqId: raw.reqId,
        threadId: raw.threadId,
        afterSeq: raw.afterSeq,
        ...(syncEpoch !== undefined ? { syncEpoch } : {}),
      };
    }
    case "get_thread_history": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
        !isNonEmptyString(raw.cursor, 2048) ||
        CONTROL_CHARS_RE.test(raw.cursor)
      ) {
        throw new Error("get_thread_history requires reqId, threadId, and a bounded opaque cursor");
      }
      let syncEpoch: string | undefined;
      if (raw.syncEpoch !== undefined) {
        if (
          typeof raw.syncEpoch !== "string" ||
          raw.syncEpoch.length > MAX_ENTITY_ID_CHARS ||
          raw.syncEpoch.trim().length === 0 ||
          CONTROL_CHARS_RE.test(raw.syncEpoch)
        ) {
          throw new Error(
            `get_thread_history syncEpoch must be a non-empty string <= ${MAX_ENTITY_ID_CHARS} chars without control characters`,
          );
        }
        syncEpoch = raw.syncEpoch.trim();
      }
      return {
        type: "get_thread_history",
        reqId: raw.reqId,
        threadId: raw.threadId,
        cursor: raw.cursor,
        ...(syncEpoch !== undefined ? { syncEpoch } : {}),
      };
    }
    case "unsubscribe_thread":
      if (!isNonEmptyString(raw.reqId, 128) || !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS)) {
        throw new Error("unsubscribe_thread requires reqId and threadId");
      }
      return { type: "unsubscribe_thread", reqId: raw.reqId, threadId: raw.threadId };
    case "send_prompt": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
        typeof raw.text !== "string" ||
        Buffer.byteLength(raw.text, "utf8") > 512 * 1024
      ) {
        throw new Error("send_prompt requires reqId, threadId, and string text within 512 KiB UTF-8");
      }
      const attachments = parseAttachments(raw.attachments);
      if (raw.text.trim().length === 0 && (!attachments || attachments.length === 0)) {
        throw new Error("send_prompt requires non-empty text or at least one attachment");
      }
      let delivery: SendPromptDelivery | undefined;
      if (raw.delivery !== undefined) {
        if (
          typeof raw.delivery !== "string" ||
          !(SEND_PROMPT_DELIVERIES as readonly string[]).includes(raw.delivery)
        ) {
          throw new Error(`send_prompt invalid delivery: ${String(raw.delivery)}`);
        }
        delivery = raw.delivery as SendPromptDelivery;
      }
      return {
        type: "send_prompt",
        reqId: raw.reqId,
        threadId: raw.threadId,
        text: raw.text,
        ...(attachments && attachments.length > 0 ? { attachments } : {}),
        ...(isNonEmptyString(raw.clientMessageId, 128) ? { clientMessageId: raw.clientMessageId } : {}),
        ...(delivery !== undefined ? { delivery } : {}),
      };
    }
    case "queue_action": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId) ||
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
        raw.threadId.trim().length === 0 ||
        raw.threadId.trim() !== raw.threadId ||
        CONTROL_CHARS_RE.test(raw.threadId)
      ) {
        throw new Error("queue_action requires valid reqId and threadId");
      }
      if (
        typeof raw.action !== "string" ||
        !(QUEUE_ACTION_TYPES as readonly string[]).includes(raw.action)
      ) {
        throw new Error(`queue_action invalid action: ${String(raw.action)}`);
      }
      const action = raw.action as QueueActionType;
      const isValidQueueMsgId = (val: unknown): val is string =>
        typeof val === "string" &&
        val.length > 0 &&
        val.length <= MAX_QUEUE_MESSAGE_ID_CHARS &&
        val.trim() === val &&
        !CONTROL_CHARS_RE.test(val);

      if (action === "resume") {
        if (
          raw.messageId !== undefined ||
          raw.text !== undefined ||
          raw.beforeMessageId !== undefined ||
          raw.afterMessageId !== undefined
        ) {
          throw new Error("queue_action resume must not include messageId, text, beforeMessageId, or afterMessageId");
        }
        return {
          type: "queue_action",
          reqId: raw.reqId,
          threadId: raw.threadId,
          action,
        };
      }

      if (!isValidQueueMsgId(raw.messageId)) {
        throw new Error(
          `queue_action ${action} requires a non-empty messageId <= ${MAX_QUEUE_MESSAGE_ID_CHARS} chars without control characters`,
        );
      }

      if (action === "edit") {
        if (
          typeof raw.text !== "string" ||
          raw.text.trim().length === 0 ||
          /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(raw.text) ||
          Buffer.byteLength(raw.text, "utf8") > MAX_QUEUE_EDIT_TEXT_BYTES
        ) {
          throw new Error("queue_action edit requires non-empty text within 256 KiB UTF-8 without control characters");
        }
        if (raw.beforeMessageId !== undefined || raw.afterMessageId !== undefined) {
          throw new Error("queue_action edit must not include beforeMessageId or afterMessageId");
        }
        return {
          type: "queue_action",
          reqId: raw.reqId,
          threadId: raw.threadId,
          action,
          messageId: raw.messageId,
          text: raw.text,
        };
      }

      if (raw.text !== undefined) {
        throw new Error(`queue_action ${action} must not include text`);
      }

      if (action === "move") {
        const hasBefore = raw.beforeMessageId !== undefined;
        const hasAfter = raw.afterMessageId !== undefined;
        if (hasBefore === hasAfter) {
          throw new Error("queue_action move requires strictly one of beforeMessageId or afterMessageId");
        }
        if (hasBefore) {
          if (raw.beforeMessageId !== null && !isValidQueueMsgId(raw.beforeMessageId)) {
            throw new Error(
              `queue_action move beforeMessageId must be null or a valid messageId <= ${MAX_QUEUE_MESSAGE_ID_CHARS} chars`,
            );
          }
          return {
            type: "queue_action",
            reqId: raw.reqId,
            threadId: raw.threadId,
            action,
            messageId: raw.messageId,
            beforeMessageId: raw.beforeMessageId,
          };
        }
        if (!isValidQueueMsgId(raw.afterMessageId)) {
          throw new Error(
            `queue_action move afterMessageId must be a valid messageId <= ${MAX_QUEUE_MESSAGE_ID_CHARS} chars`,
          );
        }
        return {
          type: "queue_action",
          reqId: raw.reqId,
          threadId: raw.threadId,
          action,
          messageId: raw.messageId,
          afterMessageId: raw.afterMessageId,
        };
      }

      if (raw.beforeMessageId !== undefined || raw.afterMessageId !== undefined) {
        throw new Error(`queue_action ${action} must not include beforeMessageId or afterMessageId`);
      }
      return {
        type: "queue_action",
        reqId: raw.reqId,
        threadId: raw.threadId,
        action,
        messageId: raw.messageId,
      };
    }
    case "skip_async_question": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId) ||
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
        raw.threadId.trim().length === 0 ||
        raw.threadId.trim() !== raw.threadId ||
        CONTROL_CHARS_RE.test(raw.threadId)
      ) {
        throw new Error("skip_async_question requires valid reqId and threadId");
      }
      if (
        typeof raw.itemId !== "string" ||
        raw.itemId.length === 0 ||
        raw.itemId.length > MAX_ASYNC_QUESTION_ITEM_ID_CHARS ||
        raw.itemId.trim() !== raw.itemId ||
        CONTROL_CHARS_RE.test(raw.itemId)
      ) {
        throw new Error(
          `skip_async_question requires a non-empty itemId <= ${MAX_ASYNC_QUESTION_ITEM_ID_CHARS} chars without control characters`,
        );
      }
      return {
        type: "skip_async_question",
        reqId: raw.reqId,
        threadId: raw.threadId,
        itemId: raw.itemId,
      };
    }
    case "cancel_turn":
      if (!isNonEmptyString(raw.reqId, 128) || !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS)) {
        throw new Error("cancel_turn requires reqId and threadId");
      }
      return { type: "cancel_turn", reqId: raw.reqId, threadId: raw.threadId };
    case "reply_permission": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
        !isNonEmptyString(raw.requestId, 128) ||
        (raw.outcome !== "selected" && raw.outcome !== "cancelled")
      ) {
        throw new Error("Invalid reply_permission payload");
      }
      const optionId = isNonEmptyString(raw.optionId, 128) ? raw.optionId : undefined;
      if (raw.optionId !== undefined && optionId === undefined) {
        throw new Error("reply_permission optionId must be a non-empty string <= 128 chars");
      }
      const answers = parseReplyAnswers(raw.answers);
      const updatedInput = sanitizeUpdatedInput(raw.updatedInput);
      let message: string | undefined;
      if (raw.message !== undefined) {
        if (typeof raw.message !== "string" || raw.message.length > MAX_REPLY_MESSAGE_CHARS || raw.message.includes("\x00")) {
          throw new Error("reply_permission message must be a string <= 4096 chars");
        }
        const trimmedMsg = raw.message.trim();
        if (trimmedMsg.length > 0) message = trimmedMsg;
      }
      const hasAnswers =
        answers !== undefined &&
        Object.values(answers).some((v) =>
          typeof v === "string"
            ? v.trim().length > 0
            : Array.isArray(v) && v.some((item) => item.trim().length > 0),
        );
      const hasUpdatedInput = updatedInput !== undefined && Object.keys(updatedInput).length > 0;
      if (raw.outcome === "selected" && !optionId && !hasAnswers && !hasUpdatedInput) {
        throw new Error("reply_permission outcome=selected requires optionId, answers, or updatedInput");
      }
      return {
        type: "reply_permission",
        reqId: raw.reqId,
        threadId: raw.threadId,
        requestId: raw.requestId,
        outcome: raw.outcome,
        ...(optionId ? { optionId } : {}),
        ...(answers ? { answers } : {}),
        ...(updatedInput ? { updatedInput } : {}),
        ...(message ? { message } : {}),
      };
    }
    case "set_mode":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
        !isNonEmptyString(raw.modeId, 128)
      ) {
        throw new Error("set_mode requires reqId, threadId, modeId");
      }
      return { type: "set_mode", reqId: raw.reqId, threadId: raw.threadId, modeId: raw.modeId };
    case "set_config_option":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        !isNonEmptyString(raw.threadId, MAX_ENTITY_ID_CHARS) ||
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
    case "get_capabilities":
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId)
      ) {
        throw new Error("get_capabilities requires a valid reqId");
      }
      return {
        type: "get_capabilities",
        reqId: raw.reqId,
      };
    case "get_workspace_changes": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId)
      ) {
        throw new Error("get_workspace_changes requires a valid reqId");
      }
      const workspaceId = parseOptionalEntityId(raw.workspaceId, "get_workspace_changes workspaceId");
      const threadId = parseOptionalEntityId(raw.threadId, "get_workspace_changes threadId");
      if (!workspaceId && !threadId) {
        throw new Error("get_workspace_changes requires workspaceId or threadId");
      }
      if (raw.includeBranchCompare !== undefined && typeof raw.includeBranchCompare !== "boolean") {
        throw new Error("get_workspace_changes includeBranchCompare must be a boolean");
      }
      const baseRef = parseOptionalGitRef(raw.baseRef, "get_workspace_changes baseRef");
      return {
        type: "get_workspace_changes",
        reqId: raw.reqId,
        ...(workspaceId !== undefined ? { workspaceId } : {}),
        ...(threadId !== undefined ? { threadId } : {}),
        ...(raw.includeBranchCompare !== undefined ? { includeBranchCompare: raw.includeBranchCompare } : {}),
        ...(baseRef !== undefined ? { baseRef } : {}),
      };
    }
    case "get_workspace_file_diff": {
      if (
        !isNonEmptyString(raw.reqId, 128) ||
        raw.reqId.trim() !== raw.reqId ||
        CONTROL_CHARS_RE.test(raw.reqId)
      ) {
        throw new Error("get_workspace_file_diff requires a valid reqId");
      }
      const workspaceId = parseOptionalEntityId(raw.workspaceId, "get_workspace_file_diff workspaceId");
      const threadId = parseOptionalEntityId(raw.threadId, "get_workspace_file_diff threadId");
      if (!workspaceId && !threadId) {
        throw new Error("get_workspace_file_diff requires workspaceId or threadId");
      }
      const filePath = parseWorkspaceRelativeFilePath(raw.path, "get_workspace_file_diff path");
      const oldPath =
        raw.oldPath !== undefined
          ? parseWorkspaceRelativeFilePath(raw.oldPath, "get_workspace_file_diff oldPath")
          : undefined;
      let area: WorkspaceChangeArea | undefined;
      if (raw.area !== undefined) {
        if (typeof raw.area !== "string" || !(WORKSPACE_CHANGE_AREAS as readonly string[]).includes(raw.area)) {
          throw new Error(`get_workspace_file_diff invalid area: ${String(raw.area)}`);
        }
        area = raw.area as WorkspaceChangeArea;
      }
      if (raw.staged !== undefined && typeof raw.staged !== "boolean") {
        throw new Error("get_workspace_file_diff staged must be a boolean");
      }
      const baseRef = parseOptionalGitRef(raw.baseRef, "get_workspace_file_diff baseRef");
      return {
        type: "get_workspace_file_diff",
        reqId: raw.reqId,
        ...(workspaceId !== undefined ? { workspaceId } : {}),
        ...(threadId !== undefined ? { threadId } : {}),
        path: filePath,
        ...(area !== undefined ? { area } : {}),
        ...(raw.staged !== undefined ? { staged: raw.staged } : {}),
        ...(oldPath !== undefined ? { oldPath } : {}),
        ...(baseRef !== undefined ? { baseRef } : {}),
      };
    }
    default: {
      const workItemMsg = parseWorkItemClientMessage(raw);
      if (workItemMsg !== null) return workItemMsg;
      throw new Error(`Unknown client message type: ${raw.type}`);
    }
  }
}

function isCapabilitySupportLevel(v: unknown): v is CapabilitySupportLevel {
  return typeof v === "string" && (CAPABILITY_SUPPORT_LEVELS as readonly string[]).includes(v);
}

function isBackendContinuityMode(v: unknown): v is BackendContinuityMode {
  return typeof v === "string" && (BACKEND_CONTINUITY_MODES as readonly string[]).includes(v);
}

function isThreadDeleteSemantics(v: unknown): v is ThreadDeleteSemantics {
  return typeof v === "string" && (THREAD_DELETE_SEMANTICS as readonly string[]).includes(v);
}

function isConnectorHealthStatus(v: unknown): v is ConnectorHealthStatus {
  return typeof v === "string" && (CONNECTOR_HEALTH_STATUSES as readonly string[]).includes(v);
}

function isVerificationTier(v: unknown): v is VerificationTier {
  return typeof v === "string" && (VERIFICATION_TIERS as readonly string[]).includes(v);
}

const KNOWN_EXTENSION_KEY_SET = new Set<string>(BACKEND_EXTENSION_KEYS);

export function parseCapabilityExtensions(raw: unknown): BackendCapabilityExtensions | undefined {
  if (raw === undefined) return undefined;
  if (!isRecord(raw)) {
    throw new Error("Capability extensions must be an object");
  }
  const entries = Object.entries(raw);
  if (entries.length > MAX_CAPABILITY_EXTENSION_KEYS) {
    throw new Error(`Capability extensions allows at most ${MAX_CAPABILITY_EXTENSION_KEYS} keys`);
  }
  const out: BackendCapabilityExtensions = {};
  let hasKnown = false;
  for (const [key, val] of entries) {
    if (FORBIDDEN_RECORD_KEYS.has(key)) continue;
    if (typeof val !== "boolean") {
      throw new Error(`Capability extension "${key}" must be a boolean`);
    }
    if (KNOWN_EXTENSION_KEY_SET.has(key)) {
      out[key as keyof BackendCapabilityExtensions] = val;
      hasKnown = true;
    }
  }
  return hasKnown ? out : undefined;
}

function parseCapabilitiesMap(rawMap: unknown): BackendCapabilitiesMap {
  if (!isRecord(rawMap)) {
    throw new Error("BackendCapabilitiesSnapshot requires a capabilities object");
  }
  const capabilities = {} as BackendCapabilitiesMap;
  for (const key of BACKEND_CAPABILITY_KEYS) {
    const item = rawMap[key];
    if (!isRecord(item) || !isCapabilitySupportLevel(item.level)) {
      throw new Error(`Invalid capability status for "${key}"`);
    }
    let reason: string | undefined;
    if (item.reason !== undefined) {
      if (typeof item.reason !== "string" || item.reason.length > 512 || CONTROL_CHARS_RE.test(item.reason)) {
        throw new Error(`Invalid capability reason for "${key}"`);
      }
      const trimmed = item.reason.trim();
      if (trimmed.length > 0) {
        reason = trimmed;
      }
    }
    const parsedItem: CapabilityItemStatus = {
      level: item.level,
      ...(reason !== undefined ? { reason } : {}),
    };
    capabilities[key] = parsedItem;
  }
  return capabilities;
}

function parseConnectorSummary(raw: unknown): ConnectorCapabilitySummary {
  if (!isRecord(raw)) {
    throw new Error("ConnectorCapabilitySummary must be an object");
  }
  if (
    !isNonEmptyString(raw.connectorId, 64) ||
    raw.connectorId.trim().length === 0 ||
    CONTROL_CHARS_RE.test(raw.connectorId)
  ) {
    throw new Error("ConnectorCapabilitySummary requires a valid connectorId");
  }
  if (
    !isNonEmptyString(raw.displayName, 128) ||
    raw.displayName.trim().length === 0 ||
    CONTROL_CHARS_RE.test(raw.displayName)
  ) {
    throw new Error("ConnectorCapabilitySummary requires a valid displayName");
  }
  if (!isConnectorHealthStatus(raw.status)) {
    throw new Error(`Invalid connector status: ${String(raw.status)}`);
  }
  let error: string | undefined;
  if (raw.error !== undefined) {
    if (typeof raw.error !== "string" || raw.error.length > 512 || CONTROL_CHARS_RE.test(raw.error)) {
      throw new Error("Invalid connector error field");
    }
    const trimmed = raw.error.trim();
    if (trimmed.length > 0) {
      error = trimmed;
    }
  }
  if (!isBackendContinuityMode(raw.continuityMode)) {
    throw new Error(`Invalid connector continuityMode: ${String(raw.continuityMode)}`);
  }
  if (
    !isNonEmptyString(raw.protocolSummary, 256) ||
    raw.protocolSummary.trim().length === 0 ||
    CONTROL_CHARS_RE.test(raw.protocolSummary)
  ) {
    throw new Error("ConnectorCapabilitySummary requires a valid protocolSummary");
  }
  if (!isThreadDeleteSemantics(raw.deleteSemantics)) {
    throw new Error(`Invalid connector deleteSemantics: ${String(raw.deleteSemantics)}`);
  }
  let verificationTier: VerificationTier | undefined;
  if (raw.verificationTier !== undefined) {
    if (!isVerificationTier(raw.verificationTier)) {
      throw new Error(`Invalid connector verificationTier: ${String(raw.verificationTier)}`);
    }
    verificationTier = raw.verificationTier;
  }
  const capabilities = parseCapabilitiesMap(raw.capabilities);
  const extensions = parseCapabilityExtensions(raw.extensions);
  return {
    connectorId: raw.connectorId.trim(),
    displayName: raw.displayName.trim(),
    status: raw.status,
    ...(error !== undefined ? { error } : {}),
    continuityMode: raw.continuityMode,
    protocolSummary: raw.protocolSummary.trim(),
    deleteSemantics: raw.deleteSemantics,
    ...(verificationTier !== undefined ? { verificationTier } : {}),
    capabilities,
    ...(extensions !== undefined ? { extensions } : {}),
  };
}

export function parseBackendCapabilitiesSnapshot(raw: unknown): BackendCapabilitiesSnapshot {
  if (!isRecord(raw)) {
    throw new Error("BackendCapabilitiesSnapshot must be an object");
  }
  if (raw.schemaVersion !== 1) {
    throw new Error(`Unsupported BackendCapabilitiesSnapshot schemaVersion: ${String(raw.schemaVersion)}`);
  }
  if (
    !isNonEmptyString(raw.backendId, 64) ||
    raw.backendId.trim().length === 0 ||
    CONTROL_CHARS_RE.test(raw.backendId)
  ) {
    throw new Error("BackendCapabilitiesSnapshot requires a valid backendId");
  }
  if (
    !isNonEmptyString(raw.displayName, 128) ||
    raw.displayName.trim().length === 0 ||
    CONTROL_CHARS_RE.test(raw.displayName)
  ) {
    throw new Error("BackendCapabilitiesSnapshot requires a valid displayName");
  }
  if (!isBackendContinuityMode(raw.continuityMode)) {
    throw new Error(`Invalid continuityMode: ${String(raw.continuityMode)}`);
  }
  if (
    !isNonEmptyString(raw.protocolSummary, 256) ||
    raw.protocolSummary.trim().length === 0 ||
    CONTROL_CHARS_RE.test(raw.protocolSummary)
  ) {
    throw new Error("BackendCapabilitiesSnapshot requires a valid protocolSummary");
  }
  if (!isThreadDeleteSemantics(raw.deleteSemantics)) {
    throw new Error(`Invalid deleteSemantics: ${String(raw.deleteSemantics)}`);
  }
  let verificationTier: VerificationTier | undefined;
  if (raw.verificationTier !== undefined) {
    if (!isVerificationTier(raw.verificationTier)) {
      throw new Error(`Invalid verificationTier: ${String(raw.verificationTier)}`);
    }
    verificationTier = raw.verificationTier;
  }

  const capabilities = parseCapabilitiesMap(raw.capabilities);
  const extensions = parseCapabilityExtensions(raw.extensions);
  let connectors: ConnectorCapabilitySummary[] | undefined;
  if (raw.connectors !== undefined) {
    if (!Array.isArray(raw.connectors) || raw.connectors.length > 32) {
      throw new Error("BackendCapabilitiesSnapshot connectors must be an array of <= 32 items");
    }
    connectors = raw.connectors.map(parseConnectorSummary);
  }

  return {
    schemaVersion: 1,
    backendId: raw.backendId.trim(),
    displayName: raw.displayName.trim(),
    continuityMode: raw.continuityMode,
    protocolSummary: raw.protocolSummary.trim(),
    deleteSemantics: raw.deleteSemantics,
    ...(verificationTier !== undefined ? { verificationTier } : {}),
    capabilities,
    ...(extensions !== undefined ? { extensions } : {}),
    ...(connectors !== undefined ? { connectors } : {}),
  };
}
