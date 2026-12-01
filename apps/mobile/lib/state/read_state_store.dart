import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'file_kv_store.dart';

const String _kReadStateBlobKey = 'thread_read_state_v1';
const int _kMaxTrackedThreads = 400;

@immutable
class ThreadReadEntry {
  const ThreadReadEntry({
    this.unread = false,
    this.observedCompleted = false,
    this.observedEmpty = false,
  });

  final bool unread;
  final bool observedCompleted;
  final bool observedEmpty;

  bool get isEmpty => !unread && !observedCompleted && !observedEmpty;

  Map<String, Object?> toJson() => {
        if (unread) 'u': true,
        if (observedCompleted) 'c': true,
        if (observedEmpty && !observedCompleted && !unread) 'e': true,
      };

  static ThreadReadEntry? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final unread = raw['u'] == true;
    final observedCompleted = raw['c'] == true || unread;
    final observedEmpty = !observedCompleted && raw['e'] == true;
    if (!unread && !observedCompleted && !observedEmpty) return null;
    return ThreadReadEntry(
      unread: unread,
      observedCompleted: observedCompleted,
      observedEmpty: observedEmpty,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ThreadReadEntry &&
          unread == other.unread &&
          observedCompleted == other.observedCompleted &&
          observedEmpty == other.observedEmpty;

  @override
  int get hashCode => Object.hash(unread, observedCompleted, observedEmpty);
}

/// Persists per-thread unread completion badges and observed completion/empty
/// states keyed by `(hostKey, threadId)`.
///
/// Uses debounced atomic writes, LRU eviction beyond 400 threads (preferring to
/// keep unread entries over already-read entries), and preserves pre-load
/// in-memory mutations (`markRead`, `markUnreadCompleted`, `removeHost`) so
/// cold-boot disk reads never clobber or resurrect live state.
class ThreadReadStore extends ChangeNotifier {
  ThreadReadStore(
    this._store, {
    Duration debounce = const Duration(milliseconds: 250),
  }) : _debounce = debounce;

  final LocalBlobStore _store;
  final Duration _debounce;
  final LinkedHashMap<String, ThreadReadEntry> _entries =
      LinkedHashMap<String, ThreadReadEntry>();
  final Set<String> _dirtyKeys = {};
  final Set<String> _removedHosts = {};
  Future<void>? _loadFuture;
  bool _needsFlushAfterLoad = false;
  Timer? _saveTimer;
  bool _loaded = false;
  bool _disposed = false;

  static String _key(String hostKey, String threadId) => '$hostKey::$threadId';

  bool get isLoaded => _loaded;

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() {
    final inflight = _loadFuture;
    if (inflight != null) return inflight;
    final future = _loadInternal();
    _loadFuture = future;
    return future.whenComplete(() {
      if (identical(_loadFuture, future)) {
        _loadFuture = null;
      }
    });
  }

  Future<void> _loadInternal() async {
    final raw = await _store.read(_kReadStateBlobKey);
    if (_disposed) return;
    _loaded = true;
    var strippedRemovedHost = false;
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<Object?, Object?>) {
          final inMemory = LinkedHashMap<String, ThreadReadEntry>.of(_entries);
          _entries.clear();
          for (final item in decoded.entries) {
            final k = item.key.toString();
            if (k.isEmpty || _dirtyKeys.contains(k)) continue;
            final sep = k.indexOf('::');
            if (sep <= 0 || sep + 2 >= k.length) continue;
            final hostKey = k.substring(0, sep);
            if (_removedHosts.contains(hostKey)) {
              strippedRemovedHost = true;
              continue;
            }
            final parsed = ThreadReadEntry.fromJson(item.value);
            if (parsed != null) {
              _entries[k] = parsed;
            }
          }
          for (final item in inMemory.entries) {
            _entries.remove(item.key);
            if (!item.value.isEmpty) {
              _entries[item.key] = item.value;
            }
          }
          _trimLru();
          if (_entries.isNotEmpty) {
            _safeNotify();
          }
        }
      } catch (_) {
        // Ignore corrupt read-state file safely.
      }
    }
    final shouldFlush = _needsFlushAfterLoad || strippedRemovedHost;
    _removedHosts.clear();
    _needsFlushAfterLoad = false;
    if (shouldFlush && !_disposed) {
      await flush();
    }
  }

  bool isUnread(String hostKey, String threadId) {
    if (hostKey.isEmpty || threadId.isEmpty) return false;
    return _entries[_key(hostKey, threadId)]?.unread ?? false;
  }

  bool isObservedCompleted(String hostKey, String threadId) {
    if (hostKey.isEmpty || threadId.isEmpty) return false;
    final entry = _entries[_key(hostKey, threadId)];
    return (entry?.observedCompleted ?? false) || (entry?.unread ?? false);
  }

  bool isObservedEmpty(String hostKey, String threadId) {
    if (hostKey.isEmpty || threadId.isEmpty) return false;
    final entry = _entries[_key(hostKey, threadId)];
    return (entry?.observedEmpty ?? false) &&
        !(entry?.observedCompleted ?? false) &&
        !(entry?.unread ?? false);
  }

  Set<String> unreadThreadIdsFor(String hostKey) {
    if (hostKey.isEmpty) return const <String>{};
    final prefix = '$hostKey::';
    final result = <String>{};
    for (final item in _entries.entries) {
      if (item.value.unread && item.key.startsWith(prefix)) {
        result.add(item.key.substring(prefix.length));
      }
    }
    return Set.unmodifiable(result);
  }

  void markUnreadCompleted(String hostKey, String threadId) {
    _upsert(
      hostKey,
      threadId,
      const ThreadReadEntry(
        unread: true,
        observedCompleted: true,
        observedEmpty: false,
      ),
    );
  }

  void markCompletedRead(String hostKey, String threadId) {
    _upsert(
      hostKey,
      threadId,
      const ThreadReadEntry(
        unread: false,
        observedCompleted: true,
        observedEmpty: false,
      ),
    );
  }

  void markObservedEmpty(String hostKey, String threadId) {
    if (_disposed || hostKey.isEmpty || threadId.isEmpty) return;
    final k = _key(hostKey, threadId);
    final current = _entries[k];
    // Never downgrade an already-completed or unread thread back to empty.
    if (current != null && (current.unread || current.observedCompleted)) {
      return;
    }
    _upsert(
      hostKey,
      threadId,
      const ThreadReadEntry(
        unread: false,
        observedCompleted: false,
        observedEmpty: true,
      ),
    );
  }

  void markRead(String hostKey, String threadId) {
    if (_disposed || hostKey.isEmpty || threadId.isEmpty) return;
    final k = _key(hostKey, threadId);
    final current = _entries[k];
    if (current == null) {
      // If called before load() finishes, record a dirty read tombstone so
      // load() cannot resurrect a stale unread flag from disk.
      if (!_loaded) {
        _dirtyKeys.add(k);
        _entries[k] = const ThreadReadEntry(
          unread: false,
          observedCompleted: true,
        );
        _trimLru();
        _scheduleSave();
      }
      return;
    }
    if (!current.unread) return;
    _dirtyKeys.add(k);
    _entries.remove(k);
    _entries[k] = ThreadReadEntry(
      unread: false,
      observedCompleted: current.observedCompleted,
      observedEmpty: current.observedEmpty,
    );
    _scheduleSave();
    _safeNotify();
  }

  void markAllRead(String hostKey) {
    if (_disposed || hostKey.isEmpty) return;
    final prefix = '$hostKey::';
    final updated = <String, ThreadReadEntry>{};
    for (final item in _entries.entries) {
      if (item.key.startsWith(prefix) && item.value.unread) {
        updated[item.key] = ThreadReadEntry(
          unread: false,
          observedCompleted: item.value.observedCompleted,
          observedEmpty: item.value.observedEmpty,
        );
      }
    }
    if (updated.isEmpty) return;
    for (final item in updated.entries) {
      _dirtyKeys.add(item.key);
      _entries[item.key] = item.value;
    }
    _scheduleSave();
    _safeNotify();
  }

  void removeThread(String hostKey, String threadId) {
    if (_disposed || hostKey.isEmpty || threadId.isEmpty) return;
    final k = _key(hostKey, threadId);
    _dirtyKeys.add(k);
    if (_entries.remove(k) != null) {
      _scheduleSave();
      _safeNotify();
    } else if (!_loaded) {
      _needsFlushAfterLoad = true;
    }
  }

  Future<void> removeHost(String hostKey) async {
    if (_disposed || hostKey.isEmpty) return;
    final prefix = '$hostKey::';
    _dirtyKeys.removeWhere((k) => k.startsWith(prefix));
    final before = _entries.length;
    _entries.removeWhere((k, _) => k.startsWith(prefix));
    if (!_loaded) {
      _removedHosts.add(hostKey);
      _needsFlushAfterLoad = true;
      if (_entries.length != before) {
        _safeNotify();
      }
      final inflight = _loadFuture;
      if (inflight != null) {
        await inflight;
      }
      return;
    }
    if (_entries.length != before) {
      _safeNotify();
      await flush();
    }
  }

  void _upsert(String hostKey, String threadId, ThreadReadEntry next) {
    if (_disposed || hostKey.isEmpty || threadId.isEmpty) return;
    final k = _key(hostKey, threadId);
    final prev = _entries[k];
    _dirtyKeys.add(k);
    if (prev == next) return;
    _entries.remove(k);
    if (!next.isEmpty) {
      _entries[k] = next;
      _trimLru();
    }
    _scheduleSave();
    _safeNotify();
  }

  void _trimLru() {
    while (_entries.length > _kMaxTrackedThreads) {
      String? evictKey;
      for (final item in _entries.entries) {
        if (!item.value.unread) {
          evictKey = item.key;
          break;
        }
      }
      _entries.remove(evictKey ?? _entries.keys.first);
    }
  }

  void _scheduleSave() {
    if (_disposed) return;
    _saveTimer?.cancel();
    _saveTimer = null;
    if (_debounce <= Duration.zero) {
      unawaited(flush());
      return;
    }
    _saveTimer = Timer(_debounce, () {
      _saveTimer = null;
      unawaited(flush());
    });
  }

  Future<void> flush() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    final encoded = <String, Object?>{};
    for (final item in _entries.entries) {
      if (!item.value.isEmpty) {
        encoded[item.key] = item.value.toJson();
      }
    }
    await _store.write(_kReadStateBlobKey, jsonEncode(encoded));
  }

  @override
  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    _saveTimer = null;
    super.dispose();
  }
}
