<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/kiteon-wordmark-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/kiteon-wordmark-light.svg" />
    <img alt="Kiteon" src="assets/brand/kiteon-wordmark-light.svg" height="44" />
  </picture>
</h1>

[English](README.md) | 简体中文

> **当前状态**：积极研发中 — **Phase 4 已完成**（`kiteon-e2ee-v1` 端到端加密协议、轻量本机 ACP Daemon、可复用 `adapter-sdk` 与独立 `zcode-acp` 适配器、同窗跨引擎接力、Node/Docker 与 Cloudflare Workers Durable Objects 零知识盲中继，以及支持局域网/中继竞速的 Flutter 原生移动端）。下一阶段：**Phase 5**（公开发布文档、治理清单与综合质量门禁）。

**Kiteon** 是一个开源、本地优先（Local-First）、零遥测的跨端 AI 编码代理控制端，基于开放标准 **ACP（Agent Client Protocol）** 构建。

本机运行的统一 **Kiteon Daemon** 负责托管各家本地 ACP 编码代理并持久化递增事件流；**Kiteon Mobile**（Flutter 原生，支持窄屏单栏与宽屏双栏双形态）经应用层**端到端加密（E2EE）**直连局域网或经用户自部署的零知识盲中继连接 Daemon，实现桌面级实时流式交互、零厂商绑定与零开发者公共服务器。

---

## 核心设计理念

- **100% 正门合规接入**：只对接官方公开 CLI / ACP 标准入口（如 `agy acp`、`opencode acp`、`codex-acp`、`claude-agent-acp`）以及为非原生 ACP 引擎构建的独立本地 stdio 适配器；绝不逆向私有协议，不打包闭源二进制或遥测 SDK，不接触或代管用户凭证。
- **积木化模块设计**：
  - [`packages/adapter-sdk`](packages/adapter-sdk) 与 [`packages/adapters/zcode-acp`](packages/adapters/zcode-acp/README.md)：独立可执行的标准 ACP stdio 适配器，不仅服务 Kiteon，还可**零改造直接插进任何支持 ACP 的编辑器或客户端**（如 Zed、JetBrains、Paseo、Harnss 等）。
  - [`packages/protocol`](packages/protocol)：TypeScript 与 Dart 共享的协议契约与 E2EE 信封定义（零运行时依赖）。
  - [`packages/daemon`](packages/daemon)：轻量本机守护进程，负责引擎生命周期、递增 `seq` 事件落盘、多端广播、权限审批仲裁、主动中继上行以及同窗跨引擎接力（`1 Thread : N ACP Sessions`）。
  - [`packages/relay`](packages/relay/README.md)：无状态零知识 E2EE 盲中继，支持部署到个人 Cloudflare Workers Durable Objects 账号或 Docker 容器自建。
  - [`apps/mobile/packages/kiteon_client`](apps/mobile/packages/kiteon_client)：与 UI 彻底解耦的纯 Dart 连接与状态流包，封装 E2EE、LAN/中继竞速与 `seq` 增量补帧。
- **零开发者服务器 + 强制全通道 E2EE**：代码内零开发者后端域名、零遥测埋点；自由选用局域网直连或个人 Cloudflare Workers / Docker `wss://` 零知识盲中继。
- **移动端省电与秒开体验**：本地 SWR 首帧秒显、断线按递增 `seq` 增量补帧、在家 Wi-Fi 下 LAN 与中继并发竞速、系统切网事件主动重建，以及退后台短窗口保活后深度休眠。

---

## 快速开始（开发环境）

```bash
# 1. 启用仓库内置隐私防线 git hooks
git config core.hooksPath tools/hooks

# 2. 安装依赖、构建、类型检查并运行全部 Node 测试（需 Node 22+）
npm install
npm run build
npm run typecheck
npm run test

# 3. 启动本机 Kiteon Daemon（可选附加 --relay wss://<你的中继> --relay-token <令牌>）
node packages/daemon/dist/cli.js --host 0.0.0.0 --port 8765

# 4. 运行纯 Dart 客户端与 Flutter 移动端测试
cd apps/mobile/packages/kiteon_client && dart test
cd ../.. && flutter pub get && flutter analyze && flutter test
```

---

## 项目文档

- [立项蓝图与创始规则](docs/INCEPTION.md)
- [分阶段开发计划与验收口径](docs/PROJECT_PLAN.md)
- [Gate 0 协议实测验证报告](docs/gate0-protocol-verification.md)
- [ADR 0001 — 架构与积木化模块边界](docs/adr/0001-architecture-and-modular-boundaries.md)
- [ADR 0002 — 宿主技术栈、Wire Protocol v1 与 E2EE 设计](docs/adr/0002-protocol-and-e2ee-design.md)
- [ADR 0003 — 零知识盲中继与多通道竞速设计](docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)
- [测试分层与质量守则](docs/testing-principles.md)
- [零知识盲中继自部署指南](packages/relay/README.md)
- [独立 `zcode-acp` 适配器使用说明](packages/adapters/zcode-acp/README.md)
- [Phase 1 阶段复盘](docs/retro/phase-1-retro.md)
- [Phase 2 阶段复盘](docs/retro/phase-2-retro.md)
- [Phase 4 阶段复盘](docs/retro/phase-4-retro.md)

---

## 开源协议

本项目采用 [Apache License 2.0](LICENSE) 开源许可。第三方边界声明请参阅 [NOTICE](NOTICE)。
