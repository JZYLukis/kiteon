<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/kiteon-wordmark-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/kiteon-wordmark-light.svg" />
    <img alt="Kiteon" src="assets/brand/kiteon-wordmark-light.svg" height="44" />
  </picture>
</h1>

[English](README.md) | 简体中文

> **早期采用者公开发布（`v1.0`）** · Apache-2.0 · 本地优先 · 零遥测 · 强制应用层端到端加密（`kiteon-e2ee-v1`） · 零开发者服务器。
> 快速跳转：[快速开始](#快速开始) · [验证边界一览](#当前验证边界) · [设计取舍摘要](docs/decisions.md) · [后端能力兼容矩阵](docs/backend-capability-matrix.md) · [校验官方发布包](#校验官方发布包verifying-downloads)

**桌面随便换，手机只留一个 Kiteon。**

**Kiteon** 是一个开源（**Apache-2.0**）、本地优先的**端到端加密移动端 AI 编码遥控舱**——既照顾直板手机的单栏专注体验，也面向平板与折叠屏展开态提供多窗格并发指挥；就像攥在手里的加密风筝线，AI 编码代理继续在你电脑上运行，你离开工位后随时在手机上掌控。

- **Kiteon Daemon（电脑端多连接器中枢）**：运行在你本机电脑上，共享一套 Ed25519 主机身份与同一个配对二维码，可单开或同时挂载官方桌面桥接（`--backend paseo`、`--backend opencode`、`--backend qwen`、`--backend orca`）与标准 ACP CLI/适配器（`agy acp`、`zcode-acp` 及 10 个开箱即用的国际/国产预设）。
- **Kiteon Mobile（Flutter 原生客户端）**：所有代理会话、代码 Diff 与权限审批均经强制 **`kiteon-e2ee-v1`** 走你的 Kiteon Daemon（局域网直连或个人自部署零知识盲中继；零遥测、无静默后台外连，用户主动配置或触发的外部辅助能力完全可控，详见 [SECURITY.md](SECURITY.md)），并根据实时 `BackendCapabilitiesSnapshot` 自动适配界面控件。

### 当前验证边界

`v1.0` 处于早期采用者公开阶段，以下是各模块目前的真实测试层级（便于在日常使用前清晰评估）：

| 模块 / 平台 | 验证层级 | 说明 |
| :--- | :--- | :--- |
| **原生 ACP（`agy acp`、`zcode-acp`）与 Paseo 桥接** | **实机已验证（Live-Verified）** | 已在真实本机宿主、Wi-Fi 局域网与 4G/5G 自部署盲中继上端到端验证 |
| **OpenCode（`opencode serve`）、Qwen Code（`qwen serve`）与 Orca 桥接** | **官方协议契约已测（Contract-Tested）** | 严格按官方开源协议实现并通过本地 Mock 服务端 + E2EE 契约测试（Orca 支持在向导/控制台一键连接本机 CLI 并保留手动 `orca://pair` 兜底，已支持 Wave 1 工作项 / `待你确认` 与只读附件预览，以及 Wave 2 动态卡片 `"N 条更新"` 折叠分组、列表内联快捷回复与首页统一 `待你确认` 栏） |
| **10 个内置 ACP CLI 预设** | **开放协议标准** | 基于标准 stdio ACP 自动发现与拉起（支持 Windows `.cmd` 无 Shell 安全解包与工作区沙箱 `fs`） |
| **桌面端发行包** | **Windows 零环境独立版 + 跨平台便携包** | Windows x64 独立包（内置 OpenJS 签名 Node 22）已实测；macOS / Linux 便携包需本机 Node 22+ |
| **Android 移动端** | **已签名 GitHub Release APK** | 提供分 ABI 侧载安装包（`arm64-v8a` / `armeabi-v7a` / `x86_64`），暂未上架 Google Play / F-Droid |
| **iOS 移动端** | **实验性源码树** | 源码位于 `apps/mobile/ios/`，暂不提供预编译 `.ipa` 或 App Store 签名分发 |
| **安全与依赖合规** | **自动化门禁（尚无第三方外部审计）** | 跨语言 E2EE 黄金向量测试、`185` 项依赖许可审计（零传染性 GPL/AGPL，含 2 项已审计非传染例外见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)）、官方 Apache-2.0 `LICENSE` 原文校验；尚未委托独立第三方安全审计 |

> 各连接器的详细支持/不支持项请参阅 [标准后端接入能力矩阵（docs/backend-capability-matrix.md）](docs/backend-capability-matrix.md)。

---

## 架构与加密链路示意

```mermaid
flowchart LR
  Mobile["Kiteon Mobile (Flutter)<br/>窄屏单栏 &lt;600dp · 宽屏双栏 600dp+"]

  subgraph Transport["强制应用层加密 kiteon-e2ee-v1 (Ed25519 + X25519 + AES-256-GCM)"]
    LAN["局域网直连 WebSocket<br/>(150 ms Happy-Eyeballs 抢跑)"]
    Relay["个人自部署零知识盲中继<br/>(CF Workers DO / Docker — 仅转发密文)"]
  end

  Daemon["Kiteon Daemon (本机多连接器聚合中枢)<br/>AggregateSessionBackend · 递增 seq 日志 · 权限仲裁"]

  subgraph Backends["可插拔执行连接器（支持单开或同时挂载）"]
    ACP["原生 ACP (--backend acp)<br/>agy · zcode-acp · Claude · Codex · OpenCode · Qwen · Kimi · Qoder · CodeBuddy · iFlow · Trae · DSH"]
    Paseo["Paseo 桥接 (--backend paseo)<br/>仅本机回环 ws://127.0.0.1:6767/ws"]
    OpenCode["OpenCode 桥接 (--backend opencode)<br/>官方 HTTP REST + SSE (http://127.0.0.1:4096)"]
    Qwen["Qwen Code 桥接 (--backend qwen)<br/>阿里官方 qwen serve HTTP/SSE (http://127.0.0.1:4170)"]
    Orca["Orca 桥接 (--backend orca)<br/>配对式 E2EE v2 WS 结构化 RPC"]
  end

  Mobile -- "在家 Wi-Fi 优先直连" --> LAN --> Daemon
  Mobile -- "蜂窝 / 外部网络自动切换" --> Relay --> Daemon
  Daemon --> ACP
  Daemon --> Paseo
  Daemon --> OpenCode
  Daemon --> Qwen
  Daemon --> Orca
```

---

## 界面预览

> 以下所有界面均截取自 Kiteon Mobile 内置离线 **演示模式（Demo Mode）** 的合成示例数据，不包含任何真实工作区或个人数据。

### 浅色模式（设计基线）

| 任务主页 | 对话流、内联 Diff 与 Markdown |
| :---: | :---: |
| <img src="docs/screenshots/home-light-zh.png" alt="任务主页（浅色）" width="320" /> | <img src="docs/screenshots/conversation-light-zh.png" alt="对话流（浅色）" width="320" /> |
| **工具权限审批与 Diff 预览** | **用量速览** |
| <img src="docs/screenshots/approval-light-zh.png" alt="权限审批（浅色）" width="320" /> | <img src="docs/screenshots/usage-light-zh.png" alt="用量速览（浅色）" width="320" /> |

### 深色模式

| 任务主页（深色） | 对话流（深色） |
| :---: | :---: |
| <img src="docs/screenshots/home-dark-zh.png" alt="任务主页（深色）" width="320" /> | <img src="docs/screenshots/conversation-dark-zh.png" alt="对话流（深色）" width="320" /> |

### 宽屏双栏（`>= 600dp`）

<img src="docs/screenshots/dual-pane-light-zh.png" alt="宽屏双栏布局" width="760" />

---

## 核心特性

- **开放标准、合规可审计**：仅对接官方 CLI / ACP 标准入口（`agy acp`、`zcode-acp`、覆盖 Claude / Codex / OpenCode / Qwen / Kimi / Qoder / CodeBuddy / iFlow / Trae / DeepSeek Harness `dsh` 的 10 个官方标准 ACP 预设，以及与核心零耦合的桌面桥接 `@kiteon/bridge-paseo`、`@kiteon/bridge-opencode`、`@kiteon/bridge-qwen` 与 `@kiteon/bridge-orca`，并按连接器如实标注验证层级）；绝不逆向私有协议，不打包闭源二进制，零遥测埋点。
- **单 Daemon 多后端聚合（[ADR 0008](docs/adr/0008-single-daemon-multi-backend-aggregation.md)）**：同一套 Ed25519 主机身份与同一个配对二维码即可同时挂载多个连接器（如 `--backends paseo,opencode,qwen,orca,acp` 或在 `127.0.0.1` 控制台多选启用），支持单连接器故障隔离与后台自动恢复。
- **按能力自适应的透明移动端体验**：移动端经 E2EE 实时读取 `BackendCapabilitiesSnapshot`——日常界面默认静默隐藏当前后端不支持的控件（如图片附件、跨引擎交接或工作区标签页），同时在连接详情中提供一键可查的**实时后端能力卡片**与一次性透明摘要横幅。
- **强制应用层端到端加密（`kiteon-e2ee-v1`）**：固定 Ed25519 主机身份公钥 + 临时 X25519 密钥协商 + HKDF-SHA256 + AES-256-GCM 递增 nonce 认证加密。配对令牌仅通过握手摘要 HMAC 证明，绝不明文上行。
- **零开发者服务器的远程连接（`@kiteon/relay`）**：支持按引导自部署到个人 **Cloudflare Workers Durable Objects**（免费/付费版通用）或自建 **Docker** 容器。移动端采用局域网 `150 ms` 抢跑 + 盲中继竞速，在家秒走局域网、出门自动切至零知识中继，中继链路零明文泄露。
- **同窗跨引擎接力（`1 Thread : N ACP Sessions`）**：在同一会话时间线内无缝切换底层编码代理（如引擎 A 方案规划 → 引擎 B 编码实现 → 引擎 A 最终复核），自动注入高信噪比交接上下文。
- **日常主力级原生移动端体验**：
  - 浅色优先克制质感视觉基线，WCAG AA 青绿色品牌强调色（`#0F766E` / `#14B8A6`）并随系统自适应深色模式，全量中英双语界面。
  - 按回合聚合的文档流对话视图、可折叠思考与工具卡片、内联/全屏 Diff 查看器、代码高亮 Markdown、会话内搜索、草稿持久化、离线发送队列、图片附件与用量速览。
  - 面向支持工作区层级的后端（如 `--backend paseo`）按能力协商启用 `项目 → 工作区 → 标签页` 导航与默认折叠的页头 Tab 切换器。
  - 宽屏与折叠屏展开态专属优化（`>= 600dp`）：可拖拽调节与一键收起的双栏侧边栏（含悬浮拉手与紧凑宽屏抽屉）、底部拇指标签式右侧伴随检查器（`Diff / 子代理 / 计划`）与并排 Split Diff、物理竖向折痕自动吸附，以及 `1 / 2 / 3 / 4` 多窗格并发会话与全局焦点感知底部回复栏。
  - 本地 SWR 首帧秒显、`seq` 增量补帧、Android 原生切网事件主动恢复、应用锁（`FLAG_SECURE` / 隐私遮罩）与系统云备份排除。

---

## 为什么选择 Kiteon？

桌面端 AI 编码工具百花齐放，你不需要放弃自己顺手的桌面工作流，更不该在手机上装五六个体验割裂的配套 App。Kiteon 专注打磨**离开工位后的统一移动端体验**：

- **桌面随便换，手机只用一个 Kiteon**：电脑上插上对应桌面端或 CLI 代理的连接积木，手机端永远保持同一套原生 Flutter 界面、Diff 查看器、权限审批与加密传输通道。
- **电脑稳定出口执行，手机零厂商账号直连**：所有模型调用、代码读写与本地凭据均严格发生在你固定桌面主机的稳定网络环境中——手机端不登录任何 AI 厂商账号、不从波动的蜂窝/漫游网络直连模型服务（仅用户主动配置或触发的辅助功能，如可选 HTTPS 外部额度查询等，会按需发起外部请求，详见 [SECURITY.md](SECURITY.md)），同时严守正门合规（绝不逆向闭源软件）。
- **零前置局域网 + 不占手机 VPN 的个人免费远程连接**：在家同 Wi-Fi 下零注册零服务器直连（`150 ms` 局域网抢跑；公共 Wi-Fi 下可传 `--local-only` 仅监听 `127.0.0.1` 并改走盲中继）；出门 4G/5G 时可将轻量无状态零知识盲中继（`packages/relay`）按引导自部署到**你自己名下的免费 Cloudflare Workers 账号**（或自有 Docker），走标准 `wss://` 端到端加密转发——完全不依赖开发者服务器，也不会抢占手机系统 VPN 槽位。
- **长任务跑起来后放心走开**：在手机上实时查看流式推理与结构化 Diff、审批或拒绝高危工具权限、随时中止跑偏的回合；在支持官方桌面协议的宿主上实现**桌面干活 → 手机接力 → 回桌无缝继续**（详见 [能力兼容矩阵](docs/backend-capability-matrix.md)）。
- **为弱网与频繁中断而生**：草稿按会话隔离落盘、断网时发出的消息进入本地队列按序补发、重连后按递增 `seq` 精准补帧不丢不跳。
- **窄屏手机、平板与折叠屏展开态全适配**：`< 600dp` 手机保持紧凑单栏；`>= 600dp` 平板或折叠屏展开态支持可收起双栏、并排伴随 Diff/子代理/计划检查器、折痕吸附分栏和最多 `2×2` 四窗格并发监控。

**边界也要说清楚**：如果你绝大部分时间都在电脑前，只是偶尔拿起手机扫一眼进度，直接用桌面工具就完全够用。Kiteon 真正不可替代的场景只有一个——**人离开工位 + 电脑上的编码代理在跑长任务 + 中途需要你快速看 Diff、做审批或补指令**，同时不想为了换桌面工具在手机上装一堆体验割裂的配套 App。

---

## 环境要求与兼容性

| 层级 | 要求 / 当前状态 |
| :--- | :--- |
| **主机守护进程（`@kiteon/daemon`）** | **Node.js 22+**（Windows / macOS / Linux） |
| **原生 ACP 引擎（`--backend acp`）** | 任意标准 stdio ACP CLI（`agy acp` 与内置 `zcode-acp` 实机已验证；内置 10 个官方标准 ACP 预设：`claude-agent-acp`、`codex-acp`、`opencode acp`、`qwen --acp`、`kimi acp`、`qodercli --acp`、`codebuddy --acp`、`iflow --experimental-acp`、`traecli acp serve`、`dsh --profile acp`；含 Windows `.cmd` 安全解包与沙箱化 ACP `fs`） |
| **Paseo 桌面桥接（`--backend paseo`）** | **实机已验证** — 通过官方 Apache-2.0 `@getpaseo/client` 连接本机回环 `ws://127.0.0.1:6767/ws` |
| **OpenCode 服务桥接（`--backend opencode`）** | **官方协议契约已测** — 通过官方 MIT HTTP REST + SSE 接口连接本机 `opencode serve`（`http://127.0.0.1:4096` 或 `https://`，零第三方运行时依赖） |
| **Qwen Code 服务桥接（`--backend qwen`）** | **官方协议契约已测** — 通过阿里官方 Apache-2.0 HTTP REST + 按会话 SSE EventBus（`Last-Event-ID`）连接本机 `qwen serve`（`http://127.0.0.1:4170` 或 `https://`，零第三方运行时依赖） |
| **Orca 桌面桥接（`--backend orca`）** | **官方协议契约已测** — 通过配对式 E2EE v2 WebSocket（`ws://127.0.0.1:6768`，向导/控制台一键连接本机 CLI 直达扫码或手动 `orca://pair` 兜底，零 PTY、零私有文件读取、只读工作区 Git Diff）接入本机 Orca 结构化 `agentSession.*` RPC |
| **多后端聚合（`--backends ...`）** | 单台 `Kiteon Daemon` 可同时挂载多个连接器（如 `--backends paseo,opencode,qwen,orca,acp`），手机扫码一次即可统一掌控 |
| **自部署盲中继（`@kiteon/relay`）** | Cloudflare Workers Durable Objects（免费/付费版通用）或挂载 TLS（`wss://`）的 Docker / Node 22+ |
| **移动端 — Android（`apps/mobile`）** | Flutter 3.x / Android（`arm64-v8a` / `armeabi-v7a` / `x86_64`）；支持 `< 600dp` 单栏与 `>= 600dp` 双栏 |
| **移动端 — iOS（`apps/mobile/ios`）** | 实验性源码树，暂不提供预编译安装包或 App Store 签名分发 |

---

## 积木化模块架构

| 模块 | 职责 |
| :--- | :--- |
| [`packages/protocol`](packages/protocol) | TypeScript 与 Dart 共享的协议契约、Windows/POSIX 路径规范化与 `kiteon-e2ee-v1` 加密原语（零运行时依赖）。 |
| [`packages/adapter-sdk`](packages/adapter-sdk/README.md) | 可复用标准 stdio ACP 服务器 SDK（`StdioAcpServer`、`LineJsonRpcSubprocess`、防符号链接逃逸路径工具、`runAcpConformanceSuite`）。 |
| [`packages/adapters/zcode-acp`](packages/adapters/zcode-acp/README.md) | 封装本机 `zcode app-server` 的独立标准 ACP stdio 适配器，既可用于 Kiteon，也可**零改造接入任意 ACP 编辑器/客户端**（Zed、JetBrains、Paseo、Harnss 等）。 |
| [`packages/daemon`](packages/daemon) | 轻量本机多连接器聚合中枢（`AggregateSessionBackend`、`SwitchableSessionBackend`、`KiteonSessionRouter`、`EventJournal`、E2EE 局域网服务、主动盲中继上行、`127.0.0.1` 控制台与系统托盘）。 |
| [`packages/bridges/paseo`](packages/bridges/paseo/README.md) | 可选、与核心零耦合的 Paseo 桌面桥接后端（`--backend paseo`，实机已验证）。 |
| [`packages/bridges/opencode`](packages/bridges/opencode) | 可选、与核心零耦合、零第三方依赖的 OpenCode Server 桥接后端（`--backend opencode`，官方协议契约已测）。 |
| [`packages/bridges/qwen`](packages/bridges/qwen) | 可选、与核心零耦合、零第三方依赖的 Qwen Code Server 桥接后端（`--backend qwen`，官方协议契约已测）。 |
| [`packages/bridges/orca`](packages/bridges/orca/README.md) | 可选、与核心零耦合的 Orca 桌面桥接后端，走两步配对式 E2EE v2 结构化 RPC（`--backend orca`，官方协议契约已测）。 |
| [`packages/relay`](packages/relay/README.zh-CN.md) | 无状态零知识 E2EE 盲中继，支持 Cloudflare Workers Durable Objects 与 Docker 自部署。 |
| [`apps/mobile/packages/kiteon_client`](apps/mobile/packages/kiteon_client) | 与 UI 彻底解耦的纯 Dart 客户端包，封装 `kiteon-e2ee-v1`、配对 URI、LAN/中继竞速与递增 `seq` 同步。 |
| [`apps/mobile`](apps/mobile) | Flutter 原生移动端（窄屏单栏 / 宽屏双栏、中英双语、纯 Apache-2.0 CameraX + ZXing 本地扫码配对）。 |

---

## 快速开始

### 方式 A — 开箱即用桌面端发行包（推荐，无需克隆代码）

- **Windows 零环境独立版（无需预装 Node.js）**：从 GitHub Release 下载 `kiteon-daemon-1.0.2-win-x64.zip`（内置官方 OpenJS 签名 MIT 许可的 Node.js 22 运行时），解压后直接双击 **`Start Kiteon.bat`**。静默在后台运行（无残留黑框窗口），自动显示系统托盘并打开极简双轨引导页（**AI 助手一键配置** 或 **引导式人工问卷**），扫码连上后可一键开启**桌面快捷方式**与**开机自启**。
- **macOS / Linux / 轻量跨平台便携包（需 Node.js 22+）**：下载 `kiteon-daemon-1.0.2-portable.tar.gz`（或 `kiteon-daemon-1.0.2-portable.zip`），解压后直接启动：
  - **Windows**：双击 `Start Kiteon Daemon.bat`（如需查看终端日志可附加 `--foreground`）
  - **macOS**：双击 `start-kiteon-daemon.command`
  - **Linux / 终端**：运行 `./start-kiteon-daemon.sh`（或 `node bin/kiteon-daemon.mjs`）

启动后会自动拉起本机 E2EE 局域网中枢（`:8765`，公共 Wi-Fi 场景可传 `--local-only` 关闭局域网监听、仅经盲中继通信），打开**仅监听 `127.0.0.1` 的双语引导与管理控制台**（`:8766`，通过一次性高熵令牌换取 `HttpOnly; SameSite=Strict` 会话 Cookie），手机端支持相机扫码、**相册选二维码截图**与剪贴板连接码自动识别，并在高级控制台中提供多后端热切换、3 步个人盲中继向导与实时能力卡片检查，同时在 Windows / macOS 显示零二进制系统托盘（Linux / SSH / CI 自动优雅降级为无头模式，亦可传入 `--no-tray` / `--no-console`）。

### 方式 B — 从源码构建运行

```bash
# 1. 启用仓库内置隐私防线 git hooks
git config core.hooksPath tools/hooks

# 2. 安装依赖、构建、类型检查并运行全部 Node 工作区测试（需 Node 22+）
npm install
npm run build
npm run typecheck
npm run test

# 3. 启动本机 Kiteon Daemon（自动开启 127.0.0.1 控制台与系统托盘；无头环境可加 --no-open --no-tray）
node packages/daemon/dist/src/cli.js --host 0.0.0.0 --port 8765

# 4. 打包跨平台便携包 + Windows 零环境独立包（.zip + .tar.gz + SHA-256）
python tools/build_daemon_bundle.py --win-standalone

# 5. 运行纯 Dart 客户端与 Flutter 移动端分析与测试
(cd apps/mobile/packages/kiteon_client && dart test)
(cd apps/mobile && flutter pub get && flutter analyze && flutter test)

# 6. 一键运行发布前统一质量门禁（隐私防线、许可证审计、Node、便携包烟测、Dart、Flutter）
bash tools/quality_gate.sh
```

---

## 构建与签名 Android APK

```bash
cd apps/mobile
flutter pub get
flutter build apk --split-per-abi
```

出于安全设计，Release 构建**绝不会静默回落到不安全的 debug 签名密钥**。未配置 `apps/mobile/android/key.properties` 时，`flutter build apk --release` 会输出未签名的 Release APK（[`.github/workflows/ci.yml`](.github/workflows/ci.yml) 会持续验证 R8 收缩混淆编译）。

如需使用个人密钥签名，请在本地创建已忽略的 `apps/mobile/android/key.properties`：

| 字段 | 说明 |
| :--- | :--- |
| `storeFile` | Keystore 文件路径（相对路径基于 `apps/mobile/android/app/` 解析） |
| `storePassword` | Keystore 密码 |
| `keyAlias` | 签名密钥别名 |
| `keyPassword` | 签名密钥密码 |

> **切换不同签名包须知**：Android 要求覆盖安装使用同一签名证书（否则报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`）。在自编译包与预编译包之间切换须先卸载旧应用，卸载会清除本机数据（系统云备份默认关闭）。切勿提交 keystore 或 `key.properties`（`.gitignore` 与 `tools/privacy-guard.py` 均会强制拦截）。

### 校验官方发布包（Verifying Downloads）

你不需要盲目“信任”预编译安装包——每一份官方发布产物都可以自行验证：

1. **签名指纹**：所有官方预编译 Android APK 均在维护者本机使用同一把长期正式证书签名（签名密钥永不上传至 CI）：

   ```text
   Certificate SHA-256: 97bf5efe8f162aec92fb4d75a2bdb4ab01038d107faf85315a48072f375cbab0
   ```

2. **校验和（`SHA256SUMS`）**：下载后核对桌面压缩包与 APK 的 `SHA256SUMS` 及证书指纹：

   ```bash
   # macOS / Linux（校验已下载的发布包与 APK）
   sha256sum -c --ignore-missing SHA256SUMS
   apksigner verify --print-certs kiteon-1.0.2-arm64-v8a.apk
   ```

   ```powershell
   # Windows PowerShell（校验当前目录中已下载的发布资产）
   $verified = 0
   Get-Content SHA256SUMS | ForEach-Object {
     $line = $_.Trim()
     if (-not $line) { return }
     $h, $f = $line -split '\s+', 2
     if (-not $f) { return }
     if (Test-Path -LiteralPath $f -PathType Leaf) {
       $actual = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLower()
       if ($actual -eq $h.ToLower()) { "OK    $f"; $verified++ } else { throw "MISMATCH $f" }
     } else {
       "SKIP  $f (当前目录未找到)"
     }
   }
   if ($verified -eq 0) { throw "当前目录未找到 SHA256SUMS 中的任何发布文件。" }
   ```

3. **源码与 CI 溯源**：自 `v1.0.1+` 起的 GitHub Release 均由本仓库对应 tag 提交构建（短 commit SHA 通过 `KITEON_BUILD_SHA` 内嵌于应用「关于」页，APK 的 `versionName` 与发布 SemVer 一致），并由 [`.github/workflows/release-verify.yml`](.github/workflows/release-verify.yml) 在无私钥环境下独立复验（命名白名单、`SHA256SUMS` 1 对 1 匹配、桌面包卫生扫描、APK 零遥测/HMS 扫描以及 `apksigner` 证书指纹锁定；`v1.0.0` 曾因 build-tools 输出格式修复做过 tag 后补正并已由 `v1.0.1` 取代）。维护者本地打包命令：`python tools/build_release_apks.py`。

---

## 后台策略、电量与隐私披露

- **省电后台宽限窗口**：退到后台约 **180 秒**后，Kiteon Mobile 会主动干净断开连接避免持续唤醒射频耗电；宽限窗口内可接收本地权限审批与回合完成提醒，回到前台时自动重连并按 `seq` 增量补帧。
- **零遥测承诺**：零统计 SDK、零崩溃上报、代码内零硬编码开发者服务器。本地扫码使用纯 Apache-2.0 CameraX + ZXing Core。
- **密钥存储与云备份排除**：配对 Ed25519 密钥、应用锁凭据与可选自定义额度 API Key 均存于系统安全存储（`Android Keystore` / `iOS Keychain`），并配置 `android:allowBackup="false"` 与 `data_extraction_rules.xml` 阻止系统云备份导出。
- **本地 SWR 缓存说明**：任务列表与会话首帧缓存以明文 JSON 存于应用私有目录（非 root 设备上其他应用不可读，且不参与云备份），以实现冷启动秒开。
- **锁屏通知内容**：系统默认可能在锁屏展示通知标题/摘要，如需隐藏请在系统通知设置中开启「隐藏敏感通知内容」。

---

## 已知边界与限制

- **专注移动端遥控舱（`apps/desktop` 暂不排期）**：Kiteon 无意取代你现有的桌面 IDE 或代理工作台，原生桌面端仅保留为长期可选项（详见 [ADR 0007](docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md)）。桌面宿主管理通过免源码 `Kiteon Daemon` 便携包、硬化 `127.0.0.1` 浏览器控制台与零二进制系统托盘完成（Windows / macOS，Linux / SSH / CI 自动优雅降级）。
- **iOS 端**当前仅提供实验性源码，尚未发布预编译包或 App Store 签名版本。
- **后台 180 秒省电断连**：超过宽限窗口退入深度休眠后，不再持续推送实时后台通知（直至重新打开应用自动补帧），以换取日常低耗电。
- **不同后端的协议能力边界**：不同桌面端官方协议开放度不同（例如 `--backend paseo` 支持双端实时共生与工作区/Worktree 层级，但仅支持同引擎切模型；`--backend acp` 支持同窗跨引擎接力，但会话独立于闭源桌面 GUI）。完整支持/不支持清单请见 [标准后端接入能力矩阵](docs/backend-capability-matrix.md)。
- **签名隔离**：不同签名密钥构建的 APK 不可直接覆盖安装，切换前须卸载并重新配对。

---

## 项目文档

### 使用指南与治理
- [设计取舍摘要（`docs/decisions.md`）](docs/decisions.md) — 面向用户与贡献者的精炼 `Problem / Decision / Cost` 摘要
- [标准后端接入能力矩阵](docs/backend-capability-matrix.md) — 各连接器详细支持项与验证层级
- [更新日志（CHANGELOG.md）](CHANGELOG.md)
- [安全策略（SECURITY.md）](SECURITY.md)
- [贡献指南（CONTRIBUTING.zh-CN.md）](CONTRIBUTING.zh-CN.md)（[English](CONTRIBUTING.md)）
- [第三方开源组件声明（THIRD-PARTY-NOTICES.md）](THIRD-PARTY-NOTICES.md)
- [零知识盲中继自部署指南](packages/relay/README.zh-CN.md)（[English](packages/relay/README.md)）
- [独立 ACP 适配器开发指南（`@kiteon/adapter-sdk`）](docs/adapter-authoring-guide.md)
- [桌面宿主桥接开发指南（`KiteonSessionBackend`）](docs/bridge-authoring-guide.md)
- [独立 `zcode-acp` 适配器说明](packages/adapters/zcode-acp/README.md)
- [可选 Paseo 桥接指南（`--backend paseo`）](packages/bridges/paseo/README.md)

### 架构决策记录（ADR）
- [测试分层与质量守则](docs/testing-principles.md)
- [ADR 0001 — 架构与积木化模块边界](docs/adr/0001-architecture-and-modular-boundaries.md)
- [ADR 0002 — 宿主技术栈、Wire Protocol v1 与 E2EE 设计](docs/adr/0002-protocol-and-e2ee-design.md)
- [ADR 0003 — 零知识盲中继与多通道竞速设计](docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)
- [ADR 0004 — 回合聚合文档流对话界面与渐进式展开](docs/adr/0004-conversation-turn-flow-and-progressive-disclosure.md)
- [ADR 0005 — 可插拔 Daemon 后端与独立 Paseo 桥接](docs/adr/0005-pluggable-daemon-backend-and-paseo-bridge.md)
- [ADR 0006 — 可选项目/工作区层级与默认折叠 Tab 切换器](docs/adr/0006-optional-workspace-hierarchy-and-tab-switcher.md)
- [ADR 0007 — 通用移动端遥控舱定位、桌面 Daemon 中枢与标准能力契约](docs/adr/0007-universal-mobile-cockpit-and-capability-contract.md)
- [ADR 0008 — 单 Daemon 多后端聚合架构](docs/adr/0008-single-daemon-multi-backend-aggregation.md)
- [ADR 0009 — 宽屏与折叠屏展开态工作台及多窗格模式](docs/adr/0009-large-screen-foldable-cockpit-and-multi-pane.md)
- [ADR 0010 — 官方入口界定与数据源中立原则](docs/adr/0010-official-entry-points-and-data-source-neutrality.md)

---

## 维护说明

本项目由单人维护者按尽力而为（best effort）方式持续迭代。提交问题或需求前建议先查 [docs/decisions.md](docs/decisions.md) 与 [已知边界与限制](#已知边界与限制)——许多行为是有意的设计取舍而非缺陷；欢迎随时通过 GitHub Issue 反馈问题或建议（中英文均可）。

---

## 开源协议

本项目采用 [Apache License 2.0](LICENSE) 开源许可。第三方边界声明与完整开源组件清单请参阅 [NOTICE](NOTICE) 与 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。
