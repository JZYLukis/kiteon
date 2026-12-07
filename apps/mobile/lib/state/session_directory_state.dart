import 'dart:async';

import 'package:kiteon_client/kiteon_client.dart';

import '../ui/task_home_model.dart';
import 'session_types.dart';

/// Holds synchronized directory metadata (threads, projects, workspaces,
/// engines, and backend/connector capability snapshots) along with
/// multi-connector offline preservation and best-effort RPC refresh logic.
class SessionDirectoryState {
  SessionDirectoryState({
    required SessionRuntimeHost host,
    required void Function(String threadId) onDanglingSelectedThreadRemoved,
  })  : _host = host,
        _onDanglingSelectedThreadRemoved = onDanglingSelectedThreadRemoved;

  final SessionRuntimeHost _host;
  final void Function(String threadId) _onDanglingSelectedThreadRemoved;

  List<ThreadSummary> threads = const [];
  bool rawWorkspaceHierarchySupported = false;
  List<ProjectDescriptor> projects = const [];
  List<WorkspaceDescriptor> workspaces = const [];
  List<EngineDescriptor> _availableEngines = const [];
  String? _defaultEngineId;

  BackendCapabilitiesSnapshot? _backendCapabilities;
  int _capabilitiesEpoch = 0;
  bool _capabilitiesRefreshInFlight = false;
  bool _capabilitiesRefreshPending = false;
  bool capabilitiesPendingInitialSync = false;

  Map<String, ThreadSummary>? _inFlightRefreshLiveUpdates;
  Set<String>? _inFlightRefreshLiveDeletes;

  List<EngineDescriptor> get availableEngines => _availableEngines;
  String? get defaultEngineId => _defaultEngineId;

  BackendCapabilitiesSnapshot? get backendCapabilities => _backendCapabilities;

  bool get isMultiConnector => _backendCapabilities?.isAggregated ?? false;
  List<ConnectorCapabilitySummary> get mountedConnectors =>
      _backendCapabilities?.connectors ?? const [];

  void beginRefreshLiveTracking(
    Map<String, ThreadSummary> liveUpdates,
    Set<String> liveDeletes,
  ) {
    _inFlightRefreshLiveUpdates = liveUpdates;
    _inFlightRefreshLiveDeletes = liveDeletes;
  }

  void endRefreshLiveTracking(
    Map<String, ThreadSummary> liveUpdates,
    Set<String> liveDeletes,
  ) {
    if (identical(_inFlightRefreshLiveUpdates, liveUpdates)) {
      _inFlightRefreshLiveUpdates = null;
    }
    if (identical(_inFlightRefreshLiveDeletes, liveDeletes)) {
      _inFlightRefreshLiveDeletes = null;
    }
  }

  void recordLiveDelete(String threadId) {
    _inFlightRefreshLiveUpdates?.remove(threadId);
    _inFlightRefreshLiveDeletes?.add(threadId);
  }

  void applyEngineCatalog(EngineCatalog catalog) {
    _availableEngines = catalog.engines;
    _defaultEngineId = catalog.defaultEngineId.isNotEmpty
        ? catalog.defaultEngineId
        : (catalog.engines.isNotEmpty ? catalog.engines.first.id : null);
  }

  ConnectorCapabilitySummary? connectorForThread(ThreadSummary? thread) {
    final cid = thread?.connectorId;
    if (cid == null || cid.isEmpty) return null;
    return _backendCapabilities?.connectorById(cid);
  }

  BackendCapabilitiesMap? _capabilitiesMapForThread(ThreadSummary? thread) =>
      connectorForThread(thread)?.capabilities ??
      _backendCapabilities?.capabilities;

  List<EngineDescriptor> enginesForThread(ThreadSummary? thread) {
    final cid = thread?.connectorId;
    final hasTaggedEngines = isMultiConnector ||
        _availableEngines.any(
            (e) => e.connectorId != null && e.connectorId!.isNotEmpty);
    if (!hasTaggedEngines || cid == null || cid.isEmpty) {
      return _availableEngines;
    }
    return _availableEngines
        .where((e) => e.connectorId == cid)
        .toList(growable: false);
  }

  bool get workspaceHierarchySupported =>
      rawWorkspaceHierarchySupported &&
      (_backendCapabilities?.capabilities.workspaceHierarchy.isSupported ??
          true);

  EngineDescriptor? engineById(String? engineId) {
    if (engineId == null || engineId.isEmpty) return null;
    for (final eng in _availableEngines) {
      if (eng.id == engineId) return eng;
    }
    return null;
  }

  bool supportsImageAttachmentsFor(ThreadSummary? thread) {
    final connectorAllows =
        _capabilitiesMapForThread(thread)?.imageAttachments.isSupported ?? true;
    if (!connectorAllows) return false;
    final engine = engineById(thread?.activeEngineId);
    if (engine?.capabilities?.supportsImages == false) {
      return false;
    }
    return true;
  }

  bool supportsCrossEngineHandoffFor(ThreadSummary? thread) {
    final level = _capabilitiesMapForThread(thread)?.crossEngineHandoff.level;
    return level == null ||
        level == CapabilitySupportLevel.native ||
        level == CapabilitySupportLevel.emulated;
  }

  bool supportsRuntimeControlsFor(ThreadSummary? thread) =>
      _capabilitiesMapForThread(thread)?.runtimeControls.isSupported ?? true;

  bool supportsCommandsAndContextFor(ThreadSummary? thread) =>
      _capabilitiesMapForThread(thread)?.commandsAndContext.isSupported ?? true;

  bool supportsHistoryPaginationFor(ThreadSummary? thread) =>
      _capabilitiesMapForThread(thread)?.historyPagination.isSupported ?? true;

  bool usesArchiveDeleteSemanticsFor(ThreadSummary? thread) {
    final conn = connectorForThread(thread);
    if (conn != null) {
      return conn.deleteSemantics == ThreadDeleteSemantics.archive;
    }
    return _backendCapabilities?.deleteSemantics ==
        ThreadDeleteSemantics.archive;
  }

  ThreadSummary? threadById(String threadId) {
    for (final t in threads) {
      if (t.threadId == threadId) return t;
    }
    return null;
  }

  ThreadSummary? get activeThread {
    final id = _host.selectedThreadId;
    if (id == null) return null;
    return threadById(id);
  }

  WorkspaceDescriptor? get activeWorkspace {
    if (!workspaceHierarchySupported) return null;
    final wsId = _host.selectedWorkspaceId ?? activeThread?.workspaceId;
    if (wsId == null || wsId.isEmpty) return null;
    for (final ws in workspaces) {
      if (ws.workspaceId == wsId) return ws;
    }
    return null;
  }

  List<ThreadSummary> threadsForWorkspace(
    String workspaceId,
    Set<String> Function() getUnreadIds,
  ) {
    if (workspaceId.isEmpty) return const [];
    final matching = threads
        .where((t) => t.workspaceId == workspaceId)
        .toList(growable: false);
    if (matching.length <= 1) return List.unmodifiable(matching);
    return sortThreadsForWorkspace(matching, getUnreadIds());
  }

  List<String> get recentWorkspaces => computeRecentWorkspaces(threads);

  String? connectorIdForThread(String threadId, [ThreadSummary? summary]) {
    final explicit = summary?.connectorId?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    return extractConnectorIdFromThreadId(threadId);
  }

  Set<String> offlineConnectorIds() {
    final connectors = _backendCapabilities?.connectors;
    if (connectors == null || connectors.isEmpty) return const <String>{};
    final out = <String>{};
    for (final c in connectors) {
      if (c.status != ConnectorHealthStatus.online) {
        out.add(c.connectorId);
      }
    }
    return out;
  }

  /// Returns `true` only when the current thread list can authoritatively prove
  /// [threadId] was deleted (i.e., its owning connector is confirmed online, or
  /// the host is in single-backend mode). Protects offline-connector threads
  /// from destructive cleanup in aggregated multi-backend mode (P0-01).
  bool isThreadListAuthoritativeFor(String threadId, [ThreadSummary? summary]) {
    final cid = connectorIdForThread(threadId, summary);
    if (cid == null) return true;
    if (capabilitiesPendingInitialSync) return false;
    final connectors = _backendCapabilities?.connectors;
    if (connectors == null || connectors.isEmpty) {
      // Aggregated threadId seen before connector health is known: fail safe.
      return false;
    }
    for (final c in connectors) {
      if (c.connectorId == cid) {
        return c.status == ConnectorHealthStatus.online;
      }
    }
    // Connector not listed as online in current snapshot: do not destroy local data.
    return false;
  }

  List<ThreadSummary> mergeFetchedThreadsPreservingOffline(
    List<ThreadSummary> fetched,
    List<ThreadSummary> previous,
  ) {
    if (previous.isEmpty) return fetched;
    final fetchedIds = {for (final t in fetched) t.threadId};
    final preserved = <ThreadSummary>[];
    for (final prev in previous) {
      if (fetchedIds.contains(prev.threadId)) continue;
      if (!isThreadListAuthoritativeFor(prev.threadId, prev)) {
        preserved.add(prev);
      }
    }
    if (preserved.isEmpty) return fetched;
    final combined = <ThreadSummary>[...fetched, ...preserved]
      ..sort((a, b) {
        final cmp = b.updatedAt.compareTo(a.updatedAt);
        return cmp != 0 ? cmp : a.threadId.compareTo(b.threadId);
      });
    return combined;
  }

  List<ThreadSummary> reconcileFetchedWithLiveEvents(
    List<ThreadSummary> fetched,
    List<ThreadSummary> previousThreads,
    Map<String, ThreadSummary> liveUpdates,
    Set<String> liveDeletes,
  ) {
    final filteredPrevious = liveDeletes.isEmpty
        ? previousThreads
        : previousThreads
            .where((t) => !liveDeletes.contains(t.threadId))
            .toList(growable: false);
    final merged =
        mergeFetchedThreadsPreservingOffline(fetched, filteredPrevious);
    final byId = <String, ThreadSummary>{
      for (final t in merged)
        if (!liveDeletes.contains(t.threadId)) t.threadId: t,
    };
    for (final entry in liveUpdates.entries) {
      if (liveDeletes.contains(entry.key)) continue;
      final live = entry.value;
      final existing = byId[entry.key];
      if (existing == null ||
          live.latestSeq > existing.latestSeq ||
          (live.latestSeq == existing.latestSeq &&
              live.updatedAt >= existing.updatedAt)) {
        byId[entry.key] = live;
      }
    }
    final result = byId.values.toList(growable: false)
      ..sort((a, b) {
        final cmp = b.updatedAt.compareTo(a.updatedAt);
        return cmp != 0 ? cmp : a.threadId.compareTo(b.threadId);
      });
    return result;
  }

  Future<void> refreshEnginesBestEffort(
    KiteonClient client,
    int epoch, {
    Future<EngineCatalog>? preflight,
  }) async {
    try {
      final catalog = await (preflight ?? client.listEngines());
      if (_host.isDisposed ||
          epoch != _host.connectEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      _availableEngines = catalog.engines;
      _defaultEngineId =
          catalog.defaultEngineId.isNotEmpty ? catalog.defaultEngineId : null;
    } catch (_) {
      // Backwards-compatible fallback for older daemons or minimal unit test fakes.
    }
  }

  void scheduleCapabilitiesRefresh(KiteonClient client, int epoch) {
    if (_host.isDisposed ||
        epoch != _host.connectEpoch ||
        !identical(_host.client, client)) {
      return;
    }
    if (_capabilitiesRefreshInFlight) {
      _capabilitiesRefreshPending = true;
      return;
    }
    unawaited(refreshCapabilitiesBestEffort(client, epoch, notify: true));
  }

  Future<void> refreshCapabilitiesBestEffort(
    KiteonClient client,
    int epoch, {
    bool notify = false,
    bool isReconnect = false,
  }) async {
    final capEpoch = ++_capabilitiesEpoch;
    _capabilitiesRefreshInFlight = true;
    try {
      final snap = await client
          .getCapabilities()
          .timeout(const Duration(seconds: 8));
      if (_host.isDisposed ||
          epoch != _host.connectEpoch ||
          capEpoch != _capabilitiesEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      final prevSnap = _backendCapabilities;
      final changed = prevSnap != snap;
      _backendCapabilities = snap;
      capabilitiesPendingInitialSync = false;
      var clearedWs = false;
      if (snap != null &&
          !snap.capabilities.workspaceHierarchy.isSupported &&
          _host.selectedWorkspaceId != null) {
        _host.selectedWorkspaceId = null;
        clearedWs = true;
      }
      if (notify && (changed || clearedWs)) {
        _host.safeNotify();
      }
      final activeTid = _host.selectedThreadId;
      if (changed && activeTid != null && client.isConnected) {
        unawaited(_host.maybeDrainQueue(activeTid));
      }
    } catch (err) {
      if (_host.isDisposed ||
          epoch != _host.connectEpoch ||
          capEpoch != _capabilitiesEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      capabilitiesPendingInitialSync = false;
      final isExplicitUnsupported = err is KiteonClientException &&
          (err.code == 'INVALID_MESSAGE' ||
              err.code == 'UNSUPPORTED_BY_BACKEND');
      if (isExplicitUnsupported || isReconnect) {
        final hadValue = _backendCapabilities != null;
        _backendCapabilities = null;
        if (notify && hadValue) {
          _host.safeNotify();
        }
      }
    } finally {
      if (capEpoch == _capabilitiesEpoch) {
        _capabilitiesRefreshInFlight = false;
        if (_capabilitiesRefreshPending) {
          _capabilitiesRefreshPending = false;
          if (!_host.isDisposed &&
              epoch == _host.connectEpoch &&
              identical(_host.client, client) &&
              client.isConnected) {
            unawaited(
                refreshCapabilitiesBestEffort(client, epoch, notify: true));
          }
        }
      }
    }
  }

  Future<void> refreshWorkspacesBestEffort(
    KiteonClient client,
    int epoch, {
    Future<WorkspaceDirectorySnapshot>? preflight,
  }) async {
    try {
      final dir = await (preflight ?? client.listWorkspaces());
      if (_host.isDisposed ||
          epoch != _host.connectEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      applyWorkspaceDirectory(dir, notify: false);
    } catch (err) {
      // Backwards-compatible fallback for older daemons or non-capable backends:
      // only clear workspace state on explicit unsupported/invalid-message errors
      // or when no workspace state has been loaded yet. Preserve live state on
      // transient TIMEOUT / DISCONNECTED errors so refresh never downgrades UI.
      if (_host.isDisposed ||
          epoch != _host.connectEpoch ||
          !identical(_host.client, client)) {
        return;
      }
      final unsupported = err is KiteonClientException &&
          (err.code == 'INVALID_MESSAGE' ||
              err.code == 'UNSUPPORTED_BY_BACKEND');
      if (unsupported ||
          (!rawWorkspaceHierarchySupported &&
              workspaces.isEmpty &&
              projects.isEmpty)) {
        rawWorkspaceHierarchySupported = false;
        projects = const [];
        workspaces = const [];
        _host.selectedWorkspaceId = null;
      }
    }
  }

  void syncWorkspaceMetadataIntoThreads() {
    if (workspaces.isEmpty || threads.isEmpty) return;
    final nextById = <String, WorkspaceDescriptor>{
      for (final w in workspaces) w.workspaceId: w,
    };
    var threadsChanged = false;
    final synced = threads.map((t) {
      final wsId = t.workspaceId;
      if (wsId == null || wsId.isEmpty) return t;
      final ws = nextById[wsId];
      if (ws == null) return t;
      final nextProjectName = ws.projectName ?? t.projectName;
      final nextBranch = ws.branch ?? t.branch;
      if (t.workspaceTitle == ws.title &&
          t.projectName == nextProjectName &&
          t.branch == nextBranch) {
        return t;
      }
      threadsChanged = true;
      return t.copyWith(
        workspaceTitle: ws.title,
        projectName: nextProjectName,
        branch: nextBranch,
      );
    }).toList(growable: false);
    if (threadsChanged) {
      threads = synced;
    }
  }

  void applyWorkspaceDirectory(
    WorkspaceDirectorySnapshot dir, {
    required bool notify,
  }) {
    final previousWsIds = workspaces.map((w) => w.workspaceId).toSet();
    final nextById = <String, WorkspaceDescriptor>{
      for (final w in dir.workspaces) w.workspaceId: w,
    };
    rawWorkspaceHierarchySupported = dir.supported;
    projects = dir.projects;
    workspaces = dir.workspaces;

    // Propagate external workspace metadata updates (e.g. desktop rename / branch change)
    // onto loaded thread summaries so headers and Recent cards stay in sync.
    syncWorkspaceMetadataIntoThreads();

    final selectedWsId = _host.selectedWorkspaceId;
    if (selectedWsId != null && !nextById.containsKey(selectedWsId)) {
      _host.selectedWorkspaceId = null;
      // If the active workspace disappeared on a workspace-capable backend
      // (e.g. archived externally on desktop), clear any dangling thread inside it.
      if (dir.supported && _host.selectedThreadId != null) {
        final activeTid = _host.selectedThreadId!;
        final activeWsId = activeThread?.workspaceId;
        if (activeWsId == selectedWsId ||
            previousWsIds.contains(selectedWsId)) {
          _host.bumpSelectEpoch();
          _host.selectedThreadId = null;
          _onDanglingSelectedThreadRemoved(activeTid);
        }
      }
    }
    if (notify) {
      _host.scheduleCacheSave();
      _host.safeNotify();
    }
  }

  void upsertWorkspaceLocal(WorkspaceDescriptor ws) {
    final next = <WorkspaceDescriptor>[
      ws,
      ...workspaces.where((w) => w.workspaceId != ws.workspaceId),
    ]..sort((a, b) {
        final pinA = a.pinned ? 1 : 0;
        final pinB = b.pinned ? 1 : 0;
        if (pinA != pinB) return pinB.compareTo(pinA);
        final updA = a.updatedAt ?? a.createdAt ?? 0;
        final updB = b.updatedAt ?? b.createdAt ?? 0;
        if (updA != updB) return updB.compareTo(updA);
        return a.title.toLowerCase().compareTo(b.title.toLowerCase());
      });
    workspaces = List.unmodifiable(next);

    final pid = ws.projectId?.trim();
    if (pid != null &&
        pid.isNotEmpty &&
        !projects.any((p) => p.projectId == pid)) {
      final pname = (ws.projectName?.trim().isNotEmpty == true)
          ? ws.projectName!.trim()
          : workspaceLabelForCwd(ws.cwd, fallback: pid);
      final nextProjects = <ProjectDescriptor>[
        ...projects,
        ProjectDescriptor(projectId: pid, name: pname, rootPath: ws.cwd),
      ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      projects = List.unmodifiable(nextProjects);
    }
  }

  void upsertThread(ThreadSummary summary) {
    _inFlightRefreshLiveDeletes?.remove(summary.threadId);
    _inFlightRefreshLiveUpdates?[summary.threadId] = summary;
    final next = <ThreadSummary>[
      summary,
      ...threads.where((t) => t.threadId != summary.threadId),
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    threads = next;
  }

  void resetAll({bool clearEngines = true}) {
    threads = const [];
    rawWorkspaceHierarchySupported = false;
    projects = const [];
    workspaces = const [];
    if (clearEngines) {
      _availableEngines = const [];
      _defaultEngineId = null;
    }
    _backendCapabilities = null;
    _capabilitiesEpoch += 1;
    _capabilitiesRefreshInFlight = false;
    _capabilitiesRefreshPending = false;
    capabilitiesPendingInitialSync = false;
  }
}
