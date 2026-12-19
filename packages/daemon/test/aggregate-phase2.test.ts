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

  it("P1-1 & P2-5: RPC_TIMEOUT on diff/changes never evicts connector slot, offline slot does not pollute extensions, and rewriteThread keeps assistant metadata", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-agg-timeout-"));
    try {
      const host = new DaemonIdentityHost(tmpDir, "Agg Timeout Host");
      let shouldTimeout = true;
      let healthOk = true;
      let broadcastFn: ((msg: unknown) => void) | undefined;

      const orcaLike = makeStubBackend(host, {
        caps: makeCaps("orca", "Orca", { workspaceDiff: true, resolvedByDevice: true }),
        getWorkspaceChanges: async () => {
          if (shouldTimeout) {
            const err = new Error("getWorkspaceChanges timed out") as Error & { code: string };
            err.code = "RPC_TIMEOUT";
            throw err;
          }
          return { supported: true, workspaceId: "wt_1", entries: [] };
        },
        getWorkspaceFileDiff: async () => {
          if (shouldTimeout) {
            const err = new Error("getWorkspaceFileDiff timed out") as Error & { code: string };
            err.code = "RPC_TIMEOUT";
            throw err;
          }
          return { kind: "text", diff: { path: "a.ts", oldText: "", newText: "ok" } };
        },
      });
      orcaLike.getConnectionHealth = () => ({ ok: healthOk, authRequired: !healthOk, error: healthOk ? undefined : "Auth revoked" });
      orcaLike.registerConnection = (sub) => { broadcastFn = (msg) => sub.send(msg as never); };
      orcaLike.listThreads = () => [
        {
          threadId: "t_home",
          title: "Home Chat",
          cwd: "/bot",
          activeSegmentId: "seg_1",
          activeEngineId: "codex",
          status: "idle",
          latestSeq: 0,
          createdAt: 1,
          updatedAt: 2,
          isHomeThread: true,
          workspaceCategory: "assistant",
        },
      ];

      const agg = await AggregateSessionBackend.create({
        identityHost: host,
        allowAllOffline: true,
        connectors: [
          {
            connectorId: "orca",
            displayName: "Orca",
            continuityMode: "live_desktop",
            protocolSummary: "Orca",
            deleteSemantics: "archive",
            create: async () => orcaLike,
          },
          {
            connectorId: "offline_one",
            displayName: "Offline",
            continuityMode: "headless_local",
            protocolSummary: "Offline",
            deleteSemantics: "delete",
            create: async () => { throw new Error("down"); },
          },
        ],
      });
      try {
        // Offline slot must not pollute top-level extensions
        const initCaps = await agg.getCapabilities();
        assert.deepEqual(initCaps.extensions, { workspaceDiff: true, resolvedByDevice: true });
        assert.equal(initCaps.connectors?.find((c) => c.connectorId === "offline_one")?.extensions, undefined);

        // RPC_TIMEOUT must NOT mark slot offline
        await assert.rejects(() => agg.getWorkspaceChanges({ workspaceId: encodeNamespacedId("orca", "wt_1") }), (e: { code?: string }) => e.code === "RPC_TIMEOUT");
        await assert.rejects(() => agg.getWorkspaceFileDiff({ workspaceId: encodeNamespacedId("orca", "wt_1"), path: "a.ts" }), (e: { code?: string }) => e.code === "RPC_TIMEOUT");
        shouldTimeout = false;
        const okAfter = await agg.getWorkspaceFileDiff({ workspaceId: encodeNamespacedId("orca", "wt_1"), path: "a.ts" });
        assert.equal(okAfter.kind, "text");

        // getConnectorConnectionHealth forwards real live state
        assert.equal((await agg.getConnectorConnectionHealth("orca"))?.ok, true);
        healthOk = false;
        assert.equal((await agg.getConnectorConnectionHealth("orca"))?.ok, false);
        assert.equal((await agg.getConnectorConnectionHealth("orca"))?.authRequired, true);

        // rewriteThread preserves isHomeThread & workspaceCategory
        const threads = await agg.listThreads();
        const home = threads.find((t) => t.threadId === encodeNamespacedId("orca", "t_home"));
        assert.equal(home?.isHomeThread, true);
        assert.equal(home?.workspaceCategory, "assistant");

        // workspaces_updated broadcast rewrites parentWorkspaceId
        const received: Array<{ type: string; workspaces?: WorkspaceDescriptor[] }> = [];
        agg.registerConnection({ clientId: "c1", send: (m) => received.push(m as never) });
        broadcastFn?.({
          type: "workspaces_updated",
          projects: [],
          workspaces: [{ workspaceId: "wt_c", title: "C", cwd: "/c", kind: "worktree", parentWorkspaceId: "wt_p" }],
        });
        const wsUpd = received.find((m) => m.type === "workspaces_updated");
        assert.equal(wsUpd?.workspaces?.[0]?.parentWorkspaceId, encodeNamespacedId("orca", "wt_p"));
      } finally {
        await agg.shutdown();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
