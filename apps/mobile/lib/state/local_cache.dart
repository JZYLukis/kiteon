import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import 'file_kv_store.dart';

const int _kCacheSchemaVersion = 1;
const int _kMaxCachedThreadsPerHost = 60;
const int _kMaxCachedTimelinesPerHost = 10;
const int _kMaxEntriesPerCachedTimeline = 120;
const int _kMaxHostCacheBytes = 2 * 1024 * 1024; // 2 MiB safety cap

@immutable
class CachedTimelineSnapshot {
  const CachedTimelineSnapshot({
    required this.threadId,
    required this.title,
    required this.config,
    required this.entries,
  });

  final String threadId;
  final String title;
  final SessionConfigSnapshot config;
  final List<TimelineEntry> entries;
}

@immutable
class CachedHostSnapshot {
  const CachedHostSnapshot({
    required this.threads,
    required this.timelines,
    required this.savedAt,
  });

  final List<ThreadSummary> threads;
  final Map<String, CachedTimelineSnapshot> timelines;
  final int savedAt;
}

/// Stale-While-Revalidate (SWR) local snapshot cache keyed per paired host.
///
/// Allows instant cold-launch first-frame paint of Task Home and recently viewed
/// conversations before the E2EE WebSocket handshake completes. Live `running`
/// and `waiting_permission` states are sanitized to `idle` in cached previews so
/// stale spinners or phantom approval banners never appear offline.
class LocalCache {
  LocalCache(this._store, {Duration debounce = const Duration(milliseconds: 350)})
      : _debounce = debounce;

  final LocalBlobStore _store;
  final Duration _debounce;
  final Map<String, Timer> _pendingTimers = {};
  final Map<String, _PendingSave> _pendingSaves = {};
  bool _disposed = false;

  static String _blobKey(String hostKey) => 'swr_host_$hostKey';

  Future<void> init() => _store.sweepTempFiles();

  /// Loads a previously saved SWR snapshot for [hostKey], sanitizing transient
  /// statuses (`running` / `waiting_permission` -> `idle`). Returns `null` on
  /// cache miss or corrupted JSON without throwing.
  Future<CachedHostSnapshot?> loadHostSnapshot(String hostKey) async {
    if (hostKey.trim().isEmpty) return null;
    final raw = await _store.read(_blobKey(hostKey));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<Object?, Object?>) return null;
      if (decoded['v'] != _kCacheSchemaVersion) return null;

      final rawThreads = decoded['threads'];
      final threads = <ThreadSummary>[];
      if (rawThreads is List) {
        for (final item in rawThreads) {
          if (item is! Map<Object?, Object?>) continue;
          try {
            final parsed = ThreadSummary.fromJson(
              item.map((k, v) => MapEntry(k.toString(), v)),
            );
            // Sanitize active statuses so offline previews never show phantom spinners.
            final safeStatus =
                (parsed.status == 'running' || parsed.status == 'waiting_permission')
                    ? 'idle'
                    : parsed.status;
            threads.add(ThreadSummary(
              threadId: parsed.threadId,
              title: parsed.title,
              cwd: parsed.cwd,
              activeSegmentId: parsed.activeSegmentId,
              activeEngineId: parsed.activeEngineId,
              status: safeStatus,
              latestSeq: parsed.latestSeq,
              createdAt: parsed.createdAt,
              updatedAt: parsed.updatedAt,
            ));
          } on FormatException {
            // Skip malformed row safely
          }
        }
      }

      final rawTimelines = decoded['timelines'];
      final timelines = <String, CachedTimelineSnapshot>{};
      if (rawTimelines is Map<Object?, Object?>) {
        for (final entry in rawTimelines.entries) {
          final tid = entry.key.toString();
          final val = entry.value;
          if (tid.isEmpty || val is! Map<Object?, Object?>) continue;
          final map = val.map((k, v) => MapEntry(k.toString(), v));
          final title = map['title'] is String ? map['title']! as String : '';
          final rawCfg = map['config'];
          final config = rawCfg is Map<Object?, Object?>
              ? SessionConfigSnapshot.fromJson(rawCfg.map((k, v) => MapEntry(k.toString(), v)))
              : const SessionConfigSnapshot();
          final rawEntries = map['entries'];
          final parsedEntries = <TimelineEntry>[];
          if (rawEntries is List) {
            for (final item in rawEntries) {
              if (item is! Map<Object?, Object?>) continue;
              final e = TimelineEntry.tryFromJson(
                item.map((k, v) => MapEntry(k.toString(), v)),
              );
              if (e != null) parsedEntries.add(e);
            }
          }
          timelines[tid] = CachedTimelineSnapshot(
            threadId: tid,
            title: title,
            config: config,
            entries: List.unmodifiable(parsedEntries),
          );
        }
      }

      final savedAt = decoded['savedAt'] is int ? decoded['savedAt']! as int : 0;
      return CachedHostSnapshot(
        threads: List.unmodifiable(threads),
        timelines: Map.unmodifiable(timelines),
        savedAt: savedAt,
      );
    } catch (_) {
      return null;
    }
  }

  /// Schedules a debounced SWR snapshot write for [hostKey].
  void scheduleSave({
    required String hostKey,
    required List<ThreadSummary> threads,
    required Map<String, ThreadTimelineState> timelines,
  }) {
    if (_disposed || hostKey.trim().isEmpty) return;
    _pendingSaves[hostKey] = _PendingSave(
      threads: List<ThreadSummary>.of(threads),
      timelines: Map<String, ThreadTimelineState>.of(timelines),
    );
    _pendingTimers[hostKey]?.cancel();
    _pendingTimers[hostKey] = Timer(_debounce, () {
      _pendingTimers.remove(hostKey);
      unawaited(flushHost(hostKey));
    });
  }

  Future<void> flushHost(String hostKey) async {
    _pendingTimers.remove(hostKey)?.cancel();
    final pending = _pendingSaves.remove(hostKey);
    if (pending == null) return;
    await saveNow(
      hostKey: hostKey,
      threads: pending.threads,
      timelines: pending.timelines,
    );
  }

  Future<void> flushAll() async {
    final keys = _pendingSaves.keys.toList(growable: false);
    for (final key in keys) {
      await flushHost(key);
    }
  }

  Future<void> saveNow({
    required String hostKey,
    required List<ThreadSummary> threads,
    required Map<String, ThreadTimelineState> timelines,
  }) async {
    if (hostKey.trim().isEmpty) return;
    final sortedThreads = List<ThreadSummary>.of(threads)
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final cappedThreads = sortedThreads.length > _kMaxCachedThreadsPerHost
        ? sortedThreads.sublist(0, _kMaxCachedThreadsPerHost)
        : sortedThreads;

    // Keep timelines only for the most recently updated threads (bounded count + entry slice)
    final timelineJson = <String, Object?>{};
    var keptTimelines = 0;
    for (final t in cappedThreads) {
      if (keptTimelines >= _kMaxCachedTimelinesPerHost) break;
      final tl = timelines[t.threadId];
      if (tl != null && tl.entries.isNotEmpty) {
        timelineJson[t.threadId] = tl.toCacheJson(maxEntries: _kMaxEntriesPerCachedTimeline);
        keptTimelines += 1;
      }
    }

    var payload = _encodeSnapshot(cappedThreads, timelineJson);
    // Enforce hard byte cap by dropping oldest timeline snapshots if needed.
    while (payload.length > _kMaxHostCacheBytes && timelineJson.isNotEmpty) {
      timelineJson.remove(timelineJson.keys.last);
      payload = _encodeSnapshot(cappedThreads, timelineJson);
    }
    if (payload.length > _kMaxHostCacheBytes) {
      payload = _encodeSnapshot(cappedThreads.take(20).toList(growable: false), const {});
    }

    await _store.write(_blobKey(hostKey), payload);
  }

  String _encodeSnapshot(
    List<ThreadSummary> threads,
    Map<String, Object?> timelines,
  ) {
    return jsonEncode({
      'v': _kCacheSchemaVersion,
      'savedAt': DateTime.now().millisecondsSinceEpoch,
      'threads': threads.map((t) => t.toJson()).toList(growable: false),
      'timelines': timelines,
    });
  }

  Future<void> removeHost(String hostKey) async {
    _pendingTimers.remove(hostKey)?.cancel();
    _pendingSaves.remove(hostKey);
    if (hostKey.trim().isEmpty) return;
    await _store.delete(_blobKey(hostKey));
  }

  void dispose() {
    _disposed = true;
    for (final t in _pendingTimers.values) {
      t.cancel();
    }
    _pendingTimers.clear();
    _pendingSaves.clear();
  }
}

class _PendingSave {
  const _PendingSave({required this.threads, required this.timelines});
  final List<ThreadSummary> threads;
  final Map<String, ThreadTimelineState> timelines;
}
