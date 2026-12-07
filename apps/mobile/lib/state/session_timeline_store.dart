import 'dart:async';
import 'dart:collection';

import 'package:kiteon_client/kiteon_client.dart';

import 'local_cache.dart';
import 'session_completion_tracker.dart';
import 'session_directory_state.dart';
import 'session_types.dart';

/// Manages in-memory [ThreadTimelineState] LRU caching, lazy per-thread disk
/// hydration, active and pinned-pane subscriptions, sync-batch ingestion,
/// on-demand older history pagination, and live event dispatch.
class SessionTimelineStore {
  SessionTimelineStore({
    required SessionRuntimeHost host,
    required LocalCache? localCache,
    required SessionDirectoryState directory,
    required SessionCompletionTracker completions,
    required void Function(ThreadSummary summary) onUpsertThread,
  })  : _host = host,
        _localCache = localCache,
        _directory = directory,
        _completions = completions,
        _onUpsertThread = onUpsertThread;

  static const int _kMaxInMemoryTimelines = 20;

  final SessionRuntimeHost _host;
  final LocalCache? _localCache;
  final SessionDirectoryState _directory;
  final SessionCompletionTracker _completions;
  final void Function(ThreadSummary summary) _onUpsertThread;

  final Map<String, ThreadTimelineState> _timelines = {};
  final List<String> _timelineLru = [];
  final Set<String> _subscribedThreads = {};
  final Set<String> _pinnedPaneThreadIds = {};
  final Map<String, int> _pinEpochByThread = {};
  final Map<String, Object> _loadingOlderHistoryTokens = {};
  final Map<String, Set<Object>> _loadingThreadTokens = {};
  SyncBatch? _lastAppliedBatch;

  late final Map<String, ThreadTimelineState> _timelinesView =
      UnmodifiableMapView<String, ThreadTimelineState>(_timelines);
  late final Set<String> _pinnedPaneThreadIdsView =
      UnmodifiableSetView<String>(_pinnedPaneThreadIds);

  Map<String, ThreadTimelineState> get timelines => _timelinesView;
  Set<String> get pinnedPaneThreadIds => Set.unmodifiable(_pinnedPaneThreadIds);
  Set<String> get pinnedPaneThreadIdsView => _pinnedPaneThreadIdsView;

  ThreadTimelineState? timelineFor(String threadId) => _timelines[threadId];

  ThreadTimelineState? get activeTimeline {
    final id = _host.selectedThreadId;
    return id != null ? _timelines[id] : null;
  }

  bool isThreadSubscribed(String threadId) =>
      _subscribedThreads.contains(threadId);

  bool isThreadLoading(String threadId) =>
      _loadingThreadTokens[threadId]?.isNotEmpty ?? false;

  bool isLoadingOlderHistory(String threadId) =>
      _loadingOlderHistoryTokens.containsKey(threadId);

  bool get isActiveThreadLoading {
    final id = _host.selectedThreadId;
    return id != null && isThreadLoading(id);
  }

  int pinEpochFor(String threadId) => _pinEpochByThread[threadId] ?? 0;

  void updateTitle(String threadId, String title) {
    _timelines[threadId]?.updateTitle(title);
  }

  void removeSubscription(String threadId) {
    _subscribedThreads.remove(threadId);
  }

  void removeDanglingSubscription(String threadId, KiteonClient? client) {
    _pinnedPaneThreadIds.remove(threadId);
    _subscribedThreads.remove(threadId);
    if (client != null && client.isConnected) {
      unawaited(client.unsubscribeThread(threadId).catchError((Object _) {}));
    }
  }

  void unsubscribeIfUnpinned(String threadId, {KiteonClient? clientOverride}) {
    if (_pinnedPaneThreadIds.contains(threadId)) return;
    _subscribedThreads.remove(threadId);
    final client = clientOverride ?? _host.client;
    if (client != null && client.isConnected) {
      unawaited(client.unsubscribeThread(threadId).catchError((Object _) {}));
    }
  }

  ({int afterSeq, String? syncEpoch}) computeBootstrapSubscribeCursor(
    String threadId,
  ) {
    final tl = _timelines[threadId];
    if (tl == null) {
      return (afterSeq: 0, syncEpoch: null);
    }
    final canUseCachedSeq = tl.isCachedPreview &&
        tl.canResumeIncremental &&
        tl.lastSeq > 0 &&
        tl.syncEpoch != null;
    final afterSeq =
        (!tl.isCachedPreview || canUseCachedSeq) ? tl.lastSeq : 0;
    final syncEpoch = afterSeq > 0 ? tl.syncEpoch : null;
    return (afterSeq: afterSeq, syncEpoch: syncEpoch);
  }

  void hydrateCachedTimelines(Map<String, CachedTimelineSnapshot> snapshots) {
    for (final entry in snapshots.entries) {
      final tl = _timelines.putIfAbsent(
          entry.key, () => ThreadTimelineState(threadId: entry.key));
      tl.hydrateCachedPreview(
        title: entry.value.title,
        config: entry.value.config,
        entries: entry.value.entries,
        lastSeq: entry.value.lastSeq,
        syncEpoch: entry.value.syncEpoch,
        activeSegmentId: entry.value.activeSegmentId,
        canResumeIncremental: entry.value.canResumeIncremental,
      );
      touchTimelineLru(entry.key);
    }
  }

  void touchTimelineLru(String threadId) {
    _timelineLru.remove(threadId);
    _timelineLru.add(threadId);
    while (_timelineLru.length > _kMaxInMemoryTimelines) {
      String? evictId;
      for (final candidate in _timelineLru) {
        if (candidate != _host.selectedThreadId &&
            !_subscribedThreads.contains(candidate) &&
            !_pinnedPaneThreadIds.contains(candidate) &&
            !_loadingThreadTokens.containsKey(candidate)) {
          evictId = candidate;
          break;
        }
      }
      if (evictId == null) break;
      _timelineLru.remove(evictId);
      _timelines.remove(evictId);
    }
  }

  bool shouldLoadThreadFromCache(String threadId) {
    if (_host.isDisposed || _host.isDemoMode || _localCache == null) {
      return false;
    }
    if (_timelines.containsKey(threadId)) return false;
    final hostKey = _host.activeHostKey;
    if (hostKey == null || hostKey.isEmpty) return false;
    return _localCache.hasCachedTimeline(hostKey, threadId);
  }

  Future<ThreadTimelineState?> ensureThreadHydratedFromDisk(
    String threadId,
  ) async {
    final existing = _timelines[threadId];
    if (existing != null) {
      touchTimelineLru(threadId);
      return existing;
    }
    if (_host.isDisposed || _host.isDemoMode || _localCache == null) {
      return null;
    }
    final hostKey = _host.activeHostKey;
    if (hostKey == null || hostKey.isEmpty) return null;
    final startConnectEpoch = _host.connectEpoch;
    final startDeleteEpoch = _host.threadDeleteEpoch;
    final snap = await _localCache.loadThreadTimeline(hostKey, threadId);
    if (_host.isDisposed ||
        snap == null ||
        _host.isDemoMode ||
        _host.activeHostKey != hostKey ||
        _host.connectEpoch != startConnectEpoch ||
        _host.threadDeleteEpoch != startDeleteEpoch ||
        (_directory.threads.isNotEmpty &&
            !_directory.threads.any((t) => t.threadId == threadId))) {
      return null;
    }
    final afterRead = _timelines[threadId];
    if (afterRead != null &&
        (!afterRead.isCachedPreview || afterRead.entries.isNotEmpty)) {
      touchTimelineLru(threadId);
      return afterRead;
    }
    final tl = _timelines.putIfAbsent(
        threadId, () => ThreadTimelineState(threadId: threadId));
    tl.hydrateCachedPreview(
      title: snap.title,
      config: snap.config,
      entries: snap.entries,
      lastSeq: snap.lastSeq,
      syncEpoch: snap.syncEpoch,
      activeSegmentId: snap.activeSegmentId,
      canResumeIncremental: snap.canResumeIncremental,
    );
    touchTimelineLru(threadId);
    return tl;
  }

  /// Synchronizes the set of concurrently pinned multi-pane cockpit threads
  /// (ADR 0009). Pinned threads stay subscribed alongside [selectedThreadId],
  /// survive focus switches without redundant unsubscribe/re-subscribe churn,
  /// are protected from timeline LRU eviction, and automatically re-subscribe
  /// after reconnects.
  Future<void> setPinnedPaneThreads(Iterable<String> threadIds) async {
    if (_host.isDisposed) return;
    final nextSet = <String>{
      for (final raw in threadIds)
        if (raw.trim().isNotEmpty) raw.trim(),
    };
    final added = nextSet.difference(_pinnedPaneThreadIds);
    final removed = _pinnedPaneThreadIds.difference(nextSet);
    if (added.isEmpty && removed.isEmpty) return;

    _pinnedPaneThreadIds
      ..clear()
      ..addAll(nextSet);

    final client = _host.client;
    for (final tid in removed) {
      _pinEpochByThread[tid] = (_pinEpochByThread[tid] ?? 0) + 1;
      if (tid != _host.selectedThreadId) {
        _subscribedThreads.remove(tid);
        if (client != null && client.isConnected) {
          unawaited(client.unsubscribeThread(tid).catchError((Object _) {}));
        }
      }
    }
    for (final tid in added) {
      _pinEpochByThread[tid] = (_pinEpochByThread[tid] ?? 0) + 1;
      if (_timelines.containsKey(tid)) {
        touchTimelineLru(tid);
      }
    }
    _host.safeNotify();

    if (added.isEmpty) return;
    final epoch = _host.connectEpoch;
    final pending = <Future<void>>[];
    for (final tid in added) {
      final pinEpoch = _pinEpochByThread[tid] ?? 0;
      if (client == null || !client.isConnected) {
        if (shouldLoadThreadFromCache(tid)) {
          pending.add(
            ensureThreadHydratedFromDisk(tid).then((hydrated) {
              if (!_host.isDisposed && hydrated != null) {
                _host.safeNotify();
              }
            }),
          );
        }
      } else if (!_subscribedThreads.contains(tid)) {
        pending.add(subscribePinnedThread(
          tid,
          connectEpoch: epoch,
          pinEpoch: pinEpoch,
        ));
      }
    }
    if (pending.isNotEmpty) {
      await Future.wait(pending);
    }
  }

  Future<void> subscribePinnedThread(
    String threadId, {
    required int connectEpoch,
    required int pinEpoch,
  }) async {
    final client = _host.client;
    bool isStillValid() =>
        !_host.isDisposed &&
        identical(_host.client, client) &&
        connectEpoch == _host.connectEpoch &&
        _pinnedPaneThreadIds.contains(threadId) &&
        (_pinEpochByThread[threadId] ?? 0) == pinEpoch;

    if (client == null || !client.isConnected || !isStillValid()) {
      return;
    }
    if (shouldLoadThreadFromCache(threadId)) {
      final hydrated = await ensureThreadHydratedFromDisk(threadId);
      if (!isStillValid()) {
        return;
      }
      if (hydrated != null) {
        _host.safeNotify();
      }
    }
    final state = _timelines.putIfAbsent(
        threadId, () => ThreadTimelineState(threadId: threadId));
    touchTimelineLru(threadId);
    final canUseCachedSeq = state.isCachedPreview &&
        state.canResumeIncremental &&
        state.lastSeq > 0 &&
        state.syncEpoch != null;
    final afterSeq =
        (!state.isCachedPreview || canUseCachedSeq) ? state.lastSeq : 0;
    final syncEpoch = afterSeq > 0 ? state.syncEpoch : null;

    final loadToken = Object();
    final tokens = _loadingThreadTokens.putIfAbsent(threadId, () => <Object>{});
    final becameLoading = tokens.isEmpty;
    tokens.add(loadToken);
    var clearedLoading = false;
    void finishLoading({required bool notifyIfRemoved}) {
      if (clearedLoading) return;
      clearedLoading = true;
      final activeTokens = _loadingThreadTokens[threadId];
      if (activeTokens == null || !activeTokens.remove(loadToken)) return;
      if (activeTokens.isEmpty) {
        _loadingThreadTokens.remove(threadId);
        if (notifyIfRemoved) {
          _host.safeNotify();
        }
      }
    }

    if (becameLoading) {
      _host.safeNotify();
    }
    try {
      SyncBatch batch;
      var attempt = 0;
      while (true) {
        batch = await client.subscribeThread(
          threadId,
          afterSeq: afterSeq,
          syncEpoch: syncEpoch,
        );
        if (batch.historyError == null) break;
        if (attempt > 0 || !isStillValid()) {
          break;
        }
        attempt += 1;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (_host.isDisposed ||
          !identical(_host.client, client) ||
          connectEpoch != _host.connectEpoch) {
        finishLoading(notifyIfRemoved: true);
        return;
      }
      if (!isStillValid()) {
        if (!_pinnedPaneThreadIds.contains(threadId) &&
            _host.selectedThreadId != threadId) {
          _subscribedThreads.remove(threadId);
          unawaited(
              client.unsubscribeThread(threadId).catchError((Object _) {}));
        }
        finishLoading(notifyIfRemoved: true);
        return;
      }
      if (batch.historyError != null) {
        _subscribedThreads.remove(threadId);
        unawaited(client.unsubscribeThread(threadId).catchError((Object _) {}));
        applySyncBatchOnce(batch);
        return;
      }
      _subscribedThreads.add(threadId);
      final alreadyApplied = identical(_lastAppliedBatch, batch);
      finishLoading(notifyIfRemoved: alreadyApplied);
      applySyncBatchOnce(batch);
      if (alreadyApplied &&
          batch.thread.status == 'idle' &&
          (batch.threadId == _host.selectedThreadId ||
              _pinnedPaneThreadIds.contains(batch.threadId))) {
        unawaited(_host.maybeDrainQueue(batch.threadId));
      }
    } catch (err) {
      if (_host.isDisposed ||
          !identical(_host.client, client) ||
          connectEpoch != _host.connectEpoch) {
        return;
      }
      _host.setLastError(err.toString());
      _host.safeNotify();
    } finally {
      finishLoading(notifyIfRemoved: true);
    }
  }

  Future<SyncBatch> _subscribeWithHistoryRetry(
    KiteonClient client,
    String threadId, {
    required int afterSeq,
    required String? syncEpoch,
    required int selectEpoch,
  }) async {
    var attempt = 0;
    while (true) {
      final batch = await client.subscribeThread(
        threadId,
        afterSeq: afterSeq,
        syncEpoch: syncEpoch,
      );
      if (batch.historyError == null) {
        if (attempt > 0) {
          _host.setLastError(null);
          _host.safeNotify();
        }
        return batch;
      }
      final failed = batch;
      if (attempt > 0 ||
          _host.isDisposed ||
          !identical(_host.client, client) ||
          selectEpoch != _host.selectEpoch) {
        return failed;
      }
      attempt += 1;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  Future<void> subscribeCurrentThread(
    String threadId, {
    required int selectEpoch,
    Future<SyncBatch>? preflightBatch,
  }) async {
    final client = _host.client;
    if (_host.isDisposed ||
        client == null ||
        !client.isConnected ||
        selectEpoch != _host.selectEpoch) {
      return;
    }
    if (preflightBatch == null && shouldLoadThreadFromCache(threadId)) {
      final hydrated = await ensureThreadHydratedFromDisk(threadId);
      if (_host.isDisposed ||
          !identical(_host.client, client) ||
          selectEpoch != _host.selectEpoch) {
        return;
      }
      if (hydrated != null) {
        _host.safeNotify();
      }
    }
    final state = _timelines.putIfAbsent(
        threadId, () => ThreadTimelineState(threadId: threadId));
    touchTimelineLru(threadId);
    final canUseCachedSeq = state.isCachedPreview &&
        state.canResumeIncremental &&
        state.lastSeq > 0 &&
        state.syncEpoch != null;
    final afterSeq =
        (!state.isCachedPreview || canUseCachedSeq) ? state.lastSeq : 0;
    final syncEpoch = afterSeq > 0 ? state.syncEpoch : null;
    // Use a per-invocation unique token so a stale call finishing after
    // disconnect/reconnect can never clear a newer subscription's loading flag.
    final loadToken = Object();
    final tokens = _loadingThreadTokens.putIfAbsent(threadId, () => <Object>{});
    final becameLoading = tokens.isEmpty;
    tokens.add(loadToken);
    var clearedLoading = false;
    void finishLoading({required bool notifyIfRemoved}) {
      if (clearedLoading) return;
      clearedLoading = true;
      final activeTokens = _loadingThreadTokens[threadId];
      if (activeTokens == null || !activeTokens.remove(loadToken)) return;
      if (activeTokens.isEmpty) {
        _loadingThreadTokens.remove(threadId);
        if (notifyIfRemoved) {
          _host.safeNotify();
        }
      }
    }

    if (becameLoading) {
      _host.safeNotify();
    }
    try {
      SyncBatch batch;
      if (preflightBatch != null) {
        batch = await preflightBatch;
        if (_host.isDisposed ||
            !identical(_host.client, client) ||
            selectEpoch != _host.selectEpoch) {
          finishLoading(notifyIfRemoved: true);
          return;
        }
        if (batch.historyError != null) {
          batch = await _subscribeWithHistoryRetry(
            client,
            threadId,
            afterSeq: afterSeq,
            syncEpoch: syncEpoch,
            selectEpoch: selectEpoch,
          );
        }
      } else {
        batch = await _subscribeWithHistoryRetry(
          client,
          threadId,
          afterSeq: afterSeq,
          syncEpoch: syncEpoch,
          selectEpoch: selectEpoch,
        );
      }
      if (_host.isDisposed ||
          !identical(_host.client, client) ||
          selectEpoch != _host.selectEpoch) {
        finishLoading(notifyIfRemoved: true);
        return;
      }
      if (batch.historyError != null) {
        _subscribedThreads.remove(threadId);
        unawaited(client.unsubscribeThread(threadId).catchError((Object _) {}));
        applySyncBatchOnce(batch);
        return;
      }
      _subscribedThreads.add(threadId);
      final alreadyApplied = identical(_lastAppliedBatch, batch);
      finishLoading(notifyIfRemoved: alreadyApplied);
      applySyncBatchOnce(batch);
      // On real daemons, `sync_batch` arrives on the broadcast stream BEFORE
      // `subscribeThread()` resolves — at that instant `_subscribedThreads` did
      // not yet contain `threadId`, so `applySyncBatchOnce` skipped auto-drain.
      // Always re-evaluate queue drain once subscription is confirmed active.
      if (alreadyApplied &&
          batch.thread.status == 'idle' &&
          (batch.threadId == _host.selectedThreadId ||
              _pinnedPaneThreadIds.contains(batch.threadId))) {
        unawaited(_host.maybeDrainQueue(batch.threadId));
      }
    } finally {
      finishLoading(notifyIfRemoved: true);
    }
  }

  void applySyncBatchOnce(SyncBatch batch) {
    if (batch.historyError != null) {
      _host.setLastError(batch.historyError);
      _host.safeNotify();
      return;
    }
    if (identical(_lastAppliedBatch, batch)) return;
    _lastAppliedBatch = batch;
    final state = _timelines.putIfAbsent(
        batch.threadId, () => ThreadTimelineState(threadId: batch.threadId));
    final prevSummary = _completions.lastKnownThread(batch.threadId);
    final prevWasPreview = state.isCachedPreview;
    final prevLastSeq = state.lastSeq;
    final prevSyncEpoch = state.syncEpoch;
    final prevTitle = state.title;
    final prevStatus = state.status;
    state.applySyncBatch(batch);
    touchTimelineLru(batch.threadId);
    _onUpsertThread(batch.thread);
    _completions.updateObservedStateAfterSyncBatch(
      batch: batch,
      state: state,
      prevSummary: prevSummary,
      prevLastSeq: prevLastSeq,
      pinnedPaneThreadIds: _pinnedPaneThreadIds,
    );
    final hostKey = _host.activeHost?.daemonIdentityPub;
    final missingOnDisk = hostKey != null &&
        hostKey.isNotEmpty &&
        _localCache != null &&
        !_localCache.hasCachedTimeline(hostKey, batch.threadId);
    final timelineMutated = prevWasPreview ||
        missingOnDisk ||
        batch.fullReset ||
        batch.events.isNotEmpty ||
        state.lastSeq != prevLastSeq ||
        state.syncEpoch != prevSyncEpoch ||
        state.title != prevTitle ||
        state.status != prevStatus;
    _host.scheduleCacheSave(
        dirtyThreadId: timelineMutated ? batch.threadId : null);
    _host.safeNotify();
    if (batch.thread.status == 'idle' &&
        (batch.threadId == _host.selectedThreadId ||
            _pinnedPaneThreadIds.contains(batch.threadId)) &&
        _subscribedThreads.contains(batch.threadId)) {
      unawaited(_host.maybeDrainQueue(batch.threadId));
    }
  }

  /// Loads the next older page of history for [threadId] (or the currently
  /// selected thread) on demand and prepends it to the live timeline without
  /// blocking initial render.
  Future<bool> loadOlderHistory([String? threadId]) async {
    final tid = threadId ?? _host.selectedThreadId;
    final client = _host.client;
    if (_host.isDisposed ||
        tid == null ||
        tid.isEmpty ||
        client == null ||
        !client.isConnected) {
      return false;
    }
    if (_loadingOlderHistoryTokens.containsKey(tid)) return false;
    final timeline = _timelines[tid];
    if (timeline == null ||
        timeline.isCachedPreview ||
        !timeline.hasOlderHistory) {
      return false;
    }
    var cursor = timeline.olderHistoryCursor;
    if (cursor == null || cursor.isEmpty) return false;

    final startConnectEpoch = _host.connectEpoch;
    final startDeleteEpoch = _host.threadDeleteEpoch;
    final expectedEpoch = timeline.syncEpoch;
    final startResetGen = timeline.resetGeneration;
    final loadToken = Object();
    _loadingOlderHistoryTokens[tid] = loadToken;
    _host.safeNotify();
    bool isStale() =>
        _host.isDisposed ||
        !identical(_host.client, client) ||
        _host.connectEpoch != startConnectEpoch ||
        _host.threadDeleteEpoch != startDeleteEpoch ||
        !identical(_timelines[tid], timeline) ||
        timeline.resetGeneration != startResetGen ||
        timeline.syncEpoch != expectedEpoch;
    var loadedAny = false;
    try {
      // Skip up to 5 empty/filtered/metadata-only upstream pages in one user
      // action so tapping or scrolling to top always produces visible earlier
      // messages or reaches origin.
      for (var step = 0; step < 5; step += 1) {
        final page = await client.getThreadHistory(
          tid,
          cursor!,
          syncEpoch: expectedEpoch,
        );
        if (isStale() || timeline.olderHistoryCursor != cursor) {
          return false;
        }
        final prevEntries = timeline.entries;
        final prevCount = prevEntries.length;
        final prevFirst = prevEntries.isNotEmpty ? prevEntries.first : null;
        final accepted = timeline.prependOlderHistoryPage(page);
        if (!accepted) {
          // Timeline epoch shifted while paging: resync cleanly from current tail.
          if (_host.selectedThreadId == tid) {
            unawaited(
                subscribeCurrentThread(tid, selectEpoch: _host.selectEpoch));
          } else if (_pinnedPaneThreadIds.contains(tid)) {
            unawaited(subscribePinnedThread(
              tid,
              connectEpoch: _host.connectEpoch,
              pinEpoch: _pinEpochByThread[tid] ?? 0,
            ));
          }
          return false;
        }
        final nextEntries = timeline.entries;
        final visibleChanged = nextEntries.length != prevCount ||
            (nextEntries.isNotEmpty &&
                !identical(nextEntries.first, prevFirst));
        if (visibleChanged) {
          loadedAny = true;
          break;
        }
        if (!page.hasOlder) {
          loadedAny = true;
          break;
        }
        final nextCursor = page.nextCursor;
        if (nextCursor == null || nextCursor.isEmpty || nextCursor == cursor) {
          break;
        }
        cursor = nextCursor;
      }
      if (loadedAny) {
        _host.scheduleCacheSave(dirtyThreadId: tid);
      }
      return loadedAny;
    } catch (err) {
      if (isStale()) return false;
      if (err is KiteonClientException && err.code == 'SYNC_EPOCH_CHANGED') {
        if (_host.selectedThreadId == tid) {
          unawaited(
              subscribeCurrentThread(tid, selectEpoch: _host.selectEpoch));
        } else if (_pinnedPaneThreadIds.contains(tid)) {
          unawaited(subscribePinnedThread(
            tid,
            connectEpoch: _host.connectEpoch,
            pinEpoch: _pinEpochByThread[tid] ?? 0,
          ));
        }
        return false;
      }
      _host.setLastError(err.toString());
      return false;
    } finally {
      if (identical(_loadingOlderHistoryTokens[tid], loadToken)) {
        _loadingOlderHistoryTokens.remove(tid);
        if (!_host.isDisposed) {
          _host.safeNotify();
        }
      }
    }
  }

  void handleLiveEvent(EventRecord event) {
    final existing = _timelines[event.threadId];
    final isTracked = existing != null ||
        _subscribedThreads.contains(event.threadId) ||
        _pinnedPaneThreadIds.contains(event.threadId) ||
        event.threadId == _host.selectedThreadId;
    if (!isTracked) {
      final hostKey = _host.activeHost?.daemonIdentityPub;
      if (!_host.isDemoMode &&
          hostKey != null &&
          hostKey.isNotEmpty &&
          _localCache != null &&
          _localCache.hasCachedTimeline(hostKey, event.threadId)) {
        // Drop late trailing events for unsubscribed threads already cached on disk
        // so a single post-unsubscribe frame never overwrites a full cached history.
        return;
      }
    }
    final state = existing ??
        _timelines.putIfAbsent(event.threadId,
            () => ThreadTimelineState(threadId: event.threadId));
    final hadEntriesBefore = state.entryCount > 0;
    if (state.applyEvent(event)) {
      touchTimelineLru(event.threadId);
      final isStreamChunk =
          event.kind == 'message_chunk' || event.kind == 'thought_chunk';
      _host.scheduleCacheSave(
        dirtyThreadId: isTracked ? event.threadId : null,
        streaming: isStreamChunk,
      );
      if (isStreamChunk) {
        if (event.threadId == _host.selectedThreadId ||
            _pinnedPaneThreadIds.contains(event.threadId)) {
          _host.scheduleStreamNotify();
        } else if (!hadEntriesBefore && state.entryCount > 0) {
          _host.safeNotify();
        }
      } else {
        _host.safeNotify();
      }

      final matchedSummary = _directory.threadById(event.threadId);
      final threadTitle = state.title.isNotEmpty
          ? state.title
          : (matchedSummary?.title ?? 'Kiteon');

      if (event.kind == 'user_message' ||
          event.kind == 'assistant_delta' ||
          event.kind == 'tool_call') {
        if (state.status == 'running') {
          _completions.clearTurnTrackingForActiveRun(
            event.threadId,
            clearCancel: event.kind == 'user_message',
          );
        }
      } else if (event.kind == 'permission_request') {
        final reqId = event.payload['requestId'];
        final permTitle = event.payload['title'];
        if (reqId is String && reqId.isNotEmpty) {
          _completions.notifyPermissionRequiredFromEvent(
            threadId: event.threadId,
            requestId: reqId,
            threadTitle: threadTitle,
            permissionTitle: permTitle is String ? permTitle : '',
          );
        }
      } else if (event.kind == 'turn_completed') {
        final stopReason = event.payload['stopReason'] is String
            ? event.payload['stopReason']! as String
            : 'end_turn';
        _completions.handleThreadTurnCompleted(
          threadId: event.threadId,
          seq: event.seq,
          updatedAt: matchedSummary?.updatedAt ?? event.ts,
          threadTitle: threadTitle,
          workspaceTitle: matchedSummary?.workspaceTitle,
          stopReason: stopReason,
          pinnedPaneThreadIds: _pinnedPaneThreadIds,
        );
        unawaited(_host.maybeDrainQueue(event.threadId));
      }
    }
  }

  bool removeThreadState(String threadId) {
    _pinnedPaneThreadIds.remove(threadId);
    _pinEpochByThread[threadId] = (_pinEpochByThread[threadId] ?? 0) + 1;
    _subscribedThreads.remove(threadId);
    _loadingOlderHistoryTokens.remove(threadId);
    _loadingThreadTokens.remove(threadId);
    _timelineLru.remove(threadId);
    return _timelines.remove(threadId) != null;
  }

  void clearClientRuntimeState() {
    _subscribedThreads.clear();
    _loadingOlderHistoryTokens.clear();
    _loadingThreadTokens.clear();
  }

  void resetAll() {
    _pinnedPaneThreadIds.clear();
    _pinEpochByThread.clear();
    _subscribedThreads.clear();
    _loadingOlderHistoryTokens.clear();
    _loadingThreadTokens.clear();
    _timelines.clear();
    _timelineLru.clear();
  }
}
