import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

enum WorkspaceDiffSource { workspace, session }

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
  });

  final FetchWorkspaceChangesFn fetchChanges;
  final FetchWorkspaceFileDiffFn fetchFileDiff;

  final Map<String, WorkspaceChangesSnapshot> _snapshots = {};
  final Map<String, String> _snapshotErrors = {};
  final Set<String> _loadingSnapshots = {};
  final Map<String, int> _snapshotEpochs = {};

  final Map<String, WorkspaceFileDiffResult> _fileDiffs = {};
  final Map<String, String> _fileErrors = {};
  final Set<String> _loadingFiles = {};
  final Map<String, int> _fileEpochs = {};

  final Map<String, WorkspaceDiffSource> _sourcePrefs = {};
  final Map<String, String> _selectedPaths = {};

  int _globalGeneration = 0;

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

  WorkspaceChangesSnapshot? snapshotFor(String key) => _snapshots[key];
  String? snapshotErrorFor(String key) => _snapshotErrors[key];
  bool isLoadingSnapshot(String key) => _loadingSnapshots.contains(key);

  WorkspaceFileDiffResult? fileDiffFor(String fileKey) => _fileDiffs[fileKey];
  String? fileErrorFor(String fileKey) => _fileErrors[fileKey];
  bool isLoadingFile(String fileKey) => _loadingFiles.contains(fileKey);

  WorkspaceDiffSource? sourcePreferenceFor(String key) => _sourcePrefs[key];
  String? selectedPathFor(String key) => _selectedPaths[key];

  void setSourcePreference(String key, WorkspaceDiffSource source) {
    if (_sourcePrefs[key] == source) return;
    _sourcePrefs[key] = source;
    notifyListeners();
  }

  void setSelectedPath(String key, String? path) {
    if (path == null || path.isEmpty) {
      if (_selectedPaths.remove(key) != null) notifyListeners();
      return;
    }
    if (_selectedPaths[key] == path) return;
    _selectedPaths[key] = path;
    notifyListeners();
  }

  /// Resolves the effective Diff source under locked strategy #1:
  /// Default to Workspace Changes when supported and non-empty; otherwise
  /// silently fall back to Session Changes.
  WorkspaceDiffSource resolveEffectiveSource({
    required String key,
    required bool workspaceDiffSupported,
  }) {
    if (!workspaceDiffSupported) return WorkspaceDiffSource.session;
    final snap = _snapshots[key];
    final pref = _sourcePrefs[key];
    if (pref == WorkspaceDiffSource.session) return WorkspaceDiffSource.session;
    if (snap != null && (!snap.supported || snap.entries.isEmpty)) {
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
    _selectedPaths.clear();
    notifyListeners();
  }

  Future<WorkspaceChangesSnapshot?> loadChanges({
    required String key,
    String? workspaceId,
    String? threadId,
    bool force = false,
  }) async {
    if (!force && (_snapshots.containsKey(key) || _loadingSnapshots.contains(key))) {
      return _snapshots[key];
    }
    final gen = _globalGeneration;
    final epoch = (_snapshotEpochs[key] ?? 0) + 1;
    _snapshotEpochs[key] = epoch;
    _loadingSnapshots.add(key);
    _snapshotErrors.remove(key);
    notifyListeners();

    try {
      final snap = await fetchChanges(
        workspaceId: workspaceId,
        threadId: threadId,
      );
      if (gen != _globalGeneration || _snapshotEpochs[key] != epoch) {
        return null;
      }
      _snapshots[key] = snap;
      if (force) {
        final prefix = '$key|';
        _fileDiffs.removeWhere((k, _) => k.startsWith(prefix));
        _fileErrors.removeWhere((k, _) => k.startsWith(prefix));
      }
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
      return _fileDiffs[fKey];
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
      _fileDiffs[fKey] = result;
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
