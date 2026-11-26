import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';

class _FakeKiteonClient extends KiteonClient {
  _FakeKiteonClient(super.options, this.harness);

  final _FakeDaemonHarness harness;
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
    harness.connectCalls += 1;
    harness.lastClient = this;
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(daemonId: 'daemon_1', daemonName: 'Mock Host', paired: true);
  }

  @override
  Future<List<ThreadSummary>> listThreads() async => List.unmodifiable(harness.threads);

  @override
  Future<ThreadSummary> createThread({required String cwd, String? engineId, String? title}) async {
    final t = ThreadSummary(
      threadId: 'thr_1',
      title: 'Workspace',
      cwd: cwd,
      activeSegmentId: 'seg_1',
      activeEngineId: 'agy',
      status: 'idle',
      latestSeq: 1,
      createdAt: 100,
      updatedAt: 100,
    );
    harness.threads = [t];
    harness.events = [
      const EventRecord(
        seq: 1,
        ts: 100,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'segment_started',
        payload: {'engineId': 'agy'},
      ),
    ];
    return t;
  }

  @override
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0}) async {
    harness.recordedAfterSeqs.add(afterSeq);
    final missed = harness.events.where((e) => e.seq > afterSeq).toList(growable: false);
    final latestSeq = harness.events.isEmpty ? 0 : harness.events.last.seq;
    final batch = SyncBatch(
      threadId: threadId,
      thread: harness.threads.first,
      segments: const [],
      events: missed,
      latestSeq: latestSeq,
      pendingPermissions: List.unmodifiable(harness.pendingPermissions),
      config: const SessionConfigSnapshot(currentModeId: 'default'),
    );
    _sync.add(batch);
    return batch;
  }

  @override
  Future<void> sendPrompt(String threadId, String text, {String? clientMessageId}) async {
    _emit(EventRecord(
      seq: harness.nextSeq(),
      ts: 200,
      threadId: threadId,
      segmentId: 'seg_1',
      kind: 'user_message',
      payload: {'text': text},
    ));
    _emit(EventRecord(
      seq: harness.nextSeq(),
      ts: 201,
      threadId: threadId,
      segmentId: 'seg_1',
      kind: 'thought_chunk',
      payload: const {'text': 'Checking files...'},
    ));
    const perm = PendingPermission(
      requestId: 'perm_1',
      threadId: 'thr_1',
      segmentId: 'seg_1',
      title: 'Write hello.txt',
      locations: ['C:/workspace/hello.txt'],
      options: [
        PermissionOption(optionId: 'allow', name: 'Allow', kind: 'allow_once'),
        PermissionOption(optionId: 'deny', name: 'Deny', kind: 'reject_once'),
      ],
      createdAt: 202,
    );
    harness.pendingPermissions = [perm];
    _emit(EventRecord(
      seq: harness.nextSeq(),
      ts: 202,
      threadId: threadId,
      segmentId: 'seg_1',
      kind: 'permission_request',
      payload: const {
        'requestId': 'perm_1',
        'threadId': 'thr_1',
        'segmentId': 'seg_1',
        'title': 'Write hello.txt',
        'locations': ['C:/workspace/hello.txt'],
        'options': [
          {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
          {'optionId': 'deny', 'name': 'Deny', 'kind': 'reject_once'},
        ],
        'createdAt': 202,
      },
    ));
  }

  @override
  Future<void> replyPermission({
    required String threadId,
    required String requestId,
    required String outcome,
    String? optionId,
  }) async {
    harness.lastPermissionReply = '$outcome:$optionId';
    harness.pendingPermissions = const [];
    _emit(EventRecord(
      seq: harness.nextSeq(),
      ts: 205,
      threadId: threadId,
      segmentId: 'seg_1',
      kind: 'permission_resolved',
      payload: {'requestId': requestId, 'outcome': outcome, 'optionId': optionId},
    ));
    _emit(EventRecord(
      seq: harness.nextSeq(),
      ts: 206,
      threadId: threadId,
      segmentId: 'seg_1',
      kind: 'message_chunk',
      payload: const {'text': 'Done writing hello.txt.'},
    ));
    _emit(EventRecord(
      seq: harness.nextSeq(),
      ts: 207,
      threadId: threadId,
      segmentId: 'seg_1',
      kind: 'turn_completed',
      payload: const {'stopReason': 'end_turn'},
    ));
  }

  @override
  Future<bool> cancelTurn(String threadId) async {
    harness.cancelCalls += 1;
    harness.pendingPermissions = const [];
    _emit(EventRecord(
      seq: harness.nextSeq(),
      ts: 210,
      threadId: threadId,
      segmentId: 'seg_1',
      kind: 'turn_completed',
      payload: const {'stopReason': 'cancelled'},
    ));
    return true;
  }

  void _emit(EventRecord e) {
    harness.events.add(e);
    if (!_ev.isClosed) _ev.add(e);
  }

  @override
  Future<void> dispose() async {
    _connected = false;
    await _ev.close();
    await _sync.close();
    await _upd.close();
    await _st.close();
  }
}

class _FakeDaemonHarness {
  int connectCalls = 0;
  int cancelCalls = 0;
  String? lastPermissionReply;
  List<ThreadSummary> threads = [];
  List<EventRecord> events = [];
  List<PendingPermission> pendingPermissions = [];
  List<int> recordedAfterSeqs = [];
  _FakeKiteonClient? lastClient;

  int nextSeq() => events.isEmpty ? 1 : events.last.seq + 1;
}

void main() {
  testWidgets('Full pairing, streaming, permission approval, reconnect afterSeq, and narrow/wide layouts',
      (tester) async {
    final kv = InMemoryKeyValueStore();
    final harness = _FakeDaemonHarness();
    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) => _FakeKiteonClient(opts, harness),
    );

    final dpk = toBase64Url(randomBytes(32));
    final tok = toBase64Url(randomBytes(32));
    final validUri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: dpk,
      pairingToken: tok,
      daemonName: 'Mock Host',
    ));

    // Test narrow single-pane (< 600dp)
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();

    // 1. Invalid URI shows validation error without connecting
    await tester.enterText(find.byKey(const Key('pairing_uri_field')), 'http://invalid');
    await tester.tap(find.byKey(const Key('pair_connect_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pairing_error_text')), findsOneWidget);
    expect(harness.connectCalls, equals(0));

    // 2. Valid URI connects and persists host WITHOUT storing pairingToken
    await tester.enterText(find.byKey(const Key('pairing_uri_field')), validUri);
    await tester.tap(find.byKey(const Key('pair_connect_btn')));
    await tester.pumpAndSettle();
    expect(harness.connectCalls, equals(1));
    expect(find.byKey(const Key('narrow_thread_list')), findsOneWidget);

    final rawSavedHosts = await kv.read('kiteon.paired_hosts.v1');
    expect(rawSavedHosts, isNotNull);
    expect(rawSavedHosts!.contains(tok), isFalse, reason: 'One-time pairingToken must never be persisted');

    // 3. Create thread -> enters narrow conversation pane
    await tester.tap(find.byKey(const Key('create_thread_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('new_thread_cwd_field')), 'C:\\workspace');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('narrow_conversation_pane')), findsOneWidget);

    // 4. Send prompt -> permission banner appears; tapping Allow resolves & streams reply
    await tester.enterText(find.byKey(const Key('prompt_input_field')), 'Write hello.txt');
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('permission_banner_perm_1')), findsOneWidget);
    expect(find.byKey(const Key('cancel_turn_btn')), findsOneWidget);

    await tester.tap(find.byKey(const Key('perm_opt_allow')));
    await tester.pumpAndSettle();

    expect(harness.lastPermissionReply, equals('selected:allow'));
    expect(find.byKey(const Key('permission_banner_perm_1')), findsNothing);
    expect(find.text('Done writing hello.txt.'), findsOneWidget);

    // 5. Reconnect & Sync passes exact lastSeq without duplicating entries
    final seqBeforeSync = controller.activeTimeline!.lastSeq;
    final entryCountBeforeSync = controller.activeTimeline!.entries.length;
    await tester.tap(find.byKey(const Key('reconnect_sync_btn')));
    await tester.pumpAndSettle();
    expect(controller.lastError, isNull);
    expect(
      harness.connectCalls,
      equals(2),
      reason: 'isBusy=${controller.isBusy} activeHost=${controller.activeHost?.daemonId} '
          'state=${controller.connectionState} recordedAfterSeqs=${harness.recordedAfterSeqs}',
    );
    expect(harness.recordedAfterSeqs.last, equals(seqBeforeSync));
    expect(controller.activeTimeline!.entries.length, equals(entryCountBeforeSync));

    // 6. Switch to wide dual-pane (>= 600dp) and verify side-by-side shell renders cleanly
    tester.view.physicalSize = const Size(840, 800);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('wide_dual_pane_shell')), findsOneWidget);
    expect(find.text('Done writing hello.txt.'), findsOneWidget);

    // 7. Bilingual toggle switches to Simplified Chinese cleanly
    await tester.tap(find.byKey(const Key('locale_toggle_btn')));
    await tester.pumpAndSettle();
    expect(find.text('EN'), findsOneWidget);

    // 8. Cancel an in-flight turn from the UI Stop button
    await tester.enterText(find.byKey(const Key('prompt_input_field')), 'Long running task');
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('cancel_turn_btn')), findsOneWidget);

    await tester.tap(find.byKey(const Key('cancel_turn_btn')));
    await tester.pumpAndSettle();
    expect(harness.cancelCalls, equals(1));
    expect(find.byKey(const Key('send_prompt_btn')), findsOneWidget);

    // 9. Disconnecting reveals pairing view with URI input already cleared (no lingering pairingToken)
    await tester.tap(find.byKey(const Key('disconnect_btn')));
    await tester.pumpAndSettle();
    final uriField = tester.widget<TextField>(find.byKey(const Key('pairing_uri_field')));
    expect(uriField.controller!.text, isEmpty, reason: 'One-time pairing URI must be cleared after pairing');

    controller.dispose();
  });

  testWidgets('P2-7 & P2-8: Thread-list error visibility, failed send keeps draft, and multi-permission small viewport no overflow',
      (tester) async {
    final kv = InMemoryKeyValueStore();
    final harness = _FakeDaemonHarness();
    var failCreate = true;
    var failSend = true;
    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) => _FailableFakeClient(
        opts,
        harness,
        shouldFailCreate: () => failCreate,
        shouldFailSend: () => failSend,
      ),
    );

    final validUri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      pairingToken: toBase64Url(randomBytes(32)),
      daemonName: 'Mock Host',
    ));

    // Compact viewport (simulating narrow screen with soft keyboard open)
    tester.view.physicalSize = const Size(360, 480);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('pairing_uri_field')), validUri);
    await tester.tap(find.byKey(const Key('pair_connect_btn')));
    await tester.pumpAndSettle();

    // Failed createThread shows connected_error_banner even with no thread selected
    await tester.tap(find.byKey(const Key('create_thread_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('new_thread_cwd_field')), '/nonexistent');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('connected_error_banner')), findsOneWidget);

    // Succeed creating thread
    failCreate = false;
    await tester.tap(find.byKey(const Key('create_thread_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('new_thread_cwd_field')), '/workspace');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    // Failed sendPrompt must preserve user draft text
    await tester.enterText(find.byKey(const Key('prompt_input_field')), 'Important unsent draft');
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pumpAndSettle();
    final promptField = tester.widget<TextField>(find.byKey(const Key('prompt_input_field')));
    expect(promptField.controller!.text, equals('Important unsent draft'));
    expect(find.byKey(const Key('connected_error_banner')), findsOneWidget);

    // Emit 3 simultaneous pending permissions on 360x480 viewport -> must NOT trigger RenderFlex overflow
    for (var i = 1; i <= 3; i++) {
      harness.lastClient!._emit(EventRecord(
        seq: harness.nextSeq(),
        ts: 300 + i,
        threadId: 'thr_1',
        segmentId: 'seg_1',
        kind: 'permission_request',
        payload: {
          'requestId': 'perm_multi_$i',
          'threadId': 'thr_1',
          'segmentId': 'seg_1',
          'title': 'Approve workspace command #$i with extra details',
          'locations': ['/workspace/file_$i.dart'],
          'options': const [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            {'optionId': 'deny', 'name': 'Deny', 'kind': 'reject_once'},
          ],
          'createdAt': 300 + i,
        },
      ));
    }
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('permission_banner_perm_multi_1')), findsOneWidget);

    controller.dispose();
  });
}

class _FailableFakeClient extends _FakeKiteonClient {
  _FailableFakeClient(
    super.options,
    super.harness, {
    required this.shouldFailCreate,
    required this.shouldFailSend,
  });

  final bool Function() shouldFailCreate;
  final bool Function() shouldFailSend;

  @override
  Future<ThreadSummary> createThread({required String cwd, String? engineId, String? title}) async {
    if (shouldFailCreate()) {
      throw KiteonClientException('Workspace path does not exist', code: 'INVALID_CWD');
    }
    return super.createThread(cwd: cwd, engineId: engineId, title: title);
  }

  @override
  Future<void> sendPrompt(String threadId, String text, {String? clientMessageId}) async {
    if (shouldFailSend()) {
      throw KiteonClientException('Daemon busy', code: 'BUSY');
    }
    return super.sendPrompt(threadId, text, clientMessageId: clientMessageId);
  }
}
