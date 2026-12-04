import crypto from "node:crypto";

const FORBIDDEN_KEYS = new Set(["__proto__", "constructor", "prototype"]);

export const CONSOLE_COOKIE_NAME = "kiteon_console";

export const CONSOLE_SECURITY_HEADERS: Readonly<Record<string, string>> = Object.freeze({
  "Content-Security-Policy": "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
  "Cache-Control": "no-store",
  "X-Frame-Options": "DENY",
});

export function buildConsoleHeaders(
  extra: Record<string, string | string[]> = {},
): Record<string, string | string[]> {
  return {
    ...CONSOLE_SECURITY_HEADERS,
    ...extra,
  };
}

/**
 * Strictly validates the HTTP `Host` header against exact loopback host + bound port.
 * Defends against DNS rebinding attacks targeting `127.0.0.1` / `localhost`.
 */
export function isValidLoopbackHostHeader(
  hostHeader: string | undefined,
  expectedPort: number,
): boolean {
  if (typeof hostHeader !== "string" || !Number.isInteger(expectedPort) || expectedPort <= 0) {
    return false;
  }
  const normalized = hostHeader.toLowerCase();
  if (normalized === `127.0.0.1:${expectedPort}` || normalized === `localhost:${expectedPort}`) {
    return true;
  }
  if (expectedPort === 80 && (normalized === "127.0.0.1" || normalized === "localhost")) {
    return true;
  }
  return false;
}

/**
 * Strictly validates the HTTP `Origin` header on mutating requests against the
 * exact `http://127.0.0.1:<port>` or `http://localhost:<port>` origin.
 * Rejects missing `Origin`, `null`, cross-site, and cross-port localhost origins
 * (because browsers share cookies across ports on localhost even with SameSite=Strict).
 */
export function isValidLoopbackOriginHeader(
  originHeader: string | undefined,
  expectedPort: number,
): boolean {
  if (typeof originHeader !== "string" || !Number.isInteger(expectedPort) || expectedPort <= 0) {
    return false;
  }
  const normalized = originHeader.toLowerCase();
  if (
    normalized === `http://127.0.0.1:${expectedPort}` ||
    normalized === `http://localhost:${expectedPort}`
  ) {
    return true;
  }
  if (
    expectedPort === 80 &&
    (normalized === "http://127.0.0.1" || normalized === "http://localhost")
  ) {
    return true;
  }
  return false;
}

export function isJsonContentType(contentType: string | undefined): boolean {
  if (typeof contentType !== "string") return false;
  const mediaType = contentType.split(";", 1)[0]?.trim().toLowerCase();
  return mediaType === "application/json";
}

export function timingSafeStringEqual(a: string, b: string): boolean {
  const bufA = Buffer.from(a, "utf8");
  const bufB = Buffer.from(b, "utf8");
  if (bufA.length !== bufB.length) {
    // Perform a dummy constant-time compare to avoid early length shortcut timing skew
    crypto.timingSafeEqual(bufA, bufA);
    return false;
  }
  return crypto.timingSafeEqual(bufA, bufB);
}

export function parseCookieHeader(cookieHeader: string | undefined): Record<string, string> {
  const out: Record<string, string> = Object.create(null) as Record<string, string>;
  if (typeof cookieHeader !== "string" || cookieHeader.length === 0 || cookieHeader.length > 8192) {
    return out;
  }
  for (const part of cookieHeader.split(";")) {
    const eqIdx = part.indexOf("=");
    if (eqIdx <= 0) continue;
    const name = part.slice(0, eqIdx).trim();
    const val = part.slice(eqIdx + 1).trim();
    if (!name || FORBIDDEN_KEYS.has(name)) continue;
    out[name] = val;
  }
  return out;
}

export function parseCookieValues(cookieHeader: string | undefined, targetName: string): string[] {
  if (
    typeof cookieHeader !== "string" ||
    cookieHeader.length === 0 ||
    cookieHeader.length > 8192 ||
    !targetName ||
    FORBIDDEN_KEYS.has(targetName)
  ) {
    return [];
  }
  const values: string[] = [];
  for (const part of cookieHeader.split(";")) {
    const eqIdx = part.indexOf("=");
    if (eqIdx <= 0) continue;
    const name = part.slice(0, eqIdx).trim();
    if (name !== targetName) continue;
    const val = part.slice(eqIdx + 1).trim();
    if (val) {
      values.push(val);
      if (values.length >= 32) break;
    }
  }
  return values;
}

export function stripForbiddenObjectKeys(value: unknown, depth = 0): unknown {
  if (depth > 16 || value === null || typeof value !== "object") {
    return value;
  }
  if (Array.isArray(value)) {
    return value.map((item) => stripForbiddenObjectKeys(item, depth + 1));
  }
  const clean: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
    if (FORBIDDEN_KEYS.has(k)) continue;
    clean[k] = stripForbiddenObjectKeys(v, depth + 1);
  }
  return clean;
}
