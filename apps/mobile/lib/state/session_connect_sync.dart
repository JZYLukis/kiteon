import 'dart:async';

import 'package:kiteon_client/kiteon_client.dart';

import 'host_store.dart';
import 'session_completion_tracker.dart';
import 'session_directory_state.dart';
import 'session_prompt_coordinator.dart';
import 'session_timeline_store.dart';
import 'session_types.dart';
import 'session_workspace_coordinator.dart';

/// Executes post-handshake bootstrap synchronization for live daemon
/// connections and in-place Demo Mode reconnects.
class SessionConnectSync {
  SessionConnectSync({
    required SessionRuntimeHost host,
    required SessionDirectoryState directory,
    required SessionCompletionTracker completions,
    required SessionTimelineStore timelines,
    required SessionPromptCoordinator prompts,
    required SessionWorkspaceCoordinator workspaceOps,
  })  : _host = host,
        _directory = directory,
        _completions = completions,
        _timelines = timelines,
        _prompts = prompts,
        _workspaceOps = workspaceOps;

  final SessionRuntimeHost _host;
  final SessionDirectoryState _directory;
  final SessionCompletionTracker _completions;
  final SessionTimelineStore _timelines;
  final SessionPromptCoordinator _prompts;
  final SessionWorkspaceCoordinator _workspaceOps;

  /// Builds pipelined bootstrap options to attach behind `client_auth` so the
  /// initial directory snapshot and active thread resync skip an extra RTT.
  KiteonBootstrapOptions buildBootstrapOptions({
    required bool fromDemo,
    required bool isHostSwitch,
  }) {
    String? bootSubscribeId;
    int bootAfterSeq = 0;
    String? bootSyncEpoch;
    if (!fromDemo && !isHostSwitch) {
      final tid = _host.selectedThreadId;
      if (tid != null && tid.isNotEmpty) {
        bootSubscribeId = tid;
        final cursor = _timelines.computeBootstrapSubscribeCursor(tid);
        bootAfterSeq = cursor.afterSeq;
        bootSyncEpoch = cursor.syncEpoch;
      }
    }
    return KiteonBootstrapOptions(
      fetchThreads: true,
      fetchEngines: true,
      fetchWorkspaces: true,
      subscribeThreadId: bootSubscribeId,
      subscribeAfterSeq: bootAfterSeq,
      subscribeSyncEpoch: bootSyncEpoch,
      holdPushEventsUntilReleased: true,
    );
  }

  /// Resolves the canonical [HostProfile] after handshake, preserving any
  /// concurrent user rename while `_connectWithRacing` was in flight.
  ({HostProfile profile, bool alreadyFirstAndUnchanged}) resolveHostProfile({
    required List<HostProfile> savedHosts,
    required HostProfile? existingSaved,
    required ServerReadyInfo ready,
    required String url,
    required String? effectiveRelayUrl,
    required String daemonIdentityPub,
    required String? fallbackName,
  }) {
    final latestSaved = savedHosts
            .where((h) => h.daemonIdentityPub == daemonIdentityPub)
            .firstOrNull ??
        existingSaved;
    final resolvedName =
        (latestSaved != null && latestSaved.daemonName.isNotEmpty)
            ? latestSaved.daemonName
            : (ready.daemonName.isNotEmpty
                ? ready.daemonName
                : (fallbackName ?? 'Kiteon Host'));
    final profile = HostProfile(
      daemonId: ready.daemonId,
      daemonName: resolvedName,
      url: url.trim(),
      relayUrl: effectiveRelayUrl,
      daemonIdentityPub: daemonIdentityPub,
      addedAt: latestSaved?.addedAt ?? DateTime.now().millisecondsSinceEpoch,
    );
    final alreadyFirstAndUnchanged = latestSaved != null &&
        savedHosts.isNotEmpty &&
        savedHosts.first.daemonIdentityPub == profile.daemonIdentityPub &&
        savedHosts.first.daemonId == profile.daemonId &&
        savedHosts.first.daemonName == profile.daemonName &&
        savedHosts.first.url == profile.url &&
        savedHosts.first.relayUrl == profile.relayUrl &&
        savedHosts.first.addedAt == profile.addedAt;
    return (
      profile: profile,
      alreadyFirstAndUnchanged: alreadyFirstAndUnchanged,
    );
  }

  /// Consumes pipelined bootstrap RPCs (falling back cleanly to live RPCs),
  /// merges offline-connector threads, reconciles completions, releases held
  /// T1 push frames, and reconciles selected and pinned subscriptions.
  ///
  /// Returns `false` if this connect epoch was superseded or disposed.
  Future<bool> runPostConnectSync({
    required KiteonClient client,
    required int epoch,
    required int syncSelectEpoch,
    required String? preSelected,
    required bool isHostSwitch,
  }) async {
    final boot = client.bootstrapHandles;
    final threadsFuture = boot?.threads ?? client.listThreads();
    final enginesFuture = _directory.refreshEnginesBestEffort(
      client,
      epoch,
      preflight: boot?.engines,
    );
    final workspacesFuture = _directory.refreshWorkspacesBestEffort(
      client,
      epoch,
      preflight: boot?.workspaces,
    );
    // Fire get_capabilities concurrently and allow a brief settle window so
    // responsive hosts populate capabilities before first paint without ever
    // blocking on legacy/minimal servers that ignore unknown RPCs.
    _directory.capabilitiesPendingInitialSync = !isHostSwitch;
    final capabilitiesFuture = _directory.refreshCapabilitiesBestEffort(
      client,
      epoch,
      notify: true,
      isReconnect: !isHostSwitch,
    );
    unawaited(capabilitiesFuture);
    final staleBootSubId = (boot?.subscribedThreadId != null &&
            boot!.subscribedThreadId != preSelected)
        ? boot.subscribedThreadId!
        : null;
    if (staleBootSubId != null) {
      unawaited(
          client.unsubscribeThread(staleBootSubId).catchError((Object _) {}));
    }
    var preSubSucceeded = false;
    Future<void>? preSubFuture;
    if (preSelected != null) {
      final matchingPreflightSub = (boot?.subscribedThreadId == preSelected)
          ? boot?.subscribeBatch
          : null;
      preSubFuture = _timelines
          .subscribeCurrentThread(
            preSelected,
            selectEpoch: syncSelectEpoch,
            preflightBatch: matchingPreflightSub,
          )
          .then((_) {
        preSubSucceeded = true;
      }).catchError((Object _) {
        // Handled cleanly after threadsFuture resolves (e.g. thread deleted on host).
      });
    }

    final previousThreads = _directory.threads;
    final fetchedThreads = await threadsFuture;
    if (_host.isDisposed || epoch != _host.connectEpoch) return false;
    final mergedThreads = (preSelected != null &&
            _timelines.isThreadSubscribed(preSelected))
        ? fetchedThreads.map((t) {
            if (t.threadId != preSelected) return t;
            final live = _completions.lastKnownThread(preSelected);
            if (live != null &&
                (live.latestSeq > t.latestSeq ||
                    (live.latestSeq == t.latestSeq &&
                        live.updatedAt > t.updatedAt))) {
              return live;
            }
            return t;
          }).toList(growable: false)
        : fetchedThreads;
    _directory.threads = _directory.mergeFetchedThreadsPreservingOffline(
      mergedThreads,
      previousThreads,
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
      if (preSubFuture != null) preSubFuture,
    ]);
    if (_host.isDisposed || epoch != _host.connectEpoch) return false;
    if (!client.isConnected) {
      throw KiteonClientException('Connection lost during sync',
          code: 'DISCONNECTED');
    }
    // Re-apply offline-connector preservation once capabilities settle so
    // threads from newly-offline connectors stay intact while genuinely
    // deleted threads on confirmed-online connectors are not kept artificially.
    _directory.threads = _directory.mergeFetchedThreadsPreservingOffline(
      mergedThreads,
      previousThreads,
    );
    _workspaceOps.cleanupRemovedThreadsFromSync(
      previousThreads,
      _directory.threads,
    );

    // If a speculative preSubFuture completed after fetchedThreads for a thread
    // that was already absent from the authoritative thread list, strip any
    // re-upserted entry and unsubscribe cleanly before reconciliation.
    final preSelectedStillExists = preSelected != null &&
        _directory.threads.any((t) => t.threadId == preSelected);
    final dropPushThreadIds = <String>{
      if (staleBootSubId != null) staleBootSubId,
    };
    if (preSelected != null &&
        !preSelectedStillExists &&
        _directory.isThreadListAuthoritativeFor(
          preSelected,
          _completions.lastKnownThread(preSelected) ??
              previousThreads
                  .where((t) => t.threadId == preSelected)
                  .firstOrNull,
        )) {
      dropPushThreadIds.add(preSelected);
      _directory.threads = _directory.threads
          .where((t) => t.threadId != preSelected)
          .toList(growable: false);
      if (preSubSucceeded) {
        _timelines.removeSubscription(preSelected);
        unawaited(
            client.unsubscribeThread(preSelected).catchError((Object _) {}));
      }
    }

    // Release buffered T1 push updates AFTER all T0 directory snapshots have
    // been applied so newer thread_updated / thread_deleted / engines_updated /
    // workspaces_updated / event frames replay cleanly on top of baseline state.
    client.releaseBootstrapPushEvents(dropThreadIds: dropPushThreadIds);
    await Future<void>.microtask(() {});
    if (_host.isDisposed || epoch != _host.connectEpoch) return false;

    await _workspaceOps.reconcileSelectedThreadAfterSync(
      client,
      epoch,
      syncSelectEpoch,
      previousThreads: previousThreads,
      alreadySubscribedThreadId:
          (preSubSucceeded && preSelectedStillExists) ? preSelected : null,
    );
    if (_host.isDisposed || epoch != _host.connectEpoch) return false;
    return true;
  }

  /// Reconnects an existing Demo Mode client in-place, preserving local demo
  /// threads, sent messages, approvals, and `afterSeq` sync state.
  Future<bool> runDemoReconnectSync({
    required KiteonClient client,
    required int epoch,
    required void Function(KiteonConnectionState state) onConnectionState,
  }) async {
    await client.disconnect();
    if (_host.isDisposed ||
        epoch != _host.connectEpoch ||
        !identical(_host.client, client)) {
      return false;
    }
    await client.connect();
    if (_host.isDisposed ||
        epoch != _host.connectEpoch ||
        !identical(_host.client, client)) {
      return false;
    }
    onConnectionState(KiteonConnectionState.connected);
    _directory.threads = await client.listThreads();
    if (_host.isDisposed ||
        epoch != _host.connectEpoch ||
        !identical(_host.client, client)) {
      return false;
    }
    _completions.reconcileThreadsForCompletions(
      _directory.threads,
      detectCompletions: true,
      isThreadSubscribed: _timelines.isThreadSubscribed,
      pinnedPaneThreadIds: _timelines.pinnedPaneThreadIdsView,
    );
    await Future.wait<void>([
      _directory.refreshEnginesBestEffort(client, epoch),
      _directory.refreshCapabilitiesBestEffort(client, epoch),
    ]);
    if (_host.isDisposed ||
        epoch != _host.connectEpoch ||
        !identical(_host.client, client)) {
      return false;
    }
    if (!client.isConnected) {
      throw KiteonClientException('Connection lost during sync',
          code: 'DISCONNECTED');
    }
    final selected = _host.selectedThreadId;
    if (selected != null &&
        _directory.threads.any((t) => t.threadId == selected)) {
      await _timelines.subscribeCurrentThread(
        selected,
        selectEpoch: _host.selectEpoch,
      );
    }
    if (_host.isDisposed ||
        epoch != _host.connectEpoch ||
        !identical(_host.client, client)) {
      return false;
    }
    if (_timelines.pinnedPaneThreadIdsView.isNotEmpty) {
      final liveIds = {for (final t in _directory.threads) t.threadId};
      final toResubscribe = _timelines.pinnedPaneThreadIdsView
          .where((tid) =>
              liveIds.contains(tid) &&
              tid != _host.selectedThreadId &&
              !_timelines.isThreadSubscribed(tid))
          .toList(growable: false);
      if (toResubscribe.isNotEmpty) {
        await Future.wait(
          toResubscribe.map(
            (tid) => _timelines.subscribePinnedThread(
              tid,
              connectEpoch: epoch,
              pinEpoch: _timelines.pinEpochFor(tid),
            ),
          ),
        );
      }
    }
    if (_host.isDisposed ||
        epoch != _host.connectEpoch ||
        !identical(_host.client, client)) {
      return false;
    }
    return true;
  }

  void drainActiveAndPinnedQueues() {
    final activeTid = _host.selectedThreadId;
    if (activeTid != null) {
      unawaited(_prompts.maybeDrainQueue(activeTid));
    }
    for (final pinnedTid
        in List<String>.of(_timelines.pinnedPaneThreadIdsView)) {
      if (pinnedTid != activeTid) {
        unawaited(_prompts.maybeDrainQueue(pinnedTid));
      }
    }
  }
}
