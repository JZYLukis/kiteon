import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/ui_prefs.dart';
import 'conversation_turn_model.dart';
import 'inline_diff_preview.dart';
import 'markdown_view.dart';
import 'motion.dart';
import 'wide_layout_widgets.dart';

typedef DiffTotalsResolver = ({int add, int del}) Function(TimelineEntry entry);
typedef EntryKeyResolver = GlobalKey Function(TimelineEntry entry, int index);
typedef LocationsFilter = List<String> Function(
    List<String> locations, List<DiffContent> diffs);
typedef SubagentLiveResolver = ({TimelineEntry entry, bool turnRunning})?
    Function(TimelineEntry snapshot);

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
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.groupConsecutiveTools = true,
    this.groupFailedTools = true,
    this.searchDismissedKeys = const <String>{},
    this.onDismissSearchReveal,
    this.subagentLiveListenable,
    this.subagentLiveResolver,
    this.onOpenSubagentDetail,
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
  final void Function({required bool isRunning, required bool nextExpanded})
      onToggleTurn;
  final VoidCallback onTurnCompleted;
  final void Function(String toolStateKey, bool nextOpen) onToggleTool;
  final void Function(String groupStateKey, bool nextOpen) onToggleToolGroup;
  final void Function(String entryKey, bool nextOpen) onToggleReasoning;
  final void Function(String path) onOpenFullDiff;
  final void Function(String text) onCopyReply;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final bool groupConsecutiveTools;
  final bool groupFailedTools;
  final Set<String> searchDismissedKeys;
  final void Function(String key)? onDismissSearchReveal;
  final Listenable? subagentLiveListenable;
  final SubagentLiveResolver? subagentLiveResolver;
  final void Function(
    TimelineEntry entry, {
    required String badge,
    required String headline,
    required bool running,
    required bool failed,
  })? onOpenSubagentDetail;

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
    _ensureTicker(
        widget.turn.isActivelyStreaming && widget.turn.hasCollapsibleWork);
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
    _ensureTicker(
        widget.turn.isActivelyStreaming && widget.turn.hasCollapsibleWork);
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
        return s.turnWorkingDuration(
            formatElapsedDuration(elapsedMs, isZh: s.isZh));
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
                  Icon(Icons.copy_outlined,
                      size: 14, color: c.foregroundSubtlest),
                  const SizedBox(width: 4),
                  Text(
                    s.copyReplyTooltip,
                    style: TextStyle(
                        fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCollapsedDiffSummary(
    List<IndexedTimelineEntry> diffItems,
    String summaryStateKey,
    bool streamingActive,
  ) {
    final summaryDismissKey = 'group::$summaryStateKey';
    return TurnDiffSummaryGroupRow(
      key: ValueKey('turn_diff_summary_widget_$summaryStateKey'),
      summaryStateKey: summaryStateKey,
      items: diffItems,
      turnRunning: streamingActive,
      strings: widget.strings,
      codeHighlightEnabled: widget.codeHighlightEnabled,
      toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
      matchedEntryIndices: widget.matchedEntryIndices,
      activeSearchEntryIdx: widget.activeSearchEntryIdx,
      searchDismissedKeys: widget.searchDismissedKeys,
      summaryDismissKey: summaryDismissKey,
      onDismissSearchReveal: widget.onDismissSearchReveal,
      entryKeyResolver: widget.entryKeyResolver,
      cachedDiffTotals: widget.cachedDiffTotals,
      manualOpen: widget.toolGroupOpenMap[summaryStateKey],
      toolOpenMap: widget.toolOpenMap,
      onToggleSummary: (next) =>
          widget.onToggleToolGroup(summaryStateKey, next),
      onToggleTool: widget.onToggleTool,
      onOpenFullDiff: widget.onOpenFullDiff,
    );
  }

  Widget _buildCollapsedDiffBlock(
    List<IndexedTimelineEntry> diffItems,
    String slot,
    bool streamingActive,
  ) {
    if (diffItems.isEmpty) return const SizedBox.shrink();
    if (diffItems.length == 1 || !widget.groupConsecutiveTools) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final d in diffItems) _buildDiffRow(d, streamingActive),
        ],
      );
    }
    if (widget.groupFailedTools) {
      return _buildCollapsedDiffSummary(
        diffItems,
        '${widget.turn.turnKey}::diffs_$slot',
        streamingActive,
      );
    }
    // When groupFailedTools is false, keep failed/denied diff entries standalone
    // while still merging contiguous non-failed runs of >= 2 diff edits.
    final children = <Widget>[];
    var i = 0;
    while (i < diffItems.length) {
      if (isToolFailedOrDenied(diffItems[i].entry.status)) {
        children.add(_buildDiffRow(diffItems[i], streamingActive));
        i += 1;
        continue;
      }
      var j = i + 1;
      while (j < diffItems.length &&
          !isToolFailedOrDenied(diffItems[j].entry.status)) {
        j += 1;
      }
      if (j - i >= 2) {
        final slice = diffItems.sublist(i, j);
        final keySuffix = i == 0 && j == diffItems.length
            ? slot
            : '${slot}_${slice.first.entry.id}@${slice.first.entry.seq}';
        children.add(
          _buildCollapsedDiffSummary(
            slice,
            '${widget.turn.turnKey}::diffs_$keySuffix',
            streamingActive,
          ),
        );
      } else {
        children.add(_buildDiffRow(diffItems[i], streamingActive));
      }
      i = j;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Widget _buildDiffRow(IndexedTimelineEntry diffItem, bool streamingActive) {
    final stateKey = timelineEntryStateKey(diffItem.entry);
    final dismissKey = 'tool::$stateKey';
    return _wrapEntry(
      diffItem,
      QuietToolRow(
        key: ValueKey('tool_widget_$stateKey'),
        entry: diffItem.entry,
        turnRunning: streamingActive,
        strings: widget.strings,
        codeHighlightEnabled: widget.codeHighlightEnabled,
        toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
        isSearchTarget: diffItem.index == widget.activeSearchEntryIdx,
        searchDismissed: widget.searchDismissedKeys.contains(dismissKey),
        onDismissSearchReveal: widget.onDismissSearchReveal != null
            ? () => widget.onDismissSearchReveal!(dismissKey)
            : null,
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
    final turnDismissKey = 'turn::${turn.turnKey}';
    final rawSearchReveal = turn.shouldRevealForSearch(
      widget.activeSearchEntryIdx,
      activeMatchInThought: widget.activeMatchInThought,
    );
    final searchReveal =
        rawSearchReveal && !widget.searchDismissedKeys.contains(turnDismissKey);
    final expandable = turn.hasCollapsibleWork;
    final completedExpanded = widget.manualTurnOpen ?? turn.defaultOpen;
    final expanded = searchReveal ||
        !expandable ||
        (running ? !widget.liveCollapsed : completedExpanded);
    final reply = turn.visibleReply;
    final endedAt = turn.endedAtMs;

    final header = !expandable
        ? const SizedBox.shrink()
        : Semantics(
            button: true,
            expanded: expanded,
            label: _headerLabel(),
            child: InkWell(
              key: Key('turn_bar_toggle_${turn.turnKey}'),
            borderRadius: BorderRadius.circular(4),
            onTap: () {
              final nextExpanded = !expanded;
              if (searchReveal && !nextExpanded) {
                widget.onDismissSearchReveal?.call(turnDismissKey);
                final wouldStillStayOpen =
                    running ? !widget.liveCollapsed : completedExpanded;
                if (wouldStillStayOpen) {
                  widget.onToggleTurn(isRunning: running, nextExpanded: false);
                }
                return;
              }
              widget.onToggleTurn(
                  isRunning: running, nextExpanded: nextExpanded);
            },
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
                      Icon(Icons.pending_actions_outlined,
                          size: 13, color: c.running),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        _headerLabel(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiBase,
                          fontWeight:
                              running ? FontWeight.w500 : FontWeight.w400,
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
            ),
          );

    final Widget body;
    if (!expanded && expandable) {
      // Collapsed view: preserve true chronology between file-edit diffs and final reply.
      final diffTools = turn.diffTools;
      final diffsBeforeReply = reply == null
          ? diffTools
          : diffTools
              .where((d) => d.index < reply.index)
              .toList(growable: false);
      final diffsAfterReply = reply == null
          ? const <IndexedTimelineEntry>[]
          : diffTools
              .where((d) => d.index > reply.index)
              .toList(growable: false);
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (diffsBeforeReply.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: _buildCollapsedDiffBlock(
                  diffsBeforeReply, 'before', streamingActive),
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
              child: _buildCollapsedDiffBlock(
                  diffsAfterReply, 'after', streamingActive),
            ),
          if (!running && reply != null) _buildTailCopyBar(reply),
        ],
      );
    } else {
      // Expanded chronological workflow replay (or direct Q&A without turn bar).
      final units = buildTurnWorkUnits(
        turn.entries,
        groupTools: widget.groupConsecutiveTools,
        groupFailedTools: widget.groupFailedTools,
      );
      body = Padding(
        padding: EdgeInsets.only(top: expandable ? 6 : 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final unit in units)
              switch (unit) {
                EntryWorkUnit(:final item) => _buildExpandedEntryUnit(
                    item, streamingActive, turn.isWaitingPermission, reply),
                ToolGroupWorkUnit() => Builder(
                    builder: (_) {
                      final groupStateKey = '${turn.turnKey}::${unit.groupKey}';
                      final groupDismissKey = 'group::$groupStateKey';
                      return QuietToolGroupRow(
                        key: ValueKey('tool_group_widget_$groupStateKey'),
                        unit: unit,
                        turnRunning: streamingActive,
                        strings: widget.strings,
                        codeHighlightEnabled: widget.codeHighlightEnabled,
                        toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
                        matchedEntryIndices: widget.matchedEntryIndices,
                        activeSearchEntryIdx: widget.activeSearchEntryIdx,
                        searchDismissedKeys: widget.searchDismissedKeys,
                        groupDismissKey: groupDismissKey,
                        onDismissSearchReveal: widget.onDismissSearchReveal,
                        entryKeyResolver: widget.entryKeyResolver,
                        cachedDiffTotals: widget.cachedDiffTotals,
                        locationsFilter: widget.locationsFilter,
                        manualOpen: widget.toolGroupOpenMap[groupStateKey],
                        toolOpenMap: widget.toolOpenMap,
                        onToggleGroup: (next) =>
                            widget.onToggleToolGroup(groupStateKey, next),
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
          duration:
              reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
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
            item.index == widget.activeSearchEntryIdx &&
                (!hasText || widget.activeMatchInThought);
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
                  onToggle: (next) =>
                      widget.onToggleReasoning(reasoningStateKey, next),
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
        if (isSubagentEntry(entry)) {
          final dismissKey = 'subagent::$stateKey';
          return _wrapEntry(
            item,
            SubagentRow(
              key: ValueKey('subagent_widget_$stateKey'),
              entry: entry,
              turnRunning: streamingActive,
              strings: widget.strings,
              codeHighlightEnabled: widget.codeHighlightEnabled,
              toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
              isSearchTarget: item.index == widget.activeSearchEntryIdx,
              searchDismissed: widget.searchDismissedKeys.contains(dismissKey),
              onDismissSearchReveal: widget.onDismissSearchReveal != null
                  ? () => widget.onDismissSearchReveal!(dismissKey)
                  : null,
              manualOpen: widget.toolOpenMap[stateKey],
              onToggle: (next) => widget.onToggleTool(stateKey, next),
              liveListenable: widget.subagentLiveListenable,
              liveResolver: widget.subagentLiveResolver,
              onOpenDetail: widget.onOpenSubagentDetail,
            ),
          );
        }
        final toolDismissKey = 'tool::$stateKey';
        return _wrapEntry(
          item,
          QuietToolRow(
            key: ValueKey('tool_widget_$stateKey'),
            entry: entry,
            turnRunning: streamingActive,
            strings: widget.strings,
            codeHighlightEnabled: widget.codeHighlightEnabled,
            toolDetailsDisplayMode: widget.toolDetailsDisplayMode,
            isSearchTarget: item.index == widget.activeSearchEntryIdx,
            searchDismissed:
                widget.searchDismissedKeys.contains(toolDismissKey),
            onDismissSearchReveal: widget.onDismissSearchReveal != null
                ? () => widget.onDismissSearchReveal!(toolDismissKey)
                : null,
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
              border:
                  Border(left: BorderSide(color: c.destructive, width: 2.5)),
            ),
            child: Text(
              entry.text.isNotEmpty ? entry.text : widget.strings.unknownError,
              style: TextStyle(
                  color: c.destructive,
                  fontSize: AppType.uiCaption,
                  height: 1.45),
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

  bool get _effectiveExpanded =>
      (widget.isSearchTarget && !_searchDismissed) || widget.expanded;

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
    if (oldWidget.entry.id != widget.entry.id ||
        oldWidget.entry.seq != widget.entry.seq) {
      _firstSeen = DateTime.now();
      _frozenMs = null;
      _wasStreaming = widget.streaming;
      _autoFollow = true;
      _searchDismissed = false;
      _syncTicker();
      return;
    }
    if (!widget.isSearchTarget ||
        (!oldWidget.isSearchTarget && widget.isSearchTarget)) {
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
    if (_effectiveExpanded &&
        widget.streaming &&
        widget.entry.thought != oldWidget.entry.thought) {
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
      return tail.isEmpty
          ? s.thinkingActiveLabel
          : '${s.thinkingActiveLabel} · $tail';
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
      duration:
          reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
      curve: Curves.easeInOutCubic,
      alignment: Alignment.topCenter,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            expanded: expanded,
            label: labelText,
            child: InkWell(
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
                    Icon(Icons.psychology_outlined,
                        size: 15, color: labelColor),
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

IconData _iconForToolBucket(ToolActionBucket bucket, {bool hasDiffs = false}) {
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

List<({String label, String value})> _extractReadableToolInputs(
    Map<String, Object?>? rawInput) {
  if (rawInput == null || rawInput.isEmpty) return const [];
  final out = <({String label, String value})>[];
  for (final kv in rawInput.entries) {
    if (kv.key == 'todos' && kv.value is List) continue;
    final val = kv.value;
    if (val == null) continue;
    final formatted = switch (val) {
      String s => s.trim(),
      num n => n.toString(),
      bool b => b ? 'true' : 'false',
      List<Object?> l =>
        l.map((e) => e.toString()).where((s) => s.trim().isNotEmpty).join(', '),
      _ => val.toString().trim(),
    };
    if (formatted.isEmpty) continue;
    out.add((
      label: kv.key,
      value:
          formatted.length > 600 ? '${formatted.substring(0, 597)}…' : formatted
    ));
    if (out.length >= 8) break;
  }
  return out;
}

List<({String text, String status})> _extractTodoInputItems(
    Map<String, Object?>? rawInput) {
  final raw = rawInput?['todos'];
  if (raw is! List) return const [];
  final out = <({String text, String status})>[];
  for (final item in raw.take(24)) {
    if (item is Map<Object?, Object?>) {
      final text =
          (item['content'] ?? item['text'] ?? item['title'] ?? item['subject'])
                  ?.toString()
                  .trim() ??
              '';
      if (text.isEmpty) continue;
      final status = item['status']?.toString().trim().toLowerCase() ??
          (item['completed'] == true ? 'completed' : 'pending');
      out.add((text: text, status: status));
    } else if (item is String && item.trim().isNotEmpty) {
      out.add((text: item.trim(), status: 'pending'));
    }
  }
  return out;
}

/// Compact borderless tool call row:
/// - Regular 14px sans-serif typography (zero card chrome).
/// - Amber icon + [ShimmerText] while running; quiet `foregroundSubtlest` once done.
/// - Redundant "Completed" status badge hidden; non-completed states stay explicit.
/// - Failed/denied tools auto-expand in smart mode; successful edits stay as
///   one-line summaries with diff totals until tapped.
/// - Tappable whenever diffs, locations, structured inputs, todos, or outputs exist.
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
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.searchDismissed = false,
    this.onDismissSearchReveal,
  });

  final TimelineEntry entry;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final bool isSearchTarget;
  final bool? manualOpen;
  final DiffTotalsResolver cachedDiffTotals;
  final LocationsFilter locationsFilter;
  final ValueChanged<bool> onToggle;
  final void Function(String path) onOpenFullDiff;
  final bool searchDismissed;
  final VoidCallback? onDismissSearchReveal;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final hasDiffs = entry.diffs.isNotEmpty;
    final failed = isToolFailedOrDenied(entry.status);
    final running = isToolRunningStatus(entry.status, turnRunning: turnRunning);
    final normStatus = entry.status?.trim().toLowerCase() ?? '';
    final isStaleActive = !running &&
        (normStatus == 'in_progress' ||
            normStatus == 'running' ||
            normStatus == 'pending');
    final defaultOpen = switch (toolDetailsDisplayMode) {
      ToolDetailsDisplayMode.smart => failed,
      ToolDetailsDisplayMode.collapsed => false,
      ToolDetailsDisplayMode.expanded => true,
    };
    final searchReveal = isSearchTarget && !searchDismissed;
    final baseOpen = manualOpen ?? defaultOpen;
    final expanded = searchReveal || baseOpen;
    final diffTotals = hasDiffs ? cachedDiffTotals(entry) : null;
    final extraLocations = locationsFilter(entry.locations, entry.diffs);
    final todoItems = _extractTodoInputItems(entry.rawInput);
    final inputFields = hasDiffs
        ? const <({String label, String value})>[]
        : _extractReadableToolInputs(entry.rawInput);
    final outputText = entry.rawOutput?.trim() ?? '';
    final hasExpandableDetails = hasDiffs ||
        extraLocations.isNotEmpty ||
        todoItems.isNotEmpty ||
        inputFields.isNotEmpty ||
        outputText.isNotEmpty;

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
    final titleText = formatCleanToolTitle(entry, strings);
    final bucket = classifyToolActionBucket(entry);

    final headerRow = InkWell(
      key: Key('tool_row_${entry.id}'),
      borderRadius: BorderRadius.circular(4),
      onTap: hasExpandableDetails
          ? () {
              final nextOpen = !expanded;
              if (searchReveal && !nextOpen) {
                onDismissSearchReveal?.call();
                if (baseOpen) onToggle(false);
                return;
              }
              onToggle(nextOpen);
            }
          : null,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 36),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
          child: Row(
            children: [
              Icon(_iconForToolBucket(bucket, hasDiffs: hasDiffs),
                  size: 15, color: iconColor),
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
                          if (diffTotals != null &&
                              (diffTotals.add > 0 || diffTotals.del > 0))
                            ConstrainedBox(
                              constraints:
                                  const BoxConstraints(maxWidth: 84),
                              child: _DiffCountLabel(
                                  add: diffTotals.add, del: diffTotals.del),
                            ),
                        ],
                      )
                    : Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: titleText),
                            if (diffTotals != null &&
                                (diffTotals.add > 0 ||
                                    diffTotals.del > 0)) ...[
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
                          fontWeight:
                              hasDiffs ? FontWeight.w500 : FontWeight.w400,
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
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (hasExpandableDetails)
          Semantics(
            button: true,
            expanded: expanded,
            label: titleText,
            child: headerRow,
          )
        else
          headerRow,
        AnimatedSize(
          duration:
              reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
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
                          padding: EdgeInsets.only(
                              bottom: (hasDiffs ||
                                      todoItems.isNotEmpty ||
                                      inputFields.isNotEmpty ||
                                      outputText.isNotEmpty)
                                  ? 6
                                  : 2),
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
                      if (todoItems.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final td in todoItems)
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 2),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Padding(
                                        padding: const EdgeInsets.only(top: 2),
                                        child: Icon(
                                          td.status == 'completed'
                                              ? Icons.check_circle_outline
                                              : (td.status == 'in_progress'
                                                  ? Icons.radio_button_checked
                                                  : Icons
                                                      .radio_button_unchecked),
                                          size: 13,
                                          color: td.status == 'completed'
                                              ? c.success
                                              : (td.status == 'in_progress'
                                                  ? c.running
                                                  : c.foregroundSubtlest),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          td.text,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            color: td.status == 'completed'
                                                ? c.foregroundSubtlest
                                                : c.foregroundSubtle,
                                            decoration: td.status == 'completed'
                                                ? TextDecoration.lineThrough
                                                : null,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                      if (inputFields.isNotEmpty)
                        Container(
                          key: Key('tool_input_${entry.id}'),
                          margin: EdgeInsets.only(
                              bottom:
                                  outputText.isNotEmpty || hasDiffs ? 6 : 2),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 6),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(
                                color: c.border.withValues(alpha: 0.7)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final f in inputFields)
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 1.5),
                                  child: Text.rich(
                                    TextSpan(
                                      children: [
                                        TextSpan(
                                          text: '${f.label}: ',
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            fontWeight: FontWeight.w600,
                                            color: c.foregroundSubtlest,
                                          ),
                                        ),
                                        TextSpan(
                                          text: f.value,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            fontFamily: 'monospace',
                                            color: c.foregroundSubtle,
                                          ),
                                        ),
                                      ],
                                    ),
                                    maxLines: 4,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      if (outputText.isNotEmpty)
                        Container(
                          key: Key('tool_output_${entry.id}'),
                          margin: EdgeInsets.only(bottom: hasDiffs ? 6 : 2),
                          padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(
                                color: c.border.withValues(alpha: 0.7)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Text(
                                    strings.toolOutputHeading,
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontWeight: FontWeight.w600,
                                      color: c.foregroundSubtlest,
                                    ),
                                  ),
                                  const Spacer(),
                                  Semantics(
                                    button: true,
                                    label: strings.copyOutputTooltip,
                                    child: Tooltip(
                                      message: strings.copyOutputTooltip,
                                      child: InkWell(
                                        key: Key('copy_tool_output_${entry.id}'),
                                        borderRadius: BorderRadius.circular(4),
                                        onTap: () {
                                          unawaited(Clipboard.setData(
                                                  ClipboardData(text: outputText))
                                              .catchError((Object _) {}));
                                          ScaffoldMessenger.maybeOf(context)
                                              ?.showSnackBar(
                                            SnackBar(
                                              content: Text(strings.outputCopied),
                                              duration: const Duration(seconds: 1),
                                            ),
                                          );
                                        },
                                        child: SizedBox(
                                          width: 36,
                                          height: 36,
                                          child: Center(
                                            child: Icon(Icons.copy_outlined,
                                                size: 15,
                                                color: c.foregroundSubtlest),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxHeight: 200),
                                child: SingleChildScrollView(
                                  child: SelectableText(
                                    outputText,
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontFamily: 'monospace',
                                      color: failed
                                          ? c.destructive
                                          : c.foregroundSubtle,
                                      height: 1.45,
                                    ),
                                  ),
                                ),
                              ),
                            ],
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

/// Dedicated inline subagent progress row with expandable steps, prompt, result,
/// and full-height modal timeline inspector. Never merged into generic tool runs.
class SubagentRow extends StatelessWidget {
  const SubagentRow({
    super.key,
    required this.entry,
    required this.turnRunning,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.isSearchTarget,
    required this.manualOpen,
    required this.onToggle,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.searchDismissed = false,
    this.onDismissSearchReveal,
    this.liveListenable,
    this.liveResolver,
    this.onOpenDetail,
  });

  final TimelineEntry entry;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final bool isSearchTarget;
  final bool? manualOpen;
  final ValueChanged<bool> onToggle;
  final bool searchDismissed;
  final VoidCallback? onDismissSearchReveal;
  final Listenable? liveListenable;
  final SubagentLiveResolver? liveResolver;
  final void Function(
    TimelineEntry entry, {
    required String badge,
    required String headline,
    required bool running,
    required bool failed,
  })? onOpenDetail;

  void _openDetailSheet(BuildContext context,
      ({String badge, String headline}) header, bool running, bool failed) {
    if (onOpenDetail != null) {
      onOpenDetail!(
        entry,
        badge: header.badge,
        headline: header.headline,
        running: running,
        failed: failed,
      );
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: wideSheetConstraints(context),
      builder: (_) => SubagentDetailSheet(
        entry: entry,
        badge: header.badge,
        headline: header.headline,
        running: running,
        failed: failed,
        strings: strings,
        codeHighlightEnabled: codeHighlightEnabled,
        liveListenable: liveListenable,
        liveResolver: liveResolver,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = strings;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final sub = entry.subagent;
    final effectiveStatus = sub?.status ?? entry.status;
    final failed = isToolFailedOrDenied(effectiveStatus);
    final running =
        isToolRunningStatus(effectiveStatus, turnRunning: turnRunning);
    final header = formatSubagentHeader(entry, s);
    final stepCount = sub?.effectiveStepCount ?? 0;
    final livePreview = extractSubagentLivePreview(entry, s);
    final toolStepsSummary =
        sub != null ? summarizeSubagentToolSteps(sub.steps, s) : null;
    final searchReveal = isSearchTarget && !searchDismissed;
    final defaultOpen = switch (toolDetailsDisplayMode) {
      ToolDetailsDisplayMode.smart => failed,
      ToolDetailsDisplayMode.collapsed => false,
      ToolDetailsDisplayMode.expanded => true,
    };
    final baseOpen = manualOpen ?? defaultOpen;
    final expanded = searchReveal || baseOpen;

    final Color railColor;
    final Color titleColor;
    if (running) {
      railColor = c.running;
      titleColor = c.running;
    } else if (failed) {
      railColor = c.destructive;
      titleColor = c.destructive;
    } else {
      railColor = c.brandAccent.withValues(alpha: 0.55);
      titleColor = c.foreground;
    }

    final normStatus = effectiveStatus?.trim().toLowerCase() ?? '';
    final showStatus = normStatus.isNotEmpty &&
        !isToolCompletedStatus(normStatus) &&
        (running || failed);
    final resultText = (sub?.result?.trim().isNotEmpty == true)
        ? sub!.result!.trim()
        : (entry.rawOutput?.trim() ?? '');
    final promptText = sub?.prompt?.trim() ?? '';
    final activityText = (sub?.currentActivity?.trim().isNotEmpty == true)
        ? sub!.currentActivity!.trim()
        : (sub?.subtitle?.trim() ?? '');
    final steps = sub?.steps ?? const <SubagentStepEntry>[];
    final hasAnyDetail = promptText.isNotEmpty ||
        steps.isNotEmpty ||
        resultText.isNotEmpty ||
        activityText.isNotEmpty;
    final lastStepText =
        steps.isNotEmpty ? (steps.last.text?.trim() ?? '') : '';
    final showSeparateResult =
        resultText.isNotEmpty && resultText != lastStepText;

    final collapsedSubline = () {
      if (expanded) return null;
      if (livePreview != null && livePreview.isNotEmpty) return livePreview;
      if (!running && resultText.isNotEmpty) {
        return resultText
            .split('\n')
            .map((l) => l.trim())
            .firstWhere((l) => l.isNotEmpty, orElse: () => '');
      }
      return null;
    }();

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 3),
      decoration: BoxDecoration(
        color: isDark
            ? c.secondary.withValues(alpha: 0.35)
            : c.foreground.withValues(alpha: 0.025),
        borderRadius: const BorderRadius.only(
          topRight: Radius.circular(AppRadius.sm),
          bottomRight: Radius.circular(AppRadius.sm),
        ),
        border: Border(left: BorderSide(color: railColor, width: 2.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            expanded: expanded,
            label: '${header.badge}: ${header.headline}',
            child: InkWell(
              key: Key('subagent_row_${entry.id}'),
            borderRadius: BorderRadius.circular(4),
            onTap: () {
              final nextOpen = !expanded;
              if (searchReveal && !nextOpen) {
                onDismissSearchReveal?.call();
                if (baseOpen) onToggle(false);
                return;
              }
              onToggle(nextOpen);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 38),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 6, 6),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final maxW = constraints.maxWidth.isFinite
                        ? constraints.maxWidth
                        : 360.0;
                    final compactMetaBelow = maxW < 300.0 && textScale >= 1.5;
                    final badgeMaxW = (maxW * 0.28).clamp(52.0, 96.0);
                    final stepMaxW = (maxW * 0.18).clamp(36.0, 60.0);
                    final statusMaxW = (maxW * 0.18).clamp(40.0, 64.0);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            if (running)
                              RunningPulseDot(color: c.running, size: 11)
                            else if (failed)
                              Icon(Icons.error_outline,
                                  size: 15, color: c.destructive)
                            else
                              Icon(Icons.account_tree_outlined,
                                  size: 15, color: c.foregroundSubtle),
                            const SizedBox(width: 6),
                            ConstrainedBox(
                              constraints: BoxConstraints(maxWidth: badgeMaxW),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 5, vertical: 1.5),
                                decoration: BoxDecoration(
                                  color: running
                                      ? c.running.withValues(alpha: 0.14)
                                      : (failed
                                          ? c.destructive
                                              .withValues(alpha: 0.12)
                                          : c.secondary),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  header.badge,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    fontWeight: FontWeight.w600,
                                    color: running
                                        ? c.running
                                        : (failed
                                            ? c.destructive
                                            : c.foregroundSubtle),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: running
                                  ? ShimmerText(
                                      text: header.headline,
                                      maxLines: 1,
                                      style: TextStyle(
                                        fontSize: AppType.uiBase,
                                        fontWeight: FontWeight.w500,
                                        color: titleColor,
                                      ),
                                    )
                                  : Text(
                                      header.headline,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: AppType.uiBase,
                                        fontWeight: FontWeight.w500,
                                        color: titleColor,
                                      ),
                                    ),
                            ),
                            if (!compactMetaBelow && stepCount > 0) ...[
                              const SizedBox(width: 6),
                              ConstrainedBox(
                                constraints: BoxConstraints(maxWidth: stepMaxW),
                                child: Text(
                                  s.subagentStepsCount(stepCount),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      color: c.foregroundSubtlest),
                                ),
                              ),
                            ],
                            if (!compactMetaBelow && showStatus) ...[
                              const SizedBox(width: 6),
                              ConstrainedBox(
                                constraints:
                                    BoxConstraints(maxWidth: statusMaxW),
                                child: Text(
                                  s.localizeToolStatus(effectiveStatus!),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    fontWeight: FontWeight.w500,
                                    color: failed ? c.destructive : c.running,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(width: 2),
                            Icon(
                              expanded ? Icons.expand_less : Icons.expand_more,
                              size: 16,
                              color: c.foregroundSubtlest,
                            ),
                          ],
                        ),
                        if (compactMetaBelow && (stepCount > 0 || showStatus))
                          Padding(
                            padding: const EdgeInsets.only(
                                left: 21, top: 3, right: 4),
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 2,
                              children: [
                                if (stepCount > 0)
                                  Text(
                                    s.subagentStepsCount(stepCount),
                                    style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.foregroundSubtlest),
                                  ),
                                if (showStatus)
                                  Text(
                                    s.localizeToolStatus(effectiveStatus!),
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontWeight: FontWeight.w500,
                                      color: failed ? c.destructive : c.running,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        if (collapsedSubline != null &&
                            collapsedSubline.isNotEmpty)
                          Padding(
                            key: Key('subagent_live_${entry.id}'),
                            padding: const EdgeInsets.only(
                                left: 21, top: 3, right: 4),
                            child: Text(
                              collapsedSubline,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: running
                                    ? c.running.withValues(alpha: 0.9)
                                    : c.foregroundSubtlest,
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
          ),
          AnimatedSize(
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 300),
            curve: Curves.easeInOutCubic,
            alignment: Alignment.topCenter,
            clipBehavior: Clip.antiAlias,
            child: expanded
                ? Padding(
                    key: Key('subagent_drawer_${entry.id}'),
                    padding: const EdgeInsets.fromLTRB(10, 0, 8, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Divider(
                            height: 1,
                            thickness: 0.5,
                            color: c.border.withValues(alpha: 0.6)),
                        const SizedBox(height: 6),
                        if (!hasAnyDetail)
                          Text(
                            running
                                ? s.subagentNoDetailsYet
                                : s.subagentNoDetailsFinished,
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest),
                          )
                        else ...[
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 260),
                            child: SingleChildScrollView(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (toolStepsSummary != null)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 6),
                                      child: Row(
                                        children: [
                                          Icon(Icons.layers_outlined,
                                              size: 13,
                                              color: c.foregroundSubtlest),
                                          const SizedBox(width: 5),
                                          Expanded(
                                            child: Text(
                                              toolStepsSummary,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: AppType.uiXs,
                                                fontWeight: FontWeight.w500,
                                                color: c.foregroundSubtle,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  if (steps.isEmpty && activityText.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 6),
                                      child: Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Padding(
                                            padding:
                                                const EdgeInsets.only(top: 1.5),
                                            child: Icon(
                                              Icons.bolt_outlined,
                                              size: 13,
                                              color: running
                                                  ? c.running
                                                  : c.foregroundSubtlest,
                                            ),
                                          ),
                                          const SizedBox(width: 5),
                                          Expanded(
                                            child: Text(
                                              activityText,
                                              style: TextStyle(
                                                fontSize: AppType.uiXs,
                                                color: running
                                                    ? c.running
                                                    : c.foregroundSubtle,
                                                height: 1.4,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  if (promptText.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 6),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            s.subagentPromptHeading,
                                            style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              fontWeight: FontWeight.w600,
                                              color: c.foregroundSubtlest,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            promptText,
                                            maxLines: 3,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              color: c.foregroundSubtle,
                                              height: 1.45,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  if (steps.isNotEmpty) ...[
                                    Text(
                                      s.subagentStepsHeading,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w600,
                                        color: c.foregroundSubtlest,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    for (final step in steps)
                                      _SubagentStepTile(
                                        step: step,
                                        strings: s,
                                        compact: true,
                                        parentRunning: running,
                                      ),
                                  ],
                                  if (showSeparateResult) ...[
                                    const SizedBox(height: 6),
                                    Text(
                                      s.subagentResultHeading,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w600,
                                        color: failed
                                            ? c.destructive
                                            : c.foregroundSubtlest,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      resultText,
                                      maxLines: 8,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: failed
                                            ? c.destructive
                                            : c.foregroundSubtle,
                                        height: 1.45,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Align(
                            alignment: Alignment.centerRight,
                            child: InkWell(
                              key: Key('subagent_inspect_${entry.id}'),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              onTap: () => _openDetailSheet(
                                  context, header, running, failed),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 4),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      s.subagentInspectFull,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w500,
                                        color: c.brandAccentBright,
                                      ),
                                    ),
                                    const SizedBox(width: 3),
                                    Icon(Icons.open_in_full,
                                        size: 12, color: c.brandAccentBright),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _SubagentStepTile extends StatelessWidget {
  const _SubagentStepTile({
    required this.step,
    required this.strings,
    required this.compact,
    required this.parentRunning,
  });

  final SubagentStepEntry step;
  final KiteonStrings strings;
  final bool compact;
  final bool parentRunning;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final stepFailed = isToolFailedOrDenied(step.status);
    final stepRunning = parentRunning &&
        (step.status?.toLowerCase() == 'in_progress' ||
            step.status?.toLowerCase() == 'running');

    final IconData icon;
    final Color iconColor;
    final String primaryText;
    if (step.kind == 'tool') {
      final synthetic = TimelineEntry(
        id: step.id,
        seq: 0,
        kind: TimelineEntryKind.toolCall,
        title: step.title,
        toolKind: step.toolKind,
        status: step.status,
      );
      icon = _iconForToolBucket(classifyToolActionBucket(synthetic));
      iconColor = stepRunning
          ? c.running
          : (stepFailed ? c.destructive : c.foregroundSubtlest);
      primaryText = formatCleanToolTitle(synthetic, strings);
    } else if (step.kind == 'thought') {
      icon = Icons.psychology_outlined;
      iconColor = c.foregroundSubtlest;
      primaryText = (step.text ?? '').trim();
    } else if (step.kind == 'error') {
      icon = Icons.error_outline;
      iconColor = c.destructive;
      primaryText = (step.text ?? '').trim();
    } else {
      icon = Icons.chat_bubble_outline;
      iconColor = c.foregroundSubtle;
      primaryText = (step.text ?? '').trim();
    }

    if (primaryText.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 13, color: iconColor),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  primaryText,
                  maxLines: compact ? (step.kind == 'message' ? 3 : 1) : null,
                  overflow:
                      compact ? TextOverflow.ellipsis : TextOverflow.visible,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    color: step.kind == 'error' || stepFailed
                        ? c.destructive
                        : (step.kind == 'message'
                            ? c.foreground
                            : c.foregroundSubtle),
                    height: 1.4,
                  ),
                ),
                if (!compact &&
                    step.kind == 'tool' &&
                    step.text != null &&
                    step.text!.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 4),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(4),
                        border:
                            Border.all(color: c.border.withValues(alpha: 0.6)),
                      ),
                      child: Text(
                        step.text!.trim(),
                        maxLines: 6,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontFamily: 'monospace',
                          color: c.foregroundSubtlest,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Full-height modal sheet for inspecting a subagent's prompt, chronological
/// steps, and full Markdown output comfortably on narrow mobile viewports.
/// Automatically updates live when [liveListenable] and [liveResolver] are provided,
/// rebuilding only when this subagent's own entry or running state changes.
class SubagentDetailSheet extends StatefulWidget {
  const SubagentDetailSheet({
    super.key,
    required this.entry,
    required this.badge,
    required this.headline,
    required this.running,
    required this.failed,
    required this.strings,
    required this.codeHighlightEnabled,
    this.liveListenable,
    this.liveResolver,
    this.embedded = false,
  });

  final TimelineEntry entry;
  final String badge;
  final String headline;
  final bool running;
  final bool failed;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final Listenable? liveListenable;
  final SubagentLiveResolver? liveResolver;
  final bool embedded;

  @override
  State<SubagentDetailSheet> createState() => _SubagentDetailSheetState();
}

class _SubagentDetailSheetState extends State<SubagentDetailSheet> {
  late TimelineEntry _curEntry;
  late String _curBadge;
  late String _curHeadline;
  late bool _curRunning;
  late bool _curFailed;

  @override
  void initState() {
    super.initState();
    _syncFromResolver(notify: false);
    widget.liveListenable?.addListener(_onLiveChanged);
  }

  @override
  void didUpdateWidget(covariant SubagentDetailSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.liveListenable != widget.liveListenable) {
      oldWidget.liveListenable?.removeListener(_onLiveChanged);
      widget.liveListenable?.addListener(_onLiveChanged);
    }
    _syncFromResolver(notify: false);
  }

  @override
  void dispose() {
    widget.liveListenable?.removeListener(_onLiveChanged);
    super.dispose();
  }

  void _onLiveChanged() {
    if (!mounted) return;
    _syncFromResolver(notify: true);
  }

  static bool _subagentEntriesEqual(TimelineEntry a, TimelineEntry b) {
    if (identical(a, b)) return true;
    if (a.id != b.id ||
        a.seq != b.seq ||
        a.status != b.status ||
        a.title != b.title ||
        a.rawOutput != b.rawOutput) {
      return false;
    }
    final sa = a.subagent;
    final sb = b.subagent;
    if (identical(sa, sb)) return true;
    if (sa == null || sb == null) return false;
    if (sa.id != sb.id ||
        sa.status != sb.status ||
        sa.title != sb.title ||
        sa.agentType != sb.agentType ||
        sa.description != sb.description ||
        sa.subtitle != sb.subtitle ||
        sa.prompt != sb.prompt ||
        sa.currentActivity != sb.currentActivity ||
        sa.result != sb.result ||
        sa.effectiveStepCount != sb.effectiveStepCount ||
        sa.steps.length != sb.steps.length) {
      return false;
    }
    for (var i = 0; i < sa.steps.length; i++) {
      final stA = sa.steps[i];
      final stB = sb.steps[i];
      if (stA.id != stB.id ||
          stA.kind != stB.kind ||
          stA.status != stB.status ||
          stA.title != stB.title ||
          stA.text != stB.text) {
        return false;
      }
    }
    return true;
  }

  void _syncFromResolver({required bool notify}) {
    final resolver = widget.liveResolver;
    final resolved = resolver != null ? resolver(widget.entry) : null;
    final nextEntry = resolved?.entry ?? widget.entry;
    final nextTurnRunning = resolved?.turnRunning ?? widget.running;
    final nextStatus = nextEntry.subagent?.status ?? nextEntry.status;
    final nextFailed = resolved != null
        ? isToolFailedOrDenied(nextStatus)
        : widget.failed;
    final nextRunning = resolved != null
        ? isToolRunningStatus(nextStatus, turnRunning: nextTurnRunning)
        : widget.running;
    final nextHeader = resolved != null
        ? formatSubagentHeader(nextEntry, widget.strings)
        : (badge: widget.badge, headline: widget.headline);

    if (!notify) {
      _curEntry = nextEntry;
      _curBadge = nextHeader.badge;
      _curHeadline = nextHeader.headline;
      _curRunning = nextRunning;
      _curFailed = nextFailed;
      return;
    }

    if (nextRunning == _curRunning &&
        nextFailed == _curFailed &&
        nextHeader.badge == _curBadge &&
        nextHeader.headline == _curHeadline &&
        _subagentEntriesEqual(_curEntry, nextEntry)) {
      return;
    }
    setState(() {
      _curEntry = nextEntry;
      _curBadge = nextHeader.badge;
      _curHeadline = nextHeader.headline;
      _curRunning = nextRunning;
      _curFailed = nextFailed;
    });
  }

  Widget _buildSheetContent(
    BuildContext context, {
    required TimelineEntry curEntry,
    required String curBadge,
    required String curHeadline,
    required bool curRunning,
    required bool curFailed,
  }) {
    final c = context.colors;
    final s = widget.strings;
    final sub = curEntry.subagent;
    final steps = sub?.steps ?? const <SubagentStepEntry>[];
    final promptText = sub?.prompt?.trim() ?? '';
    final activityText = (sub?.currentActivity?.trim().isNotEmpty == true)
        ? sub!.currentActivity!.trim()
        : (sub?.subtitle?.trim() ?? '');
    final resultText = (sub?.result?.trim().isNotEmpty == true)
        ? sub!.result!.trim()
        : (curEntry.rawOutput?.trim() ?? '');
    final summaryLine = summarizeSubagentToolSteps(steps, s);

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: widget.embedded
              ? const EdgeInsets.fromLTRB(12, 8, 8, 8)
              : const EdgeInsets.fromLTRB(16, 0, 12, 10),
          child: Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: curRunning
                      ? c.running.withValues(alpha: 0.14)
                      : (curFailed
                          ? c.destructive.withValues(alpha: 0.12)
                          : c.secondary),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  curBadge,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    fontWeight: FontWeight.w600,
                    color: curRunning
                        ? c.running
                        : (curFailed ? c.destructive : c.foregroundSubtle),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  curHeadline,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: AppType.uiBase, fontWeight: FontWeight.w600),
                ),
              ),
              if (resultText.isNotEmpty)
                IconButton(
                  tooltip: s.copyOutputTooltip,
                  icon: Icon(Icons.copy_outlined,
                      size: 18, color: c.foregroundSubtle),
                  onPressed: () {
                    unawaited(
                        Clipboard.setData(ClipboardData(text: resultText))
                            .catchError((Object _) {}));
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      SnackBar(
                          content: Text(s.outputCopied),
                          duration: const Duration(seconds: 1)),
                    );
                  },
                ),
            ],
          ),
        ),
        Divider(height: 1, thickness: 0.6, color: c.border),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              if (summaryLine != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Row(
                    children: [
                      Icon(Icons.layers_outlined,
                          size: 14, color: c.foregroundSubtlest),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          summaryLine,
                          style: TextStyle(
                              fontSize: AppType.uiCaption,
                              color: c.foregroundSubtle),
                        ),
                      ),
                    ],
                  ),
                ),
              if (steps.isEmpty && activityText.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Icon(
                          Icons.bolt_outlined,
                          size: 14,
                          color: curRunning ? c.running : c.foregroundSubtlest,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          activityText,
                          style: TextStyle(
                            fontSize: AppType.uiCaption,
                            color: curRunning ? c.running : c.foregroundSubtle,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (promptText.isNotEmpty) ...[
                Text(
                  s.subagentPromptHeading,
                  style: TextStyle(
                    fontSize: AppType.uiCaption,
                    fontWeight: FontWeight.w600,
                    color: c.foregroundSubtlest,
                  ),
                ),
                const SizedBox(height: 4),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: c.surface,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: c.border),
                  ),
                  child: SelectableText(
                    promptText,
                    style: TextStyle(
                        fontSize: AppType.uiCaption,
                        color: c.foreground,
                        height: 1.5),
                  ),
                ),
                const SizedBox(height: 14),
              ],
              if (steps.isNotEmpty) ...[
                Text(
                  '${s.subagentStepsHeading} (${sub?.effectiveStepCount ?? steps.length})',
                  style: TextStyle(
                    fontSize: AppType.uiCaption,
                    fontWeight: FontWeight.w600,
                    color: c.foregroundSubtlest,
                  ),
                ),
                const SizedBox(height: 6),
                for (final step in steps)
                  _SubagentStepTile(
                    step: step,
                    strings: s,
                    compact: false,
                    parentRunning: curRunning,
                  ),
                const SizedBox(height: 14),
              ],
              if (resultText.isNotEmpty) ...[
                Text(
                  s.subagentResultHeading,
                  style: TextStyle(
                    fontSize: AppType.uiCaption,
                    fontWeight: FontWeight.w600,
                    color: curFailed ? c.destructive : c.foregroundSubtlest,
                  ),
                ),
                const SizedBox(height: 6),
                KiteonMarkdownView(
                  data: resultText,
                  strings: s,
                  streaming: curRunning,
                  codeHighlightEnabled: widget.codeHighlightEnabled,
                ),
              ],
            ],
          ),
        ),
      ],
    );

    if (widget.embedded) {
      return KeyedSubtree(
        key: Key('subagent_inspector_body_${widget.entry.id}'),
        child: content,
      );
    }

    return FractionallySizedBox(
      heightFactor: 0.85,
      child: SafeArea(
        key: Key('subagent_detail_sheet_${widget.entry.id}'),
        top: false,
        child: content,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return _buildSheetContent(
      context,
      curEntry: _curEntry,
      curBadge: _curBadge,
      curHeadline: _curHeadline,
      curRunning: _curRunning,
      curFailed: _curFailed,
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

/// Quiet collapsible group for >= 2 consecutive non-subagent tool calls across
/// categories (web fetches, file reads, searches, file edits, shell commands,
/// todo updates, helper tools, and optionally failed calls).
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
    required this.manualOpen,
    required this.toolOpenMap,
    required this.onToggleGroup,
    required this.onToggleTool,
    required this.onOpenFullDiff,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.searchDismissedKeys = const <String>{},
    this.groupDismissKey,
    this.onDismissSearchReveal,
  });

  final ToolGroupWorkUnit unit;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final Set<int> matchedEntryIndices;
  final int activeSearchEntryIdx;
  final EntryKeyResolver entryKeyResolver;
  final DiffTotalsResolver cachedDiffTotals;
  final LocationsFilter locationsFilter;
  final bool? manualOpen;
  final Map<String, bool> toolOpenMap;
  final ValueChanged<bool> onToggleGroup;
  final void Function(String toolStateKey, bool nextOpen) onToggleTool;
  final void Function(String path) onOpenFullDiff;
  final Set<String> searchDismissedKeys;
  final String? groupDismissKey;
  final void Function(String key)? onDismissSearchReveal;

  IconData _groupIcon() {
    final activeBuckets = unit.bucketCounts.entries
        .where((e) => e.value > 0)
        .map((e) => e.key)
        .toList(growable: false);
    if (activeBuckets.length == 1) {
      return _iconForToolBucket(activeBuckets.single);
    }
    if (unit.kind == ToolGroupKind.explore) return Icons.search_outlined;
    if (unit.kind == ToolGroupKind.edit) return Icons.edit_note_outlined;
    if (unit.kind == ToolGroupKind.terminal) return Icons.terminal_outlined;
    return Icons.layers_outlined;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = strings;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final items = unit.items;
    final effectiveGroupDismissKey =
        groupDismissKey ?? 'group::${unit.groupKey}';
    final rawSearchReveal = items.any((it) => it.index == activeSearchEntryIdx);
    final searchReveal = rawSearchReveal &&
        !searchDismissedKeys.contains(effectiveGroupDismissKey);
    final baseOpen = manualOpen ??
        (toolDetailsDisplayMode == ToolDetailsDisplayMode.expanded);
    final expanded = searchReveal || baseOpen;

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
    var totalAdd = 0;
    var totalDel = 0;
    var hasAnyDiffs = false;
    for (final it in items) {
      if (it.entry.diffs.isNotEmpty) {
        hasAnyDiffs = true;
        final t = cachedDiffTotals(it.entry);
        totalAdd += t.add;
        totalDel += t.del;
      }
    }
    final baseLabel = formatToolGroupSummary(
      unit.bucketCounts,
      s,
      editedFileCount: unit.editedFileCount,
    );
    final activeTitle = activeRunningItem != null
        ? formatCleanToolTitle(activeRunningItem.entry, s)
        : '';
    final label = isRunning && activeTitle.isNotEmpty
        ? '$baseLabel · $activeTitle'
        : baseLabel;
    final icon = _groupIcon();
    final hasFailures = unit.failedCount > 0;
    final iconColor = isRunning
        ? c.running
        : (hasFailures
            ? c.destructive
            : (hasAnyDiffs ? c.foregroundSubtle : c.foregroundSubtlest));
    final titleColor = isRunning
        ? c.running
        : (hasAnyDiffs ? c.foreground : c.foregroundSubtlest);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: expanded,
          label: label,
          child: InkWell(
            key: Key('tool_group_${unit.groupKey}'),
          borderRadius: BorderRadius.circular(4),
          onTap: () {
            final nextOpen = !expanded;
            if (searchReveal && !nextOpen) {
              onDismissSearchReveal?.call(effectiveGroupDismissKey);
              if (baseOpen) onToggleGroup(false);
              return;
            }
            onToggleGroup(nextOpen);
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
              child: Row(
                children: [
                  Icon(icon, size: 15, color: iconColor),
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
                              fontWeight: hasAnyDiffs
                                  ? FontWeight.w500
                                  : FontWeight.w400,
                              color: titleColor,
                            ),
                          ),
                  ),
                  if (hasFailures) ...[
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 72),
                      child: Text(
                        s.toolGroupFailedBadge(unit.failedCount),
                        key: Key('tool_group_failed_${unit.groupKey}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w600,
                          color: c.destructive,
                        ),
                      ),
                    ),
                  ],
                  if (totalAdd > 0 || totalDel > 0)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 88),
                      child: _DiffCountLabel(add: totalAdd, del: totalDel),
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
        ),
        AnimatedSize(
          duration:
              reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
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
                            final toolDismissKey = 'tool::$stateKey';
                            return KeyedSubtree(
                              key: entryKeyResolver(item.entry, item.index),
                              child: SearchHighlightFrame(
                                isMatched:
                                    matchedEntryIndices.contains(item.index),
                                isActiveMatch:
                                    item.index == activeSearchEntryIdx,
                                child: QuietToolRow(
                                  key: ValueKey('tool_widget_$stateKey'),
                                  entry: item.entry,
                                  turnRunning: turnRunning,
                                  strings: s,
                                  codeHighlightEnabled: codeHighlightEnabled,
                                  toolDetailsDisplayMode:
                                      toolDetailsDisplayMode,
                                  isSearchTarget:
                                      item.index == activeSearchEntryIdx,
                                  searchDismissed: searchDismissedKeys
                                      .contains(toolDismissKey),
                                  onDismissSearchReveal:
                                      onDismissSearchReveal != null
                                          ? () => onDismissSearchReveal!(
                                              toolDismissKey)
                                          : null,
                                  manualOpen: toolOpenMap[stateKey],
                                  cachedDiffTotals: cachedDiffTotals,
                                  locationsFilter: locationsFilter,
                                  onToggle: (next) =>
                                      onToggleTool(stateKey, next),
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

/// Collapsed-turn file-change summary row merging >= 2 diff-bearing edits into
/// one scannable header (`Edited N files (M edits) +add -del`).
///
/// - When all edits target a single file, expanding reveals that file's merged
///   [InlineDiffPreview] in one tap.
/// - When edits span multiple files, expanding reveals one merged row per file;
///   tapping any file row reveals its combined inline diff and full-diff button.
class TurnDiffSummaryGroupRow extends StatelessWidget {
  const TurnDiffSummaryGroupRow({
    super.key,
    required this.summaryStateKey,
    required this.items,
    required this.turnRunning,
    required this.strings,
    required this.codeHighlightEnabled,
    required this.matchedEntryIndices,
    required this.activeSearchEntryIdx,
    required this.entryKeyResolver,
    required this.cachedDiffTotals,
    required this.manualOpen,
    required this.toolOpenMap,
    required this.onToggleSummary,
    required this.onToggleTool,
    required this.onOpenFullDiff,
    this.toolDetailsDisplayMode = ToolDetailsDisplayMode.smart,
    this.searchDismissedKeys = const <String>{},
    this.summaryDismissKey,
    this.onDismissSearchReveal,
  });

  final String summaryStateKey;
  final List<IndexedTimelineEntry> items;
  final bool turnRunning;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final ToolDetailsDisplayMode toolDetailsDisplayMode;
  final Set<int> matchedEntryIndices;
  final int activeSearchEntryIdx;
  final EntryKeyResolver entryKeyResolver;
  final DiffTotalsResolver cachedDiffTotals;
  final bool? manualOpen;
  final Map<String, bool> toolOpenMap;
  final ValueChanged<bool> onToggleSummary;
  final void Function(String toolStateKey, bool nextOpen) onToggleTool;
  final void Function(String path) onOpenFullDiff;
  final Set<String> searchDismissedKeys;
  final String? summaryDismissKey;
  final void Function(String key)? onDismissSearchReveal;

  ({int add, int del}) _fileDiffTotals(MergedFileChangeGroup fg) {
    final allSinglePath = fg.entries.every(
      (e) => e.entry.diffs
          .every((d) => normalizeToolFilePath(d.path) == fg.normalizedPath),
    );
    if (allSinglePath) {
      var add = 0;
      var del = 0;
      for (final e in fg.entries) {
        final t = cachedDiffTotals(e.entry);
        add += t.add;
        del += t.del;
      }
      return (add: add, del: del);
    }
    var add = 0;
    var del = 0;
    for (final d in fg.diffs) {
      final u = computeUnifiedDiffCached(d.oldText, d.newText);
      add += u.additions;
      del += u.deletions;
    }
    return (add: add, del: del);
  }

  List<({String text, bool failed})> _entryOutputsFor(
      List<IndexedTimelineEntry> entries) {
    final out = <({String text, bool failed})>[];
    for (final item in entries) {
      final text = item.entry.rawOutput?.trim() ?? '';
      if (text.isEmpty) continue;
      out.add((text: text, failed: isToolFailedOrDenied(item.entry.status)));
    }
    return out;
  }

  bool _hasRenderableDiffLines(List<DiffContent> diffs) {
    for (final d in diffs) {
      if ((d.oldText ?? '') != d.newText) return true;
      if (d.oldText == null && d.newText.isNotEmpty) return true;
    }
    return false;
  }

  Widget _buildOutputsSection(
      AppColors c, KiteonStrings s, List<({String text, bool failed})> outputs) {
    if (outputs.isEmpty) return const SizedBox.shrink();
    final hasAnyFailed = outputs.any((o) => o.failed);
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(
          color: hasAnyFailed
              ? c.destructive.withValues(alpha: 0.45)
              : c.border.withValues(alpha: 0.7),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            s.toolOutputHeading,
            style: TextStyle(
              fontSize: AppType.uiXs,
              fontWeight: FontWeight.w600,
              color: hasAnyFailed ? c.destructive : c.foregroundSubtlest,
            ),
          ),
          const SizedBox(height: 4),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 160),
            child: SingleChildScrollView(
              child: SelectableText(
                outputs.map((o) => o.text).join('\n---\n'),
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  fontFamily: 'monospace',
                  color: hasAnyFailed ? c.destructive : c.foregroundSubtle,
                  height: 1.45,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNoLineChangesNote(AppColors c, KiteonStrings s) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Text(
        s.noLineChanges,
        style: TextStyle(
          fontSize: AppType.uiXs,
          color: c.foregroundSubtlest,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = strings;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final fileGroups =
        buildMergedFileChangeGroups(items, turnRunning: turnRunning);
    final effectiveDismissKey = summaryDismissKey ?? 'group::$summaryStateKey';
    final anyMatched =
        items.any((it) => matchedEntryIndices.contains(it.index));
    final rawSearchReveal = items.any((it) => it.index == activeSearchEntryIdx);
    final searchReveal =
        rawSearchReveal && !searchDismissedKeys.contains(effectiveDismissKey);
    final baseOpen = manualOpen ??
        (toolDetailsDisplayMode == ToolDetailsDisplayMode.expanded);
    final expanded = searchReveal || baseOpen;

    var totalAdd = 0;
    var totalDel = 0;
    var failedCount = 0;
    var isRunning = false;
    for (final it in items) {
      final t = cachedDiffTotals(it.entry);
      totalAdd += t.add;
      totalDel += t.del;
      if (isToolFailedOrDenied(it.entry.status)) failedCount += 1;
      if (turnRunning &&
          isToolRunningStatus(it.entry.status, turnRunning: true)) {
        isRunning = true;
      }
    }

    final headerTitle = fileGroups.length == 1
        ? s.turnDiffSummarySingleFile(fileGroups.single.fileName, items.length)
        : (fileGroups.length >= 2
            ? s.turnDiffSummaryMultiFiles(fileGroups.length, items.length)
            : s.toolBucketSingleFileEdit(items.length, 0));

    final iconColor = isRunning
        ? c.running
        : (failedCount > 0 ? c.destructive : c.foregroundSubtle);
    final titleColor = isRunning ? c.running : c.foreground;

    final header = Semantics(
      button: true,
      expanded: expanded,
      label: headerTitle,
      child: InkWell(
        key: Key('turn_diff_summary_$summaryStateKey'),
      borderRadius: BorderRadius.circular(4),
      onTap: () {
        final nextOpen = !expanded;
        if (searchReveal && !nextOpen) {
          onDismissSearchReveal?.call(effectiveDismissKey);
          if (baseOpen) onToggleSummary(false);
          return;
        }
        onToggleSummary(nextOpen);
      },
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 36),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
          child: Row(
            children: [
              Icon(Icons.edit_note_outlined, size: 15, color: iconColor),
              const SizedBox(width: 7),
              Expanded(
                child: isRunning
                    ? ShimmerText(
                        text: headerTitle,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: AppType.uiBase,
                          fontWeight: FontWeight.w500,
                          color: c.running,
                        ),
                      )
                    : Text(
                        headerTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiBase,
                          fontWeight: FontWeight.w500,
                          color: titleColor,
                        ),
                      ),
              ),
              if (failedCount > 0) ...[
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 72),
                  child: Text(
                    s.toolGroupFailedBadge(failedCount),
                    key: Key('turn_diff_summary_failed_$summaryStateKey'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w600,
                      color: c.destructive,
                    ),
                  ),
                ),
              ],
              if (totalAdd > 0 || totalDel > 0)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 88),
                  child: _DiffCountLabel(add: totalAdd, del: totalDel),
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
    );

    // Single-file case: one tap reveals the merged inline diff directly.
    if (fileGroups.length <= 1) {
      final anchorItem = items.firstWhere(
        (it) => it.index == activeSearchEntryIdx,
        orElse: () => items.first,
      );
      final combinedDiffs = fileGroups.isNotEmpty
          ? fileGroups.single.diffs
          : [for (final it in items) ...it.entry.diffs];
      final entryOutputs = _entryOutputsFor(items);
      final hasRenderableDiff = _hasRenderableDiffLines(combinedDiffs);
      return KeyedSubtree(
        key: entryKeyResolver(anchorItem.entry, anchorItem.index),
        child: SearchHighlightFrame(
          isMatched: anyMatched,
          isActiveMatch: rawSearchReveal,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              header,
              AnimatedSize(
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 300),
                curve: Curves.easeInOutCubic,
                alignment: Alignment.topCenter,
                clipBehavior: Clip.antiAlias,
                child: expanded
                    ? Padding(
                        padding:
                            const EdgeInsets.only(left: 22, top: 2, bottom: 6),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _buildOutputsSection(c, s, entryOutputs),
                            if (hasRenderableDiff)
                              InlineDiffPreview(
                                diffs: combinedDiffs,
                                strings: s,
                                collapsible: true,
                                codeHighlightEnabled: codeHighlightEnabled,
                                onOpenFullDiff: onOpenFullDiff,
                              )
                            else if (entryOutputs.isEmpty)
                              _buildNoLineChangesNote(c, s),
                          ],
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ),
      );
    }

    // Multi-file case: expanding shows one merged row per file; tapping any
    // file reveals its combined InlineDiffPreview.
    // Assign each GlobalKey anchor fewest-entries-first so shared multi-file
    // patch entries bind to their specific file without stealing a shared row's anchor.
    final anchorByFileIdx = <int, IndexedTimelineEntry>{};
    if (expanded) {
      final attachedEntryIndices = <int>{};
      final fileOrder = List<int>.generate(fileGroups.length, (i) => i)
        ..sort((a, b) =>
            fileGroups[a].entries.length.compareTo(fileGroups[b].entries.length));
      for (final fi in fileOrder) {
        final fg = fileGroups[fi];
        IndexedTimelineEntry? picked;
        for (final e in fg.entries) {
          if (e.index == activeSearchEntryIdx &&
              !attachedEntryIndices.contains(e.index)) {
            picked = e;
            break;
          }
        }
        picked ??= () {
          for (final e in fg.entries) {
            if (!attachedEntryIndices.contains(e.index)) return e;
          }
          return null;
        }();
        if (picked != null) {
          attachedEntryIndices.add(picked.index);
          anchorByFileIdx[fi] = picked;
        }
      }
    }

    final collapsedAnchor = !expanded
        ? items.firstWhere(
            (it) => it.index == activeSearchEntryIdx,
            orElse: () => items.first,
          )
        : null;
    final headerFramed = SearchHighlightFrame(
      isMatched: !expanded && anyMatched,
      isActiveMatch: !expanded && rawSearchReveal,
      child: header,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (collapsedAnchor != null)
          KeyedSubtree(
            key: entryKeyResolver(collapsedAnchor.entry, collapsedAnchor.index),
            child: headerFramed,
          )
        else
          headerFramed,
        AnimatedSize(
          duration:
              reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
          curve: Curves.easeInOutCubic,
          alignment: Alignment.topCenter,
          clipBehavior: Clip.antiAlias,
          child: expanded
              ? Padding(
                  padding: const EdgeInsets.only(left: 14, bottom: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var fi = 0; fi < fileGroups.length; fi++)
                        Builder(
                          builder: (_) {
                            final fg = fileGroups[fi];
                            final fileStateKey =
                                '$summaryStateKey::file::${fg.normalizedPath}';
                            final fileDismissKey = 'tool::$fileStateKey';
                            final fgMatched = fg.entries.any(
                                (e) => matchedEntryIndices.contains(e.index));
                            final fgActive = fg.entries
                                .any((e) => e.index == activeSearchEntryIdx);
                            final fgSearchReveal = fgActive &&
                                !searchDismissedKeys.contains(fileDismissKey);
                            final fgDefaultOpen =
                                switch (toolDetailsDisplayMode) {
                              ToolDetailsDisplayMode.smart => fg.hasFailure,
                              ToolDetailsDisplayMode.collapsed => false,
                              ToolDetailsDisplayMode.expanded => true,
                            };
                            final fgBaseOpen =
                                toolOpenMap[fileStateKey] ?? fgDefaultOpen;
                            final fgExpanded = fgSearchReveal || fgBaseOpen;
                            final totals = _fileDiffTotals(fg);
                            final entryOutputs = _entryOutputsFor(fg.entries);
                            final hasRenderableDiff =
                                _hasRenderableDiffLines(fg.diffs);
                            final fgLabel = fg.editCount > 1
                                ? '${fg.displayPath} · ${s.editCountCompact(fg.editCount)}'
                                : fg.displayPath;
                            final anchor = anchorByFileIdx[fi];

                            final fileTile = SearchHighlightFrame(
                              isMatched: fgMatched,
                              isActiveMatch: fgActive,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Semantics(
                                    button: true,
                                    expanded: fgExpanded,
                                    label: fgLabel,
                                    child: InkWell(
                                      key: Key(
                                          'turn_diff_file_${fg.normalizedPath}'),
                                    borderRadius: BorderRadius.circular(4),
                                    onTap: () {
                                      final nextOpen = !fgExpanded;
                                      if (fgSearchReveal && !nextOpen) {
                                        onDismissSearchReveal
                                            ?.call(fileDismissKey);
                                        if (fgBaseOpen) {
                                          onToggleTool(fileStateKey, false);
                                        }
                                        return;
                                      }
                                      onToggleTool(fileStateKey, nextOpen);
                                    },
                                    child: ConstrainedBox(
                                      constraints:
                                          const BoxConstraints(minHeight: 36),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 2, vertical: 6),
                                        child: Row(
                                          children: [
                                            Icon(
                                              Icons.description_outlined,
                                              size: 14,
                                              color: fg.isRunning
                                                  ? c.running
                                                  : (fg.hasFailure
                                                      ? c.destructive
                                                      : c.foregroundSubtle),
                                            ),
                                            const SizedBox(width: 7),
                                            Expanded(
                                              child: Text(
                                                fgLabel,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: AppType.uiBase,
                                                  fontWeight: FontWeight.w500,
                                                  color: fg.hasFailure
                                                      ? c.destructive
                                                      : c.foreground,
                                                ),
                                              ),
                                            ),
                                            if (totals.add > 0 ||
                                                totals.del > 0)
                                              ConstrainedBox(
                                                constraints:
                                                    const BoxConstraints(
                                                        maxWidth: 84),
                                                child: _DiffCountLabel(
                                                    add: totals.add,
                                                    del: totals.del),
                                              ),
                                            const SizedBox(width: 2),
                                            Icon(
                                              fgExpanded
                                                  ? Icons.expand_less
                                                  : Icons.expand_more,
                                              size: 15,
                                              color: c.foregroundSubtlest,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  ),
                                  AnimatedSize(
                                    duration: reduceMotion
                                        ? Duration.zero
                                        : const Duration(milliseconds: 300),
                                    curve: Curves.easeInOutCubic,
                                    alignment: Alignment.topCenter,
                                    clipBehavior: Clip.antiAlias,
                                    child: fgExpanded
                                        ? Padding(
                                            padding: const EdgeInsets.only(
                                                left: 20, top: 2, bottom: 6),
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                _buildOutputsSection(
                                                    c, s, entryOutputs),
                                                if (hasRenderableDiff)
                                                  InlineDiffPreview(
                                                    diffs: fg.diffs,
                                                    strings: s,
                                                    collapsible: true,
                                                    codeHighlightEnabled:
                                                        codeHighlightEnabled,
                                                    onOpenFullDiff:
                                                        onOpenFullDiff,
                                                  )
                                                else if (entryOutputs.isEmpty)
                                                  _buildNoLineChangesNote(c, s),
                                              ],
                                            ),
                                          )
                                        : const SizedBox.shrink(),
                                  ),
                                ],
                              ),
                            );

                            if (anchor != null) {
                              return KeyedSubtree(
                                key:
                                    entryKeyResolver(anchor.entry, anchor.index),
                                child: fileTile,
                              );
                            }
                            return fileTile;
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
