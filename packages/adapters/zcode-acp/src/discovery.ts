import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export interface ZCodeDiscoveryOptions {
  zcodeCliPath?: string;
  builtinProviderConfigFile?: string;
  providerConfigFile?: string;
  zcodeDataDir?: string;
  surface?: "desktop" | "terminal";
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  /** Optional hook returning Windows install roots discovered from Uninstall registry (for testing). */
  windowsUninstallDirs?: () => string[];
}

export interface ZCodeLaunchSpec {
  command: string;
  args: string[];
  env: Record<string, string | undefined>;
  resolvedCliPath?: string;
  builtinProviderConfigFile?: string;
}

function isJsScriptPath(p: string): boolean {
  const lower = p.toLowerCase();
  return lower.endsWith(".cjs") || lower.endsWith(".js") || lower.endsWith(".mjs");
}

function isExistingFile(filePath: string): boolean {
  try {
    return fs.statSync(filePath).isFile();
  } catch {
    return false;
  }
}

function expandWindowsEnvVars(raw: string, env: NodeJS.ProcessEnv): string {
  if (!raw.includes("%")) return raw;
  const lowerMap = new Map<string, string>();
  for (const [k, v] of Object.entries(env)) {
    if (typeof v === "string") lowerMap.set(k.toLowerCase(), v);
  }
  return raw.replace(/%([^%]+)%/g, (full, name: string) => {
    const val = lowerMap.get(name.toLowerCase());
    return val !== undefined ? val : full;
  });
}

function unquoteWindowsValue(raw: string): string {
  const trimmed = raw.trim();
  if (trimmed.startsWith('"')) {
    const closing = trimmed.indexOf('"', 1);
    if (closing > 1) return trimmed.slice(1, closing).trim();
    return trimmed.slice(1).trim();
  }
  return trimmed;
}

function extractDirFromExecutableValue(raw: string, isIcon = false): string | undefined {
  const trimmed = raw.trim();
  if (!trimmed) return undefined;
  let exePath: string;
  if (trimmed.startsWith('"')) {
    exePath = unquoteWindowsValue(trimmed);
  } else {
    const withoutIconIdx = trimmed.replace(/,\s*-?\d+\s*$/, "").trim();
    if (isIcon) {
      exePath = withoutIconIdx;
    } else {
      // Prefer terminating at a known executable extension so unquoted folder names
      // containing `" -"` (e.g. `D:\Apps - Dev\ZCode\Uninstall.exe /S`) stay intact.
      const extMatch = /^(.*?\.(?:exe|cmd|bat|msi|com|lnk))(?:\s|$)/i.exec(withoutIconIdx);
      if (extMatch) {
        exePath = extMatch[1]!.trim();
      } else {
        const switchIdx = withoutIconIdx.search(/\s+(?:\/[A-Za-z0-9?]|--?[A-Za-z])/);
        exePath = (switchIdx > 0 ? withoutIconIdx.slice(0, switchIdx) : withoutIconIdx).trim();
      }
    }
  }
  if (!exePath) return undefined;
  const dir = path.win32.dirname(exePath);
  return dir && dir !== "." && dir !== exePath ? dir : undefined;
}

function normalizeCandidateInstallDir(dir: string): string {
  const trimmed = dir.trim();
  if (!trimmed) return "";
  const stripped = trimmed.replace(/[\\/]+$/, "");
  // Preserve trailing backslash on bare Windows drive roots (`D:\` instead of drive-relative `D:`)
  if (/^[A-Za-z]:$/.test(stripped)) {
    return `${stripped}\\`;
  }
  return stripped;
}

/**
 * Parses `reg query` stdout from Windows Uninstall registry entries and extracts
 * deduplicated candidate install directories (`InstallLocation`, `UninstallString`,
 * `DisplayIcon`) without relying on any hardcoded drive letters or user paths.
 */
export function parseWindowsUninstallRegistryOutput(
  regOutput: string,
  env: NodeJS.ProcessEnv = process.env,
): string[] {
  const dirs: string[] = [];
  const seen = new Set<string>();
  const addDir = (dir: string | undefined) => {
    if (!dir) return;
    const cleaned = normalizeCandidateInstallDir(dir);
    if (!cleaned) return;
    const key = cleaned.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    dirs.push(cleaned);
  };

  for (const rawLine of regOutput.split(/\r?\n/)) {
    const match = /^\s*(InstallLocation|UninstallString|DisplayIcon)\s+(REG_(?:SZ|EXPAND_SZ))\s+(.+?)\s*$/i.exec(rawLine);
    if (!match) continue;
    const field = match[1]!.toLowerCase();
    const regType = match[2]!.toUpperCase();
    const rawVal = match[3]!;
    const val = regType === "REG_EXPAND_SZ" ? expandWindowsEnvVars(rawVal, env) : rawVal;
    if (field === "installlocation") {
      addDir(unquoteWindowsValue(val));
    } else {
      addDir(extractDirFromExecutableValue(val, field === "displayicon"));
    }
  }
  return dirs;
}

const WINDOWS_UNINSTALL_HIVES = [
  "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall",
  "HKLM\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall",
  "HKLM\\Software\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall",
] as const;

function queryWindowsUninstallInstallDirs(env: NodeJS.ProcessEnv): string[] {
  const dirs: string[] = [];
  const seen = new Set<string>();
  const subkeys: string[] = [];
  const seenSubkeys = new Set<string>();

  for (const hive of WINDOWS_UNINSTALL_HIVES) {
    let searchOut = "";
    try {
      searchOut = execFileSync("reg", ["query", hive, "/s", "/f", "ZCode", "/d"], {
        encoding: "utf8",
        timeout: 2500,
        windowsHide: true,
        stdio: ["ignore", "pipe", "ignore"],
      });
    } catch {
      continue;
    }
    for (const rawLine of searchOut.split(/\r?\n/)) {
      const line = rawLine.trim();
      if (!line || !/^HKEY_/i.test(line)) continue;
      const lower = line.toLowerCase();
      if (seenSubkeys.has(lower)) continue;
      seenSubkeys.add(lower);
      subkeys.push(line);
      if (subkeys.length >= 8) break;
    }
    if (subkeys.length >= 8) break;
  }

  for (const subkey of subkeys) {
    let keyOut = "";
    try {
      keyOut = execFileSync("reg", ["query", subkey], {
        encoding: "utf8",
        timeout: 2000,
        windowsHide: true,
        stdio: ["ignore", "pipe", "ignore"],
      });
    } catch {
      continue;
    }
    for (const dir of parseWindowsUninstallRegistryOutput(keyOut, env)) {
      const lower = dir.toLowerCase();
      if (seen.has(lower)) continue;
      seen.add(lower);
      dirs.push(dir);
    }
  }
  return dirs;
}

function getEnvVar(
  env: NodeJS.ProcessEnv,
  name: string,
  platform: NodeJS.Platform,
): string | undefined {
  const direct = env[name];
  if (typeof direct === "string") return direct;
  if (platform === "win32") {
    const target = name.toLowerCase();
    for (const [k, v] of Object.entries(env)) {
      if (typeof v === "string" && k.toLowerCase() === target) {
        return v;
      }
    }
  }
  return undefined;
}

function isIsolatedEnvOption(options: ZCodeDiscoveryOptions): boolean {
  return options.env !== undefined && options.env !== process.env;
}

function resolveHomeDir(
  options: ZCodeDiscoveryOptions,
  platform: NodeJS.Platform,
  env: NodeJS.ProcessEnv,
): string | undefined {
  const userProfile = getEnvVar(env, "USERPROFILE", platform)?.trim();
  const home = getEnvVar(env, "HOME", platform)?.trim();
  if (platform === "win32") {
    if (userProfile) return userProfile;
    if (home) return home;
  } else {
    if (home) return home;
    if (userProfile) return userProfile;
  }
  return isIsolatedEnvOption(options) ? undefined : os.homedir();
}

function candidateCliPaths(
  options: ZCodeDiscoveryOptions,
  platform: NodeJS.Platform,
  env: NodeJS.ProcessEnv,
): string[] {
  const home = resolveHomeDir(options, platform, env);
  const isolated = isIsolatedEnvOption(options);
  const candidates: string[] = [];
  if (platform === "win32") {
    const localAppData =
      getEnvVar(env, "LOCALAPPDATA", platform)?.trim() ||
      (home ? path.join(home, "AppData", "Local") : undefined);
    const programFiles =
      getEnvVar(env, "ProgramFiles", platform)?.trim() || (isolated ? undefined : "C:\\Program Files");
    if (localAppData) {
      candidates.push(path.join(localAppData, "Programs", "ZCode", "resources", "glm", "zcode.cjs"));
    }
    if (programFiles) {
      candidates.push(path.join(programFiles, "ZCode", "resources", "glm", "zcode.cjs"));
    }
    return candidates;
  }
  if (platform === "darwin") {
    if (!isolated) {
      candidates.push("/Applications/ZCode.app/Contents/Resources/glm/zcode.cjs");
    }
    if (home) {
      candidates.push(path.join(home, "Applications", "ZCode.app", "Contents", "Resources", "glm", "zcode.cjs"));
    }
    return candidates;
  }
  if (!isolated) {
    candidates.push(
      "/usr/lib/zcode/resources/glm/zcode.cjs",
      "/opt/ZCode/resources/glm/zcode.cjs",
    );
  }
  if (home) {
    candidates.push(path.join(home, ".local", "share", "zcode", "resources", "glm", "zcode.cjs"));
  }
  return candidates;
}

const MAX_RUNTIME_SCAN_DEPTH = 4;
const MAX_RUNTIME_SCAN_DIRS = 128;
const MAX_RUNTIME_FILES_INSPECTED = 64;
const MAX_RUNTIME_CANDIDATES = 32;
const MAX_SUBTREE_SCAN_DIRS = 32;
const MAX_SUBTREE_VALID_CANDIDATES = 8;
const MAX_BUILTIN_CONFIG_BYTES = 10 * 1024 * 1024;
const PLATFORM_DIR_PREFIX_RE = /^(windows|win32|win64|win|darwin|macos|osx|linux)(?:[-_]|$)/i;

interface BuiltinConfigCandidate {
  filePath: string;
  source: "bundled" | "runtime";
  revision: number;
  schemaVersion?: number;
  mtimeMs: number;
}

function findSiblingBuiltinConfigFromDir(baseDir: string): string | undefined {
  const candidates = [
    path.resolve(baseDir, "..", "config", "provider", "zcode-builtin.json"),
    path.resolve(baseDir, "config", "provider", "zcode-builtin.json"),
    path.resolve(baseDir, "zcode-builtin.json"),
  ];
  for (const cand of candidates) {
    if (isExistingFile(cand)) return cand;
  }
  return undefined;
}

function findSiblingBuiltinConfig(cliPath: string): string | undefined {
  const direct = findSiblingBuiltinConfigFromDir(path.dirname(cliPath));
  if (direct) return direct;
  try {
    const resolved = fs.realpathSync(cliPath);
    if (resolved !== cliPath) {
      return findSiblingBuiltinConfigFromDir(path.dirname(resolved));
    }
  } catch {
    // Non-existent or non-resolvable CLI path; fall through cleanly
  }
  return undefined;
}

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function classifyPlatformDir(
  dirName: string,
  platform: NodeJS.Platform,
): "match" | "generic" | "mismatch" {
  const match = PLATFORM_DIR_PREFIX_RE.exec(dirName);
  if (!match) return "generic";
  const prefix = match[1]!.toLowerCase();
  if (platform === "win32") {
    return prefix === "windows" || prefix === "win32" || prefix === "win64" || prefix === "win"
      ? "match"
      : "mismatch";
  }
  if (platform === "darwin") {
    return prefix === "darwin" || prefix === "macos" || prefix === "osx" ? "match" : "mismatch";
  }
  if (platform === "linux") {
    return prefix === "linux" ? "match" : "mismatch";
  }
  return prefix === platform.toLowerCase() ? "match" : "mismatch";
}

function compareNamesDesc(a: string, b: string): number {
  const tokensA = a.match(/\d+|\D+/g) ?? [a];
  const tokensB = b.match(/\d+|\D+/g) ?? [b];
  const len = Math.min(tokensA.length, tokensB.length);
  for (let i = 0; i < len; i += 1) {
    const ta = tokensA[i]!;
    const tb = tokensB[i]!;
    if (ta === tb) continue;
    const isNumA = /^\d+$/.test(ta);
    const isNumB = /^\d+$/.test(tb);
    if (isNumA && isNumB) {
      const na = Number(ta);
      const nb = Number(tb);
      if (na !== nb) return nb - na;
    }
    return ta < tb ? 1 : -1;
  }
  if (tokensA.length !== tokensB.length) return tokensB.length - tokensA.length;
  return a < b ? 1 : a > b ? -1 : 0;
}

function resolveIfRelativePath(p: string): string {
  if (path.isAbsolute(p) || p.startsWith("/")) return p;
  return path.resolve(p);
}

export function resolveZCodeDataDir(
  options: ZCodeDiscoveryOptions = {},
  platform: NodeJS.Platform = options.platform ?? process.platform,
  env: NodeJS.ProcessEnv = options.env ?? process.env,
): string | undefined {
  const explicit = options.zcodeDataDir?.trim() || getEnvVar(env, "ZCODE_DATA_DIR", platform)?.trim();
  if (explicit) return resolveIfRelativePath(explicit);
  const home = resolveHomeDir(options, platform, env);
  return home ? path.join(resolveIfRelativePath(home), ".zcode") : undefined;
}

function readBuiltinConfigCandidate(
  filePath: string,
  source: "bundled" | "runtime",
): BuiltinConfigCandidate | undefined {
  let stat: fs.Stats;
  try {
    // Package managers (Homebrew/Nix/pnpm) legitimately symlink bundled files, whereas
    // untrusted runtime cache entries must never be followed across symlinks.
    stat = source === "bundled" ? fs.statSync(filePath) : fs.lstatSync(filePath);
  } catch {
    return undefined;
  }
  if ((source === "runtime" && stat.isSymbolicLink()) || !stat.isFile()) return undefined;
  if (stat.size <= 0 || stat.size > MAX_BUILTIN_CONFIG_BYTES) return undefined;
  let parsed: unknown;
  try {
    parsed = JSON.parse(fs.readFileSync(filePath, "utf8"));
  } catch {
    return undefined;
  }
  if (!isPlainRecord(parsed)) return undefined;
  const revision = parsed.revision;
  if (typeof revision !== "number" || !Number.isInteger(revision) || revision < 0) {
    return undefined;
  }
  if (source === "runtime" && revision < 1) {
    return undefined;
  }
  let schemaVersion: number | undefined;
  if (parsed.schemaVersion !== undefined) {
    if (
      typeof parsed.schemaVersion !== "number" ||
      !Number.isInteger(parsed.schemaVersion) ||
      parsed.schemaVersion < 1
    ) {
      return undefined;
    }
    schemaVersion = parsed.schemaVersion;
  }
  if (!isPlainRecord(parsed.config)) return undefined;
  return {
    filePath: path.resolve(filePath),
    source,
    revision,
    ...(schemaVersion !== undefined ? { schemaVersion } : {}),
    mtimeMs: stat.mtimeMs,
  };
}

function resolveSafeRuntimeProviderRoot(dataDir: string): string | undefined {
  let cur = path.resolve(dataDir);
  for (const segment of ["v2", "runtime", "provider"]) {
    cur = path.join(cur, segment);
    let stat: fs.Stats;
    try {
      stat = fs.lstatSync(cur);
    } catch {
      return undefined;
    }
    if (stat.isSymbolicLink() || !stat.isDirectory()) return undefined;
  }
  return cur;
}

function findRuntimeBuiltinCandidates(
  dataDir: string,
  platform: NodeJS.Platform,
  expectedSchemaVersion: number | undefined,
): BuiltinConfigCandidate[] {
  const runtimeRoot = resolveSafeRuntimeProviderRoot(dataDir);
  if (!runtimeRoot) return [];

  const validCandidates: BuiltinConfigCandidate[] = [];
  let totalVisitedDirs = 0;
  let totalFilesInspected = 0;

  const inspectBuiltinFile = (filePath: string): boolean => {
    if (
      totalFilesInspected >= MAX_RUNTIME_FILES_INSPECTED ||
      validCandidates.length >= MAX_RUNTIME_CANDIDATES
    ) {
      return false;
    }
    totalFilesInspected += 1;
    const parsed = readBuiltinConfigCandidate(filePath, "runtime");
    if (!parsed) return false;
    if (expectedSchemaVersion !== undefined) {
      if (parsed.schemaVersion !== expectedSchemaVersion) return false;
    } else if (parsed.schemaVersion !== undefined && parsed.schemaVersion !== 1) {
      return false;
    }
    validCandidates.push(parsed);
    return true;
  };

  const readDirClassified = (dir: string): { files: string[]; dirs: string[] } => {
    let entries: fs.Dirent[];
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return { files: [], dirs: [] };
    }
    const files: string[] = [];
    const dirs: string[] = [];
    for (const entry of entries) {
      if (entry.isSymbolicLink()) continue;
      const fullPath = path.join(dir, entry.name);
      let isFile = entry.isFile();
      let isDir = entry.isDirectory();
      // Fallback for Linux filesystems returning DT_UNKNOWN
      if (!isFile && !isDir) {
        try {
          const st = fs.lstatSync(fullPath);
          if (st.isSymbolicLink()) continue;
          isFile = st.isFile();
          isDir = st.isDirectory();
        } catch {
          continue;
        }
      }
      if (isFile) {
        if (entry.name.toLowerCase() === "zcode-builtin.json") {
          files.push(fullPath);
        }
      } else if (isDir) {
        dirs.push(entry.name);
      }
    }
    return { files, dirs };
  };

  // Depth 0: inspect any root-level file, then prioritize platform-matching subtrees
  // before generic subtrees, giving each subtree its own fair DFS budget so a large
  // version history under one directory cannot starve sibling platform directories.
  totalVisitedDirs += 1;
  const rootEntries = readDirClassified(runtimeRoot);
  for (const filePath of rootEntries.files) {
    inspectBuiltinFile(filePath);
  }

  const matchedTopDirs: string[] = [];
  const genericTopDirs: string[] = [];
  for (const dirName of rootEntries.dirs) {
    const kind = classifyPlatformDir(dirName, platform);
    if (kind === "match") matchedTopDirs.push(dirName);
    else if (kind === "generic") genericTopDirs.push(dirName);
  }
  matchedTopDirs.sort(compareNamesDesc);
  genericTopDirs.sort(compareNamesDesc);

  for (const topDirName of [...matchedTopDirs, ...genericTopDirs]) {
    if (
      totalVisitedDirs >= MAX_RUNTIME_SCAN_DIRS ||
      totalFilesInspected >= MAX_RUNTIME_FILES_INSPECTED ||
      validCandidates.length >= MAX_RUNTIME_CANDIDATES
    ) {
      break;
    }
    const stack: Array<{ dir: string; depth: number }> = [
      { dir: path.join(runtimeRoot, topDirName), depth: 1 },
    ];
    let subtreeVisitedDirs = 0;
    let subtreeValid = 0;

    while (
      stack.length > 0 &&
      subtreeVisitedDirs < MAX_SUBTREE_SCAN_DIRS &&
      subtreeValid < MAX_SUBTREE_VALID_CANDIDATES &&
      totalVisitedDirs < MAX_RUNTIME_SCAN_DIRS &&
      totalFilesInspected < MAX_RUNTIME_FILES_INSPECTED &&
      validCandidates.length < MAX_RUNTIME_CANDIDATES
    ) {
      const current = stack.pop()!;
      subtreeVisitedDirs += 1;
      totalVisitedDirs += 1;
      const { files, dirs } = readDirClassified(current.dir);

      for (const filePath of files) {
        if (subtreeValid >= MAX_SUBTREE_VALID_CANDIDATES) break;
        if (inspectBuiltinFile(filePath)) {
          subtreeValid += 1;
        }
      }

      if (current.depth < MAX_RUNTIME_SCAN_DEPTH) {
        dirs.sort(compareNamesDesc);
        for (let i = dirs.length - 1; i >= 0; i -= 1) {
          stack.push({ dir: path.join(current.dir, dirs[i]!), depth: current.depth + 1 });
        }
      }
    }
  }
  return validCandidates;
}

/**
 * Selects the newest valid `zcode-builtin.json` across the bundled CLI sibling
 * and ZCode's auto-refreshed runtime catalog (`~/.zcode/v2/runtime/provider`),
 * preferring higher numeric `revision` and breaking ties in favor of the
 * bundled file (or newer `mtimeMs` among runtime caches).
 */
function findBestBuiltinConfig(
  cliPath: string | undefined,
  options: ZCodeDiscoveryOptions,
  platform: NodeJS.Platform,
  env: NodeJS.ProcessEnv,
): string | undefined {
  const bundledPath = cliPath ? findSiblingBuiltinConfig(cliPath) : undefined;
  const candidates: BuiltinConfigCandidate[] = [];

  const parsedBundled = bundledPath ? readBuiltinConfigCandidate(bundledPath, "bundled") : undefined;
  if (parsedBundled) candidates.push(parsedBundled);

  const dataDir = resolveZCodeDataDir(options, platform, env);
  if (dataDir) {
    candidates.push(...findRuntimeBuiltinCandidates(dataDir, platform, parsedBundled?.schemaVersion));
  }

  if (candidates.length === 0) {
    return bundledPath;
  }

  candidates.sort((a, b) => {
    if (b.revision !== a.revision) return b.revision - a.revision;
    if (a.source !== b.source) return a.source === "bundled" ? -1 : 1;
    if (b.mtimeMs !== a.mtimeMs) return b.mtimeMs - a.mtimeMs;
    return a.filePath < b.filePath ? -1 : a.filePath > b.filePath ? 1 : 0;
  });

  return candidates[0]!.filePath;
}

/**
 * Resolves the local `zcode app-server` launch command and required provider
 * configuration environment variables using explicit flags, environment
 * variables, standard OS install conventions, Windows Uninstall registry
 * metadata (for non-default install drives), or PATH fallback.
 */
export function resolveZCodeLaunchSpec(options: ZCodeDiscoveryOptions = {}): ZCodeLaunchSpec {
  const platform = options.platform ?? process.platform;
  const env = options.env ?? process.env;
  const surface = options.surface ?? "desktop";

  const rawCliPath =
    options.zcodeCliPath?.trim() || getEnvVar(env, "ZCODE_CLI_PATH", platform)?.trim() || undefined;
  let cliPath =
    rawCliPath && (rawCliPath.includes("/") || rawCliPath.includes("\\"))
      ? resolveIfRelativePath(rawCliPath)
      : rawCliPath;
  if (!cliPath) {
    for (const candidate of candidateCliPaths(options, platform, env)) {
      if (isExistingFile(candidate)) {
        cliPath = candidate;
        break;
      }
    }
  }
  if (!cliPath && platform === "win32") {
    const installDirs = options.windowsUninstallDirs
      ? options.windowsUninstallDirs()
      : process.platform === "win32" && !isIsolatedEnvOption(options)
        ? queryWindowsUninstallInstallDirs(env)
        : [];
    for (const rawDir of installDirs) {
      const dir = normalizeCandidateInstallDir(expandWindowsEnvVars(rawDir, env));
      if (!dir) continue;
      for (const candidate of [
        path.join(dir, "resources", "glm", "zcode.cjs"),
        path.join(dir, "zcode.cjs"),
      ]) {
        if (isExistingFile(candidate)) {
          cliPath = candidate;
          break;
        }
      }
      if (cliPath) break;
    }
  }

  const rawBuiltinOverride =
    options.builtinProviderConfigFile?.trim() ||
    getEnvVar(env, "ZCODE_BUILTIN_PROVIDER_CONFIG_FILE", platform)?.trim() ||
    undefined;
  let builtinConfig = rawBuiltinOverride ? resolveIfRelativePath(rawBuiltinOverride) : undefined;

  if (!builtinConfig) {
    builtinConfig = findBestBuiltinConfig(cliPath, options, platform, env);
  }

  const rawProviderConfig =
    options.providerConfigFile?.trim() ||
    getEnvVar(env, "ZCODE_PROVIDER_CONFIG_FILE", platform)?.trim() ||
    undefined;
  const providerConfig = rawProviderConfig ? resolveIfRelativePath(rawProviderConfig) : undefined;

  const childEnv: Record<string, string | undefined> = {};
  if (builtinConfig) {
    childEnv.ZCODE_BUILTIN_PROVIDER_CONFIG_FILE = builtinConfig;
  }
  if (providerConfig) {
    childEnv.ZCODE_PROVIDER_CONFIG_FILE = providerConfig;
  }

  const appServerArgs = ["app-server", "--surface", surface];
  if (cliPath && isJsScriptPath(cliPath)) {
    return {
      command: process.execPath,
      args: [cliPath, ...appServerArgs],
      env: childEnv,
      resolvedCliPath: cliPath,
      builtinProviderConfigFile: builtinConfig,
    };
  }

  return {
    command: cliPath || "zcode",
    args: appServerArgs,
    env: childEnv,
    resolvedCliPath: cliPath,
    builtinProviderConfigFile: builtinConfig,
  };
}
