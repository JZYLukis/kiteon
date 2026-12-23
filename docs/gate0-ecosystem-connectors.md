# Gate 0 — Mainstream Ecosystem Connector Protocol Audit

> **Purpose**: Evidence-first protocol audit (Rule 2) evaluating mainstream open desktop and CLI AI coding agent ecosystems against Kiteon's standardized 3-part Backend Capability Template ([docs/backend-capability-matrix.md](backend-capability-matrix.md)) before writing connector code.
>
> **Two-Tier Verification Honesty**:
> - **`Live-Verified`**: Probed and verified end-to-end against a running local host binary in automated + real-machine tests.
> - **`Official-Spec & Contract-Tested`**: Implemented strictly from official specifications and permissively licensed open-source repositories, verified via faithful protocol-conformance mock servers and full `kiteon-e2ee-v1` E2EE suites (zero required maintainer vendor logins or paid accounts).

---

## 1. Executive Admission Verdict

| Ecosystem | Official Repository / License | Official Protocol Surface | Continuity Verdict | Admission Path in Kiteon | Verification Status (`v1.0.0`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **OpenCode Server (`opencode serve`)** | `anomalyco/opencode` (formerly `sst/opencode`) · **MIT** | HTTP REST + Server-Sent Events (`/session`, `/session/:id/prompt_async`, `/session/:id/abort`, `/permission/:id/reply`, `/event`, `/config/providers`, `/global/health`, Basic Auth `OPENCODE_SERVER_PASSWORD`) | **`🔗 Live Desktop Continuity`** | **Standalone zero-coupling bridge**: `packages/bridges/opencode` (`--backend opencode` or multi-backend `--backends opencode,acp`) | **`Official-Spec & Contract-Tested`** |
| **Qwen Code Server (`qwen serve`)** | `QwenLM/qwen-code` (Alibaba Qwen) · **Apache-2.0** | HTTP REST + per-session SSE EventBus (`Last-Event-ID`, `/health`, `/sessions`, `/session`, `/session/:id/load`, `/session/:id/prompt`, `/session/:id/cancel`, `/session/:id/permission/:reqId`, `/session/:id/events`, optional Bearer `QWEN_SERVER_TOKEN`) | **`🔗 Live Desktop Continuity`** | **Standalone zero-coupling bridge**: `packages/bridges/qwen` (`--backend qwen` or multi-backend `--backends qwen,acp`) | **`Official-Spec & Contract-Tested`** |
| **Claude Code ACP (`claude-agent-acp`)** | `agentclientprotocol/claude-agent-acp` (formerly `zed-industries/claude-agent-acp`) · **Apache-2.0** | Standard **ACP over stdio** (JSON-RPC 2.0) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: built into Kiteon Desktop Daemon Console (`claude-agent-acp` preset under `--backend acp`; zero extra bridge package needed) | **`Protocol-Standard`** / `unverified_custom` (standard ACP runtime already `Live-Verified`) |
| **Codex ACP (`codex-acp`)** | `agentclientprotocol/codex-acp` (formerly `zed-industries/codex-acp`) · **Apache-2.0** | Standard **ACP over stdio** (JSON-RPC 2.0) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: built into Kiteon Desktop Daemon Console (`codex-acp` preset under `--backend acp`; zero extra bridge package needed) | **`Protocol-Standard`** / `unverified_custom` (standard ACP runtime already `Live-Verified`) |
| **Qwen Code ACP (`qwen --acp`)** | `QwenLM/qwen-code` · **Apache-2.0** | Built-in standard **ACP over stdio** (`qwen --acp`) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: `qwen-code` preset under `--backend acp` (for users who prefer headless stdio over `qwen serve`) | **`Protocol-Standard`** / `unverified_custom` (standard ACP runtime already `Live-Verified`) |
| **Kimi Code CLI (`kimi acp`)** | `MoonshotAI/kimi-code` (Moonshot AI) · **Apache-2.0** | Built-in standard **ACP over stdio** (`kimi acp`) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: `kimi-code` preset under `--backend acp` | **`Protocol-Standard`** / `unverified_custom` (standard ACP runtime already `Live-Verified`) |
| **Kimi Web Server (`kimi web`)** | `MoonshotAI/kimi-code` · **Apache-2.0** | HTTP + WebSocket (`/api/v1/sessions`, `/api/v1/ws` with `kimi-code.bearer.<token>`, default `127.0.0.1:5494`) — marked **experimental** upstream | **`🔗 Live Desktop Continuity`** (candidate) | **Deferred to `v1.1`**: wait until upstream stabilizes the experimental KAP WebSocket schema; use `kimi acp` preset in `v1.0.0`. | Audited (`v1.0.0`, deferred) |
| **Qoder CLI (`qodercli --acp`)** | Alibaba Qoder CLI · vendor documentation: `docs.qoder.com/cli/acp` | Standard **ACP over stdio** (`qodercli --acp`) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: `qoder-cli` preset under `--backend acp` | **`Protocol-Standard`** / `unverified_custom` (standard ACP runtime already `Live-Verified`) |
| **CodeBuddy Code (`codebuddy --acp`)** | Tencent CodeBuddy Code CLI · vendor documentation: `codebuddy.cn/docs/cli/acp` | Standard **ACP over stdio** (`codebuddy --acp`) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: `codebuddy` preset under `--backend acp` | **`Protocol-Standard`** / `unverified_custom` (standard ACP runtime already `Live-Verified`) |
| **iFlow CLI (`iflow --experimental-acp`)** | iFlow CLI · vendor documentation: `platform.iflow.cn/en/cli/changelog` (ACP protocol support) and `platform.iflow.cn/en/cli/sdk/sdk-python` (`--experimental-acp`) | Standard **ACP over stdio** (`iflow --experimental-acp`) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: `iflow-cli` preset under `--backend acp` | **`Protocol-Standard`** / `unverified_custom` (standard ACP runtime already `Live-Verified`) |
| **Trae CLI (`traecli acp serve`)** | ByteDance Trae CLI · vendor documentation: `docs.trae.cn/cli_agent-client-protocol` | Standard **ACP over stdio** (`traecli acp serve`); closed-source Trae IDE GUI has no documented live external server | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: `trae-cli` preset under `--backend acp` (strict Rule 1 compliance — zero reverse engineering of closed-source GUI) | **`Protocol-Standard`** / `unverified_custom` (standard ACP runtime already `Live-Verified`) |
| **DeepSeek Harness ACP (`dsh --profile acp`)** | `deepseek-ai/deepseek-harness` (DeepSeek AI) · **MIT** | Built-in standard **ACP over stdio** (`dsh --profile acp`, `@deepseek-ai/dsh-acp-app`) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: `dsh-acp` preset under `--backend acp` (ships in `v1.0.0` alongside Gate 0 web audit) | **`Protocol-Standard`** / `unverified_custom` (standard ACP runtime already `Live-Verified`) |
| **DeepSeek Harness Web (`dsh web`)** | `deepseek-ai/deepseek-harness` (DeepSeek AI) · **MIT** | Local HTTP/TLS + `/api` + SSE server (`@deepseek-ai/dsh-host-webserver`, default `http://127.0.0.1:3080`, Cordis plugin host) | **`🔗 Live Desktop Continuity`** (candidate) | **Planned `v1.1` Flagship Bridge (`@kiteon/bridge-dsh`)**: built on shared `@kiteon/bridge-sdk` as a primary open-source harness target | Audited (`v1.0.0`, `v1.1` top priority) |
| **T3 Code (`t3 serve` / `t3 up`)** | `pingdotgg/t3code` · **MIT** | Local WebSocket RPC server (`127.0.0.1:3773`) with typed `packages/contracts` schemas, `orchestration-v2` thread event sourcing, worktrees, diffs & approvals | **`🔗 Live Desktop Continuity`** (candidate) | **Planned `v1.1` Flagship Bridge (`@kiteon/bridge-t3code`)**: built on shared `@kiteon/bridge-sdk` | Audited (`v1.0.0`, `v1.1` top priority) |
| **Orca (`agentSession.*` over E2EE v2 WS)** | `stablyai/orca` · **MIT** | Paired E2EE v2 WebSocket Runtime RPC exposing structured non-PTY `agentSession.*`, `session.tabs.*`, `worktree.*`, and `agentSessionAttachment.*` (zero mobile PTY/xterm) | **`🔗 Live Desktop Continuity`** | **Standalone bridge**: `packages/bridges/orca` (`--backend orca` or multi-backend `--backends orca,acp`); Phase 1 uses reversible `agentSession.close` (`deleteSemantics: "archive"`) | **`Official-Spec & Contract-Tested`** (`contract_verified`, `v1.1` Phase 1) |
| **Codex App-Server (`codex app-server`)** | `openai/codex` (`codex-rs/app-server`) · **Apache-2.0** | Bidirectional JSON-RPC 2.0 over stdio JSONL (`initialize`, `thread/start`, `thread/resume`, `turn/start`, `item/*`, `turn/*`, `requestApproval`) | **`🧭 Headless Local Host`** (per-client subprocess) | **Deferred to `codex-acp` (zero duplication)**: because `agentclientprotocol/codex-acp` already wraps Codex in Apache-2.0 standard ACP, a duplicate stdio adapter is unnecessary unless upstream adds a shared multi-client live desktop server. | Audited (`v1.0.0`) |
| **ZCode Desktop / CLI** | Official `zcode app-server` (Zhipu AI) | Stdio NDJSON frames carrying JSON-RPC methods; frames omit the `"jsonrpc"` field (`zcode app-server`). Official command with no third-party protocol documentation ([ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md)). No separate public live GUI server socket documented | **`🧭 Headless Local Host`** | **Already shipped**: standalone `packages/adapters/zcode-acp` under `--backend acp` ([gate0-protocol-verification.md](gate0-protocol-verification.md)) | **`Live-Verified`** (`zcode 0.18.0`) |

---

## 2. Detailed Gate 0 Assessment — OpenCode Server (`opencode serve`)

### 2.1 Compliance & Licensing (Rule 1 & Rule 2)
- **Repository & License**: OpenCode (`anomalyco/opencode`, MIT license).
- **Protocol**: Official client-server HTTP REST API + OpenAPI 3.1 (`/doc` / `/openapi.json`) + Server-Sent Events (`/event` and `/global/event`).
- **Authentication**: Optional HTTP Basic Authentication controlled by `OPENCODE_SERVER_PASSWORD` (default username `opencode`, overridable via `OPENCODE_SERVER_USERNAME`).
- **Zero-Invasive Compliance**: 100% compliant public API; zero reverse engineering, zero private memory/process access, zero new third-party runtime dependencies (uses Node 22 built-in `node:http` / `node:https`).

### 2.2 Verified Official Route & SSE Event Mapping

| Kiteon Operation | Official OpenCode Server Endpoint / SSE Event | Notes & Version Compatibility |
| :--- | :--- | :--- |
| Health & Discovery | `GET /global/health` | Returns `{ healthy: true, version }`. Default loopback base URL: `http://127.0.0.1:4096`. |
| Providers & Models | `GET /config/providers` | Returns `{ providers: [...], default: { ... } }`; mapped to Kiteon `EngineDescriptor[]` (`providerID` + model catalog). |
| List Sessions | `GET /session` | Returns session summaries (`id`, `title`, `directory`, `time.created`, `time.updated`). |
| Create Session | `POST /session` (`?directory=...`) | Body `{ title? }`; returns created session descriptor. |
| Rename Session | `PATCH /session/:id` | Body `{ title }`; updates session title in place. |
| Delete Session | `DELETE /session/:id` | Permanently removes session on OpenCode server (`deleteSemantics: "delete"`). |
| History Snapshot | `GET /session/:id/message` | Returns ordered messages + structured parts (`text`, `reasoning`, `tool`, `patch`/`filediff`), mapped cleanly to monotonic `seq` + `syncEpoch`. |
| Send Prompt | `POST /session/:id/prompt_async` (fallback `POST /session/:id/message`) | Body `{ parts: [{ type: "text", text }, ...file parts], model?: { providerID, modelID }, agent?: string }`. Returns `204 No Content` while progress streams over SSE. |
| Cancel Turn | `POST /session/:id/abort` | Aborts running execution and invalidates pending permission prompts. |
| Permission Reply | `POST /permission/:permissionID/reply` (v1 fallback `POST /session/:id/permissions/:permissionID`) | Maps Kiteon `allow_once` / `allow_always` / `reject_*` cleanly to `"once"` / `"always"` / `"reject"`. |
| Real-Time Streaming | `GET /event` (or `GET /global/event`, `Accept: text/event-stream`) | Consumes `server.connected`, `server.heartbeat`, `session.created`, `session.updated`, `session.deleted`, `session.status`, `session.idle`, `session.error`, `message.updated`, `message.part.updated`, `message.part.delta`, `permission.asked` (and legacy `permission.updated`), `permission.replied`. |

### 2.3 Security Invariants for `@kiteon/bridge-opencode`
- **Loopback-only by default**: Allows `http://127.0.0.1:*`, `http://localhost:*`, `http://[::1]:*`, and any `https://` URL. Rejects remote plaintext `http://` unless explicit `allowInsecureRemote: true` is opted into by the user.
- **No URL-embedded credentials**: Rejects `http://user:pass@...` URLs; credentials flow strictly via `OPENCODE_SERVER_PASSWORD` env var or `0o600` config / CLI flag and are automatically scrubbed from `DaemonLogHub`.
- **Fail-closed cancel & bounded SSE parsing**: Cancelling a turn clears tracked pending permission requests locally; SSE frame/line buffers are strictly bounded with exponential reconnect backoff + full state resync on reconnect.

### 2.4 Capability Matrix Summary (`opencode` Bridge)
- **Continuity Verdict**: **`🔗 Live Desktop Continuity`** (TUI `opencode attach`, OpenCode Web/Desktop, and Kiteon Mobile share the exact same running server session & permission bus).
- **L0 (`L0.1`–`L0.4`)**: `L0.1 ✅ Native`, `L0.2 ✅ Native`, `L0.3 ✅ Native`, `L0.4 🟡 Emulated` (process-lifetime monotonic `seq` + `syncEpoch` full resync on bridge restart).
- **L1 (`L1.1`–`L1.5`)**: `L1.1 ✅ Native`, `L1.2 ✅ Native` (`reasoning` + `tool` parts), `L1.3 ✅ Native` (structured `patch`/`filediff` & tool diff metadata), `L1.4 ✅ Native` (bidirectional `permission.asked` / reply), `L1.5 ✅ Native` (provider/model switching & agent mode).
- **L2 (`L2.1`–`L2.6`)**: `L2.1 🟡 Emulated` (image data-URI `file` parts subject to active model vision support), `L2.2 ❌ Unsupported` (full message window loaded in one snapshot), `L2.3 ⚠️ Partial` (token/context stats when emitted by provider; slash commands depend on server version), `L2.4 ❌ Unsupported` (organizes cleanly by session `directory` / `cwd`), `L2.5 🟡 Emulated` (per-prompt provider/model override allows mid-session model/provider switching within the OpenCode session), `L2.6 ⚠️ Partial` (local activity summary only; no upstream provider subscription quota windows).

---

## 3. Detailed Gate 0 Assessment — Claude Code ACP & Codex

### 3.1 `agentclientprotocol/claude-agent-acp` (Apache-2.0) & `agentclientprotocol/codex-acp` (Apache-2.0)
- Both adapters are officially maintained under the `agentclientprotocol` GitHub organization under **Apache-2.0**.
- Both speak **standard ACP over stdio**, which Kiteon's `DaemonCore` (`--backend acp`) already implements and has `Live-Verified` against `agy acp` and `zcode-acp`.
- Both are shipped as **1-click presets** inside Kiteon Desktop Daemon Console alongside the rest of the 10 built-in ACP CLI presets (`claude-agent-acp`, `codex-acp`, `opencode acp`, `qwen --acp`, `kimi acp`, `qodercli --acp`, `codebuddy --acp`, `iflow --experimental-acp`, `traecli acp serve`, and `dsh --profile acp`) and are auto-discovered on `PATH` by `packages/daemon/src/runtime/discovery.ts`.
- **Continuity Verdict**: **`🧭 Headless Local Host`** — files and `git` state remain 100% shared on disk with desktop editors/terminals, while the conversation timeline is persisted in Kiteon Daemon's JSONL journal (`L0.4 ✅ Native`, `L2.2 ✅ Native`, `L2.5 ✅ Native` same-thread cross-engine handoff between `agy`, `zcode`, `claude-acp`, `codex-acp`, etc.).

### 3.2 `openai/codex` `codex app-server` (Apache-2.0)
- Uses bidirectional JSON-RPC 2.0 over stdio JSONL (`initialize`, `thread/start`, `thread/resume`, `thread/read`, `turn/start`, `item/started`, `item/completed`, `turn/completed`, `requestApproval`).
- Because `codex app-server` is a per-client stdio subprocess (not a shared multi-client live desktop GUI server) and `agentclientprotocol/codex-acp` already exposes Codex cleanly over Apache-2.0 standard ACP, Kiteon avoids maintaining a redundant stdio wrapper in `v1.0.0`. If `openai/codex` later stabilizes a shared desktop WebSocket/HTTP server mode delivering `🔗 Live Desktop Continuity`, Kiteon can add `packages/bridges/codex` using the exact same bridge pattern documented in [docs/bridge-authoring-guide.md](bridge-authoring-guide.md).

---

## 4. Detailed Gate 0 Assessment — Chinese AI Coding Agent Ecosystem

### 4.1 Qwen Code Server (`qwen serve` — `QwenLM/qwen-code`, Apache-2.0)
- **Compliance & Licensing (Rules 1 & 2)**: Open-source under **Apache-2.0** (`QwenLM/qwen-code`). Exposes a first-class local HTTP REST + per-session Server-Sent Events (SSE) server (`qwen serve`, default `http://127.0.0.1:4170`) complete with a built-in browser Web Shell UI at `/`, optional Bearer token authentication (`--token` / `QWEN_SERVER_TOKEN`), a per-session monotonic **EventBus** with an 8,000-event ring buffer and standard `Last-Event-ID` lossless replay, and a `MultiClientPermissionMediator` with first-responder-wins arbitration.
- **Zero-Dependency Bridge (`@kiteon/bridge-qwen`)**: Built strictly on Node 22 built-in `node:http` / `node:https` / `node:net` (zero new third-party dependencies).

| Kiteon Operation | Official Qwen Code Server Endpoint / SSE Event | Notes & Security Invariants |
| :--- | :--- | :--- |
| Health & Models | `GET /health` | Returns `{ ok, version, workspace, defaultModel, models }`. Default loopback base URL: `http://127.0.0.1:4170`. |
| Session List & CRUD | `GET /sessions` (fallback `/session`), `POST /session`, `PATCH /session/:id/metadata` (fallback `/session/:id`), `DELETE /session/:id` | Clean session discovery, creation (`sessionScope: "thread"`), rename, and permanent deletion (`deleteSemantics: "delete"`). |
| Hydration & Live SSE | `POST /session/:id/load` + `GET /session/:id/events` (`Last-Event-ID`) | Consumes versioned envelopes (`{ id, v: 1, type, data }`) for `session_update` (standard ACP `sessionUpdate` frames: `agent_thought_chunk`, `agent_message_chunk`, `user_message_chunk`, `tool_call` / `tool_call_update` with `DiffContent`, `available_commands_update`, `usage_update`, `current_mode_update`, `config_option_update`, `session_info_update`), `permission_request`, `permission_resolved`, `turn_complete`, `turn_error`, and `session_closed`. Upstream EventBus IDs are deduplicated across `Last-Event-ID` replays. |
| Prompt & Cancel | `POST /session/:id/prompt` (`202 Accepted`), `POST /session/:id/cancel` | Sends standard ACP `text` and `image` prompt blocks; fail-closed cancel clears pending permissions only when server confirms cancellation. |
| Permission Arbitration | `POST /session/:id/permission/:requestId` | Sends `{ outcome: { outcome: "selected", optionId } }` or `{ outcome: { outcome: "cancelled" } }`. Maps HTTP `404`/`409` cleanly to `PERMISSION_STALE` and clears stale pending prompts. |
| Runtime Controls | `POST /session/:id/model`, `POST /session/:id/mode` | Switches active Qwen model and approval mode (`default`, `plan`, `auto-edit`) live. |

- **Security Invariants**: Enforces loopback (`127.0.0.1`, `localhost`, `[::1]`) or TLS `https://` by default (rejecting spoofs like `127.evil.com`), rejects URL-embedded credentials/query/fragments, rejects HTTP 3xx redirects, validates Bearer tokens against control characters, bounds JSON (8 MiB) and UTF-8 SSE frames (2 MiB) + 90 s inactivity timeout, and scrubs `QWEN_SERVER_TOKEN` / `qwenToken` automatically from `DaemonLogHub`.

### 4.2 Verified Chinese Native ACP CLI Presets (`--backend acp`)
Six mainstream Chinese AI coding CLIs document official **Agent Client Protocol (ACP)** over stdio entrypoints. Rather than building redundant wrapper packages, Kiteon registers all six directly in `ACP_ENGINE_PRESETS` (`packages/daemon/src/runtime/host-config.ts`) so the `127.0.0.1` Desktop Daemon Console auto-discovers installed executables on `PATH` and enables 1-click mounting (honestly labeled `unverified_custom` in UI until live-tested by the user or a future Gate 0 capture):

1. **Qwen Code ACP (`qwen --acp`)** — Alibaba Qwen Code (`QwenLM/qwen-code`, Apache-2.0)
2. **Kimi Code ACP (`kimi acp`)** — Moonshot AI Kimi Code CLI (`MoonshotAI/kimi-code`, Apache-2.0)
3. **Qoder CLI ACP (`qodercli --acp`)** — Alibaba Qoder CLI
4. **CodeBuddy ACP (`codebuddy --acp`)** — Tencent CodeBuddy Code CLI
5. **iFlow CLI ACP (`iflow --experimental-acp`)** — iFlow CLI
6. **Trae CLI ACP (`traecli acp serve`)** — ByteDance Trae CLI

### 4.3 Explicit Rule 1 Boundaries & Deferred Candidates (`kimi web`, Closed-Source IDEs)
- **Kimi Web Server (`kimi web`)**: Moonshot AI's `MoonshotAI/kimi-code` includes a local web server (`http://127.0.0.1:5494`, `/api/v1/sessions`, `/api/v1/ws` with subprotocol `kimi-code.bearer.<token>`), currently marked **experimental** upstream. Per Rule 2, Kiteon defers a dedicated `@kiteon/bridge-kimi` to `v1.1` once the upstream KAP WebSocket API stabilizes, while supporting Kimi immediately in `v1.0.0` via the official `kimi acp` preset.
- **Closed-Source Desktop IDE GUIs (e.g., Trae IDE GUI, Lingma IDE, Comate IDE)**: Per **Rule 1**, Kiteon **never** reverse-engineers private IPC sockets, inspects local IDE databases, or injects extensions into closed-source IDE processes. Users of those ecosystems connect compliantly through official CLI ACP modes (such as `traecli acp serve`) or standard MCP/ACP bridges as vendors publish them.

---

## 5. Detailed Gate 0 Assessment — Open-Source Multi-Agent Desktop Workbenches & Harnesses

Beyond single-vendor CLIs, developers increasingly adopt open-source multi-agent desktop control planes / harnesses on their workstation. Kiteon elevates **structured-protocol open-source desktop harnesses** to a first-class bridge tier alongside Paseo, while strictly upholding its **no mobile PTY/xterm red line** ([ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md)).

### 5.1 DeepSeek Harness (`deepseek-ai/deepseek-harness`, `DSH` — MIT)
- **Compliance & Licensing**: Official DeepSeek open-source agent harness under the **MIT License** ("Everything is a Plugin" on Cordis).
- **Two Official Integration Surfaces**:
  1. **Immediate `v1.0.0` Native ACP Preset (`dsh --profile acp`)**: Exposes standard JSON-RPC 2.0 ACP over stdio (`@deepseek-ai/dsh-acp-app` supporting `session/new`, `session/list`, `session/prompt`, `session/resume`, `session/close`, `session/request_permission`). Shipped directly in `ACP_ENGINE_PRESETS` (`dsh-acp`) in Batch 5.6-F.
  2. **`v1.1` Flagship Live-Continuity Bridge (`dsh web`)**: Runs `@deepseek-ai/dsh-host-webserver` on `http://127.0.0.1:3080` (`npx @deepseek-ai/dsh web --no-open`) with structured `/api` transport and SSE streaming shared with web/desktop UIs and multi-agent plugins. Scheduled as a top-priority `v1.1` bridge built on shared `@kiteon/bridge-sdk`.

### 5.2 T3 Code (`pingdotgg/t3code` — MIT)
- **Compliance & Licensing**: Core repository is **MIT licensed** (respecting separate brand/trademark notices in `TRADEMARK.md`, Rule 2).
- **Official Protocol Surface**: Local server (`t3 serve` / `t3 up`, default `http://127.0.0.1:3773`) speaking typed WebSocket RPC contracts (`packages/contracts`, Effect Schema) over `orchestration-v2` with structured thread event sourcing, Git worktrees, file diffs, and tool approval prompts.
- **Admission Verdict**: Clean architectural fit for **`🔗 Live Desktop Continuity`** (`L0`–`L2` structured events, no PTY required). Scheduled alongside DSH as a top-priority `v1.1` bridge built on shared `@kiteon/bridge-sdk`.

### 5.3 Orca (`stablyai/orca` — MIT) & Editor-Only Hosts (`Zed`)
- **Orca (`@kiteon/bridge-orca`)**: MIT-licensed desktop orchestrator exposing local CLI pairing (`orca pair --mobile --address 127.0.0.1 --environment local --json`) and paired E2EE v2 WebSocket Runtime RPC with structured non-PTY session methods (`agentSession.*`, `project.*`, `session.tabs.listAll` / `subscribeAll`, `worktree.ps` / `worktree.set`, `agentSessionAttachment.upload*` / `.readTextChunk` / `.read`, read-only `git.status` / `git.diff` / `git.show`, read-only `files.readChunk` / `files.readPreview`, `bots.list`, `bots.items.owner.list` / `.show` / `.comment` / `.opened`, `botsChanged` on `runtime.clientEvents.subscribe`, and `pairing.registerDeviceKey`). Kiteon connects strictly to the structured non-PTY RPC surface (zero mobile PTY/xterm, zero private host files, zero port scanning) with `deleteThread` mapped safely to reversible `agentSession.close` (`deleteSemantics: "archive"`), shipped as `Official-Spec & Contract-Tested` (`contract_verified`) through Phase 2A/2B, Wave 1 Work Items, and Wave 2 Activity Cards.
- **Zed Editor**: Zed runs ACP strictly as an internal client spawning stdio agent subprocesses and does not yet expose a stable local external runtime control API (still under upstream community RFC discussion). Per **Rule 1**, Kiteon waits for an official control API rather than probing internal state.
