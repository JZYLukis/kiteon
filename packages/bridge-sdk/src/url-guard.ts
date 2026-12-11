import net from "node:net";

export const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/;
const IPV4_MAPPED_LOOPBACK_HEX_RE = /^::ffff:7f[0-9a-f]{2}:[0-9a-f]{1,4}$/;
const IPV6_LONG_LOOPBACK_RE = /^0{1,4}(?::0{1,4}){6}:0{0,3}1$/;

/**
 * Returns true if and only if `hostname` refers to a loopback address:
 * `localhost`, IPv4 `127.0.0.0/8`, IPv6 `::1` / expanded loopback,
 * or IPv4-mapped IPv6 `::ffff:127.x.x.x` / `::ffff:7fxx:xxxx`.
 */
export function isLoopbackHostname(hostname: string): boolean {
  const clean = hostname.trim().toLowerCase().replace(/^\[|\]$/g, "");
  if (!clean) return false;
  if (clean === "localhost" || clean === "::1" || IPV6_LONG_LOOPBACK_RE.test(clean)) {
    return true;
  }
  if (net.isIPv4(clean)) {
    return clean.startsWith("127.");
  }
  if (IPV4_MAPPED_LOOPBACK_HEX_RE.test(clean)) {
    return true;
  }
  if (clean.startsWith("::ffff:")) {
    const mapped = clean.slice(7);
    return net.isIPv4(mapped) && mapped.startsWith("127.");
  }
  return false;
}

export function redactUrlForError(rawUrl: string): string {
  const trimmed = rawUrl.trim();
  if (!trimmed.includes("://")) return "[INVALID_URL]";
  let safe = trimmed.replace(/#.*$/, "#[REDACTED]");
  safe = safe.replace(/\?[^#]*/, "?[REDACTED]");
  safe = safe.replace(/:\/\/[^?#]*@/, "://[REDACTED]@");
  return safe;
}

export interface ValidateBridgeUrlOptions {
  label?: string;
  allowInsecureRemote?: boolean;
  secretHint?: string;
  allowQuery?: boolean;
}

/**
 * Validates and normalizes an HTTP/HTTPS bridge server base URL.
 * Rejects control chars, embedded credentials, query/hash fragments, non-HTTP
 * schemes, and non-loopback plaintext `http://` unless `allowInsecureRemote`
 * is explicitly true.
 */
export function validateBridgeHttpUrl(
  rawUrl: string,
  options: ValidateBridgeUrlOptions = {},
): string {
  const label = options.label ?? "Bridge server";
  if (CONTROL_CHARS_RE.test(rawUrl)) {
    throw new Error(`${label} URL must not contain control characters`);
  }
  const trimmed = rawUrl.trim();
  if (!trimmed) {
    throw new Error(`${label} URL must not be empty`);
  }
  if (trimmed.includes("?") || trimmed.includes("#")) {
    throw new Error(`${label} URL must not contain query parameters or fragments`);
  }
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new Error(`Invalid ${label} URL: ${redactUrlForError(trimmed)}`);
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw new Error(`${label} URL must use http:// or https:// (got ${parsed.protocol})`);
  }
  if (parsed.username || parsed.password) {
    const hint = options.secretHint ? `; use ${options.secretHint} instead` : "";
    throw new Error(`${label} URL must not embed credentials${hint}`);
  }
  if (parsed.search || parsed.hash) {
    throw new Error(`${label} URL must not contain query parameters or fragments`);
  }
  if (parsed.protocol === "http:" && !isLoopbackHostname(parsed.hostname) && !options.allowInsecureRemote) {
    throw new Error(
      `Refusing insecure non-loopback http:// ${label} URL "${parsed.origin}". Use https:// or enable allowInsecureRemote explicitly.`,
    );
  }
  return parsed.toString().replace(/\/+$/, "");
}

/**
 * Validates and normalizes a WebSocket (`ws://` / `wss://`) bridge server URL.
 * Enforces loopback-only plaintext `ws://` by default, rejecting non-loopback
 * plaintext `ws://` unless `allowInsecureRemote` is explicitly true.
 */
export function validateBridgeWsUrl(
  rawUrl: string,
  options: ValidateBridgeUrlOptions = {},
): string {
  const label = options.label ?? "Bridge WebSocket";
  if (CONTROL_CHARS_RE.test(rawUrl)) {
    throw new Error(`${label} URL must not contain control characters`);
  }
  const trimmed = rawUrl.trim();
  if (!trimmed) {
    throw new Error(`${label} URL must not be empty`);
  }
  if (trimmed.includes("#") || (!options.allowQuery && trimmed.includes("?"))) {
    throw new Error(
      options.allowQuery
        ? `${label} URL must not contain fragments`
        : `${label} URL must not contain query parameters or fragments`,
    );
  }
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new Error(`Invalid ${label} URL: ${redactUrlForError(trimmed)}`);
  }
  if (parsed.protocol !== "ws:" && parsed.protocol !== "wss:") {
    throw new Error(`${label} URL must use ws:// or wss:// (got ${parsed.protocol})`);
  }
  if (parsed.username || parsed.password) {
    const hint = options.secretHint ? `; use ${options.secretHint} instead` : "";
    throw new Error(`${label} URL must not embed credentials${hint}`);
  }
  if (parsed.hash || (!options.allowQuery && parsed.search)) {
    throw new Error(
      options.allowQuery
        ? `${label} URL must not contain fragments`
        : `${label} URL must not contain query parameters or fragments`,
    );
  }
  if (parsed.protocol === "ws:" && !isLoopbackHostname(parsed.hostname) && !options.allowInsecureRemote) {
    throw new Error(
      `Refusing insecure non-loopback ws:// ${label} URL "${parsed.origin}". Use wss:// or enable allowInsecureRemote explicitly.`,
    );
  }
  const serialized = parsed.toString();
  if (parsed.pathname === "/" && !parsed.search) {
    return serialized.replace(/\/+$/, "");
  }
  return serialized;
}

export function buildBasicAuthHeader(username: string, password: string, label = "Bridge"): string {
  if (CONTROL_CHARS_RE.test(password)) {
    throw new Error(`${label} password must not contain control characters`);
  }
  const cleanPass = password.trim();
  if (!cleanPass) {
    throw new Error(`${label} password must not be empty`);
  }
  if (CONTROL_CHARS_RE.test(username)) {
    throw new Error(`${label} username must not contain ':' or control characters`);
  }
  const cleanUser = username.trim();
  if (!cleanUser) {
    throw new Error(`${label} username must not be empty`);
  }
  if (cleanUser.includes(":")) {
    throw new Error(`${label} username must not contain ':' or control characters`);
  }
  return `Basic ${Buffer.from(`${cleanUser}:${cleanPass}`, "utf8").toString("base64")}`;
}

export function buildBearerAuthHeader(token: string, label = "Bridge"): string {
  if (CONTROL_CHARS_RE.test(token)) {
    throw new Error(`${label} token must not contain control characters`);
  }
  const cleanToken = token.trim();
  if (!cleanToken) {
    throw new Error(`${label} token must not be empty`);
  }
  return `Bearer ${cleanToken}`;
}
