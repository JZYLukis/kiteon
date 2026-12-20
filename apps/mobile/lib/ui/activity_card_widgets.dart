import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'activity_card_sheet.dart';
import 'work_item_status_widgets.dart';

/// Native Kiteon renderer for all 7 backend-agnostic [ActivityCardKind] types.
class ActivityCardWidget extends StatelessWidget {
  const ActivityCardWidget({
    super.key,
    required this.card,
    required this.strings,
    this.onOpenWorkItem,
    this.onOpenThread,
    this.codeHighlightEnabled = true,
  });

  final ActivityCardPayload card;
  final KiteonStrings strings;
  final ValueChanged<String>? onOpenWorkItem;
  final ValueChanged<String>? onOpenThread;
  final bool codeHighlightEnabled;

  @override
  Widget build(BuildContext context) {
    return switch (card.cardKind) {
      ActivityCardKind.workItemPrompt => _WorkItemPromptCard(
          card: card,
          strings: strings,
          onOpenWorkItem: onOpenWorkItem,
        ),
      ActivityCardKind.workItemNote => _WorkItemNoteRow(
          card: card,
          strings: strings,
          onOpenWorkItem: onOpenWorkItem,
        ),
      ActivityCardKind.agentMail => _AgentMailCard(
          card: card,
          strings: strings,
          onOpenThread: onOpenThread,
          onOpenWorkItem: onOpenWorkItem,
          codeHighlightEnabled: codeHighlightEnabled,
        ),
      ActivityCardKind.agentDispatch => CompactActivityStrip(
          key: Key('activity_dispatch_${card.cardId}'),
          icon: Icons.smart_toy_outlined,
          title: card.title,
          subtitle: card.subtitle,
          timestamp: card.timestamp,
          tone: card.tone,
          onTap: (card.targetThreadId != null && onOpenThread != null)
              ? () => onOpenThread!(card.targetThreadId!)
              : null,
        ),
      ActivityCardKind.automation => CompactActivityStrip(
          key: Key('activity_automation_${card.cardId}'),
          icon: card.tone == ActivityCardTone.error
              ? Icons.error_outline_rounded
              : Icons.schedule_rounded,
          title: card.title,
          subtitle: card.subtitle,
          timestamp: card.timestamp,
          tone: card.tone,
          onTap: (card.body != null && card.body!.trim().isNotEmpty)
              ? () => showActivityDetailSheet(
                    context,
                    title: card.title,
                    body: card.body!,
                    strings: strings,
                    targetThreadId: card.targetThreadId,
                    onOpenThread: onOpenThread,
                    onOpenWorkItem: onOpenWorkItem,
                    codeHighlightEnabled: codeHighlightEnabled,
                  )
              : null,
        ),
      ActivityCardKind.waitEnded => CompactActivityStrip(
          key: Key('activity_wait_${card.cardId}'),
          icon: Icons.hourglass_bottom_rounded,
          title: card.title,
          subtitle: card.subtitle,
          timestamp: card.timestamp,
          tone: card.tone,
        ),
      ActivityCardKind.toolAdded => CompactActivityStrip(
          key: Key('activity_tool_${card.cardId}'),
          icon: Icons.extension_outlined,
          title: card.title,
          subtitle: card.subtitle,
          timestamp: card.timestamp,
          tone: card.tone,
        ),
    };
  }
}

class _WorkItemPromptCard extends StatelessWidget {
  const _WorkItemPromptCard({
    required this.card,
    required this.strings,
    this.onOpenWorkItem,
  });

  final ActivityCardPayload card;
  final KiteonStrings strings;
  final ValueChanged<String>? onOpenWorkItem;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = c.warning.withValues(alpha: isDark ? 0.14 : 0.08);
    final border = c.warning.withValues(alpha: isDark ? 0.45 : 0.34);
    final targetRef = card.targetItemRef ?? card.items.firstOrNull?.itemRef;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.block),
        child: InkWell(
          key: Key('activity_prompt_${card.cardId}'),
          borderRadius: BorderRadius.circular(AppRadius.block),
          onTap: (targetRef != null && onOpenWorkItem != null)
              ? () => onOpenWorkItem!(targetRef)
              : null,
          child: Container(
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.block),
              border: Border.all(color: border, width: 1.2),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.diamond_outlined, size: 13, color: c.warning),
                    const SizedBox(width: 5),
                    Text(
                      strings.workItemsNeedsYou,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w700,
                        color: c.warning,
                      ),
                    ),
                    const Spacer(),
                    if (formatWorkItemTimestamp(card.timestamp).isNotEmpty)
                      Text(
                        formatWorkItemTimestamp(card.timestamp),
                        style: TextStyle(
                          fontSize: 10,
                          color: c.foregroundSubtlest,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 5),
                Text(
                  card.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.uiCaption,
                    fontWeight: FontWeight.w700,
                    color: c.foreground,
                  ),
                ),
                if (card.subtitle != null &&
                    card.subtitle!.trim().isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    card.subtitle!.trim(),
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiSm,
                      color: c.foregroundSubtle,
                      height: 1.38,
                    ),
                  ),
                ],
                if (targetRef != null && onOpenWorkItem != null) ...[
                  const SizedBox(height: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        card.actionLabel ?? strings.quickReplyAnswerAction,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w700,
                          color: c.warning,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(Icons.chevron_right_rounded,
                          size: 15, color: c.warning),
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

class _WorkItemNoteRow extends StatelessWidget {
  const _WorkItemNoteRow({
    required this.card,
    required this.strings,
    this.onOpenWorkItem,
  });

  final ActivityCardPayload card;
  final KiteonStrings strings;
  final ValueChanged<String>? onOpenWorkItem;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final visible = card.items.take(3).toList(growable: false);
    final extra = card.items.length - visible.length;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Icon(Icons.checklist_rounded,
                size: 14, color: c.foregroundSubtlest),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  card.title,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    color: c.foregroundSubtle,
                  ),
                ),
                for (final ref in visible)
                  ActionChip(
                    key: Key('activity_item_chip_${ref.itemRef}'),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    avatar: Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: workItemStatusColor(ref.status, c),
                        shape: BoxShape.circle,
                      ),
                    ),
                    label: Text(
                      ref.number != null
                          ? '#${ref.number} ${ref.title}'
                          : ref.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: c.foreground,
                      ),
                    ),
                    side: BorderSide(color: c.borderFaint),
                    backgroundColor: c.surface,
                    onPressed: onOpenWorkItem != null
                        ? () => onOpenWorkItem!(ref.itemRef)
                        : null,
                  ),
                if (extra > 0)
                  Text(
                    strings.activityMoreItems(extra),
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      color: c.foregroundSubtlest,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AgentMailCard extends StatelessWidget {
  const _AgentMailCard({
    required this.card,
    required this.strings,
    this.onOpenThread,
    this.onOpenWorkItem,
    this.codeHighlightEnabled = true,
  });

  final ActivityCardPayload card;
  final KiteonStrings strings;
  final ValueChanged<String>? onOpenThread;
  final ValueChanged<String>? onOpenWorkItem;
  final bool codeHighlightEnabled;

  @override
  Widget build(BuildContext context) {
    final label = card.mailEntries.length > 1
        ? '${card.senderName ?? card.title} · ${strings.activityMailCount(card.mailEntries.length)}'
        : (card.senderName != null && card.senderName!.isNotEmpty
            ? '${card.senderName} · ${card.title}'
            : card.title);
    return CompactActivityStrip(
      key: Key('activity_mail_${card.cardId}'),
      icon: Icons.mail_outline_rounded,
      title: label,
      subtitle: card.subtitle,
      timestamp: card.timestamp,
      tone: card.tone,
      onTap: () => showActivityDetailSheet(
        context,
        title: label,
        body: card.body ?? card.subtitle ?? '',
        mailEntries: card.mailEntries,
        strings: strings,
        targetThreadId: card.targetThreadId,
        onOpenThread: onOpenThread,
        onOpenWorkItem: onOpenWorkItem,
        codeHighlightEnabled: codeHighlightEnabled,
      ),
    );
  }
}
