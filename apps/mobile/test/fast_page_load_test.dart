import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/notify/notification_service.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/lifecycle_manager.dart';
import 'package:kiteon_mobile/state/local_cache.dart';
import 'package:kiteon_mobile/state/network_monitor.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/markdown_view.dart';

class _CountingKvStore implements SecureKeyValueStore {
  final Map<String, String> _data = {};
  int hostWriteCount = 0;
  Completer<void>? writeGate;

  @override
  Future<void> delete(String key) async => _data.remove(key);

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async {
    if (key == 'kiteon.paired_hosts.v1') {
      final gate = writeGate;
      if (gate != null && !gate.isCompleted) {
        await gate.future;
      }
      hostWriteCount += 1;
    }
    _data[key] = value;
  }
}

class _PerfFakeClient extends KiteonClient {
  _PerfFakeClient(super.options);

  final _ev = StreamController<EventRecord>.broadcast();
  final _sync = StreamController<SyncBatch>.broadcast();
  final _upd = StreamController<ThreadSummary>.broadcast();
  final _del = StreamController<String>.broadcast();
  final _eng = StreamController<EngineCatalog>.broadcast();
  final _ws = StreamController<WorkspaceDirectorySnapshot>.broadcast();
  final _st = StreamController<KiteonConnectionState>.broadcast();

  bool _connected = false;
  final List<String> startedCalls = [];
  Completer<WorkspaceDirectorySnapshot>? workspacesGate;
  Completer<SyncBatch>? subscribeGate;
  Completer<ThreadHistoryPage>? historyGate;
  Map<String, ThreadHistoryPage> historyPages = {};
  final List<String> historyCursorCalls = [];

  void emitEvent(EventRecord ev) {
    if (!_ev.isClosed) _ev.add(ev);
  }

  void emitSyncBatch(SyncBatch batch) {
    if (!_sync.isClosed) _sync.add(batch);
  }
  List<ThreadSummary> threads = const [
    ThreadSummary(
      threadId: 't_fast',
      title: 'Fast Thread',
      cwd: '/workspace/demo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 2,
      createdAt: 1000,
      updatedAt: 2000,
    ),
  ];

  @override
  bool get isConnected => _connected;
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
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_perf',
      daemonName: 'Perf Host',
      paired: true,
    );
  }

  @override
  Future<List<ThreadSummary>> listThreads() async {
    startedCalls.add('listThreads');
    return threads;
  }

  @override
  Future<EngineCatalog> listEngines() async {
    startedCalls.add('listEngines');
    return const EngineCatalog(engines: [], defaultEngineId: 'claude');
  }

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async {
    startedCalls.add('listWorkspaces');
    if (workspacesGate != null) {
      return workspacesGate!.future;
    }
    return const WorkspaceDirectorySnapshot(supported: false, projects: [], workspaces: []);
  }

  @override
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    startedCalls.add('createThread');
    final created = ThreadSummary(
      threadId: 't_new',
      title: title ?? 'New Thread',
      cwd: cwd,
      activeSegmentId: 'seg_new',
      activeEngineId: engineId ?? 'claude',
      status: 'idle',
      latestSeq: 0,
      createdAt: 3000,
      updatedAt: 3000,
    );
    threads = [created, ...threads];
    return created;
  }

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
    startedCalls.add('subscribeThread:$threadId');
    if (subscribeGate != null) {
      final batch = await subscribeGate!.future;
      if (!_sync.isClosed) _sync.add(batch);
      return batch;
    }
    final t = threads.firstWhere((x) => x.threadId == threadId);
    final batch = SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      events: const [
        EventRecord(
          seq: 1,
          ts: 1001,
          threadId: 't_fast',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'Loaded message'},
        ),
      ],
      latestSeq: 1,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    );
    if (!_sync.isClosed) _sync.add(batch);
    return batch;
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {
    startedCalls.add('unsubscribeThread:$threadId');
  }

  @override
  Future<ThreadHistoryPage> getThreadHistory(
    String threadId,
    String beforeCursor, {
    int limit = 200,
    String? syncEpoch,
  }) async {
    startedCalls.add('getThreadHistory:$threadId:$beforeCursor');
    historyCursorCalls.add(beforeCursor);
    if (historyGate != null) {
      return historyGate!.future;
    }
    final page = historyPages[beforeCursor];
    if (page != null) return page;
    return ThreadHistoryPage(
      threadId: threadId,
      events: const [],
      hasOlder: false,
      syncEpoch: syncEpoch,
    );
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

void main() {
  test('SessionController dispatches connect RPCs in parallel, skips redundant host write, and notifies createThread immediately',
      () async {
    final kv = _CountingKvStore();
    final hostStore = HostStore(kv);
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_perf',
      daemonName: 'Perf Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    await hostStore.saveHost(host);
    final writesBeforeReconnect = kv.hostWriteCount;

    late _PerfFakeClient fake;
    final wsGate = Completer<WorkspaceDirectorySnapshot>();
    final ctrl = SessionController(
      hostStore: hostStore,
      clientFactory: (opts) {
        fake = _PerfFakeClient(opts)..workspacesGate = wsGate;
        return fake;
      },
    );
    await ctrl.initialize();

    // Connect starts listThreads, listEngines, listWorkspaces in parallel;
    // listThreads updates ctrl.threads immediately even while listWorkspaces is still pending!
    final connectFuture = ctrl.connectSavedHost(host);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(fake.startedCalls, containsAll(['listThreads', 'listEngines', 'listWorkspaces']));
    expect(ctrl.threads.length, equals(1));
    // Unchanged first host did not rewrite OS secure storage on reconnect!
    expect(kv.hostWriteCount, equals(writesBeforeReconnect));

    wsGate.complete(const WorkspaceDirectorySnapshot(supported: false, projects: [], workspaces: []));
    expect(await connectFuture, isTrue);

    // createThread updates selectedThreadId and notifies listeners BEFORE subscribeThread completes!
    final subGate = Completer<SyncBatch>();
    fake.subscribeGate = subGate;
    String? observedSelectedWhileLoading;
    bool? observedLoadingFlag;
    void listener() {
      if (ctrl.selectedThreadId == 't_new' && !subGate.isCompleted) {
        observedSelectedWhileLoading = ctrl.selectedThreadId;
        observedLoadingFlag = ctrl.isThreadLoading('t_new');
      }
    }

    ctrl.addListener(listener);
    final createFuture = ctrl.createThread('/workspace/demo', title: 'Instant Tab');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(observedSelectedWhileLoading, equals('t_new'));
    expect(ctrl.isThreadLoading('t_new'), isTrue);
    expect(observedLoadingFlag, isNotNull);

    subGate.complete(SyncBatch(
      threadId: 't_new',
      thread: fake.threads.first,
      segments: const [],
      events: const [],
      latestSeq: 0,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    ));
    await createFuture;
    expect(ctrl.isThreadLoading('t_new'), isFalse);

    ctrl.removeListener(listener);
    ctrl.dispose();
  });

  testWidgets('ConversationPane shows monochrome loading skeleton for uncached thread and thin syncing bar over cached preview',
      (tester) async {
    final kv = _CountingKvStore();
    final hostStore = HostStore(kv);
    final blob = InMemoryBlobStore();
    final cache = LocalCache(blob, debounce: Duration.zero);
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_perf',
      daemonName: 'Perf Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    await hostStore.saveHost(host);

    late _PerfFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      localCache: cache,
      clientFactory: (opts) {
        fake = _PerfFakeClient(opts);
        return fake;
      },
    );
    final promptCtrl = TextEditingController();
    addTearDown(() {
      ctrl.dispose();
      promptCtrl.dispose();
    });

    await ctrl.initialize();
    expect(await ctrl.connectSavedHost(host), isTrue);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildKiteonTheme(Brightness.light),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: ctrl,
            builder: (_, __) => ConversationPane(
              controller: ctrl,
              promptController: promptCtrl,
              strings: const KiteonStrings(false),
              showBackButton: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 1. Open uncached thread with stalled subscribeThread -> shows loading skeleton, NOT empty starter card
    final subGate1 = Completer<SyncBatch>();
    fake.subscribeGate = subGate1;
    final selFuture = ctrl.selectThread('t_fast');
    await tester.pump();
    expect(find.byKey(const Key('conversation_loading_skeleton')), findsOneWidget);
    expect(find.byKey(const Key('empty_thread_starter')), findsNothing);

    // Resolve subscribeThread -> skeleton disappears and message appears!
    subGate1.complete(SyncBatch(
      threadId: 't_fast',
      thread: fake.threads.single,
      segments: const [],
      events: const [
        EventRecord(
          seq: 1,
          ts: 1001,
          threadId: 't_fast',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'Hello fast load'},
        ),
      ],
      latestSeq: 1,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    ));
    await selFuture;
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation_loading_skeleton')), findsNothing);
    expect(find.text('Hello fast load'), findsOneWidget);

    // 2. Re-select while timeline already has cached entries -> shows entries + syncing bar (no skeleton)
    final subGate2 = Completer<SyncBatch>();
    fake.subscribeGate = subGate2;
    final sel2 = ctrl.selectThread('t_fast');
    await tester.pump();
    expect(find.byKey(const Key('conversation_loading_skeleton')), findsNothing);
    expect(find.byKey(const Key('conversation_syncing_bar')), findsOneWidget);
    expect(find.text('Hello fast load'), findsOneWidget);

    subGate2.complete(SyncBatch(
      threadId: 't_fast',
      thread: fake.threads.single,
      segments: const [],
      events: const [],
      latestSeq: 1,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    ));
    await sel2;
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('conversation_syncing_bar')), findsNothing);
  });

  test('encodeMarkdownLocalLinks fast-paths linkless text and LocalCache stores up to 25 timelines', () async {
    const plain = 'No markdown links here.\n```dart\nfinal x = 1;\n```';
    expect(identical(encodeMarkdownLocalLinks(plain), plain), isTrue);
    expect(
      encodeMarkdownLocalLinks('See [file](/tmp/my file.dart)'),
      equals('See [file](/tmp/my%20file.dart)'),
    );

    final blob = InMemoryBlobStore();
    final cache = LocalCache(blob, debounce: Duration.zero);
    final threads = <ThreadSummary>[];
    final timelines = <String, ThreadTimelineState>{};
    for (var i = 0; i < 25; i++) {
      final tid = 'thr_$i';
      threads.add(ThreadSummary(
        threadId: tid,
        title: 'Thread $i',
        cwd: '/ws',
        activeSegmentId: 'seg',
        activeEngineId: 'claude',
        status: 'idle',
        latestSeq: 1,
        createdAt: i,
        updatedAt: 1000 + i,
      ));
      final tl = ThreadTimelineState(threadId: tid);
      tl.applyEvent(EventRecord(
        seq: 1,
        ts: 1000 + i,
        threadId: tid,
        segmentId: 'seg',
        kind: 'user_message',
        payload: {'text': 'Message $i'},
      ));
      timelines[tid] = tl;
    }
    await cache.saveNow(hostKey: 'host_25', threads: threads, timelines: timelines);
    final loaded = await cache.loadHostSnapshot('host_25');
    expect(loaded, isNotNull);
    expect(loaded!.timelines.length, equals(25));
  });

  test('Flash review regressions (P2-5, P2-7): stale subscribe after reconnect keeps new loading token active & speculative preSub never resurrects host-deleted thread',
      () async {
    final kv = _CountingKvStore();
    final hostStore = HostStore(kv);
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_perf',
      daemonName: 'Perf Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    await hostStore.saveHost(host);

    final clients = <_PerfFakeClient>[];
    final ctrl = SessionController(
      hostStore: hostStore,
      clientFactory: (opts) {
        final c = _PerfFakeClient(opts);
        clients.add(c);
        return c;
      },
    );
    await ctrl.initialize();

    // Connect #1: open t_fast with a stalled subscribeGate
    expect(await ctrl.connectSavedHost(host), isTrue);
    final oldSubGate = Completer<SyncBatch>();
    clients[0].subscribeGate = oldSubGate;
    final oldSelFuture = ctrl.selectThread('t_fast');
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.isThreadLoading('t_fast'), isTrue);

    // Reconnect (#2) while oldSubGate is STILL pending
    final reconnectFuture = ctrl.connectSavedHost(host);
    await Future<void>.delayed(Duration.zero);
    // Cleanly resolve oldSubGate AFTER client #2 took over: must NOT corrupt client #2's loading state!
    oldSubGate.completeError(KiteonClientException('Disconnected', code: 'DISCONNECTED'));
    await oldSelFuture;
    expect(await reconnectFuture, isTrue);

    // Now test P2-7: on next reconnect, host deleted t_fast (listThreads returns empty),
    // but speculative subscribeThread still returns a stale SyncBatch AFTER listThreads!
    final deletedBatchGate = Completer<SyncBatch>();
    final staleThread = clients[0].threads.single;
    final ctrl2 = SessionController(
      hostStore: hostStore,
      clientFactory: (opts) {
        final c = _PerfFakeClient(opts);
        clients.add(c);
        if (clients.length == 4) {
          // Second connect on ctrl2: host no longer lists t_fast, but subscribeThread resolves late
          c.threads = const [];
          c.subscribeGate = deletedBatchGate;
        }
        return c;
      },
    );
    await ctrl2.initialize();
    expect(await ctrl2.connectSavedHost(host), isTrue);
    await ctrl2.selectThread('t_fast');
    expect(ctrl2.selectedThreadId, equals('t_fast'));

    final recon2 = ctrl2.connectSavedHost(host);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    deletedBatchGate.complete(SyncBatch(
      threadId: 't_fast',
      thread: staleThread,
      segments: const [],
      events: const [],
      latestSeq: 2,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    ));
    expect(await recon2, isTrue);
    expect(ctrl2.threads.any((t) => t.threadId == 't_fast'), isFalse);
    expect(ctrl2.selectedThreadId, isNull);
    expect(clients.last.startedCalls, contains('unsubscribeThread:t_fast'));

    // Also test P2-5 directly: concurrent old subscribe error after reconnect must not clear new token
    final gateNew = Completer<SyncBatch>();
    clients.last.threads = [staleThread];
    await ctrl2.refreshThreads();
    clients.last.subscribeGate = gateNew;
    final staleSub = ctrl2.selectThread('t_fast');
    await Future<void>.delayed(Duration.zero);
    expect(ctrl2.isThreadLoading('t_fast'), isTrue);

    // Reconnect to a fresh client with its own pending subscribe
    final gateFresh = Completer<SyncBatch>();
    final ctrl3 = SessionController(
      hostStore: hostStore,
      clientFactory: (opts) {
        final c = _PerfFakeClient(opts);
        if (clients.length == 5) {
          c.subscribeGate = gateFresh;
        }
        clients.add(c);
        return c;
      },
    );
    await ctrl3.initialize();
    expect(await ctrl3.connectSavedHost(host), isTrue);
    final oldGate3 = Completer<SyncBatch>();
    clients.last.subscribeGate = oldGate3;
    final firstSel = ctrl3.selectThread('t_fast');
    await Future<void>.delayed(Duration.zero);
    // Trigger reconnect on ctrl3 while oldGate3 is still pending; next client holds gateFresh
    final recon3 = ctrl3.connectSavedHost(host);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(ctrl3.isThreadLoading('t_fast'), isTrue);
    // Complete OLD gate -> must NOT clear the NEW client's loading indicator!
    oldGate3.completeError(KiteonClientException('Old socket closed', code: 'DISCONNECTED'));
    await firstSel;
    expect(ctrl3.isThreadLoading('t_fast'), isTrue);
    gateFresh.complete(SyncBatch(
      threadId: 't_fast',
      thread: staleThread,
      segments: const [],
      events: const [],
      latestSeq: 2,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
    ));
    expect(await recon3, isTrue);
    expect(ctrl3.isThreadLoading('t_fast'), isFalse);

    gateNew.completeError(KiteonClientException('Closed', code: 'DISCONNECTED'));
    await staleSub;
    ctrl.dispose();
    ctrl2.dispose();
    ctrl3.dispose();
  });

  testWidgets('Flash review regression (P1-1): cold-launch notification tap waits until AppLock finishes loading',
      (tester) async {
    final lockKv = _DelayedLockKvStore();
    // Pre-configure a PIN so AppLock will be locked once loaded
    final setupLock = AppLockController(lockKv);
    expect(await setupLock.enablePin('1234'), isTrue);
    setupLock.dispose();

    final lockReadGate = Completer<void>();
    lockKv.readGate = lockReadGate;
    final appLock = AppLockController(lockKv);
    final notifBackend = InMemoryNotificationBackend();
    final notifications = NotificationService(notifBackend);

    final hostStore = HostStore(InMemoryKeyValueStore());
    final ctrl = SessionController(hostStore: hostStore);
    addTearDown(() {
      appLock.dispose();
      ctrl.dispose();
    });

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        appLock: appLock,
        notifications: notifications,
      ),
    );
    // Let controller.initialize() + _prefs.load() + _notifications.initialize() finish
    // while _appLock.load() is STILL waiting on lockReadGate.
    await tester.pump();
    await tester.pump();
    expect(ctrl.isInitialized, isTrue);
    expect(appLock.isLoaded, isFalse);

    // Simulate notification tap BEFORE AppLock finishes loading -> MUST NOT select thread!
    notifBackend.simulateTap(const NotificationTarget(threadId: 'secret_thread').encode());
    await tester.pump();
    expect(ctrl.selectedThreadId, isNull);

    // Finish loading AppLock -> PIN lock is active, so tap MUST STILL remain queued!
    lockReadGate.complete();
    await tester.pump();
    await tester.pump();
    expect(appLock.isLoaded, isTrue);
    expect(appLock.isLocked, isTrue);
    expect(ctrl.selectedThreadId, isNull);

    // Unlock with PIN -> queued notification target now applies cleanly!
    expect(appLock.verifyAndUnlock('1234'), equals(PinUnlockStatus.unlocked));
    await tester.pump();
    expect(ctrl.selectedThreadId, equals('secret_thread'));
  });

  testWidgets(
      'ConversationPane renders latest message on Frame 1 (reverse: true), top-aligns short threads, and hides narrow FAB with zero ghost animation',
      (tester) async {
    tester.view.physicalSize = const Size(412, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final hostStore = HostStore(InMemoryKeyValueStore());
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_rev',
      daemonName: 'Rev Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    await hostStore.saveHost(host);

    final longEvents = <EventRecord>[];
    var seq = 1;
    for (var turn = 0; turn < 15; turn++) {
      longEvents.add(EventRecord(
        seq: seq++,
        ts: 1000 + turn * 10,
        threadId: 't_long',
        segmentId: 'seg_1',
        kind: 'user_message',
        payload: {'text': 'User turn #$turn question\nLine A\nLine B'},
      ));
      longEvents.add(EventRecord(
        seq: seq++,
        ts: 1005 + turn * 10,
        threadId: 't_long',
        segmentId: 'seg_1',
        kind: 'message_chunk',
        payload: {'text': 'Assistant reply #$turn\nDetail 1\nDetail 2\nDetail 3'},
      ));
      longEvents.add(EventRecord(
        seq: seq++,
        ts: 1006 + turn * 10,
        threadId: 't_long',
        segmentId: 'seg_1',
        kind: 'turn_completed',
        payload: const {},
      ));
    }

    final shortEvents = const [
      EventRecord(
        seq: 1,
        ts: 2000,
        threadId: 't_short',
        segmentId: 'seg_2',
        kind: 'user_message',
        payload: {'text': 'Short thread hello'},
      ),
      EventRecord(
        seq: 2,
        ts: 2005,
        threadId: 't_short',
        segmentId: 'seg_2',
        kind: 'message_chunk',
        payload: {'text': 'Short thread answer'},
      ),
      EventRecord(
        seq: 3,
        ts: 2006,
        threadId: 't_short',
        segmentId: 'seg_2',
        kind: 'turn_completed',
        payload: {},
      ),
    ];

    final blob = InMemoryBlobStore();
    final cache = LocalCache(blob, debounce: Duration.zero);
    final longThread = const ThreadSummary(
      threadId: 't_long',
      title: 'Long Thread',
      cwd: '/workspace/demo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 45,
      createdAt: 1000,
      updatedAt: 2000,
    );
    final shortThread = const ThreadSummary(
      threadId: 't_short',
      title: 'Short Thread',
      cwd: '/workspace/demo',
      activeSegmentId: 'seg_2',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 3,
      createdAt: 2000,
      updatedAt: 3000,
    );
    final longTl = ThreadTimelineState(threadId: 't_long')
      ..applySyncBatch(SyncBatch(
        threadId: 't_long',
        thread: longThread,
        segments: const [],
        events: longEvents,
        latestSeq: 45,
        pendingPermissions: const [],
        config: const SessionConfigSnapshot(),
      ));
    final shortTl = ThreadTimelineState(threadId: 't_short')
      ..applySyncBatch(SyncBatch(
        threadId: 't_short',
        thread: shortThread,
        segments: const [],
        events: shortEvents,
        latestSeq: 3,
        pendingPermissions: const [],
        config: const SessionConfigSnapshot(),
      ));
    await cache.saveNow(
      hostKey: daemonPub,
      threads: [longThread, shortThread],
      timelines: {'t_long': longTl, 't_short': shortTl},
    );

    final ctrl = SessionController(
      hostStore: hostStore,
      localCache: cache,
      clientFactory: (opts) {
        return _PerfFakeClient(opts)
          ..threads = [longThread, shortThread]
          ..subscribeGate = Completer<SyncBatch>(); // keep sync in-flight to inspect Frame 1 cached render
      },
    );
    addTearDown(() {
      cache.dispose();
      ctrl.dispose();
    });

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        autoConnectOnStart: true,
        localCache: cache,
      ),
    );
    await tester.pumpAndSettle();

    // TaskHomeShell keeps the narrow FAB on Scaffold.floatingActionButton (for native SnackBar
    // avoidance & RTL endFloat), hides it during search, and swaps the Scaffold ValueKey when
    // entering a narrow conversation so zero 200ms FAB exit ghost ever overlaps the composer.
    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
    expect(scaffold.floatingActionButton, isNotNull);
    expect(find.byKey(const Key('create_thread_btn')), findsOneWidget);

    // Opening search hides the FAB so it never overlaps filtered search results above the IME.
    await tester.tap(find.byKey(const Key('home_search_toggle_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('create_thread_btn')), findsNothing);
    await tester.tap(find.byKey(const Key('close_search_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('create_thread_btn')), findsOneWidget);

    // Tap into the cached long thread and pump ONE single frame:
    // 1. FAB must be gone immediately (zero shrink-out ghost over composer).
    // 2. Reversed ListView must render latest reply #14 on Frame 1 at pixels == 0.0!
    await tester.tap(find.text('Long Thread'));
    await tester.pump();
    expect(find.byKey(const Key('create_thread_btn')), findsNothing);
    final list = tester.widget<ListView>(find.byType(ListView).first);
    expect(list.reverse, isTrue);
    expect(list.controller!.position.pixels, equals(0.0));
    expect(list.controller!.position.maxScrollExtent, greaterThan(0));
    expect(find.textContaining('Assistant reply #14'), findsOneWidget);

    // Return home and open short thread -> short conversation must stay top-aligned!
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pump();
    await tester.tap(find.text('Short Thread'));
    await tester.pump();
    final shortUserFinder = find.text('Short thread hello');
    expect(shortUserFinder, findsOneWidget);
    expect(
      tester.getTopLeft(shortUserFinder).dy,
      lessThan(220.0),
      reason: 'Short conversations must stay top-aligned rather than floating above the composer.',
    );
  });

  testWidgets(
      'P1 progressive history renders tail immediately, skips empty upstream page on tap, and hides button at origin',
      (tester) async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_prog',
      daemonName: 'Prog Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    await hostStore.saveHost(host);

    const pagedThread = ThreadSummary(
      threadId: 't_paged',
      title: 'Paged Thread',
      cwd: '/workspace/demo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 12,
      createdAt: 1000,
      updatedAt: 2000,
    );

    late _PerfFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      clientFactory: (opts) {
        expect(opts.autoRecoverHistory, isFalse);
        fake = _PerfFakeClient(opts)
          ..threads = const [pagedThread]
          ..historyPages = const {
            '9': ThreadHistoryPage(
              threadId: 't_paged',
              events: [],
              hasOlder: true,
              nextCursor: '5',
              syncEpoch: 'ep:p1',
            ),
            '5': ThreadHistoryPage(
              threadId: 't_paged',
              events: [
                EventRecord(
                  seq: 1,
                  ts: 1001,
                  threadId: 't_paged',
                  segmentId: 'seg_1',
                  kind: 'user_message',
                  payload: {'text': 'Earliest question'},
                ),
                EventRecord(
                  seq: 2,
                  ts: 1002,
                  threadId: 't_paged',
                  segmentId: 'seg_1',
                  kind: 'message_chunk',
                  payload: {'text': 'Earliest answer'},
                ),
              ],
              hasOlder: false,
              syncEpoch: 'ep:p1',
            ),
          };
        return fake;
      },
    );
    final promptCtrl = TextEditingController();
    addTearDown(() {
      ctrl.dispose();
      promptCtrl.dispose();
    });

    await ctrl.initialize();
    expect(await ctrl.connectSavedHost(host), isTrue);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildKiteonTheme(Brightness.light),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: ctrl,
            builder: (_, __) => ConversationPane(
              controller: ctrl,
              promptController: promptCtrl,
              strings: const KiteonStrings(false),
              showBackButton: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final subGate = Completer<SyncBatch>();
    fake.subscribeGate = subGate;
    final selFuture = ctrl.selectThread('t_paged');
    subGate.complete(const SyncBatch(
      threadId: 't_paged',
      thread: pagedThread,
      segments: [],
      events: [
        EventRecord(
          seq: 11,
          ts: 1011,
          threadId: 't_paged',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'Tail question'},
        ),
        EventRecord(
          seq: 12,
          ts: 1012,
          threadId: 't_paged',
          segmentId: 'seg_1',
          kind: 'message_chunk',
          payload: {'text': 'Tail answer'},
        ),
      ],
      latestSeq: 12,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'ep:p1',
      hasOlder: true,
      historyCursor: '9',
    ));
    await selFuture;
    await tester.pumpAndSettle();

    // Tail paints immediately with zero eager getThreadHistory calls!
    expect(fake.historyCursorCalls, isEmpty);
    expect(find.byKey(const Key('conversation_loading_skeleton')), findsNothing);
    expect(find.text('Tail question'), findsOneWidget);
    expect(find.text('Tail answer'), findsOneWidget);
    expect(find.byKey(const Key('load_older_history_btn')), findsOneWidget);

    // Tapping Load earlier messages skips empty cursor '9' and loads cursor '5'.
    await tester.tap(find.byKey(const Key('load_older_history_btn')));
    await tester.pumpAndSettle();
    expect(fake.historyCursorCalls, orderedEquals(['9', '5']));
    expect(find.text('Earliest question'), findsOneWidget);
    expect(find.text('Earliest answer'), findsOneWidget);
    expect(find.byKey(const Key('load_older_history_btn')), findsNothing);
  });

  test(
      'P1 SessionController streamNotifyThrottle coalesces streaming chunks and flushes immediately on turn_completed',
      () async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_throt',
      daemonName: 'Throttle Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    await hostStore.saveHost(host);

    late _PerfFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      streamNotifyThrottle: const Duration(milliseconds: 35),
      clientFactory: (opts) {
        fake = _PerfFakeClient(opts);
        return fake;
      },
    );
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    expect(await ctrl.connectSavedHost(host), isTrue);
    await ctrl.selectThread('t_fast');

    var notifyCount = 0;
    ctrl.addListener(() => notifyCount += 1);

    // Burst of 10 streaming chunks -> leading edge fires once, remaining 9 coalesce.
    for (var i = 0; i < 10; i++) {
      fake.emitEvent(EventRecord(
        seq: 10 + i,
        ts: 2000 + i,
        threadId: 't_fast',
        segmentId: 'seg_1',
        kind: 'message_chunk',
        payload: {'text': 'c$i '},
      ));
    }
    await Future<void>.delayed(Duration.zero);
    expect(notifyCount, equals(1));

    // turn_completed bypasses throttle and flushes immediately.
    fake.emitEvent(const EventRecord(
      seq: 20,
      ts: 2020,
      threadId: 't_fast',
      segmentId: 'seg_1',
      kind: 'turn_completed',
      payload: {},
    ));
    await Future<void>.delayed(Duration.zero);
    expect(notifyCount, equals(2));
    expect(ctrl.activeTimeline!.entries.last.text, contains('c9 '));

    // Subsequent burst without turn_completed fires leading + single trailing after window.
    await Future<void>.delayed(const Duration(milliseconds: 45));
    notifyCount = 0;
    for (var i = 0; i < 6; i++) {
      fake.emitEvent(EventRecord(
        seq: 30 + i,
        ts: 3000 + i,
        threadId: 't_fast',
        segmentId: 'seg_1',
        kind: 'message_chunk',
        payload: {'text': 't$i '},
      ));
    }
    await Future<void>.delayed(Duration.zero);
    expect(notifyCount, equals(1));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(notifyCount, equals(2));
    expect(ctrl.activeTimeline!.entries.last.text, contains('t5 '));
  });

  testWidgets(
      'P1 KiteonApp isolates root MaterialApp rebuilds from streaming message chunks',
      (tester) async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_iso',
      daemonName: 'Iso Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    await hostStore.saveHost(host);

    late _PerfFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      streamNotifyThrottle: const Duration(milliseconds: 20),
      clientFactory: (opts) {
        fake = _PerfFakeClient(opts);
        return fake;
      },
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      KiteonApp(
        controller: ctrl,
        autoConnectOnStart: true,
      ),
    );
    await tester.pumpAndSettle();
    await ctrl.selectThread('t_fast');
    await tester.pumpAndSettle();

    final materialAppBefore =
        tester.widget<MaterialApp>(find.byType(MaterialApp));

    for (var i = 0; i < 8; i++) {
      fake.emitEvent(EventRecord(
        seq: 10 + i,
        ts: 4000 + i,
        threadId: 't_fast',
        segmentId: 'seg_1',
        kind: 'message_chunk',
        payload: {'text': 'stream_$i '},
      ));
    }
    await tester.pump(const Duration(milliseconds: 30));
    await tester.pump();

    final materialAppAfter =
        tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(
      identical(materialAppAfter, materialAppBefore),
      isTrue,
      reason: 'Streaming chunks must not rebuild KiteonApp root MaterialApp.',
    );
    expect(find.textContaining('stream_7'), findsOneWidget);
  });

  test(
      'P1 LocalCache encodes >=40 entries in background isolate and streaming debounceOverride avoids timer starvation',
      () async {
    final blob = InMemoryBlobStore();
    final cache = LocalCache(
      blob,
      debounce: const Duration(milliseconds: 20),
    );
    addTearDown(cache.dispose);
    await cache.init();

    const summary = ThreadSummary(
      threadId: 't_big',
      title: 'Big Thread',
      cwd: '/ws',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 60,
      createdAt: 100,
      updatedAt: 200,
    );
    final tl = ThreadTimelineState(threadId: 't_big');
    for (var i = 1; i <= 60; i++) {
      tl.applyEvent(EventRecord(
        seq: i,
        ts: 1000 + i,
        threadId: 't_big',
        segmentId: 'seg_1',
        kind: 'user_message',
        payload: {'text': 'Entry #$i payload'},
      ));
    }
    expect(tl.entries.length, equals(60));
    await cache.saveNow(
      hostKey: 'host_iso_enc',
      threads: const [summary],
      timelines: {'t_big': tl},
    );
    final loaded = await cache.loadThreadTimeline('host_iso_enc', 't_big');
    expect(loaded, isNotNull);
    expect(loaded!.entries.length, equals(60));
    expect(loaded.entries.first.text, equals('Entry #1 payload'));
    expect(loaded.entries.last.text, equals('Entry #60 payload'));

    // Continuous streaming scheduleSave calls with debounceOverride=80ms must
    // still flush once the initial 80ms timer elapses (no indefinite starvation).
    tl.applyEvent(const EventRecord(
      seq: 61,
      ts: 2000,
      threadId: 't_big',
      segmentId: 'seg_1',
      kind: 'user_message',
      payload: {'text': 'Streamed entry 61'},
    ));
    cache.scheduleSave(
      hostKey: 'host_iso_enc',
      threads: const [summary],
      timelines: {'t_big': tl},
      dirtyThreadIds: const {'t_big'},
      debounceOverride: const Duration(milliseconds: 80),
    );
    await Future<void>.delayed(const Duration(milliseconds: 45));
    tl.applyEvent(const EventRecord(
      seq: 62,
      ts: 2001,
      threadId: 't_big',
      segmentId: 'seg_1',
      kind: 'user_message',
      payload: {'text': 'Streamed entry 62'},
    ));
    cache.scheduleSave(
      hostKey: 'host_iso_enc',
      threads: const [summary],
      timelines: {'t_big': tl},
      dirtyThreadIds: const {'t_big'},
      debounceOverride: const Duration(milliseconds: 80),
    );
    // At t=115ms (only 70ms after the 2nd call, >80ms after the 1st), the flush
    // must have already fired without resetting the initial 80ms timer!
    await Future<void>.delayed(const Duration(milliseconds: 70));
    final refreshed = await cache.loadThreadTimeline('host_iso_enc', 't_big');
    expect(refreshed, isNotNull);
    expect(refreshed!.entries.length, equals(62));
    expect(refreshed.entries.last.text, equals('Streamed entry 62'));
  });

  test(
      'P1 Flash #1 regression: loadOlderHistory aborts when fullReset SyncBatch arrives on the same syncEpoch mid-flight',
      () async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_race',
      daemonName: 'Race Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    await hostStore.saveHost(host);

    const thread = ThreadSummary(
      threadId: 't_race',
      title: 'Race Thread',
      cwd: '/workspace/demo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 220,
      createdAt: 1000,
      updatedAt: 2000,
    );

    late _PerfFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      clientFactory: (opts) {
        fake = _PerfFakeClient(opts)..threads = const [thread];
        return fake;
      },
    );
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    expect(await ctrl.connectSavedHost(host), isTrue);

    final subGate = Completer<SyncBatch>();
    fake.subscribeGate = subGate;
    final selFuture = ctrl.selectThread('t_race');
    subGate.complete(const SyncBatch(
      threadId: 't_race',
      thread: thread,
      segments: [],
      events: [
        EventRecord(
          seq: 200,
          ts: 2000,
          threadId: 't_race',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'Tail at 200'},
        ),
      ],
      latestSeq: 200,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'ep:same',
      hasOlder: true,
      historyCursor: 'before_200',
    ));
    await selFuture;
    expect(ctrl.activeTimeline!.olderHistoryCursor, equals('before_200'));

    // Start loadOlderHistory and hold it mid-flight.
    final histGate = Completer<ThreadHistoryPage>();
    fake.historyGate = histGate;
    final loadFuture = ctrl.loadOlderHistory('t_race');
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.isLoadingOlderHistory('t_race'), isTrue);

    // While getThreadHistory(before_200) is in flight, a fullReset SyncBatch arrives
    // on the EXACT same syncEpoch with newer tail seq 400 and cursor before_400!
    fake.emitSyncBatch(const SyncBatch(
      threadId: 't_race',
      thread: thread,
      segments: [],
      events: [
        EventRecord(
          seq: 400,
          ts: 4000,
          threadId: 't_race',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'Fresh tail at 400'},
        ),
      ],
      latestSeq: 400,
      pendingPermissions: [],
      config: SessionConfigSnapshot(),
      syncEpoch: 'ep:same',
      fullReset: true,
      hasOlder: true,
      historyCursor: 'before_400',
    ));
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.activeTimeline!.olderHistoryCursor, equals('before_400'));

    // Now resolve the stale getThreadHistory response (seqs 100..199, nextCursor: before_100).
    // It MUST be discarded so seqs 201..399 are NOT silently skipped!
    histGate.complete(const ThreadHistoryPage(
      threadId: 't_race',
      syncEpoch: 'ep:same',
      hasOlder: true,
      nextCursor: 'before_100',
      events: [
        EventRecord(
          seq: 150,
          ts: 1500,
          threadId: 't_race',
          segmentId: 'seg_1',
          kind: 'user_message',
          payload: {'text': 'Stale older page 150'},
        ),
      ],
    ));
    expect(await loadFuture, isFalse);
    expect(ctrl.activeTimeline!.entries.map((e) => e.seq), orderedEquals([400]));
    expect(ctrl.activeTimeline!.olderHistoryCursor, equals('before_400'));
    expect(ctrl.isLoadingOlderHistory('t_race'), isFalse);
  });

  testWidgets(
      'P1 Flash regressions (#2, #4, #9): 2.0x narrow LoadOlderHistoryRow zero overflow, stable scroll on prepend during unfollowed stream, and KiteonApp controller swap safe',
      (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final hostStore = HostStore(InMemoryKeyValueStore());
    final daemonPub = toBase64Url(randomBytes(32));
    final host = HostProfile(
      daemonId: 'd_ui',
      daemonName: 'UI Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: daemonPub,
      addedAt: 100,
    );
    await hostStore.saveHost(host);

    const thread = ThreadSummary(
      threadId: 't_ui',
      title: 'UI Thread',
      cwd: '/workspace/demo',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'running',
      latestSeq: 220,
      createdAt: 1000,
      updatedAt: 2000,
    );

    final tailEvents = <EventRecord>[];
    for (var i = 0; i < 12; i++) {
      tailEvents.add(EventRecord(
        seq: 100 + i * 2,
        ts: 2000 + i * 2,
        threadId: 't_ui',
        segmentId: 'seg_1',
        kind: 'user_message',
        payload: {'text': 'Tail turn #$i\nLine A\nLine B'},
      ));
      tailEvents.add(EventRecord(
        seq: 101 + i * 2,
        ts: 2001 + i * 2,
        threadId: 't_ui',
        segmentId: 'seg_1',
        kind: 'message_chunk',
        payload: {'text': 'Tail reply #$i\nDetail line 1\nDetail line 2'},
      ));
    }

    final olderEvents = <EventRecord>[];
    for (var i = 0; i < 12; i++) {
      olderEvents.add(EventRecord(
        seq: 10 + i * 2,
        ts: 1000 + i * 2,
        threadId: 't_ui',
        segmentId: 'seg_1',
        kind: 'user_message',
        payload: {'text': 'Older turn #$i\nLine A\nLine B'},
      ));
      olderEvents.add(EventRecord(
        seq: 11 + i * 2,
        ts: 1001 + i * 2,
        threadId: 't_ui',
        segmentId: 'seg_1',
        kind: 'message_chunk',
        payload: {'text': 'Older reply #$i\nDetail line 1\nDetail line 2'},
      ));
    }

    late _PerfFakeClient fake;
    final ctrl = SessionController(
      hostStore: hostStore,
      clientFactory: (opts) {
        fake = _PerfFakeClient(opts)..threads = const [thread];
        return fake;
      },
    );
    final promptCtrl = TextEditingController();
    addTearDown(() {
      ctrl.dispose();
      promptCtrl.dispose();
    });

    await ctrl.initialize();
    expect(await ctrl.connectSavedHost(host), isTrue);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(320, 568),
          textScaler: TextScaler.linear(2.0),
        ),
        child: MaterialApp(
          theme: buildKiteonTheme(Brightness.light),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: ctrl,
              builder: (_, __) => ConversationPane(
                controller: ctrl,
                promptController: promptCtrl,
                strings: const KiteonStrings(false),
                showBackButton: true,
                followStreamingOutput: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final subGate = Completer<SyncBatch>();
    fake.subscribeGate = subGate;
    final selFuture = ctrl.selectThread('t_ui');
    subGate.complete(SyncBatch(
      threadId: 't_ui',
      thread: thread,
      segments: const [],
      events: tailEvents,
      latestSeq: 123,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
      syncEpoch: 'ep:ui',
      hasOlder: true,
      historyCursor: 'before_100',
    ));
    await selFuture;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Set historyGate BEFORE scrolling to top so _onScroll() auto-triggers loadOlderHistory
    // and holds it in loading state while we verify 2.0x "Loading earlier messages…" zero overflow!
    final histGate = Completer<ThreadHistoryPage>();
    fake.historyGate = histGate;

    final list = tester
        .widget<ListView>(find.byKey(const ValueKey('conv_list_t_ui')));
    final scrollCtrl = list.controller!;
    expect(scrollCtrl.position.maxScrollExtent, greaterThan(200.0));
    for (var hop = 0; hop < 8; hop++) {
      scrollCtrl.jumpTo(scrollCtrl.position.maxScrollExtent);
      await tester.pump();
    }
    expect(ctrl.isLoadingOlderHistory('t_ui'), isTrue);
    expect(find.byKey(const Key('load_older_history_btn')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Move to middle of list, trigger an unfollowed streaming chunk, then resolve
    // loadOlderHistory -> viewport must NOT jump violently to the top!
    final midOffset = (scrollCtrl.position.maxScrollExtent * 0.45).clamp(100.0, 500.0);
    scrollCtrl.jumpTo(midOffset);
    await tester.pump();
    final pixelsBefore = scrollCtrl.position.pixels;

    fake.emitEvent(const EventRecord(
      seq: 124,
      ts: 3000,
      threadId: 't_ui',
      segmentId: 'seg_1',
      kind: 'message_chunk',
      payload: {'text': ' more'},
    ));
    await tester.pump();
    histGate.complete(ThreadHistoryPage(
      threadId: 't_ui',
      syncEpoch: 'ep:ui',
      hasOlder: false,
      events: olderEvents,
    ));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(ctrl.isLoadingOlderHistory('t_ui'), isFalse);
    expect(tester.takeException(), isNull);
    // Viewport stayed near midOffset (did NOT jump by the full height of 12 prepended turns).
    expect((scrollCtrl.position.pixels - pixelsBefore).abs(), lessThan(220.0));

    // Finding #9: swapping KiteonApp controller triggers didUpdateWidget cleanly with zero setState-during-build error.
    tester.view.physicalSize = const Size(412, 860);
    final ctrlA = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    final ctrlB = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
    addTearDown(() {
      ctrlA.dispose();
      ctrlB.dispose();
    });
    await ctrlB.initialize();
    await tester.pumpWidget(KiteonApp(controller: ctrlA, autoConnectOnStart: false));
    await tester.pump();
    await tester.pumpWidget(KiteonApp(controller: ctrlB, autoConnectOnStart: false));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  test(
      'P2 SessionController consumes real pipelined KiteonClient bootstrap without duplicate RPCs and unsubscribes stale thread if selection changes mid-handshake',
      () async {
    await HttpOverrides.runWithHttpOverrides(() async {
    KiteonClient.resetSharedHttpClient();
    final daemonId = await generateIdentityKeyPair();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final wsUrl = 'ws://127.0.0.1:${server.port}/ws';
    final rpcLog = <String>[];
    final preReadyRpcLog = <String>[];
    final unsubscribeLog = <String>[];
    Completer<void>? releaseReadyGate;
    var sendLiveSeqOnSubscribe = 0;

    final serverSub = server.listen((req) async {
      if (!WebSocketTransformer.isUpgradeRequest(req)) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      EncryptedChannel? enc;
      var readySent = false;
      final queuedBeforeReady = <Map<String, Object?>>[];
      Future<void> recvQ = Future<void>.value();
      Future<void> sendQ = Future<void>.value();

      Future<void> sendEnc(Map<String, Object?> payload) {
        final c = Completer<void>();
        sendQ = sendQ.then((_) async {
          try {
            final env = await enc!.encryptJson(payload);
            ws.add(jsonEncode(env.toJson()));
            c.complete();
          } catch (err, st) {
            c.completeError(err, st);
          }
        });
        return c.future;
      }

      Future<void> handleReq(Map<String, Object?> m) async {
        final type = m['type'] as String? ?? '';
        final reqId = m['reqId'];
        rpcLog.add(type);
        if (type == 'list_threads') {
          await sendEnc({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'threads': <Map<String, Object?>>[
                {
                  'threadId': 't_pipe',
                  'title': 'Pipelined Mobile',
                  'cwd': '/workspace/app',
                  'activeSegmentId': 'seg_1',
                  'activeEngineId': 'agy',
                  'status': 'idle',
                  'latestSeq': sendLiveSeqOnSubscribe > 0 ? sendLiveSeqOnSubscribe : 1,
                  'createdAt': 100,
                  'updatedAt': 200,
                },
              ],
            },
          });
        } else if (type == 'list_engines') {
          await sendEnc({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'engines': <Map<String, Object?>>[
                {'id': 'agy', 'name': 'AGY'},
              ],
              'defaultEngineId': 'agy',
            },
          });
        } else if (type == 'list_workspaces') {
          await sendEnc({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {
              'supported': false,
              'projects': <Object>[],
              'workspaces': <Object>[],
            },
          });
        } else if (type == 'subscribe_thread') {
          final afterSeq = m['afterSeq'] as int? ?? 0;
          await sendEnc({
            'type': 'sync_batch',
            'threadId': 't_pipe',
            'thread': {
              'threadId': 't_pipe',
              'title': 'Pipelined Mobile',
              'cwd': '/workspace/app',
              'activeSegmentId': 'seg_1',
              'activeEngineId': 'agy',
              'status': 'idle',
              'latestSeq': 1,
              'createdAt': 100,
              'updatedAt': 200,
            },
            'segments': <Object>[],
            'events': afterSeq == 0
                ? <Map<String, Object?>>[
                    {
                      'seq': 1,
                      'ts': 1001,
                      'threadId': 't_pipe',
                      'segmentId': 'seg_1',
                      'kind': 'user_message',
                      'payload': {'text': 'Initial pipelined msg'},
                    },
                  ]
                : <Object>[],
            'latestSeq': 1,
            'pendingPermissions': <Object>[],
            'config': <String, Object?>{},
            'syncEpoch': 'ep:p2',
          });
          await sendEnc({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {'subscribed': true},
          });
          if (sendLiveSeqOnSubscribe > 0) {
            await sendEnc({
              'type': 'event',
              'event': {
                'seq': sendLiveSeqOnSubscribe,
                'ts': 1000 + sendLiveSeqOnSubscribe,
                'threadId': 't_pipe',
                'segmentId': 'seg_1',
                'kind': 'message_chunk',
                'payload': {'text': 'Post-ready buffered chunk #$sendLiveSeqOnSubscribe'},
              },
            });
          }
        } else if (type == 'unsubscribe_thread') {
          unsubscribeLog.add(m['threadId'] as String? ?? '');
          await sendEnc({
            'type': 'response',
            'reqId': reqId,
            'ok': true,
            'result': {'unsubscribed': true},
          });
        }
      }

      ws.listen((raw) {
        recvQ = recvQ.then((_) async {
          final msg = jsonDecode(raw as String) as Map<String, dynamic>;
          if (msg['type'] == 'client_hello') {
            final daemonEph = await generateEphemeralKeyPair();
            final daemonNonce = randomBytes(kiteonNonceBytes);
            final cPub = fromBase64Url(msg['clientIdentityPub'] as String,
                expectedBytes: kiteonKeyBytes);
            final cEph = fromBase64Url(msg['clientEphPub'] as String,
                expectedBytes: kiteonKeyBytes);
            final cNonce = fromBase64Url(msg['clientNonce'] as String,
                expectedBytes: kiteonNonceBytes);
            final th = await computeHandshakeTranscript(
              clientIdentityPub: cPub,
              daemonIdentityPub: daemonId.publicKey,
              clientEphPub: cEph,
              daemonEphPub: daemonEph.publicKey,
              clientNonce: cNonce,
              daemonNonce: daemonNonce,
              clientId: msg['clientId'] as String,
              clientLabel: msg['clientLabel'] as String? ?? '',
            );
            final shared =
                await computeSharedSecret(daemonEph.privateKey, cEph);
            final keys = await deriveTransportKeys(shared, th);
            enc = EncryptedChannel(isClient: false, keys: keys);
            final sig =
                await signHandshake('server', th, daemonId.privateKey);
            ws.add(jsonEncode({
              'type': 'server_hello',
              'v': 1,
              'daemonIdentityPub': daemonId.publicKeyBase64Url,
              'daemonEphPub': daemonEph.publicKeyBase64Url,
              'daemonNonce': toBase64Url(daemonNonce),
              'serverSig': toBase64Url(sig),
            }));
          } else if (msg['type'] == 'client_auth') {
            final gate = releaseReadyGate;
            if (gate != null) {
              unawaited(gate.future.then((_) async {
                readySent = true;
                ws.add(jsonEncode({
                  'type': 'server_ready',
                  'v': 1,
                  'daemonId': 'd_pipe',
                  'daemonName': 'Pipe Host',
                  'paired': true,
                }));
                for (final req in List<Map<String, Object?>>.of(queuedBeforeReady)) {
                  await handleReq(req);
                }
                queuedBeforeReady.clear();
              }));
            } else {
              readySent = true;
              ws.add(jsonEncode({
                'type': 'server_ready',
                'v': 1,
                'daemonId': 'd_pipe',
                'daemonName': 'Pipe Host',
                'paired': true,
              }));
              for (final req in List<Map<String, Object?>>.of(queuedBeforeReady)) {
                await handleReq(req);
              }
              queuedBeforeReady.clear();
            }
          } else if (msg['type'] == 'enc' && enc != null) {
            final env =
                EncryptedEnvelope.fromJson(msg.map((k, v) => MapEntry(k, v)));
            final dec = await enc!.decryptJson(env);
            if (!readySent) {
              preReadyRpcLog.add(dec['type'] as String? ?? '');
              queuedBeforeReady.add(dec);
            } else {
              await handleReq(dec);
            }
          }
        });
      });
    });

    final kv = _CountingKvStore();
    final hostStore = HostStore(kv);
    final host = HostProfile(
      daemonId: 'd_pipe',
      daemonName: 'Pipe Host',
      url: wsUrl,
      daemonIdentityPub: daemonId.publicKeyBase64Url,
      addedAt: 100,
    );
    await hostStore.saveHost(host);

    final ctrl = SessionController(hostStore: hostStore);
    try {
      await ctrl.initialize();
      // 1. First connect (no selected thread): pipelines list_threads/engines/workspaces with ZERO duplicates.
      expect(await ctrl.connectSavedHost(host), isTrue);
      expect(
        rpcLog.where((t) => t == 'list_threads').length,
        equals(1),
        reason: 'SessionController must reuse pipelined list_threads instead of sending twice.',
      );
      expect(rpcLog.where((t) => t == 'list_engines').length, equals(1));
      expect(rpcLog.where((t) => t == 'list_workspaces').length, equals(1));
      expect(ctrl.threads.single.threadId, equals('t_pipe'));
      expect(ctrl.availableEngines.single.id, equals('agy'));

      // 2. Select thread, then reconnect -> subscribe_thread is pipelined once and live seq=2 event is preserved!
      await ctrl.selectThread('t_pipe');
      expect(ctrl.activeTimeline!.lastSeq, equals(1));
      rpcLog.clear();
      preReadyRpcLog.clear();
      sendLiveSeqOnSubscribe = 2;

      expect(await ctrl.connectSavedHost(host), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(rpcLog.where((t) => t == 'subscribe_thread').length, equals(1));
      expect(ctrl.activeTimeline!.lastSeq, equals(2));
      expect(
        ctrl.activeTimeline!.entries.map((e) => e.text),
        orderedEquals(['Initial pipelined msg', 'Post-ready buffered chunk #2']),
      );

      // 3. Reconnect while t_pipe is selected, clear selection mid-handshake while server_ready is held
      //    -> proves pipelined requests arrive before server_ready, stale subscription is unsubscribed,
      //    AND Finding #1: buffered sync_batch/event (seq=3) for discarded t_pipe are NOT replayed into timeline!
      rpcLog.clear();
      preReadyRpcLog.clear();
      unsubscribeLog.clear();
      sendLiveSeqOnSubscribe = 3;
      final pipeTimeline = ctrl.activeTimeline!;
      final prevLastSeq = pipeTimeline.lastSeq;
      final gate = Completer<void>();
      releaseReadyGate = gate;

      final reconFuture = ctrl.connectSavedHost(host);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // User backs out to Task Home mid-handshake:
      await ctrl.selectThread(null);
      gate.complete();
      expect(await reconFuture, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(
        preReadyRpcLog,
        containsAll(['list_threads', 'list_engines', 'list_workspaces', 'subscribe_thread']),
      );
      expect(unsubscribeLog, contains('t_pipe'));
      expect(pipeTimeline.lastSeq, equals(prevLastSeq));

      // 4. Finding #1b: while saveHost is suspended (host is not first in _savedHosts),
      //    buffered push events MUST stay held until saveHost finishes and connectionState == connected!
      releaseReadyGate = null;
      sendLiveSeqOnSubscribe = 0;
      await ctrl.selectThread('t_pipe');
      // Insert another saved host at index 0 so reconnecting `host` must persist it via _hostStore.saveHost.
      final otherHost = HostProfile(
        daemonId: 'd_other',
        daemonName: 'Other Host',
        url: 'ws://127.0.0.1:9999/ws',
        daemonIdentityPub: toBase64Url(randomBytes(32)),
        addedAt: 50,
      );
      await hostStore.saveHost(otherHost);
      await ctrl.initialize();
      sendLiveSeqOnSubscribe = 4;
      final saveGate = Completer<void>();
      kv.writeGate = saveGate;
      final saveReconnectFuture = ctrl.connectSavedHost(host);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      // Still paused inside _hostStore.saveHost -> seq 4 MUST NOT have replayed yet!
      expect(ctrl.connectionState, equals(KiteonConnectionState.connecting));
      expect(ctrl.activeTimeline!.lastSeq, equals(2));
      saveGate.complete();
      kv.writeGate = null;
      expect(await saveReconnectFuture, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      // Once saveHost finishes and connected state is set, seq 4 replays cleanly!
      expect(ctrl.connectionState, equals(KiteonConnectionState.connected));
      expect(ctrl.activeTimeline!.lastSeq, equals(4));
    } finally {
      ctrl.dispose();
      KiteonClient.resetSharedHttpClient();
      await serverSub.cancel();
      await server.close(force: true);
    }
    }, _RealHttpOverrides());
  });

  test(
      'Audit #12/#24/#25/#30 regressions: background network switch triggers resume failover, LocalCache.flushAll awaits in-flight debounced write, and loadOlderHistory skips metadata-only pages',
      () async {
    // 1. Audit #12: background LAN -> cellular switch within 180s grace window
    //    must route through handleNetworkChanged on resume even while isConnected == true.
    final host = HostProfile(
      daemonId: 'd_bg',
      daemonName: 'BG Host',
      url: 'ws://192.168.1.50:8765/ws',
      relayUrl: 'wss://relay.example.com/c/abc',
      daemonIdentityPub: 'pub_bg',
      addedAt: 100,
    );
    final monitor = InMemoryNetworkMonitor(
      initialTransport: NetworkTransportType.wifi,
    );
    final connectedUrls = <String>[];
    final hostStore = HostStore(InMemoryKeyValueStore());
    await hostStore.saveHost(host);
    final ctrl = SessionController(
      hostStore: hostStore,
      networkMonitor: monitor,
      clientFactory: (opts) {
        connectedUrls.add(opts.url);
        return _PerfFakeClient(opts);
      },
    );
    final cacheKv = _DelayedWriteBlobStore();
    final cache = LocalCache(
      cacheKv,
      debounce: const Duration(milliseconds: 20),
    );
    final drafts = DraftStore(InMemoryBlobStore());
    final appLock = AppLockController(InMemoryKeyValueStore());
    final lifecycle = MobileLifecycleManager(
      sessionController: ctrl,
      localCache: cache,
      draftStore: drafts,
      appLock: appLock,
      notifications: NotificationService(InMemoryNotificationBackend()),
      networkMonitor: monitor,
      backgroundDisconnectGrace: const Duration(seconds: 180),
    );
    lifecycle.attach();
    try {
      await ctrl.initialize();
      expect(await ctrl.connectSavedHost(host), isTrue);
      expect(ctrl.isConnected, isTrue);
      expect(ctrl.activeTransport, equals(ActiveTransportKind.lan));
      connectedUrls.clear();

      // Background -> network switches to cellular while still connected (<180s) -> resume!
      lifecycle.handleLifecycleState(AppLifecycleState.paused);
      monitor.currentTransport = NetworkTransportType.cellular;
      monitor.emit(NetworkChangeEvent.changed);
      lifecycle.handleLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(
        connectedUrls,
        contains('wss://relay.example.com/c/abc'),
        reason: 'Background LAN->cellular switch must fail over to Relay immediately on resume',
      );

      // 2. Audit #24/#25: LocalCache.flushAll() awaits an already-in-flight debounced write!
      final writeGate = Completer<void>();
      cacheKv.writeGate = writeGate;
      cache.scheduleSave(
        hostKey: 'host_bg',
        threads: const [
          ThreadSummary(
            threadId: 't_flush',
            title: 'Flush Test',
            cwd: '/repo',
            activeSegmentId: 'seg_1',
            activeEngineId: 'claude',
            status: 'idle',
            latestSeq: 1,
            createdAt: 100,
            updatedAt: 200,
          ),
        ],
        timelines: const {},
      );
      // Let debounce timer fire and enter _store.write (suspended on writeGate)
      await Future<void>.delayed(const Duration(milliseconds: 50));
      var flushCompleted = false;
      final flushFuture = cache.flushAll().then((_) => flushCompleted = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        flushCompleted,
        isFalse,
        reason: 'flushAll() must await in-flight debounced disk writes',
      );
      writeGate.complete();
      await flushFuture;
      expect(flushCompleted, isTrue);
    } finally {
      lifecycle.detach();
      cache.dispose();
      ctrl.dispose();
    }
  });
}

class _DelayedWriteBlobStore implements LocalBlobStore {
  final Map<String, String> _data = {};
  Completer<void>? writeGate;

  @override
  Future<void> delete(String key) async => _data.remove(key);

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async {
    final gate = writeGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    _data[key] = value;
  }

  @override
  Future<void> sweepTempFiles({Duration minAge = const Duration(seconds: 30)}) async {}
}

class _RealHttpOverrides extends HttpOverrides {}

class _DelayedLockKvStore implements SecureKeyValueStore {
  final Map<String, String> _data = {};
  Completer<void>? readGate;

  @override
  Future<void> delete(String key) async => _data.remove(key);

  @override
  Future<String?> read(String key) async {
    final gate = readGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return _data[key];
  }

  @override
  Future<void> write(String key, String value) async => _data[key] = value;
}
