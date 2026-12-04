# Building Standalone ACP Adapters with `@kiteon/adapter-sdk`

Kiteon follows a **modular "building blocks"** architecture ([ADR 0001](adr/0001-architecture-and-modular-boundaries.md)): when an AI coding agent CLI does not yet speak the open **ACP (Agent Client Protocol)** natively, you build a **standalone stdio ACP server** using `@kiteon/adapter-sdk`.

Because your adapter speaks standard JSON-RPC 2.0 ACP over `stdin`/`stdout`, it plugs cleanly into **Kiteon Daemon** *and* into **any external ACP-compatible editor or client** (such as Zed, JetBrains, Paseo, or Harnss) with zero vendor lock-in.

> Reference implementation: [`packages/adapters/zcode-acp`](../packages/adapters/zcode-acp/README.md)

---

## 1. What `@kiteon/adapter-sdk` Provides

| Export | Module | Purpose |
| :--- | :--- | :--- |
| `StdioAcpServer` | `stdio-server.ts` | Standard ACP JSON-RPC 2.0 NDJSON server over `stdin`/`stdout` (16 MiB line cap, strict `id` and `protocolVersion` validation, `SIGINT`/`SIGTERM` drain, `session/update` emitter, reverse `session/request_permission` RPC). |
| `LineJsonRpcSubprocess` | `subprocess-rpc.ts` | Supervises a child CLI process over stdio (supports both `"jsonrpc": "2.0"` and non-`jsonrpc` dialects via `includeJsonRpcVersion: false`, Windows `EPIPE`/`ENOENT` safety, reverse-request handler, clean process-tree shutdown). |
| `resolveWorkspacePath`, `readWorkspaceFileSafely`, `extractToolMetadata` | `paths.ts` | Normalizes Windows/POSIX paths (`C:\...`, `/C:/...`, `file:///...`) and enforces **symlink-safe workspace containment** (including realpath containment in `extractToolMetadata`) before reading files for diffs. |
| `runAcpConformanceSuite` | `conformance.ts` | Black-box stdio ACP conformance test runner verifying `initialize`, `session/new`, `session/list`, auto-probed `session/set_mode`/`session/set_config_option`/`session/load` when advertised, prompt-scoped `session/update` emissions, `allow_once`/`allow_always`-preferring permission round-trip, event-driven `session/cancel`, negative error assertions (`-32601` unknown method, `-32602` empty `cwd`, unknown `sessionId`), and clean EOF shutdown. |
| ACP v1 TypeScript types | `types.ts` | Complete typed contracts for `AcpAdapterHandler`, `AcpSessionUpdate` (including `AcpPlanSessionUpdate` for `plan` entries), `AcpToolContentItem` (`AcpDiffContent`, `AcpToolCallContent`, `AcpTerminalContent`), `AcpPromptResult`, `AcpPermissionOutcome`, and `AcpRpcError`. |

---

## 2. Step-by-Step Guide

### Step 1 — Scaffold the Adapter Package

Create a new workspace package under `packages/adapters/<your-engine>-acp/` (or an independent npm package):

```json
{
  "name": "@kiteon/adapter-myengine",
  "version": "0.1.0",
  "license": "Apache-2.0",
  "type": "module",
  "main": "./dist/src/index.js",
  "bin": {
    "myengine-acp": "./dist/src/cli.js"
  },
  "dependencies": {
    "@kiteon/adapter-sdk": "0.1.0"
  }
}
```

### Step 2 — Implement `AcpAdapterHandler`

Implement the `AcpAdapterHandler` interface and emit incremental updates via `ctx.sendSessionUpdate(sessionId, update)`. **Never write logs to `stdout`** — `stdout` is strictly reserved for NDJSON ACP protocol frames; always use `ctx.logStderr(...)` or `process.stderr`.

```ts
import crypto from "node:crypto";
import {
  ACP_PROTOCOL_VERSION,
  AcpAdapterHandler,
  AcpServerContext,
  StdioAcpServer,
  extractToolMetadata,
  readWorkspaceFileSafely,
} from "@kiteon/adapter-sdk";

export class MyEngineAcpHandler implements AcpAdapterHandler {
  private readonly workspaces = new Map<string, string>();

  async initialize() {
    return {
      protocolVersion: ACP_PROTOCOL_VERSION,
      agentInfo: { name: "myengine-acp", version: "0.1.0", title: "MyEngine (ACP)" },
      agentCapabilities: {
        loadSession: false,
        promptCapabilities: { image: false, audio: false, embeddedContext: false },
      },
    };
  }

  async newSession(params: { cwd: string }) {
    const sessionId = `demo_${crypto.randomUUID()}`;
    this.workspaces.set(sessionId, params.cwd);
    return {
      sessionId,
      modes: {
        currentModeId: "ask",
        availableModes: [
          { id: "ask", name: "Ask before edits" },
          { id: "auto", name: "Auto-approve edits" },
        ],
      },
    };
  }

  async prompt(params: { sessionId: string; prompt: Array<{ type: string; text?: string }> }, ctx: AcpServerContext) {
    const cwd = this.workspaces.get(params.sessionId) ?? process.cwd();
    const userText = params.prompt.map((b) => (b.type === "text" ? b.text ?? "" : "")).join("\n");

    // 1. Stream reasoning or assistant text chunks
    ctx.sendSessionUpdate(params.sessionId, {
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text: `Received: ${userText}` },
    });

    // 2. When forwarding file tool calls, always use symlink-safe workspace containment
    const meta = extractToolMetadata(
      "Edit",
      { file_path: "src/app.ts", old_string: "a", new_string: "b" },
      cwd,
      (normalizedPath) => readWorkspaceFileSafely(normalizedPath, cwd).content,
    );
    ctx.sendSessionUpdate(params.sessionId, {
      sessionUpdate: "tool_call",
      toolCallId: "tc_1",
      title: "Edit src/app.ts",
      kind: "edit",
      status: "completed",
      locations: meta.locations,
      content: meta.diffs,
    });

    return { stopReason: "end_turn" as const };
  }

  async cancel(_params: { sessionId: string }) {
    // Abort active upstream request / turn cleanly
  }

  async shutdown() {
    // Terminate any child subprocesses cleanly
  }
}
```

### Step 3 — Wire the CLI Entrypoint (`src/cli.ts`)

```ts
#!/usr/bin/env node
import { StdioAcpServer } from "@kiteon/adapter-sdk";
import { MyEngineAcpHandler } from "./handler.js";

const debug = process.argv.includes("--debug");
const server = new StdioAcpServer(new MyEngineAcpHandler(), {
  debug,
  manageProcessSignals: true,
});
server.start();
```

### Step 4 — Bridging a Child CLI Process (`LineJsonRpcSubprocess`)

If your upstream agent runs as a local child process speaking line-delimited JSON-RPC:

- Use `LineJsonRpcSubprocess` with `shell: false` (default) to avoid command injection and Windows quoting pitfalls.
- Set `includeJsonRpcVersion: false` only when the upstream wire schema strictly forbids `"jsonrpc": "2.0"`.
- Register `proc.setRequestHandler(...)` to answer upstream reverse requests and bridge approval prompts directly into `ctx.requestPermission(...)`.
- Always call `await proc.close()` inside `handler.shutdown()` so orphaned child processes are never left behind on exit.

### Step 5 — Verify with `runAcpConformanceSuite`

Every adapter must ship a deterministic mock-upstream test invoking `runAcpConformanceSuite` from `@kiteon/adapter-sdk`. The suite automatically probes `session/set_mode`, `session/set_config_option`, and `session/load` when advertised by the adapter, checks prompt-scoped `session/update` emissions, prefers `allow_once`/`allow_always` in the default permission handler, waits for the first `session/update` before `session/cancel`, and asserts negative JSON-RPC error responses (`-32601` unknown method, `-32602` empty `cwd`, and unknown `sessionId`):

```ts
import test from "node:test";
import assert from "node:assert/strict";
import path from "node:path";
import { runAcpConformanceSuite } from "@kiteon/adapter-sdk";

test("myengine-acp passes standalone ACP conformance suite", async () => {
  const report = await runAcpConformanceSuite({
    command: process.execPath,
    args: [path.resolve("dist/src/cli.js")],
    cwd: process.cwd(),
    promptText: "Say hello",
    testModeId: "auto",
  });
  assert.equal(report.promptStopReason, "end_turn");
  assert.equal(report.exitCode, 0);
});
```

---

## 3. Compliance & Safety Checklist for Adapters

1. **Public official entrypoints only**: Wrap only official public CLI commands or open protocols — never reverse-engineer private endpoints or inject into host processes.
2. **Symlink-safe workspace containment**: Use `resolveWorkspacePath` / `readWorkspaceFileSafely` before reading any local file path supplied by a model or tool call.
3. **Clean `stdout` framing**: Never call `console.log` inside an adapter process; route all diagnostics to `stderr`.
4. **Permissive license**: Keep dependencies strictly MIT / Apache-2.0 / BSD / ISC (zero GPL/AGPL).
5. **Cross-platform paths**: Test Windows drive-letter normalization (`C:\...`, `/C:/...`, URL-encoded `%3A`) alongside POSIX paths.
