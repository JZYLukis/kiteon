import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../demo/demo_client.dart';
import '../notify/notification_service.dart';
import 'draft_store.dart';
import 'host_store.dart';
import 'local_cache.dart';
import 'network_monitor.dart';
import 'read_state_store.dart';
import 'send_queue_store.dart';
import 'session_completion_tracker.dart';
import 'session_connect_sync.dart';
import 'session_directory_state.dart';
import 'session_prompt_coordinator.dart';
import 'session_timeline_store.dart';
import 'session_transport_coordinator.dart';
import 'session_types.dart';
import 'session_workspace_coordinator.dart';

export 'session_types.dart'
    show KiteonClientFactory, ActiveTransportKind, ThreadCompletionAlert;

class SessionController extends ChangeNotifier {
  SessionController({
    required HostStore hostStore,
    KiteonClientFactory? clientFactory,
    LocalCache? localCache,
    DraftStore? draftStore,
    SendQueueStore? sendQueueStore,
    ThreadReadStore? readStateStore,
    NotificationService? notificationService,
    NetworkMonitor? networkMonitor,
    bool Function()? isAutoDrainEnabled,
    List<Duration>? autoReconnectDelays,
    Duration lanHeadStart = const Duration(milliseconds: 150),
    Duration networkProbeTimeout = const Duration(seconds: 2),
    Duration streamNotifyThrottle = Duration.zero,
    Duration storageLoadTimeout = const Duration(seconds: 6),
  })  : _hostStore = hostStore,
        _localCache = localCache,
        _draftStore = draftStore,
        _streamNotifyThrottle = streamNotifyThrottle,
        _storageLoadTimeout = storageLoadTimeout {
    final runtimeHost = _SessionRuntimeHostAdapter(this);
    _transport = SessionTransportCoordinator(
      host: runtimeHost,
      clientFactory: clientFactory ?? KiteonClient.new,
      networkMonitor: networkMonitor,
      lanHeadStart: lanHeadStart,
      networkProbeTimeout: networkProbeTimeout,
      autoReconnectDelays: autoReconnectDelays ??
          const [
            Duration(seconds: 2),
            Duration(seconds: 4),
            Duration(seconds: 8),
            Duration(seconds: 15),
            Duration(seconds: 30),
          ],
    );
    _completions = SessionCompletionTracker(
      host: runtimeHost,
      readStateStore: readStateStore,
      notificationService: notificationService,
      onReadStateChanged: _onReadStateStoreChanged,
    );
    _directory = SessionDirectoryState(
      host: runtimeHost,
      onDanglingSelectedThreadRemoved: (tid) {
        _timelines.removeDanglingSubscription(tid, _client);
      },
    );
    _timelines = SessionTimelineStore(
      host: runtimeHost,
      localCache: _localCache,
      directory: _directory,
      completions: _completions,
      onUpsertThread: _upsertThread,
    );
    _prompts = SessionPromptCoordinator(
      host: runtimeHost,
      sendQueueStore: sendQueueStore,
      isAutoDrainEnabled: isAutoDrainEnabled,
      directory: _directory,
      completions: _completions,
      timelines: _timelines,
      onUpsertThread: _upsertThread,
    );
    _workspaceOps = SessionWorkspaceCoordinator(
      host: runtimeHost,
      draftStore: _draftStore,
      sendQueueStore: sendQueueStore,
      localCache: _localCache,
      directory: _directory,
      completions: _completions,
      timelines: _timelines,
      onUpsertThread: _upsertThread,
    );
    _connectSync = SessionConnectSync(
      host: runtimeHost,
      directory: _directory,
      completions: _completions,
      timelines: _timelines,
      prompts: _prompts,
      workspaceOps: _workspaceOps,
    );
  }

  final HostStore _hostStore;
  final LocalCache? _localCache;
  final DraftStore? _draftStore;
  final Duration _streamNotifyThrottle;
  final Duration _storageLoadTimeout;

  late final SessionTransportCoordinator _transport;
  late final SessionCompletionTracker _completions;
  late final SessionDirectoryState _directory;
  late final SessionTimelineStore _timelines;
  late final SessionPromptCoordinator _prompts;
  late final SessionWorkspaceCoordinator _workspaceOps;
  late final SessionConnectSync _connectSync;

  Timer? _streamNotifyTimer;
  final Stopwatch _streamNotifyClock = Stopwatch()..start();
  int? _lastStreamNotifyUs;
  bool _streamNotifyPending = false;
  int _savedHostsMutationVersion = 0;
  String? _connectingHostPub;
  InFlightConnectParams? _inFlightConnectParams;
  bool _allowAutoReconnect = false;
  bool _explicitlyDisconnected = false;
  bool _haltedByAuthError = false;
  ActiveTransportKind _activeTransport = ActiveTransportKind.none;

  DeviceIdentityRecord? _deviceIdentity;
  Future<DeviceIdentityRecord>? _identityFuture;
  List<HostProfile> _savedHosts = const [];
  HostProfile? _activeHost;
  KiteonClient? _client;
  final List<StreamSubscription<dynamic>> _subs = [];

  KiteonConnectionState _connectionState = KiteonConnectionState.disconnected;
  String? _lastError;
  bool _busy = false;
  bool _disposed = false;
  bool _initialized = false;
  bool _isDemoMode = false;
  int _connectEpoch = 0;
  int _selectEpoch = 0;
  int _threadDeleteEpoch = 0;
  String? _selectedWorkspaceId;
  String? _selectedThreadId;
  UsageReportSnapshot? _usageSnapshot;
  bool _loadingUsage = false;
  int _usageEpoch = 0;

  List<HostProfile> get savedHosts => _savedHosts;
  HostProfile? get activeHost => _activeHost;
  String? get activeHostKey => _isDemoMode
      ? 'demo'
      : (_activeHost?.daemonIdentityPub ??
          (_savedHosts.isNotEmpty
              ? _savedHosts.first.daemonIdentityPub
              : null));
  DraftStore? get draftStore => _draftStore;
  SendQueueStore? get sendQueueStore => _prompts.sendQueueStore;
  ThreadReadStore get readStateStore => _completions.readStateStore;
  Stream<ThreadCompletionAlert> get completionAlerts =>
      _completions.completionAlerts;
  KiteonConnectionState get connectionState => _connectionState;
  ActiveTransportKind get activeTransport => _activeTransport;
  bool get isConnected => _connectionState == KiteonConnectionState.connected;
  bool get isBusy => _busy;
  bool get isSwitchingEngine => _prompts.isSwitchingEngine;
  bool get isAutoReconnecting => _transport.isAutoReconnecting;
  int get autoReconnectAttempt => _transport.autoReconnectAttempt;
  int get maxAutoReconnectAttempts => _transport.maxAutoReconnectAttempts;

  /// Whether resuming the app from background should automatically reconnect.
  /// Returns `false` after an explicit user disconnect or a non-recoverable
  /// auth/MITM/protocol error so returning to foreground never surprises the user.
  bool get canResumeReconnect =>
      !_isDemoMode &&
      !isConnected &&
      !_busy &&
      _activeHost != null &&
      !_explicitlyDisconnected &&
      !_haltedByAuthError;
  bool get isInitialized => _initialized;
  bool get isDemoMode => _isDemoMode;

  /// Root navigation predicate: land directly on Task Home whenever at least
  /// one paired host exists, a session is connected, or Demo Mode is active.
  bool get shouldShowTaskHome =>
      _isDemoMode || _savedHosts.isNotEmpty || isConnected;

  String? get lastError => _lastError;
  List<ThreadSummary> get threads => _directory.threads;
  BackendCapabilitiesSnapshot? get backendCapabilities =>
      _directory.backendCapabilities;
  bool get isMultiConnector => _directory.isMultiConnector;
  List<ConnectorCapabilitySummary> get mountedConnectors =>
      _directory.mountedConnectors;

  ConnectorCapabilitySummary? connectorForThread(ThreadSummary? thread) =>
      _directory.connectorForThread(thread);

  List<EngineDescriptor> enginesForThread(ThreadSummary? thread) =>
      _directory.enginesForThread(thread);

  bool get workspaceHierarchySupported =>
      _directory.workspaceHierarchySupported;

  EngineDescriptor? engineById(String? engineId) =>
      _directory.engineById(engineId);

  bool supportsImageAttachmentsFor(ThreadSummary? thread) =>
      _directory.supportsImageAttachmentsFor(thread);

  bool supportsCrossEngineHandoffFor(ThreadSummary? thread) =>
      _directory.supportsCrossEngineHandoffFor(thread);

  bool supportsRuntimeControlsFor(ThreadSummary? thread) =>
      _directory.supportsRuntimeControlsFor(thread);

  bool supportsCommandsAndContextFor(ThreadSummary? thread) =>
      _directory.supportsCommandsAndContextFor(thread);

  bool supportsHistoryPaginationFor(ThreadSummary? thread) =>
      _directory.supportsHistoryPaginationFor(thread);

  bool usesArchiveDeleteSemanticsFor(ThreadSummary? thread) =>
      _directory.usesArchiveDeleteSemanticsFor(thread);

  bool get supportsImageAttachments =>
      supportsImageAttachmentsFor(activeThread);
  bool get supportsCrossEngineHandoff =>
      supportsCrossEngineHandoffFor(activeThread);
  bool get supportsRuntimeControls => supportsRuntimeControlsFor(activeThread);
  bool get supportsCommandsAndContext =>
      supportsCommandsAndContextFor(activeThread);
  bool get supportsHistoryPagination =>
      supportsHistoryPaginationFor(activeThread);
  bool get usesArchiveDeleteSemantics =>
      usesArchiveDeleteSemanticsFor(activeThread);

  List<ProjectDescriptor> get projects => _directory.projects;
  List<WorkspaceDescriptor> get workspaces => _directory.workspaces;
  String? get selectedWorkspaceId => _selectedWorkspaceId;
  bool get hasOpenConversationOrWorkspace =>
      _selectedThreadId != null || _selectedWorkspaceId != null;
  List<EngineDescriptor> get availableEngines => _directory.availableEngines;
  String? get defaultEngineId => _directory.defaultEngineId;
  UsageReportSnapshot? get usageSnapshot => _usageSnapshot;
  bool get isLoadingUsage => _loadingUsage;
  String? get selectedThreadId => _selectedThreadId;
  Set<String> get pinnedPaneThreadIds => _timelines.pinnedPaneThreadIds;
  bool isThreadSubscribed(String threadId) =>
      _timelines.isThreadSubscribed(threadId);
  bool isThreadLoading(String threadId) => _timelines.isThreadLoading(threadId);
  bool isLoadingOlderHistory(String threadId) =>
      _timelines.isLoadingOlderHistory(threadId);
  bool get isActiveThreadLoading => _timelines.isActiveThreadLoading;

  WorkspaceDescriptor? get activeWorkspace => _directory.activeWorkspace;

  /// Returns all threads belonging to [workspaceId], ordered by urgency
  /// (`waiting_permission` -> `running` -> unread completed -> most recently updated -> `threadId`).
  List<ThreadSummary> threadsForWorkspace(String workspaceId) =>
      _directory.threadsForWorkspace(workspaceId, () => unreadThreadIds);

  /// Returns all sibling tabs in the currently active workspace (or empty list
  /// when not inside a known active workspace).
  List<ThreadSummary> get activeWorkspaceThreads {
    final ws = activeWorkspace;
    if (ws == null) return const [];
    return threadsForWorkspace(ws.workspaceId);
  }

  /// Deduplicated, most-recently-used non-empty workspace paths across loaded
  /// threads (capped at 8) for 1-tap selection in the New Thread dialog.
  List<String> get recentWorkspaces => _directory.recentWorkspaces;

  ThreadTimelineState? get activeTimeline => _timelines.activeTimeline;

  ThreadTimelineState? timelineFor(String threadId) =>
      _timelines.timelineFor(threadId);

  ThreadSummary? threadById(String threadId) => _directory.threadById(threadId);

  ThreadSummary? get activeThread => _directory.activeThread;

  String? get _effectiveReadHostKey =>
      _isDemoMode ? 'demo' : _activeHost?.daemonIdentityPub;

  bool get isContentVisible => _completions.isContentVisible;

  bool isThreadUnread(String threadId) =>
      _completions.isThreadUnread(_directory.threads, threadId);

  Set<String> get unreadThreadIds =>
      _completions.unreadThreadIds(_directory.threads);

  int get totalUnreadCount => unreadThreadIds.length;

  bool isThreadCompletedDisplay(ThreadSummary thread) =>
      _completions.isThreadCompletedDisplay(
        thread,
        _timelines.timelineFor(thread.threadId),
      );

  String displayStatusForThread(ThreadSummary thread) =>
      _completions.displayStatusForThread(
        _directory.threads,
        thread,
        _timelines.timelineFor(thread.threadId),
      );

  void markThreadRead(String threadId) => _completions.markThreadRead(threadId);

  void markAllThreadsRead() => _completions.markAllThreadsRead();

  void _onReadStateStoreChanged() {
    _safeNotify();
  }

  void _safeNotify() {
    if (_disposed) return;
    _streamNotifyTimer?.cancel();
    _streamNotifyTimer = null;
    _streamNotifyPending = false;
    _lastStreamNotifyUs = null;
    notifyListeners();
  }

  void _scheduleStreamNotify() {
    if (_disposed) return;
    if (_streamNotifyThrottle <= Duration.zero) {
      _safeNotify();
      return;
    }
    final nowUs = _streamNotifyClock.elapsedMicroseconds;
    final lastUs = _lastStreamNotifyUs;
    final throttleUs = _streamNotifyThrottle.inMicroseconds;
    if (lastUs == null || (nowUs - lastUs) >= throttleUs) {
      _streamNotifyTimer?.cancel();
      _streamNotifyTimer = null;
      _streamNotifyPending = false;
      _lastStreamNotifyUs = nowUs;
      notifyListeners();
      return;
    }
    _streamNotifyPending = true;
    if (_streamNotifyTimer?.isActive ?? false) return;
    final remainingUs = (throttleUs - (nowUs - lastUs)).clamp(1, throttleUs);
    _streamNotifyTimer = Timer(
      Duration(microseconds: remainingUs),
      () {
        _streamNotifyTimer = null;
        if (!_disposed && _streamNotifyPending) {
          _streamNotifyPending = false;
          _lastStreamNotifyUs = _streamNotifyClock.elapsedMicroseconds;
          notifyListeners();
        }
      },
    );
  }

  void setContentLocked(bool locked) => _completions.setContentLocked(locked);

  void setForegrounded(bool foregrounded) {
    _completions.setForegrounded(
      foregrounded,
      onBackgrounded: () =>
          _transport.cancelAutoReconnect(resetAttempts: false),
    );
  }

  Future<bool> _runAutoReconnect() async {
    final host = _activeHost;
    if (_disposed || _isDemoMode || host == null) return false;
    return _connectInternal(
      url: host.url,
      relayUrl: host.relayUrl,
      daemonIdentityPub: host.daemonIdentityPub,
      fallbackName: host.daemonName,
      isAutoReconnect: true,
    );
  }

  /// Records the current OS transport when entering background so a silent
  /// Doze-mode switch can still be detected on resume.
  void recordKnownNetworkTransport(NetworkTransportType? transport) =>
      _transport.recordKnownNetworkTransport(transport);

  /// Refreshes cached OS transport state when resuming from background so a
  /// background cellular -> Wi-Fi (or Wi-Fi A -> Wi-Fi B) transition clears
  /// stale Relay preference before reconnecting. Returns `true` when the
  /// transport visibly changed from a previously known transport.
  bool syncNetworkTransportOnResume(
    NetworkTransportType? transport, {
    bool networkChangedWhileBackgrounded = false,
  }) =>
      _transport.syncNetworkTransportOnResume(
        transport,
        networkChangedWhileBackgrounded: networkChangedWhileBackgrounded,
      );

  /// Handles an OS network connectivity transition (e.g. Wi-Fi <-> cellular)
  /// while foregrounded.
  Future<void> handleNetworkChanged({NetworkTransportType? transport}) =>
      _transport.handleNetworkChanged(transport: transport);

  void clearError() {
    if (_lastError == null) return;
    _lastError = null;
    _safeNotify();
  }

  Future<DeviceIdentityRecord> _ensureIdentity() {
    final cached = _deviceIdentity;
    if (cached != null) return Future<DeviceIdentityRecord>.value(cached);
    final inflight = _identityFuture;
    if (inflight != null) return inflight;
    final future = _hostStore.loadOrCreateIdentity().then((id) {
      _deviceIdentity = id;
      _identityFuture = null;
      return id;
    }, onError: (Object err, StackTrace st) {
      _identityFuture = null;
      Error.throwWithStackTrace(err, st);
    });
    _identityFuture = future;
    return future;
  }

  Future<void> initialize({bool autoConnect = false}) async {
    try {
      // Kick off all local disk & secure-storage reads in parallel; await
      // `hostsFuture` after `Future.wait` so concurrent `pairAndConnect()`
      // awaiting `_ensureIdentity()` still gets its microtask turn cleanly.
      final hostsVersionAtStart = _savedHostsMutationVersion;
      final hostsFuture =
          _hostStore.loadHosts().timeout(_storageLoadTimeout);
      // Pre-attach an error absorber so if another parallel Future rejects first,
      // hostsFuture never leaks as an unhandled async error before being awaited.
      unawaited(hostsFuture.then<void>((_) {}, onError: (Object _) {}));
      // Sweep stale cache temp files in the background so cold boot and autoConnect
      // never wait on directory listing I/O.
      if (_localCache != null) {
        unawaited(_localCache.init().catchError((Object _) {}));
      }
      final sendQueue = _prompts.sendQueueStore;
      await Future.wait<void>([
        if (_draftStore != null)
          _draftStore.load().timeout(_storageLoadTimeout),
        if (sendQueue != null) sendQueue.load().timeout(_storageLoadTimeout),
        _completions.loadStore(_storageLoadTimeout),
        _ensureIdentity().timeout(_storageLoadTimeout).then<void>((_) {}),
      ]);
      if (_disposed) return;
      final loadedHosts = await hostsFuture;
      if (_disposed) return;
      if (_savedHostsMutationVersion == hostsVersionAtStart) {
        _savedHosts = loadedHosts;
      }
      if (!_disposed &&
          _savedHosts.isNotEmpty &&
          !_isDemoMode &&
          !isConnected &&
          _directory.threads.isEmpty &&
          _connectEpoch == 0) {
        await _hydrateCachedHost(_savedHosts.first);
      }
    } catch (err) {
      if (_disposed) return;
      _lastError = err.toString();
    } finally {
      if (!_disposed) {
        _initialized = true;
        _safeNotify();
      }
    }

    // Only auto-connect if no explicit connect/demo operation started while loading
    if (autoConnect &&
        _connectEpoch == 0 &&
        !_busy &&
        !_disposed &&
        !_isDemoMode &&
        !isConnected &&
        _savedHosts.isNotEmpty) {
      unawaited(connectSavedHost(_savedHosts.first));
    }
  }

  Future<void> _hydrateCachedHost(HostProfile host) async {
    final cache = _localCache;
    if (cache == null) return;
    // Load only the lightweight host directory index on cold launch so Task Home
    // paints and autoConnect starts immediately; individual thread timelines load
    // lazily on demand from their per-thread files.
    final snap = await cache.loadHostSnapshot(
      host.daemonIdentityPub,
      loadTimelines: false,
    );
    if (_disposed ||
        snap == null ||
        _isDemoMode ||
        isConnected ||
        _connectEpoch != 0) {
      return;
    }
    _activeHost = host;
    _directory.threads = snap.threads;
    _completions.setPreCloseActiveThreadIds(snap.sanitizedActiveThreadIds);
    _completions.reconcileThreadsForCompletions(
      _directory.threads,
      detectCompletions: false,
      isThreadSubscribed: _timelines.isThreadSubscribed,
      pinnedPaneThreadIds: _timelines.pinnedPaneThreadIdsView,
    );
    _directory.rawWorkspaceHierarchySupported =
        snap.workspaceHierarchySupported;
    _directory.projects = snap.projects;
    _directory.workspaces = snap.workspaces;
    _timelines.hydrateCachedTimelines(snap.timelines);
  }

  void _scheduleCacheSave({String? dirtyThreadId, bool streaming = false}) {
    if (_disposed || _isDemoMode) return;
    final hostKey = _activeHost?.daemonIdentityPub;
    if (hostKey == null || hostKey.isEmpty) return;
    _localCache?.scheduleSave(
      hostKey: hostKey,
      threads: _directory.threads,
      timelines: _timelines.timelines,
      workspaceHierarchySupported: _directory.rawWorkspaceHierarchySupported,
      projects: _directory.projects,
      workspaces: _directory.workspaces,
      dirtyThreadIds:
          dirtyThreadId != null ? {dirtyThreadId} : const <String>{},
      preserveOfflineConnectorIds: _directory.offlineConnectorIds(),
      allowPrune: !_directory.capabilitiesPendingInitialSync,
      debounceOverride:
          streaming ? const Duration(milliseconds: 1500) : null,
    );
  }

  /// Launches offline Demo Mode using an ephemeral in-memory identity without
  /// reading or modifying secure storage (always works even if keychain fails).
  Future<bool> enterDemoMode() async {
    if (_disposed) return false;
    final epoch = ++_connectEpoch;
    _transport.abortActiveRace();
    _selectEpoch += 1;
    _allowAutoReconnect = false;
    _transport.cancelAutoReconnect();
    _busy = true;
    _lastError = null;
    _detachCurrentClient();
    _resetHostWorkspaceState();
    _isDemoMode = true;
    _activeTransport = ActiveTransportKind.demo;
    _safeNotify();
    await _purgeDemoEphemeralState();
    if (_disposed || epoch != _connectEpoch) return false;

    KiteonClient? client;
    try {
      final ephemeralPub = Uint8List(kiteonKeyBytes);
      final ephemeralPriv = Uint8List(kiteonKeyBytes);
      client = DemoKiteonClient(
        KiteonClientOptions(
          url: 'ws://127.0.0.1:0/demo',
          clientId: 'demo_mobile_local',
          clientLabel: 'Kiteon Mobile Demo',
          clientIdentity:
              RawKeyPair(publicKey: ephemeralPub, privateKey: ephemeralPriv),
          pinnedDaemonIdentityPub: toBase64Url(ephemeralPub),
        ),
      );
      _client = client;
      _attachClientStreams(client, epoch);

      final ready = await client.connect();
      if (_disposed || epoch != _connectEpoch) {
        unawaited(client.dispose().catchError((Object _) {}));
        return false;
      }

      _activeHost = HostProfile(
        daemonId: ready.daemonId,
        daemonName: ready.daemonName,
        url: 'offline://demo',
        daemonIdentityPub: 'demo',
        addedAt: DateTime.now().millisecondsSinceEpoch,
      );
      _connectionState = KiteonConnectionState.connected;
      _directory.threads = await client.listThreads();
      if (_disposed || epoch != _connectEpoch) return false;
      _completions.reconcileThreadsForCompletions(
        _directory.threads,
        detectCompletions: false,
        isThreadSubscribed: _timelines.isThreadSubscribed,
        pinnedPaneThreadIds: _timelines.pinnedPaneThreadIdsView,
      );
      await Future.wait<void>([
        _directory.refreshEnginesBestEffort(client, epoch),
        _directory.refreshCapabilitiesBestEffort(client, epoch),
      ]);
      if (_disposed || epoch != _connectEpoch) return false;

      _busy = false;
      _scheduleCacheSave();
      _safeNotify();
      final activeTid = _selectedThreadId;
      if (activeTid != null) {
        unawaited(_prompts.maybeDrainQueue(activeTid));
      }
      return true;
    } catch (err) {
      if (client != null && !identical(_client, client)) {
        unawaited(client.dispose().catchError((Object _) {}));
      }
      if (_disposed || epoch != _connectEpoch) return false;
      _isDemoMode = false;
      _activeTransport = ActiveTransportKind.none;
      _lastError = err.toString();
      _connectionState = KiteonConnectionState.error;
      _busy = false;
      _detachCurrentClient();
      _safeNotify();
      return false;
    }
  }

  Future<void> _purgeDemoEphemeralState() async {
    await _draftStore?.removeHost('demo');
    await _prompts.sendQueueStore?.removeHost('demo');
    await _completions.removeHost('demo');
  }

  Future<void> exitDemoMode() async {
    if (!_isDemoMode) return;
    _connectEpoch += 1;
    _transport.abortActiveRace();
    _inFlightConnectParams = null;
    _selectEpoch += 1;
    _allowAutoReconnect = false;
    _transport.cancelAutoReconnect();
    _isDemoMode = false;
    _activeTransport = ActiveTransportKind.none;
    _lastError = null;
    _busy = false;
    _detachCurrentClient();
    _resetHostWorkspaceState();
    _connectionState = KiteonConnectionState.disconnected;
    await _purgeDemoEphemeralState();
    _safeNotify();
  }

  Future<bool> pairAndConnect(String rawPairingUri) async {
    _lastError = null;
    final PairingUriData parsed;
    try {
      parsed = parsePairingUri(rawPairingUri);
    } catch (err) {
      _lastError = err.toString();
      _safeNotify();
      return false;
    }

    return _connectInternal(
      url: parsed.url,
      relayUrl: parsed.relayUrl,
      daemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
      fallbackName: parsed.daemonName,
    );
  }

  Future<bool> connectSavedHost(HostProfile host) async {
    _lastError = null;
    if (!_isDemoMode &&
        _activeHost?.daemonIdentityPub != host.daemonIdentityPub) {
      _resetHostWorkspaceState();
      _activeHost = host;
    }
    return _connectInternal(
      url: host.url,
      relayUrl: host.relayUrl,
      daemonIdentityPub: host.daemonIdentityPub,
      fallbackName: host.daemonName,
    );
  }

  Future<bool> reconnectAndSync() async {
    if (_isDemoMode) {
      return _reconnectDemoPreservingState();
    }
    final host = _activeHost;
    if (host == null) return false;
    return connectSavedHost(host);
  }

  /// Reconnects the existing [DemoKiteonClient] in-place so user-created demo
  /// threads, sent messages, approvals, and `afterSeq` sync state are preserved.
  Future<bool> _reconnectDemoPreservingState() async {
    final client = _client;
    if (_disposed || !_isDemoMode || client == null) return false;
    final epoch = _connectEpoch;
    _busy = true;
    _lastError = null;
    _safeNotify();
    try {
      final synced = await _connectSync.runDemoReconnectSync(
        client: client,
        epoch: epoch,
        onConnectionState: (state) => _connectionState = state,
      );
      if (!synced) return false;
      _busy = false;
      _scheduleCacheSave();
      _safeNotify();
      _connectSync.drainActiveAndPinnedQueues();
      return true;
    } catch (err) {
      if (_disposed || epoch != _connectEpoch) return false;
      _lastError = err.toString();
      _busy = false;
      _safeNotify();
      return false;
    }
  }

  void _resetHostWorkspaceState() {
    _activeHost = null;
    _directory.resetAll(clearEngines: true);
    _selectedWorkspaceId = null;
    _prompts.resetForHostSwitch();
    _selectedThreadId = null;
    _timelines.resetAll();
    _completions.resetWorkspaceTracking();
    _usageSnapshot = null;
    _loadingUsage = false;
    _usageEpoch += 1;
  }

  /// Queries live subscription & host session usage from the connected backend
  /// (`get_usage` RPC). Degrades cleanly to `null` if offline or if an older
  /// daemon does not yet implement `get_usage`.
  Future<UsageReportSnapshot?> fetchUsage({bool forceRefresh = false}) async {
    final client = _client;
    if (_disposed || client == null || !client.isConnected) return null;
    final epoch = ++_usageEpoch;
    final connectEpoch = _connectEpoch;
    _loadingUsage = true;
    _safeNotify();
    try {
      final snap = await client.getUsage(forceRefresh: forceRefresh);
      if (_disposed ||
          epoch != _usageEpoch ||
          connectEpoch != _connectEpoch ||
          !identical(_client, client)) {
        return null;
      }
      _usageSnapshot = snap;
      return snap;
    } catch (_) {
      return null;
    } finally {
      if (!_disposed && epoch == _usageEpoch) {
        _loadingUsage = false;
        _safeNotify();
      }
    }
  }

  void _attachClientStreams(KiteonClient client, int epoch) {
    _subs.addAll([
      client.connectionStates.listen((state) {
        if (_disposed || epoch != _connectEpoch) return;
        final wasConnected =
            _connectionState == KiteonConnectionState.connected;
        _connectionState = state;
        if (state == KiteonConnectionState.disconnected ||
            state == KiteonConnectionState.error) {
          if (!_isDemoMode) {
            _activeTransport = ActiveTransportKind.none;
          }
        }
        _safeNotify();
        if (wasConnected &&
            !_isDemoMode &&
            (state == KiteonConnectionState.disconnected ||
                state == KiteonConnectionState.error)) {
          _transport.scheduleAutoReconnectIfEligible();
        }
      }),
      client.events.listen((ev) {
        if (_disposed || epoch != _connectEpoch) return;
        _timelines.handleLiveEvent(ev);
      }),
      client.syncBatches.listen((batch) {
        if (_disposed || epoch != _connectEpoch) return;
        _timelines.applySyncBatchOnce(batch);
      }),
      client.threadUpdates.listen((thread) {
        if (_disposed || epoch != _connectEpoch) return;
        _workspaceOps.handleThreadUpdated(thread);
      }),
      client.threadDeletes.listen((threadId) {
        if (_disposed || epoch != _connectEpoch) return;
        _workspaceOps.handleThreadDeleted(threadId);
      }),
      client.engineUpdates.listen((catalog) {
        if (_disposed || epoch != _connectEpoch) return;
        _directory.applyEngineCatalog(catalog);
        _safeNotify();
        _directory.scheduleCapabilitiesRefresh(client, epoch);
      }),
      client.workspaceUpdates.listen((snapshot) {
        if (_disposed || epoch != _connectEpoch) return;
        _directory.applyWorkspaceDirectory(snapshot, notify: true);
        _directory.scheduleCapabilitiesRefresh(client, epoch);
      }),
    ]);
  }

  Future<bool> _connectInternal({
    required String url,
    String? relayUrl,
    required String daemonIdentityPub,
    String? pairingToken,
    String? fallbackName,
    bool isAutoReconnect = false,
  }) async {
    if (_disposed) return false;
    final epoch = ++_connectEpoch;
    _transport.abortActiveRace();
    if (isAutoReconnect) {
      _transport.cancelAutoReconnect(resetAttempts: false);
    } else {
      _transport.cancelAutoReconnect(resetAttempts: true);
      _explicitlyDisconnected = false;
      _haltedByAuthError = false;
      if (_activeHost?.daemonIdentityPub == daemonIdentityPub) {
        _allowAutoReconnect = true;
      }
    }
    final fromDemo = _isDemoMode;
    final isHostSwitch = _activeHost?.daemonIdentityPub != daemonIdentityPub;
    _connectingHostPub = daemonIdentityPub;
    _inFlightConnectParams = InFlightConnectParams(
      url: url,
      relayUrl: relayUrl,
      daemonIdentityPub: daemonIdentityPub,
      pairingToken: pairingToken,
      fallbackName: fallbackName,
      isAutoReconnect: isAutoReconnect,
    );

    // When pairing from Demo Mode, keep Demo Mode intact until connect()
    // succeeds so a typo/unreachable host never kicks the user out of Demo Mode.
    if (!fromDemo) {
      if (isHostSwitch) {
        _resetHostWorkspaceState();
      }
      _detachCurrentClient();
      _activeTransport = ActiveTransportKind.none;
      _connectionState = KiteonConnectionState.connecting;
    }

    _busy = true;
    _lastError = null;
    _safeNotify();

    KiteonClient? client;
    try {
      final identity = await _ensureIdentity();
      if (_disposed || epoch != _connectEpoch) return false;

      final existingSaved = _savedHosts
          .where((h) => h.daemonIdentityPub == daemonIdentityPub)
          .firstOrNull;
      final cleanRelayInput = relayUrl?.trim();
      final effectiveRelayUrl =
          (cleanRelayInput != null && cleanRelayInput.isNotEmpty)
              ? cleanRelayInput
              : (pairingToken != null ? existingSaved?.relayUrl : null);

      // Pipeline initial directory RPCs (and active thread resync when
      // reconnecting to the same host) right behind client_auth to eliminate
      // a full post-handshake RTT.
      final bootstrapOptions = _connectSync.buildBootstrapOptions(
        fromDemo: fromDemo,
        isHostSwitch: isHostSwitch,
      );

      final raceResult = await _transport.connectWithRacing(
        identity: identity,
        lanUrl: url,
        relayUrl: effectiveRelayUrl,
        daemonIdentityPub: daemonIdentityPub,
        pairingToken: pairingToken,
        epoch: epoch,
        bootstrap: bootstrapOptions,
      );
      client = raceResult.client;
      final ready = raceResult.ready;

      if (_disposed || epoch != _connectEpoch) {
        unawaited(client.dispose().catchError((Object _) {}));
        return false;
      }

      // Re-read the latest saved host entry AFTER handshake in case updateSavedHost
      // renamed the host while connectWithRacing was in flight. Persist the host
      // BEFORE tearing down Demo Mode or exposing _client so a mid-saveHost
      // selectThread() or saveHost failure cannot race with bootstrap setup.
      final resolved = _connectSync.resolveHostProfile(
        savedHosts: _savedHosts,
        existingSaved: existingSaved,
        ready: ready,
        url: url,
        effectiveRelayUrl: effectiveRelayUrl,
        daemonIdentityPub: daemonIdentityPub,
        fallbackName: fallbackName,
      );
      final profile = resolved.profile;
      if (!resolved.alreadyFirstAndUnchanged) {
        _savedHostsMutationVersion += 1;
        _savedHosts = await _hostStore.saveHost(profile);
      }
      if (_disposed || epoch != _connectEpoch) {
        unawaited(client.dispose().catchError((Object _) {}));
        return false;
      }
      if (!client.isConnected) {
        unawaited(client.dispose().catchError((Object _) {}));
        throw KiteonClientException('Connection closed during setup',
            code: 'DISCONNECTED');
      }

      if (fromDemo) {
        _detachCurrentClient();
        _resetHostWorkspaceState();
        _isDemoMode = false;
      }
      _activeHost = profile;
      _client = client;
      final syncSelectEpoch = _selectEpoch;
      final preSelected = _selectedThreadId;
      _attachClientStreams(client, epoch);
      _activeTransport = raceResult.transport;
      _transport.recordWinningTransport(daemonIdentityPub, raceResult.transport);

      _connectionState = KiteonConnectionState.connected;
      // Arm auto-reconnect as soon as E2EE handshake succeeds so a mid-sync
      // socket drop during listThreads/subscribeThread still recovers cleanly.
      _allowAutoReconnect = true;
      _transport.resetAutoReconnectAttempt();
      _haltedByAuthError = false;
      // Notify immediately so UI transitions out of "Establishing E2EE..." before RPCs finish.
      _safeNotify();

      final synced = await _connectSync.runPostConnectSync(
        client: client,
        epoch: epoch,
        syncSelectEpoch: syncSelectEpoch,
        preSelected: preSelected,
        isHostSwitch: isHostSwitch,
      );
      if (!synced) return false;

      if (_connectingHostPub == daemonIdentityPub) _connectingHostPub = null;
      if (epoch == _connectEpoch) _inFlightConnectParams = null;
      _busy = false;
      _scheduleCacheSave();
      _safeNotify();
      _connectSync.drainActiveAndPinnedQueues();
      _transport.flushPendingNetworkChange();
      return true;
    } catch (err) {
      if (_connectingHostPub == daemonIdentityPub) _connectingHostPub = null;
      if (epoch == _connectEpoch) _inFlightConnectParams = null;
      if (client != null && !identical(_client, client)) {
        unawaited(client.dispose().catchError((Object _) {}));
      }
      if (_disposed || epoch != _connectEpoch) return false;
      final actualErr = err is RaceConnectException ? err.cause : err;
      final errTransport =
          err is RaceConnectException ? err.transport : null;
      _lastError = actualErr.toString();
      _busy = false;
      final nonRecoverable =
          isNonRecoverableConnectError(actualErr, transport: errTransport);
      if (nonRecoverable) {
        _haltedByAuthError = true;
        _allowAutoReconnect = false;
        _transport.cancelAutoReconnect();
      }
      if (!_isDemoMode) {
        _connectionState = KiteonConnectionState.error;
        _activeTransport = ActiveTransportKind.none;
        _detachCurrentClient();
      }
      _safeNotify();
      if (!_isDemoMode && !nonRecoverable) {
        if (_transport.hasPendingNetworkChange) {
          _transport.flushPendingNetworkChange();
        } else {
          _transport.scheduleAutoReconnectIfEligible();
        }
      }
      return false;
    }
  }

  Future<void> removeSavedHost(String daemonIdentityPub) async {
    if (_disposed) return;
    final isConnectingTarget = _connectingHostPub == daemonIdentityPub;
    final isActiveTarget =
        !_isDemoMode && _activeHost?.daemonIdentityPub == daemonIdentityPub;
    if (isConnectingTarget || isActiveTarget) {
      _connectEpoch += 1;
      _transport.abortActiveRace();
      _connectingHostPub = null;
      _inFlightConnectParams = null;
      _busy = false;
      if (isActiveTarget) {
        _allowAutoReconnect = false;
        _transport.cancelAutoReconnect();
        _activeTransport = ActiveTransportKind.none;
        _detachCurrentClient();
        _resetHostWorkspaceState();
        _connectionState = KiteonConnectionState.disconnected;
      } else if (!_isDemoMode) {
        // Host switch had already cleared _activeHost and set connecting; reset cleanly.
        _activeTransport = ActiveTransportKind.none;
        _connectionState = KiteonConnectionState.disconnected;
      }
    }
    try {
      _savedHostsMutationVersion += 1;
      _transport.clearWinningTransportForHost(daemonIdentityPub);
      _savedHosts = await _hostStore.removeHost(daemonIdentityPub);
      await _localCache?.removeHost(daemonIdentityPub);
      await _draftStore?.removeHost(daemonIdentityPub);
      await _prompts.sendQueueStore?.removeHost(daemonIdentityPub);
      await _completions.removeHost(daemonIdentityPub);
    } catch (err) {
      if (_disposed) return;
      _lastError = err.toString();
    }
    _safeNotify();
  }

  /// Updates a saved host's display name, LAN WebSocket URL, and/or optional
  /// Blind Relay URL in place while preserving its pinned Ed25519 identity key
  /// and all local caches/drafts.
  Future<bool> updateSavedHost({
    required String daemonIdentityPub,
    required String daemonName,
    required String url,
    String? relayUrl,
  }) async {
    if (_disposed) return false;
    try {
      final isActive = _activeHost?.daemonIdentityPub == daemonIdentityPub;
      final previousUrl = isActive ? _activeHost?.url : null;
      final previousRelay = isActive ? _activeHost?.relayUrl : null;
      _savedHostsMutationVersion += 1;
      _transport.clearWinningTransportForHost(daemonIdentityPub);
      _savedHosts = await _hostStore.updateHost(
        daemonIdentityPub: daemonIdentityPub,
        daemonName: daemonName,
        url: url,
        relayUrl: relayUrl,
      );
      if (_disposed) return false;
      final updated = _savedHosts
          .where((h) => h.daemonIdentityPub == daemonIdentityPub)
          .firstOrNull;
      if (!_isDemoMode &&
          updated != null &&
          _activeHost?.daemonIdentityPub == daemonIdentityPub) {
        _activeHost = updated;
        _safeNotify();
        if (previousUrl != updated.url || previousRelay != updated.relayUrl) {
          unawaited(connectSavedHost(updated));
        }
      } else {
        _safeNotify();
      }
      return true;
    } catch (err) {
      if (_disposed) return false;
      _lastError = err.toString();
      _safeNotify();
      return false;
    }
  }

  /// Lightweight pull-to-refresh: refreshes thread & engine lists over the
  /// existing E2EE socket when connected, or reconnects & syncs when offline.
  Future<void> refreshThreads() => _workspaceOps.refreshThreads();

  /// Battery-friendly disconnect used after the mobile background grace window.
  /// Preserves active host, threads, selected thread, and timelines so returning
  /// to foreground immediately triggers lossless `reconnectAndSync()`.
  Future<void> disconnectForBackground() async {
    if (_disposed || _isDemoMode) return;
    _connectEpoch += 1;
    _transport.abortActiveRace();
    _transport.cancelAutoReconnect();
    _transport.clearPendingNetworkChange();
    _busy = false;
    _activeTransport = ActiveTransportKind.none;
    _detachCurrentClient();
    _connectionState = KiteonConnectionState.disconnected;
    await _localCache?.flushAll();
    await _draftStore?.flush();
    await _completions.flushStore();
    _safeNotify();
  }

  Future<void> disconnect() async {
    final disconnectEpoch = ++_connectEpoch;
    _transport.abortActiveRace();
    _inFlightConnectParams = null;
    _selectEpoch += 1;
    _explicitlyDisconnected = true;
    _allowAutoReconnect = false;
    _transport.cancelAutoReconnect();
    _transport.clearPendingNetworkChange();
    _lastError = null;
    _busy = false;
    _activeTransport = ActiveTransportKind.none;
    _detachCurrentClient();
    final wasDemo = _isDemoMode;
    if (wasDemo) {
      _isDemoMode = false;
      _resetHostWorkspaceState();
    } else {
      _directory.resetAll(clearEngines: false);
      _completions.resetWorkspaceTracking();
      _selectedWorkspaceId = null;
      _selectedThreadId = null;
      _timelines.resetAll();
      _usageSnapshot = null;
      _loadingUsage = false;
      _usageEpoch += 1;
    }
    _connectionState = KiteonConnectionState.disconnected;
    _safeNotify();
    if (wasDemo) {
      await _purgeDemoEphemeralState();
    } else {
      await _localCache?.flushAll();
      await _draftStore?.flush();
      await _completions.flushStore();
      if (_disposed || _connectEpoch != disconnectEpoch) return;
    }
  }

  Future<bool> renameThread(String threadId, String title) =>
      _workspaceOps.renameThread(threadId, title);

  Future<bool> deleteThread(String threadId) =>
      _workspaceOps.deleteThread(threadId);

  Future<bool> probeEngineModels({String? engineId, bool force = false}) =>
      _prompts.probeEngineModels(engineId: engineId, force: force);

  Future<bool> createThread(
    String cwd, {
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) =>
      _workspaceOps.createThread(
        cwd,
        engineId: engineId,
        modelId: modelId,
        title: title,
        workspaceId: workspaceId,
      );

  Future<WorkspaceDescriptor?> createWorkspace({
    required String kind,
    String? path,
    String? projectId,
    String? title,
    String? mode,
    String? branchName,
    String? baseBranch,
  }) =>
      _workspaceOps.createWorkspace(
        kind: kind,
        path: path,
        projectId: projectId,
        title: title,
        mode: mode,
        branchName: branchName,
        baseBranch: baseBranch,
      );

  Future<bool> renameWorkspace(String workspaceId, String title) =>
      _workspaceOps.renameWorkspace(workspaceId, title);

  Future<bool> archiveWorkspace(String workspaceId) =>
      _workspaceOps.archiveWorkspace(workspaceId);

  Future<bool> switchEngine(
    String targetEngineId, {
    String? modelId,
    bool includeHandoffContext = true,
    String? handoffNote,
  }) =>
      _prompts.switchEngine(
        targetEngineId,
        modelId: modelId,
        includeHandoffContext: includeHandoffContext,
        handoffNote: handoffNote,
      );

  Future<void> selectThread(String? threadId) =>
      _workspaceOps.selectThread(threadId);

  Future<void> selectWorkspace(String? workspaceId) =>
      _workspaceOps.selectWorkspace(workspaceId);

  Future<void> setPinnedPaneThreads(Iterable<String> threadIds) =>
      _timelines.setPinnedPaneThreads(threadIds);

  Future<bool> loadOlderHistory([String? threadId]) =>
      _timelines.loadOlderHistory(threadId);

  Future<bool> sendPrompt(
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? threadId,
  }) =>
      _prompts.sendPrompt(text, attachments: attachments, threadId: threadId);

  Future<QueuedPrompt?> enqueuePrompt(
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? threadId,
  }) =>
      _prompts.enqueuePrompt(
        text,
        attachments: attachments,
        threadId: threadId,
      );

  /// Manually triggers draining the next queued prompt when connected and idle.
  Future<void> triggerQueueDrain([String? threadId]) =>
      _prompts.triggerQueueDrain(threadId);

  Future<void> cancelTurn([String? threadId]) => _prompts.cancelTurn(threadId);

  Future<bool> replyPermission({
    required String requestId,
    required String outcome,
    String? optionId,
    Map<String, Object?>? answers,
    Map<String, Object?>? updatedInput,
    String? message,
    String? threadId,
  }) =>
      _prompts.replyPermission(
        requestId: requestId,
        outcome: outcome,
        optionId: optionId,
        answers: answers,
        updatedInput: updatedInput,
        message: message,
        threadId: threadId,
      );

  Future<void> setMode(String modeId, {String? threadId}) =>
      _prompts.setMode(modeId, threadId: threadId);

  Future<void> setConfigOption(
    String configId,
    String value, {
    String? threadId,
  }) =>
      _prompts.setConfigOption(configId, value, threadId: threadId);

  void _upsertThread(ThreadSummary summary) {
    _directory.upsertThread(summary);
    _completions.recordKnownThread(summary);
    _timelines.updateTitle(summary.threadId, summary.title);
    if (summary.threadId == _selectedThreadId) {
      final wsId = summary.workspaceId?.trim();
      if (wsId != null && wsId.isNotEmpty) {
        _selectedWorkspaceId = wsId;
      }
    }
  }

  /// Synchronously detaches active stream subscriptions and schedules disposal
  /// of the previous client so reconnect/disconnect never stalls on a dead socket.
  void _detachCurrentClient() {
    _transport.resetProbingFlag();
    _prompts.resetForDetach();
    _timelines.clearClientRuntimeState();
    final subs = List<StreamSubscription<dynamic>>.of(_subs);
    _subs.clear();
    for (final s in subs) {
      unawaited(s.cancel().catchError((Object _) {}));
    }
    final old = _client;
    _client = null;
    if (old != null) {
      unawaited(old.dispose().catchError((Object _) {}));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _connectEpoch += 1;
    _transport.dispose();
    _inFlightConnectParams = null;
    _selectEpoch += 1;
    _allowAutoReconnect = false;
    _streamNotifyTimer?.cancel();
    _streamNotifyTimer = null;
    _streamNotifyPending = false;
    _activeTransport = ActiveTransportKind.none;
    _detachCurrentClient();
    _completions.dispose();
    super.dispose();
  }
}

class _SessionRuntimeHostAdapter implements SessionRuntimeHost {
  _SessionRuntimeHostAdapter(this._controller);

  final SessionController _controller;

  @override
  bool get isDisposed => _controller._disposed;
  @override
  bool get isDemoMode => _controller._isDemoMode;
  @override
  bool get isBusy => _controller._busy;
  @override
  set isBusy(bool value) => _controller._busy = value;
  @override
  bool get isConnected => _controller.isConnected;
  @override
  bool get isForegrounded => _controller._completions.isForegrounded;
  @override
  bool get isContentVisible => _controller._completions.isContentVisible;
  @override
  bool get explicitlyDisconnected => _controller._explicitlyDisconnected;
  @override
  bool get haltedByAuthError => _controller._haltedByAuthError;
  @override
  bool get allowAutoReconnect => _controller._allowAutoReconnect;
  @override
  set allowAutoReconnect(bool value) => _controller._allowAutoReconnect = value;
  @override
  bool get canResumeReconnect => _controller.canResumeReconnect;
  @override
  HostProfile? get activeHost => _controller._activeHost;
  @override
  List<HostProfile> get savedHosts => _controller._savedHosts;
  @override
  String? get activeHostKey => _controller.activeHostKey;
  @override
  String? get effectiveReadHostKey => _controller._effectiveReadHostKey;
  @override
  ActiveTransportKind get activeTransport => _controller._activeTransport;
  @override
  KiteonClient? get client => _controller._client;
  @override
  InFlightConnectParams? get inFlightConnectParams =>
      _controller._inFlightConnectParams;
  @override
  int get connectEpoch => _controller._connectEpoch;
  @override
  int get selectEpoch => _controller._selectEpoch;
  @override
  int bumpSelectEpoch() => ++_controller._selectEpoch;
  @override
  int get threadDeleteEpoch => _controller._threadDeleteEpoch;
  @override
  int bumpThreadDeleteEpoch() => ++_controller._threadDeleteEpoch;
  @override
  String? get selectedThreadId => _controller._selectedThreadId;
  @override
  set selectedThreadId(String? value) => _controller._selectedThreadId = value;
  @override
  String? get selectedWorkspaceId => _controller._selectedWorkspaceId;
  @override
  set selectedWorkspaceId(String? value) =>
      _controller._selectedWorkspaceId = value;
  @override
  void setLastError(String? error) => _controller._lastError = error;
  @override
  void safeNotify() => _controller._safeNotify();
  @override
  void scheduleStreamNotify() => _controller._scheduleStreamNotify();
  @override
  void scheduleCacheSave({String? dirtyThreadId, bool streaming = false}) =>
      _controller._scheduleCacheSave(
        dirtyThreadId: dirtyThreadId,
        streaming: streaming,
      );
  @override
  void flushPendingNetworkChange() =>
      _controller._transport.flushPendingNetworkChange();
  @override
  void scheduleAutoReconnectIfEligible() =>
      _controller._transport.scheduleAutoReconnectIfEligible();
  @override
  Future<void> maybeDrainQueue(String threadId) =>
      _controller._prompts.maybeDrainQueue(threadId);
  @override
  Future<bool> reconnectAndSync() => _controller.reconnectAndSync();
  @override
  Future<bool> runAutoReconnect() => _controller._runAutoReconnect();
  @override
  Future<bool> connectSavedHost(HostProfile host) =>
      _controller.connectSavedHost(host);
}
