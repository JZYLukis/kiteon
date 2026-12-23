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
      unpairedBadge: "Unpaired",
      offlineBadge: "Offline",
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
      cfDesc: "Run these commands inside relay/ (portable/standalone bundle) or packages/relay (monorepo) — works on Cloudflare Workers Free tier:",
      dockerDesc: "Start the non-root relay container from relay/ (or packages/relay) behind a TLS reverse proxy (Caddy/Nginx) exposing wss://:",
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
      wizToAdvanced: "Need multi-backend, logs, or custom config? Open Advanced Console",
      wizHomeTitle: "Connect Your Computer & Phone",
      wizHomeDesc: "Choose the easiest way to get started. Takes about 1 minute.",
      wizRecBadge: "Recommended",
      wizAiCardTitle: "One-Click Setup via Your AI Agent",
      wizAiCardDesc: "Copy one prompt to the AI coding assistant you already use (Claude Code, Antigravity, Cursor, Codex, OpenCode, etc.) and let it configure everything automatically.",
      wizManualCardTitle: "Guided Step-by-Step Setup",
      wizManualCardDesc: "Answer 2 quick questions about how you code on desktop, then scan a QR code on your phone.",
      wizAiTitle: "Let Your AI Agent Configure Kiteon",
      wizAiDesc: "Copy the prompt below and paste it into any AI coding assistant on this computer. No passwords or tokens are included.",
      wizAiRelayOpt: "Also help set up 4G/5G remote access away from home (optional)",
      wizCopyPrompt: "Copy Setup Prompt",
      wizAiWatching: "Listening automatically... As soon as your AI updates config.json, this page will move to QR pairing.",
      wizAiReady: "Configuration updated and verified! Opening QR pairing...",
      wizAiInvalid: "Config file changed but needs a fix: ",
      wizAiNext: "Already Configured? Go to QR →",
      wizS1Title: "How Do You Usually Code with AI on This Computer?",
      wizS1Desc: "We will match the cleanest setup without clutter.",
      wizQ1HubTitle: "Desktop Multi-Agent Hub",
      wizQ1HubDesc: "Paseo, OpenCode, Qwen Code, or Orca — syncs the exact same live desktop conversation to your phone.",
      wizQ1SingleTitle: "Single AI Coding Tool",
      wizQ1SingleDesc: "Claude Code, Codex, Antigravity, ZCode, Kimi, Qoder, CodeBuddy, Trae, or DeepSeek Harness.",
      wizQ1RecTitle: "Not Installed Yet / Help Me Choose",
      wizQ1RecDesc: "Answer 2 tiny questions and we will recommend the single best tool for you.",
      wizQ2Model: "Which AI models do you mainly use?",
      wizQ2Billing: "How do you usually access or pay for them?",
      wizQ3Net: "Where will you mainly use Kiteon?",
      wizNetLan: "Home / Office Wi-Fi first (simplest)",
      wizNetRemote: "Also on 4G/5G cellular away from home",
      wizMClaude: "Claude",
      wizMOpenai: "OpenAI GPT",
      wizMGemini: "Google Gemini",
      wizMChinese: "Qwen / Kimi / DeepSeek",
      wizMMulti: "Multiple Models",
      wizBSub: "Official Subscription",
      wizBApi: "API Key",
      wizBFree: "Free Tier / Quota",
      wizNext: "Next →",
      wizBack: "← Back",
      wizRescan: "Rescan",
      wizHubTitle: "Choose Your Desktop Hub",
      wizHubDesc: "Select the desktop workspace hub you already use (no need to re-select individual CLIs inside it).",
      wizSingleTitle: "Choose Your AI Coding Tool",
      wizSingleDesc: "Pick the tool(s) you use on this computer.",
      wizRecTitle: "Recommended Tool for Your Setup",
      wizRecDesc: "Based on your answers, here is the simplest single tool to install and connect.",
      wizMoreTools: "Show other supported tools (not detected yet)",
      wizEmptyHub: "No running or installed desktop hub was detected yet. Start Paseo / OpenCode / Qwen first and click Rescan, or go back and pick a single tool.",
      wizEmptySingle: "No supported AI coding CLI was detected yet. Expand the list below, or go back and choose Help Me Choose.",
      wizHubRunning: "Running · Recommended",
      wizHubManaged: "Installed · Auto-starts locally",
      wizHubMissing: "Not installed",
      wizToolInstalled: "Ready on this computer",
      wizToolMissing: "Not detected",
      wizHubSyncHint: "Desktop & phone stay synced in real time",
      wizSingleHint: "Start & monitor tasks directly from your phone",
      wizCopyInstall: "Copy Install Command",
      wizRecInstalled: "Detected on this computer! Ready to continue.",
      wizRecNotYet: "Install in your terminal, then click Rescan above.",
      wizNextCheck: "Next: Check & Show QR →",
      wizChecking: "Checking tool connectivity...",
      wizCheckReady: "Ready! Opening QR code...",
      wizCheckIssue: "One tool needs attention before pairing:",
      wizReprobe: "Re-check",
      wizSkip2: "Continue Anyway",
      wizPickOne: "Please select a tool to continue",
      wizAuthHint: "Sign in to this tool in your desktop terminal first, then click Re-check.",
      wizS3Title: "Scan with Kiteon Mobile",
      wizS3Desc: "Keep your phone on the same Wi-Fi, open Kiteon Mobile, and tap Scan QR.",
      wizS3DescRelay: "Remote relay is active — scan on either Wi-Fi or 4G/5G cellular.",
      wizQrWaiting: "Waiting for your phone to scan...",
      wizQrExpired: "QR code expired",
      wizQrFallbackSum: "Having trouble scanning? Alternative options",
      wizCopyUri: "Copy Pairing Link",
      wizAlreadyPairedBtn: "Continue →",
      wizS4Title: "Your Phone Is Connected!",
      wizS4Desc: "Your encrypted connection is live. You can start coding from your phone right now.",
      wizScDesktop: "Create Desktop Shortcut",
      wizScDesktopSub: "Double-click Kiteon right from your Desktop next time (no hunting for folders).",
      wizScAutoStart: "Start Quietly at Windows Login",
      wizScAutoStartSub: "Starts silently in the system tray when your computer boots (no popup window).",
      wizRemoteTitle: "Want to connect over 4G/5G away from home?",
      wizRemoteTitlePriority: "Next: Enable 4G/5G Remote Access (as selected)",
      wizRemoteDesc: "Set up your own free personal Blind Relay in 3 steps — no VPN required.",
      wizOpenRelay: "Set Up 4G/5G Relay",
      wizTrayNote: "You can close this tab anytime — Kiteon keeps running in your system tray.",
      wizFinish: "Open Full Console",
      advScTitle: "Desktop Shortcut & Auto-Start",
      advScDesc: "Keep Kiteon one click away on Windows without opening folders.",
      advScDesktop: "Create Desktop Shortcut (Kiteon)",
      advScAutoStart: "Start quietly in system tray at Windows login",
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
      unpairedBadge: "未配对",
      offlineBadge: "离线",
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
      cfDesc: "在便携/独立包的 relay/ 目录（或源码仓库 packages/relay）运行以下 3 条命令（支持 Cloudflare Workers 免费套餐）：",
      dockerDesc: "在 relay/（或 packages/relay）目录中于 TLS 反向代理（Caddy/Nginx）后启动非 root 中继容器并暴露 wss://：",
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
      viewWizard: "初次连接向导",
      wizToAdvanced: "需要多后端、能力详情或日志？切换到高级控制台",
      wizHomeTitle: "连接你的电脑与手机",
      wizHomeDesc: "选择最顺手的方式完成初次连接，大约只需 1 分钟。",
      wizRecBadge: "推荐",
      wizAiCardTitle: "AI 助手一键配置",
      wizAiCardDesc: "复制一段提示词发给你正在用的 AI 编程助手（Claude Code、Antigravity、Cursor、Codex、OpenCode 等），让它帮你自动配好一切。",
      wizManualCardTitle: "引导式人工配置",
      wizManualCardDesc: "回答 2 个简单问题，按你的日常使用习惯一步步配好工具并扫码连接。",
      wizAiTitle: "让你的 AI 助手一键配好 Kiteon",
      wizAiDesc: "复制下方提示词，直接发给你电脑上正在用的任意 AI 编程助手（提示词不含任何密码或令牌）。",
      wizAiRelayOpt: "同时帮我配好出门 4G/5G 远程连接（可选，默认先连家里 Wi-Fi）",
      wizCopyPrompt: "一键复制提示词",
      wizAiWatching: "正在自动监听配置变化… AI 助手改完 config.json 后，本页会自动进入扫码步骤。",
      wizAiReady: "已检测到 AI 助手完成配置并自检通过！正在打开二维码…",
      wizAiInvalid: "检测到配置文件已修改，但还需要修正：",
      wizAiNext: "AI 已配好，直接去扫码 →",
      wizS1Title: "你平时在电脑上怎么用 AI 编程？",
      wizS1Desc: "我们会按你的习惯精准匹配，不堆多余选项。",
      wizQ1HubTitle: "使用桌面聚合工作台",
      wizQ1HubDesc: "Paseo、OpenCode、Qwen Code 或 Orca —— 电脑和手机实时同步看同一个对话。",
      wizQ1SingleTitle: "直接使用单个 AI 编程工具",
      wizQ1SingleDesc: "Claude Code、Codex、Antigravity、ZCode、Kimi、Qoder、CodeBuddy、Trae、DeepSeek Harness 等。",
      wizQ1RecTitle: "还没装工具 / 不太确定选哪个",
      wizQ1RecDesc: "回答 2 个小问题，帮你推荐唯一最适合的 1 个工具。",
      wizQ2Model: "你平时主要用哪家的模型？",
      wizQ2Billing: "你目前是怎么使用/付费的？",
      wizQ3Net: "你主要在哪种网络下用手机连电脑？",
      wizNetLan: "先在家 / 办公室连 Wi-Fi（最简单）",
      wizNetRemote: "出门用手机 4G/5G 也要连",
      wizMClaude: "Claude",
      wizMOpenai: "OpenAI GPT",
      wizMGemini: "Google Gemini",
      wizMChinese: "国产千问 / Kimi / DeepSeek",
      wizMMulti: "多模型混用",
      wizBSub: "官方账号订阅",
      wizBApi: "通用 API Key",
      wizBFree: "先用免费额度",
      wizNext: "下一步 →",
      wizBack: "← 返回",
      wizRescan: "重新检测",
      wizHubTitle: "选择你的桌面工作台",
      wizHubDesc: "选 1 个你正在用的桌面工作台即可（无需重复勾选里面的单个工具）。",
      wizSingleTitle: "选择你的 AI 编程工具",
      wizSingleDesc: "勾选你电脑上平时在用的 1~2 个工具即可。",
      wizRecTitle: "为你推荐的最简起步工具",
      wizRecDesc: "根据你的回答，推荐先装下面这 1 个工具即可开箱使用。",
      wizMoreTools: "查看其他支持的单个工具（当前未检测到）",
      wizEmptyHub: "暂未检测到运行中或已安装的桌面工作台。请先打开 Paseo / OpenCode / Qwen 后点击「重新检测」，或返回改选「单个 AI 编程工具」。",
      wizEmptySingle: "暂未检测到已安装的 AI 编程工具。可以展开下方列表，或返回选择「还没装 / 帮我推荐」。",
      wizHubRunning: "运行中 · 推荐直连",
      wizHubManaged: "已安装 · 自动后台启动",
      wizHubMissing: "未安装",
      wizToolInstalled: "已就绪",
      wizToolMissing: "未检测到",
      wizHubSyncHint: "电脑与手机实时同步同一对话",
      wizSingleHint: "用手机直接发起任务并查看改动",
      wizCopyInstall: "复制安装命令",
      wizRecInstalled: "已检测到这个工具！直接点下一步即可连接。",
      wizRecNotYet: "在终端粘贴命令安装完成后，点右上角「重新检测」。",
      wizNextCheck: "下一步：自动检查并生成二维码 →",
      wizChecking: "正在自动检查工具连通性…",
      wizCheckReady: "工具已就绪 ✓ 正在打开二维码…",
      wizCheckIssue: "检测到以下工具需要先处理一下：",
      wizReprobe: "重新检测",
      wizSkip2: "仍然继续扫码",
      wizPickOne: "请先选择 1 个工具",
      wizAuthHint: "请先在电脑终端里打开该工具完成登录授权，再点「重新检测」。",
      wizS3Title: "用手机 Kiteon 扫一扫",
      wizS3Desc: "确保手机和电脑连着同一个 Wi-Fi，打开手机 Kiteon 点「扫码连接」。",
      wizS3DescRelay: "已开启远程盲中继，手机在 Wi-Fi 或 4G/5G 下均可直接扫码连接。",
      wizQrWaiting: "等待手机扫码连接…",
      wizQrExpired: "二维码已过期",
      wizQrFallbackSum: "扫不了？查看备用方式",
      wizCopyUri: "复制配对链接",
      wizAlreadyPairedBtn: "继续 →",
      wizS4Title: "已连上你的手机 ✓",
      wizS4Desc: "端到端加密通道已建立，现在就可以在手机上直接对话和审批改动了。",
      wizScDesktop: "在桌面创建 Kiteon 图标",
      wizScDesktopSub: "以后直接双击桌面图标就能启动，不用再找文件夹。",
      wizScAutoStart: "开机自动启动（静默后台托盘）",
      wizScAutoStartSub: "电脑开机后自动在右下角托盘待命，不会弹窗口打扰。",
      wizRemoteTitle: "出门用 4G/5G 也想连电脑？",
      wizRemoteTitlePriority: "接下来：开启出门 4G/5G 远程连接（按你刚才的选择）",
      wizRemoteDesc: "按 3 步部署自己的免费个人盲中继，无需 VPN，全程端到端加密。",
      wizOpenRelay: "配置 4G/5G 盲中继",
      wizTrayNote: "现在可以直接关闭此页面，Kiteon 会在右下角系统托盘持续运行。",
      wizFinish: "进入完整控制台",
      advScTitle: "桌面快捷方式与开机自启",
      advScDesc: "在 Windows 上一键固定 Kiteon，不再需要翻找文件夹。",
      advScDesktop: "在桌面创建 Kiteon 快捷方式",
      advScAutoStart: "开机后静默启动到系统托盘",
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
    langInitialized: false,
    langSaving: false,
    viewMode: "advanced",
    viewModeChosen: false,
    wizardScreen: "0", // "0" | "ai" | "1" | "2" | "3" | "4"
    wizardTrack: "manual", // "ai" | "manual"
    wizSurveyUsage: "hub", // "hub" | "single" | "recommend"
    wizSurveyModel: "claude",
    wizSurveyBilling: "subscription",
    wizSurveyNetwork: "lan", // "lan" | "remote"
    wizSurveyInitialized: false,
    wizSelected: {},
    wizSelectedForTrack: "",
    wizSaving: false,
    wizProbing: false,
    wizProbeSeq: 0,
    wizProbeResults: [],
    wizAiSyncPromise: null,
    wizAiWatchKind: "idle", // "idle" | "ready" | "error"
    wizAiWatchDetail: "",
    wizBaselinePairedCount: 0,
    wizQrEnteredAt: 0,
    shortcuts: null,
    shortcutsBusy: false,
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
    wizPollTimer: null,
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
    if (window.kiteonSyncOrcaCardLang) { window.kiteonSyncOrcaCardLang(state.lang); }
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
    setText("btn-wiz-to-advanced", "wizToAdvanced");
    setText("t-wiz-home-title", "wizHomeTitle");
    setText("t-wiz-home-desc", "wizHomeDesc");
    setText("t-wiz-rec-badge", "wizRecBadge");
    setText("t-wiz-ai-card-title", "wizAiCardTitle");
    setText("t-wiz-ai-card-desc", "wizAiCardDesc");
    setText("t-wiz-manual-card-title", "wizManualCardTitle");
    setText("t-wiz-manual-card-desc", "wizManualCardDesc");
    setText("t-wiz-ai-title", "wizAiTitle");
    setText("t-wiz-ai-desc", "wizAiDesc");
    setText("t-wiz-ai-relay-opt", "wizAiRelayOpt");
    setText("btn-wiz-copy-prompt", "wizCopyPrompt");
    setText("btn-wiz-ai-back", "wizBack");
    setText("btn-wiz-ai-reprobe", "wizReprobe");
    setText("btn-wiz-ai-next", "wizAiNext");
    setText("t-wiz-s1-title", "wizS1Title");
    setText("t-wiz-s1-desc", "wizS1Desc");
    setText("t-wiz-q2-model", "wizQ2Model");
    setText("t-wiz-q2-billing", "wizQ2Billing");
    setText("t-wiz-q3-net", "wizQ3Net");
    setText("btn-wiz-back-1", "wizBack");
    setText("btn-wiz-next-1", "wizNext");
    setText("btn-wiz-rescan", "wizRescan");
    setText("t-wiz-more-tools", "wizMoreTools");
    setText("btn-wiz-back-2", "wizBack");
    setText("btn-wiz-reprobe", "wizReprobe");
    setText("btn-wiz-skip-2", "wizSkip2");
    setText("t-wiz-s3-title", "wizS3Title");
    setText("t-wiz-qr-fallback-sum", "wizQrFallbackSum");
    setText("btn-wiz-refresh-qr", "refreshQr");
    setText("btn-wiz-qr-expired-refresh", "refreshQr");
    setText("btn-wiz-copy-uri", "wizCopyUri");
    setText("btn-wiz-back-3", "wizBack");
    setText("btn-wiz-already-paired", "wizAlreadyPairedBtn");
    setText("t-wiz-s4-title", "wizS4Title");
    setText("t-wiz-s4-desc", "wizS4Desc");
    setText("t-wiz-sc-desktop", "wizScDesktop");
    setText("t-wiz-sc-desktop-sub", "wizScDesktopSub");
    setText("t-wiz-sc-autostart", "wizScAutoStart");
    setText("t-wiz-sc-autostart-sub", "wizScAutoStartSub");
    setText("t-wiz-remote-desc", "wizRemoteDesc");
    setText("btn-wiz-open-relay", "wizOpenRelay");
    setText("t-wiz-tray-note", "wizTrayNote");
    setText("btn-wiz-finish", "wizFinish");
    setText("t-adv-sc-title", "advScTitle");
    setText("t-adv-sc-desc", "advScDesc");
    setText("t-adv-sc-desktop", "advScDesktop");
    setText("t-adv-sc-autostart", "advScAutoStart");
    renderWizardAll();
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

  function continuityBadgeInfo(cap) {
    if (!cap || cap.continuityMode !== "live_desktop") {
      return { cls: "pill pill-neutral", text: tr("headlessLocal"), hdrText: "Local: " + tr("headlessLocal") };
    }
    var liveItem = cap.capabilities && cap.capabilities.liveDesktopContinuity;
    if (liveItem && liveItem.level === "unsupported") {
      var reason = String(liveItem.reason || "").toLowerCase();
      var label = reason.indexOf("not paired") >= 0 ? tr("unpairedBadge") : tr("offlineBadge");
      return { cls: "pill pill-neutral", text: label, hdrText: label };
    }
    return { cls: "pill pill-ok", text: tr("liveDesktop"), hdrText: "Live: " + tr("liveDesktop") };
  }

  function renderHeaderAndKpis() {
    var s = state.status;
    if (!s) return;
    var contInfo = continuityBadgeInfo(s.capabilities);
    var cont = document.getElementById("hdr-continuity");
    cont.className = contInfo.cls;
    cont.textContent = contInfo.hdrText;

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

    var s3Desc = document.getElementById("t-wiz-s3-desc");
    if (s3Desc) {
      s3Desc.textContent = s.relay && s.relay.enabled && s.relay.status === "connected"
        ? tr("wizS3DescRelay")
        : tr("wizS3Desc");
    }

    var pairedClients = s.pairedClients || [];
    var pairedCount = pairedClients.length;
    var alreadyBtn = document.getElementById("btn-wiz-already-paired");
    if (alreadyBtn) {
      alreadyBtn.classList.toggle("hidden", pairedCount === 0);
    }
    var pairedSinceQr = pairedClients.some(function (c) {
      return typeof c.pairedAt === "number" && c.pairedAt > state.wizQrEnteredAt;
    });
    if (
      state.viewMode === "wizard" &&
      state.wizardScreen === "3" &&
      (pairedCount > state.wizBaselinePairedCount || pairedSinceQr)
    ) {
      state.wizBaselinePairedCount = pairedCount;
      setWizardScreen("4");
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
    var waitTxt = document.getElementById("t-wiz-qr-waiting");
    var waitDot = document.getElementById("wiz-qr-dot");
    var expBtn = document.getElementById("btn-wiz-qr-expired-refresh");
    if (waitTxt) {
      waitTxt.textContent = remainSec > 0 ? tr("wizQrWaiting") : tr("wizQrExpired");
    }
    if (waitDot) {
      waitDot.classList.toggle("hidden", remainSec === 0);
    }
    if (expBtn) {
      expBtn.classList.toggle("hidden", remainSec > 0);
    }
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
    var orcaBtn = document.getElementById("choice-orca");
    var acpPanel = document.getElementById("acp-settings");
    var paseoPanel = document.getElementById("paseo-settings");
    var opencodePanel = document.getElementById("opencode-settings");
    var qwenPanel = document.getElementById("qwen-settings");
    var orcaPanel = document.getElementById("orca-settings");
    var multiPill = document.getElementById("multi-backend-pill");
    var hasAcp = state.enabledBackends.indexOf("acp") !== -1;
    var hasPaseo = state.enabledBackends.indexOf("paseo") !== -1;
    var hasOpenCode = state.enabledBackends.indexOf("opencode") !== -1;
    var hasQwen = state.enabledBackends.indexOf("qwen") !== -1;
    var hasOrca = state.enabledBackends.indexOf("orca") !== -1;
    acpBtn.classList.toggle("selected", hasAcp);
    acpBtn.setAttribute("aria-pressed", hasAcp ? "true" : "false");
    paseoBtn.classList.toggle("selected", hasPaseo);
    paseoBtn.setAttribute("aria-pressed", hasPaseo ? "true" : "false");
    opencodeBtn.classList.toggle("selected", hasOpenCode);
    opencodeBtn.setAttribute("aria-pressed", hasOpenCode ? "true" : "false");
    qwenBtn.classList.toggle("selected", hasQwen);
    qwenBtn.setAttribute("aria-pressed", hasQwen ? "true" : "false");
    if (orcaBtn) { orcaBtn.classList.toggle("selected", hasOrca); orcaBtn.setAttribute("aria-pressed", hasOrca ? "true" : "false"); }
    acpPanel.classList.toggle("hidden", !hasAcp);
    paseoPanel.classList.toggle("hidden", !hasPaseo);
    opencodePanel.classList.toggle("hidden", !hasOpenCode);
    qwenPanel.classList.toggle("hidden", !hasQwen);
    if (orcaPanel) { orcaPanel.classList.toggle("hidden", !hasOrca); }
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

    if (d.orca && window.kiteonBuildOrcaDiscoveryRow) {
      box.appendChild(
        window.kiteonBuildOrcaDiscoveryRow(d.orca, state.lang, function (paired, action) {
          if (paired) {
            if (state.enabledBackends.indexOf("orca") === -1) {
              state.enabledBackends.push("orca");
            }
            renderBackendChoiceUi();
            saveBackendSettings();
          } else if (action === "local" && window.kiteonConnectLocalOrca) {
            window.kiteonConnectLocalOrca("merge", {
              lang: state.lang,
              onSuccess: function (_data, msg) { showToast(msg, false); },
              onError: function (msg) { showToast(msg, true); },
            });
          } else {
            if (state.enabledBackends.indexOf("orca") === -1) {
              state.enabledBackends.push("orca");
            }
            renderBackendChoiceUi();
            if (window.kiteonOpenOrcaManualPanel) {
              window.kiteonOpenOrcaManualPanel();
            } else {
              var panel = document.getElementById("orca-pairing-panel");
              if (panel && panel.scrollIntoView) panel.scrollIntoView({ behavior: "smooth", block: "center" });
              var pairInput = document.getElementById("orca-pair-input");
              if (pairInput && pairInput.focus) pairInput.focus();
            }
          }
        })
      );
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
    document.documentElement.lang = state.lang;
    if (window.kiteonRenderOrcaPanel) { window.kiteonRenderOrcaPanel(s, state.lang); }
    var body = document.getElementById("capability-card-body");
    var pill = document.getElementById("cap-continuity-pill");
    if (!s || !s.capabilities || !body) return;
    var cap = s.capabilities;
    var contInfo = continuityBadgeInfo(cap);
    pill.className = contInfo.cls;
    pill.textContent = contInfo.text;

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
      initSurveyDefaultsFromDiscovery();
      renderWizardAll();
    });
  }

  function refreshShortcuts() {
    return apiGet("/api/shortcuts")
      .then(function (data) {
        state.shortcuts = data.shortcuts || null;
        renderShortcutsUi();
      })
      .catch(function () {
        state.shortcuts = null;
        renderShortcutsUi();
      });
  }

  function renderShortcutsUi() {
    var sc = state.shortcuts;
    var supported = Boolean(sc && sc.supported);
    var wizCard = document.getElementById("wiz-shortcuts-card");
    var advCard = document.getElementById("adv-shortcuts-card");
    if (wizCard) wizCard.classList.toggle("hidden", !supported);
    if (advCard) advCard.classList.toggle("hidden", !supported);
    if (!supported) return;
    ["wiz-chk-desktop", "adv-chk-desktop"].forEach(function (id) {
      var box = document.getElementById(id);
      if (box) {
        box.checked = Boolean(sc.desktopShortcut);
        box.disabled = state.shortcutsBusy;
      }
    });
    ["wiz-chk-autostart", "adv-chk-autostart"].forEach(function (id) {
      var box = document.getElementById(id);
      if (box) {
        box.checked = Boolean(sc.autoStart);
        box.disabled = state.shortcutsBusy;
      }
    });
  }

  function toggleShortcutSetting(mutation) {
    if (state.shortcutsBusy) return;
    state.shortcutsBusy = true;
    renderShortcutsUi();
    apiPost("/api/shortcuts", mutation)
      .then(function (data) {
        state.shortcuts = data.shortcuts || state.shortcuts;
        showToast(tr("saved"), false);
      })
      .catch(function (err) {
        showToast(err && err.message ? err.message : "Failed to update shortcut", true);
      })
      .finally(function () {
        state.shortcutsBusy = false;
        renderShortcutsUi();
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
    if (document.body) {
      document.body.classList.toggle("onboarding-mode", state.viewMode === "wizard");
    }
    setText("btn-view-mode", state.viewMode === "wizard" ? "viewAdvanced" : "viewWizard");
    if (state.viewMode === "wizard") {
      initSurveyDefaultsFromDiscovery();
      setWizardScreen(state.wizardScreen || "0");
    }
  }

  function setWizardScreen(screen) {
    state.wizardScreen = String(screen);
    // Invalidate any in-flight save/probe transition when changing screens
    state.wizProbeSeq += 1;
    state.wizSaving = false;
    state.wizProbing = false;
    var panels = ["0", "ai", "1", "2", "3", "4"];
    panels.forEach(function (id) {
      var panel = document.getElementById("wiz-step-" + id);
      if (panel) panel.classList.toggle("active", id === state.wizardScreen);
    });
    var progressBar = document.getElementById("wiz-progress-bar");
    if (progressBar) {
      progressBar.classList.toggle("hidden", state.wizardScreen === "0");
      var stepIdx = 0;
      if (state.wizardScreen === "1" || state.wizardScreen === "ai") stepIdx = 1;
      else if (state.wizardScreen === "2") stepIdx = 2;
      else if (state.wizardScreen === "3") stepIdx = 3;
      else if (state.wizardScreen === "4") stepIdx = 4;
      [1, 2, 3, 4].forEach(function (n) {
        var dot = document.getElementById("wiz-dot-" + n);
        if (!dot) return;
        dot.classList.toggle("active", n === stepIdx);
        dot.classList.toggle("done", n < stepIdx);
      });
    }
    if (state.wizardScreen === "ai") {
      state.wizAiWatchKind = "idle";
      state.wizAiWatchDetail = "";
      renderWizardAi();
    } else if (state.wizardScreen === "1") {
      renderWizardSurvey();
    } else if (state.wizardScreen === "2") {
      initSelectionForSurveyTrack(false);
      state.wizProbeResults = [];
      renderWizardStep2();
    } else if (state.wizardScreen === "3") {
      state.wizBaselinePairedCount = state.status && state.status.pairedClients
        ? state.status.pairedClients.length
        : 0;
      state.wizQrEnteredAt = Date.now();
      issueFreshQr().catch(function (err) {
        showToast(err && err.message ? err.message : "Failed to generate QR", true);
      });
    } else if (state.wizardScreen === "4") {
      renderWizardSuccess();
      refreshShortcuts();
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
      category: "hub",
      name: "Paseo",
      detected: Boolean(d.paseo.reachable && d.paseo.bridgeAvailable),
      running: Boolean(d.paseo.reachable),
      badge: d.paseo.reachable ? tr("wizHubRunning") : tr("wizHubMissing"),
      badgeCls: d.paseo.reachable ? "pill pill-ok" : "pill pill-neutral",
      hint: tr("wizHubSyncHint"),
    });
    var ocDetected = Boolean(d.opencode.bridgeAvailable && (d.opencode.reachable || d.opencode.cliInstalled));
    items.push({
      key: "bridge:opencode",
      kind: "opencode",
      category: "hub",
      name: "OpenCode",
      detected: ocDetected,
      running: Boolean(d.opencode.reachable),
      needsManaged: Boolean(!d.opencode.reachable && d.opencode.cliInstalled),
      badge: d.opencode.reachable
        ? tr("wizHubRunning")
        : d.opencode.cliInstalled
          ? tr("wizHubManaged")
          : tr("wizHubMissing"),
      badgeCls: d.opencode.reachable
        ? "pill pill-ok"
        : d.opencode.cliInstalled
          ? "pill pill-info"
          : "pill pill-neutral",
      hint: tr("wizHubSyncHint"),
    });
    var qwDetected = Boolean(d.qwen.bridgeAvailable && (d.qwen.reachable || d.qwen.cliInstalled));
    items.push({
      key: "bridge:qwen",
      kind: "qwen",
      category: "hub",
      name: "Qwen Code",
      detected: qwDetected,
      running: Boolean(d.qwen.reachable),
      needsManaged: Boolean(!d.qwen.reachable && d.qwen.cliInstalled),
      badge: d.qwen.reachable
        ? tr("wizHubRunning")
        : d.qwen.cliInstalled
          ? tr("wizHubManaged")
          : tr("wizHubMissing"),
      badgeCls: d.qwen.reachable
        ? "pill pill-ok"
        : d.qwen.cliInstalled
          ? "pill pill-info"
          : "pill pill-neutral",
      hint: tr("wizHubSyncHint"),
    });
    var orcaInfo = d.orca || { bridgeAvailable: false, paired: false };
    var orcaPaired = Boolean(orcaInfo.paired);
    var orcaMeta = window.kiteonBuildOrcaWizardMeta
      ? window.kiteonBuildOrcaWizardMeta(orcaInfo, state.lang)
      : { badge: orcaPaired ? "Paired" : "Pairing code", badgeCls: orcaPaired ? "pill pill-ok" : "pill pill-info", hint: "orca://pair" };
    items.push({
      key: "bridge:orca",
      kind: "orca",
      category: "hub",
      name: "Orca",
      detected: Boolean(orcaInfo.bridgeAvailable && orcaPaired),
      running: orcaPaired,
      badge: orcaMeta.badge,
      badgeCls: orcaMeta.badgeCls,
      hint: orcaMeta.hint,
    });
    (d.engines || []).forEach(function (eng) {
      items.push({
        key: "acp:" + eng.id,
        kind: "acp",
        category: "single",
        engine: eng,
        name: eng.name,
        detected: Boolean(eng.installed),
        badge: eng.installed ? tr("wizToolInstalled") : tr("wizToolMissing"),
        badgeCls: eng.installed ? "pill pill-ok" : "pill pill-neutral",
        hint: tr("wizSingleHint"),
      });
    });
    return items;
  }

  function initSurveyDefaultsFromDiscovery() {
    if (state.wizSurveyInitialized || !state.discovery) return;
    var items = buildWizardCatalogItems();
    if (items.length === 0) return;
    var hasHub = items.some(function (it) { return it.category === "hub" && it.detected; });
    var hasSingle = items.some(function (it) { return it.category === "single" && it.detected; });
    if (hasHub) state.wizSurveyUsage = "hub";
    else if (hasSingle) state.wizSurveyUsage = "single";
    else state.wizSurveyUsage = "recommend";
    state.wizSurveyInitialized = true;
  }

  function getSurveyRecommendation() {
    var m = state.wizSurveyModel;
    var b = state.wizSurveyBilling;
    if (b === "api" || m === "multi") {
      return {
        key: "bridge:opencode",
        name: "OpenCode",
        installCmd: "npm install -g opencode-ai",
        reasonEn: "Open-source (MIT) multi-provider coding agent that works cleanly with API keys across Claude, OpenAI, DeepSeek, and OpenRouter, with live desktop sync.",
        reasonZh: "开源（MIT）多模型编程工作台，原生支持 OpenAI / Claude / DeepSeek / OpenRouter 等通用 API Key，并且电脑与手机实时同步同一对话。",
      };
    }
    if (m === "chinese") {
      return {
        key: "bridge:qwen",
        name: "Qwen Code",
        installCmd: "npm install -g @qwen-code/qwen-code",
        reasonEn: "Official Apache-2.0 coding CLI with generous OAuth quota and live desktop sync via Kiteon.",
        reasonZh: "阿里官方开源（Apache-2.0）编程工具，支持免费登录额度，且通过 Kiteon 可与桌面端实时同步对话。",
      };
    }
    if (m === "openai") {
      return {
        key: "acp:codex-acp",
        name: "Codex CLI",
        installCmd: "npm install -g @openai/codex @zed-industries/codex-acp",
        reasonEn: "Reuses your existing OpenAI / ChatGPT subscription directly on your computer without managing extra API keys in Kiteon.",
        reasonZh: "直接复用你现有的 ChatGPT / OpenAI 订阅登录，无需在 Kiteon 中额外填写 API Key。",
      };
    }
    if (m === "gemini") {
      return {
        key: "acp:agy",
        name: "Antigravity (agy)",
        installCmd: "agy --version",
        reasonEn: "Gate-0 verified built-in Antigravity CLI powered by Gemini models with Google account login.",
        reasonZh: "已实机验证的内置 Antigravity (agy) CLI，直接使用 Google 账号登录并原生支持 Gemini 模型。",
      };
    }
    return {
      key: "acp:claude-acp",
      name: "Claude Agent ACP",
      installCmd: "npm install -g @anthropic-ai/claude-code @agentclientprotocol/claude-agent-acp",
      reasonEn: "Reuses your existing Claude subscription login directly on your computer with zero extra keys in Kiteon.",
      reasonZh: "直接复用你电脑上现有的 Claude 账号订阅，无需在 Kiteon 里额外配置 API Key。",
    };
  }

  function initSelectionForSurveyTrack(forceReset) {
    var items = buildWizardCatalogItems();
    if (items.length === 0) return;
    if (!forceReset && state.wizSelectedForTrack === state.wizSurveyUsage) {
      return;
    }
    var nextSel = {};
    if (state.wizSurveyUsage === "hub") {
      var hubs = items.filter(function (it) { return it.category === "hub"; });
      var bestHub =
        hubs.find(function (it) { return it.running; }) ||
        hubs.find(function (it) { return it.detected; }) ||
        null;
      if (bestHub) nextSel[bestHub.key] = true;
    } else if (state.wizSurveyUsage === "single") {
      var singles = items.filter(function (it) { return it.category === "single" && it.detected; });
      if (singles.length > 0) {
        nextSel[singles[0].key] = true;
      }
    } else if (state.wizSurveyUsage === "recommend") {
      var rec = getSurveyRecommendation();
      var recItem = items.find(function (it) { return it.key === rec.key; });
      if (recItem && recItem.detected) {
        nextSel[recItem.key] = true;
      }
    }
    state.wizSelected = nextSel;
    state.wizSelectedForTrack = state.wizSurveyUsage;
  }

  function buildAiSetupPrompt() {
    var s = state.status;
    var d = state.discovery;
    var includeRelay = Boolean(
      document.getElementById("wiz-ai-include-relay") &&
      document.getElementById("wiz-ai-include-relay").checked
    );
    var cfgPath = (s && s.configPath) ? s.configPath : "~/.kiteon/daemon/config.json";
    var detectedLines = [];
    if (d) {
      if (d.paseo && d.paseo.reachable) detectedLines.push("- Paseo (running at " + d.paseo.url + ")");
      if (d.opencode && (d.opencode.reachable || d.opencode.cliInstalled)) {
        detectedLines.push("- OpenCode (" + (d.opencode.reachable ? "running" : "CLI installed") + ")");
      }
      if (d.qwen && (d.qwen.reachable || d.qwen.cliInstalled)) {
        detectedLines.push("- Qwen Code (" + (d.qwen.reachable ? "running" : "CLI installed") + ")");
      }
      if (d.orca && d.orca.paired) {
        detectedLines.push("- Orca (paired via E2EE v2)");
      }
      (d.engines || []).forEach(function (eng) {
        if (eng.installed) detectedLines.push("- " + eng.name + " (id: " + eng.id + ")");
      });
    }
    var detectedBlock = detectedLines.length > 0 ? detectedLines.join("\n") : (state.lang === "zh" ? "- 暂未检测到已安装工具" : "- None detected yet");

    if (state.lang === "zh") {
      var zhLines = [
        "请帮我配置这台电脑上的 Kiteon，让我用手机远程操控本机 AI 编程工具：",
        "",
        "【本机安全上下文（不含任何密钥）】",
        "- Kiteon 配置文件路径: " + cfgPath,
        "- 当前自动扫描到的本机工具:",
        detectedBlock,
        "",
        "【请你按顺序完成以下 3 件事】",
        "1. 确认我要接入的工具：如果本机已运行 Paseo / OpenCode / Qwen Code 这类桌面聚合工作台，请优先只接入工作台（不要把里面已包含的单个 CLI 重复配一遍）；如果不确定我主力用哪个，先问我 1 个简短问题。",
        "2. 读取并更新上述 config.json（保留原有字段、version: 1 与 ui.language: \"zh\"；不要修改 identity.json；不要在对话中让我粘贴密码或令牌）：",
        "   - 接入 Paseo: 设置 \"backend\": \"paseo\", \"enabledBackends\": [\"paseo\"]",
        "   - 接入 OpenCode: 设置 \"backend\": \"opencode\", \"enabledBackends\": [\"opencode\"], \"opencode.managed\": true",
        "   - 接入 Qwen Code: 设置 \"backend\": \"qwen\", \"enabledBackends\": [\"qwen\"], \"qwen.managed\": true",
        "   - 接入单个 ACP 工具（如 agy / zcode / claude-acp / codex-acp / kimi-acp / trae-acp / dsh-acp）: 设置 \"backend\": \"acp\", \"enabledBackends\": [\"acp\"] 并启用对应项",
      ];
      if (window.kiteonBuildOrcaAiPromptLines) {
        zhLines = zhLines.concat(window.kiteonBuildOrcaAiPromptLines(d && d.orca, "zh"));
      }
      if (includeRelay) {
        zhLines.push("3. 同时帮我配好出门 4G/5G 远程连接：引导我把 Kiteon 自带的零知识盲中继（relay/ 或 packages/relay）部署到我自己的 Cloudflare Workers 免费套餐或 Docker，并将 wss:// 地址写入 config.json 的 relay.baseUrl 且设置 relay.enabled = true（访问令牌请通过本地 config.json 0600 权限或环境变量 KITEON_RELAY_TOKEN 配置，切勿把明文令牌打印在聊天里）。");
        zhLines.push("4. 全部改完后告诉我「已配置完成，请切回浏览器的 Kiteon 页面扫码连接」（页面会自动检测配置更新并弹出二维码）。");
      } else {
        zhLines.push("3. 改完并确认 JSON 格式合法后告诉我「已配置完成，请切回浏览器的 Kiteon 页面扫码连接」（页面会自动检测配置更新并弹出二维码）。");
      }
      return zhLines.join("\n");
    }

    var enLines = [
      "Please help me configure Kiteon on this computer so I can control my local AI coding tool from Kiteon Mobile:",
      "",
      "[Safe Local Context — No Secrets Included]",
      "- Kiteon config.json path: " + cfgPath,
      "- Local tools currently detected:",
      detectedBlock,
      "",
      "[Please Do These Steps]",
      "1. Confirm which tool I use: if a multi-agent desktop hub (Paseo, OpenCode, or Qwen Code) is running, prefer connecting ONLY that hub instead of duplicating single CLIs inside it. Ask 1 short question only if ambiguous.",
      "2. Safely update config.json above (preserve version: 1 and existing fields; never touch identity.json; never ask me to paste passwords or tokens into chat):",
      "   - Paseo: set \"backend\": \"paseo\", \"enabledBackends\": [\"paseo\"]",
      "   - OpenCode: set \"backend\": \"opencode\", \"enabledBackends\": [\"opencode\"], \"opencode.managed\": true",
      "   - Qwen Code: set \"backend\": \"qwen\", \"enabledBackends\": [\"qwen\"], \"qwen.managed\": true",
      "   - Single ACP tool (agy, zcode, claude-acp, codex-acp, etc.): set \"backend\": \"acp\", \"enabledBackends\": [\"acp\"] and enable the chosen tool.",
    ];
    if (window.kiteonBuildOrcaAiPromptLines) {
      enLines = enLines.concat(window.kiteonBuildOrcaAiPromptLines(d && d.orca, "en"));
    }
    if (includeRelay) {
      enLines.push("3. Also guide me through deploying my personal zero-knowledge Blind Relay (in relay/ or packages/relay) on Cloudflare Workers Free tier or Docker, then set relay.enabled = true and relay.baseUrl = \"wss://...\" (keep the relay token local via 0600 config.json or KITEON_RELAY_TOKEN env var — never echo secrets in chat).");
      enLines.push("4. When finished, tell me to switch back to the Kiteon browser tab — it auto-detects config.json updates and shows the pairing QR code.");
    } else {
      enLines.push("3. Validate the JSON and tell me to switch back to the Kiteon browser tab — it auto-detects config.json updates and shows the pairing QR code.");
    }
    return enLines.join("\n");
  }

  function renderWizardAi() {
    var box = document.getElementById("wiz-ai-prompt");
    if (box) box.textContent = buildAiSetupPrompt();
    var watchTxt = document.getElementById("wiz-ai-watch-text");
    var watchDot = document.getElementById("wiz-ai-watch-dot");
    var watchBox = document.getElementById("wiz-ai-watch-box");
    var reprobeBtn = document.getElementById("btn-wiz-ai-reprobe");
    if (watchTxt) {
      if (state.wizAiWatchKind === "ready") {
        watchTxt.textContent = tr("wizAiReady");
      } else if (state.wizAiWatchKind === "error") {
        watchTxt.textContent = tr("wizAiInvalid") + (state.wizAiWatchDetail || "");
      } else {
        watchTxt.textContent = tr("wizAiWatching");
      }
    }
    if (watchDot) {
      watchDot.classList.toggle("hidden", state.wizAiWatchKind !== "idle");
    }
    if (watchBox) {
      watchBox.className = state.wizAiWatchKind === "error"
        ? "warn-box"
        : state.wizAiWatchKind === "ready"
          ? "notice"
          : "wiz-watch-bar";
    }
    if (reprobeBtn) {
      reprobeBtn.classList.toggle("hidden", state.wizAiWatchKind !== "error");
    }
  }

  function evaluateAiSyncOutcome(data, manualAdvance) {
    if (data.status) {
      state.status = data.status;
      syncBackendFormFromStatus();
      renderHeaderAndKpis();
      renderCapabilityCard();
    }
    if (data.changed && data.reloaded) {
      var results = data.probeResults || [];
      var firstFail = results.find(function (r) { return !r.ok; });
      var relayFail = data.relayProbe && !data.relayProbe.ok ? data.relayProbe : null;
      if (!firstFail && !relayFail) {
        state.wizAiWatchKind = "ready";
        state.wizAiWatchDetail = "";
        renderWizardAi();
        showToast(tr("wizAiReady"), false);
        setTimeout(function () {
          if (state.viewMode === "wizard" && state.wizardScreen === "ai") {
            setWizardScreen("3");
          }
        }, 650);
        return;
      }
      state.wizAiWatchKind = "error";
      state.wizAiWatchDetail = firstFail
        ? (firstFail.error || firstFail.name)
        : (relayFail && relayFail.error ? ("Relay: " + relayFail.error) : "Relay health check failed");
      renderWizardAi();
      return;
    }
    if (data.changed && !data.reloaded && data.error) {
      state.wizAiWatchKind = "error";
      state.wizAiWatchDetail = data.error;
      renderWizardAi();
      return;
    }
    if (manualAdvance) {
      setWizardScreen("3");
    }
  }

  function pollAiDiskSync(manualAdvance, forceProbe) {
    if (state.wizAiSyncPromise) {
      if (manualAdvance || forceProbe) {
        return state.wizAiSyncPromise.then(function () {
          return pollAiDiskSync(manualAdvance, forceProbe);
        });
      }
      return state.wizAiSyncPromise;
    }
    var req = apiPost("/api/onboarding/sync-disk", forceProbe ? { force: true } : {})
      .then(function (data) {
        if (forceProbe && !data.changed) {
          return apiPost("/api/probe/all", {}).then(function (probeData) {
            var relayCheck =
              probeData.status && probeData.status.relay && probeData.status.relay.enabled
                ? apiPost("/api/relay/probe", {}).then(function (r) { return r.probe; }).catch(function () { return null; })
                : Promise.resolve(null);
            return relayCheck.then(function (relayProbe) {
              evaluateAiSyncOutcome(
                {
                  changed: true,
                  reloaded: true,
                  probeResults: probeData.results || [],
                  relayProbe: relayProbe,
                  status: probeData.status,
                },
                manualAdvance
              );
            });
          });
        }
        evaluateAiSyncOutcome(data, manualAdvance);
      })
      .catch(function (err) {
        if (forceProbe) {
          state.wizAiWatchKind = "error";
          state.wizAiWatchDetail = err && err.message ? err.message : "Probe failed";
          renderWizardAi();
        } else if (manualAdvance) {
          setWizardScreen("3");
        }
      })
      .finally(function () {
        state.wizAiSyncPromise = null;
      });
    state.wizAiSyncPromise = req;
    return req;
  }

  function renderWizardSurvey() {
    var q1Box = document.getElementById("wiz-survey-q1");
    var q2Wrap = document.getElementById("wiz-survey-q2-wrap");
    var modelBox = document.getElementById("wiz-survey-model");
    var billingBox = document.getElementById("wiz-survey-billing");
    var netBox = document.getElementById("wiz-survey-network");
    if (!q1Box) return;

    clearNode(q1Box);
    var q1Options = [
      { id: "hub", title: tr("wizQ1HubTitle"), desc: tr("wizQ1HubDesc") },
      { id: "single", title: tr("wizQ1SingleTitle"), desc: tr("wizQ1SingleDesc") },
      { id: "recommend", title: tr("wizQ1RecTitle"), desc: tr("wizQ1RecDesc") },
    ];
    q1Options.forEach(function (opt) {
      var selected = state.wizSurveyUsage === opt.id;
      q1Box.appendChild(
        el(
          "button",
          {
            className: selected ? "wiz-hero-card selected" : "wiz-hero-card",
            type: "button",
            "aria-pressed": selected ? "true" : "false",
            onClick: function () {
              state.wizSurveyUsage = opt.id;
              state.wizSelectedForTrack = "";
              renderWizardSurvey();
            },
          },
          [
            el("div", null, [
              el("div", { className: "wiz-hero-card-title", textContent: (selected ? "✓ " : "") + opt.title }),
              el("div", { className: "wiz-hero-card-desc", textContent: opt.desc }),
            ]),
          ]
        )
      );
    });

    if (q2Wrap) {
      q2Wrap.classList.toggle("hidden", state.wizSurveyUsage !== "recommend");
    }

    if (modelBox) {
      clearNode(modelBox);
      [
        { id: "claude", label: tr("wizMClaude") },
        { id: "openai", label: tr("wizMOpenai") },
        { id: "gemini", label: tr("wizMGemini") },
        { id: "chinese", label: tr("wizMChinese") },
        { id: "multi", label: tr("wizMMulti") },
      ].forEach(function (opt) {
        var sel = state.wizSurveyModel === opt.id;
        modelBox.appendChild(
          el("button", {
            className: sel ? "wiz-opt-pill selected" : "wiz-opt-pill",
            type: "button",
            textContent: opt.label,
            onClick: function () {
              state.wizSurveyModel = opt.id;
              state.wizSelectedForTrack = "";
              renderWizardSurvey();
            },
          })
        );
      });
    }

    if (billingBox) {
      clearNode(billingBox);
      [
        { id: "subscription", label: tr("wizBSub") },
        { id: "api", label: tr("wizBApi") },
        { id: "free", label: tr("wizBFree") },
      ].forEach(function (opt) {
        var sel = state.wizSurveyBilling === opt.id;
        billingBox.appendChild(
          el("button", {
            className: sel ? "wiz-opt-pill selected" : "wiz-opt-pill",
            type: "button",
            textContent: opt.label,
            onClick: function () {
              state.wizSurveyBilling = opt.id;
              state.wizSelectedForTrack = "";
              renderWizardSurvey();
            },
          })
        );
      });
    }

    if (netBox) {
      clearNode(netBox);
      [
        { id: "lan", label: tr("wizNetLan") },
        { id: "remote", label: tr("wizNetRemote") },
      ].forEach(function (opt) {
        var sel = state.wizSurveyNetwork === opt.id;
        netBox.appendChild(
          el("button", {
            className: sel ? "wiz-opt-pill selected" : "wiz-opt-pill",
            type: "button",
            textContent: opt.label,
            onClick: function () {
              state.wizSurveyNetwork = opt.id;
              renderWizardSurvey();
            },
          })
        );
      });
    }
  }

  function renderWizardStep2() {
    var titleEl = document.getElementById("t-wiz-s2-title");
    var descEl = document.getElementById("t-wiz-s2-desc");
    var detBox = document.getElementById("wiz-detected-tools");
    var unBox = document.getElementById("wiz-uninstalled-tools");
    var emptyHint = document.getElementById("wiz-empty-hint");
    var moreDetails = document.getElementById("wiz-more-tools");
    var nextBtn = document.getElementById("btn-wiz-next-2");
    if (!detBox || !unBox) return;

    clearNode(detBox);
    clearNode(unBox);
    if (emptyHint) emptyHint.classList.add("hidden");
    if (moreDetails) moreDetails.classList.add("hidden");

    var items = buildWizardCatalogItems();
    if (items.length === 0) {
      detBox.appendChild(el("div", { className: "small", textContent: "..." }));
      return;
    }

    function makeCleanCard(it, singleSelectMode) {
      var selected = Boolean(state.wizSelected[it.key]);
      return el(
        "button",
        {
          className: selected ? "wiz-tool-card selected" : "wiz-tool-card",
          type: "button",
          "aria-pressed": selected ? "true" : "false",
          onClick: function () {
            if (state.wizSaving || state.wizProbing) return;
            if (singleSelectMode) {
              state.wizSelected = {};
              state.wizSelected[it.key] = true;
            } else {
              state.wizSelected[it.key] = !state.wizSelected[it.key];
            }
            state.wizProbeResults = [];
            renderWizardStep2();
          },
        },
        [
          el("div", { className: "row-between" }, [
            el("strong", { textContent: (selected ? "✓ " : "") + it.name }),
            el("span", { className: it.badgeCls, textContent: it.badge }),
          ]),
          el("div", { className: "small", textContent: it.hint }),
        ]
      );
    }

    if (state.wizSurveyUsage === "hub") {
      if (titleEl) titleEl.textContent = tr("wizHubTitle");
      if (descEl) descEl.textContent = tr("wizHubDesc");
      var hubs = items.filter(function (it) { return it.category === "hub"; });
      var anyHubDetected = hubs.some(function (it) { return it.detected; });
      hubs.forEach(function (it) { detBox.appendChild(makeCleanCard(it, true)); });
      var selectedOrca = hubs.find(function (it) { return it.kind === "orca" && state.wizSelected[it.key] && !it.running; });
      if (selectedOrca && window.kiteonBuildOrcaWizardInlineBox) {
        detBox.appendChild(
          window.kiteonBuildOrcaWizardInlineBox({
            lang: state.lang,
            onBusyChange: function (busy) {
              state.wizSaving = Boolean(busy);
              var nb = document.getElementById("btn-wiz-next-2");
              if (nb) {
                nb.disabled = state.wizSaving || state.wizProbing;
                nb.textContent = (state.wizSaving || state.wizProbing) ? tr("wizChecking") : tr("wizNextCheck");
              }
            },
            onConnected: function (_nextStatus, msg) {
              showToast(msg, false);
              setTimeout(function () {
                if (state.viewMode === "wizard" && state.wizardScreen === "2") {
                  setWizardScreen("3");
                }
              }, 450);
            },
            onError: function (msg) {
              showToast(msg, true);
            },
            onOpenManual: function () {
              setViewMode("advanced");
              switchTab("backend");
              if (state.enabledBackends.indexOf("orca") === -1) {
                state.enabledBackends.push("orca");
              }
              renderBackendChoiceUi();
              if (window.kiteonOpenOrcaManualPanel) window.kiteonOpenOrcaManualPanel();
            },
          })
        );
      }
      if (!anyHubDetected && !selectedOrca && emptyHint) {
        emptyHint.classList.remove("hidden");
        emptyHint.textContent = tr("wizEmptyHub");
      }
    } else if (state.wizSurveyUsage === "single") {
      if (titleEl) titleEl.textContent = tr("wizSingleTitle");
      if (descEl) descEl.textContent = tr("wizSingleDesc");
      var singles = items.filter(function (it) { return it.category === "single"; });
      var detSingles = singles.filter(function (it) { return it.detected; });
      var otherSingles = singles.filter(function (it) { return !it.detected; });
      detSingles.forEach(function (it) { detBox.appendChild(makeCleanCard(it, false)); });
      otherSingles.forEach(function (it) { unBox.appendChild(makeCleanCard(it, false)); });
      if (detSingles.length === 0 && emptyHint) {
        emptyHint.classList.remove("hidden");
        emptyHint.textContent = tr("wizEmptySingle");
      }
      if (moreDetails && otherSingles.length > 0) {
        moreDetails.classList.remove("hidden");
        if (detSingles.length === 0) moreDetails.open = true;
      }
    } else {
      if (titleEl) titleEl.textContent = tr("wizRecTitle");
      if (descEl) descEl.textContent = tr("wizRecDesc");
      var rec = getSurveyRecommendation();
      var recItem = items.find(function (it) { return it.key === rec.key; });
      var isInstalled = Boolean(recItem && recItem.detected);
      if (isInstalled && recItem) {
        if (!state.wizSelected[recItem.key]) {
          state.wizSelected = {};
          state.wizSelected[recItem.key] = true;
        }
      } else if (state.wizSelected[rec.key]) {
        state.wizSelected = {};
      }
      detBox.appendChild(
        el("div", { className: "list-item" }, [
          el("div", { className: "row-between" }, [
            el("strong", { textContent: rec.name }),
            el("span", {
              className: isInstalled ? "pill pill-ok" : "pill pill-info",
              textContent: isInstalled ? tr("wizToolInstalled") : tr("wizRecBadge"),
            }),
          ]),
          el("div", { className: "small mt-8", textContent: state.lang === "zh" ? rec.reasonZh : rec.reasonEn }),
          el("div", { className: "code-box", textContent: rec.installCmd }),
          el("div", { className: "row-between" }, [
            el("button", {
              className: "btn btn-sm",
              type: "button",
              textContent: tr("wizCopyInstall"),
              onClick: function () { copyText(rec.installCmd); },
            }),
            el("span", {
              className: "small",
              textContent: isInstalled ? tr("wizRecInstalled") : tr("wizRecNotYet"),
            }),
          ]),
        ])
      );
    }

    var chosenCount = items.filter(function (it) { return Boolean(state.wizSelected[it.key]); }).length;
    var orcaInFlight = Boolean(window.kiteonIsLocalOrcaPairInFlight && window.kiteonIsLocalOrcaPairInFlight());
    if (nextBtn) {
      nextBtn.disabled = state.wizSaving || state.wizProbing || orcaInFlight || chosenCount === 0;
      nextBtn.textContent = (state.wizSaving || state.wizProbing || orcaInFlight) ? tr("wizChecking") : tr("wizNextCheck");
    }
    renderWizardProbeInline();
  }

  function renderWizardProbeInline() {
    var box = document.getElementById("wiz-probe-list");
    var reprobeBtn = document.getElementById("btn-wiz-reprobe");
    var skipBtn = document.getElementById("btn-wiz-skip-2");
    if (!box) return;
    clearNode(box);

    if (state.wizSaving || state.wizProbing) {
      box.classList.remove("hidden");
      box.appendChild(
        el("div", { className: "wiz-watch-bar" }, [
          el("span", { className: "pulse-dot" }),
          el("span", { textContent: tr("wizChecking") }),
        ])
      );
      if (reprobeBtn) reprobeBtn.classList.add("hidden");
      if (skipBtn) skipBtn.classList.add("hidden");
      return;
    }

    var results = state.wizProbeResults || [];
    if (results.length === 0) {
      box.classList.add("hidden");
      if (reprobeBtn) reprobeBtn.classList.add("hidden");
      if (skipBtn) skipBtn.classList.add("hidden");
      return;
    }

    box.classList.remove("hidden");
    var fails = results.filter(function (r) { return !r.ok; });
    if (fails.length === 0) {
      box.appendChild(el("div", { className: "notice", textContent: tr("wizCheckReady") }));
      if (reprobeBtn) reprobeBtn.classList.add("hidden");
      if (skipBtn) skipBtn.classList.add("hidden");
      return;
    }

    box.appendChild(el("div", { className: "small mt-10", textContent: tr("wizCheckIssue") }));
    fails.forEach(function (r) {
      var children = [
        el("strong", { textContent: r.name }),
      ];
      if (r.authRequired) {
        var isOrcaPairHint = r.error && /orca|pair/i.test(String(r.error));
        children.push(el("div", { className: "warn-box", textContent: isOrcaPairHint ? r.error : tr("wizAuthHint") }));
      } else if (r.error) {
        children.push(el("div", { className: "small mt-8", textContent: r.error }));
      }
      box.appendChild(el("div", { className: "list-item mt-8" }, children));
    });
    if (reprobeBtn) reprobeBtn.classList.remove("hidden");
    if (skipBtn) skipBtn.classList.remove("hidden");
  }

  function runWizardProbeAndAutoAdvance() {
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
        var anyOk = state.wizProbeResults.some(function (r) { return r.ok; });
        var anyFail = state.wizProbeResults.some(function (r) { return !r.ok; });
        if (anyOk && !anyFail) {
          setTimeout(function () {
            if (seq === state.wizProbeSeq && state.viewMode === "wizard" && state.wizardScreen === "2") {
              setWizardScreen("3");
            }
          }, 550);
        }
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

  function applyWizardStep2AndProbe() {
    var items = buildWizardCatalogItems();
    var chosen = items.filter(function (it) { return Boolean(state.wizSelected[it.key]); });
    if (chosen.length === 0) {
      showToast(tr("wizPickOne"), true);
      return;
    }

    var needsOrcaPairing = chosen.some(function (it) { return it.kind === "orca" && !it.running; });
    if (needsOrcaPairing) {
      if (window.kiteonConnectLocalOrca && chosen.length === 1) {
        state.wizSaving = true;
        renderWizardStep2();
        window.kiteonConnectLocalOrca("replace", {
          lang: state.lang,
          onSuccess: function (_data, msg) {
            state.wizSaving = false;
            showToast(msg, false);
            setWizardScreen("3");
          },
          onError: function (msg) {
            state.wizSaving = false;
            renderWizardStep2();
            showToast(msg, true);
          },
        });
        return;
      }
      setViewMode("advanced");
      switchTab("backend");
      if (state.enabledBackends.indexOf("orca") === -1) {
        state.enabledBackends.push("orca");
      }
      renderBackendChoiceUi();
      if (window.kiteonOpenOrcaManualPanel) {
        window.kiteonOpenOrcaManualPanel();
      } else {
        var orcaPanel = document.getElementById("orca-pairing-panel");
        if (orcaPanel && orcaPanel.scrollIntoView) orcaPanel.scrollIntoView({ behavior: "smooth", block: "center" });
        var orcaInput = document.getElementById("orca-pair-input");
        if (orcaInput && orcaInput.focus) orcaInput.focus();
      }
      showToast(state.lang === "zh" ? "请点击一键连接或粘贴 Orca 的 orca://pair 配对码" : "Click One-Click Connect or paste your orca://pair code below", false);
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
      } else if (it.kind === "orca") {
        if (enabledBackends.indexOf("orca") === -1) enabledBackends.push("orca");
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
      ui: { language: state.lang },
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

    var saveSeq = ++state.wizProbeSeq;
    state.wizSaving = true;
    renderWizardStep2();
    apiPost("/api/config", patch)
      .then(function (data) {
        if (saveSeq !== state.wizProbeSeq || state.viewMode !== "wizard" || state.wizardScreen !== "2") {
          return;
        }
        state.wizSaving = false;
        state.status = data.status;
        syncBackendFormFromStatus();
        renderHeaderAndKpis();
        renderCapabilityCard();
        return runWizardProbeAndAutoAdvance();
      })
      .catch(function (err) {
        if (saveSeq !== state.wizProbeSeq) return;
        state.wizSaving = false;
        renderWizardStep2();
        showToast(err && err.message ? err.message : "Failed to apply selection", true);
      });
  }

  function renderWizardSuccess() {
    var remoteCard = document.getElementById("wiz-remote-card");
    var remoteTitle = document.getElementById("t-wiz-remote-title");
    var remoteBtn = document.getElementById("btn-wiz-open-relay");
    var relayAlreadyOn = Boolean(state.status && state.status.relay && state.status.relay.enabled);
    if (remoteCard) {
      remoteCard.classList.toggle("hidden", relayAlreadyOn);
    }
    if (remoteTitle) {
      remoteTitle.textContent = state.wizSurveyNetwork === "remote"
        ? tr("wizRemoteTitlePriority")
        : tr("wizRemoteTitle");
    }
    if (remoteBtn) {
      remoteBtn.classList.toggle("btn-primary", state.wizSurveyNetwork === "remote");
    }
    renderShortcutsUi();
  }

  function renderWizardAll() {
    if (state.viewMode !== "wizard") return;
    if (state.wizardScreen === "ai") renderWizardAi();
    else if (state.wizardScreen === "1") renderWizardSurvey();
    else if (state.wizardScreen === "2") renderWizardStep2();
    else if (state.wizardScreen === "3") renderPairingCountdown();
    else if (state.wizardScreen === "4") renderWizardSuccess();
  }

  window.kiteonSyncExternalStatus = function (nextStatus, opts) {
    if (!nextStatus) return;
    state.status = nextStatus;
    var orcaPaired = Boolean(nextStatus.orcaPairing && nextStatus.orcaPairing.paired);
    if (nextStatus.discovery && nextStatus.discovery.orca) {
      state.discovery = Object.assign({}, state.discovery || {}, nextStatus.discovery, {
        orca: Object.assign({}, nextStatus.discovery.orca, { paired: orcaPaired }),
      });
      renderDiscovery();
    } else if (state.discovery && state.discovery.orca) {
      state.discovery.orca = Object.assign({}, state.discovery.orca, { paired: orcaPaired });
      renderDiscovery();
    }
    if (!opts || !opts.preserveDraft) {
      syncBackendFormFromStatus();
    }
    renderHeaderAndKpis();
    renderCapabilityCard();
  };

  function refreshStatus(syncForm) {
    return apiGet("/api/status").then(function (data) {
      state.status = data.status;
      if (!state.langInitialized) {
        state.langInitialized = true;
        if (state.status && state.status.configExists && state.status.config && state.status.config.ui) {
          state.lang = state.status.config.ui.language === "zh" ? "zh" : "en";
        } else {
          var navLang = (typeof navigator !== "undefined" && navigator.language ? navigator.language : "").toLowerCase();
          state.lang = navLang.indexOf("zh") === 0 ? "zh" : "en";
        }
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
        initSurveyDefaultsFromDiscovery();
      }
      if (!state.viewModeChosen) {
        var initTab = resolveInitialHashTab();
        var hasPaired = (state.status.pairedClients || []).length > 0;
        var openAdv = Boolean(initTab) || hasPaired;
        setViewMode(openAdv ? "advanced" : "wizard");
        if (openAdv && initTab && initTab !== "advanced") {
          switchTab(initTab);
        }
      } else {
        renderWizardAll();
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
    var orcaPatch = window.kiteonReadOrcaPatch ? window.kiteonReadOrcaPatch() : undefined;
    return apiPost("/api/config", {
      backend: state.selectedBackend,
      enabledBackends: state.enabledBackends,
      paseo: paseoPatch,
      opencode: opencodePatch,
      qwen: qwenPatch,
      ...(orcaPatch ? { orca: orcaPatch } : {}),
      acp: acpPatch,
      ui: { language: state.lang },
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

  function resolveInitialHashTab() {
    var h = String(window.location.hash || "").toLowerCase();
    if (h === "#pair" || h === "#pairing") return "pairing";
    if (h === "#backend" || h === "#relay" || h === "#diagnostics") return h.slice(1);
    if (h === "#advanced") return "advanced";
    return null;
  }

  function switchTab(tabName) {
    state.activeTab = tabName;
    ["pairing", "backend", "relay", "diagnostics"].forEach(function (name) {
      var btn = document.getElementById("tab-btn-" + name);
      var panel = document.getElementById("panel-" + name);
      if (btn) btn.classList.toggle("active", name === tabName);
      if (panel) panel.classList.toggle("active", name === tabName);
    });
    if (state.viewMode === "advanced" && typeof history !== "undefined" && history.replaceState) {
      try {
        history.replaceState(null, "", "#" + tabName);
      } catch (e) {}
    }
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
      if (state.viewMode === "wizard") {
        setViewMode("advanced");
      } else {
        state.wizardScreen = "0";
        if (typeof history !== "undefined" && history.replaceState) {
          try {
            history.replaceState(null, "", window.location.pathname + window.location.search);
          } catch (e) {}
        }
        setViewMode("wizard");
      }
    });
    document.getElementById("btn-wiz-to-advanced").addEventListener("click", function () {
      setViewMode("advanced");
      switchTab("pairing");
    });
    document.getElementById("btn-wiz-track-ai").addEventListener("click", function () {
      state.wizardTrack = "ai";
      setWizardScreen("ai");
    });
    document.getElementById("btn-wiz-track-manual").addEventListener("click", function () {
      state.wizardTrack = "manual";
      setWizardScreen("1");
    });
    document.getElementById("wiz-ai-include-relay").addEventListener("change", renderWizardAi);
    document.getElementById("btn-wiz-copy-prompt").addEventListener("click", function () {
      copyText(buildAiSetupPrompt());
    });
    document.getElementById("btn-wiz-ai-back").addEventListener("click", function () { setWizardScreen("0"); });
    document.getElementById("btn-wiz-ai-reprobe").addEventListener("click", function () {
      pollAiDiskSync(false, true);
    });
    document.getElementById("btn-wiz-ai-next").addEventListener("click", function () {
      pollAiDiskSync(true, false);
    });
    document.getElementById("btn-wiz-back-1").addEventListener("click", function () { setWizardScreen("0"); });
    document.getElementById("btn-wiz-next-1").addEventListener("click", function () {
      setWizardScreen("2");
    });
    document.getElementById("btn-wiz-rescan").addEventListener("click", function () {
      refreshDiscovery().then(function () { showToast("Local scan updated", false); }).catch(function (err) { showToast(err.message, true); });
    });
    document.getElementById("btn-wiz-back-2").addEventListener("click", function () { setWizardScreen("1"); });
    document.getElementById("btn-wiz-next-2").addEventListener("click", applyWizardStep2AndProbe);
    document.getElementById("btn-wiz-reprobe").addEventListener("click", function () {
      runWizardProbeAndAutoAdvance().catch(function () {});
    });
    document.getElementById("btn-wiz-skip-2").addEventListener("click", function () { setWizardScreen("3"); });
    document.getElementById("btn-wiz-back-3").addEventListener("click", function () {
      setWizardScreen(state.wizardTrack === "ai" ? "ai" : "2");
    });
    document.getElementById("btn-wiz-already-paired").addEventListener("click", function () {
      setWizardScreen("4");
    });
    ["btn-wiz-refresh-qr", "btn-wiz-qr-expired-refresh"].forEach(function (id) {
      var btn = document.getElementById(id);
      if (btn) {
        btn.addEventListener("click", function () {
          var wizSel = document.getElementById("wiz-qr-iface");
          issueFreshQr(wizSel && !wizSel.classList.contains("hidden") ? wizSel.value : undefined).catch(function (err) { showToast(err.message, true); });
        });
      }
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

    ["wiz-chk-desktop", "adv-chk-desktop"].forEach(function (id) {
      var box = document.getElementById(id);
      if (box) {
        box.addEventListener("change", function () {
          toggleShortcutSetting({ desktopShortcut: Boolean(box.checked) });
        });
      }
    });
    ["wiz-chk-autostart", "adv-chk-autostart"].forEach(function (id) {
      var box = document.getElementById(id);
      if (box) {
        box.addEventListener("change", function () {
          toggleShortcutSetting({ autoStart: Boolean(box.checked) });
        });
      }
    });

    document.getElementById("btn-lang").addEventListener("click", function () {
      var nextLang = state.lang === "zh" ? "en" : "zh";
      state.lang = nextLang;
      state.langInitialized = true;
      state.langSaving = true;
      applyStaticTranslations();
      renderHeaderAndKpis();
      renderDevices();
      renderDiscovery();
      renderCapabilityCard();
      renderRelayStatusBox();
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
      apiPost("/api/config", { daemonName: val, ui: { language: state.lang } })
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
    var orcaChoiceEl = document.getElementById("choice-orca");
    if (orcaChoiceEl) orcaChoiceEl.addEventListener("click", function () { toggleConnectorSelection("orca"); });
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
        ui: { language: state.lang },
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
  var startupTab = resolveInitialHashTab();
  if (startupTab && startupTab !== "advanced") {
    switchTab(startupTab);
  }

  refreshStatus(true)
    .then(function () { return issueFreshQr(); })
    .then(function () { return refreshDiscovery(); })
    .then(function () { return refreshShortcuts(); })
    .catch(function (err) { showToast(err && err.message ? err.message : "Init failed", true); });

  state.countdownTimer = setInterval(renderPairingCountdown, 1000);
  state.wizPollTimer = setInterval(function () {
    if (state.viewMode === "wizard" && state.wizardScreen === "ai") {
      pollAiDiskSync(false);
    } else if (state.viewMode === "wizard" && state.wizardScreen === "3") {
      refreshStatus(false).catch(function () {});
    }
  }, 2200);
  state.logTimer = setInterval(function () {
    if (document.getElementById("log-autorefresh-check").checked && state.activeTab === "diagnostics") {
      refreshLogs().catch(function () {});
    }
    if (state.viewMode === "advanced" && (state.activeTab === "pairing" || state.activeTab === "relay")) {
      refreshStatus(false).catch(function () {});
    }
  }, 5000);
})();
`;
