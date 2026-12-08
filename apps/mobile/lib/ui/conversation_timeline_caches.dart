import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import 'conversation_search.dart';
import 'conversation_turn_model.dart';
import 'inline_diff_preview.dart';
import 'interaction_cards.dart';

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
