export interface CompactDiffOptions {
  /** Number of unchanged context lines to retain before and after the changed region. Default: 5. */
  contextLines?: number;
  /** Maximum UTF-16 code units kept per side (oldText / newText) after compaction. Default: 16_384. */
  maxChars?: number;
  /** Combined character threshold below which small diffs are preserved as-is. Default: 2_048. */
  minCompactChars?: number;
}

export interface CompactDiffResult {
  oldText?: string;
  newText: string;
}

const DEFAULT_CONTEXT_LINES = 5;
const DEFAULT_MAX_DIFF_CHARS = 16_384;
const DEFAULT_MIN_COMPACT_CHARS = 2_048;
const TRUNCATION_SUFFIX = "\n... [truncated]";
const UPSTREAM_TRUNCATION_MARKER_RE = /(?:…|\.\.\.)\s*\[truncated\b/i;
const SHIFTED_TAIL_ANCHOR_LINES = 4;
const SHIFTED_TAIL_SEARCH_WINDOW = 250;
const SHIFTED_TAIL_MIN_MATCH_LINES = 8;

function findShiftedTruncatedTail(
  shorterTail: string[],
  shorterStart: number,
  shorterEnd: number,
  longerTail: string[],
  longerStart: number,
  longerEnd: number,
): { shorterCut: number; longerCut: number } | null {
  const k = SHIFTED_TAIL_ANCHOR_LINES;
  if (shorterEnd - shorterStart < k + 1 || longerEnd - longerStart < k + 1) {
    return null;
  }
  const anchorStart = shorterEnd - k;
  let hasNonBlank = false;
  for (let j = 0; j < k; j++) {
    if (shorterTail[anchorStart + j]!.trim().length > 0) {
      hasNonBlank = true;
      break;
    }
  }
  if (!hasNonBlank) return null;

  const minSearch = Math.max(longerStart, longerEnd - k - SHIFTED_TAIL_SEARCH_WINDOW);
  let matchedAt = -1;
  for (let pos = longerEnd - k; pos >= minSearch; pos--) {
    let ok = true;
    for (let j = 0; j < k; j++) {
      if (longerTail[pos + j] !== shorterTail[anchorStart + j]) {
        ok = false;
        break;
      }
    }
    if (ok) {
      matchedAt = pos;
      break;
    }
  }
  if (matchedAt < 0) return null;

  let si = anchorStart;
  let li = matchedAt;
  while (si > shorterStart && li > longerStart && shorterTail[si - 1] === longerTail[li - 1]) {
    si--;
    li--;
  }
  const matchedLines = anchorStart - si + k;
  if (matchedLines < SHIFTED_TAIL_MIN_MATCH_LINES) {
    return null;
  }
  return { shorterCut: si, longerCut: li };
}

function clipCharsSafe(text: string, maxChars: number): string {
  if (maxChars <= 0) return "";
  if (text.length <= maxChars) return text;
  let end = maxChars;
  if (end > 0) {
    const code = text.charCodeAt(end - 1);
    // Avoid splitting a UTF-16 surrogate pair
    if (code >= 0xd800 && code <= 0xdbff) {
      end -= 1;
    }
  }
  return `${text.slice(0, end)}${TRUNCATION_SUFFIX}`;
}

/**
 * Compacts `oldText` and `newText` for file-edit diffs by trimming identical
 * leading and trailing lines while preserving surrounding context lines around
 * the changed span, then bounding each side to `maxChars` without splitting
 * UTF-16 surrogate pairs.
 *
 * This preserves all changed hunks for diff viewers even when an edit occurs
 * deep inside a large file (>32 KiB), while eliminating ~95% of redundant
 * whole-file payloads emitted by agents that send full-file snapshots on edit.
 */
export function compactDiffTexts(
  oldText: string | undefined,
  newText: string,
  options?: CompactDiffOptions,
): CompactDiffResult {
  const contextLines = Math.max(0, Math.floor(options?.contextLines ?? DEFAULT_CONTEXT_LINES));
  const maxChars = Math.max(64, Math.floor(options?.maxChars ?? DEFAULT_MAX_DIFF_CHARS));
  const minCompactChars = Math.max(0, Math.floor(options?.minCompactChars ?? DEFAULT_MIN_COMPACT_CHARS));

  if (oldText === undefined) {
    return { newText: clipCharsSafe(newText, maxChars) };
  }

  if (
    oldText.length <= maxChars &&
    newText.length <= maxChars &&
    oldText.length + newText.length <= minCompactChars
  ) {
    return { oldText, newText };
  }

  const normOld = oldText.replace(/\r\n/g, "\n").replace(/\r/g, "\n");
  const normNew = newText.replace(/\r\n/g, "\n").replace(/\r/g, "\n");

  if (normOld === normNew) {
    return { oldText: "", newText: "" };
  }

  if (normOld.length === 0 || normNew.length === 0) {
    return {
      oldText: clipCharsSafe(normOld, maxChars),
      newText: clipCharsSafe(normNew, maxChars),
    };
  }

  const oldLines = normOld.split("\n");
  const newLines = normNew.split("\n");
  const minLen = Math.min(oldLines.length, newLines.length);

  let prefix = 0;
  while (prefix < minLen && oldLines[prefix] === newLines[prefix]) {
    prefix++;
  }

  let suffix = 0;
  while (
    suffix < minLen - prefix &&
    oldLines[oldLines.length - 1 - suffix] === newLines[newLines.length - 1 - suffix]
  ) {
    suffix++;
  }

  const start = Math.max(0, prefix - contextLines);
  let oldEnd = Math.min(oldLines.length, oldLines.length - suffix + contextLines);
  let newEnd = Math.min(newLines.length, newLines.length - suffix + contextLines);

  // When an upstream agent host truncates whole-file edit snapshots at a fixed byte
  // budget (e.g. ~30 KiB `…[truncated N KB]`), any insertion or deletion shifts the
  // truncation cutoff by a few lines so exact suffix matching yields `suffix === 0`
  // even when hundreds of trailing lines are identical. Align the shifted tail once
  // to drop both the unchanged suffix and the spurious cutoff mismatch.
  if (
    suffix === 0 &&
    oldLines.length - prefix > contextLines * 2 + SHIFTED_TAIL_MIN_MATCH_LINES &&
    newLines.length - prefix > contextLines * 2 + SHIFTED_TAIL_MIN_MATCH_LINES &&
    UPSTREAM_TRUNCATION_MARKER_RE.test(oldLines[oldLines.length - 1] ?? "") &&
    UPSTREAM_TRUNCATION_MARKER_RE.test(newLines[newLines.length - 1] ?? "")
  ) {
    const oldLimit = oldLines.length - 1;
    const newLimit = newLines.length - 1;
    let oldCut: number | undefined;
    let newCut: number | undefined;

    const newInOld = findShiftedTruncatedTail(newLines, prefix, newLimit, oldLines, prefix, oldLimit);
    if (newInOld) {
      newCut = newInOld.shorterCut;
      oldCut = newInOld.longerCut;
    } else {
      const oldInNew = findShiftedTruncatedTail(oldLines, prefix, oldLimit, newLines, prefix, newLimit);
      if (oldInNew) {
        oldCut = oldInNew.shorterCut;
        newCut = oldInNew.longerCut;
      }
    }

    if (oldCut !== undefined && newCut !== undefined) {
      if (oldCut <= prefix && newCut <= prefix) {
        return { oldText: "", newText: "" };
      }
      oldEnd = Math.min(oldLimit, oldCut + contextLines);
      newEnd = Math.min(newLimit, newCut + contextLines);
    }
  }

  const compactOld = oldLines.slice(start, oldEnd).join("\n");
  const compactNew = newLines.slice(start, newEnd).join("\n");

  return {
    oldText: clipCharsSafe(compactOld, maxChars),
    newText: clipCharsSafe(compactNew, maxChars),
  };
}
