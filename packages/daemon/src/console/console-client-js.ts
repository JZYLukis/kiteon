export const CONSOLE_LOCKED_JS = String.raw`(function () {
  var form = document.getElementById("unlock-form");
  var input = document.getElementById("token-input");
  var errEl = document.getElementById("unlock-error");
  if (!form || !input || !errEl) return;
  form.addEventListener("submit", function (ev) {
    ev.preventDefault();
    errEl.textContent = "";
    var raw = input.value.trim();
    if (!raw) return;
    fetch("/api/auth/exchange", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: raw }),
    })
      .then(function (res) {
        if (!res.ok) return res.json().then(function (d) { throw new Error(d.error || "Invalid token"); });
        window.location.replace("/");
      })
      .catch(function (err) {
        errEl.textContent = err && err.message ? err.message : "Failed to unlock";
      });
  });
})();
`;

export const CONSOLE_APP_JS = String.raw`(function () {
  "use strict";

  var I18N = {
    en: {
      appTitle: "Kiteon Daemon Console",
      loopbackSub: "127.0.0.1 loopback management · E2EE Universal Cockpit Hub",
      langBtn: "中文",
      tabPairing: "Overview & Pairing",
      tabBackend: "Backend & Engines",
      tabRelay: "Blind Relay",
      tabDiagnostics: "Diagnostics & Logs",
      liveDesktop: "Live Desktop Continuity",
      headlessLocal: "Headless Local Host",
      kpiBackend: "Active Backend",
      kpiLan: "LAN WebSocket",
      kpiRelay: "Blind Relay",
      kpiDevices: "Devices (Online / Paired)",
      pairTitle: "Pair Kiteon Mobile",
      pairDesc: "Scan with Kiteon Mobile. Single-use token is HMAC-bound to the kiteon-e2ee-v1 handshake transcript.",
      refreshQr: "Refresh QR",
      pairUriLabel: "Pairing URI",
      copyUri: "Copy Pairing URI",
      copyRelayUrl: "Copy Client Relay URL",
      hostNameLabel: "Host Display Name",
      saveName: "Save Name",
      devicesTitle: "Connected & Paired Devices",
      devicesDesc: "Revoking a device removes its Ed25519 trust entry and immediately disconnects active sessions.",
      refresh: "Refresh",
      noDevices: "No paired devices yet. Scan the QR code above with Kiteon Mobile.",
      onlineLan: "Connected (LAN)",
      onlineRelay: "Connected (Relay)",
      offline: "Paired (Offline)",
      revoke: "Revoke",
      revokeConfirm: "Revoke this device and disconnect its active sessions immediately?",
      discTitle: "Local Host & Engine Auto-Discovery",
      discDesc: "Checks official local CLI executables on PATH and configured loopback Paseo / OpenCode / Qwen ports (zero reverse engineering).",
      rescan: "Rescan Local Hosts",
      installed: "Installed",
      notFound: "Not Found",
      reachable: "Reachable",
      notListening: "Not Listening",
      usePaseo: "Use Paseo Bridge",
      useOpenCode: "Use OpenCode Bridge",
      useQwen: "Use Qwen Bridge",
      enableEngine: "Enable",
      addPreset: "Add Preset",
      configured: "Configured",
      gate0Verified: "Gate-0 Live-Verified",
      contractVerified: "Official-Spec & Contract-Tested",
      customUnverified: "Custom / Unverified ACP",
      backendTitle: "Active Connectors & Hot Switching",
      identityNote: "Enable one or multiple connectors simultaneously. All changes reuse the exact same Ed25519 host identity — paired phones reconnect automatically with zero re-pairing.",
      multiBackendPill: "Multi-Backend Hub",
      mountedConnectors: "Mounted Connectors",
      connectorOnline: "Online",
      connectorOffline: "Offline",
      atLeastOneConnector: "Keep at least one connector enabled",
      choiceAcpTitle: "Native ACP Host",
      choiceAcpDesc: "Runs standard stdio ACP CLIs (agy acp, zcode-acp, or custom ACP commands) directly on your repo.",
      choicePaseoTitle: "Paseo Desktop Bridge",
      choicePaseoDesc: "Bridges your running local Paseo daemon over official @getpaseo/client for shared desk <-> mobile sessions.",
      choiceOpenCodeTitle: "OpenCode Server Bridge",
      choiceOpenCodeDesc: "Bridges your running local opencode serve HTTP REST + SSE server (MIT) for shared desk <-> mobile sessions.",
      choiceQwenTitle: "Qwen Code Server Bridge",
      choiceQwenDesc: "Bridges your running local qwen serve HTTP/SSE server (Apache-2.0) for shared Web Shell <-> mobile sessions.",
      paseoUrl: "Paseo WebSocket URL",
      paseoPass: "Paseo Password (Optional)",
      clearSaved: "Clear Saved",
      paseoInsecure: "Allow non-loopback ws:// Paseo URL (not recommended)",
      opencodeUrl: "OpenCode Server URL",
      opencodeUser: "OpenCode Username (Optional, default: opencode)",
      opencodePass: "OpenCode Server Password (Optional)",
      opencodeInsecure: "Allow non-loopback http:// OpenCode URL (not recommended)",
      qwenUrl: "Qwen Code Server URL",
      qwenToken: "Qwen Server Bearer Token (Optional)",
      qwenInsecure: "Allow non-loopback http:// Qwen Server URL (not recommended)",
      builtinEngines: "Gate-0 Verified Built-in Engines",
      agyCmd: "agy executable / path",
      defaultEngine: "Default Engine",
      customEngines: "Custom Standard ACP Engines",
      customEnginesNote: "Custom ACP CLIs and community presets are clearly distinguished from Gate-0 verified engines in the capability card.",
      newEngId: "Engine ID (a-z, 0-9, -, _)",
      newEngName: "Display Name",
      newEngCmd: "Executable Command",
      newEngArgs: "Arguments (space-separated, optional)",
      addCustom: "Add Custom Engine",
      remove: "Remove",
      saveBackend: "Save & Apply Backend",
      capTitle: "Live Backend Capability Card",
      capSubtitle: "Rendered directly from runtime getCapabilities() (ADR 0007 single source of truth).",
      protocolSource: "Official Protocol",
      deleteSemantics: "Delete Semantics",
      deleteHard: "Delete local daemon thread",
      deleteArchive: "Reversible desktop archive",
      tierL0: "Tier L0 — Admission Baseline",
      tierL1: "Tier L1 — Core Away-from-Desk Experience",
      tierL2: "Tier L2 — Capability-Negotiated Extensions",
      levelNative: "Native",
      levelEmulated: "Emulated",
      levelPartial: "Partial",
      levelUnsupported: "Unsupported",
      relayTitle: "3-Step Personal Blind Relay Setup",
      relayIntro: "Connect over 4G/5G cellular with zero developer servers and without occupying your phone's VPN slot. Every frame stays end-to-end encrypted (kiteon-e2ee-v1).",
      step1Title: "Deploy Your Own Zero-Knowledge Relay",
      step2Title: "Connect Daemon to Your Relay",
      step3Title: "Live Connectivity Probe & Status",
      cfDesc: "Run these commands inside packages/relay (works on Cloudflare Workers Free tier with SQLite Durable Objects):",
      dockerDesc: "Start the non-root relay container behind a TLS reverse proxy (Caddy/Nginx) exposing wss://:",
      copyCommands: "Copy Commands",
      relayEnableLabel: "Enable outbound Blind Relay uplink",
      relayUrlLabel: "Relay Base URL (wss://...)",
      relayTokenLabel: "Relay Access Token (Matches RELAY_ACCESS_TOKEN)",
      saveRelay: "Save & Apply Relay",
      testRelay: "Test Relay Health",
      relayConnected: "Connected",
      relayConnecting: "Connecting",
      relayReconnecting: "Reconnecting",
      relayAuthFailed: "Auth Failed",
      relayStopped: "Disabled / LAN Only",
      channelIdLabel: "Channel ID",
      clientRelayLabel: "Mobile Client Relay URL",
      diagTitle: "Host Diagnostics & Redacted Logs",
      diagDesc: "Pairing tokens, relay access tokens, and passwords are automatically scrubbed from log output.",
      probeEngines: "Probe Engines",
      refreshLogs: "Refresh Logs",
      clearView: "Clear View",
      quitDaemon: "Quit Daemon",
      quitConfirm: "Stop Kiteon Daemon now? Active mobile connections will close.",
      autoRefresh: "Auto-refresh (5s)",
      copied: "Copied to clipboard",
      saved: "Configuration saved and applied",
      secretEnv: "Active via environment variable (takes precedence over config.json; never written to disk)",
      secretCli: "Active via CLI flag for this session",
      secretConfig: "Saved in config.json (0600 permissions; hidden for security)",
      secretNone: "Not configured",
      placeholderMasked: "Configured (leave blank to keep unchanged)",
      placeholderSecret: "Enter token or password (optional)",
      validFor: "Valid",
      expired: "Expired — click Refresh QR",
      noCustomEngines: "No custom ACP engines configured.",
      probeOk: "Relay health OK",
      probeFail: "Relay health check failed",
      opencodeManaged: "Auto-start & manage local opencode serve on 127.0.0.1 (reuses existing server if already running)",
      qwenManaged: "Auto-start & manage local qwen serve on 127.0.0.1 (reuses existing server if already running)",
      viewAdvanced: "Advanced Settings",
      viewWizard: "Guided Setup",
      wizStep1Nav: "Choose Local AI Tools",
      wizStep2Nav: "Live Self-Check",
      wizStep3Nav: "Scan QR to Pair",
      wizS1Title: "Step 1: Choose Installed AI Tools on This Computer",
      wizS1Desc: "We scanned this computer for supported local desktop hosts and ACP CLIs. Pick one or more tools to control from your phone.",
      wizRescan: "Rescan",
      wizMoreTools: "Other supported tools (not detected on PATH)",
      wizNext1: "Next: Save & Run Self-Check →",
      wizSaving: "Saving & starting selected local hosts...",
      wizEmptyHint: "No supported AI CLI or running desktop server was detected on PATH yet. Expand the list below or open Advanced Settings to add a custom command.",
      wizSelectedCount: "selected",
      wizPickOne: "Select at least one tool to continue",
      wizManagedReady: "CLI installed · Kiteon will auto-start locally (127.0.0.1)",
      wizExternalReuse: "Running · Will reuse your existing server",
      wizS2Title: "Step 2: Live Handshake Self-Check",
      wizS2Desc: "Testing each selected tool before generating your pairing QR code.",
      wizReprobe: "Re-check",
      wizProbing: "Running live handshake checks...",
      wizBack: "← Back",
      wizBackToCheck: "← Back to Self-Check",
      wizSkip2: "Continue Anyway",
      wizNext2: "Next: Show Pairing QR →",
      wizPassBadge: "Ready",
      wizFailBadge: "Needs Attention",
      wizAuthHint: "Sign in to this CLI in your desktop terminal first, then click Re-check.",
      wizNoImagesNote: "Text-only (image attachments disabled by this CLI)",
      wizManagedTag: "Kiteon-managed",
      wizExternalTag: "Reusing existing server",
      wizS3Title: "Step 3: Scan with Kiteon Mobile",
      wizS3Desc: "Open Kiteon Mobile on your phone (same Wi-Fi/LAN) and scan this one-time E2EE QR code.",
      wizFinish: "Open Full Console",
      wizPairedArrived: "Mobile device connected! You can close this page or open the full console anytime.",
      wizRelaySummary: "Need 4G/5G cellular access away from home? (Optional 3-step free personal Blind Relay)",
      wizRelayHint: "Deploy your own zero-knowledge Blind Relay on Cloudflare Workers Free tier or Docker in 3 steps so your phone connects over cellular without VPNs.",
      wizOpenRelay: "Open 3-Step Blind Relay Setup",
      wizE2eeFoot: "All traffic is end-to-end encrypted (kiteon-e2ee-v1).",
    },
    zh: {
      appTitle: "Kiteon 宿主机控制台",
      loopbackSub: "仅监听 127.0.0.1 本机回环 · 端到端加密通用手机驾驶舱中枢",
      langBtn: "EN",
      tabPairing: "总览与配对",
      tabBackend: "后端与引擎",
      tabRelay: "盲中继向导",
      tabDiagnostics: "诊断与日志",
      liveDesktop: "桌面实时续接",
      headlessLocal: "本地无头宿主",
      kpiBackend: "当前后端",
      kpiLan: "局域网 WebSocket",
      kpiRelay: "盲中继状态",
      kpiDevices: "设备（在线 / 已配对）",
      pairTitle: "配对 Kiteon 手机端",
      pairDesc: "使用 Kiteon 手机端扫码。一次性令牌通过 HMAC 绑定到 kiteon-e2ee-v1 握手摘要。",
      refreshQr: "刷新二维码",
      pairUriLabel: "配对 URI",
      copyUri: "复制配对 URI",
      copyRelayUrl: "复制手机中继地址",
      hostNameLabel: "宿主机显示名称",
      saveName: "保存名称",
      devicesTitle: "已连接与已配对设备",
      devicesDesc: "撤销设备会移除其 Ed25519 信任记录，并立即断开该设备的活跃连接。",
      refresh: "刷新",
      noDevices: "暂无已配对设备，请使用 Kiteon 手机端扫描上方二维码。",
      onlineLan: "在线（局域网）",
      onlineRelay: "在线（盲中继）",
      offline: "已配对（离线）",
      revoke: "撤销",
      revokeConfirm: "确定撤销该设备并立即断开其活跃连接吗？",
      discTitle: "本机宿主与引擎自动发现",
      discDesc: "仅检测 PATH 中的官方本地 CLI 可执行文件与已配置的本机回环 Paseo / OpenCode / Qwen 端口（零逆向）。",
      rescan: "重新扫描本机",
      installed: "已安装",
      notFound: "未检测到",
      reachable: "可连接",
      notListening: "未运行",
      usePaseo: "启用 Paseo 桥接",
      useOpenCode: "启用 OpenCode 桥接",
      useQwen: "启用 Qwen 桥接",
      enableEngine: "启用",
      addPreset: "添加预设",
      configured: "已启用",
      gate0Verified: "Gate-0 实机已验证",
      contractVerified: "官方协议契约已测",
      customUnverified: "自定义 / 未验证 ACP",
      backendTitle: "运行连接器与热切换",
      identityNote: "支持同时启用一个或多个连接器（单 Daemon 多后端聚合）。所有切换均复用完全相同的 Ed25519 宿主机身份——已配对手机自动重连，无需重新扫码。",
      multiBackendPill: "多后端聚合已启用",
      mountedConnectors: "已挂载连接器",
      connectorOnline: "在线",
      connectorOffline: "离线",
      atLeastOneConnector: "请至少保留一个已启用的连接器",
      choiceAcpTitle: "原生 ACP 宿主",
      choiceAcpDesc: "直接托管标准 stdio ACP CLI（agy acp、zcode-acp 或自定义 ACP 命令）。",
      choicePaseoTitle: "Paseo 桌面桥接",
      choicePaseoDesc: "通过官方 @getpaseo/client 连接本机 Paseo 守护进程，实现桌面与手机实时续接同一会话。",
      choiceOpenCodeTitle: "OpenCode 服务桥接",
      choiceOpenCodeDesc: "通过官方 MIT HTTP REST + SSE 接口连接本机 opencode serve，实现桌面与手机实时续接。",
      choiceQwenTitle: "Qwen Code 服务桥接",
      choiceQwenDesc: "通过阿里官方 Apache-2.0 qwen serve HTTP/SSE 接口连接，实现桌面 Web Shell 与手机实时续接。",
      paseoUrl: "Paseo WebSocket 地址",
      paseoPass: "Paseo 密码（可选）",
      clearSaved: "清除已保存",
      paseoInsecure: "允许非回环 ws:// 地址（不推荐）",
      opencodeUrl: "OpenCode 服务地址",
      opencodeUser: "OpenCode 用户名（可选，默认 opencode）",
      opencodePass: "OpenCode 服务密码（可选）",
      opencodeInsecure: "允许非回环 http:// 地址（不推荐）",
      qwenUrl: "Qwen Code 服务地址",
      qwenToken: "Qwen 服务 Bearer 令牌（可选）",
      qwenInsecure: "允许非回环 http:// Qwen 地址（不推荐）",
      builtinEngines: "Gate-0 已验证内置引擎",
      agyCmd: "agy 可执行命令或路径",
      defaultEngine: "默认引擎",
      customEngines: "自定义标准 ACP 引擎",
      customEnginesNote: "自定义 ACP 命令与社区预设会在能力卡片中明确区别于 Gate-0 已验证引擎。",
      newEngId: "引擎 ID（小写字母、数字、-、_）",
      newEngName: "显示名称",
      newEngCmd: "可执行命令",
      newEngArgs: "启动参数（空格分隔，可选）",
      addCustom: "添加自定义引擎",
      remove: "移除",
      saveBackend: "保存并热应用后端",
      capTitle: "实时后端能力卡片",
      capSubtitle: "直接由运行时 getCapabilities() 驱动（ADR 0007 单一事实源）。",
      protocolSource: "官方协议来源",
      deleteSemantics: "删除语义",
      deleteHard: "删除本地线程记录",
      deleteArchive: "映射为桌面端可恢复归档",
      tierL0: "L0 准入基线",
      tierL1: "L1 核心离桌编程体验",
      tierL2: "L2 按能力协商扩展",
      levelNative: "原生支持",
      levelEmulated: "桥接模拟",
      levelPartial: "部分支持",
      levelUnsupported: "不支持",
      relayTitle: "3 步自建个人盲中继向导",
      relayIntro: "在 4G/5G 蜂窝网络下零开发者服务器远程连接，且不占用手机系统 VPN 槽位。全程保持 kiteon-e2ee-v1 端到端加密。",
      step1Title: "部署你的个人零知识盲中继",
      step2Title: "配置守护进程连接中继",
      step3Title: "实时连通性探测与状态灯",
      cfDesc: "在 packages/relay 目录运行以下 3 条命令（支持 Cloudflare Workers 免费套餐 SQLite Durable Objects）：",
      dockerDesc: "在 TLS 反向代理（Caddy/Nginx）后启动非 root 中继容器并暴露 wss://：",
      copyCommands: "复制命令",
      relayEnableLabel: "启用出站盲中继上行连接",
      relayUrlLabel: "中继基础地址（wss://...）",
      relayTokenLabel: "中继访问令牌（与 RELAY_ACCESS_TOKEN 一致）",
      saveRelay: "保存并应用盲中继",
      testRelay: "测试中继健康检查",
      relayConnected: "已连接",
      relayConnecting: "连接中",
      relayReconnecting: "重连中",
      relayAuthFailed: "鉴权失败",
      relayStopped: "未启用 / 仅局域网",
      channelIdLabel: "通道 ID",
      clientRelayLabel: "手机端中继地址",
      diagTitle: "宿主机诊断与脱敏日志",
      diagDesc: "配对令牌、中继令牌与桥接密码会自动从日志流中脱敏抹除。",
      probeEngines: "探测引擎与模型",
      refreshLogs: "刷新日志",
      clearView: "清空视图",
      quitDaemon: "退出守护进程",
      quitConfirm: "确定停止 Kiteon 守护进程吗？所有活跃手机连接将被关闭。",
      autoRefresh: "自动刷新（5 秒）",
      copied: "已复制到剪贴板",
      saved: "配置已保存并生效",
      secretEnv: "当前通过环境变量注入（优先于 config.json，不会写入磁盘）",
      secretCli: "当前通过命令行参数传入（仅本次运行有效）",
      secretConfig: "已保存在 config.json（0600 权限，界面不回显明文）",
      secretNone: "未配置",
      placeholderMasked: "已配置（留空则保持不变）",
      placeholderSecret: "输入令牌或密码（可选）",
      validFor: "剩余",
      expired: "已过期 — 请点击刷新二维码",
      noCustomEngines: "尚未配置自定义 ACP 引擎。",
      probeOk: "中继健康检查通过",
      probeFail: "中继健康检查失败",
      opencodeManaged: "由 Kiteon 自动启动并托管本地 opencode serve（仅 127.0.0.1；若已运行则直接复用）",
      qwenManaged: "由 Kiteon 自动启动并托管本地 qwen serve（仅 127.0.0.1；若已运行则直接复用）",
      viewAdvanced: "高级设置",
      viewWizard: "快速配对向导",
      wizStep1Nav: "选择本机 AI 工具",
      wizStep2Nav: "实时握手自检",
      wizStep3Nav: "手机扫码配对",
      wizS1Title: "第 1 步：选择这台电脑上已安装的 AI 工具",
      wizS1Desc: "已自动扫描本机可用的桌面宿主服务与标准 ACP CLI。勾选你想在手机上远程控制的工具即可。",
      wizRescan: "重新扫描",
      wizMoreTools: "查看更多支持的工具（当前未在 PATH 检测到）",
      wizNext1: "下一步：保存并握手自检 →",
      wizSaving: "正在保存配置并启动选中的本地服务...",
      wizEmptyHint: "当前未在 PATH 中检测到已知 AI CLI 或运行中的桌面服务。可展开下方列表手动勾选，或点击右上角“高级设置”自定义命令。",
      wizSelectedCount: "项已选",
      wizPickOne: "请至少选择 1 个工具以继续",
      wizManagedReady: "已安装 CLI · 勾选后由 Kiteon 自动在 127.0.0.1 托管启动",
      wizExternalReuse: "运行中 · 将直接复用你现有的本地服务",
      wizS2Title: "第 2 步：实时握手自检",
      wizS2Desc: "正在逐项验证已选工具能否正常启动并响应，确认无误后即可生成配对二维码。",
      wizReprobe: "重新检测",
      wizProbing: "正在执行实时握手自检...",
      wizBack: "← 返回修改",
      wizBackToCheck: "← 返回自检结果",
      wizSkip2: "仍然继续扫码",
      wizNext2: "下一步：生成配对二维码 →",
      wizPassBadge: "就绪",
      wizFailBadge: "需处理",
      wizAuthHint: "请先在电脑终端中完成该 CLI 的登录授权，然后点击“重新检测”。",
      wizNoImagesNote: "仅文本（该 CLI 未声明图片附件能力）",
      wizManagedTag: "由 Kiteon 托管运行",
      wizExternalTag: "复用现有本地服务",
      wizS3Title: "第 3 步：打开 Kiteon 手机端扫码连接",
      wizS3Desc: "确保手机与电脑在同一 Wi-Fi/局域网下，打开 Kiteon 手机端扫描下方一次性端到端加密二维码。",
      wizFinish: "进入完整控制台",
      wizPairedArrived: "已检测到手机配对连接！现在可关闭此页面，或随时进入完整控制台。",
      wizRelaySummary: "需要外出 4G/5G 蜂窝远程连接？（可选 · 免费 3 步个人盲中继）",
      wizRelayHint: "按 3 步将零知识盲中继部署到自己的 Cloudflare Workers 免费套餐或 Docker，外出无需 VPN 即可直连。",
      wizOpenRelay: "前往 3 步盲中继配置",
      wizE2eeFoot: "全程端到端加密（kiteon-e2ee-v1），零开发者服务器中转。",
    },
  };

  var CAP_META = [
    { tier: "L0", id: "L0.1", key: "compliantAccess", en: "Compliant Access & Lifecycle", zh: "合规接入与生命周期" },
    { tier: "L0", id: "L0.2", key: "sessionCrud", en: "Session Discovery & CRUD", zh: "会话发现与增删改" },
    { tier: "L0", id: "L0.3", key: "turnStreaming", en: "Core Turn Streaming & Cancel", zh: "核心流式对话与取消" },
    { tier: "L0", id: "L0.4", key: "losslessSync", en: "Reconnect & Lossless Sync", zh: "断线重连与无损增量同步" },
    { tier: "L1", id: "L1.1", key: "liveDesktopContinuity", en: "Live Desktop Continuity", zh: "桌面实时续接" },
    { tier: "L1", id: "L1.2", key: "processTransparency", en: "Process Transparency (Thought + Tools)", zh: "过程透明度（思考流 + 工具卡片）" },
    { tier: "L1", id: "L1.3", key: "structuredDiff", en: "Structured Code Diff", zh: "结构化代码 Diff" },
    { tier: "L1", id: "L1.4", key: "permissionApproval", en: "Permission Approval & Prompts", zh: "权限审批与结构化交互" },
    { tier: "L1", id: "L1.5", key: "runtimeControls", en: "Runtime Controls (Models / Modes)", zh: "运行态控制（模型 / 模式 / 思考深度）" },
    { tier: "L2", id: "L2.1", key: "imageAttachments", en: "Image Attachments", zh: "图片附件" },
    { tier: "L2", id: "L2.2", key: "historyPagination", en: "Upward History Pagination", zh: "历史消息向上分页" },
    { tier: "L2", id: "L2.3", key: "commandsAndContext", en: "Slash Commands & Context Meter", zh: "斜杠命令与上下文占比" },
    { tier: "L2", id: "L2.4", key: "workspaceHierarchy", en: "Project / Workspace / Tab Hierarchy", zh: "项目 / 工作区 / Tab 层级" },
    { tier: "L2", id: "L2.5", key: "crossEngineHandoff", en: "Same-Thread Cross-Engine Handoff", zh: "同线程跨引擎无缝切换" },
    { tier: "L2", id: "L2.6", key: "providerUsage", en: "Provider Usage & Quota Quick View", zh: "供应商用量与额度速览" },
  ];

  var state = {
    lang: "en",
    langSaving: false,
    viewMode: "advanced",
    viewModeChosen: false,
    wizardStep: 1,
    wizSelected: {},
    wizInitialized: false,
    wizSaving: false,
    wizProbing: false,
    wizProbeSeq: 0,
    wizProbeResults: [],
    activeTab: "pairing",
    status: null,
    discovery: null,
    offer: null,
    selectedBackend: "acp",
    enabledBackends: ["acp"],
    customEnginesDraft: [],
    clearPaseoPass: false,
    clearOpenCodePass: false,
    clearQwenToken: false,
    clearRelayToken: false,
    toastTimer: null,
    countdownTimer: null,
    logTimer: null,
  };

  function tr(key) {
    var dict = I18N[state.lang] || I18N.en;
    return dict[key] || I18N.en[key] || key;
  }

  function el(tag, attrs, children) {
    var node = document.createElement(tag);
    if (attrs) {
      Object.keys(attrs).forEach(function (k) {
        if (k === "className") node.className = attrs[k];
        else if (k === "textContent") node.textContent = attrs[k];
        else if (k === "type") node.type = attrs[k];
        else if (k === "value") node.value = attrs[k];
        else if (k === "onClick") node.addEventListener("click", attrs[k]);
        else node.setAttribute(k, attrs[k]);
      });
    }
    if (children) {
      children.forEach(function (c) {
        if (c === null || c === undefined) return;
        node.appendChild(typeof c === "string" ? document.createTextNode(c) : c);
      });
    }
    return node;
  }

  function clearNode(node) {
    while (node && node.firstChild) node.removeChild(node.firstChild);
  }

  function showToast(msg, isError) {
    var toast = document.getElementById("toast");
    if (!toast) return;
    toast.textContent = msg;
    toast.className = isError ? "toast show error" : "toast show";
    if (state.toastTimer) clearTimeout(state.toastTimer);
    state.toastTimer = setTimeout(function () {
      toast.className = "toast";
    }, 3200);
  }

  function copyText(text) {
    if (!text) return;
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(
        function () { showToast(tr("copied"), false); },
        function () { fallbackCopy(text); }
      );
    } else {
      fallbackCopy(text);
    }
  }

  function fallbackCopy(text) {
    var ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "readonly");
    ta.className = "hidden";
    document.body.appendChild(ta);
    ta.className = "";
    ta.select();
    try {
      document.execCommand("copy");
      showToast(tr("copied"), false);
    } catch (_) {
      showToast("Copy failed", true);
    }
    document.body.removeChild(ta);
  }

  function apiGet(path) {
    return fetch(path, { credentials: "same-origin" }).then(function (res) {
      if (res.status === 401) {
        window.location.reload();
        throw new Error("Session expired");
      }
      return res.json().then(function (data) {
        if (!res.ok || data.ok === false) throw new Error(data.error || ("HTTP " + res.status));
        return data;
      });
    });
  }

  function apiPost(path, payload) {
    return fetch(path, {
      method: "POST",
      credentials: "same-origin",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload || {}),
    }).then(function (res) {
      if (res.status === 401) {
        window.location.reload();
        throw new Error("Session expired");
      }
      return res.json().then(function (data) {
        if (!res.ok || data.ok === false) throw new Error(data.error || ("HTTP " + res.status));
        return data;
      });
    });
  }

  function setText(id, key) {
    var node = document.getElementById(id);
    if (node) node.textContent = tr(key);
  }

  function applyStaticTranslations() {
    setText("t-app-title", "appTitle");
    setText("hdr-subtitle", "loopbackSub");
    setText("btn-lang", "langBtn");
    setText("tab-btn-pairing", "tabPairing");
    setText("tab-btn-backend", "tabBackend");
    setText("tab-btn-relay", "tabRelay");
    setText("tab-btn-diagnostics", "tabDiagnostics");
    setText("t-pair-title", "pairTitle");
    setText("t-pair-desc", "pairDesc");
    setText("btn-refresh-qr", "refreshQr");
    setText("t-pair-uri-label", "pairUriLabel");
    setText("btn-copy-uri", "copyUri");
    setText("btn-copy-relay-url", "copyRelayUrl");
    setText("t-host-name-label", "hostNameLabel");
    setText("btn-save-host-name", "saveName");
    setText("t-devices-title", "devicesTitle");
    setText("t-devices-desc", "devicesDesc");
    setText("btn-refresh-devices", "refresh");
    setText("t-disc-title", "discTitle");
    setText("t-disc-desc", "discDesc");
    setText("btn-rescan-local", "rescan");
    setText("t-backend-title", "backendTitle");
    setText("multi-backend-pill", "multiBackendPill");
    setText("t-identity-note", "identityNote");
    setText("t-choice-acp-title", "choiceAcpTitle");
    setText("t-choice-acp-tag", "headlessLocal");
    setText("t-choice-acp-desc", "choiceAcpDesc");
    setText("t-choice-paseo-title", "choicePaseoTitle");
    setText("t-choice-paseo-tag", "liveDesktop");
    setText("t-choice-paseo-desc", "choicePaseoDesc");
    setText("t-choice-opencode-title", "choiceOpenCodeTitle");
    setText("t-choice-opencode-tag", "liveDesktop");
    setText("t-choice-opencode-desc", "choiceOpenCodeDesc");
    setText("t-choice-qwen-title", "choiceQwenTitle");
    setText("t-choice-qwen-tag", "liveDesktop");
    setText("t-choice-qwen-desc", "choiceQwenDesc");
    setText("t-paseo-url", "paseoUrl");
    setText("t-paseo-pass", "paseoPass");
    setText("btn-clear-paseo-pass", "clearSaved");
    setText("t-paseo-insecure", "paseoInsecure");
    setText("t-opencode-url", "opencodeUrl");
    setText("t-opencode-user", "opencodeUser");
    setText("t-opencode-pass", "opencodePass");
    setText("btn-clear-opencode-pass", "clearSaved");
    setText("t-opencode-managed", "opencodeManaged");
    setText("t-opencode-insecure", "opencodeInsecure");
    setText("t-qwen-url", "qwenUrl");
    setText("t-qwen-token", "qwenToken");
    setText("btn-clear-qwen-token", "clearSaved");
    setText("t-qwen-managed", "qwenManaged");
    setText("t-qwen-insecure", "qwenInsecure");
    setText("t-builtin-engines", "builtinEngines");
    setText("t-agy-cmd", "agyCmd");
    setText("t-default-engine", "defaultEngine");
    setText("t-custom-engines", "customEngines");
    setText("t-custom-engines-note", "customEnginesNote");
    setText("t-new-eng-id", "newEngId");
    setText("t-new-eng-name", "newEngName");
    setText("t-new-eng-cmd", "newEngCmd");
    setText("t-new-eng-args", "newEngArgs");
    setText("btn-add-custom-engine", "addCustom");
    setText("btn-save-backend", "saveBackend");
    setText("t-cap-title", "capTitle");
    setText("t-cap-subtitle", "capSubtitle");
    setText("t-relay-title", "relayTitle");
    setText("t-relay-intro", "relayIntro");
    setText("t-step1-title", "step1Title");
    setText("t-step2-title", "step2Title");
    setText("t-step3-title", "step3Title");
    setText("t-cf-desc", "cfDesc");
    setText("t-docker-desc", "dockerDesc");
    setText("btn-copy-cf", "copyCommands");
    setText("btn-copy-docker", "copyCommands");
    setText("t-relay-enable-label", "relayEnableLabel");
    setText("t-relay-url-label", "relayUrlLabel");
    setText("t-relay-token-label", "relayTokenLabel");
    setText("btn-clear-relay-token", "clearSaved");
    setText("btn-save-relay", "saveRelay");
    setText("btn-probe-relay", "testRelay");
    setText("t-diag-title", "diagTitle");
    setText("t-diag-desc", "diagDesc");
    setText("btn-probe-backend", "probeEngines");
    setText("btn-refresh-logs", "refreshLogs");
    setText("btn-clear-logs", "clearView");
    setText("btn-quit-daemon", "quitDaemon");
    setText("t-auto-refresh", "autoRefresh");
    setText("btn-view-mode", state.viewMode === "wizard" ? "viewAdvanced" : "viewWizard");
    setText("t-wiz-step1-nav", "wizStep1Nav");
    setText("t-wiz-step2-nav", "wizStep2Nav");
    setText("t-wiz-step3-nav", "wizStep3Nav");
    setText("t-wiz-s1-title", "wizS1Title");
    setText("t-wiz-s1-desc", "wizS1Desc");
    setText("btn-wiz-rescan", "wizRescan");
    setText("t-wiz-more-tools", "wizMoreTools");
    setText("btn-wiz-next-1", state.wizSaving ? "wizSaving" : "wizNext1");
    setText("t-wiz-s2-title", "wizS2Title");
    setText("t-wiz-s2-desc", "wizS2Desc");
    setText("btn-wiz-reprobe", "wizReprobe");
    setText("btn-wiz-back-2", "wizBack");
    setText("btn-wiz-skip-2", "wizSkip2");
    setText("btn-wiz-next-2", "wizNext2");
    setText("t-wiz-s3-title", "wizS3Title");
    setText("t-wiz-s3-desc", "wizS3Desc");
    setText("btn-wiz-refresh-qr", "refreshQr");
    setText("t-wiz-uri-label", "pairUriLabel");
    setText("btn-wiz-copy-uri", "copyUri");
    setText("btn-wiz-finish", "wizFinish");
    setText("t-wiz-relay-summary", "wizRelaySummary");
    setText("t-wiz-relay-hint", "wizRelayHint");
    setText("btn-wiz-open-relay", "wizOpenRelay");
    setText("btn-wiz-back-3", "wizBackToCheck");
    setText("t-wiz-e2ee-foot", "wizE2eeFoot");
  }

  function relayPillInfo(status) {
    if (status === "connected") return { cls: "pill pill-ok", dot: "dot dot-ok", label: tr("relayConnected") };
    if (status === "connecting" || status === "reconnecting") {
      return {
        cls: "pill pill-warn",
        dot: "dot dot-warn",
        label: status === "connecting" ? tr("relayConnecting") : tr("relayReconnecting"),
      };
    }
    if (status === "auth_failed") return { cls: "pill pill-danger", dot: "dot dot-danger", label: tr("relayAuthFailed") };
    return { cls: "pill pill-neutral", dot: "dot dot-neutral", label: tr("relayStopped") };
  }

  function secretStatusText(sec) {
    if (!sec) return tr("secretNone");
    if (sec.source === "env") return tr("secretEnv");
    if (sec.source === "cli") return tr("secretCli");
    if (sec.source === "config") return tr("secretConfig");
    return tr("secretNone");
  }

  function renderHeaderAndKpis() {
    var s = state.status;
    if (!s) return;
    var isLive = s.capabilities && s.capabilities.continuityMode === "live_desktop";
    var cont = document.getElementById("hdr-continuity");
    cont.className = isLive ? "pill pill-ok" : "pill pill-neutral";
    cont.textContent = (isLive ? "Live: " : "Local: ") + (isLive ? tr("liveDesktop") : tr("headlessLocal"));

    var rp = relayPillInfo(s.relay.enabled ? s.relay.status : "stopped");
    var relayEl = document.getElementById("hdr-relay-pill");
    relayEl.className = rp.cls;
    clearNode(relayEl);
    relayEl.appendChild(el("span", { className: rp.dot }));
    relayEl.appendChild(document.createTextNode(rp.label));

    var strip = document.getElementById("kpi-strip");
    clearNode(strip);
    var primaryLan = s.lanEndpoints && s.lanEndpoints.length ? s.lanEndpoints[0].url : "-";
    var kpis = [
      { label: tr("kpiBackend"), value: s.capabilities.displayName },
      { label: tr("kpiLan"), value: primaryLan },
      { label: tr("kpiRelay"), value: rp.label },
      { label: tr("kpiDevices"), value: String(s.connectedClients.length) + " / " + String(s.pairedClients.length) },
    ];
    kpis.forEach(function (k) {
      strip.appendChild(
        el("div", { className: "kpi-card" }, [
          el("div", { className: "kpi-label", textContent: k.label }),
          el("div", { className: "kpi-value mono", textContent: k.value }),
        ])
      );
    });

    var ifaceSelect = document.getElementById("qr-iface-select");
    var prevVal = ifaceSelect.value;
    clearNode(ifaceSelect);
    (s.lanEndpoints || []).forEach(function (ep) {
      var opt = document.createElement("option");
      opt.value = ep.url;
      opt.textContent = ep.interfaceName + " (" + ep.url + ")";
      ifaceSelect.appendChild(opt);
    });
    if (prevVal && (s.lanEndpoints || []).some(function (e) { return e.url === prevVal; })) {
      ifaceSelect.value = prevVal;
    }

    var wizIface = document.getElementById("wiz-qr-iface");
    if (wizIface) {
      var prevWizVal = wizIface.value;
      clearNode(wizIface);
      (s.lanEndpoints || []).forEach(function (ep) {
        var opt = document.createElement("option");
        opt.value = ep.url;
        opt.textContent = ep.interfaceName + " (" + ep.url + ")";
        wizIface.appendChild(opt);
      });
      if (prevWizVal && (s.lanEndpoints || []).some(function (e) { return e.url === prevWizVal; })) {
        wizIface.value = prevWizVal;
      }
      wizIface.classList.toggle("hidden", (s.lanEndpoints || []).length <= 1);
    }

    var wizPairedBanner = document.getElementById("wiz-paired-banner");
    if (wizPairedBanner) {
      var pairedNow = (s.pairedClients || []).length > 0;
      wizPairedBanner.classList.toggle("hidden", !pairedNow);
      if (pairedNow) {
        wizPairedBanner.textContent = tr("wizPairedArrived");
      }
    }

    var nameInput = document.getElementById("host-name-input");
    if (document.activeElement !== nameInput) {
      nameInput.value = s.daemonName || "";
    }
  }

  function renderPairingOffer() {
    var offer = state.offer;
    var img = document.getElementById("qr-img");
    var uriBox = document.getElementById("qr-uri-box");
    var relayBtn = document.getElementById("btn-copy-relay-url");
    if (!offer) return;
    img.src = offer.svgUrl;
    uriBox.textContent = offer.uri;
    if (offer.relayUrl) relayBtn.classList.remove("hidden");
    else relayBtn.classList.add("hidden");
    var wizImg = document.getElementById("wiz-qr-img");
    var wizUri = document.getElementById("wiz-qr-uri");
    if (wizImg) wizImg.src = offer.svgUrl;
    if (wizUri) wizUri.textContent = offer.uri;
    renderPairingCountdown();
  }

  function renderPairingCountdown() {
    var offer = state.offer;
    if (!offer) return;
    var remainSec = Math.max(0, Math.floor((offer.expiresAt - Date.now()) / 1000));
    ["qr-meta-pills", "wiz-qr-pills"].forEach(function (targetId) {
      var wrap = document.getElementById(targetId);
      if (!wrap) return;
      clearNode(wrap);
      wrap.appendChild(
        el("span", {
          className: remainSec > 0 ? "pill pill-ok" : "pill pill-danger",
          textContent: remainSec > 0 ? (tr("validFor") + " " + remainSec + "s") : tr("expired"),
        })
      );
      wrap.appendChild(el("span", { className: "pill pill-neutral", textContent: offer.interfaceName }));
      if (offer.relayUrl) {
        wrap.appendChild(el("span", { className: "pill pill-info", textContent: "+ Blind Relay" }));
      }
    });
  }

  function renderDevices() {
    var s = state.status;
    var box = document.getElementById("devices-list");
    if (!s || !box) return;
    clearNode(box);
    var paired = s.pairedClients || [];
    if (paired.length === 0) {
      box.appendChild(el("div", { className: "muted", textContent: tr("noDevices") }));
      return;
    }
    var connectedByPub = {};
    (s.connectedClients || []).forEach(function (c) {
      connectedByPub[c.clientIdentityPub] = c;
    });
    paired.forEach(function (dev) {
      var live = connectedByPub[dev.clientIdentityPub];
      var badge = live
        ? el("span", {
            className: live.transport === "relay" ? "pill pill-info" : "pill pill-ok",
            textContent: live.transport === "relay" ? tr("onlineRelay") : tr("onlineLan"),
          })
        : el("span", { className: "pill pill-neutral", textContent: tr("offline") });
      var fingerprint = dev.clientIdentityPub.slice(0, 14) + "…";
      var pairedDate = dev.pairedAt ? new Date(dev.pairedAt).toLocaleString() : "";
      var revokeBtn = el("button", {
        className: "btn btn-sm btn-danger",
        type: "button",
        textContent: tr("revoke"),
        onClick: function () {
          if (!window.confirm(tr("revokeConfirm"))) return;
          apiPost("/api/clients/revoke", { clientIdentityPub: dev.clientIdentityPub })
            .then(function () { return refreshStatus(); })
            .then(function () { showToast("Device revoked", false); })
            .catch(function (err) { showToast(err.message, true); });
        },
      });
      box.appendChild(
        el("div", { className: "list-item row-between" }, [
          el("div", null, [
            el("div", { className: "row" }, [
              el("strong", { textContent: dev.label || dev.clientId }),
              badge,
            ]),
            el("div", { className: "small mono", textContent: "ID: " + dev.clientId + " · Key: " + fingerprint + (pairedDate ? " · " + pairedDate : "") }),
          ]),
          revokeBtn,
        ])
      );
    });
  }

  function syncBackendFormFromStatus() {
    var s = state.status;
    if (!s) return;
    var cfg = s.config;
    state.selectedBackend = cfg.backend;
    state.enabledBackends = Array.isArray(cfg.enabledBackends) && cfg.enabledBackends.length
      ? cfg.enabledBackends.slice()
      : [cfg.backend];
    state.customEnginesDraft = (cfg.acp.customEngines || []).map(function (e) {
      return { id: e.id, name: e.name, command: e.command, args: (e.args || []).slice(), presetId: e.presetId };
    });
    state.clearPaseoPass = false;
    state.clearOpenCodePass = false;
    state.clearQwenToken = false;
    state.clearRelayToken = false;

    document.getElementById("paseo-url-input").value = cfg.paseo.url || "";
    document.getElementById("paseo-pass-input").value = "";
    document.getElementById("paseo-pass-input").placeholder = cfg.paseo.passwordStatus.configured
      ? tr("placeholderMasked")
      : tr("placeholderSecret");
    document.getElementById("paseo-pass-status").textContent = secretStatusText(cfg.paseo.passwordStatus);
    document.getElementById("btn-clear-paseo-pass").disabled = !cfg.paseo.passwordStatus.hasSavedConfigSecret;
    document.getElementById("paseo-insecure-check").checked = Boolean(cfg.paseo.allowInsecureRemote);

    var ocCfg = cfg.opencode || { url: "http://127.0.0.1:4096", allowInsecureRemote: false, passwordStatus: { configured: false, source: "none", hasSavedConfigSecret: false, hasEnvSecret: false } };
    document.getElementById("opencode-url-input").value = ocCfg.url || "";
    document.getElementById("opencode-user-input").value = ocCfg.username || "";
    document.getElementById("opencode-pass-input").value = "";
    document.getElementById("opencode-pass-input").placeholder = ocCfg.passwordStatus.configured
      ? tr("placeholderMasked")
      : tr("placeholderSecret");
    document.getElementById("opencode-pass-status").textContent = secretStatusText(ocCfg.passwordStatus);
    document.getElementById("btn-clear-opencode-pass").disabled = !ocCfg.passwordStatus.hasSavedConfigSecret;
    document.getElementById("opencode-managed-check").checked = Boolean(ocCfg.managed);
    document.getElementById("opencode-insecure-check").checked = Boolean(ocCfg.allowInsecureRemote);

    var qwenCfg = cfg.qwen || { url: "http://127.0.0.1:4170", allowInsecureRemote: false, managed: false, tokenStatus: { configured: false, source: "none", hasSavedConfigSecret: false, hasEnvSecret: false } };
    document.getElementById("qwen-url-input").value = qwenCfg.url || "";
    document.getElementById("qwen-token-input").value = "";
    document.getElementById("qwen-token-input").placeholder = qwenCfg.tokenStatus.configured
      ? tr("placeholderMasked")
      : tr("placeholderSecret");
    document.getElementById("qwen-token-status").textContent = secretStatusText(qwenCfg.tokenStatus);
    document.getElementById("btn-clear-qwen-token").disabled = !qwenCfg.tokenStatus.hasSavedConfigSecret;
    document.getElementById("qwen-managed-check").checked = Boolean(qwenCfg.managed);
    document.getElementById("qwen-insecure-check").checked = Boolean(qwenCfg.allowInsecureRemote);

    document.getElementById("acp-enable-agy").checked = Boolean(cfg.acp.enableAgy);
    document.getElementById("acp-agy-cmd").value = cfg.acp.agyCommand || "agy";
    document.getElementById("acp-enable-zcode").checked = Boolean(cfg.acp.enableZcode);

    document.getElementById("relay-enabled-check").checked = Boolean(cfg.relay.enabled);
    document.getElementById("relay-url-input").value = cfg.relay.baseUrl || "";
    document.getElementById("relay-token-input").value = "";
    document.getElementById("relay-token-input").placeholder = cfg.relay.tokenStatus.configured
      ? tr("placeholderMasked")
      : tr("placeholderSecret");
    document.getElementById("relay-token-status").textContent = secretStatusText(cfg.relay.tokenStatus);
    document.getElementById("btn-clear-relay-token").disabled = !cfg.relay.tokenStatus.hasSavedConfigSecret;

    renderBackendChoiceUi();
    renderCustomEnginesDraft();
  }

  function renderBackendChoiceUi() {
    var acpBtn = document.getElementById("choice-acp");
    var paseoBtn = document.getElementById("choice-paseo");
    var opencodeBtn = document.getElementById("choice-opencode");
    var qwenBtn = document.getElementById("choice-qwen");
    var acpPanel = document.getElementById("acp-settings");
    var paseoPanel = document.getElementById("paseo-settings");
    var opencodePanel = document.getElementById("opencode-settings");
    var qwenPanel = document.getElementById("qwen-settings");
    var multiPill = document.getElementById("multi-backend-pill");
    var hasAcp = state.enabledBackends.indexOf("acp") !== -1;
    var hasPaseo = state.enabledBackends.indexOf("paseo") !== -1;
    var hasOpenCode = state.enabledBackends.indexOf("opencode") !== -1;
    var hasQwen = state.enabledBackends.indexOf("qwen") !== -1;
    acpBtn.classList.toggle("selected", hasAcp);
    acpBtn.setAttribute("aria-pressed", hasAcp ? "true" : "false");
    paseoBtn.classList.toggle("selected", hasPaseo);
    paseoBtn.setAttribute("aria-pressed", hasPaseo ? "true" : "false");
    opencodeBtn.classList.toggle("selected", hasOpenCode);
    opencodeBtn.setAttribute("aria-pressed", hasOpenCode ? "true" : "false");
    qwenBtn.classList.toggle("selected", hasQwen);
    qwenBtn.setAttribute("aria-pressed", hasQwen ? "true" : "false");
    acpPanel.classList.toggle("hidden", !hasAcp);
    paseoPanel.classList.toggle("hidden", !hasPaseo);
    opencodePanel.classList.toggle("hidden", !hasOpenCode);
    qwenPanel.classList.toggle("hidden", !hasQwen);
    if (multiPill) {
      multiPill.classList.toggle("hidden", state.enabledBackends.length < 2);
    }
  }

  function toggleConnectorSelection(kind) {
    var idx = state.enabledBackends.indexOf(kind);
    if (idx !== -1) {
      if (state.enabledBackends.length <= 1) {
        showToast(tr("atLeastOneConnector"), true);
        return;
      }
      state.enabledBackends.splice(idx, 1);
      if (state.selectedBackend === kind) {
        state.selectedBackend = state.enabledBackends[0];
      }
    } else {
      state.enabledBackends.push(kind);
    }
    renderBackendChoiceUi();
  }

  function renderDefaultEngineSelect() {
    var sel = document.getElementById("acp-default-engine");
    var currentVal = sel.value || (state.status && state.status.config.acp.defaultEngineId) || "";
    clearNode(sel);
    var opts = [];
    if (document.getElementById("acp-enable-agy").checked) opts.push({ id: "agy", name: "Antigravity (agy)" });
    if (document.getElementById("acp-enable-zcode").checked) opts.push({ id: "zcode", name: "ZCode (zcode-acp)" });
    state.customEnginesDraft.forEach(function (e) { opts.push({ id: e.id, name: e.name }); });
    opts.forEach(function (o) {
      var opt = document.createElement("option");
      opt.value = o.id;
      opt.textContent = o.name + " (" + o.id + ")";
      sel.appendChild(opt);
    });
    if (currentVal && opts.some(function (o) { return o.id === currentVal; })) {
      sel.value = currentVal;
    }
  }

  function renderCustomEnginesDraft() {
    var presetsWrap = document.getElementById("preset-buttons");
    clearNode(presetsWrap);
    var presets = (state.status && state.status.presets) || [];
    presets.forEach(function (p) {
      presetsWrap.appendChild(
        el("button", {
          className: "btn btn-sm",
          type: "button",
          textContent: "+ " + p.name,
          onClick: function () {
            if (state.customEnginesDraft.some(function (e) { return e.id === p.id; })) {
              showToast(p.name + " already added", false);
              return;
            }
            state.customEnginesDraft.push({
              id: p.id,
              name: p.name,
              command: p.command,
              args: (p.args || []).slice(),
              presetId: p.presetId,
            });
            renderCustomEnginesDraft();
          },
        })
      );
    });

    var list = document.getElementById("custom-engines-list");
    clearNode(list);
    if (state.customEnginesDraft.length === 0) {
      list.appendChild(el("div", { className: "small", textContent: tr("noCustomEngines") }));
    } else {
      state.customEnginesDraft.forEach(function (eng, idx) {
        list.appendChild(
          el("div", { className: "list-item row-between" }, [
            el("div", null, [
              el("div", { className: "row" }, [
                el("strong", { textContent: eng.name }),
                el("span", { className: "pill pill-warn", textContent: tr("customUnverified") }),
              ]),
              el("div", {
                className: "small mono",
                textContent: eng.id + ": " + eng.command + (eng.args.length ? " " + eng.args.join(" ") : ""),
              }),
            ]),
            el("button", {
              className: "btn btn-sm btn-danger",
              type: "button",
              textContent: tr("remove"),
              onClick: function () {
                state.customEnginesDraft.splice(idx, 1);
                renderCustomEnginesDraft();
              },
            }),
          ])
        );
      });
    }
    renderDefaultEngineSelect();
  }

  function renderDiscovery() {
    var box = document.getElementById("discovery-list");
    var d = state.discovery;
    if (!box) return;
    clearNode(box);
    if (!d) {
      box.appendChild(el("div", { className: "small", textContent: "..." }));
      return;
    }

    var paseoRow = el("div", { className: "list-item row-between" }, [
      el("div", null, [
        el("div", { className: "row" }, [
          el("strong", { textContent: "Paseo Desktop Host" }),
          el("span", { className: "pill pill-ok", textContent: tr("gate0Verified") }),
          el("span", {
            className: d.paseo.reachable ? "pill pill-ok" : "pill pill-neutral",
            textContent: d.paseo.reachable
              ? tr("reachable") + (d.paseo.latencyMs !== undefined ? " (" + d.paseo.latencyMs + "ms)" : "")
              : tr("notListening"),
          }),
        ]),
        el("div", { className: "small mono", textContent: d.paseo.url + (d.paseo.detail ? " · " + d.paseo.detail : "") }),
      ]),
      el("button", {
        className: "btn btn-sm btn-primary",
        type: "button",
        textContent: tr("usePaseo"),
        onClick: function () {
          if (state.enabledBackends.indexOf("paseo") === -1) {
            state.enabledBackends.push("paseo");
          }
          state.selectedBackend = "paseo";
          renderBackendChoiceUi();
          saveBackendSettings();
        },
      }),
    ]);
    box.appendChild(paseoRow);

    if (d.opencode) {
      var opencodeRow = el("div", { className: "list-item row-between" }, [
        el("div", null, [
          el("div", { className: "row" }, [
            el("strong", { textContent: "OpenCode Server (opencode serve)" }),
            el("span", { className: "pill pill-info", textContent: tr("contractVerified") }),
            el("span", {
              className: d.opencode.reachable ? "pill pill-ok" : "pill pill-neutral",
              textContent: d.opencode.reachable
                ? tr("reachable") + (d.opencode.latencyMs !== undefined ? " (" + d.opencode.latencyMs + "ms)" : "")
                : tr("notListening"),
            }),
          ]),
          el("div", { className: "small mono", textContent: d.opencode.url + (d.opencode.detail ? " · " + d.opencode.detail : "") }),
        ]),
        el("button", {
          className: "btn btn-sm btn-primary",
          type: "button",
          textContent: tr("useOpenCode"),
          onClick: function () {
            if (state.enabledBackends.indexOf("opencode") === -1) {
              state.enabledBackends.push("opencode");
            }
            state.selectedBackend = "opencode";
            renderBackendChoiceUi();
            saveBackendSettings();
          },
        }),
      ]);
      box.appendChild(opencodeRow);
    }

    if (d.qwen) {
      var qwenRow = el("div", { className: "list-item row-between" }, [
        el("div", null, [
          el("div", { className: "row" }, [
            el("strong", { textContent: "Qwen Code Server (qwen serve)" }),
            el("span", { className: "pill pill-info", textContent: tr("contractVerified") }),
            el("span", {
              className: d.qwen.reachable ? "pill pill-ok" : "pill pill-neutral",
              textContent: d.qwen.reachable
                ? tr("reachable") + (d.qwen.latencyMs !== undefined ? " (" + d.qwen.latencyMs + "ms)" : "")
                : tr("notListening"),
            }),
          ]),
          el("div", { className: "small mono", textContent: d.qwen.url + (d.qwen.detail ? " · " + d.qwen.detail : "") }),
        ]),
        el("button", {
          className: "btn btn-sm btn-primary",
          type: "button",
          textContent: tr("useQwen"),
          onClick: function () {
            if (state.enabledBackends.indexOf("qwen") === -1) {
              state.enabledBackends.push("qwen");
            }
            state.selectedBackend = "qwen";
            renderBackendChoiceUi();
            saveBackendSettings();
          },
        }),
      ]);
      box.appendChild(qwenRow);
    }

    (d.engines || []).forEach(function (eng) {
      var verPill = eng.verification === "gate0_verified"
        ? el("span", { className: "pill pill-ok", textContent: tr("gate0Verified") })
        : el("span", { className: "pill pill-warn", textContent: tr("customUnverified") });
      var instPill = eng.installed
        ? el("span", { className: "pill pill-info", textContent: tr("installed") })
        : el("span", { className: "pill pill-neutral", textContent: tr("notFound") });
      var actionBtn = null;
      if (eng.source === "preset" && !eng.configured) {
        actionBtn = el("button", {
          className: "btn btn-sm",
          type: "button",
          textContent: tr("addPreset"),
          onClick: function () {
            if (!state.customEnginesDraft.some(function (x) { return x.id === eng.id; })) {
              state.customEnginesDraft.push({
                id: eng.id,
                name: eng.name,
                command: eng.command,
                args: (eng.args || []).slice(),
                presetId: eng.presetId,
              });
              if (state.enabledBackends.indexOf("acp") === -1) {
                state.enabledBackends.push("acp");
              }
              renderBackendChoiceUi();
              renderCustomEnginesDraft();
              showToast("Added " + eng.name + " — click Save & Apply Backend", false);
            }
          },
        });
      } else if (eng.configured) {
        actionBtn = el("span", { className: "pill pill-ok", textContent: tr("configured") });
      }
      box.appendChild(
        el("div", { className: "list-item row-between" }, [
          el("div", null, [
            el("div", { className: "row" }, [
              el("strong", { textContent: eng.name }),
              verPill,
              instPill,
            ]),
            el("div", { className: "small mono", textContent: eng.resolvedPath || (eng.command + (eng.args.length ? " " + eng.args.join(" ") : "")) }),
          ]),
          actionBtn,
        ])
      );
    });
  }

  function renderCapabilityCard() {
    var s = state.status;
    var body = document.getElementById("capability-card-body");
    var pill = document.getElementById("cap-continuity-pill");
    if (!s || !s.capabilities || !body) return;
    var cap = s.capabilities;
    var isLive = cap.continuityMode === "live_desktop";
    pill.className = isLive ? "pill pill-ok" : "pill pill-neutral";
    pill.textContent = isLive ? tr("liveDesktop") : tr("headlessLocal");

    clearNode(body);

    var metaRows = el("div", { className: "list-item" }, [
      el("div", { className: "small" }, [
        el("strong", { textContent: tr("protocolSource") + ": " }),
        document.createTextNode(cap.protocolSummary),
      ]),
      el("div", { className: "small" }, [
        el("strong", { textContent: tr("deleteSemantics") + ": " }),
        document.createTextNode(cap.deleteSemantics === "archive" ? tr("deleteArchive") : tr("deleteHard")),
      ]),
    ]);
    body.appendChild(metaRows);

    if (Array.isArray(cap.connectors) && cap.connectors.length >= 2) {
      body.appendChild(el("h3", { textContent: tr("mountedConnectors") }));
      cap.connectors.forEach(function (conn) {
        var online = conn.status === "online";
        var connLive = conn.continuityMode === "live_desktop";
        body.appendChild(
          el("div", { className: "list-item row-between" }, [
            el("div", null, [
              el("div", { className: "row" }, [
                el("strong", { textContent: conn.displayName }),
                el("span", {
                  className: online ? "pill pill-ok" : "pill pill-danger",
                  textContent: online ? tr("connectorOnline") : tr("connectorOffline"),
                }),
                el("span", {
                  className: connLive ? "pill pill-ok" : "pill pill-neutral",
                  textContent: connLive ? tr("liveDesktop") : tr("headlessLocal"),
                }),
              ]),
              el("div", {
                className: "small",
                textContent: conn.error ? conn.protocolSummary + " — " + conn.error : conn.protocolSummary,
              }),
            ]),
            el("span", { className: "small mono", textContent: conn.connectorId }),
          ])
        );
      });
    }

    if (s.engines && s.engines.length > 0) {
      var engRow = el("div", { className: "row" });
      s.engines.forEach(function (eng) {
        var verCls =
          eng.verification === "gate0_verified"
            ? "pill pill-ok"
            : eng.verification === "contract_verified"
              ? "pill pill-info"
              : "pill pill-warn";
        var verLabel =
          eng.verification === "gate0_verified"
            ? tr("gate0Verified")
            : eng.verification === "contract_verified"
              ? tr("contractVerified")
              : tr("customUnverified");
        engRow.appendChild(
          el("span", {
            className: verCls,
            textContent:
              eng.name +
              " · " +
              verLabel +
              (eng.modelsCount > 0 ? " (" + eng.modelsCount + " models)" : ""),
          })
        );
      });
      body.appendChild(engRow);
    }

    function levelBadge(level) {
      if (level === "native") return el("span", { className: "pill pill-ok", textContent: tr("levelNative") });
      if (level === "emulated") return el("span", { className: "pill pill-info", textContent: tr("levelEmulated") });
      if (level === "partial") return el("span", { className: "pill pill-warn", textContent: tr("levelPartial") });
      return el("span", { className: "pill pill-danger", textContent: tr("levelUnsupported") });
    }

    ["L0", "L1", "L2"].forEach(function (tier) {
      body.appendChild(el("h3", { textContent: tr("tier" + tier) }));
      var tbl = el("table", { className: "cap-table" });
      var tbody = document.createElement("tbody");
      CAP_META.filter(function (m) { return m.tier === tier; }).forEach(function (m) {
        var item = cap.capabilities[m.key] || { level: "unsupported" };
        tbody.appendChild(
          el("tr", null, [
            el("td", { className: "mono", textContent: m.id }),
            el("td", { textContent: state.lang === "zh" ? m.zh : m.en }),
            el("td", null, [levelBadge(item.level)]),
            el("td", { className: "small", textContent: item.reason || "—" }),
          ])
        );
      });
      tbl.appendChild(tbody);
      body.appendChild(tbl);
    });
  }

  function renderRelayStatusBox() {
    var s = state.status;
    var box = document.getElementById("relay-status-box");
    if (!s || !box) return;
    clearNode(box);
    var rp = relayPillInfo(s.relay.enabled ? s.relay.status : "stopped");
    var pillEl = el("span", { className: rp.cls }, [
      el("span", { className: rp.dot }),
      document.createTextNode(rp.label),
    ]);
    box.appendChild(
      el("div", { className: "list-item" }, [
        el("div", { className: "row-between" }, [
          pillEl,
          el("span", { className: "small mono", textContent: tr("channelIdLabel") + ": " + s.channelId }),
        ]),
        s.relay.detail ? el("div", { className: "small", textContent: s.relay.detail }) : null,
        s.relay.clientUrl
          ? el("div", null, [
              el("div", { className: "small", textContent: tr("clientRelayLabel") }),
              el("div", { className: "code-box", textContent: s.relay.clientUrl }),
              el("button", {
                className: "btn btn-sm",
                type: "button",
                textContent: tr("copyRelayUrl"),
                onClick: function () { copyText(s.relay.clientUrl); },
              }),
            ])
          : null,
      ])
    );
  }

  function renderHostMeta() {
    var s = state.status;
    var box = document.getElementById("host-meta-box");
    if (!s || !box) return;
    clearNode(box);
    box.appendChild(
      el("div", { className: "code-box", textContent:
        "Daemon ID: " + s.daemonId +
        " | Version: " + s.daemonVersion +
        " | Protocol: v" + s.protocolVersion +
        " | Node: " + s.nodeVersion +
        " | Platform: " + s.platform +
        "\nData Dir: " + s.dataDir + " (config.json mode 0600)"
      })
    );
  }

  function renderLogs(logs) {
    var viewer = document.getElementById("logs-viewer");
    if (!viewer) return;
    clearNode(viewer);
    if (!logs || logs.length === 0) {
      viewer.appendChild(el("div", { className: "log-line", textContent: "(no logs yet)" }));
      return;
    }
    logs.forEach(function (entry) {
      var ts = new Date(entry.ts).toLocaleTimeString();
      var cls = "log-line";
      if (entry.level === "warn") cls += " log-warn";
      if (entry.level === "error") cls += " log-error";
      viewer.appendChild(
        el("div", { className: cls }, [
          el("span", { className: "log-meta", textContent: "[" + ts + "] [" + entry.category + "]" }),
          document.createTextNode(entry.message),
        ])
      );
    });
    viewer.scrollTop = viewer.scrollHeight;
  }

  function refreshLogs() {
    var lvl = document.getElementById("log-level-filter").value;
    var url = "/api/logs?limit=200" + (lvl ? "&level=" + encodeURIComponent(lvl) : "");
    return apiGet(url).then(function (data) {
      renderLogs(data.logs || []);
    });
  }

  function refreshDiscovery() {
    return apiGet("/api/discovery").then(function (data) {
      state.discovery = data.discovery;
      renderDiscovery();
      if (!state.wizInitialized) {
        initWizardSelection();
      }
      renderWizardStep1();
    });
  }

  function issueFreshQr(explicitIface) {
    var iface = explicitIface;
    if (!iface) {
      var wizSel = document.getElementById("wiz-qr-iface");
      var advSel = document.getElementById("qr-iface-select");
      if (state.viewMode === "wizard" && wizSel && wizSel.value) {
        iface = wizSel.value;
      } else if (advSel && advSel.value) {
        iface = advSel.value;
      }
    }
    return apiPost("/api/pairing/issue", iface ? { interfaceUrl: iface } : {}).then(function (data) {
      state.offer = data.offer;
      renderPairingOffer();
    });
  }

  function setViewMode(mode) {
    state.viewMode = mode === "wizard" ? "wizard" : "advanced";
    state.viewModeChosen = true;
    var wizEl = document.getElementById("wizard-shell");
    var advEl = document.getElementById("advanced-shell");
    if (wizEl) wizEl.classList.toggle("hidden", state.viewMode !== "wizard");
    if (advEl) advEl.classList.toggle("hidden", state.viewMode !== "advanced");
    setText("btn-view-mode", state.viewMode === "wizard" ? "viewAdvanced" : "viewWizard");
    if (state.viewMode === "wizard") {
      if (state.discovery) {
        initWizardSelection();
      }
      renderWizardStep1();
      renderWizardStep2();
      if (state.wizardStep === 3 && !state.offer) {
        issueFreshQr().catch(function () {});
      }
    }
  }

  function setWizardStep(step) {
    state.wizardStep = step;
    [1, 2, 3].forEach(function (n) {
      var pill = document.getElementById("wiz-pill-" + n);
      var panel = document.getElementById("wiz-step-" + n);
      if (pill) {
        pill.classList.toggle("active", n === step);
        pill.classList.toggle("done", n < step);
      }
      if (panel) panel.classList.toggle("active", n === step);
    });
    if (step === 3) {
      issueFreshQr().catch(function () {});
    }
  }

  function buildWizardCatalogItems() {
    var d = state.discovery;
    var s = state.status;
    if (!d || !s) return [];
    var items = [];
    items.push({
      key: "bridge:paseo",
      kind: "paseo",
      name: tr("choicePaseoTitle"),
      detected: Boolean(d.paseo.reachable && d.paseo.bridgeAvailable),
      badge: d.paseo.reachable ? tr("wizExternalReuse") : tr("notListening"),
      badgeCls: d.paseo.reachable ? "pill pill-ok" : "pill pill-neutral",
      tier: "gate0_verified",
      detail: d.paseo.url,
    });
    var ocDetected = Boolean(d.opencode.bridgeAvailable && (d.opencode.reachable || d.opencode.cliInstalled));
    items.push({
      key: "bridge:opencode",
      kind: "opencode",
      name: tr("choiceOpenCodeTitle"),
      detected: ocDetected,
      needsManaged: Boolean(!d.opencode.reachable && d.opencode.cliInstalled),
      badge: d.opencode.reachable
        ? tr("wizExternalReuse")
        : d.opencode.cliInstalled
          ? tr("wizManagedReady")
          : tr("notFound"),
      badgeCls: d.opencode.reachable
        ? "pill pill-ok"
        : d.opencode.cliInstalled
          ? "pill pill-info"
          : "pill pill-neutral",
      tier: "contract_verified",
      detail: d.opencode.url,
    });
    var qwDetected = Boolean(d.qwen.bridgeAvailable && (d.qwen.reachable || d.qwen.cliInstalled));
    items.push({
      key: "bridge:qwen",
      kind: "qwen",
      name: tr("choiceQwenTitle"),
      detected: qwDetected,
      needsManaged: Boolean(!d.qwen.reachable && d.qwen.cliInstalled),
      badge: d.qwen.reachable
        ? tr("wizExternalReuse")
        : d.qwen.cliInstalled
          ? tr("wizManagedReady")
          : tr("notFound"),
      badgeCls: d.qwen.reachable
        ? "pill pill-ok"
        : d.qwen.cliInstalled
          ? "pill pill-info"
          : "pill pill-neutral",
      tier: "contract_verified",
      detail: d.qwen.url,
    });
    (d.engines || []).forEach(function (eng) {
      items.push({
        key: "acp:" + eng.id,
        kind: "acp",
        engine: eng,
        name: eng.name,
        detected: Boolean(eng.installed),
        badge: eng.installed ? tr("installed") : tr("notFound"),
        badgeCls: eng.installed ? "pill pill-ok" : "pill pill-neutral",
        tier: eng.verification || "unverified_custom",
        detail: eng.command + (eng.args && eng.args.length ? " " + eng.args.join(" ") : ""),
      });
    });
    return items;
  }

  function initWizardSelection() {
    var items = buildWizardCatalogItems();
    var s = state.status;
    if (!s || items.length === 0) return;
    var nextSel = {};
    var enabled = s.config.enabledBackends || [s.config.backend];
    var anyPreSelected = false;
    items.forEach(function (it) {
      if (it.kind === "paseo" && enabled.indexOf("paseo") !== -1) {
        nextSel[it.key] = true;
        anyPreSelected = true;
      } else if (it.kind === "opencode" && enabled.indexOf("opencode") !== -1) {
        nextSel[it.key] = true;
        anyPreSelected = true;
      } else if (it.kind === "qwen" && enabled.indexOf("qwen") !== -1) {
        nextSel[it.key] = true;
        anyPreSelected = true;
      } else if (it.kind === "acp" && enabled.indexOf("acp") !== -1 && it.engine && it.engine.configured) {
        // Preserve configured ACP engines even if currently undetected on PATH so Step 1 never deletes them silently.
        nextSel[it.key] = true;
        anyPreSelected = true;
      }
    });
    if (!anyPreSelected) {
      items.forEach(function (it) {
        if (it.detected) nextSel[it.key] = true;
      });
    }
    state.wizSelected = nextSel;
    state.wizInitialized = true;
  }

  function renderWizardStep1() {
    var detBox = document.getElementById("wiz-detected-tools");
    var unBox = document.getElementById("wiz-uninstalled-tools");
    var emptyHint = document.getElementById("wiz-empty-hint");
    var moreDetails = document.getElementById("wiz-more-tools");
    var summaryEl = document.getElementById("wiz-selection-summary");
    var nextBtn = document.getElementById("btn-wiz-next-1");
    if (!detBox || !unBox) return;
    clearNode(detBox);
    clearNode(unBox);
    var items = buildWizardCatalogItems();
    if (items.length === 0) {
      detBox.appendChild(el("div", { className: "small", textContent: "..." }));
      return;
    }
    var detectedItems = items.filter(function (it) { return it.detected; });
    var otherItems = items.filter(function (it) { return !it.detected; });

    function makeToolCard(it) {
      var selected = Boolean(state.wizSelected[it.key]);
      var tierLabel =
        it.tier === "gate0_verified"
          ? tr("gate0Verified")
          : it.tier === "contract_verified"
            ? tr("contractVerified")
            : tr("customUnverified");
      var tierCls =
        it.tier === "gate0_verified"
          ? "pill pill-ok"
          : it.tier === "contract_verified"
            ? "pill pill-info"
            : "pill pill-warn";
      return el(
        "button",
        {
          className: selected ? "wiz-tool-card selected" : "wiz-tool-card",
          type: "button",
          "aria-pressed": selected ? "true" : "false",
          onClick: function () {
            state.wizSelected[it.key] = !state.wizSelected[it.key];
            renderWizardStep1();
          },
        },
        [
          el("div", { className: "row-between" }, [
            el("strong", { textContent: (selected ? "✓ " : "") + it.name }),
            el("span", { className: it.badgeCls, textContent: it.badge }),
          ]),
          el("div", { className: "row" }, [
            el("span", { className: tierCls, textContent: tierLabel }),
            el("span", { className: "small mono", textContent: it.detail }),
          ]),
        ]
      );
    }

    detectedItems.forEach(function (it) { detBox.appendChild(makeToolCard(it)); });
    otherItems.forEach(function (it) { unBox.appendChild(makeToolCard(it)); });

    if (emptyHint) {
      emptyHint.classList.toggle("hidden", detectedItems.length > 0);
      emptyHint.textContent = tr("wizEmptyHint");
    }
    if (moreDetails) {
      moreDetails.classList.toggle("hidden", otherItems.length === 0);
      if (detectedItems.length === 0 && otherItems.length > 0) {
        moreDetails.open = true;
      }
    }

    var selectedCount = items.filter(function (it) { return Boolean(state.wizSelected[it.key]); }).length;
    if (summaryEl) {
      summaryEl.textContent = selectedCount > 0
        ? String(selectedCount) + " " + tr("wizSelectedCount")
        : tr("wizPickOne");
    }
    if (nextBtn) {
      nextBtn.disabled = state.wizSaving || selectedCount === 0;
      nextBtn.textContent = state.wizSaving ? tr("wizSaving") : tr("wizNext1");
    }
  }

  function runWizardProbe() {
    var seq = ++state.wizProbeSeq;
    state.wizProbing = true;
    state.wizProbeResults = [];
    renderWizardStep2();
    return apiPost("/api/probe/all", {})
      .then(function (data) {
        if (seq !== state.wizProbeSeq) return;
        state.wizProbing = false;
        state.wizProbeResults = data.results || [];
        if (data.status) {
          state.status = data.status;
          renderHeaderAndKpis();
          renderCapabilityCard();
        }
        renderWizardStep2();
      })
      .catch(function (err) {
        if (seq !== state.wizProbeSeq) return;
        state.wizProbing = false;
        state.wizProbeResults = [
          {
            id: "probe",
            name: "Self-Check",
            kind: "acp",
            ok: false,
            latencyMs: 0,
            authRequired: false,
            error: err && err.message ? err.message : "Probe failed",
          },
        ];
        renderWizardStep2();
      });
  }

  function applyWizardStep1AndProbe() {
    var items = buildWizardCatalogItems();
    var chosen = items.filter(function (it) { return Boolean(state.wizSelected[it.key]); });
    if (chosen.length === 0) {
      showToast(tr("wizPickOne"), true);
      return;
    }

    var enabledBackends = [];
    var enableAgy = false;
    var enableZcode = false;
    var customEngines = [];
    var opencodeManaged = Boolean(state.status && state.status.config.opencode.managed);
    var qwenManaged = Boolean(state.status && state.status.config.qwen.managed);

    chosen.forEach(function (it) {
      if (it.kind === "paseo") {
        if (enabledBackends.indexOf("paseo") === -1) enabledBackends.push("paseo");
      } else if (it.kind === "opencode") {
        if (enabledBackends.indexOf("opencode") === -1) enabledBackends.push("opencode");
        if (it.needsManaged) opencodeManaged = true;
      } else if (it.kind === "qwen") {
        if (enabledBackends.indexOf("qwen") === -1) enabledBackends.push("qwen");
        if (it.needsManaged) qwenManaged = true;
      } else if (it.kind === "acp" && it.engine) {
        if (enabledBackends.indexOf("acp") === -1) enabledBackends.push("acp");
        if (it.engine.id === "agy") {
          enableAgy = true;
        } else if (it.engine.id === "zcode") {
          enableZcode = true;
        } else {
          var entry = {
            id: it.engine.id,
            name: it.engine.name,
            command: it.engine.command,
            args: (it.engine.args || []).slice(),
          };
          if (it.engine.presetId) entry.presetId = it.engine.presetId;
          customEngines.push(entry);
        }
      }
    });

    var patch = {
      backend: enabledBackends[0],
      enabledBackends: enabledBackends,
    };
    if (enabledBackends.indexOf("opencode") !== -1) {
      patch.opencode = { managed: opencodeManaged };
    }
    if (enabledBackends.indexOf("qwen") !== -1) {
      patch.qwen = { managed: qwenManaged };
    }
    if (enabledBackends.indexOf("acp") !== -1) {
      var selectedAcpIds = [];
      if (enableAgy) selectedAcpIds.push("agy");
      if (enableZcode) selectedAcpIds.push("zcode");
      customEngines.forEach(function (ce) { selectedAcpIds.push(ce.id); });
      var currentDefaultEng = state.status && state.status.config && state.status.config.acp
        ? state.status.config.acp.defaultEngineId
        : null;
      var nextDefaultEng =
        currentDefaultEng && selectedAcpIds.indexOf(currentDefaultEng) !== -1
          ? currentDefaultEng
          : (selectedAcpIds[0] || null);
      patch.acp = {
        enableAgy: enableAgy,
        enableZcode: enableZcode,
        customEngines: customEngines,
        defaultEngineId: nextDefaultEng,
      };
    }

    state.wizSaving = true;
    renderWizardStep1();
    apiPost("/api/config", patch)
      .then(function (data) {
        state.wizSaving = false;
        state.status = data.status;
        syncBackendFormFromStatus();
        renderHeaderAndKpis();
        renderCapabilityCard();
        setWizardStep(2);
        return runWizardProbe();
      })
      .catch(function (err) {
        state.wizSaving = false;
        renderWizardStep1();
        showToast(err && err.message ? err.message : "Failed to apply selection", true);
      });
  }

  function renderWizardStep2() {
    var box = document.getElementById("wiz-probe-list");
    var nextBtn = document.getElementById("btn-wiz-next-2");
    var skipBtn = document.getElementById("btn-wiz-skip-2");
    var reprobeBtn = document.getElementById("btn-wiz-reprobe");
    if (!box) return;
    clearNode(box);
    if (reprobeBtn) reprobeBtn.disabled = state.wizProbing;
    if (state.wizProbing) {
      box.appendChild(el("div", { className: "notice", textContent: tr("wizProbing") }));
      if (nextBtn) nextBtn.disabled = true;
      if (skipBtn) skipBtn.classList.add("hidden");
      return;
    }

    var results = state.wizProbeResults || [];
    var anyOk = false;
    var anyFail = false;
    results.forEach(function (r) {
      if (r.ok) anyOk = true;
      else anyFail = true;
      var metaParts = [];
      if (r.latencyMs > 0) metaParts.push(String(r.latencyMs) + "ms");
      if (typeof r.modelsCount === "number" && r.modelsCount > 0) metaParts.push(String(r.modelsCount) + " models");
      if (r.managedState === "managed") metaParts.push(tr("wizManagedTag"));
      else if (r.managedState === "external") metaParts.push(tr("wizExternalTag"));
      if (r.capabilities && r.capabilities.supportsImages === false) metaParts.push(tr("wizNoImagesNote"));

      var children = [
        el("div", { className: "row-between" }, [
          el("strong", { textContent: r.name }),
          el("span", {
            className: r.ok ? "pill pill-ok" : "pill pill-danger",
            textContent: r.ok ? tr("wizPassBadge") : tr("wizFailBadge"),
          }),
        ]),
      ];
      if (metaParts.length > 0) {
        children.push(el("div", { className: "small", textContent: metaParts.join(" · ") }));
      }
      if (!r.ok) {
        if (r.authRequired) {
          var authSuffix =
            r.authMethods && r.authMethods.length > 0 ? " (" + r.authMethods.join(", ") + ")" : "";
          children.push(el("div", { className: "warn-box", textContent: tr("wizAuthHint") + authSuffix }));
        }
        if (r.error) {
          children.push(el("div", { className: "small mono", textContent: r.error }));
        }
      }
      box.appendChild(el("div", { className: "list-item" }, children));
    });

    if (nextBtn) {
      nextBtn.disabled = !anyOk;
    }
    if (skipBtn) {
      skipBtn.classList.toggle("hidden", anyOk || !anyFail);
    }
  }

  function refreshStatus(syncForm) {
    return apiGet("/api/status").then(function (data) {
      state.status = data.status;
      if (!state.langSaving && state.status && state.status.config && state.status.config.ui) {
        state.lang = state.status.config.ui.language === "zh" ? "zh" : "en";
      }
      applyStaticTranslations();
      renderHeaderAndKpis();
      renderDevices();
      renderCapabilityCard();
      renderRelayStatusBox();
      renderHostMeta();
      if (syncForm) syncBackendFormFromStatus();
      if (state.status.discovery) {
        state.discovery = state.status.discovery;
        renderDiscovery();
      }
      if (!state.viewModeChosen) {
        var explicitAdvHash =
          window.location.hash === "#backend" ||
          window.location.hash === "#relay" ||
          window.location.hash === "#diagnostics" ||
          window.location.hash === "#advanced";
        var hasPaired = (state.status.pairedClients || []).length > 0;
        setViewMode(!hasPaired && !explicitAdvHash ? "wizard" : "advanced");
      }
    });
  }

  function saveBackendSettings() {
    var paseoPassRaw = document.getElementById("paseo-pass-input").value.trim();
    var paseoPatch = {
      url: document.getElementById("paseo-url-input").value.trim(),
      allowInsecureRemote: document.getElementById("paseo-insecure-check").checked,
      passwordPatch: paseoPassRaw
        ? { mode: "set", value: paseoPassRaw }
        : state.clearPaseoPass
          ? { mode: "clear" }
          : { mode: "keep" },
    };
    var opencodePassRaw = document.getElementById("opencode-pass-input").value.trim();
    var opencodeUserRaw = document.getElementById("opencode-user-input").value.trim();
    var opencodePatch = {
      url: document.getElementById("opencode-url-input").value.trim(),
      username: opencodeUserRaw ? opencodeUserRaw : null,
      managed: document.getElementById("opencode-managed-check").checked,
      allowInsecureRemote: document.getElementById("opencode-insecure-check").checked,
      passwordPatch: opencodePassRaw
        ? { mode: "set", value: opencodePassRaw }
        : state.clearOpenCodePass
          ? { mode: "clear" }
          : { mode: "keep" },
    };
    var qwenTokenRaw = document.getElementById("qwen-token-input").value.trim();
    var qwenPatch = {
      url: document.getElementById("qwen-url-input").value.trim(),
      managed: document.getElementById("qwen-managed-check").checked,
      allowInsecureRemote: document.getElementById("qwen-insecure-check").checked,
      tokenPatch: qwenTokenRaw
        ? { mode: "set", value: qwenTokenRaw }
        : state.clearQwenToken
          ? { mode: "clear" }
          : { mode: "keep" },
    };
    var acpPatch = {
      enableAgy: document.getElementById("acp-enable-agy").checked,
      agyCommand: document.getElementById("acp-agy-cmd").value.trim() || "agy",
      enableZcode: document.getElementById("acp-enable-zcode").checked,
      customEngines: state.customEnginesDraft,
      defaultEngineId: document.getElementById("acp-default-engine").value || null,
    };
    return apiPost("/api/config", {
      backend: state.selectedBackend,
      enabledBackends: state.enabledBackends,
      paseo: paseoPatch,
      opencode: opencodePatch,
      qwen: qwenPatch,
      acp: acpPatch,
    })
      .then(function (data) {
        state.status = data.status;
        syncBackendFormFromStatus();
        renderHeaderAndKpis();
        renderCapabilityCard();
        renderRelayStatusBox();
        showToast(tr("saved"), false);
      })
      .catch(function (err) {
        showToast(err.message, true);
      });
  }

  function switchTab(tabName) {
    state.activeTab = tabName;
    ["pairing", "backend", "relay", "diagnostics"].forEach(function (name) {
      var btn = document.getElementById("tab-btn-" + name);
      var panel = document.getElementById("panel-" + name);
      if (btn) btn.classList.toggle("active", name === tabName);
      if (panel) panel.classList.toggle("active", name === tabName);
    });
    if (tabName === "diagnostics") {
      void refreshLogs();
    }
    if (tabName === "backend" && !state.discovery) {
      void refreshDiscovery();
    }
  }

  function bindEvents() {
    ["pairing", "backend", "relay", "diagnostics"].forEach(function (name) {
      var btn = document.getElementById("tab-btn-" + name);
      if (btn) btn.addEventListener("click", function () { switchTab(name); });
    });

    document.getElementById("btn-view-mode").addEventListener("click", function () {
      setViewMode(state.viewMode === "wizard" ? "advanced" : "wizard");
    });
    document.getElementById("wiz-pill-1").addEventListener("click", function () { setWizardStep(1); });
    document.getElementById("wiz-pill-2").addEventListener("click", function () {
      if (state.wizardStep === 1) {
        applyWizardStep1AndProbe();
      } else {
        setWizardStep(2);
      }
    });
    document.getElementById("wiz-pill-3").addEventListener("click", function () {
      if (state.wizardStep === 1 && state.wizProbeResults.length === 0) {
        applyWizardStep1AndProbe();
      } else {
        setWizardStep(3);
      }
    });
    document.getElementById("btn-wiz-rescan").addEventListener("click", function () {
      refreshDiscovery().then(function () { showToast("Local scan updated", false); }).catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("btn-wiz-next-1").addEventListener("click", applyWizardStep1AndProbe);
    document.getElementById("btn-wiz-reprobe").addEventListener("click", function () {
      runWizardProbe().catch(function () {});
    });
    document.getElementById("btn-wiz-back-2").addEventListener("click", function () { setWizardStep(1); });
    document.getElementById("btn-wiz-next-2").addEventListener("click", function () { setWizardStep(3); });
    document.getElementById("btn-wiz-skip-2").addEventListener("click", function () { setWizardStep(3); });
    document.getElementById("btn-wiz-back-3").addEventListener("click", function () { setWizardStep(2); });
    document.getElementById("btn-wiz-refresh-qr").addEventListener("click", function () {
      var wizSel = document.getElementById("wiz-qr-iface");
      issueFreshQr(wizSel && !wizSel.classList.contains("hidden") ? wizSel.value : undefined).catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("wiz-qr-iface").addEventListener("change", function () {
      var val = document.getElementById("wiz-qr-iface").value;
      var advSel = document.getElementById("qr-iface-select");
      if (advSel) advSel.value = val;
      issueFreshQr(val).catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("btn-wiz-copy-uri").addEventListener("click", function () {
      if (state.offer) copyText(state.offer.uri);
    });
    document.getElementById("btn-wiz-finish").addEventListener("click", function () {
      setViewMode("advanced");
      switchTab("pairing");
    });
    document.getElementById("btn-wiz-open-relay").addEventListener("click", function () {
      setViewMode("advanced");
      switchTab("relay");
    });

    document.getElementById("btn-lang").addEventListener("click", function () {
      var nextLang = state.lang === "zh" ? "en" : "zh";
      state.lang = nextLang;
      state.langSaving = true;
      applyStaticTranslations();
      renderHeaderAndKpis();
      renderDevices();
      renderDiscovery();
      renderCapabilityCard();
      renderRelayStatusBox();
      renderWizardStep1();
      renderWizardStep2();
      apiPost("/api/config", { ui: { language: nextLang } })
        .catch(function () {})
        .finally(function () { state.langSaving = false; });
    });

    document.getElementById("btn-refresh-qr").addEventListener("click", function () {
      issueFreshQr().catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("qr-iface-select").addEventListener("change", function () {
      var val = document.getElementById("qr-iface-select").value;
      var wizSel = document.getElementById("wiz-qr-iface");
      if (wizSel) wizSel.value = val;
      issueFreshQr(val).catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("btn-copy-uri").addEventListener("click", function () {
      if (state.offer) copyText(state.offer.uri);
    });
    document.getElementById("btn-copy-relay-url").addEventListener("click", function () {
      if (state.offer && state.offer.relayUrl) copyText(state.offer.relayUrl);
    });
    document.getElementById("btn-save-host-name").addEventListener("click", function () {
      var val = document.getElementById("host-name-input").value.trim();
      if (!val) return;
      apiPost("/api/config", { daemonName: val })
        .then(function () { return refreshStatus(false); })
        .then(function () { return issueFreshQr(); })
        .then(function () { showToast(tr("saved"), false); })
        .catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("btn-refresh-devices").addEventListener("click", function () {
      refreshStatus(false).catch(function (err) { showToast(err.message, true); });
    });

    document.getElementById("choice-acp").addEventListener("click", function () {
      toggleConnectorSelection("acp");
    });
    document.getElementById("choice-paseo").addEventListener("click", function () {
      toggleConnectorSelection("paseo");
    });
    document.getElementById("choice-opencode").addEventListener("click", function () {
      toggleConnectorSelection("opencode");
    });
    document.getElementById("choice-qwen").addEventListener("click", function () {
      toggleConnectorSelection("qwen");
    });
    document.getElementById("acp-enable-agy").addEventListener("change", renderDefaultEngineSelect);
    document.getElementById("acp-enable-zcode").addEventListener("change", renderDefaultEngineSelect);
    document.getElementById("paseo-pass-input").addEventListener("input", function () {
      state.clearPaseoPass = false;
    });
    document.getElementById("opencode-pass-input").addEventListener("input", function () {
      state.clearOpenCodePass = false;
    });
    document.getElementById("qwen-token-input").addEventListener("input", function () {
      state.clearQwenToken = false;
    });
    document.getElementById("relay-token-input").addEventListener("input", function () {
      state.clearRelayToken = false;
    });
    document.getElementById("btn-clear-paseo-pass").addEventListener("click", function () {
      state.clearPaseoPass = true;
      document.getElementById("paseo-pass-input").value = "";
      showToast("Marked saved password for removal — click Save & Apply Backend", false);
    });
    document.getElementById("btn-clear-opencode-pass").addEventListener("click", function () {
      state.clearOpenCodePass = true;
      document.getElementById("opencode-pass-input").value = "";
      showToast("Marked saved OpenCode password for removal — click Save & Apply Backend", false);
    });
    document.getElementById("btn-clear-qwen-token").addEventListener("click", function () {
      state.clearQwenToken = true;
      document.getElementById("qwen-token-input").value = "";
      showToast("Marked saved Qwen token for removal — click Save & Apply Backend", false);
    });
    document.getElementById("btn-add-custom-engine").addEventListener("click", function () {
      var id = document.getElementById("new-eng-id").value.trim().toLowerCase();
      var name = document.getElementById("new-eng-name").value.trim() || id;
      var command = document.getElementById("new-eng-cmd").value.trim();
      var argsRaw = document.getElementById("new-eng-args").value.trim();
      var args = argsRaw ? argsRaw.split(/\s+/).filter(Boolean) : [];
      if (!id || !command) {
        showToast("Engine ID and command are required", true);
        return;
      }
      if (state.customEnginesDraft.some(function (e) { return e.id === id; })) {
        showToast("Duplicate engine ID: " + id, true);
        return;
      }
      state.customEnginesDraft.push({ id: id, name: name, command: command, args: args });
      document.getElementById("new-eng-id").value = "";
      document.getElementById("new-eng-name").value = "";
      document.getElementById("new-eng-cmd").value = "";
      document.getElementById("new-eng-args").value = "";
      renderCustomEnginesDraft();
    });
    document.getElementById("btn-save-backend").addEventListener("click", saveBackendSettings);
    document.getElementById("btn-rescan-local").addEventListener("click", function () {
      refreshDiscovery().then(function () { showToast("Local scan updated", false); }).catch(function (err) { showToast(err.message, true); });
    });

    document.getElementById("btn-relay-mode-cf").addEventListener("click", function () {
      document.getElementById("relay-guide-cf").classList.remove("hidden");
      document.getElementById("relay-guide-docker").classList.add("hidden");
      document.getElementById("btn-relay-mode-cf").classList.add("btn-primary");
      document.getElementById("btn-relay-mode-docker").classList.remove("btn-primary");
    });
    document.getElementById("btn-relay-mode-docker").addEventListener("click", function () {
      document.getElementById("relay-guide-docker").classList.remove("hidden");
      document.getElementById("relay-guide-cf").classList.add("hidden");
      document.getElementById("btn-relay-mode-docker").classList.add("btn-primary");
      document.getElementById("btn-relay-mode-cf").classList.remove("btn-primary");
    });
    document.getElementById("btn-copy-cf").addEventListener("click", function () {
      copyText(document.getElementById("cf-commands").textContent);
    });
    document.getElementById("btn-copy-docker").addEventListener("click", function () {
      copyText(document.getElementById("docker-commands").textContent);
    });
    document.getElementById("btn-clear-relay-token").addEventListener("click", function () {
      state.clearRelayToken = true;
      document.getElementById("relay-token-input").value = "";
      showToast("Marked saved relay token for removal — click Save & Apply Relay", false);
    });
    document.getElementById("btn-save-relay").addEventListener("click", function () {
      var enabled = document.getElementById("relay-enabled-check").checked;
      var baseUrl = document.getElementById("relay-url-input").value.trim();
      var tokenRaw = document.getElementById("relay-token-input").value.trim();
      apiPost("/api/config", {
        relay: {
          enabled: enabled,
          baseUrl: baseUrl || null,
          tokenPatch: tokenRaw
            ? { mode: "set", value: tokenRaw }
            : state.clearRelayToken
              ? { mode: "clear" }
              : { mode: "keep" },
        },
      })
        .then(function (data) {
          state.status = data.status;
          syncBackendFormFromStatus();
          renderHeaderAndKpis();
          renderRelayStatusBox();
          return issueFreshQr();
        })
        .then(function () { showToast(tr("saved"), false); })
        .catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("btn-probe-relay").addEventListener("click", function () {
      var url = document.getElementById("relay-url-input").value.trim();
      var resultBox = document.getElementById("relay-probe-result");
      clearNode(resultBox);
      resultBox.appendChild(el("div", { className: "small", textContent: "..." }));
      apiPost("/api/relay/probe", url ? { baseUrl: url } : {})
        .then(function (data) {
          clearNode(resultBox);
          var p = data.probe;
          resultBox.appendChild(
            el("div", { className: p.ok ? "notice" : "warn-box" }, [
              el("strong", { textContent: (p.ok ? tr("probeOk") : tr("probeFail")) + " (" + p.latencyMs + "ms)" }),
              el("div", { className: "small mono", textContent: (p.healthUrl || "") + (p.error ? " — " + p.error : "") }),
            ])
          );
          return refreshStatus(false);
        })
        .catch(function (err) {
          clearNode(resultBox);
          showToast(err.message, true);
        });
    });

    document.getElementById("btn-probe-backend").addEventListener("click", function () {
      apiPost("/api/diagnostics/probe", {})
        .then(function (data) {
          state.status = data.status;
          renderCapabilityCard();
          return refreshLogs();
        })
        .then(function () { showToast("Backend probe complete", false); })
        .catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("btn-refresh-logs").addEventListener("click", function () {
      refreshLogs().catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("log-level-filter").addEventListener("change", function () {
      refreshLogs().catch(function () {});
    });
    document.getElementById("btn-clear-logs").addEventListener("click", function () {
      apiPost("/api/logs/clear", {}).then(function () { return refreshLogs(); }).catch(function () {});
    });
    document.getElementById("btn-quit-daemon").addEventListener("click", function () {
      if (!window.confirm(tr("quitConfirm"))) return;
      apiPost("/api/daemon/quit", {})
        .then(function () { showToast("Daemon shutting down...", false); })
        .catch(function (err) { showToast(err.message, true); });
    });
  }

  bindEvents();
  if (window.location.hash === "#pairing") {
    switchTab("pairing");
  }

  refreshStatus(true)
    .then(function () { return issueFreshQr(); })
    .then(function () { return refreshDiscovery(); })
    .catch(function (err) { showToast(err && err.message ? err.message : "Init failed", true); });

  state.countdownTimer = setInterval(renderPairingCountdown, 1000);
  state.logTimer = setInterval(function () {
    if (document.getElementById("log-autorefresh-check").checked && state.activeTab === "diagnostics") {
      refreshLogs().catch(function () {});
    }
    if (state.activeTab === "pairing" || state.activeTab === "relay" || (state.viewMode === "wizard" && state.wizardStep === 3)) {
      refreshStatus(false).catch(function () {});
    }
  }, 5000);
})();
`;
