import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'conversation_turn_model.dart';
import 'inline_diff_preview.dart';
import 'markdown_view.dart';
import 'motion.dart';

typedef DiffTotalsResolver = ({int add, int del}) Function(TimelineEntry entry);
typedef EntryKeyResolver = GlobalKey Function(TimelineEntry entry, int index);
typedef LocationsFilter = List<String> Function(List<String> locations, List<DiffContent> diffs);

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
        color: isActiveMatch ? c.brandAccent.withValues(alpha: 0.08) : Colors.transparent,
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
                    Expanded(child: Divider(height: 1, thickness: 0.6, color: c.border)),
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
                            Icon(Icons.swap_horiz, size: 13, color: c.brandAccentBright),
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
                    Expanded(child: Divider(height: 1, thickness: 0.6, color: c.border)),
                  ],
                ),
                if (entry.handoffPreview != null && entry.handoffPreview!.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3, left: 16, right: 16),
                    child: Text(
                      entry.handoffPreview!.trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                    ),
                  ),
              ],
            ),
          );
        },
      );
    }

    final label = entry.title ?? (entry.recovered ? strings.sessionRecovered : strings.sessionStarted);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxCenter = constraints.maxWidth.isFinite
            ? math.max(60.0, constraints.maxWidth - 44.0)
            : 280.0;
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              Expanded(child: Divider(height: 1, thickness: 0.5, color: c.border)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxCenter),
                  child: Text(
                    '$label · ${entry.engineId ?? 'acp'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                  ),
                ),
              ),
              Expanded(child: Divider(height: 1, thickness: 0.5, color: c.border)),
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
            ? Border.all(color: c.brandAccent.withValues(alpha: AppAlpha.strong))
            : Border.all(color: isDark ? c.border : c.foreground.withValues(alpha: 0.15)));
    final hasText = entry.text.trim().isNotEmpty;
    final hasAtts = entry.attachments.isNotEmpty;

    Widget buildAttachmentChips() => Wrap(
          alignment: WrapAlignment.end,
          spacing: 6,
          runSpacing: 4,
          children: entry.attachments
              .map(
                (a) => Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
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
                      Icon(Icons.image_outlined, size: 13, color: c.foregroundSubtle),
                      const SizedBox(width: 4),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 160),
                        child: Text(
                          '${a.fileName ?? a.mimeType} (${formatBytes(a.sizeBytes)})',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiXs),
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
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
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

/// Turn-grouped collapsible execution section:
/// - Running: amber header + expanded chronological stream
/// - Completed: smooth 300ms collapse leaving quiet duration header, borderless
///   final reply, file-change inline diffs, and turn-tail copy action.
///
/// Turn and tool-group collapse state is lifted to [ConversationPane] so
/// off-screen [ListView.builder] recycling and dual-pane thread switches never
/// drop or leak user preferences.
class TurnWorkSection extends StatefulWidget {
  const TurnWorkSection({
    super.key,
    required this.turn,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.allDiffs,
    required this.matchedEntryIndices,
    required this.activeSearchEntryIdx,
    required this.activeMatchInThought,
    required this.entryKeyResolver,
    required this.cachedDiffTotals,
    required this.locationsFilter,
    required this.manualTurnOpen,
    required this.liveCollapsed,
    required this.toolOpenMap,
    required this.toolGroupOpenMap,
    required this.reasoningOpenMap,
    required this.onToggleTurn,
    required this.onTurnCompleted,
    required this.onToggleTool,
    required this.onToggleToolGroup,
    required this.onToggleReasoning,
    required this.onOpenFullDiff,
    required this.onCopyReply,
  });

  final TurnWorkDisplayItem turn;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final List<DiffContent> allDiffs;
  final Set<int> matchedEntryIndices;
  final int activeSearchEntryIdx;
  final bool activeMatchInThought;
  final EntryKeyResolver entryKeyResolver;
  final DiffTotalsResolver cachedDiffTotals;
  final LocationsFilter locationsFilter;
  final bool? manualTurnOpen;
  final bool liveCollapsed;
  final Map<String, bool> toolOpenMap;
  final Map<String, bool> toolGroupOpenMap;
  final Map<String, bool> reasoningOpenMap;
  final void Function({required bool isRunning, required bool nextExpanded}) onToggleTurn;
  final VoidCallback onTurnCompleted;
  final void Function(String toolStateKey, bool nextOpen) onToggleTool;
  final void Function(String groupStateKey, bool nextOpen) onToggleToolGroup;
  final void Function(String entryKey, bool nextOpen) onToggleReasoning;
  final void Function(String path) onOpenFullDiff;
  final void Function(String text) onCopyReply;

  @override
  State<TurnWorkSection> createState() => _TurnWorkSectionState();
}

class _TurnWorkSectionState extends State<TurnWorkSection> {
  bool _wasRunning = false;
  late DateTime _mountedAt = DateTime.now();
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _wasRunning = widget.turn.isRunning;
    _ensureTicker(widget.turn.isActivelyStreaming && widget.turn.hasCollapsibleWork);
  }

  @override
  void didUpdateWidget(covariant TurnWorkSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.turn.turnKey != widget.turn.turnKey) {
      _mountedAt = DateTime.now();
    } else if (_wasRunning && !widget.turn.isRunning) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onTurnCompleted();
      });
    }
    _wasRunning = widget.turn.isRunning;
    _ensureTicker(widget.turn.isActivelyStreaming && widget.turn.hasCollapsibleWork);
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  void _ensureTicker(bool shouldTick) {
    if (shouldTick && _ticker == null) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!shouldTick && _ticker != null) {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  String _headerLabel() {
    final s = widget.strings;
    final turn = widget.turn;
    if (turn.isWaitingPermission) {
      return s.permissionRequired;
    }
    if (turn.isRunning) {
      final startMs = turn.startedAtMs ?? _mountedAt.millisecondsSinceEpoch;
      final elapsedMs = DateTime.now().millisecondsSinceEpoch - startMs;
      if (elapsedMs >= 1000) {
        return s.turnWorkingDuration(formatElapsedDuration(elapsedMs, isZh: s.isZh));
      }
      return s.turnWorkingLabel;
    }
    final dur = turn.durationMs;
    if (dur != null) {
      return s.turnWorkedDuration(formatElapsedDuration(dur, isZh: s.isZh));
    }
    return s.turnWorkedLabel;
  }

  Widget _wrapEntry(IndexedTimelineEntry item, Widget child) {
    final idx = item.index;
    final key = widget.entryKeyResolver(item.entry, idx);
    final isMatched = widget.matchedEntryIndices.contains(idx);
    final isActive = idx == widget.activeSearchEntryIdx;
    return KeyedSubtree(
      key: key,
      child: SearchHighlightFrame(
        isMatched: isMatched,
        isActiveMatch: isActive,
        child: child,
      ),
    );
  }

  Widget _buildTailCopyBar(IndexedTimelineEntry reply) {
    final c = context.colors;
    final s = widget.strings;
    final fullText = widget.turn.allReplyTextJoined;
    if (fullText.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: InkWell(
          key: Key('copy_reply_${reply.entry.id}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: () {
            unawaited(HapticFeedback.selectionClick());
            widget.onCopyReply(fullText);
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.copy_outlined, size: 14, color: c.foregroundSubtlest),
                  const SizedBox(width: 4),
                  Text(
                    s.copyReplyTooltip,
                    style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDiffRow(IndexedTimelineEntry diffItem, bool streamingActive) {
    final stateKey = timelineEntryStateKey(diffItem.entry);
    return _wrapEntry(
      diffItem,
      QuietToolRow(
        key: ValueKey('tool_widget_$stateKey'),
        entry: diffItem.entry,
        turnRunning: streamingActive,
        strings: widget.strings,
        codeHighlightEnabled: widget.codeHighlightEnabled,
        isSearchTarget: diffItem.index == widget.activeSearchEntryIdx,
        manualOpen: widget.toolOpenMap[stateKey],
        cachedDiffTotals: widget.cachedDiffTotals,
        locationsFilter: widget.locationsFilter,
        onToggle: (next) => widget.onToggleTool(stateKey, next),
        onOpenFullDiff: widget.onOpenFullDiff,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final turn = widget.turn;
    final running = turn.isRunning;
    final streamingActive = turn.isActivelyStreaming;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final searchReveal = turn.shouldRevealForSearch(
      widget.activeSearchEntryIdx,
      activeMatchInThought: widget.activeMatchInThought,
    );
    final expandable = turn.hasCollapsibleWork;
    final completedExpanded = widget.manualTurnOpen ?? turn.defaultOpen;
    final expanded = searchReveal || !expandable || (running ? !widget.liveCollapsed : completedExpanded);
    final reply = turn.visibleReply;
    final endedAt = turn.endedAtMs;

    final header = !expandable
        ? const SizedBox.shrink()
        : InkWell(
            key: Key('turn_bar_toggle_${turn.turnKey}'),
            borderRadius: BorderRadius.circular(4),
            onTap: () => widget.onToggleTurn(isRunning: running, nextExpanded: !expanded),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 36),
              child: Container(
                alignment: Alignment.centerLeft,
                padding: const EdgeInsets.only(top: 4, bottom: 7),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: c.border.withValues(alpha: 0.5)),
                  ),
                ),
                child: Row(
                  children: [
                    if (streamingActive) ...[
                      RunningPulseDot(color: c.running, size: 12),
                      const SizedBox(width: 6),
                    ] else if (turn.isWaitingPermission) ...[
                      Icon(Icons.pending_actions_outlined, size: 13, color: c.running),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        _headerLabel(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiBase,
                          fontWeight: running ? FontWeight.w500 : FontWeight.w400,
                          color: running ? c.running : c.foregroundSubtlest,
                        ),
                      ),
                    ),
                    if (!running && endedAt != null)
                      Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: Text(
                          formatLocalClockHHmm(endedAt),
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtlest,
                          ),
                        ),
                      ),
                    const SizedBox(width: 4),
                    Icon(
                      expanded ? Icons.expand_less : Icons.expand_more,
                      size: 16,
                      color: c.foregroundSubtlest,
                    ),
                  ],
                ),
              ),
            ),
          );

    final Widget body;
    if (!expanded && expandable) {
      // Collapsed view: preserve true chronology between file-edit diffs and final reply.
      final diffTools = turn.diffTools;
      final diffsBeforeReply = reply == null
          ? diffTools
          : diffTools.where((d) => d.index < reply.index).toList(growable: false);
      final diffsAfterReply = reply == null
          ? const <IndexedTimelineEntry>[]
          : diffTools.where((d) => d.index > reply.index).toList(growable: false);
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (diffsBeforeReply.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (final d in diffsBeforeReply) _buildDiffRow(d, streamingActive)],
              ),
            ),
          if (reply != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: _wrapEntry(
                reply,
                KiteonMarkdownView(
                  data: reply.entry.text,
                  strings: widget.strings,
                  streaming: streamingActive && reply.entry.stopReason == null,
                  codeHighlightEnabled: widget.codeHighlightEnabled,
                ),
              ),
            ),
          if (diffsAfterReply.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (final d in diffsAfterReply) _buildDiffRow(d, streamingActive)],
              ),
            ),
          if (!running && reply != null) _buildTailCopyBar(reply),
        ],
      );
    } else {
      // Expanded chronological workflow replay (or direct Q&A without turn bar).
      final units = buildTurnWorkUnits(turn.entries);
      body = Padding(
        padding: EdgeInsets.only(top: expandable ? 6 : 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final unit in units)
              switch (unit) {
                EntryWorkUnit(:final item) => _buildExpandedEntryUnit(item, streamingActive, turn.isWaitingPermission, reply),
                ToolGroupWorkUnit() => Builder(
                    builder: (_) {
                      final groupStateKey = '${turn.turnKey}::${unit.groupKey}';
                      return QuietToolGroupRow(
                        key: ValueKey('tool_group_widget_$groupStateKey'),
                        unit: unit,
                        turnRunning: streamingActive,
                        strings: widget.strings,
                        codeHighlightEnabled: widget.codeHighlightEnabled,
                        matchedEntryIndices: widget.matchedEntryIndices,
                        activeSearchEntryIdx: widget.activeSearchEntryIdx,
                        entryKeyResolver: widget.entryKeyResolver,
                        cachedDiffTotals: widget.cachedDiffTotals,
                        locationsFilter: widget.locationsFilter,
                        isManuallyOpen: widget.toolGroupOpenMap[groupStateKey] ?? false,
                        toolOpenMap: widget.toolOpenMap,
                        onToggleGroup: (next) => widget.onToggleToolGroup(groupStateKey, next),
                        onToggleTool: widget.onToggleTool,
                        onOpenFullDiff: widget.onOpenFullDiff,
                      );
                    },
                  ),
              },
            if (!running && reply != null) _buildTailCopyBar(reply),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        AnimatedSize(
          duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
          curve: Curves.easeInOutCubic,
          alignment: Alignment.topCenter,
          clipBehavior: Clip.antiAlias,
          child: body,
        ),
      ],
    );
  }

  Widget _buildExpandedEntryUnit(
    IndexedTimelineEntry item,
    bool streamingActive,
    bool pausedForPermission,
    IndexedTimelineEntry? visibleReply,
  ) {
    final c = context.colors;
    final entry = item.entry;
    switch (entry.kind) {
      case TimelineEntryKind.assistantTurn:
        final hasThought = entry.thought.trim().isNotEmpty;
        final hasText = entry.text.trim().isNotEmpty;
        final streamingThought = streamingActive &&
            hasThought &&
            !hasText &&
            entry.thoughtEndedAt == null &&
            entry.stopReason == null;
        final streamingText = streamingActive &&
            hasText &&
            entry.stopReason == null &&
            (visibleReply == null || visibleReply.index == item.index);
        final reasoningStateKey = timelineEntryStateKey(entry);
        final isReasoningSearchTarget =
            item.index == widget.activeSearchEntryIdx && (!hasText || widget.activeMatchInThought);
        return _wrapEntry(
          item,
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hasThought)
                ReasoningRow(
                  key: ValueKey('reasoning_widget_$reasoningStateKey'),
                  entry: entry,
                  streaming: streamingThought,
                  pausedForPermission: pausedForPermission,
                  expanded: widget.reasoningOpenMap[reasoningStateKey] ?? false,
                  isSearchTarget: isReasoningSearchTarget,
                  strings: widget.strings,
                  onToggle: (next) => widget.onToggleReasoning(reasoningStateKey, next),
                ),
              if (hasText)
                Padding(
                  padding: EdgeInsets.only(top: hasThought ? 6 : 4, bottom: 4),
                  child: KiteonMarkdownView(
                    data: entry.text,
                    strings: widget.strings,
                    streaming: streamingText,
                    codeHighlightEnabled: widget.codeHighlightEnabled,
                  ),
                ),
            ],
          ),
        );

      case TimelineEntryKind.toolCall:
        final stateKey = timelineEntryStateKey(entry);
        return _wrapEntry(
          item,
          QuietToolRow(
            key: ValueKey('tool_widget_$stateKey'),
            entry: entry,
            turnRunning: streamingActive,
            strings: widget.strings,
            codeHighlightEnabled: widget.codeHighlightEnabled,
            isSearchTarget: item.index == widget.activeSearchEntryIdx,
            manualOpen: widget.toolOpenMap[stateKey],
            cachedDiffTotals: widget.cachedDiffTotals,
            locationsFilter: widget.locationsFilter,
            onToggle: (next) => widget.onToggleTool(stateKey, next),
            onOpenFullDiff: widget.onOpenFullDiff,
          ),
        );

      case TimelineEntryKind.error:
        return _wrapEntry(
          item,
          Container(
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: c.destructive.withValues(alpha: 0.06),
              border: Border(left: BorderSide(color: c.destructive, width: 2.5)),
            ),
            child: Text(
              entry.text.isNotEmpty ? entry.text : widget.strings.unknownError,
              style: TextStyle(color: c.destructive, fontSize: AppType.uiCaption, height: 1.45),
            ),
          ),
        );

      case TimelineEntryKind.segmentDivider:
      case TimelineEntryKind.userMessage:
        return const SizedBox.shrink();
    }
  }
}

/// Borderless single-line reasoning row with 2px left guide bar when expanded:
/// - Both streaming and completed default collapsed to a quiet 1-line summary.
/// - Streaming shows amber [ShimmerText] + trailing latest-line preview.
/// - Completed freezes measured elapsed duration in [AppColors.foregroundSubtlest].
/// - Search target temporarily reveals the scrollable 240dp body without mutating
///   persisted manual expansion state.
class ReasoningRow extends StatefulWidget {
  const ReasoningRow({
    super.key,
    required this.entry,
    required this.streaming,
    required this.pausedForPermission,
    required this.expanded,
    required this.isSearchTarget,
    required this.strings,
    required this.onToggle,
  });

  final TimelineEntry entry;
  final bool streaming;
  final bool pausedForPermission;
  final bool expanded;
  final bool isSearchTarget;
  final KiteonStrings strings;
  final ValueChanged<bool> onToggle;

  @override
  State<ReasoningRow> createState() => _ReasoningRowState();
}

class _ReasoningRowState extends State<ReasoningRow> {
  final ScrollController _innerScroll = ScrollController();
  late DateTime _firstSeen = DateTime.now();
  Timer? _ticker;
  int? _frozenMs;
  bool _wasStreaming = false;
  bool _autoFollow = true;
  bool _searchDismissed = false;

  bool get _effectiveExpanded => (widget.isSearchTarget && !_searchDismissed) || widget.expanded;

  @override
  void initState() {
    super.initState();
    _wasStreaming = widget.streaming;
    _innerScroll.addListener(() {
      if (!_innerScroll.hasClients) return;
      final pos = _innerScroll.position;
      _autoFollow = (pos.maxScrollExtent - pos.pixels) <= 2.0;
    });
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant ReasoningRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.id != widget.entry.id || oldWidget.entry.seq != widget.entry.seq) {
      _firstSeen = DateTime.now();
      _frozenMs = null;
      _wasStreaming = widget.streaming;
      _autoFollow = true;
      _searchDismissed = false;
      _syncTicker();
      return;
    }
    if (!widget.isSearchTarget || (!oldWidget.isSearchTarget && widget.isSearchTarget)) {
      _searchDismissed = false;
    }
    // Only freeze duration on real reasoning completion (ignore transient permission pauses).
    if (_wasStreaming && !widget.streaming && !widget.pausedForPermission) {
      final startMs = widget.entry.ts ?? _firstSeen.millisecondsSinceEpoch;
      final endMs = widget.entry.thoughtEndedAt ??
          widget.entry.completedAt ??
          DateTime.now().millisecondsSinceEpoch;
      if (endMs >= startMs) {
        _frozenMs = endMs - startMs;
      }
    }
    _wasStreaming = widget.streaming;
    _syncTicker();
    if (_effectiveExpanded && widget.streaming && widget.entry.thought != oldWidget.entry.thought) {
      _followBottom();
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _innerScroll.dispose();
    super.dispose();
  }

  void _syncTicker() {
    final needTicker = widget.streaming && _effectiveExpanded;
    if (needTicker && _ticker == null) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!needTicker && _ticker != null) {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  void _followBottom() {
    if (!_autoFollow || !_innerScroll.hasClients) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_innerScroll.hasClients) return;
      _innerScroll.animateTo(
        _innerScroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
      );
    });
  }

  int? _measuredDurationMs() {
    final start = widget.entry.ts;
    final end = widget.entry.thoughtEndedAt ?? widget.entry.completedAt;
    if (start != null && end != null && end >= start) {
      return end - start;
    }
    return _frozenMs;
  }

  String _headerText() {
    final s = widget.strings;
    if (widget.streaming) {
      if (_effectiveExpanded) {
        final startMs = widget.entry.ts ?? _firstSeen.millisecondsSinceEpoch;
        final elapsed = DateTime.now().millisecondsSinceEpoch - startMs;
        if (elapsed >= 1000) {
          return '${s.thinkingActiveLabel} · ${formatElapsedDuration(elapsed, isZh: s.isZh)}';
        }
        return s.thinkingActiveLabel;
      }
      final tail = extractLatestNonEmptyLine(widget.entry.thought);
      return tail.isEmpty ? s.thinkingActiveLabel : '${s.thinkingActiveLabel} · $tail';
    }
    final dur = _measuredDurationMs();
    if (dur != null) {
      return s.thinkingDuration(formatElapsedDuration(dur, isZh: s.isZh));
    }
    return s.thinkingLabel;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final expanded = _effectiveExpanded;
    final labelColor = widget.streaming ? c.running : c.foregroundSubtlest;
    final labelText = _headerText();

    return AnimatedSize(
      duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
      curve: Curves.easeInOutCubic,
      alignment: Alignment.topCenter,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: Key('reasoning_toggle_${widget.entry.id}'),
            borderRadius: BorderRadius.circular(4),
            onTap: () {
              final nextOpen = !expanded;
              if (widget.isSearchTarget && !nextOpen) {
                setState(() => _searchDismissed = true);
                if (widget.expanded) {
                  widget.onToggle(false);
                }
              } else {
                setState(() => _searchDismissed = false);
                widget.onToggle(nextOpen);
              }
              if (nextOpen) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && _innerScroll.hasClients) {
                    _innerScroll.jumpTo(_innerScroll.position.maxScrollExtent);
                  }
                });
              }
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 36),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
                child: Row(
                  children: [
                    Icon(Icons.psychology_outlined, size: 15, color: labelColor),
                    const SizedBox(width: 7),
                    Expanded(
                      child: widget.streaming
                          ? ShimmerText(
                              text: labelText,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: AppType.uiBase,
                                fontWeight: FontWeight.w500,
                                color: c.running,
                              ),
                            )
                          : Text(
                              labelText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiBase,
                                color: c.foregroundSubtlest,
                              ),
                            ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      expanded ? Icons.expand_less : Icons.expand_more,
                      size: 15,
                      color: c.foregroundSubtlest,
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (expanded)
            Container(
              key: Key('reasoning_body_${widget.entry.id}'),
              margin: const EdgeInsets.only(left: 7, top: 2, bottom: 6),
              padding: const EdgeInsets.only(left: 12, top: 2, bottom: 2),
              decoration: BoxDecoration(
                border: Border(left: BorderSide(color: c.border, width: 2)),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 240),
                child: SingleChildScrollView(
                  controller: _innerScroll,
                  child: Text(
                    widget.entry.thought,
                    style: TextStyle(
                      fontSize: AppType.uiCaption,
                      color: c.foregroundSubtle,
                      height: 1.55,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Compact borderless tool call row:
/// - Regular 14px sans-serif typography (zero card chrome).
/// - Amber icon + [ShimmerText] while running; quiet `foregroundSubtlest` once done.
/// - Redundant "Completed" status badge hidden; non-completed states stay explicit.
/// - Failed/denied tools and file-edit tools (with diffs) auto-expand unless manually collapsed.
class QuietToolRow extends StatelessWidget {
  const QuietToolRow({
    super.key,
    required this.entry,
    required this.turnRunning,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.isSearchTarget,
    required this.manualOpen,
    required this.cachedDiffTotals,
    required this.locationsFilter,
    required this.onToggle,
    required this.onOpenFullDiff,
  });

  final TimelineEntry entry;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final bool isSearchTarget;
  final bool? manualOpen;
  final DiffTotalsResolver cachedDiffTotals;
  final LocationsFilter locationsFilter;
  final ValueChanged<bool> onToggle;
  final void Function(String path) onOpenFullDiff;

  IconData _toolIcon(bool hasDiffs) {
    if (hasDiffs) return Icons.edit_note_outlined;
    final category = inferToolCategory(entry);
    if (category == ToolGroupKind.explore) return Icons.search_outlined;
    if (category == ToolGroupKind.terminal) return Icons.terminal_outlined;
    return Icons.build_circle_outlined;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final hasDiffs = entry.diffs.isNotEmpty;
    final failed = isToolFailedOrDenied(entry.status);
    final running = isToolRunningStatus(entry.status, turnRunning: turnRunning);
    final normStatus = entry.status?.trim().toLowerCase() ?? '';
    final isStaleActive = !running &&
        (normStatus == 'in_progress' || normStatus == 'running' || normStatus == 'pending');
    final defaultOpen = hasDiffs || failed;
    final expanded = isSearchTarget || (manualOpen ?? defaultOpen);
    final diffTotals = hasDiffs ? cachedDiffTotals(entry) : null;
    final extraLocations = locationsFilter(entry.locations, entry.diffs);
    final hasExpandableDetails = hasDiffs || extraLocations.isNotEmpty;

    final Color iconColor;
    final Color titleColor;
    if (running) {
      iconColor = c.running;
      titleColor = c.running;
    } else if (failed) {
      iconColor = c.destructive;
      titleColor = c.destructive;
    } else if (hasDiffs) {
      iconColor = c.foregroundSubtle;
      titleColor = c.foreground;
    } else {
      iconColor = c.foregroundSubtlest;
      titleColor = c.foregroundSubtlest;
    }

    final showStatus = normStatus.isNotEmpty &&
        !isToolCompletedStatus(normStatus) &&
        (running || failed || isStaleActive);
    final titleText = entry.title ?? strings.toolFallback;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          key: Key('tool_row_${entry.id}'),
          borderRadius: BorderRadius.circular(4),
          onTap: hasExpandableDetails ? () => onToggle(!expanded) : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
              child: Row(
                children: [
                  Icon(_toolIcon(hasDiffs), size: 15, color: iconColor),
                  const SizedBox(width: 7),
                  Expanded(
                    child: running
                        ? Row(
                            children: [
                              Expanded(
                                child: ShimmerText(
                                  text: titleText,
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: AppType.uiBase,
                                    fontWeight: FontWeight.w500,
                                    color: c.running,
                                  ),
                                ),
                              ),
                              if (diffTotals != null && (diffTotals.add > 0 || diffTotals.del > 0))
                                _DiffCountLabel(add: diffTotals.add, del: diffTotals.del),
                            ],
                          )
                        : Text.rich(
                            TextSpan(
                              children: [
                                TextSpan(text: titleText),
                                if (diffTotals != null && (diffTotals.add > 0 || diffTotals.del > 0)) ...[
                                  TextSpan(
                                    text: '  +${diffTotals.add}',
                                    style: TextStyle(
                                      color: c.diffAdded,
                                      fontWeight: FontWeight.w600,
                                      fontSize: AppType.uiSm,
                                    ),
                                  ),
                                  TextSpan(
                                    text: ' -${diffTotals.del}',
                                    style: TextStyle(
                                      color: c.diffRemoved,
                                      fontWeight: FontWeight.w600,
                                      fontSize: AppType.uiSm,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiBase,
                              fontWeight: hasDiffs ? FontWeight.w500 : FontWeight.w400,
                              color: titleColor,
                            ),
                          ),
                  ),
                  if (showStatus) ...[
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 96),
                      child: Text(
                        strings.localizeToolStatus(entry.status!),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w500,
                          color: failed
                              ? c.destructive
                              : (running ? c.running : c.foregroundSubtlest),
                        ),
                      ),
                    ),
                  ],
                  if (hasExpandableDetails) ...[
                    const SizedBox(width: 2),
                    Icon(
                      expanded ? Icons.expand_less : Icons.expand_more,
                      size: 15,
                      color: c.foregroundSubtlest,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
          curve: Curves.easeInOutCubic,
          alignment: Alignment.topCenter,
          clipBehavior: Clip.antiAlias,
          child: expanded && hasExpandableDetails
              ? Padding(
                  padding: const EdgeInsets.only(left: 22, top: 2, bottom: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (extraLocations.isNotEmpty)
                        Padding(
                          padding: EdgeInsets.only(bottom: hasDiffs ? 6 : 2),
                          child: Text(
                            extraLocations.join('\n'),
                            key: Key('tool_locations_${entry.id}'),
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtle,
                              fontFamily: 'monospace',
                            ),
                          ),
                        ),
                      if (hasDiffs)
                        InlineDiffPreview(
                          diffs: entry.diffs,
                          strings: strings,
                          collapsible: true,
                          codeHighlightEnabled: codeHighlightEnabled,
                          onOpenFullDiff: onOpenFullDiff,
                        ),
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

class _DiffCountLabel extends StatelessWidget {
  const _DiffCountLabel({required this.add, required this.del});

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
            style: TextStyle(color: c.diffAdded, fontWeight: FontWeight.w600, fontSize: AppType.uiSm),
          ),
          TextSpan(
            text: ' -$del',
            style: TextStyle(color: c.diffRemoved, fontWeight: FontWeight.w600, fontSize: AppType.uiSm),
          ),
        ],
      ),
      maxLines: 1,
    );
  }
}

/// Quiet collapsible group for >= 2 consecutive read/search or terminal tool calls.
/// Expansion state is lifted via [isManuallyOpen] / [onToggleGroup] so recycling
/// never resets user-expanded groups.
class QuietToolGroupRow extends StatelessWidget {
  const QuietToolGroupRow({
    super.key,
    required this.unit,
    required this.turnRunning,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.matchedEntryIndices,
    required this.activeSearchEntryIdx,
    required this.entryKeyResolver,
    required this.cachedDiffTotals,
    required this.locationsFilter,
    required this.isManuallyOpen,
    required this.toolOpenMap,
    required this.onToggleGroup,
    required this.onToggleTool,
    required this.onOpenFullDiff,
  });

  final ToolGroupWorkUnit unit;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final Set<int> matchedEntryIndices;
  final int activeSearchEntryIdx;
  final EntryKeyResolver entryKeyResolver;
  final DiffTotalsResolver cachedDiffTotals;
  final LocationsFilter locationsFilter;
  final bool isManuallyOpen;
  final Map<String, bool> toolOpenMap;
  final ValueChanged<bool> onToggleGroup;
  final void Function(String toolStateKey, bool nextOpen) onToggleTool;
  final void Function(String path) onOpenFullDiff;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = strings;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final items = unit.items;
    final searchReveal = items.any((it) => it.index == activeSearchEntryIdx);
    final expanded = isManuallyOpen || searchReveal;

    IndexedTimelineEntry? activeRunningItem;
    if (turnRunning) {
      for (var i = items.length - 1; i >= 0; i--) {
        if (isToolRunningStatus(items[i].entry.status, turnRunning: true)) {
          activeRunningItem = items[i];
          break;
        }
      }
    }
    final isRunning = activeRunningItem != null;
    final baseLabel = unit.kind == ToolGroupKind.explore
        ? s.toolGroupExplored(items.length)
        : s.toolGroupTerminal(items.length);
    final label = isRunning && (activeRunningItem.entry.title?.isNotEmpty == true)
        ? '$baseLabel · ${activeRunningItem.entry.title}'
        : baseLabel;
    final icon = unit.kind == ToolGroupKind.explore
        ? Icons.search_outlined
        : Icons.terminal_outlined;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          key: Key('tool_group_${unit.groupKey}'),
          borderRadius: BorderRadius.circular(4),
          onTap: () => onToggleGroup(!expanded),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
              child: Row(
                children: [
                  Icon(icon, size: 15, color: isRunning ? c.running : c.foregroundSubtlest),
                  const SizedBox(width: 7),
                  Expanded(
                    child: isRunning
                        ? ShimmerText(
                            text: label,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: AppType.uiBase,
                              fontWeight: FontWeight.w500,
                              color: c.running,
                            ),
                          )
                        : Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiBase,
                              color: c.foregroundSubtlest,
                            ),
                          ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    expanded ? Icons.expand_less : Icons.expand_more,
                    size: 15,
                    color: c.foregroundSubtlest,
                  ),
                ],
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
          curve: Curves.easeInOutCubic,
          alignment: Alignment.topCenter,
          clipBehavior: Clip.antiAlias,
          child: expanded
              ? Padding(
                  padding: const EdgeInsets.only(left: 14, bottom: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final item in items)
                        Builder(
                          builder: (_) {
                            final stateKey = timelineEntryStateKey(item.entry);
                            return KeyedSubtree(
                              key: entryKeyResolver(item.entry, item.index),
                              child: SearchHighlightFrame(
                                isMatched: matchedEntryIndices.contains(item.index),
                                isActiveMatch: item.index == activeSearchEntryIdx,
                                child: QuietToolRow(
                                  key: ValueKey('tool_widget_$stateKey'),
                                  entry: item.entry,
                                  turnRunning: turnRunning,
                                  strings: s,
                                  codeHighlightEnabled: codeHighlightEnabled,
                                  isSearchTarget: item.index == activeSearchEntryIdx,
                                  manualOpen: toolOpenMap[stateKey],
                                  cachedDiffTotals: cachedDiffTotals,
                                  locationsFilter: locationsFilter,
                                  onToggle: (next) => onToggleTool(stateKey, next),
                                  onOpenFullDiff: onOpenFullDiff,
                                ),
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}
