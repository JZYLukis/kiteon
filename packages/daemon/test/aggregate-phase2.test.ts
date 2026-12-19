import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import {
  BACKEND_CAPABILITY_KEYS,
  BackendCapabilitiesSnapshot,
  WorkspaceChangesSnapshot,
  WorkspaceDescriptor,
  WorkspaceFileDiffResult,
} from "@kiteon/protocol";
import {
  AggregateSessionBackend,
  DaemonIdentityHost,
  encodeNamespacedId,
  KiteonSessionBackend,
} from "../src/index.js";

function makeCaps(
  backendId: string,
  displayName: string,
  extensions?: BackendCapabilitiesSnapshot["extensions"],
): BackendCapabilitiesSnapshot {
  const capabilities = {} as BackendCapabilitiesSnapshot["capabilities"];
  for (const k of BACKEND_CAPABILITY_KEYS) {
    capabilities[k] = { level: "native" };
  }
  return {
    schemaVersion: 1,
    backendId,
    displayName,
    continuityMode: "live_desktop",
    protocolSummary: `${displayName} proto`,
    deleteSemantics: "archive",
    capabilities,
    ...(extensions ? { extensions } : {}),
  };
}

function makeStubBackend(
  host: DaemonIdentityHost,
  opts: {
    caps: BackendCapabilitiesSnapshot;
    workspaces?: WorkspaceDescriptor[];
    getWorkspaceChanges?: KiteonSessionBackend["getWorkspaceChanges"];
    getWorkspaceFileDiff?: KiteonSessionBackend["getWorkspaceFileDiff"];
  },
): KiteonSessionBackend {
  return {
    identityStore: host.identityStore,
    issuePairingToken: (ttl) => host.issuePairingToken(ttl),
    hasValidPairingTokenId: (id) => host.hasValidPairingTokenId(id),
    verifyAndConsumePairingProof: (a, b, c) => host.verifyAndConsumePairingProof(a, b, c),
    registerConnection() {},
    unregisterConnection() {},
    listEngines: () => ({ engines: [], defaultEngineId: "default" }),
    probeEngineModels: async () => ({ engines: [], defaultEngineId: "default" }),
    listThreads: () => [],
    createThread: async () => { throw new Error("unused"); },
    renameThread: async () => { throw new Error("unused"); },
    deleteThread: async () => { throw new Error("unused"); },
    listWorkspaces: () => ({ supported: true, projects: [], workspaces: opts.workspaces ?? [] }),
    switchEngine: async () => { throw new Error("unused"); },
    subscribeThread: async () => { throw new Error("unused"); },
    getThreadHistory: async () => { throw new Error("unused"); },
    unsubscribeThread() {},
    sendPrompt: async () => ({ accepted: true }),
    cancelTurn: () => ({ cancelled: true }),
    replyPermission: () => ({ resolved: true }),
    setMode: async () => ({ configOptions: [], availableCommands: [] }),
    setConfigOption: async () => ({ configOptions: [], availableCommands: [] }),
    getCapabilities: () => opts.caps,
    ...(opts.getWorkspaceChanges ? { getWorkspaceChanges: opts.getWorkspaceChanges } : {}),
    ...(opts.getWorkspaceFileDiff ? { getWorkspaceFileDiff: opts.getWorkspaceFileDiff } : {}),
    shutdown: async () => {},
  };
}

describe("AggregateSessionBackend Phase 2A extensions", () => {
  it("namespaces parentWorkspaceId, preserves workspace metadata, merges extensions by OR, and routes workspace diff RPCs", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-agg-p2-"));
    try {
      const host = new DaemonIdentityHost(tmpDir, "Agg P2 Host");
      let receivedWsId: string | undefined;
      let receivedDiffPath: string | undefined;
      let receivedThreadId: string | undefined;

      const orcaBackend = makeStubBackend(host, {
        caps: makeCaps("orca", "Orca", { workspaceDiff: true, resolvedByDevice: true }),
        workspaces: [
          {
            workspaceId: "wt_parent",
            title: "Parent",
            cwd: "/repo",
            kind: "worktree",
            projectId: "proj_1",
            dirtyCount: 3,
            unread: true,
            reviewBadge: { kind: "pr", number: 12, state: "open", checks: "passing", url: "https://github.com/org/repo/pull/12" },
          },
          {
            workspaceId: "wt_child",
            title: "Child",
            cwd: "/repo-child",
            kind: "worktree",
            projectId: "proj_1",
            parentWorkspaceId: "wt_parent",
          },
          {
            workspaceId: "wt_bot",
            title: "Assistant",
            cwd: "/bot",
            kind: "directory",
            category: "assistant",
          },
        ],
        getWorkspaceChanges: async (opts): Promise<WorkspaceChangesSnapshot> => {
          receivedWsId = opts.workspaceId;
          return {
            supported: true,
            workspaceId: opts.workspaceId ?? "wt_parent",
            branch: "main",
            entries: [{ path: "src/index.ts", status: "modified", area: "unstaged", additions: 2, deletions: 1 }],
          };
        },
        getWorkspaceFileDiff: async (opts): Promise<WorkspaceFileDiffResult> => {
          receivedThreadId = opts.threadId;
          receivedDiffPath = opts.path;
          return {
            kind: "text",
            diff: { path: opts.path, oldText: "a\n", newText: "b\n" },
          };
        },
      });

      const acpBackend = makeStubBackend(host, {
        caps: makeCaps("acp", "ACP"),
      });

      const agg = await AggregateSessionBackend.create({
        identityHost: host,
        connectors: [
          {
            connectorId: "orca",
            displayName: "Orca",
            continuityMode: "live_desktop",
            protocolSummary: "Orca",
            deleteSemantics: "archive",
            create: async () => orcaBackend,
          },
          {
            connectorId: "acp",
            displayName: "ACP",
            continuityMode: "headless_local",
            protocolSummary: "ACP",
            deleteSemantics: "delete",
            create: async () => acpBackend,
          },
        ],
      });

      try {
        const caps = await agg.getCapabilities();
        assert.deepEqual(caps.extensions, { workspaceDiff: true, resolvedByDevice: true });
        const orcaSummary = caps.connectors?.find((c) => c.connectorId === "orca");
        const acpSummary = caps.connectors?.find((c) => c.connectorId === "acp");
        assert.deepEqual(orcaSummary?.extensions, { workspaceDiff: true, resolvedByDevice: true });
        assert.equal(acpSummary?.extensions, undefined);

        const dir = await agg.listWorkspaces();
        const parent = dir.workspaces.find((w) => w.workspaceId === encodeNamespacedId("orca", "wt_parent"));
        const child = dir.workspaces.find((w) => w.workspaceId === encodeNamespacedId("orca", "wt_child"));
        const bot = dir.workspaces.find((w) => w.workspaceId === encodeNamespacedId("orca", "wt_bot"));
        assert.equal(parent?.dirtyCount, 3);
        assert.equal(parent?.unread, true);
        assert.equal(parent?.reviewBadge?.number, 12);
        assert.equal(child?.parentWorkspaceId, encodeNamespacedId("orca", "wt_parent"));
        assert.equal(bot?.category, "assistant");

        const changes = await agg.getWorkspaceChanges({ workspaceId: encodeNamespacedId("orca", "wt_parent") });
        assert.equal(receivedWsId, "wt_parent");
        assert.equal(changes.supported, true);
        assert.equal(changes.workspaceId, encodeNamespacedId("orca", "wt_parent"));

        const fileDiff = await agg.getWorkspaceFileDiff({
          threadId: encodeNamespacedId("orca", "sess_1"),
          path: "src/index.ts",
        });
        assert.equal(receivedThreadId, "sess_1");
        assert.equal(receivedDiffPath, "src/index.ts");
        assert.equal(fileDiff.kind, "text");

        // Unsupported connector gracefully returns supported: false for changes
        const acpChanges = await agg.getWorkspaceChanges({ workspaceId: encodeNamespacedId("acp", "ws_1") });
        assert.deepEqual(acpChanges, { supported: false, entries: [] });

        await assert.rejects(
          () => agg.getWorkspaceFileDiff({ workspaceId: encodeNamespacedId("acp", "ws_1"), path: "a.ts" }),
          (err: { code?: string }) => err.code === "UNSUPPORTED_BY_BACKEND",
        );

        // Cross-connector mismatch MUST be rejected with INVALID_MESSAGE
        await assert.rejects(
          () =>
            agg.getWorkspaceChanges({
              workspaceId: encodeNamespacedId("orca", "wt_parent"),
              threadId: encodeNamespacedId("acp", "t_1"),
            }),
          (err: { code?: string }) => err.code === "INVALID_MESSAGE",
        );
      } finally {
        await agg.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
