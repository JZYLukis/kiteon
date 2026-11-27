import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../demo/demo_client.dart';
import 'host_store.dart';

typedef KiteonClientFactory = KiteonClient Function(KiteonClientOptions options);

class SessionController extends ChangeNotifier {
  SessionController({
    required HostStore hostStore,
    KiteonClientFactory? clientFactory,
  })  : _hostStore = hostStore,
        _clientFactory = clientFactory ?? KiteonClient.new;

  final HostStore _hostStore;
  final KiteonClientFactory _clientFactory;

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
  String? _selectedThreadId;
  final Map<String, ThreadTimelineState> _timelines = {};

  List<HostProfile> get savedHosts => _savedHosts;
  HostProfile? get activeHost => _activeHost;
  KiteonConnectionState get connectionState => _connectionState;
  bool get isConnected => _connectionState == KiteonConnectionState.connected;
  bool get isBusy => _busy;
  bool get isInitialized => _initialized;
  bool get isDemoMode => _isDemoMode;

  /// Root navigation predicate: land directly on Task Home whenever at least
  /// one paired host exists, a session is connected, or Demo Mode is active.
  bool get shouldShowTaskHome => _isDemoMode || _savedHosts.isNotEmpty || isConnected;

  String? get lastError => _lastError;
  List<ThreadSummary> get threads => _threads;
  String? get selectedThreadId => _selectedThreadId;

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
      await _ensureIdentity();
      if (_disposed) return;
      _savedHosts = await _hostStore.loadHosts();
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

  /// Launches offline Demo Mode using an ephemeral in-memory identity without
  /// reading or modifying secure storage (always works even if keychain fails).
  Future<bool> enterDemoMode() async {
    if (_disposed) return false;
    final epoch = ++_connectEpoch;
    _selectEpoch += 1;
    _busy = true;
    _lastError = null;
    _detachCurrentClient();
    _resetHostWorkspaceState();
    _isDemoMode = true;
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

      _busy = false;
      _safeNotify();
      return true;
    } catch (err) {
      if (client != null && !identical(_client, client)) {
        unawaited(client.dispose().catchError((Object _) {}));
      }
      if (_disposed || epoch != _connectEpoch) return false;
      _isDemoMode = false;
      _lastError = err.toString();
      _connectionState = KiteonConnectionState.error;
      _busy = false;
      _detachCurrentClient();
      _safeNotify();
      return false;
    }
  }

  Future<void> exitDemoMode() async {
    if (!_isDemoMode) return;
    _connectEpoch += 1;
    _selectEpoch += 1;
    _isDemoMode = false;
    _lastError = null;
    _busy = false;
    _detachCurrentClient();
    _resetHostWorkspaceState();
    _connectionState = KiteonConnectionState.disconnected;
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
      daemonIdentityPub: parsed.daemonIdentityPub,
      pairingToken: parsed.pairingToken,
      fallbackName: parsed.daemonName,
    );
  }

  Future<bool> connectSavedHost(HostProfile host) async {
    _lastError = null;
    return _connectInternal(
      url: host.url,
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
      final selected = _selectedThreadId;
      if (selected != null && _threads.any((t) => t.threadId == selected)) {
        await _subscribeCurrentThread(selected, selectEpoch: _selectEpoch);
      }
      if (_disposed || epoch != _connectEpoch || !identical(_client, client)) return false;
      _busy = false;
      _safeNotify();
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
    _threads = const [];
    _selectedThreadId = null;
    _timelines.clear();
  }

  void _attachClientStreams(KiteonClient client, int epoch) {
    _subs.addAll([
      client.connectionStates.listen((state) {
        if (_disposed || epoch != _connectEpoch) return;
        _connectionState = state;
        _safeNotify();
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
    ]);
  }

  Future<bool> _connectInternal({
    required String url,
    required String daemonIdentityPub,
    String? pairingToken,
    String? fallbackName,
  }) async {
    if (_disposed) return false;
    final epoch = ++_connectEpoch;
    final fromDemo = _isDemoMode;

    // When pairing from Demo Mode, keep Demo Mode intact until connect()
    // succeeds so a typo/unreachable host never kicks the user out of Demo Mode.
    if (!fromDemo) {
      final isHostSwitch = _activeHost?.daemonIdentityPub != daemonIdentityPub;
      if (isHostSwitch) {
        _resetHostWorkspaceState();
      }
      _detachCurrentClient();
    }

    _busy = true;
    _lastError = null;
    _safeNotify();

    KiteonClient? client;
    try {
      final identity = await _ensureIdentity();
      if (_disposed || epoch != _connectEpoch) return false;

      client = _clientFactory(
        KiteonClientOptions(
          url: url,
          clientId: identity.clientId,
          clientLabel: 'Kiteon Mobile',
          clientIdentity: identity.keyPair,
          pinnedDaemonIdentityPub: daemonIdentityPub,
          pairingToken: pairingToken,
        ),
      );

      if (!fromDemo) {
        _client = client;
        _attachClientStreams(client, epoch);
      }

      final ready = await client.connect();
      if (_disposed || epoch != _connectEpoch) {
        unawaited(client.dispose().catchError((Object _) {}));
        return false;
      }

      if (fromDemo) {
        _detachCurrentClient();
        _resetHostWorkspaceState();
        _isDemoMode = false;
        _client = client;
        _attachClientStreams(client, epoch);
      }

      final profile = HostProfile(
        daemonId: ready.daemonId,
        daemonName: ready.daemonName.isNotEmpty ? ready.daemonName : (fallbackName ?? 'Kiteon Host'),
        url: url,
        daemonIdentityPub: daemonIdentityPub,
        addedAt: DateTime.now().millisecondsSinceEpoch,
      );
      _activeHost = profile;
      _savedHosts = await _hostStore.saveHost(profile);
      if (_disposed || epoch != _connectEpoch) return false;

      _connectionState = KiteonConnectionState.connected;
      _threads = await client.listThreads();
      if (_disposed || epoch != _connectEpoch) return false;

      final selected = _selectedThreadId;
      if (selected != null) {
        final exists = _threads.any((t) => t.threadId == selected);
        if (exists) {
          await _subscribeCurrentThread(selected, selectEpoch: _selectEpoch);
        } else {
          _selectedThreadId = null;
        }
      }
      if (_disposed || epoch != _connectEpoch) return false;

      _busy = false;
      _safeNotify();
      return true;
    } catch (err) {
      if (client != null && !identical(_client, client)) {
        unawaited(client.dispose().catchError((Object _) {}));
      }
      if (_disposed || epoch != _connectEpoch) return false;
      _lastError = err.toString();
      _busy = false;
      if (!fromDemo) {
        _connectionState = KiteonConnectionState.error;
        _detachCurrentClient();
      }
      _safeNotify();
      return false;
    }
  }

  Future<void> removeSavedHost(String daemonIdentityPub) async {
    if (_disposed) return;
    if (!_isDemoMode && _activeHost?.daemonIdentityPub == daemonIdentityPub) {
      _connectEpoch += 1;
      _busy = false;
      _detachCurrentClient();
      _resetHostWorkspaceState();
      _connectionState = KiteonConnectionState.disconnected;
    }
    try {
      _savedHosts = await _hostStore.removeHost(daemonIdentityPub);
    } catch (err) {
      if (_disposed) return;
      _lastError = err.toString();
    }
    _safeNotify();
  }

  Future<void> disconnect() async {
    _connectEpoch += 1;
    _selectEpoch += 1;
    _lastError = null;
    _busy = false;
    _detachCurrentClient();
    if (_isDemoMode) {
      _isDemoMode = false;
      _resetHostWorkspaceState();
    } else {
      _threads = const [];
      _selectedThreadId = null;
    }
    _connectionState = KiteonConnectionState.disconnected;
    _safeNotify();
  }

  Future<void> createThread(String cwd) async {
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
      final created = await client.createThread(cwd: cwd.trim());
      if (_disposed || !identical(_client, client)) return;
      _upsertThread(created);
      final epoch = ++_selectEpoch;
      _selectedThreadId = created.threadId;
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

  Future<void> selectThread(String? threadId) async {
    final previous = _selectedThreadId;
    final epoch = ++_selectEpoch;
    _selectedThreadId = threadId;
    _safeNotify();

    final client = _client;
    if (client == null || !client.isConnected) return;

    if (previous != null && previous != threadId) {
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
    final batch = await client.subscribeThread(threadId, afterSeq: state.lastSeq);
    if (_disposed || !identical(_client, client) || selectEpoch != _selectEpoch) return;
    state.applySyncBatch(batch);
    _upsertThread(batch.thread);
    _safeNotify();
  }

  Future<bool> sendPrompt(String text) async {
    final client = _client;
    final threadId = _selectedThreadId;
    final trimmed = text.trim();
    if (_disposed || threadId == null || trimmed.isEmpty) return false;
    if (client == null || !client.isConnected) {
      _lastError = 'Not connected to host';
      _safeNotify();
      return false;
    }
    _lastError = null;
    _safeNotify();
    try {
      await client.sendPrompt(threadId, trimmed);
      return true;
    } catch (err) {
      if (_disposed || !identical(_client, client)) return false;
      _lastError = err.toString();
      _safeNotify();
      return false;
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

  void _onEvent(EventRecord event) {
    final state = _timelines.putIfAbsent(event.threadId, () => ThreadTimelineState(threadId: event.threadId));
    if (state.applyEvent(event)) {
      _safeNotify();
    }
  }

  void _onSyncBatch(SyncBatch batch) {
    final state = _timelines.putIfAbsent(batch.threadId, () => ThreadTimelineState(threadId: batch.threadId));
    state.applySyncBatch(batch);
    _upsertThread(batch.thread);
    _safeNotify();
  }

  void _onThreadUpdated(ThreadSummary thread) {
    _upsertThread(thread);
    _safeNotify();
  }

  void _upsertThread(ThreadSummary summary) {
    final next = <ThreadSummary>[
      summary,
      ..._threads.where((t) => t.threadId != summary.threadId),
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    _threads = next;
  }

  /// Synchronously detaches active stream subscriptions and schedules disposal
  /// of the previous client so reconnect/disconnect never stalls on a dead socket.
  void _detachCurrentClient() {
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
    _selectEpoch += 1;
    _detachCurrentClient();
    super.dispose();
  }
}
