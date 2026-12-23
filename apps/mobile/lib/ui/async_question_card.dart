import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

/// Lightweight non-blocking prompt card rendered above the composer for async
/// questions (`awaitsAnswer` / `awaitsQuestion`). The composer stays fully
/// editable and sendable while this card is visible.
class AsyncQuestionCard extends StatelessWidget {
  const AsyncQuestionCard({
    super.key,
    required this.question,
    required this.strings,
    required this.onReply,
    required this.onSkip,
    this.skipBusy = false,
    this.errorText,
    this.onDismissError,
  });

  final AsyncQuestionNotice question;
  final KiteonStrings strings;
  final VoidCallback onReply;
  final VoidCallback onSkip;
  final bool skipBusy;
  final String? errorText;
  final VoidCallback? onDismissError;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        key: const Key('async_question_card'),
        width: double.infinity,
        decoration: BoxDecoration(
          color: c.card,
          border: Border(
            top: BorderSide(color: c.border),
            left: BorderSide(color: c.brandAccent, width: 3),
          ),
        ),
        padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.help_outline, size: 16, color: c.brandAccentBright),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        strings.asyncQuestionBadge,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: c.foregroundSubtlest,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        question.text,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiSm,
                          color: c.foreground,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                TextButton(
                  key: const Key('async_question_reply_btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                  ),
                  onPressed: onReply,
                  child: Text(
                    strings.asyncQuestionReplyAction,
                    style: const TextStyle(fontSize: AppType.uiXs),
                  ),
                ),
                TextButton(
                  key: const Key('async_question_skip_btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                  ),
                  onPressed: skipBusy ? null : onSkip,
                  child: Text(
                    strings.asyncQuestionSkipAction,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      color: c.foregroundSubtle,
                    ),
                  ),
                ),
              ],
            ),
            if (errorText != null && errorText!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        errorText!,
                        key: const Key('async_question_error_text'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                    if (onDismissError != null)
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                        padding: EdgeInsets.zero,
                        tooltip: strings.serverQueueDismissErrorTooltip,
                        icon: const Icon(Icons.close, size: 14),
                        onPressed: onDismissError,
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
