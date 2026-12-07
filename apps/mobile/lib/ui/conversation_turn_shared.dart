import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'conversation_turn_model.dart';

typedef DiffTotalsResolver = ({int add, int del}) Function(TimelineEntry entry);
typedef EntryKeyResolver = GlobalKey Function(TimelineEntry entry, int index);
typedef LocationsFilter = List<String> Function(
    List<String> locations, List<DiffContent> diffs);
typedef SubagentLiveResolver = ({TimelineEntry entry, bool turnRunning})?
    Function(TimelineEntry snapshot);

/// Maps a semantic tool bucket (or diff-bearing edit) to its quiet row icon.
IconData iconForToolBucket(ToolActionBucket bucket, {bool hasDiffs = false}) {
  if (hasDiffs) return Icons.edit_note_outlined;
  return switch (bucket) {
    ToolActionBucket.webFetch ||
    ToolActionBucket.webSearch =>
      Icons.public_outlined,
    ToolActionBucket.fileRead => Icons.description_outlined,
    ToolActionBucket.codeSearch => Icons.search_outlined,
    ToolActionBucket.fileEdit => Icons.edit_note_outlined,
    ToolActionBucket.terminal => Icons.terminal_outlined,
    ToolActionBucket.todo => Icons.checklist_outlined,
    ToolActionBucket.other => Icons.build_circle_outlined,
  };
}

/// Compact inline `+add -del` diff counter badge shared across tool and summary rows.
class DiffCountLabel extends StatelessWidget {
  const DiffCountLabel({super.key, required this.add, required this.del});

  final int add;
  final int del;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '  +$add',
            style: TextStyle(
                color: c.diffAdded,
                fontWeight: FontWeight.w600,
                fontSize: AppType.uiSm),
          ),
          TextSpan(
            text: ' -$del',
            style: TextStyle(
                color: c.diffRemoved,
                fontWeight: FontWeight.w600,
                fontSize: AppType.uiSm),
          ),
        ],
      ),
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
    );
  }
}

/// Subtle highlight frame applied around entries matching in-session search.
class SearchHighlightFrame extends StatelessWidget {
  const SearchHighlightFrame({
    super.key,
    required this.isMatched,
    required this.isActiveMatch,
    required this.child,
  });

  final bool isMatched;
  final bool isActiveMatch;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!isMatched && !isActiveMatch) return child;
    final c = context.colors;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: isActiveMatch
            ? c.brandAccent.withValues(alpha: 0.08)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(
          color: isActiveMatch
              ? c.brandAccent
              : c.brandAccent.withValues(alpha: AppAlpha.mid),
          width: isActiveMatch ? 1.5 : 1.0,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        child: child,
      ),
    );
  }
}

/// Borderless hairline divider for session starts, recoveries, and cross-engine handoffs.
class InlineSegmentDivider extends StatelessWidget {
  const InlineSegmentDivider({
    super.key,
    required this.entry,
    required this.strings,
  });

  final TimelineEntry entry;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (entry.isHandoff) {
      final fromEng = entry.previousEngineId ?? 'acp';
      final toEng = entry.engineId ?? 'acp';
      return LayoutBuilder(
        builder: (context, constraints) {
          final maxCenter = constraints.maxWidth.isFinite
              ? math.max(60.0, constraints.maxWidth - 44.0)
              : 300.0;
          return Padding(
            key: Key('handoff_divider_${entry.seq}'),
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                        child: Divider(
                            height: 1, thickness: 0.6, color: c.border)),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: maxCenter),
                        child: Wrap(
                          alignment: WrapAlignment.center,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 4,
                          runSpacing: 2,
                          children: [
                            Icon(Icons.swap_horiz,
                                size: 13, color: c.brandAccentBright),
                            Text(
                              strings.handoffDividerLabel(fromEng, toEng),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontWeight: FontWeight.w600,
                                color: c.foregroundSubtle,
                              ),
                            ),
                            if (entry.handoffContextIncluded)
                              Text(
                                '· ${strings.handoffContextBadge}',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.brandAccentBright,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    Expanded(
                        child: Divider(
                            height: 1, thickness: 0.6, color: c.border)),
                  ],
                ),
                if (entry.handoffPreview != null &&
                    entry.handoffPreview!.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3, left: 16, right: 16),
                    child: Text(
                      entry.handoffPreview!.trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                    ),
                  ),
              ],
            ),
          );
        },
      );
    }

    final label = entry.title ??
        (entry.recovered ? strings.sessionRecovered : strings.sessionStarted);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxCenter = constraints.maxWidth.isFinite
            ? math.max(60.0, constraints.maxWidth - 44.0)
            : 280.0;
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              Expanded(
                  child: Divider(height: 1, thickness: 0.5, color: c.border)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxCenter),
                  child: Text(
                    '$label · ${entry.engineId ?? 'acp'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                  ),
                ),
              ),
              Expanded(
                  child: Divider(height: 1, thickness: 0.5, color: c.border)),
            ],
          ),
        );
      },
    );
  }
}

/// Restrained light-surface user prompt bubble anchored by an independent
/// 3px [AppColors.brandAccent] vertical left bar (never non-uniform Border).
class LightAnchorUserBubble extends StatelessWidget {
  const LightAnchorUserBubble({
    super.key,
    required this.entry,
    required this.isMatched,
    required this.isActiveMatch,
    required this.formatBytes,
    this.onLongPress,
  });

  final TimelineEntry entry;
  final bool isMatched;
  final bool isActiveMatch;
  final String Function(int bytes) formatBytes;
  final VoidCallback? onLongPress;

  Widget _buildAnchorRow(BuildContext context, Widget content) {
    final c = context.colors;
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(width: 36),
          Container(
            key: Key('user_anchor_bar_${entry.id}'),
            width: 3,
            decoration: BoxDecoration(
              color: c.brandAccent,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 6),
          Flexible(child: content),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bubbleFill = isDark ? c.secondary : c.brand.withValues(alpha: 0.06);
    final bubbleBorder = isActiveMatch
        ? Border.all(color: c.brandAccent, width: 1.6)
        : (isMatched
            ? Border.all(
                color: c.brandAccent.withValues(alpha: AppAlpha.strong))
            : Border.all(
                color:
                    isDark ? c.border : c.foreground.withValues(alpha: 0.15)));
    final hasText = entry.text.trim().isNotEmpty;
    final hasAtts = entry.attachments.isNotEmpty;

    Widget buildAttachmentChips() => Wrap(
          alignment: WrapAlignment.end,
          spacing: 6,
          runSpacing: 4,
          children: entry.attachments
              .map(
                (a) => Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: c.card,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: (!hasText && (isActiveMatch || isMatched))
                        ? bubbleBorder
                        : Border.all(color: c.border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.image_outlined,
                          size: 13, color: c.foregroundSubtle),
                      const SizedBox(width: 4),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 160),
                        child: Text(
                          '${a.fileName ?? a.mimeType} (${formatBytes(a.sizeBytes)})',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: c.foregroundSubtle,
                              fontSize: AppType.uiXs),
                        ),
                      ),
                    ],
                  ),
                ),
              )
              .toList(growable: false),
        );

    return Align(
      alignment: Alignment.centerRight,
      child: GestureDetector(
        key: Key('user_bubble_${entry.id}'),
        onLongPress: hasText ? onLongPress : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (hasAtts && hasText)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: buildAttachmentChips(),
                ),
              if (hasText)
                _buildAnchorRow(
                  context,
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: bubbleFill,
                      border: bubbleBorder,
                      borderRadius: const BorderRadius.only(
                        topLeft: Radius.circular(AppRadius.bubble),
                        topRight: Radius.circular(AppRadius.bubbleTail),
                        bottomLeft: Radius.circular(AppRadius.bubble),
                        bottomRight: Radius.circular(AppRadius.bubble),
                      ),
                    ),
                    child: Text(
                      entry.text,
                      style: TextStyle(
                        color: c.foreground,
                        fontSize: AppType.uiBase,
                        height: 1.5,
                      ),
                    ),
                  ),
                )
              else if (hasAtts)
                _buildAnchorRow(context, buildAttachmentChips()),
            ],
          ),
        ),
      ),
    );
  }
}
