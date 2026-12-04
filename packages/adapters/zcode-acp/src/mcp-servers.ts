import { normalizeAgentPath, toHostOsPath } from "@kiteon/adapter-sdk";

/**
 * Translate the ACP `mcpServers` payload into the ZCode Protocol v1
 * `session/create` / `session/resume` shape.
 *
 * ACP (what Paseo and other ACP clients send):
 *   stdio: { name, command, args, env: [{ name, value }] }
 *   http:  { name, type: "http" | "sse", url, headers: [{ name, value }] }
 *
 * ZCode (`zcodeProtocolMcpServerSchema`):
 *   stdio: { name, command, args, env, isolation?, cwd?, ... }
 *   http:  { name, type: "http" | "sse", url, headers, isolation?, ... }
 *
 * ZCode schemas are `.strict()`, and `args` / `env` / `headers` are required
 * arrays, so this normalizer always fills them and drops unknown/unsafe fields.
 */

export interface ZCodeMcpEnvVar {
  name: string;
  value: string;
}

export interface ZCodeMcpStdioServer {
  name: string;
  command: string;
  cwd?: string;
  args: string[];
  env: ZCodeMcpEnvVar[];
  isolation: "session";
}

export interface ZCodeMcpHttpServer {
  name: string;
  type: "http" | "sse";
  url: string;
  headers: ZCodeMcpEnvVar[];
  isolation: "session";
}

export type ZCodeMcpServer = ZCodeMcpStdioServer | ZCodeMcpHttpServer;

const MAX_MCP_SERVERS = 64;
const MAX_MCP_ARRAY_ITEMS = 64;
const MAX_MCP_NAME_CHARS = 256;
const MAX_MCP_COMMAND_CHARS = 1024;
const MAX_MCP_URL_CHARS = 4096;
const MAX_MCP_VALUE_CHARS = 8192;
const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const HEADER_UNSAFE_RE = /[\r\n\0]/;

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function readString(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function sanitizeLabelForLog(raw: unknown): string {
  if (typeof raw !== "string") return "<unnamed>";
  const cleaned = raw.replace(CONTROL_CHARS_RE, "").trim().slice(0, 80);
  return cleaned.length > 0 ? cleaned : "<unnamed>";
}

function validateMcpHttpUrl(rawUrl: string): string | undefined {
  if (rawUrl.length > MAX_MCP_URL_CHARS || CONTROL_CHARS_RE.test(rawUrl)) {
    return undefined;
  }
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return undefined;
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    return undefined;
  }
  const host = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (!host) return undefined;
  // Block link-local cloud metadata endpoints while keeping loopback (127.0.0.1 / localhost / ::1) allowed.
  if (
    host === "169.254.169.254" ||
    host === "::ffff:169.254.169.254" ||
    host === "::ffff:a9fe:a9fe" ||
    host === "fd00:ec2::254"
  ) {
    return undefined;
  }
  return parsed.toString();
}

function normalizeMcpStdioCwd(rawCwd: string): string | undefined {
  if (rawCwd.length > MAX_MCP_VALUE_CHARS || CONTROL_CHARS_RE.test(rawCwd)) {
    return undefined;
  }
  if (/^(?:\\\\|\/\/)/.test(rawCwd.trim())) {
    return undefined;
  }
  const normalized = normalizeAgentPath(rawCwd);
  if (!normalized || CONTROL_CHARS_RE.test(normalized) || normalized.startsWith("//")) {
    return undefined;
  }
  const isAbsolute =
    /^[A-Za-z]:\//.test(normalized) ||
    (normalized.startsWith("/") && !normalized.startsWith("//"));
  if (!isAbsolute) {
    return undefined;
  }
  return toHostOsPath(normalized);
}

function normalizeNameValuePairs(value: unknown, kind: "env" | "headers"): ZCodeMcpEnvVar[] {
  const pairs: ZCodeMcpEnvVar[] = [];
  const pushPair = (rawName: string, rawVal: unknown) => {
    if (pairs.length >= MAX_MCP_ARRAY_ITEMS) return;
    if (
      rawName.length === 0 ||
      rawName.length > MAX_MCP_NAME_CHARS ||
      CONTROL_CHARS_RE.test(rawName)
    ) {
      return;
    }
    const valueStr =
      typeof rawVal === "string"
        ? rawVal
        : typeof rawVal === "number" || typeof rawVal === "boolean"
          ? String(rawVal)
          : undefined;
    if (valueStr === undefined || valueStr.length > MAX_MCP_VALUE_CHARS) return;
    if (valueStr.includes("\0")) return;
    if (kind === "headers" && HEADER_UNSAFE_RE.test(valueStr)) return;
    pairs.push({ name: rawName, value: valueStr });
  };

  if (Array.isArray(value)) {
    for (const entry of value) {
      if (pairs.length >= MAX_MCP_ARRAY_ITEMS) break;
      if (!isRecord(entry)) continue;
      const name = readString(entry.name);
      if (!name) continue;
      pushPair(name, entry.value);
    }
    return pairs;
  }
  // Tolerate record-shaped env/headers maps used by some ACP clients.
  if (isRecord(value)) {
    for (const [name, raw] of Object.entries(value)) {
      if (pairs.length >= MAX_MCP_ARRAY_ITEMS) break;
      pushPair(name, raw);
    }
  }
  return pairs;
}

function normalizeArgs(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  const args: string[] = [];
  for (const entry of value) {
    if (args.length >= MAX_MCP_ARRAY_ITEMS) break;
    if (typeof entry !== "string") continue;
    if (entry.length > MAX_MCP_VALUE_CHARS || entry.includes("\0")) continue;
    args.push(entry);
  }
  return args;
}

/**
 * Drop malformed/unsafe entries instead of failing session creation: a broken MCP
 * server from one client should not make the whole agent session unusable.
 */
export function translateAcpMcpServersToZCode(
  value: unknown,
  logStderr?: (message: string) => void,
): ZCodeMcpServer[] {
  if (!Array.isArray(value)) return [];

  const log = logStderr ?? ((msg: string) => {
    process.stderr.write(`${msg}\n`);
  });

  const byName = new Map<string, ZCodeMcpServer>();
  for (const entry of value) {
    if (!isRecord(entry)) {
      log(`[zcode-acp] Dropped non-object MCP server entry`);
      continue;
    }
    const label = sanitizeLabelForLog(entry.name);
    const name = readString(entry.name);
    if (!name || name.length > MAX_MCP_NAME_CHARS || CONTROL_CHARS_RE.test(name)) {
      log(`[zcode-acp] Dropped invalid MCP server "${label}": invalid name`);
      continue;
    }
    if (!byName.has(name) && byName.size >= MAX_MCP_SERVERS) {
      log(`[zcode-acp] Dropped MCP server "${label}": exceeded max ${MAX_MCP_SERVERS} servers`);
      continue;
    }

    const type = readString(entry.type)?.toLowerCase();
    if (type === "http" || type === "sse") {
      const rawUrl = readString(entry.url);
      const url = rawUrl ? validateMcpHttpUrl(rawUrl) : undefined;
      if (!url) {
        log(`[zcode-acp] Dropped invalid ${type} MCP server "${label}": invalid or disallowed url`);
        continue;
      }
      byName.set(name, {
        name,
        type,
        url,
        headers: normalizeNameValuePairs(entry.headers, "headers"),
        // The ACP payload is per-session; never persist it into ZCode's
        // workspace/user MCP config (Paseo injects an agent-specific URL+token).
        isolation: "session",
      });
      continue;
    }

    // stdio is the ACP default; tolerate an explicit `type: "stdio"`.
    if (type !== undefined && type !== "stdio") {
      log(`[zcode-acp] Dropped invalid MCP server "${label}": unsupported type "${sanitizeLabelForLog(type)}"`);
      continue;
    }
    const command = readString(entry.command);
    if (!command || command.length > MAX_MCP_COMMAND_CHARS || CONTROL_CHARS_RE.test(command)) {
      log(`[zcode-acp] Dropped invalid stdio MCP server "${label}": invalid command`);
      continue;
    }
    let cwd: string | undefined;
    if (entry.cwd !== undefined) {
      const rawCwd = readString(entry.cwd);
      cwd = rawCwd ? normalizeMcpStdioCwd(rawCwd) : undefined;
      if (!cwd) {
        log(`[zcode-acp] Dropped invalid cwd for stdio MCP server "${label}"`);
      }
    }
    byName.set(name, {
      name,
      command,
      ...(cwd ? { cwd } : {}),
      args: normalizeArgs(entry.args),
      env: normalizeNameValuePairs(entry.env, "env"),
      isolation: "session",
    });
  }

  return Array.from(byName.values());
}
