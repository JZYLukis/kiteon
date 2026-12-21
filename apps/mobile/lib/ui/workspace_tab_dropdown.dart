import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import 'motion.dart';
import 'task_home_model.dart';
import 'wide_layout_widgets.dart';

/// Compact, default-collapsed header trigger rendered inside [ConversationPane]'s
/// existing 52dp top bar when the active conversation belongs to a workspace.
///
/// Displays the active tab title, workspace context, tab count + expand chevron,
/// and a quiet alert indicator if any *sibling* tab is waiting for permission or running.
class WorkspaceHeaderTrigger extends StatelessWidget {
  const WorkspaceHeaderTrigger({
    super.key,
    required this.title,
    required this.workspace,
    required this.tabs,
    required this.activeThreadId,
    required this.expanded,
    required this.isCachedPreview,
    required this.isCurrentRunning,
    required this.showRunningPulse,
    required this.engineId,
    required this.strings,
    required this.onTap,
    this.unreadThreadIds = const {},
    this.compactEngine = false,
  });

  final String title;
  final WorkspaceDescriptor workspace;
  final List<ThreadSummary> tabs;
  final String? activeThreadId;
  final bool expanded;
  final bool isCachedPreview;
  final bool isCurrentRunning;
  final bool showRunningPulse;
  final String? engineId;
  final KiteonStrings strings;
  final VoidCallback onTap;
  final Set<String> unreadThreadIds;
  final bool compactEngine;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final siblingWaiting = tabs.any(
      (t) => t.threadId != activeThreadId && t.status == 'waiting_permission',
    );
    final siblingRunning = !siblingWaiting &&
        tabs.any((t) => t.threadId != activeThreadId && t.status == 'running');
    final siblingUnread = !siblingWaiting &&
        !siblingRunning &&
        tabs.any(
          (t) =>
              t.threadId != activeThreadId &&
              t.status == 'idle' &&
              unreadThreadIds.contains(t.threadId),
        );

    final branch = workspace.branch?.trim();
    final showBranch = branch != null && branch.isNotEmpty && branch != workspace.title;
    final projectName = workspace.projectName?.trim();
    final wsSubtitleParts = activeThreadId == null
        ? <String>[
            if (projectName != null && projectName.isNotEmpty && projectName != workspace.title)
              projectName,
            if (showBranch) branch,
            if ((projectName == null || projectName.isEmpty || projectName == workspace.title) &&
                !showBranch)
              workspace.cwd,
          ]
        : <String>[
            workspace.title,
            if (showBranch) branch,
            if (!compactEngine && engineId != null && engineId!.isNotEmpty)
              engineId!,
          ];
    final subtitleText = isCachedPreview
        ? strings.cachedPreviewBadge
        : wsSubtitleParts.join(' · ');

    return Semantics(
      button: true,
      expanded: expanded,
      label: '${strings.toggleTabSwitcherTooltip}: $title',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const Key('workspace_tab_dropdown_trigger'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: AppType.uiBase,
                        ),
                      ),
                    ),
                    const SizedBox(width: 5),
                    Container(
                      key: const Key('workspace_tab_count_pill'),
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: expanded
                            ? c.brandAccent.withValues(alpha: AppAlpha.light)
                            : c.surface,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                        border: Border.all(
                          color: expanded
                              ? c.brandAccent.withValues(alpha: AppAlpha.mid)
                              : c.border,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (siblingWaiting) ...[
                            Icon(
                              Icons.front_hand_outlined,
                              key: const Key('sibling_tab_waiting_indicator'),
                              size: 10,
                              color: c.interactionAskForeground,
                            ),
                            const SizedBox(width: 3),
                          ] else if (siblingRunning) ...[
                            Container(
                              key: const Key('sibling_tab_running_indicator'),
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: c.running,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 3),
                          ] else if (siblingUnread) ...[
                            Container(
                              key: const Key('sibling_tab_unread_indicator'),
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: c.success,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 3),
                          ],
                          Text(
                            '${tabs.length}',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: expanded ? c.brandAccentBright : c.foregroundSubtle,
                            ),
                          ),
                          Icon(
                            expanded ? Icons.expand_less : Icons.expand_more,
                            size: 13,
                            color: expanded ? c.brandAccentBright : c.foregroundSubtle,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (subtitleText.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Row(
                      children: [
                        if (showRunningPulse) ...[
                          RunningPulseDot(
                            key: const Key('header_running_pulse'),
                            color: c.running,
                            size: 8,
                          ),
                          const SizedBox(width: 5),
                        ] else if (!isCachedPreview) ...[
                          Icon(
                            workspace.isWorktree
                                ? Icons.account_tree_outlined
                                : Icons.folder_outlined,
                            size: 11,
                            color: c.foregroundSubtlest,
                          ),
                          const SizedBox(width: 4),
                        ],
                        Expanded(
                          child: Text(
                            subtitleText,
                            key: isCachedPreview ? const Key('cached_preview_badge') : null,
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
      ),
    );
  }
}

/// Inline collapsible Tab Switcher drop-down panel overlaid directly below the
/// conversation header. Tapping any tab switches immediately and collapses;
/// tapping the scrim below also collapses without disturbing the timeline.
class WorkspaceTabDropdownPanel extends StatelessWidget {
  const WorkspaceTabDropdownPanel({
    super.key,
    required this.workspace,
    required this.tabs,
    required this.activeThreadId,
    required this.maxHeight,
    required this.canMutate,
    required this.strings,
    required this.onSelectTab,
    required this.onCreateTab,
    required this.onDismiss,
    this.onRenameTab,
    this.onDeleteTab,
    this.useArchiveSemantics = false,
    this.onRenameWorkspace,
    this.onArchiveWorkspace,
    this.unreadThreadIds = const {},
    this.now,
  });

  final WorkspaceDescriptor workspace;
  final List<ThreadSummary> tabs;
  final String? activeThreadId;
  final double maxHeight;
  final bool canMutate;
  final KiteonStrings strings;
  final ValueChanged<String> onSelectTab;
  final VoidCallback onCreateTab;
  final VoidCallback onDismiss;
  final ValueChanged<ThreadSummary>? onRenameTab;
  final ValueChanged<ThreadSummary>? onDeleteTab;
  final bool useArchiveSemantics;
  final VoidCallback? onRenameWorkspace;
  final VoidCallback? onArchiveWorkspace;
  final Set<String> unreadThreadIds;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final boundedMax = math.max(0.0, maxHeight);
    final compactScrollMode = boundedMax < 176.0;
    final branch = workspace.branch?.trim();

    Widget buildHeaderBar() => Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 6),
          child: Row(
            children: [
              Icon(
                workspace.isWorktree ? Icons.account_tree_outlined : Icons.folder_outlined,
                size: 15,
                color: c.foregroundSubtle,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      workspace.projectName != null && workspace.projectName!.isNotEmpty
                          ? '${workspace.projectName} / ${workspace.title}'
                          : workspace.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w600,
                        color: c.foreground,
                      ),
                    ),
                    if (branch != null && branch.isNotEmpty)
                      Text(
                        branch,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          color: c.foregroundSubtlest,
                          fontFamily: 'monospace',
                        ),
                      ),
                  ],
                ),
              ),
              if (onRenameWorkspace != null)
                IconButton(
                  key: const Key('dropdown_rename_workspace_btn'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  padding: EdgeInsets.zero,
                  tooltip: strings.renameWorkspaceAction,
                  icon: Icon(
                    Icons.drive_file_rename_outline,
                    size: 16,
                    color: canMutate ? c.foregroundSubtle : c.foregroundSubtlest,
                  ),
                  onPressed: canMutate ? onRenameWorkspace : null,
                ),
              if (onArchiveWorkspace != null && !workspace.isAssistant)
                IconButton(
                  key: const Key('dropdown_archive_workspace_btn'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  padding: EdgeInsets.zero,
                  tooltip: strings.archiveWorkspaceAction,
                  icon: Icon(
                    Icons.archive_outlined,
                    size: 16,
                    color: canMutate ? c.destructive : c.foregroundSubtlest,
                  ),
                  onPressed: canMutate ? onArchiveWorkspace : null,
                ),
            ],
          ),
        );

    Widget buildTabRow(ThreadSummary tab) {
      final isActive = tab.threadId == activeThreadId;
      final isRunning = tab.status == 'running';
      final isWaiting = tab.status == 'waiting_permission';
      final isUnread =
          tab.status == 'idle' && unreadThreadIds.contains(tab.threadId);
      final relTime = formatRelativeTime(tab.updatedAt, strings, now: now);
      final title = threadDisplayTitle(tab, fallback: strings.otherWorkspace);
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 1.5),
        child: Semantics(
          selected: isActive,
          button: true,
          label: isUnread ? '$title · ${strings.unreadBadgeLabel}' : title,
          child: Material(
            color: isActive ? c.selected : Colors.transparent,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            child: InkWell(
              key: Key('workspace_tab_item_${tab.threadId}'),
              borderRadius: BorderRadius.circular(AppRadius.sm),
              onTap: () => onSelectTab(tab.threadId),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                child: Row(
                  children: [
                    SizedBox(
                      width: 18,
                      height: 18,
                      child: Center(
                        child: isRunning
                            ? SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.6,
                                  color: c.running,
                                ),
                              )
                            : isWaiting
                                ? Icon(
                                    Icons.front_hand_outlined,
                                    size: 13,
                                    color: c.interactionAskForeground,
                                  )
                                : isUnread
                                    ? Container(
                                        key: Key(
                                            'workspace_tab_unread_${tab.threadId}'),
                                        width: 8,
                                        height: 8,
                                        decoration: BoxDecoration(
                                          color: c.success,
                                          shape: BoxShape.circle,
                                        ),
                                      )
                                    : Container(
                                        width: 7,
                                        height: 7,
                                        decoration: BoxDecoration(
                                          color: isActive
                                              ? c.brandAccent
                                              : c.foregroundSubtlest
                                                  .withValues(alpha: 0.45),
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiCaption,
                              fontWeight: (isActive || isUnread)
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: c.foreground,
                            ),
                          ),
                          Text.rich(
                            TextSpan(
                              children: [
                                if (tab.isHomeThread)
                                  TextSpan(
                                    text: '${strings.homeThreadBadge} · ',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      color: c.brandAccentBright,
                                    ),
                                  ),
                                TextSpan(
                                  text: formatDisplayEngineId(
                                    tab.activeEngineId,
                                    connectorId: tab.connectorId,
                                  ),
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: c.foregroundSubtlest,
                                    fontFamily: 'monospace',
                                  ),
                                ),
                                if (isUnread)
                                  TextSpan(
                                    text: ' · ${strings.statusCompleted}',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      color: c.success,
                                    ),
                                  ),
                                if (relTime.isNotEmpty)
                                  TextSpan(
                                    text: ' · $relTime',
                                    style: TextStyle(
                                      fontSize: 10,
                                      color: c.foregroundSubtlest,
                                    ),
                                  ),
                              ],
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    if (onRenameTab != null || onDeleteTab != null)
                      PopupMenuButton<String>(
                        key: Key('workspace_tab_menu_${tab.threadId}'),
                        tooltip: strings.moreActionsTooltip,
                        padding: EdgeInsets.zero,
                        iconSize: 16,
                        icon: Icon(
                          Icons.more_horiz,
                          size: 16,
                          color: c.foregroundSubtlest,
                        ),
                        onSelected: (action) {
                          onDismiss();
                          if (action == 'rename') {
                            onRenameTab?.call(tab);
                          } else if (action == 'delete') {
                            onDeleteTab?.call(tab);
                          }
                        },
                        itemBuilder: (menuCtx) {
                          final mc = menuCtx.colors;
                          return [
                            if (onRenameTab != null)
                              PopupMenuItem<String>(
                                value: 'rename',
                                enabled: canMutate,
                                child: Row(
                                  children: [
                                    const Icon(Icons.edit_outlined, size: 16),
                                    const SizedBox(width: 8),
                                    Text(strings.renameThreadAction),
                                  ],
                                ),
                              ),
                            if (onDeleteTab != null)
                              PopupMenuItem<String>(
                                value: 'delete',
                                enabled: canMutate,
                                child: Row(
                                  children: [
                                    Icon(
                                      useArchiveSemantics
                                          ? Icons.archive_outlined
                                          : Icons.delete_outline,
                                      size: 16,
                                      color: canMutate
                                          ? (useArchiveSemantics
                                              ? mc.foregroundSubtle
                                              : mc.destructive)
                                          : mc.foregroundSubtlest,
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      useArchiveSemantics
                                          ? strings.archiveThreadAction
                                          : strings.deleteThreadAction,
                                      style: TextStyle(
                                        color: canMutate
                                            ? (useArchiveSemantics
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
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget buildNewTabFooter() => Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton.tonalIcon(
              key: const Key('workspace_dropdown_new_tab_btn'),
              onPressed: canMutate ? onCreateTab : null,
              icon: const Icon(Icons.add, size: 17),
              label: Text(
                strings.newTabAction,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        );

    return Stack(
      children: [
        Positioned.fill(
          child: BlockSemantics(
            blocking: true,
            child: Semantics(
              button: true,
              label: strings.close,
              child: GestureDetector(
                key: const Key('workspace_tab_dropdown_scrim'),
                behavior: HitTestBehavior.opaque,
                onTap: onDismiss,
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: 0.24),
                ),
              ),
            ),
          ),
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: FocusScope(
            autofocus: true,
            child: Material(
            key: const Key('workspace_tab_dropdown_panel'),
            color: c.card,
            elevation: 6,
            shadowColor: c.shadowMd,
            shape: RoundedRectangleBorder(
              borderRadius: const BorderRadius.vertical(
                bottom: Radius.circular(AppRadius.card),
              ),
              side: BorderSide(color: c.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: boundedMax),
              child: compactScrollMode
                  ? SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          buildHeaderBar(),
                          Divider(height: 1, thickness: 1, color: c.borderFaint),
                          if (tabs.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                              child: Text(
                                strings.emptyWorkspaceTitle,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: AppType.uiCaption,
                                  color: c.foregroundSubtle,
                                ),
                              ),
                            )
                          else
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              child: WideTwoColumnGrid(
                                key: const Key('workspace_dropdown_tabs_grid'),
                                minTwoColumnWidth: kiteonTwoColumnSheetBreakpoint,
                                rowSpacing: 4,
                                columnSpacing: 8,
                                children: [for (final t in tabs) buildTabRow(t)],
                              ),
                            ),
                          Divider(height: 1, thickness: 1, color: c.borderFaint),
                          buildNewTabFooter(),
                        ],
                      ),
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        buildHeaderBar(),
                        Divider(height: 1, thickness: 1, color: c.borderFaint),
                        if (tabs.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
                            child: Text(
                              strings.emptyWorkspaceTitle,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: AppType.uiCaption,
                                color: c.foregroundSubtle,
                              ),
                            ),
                          )
                        else
                          Flexible(
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                              child: WideTwoColumnGrid(
                                key: const Key('workspace_dropdown_tabs_grid'),
                                minTwoColumnWidth: kiteonTwoColumnSheetBreakpoint,
                                rowSpacing: 4,
                                columnSpacing: 8,
                                children: [for (final t in tabs) buildTabRow(t)],
                              ),
                            ),
                          ),
                        Divider(height: 1, thickness: 1, color: c.borderFaint),
                        buildNewTabFooter(),
                      ],
                    ),
            ),
          ),
        ),
        ),
      ],
    );
  }
}

/// Desktop-style inline horizontal Workspace Tab bar rendered on Row 2 of
/// [ConversationPane] when the header has generous wide-screen room (`>= 520dp`).
///
/// Retains the [Key('workspace_tab_dropdown_trigger')] workspace pill on the
/// left so full workspace management & overflow listing stay 1 tap away while
/// exposing direct 1-tap switching between sibling tabs.
class WorkspaceInlineTabBar extends StatelessWidget {
  const WorkspaceInlineTabBar({
    super.key,
    required this.workspace,
    required this.tabs,
    required this.activeThreadId,
    required this.expanded,
    required this.isCachedPreview,
    required this.canMutate,
    required this.strings,
    required this.onToggleDropdown,
    required this.onSelectTab,
    this.onCreateTab,
    this.unreadThreadIds = const {},
  });

  final WorkspaceDescriptor workspace;
  final List<ThreadSummary> tabs;
  final String? activeThreadId;
  final bool expanded;
  final bool isCachedPreview;
  final bool canMutate;
  final KiteonStrings strings;
  final VoidCallback onToggleDropdown;
  final ValueChanged<String> onSelectTab;
  final VoidCallback? onCreateTab;
  final Set<String> unreadThreadIds;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final textScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final stripHeight = math.max(34.0, 14.0 + 18.0 * textScale);
    final chipVerticalPad = textScale > 1.35 ? 4.0 : 6.0;
    final siblingWaiting = tabs.any(
      (t) => t.threadId != activeThreadId && t.status == 'waiting_permission',
    );
    final siblingRunning = !siblingWaiting &&
        tabs.any((t) => t.threadId != activeThreadId && t.status == 'running');
    final siblingUnread = !siblingWaiting &&
        !siblingRunning &&
        tabs.any(
          (t) =>
              t.threadId != activeThreadId &&
              t.status == 'idle' &&
              unreadThreadIds.contains(t.threadId),
        );

    return Row(
      key: const Key('workspace_inline_tab_bar'),
      children: [
        Semantics(
          button: true,
          expanded: expanded,
          label: '${strings.toggleTabSwitcherTooltip}: ${workspace.title}',
          child: Material(
            color: expanded
                ? c.brandAccent.withValues(alpha: AppAlpha.light)
                : c.surface,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            child: InkWell(
              key: const Key('workspace_tab_dropdown_trigger'),
              borderRadius: BorderRadius.circular(AppRadius.sm),
              onTap: onToggleDropdown,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: expanded
                        ? c.brandAccent.withValues(alpha: AppAlpha.mid)
                        : c.border,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      workspace.isWorktree
                          ? Icons.account_tree_outlined
                          : Icons.folder_outlined,
                      size: 13,
                      color: expanded ? c.brandAccentBright : c.foregroundSubtle,
                    ),
                    const SizedBox(width: 5),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 112),
                      child: Text(
                        workspace.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w600,
                          color: expanded ? c.brandAccentBright : c.foreground,
                        ),
                      ),
                    ),
                    const SizedBox(width: 5),
                    Container(
                      key: const Key('workspace_tab_count_pill'),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 4, vertical: 1),
                      decoration: BoxDecoration(
                        color: c.card,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                        border: Border.all(color: c.borderFaint),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (siblingWaiting) ...[
                            Icon(
                              Icons.front_hand_outlined,
                              key: const Key('sibling_tab_waiting_indicator'),
                              size: 10,
                              color: c.interactionAskForeground,
                            ),
                            const SizedBox(width: 2),
                          ] else if (siblingRunning) ...[
                            Container(
                              key: const Key('sibling_tab_running_indicator'),
                              width: 5,
                              height: 5,
                              decoration: BoxDecoration(
                                color: c.running,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 2),
                          ] else if (siblingUnread) ...[
                            Container(
                              key: const Key('sibling_tab_unread_indicator'),
                              width: 5,
                              height: 5,
                              decoration: BoxDecoration(
                                color: c.success,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 2),
                          ],
                          Text(
                            '${tabs.length}',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: c.foregroundSubtle,
                            ),
                          ),
                          Icon(
                            expanded ? Icons.expand_less : Icons.expand_more,
                            size: 12,
                            color: c.foregroundSubtle,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: SizedBox(
            height: stripHeight,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              physics: const AlwaysScrollableScrollPhysics(
                parent: ClampingScrollPhysics(),
              ),
              itemCount: tabs.length + (onCreateTab != null ? 1 : 0),
              separatorBuilder: (_, __) => const SizedBox(width: 5),
              itemBuilder: (context, idx) {
                if (idx == tabs.length) {
                  return Tooltip(
                    message: strings.newTabAction,
                    child: Material(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      child: InkWell(
                        key: const Key('inline_new_workspace_tab_btn'),
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        onTap: canMutate ? onCreateTab : null,
                        child: Container(
                          width: 30,
                          height: stripHeight,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(color: c.borderFaint),
                          ),
                          child: Icon(
                            Icons.add,
                            size: 16,
                            color: canMutate
                                ? c.foregroundSubtle
                                : c.foregroundSubtlest,
                          ),
                        ),
                      ),
                    ),
                  );
                }
                final tab = tabs[idx];
                final isActive = tab.threadId == activeThreadId;
                final isTabRunning = tab.status == 'running';
                final isTabWaiting = tab.status == 'waiting_permission';
                final isTabUnread =
                    tab.status == 'idle' && unreadThreadIds.contains(tab.threadId);
                final tabTitle =
                    threadDisplayTitle(tab, fallback: strings.otherWorkspace);
                return Semantics(
                  selected: isActive,
                  button: true,
                  label: tabTitle,
                  child: Material(
                    color: isActive ? c.card : c.surface.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    child: InkWell(
                      key: Key('inline_workspace_tab_${tab.threadId}'),
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      onTap: () => onSelectTab(tab.threadId),
                      child: Container(
                        constraints:
                            const BoxConstraints(minWidth: 72, maxWidth: 168),
                        padding: EdgeInsets.symmetric(
                            horizontal: 9, vertical: chipVerticalPad),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          border: Border.all(
                            color: isActive
                                ? c.brandAccent
                                : c.borderFaint,
                            width: isActive ? 1.2 : 1.0,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (isTabRunning) ...[
                              RunningPulseDot(
                                key: isActive
                                    ? const Key('header_running_pulse')
                                    : null,
                                color: c.running,
                                size: 7,
                              ),
                              const SizedBox(width: 5),
                            ] else if (isTabWaiting) ...[
                              Icon(
                                Icons.front_hand_outlined,
                                size: 11,
                                color: c.interactionAskForeground,
                              ),
                              const SizedBox(width: 4),
                            ] else if (isTabUnread) ...[
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: c.success,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 5),
                            ],
                            Flexible(
                              child: Text(
                                tabTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  fontWeight: (isActive || isTabUnread)
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: isActive
                                      ? c.foreground
                                      : c.foregroundSubtle,
                                ),
                              ),
                            ),
                            if (isActive && isCachedPreview) ...[
                              const SizedBox(width: 4),
                              Icon(
                                Icons.history,
                                key: const Key('cached_preview_badge'),
                                size: 11,
                                color: c.foregroundSubtlest,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// Clean empty-state body rendered when a workspace has 0 active tabs.
class EmptyWorkspaceView extends StatelessWidget {
  const EmptyWorkspaceView({
    super.key,
    required this.workspace,
    required this.canMutate,
    required this.strings,
    required this.onCreateTab,
    this.onRenameWorkspace,
    this.onArchiveWorkspace,
  });

  final WorkspaceDescriptor workspace;
  final bool canMutate;
  final KiteonStrings strings;
  final VoidCallback onCreateTab;
  final VoidCallback? onRenameWorkspace;
  final VoidCallback? onArchiveWorkspace;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final branch = workspace.branch?.trim();
    return Center(
      key: const Key('empty_workspace_view'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(AppRadius.bubble),
                  border: Border.all(color: c.border),
                ),
                child: Icon(
                  workspace.isWorktree
                      ? Icons.account_tree_outlined
                      : Icons.folder_outlined,
                  size: 24,
                  color: c.foregroundSubtle,
                ),
              ),
              const SizedBox(height: 14),
              Text(
                strings.emptyWorkspaceTitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: AppType.uiBase,
                  fontWeight: FontWeight.w600,
                  color: c.foreground,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                strings.emptyWorkspaceHint,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: AppType.uiCaption,
                  color: c.foregroundSubtle,
                  height: 1.4,
                ),
              ),
              if (branch != null && branch.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: c.surface,
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    border: Border.all(color: c.border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.call_split, size: 12, color: c.foregroundSubtle),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          branch,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtle,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Text(
                workspace.cwd,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  color: c.foregroundSubtlest,
                  fontFamily: 'monospace',
                ),
              ),
              const SizedBox(height: 18),
              FilledButton.icon(
                key: const Key('empty_workspace_new_tab_btn'),
                style: FilledButton.styleFrom(
                  backgroundColor: c.brandAccent,
                  foregroundColor: c.onBrandAccent,
                ),
                onPressed: canMutate ? onCreateTab : null,
                icon: const Icon(Icons.add, size: 18),
                label: Text(strings.newTabAction),
              ),
              if (onRenameWorkspace != null || onArchiveWorkspace != null) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  alignment: WrapAlignment.center,
                  children: [
                    if (onRenameWorkspace != null)
                      TextButton.icon(
                        key: const Key('empty_workspace_rename_btn'),
                        onPressed: canMutate ? onRenameWorkspace : null,
                        icon: const Icon(Icons.drive_file_rename_outline, size: 16),
                        label: Text(strings.renameWorkspaceAction),
                      ),
                    if (onArchiveWorkspace != null && !workspace.isAssistant)
                      TextButton.icon(
                        key: const Key('empty_workspace_archive_btn'),
                        style: TextButton.styleFrom(
                          foregroundColor: canMutate ? c.destructive : c.foregroundSubtlest,
                        ),
                        onPressed: canMutate ? onArchiveWorkspace : null,
                        icon: const Icon(Icons.archive_outlined, size: 16),
                        label: Text(strings.archiveWorkspaceAction),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
