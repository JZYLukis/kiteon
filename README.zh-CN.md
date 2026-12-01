<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/kiteon-wordmark-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/kiteon-wordmark-light.svg" />
    <img alt="Kiteon" src="assets/brand/kiteon-wordmark-light.svg" height="44" />
  </picture>
</h1>

[English](README.md) | 简体中文

> **当前状态**：**Phase 5 公开发布就绪** — 品牌视觉体系、中英双语文档、安全与贡献治理文件、全栈第三方许可证审计（`174` 个依赖零 GPL/AGPL）以及统一质量门禁 `tools/quality_gate.sh` 均已就绪并通过验证，等待维护者按 [v1.0.0 发布核对清单](docs/release-checklist-v1.0.md) 人工签字确认后对外发布。

**Kiteon** 是一个开源（Apache-2.0）、本地优先（Local-First）、零遥测的跨端 AI 编码代理控制端，基于开放标准 **ACP（Agent Client Protocol）** 构建。

本机运行的轻量 **Kiteon Daemon** 负责托管本地 ACP 编码代理（或通过 `--backend paseo` 桥接本机已运行的 **Paseo** 桌面守护进程）并持久化严格递增的事件流；**Kiteon Mobile**（Flutter 原生，支持 `< 600dp` 窄屏单栏与 `>= 600dp` 宽屏双栏）经强制应用层**端到端加密（`kiteon-e2ee-v1`）**直连局域网或经你自部署的零知识盲中继连接 Daemon，实现桌面级实时流式体验、零厂商绑定与零开发者服务器。

---

## 核心特性

- **100% 正门合规接入**：仅对接官方公开 CLI / ACP 标准入口（`agy acp`、`zcode-acp` 以及可选的官方 SDK 桥接 `@kiteon/bridge-paseo`）；绝不逆向私有协议，不打包闭源二进制，零遥测埋点。
- **强制应用层端到端加密（`kiteon-e2ee-v1`）**：固定 Ed25519 主机身份公钥 + 临时 X25519 密钥协商 + HKDF-SHA256 + AES-256-GCM 递增 nonce 认证加密。配对令牌仅通过握手摘要 HMAC 证明，绝不明文上行。
- **零开发者服务器的远程连接（`@kiteon/relay`）**：支持一键部署到个人 **Cloudflare Workers Durable Objects**（免费/付费版通用）或自建 **Docker** 容器。移动端采用局域网 `400 ms` 抢跑 + 盲中继竞速，在家秒走局域网、出门自动切至零知识中继，中继链路零明文泄露。
- **同窗跨引擎接力（`1 Thread : N ACP Sessions`）**：在同一会话时间线内无缝切换底层编码代理（如引擎 A 方案规划 → 引擎 B 编码实现 → 引擎 A 最终复核），自动注入高信噪比交接上下文。
- **日常主力级原生移动端体验**：
  - 浅色优先克制质感视觉基线，WCAG AA 青绿色品牌强调色（`#0F766E` / `#14B8A6`）并随系统自适应深色模式，全量中英双语界面。
  - 按回合聚合的文档流对话视图、可折叠思考与工具卡片、内联/全屏 Diff 查看器、代码高亮 Markdown、会话内搜索、草稿持久化、离线发送队列、图片附件与用量速览。
  - 面向支持工作区层级的后端（如 `--backend paseo`）按能力协商启用 `项目 → 工作区 → 标签页` 导航与默认折叠的页头 Tab 切换器。
  - 本地 SWR 首帧秒显、`seq` 增量补帧、Android 原生切网事件主动恢复、应用锁（`FLAG_SECURE` / 隐私遮罩）与系统云备份排除。

---

## 积木化模块架构

| 模块 | 职责 |
| :--- | :--- |
| [`packages/protocol`](packages/protocol) | TypeScript 与 Dart 共享的协议契约、Windows/POSIX 路径规范化与 `kiteon-e2ee-v1` 加密原语（零运行时依赖）。 |
| [`packages/adapter-sdk`](packages/adapter-sdk/README.md) | 可复用标准 stdio ACP 服务器 SDK（`StdioAcpServer`、`LineJsonRpcSubprocess`、防符号链接逃逸路径工具、`runAcpConformanceSuite`）。 |
| [`packages/adapters/zcode-acp`](packages/adapters/zcode-acp/README.md) | 封装本机 `zcode app-server` 的独立标准 ACP stdio 适配器，既可用于 Kiteon，也可**零改造接入任意 ACP 编辑器/客户端**（Zed、JetBrains、Paseo、Harnss 等）。 |
| [`packages/daemon`](packages/daemon) | 轻量本机守护进程（`KiteonSessionRouter`、`EventJournal`、E2EE 局域网服务、主动盲中继上行、同窗跨引擎接力）。 |
| [`packages/bridges/paseo`](packages/bridges/paseo/README.md) | 可选、与核心零耦合的 Paseo 桌面桥接后端（`--backend paseo`）。 |
| [`packages/relay`](packages/relay/README.zh-CN.md) | 无状态零知识 E2EE 盲中继，支持 Cloudflare Workers Durable Objects 与 Docker 自部署。 |
| [`apps/mobile/packages/kiteon_client`](apps/mobile/packages/kiteon_client) | 与 UI 彻底解耦的纯 Dart 客户端包，封装 `kiteon-e2ee-v1`、配对 URI、LAN/中继竞速与递增 `seq` 同步。 |
| [`apps/mobile`](apps/mobile) | Flutter 原生移动端（窄屏单栏 / 宽屏双栏、中英双语、纯 Apache-2.0 CameraX + ZXing 本地扫码配对）。 |

---

## 快速开始

```bash
# 1. 启用仓库内置隐私防线 git hooks
git config core.hooksPath tools/hooks

# 2. 安装依赖、构建、类型检查并运行全部 Node 工作区测试（需 Node 22+）
npm install
npm run build
npm run typecheck
npm run test

# 3. 启动本机 Kiteon Daemon（可选 --relay wss://<你的中继> 开启公网远程访问，
#    或 --backend paseo 桥接本机 Paseo 桌面端）
node packages/daemon/dist/src/cli.js --host 0.0.0.0 --port 8765

# 4. 运行纯 Dart 客户端与 Flutter 移动端分析与测试
(cd apps/mobile/packages/kiteon_client && dart test)
(cd apps/mobile && flutter pub get && flutter analyze && flutter test)

# 5. 一键运行发布前统一质量门禁（隐私防线、许可证审计、Node、Dart、Flutter）
bash tools/quality_gate.sh
```

---

## 项目文档

### 使用指南与开源治理
- [安全策略（SECURITY.md）](SECURITY.md)
- [贡献指南（CONTRIBUTING.md）](CONTRIBUTING.md)
- [第三方开源组件声明（THIRD-PARTY-NOTICES.md）](THIRD-PARTY-NOTICES.md)
- [零知识盲中继自部署指南](packages/relay/README.zh-CN.md)（[English](packages/relay/README.md)）
- [独立 ACP 适配器开发指南（`@kiteon/adapter-sdk`）](docs/adapter-authoring-guide.md)
- [独立 `zcode-acp` 适配器说明](packages/adapters/zcode-acp/README.md)
- [可选 Paseo 桥接指南（`--backend paseo`）](packages/bridges/paseo/README.md)
- [v1.0.0 公开发布人工核对清单](docs/release-checklist-v1.0.md)

### 架构设计、路线图与阶段复盘
- [立项蓝图与创始规则](docs/INCEPTION.md)
- [分阶段开发计划与验收口径](docs/PROJECT_PLAN.md)
- [测试分层与质量守则](docs/testing-principles.md)
- [Gate 0 协议实测验证报告](docs/gate0-protocol-verification.md)
- [ADR 0001 — 架构与积木化模块边界](docs/adr/0001-architecture-and-modular-boundaries.md)
- [ADR 0002 — 宿主技术栈、Wire Protocol v1 与 E2EE 设计](docs/adr/0002-protocol-and-e2ee-design.md)
- [ADR 0003 — 零知识盲中继与多通道竞速设计](docs/adr/0003-zero-knowledge-blind-relay-and-transport-racing.md)
- [ADR 0004 — 回合聚合文档流对话界面与渐进式展开](docs/adr/0004-conversation-turn-flow-and-progressive-disclosure.md)
- [ADR 0005 — 可插拔 Daemon 后端与独立 Paseo 桥接](docs/adr/0005-pluggable-daemon-backend-and-paseo-bridge.md)
- [ADR 0006 — 可选项目/工作区层级与默认折叠 Tab 切换器](docs/adr/0006-optional-workspace-hierarchy-and-tab-switcher.md)
- 阶段复盘：[Phase 1](docs/retro/phase-1-retro.md) · [Phase 2](docs/retro/phase-2-retro.md) · [Phase 4](docs/retro/phase-4-retro.md) · [Phase 5](docs/retro/phase-5-retro.md)

---

## 开源协议

本项目采用 [Apache License 2.0](LICENSE) 开源许可。第三方边界声明与完整开源组件清单请参阅 [NOTICE](NOTICE) 与 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。
