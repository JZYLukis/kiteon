import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/local_cache.dart';
import 'package:kiteon_mobile/state/session_controller.dart';

class _CountingBlobStore extends InMemoryBlobStore {
  final Map<String, int> writeCounts = {};
  final List<String> deletedKeys = [];
  final Map<String, Completer<void>> readGates = {};

  @override
  Future<String?> read(String key) async {
    final gate = readGates[key];
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return super.read(key);
  }

  @override
  Future<void> write(String key, String content) async {
    writeCounts[key] = (writeCounts[key] ?? 0) + 1;
    await super.write(key, content);
  }

  @override
  Future<void> delete(String key) async {
    deletedKeys.add(key);
    await super.delete(key);
  }
}

class _IncrementalFakeClient extends KiteonClient {
  _IncrementalFakeClient(super.options);

  final _ev = StreamController<EventRecord>.broadcast();
  final _sync = StreamController<SyncBatch>.broadcast();
  final _upd = StreamController<ThreadSummary>.broadcast();
  final _del = StreamController<String>.broadcast();
  final _eng = StreamController<EngineCatalog>.broadcast();
  final _ws = StreamController<WorkspaceDirectorySnapshot>.broadcast();
  final _st = StreamController<KiteonConnectionState>.broadcast();

  bool _connected = false;
  DateTime? fakeLastInboundAt;
  Completer<List<ThreadSummary>>? listThreadsGate;
  Completer<int>? pingGate;
  Object? connectError;
  int historyFailuresRemaining = 0;

  final List<({String threadId, int afterSeq, String? syncEpoch})>
      subscribeCalls = [];
  final List<String> unsubscribeCalls = [];
  List<ThreadSummary> threads = const [];
  String serverSyncEpoch = 'paseo:inst1:ep1:0';
  final Map<String, List<EventRecord>> serverEventsByThread = {};

  void emitEvent(EventRecord ev) {
    if (!_ev.isClosed) _ev.add(ev);
  }

  void emitThreadDeleted(String threadId) {
    if (!_del.isClosed) _del.add(threadId);
  }

  @override
  bool get isConnected => _connected;
  @override
  DateTime? get lastInboundAt => fakeLastInboundAt;
  @override
  Stream<EventRecord> get events => _ev.stream;
  @override
  Stream<SyncBatch> get syncBatches => _sync.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _upd.stream;
  @override
  Stream<String> get threadDeletes => _del.stream;
  @override
  Stream<EngineCatalog> get engineUpdates => _eng.stream;
  @override
  Stream<WorkspaceDirectorySnapshot> get workspaceUpdates => _ws.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _st.stream;

  @override
  Future<ServerReadyInfo> connect() async {
    if (connectError != null) {
      throw connectError!;
    }
    _connected = true;
    fakeLastInboundAt = DateTime.now();
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_inc',
      daemonName: 'Incremental Host',
      paired: true,
    );
  }

  @override
  Future<int> ping() async {
    if (pingGate != null) {
      return pingGate!.future;
    }
    return DateTime.now().millisecondsSinceEpoch;
  }

  @override
  Future<List<ThreadSummary>> listThreads() async {
    if (listThreadsGate != null) {
      return listThreadsGate!.future;
    }
    return threads;
  }

  @override
  Future<EngineCatalog> listEngines() async =>
      const EngineCatalog(engines: [], defaultEngineId: 'agy');

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async =>
      const WorkspaceDirectorySnapshot(supported: false);

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    subscribeCalls
        .add((threadId: threadId, afterSeq: afterSeq, syncEpoch: syncEpoch));
    final summary = threads.firstWhere((t) => t.threadId == threadId);
    final all = serverEventsByThread[threadId] ?? const [];
    final fullReset =
        afterSeq > 0 && syncEpoch != null && syncEpoch != serverSyncEpoch;
    final effectiveAfter = fullReset ? 0 : afterSeq;
    final delta =
        all.where((e) => e.seq > effectiveAfter).toList(growable: false);
    final latestSeq = all.isEmpty ? summary.latestSeq : all.last.seq;
    final batch = SyncBatch(
      threadId: threadId,
      thread: summary.copyWith(latestSeq: latestSeq),
      segments: const [],
      events: delta,
      latestSeq: latestSeq,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
      syncEpoch: serverSyncEpoch,
      fullReset: fullReset,
    );
    final output = historyFailuresRemaining > 0
        ? batch.withHistoryError(
            'KiteonClientException(HISTORY_UNAVAILABLE: simulated)')
        : batch;
    if (historyFailuresRemaining > 0) historyFailuresRemaining -= 1;
    if (!_sync.isClosed) _sync.add(output);
    return output;
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {
    unsubscribeCalls.add(threadId);
  }

  @override
  Future<void> dispose() async {
    _connected = false;
    await _ev.close();
    await _sync.close();
    await _upd.close();
    await _del.close();
    await _eng.close();
    await _ws.close();
    await _st.close();
    await super.dispose();
  }
}

ThreadSummary _makeSummary(String id,
    {int updatedAt = 1000, int latestSeq = 2, String status = 'idle'}) {
  return ThreadSummary(
    threadId: id,
    title: 'Thread $id',
    cwd: '/workspace/app',
    activeSegmentId: 'seg_$id',
    activeEngineId: 'agy',
    status: status,
    latestSeq: latestSeq,
    createdAt: 100,
    updatedAt: updatedAt,
  );
}

void main() {
  test(
      'LocalCache v2 writes only dirty thread blobs, enforces 80-thread LRU eviction, and cleans up on remove',
      () async {
    final store = _CountingBlobStore();
    final cache = LocalCache(store, debounce: Duration.zero);
    await cache.init();

    const hostKey = 'host_v2_lru';
    final threads = <ThreadSummary>[];
    final timelines = <String, ThreadTimelineState>{};
    for (var i = 0; i < 85; i++) {
      final tid = 'thr_${i.toString().padLeft(3, '0')}';
      final summary = _makeSummary(tid, updatedAt: 1000 + i, latestSeq: 1);
      threads.add(summary);
      final tl = ThreadTimelineState(threadId: tid);
      tl.applySyncBatch(SyncBatch(
        threadId: tid,
        thread: summary,
        segments: const [],
        latestSeq: 1,
        pendingPermissions: const [],
        config: const SessionConfigSnapshot(),
        syncEpoch: 'paseo:i1:ep1:0',
        events: [
          EventRecord(
            seq: 1,
            ts: 1000 + i,
            threadId: tid,
            segmentId: 'seg_$tid',
            kind: 'user_message',
            payload: {'text': 'Hello $tid'},
          ),
        ],
      ));
      timelines[tid] = tl;
    }

    // Persist 85 threads -> LRU cap (80) evicts 5 oldest blobs
    await cache.saveNow(
        hostKey: hostKey, threads: threads, timelines: timelines);
    final loadedPreload =
        await cache.loadHostSnapshot(hostKey, maxPreloadTimelines: 3);
    expect(loadedPreload, isNotNull);
    expect(loadedPreload!.timelines.length, equals(3));

    final loadedAll = await cache.loadHostSnapshot(hostKey);
    expect(loadedAll, isNotNull);
    expect(loadedAll!.timelines.length, equals(80));
    expect(loadedAll.timelines.values.first.canResumeIncremental, isTrue);
    expect(
        loadedAll.timelines.values.first.syncEpoch, equals('paseo:i1:ep1:0'));

    // Dirty-only save of a single thread must NOT rewrite untouched thread blobs!
    final writesBefore = Map<String, int>.of(store.writeCounts);
    final targetTid = loadedAll.timelines.keys.first;
    final untouchedTid = loadedAll.timelines.keys.last;
    await cache.saveNow(
      hostKey: hostKey,
      threads: threads,
      timelines: timelines,
      dirtyThreadIds: {targetTid},
    );
    expect(store.writeCounts['swr_thr_${hostKey}_$targetTid'],
        equals((writesBefore['swr_thr_${hostKey}_$targetTid'] ?? 0) + 1));
    expect(store.writeCounts['swr_thr_${hostKey}_$untouchedTid'],
        equals(writesBefore['swr_thr_${hostKey}_$untouchedTid']));

    // removeThread deletes that thread's blob; removeHost cleans up remaining blobs + host index
    await cache.removeThread(hostKey, targetTid);
    expect(store.debugSnapshot.containsKey('swr_thr_${hostKey}_$targetTid'),
        isFalse);

    await cache.removeHost(hostKey);
    expect(store.debugSnapshot.keys.where((k) => k.contains(hostKey)), isEmpty);
    cache.dispose();
  });

  test(
      'truncated cold-boot cache is preview-only and forces a complete history reload',
      () async {
    final blob = _CountingBlobStore();
    final cache = LocalCache(blob, debounce: Duration.zero);
    await cache.init();
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_inc',
      daemonName: 'Incremental Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    final hostStore = HostStore(InMemoryKeyValueStore());
    await hostStore.saveHost(host);
    const threadId = 'thr_long';
    final summary = _makeSummary(threadId, latestSeq: 450);
    final allEvents = List<EventRecord>.generate(
      450,
      (i) => EventRecord(
        seq: i + 1,
        ts: 1000 + i,
        threadId: threadId,
        segmentId: 'seg_$threadId',
        kind: 'user_message',
        payload: {'text': 'message ${i + 1}'},
      ),
    );
    final timeline = ThreadTimelineState(threadId: threadId)
      ..applySyncBatch(SyncBatch(
        threadId: threadId,
        thread: summary,
        segments: const [],
        events: allEvents,
        latestSeq: 450,
        pendingPermissions: const [],
        config: const SessionConfigSnapshot(),
        syncEpoch: 'paseo:inst1:ep1:0',
      ));
    await cache.saveNow(
      hostKey: daemonPub,
      threads: [summary],
      timelines: {threadId: timeline},
    );

    final coldCache = LocalCache(blob, debounce: Duration.zero);
    late _IncrementalFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      localCache: coldCache,
      clientFactory: (opts) {
        fake = _IncrementalFakeClient(opts)
          ..threads = [summary]
          ..historyFailuresRemaining = 1
          ..serverEventsByThread[threadId] = allEvents;
        return fake;
      },
    );
    await ctrl.initialize(autoConnect: false);
    await ctrl.selectThread(threadId);
    expect(ctrl.activeTimeline?.entries.length, equals(400));
    expect(ctrl.activeTimeline?.canResumeIncremental, isFalse);

    expect(await ctrl.connectSavedHost(host), isTrue);
    expect(fake.subscribeCalls, hasLength(2));
    expect(fake.subscribeCalls.last.afterSeq, equals(0));
    expect(ctrl.lastError, isNull);
    expect(ctrl.activeTimeline?.entries.length, equals(450));
    expect(ctrl.activeTimeline?.entries.first.text, equals('message 1'));

    fake.historyFailuresRemaining = 2;
    await ctrl.selectThread(threadId);
    expect(fake.subscribeCalls, hasLength(4));
    expect(fake.unsubscribeCalls.where((id) => id == threadId), hasLength(1));
    expect(ctrl.lastError, contains('HISTORY_UNAVAILABLE'));
    expect(ctrl.activeTimeline?.entries.length, equals(450));

    ctrl.dispose();
    cache.dispose();
    coldCache.dispose();
  });

  test(
      'SessionController cold-boot lazy hydration resumes incrementally with (afterSeq, syncEpoch) and falls back cleanly on fullReset',
      () async {
    final blob = _CountingBlobStore();
    final cache = LocalCache(blob, debounce: Duration.zero);
    await cache.init();

    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_inc',
      daemonName: 'Incremental Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    final hostStore = HostStore(InMemoryKeyValueStore());
    await hostStore.saveHost(host);

    // Seed 5 cached threads (so thr_old is NOT in the top-3 cold preload and must lazy-load!)
    final threads = [
      _makeSummary('thr_new_1', updatedAt: 5000, latestSeq: 1),
      _makeSummary('thr_new_2', updatedAt: 4000, latestSeq: 1),
      _makeSummary('thr_new_3', updatedAt: 3000, latestSeq: 1),
      _makeSummary('thr_old', updatedAt: 1000, latestSeq: 10),
    ];
    final seedTimelines = <String, ThreadTimelineState>{};
    for (final t in threads) {
      final tl = ThreadTimelineState(threadId: t.threadId);
      tl.applySyncBatch(SyncBatch(
        threadId: t.threadId,
        thread: t,
        segments: const [],
        latestSeq: t.latestSeq,
        pendingPermissions: const [],
        config: const SessionConfigSnapshot(),
        syncEpoch: 'paseo:inst1:ep1:0',
        events: [
          EventRecord(
            seq: t.latestSeq,
            ts: t.updatedAt,
            threadId: t.threadId,
            segmentId: t.activeSegmentId,
            kind: 'user_message',
            payload: {'text': 'Cached message in ${t.threadId}'},
          ),
        ],
      ));
      seedTimelines[t.threadId] = tl;
    }
    await cache.saveNow(
        hostKey: daemonPub, threads: threads, timelines: seedTimelines);

    // 1. Cold boot a fresh SessionController (separate LocalCache instance reading from same blob store)
    final coldCache = LocalCache(blob, debounce: Duration.zero);
    late _IncrementalFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      localCache: coldCache,
      clientFactory: (opts) {
        fake = _IncrementalFakeClient(opts)
          ..threads = threads
          ..serverSyncEpoch = 'paseo:inst1:ep1:0'
          ..serverEventsByThread['thr_old'] = [
            const EventRecord(
              seq: 10,
              ts: 1000,
              threadId: 'thr_old',
              segmentId: 'seg_thr_old',
              kind: 'user_message',
              payload: {'text': 'Cached message in thr_old'},
            ),
            const EventRecord(
              seq: 11,
              ts: 1050,
              threadId: 'thr_old',
              segmentId: 'seg_thr_old',
              kind: 'message_chunk',
              payload: {'text': 'New delta reply while offline'},
            ),
          ];
        return fake;
      },
    );
    await ctrl.initialize(autoConnect: false);
    expect(ctrl.threads.length, equals(4));

    // Offline select of thr_old lazily loads its single disk blob and paints immediately!
    await ctrl.selectThread('thr_old');
    expect(ctrl.activeTimeline?.isCachedPreview, isTrue);
    expect(ctrl.activeTimeline?.canResumeIncremental, isTrue);
    expect(ctrl.activeTimeline?.entries.single.text,
        equals('Cached message in thr_old'));

    // Connect live -> sends (afterSeq: 10, syncEpoch: 'paseo:inst1:ep1:0') and merges ONLY seq 11 delta!
    expect(await ctrl.connectSavedHost(host), isTrue);
    expect(fake.subscribeCalls.last.threadId, equals('thr_old'));
    expect(fake.subscribeCalls.last.afterSeq, equals(10));
    expect(fake.subscribeCalls.last.syncEpoch, equals('paseo:inst1:ep1:0'));
    expect(ctrl.activeTimeline?.isCachedPreview, isFalse);
    expect(ctrl.activeTimeline?.lastSeq, equals(11));
    expect(ctrl.activeTimeline?.entries.length, equals(2));
    expect(ctrl.activeTimeline?.entries[0].text,
        equals('Cached message in thr_old'));
    expect(ctrl.activeTimeline?.entries[1].text,
        equals('New delta reply while offline'));

    // 2. Simulate daemon restart (new serverSyncEpoch) -> reconnect receives fullReset=true and replaces cleanly
    final ctrlRestartClient = SessionController(
      hostStore: hostStore,
      localCache: coldCache,
      clientFactory: (opts) {
        fake = _IncrementalFakeClient(opts)
          ..threads = threads
          ..serverSyncEpoch = 'paseo:inst2:ep1:0'
          ..serverEventsByThread['thr_old'] = [
            const EventRecord(
              seq: 1,
              ts: 2000,
              threadId: 'thr_old',
              segmentId: 'seg_thr_old',
              kind: 'user_message',
              payload: {'text': 'Rebuilt after daemon restart'},
            ),
          ];
        return fake;
      },
    );
    await ctrlRestartClient.initialize(autoConnect: false);
    await ctrlRestartClient.selectThread('thr_old');
    expect(await ctrlRestartClient.connectSavedHost(host), isTrue);
    expect(ctrlRestartClient.activeTimeline?.syncEpoch,
        equals('paseo:inst2:ep1:0'));
    expect(ctrlRestartClient.activeTimeline?.entries.length, equals(1));
    expect(ctrlRestartClient.activeTimeline?.entries.single.text,
        equals('Rebuilt after daemon restart'));

    ctrl.dispose();
    ctrlRestartClient.dispose();
    cache.dispose();
    coldCache.dispose();
  });

  test(
      'Handshake notifies connected before listThreads, rate-limit UNAUTHORIZED still auto-reconnects, and active inbound traffic suppresses false network-probe reconnect',
      () async {
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_inc',
      daemonName: 'Incremental Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    final hostStore = HostStore(InMemoryKeyValueStore());
    await hostStore.saveHost(host);

    // 1. Handshake notifies connected IMMEDIATELY even while listThreads() is still pending
    final threadsGate = Completer<List<ThreadSummary>>();
    late _IncrementalFakeClient fake1;
    var sawConnectedWhileBusy = false;
    final ctrl1 = SessionController(
      hostStore: hostStore,
      networkProbeTimeout: const Duration(milliseconds: 60),
      clientFactory: (opts) {
        fake1 = _IncrementalFakeClient(opts)..listThreadsGate = threadsGate;
        return fake1;
      },
    );
    ctrl1.addListener(() {
      if (ctrl1.isConnected && ctrl1.isBusy && !threadsGate.isCompleted) {
        sawConnectedWhileBusy = true;
      }
    });
    await ctrl1.initialize(autoConnect: false);
    final connFuture = ctrl1.connectSavedHost(host);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(sawConnectedWhileBusy, isTrue,
        reason:
            'UI must receive connected notification right after E2EE handshake completes');

    threadsGate.complete(const []);
    expect(await connFuture, isTrue);

    // 2. handleNetworkChanged() must NOT disruptively reconnect if inbound frames arrived during slow ping probe
    var clientCreates = 0;
    final slowPingGate = Completer<int>();
    fake1.pingGate = slowPingGate;
    final probeFuture = ctrl1.handleNetworkChanged();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // Simulate a large frame arriving on the socket while ping() is queued behind decryption
    fake1.fakeLastInboundAt = DateTime.now();
    await probeFuture;
    expect(ctrl1.isConnected, isTrue);
    expect(clientCreates, equals(0));
    ctrl1.dispose();

    // 3. Rate-limit UNAUTHORIZED must NOT halt auto-reconnect, whereas real UNAUTHORIZED MUST halt it
    final ctrlRate = SessionController(
      hostStore: hostStore,
      autoReconnectDelays: const [Duration(seconds: 10)],
      clientFactory: (opts) {
        clientCreates += 1;
        return _IncrementalFakeClient(opts)
          ..connectError = KiteonClientException(
            'Too many concurrent or frequent handshakes',
            code: 'UNAUTHORIZED',
          );
      },
    );
    await ctrlRate.initialize(autoConnect: false);
    // Simulate already-connected host experiencing a transient rate-limit during reconnect
    final okRate = await ctrlRate.connectSavedHost(host);
    expect(okRate, isFalse);
    // Re-enable auto-reconnect via reconnectAndSync path (or check that _haltedByAuthError was NOT set!)
    expect(ctrlRate.canResumeReconnect, isTrue,
        reason:
            'Transient handshake rate limit must NOT permanently halt reconnection');
    ctrlRate.dispose();

    final ctrlAuth = SessionController(
      hostStore: hostStore,
      autoReconnectDelays: const [Duration(seconds: 10)],
      clientFactory: (opts) => _IncrementalFakeClient(opts)
        ..connectError = KiteonClientException(
          'Client identity revoked',
          code: 'UNAUTHORIZED',
        ),
    );
    await ctrlAuth.initialize(autoConnect: false);
    expect(await ctrlAuth.connectSavedHost(host), isFalse);
    expect(ctrlAuth.canResumeReconnect, isFalse,
        reason: 'Genuine UNAUTHORIZED must still halt auto-reconnect');
    ctrlAuth.dispose();
  });

  test(
      'Audit review regressions (P1-1, P2-3, P2-4, P2-7, P3-5): rapid disk-cached tab switch unsubscribes A, mid-read delete never resurrects, trailing event never clobbers disk cache, removeThread scrubs pending save, and 0-delta reselect skips disk rewrite',
      () async {
    final blob = _CountingBlobStore();
    final seedCache = LocalCache(blob, debounce: Duration.zero);
    await seedCache.init();

    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_reg',
      daemonName: 'Reg Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    final hostStore = HostStore(InMemoryKeyValueStore());
    await hostStore.saveHost(host);

    // Seed 5 threads: thr_1..thr_3 preloaded on cold boot; thr_disk_b & thr_evict only on disk!
    final threads = [
      _makeSummary('thr_a', updatedAt: 5000, latestSeq: 2),
      _makeSummary('thr_c', updatedAt: 4000, latestSeq: 2),
      _makeSummary('thr_top3', updatedAt: 3000, latestSeq: 2),
      _makeSummary('thr_disk_b', updatedAt: 2000, latestSeq: 2),
      _makeSummary('thr_evict', updatedAt: 1000, latestSeq: 5),
    ];
    final seedTimelines = <String, ThreadTimelineState>{};
    for (final t in threads) {
      final tl = ThreadTimelineState(threadId: t.threadId);
      tl.applySyncBatch(SyncBatch(
        threadId: t.threadId,
        thread: t,
        segments: const [],
        latestSeq: t.latestSeq,
        pendingPermissions: const [],
        config: const SessionConfigSnapshot(),
        syncEpoch: 'paseo:inst1:ep1:0',
        events: [
          EventRecord(
            seq: 1,
            ts: t.updatedAt - 10,
            threadId: t.threadId,
            segmentId: t.activeSegmentId,
            kind: 'user_message',
            payload: {'text': 'History 1 for ${t.threadId}'},
          ),
          EventRecord(
            seq: t.latestSeq,
            ts: t.updatedAt,
            threadId: t.threadId,
            segmentId: t.activeSegmentId,
            kind: 'message_chunk',
            payload: {'text': 'History 2 for ${t.threadId}'},
          ),
        ],
      ));
      seedTimelines[t.threadId] = tl;
    }
    await seedCache.saveNow(
        hostKey: daemonPub, threads: threads, timelines: seedTimelines);

    // P2-7: removeThread scrubs pending full-sweep scheduleSave so flush does not recreate deleted blob
    final debounceCache =
        LocalCache(blob, debounce: const Duration(milliseconds: 20));
    debounceCache.scheduleSave(
      hostKey: 'host_p27',
      threads: [_makeSummary('thr_del', updatedAt: 100, latestSeq: 1)],
      timelines: {'thr_del': seedTimelines['thr_a']!},
    );
    await debounceCache.removeThread('host_p27', 'thr_del');
    await debounceCache.flushAll();
    expect(blob.debugSnapshot.containsKey('swr_thr_host_p27_thr_del'), isFalse);
    debounceCache.dispose();

    // Connect fresh controller with coldCache
    final coldCache = LocalCache(blob, debounce: Duration.zero);
    late _IncrementalFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      localCache: coldCache,
      clientFactory: (opts) {
        fake = _IncrementalFakeClient(opts)
          ..threads = threads
          ..serverSyncEpoch = 'paseo:inst1:ep1:0';
        for (final t in threads) {
          fake.serverEventsByThread[t.threadId] = [
            EventRecord(
              seq: 1,
              ts: t.updatedAt - 10,
              threadId: t.threadId,
              segmentId: t.activeSegmentId,
              kind: 'user_message',
              payload: {'text': 'History 1 for ${t.threadId}'},
            ),
            EventRecord(
              seq: t.latestSeq,
              ts: t.updatedAt,
              threadId: t.threadId,
              segmentId: t.activeSegmentId,
              kind: 'message_chunk',
              payload: {'text': 'History 2 for ${t.threadId}'},
            ),
          ];
        }
        return fake;
      },
    );
    await ctrl.initialize(autoConnect: false);
    expect(await ctrl.connectSavedHost(host), isTrue);

    // P1-1: Select A, then rapidly switch to disk-cached B (slow disk read) -> C before B finishes
    await ctrl.selectThread('thr_a');
    final bReadGate = Completer<void>();
    blob.readGates['swr_thr_${daemonPub}_thr_disk_b'] = bReadGate;
    final selBFuture = ctrl.selectThread('thr_disk_b');
    await Future<void>.delayed(Duration.zero);
    // Before B's disk read resolves, user switches to C -> A MUST already have been unsubscribed!
    expect(fake.unsubscribeCalls, contains('thr_a'),
        reason:
            'Switching from A to disk-cached B must unsubscribe A synchronously before disk I/O');
    await ctrl.selectThread('thr_c');
    bReadGate.complete();
    await selBFuture;

    // P3-5: Re-selecting already-synced live thread with 0 new events must NOT rewrite its disk blob!
    await coldCache.flushAll();
    final writesBeforeReselect =
        blob.writeCounts['swr_thr_${daemonPub}_thr_c'] ?? 0;
    await ctrl.selectThread('thr_c');
    await coldCache.flushAll();
    expect(blob.writeCounts['swr_thr_${daemonPub}_thr_c'] ?? 0,
        equals(writesBeforeReselect),
        reason:
            'Zero-delta reselect of already-cached live thread must skip redundant disk rewrite');

    // P2-4: Late trailing event for an unsubscribed disk-cached thread (not in RAM) must NOT overwrite its 2-entry disk blob!
    fake.emitEvent(const EventRecord(
      seq: 99,
      ts: 9999,
      threadId: 'thr_evict',
      segmentId: 'seg_thr_evict',
      kind: 'message_chunk',
      payload: {'text': 'Trailing orphan frame'},
    ));
    await Future<void>.delayed(Duration.zero);
    await coldCache.flushAll();
    final stillIntact =
        await coldCache.loadThreadTimeline(daemonPub, 'thr_evict');
    expect(stillIntact, isNotNull);
    expect(stillIntact!.entries.length, equals(2),
        reason:
            'Late trailing event on unsubscribed thread must not clobber full disk cache');
    expect(stillIntact.entries.first.text, equals('History 1 for thr_evict'));

    // P2-3: Deleting thread B while its async disk read is in flight must NOT resurrect B in timelines!
    final bDeleteGate = Completer<void>();
    blob.readGates['swr_thr_${daemonPub}_thr_disk_b'] = bDeleteGate;
    final selDelFuture = ctrl.selectThread('thr_disk_b');
    await Future<void>.delayed(Duration.zero);
    fake.emitThreadDeleted('thr_disk_b');
    await Future<void>.delayed(Duration.zero);
    bDeleteGate.complete();
    await selDelFuture;
    expect(ctrl.selectedThreadId, isNot(equals('thr_disk_b')));
    expect(ctrl.threads.any((t) => t.threadId == 'thr_disk_b'), isFalse);

    ctrl.dispose();
    seedCache.dispose();
    coldCache.dispose();
  });
}
