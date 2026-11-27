# `@kiteon/adapter-zcode` (`zcode-acp`)

Standalone, zero-lock-in **ACP (Agent Client Protocol)** stdio server wrapping local `zcode app-server` (`ZCode Protocol v1`), built on [`@kiteon/adapter-sdk`](../../adapter-sdk).

Works identically inside **Kiteon Daemon** or **any external ACP-compatible editor/client** (Zed, JetBrains, Paseo, Harnss, etc.).

## Features
- Speaks strict standard **ACP JSON-RPC 2.0 over stdio** (`initialize`, `session/new`, `session/load`, `session/list`, `session/prompt`, `session/cancel`, `session/set_mode`, `session/set_config_option`, `session/request_permission`).
- Bridges ZCode Protocol v1 cleanly:
  - Omits `"jsonrpc"` on the ZCode wire and injects `ZCODE_BUILTIN_PROVIDER_CONFIG_FILE` automatically (resolving sibling `../config/provider/zcode-builtin.json` when present).
  - Answers mandatory reverse lifecycle requests (`session/requestRuntimePreferences`, `session/readReplyLanguage`, `interaction/requestOfficialMcpAuthHeaders`) and forwards `interaction/requestPermission` as standard ACP `session/request_permission`.
  - Subscribes via `session/subscribe` (`desktop-continuous`), suppresses internal telemetry noise, and translates streaming reasoning, text, tool calls, normalized Windows/POSIX file diffs (with symlink-safe workspace containment checks), slash commands, and token usage into standard ACP `session/update` frames.

## Standalone Usage

```bash
# Build from monorepo root
npm run build

# Run directly as an ACP stdio server (auto-discovers standard ZCode install paths)
node packages/adapters/zcode-acp/dist/src/cli.js

# Or specify explicit paths
node packages/adapters/zcode-acp/dist/src/cli.js \
  --zcode-cli /path/to/zcode.cjs \
  --builtin-provider-config /path/to/zcode-builtin.json
```

### Options
- `--zcode-cli <path>` (or env `ZCODE_CLI_PATH`): Path to `zcode` executable or `zcode.cjs`.
- `--builtin-provider-config <path>` (or env `ZCODE_BUILTIN_PROVIDER_CONFIG_FILE`): Path to `zcode-builtin.json`.
- `--provider-config <path>` (or env `ZCODE_PROVIDER_CONFIG_FILE`): Optional custom provider config file.
- `--surface <desktop|terminal>`: App-server presentation surface (default: `desktop`).
- `--reply-language <lang>`: Reply language preference (default: `auto`).
- `--default-mode <mode>`: Initial permission mode (`build`, `edit`, `plan`, `guarded`, `yolo`, `auto`).
- `--debug`: Emit diagnostic logs strictly to `stderr` (never `stdout`).
