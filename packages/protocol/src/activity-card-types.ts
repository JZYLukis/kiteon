import type { WorkItemStatus } from "./work-item-types.js";

export const ACTIVITY_CARD_KINDS = [
  "work_item_note",
  "work_item_prompt",
  "agent_mail",
  "agent_dispatch",
  "automation",
  "wait_ended",
  "tool_added",
] as const;

export type ActivityCardKind = (typeof ACTIVITY_CARD_KINDS)[number];

export const ACTIVITY_CARD_TONES = ["neutral", "attention", "warning", "error"] as const;
export type ActivityCardTone = (typeof ACTIVITY_CARD_TONES)[number];

export const MAX_ACTIVITY_CARD_TITLE_CHARS = 240;
export const MAX_ACTIVITY_CARD_SUBTITLE_CHARS = 400;
export const MAX_ACTIVITY_CARD_BODY_BYTES = 16 * 1024;
export const MAX_ACTIVITY_CARD_ITEMS = 10;

export interface ActivityCardWorkItemRef {
  /** Stable itemId or decimal number string (e.g. "28"). */
  itemRef: string;
  number?: number;
  title: string;
  status: WorkItemStatus;
}

export interface ActivityCardMailEntry {
  messageId: string;
  senderName: string;
  subject?: string;
  body?: string;
}

export interface ActivityCardPayload {
  /** Stable card ID for deduplication and revision replacement. */
  cardId: string;
  cardKind: ActivityCardKind;
  /** true when >= 2 adjacent cards may fold into "N updates"; prompts/errors are always false. */
  collapsible: boolean;
  title: string;
  subtitle?: string;
  body?: string;
  timestamp: number;
  tone?: ActivityCardTone;
  items?: ActivityCardWorkItemRef[];
  actionLabel?: string;
  targetItemRef?: string;
  targetThreadId?: string;
  senderName?: string;
  imageRef?: string;
  mailEntries?: ActivityCardMailEntry[];
}
