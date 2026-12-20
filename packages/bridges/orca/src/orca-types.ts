export type OrcaCipherSuite = "xsalsa20-poly1305" | "aes-256-gcm";
export type OrcaTransportKind = "direct" | "relay";
export type OrcaEndpointKind = "loopback" | "lan" | "remote_tls";
export type OrcaAuthKind = "device-key" | "token";

export interface OrcaHostDescriptor {
  installationId: string;
  machineBinding?: string;
}

export interface OrcaRelayDescriptor {
  url?: string;
  hostId?: string;
  inviteToken?: string;
  inviteExpiresAt?: number;
}

export interface OrcaPairingPayloadV2 {
  v: 2;
  endpoint: string;
  publicKeyB64: string;
  deviceToken?: string;
  scope?: string;
  host?: OrcaHostDescriptor;
  relay?: OrcaRelayDescriptor;
  deviceLabel?: string;
}

export interface OrcaPairingCredentials {
  version: 1;
  v: 2;
  endpoint: string;
  endpointKind: OrcaEndpointKind;
  hostPublicKeyB64: string;
  hostKeyFingerprint: string;
  authKind: OrcaAuthKind;
  deviceId?: string;
  credentialRevision?: number;
  deviceEd25519PublicKeyB64?: string;
  deviceEd25519PrivateKeyB64?: string;
  deviceToken?: string;
  scope?: string;
  installationId?: string;
  machineBinding?: string;
  hasRelay: boolean;
  relayHostId?: string;
  relayUrl?: string;
  relayInviteToken?: string;
  relayInviteExpiresAt?: number;
  preferredCipher: OrcaCipherSuite;
  v2Latched: true;
  pairedAt: number;
  updatedAt: number;
}

export interface PublicOrcaPairingStatus {
  paired: boolean;
  authKind?: OrcaAuthKind;
  endpoint?: string;
  endpointKind?: OrcaEndpointKind;
  hostKeyFingerprint?: string;
  scope?: string;
  hasRelay?: boolean;
  installationIdPrefix?: string;
  deviceId?: string;
  preferredCipher?: OrcaCipherSuite;
  pairedAt?: number;
  updatedAt?: number;
}

export interface OrcaParsedPairing {
  endpoint: string;
  endpointKind: OrcaEndpointKind;
  hostPublicKeyB64: string;
  hostPublicKeyBytes: Uint8Array;
  hostKeyFingerprint: string;
  deviceToken: string;
  scope?: string;
  host?: OrcaHostDescriptor;
  installationIdPrefix?: string;
  hasRelay: boolean;
  relay?: OrcaRelayDescriptor;
  requiresInsecureRemoteConfirm: boolean;
}

export interface OrcaStatusResult {
  protocolVersion?: number;
  capabilities?: string[];
  desktopHostId?: string;
  installationId?: string;
  appVersion?: string;
  hostName?: string;
  deviceId?: string;
  scope?: string;
  [key: string]: unknown;
}

export interface OrcaRpcErrorPayload {
  code: string;
  message: string;
  data?: unknown;
}

export interface OrcaRpcResponse {
  id: string;
  ok: boolean;
  result?: unknown;
  error?: OrcaRpcErrorPayload;
}

export interface OrcaAgentCapabilities {
  rewind: boolean;
  portableRewind?: true;
  compact: boolean;
  threadGoal: boolean;
  mcpServers?: true;
  contextUsage: boolean;
  imagePrompts: boolean;
  fork?: "checkpoint" | "tip" | "portable";
  portableFork?: true;
  steering: "inject" | "queue";
  approvalEnforcement: "provider" | "orca";
}

export interface OrcaRegisteredAgent {
  agent: string;
  capabilities: OrcaAgentCapabilities;
  managedRuntime?: true;
}

export interface OrcaEffortOption {
  value: string;
  label: string;
  description?: string;
}

export interface OrcaModelOption {
  id: string;
  label: string;
  description?: string;
  isDefault?: boolean;
  efforts?: OrcaEffortOption[];
  defaultEffort?: string;
  declaredDefaultEffort?: string;
  chatEfforts?: OrcaEffortOption[];
  effortsKnown?: boolean;
  supportsFastMode?: boolean;
  defaultFastMode?: boolean;
  supportsAutoMode?: boolean;
  serviceTiers?: string[];
}

export interface OrcaModelCatalogResult {
  origin: "unknown" | "live-session" | "probe";
  listingInProgress?: true;
  waitExpired?: true;
  unavailable?: { code?: string; message?: string };
  models?: OrcaModelOption[];
  fastModeSupport?: { supported: boolean; reason?: string };
  fetchedAt?: number;
}

export interface OrcaSessionOptionsCurrent {
  model?: string;
  reportedModel?: string;
  effort?: string;
  reportedEffort?: string;
  fastMode?: boolean;
  fastModeState?: "off" | "cooldown" | "on";
  serviceTier?: string;
  interactionMode?: "default" | "plan";
  permissionMode?: string;
  reportedPermissionMode?: string | null;
  confirmed?: readonly string[];
  defaulted?: readonly ("model" | "effort")[];
}

export interface OrcaSessionOptionsResult {
  models: OrcaModelOption[];
  modelsKnown?: false;
  listedModelIds?: string[];
  sessionNeverStarted?: boolean;
  acceptsImages?: boolean;
  steering?: "inject" | "queue";
  fastModeSupport?: { supported: boolean; reason?: string };
  current?: OrcaSessionOptionsCurrent;
  conversationCommands?: ReadonlyArray<string | { name?: string; description?: string }>;
  contextUsage?: {
    current?: {
      window?: { tokens?: number };
      used?:
        | { kind: "report"; usedTokens?: number; windowTokens?: number }
        | {
            kind: "estimate";
            usage?: {
              inputTokens?: number;
              cacheCreationInputTokens?: number;
              cacheReadInputTokens?: number;
            };
          }
        | { kind: "percentage"; percentage?: number }
        | { kind: "unknown" };
    };
    used?: number;
    limit?: number;
    total?: number;
    window?: number;
  };
}

export interface OrcaJournalTextAppend {
  from: number;
  text: string;
}

export interface OrcaJournalRenderItem {
  itemId: string;
  revision: number;
  body: Record<string, unknown>;
  sequence: number;
  sequenceIndex?: number;
  observedAt: number;
  agentId?: string;
  parentAgentId?: string;
  providerParentRef?: string;
  producerKind?: "agent" | "background";
  attempt?: number;
  recovered?: true;
  recoveredAt?: number;
  turnScope?: { kind: "turn"; turnItemId: string } | { kind: "thread" };
  shortened?: true;
  textAppend?: OrcaJournalTextAppend;
}

export interface OrcaJournalCursor {
  epoch: string;
  sequence: number;
}

export interface OrcaSessionStatusSummary {
  sessionId: string;
  agent?: string;
  status?: string;
  stopping?: boolean;
  steering?: "inject" | "queue";
  awaitsApproval?: boolean | Record<string, unknown>;
  awaitsAnswer?: boolean;
  awaitsQuestion?: boolean | Record<string, unknown>;
  asyncQuestionsSkippedThrough?: string;
  awaitsBlockingQuestion?: Record<string, unknown>;
  latestPrompt?: string | Record<string, unknown>;
  conversationName?: string;
  title?: string;
  preview?: string;
  updatedAt?: number;
  createdAt?: number;
  worktree?: string;
  options?: OrcaSessionOptionsCurrent;
  keepRunningOnClose?: boolean;
}

export interface OrcaSessionTab {
  id?: string;
  tabId?: string;
  sessionId?: string;
  type?: string;
  kind?: string;
  title?: string;
  agent?: string;
  worktree?: string;
  isActive?: boolean;
  isPinned?: boolean;
  isUnread?: boolean;
  chatStatus?: { state?: string; updatedAt?: number };
  updatedAt?: number;
  createdAt?: number;
  pinned?: boolean;
  unread?: boolean;
  botHome?: boolean;
}

export interface OrcaSessionTabsSnapshot {
  worktree: string;
  tabs: OrcaSessionTab[];
  activeTabId: string | null;
  activeGroupId?: string | null;
  publicationEpoch?: string;
  snapshotVersion?: number;
}

export interface OrcaLinkedPR {
  number: number;
  state: string;
  title?: string;
  url?: string;
  checksStatus?: string;
  checksSummary?: string;
}

export interface OrcaResolvedByDevice {
  kind: "current" | "named";
  name?: string;
}

export interface OrcaJournalResolution {
  state?: "pending" | "resolved" | "cancelled";
  selectedOptionId?: string | null;
  answers?: unknown;
  feedback?: string | null;
  resolvedBy?: string | null;
  resolvedByDevice?: OrcaResolvedByDevice;
  resolvedAt?: number | null;
  cancelCause?: string | null;
}

export interface OrcaGitStatusEntry {
  path: string;
  status?: string;
  area?: string;
  oldPath?: string;
  added?: number;
  removed?: number;
  conflictKind?: string;
  conflictStatus?: string;
  binary?: boolean;
}

export interface OrcaGitStatusResult {
  entries?: OrcaGitStatusEntry[];
  branch?: string;
  head?: string;
  upstreamStatus?: string;
  conflictOperation?: string;
  readError?: string;
}

export type OrcaGitDiffResult =
  | {
      kind: "text";
      originalContent?: string;
      modifiedContent?: string;
      originalIsBinary?: boolean;
      modifiedIsBinary?: boolean;
    }
  | {
      kind: "binary";
      isImage?: boolean;
      mimeType?: string;
      modifiedDeleted?: boolean;
      tooLarge?: boolean;
    };

export interface OrcaAgentListVerdict {
  listed: boolean;
  status?: string;
  unread?: boolean;
  sortAt?: number;
  title?: string;
  clearable?: boolean;
  childOf?: string;
  foldedChild?: boolean;
}

export interface OrcaWorktreeAgentRow {
  paneKey?: string;
  orcaSessionId?: string;
  parentPaneKey?: string | null;
  activity?: OrcaAgentListVerdict;
}

export interface OrcaAgentRowMeta {
  parentPaneKey?: string | null;
  listed?: boolean;
  childOf?: string;
  foldedChild?: boolean;
  verdictTitle?: string;
}

export interface OrcaWorktreeRecord {
  id: string;
  path: string;
  repoId?: string;
  projectId?: string;
  displayName?: string;
  branch?: string;
  isArchived?: boolean;
  workspaceKind?: "git" | "folder-workspace";
  parentWorktreeId?: string | null;
  linkedPR?: OrcaLinkedPR | null;
  linkedGitLabMR?: number | null;
  unread?: boolean;
  botHome?: boolean;
  bot?: string;
  updatedAt?: number;
  createdAt?: number;
  pinned?: boolean;
  agents?: OrcaWorktreeAgentRow[];
}

export interface OrcaProjectRecord {
  id: string;
  displayName: string;
  sourceRepoIds: string[];
}

export interface OrcaRepoRecord {
  id: string;
  path: string;
  displayName: string;
}

export interface OrcaFolderWorkspaceRecord {
  id: string;
  projectGroupId?: string;
  projectId?: string;
  folderPath: string;
  name: string;
  isArchived: boolean;
  botHome?: boolean;
}

export interface OrcaMutationEnvelope {
  sessionId: string;
  clientOperationId: string;
  expectedRuntimeFence: number | null;
  payloadFingerprint: string;
}

export function salvagedOptionalString(value: unknown, maxLen = 4096): string | undefined {
  if (typeof value !== "string") return undefined;
  if (value.length === 0) return undefined;
  return value.length > maxLen ? value.slice(0, maxLen) : value;
}

export function salvagedOptionalNumber(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

export function salvagedOptionalBoolean(value: unknown): boolean | undefined {
  return typeof value === "boolean" ? value : undefined;
}

export function salvagedStringArray(value: unknown, maxItems = 256): string[] {
  if (!Array.isArray(value)) return [];
  const out: string[] = [];
  for (const entry of value) {
    if (typeof entry === "string") {
      out.push(entry);
      if (out.length >= maxItems) break;
    }
  }
  return out;
}

export function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

export function isExactRecord(value: unknown, expectedKeys: readonly string[]): value is Record<string, unknown> {
  if (!isPlainObject(value)) return false;
  const actual = Object.keys(value).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  const expected = [...expectedKeys].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  if (actual.length !== expected.length) return false;
  for (let i = 0; i < actual.length; i += 1) {
    if (actual[i] !== expected[i]) return false;
  }
  return true;
}

const CANONICAL_BASE64_RE = /^[A-Za-z0-9+/]*={0,2}$/;
const CANONICAL_BASE64URL_RE = /^[A-Za-z0-9_-]+$/;

export function decodeCanonicalBase64(input: unknown, expectedBytes?: number): Uint8Array | null {
  if (typeof input !== "string" || input.length === 0) return null;
  if (input.length % 4 !== 0) return null;
  if (!CANONICAL_BASE64_RE.test(input)) return null;
  const buf = Buffer.from(input, "base64");
  if (buf.toString("base64") !== input) return null;
  if (expectedBytes !== undefined && buf.byteLength !== expectedBytes) return null;
  return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
}

export function encodeCanonicalBase64(bytes: Uint8Array): string {
  return Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString("base64");
}

export function decodeCanonicalBase64Url(input: unknown, expectedBytes?: number): Uint8Array | null {
  if (typeof input !== "string" || input.length === 0) return null;
  if (!CANONICAL_BASE64URL_RE.test(input)) return null;
  if (input.length % 4 === 1) return null;
  const padded = input.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (input.length % 4)) % 4);
  const buf = Buffer.from(padded, "base64");
  if (buf.toString("base64url") !== input) return null;
  if (expectedBytes !== undefined && buf.byteLength !== expectedBytes) return null;
  return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
}

export function encodeCanonicalBase64Url(bytes: Uint8Array): string {
  return Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString("base64url");
}
