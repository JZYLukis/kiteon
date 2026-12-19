import http from "node:http";
import https from "node:https";
import { isLoopbackHostname, ManagedServerState } from "./managed-servers.js";
import type { LiveHandshakeProbeItem } from "./daemon-hub.js";

export interface HttpBridgeProbeInput {
  kind: "opencode" | "qwen";
  displayName: string;
  baseUrl: string;
  healthPath: string;
  headers: Record<string, string>;
  allowInsecureRemote: boolean;
  managedState: ManagedServerState;
  managedError?: string;
  redactText: (text: string) => string;
}

export function probeHttpBridgeEndpoint(input: HttpBridgeProbeInput): Promise<LiveHandshakeProbeItem> {
  const started = Date.now();
  const targetUrl = `${input.baseUrl.replace(/\/+$/, "")}${input.healthPath}`;
  return new Promise<LiveHandshakeProbeItem>((resolve) => {
    let settled = false;
    let timer: NodeJS.Timeout | undefined;
    const finish = (item: LiveHandshakeProbeItem) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      resolve(item);
    };
    let parsed: URL;
    try {
      parsed = new URL(targetUrl);
    } catch {
      finish({
        id: input.kind,
        name: input.displayName,
        kind: input.kind,
        ok: false,
        latencyMs: Date.now() - started,
        verificationTier: "contract_verified",
        authRequired: false,
        managedState: input.managedState,
        error: "Invalid server URL",
      });
      return;
    }
    if (parsed.protocol === "http:" && !isLoopbackHostname(parsed.hostname) && !input.allowInsecureRemote) {
      finish({
        id: input.kind,
        name: input.displayName,
        kind: input.kind,
        ok: false,
        latencyMs: Date.now() - started,
        verificationTier: "contract_verified",
        authRequired: false,
        managedState: input.managedState,
        error: "Refused plaintext http:// probe to non-loopback host (use https:// or enable allowInsecureRemote)",
      });
      return;
    }
    const transport = parsed.protocol === "https:" ? https : http;
    const req = transport.request(
      parsed,
      { method: "GET", timeout: 4_000, headers: { Accept: "application/json", ...input.headers } },
      (res) => {
        res.resume();
        const code = res.statusCode ?? 0;
        const authRequired = code === 401 || code === 403;
        const ok = code >= 200 && code < 300;
        finish({
          id: input.kind,
          name: input.displayName,
          kind: input.kind,
          ok,
          latencyMs: Date.now() - started,
          verificationTier: "contract_verified",
          authRequired,
          managedState: input.managedState,
          ...(ok
            ? {}
            : {
                error: authRequired
                  ? `Server requires credentials (HTTP ${code})`
                  : `Unexpected HTTP status ${code}`,
              }),
        });
      },
    );
    timer = setTimeout(() => {
      req.destroy(new Error("Health check timed out"));
    }, 4_500);
    timer.unref();
    req.on("timeout", () => req.destroy(new Error("Health check timed out")));
    req.on("error", (err) => {
      finish({
        id: input.kind,
        name: input.displayName,
        kind: input.kind,
        ok: false,
        latencyMs: Date.now() - started,
        verificationTier: "contract_verified",
        authRequired: false,
        managedState: input.managedState,
        error: input.redactText(input.managedError || err.message),
      });
    });
    req.end();
  });
}
