import { OrcaTransportError } from "./orca-rpc-helpers.js";
import { isPlainObject } from "./orca-types.js";

export const ORCA_MAX_STAGED_REPLY_BYTES = 64 * 1024 * 1024;
export const ORCA_MAX_STAGED_REPLY_CHUNKS = 4_096;

export interface OrcaStagedReplyDescriptor {
  replyId: string;
  length: number;
}

export function parseStagedReplyDescriptor(data: unknown): OrcaStagedReplyDescriptor | null {
  if (!isPlainObject(data)) return null;
  const replyId = typeof data.replyId === "string" && data.replyId.length > 0 ? data.replyId : null;
  const length = typeof data.length === "number" ? data.length : Number.NaN;
  if (
    !replyId ||
    !Number.isSafeInteger(length) ||
    length <= 0 ||
    length > ORCA_MAX_STAGED_REPLY_BYTES
  ) {
    return null;
  }
  return { replyId, length };
}

export interface ReadStagedOrcaReplyOptions {
  expectedRequestId?: string;
  totalTimeoutMs?: number;
}

export async function readStagedOrcaReply<T>(
  errorData: unknown,
  readChunk: (replyId: string, offset: number, remainingTimeoutMs?: number) => Promise<unknown>,
  options: ReadStagedOrcaReplyOptions = {},
): Promise<T> {
  const desc = parseStagedReplyDescriptor(errorData);
  if (!desc) {
    throw new OrcaTransportError(
      "reply_staged_invalid",
      "Orca reply_staged error carried invalid replyId or length metadata",
      false,
      true,
    );
  }

  const deadline =
    options.totalTimeoutMs !== undefined && Number.isFinite(options.totalTimeoutMs)
      ? Date.now() + Math.max(1, options.totalTimeoutMs)
      : undefined;
  let offset = 0;
  let joined = "";
  let chunks = 0;

  while (offset < desc.length) {
    chunks += 1;
    if (chunks > ORCA_MAX_STAGED_REPLY_CHUNKS) {
      throw new OrcaTransportError(
        "reply_staged_too_many_chunks",
        `Orca staged reply '${desc.replyId}' exceeded max chunk count (${ORCA_MAX_STAGED_REPLY_CHUNKS})`,
        false,
        true,
      );
    }
    const remainingTimeoutMs = deadline !== undefined ? deadline - Date.now() : undefined;
    if (remainingTimeoutMs !== undefined && remainingTimeoutMs <= 0) {
      throw new OrcaTransportError(
        "RPC_TIMEOUT",
        `Orca staged reply '${desc.replyId}' exceeded total timeout budget (${options.totalTimeoutMs}ms)`,
        true,
      );
    }
    const rawPart = await readChunk(desc.replyId, offset, remainingTimeoutMs);
    const partText = isPlainObject(rawPart) && typeof rawPart.text === "string" ? rawPart.text : null;
    if (partText === null || partText.length === 0) {
      throw new OrcaTransportError(
        "reply_staged_incomplete",
        `Orca staged reply '${desc.replyId}' ended prematurely at offset ${offset}/${desc.length}`,
        false,
        true,
      );
    }
    joined += partText;
    offset += partText.length;
    if (joined.length > desc.length || joined.length > ORCA_MAX_STAGED_REPLY_BYTES) {
      throw new OrcaTransportError(
        "reply_staged_length_mismatch",
        `Orca staged reply '${desc.replyId}' exceeded declared length ${desc.length}`,
        false,
        true,
      );
    }
  }

  if (joined.length !== desc.length) {
    throw new OrcaTransportError(
      "reply_staged_length_mismatch",
      `Orca staged reply '${desc.replyId}' length mismatch (${joined.length} !== ${desc.length})`,
      false,
      true,
    );
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(joined);
  } catch (err) {
    throw new OrcaTransportError(
      "reply_staged_parse_error",
      `Failed to parse Orca staged reply JSON (${err instanceof Error ? err.message : String(err)})`,
      false,
      true,
    );
  }
  if (!isPlainObject(parsed)) {
    throw new OrcaTransportError(
      "reply_staged_invalid",
      "Orca staged reply did not decode to an RpcResponse object envelope",
      false,
      true,
    );
  }
  if (options.expectedRequestId !== undefined && parsed.id !== options.expectedRequestId) {
    throw new OrcaTransportError(
      "reply_staged_invalid",
      `Orca staged reply id mismatch (expected '${options.expectedRequestId}', got '${String(parsed.id)}')`,
      false,
      true,
    );
  }
  if (parsed.ok === false || isPlainObject(parsed.error)) {
    const errObj = isPlainObject(parsed.error) ? parsed.error : {};
    throw new OrcaTransportError(
      typeof errObj.code === "string" ? errObj.code : "rpc_error",
      typeof errObj.message === "string" ? errObj.message : "Orca staged RPC error",
      false,
      true,
      errObj.data,
    );
  }
  if (parsed.ok === true) {
    return parsed.result as T;
  }
  throw new OrcaTransportError(
    "reply_staged_invalid",
    "Orca staged reply envelope missing boolean ok field",
    false,
    true,
  );
}
