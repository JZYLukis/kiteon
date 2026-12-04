import fs from "node:fs";
import path from "node:path";
import { isPathInsideWorkspace, normalizeAgentPath, toHostOsPath } from "@kiteon/protocol";
import { AcpDiffContent } from "./types.js";

export { isPathInsideWorkspace, normalizeAgentPath, toHostOsPath };

export interface ResolvedWorkspacePath {
  normalizedPath: string;
  hostPath: string;
  insideWorkspace: boolean;
}

const MAX_READ_OLD_FILE_BYTES = 512 * 1024; // 512 KiB safety cap when reading pre-edit file content

/**
 * Resolves a raw path emitted by an agent relative to [workspaceCwd],
 * normalizing Gate 0 Windows path quirks and checking workspace containment.
 */
export function resolveWorkspacePath(
  rawPath: string,
  workspaceCwd: string,
  platform: NodeJS.Platform = process.platform,
): ResolvedWorkspacePath {
  const normalizedWorkspace = normalizeAgentPath(workspaceCwd);
  const trimmed = rawPath.trim();
  const isAbsoluteLike =
    /^(?:file:\/\/|\\\\|[a-zA-Z]:|\/)/i.test(trimmed) || trimmed.startsWith("\\");
  const candidate = isAbsoluteLike
    ? trimmed
    : path.posix.join(normalizedWorkspace, trimmed.replace(/\\/g, "/"));
  const normalizedPath = normalizeAgentPath(candidate);
  const hostPath = toHostOsPath(normalizedPath, platform);
  const insideWorkspace = isPathInsideWorkspace(normalizedWorkspace, normalizedPath);
  return { normalizedPath, hostPath, insideWorkspace };
}

/**
 * Safely reads a small UTF-8 file from disk only if BOTH its lexical path and
 * symlink-resolved real path reside inside the symlink-resolved session
 * workspace and the file is under the 512 KiB safety cap.
 */
export function readWorkspaceFileSafely(
  rawPath: string,
  workspaceCwd: string,
): { normalizedPath: string; content?: string } {
  const resolved = resolveWorkspacePath(rawPath, workspaceCwd);
  try {
    const realWorkspace = normalizeAgentPath(fs.realpathSync(toHostOsPath(normalizeAgentPath(workspaceCwd))));
    if (!resolved.insideWorkspace && !isPathInsideWorkspace(realWorkspace, resolved.normalizedPath)) {
      return { normalizedPath: resolved.normalizedPath };
    }
    const realTarget = normalizeAgentPath(fs.realpathSync(resolved.hostPath));
    if (!isPathInsideWorkspace(realWorkspace, realTarget)) {
      return { normalizedPath: resolved.normalizedPath };
    }
    const stat = fs.statSync(realTarget);
    if (!stat.isFile() || stat.size > MAX_READ_OLD_FILE_BYTES) {
      return { normalizedPath: resolved.normalizedPath };
    }
    return {
      normalizedPath: resolved.normalizedPath,
      content: fs.readFileSync(realTarget, "utf8"),
    };
  } catch {
    return { normalizedPath: resolved.normalizedPath };
  }
}

function readStringField(obj: Record<string, unknown>, keys: string[]): string | undefined {
  for (const key of keys) {
    const val = obj[key];
    if (typeof val === "string") return val;
  }
  return undefined;
}

export interface ExtractedToolMetadata {
  locations: Array<{ path: string }>;
  diffs: AcpDiffContent[];
}

/**
 * Extracts normalized ACP `locations` and structured `diff` blocks from common
 * coding-agent tool inputs (`Write`, `Edit`, `MultiEdit`, `Read`, etc.).
 *
 * When [readExistingFile] is provided, it is ONLY called for paths verified to
 * lie inside [workspaceCwd] so tool inputs cannot trick the adapter into reading
 * files outside the workspace.
 */
export function extractToolMetadata(
  toolName: string,
  input: Record<string, unknown> | undefined,
  workspaceCwd: string,
  readExistingFile?: (normalizedPath: string, hostPath: string) => string | undefined,
): ExtractedToolMetadata {
  if (!input) return { locations: [], diffs: [] };

  const rawPath = readStringField(input, ["file_path", "filePath", "path", "target_file", "TargetFile"]);
  const locations: Array<{ path: string }> = [];
  const diffs: AcpDiffContent[] = [];

  if (!rawPath || rawPath.trim().length === 0) {
    return { locations, diffs };
  }

  const resolved = resolveWorkspacePath(rawPath, workspaceCwd);
  locations.push({ path: resolved.normalizedPath });

  const lower = toolName.toLowerCase();
  const isWrite = lower === "write" || lower === "write_file" || lower === "create_file" || lower === "write_to_file";
  const isEdit =
    lower === "edit" ||
    lower === "edit_file" ||
    lower === "replace_file_content" ||
    lower === "str_replace_editor";
  const isMultiEdit = lower === "multiedit" || lower === "multi_edit" || lower === "multi_replace_file_content";

  const safeReadExisting = (): string | undefined => {
    if (!readExistingFile || !resolved.insideWorkspace) return undefined;
    const hostWorkspace = toHostOsPath(normalizeAgentPath(workspaceCwd));
    let workspaceExists = false;
    try {
      fs.lstatSync(hostWorkspace);
      workspaceExists = true;
    } catch (err) {
      const code = (err as NodeJS.ErrnoException)?.code;
      if (code !== "ENOENT" && code !== "ENOTDIR") {
        return undefined;
      }
    }
    if (workspaceExists) {
      try {
        const realWorkspace = normalizeAgentPath(fs.realpathSync(hostWorkspace));
        let probe = resolved.hostPath;
        let realTargetOrParent: string | undefined;
        while (true) {
          try {
            realTargetOrParent = normalizeAgentPath(fs.realpathSync(probe));
            break;
          } catch (err) {
            const code = (err as NodeJS.ErrnoException)?.code;
            if (code === "ENOENT" || code === "ENOTDIR") {
              // Fail closed on dangling symlinks rather than walking past them
              try {
                fs.lstatSync(probe);
                return undefined;
              } catch {
                // Path segment does not exist yet; check its nearest existing parent
              }
              const parent = path.dirname(probe);
              if (parent === probe) return undefined;
              probe = parent;
              continue;
            }
            return undefined;
          }
        }
        if (!realTargetOrParent || !isPathInsideWorkspace(realWorkspace, realTargetOrParent)) {
          return undefined;
        }
      } catch {
        return undefined;
      }
    }
    try {
      return readExistingFile(resolved.normalizedPath, resolved.hostPath);
    } catch {
      return undefined;
    }
  };

  if (isWrite) {
    const newText = readStringField(input, ["content", "newText", "new_text", "CodeContent"]);
    if (newText !== undefined) {
      const oldText = safeReadExisting();
      diffs.push({
        type: "diff",
        path: resolved.normalizedPath,
        ...(oldText !== undefined ? { oldText } : {}),
        newText,
      });
    }
  } else if (isEdit) {
    const oldStr = readStringField(input, ["old_string", "oldText", "old_text", "TargetContent"]);
    const newStr = readStringField(input, ["new_string", "newText", "new_text", "ReplacementContent"]);
    if (newStr !== undefined) {
      diffs.push({
        type: "diff",
        path: resolved.normalizedPath,
        ...(oldStr !== undefined ? { oldText: oldStr } : {}),
        newText: newStr,
      });
    }
  } else if (isMultiEdit && Array.isArray(input.edits)) {
    for (const rawEdit of input.edits) {
      if (typeof rawEdit !== "object" || rawEdit === null || Array.isArray(rawEdit)) continue;
      const editObj = rawEdit as Record<string, unknown>;
      const oldStr = readStringField(editObj, ["old_string", "oldText", "TargetContent"]);
      const newStr = readStringField(editObj, ["new_string", "newText", "ReplacementContent"]);
      if (newStr !== undefined) {
        diffs.push({
          type: "diff",
          path: resolved.normalizedPath,
          ...(oldStr !== undefined ? { oldText: oldStr } : {}),
          newText: newStr,
        });
      }
    }
  }

  return { locations, diffs };
}
