import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

/// Collapsible section header for Strategy B Assistant workspaces at the top of
/// the `Workspaces` tab. Never rendered when no assistant workspaces exist.
class AssistantSectionHeader extends StatelessWidget {
  const AssistantSectionHeader({
    super.key,
    required this.strings,
    required this.count,
    required this.running,
    required this.waiting,
    required this.collapsed,
    required this.compact,
    required this.onToggle,
  });

  final KiteonStrings strings;
  final int count;
  final int running;
  final int waiting;
  final bool collapsed;
  final bool compact;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: const Key('assistants_section_header'),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: onToggle,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 8 : 12,
            vertical: compact ? 6 : 8,
          ),
          child: Row(
            children: [
              Icon(
                collapsed
                    ? Icons.chevron_right_rounded
                    : Icons.expand_more_rounded,
                size: 16,
                color: c.foregroundSubtlest,
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.smart_toy_outlined,
                size: 14,
                color: c.brandAccentBright,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  strings.assistantsSectionTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: compact ? AppType.uiXs : AppType.uiSm,
                    fontWeight: FontWeight.w700,
                    color: c.foregroundSubtle,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
              if (waiting > 0) ...[
                _MiniCountBadge(
                  count: waiting,
                  color: c.interactionAskForeground,
                  bg: c.interactionAskSurface,
                ),
                const SizedBox(width: 4),
              ] else if (running > 0) ...[
                _MiniCountBadge(
                  count: running,
                  color: c.running,
                  bg: c.running.withValues(alpha: 0.14),
                ),
                const SizedBox(width: 4),
              ],
              Text(
                '$count',
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  color: c.foregroundSubtlest,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class AssistantWorkspaceRow extends StatelessWidget {
  const AssistantWorkspaceRow({
    super.key,
    required this.workspace,
    required this.threads,
    required this.strings,
    required this.running,
    required this.waiting,
    required this.unread,
    required this.compact,
    required this.selected,
    required this.onTap,
    this.needsAttention = 0,
    this.onLongPress,
  });

  final WorkspaceDescriptor workspace;
  final List<ThreadSummary> threads;
  final KiteonStrings strings;
  final int running;
  final int waiting;
  final int unread;
  final int needsAttention;
  final bool compact;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final homeThread = threads.where((t) => t.isHomeThread).firstOrNull;
    final primaryThread = homeThread ?? (threads.isNotEmpty ? threads.first : null);
    final subtitle = primaryThread?.title ?? strings.assistantThreadPrefix;
    final dotColor = waiting > 0
        ? c.interactionAskForeground
        : running > 0
            ? c.running
            : (unread > 0 || workspace.unread)
                ? c.linkBlue
                : null;

    return Material(
      color: selected ? c.selected : Colors.transparent,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: InkWell(
        key: Key('assistant_workspace_row_${workspace.workspaceId}'),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 8 : 12,
            vertical: compact ? 6 : 9,
          ),
          child: Row(
            children: [
              Container(
                width: compact ? 24 : 30,
                height: compact ? 24 : 30,
                decoration: BoxDecoration(
                  color: c.accent,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(color: c.borderFaint),
                ),
                child: Icon(
                  Icons.smart_toy_outlined,
                  size: compact ? 14 : 16,
                  color: c.brandAccentBright,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      workspace.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: compact ? AppType.uiSm : AppType.uiBase,
                        fontWeight: FontWeight.w600,
                        color: c.foreground,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: c.foregroundSubtlest,
                      ),
                    ),
                  ],
                ),
              ),
              if (needsAttention > 0) ...[
                const SizedBox(width: 6),
                Container(
                  key: Key(
                    'assistant_needs_attention_badge_${workspace.workspaceId}',
                  ),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: selected
                        ? (Theme.of(context).brightness == Brightness.dark
                            ? c.background
                            : c.card)
                        : c.warning.withValues(
                            alpha: Theme.of(context).brightness ==
                                    Brightness.dark
                                ? 0.22
                                : 0.14,
                          ),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    border: Border.all(
                      color: c.warning.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    '$needsAttention',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: c.warning,
                    ),
                  ),
                ),
              ] else if (dotColor != null) ...[
                const SizedBox(width: 6),
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniCountBadge extends StatelessWidget {
  const _MiniCountBadge({
    required this.count,
    required this.color,
    required this.bg,
  });

  final int count;
  final Color color;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.pill),
      ),
      child: Text(
        '$count',
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}
