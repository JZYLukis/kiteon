import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

String workItemStatusLabel(WorkItemStatus status, KiteonStrings s) =>
    switch (status) {
      WorkItemStatus.needsAttention => s.workItemsNeedsYou,
      WorkItemStatus.inProgress => s.workItemsInProgress,
      WorkItemStatus.waiting => s.workItemsWaiting,
      WorkItemStatus.planned => s.workItemsPlanned,
      WorkItemStatus.done => s.workItemsDone,
      WorkItemStatus.canceled => s.workItemsCanceled,
    };

Color workItemSuccessTextColor(AppColors c, bool isDark) =>
    isDark ? c.success : const Color(0xFF116B32);

Color workItemStatusColor(WorkItemStatus status, AppColors c) =>
    switch (status) {
      WorkItemStatus.needsAttention => c.warning,
      WorkItemStatus.inProgress => c.brandAccentBright,
      WorkItemStatus.waiting => c.warning,
      WorkItemStatus.planned => c.foregroundSubtle,
      WorkItemStatus.done => c.success,
      WorkItemStatus.canceled => c.foregroundSubtlest,
    };

Color workItemStatusPillForeground(
  WorkItemStatus status,
  AppColors c,
  bool isDark,
) =>
    switch (status) {
      WorkItemStatus.done => workItemSuccessTextColor(c, isDark),
      WorkItemStatus.canceled =>
        isDark ? c.foreground.withValues(alpha: 0.88) : c.foregroundSubtle,
      _ => workItemStatusColor(status, c),
    };

String formatWorkItemTimestamp(int epochMs) {
  if (epochMs <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(epochMs).toLocal();
  final h = dt.hour.toString().padLeft(2, '0');
  final m = dt.minute.toString().padLeft(2, '0');
  final now = DateTime.now();
  if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
    return '$h:$m';
  }
  return '${dt.month}/${dt.day} $h:$m';
}

class WorkItemStatusPill extends StatelessWidget {
  const WorkItemStatusPill({
    super.key,
    required this.status,
    required this.strings,
  });

  final WorkItemStatus status;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fg = workItemStatusPillForeground(status, c, isDark);
    final tintAlpha = switch (status) {
      WorkItemStatus.done => isDark ? 0.16 : 0.08,
      WorkItemStatus.canceled => isDark ? 0.12 : 0.08,
      _ => isDark ? 0.16 : 0.10,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: fg.withValues(alpha: tintAlpha),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: fg.withValues(alpha: isDark ? 0.35 : 0.25)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
          ),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              workItemStatusLabel(status, strings),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.uiXs,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class WorkItemGroupLabel extends StatelessWidget {
  const WorkItemGroupLabel({
    super.key,
    required this.label,
    required this.count,
    required this.color,
    this.trailing,
  });

  final String label;
  final int count;
  final Color color;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: AppType.uiXs,
              fontWeight: FontWeight.w700,
              color: color,
              letterSpacing: 0.2,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            '$count',
            style: TextStyle(
              fontSize: AppType.uiXs,
              color: color,
              fontFamily: 'monospace',
            ),
          ),
          if (trailing != null) ...[
            const Spacer(),
            trailing!,
          ],
        ],
      ),
    );
  }
}

class WorkItemRowCard extends StatelessWidget {
  const WorkItemRowCard({
    super.key,
    required this.item,
    required this.strings,
    required this.onTap,
    this.highlightNeedsYou = false,
  });

  final WorkItemSummary item;
  final KiteonStrings strings;
  final VoidCallback onTap;
  final bool highlightNeedsYou;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final timeStr = formatWorkItemTimestamp(item.lastActivityAt);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: highlightNeedsYou
            ? c.warning.withValues(alpha: isDark ? 0.12 : 0.06)
            : c.card,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          key: Key('work_item_row_${item.number}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(
                color: highlightNeedsYou
                    ? c.warning.withValues(alpha: isDark ? 0.45 : 0.35)
                    : c.borderFaint,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      '#${item.number}',
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        color: highlightNeedsYou
                            ? c.warning
                            : c.foregroundSubtlest,
                      ),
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
                          decoration: item.status == WorkItemStatus.canceled
                              ? TextDecoration.lineThrough
                              : null,
                        ),
                      ),
                    ),
                    if (timeStr.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Text(
                        timeStr,
                        style: TextStyle(
                          fontSize: 10,
                          color: c.foregroundSubtlest,
                        ),
                      ),
                    ],
                  ],
                ),
                if (item.attentionPreview != null &&
                    item.attentionPreview!.trim().isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    item.attentionPreview!.trim(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      color: c.foregroundSubtle,
                      height: 1.35,
                    ),
                  ),
                ] else if (item.status == WorkItemStatus.waiting &&
                    item.waitReason != null &&
                    item.waitReason!.trim().isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    item.waitReason!.trim(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      color: c.warning,
                    ),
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
