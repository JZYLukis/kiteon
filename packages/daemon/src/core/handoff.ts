import { execFile } from "node:child_process";
import { EngineSegment, EventRecord, ThreadSummary } from "@kiteon/protocol";

export interface HandoffContextInput {
  thread: ThreadSummary;
  segments: EngineSegment[];
  events: EventRecord[];
  previousEngineId: string;
  targetEngineId: string;
  cwdHost: string;
  handoffNote?: string;
  includeGitSummary?: boolean;
}

export interface BuiltHandoffContext {
  contextText: string;
  preview: string;
  turnCount: number;
  editedFilesCount: number;
  hasGitSummary: boolean;
}

const MAX_RECENT_TURNS = 6;
const MAX_TURN_TEXT_CHARS = 420;
const MAX_TOTAL_HANDOFF_CHARS = 4_000;
const MAX_EDITED_FILES = 15;
const GIT_TIMEOUT_MS = 1_500;
const GIT_MAX_BUFFER_BYTES = 64 * 1024;

function sanitizeUntrustedText(text: string): string {
  return text
    .replace(/\r\n/g, "\n")
    .replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/g, "")
    .replace(/<\s*(\/?\s*kiteon_handoff_context\b[^>]*)>/gi, "[$1]")
    .replace(/<\s*\/?\s*kiteon_handoff_context/gi, "[kiteon_handoff_context");
}

function truncate(text: string, maxChars: number): string {
  const clean = sanitizeUntrustedText(text).trim();
  if (clean.length <= maxChars) return clean;
  return `${clean.slice(0, Math.max(0, maxChars - 3))}...`;
}

function runGitReadOnly(args: string[], cwdHost: string): Promise<string> {
  return new Promise((resolve) => {
    execFile(
      "git",
      ["--no-optional-locks", "-c", "core.fsmonitor=false", ...args],
      {
        cwd: cwdHost,
        timeout: GIT_TIMEOUT_MS,
        maxBuffer: GIT_MAX_BUFFER_BYTES,
        windowsHide: true,
      },
      (err, stdout) => {
        if (err || typeof stdout !== "string") {
          resolve("");
          return;
        }
        resolve(stdout.trim());
      },
    );
  });
}

async function collectWorkspaceGitSummary(cwdHost: string): Promise<string> {
  const [statusOut, diffStatOut] = await Promise.all([
    runGitReadOnly(["status", "--short", "--untracked-files=normal"], cwdHost),
    runGitReadOnly(["diff", "--stat"], cwdHost),
  ]);
  const parts: string[] = [];
  if (statusOut) {
    const lines = statusOut.split("\n").slice(0, 20);
    parts.push(`git status:\n${lines.join("\n")}`);
  }
  if (diffStatOut) {
    const lines = diffStatOut.split("\n").slice(0, 15);
    parts.push(`git diff --stat:\n${lines.join("\n")}`);
  }
  return parts.join("\n");
}

interface CondensedTurn {
  role: "user" | "assistant";
  text: string;
}

function condenseConversationHistory(events: EventRecord[]): {
  turns: CondensedTurn[];
  editedFiles: string[];
} {
  const turns: CondensedTurn[] = [];
  const editedFilesSet = new Set<string>();
  let currentAssistant = "";

  const flushAssistant = () => {
    const trimmed = currentAssistant.trim();
    if (trimmed.length > 0) {
      turns.push({ role: "assistant", text: truncate(trimmed, MAX_TURN_TEXT_CHARS) });
    }
    currentAssistant = "";
  };

  for (const ev of events) {
    const p = ev.payload;
    if (ev.kind === "user_message") {
      flushAssistant();
      const text = typeof p.text === "string" ? p.text.trim() : "";
      if (text.length > 0) {
        turns.push({ role: "user", text: truncate(text, MAX_TURN_TEXT_CHARS) });
      }
    } else if (ev.kind === "message_chunk") {
      const chunk = typeof p.text === "string" ? p.text : "";
      if (chunk.length > 0 && currentAssistant.length < MAX_TURN_TEXT_CHARS * 2) {
        currentAssistant += chunk;
      }
    } else if (ev.kind === "turn_completed" || ev.kind === "segment_started") {
      flushAssistant();
    } else if (ev.kind === "tool_call" || ev.kind === "tool_call_update") {
      if (Array.isArray(p.diffs)) {
        for (const d of p.diffs) {
          if (d && typeof d === "object" && typeof (d as Record<string, unknown>).path === "string") {
            editedFilesSet.add(String((d as Record<string, unknown>).path));
          }
        }
      }
    }
  }
  flushAssistant();

  return {
    turns: turns.slice(-MAX_RECENT_TURNS),
    editedFiles: Array.from(editedFilesSet).slice(0, MAX_EDITED_FILES),
  };
}

/**
 * Builds a compact, high-signal, strictly bounded context handoff block for
 * switching ACP engines inside the same Kiteon Thread (`1 Thread : N ACP Sessions`).
 */
export async function buildHandoffContext(input: HandoffContextInput): Promise<BuiltHandoffContext> {
  const { turns, editedFiles } = condenseConversationHistory(input.events);
  const gitSummary = input.includeGitSummary === false ? "" : await collectWorkspaceGitSummary(input.cwdHost);

  const lines: string[] = [
    "<kiteon_handoff_context>",
    `Handoff: continuing thread "${truncate(input.thread.title, 120)}" (${sanitizeUntrustedText(input.thread.threadId)}) in workspace ${sanitizeUntrustedText(input.thread.cwd)}.`,
    `Previous engine: ${sanitizeUntrustedText(input.previousEngineId)} -> Current engine: ${sanitizeUntrustedText(input.targetEngineId)} (prior segments: ${input.segments.length}, latest seq: ${input.thread.latestSeq}).`,
  ];

  if (input.handoffNote && input.handoffNote.trim().length > 0) {
    lines.push(`User handoff note: ${truncate(input.handoffNote, 800)}`);
  }

  if (turns.length > 0) {
    lines.push("", "Recent conversation summary:");
    for (const turn of turns) {
      const label = turn.role === "user" ? "User" : "Assistant";
      lines.push(`- ${label}: ${turn.text.replace(/\n+/g, " ")}`);
    }
  }

  if (editedFiles.length > 0) {
    lines.push(
      "",
      `Files modified in prior segments: ${editedFiles.map((f) => sanitizeUntrustedText(f)).join(", ")}`,
    );
  }

  if (gitSummary.length > 0) {
    lines.push("", "Current workspace git state:", truncate(gitSummary, 1000));
  }

  lines.push("</kiteon_handoff_context>");

  let contextText = lines.join("\n");
  if (contextText.length > MAX_TOTAL_HANDOFF_CHARS) {
    const closing = "\n</kiteon_handoff_context>";
    contextText = `${contextText.slice(0, MAX_TOTAL_HANDOFF_CHARS - closing.length - 3)}...${closing}`;
  }

  const previewParts: string[] = [];
  if (turns.length > 0) previewParts.push(`${turns.length} recent msgs`);
  if (editedFiles.length > 0) previewParts.push(`${editedFiles.length} edited files`);
  if (gitSummary.length > 0) previewParts.push("git diff");
  if (input.handoffNote && input.handoffNote.trim().length > 0) previewParts.push("note");

  return {
    contextText,
    preview: previewParts.length > 0 ? previewParts.join(" · ") : "workspace pointer",
    turnCount: turns.length,
    editedFilesCount: editedFiles.length,
    hasGitSummary: gitSummary.length > 0,
  };
}
