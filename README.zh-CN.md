# Kiteon

[English](README.md) | 简体中文

> **当前状态**：积极研发中 — Phase 0–2 已完成（E2EE 协议契约、轻量本机 ACP Daemon、纯 Dart 客户端与日常可用的 Flutter 原生移动端），即将进入 Phase 3（积木化 `adapter-sdk`、独立 `zcode-acp`、同窗跨引擎接力与桌面端）。

**Kiteon** 是一个开源、本地优先（Local-First）、零遥测的跨端 AI 编码代理控制端，基于开放标准 **ACP（Agent Client Protocol）** 构建。

本机运行的统一 **Kiteon Daemon** 负责托管各家本地 ACP 编码代理并持久化递增事件流；**Kiteon Mobile**（Flutter 原生，支持窄屏单栏与宽屏双栏双形态）与 **Kiteon Desktop** 经应用层**端到端加密（E2EE）**连接同一 Daemon，实现过程与结果 100% 同步、桌面级流式交互、零厂商绑定与零开发者公共中继服务器。

---

## 核心设计理念

- **100% 正门合规接入**：只对接官方公开 CLI / ACP 标准入口（如 `agy acp`、`opencode acp`、`codex-acp`、`claude-agent-acp`）以及为非原生 ACP 引擎构建的独立本地 stdio 适配器；绝不逆向私有协议，不打包闭源二进制，不接触或代管用户凭证。
- **积木化模块设计**：
  - `packages/adapter-sdk` 与 `packages/adapters/*`：独立可执行的标准 ACP stdio 适配器（首块落地 `zcode-acp`），不仅服务 Kiteon，还可**零改造直接插进任何支持 ACP 的编辑器或客户端**（如 Zed、JetBrains、Paseo、Harnss 等）。
  - `packages/protocol`：TypeScript 与 Dart 共享的协议契约与 E2EE 信封定义。
  - `packages/daemon`：轻量本机守护进程，负责引擎生命周期、递增 `seq` 事件落盘、多端广播、权限审批仲裁以及同窗跨引擎接力（`1 Thread : N ACP Sessions`）。
  - `packages/relay`：约 200 行无状态 E2EE 盲中继，支持一键部署到个人 Cloudflare Workers 账号或一行 Docker 自建。
  - `apps/mobile/packages/kiteon_client`：与 UI 彻底解耦的纯 Dart 连接与状态流包，便于复用与自动化测试。
- **零开发者服务器 + 强制全通道 E2EE**：代码内零开发者后端域名、零遥测埋点；自由选用局域网直连、一键个人 Cloudflare Workers 中继、私有 Docker / 自定义 `wss://` 隧道，以及（v1.1 可选）内嵌用户态 `tsnet`。
- **移动端省电与秒开体验**：本地 SWR 首帧秒显、断线按递增 `seq` 增量补帧、在家 Wi-Fi 下 LAN 与远程通道并发竞速、切网主动重建，以及退后台短窗口保活后深度休眠。

---

## 项目文档

- [立项蓝图与创始规则](docs/INCEPTION.md)
- [分阶段开发计划与验收口径](docs/PROJECT_PLAN.md)
- [Gate 0 协议实测验证报告](docs/gate0-protocol-verification.md)
- [ADR 0001 — 架构与积木化模块边界](docs/adr/0001-architecture-and-modular-boundaries.md)
- [ADR 0002 — 宿主技术栈、Wire Protocol v1 与 E2EE 设计](docs/adr/0002-protocol-and-e2ee-design.md)
- [测试分层与质量守则](docs/testing-principles.md)
- [Phase 1 阶段复盘](docs/retro/phase-1-retro.md)
- [Phase 2 阶段复盘](docs/retro/phase-2-retro.md)

---

## 开源协议

本项目采用 [Apache License 2.0](LICENSE) 开源许可。第三方边界声明请参阅 [NOTICE](NOTICE)。
