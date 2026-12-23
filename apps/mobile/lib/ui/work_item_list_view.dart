import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/work_item_controller.dart';
import 'work_item_quick_reply_chips.dart';
import 'work_item_status_widgets.dart';

export 'work_item_status_widgets.dart';

/// Reusable grouped WorkItems list for both narrow bottom sheet and wide
/// `CompanionInspectorPane`.
class WorkItemListView extends StatefulWidget {
  const WorkItemListView({
    super.key,
    required this.controller,
    required this.workspaceId,
    required this.strings,
    required this.onSelectItem,
    this.threadId,
    this.showHeader = true,
  });

  final WorkItemController controller;
  final String workspaceId;
  final String? threadId;
  final KiteonStrings strings;
  final ValueChanged<WorkItemSummary> onSelectItem;
  final bool showHeader;

  @override
  State<WorkItemListView> createState() => _WorkItemListViewState();
}

class _WorkItemListViewState extends State<WorkItemListView> {
  bool _plannedExpanded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(widget.controller.loadList(
        workspaceId: widget.workspaceId,
        threadId: widget.threadId,
      ));
    });
  }

  @override
  void didUpdateWidget(covariant WorkItemListView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workspaceId != widget.workspaceId) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(widget.controller.loadList(
          workspaceId: widget.workspaceId,
          threadId: widget.threadId,
        ));
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final ctrl = widget.controller;

    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        final listRes = ctrl.listForWorkspace(widget.workspaceId);
        final loading = ctrl.isLoadingList(widget.workspaceId);
        final error = ctrl.listErrorFor(widget.workspaceId);
        final needsOnly = ctrl.needsAttentionOnlyFor(widget.workspaceId);
        final allItems = listRes?.items ?? const <WorkItemSummary>[];
        final items = needsOnly
            ? allItems.where((i) => i.needsAttention).toList(growable: false)
            : allItems;

        final needsGroup =
            items.where((i) => i.needsAttention).toList(growable: false);
        final activeGroup = items
            .where((i) =>
                !i.needsAttention &&
                (i.status == WorkItemStatus.inProgress ||
                    i.status == WorkItemStatus.waiting))
            .toList(growable: false);
        final plannedGroup = items
            .where((i) => !i.needsAttention && i.status == WorkItemStatus.planned)
            .toList(growable: false);
        final closedGroup = items
            .where((i) =>
                !i.needsAttention &&
                (i.status == WorkItemStatus.done ||
                    i.status == WorkItemStatus.canceled))
            .toList(growable: false);
        final showPlannedExpanded = _plannedExpanded ||
            (needsGroup.isEmpty && activeGroup.isEmpty && closedGroup.isEmpty);

        return Column(
          key: const Key('work_item_list_view'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.showHeader)
              Container(
                padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
                decoration: BoxDecoration(
                  color: c.header,
                  border: Border(bottom: BorderSide(color: c.borderFaint)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        s.workItemsTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiBase,
                          fontWeight: FontWeight.w700,
                          color: c.foreground,
                        ),
                      ),
                    ),
                    FilterChip(
                      key: const Key('work_item_filter_needs_you'),
                      label: Text(
                        s.workItemsNeedsYouOnly,
                        style: const TextStyle(fontSize: AppType.uiXs),
                      ),
                      selected: needsOnly,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      selectedColor: c.warning.withValues(alpha: 0.16),
                      checkmarkColor: c.warning,
                      side: BorderSide(
                        color: needsOnly
                            ? c.warning.withValues(alpha: 0.45)
                            : c.border,
                      ),
                      onSelected: (_) =>
                          ctrl.toggleNeedsAttentionOnly(widget.workspaceId),
                    ),
                    IconButton(
                      key: const Key('work_item_list_refresh_btn'),
                      visualDensity: VisualDensity.compact,
                      constraints:
                          const BoxConstraints(minWidth: 32, minHeight: 32),
                      padding: EdgeInsets.zero,
                      tooltip: s.workItemsRetry,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      onPressed: () => unawaited(ctrl.loadList(
                        workspaceId: widget.workspaceId,
                        threadId: widget.threadId,
                        force: true,
                      )),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: loading && listRes == null
                  ? const Center(child: CircularProgressIndicator())
                  : error != null && listRes == null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(20),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  s.workItemsErrorLoad,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    color: c.destructive,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                OutlinedButton(
                                  onPressed: () => unawaited(ctrl.loadList(
                                    workspaceId: widget.workspaceId,
                                    threadId: widget.threadId,
                                    force: true,
                                  )),
                                  child: Text(s.workItemsRetry),
                                ),
                              ],
                            ),
                          ),
                        )
                      : listRes != null && !listRes.supported
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(20),
                                child: Text(
                                  s.workItemsUnsupported,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: c.foregroundSubtle),
                                ),
                              ),
                            )
                          : items.isEmpty
                              ? Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Text(
                                      needsOnly
                                          ? s.workItemsEmptyNeedsYou
                                          : s.workItemsEmpty,
                                      textAlign: TextAlign.center,
                                      style:
                                          TextStyle(color: c.foregroundSubtle),
                                    ),
                                  ),
                                )
                              : ListView(
                                  padding:
                                      const EdgeInsets.fromLTRB(10, 8, 10, 16),
                                  children: [
                                    if (needsGroup.isNotEmpty) ...[
                                      WorkItemGroupLabel(
                                        label: s.workItemsNeedsYou,
                                        count: needsGroup.length,
                                        color: c.warning,
                                      ),
                                      for (final item in needsGroup) ...[
                                        WorkItemRowCard(
                                          item: item,
                                          strings: s,
                                          highlightNeedsYou: true,
                                          onTap: () =>
                                              widget.onSelectItem(item),
                                        ),
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            left: 4,
                                            right: 4,
                                            bottom: 8,
                                          ),
                                          child: WorkItemQuickReplyChips(
                                            key: ValueKey(
                                              'quick_reply_${item.itemId}_${item.quickPrompt?.promptId ?? ''}',
                                            ),
                                            item: item,
                                            controller: ctrl,
                                            strings: s,
                                            capabilities: listRes?.capabilities,
                                            onOpenDetail: widget.onSelectItem,
                                          ),
                                        ),
                                      ],
                                      const SizedBox(height: 8),
                                    ],
                                    if (activeGroup.isNotEmpty) ...[
                                      WorkItemGroupLabel(
                                        label: s.workItemsInProgress,
                                        count: activeGroup.length,
                                        color: c.foregroundSubtle,
                                      ),
                                      for (final item in activeGroup)
                                        WorkItemRowCard(
                                          item: item,
                                          strings: s,
                                          onTap: () =>
                                              widget.onSelectItem(item),
                                        ),
                                      const SizedBox(height: 8),
                                    ],
                                    if (plannedGroup.isNotEmpty) ...[
                                      InkWell(
                                        borderRadius:
                                            BorderRadius.circular(AppRadius.sm),
                                        onTap: () => setState(() =>
                                            _plannedExpanded =
                                                !_plannedExpanded),
                                        child: WorkItemGroupLabel(
                                          label: s.workItemsPlanned,
                                          count: plannedGroup.length,
                                          color: c.foregroundSubtle,
                                          trailing: Icon(
                                            showPlannedExpanded
                                                ? Icons.expand_less_rounded
                                                : Icons.expand_more_rounded,
                                            size: 16,
                                            color: c.foregroundSubtlest,
                                          ),
                                        ),
                                      ),
                                      if (showPlannedExpanded)
                                        for (final item in plannedGroup)
                                          WorkItemRowCard(
                                            item: item,
                                            strings: s,
                                            onTap: () =>
                                                widget.onSelectItem(item),
                                          ),
                                      const SizedBox(height: 8),
                                    ],
                                    if (closedGroup.isNotEmpty ||
                                        (!needsOnly &&
                                            listRes?.nextClosedCursor !=
                                                null)) ...[
                                      WorkItemGroupLabel(
                                        label: s.workItemsClosed,
                                        count: closedGroup.length,
                                        color: c.foregroundSubtlest,
                                      ),
                                      for (final item in closedGroup)
                                        WorkItemRowCard(
                                          item: item,
                                          strings: s,
                                          onTap: () =>
                                              widget.onSelectItem(item),
                                        ),
                                      if (!needsOnly &&
                                          listRes?.nextClosedCursor != null) ...[
                                        if (error != null)
                                          Padding(
                                            padding: const EdgeInsets.only(top: 6),
                                            child: Text(
                                              error,
                                              key: const Key(
                                                'work_item_load_more_error',
                                              ),
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: AppType.uiXs,
                                                color: c.destructive,
                                              ),
                                            ),
                                          ),
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 6),
                                          child: OutlinedButton(
                                            key: const Key(
                                                'work_item_load_more_closed'),
                                            onPressed: ctrl.isLoadingMoreClosed(
                                                    widget.workspaceId)
                                                ? null
                                                : () => unawaited(
                                                      ctrl.loadMoreClosed(
                                                        workspaceId:
                                                            widget.workspaceId,
                                                        threadId:
                                                            widget.threadId,
                                                      ),
                                                    ),
                                            child: Text(s.workItemsLoadMore),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ],
                                ),
            ),
          ],
        );
      },
    );
  }
}
