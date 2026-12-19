import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

/// Copies a validated http/https PR/MR URL to the clipboard with feedback.
Future<bool> copySafeReviewUrl(
  BuildContext context,
  String? rawUrl,
  KiteonStrings strings,
) async {
  final safe = sanitizeWorkspaceReviewUrl(rawUrl);
  if (safe == null) return false;
  await Clipboard.setData(ClipboardData(text: safe));
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(strings.reviewLinkCopied),
        duration: const Duration(seconds: 2),
      ),
    );
  }
  return true;
}

class WorkspaceMetaBadges extends StatelessWidget {
  const WorkspaceMetaBadges({
    super.key,
    required this.workspace,
    required this.strings,
    this.compact = false,
  });

  final WorkspaceDescriptor workspace;
  final KiteonStrings strings;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final badge = workspace.reviewBadge;
    final dirty = workspace.dirtyCount;
    final hasDirty = dirty != null && dirty > 0;
    final hasUnread = workspace.unread;
    if (badge == null && !hasDirty && !hasUnread) {
      return const SizedBox.shrink();
    }
    final c = context.colors;

    return Wrap(
      spacing: 4,
      runSpacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (badge != null) _ReviewBadgeChip(badge: badge, strings: strings, compact: compact),
        if (hasDirty)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(AppRadius.pill),
              border: Border.all(color: c.border),
            ),
            child: Text(
              '±$dirty',
              maxLines: 1,
              style: TextStyle(
                fontSize: compact ? 9.5 : AppType.uiXs,
                fontFamily: 'monospace',
                color: c.foregroundSubtle,
              ),
            ),
          ),
        if (hasUnread)
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              color: c.linkBlue,
              shape: BoxShape.circle,
            ),
          ),
      ],
    );
  }
}

class _ReviewBadgeChip extends StatelessWidget {
  const _ReviewBadgeChip({
    required this.badge,
    required this.strings,
    required this.compact,
  });

  final WorkspaceReviewBadge badge;
  final KiteonStrings strings;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = switch (badge.state) {
      'open' => c.success,
      'draft' => c.foregroundSubtle,
      'merged' => c.quotaMonthly,
      'closed' => c.destructive,
      _ => c.foregroundSubtle,
    };
    final checkColor = switch (badge.checks) {
      'passing' => c.success,
      'failing' => c.destructive,
      'pending' => c.warning,
      _ => null,
    };
    final labelPrefix = badge.kind == 'mr' ? 'MR' : 'PR';
    final label = badge.number != null ? '$labelPrefix #${badge.number}' : labelPrefix;
    final safeUrl = sanitizeWorkspaceReviewUrl(badge.url);

    final chip = Container(
      key: Key('workspace_review_badge_${badge.kind}_${badge.number ?? 'x'}'),
      padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 5, vertical: 1),
      decoration: BoxDecoration(
        color: fg.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: fg.withValues(alpha: 0.28)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (checkColor != null) ...[
            Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(color: checkColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 3),
          ],
          Text(
            label,
            maxLines: 1,
            style: TextStyle(
              fontSize: compact ? 9.5 : 10.5,
              fontWeight: FontWeight.w600,
              color: fg,
              height: 1.2,
            ),
          ),
        ],
      ),
    );

    if (safeUrl == null) return chip;
    return GestureDetector(
      onTap: () => unawaited(copySafeReviewUrl(context, safeUrl, strings)),
      child: chip,
    );
  }
}
