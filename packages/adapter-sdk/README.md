# `@kiteon/adapter-sdk`

Reusable TypeScript SDK for building **standalone, zero-lock-in ACP (Agent Client Protocol) stdio servers** that plug seamlessly into Kiteon Daemon or any other ACP-compatible client (Zed, JetBrains, Paseo, Harnss, etc.).

## Exports

- **`StdioAcpServer`**: JSON-RPC 2.0 NDJSON server over `stdin`/`stdout` with 16 MiB frame caps, strict request `id` and `protocolVersion` validation, clean `SIGINT`/`SIGTERM`/EOF draining, `session/update` notifications, and `session/request_permission` reverse RPC.
- **`LineJsonRpcSubprocess`**: Cross-platform child-process JSON-RPC supervisor (supports standard JSON-RPC 2.0 and non-`jsonrpc` dialects, Windows `EPIPE`/`ENOENT` absorption, reverse requests, and process-tree teardown).
- **`paths.ts` helpers**: `normalizeAgentPath`, `toHostOsPath`, `isPathInsideWorkspace`, `resolveWorkspacePath`, `readWorkspaceFileSafely` (symlink-safe containment), and `extractToolMetadata` (including realpath containment on diff reads).
- **`types.ts` ACP v1 contracts**: `AcpAdapterHandler`, `AcpSessionUpdate` (including `AcpPlanSessionUpdate` for `plan` updates), `AcpToolContentItem` (`diff`, `content`, and `AcpTerminalContent` for `terminal` items), `AcpPromptResult`, `AcpPermissionOutcome`, and `AcpRpcError`.
- **`runAcpConformanceSuite`**: Black-box stdio ACP conformance test harness verifying lifecycle, prompt-scoped `session/update` emissions, `allow_once`/`allow_always`-preferring default permission handling, event-driven `session/cancel`, auto-probed `session/set_mode`/`session/set_config_option`/`session/load` when advertised, negative JSON-RPC error cases (`-32601`, `-32602`, unknown `sessionId`), and clean EOF shutdown.

## Documentation

- Full step-by-step tutorial: [Adapter Authoring Guide](../../docs/adapter-authoring-guide.md)
- Reference implementation: [`@kiteon/adapter-zcode`](../adapters/zcode-acp/README.md)
- Architectural rationale: [ADR 0001](../../docs/adr/0001-architecture-and-modular-boundaries.md)
