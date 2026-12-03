# Gate 0 协议实测验证报告（`agy acp` vs `zcode app-server`）

> **测试日期**：2026-11-27  
> **口径说明**：本文档采用**公开面中性口径**（不含任何本机绝对路径、个人账号信息或真实工作区名称），实测均在独立沙盒目录执行，未改动目标项目仓库目录。

---

## 一、核心结论摘要

1. **`agy acp`（实测版本 `1.5.13`）原生 ACP 完备度极高，可直接作为 Kiteon 一等公民引擎**：
   - 标准 JSON-RPC 2.0 over stdio 零改造跑通：`initialize`、`session/new`、`session/prompt`、`session/request_permission`、`session/cancel`、`session/list`、`session/load`、`session/set_mode`、`session/set_config_option` 全部实测通过。
   - **实测亮点**：取消响应 **23 ms** 返回 `stopReason: "cancelled"`；原生下发结构化 `diff` 内容、上下文窗口用量（`usage_update`）、可用斜杠命令与技能清单（`available_commands_update`）以及完整历史重放（`session/load`）；关闭 `stdin` 后 **40 ms** 干净退出（exit code `0`，零 stderr 噪声）。
2. **`zcode`（实测版本 `0.18.0`）无官方原生 ACP，但官方 `app-server` stdio 协议可完全在本地自建独立 ACP 适配器桥接**：
   - `zcode` CLI 官方暴露 `app-server` 子命令（`ZCode Protocol v1`，严格 Zod 校验的 NDJSON over stdio），**无需依赖桌面窗口常驻，也无需绕道公网远程中继**。
   - **已踩清的关键协议门槛（4 项）**：
     1. 必须注入 `ZCODE_BUILTIN_PROVIDER_CONFIG_FILE` 指向随包分发的 `zcode-builtin.json`；
     2. 帧格式**禁止携带 `"jsonrpc": "2.0"` 字段**（带该字段会被 Zod 严格校验以 `-32600` 拒收）；
     3. 不存在 `initialize` 方法，直接调用 `session/create` / `session/list` / `session/send` / `session/stop` / `session/subscribe` / `session/setMode` / `session/setModel`；
     4. 会话生命周期中服务端会反向发起请求（`session/requestRuntimePreferences`、`interaction/requestOfficialMcpAuthHeaders`、`session/readReplyLanguage` 等），适配器必须及时应答，否则 15 s 超时报 `-32022`。
3. **扩展引擎现状**：任意支持标准 ACP 的代理（如 `opencode acp`、`codex-acp`、`claude-agent-acp`）均可通过统一配置接入，无需修改 Daemon 核心代码。

---

## 二、实测能力对照矩阵

| 能力维度 | `agy acp --stdio` (`1.5.13`) | `zcode app-server` (`0.18.0`, ZCode Protocol v1) | 对 Kiteon 架构的直接影响 |
| :--- | :--- | :--- | :--- |
| **线协议** | 标准 ACP（JSON-RPC 2.0, NDJSON） | 自有 ZCode Protocol v1（NDJSON，**禁带 `jsonrpc` 字段**） | Daemon 仅消费标准 ACP；ZCode 封装为独立标准 stdio ACP 进程（`packages/adapters/zcode-acp`） |
| **启动遥测开关** | 原生支持 `--disable-telemetry` | 适配器层过滤内部 `v4/telemetry/*` 事件 | 启动 `agy acp` 默认附加 `--disable-telemetry` |
| **握手与建会话** | `initialize` (249 ms) → `session/new` (3.6 s) | 无需 `initialize`；`session/create` (580 ms，需应答反向偏好请求) | ZCode 适配器内置反向 RPC 应答器（`requestRuntimePreferences` 等） |
| **思考流 / 正文流** | 原生 `agent_thought_chunk` + `agent_message_chunk` | 经 `session/subscribe`（`desktop-continuous` / `web-remote-replayable`）+ `state.updated` 投影差分获取 | 适配器翻译为标准 ACP `session/update`；Daemon 统一附带递增 `seq` 广播 |
| **工具调用与 Diff** | 原生 `tool_call` / `tool_call_update`，附带 `{type: "diff", path, newText}` | 内部执行工具并经状态投影更新（实测沙盒文件创建成功） | 前端 Diff 视图可直接消费统一 Diff 模型 |
| **权限审批** | 反向请求 `session/request_permission`（`allow_once` / `reject_once`） | 反向请求 `interaction/requestPermission`；支持 6 档模式（`plan`/`build`/`edit`/`yolo`/`guarded`/`auto`） | Daemon 统一做多端审批仲裁：桌面/手机任一端响应即广播消弹窗 |
| **取消中断** | `session/cancel`：**23 ms** 返回 `stopReason: "cancelled"` | `session/stop`（会话运行态就绪时触发） | 双端停止按钮直接映射统一中断指令 |
| **模型 / 思考强度 / 模式切换** | `session/set_mode` + `session/set_config_option`（`model` / `thought_level` / `mode`）均实测通过 | `session/setMode` + `session/setModel`（含多档 `reasoningLevel`） | 移动端与桌面端按能力声明动态渲染模型/思考档位/模式选择器 |
| **图片 / 多模态输入** | `promptCapabilities`: `image=true`, `audio=false`, `embeddedContext=true` | 按模型元数据声明 `supportsImage` / `supportsVideo` / `supportsPdf` | 按当前模型能力动态开关图片与附件输入入口 |
| **上下文用量与命令** | 原生推送 `usage_update`（`used`/`size`）与 `available_commands_update` | `session/create` 返回 `contextUsed`/`contextWindow` 与 `slashCommands` | 统一驱动输入框 `/` 命令补全与上下文占用条 |
| **会话列表与历史重放** | `session/list` + `session/load`（实测完整重放 user/thought/message/tool/usage） | `session/list`（返回完整会话元数据）+ `session/resume`（需运行时可恢复） | Kiteon 自身落盘事件日志作为主真相源，引擎原生历史作为补充 |
| **进程退出清理** | 关闭 `stdin` 后 **40 ms** 退出，exit code `0`，无残留 stderr | 关闭 `stdin` 后 **21 ms – 1.1 s** 退出，exit code `0`，无残留 stderr | Windows 下两款引擎的 stdio 生命周期均干净可控 |

---

## 三、提前暴露的 4 个关键工程坑点

1. **Windows 路径格式不统一（`agy acp` 实测发现）**：
   - `agy acp` 在 `tool_call_update` 与 `session/list` 中混用 Windows 反斜杠路径（`<drive>:\...`）、前导斜杠正斜杠路径（`/<drive>:/...`）以及 URL 编码盘符（`/<drive>%3A/...`）。
   - **对策**：在 `packages/adapter-sdk` 与 `packages/daemon` 入口层实现统一的跨平台路径归一化工具，避免工作区匹配与 Diff 路径在 Windows 上失配。
2. **`agy acp` 工具内置执行机制**：
   - 即使客户端声明了 `fs.readTextFile` / `fs.writeTextFile`，`agy acp` 仍优先使用其内置文件工具，并在写入前发起 `session/request_permission` 审批。
   - **对策**：Daemon 重点做稳 `session/request_permission` 多端仲裁即可，无需重度实现客户端代写文件系统。
3. **`zcode app-server` 启动环境与反向应答门槛**：
   - 脱离桌面壳启动时，必须注入 `ZCODE_BUILTIN_PROVIDER_CONFIG_FILE`，并及时应答 `session/requestRuntimePreferences`、`interaction/requestOfficialMcpAuthHeaders`、`session/readReplyLanguage` 三类反向请求。
   - 同时需支持可选配置用户自定义 provider 配置路径，避免多服务商环境下模型列表歧义。
4. **`zcode app-server` 实时文本流依赖显式订阅**：
   - 未调用 `session/subscribe` 时，默认只广播 `v4/telemetry/event`（仅含 `chunkLength` 元数据，不含正文）与 `state.updated`。
   - **对策**：`zcode-acp` 适配器须在建会话后显式调用 `session/subscribe` 并对状态投影做增量差分，翻译为标准 ACP 流式通知。
