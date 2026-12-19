export type DaemonLogLevel = "info" | "warn" | "error";
export type DaemonLogCategory = "daemon" | "backend" | "relay" | "console" | "security" | "tray";

export interface DaemonLogEntry {
  id: number;
  ts: number;
  level: DaemonLogLevel;
  category: DaemonLogCategory;
  message: string;
}

const MAX_LOG_ENTRIES = 300;
const MAX_LOG_MESSAGE_CHARS = 2048;

const SECRET_PATTERNS: Array<{ re: RegExp; replacement: string }> = [
  // Pairing URIs and query parameters containing sensitive tokens/passwords
  {
    re: /([?&](?:tok|token|pairingToken|accessToken|password|secret|key|auth)=)[^&\s"'<>]+/gi,
    replacement: "$1[REDACTED]",
  },
  // URLs with embedded scheme://user:pass@ credentials
  {
    re: /([a-zA-Z][a-zA-Z0-9+.-]*:\/\/)([^/\s@"'<>:]+:[^/\s@"'<>]+)@/g,
    replacement: "$1[REDACTED]@",
  },
  // JSON / key-value secret fields
  {
    re: /("(?:accessToken|relayToken|paseoPassword|opencodePassword|qwenToken|password|pairingToken|pairingProof|ipcSecret|launchToken|identityPrivateKey|secret|deviceToken|deviceEd25519PrivateKeyB64|deviceProofB64|inviteToken|relayInviteToken)"\s*:\s*")[^"]*(")/gi,
    replacement: "$1[REDACTED]$2",
  },
  // Orca pairing URIs
  {
    re: /orca:\/\/pair[^\s"'<>]+/gi,
    replacement: "orca://pair?[REDACTED]",
  },
  // HTTP headers & cookies
  {
    re: /((?:authorization\s*:\s*(?:bearer|basic)\s+|x-kiteon-ipc\s*:\s*|cookie\s*:\s*[^\r\n]*?kiteon_console=))[^\s;,"']+/gi,
    replacement: "$1[REDACTED]",
  },
  // Environment variable assignments
  {
    re: /\b((?:KITEON_RELAY_TOKEN|PASEO_PASSWORD|OPENCODE_SERVER_PASSWORD|QWEN_SERVER_TOKEN|RELAY_ACCESS_TOKEN|KITEON_IPC_SECRET)=)[^\s"'`]+/g,
    replacement: "$1[REDACTED]",
  },
];

export function redactSensitiveText(
  input: string,
  dynamicSecrets?: Iterable<string>,
): string {
  let out = input;
  if (dynamicSecrets) {
    for (const secret of dynamicSecrets) {
      if (typeof secret !== "string") continue;
      const trimmed = secret.trim();
      if (trimmed.length < 6) continue;
      if (out.includes(trimmed)) {
        out = out.split(trimmed).join("[REDACTED]");
      }
      const encoded = encodeURIComponent(trimmed);
      if (encoded !== trimmed && out.includes(encoded)) {
        out = out.split(encoded).join("[REDACTED]");
      }
    }
  }
  for (const { re, replacement } of SECRET_PATTERNS) {
    out = out.replace(re, replacement);
  }
  return out;
}

/**
 * Bounded, auto-redacting diagnostic log buffer shared by the daemon runtime
 * and the local management console.
 */
export class DaemonLogHub {
  private readonly maxEntries: number;
  private readonly entries: DaemonLogEntry[] = [];
  private readonly pinnedSecrets = new Set<string>();
  private readonly configSecrets = new Set<string>();
  private readonly ephemeralSecrets = new Set<string>();
  private nextId = 1;

  constructor(maxEntries = MAX_LOG_ENTRIES) {
    this.maxEntries = Math.max(20, maxEntries);
  }

  pinRedactedSecret(secret: string | undefined): void {
    if (typeof secret !== "string") return;
    const trimmed = secret.trim();
    if (trimmed.length >= 6) {
      this.pinnedSecrets.add(trimmed);
    }
  }

  setRedactedSecrets(secrets: Iterable<string | undefined>): void {
    this.configSecrets.clear();
    for (const s of secrets) {
      if (typeof s === "string") {
        const trimmed = s.trim();
        if (trimmed.length >= 6) {
          this.configSecrets.add(trimmed);
        }
      }
    }
  }

  addRedactedSecret(secret: string | undefined): void {
    if (typeof secret !== "string") return;
    const trimmed = secret.trim();
    if (trimmed.length < 6) return;
    this.ephemeralSecrets.delete(trimmed);
    this.ephemeralSecrets.add(trimmed);
    if (this.ephemeralSecrets.size > 256) {
      const oldest = this.ephemeralSecrets.values().next().value;
      if (oldest !== undefined) {
        this.ephemeralSecrets.delete(oldest);
      }
    }
  }

  private *allSecrets(): Iterable<string> {
    yield* this.pinnedSecrets;
    yield* this.configSecrets;
    yield* this.ephemeralSecrets;
  }

  redactText(input: string): string {
    return redactSensitiveText(input, this.allSecrets());
  }

  log(level: DaemonLogLevel, category: DaemonLogCategory, message: string): DaemonLogEntry {
    const clean = this.redactText(message).replace(/\r\n?/g, "\n");
    const bounded =
      clean.length > MAX_LOG_MESSAGE_CHARS ? `${clean.slice(0, MAX_LOG_MESSAGE_CHARS)}…` : clean;
    const entry: DaemonLogEntry = {
      id: this.nextId++,
      ts: Date.now(),
      level,
      category,
      message: bounded,
    };
    this.entries.push(entry);
    if (this.entries.length > this.maxEntries) {
      this.entries.splice(0, this.entries.length - this.maxEntries);
    }
    return entry;
  }

  info(category: DaemonLogCategory, message: string): DaemonLogEntry {
    return this.log("info", category, message);
  }

  warn(category: DaemonLogCategory, message: string): DaemonLogEntry {
    return this.log("warn", category, message);
  }

  error(category: DaemonLogCategory, message: string): DaemonLogEntry {
    return this.log("error", category, message);
  }

  list(options?: { limit?: number; level?: DaemonLogLevel }): DaemonLogEntry[] {
    let items = this.entries;
    if (options?.level) {
      items = items.filter((e) => e.level === options.level);
    }
    const limit = options?.limit && options.limit > 0 ? Math.min(options.limit, this.maxEntries) : this.maxEntries;
    return items.slice(-limit).map((e) => ({ ...e }));
  }

  clear(): void {
    this.entries.length = 0;
  }
}
