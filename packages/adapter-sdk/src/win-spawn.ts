import fs from "node:fs";
import path from "node:path";

export type ResolvedSpawnMode = "direct" | "node_shim" | "cmd_fallback";

export interface ResolvedSpawnTarget {
  command: string;
  args: string[];
  resolvedPath?: string;
  mode: ResolvedSpawnMode;
  windowsVerbatimArguments?: boolean;
}

export interface ResolveSpawnOptions {
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  nodeExecPath?: string;
}

const MAX_SHIM_BYTES = 16 * 1024;
const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
// Metacharacters interpreted by cmd.exe that could enable command injection, block grouping, or expansion.
const CMD_METACHARS_RE = /[\x00-\x1f\x7f&|<>^%!"`()\r\n]/;
const SAFE_NODE_FLAG_RE = /^--?[a-zA-Z0-9][a-zA-Z0-9._=/-]{0,127}$/;

function isExecutableFile(candidate: string, isWin: boolean): boolean {
  try {
    const stat = fs.statSync(candidate);
    if (!stat.isFile()) return false;
    if (!isWin) {
      fs.accessSync(candidate, fs.constants.X_OK);
    }
    return true;
  } catch {
    return false;
  }
}

/**
 * Safely resolves an executable on PATH/PATHEXT without spawning shells or running untrusted binaries.
 */
export function resolveCommandOnPath(
  command: string,
  env: NodeJS.ProcessEnv = process.env,
  platform: NodeJS.Platform = process.platform,
): string | undefined {
  const trimmed = command.trim();
  if (!trimmed) return undefined;

  const hasPathSep = trimmed.includes("/") || trimmed.includes("\\");
  const isWin = platform === "win32";
  const pathExts = isWin
    ? (env.PATHEXT || ".EXE;.CMD;.BAT;.COM")
        .split(";")
        .map((e) => e.trim())
        .filter(Boolean)
    : [""];
  const lowerPathExts = isWin ? pathExts.map((e) => e.toLowerCase()) : [];

  const tryBase = (base: string): string | undefined => {
    if (!isWin) {
      return isExecutableFile(base, false) ? path.resolve(base) : undefined;
    }
    const baseLower = base.toLowerCase();
    const alreadyHasPathExt = lowerPathExts.some((ext) => ext.length > 0 && baseLower.endsWith(ext));
    if (alreadyHasPathExt) {
      return isExecutableFile(base, true) ? path.resolve(base) : undefined;
    }
    // On Windows, probe PATHEXT (.EXE/.CMD/.BAT/.COM) BEFORE checking extensionless files
    // so npm/pnpm/yarn POSIX `#!/bin/sh` shims never shadow their sibling `.cmd` launcher,
    // and dotted basenames (e.g. `node.v20`) still resolve to `node.v20.cmd`.
    for (const ext of pathExts) {
      const lowerExt = ext.toLowerCase();
      const lowerHit = `${base}${lowerExt}`;
      if (isExecutableFile(lowerHit, true)) return path.resolve(lowerHit);
      if (lowerExt !== ext) {
        const origHit = `${base}${ext}`;
        if (isExecutableFile(origHit, true)) return path.resolve(origHit);
      }
    }
    if (path.extname(base) && isExecutableFile(base, true)) {
      return path.resolve(base);
    }
    return undefined;
  };

  if (hasPathSep) {
    return tryBase(trimmed);
  }

  const rawPath = env.PATH || env.Path || "";
  const dirs = rawPath.split(isWin ? ";" : ":").filter(Boolean);
  for (const dir of dirs) {
    const hit = tryBase(path.join(dir, trimmed));
    if (hit) return hit;
  }
  return undefined;
}

/**
 * Parses standard npm / pnpm / yarn / corepack Windows `.cmd` shims to extract
 * the underlying Node.js entrypoint script so adapters can invoke `node.exe <entry.js>`
 * directly with `shell: false` (zero `cmd.exe` shell exposure).
 */
export function parseWindowsNodeCmdShim(
  shimContent: string,
  shimFilePath: string,
  nodeExecPath: string = process.execPath,
): { nodeBinary: string; nodeFlags: string[]; scriptPath: string } | null {
  const shimDir = path.dirname(shimFilePath);
  const lines = shimContent.split(/\r?\n/);

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line || line.startsWith("@echo") || line.startsWith("REM ") || line.startsWith("::") || line.startsWith("@SET")) {
      continue;
    }

    const match = line.match(
      /(?:"%_prog%"|"%dp0%\\node\.exe"|"%~dp0\\?node\.exe"|node(?:\.exe)?)\s+((?:(?:--?[a-zA-Z0-9._=/-]+)\s+)*)"(?:%dp0%|%~dp0)\\?([^"\r\n]+\.(?:c|m)?js)"\s+%\*\s*$/i,
    );
    if (!match) continue;

    const rawFlags = (match[1] ?? "").trim();
    const relScript = (match[2] ?? "").trim();
    if (!relScript || CONTROL_CHARS_RE.test(relScript) || relScript.includes("%")) {
      continue;
    }

    const nodeFlags: string[] = [];
    if (rawFlags.length > 0) {
      let flagsSafe = true;
      for (const token of rawFlags.split(/\s+/)) {
        if (!SAFE_NODE_FLAG_RE.test(token)) {
          flagsSafe = false;
          break;
        }
        nodeFlags.push(token);
      }
      if (!flagsSafe) continue;
    }

    const normalizedRel = relScript.replace(/^[\\/]+/, "").replace(/\\/g, path.sep);
    const scriptPath = path.resolve(shimDir, normalizedRel);
    if (!fs.existsSync(scriptPath)) {
      continue;
    }

    const localNodeExe = path.join(shimDir, "node.exe");
    const nodeBinary = fs.existsSync(localNodeExe) ? localNodeExe : nodeExecPath;
    return { nodeBinary, nodeFlags, scriptPath };
  }

  return null;
}

function quoteForCmdExe(token: string): string {
  if (CMD_METACHARS_RE.test(token)) {
    throw new Error(
      `Refusing to launch non-Node Windows .cmd/.bat script with shell metacharacters in argument`,
    );
  }
  if (token.length === 0) return '""';
  if (/[\s,;=\t]/.test(token)) {
    if (token.endsWith("\\")) {
      throw new Error(
        `Refusing to launch non-Node Windows .cmd/.bat script with quoted trailing-backslash argument`,
      );
    }
    return `"${token}"`;
  }
  return token;
}

/**
 * Resolves a CLI command safely across POSIX and Windows.
 *
 * On Windows, Node.js (`shell: false`) cannot spawn `.cmd`/`.bat` npm shims directly
 * (throws EINVAL/ENOENT). This helper resolves the command on PATH and:
 *   1. For Node.js `.cmd` shims (npm/pnpm/yarn), invokes `node <entry.js> ...args` with `shell: false`.
 *   2. For non-Node `.cmd`/`.bat` scripts, rejects shell metacharacters and launches via
 *      `cmd.exe /d /s /c` with `windowsVerbatimArguments: true` (still `shell: false`).
 *   3. For native `.exe` binaries and all POSIX platforms, executes directly with `shell: false`.
 */
export function resolveSpawnTarget(
  command: string,
  args: readonly string[],
  options: ResolveSpawnOptions = {},
): ResolvedSpawnTarget {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;
  const nodeExecPath = options.nodeExecPath ?? process.execPath;

  const trimmed = command.trim();
  const resolved = resolveCommandOnPath(trimmed, env, platform);
  const effectiveCmd = resolved ?? trimmed;

  if (platform !== "win32") {
    return {
      command: effectiveCmd,
      args: [...args],
      ...(resolved ? { resolvedPath: resolved } : {}),
      mode: "direct",
    };
  }

  const isBatchScript = /\.(?:cmd|bat)$/i.test(effectiveCmd);
  if (!isBatchScript) {
    return {
      command: effectiveCmd,
      args: [...args],
      ...(resolved ? { resolvedPath: resolved } : {}),
      mode: "direct",
    };
  }

  // Preferred path: unwrap Node.js `.cmd` shim directly to `node <script> ...args`
  try {
    const stat = fs.statSync(effectiveCmd);
    if (stat.isFile() && stat.size > 0 && stat.size <= MAX_SHIM_BYTES) {
      const content = fs.readFileSync(effectiveCmd, "utf8");
      const parsed = parseWindowsNodeCmdShim(content, effectiveCmd, nodeExecPath);
      if (parsed) {
        return {
          command: parsed.nodeBinary,
          args: [...parsed.nodeFlags, parsed.scriptPath, ...args],
          ...(resolved ? { resolvedPath: resolved } : {}),
          mode: "node_shim",
        };
      }
    }
  } catch {
    // Fall through to guarded cmd.exe fallback if shim cannot be parsed as Node
  }

  // Guarded fallback for non-Node `.cmd`/`.bat` scripts: fail closed on metacharacters.
  if (CMD_METACHARS_RE.test(effectiveCmd)) {
    throw new Error(
      `Refusing to launch Windows .cmd/.bat path containing shell metacharacters: ${path.basename(effectiveCmd)}`,
    );
  }
  const cmdParts = [quoteForCmdExe(effectiveCmd), ...args.map(quoteForCmdExe)];
  const comspec = env.ComSpec || env.COMSPEC || "cmd.exe";
  // With `/s /c`, cmd.exe strips the outer pair of quotes around the command string.
  const cmdLine = `"${cmdParts.join(" ")}"`;
  return {
    command: comspec,
    args: ["/d", "/s", "/c", cmdLine],
    ...(resolved ? { resolvedPath: resolved } : {}),
    mode: "cmd_fallback",
    windowsVerbatimArguments: true,
  };
}
