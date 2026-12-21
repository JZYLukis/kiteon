import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';

/// Unified Home `Needs you` attention strip merging:
/// 1. Active session approvals / blocking questions (`waiting_permission` or
///    `pendingPermissions.isNotEmpty`)
/// 2. Pending Bot `WorkItem`s (lazily fetched only for workspaces with
///    `byWorkspace[wsId] > 0`, excluding snoozed items)
///
/// Renders `SizedBox.shrink()` when empty (0px overhead on non-Orca / idle).
class HomeNeedsAttentionStrip extends StatefulWidget {
  const HomeNeedsAttentionStrip({
    super.key,
    required this.controller,
    required this.strings,
    required this.onOpenThread,
    required this.onOpenWorkItem,
    this.now,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final ValueChanged<ThreadSummary> onOpenThread;
  final ValueChanged<WorkItemSummary> onOpenWorkItem;
  final DateTime? now;

  @override
  State<HomeNeedsAttentionStrip> createState() =>
      _HomeNeedsAttentionStripState();
}

class _HomeNeedsAttentionStripState extends State<HomeNeedsAttentionStrip> {
  bool _collapsed = false;
  bool _expandedAll = false;
  int? _lastAttentionUpdatedAt;
  final Set<String> _scheduledWorkspaces = {};

  void _ensureWorkItemLists() {
    final wi = widget.controller.workItemController;
    final att = wi.attention;
    if (att == null) {
      _scheduledWorkspaces.clear();
      _lastAttentionUpdatedAt = null;
      return;
    }
    if (_lastAttentionUpdatedAt != att.updatedAt) {
      _lastAttentionUpdatedAt = att.updatedAt;
      _scheduledWorkspaces.clear();
    }
    final byWs = att.byWorkspace;
    for (final entry in byWs.entries) {
      final wsId = entry.key;
      if (entry.value <= 0) continue;
      if (wi.listForWorkspace(wsId) != null ||
          wi.isLoadingList(wsId) ||
          wi.listErrorFor(wsId) != null ||
          _scheduledWorkspaces.contains(wsId)) {
        continue;
      }
      _scheduledWorkspaces.add(wsId);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scheduledWorkspaces.remove(wsId);
        if (!mounted) return;
        if (wi.listForWorkspace(wsId) != null || wi.isLoadingList(wsId)) {
          return;
        }
        unawaited(wi.loadList(workspaceId: wsId));
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _ensureWorkItemLists();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final wi = ctrl.workItemController;
    final s = widget.strings;
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return ListenableBuilder(
      listenable: Listenable.merge([ctrl, wi]),
      builder: (context, _) {
        _ensureWorkItemLists();
        final nowMs = (widget.now ?? DateTime.now()).millisecondsSinceEpoch;

        // 1. Session approvals / blocking questions (highest priority).
        final approvalThreads = <ThreadSummary>[];
        for (final t in ctrl.threads) {
          final tl = ctrl.timelineFor(t.threadId);
          final hasPerm = t.status == 'waiting_permission' ||
              (tl != null && tl.pendingPermissions.isNotEmpty);
          if (hasPerm) approvalThreads.add(t);
        }

        // 2. Non-snoozed Bot WorkItems across workspaces with needsAttention > 0.
        final workItems = <WorkItemSummary>[];
        final byWs = wi.attention?.byWorkspace ?? const <String, int>{};
        final seenItemIds = <String>{};
        for (final entry in byWs.entries) {
          if (entry.value <= 0) continue;
          final list = wi.listForWorkspace(entry.key);
          if (list == null) continue;
          for (final item in list.items) {
            if (!item.needsAttention) continue;
            if (item.snoozedUntil != null && item.snoozedUntil! > nowMs) {
              continue;
            }
            if (seenItemIds.add(item.itemId)) workItems.add(item);
          }
        }

        final entries = <_AttentionRowData>[
          for (final t in approvalThreads)
            _AttentionRowData.thread(
              title: t.title,
              source: t.workspaceTitle ?? t.projectName ?? s.multiPaneNeedsInputBadge,
              thread: t,
            ),
          for (final item in workItems)
            _AttentionRowData.item(
              title: item.title,
              source: item.ownerName ?? '#${item.number}',
              subtitle: item.attentionPreview,
              item: item,
            ),
        ];

        final totalCount = entries.length;
        if (totalCount == 0) return const SizedBox.shrink();

        final visible = _expandedAll ? entries : entries.take(3).toList();
        final remaining = totalCount - visible.length;
        final bg = c.warning.withValues(alpha: isDark ? 0.12 : 0.06);
        final border = c.warning.withValues(alpha: isDark ? 0.40 : 0.28);

        return Container(
          key: const Key('home_needs_attention_strip'),
          margin: const EdgeInsets.fromLTRB(10, 6, 10, 4),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(AppRadius.block),
            border: Border.all(color: border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              InkWell(
                key: const Key('home_needs_attention_toggle'),
                borderRadius: BorderRadius.circular(AppRadius.block),
                onTap: () => setState(() => _collapsed = !_collapsed),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 36),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    child: Row(
                      children: [
                        Icon(Icons.diamond_outlined, size: 14, color: c.warning),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '${s.workItemsNeedsYou} ($totalCount)',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiSm,
                              fontWeight: FontWeight.w700,
                              color: c.warning,
                            ),
                          ),
                        ),
                        Icon(
                          _collapsed
                              ? Icons.expand_more_rounded
                              : Icons.expand_less_rounded,
                          size: 16,
                          color: c.warning,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (!_collapsed) ...[
                Divider(height: 1, color: border.withValues(alpha: 0.5)),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 260),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final row in visible)
                          InkWell(
                            key: Key(row.rowKey),
                            onTap: () {
                              if (row.thread != null) {
                                widget.onOpenThread(row.thread!);
                              } else if (row.item != null) {
                                widget.onOpenWorkItem(row.item!);
                              }
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 7,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    row.thread != null
                                        ? Icons.verified_user_outlined
                                        : Icons.checklist_rounded,
                                    size: 14,
                                    color: c.warning,
                                  ),
                                  const SizedBox(width: 7),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          row.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: AppType.uiSm,
                                            fontWeight: FontWeight.w600,
                                            color: c.foreground,
                                          ),
                                        ),
                                        Text(
                                          row.subtitle != null &&
                                                  row.subtitle!
                                                      .trim()
                                                      .isNotEmpty
                                              ? '${row.source} · ${row.subtitle!.trim()}'
                                              : row.source,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            color: c.foregroundSubtle,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Icon(
                                    Icons.chevron_right_rounded,
                                    size: 16,
                                    color: c.warning,
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (remaining > 0)
                  InkWell(
                    key: const Key('home_needs_attention_expand_more'),
                    onTap: () => setState(() => _expandedAll = true),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 36),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            s.homeNeedsAttentionMore(remaining),
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              fontWeight: FontWeight.w700,
                              color: c.warning,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _AttentionRowData {
  const _AttentionRowData.thread({
    required this.title,
    required this.source,
    required ThreadSummary this.thread,
  })  : subtitle = null,
        item = null;

  const _AttentionRowData.item({
    required this.title,
    required this.source,
    required WorkItemSummary this.item,
    this.subtitle,
  }) : thread = null;

  final String title;
  final String source;
  final String? subtitle;
  final ThreadSummary? thread;
  final WorkItemSummary? item;

  String get rowKey => thread != null
      ? 'attention_thread_${thread!.threadId}'
      : 'attention_item_${item!.number}';
}
