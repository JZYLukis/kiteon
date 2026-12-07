import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'motion.dart';
import 'workspace_tab_dropdown.dart';

/// Standard single-pane conversation header bar with optional back navigation,
/// inline workspace tabs / trigger, restore-grid button, search, diff, engine
/// handoff, and overflow actions.
class ConversationHeaderBar extends StatelessWidget {
  const ConversationHeaderBar({
    super.key,
    required this.controller,
    required this.strings,
    required this.showBackButton,
    required this.isNarrowHeader,
    required this.headerTitle,
    required this.headerSubtitle,
    required this.cleanHostLabel,
    required this.displayThreadEngineId,
    required this.activeWorkspace,
    required this.workspaceTabs,
    required this.useInlineWorkspaceTabs,
    required this.isEmptyWorkspaceMode,
    required this.thread,
    required this.timeline,
    required this.isCachedPreview,
    required this.isRunning,
    required this.hasPerms,
    required this.tabDropdownOpen,
    required this.searchOpen,
    required this.showRestoreGridButton,
    required this.allDiffs,
    this.onToggleMaximize,
    required this.onToggleTabDropdown,
    required this.onSelectWorkspaceTab,
    this.onCreateTabInWorkspace,
    required this.onToggleSearch,
    required this.onOpenFullDiff,
    required this.onOpenEngineHandoff,
    this.onRenameThread,
    this.onDeleteThread,
    this.onRenameWorkspace,
    this.onArchiveWorkspace,
    required this.onShowNotice,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final bool showBackButton;
  final bool isNarrowHeader;
  final String headerTitle;
  final String headerSubtitle;
  final String cleanHostLabel;
  final String displayThreadEngineId;
  final WorkspaceDescriptor? activeWorkspace;
  final List<ThreadSummary> workspaceTabs;
  final bool useInlineWorkspaceTabs;
  final bool isEmptyWorkspaceMode;
  final ThreadSummary? thread;
  final ThreadTimelineState? timeline;
  final bool isCachedPreview;
  final bool isRunning;
  final bool hasPerms;
  final bool tabDropdownOpen;
  final bool searchOpen;
  final bool showRestoreGridButton;
  final List<DiffContent> allDiffs;
  final VoidCallback? onToggleMaximize;
  final VoidCallback onToggleTabDropdown;
  final ValueChanged<String> onSelectWorkspaceTab;
  final ValueChanged<WorkspaceDescriptor>? onCreateTabInWorkspace;
  final VoidCallback onToggleSearch;
  final VoidCallback onOpenFullDiff;
  final ValueChanged<ThreadSummary> onOpenEngineHandoff;
  final ValueChanged<ThreadSummary>? onRenameThread;
  final ValueChanged<ThreadSummary>? onDeleteThread;
  final ValueChanged<WorkspaceDescriptor>? onRenameWorkspace;
  final ValueChanged<WorkspaceDescriptor>? onArchiveWorkspace;
  final ValueChanged<String> onShowNotice;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ctrl = controller;
    final s = strings;
    final ws = activeWorkspace;
    final currentThread = thread;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.header,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 52),
        child: Padding(
          padding: EdgeInsets.symmetric(
              horizontal: isNarrowHeader ? 6 : 10, vertical: 6),
          child: Row(
            children: [
              if (showBackButton)
                IconButton(
                  key: const Key('back_to_threads_btn'),
                  visualDensity: VisualDensity.compact,
                  constraints: BoxConstraints(
                    minWidth: isNarrowHeader ? 34 : 36,
                    minHeight: 36,
                  ),
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.arrow_back, size: 19),
                  tooltip: s.backToThreads,
                  onPressed: () => ctrl.selectThread(null),
                ),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(left: showBackButton ? 2 : 4),
                  child: ws != null
                      ? (useInlineWorkspaceTabs
                          ? WorkspaceInlineTabBar(
                              workspace: ws,
                              tabs: workspaceTabs,
                              activeThreadId: currentThread?.threadId,
                              expanded: tabDropdownOpen,
                              isCachedPreview: isCachedPreview,
                              canMutate: ctrl.isConnected && !ctrl.isBusy,
                              strings: s,
                              unreadThreadIds: ctrl.unreadThreadIds,
                              onToggleDropdown: onToggleTabDropdown,
                              onSelectTab: onSelectWorkspaceTab,
                              onCreateTab: onCreateTabInWorkspace != null
                                  ? () => onCreateTabInWorkspace!(ws)
                                  : null,
                            )
                          : WorkspaceHeaderTrigger(
                              title: headerTitle,
                              workspace: ws,
                              tabs: workspaceTabs,
                              activeThreadId: currentThread?.threadId,
                              expanded: tabDropdownOpen,
                              isCachedPreview: isCachedPreview,
                              isCurrentRunning: isRunning,
                              showRunningPulse: ctrl.isConnected &&
                                  isRunning &&
                                  !hasPerms &&
                                  timeline != null &&
                                  !isCachedPreview,
                              engineId: displayThreadEngineId.isNotEmpty
                                  ? displayThreadEngineId
                                  : null,
                              unreadThreadIds: ctrl.unreadThreadIds,
                              strings: s,
                              onTap: onToggleTabDropdown,
                            ))
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              headerTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: AppType.uiBase,
                              ),
                            ),
                            if (isCachedPreview || headerSubtitle.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 1),
                                child: Row(
                                  children: [
                                    if (ctrl.isConnected &&
                                        isRunning &&
                                        !hasPerms &&
                                        timeline != null &&
                                        !isCachedPreview) ...[
                                      RunningPulseDot(
                                        key: const Key('header_running_pulse'),
                                        color: c.running,
                                        size: 8,
                                      ),
                                      const SizedBox(width: 5),
                                    ] else if (cleanHostLabel.isNotEmpty &&
                                        !isCachedPreview) ...[
                                      Icon(
                                        Icons.computer,
                                        size: 11,
                                        color: c.foregroundSubtlest,
                                      ),
                                      const SizedBox(width: 4),
                                    ],
                                    Expanded(
                                      child: Text(
                                        isCachedPreview
                                            ? s.cachedPreviewBadge
                                            : headerSubtitle,
                                        key: isCachedPreview
                                            ? const Key('cached_preview_badge')
                                            : null,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: AppType.uiXs,
                                          color: c.foregroundSubtlest,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                ),
              ),
              if (showRestoreGridButton && onToggleMaximize != null)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: OutlinedButton.icon(
                    key: const Key('pane_restore_grid_btn'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      minimumSize: const Size(0, 28),
                      foregroundColor: c.brandAccent,
                      side: BorderSide(
                          color: c.brandAccent.withValues(alpha: 0.5)),
                    ),
                    onPressed: onToggleMaximize,
                    icon: const Icon(Icons.close_fullscreen, size: 14),
                    label: Text(
                      s.multiPaneRestoreGridAction,
                      style: const TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              if (!isEmptyWorkspaceMode)
                IconButton(
                  key: const Key('toggle_search_btn'),
                  visualDensity: VisualDensity.compact,
                  constraints: BoxConstraints(
                    minWidth: isNarrowHeader ? 34 : 36,
                    minHeight: 36,
                  ),
                  padding: EdgeInsets.zero,
                  tooltip: s.searchInThread,
                  icon: Icon(
                    Icons.search,
                    size: 19,
                    color:
                        searchOpen ? c.brandAccentBright : c.foregroundSubtle,
                  ),
                  onPressed: onToggleSearch,
                ),
              if (!isEmptyWorkspaceMode && allDiffs.isNotEmpty)
                IconButton(
                  key: const Key('open_thread_diffs_btn'),
                  visualDensity: VisualDensity.compact,
                  constraints: BoxConstraints(
                    minWidth: isNarrowHeader ? 34 : 36,
                    minHeight: 36,
                  ),
                  padding: EdgeInsets.zero,
                  tooltip: s.fullDiffTitle,
                  icon: Icon(Icons.difference_outlined,
                      size: 19, color: c.foregroundSubtle),
                  onPressed: onOpenFullDiff,
                ),
              if (currentThread != null &&
                  ctrl.supportsCrossEngineHandoffFor(currentThread) &&
                  ctrl.enginesForThread(currentThread).length >= 2)
                IconButton(
                  key: const Key('engine_picker_btn'),
                  visualDensity: VisualDensity.compact,
                  constraints: BoxConstraints(
                    minWidth: isNarrowHeader ? 34 : 36,
                    minHeight: 36,
                  ),
                  padding: EdgeInsets.zero,
                  tooltip: s.switchEngineTitle,
                  icon: ctrl.isSwitchingEngine
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            color: c.brandAccentBright,
                          ),
                        )
                      : Icon(
                          Icons.swap_horiz,
                          size: 19,
                          color: ctrl.isConnected && !isRunning
                              ? c.foregroundSubtle
                              : c.foregroundSubtlest,
                        ),
                  onPressed: (!ctrl.isConnected || ctrl.isSwitchingEngine)
                      ? null
                      : () {
                          if (isRunning) {
                            onShowNotice(s.engineBusyHint);
                            return;
                          }
                          onOpenEngineHandoff(currentThread);
                        },
                ),
              if (currentThread != null)
                PopupMenuButton<String>(
                  key: const Key('conversation_more_menu'),
                  tooltip: s.moreActionsTooltip,
                  padding: EdgeInsets.zero,
                  icon:
                      Icon(Icons.more_vert, size: 19, color: c.foregroundSubtle),
                  onSelected: (action) {
                    if (action == 'rename') {
                      onRenameThread?.call(currentThread);
                    } else if (action == 'copy_id') {
                      unawaited(Clipboard.setData(
                              ClipboardData(text: currentThread.threadId))
                          .catchError((Object _) {}));
                      onShowNotice(s.threadIdCopied);
                    } else if (action == 'delete') {
                      onDeleteThread?.call(currentThread);
                    }
                  },
                  itemBuilder: (menuCtx) {
                    final mc = menuCtx.colors;
                    final canMutate = ctrl.isConnected && !ctrl.isBusy;
                    return [
                      if (onRenameThread != null)
                        PopupMenuItem<String>(
                          value: 'rename',
                          enabled: canMutate,
                          child: Row(
                            children: [
                              const Icon(Icons.edit_outlined, size: 17),
                              const SizedBox(width: 10),
                              Text(s.renameThreadAction),
                            ],
                          ),
                        ),
                      PopupMenuItem<String>(
                        value: 'copy_id',
                        child: Row(
                          children: [
                            const Icon(Icons.copy_outlined, size: 17),
                            const SizedBox(width: 10),
                            Text(s.copyThreadIdAction),
                          ],
                        ),
                      ),
                      if (onDeleteThread != null)
                        PopupMenuItem<String>(
                          value: 'delete',
                          enabled: canMutate,
                          child: Row(
                            children: [
                              Icon(
                                ctrl.usesArchiveDeleteSemantics
                                    ? Icons.archive_outlined
                                    : Icons.delete_outline,
                                size: 17,
                                color: canMutate
                                    ? (ctrl.usesArchiveDeleteSemantics
                                        ? mc.foregroundSubtle
                                        : mc.destructive)
                                    : mc.foregroundSubtlest,
                              ),
                              const SizedBox(width: 10),
                              Text(
                                ctrl.usesArchiveDeleteSemantics
                                    ? s.archiveThreadAction
                                    : s.deleteThreadAction,
                                style: TextStyle(
                                  color: canMutate
                                      ? (ctrl.usesArchiveDeleteSemantics
                                          ? mc.foreground
                                          : mc.destructive)
                                      : mc.foregroundSubtlest,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ];
                  },
                )
              else if (isEmptyWorkspaceMode && ws != null)
                PopupMenuButton<String>(
                  key: const Key('empty_workspace_more_menu'),
                  tooltip: s.moreActionsTooltip,
                  padding: EdgeInsets.zero,
                  icon:
                      Icon(Icons.more_vert, size: 19, color: c.foregroundSubtle),
                  onSelected: (action) {
                    if (action == 'new_tab') {
                      onCreateTabInWorkspace?.call(ws);
                    } else if (action == 'rename') {
                      onRenameWorkspace?.call(ws);
                    } else if (action == 'copy_path') {
                      unawaited(Clipboard.setData(ClipboardData(text: ws.cwd))
                          .catchError((Object _) {}));
                      onShowNotice(s.workspacePathCopied);
                    } else if (action == 'archive') {
                      onArchiveWorkspace?.call(ws);
                    }
                  },
                  itemBuilder: (menuCtx) {
                    final mc = menuCtx.colors;
                    final canMutate = ctrl.isConnected && !ctrl.isBusy;
                    return [
                      if (onCreateTabInWorkspace != null)
                        PopupMenuItem<String>(
                          value: 'new_tab',
                          enabled: canMutate,
                          child: Row(
                            children: [
                              const Icon(Icons.add_comment_outlined, size: 17),
                              const SizedBox(width: 10),
                              Text(s.newTabAction),
                            ],
                          ),
                        ),
                      if (onRenameWorkspace != null)
                        PopupMenuItem<String>(
                          value: 'rename',
                          enabled: canMutate,
                          child: Row(
                            children: [
                              const Icon(Icons.drive_file_rename_outline,
                                  size: 17),
                              const SizedBox(width: 10),
                              Text(s.renameWorkspaceAction),
                            ],
                          ),
                        ),
                      PopupMenuItem<String>(
                        value: 'copy_path',
                        child: Row(
                          children: [
                            const Icon(Icons.copy_outlined, size: 17),
                            const SizedBox(width: 10),
                            Text(s.copyWorkspacePathAction),
                          ],
                        ),
                      ),
                      if (onArchiveWorkspace != null)
                        PopupMenuItem<String>(
                          value: 'archive',
                          enabled: canMutate,
                          child: Row(
                            children: [
                              Icon(
                                Icons.archive_outlined,
                                size: 17,
                                color: canMutate
                                    ? mc.destructive
                                    : mc.foregroundSubtlest,
                              ),
                              const SizedBox(width: 10),
                              Text(
                                s.archiveWorkspaceAction,
                                style: TextStyle(
                                  color: canMutate
                                      ? mc.destructive
                                      : mc.foregroundSubtlest,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ];
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Compact cell header rendered for each pane inside [MultiPaneCockpitWorkspace].
class CompactMultiPaneHeader extends StatelessWidget {
  const CompactMultiPaneHeader({
    super.key,
    required this.paneIndex,
    required this.focused,
    required this.strings,
    required this.headerTitle,
    required this.isRunning,
    required this.isWaitingPerm,
    required this.isError,
    required this.hasDiffs,
    this.onSwapThread,
    required this.onOpenFullDiff,
    this.onToggleMaximize,
    this.onClosePane,
  });

  final int paneIndex;
  final bool focused;
  final KiteonStrings strings;
  final String headerTitle;
  final bool isRunning;
  final bool isWaitingPerm;
  final bool isError;
  final bool hasDiffs;
  final VoidCallback? onSwapThread;
  final VoidCallback onOpenFullDiff;
  final VoidCallback? onToggleMaximize;
  final VoidCallback? onClosePane;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = strings;
    final idx = paneIndex;
    return DecoratedBox(
      key: Key('multi_pane_cell_header_$idx'),
      decoration: BoxDecoration(
        color: focused
            ? c.brandAccent.withValues(alpha: AppAlpha.faint)
            : c.header,
        border: Border(
          bottom: BorderSide(
            color: focused
                ? c.brandAccent.withValues(alpha: 0.45)
                : c.border,
          ),
        ),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 36),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          child: Row(
            children: [
              Container(
                width: 18,
                height: 18,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: focused ? c.brandAccent : c.surface,
                  borderRadius: BorderRadius.circular(4),
                  border: focused ? null : Border.all(color: c.border),
                ),
                child: Text(
                  '${idx + 1}',
                  textScaler: const TextScaler.linear(1.0),
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: focused ? c.onBrandAccent : c.foregroundSubtle,
                  ),
                ),
              ),
              const SizedBox(width: 5),
              if (isWaitingPerm) ...[
                Icon(Icons.front_hand_outlined,
                    size: 13, color: c.interactionAskForeground),
                const SizedBox(width: 4),
              ] else if (isRunning) ...[
                RunningPulseDot(color: c.running, size: 7),
                const SizedBox(width: 4),
              ] else if (isError) ...[
                Icon(Icons.error_outline, size: 13, color: c.destructive),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(4),
                  onTap: focused ? onSwapThread : null,
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
                    child: Text(
                      headerTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textScaler: MediaQuery.textScalerOf(context)
                          .clamp(maxScaleFactor: 1.35),
                      style: TextStyle(
                        fontSize: AppType.uiSm,
                        fontWeight: focused ? FontWeight.w700 : FontWeight.w600,
                        color: c.foreground,
                      ),
                    ),
                  ),
                ),
              ),
              if (onSwapThread != null)
                IconButton(
                  key: Key('pane_swap_btn_$idx'),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(36, 36),
                  ),
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  tooltip: s.multiPaneSwapThreadTooltip,
                  icon: Icon(
                    Icons.unfold_more,
                    size: 16,
                    color: c.foregroundSubtle,
                  ),
                  onPressed: onSwapThread,
                ),
              if (hasDiffs)
                IconButton(
                  key: Key('pane_diff_btn_$idx'),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(36, 36),
                  ),
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  tooltip: s.fullDiffTitle,
                  icon: Icon(Icons.difference_outlined,
                      size: 16, color: c.foregroundSubtle),
                  onPressed: onOpenFullDiff,
                ),
              if (onToggleMaximize != null)
                IconButton(
                  key: Key('pane_maximize_btn_$idx'),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(36, 36),
                  ),
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  tooltip: s.multiPaneMaximizeTooltip,
                  icon: Icon(Icons.open_in_full,
                      size: 15, color: c.foregroundSubtle),
                  onPressed: onToggleMaximize,
                ),
              if (onClosePane != null) ...[
                if (onToggleMaximize != null)
                  Container(
                    width: 1,
                    height: 14,
                    margin: const EdgeInsets.symmetric(horizontal: 4),
                    color: c.border,
                  ),
                IconButton(
                  key: Key('pane_close_btn_$idx'),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(36, 36),
                  ),
                  constraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  tooltip: s.multiPaneClosePaneTooltip,
                  icon: Icon(Icons.close, size: 16, color: c.foregroundSubtlest),
                  onPressed: onClosePane,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
