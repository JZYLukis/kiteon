import path from "node:path";

/**
 * Normalizes paths emitted by ACP agents across platforms (notably Gate 0
 * Windows quirks: `C:\foo`, `/C:/foo`, `//C:/foo`, `/g%3A/Kiteon`,
 * `file:///C:/foo`, `\\?\C:\foo`, and UNC `\\server\share\foo`).
 *
 * Returns a clean forward-slash canonical string:
 * - Windows drive paths: `C:/foo/bar` (uppercase drive letter)
 * - UNC paths: `//server/share/foo`
 * - POSIX paths: `/foo/bar`
 */
export function normalizeAgentPath(rawPath: string): string {
  let value = rawPath.trim();
  if (!value) return "";

  if (value.startsWith("file://")) {
    try {
      const u = new URL(value);
      const decodedPath = decodeURIComponent(u.pathname);
      if (u.hostname && u.hostname.toLowerCase() !== "localhost") {
        // Preserve remote SMB/UNC host instead of silently dropping it into local POSIX root
        value = `//${u.hostname}${decodedPath}`;
      } else {
        value = decodedPath;
      }
    } catch {
      value = value.slice("file://".length);
    }
  } else if (/^[/\\]+[A-Za-z]%3[Aa](?:[/\\]|$)/.test(value) || /^[A-Za-z]%3[Aa](?:[/\\]|$)/.test(value)) {
    // Only percent-decode Gate-0 style URL-encoded drive paths (avoid mutating literal `%XX` filenames)
    try {
      value = decodeURIComponent(value);
    } catch {
      // keep raw
    }
  }

  // Strip Windows extended-length prefixes: \\?\UNC\server\share or \\?\C:\...
  if (/^\\\\\?\\UNC\\/i.test(value)) {
    value = `//${value.slice("\\\\?\\UNC\\".length).replace(/\\/g, "/")}`;
  } else if (/^\\\\\?\\[A-Za-z]:/i.test(value)) {
    value = value.slice("\\\\?\\".length);
  }

  // Strip one or more leading slashes/backslashes before a Windows drive letter:
  // `/C:/foo`, `//C:/foo`, `\C:\foo`, `/C:`
  if (/^[/\\]+[A-Za-z]:(?:[/\\]|$)/.test(value)) {
    value = value.replace(/^[/\\]+/, "");
  }

  // Detect UNC path (`\\server\share` or `//server/share`) before POSIX normalization
  if (/^(?:\\\\|\/\/)[^/\\]+[/\\][^/\\]+/.test(value)) {
    const winUnc = path.win32.normalize(value.replace(/\//g, "\\"));
    const slashes = winUnc.replace(/\\/g, "/");
    return slashes.length > 2 ? slashes.replace(/\/+$/, "") : slashes;
  }

  // Detect bare Windows drive `"C:"` -> `"C:/"`
  if (/^[A-Za-z]:$/.test(value)) {
    return `${value[0]!.toUpperCase()}:/`;
  }

  // Detect absolute Windows drive path (`C:\...` or `C:/...`)
  if (/^[A-Za-z]:[/\\]/.test(value)) {
    const normalizedWin = path.win32.normalize(value.replace(/\//g, "\\"));
    const driveUpper = normalizedWin[0]!.toUpperCase() + normalizedWin.slice(1);
    const slashes = driveUpper.replace(/\\/g, "/");
    return slashes.length > 3 ? slashes.replace(/\/+$/, "") : slashes;
  }

  // Reject/preserve drive-relative Windows paths (`C:foo`) without claiming they are root-anchored
  if (/^[A-Za-z]:/.test(value)) {
    return `${value[0]!.toUpperCase()}:${value.slice(2).replace(/\\/g, "/")}`;
  }

  const normalizedPosix = path.posix.normalize(value.replace(/\\/g, "/"));
  return normalizedPosix.length > 1 ? normalizedPosix.replace(/\/+$/, "") : normalizedPosix;
}

function classifyCanonicalPath(norm: string): "win-drive" | "unc" | "posix" | "other" {
  if (/^[A-Za-z]:\//.test(norm)) return "win-drive";
  if (/^\/\/[^/]+\/[^/]+/.test(norm)) return "unc";
  if (norm.startsWith("/") && !norm.startsWith("//")) return "posix";
  return "other";
}

/**
 * Checks whether `candidatePath` is inside (or equal to) `workspaceRoot`.
 * Requires both paths to be absolute and of the same path family (Windows drive,
 * UNC share, or POSIX). Handles Windows case-insensitivity safely.
 */
export function isPathInsideWorkspace(workspaceRoot: string, candidatePath: string): boolean {
  const rootNorm = normalizeAgentPath(workspaceRoot);
  const candNorm = normalizeAgentPath(candidatePath);
  if (!rootNorm || !candNorm) return false;

  const rootKind = classifyCanonicalPath(rootNorm);
  const candKind = classifyCanonicalPath(candNorm);
  if (rootKind === "other" || rootKind !== candKind) return false;

  const caseInsensitive = rootKind === "win-drive" || rootKind === "unc";
  const r = caseInsensitive ? rootNorm.toLowerCase() : rootNorm;
  const c = caseInsensitive ? candNorm.toLowerCase() : candNorm;

  if (c === r) return true;
  const prefix = r.endsWith("/") ? r : `${r}/`;
  return c.startsWith(prefix);
}

/**
 * Converts a normalized path into the host OS path representation for fs/spawn.
 */
export function toHostOsPath(rawPath: string, platform: NodeJS.Platform = process.platform): string {
  const norm = normalizeAgentPath(rawPath);
  if (platform === "win32" && (/^[A-Za-z]:\//.test(norm) || /^\/\/[^/]+\/[^/]+/.test(norm))) {
    return norm.replace(/\//g, "\\");
  }
  return norm;
}
