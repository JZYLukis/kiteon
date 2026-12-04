import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import 'file_kv_store.dart';

const int _kIsolateCacheJsonThreshold = 65536;
const int _kIsolateEncodeEntryThreshold = 40;

Object? _decodeJsonTopLevel(String raw) => jsonDecode(raw);

({String payload, int bytes, int lastSeq, String? syncEpoch})?
    _encodeThreadBlobPayload(Map<String, Object?> body) {
  final rawEntries = body['entries'];
  final allEntries = rawEntries is List ? rawEntries : const <Object?>[];
  var maxEntries = allEntries.length;
  var trimmed = false;
  while (true) {
    final slice = (maxEntries < allEntries.length)
        ? allEntries.sublist(allEntries.length - maxEntries)
        : allEntries;
    final wrapped = <String, Object?>{
      'v': _kCacheSchemaVersion,
      ...body,
      if (trimmed) 'historyComplete': false,
      'entries': slice,
    };
    final payload = jsonEncode(wrapped);
    final bytes = LocalCache._utf8ByteLength(payload);
    if (bytes <= _kMaxSingleThreadCacheBytes) {
      return (
        payload: payload,
        bytes: bytes,
        lastSeq: body['lastSeq'] is int ? body['lastSeq']! as int : 0,
        syncEpoch:
            body['syncEpoch'] is String ? body['syncEpoch']! as String : null,
      );
    }
    if (maxEntries <= 10) return null;
    maxEntries = maxEntries ~/ 2;
    trimmed = true;
  }
}

const int _kCacheSchemaVersionV1 = 1;
const int _kCacheSchemaVersion = 2;
const int _kMaxCachedThreadsPerHost = 100;
const int _kMaxCachedProjectsPerHost = 100;
const int _kMaxCachedWorkspacesPerHost = 200;
const int _kMaxCachedTimelinesPerHost = 80;
const int _kMaxEntriesPerCachedTimeline = 400;
const int _kMaxSingleThreadCacheBytes =
    4 * 1024 * 1024; // 4 MiB per thread safety cap
const int _kMaxHostCacheBytes =
    50 * 1024 * 1024; // 50 MiB total LRU cap per host

@immutable
class CachedTimelineSnapshot {
  const CachedTimelineSnapshot({
    required this.threadId,
    required this.title,
    required this.config,
    required this.entries,
    this.lastSeq = 0,
    this.syncEpoch,
    this.activeSegmentId,
    this.canResumeIncremental = false,
  });

  final String threadId;
  final String title;
  final SessionConfigSnapshot config;
  final List<TimelineEntry> entries;
  final int lastSeq;
  final String? syncEpoch;
  final String? activeSegmentId;
  final bool canResumeIncremental;
}

@immutable
class CachedHostSnapshot {
  const CachedHostSnapshot({
    required this.threads,
    required this.timelines,
    required this.savedAt,
    this.workspaceHierarchySupported = false,
    this.projects = const [],
    this.workspaces = const [],
    this.sanitizedActiveThreadIds = const {},
  });

  final List<ThreadSummary> threads;
  final Map<String, CachedTimelineSnapshot> timelines;
  final int savedAt;
  final bool workspaceHierarchySupported;
  final List<ProjectDescriptor> projects;
  final List<WorkspaceDescriptor> workspaces;
  final Set<String> sanitizedActiveThreadIds;
}

/// Stale-While-Revalidate (SWR) & incremental local snapshot cache keyed per paired host.
///
/// Storage layout (v2):
/// - `swr_host_<hostKey>`: lightweight host directory index (threads, projects,
///   workspaces, and per-thread LRU metadata).
/// - `swr_thr_<hostKey>_<threadId>`: independent atomic JSON file per conversation,
///   allowing 50 MiB / 80-thread LRU retention without rewriting unrelated threads
///   on every live event and enabling fast lazy disk loading + incremental
///   `subscribe_thread(afterSeq, syncEpoch)` catch-up.
///
/// Legacy v1 monolithic `swr_host_<hostKey>` blobs remain readable transparently.
class LocalCache {
  LocalCache(this._store,
      {Duration debounce = const Duration(milliseconds: 350)})
      : _debounce = debounce;

  final LocalBlobStore _store;
  final Duration _debounce;
  final Map<String, Timer> _pendingTimers = {};
  final Map<String, _PendingSave> _pendingSaves = {};
  final Map<String, Map<String, _ThreadIndexEntry>> _indexByHost = {};
  final Set<String> _indexedHosts = {};
  final Map<String, Future<void>> _hostLocks = {};
  bool _disposed = false;

  static String _blobKey(String hostKey) => 'swr_host_$hostKey';
  static String _threadBlobKey(String hostKey, String threadId) =>
      'swr_thr_${hostKey}_$threadId';

  Future<void> init() => _store.sweepTempFiles();

  /// Returns `false` synchronously when [hostKey]'s disk index is already loaded
  /// and confirms [threadId] has no cached timeline file on disk (avoiding a
  /// wasted async disk read when opening brand-new or uncached conversations).
  bool hasCachedTimeline(String hostKey, String threadId) {
    if (hostKey.trim().isEmpty || threadId.trim().isEmpty) return false;
    if (!_indexedHosts.contains(hostKey)) return true;
    return _indexByHost[hostKey]?.containsKey(threadId) ?? false;
  }

  Future<T> _serializedHostOp<T>(String hostKey, Future<T> Function() op) {
    final prev = _hostLocks[hostKey] ?? Future<void>.value();
    final completer = Completer<T>();
    final next = prev.then((_) async {
      try {
        completer.complete(await op());
      } catch (err, st) {
        completer.completeError(err, st);
      }
    });
    late final Future<void> tail;
    tail = next.catchError((Object _) {}).whenComplete(() {
      if (identical(_hostLocks[hostKey], tail)) {
        _hostLocks.remove(hostKey);
      }
    });
    _hostLocks[hostKey] = tail;
    return completer.future;
  }

  /// Loads a previously saved SWR host snapshot for [hostKey], sanitizing transient
  /// statuses (`running` / `waiting_permission` -> `idle`). Returns `null` on
  /// cache miss or corrupted JSON without throwing.
  ///
  /// Pass [maxPreloadTimelines] to bound cold-launch disk I/O while keeping all
  /// other indexed timelines lazily loadable via [loadThreadTimeline].
  Future<String?> _readBlobStrict(String key) {
    final store = _store;
    if (store is DirectoryBlobStore) {
      return store.readStrict(key);
    }
    return store.read(key);
  }

  Future<CachedHostSnapshot?> loadHostSnapshot(
    String hostKey, {
    bool loadTimelines = true,
    int? maxPreloadTimelines,
  }) async {
    if (hostKey.trim().isEmpty) return null;
    return _serializedHostOp(hostKey, () async {
      final String? raw;
      try {
        raw = await _readBlobStrict(_blobKey(hostKey));
      } catch (_) {
        // Transient I/O failure: do NOT mark host as indexed with an empty index.
        return null;
      }
      if (raw == null) {
        _indexedHosts.add(hostKey);
        _indexByHost.putIfAbsent(hostKey, () => <String, _ThreadIndexEntry>{});
        return null;
      }
      if (raw.isEmpty) {
        return null;
      }
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<Object?, Object?>) return null;
        final version = decoded['v'];
        if (version != _kCacheSchemaVersion &&
            version != _kCacheSchemaVersionV1) {
          return null;
        }

        final sanitizedActive = <String>{};
        final threads = _parseThreads(
          decoded['threads'],
          sanitizedActiveIds: sanitizedActive,
        );
        final workspaceHierarchySupported =
            decoded['workspaceHierarchySupported'] == true;
        final projects = _parseProjects(decoded['projects']);
        final workspaces = _parseWorkspaces(decoded['workspaces']);
        final savedAt =
            decoded['savedAt'] is int ? decoded['savedAt']! as int : 0;

        if (version == _kCacheSchemaVersionV1) {
          // Legacy monolithic v1 cache: read inline timelines (no per-thread blobs).
          _indexedHosts.add(hostKey);
          _indexByHost.putIfAbsent(
              hostKey, () => <String, _ThreadIndexEntry>{});
          final timelines = <String, CachedTimelineSnapshot>{};
          if (loadTimelines) {
            final rawTimelines = decoded['timelines'];
            if (rawTimelines is Map<Object?, Object?>) {
              var count = 0;
              for (final entry in rawTimelines.entries) {
                if (maxPreloadTimelines != null && count >= maxPreloadTimelines) {
                  break;
                }
                final tid = entry.key.toString();
                final val = entry.value;
                if (tid.isEmpty || val is! Map<Object?, Object?>) continue;
                final parsed = _parseTimelineMap(
                  tid,
                  val.map((k, v) => MapEntry(k.toString(), v)),
                  allowIncremental: false,
                );
                timelines[tid] = parsed;
                count += 1;
              }
            }
          }
          return CachedHostSnapshot(
            threads: List.unmodifiable(threads),
            timelines: Map.unmodifiable(timelines),
            savedAt: savedAt,
            workspaceHierarchySupported: workspaceHierarchySupported,
            projects: List.unmodifiable(projects),
            workspaces: List.unmodifiable(workspaces),
            sanitizedActiveThreadIds: Set.unmodifiable(sanitizedActive),
          );
        }

        // v2 split host index + per-thread blobs
        final index = _parseTimelineIndex(decoded['timelineIndex']);
        _indexByHost[hostKey] = index;
        _indexedHosts.add(hostKey);

        final timelines = <String, CachedTimelineSnapshot>{};
        if (loadTimelines && index.isNotEmpty) {
          final orderedIds = <String>[];
          final seen = <String>{};
          for (final t in threads) {
            if (index.containsKey(t.threadId) && seen.add(t.threadId)) {
              orderedIds.add(t.threadId);
            }
          }
          final remaining = index.entries
              .where((e) => !seen.contains(e.key))
              .toList()
            ..sort((a, b) => b.value.savedAt.compareTo(a.value.savedAt));
          for (final e in remaining) {
            orderedIds.add(e.key);
          }
          final toLoad = maxPreloadTimelines != null &&
                  orderedIds.length > maxPreloadTimelines
              ? orderedIds.sublist(0, maxPreloadTimelines)
              : orderedIds;

          final loadedList = await Future.wait(
            toLoad.map((tid) => loadThreadTimeline(hostKey, tid)),
          );
          for (final snap in loadedList) {
            if (snap != null) {
              timelines[snap.threadId] = snap;
            }
          }
        }

        return CachedHostSnapshot(
          threads: List.unmodifiable(threads),
          timelines: Map.unmodifiable(timelines),
          savedAt: savedAt,
          workspaceHierarchySupported: workspaceHierarchySupported,
          projects: List.unmodifiable(projects),
          workspaces: List.unmodifiable(workspaces),
          sanitizedActiveThreadIds: Set.unmodifiable(sanitizedActive),
        );
      } catch (_) {
        return null;
      }
    });
  }

  /// Lazily loads a single conversation's cached timeline blob from disk.
  /// Returns `null` on miss or corruption without throwing.
  Future<CachedTimelineSnapshot?> loadThreadTimeline(
      String hostKey, String threadId) async {
    if (hostKey.trim().isEmpty || threadId.trim().isEmpty) return null;
    final raw = await _store.read(_threadBlobKey(hostKey, threadId));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = raw.length >= _kIsolateCacheJsonThreshold
          ? await Isolate.run(() => _decodeJsonTopLevel(raw))
          : jsonDecode(raw);
      if (decoded is! Map<Object?, Object?>) return null;
      final map = decoded.map((k, v) => MapEntry(k.toString(), v));
      final v = map['v'];
      if (v != null &&
          v != _kCacheSchemaVersion &&
          v != _kCacheSchemaVersionV1) {
        return null;
      }
      return _parseTimelineMap(threadId, map, allowIncremental: true);
    } catch (_) {
      return null;
    }
  }

  /// Schedules a debounced SWR snapshot write for [hostKey].
  ///
  /// Pass [dirtyThreadIds] to rewrite only modified per-thread blobs (pass an
  /// empty set when only directory metadata changed; omit / `null` to persist
  /// all provided non-empty timelines).
  static String? _extractConnectorIdFromThreadId(String threadId) {
    if (!threadId.startsWith('kconn::')) return null;
    final rest = threadId.substring('kconn::'.length);
    final sep = rest.indexOf('::');
    if (sep <= 0) return null;
    return rest.substring(0, sep);
  }

  void scheduleSave({
    required String hostKey,
    required List<ThreadSummary> threads,
    required Map<String, ThreadTimelineState> timelines,
    bool workspaceHierarchySupported = false,
    List<ProjectDescriptor> projects = const [],
    List<WorkspaceDescriptor> workspaces = const [],
    Set<String>? dirtyThreadIds,
    Set<String> preserveOfflineConnectorIds = const <String>{},
    bool allowPrune = true,
    Duration? debounceOverride,
  }) {
    if (_disposed || hostKey.trim().isEmpty) return;
    final prev = _pendingSaves[hostKey];
    Set<String>? mergedDirty;
    if (prev == null) {
      mergedDirty =
          dirtyThreadIds != null ? Set<String>.of(dirtyThreadIds) : null;
    } else if (prev.dirtyThreadIds == null || dirtyThreadIds == null) {
      mergedDirty = null;
    } else {
      mergedDirty = <String>{...prev.dirtyThreadIds!, ...dirtyThreadIds};
    }

    _pendingSaves[hostKey] = _PendingSave(
      threads: List<ThreadSummary>.of(threads),
      timelines: Map<String, ThreadTimelineState>.of(timelines),
      workspaceHierarchySupported: workspaceHierarchySupported,
      projects: List<ProjectDescriptor>.of(projects),
      workspaces: List<WorkspaceDescriptor>.of(workspaces),
      dirtyThreadIds: mergedDirty,
      preserveOfflineConnectorIds: Set<String>.of(preserveOfflineConnectorIds),
      allowPrune: allowPrune,
    );
    final effectiveDebounce = debounceOverride ?? _debounce;
    final existingTimer = _pendingTimers[hostKey];
    // For relaxed streaming debounces, keep an already-armed timer running so
    // continuous token streams flush periodically instead of starving forever.
    if (existingTimer != null &&
        existingTimer.isActive &&
        debounceOverride != null &&
        debounceOverride > _debounce) {
      return;
    }
    existingTimer?.cancel();
    _pendingTimers[hostKey] = Timer(effectiveDebounce, () {
      _pendingTimers.remove(hostKey);
      unawaited(flushHost(hostKey));
    });
  }

  Future<void> flushHost(String hostKey) async {
    _pendingTimers.remove(hostKey)?.cancel();
    final pending = _pendingSaves.remove(hostKey);
    if (pending == null) {
      final inFlight = _hostLocks[hostKey];
      if (inFlight != null) {
        await inFlight;
      }
      return;
    }
    await saveNow(
      hostKey: hostKey,
      threads: pending.threads,
      timelines: pending.timelines,
      workspaceHierarchySupported: pending.workspaceHierarchySupported,
      projects: pending.projects,
      workspaces: pending.workspaces,
      dirtyThreadIds: pending.dirtyThreadIds,
      preserveOfflineConnectorIds: pending.preserveOfflineConnectorIds,
      allowPrune: pending.allowPrune,
    );
  }

  Future<void> flushAll() async {
    final pendingKeys = _pendingSaves.keys.toList(growable: false);
    final futures = <Future<void>>[
      for (final key in pendingKeys) flushHost(key),
    ];
    for (final entry in _hostLocks.entries.toList(growable: false)) {
      if (!pendingKeys.contains(entry.key)) {
        futures.add(entry.value);
      }
    }
    if (futures.isNotEmpty) {
      await Future.wait<void>(futures);
    }
  }

  Future<void> saveNow({
    required String hostKey,
    required List<ThreadSummary> threads,
    required Map<String, ThreadTimelineState> timelines,
    bool workspaceHierarchySupported = false,
    List<ProjectDescriptor> projects = const [],
    List<WorkspaceDescriptor> workspaces = const [],
    Set<String>? dirtyThreadIds,
    Set<String> preserveOfflineConnectorIds = const <String>{},
    bool allowPrune = true,
  }) {
    if (hostKey.trim().isEmpty) return Future<void>.value();
    _pendingTimers.remove(hostKey)?.cancel();
    final pending = _pendingSaves.remove(hostKey);
    Set<String>? effectiveDirty = dirtyThreadIds;
    if (dirtyThreadIds != null && pending != null) {
      if (pending.dirtyThreadIds == null) {
        effectiveDirty = null;
      } else {
        effectiveDirty = <String>{
          ...dirtyThreadIds,
          for (final tid in pending.dirtyThreadIds!)
            if (timelines.containsKey(tid)) tid,
        };
      }
    }
    return _serializedHostOp(hostKey, () async {
      final Map<String, _ThreadIndexEntry> index;
      try {
        index = await _ensureIndexLoaded(hostKey);
      } on _TransientCacheReadException {
        // Transient I/O or JSON read error on swr_host_*: abort index write
        // so we never overwrite an existing host index with an empty one.
        return;
      }
      final now = DateTime.now().millisecondsSinceEpoch;

      final sortedThreads = List<ThreadSummary>.of(threads)
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      final cappedThreads = sortedThreads.length > _kMaxCachedThreadsPerHost
          ? sortedThreads.sublist(0, _kMaxCachedThreadsPerHost)
          : sortedThreads;
      final cappedProjects = projects.length > _kMaxCachedProjectsPerHost
          ? projects.sublist(0, _kMaxCachedProjectsPerHost)
          : projects;
      final cappedWorkspaces = workspaces.length > _kMaxCachedWorkspacesPerHost
          ? workspaces.sublist(0, _kMaxCachedWorkspacesPerHost)
          : workspaces;

      // Prune blobs only when the host list is authoritative, skipping threads
      // owned by currently offline connectors so partial multi-backend lists
      // never wipe offline timelines or lastSeq/syncEpoch checkpoints (P0-01).
      if (allowPrune && threads.isNotEmpty) {
        final liveIds = threads.map((t) => t.threadId).toSet();
        final staleIds = index.keys.where((tid) {
          if (liveIds.contains(tid)) return false;
          if (preserveOfflineConnectorIds.isNotEmpty) {
            final cid = _extractConnectorIdFromThreadId(tid);
            if (cid != null && preserveOfflineConnectorIds.contains(cid)) {
              return false;
            }
          }
          return true;
        }).toList(growable: false);
        for (final staleId in staleIds) {
          index.remove(staleId);
          await _store.delete(_threadBlobKey(hostKey, staleId));
        }
      }

      // Select only the dirty timelines (or all provided timelines when effectiveDirty == null).
      final targetIds = <String>[];
      if (effectiveDirty != null) {
        for (final tid in effectiveDirty) {
          final tl = timelines[tid];
          if (tl != null && tl.entries.isNotEmpty) {
            targetIds.add(tid);
          }
        }
      } else {
        final seen = <String>{};
        for (final t in cappedThreads) {
          final tl = timelines[t.threadId];
          if (tl != null && tl.entries.isNotEmpty && seen.add(t.threadId)) {
            targetIds.add(t.threadId);
          }
        }
        for (final entry in timelines.entries) {
          if (entry.value.entries.isNotEmpty && seen.add(entry.key)) {
            targetIds.add(entry.key);
          }
        }
      }

      for (final tid in targetIds) {
        final tl = timelines[tid];
        if (tl == null || tl.entries.isEmpty) continue;
        final encoded = await _encodeThreadBlobAsync(tl);
        if (encoded == null) continue;
        await _store.write(_threadBlobKey(hostKey, tid), encoded.payload);
        index[tid] = _ThreadIndexEntry(
          savedAt: now,
          bytes: encoded.bytes,
          lastSeq: encoded.lastSeq,
          syncEpoch: encoded.syncEpoch,
        );
      }

      // Enforce per-host LRU budget (count <= 80 and total bytes <= 50 MiB).
      if (index.isNotEmpty) {
        final ordered = index.entries.toList()
          ..sort((a, b) => b.value.savedAt.compareTo(a.value.savedAt));
        var keptCount = 0;
        var keptBytes = 0;
        final toEvict = <String>[];
        for (final entry in ordered) {
          final nextBytes = keptBytes + entry.value.bytes;
          if (keptCount < _kMaxCachedTimelinesPerHost &&
              nextBytes <= _kMaxHostCacheBytes) {
            keptCount += 1;
            keptBytes = nextBytes;
          } else {
            toEvict.add(entry.key);
          }
        }
        for (final tid in toEvict) {
          index.remove(tid);
          await _store.delete(_threadBlobKey(hostKey, tid));
        }
      }

      final indexPayload = jsonEncode({
        'v': _kCacheSchemaVersion,
        'savedAt': now,
        'threads': cappedThreads.map((t) => t.toJson()).toList(growable: false),
        'timelineIndex': {
          for (final entry in index.entries) entry.key: entry.value.toJson(),
        },
        if (workspaceHierarchySupported) 'workspaceHierarchySupported': true,
        if (cappedProjects.isNotEmpty)
          'projects':
              cappedProjects.map((p) => p.toJson()).toList(growable: false),
        if (cappedWorkspaces.isNotEmpty)
          'workspaces':
              cappedWorkspaces.map((w) => w.toJson()).toList(growable: false),
      });
      await _store.write(_blobKey(hostKey), indexPayload);
    });
  }

  Future<void> removeThread(String hostKey, String threadId) {
    if (hostKey.trim().isEmpty || threadId.trim().isEmpty) {
      return Future<void>.value();
    }
    final pending = _pendingSaves[hostKey];
    if (pending != null) {
      pending.dirtyThreadIds?.remove(threadId);
      pending.timelines.remove(threadId);
      pending.threads.removeWhere((t) => t.threadId == threadId);
    }
    return _serializedHostOp(hostKey, () async {
      try {
        final index = await _ensureIndexLoaded(hostKey);
        index.remove(threadId);
      } on _TransientCacheReadException {
        // Still delete the thread blob even if host index could not be read.
      }
      await _store.delete(_threadBlobKey(hostKey, threadId));
    });
  }

  Future<void> removeHost(String hostKey) {
    _pendingTimers.remove(hostKey)?.cancel();
    _pendingSaves.remove(hostKey);
    if (hostKey.trim().isEmpty) return Future<void>.value();
    return _serializedHostOp(hostKey, () async {
      var tids = const <String>[];
      try {
        final index = await _ensureIndexLoaded(hostKey);
        tids = index.keys.toList(growable: false);
      } on _TransientCacheReadException {
        // Proceed with removing host index blob cleanly.
      }
      _indexByHost.remove(hostKey);
      _indexedHosts.remove(hostKey);
      for (final tid in tids) {
        await _store.delete(_threadBlobKey(hostKey, tid));
      }
      await _store.delete(_blobKey(hostKey));
    });
  }

  void dispose() {
    _disposed = true;
    for (final t in _pendingTimers.values) {
      t.cancel();
    }
    _pendingTimers.clear();
    _pendingSaves.clear();
  }

  Future<Map<String, _ThreadIndexEntry>> _ensureIndexLoaded(
      String hostKey) async {
    if (_indexedHosts.contains(hostKey)) {
      return _indexByHost.putIfAbsent(
          hostKey, () => <String, _ThreadIndexEntry>{});
    }
    final index = <String, _ThreadIndexEntry>{};
    final String? raw;
    try {
      raw = await _readBlobStrict(_blobKey(hostKey));
    } catch (err) {
      throw _TransientCacheReadException('Failed to read host cache index: $err');
    }
    if (raw != null) {
      if (raw.isEmpty) {
        throw const _TransientCacheReadException('Host cache index read returned empty content');
      }
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<Object?, Object?>) {
          throw const _TransientCacheReadException('Host cache index is not a JSON object');
        }
        if (decoded['v'] == _kCacheSchemaVersion) {
          index.addAll(_parseTimelineIndex(decoded['timelineIndex']));
        }
      } on _TransientCacheReadException {
        rethrow;
      } catch (err) {
        throw _TransientCacheReadException('Failed to decode host cache index: $err');
      }
    }
    _indexByHost[hostKey] = index;
    _indexedHosts.add(hostKey);
    return index;
  }

  Future<({String payload, int bytes, int lastSeq, String? syncEpoch})?>
      _encodeThreadBlobAsync(
    ThreadTimelineState tl,
  ) async {
    final body = tl.toCacheJson(maxEntries: _kMaxEntriesPerCachedTimeline);
    if (tl.entries.length >= _kIsolateEncodeEntryThreshold) {
      return Isolate.run(() => _encodeThreadBlobPayload(body));
    }
    return _encodeThreadBlobPayload(body);
  }

  static int _utf8ByteLength(String payload) {
    // Fast path for ASCII strings; exact UTF-8 byte count when non-ASCII present.
    var ascii = true;
    for (var i = 0; i < payload.length; i++) {
      if (payload.codeUnitAt(i) > 0x7F) {
        ascii = false;
        break;
      }
    }
    return ascii ? payload.length : utf8.encode(payload).length;
  }

  static List<ThreadSummary> _parseThreads(
    Object? rawThreads, {
    Set<String>? sanitizedActiveIds,
  }) {
    final threads = <ThreadSummary>[];
    if (rawThreads is List) {
      for (final item in rawThreads.take(_kMaxCachedThreadsPerHost)) {
        if (item is! Map<Object?, Object?>) continue;
        try {
          final parsed = ThreadSummary.fromJson(
            item.map((k, v) => MapEntry(k.toString(), v)),
          );
          // Sanitize active statuses so offline previews never show phantom spinners.
          final wasActive = parsed.status == 'running' ||
              parsed.status == 'waiting_permission';
          if (wasActive && sanitizedActiveIds != null) {
            sanitizedActiveIds.add(parsed.threadId);
          }
          final safeStatus = wasActive ? 'idle' : parsed.status;
          threads.add(parsed.copyWith(status: safeStatus));
        } on FormatException {
          // Skip malformed row safely
        }
      }
    }
    return threads;
  }

  static List<ProjectDescriptor> _parseProjects(Object? rawProjects) {
    final projects = <ProjectDescriptor>[];
    if (rawProjects is List) {
      for (final item in rawProjects.take(_kMaxCachedProjectsPerHost)) {
        if (item is! Map<Object?, Object?>) continue;
        try {
          projects.add(ProjectDescriptor.fromJson(
              item.map((k, v) => MapEntry(k.toString(), v))));
        } on FormatException {
          // Skip malformed row safely
        }
      }
    }
    return projects;
  }

  static List<WorkspaceDescriptor> _parseWorkspaces(Object? rawWorkspaces) {
    final workspaces = <WorkspaceDescriptor>[];
    if (rawWorkspaces is List) {
      for (final item in rawWorkspaces.take(_kMaxCachedWorkspacesPerHost)) {
        if (item is! Map<Object?, Object?>) continue;
        try {
          workspaces.add(WorkspaceDescriptor.fromJson(
              item.map((k, v) => MapEntry(k.toString(), v))));
        } on FormatException {
          // Skip malformed row safely
        }
      }
    }
    return workspaces;
  }

  static Map<String, _ThreadIndexEntry> _parseTimelineIndex(Object? raw) {
    final out = <String, _ThreadIndexEntry>{};
    if (raw is! Map<Object?, Object?>) return out;
    for (final entry in raw.entries) {
      final tid = entry.key.toString();
      final val = entry.value;
      if (tid.isEmpty || val is! Map<Object?, Object?>) continue;
      final savedAt = val['savedAt'] is int ? val['savedAt']! as int : 0;
      final bytes = val['bytes'] is int ? val['bytes']! as int : 0;
      final lastSeq = val['lastSeq'] is int ? val['lastSeq']! as int : 0;
      final syncEpoch = val['syncEpoch'] is String
          ? (val['syncEpoch']! as String).trim()
          : null;
      out[tid] = _ThreadIndexEntry(
        savedAt: savedAt,
        bytes: bytes < 0 ? 0 : bytes,
        lastSeq: lastSeq < 0 ? 0 : lastSeq,
        syncEpoch:
            (syncEpoch != null && syncEpoch.isNotEmpty) ? syncEpoch : null,
      );
    }
    return out;
  }

  static CachedTimelineSnapshot _parseTimelineMap(
    String threadId,
    Map<String, Object?> map, {
    required bool allowIncremental,
  }) {
    final title = map['title'] is String ? map['title']! as String : '';
    final rawCfg = map['config'];
    final config = rawCfg is Map<Object?, Object?>
        ? SessionConfigSnapshot.fromJson(
            rawCfg.map((k, v) => MapEntry(k.toString(), v)))
        : const SessionConfigSnapshot();
    final rawEntries = map['entries'];
    final parsedEntries = <TimelineEntry>[];
    final seenEntryKeys = <String>{};
    var sanitizedAny = false;
    if (rawEntries is List) {
      for (final item in rawEntries) {
        if (item is! Map<Object?, Object?>) continue;
        final e = TimelineEntry.tryFromJson(
          item.map((k, v) => MapEntry(k.toString(), v)),
        );
        if (e != null) {
          final sanitized = _sanitizeOfflineEntry(e);
          if (!identical(sanitized, e)) {
            sanitizedAny = true;
          }
          final dedupeKey =
              '${sanitized.kind.name}:${sanitized.id}:${sanitized.seq}';
          if (!seenEntryKeys.add(dedupeKey)) {
            sanitizedAny = true;
            continue;
          }
          parsedEntries.add(sanitized);
        }
      }
    }

    final lastSeq = map['lastSeq'] is int ? map['lastSeq']! as int : 0;
    final rawEpoch = map['syncEpoch'] is String
        ? (map['syncEpoch']! as String).trim()
        : null;
    final syncEpoch =
        (rawEpoch != null && rawEpoch.isNotEmpty) ? rawEpoch : null;
    final rawSeg = map['activeSegmentId'] is String
        ? (map['activeSegmentId']! as String).trim()
        : null;
    final activeSegmentId =
        (rawSeg != null && rawSeg.isNotEmpty) ? rawSeg : null;
    final savedStatus = map['savedStatus'] is String
        ? (map['savedStatus']! as String).trim()
        : null;
    final historyComplete = map['historyComplete'] == true;
    final canResumeIncremental = allowIncremental &&
        historyComplete &&
        !sanitizedAny &&
        (savedStatus == null || savedStatus == 'idle') &&
        lastSeq > 0 &&
        syncEpoch != null;

    return CachedTimelineSnapshot(
      threadId: threadId,
      title: title,
      config: config,
      entries: List.unmodifiable(parsedEntries),
      lastSeq: canResumeIncremental ? lastSeq : 0,
      syncEpoch: canResumeIncremental ? syncEpoch : null,
      activeSegmentId: activeSegmentId,
      canResumeIncremental: canResumeIncremental,
    );
  }

  static bool _isTransientActiveStatus(String? status) {
    if (status == null || status.isEmpty) return false;
    final lower = status.trim().toLowerCase();
    return lower == 'in_progress' || lower == 'running' || lower == 'pending';
  }

  /// Clears transient active statuses (`in_progress`/`running`/`pending`) on
  /// offline cached timeline entries, subagents, and subagent steps so stale
  /// cache previews never render phantom running indicators before live sync.
  static TimelineEntry _sanitizeOfflineEntry(TimelineEntry entry) {
    final entryStatusTransient = _isTransientActiveStatus(entry.status);
    final sub = entry.subagent;
    final subNeedsSanitize = sub != null &&
        (_isTransientActiveStatus(sub.status) ||
            sub.steps.any((s) => _isTransientActiveStatus(s.status)));
    if (!entryStatusTransient && !subNeedsSanitize) {
      return entry;
    }
    final sanitizedSub = sub == null || !subNeedsSanitize
        ? sub
        : SubagentInfo(
            id: sub.id,
            parentSubagentId: sub.parentSubagentId,
            agentType: sub.agentType,
            title: sub.title,
            description: sub.description,
            subtitle: sub.subtitle,
            prompt: sub.prompt,
            status: _isTransientActiveStatus(sub.status) ? null : sub.status,
            currentActivity: sub.currentActivity,
            stepCount: sub.stepCount,
            steps: List.unmodifiable([
              for (final st in sub.steps)
                _isTransientActiveStatus(st.status)
                    ? SubagentStepEntry(
                        id: st.id,
                        kind: st.kind,
                        title: st.title,
                        toolKind: st.toolKind,
                        status: null,
                        text: st.text,
                        ts: st.ts,
                      )
                    : st,
            ]),
            result: sub.result,
            startedAt: sub.startedAt,
            updatedAt: sub.updatedAt,
            truncated: sub.truncated,
          );
    return TimelineEntry(
      id: entry.id,
      seq: entry.seq,
      kind: entry.kind,
      text: entry.text,
      thought: entry.thought,
      title: entry.title,
      toolName: entry.toolName,
      status: entryStatusTransient ? null : entry.status,
      toolKind: entry.toolKind,
      locations: entry.locations,
      diffs: entry.diffs,
      rawInput: entry.rawInput,
      rawOutput: entry.rawOutput,
      subagent: sanitizedSub,
      attachments: entry.attachments,
      engineId: entry.engineId,
      previousEngineId: entry.previousEngineId,
      isHandoff: entry.isHandoff,
      handoffContextIncluded: entry.handoffContextIncluded,
      handoffPreview: entry.handoffPreview,
      recovered: entry.recovered,
      stopReason: entry.stopReason,
      ts: entry.ts,
      thoughtEndedAt: entry.thoughtEndedAt,
      completedAt: entry.completedAt,
    );
  }
}

class _TransientCacheReadException implements Exception {
  const _TransientCacheReadException(this.message);
  final String message;

  @override
  String toString() => 'TransientCacheReadException: $message';
}

class _ThreadIndexEntry {
  const _ThreadIndexEntry({
    required this.savedAt,
    required this.bytes,
    required this.lastSeq,
    this.syncEpoch,
  });

  final int savedAt;
  final int bytes;
  final int lastSeq;
  final String? syncEpoch;

  Map<String, Object?> toJson() => {
        'savedAt': savedAt,
        'bytes': bytes,
        if (lastSeq > 0) 'lastSeq': lastSeq,
        if (syncEpoch != null) 'syncEpoch': syncEpoch,
      };
}

class _PendingSave {
  const _PendingSave({
    required this.threads,
    required this.timelines,
    required this.workspaceHierarchySupported,
    required this.projects,
    required this.workspaces,
    this.dirtyThreadIds,
    this.preserveOfflineConnectorIds = const <String>{},
    this.allowPrune = true,
  });

  final List<ThreadSummary> threads;
  final Map<String, ThreadTimelineState> timelines;
  final bool workspaceHierarchySupported;
  final List<ProjectDescriptor> projects;
  final List<WorkspaceDescriptor> workspaces;
  final Set<String>? dirtyThreadIds;
  final Set<String> preserveOfflineConnectorIds;
  final bool allowPrune;
}
