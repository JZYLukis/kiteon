#!/usr/bin/env node
/**
 * Deterministic mock `zcode app-server` (ZCode Protocol v1) for black-box ACP
 * conformance testing of `@kiteon/adapter-zcode`.
 *
 * Enforces all Gate 0 verified constraints:
 * - Rejects any frame containing `"jsonrpc"` with -32600
 * - Requires `ZCODE_BUILTIN_PROVIDER_CONFIG_FILE` env var
 * - Requires exact `{ nativeSearchEnhancementsEnabled: boolean }` reply to
 *   `session/requestRuntimePreferences`
 * - Requires `deliveryKind` on `session/subscribe`
 */

const builtinCfg = process.env.ZCODE_BUILTIN_PROVIDER_CONFIG_FILE;
if (!builtinCfg) {
  process.stderr.write("Missing ZCODE_BUILTIN_PROVIDER_CONFIG_FILE\n");
  process.exit(2);
}

let buf = "";
let nextServerId = 1;
let eventSeq = 0;
const sessions = new Map();
const pendingReverse = new Map();

function isPlainObject(value) {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

const ALLOWED_PERMISSION_KEYS = new Set(["decision", "reason", "modifiedInput", "permissionUpdates"]);
const VALID_PERMISSION_DECISIONS = new Set(["allow", "deny", "escalate", "modify"]);

function assertStrictPermissionReply(reply) {
  if (!isPlainObject(reply)) {
    throw new Error("Strict Zod violation: interaction/requestPermission reply must be an object");
  }
  for (const key of Object.keys(reply)) {
    if (!ALLOWED_PERMISSION_KEYS.has(key)) {
      throw new Error(`Strict Zod violation: unrecognized key "${key}" in interaction/requestPermission reply`);
    }
  }
  if (typeof reply.decision !== "string" || !VALID_PERMISSION_DECISIONS.has(reply.decision)) {
    throw new Error(`Strict Zod violation: invalid decision "${String(reply.decision)}"`);
  }
  if (reply.reason !== undefined && typeof reply.reason !== "string") {
    throw new Error("Strict Zod violation: reason must be a string");
  }
  if (reply.permissionUpdates !== undefined && !Array.isArray(reply.permissionUpdates)) {
    throw new Error("Strict Zod violation: permissionUpdates must be an array");
  }
}

const ALLOWED_USER_INPUT_KEYS = new Set(["action", "content", "reason"]);
const VALID_USER_INPUT_ACTIONS = new Set(["accept", "decline", "cancel"]);

function assertStrictUserInputReply(reply) {
  if (!isPlainObject(reply)) {
    throw new Error("Strict Zod violation: interaction/requestUserInput reply must be an object");
  }
  for (const key of Object.keys(reply)) {
    if (!ALLOWED_USER_INPUT_KEYS.has(key)) {
      throw new Error(`Strict Zod violation: unrecognized key "${key}" in interaction/requestUserInput reply`);
    }
  }
  if (typeof reply.action !== "string" || !VALID_USER_INPUT_ACTIONS.has(reply.action)) {
    throw new Error(`Strict Zod violation: invalid action "${String(reply.action)}"`);
  }
  if (reply.content !== undefined && !isPlainObject(reply.content)) {
    throw new Error("Strict Zod violation: content must be an object");
  }
  if (reply.reason !== undefined && typeof reply.reason !== "string") {
    throw new Error("Strict Zod violation: reason must be a string");
  }
}

const ALLOWED_MCP_STDIO_KEYS = new Set(["name", "command", "cwd", "args", "env", "isolation"]);
const ALLOWED_MCP_HTTP_KEYS = new Set(["name", "type", "url", "headers", "isolation"]);
const ALLOWED_MCP_KV_KEYS = new Set(["name", "value"]);
const VALID_MCP_ISOLATION = new Set(["session", "workspace", "user"]);

function assertStrictKvArray(items, fieldName) {
  if (!Array.isArray(items)) {
    throw new Error(`Strict Zod violation: mcpServers ${fieldName} must be an array`);
  }
  for (const item of items) {
    if (!isPlainObject(item)) {
      throw new Error(`Strict Zod violation: mcpServers ${fieldName} entry must be an object`);
    }
    for (const key of Object.keys(item)) {
      if (!ALLOWED_MCP_KV_KEYS.has(key)) {
        throw new Error(`Strict Zod violation: unrecognized key "${key}" in mcpServers ${fieldName} entry`);
      }
    }
    if (typeof item.name !== "string" || item.name.length === 0) {
      throw new Error(`Strict Zod violation: mcpServers ${fieldName} entry requires non-empty string name`);
    }
    if (typeof item.value !== "string") {
      throw new Error(`Strict Zod violation: mcpServers ${fieldName} entry requires string value`);
    }
  }
}

function assertStrictMcpServers(mcpServers) {
  if (mcpServers === undefined) return;
  if (!Array.isArray(mcpServers)) {
    throw new Error("Strict Zod violation: mcpServers must be an array");
  }
  for (const entry of mcpServers) {
    if (!isPlainObject(entry)) {
      throw new Error("Strict Zod violation: mcpServers entry must be an object");
    }
    if (typeof entry.name !== "string" || entry.name.trim().length === 0) {
      throw new Error("Strict Zod violation: mcpServers entry requires non-empty string name");
    }
    if (entry.isolation !== undefined && (typeof entry.isolation !== "string" || !VALID_MCP_ISOLATION.has(entry.isolation))) {
      throw new Error(`Strict Zod violation: invalid mcpServers isolation "${String(entry.isolation)}"`);
    }
    if (entry.type === "http" || entry.type === "sse") {
      for (const key of Object.keys(entry)) {
        if (!ALLOWED_MCP_HTTP_KEYS.has(key)) {
          throw new Error(`Strict Zod violation: unrecognized key "${key}" in http/sse mcpServers entry`);
        }
      }
      if (typeof entry.url !== "string" || entry.url.trim().length === 0) {
        throw new Error("Strict Zod violation: http/sse mcpServers entry requires non-empty url");
      }
      assertStrictKvArray(entry.headers, "headers");
    } else {
      for (const key of Object.keys(entry)) {
        if (!ALLOWED_MCP_STDIO_KEYS.has(key)) {
          throw new Error(`Strict Zod violation: unrecognized key "${key}" in stdio mcpServers entry`);
        }
      }
      if (typeof entry.command !== "string" || entry.command.trim().length === 0) {
        throw new Error("Strict Zod violation: stdio mcpServers entry requires non-empty command");
      }
      if (entry.cwd !== undefined && (typeof entry.cwd !== "string" || entry.cwd.trim().length === 0)) {
        throw new Error("Strict Zod violation: stdio mcpServers entry cwd must be a non-empty string");
      }
      if (!Array.isArray(entry.args) || entry.args.some((arg) => typeof arg !== "string")) {
        throw new Error("Strict Zod violation: stdio mcpServers entry args must be an array of strings");
      }
      assertStrictKvArray(entry.env, "env");
    }
  }
}

function send(obj) {
  process.stdout.write(`${JSON.stringify(obj)}\n`, "utf8");
}

function callReverse(method, params) {
  const id = `zrev_${nextServerId++}`;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      pendingReverse.delete(id);
      reject(new Error(`Reverse request timeout: ${method}`));
    }, 5000);
    pendingReverse.set(id, { resolve, reject, timer, method });
    send({ id, method, params });
  });
}

function buildSnapshot(session) {
  return {
    messages: session.messages,
    projection: {
      activeToolCalls: [],
      contextUsed: session.contextUsed,
      contextWindow: 200000,
      mode: session.mode,
      pendingPermissions: [],
      status: session.running ? "running" : "idle",
      turnCount: session.turnCount,
    },
    protocol: { name: "ZCode Protocol", version: 1 },
    session: {
      sessionId: session.sessionId,
      mode: session.mode,
      model: session.model,
      status: session.running ? "running" : "idle",
      title: session.title,
      createdAt: session.createdAt,
      updatedAt: session.updatedAt,
      workspace: session.workspace,
    },
    settings: {
      mode: { current: session.mode },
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
          {
            ref: { providerId: "moonshot-kimi", modelId: "kimi-k3" },
            label: "kimi-k3",
            providerLabel: "Kimi",
            contextWindow: 1000000,
            reasoning: {
              levels: [
                { value: "low", label: "low" },
                { value: "max", label: "max" },
              ],
              defaultLevel: "max",
            },
          },
        ],
        current: session.model,
      },
      thoughtLevel: {
        available: [
          { value: "low", label: "low" },
          { value: "high", label: "high" },
        ],
        current: session.model.options?.reasoningLevel ?? "high",
        enabled: true,
      },
    },
    slashCommands: [
      { name: "plan", description: "Switch to plan mode", inputHint: "/plan" },
      { name: "compact", description: "Compact conversation", inputHint: "/compact" },
    ],
  };
}

function emitSessionEvent(session, type, payload) {
  if (!session.subscribed) return;
  eventSeq += 1;
  send({
    method: "session/event",
    params: {
      deliveryKind: "desktop-continuous",
      seq: eventSeq,
      sessionId: session.sessionId,
      timestamp: Date.now(),
      type,
      payload,
    },
  });
}

async function handleRequest(msg) {
  if ("jsonrpc" in msg) {
    send({ id: msg.id, error: { code: -32600, message: 'Unrecognized key: "jsonrpc"' } });
    return;
  }

  const { id, method, params = {} } = msg;

  try {
    if (method === "session/create") {
      if (!params.workspace?.workspacePath || !params.workspace?.workspaceKey) {
        send({ id, error: { code: -32602, message: "workspace.workspacePath and workspace.workspaceKey required" } });
        return;
      }
      assertStrictMcpServers(params.mcpServers);
      const sessionId = `sess_fake_${sessions.size + 1}`;
      // Mandatory Gate 0 reverse requests
      const prefs = await callReverse("session/requestRuntimePreferences", {
        sessionId,
        scope: "runtime-materialization",
      });
      const prefKeys = Object.keys(prefs || {});
      if (
        typeof prefs?.nativeSearchEnhancementsEnabled !== "boolean" ||
        prefKeys.some((k) => k !== "nativeSearchEnhancementsEnabled")
      ) {
        send({ id, error: { code: -32603, message: "Invalid runtime preferences shape" } });
        return;
      }
      await callReverse("interaction/requestOfficialMcpAuthHeaders", { requestId: "auth_1" });

      const session = {
        sessionId,
        workspace: params.workspace,
        mode: "build",
        model: { providerId: "bigmodel", modelId: "glm-5.4", options: { reasoningLevel: "high" } },
        title: "",
        createdAt: Date.now(),
        updatedAt: Date.now(),
        contextUsed: 0,
        turnCount: 0,
        running: false,
        subscribed: false,
        cancelTimer: null,
        messages: [],
        mcpServers: params.mcpServers ?? [],
      };
      sessions.set(sessionId, session);
      send({ id, result: buildSnapshot(session) });
      return;
    }

    if (method === "session/subscribe") {
      const session = sessions.get(params.sessionId);
      if (!session) {
        send({ id, error: { code: -32602, message: "Unknown sessionId" } });
        return;
      }
      if (params.deliveryKind !== "desktop-continuous" && params.deliveryKind !== "web-remote-replayable") {
        send({ id, error: { code: -32602, message: "Invalid deliveryKind" } });
        return;
      }
      session.subscribed = true;
      send({ id, result: { eventSeq, events: [], sessionId: session.sessionId } });
      return;
    }

    if (method === "session/list") {
      const list = Array.from(sessions.values()).map((s) => ({
        sessionId: s.sessionId,
        title: s.title,
        status: s.running ? "running" : "idle",
        mode: s.mode,
        createdAt: s.createdAt,
        updatedAt: s.updatedAt,
        workspace: s.workspace,
      }));
      send({ id, result: { sessions: list } });
      return;
    }

    if (method === "session/resume") {
      const session = sessions.get(params.sessionId);
      if (!session) {
        send({ id, error: { code: -32602, message: "Unknown sessionId" } });
        return;
      }
      assertStrictMcpServers(params.mcpServers);
      if (params.mcpServers !== undefined) {
        session.mcpServers = params.mcpServers;
      }
      send({ id, result: buildSnapshot(session) });
      return;
    }

    if (method === "session/setMode") {
      const session = sessions.get(params.sessionId);
      if (!session) {
        send({ id, error: { code: -32602, message: "Unknown sessionId" } });
        return;
      }
      if (params.mode === "__fail_mode__") {
        send({ id, error: { code: -32602, message: "Unsupported mode: __fail_mode__" } });
        return;
      }
      session.mode = params.mode;
      session.updatedAt = Date.now();
      send({ id, result: buildSnapshot(session) });
      return;
    }

    if (method === "session/close") {
      sessions.delete(params.sessionId);
      send({ id, result: {} });
      return;
    }

    if (method === "session/setModel") {
      const session = sessions.get(params.sessionId);
      if (!session || !params.model?.providerId || !params.model?.modelId) {
        send({ id, error: { code: -32602, message: "Invalid model ref" } });
        return;
      }
      session.model = {
        providerId: params.model.providerId,
        modelId: params.model.modelId,
        options: params.model.options ?? session.model.options,
      };
      session.updatedAt = Date.now();
      send({ id, result: buildSnapshot(session) });
      return;
    }

    if (method === "session/stop") {
      const session = sessions.get(params.sessionId);
      if (session?.running) {
        if (session.cancelTimer) {
          clearTimeout(session.cancelTimer);
          session.cancelTimer = null;
        }
        session.running = false;
        emitSessionEvent(session, "turn.completed", {
          resultType: "cancelled",
          tokenCount: session.contextUsed,
        });
      }
      send({ id, result: {} });
      return;
    }

    if (method === "session/send") {
      const session = sessions.get(params.sessionId);
      if (!session) {
        send({ id, error: { code: -32602, message: "Unknown sessionId" } });
        return;
      }
      if (session.running) {
        send({ id, error: { code: -32010, message: "A prompt is already running for this session" } });
        return;
      }
      if (typeof params.content !== "string") {
        send({ id, error: { code: -32602, message: "content string required" } });
        return;
      }

      session.running = true;
      session.turnCount += 1;
      session.updatedAt = Date.now();
      if (!session.title && params.content) {
        session.title = params.content.slice(0, 48);
      }

      // Emit telemetry noise that adapter must ignore
      send({ method: "v4/telemetry/event", params: { chunkLength: 10 } });

      // Acknowledge accepted
      send({ id, result: { accepted: true, sessionId: session.sessionId, stateRevision: session.turnCount } });

      // Fire replyLanguage reverse request as real zcode does
      await callReverse("session/readReplyLanguage", { sessionId: session.sessionId });

      const text = params.content;
      const attachments = Array.isArray(params.attachments) ? params.attachments : [];
      for (const att of attachments) {
        if (
          !isPlainObject(att) ||
          att.kind !== "image" ||
          typeof att.filename !== "string" ||
          att.filename.length === 0 ||
          typeof att.mimeType !== "string" ||
          att.mimeType.length === 0 ||
          typeof att.dataBase64 !== "string" ||
          att.dataBase64.length === 0
        ) {
          session.running = false;
          emitSessionEvent(session, "turn.failed", {
            error: { type: "invalid_attachment", message: "Invalid image attachment shape" },
          });
          return;
        }
      }

      emitSessionEvent(session, "session.titleUpdated", { title: session.title || "Untitled" });
      emitSessionEvent(session, "model.streaming", { kind: "reasoning_delta", delta: "Planning step..." });

      if (text.includes("[MCP]")) {
        const reply = `ZCode mcp: ${JSON.stringify(session.mcpServers)}`;
        emitSessionEvent(session, "model.streaming", { kind: "text_delta", delta: reply });
        session.messages.push(
          { role: "user", parts: [{ type: "text", text }] },
          { role: "assistant", parts: [{ type: "text", text: reply }] },
        );
        session.contextUsed += 32;
        session.running = false;
        emitSessionEvent(session, "turn.completed", {
          resultType: "success",
          usage: { totalTokens: session.contextUsed },
        });
        return;
      }

      if (text.includes("[SUBAGENT]")) {
        const parentToolCallId = "tc_agent_1";
        const childSessionId = "sess_sub_1";
        const agentId = "agent_sub_1";
        emitSessionEvent(session, "model.streaming", {
          kind: "tool_call",
          toolCallId: parentToolCallId,
          toolName: "Agent",
          input: { subagent_type: "Explore", description: "Scan files", prompt: "List files" },
        });
        emitSessionEvent(session, "session.updated", {
          agentId,
          agentType: "Explore",
          childSessionId,
          parentToolCallId,
          status: "running",
        });
        emitSessionEvent(session, "tool.updated", {
          kind: "scheduled",
          toolCallId: "tool_child_1",
          toolName: "Bash",
          input: { command: "ls -1" },
          parentToolCallId,
          childSessionId,
          agentId,
          agentType: "Explore",
          description: "Scan files",
          source: "subagent",
        });
        emitSessionEvent(session, "tool.updated", {
          kind: "result",
          toolCallId: "tool_child_1",
          toolName: "Bash",
          result: { success: true, content: "alpha.txt" },
          parentToolCallId,
          childSessionId,
          agentId,
          agentType: "Explore",
          description: "Scan files",
          source: "subagent",
        });
        emitSessionEvent(session, "session.updated", {
          agentId,
          agentType: "Explore",
          childSessionId,
          parentToolCallId,
          status: "completed",
          totalDurationMs: 1200,
          totalToolUseCount: 1,
        });
        emitSessionEvent(session, "turn.started", {
          input: [
            "<task-notification>",
            `<task-id>${agentId}</task-id>`,
            `<tool-use-id>${parentToolCallId}</tool-use-id>`,
            "<status>completed</status>",
            '<summary>Agent "Scan files" finished</summary>',
            "<result>Found alpha.txt</result>",
            "</task-notification>",
          ].join("\n"),
        });
        const reply = "Subagent finished.";
        emitSessionEvent(session, "model.streaming", { kind: "text_delta", delta: reply });
        session.messages.push(
          { role: "user", parts: [{ type: "text", text }] },
          { role: "assistant", parts: [{ type: "text", text: reply }] },
        );
        session.contextUsed += 64;
        session.running = false;
        emitSessionEvent(session, "turn.completed", {
          resultType: "success",
          usage: { totalTokens: session.contextUsed },
        });
        return;
      }

      if (text.includes("[SLOW]")) {
        emitSessionEvent(session, "model.streaming", { kind: "text_delta", delta: "Working..." });
        session.cancelTimer = setTimeout(() => {
          session.cancelTimer = null;
          if (!session.running) return;
          session.running = false;
          emitSessionEvent(session, "turn.completed", { resultType: "success", tokenCount: 100 });
        }, 4000);
        return;
      }

      if (text.includes("[PERMISSION_WITH_RESPONSE]")) {
        const permReply = await callReverse("interaction/requestPermission", {
          sessionId: session.sessionId,
          toolCallId: "ztool_perm_resp_1",
          toolName: "Bash",
          title: "Run npm test",
          input: { command: "npm test" },
          options: [
            {
              optionId: "allow_always",
              name: "Always Allow Bash",
              kind: "allow_always",
              response: {
                decision: "allow",
                permissionUpdates: [{ type: "addRules", behavior: "allow", rules: [{ toolName: "Bash", ruleContent: "npm test" }] }],
              },
            },
            {
              optionId: "deny",
              name: "Deny",
              kind: "reject_once",
              response: { decision: "deny", reason: "User declined" },
            },
          ],
        });
        assertStrictPermissionReply(permReply);
        const reply = `ZCode permResp=${JSON.stringify(permReply)}`;
        emitSessionEvent(session, "model.streaming", { kind: "text_delta", delta: reply });
        session.contextUsed += 40;
        session.running = false;
        emitSessionEvent(session, "turn.completed", {
          resultType: "success",
          usage: { totalTokens: session.contextUsed },
        });
        return;
      }

      if (text.includes("[QUESTION]")) {
        const uiReply = await callReverse("interaction/requestUserInput", {
          sessionId: session.sessionId,
          requestId: "ui_q1",
          toolCallId: "ztool_q_1",
          toolName: "AskUserQuestion",
          questions: [
            {
              id: "color",
              header: "Color",
              question: "Pick a color",
              multiSelect: false,
              options: [
                { label: "Red", value: "Red" },
                { label: "Blue", value: "Blue" },
              ],
            },
          ],
        });
        assertStrictUserInputReply(uiReply);
        const reply = `ZCode questionReply=${JSON.stringify(uiReply)}`;
        emitSessionEvent(session, "model.streaming", { kind: "text_delta", delta: reply });
        session.contextUsed += 40;
        session.running = false;
        emitSessionEvent(session, "turn.completed", {
          resultType: "success",
          usage: { totalTokens: session.contextUsed },
        });
        return;
      }

      if (text.includes("[PLAN_APPROVAL]")) {
        const planReply = await callReverse("interaction/requestUserInput", {
          sessionId: session.sessionId,
          requestId: "ui_plan_1",
          toolCallId: "ztool_plan_1",
          toolName: "ExitPlanMode",
          prompt: "Approve this rollout plan?",
          plan: "1. Build\n2. Test",
        });
        assertStrictUserInputReply(planReply);
        const reply = `ZCode planReply=${JSON.stringify(planReply)}`;
        emitSessionEvent(session, "model.streaming", { kind: "text_delta", delta: reply });
        session.contextUsed += 40;
        session.running = false;
        emitSessionEvent(session, "turn.completed", {
          resultType: "success",
          usage: { totalTokens: session.contextUsed },
        });
        return;
      }

      if (text.includes("[PERMISSION]")) {
        const permReply = await callReverse("interaction/requestPermission", {
          sessionId: session.sessionId,
          toolCallId: "ztool_perm_1",
          toolName: "Write",
          title: "Write hello.txt",
          input: { file_path: `${session.workspace.workspacePath}\\hello.txt`, content: "hello from zcode\n" },
        });
        assertStrictPermissionReply(permReply);
        const allowed = permReply.decision === "allow";
        emitSessionEvent(session, "model.streaming", {
          kind: "tool_call",
          toolCallId: "ztool_perm_1",
          toolName: "Write",
          input: { file_path: `${session.workspace.workspacePath}\\hello.txt`, content: "hello from zcode\n" },
        });
        emitSessionEvent(session, "tool.updated", { kind: "started", toolCallId: "ztool_perm_1", toolName: "Write" });
        emitSessionEvent(session, "tool.updated", {
          kind: "result",
          toolCallId: "ztool_perm_1",
          result: { success: allowed, content: allowed ? "File created" : "Permission denied" },
        });
        const reply = `ZCode perm=${String(permReply?.decision)}`;
        emitSessionEvent(session, "model.streaming", { kind: "text_delta", delta: reply });
        session.messages.push(
          { role: "user", parts: [{ type: "text", text }] },
          { role: "assistant", parts: [{ type: "reasoning", text: "Planning step..." }, { type: "text", text: reply }] },
        );
        session.contextUsed += 120;
        session.running = false;
        emitSessionEvent(session, "turn.completed", {
          resultType: "success",
          usage: { totalTokens: session.contextUsed },
        });
        return;
      }

      const attTag = attachments.length > 0 ? ` [images=${attachments.length}:${attachments.map((a) => a.mimeType).join(",")}]` : "";
      const reply = `ZCode echo: ${text}${attTag}`;
      emitSessionEvent(session, "model.streaming", { kind: "text_delta", delta: reply });
      session.messages.push(
        { role: "user", parts: [{ type: "text", text }] },
        { role: "assistant", parts: [{ type: "reasoning", text: "Planning step..." }, { type: "text", text: reply }] },
      );
      session.contextUsed += 64;
      session.running = false;
      emitSessionEvent(session, "turn.completed", {
        resultType: "success",
        usage: { totalTokens: session.contextUsed },
      });
      return;
    }

    send({ id, error: { code: -32601, message: `Unknown method: ${method}` } });
  } catch (err) {
    send({ id, error: { code: -32603, message: err instanceof Error ? err.message : String(err) } });
  }
}

process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  buf += chunk;
  let nl;
  while ((nl = buf.indexOf("\n")) !== -1) {
    const line = buf.slice(0, nl).trim();
    buf = buf.slice(nl + 1);
    if (!line) continue;
    const msg = JSON.parse(line);
    if (msg.id !== undefined && !msg.method) {
      if ("jsonrpc" in msg) {
        process.stderr.write("Unexpected jsonrpc key in reverse response\n");
      }
      const p = pendingReverse.get(msg.id);
      if (p) {
        pendingReverse.delete(msg.id);
        clearTimeout(p.timer);
        if (msg.error) p.reject(new Error(msg.error.message));
        else p.resolve(msg.result);
      }
    } else if (msg.id !== undefined && msg.method) {
      void handleRequest(msg);
    }
  }
});

process.stdin.on("end", () => {
  process.exit(0);
});
