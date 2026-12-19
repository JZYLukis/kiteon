import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/state/draft_store.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/send_queue_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/conversation_pane.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';

class _MultiPaneFakeClient extends KiteonClient {
  _MultiPaneFakeClient(super.options, {this.withRuntimeConfig = false});

  final bool withRuntimeConfig;

  bool _connected = false;
  final StreamController<EventRecord> _ev =
      StreamController<EventRecord>.broadcast();
  final StreamController<SyncBatch> _sync =
      StreamController<SyncBatch>.broadcast();
  final StreamController<ThreadSummary> _upd =
      StreamController<ThreadSummary>.broadcast();
  final StreamController<String> _del = StreamController<String>.broadcast();
  final StreamController<KiteonConnectionState> _st =
      StreamController<KiteonConnectionState>.broadcast();

  final List<String> subscribeLog = [];
  final List<String> unsubscribeLog = [];
  final List<({String threadId, String text})> sentPrompts = [];
  final List<({String threadId, String requestId, String outcome})>
      permissionReplies = [];
  final List<String> cancelledThreads = [];

  final List<ThreadSummary> threads = [
    const ThreadSummary(
      threadId: 'th_mp_1',
      title: 'Alpha Auth Diffs',
      cwd: '/repo/kiteon',
      activeSegmentId: 'seg_1',
      activeEngineId: 'claude',
      status: 'idle',
      latestSeq: 2,
      createdAt: 1763000000000,
      updatedAt: 1763000400000,
    ),
    const ThreadSummary(
      threadId: 'th_mp_2',
      title: 'Beta Approval Task',
      cwd: '/repo/kiteon',
      activeSegmentId: 'seg_2',
      activeEngineId: 'codex',
      status: 'waiting_permission',
      latestSeq: 2,
      createdAt: 1763000000000,
      updatedAt: 1763000300000,
    ),
    const ThreadSummary(
      threadId: 'th_mp_3',
      title: 'Gamma Tests',
      cwd: '/repo/kiteon',
      activeSegmentId: 'seg_3',
      activeEngineId: 'claude',
      status: 'running',
      latestSeq: 1,
      createdAt: 1763000000000,
      updatedAt: 1763000200000,
    ),
    const ThreadSummary(
      threadId: 'th_mp_4',
      title: 'Delta Docs',
      cwd: '/repo/kiteon',
      activeSegmentId: 'seg_4',
      activeEngineId: 'codex',
      status: 'idle',
      latestSeq: 1,
      createdAt: 1763000000000,
      updatedAt: 1763000100000,
    ),
  ];

  @override
  Stream<EventRecord> get events => _ev.stream;
  @override
  Stream<SyncBatch> get syncBatches => _sync.stream;
  @override
  Stream<ThreadSummary> get threadUpdates => _upd.stream;
  @override
  Stream<String> get threadDeletes => _del.stream;
  @override
  Stream<KiteonConnectionState> get connectionStates => _st.stream;
  @override
  bool get isConnected => _connected;

  void emitEvent(EventRecord event) => _ev.add(event);

  void emitThreadDeleted(String threadId) {
    threads.removeWhere((t) => t.threadId == threadId);
    _del.add(threadId);
  }

  @override
  Future<ServerReadyInfo> connect() async {
    _connected = true;
    _st.add(KiteonConnectionState.connected);
    return const ServerReadyInfo(
      daemonId: 'd_mp',
      daemonName: 'Workstation',
      paired: true,
    );
  }

  @override
  Future<EngineCatalog> listEngines() async => const EngineCatalog(
        engines: [
          EngineDescriptor(id: 'claude', name: 'Claude', isDefault: true),
          EngineDescriptor(id: 'codex', name: 'Codex'),
        ],
        defaultEngineId: 'claude',
      );

  @override
  Future<List<ThreadSummary>> listThreads() async => List.unmodifiable(threads);

  @override
  Future<SyncBatch> subscribeThread(
    String threadId, {
    int afterSeq = 0,
    String? syncEpoch,
  }) async {
    subscribeLog.add(threadId);
    final t = threads.firstWhere((x) => x.threadId == threadId);
    final events = switch (threadId) {
      'th_mp_1' => const <EventRecord>[
          EventRecord(
            seq: 1,
            ts: 1763000100000,
            threadId: 'th_mp_1',
            segmentId: 'seg_1',
            kind: 'message_chunk',
            payload: {'text': 'Alpha summary ready.'},
          ),
          EventRecord(
            seq: 2,
            ts: 1763000101000,
            threadId: 'th_mp_1',
            segmentId: 'seg_1',
            kind: 'tool_call',
            payload: {
              'toolCallId': 'tc_mp_1',
              'title': 'Edit lib/alpha.dart',
              'kind': 'edit',
              'status': 'completed',
              'diffs': [
                {
                  'path': 'lib/alpha.dart',
                  'oldText': 'final v = 1;\n',
                  'newText': 'final v = 2;\n',
                },
              ],
            },
          ),
        ],
      'th_mp_2' => const <EventRecord>[
          EventRecord(
            seq: 1,
            ts: 1763000100000,
            threadId: 'th_mp_2',
            segmentId: 'seg_2',
            kind: 'message_chunk',
            payload: {'text': 'Beta needs permission.'},
          ),
        ],
      'th_mp_3' => const <EventRecord>[
          EventRecord(
            seq: 1,
            ts: 1763000100000,
            threadId: 'th_mp_3',
            segmentId: 'seg_3',
            kind: 'message_chunk',
            payload: {'text': 'Gamma test runner started.'},
          ),
        ],
      _ => const <EventRecord>[
          EventRecord(
            seq: 1,
            ts: 1763000100000,
            threadId: 'th_mp_4',
            segmentId: 'seg_4',
            kind: 'message_chunk',
            payload: {'text': 'Delta docs synced.'},
          ),
        ],
    };

    final pendingPerms = threadId == 'th_mp_2'
        ? const <PendingPermission>[
            PendingPermission(
              requestId: 'perm_beta_1',
              threadId: 'th_mp_2',
              segmentId: 'seg_2',
              toolCallId: 'tc_beta_1',
              createdAt: 1763000102000,
              title: 'Run unit tests',
              interactionType: 'permission',
              options: [
                PermissionOption(
                  optionId: 'allow_once',
                  name: 'Allow once',
                  kind: 'allow_once',
                ),
                PermissionOption(
                  optionId: 'reject_once',
                  name: 'Reject',
                  kind: 'reject_once',
                ),
              ],
            ),
          ]
        : const <PendingPermission>[];

    final config = withRuntimeConfig
        ? const SessionConfigSnapshot(
            currentModelId: 'claude-sonnet-4',
            currentModeId: 'code',
            configOptions: [
              ConfigOption(
                id: 'mode',
                name: 'Mode',
                category: 'mode',
                currentValue: 'code',
                options: [
                  ConfigOptionValue(value: 'code', name: 'Code'),
                  ConfigOptionValue(value: 'plan', name: 'Plan'),
                ],
              ),
              ConfigOption(
                id: 'model',
                name: 'Model',
                category: 'model',
                currentValue: 'claude-sonnet-4',
                options: [
                  ConfigOptionValue(
                      value: 'claude-sonnet-4', name: 'Claude Sonnet 4'),
                  ConfigOptionValue(
                      value: 'claude-opus-4', name: 'Claude Opus 4'),
                ],
              ),
            ],
          )
        : const SessionConfigSnapshot();

    final batch = SyncBatch(
      threadId: threadId,
      thread: t,
      segments: const [],
      events: events,
      fullReset: afterSeq == 0,
      latestSeq: t.latestSeq,
      pendingPermissions: pendingPerms,
      config: config,
    );
    _sync.add(batch);
    return batch;
  }

  @override
  Future<void> unsubscribeThread(String threadId) async {
    unsubscribeLog.add(threadId);
  }

  @override
  Future<void> sendPrompt(
    String threadId,
    String text, {
    List<PromptImageAttachment> attachments = const [],
    String? clientMessageId,
    String? delivery,
  }) async {
    sentPrompts.add((threadId: threadId, text: text));
  }

  @override
  Future<bool> cancelTurn(String threadId) async {
    cancelledThreads.add(threadId);
    return true;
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
    permissionReplies.add(
      (threadId: threadId, requestId: requestId, outcome: outcome),
    );
  }

  @override
  Future<void> disconnect() async {
    _connected = false;
    _st.add(KiteonConnectionState.disconnected);
  }

  @override
  Future<void> dispose() async {
    _connected = false;
    await _ev.close();
    await _sync.close();
    await _upd.close();
    await _del.close();
    await _st.close();
    await super.dispose();
  }
}

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 360));
}

Future<
    ({
      SessionController controller,
      _MultiPaneFakeClient client,
      UiPrefsController prefs,
      DraftStore drafts,
      SendQueueStore queue,
    })> _createConnectedMultiPaneEnv({
  List<_MultiPaneFakeClient>? createdClients,
  Locale? locale,
  bool withRuntimeConfig = false,
}) async {
  late _MultiPaneFakeClient latestClient;
  final kv = InMemoryKeyValueStore();
  final hostStore = HostStore(kv);
  final prefs = UiPrefsController(
    InMemoryBlobStore(),
    initialLocale: locale ?? const Locale('en'),
  );
  final drafts = DraftStore(InMemoryBlobStore());
  final queue = SendQueueStore(InMemoryBlobStore());
  await prefs.load();
  await drafts.load();
  await queue.load();
  final host = HostProfile(
    daemonId: 'd_mp',
    daemonName: 'Workstation',
    daemonIdentityPub: toBase64Url(randomBytes(32)),
    url: 'ws://127.0.0.1:4190/ws',
    addedAt: 1,
  );
  await hostStore.saveHost(host);

  final controller = SessionController(
    hostStore: hostStore,
    draftStore: drafts,
    sendQueueStore: queue,
    clientFactory: (opts) {
      latestClient =
          _MultiPaneFakeClient(opts, withRuntimeConfig: withRuntimeConfig);
      createdClients?.add(latestClient);
      return latestClient;
    },
  );
  await controller.initialize(autoConnect: false);
  await controller.connectSavedHost(host);
  await controller.selectThread('th_mp_1');
  return (
    controller: controller,
    client: latestClient,
    prefs: prefs,
    drafts: drafts,
    queue: queue,
  );
}

void main() {
  test(
      'SessionController supports concurrent pinned panes, per-thread actions, and reconnect recovery',
      () async {
    final created = <_MultiPaneFakeClient>[];
    final env = await _createConnectedMultiPaneEnv(createdClients: created);
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
    });
    final ctrl = env.controller;
    final c1 = env.client;

    await ctrl.setPinnedPaneThreads(['th_mp_1', 'th_mp_2', 'th_mp_3', 'th_mp_4']);
    expect(ctrl.pinnedPaneThreadIds,
        containsAll(['th_mp_1', 'th_mp_2', 'th_mp_3', 'th_mp_4']));
    expect(ctrl.isThreadSubscribed('th_mp_2'), isTrue);
    expect(ctrl.isThreadSubscribed('th_mp_3'), isTrue);
    expect(ctrl.isThreadSubscribed('th_mp_4'), isTrue);

    // Switching focus between already-pinned threads must NOT unsubscribe peers
    // nor trigger redundant subscribe_thread RPC round-trips.
    final subsBefore = c1.subscribeLog.length;
    c1.unsubscribeLog.clear();
    await ctrl.selectThread('th_mp_2');
    await ctrl.selectThread('th_mp_3');
    expect(c1.unsubscribeLog, isEmpty);
    expect(c1.subscribeLog.length, subsBefore);

    // Live streaming chunk arrives in unfocused pinned pane th_mp_4.
    var notified = 0;
    ctrl.addListener(() => notified++);
    c1.emitEvent(const EventRecord(
      seq: 2,
      ts: 1763000500000,
      threadId: 'th_mp_4',
      segmentId: 'seg_4',
      kind: 'message_chunk',
      payload: {'text': ' Live stream chunk.'},
    ));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(notified, greaterThan(0));
    expect(
      ctrl.timelineFor('th_mp_4')?.entries.any(
            (e) => e.text.contains('Live stream chunk.'),
          ),
      isTrue,
    );

    // Per-thread actions target explicit threadId even while th_mp_3 is focused.
    await ctrl.sendPrompt('Ping alpha', threadId: 'th_mp_1');
    await ctrl.replyPermission(
      requestId: 'perm_beta_1',
      outcome: 'selected',
      optionId: 'allow_once',
      threadId: 'th_mp_2',
    );
    await ctrl.cancelTurn('th_mp_3');
    expect(c1.sentPrompts.single, (threadId: 'th_mp_1', text: 'Ping alpha'));
    expect(c1.permissionReplies.single.threadId, 'th_mp_2');
    expect(c1.cancelledThreads.single, 'th_mp_3');

    // Background disconnect preserves pinned threads and reconnect re-subscribes all.
    await ctrl.disconnectForBackground();
    expect(ctrl.pinnedPaneThreadIds.length, 4);
    await ctrl.reconnectAndSync();
    final c2 = created.last;
    expect(
      c2.subscribeLog,
      containsAll(['th_mp_1', 'th_mp_2', 'th_mp_3', 'th_mp_4']),
    );

    // Deleting a pinned thread cleanly removes it from pinnedPaneThreadIds.
    c2.emitThreadDeleted('th_mp_4');
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.pinnedPaneThreadIds, isNot(contains('th_mp_4')));
  });

  testWidgets(
      'Multi-pane 2x2 grid, inline unfocused permission approval, and global row-aware composer',
      (tester) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv();
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
    });

    await tester
        .pumpWidget(KiteonApp(controller: env.controller, uiPrefs: env.prefs));
    await _pump(tester);

    // Switch to 4 Panes (2x2) via AppBar layout picker.
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_mode_grid4')));
    await _pump(tester);

    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);
    for (var i = 0; i < 4; i++) {
      expect(find.byKey(Key('multi_pane_cell_$i')), findsOneWidget);
    }
    expect(find.byKey(const Key('multi_pane_reply_strip')), findsOneWidget);
    // Zero embedded composer bars inside cells while idle.
    expect(find.byKey(const Key('prompt_input_field')), findsNothing);

    // Inline 1-tap permission approval inside cell 1 (Beta Approval Task) works
    // directly inside the multi-pane cell.
    expect(find.text('Allow once'), findsOneWidget);
    await tester.tap(find.text('Allow once'));
    await _pump(tester);
    expect(env.client.permissionReplies.length, 1);
    expect(env.client.permissionReplies.single.threadId, 'th_mp_2');
    expect(env.client.permissionReplies.single.requestId, 'perm_beta_1');

    // Focus top-left cell (Pane 1: Alpha Auth Diffs) and expand global composer.
    await tester.tap(find.byKey(const Key('multi_pane_cell_header_0')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
    await _pump(tester);

    // Top-row focus: overlays bottom row while keeping top-row cells visible.
    expect(find.byKey(const Key('multi_pane_composer_top_focus_layout')),
        findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_0')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_composer_scrim')), findsOneWidget);

    await tester.enterText(
        find.byKey(const Key('prompt_input_field')), 'Hello top pane');
    await _pump(tester);
    await tester.tap(find.byKey(const Key('send_prompt_btn')));
    await _pump(tester);

    expect(env.client.sentPrompts.last,
        (threadId: 'th_mp_1', text: 'Hello top pane'));
    // Automatically returns to idle 2x2 grid after send.
    expect(find.byKey(const Key('multi_pane_idle_workspace')), findsOneWidget);

    // Focus bottom-left cell (Pane 3: Gamma Tests) and expand global composer.
    await tester.tap(find.byKey(const Key('multi_pane_cell_header_2')));
    await _pump(tester);
    final targetLabel = tester.widget<Text>(
      find.byKey(const Key('multi_pane_reply_target_label')),
    );
    expect(targetLabel.data, contains('Gamma'));

    await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
    await _pump(tester);

    // Bottom-row focus: top row hides so bottom row glides cleanly above composer.
    expect(find.byKey(const Key('multi_pane_composer_bottom_focus_layout')),
        findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_0')), findsNothing);
    expect(find.byKey(const Key('multi_pane_cell_2')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_3')), findsOneWidget);

    // Escape collapses back to idle 2x2 grid.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_idle_workspace')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_0')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Temporary maximize, Multi-Pane <-> Companion Inspector round-trip, and pane close shrink',
      (tester) async {
    tester.view.physicalSize = const Size(840, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv();
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
    });

    await tester
        .pumpWidget(KiteonApp(controller: env.controller, uiPrefs: env.prefs));
    await _pump(tester);

    // Open 2x2 grid.
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_mode_grid4')));
    await _pump(tester);

    // Temporary maximize Pane 2 -> restores cleanly back to 2x2 grid.
    await tester.tap(find.byKey(const Key('pane_maximize_btn_1')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsNothing);
    expect(find.byKey(const Key('pane_restore_grid_btn')), findsOneWidget);
    await tester.tap(find.byKey(const Key('pane_restore_grid_btn')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);

    // Open Diff from cell 0 -> temporarily switches to Conversation | Inspector.
    await tester.tap(find.byKey(const Key('pane_diff_btn_0')));
    await _pump(tester);
    expect(find.byKey(const Key('companion_inspector_pane')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsNothing);

    // Closing Inspector restores the EXACT prior 2x2 grid untouched!
    await tester.tap(find.byKey(const Key('inspector_close_btn')));
    await _pump(tester);
    expect(find.byKey(const Key('companion_inspector_pane')), findsNothing);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_3')), findsOneWidget);

    // Closing panes shrinks 4 -> 3 -> 2 -> 1 cleanly.
    await tester.tap(find.byKey(const Key('pane_close_btn_3')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_split3TopTwo')), findsOneWidget);

    await tester.tap(find.byKey(const Key('pane_close_btn_2')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_cell_0')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_1')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_2')), findsNothing);

    await tester.tap(find.byKey(const Key('pane_close_btn_1')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_reply_strip')), findsNothing);
    expect(env.controller.pinnedPaneThreadIds, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Physical hinge snapping on 2x2, fold/unfold continuity, Alt+1..4 shortcuts, and ZH 600dp zero-overflow',
      (tester) async {
    tester.view.physicalSize = const Size(760, 820);
    tester.view.devicePixelRatio = 1.0;
    const hinge = ui.DisplayFeature(
      bounds: Rect.fromLTWH(378, 0, 4, 820),
      type: ui.DisplayFeatureType.hinge,
      state: ui.DisplayFeatureState.postureFlat,
    );
    tester.view.displayFeatures = const [hinge];
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv(locale: const Locale('zh'));
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
    });

    await tester
        .pumpWidget(KiteonApp(controller: env.controller, uiPrefs: env.prefs));
    await _pump(tester);

    // Switch to 2x2 grid with physical vertical hinge.
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_mode_grid4')));
    await _pump(tester);

    expect(find.byKey(const Key('multi_pane_hinge_divider_top')), findsOneWidget);
    expect(
        find.byKey(const Key('multi_pane_hinge_divider_bottom')), findsOneWidget);

    // Alt+3 keyboard shortcut shifts focus directly to Pane 3 (Gamma Tests).
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.digit3);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.digit3);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await _pump(tester);
    expect(env.controller.selectedThreadId, 'th_mp_3');

    // Fold to narrow cover screen (390x820): opens focused thread th_mp_3.
    tester.view.displayFeatures = const [];
    tester.view.physicalSize = const Size(390, 820);
    await _pump(tester);
    expect(find.byKey(const Key('narrow_conversation_pane')), findsOneWidget);
    expect(env.controller.selectedThreadId, 'th_mp_3');

    // Unfold back to 600dp (minimum wide width in ZH): restores exact 2x2 grid
    // with zero RenderFlex overflow.
    tester.view.physicalSize = const Size(600, 740);
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_0')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_3')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Batch 3 audit regressions: unfocused close keeps focus, 1120->700dp collapses sidebar, deleting maximized thread restores grid, Escape works after single-pane search',
      (tester) async {
    tester.view.physicalSize = const Size(1120, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv();
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
      env.queue.dispose();
    });

    await tester
        .pumpWidget(KiteonApp(controller: env.controller, uiPrefs: env.prefs));
    await _pump(tester);

    // Regression #9: Open in-pane search in single-pane mode, then enter 2x2;
    // Escape must NOT remain blocked by stale _inPaneOverlayActive.
    await tester.tap(find.byKey(const Key('toggle_search_btn')));
    await _pump(tester);

    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_mode_grid4')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);

    // At 1120dp, sidebar stays open alongside 2x2. Shrinking to 700dp must
    // reactively auto-collapse sidebar (Regression #4).
    expect(find.byKey(const Key('wide_sidebar_swipe_region')), findsOneWidget);
    tester.view.physicalSize = const Size(700, 820);
    await _pump(tester);
    expect(find.byKey(const Key('wide_sidebar_swipe_region')), findsNothing);
    expect(find.byKey(const Key('toggle_pane_expanded_btn')), findsOneWidget);

    // Maximize Pane 1, then press Escape -> restores 2x2 grid (proves stale
    // _inPaneOverlayActive from single-pane search did NOT block Escape!).
    await tester.tap(find.byKey(const Key('pane_maximize_btn_1')));
    await _pump(tester);
    expect(find.byKey(const Key('pane_restore_grid_btn')), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);

    // Regression #5: Maximize Pane 3 (Delta Docs) and delete that thread ->
    // _maximizedPaneIndex clears cleanly and grid returns instead of trapping.
    await tester.tap(find.byKey(const Key('pane_maximize_btn_3')));
    await _pump(tester);
    expect(find.byKey(const Key('pane_restore_grid_btn')), findsOneWidget);
    env.client.emitThreadDeleted('th_mp_4');
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);

    // Regression #3: With Pane 0 focused (th_mp_1), closing unfocused Pane 1
    // must NOT steal focus to the thread sliding into slot 1.
    await tester.tap(find.byKey(const Key('multi_pane_cell_header_0')));
    await _pump(tester);
    expect(env.controller.selectedThreadId, 'th_mp_1');

    await tester.tap(find.byKey(const Key('pane_close_btn_1')));
    await _pump(tester);
    expect(env.controller.selectedThreadId, 'th_mp_1');

    // Regression #6: Explicit disconnect() resets multi-pane cleanly.
    await env.controller.disconnect();
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_reply_strip')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Batch 3 audit regressions: split3BottomTwo, thread picker swap, edit queued prompt from unfocused cell with attachment, tight IME & 2.0x textScale zero-overflow',
      (tester) async {
    tester.view.physicalSize = const Size(760, 840);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv();
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
      env.queue.dispose();
    });

    // Save a draft on Pane 0 (th_mp_1) and enqueue a prompt with a 1x1 PNG on
    // Pane 2 (th_mp_3, running) before mounting.
    final hostKey = env.controller.activeHostKey!;
    env.drafts.setDraft(hostKey, 'th_mp_1', 'Keep alpha draft');
    const tinyPngBase64 =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO7Z0s0AAAAASUVORK5CYII=';
    final queuedItem = await env.queue.enqueue(
      hostKey: hostKey,
      threadId: 'th_mp_3',
      text: 'Queued gamma prompt',
      attachments: [
        PromptImageAttachment(
          mimeType: 'image/png',
          data: tinyPngBase64,
          fileName: '../evil/shot.png',
        ),
      ],
    );
    expect(queuedItem, isNotNull);

    await tester
        .pumpWidget(KiteonApp(controller: env.controller, uiPrefs: env.prefs));
    await _pump(tester);

    // Switch to 3 Panes (1+2) layout (split3BottomTwo).
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_mode_split3BottomTwo')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_split3BottomTwo')),
        findsOneWidget);

    // Regression #2: Edit queued prompt from unfocused Pane 3 (slot 2: th_mp_3)
    // must keep th_mp_1's draft intact AND load queued text + attachment cleanly.
    final editQueueBtn = find.byKey(Key('queue_edit_${queuedItem!.id}'));
    expect(editQueueBtn, findsOneWidget);
    await tester.tap(editQueueBtn);
    await _pump(tester);

    expect(env.drafts.draftFor(hostKey, 'th_mp_1'), 'Keep alpha draft');
    final input =
        tester.widget<TextField>(find.byKey(const Key('prompt_input_field')));
    expect(input.controller?.text, 'Queued gamma prompt');
    expect(find.byKey(const Key('multi_pane_composer_bottom_focus_layout')),
        findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('multi_pane_expanded_composer')),
        matching: find.byType(Image),
      ),
      findsOneWidget,
    );

    // Regression #7: Tight IME height (600x200) with expanded bottom composer
    // and 2.0x textScale produces ZERO RenderFlex overflow.
    tester.view.physicalSize = const Size(600, 200);
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _pump(tester);
    expect(tester.takeException(), isNull);

    // Restore normal height, collapse composer, and verify thread picker swap.
    tester.platformDispatcher.clearTextScaleFactorTestValue();
    tester.view.physicalSize = const Size(760, 840);
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_reply_collapse_btn')));
    await _pump(tester);

    await tester.tap(find.byKey(const Key('pane_swap_btn_0')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_thread_picker_sheet')),
        findsOneWidget);
    await tester.tap(find.byKey(const Key('pane_picker_thread_th_mp_4')));
    await _pump(tester);
    expect(env.controller.selectedThreadId, 'th_mp_4');
    expect(base64Decode(tinyPngBase64), isNotEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Cross-batch QA regressions: compact 2x2 approval, 600dp overlay sidebar, fold->Task Home->unfold exit, top-row IME isolation, picker fold dismiss, reuse-in-composer & touch sizes',
      (tester) async {
    tester.view.physicalSize = const Size(760, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv();
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
      env.queue.dispose();
    });

    await tester
        .pumpWidget(KiteonApp(controller: env.controller, uiPrefs: env.prefs));
    await _pump(tester);

    // Enter 2x2 grid
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_mode_grid4')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);

    // P0 #2: In 2x2 cell, permission approval shows both Allow & Reject side-by-side without clipping.
    final allowBtn = find.byKey(const Key('perm_opt_allow_once'));
    final rejectBtn = find.byKey(const Key('perm_opt_reject_once'));
    expect(allowBtn, findsOneWidget);
    expect(rejectBtn, findsOneWidget);
    expect(
      (tester.getCenter(allowBtn).dy - tester.getCenter(rejectBtn).dy).abs(),
      lessThan(6.0),
    );

    // P0 #4: Compact pane maximize & close buttons have real >= 28dp targets and clean separation.
    final maxRect = tester.getRect(find.byKey(const Key('pane_maximize_btn_0')));
    final closeRect = tester.getRect(find.byKey(const Key('pane_close_btn_0')));
    expect(maxRect.width, greaterThanOrEqualTo(28.0));
    expect(maxRect.height, greaterThanOrEqualTo(28.0));
    expect(closeRect.width, greaterThanOrEqualTo(28.0));
    expect(closeRect.left - maxRect.right, greaterThanOrEqualTo(5.0));

    // P0 #7: Long-pressing a user message in multi-pane -> "Edit in composer" expands bottom reply dock.
    env.client._ev.add(
      const EventRecord(
        seq: 10,
        ts: 1763000105000,
        threadId: 'th_mp_1',
        segmentId: 'seg_1',
        kind: 'user_message',
        payload: {'text': 'Run audit for Alpha Gateway'},
      ),
    );
    await _pump(tester);
    await tester.longPress(find.text('Run audit for Alpha Gateway'));
    await _pump(tester);
    expect(find.byKey(const Key('user_action_reuse')), findsOneWidget);
    await tester.tap(find.byKey(const Key('user_action_reuse')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_expanded_composer')), findsOneWidget);
    final reusedInput =
        tester.widget<TextField>(find.byKey(const Key('prompt_input_field')));
    expect(reusedInput.controller?.text, 'Run audit for Alpha Gateway');

    // P0 #5: With real IME viewInsets.bottom = 320 on top-row focus, bottom row cells do NOT peek behind composer.
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_composer_top_focus_layout')),
        findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_2')), findsNothing);
    expect(find.byKey(const Key('multi_pane_cell_3')), findsNothing);
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    // Dismissing the soft keyboard automatically collapses the reply dock and
    // restores the full 2x2 grid.
    expect(find.byKey(const Key('multi_pane_idle_workspace')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);

    // P0 #3B: At 600dp in 2x2, tapping left sidebar handle opens overlay drawer cleanly without corrupting uiPrefs.
    tester.view.physicalSize = const Size(600, 740);
    await _pump(tester);
    final collapsedPrefBefore = env.prefs.dualPaneCollapsed;
    await tester.tap(find.byKey(const Key('toggle_pane_expanded_btn')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_sidebar_overlay_drawer')),
        findsOneWidget);
    expect(env.prefs.dualPaneCollapsed, collapsedPrefBefore);
    // Scrim tap dismisses overlay drawer
    await tester.tapAt(const Offset(560, 400));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_sidebar_overlay_drawer')),
        findsNothing);

    // Short pull-right on collapsed handle opens overlay drawer cleanly (no
    // 18-42dp dead zone) and diagonal thumb-arc left swipe dismisses it.
    final mpHandleCenter =
        tester.getCenter(find.byKey(const Key('toggle_pane_expanded_btn')));
    final mpPull = await tester.startGesture(mpHandleCenter);
    await mpPull.moveBy(const Offset(13, 0));
    await tester.pump(const Duration(milliseconds: 40));
    await mpPull.moveBy(const Offset(13, 0));
    await tester.pump(const Duration(milliseconds: 120));
    await mpPull.up();
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_sidebar_overlay_drawer')),
        findsOneWidget);

    final drawerCenter = tester
        .getCenter(find.byKey(const Key('multi_pane_sidebar_overlay_drawer')));
    final mpDiagDismiss = await tester.startGesture(drawerCenter);
    await mpDiagDismiss.moveBy(const Offset(-12, 22));
    await tester.pump(const Duration(milliseconds: 30));
    await mpDiagDismiss.moveBy(const Offset(-72, 6));
    await tester.pump(const Duration(milliseconds: 120));
    await mpDiagDismiss.up();
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_sidebar_overlay_drawer')),
        findsNothing);

    // P0 #6: Folding < 600dp while multi-pane thread picker is open auto-dismisses the sheet.
    await tester.tap(find.byKey(const Key('pane_swap_btn_0')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_thread_picker_sheet')),
        findsOneWidget);
    tester.view.physicalSize = const Size(393, 850);
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_thread_picker_sheet')),
        findsNothing);

    // P0 #3A: Folded -> navigate Back to narrow Task Home -> unfold lands cleanly on Dual-Pane Task Home (exits 2x2 & releases pins).
    await env.controller.selectThread(null);
    await _pump(tester);
    expect(env.controller.pinnedPaneThreadIds, isEmpty);
    tester.view.physicalSize = const Size(760, 820);
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsNothing);
    expect(find.byKey(const Key('wide_sidebar_swipe_region')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Foldable 4-pane IME regressions: top-row IME animation keeps EditableText mounted & focused, bottom-row IME dismiss restores 4-pane grid, and composer modal preserves dock',
      (tester) async {
    // 760x820 crosses both the 48dp IME threshold AND the 460dp availH
    // threshold during keyboard animation (body shrinks from 768dp -> 448dp).
    tester.view.physicalSize = const Size(760, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv();
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
      env.queue.dispose();
    });

    await tester
        .pumpWidget(KiteonApp(controller: env.controller, uiPrefs: env.prefs));
    await _pump(tester);

    // Enter 4-pane (2x2) grid.
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_mode_grid4')));
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);

    // Regression ①: Pane 0 (top-left) is already focused on entering grid4.
    // Expand global reply dock.
    await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
    await _pump(tester);

    final promptEditableFinder = find.descendant(
      of: find.byKey(const Key('prompt_input_field')),
      matching: find.byType(EditableText),
    );
    final editableBefore =
        tester.state<EditableTextState>(promptEditableFinder);
    expect(editableBefore.widget.focusNode.hasFocus, isTrue);

    // Clear prior TextInput calls so we detect any spurious clearClient/hide
    // triggered while the soft keyboard animates across the 48dp threshold.
    tester.testTextInput.log.clear();

    // Animate IME opening across the 48dp threshold (0 -> 24 -> 64 -> 320).
    for (final inset in const <double>[24, 64, 180, 320]) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump();
    }
    await _pump(tester);

    // The exact same EditableTextState must stay mounted and focused (no
    // Stack->Column unmount oscillation or TextInput.hide/clearClient bounce).
    final editableAfter =
        tester.state<EditableTextState>(promptEditableFinder);
    expect(identical(editableAfter, editableBefore), isTrue);
    expect(editableBefore.mounted, isTrue);
    expect(editableAfter.widget.focusNode.hasFocus, isTrue);
    expect(
      tester.testTextInput.log.where(
        (m) =>
            m.method == 'TextInput.hide' || m.method == 'TextInput.clearClient',
      ),
      isEmpty,
    );
    expect(find.byKey(const Key('multi_pane_cell_2')), findsNothing);
    expect(find.byKey(const Key('multi_pane_cell_3')), findsNothing);

    // Dismissing the soft keyboard on top-row focus restores the full 2x2 grid.
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_idle_workspace')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);
    for (var i = 0; i < 4; i++) {
      expect(find.byKey(Key('multi_pane_cell_$i')), findsOneWidget);
    }

    // Regression ②: Focus bottom-left pane (Pane 2), expand reply dock with
    // soft keyboard open, then dismiss soft keyboard -> MUST restore all 4 panes
    // (never stranded showing only the 2 bottom panes).
    await tester.tap(find.byKey(const Key('multi_pane_cell_header_2')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
    await _pump(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);

    expect(find.byKey(const Key('multi_pane_composer_bottom_focus_layout')),
        findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_0')), findsNothing);
    expect(find.byKey(const Key('multi_pane_cell_2')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_3')), findsOneWidget);

    // Dismiss soft keyboard (simulating Android IME hide button / first Back).
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);

    expect(find.byKey(const Key('multi_pane_idle_workspace')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);
    for (var i = 0; i < 4; i++) {
      expect(find.byKey(Key('multi_pane_cell_$i')), findsOneWidget);
    }

    // Guard: Opening a composer-launched modal sheet (Add menu) while IME is
    // open must NOT auto-collapse the expanded composer when IME hides for the sheet.
    await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
    await _pump(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    await tester.tap(find.byKey(const Key('composer_add_btn')));
    await _pump(tester);
    expect(find.byKey(const Key('composer_add_sheet')), findsOneWidget);
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    // Close the add sheet -> expanded composer must remain open.
    await tester.tapAt(const Offset(20, 20));
    await _pump(tester);
    expect(find.byKey(const Key('composer_add_sheet')), findsNothing);
    expect(find.byKey(const Key('multi_pane_expanded_composer')), findsOneWidget);

    // Tall foldable check (800x900 where body height stays >= 460dp even with
    // 320dp IME open): verifies imeBottomInset passed from above Scaffold drives
    // both top-row isolation and IME-dismiss 4-pane restoration.
    await tester.tap(find.byKey(const Key('multi_pane_reply_collapse_btn')));
    await _pump(tester);
    tester.view.physicalSize = const Size(800, 900);
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_cell_header_0')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
    await _pump(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_cell_2')), findsNothing);
    expect(find.byKey(const Key('multi_pane_cell_3')), findsNothing);
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_idle_workspace')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_cell_3')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Multi-pane split3TopTwo, split3BottomTwo, and split2 IME lifecycle preserves EditableText identity and auto-restores layout on dismiss',
      (tester) async {
    tester.view.physicalSize = const Size(760, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv();
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
      env.queue.dispose();
    });

    await tester
        .pumpWidget(KiteonApp(controller: env.controller, uiPrefs: env.prefs));
    await _pump(tester);

    final promptEditableFinder = find.descendant(
      of: find.byKey(const Key('prompt_input_field')),
      matching: find.byType(EditableText),
    );

    Future<void> verifyImeCycle({
      required String modeKey,
      required Key expectedGridOrCellKey,
      required int focusCellIndex,
      required bool alreadyFocused,
    }) async {
      await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
      await _pump(tester);
      await tester.tap(find.byKey(Key(modeKey)));
      await _pump(tester);
      expect(find.byKey(expectedGridOrCellKey), findsOneWidget);

      if (!alreadyFocused) {
        await tester
            .tap(find.byKey(Key('multi_pane_cell_header_$focusCellIndex')));
        await _pump(tester);
      }

      await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
      await _pump(tester);

      final before = tester.state<EditableTextState>(promptEditableFinder);
      expect(before.widget.focusNode.hasFocus, isTrue);
      tester.testTextInput.log.clear();

      for (final inset in const <double>[24, 64, 180, 320]) {
        tester.view.viewInsets = FakeViewPadding(bottom: inset);
        await tester.pump();
      }
      await _pump(tester);

      final after = tester.state<EditableTextState>(promptEditableFinder);
      expect(identical(after, before), isTrue);
      expect(before.mounted, isTrue);
      expect(after.widget.focusNode.hasFocus, isTrue);
      expect(
        tester.testTextInput.log.where(
          (m) =>
              m.method == 'TextInput.hide' ||
              m.method == 'TextInput.clearClient',
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);

      // Dismiss soft keyboard -> auto-restores full idle topology.
      tester.view.viewInsets = FakeViewPadding.zero;
      await _pump(tester);
      expect(find.byKey(const Key('multi_pane_idle_workspace')), findsOneWidget);
      expect(find.byKey(expectedGridOrCellKey), findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    // 1. split3TopTwo (top-row focus & bottom-row focus).
    await verifyImeCycle(
      modeKey: 'multi_pane_mode_split3TopTwo',
      expectedGridOrCellKey: const Key('multi_pane_grid_split3TopTwo'),
      focusCellIndex: 0,
      alreadyFocused: true,
    );
    await verifyImeCycle(
      modeKey: 'multi_pane_mode_split3TopTwo',
      expectedGridOrCellKey: const Key('multi_pane_grid_split3TopTwo'),
      focusCellIndex: 2,
      alreadyFocused: false,
    );

    // 2. split3BottomTwo (top-row focus & bottom-row focus).
    await verifyImeCycle(
      modeKey: 'multi_pane_mode_split3BottomTwo',
      expectedGridOrCellKey: const Key('multi_pane_grid_split3BottomTwo'),
      focusCellIndex: 0,
      alreadyFocused: false,
    );
    await verifyImeCycle(
      modeKey: 'multi_pane_mode_split3BottomTwo',
      expectedGridOrCellKey: const Key('multi_pane_grid_split3BottomTwo'),
      focusCellIndex: 2,
      alreadyFocused: false,
    );

    // 3. split2 (side-by-side full height). Switching from split3BottomTwo with
    // cell 2 (th_mp_3) focused maps the focused thread into split2, so tap cell 0
    // explicitly if it is not already focused.
    await verifyImeCycle(
      modeKey: 'multi_pane_mode_split2',
      expectedGridOrCellKey: const Key('multi_pane_cell_1'),
      focusCellIndex: 0,
      alreadyFocused: false,
    );
  });

  testWidgets(
      'Active-IME multi-pane transitions: sibling pane tap swaps draft cleanly, Mode/Model/Photo modals preserve dock, focused thread delete & fold/unfold mid-IME stay clean',
      (tester) async {
    tester.view.physicalSize = const Size(760, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv(withRuntimeConfig: true);
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
      env.queue.dispose();
    });

    const tinyPngBase64 =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO7Z0s0AAAAASUVORK5CYII=';
    final pickCompleter = Completer<PickedImageData?>();
    var pickCalls = 0;

    await tester.pumpWidget(
      KiteonApp(
        controller: env.controller,
        uiPrefs: env.prefs,
        onPickImage: () {
          pickCalls++;
          return pickCompleter.future;
        },
      ),
    );
    await _pump(tester);

    // Enter 4-pane grid.
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_mode_grid4')));
    await _pump(tester);

    // Expand reply dock on Pane 0 (th_mp_1) and open IME.
    await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
    await _pump(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);

    final promptEditableFinder = find.descendant(
      of: find.byKey(const Key('prompt_input_field')),
      matching: find.byType(EditableText),
    );
    final editableBefore =
        tester.state<EditableTextState>(promptEditableFinder);
    await tester.enterText(
        find.byKey(const Key('prompt_input_field')), 'Draft on pane 0');
    await _pump(tester);

    // Tap sibling Pane 1 (top-right) while IME is open: EditableText stays
    // mounted, Pane 0's draft is preserved, and composer targets th_mp_2.
    await tester.tap(find.byKey(const Key('multi_pane_cell_header_1')));
    await _pump(tester);
    final editableAfterSwap =
        tester.state<EditableTextState>(promptEditableFinder);
    expect(identical(editableAfterSwap, editableBefore), isTrue);
    expect(
      env.drafts.draftFor(env.controller.activeHostKey!, 'th_mp_1'),
      'Draft on pane 0',
    );
    expect(env.controller.selectedThreadId, 'th_mp_2');

    // Modal guard 1: Mode picker opened while IME is open -> IME drops to 0 ->
    // dismissing sheet keeps expanded composer open.
    await tester.tap(find.byKey(const Key('mode_picker_btn')));
    await _pump(tester);
    expect(find.byKey(const Key('mode_picker_grid')), findsOneWidget);
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    await tester.tapAt(const Offset(20, 20));
    await _pump(tester);
    expect(find.byKey(const Key('mode_picker_grid')), findsNothing);
    expect(find.byKey(const Key('multi_pane_expanded_composer')), findsOneWidget);

    // Modal guard 2: Model picker (SessionControlsSheet) opened while IME is open.
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    await tester.tap(find.byKey(const Key('composer_model_chip')));
    await _pump(tester);
    expect(find.byKey(const ValueKey('session_model_list_model')), findsOneWidget);
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    await tester.tapAt(const Offset(20, 20));
    await _pump(tester);
    expect(find.byKey(const ValueKey('session_model_list_model')), findsNothing);
    expect(find.byKey(const Key('multi_pane_expanded_composer')), findsOneWidget);

    // Modal guard 3: Add sheet -> Photo picker while IME is open.
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    await tester.tap(find.byKey(const Key('composer_add_btn')));
    await _pump(tester);
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    await tester.tap(find.byKey(const Key('attach_image_btn')));
    await _pump(tester);
    expect(pickCalls, 1);
    pickCompleter.complete(
      PickedImageData(
        bytes: base64Decode(tinyPngBase64),
        mimeType: 'image/png',
        fileName: 'shot.png',
      ),
    );
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_expanded_composer')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('multi_pane_expanded_composer')),
        matching: find.byType(Image),
      ),
      findsOneWidget,
    );

    // Dismissing IME after re-opening restores full 4-pane grid cleanly.
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_idle_workspace')), findsOneWidget);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);

    // Focused thread deleted mid-IME stays crash-free.
    await tester.tap(find.byKey(const Key('multi_pane_cell_header_2')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
    await _pump(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    env.client.emitThreadDeleted('th_mp_3');
    await _pump(tester);
    expect(tester.takeException(), isNull);
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);

    // Focus live Pane 0 (th_mp_1), re-open IME, then fold to narrow cover
    // screen (< 600dp) while IME is open: transitions cleanly to narrow
    // conversation and resets multi-pane reply dock so unfolding restores idle grid.
    await tester.tap(find.byKey(const Key('multi_pane_cell_header_0')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_reply_strip')));
    await _pump(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    tester.view.physicalSize = const Size(390, 820);
    await _pump(tester);
    expect(find.byKey(const Key('narrow_conversation_pane')), findsOneWidget);
    tester.view.viewInsets = FakeViewPadding.zero;
    tester.view.physicalSize = const Size(760, 820);
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_idle_workspace')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      '4-pane embedded question Other TextField, wide overlay search, and create-thread dialog survive 320dp IME with zero overflow',
      (tester) async {
    tester.view.physicalSize = const Size(760, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final env = await _createConnectedMultiPaneEnv();
    addTearDown(() {
      env.controller.dispose();
      env.prefs.dispose();
      env.drafts.dispose();
      env.queue.dispose();
    });

    await tester
        .pumpWidget(KiteonApp(controller: env.controller, uiPrefs: env.prefs));
    await _pump(tester);

    // Enter 4-pane grid.
    await tester.tap(find.byKey(const Key('multi_pane_layout_btn')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('multi_pane_mode_grid4')));
    await _pump(tester);

    // Emit an ask_question tool call on bottom-right Pane 4 (th_mp_4, latestSeq=1 -> seq=2).
    env.client.emitEvent(
      const EventRecord(
        seq: 2,
        ts: 1763000500000,
        threadId: 'th_mp_4',
        segmentId: 'seg_4',
        kind: 'tool_call',
        payload: {
          'toolCallId': 'tc_ask_mp4',
          'name': 'ask_question',
          'title': 'Choose target branch',
          'status': 'completed',
          'rawInput': {
            'questions': [
              {
                'header': 'Branch',
                'question': 'Which branch should receive this patch?',
                'options': [
                  {'label': 'main', 'description': 'Default branch'},
                  {'label': 'release', 'description': 'Release branch'},
                ],
              },
            ],
          },
        },
      ),
    );
    env.client.emitEvent(
      const EventRecord(
        seq: 3,
        ts: 1763000501000,
        threadId: 'th_mp_4',
        segmentId: 'seg_4',
        kind: 'turn_completed',
        payload: {'stopReason': 'end_turn'},
      ),
    );
    await _pump(tester);

    // Expand "Other" option inside the 4-pane cell and focus its TextField.
    final otherOpt = find.byKey(const Key('question_other_opt_0'));
    expect(otherOpt, findsOneWidget);
    await tester.ensureVisible(otherOpt);
    await tester.tap(otherOpt);
    await _pump(tester);

    final otherInput = find.byKey(const Key('question_other_input_0'));
    expect(otherInput, findsOneWidget);
    await tester.ensureVisible(otherInput);
    await tester.tap(otherInput);
    await _pump(tester);

    final otherEditableFinder = find.descendant(
      of: otherInput,
      matching: find.byType(EditableText),
    );
    final editableBefore =
        tester.state<EditableTextState>(otherEditableFinder);
    tester.testTextInput.log.clear();

    // Animate 320dp IME while all 4 panes are visible in idle grid.
    for (final inset in const <double>[24, 64, 180, 320]) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump();
    }
    await _pump(tester);

    final editableAfter = tester.state<EditableTextState>(otherEditableFinder);
    expect(identical(editableAfter, editableBefore), isTrue);
    expect(
      tester.testTextInput.log.where(
        (m) =>
            m.method == 'TextInput.hide' || m.method == 'TextInput.clearClient',
      ),
      isEmpty,
    );
    await tester.enterText(otherInput, 'hotfix/foldable');
    await _pump(tester);
    expect(tester.takeException(), isNull);

    // Dismiss IME -> all 4 panes remain intact.
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    expect(find.byKey(const Key('multi_pane_grid_grid4')), findsOneWidget);

    // Wide overlay search in multi-pane mode under 320dp IME -> zero overflow.
    await tester.tap(find.byKey(const Key('home_search_toggle_btn')));
    await _pump(tester);
    expect(
        find.byKey(const Key('multi_pane_sidebar_overlay_drawer')), findsOneWidget);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    expect(tester.takeException(), isNull);

    // Close overlay search and open Create Thread dialog under 320dp IME.
    tester.view.viewInsets = FakeViewPadding.zero;
    await _pump(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _pump(tester);
    await tester.tap(find.byKey(const Key('pane_swap_btn_0')));
    await _pump(tester);
    await tester.tap(find.byKey(const Key('pane_picker_new_thread_btn')));
    await _pump(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await _pump(tester);
    expect(tester.takeException(), isNull);
  });
}
