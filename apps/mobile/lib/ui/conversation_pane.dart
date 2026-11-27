import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/code_highlight.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'conversation_search.dart';
import 'diff_viewer_page.dart';
import 'inline_diff_preview.dart';
import 'markdown_view.dart';
import 'motion.dart';
import 'task_home_model.dart';

/// Rich conversation pane featuring:
/// - Markdown + syntax-highlighted code blocks with copy & language labels
/// - A2 restrained collapse: 2-line shimmering streaming reasoning -> 1-line
///   collapsed summary when done; 1-line compact tool rows; 24-line collapsible
///   inline diffs + one-tap full-screen DiffViewer; slide-in permission banner
///   with inline diff preview
/// - ReDoS-safe in-session search with match navigation
/// - Anchored anti-jump auto-scroll with "Jump to latest" pill
/// - Interactive ACP mode switcher
class ConversationPane extends StatefulWidget {
  const ConversationPane({
    super.key,
    required this.controller,
    required this.promptController,
    required this.strings,
    required this.showBackButton,
    this.codeHighlightEnabled = true,
  });

  final SessionController controller;
  final TextEditingController promptController;
  final KiteonStrings strings;
  final bool showBackButton;
  final bool codeHighlightEnabled;

  @override
  State<ConversationPane> createState() => _ConversationPaneState();
}

class _ConversationPaneState extends State<ConversationPane> {
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();

  bool _sending = false;
  final Set<String> _replyingRequestIds = {};
  final Set<String> _expandedReasoningIds = {};
  final Set<String> _expandedToolIds = {};
  final Set<String> _collapsedDiffToolIds = {};

  bool _searchOpen = false;
  bool _useRegex = false;
  String _searchQuery = '';
  int _activeMatchPos = 0;

  bool _pinnedToBottom = true;
  String? _trackedThreadId;
  int _trackedSeq = 0;
  final Map<String, GlobalKey> _entryKeys = {};
  final Map<String, ({int sig, int add, int del})> _diffTotalsCache = {};

  List<TimelineEntry>? _cachedSearchEntries;
  int _cachedSearchSeq = -1;
  int _cachedSearchLen = -1;
  String _cachedSearchQuery = '';
  bool _cachedSearchUseRegex = false;
  TimelineSearchResult _cachedSearchResult =
      const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0);
  Set<int> _cachedMatchIndexSet = const <int>{};

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    widget.controller.addListener(_onControllerChanged);
    _trackedThreadId = widget.controller.selectedThreadId;
    _trackedSeq = widget.controller.activeTimeline?.lastSeq ?? 0;
  }

  @override
  void didUpdateWidget(covariant ConversationPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      final nextThreadId = widget.controller.selectedThreadId;
      final nextSeq = widget.controller.activeTimeline?.lastSeq ?? 0;
      if (nextThreadId != _trackedThreadId) {
        _resetThreadViewState(nextThreadId, nextSeq);
      } else {
        _trackedSeq = nextSeq;
      }
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _invalidateSearchCache() {
    _cachedSearchEntries = null;
    _cachedSearchSeq = -1;
    _cachedSearchLen = -1;
    _cachedSearchQuery = '';
    _cachedSearchResult = const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0);
    _cachedMatchIndexSet = const <int>{};
  }

  void _resetThreadViewState(String? threadId, int seq) {
    _trackedThreadId = threadId;
    _trackedSeq = seq;
    _searchOpen = false;
    _searchQuery = '';
    _searchController.clear();
    _activeMatchPos = 0;
    _expandedReasoningIds.clear();
    _expandedToolIds.clear();
    _collapsedDiffToolIds.clear();
    _entryKeys.clear();
    _diffTotalsCache.clear();
    _invalidateSearchCache();
    _pinnedToBottom = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _scrollToBottom(animate: false);
    });
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final threadId = widget.controller.selectedThreadId;
    final seq = widget.controller.activeTimeline?.lastSeq ?? 0;
    if (threadId != _trackedThreadId) {
      setState(() => _resetThreadViewState(threadId, seq));
      return;
    }
    if (seq > _trackedSeq) {
      _trackedSeq = seq;
      if (_pinnedToBottom) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _pinnedToBottom) _scrollToBottom(animate: true);
        });
      }
    }
  }

  ({TimelineSearchResult result, Set<int> indexSet}) _memoizedSearch(
    List<TimelineEntry> entries,
    int timelineSeq,
  ) {
    if (!_searchOpen || _searchQuery.trim().isEmpty) {
      return (
        result: const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0),
        indexSet: const <int>{},
      );
    }
    if (identical(_cachedSearchEntries, entries) &&
        _cachedSearchSeq == timelineSeq &&
        _cachedSearchLen == entries.length &&
        _cachedSearchQuery == _searchQuery &&
        _cachedSearchUseRegex == _useRegex) {
      return (result: _cachedSearchResult, indexSet: _cachedMatchIndexSet);
    }
    final res = searchTimelineEntries(entries, _searchQuery, useRegex: _useRegex);
    _cachedSearchEntries = entries;
    _cachedSearchSeq = timelineSeq;
    _cachedSearchLen = entries.length;
    _cachedSearchQuery = _searchQuery;
    _cachedSearchUseRegex = _useRegex;
    _cachedSearchResult = res;
    _cachedMatchIndexSet = res.matchingEntryIndices.toSet();
    return (result: res, indexSet: _cachedMatchIndexSet);
  }

  ({int add, int del}) _cachedDiffTotals(TimelineEntry entry) {
    final sig = Object.hashAll(
      entry.diffs.map((d) => Object.hash(d.path, d.oldText, d.newText)),
    );
    final cacheKey = '${entry.kind.name}:${entry.id}';
    final hit = _diffTotalsCache[cacheKey];
    if (hit != null && hit.sig == sig) {
      return (add: hit.add, del: hit.del);
    }
    final totals = entry.diffs.fold<({int add, int del})>((add: 0, del: 0), (acc, d) {
      final u = computeUnifiedDiff(d.oldText, d.newText);
      return (add: acc.add + u.additions, del: acc.del + u.deletions);
    });
    if (_diffTotalsCache.length >= 256) {
      _diffTotalsCache.remove(_diffTotalsCache.keys.first);
    }
    _diffTotalsCache[cacheKey] = (sig: sig, add: totals.add, del: totals.del);
    return totals;
  }

  String _entryKeyId(TimelineEntry entry, int index) => '${entry.kind.name}:${entry.id}:$index';

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final atBottom = (pos.maxScrollExtent - pos.pixels) <= 80.0;
    if (atBottom != _pinnedToBottom) {
      setState(() => _pinnedToBottom = atBottom);
    }
  }

  void _scrollToBottom({bool animate = true}) {
    if (!_scrollController.hasClients) return;
    final target = _scrollController.position.maxScrollExtent;
    if (animate && !MediaQuery.disableAnimationsOf(context)) {
      _scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    } else {
      _scrollController.jumpTo(target);
    }
  }

  List<DiffContent> _collectThreadDiffs(ThreadTimelineState? timeline) {
    if (timeline == null) return const [];
    final out = <DiffContent>[];
    for (final e in timeline.entries) {
      if (e.diffs.isNotEmpty) out.addAll(e.diffs);
    }
    for (final p in timeline.pendingPermissions) {
      if (p.diffs.isNotEmpty) out.addAll(p.diffs);
    }
    return out;
  }

  void _openFullDiff(List<DiffContent> diffs, {String? initialPath}) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => DiffViewerPage(
          diffs: diffs,
          strings: widget.strings,
          initialPath: initialPath,
          codeHighlightEnabled: widget.codeHighlightEnabled,
        ),
      ),
    );
  }

  void _openModePicker(SessionConfigSnapshot config) {
    if (!widget.controller.isConnected) return;
    final s = widget.strings;
    final c = context.colors;

    final modeOption = config.configOptions.where((o) => o.category == 'mode' || o.id == 'mode').firstOrNull;
    final choices = modeOption != null && modeOption.options.isNotEmpty
        ? modeOption.options.map((o) => (id: o.value, label: o.name)).toList(growable: false)
        : const [
            (id: 'code', label: 'code'),
            (id: 'architect', label: 'architect'),
            (id: 'ask', label: 'ask'),
          ];

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          children: [
            Text(s.switchModeTitle, style: const TextStyle(fontSize: AppType.uiLg, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            for (final choice in choices)
              ListTile(
                key: Key('mode_choice_${choice.id}'),
                dense: true,
                title: Text(choice.label, style: const TextStyle(fontWeight: FontWeight.w600)),
                trailing: config.currentModeId == choice.id
                    ? Icon(Icons.check, size: 18, color: c.brandAccentBright)
                    : null,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  widget.controller.setMode(choice.id);
                },
              ),
          ],
        ),
      ),
    );
  }

  void _scrollToEntryIndex(List<TimelineEntry> entries, int entryIdx) {
    if (entryIdx < 0 || entryIdx >= entries.length) return;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final keyId = _entryKeyId(entries[entryIdx], entryIdx);
    final key = _entryKeys[keyId];
    final targetCtx = key?.currentContext;
    if (targetCtx != null) {
      Scrollable.ensureVisible(
        targetCtx,
        duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 220),
        alignment: 0.25,
      );
      return;
    }
    if (_scrollController.hasClients && entries.length > 1) {
      final frac = entryIdx / (entries.length - 1);
      final target = (_scrollController.position.maxScrollExtent * frac).clamp(
        0.0,
        _scrollController.position.maxScrollExtent,
      );
      void refineVisible() {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final refinedCtx = _entryKeys[keyId]?.currentContext;
          if (refinedCtx != null) {
            Scrollable.ensureVisible(
              refinedCtx,
              duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 140),
              alignment: 0.25,
            );
          }
        });
      }

      if (reduceMotion) {
        _scrollController.jumpTo(target);
        refineVisible();
      } else {
        _scrollController
            .animateTo(
              target,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOut,
            )
            .whenComplete(refineVisible);
      }
    }
  }

  Future<void> _submitPrompt(String text) async {
    if (_sending || text.trim().isEmpty) return;
    setState(() => _sending = true);
    try {
      final ok = await widget.controller.sendPrompt(text);
      if (mounted && ok && widget.promptController.text == text) {
        widget.promptController.clear();
        setState(() => _pinnedToBottom = true);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _scrollToBottom(animate: true);
        });
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Future<void> _replyPermission({
    required String requestId,
    required String outcome,
    String? optionId,
  }) async {
    if (_replyingRequestIds.contains(requestId)) return;
    setState(() => _replyingRequestIds.add(requestId));
    try {
      await widget.controller.replyPermission(
        requestId: requestId,
        outcome: outcome,
        optionId: optionId,
      );
    } finally {
      if (mounted) {
        setState(() => _replyingRequestIds.remove(requestId));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ctrl = widget.controller;
    final s = widget.strings;
    final timeline = ctrl.activeTimeline;
    final thread = ctrl.activeThread;
    final entries = timeline?.entries ?? const <TimelineEntry>[];
    final isRunning = timeline?.status == 'running' || timeline?.status == 'waiting_permission';

    final allDiffs = _collectThreadDiffs(timeline);
    final memoSearch = _memoizedSearch(entries, timeline?.lastSeq ?? 0);
    final searchResult = memoSearch.result;
    final matchIndices = searchResult.matchingEntryIndices;
    final clampedPos = matchIndices.isEmpty ? 0 : _activeMatchPos.clamp(0, matchIndices.length - 1);
    final activeEntryIdx = matchIndices.isEmpty ? -1 : matchIndices[clampedPos];
    final matchIndexSet = memoSearch.indexSet;
    final modeId = timeline?.config.currentModeId?.trim();

    final headerTitle = (timeline?.title.trim().isNotEmpty == true)
        ? timeline!.title.trim()
        : (thread != null ? threadDisplayTitle(thread, fallback: s.otherWorkspace) : '');

    return Column(
      children: [
        if (widget.showBackButton || thread != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: c.header,
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Row(
              children: [
                if (widget.showBackButton)
                  IconButton(
                    key: const Key('back_to_threads_btn'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.arrow_back, size: 18),
                    tooltip: s.backToThreads,
                    onPressed: () => ctrl.selectThread(null),
                  ),
                Expanded(
                  child: Text(
                    headerTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: AppType.uiBase),
                  ),
                ),
                IconButton(
                  key: const Key('toggle_search_btn'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  padding: EdgeInsets.zero,
                  tooltip: s.searchInThread,
                  icon: Icon(
                    Icons.search,
                    size: 18,
                    color: _searchOpen ? c.brandAccentBright : c.foregroundSubtle,
                  ),
                  onPressed: () {
                    setState(() {
                      _searchOpen = !_searchOpen;
                      if (!_searchOpen) {
                        _searchQuery = '';
                        _searchController.clear();
                        _activeMatchPos = 0;
                      }
                    });
                  },
                ),
                if (allDiffs.isNotEmpty)
                  IconButton(
                    key: const Key('open_thread_diffs_btn'),
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                    padding: EdgeInsets.zero,
                    tooltip: s.fullDiffTitle,
                    icon: Icon(Icons.difference_outlined, size: 18, color: c.foregroundSubtle),
                    onPressed: () => _openFullDiff(allDiffs),
                  ),
                if (timeline != null && modeId != null && modeId.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: InkWell(
                      key: const Key('mode_picker_btn'),
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      onTap: ctrl.isConnected ? () => _openModePicker(timeline.config) : null,
                      child: Opacity(
                        opacity: ctrl.isConnected ? 1.0 : 0.55,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                            border: Border.all(color: c.border),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 112),
                                child: Text(
                                  modeId,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                                ),
                              ),
                              const SizedBox(width: 2),
                              Icon(Icons.unfold_more, size: 12, color: c.foregroundSubtlest),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        if (_searchOpen)
          ConversationSearchBar(
            controller: _searchController,
            strings: s,
            useRegex: _useRegex,
            activeMatchPosition: clampedPos,
            matchCount: matchIndices.length,
            errorCode: searchResult.errorCode,
            onChanged: (q) => setState(() {
              _searchQuery = q;
              _activeMatchPos = 0;
            }),
            onToggleRegex: () => setState(() {
              _useRegex = !_useRegex;
              _activeMatchPos = 0;
            }),
            onPrev: () {
              if (matchIndices.isEmpty) return;
              final nextPos = (clampedPos - 1 + matchIndices.length) % matchIndices.length;
              setState(() => _activeMatchPos = nextPos);
              _scrollToEntryIndex(entries, matchIndices[nextPos]);
            },
            onNext: () {
              if (matchIndices.isEmpty) return;
              final nextPos = (clampedPos + 1) % matchIndices.length;
              setState(() => _activeMatchPos = nextPos);
              _scrollToEntryIndex(entries, matchIndices[nextPos]);
            },
            onClose: () => setState(() {
              _searchOpen = false;
              _searchQuery = '';
              _searchController.clear();
              _activeMatchPos = 0;
            }),
          ),
        Expanded(
          child: Stack(
            children: [
              NotificationListener<ScrollMetricsNotification>(
                onNotification: (notification) {
                  final m = notification.metrics;
                  final atBottom = (m.maxScrollExtent - m.pixels) <= 80.0;
                  if (atBottom != _pinnedToBottom) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && atBottom != _pinnedToBottom) {
                        setState(() => _pinnedToBottom = atBottom);
                      }
                    });
                  }
                  return false;
                },
                child: ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.all(14),
                  itemCount: entries.length,
                  itemBuilder: (context, idx) {
                    final entry = entries[idx];
                    final isLast = idx == entries.length - 1;
                    final entryKey = _entryKeys.putIfAbsent(_entryKeyId(entry, idx), () => GlobalKey());
                    final isMatched = matchIndexSet.contains(idx);
                    final isActiveMatch = idx == activeEntryIdx;
                    return KeyedSubtree(
                      key: entryKey,
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: _buildEntry(
                          entry: entry,
                          isLatestActive: isLast && isRunning && entry.stopReason == null,
                          isMatched: isMatched,
                          isActiveMatch: isActiveMatch,
                          allDiffs: allDiffs,
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (!_pinnedToBottom && entries.isNotEmpty)
                Positioned(
                  right: 14,
                  bottom: 12,
                  child: Material(
                    color: c.card,
                    elevation: 2,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      side: BorderSide(color: c.border),
                    ),
                    child: InkWell(
                      key: const Key('scroll_to_bottom_btn'),
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      onTap: () {
                        setState(() => _pinnedToBottom = true);
                        _scrollToBottom(animate: true);
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.arrow_downward, size: 14, color: c.brandAccentBright),
                            const SizedBox(width: 4),
                            Text(
                              s.jumpToLatest,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontWeight: FontWeight.w600,
                                color: c.foreground,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (timeline != null && timeline.pendingPermissions.isNotEmpty)
          SlideIn(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: math.min(260.0, MediaQuery.sizeOf(context).height * 0.36),
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: timeline.pendingPermissions
                      .map(
                        (perm) => _PermissionBanner(
                          permission: perm,
                          strings: s,
                          busy: _replyingRequestIds.contains(perm.requestId),
                          codeHighlightEnabled: widget.codeHighlightEnabled,
                          onOpenFullDiff: (path) => _openFullDiff(allDiffs, initialPath: path),
                          onSelect: (optId) => _replyPermission(
                            requestId: perm.requestId,
                            outcome: 'selected',
                            optionId: optId,
                          ),
                          onCancel: () => _replyPermission(
                            requestId: perm.requestId,
                            outcome: 'cancelled',
                          ),
                        ),
                      )
                      .toList(growable: false),
                ),
              ),
            ),
          ),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: c.header,
            border: Border(top: BorderSide(color: c.border)),
          ),
          child: SafeArea(
            top: false,
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('prompt_input_field'),
                    controller: widget.promptController,
                    style: const TextStyle(fontSize: AppType.mobileInputSafe),
                    decoration: InputDecoration(hintText: s.promptHint),
                    onSubmitted: (val) {
                      if (!isRunning) {
                        _submitPrompt(val);
                      }
                    },
                  ),
                ),
                const SizedBox(width: 8),
                if (isRunning)
                  PressScale(
                    child: FilledButton.tonal(
                      key: const Key('cancel_turn_btn'),
                      onPressed: () => ctrl.cancelTurn(),
                      child: Text(s.stopTurn),
                    ),
                  )
                else
                  PressScale(
                    child: FilledButton(
                      key: const Key('send_prompt_btn'),
                      onPressed: _sending ? null : () => _submitPrompt(widget.promptController.text),
                      child: Text(s.send),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildEntry({
    required TimelineEntry entry,
    required bool isLatestActive,
    required bool isMatched,
    required bool isActiveMatch,
    required List<DiffContent> allDiffs,
  }) {
    final c = context.colors;
    final s = widget.strings;
    final highlightBorder = isActiveMatch
        ? BorderSide(color: c.brandAccent, width: 1.8)
        : (isMatched ? BorderSide(color: c.brandAccent.withValues(alpha: AppAlpha.strong)) : null);

    switch (entry.kind) {
      case TimelineEntryKind.segmentDivider:
        final label = entry.title ?? (entry.recovered ? s.sessionRecovered : s.sessionStarted);
        return Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(AppRadius.pill),
            ),
            child: Text(
              '$label · ${entry.engineId ?? 'acp'}',
              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
            ),
          ),
        );

      case TimelineEntryKind.userMessage:
        return Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 460),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: c.brand,
              border: highlightBorder != null ? Border.fromBorderSide(highlightBorder) : null,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(AppRadius.bubble),
                topRight: Radius.circular(AppRadius.bubbleTail),
                bottomLeft: Radius.circular(AppRadius.bubble),
                bottomRight: Radius.circular(AppRadius.bubble),
              ),
            ),
            child: Text(entry.text, style: TextStyle(color: c.onBrand, fontSize: AppType.uiBase, height: 1.5)),
          ),
        );

      case TimelineEntryKind.assistantTurn:
        final streamingReasoning = isLatestActive && entry.thought.isNotEmpty && entry.text.isEmpty;
        final streamingText = isLatestActive && entry.text.isNotEmpty;
        final reasoningExpanded = _expandedReasoningIds.contains(entry.id);

        return Card(
          shape: highlightBorder != null
              ? RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  side: highlightBorder,
                )
              : null,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (entry.thought.isNotEmpty)
                  _ReasoningBlock(
                    entryId: entry.id,
                    thought: entry.thought,
                    streaming: streamingReasoning,
                    expanded: reasoningExpanded,
                    strings: s,
                    onToggle: () {
                      setState(() {
                        if (reasoningExpanded) {
                          _expandedReasoningIds.remove(entry.id);
                        } else {
                          _expandedReasoningIds.add(entry.id);
                        }
                      });
                    },
                  ),
                if (entry.thought.isNotEmpty && entry.text.isNotEmpty) const SizedBox(height: 8),
                if (entry.text.isNotEmpty)
                  KiteonMarkdownView(
                    data: entry.text,
                    strings: s,
                    streaming: streamingText,
                    codeHighlightEnabled: widget.codeHighlightEnabled,
                  ),
              ],
            ),
          ),
        );

      case TimelineEntryKind.toolCall:
        final hasDiffs = entry.diffs.isNotEmpty;
        // A2: Regular tool calls default compact 1-line collapsed; tool calls
        // with file edits show a collapsible 24-line inline diff by default.
        final expanded = hasDiffs
            ? !_collapsedDiffToolIds.contains(entry.id)
            : _expandedToolIds.contains(entry.id);
        final diffTotals = hasDiffs ? _cachedDiffTotals(entry) : null;

        return Card(
          shape: highlightBorder != null
              ? RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  side: highlightBorder,
                )
              : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InkWell(
                  key: Key('tool_row_${entry.id}'),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  onTap: () {
                    setState(() {
                      if (hasDiffs) {
                        if (_collapsedDiffToolIds.contains(entry.id)) {
                          _collapsedDiffToolIds.remove(entry.id);
                        } else {
                          _collapsedDiffToolIds.add(entry.id);
                        }
                      } else {
                        if (_expandedToolIds.contains(entry.id)) {
                          _expandedToolIds.remove(entry.id);
                        } else {
                          _expandedToolIds.add(entry.id);
                        }
                      }
                    });
                  },
                  child: Row(
                    children: [
                      Icon(
                        expanded ? Icons.expand_more : Icons.chevron_right,
                        size: 16,
                        color: c.foregroundSubtlest,
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        hasDiffs ? Icons.edit_note_outlined : Icons.build_outlined,
                        size: 15,
                        color: c.foregroundSubtle,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          entry.title ?? s.toolFallback,
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: AppType.uiCaption),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (diffTotals != null) ...[
                        const SizedBox(width: 6),
                        Text(
                          '+${diffTotals.add}/-${diffTotals.del}',
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            fontFamily: 'monospace',
                            color: c.diffAdded,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                      if (entry.status != null) ...[
                        const SizedBox(width: 6),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 96),
                          child: Text(
                            s.localizeToolStatus(entry.status!),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (expanded) ...[
                  if (entry.locations.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6, left: 20),
                      child: Text(
                        entry.locations.join('\n'),
                        style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, fontFamily: 'monospace'),
                      ),
                    ),
                  if (hasDiffs)
                    InlineDiffPreview(
                      diffs: entry.diffs,
                      strings: s,
                      collapsible: true,
                      codeHighlightEnabled: widget.codeHighlightEnabled,
                      onOpenFullDiff: (path) => _openFullDiff(allDiffs, initialPath: path),
                    ),
                ],
              ],
            ),
          ),
        );

      case TimelineEntryKind.error:
        return Card(
          shape: highlightBorder != null
              ? RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  side: highlightBorder,
                )
              : null,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Text(
              entry.text.isNotEmpty ? entry.text : s.unknownError,
              style: TextStyle(color: c.destructive, fontSize: AppType.uiCaption),
            ),
          ),
        );
    }
  }
}

/// A2 restrained reasoning block:
/// - Streaming: fixed 2-line [ShimmerText] preview (no layout jump)
/// - Completed: defaults collapsed to a single tappable summary row
class _ReasoningBlock extends StatelessWidget {
  const _ReasoningBlock({
    required this.entryId,
    required this.thought,
    required this.streaming,
    required this.expanded,
    required this.strings,
    required this.onToggle,
  });

  final String entryId;
  final String thought;
  final bool streaming;
  final bool expanded;
  final KiteonStrings strings;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final preview = thought.replaceAll(RegExp(r'\s+'), ' ').trim();

    if (streaming && !expanded) {
      return InkWell(
        key: Key('reasoning_toggle_$entryId'),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: onToggle,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(AppRadius.sm),
          ),
          child: ShimmerText(
            text: preview,
            minLines: 2,
            maxLines: 2,
            style: TextStyle(fontSize: AppType.uiSm, color: c.foregroundSubtle),
          ),
        ),
      );
    }

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            key: Key('reasoning_toggle_$entryId'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  Icon(
                    expanded ? Icons.expand_more : Icons.chevron_right,
                    size: 15,
                    color: c.foregroundSubtlest,
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.psychology_outlined, size: 14, color: c.foregroundSubtle),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      expanded ? strings.thinkingLabel : '${strings.thinkingLabel} · $preview',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiSm,
                        fontWeight: FontWeight.w500,
                        color: c.foregroundSubtle,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: Text(
                thought,
                key: Key('reasoning_body_$entryId'),
                style: TextStyle(fontSize: AppType.uiCaption, color: c.foregroundSubtle, height: 1.55),
              ),
            ),
        ],
      ),
    );
  }
}

class _PermissionBanner extends StatelessWidget {
  const _PermissionBanner({
    required this.permission,
    required this.strings,
    required this.busy,
    required this.codeHighlightEnabled,
    required this.onOpenFullDiff,
    required this.onSelect,
    required this.onCancel,
  });

  final PendingPermission permission;
  final KiteonStrings strings;
  final bool busy;
  final bool codeHighlightEnabled;
  final void Function(String filePath) onOpenFullDiff;
  final void Function(String optionId) onSelect;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      key: Key('permission_banner_${permission.requestId}'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.card,
        border: Border(top: BorderSide(color: c.brandAccent, width: 1.5)),
        boxShadow: context.shadows.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${strings.permissionRequired}: ${permission.title}',
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: AppType.uiCaption),
          ),
          if (permission.locations.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              permission.locations.join(', '),
              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, fontFamily: 'monospace'),
            ),
          ],
          if (permission.diffs.isNotEmpty)
            InlineDiffPreview(
              diffs: permission.diffs,
              strings: strings,
              collapsible: true,
              codeHighlightEnabled: codeHighlightEnabled,
              maxHeight: 130,
              onOpenFullDiff: onOpenFullDiff,
            ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              ...permission.options.map((opt) {
                final isAllow = opt.kind.startsWith('allow');
                return isAllow
                    ? FilledButton(
                        key: Key('perm_opt_${opt.optionId}'),
                        onPressed: busy ? null : () => onSelect(opt.optionId),
                        child: Text(opt.name),
                      )
                    : OutlinedButton(
                        key: Key('perm_opt_${opt.optionId}'),
                        onPressed: busy ? null : () => onSelect(opt.optionId),
                        child: Text(opt.name),
                      );
              }),
              TextButton(onPressed: busy ? null : onCancel, child: Text(strings.cancel)),
            ],
          ),
        ],
      ),
    );
  }
}
