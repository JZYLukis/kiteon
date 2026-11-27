import 'package:flutter/material.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/send_queue_store.dart';

/// Compact monochrome strip above the composer listing queued unsent prompts
/// with one-tap Edit (pull back into composer), Remove, and Auto-Send toggle.
class QueueStrip extends StatelessWidget {
  const QueueStrip({
    super.key,
    required this.items,
    required this.autoDrainEnabled,
    required this.strings,
    required this.onToggleAutoDrain,
    required this.onEditItem,
    required this.onRemoveItem,
    this.maxListHeight = 112,
  });

  final List<QueuedPrompt> items;
  final bool autoDrainEnabled;
  final KiteonStrings strings;
  final VoidCallback onToggleAutoDrain;
  final void Function(QueuedPrompt item) onEditItem;
  final void Function(String id) onRemoveItem;
  final double maxListHeight;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final c = context.colors;

    return Container(
      key: const Key('send_queue_strip'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(top: BorderSide(color: c.border)),
      ),
      padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(Icons.schedule, size: 14, color: c.foregroundSubtle),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    strings.queuedBannerTitle(items.length),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w600,
                      color: c.foregroundSubtle,
                    ),
                  ),
                ),
                InkWell(
                  key: const Key('queue_auto_drain_toggle'),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                  onTap: onToggleAutoDrain,
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 36),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: autoDrainEnabled
                          ? c.brandAccent.withValues(alpha: AppAlpha.faint)
                          : c.card,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      border: Border.all(
                        color: autoDrainEnabled ? c.brandAccent : c.border,
                      ),
                    ),
                    child: Text(
                      strings.autoSendQueueLabel,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w600,
                        color: autoDrainEnabled ? c.brandAccentBright : c.foregroundSubtlest,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxListHeight),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: items.length,
                itemBuilder: (context, idx) {
                  final item = items[idx];
                  final preview = item.text.trim().isNotEmpty
                      ? item.text.trim()
                      : strings.queuedImagesPlaceholder(item.attachments.length);
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 1),
                    child: Row(
                      children: [
                        if (item.attachments.isNotEmpty) ...[
                          Icon(Icons.image_outlined, size: 13, color: c.foregroundSubtlest),
                          const SizedBox(width: 4),
                        ],
                        Expanded(
                          child: Text(
                            preview,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: AppType.uiSm, color: c.foreground),
                          ),
                        ),
                        IconButton(
                          key: Key('queue_edit_${item.id}'),
                          style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                          visualDensity: VisualDensity.compact,
                          constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                          padding: EdgeInsets.zero,
                          tooltip: strings.editQueuedTooltip,
                          icon: Icon(Icons.edit_outlined, size: 16, color: c.foregroundSubtle),
                          onPressed: () => onEditItem(item),
                        ),
                        IconButton(
                          key: Key('queue_remove_${item.id}'),
                          style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                          visualDensity: VisualDensity.compact,
                          constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                          padding: EdgeInsets.zero,
                          tooltip: strings.removeQueuedTooltip,
                          icon: Icon(Icons.close, size: 16, color: c.foregroundSubtlest),
                          onPressed: () => onRemoveItem(item.id),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
