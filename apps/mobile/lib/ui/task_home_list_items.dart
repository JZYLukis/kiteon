import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'status_badge.dart';
import 'task_home_model.dart';
import 'workspace_meta_badges.dart';

/// Builds highlighted [TextSpan]s when [query] terms match substrings in [text].
List<InlineSpan>? buildTaskQueryHighlightSpans(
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

class TaskHomeProjectGroupHeader extends StatelessWidget {
  const TaskHomeProjectGroupHeader({
    super.key,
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
      padding: EdgeInsets.fromLTRB(compact ? 10 : 2, 6, compact ? 2 : 0, 2),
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
                              maxWidth: compact ? 80 : 168,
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
              visualDensity: VisualDensity.standard,
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                minimumSize: const Size(44, 44),
              ),
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              padding: EdgeInsets.zero,
              tooltip: strings.newWorkspaceAction,
              icon: Icon(
                Icons.add,
                size: 18,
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

class TaskHomeCompactWorkspaceRow extends StatelessWidget {
  const TaskHomeCompactWorkspaceRow({
    super.key,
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
        buildTaskQueryHighlightSpans(context, ws.title, searchQuery, baseStyle);

    return Semantics(
      selected: selected,
      button: true,
      label: ws.title,
      child: Padding(
        padding: EdgeInsets.fromLTRB(6.0 + item.lineageDepth * 10.0, 1, 6, 1),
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
                          WorkspaceMetaBadges(
                            workspace: ws,
                            strings: strings,
                            compact: true,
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

class TaskHomeWorkspaceRowCard extends StatelessWidget {
  const TaskHomeWorkspaceRowCard({
    super.key,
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
    final spans = buildTaskQueryHighlightSpans(
        context, ws.title, searchQuery, titleStyle);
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
        margin: EdgeInsets.fromLTRB(item.lineageDepth * 12.0, 0, 0, 8),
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
                  if (hasDraft ||
                      queuedCount > 0 ||
                      ws.reviewBadge != null ||
                      (ws.dirtyCount != null && ws.dirtyCount! > 0) ||
                      ws.unread) ...[
                    const SizedBox(height: 6),
                    WorkspaceMetaBadges(workspace: ws, strings: strings),
                  ],
                  if (hasDraft || queuedCount > 0) ...[
                    const SizedBox(height: 4),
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

class TaskHomeGroupHeader extends StatelessWidget {
  const TaskHomeGroupHeader({
    super.key,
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

class TaskHomeGroupMoreRow extends StatelessWidget {
  const TaskHomeGroupMoreRow({
    super.key,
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

class WideNewThreadRow extends StatelessWidget {
  const WideNewThreadRow({
    super.key,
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

/// Compact single-line task row used inside the wide (`>= 600dp`) dual-pane
/// left sidebar: icon slot + single-line title + right-aligned relative time.
class TaskHomeCompactThreadRow extends StatelessWidget {
  const TaskHomeCompactThreadRow({
    super.key,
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
    this.paneBadgeNumber,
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
  final int? paneBadgeNumber;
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
    final isCompleted =
        effectiveStatus == 'completed' || effectiveStatus == 'completed_unread';
    final baseStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: showUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        buildTaskQueryHighlightSpans(context, title, searchQuery, baseStyle);

    final hasConnectorTag = showConnectorTag &&
        (thread.connectorId?.isNotEmpty == true ||
            thread.connectorName?.isNotEmpty == true);
    final paneBadgeWidget = paneBadgeNumber != null
        ? Container(
            key: Key('compact_thread_pane_badge_${thread.threadId}'),
            width: 16,
            height: 16,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? c.brandAccent : c.surface,
              borderRadius: BorderRadius.circular(4),
              border: selected ? null : Border.all(color: c.border),
            ),
            child: Text(
              '$paneBadgeNumber',
              textScaler: const TextScaler.linear(1.0),
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                color: selected ? c.onBrandAccent : c.foregroundSubtle,
              ),
            ),
          )
        : null;
    final titleTextWidget = spans != null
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
          );
    final relTimeWidget = relTime.isNotEmpty
        ? Flexible(
            flex: 0,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 88),
              child: Text(
                relTime,
                key: Key('thread_time_${thread.threadId}'),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                textScaler: MediaQuery.textScalerOf(context)
                    .clamp(maxScaleFactor: 1.3),
                style: TextStyle(
                    fontSize: AppType.uiXs, color: c.foregroundSubtlest),
              ),
            ),
          )
        : null;

    return Semantics(
      selected: selected,
      button: true,
      label: showUnread ? '$title · ${strings.unreadBadgeLabel}' : title,
      child: Padding(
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
                    if (hasConnectorTag)
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                if (thread.isAssistantThread) ...[
                                  Icon(
                                    Icons.smart_toy_outlined,
                                    key: Key(
                                        'compact_thread_assistant_icon_${thread.threadId}'),
                                    size: 12,
                                    color: c.foregroundSubtle,
                                  ),
                                  const SizedBox(width: 4),
                                ],
                                Expanded(child: titleTextWidget),
                                if (paneBadgeWidget != null) ...[
                                  const SizedBox(width: 5),
                                  paneBadgeWidget,
                                ],
                              ],
                            ),
                            const SizedBox(height: 2),
                            Row(
                              children: [
                                Flexible(
                                  child: ConstrainedBox(
                                    constraints:
                                        const BoxConstraints(maxWidth: 112),
                                    child: Container(
                                      key: Key(
                                          'compact_thread_connector_tag_${thread.threadId}'),
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 5, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: c.surface,
                                        borderRadius: BorderRadius.circular(
                                            AppRadius.pill),
                                        border:
                                            Border.all(color: c.borderFaint),
                                      ),
                                      child: Text(
                                        thread.connectorId ??
                                            thread.connectorName!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        textScaler:
                                            MediaQuery.textScalerOf(context)
                                                .clamp(maxScaleFactor: 1.3),
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontFamily: 'monospace',
                                          color: c.foregroundSubtle,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                if (relTimeWidget != null) ...[
                                  const SizedBox(width: 6),
                                  relTimeWidget,
                                ],
                              ],
                            ),
                          ],
                        ),
                      )
                    else ...[
                      if (thread.isAssistantThread) ...[
                        Icon(
                          Icons.smart_toy_outlined,
                          key: Key(
                              'compact_thread_assistant_icon_${thread.threadId}'),
                          size: 12,
                          color: c.foregroundSubtle,
                        ),
                        const SizedBox(width: 4),
                      ],
                      Expanded(child: titleTextWidget),
                      if (paneBadgeWidget != null) ...[
                        const SizedBox(width: 5),
                        paneBadgeWidget,
                      ],
                      if (relTimeWidget != null) ...[
                        const SizedBox(width: 8),
                        relTimeWidget,
                      ],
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

String _displayEngineLabel(ThreadSummary thread) =>
    formatDisplayEngineId(thread.activeEngineId,
        connectorId: thread.connectorId);

class TaskHomeThreadRowCard extends StatelessWidget {
  const TaskHomeThreadRowCard({
    super.key,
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
    final baseWsLabel = (rawWsTitle != null && rawWsTitle.isNotEmpty)
        ? ((rawProjName != null &&
                rawProjName.isNotEmpty &&
                rawProjName != rawWsTitle)
            ? '$rawProjName / $rawWsTitle'
            : rawWsTitle)
        : workspaceLabelForCwd(thread.cwd, fallback: strings.otherWorkspace);
    final wsLabel = baseWsLabel;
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
        buildTaskQueryHighlightSpans(context, title, searchQuery, titleStyle);

    return Semantics(
      selected: selected,
      button: true,
      label: showUnread ? '$title · ${strings.unreadBadgeLabel}' : title,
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
                      ThreadStatusPill(
                          status: effectiveStatus, strings: strings),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            if (thread.isAssistantThread) ...[
                              Semantics(
                                label: strings.assistantThreadPrefix,
                                child: Icon(
                                  Icons.smart_toy_outlined,
                                  key: Key(
                                    'thread_assistant_icon_${thread.threadId}',
                                  ),
                                  size: 12,
                                  color: c.foregroundSubtlest,
                                ),
                              ),
                              const SizedBox(width: 4),
                            ] else if (showWorkspaceTag) ...[
                              Icon(
                                isWorktree
                                    ? Icons.account_tree_outlined
                                    : Icons.folder_outlined,
                                size: 12,
                                color: c.foregroundSubtlest,
                              ),
                              const SizedBox(width: 4),
                            ],
                            if (showWorkspaceTag) ...[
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
                                    thread.connectorId?.isNotEmpty ==
                                        true)) ...[
                              Flexible(
                                child: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 112),
                                  child: Container(
                                    key: Key(
                                        'thread_connector_tag_${thread.threadId}'),
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 5, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: c.surface,
                                      borderRadius:
                                          BorderRadius.circular(AppRadius.pill),
                                      border: Border.all(color: c.borderFaint),
                                    ),
                                    child: Text(
                                      thread.connectorName ??
                                          thread.connectorId!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textScaler:
                                          MediaQuery.textScalerOf(context)
                                              .clamp(maxScaleFactor: 1.3),
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.foregroundSubtle,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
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
                        Flexible(
                          flex: 0,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 96),
                            child: Text(
                              relTime,
                              key: Key('thread_time_${thread.threadId}'),
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                              textScaler: MediaQuery.textScalerOf(context)
                                  .clamp(maxScaleFactor: 1.3),
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.foregroundSubtlest),
                            ),
                          ),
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
                            key: Key('thread_queue_badge_${thread.threadId}'),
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
      ),
    );
  }
}
