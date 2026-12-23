import { PromptImageAttachment } from "@kiteon/protocol";
import { OrcaTransport, OrcaTransportError } from "./orca-transport.js";

// 384 KiB raw -> 512 KiB Base64 (safely under Orca's 1 MiB outbound frame limit).
export const ORCA_UPLOAD_CHUNK_RAW_BYTES = 384 * 1024;
export const ORCA_CLIPBOARD_SINGLE_FRAME_MAX_B64 = 256 * 1024;

export interface OrcaImageRefBlock {
  type: "image-ref";
  path: string;
  alt?: string;
}

function guessExtension(mimeType: string): string {
  const lower = mimeType.toLowerCase();
  if (lower.includes("png")) return "png";
  if (lower.includes("jpeg") || lower.includes("jpg")) return "jpg";
  if (lower.includes("webp")) return "webp";
  if (lower.includes("gif")) return "gif";
  return "bin";
}

function decodeBase64Payload(attachment: PromptImageAttachment): {
  bytes: Buffer;
  base64: string;
  fileName: string;
} {
  const base64 = attachment.data.replace(/\s+/g, "");
  const bytes = Buffer.from(base64, "base64");
  const ext = guessExtension(attachment.mimeType);
  const fileName = `image.${ext}`;
  return { bytes, base64, fileName };
}

async function uploadViaAgentSessionAttachment(
  transport: OrcaTransport,
  sessionId: string,
  fileName: string,
  bytes: Buffer,
  mimeType: string,
): Promise<OrcaImageRefBlock> {
  const started = await transport.call<{ uploadId: string }>(
    "agentSessionAttachment.uploadStart",
    { sessionId, name: fileName, byteLength: bytes.byteLength },
    { timeoutMs: 8_000 },
  );
  const uploadId = started?.uploadId;
  if (!uploadId) {
    throw new Error("agentSessionAttachment.uploadStart did not return uploadId");
  }
  let committed = false;
  try {
    let offset = 0;
    while (offset < bytes.byteLength) {
      const slice = bytes.subarray(offset, offset + ORCA_UPLOAD_CHUNK_RAW_BYTES);
      await transport.call(
        "agentSessionAttachment.uploadAppend",
        { uploadId, offset, contentBase64: slice.toString("base64") },
        { timeoutMs: 10_000 },
      );
      offset += slice.byteLength;
    }
    const result = await transport.call<{ path: string; name?: string; byteLength?: number }>(
      "agentSessionAttachment.uploadCommit",
      { uploadId },
      { timeoutMs: 10_000 },
    );
    if (!result?.path) {
      throw new Error("agentSessionAttachment.uploadCommit did not return path");
    }
    committed = true;
    const alt = result.name ?? fileName;
    return {
      type: "image-ref",
      path: result.path,
      ...(alt ? { alt } : {}),
    };
  } finally {
    if (!committed) {
      await transport
        .call("agentSessionAttachment.uploadAbort", { uploadId }, { timeoutMs: 4_000 })
        .catch(() => undefined);
    }
  }
}

async function uploadViaClipboardChunked(
  transport: OrcaTransport,
  fileName: string,
  base64: string,
  mimeType: string,
): Promise<OrcaImageRefBlock> {
  const chunkChars = 512 * 1024;
  let uploadId: string | undefined;
  let committed = false;
  try {
    const started = await transport.call<{ uploadId: string }>(
      "clipboard.startImageUpload",
      { expectedBase64Length: base64.length, fileName },
      { timeoutMs: 8_000 },
    );
    uploadId = started?.uploadId;
    if (!uploadId) {
      throw new Error("clipboard.startImageUpload did not return uploadId");
    }
    let offset = 0;
    while (offset < base64.length) {
      const chunk = base64.slice(offset, offset + chunkChars);
      await transport.call(
        "clipboard.appendImageUploadChunk",
        { uploadId, offset, contentBase64: chunk },
        { timeoutMs: 10_000 },
      );
      offset += chunk.length;
    }
    const remotePath = await transport.call<string>(
      "clipboard.commitImageUpload",
      { uploadId },
      { timeoutMs: 10_000 },
    );
    if (typeof remotePath !== "string" || !remotePath) {
      throw new Error("clipboard.commitImageUpload did not return path string");
    }
    committed = true;
    return { type: "image-ref", path: remotePath, ...(fileName ? { alt: fileName } : {}) };
  } catch (err) {
    if (
      err instanceof OrcaTransportError &&
      err.code === "method_not_found" &&
      base64.length <= ORCA_CLIPBOARD_SINGLE_FRAME_MAX_B64
    ) {
      const remotePath = await transport.call<string>(
        "clipboard.saveImageAsTempFile",
        { contentBase64: base64, mimeType, fileName },
        { timeoutMs: 10_000 },
      );
      if (typeof remotePath === "string" && remotePath) {
        // Leave `committed = false` so `finally` still aborts any orphaned `uploadId` from `startImageUpload`.
        return { type: "image-ref", path: remotePath, ...(fileName ? { alt: fileName } : {}) };
      }
    }
    throw err;
  } finally {
    if (uploadId && !committed) {
      await transport
        .call("clipboard.abortImageUpload", { uploadId }, { timeoutMs: 4_000 })
        .catch(() => undefined);
    }
  }
}

/**
 * Uploads prompt images to the Orca host using the H2-verified preference:
 * 1. `agentSessionAttachment.upload*` when host advertises `agent-session.attachments.v1`
 *    and `agent-session.attachments.phone.v1`.
 * 2. Fallback to `clipboard.*ImageUpload` (or single-frame `saveImageAsTempFile`).
 */
export async function uploadPromptImagesToOrca(
  transport: OrcaTransport,
  sessionId: string,
  attachments: readonly PromptImageAttachment[],
  hostCapabilities: readonly string[],
): Promise<OrcaImageRefBlock[]> {
  if (attachments.length === 0) return [];
  const capSet = new Set(hostCapabilities);
  const useSessionAttachments =
    capSet.has("agent-session.attachments.v1") && capSet.has("agent-session.attachments.phone.v1");

  const blocks: OrcaImageRefBlock[] = [];
  for (const att of attachments) {
    const { bytes, base64, fileName } = decodeBase64Payload(att);
    if (useSessionAttachments) {
      blocks.push(
        await uploadViaAgentSessionAttachment(transport, sessionId, fileName, bytes, att.mimeType),
      );
    } else {
      blocks.push(await uploadViaClipboardChunked(transport, fileName, base64, att.mimeType));
    }
  }
  return blocks;
}
