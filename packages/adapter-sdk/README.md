# `@kiteon/adapter-sdk`

Reusable TypeScript SDK for building **standalone, zero-lock-in ACP (Agent Client Protocol) stdio servers** that plug seamlessly into Kiteon Daemon or any other ACP-compatible client (Zed, JetBrains, Paseo, Harnss, etc.).

## Exports

- **`StdioAcpServer`**: JSON-RPC 2.0 NDJSON server over `stdin`/`stdout` with 16 MiB frame caps, clean `SIGINT`/`SIGTERM`/EOF draining, `session/update` notifications, and `session/request_permission` reverse RPC.
- **`LineJsonRpcSubprocess`**: Cross-platform child-process JSON-RPC supervisor (supports standard JSON-RPC 2.0 and non-`jsonrpc` dialects, Windows `EPIPE`/`ENOENT` absorption, reverse requests, and process-tree teardown).
- **`paths.ts` helpers**: `normalizeAgentPath`, `toHostOsPath`, `isPathInsideWorkspace`, `resolveWorkspacePath`, `readWorkspaceFileSafely` (symlink-safe containment), and `extractToolMetadata`.
- **`runAcpConformanceSuite`**: Black-box stdio ACP conformance test harness for verifying standalone client compatibility.

## Documentation

- Full step-by-step tutorial: [Adapter Authoring Guide](../../docs/adapter-authoring-guide.md)
- Reference implementation: [`@kiteon/adapter-zcode`](../adapters/zcode-acp/README.md)
- Architectural rationale: [ADR 0001](../../docs/adr/0001-architecture-and-modular-boundaries.md)
