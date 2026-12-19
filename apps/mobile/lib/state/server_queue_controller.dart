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

/// Independent state controller for server-side message queue mutations and
/// non-blocking async question dismissal with per-item anti-double-tap guards
/// and disconnect/host-switch epoch invalidation.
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
  bool _disposed = false;

  String _itemKey(String threadId, String? scope) =>
      scope == null ? '$threadId::*' : '$threadId::$scope';

  bool isBusy(String threadId, [String? scope]) =>
      _busyKeys.contains(_itemKey(threadId, scope)) ||
      _busyKeys.contains(_itemKey(threadId, null));

  String? errorFor(String threadId) => _errorsByThread[threadId];

  void clearError(String threadId) {
    if (_errorsByThread.remove(threadId) != null) {
      _safeNotify();
    }
  }

  /// Drops all in-flight guards and cached errors on disconnect, reconnect, or
  /// host switch so stale callbacks can never surface errors on a new host.
  void clear() {
    _epoch += 1;
    final hadState = _busyKeys.isNotEmpty || _errorsByThread.isNotEmpty;
    _busyKeys.clear();
    _errorsByThread.clear();
    if (hadState) _safeNotify();
  }

  Future<bool> _runAction({
    required String threadId,
    required String? scope,
    required String action,
    String? messageId,
    String? text,
    bool includeBeforeMessageId = false,
    String? beforeMessageId,
    String? afterMessageId,
  }) async {
    final key = _itemKey(threadId, scope);
    if (_busyKeys.contains(key)) return false;
    final myEpoch = _epoch;
    _busyKeys.add(key);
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
        _safeNotify();
      }
    }
  }

  Future<bool> sendNow(String threadId, String messageId) => _runAction(
        threadId: threadId,
        scope: messageId,
        action: 'send_now',
        messageId: messageId,
      );

  Future<bool> deleteItem(String threadId, String messageId) => _runAction(
        threadId: threadId,
        scope: messageId,
        action: 'delete',
        messageId: messageId,
      );

  Future<bool> editItem(String threadId, String messageId, String text) =>
      _runAction(
        threadId: threadId,
        scope: messageId,
        action: 'edit',
        messageId: messageId,
        text: text,
      );

  Future<bool> moveBefore(
    String threadId,
    String messageId, {
    required String? beforeMessageId,
  }) =>
      _runAction(
        threadId: threadId,
        scope: messageId,
        action: 'move',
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
        scope: messageId,
        action: 'move',
        messageId: messageId,
        afterMessageId: afterMessageId,
      );

  Future<bool> resumeQueue(String threadId) => _runAction(
        threadId: threadId,
        scope: 'resume',
        action: 'resume',
      );

  Future<bool> skipAsyncQuestion(String threadId, String itemId) async {
    final key = _itemKey(threadId, 'async::$itemId');
    if (_busyKeys.contains(key)) return false;
    final myEpoch = _epoch;
    _busyKeys.add(key);
    _errorsByThread.remove(threadId);
    _safeNotify();
    try {
      await skipAsyncQuestionAction(threadId: threadId, itemId: itemId);
      return !_disposed && myEpoch == _epoch;
    } catch (err) {
      if (!_disposed && myEpoch == _epoch) {
        _errorsByThread[threadId] = err.toString();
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
