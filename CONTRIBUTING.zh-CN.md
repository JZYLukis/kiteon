# 参与贡献（Contributing to Kiteon）

[English](CONTRIBUTING.md) | **简体中文**

欢迎参与 **Kiteon** 开源共建！Issue 与 Pull Request 均支持中文或英文。

## 动手写代码之前（协作边界与预期）

所有实质性贡献都从 **Issue** 开始：先确认问题、对齐方向，再写代码，避免白费功夫。

- **先查有意取舍**：提 Bug 或改交互前请先看 [docs/decisions.md](docs/decisions.md) 与 README 的「已知边界与限制」，部分约束属于有意取舍。
- **既有交互与视觉设计**：现有界面风格与交互流调整在 Issue 中讨论拍板，不直接接收未经确认的设计改动 PR。
- **欢迎范围**：已在 Issue 中确认的 Bug 修复、自包含新功能、独立 ACP 适配器或桌面宿主桥接均欢迎提 PR；未经确认的大范围重构或功能 PR 可能不经评审直接关闭。
- **单人尽力而为维护**：Issue 代表问题或需求记录，不构成对特定修复时间或版本的承诺。

---

## 1. 环境要求

- **Node.js 22+** 与 **npm**（工作区：`protocol`、`adapter-sdk`、`adapters/zcode-acp`、`bridges/paseo`、`bridges/opencode`、`bridges/qwen`、`relay`、`daemon`）
- **Python 3.10+**（运行 `tools/privacy-guard.py` 与 `tools/license-audit.py`）
- **Dart 3.5+ / Flutter 3.x**（构建和测试 `apps/mobile` 与 `apps/mobile/packages/kiteon_client`）
- **Git**（需启用仓库内置 hooks）

---

## 2. 首次克隆配置

```bash
# 1. 启用仓库内置隐私防线 git hooks（必须）
git config core.hooksPath tools/hooks

# 2. 为本仓库配置隐私保护 GitHub noreply 邮箱
git config user.email "<id>+<username>@users.noreply.github.com"

# 3. 安装 Node 依赖并构建所有工作区
npm install
npm run build

# 4. 拉取 Dart / Flutter 依赖（如需修改移动端或 kiteon_client）
(cd apps/mobile/packages/kiteon_client && dart pub get)
(cd apps/mobile && flutter pub get)

# 5. 运行统一质量门禁
bash tools/quality_gate.sh
```

> **关于隐私防线（`privacy-guard`）**：切勿在已追踪文件中硬编码个人邮箱、用户名、主机名、本地绝对路径或密钥。如需追加本机专属拦截词，可将 `.privacy-local-patterns.example` 复制为 `.privacy-local-patterns.txt`（已加入 `.gitignore`）。

---

## 3. 核心工程准则

### 合规、许可协议与零遥测
- **仅限宽松开源协议**：仅允许引入与 Apache-2.0 兼容的宽松协议依赖（**MIT**、**Apache-2.0**、**BSD-2/3-Clause**、**ISC**、**0BSD**、**Unlicense**、**CC0-1.0**）；严禁引入任何会传播传染性的 **GPL / AGPL / LGPL** 依赖（除 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) 第 4 节中明确审计并固定的两项非传染性例外）。任何新增依赖必须通过 `python tools/license-audit.py` 审计，并同步登记到 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。
- **仅对接官方公开入口**：只连接官方公开 CLI / ACP 标准入口或独立开源适配器；绝不逆向私有协议，不植入任何遥测 SDK。
- **公开中立表达**：代码、注释、测试名、ADR、提交信息与文档中不得出现个人设备型号、真实用户名、主机名、设备序列号、本机绝对路径，也不得混入内部模型名或特定开发工具审查黑话。

### 积木化架构与 ADR
- 保持 [docs/decisions.md](docs/decisions.md) 及 [ADR 0001](docs/adr/0001-architecture-and-modular-boundaries.md) 至 [ADR 0009](docs/adr/0009-large-screen-foldable-cockpit-and-multi-pane.md) 确立的模块边界：
  - `packages/protocol`：零运行时依赖；TypeScript 与 Dart（`apps/mobile/packages/kiteon_client`）保持线级一致，并以共享黄金测试向量校验。
  - `packages/adapter-sdk` 与 `packages/adapters/*`：独立标准 stdio ACP 适配器，可在 Kiteon 之外独立运行。
  - `packages/bridges/*`：可选桥接模块，与 `@kiteon/daemon` 核心零耦合。
- 涉及架构取舍或安全边界的变更请新增编号 `docs/adr/NNNN-*.md` 记录决策。

### 移动端视觉与双形态基线
- **浅色优先基线**：克制单色骨架、清晰物理层级与单一青绿色品牌强调色（浅色 `#0F766E` / 深色 `#14B8A6` & `#2DD4BF`），对比度由 `apps/mobile/test/theme_freeze_test.dart` 自动化校验。
- **响应式断点（`600dp`）**：所有用户可见 UI 变更须同时覆盖窄屏单栏（`< 600dp`）与宽屏双栏（`>= 600dp`），并补齐中英双语（`en` / `zh-CN`）文案。

### 测试纪律（详见 [docs/testing-principles.md](docs/testing-principles.md)）
- **缺陷红绿回归**：每个 Bug 修复必须附带修前失败、修后通过的行为回归测试。
- **同类横向排查**：在一处修复某类缺陷时，同步排查同模块/全仓库的兄弟调用点。
- **确定性断言优先**：优先通过单元测试、协议契约测试与合成数据 Widget 测试验证状态机，避免仅靠肉眼看图。

---

## 4. 提交信息规范（Conventional Commits）

```text
<type>(<scope>): <简明英文祈使句摘要>
```

- **类型（type）**：`feat`、`fix`、`docs`、`refactor`、`test`、`chore`、`perf`、`build`、`ci`
- **允许范围（scope）**：`repo`、`protocol`、`adapter-sdk`、`adapter-zcode`、`bridge-paseo`、`bridge-opencode`、`bridge-qwen`、`daemon`、`relay`、`mobile`、`desktop`、`docs`、`tools`

---

## 5. 提交 PR 前核对清单

- [ ] 提交重要新功能前先开 Issue 确认需求方向（可通过表单选择 Bug Report 或 Feature / Adapter Request）；附日志或截图前请先移除令牌、密码和私有路径。
- [ ] 本地运行 `bash tools/quality_gate.sh` 全部通过；GitHub Actions CI（`.github/workflows/ci.yml`）还会额外验证 Android Debug 与 Release R8 编译。
- [ ] Bug 修复已附带红绿行为回归测试。
- [ ] 用户可见界面/文档文案已同步更新中英文。
- [ ] 如有新增依赖，已通过 `python tools/license-audit.py` 并更新 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。
- [ ] 日常 PR **不要**提前修改发布版本号或创建 `v*` tag（版本发布仅由维护者按 [docs/release-checklist-v1.0.md](docs/release-checklist-v1.0.md) 执行）。
