import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../demo/demo_client.dart';
import '../notify/notification_service.dart';
import '../ui/task_home_model.dart';
import 'draft_store.dart';
import 'host_store.dart';
import 'local_cache.dart';
import 'send_queue_store.dart';

typedef KiteonClientFactory = KiteonClient Function(KiteonClientOptions options);

enum ActiveTransportKind {
  none,
  lan,
  relay,
  demo,
}

class SessionController extends ChangeNotifier {
  SessionController({
    required HostStore hostStore,
    KiteonClientFactory? clientFactory,
    LocalCache? localCache,
    DraftStore? draftStore,
    SendQueueStore? sendQueueStore,
    NotificationService? notificationService,
    bool Function()? isAutoDrainEnabled,
    List<Duration>? autoReconnectDelays,
    Duration lanHeadStart = const Duration(milliseconds: 400),
    Duration networkProbeTimeout = const Duration(seconds: 2),
  })  : _hostStore = hostStore,
        _clientFactory = clientFactory ?? KiteonClient.new,
        _localCache = localCache,
        _draftStore = draftStore,
        _sendQueueStore = sendQueueStore,
        _notificationService = notificationService,
        _isAutoDrainEnabled = isAutoDrainEnabled,
        _lanHeadStart = lanHeadStart,
        _networkProbeTimeout = networkProbeTimeout,
        _autoReconnectDelays = autoReconnectDelays ??
            const [
              Duration(seconds: 2),
              Duration(seconds: 4),
              Duration(seconds: 8),
              Duration(seconds: 15),
              Duration(seconds: 30),
            ];

  final HostStore _hostStore;
  final KiteonClientFactory _clientFactory;
  final LocalCache? _localCache;
  final DraftStore? _draftStore;
  final SendQueueStore? _sendQueueStore;
  final NotificationService? _notificationService;
  final bool Function()? _isAutoDrainEnabled;
  final Duration _lanHeadStart;
  final Duration _networkProbeTimeout;
  final List<Duration> _autoReconnectDelays;
  final Set<String> _drainingThreads = {};
  final Set<String> _subscribedThreads = {};
  SyncBatch? _lastAppliedBatch;
  String? _connectingHostPub;
  Timer? _autoReconnectTimer;
  VoidCallback? _cancelActiveRace;
  int _autoReconnectAttempt = 0;
  bool _isForegrounded = true;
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
  List<ThreadSummary> _threads = const [];
  List<EngineDescriptor> _availableEngines = const [];
  String? _defaultEngineId;
  bool _switchingEngine = false;
  String? _selectedThreadId;
  final Map<String, ThreadTimelineState> _timelines = {};
  UsageReportSnapshot? _usageSnapshot;
  bool _loadingUsage = false;
  int _usageEpoch = 0;

  List<HostProfile> get savedHosts => _savedHosts;
  HostProfile? get activeHost => _activeHost;
  String? get activeHostKey =>
      _isDemoMode ? 'demo' : (_activeHost?.daemonIdentityPub ?? (_savedHosts.isNotEmpty ? _savedHosts.first.daemonIdentityPub : null));
  DraftStore? get draftStore => _draftStore;
  SendQueueStore? get sendQueueStore => _sendQueueStore;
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
  bool get shouldShowTaskHome => _isDemoMode || _savedHosts.isNotEmpty || isConnected;

  String? get lastError => _lastError;
  List<ThreadSummary> get threads => _threads;
  List<EngineDescriptor> get availableEngines => _availableEngines;
  String? get defaultEngineId => _defaultEngineId;
  UsageReportSnapshot? get usageSnapshot => _usageSnapshot;
  bool get isLoadingUsage => _loadingUsage;
  String? get selectedThreadId => _selectedThreadId;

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

  ThreadSummary? get activeThread {
    final id = _selectedThreadId;
    if (id == null) return null;
    for (final t in _threads) {
      if (t.threadId == id) return t;
    }
    return null;
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  void setForegrounded(bool foregrounded) {
    _isForegrounded = foregrounded;
    if (!foregrounded) {
      _cancelAutoReconnect(resetAttempts: false);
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

  /// Handles an OS network connectivity transition (e.g. Wi-Fi <-> cellular)
  /// while foregrounded:
  /// - If currently disconnected and eligible to reconnect, cancels any backoff
  ///   sleep and immediately re-races LAN/Relay.
  /// - If currently connected, runs a short non-disruptive `ping()` probe; if
  ///   the existing socket is dead/stalled after the network change, triggers
  ///   immediate LAN/Relay re-racing.
  Future<void> handleNetworkChanged() async {
    if (_disposed || !_isForegrounded || _isDemoMode || _busy || _activeHost == null) return;
    if (_explicitlyDisconnected || _haltedByAuthError) return;

    final client = _client;
    if (!isConnected || client == null || !client.isConnected) {
      if (canResumeReconnect) {
        _cancelAutoReconnect(resetAttempts: true);
        await reconnectAndSync();
      }
      return;
    }

    if (_probingNetwork) return;
    _probingNetwork = true;
    final epoch = _connectEpoch;
    try {
      await client.ping().timeout(_networkProbeTimeout);
    } catch (_) {
      if (_disposed || !_isForegrounded || epoch != _connectEpoch || !identical(_client, client)) {
        return;
      }
      if (!_explicitlyDisconnected && !_haltedByAuthError && _activeHost != null) {
        unawaited(reconnectAndSync());
      }
    } finally {
      _probingNetwork = false;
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
      await _localCache?.init();
      await _draftStore?.load();
      await _sendQueueStore?.load();
      await _ensureIdentity();
      if (_disposed) return;
      _savedHosts = await _hostStore.loadHosts();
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
    final snap = await cache.loadHostSnapshot(host.daemonIdentityPub);
    if (_disposed || snap == null || _isDemoMode || isConnected || _connectEpoch != 0) return;
    _activeHost = host;
    _threads = snap.threads;
    for (final entry in snap.timelines.entries) {
      final tl = _timelines.putIfAbsent(entry.key, () => ThreadTimelineState(threadId: entry.key));
      tl.hydrateCachedPreview(
        title: entry.value.title,
        config: entry.value.config,
        entries: entry.value.entries,
      );
    }
  }

  void _scheduleCacheSave() {
    if (_disposed || _isDemoMode) return;
    final hostKey = _activeHost?.daemonIdentityPub;
    if (hostKey == null || hostKey.isEmpty) return;
    _localCache?.scheduleSave(
      hostKey: hostKey,
      threads: _threads,
      timelines: _timelines,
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
    unawaited(_purgeDemoEphemeralState());
    _safeNotify();

    KiteonClient? client;
    try {
      final ephemeralPub = Uint8List(kiteonKeyBytes);
      final ephemeralPriv = Uint8List(kiteonKeyBytes);
      client = DemoKiteonClient(
        KiteonClientOptions(
          url: 'ws://127.0.0.1:0/demo',
          clientId: 'demo_mobile_local',
          clientLabel: 'Kiteon Mobile Demo',
          clientIdentity: RawKeyPair(publicKey: ephemeralPub, privateKey: ephemeralPriv),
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
      await _refreshEnginesBestEffort(client, epoch);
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
  }

  Future<void> exitDemoMode() async {
    if (!_isDemoMode) return;
    _connectEpoch += 1;
    _abortActiveRace();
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
    if (!_isDemoMode && _activeHost?.daemonIdentityPub != host.daemonIdentityPub) {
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
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return false;
      await client.connect();
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return false;
      _connectionState = KiteonConnectionState.connected;
      _threads = await client.listThreads();
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return false;
      await _refreshEnginesBestEffort(client, epoch);
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return false;
      if (!client.isConnected) {
        throw KiteonClientException('Connection lost during sync', code: 'DISCONNECTED');
      }
      final selected = _selectedThreadId;
      if (selected != null && _threads.any((t) => t.threadId == selected)) {
        await _subscribeCurrentThread(selected, selectEpoch: _selectEpoch);
      }
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return false;
      _busy = false;
      _scheduleCacheSave();
      _safeNotify();
      final activeTid = _selectedThreadId;
      if (activeTid != null) {
        unawaited(_maybeDrainQueue(activeTid));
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

  Future<void> _refreshEnginesBestEffort(KiteonClient client, int epoch) async {
    try {
      final catalog = await client.listEngines();
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return;
      _availableEngines = catalog.engines;
      _defaultEngineId = catalog.defaultEngineId.isNotEmpty ? catalog.defaultEngineId : null;
    } catch (_) {
      // Backwards-compatible fallback for older daemons or minimal unit test fakes.
    }
  }

  void _resetHostWorkspaceState() {
    _activeHost = null;
    _threads = const [];
    _availableEngines = const [];
    _defaultEngineId = null;
    _switchingEngine = false;
    _selectedThreadId = null;
    _subscribedThreads.clear();
    _timelines.clear();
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

  void _abortActiveRace() {
    final cancel = _cancelActiveRace;
    _cancelActiveRace = null;
    cancel?.call();
  }

  bool _isNonRecoverableError(Object err) {
    return err is KiteonCryptoException ||
        (err is KiteonClientException &&
            const {
              'MITM_KEY_MISMATCH',
              'INVALID_SIGNATURE',
              'UNAUTHORIZED',
              'INVALID_PAIRING_TOKEN',
              'INVALID_URL',
              'UNSUPPORTED_VERSION',
            }.contains(err.code));
  }

  Object _selectBestRaceError(List<Object> errors) {
    // 1. Prefer hard security/auth/protocol failures if all paths failed.
    for (final err in errors) {
      if (_isNonRecoverableError(err)) return err;
    }
    // 2. Prefer actionable DAEMON_OFFLINE (relay reached, host offline) over LAN timeout/refused.
    for (final err in errors) {
      if (err is KiteonClientException && err.code == 'DAEMON_OFFLINE') return err;
    }
    return errors.first;
  }

  Future<({KiteonClient client, ServerReadyInfo ready, ActiveTransportKind transport})> _connectWithRacing({
    required DeviceIdentityRecord identity,
    required String lanUrl,
    required String? relayUrl,
    required String daemonIdentityPub,
    required String? pairingToken,
    required int epoch,
  }) async {
    final cleanLan = lanUrl.trim();
    final cleanRelay = relayUrl?.trim();
    final hasDistinctRelay = cleanRelay != null && cleanRelay.isNotEmpty && cleanRelay != cleanLan;

    KiteonClient createClient(String targetUrl) => _clientFactory(
          KiteonClientOptions(
            url: targetUrl,
            clientId: identity.clientId,
            clientLabel: 'Kiteon Mobile',
            clientIdentity: identity.keyPair,
            pinnedDaemonIdentityPub: daemonIdentityPub,
            pairingToken: pairingToken,
          ),
        );

    final completer = Completer<({KiteonClient client, ServerReadyInfo ready, ActiveTransportKind transport})>();
    final activeCandidates = <KiteonClient>[];
    Timer? headStartTimer;
    var remaining = hasDistinctRelay ? 2 : 1;
    var relayStarted = !hasDistinctRelay;
    final errors = <Object>[];

    void disposeOtherClients(KiteonClient? keep) {
      final snapshot = List<KiteonClient>.of(activeCandidates);
      activeCandidates.clear();
      for (final c in snapshot) {
        if (!identical(c, keep)) {
          unawaited(c.dispose().catchError((Object _) {}));
        }
      }
    }

    late void Function(String targetUrl, ActiveTransportKind transport) startCandidate;

    void handleCandidateError(Object err, ActiveTransportKind transport) {
      if (completer.isCompleted) return;
      errors.add(err);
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
          completer.complete((client: candidate, ready: ready, transport: transport));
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
        completer.completeError(KiteonClientException('Connection cancelled', code: 'DISCONNECTED'));
      }
    };

    try {
      startCandidate(cleanLan, ActiveTransportKind.lan);
      if (hasDistinctRelay && !relayStarted && !completer.isCompleted) {
        headStartTimer = Timer(_lanHeadStart, () {
          headStartTimer = null;
          if (!relayStarted && !completer.isCompleted && !_disposed && epoch == _connectEpoch) {
            relayStarted = true;
            startCandidate(cleanRelay, ActiveTransportKind.relay);
          }
        });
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
        final wasConnected = _connectionState == KiteonConnectionState.connected;
        _connectionState = state;
        if (state == KiteonConnectionState.disconnected || state == KiteonConnectionState.error) {
          if (!_isDemoMode) {
            _activeTransport = ActiveTransportKind.none;
          }
        }
        _safeNotify();
        if (wasConnected &&
            !_isDemoMode &&
            (state == KiteonConnectionState.disconnected || state == KiteonConnectionState.error)) {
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
    _connectingHostPub = daemonIdentityPub;

    // When pairing from Demo Mode, keep Demo Mode intact until connect()
    // succeeds so a typo/unreachable host never kicks the user out of Demo Mode.
    if (!fromDemo) {
      final isHostSwitch = _activeHost?.daemonIdentityPub != daemonIdentityPub;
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

      final existingSaved = _savedHosts.where((h) => h.daemonIdentityPub == daemonIdentityPub).firstOrNull;
      final cleanRelayInput = relayUrl?.trim();
      final effectiveRelayUrl = (cleanRelayInput != null && cleanRelayInput.isNotEmpty)
          ? cleanRelayInput
          : (pairingToken != null ? existingSaved?.relayUrl : null);

      final raceResult = await _connectWithRacing(
        identity: identity,
        lanUrl: url,
        relayUrl: effectiveRelayUrl,
        daemonIdentityPub: daemonIdentityPub,
        pairingToken: pairingToken,
        epoch: epoch,
      );
      client = raceResult.client;
      final ready = raceResult.ready;

      if (_disposed || epoch != _connectEpoch) {
        unawaited(client.dispose().catchError((Object _) {}));
        return false;
      }

      if (fromDemo) {
        _detachCurrentClient();
        _resetHostWorkspaceState();
        _isDemoMode = false;
      }
      _client = client;
      _attachClientStreams(client, epoch);
      _activeTransport = raceResult.transport;

      final resolvedName = (existingSaved != null && existingSaved.daemonName.isNotEmpty)
          ? existingSaved.daemonName
          : (ready.daemonName.isNotEmpty ? ready.daemonName : (fallbackName ?? 'Kiteon Host'));
      final profile = HostProfile(
        daemonId: ready.daemonId,
        daemonName: resolvedName,
        url: url.trim(),
        relayUrl: effectiveRelayUrl,
        daemonIdentityPub: daemonIdentityPub,
        addedAt: existingSaved?.addedAt ?? DateTime.now().millisecondsSinceEpoch,
      );
      _activeHost = profile;
      _savedHosts = await _hostStore.saveHost(profile);
      if (_disposed || epoch != _connectEpoch) return false;
      if (!client.isConnected) {
        throw KiteonClientException('Connection closed during setup', code: 'DISCONNECTED');
      }

      _connectionState = KiteonConnectionState.connected;
      // Arm auto-reconnect as soon as E2EE handshake succeeds so a mid-sync
      // socket drop during listThreads/subscribeThread still recovers cleanly.
      _allowAutoReconnect = true;
      _autoReconnectAttempt = 0;
      _haltedByAuthError = false;
      _threads = await client.listThreads();
      if (_disposed || epoch != _connectEpoch) return false;
      await _refreshEnginesBestEffort(client, epoch);
      if (_disposed || epoch != _connectEpoch) return false;
      if (!client.isConnected) {
        throw KiteonClientException('Connection lost during sync', code: 'DISCONNECTED');
      }

      final selected = _selectedThreadId;
      if (selected != null) {
        final exists = _threads.any((t) => t.threadId == selected);
        if (exists) {
          await _subscribeCurrentThread(selected, selectEpoch: _selectEpoch);
        } else {
          _cleanupDeletedThreadState(selected);
        }
      }
      if (_disposed || epoch != _connectEpoch) return false;

      if (_connectingHostPub == daemonIdentityPub) _connectingHostPub = null;
      _busy = false;
      _scheduleCacheSave();
      _safeNotify();
      final activeTid = _selectedThreadId;
      if (activeTid != null) {
        unawaited(_maybeDrainQueue(activeTid));
      }
      return true;
    } catch (err) {
      if (_connectingHostPub == daemonIdentityPub) _connectingHostPub = null;
      if (client != null && !identical(_client, client)) {
        unawaited(client.dispose().catchError((Object _) {}));
      }
      if (_disposed || epoch != _connectEpoch) return false;
      _lastError = err.toString();
      _busy = false;
      final nonRecoverable = _isNonRecoverableError(err);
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
        _scheduleAutoReconnectIfEligible();
      }
      return false;
    }
  }

  Future<void> removeSavedHost(String daemonIdentityPub) async {
    if (_disposed) return;
    final isConnectingTarget = _connectingHostPub == daemonIdentityPub;
    final isActiveTarget = !_isDemoMode && _activeHost?.daemonIdentityPub == daemonIdentityPub;
    if (isConnectingTarget || isActiveTarget) {
      _connectEpoch += 1;
      _abortActiveRace();
      _connectingHostPub = null;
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
      _savedHosts = await _hostStore.removeHost(daemonIdentityPub);
      await _localCache?.removeHost(daemonIdentityPub);
      await _draftStore?.removeHost(daemonIdentityPub);
      await _sendQueueStore?.removeHost(daemonIdentityPub);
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
      _savedHosts = await _hostStore.updateHost(
        daemonIdentityPub: daemonIdentityPub,
        daemonName: daemonName,
        url: url,
        relayUrl: relayUrl,
      );
      if (_disposed) return false;
      final updated = _savedHosts.where((h) => h.daemonIdentityPub == daemonIdentityPub).firstOrNull;
      if (!_isDemoMode && updated != null && _activeHost?.daemonIdentityPub == daemonIdentityPub) {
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
    try {
      final list = await client.listThreads();
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return;
      _threads = list;
      await _refreshEnginesBestEffort(client, epoch);
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return;
      final selected = _selectedThreadId;
      if (selected != null) {
        if (_threads.any((t) => t.threadId == selected)) {
          await _subscribeCurrentThread(selected, selectEpoch: _selectEpoch);
        } else {
          _cleanupDeletedThreadState(selected);
        }
      }
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return;
      _scheduleCacheSave();
      _safeNotify();
    } catch (err) {
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return;
      _lastError = err.toString();
      _safeNotify();
    } finally {
      _refreshing = false;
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
    _busy = false;
    _activeTransport = ActiveTransportKind.none;
    _detachCurrentClient();
    _connectionState = KiteonConnectionState.disconnected;
    await _localCache?.flushAll();
    await _draftStore?.flush();
    _safeNotify();
  }

  Future<void> disconnect() async {
    _connectEpoch += 1;
    _abortActiveRace();
    _selectEpoch += 1;
    _explicitlyDisconnected = true;
    _allowAutoReconnect = false;
    _cancelAutoReconnect();
    _lastError = null;
    _busy = false;
    _activeTransport = ActiveTransportKind.none;
    _detachCurrentClient();
    if (_isDemoMode) {
      _isDemoMode = false;
      _resetHostWorkspaceState();
      await _purgeDemoEphemeralState();
    } else {
      _threads = const [];
      _selectedThreadId = null;
      _usageSnapshot = null;
      _loadingUsage = false;
      _usageEpoch += 1;
    }
    _connectionState = KiteonConnectionState.disconnected;
    _safeNotify();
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
      final updated = await client.renameThread(threadId: threadId, title: trimmed);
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
    try {
      await client.deleteThread(threadId);
      if (_disposed || !identical(_client, client)) return false;
      _onThreadDeleted(threadId);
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
      final catalog = await client.probeEngineModels(engineId: engineId, force: force);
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

  Future<void> createThread(String cwd, {String? engineId, String? modelId}) async {
    final client = _client;
    if (_disposed || _busy) return;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return;
    }
    _lastError = null;
    _busy = true;
    _safeNotify();
    try {
      final created = await client.createThread(
        cwd: cwd.trim(),
        engineId: engineId,
        modelId: modelId,
      );
      if (_disposed || !identical(_client, client)) return;
      final previous = _selectedThreadId;
      _upsertThread(created);
      final epoch = ++_selectEpoch;
      _selectedThreadId = created.threadId;
      if (previous != null && previous != created.threadId) {
        _subscribedThreads.remove(previous);
        unawaited(client.unsubscribeThread(previous).catchError((Object _) {}));
      }
      await _subscribeCurrentThread(created.threadId, selectEpoch: epoch);
    } catch (err) {
      if (_disposed || !identical(_client, client)) return;
      _lastError = err.toString();
    } finally {
      if (!_disposed && identical(_client, client)) {
        _busy = false;
        _safeNotify();
      }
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
    if (_disposed || _busy || _switchingEngine || threadId == null) return false;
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
    final effectiveStatus =
        (timeline != null && !timeline.isCachedPreview) ? timeline.status : current?.status;
    if (_drainingThreads.contains(threadId) ||
        effectiveStatus == 'running' ||
        effectiveStatus == 'waiting_permission') {
      _lastError = 'TURN_IN_PROGRESS: Cannot switch engine while a turn is in progress';
      _safeNotify();
      return false;
    }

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
      if (!_disposed && identical(_client, client)) {
        _switchingEngine = false;
        _safeNotify();
        if (switchedOk) {
          final tl = _timelines[threadId];
          if (tl != null && tl.isCachedPreview && _selectedThreadId == threadId) {
            unawaited(_subscribeCurrentThread(threadId, selectEpoch: _selectEpoch));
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
    _safeNotify();

    final client = _client;
    if (client == null || !client.isConnected) return;

    if (previous != null && previous != threadId) {
      _subscribedThreads.remove(previous);
      unawaited(client.unsubscribeThread(previous).catchError((Object _) {}));
    }

    if (threadId != null) {
      try {
        await _subscribeCurrentThread(threadId, selectEpoch: epoch);
      } catch (err) {
        if (_disposed || !identical(_client, client) || epoch != _selectEpoch) return;
        _lastError = err.toString();
        _safeNotify();
      }
    }
  }

  Future<void> _subscribeCurrentThread(String threadId, {required int selectEpoch}) async {
    final client = _client;
    if (_disposed || client == null || !client.isConnected) return;
    final state = _timelines.putIfAbsent(threadId, () => ThreadTimelineState(threadId: threadId));
    final afterSeq = state.isCachedPreview ? 0 : state.lastSeq;
    final batch = await client.subscribeThread(threadId, afterSeq: afterSeq);
    if (_disposed || !identical(_client, client) || selectEpoch != _selectEpoch) return;
    _subscribedThreads.add(threadId);
    final alreadyApplied = identical(_lastAppliedBatch, batch);
    _applySyncBatchOnce(batch);
    // On real daemons, `sync_batch` arrives on the broadcast stream BEFORE
    // `subscribeThread()` resolves — at that instant `_subscribedThreads` did
    // not yet contain `threadId`, so `_applySyncBatchOnce` skipped auto-drain.
    // Always re-evaluate queue drain once subscription is confirmed active.
    if (alreadyApplied && batch.thread.status == 'idle' && batch.threadId == _selectedThreadId) {
      unawaited(_maybeDrainQueue(batch.threadId));
    }
  }

  void _applySyncBatchOnce(SyncBatch batch) {
    if (identical(_lastAppliedBatch, batch)) return;
    _lastAppliedBatch = batch;
    final state = _timelines.putIfAbsent(batch.threadId, () => ThreadTimelineState(threadId: batch.threadId));
    state.applySyncBatch(batch);
    _upsertThread(batch.thread);
    _scheduleCacheSave();
    _safeNotify();
    if (batch.thread.status == 'idle' &&
        batch.threadId == _selectedThreadId &&
        _subscribedThreads.contains(batch.threadId)) {
      unawaited(_maybeDrainQueue(batch.threadId));
    }
  }

  Future<bool> sendPrompt(
    String text, {
    List<PromptImageAttachment> attachments = const [],
  }) async {
    final client = _client;
    final threadId = _selectedThreadId;
    final trimmed = text.trim();
    if (_disposed || threadId == null || (trimmed.isEmpty && attachments.isEmpty)) return false;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    _lastError = null;
    _safeNotify();
    try {
      await client.sendPrompt(threadId, trimmed, attachments: attachments);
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
  }) async {
    final queue = _sendQueueStore;
    final hostKey = activeHostKey;
    final threadId = _selectedThreadId;
    final trimmed = text.trim();
    if (_disposed || queue == null || hostKey == null || threadId == null) return null;
    if (trimmed.isEmpty && attachments.isEmpty) return null;
    return queue.enqueue(
      hostKey: hostKey,
      threadId: threadId,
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
    if (_disposed || queue == null || hostKey == null || client == null || !client.isConnected) {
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
      // If still on the same host, do not resurrect a prompt for a deleted thread.
      if (activeHostKey == hostKey && !_threads.any((t) => t.threadId == threadId)) {
        return false;
      }
      return true;
    }

    _drainingThreads.add(threadId);
    var sentSuccessfully = false;
    try {
      final next = await queue.takeFirst(hostKey, threadId);
      if (next == null) return;
      // Re-check connection & thread existence BEFORE wire transmission;
      // requeue across host switches unless the host or thread was removed.
      if (_disposed || !identical(_client, client) || !client.isConnected) {
        if (shouldRequeueForHost()) {
          await queue.requeueFront(next);
        }
        return;
      }
      if (!_threads.any((t) => t.threadId == threadId)) {
        return;
      }
      try {
        await client.sendPrompt(threadId, next.text, attachments: next.attachments);
        sentSuccessfully = true;
      } catch (err) {
        if (err is KiteonClientException &&
            (err.code == 'TURN_IN_PROGRESS' || err.code == 'NOT_CONNECTED' || err.code == 'DISCONNECTED')) {
          if (shouldRequeueForHost()) {
            await queue.requeueFront(next);
          }
          return;
        }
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

  Future<void> cancelTurn() async {
    final client = _client;
    final threadId = _selectedThreadId;
    if (_disposed || threadId == null) return;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return;
    }
    try {
      await client.cancelTurn(threadId);
    } catch (err) {
      if (_disposed || !identical(_client, client)) return;
      _lastError = err.toString();
      _safeNotify();
    }
  }

  Future<void> replyPermission({
    required String requestId,
    required String outcome,
    String? optionId,
  }) async {
    final client = _client;
    final threadId = _selectedThreadId;
    if (_disposed || threadId == null) return;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return;
    }
    try {
      await client.replyPermission(
        threadId: threadId,
        requestId: requestId,
        outcome: outcome,
        optionId: optionId,
      );
    } catch (err) {
      if (_disposed || !identical(_client, client)) return;
      _lastError = err.toString();
      _safeNotify();
    }
  }

  Future<void> setMode(String modeId) async {
    final client = _client;
    final threadId = _selectedThreadId;
    if (_disposed || threadId == null) return;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return;
    }
    try {
      await client.setMode(threadId, modeId);
    } catch (err) {
      if (_disposed || !identical(_client, client)) return;
      _lastError = err.toString();
      _safeNotify();
    }
  }

  Future<void> setConfigOption(String configId, String value) async {
    final client = _client;
    final threadId = _selectedThreadId;
    if (_disposed || threadId == null) return;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return;
    }
    try {
      await client.setConfigOption(threadId, configId, value);
    } catch (err) {
      if (_disposed || !identical(_client, client)) return;
      _lastError = err.toString();
      _safeNotify();
    }
  }

  void _onEvent(EventRecord event) {
    final state = _timelines.putIfAbsent(event.threadId, () => ThreadTimelineState(threadId: event.threadId));
    if (state.applyEvent(event)) {
      _scheduleCacheSave();
      _safeNotify();

      final threadTitle = state.title.isNotEmpty
          ? state.title
          : (_threads.where((t) => t.threadId == event.threadId).firstOrNull?.title ?? 'Kiteon');

      if (event.kind == 'permission_request') {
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
        unawaited(
          _notificationService?.notifyTurnCompleted(
            threadId: event.threadId,
            seq: event.seq,
            threadTitle: threadTitle,
            stopReason: stopReason,
            hostKey: activeHostKey,
          ),
        );
        unawaited(_maybeDrainQueue(event.threadId));
      }
    }
  }

  void _onSyncBatch(SyncBatch batch) {
    _applySyncBatchOnce(batch);
  }

  void _onThreadUpdated(ThreadSummary thread) {
    _upsertThread(thread);
    _scheduleCacheSave();
    _safeNotify();
    if (thread.status == 'idle') {
      unawaited(_maybeDrainQueue(thread.threadId));
    }
  }

  bool _cleanupDeletedThreadState(String threadId) {
    _subscribedThreads.remove(threadId);
    final removedTimeline = _timelines.remove(threadId) != null;
    var clearedSelection = false;
    if (_selectedThreadId == threadId) {
      _selectEpoch += 1;
      _selectedThreadId = null;
      clearedSelection = true;
    }
    final hostKey = activeHostKey;
    if (hostKey != null && hostKey.isNotEmpty) {
      _draftStore?.clearDraft(hostKey, threadId);
      unawaited(_sendQueueStore?.removeThread(hostKey, threadId));
    }
    return removedTimeline || clearedSelection;
  }

  void _onThreadDeleted(String threadId) {
    final removed = _threads.any((t) => t.threadId == threadId);
    _threads = _threads.where((t) => t.threadId != threadId).toList(growable: false);
    final cleaned = _cleanupDeletedThreadState(threadId);
    if (removed || cleaned) {
      _scheduleCacheSave();
      _safeNotify();
    }
  }

  void _upsertThread(ThreadSummary summary) {
    final next = <ThreadSummary>[
      summary,
      ..._threads.where((t) => t.threadId != summary.threadId),
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    _threads = next;
    _timelines[summary.threadId]?.updateTitle(summary.title);
  }

  /// Synchronously detaches active stream subscriptions and schedules disposal
  /// of the previous client so reconnect/disconnect never stalls on a dead socket.
  void _detachCurrentClient() {
    _subscribedThreads.clear();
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
    _selectEpoch += 1;
    _allowAutoReconnect = false;
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
    _activeTransport = ActiveTransportKind.none;
    _detachCurrentClient();
    super.dispose();
  }
}
