import readline from "node:readline";

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let sessionCounter = 0;
let reqCounter = 1;
const pendingServerReqs = new Map();
const activePrompts = new Map(); // sessionId -> { cancelled, timer, resolveCancel }

function send(obj) {
  process.stdout.write(`${JSON.stringify(obj)}\n`);
}

function sendServerReq(method, params) {
  const id = reqCounter++;
  return new Promise((resolve) => {
    pendingServerReqs.set(id, resolve);
    send({ jsonrpc: "2.0", id, method, params });
  });
}

rl.on("line", (raw) => {
  const line = raw.trim();
  if (!line) return;
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    return;
  }

  // Response to server->client request
  if ("id" in msg && !("method" in msg)) {
    const resolver = pendingServerReqs.get(msg.id);
    if (resolver) {
      pendingServerReqs.delete(msg.id);
      resolver(msg);
    }
    return;
  }

  const { id, method, params = {} } = msg;

  if (method === "initialize") {
    send({
      jsonrpc: "2.0",
      id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: "Fake ACP Agent", version: "0.0.1" },
        agentCapabilities: { loadSession: true, promptCapabilities: { image: true } },
      },
    });
    return;
  }

  if (method === "session/new") {
    sessionCounter += 1;
    const sessionId = `fake-sess-${sessionCounter}`;
    // Emit an early notification right BEFORE session/new response to test early-notification buffering
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId,
        update: {
          sessionUpdate: "available_commands_update",
          availableCommands: [{ name: "plan", description: "Plan mode" }],
        },
      },
    });
    send({
      jsonrpc: "2.0",
      id,
      result: {
        sessionId,
        models: {
          currentModelId: "fake-model-pro",
          availableModels: [
            { modelId: "fake-model-pro", name: "Fake Pro" },
            { modelId: "fake-model-fast", name: "Fake Fast" },
          ],
        },
        modes: {
          currentModeId: "default",
          availableModes: [
            { id: "default", name: "Default" },
            { id: "plan", name: "Plan" },
          ],
        },
        configOptions: [
          {
            id: "model",
            name: "Model",
            category: "model",
            type: "select",
            currentValue: "fake-model-pro",
            options: [
              { value: "fake-model-pro", name: "Fake Pro" },
              { value: "fake-model-fast", name: "Fake Fast" },
            ],
          },
          {
            id: "mode",
            name: "Mode",
            category: "mode",
            type: "select",
            currentValue: "default",
            options: [
              { value: "default", name: "Default" },
              { value: "plan", name: "Plan" },
            ],
          },
        ],
      },
    });
    return;
  }

  if (method === "session/load") {
    send({ jsonrpc: "2.0", id, result: {} });
    return;
  }

  if (method === "session/set_mode") {
    send({ jsonrpc: "2.0", id, result: {} });
    return;
  }

  if (method === "session/set_config_option") {
    const { configId, value } = params;
    send({
      jsonrpc: "2.0",
      id,
      result: {
        configOptions: [
          {
            id: "model",
            name: "Model",
            category: "model",
            type: "select",
            currentValue: configId === "model" ? value : "fake-model-pro",
            options: [
              { value: "fake-model-pro", name: "Fake Pro" },
              { value: "fake-model-fast", name: "Fake Fast" },
            ],
          },
        ],
      },
    });
    return;
  }

  if (method === "session/cancel") {
    const active = activePrompts.get(params.sessionId);
    if (active) {
      active.cancelled = true;
      if (active.resolveCancel) active.resolveCancel();
    }
    return;
  }

  if (method === "session/prompt") {
    const { sessionId, prompt = [] } = params;
    const textBlocks = prompt.filter((b) => b && b.type === "text" && typeof b.text === "string");
    const imageBlocks = prompt.filter((b) => b && b.type === "image" && typeof b.data === "string");
    const text = textBlocks.map((b) => b.text).join("\n");
    const state = { cancelled: false, resolveCancel: null };
    activePrompts.set(sessionId, state);

    (async () => {
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId,
          update: {
            sessionUpdate: "session_info_update",
            title: `Title: ${(text || "image prompt").slice(0, 24)}`,
          },
        },
      });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId,
          update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "Thinking..." } },
        },
      });

      if (text.includes("[PERMISSION]")) {
        // Emit Gate 0 Windows path quirk intentionally to verify daemon normalization
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: {
              sessionUpdate: "tool_call",
              toolCallId: "tc_1",
              name: "write_file",
              kind: "edit",
              status: "pending",
              title: "File /C:/workspace/demo.txt",
              locations: [{ path: "/C:/workspace/demo.txt" }],
              content: [{ type: "diff", path: "/c%3A/workspace/demo.txt", newText: "hello" }],
            },
          },
        });

        const permResp = await sendServerReq("session/request_permission", {
          sessionId,
          toolCall: {
            toolCallId: "tc_1",
            name: "write_file",
            kind: "edit",
            title: "File demo.txt",
            locations: [{ path: "/C:/workspace/demo.txt" }],
            content: [{ type: "diff", path: "C:\\workspace\\demo.txt", newText: "hello" }],
          },
          options: [
            { optionId: "allow", name: "Allow", kind: "allow_once" },
            { optionId: "deny", name: "Deny", kind: "reject_once" },
          ],
        });

        const outcome = permResp?.result?.outcome?.outcome;
        const optId = permResp?.result?.outcome?.optionId;
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: {
              sessionUpdate: "tool_call_update",
              toolCallId: "tc_1",
              status: optId === "allow" ? "completed" : "failed",
            },
          },
        });
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: `Permission outcome=${outcome}:${optId ?? "none"}` },
            },
          },
        });
      } else if (text.includes("[QUESTION]")) {
        const qResp = await sendServerReq("session/request_permission", {
          sessionId,
          toolCall: {
            toolCallId: "tc_q1",
            name: "AskUserQuestion",
            kind: "question",
            title: "Pick a color",
            content: [{ type: "content", content: { type: "text", text: "Choose one accent." } }],
            rawInput: {
              questions: [
                {
                  header: "Color",
                  question: "Pick a color",
                  multiSelect: false,
                  options: [
                    { label: "Red", description: "Warm accent" },
                    { label: "Blue", description: "Cool accent" },
                  ],
                },
              ],
            },
          },
          options: [
            { optionId: "q:0:0", name: "Red", kind: "allow_once" },
            { optionId: "q:0:1", name: "Blue", kind: "allow_once" },
            { optionId: "decline", name: "Decline", kind: "reject_once" },
          ],
        });
        const outObj = qResp?.result?.outcome ?? {};
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: {
                type: "text",
                text: `Question outcome=${outObj.outcome ?? "unknown"} answers=${JSON.stringify(outObj.answers ?? {})}`,
              },
            },
          },
        });
      } else if (text.includes("[META_SUBAGENT]")) {
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: {
              sessionUpdate: "tool_call",
              toolCallId: "tc_meta_sub_1",
              title: "Explore: Scan workspace",
              kind: "other",
              status: "pending",
              rawInput: {
                subagent_type: "Explore",
                description: "Scan workspace",
                prompt: "Inspect routes and report findings",
              },
              _meta: {
                kiteon: {
                  toolName: "Agent",
                  subagent: {
                    agentType: "Explore",
                    title: "Explore: Scan workspace",
                    description: "Scan workspace",
                    prompt: "Inspect routes and report findings",
                    status: "pending",
                  },
                },
              },
            },
          },
        });
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: {
              sessionUpdate: "tool_call_update",
              toolCallId: "tc_meta_sub_1",
              status: "in_progress",
              content: [{ type: "content", content: { type: "text", text: "[Explore: Scan workspace] Bash: ls -1" } }],
              _meta: {
                kiteon: {
                  toolName: "Agent",
                  subagent: {
                    id: "sub_meta_1",
                    agentType: "Explore",
                    description: "Scan workspace",
                    status: "in_progress",
                    currentActivity: "Bash: ls -1",
                    stepCount: 1,
                    steps: [
                      { id: "st_1", kind: "tool", title: "Bash: ls -1", toolKind: "execute", status: "in_progress" },
                    ],
                  },
                },
              },
            },
          },
        });
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: {
              sessionUpdate: "tool_call_update",
              toolCallId: "tc_meta_sub_1",
              status: "completed",
              content: [
                {
                  type: "content",
                  content: { type: "text", text: "[Explore: Scan workspace] completed\nSubagent final result:\nClean." },
                },
              ],
              _meta: {
                kiteon: {
                  toolName: "Agent",
                  subagent: {
                    id: "sub_meta_1",
                    agentType: "Explore",
                    description: "Scan workspace",
                    status: "completed",
                    stepCount: 1,
                    steps: [
                      {
                        id: "st_1",
                        kind: "tool",
                        title: "Bash: ls -1",
                        toolKind: "execute",
                        status: "completed",
                        text: "ok",
                      },
                    ],
                    result: "Clean.",
                  },
                },
              },
            },
          },
        });
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Done." } },
          },
        });
      } else if (text.includes("[SLOW]")) {
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Part 1..." } },
          },
        });
        await new Promise((resolve) => {
          const t = setTimeout(resolve, 10_000);
          state.resolveCancel = () => {
            clearTimeout(t);
            resolve();
          };
        });
        activePrompts.delete(sessionId);
        send({
          jsonrpc: "2.0",
          id,
          result: { stopReason: state.cancelled ? "cancelled" : "end_turn" },
        });
        return;
      } else {
        const suffix =
          imageBlocks.length > 0
            ? ` [images=${imageBlocks.length}:${imageBlocks.map((b) => b.mimeType).join(",")}]`
            : "";
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `Echo: ${text}${suffix}` } },
          },
        });
      }

      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId,
          update: { sessionUpdate: "usage_update", used: 123, size: 100000 },
        },
      });
      activePrompts.delete(sessionId);
      send({ jsonrpc: "2.0", id, result: { stopReason: "end_turn" } });
    })();
  }
});

rl.on("close", () => {
  process.exit(0);
});
