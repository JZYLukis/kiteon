import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../state/session_controller.dart';
import 'brand_logo.dart';
import 'conversation_helpers.dart';
import 'conversation_search.dart';
import 'conversation_turn_model.dart';
import 'inline_diff_preview.dart';
import 'interaction_cards.dart';
import 'session_controls_sheet.dart';
import 'task_home_model.dart';

/// Memoizes O(N) timeline derivations (entry keys, search matches, diffs,
/// turn-grouped display items, and unanswered timeline questions) so unrelated
/// [SessionController] rebuilds remain O(1).
class ConversationTimelineCaches {
  final Map<String, GlobalKey> entryKeys = {};
  ThreadTimelineState? _cachedEntryKeyTimeline;
  int _cachedEntryKeyRev = -1;
  int _cachedEntryKeyLen = -1;
  Map<int, String> _cachedEntryKeyIds = const {};

  final Map<String, ({int sig, int add, int del})> _diffTotalsCache = {};

  ThreadTimelineState? _cachedSearchTimeline;
  int _cachedSearchSeq = -1;
  int _cachedSearchLen = -1;
  String _cachedSearchQuery = '';
  bool _cachedSearchUseRegex = false;
  TimelineSearchResult _cachedSearchResult =
      const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0);
  Set<int> _cachedMatchIndexSet = const <int>{};

  ThreadTimelineState? _cachedDiffsTimeline;
  int _cachedDiffsSeq = -1;
  int _cachedDiffsEntryLen = -1;
  bool _cachedDiffsCachedPreview = false;
  int _cachedDiffsPermSig = -1;
  List<DiffContent> _cachedDiffsResult = const [];

  ThreadTimelineState? _cachedDisplayTimeline;
  int _cachedDisplaySeq = -1;
  int _cachedDisplayEntryLen = -1;
  bool _cachedDisplayCachedPreview = false;
  bool _cachedDisplayIsRunning = false;
  bool _cachedDisplayWaitingPerm = false;
  List<ConversationDisplayItem> _cachedDisplayItems = const [];

  final Map<String, Set<String>> _dismissedTimelineQuestionsByThread = {};
  int _dismissedTimelineQuestionVersion = 0;
  ThreadTimelineState? _cachedQuestionTimeline;
  int _cachedQuestionSeq = -1;
  int _cachedQuestionEntryLen = -1;
  bool _cachedQuestionCachedPreview = false;
  int _cachedQuestionDismissedVersion = -1;
  Set<String>? _cachedQuestionDismissedKeys;
  UnansweredTimelineQuestion? _cachedQuestionResult;

  TimelineSearchResult get lastSearchResult => _cachedSearchResult;

  void resetForThreadSwitch() {
    entryKeys.clear();
    _diffTotalsCache.clear();
    invalidateDerivedCaches();
  }

  void invalidateDerivedCaches() {
    _cachedSearchTimeline = null;
    _cachedSearchSeq = -1;
    _cachedSearchLen = -1;
    _cachedSearchQuery = '';
    _cachedSearchResult =
        const TimelineSearchResult(matchingEntryIndices: [], totalMatches: 0);
    _cachedMatchIndexSet = const <int>{};
    _cachedDiffsTimeline = null;
    _cachedDiffsSeq = -1;
    _cachedDiffsEntryLen = -1;
    _cachedDiffsPermSig = -1;
    _cachedDiffsResult = const [];
    _cachedDisplayTimeline = null;
    _cachedDisplaySeq = -1;
    _cachedDisplayEntryLen = -1;
    _cachedDisplayItems = const [];
    _cachedQuestionTimeline = null;
    _cachedQuestionSeq = -1;
    _cachedQuestionEntryLen = -1;
    _cachedQuestionDismissedVersion = -1;
    _cachedQuestionDismissedKeys = null;
    _cachedQuestionResult = null;
    _cachedEntryKeyTimeline = null;
    _cachedEntryKeyRev = -1;
    _cachedEntryKeyLen = -1;
    _cachedEntryKeyIds = const {};
  }

  void refreshEntryKeyIds(
      ThreadTimelineState? timeline, List<TimelineEntry> entries) {
    final rev = timeline?.revision ?? 0;
    if (identical(_cachedEntryKeyTimeline, timeline) &&
        _cachedEntryKeyRev == rev &&
        _cachedEntryKeyLen == entries.length) {
      return;
    }
    final counts = <String, int>{};
    final out = <int, String>{};
    final liveKeyIds = <String>{};
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      final base = '${e.kind.name}:${e.id}:${e.seq}';
      final occ = counts[base] ?? 0;
      counts[base] = occ + 1;
      final keyId = occ == 0 ? base : '$base#$occ';
      out[i] = keyId;
      liveKeyIds.add(keyId);
    }
    entryKeys.removeWhere((k, _) => !liveKeyIds.contains(k));
    _cachedEntryKeyTimeline = timeline;
    _cachedEntryKeyRev = rev;
    _cachedEntryKeyLen = entries.length;
    _cachedEntryKeyIds = out;
  }

  String entryKeyId(TimelineEntry entry, int index) =>
      _cachedEntryKeyIds[index] ??
      '${entry.kind.name}:${entry.id}:${entry.seq}';

  GlobalKey resolveEntryKey(TimelineEntry entry, int index) =>
      entryKeys.putIfAbsent(entryKeyId(entry, index), () => GlobalKey());

  ({TimelineSearchResult result, Set<int> indexSet}) memoizedSearch({
    required bool searchOpen,
    required String searchQuery,
    required bool useRegex,
    required ThreadTimelineState? timeline,
    required List<TimelineEntry> entries,
  }) {
    if (!searchOpen || searchQuery.trim().isEmpty) {
      return (
        result: const TimelineSearchResult(
            matchingEntryIndices: [], totalMatches: 0),
        indexSet: const <int>{},
      );
    }
    final timelineRev = timeline?.revision ?? 0;
    if (identical(_cachedSearchTimeline, timeline) &&
        _cachedSearchSeq == timelineRev &&
        _cachedSearchLen == entries.length &&
        _cachedSearchQuery == searchQuery &&
        _cachedSearchUseRegex == useRegex) {
      return (result: _cachedSearchResult, indexSet: _cachedMatchIndexSet);
    }
    final res = searchTimelineEntries(entries, searchQuery, useRegex: useRegex);
    _cachedSearchTimeline = timeline;
    _cachedSearchSeq = timelineRev;
    _cachedSearchLen = entries.length;
    _cachedSearchQuery = searchQuery;
    _cachedSearchUseRegex = useRegex;
    _cachedSearchResult = res;
    _cachedMatchIndexSet = res.matchingEntryIndices.toSet();
    return (result: res, indexSet: _cachedMatchIndexSet);
  }

  ({int add, int del}) cachedDiffTotals(TimelineEntry entry) {
    final sig = Object.hashAll(
      entry.diffs.map((d) => Object.hash(d.path, d.oldText, d.newText)),
    );
    final cacheKey = '${entry.kind.name}:${timelineEntryStateKey(entry)}';
    final hit = _diffTotalsCache[cacheKey];
    if (hit != null && hit.sig == sig) {
      return (add: hit.add, del: hit.del);
    }
    final totals =
        entry.diffs.fold<({int add, int del})>((add: 0, del: 0), (acc, d) {
      final u = computeUnifiedDiffCached(d.oldText, d.newText);
      return (add: acc.add + u.additions, del: acc.del + u.deletions);
    });
    if (_diffTotalsCache.length >= 256) {
      _diffTotalsCache.remove(_diffTotalsCache.keys.first);
    }
    _diffTotalsCache[cacheKey] = (sig: sig, add: totals.add, del: totals.del);
    return totals;
  }

  List<DiffContent> collectThreadDiffs(
    ThreadTimelineState? timeline,
    List<TimelineEntry> entries,
    List<PendingPermission> pendingPermissions,
  ) {
    if (timeline == null) return const [];
    final seq = timeline.revision;
    final entryLen = entries.length;
    final cachedPreview = timeline.isCachedPreview;
    final permSig = pendingPermissions.isEmpty
        ? 0
        : Object.hashAll(
            pendingPermissions
                .map((p) => Object.hash(p.requestId, p.diffs.length)),
          );
    if (identical(_cachedDiffsTimeline, timeline) &&
        _cachedDiffsSeq == seq &&
        _cachedDiffsEntryLen == entryLen &&
        _cachedDiffsCachedPreview == cachedPreview &&
        _cachedDiffsPermSig == permSig) {
      return _cachedDiffsResult;
    }
    final out = <DiffContent>[];
    for (final e in entries) {
      if (e.diffs.isNotEmpty) out.addAll(e.diffs);
    }
    for (final p in pendingPermissions) {
      if (p.diffs.isNotEmpty) out.addAll(p.diffs);
    }
    _cachedDiffsTimeline = timeline;
    _cachedDiffsSeq = seq;
    _cachedDiffsEntryLen = entryLen;
    _cachedDiffsCachedPreview = cachedPreview;
    _cachedDiffsPermSig = permSig;
    _cachedDiffsResult = out;
    return out;
  }

  List<ConversationDisplayItem> memoizedDisplayItems(
    ThreadTimelineState? timeline,
    List<TimelineEntry> entries, {
    required bool isRunning,
    required bool isWaitingPerm,
  }) {
    if (entries.isEmpty) return const [];
    final seq = timeline?.revision ?? 0;
    final entryLen = entries.length;
    final cachedPreview = timeline?.isCachedPreview ?? false;
    if (identical(_cachedDisplayTimeline, timeline) &&
        _cachedDisplaySeq == seq &&
        _cachedDisplayEntryLen == entryLen &&
        _cachedDisplayCachedPreview == cachedPreview &&
        _cachedDisplayIsRunning == isRunning &&
        _cachedDisplayWaitingPerm == isWaitingPerm) {
      return _cachedDisplayItems;
    }
    final items = buildConversationDisplayItems(
      entries,
      threadIsRunning: isRunning,
      waitingPermission: isWaitingPerm,
    );
    _cachedDisplayTimeline = timeline;
    _cachedDisplaySeq = seq;
    _cachedDisplayEntryLen = entryLen;
    _cachedDisplayCachedPreview = cachedPreview;
    _cachedDisplayIsRunning = isRunning;
    _cachedDisplayWaitingPerm = isWaitingPerm;
    _cachedDisplayItems = items;
    return items;
  }

  Set<String> dismissedQuestionKeysFor(String? threadId) => threadId != null
      ? (_dismissedTimelineQuestionsByThread[threadId] ?? const <String>{})
      : const <String>{};

  void markTimelineQuestionDismissed(String? threadId, String dismissKey) {
    final tid = threadId ?? '';
    if (tid.isEmpty) return;
    if (_dismissedTimelineQuestionsByThread.length >= 64 &&
        !_dismissedTimelineQuestionsByThread.containsKey(tid)) {
      _dismissedTimelineQuestionsByThread
          .remove(_dismissedTimelineQuestionsByThread.keys.first);
    }
    final set =
        _dismissedTimelineQuestionsByThread.putIfAbsent(tid, () => <String>{});
    if (set.length >= 64) {
      set.remove(set.first);
    }
    set.add(dismissKey);
    _dismissedTimelineQuestionVersion += 1;
  }

  UnansweredTimelineQuestion? memoizedTimelineQuestion(
    ThreadTimelineState? timeline,
    List<TimelineEntry> entries,
    Set<String> dismissedKeys,
  ) {
    if (timeline == null || entries.isEmpty) return null;
    final seq = timeline.revision;
    final entryLen = entries.length;
    final cachedPreview = timeline.isCachedPreview;
    final dismissedVer = _dismissedTimelineQuestionVersion;
    if (identical(_cachedQuestionTimeline, timeline) &&
        _cachedQuestionSeq == seq &&
        _cachedQuestionEntryLen == entryLen &&
        _cachedQuestionCachedPreview == cachedPreview &&
        _cachedQuestionDismissedVersion == dismissedVer &&
        identical(_cachedQuestionDismissedKeys, dismissedKeys)) {
      return _cachedQuestionResult;
    }
    final card = extractUnansweredTimelineQuestion(
      entries,
      dismissedKeys: dismissedKeys,
    );
    _cachedQuestionTimeline = timeline;
    _cachedQuestionSeq = seq;
    _cachedQuestionEntryLen = entryLen;
    _cachedQuestionCachedPreview = cachedPreview;
    _cachedQuestionDismissedVersion = dismissedVer;
    _cachedQuestionDismissedKeys = dismissedKeys;
    _cachedQuestionResult = card;
    return card;
  }
}

/// Immutable per-build view snapshot derived from [SessionController],
/// [ThreadTimelineState], and [ConversationTimelineCaches].
class ConversationPaneViewModel {
  const ConversationPaneViewModel({
    required this.entries,
    required this.pendingPermissions,
    required this.effectiveStatus,
    required this.isRunning,
    required this.isCachedPreview,
    required this.allDiffs,
    required this.searchResult,
    required this.matchIndices,
    required this.clampedMatchPos,
    required this.activeEntryIdx,
    required this.matchIndexSet,
    required this.activeMatchInThought,
    required this.modeId,
    required this.ctxUsed,
    required this.ctxSize,
    required this.contextRatio,
    required this.localizedModeLabel,
    required this.composerModelShortName,
    required this.composerThoughtLabel,
    required this.displayThreadEngineId,
    required this.composerBrandAsset,
    required this.activeWorkspace,
    required this.workspaceTabs,
    required this.isEmptyWorkspaceMode,
    required this.headerTitle,
    required this.cleanHostLabel,
    required this.headerSubtitle,
    required this.isThreadLoading,
    required this.showLoadingSkeleton,
    required this.showStarterCard,
    required this.showOlderHistoryHeader,
    required this.olderHeaderCount,
    required this.isLoadingOlder,
    required this.hasPerms,
    required this.unansweredTimelineQuestion,
    required this.hasInteractionBanner,
    required this.isWaitingPerm,
    required this.displayItems,
    required this.showWorkingRow,
    required this.listItemCount,
  });

  final List<TimelineEntry> entries;
  final List<PendingPermission> pendingPermissions;
  final String? effectiveStatus;
  final bool isRunning;
  final bool isCachedPreview;
  final List<DiffContent> allDiffs;
  final TimelineSearchResult searchResult;
  final List<int> matchIndices;
  final int clampedMatchPos;
  final int activeEntryIdx;
  final Set<int> matchIndexSet;
  final bool activeMatchInThought;
  final String? modeId;
  final int? ctxUsed;
  final int? ctxSize;
  final double? contextRatio;
  final String localizedModeLabel;
  final String composerModelShortName;
  final String? composerThoughtLabel;
  final String displayThreadEngineId;
  final String? composerBrandAsset;
  final WorkspaceDescriptor? activeWorkspace;
  final List<ThreadSummary> workspaceTabs;
  final bool isEmptyWorkspaceMode;
  final String headerTitle;
  final String cleanHostLabel;
  final String headerSubtitle;
  final bool isThreadLoading;
  final bool showLoadingSkeleton;
  final bool showStarterCard;
  final bool showOlderHistoryHeader;
  final int olderHeaderCount;
  final bool isLoadingOlder;
  final bool hasPerms;
  final UnansweredTimelineQuestion? unansweredTimelineQuestion;
  final bool hasInteractionBanner;
  final bool isWaitingPerm;
  final List<ConversationDisplayItem> displayItems;
  final bool showWorkingRow;
  final int listItemCount;

  static ConversationPaneViewModel compute({
    required SessionController controller,
    required KiteonStrings strings,
    required ConversationTimelineCaches caches,
    required ThreadTimelineState? timeline,
    required ThreadSummary? thread,
    required String? hostLabel,
    required bool multiPaneCell,
    required bool searchOpen,
    required String searchQuery,
    required bool useRegex,
    required int activeMatchPos,
  }) {
    final entries = timeline?.entries ?? const <TimelineEntry>[];
    final pendingPermissions =
        timeline?.pendingPermissions ?? const <PendingPermission>[];
    caches.refreshEntryKeyIds(timeline, entries);
    final isCachedPreview = timeline != null && timeline.isCachedPreview;
    final effectiveStatus = (timeline != null && !isCachedPreview)
        ? timeline.status
        : thread?.status;
    final isRunning =
        effectiveStatus == 'running' || effectiveStatus == 'waiting_permission';

    final allDiffs =
        caches.collectThreadDiffs(timeline, entries, pendingPermissions);
    final memoSearch = caches.memoizedSearch(
      searchOpen: searchOpen,
      searchQuery: searchQuery,
      useRegex: useRegex,
      timeline: timeline,
      entries: entries,
    );
    final searchResult = memoSearch.result;
    final matchIndices = searchResult.matchingEntryIndices;
    final clampedPos = matchIndices.isEmpty
        ? 0
        : activeMatchPos.clamp(0, matchIndices.length - 1);
    final activeEntryIdx = matchIndices.isEmpty ? -1 : matchIndices[clampedPos];
    final modeId = timeline?.config.currentModeId?.trim();
    final ctxUsed = timeline?.config.contextUsed;
    final ctxSize = timeline?.config.contextSize;
    final hasContextMeter = ctxUsed != null && ctxSize != null && ctxSize > 0;
    final contextRatio =
        hasContextMeter ? (ctxUsed / ctxSize).clamp(0.0, 1.0) : null;
    final modeOpt = timeline?.config.configOptions
        .where((o) => o.category == 'mode' || o.id == 'mode')
        .firstOrNull;
    final matchedModeName = (modeId != null && modeId.isNotEmpty)
        ? modeOpt?.options.where((o) => o.value == modeId).firstOrNull?.name
        : null;
    final localizedModeLabel = (modeId != null && modeId.isNotEmpty)
        ? strings.localizeModeName(modeId, matchedModeName)
        : '';
    final composerModelShortName = timeline != null
        ? formatShortModelName(
            timeline.config.currentModelId, timeline.config.configOptions)
        : '';
    final composerThoughtLabel = timeline != null
        ? formatShortThoughtLevel(timeline.config.configOptions, strings)
        : null;
    final displayThreadEngineId = thread != null
        ? formatDisplayEngineId(
            thread.activeEngineId,
            connectorId: thread.connectorId,
          )
        : '';
    final effectiveModelId =
        (timeline?.config.currentModelId?.trim().isNotEmpty == true)
            ? timeline!.config.currentModelId!.trim()
            : displayThreadEngineId;
    final composerBrandAsset = effectiveModelId.isNotEmpty
        ? (brandLogoAsset(effectiveModelId) ??
            (displayThreadEngineId.isNotEmpty
                ? brandLogoAsset(displayThreadEngineId)
                : null))
        : null;

    final activeWorkspace = multiPaneCell ? null : controller.activeWorkspace;
    final workspaceTabs = multiPaneCell
        ? const <ThreadSummary>[]
        : controller.activeWorkspaceThreads;
    final isEmptyWorkspaceMode =
        !multiPaneCell && thread == null && activeWorkspace != null;
    final headerTitle = (timeline?.title.trim().isNotEmpty == true)
        ? timeline!.title.trim()
        : (thread != null
            ? threadDisplayTitle(thread, fallback: strings.otherWorkspace)
            : (activeWorkspace?.title ?? ''));
    final cleanHostLabel = hostLabel?.trim() ?? '';
    final headerSubtitle = thread == null
        ? ''
        : (cleanHostLabel.isNotEmpty
            ? '$cleanHostLabel · $displayThreadEngineId'
            : displayThreadEngineId);

    final isThreadLoading =
        thread != null && controller.isThreadLoading(thread.threadId);
    final showLoadingSkeleton =
        thread != null && entries.isEmpty && isThreadLoading;
    final showStarterCard = thread != null &&
        !isThreadLoading &&
        !isRunning &&
        timeline != null &&
        !isCachedPreview &&
        !timeline.hasOlderHistory &&
        timeline.lastSeq >= thread.latestSeq &&
        entries.every((e) => e.kind == TimelineEntryKind.segmentDivider);
    final showOlderHistoryHeader = thread != null &&
        timeline != null &&
        controller.supportsHistoryPaginationFor(thread) &&
        !isCachedPreview &&
        timeline.hasOlderHistory;
    final olderHeaderCount = showOlderHistoryHeader ? 1 : 0;
    final isLoadingOlder =
        thread != null && controller.isLoadingOlderHistory(thread.threadId);
    final hasPerms = pendingPermissions.isNotEmpty;
    final dismissedThreadId = thread?.threadId ?? timeline?.threadId;
    final threadDismissedKeys =
        caches.dismissedQuestionKeysFor(dismissedThreadId);
    final unansweredTimelineQuestion = (!hasPerms &&
            controller.isConnected &&
            timeline != null &&
            !isCachedPreview &&
            !isRunning)
        ? caches.memoizedTimelineQuestion(
            timeline, entries, threadDismissedKeys)
        : null;
    final hasInteractionBanner = hasPerms || unansweredTimelineQuestion != null;
    final isWaitingPerm = hasPerms || effectiveStatus == 'waiting_permission';
    final displayItems = caches.memoizedDisplayItems(
      timeline,
      entries,
      isRunning: isRunning,
      isWaitingPerm: isWaitingPerm,
    );
    final hasActiveTurnWork = displayItems.isNotEmpty &&
        displayItems.last is TurnWorkDisplayItem &&
        (displayItems.last as TurnWorkDisplayItem).isRunning;
    final showWorkingRow = controller.isConnected &&
        timeline != null &&
        !isCachedPreview &&
        effectiveStatus == 'running' &&
        !hasPerms &&
        !hasActiveTurnWork;
    final activeMatchInThought = activeSearchMatchIsThought(
      entries,
      activeEntryIdx,
      searchQuery: searchQuery,
      useRegex: useRegex,
    );
    final listItemCount = olderHeaderCount +
        displayItems.length +
        (showStarterCard ? 1 : 0) +
        (showWorkingRow ? 1 : 0);

    return ConversationPaneViewModel(
      entries: entries,
      pendingPermissions: pendingPermissions,
      effectiveStatus: effectiveStatus,
      isRunning: isRunning,
      isCachedPreview: isCachedPreview,
      allDiffs: allDiffs,
      searchResult: searchResult,
      matchIndices: matchIndices,
      clampedMatchPos: clampedPos,
      activeEntryIdx: activeEntryIdx,
      matchIndexSet: memoSearch.indexSet,
      activeMatchInThought: activeMatchInThought,
      modeId: modeId,
      ctxUsed: ctxUsed,
      ctxSize: ctxSize,
      contextRatio: contextRatio,
      localizedModeLabel: localizedModeLabel,
      composerModelShortName: composerModelShortName,
      composerThoughtLabel: composerThoughtLabel,
      displayThreadEngineId: displayThreadEngineId,
      composerBrandAsset: composerBrandAsset,
      activeWorkspace: activeWorkspace,
      workspaceTabs: workspaceTabs,
      isEmptyWorkspaceMode: isEmptyWorkspaceMode,
      headerTitle: headerTitle,
      cleanHostLabel: cleanHostLabel,
      headerSubtitle: headerSubtitle,
      isThreadLoading: isThreadLoading,
      showLoadingSkeleton: showLoadingSkeleton,
      showStarterCard: showStarterCard,
      showOlderHistoryHeader: showOlderHistoryHeader,
      olderHeaderCount: olderHeaderCount,
      isLoadingOlder: isLoadingOlder,
      hasPerms: hasPerms,
      unansweredTimelineQuestion: unansweredTimelineQuestion,
      hasInteractionBanner: hasInteractionBanner,
      isWaitingPerm: isWaitingPerm,
      displayItems: displayItems,
      showWorkingRow: showWorkingRow,
      listItemCount: listItemCount,
    );
  }
}
