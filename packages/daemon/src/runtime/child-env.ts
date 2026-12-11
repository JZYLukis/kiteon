/**
 * Environment sanitization for child subprocesses spawned by Kiteon Daemon
 * (ACP engines and managed loopback bridge servers).
 *
 * Strips Kiteon daemon credentials and cross-connector secrets so third-party
 * CLIs never inherit relay tokens, bridge passwords, or internal daemon vars.
 */

const STRIPPED_EXACT_ENV_KEYS = new Set<string>([
  "KITEON_RELAY_TOKEN",
  "RELAY_ACCESS_TOKEN",
  "PASEO_PASSWORD",
  "OPENCODE_SERVER_PASSWORD",
  "OPENCODE_SERVER_USERNAME",
  "QWEN_SERVER_TOKEN",
  "KITEON_IPC_SECRET",
]);

function shouldStripEnvKey(key: string): boolean {
  const upper = key.toUpperCase();
  if (STRIPPED_EXACT_ENV_KEYS.has(upper)) {
    return true;
  }
  if (upper.startsWith("KITEON_")) {
    return true;
  }
  return false;
}

export function buildSanitizedChildEnv(
  baseEnv: NodeJS.ProcessEnv = process.env,
  overrides?: Record<string, string | undefined>,
  extraStripKeys?: Iterable<string>,
): NodeJS.ProcessEnv {
  const extraUpper = extraStripKeys
    ? new Set(Array.from(extraStripKeys, (k) => k.trim().toUpperCase()).filter(Boolean))
    : undefined;
  const out: NodeJS.ProcessEnv = {};
  for (const [key, value] of Object.entries(baseEnv)) {
    if (value === undefined) continue;
    if (shouldStripEnvKey(key)) continue;
    if (extraUpper?.has(key.toUpperCase())) continue;
    out[key] = value;
  }
  if (overrides) {
    for (const [key, value] of Object.entries(overrides)) {
      if (value === undefined) {
        delete out[key];
      } else {
        out[key] = value;
      }
    }
  }
  return out;
}
