import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/error_format.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/notify/notification_service.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/lifecycle_manager.dart';
import 'package:kiteon_mobile/state/local_cache.dart';
import 'package:kiteon_mobile/state/network_monitor.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';

class _ScriptedRaceClient extends KiteonClient {
  _ScriptedRaceClient(
    super.options, {
    required this.onConnect,
    this.onPing,
    this.onListThreads,
  });

  final Future<ServerReadyInfo> Function() onConnect;
  final Future<int> Function()? onPing;
  final Future<List<ThreadSummary>> Function()? onListThreads;

  final StreamController<KiteonConnectionState> _stateCtrl =
      StreamController<KiteonConnectionState>.broadcast();
  final StreamController<EventRecord> _eventCtrl = StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _syncCtrl = StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _threadUpdateCtrl = StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _threadDeleteCtrl = StreamController<String>.broadcast();

  KiteonConnectionState _state = KiteonConnectionState.disconnected;
  bool disposed = false;
  int pingCount = 0;

  @override
  KiteonConnectionState get connectionState => _state;

  @override
  bool get isConnected => _state == KiteonConnectionState.connected;

  @override
  Stream<KiteonConnectionState> get connectionStates => _stateCtrl.stream;

  @override
  Stream<EventRecord> get events => _eventCtrl.stream;

  @override
  Stream<SyncBatch> get syncBatches => _syncCtrl.stream;

  @override
  Stream<ThreadSummary> get threadUpdates => _threadUpdateCtrl.stream;

  @override
  Stream<String> get threadDeletes => _threadDeleteCtrl.stream;

  @override
  Future<ServerReadyInfo> connect() async {
    _state = KiteonConnectionState.connecting;
    if (!_stateCtrl.isClosed) _stateCtrl.add(_state);
    try {
      final ready = await onConnect();
      if (disposed) {
        throw KiteonClientException('Disposed during connect', code: 'DISCONNECTED');
      }
      _state = KiteonConnectionState.connected;
      if (!_stateCtrl.isClosed) _stateCtrl.add(_state);
      return ready;
    } catch (_) {
      _state = KiteonConnectionState.error;
      if (!_stateCtrl.isClosed) _stateCtrl.add(_state);
      rethrow;
    }
  }

  @override
  Future<int> ping() async {
    pingCount += 1;
    if (onPing != null) return onPing!();
    return DateTime.now().millisecondsSinceEpoch;
  }

  @override
  Future<List<ThreadSummary>> listThreads() async {
    if (onListThreads != null) return onListThreads!();
    return const [];
  }

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [EngineDescriptor(id: 'agy', name: 'Antigravity', isDefault: true)],
        defaultEngineId: 'agy',
      );

  @override
  Future<void> disconnect() async {
    _state = KiteonConnectionState.disconnected;
    if (!_stateCtrl.isClosed) _stateCtrl.add(_state);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    _state = KiteonConnectionState.disconnected;
    await _stateCtrl.close();
    await _eventCtrl.close();
    await _syncCtrl.close();
    await _threadUpdateCtrl.close();
    await _threadDeleteCtrl.close();
  }
}

ServerReadyInfo _readyFrame([String name = 'Studio Host']) => ServerReadyInfo(
      daemonId: 'd_race_1',
      daemonName: name,
      paired: true,
    );

void main() {
  test('HostProfile persists relayUrl and HostStore.updateHost validates/edits/clears relayUrl while keeping pinned key',
      () async {
    final store = HostStore(InMemoryKeyValueStore());
    final dpk = toBase64Url(randomBytes(32));
    final initial = HostProfile(
      daemonId: 'd_1',
      daemonName: 'Workstation',
      url: 'ws://192.168.1.50:8765/ws',
      relayUrl: 'wss://relay.example.com/c/channel_abc',
      daemonIdentityPub: dpk,
      addedAt: 1000,
    );
    await store.saveHost(initial);
    final loaded = await store.loadHosts();
    expect(loaded.single.relayUrl, equals('wss://relay.example.com/c/channel_abc'));

    // Update name & LAN URL omitting relayUrl preserves existing relayUrl
    final kept = await store.updateHost(
      daemonIdentityPub: dpk,
      daemonName: 'Studio Mac',
      url: 'ws://192.168.1.99:8765/ws',
    );
    expect(kept.single.relayUrl, equals('wss://relay.example.com/c/channel_abc'));
    expect(kept.single.daemonIdentityPub, equals(dpk));

    // Reject invalid relay URLs (http, :0, trailing #, bare @)
    for (final bad in [
      'https://relay.example.com/c/x',
      'wss://relay.example.com:0/c/x',
      'wss://relay.example.com/c/x#frag',
      'wss://relay.example.com/c/x#',
      'wss://@[::1]/c/x',
      'ws://127.0.0.1:/ws',
    ]) {
      expect(isValidWebSocketUrl(bad), isFalse, reason: 'Should reject $bad');
      await expectLater(
        store.updateHost(
          daemonIdentityPub: dpk,
          daemonName: 'Studio Mac',
          url: 'ws://192.168.1.99:8765/ws',
          relayUrl: bad,
        ),
        throwsA(isA<HostStoreException>()),
      );
    }

    // Passing empty string clears relayUrl cleanly
    final cleared = await store.updateHost(
      daemonIdentityPub: dpk,
      daemonName: 'Studio Mac',
      url: 'ws://192.168.1.99:8765/ws',
      relayUrl: '',
    );
    expect(cleared.single.relayUrl, isNull);
    expect((await store.loadHosts()).single.relayUrl, isNull);
  });

  test('Happy-Eyeballs LAN-head-start racing: fast LAN skips Relay, stalled/failed LAN fails over to Relay, and loser is disposed',
      () async {
    final dpk = toBase64Url(randomBytes(32));
    final tok = toBase64Url(randomBytes(32));
    const lanUrl = 'ws://192.168.1.50:8765/ws';
    const relayUrl = 'wss://relay.example.com/c/ch123';
    final pairUri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: lanUrl,
      relayUrl: relayUrl,
      daemonIdentityPub: dpk,
      pairingToken: tok,
      daemonName: 'Home Desk',
    ));

    // Case A: Fast LAN wins before 120ms head-start -> Relay is never started
    final createdUrlsA = <String>[];
    final ctrlA = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      lanHeadStart: const Duration(milliseconds: 120),
      autoReconnectDelays: const [],
      clientFactory: (opts) {
        createdUrlsA.add(opts.url);
        return _ScriptedRaceClient(opts, onConnect: () async => _readyFrame('Home Desk'));
      },
    );
    await ctrlA.initialize();
    expect(await ctrlA.pairAndConnect(pairUri), isTrue);
    expect(ctrlA.activeTransport, equals(ActiveTransportKind.lan));
    expect(ctrlA.activeHost?.relayUrl, equals(relayUrl));
    expect(createdUrlsA, equals([lanUrl]));
    ctrlA.dispose();

    // Case B: Stalled LAN (> 60ms) + fast Relay -> Relay wins after head-start & stalled LAN client is disposed
    final clientsB = <String, _ScriptedRaceClient>{};
    final stalledLanCompleter = Completer<ServerReadyInfo>();
    final ctrlB = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      lanHeadStart: const Duration(milliseconds: 60),
      autoReconnectDelays: const [],
      clientFactory: (opts) {
        final client = _ScriptedRaceClient(
          opts,
          onConnect: () => opts.url == lanUrl
              ? stalledLanCompleter.future
              : Future<ServerReadyInfo>.value(_readyFrame('Home Desk')),
        );
        clientsB[opts.url] = client;
        return client;
      },
    );
    await ctrlB.initialize();
    expect(await ctrlB.pairAndConnect(pairUri), isTrue);
    expect(ctrlB.activeTransport, equals(ActiveTransportKind.relay));
    expect(clientsB.keys, containsAll([lanUrl, relayUrl]));
    expect(clientsB[lanUrl]!.disposed, isTrue, reason: 'Losing stalled LAN attempt must be immediately disposed');
    expect(clientsB[relayUrl]!.disposed, isFalse);
    ctrlB.dispose();

    // Case C: LAN fast-fails (e.g. Connection refused) -> Relay starts IMMEDIATELY without waiting out 5s head-start
    final sw = Stopwatch()..start();
    final ctrlC = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      lanHeadStart: const Duration(seconds: 5),
      autoReconnectDelays: const [],
      clientFactory: (opts) => _ScriptedRaceClient(
        opts,
        onConnect: () async {
          if (opts.url == lanUrl) {
            throw KiteonClientException('Connection refused', code: 'CONNECT_FAILED');
          }
          return _readyFrame('Home Desk');
        },
      ),
    );
    await ctrlC.initialize();
    expect(await ctrlC.pairAndConnect(pairUri), isTrue);
    sw.stop();
    expect(ctrlC.activeTransport, equals(ActiveTransportKind.relay));
    expect(sw.elapsedMilliseconds, lessThan(1500), reason: 'LAN fast-fail must kick off Relay immediately');
    ctrlC.dispose();

    // Case D: LAN hits wrong host on coffee-shop Wi-Fi (MITM_KEY_MISMATCH) while authenticated pinned Relay succeeds -> Relay wins!
    final ctrlD = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      lanHeadStart: const Duration(seconds: 5),
      autoReconnectDelays: const [],
      clientFactory: (opts) => _ScriptedRaceClient(
        opts,
        onConnect: () async {
          if (opts.url == lanUrl) {
            throw KiteonClientException('Different daemon on foreign LAN', code: 'MITM_KEY_MISMATCH');
          }
          return _readyFrame('Home Desk');
        },
      ),
    );
    await ctrlD.initialize();
    expect(await ctrlD.pairAndConnect(pairUri), isTrue);
    expect(ctrlD.activeTransport, equals(ActiveTransportKind.relay));
    ctrlD.dispose();

    // Case E: Both LAN (CONNECT_FAILED) and Relay (DAEMON_OFFLINE) fail -> surfaces actionable DAEMON_OFFLINE error
    final ctrlE = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      lanHeadStart: const Duration(milliseconds: 50),
      autoReconnectDelays: const [],
      clientFactory: (opts) => _ScriptedRaceClient(
        opts,
        onConnect: () async {
          if (opts.url == lanUrl) {
            throw KiteonClientException('SocketException: Connection refused', code: 'CONNECT_FAILED');
          }
          throw KiteonClientException('Daemon is not currently connected to relay', code: 'DAEMON_OFFLINE');
        },
      ),
    );
    await ctrlE.initialize();
    expect(await ctrlE.pairAndConnect(pairUri), isFalse);
    expect(ctrlE.lastError, contains('DAEMON_OFFLINE'));
    expect(formatUserFriendlyError(ctrlE.lastError!, const KiteonStrings(false)), contains('daemon is currently offline'));
    expect(formatUserFriendlyError(ctrlE.lastError!, const KiteonStrings(true)), contains('当前离线'));
    ctrlE.dispose();
  });

  test('MobileLifecycleManager + NetworkMonitor triggers debounced reconnect/failover on network switch', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final dpk = toBase64Url(randomBytes(32));
    const lanUrl = 'ws://192.168.1.50:8765/ws';
    const relayUrl = 'wss://relay.example.com/c/ch999';
    final store = HostStore(InMemoryKeyValueStore());
    final host = HostProfile(
      daemonId: 'd_net',
      daemonName: 'Office Box',
      url: lanUrl,
      relayUrl: relayUrl,
      daemonIdentityPub: dpk,
      addedAt: 1,
    );
    await store.saveHost(host);

    var lanReachable = true;
    var lanSocketAlive = true;
    _ScriptedRaceClient? activeClient;

    final ctrl = SessionController(
      hostStore: store,
      lanHeadStart: const Duration(milliseconds: 40),
      networkProbeTimeout: const Duration(milliseconds: 150),
      autoReconnectDelays: const [Duration(minutes: 5)],
      clientFactory: (opts) {
        final client = _ScriptedRaceClient(
          opts,
          onConnect: () async {
            if (opts.url == lanUrl && !lanReachable) {
              throw KiteonClientException('No route to host', code: 'CONNECT_FAILED');
            }
            return _readyFrame('Office Box');
          },
          onPing: () async {
            if (opts.url == lanUrl && !lanSocketAlive) {
              throw TimeoutException('Stale Wi-Fi TCP socket');
            }
            return 123;
          },
        );
        activeClient = client;
        return client;
      },
    );
    await ctrl.initialize();

    final monitor = InMemoryNetworkMonitor();
    final lifecycle = MobileLifecycleManager(
      sessionController: ctrl,
      localCache: LocalCache(InMemoryBlobStore()),
      draftStore: DraftStore(InMemoryBlobStore()),
      appLock: AppLockController(InMemoryKeyValueStore()),
      notifications: NotificationService(InMemoryNotificationBackend()),
      networkMonitor: monitor,
      networkChangeDebounce: const Duration(milliseconds: 50),
    )..attach();

    try {
      // 1. Initial connect on Wi-Fi -> LAN wins
      expect(await ctrl.connectSavedHost(host), isTrue);
      expect(ctrl.activeTransport, equals(ActiveTransportKind.lan));
      final firstLanClient = activeClient!;

      // 2. Network change while socket is STILL healthy -> ping succeeds, no disruptive reconnect!
      monitor.emit(NetworkChangeEvent.changed);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(firstLanClient.pingCount, greaterThanOrEqualTo(1));
      expect(ctrl.activeTransport, equals(ActiveTransportKind.lan));
      expect(firstLanClient.disposed, isFalse);

      // 3. User walks onto 5G: LAN becomes unreachable & old LAN socket hangs ping -> network change fails over to Relay!
      lanReachable = false;
      lanSocketAlive = false;
      monitor.emit(NetworkChangeEvent.changed);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(ctrl.isConnected, isTrue);
      expect(ctrl.activeTransport, equals(ActiveTransportKind.relay));

      // 4. Explicit disconnect -> subsequent network changes MUST NOT auto-reconnect!
      await ctrl.disconnect();
      expect(ctrl.isConnected, isFalse);
      monitor.emit(NetworkChangeEvent.changed);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(ctrl.isConnected, isFalse);
    } finally {
      lifecycle.detach();
      await monitor.dispose();
      ctrl.dispose();
    }
  });

  testWidgets('UI shows Relay/LAN transport badge in AppBar and edits optional Relay URL in Host Switcher',
      (tester) async {
    final dpk = toBase64Url(randomBytes(32));
    const lanUrl = 'ws://192.168.1.50:8765/ws';
    const relayUrl = 'wss://relay.example.com/c/ch_ui';
    final store = HostStore(InMemoryKeyValueStore());
    await store.saveHost(HostProfile(
      daemonId: 'd_ui',
      daemonName: 'My Workstation',
      url: lanUrl,
      relayUrl: relayUrl,
      daemonIdentityPub: dpk,
      addedAt: 1,
    ));

    final ctrl = SessionController(
      hostStore: store,
      lanHeadStart: const Duration(milliseconds: 40),
      autoReconnectDelays: const [],
      clientFactory: (opts) => _ScriptedRaceClient(
        opts,
        onConnect: () async {
          if (opts.url == lanUrl) {
            throw KiteonClientException('LAN unreachable', code: 'CONNECT_FAILED');
          }
          return _readyFrame('My Workstation');
        },
      ),
    );

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        initialLocale: const Locale('en'),
        autoConnectOnStart: true,
      ),
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 300));

    // Connected over Blind Relay -> AppBar pill shows Relay badge
    expect(ctrl.activeTransport, equals(ActiveTransportKind.relay));
    expect(find.byKey(const Key('transport_badge_relay')), findsOneWidget);
    expect(find.text('Relay'), findsOneWidget);

    // Open Host Switcher -> host tile shows Relay badge & Edit dialog exposes Relay URL field
    await tester.tap(find.byKey(const Key('host_switcher_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('host_relay_badge_d_race_1')), findsOneWidget);

    await tester.tap(find.byKey(const Key('edit_host_btn_d_race_1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('edit_host_relay_field')), findsOneWidget);

    // Invalid relay URL shows inline validation error without closing dialog
    await tester.enterText(find.byKey(const Key('edit_host_relay_field')), 'https://not-ws.example');
    await tester.tap(find.byKey(const Key('confirm_edit_host_btn')));
    await tester.pumpAndSettle();
    expect(find.text('Relay URL must be a valid ws:// or wss:// URL'), findsOneWidget);

    // Valid updated relay URL saves cleanly while preserving pinned Ed25519 key
    const updatedRelay = 'wss://relay2.example.com/c/ch_ui';
    await tester.enterText(find.byKey(const Key('edit_host_relay_field')), updatedRelay);
    await tester.tap(find.byKey(const Key('confirm_edit_host_btn')));
    await tester.pumpAndSettle(const Duration(milliseconds: 200));

    final saved = await store.loadHosts();
    expect(saved.single.relayUrl, equals(updatedRelay));
    expect(saved.single.daemonIdentityPub, equals(dpk));

    ctrl.dispose();
  });

  testWidgets(
      'Phase 4 Batch 3 adversarial regressions: P1-2 post-demo listThreads fail resets state, P2-5 cold-boot empty-cache network recovery, P3-6 360dp @ 1.6x zero overflow',
      (tester) async {
    final dpk = toBase64Url(randomBytes(32));
    final tok = toBase64Url(randomBytes(32));
    const lanUrl = 'ws://192.168.1.50:8765/ws';
    const relayUrl = 'wss://relay.example.com/c/ch_reg';

    // P1-2: From Demo Mode -> pair succeeds -> Demo Mode exits -> listThreads() fails -> must reset to error + ActiveTransportKind.none
    final ctrlDemoFail = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      lanHeadStart: const Duration(milliseconds: 30),
      autoReconnectDelays: const [],
      clientFactory: (opts) => _ScriptedRaceClient(
        opts,
        onConnect: () async => _readyFrame('PostDemo Host'),
        onListThreads: () async => throw KiteonClientException('Socket dropped mid-sync', code: 'CLOSED_EARLY'),
      ),
    );
    await ctrlDemoFail.initialize();
    expect(await ctrlDemoFail.enterDemoMode(), isTrue);
    expect(ctrlDemoFail.isDemoMode, isTrue);
    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: lanUrl,
      relayUrl: relayUrl,
      daemonIdentityPub: dpk,
      pairingToken: tok,
      daemonName: 'PostDemo Host',
    ));
    expect(await ctrlDemoFail.pairAndConnect(uri), isFalse);
    expect(ctrlDemoFail.isDemoMode, isFalse);
    expect(ctrlDemoFail.connectionState, equals(KiteonConnectionState.error));
    expect(ctrlDemoFail.activeTransport, equals(ActiveTransportKind.none));
    ctrlDemoFail.dispose();

    // P2-5: Cold boot offline with saved host & EMPTY local cache -> network restored -> NetworkMonitor recovers automatically
    final storeCold = HostStore(InMemoryKeyValueStore());
    await storeCold.saveHost(HostProfile(
      daemonId: 'd_cold',
      daemonName: 'Cold Boot Host',
      url: lanUrl,
      relayUrl: relayUrl,
      daemonIdentityPub: dpk,
      addedAt: 1,
    ));
    var networkOnline = false;
    final ctrlCold = SessionController(
      hostStore: storeCold,
      lanHeadStart: const Duration(milliseconds: 30),
      autoReconnectDelays: const [],
      clientFactory: (opts) => _ScriptedRaceClient(
        opts,
        onConnect: () async {
          if (!networkOnline || opts.url == lanUrl) {
            throw KiteonClientException('Offline', code: 'CONNECT_FAILED');
          }
          return _readyFrame('Cold Boot Host');
        },
      ),
    );
    await ctrlCold.initialize(autoConnect: true);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    expect(ctrlCold.isConnected, isFalse);
    expect(ctrlCold.activeHost?.daemonIdentityPub, equals(dpk));

    networkOnline = true;
    await ctrlCold.handleNetworkChanged();
    expect(ctrlCold.isConnected, isTrue);
    expect(ctrlCold.activeTransport, equals(ActiveTransportKind.relay));
    ctrlCold.dispose();

    // P3-6: Narrow 360dp @ 1.6x text scale in HostSwitcherSheet with long host name + Active + Relay badges -> zero overflow
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final storeNarrow = HostStore(InMemoryKeyValueStore());
    await storeNarrow.saveHost(HostProfile(
      daemonId: 'd_narrow',
      daemonName: 'Very Long Production Build Workstation Alpha',
      url: lanUrl,
      relayUrl: relayUrl,
      daemonIdentityPub: dpk,
      addedAt: 1,
    ));
    final ctrlNarrow = SessionController(
      hostStore: storeNarrow,
      lanHeadStart: const Duration(milliseconds: 30),
      autoReconnectDelays: const [],
      clientFactory: (opts) => _ScriptedRaceClient(
        opts,
        onConnect: () async {
          if (opts.url == lanUrl) throw KiteonClientException('LAN down', code: 'CONNECT_FAILED');
          return _readyFrame('Very Long Production Build Workstation Alpha');
        },
      ),
    );
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(360, 740), textScaler: TextScaler.linear(1.6)),
        child: KiteonApp(
          controller: ctrlNarrow,
          initialLocale: const Locale('zh', 'CN'),
          autoConnectOnStart: true,
        ),
      ),
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    await tester.tap(find.byKey(const Key('host_switcher_btn')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    ctrlNarrow.dispose();
  });

  test('P0 perf: cellular skips private LAN wait, instant Wi-Fi->cellular failover, remembered Relay race, and HostStore caches derived pub key', () async {
    final dpk = toBase64Url(randomBytes(32));
    const lanUrl = 'ws://192.168.1.88:8765/ws';
    const relayUrl = 'wss://relay.example.com/c/ch_p0';

    // 1. HostStore persists derived public key alongside seed and fails closed on corrupted pub
    final kv = InMemoryKeyValueStore();
    final hs = HostStore(kv);
    final id1 = await hs.loadOrCreateIdentity();
    final storedRaw = await kv.read('kiteon.device_identity.v1');
    expect(storedRaw, contains('"pub"'));
    final id2 = await hs.loadOrCreateIdentity();
    expect(id2.clientId, equals(id1.clientId));
    expect(id2.keyPair.publicKey, equals(id1.keyPair.publicKey));
    expect(id2.keyPair.privateKey, equals(id1.keyPair.privateKey));

    // Legacy record without cached pub backfills cleanly
    final legacyKv = InMemoryKeyValueStore();
    await legacyKv.write(
      'kiteon.device_identity.v1',
      '{"clientId":"mobile_legacy","seed":"${id1.keyPair.privateKeyBase64Url}"}',
    );
    final legacyHs = HostStore(legacyKv);
    final legacyId = await legacyHs.loadOrCreateIdentity();
    expect(legacyId.keyPair.publicKey, equals(id1.keyPair.publicKey));
    await Future<void>.delayed(Duration.zero);
    expect(await legacyKv.read('kiteon.device_identity.v1'), contains('"pub"'));

    // Corrupted cached pub fails closed
    final badPubKv = InMemoryKeyValueStore();
    await badPubKv.write(
      'kiteon.device_identity.v1',
      '{"clientId":"mobile_bad","seed":"${id1.keyPair.privateKeyBase64Url}","pub":"not_valid_base64!"}',
    );
    await expectLater(
      HostStore(badPubKv).loadOrCreateIdentity(),
      throwsA(isA<HostStoreException>()),
    );

    // 2. Cellular + private LAN URL -> starts Relay at t=0 without touching LAN at all!
    final cellStore = HostStore(InMemoryKeyValueStore());
    final host = HostProfile(
      daemonId: 'd_cell',
      daemonName: 'Home Box',
      url: lanUrl,
      relayUrl: relayUrl,
      daemonIdentityPub: dpk,
      addedAt: 1,
    );
    await cellStore.saveHost(host);
    final cellMonitor = InMemoryNetworkMonitor(initialTransport: NetworkTransportType.cellular);
    final attemptedCell = <String>[];
    final swCell = Stopwatch()..start();
    final ctrlCell = SessionController(
      hostStore: cellStore,
      networkMonitor: cellMonitor,
      lanHeadStart: const Duration(seconds: 5),
      autoReconnectDelays: const [],
      clientFactory: (opts) {
        attemptedCell.add(opts.url);
        return _ScriptedRaceClient(opts, onConnect: () async => _readyFrame('Home Box'));
      },
    );
    await ctrlCell.initialize();
    expect(await ctrlCell.connectSavedHost(host), isTrue);
    swCell.stop();
    expect(ctrlCell.activeTransport, equals(ActiveTransportKind.relay));
    expect(attemptedCell, equals([relayUrl]), reason: 'Cellular must connect directly to Relay without wasting a LAN attempt');
    expect(swCell.elapsedMilliseconds, lessThan(1000));
    ctrlCell.dispose();
    await cellMonitor.dispose();

    // 3. Cellular Relay-first still falls back to LAN if Relay fails with transport error
    final fallbackMonitor = InMemoryNetworkMonitor(initialTransport: NetworkTransportType.cellular);
    final attemptedFallback = <String>[];
    final ctrlFallback = SessionController(
      hostStore: cellStore,
      networkMonitor: fallbackMonitor,
      lanHeadStart: const Duration(seconds: 5),
      autoReconnectDelays: const [],
      clientFactory: (opts) {
        attemptedFallback.add(opts.url);
        return _ScriptedRaceClient(
          opts,
          onConnect: () async {
            if (opts.url == relayUrl) {
              throw KiteonClientException('Relay unreachable', code: 'CONNECT_FAILED');
            }
            return _readyFrame('Home Box');
          },
        );
      },
    );
    await ctrlFallback.initialize();
    expect(await ctrlFallback.connectSavedHost(host), isTrue);
    expect(ctrlFallback.activeTransport, equals(ActiveTransportKind.lan));
    expect(attemptedFallback, equals([relayUrl, lanUrl]));
    ctrlFallback.dispose();
    await fallbackMonitor.dispose();

    // 4. Wi-Fi -> cellular while on private LAN skips the 5s ping timeout and fails over immediately!
    final handoffMonitor = InMemoryNetworkMonitor(initialTransport: NetworkTransportType.wifi);
    var pingCalls = 0;
    final ctrlHandoff = SessionController(
      hostStore: cellStore,
      networkMonitor: handoffMonitor,
      lanHeadStart: const Duration(seconds: 5),
      networkProbeTimeout: const Duration(seconds: 5),
      autoReconnectDelays: const [],
      clientFactory: (opts) => _ScriptedRaceClient(
        opts,
        onConnect: () async => _readyFrame('Home Box'),
        onPing: () async {
          pingCalls += 1;
          await Future<void>.delayed(const Duration(seconds: 10));
          return 0;
        },
      ),
    );
    await ctrlHandoff.initialize();
    expect(await ctrlHandoff.connectSavedHost(host), isTrue);
    expect(ctrlHandoff.activeTransport, equals(ActiveTransportKind.lan));

    final swHandoff = Stopwatch()..start();
    handoffMonitor.currentTransport = NetworkTransportType.cellular;
    await ctrlHandoff.handleNetworkChanged(transport: NetworkTransportType.cellular);
    // Allow unawaited reconnectAndSync() to finish
    for (var i = 0; i < 40 && ctrlHandoff.activeTransport != ActiveTransportKind.relay; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    swHandoff.stop();
    expect(ctrlHandoff.activeTransport, equals(ActiveTransportKind.relay));
    expect(pingCalls, equals(0), reason: 'Wi-Fi -> cellular on private LAN must skip dead-socket ping completely');
    expect(swHandoff.elapsedMilliseconds, lessThan(1000));

    // 5. Remembered Relay win on foreign Wi-Fi starts LAN & Relay simultaneously (0ms wait) on reconnect;
    //    switching back to Wi-Fi clears remembered Relay preference so LAN gets its head start again.
    final memMonitor = InMemoryNetworkMonitor(initialTransport: NetworkTransportType.other);
    var lanStalled = true;
    final createdMem = <String>[];
    final ctrlMem = SessionController(
      hostStore: cellStore,
      networkMonitor: memMonitor,
      lanHeadStart: const Duration(milliseconds: 80),
      autoReconnectDelays: const [],
      clientFactory: (opts) {
        createdMem.add(opts.url);
        return _ScriptedRaceClient(
          opts,
          onConnect: () async {
            if (opts.url == lanUrl && lanStalled) {
              await Future<void>.delayed(const Duration(seconds: 5));
            }
            return _readyFrame('Home Box');
          },
        );
      },
    );
    await ctrlMem.initialize();
    // First connect on foreign network: waits 80ms head-start, Relay wins and is remembered
    expect(await ctrlMem.connectSavedHost(host), isTrue);
    expect(ctrlMem.activeTransport, equals(ActiveTransportKind.relay));

    // Second connect on same network: starts LAN & Relay immediately (0ms wait)!
    createdMem.clear();
    final swMem = Stopwatch()..start();
    expect(await ctrlMem.reconnectAndSync(), isTrue);
    swMem.stop();
    expect(ctrlMem.activeTransport, equals(ActiveTransportKind.relay));
    expect(createdMem, containsAll([lanUrl, relayUrl]));
    expect(swMem.elapsedMilliseconds, lessThan(70), reason: 'Remembered Relay win must start Relay immediately at t=0');

    // Switch back to Wi-Fi where LAN works -> clears remembered Relay preference, LAN wins without touching Relay!
    lanStalled = false;
    createdMem.clear();
    memMonitor.currentTransport = NetworkTransportType.wifi;
    await ctrlMem.handleNetworkChanged(transport: NetworkTransportType.wifi);
    expect(await ctrlMem.reconnectAndSync(), isTrue);
    expect(ctrlMem.activeTransport, equals(ActiveTransportKind.lan));
    expect(createdMem, equals([lanUrl]));

    ctrlHandoff.dispose();
    await handoffMonitor.dispose();
    ctrlMem.dispose();
    await memMonitor.dispose();

    // 6. Audit P2-3 regression: Wi-Fi -> cellular arriving while a connect race is stalled (_busy == true)
    //    must abort the stalled LAN race immediately and win via cellular Relay-first!
    final busyMonitor = InMemoryNetworkMonitor(initialTransport: NetworkTransportType.wifi);
    final stalledBusyLan = Completer<ServerReadyInfo>();
    final busyClients = <String, _ScriptedRaceClient>{};
    final ctrlBusy = SessionController(
      hostStore: cellStore,
      networkMonitor: busyMonitor,
      lanHeadStart: const Duration(seconds: 5),
      autoReconnectDelays: const [],
      clientFactory: (opts) {
        final c = _ScriptedRaceClient(
          opts,
          onConnect: () => opts.url == lanUrl
              ? stalledBusyLan.future
              : Future<ServerReadyInfo>.value(_readyFrame('Home Box')),
        );
        busyClients[opts.url] = c;
        return c;
      },
    );
    await ctrlBusy.initialize();
    final initialStalledFuture = ctrlBusy.connectSavedHost(host);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrlBusy.isBusy, isTrue);
    expect(busyClients.containsKey(lanUrl), isTrue);

    busyMonitor.currentTransport = NetworkTransportType.cellular;
    await ctrlBusy.handleNetworkChanged(transport: NetworkTransportType.cellular);
    for (var i = 0; i < 40 && ctrlBusy.activeTransport != ActiveTransportKind.relay; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await initialStalledFuture, isFalse);
    expect(ctrlBusy.isConnected, isTrue);
    expect(ctrlBusy.activeTransport, equals(ActiveTransportKind.relay));
    expect(busyClients[lanUrl]!.disposed, isTrue);
    ctrlBusy.dispose();
    await busyMonitor.dispose();

    // 7. Audit P3-7 regression: Background cellular -> Wi-Fi transition clears stale Relay preference on resume
    final resumeMonitor = InMemoryNetworkMonitor(initialTransport: NetworkTransportType.cellular);
    final attemptedResume = <String>[];
    final ctrlResume = SessionController(
      hostStore: cellStore,
      networkMonitor: resumeMonitor,
      lanHeadStart: const Duration(milliseconds: 120),
      autoReconnectDelays: const [],
      clientFactory: (opts) {
        attemptedResume.add(opts.url);
        return _ScriptedRaceClient(opts, onConnect: () async => _readyFrame('Home Box'));
      },
    );
    await ctrlResume.initialize();
    expect(await ctrlResume.connectSavedHost(host), isTrue);
    expect(ctrlResume.activeTransport, equals(ActiveTransportKind.relay));

    // Simulate background disconnect while user walks home onto Wi-Fi
    await ctrlResume.disconnectForBackground();
    resumeMonitor.currentTransport = NetworkTransportType.wifi;
    ctrlResume.syncNetworkTransportOnResume(NetworkTransportType.wifi);
    attemptedResume.clear();
    expect(await ctrlResume.reconnectAndSync(), isTrue);
    expect(ctrlResume.activeTransport, equals(ActiveTransportKind.lan));
    expect(attemptedResume, equals([lanUrl]),
        reason: 'Resuming on home Wi-Fi after background cellular session must give LAN a fresh head start');
    ctrlResume.dispose();
    await resumeMonitor.dispose();
  });
}
