import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/error_format.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/local_cache.dart';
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
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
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
    expect(seqBefore, equals(6));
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

  test('ADR 0006: SessionController syncs workspaces, selects empty/active workspaces, supports CRUD & SWR cache round-trip',
      () async {
    final kv = InMemoryKeyValueStore();
    final blob = InMemoryBlobStore();
    final cache = LocalCache(blob, debounce: Duration.zero);
    final store = HostStore(kv);
    final daemonPub = toBase64Url(randomBytes(32));
    final pairTok = toBase64Url(randomBytes(32));
    final uri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:9999/ws',
      daemonIdentityPub: daemonPub,
      pairingToken: pairTok,
      daemonName: 'Paseo Host',
    ));

    late _WorkspaceCapableFakeClient fake;
    final ctrl = SessionController(
      hostStore: store,
      localCache: cache,
      clientFactory: (opts) {
        fake = _WorkspaceCapableFakeClient(opts);
        return fake;
      },
    );

    await ctrl.initialize();
    expect(await ctrl.pairAndConnect(uri), isTrue);
    expect(ctrl.workspaceHierarchySupported, isTrue);
    expect(ctrl.projects.length, equals(1));
    expect(ctrl.workspaces.length, equals(2));

    // Selecting workspace with 2 tabs prioritizes waiting_permission tab first
    await ctrl.selectWorkspace('ws_main');
    expect(ctrl.selectedWorkspaceId, equals('ws_main'));
    expect(ctrl.selectedThreadId, equals('t_perm'));
    expect(ctrl.activeWorkspaceThreads.map((t) => t.threadId).toList(), equals(['t_perm', 't_idle']));

    // Deleting active tab inside a workspace auto-switches to remaining sibling tab
    expect(await ctrl.deleteThread('t_perm'), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.selectedWorkspaceId, equals('ws_main'));
    expect(ctrl.selectedThreadId, equals('t_idle'));

    // Selecting empty workspace opens workspace container with selectedThreadId == null
    await ctrl.selectWorkspace('ws_empty');
    expect(ctrl.selectedWorkspaceId, equals('ws_empty'));
    expect(ctrl.selectedThreadId, isNull);
    expect(ctrl.hasOpenConversationOrWorkspace, isTrue);

    // Creating a tab inside empty workspace attaches workspaceId and selects the new tab
    await ctrl.createThread('/worktrees/empty', title: 'First Tab', workspaceId: 'ws_empty');
    expect(ctrl.selectedWorkspaceId, equals('ws_empty'));
    expect(ctrl.selectedThreadId, isNotNull);
    expect(ctrl.activeThread?.workspaceId, equals('ws_empty'));

    // Creating a new worktree workspace opens it cleanly
    final createdWs = await ctrl.createWorkspace(
      kind: 'worktree',
      projectId: 'proj_1',
      mode: 'branch-off',
      branchName: 'feat/tabs',
      title: 'Tabs WT',
    );
    expect(createdWs, isNotNull);
    expect(ctrl.selectedWorkspaceId, equals(createdWs!.workspaceId));
    expect(ctrl.selectedThreadId, isNull);

    // Renaming workspace updates workspace list and sibling thread metadata
    expect(await ctrl.renameWorkspace('ws_empty', 'Empty Renamed'), isTrue);
    expect(
      ctrl.workspaces.firstWhere((w) => w.workspaceId == 'ws_empty').title,
      equals('Empty Renamed'),
    );
    expect(
      ctrl.threads.firstWhere((t) => t.workspaceId == 'ws_empty').workspaceTitle,
      equals('Empty Renamed'),
    );

    // Flush SWR cache and verify cold-boot hydration preserves hierarchy + optional ThreadSummary fields
    await cache.flushAll();
    final snap = await cache.loadHostSnapshot(daemonPub);
    expect(snap, isNotNull);
    expect(snap!.workspaceHierarchySupported, isTrue);
    expect(snap.projects.length, equals(1));
    expect(snap.workspaces.any((w) => w.workspaceId == 'ws_empty' && w.title == 'Empty Renamed'), isTrue);
    expect(snap.threads.any((t) => t.workspaceId == 'ws_empty' && t.workspaceTitle == 'Empty Renamed'), isTrue);

    // Archiving active workspace clears selection and removes associated threads
    await ctrl.selectWorkspace('ws_empty');
    expect(await ctrl.archiveWorkspace('ws_empty'), isTrue);
    expect(ctrl.selectedWorkspaceId, isNull);
    expect(ctrl.selectedThreadId, isNull);
    expect(ctrl.workspaces.any((w) => w.workspaceId == 'ws_empty'), isFalse);
    expect(ctrl.threads.any((t) => t.workspaceId == 'ws_empty'), isFalse);

    // Live workspaces_updated removing currently selected workspace clears dangling selection
    await ctrl.selectWorkspace(createdWs.workspaceId);
    fake.emitWorkspaces(const WorkspaceDirectorySnapshot(supported: true, projects: [], workspaces: []));
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.selectedWorkspaceId, isNull);

    ctrl.dispose();
  });

  test('ADR 0006 Batch 2 audit review regressions: transient refresh error, workspace removal, sibling fallback, DemoClient & error formatting',
      () async {
    final kv = InMemoryKeyValueStore();
    final hostStore = HostStore(kv);
    final blob = InMemoryBlobStore();
    final cache = LocalCache(blob, debounce: Duration.zero);
    await cache.init();

    // 1. Legacy LocalCache JSON without ADR 0006 fields loads cleanly with workspaceHierarchySupported == false
    const legacyPub = 'pub_legacy_swr';
    await blob.write(
      'swr_host_$legacyPub',
      '{"v":1,"savedAt":100,"threads":[{"threadId":"t_old","title":"Legacy","cwd":"/workspace/old","activeSegmentId":"s1","activeEngineId":"agy","status":"running","latestSeq":2,"createdAt":1,"updatedAt":2}],"timelines":{}}',
    );
    final legacySnap = await cache.loadHostSnapshot(legacyPub);
    expect(legacySnap, isNotNull);
    expect(legacySnap!.workspaceHierarchySupported, isFalse);
    expect(legacySnap.projects, isEmpty);
    expect(legacySnap.workspaces, isEmpty);
    expect(legacySnap.threads.single.status, equals('idle'));
    expect(legacySnap.threads.single.workspaceId, isNull);

    // 2. Connect to workspace-capable host
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_paseo_reg',
      daemonName: 'Paseo Reg Host',
      url: 'ws://127.0.0.1:47821/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 1,
    );
    await hostStore.saveHost(host);

    late _WorkspaceCapableFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      localCache: cache,
      clientFactory: (opts) {
        fake = _WorkspaceCapableFakeClient(opts);
        return fake;
      },
    );
    await ctrl.initialize(autoConnect: false);
    expect(await ctrl.connectSavedHost(host), isTrue);
    await ctrl.selectWorkspace('ws_main');
    expect(ctrl.selectedThreadId, equals('t_perm'));

    // P2-1: Transient TIMEOUT during refreshThreads preserves live workspace hierarchy & cache
    fake.nextListWorkspacesError = KiteonClientException('Timed out', code: 'TIMEOUT');
    await ctrl.refreshThreads();
    expect(ctrl.workspaceHierarchySupported, isTrue);
    expect(ctrl.workspaces.length, equals(2));
    expect(ctrl.selectedWorkspaceId, equals('ws_main'));

    // P2-4: selectWorkspace ignores unknown workspace ID instead of entering dangling empty state
    await ctrl.selectWorkspace('ws_does_not_exist');
    expect(ctrl.selectedWorkspaceId, equals('ws_main'));
    expect(ctrl.selectedThreadId, equals('t_perm'));

    // P2-3: Remote deletion of active tab during refreshThreads falls back to remaining sibling tab
    fake.removeThreadRemotely('t_perm');
    await ctrl.refreshThreads();
    expect(ctrl.selectedWorkspaceId, equals('ws_main'));
    expect(ctrl.selectedThreadId, equals('t_idle'));

    // P2-2: External rename via workspaces_updated syncs workspaceTitle on threads
    fake.emitWorkspaces(const WorkspaceDirectorySnapshot(
      supported: true,
      projects: [
        ProjectDescriptor(projectId: 'proj_1', name: 'Demo Repo', rootPath: '/workspace/demo', kind: 'git'),
      ],
      workspaces: [
        WorkspaceDescriptor(
          workspaceId: 'ws_main',
          title: 'Main Renamed Externally',
          cwd: '/workspace/demo',
          projectId: 'proj_1',
          projectName: 'Demo Repo',
          kind: 'directory',
          branch: 'main',
          pinned: true,
          updatedAt: 250,
        ),
        WorkspaceDescriptor(
          workspaceId: 'ws_empty',
          title: 'feat/empty',
          cwd: '/worktrees/empty',
          projectId: 'proj_1',
          projectName: 'Demo Repo',
          kind: 'worktree',
          branch: 'feat/empty',
          updatedAt: 100,
        ),
      ],
    ));
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.activeThread?.workspaceTitle, equals('Main Renamed Externally'));

    // P2-6: createThread persists created thread to LocalCache even if subscribeThread times out
    fake.failNextSubscribe = true;
    await ctrl.createThread('/worktrees/empty', workspaceId: 'ws_empty', title: 'Survives Sub Fail');
    await cache.flushAll();
    final afterFailSnap = await cache.loadHostSnapshot(daemonPub);
    expect(afterFailSnap?.threads.any((t) => t.title == 'Survives Sub Fail'), isTrue);

    // P2-4: thread_updated delivering workspaceId syncs _selectedWorkspaceId on active thread
    await ctrl.selectWorkspace('ws_main');
    expect(ctrl.selectedThreadId, equals('t_idle'));
    fake.emitThreadUpdated(ctrl.activeThread!.copyWith(workspaceId: 'ws_empty'));
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.selectedWorkspaceId, equals('ws_empty'));

    // P2-2: workspaces_updated removing the active workspace clears BOTH _selectedWorkspaceId AND dangling _selectedThreadId
    fake.emitWorkspaces(const WorkspaceDirectorySnapshot(
      supported: true,
      projects: [
        ProjectDescriptor(projectId: 'proj_1', name: 'Demo Repo', rootPath: '/workspace/demo', kind: 'git'),
      ],
      workspaces: [
        WorkspaceDescriptor(
          workspaceId: 'ws_main',
          title: 'Main Renamed Externally',
          cwd: '/workspace/demo',
          projectId: 'proj_1',
          projectName: 'Demo Repo',
          kind: 'directory',
          branch: 'main',
          pinned: true,
          updatedAt: 250,
        ),
      ],
    ));
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.selectedWorkspaceId, isNull);
    expect(ctrl.selectedThreadId, isNull);
    expect(ctrl.activeWorkspaceThreads, isEmpty);

    // P2-5: DemoKiteonClient throws UNSUPPORTED_BY_BACKEND (not NOT_CONNECTED) for workspace mutations
    final demoClient = DemoKiteonClient(
      KiteonClientOptions(
        url: 'ws://127.0.0.1:0/demo',
        clientId: 'demo_test',
        clientLabel: 'Demo',
        clientIdentity: RawKeyPair(publicKey: Uint8List(32), privateKey: Uint8List(32)),
        pinnedDaemonIdentityPub: toBase64Url(Uint8List(32)),
      ),
    );
    await demoClient.connect();
    await expectLater(
      demoClient.createWorkspace(kind: 'directory', path: '/workspace/a'),
      throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'UNSUPPORTED_BY_BACKEND')),
    );
    await expectLater(
      demoClient.renameWorkspace(workspaceId: 'ws_1', title: 'New'),
      throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'UNSUPPORTED_BY_BACKEND')),
    );
    await expectLater(
      demoClient.archiveWorkspace('ws_1'),
      throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'UNSUPPORTED_BY_BACKEND')),
    );
    await demoClient.dispose();

    // P3-7: Bilingual error_format mappings for workspace error codes
    const zh = KiteonStrings(true);
    const en = KiteonStrings(false);
    expect(formatUserFriendlyError('KiteonClientException(WORKSPACE_NOT_FOUND: gone)', zh), equals(zh.errWorkspaceNotFound));
    expect(formatUserFriendlyError('KiteonClientException(UNSUPPORTED_BY_BACKEND: no)', en), equals(en.errUnsupportedByBackend));
    expect(formatUserFriendlyError('KiteonClientException(INVALID_WORKSPACE: bad)', zh), equals(zh.errInvalidWorkspace));
    expect(formatUserFriendlyError('KiteonClientException(CREATE_WORKSPACE_FAILED: git)', en), equals(en.errCreateWorkspaceFailed));
    expect(formatUserFriendlyError('KiteonClientException(RENAME_WORKSPACE_FAILED: err)', zh), equals(zh.errRenameWorkspaceFailed));
    expect(formatUserFriendlyError('KiteonClientException(ARCHIVE_WORKSPACE_FAILED: cancel)', zh), equals(zh.errArchiveWorkspaceFailed));
    expect(formatUserFriendlyError('KiteonClientException(INVALID_TITLE: Invalid workspace title)', zh), equals(zh.errInvalidWorkspaceTitle));
    expect(formatUserFriendlyError('KiteonClientException(INVALID_TITLE: Invalid thread title)', zh), equals(zh.errInvalidThreadTitle));

    // P3-8: ThreadSummary.fromJson trims workspaceId/projectId cleanly
    final trimmedThread = ThreadSummary.fromJson(const {
      'threadId': 't_trim',
      'title': 'Trimmed',
      'cwd': '/workspace/demo',
      'activeSegmentId': 's1',
      'activeEngineId': 'claude',
      'status': 'idle',
      'latestSeq': 1,
      'createdAt': 1,
      'updatedAt': 2,
      'projectId': ' proj_1 ',
      'workspaceId': ' ws_1 ',
    });
    expect(trimmedThread.projectId, equals('proj_1'));
    expect(trimmedThread.workspaceId, equals('ws_1'));

    ctrl.dispose();
  });
}

class _WorkspaceCapableFakeClient extends KiteonClient {
  _WorkspaceCapableFakeClient(super.options);

  bool _connected = false;
  int _nextTab = 1;
  int _nextWs = 1;
  Object? nextListWorkspacesError;
  bool failNextSubscribe = false;
  final List<String> subscribeLog = [];
  final StreamController<EventRecord> _ev = StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _sync = StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _upd = StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _del = StreamController<String>.broadcast();
  final StreamController<WorkspaceDirectorySnapshot> _wsUpd =
      StreamController<WorkspaceDirectorySnapshot>.broadcast();
  final StreamController<KiteonConnectionState> _st = StreamController<KiteonConnectionState>.broadcast();

  final List<ProjectDescriptor> _projects = [
    const ProjectDescriptor(projectId: 'proj_1', name: 'Demo Repo', rootPath: '/workspace/demo', kind: 'git'),
  ];
  final List<WorkspaceDescriptor> _workspaces = [
    const WorkspaceDescriptor(
      workspaceId: 'ws_main',
      title: 'main',
      cwd: '/workspace/demo',
      projectId: 'proj_1',
      projectName: 'Demo Repo',
      kind: 'directory',
      branch: 'main',
      pinned: true,
      updatedAt: 200,
    ),
    const WorkspaceDescriptor(
      workspaceId: 'ws_empty',
      title: 'feat/empty',
      cwd: '/worktrees/empty',
      projectId: 'proj_1',
      projectName: 'Demo Repo',
      kind: 'worktree',
      branch: 'feat/empty',
      updatedAt: 100,
    ),
  ];
  final List<ThreadSummary> _threads = [
    const ThreadSummary(
      threadId: 't_idle',
      title: 'Idle Tab',
      cwd: '/workspace/demo',
      activeSegmentId: 's1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 1,
      createdAt: 10,
      updatedAt: 500,
      projectId: 'proj_1',
      projectName: 'Demo Repo',
      workspaceId: 'ws_main',
      workspaceTitle: 'main',
      workspaceKind: 'directory',
      branch: 'main',
    ),
    const ThreadSummary(
      threadId: 't_perm',
      title: 'Needs Approval Tab',
      cwd: '/workspace/demo',
      activeSegmentId: 's2',
      activeEngineId: 'claude',
      status: 'waiting_permission',
      latestSeq: 2,
      createdAt: 10,
      updatedAt: 200,
      projectId: 'proj_1',
      projectName: 'Demo Repo',
      workspaceId: 'ws_main',
      workspaceTitle: 'main',
      workspaceKind: 'directory',
      branch: 'main',
    ),
  ];

  void emitWorkspaces(WorkspaceDirectorySnapshot snap) => _wsUpd.add(snap);
  void emitThreadUpdated(ThreadSummary thread) => _upd.add(thread);
  void removeThreadRemotely(String threadId) => _threads.removeWhere((t) => t.threadId == threadId);

  @override
  Stream<EventRecord> get events => _ev.stream;
  @override
  Stream<SyncBatch> get syncBatches => _sync.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _upd.stream;
  @override
  Stream<String> get threadDeletes => _del.stream;
  @override
  Stream<WorkspaceDirectorySnapshot> get workspaceUpdates => _wsUpd.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _st.stream;
  @override
  bool get isConnected => _connected;

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(daemonId: 'd_paseo', daemonName: 'Paseo Host', paired: true);
  }

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [EngineDescriptor(id: 'claude', name: 'Claude', isDefault: true)],
        defaultEngineId: 'claude',
      );

  @override
  Future<List<ThreadSummary>> listThreads() async => List.unmodifiable(_threads);

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async {
    final err = nextListWorkspacesError;
    if (err != null) {
      nextListWorkspacesError = null;
      throw err;
    }
    return WorkspaceDirectorySnapshot(
      supported: true,
      projects: List.unmodifiable(_projects),
      workspaces: List.unmodifiable(_workspaces),
    );
  }

  @override
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    final ws = workspaceId != null
        ? _workspaces.where((w) => w.workspaceId == workspaceId).firstOrNull
        : null;
    final created = ThreadSummary(
      threadId: 't_new_${_nextTab++}',
      title: title ?? 'New Tab',
      cwd: cwd,
      activeSegmentId: 'seg_new',
      activeEngineId: engineId ?? 'claude',
      status: 'idle',
      latestSeq: 0,
      createdAt: 600,
      updatedAt: 600,
      projectId: ws?.projectId,
      projectName: ws?.projectName,
      workspaceId: workspaceId,
      workspaceTitle: ws?.title,
      workspaceKind: ws?.kind,
      branch: ws?.branch,
    );
    _threads.add(created);
    return created;
  }

  @override
  Future<void> deleteThread(String threadId) async {
    _threads.removeWhere((t) => t.threadId == threadId);
  }

  @override
  Future<WorkspaceDescriptor> createWorkspace({
    required String kind,
    String? path,
    String? projectId,
    String? title,
    String? mode,
    String? branchName,
    String? baseBranch,
  }) async {
    final ws = WorkspaceDescriptor(
      workspaceId: 'ws_created_${_nextWs++}',
      title: title ?? branchName ?? 'Created WS',
      cwd: path ?? '/worktrees/created',
      projectId: projectId ?? 'proj_1',
      projectName: 'Demo Repo',
      kind: kind,
      branch: branchName,
      updatedAt: 700,
    );
    _workspaces.add(ws);
    return ws;
  }

  @override
  Future<WorkspaceDescriptor> renameWorkspace({
    required String workspaceId,
    required String title,
  }) async {
    final idx = _workspaces.indexWhere((w) => w.workspaceId == workspaceId);
    final updated = _workspaces[idx].copyWith(title: title);
    _workspaces[idx] = updated;
    return updated;
  }

  @override
  Future<void> archiveWorkspace(String workspaceId) async {
    _workspaces.removeWhere((w) => w.workspaceId == workspaceId);
    _threads.removeWhere((t) => t.workspaceId == workspaceId);
  }

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
    subscribeLog.add(threadId);
    if (failNextSubscribe) {
      failNextSubscribe = false;
      throw KiteonClientException('Subscribe timed out', code: 'TIMEOUT');
    }
    final t = _threads.firstWhere((x) => x.threadId == threadId);
    final batch = SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      events: const [],
      latestSeq: t.latestSeq,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    );
    _sync.add(batch);
    return batch;
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {}

  @override
  Future<void> dispose() async {
    _connected = false;
    await _ev.close();
    await _sync.close();
    await _upd.close();
    await _del.close();
    await _wsUpd.close();
    await _st.close();
    await super.dispose();
  }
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
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) {
    if (threadId == 't1') return t1Completer.future;
    return super.subscribeThread(threadId, afterSeq: afterSeq, syncEpoch: syncEpoch);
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
