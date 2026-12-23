/**
 * Verified safe `clientCapabilities` advertised by Kiteon to `stablyai/orca`.
 *
 * Intentionally excludes side-effect capabilities that change server push
 * contracts unless the corresponding client-side handlers are wired:
 * - `agent-session.current-requests.v1`
 * - `agent-session.commands-on-request.v1`
 * - `agentSession.create.message.v1`
 * - `session-tabs.tab-delta.v1`
 * - `session-tabs.split-group-placement.v1`
 */
export const ORCA_KITEON_CLIENT_CAPABILITIES: readonly string[] = [
  "agent-session.structured.v1",
  "agent-session.structured.claude.v1",
  "agent-session.structured.registered-agents.v1",
  "agent-session.structured.pi-dialogs.v1",
  "agent-session.turn-item.v1",
  "agent-session.options.optional-model.v1",
  "agent-session.coherent-model-catalog.v1",
  "agent-session.pending-send-result.v1",
  "agent-session.queued-image-cards.v1",
  "agent-session.background-task-stop.v1",
  "agent-session.background-task-row-stop.v1",
  "agent-session.background-task-child-views.v1",
  "session-tabs.authoritative-inventory.v1",
  "rpc.staged-reply.v1",
  "transport.compressed-frames.v1",
  "bots.persistent-needs-you.v1",
  "bots.item-waiting.v1",
  "items.wait-ended.v1",
];

const CAPABILITIES_UPDATE_UNSUPPORTED_CODES = new Set([
  "method_not_found",
  "client_capabilities_update_unsupported",
]);

export function isOrcaCapabilitiesUpdateUnsupported(code: string | undefined): boolean {
  return typeof code === "string" && CAPABILITIES_UPDATE_UNSUPPORTED_CODES.has(code);
}

/**
 * Per `mobile-e2ee-auth-validation.ts:171-178`, Relay + token mode for mobile
 * devices must omit `clientCapabilities` in `e2ee_auth` and negotiate via
 * `runtime.clientCapabilities.update` immediately after `e2ee_authenticated`.
 */
export function shouldIncludeCapabilitiesInAuthFrame(params: {
  clientCapabilities: readonly string[];
  authKind: "device-key" | "token";
  isRelay: boolean;
}): boolean {
  if (params.clientCapabilities.length === 0) return false;
  if (params.isRelay && params.authKind !== "device-key") return false;
  return true;
}
