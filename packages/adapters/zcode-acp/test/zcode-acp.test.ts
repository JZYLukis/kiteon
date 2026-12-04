import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  AcpPermissionOutcome,
  AcpPermissionRequestParams,
  AcpServerContext,
  LineJsonRpcSubprocess,
  runAcpConformanceSuite,
  toHostOsPath,
} from "@kiteon/adapter-sdk";
import {
  buildAcpConfigFromSnapshot,
  mapZCodeResultTypeToStopReason,
  parseModelConfigValue,
  parseWindowsUninstallRegistryOutput,
  readZCodeSubagentOutput,
  resolveZCodeLaunchSpec,
  translateAcpOutcomeToZCode,
  translateAcpOutcomeToZCodeUserInput,
  translateAcpMcpServersToZCode,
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

  // Prompt blocks -> text + image attachments (ZCode format: kind, filename, mimeType, dataBase64)
  const promptOut = translateAcpPromptBlocks([
    { type: "text", text: "Fix this screenshot" },
    { type: "image", mimeType: "image/png", data: "AAAA" },
    { type: "image", mimeType: "image/jpeg", data: "BBBB" },
    { type: "image", mimeType: "image/png", data: "   " },
  ]);
  assert.equal(promptOut.content, "Fix this screenshot");
  assert.deepEqual(promptOut.attachments, [
    { kind: "image", filename: "image.png", mimeType: "image/png", dataBase64: "AAAA" },
    { kind: "image", filename: "image.jpg", mimeType: "image/jpeg", dataBase64: "BBBB" },
  ]);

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
    assert.equal(agentUpd.kind, "other");
    assert.equal(agentUpd.title, "Explore: Check mobile renderer");
    const kiteonMeta = (agentUpd._meta as { kiteon?: Record<string, unknown> } | undefined)?.kiteon;
    assert.equal(kiteonMeta?.toolName, "Agent");
    const subMeta = kiteonMeta?.subagent as Record<string, unknown> | undefined;
    assert.equal(subMeta?.agentType, "Explore");
    assert.equal(subMeta?.description, "Check mobile renderer");
    assert.equal(subMeta?.prompt, "Inspect widget tree");
    assert.equal(subMeta?.status, "pending");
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
    assert.equal(todoEv.updates[0].kind, "other");
    assert.equal(
      (todoEv.updates[0]._meta as { kiteon?: { toolName?: string } } | undefined)?.kiteon?.toolName,
      "TodoWrite",
    );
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
    assert.equal(taskCreateEv.updates[0].kind, "other");
    assert.equal(
      (taskCreateEv.updates[0]._meta as { kiteon?: { toolName?: string } } | undefined)?.kiteon?.toolName,
      "TaskCreate",
    );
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
    assert.equal(mcpWebSearchEv.updates[0].kind, "search");
    assert.equal(
      (mcpWebSearchEv.updates[0]._meta as { kiteon?: { toolName?: string } } | undefined)?.kiteon?.toolName,
      "mcp__tools__web_search",
    );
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
    assert.equal(createAgentEv.updates[0].kind, "other");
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

test("translateAcpMcpServersToZCode normalizes ACP stdio/http/sse into ZCode's strict schema", () => {
  const servers = translateAcpMcpServersToZCode([
    {
      name: "paseo",
      type: "http",
      url: "http://127.0.0.1:6767/mcp/agents?callerAgentId=a1",
      headers: [{ name: "Authorization", value: "Bearer token" }],
      extra: "must be dropped (ZCode schema is strict)",
    },
    { name: "legacy-sse", type: "sse", url: "http://127.0.0.1:1/sse" },
    {
      name: "local",
      command: "node",
      cwd: "C:/workspace/app",
      args: ["server.js", 42],
      env: [{ name: "TOKEN", value: "x" }, { name: "MISSING_VALUE" }],
    },
    { name: "record-env", command: "node", args: [], env: { A: "1", B: 2, C: null } },
    { name: "", command: "empty-name-dropped" },
    { name: "broken-http", type: "http" },
    null,
    "nope",
  ]);

  assert.deepEqual(servers, [
    {
      name: "paseo",
      type: "http",
      url: "http://127.0.0.1:6767/mcp/agents?callerAgentId=a1",
      headers: [{ name: "Authorization", value: "Bearer token" }],
      isolation: "session",
    },
    {
      name: "legacy-sse",
      type: "sse",
      url: "http://127.0.0.1:1/sse",
      headers: [],
      isolation: "session",
    },
    {
      name: "local",
      command: "node",
      cwd: toHostOsPath("C:/workspace/app"),
      args: ["server.js"],
      env: [{ name: "TOKEN", value: "x" }],
      isolation: "session",
    },
    {
      name: "record-env",
      command: "node",
      args: [],
      env: [
        { name: "A", value: "1" },
        { name: "B", value: "2" },
      ],
      isolation: "session",
    },
  ]);

  // Later entries win by name, matching how clients merge config layers.
  assert.deepEqual(
    translateAcpMcpServersToZCode([
      { name: "dup", command: "first" },
      { name: "dup", type: "http", url: "http://127.0.0.1/dup" },
    ]),
    [{ name: "dup", type: "http", url: "http://127.0.0.1/dup", headers: [], isolation: "session" }],
  );

  // Non-arrays (and omitted values) are ignored instead of throwing.
  assert.deepEqual(translateAcpMcpServersToZCode(undefined), []);
  assert.deepEqual(translateAcpMcpServersToZCode({ name: "not-an-array" }), []);

  // MCP-prefixed Paseo tools must still be classified as subagent spawns.
  const tracker = { titleById: new Map<string, string>(), kindById: new Map<string, string>() };
  const ev = translateZCodeSessionEvent(
    {
      type: "model.streaming",
      payload: {
        kind: "tool_call",
        toolCallId: "tc_mcp_agent",
        toolName: "mcp__paseo__create_agent",
        input: { initialPrompt: "Audit the repository", background: true },
      },
    },
    "C:/workspace/app",
    200000,
    tracker,
    false,
  );
  const update = ev.updates[0]!;
  assert.equal(update.sessionUpdate, "tool_call");
  if (update.sessionUpdate === "tool_call") {
    assert.equal(update.kind, "other");
    assert.equal(update.title, "Audit the repository");
  }
});

test("ZCode native subagent events are projected onto the parent Agent tool call", () => {
  const ws = "C:/workspace/app";
  const tracker = { titleById: new Map<string, string>(), kindById: new Map<string, string>() };
  const textOf = (update: unknown): string => {
    const content = (update as { content?: Array<{ content?: { text?: string } }> }).content ?? [];
    return content.map((item) => item.content?.text ?? "").join("\n");
  };
  const run = (type: string, payload: Record<string, unknown>) =>
    translateZCodeSessionEvent({ type, payload }, ws, 200_000, tracker, false);

  const parent = run("model.streaming", {
    kind: "tool_call",
    toolCallId: "tc_agent",
    toolName: "Agent",
    input: { subagent_type: "Explore", description: "Scan files", prompt: "List files" },
  });
  assert.equal(parent.updates[0]?.sessionUpdate, "tool_call");

  const running = run("session.updated", {
    agentId: "agent_1",
    agentType: "Explore",
    childSessionId: "sess_sub_1",
    parentToolCallId: "tc_agent",
    status: "running",
  });
  const runningUpdate = running.updates[0]!;
  assert.equal(runningUpdate.sessionUpdate, "tool_call_update");
  if (runningUpdate.sessionUpdate === "tool_call_update") {
    assert.equal(runningUpdate.toolCallId, "tc_agent");
    assert.equal(runningUpdate.status, "in_progress");
    assert.match(textOf(runningUpdate), /\[Explore: Scan files\] running/);
  }

  const scheduled = run("tool.updated", {
    kind: "scheduled",
    toolCallId: "tool_sub_1",
    toolName: "Bash",
    input: { command: "ls -1" },
    parentToolCallId: "tc_agent",
    childSessionId: "sess_sub_1",
    agentType: "Explore",
    description: "Scan files",
    source: "subagent",
  });
  const scheduledUpdate = scheduled.updates[0]!;
  assert.equal(scheduledUpdate.sessionUpdate, "tool_call_update");
  if (scheduledUpdate.sessionUpdate === "tool_call_update") {
    assert.equal(scheduledUpdate.toolCallId, "tc_agent");
    assert.match(textOf(scheduledUpdate), /\[Explore: Scan files\] Bash: ls -1/);
  }

  const childResult = run("tool.updated", {
    kind: "result",
    toolCallId: "tool_sub_1",
    toolName: "Bash",
    result: { success: true, content: "alpha.txt\nbeta.txt" },
    parentToolCallId: "tc_agent",
    childSessionId: "sess_sub_1",
    agentType: "Explore",
    description: "Scan files",
    source: "subagent",
  });
  const resultUpdate = childResult.updates[0]!;
  assert.equal(resultUpdate.sessionUpdate, "tool_call_update");
  if (resultUpdate.sessionUpdate === "tool_call_update") {
    assert.equal(resultUpdate.toolCallId, "tc_agent");
    assert.match(textOf(resultUpdate), /\[Explore: Scan files\] Bash ok: alpha\.txt/);
    const subMeta = (resultUpdate._meta as { kiteon?: { subagent?: Record<string, unknown> } } | undefined)
      ?.kiteon?.subagent;
    assert.equal(subMeta?.agentType, "Explore");
    assert.equal(subMeta?.description, "Scan files");
    assert.equal(subMeta?.stepCount, 1);
    const steps = subMeta?.steps as Array<Record<string, unknown>> | undefined;
    assert.equal(steps?.length, 1);
    assert.equal(steps?.[0]?.id, "tool_sub_1");
    assert.equal(steps?.[0]?.title, "Bash: ls -1");
    assert.equal(steps?.[0]?.toolKind, "execute");
    assert.equal(steps?.[0]?.status, "completed");
    assert.equal(steps?.[0]?.text, "alpha.txt");
  }
  assert.ok(
    !childResult.updates.some((update) => update.sessionUpdate === "tool_call"),
    "child tool calls must not surface as orphan tool_call rows",
  );

  const completed = translateZCodeSessionEvent(
    {
      type: "session.updated",
      payload: {
        agentId: "agent_1",
        agentType: "Explore",
        childSessionId: "sess_sub_1",
        parentToolCallId: "tc_agent",
        status: "completed",
        totalDurationMs: 1500,
        totalToolUseCount: 1,
        outputFile: "C:/fake/.zcode/cli/agents/parent/agent_1/output.txt",
      },
    },
    ws,
    200_000,
    tracker,
    false,
    undefined,
    () => "Final answer from file",
  );
  const completedUpdate = completed.updates[0]!;
  assert.equal(completedUpdate.sessionUpdate, "tool_call_update");
  if (completedUpdate.sessionUpdate === "tool_call_update") {
    assert.equal(completedUpdate.status, "completed");
    assert.match(textOf(completedUpdate), /\[Explore: Scan files\] completed \(1\.5s, 1 tool\)/);
    assert.match(textOf(completedUpdate), /Subagent final result:\nFinal answer from file/);
    const subMeta = (completedUpdate._meta as { kiteon?: { subagent?: Record<string, unknown> } } | undefined)
      ?.kiteon?.subagent;
    assert.equal(subMeta?.status, "completed");
    assert.equal(subMeta?.result, "Final answer from file");
    assert.equal(subMeta?.subtitle, "1.5s · 1 tool");
  }

  const notification = run("turn.started", {
    input: [
      "<task-notification>",
      "<task-id>agent_1</task-id>",
      "<tool-use-id>tc_agent</tool-use-id>",
      "<status>completed</status>",
      '<summary>Agent "Scan files" finished</summary>',
      "<result>Found alpha.txt and beta.txt</result>",
      "</task-notification>",
    ].join("\n"),
  });
  const notificationUpdate = notification.updates[0]!;
  assert.equal(notificationUpdate.sessionUpdate, "tool_call_update");
  if (notificationUpdate.sessionUpdate === "tool_call_update") {
    assert.equal(notificationUpdate.toolCallId, "tc_agent");
    assert.equal(notificationUpdate.status, "completed");
    assert.match(textOf(notificationUpdate), /Subagent finished: Agent "Scan files" finished/);
    assert.match(textOf(notificationUpdate), /Found alpha\.txt and beta\.txt/);
  }

  // The same result already surfaced from output.txt must not be appended twice.
  const duplicateNotification = run("turn.started", {
    input: [
      "<task-notification>",
      "<task-id>agent_1</task-id>",
      "<tool-use-id>tc_agent</tool-use-id>",
      "<status>completed</status>",
      "<result>Final answer from file</result>",
      "</task-notification>",
    ].join("\n"),
  });
  assert.equal(duplicateNotification.updates.length, 0);

  // Background subagent: parent tool result keeps structured subagent in_progress until child finishes.
  const bgLaunch = run("model.streaming", {
    kind: "tool_call",
    toolCallId: "tc_bg_1",
    toolName: "Agent",
    input: {
      subagent_type: "Plan",
      description: "Draft plan",
      prompt: "Outline rollout steps",
      run_in_background: true,
    },
  });
  assert.equal(bgLaunch.updates[0]?.sessionUpdate, "tool_call");
  const bgParentAck = run("tool.updated", {
    kind: "result",
    toolCallId: "tc_bg_1",
    result: { success: true, content: "Agent launched in background" },
  });
  const bgAckUpd = bgParentAck.updates[0];
  assert.equal(bgAckUpd?.sessionUpdate, "tool_call_update");
  if (bgAckUpd?.sessionUpdate === "tool_call_update") {
    const subMeta = (bgAckUpd._meta as { kiteon?: { subagent?: Record<string, unknown> } } | undefined)
      ?.kiteon?.subagent;
    assert.equal(subMeta?.status, "in_progress");
    assert.equal(subMeta?.subtitle, "Agent launched in background");
    assert.equal(subMeta?.result, undefined);
  }
  const bgFinish = run("turn.started", {
    input: [
      "<task-notification>",
      "<task-id>bg_task_1</task-id>",
      "<tool-use-id>tc_bg_1</tool-use-id>",
      "<status>completed</status>",
      "<summary>Background plan done</summary>",
      "<result>Step 1: Ship cleanly.</result>",
      "</task-notification>",
    ].join("\n"),
  });
  const bgFinishUpd = bgFinish.updates[0];
  if (bgFinishUpd?.sessionUpdate === "tool_call_update") {
    const subMeta = (bgFinishUpd._meta as { kiteon?: { subagent?: Record<string, unknown> } } | undefined)
      ?.kiteon?.subagent;
    assert.equal(subMeta?.status, "completed");
    assert.equal(subMeta?.result, "Step 1: Ship cleanly.");
  }

  // History replay emits `_meta.kiteon.subagent` for persisted Agent tool and subagent parts.
  const histSub = translateZCodeHistoryMessages(
    [
      {
        info: { role: "assistant" },
        parts: [
          {
            type: "tool",
            callId: "hist_agent_1",
            tool: "Agent",
            state: {
              status: "completed",
              input: {
                subagent_type: "Explore",
                description: "Inspect router",
                prompt: "Check routes",
              },
              output: "Routes verified.",
            },
          },
          {
            type: "subagent",
            id: "hist_sub_part_2",
            agentType: "Plan",
            description: "Review architecture",
            state: { status: "completed", output: "Looks solid." },
          },
        ],
      },
    ],
    ws,
  );
  assert.equal(histSub.length, 2);
  if (histSub[0]?.sessionUpdate === "tool_call" && histSub[1]?.sessionUpdate === "tool_call") {
    assert.equal(histSub[0].kind, "other");
    const m0 = (histSub[0]._meta as { kiteon?: { toolName?: string; subagent?: Record<string, unknown> } })?.kiteon;
    assert.equal(m0?.toolName, "Agent");
    assert.equal(m0?.subagent?.agentType, "Explore");
    assert.equal(m0?.subagent?.description, "Inspect router");
    assert.equal(m0?.subagent?.prompt, "Check routes");
    assert.equal(m0?.subagent?.result, "Routes verified.");

    const m1 = (histSub[1]._meta as { kiteon?: { toolName?: string; subagent?: Record<string, unknown> } })?.kiteon;
    assert.equal(m1?.toolName, "Agent");
    assert.equal(m1?.subagent?.agentType, "Plan");
    assert.equal(m1?.subagent?.description, "Review architecture");
    assert.equal(m1?.subagent?.result, "Looks solid.");
  }
});

test("ACP mcpServers are forwarded to ZCode session/create and re-sent on session/load", async () => {
  const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-mcp-"));
  const dummyBuiltin = path.join(wsDir, "zcode-builtin.json");
  fs.writeFileSync(dummyBuiltin, "{}", "utf8");

  const updates: Array<{ sessionUpdate?: string; content?: { text?: string } }> = [];
  const ctx = {
    sendSessionUpdate: (_sessionId: string, update: unknown) => {
      updates.push(update as { sessionUpdate?: string; content?: { text?: string } });
      return true;
    },
    requestPermission: async () => ({ outcome: "cancelled" as const }),
    logStderr: () => {},
  };
  const adapter = new ZCodeAcpAdapter({
    zcodeCliPath: FAKE_ZCODE_PATH,
    builtinProviderConfigFile: dummyBuiltin,
  });

  try {
    await adapter.initialize({}, ctx);
    const created = await adapter.newSession(
      {
        cwd: wsDir,
        mcpServers: [
          {
            name: "paseo",
            type: "http",
            url: "http://127.0.0.1:6767/mcp/agents?callerAgentId=agent_1",
            headers: [{ name: "Authorization", value: "Bearer token-1" }],
          },
          { name: "local", command: "node", args: ["mcp.js"], env: [{ name: "TOKEN", value: "local-token" }] },
        ],
      },
      ctx,
    );

    const first = await adapter.prompt(
      { sessionId: created.sessionId, prompt: [{ type: "text", text: "[MCP] first" }] },
      ctx,
    );
    assert.equal(first.stopReason, "end_turn");
    const firstText = updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => u.content?.text ?? "")
      .join("");
    assert.ok(firstText.includes('"name":"paseo"'), firstText);
    assert.ok(firstText.includes('"type":"http"'), firstText);
    assert.ok(firstText.includes('"isolation":"session"'), firstText);
    assert.ok(firstText.includes('"name":"local"'), firstText);

    // session/load replaces the set; omitting mcpServers keeps the previous set.
    await adapter.loadSession(
      {
        sessionId: created.sessionId,
        cwd: wsDir,
        mcpServers: [
          { name: "paseo", type: "http", url: "http://127.0.0.1:6767/mcp/agents?callerAgentId=agent_2", headers: [] },
        ],
      },
      ctx,
    );
    // loadSession replays prior history; drop it so only the new turn is asserted.
    updates.length = 0;
    const second = await adapter.prompt(
      { sessionId: created.sessionId, prompt: [{ type: "text", text: "[MCP] second" }] },
      ctx,
    );
    assert.equal(second.stopReason, "end_turn");
    const secondText = updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => u.content?.text ?? "")
      .join("");
    assert.ok(secondText.includes("agent_2"), secondText);
    assert.ok(!secondText.includes('"name":"local"'), secondText);

    updates.length = 0;
    await adapter.loadSession({ sessionId: created.sessionId, cwd: wsDir }, ctx);
    updates.length = 0;
    const third = await adapter.prompt(
      { sessionId: created.sessionId, prompt: [{ type: "text", text: "[MCP] third" }] },
      ctx,
    );
    assert.equal(third.stopReason, "end_turn");
    const thirdText = updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => u.content?.text ?? "")
      .join("");
    assert.ok(thirdText.includes("agent_2"), "omitting mcpServers must preserve the stored session set");
  } finally {
    await adapter.shutdown();
    fs.rmSync(wsDir, { recursive: true, force: true });
  }
});

test("ACP adapter surfaces native ZCode subagent activity under the parent Agent tool call", async () => {
  const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-subagent-"));
  const dummyBuiltin = path.join(wsDir, "zcode-builtin.json");
  fs.writeFileSync(dummyBuiltin, "{}", "utf8");

  const updates: Array<{
    sessionUpdate?: string;
    toolCallId?: string;
    title?: string;
    kind?: string;
    content?: Array<{ content?: { text?: string } }>;
  }> = [];
  const ctx = {
    sendSessionUpdate: (_sessionId: string, update: unknown) => {
      updates.push(
        update as {
          sessionUpdate?: string;
          toolCallId?: string;
          title?: string;
          kind?: string;
          content?: Array<{ content?: { text?: string } }>;
        },
      );
      return true;
    },
    requestPermission: async () => ({ outcome: "cancelled" as const }),
    logStderr: () => {},
  };
  const adapter = new ZCodeAcpAdapter({
    zcodeCliPath: FAKE_ZCODE_PATH,
    builtinProviderConfigFile: dummyBuiltin,
  });

  try {
    await adapter.initialize({}, ctx);
    const created = await adapter.newSession({ cwd: wsDir }, ctx);
    const result = await adapter.prompt(
      { sessionId: created.sessionId, prompt: [{ type: "text", text: "[SUBAGENT]" }] },
      ctx,
    );
    assert.equal(result.stopReason, "end_turn");

    const parentCall = updates.find(
      (update) => update.sessionUpdate === "tool_call" && update.toolCallId === "tc_agent_1",
    );
    assert.ok(parentCall, "parent Agent tool_call must be emitted");
    assert.equal(parentCall?.title, "Explore: Scan files");
    assert.equal(parentCall?.kind, "other");

    const projectedText = updates
      .filter((update) => update.sessionUpdate === "tool_call_update" && update.toolCallId === "tc_agent_1")
      .flatMap((update) => update.content ?? [])
      .map((item) => item.content?.text ?? "")
      .join("\n");
    assert.match(projectedText, /\[Explore: Scan files\] running/);
    assert.match(projectedText, /Bash: ls -1/);
    assert.match(projectedText, /Bash ok: alpha\.txt/);
    assert.match(projectedText, /Subagent finished: Agent "Scan files" finished/);
    assert.match(projectedText, /Found alpha\.txt/);
    assert.match(projectedText, /\[Explore: Scan files\] completed/);

    assert.ok(
      !updates.some(
        (update) => update.sessionUpdate === "tool_call" && update.toolCallId === "tool_child_1",
      ),
      "child tool calls must not create separate tool_call rows",
    );
  } finally {
    await adapter.shutdown();
    fs.rmSync(wsDir, { recursive: true, force: true });
  }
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
  assert.equal(acpReq.toolCall.kind, "other");
  assert.equal(
    (acpReq.toolCall._meta as { kiteon?: { toolName?: string } } | undefined)?.kiteon?.toolName,
    "AskUserQuestion",
  );
  assert.equal(acpReq.toolCall.title, "Pick a color");
  assert.deepEqual(
    acpReq.options.map((o) => o.optionId),
    ["q:0:0", "q:0:1", "decline"],
  );

  // Reply via direct optionId fallback -> strict { action, content }
  const byOpt = translateAcpOutcomeToZCodeUserInput(
    { outcome: "selected", optionId: "q:0:1" },
    params,
    acpReq.options,
  );
  assert.deepEqual(byOpt, {
    action: "accept",
    content: { answers: { "Pick a color": "Blue" } },
  });

  // Reply via structured answers + annotations -> strict { action, content: { answers, annotations } }
  const byAnswers = translateAcpOutcomeToZCodeUserInput(
    {
      outcome: "selected",
      optionId: "submitted",
      answers: { "Pick a color": ["Red", "Blue"] },
      updatedInput: { annotations: { p1: "Note" } },
    },
    params,
    acpReq.options,
  );
  assert.deepEqual(byAnswers, {
    action: "accept",
    content: {
      annotations: { p1: "Note" },
      answers: { "Pick a color": "Red, Blue" },
    },
  });

  // Decline vs Cancelled -> strict { action: "decline" | "cancel", reason? }
  const declined = translateAcpOutcomeToZCodeUserInput(
    { outcome: "selected", optionId: "decline", message: "No thanks" },
    params,
    acpReq.options,
  );
  assert.deepEqual(declined, { action: "decline", reason: "No thanks" });

  const cancelled = translateAcpOutcomeToZCodeUserInput(
    { outcome: "cancelled", message: "Timed out" },
    params,
    acpReq.options,
  );
  assert.deepEqual(cancelled, { action: "cancel", reason: "Timed out" });
});

test("P1-18/P1-19/P1-20 & P2 hardening: strict permission/userInput schemas, image blocks, tool error, stopReasons, mcpCapabilities, mcp validation, subagent output jail, task-notification & session cleanup", async () => {
  // 1. P1-18: strict permission responses (no behavior/approved/scope, allow_always -> permissionUpdates, option.response preserved & sanitized)
  const allowAlwaysResp = translateAcpOutcomeToZCode(
    { outcome: "selected", optionId: "allow_always" },
    [{ optionId: "allow_always", name: "Always", kind: "allow_always" }],
    { toolName: "Bash" },
  );
  assert.deepEqual(allowAlwaysResp, {
    decision: "allow",
    permissionUpdates: [{ type: "addRules", behavior: "allow", rules: [{ toolName: "Bash" }] }],
  });

  const optionResp = translateAcpOutcomeToZCode(
    { outcome: "selected", optionId: "opt_custom" },
    [{ optionId: "opt_custom", name: "Escalate", kind: "allow_once" }],
    {
      toolName: "Bash",
      options: [
        {
          optionId: "opt_custom",
          name: "Escalate",
          response: {
            decision: "escalate",
            reason: "Needs elevated prompt",
            permissionUpdates: [{ type: "setMode", mode: "ask" }],
            forbiddenExtraKey: true,
          },
        },
      ],
    },
  );
  assert.deepEqual(optionResp, {
    decision: "escalate",
    reason: "Needs elevated prompt",
    permissionUpdates: [{ type: "setMode", mode: "ask" }],
  });

  // 2. P1-19: tool.updated kind:"error" in non-subagent branch, stopReasons, and P2 turn.failed object error
  const tracker = { titleById: new Map<string, string>(), kindById: new Map<string, string>() };
  translateZCodeSessionEvent(
    { type: "model.streaming", payload: { kind: "tool_call", toolCallId: "tc_err_1", toolName: "Bash", input: { command: "false" } } },
    "C:/workspace/app",
    200_000,
    tracker,
    false,
  );
  assert.equal(tracker.titleById.has("tc_err_1"), true);
  const errToolEv = translateZCodeSessionEvent(
    {
      type: "tool.updated",
      payload: {
        kind: "error",
        toolCallId: "tc_err_1",
        error: { type: "exec_error", message: "Exit code 1", detail: "stderr output" },
      },
    },
    "C:/workspace/app",
    200_000,
    tracker,
    false,
  );
  assert.equal(tracker.titleById.has("tc_err_1"), false);
  assert.equal(errToolEv.updates.length, 1);
  if (errToolEv.updates[0]?.sessionUpdate === "tool_call_update") {
    assert.equal(errToolEv.updates[0].status, "failed");
    assert.equal(errToolEv.updates[0].rawOutput, "Exit code 1: stderr output");
  }

  assert.equal(mapZCodeResultTypeToStopReason("error_max_turns", false), "max_turn_requests");
  assert.equal(mapZCodeResultTypeToStopReason("error_max_tool_calls", false), "max_turn_requests");
  assert.equal(mapZCodeResultTypeToStopReason("error_max_budget", false), "refusal");
  assert.equal(mapZCodeResultTypeToStopReason("error_during_execution", false), "refusal");
  assert.equal(mapZCodeResultTypeToStopReason("error_something_new", false), "refusal");
  assert.equal(mapZCodeResultTypeToStopReason("error_during_execution", true), "cancelled");

  const execErrTurn = translateZCodeSessionEvent(
    {
      type: "turn.completed",
      payload: { resultType: "error_during_execution", error: { message: "Provider failure" } },
    },
    "C:/workspace/app",
    200_000,
    tracker,
    false,
  );
  assert.equal(execErrTurn.turnCompleted?.stopReason, "refusal");
  assert.equal(execErrTurn.updates.length, 1);

  const longDetail = "D".repeat(5_000);
  const failedTurn = translateZCodeSessionEvent(
    {
      type: "turn.failed",
      payload: { error: { type: "rate_limit", message: "Throttled", detail: longDetail } },
    },
    "C:/workspace/app",
    200_000,
    tracker,
    false,
  );
  assert.equal(failedTurn.turnCompleted?.stopReason, "refusal");
  assert.ok(failedTurn.turnCompleted?.errorMessage?.startsWith("Throttled: "));
  assert.ok((failedTurn.turnCompleted?.errorMessage?.length ?? 0) <= 4_020);

  // 3. P2: <task-notification> requires leading prefix, supports multiple blocks, suppresses <result> on failed+<note>
  const proseMention = translateZCodeSessionEvent(
    {
      type: "turn.started",
      payload: {
        input: "User asked: please inspect <task-notification><tool-use-id>tc_x</tool-use-id></task-notification>",
      },
    },
    "C:/workspace/app",
    200_000,
    tracker,
    false,
  );
  assert.equal(proseMention.updates.length, 0);

  const multiNotif = translateZCodeSessionEvent(
    {
      type: "turn.started",
      payload: {
        input: [
          "<task-notification>",
          "<task-id>t1</task-id>",
          "<tool-use-id>tc_m1</tool-use-id>",
          "<status>completed</status>",
          "<summary>First done</summary>",
          "<result>Result 1</result>",
          "</task-notification>",
          "<task-notification>",
          "<task-id>t2</task-id>",
          "<tool-use-id>tc_m2</tool-use-id>",
          "<status>failed</status>",
          "<summary>Second failed</summary>",
          "<note>Timed out</note>",
          "<result>NOISY_RAW_FAILURE_DUMP</result>",
          "</task-notification>",
        ].join("\n"),
      },
    },
    "C:/workspace/app",
    200_000,
    tracker,
    false,
  );
  assert.equal(multiNotif.updates.length, 2);
  if (multiNotif.updates[1]?.sessionUpdate === "tool_call_update") {
    assert.equal(multiNotif.updates[1].status, "failed");
    const subMeta = (multiNotif.updates[1]._meta as { kiteon?: { subagent?: Record<string, unknown> } })?.kiteon?.subagent;
    assert.equal(subMeta?.result, undefined);
    const text = (multiNotif.updates[1].content?.[0] as { content?: { text?: string } })?.content?.text ?? "";
    assert.ok(!text.includes("NOISY_RAW_FAILURE_DUMP"));
  }

  // 4. P2: mcp-servers.ts URL/cwd validation, bounds & stderr logging
  const droppedLogs: string[] = [];
  const rawServers: Array<Record<string, unknown>> = [
    { name: "ok-local", type: "http", url: "http://127.0.0.1:6767/mcp", headers: [{ name: "Bad\r\nHeader", value: "x" }, { name: "X-Ok", value: "1" }] },
    { name: "bad-file", type: "http", url: "file:///etc/passwd" },
    { name: "bad-js", type: "sse", url: "javascript:alert(1)" },
    { name: "bad-ctrl", type: "http", url: "http://127.0.0.1/\x07" },
    { name: "bad-meta", type: "http", url: "http://169.254.169.254/latest/meta-data" },
    { name: "rel-cwd", command: "node", cwd: "relative/dir", args: Array.from({ length: 80 }, (_, i) => `a${i}`) },
  ];
  for (let i = 0; i < 70; i += 1) {
    rawServers.push({ name: `srv_${i}`, command: "node", args: [] });
  }
  const validatedMcp = translateAcpMcpServersToZCode(rawServers, (msg) => droppedLogs.push(msg));
  assert.equal(validatedMcp.length, 64);
  const okLocal = validatedMcp.find((s) => s.name === "ok-local");
  assert.ok(okLocal && "headers" in okLocal);
  assert.deepEqual(okLocal.headers, [{ name: "X-Ok", value: "1" }]);
  const relCwd = validatedMcp.find((s) => s.name === "rel-cwd");
  assert.ok(relCwd && "args" in relCwd);
  assert.equal(relCwd.cwd, undefined);
  assert.equal(relCwd.args.length, 64);
  assert.ok(droppedLogs.some((m) => m.includes("bad-file")));
  assert.ok(droppedLogs.some((m) => m.includes("bad-meta")));
  assert.ok(droppedLogs.some((m) => m.includes("rel-cwd")));

  // 5. P2: readZCodeSubagentOutput containment + symlink escape rejection
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-subout-"));
  try {
    const dataDir = path.join(tmpRoot, "zcode-data");
    const validOut = path.join(dataDir, "cli", "agents", "sess_p1", "agent_a1", "output.txt");
    const wrongDepthOut = path.join(dataDir, "cli", "agents", "output.txt");
    const outsideDir = path.join(tmpRoot, "outside");
    const outsideFile = path.join(outsideDir, "output.txt");
    const escapedDir = path.join(dataDir, "cli", "agents", "sess_p1", "escaped_agent");
    fs.mkdirSync(path.dirname(validOut), { recursive: true });
    fs.mkdirSync(outsideDir, { recursive: true });
    fs.writeFileSync(validOut, "Valid subagent output", "utf8");
    fs.writeFileSync(wrongDepthOut, "Wrong depth", "utf8");
    fs.writeFileSync(outsideFile, "ESCAPED_SECRET", "utf8");
    fs.symlinkSync(outsideDir, escapedDir, process.platform === "win32" ? "junction" : "dir");

    assert.equal(readZCodeSubagentOutput(validOut, { zcodeDataDir: dataDir }), "Valid subagent output");
    assert.equal(readZCodeSubagentOutput("cli/agents/sess_p1/agent_a1/output.txt", { zcodeDataDir: dataDir }), undefined);
    assert.equal(readZCodeSubagentOutput(wrongDepthOut, { zcodeDataDir: dataDir }), undefined);
    assert.equal(readZCodeSubagentOutput(path.join(escapedDir, "output.txt"), { zcodeDataDir: dataDir }), undefined);
    assert.equal(readZCodeSubagentOutput(outsideFile, { zcodeDataDir: dataDir }), undefined);
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }

  // 6. P2: CLI --default-mode validation
  const badModeCli = spawnSync(process.execPath, [CLI_PATH, "--default-mode", "bogus"], { encoding: "utf8" });
  assert.equal(badModeCli.status, 2);

  // 7. End-to-end adapter tests: mcpCapabilities, image attachment, [PERMISSION_WITH_RESPONSE], [QUESTION], [PLAN_APPROVAL], and session/new failure cleanup
  const wsDir = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-e2e-"));
  const dummyBuiltin = path.join(wsDir, "zcode-builtin.json");
  fs.writeFileSync(dummyBuiltin, "{}", "utf8");
  const updates: Array<Record<string, unknown>> = [];
  let nextPermHandler: ((req: AcpPermissionRequestParams) => AcpPermissionOutcome) | null = null;
  const ctx: AcpServerContext = {
    sendSessionUpdate: (_sessionId, update) => {
      updates.push(update as Record<string, unknown>);
      return true;
    },
    requestPermission: async (req) => {
      if (nextPermHandler) return nextPermHandler(req);
      return { outcome: "cancelled" };
    },
    logStderr: () => {},
  };

  const adapter = new ZCodeAcpAdapter({
    zcodeCliPath: FAKE_ZCODE_PATH,
    builtinProviderConfigFile: dummyBuiltin,
  });
  try {
    const init = await adapter.initialize({}, ctx);
    assert.deepEqual(init.agentCapabilities.mcpCapabilities, { http: true, sse: true });

    const created = await adapter.newSession({ cwd: wsDir }, ctx);

    // Image attachment E2E
    const imgRes = await adapter.prompt(
      {
        sessionId: created.sessionId,
        prompt: [
          { type: "text", text: "Check image" },
          { type: "image", mimeType: "image/webp", data: "UklGRg==" },
        ],
      },
      ctx,
    );
    assert.equal(imgRes.stopReason, "end_turn");

    // Permission with option.response preserved & strict-validated
    nextPermHandler = () => ({ outcome: "selected", optionId: "allow_always" });
    const permRes = await adapter.prompt(
      { sessionId: created.sessionId, prompt: [{ type: "text", text: "[PERMISSION_WITH_RESPONSE]" }] },
      ctx,
    );
    assert.equal(permRes.stopReason, "end_turn");
    const permText = updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => ((u.content as { text?: string })?.text ?? ""))
      .join("");
    assert.ok(permText.includes('"decision":"allow"'));
    assert.ok(permText.includes('"permissionUpdates"'));

    // Question round-trip strict-validated
    updates.length = 0;
    nextPermHandler = (req) => {
      const tc = req.toolCall as { kind?: string; _meta?: { kiteon?: { toolName?: string } } };
      assert.equal(tc.kind, "other");
      assert.equal(tc._meta?.kiteon?.toolName, "AskUserQuestion");
      return { outcome: "selected", optionId: "q:0:1" };
    };
    const qRes = await adapter.prompt(
      { sessionId: created.sessionId, prompt: [{ type: "text", text: "[QUESTION]" }] },
      ctx,
    );
    assert.equal(qRes.stopReason, "end_turn");
    const qText = updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => ((u.content as { text?: string })?.text ?? ""))
      .join("");
    assert.ok(qText.includes('"action":"accept"'));
    assert.ok(qText.includes('"color":"Blue"'));

    // Plan approval round-trip strict-validated
    updates.length = 0;
    nextPermHandler = (req) => {
      const tc = req.toolCall as { kind?: string; _meta?: { kiteon?: { toolName?: string } } };
      assert.equal(tc.kind, "other");
      assert.equal(tc._meta?.kiteon?.toolName, "ExitPlanMode");
      return { outcome: "selected", optionId: "decline", message: "Revise step 2" };
    };
    const planRes = await adapter.prompt(
      { sessionId: created.sessionId, prompt: [{ type: "text", text: "[PLAN_APPROVAL]" }] },
      ctx,
    );
    assert.equal(planRes.stopReason, "end_turn");
    const planText = updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => ((u.content as { text?: string })?.text ?? ""))
      .join("");
    assert.ok(planText.includes('"action":"decline"'));
    assert.ok(planText.includes('"reason":"Revise step 2"'));
  } finally {
    await adapter.shutdown();
  }

  // session/new setMode failure cleans up local + remote session (session/close)
  const failAdapter = new ZCodeAcpAdapter({
    zcodeCliPath: FAKE_ZCODE_PATH,
    builtinProviderConfigFile: dummyBuiltin,
    defaultMode: "__fail_mode__",
  });
  try {
    await failAdapter.initialize({}, ctx);
    await assert.rejects(() => failAdapter.newSession({ cwd: wsDir }, ctx), /__fail_mode__/);
    const listed = await failAdapter.listSessions({ cwd: wsDir }, ctx);
    assert.equal(listed.sessions.length, 0, "Failed newSession must close remote session cleanly");
  } finally {
    await failAdapter.shutdown();
    fs.rmSync(wsDir, { recursive: true, force: true });
  }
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

test("P2 regressions: UNC MCP cwd rejected, session/load cwd mismatch rejected, wedged cancel & inactivity watchdog recovery, user attachment history replay, strict fake-server MCP schema", async () => {
  // 1. UNC paths in MCP stdio cwd must be rejected
  const uncLogs: string[] = [];
  const uncServers = translateAcpMcpServersToZCode(
    [
      { name: "unc-win", command: "node", cwd: "\\\\evil-server\\share\\dir" },
      { name: "unc-posix", command: "node", cwd: "//evil-server/share/dir" },
      { name: "unc-ext", command: "node", cwd: "\\\\?\\UNC\\evil-server\\share\\dir" },
      { name: "unc-file", command: "node", cwd: "file://evil-server/share/dir" },
    ],
    (m) => uncLogs.push(m),
  );
  assert.equal(uncServers.length, 4);
  for (const srv of uncServers) {
    assert.ok("command" in srv);
    assert.equal(srv.cwd, undefined, `UNC cwd must be dropped for ${srv.name}`);
  }
  assert.equal(uncLogs.length, 4);

  // 2. User file, image, and input_image parts survive translateZCodeHistoryMessages
  const historyWithAttachments = translateZCodeHistoryMessages(
    [
      {
        info: { role: "user" },
        parts: [
          { type: "text", text: "See attached files" },
          { type: "image", mimeType: "image/png", data: "QUFB" },
          { type: "input_image", image_url: { url: "data:image/jpeg;base64, QkJC " } },
          { type: "file", mime: "image/webp", url: "data:image/webp;base64,Q0ND", filename: "shot.webp" },
          { type: "file", mime: "text/plain", url: "file:///workspace/notes.txt", filename: "notes.txt" },
          { type: "file", path: "src\\app.ts", filename: "app.ts" },
        ],
      },
    ],
    "C:\\workspace\\proj",
  );
  assert.equal(historyWithAttachments.length, 6);
  assert.deepEqual(historyWithAttachments[0], {
    sessionUpdate: "user_message_chunk",
    content: { type: "text", text: "See attached files" },
  });
  assert.deepEqual(historyWithAttachments[1], {
    sessionUpdate: "user_message_chunk",
    content: { type: "image", mimeType: "image/png", data: "QUFB" },
  });
  assert.deepEqual(historyWithAttachments[2], {
    sessionUpdate: "user_message_chunk",
    content: { type: "image", mimeType: "image/jpeg", data: "QkJC" },
  });
  assert.deepEqual(historyWithAttachments[3], {
    sessionUpdate: "user_message_chunk",
    content: { type: "image", mimeType: "image/webp", data: "Q0ND" },
  });
  assert.deepEqual(historyWithAttachments[4], {
    sessionUpdate: "user_message_chunk",
    content: {
      type: "resource_link",
      uri: "file:///workspace/notes.txt",
      name: "notes.txt",
      mimeType: "text/plain",
    },
  });
  assert.deepEqual(historyWithAttachments[5], {
    sessionUpdate: "user_message_chunk",
    content: {
      type: "resource_link",
      uri: "C:/workspace/proj/src/app.ts",
      name: "app.ts",
    },
  });

  // 3. fake-zcode-server.mjs enforces strict MCP server schema on session/create and session/resume
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "kiteon-zcode-p2-"));
  const wsA = path.join(tmpRoot, "ws-a");
  const wsB = path.join(tmpRoot, "ws-b");
  fs.mkdirSync(wsA, { recursive: true });
  fs.mkdirSync(wsB, { recursive: true });
  const dummyBuiltin = path.join(tmpRoot, "zcode-builtin.json");
  fs.writeFileSync(dummyBuiltin, "{}", "utf8");

  const sub = new LineJsonRpcSubprocess({
    command: process.execPath,
    args: [FAKE_ZCODE_PATH],
    cwd: wsA,
    env: { ZCODE_BUILTIN_PROVIDER_CONFIG_FILE: dummyBuiltin },
    includeJsonRpcVersion: false,
  });
  sub.setRequestHandler(async (method) => {
    if (method === "session/requestRuntimePreferences") return { nativeSearchEnhancementsEnabled: false };
    return {};
  });
  sub.start();
  try {
    await assert.rejects(
      sub.call("session/create", {
        workspace: { workspacePath: wsA, workspaceKey: wsA },
        mcpServers: [{ name: "bad-stdio", type: "stdio", command: "node", args: [], env: [] }],
      }),
      /Strict Zod violation/,
    );
    await assert.rejects(
      sub.call("session/create", {
        workspace: { workspacePath: wsA, workspaceKey: wsA },
        mcpServers: [{ name: "bad-http", type: "http", url: "http://127.0.0.1/mcp" }],
      }),
      /Strict Zod violation/,
    );
    const createdSnap = await sub.call<{ session: { sessionId: string } }>("session/create", {
      workspace: { workspacePath: wsA, workspaceKey: wsA },
      mcpServers: [{ name: "ok", command: "node", args: [], env: [], isolation: "session" }],
    });
    await assert.rejects(
      sub.call("session/resume", {
        sessionId: createdSnap.session.sessionId,
        mcpServers: [{ name: "bad-resume", type: "http", url: "http://127.0.0.1/mcp", headers: [], extra: 1 }],
      }),
      /Strict Zod violation/,
    );
  } finally {
    await sub.close();
  }

  // 4. session/load rejects mismatched cwd (-32602) both from cache and from persisted snapshot workspace
  const ctx: AcpServerContext = {
    sendSessionUpdate: () => true,
    requestPermission: async () => ({ outcome: "cancelled" }),
    logStderr: () => {},
  };
  const mismatchAdapter = new ZCodeAcpAdapter({
    zcodeCliPath: FAKE_ZCODE_PATH,
    builtinProviderConfigFile: dummyBuiltin,
  });
  try {
    await mismatchAdapter.initialize({}, ctx);
    const created = await mismatchAdapter.newSession({ cwd: wsA }, ctx);
    await assert.rejects(
      mismatchAdapter.loadSession({ sessionId: created.sessionId, cwd: wsB }, ctx),
      (err: unknown) => (err as { code?: number })?.code === -32602,
    );
    // Same workspace with different path formatting/casing succeeds
    await mismatchAdapter.loadSession({ sessionId: created.sessionId, cwd: wsA.replace(/\\/g, "/") }, ctx);
  } finally {
    await mismatchAdapter.shutdown();
  }

  // 5. Activity-refreshed turn watchdog & wedged cancel() grace timer recovery
  const watchdogMock = path.join(tmpRoot, "watchdog-mock-zcode.mjs");
  fs.writeFileSync(
    watchdogMock,
    `
let buf = "";
const sessions = new Map();
function send(obj) { process.stdout.write(JSON.stringify(obj) + "\\n"); }
function emit(sid, type, payload) {
  send({ method: "session/event", params: { deliveryKind: "desktop-continuous", seq: 1, sessionId: sid, type, payload } });
}
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  buf += chunk;
  let nl;
  while ((nl = buf.indexOf("\\n")) !== -1) {
    const line = buf.slice(0, nl).trim();
    buf = buf.slice(nl + 1);
    if (!line) continue;
    const msg = JSON.parse(line);
    if (!msg.method) continue;
    const { id, method, params = {} } = msg;
    if (method === "session/create") {
      const sid = "wd_sess_1";
      sessions.set(sid, { workspace: params.workspace });
      send({ id, result: { session: { sessionId: sid, mode: "build", workspace: params.workspace }, settings: { mode: { current: "build" } } } });
    } else if (method === "session/resume") {
      send({ id, result: { session: { sessionId: params.sessionId, mode: "build", workspace: { workspacePath: ${JSON.stringify(wsA)}, workspaceKey: ${JSON.stringify(wsA)} } }, settings: { mode: { current: "build" } } } });
    } else if (method === "session/subscribe") {
      send({ id, result: { sessionId: params.sessionId } });
    } else if (method === "session/stop") {
      // Intentionally ignore stop to simulate a wedged turn that never emits turn.completed
      send({ id, result: {} });
    } else if (method === "session/send") {
      send({ id, result: { accepted: true } });
      const text = params.content || "";
      if (text === "ALIVE") {
        // Emit 4 deltas spaced 45ms apart (180ms total > 110ms watchdog) before finishing
        let count = 0;
        const iv = setInterval(() => {
          count += 1;
          emit(params.sessionId, "model.streaming", { kind: "text_delta", delta: "." });
          if (count >= 4) {
            clearInterval(iv);
            emit(params.sessionId, "turn.completed", { resultType: "success" });
          }
        }, 45);
      } else if (text === "HANG_INACTIVE") {
        emit(params.sessionId, "model.streaming", { kind: "text_delta", delta: "start" });
        // Never emits turn.completed
      } else if (text === "WEDGE_CANCEL") {
        emit(params.sessionId, "model.streaming", { kind: "text_delta", delta: "stuck" });
        // Never completes even after session/stop
      } else {
        emit(params.sessionId, "model.streaming", { kind: "text_delta", delta: "ok" });
        emit(params.sessionId, "turn.completed", { resultType: "success" });
      }
    }
  }
});
process.stdin.on("end", () => process.exit(0));
`,
    "utf8",
  );

  const wdAdapter = new ZCodeAcpAdapter({
    zcodeCliPath: watchdogMock,
    builtinProviderConfigFile: dummyBuiltin,
    turnInactivityTimeoutMs: 110,
    cancelGraceTimeoutMs: 90,
  });
  try {
    await wdAdapter.initialize({}, ctx);
    const s = await wdAdapter.newSession({ cwd: wsA }, ctx);

    // Persisted workspacePath mismatch check on fresh session/load (not yet in local map)
    await assert.rejects(
      wdAdapter.loadSession({ sessionId: "persisted_other", cwd: wsB }, ctx),
      (err: unknown) => (err as { code?: number })?.code === -32602,
    );

    // Streaming activity refreshes the 110ms watchdog across 180ms
    const aliveRes = await wdAdapter.prompt({ sessionId: s.sessionId, prompt: [{ type: "text", text: "ALIVE" }] }, ctx);
    assert.equal(aliveRes.stopReason, "end_turn");

    // Silent hang trips inactivity watchdog and clears activeTurn
    await assert.rejects(
      wdAdapter.prompt({ sessionId: s.sessionId, prompt: [{ type: "text", text: "HANG_INACTIVE" }] }, ctx),
      /inactivity/,
    );

    // Wedged cancel resolves via cancelGraceTimeoutMs and clears activeTurn
    const wedgedP = wdAdapter.prompt({ sessionId: s.sessionId, prompt: [{ type: "text", text: "WEDGE_CANCEL" }] }, ctx);
    await new Promise((r) => setTimeout(r, 20));
    await wdAdapter.cancel({ sessionId: s.sessionId });
    const wedgedRes = await wedgedP;
    assert.equal(wedgedRes.stopReason, "cancelled");

    // Session remains usable for subsequent prompt after recovery
    const afterRes = await wdAdapter.prompt({ sessionId: s.sessionId, prompt: [{ type: "text", text: "RECOVERED" }] }, ctx);
    assert.equal(afterRes.stopReason, "end_turn");
  } finally {
    await wdAdapter.shutdown();
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
});
