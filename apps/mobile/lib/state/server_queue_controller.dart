import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

typedef QueueActionCallback = Future<ServerQueueSnapshot?> Function({
  required String threadId,
  required String action,
  String? messageId,
  String? text,
  bool includeBeforeMessageId,
  String? beforeMessageId,
  String? afterMessageId,
});

typedef SkipAsyncQuestionCallback = Future<void> Function({
  required String threadId,
  required String itemId,
});

/// Shared delivery selector for both single-pane ConversationPane and
/// multi-pane MultiPaneCockpitWorkspace global reply dock.
String? resolvePromptDelivery({
  required bool isConnected,
  required String? effectiveStatus,
  required bool supportsServerQueue,
  required bool supportsTurnSteering,
  required bool preferQueue,
}) {
  if (!isConnected) return null;
  final isActive =
      effectiveStatus == 'running' || effectiveStatus == 'waiting_permission';
  if (!isActive) return null;
  if (preferQueue) return supportsServerQueue ? 'queue' : null;
  return supportsTurnSteering ? 'steer' : null;
}

/// Independent state controller for server-side message queue mutations and
/// non-blocking async question dismissal with namespaced anti-double-tap locks,
/// separated error channels, and disconnect/host-switch epoch invalidation.
class ServerQueueController extends ChangeNotifier {
  ServerQueueController({
    required this.performQueueAction,
    required this.skipAsyncQuestionAction,
  });

  final QueueActionCallback performQueueAction;
  final SkipAsyncQuestionCallback skipAsyncQuestionAction;

  int _epoch = 0;
  final Set<String> _busyKeys = {};
  final Map<String, String> _errorsByThread = {};
  final Map<String, String> _asyncErrorsByThread = {};
  bool _disposed = false;

  int get epoch => _epoch;

  String _lockKey(String threadId, String scope) => '$threadId::$scope';

  bool isThreadLocked(String threadId) =>
      _busyKeys.contains(_lockKey(threadId, 'ctrl::thread'));

  bool isBusy(String threadId, String scope) =>
      _busyKeys.contains(_lockKey(threadId, scope)) ||
      isThreadLocked(threadId);

  bool isMessageBusy(String threadId, String messageId) =>
      isBusy(threadId, 'msg::$messageId');

  bool isResumeBusy(String threadId) => isBusy(threadId, 'ctrl::resume');

  bool isAsyncSkipBusy(String threadId, String itemId) =>
      _busyKeys.contains(_lockKey(threadId, 'async::$itemId'));

  String? errorFor(String threadId) => _errorsByThread[threadId];

  String? asyncErrorFor(String threadId) => _asyncErrorsByThread[threadId];

  void clearError(String threadId) {
    if (_errorsByThread.remove(threadId) != null) _safeNotify();
  }

  void clearAsyncError(String threadId) {
    if (_asyncErrorsByThread.remove(threadId) != null) _safeNotify();
  }

  /// Drops all in-flight guards and cached errors on disconnect, reconnect, or
  /// host switch so stale callbacks can never surface errors on a new host.
  void clear() {
    _epoch += 1;
    final hadState = _busyKeys.isNotEmpty ||
        _errorsByThread.isNotEmpty ||
        _asyncErrorsByThread.isNotEmpty;
    _busyKeys.clear();
    _errorsByThread.clear();
    _asyncErrorsByThread.clear();
    if (hadState) _safeNotify();
  }

  Future<bool> _runAction({
    required String threadId,
    required String scope,
    required String action,
    required bool lockWholeThread,
    String? messageId,
    String? text,
    bool includeBeforeMessageId = false,
    String? beforeMessageId,
    String? afterMessageId,
  }) async {
    final key = _lockKey(threadId, scope);
    final threadKey = _lockKey(threadId, 'ctrl::thread');
    if (_busyKeys.contains(key) || _busyKeys.contains(threadKey)) return false;
    final myEpoch = _epoch;
    _busyKeys.add(key);
    if (lockWholeThread) _busyKeys.add(threadKey);
    _errorsByThread.remove(threadId);
    _safeNotify();
    try {
      await performQueueAction(
        threadId: threadId,
        action: action,
        messageId: messageId,
        text: text,
        includeBeforeMessageId: includeBeforeMessageId,
        beforeMessageId: beforeMessageId,
        afterMessageId: afterMessageId,
      );
      return !_disposed && myEpoch == _epoch;
    } catch (err) {
      if (!_disposed && myEpoch == _epoch) {
        _errorsByThread[threadId] = err.toString();
      }
      return false;
    } finally {
      if (!_disposed && myEpoch == _epoch) {
        _busyKeys.remove(key);
        if (lockWholeThread) _busyKeys.remove(threadKey);
        _safeNotify();
      }
    }
  }

  Future<bool> sendNow(String threadId, String messageId) => _runAction(
        threadId: threadId,
        scope: 'msg::$messageId',
        action: 'send_now',
        lockWholeThread: false,
        messageId: messageId,
      );

  Future<bool> deleteItem(String threadId, String messageId) => _runAction(
        threadId: threadId,
        scope: 'msg::$messageId',
        action: 'delete',
        lockWholeThread: false,
        messageId: messageId,
      );

  Future<bool> editItem(
    String threadId,
    String messageId,
    String text, {
    int? expectedEpoch,
  }) {
    if (expectedEpoch != null && expectedEpoch != _epoch) {
      return Future.value(false);
    }
    return _runAction(
      threadId: threadId,
      scope: 'msg::$messageId',
      action: 'edit',
      lockWholeThread: false,
      messageId: messageId,
      text: text,
    );
  }

  Future<bool> moveBefore(
    String threadId,
    String messageId, {
    required String? beforeMessageId,
  }) =>
      _runAction(
        threadId: threadId,
        scope: 'msg::$messageId',
        action: 'move',
        lockWholeThread: true,
        messageId: messageId,
        includeBeforeMessageId: true,
        beforeMessageId: beforeMessageId,
      );

  Future<bool> moveAfter(
    String threadId,
    String messageId, {
    required String afterMessageId,
  }) =>
      _runAction(
        threadId: threadId,
        scope: 'msg::$messageId',
        action: 'move',
        lockWholeThread: true,
        messageId: messageId,
        afterMessageId: afterMessageId,
      );

  Future<bool> resumeQueue(String threadId) => _runAction(
        threadId: threadId,
        scope: 'ctrl::resume',
        action: 'resume',
        lockWholeThread: true,
      );

  Future<bool> skipAsyncQuestion(String threadId, String itemId) async {
    final key = _lockKey(threadId, 'async::$itemId');
    if (_busyKeys.contains(key)) return false;
    final myEpoch = _epoch;
    _busyKeys.add(key);
    _asyncErrorsByThread.remove(threadId);
    _safeNotify();
    try {
      await skipAsyncQuestionAction(threadId: threadId, itemId: itemId);
      return !_disposed && myEpoch == _epoch;
    } catch (err) {
      if (!_disposed && myEpoch == _epoch) {
        _asyncErrorsByThread[threadId] = err.toString();
      }
      return false;
    } finally {
      if (!_disposed && myEpoch == _epoch) {
        _busyKeys.remove(key);
        _safeNotify();
      }
    }
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
