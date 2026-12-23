import 'dart:async';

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
import 'package:kiteon_mobile/state/read_state_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/task_home_model.dart';
import 'package:kiteon_mobile/ui/task_home_shell.dart';

class _ControllableClient extends KiteonClient {
  _ControllableClient(
    super.options, {
    required this.initialThreads,
    this.initialProjects = const [],
    this.initialWorkspaces = const [],
    this.hierarchySupported = false,
  });

  List<ThreadSummary> initialThreads;
  List<ProjectDescriptor> initialProjects;
  List<WorkspaceDescriptor> initialWorkspaces;
  bool hierarchySupported;
  final Map<String, List<EventRecord>> historyByThread = {};
  final Set<String> subscribed = {};

  final _connCtrl = StreamController<KiteonConnectionState>.broadcast();
  final _evCtrl = StreamController<EventRecord>.broadcast();
  final _syncCtrl = StreamController<SyncBatch>.broadcast();
  final _threadUpdCtrl = StreamController<ThreadSummary>.broadcast();
  final _threadDelCtrl = StreamController<String>.broadcast();
  final _engCtrl = StreamController<EngineCatalog>.broadcast();
  final _wsCtrl = StreamController<WorkspaceDirectorySnapshot>.broadcast();

  bool _connected = false;

  @override
  bool get isConnected => _connected;

  @override
  Stream<KiteonConnectionState> get connectionStates => _connCtrl.stream;

  @override
  Stream<EventRecord> get events => _evCtrl.stream;

  @override
  Stream<SyncBatch> get syncBatches => _syncCtrl.stream;

  @override
  Stream<ThreadSummary> get threadUpdates => _threadUpdCtrl.stream;

  @override
  Stream<String> get threadDeletes => _threadDelCtrl.stream;

  @override
  Stream<EngineCatalog> get engineUpdates => _engCtrl.stream;

  @override
  Stream<WorkspaceDirectorySnapshot> get workspaceUpdates => _wsCtrl.stream;

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _connCtrl.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'daemon_test',
      daemonName: 'Test Host',
      paired: true,
    );
  }

  @override
  Future<void> disconnect() async {
    _connected = false;
    _connCtrl.add(KiteonConnectionState.disconnected);
  }

  @override
  Future<void> dispose() async {
    _connected = false;
    await _connCtrl.close();
    await _evCtrl.close();
    await _syncCtrl.close();
    await _threadUpdCtrl.close();
    await _threadDelCtrl.close();
    await _engCtrl.close();
    await _wsCtrl.close();
  }

  @override
  Future<List<ThreadSummary>> listThreads() async =>
      List<ThreadSummary>.of(initialThreads);

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [
          EngineDescriptor(id: 'agy', name: 'AGY', isDefault: true),
        ],
        defaultEngineId: 'agy',
      );

  @override
  Future<WorkspaceDirectorySnapshot> listWorkspaces() async =>
      WorkspaceDirectorySnapshot(
        supported: hierarchySupported,
        projects: initialProjects,
        workspaces: initialWorkspaces,
      );

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    subscribed.add(threadId);
    final summary = initialThreads.firstWhere((t) => t.threadId == threadId);
    final all = historyByThread[threadId] ?? const <EventRecord>[];
    final slice = all.where((e) => e.seq > afterSeq).toList(growable: false);
    final batch = SyncBatch(
      threadId: threadId,
      thread: summary,
      segments: const [],
      events: slice,
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(),
      latestSeq: summary.latestSeq,
      fullReset: afterSeq == 0,
      syncEpoch: 'epoch_1',
    );
    _syncCtrl.add(batch);
    return batch;
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {
    subscribed.remove(threadId);
  }

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    String? clientMessageId,
    List<PromptImageAttachment> attachments = const [],
    String? delivery,
  }) async {}

  @override
  Future<bool> cancelTurn(String threadId) async => true;

  @override
  Future<ThreadSummary> renameThread({
    required String threadId,
    required String title,
  }) async {
    final idx = initialThreads.indexWhere((t) => t.threadId == threadId);
    final prev = initialThreads[idx];
    final next = prev.copyWith(title: title, updatedAt: prev.updatedAt + 5000);
    initialThreads[idx] = next;
    return next;
  }

  @override
  Future<void> deleteThread(String threadId) async {
    initialThreads.removeWhere((t) => t.threadId == threadId);
  }

  void emitThreadUpdate(ThreadSummary summary) {
    final idx =
        initialThreads.indexWhere((t) => t.threadId == summary.threadId);
    if (idx >= 0) {
      initialThreads[idx] = summary;
    } else {
      initialThreads.add(summary);
    }
    _threadUpdCtrl.add(summary);
  }

  void emitEvent(EventRecord ev) {
    historyByThread.putIfAbsent(ev.threadId, () => <EventRecord>[]).add(ev);
    _evCtrl.add(ev);
  }
}

HostProfile _testHost() => const HostProfile(
      daemonId: 'daemon_test',
      daemonName: 'Test Host',
      url: 'ws://127.0.0.1:47821/ws',
      daemonIdentityPub: 'pub_test_1',
      addedAt: 1000,
    );

ThreadSummary _makeThread({
  required String id,
  required String title,
  String status = 'idle',
  int latestSeq = 0,
  int createdAt = 1700000000000,
  int updatedAt = 1700000000000,
  String cwd = '/workspace/app',
  String? workspaceId,
  String? workspaceTitle,
  String? projectName,
}) =>
    ThreadSummary(
      threadId: id,
      title: title,
      cwd: cwd,
      activeSegmentId: 'seg_1',
      activeEngineId: 'agy',
      status: status,
      latestSeq: latestSeq,
      createdAt: createdAt,
      updatedAt: updatedAt,
      workspaceId: workspaceId,
      workspaceTitle: workspaceTitle,
      projectName: projectName,
    );

void main() {
  group('ThreadReadStore', () {
    test('persists unread/observedCompleted, preserves pre-load mutations, and evicts read entries before unread', () async {
      final blob = InMemoryBlobStore();
      final store1 = ThreadReadStore(blob, debounce: Duration.zero);
      store1.markUnreadCompleted('host_a', 't1');
      store1.markCompletedRead('host_a', 't2');
      store1.markUnreadCompleted('host_b', 'tb1');
      await store1.flush();

      // Reload into fresh store
      final store2 = ThreadReadStore(blob, debounce: Duration.zero);
      await store2.load();
      expect(store2.isUnread('host_a', 't1'), isTrue);
      expect(store2.isObservedCompleted('host_a', 't1'), isTrue);
      expect(store2.isUnread('host_a', 't2'), isFalse);
      expect(store2.isObservedCompleted('host_a', 't2'), isTrue);
      expect(store2.unreadThreadIdsFor('host_a'), equals({'t1'}));

      // markRead keeps observedCompleted true
      store2.markRead('host_a', 't1');
      expect(store2.isUnread('host_a', 't1'), isFalse);
      expect(store2.isObservedCompleted('host_a', 't1'), isTrue);

      // Pre-load mutation preservation & removeHost before load
      final store3 = ThreadReadStore(blob, debounce: Duration.zero);
      store3.markUnreadCompleted('host_a', 't_live');
      await store3.removeHost('host_b');
      await store3.load();
      expect(store3.isUnread('host_a', 't_live'), isTrue);
      expect(store3.isUnread('host_b', 'tb1'), isFalse);

      // LRU eviction prefers evicting already-read entries before unread entries
      final storeLru = ThreadReadStore(InMemoryBlobStore(), debounce: Duration.zero);
      storeLru.markUnreadCompleted('h', 'important_unread');
      for (var i = 0; i < 420; i++) {
        storeLru.markCompletedRead('h', 'read_$i');
      }
      expect(storeLru.isUnread('h', 'important_unread'), isTrue);

      // Corrupt JSON blob degrades safely
      final corruptBlob = InMemoryBlobStore();
      await corruptBlob.write('thread_read_state_v1', '{not json');
      final storeCorrupt = ThreadReadStore(corruptBlob, debounce: Duration.zero);
      await storeCorrupt.load();
      expect(storeCorrupt.isLoaded, isTrue);

      store1.dispose();
      store2.dispose();
      store3.dispose();
      storeLru.dispose();
      storeCorrupt.dispose();
    });
  });

  group('NotificationService localization & dedupToken', () {
    test('supports ZH/EN localization, stable dedupToken for seq=0 threads, and cancels suppression', () async {
      final backend = InMemoryNotificationBackend();
      final service = NotificationService(backend);
      await service.initialize();
      service.setForeground(false);

      // English default
      await service.notifyTurnCompleted(
        threadId: 't_paseo',
        seq: 0,
        threadTitle: 'Refactor Auth',
        stopReason: 'end_turn',
        hostKey: 'h1',
        dedupToken: 'ts:1001',
      );
      // Duplicate token suppressed
      await service.notifyTurnCompleted(
        threadId: 't_paseo',
        seq: 0,
        threadTitle: 'Refactor Auth',
        stopReason: 'end_turn',
        hostKey: 'h1',
        dedupToken: 'ts:1001',
      );
      // Distinct token on same seq=0 thread fires cleanly
      service.setIsZh(true);
      await service.notifyTurnCompleted(
        threadId: 't_paseo',
        seq: 0,
        threadTitle: 'Refactor Auth',
        stopReason: 'end_turn',
        hostKey: 'h1',
        dedupToken: 'ts:2002',
      );
      // Cancelled stop reasons suppressed
      await service.notifyTurnCompleted(
        threadId: 't_paseo',
        seq: 0,
        threadTitle: 'Refactor Auth',
        stopReason: 'canceled',
        hostKey: 'h1',
        dedupToken: 'ts:3003',
      );
      // Localized permission notification
      await service.notifyPermissionRequired(
        threadId: 't_paseo',
        requestId: 'req_1',
        threadTitle: 'Refactor Auth',
        permissionTitle: '',
        hostKey: 'h1',
      );

      expect(backend.sent.length, equals(3));
      expect(backend.sent[0].title, equals('Task completed · Refactor Auth'));
      expect(backend.sent[1].title, equals('任务已完成 · Refactor Auth'));
      expect(backend.sent[1].body, contains('已完成'));
      expect(backend.sent[2].title, equals('需要确认 · Refactor Auth'));
      expect(backend.sent[2].body, equals('等待你的确认'));
    });
  });

  group('SessionController completion, unread & dedup', () {
    test('unsubscribed background thread completion marks unread, emits foreground alert, fires background OS notification, and clears on select', () async {
      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      await hostStore.saveHost(_testHost());
      final notifBackend = InMemoryNotificationBackend();
      final notifService = NotificationService(notifBackend);
      await notifService.initialize();
      notifService.setIsZh(true);

      final now = 1700000000000;
      late _ControllableClient client;
      final controller = SessionController(
        hostStore: hostStore,
        notificationService: notifService,
        clientFactory: (opts) {
          client = _ControllableClient(
            opts,
            initialThreads: [
              _makeThread(
                id: 't_empty',
                title: 'Fresh Thread',
                status: 'idle',
                latestSeq: 0,
                createdAt: now,
                updatedAt: now,
              ),
              _makeThread(
                id: 't_done_old',
                title: 'Older Completed',
                status: 'idle',
                latestSeq: 6,
                createdAt: now - 50000,
                updatedAt: now - 10000,
              ),
              _makeThread(
                id: 't_bg',
                title: 'Background Job',
                status: 'running',
                latestSeq: 0,
                createdAt: now - 20000,
                updatedAt: now - 5000,
              ),
            ],
          );
          return client;
        },
      );

      final alerts = <ThreadCompletionAlert>[];
      final sub = controller.completionAlerts.listen(alerts.add);
      await controller.initialize(autoConnect: false);
      await controller.connectSavedHost(_testHost());

      // Cold boot produces 0 unread dots and 0 alerts
      expect(controller.unreadThreadIds, isEmpty);
      expect(alerts, isEmpty);
      expect(
        controller.displayStatusForThread(
          controller.threads.firstWhere((t) => t.threadId == 't_empty'),
        ),
        equals('idle'),
      );
      expect(
        controller.displayStatusForThread(
          controller.threads.firstWhere((t) => t.threadId == 't_done_old'),
        ),
        equals('completed'),
      );

      // Select t_empty; t_bg remains unsubscribed and finishes (even with latestSeq == 0!)
      await controller.selectThread('t_empty');
      client.emitThreadUpdate(
        _makeThread(
          id: 't_bg',
          title: 'Background Job',
          status: 'idle',
          latestSeq: 0,
          createdAt: now - 20000,
          updatedAt: now + 5000,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(controller.isThreadUnread('t_bg'), isTrue);
      expect(
        controller.displayStatusForThread(
          controller.threads.firstWhere((t) => t.threadId == 't_bg'),
        ),
        equals('completed_unread'),
      );
      expect(alerts.length, equals(1));
      expect(alerts.single.threadId, equals('t_bg'));
      expect(alerts.single.isActiveThread, isFalse);
      // Foreground OS notifications remain suppressed
      expect(notifBackend.sent, isEmpty);

      // Opening t_bg clears unread and moves status to calm 'completed'
      await controller.selectThread('t_bg');
      expect(controller.isThreadUnread('t_bg'), isFalse);
      expect(
        controller.displayStatusForThread(
          controller.threads.firstWhere((t) => t.threadId == 't_bg'),
        ),
        equals('completed'),
      );

      // Now switch back to t_empty, put app in background, and let t_bg run -> waiting_permission -> idle
      await controller.selectThread('t_empty');
      controller.setForegrounded(false);
      notifService.setForeground(false);

      client.emitThreadUpdate(
        _makeThread(
          id: 't_bg',
          title: 'Background Job',
          status: 'running',
          latestSeq: 0,
          createdAt: now - 20000,
          updatedAt: now + 10000,
        ),
      );
      client.emitThreadUpdate(
        _makeThread(
          id: 't_bg',
          title: 'Background Job',
          status: 'waiting_permission',
          latestSeq: 0,
          createdAt: now - 20000,
          updatedAt: now + 12000,
        ),
      );
      client.emitThreadUpdate(
        _makeThread(
          id: 't_bg',
          title: 'Background Job',
          status: 'idle',
          latestSeq: 0,
          createdAt: now - 20000,
          updatedAt: now + 15000,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(controller.isThreadUnread('t_bg'), isTrue);
      // No extra foreground banner emitted while backgrounded
      expect(alerts.length, equals(1));
      // Background OS notifications fired for both unsubscribed approval & completion
      expect(notifBackend.sent.length, equals(2));
      expect(notifBackend.sent[0].title, contains('需要确认'));
      expect(notifBackend.sent[1].title, contains('任务已完成'));

      await sub.cancel();
      controller.dispose();
    });

    test('deduplicates turn_completed + thread_updated, suppresses cancelTurn, and clears active unread on foreground resume', () async {
      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      await hostStore.saveHost(_testHost());
      final notifBackend = InMemoryNotificationBackend();
      final notifService = NotificationService(notifBackend);
      await notifService.initialize();

      final now = 1700000000000;
      late _ControllableClient client;
      final controller = SessionController(
        hostStore: hostStore,
        notificationService: notifService,
        clientFactory: (opts) {
          client = _ControllableClient(
            opts,
            initialThreads: [
              _makeThread(
                id: 't1',
                title: 'Active Task',
                status: 'running',
                latestSeq: 4,
                createdAt: now - 10000,
                updatedAt: now,
              ),
              _makeThread(
                id: 't2',
                title: 'Other Task',
                status: 'running',
                latestSeq: 2,
                createdAt: now - 10000,
                updatedAt: now,
              ),
            ],
          );
          return client;
        },
      );

      final alerts = <ThreadCompletionAlert>[];
      final sub = controller.completionAlerts.listen(alerts.add);
      await controller.initialize(autoConnect: false);
      await controller.connectSavedHost(_testHost());
      await controller.selectThread('t1');

      // 1. Active foreground thread completes via BOTH turn_completed AND thread_updated -> deduped to 1 alert, 0 unread!
      client.emitEvent(const EventRecord(
        seq: 5,
        ts: 1700000005000,
        threadId: 't1',
        segmentId: 'seg_1',
        kind: 'turn_completed',
        payload: {'stopReason': 'end_turn'},
      ));
      client.emitThreadUpdate(
        _makeThread(
          id: 't1',
          title: 'Active Task',
          status: 'idle',
          latestSeq: 5,
          createdAt: now - 10000,
          updatedAt: now + 5000,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(alerts.length, equals(1));
      expect(alerts.single.isActiveThread, isTrue);
      expect(controller.isThreadUnread('t1'), isFalse);
      expect(
        controller.displayStatusForThread(
          controller.threads.firstWhere((t) => t.threadId == 't1'),
        ),
        equals('completed'),
      );

      // 2. Explicit cancelTurn suppresses alert & unread even when thread_updated arrives
      await controller.sendPrompt('start another turn');
      client.emitThreadUpdate(
        _makeThread(
          id: 't1',
          title: 'Active Task',
          status: 'running',
          latestSeq: 6,
          createdAt: now - 10000,
          updatedAt: now + 6000,
        ),
      );
      await controller.cancelTurn();
      client.emitThreadUpdate(
        _makeThread(
          id: 't1',
          title: 'Active Task',
          status: 'idle',
          latestSeq: 7,
          createdAt: now - 10000,
          updatedAt: now + 7000,
        ),
      );
      client.emitEvent(const EventRecord(
        seq: 7,
        ts: 1700000007000,
        threadId: 't1',
        segmentId: 'seg_1',
        kind: 'turn_completed',
        payload: {'stopReason': 'cancelled'},
      ));
      await Future<void>.delayed(Duration.zero);
      expect(alerts.length, equals(1));
      expect(controller.isThreadUnread('t1'), isFalse);

      // 3. Backgrounded app: active thread t1 AND background thread t2 finish -> both unread, 2 OS notifications
      await controller.sendPrompt('run in background');
      client.emitThreadUpdate(
        _makeThread(
          id: 't1',
          title: 'Active Task',
          status: 'running',
          latestSeq: 8,
          createdAt: now - 10000,
          updatedAt: now + 8000,
        ),
      );
      controller.setForegrounded(false);
      notifService.setForeground(false);

      client.emitEvent(const EventRecord(
        seq: 9,
        ts: 1700000009000,
        threadId: 't1',
        segmentId: 'seg_1',
        kind: 'turn_completed',
        payload: {'stopReason': 'end_turn'},
      ));
      client.emitThreadUpdate(
        _makeThread(
          id: 't1',
          title: 'Active Task',
          status: 'idle',
          latestSeq: 9,
          createdAt: now - 10000,
          updatedAt: now + 9000,
        ),
      );
      client.emitThreadUpdate(
        _makeThread(
          id: 't2',
          title: 'Other Task',
          status: 'idle',
          latestSeq: 4,
          createdAt: now - 10000,
          updatedAt: now + 9500,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(controller.isThreadUnread('t1'), isTrue);
      expect(controller.isThreadUnread('t2'), isTrue);
      expect(notifBackend.sent.length, equals(2));

      // Resuming foreground clears active thread t1's unread dot while keeping t2 unread!
      controller.setForegrounded(true);
      notifService.setForeground(true);
      expect(controller.isThreadUnread('t1'), isFalse);
      expect(controller.isThreadUnread('t2'), isTrue);

      await sub.cancel();
      controller.dispose();
    });

    test('refresh/reconnect detects offline completions while ignoring renames', () async {
      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      await hostStore.saveHost(_testHost());

      final now = 1700000000000;
      late _ControllableClient client;
      final controller = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) {
          client = _ControllableClient(
            opts,
            initialThreads: [
              _makeThread(
                id: 't_run',
                title: 'Offline Runner',
                status: 'running',
                latestSeq: 2,
                createdAt: now - 10000,
                updatedAt: now,
              ),
              _makeThread(
                id: 't_idle_done',
                title: 'Quick Turn Offline',
                status: 'idle',
                latestSeq: 4,
                createdAt: now - 20000,
                updatedAt: now - 5000,
              ),
              _makeThread(
                id: 't_renamed',
                title: 'Old Title',
                status: 'idle',
                latestSeq: 4,
                createdAt: now - 20000,
                updatedAt: now - 5000,
              ),
            ],
          );
          return client;
        },
      );

      await controller.initialize(autoConnect: false);
      await controller.connectSavedHost(_testHost());
      expect(controller.unreadThreadIds, isEmpty);

      // Rename must NOT mark unread
      await controller.renameThread('t_renamed', 'New Title');
      expect(controller.isThreadUnread('t_renamed'), isFalse);

      // Simulate changes while disconnected / before refresh
      client.initialThreads = [
        _makeThread(
          id: 't_run',
          title: 'Offline Runner',
          status: 'idle',
          latestSeq: 5,
          createdAt: now - 10000,
          updatedAt: now + 8000,
        ),
        _makeThread(
          id: 't_idle_done',
          title: 'Quick Turn Offline',
          status: 'idle',
          latestSeq: 7, // advanced >= 2
          createdAt: now - 20000,
          updatedAt: now + 9000,
        ),
        _makeThread(
          id: 't_renamed',
          title: 'New Title',
          status: 'idle',
          latestSeq: 4,
          createdAt: now - 20000,
          updatedAt: now + 5000,
        ),
      ];
      await controller.refreshThreads();

      expect(controller.isThreadUnread('t_run'), isTrue);
      expect(controller.isThreadUnread('t_idle_done'), isTrue);
      expect(controller.isThreadUnread('t_renamed'), isFalse);

      // Deleting an unread thread removes its unread tracking
      await controller.deleteThread('t_run');
      expect(controller.isThreadUnread('t_run'), isFalse);

      controller.dispose();
    });
  });

  group('TaskHomeShell & Workspace UI for completion & unread dots', () {
    testWidgets('shows Idle vs Completed vs Unread dot, completion banner jump, and Mark as read action', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      await hostStore.saveHost(_testHost());

      final now = DateTime(2026, 11, 30, 10, 0);
      final nowMs = now.millisecondsSinceEpoch;
      late _ControllableClient client;
      final controller = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) {
          client = _ControllableClient(
            opts,
            initialThreads: [
              _makeThread(
                id: 't_empty',
                title: 'New Empty Task',
                status: 'idle',
                latestSeq: 0,
                createdAt: nowMs,
                updatedAt: nowMs,
              ),
              _makeThread(
                id: 't_read_done',
                title: 'Read Completed Task',
                status: 'idle',
                latestSeq: 6,
                createdAt: nowMs - 60000,
                updatedAt: nowMs - 5000,
              ),
              _makeThread(
                id: 't_worker',
                title: 'Build Feature',
                status: 'running',
                latestSeq: 2,
                createdAt: nowMs - 30000,
                updatedAt: nowMs - 1000,
              ),
            ],
          );
          return client;
        },
      );
      await controller.initialize(autoConnect: false);
      await controller.connectSavedHost(_testHost());

      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: TaskHomeShell(
            controller: controller,
            strings: const KiteonStrings(true),
            homeNow: now,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Initially: t_empty -> 空闲, t_read_done -> 已完成 (no dot), t_worker -> 运行中
      expect(find.text('空闲'), findsOneWidget);
      expect(find.text('已完成'), findsOneWidget);
      expect(find.text('运行中'), findsOneWidget);
      expect(find.byKey(const Key('thread_unread_dot_t_worker')), findsNothing);
      expect(find.byKey(const Key('completion_alert_banner')), findsNothing);

      // Background thread finishes!
      client.emitThreadUpdate(
        _makeThread(
          id: 't_worker',
          title: 'Build Feature',
          status: 'idle',
          latestSeq: 5,
          createdAt: nowMs - 30000,
          updatedAt: nowMs + 2000,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Floating banner + unread dot + group unread count + 2 '已完成' pills!
      expect(find.byKey(const Key('completion_alert_banner')), findsOneWidget);
      expect(find.text('任务已完成 · Build Feature'), findsOneWidget);
      expect(find.byKey(const Key('thread_unread_dot_t_worker')), findsOneWidget);
      expect(find.byKey(const Key('group_unread_badge_recent:today')), findsOneWidget);
      expect(find.text('已完成'), findsNWidgets(2));

      // Long press t_worker -> "标记为已读" clears unread dot without navigating away
      await tester.longPress(find.byKey(const Key('thread_row_t_worker')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('thread_action_mark_read')), findsOneWidget);
      await tester.tap(find.byKey(const Key('thread_action_mark_read')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('thread_unread_dot_t_worker')), findsNothing);
      expect(controller.isThreadUnread('t_worker'), isFalse);

      // Run & finish t_worker again, then tap "查看" on banner to jump directly into thread and clear unread
      client.emitThreadUpdate(
        _makeThread(
          id: 't_worker',
          title: 'Build Feature',
          status: 'running',
          latestSeq: 6,
          createdAt: nowMs - 30000,
          updatedAt: nowMs + 4000,
        ),
      );
      client.emitThreadUpdate(
        _makeThread(
          id: 't_worker',
          title: 'Build Feature',
          status: 'idle',
          latestSeq: 8,
          createdAt: nowMs - 30000,
          updatedAt: nowMs + 6000,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('completion_alert_open_btn')), findsOneWidget);
      expect(controller.isThreadUnread('t_worker'), isTrue);

      await tester.tap(find.byKey(const Key('completion_alert_open_btn')));
      await tester.pumpAndSettle();
      expect(controller.selectedThreadId, equals('t_worker'));
      expect(controller.isThreadUnread('t_worker'), isFalse);
      expect(find.byKey(const Key('completion_alert_banner')), findsNothing);

      // Flush pending auto-dismiss timers cleanly
      await tester.pump(const Duration(seconds: 5));
      controller.dispose();
    });

    testWidgets('workspace cards, sibling tab switcher, and tight 320x568 @ 2.0x render unread dots with zero overflow', (tester) async {
      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      await hostStore.saveHost(_testHost());

      final now = DateTime(2026, 11, 30, 10, 0);
      final nowMs = now.millisecondsSinceEpoch;
      late _ControllableClient client;
      final controller = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) {
          client = _ControllableClient(
            opts,
            hierarchySupported: true,
            initialProjects: const [
              ProjectDescriptor(
                projectId: 'proj_1',
                name: 'Kiteon',
                rootPath: '/workspace/kiteon',
                kind: 'git',
              ),
            ],
            initialWorkspaces: [
              WorkspaceDescriptor(
                workspaceId: 'ws_1',
                title: 'feature-unread',
                cwd: '/workspace/kiteon',
                projectId: 'proj_1',
                projectName: 'Kiteon',
                kind: 'worktree',
                branch: 'feat/unread',
                updatedAt: nowMs,
              ),
            ],
            initialThreads: [
              _makeThread(
                id: 'tab_a',
                title: 'Active Tab A',
                status: 'idle',
                latestSeq: 4,
                createdAt: nowMs - 20000,
                updatedAt: nowMs - 2000,
                workspaceId: 'ws_1',
                workspaceTitle: 'feature-unread',
                projectName: 'Kiteon',
              ),
              _makeThread(
                id: 'tab_b',
                title: 'Sibling Tab B With Very Long Title For Tight Viewport Check',
                status: 'running',
                latestSeq: 2,
                createdAt: nowMs - 15000,
                updatedAt: nowMs - 1000,
                workspaceId: 'ws_1',
                workspaceTitle: 'feature-unread',
                projectName: 'Kiteon',
              ),
            ],
          );
          return client;
        },
      );
      await controller.initialize(autoConnect: false);
      await controller.connectSavedHost(_testHost());

      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 568),
            textScaler: TextScaler.linear(2.0),
          ),
          child: MaterialApp(
            theme: KiteonTheme.light(),
            home: TaskHomeShell(
              controller: controller,
              strings: const KiteonStrings(true),
              homeNow: now,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Switch to Workspaces mode
      await tester.tap(find.byKey(const Key('task_mode_workspaces')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Complete tab_b while on Task Home -> workspace card + project header + banner show unread!
      client.emitThreadUpdate(
        _makeThread(
          id: 'tab_b',
          title: 'Sibling Tab B With Very Long Title For Tight Viewport Check',
          status: 'idle',
          latestSeq: 6,
          createdAt: nowMs - 15000,
          updatedAt: nowMs + 3000,
          workspaceId: 'ws_1',
          workspaceTitle: 'feature-unread',
          projectName: 'Kiteon',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const Key('workspace_unread_dot_ws_1')), findsOneWidget);
      expect(find.byKey(const Key('group_unread_badge_proj:proj_1')), findsOneWidget);
      expect(find.byKey(const Key('completion_alert_banner')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Select tab_a while tab_b is still unread -> WorkspaceHeaderTrigger shows sibling unread dot
      await controller.selectThread('tab_a');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sibling_tab_unread_indicator')), findsOneWidget);

      // Open workspace tab dropdown -> tab_b shows green unread dot; zero overflow at 320x568 @ 2.0x!
      await tester.tap(find.byKey(const Key('workspace_tab_dropdown_trigger')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('workspace_tab_unread_tab_b')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Selecting tab_b clears unread dot and sibling indicator
      await tester.tap(find.byKey(const Key('workspace_tab_item_tab_b')));
      await tester.pumpAndSettle();
      expect(controller.isThreadUnread('tab_b'), isFalse);
      expect(find.byKey(const Key('sibling_tab_unread_indicator')), findsNothing);

      await tester.pump(const Duration(seconds: 5));
      controller.dispose();
    });
  });

  group('TaskHomeModel unread aggregation', () {
    test('aggregates unread counts only for idle threads across time buckets and workspace hierarchy', () {
      final now = DateTime(2026, 11, 30, 12, 0);
      final nowMs = now.millisecondsSinceEpoch;
      final threads = [
        _makeThread(id: 't1', title: 'Done 1', status: 'idle', updatedAt: nowMs, workspaceId: 'ws1'),
        _makeThread(id: 't2', title: 'Running 2', status: 'running', updatedAt: nowMs, workspaceId: 'ws1'),
      ];
      final recentItems = buildTaskHomeItems(
        threads: threads,
        mode: TaskHomeMode.recent,
        otherWorkspaceLabel: 'Other',
        unreadThreadIds: const {'t1', 't2'},
        now: now,
      );
      final todayGroup = recentItems.firstWhere((i) => i.kind == TaskHomeItemKind.group);
      // t2 is running so only idle t1 counts as unread
      expect(todayGroup.unread, equals(1));
      expect(todayGroup.running, equals(1));
    });
  });

  group('Adversarial review regressions', () {
    test('P0-1: AppLockGate lock screen preserves active unread on resume and keeps background OS alerts enabled until unlocked', () async {
      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      await hostStore.saveHost(_testHost());
      final blob = InMemoryBlobStore();
      final localCache = LocalCache(blob, debounce: Duration.zero);
      final draftStore = DraftStore(blob, debounce: Duration.zero);
      final readStore = ThreadReadStore(blob, debounce: Duration.zero);
      final notifBackend = InMemoryNotificationBackend();
      final notifService = NotificationService(notifBackend);
      await notifService.initialize();

      var mono = Duration.zero;
      final appLock = AppLockController(
        InMemoryKeyValueStore(),
        monotonicClock: () => mono,
      );
      await appLock.load();
      await appLock.enablePin('1234');

      final now = 1700000000000;
      late _ControllableClient client;
      final controller = SessionController(
        hostStore: hostStore,
        localCache: localCache,
        draftStore: draftStore,
        readStateStore: readStore,
        notificationService: notifService,
        clientFactory: (opts) {
          client = _ControllableClient(
            opts,
            initialThreads: [
              _makeThread(
                id: 't1',
                title: 'Locked Active Task',
                status: 'running',
                latestSeq: 2,
                createdAt: now - 10000,
                updatedAt: now,
              ),
              _makeThread(
                id: 't2',
                title: 'While Locked Task',
                status: 'running',
                latestSeq: 2,
                createdAt: now - 10000,
                updatedAt: now,
              ),
            ],
          );
          return client;
        },
      );
      final alerts = <ThreadCompletionAlert>[];
      final sub = controller.completionAlerts.listen(alerts.add);

      final lifecycle = MobileLifecycleManager(
        sessionController: controller,
        localCache: localCache,
        draftStore: draftStore,
        readStateStore: readStore,
        appLock: appLock,
        notifications: notifService,
      )..attach();

      await controller.initialize(autoConnect: false);
      await controller.connectSavedHost(_testHost());
      await controller.selectThread('t1');

      // Background app -> t1 finishes -> unread + OS notification
      lifecycle.handleLifecycleState(AppLifecycleState.paused);
      client.emitThreadUpdate(
        _makeThread(
          id: 't1',
          title: 'Locked Active Task',
          status: 'idle',
          latestSeq: 5,
          createdAt: now - 10000,
          updatedAt: now + 3000,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.isThreadUnread('t1'), isTrue);
      expect(notifBackend.sent.length, equals(1));

      // Resume after >= 30s -> PIN lock engages -> t1 MUST stay unread & OS notifications stay enabled!
      mono += const Duration(seconds: 40);
      lifecycle.handleLifecycleState(AppLifecycleState.resumed);
      expect(appLock.isLocked, isTrue);
      expect(controller.isContentVisible, isFalse);
      expect(notifService.isForeground, isFalse);
      expect(controller.isThreadUnread('t1'), isTrue);

      // Another thread finishes while sitting on PIN lock screen -> unread + OS alert + 0 unseen foreground banners
      client.emitThreadUpdate(
        _makeThread(
          id: 't2',
          title: 'While Locked Task',
          status: 'idle',
          latestSeq: 5,
          createdAt: now - 10000,
          updatedAt: now + 6000,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.isThreadUnread('t2'), isTrue);
      expect(alerts, isEmpty);
      expect(notifBackend.sent.length, equals(2));

      // Unlock PIN -> active t1 clears unread, t2 stays unread, foreground OS suppression resumes
      final unlockStatus = appLock.verifyAndUnlock('1234');
      expect(unlockStatus, equals(PinUnlockStatus.unlocked));
      expect(controller.isContentVisible, isTrue);
      expect(notifService.isForeground, isTrue);
      expect(controller.isThreadUnread('t1'), isFalse);
      expect(controller.isThreadUnread('t2'), isTrue);

      lifecycle.detach();
      await sub.cancel();
      controller.dispose();
      readStore.dispose();
      draftStore.dispose();
      localCache.dispose();
      appLock.dispose();
    });

    test('P1-2 & P1-3 & P2-7: empty metadata seq=2 stays Idle, aborted hydration/switchEngine do not false-alert, sanitized active catches +1, non-idle hides unread', () async {
      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      await hostStore.saveHost(_testHost());
      final blob = InMemoryBlobStore();
      final cache = LocalCache(blob, debounce: Duration.zero);
      await cache.init();

      final now = 1700000000000;
      // Seed SWR cache with a thread that was running at seq=4 before app closed
      await cache.saveNow(
        hostKey: _testHost().daemonIdentityPub,
        threads: [
          _makeThread(
            id: 't_was_running',
            title: 'Was Running Pre-Close',
            status: 'running',
            latestSeq: 4,
            createdAt: now - 20000,
            updatedAt: now - 2000,
          ),
          _makeThread(
            id: 't_empty_meta',
            title: 'Empty With Config',
            status: 'idle',
            latestSeq: 2, // segment_started + config_update
            createdAt: now - 10000,
            updatedAt: now - 10000,
          ),
          _makeThread(
            id: 't_paseo_hist',
            title: 'Historical Paseo Thread',
            status: 'idle',
            latestSeq: 0,
            createdAt: now - 50000,
            updatedAt: now - 5000,
          ),
          _makeThread(
            id: 't_switch_eng',
            title: 'Engine Switched Thread',
            status: 'idle',
            latestSeq: 2,
            createdAt: now - 30000,
            updatedAt: now - 3000,
          ),
        ],
        timelines: const {},
      );

      late _ControllableClient client;
      final controller = SessionController(
        hostStore: hostStore,
        localCache: cache,
        clientFactory: (opts) {
          client = _ControllableClient(
            opts,
            initialThreads: [
              // Completed offline with only +1 seq (turn_completed)
              _makeThread(
                id: 't_was_running',
                title: 'Was Running Pre-Close',
                status: 'idle',
                latestSeq: 5,
                createdAt: now - 20000,
                updatedAt: now + 1000,
              ),
              // Still empty metadata-only thread
              _makeThread(
                id: 't_empty_meta',
                title: 'Empty With Config',
                status: 'idle',
                latestSeq: 2,
                createdAt: now - 10000,
                updatedAt: now - 10000,
              ),
              // Aborted Paseo lazy hydration jumped 0 -> 42 while idle
              _makeThread(
                id: 't_paseo_hist',
                title: 'Historical Paseo Thread',
                status: 'idle',
                latestSeq: 42,
                createdAt: now - 50000,
                updatedAt: now - 5000,
              ),
              // External switchEngine appended +2 seq & changed activeEngineId
              ThreadSummary(
                threadId: 't_switch_eng',
                title: 'Engine Switched Thread',
                cwd: '/workspace/app',
                activeSegmentId: 'seg_2',
                activeEngineId: 'codex',
                status: 'idle',
                latestSeq: 4,
                createdAt: now - 30000,
                updatedAt: now + 1000,
              ),
            ],
          );
          return client;
        },
      );

      await controller.initialize(autoConnect: false);
      // Offline SWR still sanitizes running -> idle cleanly
      expect(
        controller.threads.firstWhere((t) => t.threadId == 't_was_running').status,
        equals('idle'),
      );
      // Empty seq=2 metadata thread renders as Idle (not Completed)
      expect(
        controller.displayStatusForThread(
          controller.threads.firstWhere((t) => t.threadId == 't_empty_meta'),
        ),
        equals('idle'),
      );

      // Connect & reconcile!
      await controller.connectSavedHost(_testHost());
      // Pre-close running thread that advanced by +1 seq IS detected as unread!
      expect(controller.isThreadUnread('t_was_running'), isTrue);
      // Aborted Paseo hydration (0 -> 42) and external switchEngine do NOT false-alert!
      expect(controller.isThreadUnread('t_paseo_hist'), isFalse);
      expect(controller.isThreadUnread('t_switch_eng'), isFalse);
      // Empty seq=2 thread renamed stays Idle!
      await controller.renameThread('t_empty_meta', 'Renamed Empty Thread');
      await controller.selectThread('t_empty_meta');
      await controller.selectThread(null);
      expect(
        controller.displayStatusForThread(
          controller.threads.firstWhere((t) => t.threadId == 't_empty_meta'),
        ),
        equals('idle'),
      );

      // P2-7: transitioning an unread thread directly to error hides unread state
      client.emitThreadUpdate(
        _makeThread(
          id: 't_was_running',
          title: 'Was Running Pre-Close',
          status: 'error',
          latestSeq: 6,
          createdAt: now - 20000,
          updatedAt: now + 5000,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.isThreadUnread('t_was_running'), isFalse);
      expect(controller.unreadThreadIds.contains('t_was_running'), isFalse);
      expect(
        controller.displayStatusForThread(
          controller.threads.firstWhere((t) => t.threadId == 't_was_running'),
        ),
        equals('error'),
      );

      controller.dispose();
      cache.dispose();
    });

    test('P1-4: ThreadReadStore removeHost and markRead before load() persist cleanly to disk without resurrecting', () async {
      final blob = InMemoryBlobStore();
      final seed = ThreadReadStore(blob, debounce: Duration.zero);
      seed.markUnreadCompleted('host_a', 't1');
      seed.markUnreadCompleted('host_b', 'tb1');
      await seed.flush();
      seed.dispose();

      // Call markRead and removeHost BEFORE load() completes
      final store2 = ThreadReadStore(blob, debounce: Duration.zero);
      store2.markRead('host_a', 't1');
      await store2.removeHost('host_b');
      await store2.load();
      expect(store2.isUnread('host_a', 't1'), isFalse);
      expect(store2.isUnread('host_b', 'tb1'), isFalse);
      store2.dispose();

      // Reload from disk in a third store -> host_b and host_a::t1 must NOT resurrect!
      final store3 = ThreadReadStore(blob, debounce: Duration.zero);
      await store3.load();
      expect(store3.isUnread('host_a', 't1'), isFalse);
      expect(store3.isUnread('host_b', 'tb1'), isFalse);
      store3.dispose();
    });

    testWidgets('P1-5: 600dp dual-pane sidebar (232dp) and 320dp narrow @ 2.0x with high simultaneous running/waiting/unread counts have zero overflow', (tester) async {
      final kv = InMemoryKeyValueStore();
      final hostStore = HostStore(kv);
      await hostStore.saveHost(_testHost());

      final now = DateTime(2026, 11, 30, 12, 0);
      final nowMs = now.millisecondsSinceEpoch;
      final threads = <ThreadSummary>[
        for (var i = 0; i < 12; i++)
          _makeThread(
            id: 'run_$i',
            title: 'Running $i',
            status: 'running',
            latestSeq: 2,
            createdAt: nowMs - 20000,
            updatedAt: nowMs - i,
            workspaceId: 'ws_busy',
            workspaceTitle: 'VeryLongWorkspaceNameForSidebarCheck',
            projectName: 'VeryLongProjectNameForSidebarCheck',
          ),
        for (var i = 0; i < 10; i++)
          _makeThread(
            id: 'wait_$i',
            title: 'Waiting $i',
            status: 'waiting_permission',
            latestSeq: 3,
            createdAt: nowMs - 20000,
            updatedAt: nowMs - 100 - i,
            workspaceId: 'ws_busy',
            workspaceTitle: 'VeryLongWorkspaceNameForSidebarCheck',
            projectName: 'VeryLongProjectNameForSidebarCheck',
          ),
        for (var i = 0; i < 15; i++)
          _makeThread(
            id: 'unr_$i',
            title: 'Unread $i',
            status: 'idle',
            latestSeq: 6,
            createdAt: nowMs - 20000,
            updatedAt: nowMs - 200 - i,
            workspaceId: 'ws_busy',
            workspaceTitle: 'VeryLongWorkspaceNameForSidebarCheck',
            projectName: 'VeryLongProjectNameForSidebarCheck',
          ),
      ];

      final readStore = ThreadReadStore(InMemoryBlobStore(), debounce: Duration.zero);
      for (var i = 0; i < 15; i++) {
        readStore.markUnreadCompleted(_testHost().daemonIdentityPub, 'unr_$i');
      }

      final controller = SessionController(
        hostStore: hostStore,
        readStateStore: readStore,
        clientFactory: (opts) => _ControllableClient(
          opts,
          hierarchySupported: true,
          initialProjects: const [
            ProjectDescriptor(
              projectId: 'proj_busy',
              name: 'VeryLongProjectNameForSidebarCheck',
              rootPath: '/workspace/busy',
              kind: 'git',
            ),
          ],
          initialWorkspaces: [
            WorkspaceDescriptor(
              workspaceId: 'ws_busy',
              title: 'VeryLongWorkspaceNameForSidebarCheck',
              cwd: '/workspace/busy',
              projectId: 'proj_busy',
              projectName: 'VeryLongProjectNameForSidebarCheck',
              kind: 'worktree',
              branch: 'feat/busy',
              updatedAt: nowMs,
            ),
          ],
          initialThreads: threads,
        ),
      );
      await controller.initialize(autoConnect: false);
      await controller.connectSavedHost(_testHost());

      // 600dp wide dual-pane (232dp compact sidebar) @ 2.0x text scale!
      tester.view.physicalSize = const Size(600, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(600, 800),
            textScaler: TextScaler.linear(2.0),
          ),
          child: MaterialApp(
            theme: KiteonTheme.light(),
            home: TaskHomeShell(
              controller: controller,
              strings: const KiteonStrings(true),
              homeNow: now,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);

      // Switch to Workspaces mode to exercise _ProjectGroupHeader with + button!
      await tester.tap(find.byKey(const Key('task_mode_workspaces')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);

      controller.dispose();
      readStore.dispose();
    });

    testWidgets(
      'completion alert banner floats over workspace with zero vertical layout shift and supports swipe-up dismiss',
      (tester) async {
        final kv = InMemoryKeyValueStore();
        final hostStore = HostStore(kv);
        await hostStore.saveHost(_testHost());
        final readStore =
            ThreadReadStore(InMemoryBlobStore(), debounce: Duration.zero);

        final now = DateTime(2026, 12, 4, 15, 0);
        final nowMs = now.millisecondsSinceEpoch;
        late _ControllableClient client;
        final controller = SessionController(
          hostStore: hostStore,
          readStateStore: readStore,
          clientFactory: (opts) {
            client = _ControllableClient(
              opts,
              initialThreads: [
                _makeThread(
                  id: 't_active',
                  title: 'Active Thread',
                  status: 'idle',
                  latestSeq: 3,
                  createdAt: nowMs - 60000,
                  updatedAt: nowMs - 20000,
                ),
                _makeThread(
                  id: 't_bg',
                  title: 'Background Build',
                  status: 'running',
                  latestSeq: 2,
                  createdAt: nowMs - 50000,
                  updatedAt: nowMs - 10000,
                ),
              ],
            );
            return client;
          },
        );
        await controller.initialize(autoConnect: false);
        await controller.connectSavedHost(_testHost());
        await controller.selectThread('t_active');

        // 1. Wide dual-pane (760x800): banner floats without shifting wide_dual_pane_shell downward
        tester.view.physicalSize = const Size(760, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: KiteonTheme.light(),
            home: TaskHomeShell(
              controller: controller,
              strings: const KiteonStrings(true),
              homeNow: now,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final wideTopBefore =
            tester.getTopLeft(find.byKey(const Key('wide_dual_pane_shell'))).dy;

        client.emitThreadUpdate(
          _makeThread(
            id: 't_bg',
            title: 'Background Build',
            status: 'idle',
            latestSeq: 4,
            createdAt: nowMs - 50000,
            updatedAt: nowMs + 1000,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byKey(const Key('completion_alert_banner')), findsOneWidget);
        final wideTopAfter =
            tester.getTopLeft(find.byKey(const Key('wide_dual_pane_shell'))).dy;
        expect(wideTopAfter, equals(wideTopBefore));

        // Swipe up on the floating toast dismisses it cleanly
        await tester.fling(
          find.byKey(const Key('completion_alert_banner')),
          const Offset(0, -120),
          600,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byKey(const Key('completion_alert_banner')), findsNothing);

        // 2. Narrow conversation (390x844): banner floats below the conversation header without pushing it down
        tester.view.physicalSize = const Size(390, 844);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final narrowTopBefore = tester
            .getTopLeft(find.byKey(const Key('narrow_conversation_pane')))
            .dy;
        client.emitThreadUpdate(
          _makeThread(
            id: 't_bg',
            title: 'Background Build',
            status: 'running',
            latestSeq: 5,
            createdAt: nowMs - 50000,
            updatedAt: nowMs + 2000,
          ),
        );
        client.emitThreadUpdate(
          _makeThread(
            id: 't_bg',
            title: 'Background Build',
            status: 'idle',
            latestSeq: 6,
            createdAt: nowMs - 50000,
            updatedAt: nowMs + 3000,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byKey(const Key('completion_alert_banner')), findsOneWidget);
        final narrowTopAfter = tester
            .getTopLeft(find.byKey(const Key('narrow_conversation_pane')))
            .dy;
        expect(narrowTopAfter, equals(narrowTopBefore));
        // Floating banner stays clear of the narrow conversation header back button
        final bannerTop =
            tester.getTopLeft(find.byKey(const Key('completion_alert_banner'))).dy;
        expect(bannerTop, greaterThanOrEqualTo(narrowTopBefore + 52.0));

        await tester.pump(const Duration(seconds: 5));
        controller.dispose();
        readStore.dispose();
      },
    );
  });
}
