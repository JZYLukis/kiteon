import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/local_cache.dart';
import 'package:kiteon_mobile/state/read_state_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/conversation_composer.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/multi_pane_cockpit.dart';

final Uint8List _kTinyPng = Uint8List.fromList(base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
));

BackendCapabilitiesSnapshot _makeConnectorCaps({
  required bool paseoOnline,
  bool acpOnline = true,
}) {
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
    imageAttachments:
        CapabilityItemStatus(level: CapabilitySupportLevel.native),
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
    backendId: 'aggregate',
    displayName: 'Multi-Backend Hub',
    continuityMode: BackendContinuityMode.liveDesktop,
    protocolSummary: 'Paseo + ACP',
    deleteSemantics: ThreadDeleteSemantics.delete,
    capabilities: nativeMap,
    connectors: [
      ConnectorCapabilitySummary(
        connectorId: 'paseo',
        displayName: 'Paseo Bridge',
        status: paseoOnline
            ? ConnectorHealthStatus.online
            : ConnectorHealthStatus.offline,
        continuityMode: BackendContinuityMode.liveDesktop,
        protocolSummary: 'Paseo',
        deleteSemantics: ThreadDeleteSemantics.archive,
        capabilities: nativeMap,
      ),
      ConnectorCapabilitySummary(
        connectorId: 'acp',
        displayName: 'Native ACP',
        status: acpOnline
            ? ConnectorHealthStatus.online
            : ConnectorHealthStatus.offline,
        continuityMode: BackendContinuityMode.headlessLocal,
        protocolSummary: 'ACP',
        deleteSemantics: ThreadDeleteSemantics.delete,
        capabilities: nativeMap,
      ),
    ],
  );
}

class _AggOfflineFakeClient extends DemoKiteonClient {
  _AggOfflineFakeClient(
    super.options, {
    required this.isPaseoOnline,
    required this.acpThreadPresent,
  });

  final bool Function() isPaseoOnline;
  final bool Function() acpThreadPresent;

  final StreamController<SyncBatch> _customSync =
      StreamController<SyncBatch>.broadcast();

  static const ThreadSummary paseoThread = ThreadSummary(
    threadId: 'kconn::paseo::p1',
    title: 'Paseo Task',
    cwd: '/repo/app',
    activeSegmentId: 'seg_p1',
    activeEngineId: 'paseo::claude',
    status: 'idle',
    latestSeq: 2,
    createdAt: 1000,
    updatedAt: 2000,
    connectorId: 'paseo',
    connectorName: 'Paseo Bridge',
  );

  static const ThreadSummary acpThread = ThreadSummary(
    threadId: 'kconn::acp::a1',
    title: 'ACP Task',
    cwd: '/repo/cli',
    activeSegmentId: 'seg_a1',
    activeEngineId: 'acp::agy',
    status: 'idle',
    latestSeq: 1,
    createdAt: 1000,
    updatedAt: 1500,
    connectorId: 'acp',
    connectorName: 'Native ACP',
  );

  @override
  Stream<SyncBatch> get syncBatches => _customSync.stream;

  @override
  Future<BackendCapabilitiesSnapshot?> getCapabilities() async =>
      _makeConnectorCaps(paseoOnline: isPaseoOnline());

  @override
  Future<List<ThreadSummary>> listThreads() async {
    return [
      if (isPaseoOnline()) paseoThread,
      if (acpThreadPresent()) acpThread,
    ];
  }

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    if (threadId == paseoThread.threadId && !isPaseoOnline()) {
      throw KiteonClientException(
        'Connector offline',
        code: 'CONNECTOR_OFFLINE',
      );
    }
    final summary =
        threadId == paseoThread.threadId ? paseoThread : acpThread;
    final batch = SyncBatch(
      threadId: threadId,
      thread: summary,
      segments: const [],
      events: [
        EventRecord(
          seq: 1,
          ts: 1000,
          threadId: threadId,
          segmentId: summary.activeSegmentId,
          kind: 'user_message',
          payload: {'text': 'Hello from $threadId'},
        ),
      ],
      pendingPermissions: const [],
      config: const SessionConfigSnapshot(
        configOptions: [],
        availableCommands: [],
      ),
      latestSeq: 1,
      hasOlder: false,
      syncEpoch: 'ep_1',
    );
    _customSync.add(batch);
    return batch;
  }

  @override
  Future<void> dispose() async {
    await _customSync.close();
    await super.dispose();
  }
}

class _SlowSwitchAndDropClient extends DemoKiteonClient {
  _SlowSwitchAndDropClient(
    super.options, {
    this.switchCompleter,
    this.createCompleter,
    this.onSendPrompt,
  });

  final Completer<EngineSwitchResult>? switchCompleter;
  final Completer<ThreadSummary>? createCompleter;
  final void Function(String threadId, String text)? onSendPrompt;

  final StreamController<KiteonConnectionState> _stateProxy =
      StreamController<KiteonConnectionState>.broadcast();
  bool _dropped = false;
  StreamSubscription<KiteonConnectionState>? _superStateSub;

  @override
  bool get isConnected => !_dropped && super.isConnected;

  @override
  Stream<KiteonConnectionState> get connectionStates {
    _superStateSub ??= super.connectionStates.listen((s) {
      if (!_stateProxy.isClosed) _stateProxy.add(s);
    });
    return _stateProxy.stream;
  }

  void simulateSocketDrop() {
    _dropped = true;
    if (!_stateProxy.isClosed) {
      _stateProxy.add(KiteonConnectionState.disconnected);
    }
  }

  @override
  Future<EngineSwitchResult> switchEngine({
    required String threadId,
    required String engineId,
    String? modelId,
    bool includeHandoffContext = true,
    String? handoffNote,
  }) async {
    if (switchCompleter != null) {
      return switchCompleter!.future;
    }
    return super.switchEngine(
      threadId: threadId,
      engineId: engineId,
      modelId: modelId,
      includeHandoffContext: includeHandoffContext,
      handoffNote: handoffNote,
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
    if (createCompleter != null) {
      return createCompleter!.future;
    }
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
    onSendPrompt?.call(threadId, text);
    return super.sendPrompt(
      threadId,
      text,
      clientMessageId: clientMessageId,
      attachments: attachments,
    );
  }

  @override
  Future<void> dispose() async {
    await _superStateSub?.cancel();
    await _stateProxy.close();
    await super.dispose();
  }
}

class _DelayedBlobStore extends InMemoryBlobStore {
  _DelayedBlobStore(this.writeDelay);
  final Duration writeDelay;

  @override
  Future<void> write(String key, String value) async {
    await Future<void>.delayed(writeDelay);
    await super.write(key, value);
  }
}

void main() {
  test(
      'P0-01: offline connector omission during refresh and reconnect preserves selected thread, drafts, send queue, read state, and local cache',
      () async {
    final hostKv = InMemoryKeyValueStore();
    final draftBlob = InMemoryBlobStore();
    final queueBlob = InMemoryBlobStore();
    final readBlob = InMemoryBlobStore();
    final cacheBlob = InMemoryBlobStore();

    final hostStore = HostStore(hostKv);
    final draftStore = DraftStore(draftBlob, debounce: Duration.zero);
    final queueStore = SendQueueStore(queueBlob);
    final readStore = ThreadReadStore(readBlob, debounce: Duration.zero);
    final localCache = LocalCache(cacheBlob, debounce: Duration.zero);

    await draftStore.load();
    await queueStore.load();
    await readStore.load();
    await localCache.init();

    const host = HostProfile(
      daemonId: 'd_agg_p001',
      daemonName: 'Agg Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: 'pub_agg_p001',
      addedAt: 1000,
    );
    await hostStore.saveHost(host);

    var paseoOnline = true;
    var acpThreadPresent = true;

    final ctrl = SessionController(
      hostStore: hostStore,
      draftStore: draftStore,
      sendQueueStore: queueStore,
      readStateStore: readStore,
      localCache: localCache,
      clientFactory: (opts) => _AggOfflineFakeClient(
        opts,
        isPaseoOnline: () => paseoOnline,
        acpThreadPresent: () => acpThreadPresent,
      ),
    );
    addTearDown(ctrl.dispose);

    await ctrl.initialize(autoConnect: false);
    final connected = await ctrl.connectSavedHost(host);
    expect(connected, isTrue);

    // Select Paseo thread and populate draft, offline queue item, unread completion state, and SWR cache
    await ctrl.selectThread('kconn::paseo::p1');
    draftStore.setDraft(
        host.daemonIdentityPub, 'kconn::paseo::p1', 'unsent draft');
    await queueStore.enqueue(
      hostKey: host.daemonIdentityPub,
      threadId: 'kconn::paseo::p1',
      text: 'queued prompt for paseo',
    );
    readStore.markUnreadCompleted(host.daemonIdentityPub, 'kconn::paseo::p1');
    await localCache.flushAll();

    expect(
      await localCache.loadThreadTimeline(
          host.daemonIdentityPub, 'kconn::paseo::p1'),
      isNotNull,
    );

    // Paseo connector goes offline; backend returns partial list containing only ACP thread
    paseoOnline = false;
    await ctrl.refreshThreads();
    await localCache.flushAll();

    // All local state for offline Paseo thread MUST be preserved
    expect(ctrl.selectedThreadId, equals('kconn::paseo::p1'));
    expect(
      ctrl.threads.any((t) => t.threadId == 'kconn::paseo::p1'),
      isTrue,
      reason: 'Offline connector thread must remain visible after refresh',
    );
    expect(
      draftStore.draftFor(host.daemonIdentityPub, 'kconn::paseo::p1'),
      equals('unsent draft'),
    );
    expect(
      queueStore.itemsFor(host.daemonIdentityPub, 'kconn::paseo::p1').length,
      equals(1),
    );
    expect(
      readStore.isUnread(host.daemonIdentityPub, 'kconn::paseo::p1'),
      isTrue,
    );
    expect(
      await localCache.loadThreadTimeline(
          host.daemonIdentityPub, 'kconn::paseo::p1'),
      isNotNull,
      reason: 'Offline connector timeline blob must NOT be pruned',
    );

    // Full reconnect while Paseo is still offline ALSO preserves all local state
    await ctrl.reconnectAndSync();
    await localCache.flushAll();
    expect(ctrl.selectedThreadId, equals('kconn::paseo::p1'));
    expect(
      draftStore.draftFor(host.daemonIdentityPub, 'kconn::paseo::p1'),
      equals('unsent draft'),
    );
    expect(
      queueStore.itemsFor(host.daemonIdentityPub, 'kconn::paseo::p1').length,
      equals(1),
    );
    expect(
      await localCache.loadThreadTimeline(
          host.daemonIdentityPub, 'kconn::paseo::p1'),
      isNotNull,
    );

    // Contrast: genuinely deleted thread on ONLINE ACP connector IS cleaned up
    await ctrl.selectThread('kconn::acp::a1');
    draftStore.setDraft(host.daemonIdentityPub, 'kconn::acp::a1', 'acp draft');
    acpThreadPresent = false;
    await ctrl.refreshThreads();
    expect(ctrl.threads.any((t) => t.threadId == 'kconn::acp::a1'), isFalse);
    expect(
      draftStore.draftFor(host.daemonIdentityPub, 'kconn::acp::a1'),
      isEmpty,
    );
  });

  test(
      'P1-22: disconnect/reconnect mid-switchEngine resets isSwitchingEngine and socket drop during _busy still schedules auto-reconnect',
      () async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final queueStore = SendQueueStore(InMemoryBlobStore());
    await queueStore.load();

    const host = HostProfile(
      daemonId: 'd_p122',
      daemonName: 'P122 Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: 'pub_p122',
      addedAt: 1000,
    );
    await hostStore.saveHost(host);

    final hangSwitch = Completer<EngineSwitchResult>();
    final hangCreate = Completer<ThreadSummary>();
    var clientCount = 0;
    _SlowSwitchAndDropClient? latestClient;
    final sentAfterReconnect = <String>[];

    final ctrl = SessionController(
      hostStore: hostStore,
      sendQueueStore: queueStore,
      autoReconnectDelays: const [Duration(milliseconds: 30)],
      clientFactory: (opts) {
        clientCount += 1;
        final c = _SlowSwitchAndDropClient(
          opts,
          switchCompleter: clientCount == 1 ? hangSwitch : null,
          createCompleter: clientCount == 2 ? hangCreate : null,
          onSendPrompt: (_, text) => sentAfterReconnect.add(text),
        );
        latestClient = c;
        return c;
      },
    );
    addTearDown(ctrl.dispose);

    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);
    final tid = ctrl.threads
        .firstWhere((t) => t.status == 'idle', orElse: () => ctrl.threads.first)
        .threadId;
    await ctrl.selectThread(tid);

    // Part A: Start switchEngine (hangs), queue a prompt, then reconnect same host while in-flight
    final switchFuture = ctrl.switchEngine('zcode');
    expect(ctrl.isSwitchingEngine, isTrue);
    await ctrl.enqueuePrompt('after reconnect', threadId: tid);

    await ctrl.reconnectAndSync();
    expect(
      ctrl.isSwitchingEngine,
      isFalse,
      reason: 'Same-host reconnect must clear _switchingEngine',
    );

    // Verify reconnect auto-drained the queued prompt (NOT deadlocked by _switchingEngine)
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(sentAfterReconnect, contains('after reconnect'));

    // Resolve hung switch from stale client; must not corrupt state
    hangSwitch.completeError(Exception('stale client closed'));
    await switchFuture;
    expect(ctrl.isSwitchingEngine, isFalse);

    // Part B: Drop connection while createThread (isBusy == true) is in flight
    final createFuture = ctrl.createThread('/repo');
    expect(ctrl.isBusy, isTrue);
    final clientBeforeDrop = latestClient!;
    final countBeforeDrop = clientCount;
    clientBeforeDrop.simulateSocketDrop();
    hangCreate.completeError(
      KiteonClientException('Socket dropped', code: 'DISCONNECTED'),
    );
    await createFuture;
    expect(ctrl.isBusy, isFalse);

    // Auto-reconnect must have been scheduled and executed after isBusy cleared
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(
      clientCount,
      greaterThan(countBeforeDrop),
      reason:
          'Auto-reconnect must fire after _busy clears when socket dropped mid-RPC',
    );
  });

  testWidgets(
      'P1-23: rapid double-tap on queue button while enqueue persists only enqueues once',
      (tester) async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final slowQueueBlob = _DelayedBlobStore(const Duration(milliseconds: 80));
    final queueStore = SendQueueStore(slowQueueBlob);
    await queueStore.load();

    const host = HostProfile(
      daemonId: 'd_p123',
      daemonName: 'P123 Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: 'pub_p123',
      addedAt: 1000,
    );
    await hostStore.saveHost(host);

    final ctrl = SessionController(
      hostStore: hostStore,
      sendQueueStore: queueStore,
      clientFactory: (opts) => DemoKiteonClient(opts),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);
    final tid = ctrl.threads.first.threadId;
    await ctrl.selectThread(tid);
    // Disconnect for background so composer switches to offline Queue mode while keeping thread
    await ctrl.disconnectForBackground();

    final promptCtrl = TextEditingController(text: 'Run nightly audit');
    addTearDown(promptCtrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildKiteonTheme(Brightness.light),
        home: Scaffold(
          body: ConversationPane(
            controller: ctrl,
            promptController: promptCtrl,
            strings: KiteonStrings.of(const Locale('en')),
            showBackButton: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final queueBtn = find.byKey(const Key('queue_prompt_btn'));
    expect(queueBtn, findsOneWidget);

    // Tap twice within the 80ms disk persist window
    await tester.tap(queueBtn);
    await tester.pump(const Duration(milliseconds: 10));
    await tester.tap(queueBtn, warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();

    expect(
      queueStore.itemsFor(host.daemonIdentityPub, tid).length,
      equals(1),
      reason:
          'In-flight guard must prevent duplicate enqueues on rapid double-tap',
    );
  });

  testWidgets(
      'P1-23: UnifiedComposerBar disables queue button and keyboard submit while sending is true',
      (tester) async {
    var queueCalls = 0;
    final promptCtrl = TextEditingController(text: 'Hello');
    final focusNode = FocusNode();
    addTearDown(promptCtrl.dispose);
    addTearDown(focusNode.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildKiteonTheme(Brightness.light),
        home: Scaffold(
          body: UnifiedComposerBar(
            controller: promptCtrl,
            focusNode: focusNode,
            strings: KiteonStrings.of(const Locale('en')),
            connected: false,
            running: false,
            sending: true,
            hasAttachments: false,
            canQueue: true,
            statusColor: Colors.grey,
            onSend: () {},
            onQueue: () => queueCalls += 1,
            onStop: () {},
            onAddTap: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    final btn = tester.widget<IconButton>(
      find.byKey(const Key('queue_prompt_btn')),
    );
    expect(btn.onPressed, isNull);
    await tester.tap(find.byKey(const Key('queue_prompt_btn')),
        warnIfMissed: false);
    expect(queueCalls, equals(0));
  });

  testWidgets(
      'P1-23: multi-pane reuse prompt across cells clears previous pane pending attachments',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final hostStore = HostStore(InMemoryKeyValueStore());
    final queueStore = SendQueueStore(InMemoryBlobStore());
    await queueStore.load();
    const host = HostProfile(
      daemonId: 'd_mp_att',
      daemonName: 'MP Host',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: 'pub_mp_att',
      addedAt: 1000,
    );
    await hostStore.saveHost(host);

    final sentByThread = <String, List<PromptImageAttachment>>{};
    final ctrl = SessionController(
      hostStore: hostStore,
      sendQueueStore: queueStore,
      clientFactory: (opts) => _RecordingAttachmentClient(
        opts,
        onSend: (tid, atts) => sentByThread[tid] = List.of(atts),
      ),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize(autoConnect: false);
    await ctrl.connectSavedHost(host);

    final t0 = ctrl.threads[0].threadId;
    final t1 = ctrl.threads[1].threadId;
    await ctrl.selectThread(t0);
    await ctrl.setPinnedPaneThreads([t1]);

    final promptCtrl = TextEditingController();
    addTearDown(promptCtrl.dispose);

    var focusedPane = 0;
    var replyExpanded = true;

    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) => MaterialApp(
          theme: buildKiteonTheme(Brightness.light),
          home: Scaffold(
            body: MultiPaneCockpitWorkspace(
              controller: ctrl,
              promptController: promptCtrl,
              strings: KiteonStrings.of(const Locale('en')),
              mode: MultiPaneLayoutMode.split2,
              paneSlots: [t0, t1],
              focusedPaneIndex: focusedPane,
              replyExpanded: replyExpanded,
              onReplyExpandedChanged: (v) =>
                  setState(() => replyExpanded = v),
              leftOffsetPx: 0,
              onFocusPane: (idx) => setState(() => focusedPane = idx),
              onToggleMaximize: (_) {},
              onClosePane: (_) {},
              onSwapPaneThread: (_) {},
              onCreateThreadForPane: (_) {},
              onInspectDiff: (_, __, {initialPath}) {},
              onInspectSubagent: (_, __) {},
              onInspectPlan: (_, __, ___) {},
              onPickImage: () async => PickedImageData(
                bytes: _kTinyPng,
                mimeType: 'image/png',
                fileName: 'pane0_secret.png',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Attach an image to pane 0 (t0) via composer '+' -> attach image
    final addBtn = find.byKey(const Key('composer_add_btn'));
    expect(addBtn, findsOneWidget);
    await tester.tap(addBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('attach_image_btn')));
    await tester.pumpAndSettle();
    // Composer should now have an attachment preview image
    expect(find.byType(Image), findsAtLeastNWidgets(1));

    // Now reuse a user message from pane 1 (t1) via long-press -> user_action_reuse
    final pane1Finder = find.byKey(const Key('multi_pane_cell_1'));
    expect(pane1Finder, findsOneWidget);
    final t1UserMsg = ctrl.timelineFor(t1)!
        .entries
        .firstWhere((e) => e.kind == TimelineEntryKind.userMessage)
        .text;
    await tester.longPress(
      find.descendant(of: pane1Finder, matching: find.text(t1UserMsg)).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('user_action_reuse')));
    await tester.pumpAndSettle();

    // Pane 0's pending attachment MUST have been cleared when switching to pane 1
    expect(focusedPane, equals(1));
    expect(find.byType(Image), findsNothing);

    // Sending from pane 1 must NOT transmit pane 0's attachment
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();
    expect(sentByThread[t1], isNotNull);
    expect(sentByThread[t1], isEmpty);
  });

  test(
      'createThread clears previous unpinned subscription even if socket drops before unsubscribe runs',
      () async {
    final hostStore = HostStore(InMemoryKeyValueStore());
    final ctrl = SessionController(
      hostStore: hostStore,
      clientFactory: _DropAfterCreateClient.new,
      autoReconnectDelays: const [],
    );
    addTearDown(ctrl.dispose);

    final ok = await ctrl.connectSavedHost(
      const HostProfile(
        daemonId: 'd_drop',
        daemonName: 'Drop Test Host',
        url: 'ws://127.0.0.1:9999',
        daemonIdentityPub: 'pub_drop_test',
        addedAt: 1,
      ),
    );
    expect(ok, isTrue);
    final prevId = ctrl.threads.first.threadId;
    await ctrl.selectThread(prevId);
    expect(ctrl.isThreadSubscribed(prevId), isTrue);

    final created = await ctrl.createThread('/repo/next');
    expect(created, isTrue);
    expect(ctrl.selectedThreadId, isNot(equals(prevId)));
    expect(ctrl.isThreadSubscribed(prevId), isFalse);
  });
}

class _DropAfterCreateClient extends DemoKiteonClient {
  _DropAfterCreateClient(super.options);

  bool _dropped = false;

  @override
  bool get isConnected => !_dropped && super.isConnected;

  @override
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    final created = await super.createThread(
      cwd: cwd,
      engineId: engineId,
      modelId: modelId,
      title: title,
      workspaceId: workspaceId,
    );
    _dropped = true;
    return created;
  }
}

class _RecordingAttachmentClient extends DemoKiteonClient {
  _RecordingAttachmentClient(super.options, {required this.onSend});

  final void Function(String threadId, List<PromptImageAttachment> attachments)
      onSend;

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    String? clientMessageId,
    List<PromptImageAttachment> attachments = const [],
    String? delivery,
  }) async {
    onSend(threadId, attachments);
    return super.sendPrompt(
      threadId,
      text,
      clientMessageId: clientMessageId,
      attachments: attachments,
    );
  }
}
