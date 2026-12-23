import type { ClientMessage } from "./types.js";
import {
  MAX_WORK_ITEM_ATTACHMENT_READ_BYTES,
  MAX_WORK_ITEM_ATTACHMENT_REF_CHARS,
  MAX_WORK_ITEM_CLIENT_REQ_ID_CHARS,
  MAX_WORK_ITEM_CURSOR_CHARS,
  MAX_WORK_ITEM_ID_CHARS,
  MAX_WORK_ITEM_PROMPT_ID_CHARS,
  MAX_WORK_ITEM_SKIPPED_INDICES,
  MAX_WORK_ITEM_TEXT_CHARS,
  WORK_ITEM_ATTACHMENT_KINDS,
  type WorkItemAttachmentKind,
} from "./work-item-types.js";

const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;

function requireReqId(raw: unknown, msgType: string): string {
  if (
    typeof raw !== "string" ||
    raw.length === 0 ||
    raw.length > 128 ||
    raw.trim() !== raw ||
    CONTROL_CHARS_RE.test(raw)
  ) {
    throw new Error(`${msgType} requires a valid reqId`);
  }
  return raw;
}

function parseOptionalBoundedId(
  raw: unknown,
  fieldName: string,
  maxLen: number,
): string | undefined {
  if (raw === undefined) return undefined;
  if (typeof raw !== "string" || raw.length > maxLen || CONTROL_CHARS_RE.test(raw)) {
    throw new Error(`${fieldName} must be a valid string <= ${maxLen} chars`);
  }
  const trimmed = raw.trim();
  if (trimmed.length === 0) {
    throw new Error(`${fieldName} must be a non-empty string <= ${maxLen} chars`);
  }
  return trimmed;
}

function requireBoundedId(raw: unknown, fieldName: string, maxLen: number): string {
  const val = parseOptionalBoundedId(raw, fieldName, maxLen);
  if (val === undefined) {
    throw new Error(`${fieldName} is required`);
  }
  return val;
}

export function parseWorkItemClientMessage(
  raw: Record<string, unknown>,
): ClientMessage | null {
  switch (raw.type) {
    case "list_work_items": {
      const reqId = requireReqId(raw.reqId, "list_work_items");
      const workspaceId = parseOptionalBoundedId(raw.workspaceId, "list_work_items workspaceId", MAX_WORK_ITEM_ID_CHARS);
      const threadId = parseOptionalBoundedId(raw.threadId, "list_work_items threadId", MAX_WORK_ITEM_ID_CHARS);
      const ownerId = parseOptionalBoundedId(raw.ownerId, "list_work_items ownerId", MAX_WORK_ITEM_ID_CHARS);
      if (raw.needsAttentionOnly !== undefined && typeof raw.needsAttentionOnly !== "boolean") {
        throw new Error("list_work_items needsAttentionOnly must be a boolean");
      }
      if (raw.closedOnly !== undefined && typeof raw.closedOnly !== "boolean") {
        throw new Error("list_work_items closedOnly must be a boolean");
      }
      const closedCursor = parseOptionalBoundedId(raw.closedCursor, "list_work_items closedCursor", MAX_WORK_ITEM_CURSOR_CHARS);
      return {
        type: "list_work_items",
        reqId,
        ...(workspaceId !== undefined ? { workspaceId } : {}),
        ...(threadId !== undefined ? { threadId } : {}),
        ...(ownerId !== undefined ? { ownerId } : {}),
        ...(raw.needsAttentionOnly !== undefined ? { needsAttentionOnly: raw.needsAttentionOnly } : {}),
        ...(closedCursor !== undefined ? { closedCursor } : {}),
        ...(raw.closedOnly !== undefined ? { closedOnly: raw.closedOnly } : {}),
      };
    }
    case "get_work_item": {
      const reqId = requireReqId(raw.reqId, "get_work_item");
      const itemRef = requireBoundedId(raw.itemRef, "get_work_item itemRef", MAX_WORK_ITEM_ID_CHARS);
      const workspaceId = parseOptionalBoundedId(raw.workspaceId, "get_work_item workspaceId", MAX_WORK_ITEM_ID_CHARS);
      const threadId = parseOptionalBoundedId(raw.threadId, "get_work_item threadId", MAX_WORK_ITEM_ID_CHARS);
      const ownerId = parseOptionalBoundedId(raw.ownerId, "get_work_item ownerId", MAX_WORK_ITEM_ID_CHARS);
      const beforeCursor = parseOptionalBoundedId(raw.beforeCursor, "get_work_item beforeCursor", MAX_WORK_ITEM_CURSOR_CHARS);
      return {
        type: "get_work_item",
        reqId,
        itemRef,
        ...(workspaceId !== undefined ? { workspaceId } : {}),
        ...(threadId !== undefined ? { threadId } : {}),
        ...(ownerId !== undefined ? { ownerId } : {}),
        ...(beforeCursor !== undefined ? { beforeCursor } : {}),
      };
    }
    case "reply_work_item": {
      const reqId = requireReqId(raw.reqId, "reply_work_item");
      const itemId = requireBoundedId(raw.itemId, "reply_work_item itemId", MAX_WORK_ITEM_ID_CHARS);
      const workspaceId = parseOptionalBoundedId(raw.workspaceId, "reply_work_item workspaceId", MAX_WORK_ITEM_ID_CHARS);
      const threadId = parseOptionalBoundedId(raw.threadId, "reply_work_item threadId", MAX_WORK_ITEM_ID_CHARS);
      if (
        typeof raw.text !== "string" ||
        raw.text.length === 0 ||
        raw.text.length > MAX_WORK_ITEM_TEXT_CHARS ||
        raw.text.includes("\x00") ||
        raw.text.trim().length === 0
      ) {
        throw new Error(`reply_work_item text must be a non-empty string <= ${MAX_WORK_ITEM_TEXT_CHARS} chars`);
      }
      const promptId = parseOptionalBoundedId(raw.promptId, "reply_work_item promptId", MAX_WORK_ITEM_PROMPT_ID_CHARS);
      const clientRequestId = parseOptionalBoundedId(
        raw.clientRequestId,
        "reply_work_item clientRequestId",
        MAX_WORK_ITEM_CLIENT_REQ_ID_CHARS,
      );
      if (raw.plainComment !== undefined && typeof raw.plainComment !== "boolean") {
        throw new Error("reply_work_item plainComment must be a boolean");
      }
      let skippedIndices: number[] | undefined;
      if (raw.skippedIndices !== undefined) {
        if (
          !Array.isArray(raw.skippedIndices) ||
          raw.skippedIndices.length > MAX_WORK_ITEM_SKIPPED_INDICES
        ) {
          throw new Error(`reply_work_item skippedIndices must be an array of <= ${MAX_WORK_ITEM_SKIPPED_INDICES} ints`);
        }
        const out: number[] = [];
        for (const entry of raw.skippedIndices) {
          if (typeof entry !== "number" || !Number.isInteger(entry) || entry < 0 || entry > 99) {
            throw new Error("reply_work_item skippedIndices entries must be integers in 0..99");
          }
          out.push(entry);
        }
        skippedIndices = out;
      }
      return {
        type: "reply_work_item",
        reqId,
        itemId,
        ...(workspaceId !== undefined ? { workspaceId } : {}),
        ...(threadId !== undefined ? { threadId } : {}),
        text: raw.text,
        ...(promptId !== undefined ? { promptId } : {}),
        ...(skippedIndices !== undefined ? { skippedIndices } : {}),
        ...(raw.plainComment !== undefined ? { plainComment: raw.plainComment } : {}),
        ...(clientRequestId !== undefined ? { clientRequestId } : {}),
      };
    }
    case "read_work_item_attachment": {
      const reqId = requireReqId(raw.reqId, "read_work_item_attachment");
      const itemId = requireBoundedId(raw.itemId, "read_work_item_attachment itemId", MAX_WORK_ITEM_ID_CHARS);
      const workspaceId = parseOptionalBoundedId(raw.workspaceId, "read_work_item_attachment workspaceId", MAX_WORK_ITEM_ID_CHARS);
      const threadId = parseOptionalBoundedId(raw.threadId, "read_work_item_attachment threadId", MAX_WORK_ITEM_ID_CHARS);
      if (
        typeof raw.attachmentRef !== "string" ||
        raw.attachmentRef.length === 0 ||
        raw.attachmentRef.length > MAX_WORK_ITEM_ATTACHMENT_REF_CHARS ||
        CONTROL_CHARS_RE.test(raw.attachmentRef) ||
        raw.attachmentRef.trim().length === 0
      ) {
        throw new Error(
          `read_work_item_attachment attachmentRef must be a non-empty string <= ${MAX_WORK_ITEM_ATTACHMENT_REF_CHARS} chars`,
        );
      }
      if (
        typeof raw.kind !== "string" ||
        !(WORK_ITEM_ATTACHMENT_KINDS as readonly string[]).includes(raw.kind)
      ) {
        throw new Error("read_work_item_attachment kind must be 'text' or 'image'");
      }
      let offset: number | undefined;
      if (raw.offset !== undefined) {
        if (typeof raw.offset !== "number" || !Number.isSafeInteger(raw.offset) || raw.offset < 0) {
          throw new Error("read_work_item_attachment offset must be a non-negative safe integer");
        }
        offset = raw.offset;
      }
      let length: number | undefined;
      if (raw.length !== undefined) {
        if (
          typeof raw.length !== "number" ||
          !Number.isInteger(raw.length) ||
          raw.length < 1 ||
          raw.length > MAX_WORK_ITEM_ATTACHMENT_READ_BYTES
        ) {
          throw new Error(
            `read_work_item_attachment length must be an integer in 1..${MAX_WORK_ITEM_ATTACHMENT_READ_BYTES}`,
          );
        }
        length = raw.length;
      }
      return {
        type: "read_work_item_attachment",
        reqId,
        itemId,
        ...(workspaceId !== undefined ? { workspaceId } : {}),
        ...(threadId !== undefined ? { threadId } : {}),
        attachmentRef: raw.attachmentRef.trim(),
        kind: raw.kind as WorkItemAttachmentKind,
        ...(offset !== undefined ? { offset } : {}),
        ...(length !== undefined ? { length } : {}),
      };
    }
    case "mark_work_items_opened": {
      const reqId = requireReqId(raw.reqId, "mark_work_items_opened");
      const workspaceId = parseOptionalBoundedId(raw.workspaceId, "mark_work_items_opened workspaceId", MAX_WORK_ITEM_ID_CHARS);
      const ownerId = parseOptionalBoundedId(raw.ownerId, "mark_work_items_opened ownerId", MAX_WORK_ITEM_ID_CHARS);
      const seenEventId = parseOptionalBoundedId(raw.seenEventId, "mark_work_items_opened seenEventId", MAX_WORK_ITEM_CURSOR_CHARS);
      return {
        type: "mark_work_items_opened",
        reqId,
        ...(workspaceId !== undefined ? { workspaceId } : {}),
        ...(ownerId !== undefined ? { ownerId } : {}),
        ...(seenEventId !== undefined ? { seenEventId } : {}),
      };
    }
    default:
      return null;
  }
}
