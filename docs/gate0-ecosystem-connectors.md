# Gate 0 — Mainstream Ecosystem Connector Protocol Audit

> **Purpose**: Evidence-first protocol audit (Rule 2) evaluating mainstream open desktop and CLI AI coding agent ecosystems against Kiteon's standardized 3-part Backend Capability Template ([docs/backend-capability-matrix.md](backend-capability-matrix.md)) before writing connector code.
>
> **Two-Tier Verification Honesty**:
> - **`Live-Verified`**: Probed and verified end-to-end against a running local host binary in automated + real-machine tests.
> - **`Official-Spec & Contract-Tested`**: Implemented strictly from official public specifications and permissively licensed open-source repositories, verified via faithful protocol-conformance mock servers and full `kiteon-e2ee-v1` E2EE suites (zero required maintainer vendor logins or paid accounts).

---

## 1. Executive Admission Verdict

| Ecosystem | Official Repository / License | Official Protocol Surface | Continuity Verdict | Admission Path in Kiteon | Verification Status (`v1.0.0`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **OpenCode Server (`opencode serve`)** | `anomalyco/opencode` (formerly `sst/opencode`) · **MIT** | HTTP REST + Server-Sent Events (`/session`, `/session/:id/prompt_async`, `/session/:id/abort`, `/permission/:id/reply`, `/event`, `/config/providers`, `/global/health`, Basic Auth `OPENCODE_SERVER_PASSWORD`) | **`🔗 Live Desktop Continuity`** | **Standalone zero-coupling bridge**: `packages/bridges/opencode` (`--backend opencode` or multi-backend `--backends opencode,acp`) | **`Official-Spec & Contract-Tested`** |
| **Claude Code ACP (`claude-agent-acp`)** | `agentclientprotocol/claude-agent-acp` (formerly `zed-industries/claude-agent-acp`) · **Apache-2.0** | Standard **ACP over stdio** (JSON-RPC 2.0) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: built into Kiteon Desktop Daemon Console (`claude-agent-acp` preset under `--backend acp`; zero extra bridge package needed) | **`Official-Spec & Contract-Tested`** (standard ACP runtime already `Live-Verified`) |
| **Codex ACP (`codex-acp`)** | `agentclientprotocol/codex-acp` (formerly `zed-industries/codex-acp`) · **Apache-2.0** | Standard **ACP over stdio** (JSON-RPC 2.0) | **`🧭 Headless Local Host`** | **Turnkey Native ACP Preset**: built into Kiteon Desktop Daemon Console (`codex-acp` preset under `--backend acp`; zero extra bridge package needed) | **`Official-Spec & Contract-Tested`** (standard ACP runtime already `Live-Verified`) |
| **Codex App-Server (`codex app-server`)** | `openai/codex` (`codex-rs/app-server`) · **Apache-2.0** | Bidirectional JSON-RPC 2.0 over stdio JSONL (`initialize`, `thread/start`, `thread/resume`, `turn/start`, `item/*`, `turn/*`, `requestApproval`) | **`🧭 Headless Local Host`** (per-client subprocess) | **Deferred to `codex-acp` (zero duplication)**: because `agentclientprotocol/codex-acp` already wraps Codex in Apache-2.0 standard ACP, a duplicate stdio adapter is unnecessary unless upstream adds a shared multi-client live desktop server. | Audited (`v1.0.0`) |
| **ZCode Desktop / CLI** | Official `zcode app-server` | Stdio JSON-RPC 2.0 (`zcode app-server`), no separate public live GUI server socket documented | **`🧭 Headless Local Host`** | **Already shipped**: standalone `packages/adapters/zcode-acp` under `--backend acp` ([gate0-protocol-verification.md](gate0-protocol-verification.md)) | **`Live-Verified`** (`zcode 0.18.0`) |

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
- Both are shipped as **1-click presets** inside Kiteon Desktop Daemon Console (`claude-agent-acp`, `codex-acp`, plus `opencode acp`) and are auto-discovered on `PATH` by `packages/daemon/src/runtime/discovery.ts`.
- **Continuity Verdict**: **`🧭 Headless Local Host`** — files and `git` state remain 100% shared on disk with desktop editors/terminals, while the conversation timeline is persisted in Kiteon Daemon's JSONL journal (`L0.4 ✅ Native`, `L2.2 ✅ Native`, `L2.5 ✅ Native` same-thread cross-engine handoff between `agy`, `zcode`, `claude-acp`, `codex-acp`, etc.).

### 3.2 `openai/codex` `codex app-server` (Apache-2.0)
- Uses bidirectional JSON-RPC 2.0 over stdio JSONL (`initialize`, `thread/start`, `thread/resume`, `thread/read`, `turn/start`, `item/started`, `item/completed`, `turn/completed`, `requestApproval`).
- Because `codex app-server` is a per-client stdio subprocess (not a shared multi-client live desktop GUI server) and `agentclientprotocol/codex-acp` already exposes Codex cleanly over Apache-2.0 standard ACP, Kiteon avoids maintaining a redundant stdio wrapper in `v1.0.0`. If `openai/codex` later stabilizes a shared desktop WebSocket/HTTP server mode delivering `🔗 Live Desktop Continuity`, Kiteon can add `packages/bridges/codex` using the exact same bridge pattern documented in [docs/bridge-authoring-guide.md](bridge-authoring-guide.md).
