import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import 'file_kv_store.dart';

const String _kSendQueueBlobKey = 'send_queue_v1';
const int _kMaxQueuedPerThread = 20;
const int _kMaxQueuedTotal = 50;
const int _kMaxTotalQueueChars = 20 * 1024 * 1024; // 20 MiB serialized cap across all queued items

@immutable
class QueuedPrompt {
  const QueuedPrompt({
    required this.id,
    required this.hostKey,
    required this.threadId,
    required this.text,
    required this.createdAt,
    this.attachments = const [],
    String? clientMessageId,
  }) : _clientMessageId = clientMessageId;

  final String id;
  final String hostKey;
  final String threadId;
  final String text;
  final List<PromptImageAttachment> attachments;
  final int createdAt;
  final String? _clientMessageId;

  String get clientMessageId =>
      (_clientMessageId != null && _clientMessageId.isNotEmpty)
          ? _clientMessageId
          : id;

  QueuedPrompt copyWith({
    String? text,
    List<PromptImageAttachment>? attachments,
  }) {
    return QueuedPrompt(
      id: id,
      hostKey: hostKey,
      threadId: threadId,
      text: text ?? this.text,
      attachments: attachments ?? this.attachments,
      createdAt: createdAt,
      clientMessageId: clientMessageId,
    );
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'hostKey': hostKey,
        'threadId': threadId,
        'text': text,
        'createdAt': createdAt,
        'clientMessageId': clientMessageId,
        if (attachments.isNotEmpty)
          'attachments': attachments.map((a) => a.toJson()).toList(growable: false),
      };

  static QueuedPrompt? tryFromJson(Map<Object?, Object?> raw) {
    final id = raw['id'];
    final hostKey = raw['hostKey'];
    final threadId = raw['threadId'];
    final text = raw['text'];
    final createdAt = raw['createdAt'];
    final clientMessageId = raw['clientMessageId'];
    if (id is! String ||
        id.isEmpty ||
        hostKey is! String ||
        hostKey.isEmpty ||
        threadId is! String ||
        threadId.isEmpty ||
        text is! String ||
        createdAt is! int) {
      return null;
    }
    final rawAtts = raw['attachments'];
    final attachments = <PromptImageAttachment>[];
    var totalB64Chars = 0;
    if (rawAtts is List) {
      for (final item in rawAtts) {
        if (attachments.length >= maxPromptAttachments) break;
        if (item is! Map<Object?, Object?>) continue;
        try {
          final parsed = PromptImageAttachment.fromJson(
            item.map((k, v) => MapEntry(k.toString(), v)),
          );
          if (parsed.data.isEmpty || parsed.data.length > maxAttachmentBase64Chars) {
            continue;
          }
          if (totalB64Chars + parsed.data.length > maxTotalAttachmentsBase64Chars) {
            continue;
          }
          totalB64Chars += parsed.data.length;
          attachments.add(parsed);
        } on FormatException {
          // Drop invalid attachment entry
        }
      }
    }
    if (text.trim().isEmpty && attachments.isEmpty) return null;
    return QueuedPrompt(
      id: id,
      hostKey: hostKey,
      threadId: threadId,
      text: text,
      attachments: List.unmodifiable(attachments),
      createdAt: createdAt,
      clientMessageId:
          clientMessageId is String && clientMessageId.isNotEmpty ? clientMessageId : null,
    );
  }
}

/// Persisted queue for unsent prompts composed while offline or while a turn is
/// already running on the target thread.
///
/// Safety invariant: ONLY explicitly queued, never-yet-transmitted prompts enter
/// this store. In-flight or failed wire sends are never silently re-enqueued.
class SendQueueStore extends ChangeNotifier {
  SendQueueStore(this._store);

  final LocalBlobStore _store;
  final List<QueuedPrompt> _items = [];
  int _nextCounter = 1;
  bool _loaded = false;
  bool _disposed = false;

  bool get isLoaded => _loaded;
  List<QueuedPrompt> get allItems => List.unmodifiable(_items);

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  static int _estimatedChars(QueuedPrompt item) {
    var total = item.text.length;
    for (final a in item.attachments) {
      total += a.data.length;
    }
    return total;
  }

  int _totalStoredChars() => _items.fold<int>(0, (sum, i) => sum + _estimatedChars(i));

  Future<void> load() async {
    final raw = await _store.read(_kSendQueueBlobKey);
    _loaded = true;
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final existing = List<QueuedPrompt>.of(_items);
      final existingIds = existing.map((e) => e.id).toSet();
      final merged = <QueuedPrompt>[];
      var charBudget = existing.fold<int>(0, (sum, i) => sum + _estimatedChars(i));
      for (final item in decoded) {
        if (item is Map<Object?, Object?>) {
          final parsed = QueuedPrompt.tryFromJson(item);
          if (parsed == null || existingIds.contains(parsed.id)) continue;
          final cost = _estimatedChars(parsed);
          if (charBudget + cost > _kMaxTotalQueueChars) continue;
          charBudget += cost;
          merged.add(parsed);
        }
      }
      merged.addAll(existing);
      if (merged.length > _kMaxQueuedTotal) {
        merged.removeRange(0, merged.length - _kMaxQueuedTotal);
      }
      _items
        ..clear()
        ..addAll(merged);
      _safeNotify();
    } catch (_) {
      // Ignore corrupt queue file
    }
  }

  List<QueuedPrompt> itemsFor(String hostKey, String threadId) {
    if (hostKey.isEmpty || threadId.isEmpty) return const [];
    return _items
        .where((i) => i.hostKey == hostKey && i.threadId == threadId)
        .toList(growable: false);
  }

  QueuedPrompt? peekFirst(String hostKey, String threadId) {
    if (hostKey.isEmpty || threadId.isEmpty) return null;
    for (final item in _items) {
      if (item.hostKey == hostKey && item.threadId == threadId) {
        return item;
      }
    }
    return null;
  }

  Future<QueuedPrompt?> enqueue({
    required String hostKey,
    required String threadId,
    required String text,
    List<PromptImageAttachment> attachments = const [],
  }) async {
    if (_disposed || hostKey.isEmpty || threadId.isEmpty) return null;
    if (text.trim().isEmpty && attachments.isEmpty) return null;
    if (attachments.length > maxPromptAttachments) return null;
    var totalAttachmentsChars = 0;
    for (final att in attachments) {
      if (att.data.isEmpty || att.data.length > maxAttachmentBase64Chars) {
        return null;
      }
      totalAttachmentsChars += att.data.length;
      if (totalAttachmentsChars > maxTotalAttachmentsBase64Chars) {
        return null;
      }
    }
    final threadCount = _items.where((i) => i.hostKey == hostKey && i.threadId == threadId).length;
    if (threadCount >= _kMaxQueuedPerThread || _items.length >= _kMaxQueuedTotal) {
      return null;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final suffix = toBase64Url(randomBytes(4));
    final id = 'q_${now}_${_nextCounter++}_$suffix';
    final item = QueuedPrompt(
      id: id,
      hostKey: hostKey,
      threadId: threadId,
      text: text,
      attachments: List.unmodifiable(attachments),
      createdAt: now,
      clientMessageId: id,
    );
    if (_totalStoredChars() + _estimatedChars(item) > _kMaxTotalQueueChars) {
      return null;
    }
    _items.add(item);
    _safeNotify();
    await _persist();
    return item;
  }

  Future<bool> remove(String id) async {
    final before = _items.length;
    _items.removeWhere((i) => i.id == id);
    if (_items.length == before) return false;
    _safeNotify();
    await _persist();
    return true;
  }

  Future<QueuedPrompt?> takeFirst(String hostKey, String threadId) async {
    final idx = _items.indexWhere((i) => i.hostKey == hostKey && i.threadId == threadId);
    if (idx < 0) return null;
    final item = _items.removeAt(idx);
    _safeNotify();
    await _persist();
    return item;
  }

  /// Restores an item at the front of the queue (only used when pre-send guards
  /// determine the client disconnected before attempting wire transmission).
  Future<void> requeueFront(QueuedPrompt item) async {
    if (_disposed) return;
    if (_items.any((e) => e.id == item.id)) return;
    _items.insert(0, item);
    _safeNotify();
    await _persist();
  }

  Future<void> removeThread(String hostKey, String threadId) async {
    if (hostKey.isEmpty || threadId.isEmpty) return;
    final before = _items.length;
    _items.removeWhere((i) => i.hostKey == hostKey && i.threadId == threadId);
    if (_items.length != before) {
      _safeNotify();
      await _persist();
    }
  }

  Future<void> removeHost(String hostKey) async {
    if (hostKey.isEmpty) return;
    final before = _items.length;
    _items.removeWhere((i) => i.hostKey == hostKey);
    if (_items.length != before) {
      _safeNotify();
      await _persist();
    }
  }

  Future<void> _persist() async {
    await _store.write(
      _kSendQueueBlobKey,
      jsonEncode(_items.map((i) => i.toJson()).toList(growable: false)),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
