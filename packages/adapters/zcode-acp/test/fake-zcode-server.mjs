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
      send({ id, result: buildSnapshot(session) });
      return;
    }

    if (method === "session/setMode") {
      const session = sessions.get(params.sessionId);
      if (!session) {
        send({ id, error: { code: -32602, message: "Unknown sessionId" } });
        return;
      }
      session.mode = params.mode;
      session.updatedAt = Date.now();
      send({ id, result: buildSnapshot(session) });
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

      emitSessionEvent(session, "session.titleUpdated", { title: session.title || "Untitled" });
      emitSessionEvent(session, "model.streaming", { kind: "reasoning_delta", delta: "Planning step..." });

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

      if (text.includes("[PERMISSION]")) {
        const permReply = await callReverse("interaction/requestPermission", {
          sessionId: session.sessionId,
          toolCallId: "ztool_perm_1",
          toolName: "Write",
          title: "Write hello.txt",
          input: { file_path: `${session.workspace.workspacePath}\\hello.txt`, content: "hello from zcode\n" },
        });
        const allowed = permReply?.decision === "allow" || permReply?.decision === "allow_always";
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
