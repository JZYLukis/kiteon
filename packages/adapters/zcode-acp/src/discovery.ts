import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export interface ZCodeDiscoveryOptions {
  zcodeCliPath?: string;
  builtinProviderConfigFile?: string;
  providerConfigFile?: string;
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

function candidateCliPaths(platform: NodeJS.Platform, env: NodeJS.ProcessEnv): string[] {
  const home = os.homedir();
  if (platform === "win32") {
    const localAppData = env.LOCALAPPDATA ?? path.join(home, "AppData", "Local");
    const programFiles = env.ProgramFiles ?? "C:\\Program Files";
    return [
      path.join(localAppData, "Programs", "ZCode", "resources", "glm", "zcode.cjs"),
      path.join(programFiles, "ZCode", "resources", "glm", "zcode.cjs"),
    ];
  }
  if (platform === "darwin") {
    return [
      "/Applications/ZCode.app/Contents/Resources/glm/zcode.cjs",
      path.join(home, "Applications", "ZCode.app", "Contents", "Resources", "glm", "zcode.cjs"),
    ];
  }
  return [
    "/usr/lib/zcode/resources/glm/zcode.cjs",
    "/opt/ZCode/resources/glm/zcode.cjs",
    path.join(home, ".local", "share", "zcode", "resources", "glm", "zcode.cjs"),
  ];
}

function findSiblingBuiltinConfig(cliPath: string): string | undefined {
  const candidates = [
    path.resolve(path.dirname(cliPath), "..", "config", "provider", "zcode-builtin.json"),
    path.resolve(path.dirname(cliPath), "config", "provider", "zcode-builtin.json"),
    path.resolve(path.dirname(cliPath), "zcode-builtin.json"),
  ];
  for (const cand of candidates) {
    if (isExistingFile(cand)) return cand;
  }
  return undefined;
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

  let cliPath = options.zcodeCliPath?.trim() || env.ZCODE_CLI_PATH?.trim() || undefined;
  if (!cliPath) {
    for (const candidate of candidateCliPaths(platform, env)) {
      if (isExistingFile(candidate)) {
        cliPath = candidate;
        break;
      }
    }
  }
  if (!cliPath && platform === "win32") {
    const installDirs = options.windowsUninstallDirs
      ? options.windowsUninstallDirs()
      : (process.platform === "win32" ? queryWindowsUninstallInstallDirs(env) : []);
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

  let builtinConfig =
    options.builtinProviderConfigFile?.trim() ||
    env.ZCODE_BUILTIN_PROVIDER_CONFIG_FILE?.trim() ||
    undefined;

  if (!builtinConfig && cliPath) {
    builtinConfig = findSiblingBuiltinConfig(cliPath);
  }

  const providerConfig =
    options.providerConfigFile?.trim() || env.ZCODE_PROVIDER_CONFIG_FILE?.trim() || undefined;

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
