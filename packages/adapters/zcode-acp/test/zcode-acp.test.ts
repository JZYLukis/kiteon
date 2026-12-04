import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { runAcpConformanceSuite } from "@kiteon/adapter-sdk";
import {
  buildAcpConfigFromSnapshot,
  parseModelConfigValue,
  parseWindowsUninstallRegistryOutput,
  resolveZCodeLaunchSpec,
  translateAcpOutcomeToZCode,
  translateAcpOutcomeToZCodeUserInput,
  translateAcpPromptBlocks,
  translateZCodeHistoryMessages,
  translateZCodePermissionRequest,
  translateZCodeSessionEvent,
  translateZCodeUserInputRequest,
  ZCodeAcpAdapter,
} from "../src/index.js";

const CLI_PATH = path.resolve(import.meta.dirname, "../src/cli.js");
const FAKE_ZCODE_PATH = path.resolve(import.meta.dirname, "../../test/fake-zcode-server.mjs");

test("resolveZCodeLaunchSpec auto-resolves sibling zcode-builtin.json without hardcoded user paths", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-disc-"));
  try {
    const cliFile = path.join(root, "resources", "glm", "zcode.cjs");
    const builtinFile = path.join(root, "resources", "config", "provider", "zcode-builtin.json");
    fs.mkdirSync(path.dirname(cliFile), { recursive: true });
    fs.mkdirSync(path.dirname(builtinFile), { recursive: true });
    fs.writeFileSync(cliFile, "// stub", "utf8");
    fs.writeFileSync(builtinFile, "{}", "utf8");

    const spec = resolveZCodeLaunchSpec({ zcodeCliPath: cliFile, env: {} });
    assert.equal(spec.command, process.execPath);
    assert.deepEqual(spec.args, [cliFile, "app-server", "--surface", "desktop"]);
    assert.equal(spec.builtinProviderConfigFile, builtinFile);
    assert.equal(spec.env.ZCODE_BUILTIN_PROVIDER_CONFIG_FILE, builtinFile);

    // Binary executable path launches directly (not via node)
    const binSpec = resolveZCodeLaunchSpec({ zcodeCliPath: "/usr/local/bin/zcode", env: {} });
    assert.equal(binSpec.command, "/usr/local/bin/zcode");
    assert.deepEqual(binSpec.args, ["app-server", "--surface", "desktop"]);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test("resolveZCodeLaunchSpec prefers higher-revision runtime zcode-builtin.json over stale bundled copy", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-rev-"));
  try {
    const cliFile = path.join(root, "app", "resources", "glm", "zcode.cjs");
    const bundledBuiltin = path.join(root, "app", "resources", "config", "provider", "zcode-builtin.json");
    const dataDir = path.join(root, "home", ".zcode");
    const runtimeOld = path.join(dataDir, "v2", "runtime", "provider", "windows-x86_64", "3.19.0", "endpoint-a", "zcode-builtin.json");
    const runtimeNew = path.join(dataDir, "v2", "runtime", "provider", "windows-x86_64", "4.0.0", "endpoint-b", "zcode-builtin.json");
    const runtimeWrongPlatform = path.join(dataDir, "v2", "runtime", "provider", "darwin-arm64", "4.0.0", "endpoint-c", "zcode-builtin.json");
    const runtimeCorrupt = path.join(dataDir, "v2", "runtime", "provider", "windows-x86_64", "4.0.0", "endpoint-d", "zcode-builtin.json");

    for (const p of [cliFile, bundledBuiltin, runtimeOld, runtimeNew, runtimeWrongPlatform, runtimeCorrupt]) {
      fs.mkdirSync(path.dirname(p), { recursive: true });
    }
    fs.writeFileSync(cliFile, "// stub", "utf8");
    fs.writeFileSync(bundledBuiltin, JSON.stringify({ schemaVersion: 1, revision: 44, config: {} }), "utf8");
    fs.writeFileSync(runtimeOld, JSON.stringify({ schemaVersion: 1, revision: 42, config: {} }), "utf8");
    fs.writeFileSync(runtimeNew, JSON.stringify({ schemaVersion: 1, revision: 48, config: {} }), "utf8");
    fs.writeFileSync(runtimeWrongPlatform, JSON.stringify({ schemaVersion: 1, revision: 99, config: {} }), "utf8");
    fs.writeFileSync(runtimeCorrupt, "{not-json", "utf8");

    // 1. Selects highest-revision matching-platform runtime catalog (rev 48 > bundled rev 44), ignoring darwin rev 99 & corrupt JSON
    const spec = resolveZCodeLaunchSpec({
      zcodeCliPath: cliFile,
      platform: "win32",
      env: { USERPROFILE: path.join(root, "home") },
    });
    assert.equal(spec.builtinProviderConfigFile, runtimeNew);
    assert.equal(spec.env.ZCODE_BUILTIN_PROVIDER_CONFIG_FILE, runtimeNew);

    // 2. When runtime has equal revision to bundled (48 === 48), prefers trusted bundled sibling
    fs.writeFileSync(bundledBuiltin, JSON.stringify({ schemaVersion: 1, revision: 48, config: {} }), "utf8");
    const tiedSpec = resolveZCodeLaunchSpec({
      zcodeCliPath: cliFile,
      platform: "win32",
      env: { USERPROFILE: path.join(root, "home") },
    });
    assert.equal(tiedSpec.builtinProviderConfigFile, bundledBuiltin);

    // 3. Explicit override always wins over runtime discovery
    const overrideSpec = resolveZCodeLaunchSpec({
      zcodeCliPath: cliFile,
      builtinProviderConfigFile: runtimeOld,
      platform: "win32",
      env: { USERPROFILE: path.join(root, "home") },
    });
    assert.equal(overrideSpec.builtinProviderConfigFile, runtimeOld);

    // 4. Two matching runtime files tying on highest revision pick the newer mtime
    fs.writeFileSync(bundledBuiltin, JSON.stringify({ schemaVersion: 1, revision: 44, config: {} }), "utf8");
    const runtimeTieNewer = path.join(dataDir, "v2", "runtime", "provider", "windows-x86_64", "4.0.1", "endpoint-e", "zcode-builtin.json");
    fs.mkdirSync(path.dirname(runtimeTieNewer), { recursive: true });
    fs.writeFileSync(runtimeTieNewer, JSON.stringify({ schemaVersion: 1, revision: 48, config: {} }), "utf8");
    const olderTime = new Date(Date.now() - 60_000);
    const newerTime = new Date(Date.now() - 5_000);
    fs.utimesSync(runtimeNew, olderTime, olderTime);
    fs.utimesSync(runtimeTieNewer, newerTime, newerTime);
    const newerTieSpec = resolveZCodeLaunchSpec({
      zcodeCliPath: cliFile,
      platform: "win32",
      env: { USERPROFILE: path.join(root, "home") },
    });
    assert.equal(newerTieSpec.builtinProviderConfigFile, runtimeTieNewer);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test("Runtime zcode-builtin.json adversarial regressions: scale/version-order DFS, platform prefixes, schemaVersion, env isolation & relative paths", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-adv-"));
  try {
    const cliFile = path.join(root, "app", "resources", "glm", "zcode.cjs");
    const bundledBuiltin = path.join(root, "app", "resources", "config", "provider", "zcode-builtin.json");
    const homeDir = path.join(root, "home");
    const dataDir = path.join(homeDir, ".zcode");
    const providerRoot = path.join(dataDir, "v2", "runtime", "provider");

    fs.mkdirSync(path.dirname(cliFile), { recursive: true });
    fs.mkdirSync(path.dirname(bundledBuiltin), { recursive: true });
    fs.writeFileSync(cliFile, "// stub", "utf8");
    fs.writeFileSync(bundledBuiltin, JSON.stringify({ schemaVersion: 1, revision: 44, config: {} }), "utf8");

    // P1-1: 70 distracting generic cache subdirs + 40 older versions (3.0.0..3.39.0) + 4.0.0 + 10.0.0.
    // Version-descending DFS + platform-first priority MUST still pick 10.0.0 (rev 60)!
    for (let i = 0; i < 70; i += 1) {
      fs.mkdirSync(path.join(providerRoot, "cache", `junk-${String(i).padStart(3, "0")}`), { recursive: true });
    }
    for (let minor = 0; minor < 40; minor += 1) {
      const p = path.join(providerRoot, "windows-x86_64", `3.${minor}.0`, "endpoint-a", "zcode-builtin.json");
      fs.mkdirSync(path.dirname(p), { recursive: true });
      fs.writeFileSync(p, JSON.stringify({ schemaVersion: 1, revision: 10 + minor, config: {} }), "utf8");
    }
    const v4Path = path.join(providerRoot, "windows-x86_64", "4.0.0", "endpoint-a", "zcode-builtin.json");
    const v10Path = path.join(providerRoot, "windows-x86_64", "10.0.0", "endpoint-a", "zcode-builtin.json");
    fs.mkdirSync(path.dirname(v4Path), { recursive: true });
    fs.mkdirSync(path.dirname(v10Path), { recursive: true });
    fs.writeFileSync(v4Path, JSON.stringify({ schemaVersion: 1, revision: 52, config: {} }), "utf8");
    fs.writeFileSync(v10Path, JSON.stringify({ schemaVersion: 1, revision: 60, config: {} }), "utf8");

    // P2-4: Higher revision with incompatible schemaVersion: 2 MUST be ignored; revision: 0 MUST be ignored.
    const schemaV2Path = path.join(providerRoot, "windows-x86_64", "99.0.0", "endpoint-a", "zcode-builtin.json");
    const revZeroPath = path.join(providerRoot, "windows-x86_64", "98.0.0", "endpoint-a", "zcode-builtin.json");
    fs.mkdirSync(path.dirname(schemaV2Path), { recursive: true });
    fs.mkdirSync(path.dirname(revZeroPath), { recursive: true });
    fs.writeFileSync(schemaV2Path, JSON.stringify({ schemaVersion: 2, revision: 999, config: {} }), "utf8");
    fs.writeFileSync(revZeroPath, JSON.stringify({ schemaVersion: 1, revision: 0, config: {} }), "utf8");

    // P2-5: Non-matching platform prefixes (osx-arm64, win32-x64 on darwin) MUST be ignored.
    const osxPath = path.join(providerRoot, "osx-arm64", "10.0.0", "endpoint-a", "zcode-builtin.json");
    const win32Path = path.join(providerRoot, "win32-x64", "10.0.0", "endpoint-a", "zcode-builtin.json");
    fs.mkdirSync(path.dirname(osxPath), { recursive: true });
    fs.mkdirSync(path.dirname(win32Path), { recursive: true });
    fs.writeFileSync(osxPath, JSON.stringify({ schemaVersion: 1, revision: 88, config: {} }), "utf8");
    fs.writeFileSync(win32Path, JSON.stringify({ schemaVersion: 1, revision: 77, config: {} }), "utf8");

    // Depth 5 exceeds MAX_RUNTIME_SCAN_DEPTH (4) and MUST be ignored
    const tooDeepPath = path.join(providerRoot, "windows-x86_64", "11.0.0", "endpoint-a", "extra", "nested", "zcode-builtin.json");
    fs.mkdirSync(path.dirname(tooDeepPath), { recursive: true });
    fs.writeFileSync(tooDeepPath, JSON.stringify({ schemaVersion: 1, revision: 500, config: {} }), "utf8");

    // P2-1: Mixed-case UserProfile + USERPROFILE takes precedence over HOME on win32
    const winSpec = resolveZCodeLaunchSpec({
      zcodeCliPath: cliFile,
      platform: "win32",
      env: { UserProfile: homeDir, HOME: path.join(root, "wrong-home") },
    });
    assert.equal(winSpec.builtinProviderConfigFile, win32Path, "win32-x64 rev 77 > windows-x86_64 rev 60; ignores osx rev 88, schemaVersion 2 & too-deep rev 500");

    const macSpec = resolveZCodeLaunchSpec({
      zcodeCliPath: cliFile,
      platform: "darwin",
      env: { HOME: homeDir, USERPROFILE: path.join(root, "wrong-home") },
    });
    assert.equal(macSpec.builtinProviderConfigFile, osxPath, "darwin selects osx-arm64 rev 88 and ignores win32-x64/windows-x86_64");

    // P2-2: Relative ZCODE_DATA_DIR is resolved to an absolute path
    const relDataDir = path.relative(process.cwd(), dataDir);
    if (!path.isAbsolute(relDataDir)) {
      const relSpec = resolveZCodeLaunchSpec({
        zcodeCliPath: cliFile,
        platform: "darwin",
        env: { ZCODE_DATA_DIR: relDataDir },
      });
      assert.equal(path.isAbsolute(relSpec.builtinProviderConfigFile ?? ""), true);
      assert.equal(relSpec.builtinProviderConfigFile, osxPath);
    }

    // P2-3: PATH fallback (cliPath undefined) with isolated env discovers runtime catalog without leaking host registry
    const pathFallbackSpec = resolveZCodeLaunchSpec({
      platform: "win32",
      env: { USERPROFILE: homeDir },
    });
    assert.equal(pathFallbackSpec.command, "zcode");
    assert.equal(pathFallbackSpec.builtinProviderConfigFile, win32Path);

    // P1-2: Symlinked bundled zcode-builtin.json with higher revision beats older runtime file (when OS allows symlinks)
    const symlinkTarget = path.join(root, "store", "zcode-builtin-real.json");
    const symlinkBundled = path.join(root, "linked-app", "resources", "config", "provider", "zcode-builtin.json");
    const symlinkCli = path.join(root, "linked-app", "resources", "glm", "zcode.cjs");
    fs.mkdirSync(path.dirname(symlinkTarget), { recursive: true });
    fs.mkdirSync(path.dirname(symlinkBundled), { recursive: true });
    fs.mkdirSync(path.dirname(symlinkCli), { recursive: true });
    fs.writeFileSync(symlinkTarget, JSON.stringify({ schemaVersion: 1, revision: 95, config: {} }), "utf8");
    fs.writeFileSync(symlinkCli, "// stub", "utf8");
    let symlinkCreated = false;
    try {
      fs.symlinkSync(symlinkTarget, symlinkBundled);
      symlinkCreated = true;
    } catch {
      // Unprivileged Windows environments without Developer Mode disallow file symlinks
    }
    if (symlinkCreated) {
      const symSpec = resolveZCodeLaunchSpec({
        zcodeCliPath: symlinkCli,
        platform: "win32",
        env: { USERPROFILE: homeDir },
      });
      assert.equal(symSpec.builtinProviderConfigFile, path.resolve(symlinkBundled));
    }

    // P3-2: CLI accepts --zcode-data-dir flag cleanly (validated via --help check)
    const helpRes = spawnSync(process.execPath, [CLI_PATH, "--help"], { encoding: "utf8" });
    assert.equal(helpRes.status, 0);
    assert.ok(helpRes.stderr.includes("--zcode-data-dir"));
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test("Translator maps ZCode models/modes/events/diffs/history/permissions to standard ACP accurately", () => {
  const cfg = buildAcpConfigFromSnapshot({
    session: {
      sessionId: "s1",
      mode: "guarded",
      model: { providerId: "bigmodel", modelId: "glm-5.4", options: { reasoningLevel: "high" } },
    },
    settings: {
      mode: { current: "guarded" },
      model: {
        available: [
          {
            ref: { providerId: "bigmodel", modelId: "glm-5.4" },
            label: "glm-5.4",
            providerLabel: "Zhipu",
            contextWindow: 200000,
            reasoning: {
              levels: [
                { value: "low", label: "low" },
                { value: "high", label: "high" },
              ],
              defaultLevel: "high",
            },
          },
        ],
        current: { providerId: "bigmodel", modelId: "glm-5.4", options: { reasoningLevel: "high" } },
      },
    },
    slashCommands: [{ name: "plan", description: "Plan mode", inputHint: "/plan" }],
  });

  assert.equal(cfg.modes.currentModeId, "guarded");
  assert.equal(cfg.configOptions.find((o) => o.id === "model")?.currentValue, "bigmodel/glm-5.4");
  assert.equal(cfg.configOptions.find((o) => o.id === "thought_level")?.currentValue, "high");
  assert.equal(cfg.availableCommands[0]?.name, "plan");
  assert.deepEqual(parseModelConfigValue("bigmodel/glm-5.4"), { providerId: "bigmodel", modelId: "glm-5.4" });
  assert.equal(parseModelConfigValue("invalid"), null);

  // Prompt blocks -> text + image attachments
  const promptOut = translateAcpPromptBlocks([
    { type: "text", text: "Fix this screenshot" },
    { type: "image", mimeType: "image/png", data: "AAAA" },
  ]);
  assert.equal(promptOut.content, "Fix this screenshot");
  assert.equal(promptOut.attachments.length, 1);
  assert.equal(promptOut.attachments[0]?.mimeType, "image/png");

  // Streaming Write tool -> normalized ACP diff with oldText reader guarded by workspace containment
  const tracker = { titleById: new Map<string, string>(), kindById: new Map<string, string>() };
  const ev = translateZCodeSessionEvent(
    {
      type: "model.streaming",
      payload: {
        kind: "tool_call",
        toolCallId: "tc_1",
        toolName: "Write",
        input: { file_path: "C:\\workspace\\app\\src\\a.ts", content: "new" },
      },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
    () => "old",
  );
  assert.equal(ev.updates.length, 1);
  const tc = ev.updates[0]!;
  assert.equal(tc.sessionUpdate, "tool_call");
  if (tc.sessionUpdate === "tool_call") {
    assert.deepEqual(tc.locations, [{ path: "C:/workspace/app/src/a.ts" }]);
    assert.deepEqual(tc.content, [{ type: "diff", path: "C:/workspace/app/src/a.ts", oldText: "old", newText: "new" }]);
  }

  // Subagent (Agent), TodoWrite, WebFetch, and WebSearch tool kind + informative titles + rawOutput
  const agentEv = translateZCodeSessionEvent(
    {
      type: "model.streaming",
      payload: {
        kind: "tool_call",
        toolCallId: "tc_agent",
        toolName: "Agent",
        input: { subagent_type: "Explore", description: "Check mobile renderer", prompt: "Inspect widget tree" },
      },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  const agentUpd = agentEv.updates[0]!;
  assert.equal(agentUpd.sessionUpdate, "tool_call");
  if (agentUpd.sessionUpdate === "tool_call") {
    assert.equal(agentUpd.kind, "subagent");
    assert.equal(agentUpd.title, "Explore: Check mobile renderer");
  }

  const todoEv = translateZCodeSessionEvent(
    {
      type: "model.streaming",
      payload: { kind: "tool_call", toolCallId: "tc_todo", toolName: "TodoWrite", input: { todos: [] } },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  if (todoEv.updates[0]?.sessionUpdate === "tool_call") {
    assert.equal(todoEv.updates[0].kind, "todo");
  }

  const fetchEv = translateZCodeSessionEvent(
    {
      type: "model.streaming",
      payload: { kind: "tool_call", toolCallId: "tc_fetch", toolName: "WebFetch", input: { url: "https://example.com/docs" } },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  if (fetchEv.updates[0]?.sessionUpdate === "tool_call") {
    assert.equal(fetchEv.updates[0].kind, "fetch");
    assert.equal(fetchEv.updates[0].title, "WebFetch https://example.com/docs");
  }

  const agentResult = translateZCodeSessionEvent(
    {
      type: "tool.updated",
      payload: { kind: "result", toolCallId: "tc_agent", result: { success: true, content: "Summary from subagent" } },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  if (agentResult.updates[0]?.sessionUpdate === "tool_call_update") {
    assert.equal(agentResult.updates[0].rawOutput, "Summary from subagent");
  }

  // Review P2-9 regressions: TaskCreate -> todo, mcp web_search -> web_search, create_agent -> subagent, bounded content
  const taskCreateEv = translateZCodeSessionEvent(
    {
      type: "model.streaming",
      payload: { kind: "tool_call", toolCallId: "tc_task_create", toolName: "TaskCreate", input: { subject: "Fix bug" } },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  if (taskCreateEv.updates[0]?.sessionUpdate === "tool_call") {
    assert.equal(taskCreateEv.updates[0].kind, "todo");
  }

  const mcpWebSearchEv = translateZCodeSessionEvent(
    {
      type: "model.streaming",
      payload: { kind: "tool_call", toolCallId: "tc_mcp_ws", toolName: "mcp__tools__web_search", input: { query: "acp" } },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  if (mcpWebSearchEv.updates[0]?.sessionUpdate === "tool_call") {
    assert.equal(mcpWebSearchEv.updates[0].kind, "web_search");
  }

  const createAgentEv = translateZCodeSessionEvent(
    {
      type: "model.streaming",
      payload: { kind: "tool_call", toolCallId: "tc_create_ag", toolName: "create_agent", input: { title: "Audit" } },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  if (createAgentEv.updates[0]?.sessionUpdate === "tool_call") {
    assert.equal(createAgentEv.updates[0].kind, "subagent");
  }

  const hugeOut = "X".repeat(20_000);
  const boundedResEv = translateZCodeSessionEvent(
    {
      type: "tool.updated",
      payload: { kind: "result", toolCallId: "tc_create_ag", result: { success: true, content: hugeOut } },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  if (boundedResEv.updates[0]?.sessionUpdate === "tool_call_update") {
    const firstBlock = boundedResEv.updates[0].content?.[0];
    assert.ok(
      firstBlock &&
        firstBlock.type === "content" &&
        firstBlock.content.type === "text" &&
        typeof firstBlock.content.text === "string",
    );
    assert.ok(firstBlock.content.text.length < 9_000);
    assert.equal(firstBlock.content.text, boundedResEv.updates[0].rawOutput);
  }

  // History replay for session/load
  const replay = translateZCodeHistoryMessages(
    [
      { role: "user", parts: [{ type: "text", text: "Hi" }] },
      { role: "assistant", parts: [{ type: "reasoning", text: "Think" }, { type: "text", text: "Hello" }] },
    ],
    "C:/workspace/app",
  );
  assert.deepEqual(
    replay.map((u) => u.sessionUpdate),
    ["user_message_chunk", "agent_thought_chunk", "agent_message_chunk"],
  );

  // Permission request/outcome round-trip
  const permReq = translateZCodePermissionRequest(
    "s1",
    {
      toolCallId: "p1",
      toolName: "Edit",
      input: { file_path: "C:\\workspace\\app\\a.ts", old_string: "a", new_string: "b" },
    },
    "C:/workspace/app",
  );
  assert.equal(permReq.toolCall.locations?.[0]?.path, "C:/workspace/app/a.ts");
  assert.equal(translateAcpOutcomeToZCode({ outcome: "selected", optionId: "allow" }).decision, "allow");
  assert.equal(translateAcpOutcomeToZCode({ outcome: "cancelled" }).decision, "deny");
});

test("Standalone zcode-acp binary passes full black-box ACP Conformance Suite (stdio)", async () => {
  const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-conf-"));
  const fakeBuiltin = path.join(wsDir, "zcode-builtin.json");
  fs.writeFileSync(fakeBuiltin, "{}", "utf8");
  try {
    const report = await runAcpConformanceSuite({
      command: process.execPath,
      args: [
        CLI_PATH,
        "--zcode-cli",
        FAKE_ZCODE_PATH,
        "--builtin-provider-config",
        fakeBuiltin,
      ],
      cwd: wsDir,
      promptText: "Hello ZCode",
      permissionPromptText: "[PERMISSION] write hello.txt",
      cancelPromptText: "[SLOW] cancel me",
      testModeId: "plan",
      testConfigOption: { configId: "thought_level", value: "low" },
      testLoadSession: true,
    });

    assert.equal(report.initialize.agentInfo.name, "zcode-acp");
    assert.equal(report.exitCode, 0);
    assert.equal(report.permissionRequests.length, 1);

    const sessionUpdates = report.updates
      .filter((u) => u.method === "session/update")
      .map((u) => (u.params?.update as { sessionUpdate?: string })?.sessionUpdate);
    assert.ok(sessionUpdates.includes("available_commands_update"));
    assert.ok(sessionUpdates.includes("agent_thought_chunk"));
    assert.ok(sessionUpdates.includes("agent_message_chunk"));
    assert.ok(sessionUpdates.includes("tool_call"));
    assert.ok(sessionUpdates.includes("tool_call_update"));
    assert.ok(sessionUpdates.includes("usage_update"));
    assert.ok(sessionUpdates.includes("user_message_chunk"), "session/load should replay user history");
  } finally {
    fs.rmSync(wsDir, { recursive: true, force: true });
  }
});

test("Adversarial review regressions: partial state.updated preserves models/commands, disallow never approves, tracker cleanup, relative perm path, CLI flag validation", async () => {
  // P1-3 & P1-4: Partial patch preserves availableModels, availableCommands, and clamps reasoningLevel to target model
  const fullCfg = buildAcpConfigFromSnapshot({
    session: {
      sessionId: "s1",
      mode: "build",
      model: { providerId: "bigmodel", modelId: "glm-5.4", options: { reasoningLevel: "high" } },
    },
    settings: {
      mode: { current: "build" },
      model: {
        available: [
          {
            ref: { providerId: "bigmodel", modelId: "glm-5.4" },
            label: "glm-5.4",
            reasoning: { levels: [{ value: "low" }, { value: "high" }], defaultLevel: "high" },
          },
          {
            ref: { providerId: "moonshot-kimi", modelId: "kimi-k3" },
            label: "kimi-k3",
            reasoning: { levels: [{ value: "low" }, { value: "max" }], defaultLevel: "max" },
          },
        ],
        current: { providerId: "bigmodel", modelId: "glm-5.4", options: { reasoningLevel: "high" } },
      },
    },
    slashCommands: [{ name: "plan", description: "Plan mode" }],
  });

  const afterModePatch = buildAcpConfigFromSnapshot(
    { settings: { mode: { current: "plan" } } },
    fullCfg,
  );
  assert.equal(afterModePatch.modes.currentModeId, "plan");
  assert.equal(afterModePatch.availableModels.length, 2, "Must preserve availableModels on mode-only patch");
  assert.equal(afterModePatch.configOptions.find((o) => o.id === "model")?.options.length, 2);
  assert.equal(afterModePatch.configOptions.find((o) => o.id === "thought_level")?.currentValue, "high");
  assert.equal(afterModePatch.availableCommands.length, 1, "Must preserve availableCommands on partial patch");

  // Switching to kimi-k3 clamps unsupported "high" to kimi-k3's defaultLevel "max"
  const afterModelSwitch = buildAcpConfigFromSnapshot(
    { settings: { model: { current: { providerId: "moonshot-kimi", modelId: "kimi-k3", options: { reasoningLevel: "high" } } } } },
    afterModePatch,
  );
  assert.equal(afterModelSwitch.configOptions.find((o) => o.id === "thought_level")?.currentValue, "max");

  // thoughtLevel.enabled === false omits thought_level option cleanly
  const afterThoughtDisabled = buildAcpConfigFromSnapshot(
    { settings: { thoughtLevel: { enabled: false } } },
    afterModelSwitch,
  );
  assert.equal(afterThoughtDisabled.configOptions.find((o) => o.id === "thought_level"), undefined);

  // P1-6: "disallow" / "not_allowed" MUST be denied, while opaque allow_once option MUST be allowed!
  assert.equal(translateAcpOutcomeToZCode({ outcome: "selected", optionId: "disallow" }).decision, "deny");
  assert.equal(translateAcpOutcomeToZCode({ outcome: "selected", optionId: "not_allowed" }).decision, "deny");
  assert.equal(translateAcpOutcomeToZCode({ outcome: "selected", optionId: "never_allow" }).decision, "deny");
  assert.equal(
    translateAcpOutcomeToZCode(
      { outcome: "selected", optionId: "opt_proceed_1" },
      [{ optionId: "opt_proceed_1", name: "Proceed", kind: "allow_once" }],
    ).decision,
    "allow",
  );

  // P3-15: Relative params.path is anchored to workspaceCwd
  const permRel = translateZCodePermissionRequest(
    "s1",
    {
      toolCallId: "p_rel",
      toolName: "CustomTool",
      path: "src/main.ts",
      options: [{ id: "disallow", label: "Disallow" }],
    },
    "C:/workspace/app",
  );
  assert.equal(permRel.toolCall.locations?.[0]?.path, "C:/workspace/app/src/main.ts");
  assert.equal(permRel.options[0]?.kind, "reject_once");

  // P2-13: SessionToolTracker deletes finished toolCallId on tool.updated result
  const tracker = { titleById: new Map<string, string>(), kindById: new Map<string, string>() };
  translateZCodeSessionEvent(
    { type: "model.streaming", payload: { kind: "tool_call", toolCallId: "tc_clean", toolName: "Read" } },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  assert.equal(tracker.titleById.has("tc_clean"), true);
  translateZCodeSessionEvent(
    { type: "tool.updated", payload: { kind: "result", toolCallId: "tc_clean", result: { success: true } } },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  assert.equal(tracker.titleById.has("tc_clean"), false);

  // P2-9: Invalid --surface fails fast with non-zero exit code
  const badCli = spawnSync(process.execPath, [CLI_PATH, "--surface", "invalid"], { encoding: "utf8" });
  assert.equal(badCli.status, 2);

  // Round 1 audit: ZCodeAcpAdapter reserves activeTurn synchronously before await ensureSessionReady
  // so concurrent prompt calls reject with -32010 and pre-send cancel resolves cleanly without unhandled rejection.
  const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-r1-"));
  const dummyBuiltin = path.join(wsDir, "zcode-builtin.json");
  fs.writeFileSync(dummyBuiltin, "{}", "utf8");
  const adapter = new ZCodeAcpAdapter({
    zcodeCliPath: FAKE_ZCODE_PATH,
    builtinProviderConfigFile: dummyBuiltin,
  });
  const ctx = {
    sendSessionUpdate: () => true,
    requestPermission: async () => ({ outcome: "cancelled" as const }),
    logStderr: () => {},
  };
  try {
    await adapter.initialize({}, ctx);
    const created = await adapter.newSession({ cwd: wsDir }, ctx);
    // Fire two concurrent prompts before the first even hits sendPrompt; 2nd must reject with -32010!
    const p1 = adapter.prompt({ sessionId: created.sessionId, prompt: [{ type: "text", text: "first" }] }, ctx);
    await assert.rejects(
      adapter.prompt({ sessionId: created.sessionId, prompt: [{ type: "text", text: "second" }] }, ctx),
      (err: unknown) => (err as { code?: number })?.code === -32010,
    );
    const r1 = await p1;
    assert.ok(r1.stopReason === "end_turn" || r1.stopReason === "cancelled");
  } finally {
    await adapter.shutdown();
    fs.rmSync(wsDir, { recursive: true, force: true });
  }
});

test("Live E2E regressions: singleton setModel snapshot preserves full availableModels & Windows Uninstall registry discovery resolves custom drives", () => {
  // Bug #1: zcode app-server returning a 1-item settings.model.available array on setModel
  // MUST preserve all previously discovered models while refreshing metadata for the selected one.
  const initialCfg = buildAcpConfigFromSnapshot({
    session: {
      sessionId: "s_models",
      mode: "build",
      model: { providerId: "moonshot-kimi", modelId: "kimi-k3" },
    },
    settings: {
      mode: { current: "build" },
      model: {
        current: { providerId: "moonshot-kimi", modelId: "kimi-k3" },
        available: [
          {
            ref: { providerId: "moonshot-kimi", modelId: "kimi-k3" },
            label: "kimi-k3",
            providerLabel: "Kimi",
            reasoning: { levels: [{ value: "low" }, { value: "max" }], defaultLevel: "max" },
          },
          {
            ref: { providerId: "moonshot-kimi", modelId: "kimi-k3-fast" },
            label: "kimi-k3-fast",
            providerLabel: "Kimi",
            reasoning: { levels: [{ value: "low" }, { value: "high" }], defaultLevel: "high" },
          },
          {
            ref: { providerId: "opencode", modelId: "deepseek-v4" },
            label: "deepseek-v4",
            providerLabel: "OpenCode Go (Chat)",
          },
        ],
      },
    },
  });
  assert.equal(initialCfg.availableModels.length, 3);

  const afterCollapsedSetModel = buildAcpConfigFromSnapshot(
    {
      settings: {
        model: {
          current: { providerId: "moonshot-kimi", modelId: "kimi-k3-fast" },
          available: [
            {
              ref: { providerId: "moonshot-kimi", modelId: "kimi-k3-fast" },
              label: "kimi-k3-fast",
              providerLabel: "Kimi",
              reasoning: { levels: [{ value: "low" }, { value: "high" }, { value: "max" }], defaultLevel: "max" },
            },
          ],
        },
      },
    },
    initialCfg,
  );
  assert.equal(afterCollapsedSetModel.availableModels.length, 3, "Singleton setModel snapshot must NOT collapse catalog");
  const modelOpt = afterCollapsedSetModel.configOptions.find((o) => o.id === "model");
  assert.equal(modelOpt?.currentValue, "moonshot-kimi/kimi-k3-fast");
  assert.equal(modelOpt?.options.length, 3);
  assert.equal(afterCollapsedSetModel.configOptions.find((o) => o.id === "thought_level")?.currentValue, "max");

  // Audit review P2-4: mode-only patch without thoughtLevel preserves non-default reasoning level
  const withLowThought = buildAcpConfigFromSnapshot(
    { settings: { thoughtLevel: { current: "low" } } },
    afterCollapsedSetModel,
  );
  assert.equal(withLowThought.configOptions.find((o) => o.id === "thought_level")?.currentValue, "low");
  const afterModeOnlyPatch = buildAcpConfigFromSnapshot(
    { settings: { mode: { current: "plan" } } },
    withLowThought,
  );
  assert.equal(
    afterModeOnlyPatch.configOptions.find((o) => o.id === "thought_level")?.currentValue,
    "low",
    "Mode-only update must preserve active non-default thought_level instead of reverting to model default",
  );

  // Full multi-model refresh (>= 2 items) still replaces cleanly
  const afterFullRefresh = buildAcpConfigFromSnapshot(
    {
      settings: {
        model: {
          current: { providerId: "provider-a", modelId: "m1" },
          available: [
            { ref: { providerId: "provider-a", modelId: "m1" }, label: "m1" },
            { ref: { providerId: "provider-a", modelId: "m2" }, label: "m2" },
          ],
        },
      },
    },
    afterCollapsedSetModel,
  );
  assert.equal(afterFullRefresh.availableModels.length, 2);

  // Bug #3 + audit review P2-2/P2-3/P3-3: parseWindowsUninstallRegistryOutput handles spaces+dash,
  // REG_EXPAND_SZ env expansion, drive roots, and ignores directory collisions.
  const sampleReg = [
    "HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\zcode-app",
    "    DisplayName    REG_SZ    ZCode 4.0.0",
    "    InstallLocation    REG_EXPAND_SZ    %CUSTOM_APP_ROOT%\\ZCode\\",
    '    UninstallString    REG_SZ    D:\\Apps - Dev\\ZCode\\Uninstall ZCode.exe /currentuser',
    "    DisplayIcon    REG_SZ    E:\\Alt - Dir\\ZCode\\icon.ico,0",
    "    InstallLocation    REG_SZ    F:\\",
  ].join("\r\n");
  assert.deepEqual(
    parseWindowsUninstallRegistryOutput(sampleReg, { CUSTOM_APP_ROOT: "D:\\CustomRoot" }),
    ["D:\\CustomRoot\\ZCode", "D:\\Apps - Dev\\ZCode", "E:\\Alt - Dir\\ZCode", "F:\\"],
  );

  const customRoot = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-winreg-"));
  try {
    const cliFile = path.join(customRoot, "resources", "glm", "zcode.cjs");
    const builtinFile = path.join(customRoot, "resources", "config", "provider", "zcode-builtin.json");
    fs.mkdirSync(path.dirname(cliFile), { recursive: true });
    fs.mkdirSync(path.dirname(builtinFile), { recursive: true });
    fs.writeFileSync(cliFile, "// stub", "utf8");
    fs.writeFileSync(builtinFile, "{}", "utf8");

    const spec = resolveZCodeLaunchSpec({
      platform: "win32",
      env: { LOCALAPPDATA: path.join(customRoot, "empty-local"), ProgramFiles: path.join(customRoot, "empty-pf") },
      windowsUninstallDirs: () => [customRoot],
    });
    assert.equal(spec.resolvedCliPath, cliFile);
    assert.equal(spec.builtinProviderConfigFile, builtinFile);
    assert.equal(spec.command, process.execPath);
  } finally {
    fs.rmSync(customRoot, { recursive: true, force: true });
  }
});

test("translateZCodeHistoryMessages replays nested ZCode desktop message records and filters synthetic/model-only entries", () => {
  const longOut = "x".repeat(9000);
  const updates = translateZCodeHistoryMessages(
    [
      {
        info: { role: "user", synthetic: true, visibility: "model-only" },
        parts: [{ type: "text", text: "Internal system injection must be hidden" }],
      },
      {
        info: { role: "user" },
        parts: [{ type: "text", text: "Inspect parser.ts and run tests" }],
      },
      {
        info: { role: "assistant" },
        parts: [
          { type: "step-start" },
          { type: "reasoning", text: "Checking parser implementation first." },
          {
            type: "tool",
            callId: "call_read_1",
            tool: "read",
            state: {
              status: "completed",
              title: "Read src/parser.ts",
              input: { filePath: "C:\\workspace\\app\\src\\parser.ts" },
              output: longOut,
            },
          },
          {
            type: "tool",
            callId: "call_bash_2",
            tool: "bash",
            state: {
              status: "error",
              input: { command: "npm test" },
              output: "Assertion failed",
            },
          },
          { type: "text", text: "Found a failing test in parser.ts." },
          { type: "step-finish" },
        ],
      },
    ],
    "C:/workspace/app",
  );

  assert.equal(updates.length, 5);
  assert.deepEqual(updates[0], {
    sessionUpdate: "user_message_chunk",
    content: { type: "text", text: "Inspect parser.ts and run tests" },
  });
  assert.deepEqual(updates[1], {
    sessionUpdate: "agent_thought_chunk",
    content: { type: "text", text: "Checking parser implementation first." },
  });
  assert.equal(updates[2]!.sessionUpdate, "tool_call");
  if (updates[2]!.sessionUpdate === "tool_call") {
    assert.equal(updates[2]!.toolCallId, "call_read_1");
    assert.equal(updates[2]!.title, "Read src/parser.ts");
    assert.equal(updates[2]!.kind, "read");
    assert.equal(updates[2]!.status, "completed");
    assert.deepEqual(updates[2]!.locations, [{ path: "C:/workspace/app/src/parser.ts" }]);
    const textItem = updates[2]!.content?.find((c) => c.type === "content");
    assert.ok(
      textItem &&
        textItem.type === "content" &&
        textItem.content.type === "text" &&
        typeof textItem.content.text === "string" &&
        textItem.content.text.endsWith("...[truncated]"),
    );
  }
  assert.equal(updates[3]!.sessionUpdate, "tool_call");
  if (updates[3]!.sessionUpdate === "tool_call") {
    assert.equal(updates[3]!.toolCallId, "call_bash_2");
    assert.equal(updates[3]!.kind, "execute");
    assert.equal(updates[3]!.status, "failed");
  }
  assert.deepEqual(updates[4], {
    sessionUpdate: "agent_message_chunk",
    content: { type: "text", text: "Found a failing test in parser.ts." },
  });

  // Audit review P1/P2/P3 regressions: malformed elements, duplicate toolCallId disambiguation,
  // part-level & flat synthetic/ignored filtering, input_text, state.error, title path norm, bounded rawInput.
  const edgeUpdates = translateZCodeHistoryMessages(
    [
      null as unknown as Record<string, unknown>,
      "primitive" as unknown as Record<string, unknown>,
      { role: "user", synthetic: true, parts: [{ type: "text", text: "flat synthetic hidden" }] },
      {
        info: { role: "user" },
        parts: [
          { type: "text", text: "hidden part", synthetic: true },
          { type: "text", text: "ignored part", ignored: true },
          { type: "input_text", text: "Real user input_text" },
          { type: "text", text: 12345 },
        ],
      },
      {
        info: { role: "assistant" },
        parts: [
          {
            type: "tool",
            callId: "dup_call",
            tool: "read",
            state: {
              status: "completed",
              title: "Read C:\\workspace\\app\\a.ts",
              input: { filePath: "C:\\workspace\\app\\a.ts", hugeField: "z".repeat(6000) },
            },
          },
          {
            type: "tool",
            callId: "dup_call",
            tool: "bash",
            state: {
              status: "error",
              error: { message: "Command exited with code 1" },
            },
          },
        ],
      },
    ],
    "C:/workspace/app",
  );
  assert.equal(edgeUpdates.length, 3);
  assert.deepEqual(edgeUpdates[0], {
    sessionUpdate: "user_message_chunk",
    content: { type: "text", text: "Real user input_text" },
  });
  assert.equal(edgeUpdates[1]!.sessionUpdate, "tool_call");
  assert.equal(edgeUpdates[2]!.sessionUpdate, "tool_call");
  if (edgeUpdates[1]!.sessionUpdate === "tool_call" && edgeUpdates[2]!.sessionUpdate === "tool_call") {
    assert.equal(edgeUpdates[1]!.toolCallId, "dup_call");
    assert.equal(edgeUpdates[2]!.toolCallId, "dup_call#2");
    assert.equal(edgeUpdates[1]!.title, "Read C:/workspace/app/a.ts");
    const rawIn = edgeUpdates[1]!.rawInput as Record<string, unknown> | undefined;
    assert.ok(rawIn && typeof rawIn.hugeField === "string" && rawIn.hugeField.endsWith("...[truncated]"));
    assert.equal(edgeUpdates[2]!.status, "failed");
    const errItem = edgeUpdates[2]!.content?.find((c) => c.type === "content");
    assert.ok(
      errItem &&
        errItem.type === "content" &&
        errItem.content.type === "text" &&
        errItem.content.text === "Command exited with code 1",
    );
  }
});

test("translateZCodeUserInputRequest and translateAcpOutcomeToZCodeUserInput handle structured questions", () => {
  const params = {
    requestId: "perm_u1",
    toolCallId: "call_u1",
    toolName: "AskUserQuestion",
    prompt: "Please choose one color.",
    input: {
      questions: [
        {
          header: "Color",
          question: "Pick a color",
          multiSelect: false,
          options: [
            { label: "Red", description: "Warm", value: "Red" },
            { label: "Blue", description: "Cool", value: "Blue" },
          ],
        },
      ],
    },
    questions: [
      {
        header: "Color",
        question: "Pick a color",
        multiSelect: false,
        options: [
          { label: "Red", description: "Warm", value: "Red" },
          { label: "Blue", description: "Cool", value: "Blue" },
        ],
      },
    ],
  };

  const acpReq = translateZCodeUserInputRequest("sess_1", params);
  assert.equal(acpReq.toolCall.kind, "question");
  assert.equal(acpReq.toolCall.title, "Pick a color");
  assert.deepEqual(
    acpReq.options.map((o) => o.optionId),
    ["q:0:0", "q:0:1", "decline"],
  );

  // Reply via direct optionId fallback
  const byOpt = translateAcpOutcomeToZCodeUserInput(
    { outcome: "selected", optionId: "q:0:1" },
    params,
    acpReq.options,
  );
  assert.equal(byOpt.approved, true);
  assert.deepEqual(byOpt.answers, { "Pick a color": "Blue" });

  // Reply via structured answers
  const byAnswers = translateAcpOutcomeToZCodeUserInput(
    { outcome: "selected", optionId: "submitted", answers: { "Pick a color": ["Red", "Blue"] } },
    params,
    acpReq.options,
  );
  assert.equal(byAnswers.submitted, true);
  assert.deepEqual(byAnswers.answers, { "Pick a color": "Red, Blue" });

  // Cancelled / decline
  const declined = translateAcpOutcomeToZCodeUserInput(
    { outcome: "selected", optionId: "decline" },
    params,
    acpReq.options,
  );
  assert.equal(declined.approved, false);
  assert.equal(declined.cancelled, true);
});

test(
  "Live integration: standalone zcode-acp against real local zcode app-server (set KITEON_LIVE_ZCODE=1)",
  { skip: process.env.KITEON_LIVE_ZCODE !== "1" },
  async () => {
    const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-live-"));
    try {
      const cliArgs = [CLI_PATH];
      if (process.env.ZCODE_CLI_PATH) {
        cliArgs.push("--zcode-cli", process.env.ZCODE_CLI_PATH);
      }
      if (process.env.ZCODE_BUILTIN_PROVIDER_CONFIG_FILE) {
        cliArgs.push("--builtin-provider-config", process.env.ZCODE_BUILTIN_PROVIDER_CONFIG_FILE);
      }
      const report = await runAcpConformanceSuite({
        command: process.execPath,
        args: cliArgs,
        cwd: wsDir,
        promptText: "Reply with only the word PONG",
        testModeId: "plan",
      });
      assert.equal(report.promptStopReason, "end_turn");
      assert.equal(report.exitCode, 0);
    } finally {
      fs.rmSync(wsDir, { recursive: true, force: true });
    }
  },
);
