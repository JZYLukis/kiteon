import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

/// Compact single-line timeline receipt emitted when an approval, question, or
/// plan interaction is resolved on desktop, mobile, or another paired device.
class InteractionReceiptRow extends StatelessWidget {
  const InteractionReceiptRow({
    super.key,
    required this.entry,
    required this.strings,
    this.onViewPlan,
  });

  final TimelineEntry entry;
  final KiteonStrings strings;
  final VoidCallback? onViewPlan;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final device = entry.receiptDevice;
    final isCancelled = entry.receiptState == 'cancelled';
    final isPlan = entry.receiptInteractionType == 'plan';

    final icon = isCancelled
        ? Icons.close_rounded
        : device?.kind == 'desktop'
            ? Icons.desktop_windows_outlined
            : device?.kind == 'mobile'
                ? Icons.smartphone_outlined
                : Icons.devices_outlined;

    final deviceLabel = isCancelled
        ? switch (device?.kind) {
            'desktop' => (device?.name != null && device!.name!.isNotEmpty)
                ? '${strings.receiptCancelledPrefix} (${device.name!})'
                : strings.receiptCancelledPrefix,
            'mobile' => strings.receiptCancelledPrefix,
            'other' => (device?.name != null && device!.name!.isNotEmpty)
                ? '${strings.receiptCancelledPrefix} (${device.name!})'
                : strings.receiptCancelledPrefix,
            _ => strings.receiptCancelledPrefix,
          }
        : switch (device?.kind) {
            'desktop' => (device?.name != null && device!.name!.isNotEmpty)
                ? strings.receiptFromNamedDesktop(device.name!)
                : strings.receiptFromDesktop,
            'mobile' => strings.receiptFromMobile,
            'other' => (device?.name != null && device!.name!.isNotEmpty)
                ? strings.receiptFromNamedOther(device.name!)
                : strings.receiptFromOther,
            _ => '',
          };

    final summary = entry.text.trim();
    final parts = <String>[
      if (deviceLabel.isNotEmpty) deviceLabel,
      if (summary.isNotEmpty &&
          summary.toLowerCase() != deviceLabel.toLowerCase())
        summary,
      if (deviceLabel.isEmpty &&
          summary.isEmpty &&
          entry.title != null &&
          entry.title!.trim().isNotEmpty)
        entry.title!.trim(),
    ];
    final label = parts.join(' · ');
    if (label.isEmpty && !(isPlan && onViewPlan != null)) {
      return const SizedBox.shrink();
    }

    return Padding(
      key: Key('interaction_receipt_${entry.id}'),
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(color: c.borderFaint),
        ),
        child: Row(
          children: [
            Icon(
              icon,
              size: 14,
              color: isCancelled ? c.foregroundSubtlest : c.foregroundSubtle,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  color: c.foregroundSubtle,
                ),
              ),
            ),
            if (isPlan && onViewPlan != null) ...[
              const SizedBox(width: 6),
              TextButton(
                key: Key('interaction_receipt_view_plan_${entry.id}'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  minimumSize: const Size(0, 26),
                ),
                onPressed: onViewPlan,
                child: Text(
                  strings.receiptViewPlanAction,
                  style: const TextStyle(fontSize: AppType.uiXs),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
