import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

part 'work_item_controller_drafts.dart';

/// Independent controller managing Bot/WorkItem lists, active item details,
/// per-prompt drafts, live attention snapshots, and optimistic-concurrency
/// replies. Mirrors [WorkspaceDiffController] with epoch-guarded async calls.
class WorkItemController extends ChangeNotifier {
  WorkItemController({
    required this.listWorkItemsFn,
    required this.getWorkItemFn,
    required this.replyWorkItemFn,
    required this.readAttachmentFn,
    required this.markOpenedFn,
    this.maxCachedWorkspaces = 24,
  });

  final ListWorkItemsFn listWorkItemsFn;
  final GetWorkItemFn getWorkItemFn;
  final ReplyWorkItemFn replyWorkItemFn;
  final ReadWorkItemAttachmentFn readAttachmentFn;
  final MarkWorkItemsOpenedFn markOpenedFn;
  final int maxCachedWorkspaces;

  static final math.Random _rng = math.Random.secure();

  WorkItemsAttentionSnapshot? _attention;
  final LinkedHashMap<String, WorkItemsListResult> _listsByWorkspace =
      LinkedHashMap<String, WorkItemsListResult>();
  final Set<String> _loadingListWorkspaces = {};
  final Set<String> _loadingMoreClosedWorkspaces = {};
  final Map<String, String> _listErrorsByWorkspace = {};
  final Map<String, int> _listEpochs = {};
  final Set<String> _needsAttentionOnlyByWorkspace = {};

  WorkItemDetail? _activeDetail;
  String? _activeItemRef;
  String? _activeWorkspaceId;
  String? _activeThreadId;
  bool _loadingDetail = false;
  String? _detailError;
  bool _loadingEarlierEvents = false;
  String? _paginationError;
  int _detailEpoch = 0;

  final Map<String, WorkItemPromptDraft> _drafts = {};
  final Map<String, String> _itemPlainDrafts = {};
  bool _submitting = false;
  String? _submitError;
  String? _conflictNotice;
  int _globalGeneration = 0;

  void _notify() => notifyListeners();

  WorkItemsAttentionSnapshot? get attention => _attention;
  WorkItemDetail? get activeDetail => _activeDetail;
  String? get activeItemRef => _activeItemRef;
  String? get activeWorkspaceId => _activeWorkspaceId;
  bool get loadingDetail => _loadingDetail;
  String? get detailError => _detailError;
  bool get loadingEarlierEvents => _loadingEarlierEvents;
  String? get paginationError => _paginationError;
  bool get submitting => _submitting;
  String? get submitError => _submitError;
  String? get conflictNotice => _conflictNotice;
  int get totalNeedsAttention => _attention?.totalNeedsAttention ?? 0;

  int needsAttentionForWorkspace(String? workspaceId) {
    if (workspaceId == null || workspaceId.isEmpty) return 0;
    return _attention?.byWorkspace[workspaceId] ?? 0;
  }

  WorkItemsListResult? listForWorkspace(String? workspaceId) {
    if (workspaceId == null || workspaceId.isEmpty) return null;
    final hit = _listsByWorkspace.remove(workspaceId);
    if (hit != null) _listsByWorkspace[workspaceId] = hit;
    return hit;
  }

  bool isLoadingList(String workspaceId) =>
      _loadingListWorkspaces.contains(workspaceId);
  bool isLoadingMoreClosed(String workspaceId) =>
      _loadingMoreClosedWorkspaces.contains(workspaceId);
  String? listErrorFor(String workspaceId) =>
      _listErrorsByWorkspace[workspaceId];
  bool needsAttentionOnlyFor(String workspaceId) =>
      _needsAttentionOnlyByWorkspace.contains(workspaceId);

  void toggleNeedsAttentionOnly(String workspaceId) {
    if (!_needsAttentionOnlyByWorkspace.remove(workspaceId)) {
      _needsAttentionOnlyByWorkspace.add(workspaceId);
    }
    notifyListeners();
  }

  static String draftKey(String itemId, String promptId) => '$itemId:$promptId';

  WorkItemPromptDraft draftFor(String itemId, String promptId) =>
      _drafts.putIfAbsent(draftKey(itemId, promptId), WorkItemPromptDraft.new);

  String plainDraftForItem(String itemId, {String? promptId}) {
    if (promptId != null && promptId.isNotEmpty) {
      return draftFor(itemId, promptId).plainCommentDraft;
    }
    return _itemPlainDrafts[itemId] ?? '';
  }

  void setPlainDraftForItem(String itemId, String text, {String? promptId}) {
    if (promptId != null && promptId.isNotEmpty) {
      draftFor(itemId, promptId).plainCommentDraft = text;
    } else {
      _itemPlainDrafts[itemId] = text;
    }
  }

  void notifyDraftChanged() => notifyListeners();

  void clearSubmitFeedback() {
    if (_submitError == null && _conflictNotice == null) return;
    _submitError = null;
    _conflictNotice = null;
    notifyListeners();
  }

  void clearActiveDetail() {
    _detailEpoch += 1;
    _activeDetail = null;
    _activeItemRef = null;
    _activeWorkspaceId = null;
    _activeThreadId = null;
    _loadingDetail = false;
    _detailError = null;
    _loadingEarlierEvents = false;
    _paginationError = null;
    _submitError = null;
    _conflictNotice = null;
    notifyListeners();
  }

  /// Clears all cached state synchronously on disconnect, host switch, or reconnect.
  void clear() {
    _globalGeneration += 1;
    _detailEpoch += 1;
    _attention = null;
    _listsByWorkspace.clear();
    _loadingListWorkspaces.clear();
    _loadingMoreClosedWorkspaces.clear();
    _listErrorsByWorkspace.clear();
    _listEpochs.clear();
    _needsAttentionOnlyByWorkspace.clear();
    _activeDetail = null;
    _activeItemRef = null;
    _activeWorkspaceId = null;
    _activeThreadId = null;
    _loadingDetail = false;
    _detailError = null;
    _loadingEarlierEvents = false;
    _paginationError = null;
    _drafts.clear();
    _itemPlainDrafts.clear();
    _submitting = false;
    _submitError = null;
    _conflictNotice = null;
    notifyListeners();
  }

  void applyAttentionUpdate(WorkItemsUpdatedEvent ev) {
    final prevCounts = _attention?.byWorkspace ?? const <String, int>{};
    _attention = ev.attention;
    notifyListeners();
    final changedWs = ev.changedWorkspaceIds.toSet();
    final changedIds = ev.changedItemIds.toSet();
    final refreshAll = changedWs.isEmpty && changedIds.isEmpty;

    for (final wsId in _listsByWorkspace.keys.toList(growable: false)) {
      final countChanged = prevCounts[wsId] != ev.attention.byWorkspace[wsId];
      final shouldRefresh = changedWs.contains(wsId) ||
          (refreshAll && (wsId == _activeWorkspaceId || countChanged));
      if (shouldRefresh) {
        unawaited(loadList(workspaceId: wsId, force: true, silent: true));
      }
    }
    final detail = _activeDetail;
    final activeRef = _activeItemRef;
    if (detail != null && activeRef != null) {
      final hitItem = changedIds.contains(detail.summary.itemId);
      final hitWs = detail.summary.workspaceId != null &&
          changedWs.contains(detail.summary.workspaceId);
      if (refreshAll || hitItem || (hitWs && changedIds.isEmpty)) {
        unawaited(openItem(
          itemRef: activeRef,
          workspaceId: _activeWorkspaceId,
          threadId: _activeThreadId,
          force: true,
          silent: true,
        ));
      }
    }
  }

  void _putListLru(String wsId, WorkItemsListResult res) {
    _listsByWorkspace.remove(wsId);
    _listsByWorkspace[wsId] = res;
    while (_listsByWorkspace.length > maxCachedWorkspaces) {
      _listsByWorkspace.remove(_listsByWorkspace.keys.first);
    }
  }

  Future<WorkItemsListResult?> loadList({
    required String workspaceId,
    String? threadId,
    bool needsAttentionOnly = false,
    bool force = false,
    bool silent = false,
  }) async {
    if (workspaceId.isEmpty) return null;
    if (!force &&
        (_listsByWorkspace.containsKey(workspaceId) ||
            _loadingListWorkspaces.contains(workspaceId))) {
      return listForWorkspace(workspaceId);
    }
    final gen = _globalGeneration;
    final epoch = (_listEpochs[workspaceId] ?? 0) + 1;
    _listEpochs[workspaceId] = epoch;
    if (!silent) {
      _loadingListWorkspaces.add(workspaceId);
      _listErrorsByWorkspace.remove(workspaceId);
      notifyListeners();
    }
    try {
      final res = await listWorkItemsFn(
        workspaceId: workspaceId,
        threadId: threadId,
        needsAttentionOnly: needsAttentionOnly,
      );
      if (gen != _globalGeneration || _listEpochs[workspaceId] != epoch) {
        return null;
      }
      _putListLru(workspaceId, res);
      _listErrorsByWorkspace.remove(workspaceId);
      return res;
    } catch (err) {
      if (gen != _globalGeneration || _listEpochs[workspaceId] != epoch) {
        return null;
      }
      if (!silent) _listErrorsByWorkspace[workspaceId] = err.toString();
      return null;
    } finally {
      if (gen == _globalGeneration && _listEpochs[workspaceId] == epoch) {
        _loadingListWorkspaces.remove(workspaceId);
        notifyListeners();
      }
    }
  }

  Future<void> loadMoreClosed({
    required String workspaceId,
    String? threadId,
  }) async {
    final current = _listsByWorkspace[workspaceId];
    final cursor = current?.nextClosedCursor;
    if (current == null ||
        cursor == null ||
        cursor.isEmpty ||
        _loadingMoreClosedWorkspaces.contains(workspaceId)) {
      return;
    }
    final gen = _globalGeneration;
    final epoch = _listEpochs[workspaceId] ?? 0;
    _loadingMoreClosedWorkspaces.add(workspaceId);
    _listErrorsByWorkspace.remove(workspaceId);
    notifyListeners();
    try {
      final page = await listWorkItemsFn(
        workspaceId: workspaceId,
        threadId: threadId,
        closedCursor: cursor,
        closedOnly: true,
      );
      if (gen != _globalGeneration || (_listEpochs[workspaceId] ?? 0) != epoch) {
        return;
      }
      final seen = current.items.map((e) => e.itemId).toSet();
      final merged = [
        ...current.items,
        for (final item in page.items)
          if (seen.add(item.itemId)) item,
      ];
      _putListLru(
        workspaceId,
        WorkItemsListResult(
          supported: current.supported,
          items: merged,
          counts: page.counts.isNotEmpty ? page.counts : current.counts,
          seenEventId: current.seenEventId ?? page.seenEventId,
          nextClosedCursor: page.nextClosedCursor,
          capabilities: current.capabilities ?? page.capabilities,
        ),
      );
    } catch (err) {
      if (gen != _globalGeneration || (_listEpochs[workspaceId] ?? 0) != epoch) {
        return;
      }
      _listErrorsByWorkspace[workspaceId] = err.toString();
    } finally {
      if (gen == _globalGeneration) {
        _loadingMoreClosedWorkspaces.remove(workspaceId);
        notifyListeners();
      }
    }
  }

  Future<WorkItemDetail?> openItem({
    required String itemRef,
    String? workspaceId,
    String? threadId,
    bool force = false,
    bool silent = false,
  }) async {
    final cleanRef = itemRef.trim();
    if (cleanRef.isEmpty) return null;
    if (!force &&
        _activeItemRef == cleanRef &&
        _activeDetail != null &&
        !_loadingDetail) {
      return _activeDetail;
    }
    final gen = _globalGeneration;
    final epoch = ++_detailEpoch;
    final isSameItem = _activeItemRef == cleanRef ||
        _activeDetail?.summary.itemId == cleanRef ||
        _activeDetail?.summary.number.toString() == cleanRef;
    _activeItemRef = cleanRef;
    if (workspaceId != null && workspaceId.isNotEmpty) {
      _activeWorkspaceId = workspaceId;
    }
    if (threadId != null && threadId.isNotEmpty) {
      _activeThreadId = threadId;
    }
    if (!silent) {
      _loadingDetail = true;
      _detailError = null;
      _submitError = null;
      if (!isSameItem) {
        _activeDetail = null;
        _conflictNotice = null;
      }
      notifyListeners();
    }
    try {
      final detail = await getWorkItemFn(
        itemRef: cleanRef,
        workspaceId: workspaceId ?? _activeWorkspaceId,
        threadId: threadId ?? _activeThreadId,
      );
      if (gen != _globalGeneration || epoch != _detailEpoch) return null;
      _activeDetail = detail;
      _activeItemRef = detail.summary.itemId;
      _activeWorkspaceId = detail.summary.workspaceId ?? _activeWorkspaceId;
      _detailError = null;
      return detail;
    } catch (err) {
      if (gen != _globalGeneration || epoch != _detailEpoch) return null;
      if (!silent) _detailError = err.toString();
      return null;
    } finally {
      if (gen == _globalGeneration && epoch == _detailEpoch) {
        _loadingDetail = false;
        notifyListeners();
      }
    }
  }

  Future<void> loadEarlierEvents() async {
    final current = _activeDetail;
    final cursor = current?.earlierCursor;
    if (current == null ||
        cursor == null ||
        cursor.isEmpty ||
        _loadingEarlierEvents) {
      return;
    }
    final gen = _globalGeneration;
    final epoch = _detailEpoch;
    _loadingEarlierEvents = true;
    _paginationError = null;
    notifyListeners();
    try {
      final older = await getWorkItemFn(
        itemRef: current.summary.itemId,
        workspaceId: _activeWorkspaceId ?? current.summary.workspaceId,
        threadId: _activeThreadId,
        beforeCursor: cursor,
      );
      if (gen != _globalGeneration || epoch != _detailEpoch) return;
      final existingIds = current.events.map((e) => e.eventId).toSet();
      final merged = [
        for (final ev in older.events)
          if (existingIds.add(ev.eventId)) ev,
        ...current.events,
      ];
      _activeDetail = WorkItemDetail(
        summary: current.summary,
        description: current.description,
        doneMeans: current.doneMeans,
        closeNote: current.closeNote,
        links: current.links,
        activePrompt: current.activePrompt,
        events: merged,
        earlierCursor: older.earlierCursor,
        capabilities: current.capabilities,
      );
    } catch (err) {
      if (gen != _globalGeneration || epoch != _detailEpoch) return;
      _paginationError = err.toString();
    } finally {
      if (gen == _globalGeneration && epoch == _detailEpoch) {
        _loadingEarlierEvents = false;
        notifyListeners();
      }
    }
  }

  List<WorkItemSummary> orderedItemsForActiveWorkspace() {
    final wsId = _activeWorkspaceId;
    if (wsId == null || wsId.isEmpty) return const [];
    return _listsByWorkspace[wsId]?.items ?? const [];
  }

  int activeItemIndex() {
    final current = _activeDetail;
    if (current == null) return -1;
    return orderedItemsForActiveWorkspace()
        .indexWhere((i) => i.itemId == current.summary.itemId);
  }

  Future<void> stepItem(int delta) async {
    final items = orderedItemsForActiveWorkspace();
    final idx = activeItemIndex();
    final nextIdx = idx + delta;
    if (items.length < 2 || idx < 0 || nextIdx < 0 || nextIdx >= items.length) {
      return;
    }
    final target = items[nextIdx];
    await openItem(
      itemRef: target.itemId,
      workspaceId: _activeWorkspaceId ?? target.workspaceId,
      threadId: _activeThreadId,
      force: true,
    );
  }

  /// Formats answer payload matching Orca Mobile:
  /// - Free-text only -> trimmed text
  /// - Single question -> raw selected label(s) / Other text
  /// - Multi-question -> `Question → answer` lines
  static ({String text, List<int> skippedIndices}) formatPromptAnswer(
    WorkItemDecisionPrompt prompt,
    WorkItemPromptDraft draft,
  ) {
    if (prompt.questions.isEmpty) {
      return (text: draft.freeTextAnswer.trim(), skippedIndices: const []);
    }
    final lines = <String>[];
    final skipped = <int>[];
    for (var i = 0; i < prompt.questions.length; i++) {
      final q = prompt.questions[i];
      if (draft.skippedQuestions.contains(i)) {
        skipped.add(i);
        continue;
      }
      final parts = <String>[
        for (final optIdx in (draft.selectedOptionsByQuestion[i] ?? const <int>{}).toList()..sort())
          if (optIdx >= 0 && optIdx < q.options.length) q.options[optIdx].label,
        if (draft.otherSelectedByQuestion[i] == true &&
            (draft.otherTextByQuestion[i] ?? '').trim().isNotEmpty)
          (draft.otherTextByQuestion[i] ?? '').trim(),
      ];
      if (parts.isEmpty) {
        skipped.add(i);
        continue;
      }
      final answer = parts.join(', ');
      if (prompt.questions.length == 1) {
        return (text: answer, skippedIndices: const []);
      }
      lines.add('${q.prompt} → $answer');
    }
    return (text: lines.join('\n'), skippedIndices: skipped);
  }
}
