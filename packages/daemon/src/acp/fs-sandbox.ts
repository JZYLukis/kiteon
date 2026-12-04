import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { toHostOsPath } from "@kiteon/protocol";

export const MAX_SANDBOX_FILE_BYTES = 2 * 1024 * 1024; // 2 MiB
export const MAX_READ_LINES_LIMIT = 20_000;
const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const WINDOWS_UNC_OR_DEVICE_RE = /^(?:[\\/]{2}|\\\?\\|\\\.\\|\\\?\?\\)/;
// Gate 0 documented Windows local-drive forms that start with two slashes or \\?\:
// e.g. `//C:/repo/file.ts`, `//c%3A/repo/file.ts`, `\\?\C:\repo\file.ts`
const GATE0_DOUBLE_SLASH_DRIVE_RE = /^\/\/+[A-Za-z](?::|%3[Aa])(?:[\\/]|$)/;
const GATE0_EXTENDED_DRIVE_RE = /^\\\\\?\\[A-Za-z]:[\\/]/;
const REMOTE_FILE_URI_RE = /^file:\/\/(?!\/|localhost(?:\/|$))/i;

export class SandboxFsError extends Error {
  readonly code: number;

  constructor(code: number, message: string) {
    super(message);
    this.name = "SandboxFsError";
    this.code = code;
  }
}

export interface WorkspaceFsSandboxOptions {
  workspaceRootHost: string;
  deniedRootsHost?: string[];
  platform?: NodeJS.Platform;
}

function normalizeForComparison(p: string, platform: NodeJS.Platform): string {
  const resolved = path.resolve(p);
  return platform === "win32" ? resolved.toLowerCase() : resolved;
}

function isPathInsideRoot(
  rootReal: string,
  candidateReal: string,
  allowEqual: boolean,
  platform: NodeJS.Platform,
): boolean {
  const normRoot = normalizeForComparison(rootReal, platform);
  const normCandidate = normalizeForComparison(candidateReal, platform);
  if (normCandidate === normRoot) {
    return allowEqual;
  }
  const prefix = normRoot.endsWith(path.sep) ? normRoot : `${normRoot}${path.sep}`;
  return normCandidate.startsWith(prefix);
}

function isAbsoluteInputPath(rawPath: string): boolean {
  if (rawPath.startsWith("/")) return true;
  if (/^[a-zA-Z]:[\\/]/.test(rawPath)) return true;
  return false;
}

function assertValidRawPath(rawPath: unknown, platform: NodeJS.Platform): string {
  if (typeof rawPath !== "string" || rawPath.length === 0 || rawPath.length > 4096) {
    throw new SandboxFsError(-32602, "fs path must be a non-empty string <= 4096 chars");
  }
  if (CONTROL_CHARS_RE.test(rawPath)) {
    throw new SandboxFsError(-32602, "fs path must not contain control characters");
  }
  if (REMOTE_FILE_URI_RE.test(rawPath)) {
    throw new SandboxFsError(-32000, "UNC and device paths are not permitted");
  }
  if (WINDOWS_UNC_OR_DEVICE_RE.test(rawPath)) {
    const isAllowedGate0WinDrive =
      platform === "win32" &&
      (GATE0_DOUBLE_SLASH_DRIVE_RE.test(rawPath) || GATE0_EXTENDED_DRIVE_RE.test(rawPath));
    if (!isAllowedGate0WinDrive) {
      throw new SandboxFsError(-32000, "UNC and device paths are not permitted");
    }
  }
  return rawPath;
}

const BARE_REPO_SENSITIVE_WRITE_TOP = new Set([
  "config",
  "hooks",
  "info",
  "head",
  "refs",
  "packed-refs",
  "index",
  "objects",
  "worktrees",
  "modules",
  "logs",
]);

const BARE_REPO_SENSITIVE_READ_TOP = new Set(["config", "hooks", "info"]);

function isBareGitRepoRoot(rootReal: string): boolean {
  try {
    const headStat = fs.statSync(path.join(rootReal, "HEAD"));
    const objectsStat = fs.statSync(path.join(rootReal, "objects"));
    const refsStat = fs.statSync(path.join(rootReal, "refs"));
    return headStat.isFile() && objectsStat.isDirectory() && refsStat.isDirectory();
  } catch {
    return false;
  }
}

function isSensitiveRelativePath(
  relPosix: string,
  platform: NodeJS.Platform,
  mode: "read" | "write",
  isBareRepo: boolean,
): boolean {
  const rawSegments = relPosix.split("/").filter((s) => s.length > 0);
  if (rawSegments.length === 0) return false;
  const segments = rawSegments.map((seg) => {
    const lower = seg.toLowerCase();
    // Win32 file APIs strip trailing dots and spaces when opening/renaming files.
    return platform === "win32" ? lower.replace(/[. ]+$/, "") : lower;
  });

  if (isBareRepo) {
    const top = segments[0]!;
    if (mode === "write" && BARE_REPO_SENSITIVE_WRITE_TOP.has(top)) {
      return true;
    }
    if (mode === "read") {
      if (BARE_REPO_SENSITIVE_READ_TOP.has(top)) {
        return true;
      }
      if ((top === "modules" || top === "worktrees") && segments.some((s, idx) => idx > 0 && (s === "config" || s === "hooks"))) {
        return true;
      }
    }
  }

  for (let i = 0; i < segments.length; i += 1) {
    if (segments[i] === ".git") {
      // Any write to `.git` (including worktree `.git` file) or anywhere under `.git/**` is forbidden.
      if (mode === "write") {
        return true;
      }
      // Reads: block `.git/config`, `.git/hooks/**`, `.git/info/**`, and any `config`/`hooks` inside `.git/modules/**` or `.git/worktrees/**`.
      const rest = segments.slice(i + 1);
      if (rest.length === 0) {
        return false;
      }
      const next = rest[0];
      if (next === "config" || next === "hooks" || next === "info") {
        return true;
      }
      if (
        (next === "modules" || next === "worktrees") &&
        rest.some((s) => s === "config" || s === "hooks" || s === "info")
      ) {
        return true;
      }
    }
  }
  return false;
}

function isProbablyBinary(buf: Buffer): boolean {
  const sampleLen = Math.min(buf.length, 8192);
  for (let i = 0; i < sampleLen; i += 1) {
    if (buf[i] === 0) return true;
  }
  return false;
}

function lstatIfExists(p: string): fs.Stats | null {
  try {
    return fs.lstatSync(p);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException | null)?.code;
    if (code === "ENOENT" || code === "ENOTDIR") {
      return null;
    }
    throw err;
  }
}

/**
 * Workspace-jailed filesystem guard for ACP client-side `fs/read_text_file`
 * and `fs/write_text_file` requests.
 *
 * Security invariants:
 * - Strictly requires absolute paths contained within the canonical `realpath`
 *   of the active thread's workspace root (`cwd`).
 * - Blocks path traversal, symlink escapes, UNC/device paths, daemon dataDir
 *   access, and sensitive `.git/config` / `.git/hooks` paths.
 * - Rejects symlinks as write targets and re-validates immediately before write
 *   to close TOCTOU windows while awaiting human permission approval.
 */
export class WorkspaceFsSandbox {
  private readonly workspaceRootLexical: string;
  private readonly workspaceRootReal: string;
  private readonly isBareRepo: boolean;
  private readonly deniedRootsReal: string[];
  private readonly platform: NodeJS.Platform;

  constructor(options: WorkspaceFsSandboxOptions) {
    this.platform = options.platform ?? process.platform;
    this.workspaceRootLexical = path.resolve(options.workspaceRootHost);
    this.workspaceRootReal = fs.realpathSync(this.workspaceRootLexical);
    this.isBareRepo = isBareGitRepoRoot(this.workspaceRootReal);
    this.deniedRootsReal = [];
    for (const denied of options.deniedRootsHost ?? []) {
      try {
        this.deniedRootsReal.push(fs.realpathSync(path.resolve(denied)));
      } catch {
        this.deniedRootsReal.push(path.resolve(denied));
      }
    }
  }

  private assertNotDenied(canonicalPath: string, mode: "read" | "write", lexicalRel?: string): void {
    for (const denied of this.deniedRootsReal) {
      if (isPathInsideRoot(denied, canonicalPath, true, this.platform)) {
        throw new SandboxFsError(-32000, "Access to daemon internal directory is forbidden");
      }
    }
    if (lexicalRel && isSensitiveRelativePath(lexicalRel, this.platform, mode, this.isBareRepo)) {
      throw new SandboxFsError(-32000, `Access to sensitive repository path is restricted: ${lexicalRel}`);
    }
    const rel = path.relative(this.workspaceRootReal, canonicalPath).replace(/\\/g, "/");
    if (isSensitiveRelativePath(rel, this.platform, mode, this.isBareRepo)) {
      throw new SandboxFsError(-32000, `Access to sensitive repository path is restricted: ${rel}`);
    }
  }

  private resolveNormalizedCandidate(rawPath: unknown, mode: "read" | "write"): { candidate: string; lexicalRel: string } {
    const validRaw = assertValidRawPath(rawPath, this.platform);
    const hostInput = toHostOsPath(validRaw, this.platform);
    if (WINDOWS_UNC_OR_DEVICE_RE.test(hostInput)) {
      throw new SandboxFsError(-32000, "UNC and device paths are not permitted");
    }
    if (!isAbsoluteInputPath(hostInput)) {
      throw new SandboxFsError(-32602, "ACP fs paths must be absolute");
    }
    if (this.platform === "win32" && hostInput.slice(2).includes(":")) {
      throw new SandboxFsError(-32000, "Alternate data stream syntax is not permitted");
    }
    const candidate = path.resolve(hostInput);
    // Fast pre-filesystem lexical containment check prevents probing external paths or UNC shares,
    // while supporting junction/symlinked workspace roots (post-realpath containment is still enforced below).
    let lexicalRel: string;
    if (isPathInsideRoot(this.workspaceRootReal, candidate, false, this.platform)) {
      lexicalRel = path.relative(this.workspaceRootReal, candidate).replace(/\\/g, "/");
    } else if (isPathInsideRoot(this.workspaceRootLexical, candidate, false, this.platform)) {
      lexicalRel = path.relative(this.workspaceRootLexical, candidate).replace(/\\/g, "/");
    } else {
      throw new SandboxFsError(-32000, "Path escapes active workspace boundary");
    }
    // Check sensitive lexical paths before realpath so `.git` directory junctions cannot mask `.git/...`.
    if (isSensitiveRelativePath(lexicalRel, this.platform, mode, this.isBareRepo)) {
      throw new SandboxFsError(-32000, `Access to sensitive repository path is restricted: ${lexicalRel}`);
    }
    return { candidate, lexicalRel };
  }

  resolveReadPath(rawPath: unknown): { hostPath: string; relativePath: string } {
    const { candidate, lexicalRel } = this.resolveNormalizedCandidate(rawPath, "read");

    let realTarget: string;
    try {
      realTarget = fs.realpathSync(candidate);
    } catch {
      throw new SandboxFsError(-32002, "File not found");
    }

    if (!isPathInsideRoot(this.workspaceRootReal, realTarget, false, this.platform)) {
      throw new SandboxFsError(-32000, "Path escapes active workspace boundary");
    }
    this.assertNotDenied(realTarget, "read", lexicalRel);

    let stat: fs.Stats;
    try {
      stat = fs.statSync(realTarget);
    } catch {
      throw new SandboxFsError(-32002, "File not found");
    }
    if (!stat.isFile()) {
      throw new SandboxFsError(-32000, "Target path is not a regular file");
    }
    if (stat.size > MAX_SANDBOX_FILE_BYTES) {
      throw new SandboxFsError(
        -32000,
        `File exceeds safety size limit (${MAX_SANDBOX_FILE_BYTES} bytes)`,
      );
    }

    const relativePath = path.relative(this.workspaceRootReal, realTarget).replace(/\\/g, "/");
    return { hostPath: realTarget, relativePath };
  }

  readTextFile(rawPath: unknown, line?: unknown, limit?: unknown): { content: string; relativePath: string } {
    let startLine: number | undefined;
    if (line !== undefined && line !== null) {
      if (typeof line !== "number" || !Number.isInteger(line) || line < 1) {
        throw new SandboxFsError(-32602, "fs/read_text_file line must be a 1-based positive integer");
      }
      startLine = line;
    }
    let maxLines: number | undefined;
    if (limit !== undefined && limit !== null) {
      if (typeof limit !== "number" || !Number.isInteger(limit) || limit < 1) {
        throw new SandboxFsError(-32602, "fs/read_text_file limit must be a positive integer");
      }
      maxLines = Math.min(limit, MAX_READ_LINES_LIMIT);
    }

    const { hostPath, relativePath } = this.resolveReadPath(rawPath);
    const buf = fs.readFileSync(hostPath);
    if (buf.length > MAX_SANDBOX_FILE_BYTES) {
      throw new SandboxFsError(-32000, "File exceeds safety size limit");
    }
    if (isProbablyBinary(buf)) {
      throw new SandboxFsError(-32000, "Refusing to read binary file as UTF-8 text");
    }

    const fullText = buf.toString("utf8");
    if (startLine === undefined && maxLines === undefined) {
      return { content: fullText, relativePath };
    }

    const lines = fullText.split(/\r?\n/);
    const fromIdx = (startLine ?? 1) - 1;
    if (fromIdx >= lines.length) {
      return { content: "", relativePath };
    }
    const endIdx = maxLines !== undefined ? Math.min(lines.length, fromIdx + maxLines) : lines.length;
    return { content: lines.slice(fromIdx, endIdx).join("\n"), relativePath };
  }

  /**
   * Validates that a target write path stays strictly inside the workspace jail,
   * rejects existing symlinks/directories, and returns canonical host & relative paths.
   */
  resolveWritePath(rawPath: unknown): {
    hostPath: string;
    relativePath: string;
    existed: boolean;
  } {
    const { candidate, lexicalRel } = this.resolveNormalizedCandidate(rawPath, "write");

    // Walk upward to find the deepest existing entry (using lstat so dangling symlinks are caught).
    const missingSegments: string[] = [];
    let probe = candidate;
    let probeLstat = lstatIfExists(probe);
    while (!probeLstat) {
      const parent = path.dirname(probe);
      if (parent === probe) {
        throw new SandboxFsError(-32000, "Path escapes active workspace boundary");
      }
      missingSegments.unshift(path.basename(probe));
      probe = parent;
      probeLstat = lstatIfExists(probe);
    }

    // Refuse if the existing target itself is a symlink or directory.
    if (missingSegments.length === 0) {
      if (probeLstat.isSymbolicLink()) {
        throw new SandboxFsError(-32000, "Refusing to overwrite symbolic link");
      }
      if (!probeLstat.isFile()) {
        throw new SandboxFsError(-32000, "Target write path is not a regular file");
      }
    } else {
      // Deepest existing ancestor must resolve to a real directory inside the workspace.
      let ancStat: fs.Stats;
      try {
        ancStat = fs.statSync(probe);
      } catch {
        throw new SandboxFsError(-32000, "Parent path is not an accessible directory");
      }
      if (!ancStat.isDirectory()) {
        throw new SandboxFsError(-32000, "Parent path is not a directory");
      }
    }

    const realAncestor = fs.realpathSync(probe);
    if (!isPathInsideRoot(this.workspaceRootReal, realAncestor, true, this.platform)) {
      throw new SandboxFsError(-32000, "Path escapes active workspace boundary");
    }

    const canonicalTarget =
      missingSegments.length > 0 ? path.join(realAncestor, ...missingSegments) : realAncestor;
    if (!isPathInsideRoot(this.workspaceRootReal, canonicalTarget, false, this.platform)) {
      throw new SandboxFsError(-32000, "Path escapes active workspace boundary");
    }
    this.assertNotDenied(canonicalTarget, "write", lexicalRel);

    const relativePath = path.relative(this.workspaceRootReal, canonicalTarget).replace(/\\/g, "/");
    return {
      hostPath: canonicalTarget,
      relativePath,
      existed: missingSegments.length === 0,
    };
  }

  readExistingForDiff(rawPath: unknown): {
    hostPath: string;
    relativePath: string;
    existed: boolean;
    oldText?: string;
    sha256?: string;
  } {
    const target = this.resolveWritePath(rawPath);
    if (!target.existed) {
      return target;
    }
    const stat = fs.statSync(target.hostPath);
    if (stat.size > MAX_SANDBOX_FILE_BYTES) {
      throw new SandboxFsError(
        -32000,
        `Existing file exceeds safety size limit (${MAX_SANDBOX_FILE_BYTES} bytes)`,
      );
    }
    const buf = fs.readFileSync(target.hostPath);
    if (isProbablyBinary(buf)) {
      throw new SandboxFsError(-32000, "Refusing to overwrite binary file via fs/write_text_file");
    }
    return {
      ...target,
      oldText: buf.toString("utf8"),
      sha256: crypto.createHash("sha256").update(buf).digest("hex"),
    };
  }

  /**
   * Atomically writes validated UTF-8 text after re-checking workspace containment,
   * symlink safety, and optional pre-approval CAS state (closing TOCTOU windows).
   */
  commitWriteTextFile(
    rawPath: unknown,
    content: string,
    casOptions?: { expectedExisted?: boolean; expectedSha256?: string },
  ): { hostPath: string; relativePath: string } {
    if (typeof content !== "string") {
      throw new SandboxFsError(-32602, "fs/write_text_file content must be a string");
    }
    const contentBytes = Buffer.byteLength(content, "utf8");
    if (contentBytes > MAX_SANDBOX_FILE_BYTES) {
      throw new SandboxFsError(
        -32000,
        `Write payload exceeds safety size limit (${MAX_SANDBOX_FILE_BYTES} bytes)`,
      );
    }

    // Re-validate immediately before writing (TOCTOU defense).
    const target = this.resolveWritePath(rawPath);
    const parentDir = path.dirname(target.hostPath);
    fs.mkdirSync(parentDir, { recursive: true });

    // Confirm parent directory resolves strictly inside workspace root after creation.
    const realParent = fs.realpathSync(parentDir);
    if (!isPathInsideRoot(this.workspaceRootReal, realParent, true, this.platform)) {
      throw new SandboxFsError(-32000, "Parent directory escapes active workspace boundary");
    }
    const finalPath = path.join(realParent, path.basename(target.hostPath));
    this.assertNotDenied(finalPath, "write", target.relativePath);

    const finalLstat = lstatIfExists(finalPath);
    if (finalLstat) {
      if (finalLstat.isSymbolicLink() || !finalLstat.isFile()) {
        throw new SandboxFsError(-32000, "Refusing to overwrite symlink or non-file target");
      }
    }

    if (casOptions) {
      if (casOptions.expectedExisted === false && finalLstat !== null) {
        throw new SandboxFsError(-32000, "Target file changed while awaiting approval");
      }
      if (casOptions.expectedExisted === true) {
        if (finalLstat === null) {
          throw new SandboxFsError(-32000, "Target file changed while awaiting approval");
        }
        if (casOptions.expectedSha256) {
          if (finalLstat.size > MAX_SANDBOX_FILE_BYTES) {
            throw new SandboxFsError(-32000, "Target file changed while awaiting approval");
          }
          const currentBuf = fs.readFileSync(finalPath);
          const currentSha256 = crypto.createHash("sha256").update(currentBuf).digest("hex");
          if (currentSha256 !== casOptions.expectedSha256) {
            throw new SandboxFsError(-32000, "Target file changed while awaiting approval");
          }
        }
      }
    }

    const existingMode = finalLstat ? finalLstat.mode : undefined;
    const tmpPath = path.join(
      realParent,
      `.kiteon-write-${process.pid}-${crypto.randomBytes(6).toString("hex")}.tmp`,
    );
    try {
      fs.writeFileSync(tmpPath, content, { encoding: "utf8" });
      if (process.platform !== "win32" && existingMode !== undefined) {
        fs.chmodSync(tmpPath, existingMode & 0o7777);
      }
      fs.renameSync(tmpPath, finalPath);
    } catch (err) {
      try {
        if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
      } catch {
        // ignore cleanup errors
      }
      throw new SandboxFsError(
        -32000,
        `Failed to write file: ${err instanceof Error ? err.message : String(err)}`,
      );
    }

    return { hostPath: finalPath, relativePath: target.relativePath };
  }
}
