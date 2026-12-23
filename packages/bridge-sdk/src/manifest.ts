import { builtinModules } from "node:module";
import {
  BackendContinuityMode,
  ThreadDeleteSemantics,
  VerificationTier,
} from "@kiteon/protocol";
import { CONTROL_CHARS_RE, validateBridgeHttpUrl, validateBridgeWsUrl } from "./url-guard.js";

export type ConnectorManifestSource = "builtin" | "npm_package";

export const CONNECTOR_ID_RE = /^[a-z0-9][a-z0-9_-]{0,31}$/;
export const NPM_PACKAGE_NAME_RE = /^(?:@[a-z0-9][a-z0-9._-]{0,63}\/)?[a-z0-9][a-z0-9._-]{0,63}$/;
export const ENV_VAR_NAME_RE = /^[A-Z][A-Z0-9_]{0,63}$/;
export const EXPORT_NAME_RE = /^[A-Za-z_$][A-Za-z0-9_$]{0,63}$/;

const VALID_CONTINUITY_MODES = new Set<BackendContinuityMode>(["live_desktop", "headless_local"]);
const VALID_DELETE_SEMANTICS = new Set<ThreadDeleteSemantics>(["delete", "archive"]);
const VALID_VERIFICATION_TIERS = new Set<VerificationTier>([
  "gate0_verified",
  "contract_verified",
  "unverified_custom",
]);
const VALID_SOURCES = new Set<ConnectorManifestSource>(["builtin", "npm_package"]);

/**
 * Declarative connector manifest describing an official built-in connector or
 * an explicitly user-configured local npm bridge package.
 */
export interface ConnectorManifestV1 {
  schemaVersion: 1;
  connectorId: string;
  displayName: string;
  continuityMode: BackendContinuityMode;
  protocolSummary: string;
  deleteSemantics: ThreadDeleteSemantics;
  verificationTier: VerificationTier;
  source: ConnectorManifestSource;
  packageName?: string;
  exportName?: string;
  defaultUrl?: string;
  envSecretVars?: string[];
}

/**
 * Explicit user-configured local npm bridge package entry in `config.json`.
 * Kiteon NEVER auto-scans or auto-executes untrusted plugin directories:
 * every external bridge must be explicitly declared by npm package name.
 */
export interface ExternalBridgePackageConfig {
  connectorId: string;
  packageName: string;
  enabled: boolean;
  exportName?: string;
  displayName?: string;
  url?: string;
  allowInsecureRemote?: boolean;
  secretEnvVar?: string;
  options?: Record<string, string | number | boolean>;
}

const MAX_EXTERNAL_BRIDGE_OPTIONS = 24;

const NODE_BUILTIN_MODULE_NAMES = new Set<string>(
  builtinModules.flatMap((m) => {
    const clean = m.toLowerCase();
    return clean.startsWith("node:") ? [clean, clean.slice(5)] : [clean, `node:${clean}`];
  }),
);

const FORBIDDEN_EXPORT_NAMES = new Set([
  "__proto__",
  "constructor",
  "prototype",
  "toString",
  "valueOf",
  "hasOwnProperty",
  "isPrototypeOf",
  "propertyIsEnumerable",
  "toLocaleString",
]);

const FORBIDDEN_SECRET_ENV_VARS = new Set([
  "PATH",
  "PATHEXT",
  "HOME",
  "USERPROFILE",
  "USERNAME",
  "USER",
  "SHELL",
  "COMSPEC",
  "SYSTEMROOT",
  "WINDIR",
  "TEMP",
  "TMP",
  "TMPDIR",
  "PWD",
  "NODE_ENV",
  "NODE_OPTIONS",
  "LD_PRELOAD",
  "DYLD_INSERT_LIBRARIES",
  "KITEON_RELAY_TOKEN",
  "KITEON_IPC_SECRET",
  "RELAY_ACCESS_TOKEN",
  "PASEO_PASSWORD",
  "OPENCODE_SERVER_PASSWORD",
  "OPENCODE_SERVER_USERNAME",
  "QWEN_SERVER_TOKEN",
]);

function assertSafeExportName(raw: unknown, field: string): string {
  const clean = assertBoundedSafeString(raw, field, 64);
  if (!EXPORT_NAME_RE.test(clean) || FORBIDDEN_EXPORT_NAMES.has(clean)) {
    throw new Error(`Invalid ${field}: "${clean}"`);
  }
  return clean;
}

function validateManifestEndpointUrl(
  rawUrl: string,
  field: string,
  allowInsecureRemote: boolean,
): string {
  const trimmed = assertBoundedSafeString(rawUrl, field, 512);
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new Error(`Invalid ${field}`);
  }
  if (parsed.protocol === "http:" || parsed.protocol === "https:") {
    return validateBridgeHttpUrl(trimmed, { label: field, allowInsecureRemote });
  }
  if (parsed.protocol === "ws:" || parsed.protocol === "wss:") {
    return validateBridgeWsUrl(trimmed, { label: field, allowInsecureRemote });
  }
  throw new Error(`${field} must use http/https/ws/wss`);
}

function assertBoundedSafeString(raw: unknown, field: string, maxLen: number): string {
  if (typeof raw !== "string" || raw.length > maxLen || CONTROL_CHARS_RE.test(raw)) {
    throw new Error(`${field} must be a valid string <= ${maxLen} chars without control characters`);
  }
  const trimmed = raw.trim();
  if (!trimmed) {
    throw new Error(`${field} must not be empty`);
  }
  return trimmed;
}

/**
 * Strictly validates an npm package specifier (bare or `@scope/name`).
 * Rejects path traversal (`..`), filesystem paths, `file:`/`http:` URLs,
 * query/hash suffixes, whitespace, and control characters.
 */
export function validateNpmPackageName(raw: unknown, field = "packageName"): string {
  const pkg = assertBoundedSafeString(raw, field, 140);
  if (pkg.includes("..") || pkg.includes("\\") || pkg.includes(":") || pkg.includes("?") || pkg.includes("#")) {
    throw new Error(`${field} must be a strict npm package name (no paths, schemes, or '..'): "${pkg}"`);
  }
  if (!NPM_PACKAGE_NAME_RE.test(pkg)) {
    throw new Error(`${field} is not a valid npm package name: "${pkg}"`);
  }
  const lower = pkg.toLowerCase();
  const rootName = lower.split("/")[0] ?? lower;
  if (NODE_BUILTIN_MODULE_NAMES.has(lower) || NODE_BUILTIN_MODULE_NAMES.has(rootName)) {
    throw new Error(`${field} must not reference a Node.js built-in module: "${pkg}"`);
  }
  return pkg;
}

export function validateConnectorId(raw: unknown, field = "connectorId"): string {
  const id = assertBoundedSafeString(raw, field, 32).toLowerCase();
  if (!CONNECTOR_ID_RE.test(id)) {
    throw new Error(
      `${field} "${id}" is invalid (expected lowercase letters, digits, '-' or '_', max 32 chars)`,
    );
  }
  return id;
}

export interface ParseConnectorManifestOptions {
  enforceSource?: ConnectorManifestSource;
  /**
   * When true (default for third-party npm packages), clamps `verificationTier`
   * to `"unverified_custom"` so external packages cannot spoof `"gate0_verified"`.
   */
  clampExternalVerificationTier?: boolean;
}

export function parseConnectorManifest(
  raw: unknown,
  options: ParseConnectorManifestOptions = {},
): ConnectorManifestV1 {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error("Connector manifest must be a JSON object");
  }
  const obj = raw as Record<string, unknown>;
  if (obj.schemaVersion !== 1) {
    throw new Error(`Unsupported connector manifest schemaVersion: ${String(obj.schemaVersion)}`);
  }
  const connectorId = validateConnectorId(obj.connectorId, "manifest.connectorId");
  const displayName = assertBoundedSafeString(obj.displayName, "manifest.displayName", 80);
  if (typeof obj.continuityMode !== "string" || !VALID_CONTINUITY_MODES.has(obj.continuityMode as BackendContinuityMode)) {
    throw new Error(`Invalid manifest.continuityMode: ${String(obj.continuityMode)}`);
  }
  const protocolSummary = assertBoundedSafeString(obj.protocolSummary, "manifest.protocolSummary", 200);
  if (
    typeof obj.deleteSemantics !== "string" ||
    !VALID_DELETE_SEMANTICS.has(obj.deleteSemantics as ThreadDeleteSemantics)
  ) {
    throw new Error(`Invalid manifest.deleteSemantics: ${String(obj.deleteSemantics)}`);
  }
  if (
    typeof obj.verificationTier !== "string" ||
    !VALID_VERIFICATION_TIERS.has(obj.verificationTier as VerificationTier)
  ) {
    throw new Error(`Invalid manifest.verificationTier: ${String(obj.verificationTier)}`);
  }
  const rawSource = options.enforceSource ?? (obj.source as ConnectorManifestSource | undefined) ?? "npm_package";
  if (!VALID_SOURCES.has(rawSource)) {
    throw new Error(`Invalid manifest.source: ${String(rawSource)}`);
  }
  const source: ConnectorManifestSource = options.enforceSource ?? rawSource;

  let packageName: string | undefined;
  if (obj.packageName !== undefined) {
    packageName = validateNpmPackageName(obj.packageName, "manifest.packageName");
  } else if (source === "npm_package") {
    throw new Error("npm_package connector manifest requires a valid packageName");
  }

  let exportName: string | undefined;
  if (obj.exportName !== undefined) {
    exportName = assertSafeExportName(obj.exportName, "manifest.exportName");
  }

  let defaultUrl: string | undefined;
  if (obj.defaultUrl !== undefined) {
    defaultUrl = validateManifestEndpointUrl(String(obj.defaultUrl), "manifest.defaultUrl", false);
  }

  let envSecretVars: string[] | undefined;
  if (obj.envSecretVars !== undefined) {
    if (!Array.isArray(obj.envSecretVars) || obj.envSecretVars.length > 16) {
      throw new Error("manifest.envSecretVars must be an array of at most 16 environment variable names");
    }
    envSecretVars = obj.envSecretVars.map((item, idx) => {
      const name = assertBoundedSafeString(item, `manifest.envSecretVars[${idx}]`, 64);
      if (!ENV_VAR_NAME_RE.test(name)) {
        throw new Error(`Invalid environment variable name in manifest.envSecretVars: "${name}"`);
      }
      return name;
    });
  }

  const shouldClamp =
    options.clampExternalVerificationTier !== false && source === "npm_package";
  const verificationTier: VerificationTier = shouldClamp
    ? "unverified_custom"
    : (obj.verificationTier as VerificationTier);

  return {
    schemaVersion: 1,
    connectorId,
    displayName,
    continuityMode: obj.continuityMode as BackendContinuityMode,
    protocolSummary,
    deleteSemantics: obj.deleteSemantics as ThreadDeleteSemantics,
    verificationTier,
    source,
    ...(packageName ? { packageName } : {}),
    ...(exportName ? { exportName } : {}),
    ...(defaultUrl ? { defaultUrl } : {}),
    ...(envSecretVars && envSecretVars.length > 0 ? { envSecretVars } : {}),
  };
}

export function validateExternalBridgePackageConfig(
  raw: unknown,
  reservedConnectorIds: ReadonlySet<string> = new Set(["acp", "paseo", "opencode", "qwen", "orca"]),
): ExternalBridgePackageConfig {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error("Each externalBridge entry must be an object");
  }
  const rec = raw as Record<string, unknown>;
  const connectorId = validateConnectorId(rec.connectorId, "externalBridge.connectorId");
  if (reservedConnectorIds.has(connectorId)) {
    throw new Error(`externalBridge.connectorId "${connectorId}" is reserved for a built-in connector`);
  }
  const packageName = validateNpmPackageName(rec.packageName, "externalBridge.packageName");
  const enabled = rec.enabled !== false;

  let exportName: string | undefined;
  if (rec.exportName !== undefined && rec.exportName !== null && rec.exportName !== "") {
    exportName = assertSafeExportName(rec.exportName, "externalBridge.exportName");
  }

  let displayName: string | undefined;
  if (rec.displayName !== undefined && rec.displayName !== null && rec.displayName !== "") {
    displayName = assertBoundedSafeString(rec.displayName, "externalBridge.displayName", 80);
  }

  const allowInsecureRemote = rec.allowInsecureRemote === true;

  let url: string | undefined;
  if (rec.url !== undefined && rec.url !== null && rec.url !== "") {
    const rawUrl = assertBoundedSafeString(rec.url, "externalBridge.url", 512);
    let parsed: URL;
    try {
      parsed = new URL(rawUrl);
    } catch {
      throw new Error(`Invalid externalBridge.url for "${connectorId}"`);
    }
    if (parsed.protocol === "http:" || parsed.protocol === "https:") {
      url = validateBridgeHttpUrl(rawUrl, {
        label: `externalBridge "${connectorId}"`,
        allowInsecureRemote,
      });
    } else if (parsed.protocol === "ws:" || parsed.protocol === "wss:") {
      url = validateBridgeWsUrl(rawUrl, {
        label: `externalBridge "${connectorId}"`,
        allowInsecureRemote,
      });
    } else {
      throw new Error(`externalBridge.url for "${connectorId}" must use http/https/ws/wss`);
    }
  }

  let secretEnvVar: string | undefined;
  if (rec.secretEnvVar !== undefined && rec.secretEnvVar !== null && rec.secretEnvVar !== "") {
    const envName = assertBoundedSafeString(rec.secretEnvVar, "externalBridge.secretEnvVar", 64);
    if (!ENV_VAR_NAME_RE.test(envName)) {
      throw new Error(`Invalid externalBridge.secretEnvVar: "${envName}"`);
    }
    if (FORBIDDEN_SECRET_ENV_VARS.has(envName) || envName.startsWith("KITEON_")) {
      throw new Error(`externalBridge.secretEnvVar "${envName}" is reserved and cannot be used`);
    }
    secretEnvVar = envName;
  }

  let options: Record<string, string | number | boolean> | undefined;
  if (rec.options !== undefined && rec.options !== null) {
    if (typeof rec.options !== "object" || Array.isArray(rec.options)) {
      throw new Error(`externalBridge.options for "${connectorId}" must be a plain object`);
    }
    const entries = Object.entries(rec.options as Record<string, unknown>);
    if (entries.length > MAX_EXTERNAL_BRIDGE_OPTIONS) {
      throw new Error(
        `externalBridge.options for "${connectorId}" allows at most ${MAX_EXTERNAL_BRIDGE_OPTIONS} keys`,
      );
    }
    const cleanOpts: Record<string, string | number | boolean> = {};
    for (const [k, v] of entries) {
      if (k === "__proto__" || k === "constructor" || k === "prototype") continue;
      if (k.length === 0 || k.length > 64 || CONTROL_CHARS_RE.test(k)) {
        throw new Error(`Invalid option key "${k}" in externalBridge "${connectorId}"`);
      }
      if (typeof v === "string") {
        if (v.length > 512 || CONTROL_CHARS_RE.test(v)) {
          throw new Error(`Invalid string option "${k}" in externalBridge "${connectorId}"`);
        }
        cleanOpts[k] = v;
      } else if (typeof v === "number" && Number.isFinite(v)) {
        cleanOpts[k] = v;
      } else if (typeof v === "boolean") {
        cleanOpts[k] = v;
      } else {
        throw new Error(`Unsupported option value type for "${k}" in externalBridge "${connectorId}"`);
      }
    }
    if (Object.keys(cleanOpts).length > 0) {
      options = cleanOpts;
    }
  }

  return {
    connectorId,
    packageName,
    enabled,
    ...(exportName ? { exportName } : {}),
    ...(displayName ? { displayName } : {}),
    ...(url ? { url } : {}),
    ...(allowInsecureRemote ? { allowInsecureRemote } : {}),
    ...(secretEnvVar ? { secretEnvVar } : {}),
    ...(options ? { options } : {}),
  };
}
