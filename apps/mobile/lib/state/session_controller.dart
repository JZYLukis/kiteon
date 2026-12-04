import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../demo/demo_client.dart';
import '../notify/notification_service.dart';
import '../ui/task_home_model.dart';
import 'draft_store.dart';
import 'file_kv_store.dart';
import 'host_store.dart';
import 'local_cache.dart';
import 'network_monitor.dart';
import 'read_state_store.dart';
import 'send_queue_store.dart';

typedef KiteonClientFactory = KiteonClient Function(
    KiteonClientOptions options);

enum ActiveTransportKind {
  none,
  lan,
  relay,
  demo,
}

@immutable
class ThreadCompletionAlert {
  const ThreadCompletionAlert({
    required this.threadId,
    required this.threadTitle,
    this.workspaceTitle,
    required this.isActiveThread,
    required this.timestampMs,
  });

  final String threadId;
  final String threadTitle;
  final String? workspaceTitle;
  final bool isActiveThread;
  final int timestampMs;
}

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
        _clientFactory = clientFactory ?? KiteonClient.new,
        _localCache = localCache,
        _draftStore = draftStore,
        _sendQueueStore = sendQueueStore,
        _ownsReadStateStore = readStateStore == null,
        _readStateStore = readStateStore ??
            ThreadReadStore(InMemoryBlobStore(), debounce: Duration.zero),
        _notificationService = notificationService,
        _networkMonitor = networkMonitor,
        _isAutoDrainEnabled = isAutoDrainEnabled,
        _lanHeadStart = lanHeadStart,
        _networkProbeTimeout = networkProbeTimeout,
        _streamNotifyThrottle = streamNotifyThrottle,
        _storageLoadTimeout = storageLoadTimeout,
        _autoReconnectDelays = autoReconnectDelays ??
            const [
              Duration(seconds: 2),
              Duration(seconds: 4),
              Duration(seconds: 8),
              Duration(seconds: 15),
              Duration(seconds: 30),
            ] {
    _readStateStore.addListener(_onReadStateStoreChanged);
  }

  final HostStore _hostStore;
  final KiteonClientFactory _clientFactory;
  final LocalCache? _localCache;
  final DraftStore? _draftStore;
  final SendQueueStore? _sendQueueStore;
  final bool _ownsReadStateStore;
  final ThreadReadStore _readStateStore;
  final NotificationService? _notificationService;
  final NetworkMonitor? _networkMonitor;
  final bool Function()? _isAutoDrainEnabled;
  final Duration _lanHeadStart;
  final Duration _networkProbeTimeout;
  final Duration _streamNotifyThrottle;
  final Duration _storageLoadTimeout;
  final List<Duration> _autoReconnectDelays;
  final Map<String, ActiveTransportKind> _lastWinningTransportByHost = {};
  NetworkTransportType _lastKnownNetworkTransport =
      NetworkTransportType.unknown;
  bool _hasPendingNetworkChange = false;
  NetworkTransportType? _pendingNetworkChangeTransport;
  Timer? _streamNotifyTimer;
  final Stopwatch _streamNotifyClock = Stopwatch()..start();
  int? _lastStreamNotifyUs;
  bool _streamNotifyPending = false;
  final Set<String> _drainingThreads = {};
  final Set<String> _subscribedThreads = {};
  final Set<String> _pinnedPaneThreadIds = {};
  final Map<String, int> _pinEpochByThread = {};
  final Map<String, Object> _loadingOlderHistoryTokens = {};
  final Map<String, Set<Object>> _loadingThreadTokens = {};
  final StreamController<ThreadCompletionAlert> _completionAlertsCtrl =
      StreamController<ThreadCompletionAlert>.broadcast();
  final Map<String, ThreadSummary> _lastKnownThreadsById = {};
  final Set<String> _preCloseActiveThreadIds = {};
  final Map<String, ({int atMs, int seq})> _recentCancelByThread = {};
  final Map<String, ({int seq, int updatedAt, int atMs, String token})>
      _lastCompletionNoticeByThread = {};
  Map<String, ThreadSummary>? _inFlightRefreshLiveUpdates;
  Set<String>? _inFlightRefreshLiveDeletes;
  int _savedHostsMutationVersion = 0;
  SyncBatch? _lastAppliedBatch;
  String? _connectingHostPub;
  ({
    String url,
    String? relayUrl,
    String daemonIdentityPub,
    String? pairingToken,
    String? fallbackName,
    bool isAutoReconnect,
  })? _inFlightConnectParams;
  Timer? _autoReconnectTimer;
  VoidCallback? _cancelActiveRace;
  int _autoReconnectAttempt = 0;
  bool _isForegrounded = true;
  bool _isContentLocked = false;
  bool _allowAutoReconnect = false;
  bool _explicitlyDisconnected = false;
  bool _haltedByAuthError = false;
  bool _refreshing = false;
  bool _probingNetwork = false;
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
  List<ThreadSummary> _threads = const [];
  bool _workspaceHierarchySupported = false;
  List<ProjectDescriptor> _projects = const [];
  List<WorkspaceDescriptor> _workspaces = const [];
  String? _selectedWorkspaceId;
  List<EngineDescriptor> _availableEngines = const [];
  String? _defaultEngineId;
  bool _switchingEngine = false;
  int _switchEngineEpoch = 0;
  String? _selectedThreadId;
  static const int _kMaxInMemoryTimelines = 20;
  final Map<String, ThreadTimelineState> _timelines = {};
  final List<String> _timelineLru = [];
  UsageReportSnapshot? _usageSnapshot;
  bool _loadingUsage = false;
  int _usageEpoch = 0;
  BackendCapabilitiesSnapshot? _backendCapabilities;
  int _capabilitiesEpoch = 0;
  bool _capabilitiesRefreshInFlight = false;
  bool _capabilitiesRefreshPending = false;
  bool _capabilitiesPendingInitialSync = false;

  List<HostProfile> get savedHosts => _savedHosts;
  HostProfile? get activeHost => _activeHost;
  String? get activeHostKey => _isDemoMode
      ? 'demo'
      : (_activeHost?.daemonIdentityPub ??
          (_savedHosts.isNotEmpty
              ? _savedHosts.first.daemonIdentityPub
              : null));
  DraftStore? get draftStore => _draftStore;
  SendQueueStore? get sendQueueStore => _sendQueueStore;
  ThreadReadStore get readStateStore => _readStateStore;
  Stream<ThreadCompletionAlert> get completionAlerts =>
      _completionAlertsCtrl.stream;
  KiteonConnectionState get connectionState => _connectionState;
  ActiveTransportKind get activeTransport => _activeTransport;
  bool get isConnected => _connectionState == KiteonConnectionState.connected;
  bool get isBusy => _busy;
  bool get isSwitchingEngine => _switchingEngine;
  bool get isAutoReconnecting => _autoReconnectTimer?.isActive ?? false;
  int get autoReconnectAttempt => _autoReconnectAttempt;
  int get maxAutoReconnectAttempts => _autoReconnectDelays.length;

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
  List<ThreadSummary> get threads => _threads;
  BackendCapabilitiesSnapshot? get backendCapabilities => _backendCapabilities;
  bool get isMultiConnector => _backendCapabilities?.isAggregated ?? false;
  List<ConnectorCapabilitySummary> get mountedConnectors =>
      _backendCapabilities?.connectors ?? const [];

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
      _workspaceHierarchySupported &&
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
  List<ProjectDescriptor> get projects => _projects;
  List<WorkspaceDescriptor> get workspaces => _workspaces;
  String? get selectedWorkspaceId => _selectedWorkspaceId;
  bool get hasOpenConversationOrWorkspace =>
      _selectedThreadId != null || _selectedWorkspaceId != null;
  List<EngineDescriptor> get availableEngines => _availableEngines;
  String? get defaultEngineId => _defaultEngineId;
  UsageReportSnapshot? get usageSnapshot => _usageSnapshot;
  bool get isLoadingUsage => _loadingUsage;
  String? get selectedThreadId => _selectedThreadId;
  Set<String> get pinnedPaneThreadIds => Set.unmodifiable(_pinnedPaneThreadIds);
  bool isThreadSubscribed(String threadId) =>
      _subscribedThreads.contains(threadId);
  bool isThreadLoading(String threadId) =>
      _loadingThreadTokens[threadId]?.isNotEmpty ?? false;
  bool isLoadingOlderHistory(String threadId) =>
      _loadingOlderHistoryTokens.containsKey(threadId);
  bool get isActiveThreadLoading =>
      _selectedThreadId != null && isThreadLoading(_selectedThreadId!);

  WorkspaceDescriptor? get activeWorkspace {
    if (!workspaceHierarchySupported) return null;
    final wsId = _selectedWorkspaceId ?? activeThread?.workspaceId;
    if (wsId == null || wsId.isEmpty) return null;
    for (final ws in _workspaces) {
      if (ws.workspaceId == wsId) return ws;
    }
    return null;
  }

  /// Returns all threads belonging to [workspaceId], ordered by urgency
  /// (`waiting_permission` -> `running` -> unread completed -> most recently updated -> `threadId`).
  List<ThreadSummary> threadsForWorkspace(String workspaceId) {
    if (workspaceId.isEmpty) return const [];
    final matching = _threads
        .where((t) => t.workspaceId == workspaceId)
        .toList(growable: false);
    if (matching.length <= 1) return List.unmodifiable(matching);
    final unread = unreadThreadIds;
    int statusRank(ThreadSummary t) => switch (t.status) {
          'waiting_permission' => 0,
          'running' => 1,
          _ => unread.contains(t.threadId) ? 2 : 3,
        };
    final sorted = List<ThreadSummary>.of(matching)
      ..sort((a, b) {
        final rA = statusRank(a);
        final rB = statusRank(b);
        if (rA != rB) return rA.compareTo(rB);
        final byTime = b.updatedAt.compareTo(a.updatedAt);
        if (byTime != 0) return byTime;
        return a.threadId.compareTo(b.threadId);
      });
    return List.unmodifiable(sorted);
  }

  /// Returns all sibling tabs in the currently active workspace (or empty list
  /// when not inside a known active workspace).
  List<ThreadSummary> get activeWorkspaceThreads {
    final ws = activeWorkspace;
    if (ws == null) return const [];
    return threadsForWorkspace(ws.workspaceId);
  }

  /// Deduplicated, most-recently-used non-empty workspace paths across loaded
  /// threads (capped at 8) for 1-tap selection in the New Thread dialog.
  /// Shares exact cross-platform normalization with [normalizeWorkspaceKey].
  List<String> get recentWorkspaces {
    final seen = <String>{};
    final out = <String>[];
    for (final t in _threads) {
      final path = t.cwd.trim();
      if (path.isEmpty) continue;
      final dedupKey = normalizeWorkspaceKey(path);
      if (dedupKey.isNotEmpty && seen.add(dedupKey)) {
        out.add(path);
        if (out.length >= 8) break;
      }
    }
    return List.unmodifiable(out);
  }

  ThreadTimelineState? get activeTimeline =>
      _selectedThreadId != null ? _timelines[_selectedThreadId!] : null;

  ThreadTimelineState? timelineFor(String threadId) => _timelines[threadId];

  ThreadSummary? threadById(String threadId) {
    for (final t in _threads) {
      if (t.threadId == threadId) return t;
    }
    return null;
  }

  ThreadSummary? get activeThread {
    final id = _selectedThreadId;
    if (id == null) return null;
    for (final t in _threads) {
      if (t.threadId == id) return t;
    }
    return null;
  }

  String? get _effectiveReadHostKey =>
      _isDemoMode ? 'demo' : _activeHost?.daemonIdentityPub;

  bool get isContentVisible => _isForegrounded && !_isContentLocked;

  bool isThreadUnread(String threadId) {
    final hostKey = _effectiveReadHostKey;
    if (hostKey == null || hostKey.isEmpty || threadId.isEmpty) return false;
    final matched = _threads.where((t) => t.threadId == threadId).firstOrNull;
    if (matched != null && matched.status != 'idle') return false;
    return _readStateStore.isUnread(hostKey, threadId);
  }

  Set<String> get unreadThreadIds {
    final hostKey = _effectiveReadHostKey;
    if (hostKey == null || hostKey.isEmpty || _threads.isEmpty) {
      return const <String>{};
    }
    final raw = _readStateStore.unreadThreadIdsFor(hostKey);
    if (raw.isEmpty) return const <String>{};
    final idleIds = <String>{
      for (final t in _threads)
        if (t.status == 'idle') t.threadId,
    };
    return Set.unmodifiable(raw.where(idleIds.contains).toSet());
  }

  int get totalUnreadCount => unreadThreadIds.length;

  bool isThreadCompletedDisplay(ThreadSummary thread) {
    if (thread.status != 'idle') return false;
    final hostKey = _effectiveReadHostKey;
    if (hostKey != null &&
        hostKey.isNotEmpty &&
        (_readStateStore.isUnread(hostKey, thread.threadId) ||
            _readStateStore.isObservedCompleted(hostKey, thread.threadId))) {
      return true;
    }
    final timeline = _timelines[thread.threadId];
    if (timeline != null &&
        (!timeline.isCachedPreview || timeline.entries.isNotEmpty)) {
      return timeline.entries
          .any((e) => e.kind != TimelineEntryKind.segmentDivider);
    }
    if (hostKey != null &&
        hostKey.isNotEmpty &&
        _readStateStore.isObservedEmpty(hostKey, thread.threadId)) {
      return false;
    }
    if (thread.latestSeq >= 4) return true;
    return thread.latestSeq == 0 && thread.updatedAt > thread.createdAt + 1000;
  }

  String displayStatusForThread(ThreadSummary thread) {
    switch (thread.status) {
      case 'running':
      case 'waiting_permission':
      case 'error':
        return thread.status;
      default:
        if (isThreadUnread(thread.threadId)) return 'completed_unread';
        if (isThreadCompletedDisplay(thread)) return 'completed';
        return 'idle';
    }
  }

  void markThreadRead(String threadId) {
    final hostKey = _effectiveReadHostKey;
    if (_disposed || hostKey == null || hostKey.isEmpty || threadId.isEmpty) {
      return;
    }
    _readStateStore.markRead(hostKey, threadId);
    unawaited(
      _notificationService
              ?.cancelThreadNotifications(threadId)
              .catchError((Object _) {}) ??
          Future<void>.value(),
    );
  }

  void markAllThreadsRead() {
    final hostKey = _effectiveReadHostKey;
    if (_disposed || hostKey == null || hostKey.isEmpty) return;
    final unreadIds = _readStateStore.unreadThreadIdsFor(hostKey);
    _readStateStore.markAllRead(hostKey);
    final notifs = _notificationService;
    if (notifs != null) {
      for (final tid in unreadIds) {
        unawaited(notifs.cancelThreadNotifications(tid).catchError((Object _) {}));
      }
    }
  }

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

  void setContentLocked(bool locked) {
    if (_isContentLocked == locked) return;
    _isContentLocked = locked;
    if (isContentVisible && _selectedThreadId != null) {
      markThreadRead(_selectedThreadId!);
    }
  }

  void setForegrounded(bool foregrounded) {
    _isForegrounded = foregrounded;
    if (!foregrounded) {
      _cancelAutoReconnect(resetAttempts: false);
    } else if (isContentVisible && _selectedThreadId != null) {
      markThreadRead(_selectedThreadId!);
    }
  }

  void _cancelAutoReconnect({bool resetAttempts = true}) {
    final hadTimer = _autoReconnectTimer != null;
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
    if (resetAttempts) {
      _autoReconnectAttempt = 0;
    }
    if (hadTimer) {
      _safeNotify();
    }
  }

  void _scheduleAutoReconnectIfEligible() {
    if (_disposed ||
        !_isForegrounded ||
        !_allowAutoReconnect ||
        _isDemoMode ||
        _busy ||
        isConnected ||
        _activeHost == null ||
        _autoReconnectDelays.isEmpty) {
      return;
    }
    if (_autoReconnectTimer?.isActive ?? false) return;
    if (_autoReconnectAttempt >= _autoReconnectDelays.length) {
      _allowAutoReconnect = false;
      return;
    }
    final delay = _autoReconnectDelays[_autoReconnectAttempt];
    _autoReconnectAttempt += 1;
    final epoch = _connectEpoch;
    _autoReconnectTimer = Timer(delay, () {
      _autoReconnectTimer = null;
      if (_disposed ||
          !_isForegrounded ||
          !_allowAutoReconnect ||
          _isDemoMode ||
          _busy ||
          isConnected ||
          epoch != _connectEpoch ||
          _activeHost == null) {
        return;
      }
      unawaited(_runAutoReconnect());
    });
    _safeNotify();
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

  static bool _isPrivateLanHostUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.host.isEmpty) return false;
    final host = uri.host.toLowerCase();
    if (host == 'localhost' ||
        host.endsWith('.local') ||
        host.endsWith('.lan') ||
        !host.contains('.') && !host.contains(':')) {
      return true;
    }
    // IPv6 loopback, link-local (fe80::/10), or unique-local (fc00::/7)
    if (host.contains(':')) {
      return host == '::1' ||
          host.startsWith('fe8') ||
          host.startsWith('fe9') ||
          host.startsWith('fea') ||
          host.startsWith('feb') ||
          host.startsWith('fc') ||
          host.startsWith('fd');
    }
    final parts = host.split('.');
    if (parts.length != 4) return false;
    final o0 = int.tryParse(parts[0]);
    final o1 = int.tryParse(parts[1]);
    final o2 = int.tryParse(parts[2]);
    final o3 = int.tryParse(parts[3]);
    if (o0 == null || o1 == null || o2 == null || o3 == null) return false;
    if (o0 < 0 || o0 > 255 || o1 < 0 || o1 > 255 || o2 < 0 || o2 > 255 || o3 < 0 || o3 > 255) {
      return false;
    }
    if (o0 == 10 || o0 == 127) return true;
    if (o0 == 192 && o1 == 168) return true;
    if (o0 == 172 && o1 >= 16 && o1 <= 31) return true;
    if (o0 == 169 && o1 == 254) return true;
    return false;
  }

  /// Records the current OS transport when entering background so a silent
  /// Doze-mode switch can still be detected on resume.
  void recordKnownNetworkTransport(NetworkTransportType? transport) {
    final resolved =
        (transport != null && transport != NetworkTransportType.unknown)
            ? transport
            : (_networkMonitor?.currentTransport ??
                NetworkTransportType.unknown);
    if (resolved != NetworkTransportType.unknown) {
      _lastKnownNetworkTransport = resolved;
    }
  }

  /// Refreshes cached OS transport state when resuming from background so a
  /// background cellular -> Wi-Fi (or Wi-Fi A -> Wi-Fi B) transition clears
  /// stale Relay preference before reconnecting. Returns `true` when the
  /// transport visibly changed from a previously known transport.
  bool syncNetworkTransportOnResume(
    NetworkTransportType? transport, {
    bool networkChangedWhileBackgrounded = false,
  }) {
    final resolved =
        (transport != null && transport != NetworkTransportType.unknown)
            ? transport
            : (_networkMonitor?.currentTransport ??
                NetworkTransportType.unknown);
    final prevKnown = _lastKnownNetworkTransport;
    final transportChanged = resolved != NetworkTransportType.unknown &&
        prevKnown != NetworkTransportType.unknown &&
        resolved != prevKnown;
    if ((networkChangedWhileBackgrounded || transportChanged) &&
        (resolved == NetworkTransportType.wifi ||
            resolved == NetworkTransportType.ethernet)) {
      _lastWinningTransportByHost.clear();
    }
    if (resolved != NetworkTransportType.unknown) {
      _lastKnownNetworkTransport = resolved;
    }
    return transportChanged;
  }

  void _flushPendingNetworkChange() {
    if (_disposed || !_hasPendingNetworkChange || _busy || !_isForegrounded) {
      return;
    }
    final pendingTransport = _pendingNetworkChangeTransport;
    _hasPendingNetworkChange = false;
    _pendingNetworkChangeTransport = null;
    final liveTransport = _networkMonitor?.currentTransport;
    final effectiveTransport =
        (liveTransport != null && liveTransport != NetworkTransportType.unknown)
            ? liveTransport
            : pendingTransport;
    unawaited(handleNetworkChanged(transport: effectiveTransport));
  }

  /// Handles an OS network connectivity transition (e.g. Wi-Fi <-> cellular)
  /// while foregrounded:
  /// - If currently disconnected and eligible to reconnect, cancels any backoff
  ///   sleep and immediately re-races LAN/Relay.
  /// - If currently racing a connect attempt (`_cancelActiveRace != null`),
  ///   aborts the stale-interface race and re-races immediately on the new network.
  /// - If currently connected on a private LAN URL and the OS explicitly switched
  ///   to cellular with a Relay configured, fails over to Relay immediately without
  ///   waiting out a dead-socket ping timeout.
  /// - Otherwise runs a short non-disruptive `ping()` probe; if the existing socket
  ///   is dead/stalled after the network change, triggers immediate re-racing.
  Future<void> handleNetworkChanged({NetworkTransportType? transport}) async {
    final resolvedTransport =
        (transport != null && transport != NetworkTransportType.unknown)
            ? transport
            : (_networkMonitor?.currentTransport ??
                NetworkTransportType.unknown);
    if (resolvedTransport != NetworkTransportType.unknown) {
      _lastKnownNetworkTransport = resolvedTransport;
      if (resolvedTransport == NetworkTransportType.wifi ||
          resolvedTransport == NetworkTransportType.ethernet) {
        // Returning to Wi-Fi/Ethernet gives LAN a fresh head start.
        _lastWinningTransportByHost.clear();
      }
    }

    if (_disposed || !_isForegrounded || _isDemoMode || _activeHost == null) {
      return;
    }
    if (_explicitlyDisconnected || _haltedByAuthError) return;

    // Invalidate pooled HTTP/TLS sockets tied to the previous OS network interface.
    KiteonClient.resetSharedHttpClient();

    if (_busy) {
      final activeParams = _inFlightConnectParams;
      final isPairingOrOverride = activeParams != null &&
          (activeParams.pairingToken != null ||
              activeParams.daemonIdentityPub !=
                  _activeHost?.daemonIdentityPub ||
              activeParams.url.trim() != _activeHost?.url.trim() ||
              (activeParams.relayUrl?.trim() ?? '') !=
                  (_activeHost?.relayUrl?.trim() ?? ''));
      if (_cancelActiveRace != null && !isPairingOrOverride) {
        // Abort an in-flight connect race stuck on the previous interface and re-race immediately.
        _hasPendingNetworkChange = false;
        _pendingNetworkChangeTransport = null;
        unawaited(reconnectAndSync());
      } else {
        _hasPendingNetworkChange = true;
        _pendingNetworkChangeTransport = resolvedTransport;
      }
      return;
    }

    final client = _client;
    if (!isConnected || client == null || !client.isConnected) {
      if (canResumeReconnect) {
        _cancelAutoReconnect(resetAttempts: true);
        await reconnectAndSync();
      }
      return;
    }

    final activeRelay = _activeHost?.relayUrl?.trim();
    final hasDistinctRelay = activeRelay != null &&
        activeRelay.isNotEmpty &&
        activeRelay != _activeHost!.url.trim();
    if (_activeTransport == ActiveTransportKind.lan &&
        hasDistinctRelay &&
        resolvedTransport == NetworkTransportType.cellular &&
        _isPrivateLanHostUrl(_activeHost!.url)) {
      unawaited(reconnectAndSync());
      return;
    }

    if (_probingNetwork) return;
    _probingNetwork = true;
    final epoch = _connectEpoch;
    final probeStartedAt = DateTime.now();
    try {
      await client.ping().timeout(_networkProbeTimeout);
    } catch (_) {
      if (_disposed ||
          !_isForegrounded ||
          epoch != _connectEpoch ||
          !identical(_client, client)) {
        return;
      }
      // If fresh frames arrived on this WebSocket AFTER the probe started (e.g.
      // pong queued behind a large decrypting sync_batch), keep the live socket.
      final lastIn = client.lastInboundAt;
      if (lastIn != null && lastIn.isAfter(probeStartedAt)) {
        return;
      }
      if (!_explicitlyDisconnected &&
          !_haltedByAuthError &&
          _activeHost != null) {
        unawaited(reconnectAndSync());
      }
    } finally {
      if (epoch == _connectEpoch && identical(_client, client)) {
        _probingNetwork = false;
      }
    }
  }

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
      await Future.wait<void>([
        if (_draftStore != null)
          _draftStore.load().timeout(_storageLoadTimeout),
        if (_sendQueueStore != null)
          _sendQueueStore.load().timeout(_storageLoadTimeout),
        _readStateStore.load().timeout(_storageLoadTimeout),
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
          _threads.isEmpty &&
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
    _threads = snap.threads;
    _preCloseActiveThreadIds
      ..clear()
      ..addAll(snap.sanitizedActiveThreadIds);
    _reconcileThreadsForCompletions(_threads, detectCompletions: false);
    _workspaceHierarchySupported = snap.workspaceHierarchySupported;
    _projects = snap.projects;
    _workspaces = snap.workspaces;
    for (final entry in snap.timelines.entries) {
      final tl = _timelines.putIfAbsent(
          entry.key, () => ThreadTimelineState(threadId: entry.key));
      tl.hydrateCachedPreview(
        title: entry.value.title,
        config: entry.value.config,
        entries: entry.value.entries,
        lastSeq: entry.value.lastSeq,
        syncEpoch: entry.value.syncEpoch,
        activeSegmentId: entry.value.activeSegmentId,
        canResumeIncremental: entry.value.canResumeIncremental,
      );
      _touchTimelineLru(entry.key);
    }
  }

  void _touchTimelineLru(String threadId) {
    _timelineLru.remove(threadId);
    _timelineLru.add(threadId);
    while (_timelineLru.length > _kMaxInMemoryTimelines) {
      String? evictId;
      for (final candidate in _timelineLru) {
        if (candidate != _selectedThreadId &&
            !_subscribedThreads.contains(candidate) &&
            !_pinnedPaneThreadIds.contains(candidate) &&
            !_loadingThreadTokens.containsKey(candidate)) {
          evictId = candidate;
          break;
        }
      }
      if (evictId == null) break;
      _timelineLru.remove(evictId);
      _timelines.remove(evictId);
    }
  }

  bool _shouldLoadThreadFromCache(String threadId) {
    if (_disposed || _isDemoMode || _localCache == null) return false;
    if (_timelines.containsKey(threadId)) return false;
    final hostKey = activeHostKey;
    if (hostKey == null || hostKey.isEmpty) return false;
    return _localCache.hasCachedTimeline(hostKey, threadId);
  }

  Future<ThreadTimelineState?> _ensureThreadHydratedFromDisk(
      String threadId) async {
    final existing = _timelines[threadId];
    if (existing != null) {
      _touchTimelineLru(threadId);
      return existing;
    }
    if (_disposed || _isDemoMode || _localCache == null) return null;
    final hostKey = activeHostKey;
    if (hostKey == null || hostKey.isEmpty) return null;
    final startConnectEpoch = _connectEpoch;
    final startDeleteEpoch = _threadDeleteEpoch;
    final snap = await _localCache.loadThreadTimeline(hostKey, threadId);
    if (_disposed ||
        snap == null ||
        _isDemoMode ||
        activeHostKey != hostKey ||
        _connectEpoch != startConnectEpoch ||
        _threadDeleteEpoch != startDeleteEpoch ||
        (_threads.isNotEmpty && !_threads.any((t) => t.threadId == threadId))) {
      return null;
    }
    final afterRead = _timelines[threadId];
    if (afterRead != null &&
        (!afterRead.isCachedPreview || afterRead.entries.isNotEmpty)) {
      _touchTimelineLru(threadId);
      return afterRead;
    }
    final tl = _timelines.putIfAbsent(
        threadId, () => ThreadTimelineState(threadId: threadId));
    tl.hydrateCachedPreview(
      title: snap.title,
      config: snap.config,
      entries: snap.entries,
      lastSeq: snap.lastSeq,
      syncEpoch: snap.syncEpoch,
      activeSegmentId: snap.activeSegmentId,
      canResumeIncremental: snap.canResumeIncremental,
    );
    _touchTimelineLru(threadId);
    return tl;
  }

  static String? _extractConnectorIdFromThreadId(String threadId) {
    if (!threadId.startsWith('kconn::')) return null;
    final rest = threadId.substring('kconn::'.length);
    final sep = rest.indexOf('::');
    if (sep <= 0) return null;
    return rest.substring(0, sep);
  }

  String? _connectorIdForThread(String threadId, [ThreadSummary? summary]) {
    final explicit = summary?.connectorId?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    return _extractConnectorIdFromThreadId(threadId);
  }

  Set<String> _offlineConnectorIds() {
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
  bool _isThreadListAuthoritativeFor(String threadId,
      [ThreadSummary? summary]) {
    final cid = _connectorIdForThread(threadId, summary);
    if (cid == null) return true;
    if (_capabilitiesPendingInitialSync) return false;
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

  List<ThreadSummary> _mergeFetchedThreadsPreservingOffline(
    List<ThreadSummary> fetched,
    List<ThreadSummary> previous,
  ) {
    if (previous.isEmpty) return fetched;
    final fetchedIds = {for (final t in fetched) t.threadId};
    final preserved = <ThreadSummary>[];
    for (final prev in previous) {
      if (fetchedIds.contains(prev.threadId)) continue;
      if (!_isThreadListAuthoritativeFor(prev.threadId, prev)) {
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

  void _scheduleCacheSave({String? dirtyThreadId, bool streaming = false}) {
    if (_disposed || _isDemoMode) return;
    final hostKey = _activeHost?.daemonIdentityPub;
    if (hostKey == null || hostKey.isEmpty) return;
    _localCache?.scheduleSave(
      hostKey: hostKey,
      threads: _threads,
      timelines: _timelines,
      workspaceHierarchySupported: _workspaceHierarchySupported,
      projects: _projects,
      workspaces: _workspaces,
      dirtyThreadIds:
          dirtyThreadId != null ? {dirtyThreadId} : const <String>{},
      preserveOfflineConnectorIds: _offlineConnectorIds(),
      allowPrune: !_capabilitiesPendingInitialSync,
      debounceOverride:
          streaming ? const Duration(milliseconds: 1500) : null,
    );
  }

  /// Launches offline Demo Mode using an ephemeral in-memory identity without
  /// reading or modifying secure storage (always works even if keychain fails).
  Future<bool> enterDemoMode() async {
    if (_disposed) return false;
    final epoch = ++_connectEpoch;
    _abortActiveRace();
    _selectEpoch += 1;
    _allowAutoReconnect = false;
    _cancelAutoReconnect();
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
      _threads = await client.listThreads();
      if (_disposed || epoch != _connectEpoch) return false;
      _reconcileThreadsForCompletions(_threads, detectCompletions: false);
      await Future.wait<void>([
        _refreshEnginesBestEffort(client, epoch),
        _refreshCapabilitiesBestEffort(client, epoch),
      ]);
      if (_disposed || epoch != _connectEpoch) return false;

      _busy = false;
      _scheduleCacheSave();
      _safeNotify();
      final activeTid = _selectedThreadId;
      if (activeTid != null) {
        unawaited(_maybeDrainQueue(activeTid));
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
    await _sendQueueStore?.removeHost('demo');
    await _readStateStore.removeHost('demo');
  }

  Future<void> exitDemoMode() async {
    if (!_isDemoMode) return;
    _connectEpoch += 1;
    _abortActiveRace();
    _inFlightConnectParams = null;
    _selectEpoch += 1;
    _allowAutoReconnect = false;
    _cancelAutoReconnect();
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
      await client.disconnect();
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return false;
      }
      await client.connect();
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return false;
      }
      _connectionState = KiteonConnectionState.connected;
      _threads = await client.listThreads();
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return false;
      }
      _reconcileThreadsForCompletions(_threads, detectCompletions: true);
      await Future.wait<void>([
        _refreshEnginesBestEffort(client, epoch),
        _refreshCapabilitiesBestEffort(client, epoch),
      ]);
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return false;
      }
      if (!client.isConnected) {
        throw KiteonClientException('Connection lost during sync',
            code: 'DISCONNECTED');
      }
      final selected = _selectedThreadId;
      if (selected != null && _threads.any((t) => t.threadId == selected)) {
        await _subscribeCurrentThread(selected, selectEpoch: _selectEpoch);
      }
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return false;
      }
      if (_pinnedPaneThreadIds.isNotEmpty) {
        final liveIds = {for (final t in _threads) t.threadId};
        final toResubscribe = _pinnedPaneThreadIds
            .where((tid) =>
                liveIds.contains(tid) &&
                tid != _selectedThreadId &&
                !_subscribedThreads.contains(tid))
            .toList(growable: false);
        if (toResubscribe.isNotEmpty) {
          await Future.wait(
            toResubscribe.map(
              (tid) => _subscribePinnedThread(
                tid,
                connectEpoch: epoch,
                pinEpoch: _pinEpochByThread[tid] ?? 0,
              ),
            ),
          );
        }
      }
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return false;
      }
      _busy = false;
      _scheduleCacheSave();
      _safeNotify();
      final activeTid = _selectedThreadId;
      if (activeTid != null) {
        unawaited(_maybeDrainQueue(activeTid));
      }
      for (final pinnedTid in List<String>.of(_pinnedPaneThreadIds)) {
        if (pinnedTid != activeTid) {
          unawaited(_maybeDrainQueue(pinnedTid));
        }
      }
      return true;
    } catch (err) {
      if (_disposed || epoch != _connectEpoch) return false;
      _lastError = err.toString();
      _busy = false;
      _safeNotify();
      return false;
    }
  }

  Future<void> _refreshEnginesBestEffort(
    KiteonClient client,
    int epoch, {
    Future<EngineCatalog>? preflight,
  }) async {
    try {
      final catalog = await (preflight ?? client.listEngines());
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return;
      }
      _availableEngines = catalog.engines;
      _defaultEngineId =
          catalog.defaultEngineId.isNotEmpty ? catalog.defaultEngineId : null;
    } catch (_) {
      // Backwards-compatible fallback for older daemons or minimal unit test fakes.
    }
  }

  void _scheduleCapabilitiesRefresh(KiteonClient client, int epoch) {
    if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
      return;
    }
    if (_capabilitiesRefreshInFlight) {
      _capabilitiesRefreshPending = true;
      return;
    }
    unawaited(_refreshCapabilitiesBestEffort(client, epoch, notify: true));
  }

  Future<void> _refreshCapabilitiesBestEffort(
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
      if (_disposed ||
          epoch != _connectEpoch ||
          capEpoch != _capabilitiesEpoch ||
          !identical(_client, client)) {
        return;
      }
      final prevSnap = _backendCapabilities;
      final changed = prevSnap != snap;
      _backendCapabilities = snap;
      _capabilitiesPendingInitialSync = false;
      var clearedWs = false;
      if (snap != null &&
          !snap.capabilities.workspaceHierarchy.isSupported &&
          _selectedWorkspaceId != null) {
        _selectedWorkspaceId = null;
        clearedWs = true;
      }
      if (notify && (changed || clearedWs)) {
        _safeNotify();
      }
      final activeTid = _selectedThreadId;
      if (changed && activeTid != null && client.isConnected) {
        unawaited(_maybeDrainQueue(activeTid));
      }
    } catch (err) {
      if (_disposed ||
          epoch != _connectEpoch ||
          capEpoch != _capabilitiesEpoch ||
          !identical(_client, client)) {
        return;
      }
      _capabilitiesPendingInitialSync = false;
      final isExplicitUnsupported = err is KiteonClientException &&
          (err.code == 'INVALID_MESSAGE' ||
              err.code == 'UNSUPPORTED_BY_BACKEND');
      if (isExplicitUnsupported || isReconnect) {
        final hadValue = _backendCapabilities != null;
        _backendCapabilities = null;
        if (notify && hadValue) {
          _safeNotify();
        }
      }
    } finally {
      if (capEpoch == _capabilitiesEpoch) {
        _capabilitiesRefreshInFlight = false;
        if (_capabilitiesRefreshPending) {
          _capabilitiesRefreshPending = false;
          if (!_disposed &&
              epoch == _connectEpoch &&
              identical(_client, client) &&
              client.isConnected) {
            unawaited(
                _refreshCapabilitiesBestEffort(client, epoch, notify: true));
          }
        }
      }
    }
  }

  Future<void> _refreshWorkspacesBestEffort(
    KiteonClient client,
    int epoch, {
    Future<WorkspaceDirectorySnapshot>? preflight,
  }) async {
    try {
      final dir = await (preflight ?? client.listWorkspaces());
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return;
      }
      _applyWorkspaceDirectory(dir, notify: false);
    } catch (err) {
      // Backwards-compatible fallback for older daemons or non-capable backends:
      // only clear workspace state on explicit unsupported/invalid-message errors
      // or when no workspace state has been loaded yet. Preserve live state on
      // transient TIMEOUT / DISCONNECTED errors so refresh never downgrades UI.
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return;
      }
      final unsupported = err is KiteonClientException &&
          (err.code == 'INVALID_MESSAGE' ||
              err.code == 'UNSUPPORTED_BY_BACKEND');
      if (unsupported ||
          (!_workspaceHierarchySupported &&
              _workspaces.isEmpty &&
              _projects.isEmpty)) {
        _workspaceHierarchySupported = false;
        _projects = const [];
        _workspaces = const [];
        _selectedWorkspaceId = null;
      }
    }
  }

  void _syncWorkspaceMetadataIntoThreads() {
    if (_workspaces.isEmpty || _threads.isEmpty) return;
    final nextById = <String, WorkspaceDescriptor>{
      for (final w in _workspaces) w.workspaceId: w,
    };
    var threadsChanged = false;
    final synced = _threads.map((t) {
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
      _threads = synced;
    }
  }

  void _applyWorkspaceDirectory(WorkspaceDirectorySnapshot dir,
      {required bool notify}) {
    final previousWsIds = _workspaces.map((w) => w.workspaceId).toSet();
    final nextById = <String, WorkspaceDescriptor>{
      for (final w in dir.workspaces) w.workspaceId: w,
    };
    _workspaceHierarchySupported = dir.supported;
    _projects = dir.projects;
    _workspaces = dir.workspaces;

    // Propagate external workspace metadata updates (e.g. desktop rename / branch change)
    // onto loaded thread summaries so headers and Recent cards stay in sync.
    _syncWorkspaceMetadataIntoThreads();

    final selectedWsId = _selectedWorkspaceId;
    if (selectedWsId != null && !nextById.containsKey(selectedWsId)) {
      _selectedWorkspaceId = null;
      // If the active workspace disappeared on a workspace-capable backend
      // (e.g. archived externally on desktop), clear any dangling thread inside it.
      if (dir.supported && _selectedThreadId != null) {
        final activeTid = _selectedThreadId!;
        final activeWsId = activeThread?.workspaceId;
        if (activeWsId == selectedWsId ||
            previousWsIds.contains(selectedWsId)) {
          _selectEpoch += 1;
          _selectedThreadId = null;
          _pinnedPaneThreadIds.remove(activeTid);
          _subscribedThreads.remove(activeTid);
          final client = _client;
          if (client != null && client.isConnected) {
            unawaited(
                client.unsubscribeThread(activeTid).catchError((Object _) {}));
          }
        }
      }
    }
    if (notify) {
      _scheduleCacheSave();
      _safeNotify();
    }
  }

  void _resetHostWorkspaceState() {
    _activeHost = null;
    _threads = const [];
    _workspaceHierarchySupported = false;
    _projects = const [];
    _workspaces = const [];
    _selectedWorkspaceId = null;
    _availableEngines = const [];
    _defaultEngineId = null;
    _switchingEngine = false;
    _selectedThreadId = null;
    _pinnedPaneThreadIds.clear();
    _pinEpochByThread.clear();
    _subscribedThreads.clear();
    _loadingOlderHistoryTokens.clear();
    _loadingThreadTokens.clear();
    _lastKnownThreadsById.clear();
    _preCloseActiveThreadIds.clear();
    _recentCancelByThread.clear();
    _lastCompletionNoticeByThread.clear();
    _timelines.clear();
    _timelineLru.clear();
    _usageSnapshot = null;
    _loadingUsage = false;
    _usageEpoch += 1;
    _backendCapabilities = null;
    _capabilitiesEpoch += 1;
    _capabilitiesRefreshInFlight = false;
    _capabilitiesRefreshPending = false;
    _capabilitiesPendingInitialSync = false;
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

  void _abortActiveRace() {
    final cancel = _cancelActiveRace;
    _cancelActiveRace = null;
    cancel?.call();
  }

  bool _isNonRecoverableError(Object err, {ActiveTransportKind? transport}) {
    if (err is KiteonCryptoException) return true;
    if (err is KiteonClientException) {
      // Transient handshake rate-limiting and relay channel client-limit rejections
      // are reported with UNAUTHORIZED; never permanently halt auto-reconnect for them.
      if (err.code == 'RATE_LIMITED' ||
          err.message.contains('Too many concurrent or frequent handshakes') ||
          err.message.contains('Too many clients connected to relay channel')) {
        return false;
      }
      if (err.code == 'UNAUTHORIZED') {
        if (transport == ActiveTransportKind.relay) {
          // Pre-auth relay rejections occur before daemon identity proof; only
          // halt permanently on authenticated daemon-level auth/pairing/revocation.
          final msg = err.message.toLowerCase();
          return msg.contains('clientid does not match') ||
              msg.contains('not paired') ||
              msg.contains('revoked');
        }
        return true;
      }
      return const {
        'MITM_KEY_MISMATCH',
        'INVALID_SIGNATURE',
        'INVALID_PAIRING_TOKEN',
        'INVALID_URL',
        'UNSUPPORTED_VERSION',
      }.contains(err.code);
    }
    return false;
  }

  _RaceConnectException _selectBestRaceError(
    List<({Object err, ActiveTransportKind transport})> errors,
  ) {
    // 1. Prefer hard security/auth/protocol failures if all paths failed.
    for (final entry in errors) {
      if (_isNonRecoverableError(entry.err, transport: entry.transport)) {
        return _RaceConnectException(entry.err, entry.transport);
      }
    }
    // 2. Prefer actionable DAEMON_OFFLINE (relay reached, host offline) over LAN timeout/refused.
    for (final entry in errors) {
      if (entry.err is KiteonClientException &&
          (entry.err as KiteonClientException).code == 'DAEMON_OFFLINE') {
        return _RaceConnectException(entry.err, entry.transport);
      }
    }
    final first = errors.first;
    return _RaceConnectException(first.err, first.transport);
  }

  Future<
      ({
        KiteonClient client,
        ServerReadyInfo ready,
        ActiveTransportKind transport
      })> _connectWithRacing({
    required DeviceIdentityRecord identity,
    required String lanUrl,
    required String? relayUrl,
    required String daemonIdentityPub,
    required String? pairingToken,
    required int epoch,
    KiteonBootstrapOptions? bootstrap,
  }) async {
    final cleanLan = lanUrl.trim();
    final cleanRelay = relayUrl?.trim();
    final hasDistinctRelay =
        cleanRelay != null && cleanRelay.isNotEmpty && cleanRelay != cleanLan;

    var currentNet = _networkMonitor?.currentTransport ?? _lastKnownNetworkTransport;
    if (hasDistinctRelay &&
        currentNet == NetworkTransportType.unknown &&
        _networkMonitor != null) {
      currentNet = await _networkMonitor.queryCurrentTransport();
    }
    if (currentNet != NetworkTransportType.unknown) {
      if (currentNet != _lastKnownNetworkTransport &&
          (currentNet == NetworkTransportType.wifi ||
              currentNet == NetworkTransportType.ethernet)) {
        _lastWinningTransportByHost.clear();
      }
      _lastKnownNetworkTransport = currentNet;
    }
    if (_disposed || epoch != _connectEpoch) {
      throw KiteonClientException('Connection cancelled', code: 'DISCONNECTED');
    }

    // On cellular networks with a private RFC1918/local LAN address, start Relay
    // directly at t=0 without wasting time or X25519 keygen on unreachable LAN
    // (falling back to LAN only if Relay fails with a non-offline transport error).
    final cellularRelayFirst = hasDistinctRelay &&
        currentNet == NetworkTransportType.cellular &&
        _isPrivateLanHostUrl(cleanLan);
    // If Relay won on the current network recently, start both LAN and Relay
    // simultaneously at t=0 so foreign Wi-Fi never pays the head-start delay twice.
    final effectiveHeadStart =
        (_lastWinningTransportByHost[daemonIdentityPub] ==
                ActiveTransportKind.relay)
            ? Duration.zero
            : _lanHeadStart;

    KiteonClient createClient(String targetUrl) => _clientFactory(
          KiteonClientOptions(
            url: targetUrl,
            clientId: identity.clientId,
            clientLabel: 'Kiteon Mobile',
            clientIdentity: identity.keyPair,
            pinnedDaemonIdentityPub: daemonIdentityPub,
            pairingToken: pairingToken,
            // Paint the latest conversation tail immediately and load older
            // pages on demand instead of blocking first render on full history.
            autoRecoverHistory: false,
            bootstrap: bootstrap,
          ),
        );

    final completer = Completer<
        ({
          KiteonClient client,
          ServerReadyInfo ready,
          ActiveTransportKind transport
        })>();
    final activeCandidates = <KiteonClient>[];
    Timer? headStartTimer;
    var remaining = hasDistinctRelay ? 2 : 1;
    var relayStarted = !hasDistinctRelay;
    var lanStarted = false;
    final errors = <({Object err, ActiveTransportKind transport})>[];

    void disposeOtherClients(KiteonClient? keep) {
      final snapshot = List<KiteonClient>.of(activeCandidates);
      activeCandidates.clear();
      for (final c in snapshot) {
        if (!identical(c, keep)) {
          unawaited(c.dispose().catchError((Object _) {}));
        }
      }
    }

    late void Function(String targetUrl, ActiveTransportKind transport)
        startCandidate;

    void handleCandidateError(Object err, ActiveTransportKind transport) {
      if (completer.isCompleted) return;
      errors.add((err: err, transport: transport));
      remaining -= 1;

      // Happy-Eyeballs fast-fail: if LAN fails immediately, start Relay right away
      // without waiting out the remainder of the LAN head-start window.
      if (transport == ActiveTransportKind.lan &&
          !relayStarted &&
          hasDistinctRelay &&
          !_disposed &&
          epoch == _connectEpoch) {
        headStartTimer?.cancel();
        headStartTimer = null;
        relayStarted = true;
        startCandidate(cleanRelay, ActiveTransportKind.relay);
        return;
      }
      // On cellular Relay-first: if Relay failed for a non-DAEMON_OFFLINE reason
      // (e.g. relay unreachable or pre-auth relay UNAUTHORIZED), still attempt LAN fallback.
      if (transport == ActiveTransportKind.relay &&
          !lanStarted &&
          !_disposed &&
          epoch == _connectEpoch) {
        final isDaemonOffline =
            err is KiteonClientException && err.code == 'DAEMON_OFFLINE';
        if (!isDaemonOffline &&
            !_isNonRecoverableError(err, transport: ActiveTransportKind.relay)) {
          lanStarted = true;
          startCandidate(cleanLan, ActiveTransportKind.lan);
          return;
        }
        remaining = 0;
      }
      if (remaining <= 0 && !completer.isCompleted) {
        headStartTimer?.cancel();
        headStartTimer = null;
        completer.completeError(_selectBestRaceError(errors));
      }
    }

    startCandidate = (String targetUrl, ActiveTransportKind transport) {
      if (completer.isCompleted || _disposed || epoch != _connectEpoch) return;
      final KiteonClient candidate;
      try {
        candidate = createClient(targetUrl);
      } catch (err) {
        handleCandidateError(err, transport);
        return;
      }
      activeCandidates.add(candidate);

      Future<ServerReadyInfo> connectFuture;
      try {
        connectFuture = candidate.connect();
      } catch (err) {
        activeCandidates.remove(candidate);
        unawaited(candidate.dispose().catchError((Object _) {}));
        handleCandidateError(err, transport);
        return;
      }

      connectFuture.then((ready) {
        if (!completer.isCompleted && !_disposed && epoch == _connectEpoch) {
          headStartTimer?.cancel();
          headStartTimer = null;
          disposeOtherClients(candidate);
          completer.complete(
              (client: candidate, ready: ready, transport: transport));
        } else {
          unawaited(candidate.dispose().catchError((Object _) {}));
        }
      }, onError: (Object err) {
        activeCandidates.remove(candidate);
        unawaited(candidate.dispose().catchError((Object _) {}));
        handleCandidateError(err, transport);
      });
    };

    _cancelActiveRace = () {
      headStartTimer?.cancel();
      headStartTimer = null;
      disposeOtherClients(null);
      if (!completer.isCompleted) {
        completer.completeError(KiteonClientException('Connection cancelled',
            code: 'DISCONNECTED'));
      }
    };

    try {
      if (cellularRelayFirst) {
        relayStarted = true;
        startCandidate(cleanRelay, ActiveTransportKind.relay);
      } else {
        lanStarted = true;
        startCandidate(cleanLan, ActiveTransportKind.lan);
        if (hasDistinctRelay && !relayStarted && !completer.isCompleted) {
          if (effectiveHeadStart <= Duration.zero) {
            relayStarted = true;
            startCandidate(cleanRelay, ActiveTransportKind.relay);
          } else {
            headStartTimer = Timer(effectiveHeadStart, () {
              headStartTimer = null;
              if (!relayStarted &&
                  !completer.isCompleted &&
                  !_disposed &&
                  epoch == _connectEpoch) {
                relayStarted = true;
                startCandidate(cleanRelay, ActiveTransportKind.relay);
              }
            });
          }
        }
      }
      return await completer.future;
    } finally {
      headStartTimer?.cancel();
      headStartTimer = null;
      if (epoch == _connectEpoch) {
        _cancelActiveRace = null;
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
          _scheduleAutoReconnectIfEligible();
        }
      }),
      client.events.listen((ev) {
        if (_disposed || epoch != _connectEpoch) return;
        _onEvent(ev);
      }),
      client.syncBatches.listen((batch) {
        if (_disposed || epoch != _connectEpoch) return;
        _onSyncBatch(batch);
      }),
      client.threadUpdates.listen((thread) {
        if (_disposed || epoch != _connectEpoch) return;
        _onThreadUpdated(thread);
      }),
      client.threadDeletes.listen((threadId) {
        if (_disposed || epoch != _connectEpoch) return;
        _onThreadDeleted(threadId);
      }),
      client.engineUpdates.listen((catalog) {
        if (_disposed || epoch != _connectEpoch) return;
        _availableEngines = catalog.engines;
        _defaultEngineId = catalog.defaultEngineId.isNotEmpty
            ? catalog.defaultEngineId
            : (catalog.engines.isNotEmpty ? catalog.engines.first.id : null);
        _safeNotify();
        _scheduleCapabilitiesRefresh(client, epoch);
      }),
      client.workspaceUpdates.listen((snapshot) {
        if (_disposed || epoch != _connectEpoch) return;
        _applyWorkspaceDirectory(snapshot, notify: true);
        _scheduleCapabilitiesRefresh(client, epoch);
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
    _abortActiveRace();
    if (isAutoReconnect) {
      _cancelAutoReconnect(resetAttempts: false);
    } else {
      _cancelAutoReconnect(resetAttempts: true);
      _explicitlyDisconnected = false;
      _haltedByAuthError = false;
      if (_activeHost?.daemonIdentityPub == daemonIdentityPub) {
        _allowAutoReconnect = true;
      }
    }
    final fromDemo = _isDemoMode;
    final isHostSwitch = _activeHost?.daemonIdentityPub != daemonIdentityPub;
    _connectingHostPub = daemonIdentityPub;
    _inFlightConnectParams = (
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
      String? bootSubscribeId;
      int bootAfterSeq = 0;
      String? bootSyncEpoch;
      if (!fromDemo && !isHostSwitch) {
        final tid = _selectedThreadId;
        if (tid != null && tid.isNotEmpty) {
          bootSubscribeId = tid;
          final tl = _timelines[tid];
          if (tl != null) {
            final canUseCachedSeq = tl.isCachedPreview &&
                tl.canResumeIncremental &&
                tl.lastSeq > 0 &&
                tl.syncEpoch != null;
            bootAfterSeq =
                (!tl.isCachedPreview || canUseCachedSeq) ? tl.lastSeq : 0;
            bootSyncEpoch = bootAfterSeq > 0 ? tl.syncEpoch : null;
          }
        }
      }
      final bootstrapOptions = KiteonBootstrapOptions(
        fetchThreads: true,
        fetchEngines: true,
        fetchWorkspaces: true,
        subscribeThreadId: bootSubscribeId,
        subscribeAfterSeq: bootAfterSeq,
        subscribeSyncEpoch: bootSyncEpoch,
        holdPushEventsUntilReleased: true,
      );

      final raceResult = await _connectWithRacing(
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
      // renamed the host while _connectWithRacing was in flight. Persist the host
      // BEFORE tearing down Demo Mode or exposing _client so a mid-saveHost
      // selectThread() or saveHost failure cannot race with bootstrap setup.
      final latestSaved = _savedHosts
              .where((h) => h.daemonIdentityPub == daemonIdentityPub)
              .firstOrNull ??
          existingSaved;
      final resolvedName =
          (latestSaved != null && latestSaved.daemonName.isNotEmpty)
              ? latestSaved.daemonName
              : (ready.daemonName.isNotEmpty
                  ? ready.daemonName
                  : (fallbackName ?? 'Kiteon Host'));
      final profile = HostProfile(
        daemonId: ready.daemonId,
        daemonName: resolvedName,
        url: url.trim(),
        relayUrl: effectiveRelayUrl,
        daemonIdentityPub: daemonIdentityPub,
        addedAt: latestSaved?.addedAt ?? DateTime.now().millisecondsSinceEpoch,
      );
      final alreadyFirstAndUnchanged = latestSaved != null &&
          _savedHosts.isNotEmpty &&
          _savedHosts.first.daemonIdentityPub == profile.daemonIdentityPub &&
          _savedHosts.first.daemonId == profile.daemonId &&
          _savedHosts.first.daemonName == profile.daemonName &&
          _savedHosts.first.url == profile.url &&
          _savedHosts.first.relayUrl == profile.relayUrl &&
          _savedHosts.first.addedAt == profile.addedAt;
      if (!alreadyFirstAndUnchanged) {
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
      _lastWinningTransportByHost[daemonIdentityPub] = raceResult.transport;

      _connectionState = KiteonConnectionState.connected;
      // Arm auto-reconnect as soon as E2EE handshake succeeds so a mid-sync
      // socket drop during listThreads/subscribeThread still recovers cleanly.
      _allowAutoReconnect = true;
      _autoReconnectAttempt = 0;
      _haltedByAuthError = false;
      // Notify immediately so UI transitions out of "Establishing E2EE..." before RPCs finish.
      _safeNotify();

      // Consume pipelined bootstrap responses (already in flight since
      // client_auth), falling back cleanly to live RPCs for test fakes or if
      // the selected thread changed mid-handshake.
      final boot = client.bootstrapHandles;
      final threadsFuture = boot?.threads ?? client.listThreads();
      final enginesFuture =
          _refreshEnginesBestEffort(client, epoch, preflight: boot?.engines);
      final workspacesFuture = _refreshWorkspacesBestEffort(client, epoch,
          preflight: boot?.workspaces);
      // Fire get_capabilities concurrently and allow a brief settle window so
      // responsive hosts populate capabilities before first paint without ever
      // blocking on legacy/minimal servers that ignore unknown RPCs.
      _capabilitiesPendingInitialSync = !isHostSwitch;
      final capabilitiesFuture = _refreshCapabilitiesBestEffort(
        client,
        epoch,
        notify: true,
        isReconnect: !isHostSwitch,
      );
      unawaited(capabilitiesFuture);
      final staleBootSubId = (boot?.subscribedThreadId != null &&
              boot!.subscribedThreadId != preSelected)
          ? boot.subscribedThreadId!
          : null;
      if (staleBootSubId != null) {
        unawaited(
            client.unsubscribeThread(staleBootSubId).catchError((Object _) {}));
      }
      var preSubSucceeded = false;
      Future<void>? preSubFuture;
      if (preSelected != null) {
        final matchingPreflightSub = (boot?.subscribedThreadId == preSelected)
            ? boot?.subscribeBatch
            : null;
        preSubFuture = _subscribeCurrentThread(
          preSelected,
          selectEpoch: syncSelectEpoch,
          preflightBatch: matchingPreflightSub,
        ).then((_) {
          preSubSucceeded = true;
        }).catchError((Object _) {
          // Handled cleanly after threadsFuture resolves (e.g. thread deleted on host).
        });
      }

      final previousThreads = _threads;
      final fetchedThreads = await threadsFuture;
      if (_disposed || epoch != _connectEpoch) return false;
      final mergedThreads =
          (preSelected != null && _subscribedThreads.contains(preSelected))
              ? fetchedThreads.map((t) {
                  if (t.threadId != preSelected) return t;
                  final live = _lastKnownThreadsById[preSelected];
                  if (live != null &&
                      (live.latestSeq > t.latestSeq ||
                          (live.latestSeq == t.latestSeq &&
                              live.updatedAt > t.updatedAt))) {
                    return live;
                  }
                  return t;
                }).toList(growable: false)
              : fetchedThreads;
      _threads = _mergeFetchedThreadsPreservingOffline(
        mergedThreads,
        previousThreads,
      );
      _syncWorkspaceMetadataIntoThreads();
      _reconcileThreadsForCompletions(_threads, detectCompletions: true);
      _safeNotify();

      await Future.wait<void>([
        enginesFuture,
        workspacesFuture,
        capabilitiesFuture.timeout(
          const Duration(milliseconds: 150),
          onTimeout: () {},
        ),
        if (preSubFuture != null) preSubFuture,
      ]);
      if (_disposed || epoch != _connectEpoch) return false;
      if (!client.isConnected) {
        throw KiteonClientException('Connection lost during sync',
            code: 'DISCONNECTED');
      }
      // Re-apply offline-connector preservation once capabilities settle so
      // threads from newly-offline connectors stay intact while genuinely
      // deleted threads on confirmed-online connectors are not kept artificially.
      _threads = _mergeFetchedThreadsPreservingOffline(
        mergedThreads,
        previousThreads,
      );
      _cleanupRemovedThreadsFromSync(previousThreads, _threads);

      // If a speculative preSubFuture completed after fetchedThreads for a thread
      // that was already absent from the authoritative thread list, strip any
      // re-upserted entry and unsubscribe cleanly before reconciliation.
      final preSelectedStillExists = preSelected != null &&
          _threads.any((t) => t.threadId == preSelected);
      final dropPushThreadIds = <String>{
        if (staleBootSubId != null) staleBootSubId,
      };
      if (preSelected != null &&
          !preSelectedStillExists &&
          _isThreadListAuthoritativeFor(
            preSelected,
            _lastKnownThreadsById[preSelected] ??
                previousThreads
                    .where((t) => t.threadId == preSelected)
                    .firstOrNull,
          )) {
        dropPushThreadIds.add(preSelected);
        _threads = _threads
            .where((t) => t.threadId != preSelected)
            .toList(growable: false);
        if (preSubSucceeded) {
          _subscribedThreads.remove(preSelected);
          unawaited(
              client.unsubscribeThread(preSelected).catchError((Object _) {}));
        }
      }

      // Release buffered T1 push updates AFTER all T0 directory snapshots have
      // been applied so newer thread_updated / thread_deleted / engines_updated /
      // workspaces_updated / event frames replay cleanly on top of baseline state.
      client.releaseBootstrapPushEvents(dropThreadIds: dropPushThreadIds);
      await Future<void>.microtask(() {});
      if (_disposed || epoch != _connectEpoch) return false;

      await _reconcileSelectedThreadAfterSync(
        client,
        epoch,
        syncSelectEpoch,
        previousThreads: previousThreads,
        alreadySubscribedThreadId:
            (preSubSucceeded && preSelectedStillExists) ? preSelected : null,
      );
      if (_disposed || epoch != _connectEpoch) return false;

      if (_connectingHostPub == daemonIdentityPub) _connectingHostPub = null;
      if (epoch == _connectEpoch) _inFlightConnectParams = null;
      _busy = false;
      _scheduleCacheSave();
      _safeNotify();
      final activeTid = _selectedThreadId;
      if (activeTid != null) {
        unawaited(_maybeDrainQueue(activeTid));
      }
      for (final pinnedTid in List<String>.of(_pinnedPaneThreadIds)) {
        if (pinnedTid != activeTid) {
          unawaited(_maybeDrainQueue(pinnedTid));
        }
      }
      _flushPendingNetworkChange();
      return true;
    } catch (err) {
      if (_connectingHostPub == daemonIdentityPub) _connectingHostPub = null;
      if (epoch == _connectEpoch) _inFlightConnectParams = null;
      if (client != null && !identical(_client, client)) {
        unawaited(client.dispose().catchError((Object _) {}));
      }
      if (_disposed || epoch != _connectEpoch) return false;
      final actualErr = err is _RaceConnectException ? err.cause : err;
      final errTransport =
          err is _RaceConnectException ? err.transport : null;
      _lastError = actualErr.toString();
      _busy = false;
      final nonRecoverable =
          _isNonRecoverableError(actualErr, transport: errTransport);
      if (nonRecoverable) {
        _haltedByAuthError = true;
        _allowAutoReconnect = false;
        _cancelAutoReconnect();
      }
      if (!_isDemoMode) {
        _connectionState = KiteonConnectionState.error;
        _activeTransport = ActiveTransportKind.none;
        _detachCurrentClient();
      }
      _safeNotify();
      if (!_isDemoMode && !nonRecoverable) {
        if (_hasPendingNetworkChange) {
          _flushPendingNetworkChange();
        } else {
          _scheduleAutoReconnectIfEligible();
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
      _abortActiveRace();
      _connectingHostPub = null;
      _inFlightConnectParams = null;
      _busy = false;
      if (isActiveTarget) {
        _allowAutoReconnect = false;
        _cancelAutoReconnect();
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
      _lastWinningTransportByHost.remove(daemonIdentityPub);
      _savedHosts = await _hostStore.removeHost(daemonIdentityPub);
      await _localCache?.removeHost(daemonIdentityPub);
      await _draftStore?.removeHost(daemonIdentityPub);
      await _sendQueueStore?.removeHost(daemonIdentityPub);
      await _readStateStore.removeHost(daemonIdentityPub);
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
      _lastWinningTransportByHost.remove(daemonIdentityPub);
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

  List<ThreadSummary> _reconcileFetchedWithLiveEvents(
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
        _mergeFetchedThreadsPreservingOffline(fetched, filteredPrevious);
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

  void _cleanupRemovedThreadsFromSync(
    List<ThreadSummary> previousThreads,
    List<ThreadSummary> nextThreads, {
    Set<String> skipThreadIds = const <String>{},
  }) {
    if (previousThreads.isEmpty) return;
    final liveIds = {for (final t in nextThreads) t.threadId};
    for (final prev in previousThreads) {
      final tid = prev.threadId;
      if (liveIds.contains(tid) || skipThreadIds.contains(tid)) continue;
      if (tid == _selectedThreadId || _pinnedPaneThreadIds.contains(tid)) {
        continue;
      }
      if (_isThreadListAuthoritativeFor(tid, prev)) {
        _cleanupDeletedThreadState(
          tid,
          preserveDraftAndQueue: usesArchiveDeleteSemanticsFor(prev),
        );
      }
    }
  }

  /// Lightweight pull-to-refresh: refreshes thread & engine lists over the
  /// existing E2EE socket when connected, or reconnects & syncs when offline.
  Future<void> refreshThreads() async {
    if (_disposed || _busy || _refreshing) return;
    final client = _client;
    if (client == null || !client.isConnected) {
      if (_isDemoMode || _activeHost != null) {
        await reconnectAndSync();
      } else if (_savedHosts.isNotEmpty) {
        await connectSavedHost(_savedHosts.first);
      }
      return;
    }
    _refreshing = true;
    final epoch = _connectEpoch;
    final syncSelectEpoch = _selectEpoch;
    final liveUpdates = <String, ThreadSummary>{};
    final liveDeletes = <String>{};
    _inFlightRefreshLiveUpdates = liveUpdates;
    _inFlightRefreshLiveDeletes = liveDeletes;
    try {
      final threadsFuture = client.listThreads();
      final enginesFuture = _refreshEnginesBestEffort(client, epoch);
      final workspacesFuture = _refreshWorkspacesBestEffort(client, epoch);
      final capabilitiesFuture =
          _refreshCapabilitiesBestEffort(client, epoch, notify: true);
      unawaited(capabilitiesFuture);
      final previousThreads = _threads;
      final list = await threadsFuture;
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return;
      }
      _threads = _reconcileFetchedWithLiveEvents(
        list,
        previousThreads,
        liveUpdates,
        liveDeletes,
      );
      _syncWorkspaceMetadataIntoThreads();
      _reconcileThreadsForCompletions(_threads, detectCompletions: true);
      _safeNotify();
      await Future.wait<void>([
        enginesFuture,
        workspacesFuture,
        capabilitiesFuture.timeout(
          const Duration(milliseconds: 150),
          onTimeout: () {},
        ),
      ]);
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return;
      }
      _threads = _reconcileFetchedWithLiveEvents(
        list,
        previousThreads,
        liveUpdates,
        liveDeletes,
      );
      _cleanupRemovedThreadsFromSync(
        previousThreads,
        _threads,
        skipThreadIds: liveDeletes,
      );
      _syncWorkspaceMetadataIntoThreads();
      await _reconcileSelectedThreadAfterSync(
        client,
        epoch,
        syncSelectEpoch,
        previousThreads: previousThreads,
      );
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return;
      }
      _scheduleCacheSave();
      _safeNotify();
    } catch (err) {
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) {
        return;
      }
      _lastError = err.toString();
      _safeNotify();
    } finally {
      if (identical(_inFlightRefreshLiveUpdates, liveUpdates)) {
        _inFlightRefreshLiveUpdates = null;
      }
      if (identical(_inFlightRefreshLiveDeletes, liveDeletes)) {
        _inFlightRefreshLiveDeletes = null;
      }
      _refreshing = false;
    }
  }

  Future<void> _reconcileSelectedThreadAfterSync(
    KiteonClient client,
    int connectEpoch,
    int syncSelectEpoch, {
    List<ThreadSummary> previousThreads = const [],
    String? alreadySubscribedThreadId,
  }) async {
    if (_disposed ||
        connectEpoch != _connectEpoch ||
        !identical(_client, client) ||
        _selectEpoch != syncSelectEpoch) {
      return;
    }
    final previousById = {
      for (final t in previousThreads) t.threadId: t,
    };
    final selected = _selectedThreadId;
    if (selected != null) {
      if (_threads.any((t) => t.threadId == selected)) {
        final matched = activeThread;
        final wsId = matched?.workspaceId?.trim();
        if (wsId != null && wsId.isNotEmpty) {
          _selectedWorkspaceId = wsId;
        }
        final cid = _connectorIdForThread(selected, matched);
        if (alreadySubscribedThreadId != selected &&
            !_offlineConnectorIds().contains(cid)) {
          await _subscribeCurrentThread(selected, selectEpoch: _selectEpoch);
        }
      } else {
        final prevSummary =
            previousById[selected] ?? _lastKnownThreadsById[selected];
        if (_isThreadListAuthoritativeFor(selected, prevSummary)) {
          _cleanupDeletedThreadState(
            selected,
            preserveDraftAndQueue: usesArchiveDeleteSemanticsFor(prevSummary),
          );
          final wsId = _selectedWorkspaceId;
          if (wsId != null) {
            if (_workspaces.any((w) => w.workspaceId == wsId)) {
              final siblings = threadsForWorkspace(wsId);
              if (siblings.isNotEmpty) {
                final nextId = siblings.first.threadId;
                final nextEpoch = ++_selectEpoch;
                _selectedThreadId = nextId;
                await _subscribeCurrentThread(nextId, selectEpoch: nextEpoch);
              }
            } else {
              _selectedWorkspaceId = null;
            }
          }
        }
      }
    }
    if (_disposed ||
        connectEpoch != _connectEpoch ||
        !identical(_client, client)) {
      return;
    }
    if (_pinnedPaneThreadIds.isNotEmpty) {
      final liveIds = {for (final t in _threads) t.threadId};
      final stalePinned = _pinnedPaneThreadIds
          .where((tid) =>
              !liveIds.contains(tid) &&
              _isThreadListAuthoritativeFor(
                  tid, previousById[tid] ?? _lastKnownThreadsById[tid]))
          .toList(growable: false);
      for (final tid in stalePinned) {
        final prevSummary = previousById[tid] ?? _lastKnownThreadsById[tid];
        _cleanupDeletedThreadState(
          tid,
          preserveDraftAndQueue: usesArchiveDeleteSemanticsFor(prevSummary),
        );
      }
      final offlineConnectors = _offlineConnectorIds();
      final toResubscribe = _pinnedPaneThreadIds
          .where((tid) =>
              liveIds.contains(tid) &&
              !offlineConnectors
                  .contains(_connectorIdForThread(tid, threadById(tid))) &&
              tid != _selectedThreadId &&
              tid != alreadySubscribedThreadId &&
              !_subscribedThreads.contains(tid))
          .toList(growable: false);
      if (toResubscribe.isNotEmpty) {
        await Future.wait(
          toResubscribe.map(
            (tid) => _subscribePinnedThread(
              tid,
              connectEpoch: connectEpoch,
              pinEpoch: _pinEpochByThread[tid] ?? 0,
            ),
          ),
        );
      }
    }
  }

  /// Battery-friendly disconnect used after the mobile background grace window.
  /// Preserves active host, threads, selected thread, and timelines so returning
  /// to foreground immediately triggers lossless `reconnectAndSync()`.
  Future<void> disconnectForBackground() async {
    if (_disposed || _isDemoMode) return;
    _connectEpoch += 1;
    _abortActiveRace();
    _cancelAutoReconnect();
    _hasPendingNetworkChange = false;
    _pendingNetworkChangeTransport = null;
    _busy = false;
    _activeTransport = ActiveTransportKind.none;
    _detachCurrentClient();
    _connectionState = KiteonConnectionState.disconnected;
    await _localCache?.flushAll();
    await _draftStore?.flush();
    await _readStateStore.flush();
    _safeNotify();
  }

  Future<void> disconnect() async {
    final disconnectEpoch = ++_connectEpoch;
    _abortActiveRace();
    _inFlightConnectParams = null;
    _selectEpoch += 1;
    _explicitlyDisconnected = true;
    _allowAutoReconnect = false;
    _cancelAutoReconnect();
    _hasPendingNetworkChange = false;
    _pendingNetworkChangeTransport = null;
    _lastError = null;
    _busy = false;
    _activeTransport = ActiveTransportKind.none;
    _detachCurrentClient();
    final wasDemo = _isDemoMode;
    if (wasDemo) {
      _isDemoMode = false;
      _resetHostWorkspaceState();
    } else {
      _threads = const [];
      _lastKnownThreadsById.clear();
      _preCloseActiveThreadIds.clear();
      _recentCancelByThread.clear();
      _lastCompletionNoticeByThread.clear();
      _workspaceHierarchySupported = false;
      _projects = const [];
      _workspaces = const [];
      _selectedWorkspaceId = null;
      _selectedThreadId = null;
      _pinnedPaneThreadIds.clear();
      _pinEpochByThread.clear();
      _timelines.clear();
      _timelineLru.clear();
      _usageSnapshot = null;
      _loadingUsage = false;
      _usageEpoch += 1;
      _backendCapabilities = null;
      _capabilitiesEpoch += 1;
      _capabilitiesRefreshInFlight = false;
      _capabilitiesRefreshPending = false;
      _capabilitiesPendingInitialSync = false;
    }
    _connectionState = KiteonConnectionState.disconnected;
    _safeNotify();
    if (wasDemo) {
      await _purgeDemoEphemeralState();
    } else {
      await _localCache?.flushAll();
      await _draftStore?.flush();
      await _readStateStore.flush();
      if (_disposed || _connectEpoch != disconnectEpoch) return;
    }
  }

  Future<bool> renameThread(String threadId, String title) async {
    final client = _client;
    final trimmed = title.trim();
    if (_disposed || trimmed.isEmpty) return false;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    _lastError = null;
    try {
      final updated =
          await client.renameThread(threadId: threadId, title: trimmed);
      if (_disposed || !identical(_client, client)) return false;
      _upsertThread(updated);
      _scheduleCacheSave();
      _safeNotify();
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      _lastError = err.toString();
      _safeNotify();
      return false;
    }
  }

  Future<bool> deleteThread(String threadId) async {
    final client = _client;
    if (_disposed || threadId.isEmpty) return false;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    _lastError = null;
    final targetThread =
        threadById(threadId) ?? _lastKnownThreadsById[threadId];
    final preserveDraftAndQueue = usesArchiveDeleteSemanticsFor(targetThread);
    try {
      await client.deleteThread(threadId);
      if (_disposed || !identical(_client, client)) return false;
      _onThreadDeleted(threadId, preserveDraftAndQueue: preserveDraftAndQueue);
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      _lastError = err.toString();
      _safeNotify();
      return false;
    }
  }

  Future<bool> probeEngineModels({String? engineId, bool force = false}) async {
    final client = _client;
    if (_disposed || client == null || !client.isConnected) return false;
    try {
      final catalog =
          await client.probeEngineModels(engineId: engineId, force: force);
      if (_disposed || !identical(_client, client)) return false;
      _availableEngines = catalog.engines;
      _defaultEngineId = catalog.defaultEngineId.isNotEmpty
          ? catalog.defaultEngineId
          : (catalog.engines.isNotEmpty ? catalog.engines.first.id : null);
      _safeNotify();
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      _lastError = err.toString();
      _safeNotify();
      return false;
    }
  }

  Future<bool> createThread(
    String cwd, {
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    final client = _client;
    if (_disposed) return false;
    if (_busy) {
      _lastError = 'Another operation is in progress';
      _safeNotify();
      return false;
    }
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    final reqWsId = workspaceId?.trim();
    final reqWsExisted = reqWsId != null &&
        reqWsId.isNotEmpty &&
        _workspaces.any((w) => w.workspaceId == reqWsId);
    _lastError = null;
    _busy = true;
    _safeNotify();
    try {
      final created = await client.createThread(
        cwd: cwd.trim(),
        engineId: engineId,
        modelId: modelId,
        title: title,
        workspaceId: reqWsId != null && reqWsId.isNotEmpty ? reqWsId : null,
      );
      if (_disposed || !identical(_client, client)) return false;
      final previous = _selectedThreadId;
      _upsertThread(created);
      final hostKey = _effectiveReadHostKey;
      if (hostKey != null && hostKey.isNotEmpty) {
        _readStateStore.markObservedEmpty(hostKey, created.threadId);
      }
      _scheduleCacheSave();
      final effectiveWsId = created.workspaceId ?? reqWsId;
      final vanishedMidFlight =
          reqWsExisted && !_workspaces.any((w) => w.workspaceId == reqWsId);
      if (!vanishedMidFlight &&
          effectiveWsId != null &&
          effectiveWsId.isNotEmpty) {
        _selectedWorkspaceId = effectiveWsId;
      } else {
        _selectedWorkspaceId = null;
      }
      final epoch = ++_selectEpoch;
      _selectedThreadId = created.threadId;
      // Transition UI to the new conversation immediately instead of waiting for subscribe_thread.
      _safeNotify();
      if (previous != null &&
          previous != created.threadId &&
          !_pinnedPaneThreadIds.contains(previous)) {
        _subscribedThreads.remove(previous);
        unawaited(client.unsubscribeThread(previous).catchError((Object _) {}));
      }
      await _subscribeCurrentThread(created.threadId, selectEpoch: epoch);
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      _lastError = err.toString();
      return false;
    } finally {
      if (!_disposed && identical(_client, client)) {
        _busy = false;
        _safeNotify();
        _flushPendingNetworkChange();
        if (!isConnected && !_isDemoMode) {
          _scheduleAutoReconnectIfEligible();
        }
      }
    }
  }

  Future<WorkspaceDescriptor?> createWorkspace({
    required String kind, // 'directory' | 'worktree'
    String? path,
    String? projectId,
    String? title,
    String? mode, // 'branch-off' | 'checkout'
    String? branchName,
    String? baseBranch,
  }) async {
    final client = _client;
    if (_disposed || _busy) return null;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return null;
    }
    _lastError = null;
    _busy = true;
    _safeNotify();
    WorkspaceDescriptor? created;
    try {
      created = await client.createWorkspace(
        kind: kind,
        path: path,
        projectId: projectId,
        title: title,
        mode: mode,
        branchName: branchName,
        baseBranch: baseBranch,
      );
      if (_disposed || !identical(_client, client)) return null;
      _workspaceHierarchySupported = true;
      _upsertWorkspaceLocal(created);
      _scheduleCacheSave();
    } catch (err) {
      if (_disposed || !identical(_client, client)) return null;
      _lastError = err.toString();
      return null;
    } finally {
      if (!_disposed && identical(_client, client)) {
        _busy = false;
        _safeNotify();
        _flushPendingNetworkChange();
        if (!isConnected && !_isDemoMode) {
          _scheduleAutoReconnectIfEligible();
        }
      }
    }
    if (!_disposed && identical(_client, client)) {
      await selectWorkspace(created.workspaceId);
    }
    return created;
  }

  Future<bool> renameWorkspace(String workspaceId, String title) async {
    final client = _client;
    final cleanId = workspaceId.trim();
    final trimmed = title.trim();
    if (_disposed || cleanId.isEmpty || trimmed.isEmpty) return false;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    _lastError = null;
    try {
      final updated =
          await client.renameWorkspace(workspaceId: cleanId, title: trimmed);
      if (_disposed || !identical(_client, client)) return false;
      _upsertWorkspaceLocal(updated);
      _threads = _threads
          .map((t) => t.workspaceId == cleanId
              ? t.copyWith(workspaceTitle: updated.title)
              : t)
          .toList(growable: false);
      _scheduleCacheSave();
      _safeNotify();
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      _lastError = err.toString();
      _safeNotify();
      return false;
    }
  }

  Future<bool> archiveWorkspace(String workspaceId) async {
    final client = _client;
    final cleanId = workspaceId.trim();
    if (_disposed || _busy || cleanId.isEmpty) return false;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    _lastError = null;
    _busy = true;
    _safeNotify();
    try {
      await client.archiveWorkspace(cleanId);
      if (_disposed || !identical(_client, client)) return false;
      _workspaces = _workspaces
          .where((w) => w.workspaceId != cleanId)
          .toList(growable: false);
      final removedThreadIds = _threads
          .where((t) => t.workspaceId == cleanId)
          .map((t) => t.threadId)
          .toList(growable: false);
      _threads = _threads
          .where((t) => t.workspaceId != cleanId)
          .toList(growable: false);
      for (final tid in removedThreadIds) {
        _cleanupDeletedThreadState(tid);
      }
      if (_selectedWorkspaceId == cleanId) {
        final danglingTid = _selectedThreadId;
        _selectEpoch += 1;
        _selectedWorkspaceId = null;
        _selectedThreadId = null;
        if (danglingTid != null && !_pinnedPaneThreadIds.contains(danglingTid)) {
          _subscribedThreads.remove(danglingTid);
          unawaited(
              client.unsubscribeThread(danglingTid).catchError((Object _) {}));
        }
      }
      _scheduleCacheSave();
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      _lastError = err.toString();
      return false;
    } finally {
      if (!_disposed && identical(_client, client)) {
        _busy = false;
        _safeNotify();
        _flushPendingNetworkChange();
        if (!isConnected && !_isDemoMode) {
          _scheduleAutoReconnectIfEligible();
        }
      }
    }
  }

  void _upsertWorkspaceLocal(WorkspaceDescriptor ws) {
    final next = <WorkspaceDescriptor>[
      ws,
      ..._workspaces.where((w) => w.workspaceId != ws.workspaceId),
    ]..sort((a, b) {
        final pinA = a.pinned ? 1 : 0;
        final pinB = b.pinned ? 1 : 0;
        if (pinA != pinB) return pinB.compareTo(pinA);
        final updA = a.updatedAt ?? a.createdAt ?? 0;
        final updB = b.updatedAt ?? b.createdAt ?? 0;
        if (updA != updB) return updB.compareTo(updA);
        return a.title.toLowerCase().compareTo(b.title.toLowerCase());
      });
    _workspaces = List.unmodifiable(next);

    final pid = ws.projectId?.trim();
    if (pid != null &&
        pid.isNotEmpty &&
        !_projects.any((p) => p.projectId == pid)) {
      final pname = (ws.projectName?.trim().isNotEmpty == true)
          ? ws.projectName!.trim()
          : workspaceLabelForCwd(ws.cwd, fallback: pid);
      final nextProjects = <ProjectDescriptor>[
        ..._projects,
        ProjectDescriptor(projectId: pid, name: pname, rootPath: ws.cwd),
      ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      _projects = List.unmodifiable(nextProjects);
    }
  }

  Future<bool> switchEngine(
    String targetEngineId, {
    String? modelId,
    bool includeHandoffContext = true,
    String? handoffNote,
  }) async {
    final client = _client;
    final threadId = _selectedThreadId;
    if (_disposed || _busy || _switchingEngine || threadId == null) {
      return false;
    }
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    final current = activeThread;
    if (current != null && current.activeEngineId == targetEngineId) {
      return false;
    }
    final timeline = _timelines[threadId];
    final effectiveStatus = (timeline != null && !timeline.isCachedPreview)
        ? timeline.status
        : current?.status;
    if (_drainingThreads.contains(threadId) ||
        effectiveStatus == 'running' ||
        effectiveStatus == 'waiting_permission') {
      _lastError =
          'TURN_IN_PROGRESS: Cannot switch engine while a turn is in progress';
      _safeNotify();
      return false;
    }

    final switchEpoch = ++_switchEngineEpoch;
    _switchingEngine = true;
    _lastError = null;
    _safeNotify();
    var switchedOk = false;
    try {
      final switched = await client.switchEngine(
        threadId: threadId,
        engineId: targetEngineId,
        modelId: modelId,
        includeHandoffContext: includeHandoffContext,
        handoffNote: handoffNote,
      );
      if (_disposed || !identical(_client, client)) return false;
      _upsertThread(switched.thread);
      _scheduleCacheSave();
      switchedOk = true;
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      _lastError = err.toString();
      return false;
    } finally {
      if (!_disposed && switchEpoch == _switchEngineEpoch) {
        _switchingEngine = false;
        _safeNotify();
        if (switchedOk && identical(_client, client)) {
          final tl = _timelines[threadId];
          if (tl != null &&
              tl.isCachedPreview &&
              _selectedThreadId == threadId) {
            unawaited(
                _subscribeCurrentThread(threadId, selectEpoch: _selectEpoch));
          } else {
            unawaited(_maybeDrainQueue(threadId));
          }
        }
      }
    }
  }

  Future<void> selectThread(String? threadId) async {
    final previous = _selectedThreadId;
    final epoch = ++_selectEpoch;
    _selectedThreadId = threadId;
    if (threadId == null) {
      _selectedWorkspaceId = null;
    } else {
      final matched = _threads.where((t) => t.threadId == threadId).firstOrNull;
      final wsId = matched?.workspaceId?.trim();
      _selectedWorkspaceId = (wsId != null && wsId.isNotEmpty) ? wsId : null;
      if (_timelines.containsKey(threadId)) {
        _touchTimelineLru(threadId);
      }
      if (isContentVisible) {
        final hostKey = _effectiveReadHostKey;
        if (hostKey != null && hostKey.isNotEmpty) {
          _readStateStore.markRead(hostKey, threadId);
        }
        unawaited(
          _notificationService
                  ?.cancelThreadNotifications(threadId)
                  .catchError((Object _) {}) ??
              Future<void>.value(),
        );
      }
    }
    _safeNotify();

    // Unsubscribe previous thread synchronously BEFORE any async disk cache read so
    // rapid tab switches (A -> B(disk) -> C) never leak thread A's subscription,
    // unless that thread remains pinned in another open multi-pane slot.
    final clientBeforeHydrate = _client;
    if (clientBeforeHydrate != null &&
        clientBeforeHydrate.isConnected &&
        previous != null &&
        previous != threadId &&
        !_pinnedPaneThreadIds.contains(previous)) {
      _subscribedThreads.remove(previous);
      unawaited(clientBeforeHydrate
          .unsubscribeThread(previous)
          .catchError((Object _) {}));
    }

    // Lazily hydrate from per-thread disk cache before subscribing (and offline)
    // whenever the host index indicates a cached blob exists on disk.
    if (threadId != null && _shouldLoadThreadFromCache(threadId)) {
      final hydrated = await _ensureThreadHydratedFromDisk(threadId);
      if (_disposed || epoch != _selectEpoch) return;
      if (hydrated != null) {
        _safeNotify();
      }
    }

    final client = _client;
    if (client == null || !client.isConnected) return;

    if (threadId != null) {
      // Multi-pane fast path: if this thread is already live-subscribed via a
      // pinned cockpit slot, skip redundant subscribe_thread RPC round-trips.
      final existingTimeline = _timelines[threadId];
      if (_pinnedPaneThreadIds.contains(threadId) &&
          _subscribedThreads.contains(threadId) &&
          existingTimeline != null &&
          !existingTimeline.isCachedPreview) {
        unawaited(_maybeDrainQueue(threadId));
        return;
      }
      try {
        await _subscribeCurrentThread(threadId, selectEpoch: epoch);
      } catch (err) {
        if (_disposed || !identical(_client, client) || epoch != _selectEpoch) {
          return;
        }
        _lastError = err.toString();
        _safeNotify();
      }
    }
  }

  /// Selects a workspace container by [workspaceId].
  /// - If the workspace has one or more tabs, focuses the highest-priority tab
  ///   (keeping the currently selected tab if it already belongs to this workspace).
  /// - If the workspace is empty, opens the workspace container with
  ///   `selectedThreadId == null` so the UI displays the empty-workspace view.
  Future<void> selectWorkspace(String? workspaceId) async {
    final cleanId = workspaceId?.trim();
    if (cleanId == null || cleanId.isEmpty) {
      await selectThread(null);
      return;
    }
    final tabs = threadsForWorkspace(cleanId);
    if (tabs.isNotEmpty) {
      final keepCurrent = _selectedThreadId != null &&
          tabs.any((t) => t.threadId == _selectedThreadId);
      final targetThreadId =
          keepCurrent ? _selectedThreadId! : tabs.first.threadId;
      _selectedWorkspaceId = cleanId;
      await selectThread(targetThreadId);
      // Ensure workspace selection sticks even if target thread metadata arrives later.
      if (!_disposed &&
          _selectedThreadId == targetThreadId &&
          _selectedWorkspaceId != cleanId) {
        _selectedWorkspaceId = cleanId;
        _safeNotify();
      }
      return;
    }

    // Do not enter a dangling empty-workspace state for an unknown/archived ID.
    if (!_workspaces.any((w) => w.workspaceId == cleanId)) {
      return;
    }

    final previous = _selectedThreadId;
    _selectEpoch += 1;
    _selectedWorkspaceId = cleanId;
    _selectedThreadId = null;
    _safeNotify();

    final client = _client;
    if (client != null &&
        client.isConnected &&
        previous != null &&
        !_pinnedPaneThreadIds.contains(previous)) {
      _subscribedThreads.remove(previous);
      unawaited(client.unsubscribeThread(previous).catchError((Object _) {}));
    }
  }

  /// Synchronizes the set of concurrently pinned multi-pane cockpit threads
  /// (ADR 0009). Pinned threads stay subscribed alongside [selectedThreadId],
  /// survive focus switches without redundant unsubscribe/re-subscribe churn,
  /// are protected from timeline LRU eviction, and automatically re-subscribe
  /// after reconnects.
  Future<void> setPinnedPaneThreads(Iterable<String> threadIds) async {
    if (_disposed) return;
    final nextSet = <String>{
      for (final raw in threadIds)
        if (raw.trim().isNotEmpty) raw.trim(),
    };
    final added = nextSet.difference(_pinnedPaneThreadIds);
    final removed = _pinnedPaneThreadIds.difference(nextSet);
    if (added.isEmpty && removed.isEmpty) return;

    _pinnedPaneThreadIds
      ..clear()
      ..addAll(nextSet);

    final client = _client;
    for (final tid in removed) {
      _pinEpochByThread[tid] = (_pinEpochByThread[tid] ?? 0) + 1;
      if (tid != _selectedThreadId) {
        _subscribedThreads.remove(tid);
        if (client != null && client.isConnected) {
          unawaited(client.unsubscribeThread(tid).catchError((Object _) {}));
        }
      }
    }
    for (final tid in added) {
      _pinEpochByThread[tid] = (_pinEpochByThread[tid] ?? 0) + 1;
      if (_timelines.containsKey(tid)) {
        _touchTimelineLru(tid);
      }
    }
    _safeNotify();

    if (added.isEmpty) return;
    final epoch = _connectEpoch;
    final pending = <Future<void>>[];
    for (final tid in added) {
      final pinEpoch = _pinEpochByThread[tid] ?? 0;
      if (client == null || !client.isConnected) {
        if (_shouldLoadThreadFromCache(tid)) {
          pending.add(
            _ensureThreadHydratedFromDisk(tid).then((hydrated) {
              if (!_disposed && hydrated != null) {
                _safeNotify();
              }
            }),
          );
        }
      } else if (!_subscribedThreads.contains(tid)) {
        pending.add(_subscribePinnedThread(
          tid,
          connectEpoch: epoch,
          pinEpoch: pinEpoch,
        ));
      }
    }
    if (pending.isNotEmpty) {
      await Future.wait(pending);
    }
  }

  Future<void> _subscribePinnedThread(
    String threadId, {
    required int connectEpoch,
    required int pinEpoch,
  }) async {
    final client = _client;
    bool isStillValid() =>
        !_disposed &&
        identical(_client, client) &&
        connectEpoch == _connectEpoch &&
        _pinnedPaneThreadIds.contains(threadId) &&
        (_pinEpochByThread[threadId] ?? 0) == pinEpoch;

    if (client == null || !client.isConnected || !isStillValid()) {
      return;
    }
    if (_shouldLoadThreadFromCache(threadId)) {
      final hydrated = await _ensureThreadHydratedFromDisk(threadId);
      if (!isStillValid()) {
        return;
      }
      if (hydrated != null) {
        _safeNotify();
      }
    }
    final state = _timelines.putIfAbsent(
        threadId, () => ThreadTimelineState(threadId: threadId));
    _touchTimelineLru(threadId);
    final canUseCachedSeq = state.isCachedPreview &&
        state.canResumeIncremental &&
        state.lastSeq > 0 &&
        state.syncEpoch != null;
    final afterSeq =
        (!state.isCachedPreview || canUseCachedSeq) ? state.lastSeq : 0;
    final syncEpoch = afterSeq > 0 ? state.syncEpoch : null;

    final loadToken = Object();
    final tokens = _loadingThreadTokens.putIfAbsent(threadId, () => <Object>{});
    final becameLoading = tokens.isEmpty;
    tokens.add(loadToken);
    var clearedLoading = false;
    void finishLoading({required bool notifyIfRemoved}) {
      if (clearedLoading) return;
      clearedLoading = true;
      final activeTokens = _loadingThreadTokens[threadId];
      if (activeTokens == null || !activeTokens.remove(loadToken)) return;
      if (activeTokens.isEmpty) {
        _loadingThreadTokens.remove(threadId);
        if (notifyIfRemoved) {
          _safeNotify();
        }
      }
    }

    if (becameLoading) {
      _safeNotify();
    }
    try {
      SyncBatch batch;
      var attempt = 0;
      while (true) {
        batch = await client.subscribeThread(
          threadId,
          afterSeq: afterSeq,
          syncEpoch: syncEpoch,
        );
        if (batch.historyError == null) break;
        if (attempt > 0 || !isStillValid()) {
          break;
        }
        attempt += 1;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (_disposed ||
          !identical(_client, client) ||
          connectEpoch != _connectEpoch) {
        finishLoading(notifyIfRemoved: true);
        return;
      }
      if (!isStillValid()) {
        if (!_pinnedPaneThreadIds.contains(threadId) &&
            _selectedThreadId != threadId) {
          _subscribedThreads.remove(threadId);
          unawaited(
              client.unsubscribeThread(threadId).catchError((Object _) {}));
        }
        finishLoading(notifyIfRemoved: true);
        return;
      }
      if (batch.historyError != null) {
        _subscribedThreads.remove(threadId);
        unawaited(client.unsubscribeThread(threadId).catchError((Object _) {}));
        _applySyncBatchOnce(batch);
        return;
      }
      _subscribedThreads.add(threadId);
      final alreadyApplied = identical(_lastAppliedBatch, batch);
      finishLoading(notifyIfRemoved: alreadyApplied);
      _applySyncBatchOnce(batch);
      if (alreadyApplied &&
          batch.thread.status == 'idle' &&
          (batch.threadId == _selectedThreadId ||
              _pinnedPaneThreadIds.contains(batch.threadId))) {
        unawaited(_maybeDrainQueue(batch.threadId));
      }
    } catch (err) {
      if (_disposed ||
          !identical(_client, client) ||
          connectEpoch != _connectEpoch) {
        return;
      }
      _lastError = err.toString();
      _safeNotify();
    } finally {
      finishLoading(notifyIfRemoved: true);
    }
  }

  Future<SyncBatch> _subscribeWithHistoryRetry(
    KiteonClient client,
    String threadId, {
    required int afterSeq,
    required String? syncEpoch,
    required int selectEpoch,
  }) async {
    var attempt = 0;
    while (true) {
      final batch = await client.subscribeThread(
        threadId,
        afterSeq: afterSeq,
        syncEpoch: syncEpoch,
      );
      if (batch.historyError == null) {
        if (attempt > 0) {
          _lastError = null;
          _safeNotify();
        }
        return batch;
      }
      final failed = batch;
      if (attempt > 0 ||
          _disposed ||
          !identical(_client, client) ||
          selectEpoch != _selectEpoch) {
        return failed;
      }
      attempt += 1;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  Future<void> _subscribeCurrentThread(
    String threadId, {
    required int selectEpoch,
    Future<SyncBatch>? preflightBatch,
  }) async {
    final client = _client;
    if (_disposed ||
        client == null ||
        !client.isConnected ||
        selectEpoch != _selectEpoch) {
      return;
    }
    if (preflightBatch == null && _shouldLoadThreadFromCache(threadId)) {
      final hydrated = await _ensureThreadHydratedFromDisk(threadId);
      if (_disposed ||
          !identical(_client, client) ||
          selectEpoch != _selectEpoch) {
        return;
      }
      if (hydrated != null) {
        _safeNotify();
      }
    }
    final state = _timelines.putIfAbsent(
        threadId, () => ThreadTimelineState(threadId: threadId));
    _touchTimelineLru(threadId);
    final canUseCachedSeq = state.isCachedPreview &&
        state.canResumeIncremental &&
        state.lastSeq > 0 &&
        state.syncEpoch != null;
    final afterSeq =
        (!state.isCachedPreview || canUseCachedSeq) ? state.lastSeq : 0;
    final syncEpoch = afterSeq > 0 ? state.syncEpoch : null;
    // Use a per-invocation unique token so a stale call finishing after
    // disconnect/reconnect can never clear a newer subscription's loading flag.
    final loadToken = Object();
    final tokens = _loadingThreadTokens.putIfAbsent(threadId, () => <Object>{});
    final becameLoading = tokens.isEmpty;
    tokens.add(loadToken);
    var clearedLoading = false;
    void finishLoading({required bool notifyIfRemoved}) {
      if (clearedLoading) return;
      clearedLoading = true;
      final activeTokens = _loadingThreadTokens[threadId];
      if (activeTokens == null || !activeTokens.remove(loadToken)) return;
      if (activeTokens.isEmpty) {
        _loadingThreadTokens.remove(threadId);
        if (notifyIfRemoved) {
          _safeNotify();
        }
      }
    }

    if (becameLoading) {
      _safeNotify();
    }
    try {
      SyncBatch batch;
      if (preflightBatch != null) {
        batch = await preflightBatch;
        if (_disposed ||
            !identical(_client, client) ||
            selectEpoch != _selectEpoch) {
          finishLoading(notifyIfRemoved: true);
          return;
        }
        if (batch.historyError != null) {
          batch = await _subscribeWithHistoryRetry(
            client,
            threadId,
            afterSeq: afterSeq,
            syncEpoch: syncEpoch,
            selectEpoch: selectEpoch,
          );
        }
      } else {
        batch = await _subscribeWithHistoryRetry(
          client,
          threadId,
          afterSeq: afterSeq,
          syncEpoch: syncEpoch,
          selectEpoch: selectEpoch,
        );
      }
      if (_disposed ||
          !identical(_client, client) ||
          selectEpoch != _selectEpoch) {
        finishLoading(notifyIfRemoved: true);
        return;
      }
      if (batch.historyError != null) {
        _subscribedThreads.remove(threadId);
        unawaited(client.unsubscribeThread(threadId).catchError((Object _) {}));
        _applySyncBatchOnce(batch);
        return;
      }
      _subscribedThreads.add(threadId);
      final alreadyApplied = identical(_lastAppliedBatch, batch);
      finishLoading(notifyIfRemoved: alreadyApplied);
      _applySyncBatchOnce(batch);
      // On real daemons, `sync_batch` arrives on the broadcast stream BEFORE
      // `subscribeThread()` resolves — at that instant `_subscribedThreads` did
      // not yet contain `threadId`, so `_applySyncBatchOnce` skipped auto-drain.
      // Always re-evaluate queue drain once subscription is confirmed active.
      if (alreadyApplied &&
          batch.thread.status == 'idle' &&
          (batch.threadId == _selectedThreadId ||
              _pinnedPaneThreadIds.contains(batch.threadId))) {
        unawaited(_maybeDrainQueue(batch.threadId));
      }
    } finally {
      finishLoading(notifyIfRemoved: true);
    }
  }

  void _applySyncBatchOnce(SyncBatch batch) {
    if (batch.historyError != null) {
      _lastError = batch.historyError;
      _safeNotify();
      return;
    }
    if (identical(_lastAppliedBatch, batch)) return;
    _lastAppliedBatch = batch;
    final state = _timelines.putIfAbsent(
        batch.threadId, () => ThreadTimelineState(threadId: batch.threadId));
    final prevSummary = _lastKnownThreadsById[batch.threadId];
    final prevWasPreview = state.isCachedPreview;
    final prevLastSeq = state.lastSeq;
    final prevSyncEpoch = state.syncEpoch;
    final prevTitle = state.title;
    final prevStatus = state.status;
    state.applySyncBatch(batch);
    _touchTimelineLru(batch.threadId);
    _upsertThread(batch.thread);
    if (batch.thread.status == 'running') {
      _clearTurnTrackingForActiveRun(batch.threadId);
    } else if (batch.thread.status == 'idle') {
      EventRecord? lastTurnCompleted;
      for (final ev in batch.events) {
        if (ev.kind == 'turn_completed' && ev.seq > prevLastSeq) {
          lastTurnCompleted = ev;
        }
      }
      final wasActive = prevSummary != null &&
          (prevSummary.status == 'running' ||
              prevSummary.status == 'waiting_permission');
      final hasIncrementalCompletion =
          prevLastSeq > 0 && lastTurnCompleted != null;
      if (wasActive || hasIncrementalCompletion) {
        final rawStop = lastTurnCompleted?.payload['stopReason'];
        final stopReason = rawStop is String ? rawStop : 'end_turn';
        final effectiveSeq = lastTurnCompleted?.seq ?? batch.thread.latestSeq;
        _handleThreadTurnCompleted(
          threadId: batch.threadId,
          seq: effectiveSeq,
          updatedAt: batch.thread.updatedAt,
          threadTitle:
              batch.thread.title.isNotEmpty ? batch.thread.title : state.title,
          workspaceTitle: batch.thread.workspaceTitle,
          stopReason: stopReason,
        );
      }
      final readHostKey = _effectiveReadHostKey;
      if (readHostKey != null && readHostKey.isNotEmpty) {
        final hasConversation = state.entries
            .any((e) => e.kind != TimelineEntryKind.segmentDivider);
        if (hasConversation) {
          if (!_readStateStore.isUnread(readHostKey, batch.threadId)) {
            _readStateStore.markCompletedRead(readHostKey, batch.threadId);
          }
        } else {
          _readStateStore.markObservedEmpty(readHostKey, batch.threadId);
        }
      }
    }
    final hostKey = _activeHost?.daemonIdentityPub;
    final missingOnDisk = hostKey != null &&
        hostKey.isNotEmpty &&
        _localCache != null &&
        !_localCache.hasCachedTimeline(hostKey, batch.threadId);
    final timelineMutated = prevWasPreview ||
        missingOnDisk ||
        batch.fullReset ||
        batch.events.isNotEmpty ||
        state.lastSeq != prevLastSeq ||
        state.syncEpoch != prevSyncEpoch ||
        state.title != prevTitle ||
        state.status != prevStatus;
    _scheduleCacheSave(dirtyThreadId: timelineMutated ? batch.threadId : null);
    _safeNotify();
    if (batch.thread.status == 'idle' &&
        (batch.threadId == _selectedThreadId ||
            _pinnedPaneThreadIds.contains(batch.threadId)) &&
        _subscribedThreads.contains(batch.threadId)) {
      unawaited(_maybeDrainQueue(batch.threadId));
    }
  }

  /// Loads the next older page of history for [threadId] (or the currently
  /// selected thread) on demand and prepends it to the live timeline without
  /// blocking initial render.
  Future<bool> loadOlderHistory([String? threadId]) async {
    final tid = threadId ?? _selectedThreadId;
    final client = _client;
    if (_disposed ||
        tid == null ||
        tid.isEmpty ||
        client == null ||
        !client.isConnected) {
      return false;
    }
    if (_loadingOlderHistoryTokens.containsKey(tid)) return false;
    final timeline = _timelines[tid];
    if (timeline == null ||
        timeline.isCachedPreview ||
        !timeline.hasOlderHistory) {
      return false;
    }
    var cursor = timeline.olderHistoryCursor;
    if (cursor == null || cursor.isEmpty) return false;

    final startConnectEpoch = _connectEpoch;
    final startDeleteEpoch = _threadDeleteEpoch;
    final expectedEpoch = timeline.syncEpoch;
    final startResetGen = timeline.resetGeneration;
    final loadToken = Object();
    _loadingOlderHistoryTokens[tid] = loadToken;
    _safeNotify();
    bool isStale() =>
        _disposed ||
        !identical(_client, client) ||
        _connectEpoch != startConnectEpoch ||
        _threadDeleteEpoch != startDeleteEpoch ||
        !identical(_timelines[tid], timeline) ||
        timeline.resetGeneration != startResetGen ||
        timeline.syncEpoch != expectedEpoch;
    var loadedAny = false;
    try {
      // Skip up to 5 empty/filtered/metadata-only upstream pages in one user
      // action so tapping or scrolling to top always produces visible earlier
      // messages or reaches origin.
      for (var step = 0; step < 5; step += 1) {
        final page = await client.getThreadHistory(
          tid,
          cursor!,
          syncEpoch: expectedEpoch,
        );
        if (isStale() || timeline.olderHistoryCursor != cursor) {
          return false;
        }
        final prevEntries = timeline.entries;
        final prevCount = prevEntries.length;
        final prevFirst = prevEntries.isNotEmpty ? prevEntries.first : null;
        final accepted = timeline.prependOlderHistoryPage(page);
        if (!accepted) {
          // Timeline epoch shifted while paging: resync cleanly from current tail.
          if (_selectedThreadId == tid) {
            unawaited(_subscribeCurrentThread(tid, selectEpoch: _selectEpoch));
          } else if (_pinnedPaneThreadIds.contains(tid)) {
            unawaited(_subscribePinnedThread(
              tid,
              connectEpoch: _connectEpoch,
              pinEpoch: _pinEpochByThread[tid] ?? 0,
            ));
          }
          return false;
        }
        final nextEntries = timeline.entries;
        final visibleChanged = nextEntries.length != prevCount ||
            (nextEntries.isNotEmpty &&
                !identical(nextEntries.first, prevFirst));
        if (visibleChanged) {
          loadedAny = true;
          break;
        }
        if (!page.hasOlder) {
          loadedAny = true;
          break;
        }
        final nextCursor = page.nextCursor;
        if (nextCursor == null || nextCursor.isEmpty || nextCursor == cursor) {
          break;
        }
        cursor = nextCursor;
      }
      if (loadedAny) {
        _scheduleCacheSave(dirtyThreadId: tid);
      }
      return loadedAny;
    } catch (err) {
      if (isStale()) return false;
      if (err is KiteonClientException && err.code == 'SYNC_EPOCH_CHANGED') {
        if (_selectedThreadId == tid) {
          unawaited(_subscribeCurrentThread(tid, selectEpoch: _selectEpoch));
        } else if (_pinnedPaneThreadIds.contains(tid)) {
          unawaited(_subscribePinnedThread(
            tid,
            connectEpoch: _connectEpoch,
            pinEpoch: _pinEpochByThread[tid] ?? 0,
          ));
        }
        return false;
      }
      _lastError = err.toString();
      return false;
    } finally {
      if (identical(_loadingOlderHistoryTokens[tid], loadToken)) {
        _loadingOlderHistoryTokens.remove(tid);
        if (!_disposed) {
          _safeNotify();
        }
      }
    }
  }

  Future<bool> sendPrompt(
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? threadId,
  }) async {
    final client = _client;
    final targetThreadId = threadId ?? _selectedThreadId;
    final trimmed = text.trim();
    if (_disposed ||
        targetThreadId == null ||
        (trimmed.isEmpty && attachments.isEmpty)) {
      return false;
    }
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    final targetThread = threadById(targetThreadId);
    final canAttach = targetThread != null
        ? supportsImageAttachmentsFor(targetThread)
        : supportsImageAttachments;
    if (!canAttach && attachments.isNotEmpty) {
      _lastError = 'Image attachments are not supported by this backend';
      _safeNotify();
      return false;
    }
    _lastError = null;
    _clearTurnTrackingForActiveRun(targetThreadId, clearCancel: true);
    _safeNotify();
    try {
      await client.sendPrompt(targetThreadId, trimmed,
          attachments: attachments);
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      _lastError = err.toString();
      _safeNotify();
      return false;
    }
  }

  Future<QueuedPrompt?> enqueuePrompt(
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? threadId,
  }) async {
    final queue = _sendQueueStore;
    final hostKey = activeHostKey;
    final targetThreadId = threadId ?? _selectedThreadId;
    final trimmed = text.trim();
    if (_disposed ||
        queue == null ||
        hostKey == null ||
        targetThreadId == null) {
      return null;
    }
    if (trimmed.isEmpty && attachments.isEmpty) return null;
    return queue.enqueue(
      hostKey: hostKey,
      threadId: targetThreadId,
      text: trimmed,
      attachments: attachments,
    );
  }

  /// Manually triggers draining the next queued prompt when connected and idle.
  Future<void> triggerQueueDrain([String? threadId]) {
    final tid = threadId ?? _selectedThreadId;
    if (tid == null) return Future<void>.value();
    return _maybeDrainQueue(tid);
  }

  Future<void> _maybeDrainQueue(String threadId) async {
    final queue = _sendQueueStore;
    final hostKey = activeHostKey;
    final client = _client;
    if (_disposed ||
        queue == null ||
        hostKey == null ||
        client == null ||
        !client.isConnected) {
      return;
    }
    if (!(_isAutoDrainEnabled?.call() ?? true)) return;
    if (_switchingEngine || _drainingThreads.contains(threadId)) return;

    final timeline = _timelines[threadId];
    // Require an actively subscribed, live-synced timeline and idle thread
    // summary so we never drain into an unsubscribed or already-running thread.
    if (!_subscribedThreads.contains(threadId) ||
        timeline == null ||
        timeline.isCachedPreview ||
        timeline.status != 'idle' ||
        timeline.pendingPermissions.isNotEmpty) {
      return;
    }
    final summary = _threads.where((t) => t.threadId == threadId).firstOrNull;
    if (summary != null && summary.status != 'idle') {
      return;
    }
    if (queue.itemsFor(hostKey, threadId).isEmpty) return;

    bool shouldRequeueForHost() {
      if (_disposed) return false;
      final hostStillExists = hostKey == 'demo'
          ? _isDemoMode
          : _savedHosts.any((h) => h.daemonIdentityPub == hostKey);
      if (!hostStillExists) return false;
      // If still on the same host, do not resurrect a prompt for an authoritatively deleted thread.
      if (activeHostKey == hostKey &&
          !_threads.any((t) => t.threadId == threadId) &&
          _isThreadListAuthoritativeFor(
            threadId,
            _lastKnownThreadsById[threadId],
          )) {
        return false;
      }
      return true;
    }

    _drainingThreads.add(threadId);
    var sentSuccessfully = false;
    try {
      final next = queue.peekFirst(hostKey, threadId);
      if (next == null) return;
      // Re-check connection & thread existence BEFORE wire transmission;
      // keep item durable in queue across disconnects unless host/thread was deleted.
      if (_disposed || !identical(_client, client) || !client.isConnected) {
        if (!shouldRequeueForHost()) {
          await queue.remove(next.id);
        }
        return;
      }
      final targetThread =
          _threads.where((t) => t.threadId == threadId).firstOrNull;
      if (targetThread == null) {
        if (!shouldRequeueForHost()) {
          await queue.remove(next.id);
        }
        return;
      }
      if (_offlineConnectorIds()
          .contains(_connectorIdForThread(threadId, targetThread))) {
        return;
      }
      if (_capabilitiesPendingInitialSync && next.attachments.isNotEmpty) {
        // Wait for post-reconnect capabilities refresh to settle before deciding
        // whether queued image attachments can be transmitted to the active backend.
        return;
      }
      if (!supportsImageAttachmentsFor(targetThread) &&
          next.attachments.isNotEmpty) {
        if (!_disposed && identical(_client, client)) {
          _lastError = 'Image attachments are not supported by this backend';
          _safeNotify();
        }
        return;
      }
      try {
        _clearTurnTrackingForActiveRun(threadId, clearCancel: true);
        await client.sendPrompt(
          threadId,
          next.text,
          attachments: next.attachments,
          clientMessageId: next.clientMessageId,
        );
        await queue.remove(next.id);
        sentSuccessfully = true;
      } catch (err) {
        if (err is KiteonClientException &&
            (err.code == 'TURN_IN_PROGRESS' ||
                err.code == 'NOT_CONNECTED' ||
                err.code == 'DISCONNECTED' ||
                err.code == 'CONNECTOR_OFFLINE' ||
                err.code == 'TIMEOUT')) {
          if (!shouldRequeueForHost()) {
            await queue.remove(next.id);
          }
          return;
        }
        await queue.remove(next.id);
        if (!_disposed && identical(_client, client)) {
          _lastError = err.toString();
          _safeNotify();
        }
      }
    } finally {
      _drainingThreads.remove(threadId);
      // If sendPrompt completed synchronously (e.g. Demo mode or instant turn),
      // the turn_completed event fired while `_drainingThreads` still guarded
      // this thread — schedule one follow-up check so remaining queued items drain.
      if (sentSuccessfully &&
          !_disposed &&
          identical(_client, client) &&
          client.isConnected &&
          queue.itemsFor(hostKey, threadId).isNotEmpty) {
        unawaited(Future<void>.microtask(() => _maybeDrainQueue(threadId)));
      }
    }
  }

  Future<void> cancelTurn([String? threadId]) async {
    final client = _client;
    final targetThreadId = threadId ?? _selectedThreadId;
    if (_disposed || targetThreadId == null) return;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return;
    }
    final curSeq = _threads
            .where((t) => t.threadId == targetThreadId)
            .firstOrNull
            ?.latestSeq ??
        _timelines[targetThreadId]?.lastSeq ??
        0;
    final cancelRecord = (
      atMs: DateTime.now().millisecondsSinceEpoch,
      seq: curSeq,
    );
    _recentCancelByThread[targetThreadId] = cancelRecord;
    try {
      await client.cancelTurn(targetThreadId);
    } catch (err) {
      if (_recentCancelByThread[targetThreadId] == cancelRecord) {
        _recentCancelByThread.remove(targetThreadId);
      }
      if (_disposed || !identical(_client, client)) return;
      _lastError = err.toString();
      _safeNotify();
    }
  }

  Future<bool> replyPermission({
    required String requestId,
    required String outcome,
    String? optionId,
    Map<String, Object?>? answers,
    Map<String, Object?>? updatedInput,
    String? message,
    String? threadId,
  }) async {
    final client = _client;
    final targetThreadId = threadId ?? _selectedThreadId;
    if (_disposed || targetThreadId == null) return false;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    try {
      await client.replyPermission(
        threadId: targetThreadId,
        requestId: requestId,
        outcome: outcome,
        optionId: optionId,
        answers: answers,
        updatedInput: updatedInput,
        message: message,
      );
      _cancelResolvedPermissionNotifications(targetThreadId, requestId);
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      final msg = err.toString();
      _lastError = msg;
      _safeNotify();
      if (msg.contains('ALREADY_RESOLVED')) {
        _cancelResolvedPermissionNotifications(targetThreadId, requestId);
        if (_selectedThreadId == targetThreadId) {
          unawaited(_subscribeCurrentThread(targetThreadId,
              selectEpoch: _selectEpoch));
        } else if (_pinnedPaneThreadIds.contains(targetThreadId)) {
          unawaited(_subscribePinnedThread(
            targetThreadId,
            connectEpoch: _connectEpoch,
            pinEpoch: _pinEpochByThread[targetThreadId] ?? 0,
          ));
        }
      }
      return false;
    }
  }

  Future<void> setMode(String modeId, {String? threadId}) async {
    final client = _client;
    final targetThreadId = threadId ?? _selectedThreadId;
    if (_disposed || targetThreadId == null) return;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return;
    }
    try {
      await client.setMode(targetThreadId, modeId);
    } catch (err) {
      if (_disposed || !identical(_client, client)) return;
      _lastError = err.toString();
      _safeNotify();
    }
  }

  Future<void> setConfigOption(
    String configId,
    String value, {
    String? threadId,
  }) async {
    final client = _client;
    final targetThreadId = threadId ?? _selectedThreadId;
    if (_disposed || targetThreadId == null) return;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return;
    }
    try {
      await client.setConfigOption(targetThreadId, configId, value);
    } catch (err) {
      if (_disposed || !identical(_client, client)) return;
      _lastError = err.toString();
      _safeNotify();
    }
  }

  void _onEvent(EventRecord event) {
    final existing = _timelines[event.threadId];
    final isTracked = existing != null ||
        _subscribedThreads.contains(event.threadId) ||
        _pinnedPaneThreadIds.contains(event.threadId) ||
        event.threadId == _selectedThreadId;
    if (!isTracked) {
      final hostKey = _activeHost?.daemonIdentityPub;
      if (!_isDemoMode &&
          hostKey != null &&
          hostKey.isNotEmpty &&
          _localCache != null &&
          _localCache.hasCachedTimeline(hostKey, event.threadId)) {
        // Drop late trailing events for unsubscribed threads already cached on disk
        // so a single post-unsubscribe frame never overwrites a full cached history.
        return;
      }
    }
    final state = existing ??
        _timelines.putIfAbsent(event.threadId,
            () => ThreadTimelineState(threadId: event.threadId));
    final hadEntriesBefore = state.entryCount > 0;
    if (state.applyEvent(event)) {
      _touchTimelineLru(event.threadId);
      final isStreamChunk =
          event.kind == 'message_chunk' || event.kind == 'thought_chunk';
      _scheduleCacheSave(
        dirtyThreadId: isTracked ? event.threadId : null,
        streaming: isStreamChunk,
      );
      if (isStreamChunk) {
        if (event.threadId == _selectedThreadId ||
            _pinnedPaneThreadIds.contains(event.threadId)) {
          _scheduleStreamNotify();
        } else if (!hadEntriesBefore && state.entryCount > 0) {
          _safeNotify();
        }
      } else {
        _safeNotify();
      }

      final matchedSummary =
          _threads.where((t) => t.threadId == event.threadId).firstOrNull;
      final threadTitle = state.title.isNotEmpty
          ? state.title
          : (matchedSummary?.title ?? 'Kiteon');

      if (event.kind == 'user_message' ||
          event.kind == 'assistant_delta' ||
          event.kind == 'tool_call') {
        if (state.status == 'running') {
          _clearTurnTrackingForActiveRun(
            event.threadId,
            clearCancel: event.kind == 'user_message',
          );
        }
      } else if (event.kind == 'permission_request') {
        final reqId = event.payload['requestId'];
        final permTitle = event.payload['title'];
        if (reqId is String && reqId.isNotEmpty) {
          unawaited(
            _notificationService?.notifyPermissionRequired(
              threadId: event.threadId,
              requestId: reqId,
              threadTitle: threadTitle,
              permissionTitle: permTitle is String ? permTitle : '',
              hostKey: activeHostKey,
            ),
          );
        }
      } else if (event.kind == 'turn_completed') {
        final stopReason = event.payload['stopReason'] is String
            ? event.payload['stopReason']! as String
            : 'end_turn';
        _handleThreadTurnCompleted(
          threadId: event.threadId,
          seq: event.seq,
          updatedAt: matchedSummary?.updatedAt ?? event.ts,
          threadTitle: threadTitle,
          workspaceTitle: matchedSummary?.workspaceTitle,
          stopReason: stopReason,
        );
        unawaited(_maybeDrainQueue(event.threadId));
      }
    }
  }

  void _onSyncBatch(SyncBatch batch) {
    _applySyncBatchOnce(batch);
  }

  void _onThreadUpdated(ThreadSummary thread) {
    final prev = _lastKnownThreadsById[thread.threadId];
    _upsertThread(thread);
    final cid = thread.connectorId;
    if (cid != null &&
        cid.isNotEmpty &&
        connectorForThread(thread)?.isOnline != true &&
        _client != null) {
      _scheduleCapabilitiesRefresh(_client!, _connectEpoch);
    }
    _scheduleCacheSave();
    final autoFocusIntoEmptyWs = _selectedWorkspaceId != null &&
        _selectedThreadId == null &&
        thread.workspaceId == _selectedWorkspaceId;
    if (thread.status == 'running') {
      _clearTurnTrackingForActiveRun(thread.threadId);
    } else if (thread.status == 'waiting_permission' &&
        prev?.status != 'waiting_permission' &&
        !_subscribedThreads.contains(thread.threadId)) {
      final cleanTitle =
          thread.title.trim().isNotEmpty ? thread.title.trim() : 'Kiteon';
      unawaited(
        _notificationService?.notifyPermissionRequired(
          threadId: thread.threadId,
          requestId: 'status_${thread.threadId}_${thread.updatedAt}',
          threadTitle: cleanTitle,
          permissionTitle: '',
          hostKey: _effectiveReadHostKey,
          dedupToken:
              'status:${thread.threadId}:${thread.latestSeq}:${thread.updatedAt}',
        ),
      );
    } else if (thread.status == 'idle' &&
        prev != null &&
        (prev.status == 'running' || prev.status == 'waiting_permission')) {
      _handleThreadTurnCompleted(
        threadId: thread.threadId,
        seq: thread.latestSeq,
        updatedAt: thread.updatedAt,
        threadTitle: thread.title,
        workspaceTitle: thread.workspaceTitle,
        stopReason: 'end_turn',
      );
    }
    _safeNotify();
    if (autoFocusIntoEmptyWs) {
      unawaited(selectThread(thread.threadId));
      return;
    }
    if (thread.status == 'idle') {
      unawaited(_maybeDrainQueue(thread.threadId));
    }
  }

  static bool _isCancelledStopReason(String? stopReason) {
    if (stopReason == null) return false;
    final norm = stopReason.trim().toLowerCase();
    return norm == 'cancelled' || norm == 'canceled';
  }

  bool _isRecentlyCancelled(String threadId, int nowMs) {
    final cancel = _recentCancelByThread[threadId];
    if (cancel == null) return false;
    if (nowMs - cancel.atMs <= 15000) return true;
    _recentCancelByThread.remove(threadId);
    return false;
  }

  void _clearTurnTrackingForActiveRun(
    String threadId, {
    bool clearCancel = false,
  }) {
    if (clearCancel) {
      _recentCancelByThread.remove(threadId);
    } else {
      final cancel = _recentCancelByThread[threadId];
      if (cancel != null &&
          DateTime.now().millisecondsSinceEpoch - cancel.atMs > 1500) {
        _recentCancelByThread.remove(threadId);
      }
    }
    _lastCompletionNoticeByThread.remove(threadId);
    final hostKey = _effectiveReadHostKey;
    if (hostKey != null && hostKey.isNotEmpty) {
      _readStateStore.markRead(hostKey, threadId);
    }
  }

  void _reconcileThreadsForCompletions(
    List<ThreadSummary> nextThreads, {
    required bool detectCompletions,
  }) {
    final prevMap = Map<String, ThreadSummary>.of(_lastKnownThreadsById);
    final preCloseActive = Set<String>.of(_preCloseActiveThreadIds);
    if (detectCompletions) {
      _preCloseActiveThreadIds.clear();
    }
    _lastKnownThreadsById
      ..clear()
      ..addEntries(nextThreads.map((t) => MapEntry(t.threadId, t)));
    if (!detectCompletions || prevMap.isEmpty) return;

    for (final thread in nextThreads) {
      final prev = prevMap[thread.threadId];
      if (prev == null) continue;
      if (thread.status == 'running') {
        _clearTurnTrackingForActiveRun(thread.threadId);
        continue;
      }
      if (thread.status == 'waiting_permission' &&
          prev.status != 'waiting_permission' &&
          !_subscribedThreads.contains(thread.threadId)) {
        final cleanTitle =
            thread.title.trim().isNotEmpty ? thread.title.trim() : 'Kiteon';
        unawaited(
          _notificationService?.notifyPermissionRequired(
            threadId: thread.threadId,
            requestId: 'status_${thread.threadId}_${thread.updatedAt}',
            threadTitle: cleanTitle,
            permissionTitle: '',
            hostKey: _effectiveReadHostKey,
            dedupToken:
                'status:${thread.threadId}:${thread.latestSeq}:${thread.updatedAt}',
          ),
        );
        continue;
      }
      if (thread.status != 'idle') continue;
      final wasActive =
          prev.status == 'running' || prev.status == 'waiting_permission';
      final wasPreCloseActiveCompleted =
          preCloseActive.contains(thread.threadId) &&
              (thread.latestSeq > prev.latestSeq ||
                  thread.updatedAt > prev.updatedAt);
      // Guard against lazy hydration (`0 -> N`), external renames (`title`
      // change), and external engine handoffs (`activeEngineId` change).
      final seqAdvanced = prev.latestSeq > 0 &&
          thread.title == prev.title &&
          thread.activeEngineId == prev.activeEngineId &&
          thread.latestSeq >= prev.latestSeq + 2;
      final unhydratedTimeAdvanced = prev.latestSeq == 0 &&
          thread.latestSeq == 0 &&
          thread.title == prev.title &&
          thread.workspaceTitle == prev.workspaceTitle &&
          thread.activeEngineId == prev.activeEngineId &&
          thread.updatedAt > prev.updatedAt + 1000;
      final completedWhileDisconnected = prev.status == 'idle' &&
          (wasPreCloseActiveCompleted || seqAdvanced || unhydratedTimeAdvanced);
      if (wasActive || completedWhileDisconnected) {
        _handleThreadTurnCompleted(
          threadId: thread.threadId,
          seq: thread.latestSeq,
          updatedAt: thread.updatedAt,
          threadTitle: thread.title,
          workspaceTitle: thread.workspaceTitle,
          stopReason: 'end_turn',
        );
      }
    }
  }

  void _cancelResolvedPermissionNotifications(
      String threadId, String requestId) {
    final notifs = _notificationService;
    if (notifs == null) return;
    unawaited(
      notifs
          .cancelPermissionNotification(threadId, requestId)
          .catchError((Object _) {}),
    );
    final tl = _timelines[threadId];
    final stillHasOthers = tl != null &&
        tl.pendingPermissions.any((p) => p.requestId != requestId);
    if (!stillHasOthers) {
      unawaited(
        notifs
            .cancelThreadPermissionNotifications(threadId)
            .catchError((Object _) {}),
      );
    }
  }

  void _handleThreadTurnCompleted({
    required String threadId,
    required int seq,
    required int updatedAt,
    required String threadTitle,
    String? workspaceTitle,
    required String stopReason,
  }) {
    if (_disposed || threadId.isEmpty) return;
    unawaited(
      _notificationService
              ?.cancelThreadPermissionNotifications(threadId)
              .catchError((Object _) {}) ??
          Future<void>.value(),
    );
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_isCancelledStopReason(stopReason)) {
      _recentCancelByThread[threadId] = (atMs: nowMs, seq: seq);
      return;
    }
    if (_isRecentlyCancelled(threadId, nowMs)) {
      return;
    }
    final token = seq > 0
        ? 'seq:$seq'
        : (updatedAt > 0 ? 'ts:$updatedAt' : 'ts:${nowMs ~/ 1000}');
    final prevNotice = _lastCompletionNoticeByThread[threadId];
    if (prevNotice != null) {
      final sameSeq = seq > 0 && prevNotice.seq == seq;
      final sameUpdatedAt = seq == 0 &&
          prevNotice.seq == 0 &&
          updatedAt > 0 &&
          prevNotice.updatedAt == updatedAt;
      final withinWindowMissingSeq =
          (seq == 0 || prevNotice.seq == 0) && (nowMs - prevNotice.atMs) < 3000;
      if (sameSeq || sameUpdatedAt || withinWindowMissingSeq) {
        return;
      }
    }
    _lastCompletionNoticeByThread[threadId] = (
      seq: seq,
      updatedAt: updatedAt,
      atMs: nowMs,
      token: token,
    );

    final hostKey = _effectiveReadHostKey;
    final isActiveVisible = isContentVisible &&
        (_selectedThreadId == threadId ||
            _pinnedPaneThreadIds.contains(threadId));
    if (hostKey != null && hostKey.isNotEmpty) {
      if (isActiveVisible) {
        _readStateStore.markCompletedRead(hostKey, threadId);
      } else {
        _readStateStore.markUnreadCompleted(hostKey, threadId);
      }
    }

    final cleanTitle =
        threadTitle.trim().isNotEmpty ? threadTitle.trim() : 'Kiteon';
    unawaited(
      _notificationService?.notifyTurnCompleted(
        threadId: threadId,
        seq: seq,
        threadTitle: cleanTitle,
        stopReason: stopReason,
        hostKey: hostKey,
        dedupToken: token,
      ),
    );

    if (isContentVisible && !_completionAlertsCtrl.isClosed) {
      _completionAlertsCtrl.add(
        ThreadCompletionAlert(
          threadId: threadId,
          threadTitle: cleanTitle,
          workspaceTitle:
              (workspaceTitle != null && workspaceTitle.trim().isNotEmpty)
                  ? workspaceTitle.trim()
                  : null,
          isActiveThread: isActiveVisible,
          timestampMs: nowMs,
        ),
      );
    }
  }

  bool _cleanupDeletedThreadState(
    String threadId, {
    bool preserveDraftAndQueue = false,
  }) {
    _threadDeleteEpoch += 1;
    _pinnedPaneThreadIds.remove(threadId);
    _pinEpochByThread[threadId] = (_pinEpochByThread[threadId] ?? 0) + 1;
    _subscribedThreads.remove(threadId);
    _loadingOlderHistoryTokens.remove(threadId);
    _loadingThreadTokens.remove(threadId);
    _lastKnownThreadsById.remove(threadId);
    _preCloseActiveThreadIds.remove(threadId);
    _recentCancelByThread.remove(threadId);
    _lastCompletionNoticeByThread.remove(threadId);
    _timelineLru.remove(threadId);
    final removedTimeline = _timelines.remove(threadId) != null;
    var clearedSelection = false;
    if (_selectedThreadId == threadId) {
      _selectEpoch += 1;
      _selectedThreadId = null;
      clearedSelection = true;
    }
    unawaited(
      _notificationService
              ?.cancelThreadNotifications(threadId)
              .catchError((Object _) {}) ??
          Future<void>.value(),
    );
    final hostKey = activeHostKey;
    if (hostKey != null && hostKey.isNotEmpty) {
      if (!preserveDraftAndQueue) {
        _draftStore?.clearDraft(hostKey, threadId);
        unawaited(_sendQueueStore?.removeThread(hostKey, threadId));
      }
      _readStateStore.removeThread(hostKey, threadId);
      if (!_isDemoMode) {
        unawaited(_localCache?.removeThread(hostKey, threadId));
      }
    }
    return removedTimeline || clearedSelection;
  }

  void _onThreadDeleted(
    String threadId, {
    bool? preserveDraftAndQueue,
  }) {
    _inFlightRefreshLiveUpdates?.remove(threadId);
    _inFlightRefreshLiveDeletes?.add(threadId);
    final targetSummary =
        threadById(threadId) ?? _lastKnownThreadsById[threadId];
    final effectivePreserve =
        preserveDraftAndQueue ?? usesArchiveDeleteSemanticsFor(targetSummary);
    final wasSelected = _selectedThreadId == threadId;
    final removed = _threads.any((t) => t.threadId == threadId);
    _threads =
        _threads.where((t) => t.threadId != threadId).toList(growable: false);
    final cleaned = _cleanupDeletedThreadState(
      threadId,
      preserveDraftAndQueue: effectivePreserve,
    );
    if (wasSelected && _selectedWorkspaceId != null) {
      final activeWsId = _selectedWorkspaceId!;
      if (_workspaces.any((w) => w.workspaceId == activeWsId)) {
        final siblings = threadsForWorkspace(activeWsId);
        if (siblings.isNotEmpty) {
          unawaited(selectThread(siblings.first.threadId));
        }
      } else {
        _selectedWorkspaceId = null;
      }
    }
    if (removed || cleaned) {
      _scheduleCacheSave();
      _safeNotify();
    }
  }

  void _upsertThread(ThreadSummary summary) {
    _inFlightRefreshLiveDeletes?.remove(summary.threadId);
    _inFlightRefreshLiveUpdates?[summary.threadId] = summary;
    final next = <ThreadSummary>[
      summary,
      ..._threads.where((t) => t.threadId != summary.threadId),
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    _threads = next;
    _lastKnownThreadsById[summary.threadId] = summary;
    _timelines[summary.threadId]?.updateTitle(summary.title);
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
    _probingNetwork = false;
    _switchingEngine = false;
    _switchEngineEpoch += 1;
    _subscribedThreads.clear();
    _loadingOlderHistoryTokens.clear();
    _loadingThreadTokens.clear();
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
    _abortActiveRace();
    _inFlightConnectParams = null;
    _selectEpoch += 1;
    _allowAutoReconnect = false;
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
    _streamNotifyTimer?.cancel();
    _streamNotifyTimer = null;
    _streamNotifyPending = false;
    _activeTransport = ActiveTransportKind.none;
    _detachCurrentClient();
    _readStateStore.removeListener(_onReadStateStoreChanged);
    if (_ownsReadStateStore) {
      _readStateStore.dispose();
    }
    unawaited(_completionAlertsCtrl.close());
    super.dispose();
  }
}

class _RaceConnectException implements Exception {
  const _RaceConnectException(this.cause, this.transport);

  final Object cause;
  final ActiveTransportKind transport;

  @override
  String toString() => cause.toString();
}
