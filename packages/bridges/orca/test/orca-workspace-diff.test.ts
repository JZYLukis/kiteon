import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { MAX_WORKSPACE_CHANGE_ENTRIES, MAX_WORKSPACE_DIFF_RAW_BYTES } from "@kiteon/protocol";
import { OrcaCatalogCache } from "../src/orca-catalog.js";
import { OrcaGitDiffResult, OrcaGitStatusResult } from "../src/orca-types.js";
import { fetchOrcaWorkspaceChanges, fetchOrcaWorkspaceFileDiff } from "../src/orca-workspace-diff.js";

function setupCatalog() {
  const catalog = new OrcaCatalogCache();
  catalog.worktrees.set("wt_git", { id: "wt_git", path: "/repo", workspaceKind: "git", botHome: false });
  catalog.worktrees.set("wt_folder", { id: "wt_folder", path: "/notes", workspaceKind: "folder-workspace", botHome: false });
  catalog.worktrees.set("wt_bot", { id: "wt_bot", path: "/bot", workspaceKind: "folder-workspace", botHome: true });
  catalog.tabRefBySessionId.set("sess_git", { worktree: "id:wt_git", tabId: "tab_1" });
  return catalog;
}

describe("orca-workspace-diff", () => {
  it("maps git.status areas, conflicts, truncates >500 entries, and caches dirtyCount", async () => {
    const catalog = setupCatalog();
    const rawEntries = [
      { path: "a.ts", status: "modified", area: "staged", added: 3, removed: 1 },
      { path: "b.ts", status: "M", conflictStatus: "unresolved" },
      { path: "c.ts", status: "??" },
    ];
    for (let i = 0; i < 505; i += 1) {
      rawEntries.push({ path: `f_${i}.ts`, status: "modified", area: "unstaged", added: 1, removed: 0 });
    }
    const statusRes: OrcaGitStatusResult = { branch: "feat/demo", head: "abc123", entries: rawEntries };
    const snap = await fetchOrcaWorkspaceChanges(
      {
        catalog,
        callRpc: async (method) => {
          assert.equal(method, "git.status");
          return statusRes as never;
        },
      },
      { threadId: "sess_git" },
    );

    assert.equal(snap.supported, true);
    assert.equal(snap.workspaceId, "wt_git");
    assert.equal(snap.branch, "feat/demo");
    assert.equal(snap.truncated, true);
    assert.equal(snap.totalCount, rawEntries.length);
    assert.equal(snap.entries.length, MAX_WORKSPACE_CHANGE_ENTRIES);
    assert.equal(snap.entries[0]?.area, "staged");
    assert.equal(snap.entries[0]?.additions, 3);
    assert.equal(snap.entries[1]?.status, "conflicted");
    assert.equal(snap.entries[2]?.status, "untracked");
    assert.equal(snap.entries[2]?.area, "untracked");
    assert.equal(catalog.dirtyCountByWorktreeId.get("wt_git"), rawEntries.length);
  });

  it("gracefully degrades for folder:, folder-workspace, and botHome", async () => {
    const catalog = setupCatalog();
    const deps = {
      catalog,
      callRpc: async () => { throw new Error("should not call rpc"); },
    };
    assert.deepEqual(await fetchOrcaWorkspaceChanges(deps, { workspaceId: "folder:f1" }), { supported: false, entries: [] });
    assert.deepEqual(await fetchOrcaWorkspaceChanges(deps, { workspaceId: "wt_folder" }), { supported: false, entries: [] });
    assert.deepEqual(await fetchOrcaWorkspaceChanges(deps, { workspaceId: "wt_bot" }), { supported: false, entries: [] });

    await assert.rejects(
      () => fetchOrcaWorkspaceFileDiff(deps, { workspaceId: "wt_bot", path: "README.md" }),
      (err: { code?: string }) => err.code === "UNSUPPORTED_IN_BRIDGE",
    );
  });

  it("handles text, compaction, binary, and too_large git.diff results", async () => {
    const catalog = setupCatalog();
    const textRes: OrcaGitDiffResult = { kind: "text", originalContent: "a\n", modifiedContent: "b\n" };
    const textOut = await fetchOrcaWorkspaceFileDiff(
      { catalog, callRpc: async () => textRes as never },
      { workspaceId: "wt_git", path: "src/a.ts", area: "staged" },
    );
    assert.equal(textOut.kind, "text");
    if (textOut.kind === "text") {
      assert.equal(textOut.diff.oldText, "a\n");
      assert.equal(textOut.diff.newText, "b\n");
      assert.equal(textOut.truncated, undefined);
    }

    const hugeLine = "x".repeat(200_000);
    const compactedOut = await fetchOrcaWorkspaceFileDiff(
      {
        catalog,
        callRpc: async () => ({ kind: "text", originalContent: `${hugeLine}\nold\n`, modifiedContent: `${hugeLine}\nnew\n` }) as never,
      },
      { workspaceId: "wt_git", path: "src/big.ts" },
    );
    assert.equal(compactedOut.kind, "text");
    if (compactedOut.kind === "text") {
      assert.equal(compactedOut.truncated, true);
    }

    const binaryOut = await fetchOrcaWorkspaceFileDiff(
      {
        catalog,
        callRpc: async () => ({ kind: "binary", isImage: true, mimeType: "image/png", modifiedDeleted: false }) as never,
      },
      { workspaceId: "wt_git", path: "img.png" },
    );
    assert.deepEqual(binaryOut, { kind: "binary", path: "img.png", isImage: true, mimeType: "image/png", deleted: false });

    const tooLargeFlag = await fetchOrcaWorkspaceFileDiff(
      {
        catalog,
        callRpc: async () => ({ kind: "binary", tooLarge: true }) as never,
      },
      { workspaceId: "wt_git", path: "huge.bin" },
    );
    assert.equal(tooLargeFlag.kind, "too_large");

    const huge10M = "a".repeat(MAX_WORKSPACE_DIFF_RAW_BYTES + 16);
    const tooLargeRaw = await fetchOrcaWorkspaceFileDiff(
      {
        catalog,
        callRpc: async () => ({ kind: "text", originalContent: huge10M, modifiedContent: "" }) as never,
      },
      { workspaceId: "wt_git", path: "huge.txt" },
    );
    assert.equal(tooLargeRaw.kind, "too_large");
  });
});
