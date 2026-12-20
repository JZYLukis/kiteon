import { execFile } from "node:child_process";
import { isLoopbackHostname } from "@kiteon/bridge-sdk";
import { buildSanitizedChildEnv } from "./child-env.js";
import { resolveCommandOnPath } from "./discovery.js";
import { resolveSpawnTarget } from "./win-spawn.js";

export const ORCA_LOCAL_PAIR_ARGS = ["pair", "--mobile", "--address", "127.0.0.1", "--environment", "local", "--json"] as const;
export const ORCA_LOCAL_PAIR_TIMEOUT_MS = 15_000;
export const ORCA_LOCAL_PAIR_MAX_BUFFER_BYTES = 256 * 1024;
export const ORCA_STRIPPED_CHILD_ENV_KEYS = ["ORCA_TERMINAL_HANDLE", "ORCA_PAIRING_CODE", "ORCA_ENVIRONMENT"] as const;

export type LocalOrcaCliErrorCode =
  | "ORCA_CLI_NOT_FOUND"
  | "ORCA_LOCAL_UNAVAILABLE"
  | "ORCA_PAIR_NON_LOOPBACK"
  | "ORCA_PAIR_INVALID_OUTPUT";

export class LocalOrcaCliError extends Error {
  readonly code: LocalOrcaCliErrorCode;
  constructor(code: LocalOrcaCliErrorCode, message: string) {
    super(message);
    this.name = "LocalOrcaCliError";
    this.code = code;
  }
}

export interface LocalOrcaCliExecOptions {
  timeout: number;
  maxBuffer: number;
  env: NodeJS.ProcessEnv;
  windowsVerbatimArguments?: boolean;
}

export interface LocalOrcaCliExecResult {
  stdout: string;
  stderr: string;
}

export type OrcaCliExecFn = (
  file: string,
  args: readonly string[],
  options: LocalOrcaCliExecOptions,
) => Promise<LocalOrcaCliExecResult>;

export interface LocalOrcaPairingOffer {
  pairingUrl?: string;
  endpoint: string;
  fingerprint?: string;
  parsed: unknown;
}

export interface FetchLocalOrcaPairingOptions {
  parseOrcaPairingInput: (rawInput: string, options?: { allowInsecureRemote?: boolean }) => unknown;
  execOrcaCli?: OrcaCliExecFn;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  nodeExecPath?: string;
  timeoutMs?: number;
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** Scrubs pairing URIs, tokens, private keys, and control chars before surfacing CLI reasons. */
export function scrubLocalOrcaCliMessage(raw: unknown): string {
  if (typeof raw !== "string") return "";
  const cleaned = raw
    .replace(/[\x00-\x1f\x7f]+/g, " ")
    .replace(/orca:\/\/pair[^\s"'<>]*/gi, "[REDACTED_PAIR_URI]")
    .replace(/(?:deviceToken|deviceEd25519PrivateKeyB64|devicePrivateKeyB64|relayInviteToken)["']?\s*[:=]\s*["']?[^\s"',;}]*/gi, "[REDACTED]")
    .replace(/\bcode=[A-Za-z0-9_-]{8,}/gi, "code=[REDACTED]")
    .replace(/\s+/g, " ")
    .trim();
  return cleaned.length > 180 ? `${cleaned.slice(0, 177)}...` : cleaned;
}

function defaultExecOrcaCli(
  file: string,
  args: readonly string[],
  options: LocalOrcaCliExecOptions,
): Promise<LocalOrcaCliExecResult> {
  return new Promise((resolve, reject) => {
    execFile(
      file,
      [...args],
      {
        shell: false,
        timeout: options.timeout,
        maxBuffer: options.maxBuffer,
        env: options.env,
        windowsHide: true,
        encoding: "utf8",
        ...(options.windowsVerbatimArguments ? { windowsVerbatimArguments: true } : {}),
      },
      (err, stdout, stderr) => {
        if (err) {
          const wrapped = err as NodeJS.ErrnoException & { stdout?: string; stderr?: string };
          wrapped.stdout = typeof stdout === "string" ? stdout : "";
          wrapped.stderr = typeof stderr === "string" ? stderr : "";
          reject(wrapped);
          return;
        }
        resolve({ stdout: typeof stdout === "string" ? stdout : "", stderr: typeof stderr === "string" ? stderr : "" });
      },
    );
  });
}

function parseJsonObject(text: string): Record<string, unknown> | null {
  let parsed: unknown;
  try { parsed = JSON.parse(text); } catch { return null; }
  if (!isPlainObject(parsed)) return null;
  return isPlainObject(parsed.result) ? parsed.result : parsed;
}

/** Extracts a JSON object payload, tolerating leading warning lines before `{`. */
function extractPayload(raw: string): Record<string, unknown> | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const direct = parseJsonObject(trimmed);
  if (direct) return direct;
  let idx = trimmed.indexOf("{");
  while (idx !== -1) {
    const candidate = parseJsonObject(trimmed.slice(idx));
    if (candidate) return candidate;
    idx = trimmed.indexOf("{", idx + 1);
  }
  return null;
}

function hasStructuredError(payload: Record<string, unknown>): boolean {
  return (
    payload.available === false ||
    payload.ok === false ||
    typeof payload.reason === "string" ||
    typeof payload.guidance === "string" ||
    typeof payload.error === "string"
  );
}

function buildUnavailableError(payload: Record<string, unknown>): LocalOrcaCliError {
  const reason = scrubLocalOrcaCliMessage(payload.reason);
  const guidance = scrubLocalOrcaCliMessage(payload.guidance);
  const errText = !reason && !guidance ? scrubLocalOrcaCliMessage(payload.error) : "";
  const detail = [reason, guidance, errText].filter(Boolean).join(" — ");
  return new LocalOrcaCliError(
    "ORCA_LOCAL_UNAVAILABLE",
    detail
      ? `Local Orca desktop app is unavailable: ${detail}`
      : "Local Orca desktop app is not running or local mobile pairing is unavailable. Start Orca Desktop and try again.",
  );
}

/**
 * Fetches a strictly loopback-only local Orca pairing offer via the official
 * `orca pair --mobile --address 127.0.0.1 --environment local --json` CLI
 * (`shell: false`, hardcoded constant args, scrubbed env, zero secret leaks).
 */
export async function fetchLocalOrcaPairingOffer(
  deps: FetchLocalOrcaPairingOptions,
): Promise<LocalOrcaPairingOffer> {
  const env = deps.env ?? process.env;
  const platform = deps.platform ?? process.platform;
  const nodeExecPath = deps.nodeExecPath ?? process.execPath;
  const timeout = Math.max(1_000, Math.min(30_000, deps.timeoutMs ?? ORCA_LOCAL_PAIR_TIMEOUT_MS));
  const execFn = deps.execOrcaCli ?? defaultExecOrcaCli;
  const childEnv = buildSanitizedChildEnv(env, undefined, ORCA_STRIPPED_CHILD_ENV_KEYS);

  let targetCommand = "orca";
  let targetArgs: readonly string[] = ORCA_LOCAL_PAIR_ARGS;
  let windowsVerbatimArguments: boolean | undefined;

  // Skip host PATH lookup when `execOrcaCli` is injected so unit tests stay isolated from host `orca.cmd`.
  if (!deps.execOrcaCli) {
    if (!resolveCommandOnPath("orca", env, platform)) {
      throw new LocalOrcaCliError(
        "ORCA_CLI_NOT_FOUND",
        "Orca CLI ('orca') was not found on PATH. Open Orca Desktop or expand manual pairing code entry.",
      );
    }
    try {
      const target = resolveSpawnTarget("orca", ORCA_LOCAL_PAIR_ARGS, { env, platform, nodeExecPath });
      targetCommand = target.command;
      targetArgs = target.args;
      windowsVerbatimArguments = target.windowsVerbatimArguments;
    } catch {
      throw new LocalOrcaCliError(
        "ORCA_LOCAL_UNAVAILABLE",
        "Unable to safely invoke the local 'orca' CLI executable. Expand manual pairing code entry instead.",
      );
    }
  }

  let execResult: LocalOrcaCliExecResult;
  try {
    execResult = await execFn(targetCommand, targetArgs, {
      timeout,
      maxBuffer: ORCA_LOCAL_PAIR_MAX_BUFFER_BYTES,
      env: childEnv,
      ...(windowsVerbatimArguments ? { windowsVerbatimArguments: true } : {}),
    });
  } catch (err) {
    if (err instanceof LocalOrcaCliError) throw err;
    const nodeErr = err as NodeJS.ErrnoException & { stdout?: string; stderr?: string; killed?: boolean };
    if (nodeErr?.code === "ENOENT") {
      throw new LocalOrcaCliError(
        "ORCA_CLI_NOT_FOUND",
        "Orca CLI ('orca') was not found on PATH. Open Orca Desktop or expand manual pairing code entry.",
      );
    }
    for (const stream of [nodeErr?.stdout, nodeErr?.stderr]) {
      if (typeof stream !== "string") continue;
      const errPayload = extractPayload(stream);
      if (errPayload && hasStructuredError(errPayload)) throw buildUnavailableError(errPayload);
    }
    throw new LocalOrcaCliError(
      "ORCA_LOCAL_UNAVAILABLE",
      nodeErr?.killed
        ? "Local Orca CLI timed out while waiting for a pairing offer. Make sure Orca Desktop is running and retry."
        : "Failed to obtain a pairing offer from the local Orca CLI. Make sure Orca Desktop is running, or expand manual pairing code entry.",
    );
  }

  const payload = extractPayload(execResult.stdout);
  if (!payload) {
    throw new LocalOrcaCliError("ORCA_PAIR_INVALID_OUTPUT", "Local Orca CLI returned invalid JSON output.");
  }
  if (payload.available === false || payload.ok === false) throw buildUnavailableError(payload);

  const pairingUrl = typeof payload.pairingUrl === "string" ? payload.pairingUrl.trim() : "";
  if (!pairingUrl || !pairingUrl.toLowerCase().startsWith("orca://pair")) {
    throw new LocalOrcaCliError("ORCA_PAIR_INVALID_OUTPUT", "Local Orca CLI did not return a valid orca://pair URL.");
  }

  let parsedUnknown: unknown;
  try {
    parsedUnknown = deps.parseOrcaPairingInput(pairingUrl, { allowInsecureRemote: false });
  } catch {
    throw new LocalOrcaCliError("ORCA_PAIR_INVALID_OUTPUT", "Local Orca CLI returned an invalid or unsupported pairing payload.");
  }

  const parsed = isPlainObject(parsedUnknown) ? parsedUnknown : null;
  const endpoint = typeof parsed?.endpoint === "string" ? parsed.endpoint.trim() : "";
  let endpointUrl: URL;
  try {
    if (!endpoint) throw new Error("missing endpoint");
    endpointUrl = new URL(endpoint);
  } catch {
    throw new LocalOrcaCliError("ORCA_PAIR_INVALID_OUTPUT", "Local Orca CLI pairing payload contains an invalid endpoint URL.");
  }

  if (!isLoopbackHostname(endpointUrl.hostname) || parsed?.requiresInsecureRemoteConfirm === true) {
    throw new LocalOrcaCliError(
      "ORCA_PAIR_NON_LOOPBACK",
      "Local Orca CLI returned a non-loopback endpoint. Automatic trust was refused; please use the manual pairing flow to verify the host key fingerprint.",
    );
  }

  return {
    pairingUrl,
    endpoint,
    ...(typeof parsed?.hostKeyFingerprint === "string" ? { fingerprint: parsed.hostKeyFingerprint } : {}),
    parsed: parsedUnknown,
  };
}
