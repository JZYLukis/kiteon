export const SERVER_QUEUE_ITEM_STATES = ["waiting", "returned"] as const;
export type ServerQueueItemState = (typeof SERVER_QUEUE_ITEM_STATES)[number];

export const SERVER_QUEUE_PAUSE_REASONS = ["stopped", "failed", "restarted", "other"] as const;
export type ServerQueuePauseReason = (typeof SERVER_QUEUE_PAUSE_REASONS)[number];

export const SERVER_QUEUE_SEND_MODES = ["steer", "interrupt", "send"] as const;
export type ServerQueueSendMode = (typeof SERVER_QUEUE_SEND_MODES)[number];

export const SEND_PROMPT_DELIVERIES = ["auto", "queue", "steer"] as const;
export type SendPromptDelivery = (typeof SEND_PROMPT_DELIVERIES)[number];

export const QUEUE_ACTION_TYPES = ["send_now", "delete", "edit", "move", "resume"] as const;
export type QueueActionType = (typeof QUEUE_ACTION_TYPES)[number];

export const MAX_SERVER_QUEUE_ITEMS = 64;
export const MAX_QUEUE_MESSAGE_ID_CHARS = 128;
export const MAX_QUEUE_RETURNED_REASON_CHARS = 256;
export const MAX_QUEUE_EDIT_TEXT_BYTES = 256 * 1024;
export const MAX_ASYNC_QUESTION_ITEM_ID_CHARS = 512;
export const MAX_ASYNC_QUESTION_TEXT_CHARS = 4096;

export interface ServerQueuedMessageItem {
  messageId: string;
  position: number;
  text: string;
  attachmentCount?: number;
  state: ServerQueueItemState;
  steers?: boolean;
  paused?: boolean;
  returnedReason?: string;
  sendActionHint?: ServerQueueSendMode;
  editable?: boolean;
}

export interface ServerQueueSnapshot {
  items: ServerQueuedMessageItem[];
  pausedReason?: ServerQueuePauseReason | null;
  nextMessageId?: string | null;
  steeringMode?: "inject" | "queue";
}

export interface AsyncQuestionNotice {
  itemId: string;
  text: string;
  nonBlocking: true;
  createdAt?: number;
}
