import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  BACKEND_CAPABILITY_KEYS,
  BackendCapabilitiesSnapshot,
  parseBackendCapabilitiesSnapshot,
  parseCapabilityExtensions,
  parseClientMessage,
  parseWorkspaceRelativeFilePath,
  sanitizeWorkspaceReviewUrl,
} from "../src/index.js";

function makeBaseCaps(): BackendCapabilitiesSnapshot {
  const capabilities = {} as BackendCapabilitiesSnapshot["capabilities"];
  for (const key of BACKEND_CAPABILITY_KEYS) {
    capabilities[key] = { level: "native" };
  }
  return {
    schemaVersion: 1,
    backendId: "orca",
    displayName: "Orca Bridge",
    continuityMode: "live_desktop",
    protocolSummary: "Mock protocol",
    deleteSemantics: "archive",
    capabilities,
  };
}

describe("Phase 2A protocol extensions & validation", () => {
  it("preserves the 15-key main contract and round-trips valid extensions", () => {
    assert.equal(BACKEND_CAPABILITY_KEYS.length, 15);
    const snap = makeBaseCaps();
    snap.extensions = { workspaceDiff: true, resolvedByDevice: true };
    snap.connectors = [
      {
        connectorId: "orca",
        displayName: "Orca",
        status: "online",
        continuityMode: "live_desktop",
        protocolSummary: "Orca",
        deleteSemantics: "archive",
        capabilities: snap.capabilities,
        extensions: { workspaceDiff: true, resolvedByDevice: false },
      },
    ];
    const parsed = parseBackendCapabilitiesSnapshot(snap);
    assert.deepEqual(parsed.extensions, { workspaceDiff: true, resolvedByDevice: true });
    assert.deepEqual(parsed.connectors?.[0]?.extensions, {
      workspaceDiff: true,
      resolvedByDevice: false,
    });
  });

  it("ignores unknown boolean extension keys, strips prototype keys, and rejects invalid payloads", () => {
    const withUnknown = parseCapabilityExtensions({ workspaceDiff: true, futureFlag: true });
    assert.deepEqual(withUnknown, { workspaceDiff: true });

    const onlyUnknown = parseCapabilityExtensions({ futureFlag: true });
    assert.equal(onlyUnknown, undefined);

    const protoObj = JSON.parse('{"__proto__":{"polluted":true},"workspaceDiff":true}');
    const cleaned = parseCapabilityExtensions(protoObj);
    assert.deepEqual(cleaned, { workspaceDiff: true });
    assert.equal(({} as Record<string, unknown>).polluted, undefined);

    assert.throws(() => parseCapabilityExtensions("bad"));
    assert.throws(() => parseCapabilityExtensions({ workspaceDiff: "yes" }));
    assert.throws(() => parseCapabilityExtensions({ futureFlag: 1 }));

    const tooMany: Record<string, boolean> = {};
    for (let i = 0; i < 33; i += 1) tooMany[`k${i}`] = true;
    assert.throws(() => parseCapabilityExtensions(tooMany));
  });

  it("validates get_workspace_changes and get_workspace_file_diff strictly", () => {
    const okChanges = parseClientMessage({
      type: "get_workspace_changes",
      reqId: "r1",
      workspaceId: "wt_1",
      includeBranchCompare: true,
      baseRef: "origin/main",
    });
    assert.equal(okChanges.type, "get_workspace_changes");

    assert.throws(() =>
      parseClientMessage({ type: "get_workspace_changes", reqId: "r1" }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "get_workspace_changes",
        reqId: "r1",
        workspaceId: "wt_1",
        includeBranchCompare: "yes",
      }),
    );

    const okDiff = parseClientMessage({
      type: "get_workspace_file_diff",
      reqId: "r2",
      threadId: "t1",
      path: "src/app/main.ts",
      oldPath: "src/old/main.ts",
      area: "staged",
      staged: true,
      baseRef: "main",
    });
    assert.equal(okDiff.type, "get_workspace_file_diff");
    assert.equal(okDiff.path, "src/app/main.ts");

    assert.equal(parseWorkspaceRelativeFilePath("a\\b\\c.ts", "path"), "a/b/c.ts");

    const badPaths = [
      "",
      "../secret",
      "src/../../etc/passwd",
      "/etc/passwd",
      "\\windows\\system32\\cmd.exe",
      "C:\\Windows\\win.ini",
      "-flag",
      "--exec=id",
      "foo\x00bar",
      "src//double.ts",
      "./dot.ts",
      "dir/",
      " -flag",
      ":(icase)src/a.ts",
      "foo/.. ",
      "foo/. ",
    ];
    for (const p of badPaths) {
      assert.throws(
        () => parseClientMessage({ type: "get_workspace_file_diff", reqId: "r2", workspaceId: "wt_1", path: p }),
        `Expected path to be rejected: ${JSON.stringify(p)}`,
      );
    }
    assert.throws(() =>
      parseClientMessage({
        type: "get_workspace_changes",
        reqId: "r3",
        workspaceId: " ".repeat(300) + "wt_1",
      }),
    );

    assert.throws(() =>
      parseClientMessage({ type: "get_workspace_file_diff", reqId: "r2", path: "src/a.ts" }),
    );
    assert.throws(() =>
      parseClientMessage({
        type: "get_workspace_file_diff",
        reqId: "r2",
        workspaceId: "wt_1",
        path: "src/a.ts",
        area: "invalid_area",
      }),
    );
  });

  it("sanitizes workspace review URLs to http/https only", () => {
    assert.equal(sanitizeWorkspaceReviewUrl("https://github.com/org/repo/pull/42"), "https://github.com/org/repo/pull/42");
    assert.equal(sanitizeWorkspaceReviewUrl("http://localhost:3000/mr/1"), "http://localhost:3000/mr/1");
    assert.equal(sanitizeWorkspaceReviewUrl("https:github.com/org/repo/pull/1"), undefined);
    assert.equal(sanitizeWorkspaceReviewUrl("javascript:alert(1)"), undefined);
    assert.equal(sanitizeWorkspaceReviewUrl("file:///etc/passwd"), undefined);
    assert.equal(sanitizeWorkspaceReviewUrl("data:text/html,hi"), undefined);
    assert.equal(sanitizeWorkspaceReviewUrl("https://example.com/\x00bad"), undefined);
  });
});
