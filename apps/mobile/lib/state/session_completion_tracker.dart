import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../notify/notification_service.dart';
import 'file_kv_store.dart';
import 'read_state_store.dart';
import 'session_types.dart';

/// Minimal read-only host view required by [SessionCompletionTracker].
abstract interface class SessionCompletionHost {
  bool get isDisposed;
  String? get activeHostKey;
  String? get effectiveReadHostKey;
  String? get selectedThreadId;
}

/// Tracks read/unread thread state, turn-completion detection across reconnects
/// and live events, cancel suppression, in-app completion alerts, and OS
/// notification delivery/cancellation.
class SessionCompletionTracker {
  SessionCompletionTracker({
    required SessionCompletionHost host,
    ThreadReadStore? readStateStore,
    NotificationService? notificationService,
    required VoidCallback onReadStateChanged,
  })  : _host = host,
        _ownsReadStateStore = readStateStore == null,
        _readStateStore = readStateStore ??
            ThreadReadStore(InMemoryBlobStore(), debounce: Duration.zero),
        _notificationService = notificationService,
        _onReadStateChanged = onReadStateChanged {
    _readStateStore.addListener(_onReadStateChanged);
  }

  final SessionCompletionHost _host;
  final bool _ownsReadStateStore;
  final ThreadReadStore _readStateStore;
  final NotificationService? _notificationService;
  final VoidCallback _onReadStateChanged;

  final StreamController<ThreadCompletionAlert> _completionAlertsCtrl =
      StreamController<ThreadCompletionAlert>.broadcast();
  final Map<String, ThreadSummary> _lastKnownThreadsById = {};
  final Set<String> _preCloseActiveThreadIds = {};
  final Map<String, ({int atMs, int seq})> _recentCancelByThread = {};
  final Map<String, ({int seq, int updatedAt, int atMs, String token})>
      _lastCompletionNoticeByThread = {};

  bool _isForegrounded = true;
  bool _isContentLocked = false;

  ThreadReadStore get readStateStore => _readStateStore;
  Stream<ThreadCompletionAlert> get completionAlerts =>
      _completionAlertsCtrl.stream;
  bool get isForegrounded => _isForegrounded;
  bool get isContentVisible => _isForegrounded && !_isContentLocked;

  ThreadSummary? lastKnownThread(String threadId) =>
      _lastKnownThreadsById[threadId];

  void recordKnownThread(ThreadSummary summary) {
    _lastKnownThreadsById[summary.threadId] = summary;
  }

  void setPreCloseActiveThreadIds(Iterable<String> threadIds) {
    _preCloseActiveThreadIds
      ..clear()
      ..addAll(threadIds);
  }

  Future<void> loadStore(Duration timeout) =>
      _readStateStore.load().timeout(timeout);

  Future<void> flushStore() => _readStateStore.flush();

  Future<void> removeHost(String hostKey) =>
      _readStateStore.removeHost(hostKey);

  void markObservedEmptyIfAvailable(String threadId) {
    final hostKey = _host.effectiveReadHostKey;
    if (hostKey != null && hostKey.isNotEmpty) {
      _readStateStore.markObservedEmpty(hostKey, threadId);
    }
  }

  bool isThreadUnread(List<ThreadSummary> threads, String threadId) {
    final hostKey = _host.effectiveReadHostKey;
    if (hostKey == null || hostKey.isEmpty || threadId.isEmpty) return false;
    final matched = threads.where((t) => t.threadId == threadId).firstOrNull;
    if (matched != null && matched.status != 'idle') return false;
    return _readStateStore.isUnread(hostKey, threadId);
  }

  Set<String> unreadThreadIds(List<ThreadSummary> threads) {
    final hostKey = _host.effectiveReadHostKey;
    if (hostKey == null || hostKey.isEmpty || threads.isEmpty) {
      return const <String>{};
    }
    final raw = _readStateStore.unreadThreadIdsFor(hostKey);
    if (raw.isEmpty) return const <String>{};
    final idleIds = <String>{
      for (final t in threads)
        if (t.status == 'idle') t.threadId,
    };
    return Set.unmodifiable(raw.where(idleIds.contains).toSet());
  }

  bool isThreadCompletedDisplay(
    ThreadSummary thread,
    ThreadTimelineState? timeline,
  ) {
    if (thread.status != 'idle') return false;
    final hostKey = _host.effectiveReadHostKey;
    if (hostKey != null &&
        hostKey.isNotEmpty &&
        (_readStateStore.isUnread(hostKey, thread.threadId) ||
            _readStateStore.isObservedCompleted(hostKey, thread.threadId))) {
      return true;
    }
    if (timeline != null &&
        (!timeline.isCachedPreview || timeline.entries.isNotEmpty)) {
      return timeline.entries
          .any((e) => e.kind != TimelineEntryKind.segmentDivider);
    }
    if (hostKey != null &&
        hostKey.isNotEmpty &&
        _readStateStore.isObservedEmpty(hostKey, thread.threadId)) {
      return false;
    }
    if (thread.latestSeq >= 4) return true;
    return thread.latestSeq == 0 && thread.updatedAt > thread.createdAt + 1000;
  }

  String displayStatusForThread(
    List<ThreadSummary> threads,
    ThreadSummary thread,
    ThreadTimelineState? timeline,
  ) {
    switch (thread.status) {
      case 'running':
      case 'waiting_permission':
      case 'error':
        return thread.status;
      default:
        if (isThreadUnread(threads, thread.threadId)) return 'completed_unread';
        if (isThreadCompletedDisplay(thread, timeline)) return 'completed';
        return 'idle';
    }
  }

  void markThreadRead(String threadId) {
    final hostKey = _host.effectiveReadHostKey;
    if (_host.isDisposed ||
        hostKey == null ||
        hostKey.isEmpty ||
        threadId.isEmpty) {
      return;
    }
    _readStateStore.markRead(hostKey, threadId);
    unawaited(
      _notificationService
              ?.cancelThreadNotifications(threadId)
              .catchError((Object _) {}) ??
          Future<void>.value(),
    );
  }

  void markSelectedThreadVisibleRead(String threadId) {
    final hostKey = _host.effectiveReadHostKey;
    if (hostKey != null && hostKey.isNotEmpty) {
      _readStateStore.markRead(hostKey, threadId);
    }
    unawaited(
      _notificationService
              ?.cancelThreadNotifications(threadId)
              .catchError((Object _) {}) ??
          Future<void>.value(),
    );
  }

  void markAllThreadsRead() {
    final hostKey = _host.effectiveReadHostKey;
    if (_host.isDisposed || hostKey == null || hostKey.isEmpty) return;
    final unreadIds = _readStateStore.unreadThreadIdsFor(hostKey);
    _readStateStore.markAllRead(hostKey);
    final notifs = _notificationService;
    if (notifs != null) {
      for (final tid in unreadIds) {
        unawaited(
            notifs.cancelThreadNotifications(tid).catchError((Object _) {}));
      }
    }
  }

  void setContentLocked(bool locked) {
    if (_isContentLocked == locked) return;
    _isContentLocked = locked;
    final selected = _host.selectedThreadId;
    if (isContentVisible && selected != null) {
      markThreadRead(selected);
    }
  }

  void setForegrounded(
    bool foregrounded, {
    required VoidCallback onBackgrounded,
  }) {
    _isForegrounded = foregrounded;
    if (!foregrounded) {
      onBackgrounded();
    } else if (isContentVisible && _host.selectedThreadId != null) {
      markThreadRead(_host.selectedThreadId!);
    }
  }

  ({int atMs, int seq}) recordManualCancel(String threadId, int seq) {
    final record = (
      atMs: DateTime.now().millisecondsSinceEpoch,
      seq: seq,
    );
    _recentCancelByThread[threadId] = record;
    return record;
  }

  void clearManualCancelIfMatches(
    String threadId,
    ({int atMs, int seq}) record,
  ) {
    if (_recentCancelByThread[threadId] == record) {
      _recentCancelByThread.remove(threadId);
    }
  }

  bool _isRecentlyCancelled(String threadId, int nowMs) {
    final cancel = _recentCancelByThread[threadId];
    if (cancel == null) return false;
    if (nowMs - cancel.atMs <= 15000) return true;
    _recentCancelByThread.remove(threadId);
    return false;
  }

  void clearTurnTrackingForActiveRun(
    String threadId, {
    bool clearCancel = false,
  }) {
    if (clearCancel) {
      _recentCancelByThread.remove(threadId);
    } else {
      final cancel = _recentCancelByThread[threadId];
      if (cancel != null &&
          DateTime.now().millisecondsSinceEpoch - cancel.atMs > 1500) {
        _recentCancelByThread.remove(threadId);
      }
    }
    _lastCompletionNoticeByThread.remove(threadId);
    final hostKey = _host.effectiveReadHostKey;
    if (hostKey != null && hostKey.isNotEmpty) {
      _readStateStore.markRead(hostKey, threadId);
    }
  }

  void reconcileThreadsForCompletions(
    List<ThreadSummary> nextThreads, {
    required bool detectCompletions,
    required bool Function(String threadId) isThreadSubscribed,
    required Set<String> pinnedPaneThreadIds,
  }) {
    final prevMap = Map<String, ThreadSummary>.of(_lastKnownThreadsById);
    final preCloseActive = Set<String>.of(_preCloseActiveThreadIds);
    if (detectCompletions) {
      _preCloseActiveThreadIds.clear();
    }
    _lastKnownThreadsById
      ..clear()
      ..addEntries(nextThreads.map((t) => MapEntry(t.threadId, t)));
    if (!detectCompletions || prevMap.isEmpty) return;

    for (final thread in nextThreads) {
      final prev = prevMap[thread.threadId];
      if (prev == null) continue;
      if (thread.status == 'running') {
        clearTurnTrackingForActiveRun(thread.threadId);
        continue;
      }
      if (thread.status == 'waiting_permission' &&
          prev.status != 'waiting_permission' &&
          !isThreadSubscribed(thread.threadId)) {
        notifyPermissionRequiredFromStatus(thread);
        continue;
      }
      if (thread.status != 'idle') continue;
      final wasActive =
          prev.status == 'running' || prev.status == 'waiting_permission';
      final wasPreCloseActiveCompleted =
          preCloseActive.contains(thread.threadId) &&
              (thread.latestSeq > prev.latestSeq ||
                  thread.updatedAt > prev.updatedAt);
      // Guard against lazy hydration (`0 -> N`), external renames (`title`
      // change), and external engine handoffs (`activeEngineId` change).
      final seqAdvanced = prev.latestSeq > 0 &&
          thread.title == prev.title &&
          thread.activeEngineId == prev.activeEngineId &&
          thread.latestSeq >= prev.latestSeq + 2;
      final unhydratedTimeAdvanced = prev.latestSeq == 0 &&
          thread.latestSeq == 0 &&
          thread.title == prev.title &&
          thread.workspaceTitle == prev.workspaceTitle &&
          thread.activeEngineId == prev.activeEngineId &&
          thread.updatedAt > prev.updatedAt + 1000;
      final completedWhileDisconnected = prev.status == 'idle' &&
          (wasPreCloseActiveCompleted || seqAdvanced || unhydratedTimeAdvanced);
      if (wasActive || completedWhileDisconnected) {
        handleThreadTurnCompleted(
          threadId: thread.threadId,
          seq: thread.latestSeq,
          updatedAt: thread.updatedAt,
          threadTitle: thread.title,
          workspaceTitle: thread.workspaceTitle,
          stopReason: 'end_turn',
          pinnedPaneThreadIds: pinnedPaneThreadIds,
        );
      }
    }
  }

  void notifyPermissionRequiredFromEvent({
    required String threadId,
    required String requestId,
    required String threadTitle,
    required String permissionTitle,
  }) {
    unawaited(
      _notificationService?.notifyPermissionRequired(
        threadId: threadId,
        requestId: requestId,
        threadTitle: threadTitle,
        permissionTitle: permissionTitle,
        hostKey: _host.activeHostKey,
      ),
    );
  }

  void notifyPermissionRequiredFromStatus(ThreadSummary thread) {
    final cleanTitle =
        thread.title.trim().isNotEmpty ? thread.title.trim() : 'Kiteon';
    unawaited(
      _notificationService?.notifyPermissionRequired(
        threadId: thread.threadId,
        requestId: 'status_${thread.threadId}_${thread.updatedAt}',
        threadTitle: cleanTitle,
        permissionTitle: '',
        hostKey: _host.effectiveReadHostKey,
        dedupToken:
            'status:${thread.threadId}:${thread.latestSeq}:${thread.updatedAt}',
      ),
    );
  }

  void cancelResolvedPermissionNotifications(
    String threadId,
    String requestId,
    ThreadTimelineState? timeline,
  ) {
    final notifs = _notificationService;
    if (notifs == null) return;
    unawaited(
      notifs
          .cancelPermissionNotification(threadId, requestId)
          .catchError((Object _) {}),
    );
    final stillHasOthers = timeline != null &&
        timeline.pendingPermissions.any((p) => p.requestId != requestId);
    if (!stillHasOthers) {
      unawaited(
        notifs
            .cancelThreadPermissionNotifications(threadId)
            .catchError((Object _) {}),
      );
    }
  }

  void updateObservedStateAfterSyncBatch({
    required SyncBatch batch,
    required ThreadTimelineState state,
    required ThreadSummary? prevSummary,
    required int prevLastSeq,
    required Set<String> pinnedPaneThreadIds,
  }) {
    if (batch.thread.status == 'running') {
      clearTurnTrackingForActiveRun(batch.threadId);
    } else if (batch.thread.status == 'idle') {
      EventRecord? lastTurnCompleted;
      for (final ev in batch.events) {
        if (ev.kind == 'turn_completed' && ev.seq > prevLastSeq) {
          lastTurnCompleted = ev;
        }
      }
      final wasActive = prevSummary != null &&
          (prevSummary.status == 'running' ||
              prevSummary.status == 'waiting_permission');
      final hasIncrementalCompletion =
          prevLastSeq > 0 && lastTurnCompleted != null;
      if (wasActive || hasIncrementalCompletion) {
        final rawStop = lastTurnCompleted?.payload['stopReason'];
        final stopReason = rawStop is String ? rawStop : 'end_turn';
        final effectiveSeq = lastTurnCompleted?.seq ?? batch.thread.latestSeq;
        handleThreadTurnCompleted(
          threadId: batch.threadId,
          seq: effectiveSeq,
          updatedAt: batch.thread.updatedAt,
          threadTitle:
              batch.thread.title.isNotEmpty ? batch.thread.title : state.title,
          workspaceTitle: batch.thread.workspaceTitle,
          stopReason: stopReason,
          pinnedPaneThreadIds: pinnedPaneThreadIds,
        );
      }
      final readHostKey = _host.effectiveReadHostKey;
      if (readHostKey != null && readHostKey.isNotEmpty) {
        final hasConversation = state.entries
            .any((e) => e.kind != TimelineEntryKind.segmentDivider);
        if (hasConversation) {
          if (!_readStateStore.isUnread(readHostKey, batch.threadId)) {
            _readStateStore.markCompletedRead(readHostKey, batch.threadId);
          }
        } else {
          _readStateStore.markObservedEmpty(readHostKey, batch.threadId);
        }
      }
    }
  }

  void handleThreadTurnCompleted({
    required String threadId,
    required int seq,
    required int updatedAt,
    required String threadTitle,
    String? workspaceTitle,
    required String stopReason,
    required Set<String> pinnedPaneThreadIds,
  }) {
    if (_host.isDisposed || threadId.isEmpty) return;
    unawaited(
      _notificationService
              ?.cancelThreadPermissionNotifications(threadId)
              .catchError((Object _) {}) ??
          Future<void>.value(),
    );
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (isCancelledStopReason(stopReason)) {
      _recentCancelByThread[threadId] = (atMs: nowMs, seq: seq);
      return;
    }
    if (_isRecentlyCancelled(threadId, nowMs)) {
      return;
    }
    final token = seq > 0
        ? 'seq:$seq'
        : (updatedAt > 0 ? 'ts:$updatedAt' : 'ts:${nowMs ~/ 1000}');
    final prevNotice = _lastCompletionNoticeByThread[threadId];
    if (prevNotice != null) {
      final sameSeq = seq > 0 && prevNotice.seq == seq;
      final sameUpdatedAt = seq == 0 &&
          prevNotice.seq == 0 &&
          updatedAt > 0 &&
          prevNotice.updatedAt == updatedAt;
      final withinWindowMissingSeq =
          (seq == 0 || prevNotice.seq == 0) && (nowMs - prevNotice.atMs) < 3000;
      if (sameSeq || sameUpdatedAt || withinWindowMissingSeq) {
        return;
      }
    }
    _lastCompletionNoticeByThread[threadId] = (
      seq: seq,
      updatedAt: updatedAt,
      atMs: nowMs,
      token: token,
    );

    final hostKey = _host.effectiveReadHostKey;
    final isActiveVisible = isContentVisible &&
        (_host.selectedThreadId == threadId ||
            pinnedPaneThreadIds.contains(threadId));
    if (hostKey != null && hostKey.isNotEmpty) {
      if (isActiveVisible) {
        _readStateStore.markCompletedRead(hostKey, threadId);
      } else {
        _readStateStore.markUnreadCompleted(hostKey, threadId);
      }
    }

    final cleanTitle =
        threadTitle.trim().isNotEmpty ? threadTitle.trim() : 'Kiteon';
    unawaited(
      _notificationService?.notifyTurnCompleted(
        threadId: threadId,
        seq: seq,
        threadTitle: cleanTitle,
        stopReason: stopReason,
        hostKey: hostKey,
        dedupToken: token,
      ),
    );

    if (isContentVisible && !_completionAlertsCtrl.isClosed) {
      _completionAlertsCtrl.add(
        ThreadCompletionAlert(
          threadId: threadId,
          threadTitle: cleanTitle,
          workspaceTitle:
              (workspaceTitle != null && workspaceTitle.trim().isNotEmpty)
                  ? workspaceTitle.trim()
                  : null,
          isActiveThread: isActiveVisible,
          timestampMs: nowMs,
        ),
      );
    }
  }

  void clearThreadTrackingAndNotifications(String threadId) {
    _lastKnownThreadsById.remove(threadId);
    _preCloseActiveThreadIds.remove(threadId);
    _recentCancelByThread.remove(threadId);
    _lastCompletionNoticeByThread.remove(threadId);
    unawaited(
      _notificationService
              ?.cancelThreadNotifications(threadId)
              .catchError((Object _) {}) ??
          Future<void>.value(),
    );
  }

  void removeThreadReadState(String? activeHostKey, String threadId) {
    if (activeHostKey != null && activeHostKey.isNotEmpty) {
      _readStateStore.removeThread(activeHostKey, threadId);
    }
  }

  void resetWorkspaceTracking() {
    _lastKnownThreadsById.clear();
    _preCloseActiveThreadIds.clear();
    _recentCancelByThread.clear();
    _lastCompletionNoticeByThread.clear();
  }

  void dispose() {
    _readStateStore.removeListener(_onReadStateChanged);
    if (_ownsReadStateStore) {
      _readStateStore.dispose();
    }
    unawaited(_completionAlertsCtrl.close());
  }
}
