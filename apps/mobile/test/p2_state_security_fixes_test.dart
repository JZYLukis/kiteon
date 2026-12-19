import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/core/external_quota.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/notify/notification_service.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/lifecycle_manager.dart';
import 'package:kiteon_mobile/state/local_cache.dart';
import 'package:kiteon_mobile/state/network_monitor.dart';
import 'package:kiteon_mobile/state/read_state_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';

class _ScriptedClient extends DemoKiteonClient {
  _ScriptedClient(
    super.options, {
    this.onConnect,
    this.onListThreads,
    this.onCreateThread,
    this.onSendPrompt,
    this.capabilitiesOverride,
    List<ThreadSummary>? initialThreads,
  }) : _initialThreads = initialThreads;

  final Future<ServerReadyInfo> Function(KiteonClientOptions opts)? onConnect;
  final Future<List<ThreadSummary>> Function()? onListThreads;
  final Future<ThreadSummary> Function(String cwd)? onCreateThread;
  final Future<void> Function(
    String threadId,
    String text,
    String? clientMessageId,
    List<PromptImageAttachment> attachments,
  )? onSendPrompt;
  final BackendCapabilitiesSnapshot? capabilitiesOverride;
  final List<ThreadSummary>? _initialThreads;

  final StreamController<EventRecord> _eventsCtrl =
      StreamController<EventRecord>.broadcast();
  final StreamController<ThreadSummary> _threadUpdatesCtrl =
      StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _threadDeletesCtrl =
      StreamController<String>.broadcast();

  @override
  Stream<EventRecord> get events => _eventsCtrl.stream;

  @override
  Stream<ThreadSummary> get threadUpdates => _threadUpdatesCtrl.stream;

  @override
  Stream<String> get threadDeletes => _threadDeletesCtrl.stream;

  void emitEvent(EventRecord ev) {
    if (!_eventsCtrl.isClosed) _eventsCtrl.add(ev);
  }

  void emitThreadUpdated(ThreadSummary thread) {
    if (!_threadUpdatesCtrl.isClosed) _threadUpdatesCtrl.add(thread);
  }

  void emitThreadDeleted(String threadId) {
    if (!_threadDeletesCtrl.isClosed) _threadDeletesCtrl.add(threadId);
  }

  @override
  Future<ServerReadyInfo> connect() async {
    if (onConnect != null) {
      await onConnect!(options);
    }
    return super.connect();
  }

  @override
  Future<BackendCapabilitiesSnapshot?> getCapabilities() async {
    return capabilitiesOverride ?? await super.getCapabilities();
  }

  @override
  Future<List<ThreadSummary>> listThreads() async {
    if (onListThreads != null) return onListThreads!();
    if (_initialThreads != null) return List.of(_initialThreads);
    return super.listThreads();
  }

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    final matching = _initialThreads?.where((t) => t.threadId == threadId).firstOrNull;
    if (matching != null || onCreateThread != null || onListThreads != null) {
      final summary = matching ?? _summary(threadId);
      return SyncBatch(
        threadId: threadId,
        thread: summary,
        segments: const [],
        events: afterSeq >= 1
            ? const []
            : [
                EventRecord(
                  seq: 1,
                  ts: 1000,
                  threadId: threadId,
                  segmentId: summary.activeSegmentId,
                  kind: 'user_message',
                  payload: const {'text': 'Init'},
                ),
                if (summary.status == 'idle')
                  EventRecord(
                    seq: 2,
                    ts: 1001,
                    threadId: threadId,
                    segmentId: summary.activeSegmentId,
                    kind: 'turn_completed',
                    payload: const {'stopReason': 'end_turn'},
                  ),
              ],
        pendingPermissions: const [],
        config: const SessionConfigSnapshot(
          configOptions: [],
          availableCommands: [],
        ),
        latestSeq: summary.status == 'idle' ? 2 : 1,
        hasOlder: false,
        syncEpoch: 'ep_scripted',
      );
    }
    return super.subscribeThread(
      threadId,
      afterSeq: afterSeq,
      syncEpoch: syncEpoch,
    );
  }

  @override
  Future<void> deleteThread(String threadId) async {
    if (_initialThreads != null || onListThreads != null) {
      _initialThreads?.removeWhere((t) => t.threadId == threadId);
      return;
    }
    await super.deleteThread(threadId);
  }

  @override
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    if (onCreateThread != null) return onCreateThread!(cwd);
    return super.createThread(
      cwd: cwd,
      engineId: engineId,
      modelId: modelId,
      title: title,
      workspaceId: workspaceId,
    );
  }

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    String? clientMessageId,
    List<PromptImageAttachment> attachments = const [],
    String? delivery,
  }) async {
    if (onSendPrompt != null) {
      await onSendPrompt!(threadId, text, clientMessageId, attachments);
      return;
    }
    await super.sendPrompt(
      threadId,
      text,
      clientMessageId: clientMessageId,
      attachments: attachments,
    );
  }

  @override
  Future<void> replyPermission({
    required String threadId,
    required String requestId,
    required String outcome,
    String? optionId,
    Map<String, Object?>? answers,
    Map<String, Object?>? updatedInput,
    String? message,
  }) async {
    if (_initialThreads != null || onListThreads != null) {
      return;
    }
    await super.replyPermission(
      threadId: threadId,
      requestId: requestId,
      outcome: outcome,
      optionId: optionId,
      answers: answers,
      updatedInput: updatedInput,
      message: message,
    );
  }

  @override
  Future<void> dispose() async {
    await _eventsCtrl.close();
    await _threadUpdatesCtrl.close();
    await _threadDeletesCtrl.close();
    await super.dispose();
  }
}

class _StaticNetworkMonitor extends NetworkMonitor {
  _StaticNetworkMonitor(this._transport);
  final NetworkTransportType _transport;

  @override
  Stream<NetworkChangeEvent> get changes => const Stream.empty();

  @override
  NetworkTransportType get currentTransport => _transport;

  @override
  Future<NetworkTransportType> queryCurrentTransport() async => _transport;
}

class _GateKvStore implements SecureKeyValueStore {
  _GateKvStore({
    this.readGate,
    this.throwOnRead = false,
    Map<String, String>? initial,
  }) {
    if (initial != null) _data.addAll(initial);
  }

  final Map<String, String> _data = {};
  Completer<void>? readGate;
  bool throwOnRead;
  int readCount = 0;

  @override
  Future<String?> read(String key) async {
    readCount += 1;
    if (readGate != null) {
      await readGate!.future;
    }
    if (throwOnRead) {
      throw StateError('Transient secure read error');
    }
    return _data[key];
  }

  @override
  Future<void> write(String key, String value) async {
    _data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _data.remove(key);
  }
}

class _FailingHintBlobStore extends InMemoryBlobStore {
  _FailingHintBlobStore({this.failWrite = false});

  bool failWrite;
  bool failRead = false;

  @override
  Future<String?> read(String key) async {
    if (failRead) throw StateError('Hint read error');
    return super.read(key);
  }

  @override
  Future<void> write(String key, String content) async {
    if (failWrite) throw StateError('Hint write error');
    await super.write(key, content);
  }
}

class _TransientReadFailBlobStore extends InMemoryBlobStore {
  bool failNextHostRead = false;

  @override
  Future<String?> read(String key) async {
    if (failNextHostRead && key.startsWith('swr_host_')) {
      failNextHostRead = false;
      throw const FileSystemException('Simulated transient read failure');
    }
    return super.read(key);
  }
}

class _HangingKvStore implements SecureKeyValueStore {
  @override
  Future<String?> read(String key) => Completer<String?>().future;

  @override
  Future<void> write(String key, String value) => Completer<void>().future;

  @override
  Future<void> delete(String key) => Completer<void>().future;
}

BackendCapabilitiesSnapshot _capsWithSemantics(ThreadDeleteSemantics semantics) {
  const nativeMap = BackendCapabilitiesMap(
    compliantAccess: CapabilityItemStatus(level: CapabilitySupportLevel.native),
    sessionCrud: CapabilityItemStatus(level: CapabilitySupportLevel.native),
    turnStreaming: CapabilityItemStatus(level: CapabilitySupportLevel.native),
    losslessSync: CapabilityItemStatus(level: CapabilitySupportLevel.native),
    liveDesktopContinuity:
        CapabilityItemStatus(level: CapabilitySupportLevel.native),
    processTransparency:
        CapabilityItemStatus(level: CapabilitySupportLevel.native),
    structuredDiff: CapabilityItemStatus(level: CapabilitySupportLevel.native),
    permissionApproval:
        CapabilityItemStatus(level: CapabilitySupportLevel.native),
    runtimeControls: CapabilityItemStatus(level: CapabilitySupportLevel.native),
    imageAttachments: CapabilityItemStatus(level: CapabilitySupportLevel.native),
    historyPagination:
        CapabilityItemStatus(level: CapabilitySupportLevel.native),
    commandsAndContext:
        CapabilityItemStatus(level: CapabilitySupportLevel.native),
    workspaceHierarchy:
        CapabilityItemStatus(level: CapabilitySupportLevel.native),
    crossEngineHandoff:
        CapabilityItemStatus(level: CapabilitySupportLevel.native),
    providerUsage: CapabilityItemStatus(level: CapabilitySupportLevel.native),
  );
  return BackendCapabilitiesSnapshot(
    schemaVersion: 1,
    backendId: semantics == ThreadDeleteSemantics.archive ? 'paseo' : 'acp',
    displayName: 'Test Backend',
    continuityMode: BackendContinuityMode.liveDesktop,
    protocolSummary: 'Test',
    deleteSemantics: semantics,
    capabilities: nativeMap,
  );
}

ThreadSummary _summary(
  String id, {
  String title = 'Task',
  String status = 'idle',
  int latestSeq = 1,
  int updatedAt = 1000,
}) =>
    ThreadSummary(
      threadId: id,
      title: title,
      cwd: '/repo',
      activeSegmentId: 'seg_$id',
      activeEngineId: 'agy',
      status: status,
      latestSeq: latestSeq,
      createdAt: 500,
      updatedAt: updatedAt,
    );

void main() {
  group('§4.1-1b Relay client-limit & pre-auth UNAUTHORIZED resilience', () {
    const lanUrl = 'ws://192.168.1.50:8765/ws';
    const relayUrl = 'wss://relay.example.com/c/ch1';

    test(
        'Relay channel client cap and pre-auth relay UNAUTHORIZED do not halt reconnect or abort LAN fallback',
        () async {
      final host = HostProfile(
        daemonId: 'd_relay_auth',
        daemonName: 'Relay Auth Host',
        url: lanUrl,
        relayUrl: relayUrl,
        daemonIdentityPub: toBase64Url(randomBytes(32)),
        addedAt: 100,
      );
      final hostStore = HostStore(InMemoryKeyValueStore());
      await hostStore.saveHost(host);

      // 1. Cellular Relay-first hits "Too many clients connected to relay channel"
      // -> MUST fall back to LAN and succeed!
      final triedUrls1 = <String>[];
      final ctrlFallback = SessionController(
        hostStore: hostStore,
        networkMonitor: _StaticNetworkMonitor(NetworkTransportType.cellular),
        autoReconnectDelays: const [Duration(seconds: 5)],
        clientFactory: (opts) => _ScriptedClient(
          opts,
          onConnect: (o) async {
            triedUrls1.add(o.url);
            if (o.url == relayUrl) {
              throw KiteonClientException(
                'Too many clients connected to relay channel',
                code: 'UNAUTHORIZED',
              );
            }
            return ServerReadyInfo(
              daemonId: host.daemonId,
              daemonName: host.daemonName,
              paired: true,
            );
          },
        ),
      );
      addTearDown(ctrlFallback.dispose);
      await ctrlFallback.initialize(autoConnect: false);
      expect(await ctrlFallback.connectSavedHost(host), isTrue);
      expect(triedUrls1, equals([relayUrl, lanUrl]));
      expect(ctrlFallback.activeTransport, equals(ActiveTransportKind.lan));

      // 2. Both LAN (unreachable) and Relay ("Too many clients connected to relay channel"
      // or generic pre-auth relay UNAUTHORIZED) fail -> canResumeReconnect stays TRUE!
      for (final relayMsg in [
        'Too many clients connected to relay channel',
        'Invalid or missing relay access token',
        'Relay slot rejected before daemon proof',
      ]) {
        final tried = <String>[];
        final ctrlRetry = SessionController(
          hostStore: hostStore,
          networkMonitor: _StaticNetworkMonitor(NetworkTransportType.cellular),
          autoReconnectDelays: const [Duration(seconds: 5)],
          clientFactory: (opts) => _ScriptedClient(
            opts,
            onConnect: (o) async {
              tried.add(o.url);
              if (o.url == relayUrl) {
                throw KiteonClientException(relayMsg, code: 'UNAUTHORIZED');
              }
              throw KiteonClientException('Connection refused',
                  code: 'CONNECT_FAILED');
            },
          ),
        );
        await ctrlRetry.initialize(autoConnect: false);
        expect(await ctrlRetry.connectSavedHost(host), isFalse);
        expect(tried, equals([relayUrl, lanUrl]),
            reason: 'Pre-auth relay UNAUTHORIZED ($relayMsg) must still try LAN');
        expect(ctrlRetry.canResumeReconnect, isTrue,
            reason:
                'Pre-auth relay UNAUTHORIZED ($relayMsg) must NOT set _haltedByAuthError');
        ctrlRetry.dispose();
      }

      // 3. Authenticated daemon-level revocation/identity mismatch over Relay MUST still halt
      final ctrlRevoked = SessionController(
        hostStore: hostStore,
        networkMonitor: _StaticNetworkMonitor(NetworkTransportType.cellular),
        autoReconnectDelays: const [Duration(seconds: 5)],
        clientFactory: (opts) => _ScriptedClient(
          opts,
          onConnect: (o) async {
            if (o.url == relayUrl) {
              throw KiteonClientException(
                'Client identity revoked',
                code: 'UNAUTHORIZED',
              );
            }
            throw KiteonClientException('Connection refused',
                code: 'CONNECT_FAILED');
          },
        ),
      );
      await ctrlRevoked.initialize(autoConnect: false);
      expect(await ctrlRevoked.connectSavedHost(host), isFalse);
      expect(ctrlRevoked.canResumeReconnect, isFalse);
      ctrlRevoked.dispose();
    });
  });

  group('§4.9-1a Send queue durability & clientMessageId idempotency', () {
    test(
        'Queued item stays persisted while sendPrompt is in-flight, passes clientMessageId, and deletes only after confirmation',
        () async {
      final host = HostProfile(
        daemonId: 'd_q',
        daemonName: 'Queue Host',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_q_1',
        addedAt: 100,
      );
      final hostStore = HostStore(InMemoryKeyValueStore());
      await hostStore.saveHost(host);

      final blob = InMemoryBlobStore();
      final queueStore = SendQueueStore(blob);
      await queueStore.load();

      final sendGate = Completer<void>();
      final sendStarted = Completer<void>();
      final seenClientIds = <String?>[];

      final ctrl = SessionController(
        hostStore: hostStore,
        sendQueueStore: queueStore,
        clientFactory: (opts) => _ScriptedClient(
          opts,
          initialThreads: [_summary('t1', status: 'idle')],
          onSendPrompt: (tid, text, clientMessageId, atts) async {
            seenClientIds.add(clientMessageId);
            if (!sendStarted.isCompleted) sendStarted.complete();
            await sendGate.future;
          },
        ),
      );
      addTearDown(ctrl.dispose);

      await ctrl.initialize(autoConnect: false);
      await ctrl.connectSavedHost(host);
      await ctrl.selectThread('t1');

      final queued = await ctrl.enqueuePrompt('Durable prompt');
      expect(queued, isNotNull);
      expect(queued!.clientMessageId, isNotEmpty);

      // Drain starts sendPrompt -> wait until RPC is in-flight
      final drainFuture = ctrl.triggerQueueDrain('t1');
      await sendStarted.future;

      // While sendPrompt is STILL in-flight, disk blob MUST still retain the item!
      expect(queueStore.itemsFor(host.daemonIdentityPub, 't1').length, equals(1));
      final reloadedMidFlight = SendQueueStore(blob);
      await reloadedMidFlight.load();
      final recovered = reloadedMidFlight.itemsFor(host.daemonIdentityPub, 't1');
      expect(recovered.length, equals(1));
      expect(recovered.first.clientMessageId, equals(queued.clientMessageId));
      reloadedMidFlight.dispose();

      // Confirm sendPrompt -> item is removed from store and disk, and clientMessageId was passed
      sendGate.complete();
      await drainFuture;
      expect(seenClientIds, equals([queued.clientMessageId]));
      expect(queueStore.itemsFor(host.daemonIdentityPub, 't1'), isEmpty);
      final reloadedAfter = SendQueueStore(blob);
      await reloadedAfter.load();
      expect(reloadedAfter.itemsFor(host.daemonIdentityPub, 't1'), isEmpty);
      reloadedAfter.dispose();
    });
  });

  group('§4.9-6, §4.9-9a/c/d, §4.11-2 SessionController sync, lifecycle & createThread',
      () {
    test(
        'Authoritative sync diff cleans unselected/unpinned deleted threads and preserves archive drafts/queue',
        () async {
      final host = HostProfile(
        daemonId: 'd_sync',
        daemonName: 'Sync Host',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_sync_1',
        addedAt: 100,
      );
      final hostStore = HostStore(InMemoryKeyValueStore());
      await hostStore.saveHost(host);

      final blob = InMemoryBlobStore();
      final drafts = DraftStore(blob, debounce: Duration.zero);
      final queue = SendQueueStore(blob);
      final readStore = ThreadReadStore(blob, debounce: Duration.zero);
      await drafts.load();
      await queue.load();
      await readStore.load();

      var threadsOnServer = [
        _summary('t_sel', updatedAt: 5000),
        _summary('t_pin', updatedAt: 4000),
        _summary('t_del', updatedAt: 3000),
      ];

      final ctrl = SessionController(
        hostStore: hostStore,
        draftStore: drafts,
        sendQueueStore: queue,
        readStateStore: readStore,
        clientFactory: (opts) => _ScriptedClient(
          opts,
          capabilitiesOverride:
              _capsWithSemantics(ThreadDeleteSemantics.delete),
          onListThreads: () async => List.of(threadsOnServer),
        ),
      );
      addTearDown(ctrl.dispose);

      await ctrl.initialize(autoConnect: false);
      await ctrl.connectSavedHost(host);
      await ctrl.selectThread('t_sel');
      await ctrl.setPinnedPaneThreads(['t_pin']);

      drafts.setDraft(host.daemonIdentityPub, 't_del', 'stale draft');
      await queue.enqueue(
        hostKey: host.daemonIdentityPub,
        threadId: 't_del',
        text: 'stale queued',
      );
      readStore.markUnreadCompleted(host.daemonIdentityPub, 't_del');

      // Remove unselected, unpinned t_del from server -> diff cleans up its local state!
      threadsOnServer = [
        _summary('t_sel', updatedAt: 5000),
        _summary('t_pin', updatedAt: 4000),
      ];
      await ctrl.refreshThreads();
      expect(drafts.draftFor(host.daemonIdentityPub, 't_del'), isEmpty);
      expect(queue.itemsFor(host.daemonIdentityPub, 't_del'), isEmpty);
      expect(readStore.isUnread(host.daemonIdentityPub, 't_del'), isFalse);
      expect(ctrl.selectedThreadId, equals('t_sel'));
      expect(ctrl.pinnedPaneThreadIds, contains('t_pin'));

      // Archive semantics: deleteThread preserves unsent drafts & queue while removing thread + unread
      final archHost = HostProfile(
        daemonId: 'd_arch',
        daemonName: 'Archive Host',
        url: 'ws://127.0.0.1:8766/ws',
        daemonIdentityPub: 'pub_arch_1',
        addedAt: 200,
      );
      await hostStore.saveHost(archHost);
      final archCtrl = SessionController(
        hostStore: hostStore,
        draftStore: drafts,
        sendQueueStore: queue,
        readStateStore: readStore,
        clientFactory: (opts) => _ScriptedClient(
          opts,
          capabilitiesOverride:
              _capsWithSemantics(ThreadDeleteSemantics.archive),
          initialThreads: [_summary('t_arch', updatedAt: 2000)],
        ),
      );
      addTearDown(archCtrl.dispose);
      await archCtrl.initialize(autoConnect: false);
      await archCtrl.connectSavedHost(archHost);
      drafts.setDraft(archHost.daemonIdentityPub, 't_arch', 'keep on archive');
      await queue.enqueue(
        hostKey: archHost.daemonIdentityPub,
        threadId: 't_arch',
        text: 'queued on archive',
      );
      readStore.markUnreadCompleted(archHost.daemonIdentityPub, 't_arch');

      expect(await archCtrl.deleteThread('t_arch'), isTrue);
      expect(archCtrl.threads, isEmpty);
      expect(readStore.isUnread(archHost.daemonIdentityPub, 't_arch'), isFalse);
      expect(drafts.draftFor(archHost.daemonIdentityPub, 't_arch'),
          equals('keep on archive'));
      expect(queue.itemsFor(archHost.daemonIdentityPub, 't_arch').length,
          equals(1));
    });

    test(
        'refreshThreads preserves newer live _onThreadUpdated and _onThreadDeleted received while listThreads is in-flight',
        () async {
      final host = HostProfile(
        daemonId: 'd_race',
        daemonName: 'Race Host',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_race_refresh',
        addedAt: 100,
      );
      final hostStore = HostStore(InMemoryKeyValueStore());
      await hostStore.saveHost(host);

      final refreshStarted = Completer<void>();
      final refreshGate = Completer<List<ThreadSummary>>();
      var initialCall = true;
      late _ScriptedClient client;

      final ctrl = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) {
          client = _ScriptedClient(
            opts,
            onListThreads: () {
              if (initialCall) {
                initialCall = false;
                return Future.value([
                  _summary('t1', title: 'Old', latestSeq: 2, updatedAt: 1000),
                  _summary('t2', title: 'ToDelete', latestSeq: 1, updatedAt: 900),
                ]);
              }
              if (!refreshStarted.isCompleted) refreshStarted.complete();
              return refreshGate.future;
            },
          );
          return client;
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize(autoConnect: false);
      await ctrl.connectSavedHost(host);

      final refreshFuture = ctrl.refreshThreads();
      await refreshStarted.future;

      // While listThreads() is in-flight, live push events update t1, add t_new, and delete t2
      client.emitThreadUpdated(
        _summary('t1', title: 'LiveNewer', latestSeq: 10, updatedAt: 5000),
      );
      client.emitThreadUpdated(
        _summary('t_new', title: 'CreatedLive', latestSeq: 1, updatedAt: 6000),
      );
      client.emitThreadDeleted('t2');
      await Future<void>.delayed(Duration.zero);

      // Now stale listThreads() snapshot arrives with old t1 and still-present t2
      refreshGate.complete([
        _summary('t1', title: 'StaleSnapshot', latestSeq: 2, updatedAt: 1000),
        _summary('t2', title: 'ToDelete', latestSeq: 1, updatedAt: 900),
      ]);
      await refreshFuture;

      final byId = {for (final t in ctrl.threads) t.threadId: t};
      expect(byId['t1']?.title, equals('LiveNewer'));
      expect(byId['t1']?.latestSeq, equals(10));
      expect(byId.containsKey('t_new'), isTrue);
      expect(byId.containsKey('t2'), isFalse);
    });

    test(
        'disconnect() flushes stores and clears in-memory timelines, and createThread returns bool with clear errors',
        () async {
      final host = HostProfile(
        daemonId: 'd_disc',
        daemonName: 'Disc Host',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_disc_1',
        addedAt: 100,
      );
      final hostStore = HostStore(InMemoryKeyValueStore());
      await hostStore.saveHost(host);

      final blob = InMemoryBlobStore();
      final cache = LocalCache(blob, debounce: const Duration(seconds: 30));
      final drafts = DraftStore(blob, debounce: const Duration(seconds: 30));
      final readStore =
          ThreadReadStore(blob, debounce: const Duration(seconds: 30));
      await cache.init();
      await drafts.load();
      await readStore.load();

      final createGate = Completer<ThreadSummary>();
      var shouldFailCreate = false;
      final ctrl = SessionController(
        hostStore: hostStore,
        localCache: cache,
        draftStore: drafts,
        readStateStore: readStore,
        clientFactory: (opts) => _ScriptedClient(
          opts,
          onCreateThread: (cwd) async {
            if (shouldFailCreate) {
              throw KiteonClientException('Create failed', code: 'FAILED');
            }
            if (cwd == '/slow') return createGate.future;
            return _summary('t_created', title: 'Created');
          },
        ),
      );
      addTearDown(() {
        ctrl.dispose();
        cache.dispose();
        drafts.dispose();
        readStore.dispose();
      });

      await ctrl.initialize(autoConnect: false);

      // Disconnected createThread returns false + sets lastError
      expect(await ctrl.createThread('/repo'), isFalse);
      expect(ctrl.lastError, contains('Not connected'));

      await ctrl.connectSavedHost(host);
      final tid = ctrl.threads.first.threadId;
      await ctrl.selectThread(tid);
      expect(ctrl.timelineFor(tid), isNotNull);

      // Busy rejection sets lastError and returns false
      final slowCreate = ctrl.createThread('/slow');
      expect(ctrl.isBusy, isTrue);
      expect(await ctrl.createThread('/repo'), isFalse);
      expect(ctrl.lastError, isNotNull);
      createGate.complete(_summary('t_slow'));
      expect(await slowCreate, isTrue);

      // Error in createThread returns false
      shouldFailCreate = true;
      expect(await ctrl.createThread('/repo'), isFalse);
      expect(ctrl.lastError, contains('Create failed'));

      // Pending debounced draft/read/cache writes are flushed by disconnect(), and timelines cleared!
      drafts.setDraft(host.daemonIdentityPub, tid, 'pending draft');
      readStore.markUnreadCompleted(host.daemonIdentityPub, tid);
      await ctrl.disconnect();
      expect(ctrl.timelineFor(tid), isNull);
      expect(ctrl.timelineFor('t_slow'), isNull);

      final draftsReloaded = DraftStore(blob);
      await draftsReloaded.load();
      expect(draftsReloaded.draftFor(host.daemonIdentityPub, tid),
          equals('pending draft'));
      draftsReloaded.dispose();

      final readReloaded = ThreadReadStore(blob);
      await readReloaded.load();
      expect(readReloaded.isUnread(host.daemonIdentityPub, tid), isTrue);
      readReloaded.dispose();
    });
  });

  group('§4.9-5 & §4.9-8a Notifications, Privacy, Cold Launch & Timeouts', () {
    test(
        'NotificationService redacts permissionTitle, hides thread titles & sets privateVisibility under App Lock, and cancels stale alerts',
        () async {
      final backend = InMemoryNotificationBackend();
      final notifs = NotificationService(backend);
      await notifs.initialize();
      notifs.setForeground(false);

      // Unlocked: thread title shown, raw permissionTitle redacted from body
      await notifs.notifyPermissionRequired(
        threadId: 't_1',
        requestId: 'req_secret',
        threadTitle: 'Prod DB',
        permissionTitle: 'rm -rf /srv/secrets && cat ~/.ssh/id_rsa',
        hostKey: 'h1',
      );
      expect(backend.sent.length, equals(1));
      expect(backend.sent.last.privateVisibility, isFalse);
      expect(backend.sent.last.body, isNot(contains('rm -rf')));
      expect(backend.sent.last.body, isNot(contains('id_rsa')));
      expect(backend.sent.last.title, contains('Prod DB'));

      // App Lock enabled/locked via MobileLifecycleManager sets privateMode=true automatically
      final lmBackend = InMemoryNotificationBackend();
      final lmNotifs = NotificationService(lmBackend);
      final lmLock = AppLockController(InMemoryKeyValueStore(), onScreenSecurityChanged: (_) {});
      await lmLock.load();
      await lmLock.enablePin('1234');
      final lmBlob = InMemoryBlobStore();
      final lmCtrl = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
      final lm = MobileLifecycleManager(
        sessionController: lmCtrl,
        localCache: LocalCache(lmBlob),
        draftStore: DraftStore(lmBlob),
        appLock: lmLock,
        notifications: lmNotifs,
      )..attach();
      expect(lmNotifs.isPrivateMode, isTrue);
      lm.detach();
      lmCtrl.dispose();
      lmLock.dispose();

      // App Lock enabled/locked: privateVisibility=true and generic title/body (no thread title)
      notifs.setPrivateMode(true);
      await notifs.notifyPermissionRequired(
        threadId: 't_2',
        requestId: 'req_2',
        threadTitle: 'Payroll Repo',
        permissionTitle: 'curl https://internal.corp/token',
        hostKey: 'h1',
      );
      await notifs.notifyTurnCompleted(
        threadId: 't_2',
        seq: 9,
        threadTitle: 'Payroll Repo',
        stopReason: 'end_turn',
        hostKey: 'h1',
      );
      expect(backend.sent[1].privateVisibility, isTrue);
      expect(backend.sent[1].title, isNot(contains('Payroll Repo')));
      expect(backend.sent[1].body, isNot(contains('curl')));
      expect(backend.sent[2].privateVisibility, isTrue);
      expect(backend.sent[2].title, isNot(contains('Payroll Repo')));

      // Deterministic cancellation hits exact shown IDs
      final permId = NotificationService.permissionNotificationId('t_1', 'req_secret');
      final turnId2 = NotificationService.turnNotificationId('t_2');
      expect(backend.activeIds.contains(permId), isTrue);
      expect(backend.activeIds.contains(turnId2), isTrue);
      await notifs.cancelPermissionNotification('t_1', 'req_secret');
      expect(backend.activeIds.contains(permId), isFalse);
      expect(backend.cancelledIds, contains(permId));

      await notifs.cancelThreadNotifications('t_2');
      expect(backend.activeIds.contains(turnId2), isFalse);
      expect(backend.cancelledIds, contains(turnId2));
    });

    test(
        'SessionController cancels stale notifications on replyPermission, turn_completed, selectThread, markThreadRead, and deleteThread',
        () async {
      final host = HostProfile(
        daemonId: 'd_nc',
        daemonName: 'NC Host',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_nc',
        addedAt: 100,
      );
      final hostStore = HostStore(InMemoryKeyValueStore());
      await hostStore.saveHost(host);

      final backend = InMemoryNotificationBackend();
      final notifs = NotificationService(backend);
      await notifs.initialize();

      late _ScriptedClient client;
      final ctrl = SessionController(
        hostStore: hostStore,
        notificationService: notifs,
        clientFactory: (opts) {
          client = _ScriptedClient(
            opts,
            initialThreads: [
              _summary('t_a', status: 'running', latestSeq: 1),
              _summary('t_b', status: 'running', latestSeq: 1),
            ],
          );
          return client;
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.initialize(autoConnect: false);
      await ctrl.connectSavedHost(host);
      await ctrl.selectThread('t_a');

      // Background -> permission arrives on t_a -> notification shown
      ctrl.setForegrounded(false);
      notifs.setForeground(false);
      client.emitEvent(const EventRecord(
        seq: 2,
        ts: 1001,
        threadId: 't_a',
        segmentId: 'seg_t_a',
        kind: 'permission_request',
        payload: {
          'requestId': 'r_a',
          'threadId': 't_a',
          'segmentId': 'seg_t_a',
          'title': 'bash ls',
          'options': [
            {'optionId': 'allow_once', 'name': 'Allow once', 'kind': 'allow_once'},
          ],
          'createdAt': 1001,
        },
      ));
      await Future<void>.delayed(Duration.zero);
      final permId = NotificationService.permissionNotificationId('t_a', 'r_a');
      expect(backend.activeIds, contains(permId));

      // replyPermission cancels permission notification
      await ctrl.replyPermission(
          requestId: 'r_a', outcome: 'selected', threadId: 't_a');
      await Future<void>.delayed(Duration.zero);
      expect(backend.cancelledIds, contains(permId));

      // Another permission on t_b -> turn_completed clears permission notification while keeping turn alert
      client.emitThreadUpdated(
        _summary('t_b', status: 'waiting_permission', latestSeq: 2, updatedAt: 2000),
      );
      await Future<void>.delayed(Duration.zero);
      expect(backend.activeIds.length, greaterThanOrEqualTo(1));
      client.emitThreadUpdated(
        _summary('t_b', status: 'idle', latestSeq: 4, updatedAt: 3000),
      );
      await Future<void>.delayed(Duration.zero);
      final turnB = NotificationService.turnNotificationId('t_b');
      expect(backend.activeIds, contains(turnB));
      expect(backend.cancelledIds.length, greaterThanOrEqualTo(2));

      // markThreadRead cancels t_b's turn notification
      ctrl.markThreadRead('t_b');
      await Future<void>.delayed(Duration.zero);
      expect(backend.cancelledIds, contains(turnB));

      // New turn notification on t_b -> deleteThread cancels it
      client.emitThreadUpdated(
        _summary('t_b', status: 'running', latestSeq: 5, updatedAt: 4000),
      );
      client.emitThreadUpdated(
        _summary('t_b', status: 'idle', latestSeq: 7, updatedAt: 5000),
      );
      await Future<void>.delayed(Duration.zero);
      backend.cancelledIds.clear();
      await ctrl.deleteThread('t_b');
      await Future<void>.delayed(Duration.zero);
      expect(backend.cancelledIds, contains(turnB));
    });

    testWidgets(
        'KiteonApp handles cold-launch notification payload across host switch and bounds hung Keystore startup timeouts',
        (tester) async {
      final hostA = HostProfile(
        daemonId: 'd_a',
        daemonName: 'Host A',
        url: 'ws://127.0.0.1:8765/ws',
        daemonIdentityPub: 'pub_host_a',
        addedAt: 200,
      );
      final hostB = HostProfile(
        daemonId: 'd_b',
        daemonName: 'Host B',
        url: 'ws://127.0.0.1:8766/ws',
        daemonIdentityPub: 'pub_host_b',
        addedAt: 100,
      );
      final hostStore = HostStore(InMemoryKeyValueStore());
      await hostStore.saveHost(hostB);
      await hostStore.saveHost(hostA);

      final backend = InMemoryNotificationBackend()
        ..launchPayload = const NotificationTarget(
          threadId: 'thr_on_b',
          hostKey: 'pub_host_b',
        ).encode();
      final notifs = NotificationService(backend);

      final ctrl = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) => _ScriptedClient(
          opts,
          initialThreads: opts.pinnedDaemonIdentityPub == 'pub_host_b'
              ? [_summary('thr_on_b', title: 'On Host B')]
              : [_summary('thr_on_a', title: 'On Host A')],
        ),
      );
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        KiteonApp(
          controller: ctrl,
          notifications: notifs,
          autoConnectOnStart: true,
        ),
      );
      await tester.pumpAndSettle();

      expect(ctrl.activeHostKey, equals('pub_host_b'));
      expect(ctrl.selectedThreadId, equals('thr_on_b'));

      // Live tap switching back to Host A selects thr_on_a
      backend.simulateTap(
        const NotificationTarget(threadId: 'thr_on_a', hostKey: 'pub_host_a')
            .encode(),
      );
      await tester.pumpAndSettle();
      expect(ctrl.activeHostKey, equals('pub_host_a'));
      expect(ctrl.selectedThreadId, equals('thr_on_a'));

      // Cold-start I/O bounded timeout: hung Keystore must NOT spin on splash forever
      await tester.pumpWidget(const SizedBox.shrink());
      final hungKv = _HangingKvStore();
      final hungHint = _FailingHintBlobStore();
      final hungLock = AppLockController(
        hungKv,
        hintStore: hungHint,
        storageTimeout: const Duration(milliseconds: 40),
        onScreenSecurityChanged: (_) {},
      );
      final hungCtrl = SessionController(
        hostStore: HostStore(hungKv),
        storageLoadTimeout: const Duration(milliseconds: 40),
      );
      addTearDown(() {
        hungLock.dispose();
        hungCtrl.dispose();
      });

      await tester.pumpWidget(
        KiteonApp(
          controller: hungCtrl,
          appLock: hungLock,
          bootstrapStorageTimeout: const Duration(milliseconds: 60),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      // Hung Keystore with hint store fails closed to retry screen instead of spinning forever
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byKey(const Key('app_lock_retry_btn')), findsOneWidget);
    });
  });

  group('§4.9-3 ExternalQuotaStore concurrent load & pre-load mutation merge',
      () {
    test(
        'deduplicates concurrent load() calls and merges pre-load upsert/setEnabled/remove over disk records',
        () async {
      final readGate = Completer<void>();
      final kv = _GateKvStore(
        readGate: readGate,
        initial: {
          externalQuotaStorageKey: jsonEncode([
            const ExternalQuotaConfig(
              id: 'disk_keep',
              providerId: 'kimi_coding',
              apiKey: 'sk-keep',
              label: 'Keep',
            ).toJson(),
            const ExternalQuotaConfig(
              id: 'disk_remove',
              providerId: 'opencode_go',
              apiKey: 'sk-remove',
              label: 'Remove',
            ).toJson(),
          ]),
        },
      );
      final store = ExternalQuotaStore(kv);
      addTearDown(store.dispose);

      // Concurrent load() calls share one _kv.read
      final f1 = store.load();
      final f2 = store.load();
      expect(kv.readCount, equals(1));

      // Pre-load mutations while read is still blocked
      await store.upsert(const ExternalQuotaConfig(
        id: 'pre_add',
        providerId: 'zhipu_coding',
        apiKey: 'sk-pre-add',
      ));
      await store.setEnabled('pre_add', false);
      await store.remove('disk_remove');

      readGate.complete();
      await Future.wait([f1, f2]);

      expect(
        store.entries.map((e) => e.id).toList(),
        equals(['disk_keep', 'pre_add']),
      );
      expect(
        store.entries.firstWhere((e) => e.id == 'pre_add').enabled,
        isFalse,
      );

      // Verify persisted JSON on disk includes merged disk_keep + pre_add without disk_remove
      final reloaded = ExternalQuotaStore(_GateKvStore(initial: {
        externalQuotaStorageKey: (await _readKvRaw(kv, externalQuotaStorageKey))!
      }));
      await reloaded.load();
      expect(
        reloaded.entries.map((e) => e.id).toList(),
        equals(['disk_keep', 'pre_add']),
      );
      reloaded.dispose();
    });
  });

  group('§4.9-4 DirectoryBlobStore .bak swap & LocalCache transient read guard',
      () {
    test(
        'DirectoryBlobStore uses .bak swap on FileSystemException and restores .bak if second rename fails',
        () async {
      final tmpDir =
          await Directory.systemTemp.createTemp('kiteon_bak_store_test_');
      try {
        var failTmpToTarget = false;
        var failAllTmpToTarget = false;
        final ops = <String>[];
        final store = DirectoryBlobStore(
          directoryProvider: () async => tmpDir,
          renameFile: (file, newPath) async {
            ops.add('${file.path.split(Platform.pathSeparator).last}->${newPath.split(Platform.pathSeparator).last}');
            if (file.path.endsWith('.tmp') && !newPath.endsWith('.bak')) {
              if (failAllTmpToTarget) {
                throw const FileSystemException('Simulated second rename failure');
              }
              if (failTmpToTarget) {
                failTmpToTarget = false;
                throw const FileSystemException('Simulated Windows lock');
              }
            }
            await file.rename(newPath);
          },
        );

        await store.write('k1', '{"v":1}');
        expect(await store.readStrict('k1'), equals('{"v":1}'));

        // First rename fails -> swaps via .bak -> succeeds and cleans .bak
        ops.clear();
        failTmpToTarget = true;
        await store.write('k1', '{"v":2}');
        expect(await store.readStrict('k1'), equals('{"v":2}'));
        expect(ops.any((o) => o.contains('.bak')), isTrue);
        expect(
          tmpDir.listSync().where((e) => e.path.endsWith('.bak')),
          isEmpty,
        );

        // Second rename fails -> restores .bak back to target so data is never lost!
        failAllTmpToTarget = true;
        await store.write('k1', '{"v":3}');
        expect(await store.readStrict('k1'), equals('{"v":2}'));

        // Missing key returns null cleanly via readStrict
        expect(await store.readStrict('does_not_exist'), isNull);
      } finally {
        await tmpDir.delete(recursive: true);
      }
    });

    test(
        'LocalCache never overwrites swr_host_* with empty index after transient read or JSON error',
        () async {
      final blob = _TransientReadFailBlobStore();
      final seedCache = LocalCache(blob, debounce: Duration.zero);
      await seedCache.init();

      final tl = ThreadTimelineState(threadId: 't_keep');
      tl.applyEvent(const EventRecord(
        seq: 1,
        ts: 1000,
        threadId: 't_keep',
        segmentId: 'seg_1',
        kind: 'user_message',
        payload: {'text': 'Keep me'},
      ));
      tl.applyEvent(const EventRecord(
        seq: 2,
        ts: 1500,
        threadId: 't_keep',
        segmentId: 'seg_1',
        kind: 'message_chunk',
        payload: {'text': 'Assistant reply'},
      ));
      tl.applyEvent(const EventRecord(
        seq: 3,
        ts: 2000,
        threadId: 't_keep',
        segmentId: 'seg_1',
        kind: 'turn_completed',
        payload: {'stopReason': 'end_turn'},
      ));
      await seedCache.saveNow(
        hostKey: 'host_1',
        threads: [_summary('t_keep', latestSeq: 3, updatedAt: 2000)],
        timelines: {'t_keep': tl},
      );
      seedCache.dispose();

      // Fresh LocalCache encounters a transient read error on swr_host_host_1
      final freshCache = LocalCache(blob, debounce: Duration.zero);
      await freshCache.init();
      blob.failNextHostRead = true;
      expect(await freshCache.loadHostSnapshot('host_1'), isNull);

      // Subsequent saveNow while transient read error hits again must NOT overwrite swr_host_host_1!
      blob.failNextHostRead = true;
      await freshCache.saveNow(
        hostKey: 'host_1',
        threads: [_summary('t_new', latestSeq: 1, updatedAt: 3000)],
        timelines: const {},
      );

      final snap = await freshCache.loadHostSnapshot('host_1');
      expect(snap, isNotNull);
      expect(snap!.threads.map((t) => t.threadId), contains('t_keep'));
      expect(snap.timelines['t_keep']?.entries.length, equals(2));
      freshCache.dispose();
    });
  });

  group('§4.9-8b/c SendQueueStore limits & HostStore raw preservation', () {
    test(
        'SendQueueStore.enqueue rejects oversized attachment counts, single attachment size, and total attachment size',
        () async {
      final blob = InMemoryBlobStore();
      final queue = SendQueueStore(blob);
      await queue.load();
      addTearDown(queue.dispose);

      // Too many attachments
      final tooMany = List.generate(
        maxPromptAttachments + 1,
        (i) => PromptImageAttachment(
          mimeType: 'image/png',
          data: 'AAAA',
          fileName: 'img_$i.png',
        ),
      );
      expect(
        await queue.enqueue(
          hostKey: 'h1',
          threadId: 't1',
          text: 'hi',
          attachments: tooMany,
        ),
        isNull,
      );

      // Single attachment exceeding maxAttachmentBase64Chars
      final hugeSingle = PromptImageAttachment(
        mimeType: 'image/png',
        data: 'A' * (maxAttachmentBase64Chars + 4),
      );
      expect(
        await queue.enqueue(
          hostKey: 'h1',
          threadId: 't1',
          text: 'hi',
          attachments: [hugeSingle],
        ),
        isNull,
      );

      // Combined attachments exceeding maxTotalAttachmentsBase64Chars
      final perItemLen = (maxTotalAttachmentsBase64Chars ~/ 2) + 100;
      if (perItemLen <= maxAttachmentBase64Chars) {
        final pair = [
          PromptImageAttachment(mimeType: 'image/png', data: 'A' * perItemLen),
          PromptImageAttachment(mimeType: 'image/png', data: 'B' * perItemLen),
        ];
        expect(
          await queue.enqueue(
            hostKey: 'h1',
            threadId: 't1',
            text: 'hi',
            attachments: pair,
          ),
          isNull,
        );
      }

      expect(queue.allItems, isEmpty);
      expect(blob.debugSnapshot, isEmpty);
    });

    test(
        'HostStore preserves incomplete/unparsed raw host entries across saveHost, updateHost, and removeHost',
        () async {
      final kv = InMemoryKeyValueStore();
      await kv.write(
        'kiteon.paired_hosts.v1',
        jsonEncode([
          {
            'daemonId': 'd_valid',
            'daemonName': 'Valid Host',
            'url': 'ws://127.0.0.1:8765/ws',
            'daemonIdentityPub': 'pub_valid',
            'addedAt': 100,
          },
          {
            'daemonId': 'd_partial',
            'daemonName': 'Partial Future Record',
            'url': '',
            'daemonIdentityPub': 'pub_partial',
          },
          'legacy_string_entry',
        ]),
      );

      final store = HostStore(kv);
      final hosts = await store.loadHosts();
      expect(hosts.map((h) => h.daemonIdentityPub), equals(['pub_valid']));

      // saveHost + updateHost + removeHost must preserve unparsed entries on disk
      await store.saveHost(const HostProfile(
        daemonId: 'd_new',
        daemonName: 'New Host',
        url: 'ws://127.0.0.1:8767/ws',
        daemonIdentityPub: 'pub_new',
        addedAt: 200,
      ));
      await store.updateHost(
        daemonIdentityPub: 'pub_valid',
        daemonName: 'Renamed Valid',
        url: 'ws://127.0.0.1:8768/ws',
      );
      await store.removeHost('pub_new');

      final rawAfter = jsonDecode((await kv.read('kiteon.paired_hosts.v1'))!) as List;
      expect(rawAfter.length, equals(3));
      expect(rawAfter, contains('legacy_string_entry'));
      expect(
        rawAfter.any((e) => e is Map && e['daemonIdentityPub'] == 'pub_partial'),
        isTrue,
      );
    });
  });

  group('§4.9-7 AppLockController escalating tiers, 100k isolate KDF, rollback & fail-closed',
      () {
    test(
        'persists escalating cooldown tiers (30s -> 60s -> 5m -> 15m), runs 100k KDF via Isolate.run, verifies hint rollback, and fails closed on Keystore read exception',
        () async {
      var now = DateTime(2026, 12, 4, 12, 0, 0);
      var mono = Duration.zero;
      final kv = _GateKvStore();
      final hint = _FailingHintBlobStore();

      final lock = AppLockController(
        kv,
        hintStore: hint,
        clock: () => now,
        monotonicClock: () => mono,
        onScreenSecurityChanged: (_) {},
      );
      addTearDown(lock.dispose);
      await lock.load();
      expect(await lock.enablePin('1357'), isTrue);

      // Verify stored rounds == 100_000
      final stored = jsonDecode((await kv.read('kiteon_app_lock_v1'))!) as Map;
      expect(stored['rounds'], equals(100000));

      // Lock and test escalating cooldown tiers: 30s -> 60s -> 5m -> 15m
      lock.lockNow();
      for (var i = 0; i < 4; i++) {
        expect(await lock.verifyAndUnlockAsync('9999'), PinUnlockStatus.invalidPin);
      }
      // 5th failure -> 30s
      expect(await lock.verifyAndUnlockAsync('9999'), PinUnlockStatus.cooldownActive);
      expect(lock.remainingCooldown.inSeconds, inInclusiveRange(29, 30));

      // Advance 31s -> 6th failure -> 60s (persisted across reload!)
      mono += const Duration(seconds: 31);
      now = now.add(const Duration(seconds: 31));
      expect(await lock.verifyAndUnlockAsync('9999'), PinUnlockStatus.cooldownActive);
      expect(lock.remainingCooldown.inSeconds, inInclusiveRange(59, 60));

      final reloaded60 = AppLockController(
        kv,
        hintStore: hint,
        clock: () => now,
        monotonicClock: () => mono,
        onScreenSecurityChanged: (_) {},
      );
      await reloaded60.load();
      expect(reloaded60.remainingCooldown.inSeconds, inInclusiveRange(59, 60));

      // Advance 61s -> 7th failure -> 5m (300s)
      mono += const Duration(seconds: 61);
      now = now.add(const Duration(seconds: 61));
      expect(await reloaded60.verifyAndUnlockAsync('9999'),
          PinUnlockStatus.cooldownActive);
      expect(reloaded60.remainingCooldown.inSeconds, inInclusiveRange(299, 300));

      // Advance 301s -> 8th failure -> 15m (900s)
      mono += const Duration(seconds: 301);
      now = now.add(const Duration(seconds: 301));
      expect(await reloaded60.verifyAndUnlockAsync('9999'),
          PinUnlockStatus.cooldownActive);
      expect(reloaded60.remainingCooldown.inSeconds, inInclusiveRange(899, 900));

      // Advance 901s -> correct PIN unlocks via Isolate.run and resets tier
      mono += const Duration(seconds: 901);
      now = now.add(const Duration(seconds: 901));
      expect(await reloaded60.verifyAndUnlockAsync('1357'),
          PinUnlockStatus.unlocked);
      expect(reloaded60.failedAttempts, equals(0));
      expect(reloaded60.cooldownTier, equals(0));
      reloaded60.dispose();

      // Hint write failure in enablePin rolls back BOTH in-memory and secure storage
      final rbKv = _GateKvStore();
      final rbHint = _FailingHintBlobStore(failWrite: true);
      final rbLock = AppLockController(
        rbKv,
        hintStore: rbHint,
        onScreenSecurityChanged: (_) {},
      );
      await rbLock.load();
      expect(await rbLock.enablePin('2468'), isFalse);
      expect(rbLock.isEnabled, isFalse);
      expect(await rbKv.read('kiteon_app_lock_v1'), isNull);
      rbLock.dispose();

      // Keystore read exception with hintStore fails CLOSED (even when hint isn't '1'),
      // whereas Keystore returning null (key absent) with absent hint reports disabled!
      final errKv = _GateKvStore(throwOnRead: true);
      final emptyHint = _FailingHintBlobStore();
      final errLock = AppLockController(
        errKv,
        hintStore: emptyHint,
        onScreenSecurityChanged: (_) {},
      );
      await errLock.load();
      expect(errLock.isEnabled, isTrue);
      expect(errLock.isLocked, isTrue);
      expect(errLock.hasLoadError, isTrue);

      // Once Keystore recovers and returns null ("key absent"), retry unlocks cleanly
      errKv.throwOnRead = false;
      await errLock.load();
      expect(errLock.isEnabled, isFalse);
      expect(errLock.hasLoadError, isFalse);

      // Hint read failure + null Keystore also fails closed
      emptyHint.failRead = true;
      await errLock.load();
      expect(errLock.isEnabled, isTrue);
      expect(errLock.hasLoadError, isTrue);
      errLock.dispose();

      // Backward compatibility with legacy 1000-round PIN digest
      final legacySalt = Uint8List.fromList(List.generate(16, (i) => i + 1));
      final hmac = Hmac(sha256, utf8.encode('4321'));
      var legacyCur = Uint8List.fromList(
        hmac.convert(<int>[...legacySalt, 0, 0, 0, 1]).bytes,
      );
      for (var i = 1; i < 1000; i++) {
        legacyCur = Uint8List.fromList(
          hmac.convert(<int>[...legacyCur, ...legacySalt]).bytes,
        );
      }
      final legacyKv = _GateKvStore(initial: {
        'kiteon_app_lock_v1': jsonEncode({
          'v': 1,
          'rounds': 1000,
          'salt': toBase64Url(legacySalt),
          'digest': toBase64Url(legacyCur),
          'failedAttempts': 0,
        }),
      });
      final legacyLock = AppLockController(
        legacyKv,
        onScreenSecurityChanged: (_) {},
      );
      await legacyLock.load();
      expect(legacyLock.isLocked, isTrue);
      expect(await legacyLock.verifyAndUnlockAsync('4321'),
          PinUnlockStatus.unlocked);
      legacyLock.dispose();
    });
  });
}

Future<String?> _readKvRaw(SecureKeyValueStore kv, String key) {
  return kv.read(key);
}
