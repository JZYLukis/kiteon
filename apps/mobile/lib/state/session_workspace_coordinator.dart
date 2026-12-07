import 'dart:async';

import 'package:kiteon_client/kiteon_client.dart';

import 'draft_store.dart';
import 'local_cache.dart';
import 'send_queue_store.dart';
import 'session_completion_tracker.dart';
import 'session_directory_state.dart';
import 'session_timeline_store.dart';
import 'session_types.dart';

/// Coordinates thread and workspace CRUD, pull-to-refresh synchronization,
/// selection transitions, post-sync thread/pinned reconciliation, live
/// thread update/delete event handling, and deleted-thread cleanup.
class SessionWorkspaceCoordinator {
  SessionWorkspaceCoordinator({
    required SessionRuntimeHost host,
    required DraftStore? draftStore,
    required SendQueueStore? sendQueueStore,
    required LocalCache? localCache,
    required SessionDirectoryState directory,
    required SessionCompletionTracker completions,
    required SessionTimelineStore timelines,
    required void Function(ThreadSummary summary) onUpsertThread,
  })  : _host = host,
        _draftStore = draftStore,
        _sendQueueStore = sendQueueStore,
        _localCache = localCache,
        _directory = directory,
        _completions = completions,
        _timelines = timelines,
        _onUpsertThread = onUpsertThread;

  final SessionRuntimeHost _host;
  final DraftStore? _draftStore;
  final SendQueueStore? _sendQueueStore;
  final LocalCache? _localCache;
  final SessionDirectoryState _directory;
  final SessionCompletionTracker _completions;
  final SessionTimelineStore _timelines;
  final void Function(ThreadSummary summary) _onUpsertThread;

  bool _refreshing = false;

  void cleanupRemovedThreadsFromSync(
    List<ThreadSummary> previousThreads,
    List<ThreadSummary> nextThreads, {
    Set<String> skipThreadIds = const <String>{},
  }) {
    if (previousThreads.isEmpty) return;
    final liveIds = {for (final t in nextThreads) t.threadId};
    for (final prev in previousThreads) {
      final tid = prev.threadId;
      if (liveIds.contains(tid) || skipThreadIds.contains(tid)) continue;
      if (tid == _host.selectedThreadId ||
          _timelines.pinnedPaneThreadIdsView.contains(tid)) {
        continue;
      }
      if (_directory.isThreadListAuthoritativeFor(tid, prev)) {
        _cleanupDeletedThreadState(
          tid,
          preserveDraftAndQueue: _directory.usesArchiveDeleteSemanticsFor(prev),
        );
      }
    }
  }

  /// Lightweight pull-to-refresh: refreshes thread & engine lists over the
  /// existing E2EE socket when connected, or reconnects & syncs when offline.
  Future<void> refreshThreads() async {
    if (_host.isDisposed || _host.isBusy || _refreshing) return;
    final client = _host.client;
    if (client == null || !client.isConnected) {
      if (_host.isDemoMode || _host.activeHost != null) {
        await _host.reconnectAndSync();
      } else if (_host.savedHosts.isNotEmpty) {
        await _host.connectSavedHost(_host.savedHosts.first);
      }
      return;
    }
    _refreshing = true;
    final epoch = _host.connectEpoch;
    final syncSelectEpoch = _host.selectEpoch;
    final liveUpdates = <String, ThreadSummary>{};
    final liveDeletes = <String>{};
    _directory.beginRefreshLiveTracking(liveUpdates, liveDeletes);
    try {
      final threadsFuture = client.listThreads();
      final enginesFuture = _directory.refreshEnginesBestEffort(client, epoch);
      final workspacesFuture =
          _directory.refreshWorkspacesBestEffort(client, epoch);
      final capabilitiesFuture =
          _directory.refreshCapabilitiesBestEffort(client, epoch, notify: true);
      unawaited(capabilitiesFuture);
      final previousThreads = _directory.threads;
      final list = await threadsFuture;
      if (_host.isDisposed ||
          epoch != _host.connectEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      _directory.threads = _directory.reconcileFetchedWithLiveEvents(
        list,
        previousThreads,
        liveUpdates,
        liveDeletes,
      );
      _directory.syncWorkspaceMetadataIntoThreads();
      _completions.reconcileThreadsForCompletions(
        _directory.threads,
        detectCompletions: true,
        isThreadSubscribed: _timelines.isThreadSubscribed,
        pinnedPaneThreadIds: _timelines.pinnedPaneThreadIdsView,
      );
      _host.safeNotify();
      await Future.wait<void>([
        enginesFuture,
        workspacesFuture,
        capabilitiesFuture.timeout(
          const Duration(milliseconds: 150),
          onTimeout: () {},
        ),
      ]);
      if (_host.isDisposed ||
          epoch != _host.connectEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      _directory.threads = _directory.reconcileFetchedWithLiveEvents(
        list,
        previousThreads,
        liveUpdates,
        liveDeletes,
      );
      cleanupRemovedThreadsFromSync(
        previousThreads,
        _directory.threads,
        skipThreadIds: liveDeletes,
      );
      _directory.syncWorkspaceMetadataIntoThreads();
      await reconcileSelectedThreadAfterSync(
        client,
        epoch,
        syncSelectEpoch,
        previousThreads: previousThreads,
      );
      if (_host.isDisposed ||
          epoch != _host.connectEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      _host.scheduleCacheSave();
      _host.safeNotify();
    } catch (err) {
      if (_host.isDisposed ||
          epoch != _host.connectEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      _host.setLastError(err.toString());
      _host.safeNotify();
    } finally {
      _directory.endRefreshLiveTracking(liveUpdates, liveDeletes);
      _refreshing = false;
    }
  }

  Future<void> reconcileSelectedThreadAfterSync(
    KiteonClient client,
    int connectEpoch,
    int syncSelectEpoch, {
    List<ThreadSummary> previousThreads = const [],
    String? alreadySubscribedThreadId,
  }) async {
    if (_host.isDisposed ||
        connectEpoch != _host.connectEpoch ||
        !identical(_host.client, client) ||
        _host.selectEpoch != syncSelectEpoch) {
      return;
    }
    final previousById = {
      for (final t in previousThreads) t.threadId: t,
    };
    final selected = _host.selectedThreadId;
    if (selected != null) {
      if (_directory.threads.any((t) => t.threadId == selected)) {
        final matched = _directory.activeThread;
        final wsId = matched?.workspaceId?.trim();
        if (wsId != null && wsId.isNotEmpty) {
          _host.selectedWorkspaceId = wsId;
        }
        final cid = _directory.connectorIdForThread(selected, matched);
        if (alreadySubscribedThreadId != selected &&
            !_directory.offlineConnectorIds().contains(cid)) {
          await _timelines.subscribeCurrentThread(
            selected,
            selectEpoch: _host.selectEpoch,
          );
        }
      } else {
        final prevSummary =
            previousById[selected] ?? _completions.lastKnownThread(selected);
        if (_directory.isThreadListAuthoritativeFor(selected, prevSummary)) {
          _cleanupDeletedThreadState(
            selected,
            preserveDraftAndQueue:
                _directory.usesArchiveDeleteSemanticsFor(prevSummary),
          );
          final wsId = _host.selectedWorkspaceId;
          if (wsId != null) {
            if (_directory.workspaces.any((w) => w.workspaceId == wsId)) {
              final siblings = _directory.threadsForWorkspace(
                wsId,
                () => _completions.unreadThreadIds(_directory.threads),
              );
              if (siblings.isNotEmpty) {
                final nextId = siblings.first.threadId;
                final nextEpoch = _host.bumpSelectEpoch();
                _host.selectedThreadId = nextId;
                await _timelines.subscribeCurrentThread(
                  nextId,
                  selectEpoch: nextEpoch,
                );
              }
            } else {
              _host.selectedWorkspaceId = null;
            }
          }
        }
      }
    }
    if (_host.isDisposed ||
        connectEpoch != _host.connectEpoch ||
        !identical(_host.client, client)) {
      return;
    }
    if (_timelines.pinnedPaneThreadIdsView.isNotEmpty) {
      final liveIds = {for (final t in _directory.threads) t.threadId};
      final stalePinned = _timelines.pinnedPaneThreadIdsView
          .where((tid) =>
              !liveIds.contains(tid) &&
              _directory.isThreadListAuthoritativeFor(
                  tid, previousById[tid] ?? _completions.lastKnownThread(tid)))
          .toList(growable: false);
      for (final tid in stalePinned) {
        final prevSummary =
            previousById[tid] ?? _completions.lastKnownThread(tid);
        _cleanupDeletedThreadState(
          tid,
          preserveDraftAndQueue:
              _directory.usesArchiveDeleteSemanticsFor(prevSummary),
        );
      }
      final offlineConnectors = _directory.offlineConnectorIds();
      final toResubscribe = _timelines.pinnedPaneThreadIdsView
          .where((tid) =>
              liveIds.contains(tid) &&
              !offlineConnectors.contains(_directory.connectorIdForThread(
                  tid, _directory.threadById(tid))) &&
              tid != _host.selectedThreadId &&
              tid != alreadySubscribedThreadId &&
              !_timelines.isThreadSubscribed(tid))
          .toList(growable: false);
      if (toResubscribe.isNotEmpty) {
        await Future.wait(
          toResubscribe.map(
            (tid) => _timelines.subscribePinnedThread(
              tid,
              connectEpoch: connectEpoch,
              pinEpoch: _timelines.pinEpochFor(tid),
            ),
          ),
        );
      }
    }
  }

  Future<bool> renameThread(String threadId, String title) async {
    final client = _host.client;
    final trimmed = title.trim();
    if (_host.isDisposed || trimmed.isEmpty) return false;
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return false;
    }
    _host.setLastError(null);
    try {
      final updated =
          await client.renameThread(threadId: threadId, title: trimmed);
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _onUpsertThread(updated);
      _host.scheduleCacheSave();
      _host.safeNotify();
      return true;
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _host.setLastError(err.toString());
      _host.safeNotify();
      return false;
    }
  }

  Future<bool> deleteThread(String threadId) async {
    final client = _host.client;
    if (_host.isDisposed || threadId.isEmpty) return false;
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return false;
    }
    _host.setLastError(null);
    final targetThread =
        _directory.threadById(threadId) ?? _completions.lastKnownThread(threadId);
    final preserveDraftAndQueue =
        _directory.usesArchiveDeleteSemanticsFor(targetThread);
    try {
      await client.deleteThread(threadId);
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      handleThreadDeleted(threadId,
          preserveDraftAndQueue: preserveDraftAndQueue);
      return true;
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _host.setLastError(err.toString());
      _host.safeNotify();
      return false;
    }
  }

  Future<bool> createThread(
    String cwd, {
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    final client = _host.client;
    if (_host.isDisposed) return false;
    if (_host.isBusy) {
      _host.setLastError('Another operation is in progress');
      _host.safeNotify();
      return false;
    }
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return false;
    }
    final reqWsId = workspaceId?.trim();
    final reqWsExisted = reqWsId != null &&
        reqWsId.isNotEmpty &&
        _directory.workspaces.any((w) => w.workspaceId == reqWsId);
    _host.setLastError(null);
    _host.isBusy = true;
    _host.safeNotify();
    try {
      final created = await client.createThread(
        cwd: cwd.trim(),
        engineId: engineId,
        modelId: modelId,
        title: title,
        workspaceId: reqWsId != null && reqWsId.isNotEmpty ? reqWsId : null,
      );
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      final previous = _host.selectedThreadId;
      _onUpsertThread(created);
      _completions.markObservedEmptyIfAvailable(created.threadId);
      _host.scheduleCacheSave();
      final effectiveWsId = created.workspaceId ?? reqWsId;
      final vanishedMidFlight = reqWsExisted &&
          !_directory.workspaces.any((w) => w.workspaceId == reqWsId);
      if (!vanishedMidFlight &&
          effectiveWsId != null &&
          effectiveWsId.isNotEmpty) {
        _host.selectedWorkspaceId = effectiveWsId;
      } else {
        _host.selectedWorkspaceId = null;
      }
      final epoch = _host.bumpSelectEpoch();
      _host.selectedThreadId = created.threadId;
      // Transition UI to the new conversation immediately instead of waiting for subscribe_thread.
      _host.safeNotify();
      if (previous != null && previous != created.threadId) {
        _timelines.unsubscribeIfUnpinned(previous, clientOverride: client);
      }
      await _timelines.subscribeCurrentThread(
        created.threadId,
        selectEpoch: epoch,
      );
      return true;
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _host.setLastError(err.toString());
      return false;
    } finally {
      if (!_host.isDisposed && identical(_host.client, client)) {
        _host.isBusy = false;
        _host.safeNotify();
        _host.flushPendingNetworkChange();
        if (!_host.isConnected && !_host.isDemoMode) {
          _host.scheduleAutoReconnectIfEligible();
        }
      }
    }
  }

  Future<WorkspaceDescriptor?> createWorkspace({
    required String kind,
    String? path,
    String? projectId,
    String? title,
    String? mode,
    String? branchName,
    String? baseBranch,
  }) async {
    final client = _host.client;
    if (_host.isDisposed || _host.isBusy) return null;
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return null;
    }
    _host.setLastError(null);
    _host.isBusy = true;
    _host.safeNotify();
    WorkspaceDescriptor? created;
    try {
      created = await client.createWorkspace(
        kind: kind,
        path: path,
        projectId: projectId,
        title: title,
        mode: mode,
        branchName: branchName,
        baseBranch: baseBranch,
      );
      if (_host.isDisposed || !identical(_host.client, client)) return null;
      _directory.rawWorkspaceHierarchySupported = true;
      _directory.upsertWorkspaceLocal(created);
      _host.scheduleCacheSave();
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return null;
      _host.setLastError(err.toString());
      return null;
    } finally {
      if (!_host.isDisposed && identical(_host.client, client)) {
        _host.isBusy = false;
        _host.safeNotify();
        _host.flushPendingNetworkChange();
        if (!_host.isConnected && !_host.isDemoMode) {
          _host.scheduleAutoReconnectIfEligible();
        }
      }
    }
    if (!_host.isDisposed && identical(_host.client, client)) {
      await selectWorkspace(created.workspaceId);
    }
    return created;
  }

  Future<bool> renameWorkspace(String workspaceId, String title) async {
    final client = _host.client;
    final cleanId = workspaceId.trim();
    final trimmed = title.trim();
    if (_host.isDisposed || cleanId.isEmpty || trimmed.isEmpty) return false;
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return false;
    }
    _host.setLastError(null);
    try {
      final updated =
          await client.renameWorkspace(workspaceId: cleanId, title: trimmed);
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _directory.upsertWorkspaceLocal(updated);
      _directory.threads = _directory.threads
          .map((t) => t.workspaceId == cleanId
              ? t.copyWith(workspaceTitle: updated.title)
              : t)
          .toList(growable: false);
      _host.scheduleCacheSave();
      _host.safeNotify();
      return true;
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _host.setLastError(err.toString());
      _host.safeNotify();
      return false;
    }
  }

  Future<bool> archiveWorkspace(String workspaceId) async {
    final client = _host.client;
    final cleanId = workspaceId.trim();
    if (_host.isDisposed || _host.isBusy || cleanId.isEmpty) return false;
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return false;
    }
    _host.setLastError(null);
    _host.isBusy = true;
    _host.safeNotify();
    try {
      await client.archiveWorkspace(cleanId);
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _directory.workspaces = _directory.workspaces
          .where((w) => w.workspaceId != cleanId)
          .toList(growable: false);
      final removedThreadIds = _directory.threads
          .where((t) => t.workspaceId == cleanId)
          .map((t) => t.threadId)
          .toList(growable: false);
      _directory.threads = _directory.threads
          .where((t) => t.workspaceId != cleanId)
          .toList(growable: false);
      for (final tid in removedThreadIds) {
        _cleanupDeletedThreadState(tid);
      }
      if (_host.selectedWorkspaceId == cleanId) {
        final danglingTid = _host.selectedThreadId;
        _host.bumpSelectEpoch();
        _host.selectedWorkspaceId = null;
        _host.selectedThreadId = null;
        if (danglingTid != null) {
          _timelines.unsubscribeIfUnpinned(danglingTid, clientOverride: client);
        }
      }
      _host.scheduleCacheSave();
      return true;
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _host.setLastError(err.toString());
      return false;
    } finally {
      if (!_host.isDisposed && identical(_host.client, client)) {
        _host.isBusy = false;
        _host.safeNotify();
        _host.flushPendingNetworkChange();
        if (!_host.isConnected && !_host.isDemoMode) {
          _host.scheduleAutoReconnectIfEligible();
        }
      }
    }
  }

  Future<void> selectThread(String? threadId) async {
    final previous = _host.selectedThreadId;
    final epoch = _host.bumpSelectEpoch();
    _host.selectedThreadId = threadId;
    if (threadId == null) {
      _host.selectedWorkspaceId = null;
    } else {
      final matched = _directory.threadById(threadId);
      final wsId = matched?.workspaceId?.trim();
      _host.selectedWorkspaceId =
          (wsId != null && wsId.isNotEmpty) ? wsId : null;
      if (_timelines.timelineFor(threadId) != null) {
        _timelines.touchTimelineLru(threadId);
      }
      if (_host.isContentVisible) {
        _completions.markSelectedThreadVisibleRead(threadId);
      }
    }
    _host.safeNotify();

    // Unsubscribe previous thread synchronously BEFORE any async disk cache read so
    // rapid tab switches (A -> B(disk) -> C) never leak thread A's subscription,
    // unless that thread remains pinned in another open multi-pane slot.
    final clientBeforeHydrate = _host.client;
    if (previous != null && previous != threadId) {
      _timelines.unsubscribeIfUnpinned(
        previous,
        clientOverride: clientBeforeHydrate,
      );
    }

    // Lazily hydrate from per-thread disk cache before subscribing (and offline)
    // whenever the host index indicates a cached blob exists on disk.
    if (threadId != null && _timelines.shouldLoadThreadFromCache(threadId)) {
      final hydrated = await _timelines.ensureThreadHydratedFromDisk(threadId);
      if (_host.isDisposed || epoch != _host.selectEpoch) return;
      if (hydrated != null) {
        _host.safeNotify();
      }
    }

    final client = _host.client;
    if (client == null || !client.isConnected) return;

    if (threadId != null) {
      // Multi-pane fast path: if this thread is already live-subscribed via a
      // pinned cockpit slot, skip redundant subscribe_thread RPC round-trips.
      final existingTimeline = _timelines.timelineFor(threadId);
      if (_timelines.pinnedPaneThreadIdsView.contains(threadId) &&
          _timelines.isThreadSubscribed(threadId) &&
          existingTimeline != null &&
          !existingTimeline.isCachedPreview) {
        unawaited(_host.maybeDrainQueue(threadId));
        return;
      }
      try {
        await _timelines.subscribeCurrentThread(threadId, selectEpoch: epoch);
      } catch (err) {
        if (_host.isDisposed ||
            !identical(_host.client, client) ||
            epoch != _host.selectEpoch) {
          return;
        }
        _host.setLastError(err.toString());
        _host.safeNotify();
      }
    }
  }

  /// Selects a workspace container by [workspaceId].
  /// - If the workspace has one or more tabs, focuses the highest-priority tab
  ///   (keeping the currently selected tab if it already belongs to this workspace).
  /// - If the workspace is empty, opens the workspace container with
  ///   `selectedThreadId == null` so the UI displays the empty-workspace view.
  Future<void> selectWorkspace(String? workspaceId) async {
    final cleanId = workspaceId?.trim();
    if (cleanId == null || cleanId.isEmpty) {
      await selectThread(null);
      return;
    }
    final tabs = _directory.threadsForWorkspace(
      cleanId,
      () => _completions.unreadThreadIds(_directory.threads),
    );
    if (tabs.isNotEmpty) {
      final keepCurrent = _host.selectedThreadId != null &&
          tabs.any((t) => t.threadId == _host.selectedThreadId);
      final targetThreadId =
          keepCurrent ? _host.selectedThreadId! : tabs.first.threadId;
      _host.selectedWorkspaceId = cleanId;
      await selectThread(targetThreadId);
      // Ensure workspace selection sticks even if target thread metadata arrives later.
      if (!_host.isDisposed &&
          _host.selectedThreadId == targetThreadId &&
          _host.selectedWorkspaceId != cleanId) {
        _host.selectedWorkspaceId = cleanId;
        _host.safeNotify();
      }
      return;
    }

    // Do not enter a dangling empty-workspace state for an unknown/archived ID.
    if (!_directory.workspaces.any((w) => w.workspaceId == cleanId)) {
      return;
    }

    final previous = _host.selectedThreadId;
    _host.bumpSelectEpoch();
    _host.selectedWorkspaceId = cleanId;
    _host.selectedThreadId = null;
    _host.safeNotify();

    if (previous != null) {
      _timelines.unsubscribeIfUnpinned(previous);
    }
  }

  void handleThreadUpdated(ThreadSummary thread) {
    final prev = _completions.lastKnownThread(thread.threadId);
    _onUpsertThread(thread);
    final cid = thread.connectorId;
    if (cid != null &&
        cid.isNotEmpty &&
        _directory.connectorForThread(thread)?.isOnline != true &&
        _host.client != null) {
      _directory.scheduleCapabilitiesRefresh(_host.client!, _host.connectEpoch);
    }
    _host.scheduleCacheSave();
    final autoFocusIntoEmptyWs = _host.selectedWorkspaceId != null &&
        _host.selectedThreadId == null &&
        thread.workspaceId == _host.selectedWorkspaceId;
    if (thread.status == 'running') {
      _completions.clearTurnTrackingForActiveRun(thread.threadId);
    } else if (thread.status == 'waiting_permission' &&
        prev?.status != 'waiting_permission' &&
        !_timelines.isThreadSubscribed(thread.threadId)) {
      _completions.notifyPermissionRequiredFromStatus(thread);
    } else if (thread.status == 'idle' &&
        prev != null &&
        (prev.status == 'running' || prev.status == 'waiting_permission')) {
      _completions.handleThreadTurnCompleted(
        threadId: thread.threadId,
        seq: thread.latestSeq,
        updatedAt: thread.updatedAt,
        threadTitle: thread.title,
        workspaceTitle: thread.workspaceTitle,
        stopReason: 'end_turn',
        pinnedPaneThreadIds: _timelines.pinnedPaneThreadIdsView,
      );
    }
    _host.safeNotify();
    if (autoFocusIntoEmptyWs) {
      unawaited(selectThread(thread.threadId));
      return;
    }
    if (thread.status == 'idle') {
      unawaited(_host.maybeDrainQueue(thread.threadId));
    }
  }

  bool _cleanupDeletedThreadState(
    String threadId, {
    bool preserveDraftAndQueue = false,
  }) {
    _host.bumpThreadDeleteEpoch();
    final removedTimeline = _timelines.removeThreadState(threadId);
    var clearedSelection = false;
    if (_host.selectedThreadId == threadId) {
      _host.bumpSelectEpoch();
      _host.selectedThreadId = null;
      clearedSelection = true;
    }
    _completions.clearThreadTrackingAndNotifications(threadId);
    final hostKey = _host.activeHostKey;
    if (hostKey != null && hostKey.isNotEmpty) {
      if (!preserveDraftAndQueue) {
        _draftStore?.clearDraft(hostKey, threadId);
        unawaited(_sendQueueStore?.removeThread(hostKey, threadId));
      }
      _completions.removeThreadReadState(hostKey, threadId);
      if (!_host.isDemoMode) {
        unawaited(_localCache?.removeThread(hostKey, threadId));
      }
    }
    return removedTimeline || clearedSelection;
  }

  void handleThreadDeleted(
    String threadId, {
    bool? preserveDraftAndQueue,
  }) {
    _directory.recordLiveDelete(threadId);
    final targetSummary =
        _directory.threadById(threadId) ?? _completions.lastKnownThread(threadId);
    final effectivePreserve = preserveDraftAndQueue ??
        _directory.usesArchiveDeleteSemanticsFor(targetSummary);
    final wasSelected = _host.selectedThreadId == threadId;
    final removed = _directory.threads.any((t) => t.threadId == threadId);
    _directory.threads = _directory.threads
        .where((t) => t.threadId != threadId)
        .toList(growable: false);
    final cleaned = _cleanupDeletedThreadState(
      threadId,
      preserveDraftAndQueue: effectivePreserve,
    );
    if (wasSelected && _host.selectedWorkspaceId != null) {
      final activeWsId = _host.selectedWorkspaceId!;
      if (_directory.workspaces.any((w) => w.workspaceId == activeWsId)) {
        final siblings = _directory.threadsForWorkspace(
          activeWsId,
          () => _completions.unreadThreadIds(_directory.threads),
        );
        if (siblings.isNotEmpty) {
          unawaited(selectThread(siblings.first.threadId));
        }
      } else {
        _host.selectedWorkspaceId = null;
      }
    }
    if (removed || cleaned) {
      _host.scheduleCacheSave();
      _host.safeNotify();
    }
  }
}
