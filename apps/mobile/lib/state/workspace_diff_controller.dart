import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

enum WorkspaceDiffSource { workspace, session }

@immutable
class WorkspaceSelectedEntry {
  const WorkspaceSelectedEntry({required this.path, required this.area});

  final String path;
  final String area;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WorkspaceSelectedEntry &&
          path == other.path &&
          area == other.area;

  @override
  int get hashCode => Object.hash(path, area);
}

typedef FetchWorkspaceChangesFn = Future<WorkspaceChangesSnapshot> Function({
  String? workspaceId,
  String? threadId,
});

typedef FetchWorkspaceFileDiffFn = Future<WorkspaceFileDiffResult> Function({
  required String path,
  String? workspaceId,
  String? threadId,
  String? area,
  bool? staged,
  String? oldPath,
});

class WorkspaceDiffController extends ChangeNotifier {
  WorkspaceDiffController({
    required this.fetchChanges,
    required this.fetchFileDiff,
    this.maxSnapshots = 16,
    this.maxFileDiffs = 32,
  });

  final FetchWorkspaceChangesFn fetchChanges;
  final FetchWorkspaceFileDiffFn fetchFileDiff;
  final int maxSnapshots;
  final int maxFileDiffs;

  final LinkedHashMap<String, WorkspaceChangesSnapshot> _snapshots =
      LinkedHashMap<String, WorkspaceChangesSnapshot>();
  final Map<String, String> _snapshotErrors = {};
  final Set<String> _loadingSnapshots = {};
  final Map<String, int> _snapshotEpochs = {};

  final LinkedHashMap<String, WorkspaceFileDiffResult> _fileDiffs =
      LinkedHashMap<String, WorkspaceFileDiffResult>();
  final Map<String, String> _fileErrors = {};
  final Set<String> _loadingFiles = {};
  final Map<String, int> _fileEpochs = {};

  final Map<String, WorkspaceDiffSource> _sourcePrefs = {};
  final Map<String, WorkspaceSelectedEntry> _selectedEntries = {};

  int _globalGeneration = 0;

  static void _putLru<V>(
    LinkedHashMap<String, V> map,
    String key,
    V value,
    int maxEntries,
  ) {
    map.remove(key);
    map[key] = value;
    while (map.length > maxEntries) {
      map.remove(map.keys.first);
    }
  }

  static String targetKey({
    String? hostKey,
    String? workspaceId,
    String? threadId,
  }) {
    final host = (hostKey ?? '').trim();
    final ws = (workspaceId ?? '').trim();
    final th = (threadId ?? '').trim();
    if (ws.isNotEmpty) return '$host|ws:$ws';
    return '$host|th:$th';
  }

  static String fileCacheKey({
    required String targetKey,
    required String path,
    String? area,
  }) =>
      '$targetKey|${area ?? 'unstaged'}|$path';

  WorkspaceChangesSnapshot? snapshotFor(String key) {
    final existing = _snapshots.remove(key);
    if (existing != null) _snapshots[key] = existing;
    return existing;
  }

  String? snapshotErrorFor(String key) => _snapshotErrors[key];
  bool isLoadingSnapshot(String key) => _loadingSnapshots.contains(key);

  WorkspaceFileDiffResult? fileDiffFor(String fileKey) {
    final existing = _fileDiffs.remove(fileKey);
    if (existing != null) _fileDiffs[fileKey] = existing;
    return existing;
  }

  String? fileErrorFor(String fileKey) => _fileErrors[fileKey];
  bool isLoadingFile(String fileKey) => _loadingFiles.contains(fileKey);

  WorkspaceDiffSource? sourcePreferenceFor(String key) => _sourcePrefs[key];
  WorkspaceSelectedEntry? selectedEntryFor(String key) => _selectedEntries[key];
  String? selectedPathFor(String key) => _selectedEntries[key]?.path;

  void setSourcePreference(String key, WorkspaceDiffSource source) {
    if (_sourcePrefs[key] == source) return;
    _sourcePrefs[key] = source;
    notifyListeners();
  }

  void setSelectedEntry(String key, WorkspaceSelectedEntry? entry) {
    if (entry == null) {
      if (_selectedEntries.remove(key) != null) notifyListeners();
      return;
    }
    if (_selectedEntries[key] == entry) return;
    _selectedEntries[key] = entry;
    notifyListeners();
  }

  void setSelectedPath(String key, String? path, {String area = 'unstaged'}) {
    if (path == null || path.isEmpty) {
      setSelectedEntry(key, null);
      return;
    }
    setSelectedEntry(key, WorkspaceSelectedEntry(path: path, area: area));
  }

  WorkspaceDiffSource resolveEffectiveSource({
    required String key,
    required bool workspaceDiffSupported,
  }) {
    if (!workspaceDiffSupported) return WorkspaceDiffSource.session;
    final snap = _snapshots[key];
    final pref = _sourcePrefs[key];
    if (pref == WorkspaceDiffSource.session) return WorkspaceDiffSource.session;
    if (snap != null &&
        (!snap.supported ||
            (snap.entries.isEmpty &&
                (snap.readError == null || snap.readError!.trim().isEmpty)))) {
      return pref == WorkspaceDiffSource.workspace
          ? WorkspaceDiffSource.workspace
          : WorkspaceDiffSource.session;
    }
    return WorkspaceDiffSource.workspace;
  }

  void clear() {
    _globalGeneration += 1;
    _snapshots.clear();
    _snapshotErrors.clear();
    _loadingSnapshots.clear();
    _snapshotEpochs.clear();
    _fileDiffs.clear();
    _fileErrors.clear();
    _loadingFiles.clear();
    _fileEpochs.clear();
    _sourcePrefs.clear();
    _selectedEntries.clear();
    notifyListeners();
  }

  void _invalidateFileCacheForTarget(String key) {
    final prefix = '$key|';
    _fileDiffs.removeWhere((k, _) => k.startsWith(prefix));
    _fileErrors.removeWhere((k, _) => k.startsWith(prefix));
    final loadingToDrop =
        _loadingFiles.where((k) => k.startsWith(prefix)).toList(growable: false);
    for (final fKey in loadingToDrop) {
      _loadingFiles.remove(fKey);
      _fileEpochs[fKey] = (_fileEpochs[fKey] ?? 0) + 1;
    }
    final epochKeys =
        _fileEpochs.keys.where((k) => k.startsWith(prefix)).toList(growable: false);
    for (final fKey in epochKeys) {
      _fileEpochs[fKey] = (_fileEpochs[fKey] ?? 0) + 1;
    }
  }

  Future<WorkspaceChangesSnapshot?> loadChanges({
    required String key,
    String? workspaceId,
    String? threadId,
    bool force = false,
  }) async {
    if (!force && (_snapshots.containsKey(key) || _loadingSnapshots.contains(key))) {
      return snapshotFor(key);
    }
    final gen = _globalGeneration;
    final epoch = (_snapshotEpochs[key] ?? 0) + 1;
    _snapshotEpochs[key] = epoch;
    _loadingSnapshots.add(key);
    _snapshotErrors.remove(key);
    if (force) {
      _invalidateFileCacheForTarget(key);
    }
    notifyListeners();

    WorkspaceChangesSnapshot? loaded;
    try {
      final snap = await fetchChanges(
        workspaceId: workspaceId,
        threadId: threadId,
      );
      if (gen != _globalGeneration || _snapshotEpochs[key] != epoch) {
        return null;
      }
      _putLru(_snapshots, key, snap, maxSnapshots);
      loaded = snap;
      return snap;
    } catch (err) {
      if (gen != _globalGeneration || _snapshotEpochs[key] != epoch) {
        return null;
      }
      _snapshotErrors[key] = err.toString();
      return null;
    } finally {
      if (gen == _globalGeneration && _snapshotEpochs[key] == epoch) {
        _loadingSnapshots.remove(key);
        notifyListeners();
        if (force && loaded != null) {
          final sel = _selectedEntries[key];
          if (sel != null) {
            final match = loaded.entries
                .where((e) => e.path == sel.path && e.area == sel.area)
                .firstOrNull;
            if (match != null) {
              unawaited(loadFileDiff(
                key: key,
                entry: match,
                workspaceId: workspaceId,
                threadId: threadId,
                force: true,
              ));
            } else {
              _selectedEntries.remove(key);
              notifyListeners();
            }
          }
        }
      }
    }
  }

  Future<WorkspaceFileDiffResult?> loadFileDiff({
    required String key,
    required WorkspaceChangeEntry entry,
    String? workspaceId,
    String? threadId,
    bool force = false,
  }) async {
    final fKey = fileCacheKey(
      targetKey: key,
      path: entry.path,
      area: entry.area,
    );
    if (!force && (_fileDiffs.containsKey(fKey) || _loadingFiles.contains(fKey))) {
      return fileDiffFor(fKey);
    }
    final gen = _globalGeneration;
    final epoch = (_fileEpochs[fKey] ?? 0) + 1;
    _fileEpochs[fKey] = epoch;
    _loadingFiles.add(fKey);
    _fileErrors.remove(fKey);
    notifyListeners();

    try {
      final result = await fetchFileDiff(
        workspaceId: workspaceId,
        threadId: threadId,
        path: entry.path,
        area: entry.area,
        staged: entry.area == 'staged',
        oldPath: entry.oldPath,
      );
      if (gen != _globalGeneration || _fileEpochs[fKey] != epoch) {
        return null;
      }
      _putLru(_fileDiffs, fKey, result, maxFileDiffs);
      return result;
    } catch (err) {
      if (gen != _globalGeneration || _fileEpochs[fKey] != epoch) {
        return null;
      }
      _fileErrors[fKey] = err.toString();
      return null;
    } finally {
      if (gen == _globalGeneration && _fileEpochs[fKey] == epoch) {
        _loadingFiles.remove(fKey);
        notifyListeners();
      }
    }
  }

  void ensureLoaded({
    required String key,
    String? workspaceId,
    String? threadId,
  }) {
    if (_snapshots.containsKey(key) ||
        _loadingSnapshots.contains(key) ||
        _snapshotErrors.containsKey(key)) {
      return;
    }
    unawaited(loadChanges(
      key: key,
      workspaceId: workspaceId,
      threadId: threadId,
    ));
  }
}
