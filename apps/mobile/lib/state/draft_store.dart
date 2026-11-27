import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'file_kv_store.dart';

const String _kDraftsBlobKey = 'thread_drafts_v1';
const int _kMaxDraftThreads = 200;
const int _kMaxDraftChars = 64 * 1024;

/// Per-thread prompt draft persistence keyed by `(hostKey, threadId)`.
///
/// Uses debounced atomic writes, LRU eviction beyond 200 threads, and strict
/// per-draft size bounds so switching threads or backgrounding never loses
/// unfinished input. Notifies listeners only when a thread's non-empty draft
/// presence changes (so typing keystrokes do not rebuild Task Home).
class DraftStore extends ChangeNotifier {
  DraftStore(this._store, {Duration debounce = const Duration(milliseconds: 250)})
      : _debounce = debounce;

  final LocalBlobStore _store;
  final Duration _debounce;
  final LinkedHashMap<String, String> _drafts = LinkedHashMap<String, String>();
  final Set<String> _dirtyKeys = {};
  Timer? _saveTimer;
  bool _loaded = false;
  bool _disposed = false;

  static String _key(String hostKey, String threadId) => '$hostKey::$threadId';

  bool get isLoaded => _loaded;

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() async {
    final raw = await _store.read(_kDraftsBlobKey);
    _loaded = true;
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<Object?, Object?>) return;
      // Preserve in-memory mutations made before load() completed
      final inMemory = LinkedHashMap<String, String>.of(_drafts);
      _drafts.clear();
      for (final entry in decoded.entries) {
        final k = entry.key.toString();
        final v = entry.value;
        if (k.isNotEmpty && !_dirtyKeys.contains(k) && v is String && v.trim().isNotEmpty) {
          _drafts[k] = v.length > _kMaxDraftChars ? v.substring(0, _kMaxDraftChars) : v;
        }
      }
      for (final entry in inMemory.entries) {
        _drafts.remove(entry.key);
        _drafts[entry.key] = entry.value;
      }
      _trimLru();
      if (_drafts.isNotEmpty) {
        _safeNotify();
      }
    } catch (_) {
      // Ignore corrupt drafts file safely
    }
  }

  String draftFor(String hostKey, String threadId) {
    if (hostKey.isEmpty || threadId.isEmpty) return '';
    return _drafts[_key(hostKey, threadId)] ?? '';
  }

  bool hasDraft(String hostKey, String threadId) => draftFor(hostKey, threadId).trim().isNotEmpty;

  void setDraft(String hostKey, String threadId, String text) {
    if (_disposed || hostKey.isEmpty || threadId.isEmpty) return;
    final k = _key(hostKey, threadId);
    final hadDraft = _drafts.containsKey(k);
    _dirtyKeys.add(k);
    if (text.trim().isEmpty) {
      if (_drafts.remove(k) != null) {
        _scheduleSave();
        _safeNotify();
      }
      return;
    }
    final bounded = text.length > _kMaxDraftChars ? text.substring(0, _kMaxDraftChars) : text;
    if (_drafts[k] == bounded) return;
    _drafts.remove(k);
    _drafts[k] = bounded;
    _trimLru();
    _scheduleSave();
    if (!hadDraft) {
      _safeNotify();
    }
  }

  void clearDraft(String hostKey, String threadId) {
    if (_disposed || hostKey.isEmpty || threadId.isEmpty) return;
    final k = _key(hostKey, threadId);
    _dirtyKeys.add(k);
    if (_drafts.remove(k) != null) {
      _scheduleSave();
      _safeNotify();
    }
  }

  Future<void> removeHost(String hostKey) async {
    if (hostKey.isEmpty) return;
    final prefix = '$hostKey::';
    final before = _drafts.length;
    _drafts.removeWhere((k, _) => k.startsWith(prefix));
    if (_drafts.length != before) {
      _safeNotify();
      await flush();
    }
  }

  void _trimLru() {
    while (_drafts.length > _kMaxDraftThreads) {
      _drafts.remove(_drafts.keys.first);
    }
  }

  void _scheduleSave() {
    if (_disposed) return;
    _saveTimer?.cancel();
    _saveTimer = Timer(_debounce, () {
      _saveTimer = null;
      unawaited(flush());
    });
  }

  Future<void> flush() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    await _store.write(_kDraftsBlobKey, jsonEncode(_drafts));
  }

  @override
  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    _saveTimer = null;
    super.dispose();
  }
}
