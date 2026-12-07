import 'dart:async';

import 'package:kiteon_client/kiteon_client.dart';

import 'send_queue_store.dart';
import 'session_completion_tracker.dart';
import 'session_directory_state.dart';
import 'session_timeline_store.dart';
import 'session_types.dart';

/// Coordinates prompt sending, persistent send-queue auto-draining, turn
/// cancellation, permission replies, session mode/config updates, engine model
/// probing, and cross-engine handoff switching.
class SessionPromptCoordinator {
  SessionPromptCoordinator({
    required SessionRuntimeHost host,
    required SendQueueStore? sendQueueStore,
    required bool Function()? isAutoDrainEnabled,
    required SessionDirectoryState directory,
    required SessionCompletionTracker completions,
    required SessionTimelineStore timelines,
    required void Function(ThreadSummary summary) onUpsertThread,
  })  : _host = host,
        _sendQueueStore = sendQueueStore,
        _isAutoDrainEnabled = isAutoDrainEnabled,
        _directory = directory,
        _completions = completions,
        _timelines = timelines,
        _onUpsertThread = onUpsertThread;

  final SessionRuntimeHost _host;
  final SendQueueStore? _sendQueueStore;
  final bool Function()? _isAutoDrainEnabled;
  final SessionDirectoryState _directory;
  final SessionCompletionTracker _completions;
  final SessionTimelineStore _timelines;
  final void Function(ThreadSummary summary) _onUpsertThread;

  final Set<String> _drainingThreads = {};
  bool _switchingEngine = false;
  int _switchEngineEpoch = 0;

  SendQueueStore? get sendQueueStore => _sendQueueStore;
  bool get isSwitchingEngine => _switchingEngine;

  void resetForDetach() {
    _switchingEngine = false;
    _switchEngineEpoch += 1;
  }

  void resetForHostSwitch() {
    _switchingEngine = false;
  }

  Future<bool> probeEngineModels({String? engineId, bool force = false}) async {
    final client = _host.client;
    if (_host.isDisposed || client == null || !client.isConnected) return false;
    try {
      final catalog =
          await client.probeEngineModels(engineId: engineId, force: force);
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _directory.applyEngineCatalog(catalog);
      _host.safeNotify();
      return true;
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _host.setLastError(err.toString());
      _host.safeNotify();
      return false;
    }
  }

  Future<bool> switchEngine(
    String targetEngineId, {
    String? modelId,
    bool includeHandoffContext = true,
    String? handoffNote,
  }) async {
    final client = _host.client;
    final threadId = _host.selectedThreadId;
    if (_host.isDisposed ||
        _host.isBusy ||
        _switchingEngine ||
        threadId == null) {
      return false;
    }
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return false;
    }
    final current = _directory.activeThread;
    if (current != null && current.activeEngineId == targetEngineId) {
      return false;
    }
    final timeline = _timelines.timelineFor(threadId);
    final effectiveStatus = (timeline != null && !timeline.isCachedPreview)
        ? timeline.status
        : current?.status;
    if (_drainingThreads.contains(threadId) ||
        effectiveStatus == 'running' ||
        effectiveStatus == 'waiting_permission') {
      _host.setLastError(
          'TURN_IN_PROGRESS: Cannot switch engine while a turn is in progress');
      _host.safeNotify();
      return false;
    }

    final switchEpoch = ++_switchEngineEpoch;
    _switchingEngine = true;
    _host.setLastError(null);
    _host.safeNotify();
    var switchedOk = false;
    try {
      final switched = await client.switchEngine(
        threadId: threadId,
        engineId: targetEngineId,
        modelId: modelId,
        includeHandoffContext: includeHandoffContext,
        handoffNote: handoffNote,
      );
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _onUpsertThread(switched.thread);
      _host.scheduleCacheSave();
      switchedOk = true;
      return true;
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _host.setLastError(err.toString());
      return false;
    } finally {
      if (!_host.isDisposed && switchEpoch == _switchEngineEpoch) {
        _switchingEngine = false;
        _host.safeNotify();
        if (switchedOk && identical(_host.client, client)) {
          final tl = _timelines.timelineFor(threadId);
          if (tl != null &&
              tl.isCachedPreview &&
              _host.selectedThreadId == threadId) {
            unawaited(_timelines.subscribeCurrentThread(
              threadId,
              selectEpoch: _host.selectEpoch,
            ));
          } else {
            unawaited(maybeDrainQueue(threadId));
          }
        }
      }
    }
  }

  Future<bool> sendPrompt(
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? threadId,
  }) async {
    final client = _host.client;
    final targetThreadId = threadId ?? _host.selectedThreadId;
    final trimmed = text.trim();
    if (_host.isDisposed ||
        targetThreadId == null ||
        (trimmed.isEmpty && attachments.isEmpty)) {
      return false;
    }
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return false;
    }
    final targetThread = _directory.threadById(targetThreadId);
    final canAttach = targetThread != null
        ? _directory.supportsImageAttachmentsFor(targetThread)
        : _directory.supportsImageAttachmentsFor(_directory.activeThread);
    if (!canAttach && attachments.isNotEmpty) {
      _host.setLastError('Image attachments are not supported by this backend');
      _host.safeNotify();
      return false;
    }
    _host.setLastError(null);
    _completions.clearTurnTrackingForActiveRun(
      targetThreadId,
      clearCancel: true,
    );
    _host.safeNotify();
    try {
      await client.sendPrompt(
        targetThreadId,
        trimmed,
        attachments: attachments,
      );
      return true;
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      _host.setLastError(err.toString());
      _host.safeNotify();
      return false;
    }
  }

  Future<QueuedPrompt?> enqueuePrompt(
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? threadId,
  }) async {
    final queue = _sendQueueStore;
    final hostKey = _host.activeHostKey;
    final targetThreadId = threadId ?? _host.selectedThreadId;
    final trimmed = text.trim();
    if (_host.isDisposed ||
        queue == null ||
        hostKey == null ||
        targetThreadId == null) {
      return null;
    }
    if (trimmed.isEmpty && attachments.isEmpty) return null;
    return queue.enqueue(
      hostKey: hostKey,
      threadId: targetThreadId,
      text: trimmed,
      attachments: attachments,
    );
  }

  /// Manually triggers draining the next queued prompt when connected and idle.
  Future<void> triggerQueueDrain([String? threadId]) {
    final tid = threadId ?? _host.selectedThreadId;
    if (tid == null) return Future<void>.value();
    return maybeDrainQueue(tid);
  }

  Future<void> maybeDrainQueue(String threadId) async {
    final queue = _sendQueueStore;
    final hostKey = _host.activeHostKey;
    final client = _host.client;
    if (_host.isDisposed ||
        queue == null ||
        hostKey == null ||
        client == null ||
        !client.isConnected) {
      return;
    }
    if (!(_isAutoDrainEnabled?.call() ?? true)) return;
    if (_switchingEngine || _drainingThreads.contains(threadId)) return;

    final timeline = _timelines.timelineFor(threadId);
    // Require an actively subscribed, live-synced timeline and idle thread
    // summary so we never drain into an unsubscribed or already-running thread.
    if (!_timelines.isThreadSubscribed(threadId) ||
        timeline == null ||
        timeline.isCachedPreview ||
        timeline.status != 'idle' ||
        timeline.pendingPermissions.isNotEmpty) {
      return;
    }
    final summary = _directory.threadById(threadId);
    if (summary != null && summary.status != 'idle') {
      return;
    }
    if (queue.itemsFor(hostKey, threadId).isEmpty) return;

    bool shouldRequeueForHost() {
      if (_host.isDisposed) return false;
      final hostStillExists = hostKey == 'demo'
          ? _host.isDemoMode
          : _host.savedHosts.any((h) => h.daemonIdentityPub == hostKey);
      if (!hostStillExists) return false;
      // If still on the same host, do not resurrect a prompt for an authoritatively deleted thread.
      if (_host.activeHostKey == hostKey &&
          !_directory.threads.any((t) => t.threadId == threadId) &&
          _directory.isThreadListAuthoritativeFor(
            threadId,
            _completions.lastKnownThread(threadId),
          )) {
        return false;
      }
      return true;
    }

    _drainingThreads.add(threadId);
    var sentSuccessfully = false;
    try {
      final next = queue.peekFirst(hostKey, threadId);
      if (next == null) return;
      // Re-check connection & thread existence BEFORE wire transmission;
      // keep item durable in queue across disconnects unless host/thread was deleted.
      if (_host.isDisposed ||
          !identical(_host.client, client) ||
          !client.isConnected) {
        if (!shouldRequeueForHost()) {
          await queue.remove(next.id);
        }
        return;
      }
      final targetThread = _directory.threadById(threadId);
      if (targetThread == null) {
        if (!shouldRequeueForHost()) {
          await queue.remove(next.id);
        }
        return;
      }
      if (_directory
          .offlineConnectorIds()
          .contains(_directory.connectorIdForThread(threadId, targetThread))) {
        return;
      }
      if (_directory.capabilitiesPendingInitialSync &&
          next.attachments.isNotEmpty) {
        // Wait for post-reconnect capabilities refresh to settle before deciding
        // whether queued image attachments can be transmitted to the active backend.
        return;
      }
      if (!_directory.supportsImageAttachmentsFor(targetThread) &&
          next.attachments.isNotEmpty) {
        if (!_host.isDisposed && identical(_host.client, client)) {
          _host.setLastError(
              'Image attachments are not supported by this backend');
          _host.safeNotify();
        }
        return;
      }
      try {
        _completions.clearTurnTrackingForActiveRun(
          threadId,
          clearCancel: true,
        );
        await client.sendPrompt(
          threadId,
          next.text,
          attachments: next.attachments,
          clientMessageId: next.clientMessageId,
        );
        await queue.remove(next.id);
        sentSuccessfully = true;
      } catch (err) {
        if (err is KiteonClientException &&
            (err.code == 'TURN_IN_PROGRESS' ||
                err.code == 'NOT_CONNECTED' ||
                err.code == 'DISCONNECTED' ||
                err.code == 'CONNECTOR_OFFLINE' ||
                err.code == 'TIMEOUT')) {
          if (!shouldRequeueForHost()) {
            await queue.remove(next.id);
          }
          return;
        }
        await queue.remove(next.id);
        if (!_host.isDisposed && identical(_host.client, client)) {
          _host.setLastError(err.toString());
          _host.safeNotify();
        }
      }
    } finally {
      _drainingThreads.remove(threadId);
      // If sendPrompt completed synchronously (e.g. Demo mode or instant turn),
      // the turn_completed event fired while `_drainingThreads` still guarded
      // this thread — schedule one follow-up check so remaining queued items drain.
      if (sentSuccessfully &&
          !_host.isDisposed &&
          identical(_host.client, client) &&
          client.isConnected &&
          queue.itemsFor(hostKey, threadId).isNotEmpty) {
        unawaited(Future<void>.microtask(() => maybeDrainQueue(threadId)));
      }
    }
  }

  Future<void> cancelTurn([String? threadId]) async {
    final client = _host.client;
    final targetThreadId = threadId ?? _host.selectedThreadId;
    if (_host.isDisposed || targetThreadId == null) return;
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return;
    }
    final curSeq = _directory.threadById(targetThreadId)?.latestSeq ??
        _timelines.timelineFor(targetThreadId)?.lastSeq ??
        0;
    final cancelRecord =
        _completions.recordManualCancel(targetThreadId, curSeq);
    try {
      await client.cancelTurn(targetThreadId);
    } catch (err) {
      _completions.clearManualCancelIfMatches(targetThreadId, cancelRecord);
      if (_host.isDisposed || !identical(_host.client, client)) return;
      _host.setLastError(err.toString());
      _host.safeNotify();
    }
  }

  Future<bool> replyPermission({
    required String requestId,
    required String outcome,
    String? optionId,
    Map<String, Object?>? answers,
    Map<String, Object?>? updatedInput,
    String? message,
    String? threadId,
  }) async {
    final client = _host.client;
    final targetThreadId = threadId ?? _host.selectedThreadId;
    if (_host.isDisposed || targetThreadId == null) return false;
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return false;
    }
    try {
      await client.replyPermission(
        threadId: targetThreadId,
        requestId: requestId,
        outcome: outcome,
        optionId: optionId,
        answers: answers,
        updatedInput: updatedInput,
        message: message,
      );
      _completions.cancelResolvedPermissionNotifications(
        targetThreadId,
        requestId,
        _timelines.timelineFor(targetThreadId),
      );
      return true;
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return false;
      final msg = err.toString();
      _host.setLastError(msg);
      _host.safeNotify();
      if (msg.contains('ALREADY_RESOLVED')) {
        _completions.cancelResolvedPermissionNotifications(
          targetThreadId,
          requestId,
          _timelines.timelineFor(targetThreadId),
        );
        if (_host.selectedThreadId == targetThreadId) {
          unawaited(_timelines.subscribeCurrentThread(
            targetThreadId,
            selectEpoch: _host.selectEpoch,
          ));
        } else if (_timelines.pinnedPaneThreadIdsView
            .contains(targetThreadId)) {
          unawaited(_timelines.subscribePinnedThread(
            targetThreadId,
            connectEpoch: _host.connectEpoch,
            pinEpoch: _timelines.pinEpochFor(targetThreadId),
          ));
        }
      }
      return false;
    }
  }

  Future<void> setMode(String modeId, {String? threadId}) async {
    final client = _host.client;
    final targetThreadId = threadId ?? _host.selectedThreadId;
    if (_host.isDisposed || targetThreadId == null) return;
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return;
    }
    try {
      await client.setMode(targetThreadId, modeId);
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return;
      _host.setLastError(err.toString());
      _host.safeNotify();
    }
  }

  Future<void> setConfigOption(
    String configId,
    String value, {
    String? threadId,
  }) async {
    final client = _host.client;
    final targetThreadId = threadId ?? _host.selectedThreadId;
    if (_host.isDisposed || targetThreadId == null) return;
    if (client == null || !client.isConnected) {
      _host.setLastError('Not connected to host');
      _host.safeNotify();
      return;
    }
    try {
      await client.setConfigOption(targetThreadId, configId, value);
    } catch (err) {
      if (_host.isDisposed || !identical(_host.client, client)) return;
      _host.setLastError(err.toString());
      _host.safeNotify();
    }
  }
}
