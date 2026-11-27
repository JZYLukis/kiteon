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
    if (fs.existsSync(cand)) return cand;
  }
  return undefined;
}

/**
 * Resolves the local `zcode app-server` launch command and required provider
 * configuration environment variables using explicit flags, environment
 * variables, standard OS install conventions, or PATH fallback.
 */
export function resolveZCodeLaunchSpec(options: ZCodeDiscoveryOptions = {}): ZCodeLaunchSpec {
  const platform = options.platform ?? process.platform;
  const env = options.env ?? process.env;
  const surface = options.surface ?? "desktop";

  let cliPath = options.zcodeCliPath?.trim() || env.ZCODE_CLI_PATH?.trim() || undefined;
  if (!cliPath) {
    for (const candidate of candidateCliPaths(platform, env)) {
      if (fs.existsSync(candidate)) {
        cliPath = candidate;
        break;
      }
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
