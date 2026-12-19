import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/pairing_page.dart';
import 'package:kiteon_mobile/ui/qr_scan_page.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';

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
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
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
  Future<SyncBatch> subscribeThread(String threadId, {int afterSeq = 0, String? syncEpoch}) async {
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
  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
    String? delivery,
  }) async {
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
    Map<String, Object?>? answers,
    Map<String, Object?>? updatedInput,
    String? message,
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

class _FailingConnectFakeClient extends _FakeKiteonClient {
  _FailingConnectFakeClient(super.options, super.harness);

  @override
  Future<ServerReadyInfo> connect() async {
    throw KiteonClientException('Host unreachable', code: 'CONNECT_FAILED');
  }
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
  Future<ThreadSummary> createThread({
    required String cwd,
    String? engineId,
    String? modelId,
    String? title,
    String? workspaceId,
  }) async {
    if (shouldFailCreate()) {
      throw KiteonClientException('Workspace path does not exist', code: 'INVALID_CWD');
    }
    return super.createThread(cwd: cwd, engineId: engineId, modelId: modelId, title: title, workspaceId: workspaceId);
  }

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
    String? delivery,
  }) async {
    if (shouldFailSend()) {
      throw KiteonClientException('Daemon busy', code: 'BUSY');
    }
    return super.sendPrompt(threadId, text, clientMessageId: clientMessageId);
  }
}

void main() {
  testWidgets('Full pairing, streaming, permission approval, reconnect afterSeq, host switcher, and narrow/wide layouts',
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

    // Narrow single-pane (< 600dp)
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();

    // 0. Minimalist landing keeps manual URI form collapsed by default
    expect(find.byKey(const Key('scan_qr_btn')), findsOneWidget);
    expect(find.byKey(const Key('scan_qr_gallery_btn')), findsOneWidget);
    expect(find.byKey(const Key('pairing_uri_field')), findsNothing);
    await tester.tap(find.byKey(const Key('toggle_manual_uri_btn')));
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

    // 4. Send prompt -> shimmering reasoning + permission banner appears; tapping Allow resolves & streams reply
    await tester.enterText(find.byKey(const Key('prompt_input_field')), 'Write hello.txt');
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byKey(const Key('permission_banner_perm_1')), findsOneWidget);
    expect(find.byKey(const Key('cancel_turn_btn')), findsOneWidget);

    await tester.tap(find.byKey(const Key('perm_opt_allow')));
    await tester.pumpAndSettle();

    expect(harness.lastPermissionReply, equals('selected:allow'));
    expect(find.byKey(const Key('permission_banner_perm_1')), findsNothing);
    expect(find.text('Done writing hello.txt.'), findsOneWidget);

    // 5. Switch to wide dual-pane (>= 600dp) and verify side-by-side shell renders cleanly
    tester.view.physicalSize = const Size(840, 800);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('wide_dual_pane_shell')), findsOneWidget);
    expect(find.text('Done writing hello.txt.'), findsOneWidget);

    // 6. Reconnect & Sync (via Host Switcher) passes exact lastSeq without duplicating entries
    final seqBeforeSync = controller.activeTimeline!.lastSeq;
    final entryCountBeforeSync = controller.activeTimeline!.entries.length;
    await tester.tap(find.byKey(const Key('host_switcher_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sheet_reconnect_sync_btn')));
    await tester.pumpAndSettle();
    expect(controller.lastError, isNull);
    expect(harness.connectCalls, equals(2));
    expect(harness.recordedAfterSeqs.last, equals(seqBeforeSync));
    expect(controller.activeTimeline!.entries.length, equals(entryCountBeforeSync));

    // 7. Bilingual toggle via Settings switches to Simplified Chinese cleanly
    await tester.tap(find.byKey(const Key('settings_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
      of: find.byKey(const Key('settings_locale_segment')),
      matching: find.text('中文'),
    ));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('任务主页'), findsOneWidget);

    // 8. Cancel an in-flight turn from the UI Stop button
    await tester.enterText(find.byKey(const Key('prompt_input_field')), 'Long running task');
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('cancel_turn_btn')), findsOneWidget);

    await tester.tap(find.byKey(const Key('cancel_turn_btn')));
    await tester.pumpAndSettle();
    expect(harness.cancelCalls, equals(1));
    expect(find.byKey(const Key('send_prompt_btn')), findsOneWidget);

    // 9. Open Host Switcher -> Disconnect keeps user in Task Home with offline reconnect strip (A1)
    await tester.tap(find.byKey(const Key('host_switcher_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sheet_disconnect_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('offline_reconnect_strip')), findsOneWidget);

    // 10. Removing the only saved host requires confirmation, then auto-dismisses the bottom sheet and returns to PairingPage (P1-1, P1-25)
    await tester.tap(find.byKey(const Key('host_switcher_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('remove_host_btn_daemon_1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm_remove_host_btn')));
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsNothing);
    expect(find.byKey(const Key('scan_qr_btn')), findsOneWidget);
    await tester.tap(find.byKey(const Key('toggle_manual_uri_btn')));
    await tester.pumpAndSettle();
    final uriField = tester.widget<TextField>(find.byKey(const Key('pairing_uri_field')));
    expect(uriField.controller!.text, isEmpty, reason: 'One-time pairing URI must never linger');

    controller.dispose();
  });

  testWidgets('P0-1 & P1-7: QrScanPage mid-pop scan does not double-pop, and failed QR scan hides pairingToken from field',
      (tester) async {
    final kv = InMemoryKeyValueStore();
    final harness = _FakeDaemonHarness();
    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) => _FailingConnectFakeClient(opts, harness),
    );

    final validUri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      pairingToken: toBase64Url(randomBytes(32)),
      daemonName: 'Offline Host',
    ));

    void Function(String)? triggerScan;

    await tester.pumpWidget(KiteonApp(
      controller: controller,
      qrScannerSurfaceBuilder: (context, onRawScanned) {
        triggerScan = onRawScanned;
        return const SizedBox.expand();
      },
    ));
    await tester.pumpAndSettle();

    // Enter Demo Mode -> open Host Switcher -> Pair New Host (modal PairingPage)
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('host_switcher_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sheet_add_host_btn')));
    await tester.pumpAndSettle();

    // Open QR scanner -> tap Paste fallback -> fire late barcode mid-pop transition
    await tester.tap(find.byKey(const Key('scan_qr_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('qr_paste_fallback_btn')));
    await tester.pump(const Duration(milliseconds: 50));
    triggerScan!(validUri);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // Modal PairingPage must still be open (was NOT double-popped!)
    expect(find.byKey(const Key('scan_qr_btn')), findsOneWidget);

    // Scan valid QR against unreachable host -> fails cleanly, does NOT leak token into TextField
    await tester.tap(find.byKey(const Key('scan_qr_btn')));
    await tester.pumpAndSettle();
    triggerScan!(validUri);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pairing_error_text')), findsOneWidget);
    await tester.tap(find.byKey(const Key('toggle_manual_uri_btn')));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byKey(const Key('pairing_uri_field')));
    expect(field.controller!.text, isEmpty, reason: 'Scanned pairingToken must never be exposed in TextField');

    // Popping modal PairingPage returns cleanly to Demo Mode with NO leaked error banner (P1-1 & P2-2)
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('demo_mode_banner')), findsOneWidget);
    expect(find.byKey(const Key('connected_error_banner')), findsNothing);

    controller.dispose();
  });

  testWidgets('P1-2: System Back button on narrow ConversationPane returns to thread list', (tester) async {
    final kv = InMemoryKeyValueStore();
    final controller = SessionController(hostStore: HostStore(kv));

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('thread_row_demo_thr_auth')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('narrow_conversation_pane')), findsOneWidget);

    // Simulate Android hardware/gesture Back press
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('narrow_thread_list')), findsOneWidget);

    controller.dispose();
  });

  testWidgets('QR scan validates invalid codes and auto-connects on valid kiteon://pair QR', (tester) async {
    final kv = InMemoryKeyValueStore();
    final harness = _FakeDaemonHarness();
    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) => _FakeKiteonClient(opts, harness),
    );

    final validUri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      pairingToken: toBase64Url(randomBytes(32)),
      daemonName: 'QR Host',
    ));

    void Function(String)? triggerScan;

    await tester.pumpWidget(KiteonApp(
      controller: controller,
      qrScannerSurfaceBuilder: (context, onRawScanned) {
        triggerScan = onRawScanned;
        return const SizedBox.expand();
      },
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('scan_qr_btn')));
    await tester.pumpAndSettle();
    expect(triggerScan, isNotNull);

    // Stray non-Kiteon QR code shows inline validation hint and stays in scanner
    triggerScan!('https://example.com/not-kiteon');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('qr_invalid_hint')), findsOneWidget);
    expect(harness.connectCalls, equals(0));

    // Valid kiteon://pair QR pops scanner and connects automatically
    triggerScan!(validUri);
    await tester.pumpAndSettle();
    expect(harness.connectCalls, equals(1));
    expect(find.byKey(const Key('host_switcher_btn')), findsOneWidget);

    controller.dispose();
  });

  testWidgets('Offline Demo Mode renders workspaces, interactive approval, and exits cleanly without saving hosts',
      (tester) async {
    final kv = InMemoryKeyValueStore();
    final controller = SessionController(hostStore: HostStore(kv));

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(KiteonApp(controller: controller));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('enter_demo_btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('demo_mode_banner')), findsOneWidget);
    expect(find.byKey(const Key('thread_row_demo_thr_auth')), findsOneWidget);
    expect(await kv.read('kiteon.paired_hosts.v1'), isNull, reason: 'Demo Mode must not write to HostStore');

    // Switch to By Workspace grouping and verify workspace header appears
    await tester.tap(find.byKey(const Key('task_mode_workspaces')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('ws_group_/workspace/kiteon-mobile')), findsOneWidget);

    // Open pending approval demo thread and approve it
    await tester.tap(find.byKey(const Key('thread_row_demo_thr_auth')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('permission_banner_demo_perm_1')), findsOneWidget);

    await tester.tap(find.byKey(const Key('perm_opt_allow_once')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('permission_banner_demo_perm_1')), findsNothing);

    // Exit demo mode -> returns cleanly to PairingPage
    await tester.tap(find.byKey(const Key('exit_demo_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('scan_qr_btn')), findsOneWidget);

    controller.dispose();
  });

  testWidgets('Cold start with saved host opens Task Home directly and auto-connects (A1)', (tester) async {
    final kv = InMemoryKeyValueStore();
    final store = HostStore(kv);
    await store.saveHost(HostProfile(
      daemonId: 'daemon_1',
      daemonName: 'Workstation',
      url: 'ws://127.0.0.1:8765/ws',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      addedAt: 100,
    ));

    final harness = _FakeDaemonHarness();
    final controller = SessionController(
      hostStore: store,
      clientFactory: (opts) => _FakeKiteonClient(opts, harness),
    );

    await tester.pumpWidget(KiteonApp(controller: controller, autoConnectOnStart: true));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('host_switcher_btn')), findsOneWidget);
    expect(find.byKey(const Key('pairing_uri_field')), findsNothing);
    expect(harness.connectCalls, equals(1));

    controller.dispose();
  });

  testWidgets('Thread-list error visibility, failed send keeps draft, and multi-permission small viewport no overflow',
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
    await tester.ensureVisible(find.byKey(const Key('toggle_manual_uri_btn')));
    await tester.tap(find.byKey(const Key('toggle_manual_uri_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('pairing_uri_field')), validUri);
    await tester.ensureVisible(find.byKey(const Key('pair_connect_btn')));
    await tester.pumpAndSettle();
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

  testWidgets('Batch 3: PairingPage supports gallery QR import and safe clipboard auto-detect without echoing token',
      (tester) async {
    final kv = InMemoryKeyValueStore();
    final harness = _FakeDaemonHarness();
    final controller = SessionController(
      hostStore: HostStore(kv),
      clientFactory: (opts) => _FakeKiteonClient(opts, harness),
    );
    addTearDown(controller.dispose);

    final secretTok = toBase64Url(randomBytes(32));
    final relayUri = buildPairingUri(PairingUriData(
      version: kiteonProtocolVersion,
      url: 'ws://127.0.0.1:8765/ws',
      relayUrl: 'wss://relay.example/c/testchan',
      daemonIdentityPub: toBase64Url(randomBytes(32)),
      pairingToken: secretTok,
      daemonName: 'Desktop Hub',
    ));

    var galleryFail = true;
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: PairingPage(
        controller: controller,
        strings: const KiteonStrings(true),
        clipboardReader: () async => relayUri,
        galleryQrPicker: (s) async => galleryFail
            ? GalleryQrResult(errorMessage: s.qrGalleryNotFound)
            : GalleryQrResult(uri: relayUri),
      ),
    ));
    await tester.pumpAndSettle();

    // 1. Clipboard auto-detect shows banner with relay hint and NEVER leaks raw token text
    expect(find.byKey(const Key('clipboard_pair_banner')), findsOneWidget);
    expect(find.textContaining(secretTok), findsNothing);
    expect(find.textContaining('4G/5G'), findsOneWidget);

    // Dismissing hides clipboard banner
    await tester.tap(find.byKey(const Key('clipboard_pair_dismiss_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('clipboard_pair_banner')), findsNothing);

    // 2. Gallery QR error surfaces cleanly without crashing
    await tester.tap(find.byKey(const Key('scan_qr_gallery_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pairing_error_text')), findsOneWidget);
    expect(harness.connectCalls, equals(0));

    // 3. Valid gallery QR connects immediately
    galleryFail = false;
    await tester.tap(find.byKey(const Key('scan_qr_gallery_btn')));
    await tester.pumpAndSettle();
    expect(harness.connectCalls, equals(1));

    // 4. Non-retryable clipboard failure dismisses stale clipboard banner immediately (P1 #4 regression)
    final expiredCtrl = SessionController(
      hostStore: HostStore(InMemoryKeyValueStore()),
      clientFactory: (_) => throw KiteonClientException('Expired', code: 'INVALID_PAIRING_TOKEN'),
    );
    addTearDown(expiredCtrl.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: PairingPage(
        key: const ValueKey('expired_pairing_page'),
        controller: expiredCtrl,
        strings: const KiteonStrings(false),
        clipboardReader: () async => relayUri,
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('clipboard_pair_banner')), findsOneWidget);
    await tester.tap(find.byKey(const Key('clipboard_pair_connect_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('clipboard_pair_banner')), findsNothing);
    expect(find.byKey(const Key('pairing_error_text')), findsOneWidget);

    // 5. Tight 320x568 @ 2.0x textScale zero-overflow check on PairingPage & QrScanPage fallback (P1 #3 regression)
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    const qrChannel = MethodChannel('dev.kiteon/qr_scanner');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      qrChannel,
      (call) async => throw PlatformException(code: 'CAMERA_UNAVAILABLE'),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(qrChannel, null);
    });

    for (final isZh in [false, true]) {
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(size: Size(320, 568), textScaler: TextScaler.linear(2.0)),
        child: MaterialApp(
          theme: buildKiteonTheme(Brightness.light),
          home: PairingPage(
            key: ValueKey('tight_pairing_$isZh'),
            controller: controller,
            strings: KiteonStrings(isZh),
            isModal: true,
            clipboardReader: () async => relayUri,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(size: Size(320, 568), textScaler: TextScaler.linear(2.0)),
        child: MaterialApp(
          theme: buildKiteonTheme(Brightness.light),
          home: QrScanPage(
            key: ValueKey('tight_qr_$isZh'),
            strings: KiteonStrings(isZh),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('qr_gallery_fallback_btn')), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });
}
