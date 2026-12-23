import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'work_item_status_widgets.dart';

/// Expandable `"N updates › <latest summary> · <time>"` row collapsing 2+
/// consecutive passive (`collapsible == true`) activity cards.
class ActivityUpdateGroupRow extends StatelessWidget {
  const ActivityUpdateGroupRow({
    super.key,
    required this.groupKey,
    required this.entries,
    required this.expanded,
    required this.strings,
    required this.onToggle,
    required this.itemBuilder,
  });

  final String groupKey;
  final List<TimelineEntry> entries;
  final bool expanded;
  final KiteonStrings strings;
  final VoidCallback onToggle;
  final Widget Function(BuildContext context, TimelineEntry entry) itemBuilder;

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) return const SizedBox.shrink();
    final c = context.colors;
    final latest = entries.last;
    final latestCard = latest.activityCard;
    final latestSummary = latestCard?.title ?? latest.title ?? '';
    final ts = formatWorkItemTimestamp(latestCard?.timestamp ?? latest.ts ?? 0);

    return Container(
      key: Key('activity_update_group_$groupKey'),
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: c.borderFaint),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            key: Key('activity_update_group_toggle_$groupKey'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  Icon(
                    expanded
                        ? Icons.expand_more_rounded
                        : Icons.chevron_right_rounded,
                    size: 16,
                    color: c.foregroundSubtlest,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    strings.activityUpdatesCount(entries.length),
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w700,
                      color: c.foregroundSubtle,
                    ),
                  ),
                  if (latestSummary.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        latestSummary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          color: c.foregroundSubtlest,
                        ),
                      ),
                    ),
                  ] else
                    const Spacer(),
                  if (ts.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Text(
                      ts,
                      style: TextStyle(
                        fontSize: 10,
                        color: c.foregroundSubtlest,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: c.borderFaint),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final entry in entries) itemBuilder(context, entry),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
