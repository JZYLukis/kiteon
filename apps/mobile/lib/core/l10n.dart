import 'package:flutter/widgets.dart';

/// Bilingual (English + Simplified Chinese) string bundle for Kiteon Mobile.
class KiteonStrings {
  const KiteonStrings(this.isZh);

  final bool isZh;

  factory KiteonStrings.of(Locale locale) => KiteonStrings(locale.languageCode == 'zh');

  String get appTitle => 'Kiteon';
  String get pairHeading => isZh ? '配对并连接电脑端 Daemon' : 'Pair & Connect Host Daemon';
  String get pairSubtitle => isZh
      ? '扫描或粘贴电脑端生成的 kiteon://pair 配对码，全程应用层端到端加密（E2EE），零第三方服务器中转。'
      : 'Scan or paste the kiteon://pair URI from your host daemon. All traffic is end-to-end encrypted with zero telemetry.';
  String get pairUriHint => 'kiteon://pair?v=1&url=ws://...&dpk=...&tok=...';
  String get scanQr => isZh ? '扫码配对' : 'Scan QR Code';
  String get pasteUriLabel => isZh ? '或手动粘贴配对链接' : 'Or paste pairing URI manually';
  String get pairAndConnect => isZh ? '配对并加密连接' : 'Pair & Connect';
  String get tryOfflineDemo => isZh ? '体验离线演示模式' : 'Try Offline Demo';
  String get demoModeBadge => isZh ? '离线演示' : 'Demo';
  String get demoBannerText => isZh
      ? '当前处于本地离线演示模式，所有对话与加密流程均在本机模拟。'
      : 'Running in offline Demo mode. All threads and approvals are simulated locally.';
  String get exitDemo => isZh ? '退出演示' : 'Exit Demo';

  String get qrScanTitle => isZh ? '扫描配对二维码' : 'Scan Pairing QR';
  String get qrScanHint => isZh
      ? '将电脑端终端展示的 Kiteon 配对二维码放入框内'
      : 'Align the Kiteon pairing QR code displayed on your host computer';
  String get qrInvalidUri => isZh
      ? '未识别到有效的 kiteon://pair 配对二维码'
      : 'QR code is not a valid kiteon://pair URI';
  String get qrCameraUnavailable => isZh
      ? '相机不可用或未授权限，可返回粘贴配对链接。'
      : 'Camera unavailable or permission denied. Return to paste the pairing URI instead.';
  String get usePasteInstead => isZh ? '改为粘贴链接' : 'Paste URI Instead';

  String get hostsTitle => isZh ? '切换或管理电脑' : 'Switch or Manage Hosts';
  String get addHost => isZh ? '配对新电脑' : 'Pair New Host';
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
  String get recentTab => isZh ? '近期' : 'Recent';
  String get byWorkspaceTab => isZh ? '按工作区' : 'Workspaces';
  String get activeSection => isZh ? '进行中 / 待审批' : 'Active & Pending';
  String get recentSection => isZh ? '最近会话' : 'Recent Threads';
  String get otherWorkspace => isZh ? '其他工作区' : 'Other Workspace';
  String get searchTasksHint => isZh ? '搜索会话标题或工作区…' : 'Search threads or workspace…';
  String get noMatchingThreads => isZh ? '没有匹配的会话' : 'No matching threads';
  String showMoreTasks(int remaining) => isZh ? '展开其余 $remaining 条' : 'Show $remaining more';

  String get newThread => isZh ? '新建会话' : 'New Thread';
  String get workspacePathLabel => isZh ? '电脑端工作区路径' : 'Host Workspace Path';
  String get workspacePathHint => isZh ? '例如 C:\\Projects\\my-app 或 /workspace' : 'e.g. /workspace/my-app';
  String get create => isZh ? '创建' : 'Create';
  String get cancel => isZh ? '取消' : 'Cancel';
  String get stopTurn => isZh ? '停止' : 'Stop';
  String get send => isZh ? '发送' : 'Send';
  String get promptHint => isZh ? '输入编码指令…' : 'Send a coding prompt…';
  String get selectThreadHint => isZh ? '在左侧选择或新建一条会话' : 'Select or create a thread on the left';
  String get noThreadsYet => isZh ? '还没有会话，点击右下角 + 新建' : 'No threads yet. Tap + to create one.';
  String get thinkingLabel => isZh ? '思考过程' : 'Reasoning';
  String get permissionRequired => isZh ? '需要权限审批' : 'Permission Required';
  String get deny => isZh ? '拒绝' : 'Deny';
  String get allow => isZh ? '允许' : 'Allow';

  String get statusRunning => isZh ? '运行中' : 'Running';
  String get statusWaiting => isZh ? '待审批' : 'Approval';
  String get statusIdle => isZh ? '空闲' : 'Idle';
  String get statusError => isZh ? '出错' : 'Error';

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
  String get removeHostTooltip => isZh ? '移除此主机' : 'Remove host';
  String get hostSwitcherSemantics => isZh ? '切换或管理已配对电脑' : 'Switch or manage paired hosts';
  String get notConnectedError => isZh ? '当前未连接到主机，请先重连。' : 'Not connected to host. Please reconnect.';

  String get copyCode => isZh ? '复制代码' : 'Copy code';
  String get codeCopied => isZh ? '代码已复制' : 'Code copied';
  String linkCopied(String url) => isZh ? '已复制链接：$url' : 'Copied link: $url';
  String get fullDiffTitle => isZh ? '变更对比' : 'File Changes';
  String get openFullDiff => isZh ? '全屏对比' : 'Full Diff';
  String get noFileDiffs => isZh ? '当前会话暂无文件变更' : 'No file diffs in this thread yet';
  String showAllDiffLines(int total) => isZh ? '显示全部 $total 行' : 'Show all $total lines';
  String get copyNewContent => isZh ? '复制修改后内容' : 'Copy updated content';
  String get contentCopied => isZh ? '已复制文件内容' : 'File content copied';

  String get searchInThread => isZh ? '会话内搜索' : 'Search in thread';
  String get searchThreadHint => isZh ? '搜索消息、思考或工具…' : 'Search messages, reasoning, or tools…';
  String get regexToggleTooltip => isZh ? '正则匹配' : 'Regular expression';
  String get unsafeRegexError => isZh ? '正则表达式过于复杂（已拦截潜在回溯）' : 'Regular expression is too complex';
  String get invalidRegexError => isZh ? '正则表达式语法无效' : 'Invalid regular expression';
  String get prevMatch => isZh ? '上一条匹配' : 'Previous match';
  String get nextMatch => isZh ? '下一条匹配' : 'Next match';
  String get jumpToLatest => isZh ? '回到底部' : 'Jump to latest';
  String get switchModeTitle => isZh ? '切换运行模式' : 'Switch Mode';

  String localizeToolStatus(String status) => switch (status) {
        'in_progress' || 'running' => isZh ? '进行中' : 'Running',
        'completed' || 'done' => isZh ? '已完成' : 'Completed',
        'failed' || 'error' => isZh ? '失败' : 'Failed',
        'cancelled' => isZh ? '已取消' : 'Cancelled',
        _ => status,
      };
}
