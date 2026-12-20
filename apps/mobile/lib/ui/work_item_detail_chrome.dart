import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'work_item_list_view.dart';

class WorkItemDetailTopBar extends StatelessWidget {
  const WorkItemDetailTopBar({
    super.key,
    required this.strings,
    required this.onBack,
    this.number,
    this.status,
    this.itemIndex = -1,
    this.totalCount = 0,
    this.onPrev,
    this.onNext,
  });

  final KiteonStrings strings;
  final VoidCallback onBack;
  final int? number;
  final WorkItemStatus? status;
  final int itemIndex;
  final int totalCount;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
      decoration: BoxDecoration(
        color: c.header,
        border: Border(bottom: BorderSide(color: c.borderFaint)),
      ),
      child: Row(
        children: [
          TextButton.icon(
            key: const Key('work_item_back_to_list_btn'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              minimumSize: const Size(0, 30),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onBack,
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 13),
            label: Text(
              strings.workItemsAllItems,
              style: const TextStyle(fontSize: AppType.uiXs),
            ),
          ),
          if (number != null) ...[
            const SizedBox(width: 4),
            Text(
              '#$number',
              style: TextStyle(
                fontSize: AppType.uiXs,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w700,
                color: c.foregroundSubtle,
              ),
            ),
          ],
          if (status != null) ...[
            const SizedBox(width: 6),
            Flexible(
              child: WorkItemStatusPill(status: status!, strings: strings),
            ),
          ],
          const Spacer(),
          if (totalCount > 1 && itemIndex >= 0) ...[
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              padding: EdgeInsets.zero,
              tooltip: strings.workItemsPrevItem,
              icon: const Icon(Icons.chevron_left_rounded, size: 18),
              onPressed: onPrev,
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              padding: EdgeInsets.zero,
              tooltip: strings.workItemsNextItem,
              icon: const Icon(Icons.chevron_right_rounded, size: 18),
              onPressed: onNext,
            ),
          ],
        ],
      ),
    );
  }
}

class WorkItemPlainCommentBar extends StatelessWidget {
  const WorkItemPlainCommentBar({
    super.key,
    required this.controller,
    required this.strings,
    required this.submitting,
    required this.hasCollapsedPrompt,
    required this.onChanged,
    required this.onSend,
  });

  final TextEditingController controller;
  final KiteonStrings strings;
  final bool submitting;
  final bool hasCollapsedPrompt;
  final ValueChanged<String> onChanged;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        decoration: BoxDecoration(
          color: c.header,
          border: Border(top: BorderSide(color: c.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: TextField(
                key: const Key('work_item_plain_comment_input'),
                controller: controller,
                minLines: 1,
                maxLines: 3,
                enabled: !submitting,
                onChanged: onChanged,
                decoration: InputDecoration(
                  hintText: hasCollapsedPrompt
                      ? strings.workItemsCommentHint
                      : strings.workItemsCommentHintNoPrompt,
                  isDense: true,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  filled: true,
                  fillColor: c.inputSurface,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    borderSide: BorderSide(color: c.border),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            IconButton.filled(
              key: const Key('work_item_send_comment_btn'),
              style: IconButton.styleFrom(
                backgroundColor: c.brandAccent,
                foregroundColor: c.onBrandAccent,
                minimumSize: const Size(36, 36),
                padding: EdgeInsets.zero,
              ),
              tooltip: strings.workItemsSendComment,
              icon: submitting
                  ? SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: c.onBrandAccent,
                      ),
                    )
                  : const Icon(Icons.send_rounded, size: 17),
              onPressed: submitting ? null : onSend,
            ),
          ],
        ),
      ),
    );
  }
}

class WorkItemMetaCallout extends StatelessWidget {
  const WorkItemMetaCallout({
    super.key,
    required this.title,
    required this.body,
  });

  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: AppType.uiXs,
              fontWeight: FontWeight.w700,
              color: c.foregroundSubtle,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            body,
            style: TextStyle(
              fontSize: AppType.uiSm,
              color: c.foreground,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }
}
