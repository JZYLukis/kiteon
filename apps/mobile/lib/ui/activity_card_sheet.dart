import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'markdown_view.dart';
import 'wide_layout_widgets.dart';
import 'work_item_status_widgets.dart';

class CompactActivityStrip extends StatelessWidget {
  const CompactActivityStrip({
    super.key,
    required this.icon,
    required this.title,
    required this.timestamp,
    required this.tone,
    this.subtitle,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final int timestamp;
  final ActivityCardTone tone;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isErr = tone == ActivityCardTone.error;
    final fg = isErr
        ? c.destructive
        : tone == ActivityCardTone.attention || tone == ActivityCardTone.warning
            ? c.warning
            : c.foregroundSubtle;
    final bg =
        isErr ? c.destructive.withValues(alpha: 0.08) : c.surface;
    final border = isErr
        ? c.destructive.withValues(alpha: 0.50)
        : c.borderFaint;
    final ts = formatWorkItemTimestamp(timestamp);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: border),
            ),
            child: Row(
              children: [
                Icon(icon, size: 14, color: fg),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    subtitle != null && subtitle!.trim().isNotEmpty
                        ? '$title — ${subtitle!.trim()}'
                        : title,
                    maxLines: isErr ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: isErr ? FontWeight.w600 : FontWeight.w500,
                      color: isErr ? c.destructive : c.foregroundSubtle,
                    ),
                  ),
                ),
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
                if (onTap != null) ...[
                  const SizedBox(width: 2),
                  Icon(Icons.chevron_right_rounded,
                      size: 14, color: c.foregroundSubtlest),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

void showActivityDetailSheet(
  BuildContext context, {
  required String title,
  required String body,
  required KiteonStrings strings,
  List<ActivityCardMailEntry> mailEntries = const [],
  String? targetThreadId,
  ValueChanged<String>? onOpenThread,
  ValueChanged<String>? onOpenWorkItem,
  bool codeHighlightEnabled = true,
}) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: wideSheetConstraints(context),
    builder: (sheetCtx) {
      final c = sheetCtx.colors;
      return SafeArea(
        top: false,
        child: ConstrainedBox(
          key: const Key('activity_detail_sheet'),
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.80,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: AppType.uiBase,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: strings.close,
                      icon: const Icon(Icons.close, size: 19),
                      onPressed: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: c.border),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: mailEntries.length > 1
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final m in mailEntries) ...[
                              Text(
                                m.subject != null && m.subject!.isNotEmpty
                                    ? '${m.senderName} · ${m.subject}'
                                    : m.senderName,
                                style: TextStyle(
                                  fontSize: AppType.uiSm,
                                  fontWeight: FontWeight.w700,
                                  color: c.foreground,
                                ),
                              ),
                              if (m.body != null && m.body!.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                KiteonMarkdownView(
                                  data: m.body!,
                                  strings: strings,
                                  codeHighlightEnabled: codeHighlightEnabled,
                                  onOpenWorkItem: onOpenWorkItem == null
                                      ? null
                                      : (ref) {
                                          Navigator.of(sheetCtx).pop();
                                          onOpenWorkItem(ref);
                                        },
                                ),
                              ],
                              const Divider(height: 18),
                            ],
                          ],
                        )
                      : KiteonMarkdownView(
                          data: body,
                          strings: strings,
                          codeHighlightEnabled: codeHighlightEnabled,
                          onOpenWorkItem: onOpenWorkItem == null
                              ? null
                              : (ref) {
                                  Navigator.of(sheetCtx).pop();
                                  onOpenWorkItem(ref);
                                },
                        ),
                ),
              ),
              if (targetThreadId != null && onOpenThread != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: FilledButton.icon(
                    onPressed: () {
                      Navigator.of(sheetCtx).pop();
                      onOpenThread(targetThreadId);
                    },
                    icon: const Icon(Icons.open_in_new_rounded, size: 16),
                    label: Text(strings.activityOpenConversation),
                  ),
                ),
            ],
          ),
        ),
      );
    },
  );
}
