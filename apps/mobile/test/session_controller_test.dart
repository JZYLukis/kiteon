import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';

class _UnitFakeClient extends KiteonClient {
  _UnitFakeClient(super.options, this.log);

  final List<String> log;
  bool _connected = false;
  final StreamController<EventRecord> _ev = StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _sync = StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _upd = StreamController<ThreadSummary>.broadcast();
  final StreamController<KiteonConnectionState> _st = StreamController<KiteonConnectionState>.broadcast();

  @override
  Stream<EventRecord> get events => _ev.stream;
  @override
  Stream<SyncBatch> get syncBatches => _sync.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _upd.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _st.stream;
  @override
  bool get isConnected => _connected;

  @override
  Future<ServerReadyInfo> connect() async {
    log.add('connect:${options.pairingToken != null ? 'pair' : 'saved'}');
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(daemonId: 'd1', daemonName: 'Host', paired: true);
  }

  @override
  Future<List<ThreadSummary>> listThreads() async {
    log.add('listThreads');
    return const [
      ThreadSummary(
        threadId: 't1',
        title: 'Main',
        cwd: '/workspace',
        activeSegmentId: 's1',
        activeEngineId: 'agy',
        status: 'idle',
        latestSeq: 2,
        createdAt: 1,
        updatedAt: 2,
      ),
    ];
  }

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0}) async {
    log.add('subscribe:$threadId:$afterSeq');
    final batch = SyncBatch(
      threadId: threadId,
      thread: const ThreadSummary(
        threadId: 't1',
        title: 'Main',
        cwd: '/workspace',
        activeSegmentId: 's1',
        activeEngineId: 'agy',
        status: 'idle',
        latestSeq: 2,
        createdAt: 1,
        updatedAt: 2,
      ),
      segments: const [],
      events: afterSeq < 2
          ? const [
              EventRecord(
                seq: 1,
                ts: 1,
                threadId: 't1',
                segmentId: 's1',
                kind: 'user_message',
                payload: {'text': 'hi'},
              ),
              EventRecord(
                seq: 2,
                ts: 2,
                threadId: 't1',
                segmentId: 's1',
                kind: 'turn_completed',
                payload: {'stopReason': 'end_turn'},
              ),
            ]
          : const [],
      latestSeq: 2,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    );
    _sync.add(batch);
    return batch;
  }

  @override
  Future<bool> cancelTurn(String threadId) async {
    log.add('cancel:$threadId');
    return true;
  }

  @override
  Future<void> dispose() async {
    log.add('dispose');
    _connected = false;
    await _ev.close();
    await _sync.close();
    await _upd.close();
    await _st.close();
    await super.dispose();
  }
}

void main() {
  test('HostStore persists device identity and hosts without pairing tokens', () async {
    final kv = InMemoryKeyValueStore();
    final store = HostStore(kv);

    final id1 = await store.loadOrCreateIdentity();
    final id2 = await store.loadOrCreateIdentity();
    expect(id2.clientId, equals(id1.clientId));
    expect(id2.keyPair.publicKeyBase64Url, equals(id1.keyPair.publicKeyBase64Url));

    final host = HostProfile(
      daemonId: 'd1',
      daemonName: 'Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      addedAt: 100,
    );
    final saved = await store.saveHost(host);
    expect(saved.length, equals(1));

    final afterRemove = await store.removeHost(host.daemonIdentityPub);
    expect(afterRemove, isEmpty);
  });

  test('SessionController reconnectAndSync tears down old client and syncs with exact afterSeq', () async {
    final kv = InMemoryKeyValueStore();
    final log = <String>[];
    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) => _UnitFakeClient(opts, log),
    );
    await controller.initialize();

    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      pairingToken: toBase64Url(randomBytes(32)),
      daemonName: 'Host',
    ));

    expect(await controller.pairAndConnect(uri), isTrue);
    await controller.selectThread('t1');
    expect(controller.activeTimeline?.lastSeq, equals(2));

    expect(await controller.reconnectAndSync(), isTrue);
    expect(controller.isBusy, isFalse);
    expect(controller.lastError, isNull);
    expect(
      log,
      equals([
        'connect:pair',
        'listThreads',
        'subscribe:t1:0',
        'dispose',
        'connect:saved',
        'listThreads',
        'subscribe:t1:2',
      ]),
    );

    await controller.cancelTurn();
    expect(log.last, equals('cancel:t1'));

    await controller.disconnect();
    expect(controller.isConnected, isFalse);

    controller.dispose();
  });

  test('SessionController deduplicates concurrent initialize + pairAndConnect and cancels stale connect on disconnect',
      () async {
    final kv = InMemoryKeyValueStore();
    final slowConnect = Completer<ServerReadyInfo>();
    final disposedClients = <int>[];
    var clientSeq = 0;

    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) => _SlowConnectClient(
        opts,
        id: ++clientSeq,
        connectFuture: slowConnect.future,
        onDisposed: disposedClients.add,
      ),
    );

    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      pairingToken: toBase64Url(randomBytes(32)),
      daemonName: 'Host',
    ));

    // Fire initialize() and pairAndConnect() concurrently — must share the same Ed25519 identity
    final initFuture = controller.initialize();
    final connectFuture = controller.pairAndConnect(uri);
    await initFuture;
    expect(controller.isBusy, isTrue);

    // Disconnect while connect() is still pending
    await controller.disconnect();
    expect(controller.isBusy, isFalse);
    expect(controller.isConnected, isFalse);

    // Late completion of the stale handshake must NOT flip state back to connected
    slowConnect.complete(const ServerReadyInfo(daemonId: 'd1', daemonName: 'Host', paired: true));
    expect(await connectFuture, isFalse);
    expect(controller.isConnected, isFalse);
    expect(disposedClients, contains(1));

    controller.dispose();
  });

  test('P1-3: Switching hosts isolates timelines & afterSeq, failed switch clears old activeHost, removeHost disconnects',
      () async {
    final kv = InMemoryKeyValueStore();
    final log = <String>[];
    final pubA = toBase64Url(randomBytes(32));
    final pubB = toBase64Url(randomBytes(32));
    var failHostB = false;

    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) => _MultiHostFakeClient(
        opts,
        log,
        shouldFail: failHostB && opts.pinnedDaemonIdentityPub == pubB,
      ),
    );
    await controller.initialize();

    final uriA = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: pubA,
      pairingToken: toBase64Url(randomBytes(32)),
      daemonName: 'Host A',
    ));
    final uriB = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8766/ws',
      daemonIdentityPub: pubB,
      pairingToken: toBase64Url(randomBytes(32)),
      daemonName: 'Host B',
    ));

    expect(await controller.pairAndConnect(uriA), isTrue);
    await controller.selectThread('t1');
    expect(controller.activeTimeline?.lastSeq, equals(2));

    // Failed connect to Host B must clear Host A's activeHost & timelines
    failHostB = true;
    expect(await controller.pairAndConnect(uriB), isFalse);
    expect(controller.activeHost, isNull);
    expect(controller.threads, isEmpty);
    expect(await controller.reconnectAndSync(), isFalse);

    // Succeed connecting to Host B -> selecting same threadId 't1' MUST pass afterSeq=0
    failHostB = false;
    log.clear();
    expect(await controller.pairAndConnect(uriB), isTrue);
    await controller.selectThread('t1');
    expect(log, contains('subscribe:t1:0'));

    // Removing the currently active host disconnects and clears activeHost
    await controller.removeSavedHost(pubB);
    expect(controller.isConnected, isFalse);
    expect(controller.activeHost, isNull);

    controller.dispose();
  });

  test('P1-4: HostStore never silently overwrites corrupted records and initialize() catches storage errors safely',
      () async {
    final kv = InMemoryKeyValueStore();
    await kv.write('kiteon.device_identity.v1', '{corrupted');
    await kv.write('kiteon.paired_hosts.v1', 'not-a-list');
    final store = HostStore(kv);

    await expectLater(store.loadOrCreateIdentity(), throwsA(isA<HostStoreException>()));
    expect(await kv.read('kiteon.device_identity.v1'), equals('{corrupted'));

    await expectLater(store.loadHosts(), throwsA(isA<HostStoreException>()));
    expect(await kv.read('kiteon.paired_hosts.v1'), equals('not-a-list'));

    // initialize() surfaces error cleanly into controller.lastError without throwing
    final controller = SessionController(hostStore: HostStore(_ThrowingStore()));
    await controller.initialize();
    expect(controller.lastError, contains('Keychain locked'));
    controller.dispose();
  });

  test('P2-7: Rapid selectThread ignores stale sync_batch and unsubscribes previous thread', () async {
    final kv = InMemoryKeyValueStore();
    final t1Completer = Completer<SyncBatch>();
    final unsubscribed = <String>[];
    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) => _RaceThreadClient(opts, t1Completer: t1Completer, unsubscribed: unsubscribed),
    );
    await controller.initialize();

    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      pairingToken: toBase64Url(randomBytes(32)),
    ));
    expect(await controller.pairAndConnect(uri), isTrue);

    final fA = controller.selectThread('t1');
    final fB = controller.selectThread('t2');
    await fB;
    expect(controller.selectedThreadId, equals('t2'));
    expect(unsubscribed, contains('t1'));

    // Complete stale t1 subscribe after t2 is already active
    t1Completer.complete(const SyncBatch(
      threadId: 't1',
      thread: ThreadSummary(
        threadId: 't1',
        title: 'Thread 1',
        cwd: '/a',
        activeSegmentId: 's1',
        activeEngineId: 'agy',
        status: 'idle',
        latestSeq: 1,
        createdAt: 1,
        updatedAt: 1,
      ),
      segments: [],
      events: [],
      latestSeq: 1,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
    ));
    await fA;
    expect(controller.selectedThreadId, equals('t2'));

    controller.dispose();
  });

  test('P1-3, P1-4, P1-5: Demo mode ignores corrupted keychain, preserves state on reconnect, and resists autoConnect race',
      () async {
    // P1-3: Corrupted identity storage must NOT block Demo Mode or get overwritten
    final corruptedKv = InMemoryKeyValueStore();
    await corruptedKv.write('kiteon.device_identity.v1', '{corrupted');
    final demoCtrl = SessionController(hostStore: HostStore(corruptedKv));
    await demoCtrl.initialize();
    expect(await demoCtrl.enterDemoMode(), isTrue);
    expect(demoCtrl.isDemoMode, isTrue);
    expect(await corruptedKv.read('kiteon.device_identity.v1'), equals('{corrupted'));

    // P1-4: reconnectAndSync in Demo Mode preserves user-created thread & prompt history
    await demoCtrl.createThread('/workspace/custom-demo');
    final createdId = demoCtrl.selectedThreadId!;
    expect(await demoCtrl.sendPrompt('Keep me after reconnect'), isTrue);
    await Future<void>.delayed(Duration.zero);
    final seqBefore = demoCtrl.activeTimeline!.lastSeq;
    final entriesBefore = demoCtrl.activeTimeline!.entries.length;
    expect(seqBefore, equals(5));
    expect(await demoCtrl.reconnectAndSync(), isTrue);
    expect(demoCtrl.threads.any((t) => t.threadId == createdId), isTrue);
    expect(demoCtrl.activeTimeline!.lastSeq, equals(seqBefore));
    expect(demoCtrl.activeTimeline!.entries.length, equals(entriesBefore));
    expect(demoCtrl.activeTimeline!.entries.any((e) => e.text.contains('Keep me after reconnect')), isTrue);
    demoCtrl.dispose();

    // P1-5: Delayed initialize(autoConnect: true) must NOT override explicit enterDemoMode()
    final hostsGate = Completer<String?>();
    final slowKv = _DelayedHostsStore(hostsGate);
    var realConnects = 0;
    final raceCtrl = SessionController(
      hostStore: HostStore(slowKv),
      clientFactory: (opts) {
        realConnects += 1;
        return _UnitFakeClient(opts, <String>[]);
      },
    );
    final initFuture = raceCtrl.initialize(autoConnect: true);
    expect(await raceCtrl.enterDemoMode(), isTrue);
    hostsGate.complete(
      '[{"daemonId":"d1","daemonName":"Host","url":"ws://127.0.0.1:8765/ws","daemonIdentityPub":"${toBase64Url(randomBytes(32))}","addedAt":1}]',
    );
    await initFuture;
    expect(raceCtrl.isDemoMode, isTrue);
    expect(realConnects, equals(0));
    raceCtrl.dispose();
  });

  test('P1-6 & P2-7: DemoKiteonClient enforces connected/disposed guards and preserves currentModelId on setMode',
      () async {
    final zeroKey = Uint8List(kiteonKeyBytes);
    final demo = DemoKiteonClient(KiteonClientOptions(
      url: 'ws://127.0.0.1:0/demo',
      clientId: 'demo',
      clientIdentity: RawKeyPair(publicKey: zeroKey, privateKey: zeroKey),
      pinnedDaemonIdentityPub: toBase64Url(zeroKey),
    ));

    // Before connect -> throws NOT_CONNECTED
    await expectLater(
      demo.listThreads(),
      throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'NOT_CONNECTED')),
    );

    await demo.connect();
    final state = ThreadTimelineState(threadId: 'demo_thr_auth');
    final sub = demo.events.listen(state.applyEvent);
    final batch = await demo.subscribeThread('demo_thr_auth');
    state.applySyncBatch(batch);
    expect(state.config.currentModelId, equals('gemini-2.5-pro'));

    await demo.setMode('demo_thr_auth', 'architect');
    await Future<void>.delayed(Duration.zero);
    expect(state.config.currentModeId, equals('architect'));
    expect(state.config.currentModelId, equals('gemini-2.5-pro'));
    await sub.cancel();

    await demo.disconnect();
    await expectLater(
      demo.sendPrompt('demo_thr_auth', 'hi'),
      throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'NOT_CONNECTED')),
    );

    await demo.dispose();
    await expectLater(
      demo.listThreads(),
      throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'DISCONNECTED')),
    );
  });
}

class _DelayedHostsStore implements SecureKeyValueStore {
  _DelayedHostsStore(this._hostsCompleter);
  final Completer<String?> _hostsCompleter;
  final Map<String, String> _mem = {};

  @override
  Future<void> delete(String key) async => _mem.remove(key);

  @override
  Future<String?> read(String key) {
    if (key == 'kiteon.paired_hosts.v1') return _hostsCompleter.future;
    return Future<String?>.value(_mem[key]);
  }

  @override
  Future<void> write(String key, String value) async => _mem[key] = value;
}

class _ThrowingStore implements SecureKeyValueStore {
  @override
  Future<void> delete(String key) async => throw Exception('Keychain locked');
  @override
  Future<String?> read(String key) async => throw Exception('Keychain locked');
  @override
  Future<void> write(String key, String value) async => throw Exception('Keychain locked');
}

class _MultiHostFakeClient extends _UnitFakeClient {
  _MultiHostFakeClient(super.options, super.log, {required this.shouldFail});
  final bool shouldFail;

  @override
  Future<ServerReadyInfo> connect() async {
    if (shouldFail) {
      throw KiteonClientException('Host unreachable', code: 'CONNECT_FAILED');
    }
    return super.connect();
  }
}

class _RaceThreadClient extends _UnitFakeClient {
  _RaceThreadClient(
    KiteonClientOptions options, {
    required this.t1Completer,
    required this.unsubscribed,
  }) : super(options, <String>[]);

  final Completer<SyncBatch> t1Completer;
  final List<String> unsubscribed;

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0}) {
    if (threadId == 't1') return t1Completer.future;
    return super.subscribeThread(threadId, afterSeq: afterSeq);
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {
    unsubscribed.add(threadId);
  }
}

class _SlowConnectClient extends KiteonClient {
  _SlowConnectClient(
    super.options, {
    required this.id,
    required this.connectFuture,
    required this.onDisposed,
  });

  final int id;
  final Future<ServerReadyInfo> connectFuture;
  final void Function(int id) onDisposed;

  @override
  Future<ServerReadyInfo> connect() => connectFuture;

  @override
  Future<void> dispose() async {
    onDisposed(id);
    await super.dispose();
  }
}
