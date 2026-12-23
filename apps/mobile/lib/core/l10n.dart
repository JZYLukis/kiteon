import 'package:flutter/widgets.dart';
import 'package:kiteon_client/kiteon_client.dart';

/// Bilingual (English + Simplified Chinese) string bundle for Kiteon Mobile.
class KiteonStrings {
  const KiteonStrings(this.isZh);

  final bool isZh;

  factory KiteonStrings.of(Locale locale) =>
      KiteonStrings(locale.languageCode == 'zh');

  String get appTitle => 'Kiteon';
  String get pairHeading =>
      isZh ? '连接你的电脑' : 'Connect Your Computer';
  String get pairSubtitle => isZh
      ? '在电脑上打开 Kiteon，扫一扫屏幕上的二维码即可连接。'
      : 'Open Kiteon on your computer, then scan the QR code on screen.';
  String get pairUriHint => 'kiteon://pair?v=1&url=ws://...&dpk=...&tok=...';
  String get scanQr => isZh ? '扫码连接电脑' : 'Scan QR to Connect';
  String get pickQrFromGallery => isZh ? '从相册选二维码' : 'Choose QR from Photos';
  String get qrGalleryNotFound => isZh
      ? '图片中未识别到有效的 Kiteon 二维码，请重新选择更清晰的截图。'
      : 'No valid Kiteon QR code found in that image. Try a clearer screenshot.';
  String get qrGalleryUnavailable => isZh
      ? '无法打开相册，请改用相机扫码或粘贴配对链接。'
      : 'Unable to open Photos. Try camera scan or paste the pairing link instead.';
  String get pasteUriLabel =>
      isZh ? '手动粘贴配对链接' : 'Paste pairing link manually';
  String get clipboardPairingDetected =>
      isZh ? '检测到剪贴板里有连接码' : 'Pairing link found in clipboard';
  String get clipboardPairingRelayHint =>
      isZh ? '包含局域网 + 外出 4G/5G 中继' : 'Includes LAN + 4G/5G relay';
  String get clipboardPairingLanHint =>
      isZh ? '局域网加密直连' : 'Encrypted local Wi-Fi link';
  String get clipboardConnectAction => isZh ? '一键连接' : 'Connect';
  String get pairE2eeFooter =>
      isZh ? '全程端到端加密 · 零开发者服务器' : 'End-to-end encrypted · Zero developer servers';
  String get pairAndConnect => isZh ? '连接电脑' : 'Connect';
  String get tryOfflineDemo => isZh ? '先离线体验看看' : 'Try Offline Demo';
  String get demoModeBadge => isZh ? '离线演示' : 'Demo';
  String get demoBannerText => isZh
      ? '当前处于本地离线演示模式，所有对话与加密流程均在本机模拟。'
      : 'Running in offline Demo mode. All threads and approvals are simulated locally.';
  String get exitDemo => isZh ? '退出演示' : 'Exit Demo';

  String get qrScanTitle => isZh ? '扫码连接电脑' : 'Scan QR to Connect';
  String get qrScanHint => isZh
      ? '将电脑屏幕上显示的 Kiteon 二维码放入框内'
      : 'Align the Kiteon QR code shown on your computer screen';
  String get qrInvalidUri => isZh
      ? '这不是有效的 Kiteon 连接二维码'
      : 'Not a valid Kiteon pairing QR code';
  String get qrCameraUnavailable => isZh
      ? '相机不可用或未授权限，可改用相册选图或粘贴链接。'
      : 'Camera unavailable or permission denied. Choose a QR photo or paste the link instead.';
  String get usePasteInstead => isZh ? '粘贴链接' : 'Paste Link';

  String get hostsTitle => isZh ? '切换或管理电脑' : 'Switch or Manage Hosts';
  String get addHost => isZh ? '扫码连接新电脑 / 更新当前电脑' : 'Scan QR to Add or Update Host';
  String get addHostSubtitle => isZh
      ? '电脑换了网络或刚开启 4G/5G 中继？直接重新扫一次码即可自动更新'
      : 'Changed Wi-Fi or enabled 4G/5G relay? Re-scan the new QR to update automatically';
  String get savedHosts => isZh ? '已配对电脑' : 'Paired Hosts';
  String get noSavedHosts => isZh ? '暂无已配对主机' : 'No paired hosts yet';
  String get offlineDemoHost => isZh ? '离线演示主机' : 'Offline Demo Host';
  String get activeHostBadge => isZh ? '当前' : 'Active';
  String get connect => isZh ? '连接' : 'Connect';
  String get disconnect => isZh ? '断开连接' : 'Disconnect';
  String get reconnectSync => isZh ? '重连补帧' : 'Reconnect & Sync';
  String get offlineStripText => isZh ? '当前未连接到主机' : 'Not connected to host';
  String get reconnectNow => isZh ? '立即重连' : 'Reconnect';

  String get threadsTitle => isZh ? '会话列表' : 'Threads';
  String get taskHomeSubtitle => isZh ? '任务主页' : 'Task Home';
  String get recentTab => isZh ? '最近' : 'Recent';
  String get byWorkspaceTab => isZh ? '按工作区' : 'Workspaces';
  String get activeSection => isZh ? '进行中 / 待审批' : 'Active & Pending';
  String get recentSection => isZh ? '最近会话' : 'Recent Threads';
  String get bucketToday => isZh ? '今天' : 'Today';
  String get bucketYesterday => isZh ? '昨天' : 'Yesterday';
  String get bucketThisWeek => isZh ? '本周' : 'This Week';
  String get bucketEarlier => isZh ? '以前' : 'Earlier';
  String itemCountLabel(int count) => isZh ? '$count 项' : '$count';
  String get showMoreFive => isZh ? '再显示 5 个' : 'Show 5 more';
  String get expandAllGroup => isZh ? '全部展开' : 'Show all';
  String get otherWorkspace => isZh ? '其他工作区' : 'Other Workspace';
  String get searchTasksTooltip => isZh ? '搜索任务' : 'Search threads';
  String get searchTasksHint =>
      isZh ? '搜索会话标题、工作区或引擎…' : 'Search title, workspace, or engine…';
  String get noMatchingThreads => isZh ? '没有匹配的会话' : 'No matching threads';
  String showMoreTasks(int remaining) =>
      isZh ? '展开剩余 $remaining 项' : 'Show $remaining more';
  String get collapseSidebarTooltip => isZh ? '收起任务列表' : 'Collapse thread list';
  String get expandSidebarTooltip => isZh ? '展开任务列表' : 'Expand thread list';
  String get sidebarCollapsedHint => isZh ? '任务列表已收起' : 'Thread list collapsed';
  String get newThreadShort => isZh ? '新建' : 'New';

  String get newThread => isZh ? '新建会话' : 'New Thread';
  String get workspacePathLabel => isZh ? '电脑端工作区路径' : 'Host Workspace Path';
  String get workspacePathHint =>
      isZh ? '例如 C:\\Projects\\my-app 或 /workspace' : 'e.g. /workspace/my-app';
  String get create => isZh ? '创建' : 'Create';
  String get cancel => isZh ? '取消' : 'Cancel';
  String get backAction => isZh ? '返回' : 'Back';
  String get stopTurn => isZh ? '停止' : 'Stop';
  String get send => isZh ? '发送' : 'Send';
  String get promptHint => isZh ? '发送消息' : 'Send a message';
  String get promptHintRunning =>
      isZh ? '运行中，发送将排队…' : 'Running — message will queue…';
  String get promptHintSending => isZh ? '发送中…' : 'Sending…';
  String get selectThreadHint => isZh
      ? '在左侧选择任务，或点「新建会话」开始'
      : 'Select a thread on the left or start a new one';
  String get noThreadsYet =>
      isZh ? '还没有会话\n点下方「新建」开始对话' : 'No threads yet.\nTap New to start coding.';
  String get thinkingLabel => isZh ? '思考过程' : 'Reasoning';
  String get permissionRequired => isZh ? '需要权限审批' : 'Permission Required';
  String get deny => isZh ? '拒绝' : 'Deny';
  String get allow => isZh ? '允许' : 'Allow';

  String get statusRunning => isZh ? '运行中' : 'Running';
  String get statusWaiting => isZh ? '待审批' : 'Approval';
  String get statusCompleted => isZh ? '已完成' : 'Completed';
  String get statusIdle => isZh ? '空闲' : 'Idle';
  String get statusError => isZh ? '出错' : 'Error';
  String get unreadBadgeLabel => isZh ? '有未读回复' : 'Unread reply';
  String get markAsReadAction => isZh ? '标记为已读' : 'Mark as read';
  String get threadMarkedReadNotice => isZh ? '已标记为已读' : 'Marked as read';
  String completionAlertTitle(String title) =>
      isZh ? '任务已完成 · $title' : 'Completed · $title';
  String get completionAlertActiveTurn =>
      isZh ? '本轮任务已完成' : 'Turn completed';
  String get completionAlertOpenAction => isZh ? '查看' : 'Open';

  String get e2eeConnected => isZh ? 'E2EE 已连接' : 'E2EE Connected';
  String get connecting => isZh ? '正在加密握手…' : 'Establishing E2EE…';
  String get disconnected => isZh ? '未连接' : 'Disconnected';
  String get backToThreads => isZh ? '返回列表' : 'Threads';
  String get sessionStarted => isZh ? '会话已建立' : 'Session started';
  String get sessionRecovered => isZh ? '会话已恢复' : 'Session recovered';
  String get toolFallback => isZh ? '工具调用' : 'Tool';
  String get unknownError => isZh ? '未知错误' : 'Unknown error';
  String get toggleTheme => isZh ? '切换浅色 / 深色主题' : 'Switch theme mode';
  String get close => isZh ? '关闭' : 'Close';
  String get retry => isZh ? '重试' : 'Retry';
  String get retryScannedQr => isZh ? '重试刚才扫码的配对' : 'Retry Scanned QR';
  String get removeHostTooltip => isZh ? '移除此主机' : 'Remove host';
  String get removeHostConfirmTitle => isZh ? '移除已配对主机？' : 'Remove saved host?';
  String removeHostConfirmBody(String name, {required bool isActive}) => isActive
      ? (isZh
          ? '移除“$name”将断开当前连接，并清除该主机的本地配对密钥、草稿与待发送队列。'
          : 'Removing "$name" will disconnect the active session and clear its local pairing key, drafts, and pending queue.')
      : (isZh
          ? '将移除“$name”的本地配对密钥、草稿与待发送队列，后续需重新扫码配对。'
          : 'This removes "$name" along with its local pairing key, drafts, and pending queue. You will need to pair again to reconnect.');
  String get removeHostAction => isZh ? '移除' : 'Remove';
  String get hostSwitcherSemantics =>
      isZh ? '切换或管理已配对电脑' : 'Switch or manage paired hosts';
  String get notConnectedError =>
      isZh ? '当前未连接到主机，请先重连。' : 'Not connected to host. Please reconnect.';

  String get copyCode => isZh ? '复制代码' : 'Copy code';
  String get codeCopied => isZh ? '代码已复制' : 'Code copied';
  String linkCopied(String url) => isZh ? '已复制链接：$url' : 'Copied link: $url';
  String get loadExternalImage => isZh ? '加载外部图片' : 'Load external image';
  String get remoteImageLoadFailed =>
      isZh ? '远程图片加载失败（点按重试）' : 'Failed to load image (tap to retry)';
  String get autoLoadRemoteImagesSettingLabel =>
      isZh ? '自动加载 Markdown 远程图片' : 'Auto-load Markdown remote images';
  String get autoLoadRemoteImagesSettingSubtitle => isZh
      ? '开启后自动显示消息中的 HTTPS 图片；关闭时点击占位卡片即可加载（始终拦截本地文件与明文自动请求）'
      : 'Automatically display HTTPS images in messages; when off, tap the placeholder once to load (local files and cleartext auto-loads are always blocked)';
  String get blockedImageLabel =>
      isZh ? '已拦截不安全或本地图片' : 'Blocked local or unsafe image';
  String get fullDiffTitle => isZh ? '变更对比' : 'File Changes';
  String get openFullDiff => isZh ? '全屏对比' : 'Full Diff';
  String get noFileDiffs =>
      isZh ? '当前会话暂无文件变更' : 'No file diffs in this thread yet';
  String showAllDiffLines(int total) =>
      isZh ? '显示全部 $total 行' : 'Show all $total lines';
  String get copyNewContent => isZh ? '复制修改后内容' : 'Copy updated content';
  String get contentCopied => isZh ? '已复制文件内容' : 'File content copied';

  String get searchInThread => isZh ? '会话内搜索' : 'Search in thread';
  String get searchThreadHint =>
      isZh ? '搜索消息、思考或工具…' : 'Search messages, reasoning, or tools…';
  String get regexToggleTooltip => isZh ? '正则匹配' : 'Regular expression';
  String get unsafeRegexError =>
      isZh ? '正则表达式过于复杂（已拦截潜在回溯）' : 'Regular expression is too complex';
  String get invalidRegexError =>
      isZh ? '正则表达式语法无效' : 'Invalid regular expression';
  String get prevMatch => isZh ? '上一条匹配' : 'Previous match';
  String get nextMatch => isZh ? '下一条匹配' : 'Next match';
  String get jumpToLatest => isZh ? '回到底部' : 'Jump to latest';
  String get switchModeTitle => isZh ? '切换运行模式' : 'Switch Mode';

  // Phase 3 Batch 2: Multi-engine selection & same-thread handoff
  String get engineLabel => isZh ? '执行引擎' : 'Engine';
  String get defaultEngineTag => isZh ? '默认' : 'Default';
  String get switchEngineTitle => isZh ? '切换当前会话引擎' : 'Switch Thread Engine';
  String get switchEngineSubtitle => isZh
      ? '在同一会话内无缝切换到另一款 ACP 引擎，时间线完整保留。'
      : 'Hand off this thread to another ACP engine while keeping one continuous timeline.';
  String get includeHandoffContextLabel =>
      isZh ? '携带精简上下文交接包' : 'Carry compact handoff context';
  String get includeHandoffContextSub => isZh
      ? '新引擎收到你的下一条消息时自动附带近期对话与文件变更摘要（仅注入一次）。'
      : 'Injected once with your next prompt (recent turns + workspace diff summary; zero extra switch turn).';
  String get handoffNoteLabel => isZh ? '交接备注（可选）' : 'Handoff note (optional)';
  String get handoffNoteHint =>
      isZh ? '例如：继续补齐回归测试并验证构建' : 'e.g. Continue by adding regression tests';
  String get switchEngineAction => isZh ? '切换引擎' : 'Switch Engine';
  String get switchingEngine => isZh ? '正在切换引擎…' : 'Switching engine…';
  String get engineBusyHint => isZh
      ? '当前轮次运行中，完成后可切换引擎'
      : 'Wait for the current turn to finish before switching engines';
  String handoffDividerLabel(String from, String to) =>
      isZh ? '已交接 $from → $to' : 'Switched $from → $to';
  String get handoffContextBadge => isZh ? '含上下文摘要' : 'Context carried';

  // Mobile Polish Batch A: Session controls, multiline composer, slash commands & recent workspaces
  String get sessionControlsTitle => isZh ? '会话配置' : 'Session Controls';
  String get modeLabel => isZh ? '运行模式' : 'Mode';
  String get modelLabel => isZh ? '模型' : 'Model';
  String get targetModelLabel => isZh ? '目标模型' : 'Target Model';
  String get lastUsedModelTag => isZh ? '上次使用' : 'Last used';
  String get refreshModelsTooltip => isZh ? '刷新模型列表' : 'Refresh models';
  String get fetchModelsAction => isZh ? '获取模型列表' : 'Fetch models';
  String get filterModelsHint => isZh ? '筛选模型名称…' : 'Filter models…';
  String get noMatchingModels => isZh ? '没有匹配的模型' : 'No matching models';
  String get engineDefaultModelFallback => isZh
      ? '将沿用该引擎默认模型；首次对话后自动更新缓存列表。'
      : 'Uses the engine default model; available models cache automatically once started.';
  String get reasoningLevelLabel => isZh ? '思考强度' : 'Reasoning Level';
  String get contextUsageLabel => isZh ? '上下文占用' : 'Context Window';
  String get recentWorkspacesLabel => isZh ? '近期工作区' : 'Recent Workspaces';
  String get slashCommandsLabel => isZh ? '斜杠命令' : 'Slash Commands';
  String get switchEngineRowHint => isZh
      ? '点击切换当前会话的 ACP 引擎'
      : 'Tap to hand off this thread to another ACP engine';

  // Mobile Polish Batch B: Auto-reconnect, pull-to-refresh, host edit, message actions & friendly errors
  String reconnectingAttempt(int attempt, int max) => isZh
      ? '连接中断，正在自动重连 ($attempt/$max)…'
      : 'Connection lost. Reconnecting ($attempt/$max)…';
  String get editHostTooltip =>
      isZh ? '编辑主机名称或地址' : 'Edit host name or address';
  String get editHostTitle => isZh ? '编辑电脑连接信息' : 'Edit Computer Connection';
  String get hostNameLabel => isZh ? '电脑名称' : 'Computer Name';
  String get hostUrlLabel =>
      isZh ? '局域网地址（在家 Wi-Fi）' : 'Local Wi-Fi Address (ws:// or wss://)';
  String get invalidHostUrlError =>
      isZh ? '请输入有效的 ws:// 或 wss:// 地址' : 'Enter a valid ws:// or wss:// URL';
  String get saveAction => isZh ? '保存' : 'Save';
  String get copyReplyTooltip => isZh ? '复制整条回复' : 'Copy reply';
  String get replyCopied => isZh ? '已复制回复内容' : 'Reply copied';
  String get copyPromptAction => isZh ? '复制指令' : 'Copy prompt';
  String get reusePromptAction => isZh ? '填入输入框继续编辑' : 'Edit in composer';
  String get promptCopied => isZh ? '已复制指令' : 'Prompt copied';
  String get emptyThreadTitle => isZh ? '会话已就绪，可以开始编码' : 'Ready to code';
  String get emptyThreadHint => isZh
      ? '直接输入你的需求，或点击下方斜杠命令快速起步。'
      : 'Type a prompt below or tap a slash command to get started.';
  String get errMitmMismatch => isZh
      ? '主机身份公钥不匹配（已拦截潜在中间人风险），请核对电脑端配对信息。'
      : 'Host identity key mismatch (blocked possible MITM). Verify your host pairing.';
  String get errInvalidPairingToken => isZh
      ? '配对码无效或已过期，请在电脑端按 r 刷新配对码后重试。'
      : 'Pairing code is invalid or expired. Press r on your host to issue a fresh code.';
  String get errUnauthorized => isZh
      ? '设备未被此主机授权，请重新扫码配对。'
      : 'This device is not authorized on the host. Please pair again.';
  String get errConnectTimeout => isZh
      ? '连接电脑超时，请确认电脑端 Daemon 正在运行且在同一网络。'
      : 'Connection timed out. Check that the host daemon is running and reachable.';
  String get errHostUnreachable => isZh
      ? '无法连接到电脑地址，如局域网 IP 已变化可在「切换电脑」中直接修改地址。'
      : 'Cannot reach host address. If your LAN IP changed, update it in Switch Hosts.';
  String get errRateLimited => isZh
      ? '连接请求过于频繁，请稍候片刻后再试。'
      : 'Too many connection attempts. Wait a moment and try again.';
  String get errRequestTimeout => isZh
      ? '请求超时，电脑端可能正忙，请稍后重试。'
      : 'Request timed out. The host may be busy — please try again.';
  String get errUnsupportedVersion => isZh
      ? '主机协议版本不兼容，请更新 Kiteon 到最新版本。'
      : 'Host protocol version is incompatible. Please update Kiteon.';
  String get errTlsHandshake => isZh
      ? '安全连接（TLS）握手失败，请检查地址与证书配置。'
      : 'Secure connection (TLS) failed. Check the host address and certificate.';
  String get errInvalidPairingUri => isZh
      ? '配对链接或密钥格式无效，请重新扫码或粘贴。'
      : 'Invalid pairing link or key format. Please scan or paste it again.';
  String get errEncryptedSessionFailed => isZh
      ? '加密会话校验失败，请重新连接主机。'
      : 'Encrypted session verification failed. Please reconnect to the host.';
  String get errThreadNotFound =>
      isZh ? '该会话在电脑端已不存在。' : 'This thread no longer exists on the host.';
  String get errInvalidThreadTitle => isZh
      ? '请输入有效的会话标题（1–160 个字符，不能包含控制字符）。'
      : 'Enter a valid thread title (1–160 characters, no control characters).';

  // Mobile Polish Batch C: Thread rename/delete, relative timestamps, draft/queue badges & local path copy
  String get renameThreadAction => isZh ? '重命名会话' : 'Rename thread';
  String get renameThreadTitle => isZh ? '重命名会话' : 'Rename Thread';
  String get threadTitleLabel => isZh ? '会话标题' : 'Thread Title';
  String get deleteThreadAction => isZh ? '删除会话' : 'Delete thread';
  String get deleteThreadConfirmTitle =>
      isZh ? '删除此会话？' : 'Delete this thread?';
  String deleteThreadConfirmBody(String title, {bool isActive = false}) => isActive
      ? (isZh
          ? '「$title」正在运行或等待审批。删除将中止当前轮次并永久清除电脑端的会话记录。'
          : '“$title” is currently active. Deleting it will stop the running turn and permanently erase its host history.')
      : (isZh
          ? '确定永久删除「$title」及电脑端的历史记录吗？'
          : 'Permanently delete “$title” and its event log from the host?');
  String get deleteAction => isZh ? '删除' : 'Delete';
  String get archiveThreadAction => isZh ? '归档会话' : 'Archive thread';
  String get archiveThreadConfirmTitle =>
      isZh ? '归档此会话？' : 'Archive this thread?';
  String archiveThreadConfirmBody(String title, {bool isActive = false}) =>
      isActive
          ? (isZh
              ? '「$title」正在运行或等待审批。归档将移出活跃列表并暂停当前轮次，电脑端会话历史仍会安全保留。'
              : '“$title” is currently active. Archiving moves it out of your active list while keeping its desktop session history preserved.')
          : (isZh
              ? '确定将「$title」归档吗？桌面端的原始会话历史仍会安全保留。'
              : 'Archive “$title”? Its desktop session history stays safely preserved.');
  String get threadRenamedNotice => isZh ? '会话已重命名' : 'Thread renamed';
  String get threadDeletedNotice => isZh ? '会话已删除' : 'Thread deleted';
  String get threadArchivedNotice => isZh ? '会话已归档' : 'Thread archived';
  String get offlineThreadActionHint => isZh
      ? '连接主机后才可重命名或删除会话'
      : 'Connect to the host to rename or delete threads';
  String get draftBadge => isZh ? '草稿' : 'Draft';
  String queuedBadge(int count) => isZh ? '待发 $count' : 'Queued $count';
  String get relativeJustNow => isZh ? '刚刚' : 'Just now';
  String relativeMinutesAgo(int m) => isZh ? '$m 分钟前' : '${m}m ago';
  String relativeHoursAgo(int h) => isZh ? '$h 小时前' : '${h}h ago';
  String get relativeYesterday => isZh ? '昨天' : 'Yesterday';
  String relativeDaysAgo(int d) => isZh ? '$d 天前' : '${d}d ago';
  String pathCopied(String path) => isZh ? '已复制路径：$path' : 'Copied path: $path';

  // Mobile Polish Batch D: Long code-block folding, pre-token working row & dark-mode polish
  String showAllCodeLines(int total) =>
      isZh ? '展开全部 $total 行' : 'Show all $total lines';
  String get collapseCode => isZh ? '收起代码' : 'Collapse code';
  String codeLineCount(int total) => isZh ? '$total 行' : '$total lines';
  String get agentWorkingHint => isZh ? '正在思考与处理…' : 'Working…';
  String get loadingConversation => isZh ? '正在加载对话…' : 'Loading conversation…';

  // ADR 0004: Turn-grouped document-flow timeline labels
  String get turnWorkingLabel => isZh ? '工作中' : 'Working';
  String turnWorkingDuration(String elapsed) =>
      isZh ? '工作中 · $elapsed' : 'Working · $elapsed';
  String get turnWorkedLabel => isZh ? '已处理' : 'Worked';
  String turnWorkedDuration(String elapsed) =>
      isZh ? '已工作 $elapsed' : 'Worked $elapsed';
  String get thinkingActiveLabel => isZh ? '正在思考' : 'Thinking';
  String thinkingDuration(String elapsed) =>
      isZh ? '思考 · 持续了 $elapsed' : 'Thought for $elapsed';
  String toolGroupExplored(int count) =>
      isZh ? '查阅 · $count 项' : 'Explored · $count items';
  String toolGroupTerminal(int count) =>
      isZh ? '终端 · $count 个命令' : 'Terminal · $count commands';

  // Categorized cross-tool activity summary & subagent UI labels
  String toolBucketSingleWebFetch(int count) => isZh
      ? '查阅 $count 个网页'
      : (count == 1 ? 'Fetched 1 page' : 'Fetched $count pages');
  String toolBucketSingleWebSearch(int count) => isZh
      ? '搜索网页 $count 次'
      : (count == 1 ? '1 web search' : '$count web searches');
  String toolBucketSingleFileRead(int count) => isZh
      ? '查阅 $count 个文件'
      : (count == 1 ? 'Read 1 file' : 'Read $count files');
  String toolBucketSingleCodeSearch(int count) =>
      isZh ? '搜索 $count 次' : (count == 1 ? '1 search' : '$count searches');
  String toolBucketSingleFileEdit(int editCount, int fileCount) {
    if (fileCount > 0) {
      if (editCount > fileCount) {
        return isZh
            ? '编辑 $fileCount 个文件（$editCount 处）'
            : (fileCount == 1
                ? 'Edited 1 file ($editCount edits)'
                : 'Edited $fileCount files ($editCount edits)');
      }
      return isZh
          ? '编辑 $fileCount 个文件'
          : (fileCount == 1 ? 'Edited 1 file' : 'Edited $fileCount files');
    }
    return isZh
        ? '编辑 $editCount 处'
        : (editCount == 1 ? '1 edit' : '$editCount edits');
  }

  String toolBucketSingleTerminal(int count) => isZh
      ? '运行 $count 个命令'
      : (count == 1 ? 'Ran 1 command' : 'Ran $count commands');
  String toolBucketSingleTodo(int count) => isZh
      ? '更新待办 $count 次'
      : (count == 1 ? 'Updated tasks' : 'Updated tasks ×$count');
  String toolBucketSingleOther(int count) => isZh
      ? '工具调用 $count 次'
      : (count == 1 ? '1 tool call' : '$count tool calls');

  String toolBucketCompactWebFetch(int count) =>
      isZh ? '查阅 $count 网页' : (count == 1 ? '1 page' : '$count pages');
  String toolBucketCompactWebSearch(int count) => isZh
      ? '搜索 $count 网页'
      : (count == 1 ? '1 web search' : '$count web searches');
  String toolBucketCompactFileRead(int count, {required bool afterBrowse}) =>
      isZh
          ? (afterBrowse ? '$count 文件' : '查阅 $count 文件')
          : (count == 1 ? '1 file' : '$count files');
  String toolBucketCompactCodeSearch(int count) =>
      isZh ? '搜索 $count 次' : (count == 1 ? '1 search' : '$count searches');
  String toolBucketCompactFileEdit(int count) =>
      isZh ? '编辑 $count 处' : (count == 1 ? '1 edit' : '$count edits');
  String toolBucketCompactTerminal(int count) =>
      isZh ? '运行 $count 命令' : (count == 1 ? '1 cmd' : '$count cmds');
  String toolBucketCompactTodo(int count) => isZh
      ? (count == 1 ? '更新待办' : '待办 $count')
      : (count == 1 ? 'tasks' : '$count tasks');
  String toolBucketCompactOther(int count) =>
      isZh ? '其他 $count 项' : '$count other';

  String toolGroupFailedBadge(int count) =>
      isZh ? '$count 失败' : '$count failed';
  String turnDiffSummarySingleFile(String fileName, int editCount) => isZh
      ? '已修改 $fileName（$editCount 处）'
      : 'Edited $fileName ($editCount edits)';
  String turnDiffSummaryMultiFiles(int fileCount, int editCount) {
    if (editCount > fileCount) {
      return isZh
          ? '已修改 $fileCount 个文件（$editCount 处）'
          : 'Edited $fileCount files ($editCount edits)';
    }
    return isZh ? '已修改 $fileCount 个文件' : 'Edited $fileCount files';
  }

  String editCountCompact(int count) =>
      isZh ? '$count 处' : (count == 1 ? '1 edit' : '$count edits');
  String get noLineChanges => isZh ? '无行级变更' : 'No line changes';

  String get toolLabelWebFetch => isZh ? '抓取网页' : 'Fetch web page';
  String get toolLabelWebSearch => isZh ? '网页搜索' : 'Web search';
  String get toolLabelFileRead => isZh ? '读取文件' : 'Read file';
  String get toolLabelCodeSearch => isZh ? '搜索代码' : 'Search code';
  String get toolLabelTodoUpdate => isZh ? '更新任务列表' : 'Update task list';
  String toolLabelTodoUpdateCount(int count) =>
      isZh ? '更新任务列表 ($count 项)' : 'Update task list ($count)';
  String get toolLabelShell => isZh ? '运行命令' : 'Run command';
  String get toolLabelTaskOutput => isZh ? '读取子代理输出' : 'Read subagent output';

  String get subagentBadge => isZh ? '子代理' : 'Subagent';
  String subagentStepsCount(int count) =>
      isZh ? '$count 步' : (count == 1 ? '1 step' : '$count steps');
  String get subagentStepsHeading => isZh ? '执行步骤' : 'Steps';
  String get subagentPromptHeading => isZh ? '任务指令' : 'Task prompt';
  String get subagentResultHeading => isZh ? '返回结果' : 'Result';
  String get subagentInspectFull => isZh ? '查看完整过程' : 'Inspect full timeline';
  String get subagentDetailTitle => isZh ? '子代理执行详情' : 'Subagent Details';
  String get subagentNoDetailsYet =>
      isZh ? '子代理已启动，等待执行步骤…' : 'Subagent started, waiting for steps…';
  String get subagentNoDetailsFinished =>
      isZh ? '子代理已结束，未返回额外明细' : 'Subagent finished with no extra details';
  String get toolInputHeading => isZh ? '输入参数' : 'Input';
  String get toolOutputHeading => isZh ? '输出结果' : 'Output';
  String get copyOutputTooltip => isZh ? '复制输出' : 'Copy output';
  String get outputCopied => isZh ? '已复制输出' : 'Output copied';

  // Phase 4 Batch 3: Zero-Knowledge Blind Relay & LAN/Relay Transport Racing
  String get transportLan => isZh ? '局域网' : 'LAN';
  String get transportRelay => isZh ? '中继' : 'Relay';
  String get hostRelayUrlLabel =>
      isZh ? '外出 4G/5G 中继地址（可选）' : 'Remote 4G/5G Relay URL (optional)';
  String get hostRelayUrlHint => 'wss://your-relay.example/c/...';
  String get invalidRelayUrlError => isZh
      ? '中继地址必须是有效的 ws:// 或 wss:// 地址'
      : 'Relay URL must be a valid ws:// or wss:// URL';
  String get errDaemonOffline => isZh
      ? '盲中继已连通，但电脑端 Daemon 当前离线。请确认电脑端已开启 --relay 并保持在线。'
      : 'Relay is reachable, but the host daemon is currently offline. Make sure the host is running with --relay.';

  // Phase 2 Batch 3: Cache, Drafts, Queue, Attachments, Annotation, Settings & PIN Lock
  String get cachedPreviewBadge => isZh ? '离线预览' : 'Cached preview';
  String get queuePrompt => isZh ? '加入队列' : 'Queue';
  String queuedBannerTitle(int count) =>
      isZh ? '待发送队列 ($count)' : 'Queued ($count)';
  String queuedImagesPlaceholder(int count) =>
      isZh ? '[$count 张图片]' : '[$count image(s)]';
  String get autoSendQueueLabel => isZh ? '空闲时自动发送' : 'Auto-send';
  String get editQueuedTooltip => isZh ? '移回输入框编辑' : 'Edit in composer';
  String get serverQueueEditTooltip =>
      isZh ? '编辑排队消息' : 'Edit queued message';
  String get steerPromptTooltip =>
      isZh ? '立即插话引导' : 'Steer running turn';
  String get removeQueuedTooltip => isZh ? '移除此条' : 'Remove';
  String get queueFullError =>
      isZh ? '待发送队列已满，请先清理或等待发送完成。' : 'Send queue is full.';

  String get attachImageTooltip =>
      isZh ? '添加图片或截图' : 'Attach image or screenshot';
  String get annotateImageTooltip => isZh ? '标注截图' : 'Annotate image';
  String get removeAttachmentTooltip => isZh ? '移除附件' : 'Remove attachment';
  String get attachmentLimitError =>
      isZh ? '单条消息最多附加 4 张图片。' : 'At most 4 images per prompt.';
  String get attachmentTooLargeError => isZh
      ? '图片过大（单张上限 1.5 MB），请缩小后重试。'
      : 'Image is too large (1.5 MB max per image).';
  String get attachmentUnsupportedError => isZh
      ? '仅支持 PNG、JPEG 或 WebP 图片格式。'
      : 'Only PNG, JPEG, or WebP images are supported.';
  String get annotatorTitle => isZh ? '标注截图' : 'Annotate Image';
  String get annotatorPen => isZh ? '画笔' : 'Pen';
  String get annotatorArrow => isZh ? '箭头' : 'Arrow';
  String get annotatorRect => isZh ? '方框' : 'Box';
  String get annotatorUndo => isZh ? '撤销' : 'Undo';
  String get annotatorClear => isZh ? '清空' : 'Clear';
  String get annotatorDone => isZh ? '完成' : 'Done';

  String get settingsTitle => isZh ? '设置' : 'Settings';
  String get settingsSectionAppearance =>
      isZh ? '外观与阅读' : 'Appearance & Reading';
  String get themeModeLabel => isZh ? '主题模式' : 'Theme Mode';
  String get themeSystem => isZh ? '跟随系统' : 'System';
  String get themeLight => isZh ? '浅色' : 'Light';
  String get themeDark => isZh ? '深色' : 'Dark';
  String get languageLabel => isZh ? '界面语言' : 'Language';
  String get codeHighlightLabel =>
      isZh ? '代码与 Diff 语法高亮' : 'Code & Diff Syntax Highlighting';
  String get codeHighlightSubtitle => isZh
      ? '关闭后以纯等宽文本渲染，适合超长代码块或低配设备。'
      : 'Disable for plain monospace rendering on very large blocks.';
  String get settingsSectionBehavior =>
      isZh ? '发送与通知' : 'Composer & Notifications';
  String get settingsSectionConversation =>
      isZh ? '对话与流式输出' : 'Conversation & Streaming';
  String get followStreamingSettingLabel =>
      isZh ? '流式输出时自动跟随' : 'Follow Streaming Output';
  String get followStreamingSettingSubtitle => isZh
      ? '位于底部时跟随新内容，向上翻阅后暂停。'
      : 'Follow new output at the bottom; pause when you scroll up.';
  String get toolDetailsSettingLabel =>
      isZh ? '工具详情默认显示' : 'Default Tool Details';
  String get toolDetailsSettingSubtitle => isZh
      ? '手动展开和搜索命中优先；智能模式仅自动展开失败项。'
      : 'Manual choices and search matches take priority; Smart expands failures only.';
  String get toolDetailsSmart => isZh ? '智能' : 'Smart';
  String get toolDetailsCollapsed => isZh ? '全部收起' : 'Collapse All';
  String get toolDetailsExpanded => isZh ? '全部展开' : 'Expand All';
  String get groupToolsSettingLabel =>
      isZh ? '合并连续工具调用' : 'Group Consecutive Tool Calls';
  String get groupToolsSettingSubtitle => isZh
      ? '将连续工具调用（含文件编辑）折叠为活动摘要；子代理始终独立。'
      : 'Collapse consecutive tools (including edits) into one summary; subagents stay separate.';
  String get groupFailedToolsSettingLabel =>
      isZh ? '合并包含失败项的工具调用' : 'Include Failed Calls in Groups';
  String get groupFailedToolsSettingSubtitle => isZh
      ? '开启后失败或被拒项也会并入摘要并标出失败数；关闭则保持独立展开。'
      : 'Group failed or denied calls with a failure badge; turn off to keep failures standalone.';
  String get autoDrainSettingLabel =>
      isZh ? '空闲时自动发送队列消息' : 'Auto-send Queued Prompts';
  String get autoDrainSettingSubtitle => isZh
      ? '会话空闲且保持 E2EE 连接时自动依次发送队列中的指令。'
      : 'Automatically send queued prompts when connected and idle.';
  String get notificationsSettingLabel =>
      isZh ? '后台本地通知' : 'Background Local Notifications';
  String get notificationsSettingSubtitle => isZh
      ? '应用处于后台时，对权限审批和任务完成发送本机提醒（不经第三方推送）。'
      : 'Alert locally when approvals arrive or turns complete in the background.';
  String get settingsSectionSecurity => isZh ? '设备安全' : 'Device Security';
  String get pinLockLabel => isZh ? '应用 PIN 码锁' : 'PIN App Lock';
  String get pinLockEnabledSub => isZh
      ? '已开启（本地安全密钥库加盐哈希保护）'
      : 'Enabled (salted hash in device secure storage)';
  String get pinLockDisabledSub => isZh
      ? '未开启，可设置 4–8 位数字密码保护本机视图'
      : 'Off. Set a 4–8 digit PIN to lock Kiteon on resume.';
  String get setPinAction => isZh ? '设置 PIN 码' : 'Set PIN';
  String get changePinAction => isZh ? '修改 PIN 码' : 'Change PIN';
  String get disablePinAction => isZh ? '关闭 PIN 锁' : 'Disable PIN';
  String get lockNowAction => isZh ? '立即锁定' : 'Lock Now';
  String get enterCurrentPin => isZh ? '输入当前 PIN 码' : 'Current PIN';
  String get enterNewPin =>
      isZh ? '输入新 PIN 码（4–8 位数字）' : 'New PIN (4–8 digits)';
  String get confirmNewPin => isZh ? '再次确认新 PIN 码' : 'Confirm new PIN';
  String get pinInvalidFormat =>
      isZh ? 'PIN 码必须为 4–8 位纯数字' : 'PIN must be 4–8 digits';
  String get pinMismatch => isZh ? '两次输入的 PIN 码不一致' : 'PINs do not match';
  String get pinIncorrect => isZh ? 'PIN 码不正确' : 'Incorrect PIN';
  String pinCooldownText(int seconds) => isZh
      ? '尝试次数过多，请 $seconds 秒后再试'
      : 'Too many attempts. Try again in ${seconds}s';
  String get appLockedHeading => isZh ? 'Kiteon 已锁定' : 'Kiteon is Locked';
  String get appLockedSubtitle =>
      isZh ? '输入本机 PIN 码以解锁继续' : 'Enter your PIN to unlock';
  String get pinSecureStorageError => isZh
      ? '本机安全密钥库暂时不可用，出于保护原因保持锁定状态，请重试。'
      : 'Device secure storage is temporarily unavailable. Remaining locked for safety — please retry.';
  String get unlockAction => isZh ? '解锁' : 'Unlock';
  String get settingsSectionAbout => isZh ? '关于与许可' : 'About & Licenses';
  String get aboutPledge => isZh
      ? 'Apache-2.0 开源 · 本地优先 · 零遥测 · 应用层 E2EE'
      : 'Apache-2.0 Open Source · Local-first · Zero Telemetry · E2EE';
  String get openSourceLicenses =>
      isZh ? '第三方开源许可声明' : 'Open-Source Licenses & Notices';

  String localizeToolStatus(String status) =>
      switch (status.trim().toLowerCase()) {
        'pending' => isZh ? '等待中' : 'Pending',
        'in_progress' || 'running' => isZh ? '进行中' : 'Running',
        'completed' || 'done' => isZh ? '已完成' : 'Completed',
        'failed' || 'error' => isZh ? '失败' : 'Failed',
        'denied' || 'rejected' => isZh ? '已拒绝' : 'Denied',
        'cancelled' => isZh ? '已取消' : 'Cancelled',
        _ => status,
      };

  // Unified composer bubble, add sheet, context details, approval minimize, usage quick view
  String get addMenuTitle => isZh ? '添加' : 'Add';
  String get addTriggerTooltip =>
      isZh ? '添加（图片 / 命令）' : 'Add (photo / commands)';
  String get addPhotoLabel => isZh ? '照片' : 'Photos';
  String get addSlashCommandLabel => isZh ? '斜杠命令' : 'Commands';
  String statusRingTooltip(int? pct) => pct == null
      ? (isZh ? '连接状态 · 点按看上下文' : 'Connection status · tap for context')
      : (isZh
          ? '连接状态 · 上下文 $pct% · 点按看详情'
          : 'Connection · context $pct% · tap for details');
  String get contextCapacityTitle => isZh ? '上下文占用' : 'Context Window';
  String get expandDetailsTooltip => isZh ? '展开明细' : 'Show details';
  String get collapseDetailsTooltip => isZh ? '收起明细' : 'Hide details';
  String get minimizeBannerTooltip => isZh ? '暂时收起' : 'Minimize';
  String minimizedApprovalHint(String title) =>
      isZh ? '$title · 待处理' : '$title · Pending';
  String get questionCardTitle => isZh ? '等待你的回答' : 'Question';
  String get planApprovalTitle => isZh ? '计划审批' : 'Plan Approval';
  String get modeChangeTitle => isZh ? '模式切换确认' : 'Mode Change';
  String questionStepCounter(int current, int total) =>
      isZh ? '第 $current/$total 题' : '$current of $total';
  String get questionMultiSelectHint => isZh ? '可多选' : 'Select all that apply';
  String get questionOtherOption =>
      isZh ? '其他（自定义回答）' : 'Other (custom answer)';
  String get questionOtherInputHint => isZh ? '输入你的回答…' : 'Type your answer…';
  String get questionPrevAction => isZh ? '上一题' : 'Back';
  String get questionNextAction => isZh ? '下一题' : 'Next';
  String get questionSubmitAction => isZh ? '提交回答' : 'Submit';
  String get questionDismissAction => isZh ? '稍后再说' : 'Dismiss';
  String get planViewFullAction => isZh ? '展开完整计划' : 'View full plan';
  String get approvalInputHeading => isZh ? '参数详情' : 'Details';
  String minimizedQuestionHint(String title) =>
      isZh ? '$title · 待回答' : '$title · Question pending';
  String minimizedPlanHint(String title) =>
      isZh ? '$title · 待审批计划' : '$title · Plan pending';
  String get copyThreadIdAction => isZh ? '复制会话 ID' : 'Copy thread ID';
  String get threadIdCopied => isZh ? '会话 ID 已复制' : 'Thread ID copied';
  String get moreActionsTooltip => isZh ? '更多操作' : 'More actions';
  String get jumpTurnStartAction => isZh ? '回到本回合开始' : 'Jump to turn start';
  String get collapseTurnOutputAction =>
      isZh ? '收起本回合过程' : 'Collapse turn work';
  String get expandTurnOutputAction => isZh ? '展开本回合过程' : 'Expand turn work';
  String get thoughtLevelHeading => isZh ? '思考强度' : 'Reasoning';
  String get thoughtLevelUnavailableHint =>
      isZh ? '当前档不可用，已按默认档显示' : 'Current level unavailable; showing default';

  String get usageQuickTitle => isZh ? '用量速览' : 'Usage';
  String get usageQuickTooltip => isZh ? '用量速览' : 'Usage overview';
  String usageUpdatedAt(String hhmm) => isZh ? '更新于 $hhmm' : 'Updated $hhmm';
  String get usageRefreshTooltip => isZh ? '刷新用量' : 'Refresh usage';
  String get usageCustomizeTooltip =>
      isZh ? '自定义与添加额度' : 'Customize & add quotas';
  String get usageHostSummaryTitle =>
      isZh ? '当前主机上下文概览' : 'Host Session Context';
  String get usageActiveThreadsLabel => isZh ? '运行中 / 待审批' : 'Active';
  String get usageTotalThreadsLabel => isZh ? '当前会话数' : 'Threads';
  String get usageNoActiveContextHint => isZh
      ? '打开任意会话后将在此展示上下文占用与引擎分布。'
      : 'Open a thread to inspect live context usage and engine stats here.';
  String get usageHostProvidersHeading =>
      isZh ? '主机订阅额度' : 'Host Subscriptions';
  String get usageExternalHeading => isZh ? '自定义直连额度' : 'Direct API Quotas';
  String get usageRemainingLabel => isZh ? '剩余' : 'left';
  String usageResetAtLabel(String time) => isZh ? '$time 重置' : 'Resets $time';
  String get usageUnavailableLabel => isZh ? '暂无可用额度数据' : 'Quota unavailable';
  String get usageCustomizeTitle => isZh ? '自定义用量速览' : 'Customize Usage';
  String get usageAddAccountAction => isZh ? '添加订阅额度' : 'Add Quota Account';
  String get usageEditAccountTitle => isZh ? '编辑订阅额度' : 'Edit Quota Account';
  String get usageProviderLabel => isZh ? '服务平台' : 'Provider';
  String get usageAccountAliasLabel =>
      isZh ? '备注名（可选）' : 'Account label (optional)';
  String get usageAccountAliasHint =>
      isZh ? '如：主号 / 备用' : 'e.g. Primary / Team';
  String get usageApiKeyLabel => 'API Key';
  String get usageApiKeyHint =>
      isZh ? '仅保存在本机安全密钥库' : 'Stored in device secure storage only';
  String get usageBaseUrlLabel =>
      isZh ? '自定义 HTTPS 地址（可选）' : 'Custom HTTPS Base URL (optional)';
  String get usageDirectEndpointPrefix =>
      isZh ? '将直连：' : 'Direct HTTPS endpoint: ';
  String get usageSecurityNoteTitle =>
      isZh ? '安全说明 · 零中转直连' : 'Security · Direct HTTPS Only';
  String get usageSecurityNoteBody => isZh
      ? 'API Key 仅加密保存在本机安全存储中，不会上传到电脑端或任何中继服务器。仅在你主动打开用量速览或刷新时直连上方官方 HTTPS 地址；禁止重定向以防凭证泄露。'
      : 'API keys stay encrypted in device secure storage and are never sent to your host daemon or any relay. Requests go directly to the HTTPS endpoint shown above only when you open or refresh Usage, with redirects disabled.';
  String get usageNoExternalEntriesHint => isZh
      ? '尚未配置外部订阅额度。默认完全静默零请求，可按需添加 Kimi、OpenCode Go、GLM、MiMo 或 Ollama Cloud。'
      : 'No direct API quota accounts added. Zero outbound calls are made unless you add an account.';
  String get usageSaveAction => isZh ? '保存' : 'Save';
  String get usageInvalidKeyError => isZh
      ? '请输入有效的 API Key（仅限可见 ASCII 字符）'
      : 'Enter a valid API key (printable ASCII only)';
  String get usageInvalidUrlError => isZh
      ? '自定义地址必须是干净的 https:// 地址'
      : 'Custom base URL must be a valid https:// URL';
  String get usageSettingsEntryTitle => isZh ? '订阅与主机用量' : 'Usage & Quotas';
  String get usageSettingsEntrySubtitle => isZh
      ? '查看主机订阅剩余额度、会话上下文或配置直连查询'
      : 'View host quotas, active context, or manage direct API quota checks';
  String get usageEditAccountTooltip => isZh ? '编辑账户' : 'Edit account';
  String get usageDeleteAccountTooltip => isZh ? '删除账户' : 'Delete account';
  String get usageToggleKeyVisibilityTooltip =>
      isZh ? '显示或隐藏 API Key' : 'Toggle API key visibility';

  // ADR 0006: Optional Project/Workspace hierarchy, Workspace CRUD & Tab Drop-Down
  String get errWorkspaceNotFound =>
      isZh ? '该工作区已不存在或已被归档。' : 'Workspace not found or already archived.';
  String get errUnsupportedByBackend => isZh
      ? '当前主机后端暂不支持此工作区操作。'
      : 'This workspace action is not supported by the current host backend.';
  String get errConnectorOffline => isZh
      ? '该连接器当前离线，请检查对应桌面宿主服务是否正在运行。'
      : 'This connector is currently offline. Check that the local desktop host is running.';
  String get errUnsupportedInBridge => isZh
      ? '当前桌面桥接后端暂不支持该操作（如跨供应商引擎切换）。'
      : 'This action is not supported by the active desktop bridge backend.';
  String get errOrcaUnpaired => isZh
      ? 'Orca 尚未配对，请在桌面控制台粘贴 orca://pair 配对码。'
      : 'Orca is not paired yet. Paste an orca://pair code in the desktop console.';
  String get errOrcaReconnecting => isZh
      ? 'Orca 正在重连同步，请稍后重试。'
      : 'Orca is briefly reconnecting and re-syncing. Please retry shortly.';
  String get errRpcTimeout => isZh
      ? '请求超时，桌面端未及时响应，请稍后重试。'
      : 'Request timed out waiting for the desktop host. Please retry.';
  String get errQueueEditConflict => isZh
      ? '该排队消息已在另一端修改，请刷新后重试。'
      : 'This queued message was modified elsewhere. Please refresh and retry.';
  String get errQueueNotEditable => isZh
      ? '该排队项不支持编辑。'
      : 'This queued item cannot be edited.';
  String get errQueueItemNotFound => isZh
      ? '未找到该排队消息，可能已被发送或移除。'
      : 'Queued message not found — it may have already been sent or removed.';
  String get errQueueItemAlreadySent => isZh
      ? '该排队消息已发送，无法再修改或移除。'
      : 'This queued message has already been sent.';
  String get errQueueMoveStale => isZh
      ? '队列顺序已变化，请刷新后再调整。'
      : 'Queue order changed. Please refresh and try again.';
  String get errQueueRefused => isZh
      ? '桌面端拒绝了该队列操作。'
      : 'The desktop host refused this queue action.';
  String get errQueueConflict => isZh
      ? '排队项已在桌面端变更，已为你刷新。'
      : 'Queued item changed on desktop; list refreshed.';
  String get errPermissionStale => isZh
      ? '该审批已在桌面端或其他设备处理。'
      : 'This approval was already resolved elsewhere.';
  String get errOrcaMutationRefused => isZh
      ? 'Orca 拒绝了该操作，请检查当前会话状态后重试。'
      : 'Orca refused this action. Check the session state and try again.';
  String get errInvalidWorkspace => isZh
      ? '工作区路径或项目配置无效，请检查后重试。'
      : 'Invalid workspace path or project configuration.';
  String get errCreateWorkspaceFailed => isZh
      ? '创建工作区失败，请检查目录、Git 仓库状态或分支名后重试。'
      : 'Failed to create workspace. Check the path, repository state, or branch name.';
  String get errRenameWorkspaceFailed => isZh
      ? '重命名工作区失败，请稍后重试。'
      : 'Failed to rename workspace. Please try again.';
  String get errArchiveWorkspaceFailed => isZh
      ? '归档工作区失败或已被取消。'
      : 'Failed to archive workspace or the action was canceled.';
  String get otherProject => isZh ? '未归类项目' : 'Other Projects';
  String get unassignedWorkspaceGroup => isZh ? '独立对话' : 'Standalone Threads';
  String get newWorkspaceAction => isZh ? '新建工作区' : 'New Workspace';
  String get newWorkspaceTitle => isZh ? '新建工作区' : 'New Workspace';
  String get newTabAction => isZh ? '新建标签页' : 'New Tab';
  String get newTabInWorkspaceAction =>
      isZh ? '在此工作区新建对话' : 'New Tab in Workspace';
  String get renameWorkspaceAction => isZh ? '重命名工作区' : 'Rename Workspace';
  String get renameWorkspaceTitle => isZh ? '重命名工作区' : 'Rename Workspace';
  String get workspaceTitleLabel => isZh ? '工作区名称' : 'Workspace title';
  String get workspaceTitleOptionalHint =>
      isZh ? '留空则默认使用分支或目录名' : 'Optional (defaults to branch or folder name)';
  String get archiveWorkspaceAction => isZh ? '归档工作区' : 'Archive Workspace';
  String get archiveWorkspaceConfirmTitle =>
      isZh ? '归档工作区？' : 'Archive workspace?';
  String archiveWorkspaceConfirmBody(String name, {int tabCount = 0}) => isZh
      ? (tabCount > 0
          ? '将从活跃列表归档工作区「$name」及其中的 $tabCount 个对话标签页（在桌面端可恢复，不会删除本地项目目录）。'
          : '将从活跃列表归档工作区「$name」（在桌面端可恢复，不会删除本地项目目录）。')
      : (tabCount > 0
          ? 'Archive workspace "$name" and its $tabCount active tab(s)? This is reversible on desktop and keeps local project folders intact.'
          : 'Archive workspace "$name"? This is reversible on desktop and keeps local project folders intact.');
  String get archiveAction => isZh ? '归档' : 'Archive';
  String get workspaceCreatedNotice => isZh ? '已创建工作区' : 'Workspace created';
  String get workspaceRenamedNotice => isZh ? '工作区已重命名' : 'Workspace renamed';
  String get workspaceArchivedNotice => isZh ? '工作区已归档' : 'Workspace archived';
  String get copyWorkspacePathAction => isZh ? '复制路径' : 'Copy path';
  String get workspacePathCopied => isZh ? '工作区路径已复制' : 'Workspace path copied';
  String get workspaceKindLabel => isZh ? '工作区类型' : 'Workspace Type';
  String get workspaceKindDirectory => isZh ? '本地目录' : 'Local Directory';
  String get workspaceKindWorktree => isZh ? 'Git Worktree' : 'Git Worktree';
  String get workspaceProjectLabel => isZh ? '所属项目' : 'Project';
  String get workspaceCustomPathOption => isZh ? '自定义路径' : 'Custom path';
  String get worktreeModeLabel => isZh ? '分支模式' : 'Branch Mode';
  String get worktreeModeBranchOff => isZh ? '新建分支' : 'New Branch';
  String get worktreeModeCheckout => isZh ? '检出已有分支' : 'Checkout Branch';
  String get branchNameLabel => isZh ? '分支名' : 'Branch name';
  String get branchNameHintBranchOff => isZh
      ? '例如 feat/mobile-tabs（可留空自动生成）'
      : 'e.g. feat/mobile-tabs (optional)';
  String get branchNameHintCheckout => isZh
      ? '例如 feat/existing-branch（必填）'
      : 'e.g. feat/existing-branch (required)';
  String get baseBranchLabel => isZh ? '基于分支（可选）' : 'Base branch (optional)';
  String get baseBranchHint =>
      isZh ? '例如 origin/main 或 main' : 'e.g. origin/main or main';
  String get errWorkspacePathRequired =>
      isZh ? '请选择项目或输入有效目录路径' : 'Choose a project or enter a valid path';
  String get errBranchRequiredForCheckout =>
      isZh ? '检出已有分支时必须填写分支名' : 'Branch name is required for checkout mode';
  String get errInvalidBranchName =>
      isZh ? '分支名包含无效字符或格式' : 'Invalid git branch name format';
  String get errInvalidWorkspaceTitle =>
      isZh ? '请输入 1–160 字的有效工作区名称' : 'Enter a valid title (1–160 characters)';
  String workspaceTabCountLabel(int count) => count == 0
      ? (isZh ? '空工作区' : 'Empty')
      : (isZh ? '$count 个标签页' : (count == 1 ? '1 tab' : '$count tabs'));
  String workspaceCountLabel(int count) => isZh ? '$count 个工作区' : '$count';
  String get emptyWorkspaceTitle =>
      isZh ? '该工作区还没有对话' : 'No conversations in this workspace yet';
  String get emptyWorkspaceHint => isZh
      ? '在此工作区中新建一个标签页，即可直接与 Agent 对话。'
      : 'Start a new tab in this workspace to chat with an agent.';
  String get toggleTabSwitcherTooltip =>
      isZh ? '切换当前工作区标签页' : 'Switch workspace tabs';
  String get workspaceTabsHeading => isZh ? '工作区标签页' : 'Workspace Tabs';
  String get pinnedBadge => isZh ? '置顶' : 'Pinned';

  String localizeModeName(String modeId, [String? fallback]) {
    final key = modeId.trim().toLowerCase().replaceAll('-', '_');
    return switch (key) {
      'build' || 'ask_before_changes' => isZh ? '变更前确认' : 'Ask before changes',
      'edit' || 'auto_edit' => isZh ? '自动编辑' : 'Auto edit',
      'accept_edits' => isZh ? '自动接受编辑' : 'Accept edits',
      'own' => isZh ? '自主权限' : 'Own',
      'default' => isZh ? '默认' : 'Default',
      'on' => isZh ? '开启' : 'On',
      'off' => isZh ? '关闭' : 'Off',
      'guarded' => isZh ? '自主模式' : 'Autonomous',
      'plan' || 'architect' => isZh ? '计划模式' : 'Plan mode',
      'yolo' ||
      'full_access' ||
      'bypasspermissions' =>
        isZh ? '完全访问' : 'Full access',
      'code' => isZh ? '编码模式' : 'Code',
      'ask' || 'read_only' || 'readonly' => isZh ? '只读问答' : 'Ask',
      'auto' => isZh ? '自动模式' : 'Auto',
      _ => (fallback != null && fallback.trim().isNotEmpty)
          ? fallback.trim()
          : modeId,
    };
  }

  String localizeModeDescription(String modeId) =>
      switch (modeId.trim().toLowerCase().replaceAll('-', '_')) {
        'build' || 'ask_before_changes' => isZh
            ? '修改文件或执行命令前先询问'
            : 'Ask before editing files or running commands',
        'edit' || 'auto_edit' => isZh
            ? '自动编辑文件，危险命令前确认'
            : 'Auto-edit files, ask before risky commands',
        'accept_edits' => isZh
            ? '自动应用文件修改，其余高危操作仍需确认'
            : 'Auto-apply file edits; confirm other risky actions',
        'own' => isZh
            ? '按工作区独立配置执行权限策略'
            : 'Follow workspace-specific permission policy',
        'guarded' =>
          isZh ? '自主推进，遇到风险操作时询问' : 'Work autonomously, ask on risky actions',
        'plan' ||
        'architect' =>
          isZh ? '先分析代码并输出计划，不直接改动' : 'Inspect code and propose a plan first',
        'yolo' || 'full_access' || 'bypasspermissions' => isZh
            ? '减少确认次数地直接编辑与运行'
            : 'Edit and run with fewer confirmation prompts',
        'code' =>
          isZh ? '标准编码与工具执行模式' : 'Standard coding and tool execution mode',
        'ask' ||
        'read-only' ||
        'readonly' =>
          isZh ? '只读讨论，不修改工作区文件' : 'Read-only Q&A without file edits',
        'auto' => isZh ? '按引擎默认策略自动决策' : 'Automatic engine policy',
        _ => '',
      };

  String localizeThoughtLevel(String raw, [String? fallback]) {
    final key = raw.trim().toLowerCase();
    return switch (key) {
      'off' || 'none' => isZh ? '关闭' : 'Off',
      'minimal' => isZh ? '极低' : 'Minimal',
      'low' => isZh ? '低' : 'Low',
      'medium' || 'med' || 'standard' || 'normal' => isZh ? '标准' : 'Medium',
      'think' => isZh ? '思考' : 'Think',
      'high' => isZh ? '高' : 'High',
      'xhigh' => isZh ? '极高' : 'XHigh',
      'max' || 'ultra' => isZh ? '最高' : 'Max',
      'on' => isZh ? '开启' : 'On',
      _ => (fallback != null && fallback.trim().isNotEmpty)
          ? fallback.trim()
          : raw,
    };
  }

  String get loadEarlierMessages => isZh ? '加载更早消息' : 'Load earlier messages';
  String get loadingEarlierMessages =>
      isZh ? '正在加载更早消息…' : 'Loading earlier messages…';

  // Phase 5.6-A: Backend Capabilities Card & Onboarding Summary (ADR 0007)
  String get capabilitiesTitle => isZh ? '后端能力详情' : 'Backend Capabilities';
  String get activeBackendCapabilitiesTitle =>
      isZh ? '当前主机后端能力' : 'Active Backend Capabilities';
  String get capabilitiesDetailsAction => isZh ? '能力详情' : 'Details';
  String capabilitiesBannerSummary(String backendName, String verdict) => isZh
      ? '已连接 $backendName · $verdict'
      : 'Connected to $backendName · $verdict';
  String get continuityLiveDesktop =>
      isZh ? '桌面实时接续' : 'Live Desktop Continuity';
  String get continuityHeadlessLocal =>
      isZh ? '本地无头托管' : 'Headless Local Host';
  String get deleteSemanticsArchive =>
      isZh ? '删除映射为可逆归档' : 'Safe archive on delete';
  String get deleteSemanticsDelete =>
      isZh ? '永久删除本地记录' : 'Permanent local delete';
  String capabilitiesSupportedCount(int supported, int total) =>
      isZh ? '支持 $supported/$total 项' : '$supported/$total supported';
  String get connectionDetailsE2eeVerified =>
      isZh ? '端到端加密 (E2EE)' : 'E2EE Verified';
  String get capabilitiesUnavailableHint => isZh
      ? '当前连接的守护进程未上报能力清单，已按兼容模式运行。'
      : 'This daemon did not report a capability snapshot; running in compatibility mode.';
  String capabilityLevelLabel(CapabilitySupportLevel level) => switch (level) {
        CapabilitySupportLevel.native => isZh ? '原生' : 'Native',
        CapabilitySupportLevel.emulated => isZh ? '桥接模拟' : 'Emulated',
        CapabilitySupportLevel.partial => isZh ? '部分支持' : 'Partial',
        CapabilitySupportLevel.unsupported => isZh ? '不支持' : 'Unsupported',
      };
  String get capabilityTierL0 =>
      isZh ? 'L0 · 基础接入基线' : 'L0 · Admission Baseline';
  String get capabilityTierL1 =>
      isZh ? 'L1 · 核心移动编码体验' : 'L1 · Core Coding Experience';
  String get capabilityTierL2 =>
      isZh ? 'L2 · 按需能力扩展' : 'L2 · Optional Extensions';
  String get capL01CompliantAccess =>
      isZh ? '合规协议与生命周期' : 'Compliant access & lifecycle';
  String get capL02SessionCrud =>
      isZh ? '会话列表与增删改' : 'Session discovery & CRUD';
  String get capL03TurnStreaming =>
      isZh ? '流式输出与取消' : 'Turn streaming & cancel';
  String get capL04LosslessSync =>
      isZh ? '断线重连与增量同步' : 'Reconnect & lossless sync';
  String get capL11LiveDesktop =>
      isZh ? '桌面实时会话接续' : 'Live desktop continuity';
  String get capL12ProcessTransparency =>
      isZh ? '思考过程与工具卡片' : 'Process transparency (thought + tools)';
  String get capL13StructuredDiff =>
      isZh ? '结构化代码 Diff' : 'Structured code diff';
  String get capL14PermissionApproval =>
      isZh ? '权限审批与交互确认' : 'Permission approval & prompts';
  String get capL15RuntimeControls =>
      isZh ? '模型 / 模式 / 深度控制' : 'Runtime controls (model / mode)';
  String get capL21ImageAttachments =>
      isZh ? '图片附件发送' : 'Image attachments';
  String get capL22HistoryPagination =>
      isZh ? '向上加载历史记录' : 'Upward history pagination';
  String get capL23CommandsAndContext =>
      isZh ? '斜杠命令与上下文进度' : 'Slash commands & context meter';
  String get capL24WorkspaceHierarchy =>
      isZh ? '项目 / 工作区 / 标签页层级' : 'Project / workspace / tab hierarchy';
  String get capL25CrossEngineHandoff =>
      isZh ? '同会话跨引擎接力' : 'Same-thread cross-engine handoff';
  String get capL26ProviderUsage =>
      isZh ? '供应商额度与用量速览' : 'Provider usage & quota view';
  String get mountedConnectorsTitle =>
      isZh ? '已挂载连接器' : 'Mounted Connectors';
  String get connectorOnline => isZh ? '在线' : 'Online';
  String get connectorOffline => isZh ? '离线' : 'Offline';
  String verificationTierLabel(VerificationTier tier) => switch (tier) {
        VerificationTier.gate0Verified => isZh ? '实机验通' : 'Live-Verified',
        VerificationTier.contractVerified =>
          isZh ? '协议契约验通' : 'Contract-Tested',
        VerificationTier.unverifiedCustom =>
          isZh ? '自定义 / 未实测预设' : 'Custom / Unverified',
      };
  String get engineTextOnlyTag => isZh ? '仅文本' : 'Text-only';

  // Phase 6 (ADR 0009): Large-screen & foldable adaptive cockpit
  String get resizeSidebarTooltip => isZh
      ? '拖动调节侧栏宽度（双击重置）'
      : 'Drag to resize sidebar (double-tap to reset)';
  String get swipeExpandSidebarTooltip =>
      isZh ? '点击或向右滑动展开任务列表' : 'Tap or swipe right to open thread list';
  String get inlineWorkspaceTabsTooltip =>
      isZh ? '工作区标签页' : 'Workspace tabs';
  String get diffViewUnified => isZh ? '统一' : 'Unified';
  String get diffViewSplit => isZh ? '并排' : 'Split';
  String get diffFilesHeading => isZh ? '变更文件' : 'Changed Files';
  String get diffOldSideLabel => isZh ? '修改前' : 'Before';
  String get diffNewSideLabel => isZh ? '修改后' : 'After';
  String get inspectorTabDiff => 'Diff';
  String get inspectorTabSubagent => isZh ? '子代理' : 'Subagent';
  String get inspectorTabPlan => isZh ? '计划' : 'Plan';
  String get inspectorExpandTooltip => isZh ? '全屏展开查看' : 'Expand full screen';
  String get inspectorCloseTooltip => isZh ? '关闭检视面板' : 'Close inspector';
  String get inspectorOpenTooltip =>
      isZh ? '点击或向左滑动打开检视面板' : 'Tap or swipe left to open inspector';
  String get inspectorNoSubagents =>
      isZh ? '当前会话暂无子代理记录' : 'No subagent activity in this thread yet';
  String get inspectorNoPlan =>
      isZh ? '当前会话暂无计划文档' : 'No active plan document in this thread';
  String get inspectorPlanApprovalHint => isZh
      ? '可在左侧对话中直接批准或提出修改意见'
      : 'Approve or request changes directly from the conversation on the left';
  String get resizeInspectorTooltip => isZh
      ? '拖动调节检视面板宽度（双击重置）'
      : 'Drag to resize inspector (double-tap to reset)';
  String get multiPaneLayoutTooltip =>
      isZh ? '多窗格布局' : 'Multi-pane layout';
  String get multiPaneLayoutSingle => isZh ? '单窗格 (1)' : '1 Pane';
  String get multiPaneLayoutSplit2 => isZh ? '左右双窗格 (2)' : '2 Panes';
  String get multiPaneLayoutSplit3TopTwo =>
      isZh ? '三窗格 (上2下1)' : '3 Panes (2+1)';
  String get multiPaneLayoutSplit3BottomTwo =>
      isZh ? '三窗格 (上1下2)' : '3 Panes (1+2)';
  String get multiPaneLayoutGrid4 => isZh ? '四窗格 (2×2)' : '4 Panes (2×2)';
  String get multiPaneReplyHint =>
      isZh ? '轻点回复当前聚焦会话…' : 'Tap to reply to focused thread…';
  String multiPaneReplyingTo(String title) =>
      isZh ? '回复：$title' : 'Replying to $title';
  String get multiPaneCollapseReplyTooltip =>
      isZh ? '收起输入框' : 'Collapse composer';
  String get multiPaneSwapThreadTooltip =>
      isZh ? '切换此窗格会话' : 'Switch thread in pane';
  String get multiPaneChooseThreadTitle =>
      isZh ? '选择窗格会话' : 'Choose thread for pane';
  String get multiPaneEmptySlotHint =>
      isZh ? '此窗格尚未绑定会话' : 'No thread assigned to this pane';
  String get multiPaneChooseThreadAction =>
      isZh ? '选择已有会话' : 'Choose thread';
  String get multiPaneMaximizeTooltip =>
      isZh ? '临时全屏放大此窗格' : 'Maximize pane temporarily';
  String get multiPaneRestoreGridAction =>
      isZh ? '恢复多窗格' : 'Restore grid';
  String get multiPaneClosePaneTooltip =>
      isZh ? '关闭此窗格' : 'Close pane';
  String get multiPaneAddToSplitAction =>
      isZh ? '在分屏中打开' : 'Open in split pane';
  String multiPaneSlotBadge(int index) =>
      isZh ? '窗格 $index' : 'Pane $index';

  // P2 UI Hardening strings
  String get undoAction => isZh ? '撤销' : 'Undo';
  String draftReplacedUndoNotice(String preview) =>
      isZh ? '已替换草稿「$preview」' : 'Replaced draft "$preview"';
  String get emptyWorkspacePathError =>
      isZh ? '请输入电脑端工作区路径' : 'Please enter a host workspace path';
  String get operationInProgressError =>
      isZh ? '当前有操作正在进行中，请稍候' : 'Another operation is in progress';
  String get createThreadFailedError =>
      isZh ? '创建会话失败，请重试。' : 'Failed to create thread. Please try again.';
  String get sendPromptFailedError =>
      isZh ? '发送失败，请检查连接后重试。' : 'Failed to send message. Check connection and retry.';
  String get queueEditAttachmentsUnsupportedError => isZh
      ? '当前会话不可用或不支持图片附件，已保留排队消息。'
      : 'This thread is unavailable or does not support image attachments; queued message kept.';
  String clipboardPairingRelayHost(String host) =>
      isZh ? '中继: $host' : 'Relay: $host';
  String clipboardPairingFingerprint(String fp) =>
      isZh ? '指纹: $fp' : 'Key: $fp';

  // Phase 2A: Workspace read-only diff, assistants section, receipts & dual controls
  String get workspaceDiffSourceWorkspace => isZh ? '工作区' : 'Workspace';
  String get workspaceDiffSourceSession => isZh ? '回合' : 'Session';
  String workspaceDiffSourceWorkspaceCount(int n) =>
      isZh ? '工作区 ($n)' : 'Workspace ($n)';
  String workspaceDiffSourceSessionCount(int n) =>
      isZh ? '回合 ($n)' : 'Session ($n)';
  String get workspaceDiffAction => isZh ? '查看工作区变更' : 'Workspace changes';
  String get workspaceDiffTitle => isZh ? '工作区变更' : 'Workspace Changes';
  String get workspaceDiffEmpty =>
      isZh ? '当前工作区暂无未提交变更' : 'No uncommitted changes in this workspace';
  String get workspaceDiffUnsupported =>
      isZh ? '此工作区不支持只读变更查看' : 'Read-only workspace diff is unavailable';
  String get workspaceDiffLoading => isZh ? '正在加载变更…' : 'Loading changes…';
  String get workspaceDiffRetry => isZh ? '重试' : 'Retry';
  String get workspaceDiffGroupStaged => isZh ? '已暂存' : 'Staged';
  String get workspaceDiffGroupUnstaged => isZh ? '工作区修改' : 'Working';
  String get workspaceDiffGroupUntracked => isZh ? '未跟踪' : 'Untracked';
  String get workspaceDiffGroupBranch => isZh ? '分支对比' : 'Branch';
  String get workspaceDiffBinaryTitle =>
      isZh ? '二进制文件，暂不支持预览文本差异' : 'Binary file — text diff unavailable';
  String get workspaceDiffBinaryBadge => isZh ? '二进制' : 'Binary';
  String get workspaceDiffImageLabel => isZh ? '图片文件' : 'Image file';
  String get workspaceDiffDeletedLabel => isZh ? '已删除' : 'Deleted';
  String get workspaceDiffTooLargeTitle =>
      isZh ? '文件过大，已跳过文本差异预览' : 'File too large for inline diff preview';
  String get workspaceDiffTruncatedNotice =>
      isZh ? '内容已按上下文截断以节省流量' : 'Diff compacted around changed hunks';
  String get workspaceDiffReadOnlyHint =>
      isZh ? '只读预览' : 'Read-only';
  String get workspaceDiffRefreshTooltip =>
      isZh ? '刷新' : 'Refresh';
  String workspaceDiffTruncatedCount(int shown, int? total) => isZh
      ? (total != null ? '仅显示前 $shown / $total 项' : '仅显示前 $shown+ 项')
      : (total != null ? 'Showing first $shown of $total items' : 'Showing first $shown+ items');
  String get assistantsSectionTitle => isZh ? '助手' : 'Assistants';
  String get assistantThreadPrefix => isZh ? '助手' : 'Assistant';
  String get homeThreadBadge => isZh ? '主对话' : 'Home';
  String get copyReviewLinkAction => isZh ? '复制 PR/MR 链接' : 'Copy PR/MR link';
  String get reviewLinkCopied => isZh ? '已复制链接' : 'Link copied';
  String get receiptFromDesktop => isZh ? '桌面端已处理' : 'Resolved on desktop';
  String receiptFromNamedDesktop(String name) =>
      isZh ? '桌面端（$name）已处理' : 'Resolved on $name';
  String get receiptFromMobile => isZh ? '移动端已处理' : 'Resolved on mobile';
  String get receiptFromOther => isZh ? '其他设备已处理' : 'Resolved on another device';
  String receiptFromNamedOther(String name) =>
      isZh ? '$name 已处理' : 'Resolved on $name';
  String get receiptCancelledPrefix => isZh ? '已取消' : 'Cancelled';
  String get receiptViewPlanAction => isZh ? '查看计划' : 'View plan';
  String get dualControlPlanLabel => isZh ? '计划' : 'Plan';
  String get dualControlPlanOn => isZh ? '计划 · 开' : 'Plan: On';
  String get dualControlPermissionHeading => isZh ? '权限模式' : 'Permission Mode';
  String get dualControlPlanHeading => isZh ? '规划模式' : 'Plan Mode';
  String get questionStepAnsweredHint => isZh ? '已答' : 'Answered';

  // Phase 2B: Server queue, steering, non-blocking async question & multi-pane focus
  String serverQueueTitle(int n) =>
      isZh ? '待发送队列 ($n)' : 'Pending queue ($n)';
  String get serverQueueSteerLabel => isZh ? '插话 ↳' : 'Steer ↳';
  String get serverQueueInterruptLabel => isZh ? '打断并发送' : 'Interrupt & send';
  String get serverQueueInterruptConfirmTitle =>
      isZh ? '打断并立即发送？' : 'Interrupt and send?';
  String get serverQueueInterruptConfirmBody => isZh
      ? '这将中止当前正在运行的回复并立即发送该排队消息。'
      : 'This stops the active turn and sends this queued message immediately.';
  String get serverQueueSendNowLabel => isZh ? '立即发送' : 'Send now';
  String get serverQueueResumeLabel => isZh ? '恢复队列' : 'Resume queue';
  String get serverQueuePausedStopped =>
      isZh ? '队列已暂停（任务已停止）' : 'Queue paused (stopped)';
  String get serverQueuePausedFailed =>
      isZh ? '队列已暂停（发送失败）' : 'Queue paused (failed)';
  String get serverQueuePausedRestarted =>
      isZh ? '队列已暂停（服务已重启）' : 'Queue paused (restarted)';
  String get serverQueuePausedOther =>
      isZh ? '队列已暂停' : 'Queue paused';
  String get serverQueueSteerBadge => isZh ? '插话' : 'Steer';
  String get serverQueueReturnedBadge => isZh ? '已退回' : 'Returned';
  String get serverQueueItemPausedBadge => isZh ? '已暂停' : 'Paused';
  String get serverQueueEditTitle => isZh ? '编辑排队消息' : 'Edit queued message';
  String get serverQueueEditHint => isZh ? '输入消息内容' : 'Message text';
  String get serverQueueMoveUpTooltip => isZh ? '上移' : 'Move up';
  String get serverQueueMoveDownTooltip => isZh ? '下移' : 'Move down';
  String get asyncQuestionBadge =>
      isZh ? '附加提问 · 可继续输入' : 'Async question · keep typing';
  String get asyncQuestionReplyAction => isZh ? '回复' : 'Reply';
  String get asyncQuestionSkipAction => isZh ? '跳过' : 'Skip';
  String serverQueueAttachmentCount(int n) =>
      isZh ? '$n 张图片' : '$n img';
  String get serverQueueEditTooLarge =>
      isZh ? '内容超过 256 KB 上限' : 'Message exceeds 256 KB limit';
  String get serverQueueEditEmpty =>
      isZh ? '消息内容不能为空' : 'Message cannot be empty';
  String get serverQueueDismissErrorTooltip =>
      isZh ? '关闭错误提示' : 'Dismiss error';
  String get multiPaneNeedsInputBadge => isZh ? '待审批' : 'Approve';
  String multiPaneHiddenNeedsInput(int paneNumber) => isZh
      ? '窗格 $paneNumber 待审批 · 点击查看'
      : 'Pane $paneNumber needs input · View';

  // Wave 1: Work Items & Needs-you decision flow
  String get workItemsTitle => isZh ? '事项' : 'Items';
  String get workItemsNeedsYou => isZh ? '待你确认' : 'Needs you';
  String get workItemsNeedsYouOnly => isZh ? '仅看待你确认' : 'Needs you only';
  String get workItemsInProgress => isZh ? '进行中' : 'In progress';
  String get workItemsWaiting => isZh ? '等待中' : 'Waiting';
  String get workItemsPlanned => isZh ? '计划中' : 'Planned';
  String get workItemsDone => isZh ? '已完成' : 'Done';
  String get workItemsCanceled => isZh ? '已取消' : 'Canceled';
  String get workItemsClosed => isZh ? '已结束' : 'Closed';
  String get workItemsAllItems => isZh ? '全部事项' : 'All items';
  String get workItemsDoneMeans => isZh ? '验收标准' : 'Done means';
  String get workItemsLinks => isZh ? '关联' : 'Links';
  String get workItemsActivity => isZh ? '讨论与动态' : 'Activity';
  String get workItemsLoadEarlier => isZh ? '加载更早记录' : 'Load earlier';
  String get workItemsLoadMore => isZh ? '加载更多' : 'Load more';
  String get workItemsShowMore => isZh ? '展开' : 'Show more';
  String get workItemsShowLess => isZh ? '收起' : 'Show less';
  String get workItemsEmpty => isZh ? '暂无事项' : 'No items yet';
  String get workItemsEmptyNeedsYou =>
      isZh ? '暂无待你确认的事项' : 'Nothing needs your attention';
  String get workItemsErrorLoad => isZh ? '加载事项失败' : 'Failed to load items';
  String get workItemsRetry => isZh ? '重试' : 'Retry';
  String get workItemsRecommended => isZh ? '推荐' : 'Recommended';
  String get workItemsOtherOption => isZh ? '其他…' : 'Other…';
  String get workItemsOtherHint =>
      isZh ? '输入补充说明或自定义答复…' : 'Add details or custom answer…';
  String get workItemsFreeTextHint => isZh ? '输入答复…' : 'Write your answer…';
  String get workItemsNotNow => isZh ? '稍后处理' : 'Not now';
  String get workItemsExpandPrompt =>
      isZh ? '有待你确认的提问 · 展开继续作答' : 'Pending question · Tap to answer';
  String get workItemsBack => isZh ? '上一题' : 'Back';
  String get workItemsSkip => isZh ? '跳过' : 'Skip';
  String get workItemsNext => isZh ? '下一题' : 'Next';
  String get workItemsSendAnswer => isZh ? '提交答复' : 'Send answer';
  String get workItemsCommentHint =>
      isZh ? '发表普通评论（不会关闭当前提问）…' : 'Add a plain comment…';
  String get workItemsCommentHintNoPrompt =>
      isZh ? '发表评论…' : 'Add a comment…';
  String get workItemsSendComment => isZh ? '发送' : 'Send';
  String get workItemsConflictReloaded => isZh
      ? 'Agent 已更新问题，已为你加载最新提问，请重新确认。'
      : 'The agent updated this question. Showing the latest prompt — please review.';
  String get workItemsSnoozed => isZh ? '已延后提醒' : 'Snoozed';
  String get workItemsCloseNote => isZh ? '结项说明' : 'Close note';
  String get workItemsCollapseBannerTooltip => isZh ? '收起提示' : 'Collapse banner';
  String workItemsBannerCount(int n) =>
      isZh ? '$n 项待你确认' : '$n need attention';
  String workItemsQuestionStep(int i, int n) =>
      isZh ? '问题 $i/$n' : 'Question $i/$n';
  String get workItemsPrevItem => isZh ? '上一条' : 'Previous item';
  String get workItemsNextItem => isZh ? '下一条' : 'Next item';
  String get workItemsAttachmentLoadMore => isZh ? '加载更多内容' : 'Load more';
  String get workItemsAttachmentEmpty => isZh ? '附件内容为空' : 'Attachment is empty';
  String get workItemsAttachmentTruncated =>
      isZh ? '内容较长，已截断显示' : 'Content truncated';
  String get workItemsLinkWorker => 'Worker';
  String get workItemsLinkFile => isZh ? '文件' : 'File';
  String get workItemsLinkPr => 'PR';
  String get workItemsLinkUrl => isZh ? '链接' : 'Link';
  String get workItemsLinkAutomation => isZh ? '自动化' : 'Automation';
  String get workItemsUnsupported => isZh
      ? '当前后端暂不支持事项功能'
      : 'Work items are not supported by this backend';
  String get workItemsEventCreated => isZh ? '创建了事项' : 'Created item';
  String get workItemsEventEdited => isZh ? '编辑了事项' : 'Edited item';
  String get workItemsEventStatusChanged => isZh ? '更新了状态' : 'Changed status';
  String get workItemsEventLinked => isZh ? '添加了关联' : 'Added link';
  String get workItemsEventReassigned => isZh ? '变更了负责人' : 'Reassigned';
  String get workItemsEventSnoozed => isZh ? '延后了提醒' : 'Snoozed';
  String get workItemsEventUnsnoozed => isZh ? '恢复了提醒' : 'Unsnoozed';
  String get workItemsEventWaitEnded => isZh ? '等待结束' : 'Wait ended';
  String get workItemsActorOwner => isZh ? '你' : 'You';
  String get workItemsActorSystem => isZh ? '系统' : 'System';
  String get workItemsActorAgent => 'Agent';
  String get workItemsAnsweredLabel => isZh ? '已答复' : 'Answered';
  String get workItemsImageDecodeError =>
      isZh ? '无法预览此图片格式或数据已损坏' : 'Unable to preview image format or data';

  // Wave 2: Activity cards, quick-reply chips & unified Home Needs-you strip
  String activityUpdatesCount(int n) => isZh ? '$n 条更新' : '$n updates';
  String activityMoreItems(int n) => isZh ? '+$n 项' : '+$n more';
  String activityMailCount(int n) => isZh ? '$n 条消息' : '$n messages';
  String get activityOpenConversation => isZh ? '打开会话' : 'Open conversation';
  String get quickReplyAnswerAction => isZh ? '去回复…' : 'Answer…';
  String quickReplySending(String label) =>
      isZh ? '正在发送「$label」…' : 'Sending “$label”…';
  String quickReplySent(String label) =>
      isZh ? '已回复「$label」' : 'Replied “$label”';
  String get quickReplyStaleOpened => isZh
      ? '事项已更新，请查看最新问题'
      : 'Item updated — showing latest prompt';
  String homeNeedsAttentionMore(int n) =>
      isZh ? '展开其余 $n 项 ›' : 'Show $n more ›';
}
