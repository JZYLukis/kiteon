import fs from "node:fs";
import path from "node:path";
import {
  ExternalBridgePackageConfig,
  validateExternalBridgePackageConfig,
} from "@kiteon/bridge-sdk";
import { assertStrictWebSocketUrl } from "@kiteon/protocol";
import {
  assertStrictHttpUrl,
  DaemonBackendKind,
  DEFAULT_OPENCODE_URL,
  DEFAULT_PASEO_DAEMON_URL,
  DEFAULT_QWEN_SERVER_URL,
  SUPPORTED_DAEMON_BACKENDS,
} from "../cli-args.js";
import { DEFAULT_AGY_ENGINE } from "../core/daemon-core.js";
import { writeJsonAtomic } from "../store/event-journal.js";
import { isLoopbackHostname } from "./managed-servers.js";

export type SecretSource = "cli" | "env" | "config" | "none";
export type ConsoleLanguage = "en" | "zh";

export interface CustomAcpEngineConfig {
  id: string;
  name: string;
  command: string;
  args: string[];
  presetId?: string;
}

export interface AcpEnginePresetDefinition {
  presetId: string;
  id: string;
  name: string;
  command: string;
  args: string[];
  summaryEn: string;
  summaryZh: string;
}

/**
 * Optional community/standard stdio ACP CLI presets.
 * Explicitly distinguished in UI & capability cards from Gate-0 verified built-in engines (`agy`, `zcode`).
 */
export const ACP_ENGINE_PRESETS: readonly AcpEnginePresetDefinition[] = [
  {
    presetId: "claude-agent-acp",
    id: "claude-acp",
    name: "Claude Agent ACP",
    command: "claude-agent-acp",
    args: [],
    summaryEn: "Standard stdio ACP adapter for Claude Code (community / custom preset)",
    summaryZh: "Claude Code 的标准 stdio ACP 适配器（社区 / 自定义预设）",
  },
  {
    presetId: "codex-acp",
    id: "codex-acp",
    name: "Codex ACP",
    command: "codex-acp",
    args: [],
    summaryEn: "Standard stdio ACP adapter for Codex CLI (community / custom preset)",
    summaryZh: "Codex CLI 的标准 stdio ACP 适配器（社区 / 自定义预设）",
  },
  {
    presetId: "opencode-acp",
    id: "opencode",
    name: "OpenCode ACP",
    command: "opencode",
    args: ["acp"],
    summaryEn: "Built-in stdio ACP mode of OpenCode CLI (community / custom preset)",
    summaryZh: "OpenCode CLI 内置标准 stdio ACP 模式（社区 / 自定义预设）",
  },
  {
    presetId: "qwen-code",
    id: "qwen-acp",
    name: "Qwen Code ACP",
    command: "qwen",
    args: ["--acp"],
    summaryEn: "Official Apache-2.0 Qwen Code CLI stdio ACP mode (qwen --acp)",
    summaryZh: "阿里通义千问 Qwen Code CLI 官方标准 stdio ACP 模式（qwen --acp）",
  },
  {
    presetId: "kimi-code",
    id: "kimi-acp",
    name: "Kimi Code ACP",
    command: "kimi",
    args: ["acp"],
    summaryEn: "Official Moonshot AI Kimi Code CLI stdio ACP mode (kimi acp)",
    summaryZh: "月之暗面 Kimi Code CLI 官方标准 stdio ACP 模式（kimi acp）",
  },
  {
    presetId: "qoder-cli",
    id: "qoder-acp",
    name: "Qoder CLI ACP",
    command: "qodercli",
    args: ["--acp"],
    summaryEn: "Official Qoder CLI stdio ACP mode (qodercli --acp)",
    summaryZh: "阿里 Qoder CLI 官方标准 stdio ACP 模式（qodercli --acp）",
  },
  {
    presetId: "codebuddy",
    id: "codebuddy-acp",
    name: "CodeBuddy ACP",
    command: "codebuddy",
    args: ["--acp"],
    summaryEn: "Official Tencent CodeBuddy Code CLI stdio ACP mode (codebuddy --acp)",
    summaryZh: "腾讯 CodeBuddy Code CLI 官方标准 stdio ACP 模式（codebuddy --acp）",
  },
  {
    presetId: "iflow-cli",
    id: "iflow-acp",
    name: "iFlow CLI ACP",
    command: "iflow",
    args: ["--experimental-acp"],
    summaryEn: "Official iFlow CLI stdio ACP mode (iflow --experimental-acp)",
    summaryZh: "心流 iFlow CLI 官方 stdio ACP 模式（iflow --experimental-acp）",
  },
  {
    presetId: "trae-cli",
    id: "trae-acp",
    name: "Trae CLI ACP",
    command: "traecli",
    args: ["acp", "serve"],
    summaryEn: "Official ByteDance Trae CLI stdio ACP mode (traecli acp serve)",
    summaryZh: "字节跳动 Trae CLI 官方标准 stdio ACP 模式（traecli acp serve）",
  },
  {
    presetId: "dsh-acp",
    id: "dsh-acp",
    name: "DeepSeek Harness (DSH ACP)",
    command: "dsh",
    args: ["--profile", "acp"],
    summaryEn: "Official MIT DeepSeek Harness stdio ACP mode (dsh --profile acp)",
    summaryZh: "DeepSeek Harness 官方 MIT 标准 stdio ACP 模式（dsh --profile acp）",
  },
] as const;

export interface DaemonHostConfig {
  version: 1;
  daemonName: string;
  backend: DaemonBackendKind;
  enabledBackends: DaemonBackendKind[];
  paseo: {
    url: string;
    allowInsecureRemote: boolean;
    password?: string;
  };
  opencode: {
    url: string;
    username?: string;
    allowInsecureRemote: boolean;
    password?: string;
    managed?: boolean;
  };
  qwen: {
    url: string;
    allowInsecureRemote: boolean;
    token?: string;
    managed?: boolean;
  };
  orca: {
    url?: string;
    allowInsecureRemote: boolean;
  };
  acp: {
    agyCommand: string;
    enableAgy: boolean;
    enableZcode: boolean;
    zcodeAcpBin?: string;
    zcodeCli?: string;
    zcodeBuiltinConfig?: string;
    customEngines: CustomAcpEngineConfig[];
    defaultEngineId?: string;
  };
  externalBridges: ExternalBridgePackageConfig[];
  relay: {
    enabled: boolean;
    baseUrl?: string;
    accessToken?: string;
  };
  network: {
    explicitUrl?: string;
    ttlSeconds: number;
  };
  ui: {
    language: ConsoleLanguage;
  };
}

export interface SecretStatusView {
  configured: boolean;
  source: SecretSource;
  hasSavedConfigSecret: boolean;
  hasEnvSecret: boolean;
}

export interface PublicExternalBridgeConfig {
  connectorId: string;
  packageName: string;
  enabled: boolean;
  exportName?: string;
  displayName?: string;
  url?: string;
  allowInsecureRemote: boolean;
  secretEnvVar?: string;
  secretStatus: SecretStatusView;
  options?: Record<string, string | number | boolean>;
}

export interface PublicDaemonHostConfig {
  version: 1;
  daemonName: string;
  backend: DaemonBackendKind;
  enabledBackends: DaemonBackendKind[];
  paseo: {
    url: string;
    allowInsecureRemote: boolean;
    passwordStatus: SecretStatusView;
  };
  opencode: {
    url: string;
    username?: string;
    allowInsecureRemote: boolean;
    managed: boolean;
    passwordStatus: SecretStatusView;
  };
  qwen: {
    url: string;
    allowInsecureRemote: boolean;
    managed: boolean;
    tokenStatus: SecretStatusView;
  };
  orca: {
    url?: string;
    allowInsecureRemote: boolean;
  };
  acp: {
    agyCommand: string;
    enableAgy: boolean;
    enableZcode: boolean;
    zcodeAcpBin?: string;
    zcodeCli?: string;
    zcodeBuiltinConfig?: string;
    customEngines: CustomAcpEngineConfig[];
    defaultEngineId?: string;
  };
  externalBridges: PublicExternalBridgeConfig[];
  relay: {
    enabled: boolean;
    baseUrl?: string;
    tokenStatus: SecretStatusView;
  };
  network: {
    explicitUrl?: string;
    ttlSeconds: number;
  };
  ui: {
    language: ConsoleLanguage;
  };
}

export interface SecretPatch {
  mode: "keep" | "clear" | "set";
  value?: string;
}

export interface DaemonHostConfigPatch {
  daemonName?: string;
  backend?: DaemonBackendKind;
  enabledBackends?: DaemonBackendKind[];
  paseo?: {
    url?: string;
    allowInsecureRemote?: boolean;
    passwordPatch?: SecretPatch;
  };
  opencode?: {
    url?: string;
    username?: string | null;
    allowInsecureRemote?: boolean;
    managed?: boolean;
    passwordPatch?: SecretPatch;
  };
  qwen?: {
    url?: string;
    allowInsecureRemote?: boolean;
    managed?: boolean;
    tokenPatch?: SecretPatch;
  };
  orca?: {
    url?: string | null;
    allowInsecureRemote?: boolean;
  };
  acp?: {
    agyCommand?: string;
    enableAgy?: boolean;
    enableZcode?: boolean;
    zcodeAcpBin?: string | null;
    zcodeCli?: string | null;
    zcodeBuiltinConfig?: string | null;
    customEngines?: CustomAcpEngineConfig[];
    defaultEngineId?: string | null;
  };
  externalBridges?: ExternalBridgePackageConfig[];
  relay?: {
    enabled?: boolean;
    baseUrl?: string | null;
    tokenPatch?: SecretPatch;
  };
  network?: {
    explicitUrl?: string | null;
    ttlSeconds?: number;
  };
  ui?: {
    language?: ConsoleLanguage;
  };
}

export interface EffectiveSecrets {
  relayToken?: string;
  relayTokenSource: SecretSource;
  paseoPassword?: string;
  paseoPasswordSource: SecretSource;
  opencodePassword?: string;
  opencodePasswordSource: SecretSource;
  qwenToken?: string;
  qwenTokenSource: SecretSource;
}

const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const ENGINE_ID_RE = /^[a-z0-9][a-z0-9_-]{0,31}$/;
const RESERVED_BUILTIN_ENGINE_IDS = new Set(["agy", "zcode"]);
const MAX_CUSTOM_ENGINES = 16;
const MAX_EXTERNAL_BRIDGES = 16;
const MAX_ENGINE_ARGS = 24;

export function createDefaultHostConfig(daemonName = "Kiteon Host"): DaemonHostConfig {
  return {
    version: 1,
    daemonName,
    backend: "acp",
    enabledBackends: ["acp"],
    paseo: {
      url: DEFAULT_PASEO_DAEMON_URL,
      allowInsecureRemote: false,
    },
    opencode: {
      url: DEFAULT_OPENCODE_URL,
      allowInsecureRemote: false,
      managed: false,
    },
    qwen: {
      url: DEFAULT_QWEN_SERVER_URL,
      allowInsecureRemote: false,
      managed: false,
    },
    orca: {
      allowInsecureRemote: false,
    },
    acp: {
      agyCommand: DEFAULT_AGY_ENGINE.command,
      enableAgy: true,
      enableZcode: true,
      customEngines: [],
    },
    externalBridges: [],
    relay: {
      enabled: false,
    },
    network: {
      ttlSeconds: 300,
    },
    ui: {
      language: "en",
    },
  };
}

function assertSafeString(val: unknown, field: string, maxLen: number): string {
  if (typeof val !== "string" || val.length > maxLen || CONTROL_CHARS_RE.test(val)) {
    throw new Error(`${field} must be a valid string <= ${maxLen} chars without control characters`);
  }
  const trimmed = val.trim();
  if (!trimmed) {
    throw new Error(`${field} must not be empty`);
  }
  return trimmed;
}

function normalizeOptionalString(val: unknown, field: string, maxLen: number): string | undefined {
  if (val === undefined || val === null) return undefined;
  if (typeof val !== "string" || val.length > maxLen || CONTROL_CHARS_RE.test(val)) {
    throw new Error(`${field} must be a valid string <= ${maxLen} chars without control characters`);
  }
  const trimmed = val.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

export function normalizeCustomAcpEngines(raw: unknown): CustomAcpEngineConfig[] {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) {
    throw new Error("acp.customEngines must be an array");
  }
  if (raw.length > MAX_CUSTOM_ENGINES) {
    throw new Error(`acp.customEngines allows at most ${MAX_CUSTOM_ENGINES} entries`);
  }
  const seen = new Set<string>();
  const out: CustomAcpEngineConfig[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object" || Array.isArray(item)) {
      throw new Error("Each custom ACP engine entry must be an object");
    }
    const rec = item as Record<string, unknown>;
    const id = assertSafeString(rec.id, "customEngine.id", 32).toLowerCase();
    if (!ENGINE_ID_RE.test(id)) {
      throw new Error(
        `Invalid custom engine ID "${id}" (use lowercase letters, numbers, '-' or '_', max 32 chars)`,
      );
    }
    if (RESERVED_BUILTIN_ENGINE_IDS.has(id)) {
      throw new Error(`Engine ID "${id}" is reserved for built-in verified engines`);
    }
    if (seen.has(id)) {
      throw new Error(`Duplicate custom engine ID: "${id}"`);
    }
    seen.add(id);

    const name = assertSafeString(rec.name ?? id, "customEngine.name", 80);
    const command = assertSafeString(rec.command, "customEngine.command", 512);
    const rawArgs = rec.args ?? [];
    if (!Array.isArray(rawArgs) || rawArgs.length > MAX_ENGINE_ARGS) {
      throw new Error(`customEngine.args for "${id}" must be an array of <= ${MAX_ENGINE_ARGS} strings`);
    }
    const args: string[] = [];
    for (const arg of rawArgs) {
      if (typeof arg !== "string" || arg.length > 512 || CONTROL_CHARS_RE.test(arg)) {
        throw new Error(`Invalid argument in customEngine "${id}"`);
      }
      args.push(arg);
    }
    const presetId = normalizeOptionalString(rec.presetId, "customEngine.presetId", 64);
    out.push({
      id,
      name,
      command,
      args,
      ...(presetId ? { presetId } : {}),
    });
  }
  return out;
}

export function normalizeExternalBridges(raw: unknown): ExternalBridgePackageConfig[] {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) {
    throw new Error("externalBridges must be an array");
  }
  if (raw.length > MAX_EXTERNAL_BRIDGES) {
    throw new Error(`externalBridges allows at most ${MAX_EXTERNAL_BRIDGES} entries`);
  }
  const reservedIds = new Set<string>(SUPPORTED_DAEMON_BACKENDS);
  const seen = new Set<string>();
  const out: ExternalBridgePackageConfig[] = [];
  for (const item of raw) {
    const valid = validateExternalBridgePackageConfig(item, reservedIds);
    if (seen.has(valid.connectorId)) {
      throw new Error(`Duplicate externalBridge connectorId: "${valid.connectorId}"`);
    }
    seen.add(valid.connectorId);
    out.push(valid);
  }
  return out;
}

export function normalizeRelayBaseUrl(raw: unknown): string | undefined {
  const cleaned = normalizeOptionalString(raw, "relay.baseUrl", 512);
  if (!cleaned) return undefined;
  const parsed = assertStrictWebSocketUrl(cleaned, "relay.baseUrl");
  if (parsed.search) {
    throw new Error("relay.baseUrl must not contain query parameters");
  }
  if (parsed.username || parsed.password) {
    throw new Error("relay.baseUrl must not embed credentials");
  }
  return parsed.toString().replace(/\/+$/, "");
}

function parseBackendKindOrThrow(raw: unknown, field: string): DaemonBackendKind {
  if (typeof raw === "string" && (SUPPORTED_DAEMON_BACKENDS as readonly string[]).includes(raw)) {
    return raw as DaemonBackendKind;
  }
  throw new Error(`Invalid ${field}: ${String(raw)}`);
}

function normalizeEnabledBackends(raw: unknown, fallbackBackend: DaemonBackendKind): DaemonBackendKind[] {
  if (raw === undefined || raw === null) {
    return [fallbackBackend];
  }
  if (!Array.isArray(raw)) {
    throw new Error("enabledBackends must be an array");
  }
  const seen = new Set<DaemonBackendKind>();
  const out: DaemonBackendKind[] = [];
  for (const item of raw) {
    const kind = parseBackendKindOrThrow(item, "enabledBackends entry");
    if (!seen.has(kind)) {
      seen.add(kind);
      out.push(kind);
    }
  }
  if (out.length === 0) {
    throw new Error("At least one backend connector must be enabled");
  }
  return out;
}

export function validateAndNormalizeHostConfig(raw: unknown): DaemonHostConfig {
  const base = createDefaultHostConfig();
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return base;
  }
  const obj = raw as Record<string, unknown>;
  const daemonName =
    obj.daemonName !== undefined ? assertSafeString(obj.daemonName, "daemonName", 128) : base.daemonName;
  const parsedPrimary: DaemonBackendKind =
    obj.backend === undefined ? "acp" : parseBackendKindOrThrow(obj.backend, "backend");
  const enabledBackends = normalizeEnabledBackends(obj.enabledBackends, parsedPrimary);
  const backend: DaemonBackendKind = enabledBackends.includes(parsedPrimary)
    ? parsedPrimary
    : enabledBackends[0]!;

  const rawPaseo = (obj.paseo && typeof obj.paseo === "object" && !Array.isArray(obj.paseo)
    ? obj.paseo
    : {}) as Record<string, unknown>;
  const paseoUrlRaw = normalizeOptionalString(rawPaseo.url, "paseo.url", 512) ?? DEFAULT_PASEO_DAEMON_URL;
  const paseoUrl = assertStrictWebSocketUrl(paseoUrlRaw, "paseo.url").toString();
  const allowInsecureRemote = rawPaseo.allowInsecureRemote === true;
  const paseoPassword = normalizeOptionalString(rawPaseo.password, "paseo.password", 512);

  const rawOpenCode = (obj.opencode && typeof obj.opencode === "object" && !Array.isArray(obj.opencode)
    ? obj.opencode
    : {}) as Record<string, unknown>;
  const opencodeUrlRaw = normalizeOptionalString(rawOpenCode.url, "opencode.url", 512) ?? DEFAULT_OPENCODE_URL;
  const opencodeUrl = assertStrictHttpUrl(opencodeUrlRaw, "opencode.url").toString().replace(/\/+$/, "");
  const opencodeUsername = normalizeOptionalString(rawOpenCode.username, "opencode.username", 128);
  const opencodeAllowInsecureRemote = rawOpenCode.allowInsecureRemote === true;
  const opencodeManaged = rawOpenCode.managed === true;
  const opencodePassword = normalizeOptionalString(rawOpenCode.password, "opencode.password", 512);

  const rawQwen = (obj.qwen && typeof obj.qwen === "object" && !Array.isArray(obj.qwen)
    ? obj.qwen
    : {}) as Record<string, unknown>;
  const qwenUrlRaw = normalizeOptionalString(rawQwen.url, "qwen.url", 512) ?? DEFAULT_QWEN_SERVER_URL;
  const qwenUrl = assertStrictHttpUrl(qwenUrlRaw, "qwen.url").toString().replace(/\/+$/, "");
  const qwenAllowInsecureRemote = rawQwen.allowInsecureRemote === true;
  const qwenManaged = rawQwen.managed === true;
  const qwenToken = normalizeOptionalString(rawQwen.token, "qwen.token", 512);

  const rawOrca = (obj.orca && typeof obj.orca === "object" && !Array.isArray(obj.orca)
    ? obj.orca
    : {}) as Record<string, unknown>;
  const orcaUrlRaw = normalizeOptionalString(rawOrca.url, "orca.url", 512);
  const orcaParsedUrl = orcaUrlRaw ? assertStrictWebSocketUrl(orcaUrlRaw, "orca.url") : undefined;
  const orcaAllowInsecureRemote = rawOrca.allowInsecureRemote === true;
  if (
    orcaParsedUrl &&
    orcaParsedUrl.protocol === "ws:" &&
    !isLoopbackHostname(orcaParsedUrl.hostname) &&
    !orcaAllowInsecureRemote
  ) {
    throw new Error(
      "Non-loopback plaintext ws:// orca.url requires explicit allowInsecureRemote confirmation",
    );
  }
  const orcaUrl = orcaParsedUrl?.toString();

  const rawAcp = (obj.acp && typeof obj.acp === "object" && !Array.isArray(obj.acp)
    ? obj.acp
    : {}) as Record<string, unknown>;
  const agyCommand =
    rawAcp.agyCommand !== undefined
      ? assertSafeString(rawAcp.agyCommand, "acp.agyCommand", 512)
      : base.acp.agyCommand;
  const enableAgy = rawAcp.enableAgy !== false;
  const enableZcode = rawAcp.enableZcode !== false;
  const zcodeAcpBin = normalizeOptionalString(rawAcp.zcodeAcpBin, "acp.zcodeAcpBin", 1024);
  const zcodeCli = normalizeOptionalString(rawAcp.zcodeCli, "acp.zcodeCli", 1024);
  const zcodeBuiltinConfig = normalizeOptionalString(
    rawAcp.zcodeBuiltinConfig,
    "acp.zcodeBuiltinConfig",
    1024,
  );
  const customEngines = normalizeCustomAcpEngines(rawAcp.customEngines);
  const defaultEngineId = normalizeOptionalString(rawAcp.defaultEngineId, "acp.defaultEngineId", 64);
  const externalBridges = normalizeExternalBridges(obj.externalBridges);

  const rawRelay = (obj.relay && typeof obj.relay === "object" && !Array.isArray(obj.relay)
    ? obj.relay
    : {}) as Record<string, unknown>;
  const relayBaseUrl = normalizeRelayBaseUrl(rawRelay.baseUrl);
  const relayAccessToken = normalizeOptionalString(rawRelay.accessToken, "relay.accessToken", 512);
  const relayEnabled = rawRelay.enabled === true && Boolean(relayBaseUrl);

  const rawNet = (obj.network && typeof obj.network === "object" && !Array.isArray(obj.network)
    ? obj.network
    : {}) as Record<string, unknown>;
  const explicitUrlRaw = normalizeOptionalString(rawNet.explicitUrl, "network.explicitUrl", 512);
  const explicitUrl = explicitUrlRaw
    ? assertStrictWebSocketUrl(explicitUrlRaw, "network.explicitUrl").toString()
    : undefined;
  let ttlSeconds = base.network.ttlSeconds;
  if (rawNet.ttlSeconds !== undefined) {
    if (
      typeof rawNet.ttlSeconds !== "number" ||
      !Number.isInteger(rawNet.ttlSeconds) ||
      rawNet.ttlSeconds < 30 ||
      rawNet.ttlSeconds > 3600
    ) {
      throw new Error("network.ttlSeconds must be an integer between 30 and 3600");
    }
    ttlSeconds = rawNet.ttlSeconds;
  }

  const rawUi = (obj.ui && typeof obj.ui === "object" && !Array.isArray(obj.ui)
    ? obj.ui
    : {}) as Record<string, unknown>;
  const language: ConsoleLanguage = rawUi.language === "zh" ? "zh" : "en";

  return {
    version: 1,
    daemonName,
    backend,
    enabledBackends,
    paseo: {
      url: paseoUrl,
      allowInsecureRemote,
      ...(paseoPassword ? { password: paseoPassword } : {}),
    },
    opencode: {
      url: opencodeUrl,
      ...(opencodeUsername ? { username: opencodeUsername } : {}),
      allowInsecureRemote: opencodeAllowInsecureRemote,
      managed: opencodeManaged,
      ...(opencodePassword ? { password: opencodePassword } : {}),
    },
    qwen: {
      url: qwenUrl,
      allowInsecureRemote: qwenAllowInsecureRemote,
      managed: qwenManaged,
      ...(qwenToken ? { token: qwenToken } : {}),
    },
    orca: {
      ...(orcaUrl ? { url: orcaUrl } : {}),
      allowInsecureRemote: orcaAllowInsecureRemote,
    },
    acp: {
      agyCommand,
      enableAgy,
      enableZcode,
      ...(zcodeAcpBin ? { zcodeAcpBin } : {}),
      ...(zcodeCli ? { zcodeCli } : {}),
      ...(zcodeBuiltinConfig ? { zcodeBuiltinConfig } : {}),
      customEngines,
      ...(defaultEngineId ? { defaultEngineId } : {}),
    },
    externalBridges,
    relay: {
      enabled: relayEnabled,
      ...(relayBaseUrl ? { baseUrl: relayBaseUrl } : {}),
      ...(relayAccessToken ? { accessToken: relayAccessToken } : {}),
    },
    network: {
      ...(explicitUrl ? { explicitUrl } : {}),
      ttlSeconds,
    },
    ui: {
      language,
    },
  };
}

export function configFilePath(dataDir: string): string {
  return path.join(dataDir, "config.json");
}

export function loadHostConfig(dataDir: string, defaultDaemonName = "Kiteon Host"): DaemonHostConfig {
  const fp = configFilePath(dataDir);
  if (!fs.existsSync(fp)) {
    return createDefaultHostConfig(defaultDaemonName);
  }
  const raw = JSON.parse(fs.readFileSync(fp, "utf8")) as unknown;
  return validateAndNormalizeHostConfig(raw);
}

export function saveHostConfig(dataDir: string, config: DaemonHostConfig): DaemonHostConfig {
  const normalized = validateAndNormalizeHostConfig(config);
  writeJsonAtomic(configFilePath(dataDir), normalized, 0o600);
  return normalized;
}

function applySecretPatch(existing: string | undefined, patch: SecretPatch | undefined, field: string): string | undefined {
  if (!patch || patch.mode === "keep") return existing;
  if (patch.mode === "clear") return undefined;
  if (patch.mode === "set") {
    return normalizeOptionalString(patch.value, field, 512);
  }
  throw new Error(`Invalid secret patch mode for ${field}`);
}

export function applyHostConfigPatch(
  current: DaemonHostConfig,
  patch: DaemonHostConfigPatch,
): DaemonHostConfig {
  const nextRelayBaseUrl =
    patch.relay?.baseUrl === null
      ? undefined
      : patch.relay?.baseUrl !== undefined
        ? patch.relay.baseUrl
        : current.relay.baseUrl;
  const nextRelayEnabled =
    patch.relay?.enabled !== undefined ? patch.relay.enabled : current.relay.enabled;

  if (nextRelayEnabled && !normalizeRelayBaseUrl(nextRelayBaseUrl)) {
    throw new Error("Enabling Blind Relay requires a valid wss:// or ws:// relay base URL");
  }

  let nextEnabledBackends: DaemonBackendKind[];
  let nextBackend: DaemonBackendKind;
  if (patch.enabledBackends !== undefined) {
    nextEnabledBackends = normalizeEnabledBackends(patch.enabledBackends, current.backend);
    if (patch.backend !== undefined && nextEnabledBackends.includes(patch.backend)) {
      nextBackend = patch.backend;
    } else if (nextEnabledBackends.includes(current.backend)) {
      nextBackend = current.backend;
    } else {
      nextBackend = nextEnabledBackends[0]!;
    }
  } else if (patch.backend !== undefined) {
    nextBackend = patch.backend;
    nextEnabledBackends = [patch.backend];
  } else {
    nextBackend = current.backend;
    nextEnabledBackends = [...current.enabledBackends];
  }

  const candidate: DaemonHostConfig = {
    version: 1,
    daemonName: patch.daemonName !== undefined ? patch.daemonName : current.daemonName,
    backend: nextBackend,
    enabledBackends: nextEnabledBackends,
    paseo: {
      url: patch.paseo?.url !== undefined ? patch.paseo.url : current.paseo.url,
      allowInsecureRemote:
        patch.paseo?.allowInsecureRemote !== undefined
          ? patch.paseo.allowInsecureRemote
          : current.paseo.allowInsecureRemote,
      password: applySecretPatch(current.paseo.password, patch.paseo?.passwordPatch, "paseo.password"),
    },
    opencode: {
      url: patch.opencode?.url !== undefined ? patch.opencode.url : current.opencode.url,
      username:
        patch.opencode?.username === null
          ? undefined
          : patch.opencode?.username !== undefined
            ? patch.opencode.username
            : current.opencode.username,
      allowInsecureRemote:
        patch.opencode?.allowInsecureRemote !== undefined
          ? patch.opencode.allowInsecureRemote
          : current.opencode.allowInsecureRemote,
      managed:
        patch.opencode?.managed !== undefined
          ? patch.opencode.managed
          : Boolean(current.opencode.managed),
      password: applySecretPatch(
        current.opencode.password,
        patch.opencode?.passwordPatch,
        "opencode.password",
      ),
    },
    qwen: {
      url: patch.qwen?.url !== undefined ? patch.qwen.url : current.qwen.url,
      allowInsecureRemote:
        patch.qwen?.allowInsecureRemote !== undefined
          ? patch.qwen.allowInsecureRemote
          : current.qwen.allowInsecureRemote,
      managed:
        patch.qwen?.managed !== undefined ? patch.qwen.managed : Boolean(current.qwen.managed),
      token: applySecretPatch(current.qwen.token, patch.qwen?.tokenPatch, "qwen.token"),
    },
    orca: {
      url:
        patch.orca?.url === null
          ? undefined
          : patch.orca?.url !== undefined
            ? patch.orca.url
            : current.orca.url,
      allowInsecureRemote:
        patch.orca?.allowInsecureRemote !== undefined
          ? patch.orca.allowInsecureRemote
          : current.orca.allowInsecureRemote,
    },
    acp: {
      agyCommand: patch.acp?.agyCommand !== undefined ? patch.acp.agyCommand : current.acp.agyCommand,
      enableAgy: patch.acp?.enableAgy !== undefined ? patch.acp.enableAgy : current.acp.enableAgy,
      enableZcode: patch.acp?.enableZcode !== undefined ? patch.acp.enableZcode : current.acp.enableZcode,
      zcodeAcpBin:
        patch.acp?.zcodeAcpBin === null
          ? undefined
          : patch.acp?.zcodeAcpBin !== undefined
            ? patch.acp.zcodeAcpBin
            : current.acp.zcodeAcpBin,
      zcodeCli:
        patch.acp?.zcodeCli === null
          ? undefined
          : patch.acp?.zcodeCli !== undefined
            ? patch.acp.zcodeCli
            : current.acp.zcodeCli,
      zcodeBuiltinConfig:
        patch.acp?.zcodeBuiltinConfig === null
          ? undefined
          : patch.acp?.zcodeBuiltinConfig !== undefined
            ? patch.acp.zcodeBuiltinConfig
            : current.acp.zcodeBuiltinConfig,
      customEngines:
        patch.acp?.customEngines !== undefined ? patch.acp.customEngines : current.acp.customEngines,
      defaultEngineId:
        patch.acp?.defaultEngineId === null
          ? undefined
          : patch.acp?.defaultEngineId !== undefined
            ? patch.acp.defaultEngineId
            : current.acp.defaultEngineId,
    },
    externalBridges:
      patch.externalBridges !== undefined ? patch.externalBridges : current.externalBridges,
    relay: {
      enabled: nextRelayEnabled,
      baseUrl: nextRelayBaseUrl,
      accessToken: applySecretPatch(
        current.relay.accessToken,
        patch.relay?.tokenPatch,
        "relay.accessToken",
      ),
    },
    network: {
      explicitUrl:
        patch.network?.explicitUrl === null
          ? undefined
          : patch.network?.explicitUrl !== undefined
            ? patch.network.explicitUrl
            : current.network.explicitUrl,
      ttlSeconds:
        patch.network?.ttlSeconds !== undefined
          ? patch.network.ttlSeconds
          : current.network.ttlSeconds,
    },
    ui: {
      language: patch.ui?.language !== undefined ? patch.ui.language : current.ui.language,
    },
  };

  return validateAndNormalizeHostConfig(candidate);
}

export function resolveEffectiveSecrets(
  config: DaemonHostConfig,
  cliSecrets: { relayToken?: string; paseoPassword?: string; opencodePassword?: string; qwenToken?: string } = {},
  env: NodeJS.ProcessEnv = process.env,
): EffectiveSecrets {
  const cliRelay = cliSecrets.relayToken?.trim() || undefined;
  const envRelay = env.KITEON_RELAY_TOKEN?.trim() || undefined;
  const cfgRelay = config.relay.accessToken?.trim() || undefined;

  let relayToken: string | undefined;
  let relayTokenSource: SecretSource = "none";
  if (cliRelay) {
    relayToken = cliRelay;
    relayTokenSource = "cli";
  } else if (envRelay) {
    relayToken = envRelay;
    relayTokenSource = "env";
  } else if (cfgRelay) {
    relayToken = cfgRelay;
    relayTokenSource = "config";
  }

  const cliPaseo = cliSecrets.paseoPassword?.trim() || undefined;
  const envPaseo = env.PASEO_PASSWORD?.trim() || undefined;
  const cfgPaseo = config.paseo.password?.trim() || undefined;

  let paseoPassword: string | undefined;
  let paseoPasswordSource: SecretSource = "none";
  if (cliPaseo) {
    paseoPassword = cliPaseo;
    paseoPasswordSource = "cli";
  } else if (envPaseo) {
    paseoPassword = envPaseo;
    paseoPasswordSource = "env";
  } else if (cfgPaseo) {
    paseoPassword = cfgPaseo;
    paseoPasswordSource = "config";
  }

  const cliOpenCode = cliSecrets.opencodePassword?.trim() || undefined;
  const envOpenCode = env.OPENCODE_SERVER_PASSWORD?.trim() || undefined;
  const cfgOpenCode = config.opencode.password?.trim() || undefined;

  let opencodePassword: string | undefined;
  let opencodePasswordSource: SecretSource = "none";
  if (cliOpenCode) {
    opencodePassword = cliOpenCode;
    opencodePasswordSource = "cli";
  } else if (envOpenCode) {
    opencodePassword = envOpenCode;
    opencodePasswordSource = "env";
  } else if (cfgOpenCode) {
    opencodePassword = cfgOpenCode;
    opencodePasswordSource = "config";
  }

  const cliQwen = cliSecrets.qwenToken?.trim() || undefined;
  const envQwen = env.QWEN_SERVER_TOKEN?.trim() || undefined;
  const cfgQwen = config.qwen.token?.trim() || undefined;

  let qwenToken: string | undefined;
  let qwenTokenSource: SecretSource = "none";
  if (cliQwen) {
    qwenToken = cliQwen;
    qwenTokenSource = "cli";
  } else if (envQwen) {
    qwenToken = envQwen;
    qwenTokenSource = "env";
  } else if (cfgQwen) {
    qwenToken = cfgQwen;
    qwenTokenSource = "config";
  }

  return {
    ...(relayToken ? { relayToken } : {}),
    relayTokenSource,
    ...(paseoPassword ? { paseoPassword } : {}),
    paseoPasswordSource,
    ...(opencodePassword ? { opencodePassword } : {}),
    opencodePasswordSource,
    ...(qwenToken ? { qwenToken } : {}),
    qwenTokenSource,
  };
}

/**
 * Produces a public-safe configuration snapshot for the local management console.
 * Raw secrets (`relay.accessToken`, `paseo.password`, `opencode.password`, `qwen.token`) are NEVER included.
 */
export function toPublicHostConfig(
  config: DaemonHostConfig,
  cliSecrets: { relayToken?: string; paseoPassword?: string; opencodePassword?: string; qwenToken?: string } = {},
  env: NodeJS.ProcessEnv = process.env,
): PublicDaemonHostConfig {
  const secrets = resolveEffectiveSecrets(config, cliSecrets, env);
  return {
    version: 1,
    daemonName: config.daemonName,
    backend: config.backend,
    enabledBackends: [...config.enabledBackends],
    paseo: {
      url: config.paseo.url,
      allowInsecureRemote: config.paseo.allowInsecureRemote,
      passwordStatus: {
        configured: secrets.paseoPasswordSource !== "none",
        source: secrets.paseoPasswordSource,
        hasSavedConfigSecret: Boolean(config.paseo.password?.trim()),
        hasEnvSecret: Boolean(env.PASEO_PASSWORD?.trim()),
      },
    },
    opencode: {
      url: config.opencode.url,
      ...(config.opencode.username ? { username: config.opencode.username } : {}),
      allowInsecureRemote: config.opencode.allowInsecureRemote,
      managed: Boolean(config.opencode.managed),
      passwordStatus: {
        configured: secrets.opencodePasswordSource !== "none",
        source: secrets.opencodePasswordSource,
        hasSavedConfigSecret: Boolean(config.opencode.password?.trim()),
        hasEnvSecret: Boolean(env.OPENCODE_SERVER_PASSWORD?.trim()),
      },
    },
    qwen: {
      url: config.qwen.url,
      allowInsecureRemote: config.qwen.allowInsecureRemote,
      managed: Boolean(config.qwen.managed),
      tokenStatus: {
        configured: secrets.qwenTokenSource !== "none",
        source: secrets.qwenTokenSource,
        hasSavedConfigSecret: Boolean(config.qwen.token?.trim()),
        hasEnvSecret: Boolean(env.QWEN_SERVER_TOKEN?.trim()),
      },
    },
    orca: {
      ...(config.orca.url ? { url: config.orca.url } : {}),
      allowInsecureRemote: config.orca.allowInsecureRemote,
    },
    acp: {
      agyCommand: config.acp.agyCommand,
      enableAgy: config.acp.enableAgy,
      enableZcode: config.acp.enableZcode,
      ...(config.acp.zcodeAcpBin ? { zcodeAcpBin: config.acp.zcodeAcpBin } : {}),
      ...(config.acp.zcodeCli ? { zcodeCli: config.acp.zcodeCli } : {}),
      ...(config.acp.zcodeBuiltinConfig ? { zcodeBuiltinConfig: config.acp.zcodeBuiltinConfig } : {}),
      customEngines: config.acp.customEngines.map((e) => ({ ...e, args: [...e.args] })),
      ...(config.acp.defaultEngineId ? { defaultEngineId: config.acp.defaultEngineId } : {}),
    },
    externalBridges: config.externalBridges.map((ext) => {
      const hasEnvSecret = Boolean(ext.secretEnvVar && env[ext.secretEnvVar]?.trim());
      return {
        connectorId: ext.connectorId,
        packageName: ext.packageName,
        enabled: ext.enabled,
        ...(ext.exportName ? { exportName: ext.exportName } : {}),
        ...(ext.displayName ? { displayName: ext.displayName } : {}),
        ...(ext.url ? { url: ext.url } : {}),
        allowInsecureRemote: ext.allowInsecureRemote === true,
        ...(ext.secretEnvVar ? { secretEnvVar: ext.secretEnvVar } : {}),
        secretStatus: {
          configured: hasEnvSecret,
          source: hasEnvSecret ? "env" : "none",
          hasSavedConfigSecret: false,
          hasEnvSecret,
        },
        ...(ext.options ? { options: { ...ext.options } } : {}),
      };
    }),
    relay: {
      enabled: config.relay.enabled,
      ...(config.relay.baseUrl ? { baseUrl: config.relay.baseUrl } : {}),
      tokenStatus: {
        configured: secrets.relayTokenSource !== "none",
        source: secrets.relayTokenSource,
        hasSavedConfigSecret: Boolean(config.relay.accessToken?.trim()),
        hasEnvSecret: Boolean(env.KITEON_RELAY_TOKEN?.trim()),
      },
    },
    network: {
      ...(config.network.explicitUrl ? { explicitUrl: config.network.explicitUrl } : {}),
      ttlSeconds: config.network.ttlSeconds,
    },
    ui: {
      language: config.ui.language,
    },
  };
}
