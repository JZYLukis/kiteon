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

/// Resolves WCAG 2.1 AA (>= 4.5:1) foreground and background alpha tint for
/// PR/MR state badges across both light and dark surfaces.
({Color foreground, double tintAlpha}) resolveReviewBadgeColors(
  String state,
  Brightness brightness,
) {
  final isDark = brightness == Brightness.dark;
  if (isDark) {
    return switch (state) {
      'open' => (foreground: const Color(0xFF4ADE80), tintAlpha: 0.10),
      'draft' => (foreground: const Color(0xFFD4D4D4), tintAlpha: 0.10),
      'merged' => (foreground: const Color(0xFFC4B5FD), tintAlpha: 0.10),
      'closed' => (foreground: const Color(0xFFFCA5A5), tintAlpha: 0.10),
      _ => (foreground: const Color(0xFFD4D4D4), tintAlpha: 0.10),
    };
  }
  return switch (state) {
    'open' => (foreground: const Color(0xFF14532D), tintAlpha: 0.08),
    'draft' => (foreground: const Color(0xFF404040), tintAlpha: 0.08),
    'merged' => (foreground: const Color(0xFF5B21B6), tintAlpha: 0.08),
    'closed' => (foreground: const Color(0xFF991B1B), tintAlpha: 0.08),
    _ => (foreground: const Color(0xFF404040), tintAlpha: 0.08),
  };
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
    final brightness = Theme.of(context).brightness;
    final palette = resolveReviewBadgeColors(badge.state, brightness);
    final fg = palette.foreground;
    final checkColor = switch (badge.checks) {
      'passing' => brightness == Brightness.dark
          ? const Color(0xFF4ADE80)
          : const Color(0xFF14532D),
      'failing' => brightness == Brightness.dark
          ? const Color(0xFFFCA5A5)
          : const Color(0xFF991B1B),
      'pending' => c.warning,
      _ => null,
    };
    final labelPrefix = badge.kind == 'mr' ? 'MR' : 'PR';
    final label = badge.number != null ? '$labelPrefix #${badge.number}' : labelPrefix;
    final safeUrl = sanitizeWorkspaceReviewUrl(badge.url);

    final chip = Container(
      key: Key('workspace_review_badge_${badge.kind}_${badge.number ?? 'x'}'),
      padding: EdgeInsets.symmetric(horizontal: compact ? 5 : 6, vertical: 2),
      decoration: BoxDecoration(
        color: fg.withValues(alpha: palette.tintAlpha),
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
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: compact ? 9.5 : 10.5,
                fontWeight: FontWeight.w600,
                color: fg,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );

    if (safeUrl == null) return chip;
    return Tooltip(
      message: strings.copyReviewLinkAction,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.pill),
        onTap: () => unawaited(copySafeReviewUrl(context, safeUrl, strings)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 28),
          child: Center(
            widthFactor: 1.0,
            child: chip,
          ),
        ),
      ),
    );
  }
}
