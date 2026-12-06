# Kiteon 立项蓝图与创始开发规则

> **历史背景说明**：本文档整理自 2026-11-26 项目立项前期调研与讨论，采用自包含写法且遵循**公开面中性口径**（不含任何本机路径、设备型号、序列号或个人环境信息）。
> 后续架构演进中，`apps/desktop`（桌面工作台）已依据 [ADR 0007](adr/0007-universal-mobile-cockpit-and-capability-contract.md) 明确暂不排期；不同接入后端在「桌面端实时共生（Live Desktop Continuity）」与「本地无头托管（Headless Local Host）」之间的能力分级以 [docs/backend-capability-matrix.md](backend-capability-matrix.md) 为准；原约 200 行极简中继原型也已在 Cloudflare Workers DO 与 Node 双端硬化至约 2,200 行并采用引导式自部署（[ADR 0003](adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)）。
> 创始开发规则已同步提炼至项目根目录的 [AGENTS.md](../AGENTS.md)；Gate 0 实测结论与 Gate 1 架构拍板详见 [gate0-protocol-verification.md](gate0-protocol-verification.md) 与 [ADR 0001](adr/0001-architecture-and-modular-boundaries.md)。

---

## 一、项目定位与品牌定调

### 1.1 一句话定位
**Kiteon** 是一个开源、本地优先（Local-First）、零遥测的跨端 AI 编码代理控制端，基于开放标准 **ACP（Agent Client Protocol）**，在桌面端与原生移动端（Flutter）之间提供**过程与结果 100% 同步、零断裂、桌面级流式交互**的开发体验。

### 1.2 命名与形态规范
- **统一主品牌名**：**`Kiteon`**（不采用驼峰写法 `KiteOn`；Logo 可视需要用全小写 `kiteon`）
  - 意象源自 `Kite`（风筝：远端电脑上的 Agent 在高处执行，控制线始终攥在自己手里）+ `on`（Always-on 守护进程在线感），兼具全平台独立品牌气质，避免协议名绑定。
  - 查重现状：在 GitHub、AI 编码工具与开发生态中 **0 同业重名**。若未来正式商业化或上架应用商店，须在发布前于 CNIPA / USPTO / EUIPO 核查第 9 类与第 42 类商标。
- **App 图标与对外显示名**：桌面端与手机端统一显示为 **`Kiteon`**，传递双端一体化心智，避免移动端图标文案截断。
- **技术文档、下载页与仓库子模块区分**：
  - 桌面端：`Kiteon Desktop`
  - 手机端：`Kiteon Mobile`
  - 后台守护进程 / CLI：`Kiteon Daemon`（命令名 `kiteon`）
  - 可自部署私有中继：`kiteon-relay`

### 1.3 开源协议与法律边界
- **项目许可证**：**Apache-2.0**
  - 选择理由：兼具宽松商用自由度（无 GPL 传染性）、**明确专利授权与防专利碰瓷反制条款**，以及**明确商标不授权声明**（防止第三方以原品牌名冒充官方）。
- **依赖协议红线**：仅引入 **MIT / Apache-2.0 / BSD / ISC** 等宽松兼容依赖；禁止混入 **GPL / AGPL** 强传染协议代码。
- **第三方边界声明**：Kiteon 只通过官方入口连接各编码代理（官方 CLI / ACP 命令与官方开源协议），不打包分发任何厂商闭源二进制，不接触或代管用户账号 OAuth 凭证，不绕过任何厂商的访问控制或计费校验。用户自行安装的宿主、插件和自定义命令如何取得数据，由用户自行评估（见 [docs/decisions.md](decisions.md) 第 16 条与 [ADR 0010](adr/0010-official-entry-points-and-data-source-neutrality.md)）。

---

## 二、核心技术调研结论

### 2.1 为何选择标准 ACP，而非直连闭源桌面窗口
1. **合规与维护边界**：闭源桌面 App 与 IDE 内置聊天侧栏均无面向第三方原生客户端公开的远程协议；逆向私有协议或注入宿主进程违反服务条款且维护脆性极高，**明令禁止**。
2. **多端隔离事实**：不同桌面/IDE/CLI 客户端的对话目录彼此隔离，官方无原生跨端对话同步开关。
3. **破局关键**：**凡是由统一本地 Daemon 经标准 ACP 发起的会话，桌面前端与手机原生前端连接同一 Daemon，天然实现过程 + 结果 100% 实时热同步、零断裂。**

### 2.2 主要 Agent 引擎接入实况
- **Antigravity（Gemini 订阅）**：
  - 官方 CLI 内置标准 **`agy acp`**（JSON-RPC over stdio），复用本机正版 `agy` 登录凭证与既有订阅配额。
  - 核心编码能力、工具调用、思考流（`agent_thought_chunk`）、正文流（`agent_message_chunk`）、代码 Diff、实时权限审批（`session/request_permission`）、模型/思考强度/模式切换与历史加载均经 Gate 0 实测通过。
- **GLM Coding Plan（GLM-5.4）及其他非原生 ACP 引擎**：
  - 两条合规接入路径：
    1. **独立本地 ACP 适配器**：基于官方 `zcode app-server`（stdio）封装独立的标准 ACP 进程（`packages/adapters/zcode-acp`），保留原生调优同时对外完全兼容 ACP 生态；
    2. **原生 ACP 直连**：通过官方支持 Coding Plan 的 `opencode acp` 或 `claude-agent-acp` 等直接接入。
- **其他兼容引擎**：天然支持平滑扩展 `codex-acp`、`claude-agent-acp`、`opencode acp` 等任意 ACP 兼容代理。

### 2.3 开源生态参考评估（截至 2026-11）
| 项目 | 协议 / 架构 | 评估结论 | 在 Kiteon 路线中的角色 |
| :--- | :--- | :--- | :--- |
| **Paseo** (`getpaseo/paseo`) | Apache-2.0 · Electron + Expo + 独立 Daemon | 零遥测、本地优先、Curve25519+XSalsa20-Poly1305 真 E2EE 中继（支持自建 `paseo-relay`）、内置跨模型交接 | 架构与桌面体验参考 |
| **Harnss** (`OpenSource03/harnss`) | MIT · Electron + React + TS | 代码轻净、纯编码向（Monaco + Xterm + Git + 内置浏览器 + `@agentclientprotocol/sdk`），无远程服务层 | Phase 3 桌面端轻量参考 / 可选底座 |
| **T3 Code** (`pingdotgg/t3code`) | MIT · Electron + 本地 Server | 桌面 UI 完成度高，但存在默认遥测等隐私争议 | 不作为默认底座 |
| **AionUi** (`iOfficeAI/AionUi`) | Apache-2.0 · Electron + Rust | 偏重型全能办公 + 多 IM 平台，与纯编码定位不符 | 排除 |
| **Ferngeist / acp-ui / ccpocket** | 移动端 & 全平台 ACP 客户端 | 分别提供扫码配对网关、ACP JSON-RPC 流量监控器、移动端交互参考 | 协议调试与竞品体验参考（仅鉴思路，代码禁照抄） |

---

## 三、总体系统架构与核心设计

```mermaid
flowchart TD
    subgraph Engines["本地引擎层 (官方正门, 走各自合法订阅)"]
        A["agy acp (原生标准 ACP)"]
        Z["packages/adapters/zcode-acp (独立 stdio ACP 积木)"]
        O["其他 ACP Agent (Codex / Claude Code / OpenCode)"]
    end

    subgraph Host["本机 Kiteon Daemon (后台守护进程)"]
        M["ACP 进程托管 & 事件流持久化 (递增 seq)"]
        S["同窗多段缝合 (1 Thread : N ACP Sessions)"]
        R["多端广播 & 权限审批仲裁"]
    end

    subgraph Net["BYO-Transport 传输层 (全通道应用层 E2EE)"]
        T1["LAN 局域网直连"]
        T2["内嵌用户态 tsnet (v1.1 可选)"]
        T3["一键个人 Cloudflare Workers 中继"]
        T4["一行 Docker 私有中继 / 自带 WSS 隧道"]
    end

    subgraph Clients["统一原生前端 (双端零断裂)"]
        D["Kiteon Desktop (Phase 3 桌面工作台)"]
        P["Kiteon Mobile (Flutter 原生, 双形态响应式)"]
    end

    A --> M
    Z --> M
    O --> M
    M --> S
    S --> R
    R --> T1
    R --> T2
    R --> T3
    R --> T4
    T1 --> D
    T1 --> P
    T2 --> P
    T3 --> P
    T4 --> P
```

### 3.1 同窗跨引擎无缝接力
- **数据模型解耦**：用户看到的 1 条对话（`Thread`）与底层 `ACP Session` 为 **1 对多** 关系。
- **阶段切换接力**：在同一对话框内按阶段切换引擎时，Daemon 自动在同一工作区拉起目标 ACP 引擎，注入精简高密度交接上下文（最新 Plan + 关键决策摘要 + 当前 `git diff` + 前序完整日志引用），并在时间线渲染轻量分割标签。

### 3.2 零开发者服务器 & 四档全自控联机方案
开发者不运营公共中继服务器（账单恒为 0、无转发合规风险、代码内硬编码开发者后端域名数量 = **0**），并在**应用层强制统一端到端加密（E2EE）**，确保密文离开本机后任何中继/隧道节点均不可解密。

| 档位 | 传输方式 | 适用场景 | 研发优先级 |
| :--- | :--- | :--- | :---: |
| **1. 局域网直连** | 同 Wi-Fi 直连 `ws://`（含 E2EE） | 零配置开箱体验 & 在家 20ms 竞速优先通道 | **v1.0 必做** |
| **2. 一键个人云中继** | 约 200 行 E2EE 盲中继 + `Deploy to Cloudflare` | 无 VPS 用户 1 分钟部署到个人免费 CF 账号 | **v1.0 必做** |
| **3. 私有 Docker / 自带隧道** | 同款中继提供轻量 Docker 镜像 + 自定义 `wss://` | 追求低延迟且不占手机 VPN 的自有 VPS 用户 | **v1.0 必做** |
| **4. App 内嵌用户态 `tsnet`** | Go `tsnet` 用户态网络栈（不申请系统 `VpnService`） | 零服务器费用 + 不顶掉手机现有 VPN 的极客通道 | **v1.1 可选插件** |

### 3.3 移动端省电与秒开体验约束
- **电量红线**：绝不无节制在后台发高频心跳钉死蜂窝射频。退后台短窗口（如 60–90 秒内）保持热态，超时后自动断长连进入深度休眠；审批/完成唤醒优先走轻量通知通道。
- **体感秒开组合**：
  1. 在家 Wi-Fi 下 **LAN 与远程通道并发竞速**（谁先通走谁）；
  2. **SWR 本地缓存首帧秒显**，重连后按递增 `seq` 增量补帧；
  3. 网络切换（Wi-Fi ↔ 蜂窝）由平台网络回调主动通知传输层重建连接，杜绝假死。

---

## 四、仓库与迁移策略（路线 A）

采用 **路线 A（干净新仓、先私后公）**：
1. **全新干净历史起步**：初始化全新的独立仓库 `kiteon`，不沿用任何旧项目的 git 历史。
2. **首日即按开源标准建设**：根目录首日落位 `LICENSE`（Apache-2.0）、`NOTICE`、`.gitignore`、`AGENTS.md` 以及通用正则 + 外置本地词表的 `privacy-guard.py` 预提交钩子。
3. **纯端侧移动端体验标准**：采用成熟的纯端侧 Flutter 交互模式（双向懒加载防跳滚动、草稿持久化、会话内搜索、截图标注、宽窄屏双形态响应式架构等），底层传输与状态机全部按 Kiteon 新协议从零实现，确保零历史耦合与零外部痕迹。
4. **一键开源**：待核心闭环成型并经全面质量与隐私终检、人工确认后，直接切换为 Public 公开。

---

## 五、创始开发规则

完整的 8 条创始开发规则已维护于根目录 [AGENTS.md](../AGENTS.md)（唯一自举真相源，避免双份漂移）。

---

## 六、立项前验证门状态

- [x] **Gate 0｜协议实测与桌面候选核查**（详见 [gate0-protocol-verification.md](gate0-protocol-verification.md)）
- [x] **Gate 1｜拍板 Daemon、桌面端与积木化边界**（详见 [ADR 0001](adr/0001-architecture-and-modular-boundaries.md)）
- [ ] **Gate 2｜内嵌 `tsnet` 真机实测**（后置至 v1.1 前置门，不阻塞 v1.0 主线）
- [x] **Gate 3｜路线 A 正式建仓初始化**（Commit #1 黄金基线）
