import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'conversation_pane.dart';
import 'host_switcher_sheet.dart';
import 'qr_scan_page.dart';
import 'status_badge.dart';
import 'task_home_model.dart';

/// Primary Task Home shell supporting `Recent` and `By Workspace` grouping,
/// top-bar Host Switcher, offline reconnect strip, Demo Mode banner, and the
/// `600dp` narrow single-pane / wide dual-pane layout breakpoint.
class TaskHomeShell extends StatefulWidget {
  const TaskHomeShell({
    super.key,
    required this.controller,
    required this.strings,
    required this.onToggleLocale,
    required this.onToggleTheme,
    this.codeHighlightEnabled = true,
    this.autoDrainQueue = true,
    this.onToggleAutoDrain,
    this.onOpenSettings,
    this.onPickImage,
    this.qrScannerSurfaceBuilder,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final VoidCallback onToggleLocale;
  final VoidCallback onToggleTheme;
  final bool codeHighlightEnabled;
  final bool autoDrainQueue;
  final VoidCallback? onToggleAutoDrain;
  final VoidCallback? onOpenSettings;
  final ImagePickerCallback? onPickImage;
  final QrScannerSurfaceBuilder? qrScannerSurfaceBuilder;

  @override
  State<TaskHomeShell> createState() => _TaskHomeShellState();
}

class _TaskHomeShellState extends State<TaskHomeShell> {
  final TextEditingController _promptController = TextEditingController();
  final TextEditingController _searchController = TextEditingController();
  // Shared GlobalKey preserves ConversationPane state (pending attachments,
  // search query, expanded diff/tool states) across the 600dp layout breakpoint.
  final GlobalKey _conversationPaneKey = GlobalKey();

  TaskHomeMode _mode = TaskHomeMode.recent;
  String _query = '';
  final Set<String> _collapsedWorkspaces = {};
  final Set<String> _expandedWorkspaces = {};

  @override
  void dispose() {
    _promptController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _showCreateThreadDialog() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final result = await showDialog<({String cwd, String? engineId, String? modelId})>(
      context: context,
      builder: (_) => _CreateThreadDialog(
        controller: widget.controller,
        strings: widget.strings,
        recentWorkspaces: widget.controller.recentWorkspaces,
      ),
    );
    if (!mounted) return;
    if (result != null && result.cwd.isNotEmpty) {
      await widget.controller.createThread(
        result.cwd,
        engineId: result.engineId,
        modelId: result.modelId,
      );
    }
  }

  void _openHostSwitcher() {
    FocusManager.instance.primaryFocus?.unfocus();
    showHostSwitcherSheet(
      context: context,
      controller: widget.controller,
      strings: widget.strings,
      qrScannerSurfaceBuilder: widget.qrScannerSurfaceBuilder,
    );
  }

  void _showNotice(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _showThreadActionsSheet(
    SessionController ctrl,
    ThreadSummary thread,
    KiteonStrings s,
  ) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
    final displayTitle = threadDisplayTitle(thread, fallback: s.otherWorkspace);
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        return ListenableBuilder(
          listenable: ctrl,
          builder: (listCtx, _) {
            final c = listCtx.colors;
            final liveThread = ctrl.threads.where((t) => t.threadId == thread.threadId).firstOrNull;
            final liveTitle = liveThread != null
                ? threadDisplayTitle(liveThread, fallback: s.otherWorkspace)
                : displayTitle;
            final canModify = ctrl.isConnected && !ctrl.isBusy && liveThread != null;
            return SafeArea(
              top: false,
              child: Column(
                key: const Key('thread_actions_sheet'),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                    child: Text(
                      liveTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w600),
                    ),
                  ),
                  if (!ctrl.isConnected)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Text(
                        s.offlineThreadActionHint,
                        style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                      ),
                    )
                  else if (liveThread == null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Text(
                        s.errThreadNotFound,
                        style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                      ),
                    ),
                  ListTile(
                    key: const Key('thread_action_rename'),
                    dense: true,
                    enabled: canModify,
                    leading: const Icon(Icons.drive_file_rename_outline, size: 19),
                    title: Text(s.renameThreadAction),
                    onTap: canModify ? () => Navigator.of(sheetCtx).pop('rename') : null,
                  ),
                  ListTile(
                    key: const Key('thread_action_delete'),
                    dense: true,
                    enabled: canModify,
                    leading: Icon(Icons.delete_outline, size: 19, color: canModify ? c.destructive : null),
                    title: Text(
                      s.deleteThreadAction,
                      style: TextStyle(color: canModify ? c.destructive : null),
                    ),
                    onTap: canModify ? () => Navigator.of(sheetCtx).pop('delete') : null,
                  ),
                  const SizedBox(height: 6),
                ],
              ),
            );
          },
        );
      },
    );
    if (!mounted || action == null) return;

    if (action == 'rename') {
      final newTitle = await showDialog<String>(
        context: context,
        builder: (_) => _RenameThreadDialog(initialTitle: displayTitle, strings: s),
      );
      if (!mounted || newTitle == null || newTitle.trim().isEmpty) return;
      final ok = await ctrl.renameThread(thread.threadId, newTitle.trim());
      if (ok && mounted) {
        _showNotice(s.threadRenamedNotice);
      }
    } else if (action == 'delete') {
      final isActive = thread.status == 'running' || thread.status == 'waiting_permission';
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dlgCtx) {
          final dc = dlgCtx.colors;
          return AlertDialog(
            title: Text(s.deleteThreadConfirmTitle),
            content: Text(s.deleteThreadConfirmBody(displayTitle, isActive: isActive)),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dlgCtx).pop(false),
                child: Text(s.cancel),
              ),
              FilledButton(
                key: const Key('confirm_delete_thread_btn'),
                style: FilledButton.styleFrom(
                  backgroundColor: dc.destructive,
                  foregroundColor: Theme.of(dlgCtx).brightness == Brightness.dark ? dc.onBrand : Colors.white,
                ),
                onPressed: () => Navigator.of(dlgCtx).pop(true),
                child: Text(s.deleteAction),
              ),
            ],
          );
        },
      );
      if (!mounted || confirmed != true) return;
      final ok = await ctrl.deleteThread(thread.threadId);
      if (ok && mounted) {
        _showNotice(s.threadDeletedNotice);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;

    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.controller,
        widget.controller.draftStore,
        widget.controller.sendQueueStore,
      ]),
      builder: (context, _) {
        final ctrl = widget.controller;
        final width = MediaQuery.sizeOf(context).width;
        final wide = isWideLayout(width);
        final hostLabel = ctrl.isDemoMode
            ? s.demoModeBadge
            : (ctrl.activeHost?.daemonName ??
                (ctrl.savedHosts.isNotEmpty ? ctrl.savedHosts.first.daemonName : s.appTitle));

        return PopScope(
          canPop: wide || ctrl.selectedThreadId == null,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && !wide && ctrl.selectedThreadId != null) {
              ctrl.selectThread(null);
            }
          },
          child: Scaffold(
            appBar: AppBar(
              titleSpacing: 8,
              title: Align(
                alignment: Alignment.centerLeft,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 360),
                  child: _HostSwitcherPill(
                    label: hostLabel,
                    semanticsLabel: s.hostSwitcherSemantics,
                    state: ctrl.connectionState,
                    isDemo: ctrl.isDemoMode,
                    transport: ctrl.activeTransport,
                    hasRelayConfigured: ctrl.activeHost?.relayUrl != null && ctrl.activeHost!.relayUrl!.isNotEmpty,
                    lanLabel: s.transportLan,
                    relayLabel: s.transportRelay,
                    seq: ctrl.activeTimeline?.lastSeq,
                    onTap: _openHostSwitcher,
                  ),
                ),
              ),
              actions: [
                IconButton(
                  key: const Key('theme_toggle_btn'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                  style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                  tooltip: s.toggleTheme,
                  onPressed: widget.onToggleTheme,
                  icon: Icon(
                    Theme.of(context).brightness == Brightness.dark
                        ? Icons.light_mode_outlined
                        : Icons.dark_mode_outlined,
                    size: 19,
                  ),
                ),
                TextButton(
                  key: const Key('locale_toggle_btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    minimumSize: const Size(36, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                  ),
                  onPressed: widget.onToggleLocale,
                  child: Text(s.isZh ? 'EN' : '中文'),
                ),
                if (ctrl.isConnected)
                  IconButton(
                    key: const Key('reconnect_sync_btn'),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                    style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    tooltip: s.reconnectSync,
                    onPressed: ctrl.isBusy ? null : () => ctrl.reconnectAndSync(),
                    icon: const Icon(Icons.sync, size: 19),
                  ),
                if (widget.onOpenSettings != null)
                  IconButton(
                    key: const Key('settings_btn'),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                    style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    tooltip: s.settingsTitle,
                    onPressed: widget.onOpenSettings,
                    icon: const Icon(Icons.settings_outlined, size: 19),
                  ),
                const SizedBox(width: 4),
              ],
              bottom: const PreferredSize(preferredSize: Size.fromHeight(1), child: Divider(height: 1)),
            ),
            body: Column(
              children: [
                if (ctrl.isDemoMode)
                  Container(
                    key: const Key('demo_mode_banner'),
                    width: double.infinity,
                    color: c.brandAccent.withValues(alpha: AppAlpha.faint),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      children: [
                        Icon(Icons.science_outlined, size: 15, color: c.brandAccentBright),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            s.demoBannerText,
                            style: TextStyle(fontSize: AppType.uiXs, color: c.foreground),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        TextButton(
                          key: const Key('exit_demo_btn'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 28),
                          ),
                          onPressed: () => ctrl.exitDemoMode(),
                          child: Text(
                            s.exitDemo,
                            style: TextStyle(fontSize: AppType.uiXs, color: c.brandAccentBright),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (!ctrl.isConnected && !ctrl.isDemoMode && ctrl.savedHosts.isNotEmpty)
                  Container(
                    key: const Key('offline_reconnect_strip'),
                    width: double.infinity,
                    color: c.surface,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      children: [
                        Icon(Icons.cloud_off_outlined, size: 15, color: c.foregroundSubtle),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            ctrl.isBusy
                                ? s.connecting
                                : (ctrl.isAutoReconnecting
                                    ? s.reconnectingAttempt(
                                        ctrl.autoReconnectAttempt,
                                        ctrl.maxAutoReconnectAttempts,
                                      )
                                    : s.offlineStripText),
                            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                          ),
                        ),
                        TextButton(
                          key: const Key('offline_reconnect_btn'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 28),
                          ),
                          onPressed: ctrl.isBusy
                              ? null
                              : () {
                                  if (ctrl.activeHost != null) {
                                    ctrl.reconnectAndSync();
                                  } else if (ctrl.savedHosts.isNotEmpty) {
                                    ctrl.connectSavedHost(ctrl.savedHosts.first);
                                  }
                                },
                          child: Text(
                            s.reconnectNow,
                            style: TextStyle(fontSize: AppType.uiXs, color: c.brandAccentBright),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (ctrl.lastError != null)
                  Container(
                    key: const Key('connected_error_banner'),
                    width: double.infinity,
                    color: c.destructive.withValues(alpha: AppAlpha.faint),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            formatUserFriendlyError(ctrl.lastError!, s),
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: AppType.uiSm, color: c.destructive),
                          ),
                        ),
                        IconButton(
                          key: const Key('dismiss_error_btn'),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                          tooltip: s.close,
                          icon: Icon(Icons.close, size: 16, color: c.destructive),
                          onPressed: ctrl.clearError,
                        ),
                      ],
                    ),
                  ),
                Expanded(
                  child: wide
                      ? Row(
                          key: const Key('wide_dual_pane_shell'),
                          children: [
                            SizedBox(
                              width: 320,
                              child: ColoredBox(
                                color: c.sidebar,
                                child: _buildTaskHomePane(ctrl, s),
                              ),
                            ),
                            const VerticalDivider(width: 1),
                            Expanded(
                              child: ctrl.selectedThreadId == null
                                  ? Center(
                                      child: Text(
                                        s.selectThreadHint,
                                        style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiBase),
                                      ),
                                    )
                                  : ConversationPane(
                                      key: _conversationPaneKey,
                                      controller: ctrl,
                                      promptController: _promptController,
                                      strings: s,
                                      showBackButton: false,
                                      codeHighlightEnabled: widget.codeHighlightEnabled,
                                      autoDrainQueue: widget.autoDrainQueue,
                                      onToggleAutoDrain: widget.onToggleAutoDrain,
                                      onPickImage: widget.onPickImage,
                                    ),
                            ),
                          ],
                        )
                      : ctrl.selectedThreadId == null
                          ? KeyedSubtree(
                              key: const Key('narrow_thread_list'),
                              child: _buildTaskHomePane(ctrl, s),
                            )
                          : KeyedSubtree(
                              key: const Key('narrow_conversation_pane'),
                              child: ConversationPane(
                                key: _conversationPaneKey,
                                controller: ctrl,
                                promptController: _promptController,
                                strings: s,
                                showBackButton: true,
                                codeHighlightEnabled: widget.codeHighlightEnabled,
                                autoDrainQueue: widget.autoDrainQueue,
                                onToggleAutoDrain: widget.onToggleAutoDrain,
                                onPickImage: widget.onPickImage,
                              ),
                            ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildTaskHomePane(SessionController ctrl, KiteonStrings s) {
    final c = context.colors;
    final items = buildTaskHomeItems(
      threads: ctrl.threads,
      mode: _mode,
      activeSectionLabel: s.activeSection,
      recentSectionLabel: s.recentSection,
      otherWorkspaceLabel: s.otherWorkspace,
      collapsedWorkspaces: _collapsedWorkspaces,
      expandedWorkspaces: _expandedWorkspaces,
      query: _query,
    );

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _ModeChip(
                        key: const Key('task_mode_recent'),
                        label: s.recentTab,
                        selected: _mode == TaskHomeMode.recent,
                        onTap: () => setState(() => _mode = TaskHomeMode.recent),
                      ),
                      const SizedBox(width: 6),
                      _ModeChip(
                        key: const Key('task_mode_workspaces'),
                        label: s.byWorkspaceTab,
                        selected: _mode == TaskHomeMode.workspaces,
                        onTap: () => setState(() => _mode = TaskHomeMode.workspaces),
                      ),
                    ],
                  ),
                ),
              ),
              if (ctrl.isConnected) ...[
                const SizedBox(width: 8),
                IconButton.filled(
                  key: const Key('create_thread_btn'),
                  style: IconButton.styleFrom(
                    backgroundColor: c.brandAccent,
                    foregroundColor: c.onBrandAccent,
                    visualDensity: VisualDensity.compact,
                    minimumSize: const Size(34, 32),
                    padding: EdgeInsets.zero,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadius.sm)),
                  ),
                  tooltip: s.newThread,
                  onPressed: ctrl.isBusy ? null : _showCreateThreadDialog,
                  icon: const Icon(Icons.add, size: 18),
                ),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
          child: TextField(
            key: const Key('task_search_field'),
            controller: _searchController,
            onChanged: (v) => setState(() => _query = v),
            style: const TextStyle(fontSize: AppType.uiCaption),
            decoration: InputDecoration(
              hintText: s.searchTasksHint,
              prefixIcon: Icon(Icons.search, size: 17, color: c.foregroundSubtlest),
              prefixIconConstraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              suffixIcon: _query.isNotEmpty
                  ? IconButton(
                      tooltip: s.close,
                      icon: Icon(Icons.close, size: 16, color: c.foregroundSubtlest),
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _query = '');
                      },
                    )
                  : null,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            ),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: RefreshIndicator.adaptive(
            key: const Key('thread_list_refresh'),
            onRefresh: ctrl.refreshThreads,
            child: ctrl.threads.isEmpty
                ? ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.all(24),
                    children: [
                      const SizedBox(height: 64),
                      Text(
                        s.noThreadsYet,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiCaption),
                      ),
                    ],
                  )
                : items.isEmpty
                    ? ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.all(24),
                        children: [
                          const SizedBox(height: 64),
                          Text(
                            s.noMatchingThreads,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiCaption),
                          ),
                        ],
                      )
                    : ListView.builder(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(10, 8, 10, 24),
                        itemCount: items.length,
                      itemBuilder: (context, idx) {
                        final item = items[idx];
                        return switch (item.kind) {
                          TaskHomeItemKind.section => Padding(
                              padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
                              child: Row(
                                children: [
                                  Text(
                                    item.title,
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontWeight: FontWeight.w600,
                                      color: c.foregroundSubtlest,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    '${item.count}',
                                    style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                                  ),
                                ],
                              ),
                            ),
                          TaskHomeItemKind.workspaceGroup => _WorkspaceGroupHeader(
                              item: item,
                              onToggle: () {
                                final key = item.workspaceKey;
                                if (key == null) return;
                                setState(() {
                                  if (_collapsedWorkspaces.contains(key)) {
                                    _collapsedWorkspaces.remove(key);
                                  } else {
                                    _collapsedWorkspaces.add(key);
                                  }
                                });
                              },
                            ),
                          TaskHomeItemKind.thread => _ThreadRowCard(
                              thread: item.thread!,
                              selected: item.thread!.threadId == ctrl.selectedThreadId,
                              strings: s,
                              showWorkspaceTag: _mode == TaskHomeMode.recent,
                              hasDraft: ctrl.activeHostKey != null &&
                                  (ctrl.draftStore?.hasDraft(ctrl.activeHostKey!, item.thread!.threadId) ?? false),
                              queuedCount: ctrl.activeHostKey != null
                                  ? (ctrl.sendQueueStore?.itemsFor(ctrl.activeHostKey!, item.thread!.threadId).length ??
                                      0)
                                  : 0,
                              onTap: () => ctrl.selectThread(item.thread!.threadId),
                              onLongPress: () => unawaited(_showThreadActionsSheet(ctrl, item.thread!, s)),
                            ),
                          TaskHomeItemKind.more => Align(
                              alignment: Alignment.centerLeft,
                              child: TextButton.icon(
                                key: Key('ws_more_${item.workspaceKey}'),
                                onPressed: () {
                                  final key = item.workspaceKey;
                                  if (key != null) {
                                    setState(() => _expandedWorkspaces.add(key));
                                  }
                                },
                                icon: const Icon(Icons.unfold_more, size: 15),
                                label: Text(
                                  s.showMoreTasks(item.count),
                                  style: const TextStyle(fontSize: AppType.uiSm),
                                ),
                              ),
                            ),
                        };
                      },
                    ),
          ),
        ),
      ],
    );
  }
}

class _HostSwitcherPill extends StatelessWidget {
  const _HostSwitcherPill({
    required this.label,
    required this.semanticsLabel,
    required this.state,
    required this.isDemo,
    required this.transport,
    required this.hasRelayConfigured,
    required this.lanLabel,
    required this.relayLabel,
    required this.seq,
    required this.onTap,
  });

  final String label;
  final String semanticsLabel;
  final KiteonConnectionState state;
  final bool isDemo;
  final ActiveTransportKind transport;
  final bool hasRelayConfigured;
  final String lanLabel;
  final String relayLabel;
  final int? seq;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final dot = connectionDotColor(c, state, isDemo: isDemo);
    final showRelayBadge = !isDemo && state == KiteonConnectionState.connected && transport == ActiveTransportKind.relay;
    final showLanBadge =
        !isDemo && state == KiteonConnectionState.connected && transport == ActiveTransportKind.lan && hasRelayConfigured;
    return Semantics(
      button: true,
      label: '$semanticsLabel: $label',
      child: InkWell(
        key: const Key('host_switcher_btn'),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 36),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(AppRadius.pill),
            border: Border.all(color: c.border),
          ),
          child: Center(
            widthFactor: 1.0,
            heightFactor: 1.0,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(width: 7, height: 7, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    seq != null ? '$label · #$seq' : label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiCaption,
                      fontWeight: FontWeight.w600,
                      color: c.foreground,
                    ),
                  ),
                ),
                if (showRelayBadge || showLanBadge) ...[
                  const SizedBox(width: 5),
                  Container(
                    key: Key(showRelayBadge ? 'transport_badge_relay' : 'transport_badge_lan'),
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: showRelayBadge ? c.brandAccent.withValues(alpha: AppAlpha.light) : c.accent,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                    ),
                    child: Text(
                      showRelayBadge ? relayLabel : lanLabel,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: showRelayBadge ? c.brandAccentBright : c.foregroundSubtle,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 2),
                Icon(Icons.expand_more, size: 16, color: c.foregroundSubtle),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ModeChip extends StatelessWidget {
  const _ModeChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.pill),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 36),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: selected ? c.brand : c.surface,
            borderRadius: BorderRadius.circular(AppRadius.pill),
            border: Border.all(color: selected ? c.brand : c.border),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: AppType.uiSm,
              fontWeight: FontWeight.w600,
              color: selected ? c.onBrand : c.foregroundSubtle,
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkspaceGroupHeader extends StatelessWidget {
  const _WorkspaceGroupHeader({required this.item, required this.onToggle});

  final TaskHomeItem item;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: true,
      expanded: !item.collapsed,
      label: '${item.title} (${item.count})',
      child: InkWell(
        key: Key('ws_group_${item.workspaceKey}'),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: onToggle,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
          child: Row(
            children: [
              Icon(
                item.collapsed ? Icons.chevron_right : Icons.expand_more,
                size: 16,
                color: c.foregroundSubtle,
              ),
              const SizedBox(width: 4),
              Icon(Icons.folder_outlined, size: 15, color: c.foregroundSubtle),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: AppType.uiCaption, fontWeight: FontWeight.w600),
                ),
              ),
              if (item.waiting > 0)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Text(
                    '${item.waiting}',
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w700,
                      color: c.interactionAskForeground,
                    ),
                  ),
                ),
              if (item.running > 0)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Text(
                    '${item.running}',
                    style: TextStyle(fontSize: AppType.uiXs, fontWeight: FontWeight.w700, color: c.running),
                  ),
                ),
              Text(
                '${item.count}',
                style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ThreadRowCard extends StatelessWidget {
  const _ThreadRowCard({
    required this.thread,
    required this.selected,
    required this.strings,
    required this.showWorkspaceTag,
    required this.onTap,
    this.hasDraft = false,
    this.queuedCount = 0,
    this.onLongPress,
  });

  final ThreadSummary thread;
  final bool selected;
  final KiteonStrings strings;
  final bool showWorkspaceTag;
  final bool hasDraft;
  final int queuedCount;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final wsLabel = workspaceLabelForCwd(thread.cwd, fallback: strings.otherWorkspace);
    final title = threadDisplayTitle(thread, fallback: strings.otherWorkspace);
    final relTime = formatRelativeTime(thread.updatedAt, strings);

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected ? c.selected : c.card,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          side: BorderSide(color: selected ? c.brandAccent : c.borderFaint),
        ),
        child: InkWell(
          key: Key('thread_row_${thread.threadId}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w600),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ThreadStatusPill(status: thread.status, strings: strings),
                  ],
                ),
                const SizedBox(height: 5),
                Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          if (showWorkspaceTag) ...[
                            Icon(Icons.folder_outlined, size: 12, color: c.foregroundSubtlest),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                wsLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                              ),
                            ),
                            Text(' · ', style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest)),
                          ],
                          Flexible(
                            child: Text(
                              '${thread.activeEngineId} · #${thread.latestSeq}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest,
                                fontFamily: 'monospace',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (relTime.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Text(
                        relTime,
                        key: Key('thread_time_${thread.threadId}'),
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                      ),
                    ],
                  ],
                ),
                if (hasDraft || queuedCount > 0) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (hasDraft)
                        Container(
                          key: Key('thread_draft_badge_${thread.threadId}'),
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: c.warning.withValues(alpha: AppAlpha.faint),
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(color: c.warning.withValues(alpha: AppAlpha.mid)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.edit_note_outlined, size: 12, color: c.warning),
                              const SizedBox(width: 3),
                              Text(
                                strings.draftBadge,
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  fontWeight: FontWeight.w600,
                                  color: c.warning,
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (queuedCount > 0)
                        Container(
                          key: Key('thread_queue_badge_${thread.threadId}'),
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: c.brandAccent.withValues(alpha: AppAlpha.faint),
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(color: c.brandAccent.withValues(alpha: AppAlpha.mid)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.schedule_send_outlined, size: 11, color: c.brandAccentBright),
                              const SizedBox(width: 3),
                              Text(
                                strings.queuedBadge(queuedCount),
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  fontWeight: FontWeight.w600,
                                  color: c.brandAccentBright,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RenameThreadDialog extends StatefulWidget {
  const _RenameThreadDialog({required this.initialTitle, required this.strings});

  final String initialTitle;
  final KiteonStrings strings;

  @override
  State<_RenameThreadDialog> createState() => _RenameThreadDialogState();
}

class _RenameThreadDialogState extends State<_RenameThreadDialog> {
  late final TextEditingController _ctrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialTitle);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (text.isEmpty || text.length > 160 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(text)) {
      setState(() => _error = widget.strings.errInvalidThreadTitle);
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return AlertDialog(
      title: Text(s.renameThreadTitle),
      content: TextField(
        key: const Key('rename_thread_field'),
        controller: _ctrl,
        autofocus: true,
        maxLength: 160,
        decoration: InputDecoration(
          labelText: s.threadTitleLabel,
          errorText: _error,
          counterText: '',
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(s.cancel)),
        FilledButton(
          key: const Key('confirm_rename_thread_btn'),
          onPressed: _submit,
          child: Text(s.saveAction),
        ),
      ],
    );
  }
}

class _CreateThreadDialog extends StatefulWidget {
  const _CreateThreadDialog({
    required this.controller,
    required this.strings,
    this.recentWorkspaces = const [],
  });

  final SessionController controller;
  final KiteonStrings strings;
  final List<String> recentWorkspaces;

  @override
  State<_CreateThreadDialog> createState() => _CreateThreadDialogState();
}

class _CreateThreadDialogState extends State<_CreateThreadDialog> {
  final TextEditingController _cwdController = TextEditingController();
  final TextEditingController _modelFilterController = TextEditingController();
  String _modelFilter = '';
  String? _selectedEngineId;
  final Map<String, String?> _selectedModelByEngine = {};
  bool _refreshingModels = false;

  @override
  void initState() {
    super.initState();
    final engines = widget.controller.availableEngines;
    if (engines.isNotEmpty) {
      _selectedEngineId = widget.controller.defaultEngineId ??
          engines.where((e) => e.isDefault).firstOrNull?.id ??
          engines.first.id;
      for (final eng in engines) {
        _selectedModelByEngine[eng.id] = eng.preferredModelId;
      }
    }
  }

  @override
  void dispose() {
    _cwdController.dispose();
    _modelFilterController.dispose();
    super.dispose();
  }

  EngineDescriptor? _resolveActiveEngine(List<EngineDescriptor> engines) {
    if (engines.isEmpty) return null;
    if (_selectedEngineId != null) {
      final exact = engines.where((e) => e.id == _selectedEngineId).firstOrNull;
      if (exact != null) return exact;
    }
    final defaultId = widget.controller.defaultEngineId;
    if (defaultId != null) {
      final byDefault = engines.where((e) => e.id == defaultId).firstOrNull;
      if (byDefault != null) return byDefault;
    }
    return engines.where((e) => e.isDefault).firstOrNull ?? engines.first;
  }

  String? _effectiveModelFor(EngineDescriptor? eng) {
    if (eng == null) return null;
    final chosen = _selectedModelByEngine[eng.id];
    if (chosen != null && (eng.models.isEmpty || eng.models.any((m) => m.value == chosen))) {
      return chosen;
    }
    return eng.preferredModelId;
  }

  Future<void> _refreshModelsFor(String engineId) async {
    if (_refreshingModels) return;
    setState(() => _refreshingModels = true);
    try {
      await widget.controller.probeEngineModels(engineId: engineId, force: true);
      if (!mounted) return;
      final refreshed = widget.controller.availableEngines.where((e) => e.id == engineId).firstOrNull;
      if (refreshed != null) {
        final cur = _selectedModelByEngine[engineId];
        if (cur == null || (refreshed.models.isNotEmpty && !refreshed.models.any((m) => m.value == cur))) {
          _selectedModelByEngine[engineId] = refreshed.preferredModelId;
        }
      }
    } finally {
      if (mounted) setState(() => _refreshingModels = false);
    }
  }

  void _submit() {
    final activeEng = _resolveActiveEngine(widget.controller.availableEngines);
    Navigator.pop<({String cwd, String? engineId, String? modelId})>(
      context,
      (
        cwd: _cwdController.text.trim(),
        engineId: activeEng?.id ?? _selectedEngineId,
        modelId: _effectiveModelFor(activeEng),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final engines = widget.controller.availableEngines;
        final activeEng = _resolveActiveEngine(engines);
        final effectiveModelId = _effectiveModelFor(activeEng);
        final dialogWidth = math.min(480.0, math.max(240.0, MediaQuery.sizeOf(context).width - 80.0));
        final activeModels = activeEng?.models ?? const <ConfigOptionValue>[];
        final showModelFilter = activeModels.length > 8;
        final filterNeedle = showModelFilter ? _modelFilter.trim().toLowerCase() : '';
        final filteredModels = filterNeedle.isEmpty
            ? activeModels
            : activeModels
                .where(
                  (m) =>
                      m.name.toLowerCase().contains(filterNeedle) ||
                      m.value.toLowerCase().contains(filterNeedle),
                )
                .toList(growable: false);

        return AlertDialog(
          title: Text(s.newThread),
          content: SizedBox(
            width: dialogWidth,
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    key: const Key('new_thread_cwd_field'),
                    controller: _cwdController,
                    decoration: InputDecoration(
                      labelText: s.workspacePathLabel,
                      hintText: s.workspacePathHint,
                    ),
                    autofocus: false,
                    onSubmitted: (_) => _submit(),
                  ),
                if (widget.recentWorkspaces.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    s.recentWorkspacesLabel,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w600,
                      color: c.foregroundSubtle,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (var i = 0; i < widget.recentWorkspaces.length; i++)
                        Tooltip(
                          message: widget.recentWorkspaces[i],
                          child: ActionChip(
                            key: Key('recent_ws_chip_$i'),
                            visualDensity: VisualDensity.compact,
                            avatar: Icon(Icons.folder_outlined, size: 14, color: c.foregroundSubtle),
                            label: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 160),
                              child: Text(
                                workspaceLabelForCwd(
                                  widget.recentWorkspaces[i],
                                  fallback: widget.recentWorkspaces[i],
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: AppType.uiXs),
                              ),
                            ),
                            onPressed: () {
                              final ws = widget.recentWorkspaces[i];
                              _cwdController.value = TextEditingValue(
                                text: ws,
                                selection: TextSelection.collapsed(offset: ws.length),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ],
                if (engines.length >= 2) ...[
                  const SizedBox(height: 14),
                  Text(
                    s.engineLabel,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w600,
                      color: c.foregroundSubtle,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: engines.map((eng) {
                      final selected = activeEng?.id == eng.id;
                      return ChoiceChip(
                        key: Key('new_thread_engine_${eng.id}'),
                        label: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 210),
                          child: Text(
                            eng.isDefault ? '${eng.id} (${s.defaultEngineTag})' : eng.id,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              fontFamily: 'monospace',
                              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                            ),
                          ),
                        ),
                        selected: selected,
                        onSelected: (_) {
                          _modelFilterController.clear();
                          setState(() {
                            _selectedEngineId = eng.id;
                            _modelFilter = '';
                            _selectedModelByEngine.putIfAbsent(eng.id, () => eng.preferredModelId);
                          });
                        },
                      );
                    }).toList(growable: false),
                  ),
                ],
                if (activeEng != null && (activeModels.isNotEmpty || engines.length >= 2)) ...[
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          s.modelLabel,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            fontWeight: FontWeight.w600,
                            color: c.foregroundSubtle,
                          ),
                        ),
                      ),
                      if (widget.controller.isConnected)
                        SizedBox(
                          width: 28,
                          height: 28,
                          child: _refreshingModels
                              ? Padding(
                                  padding: const EdgeInsets.all(6),
                                  child: CircularProgressIndicator(strokeWidth: 1.5, color: c.brandAccentBright),
                                )
                              : IconButton(
                                  key: const Key('new_thread_refresh_models_btn'),
                                  padding: EdgeInsets.zero,
                                  visualDensity: VisualDensity.compact,
                                  tooltip: s.refreshModelsTooltip,
                                  icon: Icon(Icons.refresh, size: 15, color: c.foregroundSubtle),
                                  onPressed: () => unawaited(_refreshModelsFor(activeEng.id)),
                                ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (showModelFilter) ...[
                    TextField(
                      key: const Key('new_thread_model_filter_field'),
                      controller: _modelFilterController,
                      onChanged: (v) => setState(() => _modelFilter = v),
                      style: const TextStyle(fontSize: AppType.uiCaption),
                      decoration: InputDecoration(
                        hintText: s.filterModelsHint,
                        isDense: true,
                        prefixIcon: Icon(Icons.search, size: 16, color: c.foregroundSubtlest),
                        prefixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                        suffixIcon: _modelFilter.isNotEmpty
                            ? IconButton(
                                padding: EdgeInsets.zero,
                                visualDensity: VisualDensity.compact,
                                tooltip: s.close,
                                icon: Icon(Icons.close, size: 15, color: c.foregroundSubtlest),
                                onPressed: () {
                                  _modelFilterController.clear();
                                  setState(() => _modelFilter = '');
                                },
                              )
                            : null,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  if (activeModels.isNotEmpty)
                    filteredModels.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            child: Text(
                              s.noMatchingModels,
                              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                            ),
                          )
                        : ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 180),
                            child: SingleChildScrollView(
                              child: Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: filteredModels.map((m) {
                                  final selected = effectiveModelId == m.value;
                                  final isLast = activeEng.lastModelId == m.value;
                                  return ChoiceChip(
                                    key: Key('new_thread_model_${m.value}'),
                                    visualDensity: VisualDensity.compact,
                                    label: ConstrainedBox(
                                      constraints: const BoxConstraints(maxWidth: 220),
                                      child: Text(
                                        isLast ? '${m.name} · ${s.lastUsedModelTag}' : m.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: AppType.uiXs,
                                          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                    selected: selected,
                                    onSelected: (_) {
                                      setState(() => _selectedModelByEngine[activeEng.id] = m.value);
                                    },
                                  );
                                }).toList(growable: false),
                              ),
                            ),
                          )
                  else
                    Text(
                      s.engineDefaultModelFallback,
                      style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                    ),
                ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: Text(s.cancel)),
            FilledButton(
              key: const Key('confirm_create_thread_btn'),
              onPressed: _submit,
              child: Text(s.create),
            ),
          ],
        );
      },
    );
  }
}
