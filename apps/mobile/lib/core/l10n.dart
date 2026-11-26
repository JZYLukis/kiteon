import 'package:flutter/widgets.dart';

/// Bilingual (English + Simplified Chinese) string bundle for Kiteon Mobile.
class KiteonStrings {
  const KiteonStrings(this.isZh);

  final bool isZh;

  factory KiteonStrings.of(Locale locale) => KiteonStrings(locale.languageCode == 'zh');

  String get appTitle => 'Kiteon';
  String get pairHeading => isZh ? '配对并连接本机 Daemon' : 'Pair & Connect to Host Daemon';
  String get pairSubtitle => isZh
      ? '粘贴电脑端生成的 kiteon://pair 配对链接，全程应用层端到端加密（E2EE）。'
      : 'Paste the kiteon://pair URI printed by your host daemon. All traffic is end-to-end encrypted.';
  String get pairUriHint => 'kiteon://pair?v=1&url=ws://...&dpk=...&tok=...';
  String get pairAndConnect => isZh ? '配对并加密连接' : 'Pair & Connect';
  String get savedHosts => isZh ? '已配对电脑' : 'Paired Hosts';
  String get noSavedHosts => isZh ? '暂无已配对主机' : 'No paired hosts yet';
  String get connect => isZh ? '连接' : 'Connect';
  String get disconnect => isZh ? '断开' : 'Disconnect';
  String get reconnectSync => isZh ? '重连补帧' : 'Reconnect & Sync';
  String get threadsTitle => isZh ? '会话列表' : 'Threads';
  String get newThread => isZh ? '新建会话' : 'New Thread';
  String get workspacePathLabel => isZh ? '电脑端工作区路径' : 'Host Workspace Path';
  String get workspacePathHint => isZh ? '例如 C:\\Projects\\my-app 或 /workspace' : 'e.g. /workspace/my-app';
  String get create => isZh ? '创建' : 'Create';
  String get cancel => isZh ? '取消' : 'Cancel';
  String get stopTurn => isZh ? '停止' : 'Stop';
  String get send => isZh ? '发送' : 'Send';
  String get promptHint => isZh ? '输入编码指令…' : 'Send a coding prompt…';
  String get selectThreadHint => isZh ? '在左侧选择或新建一条会话' : 'Select or create a thread on the left';
  String get noThreadsYet => isZh ? '还没有会话，点击上方 + 新建' : 'No threads yet. Tap + to create one.';
  String get thinkingLabel => isZh ? '思考过程' : 'Reasoning';
  String get permissionRequired => isZh ? '需要权限审批' : 'Permission Required';
  String get deny => isZh ? '拒绝' : 'Deny';
  String get allow => isZh ? '允许' : 'Allow';
  String get e2eeConnected => isZh ? 'E2EE 已连接' : 'E2EE Connected';
  String get connecting => isZh ? '正在加密握手…' : 'Establishing E2EE…';
  String get disconnected => isZh ? '未连接' : 'Disconnected';
  String get backToThreads => isZh ? '返回列表' : 'Threads';
  String get sessionStarted => isZh ? '会话已建立' : 'Session started';
  String get sessionRecovered => isZh ? '会话已恢复' : 'Session recovered';
  String get toolFallback => isZh ? '工具调用' : 'Tool';
  String get unknownError => isZh ? '未知错误' : 'Unknown error';
}
