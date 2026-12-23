import { compactDiffTexts, DiffContent } from "@kiteon/protocol";

export interface EditPatchHunk {
  oldStart?: number;
  newStart?: number;
  lines?: string[];
  oldLines?: string[];
  newLines?: string[];
}

export interface EditPatchPayload {
  path?: string;
  filePath?: string;
  hunks?: EditPatchHunk[];
}

interface ParsedFileSection {
  path: string;
  isNewFile: boolean;
  isDeletedFile: boolean;
  isBinary: boolean;
  oldLines: string[];
  newLines: string[];
  hasHunks: boolean;
}

function normalizeWindowsDiffPath(raw: string): string {
  return /^\/[A-Za-z]:\//.test(raw) ? raw.slice(1) : raw;
}

function stripDiffPrefix(rawPath: string): string {
  const cleaned = rawPath.trim().replace(/^"(.*)"$/, "$1");
  if (cleaned === "/dev/null") return "";
  if (cleaned.startsWith("a/") || cleaned.startsWith("b/")) {
    return normalizeWindowsDiffPath(cleaned.slice(2));
  }
  return normalizeWindowsDiffPath(cleaned);
}

function parseDiffGitHeader(line: string): { oldPath: string; newPath: string } | null {
  const rest = line.slice("diff --git ".length).trim();
  const quoted = /^"a\/(.+)"\s+"b\/(.+)"$/.exec(rest);
  if (quoted) {
    return { oldPath: quoted[1]!, newPath: quoted[2]! };
  }
  const simple = /^a\/(.+?)\s+b\/(.+)$/.exec(rest);
  if (simple) {
    // Handle identical paths containing spaces: "a/my file.txt b/my file.txt".
    const half = Math.floor((rest.length - 1) / 2);
    if (
      rest.length >= 5 &&
      rest.startsWith("a/") &&
      rest[half] === " " &&
      rest.slice(half + 1).startsWith("b/") &&
      rest.slice(2, half) === rest.slice(half + 3)
    ) {
      const samePath = rest.slice(2, half);
      return { oldPath: samePath, newPath: samePath };
    }
    return { oldPath: simple[1]!, newPath: simple[2]! };
  }
  return null;
}

function parseBinaryFilesPath(line: string): string | null {
  const m = /^Binary files (.+) and (.+) differ$/.exec(line);
  if (!m) return null;
  const oldP = stripDiffPrefix(m[1]!);
  const newP = stripDiffPrefix(m[2]!);
  return newP || oldP || null;
}

function finalizeSection(section: ParsedFileSection, fallbackPath?: string): DiffContent | null {
  const resolvedPath = normalizeWindowsDiffPath(section.path || fallbackPath || "changes");
  if (section.isBinary) {
    return {
      path: resolvedPath,
      newText: "[binary file changed]",
    };
  }
  if (!section.hasHunks) {
    return null;
  }
  const rawNew = section.newLines.join("\n");
  if (section.isNewFile) {
    const compacted = compactDiffTexts(undefined, rawNew);
    return {
      path: resolvedPath,
      newText: compacted.newText,
    };
  }
  const rawOld = section.oldLines.join("\n");
  const compacted = compactDiffTexts(rawOld, rawNew);
  return {
    path: resolvedPath,
    ...(compacted.oldText !== undefined ? { oldText: compacted.oldText } : {}),
    newText: compacted.newText,
  };
}

/**
 * Converts a single-file or multi-file unified patch into Kiteon `DiffContent[]`
 * records compatible with the mobile inline/split diff viewer.
 */
export function parseUnifiedPatchToDiffContents(
  patchText: string,
  options?: { itemPath?: string; paths?: readonly string[] },
): DiffContent[] {
  if (!patchText || typeof patchText !== "string") {
    return [];
  }
  const fallbackPath =
    options?.itemPath ||
    (options?.paths && options.paths.length === 1 ? options.paths[0] : undefined) ||
    "changes";
  const normalized = patchText.replace(/\r\n/g, "\n");
  const lines = normalized.split("\n");

  const sections: ParsedFileSection[] = [];
  let current: ParsedFileSection | null = null;
  let inHunk = false;
  let hunkOldRemaining = 0;
  let hunkNewRemaining = 0;
  let hunkCountInSection = 0;

  const ensureSection = (initialPath = ""): ParsedFileSection => {
    if (!current) {
      current = {
        path: initialPath,
        isNewFile: false,
        isDeletedFile: false,
        isBinary: false,
        oldLines: [],
        newLines: [],
        hasHunks: false,
      };
      sections.push(current);
      hunkCountInSection = 0;
    }
    return current;
  };

  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;

    // Always break out of any active hunk (including malformed `@@` headers) on a new file marker.
    if (line.startsWith("diff --git ")) {
      const header = parseDiffGitHeader(line);
      current = {
        path: header ? header.newPath || header.oldPath : "",
        isNewFile: false,
        isDeletedFile: false,
        isBinary: false,
        oldLines: [],
        newLines: [],
        hasHunks: false,
      };
      sections.push(current);
      inHunk = false;
      hunkOldRemaining = 0;
      hunkNewRemaining = 0;
      hunkCountInSection = 0;
      continue;
    }

    // Track hunk line counts so lines like "--- comment" or "+++ value" inside a hunk
    // are parsed as diff content rather than file headers (P1-4).
    if (inHunk && (hunkOldRemaining > 0 || hunkNewRemaining > 0)) {
      const target = ensureSection(fallbackPath);
      if (line.startsWith("+") && hunkNewRemaining > 0) {
        target.newLines.push(line.slice(1));
        hunkNewRemaining -= 1;
        continue;
      }
      if (line.startsWith("-") && hunkOldRemaining > 0) {
        target.oldLines.push(line.slice(1));
        hunkOldRemaining -= 1;
        continue;
      }
      if (line.startsWith(" ")) {
        const text = line.slice(1);
        target.oldLines.push(text);
        target.newLines.push(text);
        if (hunkOldRemaining > 0) hunkOldRemaining -= 1;
        if (hunkNewRemaining > 0) hunkNewRemaining -= 1;
        continue;
      }
      if (line.startsWith("\\ No newline at end of file")) {
        continue;
      }
      if (line.startsWith("... [truncated") || line.startsWith("… [truncated")) {
        target.oldLines.push(line);
        target.newLines.push(line);
        hunkOldRemaining = 0;
        hunkNewRemaining = 0;
        inHunk = false;
        continue;
      }
      if (line === "") {
        target.oldLines.push("");
        target.newLines.push("");
        if (hunkOldRemaining > 0) hunkOldRemaining -= 1;
        if (hunkNewRemaining > 0) hunkNewRemaining -= 1;
        continue;
      }
      if (
        hunkOldRemaining === 0 &&
        hunkNewRemaining > 0 &&
        line.startsWith("--- ") &&
        !(lines[i + 1]?.startsWith("+++ "))
      ) {
        continue;
      }
    }

    if (line.startsWith("Binary files ") || line.startsWith("GIT binary patch")) {
      const binPath = line.startsWith("Binary files ") ? parseBinaryFilesPath(line) : null;
      if (current && (current.hasHunks || current.isBinary) && binPath && current.path && current.path !== binPath) {
        current = null;
      }
      const sec = ensureSection(binPath ?? fallbackPath);
      if (!sec.path && binPath) sec.path = binPath;
      sec.isBinary = true;
      inHunk = false;
      hunkOldRemaining = 0;
      hunkNewRemaining = 0;
      continue;
    }

    if (line.startsWith("new file mode ")) {
      ensureSection().isNewFile = true;
      continue;
    }
    if (line.startsWith("deleted file mode ")) {
      ensureSection().isDeletedFile = true;
      continue;
    }

    if (line.startsWith("--- ")) {
      // Multi-file patch without "diff --git": start a fresh section when previous already has content.
      if (current && (current.hasHunks || current.isBinary)) {
        current = null;
      }
      const target = ensureSection();
      const rawOld = line.slice(4).split("\t")[0] ?? "";
      if (rawOld.trim() === "/dev/null") {
        target.isNewFile = true;
      } else if (!target.path) {
        target.path = stripDiffPrefix(rawOld);
      }
      inHunk = false;
      hunkOldRemaining = 0;
      hunkNewRemaining = 0;
      continue;
    }

    if (line.startsWith("+++ ")) {
      const target = ensureSection();
      const rawNew = line.slice(4).split("\t")[0] ?? "";
      if (rawNew.trim() === "/dev/null") {
        target.isDeletedFile = true;
      } else {
        target.path = stripDiffPrefix(rawNew) || target.path;
      }
      inHunk = false;
      hunkOldRemaining = 0;
      hunkNewRemaining = 0;
      continue;
    }

    if (line.startsWith("@@ ")) {
      const target = ensureSection(fallbackPath);
      if (hunkCountInSection > 0) {
        target.oldLines.push("...");
        target.newLines.push("...");
      }
      const m = /^@@\s+-\d+(?:,(\d+))?\s+\+\d+(?:,(\d+))?\s+@@/.exec(line);
      hunkOldRemaining = m ? (m[1] !== undefined ? Number(m[1]) : 1) : Number.POSITIVE_INFINITY;
      hunkNewRemaining = m ? (m[2] !== undefined ? Number(m[2]) : 1) : Number.POSITIVE_INFINITY;
      hunkCountInSection += 1;
      target.hasHunks = true;
      inHunk = true;
      continue;
    }

    if (!inHunk) {
      continue;
    }

    const target = ensureSection(fallbackPath);
    if (line.startsWith("+")) {
      target.newLines.push(line.slice(1));
    } else if (line.startsWith("-")) {
      target.oldLines.push(line.slice(1));
    } else if (line.startsWith(" ")) {
      const text = line.slice(1);
      target.oldLines.push(text);
      target.newLines.push(text);
    } else if (line.startsWith("\\ No newline at end of file")) {
      continue;
    } else if (line.startsWith("... [truncated") || line.startsWith("… [truncated")) {
      target.oldLines.push(line);
      target.newLines.push(line);
    }
  }

  const diffs: DiffContent[] = [];
  for (const section of sections) {
    const finalized = finalizeSection(section, fallbackPath);
    if (finalized) {
      diffs.push(finalized);
    }
  }

  if (diffs.length === 0 && options?.itemPath && patchText.includes("[truncated")) {
    return [{ path: normalizeWindowsDiffPath(options.itemPath), newText: patchText.slice(0, 4096) }];
  }
  return diffs;
}

/**
 * Converts structured tool-result `editPatch.hunks` into `DiffContent[]`.
 */
export function convertEditPatchHunksToDiffContents(
  editPatch: EditPatchPayload | null | undefined,
  fallbackPath = "changes",
): DiffContent[] {
  if (!editPatch || !Array.isArray(editPatch.hunks) || editPatch.hunks.length === 0) {
    return [];
  }
  const filePath = normalizeWindowsDiffPath(editPatch.path || editPatch.filePath || fallbackPath);
  const oldLines: string[] = [];
  const newLines: string[] = [];

  for (let idx = 0; idx < editPatch.hunks.length; idx += 1) {
    const hunk = editPatch.hunks[idx]!;
    if (idx > 0) {
      oldLines.push("...");
      newLines.push("...");
    }
    if (Array.isArray(hunk.lines)) {
      for (const rawLine of hunk.lines) {
        if (rawLine.startsWith("\\ No newline at end of file")) {
          continue;
        }
        if (rawLine.startsWith("+")) {
          newLines.push(rawLine.slice(1));
        } else if (rawLine.startsWith("-")) {
          oldLines.push(rawLine.slice(1));
        } else if (rawLine.startsWith(" ")) {
          const text = rawLine.slice(1);
          oldLines.push(text);
          newLines.push(text);
        } else {
          oldLines.push(rawLine);
          newLines.push(rawLine);
        }
      }
    } else {
      if (Array.isArray(hunk.oldLines)) {
        oldLines.push(...hunk.oldLines);
      }
      if (Array.isArray(hunk.newLines)) {
        newLines.push(...hunk.newLines);
      }
    }
  }

  const compacted = compactDiffTexts(oldLines.join("\n"), newLines.join("\n"));
  return [
    {
      path: filePath,
      ...(compacted.oldText !== undefined ? { oldText: compacted.oldText } : {}),
      newText: compacted.newText,
    },
  ];
}
