import assert from "node:assert/strict";
import { LineJsonRpcSubprocess } from "./subprocess-rpc.js";
import {
  ACP_PROTOCOL_VERSION,
  AcpInitializeResult,
  AcpListSessionsResult,
  AcpNewSessionResult,
  AcpPermissionOutcome,
  AcpPromptResult,
  JSONRPC_INVALID_PARAMS,
  JSONRPC_METHOD_NOT_FOUND,
  JsonRpcNotificationMessage,
} from "./types.js";

export interface AcpConformanceOptions {
  command: string;
  args: string[];
  cwd: string;
  env?: Record<string, string | undefined>;
  promptText?: string;
  permissionPromptText?: string;
  cancelPromptText?: string;
  testModeId?: string;
  testConfigOption?: { configId: string; value: string };
  testLoadSession?: boolean;
  onPermissionRequest?: (params: Record<string, unknown>) => AcpPermissionOutcome | Promise<AcpPermissionOutcome>;
}

export interface AcpConformanceReport {
  initialize: AcpInitializeResult;
  sessionId: string;
  updates: JsonRpcNotificationMessage[];
  permissionRequests: Record<string, unknown>[];
  promptStopReason: string;
  exitCode: number | null;
}

/**
 * Black-box stdio ACP conformance runner usable by any adapter built with
 * `@kiteon/adapter-sdk` to verify standalone compatibility with any ACP client.
 */
export async function runAcpConformanceSuite(options: AcpConformanceOptions): Promise<AcpConformanceReport> {
  const proc = new LineJsonRpcSubprocess({
    command: options.command,
    args: options.args,
    cwd: options.cwd,
    env: options.env,
    includeJsonRpcVersion: true,
    defaultTimeoutMs: 30_000,
  });

  const updates: JsonRpcNotificationMessage[] = [];
  const permissionRequests: Record<string, unknown>[] = [];
  let exitCode: number | null = null;
  const exitPromise = new Promise<number | null>((resolve) => {
    proc.once("exit", (info: { code: number | null }) => {
      exitCode = info.code;
      resolve(info.code);
    });
  });

  proc.on("notification", (msg: JsonRpcNotificationMessage) => {
    updates.push(msg);
  });

  proc.setRequestHandler(async (method, params) => {
    if (method === "session/request_permission") {
      permissionRequests.push(params ?? {});
      if (options.onPermissionRequest) {
        const outcome = await options.onPermissionRequest(params ?? {});
        return { outcome };
      }
      const opts = Array.isArray(params?.options)
        ? (params.options as Array<{ optionId?: string; kind?: string }>)
        : [];
      const chosen =
        opts.find((o) => o.kind === "allow_once") ??
        opts.find((o) => o.kind === "allow_always") ??
        opts[0];
      const chosenId = chosen?.optionId;
      return {
        outcome: chosenId ? { outcome: "selected", optionId: chosenId } : { outcome: "cancelled" },
      };
    }
    throw new Error(`Unexpected reverse request: ${method}`);
  });

  proc.start();

  try {
    // 1. initialize
    const init = await proc.call<AcpInitializeResult>("initialize", {
      protocolVersion: ACP_PROTOCOL_VERSION,
      clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
      clientInfo: { name: "kiteon-conformance", version: "1.0.0" },
    });
    assert.equal(init.protocolVersion, ACP_PROTOCOL_VERSION);
    assert.equal(typeof init.agentInfo?.name, "string");
    assert.ok(init.agentInfo.name.length > 0);
    assert.equal(typeof init.agentCapabilities, "object");

    // 2. session/new
    const created = await proc.call<AcpNewSessionResult>("session/new", {
      cwd: options.cwd,
      mcpServers: [],
    });
    assert.equal(typeof created.sessionId, "string");
    assert.ok(created.sessionId.length > 0);

    // 3. session/list (optional but verified when supported)
    try {
      const listed = await proc.call<AcpListSessionsResult>("session/list", { cwd: options.cwd });
      assert.ok(Array.isArray(listed.sessions));
    } catch (err) {
      const code = (err as { code?: number }).code;
      if (code !== -32601) throw err;
    }

    // 4. session/set_mode & session/set_config_option (explicit or auto-probed when advertised)
    const probeModeId =
      options.testModeId ??
      (created.modes && created.modes.availableModes.length > 0
        ? (created.modes.availableModes.find((m) => m.id !== created.modes?.currentModeId)?.id ??
          created.modes.availableModes[0]?.id)
        : undefined);
    if (probeModeId) {
      try {
        await proc.call("session/set_mode", { sessionId: created.sessionId, modeId: probeModeId });
      } catch (err) {
        const code = (err as { code?: number }).code;
        if (options.testModeId !== undefined || code !== JSONRPC_METHOD_NOT_FOUND) throw err;
      }
    }

    const advertisedConfigOpt = Array.isArray(created.configOptions)
      ? created.configOptions.find((opt) => Array.isArray(opt.options) && opt.options.length > 0)
      : undefined;
    const probeConfig =
      options.testConfigOption ??
      (advertisedConfigOpt
        ? {
            configId: advertisedConfigOpt.id,
            value:
              advertisedConfigOpt.options.find((o) => o.value !== advertisedConfigOpt.currentValue)?.value ??
              advertisedConfigOpt.options[0]!.value,
          }
        : undefined);
    if (probeConfig) {
      try {
        const cfgRes = await proc.call<{ configOptions?: unknown[] }>("session/set_config_option", {
          sessionId: created.sessionId,
          configId: probeConfig.configId,
          value: probeConfig.value,
        });
        if (cfgRes && cfgRes.configOptions !== undefined) {
          assert.ok(Array.isArray(cfgRes.configOptions));
        }
      } catch (err) {
        const code = (err as { code?: number }).code;
        if (options.testConfigOption !== undefined || code !== JSONRPC_METHOD_NOT_FOUND) throw err;
      }
    }

    // 5. session/prompt
    const beforePromptUpdates = updates.length;
    const promptRes = await proc.call<AcpPromptResult>(
      "session/prompt",
      {
        sessionId: created.sessionId,
        prompt: [{ type: "text", text: options.promptText ?? "Hello" }],
      },
      60_000,
    );
    assert.ok(
      ["end_turn", "max_tokens", "max_turn_requests", "refusal", "cancelled"].includes(promptRes.stopReason),
      `Unexpected stopReason: ${String(promptRes.stopReason)}`,
    );
    const promptUpdates = updates.slice(beforePromptUpdates);
    assert.ok(
      promptUpdates.some((u) => u.method === "session/update"),
      "Expected at least one session/update notification during session/prompt",
    );

    // 6. Optional permission round-trip
    if (options.permissionPromptText) {
      const beforePerms = permissionRequests.length;
      const permRes = await proc.call<AcpPromptResult>(
        "session/prompt",
        {
          sessionId: created.sessionId,
          prompt: [{ type: "text", text: options.permissionPromptText }],
        },
        60_000,
      );
      assert.equal(permRes.stopReason, "end_turn");
      assert.ok(permissionRequests.length > beforePerms, "Expected session/request_permission reverse RPC");
    }

    // 7. Optional cancel round-trip
    if (options.cancelPromptText) {
      const beforeCancelUpdates = updates.length;
      let cancelSettled = false;
      const cancelP = proc.call<AcpPromptResult>(
        "session/prompt",
        {
          sessionId: created.sessionId,
          prompt: [{ type: "text", text: options.cancelPromptText }],
        },
        30_000,
      );
      void cancelP.then(
        () => {
          cancelSettled = true;
        },
        () => {
          cancelSettled = true;
        },
      );
      await new Promise<void>((resolve) => {
        if (cancelSettled || updates.slice(beforeCancelUpdates).some((u) => u.method === "session/update")) {
          resolve();
          return;
        }
        let settled = false;
        const done = () => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          proc.off("notification", onNotif);
          resolve();
        };
        const onNotif = (msg: JsonRpcNotificationMessage) => {
          if (msg.method === "session/update") done();
        };
        const timer = setTimeout(done, 2_000);
        proc.on("notification", onNotif);
        void cancelP.then(done, done);
      });
      proc.notify("session/cancel", { sessionId: created.sessionId });
      const cancelled = await cancelP;
      assert.equal(cancelled.stopReason, "cancelled");
    }

    // 8. Optional session/load (auto-probed when advertised unless testLoadSession === false)
    if (options.testLoadSession !== false && init.agentCapabilities.loadSession) {
      await proc.call("session/load", {
        sessionId: created.sessionId,
        cwd: options.cwd,
        mcpServers: [],
      });
    }

    // 9. Negative conformance assertions
    await assert.rejects(
      proc.call("kiteon/conformance_unknown_method", {}),
      (err: unknown) => (err as { code?: number })?.code === JSONRPC_METHOD_NOT_FOUND,
      "Expected -32601 Method not found for unknown JSON-RPC method",
    );
    await assert.rejects(
      proc.call("session/new", { cwd: "   ", mcpServers: [] }),
      (err: unknown) => (err as { code?: number })?.code === JSONRPC_INVALID_PARAMS,
      "Expected -32602 Invalid params for empty cwd in session/new",
    );
    await assert.rejects(
      proc.call("session/prompt", {
        sessionId: "__conformance_unknown_session__",
        prompt: [{ type: "text", text: "Hello" }],
      }),
      (err: unknown) => typeof (err as { code?: number })?.code === "number",
      "Expected JSON-RPC error for unknown sessionId in session/prompt",
    );

    // 10. Clean EOF shutdown
    await proc.close();
    await exitPromise;
    assert.equal(exitCode, 0, `Expected clean exit code 0 on stdin EOF, got ${String(exitCode)}`);

    return {
      initialize: init,
      sessionId: created.sessionId,
      updates,
      permissionRequests,
      promptStopReason: promptRes.stopReason,
      exitCode,
    };
  } finally {
    await proc.close();
  }
}
