import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  convertEditPatchHunksToDiffContents,
  parseUnifiedPatchToDiffContents,
} from "../src/unified-patch-to-diff.js";

describe("unified-patch-to-diff converter", () => {
  it("parses multi-file multi-hunk unified patch into DiffContent[]", () => {
    const patch = [
      "diff --git a/src/alpha.ts b/src/alpha.ts",
      "index 1111111..2222222 100644",
      "--- a/src/alpha.ts",
      "+++ b/src/alpha.ts",
      "@@ -1,3 +1,3 @@",
      " const a = 1;",
      "-const b = 2;",
      "+const b = 3;",
      " export { a, b };",
      "@@ -10,2 +10,2 @@",
      "-export const c = 4;",
      "+export const c = 5;",
      "diff --git a/src/new.ts b/src/new.ts",
      "new file mode 100644",
      "--- /dev/null",
      "+++ b/src/new.ts",
      "@@ -0,0 +1,2 @@",
      "+export const created = true;",
      "+export const v = 2;",
    ].join("\n");

    const diffs = parseUnifiedPatchToDiffContents(patch);
    assert.equal(diffs.length, 2);
    assert.equal(diffs[0]!.path, "src/alpha.ts");
    assert.ok(diffs[0]!.oldText?.includes("const b = 2;"));
    assert.ok(diffs[0]!.newText.includes("const b = 3;"));
    assert.ok(diffs[0]!.newText.includes("export const c = 5;"));

    assert.equal(diffs[1]!.path, "src/new.ts");
    assert.equal(diffs[1]!.oldText, undefined);
    assert.equal(diffs[1]!.newText, "export const created = true;\nexport const v = 2;");
  });

  it("handles binary markers and deleted files cleanly", () => {
    const binaryPatch = [
      "diff --git a/assets/icon.png b/assets/icon.png",
      "Binary files a/assets/icon.png and b/assets/icon.png differ",
    ].join("\n");
    const binDiffs = parseUnifiedPatchToDiffContents(binaryPatch);
    assert.equal(binDiffs.length, 1);
    assert.equal(binDiffs[0]!.path, "assets/icon.png");
    assert.equal(binDiffs[0]!.newText, "[binary file changed]");

    const delPatch = [
      "diff --git a/src/old.ts b/src/old.ts",
      "deleted file mode 100644",
      "--- a/src/old.ts",
      "+++ /dev/null",
      "@@ -1,1 +0,0 @@",
      "-export const old = 1;",
    ].join("\n");
    const delDiffs = parseUnifiedPatchToDiffContents(delPatch);
    assert.equal(delDiffs.length, 1);
    assert.equal(delDiffs[0]!.path, "src/old.ts");
    assert.equal(delDiffs[0]!.oldText, "export const old = 1;");
    assert.equal(delDiffs[0]!.newText, "");
  });

  it("converts editPatch.hunks payloads with lines and oldLines/newLines and ignores no-newline markers", () => {
    const diffs = convertEditPatchHunksToDiffContents({
      path: "src/edit.ts",
      hunks: [
        { lines: [" const x = 1;", "-const y = 2;", "+const y = 9;", "\\ No newline at end of file"] },
        { oldLines: ["oldTail"], newLines: ["newTail"] },
      ],
    });
    assert.equal(diffs.length, 1);
    assert.equal(diffs[0]!.path, "src/edit.ts");
    assert.ok(diffs[0]!.oldText?.includes("const y = 2;"));
    assert.ok(diffs[0]!.newText.includes("const y = 9;"));
    assert.ok(diffs[0]!.newText.includes("newTail"));
    assert.equal(diffs[0]!.oldText?.includes("No newline"), false);
    assert.equal(diffs[0]!.newText.includes("No newline"), false);
  });

  it("preserves --- and +++ lines inside hunks and splits multi-file patches without diff --git headers (P1-4)", () => {
    const patch = [
      "--- a/sql/query.sql",
      "+++ b/sql/query.sql",
      "@@ -1,3 +1,3 @@",
      " SELECT 1;",
      "--- old comment",
      "+++ new comment",
      " SELECT 2;",
      "--- a/second.txt",
      "+++ b/second.txt",
      "@@ -1,1 +1,1 @@",
      "-alpha",
      "+beta",
    ].join("\n");
    const diffs = parseUnifiedPatchToDiffContents(patch);
    assert.equal(diffs.length, 2);
    assert.equal(diffs[0]!.path, "sql/query.sql");
    assert.ok(diffs[0]!.oldText?.includes("-- old comment"));
    assert.ok(diffs[0]!.newText.includes("++ new comment"));
    assert.ok(diffs[0]!.newText.includes("SELECT 2;"));
    assert.equal(diffs[1]!.path, "second.txt");
    assert.equal(diffs[1]!.oldText, "alpha");
    assert.equal(diffs[1]!.newText, "beta");
  });

  it("handles single-line hunks, no-newline markers, spaced paths, standalone binary markers, malformed @@ recovery, and --- lines when oldRemaining === 0", () => {
    const singleLine = [
      "diff --git a/my file.ts b/my file.ts",
      "--- a/my file.ts",
      "+++ b/my file.ts",
      "@@ -1 +1 @@",
      "-const oldVal = 1;",
      "\\ No newline at end of file",
      "+const newVal = 2;",
      "\\ No newline at end of file",
    ].join("\n");
    const singleDiffs = parseUnifiedPatchToDiffContents(singleLine);
    assert.equal(singleDiffs.length, 1);
    assert.equal(singleDiffs[0]!.path, "my file.ts");
    assert.equal(singleDiffs[0]!.oldText, "const oldVal = 1;");
    assert.equal(singleDiffs[0]!.newText, "const newVal = 2;");

    const bareBinary = "Binary files a/img/logo.webp and b/img/logo.webp differ";
    const binDiffs = parseUnifiedPatchToDiffContents(bareBinary);
    assert.equal(binDiffs.length, 1);
    assert.equal(binDiffs[0]!.path, "img/logo.webp");
    assert.equal(binDiffs[0]!.newText, "[binary file changed]");

    const malformedHunk = [
      "diff --git a/first.txt b/first.txt",
      "@@ invalid header @@",
      "-old",
      "diff --git a/second.txt b/second.txt",
      "--- a/second.txt",
      "+++ b/second.txt",
      "@@ -1 +1 @@",
      "-a",
      "+b",
    ].join("\n");
    const recovered = parseUnifiedPatchToDiffContents(malformedHunk);
    assert.equal(recovered.length, 2);
    assert.equal(recovered[1]!.path, "second.txt");
    assert.equal(recovered[1]!.newText, "b");

    const addOnlyWithDashes = [
      "diff --git a/doc.md b/doc.md",
      "--- /dev/null",
      "+++ b/doc.md",
      "@@ -0,0 +1,2 @@",
      "+title: demo",
      "--- standalone divider",
      "+body",
    ].join("\n");
    const addDiffs = parseUnifiedPatchToDiffContents(addOnlyWithDashes);
    assert.equal(addDiffs.length, 1);
    assert.equal(addDiffs[0]!.path, "doc.md");
    assert.equal(addDiffs[0]!.newText, "title: demo\nbody");
  });
});
