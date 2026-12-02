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
import '../state/ui_prefs.dart';
import 'backend_capability_card.dart';
import 'conversation_pane.dart';
import 'host_switcher_sheet.dart';
import 'qr_scan_page.dart';
import 'status_badge.dart';
import 'task_home_model.dart';
import 'usage_quick_sheet.dart';
import 'workspace_dialogs.dart';

/// Primary Task Home shell supporting collapsible time-bucket grouping
/// (`Today` / `Yesterday` / `This Week` / `Earlier`) and `Workspaces` grouping,
/// clean top-bar Host Switcher with 3 high-frequency actions (`Search`,
/// `Settings`, `Usage`), collapsible dual-pane desktop-style sidebar at
/// `>= 600dp`, and narrow portrait cards + extended FAB at `< 600dp`.
class TaskHomeShell extends StatefulWidget {
  const TaskHomeShell({
    super.key,
    required this.controller,
    required this.strings,
    this.uiPrefs,
    this.codeHighlightEnabled = true,
    this.followStreamingOutput = true,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.groupConsecutiveTools = true,
    this.groupFailedTools = true,
    this.autoDrainQueue = true,
    this.onToggleAutoDrain,
    this.onOpenSettings,
    this.onOpenUsage,
    this.onPickImage,
    this.qrScannerSurfaceBuilder,
    this.homeNow,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final UiPrefsController? uiPrefs;
  final bool codeHighlightEnabled;
  final bool followStreamingOutput;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final bool groupConsecutiveTools;
  final bool groupFailedTools;
  final bool autoDrainQueue;
  final VoidCallback? onToggleAutoDrain;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenUsage;
  final ImagePickerCallback? onPickImage;
  final QrScannerSurfaceBuilder? qrScannerSurfaceBuilder;
  final DateTime? homeNow;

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
  bool _searchOpen = false;
  bool _tabDropdownOpen = false;
  String _query = '';
  bool _paneCollapsed = false;
  final Set<String> _collapsedGroups = {};
  final Map<String, int> _groupVisibleCounts = {};
  final Set<String> _fullyExpandedGroups = {};
  final Map<String, String> _sessionDismissedCapSigs = {};
  Set<String> _knownSavedHostPubs = {};
  String? _lastHostKey;
  String? _lastThreadId;
  String? _lastWorkspaceId;
  StreamSubscription<ThreadCompletionAlert>? _completionSub;
  ThreadCompletionAlert? _activeCompletionAlert;
  Timer? _completionAlertTimer;

  @override
  void initState() {
    super.initState();
    _seedPrefs();
    _lastHostKey = widget.controller.activeHostKey;
    _knownSavedHostPubs = {
      for (final h in widget.controller.savedHosts) h.daemonIdentityPub,
    };
    _lastThreadId = widget.controller.selectedThreadId;
    _lastWorkspaceId = widget.controller.selectedWorkspaceId;
    widget.controller.addListener(_onControllerHostChanged);
    widget.uiPrefs?.addListener(_onUiPrefsChanged);
    _subscribeCompletionAlerts(widget.controller);
  }

  @override
  void didUpdateWidget(covariant TaskHomeShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerHostChanged);
      widget.controller.addListener(_onControllerHostChanged);
      _subscribeCompletionAlerts(widget.controller);
      _dismissCompletionAlert(notify: false);
      _lastHostKey = widget.controller.activeHostKey;
      _knownSavedHostPubs = {
        for (final h in widget.controller.savedHosts) h.daemonIdentityPub,
      };
      _lastThreadId = widget.controller.selectedThreadId;
      _lastWorkspaceId = widget.controller.selectedWorkspaceId;
      _tabDropdownOpen = false;
    }
    if (oldWidget.uiPrefs != widget.uiPrefs) {
      oldWidget.uiPrefs?.removeListener(_onUiPrefsChanged);
      widget.uiPrefs?.addListener(_onUiPrefsChanged);
      _seedPrefs();
    }
  }

  void _subscribeCompletionAlerts(SessionController controller) {
    unawaited(_completionSub?.cancel());
    _completionSub = controller.completionAlerts.listen(_onCompletionAlert);
  }

  void _onCompletionAlert(ThreadCompletionAlert alert) {
    if (!mounted) return;
    unawaited(HapticFeedback.lightImpact().catchError((Object _) {}));
    _completionAlertTimer?.cancel();
    setState(() => _activeCompletionAlert = alert);
    final duration = Duration(milliseconds: alert.isActiveThread ? 2600 : 4500);
    _completionAlertTimer = Timer(duration, () {
      if (!mounted) return;
      if (_activeCompletionAlert == alert) {
        setState(() => _activeCompletionAlert = null);
      }
    });
  }

  void _dismissCompletionAlert({bool notify = true}) {
    _completionAlertTimer?.cancel();
    _completionAlertTimer = null;
    if (_activeCompletionAlert == null) return;
    if (notify && mounted) {
      setState(() => _activeCompletionAlert = null);
    } else {
      _activeCompletionAlert = null;
    }
  }

  void _seedPrefs() {
    final prefs = widget.uiPrefs;
    if (prefs == null) return;
    _paneCollapsed = prefs.dualPaneCollapsed;
    _collapsedGroups
      ..clear()
      ..addAll(prefs.homeCollapsedGroups);
  }

  void _onUiPrefsChanged() {
    if (!mounted) return;
    final prefs = widget.uiPrefs;
    if (prefs == null) return;
    final nextCollapsed = prefs.dualPaneCollapsed;
    final nextGroups = prefs.homeCollapsedGroups;
    final groupsEqual = nextGroups.length == _collapsedGroups.length &&
        nextGroups.every(_collapsedGroups.contains);
    if (nextCollapsed == _paneCollapsed && groupsEqual) return;
    setState(() {
      _paneCollapsed = nextCollapsed;
      _collapsedGroups
        ..clear()
        ..addAll(nextGroups);
    });
  }

  void _onControllerHostChanged() {
    if (!mounted) return;
    final currentSavedPubs = {
      for (final h in widget.controller.savedHosts) h.daemonIdentityPub,
    };
    for (final removedPub in _knownSavedHostPubs.difference(currentSavedPubs)) {
      _sessionDismissedCapSigs.remove(removedPub);
      unawaited(
          widget.uiPrefs?.removeAcknowledgedBackendCapabilities(removedPub));
    }
    _knownSavedHostPubs = currentSavedPubs;
    final nextHost = widget.controller.activeHostKey;
    final nextThread = widget.controller.selectedThreadId;
    final nextWs = widget.controller.selectedWorkspaceId;
    var needsRebuild = false;
    if (nextThread != _lastThreadId || nextWs != _lastWorkspaceId) {
      _lastThreadId = nextThread;
      _lastWorkspaceId = nextWs;
      if (_tabDropdownOpen) {
        _tabDropdownOpen = false;
        needsRebuild = true;
      }
      if (_activeCompletionAlert != null) {
        final dismissBgReached = !_activeCompletionAlert!.isActiveThread &&
            nextThread == _activeCompletionAlert!.threadId;
        final dismissLeftActive = _activeCompletionAlert!.isActiveThread &&
            nextThread != _activeCompletionAlert!.threadId;
        if (dismissBgReached || dismissLeftActive) {
          _dismissCompletionAlert(notify: false);
          needsRebuild = true;
        }
      }
    }
    if (nextHost != _lastHostKey) {
      _lastHostKey = nextHost;
      if (_activeCompletionAlert != null) {
        _dismissCompletionAlert(notify: false);
        needsRebuild = true;
      }
      if (_tabDropdownOpen) {
        _tabDropdownOpen = false;
        needsRebuild = true;
      }
      final hadExpansion =
          _groupVisibleCounts.isNotEmpty || _fullyExpandedGroups.isNotEmpty;
      if (hadExpansion) {
        _groupVisibleCounts.clear();
        _fullyExpandedGroups.clear();
        needsRebuild = true;
      }
      if (_searchOpen || _query.isNotEmpty) {
        _closeSearch();
        return;
      }
    }
    if (needsRebuild) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _completionAlertTimer?.cancel();
    _completionAlertTimer = null;
    unawaited(_completionSub?.cancel());
    _completionSub = null;
    widget.controller.removeListener(_onControllerHostChanged);
    widget.uiPrefs?.removeListener(_onUiPrefsChanged);
    _promptController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _toggleSearch() {
    if (_searchOpen) {
      _closeSearch();
    } else {
      setState(() => _searchOpen = true);
    }
  }

  void _closeSearch() {
    if (!_searchOpen && _query.isEmpty) return;
    _searchController.clear();
    setState(() {
      _searchOpen = false;
      _query = '';
    });
  }

  void _togglePaneCollapsed() {
    if (!_paneCollapsed && _searchOpen) {
      _closeSearch();
    }
    setState(() => _paneCollapsed = !_paneCollapsed);
    unawaited(widget.uiPrefs?.setDualPaneCollapsed(_paneCollapsed));
  }

  void _toggleGroupCollapsed(String groupKey) {
    final nextCollapsed = !_collapsedGroups.contains(groupKey);
    setState(() {
      if (nextCollapsed) {
        _collapsedGroups.add(groupKey);
      } else {
        _collapsedGroups.remove(groupKey);
      }
    });
    unawaited(widget.uiPrefs?.setHomeGroupCollapsed(groupKey, nextCollapsed));
  }

  Future<void> _showCreateThreadDialog(
      {WorkspaceDescriptor? lockedWorkspace}) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final result = await showDialog<
        ({String cwd, String? engineId, String? modelId, String? workspaceId})>(
      context: context,
      builder: (_) => _CreateThreadDialog(
        controller: widget.controller,
        strings: widget.strings,
        recentWorkspaces: widget.controller.recentWorkspaces,
        lockedWorkspace: lockedWorkspace,
      ),
    );
    if (!mounted) return;
    if (result != null && result.cwd.isNotEmpty) {
      await widget.controller.createThread(
        result.cwd,
        engineId: result.engineId,
        modelId: result.modelId,
        workspaceId: result.workspaceId,
      );
    }
  }

  Future<void> _showCreateWorkspaceDialog(
      {String? preselectedProjectId}) async {
    final ctrl = widget.controller;
    final s = widget.strings;
    if (!ctrl.isConnected || ctrl.isBusy) return;
    final res = await showCreateWorkspaceDialog(
      context,
      projects: ctrl.projects,
      recentPaths: ctrl.recentWorkspaces,
      strings: s,
      preselectedProjectId: preselectedProjectId,
    );
    if (!mounted || res == null) return;
    final created = await ctrl.createWorkspace(
      kind: res.kind,
      path: res.path,
      projectId: res.projectId,
      title: res.title,
      mode: res.mode,
      branchName: res.branchName,
      baseBranch: res.baseBranch,
    );
    if (created != null && mounted) {
      _showNotice(s.workspaceCreatedNotice);
    }
  }

  Future<void> _renameWorkspace(
    SessionController ctrl,
    WorkspaceDescriptor workspace,
    KiteonStrings s,
  ) async {
    final newTitle = await showRenameWorkspaceDialog(
      context,
      initialTitle: workspace.title,
      strings: s,
    );
    if (!mounted || newTitle == null || newTitle.trim().isEmpty) return;
    final ok =
        await ctrl.renameWorkspace(workspace.workspaceId, newTitle.trim());
    if (ok && mounted) {
      _showNotice(s.workspaceRenamedNotice);
    }
  }

  Future<void> _archiveWorkspace(
    SessionController ctrl,
    WorkspaceDescriptor workspace,
    KiteonStrings s,
  ) async {
    final tabCount = ctrl.threadsForWorkspace(workspace.workspaceId).length;
    final confirmed = await showArchiveWorkspaceConfirmDialog(
      context,
      workspace: workspace,
      tabCount: tabCount,
      strings: s,
    );
    if (!mounted || confirmed != true) return;
    final ok = await ctrl.archiveWorkspace(workspace.workspaceId);
    if (ok && mounted) {
      _showNotice(s.workspaceArchivedNotice);
    }
  }

  Future<void> _showWorkspaceActionsSheet(
    SessionController ctrl,
    WorkspaceDescriptor workspace,
    KiteonStrings s,
  ) async {
    final action = await showWorkspaceActionsSheet(
      context,
      controller: ctrl,
      workspace: workspace,
      strings: s,
    );
    if (!mounted || action == null) return;
    final liveWorkspace = ctrl.workspaces
            .where((w) => w.workspaceId == workspace.workspaceId)
            .firstOrNull ??
        workspace;
    if (action == 'copy_path') {
      unawaited(
        Clipboard.setData(ClipboardData(text: liveWorkspace.cwd))
            .catchError((Object _) {}),
      );
      _showNotice(s.workspacePathCopied);
      return;
    }
    if (action == 'new_tab') {
      await _showCreateThreadDialog(lockedWorkspace: liveWorkspace);
    } else if (action == 'rename') {
      await _renameWorkspace(ctrl, liveWorkspace, s);
    } else if (action == 'archive') {
      await _archiveWorkspace(ctrl, liveWorkspace, s);
    }
  }

  void _acknowledgeCapabilityBanner(
      String hostKey, BackendCapabilitiesSnapshot snapshot) {
    final sig = capabilityBannerSignature(snapshot);
    setState(() {
      _sessionDismissedCapSigs[hostKey] = sig;
    });
    unawaited(widget.uiPrefs?.acknowledgeBackendCapabilities(hostKey, sig));
  }

  void _openBackendCapabilities(
      String hostKey, BackendCapabilitiesSnapshot snapshot) {
    _acknowledgeCapabilityBanner(hostKey, snapshot);
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(
      showBackendCapabilitiesSheet(
        context: context,
        controller: widget.controller,
        strings: widget.strings,
      ),
    );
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

  void _openUsageQuickView() {
    FocusManager.instance.primaryFocus?.unfocus();
    if (widget.onOpenUsage != null) {
      widget.onOpenUsage!();
      return;
    }
    unawaited(
      showUsageQuickSheet(
        context: context,
        controller: widget.controller,
        strings: widget.strings,
      ),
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
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        return ListenableBuilder(
          listenable: ctrl,
          builder: (listCtx, _) {
            final c = listCtx.colors;
            final maxSheetHeight = MediaQuery.sizeOf(listCtx).height * 0.85;
            final liveThread = ctrl.threads
                .where((t) => t.threadId == thread.threadId)
                .firstOrNull;
            final liveTitle = liveThread != null
                ? threadDisplayTitle(liveThread, fallback: s.otherWorkspace)
                : displayTitle;
            final canModify =
                ctrl.isConnected && !ctrl.isBusy && liveThread != null;
            final effectiveStatus = liveThread?.status ?? thread.status;
            final isUnread = effectiveStatus == 'idle' &&
                ctrl.isThreadUnread(thread.threadId);
            return SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxSheetHeight),
                child: SingleChildScrollView(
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
                          style: const TextStyle(
                              fontSize: AppType.uiBase,
                              fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (!ctrl.isConnected)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                          child: Text(
                            s.offlineThreadActionHint,
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtle),
                          ),
                        )
                      else if (liveThread == null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                          child: Text(
                            s.errThreadNotFound,
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtle),
                          ),
                        ),
                      if (isUnread)
                        ListTile(
                          key: const Key('thread_action_mark_read'),
                          dense: true,
                          leading: Icon(Icons.mark_chat_read_outlined,
                              size: 19, color: c.success),
                          title: Text(s.markAsReadAction),
                          onTap: () => Navigator.of(sheetCtx).pop('mark_read'),
                        ),
                      ListTile(
                        key: const Key('thread_action_rename'),
                        dense: true,
                        enabled: canModify,
                        leading: const Icon(Icons.drive_file_rename_outline,
                            size: 19),
                        title: Text(s.renameThreadAction),
                        onTap: canModify
                            ? () => Navigator.of(sheetCtx).pop('rename')
                            : null,
                      ),
                      ListTile(
                        key: const Key('thread_action_copy_id'),
                        dense: true,
                        leading: const Icon(Icons.copy_outlined, size: 19),
                        title: Text(s.copyThreadIdAction),
                        onTap: () => Navigator.of(sheetCtx).pop('copy_id'),
                      ),
                      ListTile(
                        key: const Key('thread_action_delete'),
                        dense: true,
                        enabled: canModify,
                        leading: Icon(
                            ctrl.usesArchiveDeleteSemanticsFor(thread)
                                ? Icons.archive_outlined
                                : Icons.delete_outline,
                            size: 19,
                            color: canModify
                                ? (ctrl.usesArchiveDeleteSemanticsFor(thread)
                                    ? c.foregroundSubtle
                                    : c.destructive)
                                : null),
                        title: Text(
                          ctrl.usesArchiveDeleteSemanticsFor(thread)
                              ? s.archiveThreadAction
                              : s.deleteThreadAction,
                          style: TextStyle(
                              color: canModify
                                  ? (ctrl.usesArchiveDeleteSemanticsFor(thread)
                                      ? c.foreground
                                      : c.destructive)
                                  : null),
                        ),
                        onTap: canModify
                            ? () => Navigator.of(sheetCtx).pop('delete')
                            : null,
                      ),
                      const SizedBox(height: 6),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
    if (!mounted || action == null) return;

    if (action == 'mark_read') {
      ctrl.markThreadRead(thread.threadId);
      _showNotice(s.threadMarkedReadNotice);
      return;
    }

    if (action == 'copy_id') {
      unawaited(Clipboard.setData(ClipboardData(text: thread.threadId))
          .catchError((Object _) {}));
      _showNotice(s.threadIdCopied);
      return;
    }

    if (action == 'rename') {
      final newTitle = await showDialog<String>(
        context: context,
        builder: (_) =>
            _RenameThreadDialog(initialTitle: displayTitle, strings: s),
      );
      if (!mounted || newTitle == null || newTitle.trim().isEmpty) return;
      final ok = await ctrl.renameThread(thread.threadId, newTitle.trim());
      if (ok && mounted) {
        _showNotice(s.threadRenamedNotice);
      }
    } else if (action == 'delete') {
      final isActive =
          thread.status == 'running' || thread.status == 'waiting_permission';
      final isArchive = ctrl.usesArchiveDeleteSemanticsFor(thread);
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dlgCtx) {
          final dc = dlgCtx.colors;
          return AlertDialog(
            title: Text(isArchive
                ? s.archiveThreadConfirmTitle
                : s.deleteThreadConfirmTitle),
            content: Text(isArchive
                ? s.archiveThreadConfirmBody(displayTitle, isActive: isActive)
                : s.deleteThreadConfirmBody(displayTitle, isActive: isActive)),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dlgCtx).pop(false),
                child: Text(s.cancel),
              ),
              FilledButton(
                key: const Key('confirm_delete_thread_btn'),
                style: FilledButton.styleFrom(
                  backgroundColor: isArchive ? dc.brandAccent : dc.destructive,
                  foregroundColor: isArchive
                      ? dc.onBrandAccent
                      : (Theme.of(dlgCtx).brightness == Brightness.dark
                          ? dc.onBrand
                          : Colors.white),
                ),
                onPressed: () => Navigator.of(dlgCtx).pop(true),
                child: Text(isArchive ? s.archiveAction : s.deleteAction),
              ),
            ],
          );
        },
      );
      if (!mounted || confirmed != true) return;
      final ok = await ctrl.deleteThread(thread.threadId);
      if (ok && mounted) {
        _showNotice(isArchive ? s.threadArchivedNotice : s.threadDeletedNotice);
      }
    }
  }

  Future<void> _renameThreadById(
      SessionController ctrl, ThreadSummary thread, KiteonStrings s) async {
    final displayTitle = threadDisplayTitle(thread, fallback: s.otherWorkspace);
    final newTitle = await showDialog<String>(
      context: context,
      builder: (_) =>
          _RenameThreadDialog(initialTitle: displayTitle, strings: s),
    );
    if (!mounted || newTitle == null || newTitle.trim().isEmpty) return;
    final ok = await ctrl.renameThread(thread.threadId, newTitle.trim());
    if (ok && mounted) {
      _showNotice(s.threadRenamedNotice);
    }
  }

  Future<void> _deleteThreadById(
      SessionController ctrl, ThreadSummary thread, KiteonStrings s) async {
    final displayTitle = threadDisplayTitle(thread, fallback: s.otherWorkspace);
    final isActive =
        thread.status == 'running' || thread.status == 'waiting_permission';
    final isArchive = ctrl.usesArchiveDeleteSemanticsFor(thread);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dlgCtx) {
        final dc = dlgCtx.colors;
        return AlertDialog(
          title: Text(isArchive
              ? s.archiveThreadConfirmTitle
              : s.deleteThreadConfirmTitle),
          content: Text(isArchive
              ? s.archiveThreadConfirmBody(displayTitle, isActive: isActive)
              : s.deleteThreadConfirmBody(displayTitle, isActive: isActive)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dlgCtx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              key: const Key('confirm_delete_thread_btn'),
              style: FilledButton.styleFrom(
                backgroundColor: isArchive ? dc.brandAccent : dc.destructive,
                foregroundColor: isArchive
                    ? dc.onBrandAccent
                    : (Theme.of(dlgCtx).brightness == Brightness.dark
                        ? dc.onBrand
                        : Colors.white),
              ),
              onPressed: () => Navigator.of(dlgCtx).pop(true),
              child: Text(isArchive ? s.archiveAction : s.deleteAction),
            ),
          ],
        );
      },
    );
    if (!mounted || confirmed != true) return;
    final ok = await ctrl.deleteThread(thread.threadId);
    if (ok && mounted) {
      _showNotice(isArchive ? s.threadArchivedNotice : s.threadDeletedNotice);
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
        widget.controller.readStateStore,
        widget.uiPrefs,
      ]),
      builder: (context, _) {
        final ctrl = widget.controller;
        final width = MediaQuery.sizeOf(context).width;
        final wide = isWideLayout(width);
        final inNarrowConversation =
            !wide && ctrl.hasOpenConversationOrWorkspace;
        final inHierarchyWorkspacesMode = _mode == TaskHomeMode.workspaces &&
            ctrl.workspaceHierarchySupported;
        final paneWidth = (width * 0.34).clamp(232.0, 320.0);
        final hostLabel = ctrl.isDemoMode
            ? s.demoModeBadge
            : (ctrl.activeHost?.daemonName ??
                (ctrl.savedHosts.isNotEmpty
                    ? ctrl.savedHosts.first.daemonName
                    : s.appTitle));
        final hasRelayConfigured = ctrl.activeHost?.relayUrl != null &&
            ctrl.activeHost!.relayUrl!.isNotEmpty;

        final textScale =
            MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
        final appBarHeight = math.max(52.0, 18.0 + 34.0 * textScale);

        return PopScope(
          canPop: !inNarrowConversation && !_searchOpen && !_tabDropdownOpen,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (_tabDropdownOpen) {
              setState(() => _tabDropdownOpen = false);
              return;
            }
            if (inNarrowConversation) {
              ctrl.selectThread(null);
              return;
            }
            if (_searchOpen) {
              _closeSearch();
            }
          },
          child: Scaffold(
            key: ValueKey(inNarrowConversation
                ? 'narrow_conversation_scaffold'
                : 'task_home_scaffold'),
            appBar: inNarrowConversation
                ? null
                : AppBar(
                    toolbarHeight: appBarHeight,
                    titleSpacing: 8,
                    title: _HomeHeaderTitle(
                      label: hostLabel,
                      subtitle: s.taskHomeSubtitle,
                      semanticsLabel: s.hostSwitcherSemantics,
                      state: ctrl.connectionState,
                      isDemo: ctrl.isDemoMode,
                      transport: ctrl.activeTransport,
                      hasRelayConfigured: hasRelayConfigured,
                      lanLabel: s.transportLan,
                      relayLabel: s.transportRelay,
                      onTap: _openHostSwitcher,
                    ),
                    actions: [
                      IconButton(
                        key: const Key('home_search_toggle_btn'),
                        tooltip: s.searchTasksTooltip,
                        onPressed: _toggleSearch,
                        icon: Icon(
                          Icons.search,
                          size: 21,
                          color:
                              _searchOpen ? c.brandAccentBright : c.foreground,
                        ),
                      ),
                      if (widget.onOpenSettings != null)
                        IconButton(
                          key: const Key('settings_btn'),
                          tooltip: s.settingsTitle,
                          onPressed: widget.onOpenSettings,
                          icon: const Icon(Icons.settings_outlined, size: 21),
                        ),
                      IconButton(
                        key: const Key('usage_quick_entry_btn'),
                        tooltip: s.usageQuickTooltip,
                        onPressed: _openUsageQuickView,
                        icon: const Icon(Icons.data_usage, size: 21),
                      ),
                      const SizedBox(width: 2),
                    ],
                    bottom: PreferredSize(
                      preferredSize: const Size.fromHeight(1),
                      child: Container(height: 1, color: c.border),
                    ),
                  ),
            floatingActionButton: (!wide &&
                    !inNarrowConversation &&
                    ctrl.isConnected &&
                    !_searchOpen)
                ? FloatingActionButton.extended(
                    key: Key(inHierarchyWorkspacesMode
                        ? 'create_workspace_btn'
                        : 'create_thread_btn'),
                    backgroundColor: c.brandAccent,
                    foregroundColor: c.onBrandAccent,
                    onPressed: ctrl.isBusy
                        ? null
                        : (inHierarchyWorkspacesMode
                            ? () => unawaited(_showCreateWorkspaceDialog())
                            : _showCreateThreadDialog),
                    icon: const Icon(Icons.add, size: 20),
                    label: Text(
                      inHierarchyWorkspacesMode
                          ? s.newWorkspaceAction
                          : s.newThreadShort,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  )
                : null,
            body: SafeArea(
              top: inNarrowConversation,
              bottom: false,
              child: Column(
                children: [
                  if (ctrl.isDemoMode)
                    Container(
                      key: const Key('demo_mode_banner'),
                      width: double.infinity,
                      color: c.brandAccent.withValues(alpha: AppAlpha.faint),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      child: Row(
                        children: [
                          Icon(Icons.science_outlined,
                              size: 15, color: c.brandAccentBright),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              s.demoBannerText,
                              style: TextStyle(
                                  fontSize: AppType.uiXs, color: c.foreground),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          TextButton(
                            key: const Key('exit_demo_btn'),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: const Size(0, 28),
                            ),
                            onPressed: () => ctrl.exitDemoMode(),
                            child: Text(
                              s.exitDemo,
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.brandAccentBright),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (!ctrl.isDemoMode &&
                      ctrl.isConnected &&
                      ctrl.backendCapabilities != null &&
                      ctrl.activeHostKey != null &&
                      (widget.uiPrefs?.isLoaded ?? true) &&
                      !(widget.uiPrefs?.isBackendCapabilitiesAcknowledged(
                              ctrl.activeHostKey!,
                              capabilityBannerSignature(
                                  ctrl.backendCapabilities!)) ??
                          false) &&
                      _sessionDismissedCapSigs[ctrl.activeHostKey!] !=
                          capabilityBannerSignature(ctrl.backendCapabilities!))
                    BackendCapabilitiesBanner(
                      snapshot: ctrl.backendCapabilities!,
                      strings: s,
                      onInspect: () => _openBackendCapabilities(
                        ctrl.activeHostKey!,
                        ctrl.backendCapabilities!,
                      ),
                      onDismiss: () => _acknowledgeCapabilityBanner(
                        ctrl.activeHostKey!,
                        ctrl.backendCapabilities!,
                      ),
                    ),
                  if (!ctrl.isConnected &&
                      !ctrl.isDemoMode &&
                      ctrl.savedHosts.isNotEmpty)
                    Container(
                      key: const Key('offline_reconnect_strip'),
                      width: double.infinity,
                      color: c.surface,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      child: Row(
                        children: [
                          Icon(Icons.cloud_off_outlined,
                              size: 15, color: c.foregroundSubtle),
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
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.foregroundSubtle),
                            ),
                          ),
                          TextButton(
                            key: const Key('offline_reconnect_btn'),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: const Size(0, 28),
                            ),
                            onPressed: ctrl.isBusy
                                ? null
                                : () {
                                    if (ctrl.activeHost != null) {
                                      ctrl.reconnectAndSync();
                                    } else if (ctrl.savedHosts.isNotEmpty) {
                                      ctrl.connectSavedHost(
                                          ctrl.savedHosts.first);
                                    }
                                  },
                            child: Text(
                              s.reconnectNow,
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.brandAccentBright),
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
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              formatUserFriendlyError(ctrl.lastError!, s),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: AppType.uiSm, color: c.destructive),
                            ),
                          ),
                          IconButton(
                            key: const Key('dismiss_error_btn'),
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 28, minHeight: 28),
                            tooltip: s.close,
                            icon: Icon(Icons.close,
                                size: 16, color: c.destructive),
                            onPressed: ctrl.clearError,
                          ),
                        ],
                      ),
                    ),
                  if (_activeCompletionAlert != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 520),
                          child: _CompletionAlertBanner(
                            alert: _activeCompletionAlert!,
                            strings: s,
                            onDismiss: _dismissCompletionAlert,
                            onOpen: _activeCompletionAlert!.isActiveThread
                                ? null
                                : () {
                                    final tid =
                                        _activeCompletionAlert!.threadId;
                                    _dismissCompletionAlert();
                                    _closeSearch();
                                    unawaited(ctrl.selectThread(tid));
                                  },
                          ),
                        ),
                      ),
                    ),
                  Expanded(
                    child: wide
                        ? Row(
                            key: const Key('wide_dual_pane_shell'),
                            children: [
                              if (!_paneCollapsed) ...[
                                SizedBox(
                                  width: paneWidth,
                                  child: ColoredBox(
                                    color: c.sidebar,
                                    child: _buildTaskHomePane(ctrl, s,
                                        compact: true),
                                  ),
                                ),
                                VerticalDivider(
                                    width: 1, thickness: 1, color: c.border),
                              ] else
                                _CollapsedSidebarHandle(
                                  tooltip: s.expandSidebarTooltip,
                                  onExpand: _togglePaneCollapsed,
                                ),
                              Expanded(
                                child: !ctrl.hasOpenConversationOrWorkspace
                                    ? _DualPaneEmptyView(
                                        strings: s,
                                        collapsed: _paneCollapsed,
                                        canCreate:
                                            ctrl.isConnected && !ctrl.isBusy,
                                        onExpand: _paneCollapsed
                                            ? _togglePaneCollapsed
                                            : null,
                                        onCreateThread: _showCreateThreadDialog,
                                      )
                                    : ConversationPane(
                                        key: _conversationPaneKey,
                                        controller: ctrl,
                                        promptController: _promptController,
                                        strings: s,
                                        showBackButton: false,
                                        hostLabel: hostLabel,
                                        codeHighlightEnabled:
                                            widget.codeHighlightEnabled,
                                        followStreamingOutput:
                                            widget.followStreamingOutput,
                                        toolDetailsDisplayMode:
                                            widget.toolDetailsDisplayMode,
                                        groupConsecutiveTools:
                                            widget.groupConsecutiveTools,
                                        groupFailedTools:
                                            widget.groupFailedTools,
                                        autoDrainQueue: widget.autoDrainQueue,
                                        onToggleAutoDrain:
                                            widget.onToggleAutoDrain,
                                        onPickImage: widget.onPickImage,
                                        onRenameThread: (t) =>
                                            _renameThreadById(ctrl, t, s),
                                        onDeleteThread: (t) =>
                                            _deleteThreadById(ctrl, t, s),
                                        onCreateTabInWorkspace: (ws) =>
                                            unawaited(_showCreateThreadDialog(
                                                lockedWorkspace: ws)),
                                        onRenameWorkspace: (ws) => unawaited(
                                            _renameWorkspace(ctrl, ws, s)),
                                        onArchiveWorkspace: (ws) => unawaited(
                                            _archiveWorkspace(ctrl, ws, s)),
                                        tabDropdownOpen: _tabDropdownOpen,
                                        onTabDropdownOpenChanged: (open) {
                                          if (_tabDropdownOpen != open &&
                                              mounted) {
                                            setState(
                                                () => _tabDropdownOpen = open);
                                          }
                                        },
                                        now: widget.homeNow,
                                      ),
                              ),
                            ],
                          )
                        : !ctrl.hasOpenConversationOrWorkspace
                            ? KeyedSubtree(
                                key: const Key('narrow_thread_list'),
                                child:
                                    _buildTaskHomePane(ctrl, s, compact: false),
                              )
                            : KeyedSubtree(
                                key: const Key('narrow_conversation_pane'),
                                child: ConversationPane(
                                  key: _conversationPaneKey,
                                  controller: ctrl,
                                  promptController: _promptController,
                                  strings: s,
                                  showBackButton: true,
                                  hostLabel: hostLabel,
                                  codeHighlightEnabled:
                                      widget.codeHighlightEnabled,
                                  followStreamingOutput:
                                      widget.followStreamingOutput,
                                  toolDetailsDisplayMode:
                                      widget.toolDetailsDisplayMode,
                                  groupConsecutiveTools:
                                      widget.groupConsecutiveTools,
                                  groupFailedTools: widget.groupFailedTools,
                                  autoDrainQueue: widget.autoDrainQueue,
                                  onToggleAutoDrain: widget.onToggleAutoDrain,
                                  onPickImage: widget.onPickImage,
                                  onRenameThread: (t) =>
                                      _renameThreadById(ctrl, t, s),
                                  onDeleteThread: (t) =>
                                      _deleteThreadById(ctrl, t, s),
                                  onCreateTabInWorkspace: (ws) => unawaited(
                                      _showCreateThreadDialog(
                                          lockedWorkspace: ws)),
                                  onRenameWorkspace: (ws) =>
                                      unawaited(_renameWorkspace(ctrl, ws, s)),
                                  onArchiveWorkspace: (ws) =>
                                      unawaited(_archiveWorkspace(ctrl, ws, s)),
                                  tabDropdownOpen: _tabDropdownOpen,
                                  onTabDropdownOpenChanged: (open) {
                                    if (_tabDropdownOpen != open && mounted) {
                                      setState(() => _tabDropdownOpen = open);
                                    }
                                  },
                                  now: widget.homeNow,
                                ),
                              ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildTaskHomePane(
    SessionController ctrl,
    KiteonStrings s, {
    required bool compact,
  }) {
    final c = context.colors;
    final inHierarchyWorkspacesMode =
        _mode == TaskHomeMode.workspaces && ctrl.workspaceHierarchySupported;
    final items = buildTaskHomeItems(
      threads: ctrl.threads,
      mode: _mode,
      otherWorkspaceLabel: s.otherWorkspace,
      todayLabel: s.bucketToday,
      yesterdayLabel: s.bucketYesterday,
      thisWeekLabel: s.bucketThisWeek,
      earlierLabel: s.bucketEarlier,
      workspaceHierarchySupported: ctrl.workspaceHierarchySupported,
      projects: ctrl.projects,
      workspaces: ctrl.workspaces,
      otherProjectLabel: s.otherProject,
      unassignedWorkspaceLabel: s.unassignedWorkspaceGroup,
      collapsedGroups: _collapsedGroups,
      groupVisibleCounts: _groupVisibleCounts,
      fullyExpandedGroups: _fullyExpandedGroups,
      unreadThreadIds: ctrl.unreadThreadIds,
      query: _query,
      now: widget.homeNow,
    );
    final hasAnyData = ctrl.threads.isNotEmpty ||
        (inHierarchyWorkspacesMode &&
            (ctrl.workspaces.isNotEmpty || ctrl.projects.isNotEmpty));
    final showWideNewRow =
        compact && ctrl.isConnected && _query.trim().isEmpty && !_searchOpen;
    final fabScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final bottomInset = compact
        ? 24.0
        : ((88.0 * fabScale) + MediaQuery.viewPaddingOf(context).bottom);

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragEnd: (_) => FocusManager.instance.primaryFocus?.unfocus(),
      child: Column(
        children: [
          if (_searchOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
              child: TextField(
                key: const Key('task_search_field'),
                controller: _searchController,
                autofocus: true,
                onChanged: (v) => setState(() => _query = v),
                style: const TextStyle(fontSize: AppType.uiCaption),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: s.searchTasksHint,
                  prefixIcon:
                      Icon(Icons.search, size: 18, color: c.foregroundSubtlest),
                  prefixIconConstraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  suffixIcon: IconButton(
                    key: const Key('close_search_btn'),
                    tooltip: s.close,
                    icon: Icon(Icons.close,
                        size: 18, color: c.foregroundSubtlest),
                    onPressed: _closeSearch,
                  ),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.bubble),
                    borderSide: BorderSide(color: c.border),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.bubble),
                    borderSide: BorderSide(color: c.border),
                  ),
                ),
              ),
            ),
          Padding(
            padding:
                EdgeInsets.fromLTRB(compact ? 10 : 14, 8, compact ? 4 : 14, 6),
            child: Row(
              children: [
                Expanded(
                  child: SegmentedButton<TaskHomeMode>(
                    key: const Key('task_home_mode_segmented'),
                    showSelectedIcon: false,
                    style: SegmentedButton.styleFrom(
                      minimumSize: const Size(0, 38),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      selectedBackgroundColor:
                          c.brandAccent.withValues(alpha: AppAlpha.faint),
                      selectedForegroundColor: c.brandAccentBright,
                      side: BorderSide(color: c.border),
                    ),
                    segments: [
                      ButtonSegment<TaskHomeMode>(
                        value: TaskHomeMode.recent,
                        label: KeyedSubtree(
                          key: const Key('task_mode_recent'),
                          child: Text(
                            s.recentTab,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      ButtonSegment<TaskHomeMode>(
                        value: TaskHomeMode.workspaces,
                        label: KeyedSubtree(
                          key: const Key('task_mode_workspaces'),
                          child: Text(
                            s.byWorkspaceTab,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ],
                    selected: {_mode},
                    onSelectionChanged: (sel) {
                      if (sel.isNotEmpty) setState(() => _mode = sel.first);
                    },
                  ),
                ),
                if (compact) ...[
                  const SizedBox(width: 2),
                  IconButton(
                    key: const Key('toggle_pane_collapsed_btn'),
                    tooltip: s.collapseSidebarTooltip,
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.keyboard_double_arrow_left,
                        size: 19, color: c.foregroundSubtle),
                    onPressed: _togglePaneCollapsed,
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: RefreshIndicator.adaptive(
              key: const Key('thread_list_refresh'),
              onRefresh: ctrl.refreshThreads,
              child: _MinuteTicker(
                builder: (context) => !hasAnyData
                    ? ListView(
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: EdgeInsets.fromLTRB(20, 48, 20, bottomInset),
                        children: [
                          Icon(Icons.chat_bubble_outline,
                              size: 36, color: c.foregroundSubtlest),
                          const SizedBox(height: 12),
                          Text(
                            s.noThreadsYet,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: c.foregroundSubtle,
                                fontSize: AppType.uiCaption,
                                height: 1.5),
                          ),
                          if (showWideNewRow) ...[
                            const SizedBox(height: 16),
                            _WideNewThreadRow(
                              buttonKey: Key(inHierarchyWorkspacesMode
                                  ? 'create_workspace_btn'
                                  : 'create_thread_btn'),
                              label: inHierarchyWorkspacesMode
                                  ? s.newWorkspaceAction
                                  : s.newThread,
                              enabled: !ctrl.isBusy,
                              onTap: inHierarchyWorkspacesMode
                                  ? () =>
                                      unawaited(_showCreateWorkspaceDialog())
                                  : _showCreateThreadDialog,
                            ),
                          ],
                        ],
                      )
                    : items.isEmpty
                        ? ListView(
                            keyboardDismissBehavior:
                                ScrollViewKeyboardDismissBehavior.onDrag,
                            physics: const AlwaysScrollableScrollPhysics(),
                            padding:
                                EdgeInsets.fromLTRB(20, 48, 20, bottomInset),
                            children: [
                              Icon(Icons.search_off,
                                  size: 36, color: c.foregroundSubtlest),
                              const SizedBox(height: 12),
                              Text(
                                s.noMatchingThreads,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                    color: c.foregroundSubtle,
                                    fontSize: AppType.uiCaption),
                              ),
                            ],
                          )
                        : ListView.builder(
                            keyboardDismissBehavior:
                                ScrollViewKeyboardDismissBehavior.onDrag,
                            physics: const AlwaysScrollableScrollPhysics(),
                            padding: EdgeInsets.fromLTRB(
                              compact ? 0 : 12,
                              2,
                              compact ? 0 : 12,
                              bottomInset,
                            ),
                            itemCount: items.length + (showWideNewRow ? 1 : 0),
                            itemBuilder: (context, idx) {
                              if (showWideNewRow && idx == items.length) {
                                return Padding(
                                  padding:
                                      const EdgeInsets.fromLTRB(8, 10, 8, 0),
                                  child: _WideNewThreadRow(
                                    buttonKey: Key(inHierarchyWorkspacesMode
                                        ? 'create_workspace_btn'
                                        : 'create_thread_btn'),
                                    label: inHierarchyWorkspacesMode
                                        ? s.newWorkspaceAction
                                        : s.newThread,
                                    enabled: !ctrl.isBusy,
                                    onTap: inHierarchyWorkspacesMode
                                        ? () => unawaited(
                                            _showCreateWorkspaceDialog())
                                        : _showCreateThreadDialog,
                                  ),
                                );
                              }
                              final item = items[idx];
                              return switch (item.kind) {
                                TaskHomeItemKind.section => Padding(
                                    padding: EdgeInsets.fromLTRB(
                                        compact ? 14 : 4,
                                        10,
                                        compact ? 14 : 4,
                                        4),
                                    child: Text(
                                      '${item.title} ${item.count}',
                                      style: TextStyle(
                                        fontSize: AppType.uiCaption,
                                        fontWeight: FontWeight.w500,
                                        color: c.foregroundSubtle,
                                      ),
                                    ),
                                  ),
                                TaskHomeItemKind.group => _HomeGroupHeader(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    onToggle: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        _toggleGroupCollapsed(gKey);
                                      }
                                    },
                                  ),
                                TaskHomeItemKind.project => _ProjectGroupHeader(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    canCreateWorkspace:
                                        ctrl.isConnected && !ctrl.isBusy,
                                    onToggle: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        _toggleGroupCollapsed(gKey);
                                      }
                                    },
                                    onCreateWorkspace: item.project != null &&
                                            ctrl.projects.any(
                                              (p) =>
                                                  p.projectId ==
                                                  item.project!.projectId,
                                            )
                                        ? () => unawaited(
                                              _showCreateWorkspaceDialog(
                                                preselectedProjectId:
                                                    item.project!.projectId,
                                              ),
                                            )
                                        : null,
                                  ),
                                TaskHomeItemKind.workspace => compact
                                    ? _CompactWorkspaceRow(
                                        item: item,
                                        selected: item.workspace!.workspaceId ==
                                            (ctrl.selectedWorkspaceId ??
                                                ctrl.activeWorkspace
                                                    ?.workspaceId),
                                        strings: s,
                                        now: widget.homeNow,
                                        searchQuery: _query,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            item.workspaceThreads.any(
                                              (t) =>
                                                  ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    t.threadId,
                                                  ) ??
                                                  false,
                                            ),
                                        onTap: () {
                                          _closeSearch();
                                          unawaited(ctrl.selectWorkspace(
                                              item.workspace!.workspaceId));
                                        },
                                        onLongPress: () => unawaited(
                                          _showWorkspaceActionsSheet(
                                              ctrl, item.workspace!, s),
                                        ),
                                      )
                                    : _WorkspaceRowCard(
                                        item: item,
                                        selected: item.workspace!.workspaceId ==
                                            (ctrl.selectedWorkspaceId ??
                                                ctrl.activeWorkspace
                                                    ?.workspaceId),
                                        strings: s,
                                        now: widget.homeNow,
                                        searchQuery: _query,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            item.workspaceThreads.any(
                                              (t) =>
                                                  ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    t.threadId,
                                                  ) ??
                                                  false,
                                            ),
                                        queuedCount: ctrl.activeHostKey != null
                                            ? item.workspaceThreads.fold<int>(
                                                0,
                                                (sum, t) =>
                                                    sum +
                                                    (ctrl.sendQueueStore
                                                            ?.itemsFor(
                                                              ctrl.activeHostKey!,
                                                              t.threadId,
                                                            )
                                                            .length ??
                                                        0),
                                              )
                                            : 0,
                                        onTap: () {
                                          _closeSearch();
                                          unawaited(ctrl.selectWorkspace(
                                              item.workspace!.workspaceId));
                                        },
                                        onLongPress: () => unawaited(
                                          _showWorkspaceActionsSheet(
                                              ctrl, item.workspace!, s),
                                        ),
                                      ),
                                TaskHomeItemKind.thread => compact
                                    ? _CompactThreadRow(
                                        thread: item.thread!,
                                        displayStatus:
                                            ctrl.displayStatusForThread(
                                                item.thread!),
                                        isUnread: ctrl.isThreadUnread(
                                            item.thread!.threadId),
                                        selected: item.thread!.threadId ==
                                            ctrl.selectedThreadId,
                                        strings: s,
                                        now: widget.homeNow,
                                        searchQuery: _query,
                                        showConnectorTag: ctrl.isMultiConnector,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            (ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    item.thread!.threadId) ??
                                                false),
                                        onTap: () {
                                          _closeSearch();
                                          ctrl.selectThread(
                                              item.thread!.threadId);
                                        },
                                        onLongPress: () => unawaited(
                                            _showThreadActionsSheet(
                                                ctrl, item.thread!, s)),
                                      )
                                    : _ThreadRowCard(
                                        thread: item.thread!,
                                        displayStatus:
                                            ctrl.displayStatusForThread(
                                                item.thread!),
                                        isUnread: ctrl.isThreadUnread(
                                            item.thread!.threadId),
                                        selected: item.thread!.threadId ==
                                            ctrl.selectedThreadId,
                                        strings: s,
                                        now: widget.homeNow,
                                        searchQuery: _query,
                                        showWorkspaceTag:
                                            _mode == TaskHomeMode.recent ||
                                                (item.thread!.workspaceId ==
                                                        null ||
                                                    item.thread!.workspaceId!
                                                        .isEmpty),
                                        showConnectorTag: ctrl.isMultiConnector,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            (ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    item.thread!.threadId) ??
                                                false),
                                        queuedCount: ctrl.activeHostKey != null
                                            ? (ctrl.sendQueueStore
                                                    ?.itemsFor(
                                                        ctrl.activeHostKey!,
                                                        item.thread!.threadId)
                                                    .length ??
                                                0)
                                            : 0,
                                        onTap: () {
                                          _closeSearch();
                                          ctrl.selectThread(
                                              item.thread!.threadId);
                                        },
                                        onLongPress: () => unawaited(
                                            _showThreadActionsSheet(
                                                ctrl, item.thread!, s)),
                                      ),
                                TaskHomeItemKind.more => _GroupMoreRow(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    onShowMore: () {
                                      final gKey = item.groupKey;
                                      if (gKey == null) return;
                                      setState(() {
                                        final base = _groupVisibleCounts[
                                                gKey] ??
                                            taskHomeGroupDefaultVisible(gKey);
                                        if (base < 0 || item.count <= 5) {
                                          _fullyExpandedGroups.add(gKey);
                                        } else {
                                          _groupVisibleCounts[gKey] = base + 5;
                                        }
                                      });
                                    },
                                    onExpandAll: () {
                                      final gKey = item.groupKey;
                                      if (gKey == null) return;
                                      setState(
                                          () => _fullyExpandedGroups.add(gKey));
                                    },
                                  ),
                              };
                            },
                          ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Foreground-only 1-minute ticker refreshing relative time labels on visible cards.
class _MinuteTicker extends StatefulWidget {
  const _MinuteTicker({required this.builder});

  final WidgetBuilder builder;

  @override
  State<_MinuteTicker> createState() => _MinuteTickerState();
}

class _MinuteTickerState extends State<_MinuteTicker>
    with WidgetsBindingObserver {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (!mounted) return;
      final life = WidgetsBinding.instance.lifecycleState;
      if (life != null && life != AppLifecycleState.resumed) {
        return;
      }
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;
      setState(() {});
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      final route = ModalRoute.of(context);
      if (route == null || route.isCurrent) {
        setState(() {});
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

class _HomeHeaderTitle extends StatelessWidget {
  const _HomeHeaderTitle({
    required this.label,
    required this.subtitle,
    required this.semanticsLabel,
    required this.state,
    required this.isDemo,
    required this.transport,
    required this.hasRelayConfigured,
    required this.lanLabel,
    required this.relayLabel,
    required this.onTap,
  });

  final String label;
  final String subtitle;
  final String semanticsLabel;
  final KiteonConnectionState state;
  final bool isDemo;
  final ActiveTransportKind transport;
  final bool hasRelayConfigured;
  final String lanLabel;
  final String relayLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final dot = connectionDotColor(c, state, isDemo: isDemo);
    final showRelayBadge = !isDemo &&
        state == KiteonConnectionState.connected &&
        transport == ActiveTransportKind.relay;
    final showLanBadge = !isDemo &&
        state == KiteonConnectionState.connected &&
        transport == ActiveTransportKind.lan &&
        hasRelayConfigured;

    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Semantics(
          button: true,
          label: '$semanticsLabel: $label',
          child: InkWell(
            key: const Key('host_switcher_btn'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onTap,
            child: Container(
              constraints: const BoxConstraints(minHeight: 46),
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration:
                            BoxDecoration(color: dot, shape: BoxShape.circle),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiLg,
                            fontWeight: FontWeight.w600,
                            color: c.foreground,
                          ),
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(Icons.expand_more,
                          size: 18, color: c.foregroundSubtle),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtlest),
                        ),
                      ),
                      if (showRelayBadge || showLanBadge) ...[
                        const SizedBox(width: 6),
                        Container(
                          key: Key(showRelayBadge
                              ? 'transport_badge_relay'
                              : 'transport_badge_lan'),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 5, vertical: 0.5),
                          decoration: BoxDecoration(
                            color: showRelayBadge
                                ? c.brandAccent
                                    .withValues(alpha: AppAlpha.light)
                                : c.accent,
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            showRelayBadge ? relayLabel : lanLabel,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: showRelayBadge
                                  ? c.brandAccentBright
                                  : c.foregroundSubtle,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CollapsedSidebarHandle extends StatelessWidget {
  const _CollapsedSidebarHandle({
    required this.tooltip,
    required this.onExpand,
  });

  final String tooltip;
  final VoidCallback onExpand;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: 36,
      child: Material(
        color: Colors.transparent,
        child: Tooltip(
          message: tooltip,
          child: Semantics(
            button: true,
            label: tooltip,
            child: InkWell(
              key: const Key('toggle_pane_expanded_btn'),
              onTap: onExpand,
              child: Container(
                decoration: BoxDecoration(
                  border: Border(right: BorderSide(color: c.border)),
                ),
                alignment: Alignment.center,
                child: Icon(Icons.keyboard_double_arrow_right,
                    size: 18, color: c.foregroundSubtle),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DualPaneEmptyView extends StatelessWidget {
  const _DualPaneEmptyView({
    required this.strings,
    required this.collapsed,
    required this.canCreate,
    this.onExpand,
    required this.onCreateThread,
  });

  final KiteonStrings strings;
  final bool collapsed;
  final bool canCreate;
  final VoidCallback? onExpand;
  final VoidCallback onCreateThread;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              collapsed ? Icons.menu_open : Icons.chat_bubble_outline,
              size: 40,
              color: c.foregroundSubtlest,
            ),
            const SizedBox(height: 12),
            Text(
              collapsed
                  ? strings.sidebarCollapsedHint
                  : strings.selectThreadHint,
              textAlign: TextAlign.center,
              style:
                  TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm),
            ),
            if (collapsed) ...[
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                key: const Key('empty_expand_pane_btn'),
                onPressed: onExpand,
                icon: const Icon(Icons.keyboard_double_arrow_right, size: 18),
                label: Text(strings.expandSidebarTooltip),
              ),
              if (canCreate) ...[
                const SizedBox(height: 8),
                TextButton(
                  key: const Key('create_thread_btn'),
                  onPressed: onCreateThread,
                  child: Text(strings.newThread),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _WideNewThreadRow extends StatelessWidget {
  const _WideNewThreadRow({
    this.buttonKey = const Key('create_thread_btn'),
    required this.label,
    required this.enabled,
    required this.onTap,
  });

  final Key buttonKey;
  final String label;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: buttonKey,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.add, size: 18, color: c.foregroundSubtle),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.uiBase,
                    fontWeight: FontWeight.w500,
                    color: enabled ? c.foreground : c.foregroundSubtlest,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProjectGroupHeader extends StatelessWidget {
  const _ProjectGroupHeader({
    required this.item,
    required this.strings,
    required this.compact,
    required this.canCreateWorkspace,
    required this.onToggle,
    this.onCreateWorkspace,
  });

  final TaskHomeItem item;
  final KiteonStrings strings;
  final bool compact;
  final bool canCreateWorkspace;
  final VoidCallback onToggle;
  final VoidCallback? onCreateWorkspace;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final project = item.project;
    final projectId = project?.projectId ?? item.groupKey ?? item.key;

    return Padding(
      padding: EdgeInsets.fromLTRB(compact ? 10 : 2, 10, compact ? 4 : 2, 4),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              button: true,
              expanded: !item.collapsed,
              label: '${item.title} (${item.count})',
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: Key('project_group_$projectId'),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  onTap: onToggle,
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                    child: Row(
                      children: [
                        Icon(
                          project?.isGit == true
                              ? Icons.source_outlined
                              : Icons.folder_special_outlined,
                          size: 15,
                          color: c.foregroundSubtle,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiCaption,
                              fontWeight: FontWeight.w600,
                              color: c.foreground,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          flex: 0,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: compact ? 96 : 168,
                            ),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerRight,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (item.running > 0) ...[
                                    Icon(Icons.play_circle_outline,
                                        size: 13, color: c.running),
                                    const SizedBox(width: 2),
                                    Text(
                                      '${item.running}',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.running,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  if (item.waiting > 0) ...[
                                    Icon(
                                      Icons.front_hand_outlined,
                                      size: 12,
                                      color: c.interactionAskForeground,
                                    ),
                                    const SizedBox(width: 2),
                                    Text(
                                      '${item.waiting}',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.interactionAskForeground,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  if (item.unread > 0) ...[
                                    Container(
                                      key: Key(
                                          'group_unread_badge_${item.groupKey}'),
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        color: c.success,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 2),
                                    Text(
                                      '${item.unread}',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.success,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  Text(
                                    compact
                                        ? '${item.count}'
                                        : strings
                                            .workspaceCountLabel(item.count),
                                    maxLines: 1,
                                    softWrap: false,
                                    style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.foregroundSubtlest),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          item.collapsed
                              ? Icons.expand_more
                              : Icons.expand_less,
                          size: 18,
                          color: c.foregroundSubtle,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (onCreateWorkspace != null &&
              project != null &&
              !project.projectId.startsWith('__kiteon_'))
            IconButton(
              key: Key('project_add_ws_${project.projectId}'),
              visualDensity: VisualDensity.compact,
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              padding: EdgeInsets.zero,
              tooltip: strings.newWorkspaceAction,
              icon: Icon(
                Icons.add,
                size: 17,
                color: canCreateWorkspace
                    ? c.foregroundSubtle
                    : c.foregroundSubtlest,
              ),
              onPressed: canCreateWorkspace ? onCreateWorkspace : null,
            ),
        ],
      ),
    );
  }
}

class _CompactWorkspaceRow extends StatelessWidget {
  const _CompactWorkspaceRow({
    required this.item,
    required this.selected,
    required this.strings,
    required this.onTap,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.onLongPress,
  });

  final TaskHomeItem item;
  final bool selected;
  final KiteonStrings strings;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ws = item.workspace!;
    final relTime =
        formatRelativeTime(item.latestActivityAt, strings, now: now);
    final hasUnread = item.unread > 0;
    final baseStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: hasUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        _buildQueryHighlightSpans(context, ws.title, searchQuery, baseStyle);

    return Semantics(
      selected: selected,
      button: true,
      label: ws.title,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        child: Material(
          color: selected ? c.selected : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: InkWell(
            key: Key('workspace_row_${ws.workspaceId}'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onTap,
            onLongPress: onLongPress,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 42),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Row(
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: Center(
                        child: item.waiting > 0
                            ? Icon(
                                Icons.front_hand_outlined,
                                size: 13,
                                color: c.interactionAskForeground,
                              )
                            : item.running > 0
                                ? SizedBox(
                                    width: 13,
                                    height: 13,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 1.6,
                                      color: c.running,
                                    ),
                                  )
                                : Icon(
                                    ws.isWorktree
                                        ? Icons.account_tree_outlined
                                        : Icons.folder_outlined,
                                    size: 14,
                                    color: hasDraft
                                        ? c.brandAccent
                                        : c.foregroundSubtle,
                                  ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: spans != null
                                    ? Text.rich(
                                        TextSpan(children: spans),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      )
                                    : Text(
                                        ws.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: baseStyle,
                                      ),
                              ),
                              if (hasUnread) ...[
                                const SizedBox(width: 5),
                                Container(
                                  key: Key(
                                      'workspace_unread_dot_${ws.workspaceId}'),
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    color: c.success,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ],
                              if (ws.pinned) ...[
                                const SizedBox(width: 4),
                                Icon(Icons.push_pin_outlined,
                                    size: 11, color: c.foregroundSubtlest),
                              ],
                            ],
                          ),
                          Text(
                            strings.workspaceTabCountLabel(item.count),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 10, color: c.foregroundSubtlest),
                          ),
                        ],
                      ),
                    ),
                    if (relTime.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Text(
                        relTime,
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtlest),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkspaceRowCard extends StatelessWidget {
  const _WorkspaceRowCard({
    required this.item,
    required this.selected,
    required this.strings,
    required this.onTap,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.queuedCount = 0,
    this.onLongPress,
  });

  final TaskHomeItem item;
  final bool selected;
  final KiteonStrings strings;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final int queuedCount;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ws = item.workspace!;
    final relTime =
        formatRelativeTime(item.latestActivityAt, strings, now: now);
    final hasUnread = item.unread > 0;
    final titleStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: hasUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        _buildQueryHighlightSpans(context, ws.title, searchQuery, titleStyle);
    final branch = ws.branch?.trim();
    final showBranch =
        branch != null && branch.isNotEmpty && branch != ws.title;
    final primaryTab =
        item.workspaceThreads.isNotEmpty ? item.workspaceThreads.first : null;
    final primaryTabTitle = primaryTab != null
        ? threadDisplayTitle(primaryTab, fallback: strings.otherWorkspace)
        : null;

    return Semantics(
      selected: selected,
      button: true,
      label: ws.title,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        decoration: BoxDecoration(
          color: selected ? c.selected : c.card,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(color: selected ? c.brandAccent : c.borderFaint),
          boxShadow: context.shadows.xs,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: Key('workspace_row_${ws.workspaceId}'),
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
                      Icon(
                        ws.isWorktree
                            ? Icons.account_tree_outlined
                            : Icons.folder_outlined,
                        size: 16,
                        color: c.foregroundSubtle,
                      ),
                      const SizedBox(width: 7),
                      if (hasUnread) ...[
                        Container(
                          key: Key('workspace_unread_dot_${ws.workspaceId}'),
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: c.success,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      Expanded(
                        child: spans != null
                            ? Text.rich(
                                TextSpan(children: spans),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              )
                            : Text(
                                ws.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: titleStyle,
                              ),
                      ),
                      if (ws.pinned) ...[
                        const SizedBox(width: 4),
                        Icon(Icons.push_pin_outlined,
                            size: 12, color: c.foregroundSubtlest),
                      ],
                      const SizedBox(width: 8),
                      if (item.waiting > 0)
                        ThreadStatusPill(
                            status: 'waiting_permission', strings: strings)
                      else if (item.running > 0)
                        ThreadStatusPill(status: 'running', strings: strings)
                      else if (hasUnread)
                        ThreadStatusPill(
                            status: 'completed_unread', strings: strings)
                      else
                        Flexible(
                          flex: 0,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: c.idleTaskSurface,
                              borderRadius:
                                  BorderRadius.circular(AppRadius.pill),
                            ),
                            child: Text(
                              strings.workspaceTabCountLabel(item.count),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontWeight: FontWeight.w500,
                                color: c.idleTask,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            if (item.waiting > 0 ||
                                item.running > 0 ||
                                hasUnread) ...[
                              Flexible(
                                flex: 0,
                                child: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 110),
                                  child: Text(
                                    strings.workspaceTabCountLabel(item.count),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.foregroundSubtlest),
                                  ),
                                ),
                              ),
                              if (showBranch || primaryTabTitle != null)
                                Text(
                                  ' · ',
                                  style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      color: c.foregroundSubtlest),
                                ),
                            ],
                            if (showBranch) ...[
                              Icon(Icons.call_split,
                                  size: 11, color: c.foregroundSubtlest),
                              const SizedBox(width: 3),
                              Flexible(
                                child: Text(
                                  branch,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest,
                                    fontFamily: 'monospace',
                                  ),
                                ),
                              ),
                            ] else if (primaryTabTitle != null) ...[
                              Flexible(
                                child: Text(
                                  primaryTabTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      color: c.foregroundSubtlest),
                                ),
                              ),
                            ] else ...[
                              Flexible(
                                child: Text(
                                  ws.cwd,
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
                          ],
                        ),
                      ),
                      if (relTime.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Text(
                          relTime,
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtlest),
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
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color:
                                  c.warning.withValues(alpha: AppAlpha.faint),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              border: Border.all(
                                  color: c.warning
                                      .withValues(alpha: AppAlpha.mid)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.edit_note_outlined,
                                    size: 12, color: c.warning),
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
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: c.brandAccent
                                  .withValues(alpha: AppAlpha.faint),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              border: Border.all(
                                  color: c.brandAccent
                                      .withValues(alpha: AppAlpha.mid)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.schedule_send_outlined,
                                  size: 11,
                                  color: c.brandAccentBright,
                                ),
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
      ),
    );
  }
}

class _HomeGroupHeader extends StatelessWidget {
  const _HomeGroupHeader({
    required this.item,
    required this.strings,
    required this.compact,
    required this.onToggle,
  });

  final TaskHomeItem item;
  final KiteonStrings strings;
  final bool compact;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final keyStr = item.isRecentBucket
        ? 'home_group_${item.groupKey}'
        : 'ws_group_${item.workspaceKey ?? item.groupKey}';

    return Semantics(
      button: true,
      expanded: !item.collapsed,
      label: '${item.title} (${item.count})',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: Key(keyStr),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onToggle,
          child: Padding(
            padding:
                EdgeInsets.fromLTRB(compact ? 12 : 4, 12, compact ? 8 : 4, 8),
            child: Row(
              children: [
                Icon(
                  item.isRecentBucket ? Icons.schedule : Icons.folder_outlined,
                  size: 16,
                  color: c.foregroundSubtle,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: AppType.uiCaption,
                        fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(
                  flex: 0,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: compact ? 112 : 168,
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (item.running > 0) ...[
                            Icon(Icons.play_circle_outline,
                                size: 14, color: c.running),
                            const SizedBox(width: 2),
                            Text(
                              '${item.running}',
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.running,
                                  fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(width: 6),
                          ],
                          if (item.waiting > 0) ...[
                            Icon(Icons.front_hand_outlined,
                                size: 13, color: c.interactionAskForeground),
                            const SizedBox(width: 2),
                            Text(
                              '${item.waiting}',
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.interactionAskForeground,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          if (item.unread > 0) ...[
                            Container(
                              key: Key('group_unread_badge_${item.groupKey}'),
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: c.success,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 3),
                            Text(
                              '${item.unread}',
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.success,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Text(
                            compact
                                ? '${item.count}'
                                : strings.itemCountLabel(item.count),
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  item.collapsed ? Icons.expand_more : Icons.expand_less,
                  size: 19,
                  color: c.foregroundSubtle,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GroupMoreRow extends StatelessWidget {
  const _GroupMoreRow({
    required this.item,
    required this.strings,
    required this.compact,
    required this.onShowMore,
    required this.onExpandAll,
  });

  final TaskHomeItem item;
  final KiteonStrings strings;
  final bool compact;
  final VoidCallback onShowMore;
  final VoidCallback onExpandAll;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final moreKey = item.workspaceKey != null
        ? 'ws_more_${item.workspaceKey}'
        : 'group_more_${item.groupKey}';
    final showFiveStep = item.count > 5;

    return Padding(
      padding: EdgeInsets.fromLTRB(compact ? 12 : 4, 0, compact ? 12 : 4, 8),
      child: Row(
        children: [
          Expanded(
            child: TextButton.icon(
              key: Key(moreKey),
              onPressed: onShowMore,
              icon: Icon(
                showFiveStep ? Icons.expand_more : Icons.unfold_more,
                size: 16,
                color: c.foregroundSubtle,
              ),
              label: Text(
                showFiveStep
                    ? strings.showMoreFive
                    : strings.showMoreTasks(item.count),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: AppType.uiCaption, color: c.foregroundSubtle),
              ),
              style: TextButton.styleFrom(
                alignment: Alignment.centerLeft,
                minimumSize: const Size(0, 40),
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
            ),
          ),
          if (showFiveStep) ...[
            const SizedBox(width: 6),
            TextButton(
              key: Key('group_expand_all_${item.groupKey}'),
              onPressed: onExpandAll,
              style: TextButton.styleFrom(
                foregroundColor: c.foregroundSubtle,
                minimumSize: const Size(0, 40),
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: Text(
                strings.expandAllGroup,
                style: const TextStyle(fontSize: AppType.uiCaption),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Builds highlighted [TextSpan]s when [query] terms match substrings in [text].
List<InlineSpan>? _buildQueryHighlightSpans(
  BuildContext context,
  String text,
  String query,
  TextStyle base,
) {
  final terms = taskQueryTerms(query);
  if (terms.isEmpty || text.isEmpty) return null;
  final lower = text.toLowerCase();
  if (lower.length != text.length) return null;
  final intervals = <({int start, int end})>[];
  for (final t in terms) {
    var from = 0;
    while (from < lower.length) {
      final idx = lower.indexOf(t, from);
      if (idx < 0) break;
      intervals.add((start: idx, end: idx + t.length));
      from = idx + t.length;
    }
  }
  if (intervals.isEmpty) return null;
  intervals.sort((a, b) => a.start.compareTo(b.start));
  final merged = <({int start, int end})>[intervals.first];
  for (var i = 1; i < intervals.length; i++) {
    final cur = intervals[i];
    final prev = merged.last;
    if (cur.start <= prev.end) {
      merged[merged.length - 1] =
          (start: prev.start, end: math.max(prev.end, cur.end));
    } else {
      merged.add(cur);
    }
  }
  final hitStyle = base.copyWith(
    backgroundColor: context.colors.brandAccent.withValues(alpha: AppAlpha.mid),
  );
  final spans = <InlineSpan>[];
  var cursor = 0;
  for (final r in merged) {
    if (r.start > cursor) {
      spans.add(TextSpan(text: text.substring(cursor, r.start), style: base));
    }
    spans.add(TextSpan(text: text.substring(r.start, r.end), style: hitStyle));
    cursor = r.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor), style: base));
  }
  return spans;
}

/// Compact single-line task row used inside the wide (`>= 600dp`) dual-pane
/// left sidebar: icon slot + single-line title + right-aligned relative time.
class _CompactThreadRow extends StatelessWidget {
  const _CompactThreadRow({
    required this.thread,
    required this.selected,
    required this.strings,
    required this.onTap,
    this.showConnectorTag = false,
    this.displayStatus,
    this.isUnread = false,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.onLongPress,
  });

  final ThreadSummary thread;
  final String? displayStatus;
  final bool isUnread;
  final bool selected;
  final bool showConnectorTag;
  final KiteonStrings strings;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final title = threadDisplayTitle(thread, fallback: strings.otherWorkspace);
    final relTime = formatRelativeTime(thread.updatedAt, strings, now: now);
    final effectiveStatus = displayStatus ?? thread.status;
    final isRunning = effectiveStatus == 'running';
    final isWaiting = effectiveStatus == 'waiting_permission';
    final isError = effectiveStatus == 'error';
    final showUnread = isUnread && thread.status == 'idle';
    final isCompleted = effectiveStatus == 'completed' ||
        effectiveStatus == 'completed_unread';
    final baseStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: showUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        _buildQueryHighlightSpans(context, title, searchQuery, baseStyle);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: Material(
        color: selected ? c.selected : Colors.transparent,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          key: Key('thread_row_${thread.threadId}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onTap,
          onLongPress: onLongPress,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 42),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              child: Row(
                children: [
                  SizedBox(
                    width: 20,
                    height: 20,
                    child: Center(
                      child: isRunning
                          ? SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.6,
                                color: c.running,
                              ),
                            )
                          : isWaiting
                              ? Icon(Icons.front_hand_outlined,
                                  size: 13, color: c.interactionAskForeground)
                              : isError
                                  ? Icon(Icons.error_outline,
                                      size: 13, color: c.destructive)
                                  : showUnread
                                      ? Semantics(
                                          label: strings.unreadBadgeLabel,
                                          child: Container(
                                            key: Key(
                                                'thread_unread_dot_${thread.threadId}'),
                                            width: 8,
                                            height: 8,
                                            decoration: BoxDecoration(
                                              color: c.success,
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                        )
                                      : hasDraft
                                          ? Container(
                                              width: 6,
                                              height: 6,
                                              decoration: BoxDecoration(
                                                  color: c.brandAccent,
                                                  shape: BoxShape.circle),
                                            )
                                          : isCompleted
                                              ? Icon(
                                                  Icons.check_circle_outline,
                                                  size: 13,
                                                  color: c.foregroundSubtlest,
                                                )
                                              : null,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: spans != null
                        ? Text.rich(
                            TextSpan(children: spans),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          )
                        : Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: baseStyle,
                          ),
                  ),
                  if (showConnectorTag &&
                      (thread.connectorId?.isNotEmpty == true ||
                          thread.connectorName?.isNotEmpty == true)) ...[
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 68),
                      child: Container(
                        key: Key(
                            'compact_thread_connector_tag_${thread.threadId}'),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                          border: Border.all(color: c.borderFaint),
                        ),
                        child: Text(
                          thread.connectorId ?? thread.connectorName!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            fontFamily: 'monospace',
                            color: c.foregroundSubtle,
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (relTime.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Text(
                      relTime,
                      key: Key('thread_time_${thread.threadId}'),
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                          fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String _displayEngineLabel(ThreadSummary thread) =>
    formatDisplayEngineId(thread.activeEngineId,
        connectorId: thread.connectorId);

class _ThreadRowCard extends StatelessWidget {
  const _ThreadRowCard({
    required this.thread,
    required this.selected,
    required this.strings,
    required this.showWorkspaceTag,
    required this.onTap,
    this.showConnectorTag = false,
    this.displayStatus,
    this.isUnread = false,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.queuedCount = 0,
    this.onLongPress,
  });

  final ThreadSummary thread;
  final String? displayStatus;
  final bool isUnread;
  final bool selected;
  final KiteonStrings strings;
  final bool showWorkspaceTag;
  final bool showConnectorTag;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final int queuedCount;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rawWsTitle = thread.workspaceTitle?.trim();
    final rawProjName = thread.projectName?.trim();
    final wsLabel = (rawWsTitle != null && rawWsTitle.isNotEmpty)
        ? ((rawProjName != null &&
                rawProjName.isNotEmpty &&
                rawProjName != rawWsTitle)
            ? '$rawProjName / $rawWsTitle'
            : rawWsTitle)
        : workspaceLabelForCwd(thread.cwd, fallback: strings.otherWorkspace);
    final isWorktree = thread.workspaceKind == 'worktree';
    final title = threadDisplayTitle(thread, fallback: strings.otherWorkspace);
    final relTime = formatRelativeTime(thread.updatedAt, strings, now: now);
    final effectiveStatus = displayStatus ?? thread.status;
    final showUnread = isUnread && thread.status == 'idle';
    final titleStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: showUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        _buildQueryHighlightSpans(context, title, searchQuery, titleStyle);

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: selected ? c.selected : c.card,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: selected ? c.brandAccent : c.borderFaint),
        boxShadow: context.shadows.xs,
      ),
      child: Material(
        color: Colors.transparent,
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
                    if (showUnread) ...[
                      Semantics(
                        label: strings.unreadBadgeLabel,
                        child: Container(
                          key: Key('thread_unread_dot_${thread.threadId}'),
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: c.success,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                      const SizedBox(width: 7),
                    ],
                    Expanded(
                      child: spans != null
                          ? Text.rich(
                              TextSpan(children: spans),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            )
                          : Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: titleStyle,
                            ),
                    ),
                    const SizedBox(width: 8),
                    ThreadStatusPill(status: effectiveStatus, strings: strings),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          if (showWorkspaceTag) ...[
                            Icon(
                              isWorktree
                                  ? Icons.account_tree_outlined
                                  : Icons.folder_outlined,
                              size: 12,
                              color: c.foregroundSubtlest,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                wsLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest),
                              ),
                            ),
                            Text(' · ',
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest)),
                          ],
                          if (showConnectorTag &&
                              (thread.connectorName?.isNotEmpty == true ||
                                  thread.connectorId?.isNotEmpty == true)) ...[
                            Container(
                              key: Key('thread_connector_tag_${thread.threadId}'),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 5, vertical: 1),
                              decoration: BoxDecoration(
                                color: c.surface,
                                borderRadius:
                                    BorderRadius.circular(AppRadius.pill),
                                border: Border.all(color: c.borderFaint),
                              ),
                              child: Text(
                                thread.connectorName ?? thread.connectorId!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.foregroundSubtle,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Flexible(
                            child: Text(
                              _displayEngineLabel(thread),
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
                        style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtlest),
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
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: c.warning.withValues(alpha: AppAlpha.faint),
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(
                                color:
                                    c.warning.withValues(alpha: AppAlpha.mid)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.edit_note_outlined,
                                  size: 12, color: c.warning),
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
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color:
                                c.brandAccent.withValues(alpha: AppAlpha.faint),
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(
                                color: c.brandAccent
                                    .withValues(alpha: AppAlpha.mid)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.schedule_send_outlined,
                                  size: 11, color: c.brandAccentBright),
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

class _CompletionAlertBanner extends StatelessWidget {
  const _CompletionAlertBanner({
    required this.alert,
    required this.strings,
    required this.onDismiss,
    this.onOpen,
  });

  final ThreadCompletionAlert alert;
  final KiteonStrings strings;
  final VoidCallback onDismiss;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final primaryText = alert.isActiveThread
        ? strings.completionAlertActiveTurn
        : strings.completionAlertTitle(alert.threadTitle);
    final subtitleText =
        alert.isActiveThread ? null : alert.workspaceTitle;

    return Semantics(
      liveRegion: true,
      label: primaryText,
      child: Container(
        key: const Key('completion_alert_banner'),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: c.success.withValues(alpha: AppAlpha.mid)),
          boxShadow: context.shadows.md,
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.card),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onOpen,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
              child: Row(
                children: [
                  Container(
                    width: 26,
                    height: 26,
                    decoration: BoxDecoration(
                      color: c.success.withValues(alpha: AppAlpha.light),
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      Icons.check_circle_outline,
                      size: 16,
                      color: c.success,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          primaryText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiSm,
                            fontWeight: FontWeight.w600,
                            color: c.foreground,
                          ),
                        ),
                        if (subtitleText != null &&
                            subtitleText.isNotEmpty) ...[
                          const SizedBox(height: 1),
                          Text(
                            subtitleText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtle,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (onOpen != null) ...[
                    const SizedBox(width: 6),
                    TextButton(
                      key: const Key('completion_alert_open_btn'),
                      style: TextButton.styleFrom(
                        foregroundColor: c.success,
                        backgroundColor:
                            c.success.withValues(alpha: AppAlpha.faint),
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        minimumSize: const Size(0, 30),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                      ),
                      onPressed: onOpen,
                      child: Text(
                        strings.completionAlertOpenAction,
                        maxLines: 1,
                        softWrap: false,
                        style: const TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                  IconButton(
                    key: const Key('completion_alert_dismiss_btn'),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 28, minHeight: 28),
                    tooltip: strings.close,
                    icon: Icon(Icons.close,
                        size: 16, color: c.foregroundSubtle),
                    onPressed: onDismiss,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RenameThreadDialog extends StatefulWidget {
  const _RenameThreadDialog(
      {required this.initialTitle, required this.strings});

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
    if (text.isEmpty ||
        text.length > 160 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(text)) {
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
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s.cancel)),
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
    this.lockedWorkspace,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final List<String> recentWorkspaces;
  final WorkspaceDescriptor? lockedWorkspace;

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
    if (widget.lockedWorkspace != null) {
      _cwdController.text = widget.lockedWorkspace!.cwd;
    }
    final allEngines = widget.controller.availableEngines;
    final lockedConnectorId = widget.lockedWorkspace?.connectorId;
    final engines = (lockedConnectorId != null && lockedConnectorId.isNotEmpty)
        ? allEngines
            .where((e) => e.connectorId == lockedConnectorId)
            .toList(growable: false)
        : allEngines;
    if (engines.isNotEmpty) {
      final preferredDefault = widget.controller.defaultEngineId;
      _selectedEngineId = (preferredDefault != null &&
              engines.any((e) => e.id == preferredDefault))
          ? preferredDefault
          : (engines.where((e) => e.isDefault).firstOrNull?.id ??
              engines.first.id);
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
    if (chosen != null &&
        (eng.models.isEmpty || eng.models.any((m) => m.value == chosen))) {
      return chosen;
    }
    return eng.preferredModelId;
  }

  Future<void> _refreshModelsFor(String engineId) async {
    if (_refreshingModels) return;
    setState(() => _refreshingModels = true);
    try {
      await widget.controller
          .probeEngineModels(engineId: engineId, force: true);
      if (!mounted) return;
      final refreshed = widget.controller.availableEngines
          .where((e) => e.id == engineId)
          .firstOrNull;
      if (refreshed != null) {
        final cur = _selectedModelByEngine[engineId];
        if (cur == null ||
            (refreshed.models.isNotEmpty &&
                !refreshed.models.any((m) => m.value == cur))) {
          _selectedModelByEngine[engineId] = refreshed.preferredModelId;
        }
      }
    } finally {
      if (mounted) setState(() => _refreshingModels = false);
    }
  }

  void _submit() {
    final locked = widget.lockedWorkspace;
    final allEngines = widget.controller.availableEngines;
    final lockedConnectorId = locked?.connectorId;
    final engines = (lockedConnectorId != null && lockedConnectorId.isNotEmpty)
        ? allEngines
            .where((e) => e.connectorId == lockedConnectorId)
            .toList(growable: false)
        : allEngines;
    final activeEng = _resolveActiveEngine(engines);
    Navigator.pop<
        ({String cwd, String? engineId, String? modelId, String? workspaceId})>(
      context,
      (
        cwd: locked != null ? locked.cwd : _cwdController.text.trim(),
        engineId: activeEng?.id ?? _selectedEngineId,
        modelId: _effectiveModelFor(activeEng),
        workspaceId: locked?.workspaceId,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;
    final locked = widget.lockedWorkspace;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final allEngines = widget.controller.availableEngines;
        final lockedConnectorId = locked?.connectorId;
        final engines = (lockedConnectorId != null &&
                lockedConnectorId.isNotEmpty)
            ? allEngines
                .where((e) => e.connectorId == lockedConnectorId)
                .toList(growable: false)
            : allEngines;
        final isMultiConnector = widget.controller.isMultiConnector;
        final activeEng = _resolveActiveEngine(engines);
        final effectiveModelId = _effectiveModelFor(activeEng);
        final dialogWidth = math.min(
            480.0, math.max(240.0, MediaQuery.sizeOf(context).width - 80.0));
        final activeModels = activeEng?.models ?? const <ConfigOptionValue>[];
        final showModelFilter = activeModels.length > 8;
        final filterNeedle =
            showModelFilter ? _modelFilter.trim().toLowerCase() : '';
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
          title: Text(locked != null ? s.newTabAction : s.newThread),
          content: SizedBox(
            width: dialogWidth,
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (locked != null)
                    Container(
                      key: const Key('locked_workspace_banner'),
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(color: c.border),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            locked.isWorktree
                                ? Icons.account_tree_outlined
                                : Icons.folder_outlined,
                            size: 16,
                            color: c.foregroundSubtle,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  locked.projectName != null &&
                                          locked.projectName!.isNotEmpty
                                      ? '${locked.projectName} / ${locked.title}'
                                      : locked.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600,
                                    color: c.foreground,
                                  ),
                                ),
                                Text(
                                  locked.cwd,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest,
                                    fontFamily: 'monospace',
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    )
                  else ...[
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
                          for (var i = 0;
                              i < widget.recentWorkspaces.length;
                              i++)
                            Tooltip(
                              message: widget.recentWorkspaces[i],
                              child: ActionChip(
                                key: Key('recent_ws_chip_$i'),
                                visualDensity: VisualDensity.compact,
                                avatar: Icon(Icons.folder_outlined,
                                    size: 14, color: c.foregroundSubtle),
                                label: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 160),
                                  child: Text(
                                    workspaceLabelForCwd(
                                      widget.recentWorkspaces[i],
                                      fallback: widget.recentWorkspaces[i],
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        const TextStyle(fontSize: AppType.uiXs),
                                  ),
                                ),
                                onPressed: () {
                                  final ws = widget.recentWorkspaces[i];
                                  _cwdController.value = TextEditingValue(
                                    text: ws,
                                    selection: TextSelection.collapsed(
                                        offset: ws.length),
                                  );
                                },
                              ),
                            ),
                        ],
                      ),
                    ],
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
                              isMultiConnector &&
                                      (eng.connectorName?.isNotEmpty == true ||
                                          eng.connectorId?.isNotEmpty == true)
                                  ? '${eng.name} · ${eng.connectorName ?? eng.connectorId}'
                                  : (eng.isDefault
                                      ? '${eng.id} (${s.defaultEngineTag})'
                                      : eng.id),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontFamily: 'monospace',
                                fontWeight: selected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                          selected: selected,
                          onSelected: (_) {
                            _modelFilterController.clear();
                            setState(() {
                              _selectedEngineId = eng.id;
                              _modelFilter = '';
                              _selectedModelByEngine.putIfAbsent(
                                  eng.id, () => eng.preferredModelId);
                            });
                          },
                        );
                      }).toList(growable: false),
                    ),
                  ],
                  if (activeEng != null &&
                      (activeEng.verificationTier != null ||
                          activeEng.capabilities?.supportsImages == false)) ...[
                    SizedBox(height: engines.length >= 2 ? 6 : 10),
                    Text(
                      [
                        if (activeEng.verificationTier != null)
                          s.verificationTierLabel(activeEng.verificationTier!),
                        if (activeEng.capabilities?.supportsImages == false)
                          s.engineTextOnlyTag,
                      ].join(' · '),
                      key: const Key('new_thread_engine_meta_hint'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: c.foregroundSubtlest,
                      ),
                    ),
                  ],
                  if (activeEng != null &&
                      (activeModels.isNotEmpty || engines.length >= 2)) ...[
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
                                    child: CircularProgressIndicator(
                                        strokeWidth: 1.5,
                                        color: c.brandAccentBright),
                                  )
                                : IconButton(
                                    key: const Key(
                                        'new_thread_refresh_models_btn'),
                                    padding: EdgeInsets.zero,
                                    visualDensity: VisualDensity.compact,
                                    tooltip: s.refreshModelsTooltip,
                                    icon: Icon(Icons.refresh,
                                        size: 15, color: c.foregroundSubtle),
                                    onPressed: () => unawaited(
                                        _refreshModelsFor(activeEng.id)),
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
                          prefixIcon: Icon(Icons.search,
                              size: 16, color: c.foregroundSubtlest),
                          prefixIconConstraints:
                              const BoxConstraints(minWidth: 32, minHeight: 32),
                          suffixIcon: _modelFilter.isNotEmpty
                              ? IconButton(
                                  padding: EdgeInsets.zero,
                                  visualDensity: VisualDensity.compact,
                                  tooltip: s.close,
                                  icon: Icon(Icons.close,
                                      size: 15, color: c.foregroundSubtlest),
                                  onPressed: () {
                                    _modelFilterController.clear();
                                    setState(() => _modelFilter = '');
                                  },
                                )
                              : null,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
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
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtlest),
                              ),
                            )
                          : ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 180),
                              child: SingleChildScrollView(
                                child: Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: filteredModels.map((m) {
                                    final selected =
                                        effectiveModelId == m.value;
                                    final isLast =
                                        activeEng.lastModelId == m.value;
                                    return ChoiceChip(
                                      key: Key('new_thread_model_${m.value}'),
                                      visualDensity: VisualDensity.compact,
                                      label: ConstrainedBox(
                                        constraints:
                                            const BoxConstraints(maxWidth: 220),
                                        child: Text(
                                          isLast
                                              ? '${m.name} · ${s.lastUsedModelTag}'
                                              : m.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            fontWeight: selected
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                      selected: selected,
                                      onSelected: (_) {
                                        setState(() => _selectedModelByEngine[
                                            activeEng.id] = m.value);
                                      },
                                    );
                                  }).toList(growable: false),
                                ),
                              ),
                            )
                    else
                      Text(
                        s.engineDefaultModelFallback,
                        style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtlest),
                      ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context), child: Text(s.cancel)),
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
