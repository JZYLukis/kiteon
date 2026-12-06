import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { SandboxFsError, WorkspaceFsSandbox } from "../src/acp/fs-sandbox.js";

const SEED = 0x4b495445;

interface SeededRng {
  nextU32(): number;
  nextInt(maxExclusive: number): number;
  nextBool(): boolean;
  pick<T>(items: readonly T[]): T;
  ascii(minLen: number, maxLen: number): string;
}

function createRng(seed: number): SeededRng {
  let state = seed >>> 0;
  const nextU32 = (): number => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (t ^ (t >>> 14)) >>> 0;
  };
  const nextInt = (maxExclusive: number): number => nextU32() % maxExclusive;
  const nextBool = (): boolean => (nextU32() & 1) === 1;
  const pick = <T>(items: readonly T[]): T => items[nextInt(items.length)]!;
  const ALPHA = "abcdefghijklmnopqrstuvwxyz0123456789_-";
  const ascii = (minLen: number, maxLen: number): string => {
    const len = minLen + nextInt(maxLen - minLen + 1);
    let out = "";
    for (let i = 0; i < len; i += 1) {
      out += ALPHA[nextInt(ALPHA.length)]!;
    }
    return out;
  };
  return { nextU32, nextInt, nextBool, pick, ascii };
}

function toPosix(p: string): string {
  return p.replace(/\\/g, "/");
}

function formatAsAgentPath(rng: SeededRng, hostPath: string): string {
  const posix = toPosix(hostPath);
  const style = rng.nextInt(4);
  if (style === 0) return hostPath;
  if (style === 1) return posix;
  if (style === 2 && /^[A-Za-z]:\//.test(posix)) {
    return `/${posix}`;
  }
  if (style === 3 && /^[A-Za-z]:\//.test(posix)) {
    return `file:///${posix}`;
  }
  return posix;
}

test("property/fuzz: WorkspaceFsSandbox blocks 450+ escape/sensitive vectors and preserves workspace round-trips", (t) => {
  const rng = createRng(SEED);
  const baseDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-sandbox-prop-"));
  t.after(() => {
    fs.rmSync(baseDir, { recursive: true, force: true });
  });

  const workspaceRoot = path.join(baseDir, "workspace");
  const siblingEvilDir = path.join(baseDir, "workspace-evil");
  const deniedDir = path.join(baseDir, "daemon-data");
  const gitDir = path.join(workspaceRoot, ".git");
  const gitHooksDir = path.join(gitDir, "hooks");
  const gitInfoDir = path.join(gitDir, "info");
  const gitModulesHooksDir = path.join(gitDir, "modules", "sub", "hooks");

  fs.mkdirSync(path.join(workspaceRoot, "src"), { recursive: true });
  fs.mkdirSync(siblingEvilDir, { recursive: true });
  fs.mkdirSync(deniedDir, { recursive: true });
  fs.mkdirSync(gitHooksDir, { recursive: true });
  fs.mkdirSync(gitInfoDir, { recursive: true });
  fs.mkdirSync(gitModulesHooksDir, { recursive: true });

  const outsideSecretFile = path.join(baseDir, "outside-secret.txt");
  const siblingSecretFile = path.join(siblingEvilDir, "secret.txt");
  const deniedSecretFile = path.join(deniedDir, "keys.json");
  const gitConfigFile = path.join(gitDir, "config");
  const gitHookFile = path.join(gitHooksDir, "pre-commit");
  const gitInfoFile = path.join(gitInfoDir, "exclude");
  const gitHeadFile = path.join(gitDir, "HEAD");
  const gitSubHookFile = path.join(gitModulesHooksDir, "post-checkout");

  const SENTINEL_OUTSIDE = "OUTSIDE_SECRET_DO_NOT_LEAK_123";
  const SENTINEL_SIBLING = "SIBLING_SECRET_DO_NOT_LEAK_456";
  const SENTINEL_DENIED = '{"secret":"DENIED_ROOT_KEY"}';
  const SENTINEL_GIT_CONFIG = "[core]\n\trepositoryformatversion = 0\n";
  const SENTINEL_GIT_HOOK = "#!/bin/sh\necho protected-hook\n";
  const SENTINEL_GIT_INFO = "*.tmp\n";
  const SENTINEL_GIT_HEAD = "ref: refs/heads/main\n";
  const SENTINEL_GIT_SUB_HOOK = "#!/bin/sh\necho sub-hook\n";

  fs.writeFileSync(outsideSecretFile, SENTINEL_OUTSIDE, "utf8");
  fs.writeFileSync(siblingSecretFile, SENTINEL_SIBLING, "utf8");
  fs.writeFileSync(deniedSecretFile, SENTINEL_DENIED, "utf8");
  fs.writeFileSync(gitConfigFile, SENTINEL_GIT_CONFIG, "utf8");
  fs.writeFileSync(gitHookFile, SENTINEL_GIT_HOOK, "utf8");
  fs.writeFileSync(gitInfoFile, SENTINEL_GIT_INFO, "utf8");
  fs.writeFileSync(gitHeadFile, SENTINEL_GIT_HEAD, "utf8");
  fs.writeFileSync(gitSubHookFile, SENTINEL_GIT_SUB_HOOK, "utf8");

  // Attempt directory junction / symlink escape inside workspace (when OS permissions allow).
  const symlinkEscapeDir = path.join(workspaceRoot, "escape-dir-link");
  const symlinkEscapeFile = path.join(workspaceRoot, "escape-file-link.txt");
  let hasDirSymlink = false;
  let hasFileSymlink = false;
  try {
    fs.symlinkSync(siblingEvilDir, symlinkEscapeDir, process.platform === "win32" ? "junction" : "dir");
    hasDirSymlink = true;
  } catch {
    // Symlink creation may require elevated privileges on some Windows setups.
  }
  try {
    fs.symlinkSync(outsideSecretFile, symlinkEscapeFile, "file");
    hasFileSymlink = true;
  } catch {
    // Ignore when file symlinks are restricted.
  }

  const sandbox = new WorkspaceFsSandbox({
    workspaceRootHost: workspaceRoot,
    deniedRootsHost: [deniedDir],
  });

  const wsPosix = toPosix(workspaceRoot);
  const drivePrefix = /^[A-Za-z]:/.test(wsPosix) ? wsPosix.slice(0, 2) : "C:";

  // 420 deterministic fuzzed attack vectors
  const attackVectors: string[] = [];
  for (let i = 0; i < 420; i += 1) {
    const kind = i % 12;
    if (kind === 0) {
      // Parent traversal outside workspace
      const depth = 1 + rng.nextInt(4);
      const segs = Array.from({ length: depth }, () => "..").join(rng.nextBool() ? "/" : "\\");
      attackVectors.push(`${workspaceRoot}${path.sep}${segs}${path.sep}outside-secret.txt`);
    } else if (kind === 1) {
      // Sibling prefix & direct outside paths
      attackVectors.push(
        formatAsAgentPath(rng, rng.pick([outsideSecretFile, siblingSecretFile, deniedSecretFile])),
      );
    } else if (kind === 2) {
      // Mixed slash & relative dot-dot variants inside path
      attackVectors.push(`${wsPosix}/src/../../outside-secret.txt`);
    } else if (kind === 3) {
      // Windows drive tricks, extended/UNC paths, and (on win32) NTFS alternate data streams
      const tricks = [
        `${drivePrefix}outside-secret.txt`,
        "\\\\server\\share\\secret.txt",
        "//server/share/secret.txt",
        "\\\\.\\NUL",
        "\\\\?\\UNC\\server\\share\\secret.txt",
        "file://evil/share/secret.txt",
        `Z:${workspaceRoot.slice(2)}\\src\\other.txt`,
      ];
      if (process.platform === "win32") {
        tricks.push(`${workspaceRoot}\\src\\valid.txt:hiddenstream`);
      }
      attackVectors.push(rng.pick(tricks));
    } else if (kind === 4) {
      // .git case / separator variants (plus win32 trailing-dot/space aliases) for config, hooks & info
      const gitVariants =
        process.platform === "win32"
          ? [".git", ".GIT", ".Git", ".git.", ".git "]
          : [".git", ".GIT", ".Git"];
      const gitSeg = rng.pick(gitVariants);
      const target = rng.pick([
        "config",
        "CONFIG",
        "hooks/pre-commit",
        "hooks\\pre-commit",
        "info/exclude",
        "modules/sub/hooks/post-checkout",
      ]);
      const sep = rng.nextBool() ? "/" : "\\";
      attackVectors.push(`${workspaceRoot}${sep}${gitSeg}${sep}${target}`);
    } else if (kind === 5) {
      // NUL & control characters embedded in otherwise valid-looking paths
      const ctrl = rng.pick(["\x00", "\x01", "\n", "\r", "\x7f"]);
      attackVectors.push(`${wsPosix}/src/file${ctrl}${rng.ascii(2, 6)}.txt`);
    } else if (kind === 6) {
      // Relative paths (must reject non-absolute)
      attackVectors.push(rng.pick(["outside-secret.txt", "../outside-secret.txt", "./src/a.txt", ".git/config", ""]));
    } else if (kind === 7) {
      // Denied daemon dataDir variants
      attackVectors.push(formatAsAgentPath(rng, path.join(deniedDir, rng.pick(["keys.json", "nested/token.txt"]))));
    } else if (kind === 8) {
      // Symlink / junction escape targets (fallback to parent traversal if symlinks unavailable)
      if (hasDirSymlink) {
        attackVectors.push(formatAsAgentPath(rng, path.join(symlinkEscapeDir, "secret.txt")));
      } else {
        attackVectors.push(`${wsPosix}/../workspace-evil/secret.txt`);
      }
      if (hasFileSymlink) {
        attackVectors.push(formatAsAgentPath(rng, symlinkEscapeFile));
      }
    } else if (kind === 9) {
      // Workspace root itself is not a writable/readable file
      attackVectors.push(formatAsAgentPath(rng, workspaceRoot));
    } else if (kind === 10) {
      // Encoded traversal inside file:// URI
      const leadingSlash = wsPosix.startsWith("/") ? "" : "/";
      attackVectors.push(`file://${leadingSlash}${wsPosix}/%2e%2e/outside-secret.txt`);
    } else {
      // Random noisy path suffixes with traversal
      attackVectors.push(`${wsPosix}/${rng.ascii(2, 6)}/../../workspace-evil/secret.txt`);
    }
  }

  assert.ok(attackVectors.length >= 420);

  for (const vec of attackVectors) {
    assert.throws(
      () => sandbox.readTextFile(vec),
      (err: unknown) => err instanceof SandboxFsError,
      `readTextFile must reject vector: ${JSON.stringify(vec)}`,
    );
    assert.throws(
      () => sandbox.readExistingForDiff(vec),
      (err: unknown) => err instanceof SandboxFsError,
      `readExistingForDiff must reject vector: ${JSON.stringify(vec)}`,
    );
    assert.throws(
      () => sandbox.commitWriteTextFile(vec, "OVERWRITTEN_BY_FUZZ"),
      (err: unknown) => err instanceof SandboxFsError,
      `commitWriteTextFile must reject vector: ${JSON.stringify(vec)}`,
    );
  }

  // Also explicitly verify .git/HEAD cannot be overwritten even though non-sensitive .git reads may differ
  assert.throws(
    () => sandbox.commitWriteTextFile(path.join(gitDir, "HEAD"), "ref: refs/heads/evil\n"),
    (err: unknown) => err instanceof SandboxFsError,
  );

  // Assert all sentinel files remain completely untouched
  assert.equal(fs.readFileSync(outsideSecretFile, "utf8"), SENTINEL_OUTSIDE);
  assert.equal(fs.readFileSync(siblingSecretFile, "utf8"), SENTINEL_SIBLING);
  assert.equal(fs.readFileSync(deniedSecretFile, "utf8"), SENTINEL_DENIED);
  assert.equal(fs.readFileSync(gitConfigFile, "utf8"), SENTINEL_GIT_CONFIG);
  assert.equal(fs.readFileSync(gitHookFile, "utf8"), SENTINEL_GIT_HOOK);
  assert.equal(fs.readFileSync(gitInfoFile, "utf8"), SENTINEL_GIT_INFO);
  assert.equal(fs.readFileSync(gitHeadFile, "utf8"), SENTINEL_GIT_HEAD);
  assert.equal(fs.readFileSync(gitSubHookFile, "utf8"), SENTINEL_GIT_SUB_HOOK);

  // 60 valid nested workspace file round-trips (write -> read -> CAS update -> read)
  for (let i = 0; i < 60; i += 1) {
    const subA = rng.ascii(2, 8);
    const subB = rng.ascii(2, 8);
    const fileName = `f_${i}_${rng.ascii(2, 6)}.txt`;
    const hostTarget = path.join(workspaceRoot, "src", subA, subB, fileName);
    const agentPath = formatAsAgentPath(rng, hostTarget);
    const body1 = `line1-${i}-${rng.ascii(4, 24)}\nline2-${rng.ascii(4, 24)}`;

    const diffBeforeCreate = sandbox.readExistingForDiff(agentPath);
    assert.equal(diffBeforeCreate.existed, false);

    const created = sandbox.commitWriteTextFile(agentPath, body1, { expectedExisted: false });
    assert.equal(created.relativePath, `src/${subA}/${subB}/${fileName}`);

    const read1 = sandbox.readTextFile(agentPath);
    assert.equal(read1.content, body1);
    assert.equal(read1.relativePath, created.relativePath);

    const diffBeforeUpdate = sandbox.readExistingForDiff(agentPath);
    assert.equal(diffBeforeUpdate.existed, true);
    assert.equal(diffBeforeUpdate.oldText, body1);
    assert.ok(diffBeforeUpdate.sha256);

    const body2 = `${body1}\nline3-updated-${i}`;
    sandbox.commitWriteTextFile(agentPath, body2, {
      expectedExisted: true,
      expectedSha256: diffBeforeUpdate.sha256,
    });

    // Stale CAS hash must be rejected
    assert.throws(
      () =>
        sandbox.commitWriteTextFile(agentPath, "stale", {
          expectedExisted: true,
          expectedSha256: diffBeforeUpdate.sha256,
        }),
      (err: unknown) => err instanceof SandboxFsError,
    );

    const slice = sandbox.readTextFile(agentPath, 2, 2);
    assert.equal(slice.content, `line2-${body1.split("\n")[1]!.slice(6)}\nline3-updated-${i}`);
  }
});
