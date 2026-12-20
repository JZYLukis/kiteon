import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/ui_prefs.dart';
import 'conversation_diff_summary_row.dart';
import 'conversation_subagent_widgets.dart';
import 'conversation_tool_widgets.dart';
import 'conversation_turn_model.dart';
import 'conversation_turn_shared.dart';
import 'markdown_view.dart';
import 'motion.dart';

export 'conversation_diff_summary_row.dart' show TurnDiffSummaryGroupRow;
export 'conversation_subagent_widgets.dart'
    show SubagentDetailSheet, SubagentRow;
export 'conversation_tool_widgets.dart' show QuietToolGroupRow, QuietToolRow;
export 'conversation_turn_shared.dart'
    show
        DiffTotalsResolver,
        EntryKeyResolver,
        InlineSegmentDivider,
        LightAnchorUserBubble,
        LocationsFilter,
        SearchHighlightFrame,
        SubagentLiveResolver;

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
    this.onOpenWorkItem,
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
  final void Function(String itemNumber)? onOpenWorkItem;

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
                    widget.onToggleTurn(
                        isRunning: running, nextExpanded: false);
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
                      bottom:
                          BorderSide(color: c.border.withValues(alpha: 0.5)),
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
                  onOpenWorkItem: widget.onOpenWorkItem,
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
                    onOpenWorkItem: widget.onOpenWorkItem,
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
      case TimelineEntryKind.interactionReceipt:
      case TimelineEntryKind.userMessage:
      case TimelineEntryKind.activityCard:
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
                      _innerScroll
                          .jumpTo(_innerScroll.position.maxScrollExtent);
                    }
                  });
                }
              },
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 36),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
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
